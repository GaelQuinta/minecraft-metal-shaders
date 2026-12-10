#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
# Glowing ores bounce volume (mcopt.shade.oreGlow): the mod's own OreVolume and the real shade_cl_ore, outside the game.
# A pass (last line "orevolume: ALL OK") proves that a frame's partial updates leave the volume as a flood of the whole box
# would, wherever the shading can read it (a walk, block changes, sections read late, a random flight), that the volume holds
# the light of the first flood's rule (4 steps of the whole box, no cut: the look to keep) wherever one kind of ore lights a
# cell, and at most the cut less where kinds mix, that the shading reads each cell at its own place and ends its light where
# the volume stops being right, and prints what the updates cost on the GPU. It says nothing else about the picture.
# Scenario.java is the Java half, orevolume.m the GPU half.
# Build first (./gradlew :metal:build); JAVA_HOME = a JDK 25.
# Usage: tools/shade/orevolume/run.sh [SX SY SZ]   (the three: another volume size to try, e.g. 144 96 144)
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
METAL="$HERE/../../../metal"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/mcopt-orevolume.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
JAVABIN="${JAVA_HOME:+$JAVA_HOME/bin/}"
CP="$METAL/build/classes/java/main"
"${JAVABIN}javac" -cp "$CP" -d "$OUT" "$HERE/Scenario.java"
clang -fobjc-arc -O2 -framework Foundation -framework Metal "$HERE/orevolume.m" -o "$OUT/orevolume"
"${JAVABIN}java" -cp "$CP:$OUT" Scenario "$METAL/src/main/resources/mcopt/shade/colorlight.metal" "$HERE/probe.metal" "$@" | "$OUT/orevolume"
