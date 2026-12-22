import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:market_pos/core/network/api_client.dart';
import 'package:market_pos/core/platform/mms_ui_profile.dart';
import 'package:market_pos/core/storage/local_database_service.dart';
import 'package:market_pos/core/theme/app_theme.dart';
import 'package:market_pos/features/catalog/presentation/screens/catalog_screen.dart';
import 'package:market_pos/features/catalog/presentation/widgets/product_edit_dialog.dart';
import 'package:market_pos/features/diagnostics/application/system_status_notifier.dart';

void main() {
  late LocalDatabaseService localDb;
  late MmsApiClient apiClient;

  setUp(() async {
    localDb = LocalDatabaseService.forTesting(
      NativeDatabase.memory(),
      path: 'C:\\Users\\Mock\\AppData\\Local\\MarketMMS\\pp_ui_test.db',
    );
    await localDb.repository.initializeDevice('POS-WIN-01');
    apiClient = MmsApiClient(
      client: MockClient(
        (_) async => http.Response(jsonEncode({'status': 'HEALTHY'}), 200),
      ),
      baseUrl: 'http://127.0.0.1:8945',
      deviceId: 'POS-WIN-01',
    );
  });

  tearDown(() async {
    await localDb.close();
  });

  testWidgets(
    'Yeni ürün formunda alış fiyatı satış fiyatının hemen üstünde ve zorunludur',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localDatabaseServiceProvider.overrideWithValue(localDb),
            apiClientProvider.overrideWithValue(apiClient),
            mmsUiProfileProvider.overrideWithValue(const MmsUiProfile.desktop()),
          ],
          child: MaterialApp(
            theme: AppTheme.lightTheme,
            home: const Scaffold(
              body: ProductEditDialog(categories: []),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final nameField = find.widgetWithText(TextFormField, 'Ürün Adı (Zorunlu)');
      final purchaseField = find.byKey(const Key('product_purchase_price_field'));
      final saleField = find.widgetWithText(TextFormField, 'Satış Fiyatı (TL, Zorunlu)');

      expect(nameField, findsOneWidget);
      expect(purchaseField, findsOneWidget);
      expect(saleField, findsOneWidget);

      // Sıra kontrolü: Ürün Adı -> Birim Alış Fiyatı -> Satış Fiyatı
      expect(tester.getTopLeft(nameField).dy, lessThan(tester.getTopLeft(purchaseField).dy));
      expect(tester.getTopLeft(purchaseField).dy, lessThan(tester.getTopLeft(saleField).dy));

      // Alış fiyatı boşken kaydetme engellenir
      await tester.enterText(nameField, 'Test Süt 1L');
      await tester.enterText(saleField, '35.00');
      await tester.tap(find.text('Kaydet'));
      await tester.pumpAndSettle();
      expect(find.text('Birim alış fiyatı zorunludur.'), findsOneWidget);

      // Alış fiyatı <= 0 iken kaydetme engellenir
      await tester.enterText(purchaseField, '0');
      await tester.tap(find.text('Kaydet'));
      await tester.pumpAndSettle();
      expect(find.text('Geçerli bir alış fiyatı (> 0) giriniz.'), findsOneWidget);

      // Geçerli alış fiyatı girilip başlangıç stoğu 0 olsa bile kaydedilir
      await tester.enterText(purchaseField, '22.50');
      await tester.tap(find.text('Kaydet'));
      await tester.pumpAndSettle();

      final saved = await localDb.repository.getProducts(searchQuery: 'Test Süt 1L');
      expect(saved, hasLength(1));
      expect(saved.single.purchasePrice, 2250);
      expect(saved.single.price, 3500);
      expect(saved.single.stock, 0);
    },
  );

  testWidgets(
    'Düzenlemede yalnızca satış fiyatı değişince alış fiyatı korunur ve açıkça düzenlenebilir',
    (WidgetTester tester) async {
      final created = await localDb.repository.createProduct(
        name: 'Peynir 500g',
        price: 12000,
        purchasePrice: 8500,
        deviceId: 'POS-WIN-01',
      );

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      Future<void> openEditDialog(dynamic product) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              localDatabaseServiceProvider.overrideWithValue(localDb),
              apiClientProvider.overrideWithValue(apiClient),
              mmsUiProfileProvider.overrideWithValue(const MmsUiProfile.desktop()),
            ],
            child: MaterialApp(
              theme: AppTheme.lightTheme,
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => ElevatedButton(
                    onPressed: () => showDialog<bool>(
                      context: ctx,
                      builder: (_) => ProductEditDialog(
                        product: product,
                        categories: const [],
                      ),
                    ),
                    child: const Text('OPEN_EDIT'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('OPEN_EDIT'));
        await tester.pumpAndSettle();
      }

      await openEditDialog(created);

      final purchaseField = find.byKey(const Key('product_purchase_price_field'));
      final saleField = find.widgetWithText(TextFormField, 'Satış Fiyatı (TL, Zorunlu)');
      expect(tester.widget<TextFormField>(purchaseField).controller?.text, '85.00');
      expect(tester.getTopLeft(purchaseField).dy, lessThan(tester.getTopLeft(saleField).dy));

      // Yalnızca satış fiyatını değiştir -> alış fiyatı korunmalı
      await tester.enterText(saleField, '135.00');
      await tester.tap(find.text('Kaydet'));
      await tester.pumpAndSettle();

      final afterSaleEdit = await localDb.repository.getProductById(created.id);
      expect(afterSaleEdit!.price, 13500);
      expect(afterSaleEdit.purchasePrice, 8500);

      // Yeniden aç ve alış fiyatını açıkça güncelle
      await openEditDialog(afterSaleEdit);

      await tester.enterText(find.byKey(const Key('product_purchase_price_field')), '90.00');
      await tester.tap(find.text('Kaydet'));
      await tester.pumpAndSettle();

      final afterCostEdit = await localDb.repository.getProductById(created.id);
      expect(afterCostEdit!.purchasePrice, 9000);
    },
  );

  testWidgets(
    'Ürün Kataloğu tablosu (masaüstü) ve kartları (mobil) alış fiyatını veya — gösterir',
    (WidgetTester tester) async {
      final pWithCost = await localDb.repository.createProduct(
        name: 'Zeytin',
        price: 10000,
        purchasePrice: 6500,
        deviceId: 'POS-WIN-01',
      );
      final pNoCost = await localDb.repository.createProduct(
        name: 'Eski Kraker',
        price: 2500,
        deviceId: 'POS-WIN-01',
      );

      // Masaüstü görünüm
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localDatabaseServiceProvider.overrideWithValue(localDb),
            apiClientProvider.overrideWithValue(apiClient),
            mmsUiProfileProvider.overrideWithValue(const MmsUiProfile.desktop()),
          ],
          child: MaterialApp(
            theme: AppTheme.lightTheme,
            home: const CatalogScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Alış Fiyatı'), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(Key('product_purchase_price_${pWithCost.id}'))).data,
        '65.00 TL',
      );
      expect(
        tester.widget<Text>(find.byKey(Key('product_purchase_price_${pNoCost.id}'))).data,
        '—',
      );

      // Mobil görünüm
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localDatabaseServiceProvider.overrideWithValue(localDb),
            apiClientProvider.overrideWithValue(apiClient),
            mmsUiProfileProvider.overrideWithValue(const MmsUiProfile.mobile()),
          ],
          child: MaterialApp(
            theme: AppTheme.lightTheme,
            home: const CatalogScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(Key('mobile_product_purchase_price_${pWithCost.id}'))).data,
        'Alış: 65.00 TL',
      );
      expect(
        tester.widget<Text>(find.byKey(Key('mobile_product_purchase_price_${pNoCost.id}'))).data,
        'Alış: —',
      );
    },
  );
}
