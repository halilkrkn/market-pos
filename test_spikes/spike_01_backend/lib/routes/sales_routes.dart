part of '../server/spike_server.dart';

extension _SalesRoutes on SpikeServer {
  void _registerSalesRoutes() {
    // 4.5.1. Çoklu Cihaz Satış Senkronizasyonu (Sales Downlink - Cursor Tabanlı)
    _router.get('/api/v1/sales', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Cihaz yetkilendirmesi zorunludur.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final queryParams = req.requestedUri.queryParameters;
      final cursor = int.tryParse(queryParams['cursor'] ?? '0') ?? 0;
      final rawLimit = int.tryParse(queryParams['limit'] ?? '50') ?? 50;
      final limit = rawLimit.clamp(1, 100);

      final salesQuery = db.select(db.sales)
        ..where((s) => s.serverSeq.isBiggerThanValue(cursor))
        ..orderBy([(s) => OrderingTerm.asc(s.serverSeq)])
        ..limit(limit);

      final salesList = await salesQuery.get();

      final results = <Map<String, dynamic>>[];
      int maxSeq = cursor;

      for (final sale in salesList) {
        final currentSeq = sale.serverSeq ?? 0;
        if (currentSeq > maxSeq) {
          maxSeq = currentSeq;
        }

        final saleItems = await (db.select(db.saleItems)..where((i) => i.saleId.equals(sale.id))).get();
        final itemsPayload = <Map<String, dynamic>>[];

        for (final item in saleItems) {
          final prod = await (db.select(db.products)..where((p) => p.id.equals(item.productId))).getSingleOrNull();
          itemsPayload.add({
            'id': item.id,
            'sale_id': item.saleId,
            'product_id': item.productId,
            'product_name': prod?.name ?? 'Ürün',
            'unit': prod?.pricingUnit ?? 'adet',
            'price_version_id': prod?.priceVersionId ?? 'pv_init',
            'unit_price': item.unitPrice,
            'quantity': item.quantity,
            'total_price': item.totalPrice,
          });
        }

        final refunds = await (db.select(db.refunds)..where((r) => r.saleId.equals(sale.id))).get();
        final refundsPayload = <Map<String, dynamic>>[];
        int totalRefundedInSale = 0;
        for (final ref in refunds) {
          totalRefundedInSale += ref.totalRefundAmount;
          final refItems = await (db.select(db.refundItems)..where((ri) => ri.refundId.equals(ref.id))).get();
          refundsPayload.add({
            'id': ref.id,
            'sale_id': ref.saleId,
            'device_id': ref.deviceId,
            'client_seq': ref.clientSeq,
            'total_refund_amount': ref.totalRefundAmount,
            'payment_method': ref.paymentMethod,
            'reason': ref.reason,
            'created_at': ref.createdAt.toIso8601String(),
            'items': refItems.map((ri) => {
              'id': ri.id,
              'refund_id': ri.refundId,
              'sale_item_id': ri.saleItemId,
              'product_id': ri.productId,
              'quantity': ri.quantity,
              'unit_price': ri.unitPrice,
              'refund_amount': ri.refundAmount,
              'product_condition': ri.productCondition,
            }).toList(),
          });
        }

        String effectiveStatus = sale.status;
        if (effectiveStatus != 'CANCELLED' &&
            effectiveStatus != 'REFUNDED' &&
            refunds.isNotEmpty) {
          if (totalRefundedInSale >= sale.totalAmount) {
            effectiveStatus = 'REFUNDED';
          } else if (totalRefundedInSale > 0) {
            effectiveStatus = 'PARTIALLY_REFUNDED';
          }
        }

        results.add({
          'id': sale.id,
          'server_seq': currentSeq,
          'device_id': sale.deviceId,
          'client_seq': sale.clientSeq,
          'total_amount': sale.totalAmount,
          'payment_method': sale.paymentMethod,
          'status': effectiveStatus,
          'cancel_reason': sale.cancelReason,
          'cancelled_at': sale.cancelledAt?.toIso8601String(),
          'created_at': sale.createdAt.toIso8601String(),
          'items': itemsPayload,
          'refunds': refundsPayload,
        });
      }

      return Response.ok(
        jsonEncode({
          'status': 'OK',
          'sales': results,
          'count': results.length,
          'cursor': cursor,
          'next_cursor': maxSeq,
          'has_more': salesList.length == limit,
        }),
        headers: {'content-type': 'application/json'},
      );
    });


    // 5. Atomik Satış ve Stok Düşümü (Idempotent)
    _router.post('/api/v1/sales', (Request req) async {
      // device_id ASLA istemci payload'ından alınmaz; kimliği doğrulanmış request context'ten alınır
      final deviceId = req.context['authenticated_device_id'] as String;
      final bodyStr = await req.readAsString();
      final Map<String, dynamic> body;
      try {
        final decoded = jsonDecode(bodyStr);
        if (decoded is! Map<String, dynamic>) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_JSON',
              'message': 'İstek gövdesi geçerli bir JSON nesnesi olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        body = decoded;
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
      final operationType = CanonicalPayloadHasher.resolveSaleOperationType(body);
      if (operationType != 'SALE_CREATE' &&
          operationType != 'SALE_CANCEL' &&
          operationType != 'SALE_REFUND') {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_UNSUPPORTED_OPERATION_TYPE',
            'message': 'Desteklenmeyen satış işlem türü: $operationType',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final operationId = body['operation_id'] as String? ?? 'op_${DateTime.now().microsecondsSinceEpoch}';
      final idempotencyKey = '$deviceId:$clientSeq';
      final incomingCanonicalHash = CanonicalPayloadHasher.computeCanonicalV2(
        operationType: operationType,
        body: body,
      );

      // A. Önce Idempotency kontrolü (Inbox defteri - replay & conflict önce çalışır)
      final existingOp = await (db.select(db.processedOperations)
            ..where((o) => o.idempotencyKey.equals(idempotencyKey)))
          .getSingleOrNull();

      if (existingOp != null) {
        return _evaluateExistingReceipt(
          existingOp: existingOp,
          operationType: operationType,
          incomingBody: body,
          rawBody: bodyStr,
          idempotencyKey: idempotencyKey,
        );
      }

      // B. FAZ 1.3.3 & BK-02.1.1: SALE_CANCEL İşlemi (Fail-Closed İş Bütünlüğü)
      if (operationType == 'SALE_CANCEL') {
        final saleId = body['sale_id'] as String?;
        final rawTargetClientSeq = body['target_client_seq'];
        if (rawTargetClientSeq != null && rawTargetClientSeq is! int) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_CANCEL_REQUEST',
              'message': 'target_client_seq tamsayı olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        final targetClientSeq = rawTargetClientSeq as int?;
        if (body.containsKey('reason') &&
            (body['reason'] is! String || (body['reason'] as String).trim().isEmpty)) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_CANCEL_REQUEST',
              'message': 'İptal gerekçesi (reason) boş olamaz.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        final reason = (body['reason'] as String?)?.trim() ?? 'İptal';

        if ((saleId == null || saleId.trim().isEmpty) && targetClientSeq == null) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_CANCEL_REQUEST',
              'message': 'sale_id veya target_client_seq belirtilmelidir.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }

        try {
          final txResult = await writeQueue.enqueue(() async {
            return await db.transaction(() async {
              final txReplay = await _checkExistingReceiptInTx(
                idempotencyKey: idempotencyKey,
                operationType: 'SALE_CANCEL',
                incomingBody: body,
                rawBody: bodyStr,
              );
              if (txReplay != null) {
                return txReplay;
              }

              // BK-02.1 Karar 3: Katı sequence gap kontrolü
              await _assertExpectedClientSeqInTx(deviceId, clientSeq);

              // BK-02.1.1: Satış bulunamazsa 404 ile transaction geri alınır
              final originalSale = await _resolveTargetSaleInTx(
                deviceId: deviceId,
                rawSaleId: saleId,
                targetClientSeq: targetClientSeq,
              );

              if (originalSale.status == 'CANCELLED') {
                throw _ValidationException(
                  409,
                  'ERR_SALE_ALREADY_CANCELLED',
                  'Bu satış (${originalSale.id}) zaten iptal edilmiştir; ikinci kez iptal edilemez.',
                );
              }
              if (originalSale.status == 'REFUNDED') {
                throw _ValidationException(
                  409,
                  'ERR_SALE_ALREADY_REFUNDED',
                  'Tamamen iade edilmiş satış (${originalSale.id}) iptal edilemez.',
                );
              }

              final saleItems = await (db.select(db.saleItems)
                    ..where((i) => i.saleId.equals(originalSale.id)))
                  .get();

              // Kısmi iade edilmiş kalemler (hem SELLABLE hem DAMAGED) tespit edilir
              final existingRefunds = await (db.select(db.refunds)
                    ..where((r) => r.saleId.equals(originalSale.id)))
                  .get();
              final refundedQtyBySaleItemId = <String, int>{};
              for (final ref in existingRefunds) {
                final refItems = await (db.select(db.refundItems)
                      ..where((ri) => ri.refundId.equals(ref.id)))
                    .get();
                for (final ri in refItems) {
                  final matched = _matchSaleItem(
                    saleItems,
                    saleItemId: ri.saleItemId,
                    productId: ri.productId,
                  );
                  if (matched != null) {
                    refundedQtyBySaleItemId[matched.id] =
                        (refundedQtyBySaleItemId[matched.id] ?? 0) + ri.quantity;
                  }
                }
              }

              if (saleItems.isNotEmpty &&
                  saleItems.every(
                    (si) => (refundedQtyBySaleItemId[si.id] ?? 0) >= si.quantity,
                  )) {
                throw _ValidationException(
                  409,
                  'ERR_SALE_ALREADY_REFUNDED',
                  'Satışın (${originalSale.id}) tüm kalemleri zaten iade edilmiştir.',
                );
              }

              const maxSafeInt = 0x7FFFFFFFFFFFFFFF;
              final updatedStocks = <String, int>{};
              final runningStockByProductId = <String, int>{};
              final stockRestores = <Map<String, dynamic>>[];

              // Doğrulama ve stok hesaplaması (yazım öncesi validasyon)
              for (var i = 0; i < saleItems.length; i++) {
                final item = saleItems[i];
                final alreadyRefunded = refundedQtyBySaleItemId[item.id] ?? 0;
                final remainingQty = item.quantity - alreadyRefunded;
                if (remainingQty <= 0) continue;

                final product = await (db.select(db.products)
                      ..where((p) => p.id.equals(item.productId)))
                    .getSingleOrNull();
                if (product == null) {
                  throw StateError(
                    'İptal edilecek satış kalemi ürünü bulunamadı: ${item.productId}',
                  );
                }

                final num = product.conversionFactorNumerator;
                final den = product.conversionFactorDenominator;
                if (num <= 0 || den <= 0) {
                  throw StateError('Geçersiz dönüşüm katsayısı ($num / $den): ${product.name}');
                }
                if (remainingQty > maxSafeInt ~/ num) {
                  throw _ValidationException(
                    400,
                    'ERR_ARITHMETIC_OVERFLOW',
                    'Birim dönüşümü çarpımında 64-bit tamsayı taşması riski: ${product.name}',
                  );
                }
                final stockDelta = (remainingQty * num) ~/ den;
                stockRestores.add({
                  'index': i,
                  'product': product,
                  'stockDelta': stockDelta,
                });
              }

              final maxSeqRow = await db.customSelect('SELECT COALESCE(MAX(server_seq), 0) as m FROM sales;').getSingle();
              final nextServerSeq = (maxSeqRow.data['m'] as int) + 1;

              await (db.update(db.sales)..where((s) => s.id.equals(originalSale.id))).write(
                SalesCompanion(
                  status: const Value('CANCELLED'),
                  cancelReason: Value(reason),
                  cancelledAt: Value(DateTime.now()),
                  serverSeq: Value(nextServerSeq),
                ),
              );

              for (final entry in stockRestores) {
                final idx = entry['index'] as int;
                final product = entry['product'] as Product;
                final stockDelta = entry['stockDelta'] as int;
                if (stockDelta > 0) {
                  await db.into(db.stockMovements).insert(
                        StockMovementsCompanion(
                          id: Value('sm_cancel_${originalSale.id}_${product.id}_${DateTime.now().microsecondsSinceEpoch}_$idx'),
                          productId: Value(product.id),
                          quantity: Value(stockDelta),
                          unit: Value(product.stockUnit),
                          movementType: const Value('SATIS_IPTALI'),
                          referenceId: Value(originalSale.id),
                        ),
                      );
                }

                final currentStock =
                    runningStockByProductId[product.id] ?? product.stock;
                final newStock = currentStock + stockDelta;
                runningStockByProductId[product.id] = newStock;
                await (db.update(db.products)..where((p) => p.id.equals(product.id)))
                    .write(ProductsCompanion(stock: Value(newStock)));
                updatedStocks[product.id] = newStock;
              }

              final committedAt = DateTime.now();
              final responsePayload = {
                'status': 'COMMITTED',
                'operation_type': 'SALE_CANCEL',
                'sale_id': originalSale.id,
                'device_id': deviceId,
                'client_seq': clientSeq,
                'reason': reason,
                'updated_stocks': updatedStocks,
                'committed_at': committedAt.toIso8601String(),
                '__hash_version': CanonicalPayloadHasher.hashVersionV2Canonical,
                '__request_hash': incomingCanonicalHash,
              };

              final encoded = await _commitReceiptAndAdvanceHwmInTx(
                operationId: operationId,
                deviceId: deviceId,
                idempotencyKey: idempotencyKey,
                clientSeq: clientSeq,
                operationType: 'SALE_CANCEL',
                canonicalHash: incomingCanonicalHash,
                responsePayload: responsePayload,
                committedAt: committedAt,
              );

              return _MutationTxResult(isReplay: false, bodyJson: encoded);
            });
          });

          if (txResult.isReplay) {
            return Response.ok(
              txResult.bodyJson,
              headers: {
                'content-type': 'application/json',
                'x-mms-idempotent-replay': 'true',
              },
            );
          }

          return Response(
            201,
            body: txResult.bodyJson,
            headers: {'content-type': 'application/json'},
          );
        } on _IdempotencyConflictException catch (e) {
          return _idempotencyConflictResponse(e.idempotencyKey);
        } on _IdempotencyHashUnverifiableException catch (e) {
          return _idempotencyHashUnverifiableResponse(e.idempotencyKey);
        } on _SequenceGapException catch (e) {
          return _sequenceGapResponse(e);
        } on _ValidationException catch (e) {
          return _validationErrorResponse(e);
        } catch (e) {
          final safeErr = SpikeServer.redactLogText(e.toString());
          stderr.writeln('[ERROR] Satış iptal transaction hatası: $safeErr');
          return Response.internalServerError(
            body: jsonEncode({
              'error': 'TRANSACTION_FAILED',
              'code': 'ERR_TRANSACTION_FAILED',
              'message': 'Sunucu tarafında işlem işlenirken hata oluştu: $safeErr',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
      }

      // C. FAZ 1.3.4 & BK-02.1.1: SALE_REFUND İşlemi (Fail-Closed Miktar/Tutar/Durum Bütünlüğü)
      if (operationType == 'SALE_REFUND') {
        final refundId = body['refund_id'] as String?;
        final saleId = body['sale_id'] as String?;
        final rawTotalRefundAmount = body['total_refund_amount'];
        final rawRefundItems = body['items'] as List?;
        final rawTargetClientSeq = body['target_client_seq'];
        if (rawTargetClientSeq != null && rawTargetClientSeq is! int) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_REFUND_REQUEST',
              'message': 'target_client_seq tamsayı olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        if (body.containsKey('reason') &&
            (body['reason'] is! String || (body['reason'] as String).trim().isEmpty)) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_REFUND_REQUEST',
              'message': 'İade gerekçesi (reason) boş olamaz.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        final reason = (body['reason'] as String?)?.trim() ?? 'İade';

        if (refundId == null ||
            refundId.trim().isEmpty ||
            rawRefundItems == null ||
            rawRefundItems.isEmpty) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_REFUND_REQUEST',
              'message': 'refund_id ve en az bir kalem içeren items listesi zorunludur.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }

        try {
          final txResult = await writeQueue.enqueue(() async {
            return await db.transaction(() async {
              final txReplay = await _checkExistingReceiptInTx(
                idempotencyKey: idempotencyKey,
                operationType: 'SALE_REFUND',
                incomingBody: body,
                rawBody: bodyStr,
              );
              if (txReplay != null) {
                return txReplay;
              }

              // BK-02.1 Karar 3: Katı sequence gap kontrolü
              await _assertExpectedClientSeqInTx(deviceId, clientSeq);

              final firstItemSaleId = rawRefundItems.first is Map
                  ? (rawRefundItems.first as Map)['sale_id'] as String?
                  : null;
              final rawSaleId = saleId ?? firstItemSaleId;
              final targetClientSeq = rawTargetClientSeq as int?;

              // BK-02.1.1: Satış bulunamazsa 404 ERR_SALE_NOT_FOUND ile rollback yapılır
              final origSale = await _resolveTargetSaleInTx(
                deviceId: deviceId,
                rawSaleId: rawSaleId,
                targetClientSeq: targetClientSeq,
              );
              final effectiveSaleId = origSale.id;

              if (origSale.status == 'CANCELLED') {
                throw _ValidationException(
                  409,
                  'ERR_SALE_ALREADY_CANCELLED',
                  'İptal edilmiş satış ($effectiveSaleId) üzerinden iade yapılamaz.',
                );
              }
              if (origSale.status == 'REFUNDED') {
                throw _ValidationException(
                  409,
                  'ERR_SALE_ALREADY_REFUNDED',
                  'Tamamen iade edilmiş satış ($effectiveSaleId) üzerinden yeni iade yapılamaz.',
                );
              }

              final saleItems = await (db.select(db.saleItems)
                    ..where((i) => i.saleId.equals(effectiveSaleId)))
                  .get();
              if (saleItems.isEmpty) {
                throw _ValidationException(
                  409,
                  'ERR_SALE_ITEMS_MISSING',
                  'Satışa ($effectiveSaleId) ait kalem bulunamadı.',
                );
              }

              final existingRefunds = await (db.select(db.refunds)
                    ..where((r) => r.saleId.equals(effectiveSaleId)))
                  .get();
              final totalAlreadyRefunded = existingRefunds.fold<int>(
                0,
                (sum, r) => sum + r.totalRefundAmount,
              );

              final refundedQtyBySaleItemId = <String, int>{};
              for (final ref in existingRefunds) {
                final refItems = await (db.select(db.refundItems)
                      ..where((ri) => ri.refundId.equals(ref.id)))
                    .get();
                for (final ri in refItems) {
                  final matched = _matchSaleItem(
                    saleItems,
                    saleItemId: ri.saleItemId,
                    productId: ri.productId,
                  );
                  if (matched != null) {
                    refundedQtyBySaleItemId[matched.id] =
                        (refundedQtyBySaleItemId[matched.id] ?? 0) + ri.quantity;
                  }
                }
              }

              if (totalAlreadyRefunded >= origSale.totalAmount ||
                  saleItems.every(
                    (si) => (refundedQtyBySaleItemId[si.id] ?? 0) >= si.quantity,
                  )) {
                throw _ValidationException(
                  409,
                  'ERR_SALE_ALREADY_REFUNDED',
                  'Satış ($effectiveSaleId) zaten tamamen iade edilmiştir.',
                );
              }

              var calculatedTotalRefundAmount = 0;
              final validatedItems = <Map<String, dynamic>>[];

              // Tüm iade kalemlerini herhangi bir DB yazımından ÖNCE doğrula
              for (var i = 0; i < rawRefundItems.length; i++) {
                final rawItem = rawRefundItems[i];
                if (rawItem is! Map<String, dynamic>) {
                  throw _ValidationException(
                    400,
                    'ERR_INVALID_REFUND_ITEM',
                    'İade kalemi geçerli bir JSON nesnesi olmalıdır.',
                  );
                }

                final pId = rawItem['product_id'] as String?;
                final rawSaleItemId = rawItem['sale_item_id'] as String?;
                final qty = rawItem['quantity'];
                if (qty is! int || qty <= 0) {
                  throw _ValidationException(
                    400,
                    'ERR_INVALID_REFUND_QUANTITY',
                    'İade miktarı pozitif bir tamsayı (> 0) olmalıdır: $qty',
                  );
                }

                final rawCondition = rawItem['product_condition'];
                if (rawCondition != null &&
                    rawCondition != 'SELLABLE' &&
                    rawCondition != 'DAMAGED') {
                  throw _ValidationException(
                    400,
                    'ERR_INVALID_PRODUCT_CONDITION',
                    'product_condition yalnızca SELLABLE veya DAMAGED olabilir: $rawCondition',
                  );
                }
                final condition = (rawCondition as String?) ?? 'SELLABLE';

                final matchedSaleItem = _matchSaleItem(
                  saleItems,
                  saleItemId: rawSaleItemId,
                  productId: pId,
                );
                if (matchedSaleItem == null) {
                  throw _ValidationException(
                    400,
                    'ERR_REFUND_ITEM_NOT_IN_SALE',
                    'İade edilmek istenen ürün ($pId) orijinal satış kalemlerinde bulunmuyor.',
                  );
                }

                final alreadyRefundedQty = refundedQtyBySaleItemId[matchedSaleItem.id] ?? 0;
                final maxReturnableQty = matchedSaleItem.quantity - alreadyRefundedQty;
                if (qty > maxReturnableQty) {
                  throw _ValidationException(
                    409,
                    'ERR_REFUND_EXCEEDS_SALE',
                    'İade miktarı ($qty), kalan iade edilebilir miktarı ($maxReturnableQty) aşıyor (product_id=${matchedSaleItem.productId}).',
                  );
                }
                refundedQtyBySaleItemId[matchedSaleItem.id] = alreadyRefundedQty + qty;

                final effectiveUnitPrice = matchedSaleItem.unitPrice;
                final providedUnitPrice = rawItem['unit_price'];
                if (providedUnitPrice != null &&
                    (providedUnitPrice is! int || providedUnitPrice != effectiveUnitPrice)) {
                  throw _ValidationException(
                    400,
                    'ERR_REFUND_UNIT_PRICE_MISMATCH',
                    'İade birim fiyatı ($providedUnitPrice), satış anı snapshot birim fiyatıyla ($effectiveUnitPrice) eşleşmiyor.',
                  );
                }

                const int maxSafeInt = 9223372036854775807;
                if (effectiveUnitPrice > 0 && qty > (maxSafeInt - 500) ~/ effectiveUnitPrice) {
                  throw _ValidationException(
                    400,
                    'ERR_INTEGER_OVERFLOW',
                    'Birim fiyat ve iade miktarı çarpımı güvenli tamsayı sınırını aşıyor.',
                  );
                }

                // Half-Up kuruş yuvarlama standardı (OD-01)
                final expectedItemRefundAmount = ((effectiveUnitPrice * qty) + 500) ~/ 1000;
                final providedRefundAmount = rawItem['refund_amount'];
                if (providedRefundAmount != null &&
                    (providedRefundAmount is! int ||
                        providedRefundAmount != expectedItemRefundAmount)) {
                  throw _ValidationException(
                    400,
                    'ERR_REFUND_AMOUNT_MISMATCH',
                    'Kalem iade tutarı ($providedRefundAmount), Half-Up beklenen tutarla ($expectedItemRefundAmount) eşleşmiyor.',
                  );
                }

                if (calculatedTotalRefundAmount > maxSafeInt - expectedItemRefundAmount) {
                  throw _ValidationException(
                    400,
                    'ERR_INTEGER_OVERFLOW',
                    'Toplam iade tutarı güvenli tamsayı sınırını aşıyor.',
                  );
                }
                calculatedTotalRefundAmount += expectedItemRefundAmount;

                final product = await (db.select(db.products)
                      ..where((p) => p.id.equals(matchedSaleItem.productId)))
                    .getSingleOrNull();
                if (product == null) {
                  throw StateError(
                    'İade kalemine ait ürün bulunamadı: ${matchedSaleItem.productId}',
                  );
                }

                final num = product.conversionFactorNumerator;
                final den = product.conversionFactorDenominator;
                if (num <= 0 || den <= 0) {
                  throw StateError('Geçersiz dönüşüm katsayısı ($num / $den): ${product.name}');
                }
                if (qty > maxSafeInt ~/ num) {
                  throw _ValidationException(
                    400,
                    'ERR_ARITHMETIC_OVERFLOW',
                    'Birim dönüşümü çarpımında 64-bit tamsayı taşması riski: ${product.name}',
                  );
                }
                if ((qty * num) % den != 0) {
                  throw _ValidationException(
                    400,
                    'ERR_UNIT_CONVERSION_PRECISION_LOSS',
                    'İade miktarı ($qty) ürünün dönüşüm katsayısı ($num/$den) ile tam bölünemediği için stok hassasiyet kaybı oluştu: ${product.name}',
                  );
                }
                final stockDelta = (qty * num) ~/ den;

                validatedItems.add({
                  'index': i,
                  'saleItem': matchedSaleItem,
                  'qty': qty,
                  'unitPrice': effectiveUnitPrice,
                  'refundAmount': expectedItemRefundAmount,
                  'condition': condition,
                  'product': product,
                  'stockDelta': stockDelta,
                });
              }

              if (rawTotalRefundAmount is! int || rawTotalRefundAmount <= 0) {
                throw _ValidationException(
                  400,
                  'ERR_INVALID_REFUND_TOTAL',
                  'total_refund_amount pozitif bir tamsayı (> 0) olmalıdır.',
                );
              }
              final totalRefundAmount = rawTotalRefundAmount;

              if (totalRefundAmount != calculatedTotalRefundAmount) {
                throw _ValidationException(
                  400,
                  'ERR_REFUND_TOTAL_MISMATCH',
                  'Toplam iade tutarı ($totalRefundAmount), kalem iade toplamlarıyla ($calculatedTotalRefundAmount) eşleşmiyor.',
                );
              }

              if (totalAlreadyRefunded + totalRefundAmount > origSale.totalAmount) {
                throw _ValidationException(
                  409,
                  'ERR_REFUND_EXCEEDS_SALE',
                  'Kümülatif iade tutarı (${totalAlreadyRefunded + totalRefundAmount}), satış toplam tutarını (${origSale.totalAmount}) aşıyor.',
                );
              }

              // Bütün doğrulamalar geçti — atomik yazımlar
              final now = DateTime.now();
              final updatedStocks = <String, int>{};
              final runningStockByProductId = <String, int>{};
              final maxSeqRow = await db.customSelect('SELECT COALESCE(MAX(server_seq), 0) as m FROM sales;').getSingle();
              final nextServerSeq = (maxSeqRow.data['m'] as int) + 1;

              await db.into(db.refunds).insert(
                RefundsCompanion(
                  id: Value(refundId.trim()),
                  saleId: Value(effectiveSaleId),
                  deviceId: Value(deviceId),
                  clientSeq: Value(clientSeq),
                  totalRefundAmount: Value(totalRefundAmount),
                  paymentMethod: Value(origSale.paymentMethod),
                  reason: Value(reason),
                  createdAt: Value(now),
                ),
              );

              for (final entry in validatedItems) {
                final idx = entry['index'] as int;
                final matchedSaleItem = entry['saleItem'] as SaleItem;
                final qty = entry['qty'] as int;
                final unitPrice = entry['unitPrice'] as int;
                final itemRefundAmount = entry['refundAmount'] as int;
                final condition = entry['condition'] as String;
                final product = entry['product'] as Product;
                final stockDelta = entry['stockDelta'] as int;

                await db.into(db.refundItems).insert(
                  RefundItemsCompanion(
                    id: Value('refitem_${refundId.trim()}_${matchedSaleItem.productId}_${now.microsecondsSinceEpoch}_$idx'),
                    refundId: Value(refundId.trim()),
                    saleItemId: Value(matchedSaleItem.id),
                    productId: Value(matchedSaleItem.productId),
                    quantity: Value(qty),
                    unitPrice: Value(unitPrice),
                    refundAmount: Value(itemRefundAmount),
                    productCondition: Value(condition),
                    createdAt: Value(now),
                  ),
                );

                if (condition == 'SELLABLE') {
                  await db.into(db.stockMovements).insert(
                        StockMovementsCompanion(
                          id: Value('sm_ref_${refundId.trim()}_${product.id}_${now.microsecondsSinceEpoch}_$idx'),
                          productId: Value(product.id),
                          quantity: Value(stockDelta),
                          unit: Value(product.stockUnit),
                          movementType: const Value('MUSTERI_IADESI'),
                          referenceId: Value(refundId.trim()),
                        ),
                      );

                  final baseStock = runningStockByProductId[product.id] ?? product.stock;
                  final newStock = baseStock + stockDelta;
                  runningStockByProductId[product.id] = newStock;
                  await (db.update(db.products)..where((p) => p.id.equals(product.id)))
                      .write(ProductsCompanion(stock: Value(newStock)));
                  updatedStocks[product.id] = newStock;
                } else {
                  await db.into(db.stockMovements).insert(
                        StockMovementsCompanion(
                          id: Value('sm_fire_${refundId.trim()}_${product.id}_${now.microsecondsSinceEpoch}_$idx'),
                          productId: Value(product.id),
                          quantity: Value(stockDelta),
                          unit: Value(product.stockUnit),
                          movementType: const Value('FIRE_KAYIP'),
                          referenceId: Value(refundId.trim()),
                        ),
                      );
                }
              }

              final allItemsFullyRefunded = saleItems.every(
                (si) => (refundedQtyBySaleItemId[si.id] ?? 0) >= si.quantity,
              );
              final newStatus =
                  (allItemsFullyRefunded || (totalAlreadyRefunded + totalRefundAmount) >= origSale.totalAmount)
                      ? 'REFUNDED'
                      : 'PARTIALLY_REFUNDED';

              await (db.update(db.sales)..where((s) => s.id.equals(effectiveSaleId))).write(
                SalesCompanion(
                  serverSeq: Value(nextServerSeq),
                  status: Value(newStatus),
                ),
              );

              final committedAt = DateTime.now();
              final responsePayload = {
                'status': 'COMMITTED',
                'operation_type': 'SALE_REFUND',
                'refund_id': refundId.trim(),
                'sale_id': effectiveSaleId,
                'device_id': deviceId,
                'client_seq': clientSeq,
                'total_refund_amount': totalRefundAmount,
                'reason': reason,
                'updated_stocks': updatedStocks,
                'committed_at': committedAt.toIso8601String(),
                '__hash_version': CanonicalPayloadHasher.hashVersionV2Canonical,
                '__request_hash': incomingCanonicalHash,
              };

              final encoded = await _commitReceiptAndAdvanceHwmInTx(
                operationId: operationId,
                deviceId: deviceId,
                idempotencyKey: idempotencyKey,
                clientSeq: clientSeq,
                operationType: 'SALE_REFUND',
                canonicalHash: incomingCanonicalHash,
                responsePayload: responsePayload,
                committedAt: committedAt,
              );

              return _MutationTxResult(isReplay: false, bodyJson: encoded);
            });
          });

          if (txResult.isReplay) {
            return Response.ok(
              txResult.bodyJson,
              headers: {
                'content-type': 'application/json',
                'x-mms-idempotent-replay': 'true',
              },
            );
          }

          return Response(
            201,
            body: txResult.bodyJson,
            headers: {'content-type': 'application/json'},
          );
        } on _IdempotencyConflictException catch (e) {
          return _idempotencyConflictResponse(e.idempotencyKey);
        } on _IdempotencyHashUnverifiableException catch (e) {
          return _idempotencyHashUnverifiableResponse(e.idempotencyKey);
        } on _SequenceGapException catch (e) {
          return _sequenceGapResponse(e);
        } on _ValidationException catch (e) {
          return _validationErrorResponse(e);
        } catch (e) {
          final safeErr = SpikeServer.redactLogText(e.toString());
          stderr.writeln('[ERROR] Kısmi iade transaction hatası: $safeErr');
          return Response.internalServerError(
            body: jsonEncode({
              'error': 'TRANSACTION_FAILED',
              'code': 'ERR_TRANSACTION_FAILED',
              'message': 'Sunucu tarafında işlem işlenirken hata oluştu: $safeErr',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
      }

      // D. FAZ 1.2 / 1.3: Normal Satış (SALE_CREATE)
      final rawTotalAmount = body['total_amount'];
      if (rawTotalAmount is! int || rawTotalAmount <= 0 || rawTotalAmount > 100000000000) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_TOTAL_AMOUNT',
            'message': 'total_amount pozitif ve geçerli bir tamsayı olmalıdır.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      final totalAmount = rawTotalAmount;

      final rawItems = body['items'];
      if (rawItems is! List || rawItems.isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_ITEMS',
            'message': 'Satış en az bir kalem içermelidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      final items = rawItems;
      final rawPaymentMethod = body['payment_method'];

      // Kanonik ödeme yöntemi doğrulaması:
      // Yeni satışlarda yalnız 'CASH' ve 'CARD' kabul edilir; eksik, null, metin dışı
      // veya geçersiz/eski ('CREDIT_CARD', 'NAKIT') değerler asla sessizce 'CASH' yapılmaz.
      if (!PaymentMethod.isCanonical(rawPaymentMethod)) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_PAYMENT_METHOD',
            'message': 'Geçersiz veya eksik payment_method değeri. Yalnızca "CASH" veya "CARD" kabul edilir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      final paymentMethod = PaymentMethod.parse(rawPaymentMethod).code;

      // B. Yeni işlem: Tekil yazıcı kuyruğunda atomik transaction işlet
      try {
        final txResult = await writeQueue.enqueue(() async {
          return await db.transaction(() async {
            final txReplay = await _checkExistingReceiptInTx(
              idempotencyKey: idempotencyKey,
              operationType: 'SALE_CREATE',
              incomingBody: body,
              rawBody: bodyStr,
            );
            if (txReplay != null) {
              return txReplay;
            }

            // BK-02.1 Karar 3: Katı sequence gap kontrolü
            await _assertExpectedClientSeqInTx(deviceId, clientSeq);

            int calculatedTotalAmount = 0;
            final itemValidations = <Map<String, dynamic>>[];

            for (final item in items) {
              if (item is! Map<String, dynamic>) {
                throw _ValidationException(400, 'ERR_INVALID_ITEM_FORMAT', 'Kalem formatı geçersiz.');
              }
              final pId = item['product_id'] as String?;
              final qty = item['quantity'] as int?;
              final uPrice = item['unit_price'] as int?;
              final tPrice = item['total_price'] as int?;
              final priceVersionId = item['price_version_id'] as String?;

              if (pId == null || pId.isEmpty) {
                throw _ValidationException(400, 'ERR_INVALID_PRODUCT_ID', 'Geçersiz ürün kimliği.');
              }
              if (qty == null || qty <= 0 || qty > 1000000000) {
                throw _ValidationException(400, 'ERR_INVALID_QUANTITY', 'Miktar pozitif ve geçerli bir tamsayı olmalıdır (> 0): $qty');
              }
              if (uPrice == null || uPrice < 0 || uPrice > 100000000000) {
                throw _ValidationException(400, 'ERR_INVALID_PRICE', 'Birim fiyat negatif veya aşırı büyük olamaz: $uPrice');
              }
              if (tPrice == null || tPrice < 0 || tPrice > 9223372036854775807) {
                throw _ValidationException(400, 'ERR_INVALID_TOTAL_PRICE', 'Satır tutarı negatif olamaz: $tPrice');
              }

              // S5A-3: Çarpım öncesi Integer Overflow kontrolü (Dart 64-bit int)
              const int maxSafeInt = 9223372036854775807;
              if (uPrice > 0 && qty > (maxSafeInt - 500) ~/ uPrice) {
                throw _ValidationException(400, 'ERR_INTEGER_OVERFLOW', 'Birim fiyat ve miktar çarpımı güvenli tamsayı sınırını aşıyor.');
              }

              final product = await (db.select(db.products)..where((p) => p.id.equals(pId))).getSingleOrNull();
              if (product == null) {
                throw StateError('Ürün bulunamadı: $pId. Satış transactionı iptal edildi.');
              }

              // S5A-3 (Topic 1): Fiyat Snapshot ve Fiyat Sürümü Doğrulaması
              if (priceVersionId == null || priceVersionId == product.priceVersionId) {
                // İstemci güncel fiyat sürümünü veya varsayılanı kullanıyorsa güncel fiyatla birebir eşleşmeli
                if (uPrice != product.price) {
                  throw _ValidationException(
                    400,
                    'ERR_UNRECOGNIZED_PRICE',
                    'Ürün ($pId) fiyatı ($uPrice) geçerli fiyat sürümü (${product.price}) ile uyuşmuyor.',
                  );
                }
              } else {
                // Belirtilen fiyat sürümü için geçmiş fiyat defteri doğrulaması
                final historyMatch = await _findPriceHistoryVersionInTx(
                  productId: pId,
                  priceVersionId: priceVersionId,
                );

                if (historyMatch == null) {
                  throw _ValidationException(
                    400,
                    'ERR_UNRECOGNIZED_PRICE_VERSION',
                    'Bilinmeyen veya ürünle eşleşmeyen fiyat sürümü: $priceVersionId (Ürün: $pId)',
                  );
                }

                if (uPrice != historyMatch.price) {
                  throw _ValidationException(
                    400,
                    'ERR_PRICE_MISMATCH',
                    'Ürün ($pId) fiyatı ($uPrice) belirtilen fiyat sürümü (${historyMatch.price}) ile uyuşmuyor.',
                  );
                }

                // Cihazın bu fiyat sürümünü kullanabilirliğini doğrula:
                // Cihazın son ürün senkronizasyon zamanı, fiyatın geçerlilik bitişinden (validUntil) sonra ise bu sürümü kullanamaz!
                final device = await (db.select(db.devices)..where((d) => d.deviceId.equals(deviceId))).getSingleOrNull();
                if (historyMatch.validUntil != null && device != null && device.lastProductSyncAt != null) {
                  if (device.lastProductSyncAt!.isAfter(historyMatch.validUntil!)) {
                    throw _ValidationException(
                      400,
                      'ERR_PRICE_VERSION_EXPIRED_FOR_DEVICE',
                      'Fiyat sürümü ($priceVersionId) bu cihaz için geçerli değildir; cihaz daha yeni bir ürün senkronizasyonu almıştır.',
                    );
                  }
                }
              }

              // S5A-3 (Topic 3): Tek Miktar Sözleşmesi — Miktar her zaman scale=1000'dir.
              // Geriye uyumluluk veya tahmin mantığı olmaksızın katı standart sözleşme formülü:
              final expectedTotalPrice = ((uPrice * qty) + 500) ~/ 1000;
              if (tPrice != expectedTotalPrice) {
                throw _ValidationException(
                  400,
                  'ERR_ITEM_TOTAL_MISMATCH',
                  'Satır tutarı hatalı. Gönderilen: $tPrice, beklenen (scale=1000): $expectedTotalPrice',
                );
              }

              // Toplam sepet tutarı ekleme öncesi overflow kontrolü
              if (calculatedTotalAmount > maxSafeInt - tPrice) {
                throw _ValidationException(400, 'ERR_INTEGER_OVERFLOW', 'Toplam sepet tutarı güvenli tamsayı sınırını aşıyor.');
              }
              calculatedTotalAmount += tPrice;

              // Birim ve Stok Dönüşümü (scale=1000 milli-birim)
              final num = product.conversionFactorNumerator;
              final den = product.conversionFactorDenominator;
              if (num <= 0 || den <= 0) {
                throw StateError('Geçersiz dönüşüm katsayısı ($num / $den): ${product.name}');
              }

              // Çarpım öncesi overflow kontrolü
              if (num > 0 && qty > maxSafeInt ~/ num) {
                throw _ValidationException(400, 'ERR_INTEGER_OVERFLOW', 'Miktar ve birim katsayısı çarpımı güvenli tamsayı sınırını aşıyor.');
              }

              final prodMilli = qty * num;
              if (prodMilli % den != 0) {
                throw _ValidationException(
                  400,
                  'ERR_UNIT_CONVERSION_PRECISION_LOSS',
                  'Miktar ($qty) ürün stok birimine (${product.stockUnit}) kayıpsız dönüştürülemiyor.',
                );
              }
              final stockDelta = prodMilli ~/ den;

              itemValidations.add({
                'product': product,
                'pId': pId,
                'qty': qty,
                'uPrice': uPrice,
                'tPrice': tPrice,
                'stockDelta': stockDelta,
              });
            }

            // Toplam sepet tutarı kontrolü
            if (calculatedTotalAmount != totalAmount) {
              throw _ValidationException(
                400,
                'ERR_TOTAL_AMOUNT_MISMATCH',
                'Sepet toplam tutarı hatalı. Gönderilen: $totalAmount, satır toplamları: $calculatedTotalAmount',
              );
            }

            final saleId = 'sale_${DateTime.now().microsecondsSinceEpoch}';
            final maxSeqRow = await db.customSelect('SELECT COALESCE(MAX(server_seq), 0) as m FROM sales;').getSingle();
            final nextServerSeq = (maxSeqRow.data['m'] as int) + 1;

            await db.into(db.sales).insert(
                  SalesCompanion(
                    id: Value(saleId),
                    deviceId: Value(deviceId),
                    clientSeq: Value(clientSeq),
                    totalAmount: Value(totalAmount),
                    paymentMethod: Value(paymentMethod),
                    serverSeq: Value(nextServerSeq),
                    status: const Value('COMPLETED'),
                  ),
                );

            final simulatedDelayMs = body['simulated_delay_ms'] as int? ?? 0;
            if (simulatedDelayMs > 0) {
              await Future.delayed(Duration(milliseconds: simulatedDelayMs));
            }

            final updatedStocks = <String, int>{};
            for (final item in itemValidations) {
              final product = item['product'] as Product;
              final pId = item['pId'] as String;
              final qty = item['qty'] as int;
              final uPrice = item['uPrice'] as int;
              final tPrice = item['tPrice'] as int;
              final stockDelta = item['stockDelta'] as int;

              await db.into(db.saleItems).insert(
                    SaleItemsCompanion(
                      id: Value('item_${DateTime.now().microsecondsSinceEpoch}_$pId'),
                      saleId: Value(saleId),
                      productId: Value(pId),
                      quantity: Value(qty),
                      unitPrice: Value(uPrice),
                      totalPrice: Value(tPrice),
                    ),
                  );

              await db.into(db.stockMovements).insert(
                    StockMovementsCompanion(
                      id: Value('sm_${DateTime.now().microsecondsSinceEpoch}_$pId'),
                      productId: Value(pId),
                      quantity: Value(-stockDelta),
                      unit: Value(product.stockUnit),
                      movementType: const Value('SATIS'),
                      referenceId: Value(saleId),
                    ),
                  );

              // S5A-2: Fiziksel satış stok yetersizliği nedeniyle ASLA reddedilmez;
              // eksiye düşebilir ve stok hareketi negatif olarak kaydedilir.
              final currentStock = product.stock;
              final newStock = currentStock - stockDelta;

              await (db.update(db.products)..where((p) => p.id.equals(pId)))
                  .write(ProductsCompanion(stock: Value(newStock)));
              updatedStocks[pId] = newStock;
            }

            final committedAt = DateTime.now();
            final responsePayload = {
              'status': 'COMMITTED',
              'operation_type': 'SALE_CREATE',
              'sale_id': saleId,
              'device_id': deviceId,
              'client_seq': clientSeq,
              'total_amount': totalAmount,
              'updated_stocks': updatedStocks,
              'committed_at': committedAt.toIso8601String(),
              '__hash_version': CanonicalPayloadHasher.hashVersionV2Canonical,
              '__request_hash': incomingCanonicalHash,
            };

            final encoded = await _commitReceiptAndAdvanceHwmInTx(
              operationId: operationId,
              deviceId: deviceId,
              idempotencyKey: idempotencyKey,
              clientSeq: clientSeq,
              operationType: 'SALE_CREATE',
              canonicalHash: incomingCanonicalHash,
              responsePayload: responsePayload,
              committedAt: committedAt,
            );

            return _MutationTxResult(isReplay: false, bodyJson: encoded);
          });
        });

        if (txResult.isReplay) {
          return Response.ok(
            txResult.bodyJson,
            headers: {
              'content-type': 'application/json',
              'x-mms-idempotent-replay': 'true',
            },
          );
        }

        // S5A-2: Commit-before-ACK (Drift SQLite transaction tamamlandıktan sonra 201 Created döner)
        return Response(
          201,
          body: txResult.bodyJson,
          headers: {'content-type': 'application/json'},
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
      } catch (e) {
        stderr.writeln(
          '[ERROR] Satış transaction hatası: ${e.runtimeType} -> ${SpikeServer.redactLogText(e.toString())}',
        );
        return Response.internalServerError(
          body: jsonEncode({
            'error': 'TRANSACTION_FAILED',
            'code': 'ERR_TRANSACTION_FAILED',
            'message': 'İşlem sunucu hatası nedeniyle tamamlanamadı.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
    });

    // 5.1. BK-02.1: Authenticated Cihaz Sequence / High-Water Mark Durumu (Salt-Okunur)
    _router.get('/api/v1/sync/device-state', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Cihaz senkronizasyon durumu için yetkili bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final snapshot = await DeviceSequenceInspector.inspectDevice(db, deviceId);
      final hwm = snapshot.hwmSummary;
      final restoreEpoch = await _readRestoreEpoch();
      final rawRole =
          (req.context['authenticated_device_role'] as String?)?.toUpperCase();
      final canonicalRole = rawRole == 'OWNER' ? 'OWNER' : 'CASHIER';

      return Response.ok(
        jsonEncode({
          'device_id': deviceId,
          'role': canonicalRole,
          'tenant_id': tenantId,
          'store_id': storeId,
          'hub_id': hubId,
          'restore_epoch': restoreEpoch,
          'high_water_mark_seq': hwm.contiguousHwm,
          'max_seen_client_seq': hwm.maxSeenClientSeq,
          'expected_next_client_seq': hwm.expectedNextClientSeq,
          'committed_operation_count': hwm.committedOperationCount,
          'has_sequence_gaps': hwm.hasSequenceGaps,
          'missing_seq_sample': hwm.missingSeqSample,
          'unverifiable_receipt_count': snapshot.unverifiableReceiptCount,
          'latest_server_sale_seq': snapshot.latestServerSaleSeq,
          'last_committed_at': snapshot.lastCommittedAt?.toIso8601String(),
          'server_time': DateTime.now().toUtc().toIso8601String(),
        }),
        headers: {'content-type': 'application/json'},
      );
    });

    // 5.1b. K-05: Authenticated & TLS-Pinned Live Drive Sync Konfigürasyonu Teslimi
    _router.get('/api/v1/sync/live-drive-config', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Live Drive yapılandırması için yetkili bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final devices = await (db.select(db.devices)
            ..orderBy([(d) => OrderingTerm.asc(d.deviceId)]))
          .get();
      final devicesJson = devices
          .map((d) => <String, dynamic>{
                'device_id': d.deviceId,
                'tenant_id': tenantId,
                'store_id': storeId,
                'status': (d.isActive && d.isConfirmed) ? 'ACTIVE' : 'REVOKED',
                'updated_at':
                    (d.lastUsedAt ?? d.createdAt).toUtc().toIso8601String(),
              })
          .toList();

      return Response.ok(
        jsonEncode({
          'version': 1,
          'tenant_id': tenantId,
          'store_id': storeId,
          'hub_id': hubId,
          'live_sync_secret': liveDriveSecretManager.secret,
          'authorized_devices': devicesJson,
          'server_time': DateTime.now().toUtc().toIso8601String(),
        }),
        headers: {
          'content-type': 'application/json',
          'cache-control': 'no-store',
        },
      );
    });

    // 5.2. BK-02.1: Authenticated İşlem Makbuzları Sorgulama (Salt-Okunur, Cihaz İzolasyonlu)
    _router.post('/api/v1/sync/receipts', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Makbuz sorgulama için yetkili bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final bodyStr = await req.readAsString();
      final Map<String, dynamic> body;
      try {
        final decoded = jsonDecode(bodyStr);
        if (decoded is! Map<String, dynamic>) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_JSON',
              'message': 'İstek gövdesi geçerli bir JSON nesnesi olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        body = decoded;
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

      // İsteğe bağlı olarak gövdede device_id belirtilmişse kimliği doğrulanmış cihazla uyuşması zorunludur
      final requestedDeviceId = body['device_id'];
      if (requestedDeviceId != null && requestedDeviceId.toString().trim() != deviceId) {
        return Response(
          403,
          body: jsonEncode({
            'error': 'FORBIDDEN',
            'code': 'ERR_DEVICE_ID_MISMATCH',
            'message': 'Başka bir cihazın işlem makbuzları sorgulanamaz.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final rawClientSeqs = body['client_seqs'];
      if (rawClientSeqs is! List) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_CLIENT_SEQS',
            'message': 'client_seqs alanı pozitif tamsayılardan oluşan bir liste olmalıdır.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      if (rawClientSeqs.length > 500) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_RECEIPTS_BATCH_TOO_LARGE',
            'message': 'Tek istekte en fazla 500 client_seq makbuzu sorgulanabilir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final uniqueSeqs = <int>[];
      final seenSeqs = <int>{};
      for (final rawSeq in rawClientSeqs) {
        if (rawSeq is! int || rawSeq <= 0) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_CLIENT_SEQS',
              'message': 'client_seqs listesindeki tüm değerler pozitif tamsayı (> 0) olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        if (seenSeqs.add(rawSeq)) {
          uniqueSeqs.add(rawSeq);
        }
      }

      final snapshot = await DeviceSequenceInspector.inspectDevice(db, deviceId);
      final hwm = snapshot.hwmSummary;

      final receipts = <Map<String, dynamic>>[];
      if (uniqueSeqs.isNotEmpty) {
        final uniqueKeys = uniqueSeqs.map((s) => '$deviceId:$s').toList();
        final matchedOps = await (db.select(db.processedOperations)
              ..where((o) =>
                  o.deviceId.equals(deviceId) &
                  (o.clientSeq.isIn(uniqueSeqs) | o.idempotencyKey.isIn(uniqueKeys))))
            .get();

        final bySeq = <int, ProcessedOperation>{};
        for (final op in matchedOps) {
          if (op.clientSeq != null && op.clientSeq! > 0) {
            bySeq[op.clientSeq!] = op;
          } else {
            final sepIdx = op.idempotencyKey.lastIndexOf(':');
            if (sepIdx > 0 && sepIdx < op.idempotencyKey.length - 1) {
              final parsed = int.tryParse(op.idempotencyKey.substring(sepIdx + 1));
              if (parsed != null && parsed > 0) {
                bySeq.putIfAbsent(parsed, () => op);
              }
            }
          }
        }

        for (final seq in uniqueSeqs) {
          final op = bySeq[seq];
          if (op == null) {
            receipts.add({
              'client_seq': seq,
              'status': 'NOT_FOUND',
              'is_hash_verifiable': false,
            });
            continue;
          }

          final hasValidHash = CanonicalPayloadHasher.isValidSha256Hex(op.requestHash);
          final hasVersion = op.hashVersion != null && op.hashVersion!.trim().isNotEmpty;
          final verifiable = hasValidHash && hasVersion;

          if (!verifiable) {
            receipts.add({
              'client_seq': seq,
              'status': 'UNVERIFIABLE_LEGACY',
              'operation_id': op.operationId,
              'operation_type': op.operationType,
              'request_hash': null,
              'hash_version': null,
              'is_hash_verifiable': false,
              'processed_at': op.processedAt.toIso8601String(),
            });
          } else {
            receipts.add({
              'client_seq': seq,
              'status': 'FOUND',
              'operation_id': op.operationId,
              'operation_type': op.operationType,
              'request_hash': op.requestHash,
              'hash_version': op.hashVersion,
              'is_hash_verifiable': true,
              'processed_at': op.processedAt.toIso8601String(),
            });
          }
        }
      }

      final restoreEpoch = await _readRestoreEpoch();
      return Response.ok(
        jsonEncode({
          'device_id': deviceId,
          'tenant_id': tenantId,
          'store_id': storeId,
          'hub_id': hubId,
          'restore_epoch': restoreEpoch,
          'high_water_mark_seq': hwm.contiguousHwm,
          'max_seen_client_seq': hwm.maxSeenClientSeq,
          'expected_next_client_seq': hwm.expectedNextClientSeq,
          'has_sequence_gaps': hwm.hasSequenceGaps,
          'receipts': receipts,
          'server_time': DateTime.now().toUtc().toIso8601String(),
        }),
        headers: {'content-type': 'application/json'},
      );
    });
  }
}
