#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0 (LICENSE).
# Headless checks of the TAAU passes (no game): builds taatest.m against the jar build's libmcmetal.dylib.
#   tools/shade/taatest/run.sh                 correctness: plain vs TAAU error against a 4x4 supersampled truth
#   tools/shade/taatest/run.sh perf [W H S]    GPU time of the TAAU passes (default 3024 1964 0.67; TAASTILL=1: the still camera's
#                                              path, TAASTILL=2: with the still cycle)
#   tools/shade/taatest/run.sh cost off|on|plants [shader ...]   compare HDR resolves, 1920x1080 -> 2560x1440
#   tools/shade/taatest/run.sh moments         HDR edges, terraces, leaf history, parallax, DH reprojection and missed highlights
#   tools/shade/taatest/run.sh crease          coverage, lighting changes and geometry rejection across 23 jitter phases
#   tools/shade/taatest/run.sh compile         both shader variants build and run (validate.sh calls this)
#   tools/shade/taatest/run.sh ripple [S ...]  a still camera at each scale (default 1.0 0.8 0.67 0.55), without / with
#                                              mcopt.shade.taa.stillCycle: the settled picture's ripple, its ghosting after a
#                                              change, the trail behind a moving ball (TAAHDR=1 for the variant the game runs)
# Needs: ./gradlew :metal:build (or :metal:compileNative) first, clang.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="${TMPDIR:-/tmp}/mcopt-taatest"
mkdir -p "$OUT"
if [ "$1" = crease ] || [ "$1" = moments ]; then
	clang -fobjc-arc -O2 -framework Foundation -framework Metal "$HERE/crease.m" -o "$OUT/crease"
	fixture="$HERE/crease.metal"
	if [ "$1" = moments ]; then fixture=moments; fi
	exec "$OUT/crease" "$ROOT/metal/src/main/resources/mcopt/shade/taa.metal" "$fixture"
fi
LIB="$ROOT/metal/build/natives/natives"
clang -fno-objc-arc -O1 -arch arm64 -I"$ROOT/metal/src/main/native" -framework Foundation -framework Metal "$HERE/taatest.m" "$LIB/libmcmetal.dylib" \
	-Wl,-rpath,"$LIB" -o "$OUT/taatest"
if [ "$1" = compile ]; then
	exec "$OUT/taatest" "$ROOT/metal/src/main/resources/mcopt/shade/taa.metal" compile
fi
if [ "$1" = cost ]; then
	case "$2" in off|on|plants) mode="$2";; *) echo "cost off|on|plants [shader ...]" >&2; exit 2;; esac
	shift 2
	if [ "$#" = 0 ]; then set -- "$ROOT/metal/src/main/resources/mcopt/shade/taa.metal"; fi
	export TAAHDR=1 NOOUT=1
	for still in 2 0; do
		for round in 1 2 3; do
			for shader do
				echo "$mode $still $round $shader"
				TAASTILL=$still "$OUT/taatest" "$shader" perf 2560 1440 0.75 "$mode"
			done
		done
	done
	exit 0
fi
if [ "$1" = perf ]; then
	exec "$OUT/taatest" "$ROOT/metal/src/main/resources/mcopt/shade/taa.metal" perf "${2:-3024}" "${3:-1964}" "${4:-0.67}"
fi
if [ "$1" = mobghost ]; then
	shift
	exec "$OUT/taatest" "$ROOT/metal/src/main/resources/mcopt/shade/taa.metal" mobghost "$@"
fi
if [ "$1" = ripple ]; then
	shift
	exec "$OUT/taatest" "$ROOT/metal/src/main/resources/mcopt/shade/taa.metal" ripple "$@"
fi
exec "$OUT/taatest" "$ROOT/metal/src/main/resources/mcopt/shade/taa.metal" correct
