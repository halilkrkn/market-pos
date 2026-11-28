import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:drift/drift.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';

import '../backup/hub_backup_oauth_service.dart';
import '../backup/hub_backup_oauth_store.dart';
import '../backup/hub_backup_orchestrator.dart';
import '../backup/hub_backup_state_store.dart';
import '../backup/hub_recovery_key_store.dart';
import '../backup/hub_restore_service.dart';
import '../backup/hub_snapshot_service.dart';
import '../db/database.dart';
import '../db/write_queue.dart';
import '../security/auth_middleware.dart';
import '../security/body_limit_middleware.dart';
import '../security/certificate_manager.dart';
import '../security/live_drive_secret_manager.dart';
import '../security/pairing_delivery_buffer.dart';
import '../security/pairing_manager.dart';
import '../security/pepper_manager.dart';
import '../security/replay_protection_service.dart';
import '../security/secure_cors_middleware.dart';
import '../security/token_manager.dart';
import '../service/admission_gate.dart';
import '../service/lifecycle_manager.dart';
import '../discovery/discovery_responder.dart';
import '../config/hub_config.dart';
import '../network/hub_lan_address_resolver.dart';
import '../sync/canonical_payload_hasher.dart';
import '../sync/device_sequence_inspector.dart';
import 'package:mms_client_storage/mms_client_storage.dart';

part '../routes/pairing_routes.dart';
part '../routes/catalog_routes.dart';
part '../routes/sales_routes.dart';
part '../routes/backup_routes.dart';

void configureSqliteNative() {
  // Dart Native Assets (sqlite3 3.x): SQLite C ikilisi derleme kancaları (build hooks)
  // aracılığıyla platforma göre otomatik bağlanır. Manuel override gerekmez.
}

class _IdempotencyConflictException implements Exception {
  final String idempotencyKey;
  _IdempotencyConflictException(this.idempotencyKey);
}

class _IdempotencyHashUnverifiableException implements Exception {
  final String idempotencyKey;
  _IdempotencyHashUnverifiableException(this.idempotencyKey);
}

class _SequenceGapException implements Exception {
  final String deviceId;
  final int expectedSeq;
  final int receivedSeq;
  final int highWaterMarkSeq;
  final int maxSeenSeq;

  _SequenceGapException({
    required this.deviceId,
    required this.expectedSeq,
    required this.receivedSeq,
    required this.highWaterMarkSeq,
    required this.maxSeenSeq,
  });
}

class _MutationTxResult {
  final bool isReplay;
  final String bodyJson;

  const _MutationTxResult({
    required this.isReplay,
    required this.bodyJson,
  });
}

class _ValidationException implements Exception {
  final int statusCode;
  final String code;
  final String message;
  _ValidationException(this.statusCode, this.code, this.message);
}

class SpikeServer {
  static const String defaultTenantId = 'default-tenant';
  static const String defaultStoreId = 'default-store';
  static const String defaultHubId = 'MMS-HUB-MASTER';

  SpikeDatabase db;
  final File? dbFile;
  final WriteQueue writeQueue;
  final LifecycleManager lifecycle;
  final String? backupDirectory;
  final String? adminSecret;
  final PepperManager pepperManager;
  final LiveDriveSecretManager liveDriveSecretManager;
  final SecurityContext? securityContext;
  final bool requireTls;
  final PairingManager pairingManager;
  final String? caCertPath;
  final String? serverCertPath;
  final String? advertiseHost;
  final HubLanAddressResolver? lanAddressResolver;
  final String tenantId;
  final String storeId;
  final String hubId;
  final bool requireTenantStoreHeaders;

  /// Faz 3: Zamanlanmış şifreli Hub yedeği politikası (`null`/kapalı → zamanlama yok).
  final BackupSchedulePolicy? backupSchedule;

  /// Zamanlayıcının "yedek zamanı geldi mi?" kontrol aralığı.
  final Duration backupCheckInterval;

  /// Merkezi restore öncesi safety snapshot'ın PBKDF2 tur sayısı. Yalnızca sunucu
  /// yapılandırmasından (testlerde hızlandırma için) gelir; istek gövdesiyle
  /// ZAYIFLATILAMAZ.
  final int hubRestoreSafetyKdfIterations;

  static const String backupScheduleStateFileName = 'backup_schedule_state.json';

  final bool allowAdminEnvFallback;
  final Map<String, String>? _environment;
  final String backupOAuthClientId;
  final String? backupOAuthClientSecret;
  late final HubBackupOAuthService hubBackupOAuthService;
  late final HubRecoveryKeyStore hubRecoveryKeyStore;
  late final HubBackupStateStore hubBackupStateStore;
  late final HubBackupOrchestrator hubBackupOrchestrator;
  late final ReplayProtectionService replayProtectionService;
  late final Router _router;
  HttpServer? _httpServer;
  Timer? _pairingCleanupTimer;
  HubDiscoveryResponder? _discoveryResponder;
  BackupScheduler? _backupScheduler;
  BackupScheduleState? _backupScheduleState;
  bool _resourcesStopped = false;

  /// Son bilinen zamanlanmış yedek durumu (izleme ve testler için).
  BackupScheduleState? get backupScheduleState => _backupScheduleState;

  /// Durum dosyası DB ile aynı (servis tarafından yazılabilir) dizinde tutulur;
  /// yedek hedefi erişilemez olsa bile hata kaydı kaybolmaz.
  File get backupScheduleStateFile => File(p.join(
        (dbFile ?? File(p.join(Directory.current.path, 'market_master.db'))).parent.path,
        backupScheduleStateFileName,
      ));

  Directory get _backupTargetDir =>
      Directory(backupDirectory ?? p.join(Directory.current.path, 'backups'));

  /// BK-LOCK: Hub manuel/zamanlanmış yedekleme ve restore işlemleri aynı kilit
  /// dosyasını paylaşır; eşzamanlı çalışma engellenir.
  File get backupOperationLockFile =>
      File(p.join(_backupTargetDir.path, BackupOperationLock.defaultFileName));

  BackupOperationLock get _backupOperationLock =>
      BackupOperationLock(backupOperationLockFile);

  HubDiscoveryResponder? get discoveryResponder => _discoveryResponder;

  static final Random _secureRandom = Random.secure();

  SpikeServer({
    required this.db,
    required this.writeQueue,
    this.dbFile,
    this.backupDirectory,
    this.adminSecret,
    PepperManager? pepperManager,
    LiveDriveSecretManager? liveDriveSecretManager,
    this.securityContext,
    this.requireTls = false,
    PairingManager? pairingManager,
    this.caCertPath,
    this.serverCertPath,
    this.advertiseHost,
    this.lanAddressResolver,
    LifecycleManager? lifecycle,
    String? tenantId,
    String? storeId,
    String? hubId,
    this.requireTenantStoreHeaders = false,
    this.backupSchedule,
    this.backupCheckInterval = const Duration(minutes: 5),
    this.hubRestoreSafetyKdfIterations = MmsbakV2Crypto.defaultPbkdf2Iterations,
    this.allowAdminEnvFallback = true,
    Map<String, String>? environment,
    String? backupOAuthClientId,
    String? backupOAuthClientSecret,
    HubBackupOAuthService? hubBackupOAuthService,
    HubRecoveryKeyStore? hubRecoveryKeyStore,
    HubBackupStateStore? hubBackupStateStore,
    HubBackupOrchestrator? hubBackupOrchestrator,
    ReplayProtectionService? replayProtectionService,
  })  : _environment = environment,
        backupOAuthClientId = backupOAuthClientId ??
            (environment ?? Platform.environment)['MMS_GDRIVE_CLIENT_ID'] ??
            (environment ?? Platform.environment)['GOOGLE_OAUTH_CLIENT_ID'] ??
            '',
        backupOAuthClientSecret = backupOAuthClientSecret ??
            (environment ?? Platform.environment)['MMS_GDRIVE_CLIENT_SECRET'] ??
            (environment ?? Platform.environment)['GOOGLE_OAUTH_CLIENT_SECRET'],
        pepperManager = _resolvePepperManager(pepperManager),
        liveDriveSecretManager = _resolveLiveDriveSecretManager(
          liveDriveSecretManager,
          pepperManager?.file,
          dbFile,
        ),
        pairingManager = pairingManager ?? PairingManager(),
        lifecycle = lifecycle ?? LifecycleManager(db: db, writeQueue: writeQueue),
        tenantId = (tenantId != null && tenantId.trim().isNotEmpty)
            ? tenantId.trim()
            : defaultTenantId,
        storeId = (storeId != null && storeId.trim().isNotEmpty)
            ? storeId.trim()
            : defaultStoreId,
        hubId = (hubId != null && hubId.trim().isNotEmpty)
            ? hubId.trim()
            : defaultHubId {
    final callerHook = this.lifecycle.onBeforeDrain;
    this.lifecycle.onBeforeDrain = () async {
      await _stopServerResources();
      if (callerHook != null) {
        await callerHook();
      }
    };
    this.hubBackupOAuthService = hubBackupOAuthService ??
        HubBackupOAuthService(
          store: HubBackupOAuthStore(
            File(p.join(_resolveSecurityDirPath(), HubBackupOAuthStore.defaultFileName)),
          ),
          httpClient: http.Client(),
        );
    this.hubRecoveryKeyStore = hubRecoveryKeyStore ??
        HubRecoveryKeyStore(
          File(p.join(_resolveSecurityDirPath(), HubRecoveryKeyStore.defaultFileName)),
        );
    this.hubBackupStateStore = hubBackupStateStore ??
        HubBackupStateStore(
          File(p.join(_backupTargetDir.path, HubBackupStateStore.defaultFileName)),
        );
    this.hubBackupOrchestrator = hubBackupOrchestrator ??
        HubBackupOrchestrator(
          snapshotService: HubSnapshotService(
            readDb: () => db,
            writeQueue: writeQueue,
            liveDbFile: dbFile ?? File(p.join(Directory.current.path, 'market_master.db')),
            backupDir: _backupTargetDir,
            hubId: this.hubId,
            tenantId: this.tenantId,
            storeId: this.storeId,
            appVersion: '1.0.0',
          ),
          stateStore: this.hubBackupStateStore,
          recoveryKeyStore: this.hubRecoveryKeyStore,
          oauthService: this.hubBackupOAuthService,
          uploader: ResumableDriveUploader(
            accessTokenProvider: ({bool forceRefresh = false}) =>
                this.hubBackupOAuthService.getValidAccessToken(
                      clientId: this.backupOAuthClientId,
                      clientSecret: this.backupOAuthClientSecret,
                      forceRefresh: forceRefresh,
                    ),
            httpClient: http.Client(),
            // S5: Merkezi Hub yedekleri eski istemci yedeklerinden ayrı alt klasöre
            // (`MARKET MMS Yedekleri/Hub`) yüklenir ve kaynak işareti taşır.
            folderName: MmsDriveBackupFolders.rootFolderName,
            subfolderName: MmsDriveBackupFolders.hubSubfolderName,
            extraAppProperties: const {
              MmsDriveBackupFolders.backupSourceProperty:
                  MmsDriveBackupFolders.hubBackupSource,
            },
          ),
          operationLock: _backupOperationLock,
          readSchemaVersion: () => db.schemaVersion,
          oauthClientId: this.backupOAuthClientId,
          oauthClientSecret: this.backupOAuthClientSecret,
          retentionPolicy: const HubBackupRetentionPolicy(
            maxDriveCopies: 2,
            localCacheRetentionDays: 2,
          ),
        );
    this.replayProtectionService =
        replayProtectionService ?? ReplayProtectionService();
    _setupRoutes();
  }

  String _resolveSecurityDirPath() {
    final pepperFile = pepperManager.file;
    if (pepperFile.isAbsolute || pepperFile.path != 'pepper.dpapi') {
      return pepperFile.parent.path;
    }
    if (dbFile != null) {
      return dbFile!.parent.path;
    }
    return _backupTargetDir.path;
  }

  Future<void> _stopServerResources() async {
    if (_resourcesStopped) return;
    _resourcesStopped = true;
    await Future.wait<void>([
      hubBackupOrchestrator.shutdown(),
      if (_backupScheduler != null) _backupScheduler!.stop(),
    ]);
    _backupScheduler = null;
    _pairingCleanupTimer?.cancel();
    _pairingCleanupTimer = null;
    await _discoveryResponder?.stop();
    _discoveryResponder = null;
  }

  static PepperManager _resolvePepperManager(PepperManager? provided) {
    if (provided != null) {
      try {
        final _ = provided.pepper;
      } catch (_) {
        provided.initialize();
      }
      return provided;
    }
    final pepperPath = Platform.environment['PEPPER_FILE'] ?? 'pepper.dpapi';
    final pm = PepperManager(File(pepperPath));
    pm.initialize();
    return pm;
  }

  static LiveDriveSecretManager _resolveLiveDriveSecretManager(
    LiveDriveSecretManager? provided,
    File? pepperFileHint,
    File? dbFile,
  ) {
    if (provided != null) {
      try {
        final _ = provided.secret;
      } catch (_) {
        provided.initialize();
      }
      return provided;
    }
    if (dbFile == null) {
      final mgr = LiveDriveSecretManager.inMemory();
      mgr.initialize();
      return mgr;
    }
    final usePepperDir = pepperFileHint != null &&
        (pepperFileHint.isAbsolute || pepperFileHint.path != 'pepper.dpapi');
    final baseDir = usePepperDir
        ? pepperFileHint.parent.path
        : dbFile.parent.path;
    final mgr = LiveDriveSecretManager(
      File(p.join(baseDir, 'live_drive_sync_secret.dpapi')),
    );
    mgr.initialize();
    return mgr;
  }

  /// Zamanlama saldırılarını (timing attack) önleyen sabit zamanlı byte karşılaştırması
  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var result = 0;
    for (var i = 0; i < a.length; i++) {
      result |= a[i] ^ b[i];
    }
    return result == 0;
  }

  /// S5A-2: Satış işlem yükünün (payload) kanonik SHA-256 hash özetini üretir (Legacy v1 uyumluluğu)
  static String computeSaleRequestHash(Map<String, dynamic> body) {
    return CanonicalPayloadHasher.computeLegacyV1SaleHash(body);
  }

  /// BK-02.1: Pilot tek-tenant / tek-store Hub kimliğini `hub_metadata` ile doğrular veya ilk açılışta mühürler.
  Future<void> _verifyOrInitializeHubIdentity() async {
    await writeQueue.enqueue(() async {
      await db.transaction(() async {
        final existingTenant = await (db.select(db.hubMetadata)
              ..where((m) => m.key.equals('tenant_id')))
            .getSingleOrNull();
        final existingStore = await (db.select(db.hubMetadata)
              ..where((m) => m.key.equals('store_id')))
            .getSingleOrNull();

        if (existingTenant != null && existingTenant.value != tenantId) {
          throw StateError(
            'Hub Tenant Kimlik Uyuşmazlığı (Fail-Closed): DB tenant_id=${existingTenant.value}, yapılandırma=$tenantId.',
          );
        }
        if (existingStore != null && existingStore.value != storeId) {
          throw StateError(
            'Hub Store Kimlik Uyuşmazlığı (Fail-Closed): DB store_id=${existingStore.value}, yapılandırma=$storeId.',
          );
        }

        final now = DateTime.now();
        if (existingTenant == null) {
          await db.into(db.hubMetadata).insert(
                HubMetadataCompanion(
                  key: const Value('tenant_id'),
                  value: Value(tenantId),
                  updatedAt: Value(now),
                ),
              );
        }
        if (existingStore == null) {
          await db.into(db.hubMetadata).insert(
                HubMetadataCompanion(
                  key: const Value('store_id'),
                  value: Value(storeId),
                  updatedAt: Value(now),
                ),
              );
        }
        await db.into(db.hubMetadata).insertOnConflictUpdate(
              HubMetadataCompanion(
                key: const Value('hub_id'),
                value: Value(hubId),
                updatedAt: Value(now),
              ),
            );
      });
    });
  }

  Response _idempotencyConflictResponse(String idempotencyKey) {
    return Response(
      409,
      body: jsonEncode({
        'error': 'CONFLICT',
        'code': 'ERR_IDEMPOTENCY_PAYLOAD_MISMATCH',
        'message':
            'Aynı idempotency key ($idempotencyKey) farklı bir işlem yükü ile tekrar gönderilemez.',
        'idempotency_key': idempotencyKey,
      }),
      headers: {'content-type': 'application/json'},
    );
  }

  Response _idempotencyHashUnverifiableResponse(String idempotencyKey) {
    return Response(
      409,
      body: jsonEncode({
        'error': 'CONFLICT',
        'code': 'ERR_IDEMPOTENCY_HASH_UNVERIFIABLE',
        'message':
            'Mevcut makbuz kaydının hash bilgisi eksik veya doğrulanamıyor ($idempotencyKey); güvenli replay reddedildi.',
        'idempotency_key': idempotencyKey,
      }),
      headers: {'content-type': 'application/json'},
    );
  }

  Response _sequenceGapResponse(_SequenceGapException e) {
    return Response(
      409,
      body: jsonEncode({
        'error': 'CONFLICT',
        'code': 'ERR_CLIENT_SEQ_GAP',
        'message':
            'Beklenmeyen client_seq (${e.receivedSeq}). Cihaz (${e.deviceId}) için beklenen ardışık sıra numarası: ${e.expectedSeq}.',
        'device_id': e.deviceId,
        'expected_client_seq': e.expectedSeq,
        'received_client_seq': e.receivedSeq,
        'high_water_mark_seq': e.highWaterMarkSeq,
        'max_seen_client_seq': e.maxSeenSeq,
      }),
      headers: {'content-type': 'application/json'},
    );
  }

  Response _validationErrorResponse(_ValidationException e) {
    final errorType = e.statusCode == 404
        ? 'NOT_FOUND'
        : (e.statusCode == 409 ? 'CONFLICT' : 'BAD_REQUEST');
    return Response(
      e.statusCode,
      body: jsonEncode({
        'error': errorType,
        'code': e.code,
        'message': e.message,
      }),
      headers: {'content-type': 'application/json'},
    );
  }

  /// Hedef satışı önce doğrudan Hub ID ile, bulunamazsa `(device_id, target_client_seq)`
  /// ile çözümler. Bulunamazsa veya referans belirsizse fail-closed hata fırlatır.
  Future<Sale> _resolveTargetSaleInTx({
    required String deviceId,
    required String? rawSaleId,
    required int? targetClientSeq,
  }) async {
    final trimmedSaleId = rawSaleId?.trim();
    if (trimmedSaleId != null && trimmedSaleId.isNotEmpty) {
      final direct = await (db.select(db.sales)
            ..where((s) => s.id.equals(trimmedSaleId)))
          .getSingleOrNull();
      if (direct != null) {
        return direct;
      }
    }

    if (targetClientSeq != null) {
      final matches = await (db.select(db.sales)
            ..where((s) =>
                s.deviceId.equals(deviceId) & s.clientSeq.equals(targetClientSeq)))
          .get();
      if (matches.length == 1) {
        return matches.first;
      }
      if (matches.length > 1) {
        throw _ValidationException(
          409,
          'ERR_AMBIGUOUS_SALE_REFERENCE',
          'Hedef satış referansı belirsiz: device_id=$deviceId client_seq=$targetClientSeq için ${matches.length} satış bulundu.',
        );
      }
      throw _ValidationException(
        404,
        'ERR_SALE_NOT_FOUND',
        'Hedef satış bulunamadı (sale_id=$rawSaleId, device_id=$deviceId, target_client_seq=$targetClientSeq).',
      );
    }

    throw _ValidationException(
      404,
      'ERR_SALE_NOT_FOUND',
      'Hedef satış bulunamadı (sale_id=$rawSaleId).',
    );
  }

  /// İade kalemini orijinal satışın `sale_items` listesiyle eşleştirir.
  SaleItem? _matchSaleItem(
    List<SaleItem> saleItems, {
    String? saleItemId,
    String? productId,
  }) {
    final cleanItemId = saleItemId?.trim();
    if (cleanItemId != null && cleanItemId.isNotEmpty) {
      for (final si in saleItems) {
        if (si.id == cleanItemId) {
          if (productId != null &&
              productId.trim().isNotEmpty &&
              si.productId != productId.trim()) {
            throw _ValidationException(
              400,
              'ERR_INVALID_REFUND_ITEM',
              'sale_item_id ($cleanItemId) ile product_id ($productId) birbiriyle uyuşmuyor.',
            );
          }
          return si;
        }
      }
    }

    final cleanProductId = productId?.trim();
    if (cleanProductId != null && cleanProductId.isNotEmpty) {
      for (final si in saleItems) {
        if (si.productId == cleanProductId) {
          return si;
        }
      }
    }

    return null;
  }

  /// Ürün için fiyat sürümü tarihçe kaydını (çakışma korumalı anahtar dahil) döner.
  Future<ProductPriceHistory?> _findPriceHistoryVersionInTx({
    required String productId,
    required String priceVersionId,
  }) async {
    final scopedId = '$productId::$priceVersionId';
    return (db.select(db.productPriceHistories)
          ..where((h) =>
              h.productId.equals(productId) &
              (h.id.equals(priceVersionId) | h.id.equals(scopedId))))
        .getSingleOrNull();
  }

  /// Fiyat sürümünü `product_price_histories` tablosuna çakışmasız olarak ekler.
  /// Aynı `id` başka ürüne aitse (örn. varsayılan `pv_init`), `$productId::$priceVersionId`
  /// kapsamlı anahtarı kullanılır (şema değişikliği gerektirmez).
  Future<void> _insertPriceHistoryVersionIfAbsentInTx({
    required String productId,
    required String priceVersionId,
    required int price,
    required DateTime validFrom,
    DateTime? validUntil,
    required DateTime createdAt,
  }) async {
    final existingForProduct = await _findPriceHistoryVersionInTx(
      productId: productId,
      priceVersionId: priceVersionId,
    );
    if (existingForProduct != null) {
      if (validUntil != null && existingForProduct.validUntil == null) {
        await (db.update(db.productPriceHistories)
              ..where((h) => h.id.equals(existingForProduct.id)))
            .write(ProductPriceHistoriesCompanion(validUntil: Value(validUntil)));
      }
      return;
    }

    final collision = await (db.select(db.productPriceHistories)
          ..where((h) => h.id.equals(priceVersionId)))
        .getSingleOrNull();
    final storageId =
        collision == null ? priceVersionId : '$productId::$priceVersionId';

    await db.into(db.productPriceHistories).insert(
          ProductPriceHistoriesCompanion(
            id: Value(storageId),
            productId: Value(productId),
            price: Value(price),
            validFrom: Value(validFrom),
            validUntil: Value(validUntil),
            createdAt: Value(createdAt),
          ),
        );
  }

  Response _evaluateExistingReceipt({
    required ProcessedOperation existingOp,
    required String operationType,
    required Map<String, dynamic> incomingBody,
    required String rawBody,
    required String idempotencyKey,
  }) {
    Map<String, dynamic>? cachedJson;
    try {
      final decoded = jsonDecode(existingOp.resultPayload);
      if (decoded is Map<String, dynamic>) {
        cachedJson = decoded;
      }
    } catch (_) {
      cachedJson = null;
    }

    final match = CanonicalPayloadHasher.verifyAgainstStoredReceipt(
      operationType: operationType,
      incomingBody: incomingBody,
      rawBody: rawBody,
      storedClientSeq: existingOp.clientSeq,
      storedOperationType: existingOp.operationType,
      storedRequestHash: existingOp.requestHash,
      storedHashVersion: existingOp.hashVersion,
      cachedResultPayload: cachedJson,
    );

    switch (match) {
      case ReceiptHashMatchResult.matched:
        return Response.ok(
          existingOp.resultPayload,
          headers: {
            'content-type': 'application/json',
            'x-mms-idempotent-replay': 'true',
          },
        );
      case ReceiptHashMatchResult.mismatched:
        return _idempotencyConflictResponse(idempotencyKey);
      case ReceiptHashMatchResult.unverifiable:
        return _idempotencyHashUnverifiableResponse(idempotencyKey);
    }
  }

  Future<_MutationTxResult?> _checkExistingReceiptInTx({
    required String idempotencyKey,
    required String operationType,
    required Map<String, dynamic> incomingBody,
    required String rawBody,
  }) async {
    final checkAgain = await (db.select(db.processedOperations)
          ..where((o) => o.idempotencyKey.equals(idempotencyKey)))
        .getSingleOrNull();
    if (checkAgain == null) return null;

    Map<String, dynamic>? cachedJson;
    try {
      final decoded = jsonDecode(checkAgain.resultPayload);
      if (decoded is Map<String, dynamic>) {
        cachedJson = decoded;
      }
    } catch (_) {
      cachedJson = null;
    }

    final match = CanonicalPayloadHasher.verifyAgainstStoredReceipt(
      operationType: operationType,
      incomingBody: incomingBody,
      rawBody: rawBody,
      storedClientSeq: checkAgain.clientSeq,
      storedOperationType: checkAgain.operationType,
      storedRequestHash: checkAgain.requestHash,
      storedHashVersion: checkAgain.hashVersion,
      cachedResultPayload: cachedJson,
    );

    switch (match) {
      case ReceiptHashMatchResult.matched:
        return _MutationTxResult(
          isReplay: true,
          bodyJson: checkAgain.resultPayload,
        );
      case ReceiptHashMatchResult.mismatched:
        throw _IdempotencyConflictException(idempotencyKey);
      case ReceiptHashMatchResult.unverifiable:
        throw _IdempotencyHashUnverifiableException(idempotencyKey);
    }
  }

  Future<void> _assertExpectedClientSeqInTx(String deviceId, int clientSeq) async {
    final ops = await (db.select(db.processedOperations)
          ..where((o) => o.deviceId.equals(deviceId) & o.clientSeq.isNotNull()))
        .get();
    final summary = DeviceSequenceInspector.computeFromSeqs(
      ops.map((o) => o.clientSeq!),
    );
    final expectedSeq = summary.expectedNextClientSeq;
    if (clientSeq != expectedSeq) {
      throw _SequenceGapException(
        deviceId: deviceId,
        expectedSeq: expectedSeq,
        receivedSeq: clientSeq,
        highWaterMarkSeq: summary.contiguousHwm,
        maxSeenSeq: summary.maxSeenClientSeq,
      );
    }
  }

  Future<String> _commitReceiptAndAdvanceHwmInTx({
    required String operationId,
    required String deviceId,
    required String idempotencyKey,
    required int clientSeq,
    required String operationType,
    required String canonicalHash,
    required Map<String, dynamic> responsePayload,
    required DateTime committedAt,
  }) async {
    final encodedPayload = jsonEncode(responsePayload);

    await db.into(db.processedOperations).insert(
          ProcessedOperationsCompanion(
            operationId: Value(operationId),
            deviceId: Value(deviceId),
            idempotencyKey: Value(idempotencyKey),
            clientSeq: Value(clientSeq),
            operationType: Value(operationType),
            requestHash: Value(canonicalHash),
            hashVersion: const Value(CanonicalPayloadHasher.hashVersionV2Canonical),
            resultPayload: Value(encodedPayload),
            processedAt: Value(committedAt),
          ),
        );

    await DeviceSequenceInspector.recomputeAndPersistDeviceHwm(
      db,
      deviceId,
      committedAt: committedAt,
    );

    return encodedPayload;
  }

  String? get _effectiveAdminSecret =>
      adminSecret ??
      (allowAdminEnvFallback ? (_environment ?? Platform.environment)['ADMIN_SECRET'] : null);

  Response? _denyIfNotLoopback(
    Request req, {
    required String actionName,
    String errorCode = 'ERR_LOOPBACK_REQUIRED',
    Map<String, String>? extraHeaders,
  }) {
    final headers = <String, String>{
      'content-type': 'application/json',
      if (extraHeaders != null) ...extraHeaders,
    };
    final connectionInfo = req.context['shelf.io.connection_info'] as HttpConnectionInfo?;
    if (connectionInfo == null) {
      return Response.forbidden(
        jsonEncode({
          'error': 'FORBIDDEN',
          'code': errorCode,
          'message': '$actionName için bağlantı bilgisi doğrulanamadı. Yalnızca yerel makineden (loopback) erişilebilir.',
        }),
        headers: headers,
      );
    }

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
          'code': errorCode,
          'message': '$actionName için yalnızca yerel makineden (loopback) erişilebilir.',
        }),
        headers: headers,
      );
    }
    return null;
  }

  /// Loopback kısıtını koruyarak OWNER cihaz token'ı VEYA loopback + admin secret kabul eder.
  Future<Response?> _verifyLoopbackOwnerOrAdmin(
    Request req, {
    String actionName = 'Bu işlem',
  }) async {
    final loopbackDenied = _denyIfNotLoopback(req, actionName: actionName);
    if (loopbackDenied != null) return loopbackDenied;

    final hasExplicitAdminHeader =
        (req.headers['x-admin-secret']?.trim().isNotEmpty ?? false) ||
        (req.headers['x-mms-admin-secret']?.trim().isNotEmpty ?? false);
    final authHeader = req.headers['authorization'];
    if (!hasExplicitAdminHeader &&
        authHeader != null &&
        authHeader.startsWith('Bearer ')) {
      final token = authHeader.substring(7).trim();
      if (token.isNotEmpty) {
        final activePepper = pepperManager.pepper;
        final allDevices = await db.select(db.devices).get();
        Device? matched;
        for (final d in allDevices) {
          if (TokenManager.verifyToken(
            rawToken: token,
            salt: d.salt,
            expectedHash: d.tokenHash,
            pepper: activePepper,
          )) {
            matched = d;
            break;
          }
        }
        if (matched != null) {
          if (!matched.isActive) {
            return Response(
              403,
              body: jsonEncode({
                'error': 'DEVICE_REVOKED',
                'message':
                    'Bu cihazın Master Hub erişim yetkisi işletme sahibi tarafından iptal edilmiştir.',
                'device_id': matched.deviceId,
              }),
              headers: {'content-type': 'application/json'},
            );
          }
          if (!matched.isConfirmed) {
            return Response(
              403,
              body: jsonEncode({
                'error': 'DEVICE_NOT_CONFIRMED',
                'code': 'ERR_DEVICE_NOT_CONFIRMED',
                'message':
                    'Cihazın eşleştirme ACK teyidi henüz tamamlanmamıştır.',
                'device_id': matched.deviceId,
              }),
              headers: {'content-type': 'application/json'},
            );
          }
          if (matched.expiresAt != null &&
              DateTime.now().isAfter(matched.expiresAt!)) {
            return Response(
              401,
              body: jsonEncode({
                'error': 'TOKEN_EXPIRED',
                'message': 'Cihaz token süresi dolmuştur.',
                'device_id': matched.deviceId,
              }),
              headers: {'content-type': 'application/json'},
            );
          }
          if (matched.role.trim().toUpperCase() == 'OWNER') {
            return null;
          }
          return Response(
            403,
            body: jsonEncode({
              'error': 'FORBIDDEN',
              'code': 'ERR_OWNER_ROLE_REQUIRED',
              'message': '$actionName için OWNER rolü gereklidir.',
              'device_id': matched.deviceId,
              'role': matched.role,
            }),
            headers: {'content-type': 'application/json'},
          );
        }
      }
    }

    return _verifyLoopbackAndAdmin(req, actionName: actionName);
  }

  /// Hub yönetimi için Loopback ve Admin Secret yetkilendirmesi denetler (Fail-Closed)
  Response? _verifyLoopbackAndAdmin(Request req, {String actionName = 'Bu işlem'}) {
    final loopbackDenied = _denyIfNotLoopback(req, actionName: actionName);
    if (loopbackDenied != null) return loopbackDenied;

    final effectiveAdminSecret = _effectiveAdminSecret;
    if (effectiveAdminSecret == null || effectiveAdminSecret.isEmpty) {
      return Response(
        503,
        body: jsonEncode({
          'error': 'ADMIN_DISABLED',
          'code': 'ERR_ADMIN_NOT_CONFIGURED',
          'message': 'Admin secret yapılandırılmamış ve güvenlik nedeniyle devre dışıdır.',
        }),
        headers: {'content-type': 'application/json'},
      );
    }

    final providedAdminSecret = req.headers['x-admin-secret'] ??
        req.headers['x-mms-admin-secret'] ??
        (req.headers['authorization']?.startsWith('Bearer ') == true
            ? req.headers['authorization']!.substring(7).trim()
            : null);

    if (providedAdminSecret == null || providedAdminSecret.isEmpty) {
      return Response(
        401,
        body: jsonEncode({
          'error': 'UNAUTHORIZED',
          'code': 'ERR_ADMIN_SECRET_REQUIRED',
          'message': '$actionName için admin secret gereklidir.',
        }),
        headers: {'content-type': 'application/json'},
      );
    }

    if (!_constantTimeEquals(utf8.encode(providedAdminSecret), utf8.encode(effectiveAdminSecret))) {
      return Response(
        403,
        body: jsonEncode({
          'error': 'FORBIDDEN',
          'code': 'ERR_INVALID_ADMIN_SECRET',
          'message': 'Geçersiz admin secret.',
        }),
        headers: {'content-type': 'application/json'},
      );
    }

    return null;
  }

  Response? _verifyOwnerOrLoopbackAdmin(Request req, {String actionName = 'Bu işlem'}) {
    final deviceId = req.context['authenticated_device_id'] as String?;
    final role = (req.context['authenticated_device_role'] as String?)?.toUpperCase();
    if (deviceId != null) {
      if (role == 'OWNER') {
        return null;
      }
      return Response(
        403,
        body: jsonEncode({
          'error': 'FORBIDDEN',
          'code': 'ERR_OWNER_ROLE_REQUIRED',
          'message': '$actionName için OWNER rolü gereklidir.',
          'device_id': deviceId,
          'role': role ?? 'CASHIER',
        }),
        headers: {'content-type': 'application/json'},
      );
    }
    return _verifyLoopbackAndAdmin(req, actionName: actionName);
  }

  static final RegExp _safeBackupIdPattern = RegExp(r'^[A-Za-z0-9_\-]{1,128}$');

  /// Merkezi restore `package_path` doğrulaması (bkz. `/api/v1/backup/restore`).
  Response? _validateRestorePackagePath(String packagePath, {required bool isRemoteDevice}) {
    Response deny(int status, String code, String message) => Response(
          status,
          body: jsonEncode({'error': 'INVALID_REQUEST', 'code': code, 'message': message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
    if (isRemoteDevice) {
      return deny(
        403,
        'ERR_PACKAGE_PATH_LOOPBACK_ONLY',
        'Dosya yolundan geri yükleme yalnızca Hub bilgisayarından yapılabilir; uzak cihazlar backup_id kullanmalıdır.',
      );
    }
    final normalized = packagePath.replaceAll('/', r'\');
    final isUncOrDevice = normalized.startsWith(r'\\');
    if (isUncOrDevice || !p.isAbsolute(packagePath) || packagePath.contains('\x00')) {
      return deny(
        400,
        'ERR_INVALID_PACKAGE_PATH',
        'Yedek paketi yerel ve mutlak bir dosya yolu olmalıdır (ağ/UNC yolu kabul edilmez).',
      );
    }
    return null;
  }

  Future<Map<String, dynamic>> _decodeJsonBodyOrEmpty(Request req) async {
    try {
      final raw = await req.readAsString();
      if (raw.trim().isEmpty) return const {};
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      stderr.writeln(
        '[WARN] JSON istek gövdesi beklenen nesne biçiminde değil (${req.requestedUri.path}): ${decoded.runtimeType}',
      );
    } catch (e) {
      stderr.writeln(
        '[WARN] JSON istek gövdesi ayrıştırılamadı (${req.requestedUri.path}): ${e.runtimeType}',
      );
    }
    return const {};
  }

  Future<String> _readRestoreEpoch() async {
    try {
      final row = await (db.select(db.hubMetadata)
            ..where((m) => m.key.equals('restore_epoch')))
          .getSingleOrNull();
      final val = row?.value.trim();
      if (val != null && val.isNotEmpty) return val;
    } catch (e) {
      stderr.writeln('[WARN] restore_epoch metadata okunamadı: ${e.runtimeType}');
    }
    return 'epoch_0';
  }

  Future<Response?> _verifyReplayProtection(
    Request req, {
    required String actionName,
  }) async {
    final check = replayProtectionService.verifyAndConsume(
      timestampHeader: req.headers['x-mms-timestamp'],
      nonceHeader: req.headers['x-mms-nonce'],
      scopeKey: req.requestedUri.path,
    );
    if (check.accepted) return null;

    final actorId =
        (req.context['authenticated_device_id'] as String?) ?? 'HUB_ADMIN';
    if (!writeQueue.isDraining) {
      await writeQueue.enqueue(() async {
        await db.into(db.deviceAuditLogs).insert(
              DeviceAuditLogsCompanion(
                deviceId: Value(actorId),
                action: const Value('REPLAY_REJECTED'),
                details: Value('$actionName: ${check.reason}'),
              ),
            );
      }).catchError((_) {});
    }

    return Response(
      403,
      body: jsonEncode({
        'error': 'FORBIDDEN',
        'code': 'ERR_REPLAY_DETECTED',
        'message': '$actionName için replay koruması reddi: ${check.reason}',
      }),
      headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
    );
  }

  /// Kurtarma anahtarı tanımlı değilken parolasız eski S5A-4 yedek/restore çağrısı.
  static const String errRecoveryKeyNotConfigured = 'ERR_RECOVERY_KEY_NOT_CONFIGURED';

  /// Eski S5A-4 yedeklerinde zayıf (12 karakterden kısa) açık parola.
  static const String errWeakRecoveryPassword = 'ERR_WEAK_RECOVERY_PASSWORD';

  /// S5A-4: Merkezi DB'nin şifreli yedeği (manuel admin ucu ve eski aralıklı zamanlayıcı ortak yolu).
  /// VACUUM INTO tek yazıcı kuyruğundan geçer.
  ///
  /// ADR-023 B1.7 / OV-05 / S2: Her zaman Hub üzerinde kayıtlı Portable Recovery Password
  /// (`backup_recovery_key.dpapi`) kullanır; makineye bağlı `pepper.dpapi` veya istek içi
  /// parola kabul edilmez. Tanımlı değilse fail-closed [errRecoveryKeyNotConfigured] fırlatır.
  Future<BackupResult> createEncryptedHubBackup({
    bool isMonthlyArchive = false,
  }) {
    final targetLiveDb = dbFile ?? File(p.join(Directory.current.path, 'market_master.db'));
    return _backupOperationLock.synchronized(
      BackupOperationKind.backup,
      () async {
        final password = await _resolvePortableBackupPassword(
          null,
          enforceMinimumLength: true,
        );
        return DatabaseBackupEngine.createBackup(
          liveDbFile: targetLiveDb,
          executeVacuumInto: (snapPath) async {
            await writeQueue.enqueue(() async {
              final escaped = snapPath.replaceAll("'", "''");
              await db.customStatement("VACUUM INTO '$escaped';");
            });
          },
          deviceId: 'SERVER_HUB',
          tenantId: tenantId,
          storeId: storeId,
          databaseType: DatabaseType.centralMaster,
          schemaVersion: db.schemaVersion,
          appVersion: '1.0.0',
          backupPassword: password,
          storageProvider: LocalStorageProvider(_backupTargetDir),
          isMonthlyArchive: isMonthlyArchive,
        );
      },
    );
  }

  /// Açık parola → (yoksa) Portable Recovery Password kasası. Pepper fallback'i yoktur.
  ///
  /// [enforceMinimumLength] yalnızca YENİ yedek üretiminde uygulanır; eski
  /// (12 karakterden kısa parolayla alınmış) yedeklerin geri yüklenebilirliği korunur.
  Future<String> _resolvePortableBackupPassword(
    String? explicitPassword, {
    required bool enforceMinimumLength,
  }) async {
    if (explicitPassword != null) {
      if (enforceMinimumLength) {
        try {
          MmsbakV2Crypto.validateRecoveryPassword(explicitPassword);
        } on BackupCryptoException catch (e) {
          throw BackupException(errWeakRecoveryPassword, e.message);
        }
      }
      return explicitPassword;
    }
    final String? stored;
    try {
      stored = await hubRecoveryKeyStore.loadRecoveryPassword();
    } on HubRecoveryKeyException catch (e) {
      throw BackupException(e.code, e.message);
    }
    if (stored == null) {
      throw const BackupException(
        errRecoveryKeyNotConfigured,
        'Hub Portable Recovery Password tanımlı değil. Önce POST /api/v1/backup/recovery-key '
        'ile en az 12 karakterlik kurtarma parolası belirleyin.',
      );
    }
    if (enforceMinimumLength) {
      try {
        MmsbakV2Crypto.validateRecoveryPassword(stored);
      } on BackupCryptoException catch (e) {
        throw BackupException(errWeakRecoveryPassword, e.message);
      }
    }
    return stored;
  }

  /// Eski S5A-4 uçlarında [BackupException] kodunu HTTP durumuna eşler.
  static int _legacyBackupErrorStatus(String code, {required int fallback}) {
    if (code == BackupOperationLock.busyErrorCode) return 409;
    if (code == errRecoveryKeyNotConfigured ||
        code == 'ERR_RECOVERY_KEY_CORRUPTED' ||
        code == 'ERR_CORRUPT_RECOVERY_KEY' ||
        code == 'ERR_DPAPI_RECOVERY_KEY' ||
        code == errWeakRecoveryPassword) {
      return 412;
    }
    return fallback;
  }

  /// `/health` için hassas veri (yol, hata ayrıntısı) içermeyen yedek özeti.
  Map<String, dynamic> _publicBackupHealth({
    bool? recoveryKeyConfigured,
  }) {
    final policy = backupSchedule ?? BackupSchedulePolicy.disabled;
    final state = _backupScheduleState ?? BackupScheduleState.empty;
    return {
      'schedule_enabled': policy.enabled,
      'last_success_at': state.lastSuccessAt?.toUtc().toIso8601String(),
      'overdue': policy.isOverdue(state: state, now: DateTime.now().toUtc()),
      'consecutive_failures': state.consecutiveFailures,
      'last_error_code': state.lastErrorCode,
      if (recoveryKeyConfigured != null)
        'recovery_key_configured': recoveryKeyConfigured,
      if (hubBackupOrchestrator.lastSchedulerError != null)
        'central_scheduler_last_error_code':
            hubBackupOrchestrator.lastSchedulerError!.code,
    };
  }

  Future<void> _startBackupScheduler() async {
    final policy = backupSchedule;
    final store = BackupScheduleStateStore(backupScheduleStateFile);
    _backupScheduleState = await store.load();
    if (policy == null || !policy.enabled) return;

    final runner = ScheduledBackupRunner(
      readPolicy: () => policy,
      stateStore: store,
      createBackup: () => createEncryptedHubBackup(),
      pruneExpired: () async {
        try {
          return await _backupOperationLock.synchronized(
            BackupOperationKind.backup,
            () => RetentionPolicyManager(policy: policy.retention).executePruning(
              LocalStorageProvider(_backupTargetDir),
              databaseType: DatabaseType.centralMaster,
            ),
          );
        } on BackupException catch (e) {
          if (e.code == BackupOperationLock.busyErrorCode) {
            return const <String>[];
          }
          rethrow;
        }
      },
    );
    _backupScheduler = BackupScheduler(
      runner: runner,
      checkInterval: backupCheckInterval,
      onRun: (record) async {
        _backupScheduleState = await store.load();
        final outcome = record.success
            ? 'BAŞARILI (${record.backupId}, ${record.sizeBytes} bayt, temizlenen: ${record.prunedCount})'
            : 'BAŞARISIZ [${record.errorCode}] ${redactLogText(record.errorMessage ?? '')}';
        print('[BACKUP] Zamanlanmış Hub yedeği: $outcome');
      },
    )..start();
  }

  /// Çakışma ve üzerine yazmayı önleyen, mikrosaniye ve kriptografik nonce içeren benzersiz dosya adı üretici
  String _generateUniqueBackupPath(Directory targetDir) {
    while (true) {
      final now = DateTime.now().toUtc();
      final ts = now.toIso8601String().replaceAll(RegExp(r'[^0-9]'), '');
      final nonceBytes = List<int>.generate(4, (_) => _secureRandom.nextInt(256));
      final nonceHex = nonceBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final safeFileName = 'mms_backup_${ts}_$nonceHex.db';
      final safeBackupPath = p.normalize(p.join(targetDir.path, safeFileName));
      if (!File(safeBackupPath).existsSync()) {
        return safeBackupPath;
      }
    }
  }

  void _setupRoutes() {
    _router = Router();

    // 1. Health check (Sistem ve SQLite sürümü maskelenmiştir)
    _router.get('/health', (Request req) async {
      final restoreEpoch = await _readRestoreEpoch();
      var recoveryKeyConfigured = false;
      try {
        recoveryKeyConfigured = await hubRecoveryKeyStore.hasRecoveryPassword();
      } catch (_) {
        recoveryKeyConfigured = false;
      }
      return Response.ok(
        jsonEncode({
          'status': 'UP',
          'timestamp': DateTime.now().toIso8601String(),
          'sqlite_version': 'masked', // Sistem sürümü sızıntısını önlemek için maskelendi
          'restore_epoch': restoreEpoch,
          'queue_metrics': writeQueue.metrics.toJson(),
          'backup': _publicBackupHealth(
            recoveryKeyConfigured: recoveryKeyConfigured,
          ),
        }),
        headers: {'content-type': 'application/json'},
      );
    });


    // 2. Eski Cihaz Kaydı (S-4 ile tasfiye edildi - 404 Not Found)
    _router.post('/api/v1/devices/register', (Request req) async {
      return Response.notFound(
        jsonEncode({
          'error': 'NOT_FOUND',
          'code': 'ERR_ENDPOINT_RETIRED',
          'message': 'Eski cihaz kayıt endpoint’i kaldırılmıştır. Lütfen güvenli eşleştirme (/api/v1/pairing/*) protokolünü kullanın.',
        }),
        headers: {'content-type': 'application/json'},
      );
    });


    _registerPairingRoutes();
    _registerCatalogRoutes();
    _registerSalesRoutes();
    _registerBackupAndAdminRoutes();

  }

  Handler get handler {
    final pipeline = Pipeline()
        .addMiddleware(createAdmissionMiddleware(lifecycle.admissionGate))
        .addMiddleware(createSecureCorsMiddleware())
        .addMiddleware(createBodyLimitMiddleware(maxBytes: 2 * 1024 * 1024))
        .addMiddleware(createAuthMiddleware(
          dbProvider: () => db,
          isDraining: () => writeQueue.isDraining || !lifecycle.admissionGate.isOpen,
          pepperManager: pepperManager,
          writeQueue: writeQueue,
          requireTls: requireTls,
          expectedTenantId: tenantId,
          expectedStoreId: storeId,
          requireTenantStoreHeaders: requireTenantStoreHeaders,
          publicPaths: [
            '/health',
            '/api/v1/local/auto-bootstrap',
            '/api/v1/backup/snapshot', // SEC-SNAP: cihaz token'ı yerine loopback + admin secret
            '/api/v1/admin/shutdown',
            '/api/v1/admin/backup',
            '/api/v1/admin/backups',
            '/api/v1/admin/restore',
            '/api/v1/admin/backup/prune',
            '/api/v1/admin/backup/status',
            '/api/v1/admin/live-drive-secret/rotate',
            '/api/v1/admin/owner/bootstrap',
            '/api/v1/devices/revoke',
            '/api/v1/pairing/session',
            '/api/v1/pairing/requests',
            '/api/v1/pairing/approve',
            '/api/v1/pairing/reject',
            '/api/v1/pairing/ca-cert',
            '/api/v1/pairing/request',
            '/api/v1/pairing/poll-challenge',
            '/api/v1/pairing/poll',
            '/api/v1/pairing/ack-challenge',
            '/api/v1/pairing/ack',
          ],
          bearerOrAdminPaths: const [
            '/api/v1/devices/role',
            '/api/v1/backup/oauth/connect',
            '/api/v1/backup/oauth/disconnect',
            '/api/v1/backup/oauth/status',
            '/api/v1/backup/status',
            '/api/v1/backup/list',
            '/api/v1/backup/drive/list',
            '/api/v1/backup/recovery-key',
            '/api/v1/backup/schedule',
            '/api/v1/backup/run',
            '/api/v1/backup/restore',
            '/api/v1/admin/reset-business-data',
          ],
        ))
        .addHandler(_router.call);
    return pipeline;
  }

  Future<void> start({
    InternetAddress? address,
    int port = 8080,
    Duration cleanupInterval = const Duration(seconds: 15),
    bool enableDiscovery = true,
    int discoveryPort = HubDiscoveryResponder.defaultDiscoveryPort,
  }) async {
    // P-BLOCK-2 / DEC-REV-3: TLS aktifken Loopback (`IP:127.0.0.1`) SAN zorunluluğu (Startup Fail-Fast Exit 78)
    // vs LAN SAN / advertise_host uyuşmazlığı (Hub açık kalır, tanı uyarısı loglanır).
    Set<String>? certSanIps;
    if (requireTls && serverCertPath != null) {
      final certFile = File(serverCertPath!);
      if (!certFile.existsSync()) {
        throw HubStartupArgException(
          78,
          'ERR_SERVER_CERT_NOT_FOUND: TLS sertifikası bulunamadı (${p.basename(serverCertPath!)}).',
        );
      }
      final Set<String> sanIps;
      try {
        sanIps = CertificateManager.extractServerCertSanIpv4s(certFile.readAsBytesSync());
      } on X509ValidationException catch (e) {
        throw HubStartupArgException(78, 'ERR_SERVER_CERT_INVALID (${e.code}): ${e.message}');
      }
      if (!sanIps.contains('127.0.0.1')) {
        throw const HubStartupArgException(
          78,
          'ERR_SERVER_CERT_MISSING_LOOPBACK_SAN: Windows yerel istemci ve yönetim paneli için server.crt SAN listesi IP:127.0.0.1 içermelidir.',
        );
      }
      if (advertiseHost != null && !sanIps.contains(advertiseHost)) {
        stderr.writeln(
          '[WARN] ERR_ADVERTISE_HOST_SAN_MISMATCH: advertise_host ($advertiseHost) server.crt SAN listesinde yok. '
          'Hub yerel POS için açık kalacak ancak /api/v1/pairing/session 503 dönecektir.',
        );
      }
      certSanIps = sanIps;
    }

    _resourcesStopped = false;
    // BK-02.1: Pilot tek-tenant / tek-store kimlik doğrulaması ve başlangıç mührü
    await _verifyOrInitializeHubIdentity();

    // S-4: Startup reconcile - sunucu açılışında onaylanmamış yarım kalan cihazları temizle
    await PairingDeliveryBuffer.startupReconcile(db: db, writeQueue: writeQueue);

    final host = address ?? InternetAddress.anyIPv4;
    _httpServer = await shelf_io.serve(
      handler,
      host,
      port,
      securityContext: securityContext,
    );
    lifecycle.attachServer(_httpServer!);

    // Faz 1.1: UDP Discovery dinleyicisini başlat
    if (enableDiscovery) {
      try {
        final effectiveResolver = lanAddressResolver ??
            (Platform.isWindows
                ? HubLanAddressResolver(inspector: WindowsNetworkAdapterInspector())
                : null);
        _discoveryResponder = HubDiscoveryResponder(
          httpPort: port,
          discoveryPort: discoveryPort,
          hubId: hubId,
          bindAddress: address,
          tlsEnabled: requireTls || securityContext != null,
          advertiseHost: advertiseHost,
          serverCertSanIpv4s: certSanIps,
          lanIpsProvider: effectiveResolver != null
              ? () => effectiveResolver.resolveDiscoveryLanIps(
                    advertiseHost: advertiseHost,
                    serverCertSanIpv4s: certSanIps,
                  )
              : null,
        );
        await _discoveryResponder!.start();
      } catch (e) {
        print('[WARN] UDP Discovery başlatılamadı: ${redactLogText(e.toString())}');
      }
    }

    // S1: Önce merkezi Drive yedekleme açılış kurtarması ve dakikalık zamanlayıcı başlatılır;
    // ardından eski 24 saatlik yerel zamanlayıcı başlar (açılış kilidi yarışı önlenir).
    await hubBackupOrchestrator.runGuardedTick(startup: true);
    hubBackupOrchestrator.start();
    // Faz 3: Zamanlanmış şifreli Hub yedeği (yedek hatası servisi durdurmaz)
    await _startBackupScheduler();

    // FINDING-2: Periyodik teslimat zaman aşımı temizleyicisi (15-30 sn)
    _pairingCleanupTimer?.cancel();
    _pairingCleanupTimer = Timer.periodic(cleanupInterval, (_) async {
      try {
        if (!writeQueue.isDraining) {
          await pairingManager.deliveryBuffer.cleanUpExpired(
            db: db,
            writeQueue: writeQueue,
          );
        }
      } catch (e) {
        print(
          '[WARN] Pairing delivery cleanup error: ${redactLogText(e.toString())}',
        );
      }
    });
  }

  static String _redactFilesystemPath(String rawPath) {
    final normalized = rawPath.trim();
    if (normalized.isEmpty) return '[REDACTED_PATH]';
    final sepIndex = normalized.lastIndexOf(RegExp(r'[/\\]'));
    if (sepIndex < 0 || sepIndex == normalized.length - 1) {
      return '[REDACTED_PATH]';
    }
    final basename = normalized.substring(sepIndex + 1);
    return basename.isEmpty ? '[REDACTED_PATH]' : '[REDACTED_PATH]/$basename';
  }

  /// Loglarda tam yerel dosya yolu, OAuth token, URL gizlileri ve admin sırlarını maskeler.
  static String redactLogText(String raw) {
    var text = raw;
    text = text.replaceAll(
      RegExp(
        r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----',
      ),
      '[REDACTED_PRIVATE_KEY]',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'("(?:auth_code|code|pairing_secret|device_token|access_token|accessToken|refresh_token|refreshToken|token|password|backupPassword|backup_password|recovery_password|recoveryPassword|privateKey|private_key|client_secret|clientSecret|admin_secret|adminSecret|live_sync_secret|dpapi_secret|signing_key|code_verifier|x-mms-admin-secret|x-admin-secret|api_key|upload_id|session|signature|sig|secret|pepper)"\s*:\s*)"[^"]*"',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}"[REDACTED]"',
    );
    text = text.replaceAll(
      RegExp(r'Bearer\s+[A-Za-z0-9_\-\.]+', caseSensitive: false),
      'Bearer [REDACTED]',
    );
    text = text.replaceAll(
      RegExp(r'mms_dt_[A-Za-z0-9_\-]+'),
      'mms_dt_[REDACTED]',
    );
    text = text.replaceAll(
      RegExp(r'\bya29\.[A-Za-z0-9_\-\.]+'),
      'ya29.[REDACTED]',
    );
    text = text.replaceAll(
      RegExp(r'\b1//[A-Za-z0-9_\-\.]+'),
      '1//[REDACTED]',
    );
    text = text.replaceAll(
      RegExp(r'\bGOCSPX-[A-Za-z0-9_\-]+'),
      'GOCSPX-[REDACTED]',
    );
    text = text.replaceAllMapped(
      RegExp(
        r"""([?&])(code|auth_code|access_token|refresh_token|device_token|token|client_secret|admin_secret|live_sync_secret|dpapi_secret|signing_key|recovery_password|pairing_secret|private_key|code_verifier|api_key|key|upload_id|session|signature|sig|pepper|password|secret)=([^&#\s"'`\)\]]*)""",
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}${m.group(2)}=[REDACTED]',
    );
    text = text.replaceAllMapped(
      RegExp(
        r"""\b(access_token|refresh_token|device_token|token|client_secret|admin_secret|live_sync_secret|dpapi_secret|signing_key|recovery_password|pairing_secret|private_key|code_verifier|x-mms-admin-secret|x-admin-secret|api_key|auth_code|upload_id|pepper|secret|password)\s*([:=])\s*(?!\[REDACTED\])([^\s,&;"'`\)\]]+)""",
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}${m.group(2)} [REDACTED]',
    );
    text = text.replaceAllMapped(
      RegExp(
        r"""file:///(?:[A-Za-z]:[\\/][^\s"'`\)\]\r\n]+|(?:data|Users|home|var|private|tmp|opt|etc|root|storage|mnt|sdcard|Library|Volumes|proc)/[^\s"'`\)\]\r\n]+)""",
      ),
      (m) => 'file:///${_redactFilesystemPath(m.group(0)!.substring(8))}',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'"((?:(?<![A-Za-z0-9_])[A-Za-z]:[\\/]|\\\\|/(?:data|Users|home|var|private|tmp|opt|etc|root|storage|mnt|sdcard|Library|Volumes|proc)/)[^"\r\n]+)"',
      ),
      (m) => '"${_redactFilesystemPath(m.group(1)!)}"',
    );
    text = text.replaceAllMapped(
      RegExp(
        r"'((?:(?<![A-Za-z0-9_])[A-Za-z]:[\\/]|\\\\|/(?:data|Users|home|var|private|tmp|opt|etc|root|storage|mnt|sdcard|Library|Volumes|proc)/)[^'\r\n]+)'",
      ),
      (m) => "'${_redactFilesystemPath(m.group(1)!)}'",
    );
    text = text.replaceAllMapped(
      RegExp(r"""(?<![A-Za-z0-9_])(?:[A-Za-z]:[\\/]|\\\\)[^\s"'`\)\]\r\n,;]+"""),
      (m) => _redactFilesystemPath(m.group(0)!),
    );
    text = text.replaceAllMapped(
      RegExp(
        r"""(?<![A-Za-z0-9:/\.\[])/(?:data|Users|home|var|private|tmp|opt|etc|root|storage|mnt|sdcard|Library|Volumes|proc)/[^\s"'`\)\]\r\n,;]+""",
      ),
      (m) => _redactFilesystemPath(m.group(0)!),
    );
    return text;
  }

  Future<void> stop() async {
    await lifecycle.shutdown(reason: 'SpikeServer.stop', exitProcess: false);
  }
}

class HubStartupArgException implements Exception {
  final int exitCode;
  final String message;

  const HubStartupArgException(this.exitCode, this.message);

  @override
  String toString() => 'HubStartupArgException($exitCode): $message';
}

class ResolvedHubStartupConfig {
  final String? environmentName;
  final int port;
  final int discoveryPort;
  final bool enableDiscovery;
  final String dbPath;
  final String? backupDir;
  final String? adminSecret;
  final String? pepperPath;
  final String? certPath;
  final String? keyPath;
  final String? caCertPath;
  final String? advertiseHost;
  final bool enableTls;
  final String tenantId;
  final String storeId;
  final String hubId;
  final bool requireTenantStoreHeaders;
  final BackupSchedulePolicy backupSchedule;
  final bool loadedFromConfigFile;

  const ResolvedHubStartupConfig({
    this.environmentName,
    required this.port,
    required this.discoveryPort,
    required this.enableDiscovery,
    required this.dbPath,
    this.backupDir,
    this.adminSecret,
    this.pepperPath,
    this.certPath,
    this.keyPath,
    this.caCertPath,
    this.advertiseHost,
    required this.enableTls,
    required this.tenantId,
    required this.storeId,
    required this.hubId,
    required this.requireTenantStoreHeaders,
    required this.backupSchedule,
    required this.loadedFromConfigFile,
  });
}

/// REL-01: Başlangıç argümanlarını ve (yalnızca `--config=` verilmemişse) ortam
/// değişkenlerini çözümler. `--config=` verildiğinde `hub_config.json` TEK kaynak
/// olarak kullanılır; hiçbir ortam değişkeni (ör. `ROOT_CA_CERT_FILE`) sızmaz.
ResolvedHubStartupConfig resolveHubStartupConfig(
  List<String> args, {
  Map<String, String>? environment,
}) {
  final env = environment ?? Platform.environment;

  // REL-01: --config verilirse TEK yapılandırma kaynağıdır. Ortam değişkenleri ve
  // diğer yapılandırma bayrakları birlikte kullanılamaz (çelişen değer riski).
  final configArg = args.where((a) => a.startsWith('--config=')).toList();
  if (configArg.isNotEmpty) {
    final otherFlags = args.where((a) => !a.startsWith('--config=')).toList();
    if (configArg.length > 1 || otherFlags.isNotEmpty) {
      throw HubStartupArgException(
        64,
        '[REL-01] --config yalnızca tek başına kullanılabilir; ek bayraklar: ${otherFlags.join(' ')}',
      );
    }
    final HubConfig cfg;
    try {
      cfg = HubConfig.load(
        File(configArg.single.substring('--config='.length).replaceAll('"', '')),
      );
    } on HubConfigException catch (e) {
      throw HubStartupArgException(
        78,
        '[REL-01] Hub yapılandırması geçersiz: ${e.message}',
      );
    }
    return ResolvedHubStartupConfig(
      environmentName: cfg.environment,
      port: cfg.port,
      discoveryPort: cfg.discoveryPort,
      enableDiscovery: cfg.enableDiscovery,
      dbPath: cfg.dbPath,
      backupDir: cfg.backupDir,
      adminSecret: cfg.readAdminSecret(),
      pepperPath: cfg.pepperPath,
      certPath: cfg.certPath,
      keyPath: cfg.keyPath,
      caCertPath: cfg.caCertPath,
      advertiseHost: cfg.advertiseHost,
      enableTls: cfg.enableTls,
      tenantId: cfg.tenantId,
      storeId: cfg.storeId,
      hubId: cfg.hubId,
      requireTenantStoreHeaders: cfg.requireTenantStoreHeaders,
      backupSchedule: cfg.backupSchedule,
      loadedFromConfigFile: true,
    );
  }

  int port = int.tryParse(env['PORT'] ?? '8080') ?? 8080;
  int discoveryPort = int.tryParse(env['DISCOVERY_PORT'] ?? '8946') ?? 8946;
  bool enableDiscovery = env['ENABLE_DISCOVERY'] != 'false';
  String dbPath = env['DB_PATH'] ?? 'spike_master.db';
  String? backupDir = env['BACKUP_DIR'];
  String? adminSecret = env['ADMIN_SECRET'];
  String? pepperPath = env['PEPPER_FILE'];
  String? certPath = env['TLS_CERT'];
  String? keyPath = env['TLS_KEY'];
  // Geliştirme / bayraklı mod için geriye dönük kök CA ortam değişkeni desteği.
  String? caCertPath = env['ROOT_CA_CERT_FILE'];
  String? advertiseHost = env['ADVERTISE_HOST'];
  bool enableTls = env['ENABLE_TLS'] == 'true';
  String tenantId = env['HUB_TENANT_ID'] ?? SpikeServer.defaultTenantId;
  String storeId = env['HUB_STORE_ID'] ?? SpikeServer.defaultStoreId;
  String hubId = env['HUB_ID'] ?? SpikeServer.defaultHubId;
  bool requireTenantStoreHeaders = env['REQUIRE_TENANT_STORE_HEADERS'] != 'false';
  // Faz 3: Geliştirme (bayraklı) modunda zamanlanmış yedek varsayılan kapalı; üretimde
  // (--config) varsayılan 24 saat. BACKUP_INTERVAL_HOURS / --backup-interval-hours ile açılır.
  BackupSchedulePolicy backupSchedule = BackupSchedulePolicy(
    interval: Duration(hours: int.tryParse(env['BACKUP_INTERVAL_HOURS'] ?? '0') ?? 0),
  );

  for (final arg in args) {
    if (arg.startsWith('--port=')) {
      port = int.tryParse(arg.substring(7)) ?? port;
    } else if (arg.startsWith('--discovery-port=')) {
      discoveryPort = int.tryParse(arg.substring(17)) ?? discoveryPort;
    } else if (arg == '--no-discovery') {
      enableDiscovery = false;
    } else if (arg.startsWith('--db-path=')) {
      dbPath = arg.substring(10);
    } else if (arg.startsWith('--backup-dir=')) {
      backupDir = arg.substring(13);
    } else if (arg.startsWith('--admin-secret=')) {
      adminSecret = arg.substring(15);
    } else if (arg.startsWith('--pepper-file=')) {
      pepperPath = arg.substring(14);
    } else if (arg.startsWith('--cert=')) {
      certPath = arg.substring(7);
      enableTls = true;
    } else if (arg.startsWith('--key=')) {
      keyPath = arg.substring(6);
      enableTls = true;
    } else if (arg.startsWith('--ca-cert=')) {
      caCertPath = arg.substring(10);
    } else if (arg.startsWith('--advertise-host=')) {
      advertiseHost = arg.substring('--advertise-host='.length);
    } else if (arg == '--tls') {
      enableTls = true;
    } else if (arg.startsWith('--tenant-id=')) {
      tenantId = arg.substring(12);
    } else if (arg.startsWith('--store-id=')) {
      storeId = arg.substring(11);
    } else if (arg.startsWith('--hub-id=')) {
      hubId = arg.substring(9);
    } else if (arg.startsWith('--backup-interval-hours=')) {
      final hours = int.tryParse(arg.substring('--backup-interval-hours='.length)) ?? 0;
      backupSchedule = BackupSchedulePolicy(interval: Duration(hours: hours.clamp(0, 168)));
    } else if (arg == '--require-tenant-store-headers') {
      requireTenantStoreHeaders = true;
    } else if (arg == '--allow-missing-tenant-store-headers') {
      // Yalnızca eski (başlık göndermeyen) istemcilerle geçiş dönemi için bilinçli gevşetme.
      requireTenantStoreHeaders = false;
      stderr.writeln('[UYARI] Tenant/store başlık zorunluluğu devre dışı bırakıldı (--allow-missing-tenant-store-headers).');
    }
  }

  return ResolvedHubStartupConfig(
    port: port,
    discoveryPort: discoveryPort,
    enableDiscovery: enableDiscovery,
    dbPath: dbPath,
    backupDir: backupDir,
    adminSecret: adminSecret,
    pepperPath: pepperPath,
    certPath: certPath,
    keyPath: keyPath,
    caCertPath: caCertPath,
    advertiseHost: advertiseHost,
    enableTls: enableTls,
    tenantId: tenantId,
    storeId: storeId,
    hubId: hubId,
    requireTenantStoreHeaders: requireTenantStoreHeaders,
    backupSchedule: backupSchedule,
    loadedFromConfigFile: false,
  );
}

Future<SpikeServer> startHubFromArgs(
  List<String> args, {
  Map<String, String>? environment,
}) async {
  configureSqliteNative();

  final startup = resolveHubStartupConfig(args, environment: environment);

  if (startup.loadedFromConfigFile) {
    stdout.writeln(
      '[REL-01] Yapılandırma yüklendi (${startup.environmentName}): '
      'port=${startup.port} tls=${startup.enableTls}',
    );
  }

  final dbFile = File(startup.dbPath);
  if (!dbFile.parent.existsSync()) {
    dbFile.parent.createSync(recursive: true);
  }
  final db = SpikeDatabase(dbFile);
  final queue = WriteQueue();

  // PepperManager başlat
  final pepperManager = PepperManager(File(startup.pepperPath ?? 'pepper.dpapi'));
  pepperManager.initialize();

  SecurityContext? securityContext;
  if (startup.enableTls) {
    if (startup.certPath == null || startup.keyPath == null) {
      throw TlsConfigurationException('TLS etkinleştirildi ancak --cert veya --key dosyaları belirtilmedi.');
    }
    securityContext = CertificateManager.createServerSecurityContext(
      certChainPath: startup.certPath!,
      privateKeyPath: startup.keyPath!,
    );
  }

  final server = SpikeServer(
    db: db,
    dbFile: dbFile,
    writeQueue: queue,
    backupDirectory: startup.backupDir,
    adminSecret: startup.adminSecret,
    pepperManager: pepperManager,
    securityContext: securityContext,
    requireTls: startup.enableTls,
    caCertPath: startup.caCertPath,
    serverCertPath: startup.certPath,
    advertiseHost: startup.advertiseHost,
    tenantId: startup.tenantId,
    storeId: startup.storeId,
    hubId: startup.hubId,
    requireTenantStoreHeaders: startup.requireTenantStoreHeaders,
    backupSchedule: startup.backupSchedule,
    allowAdminEnvFallback: !startup.loadedFromConfigFile,
    environment: environment,
  );
  await server.start(
    port: startup.port,
    enableDiscovery: startup.enableDiscovery,
    discoveryPort: startup.discoveryPort,
  );

  final schemeLabel = startup.enableTls ? 'https' : 'http';
  stdout.writeln('MARKET MMS SPIKE-01 Backend çalışıyor: $schemeLabel://0.0.0.0:${startup.port}');
  if (startup.enableDiscovery) {
    stdout.writeln('UDP Discovery dinleniyor: UDP 0.0.0.0:${startup.discoveryPort}');
  }
  stdout.writeln('Veritabanı: ${p.basename(startup.dbPath)}');

  return server;
}
