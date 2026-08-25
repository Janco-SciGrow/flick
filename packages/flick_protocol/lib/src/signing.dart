import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// ECDSA P-256 signing for patch manifests.
///
/// P-256 rather than Ed25519 on purpose: `Signature.getInstance("SHA256withECDSA")`
/// has been in the Android JCA provider since forever, whereas JCA Ed25519 only
/// arrived in Android 13. The updater therefore needs no crypto dependency at all.
class FlickKeyPair {
  const FlickKeyPair({required this.privateKeyHex, required this.publicKeySpkiBase64});

  final String privateKeyHex;
  final String publicKeySpkiBase64;

  Map<String, dynamic> toJson() => {
        'algorithm': 'ecdsa-p256-sha256',
        'privateKeyHex': privateKeyHex,
        'publicKeySpkiBase64': publicKeySpkiBase64,
      };

  factory FlickKeyPair.fromJson(Map<String, dynamic> json) {
    final alg = json['algorithm'];
    if (alg != 'ecdsa-p256-sha256') {
      throw FormatException('unsupported signing algorithm: $alg');
    }
    return FlickKeyPair(
      privateKeyHex: json['privateKeyHex'] as String,
      publicKeySpkiBase64: json['publicKeySpkiBase64'] as String,
    );
  }
}

ECDomainParameters get _domain => ECDomainParameters('prime256v1');

SecureRandom _secureRandom() {
  final rnd = FortunaRandom();
  final seed = Uint8List(32);
  final sysRnd = Random.secure();
  for (var i = 0; i < seed.length; i++) {
    seed[i] = sysRnd.nextInt(256);
  }
  rnd.seed(KeyParameter(seed));
  return rnd;
}

FlickKeyPair generateKeyPair() {
  final gen = ECKeyGenerator()
    ..init(ParametersWithRandom(ECKeyGeneratorParameters(_domain), _secureRandom()));
  final pair = gen.generateKeyPair();
  final priv = pair.privateKey as ECPrivateKey;
  final pub = pair.publicKey as ECPublicKey;

  return FlickKeyPair(
    privateKeyHex: _bigIntToHex(priv.d!, 32),
    publicKeySpkiBase64: base64.encode(encodeSpki(pub.Q!.getEncoded(false))),
  );
}

/// Wraps an uncompressed P-256 point (0x04 || X || Y) in an X.509
/// SubjectPublicKeyInfo, which is what Android's `X509EncodedKeySpec` expects.
Uint8List encodeSpki(Uint8List uncompressedPoint) {
  if (uncompressedPoint.length != 65 || uncompressedPoint[0] != 0x04) {
    throw ArgumentError('expected a 65-byte uncompressed P-256 point');
  }
  const prefix = <int>[
    0x30, 0x59, //
    0x30, 0x13, //
    0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, // id-ecPublicKey
    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, // prime256v1
    0x03, 0x42, 0x00, // BIT STRING, 66 bytes, 0 unused bits
  ];
  return Uint8List.fromList([...prefix, ...uncompressedPoint]);
}

/// Signs [message] and returns a DER-encoded ECDSA signature.
///
/// Uses RFC 6979 deterministic nonces (the HMAC parameter), so signing the same
/// manifest twice yields identical bytes and a broken RNG cannot leak the key.
Uint8List signBytes({required String privateKeyHex, required Uint8List message}) {
  final d = BigInt.parse(privateKeyHex, radix: 16);
  final priv = ECPrivateKey(d, _domain);
  final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
    ..init(true, PrivateKeyParameter<ECPrivateKey>(priv));
  final sig = signer.generateSignature(message) as ECSignature;
  return _derEncodeSignature(sig.r, sig.s);
}

/// Verifies a DER-encoded signature. Used by the CLI and server tests; the app
/// does the same check with the platform JCA.
bool verifyBytes({
  required String publicKeySpkiBase64,
  required Uint8List message,
  required Uint8List derSignature,
}) {
  final spki = base64.decode(publicKeySpkiBase64);
  if (spki.length != 91) return false;
  final point = Uint8List.sublistView(spki, 26);
  final q = _domain.curve.decodePoint(point);
  if (q == null) return false;
  final (r, s) = _derDecodeSignature(derSignature);
  final verifier = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
    ..init(false, PublicKeyParameter<ECPublicKey>(ECPublicKey(q, _domain)));
  return verifier.verifySignature(message, ECSignature(r, s));
}

String _bigIntToHex(BigInt v, int byteLength) =>
    v.toRadixString(16).padLeft(byteLength * 2, '0');

Uint8List _derInteger(BigInt v) {
  var bytes = _bigIntToBytes(v);
  if (bytes[0] & 0x80 != 0) {
    bytes = Uint8List.fromList([0x00, ...bytes]);
  }
  return Uint8List.fromList([0x02, bytes.length, ...bytes]);
}

Uint8List _bigIntToBytes(BigInt v) {
  var hex = v.toRadixString(16);
  if (hex.length.isOdd) hex = '0$hex';
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uint8List _derEncodeSignature(BigInt r, BigInt s) {
  final body = <int>[..._derInteger(r), ..._derInteger(s)];
  return Uint8List.fromList([0x30, body.length, ...body]);
}

(BigInt, BigInt) _derDecodeSignature(Uint8List der) {
  var i = 0;
  if (der[i++] != 0x30) throw const FormatException('bad DER signature');
  i++; // sequence length
  BigInt readInt() {
    if (der[i++] != 0x02) throw const FormatException('bad DER integer');
    final len = der[i++];
    final slice = Uint8List.sublistView(der, i, i + len);
    i += len;
    return BigInt.parse(
      slice.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      radix: 16,
    );
  }

  final r = readInt();
  final s = readInt();
  return (r, s);
}
