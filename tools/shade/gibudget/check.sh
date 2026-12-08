#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
# Offline check of path-traced lighting's quality levels and frame budget (GiBudget.java, pure logic): compiles that one
# source with GiBudgetCheck and runs it. No game, no GPU, no Gradle build needed.
#   tools/shade/gibudget/check.sh [OUT_DIR]
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../../.."
OUT="${1:-${TMPDIR:-/tmp}/gibudgetcheck}"
JH="${JAVA_HOME:-$(/usr/libexec/java_home 2>/dev/null || true)}"
JAVAC="${JH:+$JH/bin/}javac"
JAVA="${JH:+$JH/bin/}java"
mkdir -p "$OUT/classes"
"$JAVAC" -d "$OUT/classes" "$ROOT/metal/src/main/java/mcopt/metal/shade/GiBudget.java" "$HERE/GiBudgetCheck.java"
"$JAVA" -ea -cp "$OUT/classes" mcopt.metal.shade.GiBudgetCheck
