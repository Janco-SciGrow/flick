#!/usr/bin/env bash
#
# Type-checks the Android updater without a Gradle build or a device.
#
# Worth doing because the riskiest line in the plugin is an *override*:
# FlickFlutterLoader.ensureInitializationComplete must match the engine's
# signature exactly. If it silently stops matching after a Flutter upgrade, the
# override becomes a new method that nobody calls, code push quietly stops
# working, and every device keeps running the store build. Compiling against the
# real embedding jar turns that into a build error.
#
# Usage:
#   ANDROID_JAR=... FLUTTER_EMBEDDING_JAR=... ANDROIDX_ANNOTATION_JAR=... ./tool/compile-plugin.sh
#
# Finding the jars:
#   ANDROID_JAR             $ANDROID_HOME/platforms/android-34/android.jar
#   FLUTTER_EMBEDDING_JAR   find ~/.gradle/caches -name 'flutter_embedding_release-*.jar'
#   ANDROIDX_ANNOTATION_JAR find ~/.gradle/caches -name 'annotation-1*.jar'
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/packages/flick_code_push/android/src/main/kotlin/dev/flick/codepush"
OUT="${TMPDIR:-/tmp}/flick-plugin-classes"
KOTLINC="${KOTLINC:-kotlinc}"

for var in ANDROID_JAR FLUTTER_EMBEDDING_JAR ANDROIDX_ANNOTATION_JAR; do
    if [ -z "${!var:-}" ]; then
        echo "error: $var is not set. See the comments at the top of this script." >&2
        exit 2
    fi
done

rm -rf "$OUT"
mkdir -p "$OUT"

# kotlinc on Windows is a .bat and cannot read MSYS-style /c/... paths, which is
# exactly what $PWD gives you under Git Bash. No-op everywhere else.
winpath() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

# An argfile avoids the shell mangling the ';'-separated classpath on Windows.
ARGS="$OUT/args.txt"
{
    printf -- "-classpath\n"
    printf '"%s;%s;%s"\n' \
        "$(winpath "$ANDROID_JAR")" \
        "$(winpath "$FLUTTER_EMBEDDING_JAR")" \
        "$(winpath "$ANDROIDX_ANNOTATION_JAR")"
    printf -- "-d\n"
    printf '"%s"\n' "$(winpath "$OUT")"
    for f in "$SRC"/*.kt; do printf '"%s"\n' "$(winpath "$f")"; done
} >"$ARGS"

echo "==> compiling the Android updater against the real Flutter + Android APIs"
"$KOTLINC" "@$ARGS"

count=$(find "$OUT" -name '*.class' | wc -l | tr -d ' ')
if [ "$count" -eq 0 ]; then
    echo "error: no classes produced" >&2
    exit 1
fi
echo "compiled $count classes, no errors"
