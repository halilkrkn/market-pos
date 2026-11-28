import 'package:flutter_test/flutter_test.dart';
import 'package:market_pos/features/sales/application/sales_report_calculator.dart';

void main() {
  group('SalesReportCalculator (Saf Dart Satış & KDV Raporları)', () {
    test('iptal edilen satışları düşer, kısmi iadeleri netleştirir ve Nakit/Kart + KDV kırılımını Half-Up hesaplar', () {
      final summary = SalesReportCalculator.calculate([
        // Satış 1 (COMPLETED, CASH): 120.00 TL (%20) + 11.00 TL (%10) + 10.10 TL (%1) = 141.10 TL
        // Kısmi İade: %20'lik üründen 60.00 TL iade -> Net %20 = 60.00 TL
        const SalesReportSaleInput(
          saleId: 'sale-1',
          status: 'PARTIALLY_REFUNDED',
          paymentMethod: 'CASH',
          grossTotalCents: 14110,
          totalRefundCents: 6000,
          items: [
            SalesReportLineInput(
              productId: 'p20',
              productName: 'Peynir',
              vatRate: 20,
              grossTotalCents: 12000,
            ),
            SalesReportLineInput(
              productId: 'p10',
              productName: 'Ayran',
              vatRate: 10,
              grossTotalCents: 1100,
            ),
            SalesReportLineInput(
              productId: 'p1',
              productName: 'Ekmek',
              vatRate: 1,
              grossTotalCents: 1010,
            ),
          ],
          refundedItems: [
            SalesReportLineInput(
              productId: 'p20',
              productName: 'Peynir',
              vatRate: 20,
              grossTotalCents: 6000,
            ),
          ],
        ),
        // Satış 2 (COMPLETED, CARD): 10.00 TL (%20) = 1000 kuruş
        // 1000 * 100 / 120 = 833.33 -> Half-Up Matrah = 833 kuruş, KDV = 167 kuruş
        const SalesReportSaleInput(
          saleId: 'sale-2',
          status: 'COMPLETED',
          paymentMethod: 'CARD',
          grossTotalCents: 1000,
          items: [
            SalesReportLineInput(
              productId: 'p20b',
              productName: 'Çikolata',
              vatRate: 20,
              grossTotalCents: 1000,
            ),
          ],
        ),
        // Satış 3 (CANCELLED, CASH): Rapor netlerine DAHİL EDİLMEZ
        const SalesReportSaleInput(
          saleId: 'sale-3',
          status: 'CANCELLED',
          paymentMethod: 'CASH',
          grossTotalCents: 50000,
          items: [
            SalesReportLineInput(
              productId: 'p20',
              productName: 'Peynir',
              vatRate: 20,
              grossTotalCents: 50000,
            ),
          ],
        ),
        // Satış 4 (REFUNDED, CARD): Net ciroya ve KDV'ye eklenmez
        const SalesReportSaleInput(
          saleId: 'sale-4',
          status: 'REFUNDED',
          paymentMethod: 'CARD',
          grossTotalCents: 2500,
          totalRefundCents: 2500,
          items: [
            SalesReportLineInput(
              productId: 'p10',
              productName: 'Ayran',
              vatRate: 10,
              grossTotalCents: 2500,
            ),
          ],
        ),
      ]);

      expect(summary.netTransactionCount, 2);
      expect(summary.cancelledTransactionCount, 1);
      // Net Cash: 14110 - 6000 = 8110; Net Card: 1000; Total = 9110
      expect(summary.cashNetTotalCents, 8110);
      expect(summary.cardNetTotalCents, 1000);
      expect(summary.netSalesTotalCents, 9110);

      final byRate = {for (final r in summary.vatBreakdown) r.vatRate: r};
      // %1: gross = 1010 -> matrah = 1000, kdv = 10
      expect(byRate[1]!.grossTotalCents, 1010);
      expect(byRate[1]!.netBaseCents, 1000);
      expect(byRate[1]!.vatAmountCents, 10);

      // %10: gross = 1100 -> matrah = 1000, kdv = 100
      expect(byRate[10]!.grossTotalCents, 1100);
      expect(byRate[10]!.netBaseCents, 1000);
      expect(byRate[10]!.vatAmountCents, 100);

      // %20: gross = 6000 + 1000 = 7000 -> 700000 + 60 = 700060 ~/ 120 = 5833, kdv = 1167
      expect(byRate[20]!.grossTotalCents, 7000);
      expect(byRate[20]!.netBaseCents, 5833);
      expect(byRate[20]!.vatAmountCents, 1167);

      expect(
        summary.totalMatrahCents + summary.totalVatCents,
        summary.netSalesTotalCents,
      );
    });

    test('UTF-8 BOM lu CSV çıktısı tüm metrik ve KDV kırılım satırlarını içerir', () {
      final summary = SalesReportCalculator.calculate([
        const SalesReportSaleInput(
          saleId: 's-1',
          status: 'COMPLETED',
          paymentMethod: 'CASH',
          grossTotalCents: 12000,
          items: [
            SalesReportLineInput(
              productId: 'p1',
              productName: 'Ürün',
              vatRate: 20,
              grossTotalCents: 12000,
            ),
          ],
        ),
      ]);

      final csv = SalesReportCalculator.buildCsv(
        summary: summary,
        periodLabel: 'Bugün',
        generatedAt: DateTime.utc(2026, 11, 28, 12, 0),
      );
      expect(csv, contains('Toplam Net Satis;120.00'));
      expect(csv, contains('Nakit Toplami;120.00'));
      expect(csv, contains('Kart Toplami;0.00'));
      expect(csv, contains('%20;100.00;20.00;120.00'));

      final bytes = SalesReportCalculator.encodeCsvUtf8Bom(csv);
      expect(bytes.take(3).toList(), [0xEF, 0xBB, 0xBF]);
    });
  });
}
