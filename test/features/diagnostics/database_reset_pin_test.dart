import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:market_pos/core/network/api_client.dart';
import 'package:market_pos/core/security/reset_pin_store.dart';
import 'package:market_pos/core/security/secure_token_store.dart';
import 'package:market_pos/core/security/security_providers.dart';
import 'package:market_pos/core/storage/local_database_service.dart';
import 'package:market_pos/features/diagnostics/application/system_status_notifier.dart';
import 'package:market_pos/features/diagnostics/presentation/widgets/database_reset_card.dart';
import 'package:mms_client_storage/mms_client_storage.dart';
import 'package:path/path.dart' as p;

void main() {
  group('ResetPinStore (4–6 Haneli Salt+Hash PIN & 5 Deneme Kilit)', () {
    test('geçerli 4-6 hane PIN kabul edilir, 3/7 hane ve harf reddedilir, düz metin saklanmaz', () async {
      final tokenStore = InMemorySecureTokenStore();
      var now = DateTime.utc(2026, 11, 29, 1, 0);
      final pinStore = ResetPinStore(tokenStore, clock: () => now);

      expect(await pinStore.hasPin(), isFalse);
      expect(ResetPinStore.isValidPinFormat('123'), isFalse);
      expect(ResetPinStore.isValidPinFormat('1234567'), isFalse);
      expect(ResetPinStore.isValidPinFormat('12ab'), isFalse);
      expect(ResetPinStore.isValidPinFormat('1234'), isTrue);
      expect(ResetPinStore.isValidPinFormat('123456'), isTrue);

      await expectLater(() => pinStore.setPin('123'), throwsArgumentError);
      await expectLater(() => pinStore.setPin('abcd'), throwsArgumentError);

      await pinStore.setPin('2580');
      expect(await pinStore.hasPin(), isTrue);

      final rawStored = await tokenStore.readSecret(ResetPinStore.storageKey);
      expect(rawStored, isNotNull);
      expect(rawStored!.contains('2580'), isFalse);
      expect(rawStored.split(':'), hasLength(2));

      expect((await pinStore.verifyPin('2580')).success, isTrue);
      expect((await pinStore.verifyPin('9999')).success, isFalse);

      // PIN değiştirme
      final chOk = await pinStore.changePin('2580', '147258');
      expect(chOk.success, isTrue);
      expect((await pinStore.verifyPin('2580')).success, isFalse);
      expect((await pinStore.verifyPin('147258')).success, isTrue);
    });

    test(
      '5 ardışık hatalı denemede 60 sn kilitlenir, 60 sn sonra açılır',
      () async {
        final tokenStore = InMemorySecureTokenStore();
        var now = DateTime.utc(2026, 11, 29, 1, 0);
        final pinStore = ResetPinStore(tokenStore, clock: () => now);
        await pinStore.setPin('4826');

        for (var i = 1; i <= 4; i++) {
          final r = await pinStore.verifyPin('0000');
          expect(r.success, isFalse);
          expect(r.isLockedOut, isFalse);
          expect(r.remainingAttempts, 5 - i);
        }

        final fifth = await pinStore.verifyPin('0000');
        expect(fifth.success, isFalse);
        expect(fifth.isLockedOut, isTrue);
        expect(fifth.remainingLockoutSeconds, 60);

        // Kilit süresince doğru PIN bile reddedilir
        final whileLocked = await pinStore.verifyPin('4826');
        expect(whileLocked.success, isFalse);
        expect(whileLocked.isLockedOut, isTrue);

        // 60 saniye sonra kilit kalkar
        now = now.add(const Duration(seconds: 61));
        final afterUnlock = await pinStore.verifyPin('4826');
        expect(afterUnlock.success, isTrue);
      },
    );
  });

  group('Yerel İş Verisi Sıfırlama & DatabaseResetCard Widget Akışı', () {
    test('Gerçek FFI SQLite üzerinde resetLocalBusinessData pre_reset_client_*.db üretir ve ayarları korur', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'mms_reset_ffi_test_',
      );
      try {
        final localDb = await LocalDatabaseService.initialize(
          customPath: p.join(tempDir.path, 'client_local.db'),
        );
        await localDb.repository.initializeDevice('POS-WIN-FFI1');
        await localDb.repository.saveStoredHubConnection(
          hubUrl: 'https://192.168.1.50:8945',
          hubId: 'hub-keep-1',
          source: HubUrlSource.manual,
        );
        final prod = await localDb.repository.createProduct(
          name: 'Çay 1Kg',
          price: 15000,
          barcode: '8690005000011',
          initialStock: 10000,
          deviceId: 'POS-WIN-FFI1',
        );
        await localDb.repository.createOfflineSale(
          deviceId: 'POS-WIN-FFI1',
          paymentMethod: 'CASH',
          items: [CartItemInput.units(prod.id, 1)],
        );

        final backupPath = await localDb.resetLocalBusinessData();
        expect(backupPath, isNotNull);
        expect(File(backupPath!).existsSync(), isTrue);
        expect(File(backupPath).lengthSync(), greaterThan(0));

        expect(await localDb.getLocalProductsCount(), 0);
        expect(await localDb.getLocalSalesCount(), 0);
        expect(await localDb.getPendingOutboxCount(), 0);

        final conn = await localDb.repository.getStoredHubConnection(
          allowLoopback: true,
        );
        expect(conn?.hubUrl, 'https://192.168.1.50:8945');
        expect(conn?.hubId, 'hub-keep-1');
      } finally {
        await LocalDatabaseService.closeActive();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    testWidgets(
      'İlk tıklamada PIN oluşturulur, iki aşamalı onay sonrası Hub + yerel DB sıfırlanır ve ayarlar korunur',
      (WidgetTester tester) async {
        final localDb = LocalDatabaseService.forTesting(
          NativeDatabase.memory(),
          path: ':memory:',
        );
        addTearDown(() async => localDb.close());

        await localDb.repository.initializeDevice('POS-WIN-RST1');
        await localDb.repository.saveStoredHubConnection(
          hubUrl: 'https://192.168.1.50:8945',
          hubId: 'hub-keep-1',
          source: HubUrlSource.manual,
        );
        await localDb.repository.createCategory(
          name: 'Gıda',
          deviceId: 'POS-WIN-RST1',
        );
        final prod = await localDb.repository.createProduct(
          name: 'Çay 1Kg',
          price: 15000,
          barcode: '8690005000011',
          initialStock: 10000,
          deviceId: 'POS-WIN-RST1',
        );
        await localDb.repository.createOfflineSale(
          deviceId: 'POS-WIN-RST1',
          paymentMethod: 'CASH',
          items: [CartItemInput.units(prod.id, 1)],
        );

        final tokenStore = InMemorySecureTokenStore();
        var hubResetCalled = false;
        final apiClient = MmsApiClient(
          baseUrl: 'https://127.0.0.1:8945',
          deviceId: 'POS-WIN-RST1',
          deviceToken: 'tok_owner_1',
          client: MockClient((req) async {
            if (req.url.path == '/api/v1/admin/reset-business-data') {
              hubResetCalled = true;
              return http.Response(
                '{"status":"OK","reset_epoch":"reset_1"}',
                200,
              );
            }
            return http.Response('{}', 200);
          }),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              localDatabaseServiceProvider.overrideWithValue(localDb),
              secureTokenStoreProvider.overrideWithValue(tokenStore),
              apiClientProvider.overrideWithValue(apiClient),
              databaseResetIsWindowsOverrideProvider.overrideWithValue(true),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(child: DatabaseResetCard()),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(await localDb.getLocalProductsCount(), 1);
        expect(await localDb.getLocalSalesCount(), 1);

        // 1. Sıfırla butonuna bas -> İlk PIN belirleme diyaloğu açılır
        await tester.tap(find.byKey(const Key('open_database_reset_button')));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('create_pin_input')),
          '4321',
        );
        await tester.enterText(
          find.byKey(const Key('create_pin_confirm_input')),
          '4321',
        );
        await tester.tap(find.byKey(const Key('save_new_pin_button')));
        await tester.pumpAndSettle();

        // 2. İki aşamalı onay diyaloğu: Adım 1/2
        expect(find.textContaining('Silinecek Veriler'), findsOneWidget);
        await tester.tap(find.byKey(const Key('reset_step_continue_button')));
        await tester.pumpAndSettle();

        // Adım 2/2: PIN girişi ve onay
        await tester.enterText(
          find.byKey(const Key('reset_pin_input')),
          '4321',
        );
        await tester.tap(
          find.byKey(const Key('confirm_database_reset_button')),
        );
        await tester.pumpAndSettle();

        expect(hubResetCalled, isTrue);
        expect(await localDb.getLocalProductsCount(), 0);
        expect(await localDb.getLocalSalesCount(), 0);
        expect(await localDb.getPendingOutboxCount(), 0);

        // Hub bağlantısı korunur
        final conn = await localDb.repository.getStoredHubConnection(
          allowLoopback: true,
        );
        expect(conn?.hubUrl, 'https://192.168.1.50:8945');
        expect(conn?.hubId, 'hub-keep-1');
      },
    );
  });
}
