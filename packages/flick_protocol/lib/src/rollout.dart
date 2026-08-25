import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Decides whether a device is inside a staged rollout.
///
/// Bucketing is a pure function of (deviceId, appId, patchNumber), so a device
/// that is offered a patch at 10% stays offered it at 50% — the cohort only ever
/// grows. Hashing in the patch number keeps successive patches from always
/// picking the same unlucky devices first.
bool isInRollout({
  required String deviceId,
  required String appId,
  required int patchNumber,
  required int rolloutPercent,
}) {
  if (rolloutPercent >= 100) return true;
  if (rolloutPercent <= 0) return false;
  if (deviceId.isEmpty) return false;
  return rolloutBucket(deviceId: deviceId, appId: appId, patchNumber: patchNumber) <
      rolloutPercent;
}

/// Stable bucket in [0, 100).
int rolloutBucket({
  required String deviceId,
  required String appId,
  required int patchNumber,
}) {
  final digest = sha256.convert(utf8.encode('$appId:$patchNumber:$deviceId')).bytes;
  final v = (digest[0] << 24) | (digest[1] << 16) | (digest[2] << 8) | digest[3];
  return (v & 0x7fffffff) % 100;
}
