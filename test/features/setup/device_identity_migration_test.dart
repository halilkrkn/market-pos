import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:market_pos/features/setup/application/setup_config_notifier.dart';
import 'package:market_pos/features/setup/data/local_setup_config_store.dart';
import 'package:market_pos/features/setup/domain/app_setup_config.dart';
import 'package:path/path.dart' as p;

void main() {
  group('Otomatik Benzersiz Cihaz Kimliği & Android Yükseltme Koruması', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('mms_device_identity_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Windows ve Android ilk kurulumda benzersiz ID, Marketim ve isSetupCompleted=true üretir', () async {
      final winDir = Directory(p.join(tempDir.path, 'win1'));
      final winDir2 = Directory(p.join(tempDir.path, 'win2'));
      final andDir = Directory(p.join(tempDir.path, 'and1'));
      final andDir2 = Directory(p.join(tempDir.path, 'and2'));

      final win1 = await FileSetupConfigStore.inDirectory(
        winDir,
        isAndroidOverride: false,
      ).load();
      final win2 = await FileSetupConfigStore.inDirectory(
        winDir2,
        isAndroidOverride: false,
      ).load();
      final and1 = await FileSetupConfigStore.inDirectory(
        andDir,
        isAndroidOverride: true,
      ).load();
      final and2 = await FileSetupConfigStore.inDirectory(
        andDir2,
        isAndroidOverride: true,
      ).load();

      expect(win1.deviceId, matches(RegExp(r'^POS-WIN-[0-9A-F]{8}$')));
      expect(win2.deviceId, matches(RegExp(r'^POS-WIN-[0-9A-F]{8}$')));
      expect(and1.deviceId, matches(RegExp(r'^POS-AND-[0-9A-F]{8}$')));
      expect(and2.deviceId, matches(RegExp(r'^POS-AND-[0-9A-F]{8}$')));

      expect(win1.deviceId, isNot(win2.deviceId));
      expect(and1.deviceId, isNot(and2.deviceId));
      expect(win1.storeName, 'Marketim');
      expect(and1.storeName, 'Marketim');
      expect(win1.isSetupCompleted, isTrue);
      expect(and1.isSetupCompleted, isTrue);

      // Kalıcı kaydedildiği için ikinci okumada aynı ID korunur.
      final reloadedAnd1 = await FileSetupConfigStore.inDirectory(
        andDir,
        isAndroidOverride: true,
      ).load();
      expect(reloadedAnd1.deviceId, and1.deviceId);
    });

    test('Android eşleşmemiş eski POS-WIN-01 kaydı otomatik POS-AND-... kimliğine taşınır', () async {
      final store = FileSetupConfigStore.inDirectory(
        tempDir,
        isAndroidOverride: true,
      );
      await store.save(
        const AppSetupConfig(
          isSetupCompleted: false,
          deviceId: 'POS-WIN-01',
          deviceName: AppSetupConfig.defaultDeviceName,
        ),
      );

      final migrated = await store.loadAndMigrateDeviceIdentity(
        readDeviceToken: (_) async => null,
        isAndroidOverride: true,
      );

      expect(migrated.deviceId, matches(RegExp(r'^POS-AND-[0-9A-F]{8}$')));
      expect(migrated.deviceId, isNot('POS-WIN-01'));
      expect(migrated.deviceName, AppSetupConfig.defaultAndroidDeviceName);
      expect(migrated.isSetupCompleted, isTrue);

      final persisted = await store.load();
      expect(persisted.deviceId, migrated.deviceId);

      // SetupConfigNotifier üzerindeki koruma da aynı davranışı sağlar.
      final memStore = InMemorySetupConfigStore(
        const AppSetupConfig(deviceId: 'POS-WIN-01'),
      );
      final notifier = SetupConfigNotifier(
        store: memStore,
        initialState: await memStore.load(),
      );
      await notifier.migrateLegacyAndroidDeviceIdIfUnpaired(
        readDeviceToken: (_) async => '   ',
        isAndroidOverride: true,
      );
      expect(notifier.state.deviceId, matches(RegExp(r'^POS-AND-[0-9A-F]{8}$')));
    });

    test('zaten eşleşmiş (token sahibi) Android veya Windows POS-WIN-01 cihaz kimliği ASLA değişmez', () async {
      final andDir = Directory(p.join(tempDir.path, 'paired_and'));
      final andStore = FileSetupConfigStore.inDirectory(
        andDir,
        isAndroidOverride: true,
      );
      await andStore.save(
        const AppSetupConfig(
          isSetupCompleted: true,
          deviceId: 'POS-WIN-01',
        ),
      );

      final keptAndroid = await andStore.loadAndMigrateDeviceIdentity(
        readDeviceToken: (id) async => id == 'POS-WIN-01' ? 'valid-tok' : null,
        isAndroidOverride: true,
      );
      expect(keptAndroid.deviceId, 'POS-WIN-01');

      final winDir = Directory(p.join(tempDir.path, 'paired_win'));
      final winStore = FileSetupConfigStore.inDirectory(
        winDir,
        isAndroidOverride: false,
      );
      await winStore.save(
        const AppSetupConfig(
          isSetupCompleted: true,
          deviceId: 'POS-WIN-01',
        ),
      );
      final keptWindows = await winStore.loadAndMigrateDeviceIdentity(
        readDeviceToken: (_) async => null,
        isAndroidOverride: false,
      );
      expect(keptWindows.deviceId, 'POS-WIN-01');
    });
  });
}
