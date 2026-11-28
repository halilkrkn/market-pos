import 'dart:convert';
import 'dart:io';

import 'package:mms_client_storage/mms_client_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _AdjustScriptedTransport
    implements SyncTransport, StockAdjustmentSyncTransport {
  final List<String> calls = [];
  final List<Map<String, dynamic>> adjustPayloads = [];

  @override
  Future<SyncResponse> postSale({
    required String hubUrl,
    required String token,
    required String payload,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 200, body: jsonEncode({'status': 'COMMITTED'}));

  @override
  Future<SyncResponse> postProductUpsert({
    required String hubUrl,
    required String token,
    required String payload,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    calls.add('product');
    return SyncResponse(statusCode: 200, body: jsonEncode({'status': 'OK'}));
  }

  @override
  Future<SyncResponse> postStockReceipt({
    required String hubUrl,
    required String token,
    required String payload,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 200, body: jsonEncode({'status': 'COMMITTED'}));

  @override
  Future<SyncResponse> postStockAdjustment({
    required String hubUrl,
    required String token,
    required String payload,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    calls.add('stock_adjust');
    adjustPayloads.add(jsonDecode(payload) as Map<String, dynamic>);
    return SyncResponse(statusCode: 200, body: jsonEncode({'status': 'COMMITTED'}));
  }

  @override
  Future<SyncResponse> getProducts({
    required String hubUrl,
    required String token,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 200, body: jsonEncode({'products': []}));

  @override
  Future<SyncResponse> getSales({
    required String hubUrl,
    required String token,
    int cursor = 0,
    int limit = 50,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 200, body: jsonEncode({'sales': []}));

  @override
  Future<SyncResponse> postSyncAck({
    required String hubUrl,
    required String token,
    required String syncSessionId,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 200, body: jsonEncode({'status': 'OK'}));

  @override
  void close() {}
}

void main() {
  group('Hızlı Stok Düzeltme & Fire (adjustStock + STOCK_ADJUST)', () {
    late Directory tempDir;
    late ClientDatabase db;
    late ClientStorageRepository repo;
    const deviceId = 'POS-WIN-ADJ01';

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('mms_stock_adj_');
      db = ClientDatabase(File(p.join(tempDir.path, 'local.db')));
      repo = ClientStorageRepository(db);
      await repo.initializeDevice(deviceId);
    });

    tearDown(() async {
      await db.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('FIRE_KAYIP ve DUZELTME yerel stoğu, hareketi ve STOCK_ADJUST Outbox kaydını atomik günceller', () async {
      final prod = await repo.createProduct(
        name: 'Süt 1L',
        price: 3500,
        barcode: '8690001000011',
        initialStock: 10000, // 10 adet
      );

      // 1. Fire (-2 adet)
      final waste = await repo.adjustStock(
        adjustmentId: 'adj-fire-1',
        productId: prod.id,
        deltaMilli: -2000,
        movementType: 'FIRE_KAYIP',
        note: 'Patlak kutu',
        deviceId: deviceId,
      );
      expect(waste.newStockMilli, 8000);
      expect(waste.isDuplicate, isFalse);

      // Aynı id ile idempotent tekrar -> stok ikinci kez düşmez
      final dup = await repo.adjustStock(
        adjustmentId: 'adj-fire-1',
        productId: prod.id,
        deltaMilli: -2000,
        movementType: 'FIRE_KAYIP',
        note: 'Patlak kutu',
        deviceId: deviceId,
      );
      expect(dup.isDuplicate, isTrue);
      expect((await repo.getProductById(prod.id))!.stock, 8000);

      // 2. Sayım düzeltme: 8 -> 12 adet (+4 delta), ardından eksi stok (allow) 12 -> -1 (-13)
      final recount = await repo.adjustStock(
        adjustmentId: 'adj-cnt-1',
        productId: prod.id,
        deltaMilli: 4000,
        movementType: 'DUZELTME',
        note: 'Raf sayım mutabakatı',
        deviceId: deviceId,
      );
      expect(recount.newStockMilli, 12000);

      final neg = await repo.adjustStock(
        adjustmentId: 'adj-cnt-neg',
        productId: prod.id,
        deltaMilli: -13000,
        movementType: 'DUZELTME',
        note: 'Sayım eksi farkı',
        deviceId: deviceId,
      );
      expect(neg.newStockMilli, -1000);

      // Zorunlu not boşsa reddedilir
      await expectLater(
        () => repo.adjustStock(
          adjustmentId: 'adj-empty-note',
          productId: prod.id,
          deltaMilli: -1000,
          movementType: 'FIRE_KAYIP',
          note: '   ',
          deviceId: deviceId,
        ),
        throwsArgumentError,
      );

      final movements = await repo.getStockMovements(productId: prod.id);
      expect(movements.map((m) => m.movementType), containsAll(['FIRE_KAYIP', 'DUZELTME']));

      final pendingProtected = await repo.productIdsWithUnsyncedStockChanges();
      expect(pendingProtected, contains(prod.id));

      final transport = _AdjustScriptedTransport();
      final sync = ClientSyncService(
        repository: repo,
        transport: transport,
        deviceId: deviceId,
        deviceToken: 'tok-123',
        hubUrl: 'https://127.0.0.1:8945',
      );
      final syncRes = await sync.syncPendingOutbox();
      expect(syncRes.syncedCount, 3); // 3x STOCK_ADJUST
      expect(transport.adjustPayloads, hasLength(3));
      expect(transport.adjustPayloads.first['operation_type'], 'STOCK_ADJUST');
      expect(transport.adjustPayloads.first['movement_type'], 'FIRE_KAYIP');
    });
  });
}
