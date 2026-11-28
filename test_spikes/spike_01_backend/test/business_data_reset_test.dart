import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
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
  const port = 18987;
  const baseUrl = 'http://127.0.0.1:$port';
  const ownerToken = 'mms_pat_reset_owner_token_001';
  const cashierToken = 'mms_pat_reset_cashier_token_002';

  Future<void> seedDevice(String id, String token, String role, int seq) async {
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
            lastCommittedClientSeq: Value(seq),
            maxSeenClientSeq: Value(seq),
            role: Value(role),
          ),
        );
  }

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    tempDir = await Directory.systemTemp.createTemp('mms_hub_reset_test_');
    final dbFile = File(p.join(tempDir.path, 'market_master.db'));
    pepperManager = PepperManager(File(p.join(tempDir.path, 'pepper.dpapi')))
      ..initialize(overrideForTesting: 'pepper_reset_test_secret_32bytes');
    db = SpikeDatabase(dbFile);
    writeQueue = WriteQueue();

    await seedDevice('POS-OWNER-01', ownerToken, 'OWNER', 5);
    await seedDevice('POS-AND-02', cashierToken, 'CASHIER', 3);

    server = SpikeServer(
      db: db,
      writeQueue: writeQueue,
      dbFile: dbFile,
      backupDirectory: p.join(tempDir.path, 'backups'),
      pepperManager: pepperManager,
      adminSecret: 'admin_secret_reset_test',
      requireTls: false,
      requireTenantStoreHeaders: true,
    );
    await server.start(port: port);

    await db.into(db.categories).insert(
          CategoriesCompanion.insert(id: 'cat_1', name: 'İçecek'),
        );
    await db.into(db.categories).insert(
          CategoriesCompanion.insert(
            id: 'cat_2',
            name: 'Soğuk İçecek',
            parentId: const Value('cat_1'),
          ),
        );
    await db.into(db.products).insert(
          ProductsCompanion.insert(
            id: 'prod_1',
            barcode: '8690001000011',
            name: 'Su 0.5L',
            price: 1000,
            stock: 50000,
            categoryId: const Value('cat_2'),
          ),
        );
    await db.into(db.productBarcodes).insert(
          ProductBarcodesCompanion.insert(
            id: 'pb_1',
            productId: 'prod_1',
            barcode: '8690001000012',
          ),
        );
    await db.into(db.productPriceHistories).insert(
          ProductPriceHistoriesCompanion.insert(
            id: 'ph_1',
            productId: 'prod_1',
            price: 1000,
            validFrom: DateTime.now().toUtc(),
          ),
        );
    await db.into(db.sales).insert(
          SalesCompanion.insert(
            id: 'sale_1',
            deviceId: 'POS-OWNER-01',
            clientSeq: 1,
            totalAmount: 1000,
            paymentMethod: 'CASH',
          ),
        );
    await db.into(db.saleItems).insert(
          SaleItemsCompanion.insert(
            id: 'si_1',
            saleId: 'sale_1',
            productId: 'prod_1',
            quantity: 1000,
            unitPrice: 1000,
            totalPrice: 1000,
          ),
        );
    await db.into(db.refunds).insert(
          RefundsCompanion.insert(
            id: 'ref_1',
            saleId: 'sale_1',
            deviceId: 'POS-OWNER-01',
            clientSeq: 2,
            totalRefundAmount: 1000,
            paymentMethod: 'CASH',
            reason: 'Test iade',
          ),
        );
    await db.into(db.refundItems).insert(
          RefundItemsCompanion.insert(
            id: 'ri_1',
            refundId: 'ref_1',
            productId: 'prod_1',
            quantity: 1000,
            unitPrice: 1000,
            refundAmount: 1000,
          ),
        );
    await db.into(db.stockMovements).insert(
          StockMovementsCompanion.insert(
            id: 'sm_1',
            productId: 'prod_1',
            quantity: -1000,
            movementType: 'SATIS',
            referenceId: 'sale_1',
          ),
        );
    await db.into(db.productSyncSessions).insert(
          ProductSyncSessionsCompanion.insert(
            id: 'ss_1',
            deviceId: 'POS-OWNER-01',
            productCount: 1,
            syncedAt: DateTime.now().toUtc(),
          ),
        );
    await db.into(db.processedOperations).insert(
          ProcessedOperationsCompanion.insert(
            operationId: 'op_1',
            deviceId: 'POS-OWNER-01',
            idempotencyKey: 'POS-OWNER-01:1',
            operationType: const Value('SALE_CREATE'),
            resultPayload: '{}',
          ),
        );
  });

  tearDown(() async {
    await server.stop();
    await db.close();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('Non-loopback ve yetkisiz CASHIER çağrıları 403 ile reddedilir', () async {
    // Handler üzerinden connectionInfo olmadan (non-loopback) OWNER çağrısı -> 403
    final remoteReq = Request(
      'POST',
      Uri.parse('https://192.168.1.50:8945/api/v1/admin/reset-business-data'),
      headers: {
        'authorization': 'Bearer $ownerToken',
        'content-type': 'application/json',
      },
      body: '{}',
    );
    final remoteRes = await server.handler(remoteReq);
    expect(remoteRes.statusCode, equals(403));

    // Loopback ama CASHIER token -> 403
    final cashierRes = await http.post(
      Uri.parse('$baseUrl/api/v1/admin/reset-business-data'),
      headers: {
        'authorization': 'Bearer $cashierToken',
        'content-type': 'application/json',
      },
      body: '{}',
    );
    expect(cashierRes.statusCode, equals(403));
    expect((await db.select(db.products).get()).length, equals(1));
  });

  test('Loopback OWNER sıfırlaması pre_reset_*.db alır, iş tablolarını temizler, cihazları & HubMetadata korur', () async {
    final res = await http.post(
      Uri.parse('$baseUrl/api/v1/admin/reset-business-data'),
      headers: {
        'authorization': 'Bearer $ownerToken',
        'content-type': 'application/json',
      },
      body: '{}',
    );
    expect(res.statusCode, equals(200), reason: res.body);
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    expect(body['status'], equals('OK'));
    expect(body['reset_epoch'], startsWith('reset_'));
    final backupName = body['safety_backup_file'] as String;
    expect(backupName, startsWith('pre_reset_'));
    expect(backupName, endsWith('.db'));

    final backupFile = File(p.join(tempDir.path, 'backups', backupName));
    expect(backupFile.existsSync(), isTrue);
    expect(backupFile.lengthSync(), greaterThan(0));

    // Tüm iş tabloları temizlenmiş olmalı
    expect(await db.select(db.refundItems).get(), isEmpty);
    expect(await db.select(db.refunds).get(), isEmpty);
    expect(await db.select(db.saleItems).get(), isEmpty);
    expect(await db.select(db.sales).get(), isEmpty);
    expect(await db.select(db.stockMovements).get(), isEmpty);
    expect(await db.select(db.productPriceHistories).get(), isEmpty);
    expect(await db.select(db.productBarcodes).get(), isEmpty);
    expect(await db.select(db.products).get(), isEmpty);
    expect(await db.select(db.categories).get(), isEmpty);
    expect(await db.select(db.productSyncSessions).get(), isEmpty);
    expect(await db.select(db.processedOperations).get(), isEmpty);

    // Devices korunur, seq sıfırlanır
    final devices = await db.select(db.devices).get();
    expect(devices, hasLength(2));
    for (final d in devices) {
      expect(d.lastCommittedClientSeq, equals(0));
      expect(d.maxSeenClientSeq, equals(0));
      expect(d.tokenHash, isNotEmpty);
    }

    // HubMetadata korunur ve restore_epoch güncellenir
    final metaRows = await db.select(db.hubMetadata).get();
    final meta = {for (final m in metaRows) m.key: m.value};
    expect(meta['tenant_id'], equals(SpikeServer.defaultTenantId));
    expect(meta['store_id'], equals(SpikeServer.defaultStoreId));
    expect(meta['restore_epoch'], equals(body['reset_epoch']));

    // Audit log yazılır
    final logs = await (db.select(db.deviceAuditLogs)
          ..where((l) => l.action.equals('BUSINESS_DATA_RESET')))
        .get();
    expect(logs, hasLength(1));
  });
}
