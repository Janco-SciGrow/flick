import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flick_protocol/flick_protocol.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'artifacts.dart';
import 'config.dart';
import 'store.dart';

class FlickApi {
  FlickApi({required this.config, required this.store, required this.artifacts});

  final ServerConfig config;
  final MetadataStore store;
  final ArtifactStore artifacts;

  Handler get handler {
    final router = Router()
      ..get('/health', _health)
      ..post('/v1/check', _check)
      ..get('/v1/artifacts/<id>', _downloadArtifact)
      ..post('/v1/events', _events)
      ..put('/v1/artifacts/<id>', _uploadArtifact)
      ..get('/v1/apps', _listApps)
      ..post('/v1/apps', _createApp)
      ..get('/v1/apps/<appId>/releases', _listReleases)
      ..post('/v1/apps/<appId>/releases', _createRelease)
      ..get('/v1/apps/<appId>/releases/<release>', _getRelease)
      ..get('/v1/apps/<appId>/releases/<release>/baseline/<arch>', _downloadBaseline)
      ..get('/v1/apps/<appId>/releases/<release>/patches', _listPatches)
      ..post('/v1/apps/<appId>/releases/<release>/patches', _createPatch)
      ..post('/v1/apps/<appId>/releases/<release>/patches/<number>/rollout', _setRollout)
      ..post('/v1/maintenance/gc', _gc);

    return const Pipeline()
        .addMiddleware(_logRequests())
        .addMiddleware(_jsonErrors())
        .addMiddleware(_adminAuth())
        .addHandler(router.call);
  }

  // --- middleware ---

  Middleware _logRequests() => (inner) => (req) async {
        final sw = Stopwatch()..start();
        final res = await inner(req);
        stdout.writeln('${req.method} /${req.url.path} -> ${res.statusCode} '
            '(${sw.elapsedMilliseconds}ms)');
        return res;
      };

  Middleware _jsonErrors() => (inner) => (req) async {
        try {
          return await inner(req);
        } on _HttpError catch (e) {
          return _json({'error': e.message}, status: e.status);
        } on FormatException catch (e) {
          return _json({'error': 'malformed request: ${e.message}'}, status: 400);
        } catch (e, st) {
          stderr.writeln('unhandled error on ${req.url}: $e\n$st');
          return _json({'error': 'internal error'}, status: 500);
        }
      };

  /// Default-deny: anything not on the short public allowlist needs an admin
  /// bearer token. Adding a route therefore fails closed rather than open.
  Middleware _adminAuth() => (inner) => (req) {
        if (!_isPublicRoute(req)) {
          final auth = req.headers['authorization'] ?? '';
          final token = auth.startsWith('Bearer ') ? auth.substring(7).trim() : '';
          if (token.isEmpty || !_constantTimeContains(config.adminTokens, token)) {
            throw _HttpError(401, 'admin token required');
          }
        }
        return inner(req);
      };

  static bool _isPublicRoute(Request req) {
    final path = req.url.path; // shelf strips the leading slash
    return switch ((req.method, path)) {
      ('GET', 'health') => true,
      ('POST', 'v1/check') => true,
      ('POST', 'v1/events') => true,
      ('GET', _) when path.startsWith('v1/artifacts/') => true,
      _ => false,
    };
  }


  /// Percent-decodes a path parameter.
  ///
  /// shelf_router hands back the *raw* path segment, so a release version like
  /// `1.0.0+1` arrives as `1.0.0%2B1` when the client encodes it. Decoding here
  /// accepts both forms. (`Uri.decodeComponent` leaves a literal `+` alone —
  /// it is `decodeQueryComponent` that treats `+` as a space.)
  static String _param(String raw) {
    try {
      return Uri.decodeComponent(raw);
    } on ArgumentError {
      return raw;
    }
  }

  // --- handlers ---

  Response _health(Request request) => _json({
        'status': 'ok',
        'apps': store.apps.length,
        'time': DateTime.now().toUtc().toIso8601String(),
      });

  Future<Response> _check(Request request) async {
    final body = await _readJson(request);
    final req = CheckRequest.fromJson(body);

    final app = store.app(req.appId);
    if (app == null) throw _HttpError(404, 'unknown app: ${req.appId}');

    final release = store.release(req.appId, req.releaseVersion);
    if (release == null) {
      // Perfectly normal: the device is on a store build nobody has cut a
      // release record for. Not an error, just nothing to offer.
      return _json({'patchAvailable': false, 'reason': 'no release record'});
    }

    if (req.engineRevision.isNotEmpty &&
        release.engineRevision.isNotEmpty &&
        req.engineRevision != release.engineRevision) {
      return _json({
        'patchAvailable': false,
        'reason': 'engine revision mismatch',
      });
    }

    final patch = store.bestPatchFor(
      appId: req.appId,
      releaseVersion: req.releaseVersion,
      channel: req.channel,
      arch: req.arch,
      deviceId: req.deviceId,
      currentPatchNumber: req.currentPatchNumber,
    );
    if (patch == null) return _json({'patchAvailable': false});

    final artifact = patch.artifacts[req.arch]!;
    final manifest = artifact.manifest;

    // A device whose baseline does not match the release baseline cannot apply a
    // delta. Rather than hand it a patch that will fail verification, say no.
    if (req.baseSha256.isNotEmpty &&
        manifest.artifactType == ArtifactType.delta &&
        req.baseSha256 != manifest.baseSha256) {
      return _json({
        'patchAvailable': false,
        'reason': 'device baseline does not match release baseline',
      });
    }

    return _json({
      'patchAvailable': true,
      ...SignedManifest(
        manifestJson: artifact.manifestJson,
        signatureBase64: artifact.signatureBase64,
        artifactUrl: '${config.publicBaseUrl}/v1/artifacts/${artifact.artifactId}',
      ).toJson(),
    });
  }

  Future<Response> _events(Request request) async {
    final body = await _readJson(request);
    final appId = body['appId'] as String? ?? '';
    final releaseVersion = body['releaseVersion'] as String? ?? '';
    final patchNumber = (body['patchNumber'] as num?)?.toInt() ?? 0;
    if (appId.isEmpty || releaseVersion.isEmpty || patchNumber <= 0) {
      throw _HttpError(400, 'appId, releaseVersion and patchNumber are required');
    }
    final event = PatchEvent.parse(body['event'] as String? ?? '');

    final halted = store.recordEvent(
      appId: appId,
      releaseVersion: releaseVersion,
      patchNumber: patchNumber,
      event: event,
      minSample: config.autoHaltMinSample,
      failureThreshold: config.autoHaltFailureRate,
    );
    if (halted) {
      stderr.writeln('AUTO-HALT $appId $releaseVersion patch $patchNumber');
    }
    return _json({'ok': true, 'halted': halted});
  }

  Future<Response> _downloadArtifact(Request request, String id) async {
    if (!_isSha256(id)) throw _HttpError(400, 'bad artifact id');
    final size = await artifacts.sizeOf(id);
    if (size == null) throw _HttpError(404, 'artifact not found');
    return Response.ok(
      artifacts.read(id),
      headers: {
        'content-type': 'application/octet-stream',
        'content-length': '$size',
        'etag': '"$id"',
        // Content-addressed, so it can be cached forever.
        'cache-control': 'public, max-age=31536000, immutable',
      },
    );
  }

  Future<Response> _uploadArtifact(Request request, String id) async {
    if (!_isSha256(id)) throw _HttpError(400, 'bad artifact id');
    if (await artifacts.exists(id)) {
      return _json({'artifactId': id, 'deduplicated': true});
    }
    final bytes = await _readBody(request, config.maxUploadBytes);
    try {
      await artifacts.put(id, bytes);
    } on ArtifactHashMismatch catch (e) {
      throw _HttpError(400, e.toString());
    }
    return _json({'artifactId': id, 'size': bytes.length, 'deduplicated': false});
  }

  Response _listApps(Request request) =>
      _json({'apps': store.apps.map((a) => a.toJson()).toList()});

  Future<Response> _createApp(Request request) async {
    final body = await _readJson(request);
    final id = body['id'] as String? ?? '';
    if (id.isEmpty) throw _HttpError(400, 'id is required');
    store.upsertApp(AppRecord(
      id: id,
      name: body['name'] as String? ?? id,
      publicKeySpkiBase64: body['publicKeySpkiBase64'] as String? ?? '',
    ));
    await store.flush();
    return _json({'ok': true, 'app': store.app(id)!.toJson()});
  }

  Response _listReleases(Request request, String appId) => _json({
        'releases': store.releases(_param(appId)).map((r) => r.toJson()).toList(),
      });

  Response _getRelease(Request request, String rawAppId, String rawRelease) {
    final appId = _param(rawAppId);
    final release = _param(rawRelease);
    final r = store.release(appId, release);
    if (r == null) throw _HttpError(404, 'unknown release');
    return _json({
      'release': r.toJson(),
      'patches': store.patches(appId, release).map((p) => {
            ...p.toJson(),
            'stats': store.statsFor(appId, release, p.number).toJson(),
          }).toList(),
    });
  }

  Future<Response> _createRelease(Request request, String rawAppId) async {
    final appId = _param(rawAppId);
    final body = await _readJson(request);
    if (store.app(appId) == null) throw _HttpError(404, 'unknown app: $appId');

    final releaseVersion = body['releaseVersion'] as String? ?? '';
    if (releaseVersion.isEmpty) throw _HttpError(400, 'releaseVersion is required');

    final baselines = <String, BaselineRecord>{};
    for (final entry in (body['baselines'] as Map<String, dynamic>? ?? {}).entries) {
      final b = BaselineRecord.fromJson(entry.value as Map<String, dynamic>);
      if (!await artifacts.exists(b.artifactId)) {
        throw _HttpError(400, 'baseline artifact ${b.artifactId} was not uploaded');
      }
      baselines[entry.key] = b;
    }
    if (baselines.isEmpty) throw _HttpError(400, 'at least one baseline is required');

    final existing = store.release(appId, releaseVersion);
    if (existing != null && existing.engineRevision != (body['engineRevision'] ?? '')) {
      throw _HttpError(
        409,
        'release $releaseVersion already exists with a different engine revision; '
        'bump your version code instead of re-cutting a shipped release',
      );
    }

    // Replacing the baseline of an existing release is almost always a mistake:
    // every device that installed the old build would be refused future patches,
    // because a delta is pinned to the exact baseline it was diffed against. The
    // usual cause is re-running `release` over a build directory that already
    // contains a patched build.
    if (existing != null && body['force'] != true) {
      final changed = <String>[];
      for (final entry in baselines.entries) {
        final before = existing.baselines[entry.key];
        if (before != null && before.sha256 != entry.value.sha256) {
          changed.add(entry.key);
        }
      }
      if (changed.isNotEmpty) {
        throw _HttpError(
          409,
          'release $releaseVersion already exists with a different libapp.so '
          '(${changed.join(', ')}). Devices that installed the old build would be '
          'refused every future patch. Bump your version code, or pass force if '
          'that build never reached a device.',
        );
      }
    }

    store.upsertRelease(ReleaseRecord(
      appId: appId,
      releaseVersion: releaseVersion,
      engineRevision: body['engineRevision'] as String? ?? '',
      flutterVersion: body['flutterVersion'] as String? ?? '',
      nativeFingerprint: body['nativeFingerprint'] as String? ?? '',
      nativeFingerprintArtifactId:
          body['nativeFingerprintArtifactId'] as String? ?? '',
      createdAt: DateTime.now().toUtc(),
      baselines: baselines,
    ));
    await store.flush();
    return _json({'ok': true, 'release': store.release(appId, releaseVersion)!.toJson()});
  }

  Future<Response> _downloadBaseline(
    Request request,
    String rawAppId,
    String rawRelease,
    String arch,
  ) async {
    final r = store.release(_param(rawAppId), _param(rawRelease));
    if (r == null) throw _HttpError(404, 'unknown release');
    final b = r.baselines[arch];
    if (b == null) throw _HttpError(404, 'no baseline for $arch');
    final size = await artifacts.sizeOf(b.artifactId);
    if (size == null) throw _HttpError(410, 'baseline artifact was garbage collected');
    return Response.ok(
      artifacts.read(b.artifactId),
      headers: {
        'content-type': 'application/octet-stream',
        'content-length': '$size',
        'x-flick-sha256': b.sha256,
      },
    );
  }

  Response _listPatches(Request request, String rawAppId, String rawRelease) {
    final appId = _param(rawAppId);
    final release = _param(rawRelease);
    return _json({
      'patches': store.patches(appId, release).map((p) => {
            ...p.toJson(),
            'stats': store.statsFor(appId, release, p.number).toJson(),
          }).toList(),
    });
  }

  Future<Response> _createPatch(
      Request request, String rawAppId, String rawRelease) async {
    final appId = _param(rawAppId);
    final release = _param(rawRelease);
    final body = await _readJson(request);
    final rel = store.release(appId, release);
    if (rel == null) throw _HttpError(404, 'unknown release: $release');

    final artifactsIn = body['artifacts'] as Map<String, dynamic>? ?? {};
    if (artifactsIn.isEmpty) throw _HttpError(400, 'at least one artifact is required');

    final parsed = <String, PatchArtifact>{};
    for (final entry in artifactsIn.entries) {
      final a = PatchArtifact.fromJson(entry.value as Map<String, dynamic>);
      if (!await artifacts.exists(a.artifactId)) {
        throw _HttpError(400, 'artifact ${a.artifactId} was not uploaded');
      }
      final m = a.manifest;
      if (m.appId != appId || m.releaseVersion != release || m.arch != entry.key) {
        throw _HttpError(400, 'signed manifest for ${entry.key} does not match its slot');
      }
      if (m.engineRevision != rel.engineRevision) {
        throw _HttpError(
          400,
          'patch was built against engine ${m.engineRevision} but release '
          '$release is engine ${rel.engineRevision}',
        );
      }
      parsed[entry.key] = a;
    }

    final number = (body['number'] as num?)?.toInt() ??
        store.nextPatchNumber(appId, release);
    for (final a in parsed.values) {
      if (a.manifest.patchNumber != number) {
        throw _HttpError(400, 'manifest patch number does not match $number');
      }
    }
    if (store.patch(appId, release, number) != null) {
      throw _HttpError(409, 'patch $number already exists for $release');
    }

    store.upsertPatch(PatchRecord(
      appId: appId,
      releaseVersion: release,
      number: number,
      createdAt: DateTime.now().toUtc(),
      notes: body['notes'] as String? ?? '',
      artifacts: parsed,
      channel: body['channel'] as String? ?? 'stable',
      // Uploaded is not the same as live. Promote explicitly.
      rolloutPercent: (body['rolloutPercent'] as num?)?.toInt() ?? 0,
    ));
    await store.flush();
    return _json({
      'ok': true,
      'patch': store.patch(appId, release, number)!.toJson(),
    });
  }

  Future<Response> _setRollout(
    Request request,
    String rawAppId,
    String rawRelease,
    String number,
  ) async {
    final appId = _param(rawAppId);
    final release = _param(rawRelease);
    final n = int.tryParse(number);
    if (n == null) throw _HttpError(400, 'bad patch number');
    final p = store.patch(appId, release, n);
    if (p == null) throw _HttpError(404, 'unknown patch');

    final body = await _readJson(request);
    if (body.containsKey('rolloutPercent')) {
      final pct = (body['rolloutPercent'] as num).toInt();
      if (pct < 0 || pct > 100) throw _HttpError(400, 'rolloutPercent must be 0..100');
      p.rolloutPercent = pct;
    }
    if (body.containsKey('channel')) p.channel = body['channel'] as String;
    if (body.containsKey('halted')) {
      p.halted = body['halted'] as bool;
      p.haltReason = p.halted ? (body['haltReason'] as String? ?? 'halted manually') : '';
    }
    store.upsertPatch(p);
    await store.flush();
    return _json({'ok': true, 'patch': p.toJson()});
  }

  Future<Response> _gc(Request request) async {
    final live = <String>{};
    for (final app in store.apps) {
      for (final r in store.releases(app.id)) {
        if (r.nativeFingerprintArtifactId.isNotEmpty) {
          live.add(r.nativeFingerprintArtifactId);
        }
        for (final b in r.baselines.values) {
          live.add(b.artifactId);
        }
        for (final p in store.patches(app.id, r.releaseVersion)) {
          for (final a in p.artifacts.values) {
            live.add(a.artifactId);
          }
        }
      }
    }
    final removed = await artifacts.sweep(live);
    return _json({'ok': true, 'removed': removed, 'live': live.length});
  }

  // --- helpers ---

  Future<Map<String, dynamic>> _readJson(Request request) async {
    final bytes = await _readBody(request, 4 * 1024 * 1024);
    if (bytes.isEmpty) throw _HttpError(400, 'empty body');
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) throw _HttpError(400, 'expected a JSON object');
    return decoded;
  }

  Future<Uint8List> _readBody(Request request, int limit) async {
    final declared = request.contentLength;
    if (declared != null && declared > limit) {
      throw _HttpError(413, 'body exceeds $limit bytes');
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request.read()) {
      builder.add(chunk);
      if (builder.length > limit) throw _HttpError(413, 'body exceeds $limit bytes');
    }
    return builder.takeBytes();
  }
}

Response _json(Object? body, {int status = 200}) => Response(
      status,
      body: jsonEncode(body),
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

bool _isSha256(String v) => RegExp(r'^[0-9a-f]{64}$').hasMatch(v);

bool _constantTimeContains(Set<String> tokens, String candidate) {
  var matched = false;
  for (final t in tokens) {
    if (_constantTimeEquals(t, candidate)) matched = true;
  }
  return matched;
}

bool _constantTimeEquals(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

class _HttpError implements Exception {
  _HttpError(this.status, this.message);

  final int status;
  final String message;
}
