import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:qr_flutter/qr_flutter.dart';

import '../../../../core/design_system/design_system.dart';
import '../../../../core/security/security_providers.dart';
import '../../../../core/security/tls_pinned_client_factory.dart';
import '../../../../core/theme/design_tokens.dart';
import '../../../diagnostics/presentation/widgets/diagnostics_card_helpers.dart';
import '../../../setup/setup_providers.dart';
import '../../../sync/application/hub_connection_notifier.dart';
import '../../data/hub_pairing_admin_client.dart';
import '../../data/windows_zero_touch_bootstrapper.dart';

/// Hub yönetim uçları yalnızca loopback'ten kabul edilir: aktif Hub adresinin portu
/// korunarak host 127.0.0.1'e çevrilir.
final hubPairingAdminClientProvider = Provider<HubPairingAdminClient>((ref) {
  final active = ref.watch(hubConnectionProvider.select((s) => s.activeHubUrl));
  final parsed = Uri.tryParse(active ?? '');
  final pinned = ref.watch(pinnedTlsConfigProvider);
  final port = (parsed != null && parsed.hasPort) ? parsed.port : 8945;
  final base = 'https://127.0.0.1:$port';
  final client = pinned != null
      ? MmsPinnedTlsClientFactory.createClient(pinned)
      : http.Client();
  ref.onDispose(client.close);
  return HubPairingAdminClient(
    hubBaseUrl: base,
    httpClient: client,
    readBearerToken: () => ref.read(effectiveDeviceTokenProvider),
  );
});

/// İlk OWNER kurulumunun tamamlanıp tamamlanmadığını okur.
/// Yerel veritabanı başlatılmamış izole widget testlerinde güvenli `false` döner.
final ownerBootstrapCompletedProvider = Provider<bool>((ref) {
  try {
    return ref.watch(
      deviceRoleProvider.select((s) => s.ownerBootstrapCompleted == true),
    );
  } on Object {
    return false;
  }
});

/// Windows masaüstü: telefon bağlama QR kodu üretme ve bekleyen talepleri onaylama.
class PairingApprovalPanel extends ConsumerStatefulWidget {
  const PairingApprovalPanel({super.key});

  @override
  ConsumerState<PairingApprovalPanel> createState() =>
      _PairingApprovalPanelState();
}

class _PairingApprovalPanelState extends ConsumerState<PairingApprovalPanel> {
  final _secretController = TextEditingController();
  Timer? _pollingTimer;
  bool _pollInFlight = false;
  List<PendingPairingRequest> _pending = const [];
  PairingSessionInfo? _session;
  HubReadinessSummary? _readiness;
  String? _message;
  AppBadgeTone _tone = AppBadgeTone.info;
  bool _busy = false;

  @override
  void dispose() {
    _stopPolling();
    _secretController.dispose();
    super.dispose();
  }

  void _startPolling() {
    _stopPolling();
    _pollingTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_pollPendingRequests()),
    );
  }

  void _stopPolling() {
    _pollingTimer?.cancel();
    _pollingTimer = null;
  }

  Future<void> _pollPendingRequests() async {
    if (!mounted || _pollInFlight || _busy) return;
    final activeSession = _session;
    if (activeSession == null) {
      _stopPolling();
      return;
    }
    final expiresAt = activeSession.expiresAt;
    if (expiresAt != null && DateTime.now().toUtc().isAfter(expiresAt.toUtc())) {
      _stopPolling();
      setState(() {
        _session = null;
        _tone = AppBadgeTone.warning;
        _message = 'QR kodun süresi doldu. Yeni QR kod oluşturabilirsiniz.';
      });
      return;
    }

    _pollInFlight = true;
    try {
      final list = await ref
          .read(hubPairingAdminClientProvider)
          .listPendingRequests(adminSecret: _secretController.text);
      if (!mounted) return;
      setState(() => _pending = list);
    } catch (e) {
      ref.read(redactingLoggerProvider).warning(
            'pairing',
            'Bekleyen eşleştirme talepleri otomatik sorgulanamadı: ${e.runtimeType}',
          );
    } finally {
      _pollInFlight = false;
    }
  }

  Future<void> _run(
    Future<String?> Function(HubPairingAdminClient c, String secret) action,
  ) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final msg = await action(
        ref.read(hubPairingAdminClientProvider),
        _secretController.text,
      );
      if (!mounted) return;
      setState(() {
        _tone = AppBadgeTone.success;
        _message = msg;
      });
    } on HubPairingAdminException catch (e) {
      if (!mounted) return;
      setState(() {
        _tone = AppBadgeTone.danger;
        _message = e.message;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _refresh(HubPairingAdminClient c, String secret) async {
    final list = await c.listPendingRequests(adminSecret: secret);
    HubReadinessSummary? readiness;
    try {
      readiness = await c.fetchHubReadiness();
    } catch (e) {
      ref
          .read(redactingLoggerProvider)
          .warning(
            'pairing',
            'Hub sağlık özeti yenilenemedi: ${e.runtimeType}',
          );
    }
    if (mounted) {
      setState(() {
        _pending = list;
        if (readiness != null) _readiness = readiness;
      });
    }
    return list.isEmpty ? 'Onay bekleyen telefon talebi yok.' : null;
  }

  Future<String?> _bootstrapOwner(
    HubPairingAdminClient c,
    String secret,
  ) async {
    final setup = ref.read(setupConfigProvider);
    final res = await c.bootstrapOwner(
      adminSecret: secret,
      deviceId: setup.deviceId,
      deviceName: setup.deviceName,
      registerIfMissing: true,
    );
    if (res.token != null && res.token!.isNotEmpty) {
      await ref
          .read(deviceAuthProvider.notifier)
          .setStoredToken(res.deviceId, res.token!);
      await ref.read(deviceRoleProvider.notifier).refreshRole(force: true);
    }
    HubReadinessSummary? readiness;
    try {
      readiness = await c.fetchHubReadiness();
    } catch (e) {
      ref
          .read(redactingLoggerProvider)
          .warning(
            'pairing',
            'Bootstrap sonrası Hub sağlık özeti yenilenemedi: ${e.runtimeType}',
          );
    }
    if (mounted && readiness != null) {
      setState(() => _readiness = readiness);
    }
    return 'İlk bilgisayar kurulumu (${res.deviceId}) tamamlandı ve mühürlendi.';
  }

  Future<void> _connectZeroTouch() async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final result = await ref.read(windowsZeroTouchRunnerProvider)();
      HubReadinessSummary? readiness;
      if (result.isReady) {
        try {
          readiness = await ref
              .read(hubPairingAdminClientProvider)
              .fetchHubReadiness();
        } catch (e) {
          ref.read(redactingLoggerProvider).warning(
                'pairing',
                'Zero-touch sonrası Hub sağlık özeti yenilenemedi: ${e.runtimeType}',
              );
        }
      }
      if (!mounted) return;
      setState(() {
        if (readiness != null) _readiness = readiness;
        switch (result.status) {
          case WindowsZeroTouchStatus.bootstrapped:
          case WindowsZeroTouchStatus.alreadyConfigured:
            _tone = AppBadgeTone.success;
            _message = result.message ??
                'Ana bilgisayar bağlantısı hazır. QR kod oluşturabilirsiniz.';
          case WindowsZeroTouchStatus.caPinnedOwnerAlreadyExists:
            _tone = AppBadgeTone.warning;
            _message = result.message ??
                'Hub daha önce mühürlenmiş. Mevcut OWNER cihazı veya Gelişmiş / Manuel Kurtarma kullanın.';
          case WindowsZeroTouchStatus.hubUnreachable:
            _tone = AppBadgeTone.warning;
            _message = result.message ??
                'Yerel Master Hub henüz erişilebilir değil. Servis açılınca tekrar deneyin.';
          case WindowsZeroTouchStatus.skippedNotEligible:
            _tone = AppBadgeTone.info;
            _message =
                'Otomatik bağlantı yalnızca Windows ana bilgisayarda (127.0.0.1) çalışır.';
          case WindowsZeroTouchStatus.failed:
            _tone = AppBadgeTone.danger;
            _message =
                result.message ?? 'Otomatik ana bilgisayar bağlantısı başarısız oldu.';
        }
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.mmsColors;
    final bootstrapCompleted = ref.watch(ownerBootstrapCompletedProvider);

    return DiagnosticsSectionCard(
      key: const Key('pairing_approval_panel'),
      title: 'Telefon Bağla',
      subtitle: 'Telefonunuzu bu bilgisayara QR kod ile bağlayın ve onaylayın',
      trailing: AppBadge(
        label: bootstrapCompleted ? 'Hazır' : 'İlk Kurulum',
        tone: bootstrapCompleted ? AppBadgeTone.success : AppBadgeTone.info,
        compact: true,
      ),
      children: [
        Wrap(
          spacing: MmsSpacing.sm,
          runSpacing: MmsSpacing.sm,
          children: [
            if (!bootstrapCompleted)
              SizedBox(
                height: 48,
                child: FilledButton.icon(
                  key: const Key('zero_touch_connect_button'),
                  onPressed: _busy ? null : _connectZeroTouch,
                  icon: const Icon(Icons.link_rounded),
                  label: const Text('Ana Bilgisayarı Otomatik Bağla'),
                ),
              ),
            SizedBox(
              height: 48,
              child: FilledButton.icon(
                key: const Key('pairing_create_session_button'),
                onPressed: _busy
                    ? null
                    : () => _run((c, s) async {
                        final session = await c.createSession(adminSecret: s);
                        if (mounted) {
                          setState(() => _session = session);
                          _startPolling();
                        }
                        return 'QR kod oluşturuldu. Telefondan "QR Kodu Okut ve Bağlan" ile tarayın.';
                      }),
                icon: const Icon(Icons.qr_code_2_rounded),
                label: const Text('QR Kod Oluştur'),
              ),
            ),
            SizedBox(
              height: 48,
              child: OutlinedButton.icon(
                key: const Key('pairing_refresh_button'),
                onPressed: _busy ? null : () => _run(_refresh),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Bekleyen Talepler'),
              ),
            ),
          ],
        ),
        if (_readiness != null) ...[
          const SizedBox(height: MmsSpacing.xs),
          AppBadge(
            key: const Key('hub_recovery_key_health_badge'),
            label: _readiness!.recoveryKeyConfigured
                ? 'Yedek Parolası: Hazır'
                : 'Yedek Parolası: Henüz Belirlenmedi',
            tone: _readiness!.recoveryKeyConfigured
                ? AppBadgeTone.success
                : AppBadgeTone.warning,
            compact: true,
          ),
        ],
        if (_session != null) ...[
          const SizedBox(height: MmsSpacing.sm),
          if (_session!.qrPayload.trim().isNotEmpty) ...[
            Center(
              child: Container(
                key: const Key('pairing_qr_image_container'),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(MmsRadius.md),
                  border: Border.all(color: colors.border),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    QrImageView(
                      key: const Key('pairing_qr_image'),
                      data: _session!.qrPayload,
                      version: QrVersions.auto,
                      size: 220,
                      backgroundColor: Colors.white,
                      eyeStyle: const QrEyeStyle(
                        eyeShape: QrEyeShape.square,
                        color: Colors.black,
                      ),
                      dataModuleStyle: const QrDataModuleStyle(
                        dataModuleShape: QrDataModuleShape.square,
                        color: Colors.black,
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Tek kullanımlık bağlantı kodu — ekran görüntüsünü paylaşmayın.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Colors.black87,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: MmsSpacing.sm),
          ],
          Row(
            children: [
              Expanded(
                child: Text(
                  'Oturum ${_session!.sessionId} · son geçerlilik: ${_session!.expiresAt?.toLocal() ?? '-'}',
                  style: TextStyle(fontSize: 12.5, color: colors.textSecondary),
                ),
              ),
              TextButton.icon(
                key: const Key('pairing_copy_payload_button'),
                onPressed: () =>
                    Clipboard.setData(ClipboardData(text: _session!.qrPayload)),
                icon: const Icon(Icons.copy_rounded, size: 16),
                label: const Text('Bağlantı kodunu kopyala'),
              ),
            ],
          ),
        ],
        for (final r in _pending)
          Padding(
            padding: const EdgeInsets.only(top: MmsSpacing.sm),
            child: Container(
              key: Key('pairing_pending_row_${r.sessionId}'),
              padding: const EdgeInsets.all(MmsSpacing.sm),
              decoration: BoxDecoration(
                color: colors.infoBg,
                borderRadius: BorderRadius.circular(MmsRadius.md),
                border: Border.all(color: colors.primary.withValues(alpha: 0.45)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${r.deviceName} (${r.platform}) · ${r.deviceId}\nAnahtar parmak izi: ${r.publicKeyFingerprint}',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: colors.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: MmsSpacing.xs),
                  SizedBox(
                    height: 48,
                    child: FilledButton(
                      key: Key('pairing_approve_${r.sessionId}'),
                      onPressed: _busy
                          ? null
                          : () => _run((c, s) async {
                              final hadActiveSession = _session != null;
                              await c.approve(
                                sessionId: r.sessionId,
                                adminSecret: s,
                              );
                              if (hadActiveSession ||
                                  _session?.sessionId == r.sessionId) {
                                _stopPolling();
                                if (mounted) {
                                  setState(() => _session = null);
                                }
                              }
                              await _refresh(c, s);
                              return hadActiveSession
                                  ? 'Telefon başarıyla bağlandı.'
                                  : '${r.deviceName} onaylandı. Telefon başarıyla bağlandı.';
                            }),
                      child: const Text('Bağla'),
                    ),
                  ),
                  const SizedBox(width: MmsSpacing.xs),
                  SizedBox(
                    height: 48,
                    child: OutlinedButton(
                      key: Key('pairing_reject_${r.sessionId}'),
                      onPressed: _busy
                          ? null
                          : () => _run((c, s) async {
                              await c.reject(
                                sessionId: r.sessionId,
                                adminSecret: s,
                              );
                              if (_session?.sessionId == r.sessionId) {
                                _stopPolling();
                                if (mounted) {
                                  setState(() => _session = null);
                                }
                              }
                              await _refresh(c, s);
                              return '${r.deviceName} reddedildi.';
                            }),
                      child: const Text('İptal'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (_message != null) ...[
          const SizedBox(height: MmsSpacing.sm),
          DiagnosticsInlineBanner(
            key: const Key('pairing_admin_status_banner'),
            tone: _tone,
            message: _message!,
          ),
        ],
        const SizedBox(height: MmsSpacing.sm),
        Material(
          type: MaterialType.transparency,
          child: Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              key: const Key('pairing_manual_recovery_tile'),
              initiallyExpanded: false,
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(top: MmsSpacing.xs),
              leading: Icon(
                Icons.admin_panel_settings_outlined,
                size: 20,
                color: colors.textSecondary,
              ),
              title: Text(
                'Gelişmiş / Manuel Kurtarma',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: colors.textSecondary,
                ),
              ),
              children: [
                TextField(
                  key: const Key('pairing_admin_secret_field'),
                  controller: _secretController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Yönetici anahtarı',
                    helperText:
                        'Yalnızca kurtarma içindir; kaydedilmez ve ekran kapanınca bellekten silinir.',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (!bootstrapCompleted) ...[
                  const SizedBox(height: MmsSpacing.sm),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: SizedBox(
                      height: 48,
                      child: OutlinedButton.icon(
                        key: const Key('owner_bootstrap_button'),
                        onPressed: _busy ? null : () => _run(_bootstrapOwner),
                        icon: const Icon(Icons.admin_panel_settings_rounded),
                        label: const Text('İlk Kurulumu Tamamla'),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}
