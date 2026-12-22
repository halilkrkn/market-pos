import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';

import '../bin/server.dart';
import '../lib/db/database.dart';
import '../lib/db/write_queue.dart';
import '../lib/security/pepper_manager.dart';
import '../lib/security/token_manager.dart';

void main() {
  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });

  group('Hub DB v5 -> v6 purchase_price migration & backfill', () {
    test('v5 DB açıldığında purchase_price eklenir ve en son stock_movements kaydından backfill yapılır', () async {
      final tempDir = await Directory.systemTemp.createTemp('mms_hub_pp_mig_');
      try {
        final dbFile = File(p.join(tempDir.path, 'hub_v5.db'));
        final raw = sqlite.sqlite3.open(dbFile.path);
        raw.execute('''
          CREATE TABLE categories (
            id TEXT NOT NULL PRIMARY KEY,
            name TEXT NOT NULL,
            parent_id TEXT REFERENCES categories(id),
            is_active INTEGER NOT NULL DEFAULT 1,
            created_at INTEGER NOT NULL DEFAULT 1700000000,
            updated_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE products (
            id TEXT NOT NULL PRIMARY KEY,
            barcode TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL,
            category_id TEXT REFERENCES categories(id),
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
          CREATE TABLE product_barcodes (
            id TEXT NOT NULL PRIMARY KEY,
            product_id TEXT NOT NULL REFERENCES products(id),
            barcode TEXT NOT NULL UNIQUE,
            is_primary INTEGER NOT NULL DEFAULT 0,
            is_active INTEGER NOT NULL DEFAULT 1,
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE sales (
            id TEXT NOT NULL PRIMARY KEY,
            device_id TEXT NOT NULL,
            client_seq INTEGER NOT NULL,
            total_amount INTEGER NOT NULL,
            payment_method TEXT NOT NULL,
            server_seq INTEGER,
            status TEXT NOT NULL DEFAULT 'COMPLETED',
            cancel_reason TEXT,
            cancelled_at INTEGER,
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE sale_items (
            id TEXT NOT NULL PRIMARY KEY,
            sale_id TEXT NOT NULL REFERENCES sales(id),
            product_id TEXT NOT NULL REFERENCES products(id),
            quantity INTEGER NOT NULL,
            unit_price INTEGER NOT NULL,
            total_price INTEGER NOT NULL
          );
          CREATE TABLE refunds (
            id TEXT NOT NULL PRIMARY KEY,
            sale_id TEXT NOT NULL REFERENCES sales(id),
            device_id TEXT NOT NULL,
            client_seq INTEGER NOT NULL,
            total_refund_amount INTEGER NOT NULL,
            payment_method TEXT NOT NULL,
            reason TEXT NOT NULL,
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE refund_items (
            id TEXT NOT NULL PRIMARY KEY,
            refund_id TEXT NOT NULL REFERENCES refunds(id),
            sale_item_id TEXT,
            product_id TEXT NOT NULL REFERENCES products(id),
            quantity INTEGER NOT NULL,
            unit_price INTEGER NOT NULL,
            refund_amount INTEGER NOT NULL,
            product_condition TEXT NOT NULL DEFAULT 'SELLABLE',
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE stock_movements (
            id TEXT NOT NULL PRIMARY KEY,
            product_id TEXT NOT NULL REFERENCES products(id),
            quantity INTEGER NOT NULL,
            unit TEXT NOT NULL DEFAULT 'adet',
            movement_type TEXT NOT NULL,
            reference_id TEXT NOT NULL,
            purchase_price INTEGER,
            note TEXT,
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE product_price_histories (
            id TEXT NOT NULL PRIMARY KEY,
            product_id TEXT NOT NULL REFERENCES products(id),
            price INTEGER NOT NULL,
            valid_from INTEGER NOT NULL,
            valid_until INTEGER,
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE product_sync_sessions (
            id TEXT NOT NULL PRIMARY KEY,
            device_id TEXT NOT NULL,
            product_count INTEGER NOT NULL,
            synced_at INTEGER NOT NULL,
            is_acknowledged INTEGER NOT NULL DEFAULT 0,
            acknowledged_at INTEGER,
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE processed_operations (
            operation_id TEXT NOT NULL PRIMARY KEY,
            device_id TEXT NOT NULL,
            idempotency_key TEXT NOT NULL UNIQUE,
            client_seq INTEGER,
            operation_type TEXT,
            request_hash TEXT,
            hash_version TEXT,
            result_payload TEXT NOT NULL,
            processed_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE devices (
            device_id TEXT NOT NULL PRIMARY KEY,
            name TEXT NOT NULL,
            token_hash TEXT NOT NULL,
            salt TEXT NOT NULL,
            is_active INTEGER NOT NULL DEFAULT 1,
            is_confirmed INTEGER NOT NULL DEFAULT 1,
            created_at INTEGER NOT NULL DEFAULT 1700000000,
            last_used_at INTEGER,
            expires_at INTEGER,
            last_product_sync_at INTEGER,
            last_committed_client_seq INTEGER NOT NULL DEFAULT 0,
            max_seen_client_seq INTEGER NOT NULL DEFAULT 0,
            last_committed_at INTEGER,
            role TEXT NOT NULL DEFAULT 'CASHIER'
          );
          CREATE TABLE hub_metadata (
            key TEXT NOT NULL PRIMARY KEY,
            value TEXT NOT NULL,
            updated_at INTEGER NOT NULL DEFAULT 1700000000
          );
          CREATE TABLE device_audit_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            device_id TEXT NOT NULL,
            action TEXT NOT NULL,
            details TEXT,
            created_at INTEGER NOT NULL DEFAULT 1700000000
          );
          INSERT INTO products (id, barcode, name, price, stock)
          VALUES ('hp_with_cost', '8690005555555', 'Hub Çay', 14000, 5000);
          INSERT INTO products (id, barcode, name, price, stock)
          VALUES ('hp_no_cost', '8690006666666', 'Hub Eski', 4000, 1000);
          INSERT INTO stock_movements (id, product_id, quantity, unit, movement_type, reference_id, purchase_price, created_at)
          VALUES ('hm1', 'hp_with_cost', 2000, 'adet', 'GIRIS', 'r1', 8000, 1700000100);
          INSERT INTO stock_movements (id, product_id, quantity, unit, movement_type, reference_id, purchase_price, created_at)
          VALUES ('hm2', 'hp_with_cost', 3000, 'adet', 'GIRIS', 'r2', 9500, 1700000200);
          PRAGMA user_version = 5;
        ''');
        raw.close();

        final db = SpikeDatabase(dbFile);
        try {
          expect(db.schemaVersion, equals(6));

          final withCost = await (db.select(db.products)
                ..where((t) => t.id.equals('hp_with_cost')))
              .getSingle();
          expect(withCost.purchasePrice, equals(9500));

          final noCost = await (db.select(db.products)
                ..where((t) => t.id.equals('hp_no_cost')))
              .getSingle();
          expect(noCost.purchasePrice, isNull);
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

  group('Hub API purchase_price upsert & list', () {
    late Directory tempDir;
    late SpikeDatabase db;
    late SpikeServer server;
    final port = 8991;
    final baseUrl = 'http://127.0.0.1:$port';
    const token = 'mms_pat_purchase_price_hub_test_token';
    const deviceId = 'DEV_PP_TEST';

    setUpAll(() async {
      tempDir = await Directory.systemTemp.createTemp('mms_hub_pp_api_');
      final dbFile = File(p.join(tempDir.path, 'hub_api.db'));
      final pepper = PepperManager(File(p.join(tempDir.path, 'pepper.dpapi')));
      pepper.initialize();
      db = SpikeDatabase(dbFile);
      final salt = TokenManager.generateSalt();
      final hash = TokenManager.hashToken(
        rawToken: token,
        salt: salt,
        pepper: pepper.pepper,
      );
      await db.into(db.devices).insert(
            DevicesCompanion(
              deviceId: const Value(deviceId),
              name: const Value('PP Test'),
              tokenHash: Value(hash),
              salt: Value(salt),
              isActive: const Value(true),
              isConfirmed: const Value(true),
            ),
          );
      server = SpikeServer(
        db: db,
        writeQueue: WriteQueue(),
        dbFile: dbFile,
        backupDirectory: p.join(tempDir.path, 'backups'),
        pepperManager: pepper,
        requireTls: false,
      );
      await server.start(port: port);
    });

    tearDownAll(() async {
      await server.stop();
      await db.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('POST upsert purchase_price kaydeder, eksik alanda korur, GET products döndürür ve negatif değeri reddeder', () async {
      final headers = {
        'content-type': 'application/json',
        'authorization': 'Bearer $token',
      };

      // 1. Yeni ürün (stock=0 olsa bile purchase_price kaydedilir)
      final r1 = await http.post(
        Uri.parse('$baseUrl/api/v1/products/upsert'),
        headers: headers,
        body: jsonEncode({
          'client_seq': 1,
          'operation_id': 'op_pp_1',
          'operation_type': 'PRODUCT_UPSERT',
          'product': {
            'id': 'pp_prod_1',
            'name': 'Hub Ürün PP',
            'barcode': '8697770001112',
            'price': 5000,
            'purchase_price': 3200,
            'stock': 0,
            'stock_unit': 'adet',
            'pricing_unit': 'adet',
            'vat_rate': 10,
            'is_active': true,
          },
        }),
      );
      expect(r1.statusCode, equals(200));

      // 2. purchase_price alanı olmayan güncellemede mevcut 3200 korunmalı
      final r2 = await http.post(
        Uri.parse('$baseUrl/api/v1/products/upsert'),
        headers: headers,
        body: jsonEncode({
          'client_seq': 2,
          'operation_id': 'op_pp_2',
          'operation_type': 'PRODUCT_UPSERT',
          'product': {
            'id': 'pp_prod_1',
            'name': 'Hub Ürün PP',
            'barcode': '8697770001112',
            'price': 5500,
            'stock': 0,
          },
        }),
      );
      expect(r2.statusCode, equals(200));

      var listResp = await http.get(
        Uri.parse('$baseUrl/api/v1/products'),
        headers: {'authorization': 'Bearer $token'},
      );
      expect(listResp.statusCode, equals(200));
      var prods = (jsonDecode(listResp.body)['products'] as List).cast<Map<String, dynamic>>();
      var item = prods.firstWhere((e) => e['id'] == 'pp_prod_1');
      expect(item['price'], equals(5500));
      expect(item['purchase_price'], equals(3200));

      // 3. Açıkça yeni purchase_price gönderildiğinde güncellenir
      final r3 = await http.post(
        Uri.parse('$baseUrl/api/v1/products/upsert'),
        headers: headers,
        body: jsonEncode({
          'client_seq': 3,
          'operation_id': 'op_pp_3',
          'operation_type': 'PRODUCT_UPSERT',
          'product': {
            'id': 'pp_prod_1',
            'name': 'Hub Ürün PP',
            'barcode': '8697770001112',
            'price': 5500,
            'purchase_price': 3600,
            'stock': 0,
          },
        }),
      );
      expect(r3.statusCode, equals(200));

      listResp = await http.get(
        Uri.parse('$baseUrl/api/v1/products'),
        headers: {'authorization': 'Bearer $token'},
      );
      prods = (jsonDecode(listResp.body)['products'] as List).cast<Map<String, dynamic>>();
      item = prods.firstWhere((e) => e['id'] == 'pp_prod_1');
      expect(item['purchase_price'], equals(3600));

      // 4. Negatif purchase_price 400 ERR_INVALID_PURCHASE_PRICE döner
      final rBad = await http.post(
        Uri.parse('$baseUrl/api/v1/products/upsert'),
        headers: headers,
        body: jsonEncode({
          'client_seq': 4,
          'operation_id': 'op_pp_4',
          'operation_type': 'PRODUCT_UPSERT',
          'product': {
            'id': 'pp_prod_1',
            'name': 'Hub Ürün PP',
            'barcode': '8697770001112',
            'price': 5500,
            'purchase_price': -10,
            'stock': 0,
          },
        }),
      );
      expect(rBad.statusCode, equals(400));
      expect(jsonDecode(rBad.body)['code'], equals('ERR_INVALID_PURCHASE_PRICE'));
    });
  });
}
