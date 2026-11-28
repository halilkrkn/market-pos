part of '../server/spike_server.dart';

extension _PairingRoutes on SpikeServer {
  void _registerPairingRoutes() {
    // -------------------------------------------------------------
    // S-4: GÜVENLİ CİHAZ EŞLEŞTİRME (PAIRING) PROTOKOLÜ (v1.6)
    // -------------------------------------------------------------

    // 1. Yeni Eşleştirme Oturumu Başlat (Loopback OWNER veya Hub Admin)
    _router.post('/api/v1/pairing/session', (Request req) async {
      final authError = await _verifyLoopbackOwnerOrAdmin(req, actionName: 'Eşleştirme oturumu oluşturma');
      if (authError != null) return authError;

      final scheme = requireTls ? 'https' : (req.requestedUri.scheme);
      final effectivePort = _httpServer?.port ?? req.requestedUri.port;

      String? resolvedCaFingerprint;
      if (caCertPath != null) {
        try {
          final caFile = File(caCertPath!);
          if (caFile.existsSync()) {
            resolvedCaFingerprint =
                CertificateManager.validateRootCaBytes(caFile.readAsBytesSync()).colonFingerprint;
          }
        } on X509ValidationException {
          resolvedCaFingerprint = null;
        } on FileSystemException {
          resolvedCaFingerprint = null;
        }
      }

      final String caFingerprint;
      if (resolvedCaFingerprint != null) {
        caFingerprint = resolvedCaFingerprint;
      } else if (requireTls) {
        return Response(
          503,
          body: jsonEncode({
            'error': 'CA_CERT_UNAVAILABLE',
            'code': 'ERR_CA_CERT_UNAVAILABLE',
            'message': 'TLS etkin ancak geçerli X.509v3 eşleştirme kök CA sertifikası doğrulanamadı; eşleştirme oturumu başlatılamaz.',
          }),
          headers: {'content-type': 'application/json'},
        );
      } else {
        caFingerprint = 'UNKNOWN';
      }

      final String hubUrl;
      if (requireTls) {
        final Set<String> sanIpv4s;
        if (serverCertPath != null) {
          final srvFile = File(serverCertPath!);
          if (!srvFile.existsSync()) {
            return Response(
              503,
              body: jsonEncode({
                'error': 'HUB_LAN_IP_UNAVAILABLE',
                'code': 'ERR_HUB_LAN_IP_UNAVAILABLE',
                'message': 'Sunucu TLS sertifika dosyası bulunamadı.',
              }),
              headers: {'content-type': 'application/json'},
            );
          }
          try {
            sanIpv4s = CertificateManager.extractServerCertSanIpv4s(srvFile.readAsBytesSync());
          } on X509ValidationException catch (e) {
            return Response(
              503,
              body: jsonEncode({
                'error': e.code,
                'code': e.code,
                'message': e.message,
              }),
              headers: {'content-type': 'application/json'},
            );
          }
        } else {
          // Eski birim testleriyle geriye dönük uyumluluk: yalnız serverCertPath + resolver veya non-loopback host varsa çözümlenir.
          final reqHost = req.requestedUri.host;
          sanIpv4s = HubLanAddressResolver.isDisqualifiedIpv4(reqHost)
              ? const <String>{}
              : <String>{reqHost};
        }

        final resolver = lanAddressResolver ??
            HubLanAddressResolver(inspector: WindowsNetworkAdapterInspector());
        try {
          final resolved = await resolver.resolve(
            serverCertSanIpv4s: sanIpv4s,
            advertiseHost: advertiseHost,
          );
          hubUrl = '$scheme://${resolved.ipAddress}:$effectivePort';
        } on HubLanResolutionException catch (e) {
          return Response(
            503,
            body: jsonEncode({
              'error': e.code,
              'code': e.code,
              'message': e.message,
            }),
            headers: {'content-type': 'application/json'},
          );
        }
      } else {
        final host = req.requestedUri.host;
        hubUrl = '$scheme://$host:$effectivePort';
      }

      final sessionData = pairingManager.createSession(
        hubUrl: hubUrl,
        caFingerprint: caFingerprint,
      );

      return Response(
        201,
        body: jsonEncode(sessionData),
        headers: {'content-type': 'application/json'},
      );
    });


    // 2. Kök CA Sertifikasını İndir (Public)
    _router.get('/api/v1/pairing/ca-cert', (Request req) async {
      String? canonicalPem;
      X509ValidationException? invalidCaError;
      if (caCertPath != null) {
        try {
          final caFile = File(caCertPath!);
          if (caFile.existsSync()) {
            final validated = CertificateManager.validateRootCaBytes(caFile.readAsBytesSync());
            canonicalPem = validated.canonical.toPem();
          }
        } on X509ValidationException catch (e) {
          invalidCaError = e;
        } on FileSystemException {
          canonicalPem = null;
        }
      }

      if (invalidCaError != null) {
        return Response(
          500,
          body: jsonEncode({
            'error': 'ERR_HUB_CA_CERT_INVALID',
            'code': 'ERR_HUB_CA_CERT_INVALID',
            'message': 'Hub kök CA sertifikası geçersiz (${invalidCaError.code}): ${invalidCaError.message}',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      if (canonicalPem == null) {
        return Response.notFound(
          jsonEncode({
            'error': 'NOT_FOUND',
            'code': 'ERR_CA_CERT_NOT_FOUND',
            'message': 'Kök CA sertifikası bulunamadı.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      return Response.ok(
        canonicalPem,
        headers: {'content-type': 'application/x-x509-ca-cert'},
      );
    });

    // 3. Eşleştirme Talebi Gönder (Public - HTTPS)
    _router.post('/api/v1/pairing/request', (Request req) async {
      try {
        final body = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
        final sessionId = body['session_id'] as String;
        final pairingSecret = body['pairing_secret'] as String;
        final deviceId = body['device_id'] as String;
        final name = body['name'] as String;
        final platform = body['platform'] as String? ?? 'UNKNOWN';
        final keyAlg = body['key_algorithm'] as String? ?? 'ECDSA_P256';

        final rawKey = body['client_public_key'];
        List<int> pubKeyBytes;
        if (rawKey is String) {
          pubKeyBytes = base64Decode(rawKey);
        } else if (rawKey is List) {
          pubKeyBytes = List<int>.from(rawKey);
        } else {
          return Response(400, body: jsonEncode({'error': 'INVALID_PUBLIC_KEY', 'message': 'Açık anahtar belirtilmedi.'}), headers: {'content-type': 'application/json'});
        }

        pairingManager.registerRequest(
          sessionId: sessionId,
          pairingSecret: pairingSecret,
          deviceId: deviceId,
          name: name,
          platform: platform,
          clientPublicKeyBytes: pubKeyBytes,
          keyAlgorithm: keyAlg,
        );

        return Response(
          202,
          body: jsonEncode({
            'status': 'PENDING_APPROVAL',
            'session_id': sessionId,
            'message': 'Eşleştirme talebi alındı. İşletme sahibi onayı bekleniyor.',
          }),
          headers: {'content-type': 'application/json'},
        );
      } on PairingException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({'error': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json'},
        );
      } catch (e) {
        return Response(400, body: jsonEncode({'error': 'BAD_REQUEST', 'message': e.toString()}), headers: {'content-type': 'application/json'});
      }
    });

    // 4. Onay Bekleyen Talepleri Listele (Loopback OWNER veya Hub Admin)
    _router.get('/api/v1/pairing/requests', (Request req) async {
      final authError = await _verifyLoopbackOwnerOrAdmin(req, actionName: 'Eşleştirme taleplerini listeleme');
      if (authError != null) return authError;

      final requests = pairingManager.getPendingRequests();
      return Response.ok(
        jsonEncode({'requests': requests}),
        headers: {'content-type': 'application/json'},
      );
    });


    // 5. Talebi Onayla (Loopback OWNER veya Hub Admin)
    _router.post('/api/v1/pairing/approve', (Request req) async {
      final authError = await _verifyLoopbackOwnerOrAdmin(req, actionName: 'Eşleştirme onaylama');
      if (authError != null) return authError;

      try {
        final body = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
        final sessionId = body['session_id'] as String;
        final allowRePair = body['allow_re_pair'] == true;

        await pairingManager.approveSession(
          sessionId: sessionId,
          db: db,
          writeQueue: writeQueue,
          pepper: pepperManager.pepper,
          allowRePair: allowRePair,
        );

        return Response.ok(
          jsonEncode({
            'status': 'APPROVED',
            'session_id': sessionId,
            'message': 'Cihaz onaylandı. Token teslimat tamponuna alındı.',
          }),
          headers: {'content-type': 'application/json'},
        );
      } on PairingException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({'error': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json'},
        );
      } catch (e) {
        if (e.toString().contains('DEVICE_ALREADY_EXISTS')) {
          return Response(409, body: jsonEncode({'error': 'DEVICE_ALREADY_EXISTS', 'message': 'Bu ID ile aktif bir cihaz zaten mevcut.'}), headers: {'content-type': 'application/json'});
        }
        if (e.toString().contains('DEVICE_ALREADY_REVOKED')) {
          return Response(409, body: jsonEncode({'error': 'DEVICE_ALREADY_REVOKED', 'message': 'İptal edilmiş bir cihaz yeniden eşleştirilemez.'}), headers: {'content-type': 'application/json'});
        }
        return Response(400, body: jsonEncode({'error': 'BAD_REQUEST', 'message': e.toString()}), headers: {'content-type': 'application/json'});
      }
    });

    // 6. Talebi Reddet (Loopback OWNER veya Hub Admin)
    _router.post('/api/v1/pairing/reject', (Request req) async {
      final authError = await _verifyLoopbackOwnerOrAdmin(req, actionName: 'Eşleştirme reddetme');
      if (authError != null) return authError;

      final String sessionId;
      try {
        final body = jsonDecode(await req.readAsString());
        final raw = body is Map ? body['session_id'] : null;
        if (raw is! String || raw.isEmpty) throw const FormatException('session_id zorunludur');
        sessionId = raw;
      } on FormatException catch (e) {
        return Response(400,
            body: jsonEncode({'error': 'BAD_REQUEST', 'message': 'Geçersiz istek gövdesi: ${e.message}'}),
            headers: {'content-type': 'application/json'});
      }

      try {
        await pairingManager.rejectSession(
          sessionId: sessionId,
          db: db,
          writeQueue: writeQueue,
        );

        return Response.ok(
          jsonEncode({
            'status': 'REJECTED',
            'session_id': sessionId,
            'message': 'Eşleştirme talebi reddedildi.',
          }),
          headers: {'content-type': 'application/json'},
        );
      } on PairingException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({'error': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json'},
        );
      }
    });

    // 7. Poll Challenge İste (Public + pairing_secret)
    _router.post('/api/v1/pairing/poll-challenge', (Request req) async {
      try {
        final body = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
        final sessionId = body['session_id'] as String?;
        final pairingSecret = body['pairing_secret'] as String?;

        if (sessionId == null || sessionId.isEmpty) {
          return Response(400, body: jsonEncode({'error': 'INVALID_REQUEST', 'message': 'session_id gereklidir'}), headers: {'content-type': 'application/json'});
        }
        if (pairingSecret == null || pairingSecret.isEmpty) {
          return Response(401, body: jsonEncode({'error': 'INVALID_PAIRING_SECRET', 'message': 'pairing_secret gereklidir'}), headers: {'content-type': 'application/json'});
        }

        final challenge = pairingManager.issuePollChallenge(
          sessionId: sessionId,
          pairingSecret: pairingSecret,
        );

        return Response.ok(
          jsonEncode({
            'poll_challenge_id': challenge.challengeId,
            'poll_challenge_nonce': base64Encode(challenge.challengeNonce),
            'expires_in': 60,
          }),
          headers: {'content-type': 'application/json'},
        );
      } on PairingException catch (e) {
        final headers = <String, String>{'content-type': 'application/json'};
        if (e.statusCode == 429 && e.retryAfterSeconds != null) {
          headers['retry-after'] = e.retryAfterSeconds.toString();
        }
        return Response(
          e.statusCode,
          body: jsonEncode({
            'error': e.code,
            'message': e.message,
            if (e.retryAfterSeconds != null) 'retry_after_seconds': e.retryAfterSeconds,
          }),
          headers: headers,
        );
      } catch (e) {
        return Response(400, body: jsonEncode({'error': 'BAD_REQUEST', 'message': e.toString()}), headers: {'content-type': 'application/json'});
      }
    });

    // 8. Poll Token (Public - İmzalı Kanonik Çerçeve)
    _router.post('/api/v1/pairing/poll', (Request req) async {
      try {
        final body = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
        final sessionId = body['session_id'] as String;
        final pairingSecret = body['pairing_secret'] as String;
        final pollChallengeId = body['poll_challenge_id'] as String;

        final rawSig = body['signature'];
        List<int> sigBytes;
        if (rawSig is String) {
          sigBytes = base64Decode(rawSig);
        } else if (rawSig is List) {
          sigBytes = List<int>.from(rawSig);
        } else {
          return Response(400, body: jsonEncode({'error': 'INVALID_SIGNATURE', 'message': 'İmza belirtilmedi'}), headers: {'content-type': 'application/json'});
        }

        final rawToken = pairingManager.verifyAndPollToken(
          sessionId: sessionId,
          pairingSecret: pairingSecret,
          pollChallengeId: pollChallengeId,
          signatureBytes: sigBytes,
        );

        final session = pairingManager.getSession(sessionId);

        return Response.ok(
          jsonEncode({
            'status': 'PAIRED',
            'device_id': session.deviceId,
            'token': rawToken,
          }),
          headers: {'content-type': 'application/json'},
        );
      } on PairingException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({'error': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json'},
        );
      } catch (e) {
        return Response(400, body: jsonEncode({'error': 'BAD_REQUEST', 'message': e.toString()}), headers: {'content-type': 'application/json'});
      }
    });

    // 9. ACK Challenge İste (Public + pairing_secret)
    _router.post('/api/v1/pairing/ack-challenge', (Request req) async {
      try {
        final body = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
        final sessionId = body['session_id'] as String?;
        final pairingSecret = body['pairing_secret'] as String?;

        if (sessionId == null || sessionId.isEmpty) {
          return Response(400, body: jsonEncode({'error': 'INVALID_REQUEST', 'message': 'session_id gereklidir'}), headers: {'content-type': 'application/json'});
        }
        if (pairingSecret == null || pairingSecret.isEmpty) {
          return Response(401, body: jsonEncode({'error': 'INVALID_PAIRING_SECRET', 'message': 'pairing_secret gereklidir'}), headers: {'content-type': 'application/json'});
        }

        final challenge = pairingManager.issueAckChallenge(
          sessionId: sessionId,
          pairingSecret: pairingSecret,
        );

        return Response.ok(
          jsonEncode({
            'ack_challenge_id': challenge.challengeId,
            'ack_challenge_nonce': base64Encode(challenge.challengeNonce),
            'expires_in': 60,
          }),
          headers: {'content-type': 'application/json'},
        );
      } on PairingException catch (e) {
        final headers = <String, String>{'content-type': 'application/json'};
        if (e.statusCode == 429 && e.retryAfterSeconds != null) {
          headers['retry-after'] = e.retryAfterSeconds.toString();
        }
        return Response(
          e.statusCode,
          body: jsonEncode({
            'error': e.code,
            'message': e.message,
            if (e.retryAfterSeconds != null) 'retry_after_seconds': e.retryAfterSeconds,
          }),
          headers: headers,
        );
      } catch (e) {
        return Response(400, body: jsonEncode({'error': 'BAD_REQUEST', 'message': e.toString()}), headers: {'content-type': 'application/json'});
      }
    });

    // 10. ACK Onayı (Public - Token-Bound İmzalı Çerçeve)
    _router.post('/api/v1/pairing/ack', (Request req) async {
      try {
        final body = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
        final sessionId = body['session_id'] as String;
        final ackChallengeId = body['ack_challenge_id'] as String;

        final rawSig = body['signature'];
        List<int> sigBytes;
        if (rawSig is String) {
          sigBytes = base64Decode(rawSig);
        } else if (rawSig is List) {
          sigBytes = List<int>.from(rawSig);
        } else {
          return Response(400, body: jsonEncode({'error': 'INVALID_SIGNATURE', 'message': 'İmza belirtilmedi'}), headers: {'content-type': 'application/json'});
        }

        final ackResult = await pairingManager.verifyAndAcknowledge(
          sessionId: sessionId,
          ackChallengeId: ackChallengeId,
          signatureBytes: sigBytes,
          db: db,
          writeQueue: writeQueue,
        );

        return Response.ok(
          jsonEncode({
            'status': 'CONFIRMED',
            'session_id': sessionId,
            'device_id': ackResult.deviceId,
            if (ackResult.idempotentReplay) 'idempotent_replay': true,
            'message': 'Teslimat teyidi tamamlandı. Cihaz başarıyla aktifleştirildi.',
          }),
          headers: {'content-type': 'application/json'},
        );
      } on PairingException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({'error': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json'},
        );
      } catch (e) {
        return Response(400, body: jsonEncode({'error': 'BAD_REQUEST', 'message': e.toString()}), headers: {'content-type': 'application/json'});
      }
    });

    // 3. Token Yenileme (Renew Token - S-2)
    _router.post('/api/v1/devices/renew-token', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'message': 'Token yenileme için yetkili bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final newToken = TokenManager.generateToken();
      final newSalt = TokenManager.generateSalt();
      final newHash = TokenManager.hashToken(
        rawToken: newToken,
        salt: newSalt,
        pepper: pepperManager.pepper,
      );

      await writeQueue.enqueue(() async {
        await (db.update(db.devices)..where((d) => d.deviceId.equals(deviceId))).write(
              DevicesCompanion(
                tokenHash: Value(newHash),
                salt: Value(newSalt),
                lastUsedAt: Value(DateTime.now()),
              ),
            );
        await db.into(db.deviceAuditLogs).insert(
              DeviceAuditLogsCompanion(
                deviceId: Value(deviceId),
                action: const Value('RENEW'),
                details: const Value('Token başarıyla yenilendi.'),
              ),
            );
      });

      return Response.ok(
        jsonEncode({
          'status': 'RENEWED',
          'device_id': deviceId,
          'token': newToken,
        }),
        headers: {'content-type': 'application/json'},
      );
    });


    // 4. Token İptali (Revoke Device - S-2; loopback + admin secret zorunlu)
    _router.post('/api/v1/devices/revoke', (Request req) async {
      final loopbackDenied = _denyIfNotLoopback(req, actionName: 'Cihaz token iptali');
      if (loopbackDenied != null) return loopbackDenied;

      final effectiveAdminSecret = _effectiveAdminSecret;
      final providedAdminSecret = req.headers['x-admin-secret'] ??
          req.headers['x-mms-admin-secret'] ??
          (req.headers['authorization']?.startsWith('Bearer ') == true
              ? req.headers['authorization']!.substring(7).trim()
              : null);

      if (effectiveAdminSecret == null || effectiveAdminSecret.isEmpty) {
        return Response(
          503,
          body: jsonEncode({
            'error': 'REVOCATION_DISABLED',
            'code': 'ERR_ADMIN_SECRET_NOT_CONFIGURED',
            'message': 'Admin secret yapılandırılmadığı için cihaz iptal işlemi yapılamaz.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      if (providedAdminSecret == null || providedAdminSecret.isEmpty) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_ADMIN_SECRET_REQUIRED',
            'message': 'Cihaz iptal işlemi için admin secret gereklidir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      if (!SpikeServer._constantTimeEquals(utf8.encode(providedAdminSecret), utf8.encode(effectiveAdminSecret))) {
        return Response.forbidden(
          jsonEncode({
            'error': 'FORBIDDEN',
            'code': 'ERR_INVALID_ADMIN_SECRET',
            'message': 'Geçersiz admin secret.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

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

      final targetDeviceId = body['device_id'] as String?;
      if (targetDeviceId == null || targetDeviceId.isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'message': 'device_id parametresi zorunludur.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      final reason = body['reason'] as String? ?? 'Admin tarafından iptal edildi';

      final device = await (db.select(db.devices)..where((d) => d.deviceId.equals(targetDeviceId))).getSingleOrNull();
      if (device == null) {
        return Response(
          404,
          body: jsonEncode({
            'error': 'DEVICE_NOT_FOUND',
            'message': 'İptal edilecek cihaz bulunamadı.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      if (!device.isActive) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'ALREADY_REVOKED',
            'message': 'Cihaz zaten daha önce iptal edilmiştir.',
          }),
          headers: {'content-type': 'application/json'},
        );
      }

      if (device.role.toUpperCase() == 'OWNER') {
        final activeOwners = await (db.select(db.devices)
              ..where((d) =>
                  d.isActive.equals(true) &
                  d.isConfirmed.equals(true) &
                  d.role.equals('OWNER')))
            .get();
        if (activeOwners.length <= 1 &&
            activeOwners.any((o) => o.deviceId == targetDeviceId)) {
          return Response(
            409,
            body: jsonEncode({
              'error': 'CONFLICT',
              'code': 'ERR_LAST_OWNER_PROTECTED',
              'message': 'Son aktif OWNER cihazı iptal edilemez.',
            }),
            headers: {'content-type': 'application/json'},
          );
        }
      }

      await writeQueue.enqueue(() async {
        await (db.update(db.devices)..where((d) => d.deviceId.equals(targetDeviceId))).write(
              const DevicesCompanion(isActive: Value(false)),
            );
        await db.into(db.deviceAuditLogs).insert(
              DeviceAuditLogsCompanion(
                deviceId: Value(targetDeviceId),
                action: const Value('REVOKE'),
                details: Value('İptal nedeni: $reason'),
              ),
            );
      });

      return Response.ok(
        jsonEncode({
          'status': 'REVOKED',
          'device_id': targetDeviceId,
        }),
        headers: {'content-type': 'application/json'},
      );
    });

    // 4.0a. OV-04: Tek Seferlik, Tekrar Kullanılamaz Hub OWNER Bootstrap (Loopback + Admin Secret)
    _router.post('/api/v1/admin/owner/bootstrap', (Request req) async {
      final adminDenied = _verifyLoopbackAndAdmin(
        req,
        actionName: 'Tek seferlik OWNER bootstrap',
      );
      if (adminDenied != null) return adminDenied;

      final body = await _decodeJsonBodyOrEmpty(req);
      final targetDeviceId = (body['device_id'] as String?)?.trim() ?? '';
      final registerIfMissing = (body['register_if_missing'] as bool?) ?? false;
      final deviceName =
          (body['name'] as String?)?.trim() ?? 'Windows Master Hub (OWNER)';
      if (targetDeviceId.isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_DEVICE_ID_REQUIRED',
            'message': 'device_id zorunludur.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }

      try {
        String? issuedToken;
        await writeQueue.enqueue(() async {
          await db.transaction(() async {
            final sealed = await (db.select(db.hubMetadata)
                  ..where((m) => m.key.equals('owner_bootstrap_completed')))
                .getSingleOrNull();
            if (sealed != null && sealed.value == 'true') {
              throw _ValidationException(
                409,
                'ERR_OWNER_ALREADY_BOOTSTRAPPED',
                'Tek seferlik OWNER bootstrap daha önce tamamlanmıştır; tekrar kullanılamaz.',
              );
            }

            final existing = await (db.select(db.devices)
                  ..where((d) => d.deviceId.equals(targetDeviceId)))
                .getSingleOrNull();
            if (existing != null) {
              if (!existing.isActive) {
                throw _ValidationException(
                  409,
                  'ERR_DEVICE_REVOKED',
                  'İptal edilmiş cihaz OWNER yapılamaz.',
                );
              }
              await (db.update(db.devices)
                    ..where((d) => d.deviceId.equals(targetDeviceId)))
                  .write(const DevicesCompanion(
                role: Value('OWNER'),
                isConfirmed: Value(true),
              ));
            } else if (registerIfMissing) {
              final rawTok = TokenManager.generateToken();
              final salt = TokenManager.generateSalt();
              final tokHash = TokenManager.hashToken(
                rawToken: rawTok,
                salt: salt,
                pepper: pepperManager.pepper,
              );
              await db.into(db.devices).insert(
                    DevicesCompanion(
                      deviceId: Value(targetDeviceId),
                      name: Value(deviceName),
                      tokenHash: Value(tokHash),
                      salt: Value(salt),
                      isActive: const Value(true),
                      isConfirmed: const Value(true),
                      role: const Value('OWNER'),
                    ),
                  );
              issuedToken = rawTok;
            } else {
              throw _ValidationException(
                404,
                'ERR_DEVICE_NOT_FOUND',
                'Bootstrap edilecek cihaz bulunamadı: $targetDeviceId',
              );
            }

            final now = DateTime.now().toUtc();
            await db.into(db.hubMetadata).insertOnConflictUpdate(
                  HubMetadataCompanion(
                    key: const Value('owner_bootstrap_completed'),
                    value: const Value('true'),
                    updatedAt: Value(now),
                  ),
                );
            await db.into(db.hubMetadata).insertOnConflictUpdate(
                  HubMetadataCompanion(
                    key: const Value('owner_bootstrap_device_id'),
                    value: Value(targetDeviceId),
                    updatedAt: Value(now),
                  ),
                );
            await db.into(db.deviceAuditLogs).insert(
                  DeviceAuditLogsCompanion(
                    deviceId: Value(targetDeviceId),
                    action: const Value('OWNER_BOOTSTRAP'),
                    details: const Value('One-time Hub OWNER bootstrap sealed'),
                  ),
                );
          });
        });

        return Response.ok(
          jsonEncode({
            'status': 'BOOTSTRAPPED',
            'device_id': targetDeviceId,
            'role': 'OWNER',
            if (issuedToken != null) 'token': issuedToken,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on _ValidationException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({'error': e.code, 'code': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    // 4.0a-bis. Zero-Touch: Tek Seferlik Loopback Auto-Bootstrap (Admin Secret Gerektirmez)
    _router.post('/api/v1/local/auto-bootstrap', (Request req) async {
      final loopbackDenied = _denyIfNotLoopback(
        req,
        actionName: 'Yerel otomatik OWNER kurulumu',
        errorCode: 'ERR_LOOPBACK_ONLY',
        extraHeaders: const {'cache-control': 'no-store'},
      );
      if (loopbackDenied != null) return loopbackDenied;

      if (requireTls && req.requestedUri.scheme != 'https') {
        return Response(
          426,
          body: jsonEncode({
            'error': 'UPGRADE_REQUIRED',
            'code': 'ERR_TLS_REQUIRED',
            'message':
                'Yerel otomatik OWNER kurulumu yalnızca TLS 1.3 / HTTPS üzerinden kabul edilir.',
          }),
          headers: {
            'content-type': 'application/json',
            'cache-control': 'no-store',
          },
        );
      }

      final body = await _decodeJsonBodyOrEmpty(req);
      final targetDeviceId = (body['device_id'] as String?)?.trim() ?? '';
      final rawName = (body['name'] as String?)?.trim();
      final deviceName = (rawName != null && rawName.isNotEmpty)
          ? rawName
          : 'Windows Ana Bilgisayar';
      if (targetDeviceId.isEmpty) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_DEVICE_ID_REQUIRED',
            'message': 'device_id zorunludur.',
          }),
          headers: {
            'content-type': 'application/json',
            'cache-control': 'no-store',
          },
        );
      }

      try {
        late final String issuedToken;
        await writeQueue.enqueue(() async {
          await db.transaction(() async {
            final sealed = await (db.select(db.hubMetadata)
                  ..where((m) => m.key.equals('owner_bootstrap_completed')))
                .getSingleOrNull();
            if (sealed != null && sealed.value == 'true') {
              throw _ValidationException(
                409,
                'ERR_OWNER_ALREADY_BOOTSTRAPPED',
                'Tek seferlik OWNER kurulumu daha önce tamamlanmıştır; tekrar kullanılamaz.',
              );
            }

            final activeDevices = await (db.select(db.devices)
                  ..where((d) => d.isActive.equals(true)))
                .get();
            final hasActiveOwner = activeDevices.any(
              (d) => d.role.trim().toUpperCase() == 'OWNER',
            );
            if (hasActiveOwner) {
              throw _ValidationException(
                409,
                'ERR_OWNER_ALREADY_BOOTSTRAPPED',
                'Hub üzerinde zaten aktif bir OWNER cihazı kayıtlıdır.',
              );
            }

            final existing = await (db.select(db.devices)
                  ..where((d) => d.deviceId.equals(targetDeviceId)))
                .getSingleOrNull();
            if (existing != null && !existing.isActive) {
              throw _ValidationException(
                409,
                'ERR_DEVICE_REVOKED',
                'İptal edilmiş cihaz otomatik OWNER kurulumunda kullanılamaz.',
              );
            }

            final rawTok = TokenManager.generateToken();
            final salt = TokenManager.generateSalt();
            final tokHash = TokenManager.hashToken(
              rawToken: rawTok,
              salt: salt,
              pepper: pepperManager.pepper,
            );
            issuedToken = rawTok;

            if (existing == null) {
              await db.into(db.devices).insert(
                    DevicesCompanion(
                      deviceId: Value(targetDeviceId),
                      name: Value(deviceName),
                      tokenHash: Value(tokHash),
                      salt: Value(salt),
                      isActive: const Value(true),
                      isConfirmed: const Value(true),
                      role: const Value('OWNER'),
                    ),
                  );
            } else {
              await (db.update(db.devices)
                    ..where((d) => d.deviceId.equals(targetDeviceId)))
                  .write(
                DevicesCompanion(
                  name: Value(deviceName),
                  tokenHash: Value(tokHash),
                  salt: Value(salt),
                  isActive: const Value(true),
                  isConfirmed: const Value(true),
                  role: const Value('OWNER'),
                ),
              );
            }

            final now = DateTime.now().toUtc();
            await db.into(db.hubMetadata).insertOnConflictUpdate(
                  HubMetadataCompanion(
                    key: const Value('owner_bootstrap_completed'),
                    value: const Value('true'),
                    updatedAt: Value(now),
                  ),
                );
            await db.into(db.hubMetadata).insertOnConflictUpdate(
                  HubMetadataCompanion(
                    key: const Value('owner_bootstrap_device_id'),
                    value: Value(targetDeviceId),
                    updatedAt: Value(now),
                  ),
                );
            await db.into(db.deviceAuditLogs).insert(
                  DeviceAuditLogsCompanion(
                    deviceId: Value(targetDeviceId),
                    action: const Value('LOCAL_AUTO_BOOTSTRAP'),
                    details: const Value(
                      'Loopback zero-touch Hub OWNER bootstrap sealed',
                    ),
                  ),
                );
          });
        });

        return Response.ok(
          jsonEncode({
            'device_id': targetDeviceId,
            'device_token': issuedToken,
            'role': 'OWNER',
            'owner_bootstrap_completed': true,
          }),
          headers: {
            'content-type': 'application/json',
            'cache-control': 'no-store',
          },
        );
      } on _ValidationException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({
            'error': e.code,
            'code': e.code,
            'message': e.message,
          }),
          headers: {
            'content-type': 'application/json',
            'cache-control': 'no-store',
          },
        );
      }
    });

    // 4.0b. OV-04: Cihaz Rolü Değiştirme (OWNER veya Loopback + Admin + Replay)
    _router.post('/api/v1/devices/role', (Request req) async {
      final denied = _verifyOwnerOrLoopbackAdmin(
        req,
        actionName: 'Cihaz rolü yönetimi',
      );
      if (denied != null) return denied;
      final replayDenied = await _verifyReplayProtection(
        req,
        actionName: 'Cihaz rolü yönetimi',
      );
      if (replayDenied != null) return replayDenied;

      final body = await _decodeJsonBodyOrEmpty(req);
      final targetDeviceId = (body['device_id'] as String?)?.trim() ?? '';
      final nextRole = (body['role'] as String?)?.trim().toUpperCase() ?? '';
      if (targetDeviceId.isEmpty ||
          (nextRole != 'OWNER' && nextRole != 'CASHIER')) {
        return Response(
          400,
          body: jsonEncode({
            'error': 'INVALID_REQUEST',
            'code': 'ERR_INVALID_ROLE',
            'message': 'device_id ve geçerli rol (OWNER / CASHIER) zorunludur.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }

      final actorId =
          (req.context['authenticated_device_id'] as String?) ?? 'HUB_ADMIN';
      try {
        await writeQueue.enqueue(() async {
          await db.transaction(() async {
            final target = await (db.select(db.devices)
                  ..where((d) => d.deviceId.equals(targetDeviceId)))
                .getSingleOrNull();
            if (target == null) {
              throw _ValidationException(
                404,
                'ERR_DEVICE_NOT_FOUND',
                'Cihaz bulunamadı: $targetDeviceId',
              );
            }
            if (!target.isActive) {
              throw _ValidationException(
                409,
                'ERR_DEVICE_REVOKED',
                'İptal edilmiş cihazın rolü değiştirilemez.',
              );
            }
            if (target.role.toUpperCase() == 'OWNER' && nextRole == 'CASHIER') {
              final owners = await (db.select(db.devices)
                    ..where((d) =>
                        d.isActive.equals(true) &
                        d.isConfirmed.equals(true) &
                        d.role.equals('OWNER')))
                  .get();
              if (owners.length <= 1 &&
                  owners.any((o) => o.deviceId == targetDeviceId)) {
                throw _ValidationException(
                  409,
                  'ERR_LAST_OWNER_PROTECTED',
                  'Son aktif OWNER cihaz CASHIER rolüne düşürülemez.',
                );
              }
            }
            await (db.update(db.devices)
                  ..where((d) => d.deviceId.equals(targetDeviceId)))
                .write(DevicesCompanion(role: Value(nextRole)));
            await db.into(db.deviceAuditLogs).insert(
                  DeviceAuditLogsCompanion(
                    deviceId: Value(actorId),
                    action: const Value('DEVICE_ROLE_CHANGE'),
                    details: Value('target=$targetDeviceId role=$nextRole'),
                  ),
                );
          });
        });
        return Response.ok(
          jsonEncode({
            'status': 'UPDATED',
            'device_id': targetDeviceId,
            'role': nextRole,
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      } on _ValidationException catch (e) {
        return Response(
          e.statusCode,
          body: jsonEncode({'error': e.code, 'code': e.code, 'message': e.message}),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }
    });

    // 4.0c. AUD-MED-04: Doğrulanmış Cihaz Kimliği & Yetkili Rol Kaynağı (Fail-Closed)
    _router.get('/api/v1/devices/me', (Request req) async {
      final deviceId = req.context['authenticated_device_id'] as String?;
      if (deviceId == null || deviceId.isEmpty) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'UNAUTHORIZED',
            'code': 'ERR_AUTH_REQUIRED',
            'message': 'Cihaz rolü sorgulaması için geçerli bir cihaz oturumu gereklidir.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }

      final device = await (db.select(db.devices)
            ..where((d) => d.deviceId.equals(deviceId)))
          .getSingleOrNull();
      if (device == null) {
        return Response(
          401,
          body: jsonEncode({
            'error': 'DEVICE_NOT_FOUND',
            'code': 'ERR_DEVICE_NOT_FOUND',
            'message': 'Yetkili cihaz kaydı bulunamadı.',
          }),
          headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
        );
      }

      final bootstrapMeta = await (db.select(db.hubMetadata)
            ..where((m) => m.key.equals('owner_bootstrap_completed')))
          .getSingleOrNull();
      final ownerBootstrapCompleted = bootstrapMeta?.value == 'true';
      final restoreEpoch = await _readRestoreEpoch();
      final canonicalRole =
          device.role.toUpperCase() == 'OWNER' ? 'OWNER' : 'CASHIER';

      return Response.ok(
        jsonEncode({
          'device_id': device.deviceId,
          'name': device.name,
          'role': canonicalRole,
          'is_active': device.isActive,
          'is_confirmed': device.isConfirmed,
          'owner_bootstrap_completed': ownerBootstrapCompleted,
          'restore_epoch': restoreEpoch,
          'expires_at': device.expiresAt?.toUtc().toIso8601String(),
          'tenant_id': tenantId,
          'store_id': storeId,
          'hub_id': hubId,
          'server_time': DateTime.now().toUtc().toIso8601String(),
        }),
        headers: {'content-type': 'application/json', 'cache-control': 'no-store'},
      );
    });

    // 4.1. K-05: Live Drive Senkronizasyon Sırrı Rotasyonu (Loopback + Admin Secret)
    _router.post('/api/v1/admin/live-drive-secret/rotate', (Request req) async {
      final authError = _verifyLoopbackAndAdmin(
        req,
        actionName: 'Live Drive sır rotasyonu',
      );
      if (authError != null) return authError;

      final rotatedAt = DateTime.now().toUtc();
      await writeQueue.enqueue(() async {
        liveDriveSecretManager.rotate();
        await db.into(db.deviceAuditLogs).insert(
              DeviceAuditLogsCompanion(
                deviceId: const Value('HUB_ADMIN'),
                action: const Value('LIVE_DRIVE_SECRET_ROTATE'),
                details: const Value('Live Drive sync secret rotated by admin'),
                createdAt: Value(rotatedAt),
              ),
            );
      });

      return Response.ok(
        jsonEncode({
          'status': 'ROTATED',
          'rotated_at': rotatedAt.toIso8601String(),
        }),
        headers: {
          'content-type': 'application/json',
          'cache-control': 'no-store',
        },
      );
    });

  }
}
