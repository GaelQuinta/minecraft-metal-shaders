#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
# How the path tracer's section scan classifies every block state of the game (SceneBlocks.java): build the classes first
# (./gradlew :metal:build), then
#   tools/shade/gipixelcheck/blocks.sh [OUT_DIR]
# The game jar and its libraries come from Gradle's Fabric Loom cache. No window, no GPU, no game launched.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../../.."
OUT="${1:-${TMPDIR:-/tmp}/sceneblocks}"
JH="${JAVA_HOME:-$(/usr/libexec/java_home 2>/dev/null || true)}"
VERSION="$(sed -n 's/^minecraft_version=//p' "$ROOT/gradle.properties")"
LOOM="$HOME/.gradle/caches/fabric-loom"
GAME="$(find "$LOOM/minecraftMaven" -name "minecraft-merged-deobf-$VERSION.jar" | head -1)"
[ -n "$GAME" ] || { echo "FAIL no minecraft-merged-deobf-$VERSION.jar in $LOOM: run ./gradlew :metal:build"; exit 1; }
LIBS="$(python3 - "$LOOM/$VERSION/mojang_minecraft_info.json" <<'PY'
import glob, json, os, sys
jars = []
for lib in json.load(open(sys.argv[1]))['libraries']:
    if 'artifact' not in lib.get('downloads', {}): continue
    allowed = True
    for rule in lib.get('rules', []):
        if rule.get('os', {}).get('name') in (None, 'osx'): allowed = rule['action'] == 'allow'
    if not allowed: continue
    group, name, version = lib['name'].split(':')[:3]
    found = glob.glob(os.path.expanduser(f'~/.gradle/caches/modules-2/files-2.1/{group}/{name}/{version}/*/{name}-{version}.jar'))
    if found: jars.append(found[0])
print(':'.join(jars))
PY
)"
CP="$ROOT/metal/build/classes/java/main:$GAME:$LIBS"
mkdir -p "$OUT/classes"
OUT="$(cd "$OUT" && pwd)"
"$JH/bin/javac" -nowarn -d "$OUT/classes" -cp "$CP" "$HERE/SceneBlocks.java"
# The game's logger prefixes standard output and its warnings go to standard error. Run from OUT: the game writes a logs
# folder into the working directory.
status=0
cd "$OUT"
"$JH/bin/java" -cp "$OUT/classes:$CP" mcopt.metal.shade.SceneBlocks > "$OUT/sceneblocks.txt" 2>/dev/null || status=$?
sed 's/^\[[0-9:]*\] \[main\/INFO\]: \[STDOUT\]: //' "$OUT/sceneblocks.txt"
exit $status
