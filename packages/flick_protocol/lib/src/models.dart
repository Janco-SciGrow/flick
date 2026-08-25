import 'dart:convert';

/// Android ABIs Flutter emits a `libapp.so` for. Each gets its own patch,
/// because the AOT snapshot is architecture-specific machine code.
const List<String> kSupportedAbis = <String>[
  'arm64-v8a',
  'armeabi-v7a',
  'x86_64',
];

enum ArtifactType {
  /// An rsync-style delta against the release's baseline `libapp.so`.
  delta,

  /// A gzipped, standalone `libapp.so`. Used when the delta would not be
  /// meaningfully smaller, or when the device reports a missing base.
  full;

  static ArtifactType parse(String v) =>
      ArtifactType.values.firstWhere((e) => e.name == v,
          orElse: () => throw FormatException('unknown artifact type: $v'));
}

/// The signed description of one downloadable patch.
///
/// This is what the updater verifies before it touches the network again: the
/// server may lie about anything, but it cannot produce a manifest that
/// validates against the public key baked into the app.
class PatchManifest {
  const PatchManifest({
    required this.appId,
    required this.arch,
    required this.releaseVersion,
    required this.patchNumber,
    required this.artifactType,
    required this.artifactSize,
    required this.artifactSha256,
    required this.baseSha256,
    required this.resultSha256,
    required this.engineRevision,
    required this.issuedAt,
  });

  final String appId;
  final String arch;

  /// `versionName+versionCode`, e.g. `1.4.2+87`. A patch only ever applies to
  /// the exact store build it was cut against.
  final String releaseVersion;
  final int patchNumber;
  final ArtifactType artifactType;
  final int artifactSize;

  /// Digest of the bytes actually downloaded (the delta, or the gzip blob).
  final String artifactSha256;

  /// Digest of the baseline `libapp.so` shipped inside the APK. The updater
  /// refuses to apply a delta unless the on-device base matches.
  final String baseSha256;

  /// Digest of the reconstructed `libapp.so`. Checked before install.
  final String resultSha256;

  /// Flutter engine revision the patch was compiled against. A snapshot built
  /// by a different engine will be rejected by the Dart VM at load time, so the
  /// updater treats a mismatch as a hard stop.
  final String engineRevision;

  final DateTime issuedAt;

  Map<String, dynamic> toJson() => {
        'appId': appId,
        'arch': arch,
        'releaseVersion': releaseVersion,
        'patchNumber': patchNumber,
        'artifactType': artifactType.name,
        'artifactSize': artifactSize,
        'artifactSha256': artifactSha256,
        'baseSha256': baseSha256,
        'resultSha256': resultSha256,
        'engineRevision': engineRevision,
        'issuedAt': issuedAt.toUtc().toIso8601String(),
      };

  factory PatchManifest.fromJson(Map<String, dynamic> json) => PatchManifest(
        appId: json['appId'] as String,
        arch: json['arch'] as String,
        releaseVersion: json['releaseVersion'] as String,
        patchNumber: json['patchNumber'] as int,
        artifactType: ArtifactType.parse(json['artifactType'] as String),
        artifactSize: json['artifactSize'] as int,
        artifactSha256: json['artifactSha256'] as String,
        baseSha256: json['baseSha256'] as String,
        resultSha256: json['resultSha256'] as String,
        engineRevision: json['engineRevision'] as String,
        issuedAt: DateTime.parse(json['issuedAt'] as String),
      );
}

/// A manifest plus its detached signature.
///
/// The manifest travels as an opaque JSON *string*, not a nested object: the
/// signature covers those exact bytes, so client and server never have to agree
/// on a canonical JSON encoding.
class SignedManifest {
  const SignedManifest({
    required this.manifestJson,
    required this.signatureBase64,
    required this.artifactUrl,
  });

  final String manifestJson;
  final String signatureBase64;

  /// Deliberately *outside* the signature. The download location is the
  /// server's business and may point at a CDN that rotates; its integrity is
  /// covered by `artifactSha256` inside the signed manifest instead. Keeping it
  /// unsigned is what lets the signing key stay on CI and never reach the host.
  final String artifactUrl;

  PatchManifest get manifest =>
      PatchManifest.fromJson(jsonDecode(manifestJson) as Map<String, dynamic>);

  Map<String, dynamic> toJson() => {
        'manifest': manifestJson,
        'signature': signatureBase64,
        'artifactUrl': artifactUrl,
      };

  factory SignedManifest.fromJson(Map<String, dynamic> json) => SignedManifest(
        manifestJson: json['manifest'] as String,
        signatureBase64: json['signature'] as String,
        artifactUrl: json['artifactUrl'] as String,
      );
}

/// What the device sends on every update check.
class CheckRequest {
  const CheckRequest({
    required this.appId,
    required this.arch,
    required this.releaseVersion,
    required this.currentPatchNumber,
    required this.channel,
    required this.deviceId,
    required this.baseSha256,
    required this.engineRevision,
  });

  final String appId;
  final String arch;
  final String releaseVersion;

  /// 0 when the device is running the store build unpatched.
  final int currentPatchNumber;
  final String channel;

  /// Random per-install UUID. Used only for sticky rollout bucketing — never an
  /// advertising ID or anything that identifies a person.
  final String deviceId;
  final String baseSha256;
  final String engineRevision;

  Map<String, dynamic> toJson() => {
        'appId': appId,
        'arch': arch,
        'releaseVersion': releaseVersion,
        'currentPatchNumber': currentPatchNumber,
        'channel': channel,
        'deviceId': deviceId,
        'baseSha256': baseSha256,
        'engineRevision': engineRevision,
      };

  factory CheckRequest.fromJson(Map<String, dynamic> json) => CheckRequest(
        appId: json['appId'] as String,
        arch: json['arch'] as String,
        releaseVersion: json['releaseVersion'] as String,
        currentPatchNumber: (json['currentPatchNumber'] as num?)?.toInt() ?? 0,
        channel: json['channel'] as String? ?? 'stable',
        deviceId: json['deviceId'] as String? ?? '',
        baseSha256: json['baseSha256'] as String? ?? '',
        engineRevision: json['engineRevision'] as String? ?? '',
      );
}

/// Outcome the device reports after trying to boot a patch. Feeds the
/// server-side failure counter that auto-halts a bad rollout.
enum PatchEvent {
  downloadFailed,
  applyFailed,
  installed,
  bootSucceeded,
  bootFailed;

  static PatchEvent parse(String v) => PatchEvent.values.firstWhere((e) => e.name == v,
      orElse: () => throw FormatException('unknown event: $v'));
}
