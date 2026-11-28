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
import 'package:market_pos/features/catalog/presentation/widgets/product_edit_dialog.dart';
import 'package:market_pos/features/diagnostics/application/system_status_notifier.dart';
import 'package:market_pos/features/stock/presentation/screens/stock_screen.dart';
import 'package:mms_client_storage/mms_client_storage.dart';

void main() {
  late LocalDatabaseService localDb;
  late MmsApiClient apiClient;
  late LocalProduct product;

  setUp(() async {
    localDb = LocalDatabaseService.forTesting(
      NativeDatabase.memory(),
      path: 'C:\\Users\\Mock\\AppData\\Local\\MarketMMS\\quick_stock_ui.db',
    );
    await localDb.repository.initializeDevice('POS-WIN-STK1');
    product = await localDb.repository.createProduct(
      name: 'Çay 500g',
      price: 9500,
      barcode: '8690000000099',
      initialStock: 10000, // 10 adet
    );
    apiClient = MmsApiClient(
      client: MockClient(
        (_) async => http.Response(jsonEncode({'status': 'HEALTHY'}), 200),
      ),
      baseUrl: 'https://127.0.0.1:8945',
      deviceId: 'POS-WIN-STK1',
    );
  });

  tearDown(() async {
    await localDb.close();
  });

  testWidgets('StockScreen tek tıkla Stok Ekle (+) ve Fire / Sayım Düzelt (-) yerel stok, hareket ve Outbox yazar',
      (WidgetTester tester) async {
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
          home: const Scaffold(body: StockScreen()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Stok Ekle (+) ile 5 adet ekle (10 -> 15)
    await tester.tap(find.byKey(Key('stock_quick_add_${product.id}')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('quick_stock_quantity_field')),
      '5',
    );
    await tester.enterText(
      find.byKey(const Key('quick_stock_note_field')),
      'Mal kabulü',
    );
    await tester.tap(find.byKey(const Key('quick_stock_submit_button')));
    await tester.pumpAndSettle();

    var updated = await localDb.repository.getProductById(product.id);
    expect(updated!.stock, 15000);

    // 2. Fire / Düzelt ile 3 adet fire düş (15 -> 12)
    await tester.tap(find.byKey(Key('stock_quick_adjust_${product.id}')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('quick_stock_quantity_field')),
      '3',
    );
    await tester.enterText(
      find.byKey(const Key('quick_stock_note_field')),
      'Hasarlı paket',
    );
    await tester.tap(find.byKey(const Key('quick_stock_submit_button')));
    await tester.pumpAndSettle();

    updated = await localDb.repository.getProductById(product.id);
    expect(updated!.stock, 12000);

    final movements = await localDb.repository.getStockMovements(
      productId: product.id,
    );
    expect(movements.map((m) => m.movementType), containsAll(['GIRIS', 'FIRE_KAYIP']));

    final outbox = await localDb.repository.getUnsyncedOutboxOperations(
      'POS-WIN-STK1',
    );
    expect(
      outbox.map((o) => o.operationType),
      containsAll(['STOCK_RECEIPT', 'STOCK_ADJUST']),
    );
  });

  testWidgets('ProductEditDialog düzenleme modunda stok giriş alanını gizler ve Stok ekranı ipucunu gösterir',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localDatabaseServiceProvider.overrideWithValue(localDb),
          apiClientProvider.overrideWithValue(apiClient),
        ],
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: Scaffold(
            body: ProductEditDialog(
              product: product,
              categories: const [],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('product_edit_stock_readonly_info')), findsOneWidget);
    expect(find.textContaining('Stok değişikliği Stok ekranından yapılır'), findsOneWidget);
  });
}
