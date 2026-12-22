import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mms_client_storage/mms_client_storage.dart';
import 'package:path/path.dart' as p;

import '../../../../core/design_system/design_system.dart';
import '../../../../core/platform/mms_ui_profile.dart';
import '../../../../core/theme/design_tokens.dart';
import '../../../../core/utils/date_formatter.dart';
import '../../../../core/utils/debouncer.dart';
import '../../../diagnostics/application/system_status_notifier.dart';
import '../../../pos/domain/money.dart';
import '../../application/sales_history_state.dart';
import '../../application/sales_report_calculator.dart';
import '../../domain/models/sale_history_filter.dart';
import '../../sales_providers.dart';
import '../widgets/sale_detail_dialog.dart';
import '../widgets/sale_status_badge.dart';

/// MARKET MMS — Satış Geçmişi ve Finansal Raporlar Ekranı (Modern Emerald)
class SalesHistoryScreen extends ConsumerStatefulWidget {
  const SalesHistoryScreen({super.key});

  @override
  ConsumerState<SalesHistoryScreen> createState() => _SalesHistoryScreenState();
}

class _SalesHistoryScreenState extends ConsumerState<SalesHistoryScreen> {
  final TextEditingController _searchController = TextEditingController();
  final Debouncer _searchDebouncer = Debouncer();
  String? _lastExportedCsvPath;
  bool _isExportingCsv = false;
  bool? _showSummaryReportOverride;

  @override
  void initState() {
    super.initState();
    final initialQuery = ref.read(salesHistoryProvider).filter.searchQuery;
    if (initialQuery != null && initialQuery.isNotEmpty) {
      _searchController.text = initialQuery;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final current = ref.read(salesHistoryProvider);
      ref
          .read(salesHistoryProvider.notifier)
          .loadSales(silent: current.sales.isNotEmpty);
    });
  }

  @override
  void dispose() {
    _searchDebouncer.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged(String val) {
    _searchDebouncer.run(() {
      if (!mounted) return;
      final currentFilter = ref.read(salesHistoryProvider).filter;
      ref
          .read(salesHistoryProvider.notifier)
          .setFilter(currentFilter.copyWith(searchQuery: val));
    });
  }

  void _clearSearch() {
    _searchController.clear();
    _searchDebouncer.runImmediate(() {
      if (!mounted) return;
      final currentFilter = ref.read(salesHistoryProvider).filter;
      ref
          .read(salesHistoryProvider.notifier)
          .setFilter(currentFilter.copyWith(searchQuery: ''));
    });
  }

  void _onPaymentMethodFilterChanged(String? method) {
    final currentFilter = ref.read(salesHistoryProvider).filter;
    ref
        .read(salesHistoryProvider.notifier)
        .setFilter(
          SaleHistoryFilter(
            startDate: currentFilter.startDate,
            endDate: currentFilter.endDate,
            paymentMethod: method == 'ALL' ? null : method,
            status: currentFilter.status,
            searchQuery: currentFilter.searchQuery,
          ),
        );
  }

  void _onStatusFilterChanged(String? status) {
    final currentFilter = ref.read(salesHistoryProvider).filter;
    ref
        .read(salesHistoryProvider.notifier)
        .setFilter(
          SaleHistoryFilter(
            startDate: currentFilter.startDate,
            endDate: currentFilter.endDate,
            paymentMethod: currentFilter.paymentMethod,
            status: status == 'ALL' ? null : status,
            searchQuery: currentFilter.searchQuery,
          ),
        );
  }

  Future<void> _pickDateRange() async {
    final now = DateTime.now();
    final activeFilter = ref.read(salesHistoryProvider).filter;
    final initialRange =
        (activeFilter.startDate != null && activeFilter.endDate != null)
        ? DateTimeRange(
            start: activeFilter.startDate!,
            end: activeFilter.endDate!,
          )
        : DateTimeRange(start: now.subtract(const Duration(days: 7)), end: now);
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 1),
      initialDateRange: initialRange,
      helpText: 'Tarih Aralığı Seçin',
      cancelText: 'İptal',
      confirmText: 'Uygula',
      saveText: 'Uygula',
      fieldStartLabelText: 'Başlangıç Tarihi',
      fieldEndLabelText: 'Bitiş Tarihi',
      errorFormatText: 'Geçersiz tarih biçimi',
      errorInvalidText: 'Geçersiz tarih',
      errorInvalidRangeText: 'Geçersiz tarih aralığı',
    );

    if (!mounted || picked == null) return;

    final currentFilter = ref.read(salesHistoryProvider).filter;
    ref
        .read(salesHistoryProvider.notifier)
        .setFilter(
          currentFilter.copyWith(
            startDate: DateTime(
              picked.start.year,
              picked.start.month,
              picked.start.day,
              0,
              0,
              0,
            ),
            endDate: DateTime(
              picked.end.year,
              picked.end.month,
              picked.end.day,
              23,
              59,
              59,
            ),
          ),
        );
  }

  void _clearDateFilter() {
    final currentFilter = ref.read(salesHistoryProvider).filter;
    ref
        .read(salesHistoryProvider.notifier)
        .setFilter(currentFilter.copyWith(clearDates: true));
  }

  void _applyQuickDatePreset(_QuickReportRange preset) {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day, 0, 0, 0);
    final todayEnd = DateTime(now.year, now.month, now.day, 23, 59, 59);
    final currentFilter = ref.read(salesHistoryProvider).filter;

    switch (preset) {
      case _QuickReportRange.all:
        _clearDateFilter();
        return;
      case _QuickReportRange.today:
        ref
            .read(salesHistoryProvider.notifier)
            .setFilter(
              currentFilter.copyWith(startDate: todayStart, endDate: todayEnd),
            );
        return;
      case _QuickReportRange.week:
        final weekStart = todayStart.subtract(Duration(days: now.weekday - 1));
        ref
            .read(salesHistoryProvider.notifier)
            .setFilter(
              currentFilter.copyWith(startDate: weekStart, endDate: todayEnd),
            );
        return;
      case _QuickReportRange.month:
        final monthStart = DateTime(now.year, now.month, 1, 0, 0, 0);
        ref
            .read(salesHistoryProvider.notifier)
            .setFilter(
              currentFilter.copyWith(startDate: monthStart, endDate: todayEnd),
            );
        return;
    }
  }

  String _periodLabel(SaleHistoryFilter filter) {
    if (filter.startDate != null && filter.endDate != null) {
      return '${filter.startDate!.toFormattedShortDate()} - ${filter.endDate!.toFormattedShortDate()}';
    }
    return 'Tüm Zamanlar';
  }

  Future<void> _exportCsv(
    SalesReportSummary summary,
    SaleHistoryFilter filter,
  ) async {
    if (_isExportingCsv) return;
    setState(() => _isExportingCsv = true);
    try {
      final overrideDir = ref.read(salesReportExportDirectoryOverrideProvider);
      Directory targetDir;
      if (overrideDir != null && overrideDir.trim().isNotEmpty) {
        targetDir = Directory(overrideDir.trim());
      } else if (Platform.isWindows) {
        final userProfile = Platform.environment['USERPROFILE'];
        if (userProfile != null && userProfile.isNotEmpty) {
          targetDir = Directory(
            p.join(userProfile, 'Documents', 'MarketMMS_Reports'),
          );
        } else {
          final dataDir = ref
              .read(localDatabaseServiceProvider)
              .dataDirectoryPath;
          targetDir = Directory(p.join(dataDir, 'reports'));
        }
      } else {
        final dataDir = ref
            .read(localDatabaseServiceProvider)
            .dataDirectoryPath;
        targetDir = Directory(p.join(dataDir, 'reports'));
      }
      await targetDir.create(recursive: true);

      final now = DateTime.now();
      final stamp =
          '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}${now.second.toString().padLeft(2, '0')}';
      final file = File(
        p.join(targetDir.path, 'market_mms_satis_raporu_$stamp.csv'),
      );
      final csv = SalesReportCalculator.buildCsv(
        summary: summary,
        periodLabel: _periodLabel(filter),
        generatedAt: now,
      );
      await file.writeAsBytes(
        SalesReportCalculator.encodeCsvUtf8Bom(csv),
        flush: true,
      );

      if (!mounted) return;
      setState(() => _lastExportedCsvPath = file.path);
      AppSnackbar.show(
        context,
        message: 'CSV raporu kaydedildi: ${file.path}',
        tone: AppBadgeTone.success,
      );
    } catch (e) {
      if (!mounted) return;
      AppSnackbar.show(
        context,
        message: 'CSV raporu kaydedilemedi: $e',
        tone: AppBadgeTone.danger,
      );
    } finally {
      if (mounted) {
        setState(() => _isExportingCsv = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(salesHistoryProvider);
    final colors = context.mmsColors;
    final uiProfile = ref.watch(mmsUiProfileProvider);
    final isCompact = context.windowClass == MmsWindowClass.compact;
    final viewportHeight = MediaQuery.sizeOf(context).height;
    final showSummaryPanel =
        _showSummaryReportOverride ?? (!isCompact && viewportHeight >= 840);
    final touchButtonHeight = (isCompact || uiProfile.isMobile) ? 48.0 : 40.0;

    final activeFilterCount =
        (state.filter.paymentMethod != null ? 1 : 0) +
        (state.filter.status != null ? 1 : 0) +
        (state.filter.startDate != null ? 1 : 0);

    final header = AppPageHeader(
      title: 'Kasa ve Finansal Raporlar',
      subtitle:
          'Tamamlanan satış kayıtları, iptal/iade işlemleri ve fiş inceleme',
      actions: [
        if (!isCompact) ...[
          AppButton(
            key: const Key('toggle_sales_summary_report_button'),
            label: showSummaryPanel ? 'Özeti Gizle' : 'KDV & CSV Raporu',
            icon: Icons.analytics_outlined,
            variant: AppButtonVariant.secondary,
            minHeight: touchButtonHeight,
            onPressed: () =>
                setState(() => _showSummaryReportOverride = !showSummaryPanel),
          ),
          const SizedBox(width: MmsSpacing.xs),
        ],
        AppIconButton(
          icon: Icons.refresh_rounded,
          tooltip: 'Yenile',
          bordered: true,
          size: (isCompact || uiProfile.isMobile) ? 48 : 44,
          onPressed: () => ref.read(salesHistoryProvider.notifier).loadSales(),
        ),
      ],
    );

    final filterBar = AppFilterBar(
      searchField: AppSearchField(
        controller: _searchController,
        hintText: 'Fiş No veya Kasa ID ile ara...',
        onChanged: _onSearchChanged,
        onClear: _clearSearch,
      ),
      activeFilterCount: activeFilterCount,
      filterSheetTitle: 'Satış Filtreleri',
      filters: [
        AppDropdown<String>(
          value: state.filter.paymentMethod ?? 'ALL',
          items: const [
            DropdownMenuItem(value: 'ALL', child: Text('Ödeme: Tümü')),
            DropdownMenuItem(value: 'CASH', child: Text('Nakit')),
            DropdownMenuItem(value: 'CARD', child: Text('Kredi Kartı')),
          ],
          onChanged: _onPaymentMethodFilterChanged,
        ),
        AppDropdown<String>(
          value: state.filter.status ?? 'ALL',
          items: const [
            DropdownMenuItem(value: 'ALL', child: Text('Durum: Tümü')),
            DropdownMenuItem(value: 'COMPLETED', child: Text('Tamamlandı')),
            DropdownMenuItem(value: 'CANCELLED', child: Text('İptal Edildi')),
            DropdownMenuItem(value: 'REFUNDED', child: Text('İade Edildi')),
            DropdownMenuItem(
              value: 'PARTIALLY_REFUNDED',
              child: Text('Kısmi İade'),
            ),
          ],
          onChanged: _onStatusFilterChanged,
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppButton(
              label: state.filter.startDate != null
                  ? '${state.filter.startDate!.toFormattedShortDate()} - ${state.filter.endDate!.toFormattedShortDate()}'
                  : 'Tarih Aralığı',
              icon: Icons.date_range_rounded,
              variant: AppButtonVariant.secondary,
              minHeight: 48,
              onPressed: _pickDateRange,
            ),
            if (state.filter.startDate != null) ...[
              const SizedBox(width: 4),
              AppIconButton(
                icon: Icons.clear_rounded,
                tooltip: 'Tarih Filtresini Temizle',
                onPressed: _clearDateFilter,
              ),
            ],
          ],
        ),
      ],
    );

    if (isCompact) {
      return Scaffold(
        backgroundColor: colors.background,
        body: RefreshIndicator(
          onRefresh: () => ref.read(salesHistoryProvider.notifier).loadSales(),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(MmsSpacing.md),
            children: [
              header,
              const SizedBox(height: MmsSpacing.md),
              if (state.errorMessage != null) ...[
                AppErrorState(
                  message: state.errorMessage!,
                  inline: true,
                  onRetry: () =>
                      ref.read(salesHistoryProvider.notifier).loadSales(),
                ),
                const SizedBox(height: MmsSpacing.sm),
              ],
              _buildResponsiveKpiGrid(context, state),
              const SizedBox(height: MmsSpacing.sm),
              filterBar,
              const SizedBox(height: MmsSpacing.sm),
              if (state.isLoading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: MmsSpacing.xl),
                  child: AppLoadingState(
                    message: 'Satış geçmişi yükleniyor...',
                  ),
                )
              else if (state.sales.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: MmsSpacing.lg),
                  child: AppEmptyState(
                    icon: Icons.inbox_outlined,
                    title: 'Kriterlere uygun satış kaydı bulunamadı.',
                    description: 'Arama terimini veya ödeme/tarih filtrelerini değiştirmeyi deneyin.',
                  ),
                )
              else
                ...state.sales.map(
                  (sale) => Padding(
                    padding: const EdgeInsets.only(bottom: MmsSpacing.xs),
                    child: _buildMobileSaleCard(
                      context,
                      sale,
                      minButtonHeight: touchButtonHeight,
                    ),
                  ),
                ),
              const SizedBox(height: MmsSpacing.sm),
              _buildSummaryReportCard(context, state.filter),
            ],
          ),
        ),
      );
    }

    final desktopListWidget = state.isLoading
        ? const AppLoadingState(message: 'Satış geçmişi yükleniyor...')
        : state.sales.isEmpty
        ? const AppEmptyState(
            icon: Icons.inbox_outlined,
            title: 'Kriterlere uygun satış kaydı bulunamadı.',
            description: 'Arama terimini veya ödeme/tarih filtrelerini değiştirmeyi deneyin.',
          )
        : LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth >= 740) {
                return _buildDesktopSalesTable(context, state);
              }
              return _buildMobileSalesCards(context, state);
            },
          );

    final desktopScrollFallback = showSummaryPanel && viewportHeight < 1100;

    return Scaffold(
      backgroundColor: colors.background,
      body: desktopScrollFallback
          ? ListView(
              padding: const EdgeInsets.all(MmsSpacing.xl),
              children: [
                header,
                const SizedBox(height: MmsSpacing.md),
                if (state.errorMessage != null) ...[
                  AppErrorState(
                    message: state.errorMessage!,
                    inline: true,
                    onRetry: () =>
                        ref.read(salesHistoryProvider.notifier).loadSales(),
                  ),
                  const SizedBox(height: MmsSpacing.sm),
                ],
                _buildResponsiveKpiGrid(context, state),
                const SizedBox(height: MmsSpacing.sm),
                _buildSummaryReportCard(context, state.filter),
                const SizedBox(height: MmsSpacing.sm),
                filterBar,
                const SizedBox(height: MmsSpacing.md),
                SizedBox(height: 380, child: desktopListWidget),
              ],
            )
          : Padding(
              padding: const EdgeInsets.all(MmsSpacing.xl),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  header,
                  const SizedBox(height: MmsSpacing.md),

                  if (state.errorMessage != null) ...[
                    AppErrorState(
                      message: state.errorMessage!,
                      inline: true,
                      onRetry: () =>
                          ref.read(salesHistoryProvider.notifier).loadSales(),
                    ),
                    const SizedBox(height: MmsSpacing.sm),
                  ],

                  // 1. Duyarlı KPI Özet Kartları ve (geniş/açık ekranda) KDV / CSV Özet Raporu
                  _buildResponsiveKpiGrid(context, state),
                  if (showSummaryPanel) ...[
                    const SizedBox(height: MmsSpacing.sm),
                    _buildSummaryReportCard(context, state.filter),
                  ],
                  const SizedBox(height: MmsSpacing.sm),

                  // 2. Duyarlı Filtreleme Çubuğu
                  filterBar,
                  const SizedBox(height: MmsSpacing.md),

                  // 3. Fiş Listesi (Masaüstü Tablo / Tablet Kartlar)
                  Expanded(child: desktopListWidget),
                ],
              ),
            ),
    );
  }

  Widget _buildResponsiveKpiGrid(
    BuildContext context,
    SalesHistoryState state,
  ) {
    final cards = [
      AppStatCard(
        title: 'Toplam Satış Adedi',
        value: '${state.totalSalesCount}',
        icon: Icons.receipt_outlined,
        tone: AppBadgeTone.info,
      ),
      AppStatCard(
        title: 'Brüt Satış Cirosu',
        value: Money.formatCents(state.totalGrossAmount),
        icon: Icons.point_of_sale_outlined,
        tone: AppBadgeTone.success,
      ),
      AppStatCard(
        title: 'İptal Edilen Tutar',
        value: Money.formatCents(state.totalCancelledAmount),
        icon: Icons.cancel_outlined,
        tone: AppBadgeTone.danger,
      ),
      AppStatCard(
        title: 'Net Satış Cirosu',
        value: Money.formatCents(
          state.totalGrossAmount - state.totalCancelledAmount,
        ),
        icon: Icons.account_balance_wallet_outlined,
        tone: AppBadgeTone.lime,
      ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        if (w < 600) {
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (int i = 0; i < cards.length; i++) ...[
                  if (i > 0) const SizedBox(width: MmsSpacing.xs),
                  SizedBox(width: 204, child: cards[i]),
                ],
              ],
            ),
          );
        }

        final cols = w >= 920 ? 4 : 2;
        final itemWidth = (w - (MmsSpacing.sm * (cols - 1))) / cols;
        return Wrap(
          spacing: MmsSpacing.sm,
          runSpacing: MmsSpacing.sm,
          children: cards
              .map((c) => SizedBox(width: itemWidth, child: c))
              .toList(),
        );
      },
    );
  }

  Widget _buildDesktopSalesTable(
    BuildContext context,
    SalesHistoryState state,
  ) {
    final colors = context.mmsColors;

    return AppDataTable(
      header: Row(
        children: [
          Expanded(
            flex: 4,
            child: Text(
              'Fiş No & Zaman',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: colors.textSecondary,
              ),
            ),
          ),
          Expanded(
            flex: 2,
            child: Text(
              'Ödeme & Kasa',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: colors.textSecondary,
              ),
            ),
          ),
          Expanded(
            flex: 2,
            child: Text(
              'Durum',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: colors.textSecondary,
              ),
            ),
          ),
          Expanded(
            flex: 2,
            child: Text(
              'Tutar',
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: colors.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: 120),
        ],
      ),
      itemCount: state.sales.length,
      itemBuilder: (context, index) {
        final sale = state.sales[index];
        final isCancelled = sale.status == 'CANCELLED';

        return Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: MmsSpacing.md,
            vertical: MmsSpacing.sm,
          ),
          child: Row(
            children: [
              Expanded(
                flex: 4,
                child: Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: sale.paymentMethod == 'CARD'
                            ? colors.infoBg
                            : colors.successBg,
                        borderRadius: BorderRadius.circular(MmsRadius.sm),
                      ),
                      child: Icon(
                        sale.paymentMethod == 'CARD'
                            ? Icons.credit_card_rounded
                            : Icons.payments_outlined,
                        color: sale.paymentMethod == 'CARD'
                            ? colors.infoText
                            : colors.successText,
                        size: 19,
                      ),
                    ),
                    const SizedBox(width: MmsSpacing.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            sale.id,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 13.5,
                              color: colors.textPrimary,
                              fontFeatures: MmsTypography.tabularFigures,
                            ),
                          ),
                          Text(
                            'Tarih: ${sale.createdAt.toFormattedDateTime()} • #${sale.clientSeq}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: colors.textSecondary,
                              fontFeatures: MmsTypography.tabularFigures,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      sale.paymentMethod == 'CARD' ? 'Kredi Kartı' : 'Nakit',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: colors.textPrimary,
                      ),
                    ),
                    Text(
                      sale.deviceId,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: colors.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                flex: 2,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: SaleStatusBadge.fromStatus(sale.status),
                ),
              ),
              Expanded(
                flex: 2,
                child: Text(
                  Money.formatCents(sale.totalAmount),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    fontFeatures: MmsTypography.tabularFigures,
                    color: isCancelled
                        ? colors.textTertiary
                        : colors.textPrimary,
                    decoration: isCancelled ? TextDecoration.lineThrough : null,
                  ),
                ),
              ),
              const SizedBox(width: MmsSpacing.sm),
              SizedBox(
                width: 108,
                child: AppButton(
                  label: 'Fiş Detay',
                  variant: AppButtonVariant.secondary,
                  minHeight: 40,
                  onPressed: () => _openSaleDetail(sale),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMobileSalesCards(BuildContext context, SalesHistoryState state) {
    final isMobile =
        ref.watch(mmsUiProfileProvider).isMobile ||
        context.windowClass == MmsWindowClass.compact;
    return RefreshIndicator(
      onRefresh: () => ref.read(salesHistoryProvider.notifier).loadSales(),
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        itemCount: state.sales.length,
        separatorBuilder: (_, _) => const SizedBox(height: MmsSpacing.xs),
        itemBuilder: (context, index) => _buildMobileSaleCard(
          context,
          state.sales[index],
          minButtonHeight: isMobile ? 48.0 : 40.0,
        ),
      ),
    );
  }

  Widget _buildMobileSaleCard(
    BuildContext context,
    LocalSale sale, {
    double minButtonHeight = 48.0,
  }) {
    final colors = context.mmsColors;
    final isCancelled = sale.status == 'CANCELLED';

    return AppCard(
      padding: const EdgeInsets.all(MmsSpacing.md),
      onTap: () => _openSaleDetail(sale),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  sale.id,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13.5,
                    color: colors.textPrimary,
                    fontFeatures: MmsTypography.tabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: MmsSpacing.xs),
              SaleStatusBadge.fromStatus(sale.status),
            ],
          ),
          const SizedBox(height: MmsSpacing.xs),
          Text(
            '${sale.createdAt.toFormattedDateTime()} • ${sale.paymentMethod == 'CARD' ? 'Kart' : 'Nakit'} • #${sale.clientSeq}',
            style: TextStyle(
              fontSize: 12,
              color: colors.textSecondary,
              fontFeatures: MmsTypography.tabularFigures,
            ),
          ),
          const SizedBox(height: MmsSpacing.sm),
          Row(
            children: [
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    Money.formatCents(sale.totalAmount),
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      fontFeatures: MmsTypography.tabularFigures,
                      color: isCancelled
                          ? colors.textTertiary
                          : colors.textPrimary,
                      decoration: isCancelled
                          ? TextDecoration.lineThrough
                          : null,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: MmsSpacing.xs),
              AppButton(
                label: 'Fiş Detay',
                variant: AppButtonVariant.secondary,
                minHeight: minButtonHeight,
                onPressed: () => _openSaleDetail(sale),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _openSaleDetail(LocalSale sale) async {
    await ref.read(salesHistoryProvider.notifier).selectSale(sale.id);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => SaleDetailDialog(saleId: sale.id),
    );
  }

  Widget _buildSummaryReportCard(
    BuildContext context,
    SaleHistoryFilter filter,
  ) {
    final colors = context.mmsColors;
    final reportAsync = ref.watch(salesReportSummaryProvider);

    return AppCard(
      key: const Key('sales_summary_report_card'),
      padding: const EdgeInsets.all(MmsSpacing.md),
      child: reportAsync.when(
        loading: () => const SizedBox(
          height: 44,
          child: Center(child: LinearProgressIndicator()),
        ),
        error: (err, _) => Text(
          'Özet rapor hesaplanamadı: $err',
          style: TextStyle(fontSize: 12.5, color: colors.dangerText),
        ),
        data: (summary) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: MmsSpacing.xs,
                runSpacing: MmsSpacing.xs,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  Wrap(
                    spacing: MmsSpacing.xs,
                    runSpacing: MmsSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        'Özet Rapor (${_periodLabel(filter)})',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: colors.textPrimary,
                        ),
                      ),
                      _quickRangeChip(
                        key: const Key('report_range_all'),
                        label: 'Tümü',
                        selected: filter.startDate == null,
                        onTap: () =>
                            _applyQuickDatePreset(_QuickReportRange.all),
                      ),
                      _quickRangeChip(
                        key: const Key('report_range_today'),
                        label: 'Bugün',
                        selected: false,
                        onTap: () =>
                            _applyQuickDatePreset(_QuickReportRange.today),
                      ),
                      _quickRangeChip(
                        key: const Key('report_range_week'),
                        label: 'Bu Hafta',
                        selected: false,
                        onTap: () =>
                            _applyQuickDatePreset(_QuickReportRange.week),
                      ),
                      _quickRangeChip(
                        key: const Key('report_range_month'),
                        label: 'Bu Ay',
                        selected: false,
                        onTap: () =>
                            _applyQuickDatePreset(_QuickReportRange.month),
                      ),
                      _quickRangeChip(
                        key: const Key('report_range_custom'),
                        label: 'Özel Tarih',
                        selected: filter.startDate != null,
                        onTap: _pickDateRange,
                      ),
                    ],
                  ),
                  AppButton(
                    key: const Key('export_sales_csv_button'),
                    label: _isExportingCsv
                        ? 'Kaydediliyor...'
                        : 'CSV / Excel Olarak Kaydet',
                    icon: Icons.download_rounded,
                    variant: AppButtonVariant.emerald,
                    minHeight: 40,
                    onPressed: _isExportingCsv
                        ? null
                        : () => _exportCsv(summary, filter),
                  ),
                ],
              ),
              const SizedBox(height: MmsSpacing.xs),
              Wrap(
                spacing: MmsSpacing.sm,
                runSpacing: MmsSpacing.xs,
                children: [
                  AppBadge(
                    label:
                        'Net Satış: ${Money.formatCents(summary.netSalesTotalCents)} (${summary.netTransactionCount} işlem)',
                    tone: AppBadgeTone.lime,
                    compact: true,
                  ),
                  AppBadge(
                    label:
                        'Nakit: ${Money.formatCents(summary.cashNetTotalCents)}',
                    tone: AppBadgeTone.success,
                    compact: true,
                  ),
                  AppBadge(
                    label:
                        'Kart: ${Money.formatCents(summary.cardNetTotalCents)}',
                    tone: AppBadgeTone.info,
                    compact: true,
                  ),
                  AppBadge(
                    key: const Key('report_total_purchase_cost_badge'),
                    label:
                        'Alış Maliyeti: ${Money.formatCents(summary.totalPurchaseCostCents)}',
                    tone: AppBadgeTone.warning,
                    compact: true,
                  ),
                  AppBadge(
                    key: const Key('report_estimated_gross_profit_badge'),
                    label:
                        'Tahmini Brüt Kâr: ${Money.formatCents(summary.estimatedGrossProfitCents)}',
                    tone: summary.estimatedGrossProfitCents >= 0
                        ? AppBadgeTone.success
                        : AppBadgeTone.danger,
                    compact: true,
                  ),
                  for (final row in summary.vatBreakdown)
                    AppBadge(
                      label:
                          'KDV %${row.vatRate}: Matrah ${Money.formatCents(row.netBaseCents)} · KDV ${Money.formatCents(row.vatAmountCents)}',
                      tone: AppBadgeTone.neutral,
                      compact: true,
                    ),
                ],
              ),
              if (summary.missingCostProductCount > 0) ...[
                const SizedBox(height: MmsSpacing.xs),
                Text(
                  'Not: ${summary.missingCostProductCount} üründe alış fiyatı tanımlı olmadığı için maliyet ve kâr hesabına dahil edilmedi.',
                  key: const Key('report_missing_cost_note'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: colors.warningText,
                  ),
                ),
              ],
              if (summary.productBreakdown.isNotEmpty) ...[
                const SizedBox(height: MmsSpacing.sm),
                Divider(height: 1, color: colors.border),
                const SizedBox(height: MmsSpacing.xs),
                Text(
                  'Ürün Bazlı Satış ve Kâr Özeti',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: colors.textSecondary,
                  ),
                ),
                const SizedBox(height: MmsSpacing.xxs),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 150),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: summary.productBreakdown.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, color: colors.border),
                    itemBuilder: (context, idx) {
                      final row = summary.productBreakdown[idx];
                      final purchaseLabel = row.unitPurchasePriceCents != null
                          ? Money.formatCents(row.unitPurchasePriceCents!)
                          : '—';
                      final profitLabel = row.unitProfitCents != null
                          ? Money.formatCents(row.unitProfitCents!)
                          : '—';
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          children: [
                            Expanded(
                              flex: 3,
                              child: Text(
                                row.productName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: colors.textPrimary,
                                ),
                              ),
                            ),
                            Expanded(
                              flex: 2,
                              child: Text(
                                'Alış: $purchaseLabel',
                                textAlign: TextAlign.right,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: colors.textSecondary,
                                  fontFeatures: MmsTypography.tabularFigures,
                                ),
                              ),
                            ),
                            Expanded(
                              flex: 2,
                              child: Text(
                                'Satış: ${Money.formatCents(row.unitSalePriceCents)}',
                                textAlign: TextAlign.right,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: colors.textSecondary,
                                  fontFeatures: MmsTypography.tabularFigures,
                                ),
                              ),
                            ),
                            Expanded(
                              flex: 2,
                              child: Text(
                                'Kâr: $profitLabel',
                                textAlign: TextAlign.right,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: row.unitProfitCents == null
                                      ? colors.textTertiary
                                      : (row.unitProfitCents! >= 0
                                          ? colors.successText
                                          : colors.dangerText),
                                  fontFeatures: MmsTypography.tabularFigures,
                                ),
                              ),
                            ),
                            Expanded(
                              flex: 2,
                              child: Text(
                                Money.formatCents(row.netSalesTotalCents),
                                textAlign: TextAlign.right,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: colors.textPrimary,
                                  fontFeatures: MmsTypography.tabularFigures,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ],
              if (_lastExportedCsvPath != null) ...[
                const SizedBox(height: MmsSpacing.xs),
                Text(
                  'Kaydedildi: $_lastExportedCsvPath',
                  key: const Key('sales_csv_export_banner'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: colors.successText,
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _quickRangeChip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return ChoiceChip(
      key: key,
      label: Text(label),
      selected: selected,
      onSelected: (_) => onTap(),
      visualDensity: VisualDensity.compact,
    );
  }
}

enum _QuickReportRange { all, today, week, month }
