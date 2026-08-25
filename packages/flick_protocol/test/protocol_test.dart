import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flick_protocol/flick_protocol.dart';
import 'package:test/test.dart';

Uint8List _pseudoSnapshot(int size, int seed) {
  final rnd = Random(seed);
  final out = Uint8List(size);
  for (var i = 0; i < size; i++) {
    out[i] = rnd.nextInt(256);
  }
  return out;
}

void main() {
  group('varint', () {
    test('round-trips boundary values', () {
      const values = [0, 1, 127, 128, 300, 16383, 16384, 1 << 20, 1 << 40];
      final w = ByteWriter();
      for (final v in values) {
        w.varint(v);
      }
      final r = ByteReader(w.takeBytes());
      for (final v in values) {
        expect(r.varint(), v);
      }
      expect(r.atEnd, isTrue);
    });
  });

  group('delta', () {
    test('reconstructs a target with a small in-place edit', () {
      final base = _pseudoSnapshot(2 * 1024 * 1024, 7);
      final target = Uint8List.fromList(base);
      // Simulate a changed function body somewhere in the middle.
      for (var i = 0; i < 400; i++) {
        target[900000 + i] = (target[900000 + i] + 91) & 0xff;
      }

      final delta = createDelta(base: base, target: target);
      expect(delta.stats.deltaSize, lessThan(target.length ~/ 20),
          reason: 'a 400-byte edit should not cost a megabyte');

      final applied = applyDelta(base: base, delta: delta.bytes);
      expect(applied, equals(target));
    });

    test('reconstructs a target with inserted and removed regions', () {
      final base = _pseudoSnapshot(1024 * 1024, 11);
      final inserted = _pseudoSnapshot(5000, 12);
      final target = Uint8List.fromList([
        ...base.sublist(0, 300000),
        ...inserted, // new code inserted, shifting everything after it
        ...base.sublist(320000),
      ]);

      final delta = createDelta(base: base, target: target);
      final applied = applyDelta(base: base, delta: delta.bytes);
      expect(applied, equals(target));
      expect(delta.stats.deltaSize, lessThan(target.length ~/ 10),
          reason: 'the rolling hash should re-sync after the shift');
    });

    test('handles an unrelated target and empty inputs', () {
      final base = _pseudoSnapshot(80000, 1);
      final target = _pseudoSnapshot(80000, 2);
      expect(applyDelta(base: base, delta: createDelta(base: base, target: target).bytes),
          equals(target));

      final empty = Uint8List(0);
      expect(applyDelta(base: base, delta: createDelta(base: base, target: empty).bytes),
          equals(empty));
      expect(applyDelta(base: empty, delta: createDelta(base: empty, target: target).bytes),
          equals(target));
    });

    test('rejects a delta applied to the wrong base', () {
      final base = _pseudoSnapshot(60000, 3);
      final other = _pseudoSnapshot(60000, 4);
      final target = _pseudoSnapshot(60000, 5);
      final delta = createDelta(base: base, target: target);
      expect(
        () => applyDelta(base: other, delta: delta.bytes),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects a corrupted delta body', () {
      final base = _pseudoSnapshot(60000, 6);
      final target = Uint8List.fromList(base)..[100] = 0xff;
      final delta = createDelta(base: base, target: target);
      final corrupt = Uint8List.fromList(delta.bytes);
      corrupt[corrupt.length - 5] ^= 0xff;
      expect(() => applyDelta(base: base, delta: corrupt), throwsA(isA<Object>()));
    });
  });

  group('signing', () {
    test('verifies a manifest and rejects tampering', () {
      final keys = generateKeyPair();
      final manifest = PatchManifest(
        appId: 'com.example.app',
        arch: 'arm64-v8a',
        releaseVersion: '1.0.0+1',
        patchNumber: 3,
        artifactType: ArtifactType.delta,
        artifactSize: 4096,
        artifactSha256: 'a' * 64,
        baseSha256: 'b' * 64,
        resultSha256: 'c' * 64,
        engineRevision: 'deadbeef',
        issuedAt: DateTime.utc(2026, 1, 1),
      );
      final json = jsonEncode(manifest.toJson());
      final sig = signBytes(
        privateKeyHex: keys.privateKeyHex,
        message: Uint8List.fromList(utf8.encode(json)),
      );

      expect(
        verifyBytes(
          publicKeySpkiBase64: keys.publicKeySpkiBase64,
          message: Uint8List.fromList(utf8.encode(json)),
          derSignature: sig,
        ),
        isTrue,
      );

      final tampered = json.replaceFirst('"patchNumber":3', '"patchNumber":4');
      expect(
        verifyBytes(
          publicKeySpkiBase64: keys.publicKeySpkiBase64,
          message: Uint8List.fromList(utf8.encode(tampered)),
          derSignature: sig,
        ),
        isFalse,
      );
    });

    test('public key is a well-formed 91-byte SPKI', () {
      final keys = generateKeyPair();
      final spki = base64.decode(keys.publicKeySpkiBase64);
      expect(spki.length, 91);
      expect(spki[0], 0x30);
      expect(spki[26], 0x04, reason: 'uncompressed point marker');
    });
  });

  group('rollout', () {
    test('cohorts only grow as the percentage increases', () {
      final devices = List.generate(500, (i) => 'device-$i');
      final at10 = devices
          .where((d) =>
              isInRollout(deviceId: d, appId: 'app', patchNumber: 1, rolloutPercent: 10))
          .toSet();
      final at50 = devices
          .where((d) =>
              isInRollout(deviceId: d, appId: 'app', patchNumber: 1, rolloutPercent: 50))
          .toSet();
      expect(at50.containsAll(at10), isTrue);
      expect(at10.length, inInclusiveRange(20, 80));
      expect(at50.length, inInclusiveRange(200, 300));
    });
  });
}
