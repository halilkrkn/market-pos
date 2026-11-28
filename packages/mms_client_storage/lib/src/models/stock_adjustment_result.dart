/// Mevcut ürüne stok düzeltme / fire (`STOCK_ADJUST`) işleminin sonucu.
class StockAdjustmentResult {
  final String adjustmentId;
  final String productId;
  final int deltaMilli;
  final int newStockMilli;
  final String stockUnit;
  final String movementType;
  final bool isDuplicate;
  final String operationId;

  const StockAdjustmentResult({
    required this.adjustmentId,
    required this.productId,
    required this.deltaMilli,
    required this.newStockMilli,
    required this.stockUnit,
    required this.movementType,
    required this.isDuplicate,
    required this.operationId,
  });
}
