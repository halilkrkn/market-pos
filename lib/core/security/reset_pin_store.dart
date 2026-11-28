import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'secure_token_store.dart';
import 'security_providers.dart';

class ResetPinVerificationResult {
  final bool success;
  final bool isLockedOut;
  final int remainingLockoutSeconds;
  final int remainingAttempts;
  final String? errorMessage;

  const ResetPinVerificationResult({
    required this.success,
    this.isLockedOut = false,
    this.remainingLockoutSeconds = 0,
    this.remainingAttempts = ResetPinStore.maxFailedAttempts,
    this.errorMessage,
  });
}

/// Veritabanı sıfırlama işlemi için 4–6 haneli PIN yöneticisi.
///
/// PIN asla düz metin saklanmaz; `SecureTokenStore` (Windows DPAPI / Android
/// Keystore) içinde rastgele 16 bayt salt + SHA-256 (`saltHex:hashHex`) olarak
/// tutulur. 5 ardışık hatalı denemede 60 saniye geçici kilit uygulanır.
class ResetPinStore {
  static const String storageKey = 'mms_db_reset_pin_v1';
  static const int maxFailedAttempts = 5;
  static const Duration lockoutDuration = Duration(seconds: 60);
  static final RegExp _pinRegex = RegExp(r'^\d{4,6}$');

  final SecureTokenStore _tokenStore;
  final DateTime Function() _clock;
  final Random _random;

  int _failedAttempts = 0;
  DateTime? _lockoutUntilUtc;

  ResetPinStore(
    this._tokenStore, {
    DateTime Function()? clock,
    Random? random,
  })  : _clock = clock ?? (() => DateTime.now().toUtc()),
        _random = random ?? Random.secure();

  static bool isValidPinFormat(String pin) => _pinRegex.hasMatch(pin);

  Future<bool> hasPin() async {
    final raw = await _tokenStore.readSecret(storageKey);
    if (raw == null || raw.isEmpty) return false;
    final parts = raw.split(':');
    return parts.length == 2 && parts[0].isNotEmpty && parts[1].isNotEmpty;
  }

  int get remainingLockoutSeconds {
    final until = _lockoutUntilUtc;
    if (until == null) return 0;
    final diff = until.difference(_clock().toUtc());
    if (diff <= Duration.zero) {
      _lockoutUntilUtc = null;
      _failedAttempts = 0;
      return 0;
    }
    return diff.inSeconds + (diff.inMilliseconds % 1000 > 0 ? 1 : 0);
  }

  bool get isLockedOut => remainingLockoutSeconds > 0;

  Future<void> setPin(String pin) async {
    if (!isValidPinFormat(pin)) {
      throw ArgumentError('PIN 4 ile 6 hane arasında yalnızca rakamlardan oluşmalıdır.');
    }
    final saltBytes = List<int>.generate(16, (_) => _random.nextInt(256));
    final saltHex = _toHex(saltBytes);
    final hashHex = _hashPin(saltHex, pin);
    await _tokenStore.saveSecret(storageKey, '$saltHex:$hashHex');
    _failedAttempts = 0;
    _lockoutUntilUtc = null;
  }

  Future<ResetPinVerificationResult> verifyPin(String pin) async {
    final lockSecs = remainingLockoutSeconds;
    if (lockSecs > 0) {
      return ResetPinVerificationResult(
        success: false,
        isLockedOut: true,
        remainingLockoutSeconds: lockSecs,
        remainingAttempts: 0,
        errorMessage:
            'Çok fazla hatalı deneme yapıldı. Lütfen $lockSecs saniye sonra tekrar deneyin.',
      );
    }

    final stored = await _tokenStore.readSecret(storageKey);
    if (stored == null || stored.isEmpty) {
      return const ResetPinVerificationResult(
        success: false,
        errorMessage: 'Henüz tanımlanmış bir sıfırlama PIN\'i bulunmuyor.',
      );
    }
    final parts = stored.split(':');
    if (parts.length != 2 || parts[0].isEmpty || parts[1].isEmpty) {
      return const ResetPinVerificationResult(
        success: false,
        errorMessage: 'Kayıtlı PIN verisi bozuk; yeniden PIN tanımlanmalıdır.',
      );
    }

    if (!isValidPinFormat(pin)) {
      return _recordFailure('PIN 4 ile 6 hane arasında rakamlardan oluşmalıdır.');
    }

    final expectedHash = parts[1];
    final actualHash = _hashPin(parts[0], pin);
    if (_constantTimeEquals(utf8.encode(actualHash), utf8.encode(expectedHash))) {
      _failedAttempts = 0;
      _lockoutUntilUtc = null;
      return const ResetPinVerificationResult(success: true);
    }

    return _recordFailure('Girilen PIN hatalı.');
  }

  Future<ResetPinVerificationResult> changePin(
    String oldPin,
    String newPin,
  ) async {
    final check = await verifyPin(oldPin);
    if (!check.success) {
      return check;
    }
    if (!isValidPinFormat(newPin)) {
      return const ResetPinVerificationResult(
        success: false,
        errorMessage: 'Yeni PIN 4 ile 6 hane arasında yalnızca rakamlardan oluşmalıdır.',
      );
    }
    await setPin(newPin);
    return const ResetPinVerificationResult(success: true);
  }

  ResetPinVerificationResult _recordFailure(String reason) {
    _failedAttempts++;
    if (_failedAttempts >= maxFailedAttempts) {
      _lockoutUntilUtc = _clock().toUtc().add(lockoutDuration);
      final secs = lockoutDuration.inSeconds;
      return ResetPinVerificationResult(
        success: false,
        isLockedOut: true,
        remainingLockoutSeconds: secs,
        remainingAttempts: 0,
        errorMessage:
            '5 ardışık hatalı deneme nedeniyle $secs saniye süreyle kilitlendi.',
      );
    }
    final remaining = maxFailedAttempts - _failedAttempts;
    return ResetPinVerificationResult(
      success: false,
      remainingAttempts: remaining,
      errorMessage: '$reason (Kalan deneme: $remaining)',
    );
  }

  static String _hashPin(String saltHex, String pin) {
    return sha256.convert(utf8.encode('$saltHex:$pin')).toString();
  }

  static String _toHex(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

final resetPinStoreProvider = Provider<ResetPinStore>((ref) {
  return ResetPinStore(ref.watch(secureTokenStoreProvider));
});
