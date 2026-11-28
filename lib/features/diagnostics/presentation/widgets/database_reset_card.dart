import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/design_system/design_system.dart';
import '../../../../core/platform/mms_ui_profile.dart';
import '../../../../core/security/reset_pin_store.dart';
import '../../../../core/theme/design_tokens.dart';
import '../../../catalog/catalog_providers.dart';
import '../../../dashboard/dashboard_providers.dart';
import '../../../sales/sales_providers.dart';
import '../../../stock/stock_providers.dart';
import '../../application/system_status_notifier.dart';

/// Testlerde Windows Hub + İstemci sıfırlama davranışını kontrol etmek için bayrak.
final databaseResetIsWindowsOverrideProvider = Provider<bool?>((ref) => null);

/// Ayarlar ve Sistem → Gelişmiş ve Teknik Destek altında yer alan
/// PIN korumalı iş verisi sıfırlama kartı (cihaz eşleştirme & Drive korunur).
class DatabaseResetCard extends ConsumerStatefulWidget {
  const DatabaseResetCard({super.key});

  @override
  ConsumerState<DatabaseResetCard> createState() => _DatabaseResetCardState();
}

class _DatabaseResetCardState extends ConsumerState<DatabaseResetCard> {
  bool _hasPin = false;
  bool _isPinLoaded = false;
  bool _isResetting = false;

  @override
  void initState() {
    super.initState();
    _loadPinStatus();
  }

  Future<void> _loadPinStatus() async {
    final hasPin = await ref.read(resetPinStoreProvider).hasPin();
    if (!mounted) return;
    setState(() {
      _hasPin = hasPin;
      _isPinLoaded = true;
    });
  }

  Future<void> _onResetPressed() async {
    if (_isResetting) return;
    final pinStore = ref.read(resetPinStoreProvider);
    var hasPin = await pinStore.hasPin();
    if (!mounted) return;

    if (!hasPin) {
      final created = await _showCreatePinDialog();
      if (!mounted || !created) return;
      await _loadPinStatus();
      if (!mounted) return;
      hasPin = true;
    }

    if (hasPin) {
      await _showTwoStepResetDialog();
    }
  }

  Future<bool> _showCreatePinDialog() async {
    final pinCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String? errorText;

    final created = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          return AlertDialog(
            title: const Text('Sıfırlama PIN\'i Belirle'),
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'İlk sıfırlama işlemi öncesinde 4 ile 6 hane arasında yalnızca rakamlardan oluşan bir güvenlik PIN\'i belirleyin.',
                    style: TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: MmsSpacing.md),
                  TextField(
                    key: const Key('create_pin_input'),
                    controller: pinCtrl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: 'Yeni PIN (4–6 rakam)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: MmsSpacing.sm),
                  TextField(
                    key: const Key('create_pin_confirm_input'),
                    controller: confirmCtrl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: 'Yeni PIN Tekrar',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (errorText != null) ...[
                    const SizedBox(height: MmsSpacing.xs),
                    Text(
                      errorText!,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: ctx.mmsColors.dangerText,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogCtx).pop(false),
                child: const Text('Vazgeç'),
              ),
              FilledButton(
                key: const Key('save_new_pin_button'),
                onPressed: () async {
                  final pin = pinCtrl.text.trim();
                  final confirm = confirmCtrl.text.trim();
                  if (!ResetPinStore.isValidPinFormat(pin)) {
                    setDialogState(() {
                      errorText = 'PIN 4 ile 6 hane arasında yalnızca rakam olmalıdır.';
                    });
                    return;
                  }
                  if (pin != confirm) {
                    setDialogState(() {
                      errorText = 'Girilen PIN değerleri birbiriyle uyuşmuyor.';
                    });
                    return;
                  }
                  await ref.read(resetPinStoreProvider).setPin(pin);
                  if (dialogCtx.mounted) {
                    Navigator.of(dialogCtx).pop(true);
                  }
                },
                child: const Text('PIN\'i Kaydet'),
              ),
            ],
          );
        },
      ),
    );

    return created ?? false;
  }

  Future<void> _showChangePinDialog() async {
    final oldCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String? errorText;

    final changed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          return AlertDialog(
            title: const Text('Sıfırlama PIN\'ini Değiştir'),
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    key: const Key('old_pin_input'),
                    controller: oldCtrl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: 'Mevcut PIN',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: MmsSpacing.sm),
                  TextField(
                    key: const Key('new_pin_input'),
                    controller: newCtrl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: 'Yeni PIN (4–6 rakam)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: MmsSpacing.sm),
                  TextField(
                    key: const Key('new_pin_confirm_input'),
                    controller: confirmCtrl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: 'Yeni PIN Tekrar',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (errorText != null) ...[
                    const SizedBox(height: MmsSpacing.xs),
                    Text(
                      errorText!,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: ctx.mmsColors.dangerText,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogCtx).pop(false),
                child: const Text('Vazgeç'),
              ),
              FilledButton(
                key: const Key('confirm_change_pin_button'),
                onPressed: () async {
                  final oldPin = oldCtrl.text.trim();
                  final newPin = newCtrl.text.trim();
                  final confirm = confirmCtrl.text.trim();
                  if (!ResetPinStore.isValidPinFormat(newPin)) {
                    setDialogState(() {
                      errorText = 'Yeni PIN 4 ile 6 hane arasında yalnızca rakam olmalıdır.';
                    });
                    return;
                  }
                  if (newPin != confirm) {
                    setDialogState(() {
                      errorText = 'Yeni PIN ve tekrarı uyuşmuyor.';
                    });
                    return;
                  }
                  final res = await ref
                      .read(resetPinStoreProvider)
                      .changePin(oldPin, newPin);
                  if (!res.success) {
                    setDialogState(() {
                      errorText = res.errorMessage ?? 'PIN güncellenemedi.';
                    });
                    return;
                  }
                  if (dialogCtx.mounted) {
                    Navigator.of(dialogCtx).pop(true);
                  }
                },
                child: const Text('Güncelle'),
              ),
            ],
          );
        },
      ),
    );

    if (changed == true && mounted) {
      AppSnackbar.show(
        context,
        message: 'Sıfırlama PIN\'i başarıyla güncellendi.',
        tone: AppBadgeTone.success,
      );
    }
  }

  Future<void> _showTwoStepResetDialog() async {
    final pinCtrl = TextEditingController();
    var stepTwo = false;
    String? errorText;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final colors = ctx.mmsColors;
          return AlertDialog(
            title: Text(
              stepTwo
                  ? 'Adım 2/2: PIN ile Onayla'
                  : 'Adım 1/2: Veritabanını Sıfırla',
              style: TextStyle(color: colors.dangerText),
            ),
            content: SizedBox(
              width: 420,
              child: stepTwo
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Text(
                          'Bu işlem geri alınamaz (otomatik emniyet kopyası alınacaktır). Devam etmek için 4–6 haneli PIN kodunu girin:',
                          style: TextStyle(fontSize: 13),
                        ),
                        const SizedBox(height: MmsSpacing.md),
                        TextField(
                          key: const Key('reset_pin_input'),
                          controller: pinCtrl,
                          obscureText: true,
                          keyboardType: TextInputType.number,
                          maxLength: 6,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          decoration: const InputDecoration(
                            labelText: 'Güvenlik PIN\'i',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        if (errorText != null) ...[
                          const SizedBox(height: MmsSpacing.xs),
                          Text(
                            errorText!,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: colors.dangerText,
                            ),
                          ),
                        ],
                      ],
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Silinecek Veriler:',
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: colors.dangerText,
                          ),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          '• Tüm ürünler, ikincil barkodlar ve fiyat geçmişi\n'
                          '• Tüm kategoriler\n'
                          '• Tüm satışlar, iptaller, iadeler ve stok hareketleri',
                          style: TextStyle(fontSize: 13),
                        ),
                        const SizedBox(height: MmsSpacing.md),
                        Text(
                          'Korunacak Kayıtlar:',
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: colors.successText,
                          ),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          '• Cihaz eşleştirmeleri, Hub adresi ve güvenlik sertifikaları\n'
                          '• Google Drive yedekleme bağlantısı ve kurtarma anahtarı\n'
                          '• Sıfırlama öncesi alınan otomatik emniyet yedeği (pre_reset_*.db)',
                          style: TextStyle(fontSize: 13),
                        ),
                      ],
                    ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogCtx).pop(false),
                child: const Text('Vazgeç'),
              ),
              if (!stepTwo)
                FilledButton(
                  key: const Key('reset_step_continue_button'),
                  style: FilledButton.styleFrom(backgroundColor: colors.danger),
                  onPressed: () => setDialogState(() => stepTwo = true),
                  child: const Text('Anladım, Devam Et'),
                )
              else
                FilledButton(
                  key: const Key('confirm_database_reset_button'),
                  style: FilledButton.styleFrom(backgroundColor: colors.danger),
                  onPressed: () async {
                    final pin = pinCtrl.text.trim();
                    final check =
                        await ref.read(resetPinStoreProvider).verifyPin(pin);
                    if (!check.success) {
                      setDialogState(() {
                        errorText = check.errorMessage ?? 'PIN doğrulanamadı.';
                      });
                      return;
                    }
                    if (dialogCtx.mounted) {
                      Navigator.of(dialogCtx).pop(true);
                    }
                  },
                  child: const Text('Kalıcı Olarak Sıfırla'),
                ),
            ],
          );
        },
      ),
    );

    if (confirmed == true && mounted) {
      await _executeBusinessDataReset();
    }
  }

  Future<void> _executeBusinessDataReset() async {
    setState(() => _isResetting = true);
    try {
      final isWindowsOverride = ref.read(databaseResetIsWindowsOverrideProvider);
      final uiProfile = ref.read(mmsUiProfileProvider);
      final isWindowsDesktop =
          isWindowsOverride ?? (Platform.isWindows && !uiProfile.isMobile);

      if (isWindowsDesktop) {
        await ref.read(apiClientProvider).resetHubBusinessData();
      }
      await ref.read(localDatabaseServiceProvider).resetLocalBusinessData();

      await ref.read(catalogProvider.notifier).init();
      await ref.read(salesHistoryProvider.notifier).loadSales();
      ref.invalidate(stockOverviewProvider);
      ref.invalidate(salesReportSummaryProvider);
      ref.invalidate(dashboardSnapshotProvider);
      await ref.read(systemStatusProvider.notifier).refreshLocalMetrics();

      if (!mounted) return;
      AppSnackbar.show(
        context,
        message: 'İş verileri güvenle sıfırlandı; emniyet yedeği oluşturuldu.',
        tone: AppBadgeTone.success,
      );
    } catch (e) {
      if (!mounted) return;
      AppSnackbar.show(
        context,
        message: 'Veritabanı sıfırlanamadı: $e',
        tone: AppBadgeTone.danger,
      );
    } finally {
      if (mounted) {
        setState(() => _isResetting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.mmsColors;

    return AppCard(
      key: const Key('database_reset_card'),
      backgroundColor: colors.dangerBg.withValues(alpha: 0.45),
      borderColor: colors.danger.withValues(alpha: 0.55),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.warning_amber_rounded,
                color: colors.dangerText,
                size: 22,
              ),
              const SizedBox(width: MmsSpacing.xs),
              Expanded(
                child: Text(
                  'Tehlikeli Alan — Veritabanını Sıfırla',
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w800,
                    color: colors.dangerText,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: MmsSpacing.xs),
          Text(
            'Ürün, kategori, satış ve stok geçmişini sıfırlar. Cihaz eşleştirmeleri ve Google Drive yedekleme bağlantısı korunur; işlem öncesi emniyet yedeği alınır.',
            style: TextStyle(fontSize: 12.5, color: colors.textSecondary),
          ),
          const SizedBox(height: MmsSpacing.md),
          Wrap(
            spacing: MmsSpacing.sm,
            runSpacing: MmsSpacing.xs,
            children: [
              AppButton(
                key: const Key('open_database_reset_button'),
                label: _isResetting ? 'Sıfırlanıyor...' : 'Veritabanını Sıfırla',
                icon: Icons.delete_forever_rounded,
                variant: AppButtonVariant.danger,
                minHeight: 48,
                onPressed: _isResetting ? null : _onResetPressed,
              ),
              if (_isPinLoaded && _hasPin)
                AppButton(
                  key: const Key('change_reset_pin_button'),
                  label: 'Sıfırlama PIN\'ini Değiştir',
                  icon: Icons.pin_outlined,
                  variant: AppButtonVariant.secondary,
                  minHeight: 48,
                  onPressed: _isResetting ? null : _showChangePinDialog,
                ),
            ],
          ),
        ],
      ),
    );
  }
}
