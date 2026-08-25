import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flick_protocol/flick_protocol.dart';

/// One app under management. The public key is stored for reference/rotation
/// checks only — the server never signs anything, so it holds no secret.
class AppRecord {
  AppRecord({required this.id, required this.name, required this.publicKeySpkiBase64});

  final String id;
  String name;
  String publicKeySpkiBase64;

  Map<String, dynamic> toJson() =>
      {'id': id, 'name': name, 'publicKeySpkiBase64': publicKeySpkiBase64};

  factory AppRecord.fromJson(Map<String, dynamic> j) => AppRecord(
        id: j['id'] as String,
        name: j['name'] as String,
        publicKeySpkiBase64: j['publicKeySpkiBase64'] as String? ?? '',
      );
}

/// The baseline `libapp.so` for one ABI of one store build. Every patch for that
/// release is a delta against this, never against the previous patch, so a
/// device can jump from patch 2 to patch 9 in a single download.
class BaselineRecord {
  BaselineRecord({
    required this.arch,
    required this.sha256,
    required this.size,
    required this.artifactId,
  });

  final String arch;
  final String sha256;
  final int size;

  /// Content address of the stored baseline; also its sha256.
  final String artifactId;

  Map<String, dynamic> toJson() =>
      {'arch': arch, 'sha256': sha256, 'size': size, 'artifactId': artifactId};

  factory BaselineRecord.fromJson(Map<String, dynamic> j) => BaselineRecord(
        arch: j['arch'] as String,
        sha256: j['sha256'] as String,
        size: (j['size'] as num).toInt(),
        artifactId: j['artifactId'] as String,
      );
}

class ReleaseRecord {
  ReleaseRecord({
    required this.appId,
    required this.releaseVersion,
    required this.engineRevision,
    required this.flutterVersion,
    required this.nativeFingerprint,
    required this.nativeFingerprintArtifactId,
    required this.createdAt,
    required this.baselines,
  });

  final String appId;
  final String releaseVersion;
  final String engineRevision;
  final String flutterVersion;

  /// Digest over everything a patch *cannot* change: the manifest, the native
  /// libraries other than libapp.so, and the non-Dart asset tree. The CLI
  /// compares this at patch time and refuses to ship if it moved.
  final String nativeFingerprint;

  /// Content address of the full per-entry fingerprint, stored as an ordinary
  /// artifact rather than inline so metadata.json stays small. Lets `flick patch`
  /// report exactly which files moved instead of just "something changed".
  final String nativeFingerprintArtifactId;

  final DateTime createdAt;
  final Map<String, BaselineRecord> baselines;

  Map<String, dynamic> toJson() => {
        'appId': appId,
        'releaseVersion': releaseVersion,
        'engineRevision': engineRevision,
        'flutterVersion': flutterVersion,
        'nativeFingerprint': nativeFingerprint,
        'nativeFingerprintArtifactId': nativeFingerprintArtifactId,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'baselines': baselines.map((k, v) => MapEntry(k, v.toJson())),
      };

  factory ReleaseRecord.fromJson(Map<String, dynamic> j) => ReleaseRecord(
        appId: j['appId'] as String,
        releaseVersion: j['releaseVersion'] as String,
        engineRevision: j['engineRevision'] as String,
        flutterVersion: j['flutterVersion'] as String? ?? '',
        nativeFingerprint: j['nativeFingerprint'] as String? ?? '',
        nativeFingerprintArtifactId: j['nativeFingerprintArtifactId'] as String? ?? '',
        createdAt: DateTime.parse(j['createdAt'] as String),
        baselines: (j['baselines'] as Map<String, dynamic>).map(
          (k, v) => MapEntry(k, BaselineRecord.fromJson(v as Map<String, dynamic>)),
        ),
      );
}

/// A per-ABI artifact belonging to a patch, together with the manifest bytes and
/// detached signature produced by the CLI at upload time.
class PatchArtifact {
  PatchArtifact({
    required this.arch,
    required this.artifactId,
    required this.manifestJson,
    required this.signatureBase64,
  });

  final String arch;
  final String artifactId;
  final String manifestJson;
  final String signatureBase64;

  PatchManifest get manifest =>
      PatchManifest.fromJson(jsonDecode(manifestJson) as Map<String, dynamic>);

  Map<String, dynamic> toJson() => {
        'arch': arch,
        'artifactId': artifactId,
        'manifestJson': manifestJson,
        'signatureBase64': signatureBase64,
      };

  factory PatchArtifact.fromJson(Map<String, dynamic> j) => PatchArtifact(
        arch: j['arch'] as String,
        artifactId: j['artifactId'] as String,
        manifestJson: j['manifestJson'] as String,
        signatureBase64: j['signatureBase64'] as String,
      );
}

class PatchRecord {
  PatchRecord({
    required this.appId,
    required this.releaseVersion,
    required this.number,
    required this.createdAt,
    required this.notes,
    required this.artifacts,
    this.channel = 'stable',
    this.rolloutPercent = 0,
    this.halted = false,
    this.haltReason = '',
  });

  final String appId;
  final String releaseVersion;
  final int number;
  final DateTime createdAt;
  final String notes;
  final Map<String, PatchArtifact> artifacts;

  String channel;

  /// 0 means uploaded but not serving. Promotion is a separate, deliberate step.
  int rolloutPercent;
  bool halted;
  String haltReason;

  Map<String, dynamic> toJson() => {
        'appId': appId,
        'releaseVersion': releaseVersion,
        'number': number,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'notes': notes,
        'channel': channel,
        'rolloutPercent': rolloutPercent,
        'halted': halted,
        'haltReason': haltReason,
        'artifacts': artifacts.map((k, v) => MapEntry(k, v.toJson())),
      };

  factory PatchRecord.fromJson(Map<String, dynamic> j) => PatchRecord(
        appId: j['appId'] as String,
        releaseVersion: j['releaseVersion'] as String,
        number: (j['number'] as num).toInt(),
        createdAt: DateTime.parse(j['createdAt'] as String),
        notes: j['notes'] as String? ?? '',
        channel: j['channel'] as String? ?? 'stable',
        rolloutPercent: (j['rolloutPercent'] as num?)?.toInt() ?? 0,
        halted: j['halted'] as bool? ?? false,
        haltReason: j['haltReason'] as String? ?? '',
        artifacts: (j['artifacts'] as Map<String, dynamic>).map(
          (k, v) => MapEntry(k, PatchArtifact.fromJson(v as Map<String, dynamic>)),
        ),
      );
}

/// Per-patch health counters, fed by device telemetry.
class PatchStats {
  PatchStats();

  int downloadFailed = 0;
  int applyFailed = 0;
  int installed = 0;
  int bootSucceeded = 0;
  int bootFailed = 0;

  int get bootAttempts => bootSucceeded + bootFailed;

  double get failureRate => bootAttempts == 0 ? 0 : bootFailed / bootAttempts;

  void record(PatchEvent e) {
    switch (e) {
      case PatchEvent.downloadFailed:
        downloadFailed++;
      case PatchEvent.applyFailed:
        applyFailed++;
      case PatchEvent.installed:
        installed++;
      case PatchEvent.bootSucceeded:
        bootSucceeded++;
      case PatchEvent.bootFailed:
        bootFailed++;
    }
  }

  Map<String, dynamic> toJson() => {
        'downloadFailed': downloadFailed,
        'applyFailed': applyFailed,
        'installed': installed,
        'bootSucceeded': bootSucceeded,
        'bootFailed': bootFailed,
      };

  factory PatchStats.fromJson(Map<String, dynamic> j) => PatchStats()
    ..downloadFailed = (j['downloadFailed'] as num?)?.toInt() ?? 0
    ..applyFailed = (j['applyFailed'] as num?)?.toInt() ?? 0
    ..installed = (j['installed'] as num?)?.toInt() ?? 0
    ..bootSucceeded = (j['bootSucceeded'] as num?)?.toInt() ?? 0
    ..bootFailed = (j['bootFailed'] as num?)?.toInt() ?? 0;
}

/// In-memory metadata with an atomically-rewritten JSON backing file.
///
/// A code-push control plane holds kilobytes of metadata and serves a read-only
/// hot path, so this is a deliberate choice rather than a shortcut: no native
/// SQLite dependency, trivial to back up, and every check is answered from RAM.
/// Swap in Postgres behind the same surface if you ever manage thousands of apps.
class MetadataStore {
  MetadataStore._(this._file);

  final File _file;
  final _apps = <String, AppRecord>{};

  /// appId -> releaseVersion -> release
  final _releases = <String, Map<String, ReleaseRecord>>{};

  /// appId -> releaseVersion -> patchNumber -> patch
  final _patches = <String, Map<String, Map<int, PatchRecord>>>{};

  /// "appId|release|patch" -> stats
  final _stats = <String, PatchStats>{};

  Timer? _flushTimer;
  var _dirty = false;

  static Future<MetadataStore> open(Directory dataDir) async {
    await dataDir.create(recursive: true);
    final store = MetadataStore._(File('${dataDir.path}/metadata.json'));
    await store._load();
    return store;
  }

  Future<void> _load() async {
    if (!await _file.exists()) return;
    final json = jsonDecode(await _file.readAsString()) as Map<String, dynamic>;
    for (final a in (json['apps'] as List? ?? const [])) {
      final app = AppRecord.fromJson(a as Map<String, dynamic>);
      _apps[app.id] = app;
    }
    for (final r in (json['releases'] as List? ?? const [])) {
      final rel = ReleaseRecord.fromJson(r as Map<String, dynamic>);
      (_releases[rel.appId] ??= {})[rel.releaseVersion] = rel;
    }
    for (final p in (json['patches'] as List? ?? const [])) {
      final patch = PatchRecord.fromJson(p as Map<String, dynamic>);
      ((_patches[patch.appId] ??= {})[patch.releaseVersion] ??= {})[patch.number] = patch;
    }
    for (final e in (json['stats'] as Map<String, dynamic>? ?? const {}).entries) {
      _stats[e.key] = PatchStats.fromJson(e.value as Map<String, dynamic>);
    }
  }

  /// Coalesces bursts of writes (a telemetry spike, a multi-ABI upload) into one
  /// rewrite, and always writes via a temp file + rename so a crash mid-flush
  /// cannot leave a truncated metadata file behind.
  void _scheduleFlush() {
    _dirty = true;
    _flushTimer ??= Timer(const Duration(milliseconds: 250), () async {
      _flushTimer = null;
      if (!_dirty) return;
      _dirty = false;
      try {
        await flush();
      } catch (e) {
        stderr.writeln('flick: metadata flush failed: $e');
      }
    });
  }

  /// Cancels any pending debounced write and flushes once. Call on shutdown so
  /// the last telemetry events and uploads are not lost.
  Future<void> close() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (!_dirty) return;
    _dirty = false;
    await flush();
  }

  Future<void> flush() async {
    final json = jsonEncode({
      'version': 1,
      'apps': _apps.values.map((a) => a.toJson()).toList(),
      'releases': [
        for (final byVersion in _releases.values)
          for (final r in byVersion.values) r.toJson(),
      ],
      'patches': [
        for (final byVersion in _patches.values)
          for (final byNumber in byVersion.values)
            for (final p in byNumber.values) p.toJson(),
      ],
      'stats': _stats.map((k, v) => MapEntry(k, v.toJson())),
    });
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(json, flush: true);
    await tmp.rename(_file.path);
  }

  // --- apps ---

  List<AppRecord> get apps => _apps.values.toList();

  AppRecord? app(String id) => _apps[id];

  void upsertApp(AppRecord app) {
    _apps[app.id] = app;
    _scheduleFlush();
  }

  // --- releases ---

  ReleaseRecord? release(String appId, String releaseVersion) =>
      _releases[appId]?[releaseVersion];

  List<ReleaseRecord> releases(String appId) =>
      (_releases[appId]?.values.toList() ?? [])
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

  void upsertRelease(ReleaseRecord r) {
    (_releases[r.appId] ??= {})[r.releaseVersion] = r;
    _scheduleFlush();
  }

  // --- patches ---

  List<PatchRecord> patches(String appId, String releaseVersion) =>
      (_patches[appId]?[releaseVersion]?.values.toList() ?? [])
        ..sort((a, b) => b.number.compareTo(a.number));

  PatchRecord? patch(String appId, String releaseVersion, int number) =>
      _patches[appId]?[releaseVersion]?[number];

  int nextPatchNumber(String appId, String releaseVersion) {
    final existing = _patches[appId]?[releaseVersion];
    if (existing == null || existing.isEmpty) return 1;
    return existing.keys.reduce((a, b) => a > b ? a : b) + 1;
  }

  void upsertPatch(PatchRecord p) {
    ((_patches[p.appId] ??= {})[p.releaseVersion] ??= {})[p.number] = p;
    _scheduleFlush();
  }

  /// Highest-numbered patch this device is eligible for.
  ///
  /// Walks downward from the newest patch so that halting patch 9 immediately
  /// falls the fleet back to patch 8 rather than to the unpatched store build.
  PatchRecord? bestPatchFor({
    required String appId,
    required String releaseVersion,
    required String channel,
    required String arch,
    required String deviceId,
    required int currentPatchNumber,
  }) {
    for (final p in patches(appId, releaseVersion)) {
      if (p.channel != channel) continue;
      if (p.halted) continue;
      if (!p.artifacts.containsKey(arch)) continue;
      if (!isInRollout(
        deviceId: deviceId,
        appId: appId,
        patchNumber: p.number,
        rolloutPercent: p.rolloutPercent,
      )) {
        continue;
      }
      return p.number > currentPatchNumber ? p : null;
    }
    return null;
  }

  // --- telemetry ---

  String statsKey(String appId, String releaseVersion, int patchNumber) =>
      '$appId|$releaseVersion|$patchNumber';

  PatchStats statsFor(String appId, String releaseVersion, int patchNumber) =>
      _stats.putIfAbsent(statsKey(appId, releaseVersion, patchNumber), PatchStats.new);

  /// Records an event and auto-halts a patch whose boot failure rate crosses the
  /// threshold. This is the safety net that matters: a patch that bricks startup
  /// stops spreading without anyone being awake to notice.
  bool recordEvent({
    required String appId,
    required String releaseVersion,
    required int patchNumber,
    required PatchEvent event,
    required int minSample,
    required double failureThreshold,
  }) {
    final stats = statsFor(appId, releaseVersion, patchNumber);
    stats.record(event);
    _scheduleFlush();

    final p = patch(appId, releaseVersion, patchNumber);
    if (p == null || p.halted) return false;
    if (stats.bootAttempts < minSample) return false;
    if (stats.failureRate <= failureThreshold) return false;

    p.halted = true;
    p.haltReason = 'auto-halted: ${(stats.failureRate * 100).toStringAsFixed(1)}% of '
        '${stats.bootAttempts} boots failed';
    _scheduleFlush();
    return true;
  }
}
