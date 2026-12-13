#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
# Path tracing's shader compile times and the start-up warm-up's check (giwarm.m), offline (Apple M3 or newer; no game).
#   tools/shade/giwarm/run.sh [output dir]
# Every cold run is a copy of the tool with a process identity (bundle id) of its own, so Metal's shader cache, which it
# keeps per app, cannot hit: nobody's cache is read, changed or emptied. Each copy's own cache folder is removed afterwards.
# GIWARM_STEPS overrides the steps (giwarm.m); the default measures cold and warm and runs the warm-up's check.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../../.."
OUT="${1:-$(mktemp -d "${TMPDIR:-/tmp}/mcopt-giwarm.XXXXXX")}"
mkdir -p "$OUT"
SHADERS="$ROOT/metal/src/main/resources/mcopt/shade"
STAMP="$(date +%s)"
ID0="org.mcoptshade.giwarm.$STAMP"
cat > "$OUT/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>$ID0.00</string><key>CFBundleName</key><string>giwarm</string></dict></plist>
PLIST
clang -fno-objc-arc -mmacosx-version-min=15.0 -O2 ${GIWARM_CFLAGS:-} -framework Foundation -framework Metal -framework CoreGraphics \
	-framework ImageIO -weak_framework MetalFX -lcompression -sectcreate __TEXT __info_plist "$OUT/Info.plist" "$HERE/giwarm.m" -o "$OUT/giwarm"
CACHE="$(getconf DARWIN_USER_CACHE_DIR)"
rm -f "$OUT/n"
# A copy of the tool whose bundle id ends in a fresh two-digit number (same length: the plist is patched in place, then
# the copy is signed again).
fresh() {
	N=$(($(cat "$OUT/n" 2>/dev/null || echo 0) + 1)) # (a file: fresh runs in a subshell)
	echo "$N" > "$OUT/n"
	SUFFIX="$(printf '%02d' "$N")"
	python3 - "$OUT/giwarm" "$OUT/giwarm-$SUFFIX" "$ID0.00" "$ID0.$SUFFIX" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
old, new = sys.argv[3].encode(), sys.argv[4].encode()
assert data.count(old) == 1 and len(old) == len(new)
open(sys.argv[2], 'wb').write(data.replace(old, new))
PY
	chmod +x "$OUT/giwarm-$SUFFIX"
	codesign -s - -f "$OUT/giwarm-$SUFFIX" 2>/dev/null
	echo "$OUT/giwarm-$SUFFIX"
}
cleanup() {
	python3 - "$CACHE" "$ID0" <<'PY'
import os, shutil, sys
base, prefix = sys.argv[1], sys.argv[2] + '.'
for name in os.listdir(base):
    if name.startswith(prefix):
        shutil.rmtree(os.path.join(base, name), ignore_errors=True)
PY
}
trap cleanup EXIT
if [ -n "${GIWARM_STEPS:-}" ]; then
	"$(fresh)" "$SHADERS" $GIWARM_STEPS
	exit 0
fi
echo "== the census: later pipelines each quality level can ask for"
"$(fresh)" "$SHADERS" census
echo "== cold: the library alone"
"$(fresh)" "$SHADERS" library
echo "== cold: the preparation at user-initiated (before) and at utility (now), with game-like threads measuring how late their work runs"
"$(fresh)" "$SHADERS" probe=idle probe=user-initiated prepare
GIWARM_UTILITY=1 "$(fresh)" "$SHADERS" probe=utility prepare
echo "== cold: the preparation, then each later pipeline alone (a first launch); then the same process again (warm)"
T="$(fresh)"
"$T" "$SHADERS" prepare variants
"$T" "$SHADERS" prepare variants
echo "== cold: the warm-up at the title screen (ultra), then a first world's pipelines must all come from the cache"
"$(fresh)" "$SHADERS" probe=warm-up warmed=4
echo "== the binary archive (mcopt.shade.ptgi.test.archive): written by a cold first world, then read by a new identity"
python3 -c "import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$OUT/archive"
"$(fresh)" "$SHADERS" archive="$OUT/archive" build=3 save
"$(fresh)" "$SHADERS" archive="$OUT/archive" build=3
