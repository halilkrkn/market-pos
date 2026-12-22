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

    test('alış maliyeti, tahmini brüt kâr, kısmi iade, eksik maliyetli ürün ve CSV sütunlarını doğru hesaplar', () {
      final summary = SalesReportCalculator.calculate([
        const SalesReportSaleInput(
          saleId: 's-10',
          status: 'PARTIALLY_REFUNDED',
          paymentMethod: 'CASH',
          grossTotalCents: 6000,
          totalRefundCents: 2000,
          items: [
            // 3 adet x 20.00 TL satış = 60.00 TL, alış 12.00 TL
            SalesReportLineInput(
              productId: 'p-cost',
              productName: 'Çay 1kg',
              vatRate: 1,
              grossTotalCents: 6000,
              quantityMilli: 3000,
              unitPriceCents: 2000,
              unitPurchasePriceCents: 1200,
            ),
          ],
          refundedItems: [
            // 1 adet iade -> net 2 adet, satış 40.00 TL, maliyet 24.00 TL, kâr 16.00 TL
            SalesReportLineInput(
              productId: 'p-cost',
              productName: 'Çay 1kg',
              vatRate: 1,
              grossTotalCents: 2000,
              quantityMilli: 1000,
              unitPriceCents: 2000,
              unitPurchasePriceCents: 1200,
            ),
          ],
        ),
        const SalesReportSaleInput(
          saleId: 's-11',
          status: 'COMPLETED',
          paymentMethod: 'CARD',
          grossTotalCents: 3000,
          items: [
            // Alış fiyatı olmayan eski ürün -> satışı bozmaz, eksik maliyet sayılır
            SalesReportLineInput(
              productId: 'p-old',
              productName: 'Eski Ürün',
              vatRate: 20,
              grossTotalCents: 3000,
              quantityMilli: 2000,
              unitPriceCents: 1500,
            ),
            // Kesirli miktar: 1.25 kg x 10.03 TL = 1253.75 -> Half-Up 1254 kuruş maliyet
            SalesReportLineInput(
              productId: 'p-kg',
              productName: 'Elma',
              vatRate: 1,
              grossTotalCents: 2500,
              quantityMilli: 1250,
              unitPriceCents: 2000,
              unitPurchasePriceCents: 1003,
            ),
          ],
        ),
      ]);

      expect(summary.totalPurchaseCostCents, 2400 + 1254);
      expect(summary.estimatedGrossProfitCents, (4000 - 2400) + (2500 - 1254));
      expect(summary.missingCostProductCount, 1);
      expect(summary.productBreakdown, hasLength(3));

      final tea = summary.productBreakdown.firstWhere((r) => r.productId == 'p-cost');
      expect(tea.netQuantityMilli, 2000);
      expect(tea.unitPurchasePriceCents, 1200);
      expect(tea.unitSalePriceCents, 2000);
      expect(tea.unitProfitCents, 800);
      expect(tea.totalPurchaseCostCents, 2400);
      expect(tea.totalGrossProfitCents, 1600);

      final oldProd = summary.productBreakdown.firstWhere((r) => r.productId == 'p-old');
      expect(oldProd.unitPurchasePriceCents, isNull);
      expect(oldProd.unitProfitCents, isNull);
      expect(oldProd.totalPurchaseCostCents, isNull);
      expect(oldProd.totalGrossProfitCents, isNull);

      final csv = SalesReportCalculator.buildCsv(
        summary: summary,
        periodLabel: 'Bu Ay',
        generatedAt: DateTime.utc(2026, 12, 22, 10, 0),
      );
      expect(csv, contains('Toplam Alis Maliyeti;36.54'));
      expect(csv, contains('Tahmini Brut Kar;28.46'));
      expect(csv, contains('Alis Fiyati Eksik Urun Sayisi;1'));
      expect(
        csv,
        contains(
          'Urun Adi;Net Miktar;Alis Fiyati (TL);Satis Fiyati (TL);Birim Kar (TL);Net Satis (TL);Toplam Maliyet (TL);Brut Kar (TL)',
        ),
      );
      expect(csv, contains('Çay 1kg;2;12.00;20.00;8.00;40.00;24.00;16.00'));
      expect(csv, contains('Eski Ürün;2;;15.00;;30.00;;'));
      expect(csv, contains('Elma;1.25;10.03;20.00;9.97;25.00;12.54;12.46'));
    });
  });
}
