import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flick_protocol/flick_protocol.dart';

/// The Dart AOT snapshot inside an Android artifact, one per ABI.
class Snapshot {
  const Snapshot({required this.abi, required this.bytes});

  final String abi;
  final Uint8List bytes;

  String get sha256Hex => sha256.convert(bytes).toString();

  int get size => bytes.length;
}

/// Everything a patch cannot change, reduced to a single digest plus the
/// per-entry digests needed to explain a mismatch.
class NativeFingerprint {
  const NativeFingerprint({required this.digest, required this.entries});

  final String digest;

  /// entry name -> sha256. Used to tell the developer exactly what moved.
  final Map<String, String> entries;
}

class AndroidArtifact {
  AndroidArtifact._(this.path, this._entries);

  final String path;
  final Map<String, Uint8List> _entries;

  /// Reads an APK or AAB. Both are zips; the only difference that matters here
  /// is that an AAB nests everything under `base/`.
  static AndroidArtifact open(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      throw FlickArtifactException('artifact not found: $path');
    }
    final input = InputFileStream(path);
    try {
      final archive = ZipDecoder().decodeBuffer(input);
      final entries = <String, Uint8List>{};
      for (final f in archive.files) {
        if (!f.isFile) continue;
        entries[f.name] = Uint8List.fromList(f.content as List<int>);
      }
      return AndroidArtifact._(path, entries);
    } finally {
      input.closeSync();
    }
  }

  bool get isAab => _entries.keys.any((k) => k.startsWith('base/manifest/'));

  String get _libPrefix => isAab ? 'base/lib/' : 'lib/';

  /// The `libapp.so` for each ABI present in the artifact.
  ///
  /// A release build with `--split-per-abi` will only contain one; a universal
  /// APK or an AAB will contain all of them, and each needs its own patch
  /// because the snapshot is architecture-specific machine code.
  List<Snapshot> snapshots() {
    final out = <Snapshot>[];
    for (final entry in _entries.entries) {
      if (!entry.key.startsWith(_libPrefix)) continue;
      if (!entry.key.endsWith('/libapp.so')) continue;
      final abi = entry.key
          .substring(_libPrefix.length, entry.key.length - '/libapp.so'.length);
      if (!kSupportedAbis.contains(abi)) continue;
      out.add(Snapshot(abi: abi, bytes: entry.value));
    }
    out.sort((a, b) => a.abi.compareTo(b.abi));
    if (out.isEmpty) {
      throw FlickArtifactException(
        'no libapp.so found in $path.\n'
        'Flick patches release builds only — a debug or profile build runs Dart '
        'from a kernel blob, not an AOT snapshot, so there is nothing to patch.',
      );
    }
    return out;
  }

  /// Digest over every entry a code patch cannot deliver.
  ///
  /// Signature blocks are excluded because they are not reproducible across
  /// builds; `libapp.so` is excluded because changing it is the entire point.
  NativeFingerprint fingerprint() {
    final entries = <String, String>{};
    for (final entry in _entries.entries) {
      final name = entry.key;
      if (name.startsWith('META-INF/')) continue;
      if (name.endsWith('/libapp.so')) continue;
      entries[name] = sha256.convert(entry.value).toString();
    }
    final sortedKeys = entries.keys.toList()..sort();
    final combined = StringBuffer();
    for (final k in sortedKeys) {
      combined.writeln('$k ${entries[k]}');
    }
    return NativeFingerprint(
      digest: sha256.convert(combined.toString().codeUnits).toString(),
      entries: entries,
    );
  }
}

/// Classifies what changed between two builds of the same release.
class FingerprintDiff {
  const FingerprintDiff({required this.blocking, required this.benign});

  /// Changes a Dart-only patch genuinely cannot deliver: assets, native
  /// libraries, the manifest, compiled Java/Kotlin.
  final List<String> blocking;

  /// Everything else — build metadata and similar noise.
  final List<String> benign;

  bool get hasBlocking => blocking.isNotEmpty;

  static FingerprintDiff between(NativeFingerprint base, NativeFingerprint next) {
    final names = {...base.entries.keys, ...next.entries.keys};
    final blocking = <String>[];
    final benign = <String>[];
    for (final name in names.toList()..sort()) {
      if (base.entries[name] == next.entries[name]) continue;
      final label = base.entries.containsKey(name)
          ? (next.entries.containsKey(name) ? 'modified' : 'removed')
          : 'added';
      final line = '$label  $name';
      if (_isBlocking(name)) {
        blocking.add(line);
      } else {
        benign.add(line);
      }
    }
    return FingerprintDiff(blocking: blocking, benign: benign);
  }

  static bool _isBlocking(String name) =>
      name.contains('flutter_assets/') ||
      name.contains('/lib/') ||
      name.startsWith('lib/') ||
      name.endsWith('.dex') ||
      name.endsWith('AndroidManifest.xml');
}

class FlickArtifactException implements Exception {
  FlickArtifactException(this.message);

  final String message;

  @override
  String toString() => message;
}
