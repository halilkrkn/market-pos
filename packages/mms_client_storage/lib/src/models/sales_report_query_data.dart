import '../database/client_database.dart';

/// Seçili tarih aralığındaki satış ve KDV raporu için yerel SQLite sorgu çıktısı.
class SalesReportQueryData {
  final List<LocalSale> sales;
  final Map<String, List<LocalSaleItem>> itemsBySaleId;
  final Map<String, List<LocalRefund>> refundsBySaleId;
  final Map<String, List<LocalRefundItem>> refundItemsByRefundId;
  final Map<String, int> productVatRates;
  final Map<String, int?> productPurchasePrices;

  const SalesReportQueryData({
    required this.sales,
    required this.itemsBySaleId,
    required this.refundsBySaleId,
    required this.refundItemsByRefundId,
    required this.productVatRates,
    this.productPurchasePrices = const {},
  });
}
