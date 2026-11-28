import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../bin/server.dart';
import '../lib/db/database.dart';
import '../lib/db/write_queue.dart';
import '../lib/security/pepper_manager.dart';
import '../lib/security/token_manager.dart';

void main() {
  late Directory tempDir;
  late SpikeDatabase db;
  late WriteQueue writeQueue;
  late SpikeServer server;
  late PepperManager pepperManager;
  const port = 18985;
  const baseUrl = 'http://127.0.0.1:$port';
  const tokenA = 'mms_pat_stock_adjust_device_a_token';
  const deviceA = 'DEV_ADJ_A';
  const productId = 'prod_adj_01';

  Future<void> registerDevice(String id, String token) async {
    final salt = TokenManager.generateSalt();
    await db.into(db.devices).insert(
          DevicesCompanion(
            deviceId: Value(id),
            name: Value(id),
            tokenHash: Value(
              TokenManager.hashToken(
                rawToken: token,
                salt: salt,
                pepper: pepperManager.pepper,
              ),
            ),
            salt: Value(salt),
            isActive: const Value(true),
            isConfirmed: const Value(true),
          ),
        );
  }

  Map<String, String> headers(String token) => {
        'authorization': 'Bearer $token',
        'content-type': 'application/json',
        'x-mms-tenant-id': SpikeServer.defaultTenantId,
        'x-mms-store-id': SpikeServer.defaultStoreId,
      };

  Map<String, dynamic> adjustment({
    required int seq,
    required String adjustmentId,
    required int delta,
    String movementType = 'FIRE_KAYIP',
    String unit = 'adet',
    String note = 'Son kullanma tarihi geçti',
  }) =>
      {
        'operation_id': 'op_stock_adj_$adjustmentId',
        'operation_type': 'STOCK_ADJUST',
        'client_seq': seq,
        'adjustment_id': adjustmentId,
        'product_id': productId,
        'delta': delta,
        'unit': unit,
        'movement_type': movementType,
        'note': note,
        'occurred_at': '2026-11-28T10:00:00.000Z',
      };

  Future<http.Response> postAdjustment(String token, Map<String, dynamic> body) =>
      http.post(
        Uri.parse('$baseUrl/api/v1/stock/adjustments'),
        headers: headers(token),
        body: jsonEncode(body),
      );

  Future<int> hubStock() async =>
      (await (db.select(db.products)..where((p) => p.id.equals(productId))).getSingle())
          .stock;

  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    tempDir = await Directory.systemTemp.createTemp('mms_hub_stock_adjust_');
    final dbFile = File(p.join(tempDir.path, 'market_master.db'));
    pepperManager = PepperManager(File(p.join(tempDir.path, 'pepper.dpapi')))
      ..initialize();
    db = SpikeDatabase(dbFile);
    writeQueue = WriteQueue();
    await registerDevice(deviceA, tokenA);

    server = SpikeServer(
      db: db,
      writeQueue: writeQueue,
      dbFile: dbFile,
      backupDirectory: p.join(tempDir.path, 'backups'),
      pepperManager: pepperManager,
      requireTls: false,
      requireTenantStoreHeaders: true,
    );
    await server.start(port: port);

    final res = await http.post(
      Uri.parse('$baseUrl/api/v1/products/upsert'),
      headers: headers(tokenA),
      body: jsonEncode({
        'client_seq': 1,
        'operation_id': 'op_prod_adj_create',
        'operation_type': 'PRODUCT_UPSERT',
        'product': {
          'id': productId,
          'name': 'Süt 1L',
          'barcode': '8690000000099',
          'price': 3500,
          'stock': 10000,
          'stock_unit': 'adet',
          'pricing_unit': 'adet',
          'is_active': true,
        },
      }),
    );
    expect(res.statusCode, 200, reason: res.body);
  });

  tearDownAll(() async {
    await server.stop();
    await db.close();
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('POST /api/v1/stock/adjustments', () {
    test('FIRE_KAYIP eksi delta uygulanır ve stok hareketi notla kaydedilir', () async {
      final res = await postAdjustment(
        tokenA,
        adjustment(seq: 2, adjustmentId: 'adj_fire_1', delta: -2500),
      );
      expect(res.statusCode, 200, reason: res.body);
      final json = jsonDecode(res.body) as Map<String, dynamic>;
      expect(json['status'], 'COMMITTED');
      expect(json['operation_type'], 'STOCK_ADJUST');
      expect(json['new_stock'], 7500);
      expect(await hubStock(), 7500);

      final movement = await (db.select(db.stockMovements)
            ..where((m) => m.id.equals('adj_fire_1')))
          .getSingle();
      expect(movement.movementType, 'FIRE_KAYIP');
      expect(movement.quantity, -2500);
      expect(movement.note, 'Son kullanma tarihi geçti');
    });

    test('Idempotent tekrar aynı yanıtı döner, stoğu ikinci kez düşürmez', () async {
      final replay = await postAdjustment(
        tokenA,
        adjustment(seq: 2, adjustmentId: 'adj_fire_1', delta: -2500),
      );
      expect(replay.statusCode, 200, reason: replay.body);
      expect(replay.headers['x-mms-idempotent-replay'], 'true');
      expect(await hubStock(), 7500);
    });

    test('DUZELTME artı delta uygulanır (sayım artışı)', () async {
      final res = await postAdjustment(
        tokenA,
        adjustment(
          seq: 3,
          adjustmentId: 'adj_count_1',
          delta: 1500,
          movementType: 'DUZELTME',
          note: 'Raf sayım fazlası',
        ),
      );
      expect(res.statusCode, 200, reason: res.body);
      final json = jsonDecode(res.body) as Map<String, dynamic>;
      expect(json['status'], 'COMMITTED');
      expect(json['new_stock'], 9000);
      expect(await hubStock(), 9000);
    });

    test('Aynı adjustment_id farklı içerikle gelirse 409 ERR_STOCK_ADJUST_CONFLICT döner', () async {
      final conflict = await postAdjustment(
        tokenA,
        adjustment(
          seq: 4,
          adjustmentId: 'adj_fire_1',
          delta: -1000,
          movementType: 'FIRE_KAYIP',
          note: 'Farklı miktar çakışması',
        ),
      );
      expect(conflict.statusCode, 409, reason: conflict.body);
      final json = jsonDecode(conflict.body) as Map<String, dynamic>;
      expect(json['code'], 'ERR_STOCK_ADJUST_CONFLICT');
      expect(await hubStock(), 9000);
    });

    test('Boş note, sıfır delta veya geçersiz movement_type 400 ile reddedilir', () async {
      final emptyNote = await postAdjustment(
        tokenA,
        adjustment(seq: 4, adjustmentId: 'adj_bad_1', delta: -1000, note: '   '),
      );
      expect(emptyNote.statusCode, 400);
      expect(jsonDecode(emptyNote.body)['code'], 'ERR_INVALID_NOTE');

      final zeroDelta = await postAdjustment(
        tokenA,
        adjustment(seq: 4, adjustmentId: 'adj_bad_2', delta: 0),
      );
      expect(zeroDelta.statusCode, 400);
      expect(jsonDecode(zeroDelta.body)['code'], 'ERR_INVALID_DELTA');

      final badType = await postAdjustment(
        tokenA,
        adjustment(
          seq: 4,
          adjustmentId: 'adj_bad_3',
          delta: 1000,
          movementType: 'GIRIS',
        ),
      );
      expect(badType.statusCode, 400);
      expect(jsonDecode(badType.body)['code'], 'ERR_INVALID_MOVEMENT_TYPE');
    });
  });
}
