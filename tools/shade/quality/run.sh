#!/bin/sh
# Run after ./gradlew :metal:build. No game directory or saved world is used.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
CLASSES="${QUALITY_CLASSES:-$ROOT/metal/build/classes/java/main}:$ROOT/metal/build/resources/main"
VERSION=$(sed -n 's/^minecraft_version=//p' "$ROOT/gradle.properties")
LOOM="$HOME/.gradle/caches/fabric-loom"
GAME="$LOOM/minecraftMaven/net/minecraft/minecraft-merged-deobf/$VERSION/minecraft-merged-deobf-$VERSION.jar"
[ -f "$GAME" ] || { echo "no $GAME: run ./gradlew :metal:build" >&2; exit 2; }
[ -f "${QUALITY_CLASSES:-$ROOT/metal/build/classes/java/main}/mcopt/metal/shade/ShadeQuality.class" ] || { echo "no build: run ./gradlew :metal:build" >&2; exit 2; }
# The game's libraries (joml, gson, ...), found as tools/shade/gipixelcheck/blocks.sh finds them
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
# Loom often caches only the classes. Point LWJGL_NATIVES at the matching macOS arm64 core natives jar if needed.
if [ -z "${LWJGL_NATIVES:-}" ]; then
	LWJGL_VER="$(python3 - "$LOOM/$VERSION/mojang_minecraft_info.json" <<'PY'
import json, sys
for lib in json.load(open(sys.argv[1]))['libraries']:
    parts = lib['name'].split(':')
    if len(parts) == 3 and parts[0] == 'org.lwjgl' and parts[1] == 'lwjgl':
        print(parts[2])
        break
PY
)"
	LWJGL_DIRS="
$HOME/.gradle/caches/modules-2/files-2.1/org.lwjgl/lwjgl
$HOME/Library/Application Support/PrismLauncher/libraries/org/lwjgl/lwjgl
$HOME/Library/Application Support/PrismLauncher/libraries/org/lwjgl/lwjgl-natives-macos-arm64
$HOME/Library/Application Support/minecraft/libraries/org/lwjgl/lwjgl
$HOME/Library/Application Support/minecraft/libraries/org/lwjgl/lwjgl-natives-macos-arm64
"
	if [ -n "$LWJGL_VER" ]; then
		LWJGL_NATIVES="$(printf '%s\n' "$LWJGL_DIRS" | while IFS= read -r d; do
			[ -d "$d" ] && find "$d" \( -name "lwjgl-$LWJGL_VER-natives-macos-arm64.jar" -o -name "lwjgl-natives-macos-arm64-$LWJGL_VER.jar" \) 2>/dev/null
		done | head -1)"
	fi
	if [ -z "${LWJGL_NATIVES:-}" ]; then
		LWJGL_NATIVES="$(printf '%s\n' "$LWJGL_DIRS" | while IFS= read -r d; do
			[ -d "$d" ] && find "$d" \( -name 'lwjgl-*-natives-macos-arm64.jar' -o -name 'lwjgl-natives-macos-arm64-*.jar' \) 2>/dev/null
		done | sort -V | tail -1)"
	fi
fi
[ -f "$LWJGL_NATIVES" ] || { echo "Set LWJGL_NATIVES to the macOS arm64 LWJGL core natives jar" >&2; exit 2; }
CP="$CLASSES:$GAME:$LIBS:$LWJGL_NATIVES"
JH="${JAVA_HOME:-$(/usr/libexec/java_home 2>/dev/null || true)}"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/quality.XXXXXX")"
trap 'rm -r "$OUT"' EXIT
"${JH:+$JH/bin/}javac" -nowarn -cp "$CP" -d "$OUT/classes" "$HERE/QualityCheck.java"
LIB="$ROOT/metal/build/natives/natives"
clang -fno-objc-arc -O1 -arch arm64 -I"$ROOT/metal/src/main/native" -framework Foundation -framework Metal "$HERE/maps.m" "$LIB/libmcmetal.dylib" -Wl,-rpath,"$LIB" -o "$OUT/maps"
"$OUT/maps" "$ROOT/metal/src/main/resources/mcopt/shade/shadow.metal"
cd "$OUT"
"${JH:+$JH/bin/}java" --enable-native-access=ALL-UNNAMED -Dorg.lwjgl.system.allocator=system -Dmcopt.shade=false -Dmcopt.shade.preset=balanced -cp "$OUT/classes:$CP" mcopt.metal.shade.QualityCheck disabled
"${JH:+$JH/bin/}java" --enable-native-access=ALL-UNNAMED -Dorg.lwjgl.system.allocator=system -Dmcopt.shade=true -Dmcopt.shade.lean=false -Dmcopt.shade.drsFps=120 -Dmcopt.shade.preset=balanced -cp "$OUT/classes:$CP" mcopt.metal.shade.QualityCheck
