import 'dart:convert';

import '../../pos/domain/money.dart';

/// Saf Dart satış ve KDV rapor girdisi (kuruş tamsayı standardı).
class SalesReportLineInput {
  final String productId;
  final String productName;
  final int vatRate;
  final int grossTotalCents;
  final int quantityMilli;
  final int unitPriceCents;
  final int? unitPurchasePriceCents;

  const SalesReportLineInput({
    required this.productId,
    required this.productName,
    required this.vatRate,
    required this.grossTotalCents,
    this.quantityMilli = 1000,
    this.unitPriceCents = 0,
    this.unitPurchasePriceCents,
  });
}

class SalesReportSaleInput {
  final String saleId;
  final String status;
  final String paymentMethod;
  final int grossTotalCents;
  final int totalRefundCents;
  final List<SalesReportLineInput> items;
  final List<SalesReportLineInput> refundedItems;

  const SalesReportSaleInput({
    required this.saleId,
    required this.status,
    required this.paymentMethod,
    required this.grossTotalCents,
    this.totalRefundCents = 0,
    required this.items,
    this.refundedItems = const [],
  });
}

class VatBreakdownRow {
  final int vatRate;
  final int netBaseCents;
  final int vatAmountCents;
  final int grossTotalCents;

  const VatBreakdownRow({
    required this.vatRate,
    required this.netBaseCents,
    required this.vatAmountCents,
    required this.grossTotalCents,
  });
}

class ProductSalesReportRow {
  final String productId;
  final String productName;
  final int netQuantityMilli;
  final int unitSalePriceCents;
  final int? unitPurchasePriceCents;
  final int? unitProfitCents;
  final int netSalesTotalCents;
  final int? totalPurchaseCostCents;
  final int? totalGrossProfitCents;

  const ProductSalesReportRow({
    required this.productId,
    required this.productName,
    required this.netQuantityMilli,
    required this.unitSalePriceCents,
    this.unitPurchasePriceCents,
    this.unitProfitCents,
    required this.netSalesTotalCents,
    this.totalPurchaseCostCents,
    this.totalGrossProfitCents,
  });
}

class SalesReportSummary {
  final int netSalesTotalCents;
  final int netTransactionCount;
  final int cancelledTransactionCount;
  final int cashNetTotalCents;
  final int cardNetTotalCents;
  final int totalMatrahCents;
  final int totalVatCents;
  final List<VatBreakdownRow> vatBreakdown;
  final int totalPurchaseCostCents;
  final int estimatedGrossProfitCents;
  final int missingCostProductCount;
  final List<ProductSalesReportRow> productBreakdown;

  const SalesReportSummary({
    required this.netSalesTotalCents,
    required this.netTransactionCount,
    required this.cancelledTransactionCount,
    required this.cashNetTotalCents,
    required this.cardNetTotalCents,
    required this.totalMatrahCents,
    required this.totalVatCents,
    required this.vatBreakdown,
    this.totalPurchaseCostCents = 0,
    this.estimatedGrossProfitCents = 0,
    this.missingCostProductCount = 0,
    this.productBreakdown = const [],
  });
}

/// MARKET MMS — Saf Dart Satış, Ödeme ve KDV Rapor Hesaplayıcısı.
///
/// Tüm tutarları kuruş bazlı tamsayı ile hesaplar ve KDV dahil fiyattan
/// matrah/KDV ayrıştırmasında Half-Up yuvarlama uygular.
class SalesReportCalculator {
  SalesReportCalculator._();

  static const List<int> defaultDisplayVatRates = [1, 10, 20];

  /// KDV dahil brüt tutardan Half-Up yuvarlamayla `(matrah, kdv)` döner.
  ///
  /// Değişmez: `matrah + kdv == grossCents`.
  static ({int netBaseCents, int vatAmountCents}) splitVatInclusiveHalfUp({
    required int grossCents,
    required int vatRate,
  }) {
    if (grossCents <= 0 || vatRate <= 0) {
      return (netBaseCents: grossCents, vatAmountCents: 0);
    }
    final denom = 100 + vatRate;
    final netBase = (grossCents * 100 + (denom ~/ 2)) ~/ denom;
    return (netBaseCents: netBase, vatAmountCents: grossCents - netBase);
  }

  /// Birim alış fiyatı ve milli-birim miktardan Half-Up yuvarlamayla toplam maliyeti (kuruş) döner.
  static int calculateCostCentsHalfUp({
    required int unitPurchasePriceCents,
    required int quantityMilli,
  }) {
    if (unitPurchasePriceCents <= 0 || quantityMilli <= 0) return 0;
    return ((unitPurchasePriceCents * quantityMilli) + 500) ~/ 1000;
  }

  static SalesReportSummary calculate(List<SalesReportSaleInput> sales) {
    var netSalesTotal = 0;
    var netTxCount = 0;
    var cancelledCount = 0;
    var cashNetTotal = 0;
    var cardNetTotal = 0;

    final grossByVatRate = <int, int>{
      for (final rate in defaultDisplayVatRates) rate: 0,
    };
    final productBuckets = <String, _MutableProductBucket>{};

    for (final sale in sales) {
      if (sale.status == 'CANCELLED') {
        cancelledCount++;
        continue;
      }

      final netSaleCents = sale.status == 'REFUNDED'
          ? 0
          : (sale.grossTotalCents - sale.totalRefundCents);
      if (netSaleCents <= 0) {
        continue;
      }

      netTxCount++;
      netSalesTotal = Money.safeAddCents(netSalesTotal, netSaleCents);
      if (sale.paymentMethod == 'CASH') {
        cashNetTotal = Money.safeAddCents(cashNetTotal, netSaleCents);
      } else {
        cardNetTotal = Money.safeAddCents(cardNetTotal, netSaleCents);
      }

      if (sale.items.isEmpty) {
        grossByVatRate[20] = (grossByVatRate[20] ?? 0) + netSaleCents;
        continue;
      }

      final saleRateBuckets = <int, int>{};
      for (final item in sale.items) {
        saleRateBuckets[item.vatRate] =
            (saleRateBuckets[item.vatRate] ?? 0) + item.grossTotalCents;
        final bucket = productBuckets.putIfAbsent(
          item.productId,
          () => _MutableProductBucket(
            productId: item.productId,
            productName: item.productName,
            unitPurchasePriceCents: item.unitPurchasePriceCents,
            lastUnitSalePriceCents: item.unitPriceCents > 0
                ? item.unitPriceCents
                : (item.quantityMilli > 0
                    ? ((item.grossTotalCents * 1000) +
                            (item.quantityMilli ~/ 2)) ~/
                        item.quantityMilli
                    : item.grossTotalCents),
          ),
        );
        bucket.netQuantityMilli += item.quantityMilli;
        bucket.netSalesTotalCents += item.grossTotalCents;
        if (bucket.unitPurchasePriceCents == null &&
            item.unitPurchasePriceCents != null) {
          bucket.unitPurchasePriceCents = item.unitPurchasePriceCents;
        }
        if (item.unitPriceCents > 0) {
          bucket.lastUnitSalePriceCents = item.unitPriceCents;
        }
      }

      if (sale.refundedItems.isNotEmpty) {
        for (final rItem in sale.refundedItems) {
          saleRateBuckets[rItem.vatRate] =
              (saleRateBuckets[rItem.vatRate] ?? 0) - rItem.grossTotalCents;
          final bucket = productBuckets[rItem.productId];
          if (bucket != null) {
            bucket.netQuantityMilli -= rItem.quantityMilli;
            bucket.netSalesTotalCents -= rItem.grossTotalCents;
          }
        }
      } else if (sale.totalRefundCents > 0) {
        // Satır bazlı iade bilgisi yoksa iadeyi toplam içinde en büyük KDV diliminden düş.
        final sortedRates = saleRateBuckets.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        var remainingRefund = sale.totalRefundCents;
        for (final entry in sortedRates) {
          if (remainingRefund <= 0) break;
          final deduct = entry.value < remainingRefund
              ? entry.value
              : remainingRefund;
          if (deduct > 0) {
            saleRateBuckets[entry.key] = entry.value - deduct;
            remainingRefund -= deduct;
          }
        }
      }

      for (final entry in saleRateBuckets.entries) {
        final netRateCents = entry.value < 0 ? 0 : entry.value;
        grossByVatRate[entry.key] =
            (grossByVatRate[entry.key] ?? 0) + netRateCents;
      }
    }

    final sortedRates = grossByVatRate.keys.toList()..sort();
    final vatRows = <VatBreakdownRow>[];
    var totalMatrah = 0;
    var totalVat = 0;

    for (final rate in sortedRates) {
      final gross = grossByVatRate[rate] ?? 0;
      if (gross == 0 && !defaultDisplayVatRates.contains(rate)) {
        continue;
      }
      final split = splitVatInclusiveHalfUp(grossCents: gross, vatRate: rate);
      totalMatrah = Money.safeAddCents(totalMatrah, split.netBaseCents);
      totalVat = Money.safeAddCents(totalVat, split.vatAmountCents);
      vatRows.add(
        VatBreakdownRow(
          vatRate: rate,
          netBaseCents: split.netBaseCents,
          vatAmountCents: split.vatAmountCents,
          grossTotalCents: gross,
        ),
      );
    }

    var totalPurchaseCost = 0;
    var estimatedGrossProfit = 0;
    var missingCostCount = 0;
    final productRows = <ProductSalesReportRow>[];

    for (final bucket in productBuckets.values) {
      if (bucket.netQuantityMilli <= 0 || bucket.netSalesTotalCents <= 0) {
        continue;
      }
      final unitSalePrice = bucket.lastUnitSalePriceCents > 0
          ? bucket.lastUnitSalePriceCents
          : (((bucket.netSalesTotalCents * 1000) +
                  (bucket.netQuantityMilli ~/ 2)) ~/
              bucket.netQuantityMilli);
      final unitPurchase = bucket.unitPurchasePriceCents;
      if (unitPurchase != null) {
        final rowCost = calculateCostCentsHalfUp(
          unitPurchasePriceCents: unitPurchase,
          quantityMilli: bucket.netQuantityMilli,
        );
        final rowProfit = bucket.netSalesTotalCents - rowCost;
        totalPurchaseCost = Money.safeAddCents(totalPurchaseCost, rowCost);
        estimatedGrossProfit =
            Money.safeAddCents(estimatedGrossProfit, rowProfit);
        productRows.add(
          ProductSalesReportRow(
            productId: bucket.productId,
            productName: bucket.productName,
            netQuantityMilli: bucket.netQuantityMilli,
            unitSalePriceCents: unitSalePrice,
            unitPurchasePriceCents: unitPurchase,
            unitProfitCents: unitSalePrice - unitPurchase,
            netSalesTotalCents: bucket.netSalesTotalCents,
            totalPurchaseCostCents: rowCost,
            totalGrossProfitCents: rowProfit,
          ),
        );
      } else {
        missingCostCount++;
        productRows.add(
          ProductSalesReportRow(
            productId: bucket.productId,
            productName: bucket.productName,
            netQuantityMilli: bucket.netQuantityMilli,
            unitSalePriceCents: unitSalePrice,
            netSalesTotalCents: bucket.netSalesTotalCents,
          ),
        );
      }
    }

    productRows.sort(
      (a, b) => b.netSalesTotalCents.compareTo(a.netSalesTotalCents),
    );

    return SalesReportSummary(
      netSalesTotalCents: netSalesTotal,
      netTransactionCount: netTxCount,
      cancelledTransactionCount: cancelledCount,
      cashNetTotalCents: cashNetTotal,
      cardNetTotalCents: cardNetTotal,
      totalMatrahCents: totalMatrah,
      totalVatCents: totalVat,
      vatBreakdown: vatRows,
      totalPurchaseCostCents: totalPurchaseCost,
      estimatedGrossProfitCents: estimatedGrossProfit,
      missingCostProductCount: missingCostCount,
      productBreakdown: productRows,
    );
  }

  static String _formatCentsCsv(int cents) {
    final absVal = cents.abs();
    final sign = cents < 0 ? '-' : '';
    final liras = absVal ~/ 100;
    final kurus = (absVal % 100).toString().padLeft(2, '0');
    return '$sign$liras.$kurus';
  }

  static String _escapeCsvCell(String raw) {
    var safe = raw.replaceAll('\r', ' ').replaceAll('\n', ' ');
    if (safe.isNotEmpty &&
        (safe.startsWith('=') ||
            safe.startsWith('+') ||
            safe.startsWith('-') ||
            safe.startsWith('@') ||
            safe.startsWith('\t'))) {
      safe = "'$safe";
    }
    if (safe.contains(';') || safe.contains('"')) {
      return '"${safe.replaceAll('"', '""')}"';
    }
    return safe;
  }

  /// Seçili dönem satış ve KDV özetini Türkçe Excel uyumlu (`;`) CSV olarak üretir.
  static String buildCsv({
    required SalesReportSummary summary,
    required String periodLabel,
    DateTime? generatedAt,
  }) {
    final buf = StringBuffer();
    final ts = (generatedAt ?? DateTime.now()).toIso8601String();
    buf.writeln('MARKET MMS - Satis ve KDV Ozet Raporu');
    buf.writeln('Donem;${_escapeCsvCell(periodLabel)}');
    buf.writeln('Olusturulma;${_escapeCsvCell(ts)}');
    buf.writeln('');
    buf.writeln('Metrik;Tutar (TL)');
    buf.writeln('Toplam Net Satis;${_formatCentsCsv(summary.netSalesTotalCents)}');
    buf.writeln('Net Islem Adedi;${summary.netTransactionCount}');
    buf.writeln('Iptal Edilen Islem;${summary.cancelledTransactionCount}');
    buf.writeln('Nakit Toplami;${_formatCentsCsv(summary.cashNetTotalCents)}');
    buf.writeln('Kart Toplami;${_formatCentsCsv(summary.cardNetTotalCents)}');
    buf.writeln('Toplam Matrah (KDV Haric);${_formatCentsCsv(summary.totalMatrahCents)}');
    buf.writeln('Toplam KDV;${_formatCentsCsv(summary.totalVatCents)}');
    buf.writeln('Toplam Alis Maliyeti;${_formatCentsCsv(summary.totalPurchaseCostCents)}');
    buf.writeln('Tahmini Brut Kar;${_formatCentsCsv(summary.estimatedGrossProfitCents)}');
    if (summary.missingCostProductCount > 0) {
      buf.writeln('Alis Fiyati Eksik Urun Sayisi;${summary.missingCostProductCount}');
    }
    buf.writeln('');
    buf.writeln('KDV Orani;Matrah (TL);KDV Tutari (TL);KDV Dahil Toplam (TL)');
    for (final row in summary.vatBreakdown) {
      buf.writeln(
        '%${row.vatRate};${_formatCentsCsv(row.netBaseCents)};${_formatCentsCsv(row.vatAmountCents)};${_formatCentsCsv(row.grossTotalCents)}',
      );
    }
    if (summary.productBreakdown.isNotEmpty) {
      buf.writeln('');
      buf.writeln(
        'Urun Adi;Net Miktar;Alis Fiyati (TL);Satis Fiyati (TL);Birim Kar (TL);Net Satis (TL);Toplam Maliyet (TL);Brut Kar (TL)',
      );
      for (final row in summary.productBreakdown) {
        final qtyStr = _formatMilliCsv(row.netQuantityMilli);
        final purchaseStr = row.unitPurchasePriceCents != null
            ? _formatCentsCsv(row.unitPurchasePriceCents!)
            : '';
        final unitProfitStr = row.unitProfitCents != null
            ? _formatCentsCsv(row.unitProfitCents!)
            : '';
        final costStr = row.totalPurchaseCostCents != null
            ? _formatCentsCsv(row.totalPurchaseCostCents!)
            : '';
        final grossProfitStr = row.totalGrossProfitCents != null
            ? _formatCentsCsv(row.totalGrossProfitCents!)
            : '';
        buf.writeln(
          '${_escapeCsvCell(row.productName)};$qtyStr;$purchaseStr;${_formatCentsCsv(row.unitSalePriceCents)};$unitProfitStr;${_formatCentsCsv(row.netSalesTotalCents)};$costStr;$grossProfitStr',
        );
      }
    }
    return buf.toString();
  }

  static String _formatMilliCsv(int milli) {
    final absVal = milli.abs();
    final sign = milli < 0 ? '-' : '';
    final whole = absVal ~/ 1000;
    final frac = absVal % 1000;
    if (frac == 0) return '$sign$whole';
    final fracStr =
        frac.toString().padLeft(3, '0').replaceFirst(RegExp(r'0+$'), '');
    return '$sign$whole.$fracStr';
  }

  /// UTF-8 BOM + CSV bayt dizisini üretir (Excel'de Türkçe karakterler bozulmaz).
  static List<int> encodeCsvUtf8Bom(String csvContent) {
    return <int>[0xEF, 0xBB, 0xBF, ...utf8.encode(csvContent)];
  }
}

class _MutableProductBucket {
  final String productId;
  final String productName;
  int? unitPurchasePriceCents;
  int lastUnitSalePriceCents;
  int netQuantityMilli = 0;
  int netSalesTotalCents = 0;

  _MutableProductBucket({
    required this.productId,
    required this.productName,
    this.unitPurchasePriceCents,
    required this.lastUnitSalePriceCents,
  });
}
