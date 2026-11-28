import 'dart:convert';

import '../../pos/domain/money.dart';

/// Saf Dart satış ve KDV rapor girdisi (kuruş tamsayı standardı).
class SalesReportLineInput {
  final String productId;
  final String productName;
  final int vatRate;
  final int grossTotalCents;

  const SalesReportLineInput({
    required this.productId,
    required this.productName,
    required this.vatRate,
    required this.grossTotalCents,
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

class SalesReportSummary {
  final int netSalesTotalCents;
  final int netTransactionCount;
  final int cancelledTransactionCount;
  final int cashNetTotalCents;
  final int cardNetTotalCents;
  final int totalMatrahCents;
  final int totalVatCents;
  final List<VatBreakdownRow> vatBreakdown;

  const SalesReportSummary({
    required this.netSalesTotalCents,
    required this.netTransactionCount,
    required this.cancelledTransactionCount,
    required this.cashNetTotalCents,
    required this.cardNetTotalCents,
    required this.totalMatrahCents,
    required this.totalVatCents,
    required this.vatBreakdown,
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

  static SalesReportSummary calculate(List<SalesReportSaleInput> sales) {
    var netSalesTotal = 0;
    var netTxCount = 0;
    var cancelledCount = 0;
    var cashNetTotal = 0;
    var cardNetTotal = 0;

    final grossByVatRate = <int, int>{
      for (final rate in defaultDisplayVatRates) rate: 0,
    };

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
      }

      if (sale.refundedItems.isNotEmpty) {
        for (final rItem in sale.refundedItems) {
          saleRateBuckets[rItem.vatRate] =
              (saleRateBuckets[rItem.vatRate] ?? 0) - rItem.grossTotalCents;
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

    return SalesReportSummary(
      netSalesTotalCents: netSalesTotal,
      netTransactionCount: netTxCount,
      cancelledTransactionCount: cancelledCount,
      cashNetTotalCents: cashNetTotal,
      cardNetTotalCents: cardNetTotal,
      totalMatrahCents: totalMatrah,
      totalVatCents: totalVat,
      vatBreakdown: vatRows,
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
    buf.writeln('');
    buf.writeln('KDV Orani;Matrah (TL);KDV Tutari (TL);KDV Dahil Toplam (TL)');
    for (final row in summary.vatBreakdown) {
      buf.writeln(
        '%${row.vatRate};${_formatCentsCsv(row.netBaseCents)};${_formatCentsCsv(row.vatAmountCents)};${_formatCentsCsv(row.grossTotalCents)}',
      );
    }
    return buf.toString();
  }

  /// UTF-8 BOM + CSV bayt dizisini üretir (Excel'de Türkçe karakterler bozulmaz).
  static List<int> encodeCsvUtf8Bom(String csvContent) {
    return <int>[0xEF, 0xBB, 0xBF, ...utf8.encode(csvContent)];
  }
}
