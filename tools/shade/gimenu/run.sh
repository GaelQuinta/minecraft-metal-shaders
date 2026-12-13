#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
# The Path-traced lighting pages without the game (README.md): their checks (GiMenuCheck, with and without the developer
# switch, and fit.py for the label widths), the pages as text (GiMenu), or every setting as a reset leaves it by quality level
# (GiMenuValues, for diffing two trees). Needs the mod's classes from ./gradlew :metal:build, the Minecraft jar and its
# libraries from Gradle's Fabric Loom cache; no window, no GPU, no game launched.
#   tools/shade/gimenu/run.sh [check|page|values] [-Dkey=value ...]      (check is the default)
#     -Dmcopt.shade.ptgi.dev=true       the developer rows too (as the game with that flag; check runs both)
#     -Dmcopt.shade.preset=quality      the shader preset (the level "Same as shaders" follows; default balanced)
#     -Dgimenu.config=<mcopt.properties> page: the settings of a config file, as the game loads them at start
#   GIMENU_CLASSES=<dir> reads another build's classes (values: an older tree's, to diff against).
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
MODE=check
case "${1:-}" in check|page|values) MODE=$1; shift ;; esac
CLASSES="${GIMENU_CLASSES:-$ROOT/metal/build/classes/java/main}:$ROOT/metal/build/resources/main"
VERSION=$(sed -n 's/^minecraft_version=//p' "$ROOT/gradle.properties")
LOOM="$HOME/.gradle/caches/fabric-loom"
GAME="$LOOM/minecraftMaven/net/minecraft/minecraft-merged-deobf/$VERSION/minecraft-merged-deobf-$VERSION.jar"
[ -f "$GAME" ] || { echo "no $GAME: run ./gradlew :metal:build" >&2; exit 2; }
[ -f "${GIMENU_CLASSES:-$ROOT/metal/build/classes/java/main}/mcopt/metal/shade/ShadeGiOptions.class" ] || { echo "no build: run ./gradlew :metal:build" >&2; exit 2; }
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
CP="$CLASSES:$GAME:$LIBS"
JH="${JAVA_HOME:-$(/usr/libexec/java_home 2>/dev/null || true)}"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/gimenu.XXXXXX")"
trap 'rm -r "$OUT"' EXIT
case "$MODE" in
	values) SRC="$HERE/GiMenuValues.java"; MAIN=GiMenuValues ;;
	page) SRC="$HERE/GiMenu.java"; MAIN=GiMenu ;;
	check) SRC="$HERE/GiMenuCheck.java"; MAIN=GiMenuCheck ;;
esac
"${JH:+$JH/bin/}javac" -nowarn -cp "$CP" -d "$OUT/classes" "$SRC"
# (run from OUT: the game's classes may write a logs folder into the working directory)
run() {
	name=$1
	shift
	(cd "$OUT" && "${JH:+$JH/bin/}java" -Dmcopt.shade=true -Dmcopt.shade.experimental=true "$@" -cp "$OUT/classes:$CP" "mcopt.metal.shade.$MAIN" "$OUT/labels-$name.tsv")
}
if [ "$MODE" != check ]; then
	run "$MODE" "$@"
	exit
fi
status=0
run player "$@" || status=1
run dev -Dmcopt.shade.ptgi.dev=true "$@" || status=1
cat "$OUT"/labels-*.tsv > "$OUT/labels.tsv"
python3 "$HERE/fit.py" "$OUT/labels.tsv" "$GAME" || status=1
[ $status = 0 ] && echo "gimenu: PASS" || echo "gimenu: FAIL"
exit $status
