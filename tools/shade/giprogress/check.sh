#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
# Offline check of the path-tracing progress bar's fill (GiProgress.java, pure logic): compiles that one source with
# GiProgressCheck and runs it. No game, no GPU, no Gradle build needed.
#   tools/shade/giprogress/check.sh [OUT_DIR]
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../../.."
OUT="${1:-${TMPDIR:-/tmp}/giprogresscheck}"
JH="${JAVA_HOME:-$(/usr/libexec/java_home 2>/dev/null || true)}"
JAVAC="${JH:+$JH/bin/}javac"
JAVA="${JH:+$JH/bin/}java"
mkdir -p "$OUT/classes"
"$JAVAC" -d "$OUT/classes" "$ROOT/metal/src/main/java/mcopt/metal/shade/GiProgress.java" "$HERE/GiProgressCheck.java"
"$JAVA" -ea -cp "$OUT/classes" mcopt.metal.shade.GiProgressCheck
