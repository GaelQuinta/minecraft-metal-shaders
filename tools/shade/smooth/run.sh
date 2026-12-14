#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
# Natural terrain's corner offsets and smooth normals (OwnSmooth, realistic phases 3b/3c) on made-up worlds: flat ground,
# a straight step, a diagonal terrace, two neighbouring sections of a hilly world with trunks (their shared corners must
# agree, or a seam shows in the shading), a trunk's foot, and the octahedral code own/terrain.metal decodes.
#   ./gradlew :metal:build && tools/shade/smooth/run.sh [OUT_DIR]
# Last line "smooth: ALL OK". No game is launched. SmoothCheck writes the cells' classes itself, so no game code runs, but
# the JVM's verifier loads the game classes OwnSmooth's signatures name: the deobfuscated 26.3 jar the build leaves in
# Loom's cache is put on the classpath (MC_JAR overrides it). Proves the field and the normals; says nothing about the picture.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="${1:-$(mktemp -d "${TMPDIR:-/tmp}/mcopt-smoothcheck.XXXXXX")}"
mkdir -p "$OUT/classes"
JSPECIFY="$(find "$HOME/.gradle/caches" -name 'jspecify-*.jar' ! -name '*sources*' | head -1)"
MC="${MC_JAR:-$(find "$HOME/.gradle/caches/fabric-loom" -name 'minecraft-merged-deobf-26.3.jar' | head -1)}"
[ -n "$MC" ] || { echo "smooth: no minecraft-merged-deobf-26.3.jar in Loom's cache (build first, or set MC_JAR)"; exit 2; }
CP="$ROOT/metal/build/classes/java/main:$JSPECIFY:$MC"
JAVABIN="${JAVA_HOME:+$JAVA_HOME/bin/}"
"${JAVABIN}javac" -cp "$CP" -d "$OUT/classes" "$HERE/SmoothCheck.java"
"${JAVABIN}java" -cp "$OUT/classes:$CP" mcopt.metal.own.SmoothCheck
