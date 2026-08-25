import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Content-addressed blob storage on the local filesystem.
///
/// The address *is* the sha256 of the contents, which buys three things for
/// free: uploads are idempotent, an unchanged ABI across two patches costs no
/// extra disk, and a corrupted blob can never masquerade as a good one.
class ArtifactStore {
  ArtifactStore(this.root);

  final Directory root;

  Future<void> init() => root.create(recursive: true);

  /// Blobs are fanned out into 256 subdirectories so a long-lived install does
  /// not end up with one directory holding a hundred thousand entries.
  File fileFor(String id) => File('${root.path}/${id.substring(0, 2)}/$id');

  Future<bool> exists(String id) => fileFor(id).exists();

  Future<int?> sizeOf(String id) async {
    final f = fileFor(id);
    return await f.exists() ? f.length() : null;
  }

  /// Stores [bytes], verifying they hash to [expectedId]. Returns the id.
  Future<String> put(String expectedId, Uint8List bytes) async {
    final actual = sha256.convert(bytes).toString();
    if (actual != expectedId.toLowerCase()) {
      throw ArtifactHashMismatch(expected: expectedId, actual: actual);
    }
    final f = fileFor(actual);
    if (await f.exists()) return actual;
    await f.parent.create(recursive: true);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(f.path);
    return actual;
  }

  Stream<List<int>> read(String id) => fileFor(id).openRead();

  Future<Uint8List> readBytes(String id) async {
    final f = fileFor(id);
    if (!await f.exists()) throw ArtifactNotFound(id);
    return f.readAsBytes();
  }

  /// Removes blobs no longer referenced by any release or patch.
  Future<int> sweep(Set<String> liveIds) async {
    if (!await root.exists()) return 0;
    var removed = 0;
    await for (final entity in root.list(recursive: true)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      if (name.endsWith('.tmp')) {
        await entity.delete();
        continue;
      }
      if (!liveIds.contains(name)) {
        await entity.delete();
        removed++;
      }
    }
    return removed;
  }
}

class ArtifactNotFound implements Exception {
  ArtifactNotFound(this.id);

  final String id;

  @override
  String toString() => 'artifact not found: $id';
}

class ArtifactHashMismatch implements Exception {
  ArtifactHashMismatch({required this.expected, required this.actual});

  final String expected;
  final String actual;

  @override
  String toString() => 'artifact hash mismatch: expected $expected, got $actual';
}
