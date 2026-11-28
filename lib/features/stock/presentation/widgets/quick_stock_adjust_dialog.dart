import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mms_client_storage/mms_client_storage.dart';

import '../../../../core/design_system/design_system.dart';
import '../../../../core/theme/design_tokens.dart';
import '../../../../core/utils/user_friendly_error_mapper.dart';
import '../../../diagnostics/application/system_status_notifier.dart';
import '../../../pos/domain/money.dart';
import '../../../sync/domain/sync_coordinator_state.dart';
import '../../../sync/sync_providers.dart';
import '../../stock_providers.dart';

enum QuickStockAdjustMode {
  add,
  adjust,
}

enum _AdjustSubType {
  waste,
  recountTarget,
}

/// Stok ekranında seçili ürün için tek tıkla "Stok Ekle (+)" veya
/// "Fire / Sayım Düzelt (- / hedef stok)" işlemini yürüten diyalog.
class QuickStockAdjustDialog extends ConsumerStatefulWidget {
  final LocalProduct product;
  final QuickStockAdjustMode initialMode;

  const QuickStockAdjustDialog({
    super.key,
    required this.product,
    required this.initialMode,
  });

  @override
  ConsumerState<QuickStockAdjustDialog> createState() =>
      _QuickStockAdjustDialogState();
}

class _QuickStockAdjustDialogState
    extends ConsumerState<QuickStockAdjustDialog> {
  static final Random _rng = Random.secure();

  late QuickStockAdjustMode _mode;
  _AdjustSubType _subType = _AdjustSubType.waste;

  final _quantityController = TextEditingController();
  final _purchasePriceController = TextEditingController();
  final _noteController = TextEditingController();

  late String _operationNonce;
  bool _submitting = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _mode = widget.initialMode;
    _operationNonce = _nextId();
    if (_mode == QuickStockAdjustMode.adjust &&
        _subType == _AdjustSubType.recountTarget) {
      _quantityController.text = Money.formatMilliNumber(widget.product.stock);
    }
  }

  @override
  void dispose() {
    _quantityController.dispose();
    _purchasePriceController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  String _nextId() {
    final ts = DateTime.now().toUtc().microsecondsSinceEpoch;
    final rand = _rng.nextInt(0xFFFFFF).toRadixString(16).padLeft(6, '0');
    return 'stk_${ts}_$rand';
  }

  bool get _isCountable =>
      kCountableStockUnits.contains(widget.product.stockUnit);

  void _switchMode(QuickStockAdjustMode next) {
    if (_mode == next) return;
    setState(() {
      _mode = next;
      _errorMessage = null;
      _operationNonce = _nextId();
      if (_mode == QuickStockAdjustMode.adjust &&
          _subType == _AdjustSubType.recountTarget) {
        _quantityController.text = Money.formatMilliNumber(
          widget.product.stock,
        );
      } else {
        _quantityController.clear();
      }
    });
  }

  void _switchSubType(_AdjustSubType next) {
    if (_subType == next) return;
    setState(() {
      _subType = next;
      _errorMessage = null;
      _operationNonce = _nextId();
      if (next == _AdjustSubType.recountTarget) {
        _quantityController.text = Money.formatMilliNumber(
          widget.product.stock,
        );
      } else {
        _quantityController.clear();
      }
    });
  }

  Future<void> _submit() async {
    final qtyMilli = Money.tryParseQuantityToMilli(_quantityController.text);
    if (qtyMilli == null) {
      setState(() => _errorMessage = 'Geçerli bir miktar giriniz.');
      return;
    }
    if (_isCountable && qtyMilli % Money.quantityScale != 0) {
      setState(
        () => _errorMessage =
            '"${widget.product.stockUnit}" biriminde tam sayı giriniz.',
      );
      return;
    }

    final repo = ref.read(localDatabaseServiceProvider).repository;
    final deviceId = ref.read(apiClientProvider).deviceId;

    setState(() {
      _submitting = true;
      _errorMessage = null;
    });

    try {
      if (_mode == QuickStockAdjustMode.add) {
        if (qtyMilli <= 0) {
          setState(() {
            _submitting = false;
            _errorMessage = 'Eklenecek miktar sıfırdan büyük olmalıdır.';
          });
          return;
        }
        int? purchaseCents;
        final rawPurchase = _purchasePriceController.text.trim();
        if (rawPurchase.isNotEmpty) {
          purchaseCents = Money.tryParseLiraToCents(rawPurchase);
          if (purchaseCents == null || purchaseCents < 0) {
            setState(() {
              _submitting = false;
              _errorMessage = 'Alış fiyatı geçersiz. Örnek: 18,50';
            });
            return;
          }
        }
        await repo.receiveStock(
          receiptId: _operationNonce,
          productId: widget.product.id,
          quantityMilli: qtyMilli,
          unitPurchasePrice: purchaseCents,
          note: _noteController.text,
          deviceId: deviceId,
        );
      } else {
        final note = _noteController.text.trim();
        if (note.isEmpty) {
          setState(() {
            _submitting = false;
            _errorMessage =
                'Fire / sayım düzeltmesi için kısa bir sebep giriniz.';
          });
          return;
        }

        final String movementType;
        final int deltaMilli;
        if (_subType == _AdjustSubType.waste) {
          if (qtyMilli <= 0) {
            setState(() {
              _submitting = false;
              _errorMessage = 'Fire / düşüm miktarı sıfırdan büyük olmalıdır.';
            });
            return;
          }
          movementType = 'FIRE_KAYIP';
          deltaMilli = -qtyMilli;
        } else {
          movementType = 'DUZELTME';
          deltaMilli = qtyMilli - widget.product.stock;
          if (deltaMilli == 0) {
            setState(() {
              _submitting = false;
              _errorMessage = 'Hedef stok mevcut stokla aynı (değişiklik yok).';
            });
            return;
          }
        }

        await repo.adjustStock(
          adjustmentId: _operationNonce,
          productId: widget.product.id,
          deltaMilli: deltaMilli,
          movementType: movementType,
          note: note,
          deviceId: deviceId,
        );
      }

      try {
        await ref.read(systemStatusProvider.notifier).refreshLocalMetrics();
      } catch (e, s) {
        debugPrint(
          '[QuickStockAdjustDialog] refreshLocalMetrics hatası: $e\n$s',
        );
      }
      ref.invalidate(stockOverviewProvider);
      try {
        await ref
            .read(backgroundSyncCoordinatorProvider.notifier)
            .triggerSync(reason: SyncTriggerReason.productCommitted);
      } catch (e, s) {
        debugPrint('[QuickStockAdjustDialog] triggerSync hatası: $e\n$s');
      }

      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _errorMessage = UserFriendlyErrorMapper.map(
          e,
          fallback: 'Stok işlemi kaydedilemedi.',
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.mmsColors;
    final currentStockText = Money.formatMilliWithUnit(
      widget.product.stock,
      widget.product.stockUnit,
    );

    int? previewDeltaMilli;
    if (_mode == QuickStockAdjustMode.adjust &&
        _subType == _AdjustSubType.recountTarget) {
      final parsed = Money.tryParseQuantityToMilli(_quantityController.text);
      if (parsed != null) {
        previewDeltaMilli = parsed - widget.product.stock;
      }
    }

    return AppDialog(
      title: _mode == QuickStockAdjustMode.add
          ? 'Hızlı Stok Ekle (+)'
          : 'Fire / Sayım Düzelt',
      icon: _mode == QuickStockAdjustMode.add
          ? Icons.add_box_rounded
          : Icons.tune_rounded,
      iconColor: _mode == QuickStockAdjustMode.add
          ? colors.emerald
          : colors.warning,
      maxWidth: 520,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(MmsSpacing.sm),
              decoration: BoxDecoration(
                color: colors.surfaceSubtle,
                borderRadius: BorderRadius.circular(MmsRadius.sm),
                border: Border.all(color: colors.border),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.product.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: colors.textPrimary,
                          ),
                        ),
                        if (widget.product.barcode != null)
                          Text(
                            widget.product.barcode!,
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.textTertiary,
                              fontFeatures: MmsTypography.tabularFigures,
                            ),
                          ),
                      ],
                    ),
                  ),
                  AppBadge(
                    label: 'Mevcut: $currentStockText',
                    tone: widget.product.stock <= 0
                        ? AppBadgeTone.danger
                        : AppBadgeTone.info,
                    compact: true,
                  ),
                ],
              ),
            ),
            const SizedBox(height: MmsSpacing.md),
            SegmentedButton<QuickStockAdjustMode>(
              segments: const [
                ButtonSegment(
                  value: QuickStockAdjustMode.add,
                  icon: Icon(Icons.add_circle_outline_rounded),
                  label: Text('Stok Ekle (+)'),
                ),
                ButtonSegment(
                  value: QuickStockAdjustMode.adjust,
                  icon: Icon(Icons.remove_circle_outline_rounded),
                  label: Text('Fire / Sayım'),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: (sel) => _switchMode(sel.first),
            ),
            if (_mode == QuickStockAdjustMode.adjust) ...[
              const SizedBox(height: MmsSpacing.sm),
              SegmentedButton<_AdjustSubType>(
                segments: const [
                  ButtonSegment(
                    value: _AdjustSubType.waste,
                    label: Text('Fire / Kayıp (-)'),
                  ),
                  ButtonSegment(
                    value: _AdjustSubType.recountTarget,
                    label: Text('Sayım (Hedef Stok)'),
                  ),
                ],
                selected: {_subType},
                onSelectionChanged: (sel) => _switchSubType(sel.first),
              ),
            ],
            const SizedBox(height: MmsSpacing.md),
            TextFormField(
              key: const Key('quick_stock_quantity_field'),
              controller: _quantityController,
              autofocus: true,
              keyboardType: TextInputType.numberWithOptions(
                decimal: !_isCountable,
              ),
              onChanged: (_) {
                if (_mode == QuickStockAdjustMode.adjust &&
                    _subType == _AdjustSubType.recountTarget) {
                  setState(() {});
                }
              },
              decoration: InputDecoration(
                labelText: _mode == QuickStockAdjustMode.add
                    ? 'Eklenecek Miktar (${widget.product.stockUnit})'
                    : (_subType == _AdjustSubType.waste
                          ? 'Fire / Düşüm Miktarı (${widget.product.stockUnit})'
                          : 'Sayılan Gerçek Stok (${widget.product.stockUnit})'),
                hintText: _isCountable ? 'Örn: 12' : 'Örn: 2.5',
              ),
            ),
            if (previewDeltaMilli != null && previewDeltaMilli != 0) ...[
              const SizedBox(height: MmsSpacing.xs),
              Text(
                'Uygulanacak fark: ${previewDeltaMilli > 0 ? '+' : ''}${Money.formatMilliWithUnit(previewDeltaMilli, widget.product.stockUnit)}',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: previewDeltaMilli > 0
                      ? colors.successText
                      : colors.warningText,
                ),
              ),
            ],
            if (_mode == QuickStockAdjustMode.add) ...[
              const SizedBox(height: MmsSpacing.sm),
              TextFormField(
                key: const Key('quick_stock_purchase_price_field'),
                controller: _purchasePriceController,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: const InputDecoration(
                  labelText: 'Birim Alış Fiyatı (TL, opsiyonel)',
                  hintText: 'Örn: 18,50',
                ),
              ),
            ],
            const SizedBox(height: MmsSpacing.sm),
            TextFormField(
              key: const Key('quick_stock_note_field'),
              controller: _noteController,
              maxLength: 200,
              decoration: InputDecoration(
                labelText: _mode == QuickStockAdjustMode.add
                    ? 'Not / İrsaliye (opsiyonel)'
                    : 'Sebep / Açıklama (zorunlu)',
                hintText: _mode == QuickStockAdjustMode.add
                    ? 'Örn: Haftalık mal kabulü'
                    : 'Örn: Kırık ambalaj veya raf sayımı',
              ),
            ),
            if (_errorMessage != null) ...[
              const SizedBox(height: MmsSpacing.xs),
              Text(
                _errorMessage!,
                key: const Key('quick_stock_error_text'),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: colors.dangerText,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        AppButton(
          label: 'Vazgeç',
          variant: AppButtonVariant.secondary,
          onPressed: _submitting ? null : () => Navigator.of(context).pop(false),
        ),
        AppButton(
          key: const Key('quick_stock_submit_button'),
          label: _submitting
              ? 'Kaydediliyor...'
              : (_mode == QuickStockAdjustMode.add
                    ? 'Stoğa Ekle'
                    : 'Düzeltmeyi Kaydet'),
          variant: _mode == QuickStockAdjustMode.add
              ? AppButtonVariant.emerald
              : AppButtonVariant.primary,
          isLoading: _submitting,
          onPressed: _submit,
        ),
      ],
    );
  }
}
