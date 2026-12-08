#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
# What a feature jar changes against a base jar, for the off state (path tracing off, or the feature's switches off):
#   tools/shade/gioffcheck/jarcheck.sh BASE.jar FEATURE.jar
# Lists every entry that differs or exists in one jar only, and fails when
#   - a shared shader (an mcopt/shade/*.metal file that is not ptgi_*) differs once its MCOPT_GI blocks are removed
#     (unifdef -UMCOPT_GI, and the two helper defines that exist only under it, as in run.sh): the renderer without path
#     tracing would compile other text;
#   - a class outside the GI module's own files differs, unless listed in JARCHECK_ALLOW (space-separated class names,
#     e.g. "ShadeEntity DynLights"): such a class runs without path tracing and must be read for its off path;
#   - anything else outside mcopt/shade/ptgi_*, the GI classes and the native library differs.
# The native library always differs between builds; the native files' off paths are read in review (PTGI_ISOLATION.md).
set -eu
[ $# -eq 2 ] || { echo "usage: $0 BASE.jar FEATURE.jar" >&2; exit 2; }
OUT="${TMPDIR:-/tmp}/jarcheck.$$"
mkdir -p "$OUT/a" "$OUT/b"
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$OUT"' EXIT
unzip -q "$1" -d "$OUT/a"
unzip -q "$2" -d "$OUT/b"
fail=0
for f in $( (cd "$OUT/a" && find . -type f; cd "$OUT/b" && find . -type f) | sort -u); do
	a="$OUT/a/$f" b="$OUT/b/$f"
	if [ -f "$a" ] && [ -f "$b" ] && cmp -s "$a" "$b"; then continue; fi
	name="${f#./}"
	case "$name" in
		natives/*) echo "NOTE native     $name (read its off paths in review)" ;;
		mcopt/shade/ptgi_*|mcopt/shade/ptgi.metal) echo "OK   GI shader  $name" ;;
		mcopt-metal-shade-ptgi.mixins.json) echo "OK   GI mixins  $name" ;;
		mcopt/shade/lang/*.json) echo "NOTE text      $name (translations)" ;;
		mcopt/shade/*.metal)
			same=0
			if [ -f "$a" ] && [ -f "$b" ]; then
				unifdef -UMCOPT_GI -USO_GI_RECEIVER -UMCOPT_GI_ENTITY "$a" > "$OUT/x" || true # (unifdef exits 1 when it changed something)
				unifdef -UMCOPT_GI -USO_GI_RECEIVER -UMCOPT_GI_ENTITY "$b" > "$OUT/y" || true
				cmp -s "$OUT/x" "$OUT/y" && same=1
			fi
			if [ "$same" = 1 ]; then
				echo "OK   shared shader, off text = base: $name"
			else
				echo "FAIL shared shader differs without MCOPT_GI: $name"; fail=1
			fi ;;
		*.class)
			class=$(basename "$name" .class); class="${class%%\$*}"
			case "$class" in
				*Gi*|PathGi*|GiTestKey|GiCapture|TestScreenshot|ShadeEntityGeometry|ShadePlayerGeometry|ShadeEndColumns) echo "OK   GI class   $name" ;;
				*)
					if echo " ${JARCHECK_ALLOW:-} " | grep -q " $class "; then echo "NOTE allowed   $name (off path read in review)"
					else echo "FAIL class outside the GI module differs: $name"; fail=1; fi ;;
			esac ;;
		*) echo "FAIL other entry differs: $name"; fail=1 ;;
	esac
done
[ "$fail" = 0 ] && echo "OK   the off state differs from the base only where listed above" || exit 1
