import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../domain/app_setup_config.dart';

/// İstemci kurulum ve çoklu şube/tenant yapılandırması kalıcılık sözleşmesi.
abstract class SetupConfigStore {
  Future<AppSetupConfig> load();
  Future<void> save(AppSetupConfig config);
  Future<void> clear();
}

/// Widget testleri ve geçici oturumlar için bellek içi kurulum deposu.
class InMemorySetupConfigStore implements SetupConfigStore {
  AppSetupConfig _config;

  InMemorySetupConfigStore([AppSetupConfig? initialConfig])
      : _config = initialConfig ?? AppSetupConfig.initial();

  @override
  Future<AppSetupConfig> load() async => _config;

  @override
  Future<void> save(AppSetupConfig config) async {
    _config = config;
  }

  @override
  Future<void> clear() async {
    _config = AppSetupConfig.initial();
  }
}

/// Üretim ortamı için `client_config.json` tabanlı atomik kurulum deposu.
///
/// Yazma işlemleri `.tmp` geçici dosya + rename ile yarıda kalma riskine karşı korunur.
/// İlk kurulumda dosya yoksa platforma özel benzersiz `deviceId` üretip kalıcı kaydeder.
class FileSetupConfigStore implements SetupConfigStore {
  static const String defaultConfigFileName = 'client_config.json';

  final File configFile;
  final bool? isAndroidOverride;
  final Random? random;

  FileSetupConfigStore({
    required this.configFile,
    this.isAndroidOverride,
    this.random,
  });

  factory FileSetupConfigStore.inDirectory(
    Directory dataDir, {
    bool? isAndroidOverride,
    Random? random,
  }) {
    return FileSetupConfigStore(
      configFile: File(p.join(dataDir.path, defaultConfigFileName)),
      isAndroidOverride: isAndroidOverride,
      random: random,
    );
  }

  bool get _isAndroid => isAndroidOverride ?? Platform.isAndroid;

  @override
  Future<AppSetupConfig> load() async {
    try {
      if (!await configFile.exists()) {
        final created = AppSetupConfig.createAutomatic(
          isAndroid: _isAndroid,
          random: random,
        );
        await save(created);
        return created;
      }
      final raw = await configFile.readAsString();
      if (raw.trim().isEmpty) {
        return AppSetupConfig.initial();
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return AppSetupConfig.initial();
      }
      return AppSetupConfig.fromJson(decoded);
    } catch (_) {
      return AppSetupConfig.initial();
    }
  }

  /// Diskteki yapılandırmayı yükler; Android'de eşleşmemiş (token'ı olmayan)
  /// eski `POS-WIN-01` kaydı varsa otomatik olarak `POS-AND-<8_HEX>` kimliğine
  /// taşıyıp kaydeder. Zaten eşleşmiş (token'ı olan) cihazların `deviceId`
  /// değerini ASLA değiştirmez.
  Future<AppSetupConfig> loadAndMigrateDeviceIdentity({
    required Future<String?> Function(String deviceId) readDeviceToken,
    bool? isAndroidOverride,
    Random? random,
  }) async {
    final config = await load();
    final isAndroid = isAndroidOverride ?? _isAndroid;
    if (!isAndroid || config.deviceId != AppSetupConfig.legacyDefaultDeviceId) {
      return config;
    }

    final String? existingToken;
    try {
      existingToken = await readDeviceToken(config.deviceId);
    } catch (_) {
      return config;
    }
    if (existingToken != null && existingToken.trim().isNotEmpty) {
      return config;
    }

    final migrated = config.copyWith(
      deviceId: AppSetupConfig.generateUniqueDeviceId(
        isAndroid: true,
        random: random ?? this.random,
      ),
      deviceName: config.deviceName == AppSetupConfig.defaultDeviceName
          ? AppSetupConfig.defaultAndroidDeviceName
          : config.deviceName,
      isSetupCompleted: true,
      updatedAt: DateTime.now().toUtc(),
    );
    await save(migrated);
    return migrated;
  }

  @override
  Future<void> save(AppSetupConfig config) async {
    if (!configFile.parent.existsSync()) {
      configFile.parent.createSync(recursive: true);
    }
    final tmpFile = File('${configFile.path}.tmp');
    final encoded = const JsonEncoder.withIndent('  ').convert(config.toJson());
    await tmpFile.writeAsString(encoded, flush: true);
    if (await configFile.exists()) {
      await configFile.delete();
    }
    await tmpFile.rename(configFile.path);
  }

  @override
  Future<void> clear() async {
    if (await configFile.exists()) {
      await configFile.delete();
    }
    final tmpFile = File('${configFile.path}.tmp');
    if (await tmpFile.exists()) {
      await tmpFile.delete();
    }
  }
}
