#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
# Checks that path-traced GI stays out of the renderer while it is off (docs/dev/PTGI_ISOLATION.md). No game, no GPU:
#   tools/shade/gioffcheck/run.sh [base]              base: the commit a change is measured against (default: merge-base
#                                                     with upstream/main or origin/main: what a GI branch adds to main)
#   tools/shade/gioffcheck/run.sh base reference      also: with MCOPT_GI defined, the shared shaders are the reference commit's code
#   GIOFF_SINCE=<commit> tools/shade/gioffcheck/run.sh   also lists each later commit that changed GI's side of a shared
#                                                     shader (fences.py): for review after the author's own commits
# Path tracing is part of main, so base may have GI fences of its own: the comparisons remove them from both sides. Against a
# commit from before path tracing (0e44a746, the merge base of PR #81) this is the original check.
# 1. The presentation, pacing and dynamic-resolution files, the base terrain shader, ShadeOptions.java, every mixin and every
#    mixin config that exists in base are byte-identical to base (GI's own mixins are new files in their own package and config).
# 2. Every shared shader, with its MCOPT_GI blocks removed (unifdef -U), is byte-identical to base's with its own removed:
#    without the define the compiler is given the same text as base gives it; and no GI name is left outside a fence.
# 3. The sway that traced grass uses (ptgi_plant_sway.metal) is the terrain shader's in this tree, statement for statement.
# 4. The developer aids (the "(test)" key bindings, the GI scene capture and its natives, the unattended screenshot and its
#    settings-page tour and flip, the test camera, the reference image, the flicker meter, the particle and player-model
#    readouts, and the options page's trials and developer views) are reached only through ShadeExperimental.PTGI_DEV
#    (-Dmcopt.shade.ptgi.dev=true, itself only with PTGI on).
# Needs: git, unifdef (Xcode command line tools).
set -eu
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$ROOT"
BASE="${1:-$(git merge-base HEAD upstream/main 2>/dev/null || git merge-base HEAD origin/main)}"
REFERENCE="${2:-}"
SHADE=metal/src/main/resources/mcopt/shade
fails=0
ok() { printf 'OK   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
strip() { unifdef "$@" || [ $? -eq 1 ]; }   # unifdef exits 1 when it removed something
# comments, indentation and blank lines aside (for the comparisons that are about code, not bytes)
code() { sed -e 's|//.*$||' -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//' | grep -v '^$' || true; }
# comments removed, their line breaks kept (so grep -n still names the shader's own lines): a GI name in a comment is prose
nocomments() { perl -0pe 's{//[^\n]*|/\*.*?\*/}{ my $m = $&; $m =~ s/[^\n]//g; $m }gse'; }

echo "base $(git rev-parse --short "$BASE")"
for f in metal/src/main/native/mcmetal.m metal/src/main/native/mcxdr.m metal/src/main/java/mcopt/metal/MetalSurface.java \
	metal/src/main/java/mcopt/metal/MetalEncoder.java metal/src/main/java/mcopt/metal/Native.java metal/src/main/java/mcopt/metal/Latency.java \
	metal/src/main/java/mcopt/metal/shade/taa/DynamicResolution.java metal/src/main/resources/mcopt/own/terrain.metal \
	metal/src/main/java/mcopt/metal/own/OwnTerrain.java metal/src/main/java/mcopt/metal/shade/ShadeOptions.java; do
	if git diff --quiet "$BASE" -- "$f"; then ok "untouched       $f"; else fail "modified        $f"; fi
done
# every mixin and mixin config of base: one line for all of them, plus one per file that changed
# (GI's own package and config are in base once path tracing is in main: they are GI's files, not shared ones)
mixins=$( (git ls-tree -r --name-only "$BASE" -- metal/src/main/java/mcopt/metal/mixin; git ls-tree --name-only "$BASE" -- metal/src/main/resources/ | grep '\.mixins\.json$') \
	| grep -vE '/mixin/ptgi/|/mcopt-metal-shade-ptgi\.mixins\.json$' || true)
before=$fails
for f in $mixins; do
	if git diff --quiet "$BASE" -- "$f"; then :; else fail "modified        $f"; fi
done
[ "$fails" -eq "$before" ] && ok "untouched       all $(echo "$mixins" | wc -l | tr -d ' ') mixins and mixin configs of base"

shared=$(grep -lE '^[[:space:]]*#[[:space:]]*if(n?def)?[[:space:]].*MCOPT_GI' "$SHADE"/*.metal | grep -v '/ptgi' || true)
for f in $shared; do
	if ! git cat-file -e "$BASE:$f" 2>/dev/null; then fail "not in base     $f"; continue; fi
	a=$(mktemp) b=$(mktemp)
	strip -UMCOPT_GI -USO_GI_RECEIVER -UMCOPT_GI_ENTITY "$f" > "$a"
	git show "$BASE:$f" | strip -UMCOPT_GI -USO_GI_RECEIVER -UMCOPT_GI_ENTITY > "$b"
	if cmp -s "$a" "$b"; then ok "off = base      $f"; else fail "off differs     $f"; fi
	# GI's names must not survive the removal: a GI line outside its fence (left by a merge, or moved by an edit). Code only:
	# a comment outside the fence may mention GI's names (a shared effect explaining how it sits next to GI)
	if nocomments < "$a" | grep -nE '\b(gi[A-Z_][A-Za-z0-9_]*|Gi[A-Z][A-Za-z0-9_]*|ptgi[A-Za-z0-9_]*|MCOPT_GI|SO_GI_RECEIVER)\b' > "$b"; then
		fail "GI code outside an MCOPT_GI fence in $f: $(head -3 "$b" | tr '\n' ' ')"
	fi
	rm -f "$a" "$b"
	# the two helper defines must not exist without MCOPT_GI, or removing their blocks above would prove nothing
	if strip -UMCOPT_GI "$f" | grep -qE '#[[:space:]]*define[[:space:]]+(SO_GI_RECEIVER|MCOPT_GI_ENTITY)'; then fail "helper define outside MCOPT_GI in $f"; fi
done
# shaders the change must not have touched at all without a fence
for f in $(git diff --name-only --diff-filter=M "$BASE" -- "$SHADE" metal/src/main/resources/mcopt/own | grep '\.metal$' | grep -v '/ptgi'); do
	case " $(echo $shared) " in *" $f "*) ;; *) fail "modified without an MCOPT_GI fence: $f" ;; esac
done
# MCOPT_GI is defined in front of GI's own sources only (ShadeMsl.GI_DEFINE, mctaa.m's GI variant), never in a shader file
if grep -rnE '#[[:space:]]*define[[:space:]]+MCOPT_GI\b' "$SHADE" metal/src/main/resources/mcopt/own >/dev/null; then fail "a shader file defines MCOPT_GI itself"; else ok "no shader file defines MCOPT_GI"; fi
# ... and in code only at ShadeMsl.GI_DEFINE and mctaa.m's GI variant; GI_DEFINE goes in front of GI's own sources only
defs=$(grep -rlF '#define MCOPT_GI\n' metal/src/main/java metal/src/main/native | sort | tr '\n' ' ')
uses=$(grep -rlw 'GI_DEFINE' metal/src/main/java | sort | tr '\n' ' ')
if [ "$defs" = "metal/src/main/java/mcopt/metal/shade/ShadeMsl.java metal/src/main/native/mctaa.m " ] \
	&& [ "$uses" = "metal/src/main/java/mcopt/metal/shade/ShadeEntity.java metal/src/main/java/mcopt/metal/shade/ShadeMsl.java metal/src/main/java/mcopt/metal/shade/ShadePixelGi.java " ]; then
	ok "MCOPT_GI is put in front of GI sources only (ShadeMsl.GI_DEFINE, mctaa.m)"
else fail "MCOPT_GI defined or used somewhere new: $defs| $uses"; fi

# 3. the sway copy against the terrain shader's own lines as they are in this tree (the author may change his sway after base)
squeeze() { sed -n '/rooted plants: weight by height/,/^[[:space:]]*return d;/p' | code | tr -d ' \t\n'; }
# (the terrain's TAA-only statements left out: its sway marker swA and last frame's sway, plantStep, which traced grass never needs)
taaOnly() { grep -vE '^[[:space:]]*((if \(trackStep\) )?swA = |float st = sw\.prev|float4 pp = |float2 dirP = |float frontP = |float wobP = |plantStep = )' || true; }
own=$(taaOnly < metal/src/main/resources/mcopt/own/terrain.metal | squeeze | sed -e 's/float(o\.pos\.y)/opposite.y/g' -e 's/float2(o\.pos\.xz)/opposite.xz/g')
gi=$(squeeze < "$SHADE/ptgi_plant_sway.metal")
if [ -n "$own" ] && [ "$own" = "$gi" ]; then ok "traced plant sway = the terrain shader's"; else fail "ptgi_plant_sway.metal no longer matches own/terrain.metal's sway"; fi

# 4. the developer aids behind -Dmcopt.shade.ptgi.dev=true
JAVA=metal/src/main/java/mcopt/metal
if grep -qF 'DEV_KEY = "mcopt.shade.ptgi.dev"' "$JAVA/shade/ShadeExperimental.java" \
	&& grep -qE 'PTGI_DEV = PTGI && Boolean\.getBoolean\(DEV_KEY\);' "$JAVA/shade/ShadeExperimental.java"; then
	ok "PTGI_DEV is -Dmcopt.shade.ptgi.dev=true on top of PTGI"
else fail "ShadeExperimental.PTGI_DEV is not mcopt.shade.ptgi.dev on top of PTGI"; fi
if grep -qE '"\.PathGiScreenshotMixin"\)\) return mcopt\.metal\.shade\.ShadeExperimental\.PTGI_DEV;' "$JAVA/mixin/ptgi/PtgiMixinPlugin.java"; then
	ok "PathGiScreenshotMixin (TestScreenshot) is applied only with PTGI_DEV"
else fail "PtgiMixinPlugin applies PathGiScreenshotMixin without PTGI_DEV"; fi
# every call into an aid from outside its own files tests PTGI_DEV on the same line (the screenshot's mixin: gated above)
calls=$(grep -rnE 'GiCapture\.|GiTestKey\.all\(|new GiTestKey\(|TestScreenshot\.|GiTestCamera\.' "$JAVA" \
	| grep -vE '/(GiCapture|GiTestKey|TestScreenshot|GiTestCamera|PathGiScreenshotMixin)\.java:' | grep -vE '^[^:]*:[0-9]+:[[:space:]]*(\*|//|/\*)' \
	| grep -v 'ShadeExperimental\.PTGI_DEV' || true)
if [ -z "$calls" ]; then ok "every call into GiCapture, GiTestKey, TestScreenshot and GiTestCamera tests PTGI_DEV"; else fail "aid reached without PTGI_DEV: $calls"; fi
# the aids that are properties read every frame: each read tests PTGI_DEV on the same line (the reference image and its
# bounces, the flicker meter, the particles' readout, the player model's placement colour, log and stats)
reads=$(grep -rnE 'Live\.[a-z]\((GiTestKey\.REFERENCE\b|FLICKER_KEY\b|TRANSLUCENTS \+ "\.particleDebug"|DEBUG\b|LOG\b)|playerGeometry\.stats' "$JAVA/shade" \
	| grep -vE '^[^:]*:[0-9]+:[[:space:]]*(\*|//|/\*)' | grep -v 'ShadeExperimental\.PTGI_DEV' \
	| grep -v 'referenceOn ? Live\.i(GiTestKey\.REFERENCE_BOUNCES' || true)
if [ -z "$reads" ]; then ok "the reference image, flicker meter, particle and player-model readouts test PTGI_DEV"; else fail "aid property read without PTGI_DEV: $reads"; fi
# the options page: its developer section (trials, developer views) is laid out only with PTGI_DEV; without it a row of it
# shows only while its own property is set (a setting made by hand stays in reach), and none of its options (but Show
# timings, which a player may want as F3's times) is in a section laid out without it. DEVELOPER is named four times: its
# definition, the gate, the rows shown while set, and the page's reset list.
OPT="$JAVA/shade/ShadeGiOptions.java"
dev=$(sed -n '/static final Object\[\] DEVELOPER = {/,/^[[:space:]]*};/p' "$OPT" | sed -n 's/^[[:space:]]*\([A-Z_][A-Z_0-9]*\),$/\1/p' | grep -vx 'SHOW_TIMINGS' || true)
uses=$(grep -c 'DEVELOPER' "$OPT" || true)
gate=$(grep -A1 -E '^[[:space:]]*if \(ShadeExperimental\.PTGI_DEV\) \{$' "$OPT" | grep -cE '^[[:space:]]*items\.addAll\(List\.of\(DEVELOPER\)\);$' || true)
set=$(grep -cE 'for \(Object o : DEVELOPER\) \{$' "$OPT" || true)
setonly=$(grep -cE 'instanceof ShadeOption opt && opt != SHOW_TIMINGS && System\.getProperty\(opt\.key\) != null\) \{$' "$OPT" || true)
[ "$set" -eq 1 ] && [ "$setonly" -eq 1 ] || gate=0
leaks=""
for o in $dev; do
	n=$(grep -cE "^[[:space:]]*$o,\$" "$OPT" || true)
	[ "$n" -eq 1 ] || leaks="$leaks $o"
done
if [ -n "$dev" ] && [ "$uses" -eq 4 ] && [ "$gate" -eq 1 ] && [ -z "$leaks" ]; then ok "the options page's trials and developer views show only with PTGI_DEV, or while their property is set"
else fail "options page: developer section laid out without PTGI_DEV, or its options elsewhere:$leaks (DEVELOPER uses $uses, gate $gate)"; fi
# the "(test)" bindings are made only there (the page's "(test)" trials: in its developer section, checked above), and the
# capture's natives are bound only by GiCapture (nothing native starts one)
testopts=$(grep -nF '(test)"' "$OPT" | sed -n 's/^[0-9]*:[[:space:]]*static final ShadeOption \([A-Z_0-9]*\) =.*/\1/p')
stray=""
for o in $testopts; do echo "$dev" | grep -qx "$o" || stray="$stray $o"; done
tests=$(grep -rnF '(test)"' "$JAVA" | grep -vE '/(GiTestKey|GiCapture|ShadeGiOptions)\.java:' | grep -vE '^[^:]*:[0-9]+:[[:space:]]*(\*|//|/\*)' || true)
tests="$tests$(grep -nF '(test)"' "$OPT" | grep -v 'static final ShadeOption' | sed "s|^|$OPT:|" || true)$stray"
natives=$(grep -rlE 'mc_gicap_(begin|poll|stop)' metal/src/main/java | grep -v '/GiCapture\.java$' || true)
starts=$(grep -rnE 'mc_gicap_(begin|poll|stop)\(' metal/src/main/native | grep -vE '^[^:]*:[0-9]+:(int|void) mc_gicap_' | grep -vE '^[^:]*:[0-9]+:[[:space:]]*//' || true)
if [ -z "$tests$natives$starts" ]; then ok "the (test) bindings and the capture's natives live in GiTestKey and GiCapture only"
else fail "a (test) binding or capture entry elsewhere: $tests $natives $starts"; fi

if [ -n "$REFERENCE" ]; then
	echo "reference $(git rev-parse --short "$REFERENCE")"
	for f in $shared; do
		a=$(mktemp) b=$(mktemp)
		# (taa.metal: with ptgi_taa.metal where it is included, as its GI variant is compiled)
		strip -DMCOPT_GI "$f" | awk -v inc="$SHADE/ptgi_taa.metal" '/^#include "ptgi_taa.metal"/ { while ((getline line < inc) > 0) print line; next } { print }' | code > "$a"
		git show "$REFERENCE:$f" | code > "$b"
		if cmp -s "$a" "$b"; then ok "on = reference  $f"; else fail "on differs      $f"; fi
		rm -f "$a" "$b"
	done
fi
if [ -n "${GIOFF_SINCE:-}" ]; then
	# Neither a pass nor a fail: the commits since GIOFF_SINCE that changed what the GI variants compile (a line inside a
	# fence, or an original that a fence's #else keeps for the off state). Each needs reading: does GI's side still agree?
	python3 "$ROOT/tools/shade/gioffcheck/fences.py" "$ROOT" "$GIOFF_SINCE" HEAD
fi
[ "$fails" -eq 0 ] && echo "OK   path-traced GI is fenced off" || { echo "FAIL $fails check(s)"; exit 1; }
