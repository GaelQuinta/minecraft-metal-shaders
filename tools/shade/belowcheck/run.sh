#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
# The water's surface seen from below (water.metal shadeWaterBelow), run on this Mac's GPU over a flat surface: Snell's window and
# its opening (mcopt.shade.water.snell, issue #218), and another mod's sky in the window and in the water's mirror (ForeignSky,
# issue #216). Build first. Also compiles the translucent stage's variants whole.
# Usage: tools/shade/belowcheck/run.sh [OUT_DIR]    BASELINE_JAR=<an earlier build's jar>: the default must draw its exact bits.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="${1:-$(mktemp -d "${TMPDIR:-/tmp}/mcopt-belowcheck.XXXXXX")}"
mkdir -p "$OUT/classes"
CACHE="$HOME/.gradle/caches/modules-2/files-2.1"
DEPS="$(find "$CACHE/org.joml/joml" "$CACHE/org.jspecify" -name '*.jar' ! -name '*sources*' ! -name '*javadoc*' | tr '\n' ':')"
# LWJGL (jar + its macOS natives), for what the packing classes load: LWJGL_DIR, else PrismLauncher's libraries, else the
# official launcher's (which keeps the natives beside the jar)
for LW in "${LWJGL_DIR:-}" "$HOME/Library/Application Support/PrismLauncher/libraries/org/lwjgl" "$HOME/Library/Application Support/minecraft/libraries/org/lwjgl"; do
  [ -f "$LW/lwjgl/3.4.3/lwjgl-3.4.3.jar" ] || continue
  for j in "$LW/lwjgl/3.4.3/lwjgl-3.4.3.jar" "$LW/lwjgl-natives-macos-arm64/3.4.3/lwjgl-natives-macos-arm64-3.4.3.jar" "$LW/lwjgl/3.4.3/lwjgl-3.4.3-natives-macos-arm64.jar"; do
    if [ -f "$j" ]; then DEPS="$DEPS$j:"; fi
  done
  break
done
CP="$ROOT/metal/build/classes/java/main:$ROOT/metal/src/main/resources:$DEPS"
JAVABIN="${JAVA_HOME:+$JAVA_HOME/bin/}"
"${JAVABIN}javac" -cp "$CP" -d "$OUT/classes" "$HERE/BelowDump.java" "$HERE/BelowChecks.java" "$HERE/../clouds/CloudPreviewFrames.java"
"${JAVABIN}java" --enable-native-access=ALL-UNNAMED -Dmcopt.shade=true -cp "$OUT/classes:$CP" BelowDump "$OUT/src"
"${JAVABIN}java" --enable-native-access=ALL-UNNAMED -Dmcopt.shade=true -cp "$OUT/classes:$CP" CloudPreviewFrames "$OUT/frames" 480 480 .4 1 noon_up >/dev/null
"${JAVABIN}java" --enable-native-access=ALL-UNNAMED -Dmcopt.shade=true -cp "$OUT/classes:$CP" BelowChecks
if [ -n "${BASELINE_JAR:-}" ]; then
	"${JAVABIN}java" --enable-native-access=ALL-UNNAMED -Dmcopt.shade=true -cp "$OUT/classes:$BASELINE_JAR:$DEPS" BelowDump "$OUT/baseline" probe
fi
clang -fobjc-arc -O1 -framework Foundation -framework Metal "$HERE/../pipecheck.m" -o "$OUT/pipecheck"
clang -fobjc-arc -O2 -framework Foundation -framework Metal "$HERE/check.m" -o "$OUT/check"
ls "$OUT"/src/*.metal | xargs -P 4 -I{} sh -c '"$0" compile "$1" >/dev/null && echo "OK compile $(basename "$1")"' "$OUT/pipecheck" {}
"$OUT/check" "$OUT/src" "$OUT/frames" "$HERE/probe.metal" ${BASELINE_JAR:+"$OUT/baseline"}
