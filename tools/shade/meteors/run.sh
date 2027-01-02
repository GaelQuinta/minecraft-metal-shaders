#!/bin/sh
# Copyright 2026 mcopt-shade contributors
#
# Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
# License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
# law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
# OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
# limitations under the License.
#
# Counts the meteor showers offline (MeteorStats.java, on the mod's own ShadeMeteors): births, meteors on screen, gaps and
# the CPU time of a frame's build, per model. Needs a build (./gradlew :metal:build) and JDK 25. No GPU, no game.
#   tools/shade/meteors/run.sh [minutes, 30] [models, abcd] [-Dmcopt.shade.meteorShower.rate=... and the like]
#   tools/shade/meteors/run.sh check     no meteor switches on or off in flight, each streak is inside its cone (OK lines)
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/mcopt-meteors.XXXXXX")"
CP="$ROOT/metal/build/classes/java/main"
JAVABIN="${JAVA_HOME:+$JAVA_HOME/bin/}"
MIN="${1:-30}"
MODELS="${2:-abcd}"
if [ $# -gt 0 ]; then shift; fi
if [ $# -gt 0 ]; then shift; fi
"${JAVABIN}javac" -cp "$CP" -d "$OUT" "$HERE/MeteorStats.java"
"${JAVABIN}java" "$@" -cp "$CP:$OUT" mcopt.metal.shade.MeteorStats "$MIN" "$MODELS"
