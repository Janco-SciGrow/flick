import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flick_protocol/flick_protocol.dart';
import 'package:flick_server/src/api.dart';
import 'package:flick_server/src/artifacts.dart';
import 'package:flick_server/src/config.dart';
import 'package:flick_server/src/store.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

const _appId = 'com.example.demo';
const _release = '1.4.0+42';
const _arch = 'arm64-v8a';
const _engine = '11d79658c444477b06513d32b52c8c4ccb7276b0';
const _token = 'test-admin-token';

/// Stands in for a real `libapp.so`. The delta codec does not care that these
/// are not real ARM instructions; what matters is that a small edit produces a
/// small delta and reconstructs byte-for-byte.
Uint8List _snapshot(int size, int seed) {
  final rnd = Random(seed);
  return Uint8List.fromList(List.generate(size, (_) => rnd.nextInt(256)));
}

void main() {
  late Directory tempDir;
  late HttpServer server;
  late MetadataStore store;
  late String baseUrl;
  late FlickKeyPair keys;
  late http.Client client;

  setUp(() async {
    client = http.Client();
    tempDir = await Directory.systemTemp.createTemp('flick-test');

    // The signed manifest carries no URL, but the response does, and the test
    // asserts on it — so the port has to be known before the config is built.
    final probe = await ServerSocket.bind('localhost', 0);
    final port = probe.port;
    await probe.close();
    baseUrl = 'http://localhost:$port';

    final config = ServerConfig(
      host: 'localhost',
      port: port,
      dataDir: tempDir,
      publicBaseUrl: baseUrl,
      adminTokens: {_token},
      maxUploadBytes: 64 * 1024 * 1024,
      // Small sample so the auto-halt path is reachable in a test.
      autoHaltMinSample: 4,
      autoHaltFailureRate: 0.5,
    );
    store = await MetadataStore.open(tempDir);
    final artifacts = ArtifactStore(config.artifactDir);
    await artifacts.init();

    server = await shelf_io.serve(
      FlickApi(config: config, store: store, artifacts: artifacts).handler,
      'localhost',
      port,
    );
    keys = generateKeyPair();
  });

  tearDown(() async {
    client.close();
    await server.close(force: true);
    await store.close();

    // Windows can hold the artifact file open for a moment after a streamed
    // download completes, so retry rather than failing an otherwise-green test.
    for (var attempt = 0; attempt < 10; attempt++) {
      try {
        await tempDir.delete(recursive: true);
        return;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  Map<String, String> adminHeaders() => {
        'authorization': 'Bearer $_token',
        'content-type': 'application/json',
      };

  Future<void> createApp() async {
    final res = await client.post(
      Uri.parse('$baseUrl/v1/apps'),
      headers: adminHeaders(),
      body: jsonEncode({
        'id': _appId,
        'name': 'Demo',
        'publicKeySpkiBase64': keys.publicKeySpkiBase64,
      }),
    );
    expect(res.statusCode, 200, reason: res.body);
  }

  Future<void> uploadArtifact(Uint8List bytes) async {
    final id = sha256.convert(bytes).toString();
    final res = await client.put(
      Uri.parse('$baseUrl/v1/artifacts/$id'),
      headers: {'authorization': 'Bearer $_token'},
      body: bytes,
    );
    expect(res.statusCode, 200, reason: res.body);
  }

  Future<void> createRelease(Uint8List baseline) async {
    await uploadArtifact(baseline);
    final id = sha256.convert(baseline).toString();
    final res = await client.post(
      Uri.parse('$baseUrl/v1/apps/$_appId/releases'),
      headers: adminHeaders(),
      body: jsonEncode({
        'releaseVersion': _release,
        'engineRevision': _engine,
        'flutterVersion': '3.47.1',
        'nativeFingerprint': 'fingerprint-a',
        'baselines': {
          _arch: {
            'arch': _arch,
            'sha256': id,
            'size': baseline.length,
            'artifactId': id,
          }
        },
      }),
    );
    expect(res.statusCode, 200, reason: res.body);
  }

  /// Mirrors exactly what `flick patch` does, including signing on the client
  /// side so the server never sees the private key.
  Future<int> publishPatch({
    required Uint8List base,
    required Uint8List target,
    required int number,
    int rollout = 0,
    String channel = 'stable',
  }) async {
    final delta = createDelta(base: base, target: target);
    final manifest = PatchManifest(
      appId: _appId,
      arch: _arch,
      releaseVersion: _release,
      patchNumber: number,
      artifactType: ArtifactType.delta,
      artifactSize: delta.bytes.length,
      artifactSha256: sha256.convert(delta.bytes).toString(),
      baseSha256: sha256.convert(base).toString(),
      resultSha256: sha256.convert(target).toString(),
      engineRevision: _engine,
      issuedAt: DateTime.now().toUtc(),
    );
    final manifestJson = jsonEncode(manifest.toJson());
    final signature = signBytes(
      privateKeyHex: keys.privateKeyHex,
      message: Uint8List.fromList(utf8.encode(manifestJson)),
    );

    await uploadArtifact(delta.bytes);

    final res = await client.post(
      Uri.parse('$baseUrl/v1/apps/$_appId/releases/$_release/patches'),
      headers: adminHeaders(),
      body: jsonEncode({
        'number': number,
        'channel': channel,
        'rolloutPercent': rollout,
        'artifacts': {
          _arch: {
            'arch': _arch,
            'artifactId': manifest.artifactSha256,
            'manifestJson': manifestJson,
            'signatureBase64': base64.encode(signature),
          }
        },
      }),
    );
    expect(res.statusCode, 200, reason: res.body);
    return number;
  }

  Future<Map<String, dynamic>> check({
    required String deviceId,
    required Uint8List base,
    int currentPatch = 0,
    String channel = 'stable',
  }) async {
    final res = await client.post(
      Uri.parse('$baseUrl/v1/check'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode(CheckRequest(
        appId: _appId,
        arch: _arch,
        releaseVersion: _release,
        currentPatchNumber: currentPatch,
        channel: channel,
        deviceId: deviceId,
        baseSha256: sha256.convert(base).toString(),
        engineRevision: '',
      ).toJson()),
    );
    expect(res.statusCode, 200, reason: res.body);
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> report(String event, int patchNumber) async {
    final res = await client.post(
      Uri.parse('$baseUrl/v1/events'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'appId': _appId,
        'releaseVersion': _release,
        'patchNumber': patchNumber,
        'arch': _arch,
        'event': event,
      }),
    );
    expect(res.statusCode, 200, reason: res.body);
  }

  test('a device downloads, verifies and reconstructs a patched snapshot',
      () async {
    final base = _snapshot(1024 * 1024, 1);
    final target = Uint8List.fromList(base);
    for (var i = 0; i < 2000; i++) {
      target[500000 + i] = (target[500000 + i] + 7) & 0xff;
    }

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: target, number: 1, rollout: 100);

    final response = await check(deviceId: 'device-a', base: base);
    expect(response['patchAvailable'], isTrue, reason: response.toString());

    // --- everything below is what the Kotlin updater does on-device ---

    final manifestJson = response['manifest'] as String;
    final signature = response['signature'] as String;

    expect(
      verifyBytes(
        publicKeySpkiBase64: keys.publicKeySpkiBase64,
        message: Uint8List.fromList(utf8.encode(manifestJson)),
        derSignature: base64.decode(signature),
      ),
      isTrue,
      reason: 'the app must be able to verify the manifest with its baked-in key',
    );

    final manifest =
        PatchManifest.fromJson(jsonDecode(manifestJson) as Map<String, dynamic>);
    expect(manifest.appId, _appId);
    expect(manifest.arch, _arch);
    expect(manifest.releaseVersion, _release);
    expect(manifest.baseSha256, sha256.convert(base).toString());

    final artifact =
        await client.get(Uri.parse(response['artifactUrl'] as String));
    expect(artifact.statusCode, 200);
    expect(artifact.bodyBytes.length, manifest.artifactSize);
    expect(sha256.convert(artifact.bodyBytes).toString(), manifest.artifactSha256);

    final rebuilt = applyDelta(base: base, delta: artifact.bodyBytes);
    expect(sha256.convert(rebuilt).toString(), manifest.resultSha256);
    expect(rebuilt, equals(target),
        reason: 'the device must end up with a byte-identical snapshot');
  });

  test('a tampered manifest fails verification', () async {
    final base = _snapshot(200 * 1024, 2);
    final target = Uint8List.fromList(base)..[100] = 0xaa;

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: target, number: 1, rollout: 100);

    final response = await check(deviceId: 'device-a', base: base);
    final manifestJson = response['manifest'] as String;
    final tampered = manifestJson.replaceFirst(
      '"artifactSha256":"',
      '"artifactSha256":"0',
    );

    expect(
      verifyBytes(
        publicKeySpkiBase64: keys.publicKeySpkiBase64,
        message: Uint8List.fromList(utf8.encode(tampered)),
        derSignature: base64.decode(response['signature'] as String),
      ),
      isFalse,
    );
  });

  test('a patch signed by a different key is rejected', () async {
    final base = _snapshot(200 * 1024, 3);
    final target = Uint8List.fromList(base)..[10] = 0xbb;

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: target, number: 1, rollout: 100);

    final response = await check(deviceId: 'device-a', base: base);
    final attacker = generateKeyPair();

    expect(
      verifyBytes(
        publicKeySpkiBase64: attacker.publicKeySpkiBase64,
        message: Uint8List.fromList(utf8.encode(response['manifest'] as String)),
        derSignature: base64.decode(response['signature'] as String),
      ),
      isFalse,
      reason: 'a compromised server must not be able to push code',
    );
  });

  test('rollout gating: 0% serves nobody, promotion serves everybody', () async {
    final base = _snapshot(100 * 1024, 4);
    final target = Uint8List.fromList(base)..[50] = 0xcc;

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: target, number: 1, rollout: 0);

    expect((await check(deviceId: 'd1', base: base))['patchAvailable'], isFalse,
        reason: 'uploading a patch must not start serving it');

    final promote = await client.post(
      Uri.parse('$baseUrl/v1/apps/$_appId/releases/$_release/patches/1/rollout'),
      headers: adminHeaders(),
      body: jsonEncode({'rolloutPercent': 100}),
    );
    expect(promote.statusCode, 200, reason: promote.body);

    expect((await check(deviceId: 'd1', base: base))['patchAvailable'], isTrue);
  });

  test('a partial rollout serves a stable subset of devices', () async {
    final base = _snapshot(100 * 1024, 5);
    final target = Uint8List.fromList(base)..[50] = 0xdd;

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: target, number: 1, rollout: 25);

    var served = 0;
    for (var i = 0; i < 200; i++) {
      final r = await check(deviceId: 'device-$i', base: base);
      if (r['patchAvailable'] == true) served++;
    }
    expect(served, inInclusiveRange(30, 70), reason: 'roughly 25% of 200');

    // Same device, same answer.
    final first = await check(deviceId: 'device-7', base: base);
    final second = await check(deviceId: 'device-7', base: base);
    expect(first['patchAvailable'], second['patchAvailable']);
  });

  test('a device already on the latest patch is told it is up to date', () async {
    final base = _snapshot(100 * 1024, 6);
    final target = Uint8List.fromList(base)..[50] = 0xee;

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: target, number: 1, rollout: 100);

    expect(
      (await check(deviceId: 'd1', base: base, currentPatch: 1))['patchAvailable'],
      isFalse,
    );
  });

  test('a device with a different baseline is not offered a delta', () async {
    final base = _snapshot(100 * 1024, 7);
    final target = Uint8List.fromList(base)..[50] = 0xff;

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: target, number: 1, rollout: 100);

    // Simulates a device running a different store build than the release record.
    final otherBase = _snapshot(100 * 1024, 8);
    final r = await check(deviceId: 'd1', base: otherBase);
    expect(r['patchAvailable'], isFalse);
    expect(r['reason'], contains('baseline'));
  });

  test('repeated boot failures auto-halt the patch and fall back', () async {
    final base = _snapshot(100 * 1024, 9);
    final target = Uint8List.fromList(base)..[50] = 0x11;

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: target, number: 1, rollout: 100);

    expect((await check(deviceId: 'd1', base: base))['patchAvailable'], isTrue);

    for (var i = 0; i < 5; i++) {
      await report('bootFailed', 1);
    }

    expect(
      (await check(deviceId: 'd1', base: base))['patchAvailable'],
      isFalse,
      reason: 'a patch that keeps failing to boot must stop being served',
    );
    expect(store.patch(_appId, _release, 1)!.halted, isTrue);
    expect(store.patch(_appId, _release, 1)!.haltReason, contains('boots failed'));
  });

  test('halting the newest patch falls back to the previous one, not to stock',
      () async {
    final base = _snapshot(300 * 1024, 10);
    final v1 = Uint8List.fromList(base)..[100] = 0x22;
    final v2 = Uint8List.fromList(base)..[200] = 0x33;

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: v1, number: 1, rollout: 100);
    await publishPatch(base: base, target: v2, number: 2, rollout: 100);

    var r = await check(deviceId: 'd1', base: base);
    var manifest = PatchManifest.fromJson(
        jsonDecode(r['manifest'] as String) as Map<String, dynamic>);
    expect(manifest.patchNumber, 2);

    final halt = await client.post(
      Uri.parse('$baseUrl/v1/apps/$_appId/releases/$_release/patches/2/rollout'),
      headers: adminHeaders(),
      body: jsonEncode({'halted': true, 'haltReason': 'manual'}),
    );
    expect(halt.statusCode, 200);

    r = await check(deviceId: 'd1', base: base);
    expect(r['patchAvailable'], isTrue);
    manifest = PatchManifest.fromJson(
        jsonDecode(r['manifest'] as String) as Map<String, dynamic>);
    expect(manifest.patchNumber, 1,
        reason: 'devices should land on the last known-good patch');
  });

  test('patches are cumulative: patch 1 to patch 3 is one download', () async {
    final base = _snapshot(400 * 1024, 11);
    final v3 = Uint8List.fromList(base)..[300] = 0x44;

    await createApp();
    await createRelease(base);
    await publishPatch(base: base, target: v3, number: 3, rollout: 100);

    final r = await check(deviceId: 'd1', base: base, currentPatch: 1);
    final manifest = PatchManifest.fromJson(
        jsonDecode(r['manifest'] as String) as Map<String, dynamic>);
    expect(manifest.patchNumber, 3);
    expect(manifest.baseSha256, sha256.convert(base).toString(),
        reason: 'deltas are against the release baseline, never the prior patch');

    final artifact = await client.get(Uri.parse(r['artifactUrl'] as String));
    expect(applyDelta(base: base, delta: artifact.bodyBytes), equals(v3));
  });

  test('release versions work percent-encoded in the path', () async {
    // Regression: the CLI builds URLs with Uri.encodeComponent, so `1.4.0+42`
    // travels as `1.4.0%2B42`. shelf_router does not decode path parameters, so
    // the server has to. Every admin route took a 404 before this was fixed.
    final base = _snapshot(100 * 1024, 20);
    final target = Uint8List.fromList(base)..[10] = 0x88;

    await createApp();
    await createRelease(base);

    final encoded = Uri.encodeComponent(_release);
    expect(encoded, contains('%2B'), reason: 'the + must actually be encoded');

    final get = await client.get(
      Uri.parse('$baseUrl/v1/apps/$_appId/releases/$encoded'),
      headers: adminHeaders(),
    );
    expect(get.statusCode, 200, reason: get.body);

    final baseline = await client.get(
      Uri.parse('$baseUrl/v1/apps/$_appId/releases/$encoded/baseline/$_arch'),
      headers: adminHeaders(),
    );
    expect(baseline.statusCode, 200);
    expect(baseline.bodyBytes, equals(base));

    await publishPatch(base: base, target: target, number: 1, rollout: 100);

    final rollout = await client.post(
      Uri.parse('$baseUrl/v1/apps/$_appId/releases/$encoded/patches/1/rollout'),
      headers: adminHeaders(),
      body: jsonEncode({'rolloutPercent': 50}),
    );
    expect(rollout.statusCode, 200, reason: rollout.body);

    final patches = await client.get(
      Uri.parse('$baseUrl/v1/apps/$_appId/releases/$encoded/patches'),
      headers: adminHeaders(),
    );
    expect(patches.statusCode, 200);
    expect((jsonDecode(patches.body) as Map<String, dynamic>)['patches'], hasLength(1));
  });

  test('re-cutting a release with a different baseline is refused', () async {
    // The usual cause is re-running `flick release` over a build directory that
    // already holds a patched build. Silently accepting it would strand every
    // device on the old build: their baseline would no longer match any patch.
    final base = _snapshot(100 * 1024, 30);
    await createApp();
    await createRelease(base);

    Future<http.Response> recut(Uint8List baseline, {bool force = false}) async {
      await uploadArtifact(baseline);
      final id = sha256.convert(baseline).toString();
      return client.post(
        Uri.parse('$baseUrl/v1/apps/$_appId/releases'),
        headers: adminHeaders(),
        body: jsonEncode({
          'releaseVersion': _release,
          'engineRevision': _engine,
          'flutterVersion': '3.47.1',
          'nativeFingerprint': 'fingerprint-b',
          if (force) 'force': true,
          'baselines': {
            _arch: {
              'arch': _arch,
              'sha256': id,
              'size': baseline.length,
              'artifactId': id,
            }
          },
        }),
      );
    }

    // Re-cutting the identical build is fine — retries must stay safe.
    expect((await recut(base)).statusCode, 200);

    final different = _snapshot(100 * 1024, 31);
    final refused = await recut(different);
    expect(refused.statusCode, 409, reason: refused.body);
    expect(refused.body, contains('different libapp.so'));

    // The stored baseline must be untouched by the refused attempt.
    expect(
      store.release(_appId, _release)!.baselines[_arch]!.sha256,
      sha256.convert(base).toString(),
    );

    expect((await recut(different, force: true)).statusCode, 200);
    expect(
      store.release(_appId, _release)!.baselines[_arch]!.sha256,
      sha256.convert(different).toString(),
    );
  });

  test('admin routes reject missing and wrong tokens', () async {
    await createApp();

    final noToken = await client.get(Uri.parse('$baseUrl/v1/apps'));
    expect(noToken.statusCode, 401);

    final badToken = await client.get(
      Uri.parse('$baseUrl/v1/apps'),
      headers: {'authorization': 'Bearer nope'},
    );
    expect(badToken.statusCode, 401);

    final good = await client.get(
      Uri.parse('$baseUrl/v1/apps'),
      headers: adminHeaders(),
    );
    expect(good.statusCode, 200);
  });

  test('the server refuses an artifact whose bytes do not match its address',
      () async {
    final bytes = _snapshot(1000, 12);
    final wrongId = sha256.convert(_snapshot(1000, 13)).toString();
    final res = await client.put(
      Uri.parse('$baseUrl/v1/artifacts/$wrongId'),
      headers: {'authorization': 'Bearer $_token'},
      body: bytes,
    );
    expect(res.statusCode, 400);
  });

  test('a patch built against a different engine is rejected at upload',
      () async {
    final base = _snapshot(100 * 1024, 14);
    final target = Uint8List.fromList(base)..[50] = 0x55;

    await createApp();
    await createRelease(base);

    final delta = createDelta(base: base, target: target);
    final manifest = PatchManifest(
      appId: _appId,
      arch: _arch,
      releaseVersion: _release,
      patchNumber: 1,
      artifactType: ArtifactType.delta,
      artifactSize: delta.bytes.length,
      artifactSha256: sha256.convert(delta.bytes).toString(),
      baseSha256: sha256.convert(base).toString(),
      resultSha256: sha256.convert(target).toString(),
      engineRevision: 'a-totally-different-engine',
      issuedAt: DateTime.now().toUtc(),
    );
    final manifestJson = jsonEncode(manifest.toJson());
    await uploadArtifact(delta.bytes);

    final res = await client.post(
      Uri.parse('$baseUrl/v1/apps/$_appId/releases/$_release/patches'),
      headers: adminHeaders(),
      body: jsonEncode({
        'number': 1,
        'channel': 'stable',
        'rolloutPercent': 100,
        'artifacts': {
          _arch: {
            'arch': _arch,
            'artifactId': manifest.artifactSha256,
            'manifestJson': manifestJson,
            'signatureBase64': base64.encode(signBytes(
              privateKeyHex: keys.privateKeyHex,
              message: Uint8List.fromList(utf8.encode(manifestJson)),
            )),
          }
        },
      }),
    );
    expect(res.statusCode, 400, reason: res.body);
    expect(res.body, contains('engine'));
  });

  test('beta and stable channels are served independently', () async {
    final base = _snapshot(200 * 1024, 15);
    final stable = Uint8List.fromList(base)..[10] = 0x66;
    final beta = Uint8List.fromList(base)..[20] = 0x77;

    await createApp();
    await createRelease(base);
    await publishPatch(
        base: base, target: stable, number: 1, rollout: 100, channel: 'stable');
    await publishPatch(
        base: base, target: beta, number: 2, rollout: 100, channel: 'beta');

    final onStable = await check(deviceId: 'd1', base: base, channel: 'stable');
    final stableManifest = PatchManifest.fromJson(
        jsonDecode(onStable['manifest'] as String) as Map<String, dynamic>);
    expect(stableManifest.patchNumber, 1,
        reason: 'a stable device must not be given the beta patch');

    final onBeta = await check(deviceId: 'd1', base: base, channel: 'beta');
    final betaManifest = PatchManifest.fromJson(
        jsonDecode(onBeta['manifest'] as String) as Map<String, dynamic>);
    expect(betaManifest.patchNumber, 2);
  });
}
