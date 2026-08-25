import 'dart:io';

class ServerConfig {
  const ServerConfig({
    required this.host,
    required this.port,
    required this.dataDir,
    required this.publicBaseUrl,
    required this.adminTokens,
    required this.maxUploadBytes,
    required this.autoHaltMinSample,
    required this.autoHaltFailureRate,
  });

  final String host;
  final int port;
  final Directory dataDir;

  /// External origin the device should download artifacts from. Point this at a
  /// CDN in front of the server; artifact integrity does not depend on it,
  /// because the signed manifest pins the sha256.
  final String publicBaseUrl;

  final Set<String> adminTokens;
  final int maxUploadBytes;

  /// Boots observed before auto-halt can trigger, and the failure rate above
  /// which it does.
  final int autoHaltMinSample;
  final double autoHaltFailureRate;

  Directory get artifactDir => Directory('${dataDir.path}/artifacts');

  static ServerConfig fromEnvironment([Map<String, String>? env]) {
    final e = env ?? Platform.environment;
    final port = int.tryParse(e['FLICK_PORT'] ?? '') ?? 8080;
    final host = e['FLICK_HOST'] ?? '0.0.0.0';
    final dataDir = Directory(e['FLICK_DATA_DIR'] ?? './flick-data');
    final tokens = (e['FLICK_ADMIN_TOKENS'] ?? '')
        .split(',')
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .toSet();

    if (tokens.isEmpty) {
      throw StateError(
        'FLICK_ADMIN_TOKENS is required. Generate one with:\n'
        '  dart run flick_cli:flick token\n'
        'and set it as a comma-separated list of accepted admin tokens.',
      );
    }

    return ServerConfig(
      host: host,
      port: port,
      dataDir: dataDir,
      publicBaseUrl: (e['FLICK_PUBLIC_BASE_URL'] ?? 'http://localhost:$port')
          .replaceAll(RegExp(r'/+$'), ''),
      adminTokens: tokens,
      maxUploadBytes:
          int.tryParse(e['FLICK_MAX_UPLOAD_BYTES'] ?? '') ?? 256 * 1024 * 1024,
      autoHaltMinSample: int.tryParse(e['FLICK_AUTOHALT_MIN_SAMPLE'] ?? '') ?? 25,
      autoHaltFailureRate:
          double.tryParse(e['FLICK_AUTOHALT_FAILURE_RATE'] ?? '') ?? 0.20,
    );
  }
}
