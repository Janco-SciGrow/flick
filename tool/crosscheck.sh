#!/usr/bin/env bash
#
# Cross-language conformance check.
#
# The Dart CLI encodes patches and the Kotlin updater decodes them; the Dart CLI
# signs manifests and the Android JCA verifies them. Those two seams are the ones
# unit tests on either side cannot cover, and getting them wrong ships a patch
# that bricks apps in the field. This compiles the real Kotlin decoder against
# real Dart-produced fixtures and asserts they agree byte-for-byte.
#
# Requires: dart, kotlinc, and a JDK. Set KOTLINC and JAVA_HOME if they are not
# on PATH (Android Studio bundles both).
#
#   ./tool/crosscheck.sh
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${TMPDIR:-/tmp}/flick-crosscheck"
KOTLINC="${KOTLINC:-kotlinc}"
JAVA="${JAVA_HOME:+$JAVA_HOME/bin/}java"

rm -rf "$WORK"
mkdir -p "$WORK/src"

echo "==> generating fixtures with the Dart encoder"
cd "$ROOT/packages/flick_protocol"
dart pub get >/dev/null
dart run tool/gen_fixtures.dart "$WORK"
dart run tool/gen_sig_fixtures.dart "$WORK"

echo "==> compiling the Kotlin decoder"
# DeltaApplier is pure JVM; BaseSnapshot's toHex is re-declared in Hex.kt because
# BaseSnapshot itself imports android.* and cannot compile off-device.
cp "$ROOT/packages/flick_code_push/android/src/main/kotlin/dev/flick/codepush/DeltaApplier.kt" "$WORK/src/"
cp "$ROOT/tool/jvm/Hex.kt" "$ROOT/tool/jvm/Main.kt" "$WORK/src/"
"$KOTLINC" "$WORK/src/DeltaApplier.kt" "$WORK/src/Hex.kt" "$WORK/src/Main.kt" \
    -include-runtime -d "$WORK/delta.jar" 2>&1 | grep -v '^warning:' || true

echo "==> delta round-trip: Dart encoder -> Kotlin decoder"
"$JAVA" -jar "$WORK/delta.jar" "$WORK"

echo "==> compiling the signature verifier"
cp "$ROOT/tool/jvm/SigMain.kt" "$WORK/src/"
"$KOTLINC" "$WORK/src/SigMain.kt" -include-runtime -d "$WORK/sig.jar" 2>&1 |
    grep -v '^warning:' || true

echo "==> signatures: Dart pointycastle -> platform JCA"
"$JAVA" -jar "$WORK/sig.jar" "$WORK"

echo
echo "all cross-language checks passed"
