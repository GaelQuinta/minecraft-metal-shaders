#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
# The GI textures the water and glass shader reads (shade_own_fs in terrain_own.metal: the traced light under water, the
# traced water and glass mirrors, the refracted view, the water columns, the translucent light volume) reach it. Every
# shaded render encoder gets the water module's bindings and then the others' (ShadeBindings.bind: shade globals, water,
# dynamic and coloured lights), so a later fragment texture at one of these slots takes the GI texture's place and the
# shader reads that one instead: the traced mirror then shows nothing, and no step that composes in the fixture sees it.
# Checks, from the sources: mc_water_bind (mcwater.m) binds each at the slot the shader declares, and no other native
# file binds a fragment texture at any of those slots. No GPU, no game.
#   tools/shade/gipixelcheck/slots.sh <repository root>
set -eu
ROOT="${1:?repository root}"
SHADER="$ROOT/metal/src/main/resources/mcopt/shade/terrain_own.metal"
WATER="$ROOT/metal/src/main/native/mcwater.m"
fails=0 slots=""
# shader argument : what mc_water_bind passes for it
for pair in waterGi:traced waterReflect:mirror waterRefract:bent waterColumns:columns glassReflect:glass \
	'glassInfo:mc_gipixel_glass_info()' translucentGi:translucent; do
	name=${pair%%:*} bound=${pair#*:}
	declared=$(grep -oE "[[:space:]]$name \[\[texture\([0-9]+\)" "$SHADER" | grep -oE '[0-9]+' | sort -u)
	given=$(grep -F "setFragmentTexture:$bound atIndex:" "$WATER" | grep -oE 'atIndex:[0-9]+' | grep -oE '[0-9]+' | sort -u)
	if [ -z "$declared" ] || [ "$(echo "$declared" | wc -l)" -ne 1 ]; then
		echo "FAIL $name: no single texture slot declared in terrain_own.metal (${declared:-none})"; fails=$((fails + 1)); continue
	fi
	if [ "$given" != "$declared" ]; then
		echo "FAIL $name: terrain_own.metal reads texture($declared), mc_water_bind binds $bound at ${given:-nothing}"; fails=$((fails + 1))
	fi
	slots="$slots $declared"
done
for n in $slots; do
	others=$(grep -nE "setFragmentTexture:.*atIndex:$n\]" "$ROOT"/metal/src/main/native/*.m | grep -v "^$WATER:" || true)
	if [ -n "$others" ]; then
		echo "FAIL fragment texture $n is a GI water/glass slot, also bound by:"
		echo "$others" | sed "s|^$ROOT/|    |"
		fails=$((fails + 1))
	fi
done
if [ "$fails" -ne 0 ]; then echo "FAIL the GI textures of the water and glass shader: $fails problem(s)"; exit 1; fi
echo "PASS the GI textures of the water and glass shader keep their fragment slots (textures$(echo "$slots" | sed 's/ /, /g; s/^,//')): bound by mc_water_bind where terrain_own.metal reads them, by nothing else"
