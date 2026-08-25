import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'varint.dart';

/// Magic header for a Flick delta: "FLKD".
const List<int> kDeltaMagic = [0x46, 0x4c, 0x4b, 0x44];
const int kDeltaFormatVersion = 1;
const int kFlagLiteralsGzipped = 0x01;

/// Default rsync window. 2 KiB is a good trade-off for Dart AOT snapshots:
/// small enough to re-sync quickly after an inserted function, large enough
/// that the block index of a 30 MB `libapp.so` stays around 15k entries.
const int kDefaultBlockSize = 2048;

/// Weak-hash buckets are capped so a pathological snapshot cannot turn delta
/// creation into an O(n*k) scan. Missing a match only costs delta size.
const int _kMaxCandidatesPerBucket = 16;

const int _opCopy = 0;
const int _opLiteral = 1;

class DeltaStats {
  const DeltaStats({
    required this.deltaSize,
    required this.targetSize,
    required this.copiedBytes,
    required this.literalBytes,
    required this.opCount,
  });

  final int deltaSize;
  final int targetSize;
  final int copiedBytes;
  final int literalBytes;
  final int opCount;

  double get ratio => targetSize == 0 ? 0 : deltaSize / targetSize;
}

class DeltaResult {
  const DeltaResult(this.bytes, this.stats);

  final Uint8List bytes;
  final DeltaStats stats;
}

/// Rolling checksum: the rsync weak hash (Adler-32 with a 16-bit modulus).
class _Rolling {
  int _a = 0;
  int _b = 0;

  void reset(Uint8List d, int start, int len) {
    var a = 0;
    var b = 0;
    for (var i = 0; i < len; i++) {
      final v = d[start + i];
      a = (a + v) & 0xffff;
      b = (b + (len - i) * v) & 0xffff;
    }
    _a = a;
    _b = b;
  }

  void roll(int outByte, int inByte, int len) {
    _a = (_a - outByte + inByte) & 0xffff;
    _b = (_b - len * outByte + _a) & 0xffff;
  }

  int get digest => (_b << 16) | _a;
}

bool _regionsEqual(Uint8List a, int ao, Uint8List b, int bo, int len) {
  if (ao + len > a.length || bo + len > b.length) return false;
  for (var i = 0; i < len; i++) {
    if (a[ao + i] != b[bo + i]) return false;
  }
  return true;
}

/// Builds a delta that reconstructs [target] given [base].
///
/// The algorithm is classic rsync: index every aligned block of the base by its
/// rolling checksum, then slide a window over the target looking for hits. A hit
/// is confirmed with a full byte comparison (not a strong hash) so the delta is
/// always exact; matches are then greedily extended forward, which is what makes
/// a one-line Dart change produce a delta measured in kilobytes rather than the
/// full multi-megabyte snapshot.
DeltaResult createDelta({
  required Uint8List base,
  required Uint8List target,
  int blockSize = kDefaultBlockSize,
  bool compressLiterals = true,
}) {
  if (blockSize <= 0) throw ArgumentError.value(blockSize, 'blockSize');

  final index = <int, List<int>>{};
  for (var off = 0; off + blockSize <= base.length; off += blockSize) {
    final r = _Rolling()..reset(base, off, blockSize);
    final bucket = index.putIfAbsent(r.digest, () => <int>[]);
    if (bucket.length < _kMaxCandidatesPerBucket) bucket.add(off);
  }

  final ops = ByteWriter();
  final literals = BytesBuilder(copy: false);
  var opCount = 0;
  var copiedBytes = 0;

  void emitLiteral(int start, int end) {
    if (end <= start) return;
    ops.varint(((end - start) << 1) | _opLiteral);
    literals.add(Uint8List.sublistView(target, start, end));
    opCount++;
  }

  void emitCopy(int baseOffset, int len) {
    ops.varint((len << 1) | _opCopy);
    ops.varint(baseOffset);
    opCount++;
    copiedBytes += len;
  }

  var i = 0;
  var literalStart = 0;
  final rolling = _Rolling();
  var windowValid = false;

  while (i + blockSize <= target.length) {
    if (!windowValid) {
      rolling.reset(target, i, blockSize);
      windowValid = true;
    }

    final candidates = index[rolling.digest];
    var matchOffset = -1;
    if (candidates != null) {
      for (final c in candidates) {
        if (_regionsEqual(base, c, target, i, blockSize)) {
          matchOffset = c;
          break;
        }
      }
    }

    if (matchOffset >= 0) {
      var len = blockSize;
      while (matchOffset + len < base.length &&
          i + len < target.length &&
          base[matchOffset + len] == target[i + len]) {
        len++;
      }
      emitLiteral(literalStart, i);
      emitCopy(matchOffset, len);
      i += len;
      literalStart = i;
      windowValid = false;
    } else {
      if (i + blockSize < target.length) {
        rolling.roll(target[i], target[i + blockSize], blockSize);
      } else {
        windowValid = false;
      }
      i++;
    }
  }
  emitLiteral(literalStart, target.length);

  final rawLiterals = literals.takeBytes();
  final literalBytes = rawLiterals.length;
  final wireLiterals = compressLiterals
      ? Uint8List.fromList(gzip.encode(rawLiterals))
      : rawLiterals;

  final out = ByteWriter()
    ..bytes(kDeltaMagic)
    ..u8(kDeltaFormatVersion)
    ..u8(compressLiterals ? kFlagLiteralsGzipped : 0)
    ..varint(blockSize)
    ..varint(target.length)
    ..bytes(sha256.convert(base).bytes)
    ..bytes(sha256.convert(target).bytes)
    ..varint(opCount)
    ..bytes(ops.takeBytes())
    ..varint(wireLiterals.length)
    ..bytes(wireLiterals);

  final bytes = out.takeBytes();
  return DeltaResult(
    bytes,
    DeltaStats(
      deltaSize: bytes.length,
      targetSize: target.length,
      copiedBytes: copiedBytes,
      literalBytes: literalBytes,
      opCount: opCount,
    ),
  );
}

/// Applies [delta] to [base]. Verifies the base and result digests recorded in
/// the delta header, so a mismatched or corrupt base fails loudly rather than
/// producing a snapshot that crashes the Dart VM at load time.
Uint8List applyDelta({required Uint8List base, required Uint8List delta}) {
  final r = ByteReader(delta);
  final magic = r.bytes(4);
  for (var i = 0; i < 4; i++) {
    if (magic[i] != kDeltaMagic[i]) {
      throw const FormatException('not a Flick delta');
    }
  }
  final version = r.u8();
  if (version != kDeltaFormatVersion) {
    throw FormatException('unsupported delta format version $version');
  }
  final flags = r.u8();
  r.varint(); // blockSize, informational on the apply side
  final targetSize = r.varint();
  final baseDigest = r.bytes(32);
  final targetDigest = r.bytes(32);

  final actualBase = sha256.convert(base).bytes;
  for (var i = 0; i < 32; i++) {
    if (actualBase[i] != baseDigest[i]) {
      throw const FormatException('delta does not apply to this base snapshot');
    }
  }

  final opCount = r.varint();
  final opKinds = Uint8List(opCount);
  final opLengths = List<int>.filled(opCount, 0);
  final opOffsets = List<int>.filled(opCount, 0);
  for (var n = 0; n < opCount; n++) {
    final tag = r.varint();
    opKinds[n] = tag & 1;
    opLengths[n] = tag >> 1;
    if (opKinds[n] == _opCopy) opOffsets[n] = r.varint();
  }

  final wireLiteralLen = r.varint();
  final wireLiterals = r.bytes(wireLiteralLen);
  final literals = (flags & kFlagLiteralsGzipped) != 0
      ? Uint8List.fromList(gzip.decode(wireLiterals))
      : wireLiterals;

  final out = Uint8List(targetSize);
  var w = 0;
  var lp = 0;
  for (var n = 0; n < opCount; n++) {
    final len = opLengths[n];
    if (w + len > targetSize) {
      throw const FormatException('delta overruns target size');
    }
    if (opKinds[n] == _opCopy) {
      final off = opOffsets[n];
      if (off + len > base.length) {
        throw const FormatException('copy op reads past base');
      }
      out.setRange(w, w + len, base, off);
    } else {
      if (lp + len > literals.length) {
        throw const FormatException('literal blob exhausted');
      }
      out.setRange(w, w + len, literals, lp);
      lp += len;
    }
    w += len;
  }
  if (w != targetSize) {
    throw const FormatException('delta produced wrong length');
  }

  final actualTarget = sha256.convert(out).bytes;
  for (var i = 0; i < 32; i++) {
    if (actualTarget[i] != targetDigest[i]) {
      throw const FormatException('delta result digest mismatch');
    }
  }
  return out;
}
