#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
# Offline checks of the sky's weather maths (no game): the coherent weather (CloudWeather: biomes, the hour, the clouds
# gathering before rain and breaking up after it) and the rainbow's state (weather.Rainbow). Build first (./gradlew :metal:build).
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="${1:-$(mktemp -d "${TMPDIR:-/tmp}/mcopt-weathercheck.XXXXXX")}"
mkdir -p "$OUT/classes"
JOML="$(find "$HOME/.gradle/caches/modules-2/files-2.1/org.joml/joml" -name 'joml-*.jar' ! -name '*sources*' | head -1)"
CP="$ROOT/metal/build/classes/java/main:$ROOT/metal/src/main/resources:$JOML"
JAVABIN="${JAVA_HOME:+$JAVA_HOME/bin/}"
"${JAVABIN}javac" -cp "$CP" -d "$OUT/classes" "$HERE"/*.java
for c in CoherentWeatherCheck RainbowCheck DryBiomeCheck; do
  "${JAVABIN}java" -Dmcopt.shade=true -cp "$CP:$OUT/classes" "$c"
done
