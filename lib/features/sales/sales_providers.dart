import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../diagnostics/application/system_status_notifier.dart';
import '../sync/domain/sync_coordinator_state.dart';
import '../sync/sync_providers.dart';
import 'application/sales_history_notifier.dart';
import 'application/sales_history_state.dart';
import 'application/sales_report_calculator.dart';
import 'data/sales_repository.dart';

final salesRepositoryProvider = Provider<SalesRepository>((ref) {
  final localDbService = ref.watch(localDatabaseServiceProvider);
  return LocalSalesRepository(localDbService);
});

final salesHistoryProvider =
    StateNotifierProvider<SalesHistoryNotifier, SalesHistoryState>((ref) {
  final repository = ref.watch(salesRepositoryProvider);
  final apiClient = ref.watch(apiClientProvider);
  final notifier = SalesHistoryNotifier(
    repository,
    apiClient.deviceId,
    onSaleMutated: () async {
      try {
        await ref.read(systemStatusProvider.notifier).refreshLocalMetrics();
      } catch (e, stack) {
        debugPrint(
          '[sales_providers] onSaleMutated refreshLocalMetrics hatası: $e\n$stack',
        );
      }
      try {
        await ref
            .read(backgroundSyncCoordinatorProvider.notifier)
            .triggerSync(reason: SyncTriggerReason.saleCommitted);
      } catch (e, stack) {
        debugPrint(
          '[sales_providers] onSaleMutated triggerSync hatası: $e\n$stack',
        );
      }
    },
  );

  // Yalnızca veri değişimlerini reaktif dinle (ref.watch yerine ref.listen):
  // Notifier yeniden oluşturulmaz, bu nedenle aktif filtreler ve tarih aralığı korunur.
  ref.listen<(int, int)>(
    systemStatusProvider.select(
      (s) => (s.localSalesCount, s.localMetricsRevision),
    ),
    (previous, next) {
      if (previous != null && previous != next) {
        notifier.loadSales(silent: true);
      }
    },
  );

  return notifier;
});

/// Aktif tarih aralığı için yerel SQLite üzerinden net satış, Nakit/Kart ve
/// `%1 / %10 / %20` KDV kırılım özetini hesaplar.
final salesReportSummaryProvider = FutureProvider<SalesReportSummary>((
  ref,
) async {
  ref.watch(
    systemStatusProvider.select(
      (s) => (s.localSalesCount, s.localMetricsRevision),
    ),
  );
  final filter = ref.watch(salesHistoryProvider.select((s) => s.filter));
  final repo = ref.watch(localDatabaseServiceProvider).repository;
  final data = await repo.getSalesReportData(
    startDate: filter.startDate,
    endDate: filter.endDate,
  );

  final inputs = <SalesReportSaleInput>[];
  for (final sale in data.sales) {
    final saleItems = data.itemsBySaleId[sale.id] ?? const [];
    final refunds = data.refundsBySaleId[sale.id] ?? const [];
    final refundTotal = refunds.fold<int>(
      0,
      (sum, r) => sum + r.totalRefundAmount,
    );
    final refundLineInputs = <SalesReportLineInput>[];
    for (final refund in refunds) {
      final refItems = data.refundItemsByRefundId[refund.id] ?? const [];
      for (final ri in refItems) {
        refundLineInputs.add(
          SalesReportLineInput(
            productId: ri.productId,
            productName: ri.productId,
            vatRate: data.productVatRates[ri.productId] ?? 20,
            grossTotalCents: ri.refundAmount,
            quantityMilli: ri.quantity,
            unitPriceCents: ri.unitPrice,
            unitPurchasePriceCents: data.productPurchasePrices[ri.productId],
          ),
        );
      }
    }

    inputs.add(
      SalesReportSaleInput(
        saleId: sale.id,
        status: sale.status,
        paymentMethod: sale.paymentMethod,
        grossTotalCents: sale.totalAmount,
        totalRefundCents: refundTotal,
        items: [
          for (final item in saleItems)
            SalesReportLineInput(
              productId: item.productId,
              productName: item.productNameSnapshot,
              vatRate: data.productVatRates[item.productId] ?? 20,
              grossTotalCents: item.totalPrice,
              quantityMilli: item.quantity,
              unitPriceCents: item.unitPrice,
              unitPurchasePriceCents:
                  data.productPurchasePrices[item.productId],
            ),
        ],
        refundedItems: refundLineInputs,
      ),
    );
  }

  return SalesReportCalculator.calculate(inputs);
});

/// CSV rapor dışa aktarım klasörü (widget testlerinde override edilebilir).
final salesReportExportDirectoryOverrideProvider = Provider<String?>(
  (ref) => null,
);
