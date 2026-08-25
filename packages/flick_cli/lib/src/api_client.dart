import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'flutter_env.dart';

/// Thin authenticated client for the Flick admin API.
class FlickApiClient {
  FlickApiClient({required String baseUrl, required this.adminToken, http.Client? client})
      : baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), ''),
        _client = client ?? http.Client();

  final String baseUrl;
  final String adminToken;
  final http.Client _client;

  Map<String, String> get _headers => {
        'authorization': 'Bearer $adminToken',
        'content-type': 'application/json',
      };

  void close() => _client.close();

  Future<Map<String, dynamic>> _decode(http.Response res, String what) async {
    if (res.statusCode >= 400) {
      String detail;
      try {
        detail = (jsonDecode(res.body) as Map<String, dynamic>)['error'] as String;
      } catch (_) {
        detail = res.body.isEmpty ? '(no body)' : res.body;
      }
      throw FlickCliException('$what failed (HTTP ${res.statusCode}): $detail');
    }
    if (res.body.isEmpty) return {};
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> createApp({
    required String id,
    required String name,
    required String publicKeySpkiBase64,
  }) async {
    final res = await _client.post(
      Uri.parse('$baseUrl/v1/apps'),
      headers: _headers,
      body: jsonEncode({
        'id': id,
        'name': name,
        'publicKeySpkiBase64': publicKeySpkiBase64,
      }),
    );
    return _decode(res, 'create app');
  }

  Future<Map<String, dynamic>> listApps() async =>
      _decode(await _client.get(Uri.parse('$baseUrl/v1/apps'), headers: _headers),
          'list apps');

  /// Uploads a blob under its own sha256. Idempotent: re-uploading an existing
  /// artifact is a cheap no-op, which makes retrying a half-finished release safe.
  Future<Map<String, dynamic>> uploadArtifact(String sha256Hex, Uint8List bytes) async {
    final res = await _client.put(
      Uri.parse('$baseUrl/v1/artifacts/$sha256Hex'),
      headers: {
        'authorization': 'Bearer $adminToken',
        'content-type': 'application/octet-stream',
      },
      body: bytes,
    );
    return _decode(res, 'upload artifact');
  }

  Future<Map<String, dynamic>> createRelease({
    required String appId,
    required String releaseVersion,
    required String engineRevision,
    required String flutterVersion,
    required String nativeFingerprint,
    required String nativeFingerprintArtifactId,
    required Map<String, dynamic> baselines,
    bool force = false,
  }) async {
    final res = await _client.post(
      Uri.parse('$baseUrl/v1/apps/${Uri.encodeComponent(appId)}/releases'),
      headers: _headers,
      body: jsonEncode({
        'releaseVersion': releaseVersion,
        'engineRevision': engineRevision,
        'flutterVersion': flutterVersion,
        'nativeFingerprint': nativeFingerprint,
        'nativeFingerprintArtifactId': nativeFingerprintArtifactId,
        'baselines': baselines,
        if (force) 'force': true,
      }),
    );
    return _decode(res, 'create release');
  }

  Future<Map<String, dynamic>?> getRelease(String appId, String releaseVersion) async {
    final res = await _client.get(
      Uri.parse('$baseUrl/v1/apps/${Uri.encodeComponent(appId)}'
          '/releases/${Uri.encodeComponent(releaseVersion)}'),
      headers: _headers,
    );
    if (res.statusCode == 404) return null;
    return _decode(res, 'get release');
  }

  /// Pulls the baseline snapshot so a patch can be diffed on any machine, not
  /// only the one that cut the release.
  Future<Uint8List> downloadBaseline({
    required String appId,
    required String releaseVersion,
    required String arch,
  }) async {
    final res = await _client.get(
      Uri.parse('$baseUrl/v1/apps/${Uri.encodeComponent(appId)}'
          '/releases/${Uri.encodeComponent(releaseVersion)}/baseline/$arch'),
      headers: _headers,
    );
    if (res.statusCode >= 400) {
      await _decode(res, 'download baseline');
    }
    return res.bodyBytes;
  }

  /// Performs the same unauthenticated update check a device performs.
  Future<Map<String, dynamic>> check(Map<String, dynamic> request) async {
    final res = await _client.post(
      Uri.parse('$baseUrl/v1/check'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode(request),
    );
    return _decode(res, 'check');
  }

  /// Fetches a raw artifact by content address (public route, no auth needed).
  Future<Uint8List> downloadArtifactBytes(String artifactId) async {
    final res = await _client.get(Uri.parse('$baseUrl/v1/artifacts/$artifactId'));
    if (res.statusCode >= 400) {
      throw FlickCliException('download artifact failed (HTTP ${res.statusCode})');
    }
    return res.bodyBytes;
  }

  Future<Map<String, dynamic>> createPatch({
    required String appId,
    required String releaseVersion,
    required Map<String, dynamic> artifacts,
    required String channel,
    required int rolloutPercent,
    String notes = '',
    int? number,
  }) async {
    final res = await _client.post(
      Uri.parse('$baseUrl/v1/apps/${Uri.encodeComponent(appId)}'
          '/releases/${Uri.encodeComponent(releaseVersion)}/patches'),
      headers: _headers,
      body: jsonEncode({
        'artifacts': artifacts,
        'channel': channel,
        'rolloutPercent': rolloutPercent,
        'notes': notes,
        if (number != null) 'number': number,
      }),
    );
    return _decode(res, 'create patch');
  }

  Future<Map<String, dynamic>> setRollout({
    required String appId,
    required String releaseVersion,
    required int patchNumber,
    int? rolloutPercent,
    String? channel,
    bool? halted,
    String? haltReason,
  }) async {
    final res = await _client.post(
      Uri.parse('$baseUrl/v1/apps/${Uri.encodeComponent(appId)}'
          '/releases/${Uri.encodeComponent(releaseVersion)}/patches/$patchNumber/rollout'),
      headers: _headers,
      body: jsonEncode({
        if (rolloutPercent != null) 'rolloutPercent': rolloutPercent,
        if (channel != null) 'channel': channel,
        if (halted != null) 'halted': halted,
        if (haltReason != null) 'haltReason': haltReason,
      }),
    );
    return _decode(res, 'set rollout');
  }

  Future<Map<String, dynamic>> gc() async => _decode(
        await _client.post(Uri.parse('$baseUrl/v1/maintenance/gc'), headers: _headers),
        'garbage collect',
      );
}
