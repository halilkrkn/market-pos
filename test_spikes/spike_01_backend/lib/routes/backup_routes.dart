part of '../server/spike_server.dart';

extension _BackupRoutes on SpikeServer {
  void _registerBackupAndAdminRoutes() {
    // 6. Canlı Snapshot / Yedekleme Uç Noktası (VACUUM INTO - Hardened & Çakışma Korumalı)
    _router.post('/api/v1/backup/snapshot', (Request req) async {
      // SEC-SNAP (Faz 7B): Bu uç ŞİFRESİZ bir merkezi DB kopyası (cihaz token hash/salt
      // değerleri dahil) üretir. Kasa cihazı token'ı ile erişilemez; yalnızca loopback +
      // yapılandırılmış ADMIN_SECRET (Owner) ile çağrılabilir. Rutin yedekler için şifreli
      // `/api/v1/admin/backup` ve zamanlanmış yedekleme kullanılır.
      final adminDenied = _verifyLoopbackAndAdmin(req, actionName: "Şifresiz bakım snapshot'ı");
      if (adminDenied != null) return adminDenied;

      final bodyStr = await req.readAsString();
      Map<String, dynamic> body = {};
      if (bodyStr.isNotEmpty) {
        try {
          body = jsonDecode(bodyStr) as Map<String, dynamic>;
        } catch (e) {
          stderr.writeln(
            '[WARN] İstek JSON gövdesi ayrıştırılamadı (${req.requestedUri.path}): ${e.runtimeType}',
          );
        }
      }

      // SQL Injection karakter kontrolü (Şüpheli karakterler anında 400 ile reddedilir)
      if (body.containsKey('target_path')) {
        final clientPath = body['target_path']?.toString() ?? '';
        if (clientPath.contains("'") ||
            clientPath.contains(';') ||
            clientPath.contains('--') ||
            clientPath.contains('\x00')) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'INVALID_REQUEST',
              'code': 'ERR_MALICIOUS_INPUT',
              'message': 'Geçersiz yedekleme parametresi.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
      }

      // Güvenlik Kuralı: İstemcinin verdiği keyfi dosya yolu KESİNLİKLE kabul edilmez.
      // Dosya yolu sunucu tarafında sabit ve korumalı dizinde üretilir.
      // Not: /backup/snapshot eşzamanlı isteklerde writeQueue üzerinden sıralanır ve
      // benzersiz nonce dosya adı üretir; restore sırasında admissionGate + pauseForMaintenance ile engellenir.
      final targetDir = _backupTargetDir;
      try {
        if (!targetDir.existsSync()) {
          targetDir.createSync(recursive: true);
        }
        final safeBackupPath = _generateUniqueBackupPath(targetDir);

        await writeQueue.enqueue(() async {
          final escapedPath = safeBackupPath.replaceAll("'", "''");
          await db.customStatement("VACUUM INTO '$escapedPath';");
        });

        return Response.ok(
          jsonEncode({
            'status': 'SUCCESS',
            'backup_path': safeBackupPath,
            'timestamp': DateTime.now().toIso8601String(),
          }),
          headers: {'content-type': 'application/json'},
        );
      } catch (e) {
        return Response.internalServerError(
          body: jsonEncode({
            'error': 'SNAPSHOT_FAILED',
            'message': 'Anlık görüntü yedeklemesi başarısız oldu.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
    });

    // 6.1. S5A-4: Merkezi Veritabanı Şifreli Yedekleme (Encrypted Backup with Manifest)
    _router.post('/api/v1/admin/backup', (Request req) async {
      // SEC: Sabit varsayılan admin secret fallback'i kaldırıldı. Yalnızca loopback + yapılandırılmış
      // ADMIN_SECRET ile erişilir; yapılandırılmamışsa fail-closed 503 döner.
      final adminDenied = _verifyLoopbackAndAdmin(req, actionName: 'Yedekleme/geri yükleme yönetimi');
      if (adminDenied != null) return adminDenied;

      final bodyStr = await req.readAsString();
      Map<String, dynamic> body = {};
      if (bodyStr.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(bodyStr);
          if (decoded is! Map<String, dynamic>) {
            return Response(
              400,
              body: jsonEncode({
                'error': 'BAD_REQUEST',
                'code': 'ERR_INVALID_JSON',
                'message': 'İstek gövdesi JSON nesnesi olmalıdır.',
              }),
              headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
            );
          }
          body = decoded;
        } catch (_) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_JSON',
              'message': 'Geçersiz JSON formatı.',
            }),
            headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
          );
        }
      }

      // S2: İstekle parola gönderilmesi (backup_password / recovery_password) reddedilir;
      // şifreleme yalnızca Hub DPAPI kasasında kayıtlı Portable Recovery Password kullanır.
      if (body.containsKey('backup_password') || body.containsKey('recovery_password')) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_BACKUP_PASSWORD_NOT_ACCEPTED',
            'message': 'İstek gövdesinde parola kabul edilmez; Hub yalnızca kayıtlı Kurtarma Parolasını kullanır.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }

      final isMonthly = body['is_monthly_archive'] as bool? ?? false;

      try {
        final result = await createEncryptedHubBackup(
          isMonthlyArchive: isMonthly,
        );

        return Response.ok(
          jsonEncode({
            'status': 'SUCCESS',
            'backup_id': result.backupId,
            'manifest': result.manifest.toJson(),
            'created_at': result.createdAt.toIso8601String(),
            'recovery_key_source': 'HUB_STORED_DPAPI',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on BackupException catch (e) {
        final status = SpikeServer._legacyBackupErrorStatus(e.code, fallback: 500);
        return Response(
          status,
          body: jsonEncode({
            'error': e.code == BackupOperationLock.busyErrorCode ? 'BACKUP_BUSY' : 'BACKUP_FAILED',
            'code': e.code,
            'message': e.message,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } catch (e) {
        stderr.writeln('[ERROR] POST /api/v1/admin/backup beklenmeyen hata: ${e.runtimeType}');
        return Response.internalServerError(
          body: jsonEncode({
            'error': 'BACKUP_FAILED',
            'code': 'ERR_BACKUP_INTERNAL',
            'message': 'Şifreli Hub yedeklemesi sırasında beklenmeyen bir sunucu hatası oluştu.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    // 6.2. S5A-4: Yedekleri Listeleme
    _router.get('/api/v1/admin/backups', (Request req) async {
      // SEC: Sabit varsayılan admin secret fallback'i kaldırıldı. Yalnızca loopback + yapılandırılmış
      // ADMIN_SECRET ile erişilir; yapılandırılmamışsa fail-closed 503 döner.
      final adminDenied = _verifyLoopbackAndAdmin(req, actionName: 'Yedekleme/geri yükleme yönetimi');
      if (adminDenied != null) return adminDenied;

      final storage = LocalStorageProvider(_backupTargetDir);
      final backups = await storage.listBackups();

      return Response.ok(
        jsonEncode({
          'status': 'SUCCESS',
          'count': backups.length,
          'backups': backups.map((b) => b.manifest.toJson()).toList(),
        }),
        headers: {'content-type': 'application/json'},
      );
    });

    // 6.3. S5A-4 / AUD-MED-01: Kontrollü ve Koruyucu Yedekli Geri Yükleme (Restore)
    // HubRestoreService ortak çekirdeği üzerinden restore_epoch artırılır ve aktif
    // cihaz tokenları kontrollü geçersizleştirilir.
    _router.post('/api/v1/admin/restore', (Request req) async {
      // SEC: Sabit varsayılan admin secret fallback'i kaldırıldı. Yalnızca loopback + yapılandırılmış
      // ADMIN_SECRET ile erişilir; yapılandırılmamışsa fail-closed 503 döner.
      final adminDenied = _verifyLoopbackAndAdmin(req, actionName: 'Yedekleme/geri yükleme yönetimi');
      if (adminDenied != null) return adminDenied;

      final Map<String, dynamic> body;
      try {
        final decoded = jsonDecode(await req.readAsString());
        if (decoded is! Map<String, dynamic>) {
          return Response(
            400,
            body: jsonEncode({
              'error': 'BAD_REQUEST',
              'code': 'ERR_INVALID_JSON',
              'message': 'İstek gövdesi geçerli bir JSON nesnesi olmalıdır.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        body = decoded;
      } on FormatException {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_JSON',
            'message': 'İstek gövdesi geçerli JSON biçiminde olmalıdır.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }
      final backupId = (body['backup_id'] as String?)?.trim();
      // ADR-023 B1.7: Varsayılan anahtar Portable Recovery Password'dür. Makineye bağlı
      // pepper yalnızca AYNI makinede alınmış eski S5A-4 yedeklerini açmak için ve yalnızca
      // açık `legacy_machine_key: true` onayıyla kullanılır (sessiz fallback yoktur).
      final explicitPassword = body['backup_password'] as String?;
      final useLegacyMachineKey = body['legacy_machine_key'] == true;

      if (backupId == null || backupId.isEmpty) {
        return Response(
          400,
          body: jsonEncode({'error': 'BAD_REQUEST', 'message': 'backup_id parametresi zorunludur.'}),
          headers: {'content-type': 'application/json'},
        );
      }
      if (!SpikeServer._safeBackupIdPattern.hasMatch(backupId)) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'BAD_REQUEST',
            'code': 'ERR_INVALID_BACKUP_ID',
            'message': 'Geçersiz yedek kimliği.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final storage = LocalStorageProvider(_backupTargetDir);
      final targetLiveDb = dbFile ?? File(p.join(Directory.current.path, 'market_master.db'));

      try {
        final result = await _backupOperationLock.synchronized(
          BackupOperationKind.restore,
          () async {
            final effectivePassword = (explicitPassword == null && useLegacyMachineKey)
                ? pepperManager.pepper
                : await _resolvePortableBackupPassword(
                    explicitPassword,
                    enforceMinimumLength: false,
                  );

            File? packageFile;
            final hubCandidate =
                File(p.join(_backupTargetDir.path, 'hub_backup_$backupId.mmsbak'));
            if (await hubCandidate.exists()) {
              packageFile = hubCandidate;
            } else {
              final legacyCandidate = await storage.getBackupFile(backupId);
              if (await legacyCandidate.exists()) {
                packageFile = legacyCandidate;
              }
            }
            if (packageFile == null || !(await packageFile.exists())) {
              throw BackupException(
                'ERR_BACKUP_NOT_FOUND',
                'Yedek dosyası bulunamadı: $backupId',
              );
            }

            return HubRestoreService.restoreFromEncryptedPackage(
              packageFile: packageFile,
              recoveryPassword: effectivePassword,
              safetyBackupPassword: effectivePassword,
              liveDbFile: targetLiveDb,
              backupDir: _backupTargetDir,
              lock: _backupOperationLock,
              acquireLock: false,
              expectedTenantId: tenantId,
              expectedStoreId: storeId,
              expectedHubId: hubId,
              minSupportedSchemaVersion: 1,
              maxSupportedSchemaVersion: max(4, db.schemaVersion),
              kdfIterations: hubRestoreSafetyKdfIterations,
              pauseAndCloseLiveDb: () async {
                await lifecycle.admissionGate.pauseForMaintenance(allowedRemaining: 1);
                await writeQueue.pauseForMaintenance();
                try {
                  await db.checkpointWal(mode: 'TRUNCATE');
                } catch (e) {
                  stderr.writeln(
                    '[WARN] Admin restore öncesi WAL checkpoint uyarısı: ${e.runtimeType}',
                  );
                }
                await db.close();
              },
              reopenLiveDb: (File dbPath) async {
                final reopened = SpikeDatabase(dbPath);
                this.db = reopened;
                lifecycle.db = reopened;
                return reopened;
              },
              onDbReopened: (_, __) async {
                writeQueue.resumeAfterMaintenance();
                lifecycle.admissionGate.resumeAfterMaintenance();
                await _verifyOrInitializeHubIdentity();
              },
            );
          },
        );

        return Response.ok(
          jsonEncode({
            'status': 'RESTORED',
            'backup_id': result.backupId,
            'safety_backup_path': result.safetyBackupPath,
            'safety_backup_encrypted': result.safetyBackupEncrypted,
            'restored_at': result.restoredAtUtc.toIso8601String(),
            'restored_at_utc': result.restoredAtUtc.toIso8601String(),
            'restore_epoch': result.restoreEpoch,
            'invalidated_active_device_count': result.invalidatedActiveDeviceCount,
            'preserved_revoked_device_count': result.preservedRevokedDeviceCount,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on BackupCryptoException catch (e) {
        writeQueue.resumeAfterMaintenance();
        lifecycle.admissionGate.resumeAfterMaintenance();
        return Response(
          400,
          body: jsonEncode({
            'error': 'RESTORE_FAILED',
            'code': 'ERR_DECRYPTION_FAILED',
            'message': e.message,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on BackupException catch (e) {
        writeQueue.resumeAfterMaintenance();
        lifecycle.admissionGate.resumeAfterMaintenance();
        final status = SpikeServer._legacyBackupErrorStatus(e.code, fallback: 400);
        return Response(
          status,
          body: jsonEncode({
            'error': 'RESTORE_FAILED',
            'code': e.code,
            'message': e.message,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } catch (e) {
        writeQueue.resumeAfterMaintenance();
        lifecycle.admissionGate.resumeAfterMaintenance();
        return Response.internalServerError(
          body: jsonEncode({
            'error': 'INTERNAL_ERROR',
            'message': e.toString(),
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    // 6.3.1 Faz 3: Zamanlanmış yedek durumu ve geçmişi (Owner / loopback + admin)
    _router.get('/api/v1/admin/backup/status', (Request req) async {
      final adminDenied = _verifyLoopbackAndAdmin(req, actionName: 'Yedekleme durumu');
      if (adminDenied != null) return adminDenied;
      final policy = backupSchedule ?? BackupSchedulePolicy.disabled;
      final state = await BackupScheduleStateStore(backupScheduleStateFile).load();
      _backupScheduleState = state;
      return Response.ok(
        jsonEncode({
          'status': 'SUCCESS',
          'policy': policy.toJson(),
          'state': state.toJson(),
          'next_due_at': policy.nextDueAt(state)?.toUtc().toIso8601String(),
          'overdue': policy.isOverdue(state: state, now: DateTime.now().toUtc()),
          'backup_dir': _backupTargetDir.path,
        }),
        headers: {'content-type': 'application/json'},
      );
    });

    // 6.4. S5A-4: Saklama Süresi Temizliği (Retention Prune)
    _router.post('/api/v1/admin/backup/prune', (Request req) async {
      // SEC: Sabit varsayılan admin secret fallback'i kaldırıldı. Yalnızca loopback + yapılandırılmış
      // ADMIN_SECRET ile erişilir; yapılandırılmamışsa fail-closed 503 döner.
      final adminDenied = _verifyLoopbackAndAdmin(req, actionName: 'Yedekleme/geri yükleme yönetimi');
      if (adminDenied != null) return adminDenied;

      final storage = LocalStorageProvider(_backupTargetDir);
      try {
        final pruned = await _backupOperationLock.synchronized(
          BackupOperationKind.backup,
          () => const RetentionPolicyManager().executePruning(storage),
        );

        return Response.ok(
          jsonEncode({
            'status': 'PRUNED',
            'count': pruned.length,
            'pruned_backup_ids': pruned,
          }),
          headers: {'content-type': 'application/json'},
        );
      } on BackupException catch (e) {
        final status = e.code == BackupOperationLock.busyErrorCode ? 409 : 500;
        return Response(
          status,
          body: jsonEncode({
            'error': e.code == BackupOperationLock.busyErrorCode ? 'BACKUP_BUSY' : 'PRUNE_FAILED',
            'code': e.code,
            'message': e.message,
          }),
          headers: {'content-type': 'application/json'},
        );
      }
    });

    // 6.5. Faz B-2: Hub Google Drive Backup OAuth PKCE Handoff ve Durumu (OV-01 & OV-02)
    _router.post('/api/v1/backup/oauth/connect', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Hub Google Drive OAuth bağlantısı',
      );
      if (denied != null) return denied;
      final replayDenied = await _verifyReplayProtection(
        req,
        actionName: 'Hub Google Drive OAuth bağlantısı',
      );
      if (replayDenied != null) return replayDenied;

      Map<String, dynamic> body;
      try {
        final raw = await req.readAsString();
        final decoded = raw.trim().isEmpty ? <String, dynamic>{} : jsonDecode(raw);
        if (decoded is! Map) {
          throw const FormatException('JSON nesnesi bekleniyor');
        }
        body = Map<String, dynamic>.from(decoded);
      } catch (_) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_INVALID_JSON',
            'message': 'Geçersiz JSON gövdesi.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }

      final authCode = (body['auth_code'] as String?) ?? (body['code'] as String?) ?? '';
      final codeVerifier = (body['code_verifier'] as String?) ?? '';
      final redirectUri = (body['redirect_uri'] as String?) ?? '';
      final rawClientId = (body['client_id'] as String?)?.trim() ?? '';
      final clientId =
          rawClientId.isNotEmpty ? rawClientId : backupOAuthClientId;
      final rawClientSecret = (body['client_secret'] as String?)?.trim();
      final clientSecret = (rawClientSecret != null && rawClientSecret.isNotEmpty)
          ? rawClientSecret
          : backupOAuthClientSecret;
      final accountEmail = body['account_email'] as String?;
      final folderId = body['folder_id'] as String?;

      try {
        final status = await hubBackupOAuthService.connectWithPkce(
          authCode: authCode,
          codeVerifier: codeVerifier,
          redirectUri: redirectUri,
          clientId: clientId,
          clientSecret: clientSecret,
          accountEmail: accountEmail,
          folderId: folderId,
        );
        final actorId =
            (req.context['authenticated_device_id'] as String?) ?? 'HUB_ADMIN';
        await writeQueue.enqueue(() async {
          await db.into(db.deviceAuditLogs).insert(
                DeviceAuditLogsCompanion(
                  deviceId: Value(actorId),
                  action: const Value('BACKUP_OAUTH_CONNECT'),
                  details: Value(
                    'Hub backup Drive OAuth connected (scope=${status.scope})',
                  ),
                ),
              );
        });
        return Response.ok(
          jsonEncode(status.toJson()),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on HubBackupOAuthException catch (e) {
        final statusCode = e.code == 'ERR_INVALID_PKCE_HANDOFF' ? 400 : 502;
        return Response(
          statusCode,
          body: jsonEncode({
            'error': 'OAUTH_CONNECT_FAILED',
            'code': e.code,
            'message': e.message,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    _router.get('/api/v1/backup/oauth/status', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Hub Google Drive OAuth durumu',
      );
      if (denied != null) return denied;

      try {
        final status = await hubBackupOAuthService.getStatus();
        return Response.ok(
          jsonEncode(status.toJson()),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on HubBackupOAuthException catch (e) {
        return Response(
          500,
          body: jsonEncode({
            'error': 'OAUTH_STORE_ERROR',
            'code': e.code,
            'message': e.message,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    _router.post('/api/v1/backup/oauth/disconnect', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Hub Google Drive OAuth bağlantısını kesme',
      );
      if (denied != null) return denied;
      final replayDenied = await _verifyReplayProtection(
        req,
        actionName: 'Hub Google Drive OAuth bağlantısını kesme',
      );
      if (replayDenied != null) return replayDenied;

      await hubBackupOAuthService.disconnect();
      final actorId =
          (req.context['authenticated_device_id'] as String?) ?? 'HUB_ADMIN';
      await writeQueue.enqueue(() async {
        await db.into(db.deviceAuditLogs).insert(
              DeviceAuditLogsCompanion(
                deviceId: Value(actorId),
                action: const Value('BACKUP_OAUTH_DISCONNECT'),
                details: const Value('Hub backup Drive OAuth disconnected'),
              ),
            );
      });
      return Response.ok(
        jsonEncode(HubBackupOAuthStatus.disconnected.toJson()),
        headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
      );
    });

    // 6.6. Faz B-3: Hub Merkezi Yedekleme 12-Durum Orkestrasyon Uçları
    _router.get('/api/v1/backup/status', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Hub merkezi yedekleme durumu',
      );
      if (denied != null) return denied;

      final oauthStatus = await hubBackupOAuthService.getStatus();
      final hasRecoveryKey = await hubRecoveryKeyStore.hasRecoveryPassword();
      final jobsSnap = await hubBackupOrchestrator.getStatusSnapshot();

      return Response.ok(
        jsonEncode({
          'oauth': oauthStatus.toJson(),
          'has_recovery_key': hasRecoveryKey,
          'schedule': jobsSnap.schedule.toJson(),
          'last_completed_date_local': jobsSnap.lastCompletedDateLocal,
          'last_completed_at_utc': jobsSnap.lastCompletedAtUtc?.toUtc().toIso8601String(),
          'latest_job': jobsSnap.latestJob?.toJson(),
          'jobs': jobsSnap.jobs.take(20).map((j) => j.toJson()).toList(),
          // S1: Son başarısız zamanlayıcı turu (yoksa null). Parola/token içermez.
          'scheduler_last_error': hubBackupOrchestrator.lastSchedulerError?.toJson(),
        }),
        headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
      );
    });

    _router.get('/api/v1/backup/list', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Hub merkezi yedek listesi',
      );
      if (denied != null) return denied;

      final jobsSnap = await hubBackupOrchestrator.getStatusSnapshot();
      return Response.ok(
        jsonEncode({
          'jobs': jobsSnap.jobs.map((j) => j.toJson()).toList(),
        }),
        headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
      );
    });

    // AUD-CRIT-03: Google Drive `MARKET MMS Yedekleri/Hub` merkezi yedeklerini listeler
    _router.get('/api/v1/backup/drive/list', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Google Drive merkezi Hub yedek listesi',
      );
      if (denied != null) return denied;

      try {
        final backups = await hubBackupOrchestrator.listDriveBackups();
        return Response.ok(
          jsonEncode({
            'backups': backups.map((b) => b.toJson()).toList(),
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on DriveResumableUploadException catch (e) {
        final status = e.kind == DriveUploadFailureKind.authFailure ? 401 : 502;
        return Response(
          status,
          body: jsonEncode({'error': e.code, 'code': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on HubBackupOAuthException catch (e) {
        final status = e.code == 'FAILED_AUTH' ? 401 : 502;
        return Response(
          status,
          body: jsonEncode({'error': e.code, 'code': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    _router.post('/api/v1/backup/recovery-key', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Hub katılımsız kurtarma anahtarı tanımlama',
      );
      if (denied != null) return denied;
      final replayDenied = await _verifyReplayProtection(
        req,
        actionName: 'Hub katılımsız kurtarma anahtarı tanımlama',
      );
      if (replayDenied != null) return replayDenied;

      final body = await _decodeJsonBodyOrEmpty(req);
      final password = (body['recovery_password'] as String?) ?? '';
      try {
        await hubRecoveryKeyStore.saveRecoveryPassword(password);
        hubBackupOrchestrator.clearTickErrorIfCodes(const {
          'ERR_RECOVERY_KEY_NOT_CONFIGURED',
          'ERR_RECOVERY_KEY_REQUIRED',
          'ERR_RECOVERY_KEY_CORRUPTED',
        });
        final actorId =
            (req.context['authenticated_device_id'] as String?) ?? 'HUB_ADMIN';
        await writeQueue.enqueue(() async {
          await db.into(db.deviceAuditLogs).insert(
                DeviceAuditLogsCompanion(
                  deviceId: Value(actorId),
                  action: const Value('BACKUP_RECOVERY_KEY_SET'),
                  details: const Value('Unattended Hub backup recovery key stored in DPAPI'),
                ),
              );
        });
        return Response.ok(
          jsonEncode({'has_recovery_key': true}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on HubRecoveryKeyException catch (e) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_RECOVERY_KEY',
            'code': e.code,
            'message': e.message,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    _router.post('/api/v1/backup/schedule', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Hub merkezi yedekleme zamanlaması',
      );
      if (denied != null) return denied;
      final replayDenied = await _verifyReplayProtection(
        req,
        actionName: 'Hub merkezi yedekleme zamanlaması',
      );
      if (replayDenied != null) return replayDenied;

      final body = await _decodeJsonBodyOrEmpty(req);
      final enabled = (body['enabled'] as bool?) ?? false;
      final dailyHour = (body['daily_hour_local'] as num?)?.toInt() ?? 0;
      final dailyMinute = (body['daily_minute_local'] as num?)?.toInt() ?? 0;
      final uploadToDrive = (body['upload_to_drive'] as bool?) ?? true;
      final recoveryPassword = body['recovery_password'] as String?;
      final triggerInitial = (body['trigger_initial_if_due'] as bool?) ?? true;

      try {
        final next = await hubBackupOrchestrator.configureSchedule(
          enabled: enabled,
          dailyHourLocal: dailyHour,
          dailyMinuteLocal: dailyMinute,
          uploadToDrive: uploadToDrive,
          unattendedRecoveryPassword: recoveryPassword,
          triggerInitialIfDue: triggerInitial,
        );
        return Response.ok(
          jsonEncode({
            'schedule': next.schedule.toJson(),
            'latest_job': next.latestJob?.toJson(),
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on HubRecoveryKeyException catch (e) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_SCHEDULE_CONFIG',
            'code': e.code,
            'message': e.message,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on ArgumentError catch (e) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_SCHEDULE_CONFIG',
            'code': 'ERR_INVALID_SCHEDULE',
            'message': e.message?.toString() ?? 'Geçersiz zamanlama parametresi.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    _router.post('/api/v1/backup/run', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Hub merkezi yedekleme başlatma',
      );
      if (denied != null) return denied;
      final replayDenied = await _verifyReplayProtection(
        req,
        actionName: 'Hub merkezi yedekleme başlatma',
      );
      if (replayDenied != null) return replayDenied;

      final body = await _decodeJsonBodyOrEmpty(req);
      // S2: Manuel yedek YALNIZCA Hub'da kayıtlı Portable Recovery Password ile
      // şifrelenir. İstekle parola gönderilmesi (yerel veya uzak OWNER) reddedilir;
      // böylece kullanıcının hatırlayamayacağı kaydedilmemiş bir parolayla Drive
      // yedeği oluşturulamaz. Parola önce POST /api/v1/backup/recovery-key ile kaydedilir.
      if (body.containsKey('recovery_password')) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_RECOVERY_PASSWORD_NOT_ACCEPTED',
            'message': 'Manuel yedek istekte gönderilen parolayı kullanmaz. Önce kurtarma '
                'parolasını kaydedin (POST /api/v1/backup/recovery-key); yedek kayıtlı '
                'parolayla şifrelenir.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }

      try {
        final job = await hubBackupOrchestrator.triggerBackup(
          trigger: HubBackupTrigger.manual,
        );
        return Response.ok(
          jsonEncode({
            ...job.toJson(),
            // S2: Paketin hangi parolayla şifrelendiği açıkça belirtilir.
            'recovery_key_source': 'HUB_STORED_DPAPI',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on BackupException catch (e) {
        final code = e.code == BackupOperationLock.busyErrorCode ? 409 : 400;
        return Response(
          code,
          body: jsonEncode({'error': e.code, 'code': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on BackupCryptoException catch (e) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_RECOVERY_PASSWORD',
            'code': 'ERR_WEAK_RECOVERY_PASSWORD',
            'message': e.message,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on HubRecoveryKeyException catch (e) {
        return Response(
          400,
          body: jsonEncode({'error': e.code, 'code': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    // 6.7. Faz B-4 & AUD-CRIT-03: Taşınabilir MMSBAK02/01 Paketinden (Yerel veya Google Drive)
    // Hub Geri Yükleme + restore_epoch + Token Geçersizleştirme
    _router.post('/api/v1/backup/restore', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Hub merkezi yedekten geri yükleme',
      );
      if (denied != null) return denied;
      final replayDenied = await _verifyReplayProtection(
        req,
        actionName: 'Hub merkezi yedekten geri yükleme',
      );
      if (replayDenied != null) return replayDenied;

      final body = await _decodeJsonBodyOrEmpty(req);
      final backupId = (body['backup_id'] as String?)?.trim() ?? '';
      final driveFileId = (body['drive_file_id'] as String?)?.trim() ?? '';
      final packagePath = (body['package_path'] as String?)?.trim() ?? '';
      final recoveryPassword = (body['recovery_password'] as String?) ?? '';

      if (recoveryPassword.isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_RECOVERY_PASSWORD_REQUIRED',
            'message': 'Kurtarma parolası zorunludur.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }

      // GÜVENLİK: Keyfi dosya yolu yalnızca Hub bilgisayarındaki loopback + admin
      // secret çağrısında (Windows UI, USB içe aktarma) kabul edilir. Uzak OWNER cihazı
      // yalnızca Hub yedek dizinindeki/Drive'daki `backup_id` veya `drive_file_id` seçebilir.
      // UNC / ağ yolları (`\\sunucu\paylaşım`) her durumda reddedilir.
      final isRemoteDevice = req.context['authenticated_device_id'] != null;
      if (packagePath.isNotEmpty) {
        final pathDenied = _validateRestorePackagePath(
          packagePath,
          isRemoteDevice: isRemoteDevice,
        );
        if (pathDenied != null) return pathDenied;
      }
      if (packagePath.isEmpty && backupId.isNotEmpty && !SpikeServer._safeBackupIdPattern.hasMatch(backupId)) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_INVALID_BACKUP_ID',
            'message': 'Geçersiz yedek kimliği.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
      if (driveFileId.isNotEmpty &&
          !ResumableDriveUploader.isValidDriveFileId(driveFileId)) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_INVALID_DRIVE_FILE_ID',
            'message': 'Geçersiz Google Drive dosya kimliği.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
      if (packagePath.isEmpty && backupId.isEmpty && driveFileId.isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_BACKUP_SELECTOR_REQUIRED',
            'message': 'Geri yükleme için backup_id, drive_file_id veya package_path gereklidir.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }

      final targetLiveDb =
          dbFile ?? File(p.join(Directory.current.path, 'market_master.db'));
      // `kdf_iterations` istek gövdesinden ALINMAZ (uzak çağıran safety snapshot
      // şifrelemesini zayıflatamaz); yalnızca sunucu yapılandırması kullanılır.
      final kdfIters = hubRestoreSafetyKdfIterations;
      Directory? tempDriveDownloadDir;
      try {
        final result = await _backupOperationLock.synchronized(
          BackupOperationKind.restore,
          () async {
            File? packageFile;
            if (packagePath.isNotEmpty) {
              final f = File(packagePath);
              if (await f.exists() && f.path.toLowerCase().endsWith('.mmsbak')) {
                packageFile = f;
              }
            } else {
              if (backupId.isNotEmpty) {
                final candidate = File(
                  p.join(_backupTargetDir.path, 'hub_backup_$backupId.mmsbak'),
                );
                if (await candidate.exists()) {
                  packageFile = candidate;
                } else {
                  try {
                    final legacyFile = await LocalStorageProvider(_backupTargetDir)
                        .getBackupFile(backupId);
                    if (await legacyFile.exists()) {
                      packageFile = legacyFile;
                    }
                  } catch (e) {
                    stderr.writeln(
                      '[WARN] Legacy yedek dosyası arama atlandı (backupId=$backupId): ${e.runtimeType}',
                    );
                  }
                }
              }

              // Yerel önbellekte yoksa (7+ gün temizliği veya yeni PC felaket kurtarma):
              // Google Drive'dan akışlı indir, boyut + SHA-256 + MMSBAK yapısı doğrula.
              if ((packageFile == null || !(await packageFile.exists())) &&
                  (driveFileId.isNotEmpty || backupId.isNotEmpty)) {
                tempDriveDownloadDir = await Directory.systemTemp.createTemp(
                  'mms_hub_drive_dl_',
                );
                final downloaded =
                    await hubBackupOrchestrator.downloadBackupFromDrive(
                  backupId: backupId.isEmpty ? null : backupId,
                  driveFileId: driveFileId.isEmpty ? null : driveFileId,
                  targetDir: tempDriveDownloadDir!,
                );
                packageFile = downloaded.file;
              }
            }

            if (packageFile == null || !(await packageFile.exists())) {
              throw const BackupException(
                'ERR_BACKUP_NOT_FOUND',
                'Geri yüklenecek yedek paketi bulunamadı.',
              );
            }

            return HubRestoreService.restoreFromEncryptedPackage(
              packageFile: packageFile,
              recoveryPassword: recoveryPassword,
              liveDbFile: targetLiveDb,
              backupDir: _backupTargetDir,
              lock: _backupOperationLock,
              acquireLock: false,
              expectedTenantId: tenantId,
              expectedStoreId: storeId,
              expectedHubId: hubId,
              maxSupportedSchemaVersion: max(4, db.schemaVersion),
              kdfIterations: kdfIters,
              pauseAndCloseLiveDb: () async {
                await lifecycle.admissionGate.pauseForMaintenance(allowedRemaining: 1);
                await writeQueue.pauseForMaintenance();
                try {
                  await db.checkpointWal(mode: 'TRUNCATE');
                } catch (e) {
                  stderr.writeln(
                    '[WARN] Admin restore öncesi WAL checkpoint uyarısı: ${e.runtimeType}',
                  );
                }
                await db.close();
              },
              reopenLiveDb: (File dbPath) async {
                final reopened = SpikeDatabase(dbPath);
                this.db = reopened;
                lifecycle.db = reopened;
                return reopened;
              },
              onDbReopened: (_, __) async {
                writeQueue.resumeAfterMaintenance();
                lifecycle.admissionGate.resumeAfterMaintenance();
                await _verifyOrInitializeHubIdentity();
              },
            );
          },
        );

        return Response.ok(
          jsonEncode(result.toJson(maskPaths: isRemoteDevice)),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on DriveResumableUploadException catch (e) {
        writeQueue.resumeAfterMaintenance();
        lifecycle.admissionGate.resumeAfterMaintenance();
        final int status;
        if (e.code == 'ERR_BACKUP_NOT_FOUND' || e.statusCode == 404) {
          status = 404;
        } else if (e.kind == DriveUploadFailureKind.authFailure) {
          status = 401;
        } else if (e.kind == DriveUploadFailureKind.integrityVerificationFailed ||
            e.kind == DriveUploadFailureKind.invalidInput) {
          status = 400;
        } else {
          status = 502;
        }
        return Response(
          status,
          body: jsonEncode({'error': e.code, 'code': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on HubBackupOAuthException catch (e) {
        writeQueue.resumeAfterMaintenance();
        lifecycle.admissionGate.resumeAfterMaintenance();
        final status = e.code == 'FAILED_AUTH' ? 401 : 502;
        return Response(
          status,
          body: jsonEncode({'error': e.code, 'code': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on BackupCryptoException catch (e) {
        writeQueue.resumeAfterMaintenance();
        lifecycle.admissionGate.resumeAfterMaintenance();
        return Response(
          400,
          body: jsonEncode({
            'error': 'RESTORE_DECRYPT_FAILED',
            'code': 'ERR_RESTORE_DECRYPT_FAILED',
            'message': e.message,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on BackupException catch (e) {
        writeQueue.resumeAfterMaintenance();
        lifecycle.admissionGate.resumeAfterMaintenance();
        final status = e.code == BackupOperationLock.busyErrorCode
            ? 409
            : (e.code == 'ERR_BACKUP_NOT_FOUND' ? 404 : 400);
        return Response(
          status,
          body: jsonEncode({'error': e.code, 'code': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } catch (e) {
        writeQueue.resumeAfterMaintenance();
        lifecycle.admissionGate.resumeAfterMaintenance();
        return Response.internalServerError(
          body: jsonEncode({'error': 'RESTORE_FAILED', 'message': e.toString()}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } finally {
        if (tempDriveDownloadDir != null && await tempDriveDownloadDir!.exists()) {
          try {
            await tempDriveDownloadDir!.delete(recursive: true);
          } catch (e) {
            stderr.writeln(
              '[WARN] Geçici Drive indirme dizini silinemedi (${p.basename(tempDriveDownloadDir!.path)}): ${e.runtimeType}',
            );
          }
        }
      }
    });

    // 6.13. PIN Korumalı İş Verisi Sıfırlama (Cihaz Eşleştirme & Drive Bağlantısı Korunur)
    _router.post('/api/v1/admin/reset-business-data', (Request req) async {
      final denied = await _verifyLoopbackOwnerOrAdmin(
        req,
        actionName: 'İş verilerini sıfırlama',
      );
      if (denied != null) return denied;

      final actorId =
          (req.context['authenticated_device_id'] as String?) ?? 'HUB_ADMIN';
      final now = DateTime.now().toUtc();
      final stamp =
          '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}${now.second.toString().padLeft(2, '0')}_${now.millisecond.toString().padLeft(3, '0')}';
      final resetEpoch = 'reset_$stamp';
      final backupFile = File(p.join(_backupTargetDir.path, 'pre_reset_$stamp.db'));

      try {
        final result = await writeQueue.enqueue(() async {
          if (!await _backupTargetDir.exists()) {
            await _backupTargetDir.create(recursive: true);
          }
          if (await backupFile.exists()) {
            await backupFile.delete();
          }
          try {
            await db.customStatement('PRAGMA wal_checkpoint(PASSIVE);');
          } catch (e) {
            stderr.writeln(
              '[WARN] Reset öncesi WAL checkpoint atlandı: ${e.runtimeType}',
            );
          }
          final escaped = backupFile.path.replaceAll("'", "''");
          await db.customStatement("VACUUM INTO '$escaped';");
          if (!await backupFile.exists() || await backupFile.length() == 0) {
            throw StateError('Emniyet yedeği (VACUUM INTO) oluşturulamadı.');
          }

          await db.transaction(() async {
            await db.delete(db.refundItems).go();
            await db.delete(db.refunds).go();
            await db.delete(db.saleItems).go();
            await db.delete(db.sales).go();
            await db.delete(db.stockMovements).go();
            await db.delete(db.productPriceHistories).go();
            await db.delete(db.productBarcodes).go();
            await db.delete(db.products).go();
            await db.customStatement('UPDATE categories SET parent_id = NULL;');
            await db.delete(db.categories).go();
            await db.delete(db.productSyncSessions).go();
            await db.delete(db.processedOperations).go();

            await db.update(db.devices).write(
                  const DevicesCompanion(
                    lastCommittedClientSeq: Value(0),
                    maxSeenClientSeq: Value(0),
                    lastCommittedAt: Value(null),
                    lastProductSyncAt: Value(null),
                  ),
                );

            await db.into(db.hubMetadata).insertOnConflictUpdate(
                  HubMetadataCompanion(
                    key: const Value('restore_epoch'),
                    value: Value(resetEpoch),
                    updatedAt: Value(now),
                  ),
                );

            await db.into(db.deviceAuditLogs).insert(
                  DeviceAuditLogsCompanion(
                    deviceId: Value(actorId),
                    action: const Value('BUSINESS_DATA_RESET'),
                    details: Value(
                      'epoch=$resetEpoch; safety_backup=${p.basename(backupFile.path)}',
                    ),
                  ),
                );
          });

          return {
            'status': 'OK',
            'reset_epoch': resetEpoch,
            'safety_backup_file': p.basename(backupFile.path),
            'timestamp': now.toIso8601String(),
          };
        });

        return Response.ok(
          jsonEncode(result),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } catch (e) {
        stderr.writeln(
          '[ERROR] İş verileri sıfırlanırken hata: ${SpikeServer.redactLogText(e.toString())}',
        );
        return Response.internalServerError(
          body: jsonEncode({
            'error': 'BUSINESS_RESET_FAILED',
            'code': 'ERR_BUSINESS_RESET_FAILED',
            'message': 'İş verileri sıfırlanırken sunucu hatası oluştu; emniyet yedeği kontrol edilebilir.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    // 7. Kuyruk Metrikleri
    _router.get('/api/v1/metrics', (Request req) async {
      return Response.ok(
        jsonEncode({
          'queue_metrics': writeQueue.metrics.toJson(),
          'timestamp': DateTime.now().toIso8601String(),
        }),
        headers: {'content-type': 'application/json'},
      );
    });


    // 8. Kontrollü Kapanma Uç Noktası (Graceful Shutdown - Loopback ve Ayrı Admin Secret Korumalı)
    _router.post('/api/v1/admin/shutdown', (Request req) async {
      // A. Loopback Kontrolü (IPv4 ve IPv6)
      final connectionInfo = req.context['shelf.io.connection_info'] as HttpConnectionInfo?;
      if (connectionInfo != null) {
        final remoteAddr = connectionInfo.remoteAddress;
        final isLoopback = remoteAddr.isLoopback ||
            remoteAddr.address == '127.0.0.1' ||
            remoteAddr.address == '::1' ||
            remoteAddr.address == '0:0:0:0:0:0:0:1' ||
            remoteAddr.address == '::ffff:127.0.0.1';

        if (!isLoopback) {
          return Response.forbidden(
            jsonEncode({
              'error': 'FORBIDDEN',
              'code': 'ERR_LOOPBACK_REQUIRED',
              'message': 'Shutdown uç noktasına yalnızca yerel makineden (loopback) erişilebilir.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
      }

      // B. Güvenli Admin Secret Yapılandırma Kontrolü
      final effectiveAdminSecret = _effectiveAdminSecret;
      if (effectiveAdminSecret == null || effectiveAdminSecret.isEmpty) {
        return Response(
          503,
          body: jsonEncode({
            'error': 'SHUTDOWN_DISABLED',
            'code': 'ERR_SHUTDOWN_NOT_CONFIGURED',
            'message': 'Admin shutdown özelliği yapılandırılmamış ve güvenlik nedeniyle devre dışıdır.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      // C. Admin Secret Yetkilendirmesi (Normal cihaz token'ları yetkisizdir)
      final providedAdminSecret = req.headers['x-admin-secret'] ??
          (req.headers['authorization']?.startsWith('Bearer ') == true
              ? req.headers['authorization']!.substring(7).trim()
              : null);

      if (providedAdminSecret == null || providedAdminSecret.isEmpty) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_ADMIN_SECRET_REQUIRED',
            'message': 'Shutdown işlemi için admin secret gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      // Sabit zamanlı karşılaştırma ile sırrın doğrulanması
      if (!SpikeServer._constantTimeEquals(utf8.encode(providedAdminSecret), utf8.encode(effectiveAdminSecret))) {
        return Response.forbidden(
          jsonEncode({
            'error': 'FORBIDDEN',
            'code': 'ERR_INVALID_ADMIN_SECRET',
            'message': 'Geçersiz admin secret. Normal cihaz tokenları ile shutdown yapılamaz.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      // Yanıtın sokete yazılması için 50 ms sonra shutdown tetikle
      Timer(const Duration(milliseconds: 50), () => lifecycle.shutdown(reason: 'Admin HTTP shutdown'));
      return Response.ok(
        jsonEncode({
          'status': 'SHUTTING_DOWN',
          'timestamp': DateTime.now().toIso8601String(),
        }),
        headers: {'content-type': 'application/json'},
      );
    });
  }
}
