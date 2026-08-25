import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flick_protocol/flick_protocol.dart';

void main(List<String> args) {
  final dir = args[0];
  final keys = generateKeyPair();
  final manifest = PatchManifest(
    appId: 'com.example.demo',
    arch: 'arm64-v8a',
    releaseVersion: '1.4.0+42',
    patchNumber: 7,
    artifactType: ArtifactType.delta,
    artifactSize: 8001,
    artifactSha256: 'a' * 64,
    baseSha256: 'b' * 64,
    resultSha256: 'c' * 64,
    engineRevision: '11d79658c444477b06513d32b52c8c4ccb7276b0',
    issuedAt: DateTime.utc(2026, 8, 25),
  );
  final json = jsonEncode(manifest.toJson());
  final sig = signBytes(
    privateKeyHex: keys.privateKeyHex,
    message: Uint8List.fromList(utf8.encode(json)),
  );
  File('$dir/manifest.json').writeAsStringSync(json);
  File('$dir/signature.b64').writeAsStringSync(base64.encode(sig));
  File('$dir/pubkey.b64').writeAsStringSync(keys.publicKeySpkiBase64);
  // A second, unrelated key: the app must reject manifests it did not sign.
  File('$dir/wrongkey.b64').writeAsStringSync(generateKeyPair().publicKeySpkiBase64);
  print('signed ${json.length} bytes, sig ${sig.length} bytes DER');
}
