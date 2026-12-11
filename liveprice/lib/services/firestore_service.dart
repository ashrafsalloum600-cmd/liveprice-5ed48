import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:liveprice/models/product_model.dart';

class FirestoreService {
  final FirebaseFirestore _db = FirebaseFirestore.instance;
  static const String _collection = 'products';
  static const String _changes = 'price_changes';

  Stream<List<ProductModel>> getProductsStream() {
    return _db
        .collection(_collection)
        .snapshots()
        .map((snapshot) => snapshot.docs.map(ProductModel.fromFirestore).toList());
  }

  Future<List<ProductModel>> getProducts() async {
    final snapshot = await _db.collection(_collection).get(const GetOptions(source: Source.serverAndCache));
    return snapshot.docs.map(ProductModel.fromFirestore).toList();
  }

  // يقرأ products_public فقط (حقل stock داخلها)
  Future<List<ProductModel>> getPublicProducts() async {
    final snapshot = await _db.collection('products_public').get(const GetOptions(source: Source.serverAndCache));
    return snapshot.docs.map(ProductModel.fromFirestore).toList();
  }

  // من الكاش المحلي فقط (مجاني وفوري)، فاضية إذا ما في كاش
  Future<List<ProductModel>> getPublicProductsFromCache() async {
    try {
      final snapshot = await _db.collection('products_public').get(const GetOptions(source: Source.cache));
      return snapshot.docs.map(ProductModel.fromFirestore).toList();
    } catch (_) {
      return <ProductModel>[];
    }
  }

  // من السيرفر مباشرة (قراءات مدفوعة)
  Future<List<ProductModel>> getPublicProductsFromServer() async {
    final snapshot = await _db.collection('products_public').get(const GetOptions(source: Source.server));
    return snapshot.docs.map(ProductModel.fromFirestore).toList();
  }

  // قراءة وحدة: آخر وقت تحديث أسعار
  Future<int?> getPricesUpdatedAtMs() async {
    try {
      final doc = await _db.doc('settings/pricing').get(const GetOptions(source: Source.server));
      final value = doc.data()?['pricesUpdatedAt'];
      return value is Timestamp ? value.millisecondsSinceEpoch : null;
    } catch (_) {
      return null;
    }
  }

  Future<int> publishCatalog({
    void Function(double? percent, String? stage)? onProgress,
  }) async {
    onProgress?.call(null, 'جاري قراءة الأسعار الحالية');
    final snapshot = await _db.collection(_collection).get(const GetOptions(source: Source.server));
    final publicSnapshot = await _db
        .collection('products_public')
        .get(const GetOptions(source: Source.server));
    final oldPublicPrices = <String, num?>{
      for (final document in publicSnapshot.docs)
        document.id: document.data()['price'] is num ? document.data()['price'] as num : null,
    };
    WriteBatch batch = _db.batch();
    var ops = 0;
    var completedBatches = 0;
    final totalBatches = (snapshot.docs.length / 400).ceil();
    onProgress?.call(null, 'جاري نشر الكتالوج');

    Future<void> flush() async {
      if (ops == 0) return;
      await batch.commit();
      completedBatches++;
      onProgress?.call(
        totalBatches == 0 ? 1 : completedBatches / totalBatches,
        'جاري نشر الكتالوج',
      );
      batch = _db.batch();
      ops = 0;
    }

    for (final document in snapshot.docs) {
      final data = document.data();
      final price = data['price'] is num ? data['price'] as num : 0;
      final publicFields = <String, dynamic>{
        'name': data['name'] ?? '',
        'price': price,
        'currency': data['currency'] ?? 'SYP',
        'unit': data['unit'] ?? '',
        'category': data['category'] ?? '',
        'imageUrl': data['imageUrl'] ?? '',
      };
      final oldPrice = oldPublicPrices[document.id];
      if (oldPublicPrices.containsKey(document.id) && oldPrice != null && oldPrice != price) {
        publicFields['prevPrice'] = oldPrice;
        publicFields['priceChangedAt'] = FieldValue.serverTimestamp();
      }
      batch.set(_db.collection('products_public').doc(document.id), publicFields, SetOptions(merge: true));
      ops++;
      if (ops == 400) await flush();
    }
    await flush();
    await _db.doc('settings/pricing').set(
      {'pricesUpdatedAt': FieldValue.serverTimestamp()},
      SetOptions(merge: true),
    );
    if (totalBatches == 0) onProgress?.call(1, 'جاري نشر الكتالوج');
    return snapshot.docs.length;
  }

  Future<void> uploadProductsBatch(
    List<Map<String, dynamic>> productsData, {
    void Function(double? percent, String? stage)? onProgress,
  }) async {
    onProgress?.call(null, 'جاري قراءة الأسعار الحالية');
    final existing = await _db.collection(_collection).get(const GetOptions(source: Source.server));
    final current = {for (final d in existing.docs) d.id: d.data()};
    final totalBatches = _countUploadBatches(productsData, current);

    WriteBatch batch = _db.batch();
    int ops = 0;
    int changed = 0;
    var completedBatches = 0;
    onProgress?.call(null, 'جاري رفع الأسعار');

    Future<void> flush() async {
      if (ops == 0) return;
      await batch.commit();
      completedBatches++;
      onProgress?.call(completedBatches / totalBatches, 'جاري رفع الأسعار');
      batch = _db.batch();
      ops = 0;
    }

    for (final data in productsData) {
      final id = (data['id'] ?? '').toString().trim();
      if (id.isEmpty) continue;
      final fields = Map<String, dynamic>.from(data)..remove('id');
      final old = current[id];

      if (old == null) {
        fields.putIfAbsent('name', () => '');
        fields.putIfAbsent('price', () => 0.0);
        fields.putIfAbsent('currency', () => 'SYP');
        fields.putIfAbsent('unit', () => '');
        fields.putIfAbsent('category', () => '');
        fields.putIfAbsent('imageUrl', () => '');
      }

      final newPrice = (fields['price'] as num?)?.toDouble();
      final oldPrice = (old?['price'] as num?)?.toDouble();
      final oldCur = old?['currency'] as String? ?? 'SYP';
      final newCur = fields['currency'] as String? ?? oldCur;
      final publicPriceChanged = old != null && oldPrice != null && newPrice != null && oldPrice != newPrice;

      if (old != null) {
        final nameChanged = fields['name'] != null && fields['name'] != old['name'];
        final catalogFieldsChanged = [
          'unit',
          'category',
          'imageUrl',
        ].any((field) => fields.containsKey(field) && fields[field] != old[field]);
        if (oldPrice == newPrice && oldCur == newCur && !nameChanged && !catalogFieldsChanged) continue;
      }

      batch.set(_db.collection(_collection).doc(id), fields, SetOptions(merge: true));
      ops++;
      changed++;

      final publicFields = <String, dynamic>{
        for (final field in ['name', 'price', 'currency', 'unit', 'category', 'imageUrl'])
          if (fields.containsKey(field))
            field: fields[field]
          else if (old != null && old.containsKey(field))
            field: old[field],
      };
      if (publicPriceChanged) {
        publicFields['prevPrice'] = oldPrice;
        publicFields['priceChangedAt'] = FieldValue.serverTimestamp();
      }
      if (old == null) {
        batch.set(_db.collection('products_public').doc(id), publicFields);
        ops++;
      } else if (publicFields.isNotEmpty) {
        batch.set(_db.collection('products_public').doc(id), publicFields, SetOptions(merge: true));
        ops++;
      }

      final priceChanged =
          old != null && oldPrice != null && newPrice != null && oldPrice != newPrice && oldCur == newCur;
      if (priceChanged) {
        batch.set(_db.collection(_changes).doc(), {
          'productId': id,
          'name': (fields['name'] ?? old['name'] ?? '') as String,
          'oldPrice': oldPrice,
          'newPrice': newPrice,
          'currency': newCur,
          'at': FieldValue.serverTimestamp(),
        });
        ops++;
      }

      if (ops >= 400) await flush();
    }
    await flush();
    if (totalBatches == 0) onProgress?.call(1, 'جاري رفع الأسعار');
    onProgress?.call(1, 'جاري النشر');
    if (changed > 0) {
      await _db.doc('settings/pricing').set({'pricesUpdatedAt': FieldValue.serverTimestamp()}, SetOptions(merge: true));
    }
  }

  int _countUploadBatches(
    List<Map<String, dynamic>> productsData,
    Map<String, Map<String, dynamic>> current,
  ) {
    var batchCount = 0;
    var ops = 0;

    for (final data in productsData) {
      final id = (data['id'] ?? '').toString().trim();
      if (id.isEmpty) continue;

      final fields = Map<String, dynamic>.from(data)..remove('id');
      final old = current[id];
      if (old == null) {
        fields.putIfAbsent('name', () => '');
        fields.putIfAbsent('price', () => 0.0);
        fields.putIfAbsent('currency', () => 'SYP');
        fields.putIfAbsent('unit', () => '');
        fields.putIfAbsent('category', () => '');
        fields.putIfAbsent('imageUrl', () => '');
      }

      final newPrice = (fields['price'] as num?)?.toDouble();
      final oldPrice = (old?['price'] as num?)?.toDouble();
      final oldCur = old?['currency'] as String? ?? 'SYP';
      final newCur = fields['currency'] as String? ?? oldCur;
      final publicPriceChanged = old != null && oldPrice != null && newPrice != null && oldPrice != newPrice;

      if (old != null) {
        final nameChanged = fields['name'] != null && fields['name'] != old['name'];
        final catalogFieldsChanged = [
          'unit',
          'category',
          'imageUrl',
        ].any((field) => fields.containsKey(field) && fields[field] != old[field]);
        if (oldPrice == newPrice && oldCur == newCur && !nameChanged && !catalogFieldsChanged) continue;
      }

      var productOps = 1;
      final publicFields = <String, dynamic>{
        for (final field in ['name', 'price', 'currency', 'unit', 'category', 'imageUrl'])
          if (fields.containsKey(field))
            field: fields[field]
          else if (old != null && old.containsKey(field))
            field: old[field],
      };
      if (old == null || publicFields.isNotEmpty) productOps++;
      if (publicPriceChanged) productOps++;

      ops += productOps;
      if (ops >= 400) {
        batchCount++;
        ops = 0;
      }
    }

    if (ops > 0) batchCount++;
    return batchCount;
  }
}
