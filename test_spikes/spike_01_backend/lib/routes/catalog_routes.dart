part of '../server/spike_server.dart';

extension _CatalogRoutes on SpikeServer {
  void _registerCatalogRoutes() {
    // 4.5. Ürün Listesi ve Fiyat Senkronizasyonu (S5A-3 + MMS-001 KDV/Kategori + MMS-005 Sayfalama)
    _router.get('/api/v1/products', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      final now = DateTime.now();

      final queryParams = req.requestedUri.queryParameters;
      final rawLimitParam = queryParams['limit'];
      final rawOffsetParam = queryParams['offset'];
      final isPaginated =
          rawLimitParam != null && rawLimitParam.trim().isNotEmpty;

      var limit = 0;
      if (isPaginated) {
        final parsedLimit = int.tryParse(rawLimitParam.trim());
        if (parsedLimit == null || parsedLimit <= 0) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_PAGINATION',
              'message': 'limit parametresi pozitif bir tamsayı olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        limit = parsedLimit.clamp(1, 2000);
      }

      var offset = 0;
      if (rawOffsetParam != null && rawOffsetParam.trim().isNotEmpty) {
        final parsedOffset = int.tryParse(rawOffsetParam.trim());
        if (parsedOffset == null || parsedOffset < 0) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_PAGINATION',
              'message': 'offset parametresi 0 veya pozitif bir tamsayı olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        offset = parsedOffset;
      }

      final int totalCount;
      final List<Product> products;
      if (isPaginated) {
        final countRow = await db
            .customSelect('SELECT COUNT(*) AS cnt FROM products;')
            .getSingle();
        final rawCnt = countRow.data['cnt'];
        totalCount = rawCnt is int ? rawCnt : int.parse(rawCnt.toString());
        products = await (db.select(db.products)
              ..orderBy([(p) => OrderingTerm.asc(p.id)])
              ..limit(limit, offset: offset))
            .get();
      } else {
        products = await (db.select(db.products)
              ..orderBy([(p) => OrderingTerm.asc(p.id)]))
            .get();
        totalCount = products.length;
      }

      final List<ProductBarcode> activeBarcodes;
      if (isPaginated) {
        if (products.isEmpty) {
          activeBarcodes = const <ProductBarcode>[];
        } else {
          final productIds = products.map((p) => p.id).toList(growable: false);
          final collected = <ProductBarcode>[];
          const chunkSize = 500;
          for (var i = 0; i < productIds.length; i += chunkSize) {
            final end = (i + chunkSize < productIds.length)
                ? i + chunkSize
                : productIds.length;
            final chunk = productIds.sublist(i, end);
            final rows = await (db.select(db.productBarcodes)
                  ..where((b) =>
                      b.isActive.equals(true) & b.productId.isIn(chunk))
                  ..orderBy([
                    (b) => OrderingTerm.desc(b.isPrimary),
                    (b) => OrderingTerm.asc(b.createdAt),
                  ]))
                .get();
            collected.addAll(rows);
          }
          activeBarcodes = collected;
        }
      } else {
        activeBarcodes = await (db.select(db.productBarcodes)
              ..where((b) => b.isActive.equals(true))
              ..orderBy([
                (b) => OrderingTerm.desc(b.isPrimary),
                (b) => OrderingTerm.asc(b.createdAt),
              ]))
            .get();
      }

      final barcodesByProductId = <String, List<String>>{};
      for (final row in activeBarcodes) {
        final list = barcodesByProductId.putIfAbsent(row.productId, () => <String>[]);
        if (!list.contains(row.barcode)) {
          list.add(row.barcode);
        }
      }

      final items = products.map((p) {
        final combined = <String>[
          if (p.barcode.trim().isNotEmpty) p.barcode.trim(),
          ...?barcodesByProductId[p.id],
        ];
        final deduped = <String>[];
        for (final bc in combined) {
          if (bc.isNotEmpty && !deduped.contains(bc)) {
            deduped.add(bc);
          }
        }
        return {
          'id': p.id,
          'barcode': p.barcode,
          'name': p.name,
          'category_id': p.categoryId,
          'price': p.price,
          'purchase_price': p.purchasePrice,
          'price_version_id': p.priceVersionId,
          'stock': p.stock,
          'stock_unit': p.stockUnit,
          'pricing_unit': p.pricingUnit,
          'conversion_factor_numerator': p.conversionFactorNumerator,
          'conversion_factor_denominator': p.conversionFactorDenominator,
          'vat_rate': p.vatRate,
          'is_active': p.isActive,
          'barcodes': deduped,
          'updated_at': p.updatedAt.toIso8601String(),
        };
      }).toList();

      final categories = await (db.select(db.categories)
            ..orderBy([
              (c) => OrderingTerm.asc(c.createdAt),
              (c) => OrderingTerm.asc(c.id),
            ]))
          .get();
      final categoriesPayload = categories
          .map(
            (c) => {
              'id': c.id,
              'name': c.name,
              'parent_id': c.parentId,
              'is_active': c.isActive,
              'created_at': c.createdAt.toIso8601String(),
              'updated_at': c.updatedAt.toIso8601String(),
            },
          )
          .toList();

      final hasMore = isPaginated && (offset + items.length < totalCount);
      final nextOffset = offset + items.length;

      String? syncSessionId;
      if (deviceId != null && !hasMore) {
        syncSessionId = 'sync_${deviceId}_${now.microsecondsSinceEpoch}';
        await writeQueue.enqueue(() async {
          await db.into(db.productSyncSessions).insert(
                ProductSyncSessionsCompanion(
                  id: Value(syncSessionId!),
                  deviceId: Value(deviceId),
                  productCount: Value(isPaginated ? totalCount : items.length),
                  syncedAt: Value(now),
                  isAcknowledged: const Value(false),
                  createdAt: Value(now),
                ),
              );
        });
      }

      return Response.ok(
        jsonEncode({
          'status': 'OK',
          'products': items,
          'categories': categoriesPayload,
          'count': items.length,
          if (isPaginated) 'has_more': hasMore,
          if (isPaginated) 'next_offset': nextOffset,
          if (isPaginated) 'total_count': totalCount,
          'synced_at': now.toIso8601String(),
          if (syncSessionId != null) 'sync_session_id': syncSessionId,
        }),
        headers: {'content-type': 'application/json'},
      );
    });

    // 4.6. Ürün Senkronizasyon Onayı (S5A-3 Product Sync ACK - Idempotent)
    _router.post('/api/v1/products/sync-ack', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Ürün senkronizasyon onayı için yetkili bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final bodyStr = await req.readAsString();
      Map<String, dynamic> body = {};
      if (bodyStr.isNotEmpty) {
        try {
          body = jsonDecode(bodyStr) as Map<String, dynamic>;
        } catch (e) {
          stderr.writeln(
            '[WARN] İstek JSON gövdesi ayrıştırılamadı (${req.requestedUri.path}): ${e.runtimeType}',
          );
        }
      }

      final syncSessionId = body['sync_session_id'] as String?;
      if (syncSessionId == null || syncSessionId.trim().isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_REQUEST',
            'message': 'sync_session_id parametresi zorunludur.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final session = await (db.select(db.productSyncSessions)
            ..where((s) => s.id.equals(syncSessionId) & s.deviceId.equals(deviceId)))
          .getSingleOrNull();

      if (session == null) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_SYNC_SESSION',
            'message': 'Geçersiz veya bu cihaza ait olmayan senkronizasyon oturumu: $syncSessionId',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      // Idempotency: Eğer bu sync_session_id daha önce onaylanmışsa güvenle 200 OK dön
      if (session.isAcknowledged) {
        return Response.ok(
          jsonEncode({
            'status': 'ALREADY_ACKNOWLEDGED',
            'sync_session_id': syncSessionId,
            'synced_at': session.syncedAt.toIso8601String(),
            'acknowledged_at': session.acknowledgedAt?.toIso8601String(),
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final ackTime = DateTime.now();
      await writeQueue.enqueue(() async {
        await (db.update(db.productSyncSessions)..where((s) => s.id.equals(syncSessionId))).write(
              ProductSyncSessionsCompanion(
                isAcknowledged: const Value(true),
                acknowledgedAt: Value(ackTime),
              ),
            );

        final currentDev = await (db.select(db.devices)..where((d) => d.deviceId.equals(deviceId))).getSingleOrNull();
        final currentLastSync = currentDev?.lastProductSyncAt;
        if (currentLastSync == null || session.syncedAt.isAfter(currentLastSync)) {
          await (db.update(db.devices)..where((d) => d.deviceId.equals(deviceId))).write(
                DevicesCompanion(
                  lastProductSyncAt: Value(session.syncedAt),
                ),
              );
        }
      });

      return Response.ok(
        jsonEncode({
          'status': 'ACKNOWLEDGED',
          'sync_session_id': syncSessionId,
          'synced_at': session.syncedAt.toIso8601String(),
          'acknowledged_at': ackTime.toIso8601String(),
        }),
        headers: {'content-type': 'application/json'},
      );
    });

    // 4.7. Ürün Ekleme / Güncelleme Senkronizasyonu (Outbox PRODUCT_UPSERT - Idempotent)
    _router.post('/api/v1/products/upsert', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Ürün kaydı için yetkili bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final bodyStr = await req.readAsString();
      Map<String, dynamic> body;
      try {
        body = jsonDecode(bodyStr) as Map<String, dynamic>;
      } catch (_) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_JSON',
            'message': 'Geçersiz JSON formatı.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final rawClientSeq = body['client_seq'];
      if (rawClientSeq is! int || rawClientSeq <= 0) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_CLIENT_SEQ',
            'message': 'client_seq pozitif bir tamsayı (> 0) olmalıdır.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      final clientSeq = rawClientSeq;

      final productData = body['product'] as Map<String, dynamic>?;
      if (productData == null) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_PRODUCT_DATA',
            'message': 'product nesnesi zorunludur.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final prodId = productData['id'] as String?;
      final name = productData['name'] as String?;
      final price = productData['price'] as int?;
      final barcode = productData['barcode'] as String?;

      if (prodId == null || prodId.trim().isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_PRODUCT_ID',
            'message': 'Ürün kimliği (id) zorunludur.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      if (name == null || name.trim().isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_NAME',
            'message': 'Ürün adı zorunludur.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      if (price == null || price <= 0) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_PRICE',
            'message': 'Fiyat pozitif bir kuruş tamsayısı olmalıdır (> 0).',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final hasPurchasePriceField = productData.containsKey('purchase_price');
      int? incomingPurchasePrice;
      if (hasPurchasePriceField && productData['purchase_price'] != null) {
        final rawPurchase = productData['purchase_price'];
        if (rawPurchase is! int ||
            rawPurchase < 0 ||
            rawPurchase > 100000000000) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_PURCHASE_PRICE',
              'message':
                  'purchase_price negatif olmayan bir kuruş tamsayısı olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        incomingPurchasePrice = rawPurchase;
      }

      int? incomingVatRate;
      if (productData.containsKey('vat_rate') &&
          productData['vat_rate'] != null) {
        final rawVat = productData['vat_rate'];
        if (rawVat is! int || rawVat < 0 || rawVat > 100) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_VAT_RATE',
              'message': 'vat_rate 0 ile 100 arasında bir tamsayı olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        incomingVatRate = rawVat;
      }

      final hasCategoryIdField = productData.containsKey('category_id');
      String? incomingCategoryId;
      if (hasCategoryIdField && productData['category_id'] != null) {
        final rawCatId = productData['category_id'];
        if (rawCatId is! String) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_CATEGORY_ID',
              'message': 'category_id metin veya null olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        final trimmed = rawCatId.trim();
        incomingCategoryId = trimmed.isEmpty ? null : trimmed;
      }

      final operationId =
          body['operation_id'] as String? ?? 'op_prod_${deviceId}_${prodId}_$clientSeq';
      final idempotencyKey = '$deviceId:$clientSeq';
      final incomingCanonicalHash = CanonicalPayloadHasher.computeCanonicalV2(
        operationType: 'PRODUCT_UPSERT',
        body: body,
      );

      // Idempotency kontrolü (ProcessedOperations - replay & conflict önce çalışır)
      final existingOp = await (db.select(db.processedOperations)
            ..where((o) => o.idempotencyKey.equals(idempotencyKey)))
          .getSingleOrNull();

      if (existingOp != null) {
        return _evaluateExistingReceipt(
          existingOp: existingOp,
          operationType: 'PRODUCT_UPSERT',
          incomingBody: body,
          rawBody: bodyStr,
          idempotencyKey: idempotencyKey,
        );
      }

      try {
        final txResult = await writeQueue.enqueue(() async {
          return await db.transaction(() async {
            // Transaction içi tekrar kontrol
            final txReplay = await _checkExistingReceiptInTx(
              idempotencyKey: idempotencyKey,
              operationType: 'PRODUCT_UPSERT',
              incomingBody: body,
              rawBody: bodyStr,
            );
            if (txReplay != null) {
              return txReplay;
            }

            // BK-02.1 Karar 3: Katı sequence gap kontrolü
            await _assertExpectedClientSeqInTx(deviceId, clientSeq);

            final existingProduct = await (db.select(db.products)
                  ..where((p) => p.id.equals(prodId)))
                .getSingleOrNull();

            final now = DateTime.now();
            final hasBarcodesField = productData.containsKey('barcodes');
            final extraBarcodes = <String>[];
            if (hasBarcodesField && productData['barcodes'] != null) {
              final rawList = productData['barcodes'];
              if (rawList is! List) {
                throw _ValidationException(
                  400,
                  'ERR_INVALID_BARCODES',
                  'barcodes alanı metin listesi olmalıdır.',
                );
              }
              for (final entry in rawList) {
                if (entry is! String) {
                  throw _ValidationException(
                    400,
                    'ERR_INVALID_BARCODES',
                    'barcodes listesindeki tüm elemanlar metin olmalıdır.',
                  );
                }
                final clean = entry.trim();
                if (clean.isNotEmpty && !extraBarcodes.contains(clean)) {
                  extraBarcodes.add(clean);
                }
              }
            }

            // GAP-A01: `barcodes` alanını gönderen istemci ürünün TAM barkod kümesini
            // bildirir. Son barkod silindiyse (barcode boş + barcodes boş) eski barkoda
            // geri düşülmez; aksi halde silinen barkod Hub'da aktif kalır ve ürün
            // indirmesinde istemciye geri dirilirdi. Barkodsuz yeni ürünlerle aynı
            // `prodId` yer tutucusu kullanılır. `barcodes` alanı olmayan eski istemciler
            // için önceki davranış korunur.
            final effectiveBarcode = barcode?.trim().isNotEmpty == true
                ? barcode!.trim()
                : (extraBarcodes.isNotEmpty
                    ? extraBarcodes.first
                    : (hasBarcodesField ? prodId : (existingProduct?.barcode ?? prodId)));

            final allIncomingBarcodes = <String>[
              effectiveBarcode,
              for (final b in extraBarcodes)
                if (b != effectiveBarcode) b,
            ];

            // Başka bir üründe bu barkodlardan herhangi biri var mı?
            for (final candidateBc in allIncomingBarcodes) {
              final barcodeDuplicate = await (db.select(db.products)
                    ..where((p) => p.barcode.equals(candidateBc) & p.id.isNotValue(prodId)))
                  .getSingleOrNull();
              if (barcodeDuplicate != null) {
                throw _ValidationException(
                  409,
                  'ERR_DUPLICATE_BARCODE',
                  'Bu barkod ($candidateBc) başka bir üründe kayıtlı: ${barcodeDuplicate.name}',
                );
              }
              final secondaryDuplicate = await (db.select(db.productBarcodes)
                    ..where((b) =>
                        b.barcode.equals(candidateBc) & b.productId.isNotValue(prodId)))
                  .getSingleOrNull();
              if (secondaryDuplicate != null) {
                throw _ValidationException(
                  409,
                  'ERR_DUPLICATE_BARCODE',
                  'Bu barkod ($candidateBc) başka bir ürüne (${secondaryDuplicate.productId}) atanmış.',
                );
              }
            }

            final rawIncomingPv =
                (productData['price_version_id'] as String?)?.trim();
            final incomingPv =
                (rawIncomingPv != null && rawIncomingPv.isNotEmpty)
                    ? rawIncomingPv
                    : null;

            String priceVersionId;
            if (existingProduct != null) {
              if (existingProduct.price != price) {
                // Önceki aktif fiyat sürümünü tarihçede güvenceye al ve geçerlilik bitişini kapat.
                await _insertPriceHistoryVersionIfAbsentInTx(
                  productId: prodId,
                  priceVersionId: existingProduct.priceVersionId,
                  price: existingProduct.price,
                  validFrom: existingProduct.updatedAt,
                  validUntil: now,
                  createdAt: now,
                );
                await (db.update(db.productPriceHistories)
                      ..where((h) =>
                          h.productId.equals(prodId) & h.validUntil.isNull()))
                    .write(
                        ProductPriceHistoriesCompanion(validUntil: Value(now)));

                if (incomingPv != null &&
                    incomingPv != existingProduct.priceVersionId) {
                  final existingMatch = await _findPriceHistoryVersionInTx(
                    productId: prodId,
                    priceVersionId: incomingPv,
                  );
                  if (existingMatch == null || existingMatch.price == price) {
                    priceVersionId = incomingPv;
                  } else {
                    priceVersionId = 'pv_${now.microsecondsSinceEpoch}';
                  }
                } else {
                  priceVersionId = 'pv_${now.microsecondsSinceEpoch}';
                }

                await _insertPriceHistoryVersionIfAbsentInTx(
                  productId: prodId,
                  priceVersionId: priceVersionId,
                  price: price,
                  validFrom: now,
                  createdAt: now,
                );
              } else {
                priceVersionId = existingProduct.priceVersionId;
                if (incomingPv != null &&
                    incomingPv != existingProduct.priceVersionId) {
                  final existingMatch = await _findPriceHistoryVersionInTx(
                    productId: prodId,
                    priceVersionId: incomingPv,
                  );
                  if (existingMatch == null) {
                    await _insertPriceHistoryVersionIfAbsentInTx(
                      productId: prodId,
                      priceVersionId: existingProduct.priceVersionId,
                      price: existingProduct.price,
                      validFrom: existingProduct.updatedAt,
                      createdAt: now,
                    );
                    await _insertPriceHistoryVersionIfAbsentInTx(
                      productId: prodId,
                      priceVersionId: incomingPv,
                      price: price,
                      validFrom: now,
                      createdAt: now,
                    );
                    priceVersionId = incomingPv;
                  }
                }
              }

              final effectiveCategoryId = hasCategoryIdField
                  ? incomingCategoryId
                  : existingProduct.categoryId;
              final effectiveVatRate =
                  incomingVatRate ?? existingProduct.vatRate;
              if (effectiveCategoryId != null) {
                final existingCat = await (db.select(db.categories)
                      ..where((c) => c.id.equals(effectiveCategoryId)))
                    .getSingleOrNull();
                if (existingCat == null) {
                  final rawCatName =
                      (productData['category_name'] as String?)?.trim();
                  await db.into(db.categories).insert(
                        CategoriesCompanion(
                          id: Value(effectiveCategoryId),
                          name: Value(
                            (rawCatName != null && rawCatName.isNotEmpty)
                                ? rawCatName
                                : 'Genel',
                          ),
                          parentId: const Value(null),
                          isActive: const Value(true),
                          createdAt: Value(now),
                          updatedAt: Value(now),
                        ),
                        mode: InsertMode.insertOrIgnore,
                      );
                }
              }

              final effectivePurchasePrice = hasPurchasePriceField
                  ? incomingPurchasePrice
                  : existingProduct.purchasePrice;
              await (db.update(db.products)..where((p) => p.id.equals(prodId))).write(
                ProductsCompanion(
                  name: Value(name),
                  barcode: Value(effectiveBarcode),
                  categoryId: Value(effectiveCategoryId),
                  price: Value(price),
                  purchasePrice: Value(effectivePurchasePrice),
                  priceVersionId: Value(priceVersionId),
                  // Faz 7A (Owner onayı 21.11.2026): Mevcut ürünün stoğu istemcinin mutlak
                  // (bayat olabilecek) değeriyle EZİLMEZ. Stok yalnızca hareketlerle değişir:
                  // SALE_CREATE / SALE_CANCEL / SALE_REFUND / STOCK_RECEIPT.
                  stockUnit: Value(productData['stock_unit'] as String? ?? existingProduct.stockUnit),
                  pricingUnit: Value(productData['pricing_unit'] as String? ?? existingProduct.pricingUnit),
                  conversionFactorNumerator: Value(productData['conversion_factor_numerator'] as int? ?? existingProduct.conversionFactorNumerator),
                  conversionFactorDenominator: Value(productData['conversion_factor_denominator'] as int? ?? existingProduct.conversionFactorDenominator),
                  vatRate: Value(effectiveVatRate),
                  isActive: Value(productData['is_active'] as bool? ?? existingProduct.isActive),
                  updatedAt: Value(now),
                ),
              );
            } else {
              final effectiveCategoryId =
                  hasCategoryIdField ? incomingCategoryId : null;
              final effectiveVatRate = incomingVatRate ?? 20;
              if (effectiveCategoryId != null) {
                final existingCat = await (db.select(db.categories)
                      ..where((c) => c.id.equals(effectiveCategoryId)))
                    .getSingleOrNull();
                if (existingCat == null) {
                  final rawCatName =
                      (productData['category_name'] as String?)?.trim();
                  await db.into(db.categories).insert(
                        CategoriesCompanion(
                          id: Value(effectiveCategoryId),
                          name: Value(
                            (rawCatName != null && rawCatName.isNotEmpty)
                                ? rawCatName
                                : 'Genel',
                          ),
                          parentId: const Value(null),
                          isActive: const Value(true),
                          createdAt: Value(now),
                          updatedAt: Value(now),
                        ),
                        mode: InsertMode.insertOrIgnore,
                      );
                }
              }

              priceVersionId =
                  incomingPv ?? 'pv_init_${now.microsecondsSinceEpoch}';
              await db.into(db.products).insert(
                ProductsCompanion(
                  id: Value(prodId),
                  barcode: Value(effectiveBarcode),
                  name: Value(name),
                  categoryId: Value(effectiveCategoryId),
                  price: Value(price),
                  purchasePrice: Value(
                    hasPurchasePriceField ? incomingPurchasePrice : null,
                  ),
                  priceVersionId: Value(priceVersionId),
                  stock: Value(productData['stock'] as int? ?? 0),
                  stockUnit: Value(productData['stock_unit'] as String? ?? 'adet'),
                  pricingUnit: Value(productData['pricing_unit'] as String? ?? 'adet'),
                  conversionFactorNumerator: Value(productData['conversion_factor_numerator'] as int? ?? 1),
                  conversionFactorDenominator: Value(productData['conversion_factor_denominator'] as int? ?? 1),
                  vatRate: Value(effectiveVatRate),
                  isActive: Value(productData['is_active'] as bool? ?? true),
                  updatedAt: Value(now),
                ),
              );

              await _insertPriceHistoryVersionIfAbsentInTx(
                productId: prodId,
                priceVersionId: priceVersionId,
                price: price,
                validFrom: now,
                createdAt: now,
              );
            }

            // GAP-A01: Çoklu/ikincil barkodları Hub product_barcodes tablosuna atomik işle
            if (hasBarcodesField) {
              final existingBcRows = await (db.select(db.productBarcodes)
                    ..where((b) => b.productId.equals(prodId)))
                  .get();
              for (final oldRow in existingBcRows) {
                if (!allIncomingBarcodes.contains(oldRow.barcode)) {
                  await (db.update(db.productBarcodes)
                        ..where((b) => b.id.equals(oldRow.id)))
                      .write(const ProductBarcodesCompanion(
                        isActive: Value(false),
                        isPrimary: Value(false),
                      ));
                }
              }
            } else {
              await (db.update(db.productBarcodes)
                    ..where((b) => b.productId.equals(prodId)))
                  .write(const ProductBarcodesCompanion(isPrimary: Value(false)));
            }

            for (var idx = 0; idx < allIncomingBarcodes.length; idx++) {
              final bcVal = allIncomingBarcodes[idx];
              final isPrimaryBc = bcVal == effectiveBarcode;
              final existingBc = await (db.select(db.productBarcodes)
                    ..where((b) => b.barcode.equals(bcVal)))
                  .getSingleOrNull();
              if (existingBc != null) {
                await (db.update(db.productBarcodes)
                      ..where((b) => b.id.equals(existingBc.id)))
                    .write(ProductBarcodesCompanion(
                      isPrimary: Value(isPrimaryBc),
                      isActive: const Value(true),
                    ));
              } else {
                final bcRowId = isPrimaryBc
                    ? 'bc_${prodId}_primary_${now.microsecondsSinceEpoch}'
                    : 'bc_${prodId}_alt_${idx}_${now.microsecondsSinceEpoch}';
                await db.into(db.productBarcodes).insert(
                  ProductBarcodesCompanion(
                    id: Value(bcRowId),
                    productId: Value(prodId),
                    barcode: Value(bcVal),
                    isPrimary: Value(isPrimaryBc),
                    isActive: const Value(true),
                    createdAt: Value(now),
                  ),
                );
              }
            }

            final res = {
              'status': 'COMMITTED',
              'operation_type': 'PRODUCT_UPSERT',
              'device_id': deviceId,
              'client_seq': clientSeq,
              'product_id': prodId,
              'price_version_id': priceVersionId,
              'processed_at': now.toIso8601String(),
              '__hash_version': CanonicalPayloadHasher.hashVersionV2Canonical,
              '__request_hash': incomingCanonicalHash,
            };

            final encoded = await _commitReceiptAndAdvanceHwmInTx(
              operationId: operationId,
              deviceId: deviceId,
              idempotencyKey: idempotencyKey,
              clientSeq: clientSeq,
              operationType: 'PRODUCT_UPSERT',
              canonicalHash: incomingCanonicalHash,
              responsePayload: res,
              committedAt: now,
            );

            return _MutationTxResult(isReplay: false, bodyJson: encoded);
          });
        });

        return Response.ok(
          txResult.bodyJson,
          headers: {
            'content-type': 'application/json',
            if (txResult.isReplay) 'x-mms-idempotent-replay': 'true',
          },
        );
      } on _IdempotencyConflictException catch (e) {
        return _idempotencyConflictResponse(e.idempotencyKey);
      } on _IdempotencyHashUnverifiableException catch (e) {
        return _idempotencyHashUnverifiableResponse(e.idempotencyKey);
      } on _SequenceGapException catch (e) {
        return _sequenceGapResponse(e);
      } on _ValidationException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': e.code,
            'message': e.message,
          }),
          headers: {'content-type': 'application/json'},
        );
      } catch (e, stack) {
        final safeErr = SpikeServer.redactLogText('$e\n$stack');
        stderr.writeln('PRODUCT_UPSERT işlenirken beklenmeyen hata: $safeErr');
        return Response.internalServerError(
          body: jsonEncode({
            'error': 'INTERNAL_ERROR',
            'code': 'ERR_INTERNAL_SERVER_ERROR',
            'message': 'Ürün kaydedilirken sunucu hatası oluştu: ${SpikeServer.redactLogText(e.toString())}',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
    });


    // 4.7.1. Kategori Ekleme / Güncelleme Senkronizasyonu (Outbox CATEGORY_UPSERT - Idempotent, FIFO)
    _router.post('/api/v1/categories/upsert', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Kategori kaydı için yetkili bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final bodyStr = await req.readAsString();
      Map<String, dynamic> body;
      try {
        body = jsonDecode(bodyStr) as Map<String, dynamic>;
      } catch (_) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_JSON',
            'message': 'Geçersiz JSON formatı.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final rawClientSeq = body['client_seq'];
      if (rawClientSeq is! int || rawClientSeq <= 0) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_CLIENT_SEQ',
            'message': 'client_seq pozitif bir tamsayı (> 0) olmalıdır.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      final clientSeq = rawClientSeq;

      final categoryData = body['category'] as Map<String, dynamic>?;
      if (categoryData == null) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_CATEGORY_DATA',
            'message': 'category nesnesi zorunludur.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final rawCatId = categoryData['id'];
      final rawCatName = categoryData['name'];
      if (rawCatId is! String || rawCatId.trim().isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_CATEGORY_ID',
            'message': 'Kategori kimliği (id) zorunludur.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      if (rawCatName is! String || rawCatName.trim().isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_CATEGORY_NAME',
            'message': 'Kategori adı (name) zorunludur.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      final catId = rawCatId.trim();
      final catName = rawCatName.trim();

      String? parentId;
      if (categoryData.containsKey('parent_id') &&
          categoryData['parent_id'] != null) {
        final rawParent = categoryData['parent_id'];
        if (rawParent is! String) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_PARENT_CATEGORY',
              'message': 'parent_id metin veya null olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        final trimmedParent = rawParent.trim();
        parentId = trimmedParent.isEmpty ? null : trimmedParent;
      }
      if (parentId == catId) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_PARENT_CATEGORY',
            'message': 'Kategori kendi kendisinin üst kategorisi olamaz.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final rawIsActive = categoryData['is_active'];
      if (rawIsActive != null && rawIsActive is! bool) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_CATEGORY_DATA',
            'message': 'is_active boolean olmalıdır.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      final incomingIsActive = rawIsActive as bool?;

      final operationId =
          body['operation_id'] as String? ?? 'op_cat_${deviceId}_${catId}_$clientSeq';
      final idempotencyKey = '$deviceId:$clientSeq';
      final incomingCanonicalHash = CanonicalPayloadHasher.computeCanonicalV2(
        operationType: 'CATEGORY_UPSERT',
        body: body,
      );

      final existingOp = await (db.select(db.processedOperations)
            ..where((o) => o.idempotencyKey.equals(idempotencyKey)))
          .getSingleOrNull();

      if (existingOp != null) {
        return _evaluateExistingReceipt(
          existingOp: existingOp,
          operationType: 'CATEGORY_UPSERT',
          incomingBody: body,
          rawBody: bodyStr,
          idempotencyKey: idempotencyKey,
        );
      }

      try {
        final txResult = await writeQueue.enqueue(() async {
          return await db.transaction(() async {
            final txReplay = await _checkExistingReceiptInTx(
              idempotencyKey: idempotencyKey,
              operationType: 'CATEGORY_UPSERT',
              incomingBody: body,
              rawBody: bodyStr,
            );
            if (txReplay != null) {
              return txReplay;
            }

            await _assertExpectedClientSeqInTx(deviceId, clientSeq);

            if (parentId != null) {
              final parentRow = await (db.select(db.categories)
                    ..where((c) => c.id.equals(parentId!)))
                  .getSingleOrNull();
              if (parentRow == null) {
                throw _ValidationException(
                  409,
                  'ERR_PARENT_CATEGORY_NOT_FOUND',
                  'Üst kategori bulunamadı: $parentId',
                );
              }
            }

            final now = DateTime.now();
            final existingCat = await (db.select(db.categories)
                  ..where((c) => c.id.equals(catId)))
                .getSingleOrNull();

            if (existingCat != null) {
              await (db.update(db.categories)
                    ..where((c) => c.id.equals(catId)))
                  .write(
                CategoriesCompanion(
                  name: Value(catName),
                  parentId: Value(parentId),
                  isActive: Value(incomingIsActive ?? existingCat.isActive),
                  updatedAt: Value(now),
                ),
              );
            } else {
              await db.into(db.categories).insert(
                    CategoriesCompanion(
                      id: Value(catId),
                      name: Value(catName),
                      parentId: Value(parentId),
                      isActive: Value(incomingIsActive ?? true),
                      createdAt: Value(now),
                      updatedAt: Value(now),
                    ),
                  );
            }

            final res = {
              'status': 'COMMITTED',
              'operation_type': 'CATEGORY_UPSERT',
              'device_id': deviceId,
              'client_seq': clientSeq,
              'category_id': catId,
              'processed_at': now.toIso8601String(),
              '__hash_version': CanonicalPayloadHasher.hashVersionV2Canonical,
              '__request_hash': incomingCanonicalHash,
            };

            final encoded = await _commitReceiptAndAdvanceHwmInTx(
              operationId: operationId,
              deviceId: deviceId,
              idempotencyKey: idempotencyKey,
              clientSeq: clientSeq,
              operationType: 'CATEGORY_UPSERT',
              canonicalHash: incomingCanonicalHash,
              responsePayload: res,
              committedAt: now,
            );

            return _MutationTxResult(isReplay: false, bodyJson: encoded);
          });
        });

        return Response.ok(
          txResult.bodyJson,
          headers: {
            'content-type': 'application/json',
            if (txResult.isReplay) 'x-mms-idempotent-replay': 'true',
          },
        );
      } on _IdempotencyConflictException catch (e) {
        return _idempotencyConflictResponse(e.idempotencyKey);
      } on _IdempotencyHashUnverifiableException catch (e) {
        return _idempotencyHashUnverifiableResponse(e.idempotencyKey);
      } on _SequenceGapException catch (e) {
        return _sequenceGapResponse(e);
      } on _ValidationException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({
            'error': e.statusCode == 409 ? 'CONFLICT' : 'BAD_REQUEST',
            'code': e.code,
            'message': e.message,
          }),
          headers: {'content-type': 'application/json'},
        );
      } catch (e, stack) {
        final safeErr = SpikeServer.redactLogText('$e\n$stack');
        stderr.writeln('CATEGORY_UPSERT işlenirken beklenmeyen hata: $safeErr');
        return Response.internalServerError(
          body: jsonEncode({
            'error': 'INTERNAL_ERROR',
            'code': 'ERR_INTERNAL_SERVER_ERROR',
            'message':
                'Kategori kaydedilirken sunucu hatası oluştu: ${SpikeServer.redactLogText(e.toString())}',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
    });

    // 4.8. Mevcut Ürüne Stok Girişi (Outbox STOCK_RECEIPT - Delta, Idempotent, FIFO)
    // Owner onayı (21.11.2026): Mutlak stok yerine delta taşır; aynı receipt_id ikinci kez uygulanmaz.
    _router.post('/api/v1/stock/receipts', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Stok girişi için yetkili bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final bodyStr = await req.readAsString();
      final Map<String, dynamic> body;
      try {
        body = jsonDecode(bodyStr) as Map<String, dynamic>;
      } catch (_) {
        return _validationErrorResponse(
          _ValidationException(400, 'ERR_INVALID_JSON', 'Geçersiz JSON formatı.'),
        );
      }

      final rawClientSeq = body['client_seq'];
      final receiptId = (body['receipt_id'] as String?)?.trim() ?? '';
      final productId = (body['product_id'] as String?)?.trim() ?? '';
      final rawQuantity = body['quantity'];
      final unit = (body['unit'] as String?)?.trim() ?? '';
      final rawPurchase = body['unit_purchase_price'];
      final rawNote = body['note'];

      _ValidationException? invalid;
      if (rawClientSeq is! int || rawClientSeq <= 0) {
        invalid = _ValidationException(400, 'ERR_INVALID_CLIENT_SEQ', 'client_seq pozitif bir tamsayı (> 0) olmalıdır.');
      } else if (receiptId.isEmpty || receiptId.length > 128) {
        invalid = _ValidationException(400, 'ERR_INVALID_RECEIPT_ID', 'receipt_id zorunludur (en fazla 128 karakter).');
      } else if (productId.isEmpty) {
        invalid = _ValidationException(400, 'ERR_INVALID_PRODUCT_ID', 'product_id zorunludur.');
      } else if (rawQuantity is! int || rawQuantity <= 0 || rawQuantity > 1000000000) {
        invalid = _ValidationException(400, 'ERR_INVALID_QUANTITY', 'quantity pozitif milli-birim tamsayısı olmalıdır.');
      } else if (unit.isEmpty) {
        invalid = _ValidationException(400, 'ERR_INVALID_UNIT', 'unit zorunludur.');
      } else if (rawPurchase != null &&
          (rawPurchase is! int || rawPurchase < 0 || rawPurchase > 100000000000)) {
        invalid = _ValidationException(
            400, 'ERR_INVALID_PURCHASE_PRICE', 'unit_purchase_price negatif olmayan kuruş tamsayısı olmalıdır.');
      } else if (rawNote != null && (rawNote is! String || rawNote.length > 200)) {
        invalid = _ValidationException(400, 'ERR_INVALID_NOTE', 'note en fazla 200 karakterlik metin olmalıdır.');
      }
      if (invalid != null) {
        return _validationErrorResponse(invalid);
      }
      final clientSeq = rawClientSeq as int;
      final quantity = rawQuantity as int;
      final purchasePrice = rawPurchase as int?;
      final note = rawNote as String?;
      final occurredAt = DateTime.tryParse(body['occurred_at'] as String? ?? '');

      final operationId = body['operation_id'] as String? ?? 'op_stock_$receiptId';
      final idempotencyKey = '$deviceId:$clientSeq';
      final incomingCanonicalHash = CanonicalPayloadHasher.computeCanonicalV2(
        operationType: 'STOCK_RECEIPT',
        body: body,
      );

      final existingOp = await (db.select(db.processedOperations)
            ..where((o) => o.idempotencyKey.equals(idempotencyKey)))
          .getSingleOrNull();
      if (existingOp != null) {
        return _evaluateExistingReceipt(
          existingOp: existingOp,
          operationType: 'STOCK_RECEIPT',
          incomingBody: body,
          rawBody: bodyStr,
          idempotencyKey: idempotencyKey,
        );
      }

      try {
        final txResult = await writeQueue.enqueue(() async {
          return await db.transaction(() async {
            final txReplay = await _checkExistingReceiptInTx(
              idempotencyKey: idempotencyKey,
              operationType: 'STOCK_RECEIPT',
              incomingBody: body,
              rawBody: bodyStr,
            );
            if (txReplay != null) {
              return txReplay;
            }

            await _assertExpectedClientSeqInTx(deviceId, clientSeq);

            final product = await (db.select(db.products)
                  ..where((p) => p.id.equals(productId)))
                .getSingleOrNull();
            if (product == null) {
              throw _ValidationException(
                  404, 'ERR_PRODUCT_NOT_FOUND', 'Stok girişi yapılacak ürün Hub üzerinde bulunamadı: $productId');
            }
            if (product.stockUnit != unit) {
              throw _ValidationException(
                422,
                'ERR_UNIT_MISMATCH',
                'Stok girişi birimi ($unit) ürünün stok birimiyle (${product.stockUnit}) uyuşmuyor.',
              );
            }

            final now = DateTime.now();
            final existingMovement = await (db.select(db.stockMovements)
                  ..where((m) => m.id.equals(receiptId)))
                .getSingleOrNull();

            final String status;
            final int newStock;
            // Yinelenen giriş aynı operation_id ile yeni client_seq'te gelebilir; makbuz PK'sı
            // (processed_operations.operation_id) çakışmasın diye seq ile ayrıştırılır.
            var receiptOperationId = '$operationId#seq$clientSeq';
            if (existingMovement != null) {
              // Aynı stok girişi farklı client_seq ile tekrar geldi: ikinci kez UYGULANMAZ,
              // ancak FIFO kuyruğu kilitlenmesin diye makbuz yazılır ve HWM ilerler.
              final same = existingMovement.movementType == 'GIRIS' &&
                  existingMovement.productId == productId &&
                  existingMovement.quantity == quantity;
              if (!same) {
                throw _ValidationException(
                  409,
                  'ERR_STOCK_RECEIPT_CONFLICT',
                  'receipt_id ($receiptId) farklı içerikle daha önce işlenmiş; stok değiştirilmedi.',
                );
              }
              status = 'DUPLICATE_RECEIPT_IGNORED';
              newStock = product.stock;
            } else {
              receiptOperationId = operationId;
              if (product.stock > 9223372036854775807 - quantity) {
                throw _ValidationException(422, 'ERR_STOCK_OVERFLOW', 'Stok artışı tamsayı sınırını aşıyor.');
              }
              // Read-modify-write yerine SQL seviyesinde atomik delta
              await db.customUpdate(
                'UPDATE products SET stock = stock + ?, updated_at = ? WHERE id = ?;',
                variables: [
                  Variable.withInt(quantity),
                  Variable.withDateTime(now),
                  Variable.withString(productId),
                ],
                updates: {db.products},
              );
              await db.into(db.stockMovements).insert(
                    StockMovementsCompanion(
                      id: Value(receiptId),
                      productId: Value(productId),
                      quantity: Value(quantity),
                      unit: Value(unit),
                      movementType: const Value('GIRIS'),
                      referenceId: Value(receiptId),
                      purchasePrice: Value(purchasePrice),
                      note: Value(note),
                      createdAt: Value(occurredAt ?? now),
                    ),
                  );
              status = 'COMMITTED';
              newStock = product.stock + quantity;
            }

            final res = {
              'status': status,
              'operation_type': 'STOCK_RECEIPT',
              'device_id': deviceId,
              'client_seq': clientSeq,
              'receipt_id': receiptId,
              'product_id': productId,
              'new_stock': newStock,
              'processed_at': now.toIso8601String(),
              '__hash_version': CanonicalPayloadHasher.hashVersionV2Canonical,
              '__request_hash': incomingCanonicalHash,
            };

            final encoded = await _commitReceiptAndAdvanceHwmInTx(
              operationId: receiptOperationId,
              deviceId: deviceId,
              idempotencyKey: idempotencyKey,
              clientSeq: clientSeq,
              operationType: 'STOCK_RECEIPT',
              canonicalHash: incomingCanonicalHash,
              responsePayload: res,
              committedAt: now,
            );
            return _MutationTxResult(isReplay: false, bodyJson: encoded);
          });
        });

        return Response.ok(
          txResult.bodyJson,
          headers: {
            'content-type': 'application/json',
            if (txResult.isReplay) 'x-mms-idempotent-replay': 'true',
          },
        );
      } on _IdempotencyConflictException catch (e) {
        return _idempotencyConflictResponse(e.idempotencyKey);
      } on _IdempotencyHashUnverifiableException catch (e) {
        return _idempotencyHashUnverifiableResponse(e.idempotencyKey);
      } on _SequenceGapException catch (e) {
        return _sequenceGapResponse(e);
      } on _ValidationException catch (e) {
        return _validationErrorResponse(e);
      } catch (e, stack) {
        stderr.writeln(
          'STOCK_RECEIPT işlenirken beklenmeyen hata: ${SpikeServer.redactLogText('$e\n$stack')}',
        );
        return Response.internalServerError(
          body: jsonEncode({
            'error': 'INTERNAL_ERROR',
            'code': 'ERR_INTERNAL_SERVER_ERROR',
            'message': 'Stok girişi işlenirken sunucu hatası oluştu.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
    });

    // 4.8.1. Hızlı Stok Düzeltme / Fire & Kayıp (STOCK_ADJUST - Idempotent)
    _router.post('/api/v1/stock/adjustments', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Stok düzeltmesi için yetkili bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final bodyStr = await req.readAsString();
      final Map<String, dynamic> body;
      try {
        body = jsonDecode(bodyStr) as Map<String, dynamic>;
      } catch (_) {
        return _validationErrorResponse(
          _ValidationException(400, 'ERR_INVALID_JSON', 'Geçersiz JSON formatı.'),
        );
      }

      final rawClientSeq = body['client_seq'];
      final adjustmentId = (body['adjustment_id'] as String?)?.trim() ?? '';
      final productId = (body['product_id'] as String?)?.trim() ?? '';
      final rawDelta = body['delta'];
      final unit = (body['unit'] as String?)?.trim() ?? '';
      final movementType = (body['movement_type'] as String?)?.trim() ?? '';
      final rawNote = body['note'];

      _ValidationException? invalid;
      if (rawClientSeq is! int || rawClientSeq <= 0) {
        invalid = _ValidationException(
          400,
          'ERR_INVALID_CLIENT_SEQ',
          'client_seq pozitif bir tamsayı (> 0) olmalıdır.',
        );
      } else if (adjustmentId.isEmpty || adjustmentId.length > 128) {
        invalid = _ValidationException(
          400,
          'ERR_INVALID_ADJUSTMENT_ID',
          'adjustment_id zorunludur (en fazla 128 karakter).',
        );
      } else if (productId.isEmpty) {
        invalid = _ValidationException(
          400,
          'ERR_INVALID_PRODUCT_ID',
          'product_id zorunludur.',
        );
      } else if (rawDelta is! int || rawDelta == 0 || rawDelta.abs() > 1000000000) {
        invalid = _ValidationException(
          400,
          'ERR_INVALID_DELTA',
          'delta sıfırdan farklı milli-birim tamsayısı olmalıdır.',
        );
      } else if (unit.isEmpty) {
        invalid = _ValidationException(
          400,
          'ERR_INVALID_UNIT',
          'unit zorunludur.',
        );
      } else if (movementType != 'FIRE_KAYIP' && movementType != 'DUZELTME') {
        invalid = _ValidationException(
          400,
          'ERR_INVALID_MOVEMENT_TYPE',
          'movement_type FIRE_KAYIP veya DUZELTME olmalıdır.',
        );
      } else if (rawNote is! String || rawNote.trim().isEmpty || rawNote.length > 200) {
        invalid = _ValidationException(
          400,
          'ERR_INVALID_NOTE',
          'Fire/sayım düzeltmesi için açıklama (note, 1-200 karakter) zorunludur.',
        );
      }
      if (invalid != null) {
        return _validationErrorResponse(invalid);
      }

      final clientSeq = rawClientSeq as int;
      final delta = rawDelta as int;
      final note = (rawNote as String).trim();
      final occurredAt = DateTime.tryParse(body['occurred_at'] as String? ?? '');

      final operationId = body['operation_id'] as String? ?? 'op_stock_adj_$adjustmentId';
      final idempotencyKey = '$deviceId:$clientSeq';
      final incomingCanonicalHash = CanonicalPayloadHasher.computeCanonicalV2(
        operationType: 'STOCK_ADJUST',
        body: body,
      );

      final existingOp = await (db.select(db.processedOperations)
            ..where((o) => o.idempotencyKey.equals(idempotencyKey)))
          .getSingleOrNull();
      if (existingOp != null) {
        return _evaluateExistingReceipt(
          existingOp: existingOp,
          operationType: 'STOCK_ADJUST',
          incomingBody: body,
          rawBody: bodyStr,
          idempotencyKey: idempotencyKey,
        );
      }

      try {
        final txResult = await writeQueue.enqueue(() async {
          return await db.transaction(() async {
            final txReplay = await _checkExistingReceiptInTx(
              idempotencyKey: idempotencyKey,
              operationType: 'STOCK_ADJUST',
              incomingBody: body,
              rawBody: bodyStr,
            );
            if (txReplay != null) {
              return txReplay;
            }

            await _assertExpectedClientSeqInTx(deviceId, clientSeq);

            final product = await (db.select(db.products)
                  ..where((p) => p.id.equals(productId)))
                .getSingleOrNull();
            if (product == null) {
              throw _ValidationException(
                404,
                'ERR_PRODUCT_NOT_FOUND',
                'Stok düzeltmesi yapılacak ürün Hub üzerinde bulunamadı: $productId',
              );
            }
            if (product.stockUnit != unit) {
              throw _ValidationException(
                422,
                'ERR_UNIT_MISMATCH',
                'Stok düzeltme birimi ($unit) ürünün stok birimiyle (${product.stockUnit}) uyuşmuyor.',
              );
            }

            final now = DateTime.now();
            final existingMovement = await (db.select(db.stockMovements)
                  ..where((m) => m.id.equals(adjustmentId)))
                .getSingleOrNull();

            final String status;
            final int newStock;
            var receiptOperationId = '$operationId#seq$clientSeq';
            if (existingMovement != null) {
              final same = existingMovement.movementType == movementType &&
                  existingMovement.productId == productId &&
                  existingMovement.quantity == delta;
              if (!same) {
                throw _ValidationException(
                  409,
                  'ERR_STOCK_ADJUST_CONFLICT',
                  'adjustment_id ($adjustmentId) farklı içerikle daha önce işlenmiş; stok değiştirilmedi.',
                );
              }
              status = 'DUPLICATE_ADJUSTMENT_IGNORED';
              newStock = product.stock;
            } else {
              receiptOperationId = operationId;
              if (delta > 0 && product.stock > 9223372036854775807 - delta) {
                throw _ValidationException(422, 'ERR_STOCK_OVERFLOW', 'Stok artışı tamsayı sınırını aşıyor.');
              }
              if (delta < 0 && product.stock < -9223372036854775808 - delta) {
                throw _ValidationException(422, 'ERR_STOCK_UNDERFLOW', 'Stok azaltımı tamsayı sınırını aşıyor.');
              }
              await db.customUpdate(
                'UPDATE products SET stock = stock + ?, updated_at = ? WHERE id = ?;',
                variables: [
                  Variable.withInt(delta),
                  Variable.withDateTime(now),
                  Variable.withString(productId),
                ],
                updates: {db.products},
              );
              await db.into(db.stockMovements).insert(
                    StockMovementsCompanion(
                      id: Value(adjustmentId),
                      productId: Value(productId),
                      quantity: Value(delta),
                      unit: Value(unit),
                      movementType: Value(movementType),
                      referenceId: Value(adjustmentId),
                      note: Value(note),
                      createdAt: Value(occurredAt ?? now),
                    ),
                  );
              status = 'COMMITTED';
              newStock = product.stock + delta;
            }

            final res = {
              'status': status,
              'operation_type': 'STOCK_ADJUST',
              'device_id': deviceId,
              'client_seq': clientSeq,
              'adjustment_id': adjustmentId,
              'product_id': productId,
              'delta': delta,
              'movement_type': movementType,
              'new_stock': newStock,
              'processed_at': now.toIso8601String(),
              '__hash_version': CanonicalPayloadHasher.hashVersionV2Canonical,
              '__request_hash': incomingCanonicalHash,
            };

            final encoded = await _commitReceiptAndAdvanceHwmInTx(
              operationId: receiptOperationId,
              deviceId: deviceId,
              idempotencyKey: idempotencyKey,
              clientSeq: clientSeq,
              operationType: 'STOCK_ADJUST',
              canonicalHash: incomingCanonicalHash,
              responsePayload: res,
              committedAt: now,
            );
            return _MutationTxResult(isReplay: false, bodyJson: encoded);
          });
        });

        return Response.ok(
          txResult.bodyJson,
          headers: {
            'content-type': 'application/json',
            if (txResult.isReplay) 'x-mms-idempotent-replay': 'true',
          },
        );
      } on _IdempotencyConflictException catch (e) {
        return _idempotencyConflictResponse(e.idempotencyKey);
      } on _IdempotencyHashUnverifiableException catch (e) {
        return _idempotencyHashUnverifiableResponse(e.idempotencyKey);
      } on _SequenceGapException catch (e) {
        return _sequenceGapResponse(e);
      } on _ValidationException catch (e) {
        return _validationErrorResponse(e);
      } catch (e, stack) {
        stderr.writeln(
          'STOCK_ADJUST işlenirken beklenmeyen hata: ${SpikeServer.redactLogText('$e\n$stack')}',
        );
        return Response.internalServerError(
          body: jsonEncode({
            'error': 'INTERNAL_ERROR',
            'code': 'ERR_INTERNAL_SERVER_ERROR',
            'message': 'Stok düzeltmesi işlenirken sunucu hatası oluştu.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
    });

  }
}
