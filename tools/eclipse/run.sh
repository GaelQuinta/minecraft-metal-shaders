#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
# Eclipse survey: counts the eclipses of every type over many game days under many settings, running the game's own LunarOrbit
# (and LunarEphemeris) on a plain JVM with three stubs for the game classes it names. Needs a JDK (javac), nothing else.
#
#   tools/eclipse/run.sh [days [name-filter [output-file]]]
#   tools/eclipse/run.sh 400000                         everything, to the terminal
#   tools/eclipse/run.sh 400000 realistic out.md        only the scenarios with "realistic" in their name
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../../metal/src/main/java/mcopt/metal/shade"
OUT="${TMPDIR:-/tmp}/mcopt-eclipse"
rm -rf "$OUT" && mkdir -p "$OUT"
if command -v javac >/dev/null 2>&1; then JAVAC="javac"; else JAVAC="java -m jdk.compiler/com.sun.tools.javac.Main"; fi
$JAVAC -d "$OUT" "$SRC/LunarOrbit.java" "$SRC/LunarEphemeris.java" \
	"$HERE/stubs/mcopt/metal/shade/Live.java" "$HERE/stubs/mcopt/metal/shade/ShadeLook.java" "$HERE/stubs/mcopt/metal/shade/ShadeSky.java" \
	"$HERE/EclipseSurvey.java"
java -cp "$OUT" mcopt.metal.shade.EclipseSurvey "$@"
