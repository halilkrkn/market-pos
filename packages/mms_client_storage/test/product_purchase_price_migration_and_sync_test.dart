import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:mms_client_storage/mms_client_storage.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';

class _FakePurchasePriceTransport implements SyncTransport {
  final List<Map<String, dynamic>> productsResponse;

  _FakePurchasePriceTransport(this.productsResponse);

  @override
  Future<SyncResponse> getProducts({
    required String hubUrl,
    required String token,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    return SyncResponse(
      statusCode: 200,
      body: jsonEncode({
        'status': 'OK',
        'sync_session_id': 'sync_pp_1',
        'products': productsResponse,
      }),
    );
  }

  @override
  Future<SyncResponse> postSyncAck({
    required String hubUrl,
    required String token,
    required String syncSessionId,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 200, body: jsonEncode({'status': 'ACK'}));

  @override
  Future<SyncResponse> postProductUpsert({
    required String hubUrl,
    required String token,
    required String payload,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 200, body: jsonEncode({'status': 'COMMITTED'}));

  @override
  Future<SyncResponse> postSale({
    required String hubUrl,
    required String token,
    required String payload,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 201, body: jsonEncode({'status': 'COMMITTED'}));

  @override
  Future<SyncResponse> postStockReceipt({
    required String hubUrl,
    required String token,
    required String payload,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 200, body: jsonEncode({'status': 'COMMITTED'}));

  @override
  Future<SyncResponse> getSales({
    required String hubUrl,
    required String token,
    int cursor = 0,
    int limit = 50,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      SyncResponse(statusCode: 200, body: jsonEncode({'sales': [], 'next_cursor': cursor}));

  @override
  void close() {}
}

void main() {
  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });

  group('Client DB v4 -> v5 purchase_price migration & backfill', () {
    test('v4 DB açıldığında purchase_price eklenir ve en son stok hareketinden backfill yapılır', () async {
      final tempDir = await Directory.systemTemp.createTemp('mms_client_pp_mig_');
      try {
        final dbFile = File(p.join(tempDir.path, 'client_v4.db'));
        final raw = sqlite.sqlite3.open(dbFile.path);
        raw.execute('''
          CREATE TABLE local_categories (
            id TEXT NOT NULL PRIMARY KEY,
            name TEXT NOT NULL,
            parent_id TEXT REFERENCES local_categories(id),
            is_active INTEGER NOT NULL DEFAULT 1,
            created_at INTEGER NOT NULL DEFAULT 1700000000,
            updated_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE local_products (
            id TEXT NOT NULL PRIMARY KEY,
            barcode TEXT,
            name TEXT NOT NULL,
            category_id TEXT REFERENCES local_categories(id),
            price INTEGER NOT NULL,
            price_version_id TEXT NOT NULL DEFAULT 'pv_init',
            stock INTEGER NOT NULL,
            stock_unit TEXT NOT NULL DEFAULT 'adet',
            pricing_unit TEXT NOT NULL DEFAULT 'adet',
            conversion_factor_numerator INTEGER NOT NULL DEFAULT 1,
            conversion_factor_denominator INTEGER NOT NULL DEFAULT 1,
            vat_rate INTEGER NOT NULL DEFAULT 20,
            is_active INTEGER NOT NULL DEFAULT 1,
            updated_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE local_product_barcodes (
            id TEXT NOT NULL PRIMARY KEY,
            product_id TEXT NOT NULL REFERENCES local_products(id),
            barcode TEXT NOT NULL UNIQUE,
            is_primary INTEGER NOT NULL DEFAULT 1,
            is_active INTEGER NOT NULL DEFAULT 1,
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE local_sales (
            id TEXT NOT NULL PRIMARY KEY,
            device_id TEXT NOT NULL,
            client_seq INTEGER NOT NULL,
            total_amount INTEGER NOT NULL,
            payment_method TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'COMPLETED',
            cancel_reason TEXT,
            cancelled_at INTEGER,
            created_at INTEGER NOT NULL DEFAULT 1700000000,
            UNIQUE(device_id, client_seq)
          );
          CREATE TABLE local_sale_items (
            id TEXT NOT NULL PRIMARY KEY,
            sale_id TEXT NOT NULL REFERENCES local_sales(id),
            product_id TEXT NOT NULL REFERENCES local_products(id),
            product_name_snapshot TEXT NOT NULL,
            unit_snapshot TEXT NOT NULL DEFAULT 'adet',
            price_version_id TEXT NOT NULL DEFAULT 'pv_init',
            unit_price INTEGER NOT NULL,
            quantity INTEGER NOT NULL,
            total_price INTEGER NOT NULL
          );
          CREATE TABLE local_stock_movements (
            id TEXT NOT NULL PRIMARY KEY,
            product_id TEXT NOT NULL REFERENCES local_products(id),
            quantity INTEGER NOT NULL,
            unit TEXT NOT NULL DEFAULT 'adet',
            movement_type TEXT NOT NULL,
            reference_id TEXT NOT NULL,
            purchase_price INTEGER,
            note TEXT,
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE local_refunds (
            id TEXT NOT NULL PRIMARY KEY,
            sale_id TEXT NOT NULL REFERENCES local_sales(id),
            device_id TEXT NOT NULL,
            client_seq INTEGER NOT NULL,
            total_refund_amount INTEGER NOT NULL,
            payment_method TEXT NOT NULL,
            reason TEXT NOT NULL,
            created_at INTEGER NOT NULL DEFAULT 1700000000,
            UNIQUE(device_id, client_seq)
          );
          CREATE TABLE local_refund_items (
            id TEXT NOT NULL PRIMARY KEY,
            refund_id TEXT NOT NULL REFERENCES local_refunds(id),
            sale_item_id TEXT NOT NULL REFERENCES local_sale_items(id),
            product_id TEXT NOT NULL REFERENCES local_products(id),
            quantity INTEGER NOT NULL,
            unit_price INTEGER NOT NULL,
            refund_amount INTEGER NOT NULL,
            product_condition TEXT NOT NULL DEFAULT 'SELLABLE',
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE local_price_history (
            id TEXT NOT NULL PRIMARY KEY,
            product_id TEXT NOT NULL REFERENCES local_products(id),
            old_price INTEGER NOT NULL,
            new_price INTEGER NOT NULL,
            price_version_id TEXT NOT NULL,
            source TEXT NOT NULL DEFAULT 'MANUAL_UI',
            reason TEXT,
            changed_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE outbox_operations (
            operation_id TEXT NOT NULL PRIMARY KEY,
            device_id TEXT NOT NULL,
            client_seq INTEGER NOT NULL,
            operation_type TEXT NOT NULL,
            payload TEXT NOT NULL,
            payload_hash TEXT NOT NULL,
            occurred_at INTEGER NOT NULL,
            status TEXT NOT NULL DEFAULT 'PENDING',
            attempt_count INTEGER NOT NULL DEFAULT 0,
            next_retry_at INTEGER,
            last_error TEXT,
            acknowledged_at INTEGER,
            created_at INTEGER NOT NULL DEFAULT 1700000000,
            UNIQUE(device_id, client_seq)
          );
          CREATE TABLE client_sync_states (
            device_id TEXT NOT NULL PRIMARY KEY,
            current_client_seq INTEGER NOT NULL DEFAULT 0,
            last_synced_seq INTEGER NOT NULL DEFAULT 0,
            last_server_sale_seq INTEGER NOT NULL DEFAULT 0,
            last_product_sync_at INTEGER,
            last_sales_sync_at INTEGER,
            pending_sync_session_id TEXT,
            updated_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE local_client_settings (
            setting_key TEXT NOT NULL PRIMARY KEY,
            hub_url TEXT,
            hub_id TEXT,
            source TEXT,
            last_verified_at INTEGER,
            updated_at INTEGER NOT NULL
          );
          INSERT INTO local_products (id, barcode, name, price, stock)
          VALUES ('p_with_cost', '8690001111111', 'Çay', 15000, 10000);
          INSERT INTO local_products (id, barcode, name, price, stock)
          VALUES ('p_no_cost', '8690002222222', 'Eski Ürün', 5000, 2000);
          INSERT INTO local_stock_movements (id, product_id, quantity, unit, movement_type, reference_id, purchase_price, created_at)
          VALUES ('m1', 'p_with_cost', 5000, 'adet', 'BASLANGIC_STOK', 'p_with_cost', 9000, 1700000100);
          INSERT INTO local_stock_movements (id, product_id, quantity, unit, movement_type, reference_id, purchase_price, created_at)
          VALUES ('m2', 'p_with_cost', 5000, 'adet', 'GIRIS', 'rec_1', 10500, 1700000200);
          INSERT INTO local_stock_movements (id, product_id, quantity, unit, movement_type, reference_id, purchase_price, created_at)
          VALUES ('m3', 'p_with_cost', -1000, 'adet', 'SATIS', 'sale_1', NULL, 1700000300);
          PRAGMA user_version = 4;
        ''');
        raw.close();

        final db = ClientDatabase(dbFile);
        try {
          expect(db.schemaVersion, 5);

          final pWithCost = await (db.select(db.localProducts)
                ..where((t) => t.id.equals('p_with_cost')))
              .getSingle();
          expect(pWithCost.purchasePrice, 10500);
          expect(pWithCost.price, 15000);

          final pNoCost = await (db.select(db.localProducts)
                ..where((t) => t.id.equals('p_no_cost')))
              .getSingle();
          expect(pNoCost.purchasePrice, isNull);
          expect(pNoCost.price, 5000);
        } finally {
          await db.close();
        }
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });
  });

  group('Client repository & sync purchase_price persistence', () {
    test('createProduct initialStock == 0 olsa bile purchase_price kaydeder ve outbox payload taşır', () async {
      final tempDir = await Directory.systemTemp.createTemp('mms_client_pp_repo_');
      try {
        final db = ClientDatabase(File(p.join(tempDir.path, 'client.db')));
        try {
          final repo = ClientStorageRepository(db);
          await repo.initializeDevice('POS-WIN-01');

          final created = await repo.createProduct(
            name: 'Kahve 250g',
            price: 12000,
            purchasePrice: 8500,
            initialStock: 0,
            deviceId: 'POS-WIN-01',
          );
          expect(created.purchasePrice, 8500);
          expect(created.stock, 0);

          final ops = await repo.getUnsyncedOutboxOperations('POS-WIN-01');
          expect(ops, hasLength(1));
          final payload = jsonDecode(ops.single.payload) as Map<String, dynamic>;
          expect(payload['product']['purchase_price'], 8500);

          // Yalnızca satış fiyatı güncellendiğinde purchase_price korunmalı
          final priceOnlyUpdated = await repo.updateProduct(
            id: created.id,
            price: 13500,
            deviceId: 'POS-WIN-01',
          );
          expect(priceOnlyUpdated.price, 13500);
          expect(priceOnlyUpdated.purchasePrice, 8500);

          // Açıkça alış fiyatı değiştirildiğinde güncellenip outbox'a yazılmalı
          final costUpdated = await repo.updateProduct(
            id: created.id,
            purchasePrice: 9200,
            deviceId: 'POS-WIN-01',
          );
          expect(costUpdated.purchasePrice, 9200);

          final opsAfter = await repo.getUnsyncedOutboxOperations('POS-WIN-01');
          final lastPayload =
              jsonDecode(opsAfter.last.payload) as Map<String, dynamic>;
          expect(lastPayload['product']['purchase_price'], 9200);

          // SalesReportQueryData alış fiyatını içermeli
          final saleRes = await repo.createOfflineSale(
            deviceId: 'POS-WIN-01',
            paymentMethod: 'CASH',
            items: [CartItemInput(productId: created.id, quantity: 1000)],
          );
          expect(saleRes.isCommitted, isTrue);
          final reportData = await repo.getSalesReportData();
          expect(reportData.productPurchasePrices[created.id], 9200);
        } finally {
          await db.close();
        }
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('syncProducts Hub yanıtındaki purchase_price değerini yerel DB ye aktarır', () async {
      final tempDir = await Directory.systemTemp.createTemp('mms_client_pp_sync_');
      try {
        final db = ClientDatabase(File(p.join(tempDir.path, 'client.db')));
        try {
          final repo = ClientStorageRepository(db);
          await repo.initializeDevice('POS-AND-01');

          final syncService = ClientSyncService(
            repository: repo,
            transport: _FakePurchasePriceTransport([
              {
                'id': 'prod_hub_pp',
                'barcode': '8699990001112',
                'name': 'Hub Zeytin',
                'price': 20000,
                'purchase_price': 14250,
                'stock': 5000,
                'stock_unit': 'adet',
                'pricing_unit': 'adet',
                'conversion_factor_numerator': 1,
                'conversion_factor_denominator': 1,
                'vat_rate': 1,
                'is_active': true,
                'barcodes': ['8699990001112'],
              },
            ]),
            deviceId: 'POS-AND-01',
            deviceToken: 'tok_test',
            hubUrl: 'https://127.0.0.1:8945',
          );

          final count = await syncService.syncProducts();
          expect(count, 1);

          final synced = await repo.getProductById('prod_hub_pp');
          expect(synced, isNotNull);
          expect(synced!.purchasePrice, 14250);
        } finally {
          await db.close();
        }
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });
  });
}
