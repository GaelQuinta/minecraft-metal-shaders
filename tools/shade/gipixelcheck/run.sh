#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
# The offline suite for path-traced GI (README.md): builds the fixtures against the mod's native GI code and the shipped
# shaders and traces small scenes built in code whose answer is known. Exit 0 proves the light transport, the denoisers,
# the GI-only pipeline variants and the capture round trip on this GPU; it says nothing about frame time in the game.
#   tools/shade/gipixelcheck/run.sh [--quick] [output dir]   (Apple M3 or newer; no game is launched)
# GI_JOBS, GI_KEEP_GOING, GI_PASSES and the step options: steps.sh.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../../.."
QUICK="${GI_QUICK:-}"
if [ "${1:-}" = --quick ]; then QUICK=1; shift; fi
OUT="${1:-$(mktemp -d "${TMPDIR:-/tmp}/mcopt-gipixel.XXXXXX")}"
mkdir -p "$OUT"
build() {
    steps_built "$1" && return
    [ -n "${GI_NO_BUILD:-}" ] && [ -x "$OUT/$1" ] && return # programs already built into the output directory
    clang -fno-objc-arc -mmacosx-version-min=15.0 -O2 \
        -framework Foundation -framework Metal -framework CoreGraphics -framework ImageIO -weak_framework MetalFX -lcompression "$HERE/$1.m" -o "$OUT/$1"
}
. "$HERE/steps.sh"
# The quick tier's smaller statistical runs (README, "Quick tier"): each still fails on a gross break.
QUICK_SPECK_SCENES="porch-railing blocked-300x five-lamps-blocked glowing-blocks random-0"
QUICK_MEAN="GI_MEAN_BATCHES=8" QUICK_MEAN_RESTARTS="GI_MEAN_BATCHES=24"
QUICK_SPECKS_STRICT="GI_SPECK_SEEDS=2 GI_SPECK_FRAMES=64" QUICK_STEADY="GI_STEADY_SEEDS=2"
[ -n "${GI_TIMING_ONLY:-}" ] || steps_build_all check exterior conductor geometry entities fasttrace replay
# The suite, once for each pass of GI_PASSES (steps.sh). Its lines keep the indentation they had before it was a function.
suite() {
build check
step ${GI_TIMING_ONLY:+--alone} --long "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" "${GI_WIDTH:-320}" "${GI_FILTER:-denoise}" "${GI_DIVISOR:-2}"
if [ -z "${GI_TIMING_ONLY:-}" ]; then
    # Background preparation hands over the pipelines that the first traced frame uses, with and
    # without the absorption march, and a non-finite path sample stores no light.
    step --same-switches GI_PREPARE_ONLY=1 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade"
    # In the game, preview kernels, polished mirrors and the paired-bounce and many-light pipelines compile off the render
    # thread, the frame drawing as with the switch off meanwhile; a synchronous compile is counted as a stall.
    # (quick: cheap, and the only check of the background compile)
    step --same-switches GI_ASYNC_ONLY=1 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade"
    # No game frame waits for a pipeline: a change of switches is held until its pipelines are built, and every drawn frame
    # equals the synchronous one.
    step --same-switches GI_ASYNC_SWAP_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute 2
    # A first moving light (a torch taken in hand) is drawn on the frame it appears: its pipelines were built beforehand.
    step --same-switches GI_ASYNC_SWAP_ONLY=held GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute 2
    # The timing readout's stage stamps leave the image unchanged and fit inside the frame's GPU time.
    for filter in compute denoise; do
        step --alone GI_STAGE_TIMES=1 GI_TIMING_ONLY=1 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 "$filter" 2
    done
    for divisor in 4 3 2.5 2 1; do
        step GI_RAILS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute "$divisor"
    done
    for first in 16382 65534; do
        step GI_RAILS_ONLY=1 GI_RAIL_FIRST="$first" GI_RAIL_CLOSE=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute 4
    done
    step GI_RAIL_SEAMS=1 GI_RAILS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 denoise 4
    step GI_ALTERNATE_MODEL_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 2
    step GI_STEADY_LIGHT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 2
    # Remembered emitters (GI_TRY_LIGHT_MEMORY) return the same light as ordinary sampling:
    # over a long run, in the first frames after a reset, and while slots still change hands.
    step --quick "$QUICK_MEAN" GI_MEMORY_MEAN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    step --quick "$QUICK_MEAN_RESTARTS" GI_MEMORY_MEAN_ONLY=1 GI_MEAN_RESTARTS=1 GI_MEAN_PATHS=1 GI_MEAN_FRAMES=32 GI_MEAN_BATCHES=96 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    step --quick "$QUICK_MEAN_RESTARTS" GI_MEMORY_MEAN_ONLY=1 GI_MEAN_RESTARTS=1 GI_MEAN_PATHS=8 GI_MEAN_FRAMES=32 GI_MEAN_BATCHES=96 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    # The GI flicker meter equals flashWindow and a CPU replica, reads zero when static, changes nothing.
    step GI_FLICKER_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 compute 2
    # No test switch adds bright specks to a held view: the porch, the flash scenes and random scenes
    # at the game's trace grid, each switch against none over the same seeds. In six parts of every sixth scene, which
    # run side by side (a scene's result does not depend on the others); the quick tier watches five scenes for less time.
    for part in 0 1 2 3 4 5; do
        step --long --same-switches --full GI_SPECKS=1 GI_SPECK_PART=$part/6 GI_SPECK_SEEDS=3 GI_SPECK_FRAMES=256 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    done
    step --long --same-switches --quick-only GI_SPECKS=1 GI_SPECK_SCENE="$QUICK_SPECK_SCENES" GI_SPECK_SEEDS=2 GI_SPECK_FRAMES=64 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    # The filter trial (GI_TRY_FILTER) restarts no history of a held view by chance: under the stricter rule it adds no
    # specks to the porch, nor flicker at thin columns, and it still follows moving lights.
    step --long --same-switches --quick "$QUICK_SPECKS_STRICT" GI_SPECKS=1 GI_SPECK_STRICT=1 GI_SPECK_TRY=32 GI_SPECK_SCENE=porch GI_SPECK_SEEDS=4 GI_SPECK_FRAMES=256 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    step --same-switches GI_ROBUST_ONLY=1 GI_ROBUST_CASES=tl GI_ROBUST_ASSERT=1 GI_TRY=32 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 2
    # The detail switch (mcopt.shade.ptgi.test.detail): in a lamp-lit room and a moonlit yard, against a converged reference,
    # the compute filter's blur falls by 30% or more while the mean stays and no specks are added; the first second after
    # a reset and a light change and a camera pan are measured beside it. Then the same speck rule on the porch, the flash
    # scenes and random scenes (long: the complete run's; GI_DETAIL_ONLY is the quick tier's check).
    step --long GI_DETAIL_ONLY=1 GI_DETAIL_ASSERT=1 GI_TIMING_ONLY=1 GI_HEIGHT=400 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 640 compute 2
    step --long --same-switches --full GI_SPECKS=1 GI_SPECK_DETAIL=1 GI_SPECK_SEEDS=3 GI_SPECK_FRAMES=256 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    # The young-history switch (mcopt.shade.ptgi.test.youngClamp, on in the game): in the first 64 frames after a reset, in a
    # lamp-lit room, the night porch and a dark room lit through one open block and a slit, the compute filter's specks
    # against a many-path reference halve while the mean stays within 2% and the lit patches within 1%; in those and a room
    # lit by glowing blocks the first frame after the reset shows the reference's mean within 5%.
    step --same-switches GI_YOUNG_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=400 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 640 compute 2
    # The young-history prototypes (mcopt.shade.ptgi.test.youngPrior and youngPaths, off by default): in the lamp-lit room,
    # with the prior on the frames from the 16th after a restart are the switch-off frames up to rounding and the light of
    # a torch removed unseen is gone by then; neither moves the settled mean by 1%; the young paths add none in the 4 frames
    # after a dynamic-resolution resize and double after a reset. (youngcompare.h; its figures: README)
    # A jump's two scenes (the 32-block centre, then the whole 64-block scene): keeping the history through the growth
    # lowers the deviation from the settled image by a quarter and keeps the settled mean; with a lamp beyond the centre, the
    # whole scene published for the landing frame keeps the floor it lights at 0.9 of settled or more. (youngcompare.h)
    step --full GI_YOUNG_ONLY=1 GI_YOUNG_COMPARE=1 GI_YC_GROW=1 GI_YC_DOOR=1 GI_YC_GROW_ASSERT=1 GI_YOUNG_RUNS=2 GI_TIMING_ONLY=1 GI_HEIGHT=400 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 640 compute 2
    step --full GI_YOUNG_ONLY=1 GI_YOUNG_COMPARE=1 GI_YC_ASSERT=1 GI_YOUNG_RUNS=1 GI_YOUNG_SCENES=room GI_YC_CASES=restart,stale GI_YC_CONFIGS=none,A,B,A+B GI_YOUNG_REFERENCE=64 GI_TIMING_ONLY=1 GI_HEIGHT=400 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 640 compute 2
    # The young paths' budget (mcopt.shade.ptgi.test.youngPaths.budget) at 5%: from the third frame after a reset the added paths
    # stay within it, and the remedies keep the settled mean as without it.
    step --full GI_YOUNG_ONLY=1 GI_YOUNG_COMPARE=1 GI_YC_ASSERT=1 GI_YC_BUDGET=5 GI_YOUNG_RUNS=1 GI_YOUNG_SCENES=room GI_YC_CASES=restart,stale GI_YC_CONFIGS=none,A,B,A+B GI_YOUNG_REFERENCE=64 GI_TIMING_ONLY=1 GI_HEIGHT=400 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 640 compute 2
    # Entity lights (mcopt.shade.ptgi.test.entityLights): with nothing tagged the switch changes no frame; a light walking at mob
    # speed is followed within 4 frames, where it goes and where it left; a one-frame and a half-second flash light the wall
    # on their own frames, leave it at its level and shorten no history; 64 moving lights stay finite and lose no light.
    # (quick: the feature's one check, a few seconds)
    step GI_ENTITY_LIGHTS=1 GI_ENTITY_ASSERT=1 GI_TIMING_ONLY=1 GI_HEIGHT=128 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 192 compute 2
    # The many-light switch (GI_TRY_MANY_LIGHTS, mask 2) adds no specks under the stricter rule: among 64 lanterns, at a lava
    # pool and a glowstone wall with posts between them and the wall, and at the porch; and with few lights it keeps the mean.
    # (quick: the many-light scenes with the strict rule's shorter run and the mean; the porch line is the complete run's)
    step --long --same-switches --quick "$QUICK_SPECKS_STRICT" GI_SPECKS=1 GI_SPECK_STRICT=1 GI_SPECK_TRY=2 GI_SPECK_MANY=1 GI_SPECK_SCENE=many GI_SPECK_SEEDS=3 GI_SPECK_FRAMES=256 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    step --long --same-switches --full GI_SPECKS=1 GI_SPECK_STRICT=1 GI_SPECK_TRY=2 GI_SPECK_SCENE=porch GI_SPECK_SEEDS=3 GI_SPECK_FRAMES=256 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    step --quick "$QUICK_MEAN" GI_MEAN_TRY=2 GI_MEMORY_MEAN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    # The per-texel steady history limit: under a held sky the frames are the same bit for bit with it on and off; while
    # the sky rises, a lamp-lit room keeps its specks and sky-lit texels follow the sky as closely as before.
    # In its three parts side by side (steady.h): the rooms, the dawn lag, the turning sun.
    for part in r d s; do
        step --long --quick "$QUICK_STEADY" GI_STEADY_SKY=1 GI_STEADY_PARTS=$part GI_TIMING_ONLY=1 GI_HEIGHT=400 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 640 compute 2
    done
    # A redstone clock hidden behind a lit wall republishes the scene every few frames without changing its light: the
    # wall keeps its history and stillness, while a visible edit still restarts it.
    step GI_HIDDEN_EDITS=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # A door turning in a doorway between a lit room and a darker one: receivers that cannot see it keep their history, the
    # light it changes arrives within the edit's 24 frames, and the wall settles at the level of a run started in the new state.
    step GI_DOOR_EDITS=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # The light edits switch (mcopt.shade.ptgi.test.lightEdits): a lamp removed or placed shows its change within a few frames,
    # receivers walled off from it keep their history, a lamp on a clock leaves the receivers it barely lights theirs, and
    # frames without an edit are the same bit for bit with the switch. (quick: the feature's one check)
    step GI_LIGHT_EDITS=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # A placed light that changes restarts only the receivers that can see it beyond 12 blocks (mcopt.shade.ptgi.test.lampEditReach):
    # a lamp sealed in the stone going out restarts at most 1% of a dim view (all of it without the switch), and the room's
    # own lamp is followed no later (lampreach.h).
    step GI_LAMP_REACH_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # A window filled with joined fences passes the sky and sun its gaps allow, lone posts more, a solid wall none.
    step GI_FENCE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # Furniture traced as its outline boxes: a face on its box (a hopper's) and a model inside it (a bell's) are lit as with no
    # body, the wall behind a body is still shaded, and a shelf's back is as dark as the room it faces where no light reaches it.
    step GI_FURNITURE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # Time of day and weather, with the inputs the mod's own ShadeSky gives (Weather.java, beside a copy of it): the moon
    # through a roof opening against the analytic answer at a full and a new moon; a new-moon dusk, a dawn and storms by
    # day and night through the filter without a history restart, lamp-lit texels keeping their history and the light
    # followed within 4% or 8 frames; and the moon adds no specks to the night scenes. Each table goes to a file of its own,
    # since side by side the steps run after all of them are written. (quick: the full moon and the dusk table)
    javac -d "$OUT/weather" "$ROOT/metal/src/main/java/mcopt/metal/shade/ShadeSky.java" "$ROOT/metal/src/main/java/mcopt/metal/shade/ShadeGiSky.java" "$HERE/Weather.java"
    for phase in 0 4; do
        full=--full; [ $phase = 0 ] && full=""
        step $full GI_SOLAR_LIGHT="$(java -cp "$OUT/weather" Weather moon $phase)" GI_SOLAR_ONLY=1 GI_TIMING_ONLY=1 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    done
    n=0
    for table in "dusk 60 4" "dawn 60 0" "rain 60 day 0" "rain 20 night 4"; do
        n=$((n + 1))
        java -cp "$OUT/weather" Weather $table > "$OUT/weather-$n.txt"
        full=--full; [ $n = 1 ] && full=""
        step $full GI_WEATHER="$OUT/weather-$n.txt" GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    done
    step --long --same-switches --full GI_SPECK_MOON="$(java -cp "$OUT/weather" Weather moon 0)" GI_SPECKS=1 GI_SPECK_FUZZ=12 GI_SPECK_SEEDS=3 GI_SPECK_FRAMES=256 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    # Steps in the sky over a whole day (GI_SKYSTEPS_ONLY): ShadeSky's own outputs for every moon phase, with and without
    # rain, then the traced wall of a full and a new moon; today's steps (where the sun's scattering stops at sun height
    # -0.22) are recorded; with the sky blend (mcopt.shade.ptgi.test.skyBlend, which smooths only the fill the trace takes)
    # any step in the traced values fails, as does any change to the visible sky's outputs. The dusk and dawn
    # checks above run again with the blend on. (quick: the full moon's sweep with the blend, and the blended dusk)
    for phase in 0 1 2 3 4 5 6 7; do
        for rain in 0 0.5 1; do step --same-switches --full java -cp "$OUT/weather" Weather sweep $phase $rain blend; done
    done
    for phase in 0 4; do
        for blend in off blend; do
            java -cp "$OUT/weather" Weather sweep $phase 0 $blend > "$OUT/sweep-$phase-$blend.txt"
            full=--full; [ $phase = 0 ] && [ $blend = blend ] && full=""
            step $full GI_SKYSTEPS_ONLY="$OUT/sweep-$phase-$blend.txt" GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
        done
    done
    for table in "dusk 60 4" "dawn 60 0"; do
        n=$((n + 1))
        java -DskyBlend=true -cp "$OUT/weather" Weather $table > "$OUT/weather-$n.txt"
        full=--full; [ "$table" = "dusk 60 4" ] && full=""
        step $full GI_WEATHER="$OUT/weather-$n.txt" GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    done
    # Look switches that make traced light agree with the mod's own look: the traced open sky at the raster's tinted sky level
    # (mcopt.shade.ptgi.test.look.sky), and placed lights by the coloured-light rule of colorlight.metal (look.lamps, LookLamps.java).
    # (quick: all three, each a few seconds)
    step GI_LOOK_SKY_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # Clouds dim the traced sun by the raster's own cloud shadow (look.cloudSun): a full deck, broken cloud, and a clear sky bit for bit.
    step GI_LOOK_CLOUD_SUN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # Emitting cubes keep the raster's face colour under look.emitters, as primary lava does; other faces compose as before.
    step GI_LOOK_EMITTERS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    javac -d "$OUT/looklamps" "$ROOT/metal/src/main/java/mcopt/metal/shade/light/GiLampLight.java" "$HERE/LookLamps.java"
    step --same-switches java -cp "$OUT/looklamps" LookLamps "$ROOT/metal/src/main/resources/mcopt/shade/colorlight.metal"
    # Stained panes tint traced light as a block of their glass does (look.glassTint): the wall beside a sunlit floor patch takes
    # each pane's transmission channel by channel, neutral panes stay neutral, light only falls; LookGlass checks the Java rule.
    step GI_LOOK_GLASS_TINT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    javac -d "$OUT/lookglass" "$ROOT/metal/src/main/java/mcopt/metal/shade/GiGlassTint.java" "$HERE/LookGlass.java"
    step --same-switches java -cp "$OUT/lookglass" LookGlass "$ROOT/metal/src/main/resources/mcopt/shade/ptgi.metal"
    # Lamp reach (look.reach): its Java side on shade_m2.metal's own text (the author's cave torch), then placed light toward the
    # author's block-light curve at every distance, the same gain in every estimator, no ring round a lamp on open ground.
    javac -d "$OUT/lookreach" "$ROOT/metal/src/main/java/mcopt/metal/shade/light/GiLampReach.java" "$ROOT/metal/src/main/java/mcopt/metal/shade/Live.java" "$HERE/LookReach.java"
    step --same-switches java -cp "$OUT/lookreach" LookReach "$ROOT/metal/src/main/resources/mcopt/shade/shade_m2.metal"
    reach_cave=$(java -cp "$OUT/lookreach" LookReach "$ROOT/metal/src/main/resources/mcopt/shade/shade_m2.metal" | sed -n 's/^CAVE //p')
    step --same-switches GI_LOOK_REACH_ONLY=1 GI_LOOK_REACH_CAVE="$reach_cave" GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # Lamp light at night held near the author's (look.lampTotal): a lamp-lit hall over four albedos, closed and open to a moonlit
    # night, composed with the switch off, at 0 and on: walls from 2 to 8 blocks within 0.8 to 1.3 of his light with it.
    step GI_LOOK_TOTAL_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # The physical formulation (look.lampPower, look.bounceAlbedo, look.nightSky): the lamp power from a total-energy match in a
    # reference room against GiLampLight.MATCH and CAVE, the rule acting as plain reflectance, and over the hall grid the pool's
    # contrast, no runaway with the reflectance, the room within 0.6 to 2 of his, the night yard and caves no darker than today.
    step GI_LOOK_TOTAL_ONLY=1 GI_LOOK_TOTAL_PHYSICAL=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # Remembered bounces (GI_TRY_BOUNCE_REUSE) return the same light, alone and beside the light
    # memory, in every scene and in the same three regimes.
    for mask in 8 9; do
        step --quick "$QUICK_MEAN" GI_MEAN_TRY=$mask GI_MEMORY_MEAN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
        step --quick "$QUICK_MEAN_RESTARTS" GI_MEAN_TRY=$mask GI_MEMORY_MEAN_ONLY=1 GI_MEAN_RESTARTS=1 GI_MEAN_PATHS=1 GI_MEAN_FRAMES=32 GI_MEAN_BATCHES=96 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
        # (the longest of these, in two halves of the scenes side by side: flash scenes 0-4, then 5 on)
        for scenes in 0x1f 0xffffffe0; do
            step --long --quick "$QUICK_MEAN_RESTARTS" GI_MEAN_TRY=$mask GI_MEAN_SCENES=$scenes GI_MEMORY_MEAN_ONLY=1 GI_MEAN_RESTARTS=1 GI_MEAN_PATHS=8 GI_MEAN_FRAMES=32 GI_MEAN_BATCHES=96 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
        done
        # With the deep-bounce cache on they stay off (together the two brighten a bounce-lit ceiling).
        step --quick "$QUICK_MEAN" GI_MEAN_REUSE=1 GI_MEAN_TRY=$mask GI_MEMORY_MEAN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    done
    # A frame number traced again, or stepped back into an epoch already traced, starts the bounce memory empty.
    step GI_MEAN_EPOCH=1 GI_MEMORY_MEAN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    # Paired bounce lights (GI_TRY_SECOND_PAIR) return the same light and calm a wall lit across a lamp-lit room.
    # (quick: the feature's one check)
    step GI_PAIRED_BOUNCE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=160 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 240 raw 2
    step GI_TEXTURE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=96 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 160 compute 2
    step GI_FRAME_EDGE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=96 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 160 compute 2
    step GI_CUT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 1
    # The traced water mirror (mcopt.shade.ptgi.test.reflections) against a CPU reference of the mirrored pool; switched
    # off it leaves nothing behind, and a held jittered view gives the same mirror per phase. Its light at the hit against
    # the walls drawn directly from the mirrored eye, on screen and off, with no seams at block edges off screen; water
    # over waterlogged plants keeps its mirror. (quick: each feature below keeps its own check, as marked)
    step GI_WATER_REFLECT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # Refraction (mcopt.shade.ptgi.test.refraction): a point on a pool's bed appears where Snell's law puts it, from below
    # the window and total internal reflection, the refracted sun's shadow under water at (1 - F), off leaves nothing and
    # the frame unchanged, a held jittered view repeats with no specks. The caustics (.caustics) keep the light's mean.
    step GI_REFRACTION_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    step GI_CAUSTICS_ONLY=1 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade"
    # The reference image (mcopt.shade.ptgi.test.reference) is the exact mean of the raw frames, converges to a many-path
    # answer as one over the square root of the count, restarts on motion, edits and changes, and leaves nothing when off.
    step GI_REFERENCE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=96 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 160 compute 1
    step --full GI_REFERENCE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=128 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 192 compute 2
    # Light shafts (mcopt.shade.ptgi.test.shafts): a dark room with a hole in its roof against the closed-form integral
    # of the lit segment, no light where the sun is blocked, a closed roof only dims by the medium, switched off the frame
    # is the one before it was ever on, and a held jittered view adds no specks.
    step GI_SHAFTS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # Traced light on translucent surfaces and particles, and light through leaves (mcopt.shade.ptgi.test.translucents and
    # .leafLight): the light volume is the CPU's direct light in a torch-lit room and nothing in a partition's shadow, a
    # receiver reads it there, a held view repeats bit for bit, off nothing is kept and the frame is the same, a leaf canopy
    # passes on min(.5 x Leaf light x a, 1 - a) of the sun under it and visible leaves the same share of the sky at their far
    # face (nothing without the leaf switch), and the volume follows a torch placed or removed on the publishing frame.
    step GI_TRANSLUCENT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # Waving leaves: a sunlit leaf wall drawn off its rest plane by as much as the author's waving moves it, inward and
    # outward, keeps the share of receivers, the raw light and the composed frame of the wall at rest; leaf faces slid along
    # their plane both ways (side, top and bottom faces; alone, beside a leaf, beside a plank) leave no leaf texel within the
    # reach that is not a traced receiver and trace none beyond it, and a strip past two edges takes the nearer edge's leaf.
    step GI_FOLIAGE_SWAY_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # Traced light on glass panes (mcopt.shade.ptgi.test.paneLight): a pane between a torch-lit half and a dark half takes the
    # CPU's light on the torch's side and none on the dark side, as the walls beside it; a stained pane the same, with the
    # light through it tinted by its bar; under the sky its outside takes the sky and its inside, facing a black room, none;
    # only a pane's faces read a volume made for panes, and the GI frame does not depend on the switch.
    step GI_PANE_LIGHT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # Refraction, caustics, translucents and light through leaves on together over the pool with a glass column, leaves and a
    # torch: every frame exports all three, nothing non-finite, no specks in the refracted view, a held view repeats.
    step GI_PAIR_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # The handover from the near scene to the distant terrain (mcopt.shade.ptgi.test.farRange): along a corridor across the
    # near scene's face the light has no step and matches a 96-block scene, a recentre does not pop, no specks are added,
    # and where the two traces disagree the band ramps; switched off, the raster band at the face must show.
    step --long GI_FAR_RANGE=1 GI_FAR_ASSERT=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # Rough metal reflections (mcopt.shade.ptgi.test.roughReflections): unbiased against a CPU GGX reference at three
    # roughnesses, the mirror pass at roughness 0, nothing when off, no specks in a held view, no smear while sliding.
    step --long GI_ROUGH_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # The mirror and census parts again with the game's default fixed bits (guideWrite: the guides made without shader
    # write until the mirrors are asked for, then made again), about 2 seconds.
    step GI_ALSO=fixed GI_FIXED=1 GI_ROUGH_PARTS=rc GI_ROUGH_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # Light arriving in a dark room (a lamp lit by its edit, in a dim room, 4 frames after its edit, with no publication,
    # moving): the rough reflection reaches 90% of a history reset's within 16 frames, held and jittered; a lamp put out
    # leaves; a held view gains no bright texels, also through edits far from it, and a republished one stays as steady,
    # against the cap before the fix.
    step GI_ROUGH_PARTS=l GI_ROUGH_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # Mirror, polished and rough tiles side by side: a tile gains at most 1% of a neighbouring mirror's light, held and
    # sliding, and a textured metal (codes 6 to 8) is at most 5% noisier than with every filter step blind to roughness.
    step GI_ROUGH_PARTS=t GI_ROUGH_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # The motion part where the trace grid is not a whole fraction of the raster (40%, and an odd width at 50%): a held
    # reflection settles within a quarter texel of the reference, its history reprojected through the inverse map.
    step GI_ROUGH_PARTS=m GI_ROUGH_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2.5
    step GI_ROUGH_PARTS=m GI_ROUGH_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=301 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 481 compute 2
    # Built-in materials (mcopt.shade.ptgi.test.materials): with no pack, a dielectric and two metals reflect a lamp as the
    # CPU GGX reference does, sharper for the smoother class; nothing changes off the reflecting floor or for a matte class;
    # metal blocks keep their colour by day; a masked emitter glows only on its glowing texels and casts the uniform block's light.
    # (quick: the feature's one check)
    step --long GI_MATERIALS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # The same with look.emitters on (the visible face and cast light parts): a furnace's face stays the raster's, while magma,
    # which vanilla draws full-bright, keeps the materials' face (cracks glowing, crust lit, within 10% of the plain traced face).
    step GI_ALSO=lookemitters GI_MATERIALS_ONLY=1 GI_MATERIALS_PARTS=ld GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # The traced glass mirror (mcopt.shade.ptgi.test.reflections.glass): clear blocks and panes against a CPU reference of
    # the mirrored box, stained glass coded for the translucent pass, the blend into clear glass against its replica and
    # Schlick's Fresnel at three angles, the author's sky where a mirrored ray leaves the volume (against his shadeGlossy),
    # and the switches off leaving the frame unchanged.
    step GI_GLASS_REFLECT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # A glass wall filling a trace grid larger than the corner cache's old list length (480x300): no texel loses its light.
    step GI_GLASS_LIST_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 raw 2
    # The water and glass mirrors in motion at the 480x300 trace grid with the compute filter (mcopt.shade.ptgi.test.reflections
    # .history): strafing and turning at walking and running speed, the flicker beyond an antialiased converged reference's own
    # change falls by a fifth or more with the history, the error against that reference does not grow, a held view is no worse.
    step --long --full GI_GLASS_MOTION_ONLY=1 GI_GLASS_MOTION_ASSERT=1 GI_GLASS_MOTION_CASES=12 GI_GLASS_MOTION_VARIANTS=6 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    step --long --full GI_WATER_MOTION_ONLY=1 GI_GLASS_MOTION_ASSERT=1 GI_GLASS_MOTION_CASES=12 GI_GLASS_MOTION_VARIANTS=6 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    # The world-space light cache (mcopt.shade.ptgi.test.lightCache, stage 1; lightcache.h): off, no table and the same frames;
    # converged nodes within 3% of a path-traced reference in a lamp-lit room, a window room by day and a yard at night; a
    # closed white room holds its level over 2000 frames; after a torch is removed and a wall placed the changed nodes are
    # within 5% of the new reference by frames 16 and 24; a recentre and a growing scene keep the nodes, a new level empties
    # them. Then the water mirror in motion with its off-screen hits from the cache: held with the history no more flicker
    # than the corner cache, in motion no more, and no further from the reference.
    step --long GI_LIGHT_CACHE_ONLY=1 GI_LIGHT_CACHE_PARTS=gabcf GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # Its bounce part (.lightCache.bounce): in four scenes the traced image no further from a converged reference, no noisier,
    # the filtered frame changing no more held or strafing; the furnace room's closed form with two bounces at two bounce
    # strengths; a torch removed and a wall placed followed as fast as today's path; after a change of the daylight level
    # (dawn, dusk) the share of the traced light that is daylight stays today's path's.
    step --long GI_LIGHT_CACHE_ONLY=1 GI_LIGHT_CACHE_PARTS=hijl GI_LIGHT_CACHE_REFERENCE_FRAMES=512 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # The bounce part's refresh against the young paths' skip and the bounce lattice, from the shaders' own schedule: every
    # settled tile refreshes on a traced frame within 34 frames, and every lattice offset takes its share (quick: seconds).
    step GI_LIGHT_CACHE_ONLY=1 GI_LIGHT_CACHE_PARTS=m GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    step --long --full GI_LIGHT_CACHE_ONLY=1 GI_LIGHT_CACHE_PARTS=d GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    # Plants the trace leaves out take their ground's light from the cache (mcopt.shade.ptgi.test.plantGround; plantground.h): a
    # plant in a lamp's shadow goes dark like its ground, one beside the lamp keeps its light, an emissive layer and a hanging
    # plant are unchanged, the switch off changes no frame, an empty cache flashes nothing, a plant turned back to after its
    # nodes faded does not blink; a plant beside a step with a lamp on it keeps its light, one beside a bare step reads its
    # ground alone, plants on terraces come within 15% of their traced light. (quick: about half a minute)
    step GI_PLANT_GROUND_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # A lamp sealed in the ground switched on and off, and sealed edits, change no light at the plants: none blinks to its
    # raster light while the light cache starts its ground's nodes anew (part (m), after (a) to (g)). (quick: about 15 s)
    step GI_PLANT_GROUND_ONLY=1 GI_PG_EDITS=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # Plants moved a quarter block and swaying under the TAA's jitter at a ledge and a trench keep their own ground's light:
    # their blades over the column beside do not take its ground or the raster's light frame by frame (part (n)).
    step GI_PLANT_GROUND_ONLY=edges GI_PG_EDGES_ASSERT=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # The GI textures the water and glass shader reads reach it: mc_water_bind binds each where terrain_own.metal declares
    # it, and no other native binder (they bind after it on every shaded encoder) sets a fragment texture at those slots.
    step sh "$HERE/slots.sh" "$ROOT"
    # Every module's slots on a shaded encoder: no two global binders (shade globals, water, coloured and dynamic lights) share a
    # slot, own terrain's draw binds over them only where its stages read their own argument, and every slot they declare is bound.
    step python3 "$HERE/bindings.py" "$ROOT"
    # Function constants: what the native code sets by number is declared at that number, with the type set, in the library it
    # specialises; nothing unguarded is left unset; no number has two names.
    step python3 "$HERE/constants.py" "$ROOT"
    # The structs Java fills by byte offset (GiPixelParams, the GI cell record, GiParams, ShadeLook's offsets) against offsetof from
    # the real header and the shaders' structs, built into a small program here.
    step python3 "$HERE/layouts.py" "$ROOT" "$OUT/layouts"
    # Control bits packed in Java and unpacked by number: ShadeLook.giControl's components, bits, value field and thresholds,
    # control.x's switch bits against mcgi.h, and the GI ray flags on distinct bits.
    step python3 "$HERE/controlbits.py" "$ROOT"
    # The GI mixins' target classes, methods, descriptors and fields exist in the game jar Loom caches (SKIP without it).
    step python3 "$HERE/mixins.py" "$ROOT"
    # The player's model in the traced water mirror: two textured quads standing in the pool show at their place, colour
    # and light, the nearest of them and the terrain wins, holes pass, and every other texel and the frame are unchanged.
    step GI_PLAYER_POOL_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # A full-height figure in the mirror, in the water and at its edge, third and first person: head and feet where they stand.
    step --full GI_PLAYER_FIGURE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # The reflected player's block light and placement check.
    step --full GI_PLAYER_LOOK_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # The reflected player lit as terrain at the same place (sun, sky, lamp and bounce from the corner cache) and coloured
    # by its skin per channel; with "You in reflections" off the mirror loses it while the body stays in the light.
    step GI_PLAYER_LIT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # An unchanged player model reuses its structures, with the frames a fresh build gives.
    step GI_PLAYER_REUSE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # The player in GI's entity trace (playerInLight): the body's shadow and bounce, the player's own held light unblocked by
    # the model (another holder's light shadowed by it), the head left out
    # in first person, and nothing changed with the switch off.
    step GI_PLAYER_LIGHT_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # A moving entity's shadow from placed lamps (mcopt.shade.ptgi.test.entityShade, the option "Fast player shadows": off by
    # default in the game, so set on here; the other steps run with it off, as the game does): the player's model steps one block over
    # in front of a lamp, and the wall in its old and its new umbra comes 80% of the way within 8 frames (about 110 without
    # the switch), with 1, 2, 9 and 32 lamps in the room; prints the noise with it standing beside it.
    for lamps in 1 2 9 32; do
        step GI_PM_SHADE=1 GI_PM_LAMPS=$lamps GI_PLAYER_MOTION_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    done
    # Its noise: the box walking past the lamp (1 and 9 lamps) and standing with a swinging limb; at most 5% of the texels it
    # restarts may be ones whose own light did not change (86% walking before), and the texels its shadow does not reach flicker
    # no more than 1.25 times as much as while it stood (36 and 85 times before). And that the shadow is still followed: of
    # the texels whose light a frame changes by 10% or more, at least 55% restarted or shortened (none with the signal at 0),
    # and walking, the crossed texels' light at most 4 frames behind their direct light (14 to 21 with the signal at 0).
    # Each run first checks that the history shortens with the share of the light changed without a step (32 times at 1% before).
    for walk in GI_PW_LAMPS=1 GI_PW_LAMPS=9; do
        step GI_PW_SHADE=1 "$walk" GI_PW_LAG=4 GI_PW_FOLLOW=.55 GI_PW_SPURIOUS=.05 GI_PW_FLICKER=1.25 GI_PLAYER_WALK_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    done
    # A bright lamp behind the wall among the box's lamps leaves the share of the visible lamp's change as it is (it lit
    # nothing there: followed 0.47 before it was left out).
    step GI_PW_SHADE=1 GI_PW_HIDDEN=400 GI_PW_LAMPS=1 GI_PW_LAG=4 GI_PW_FOLLOW=.55 GI_PW_SPURIOUS=.05 GI_PW_FLICKER=1.25 GI_PLAYER_WALK_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    step GI_PW_SHADE=1 GI_PW_MODE=idle GI_PW_FOLLOW=.55 GI_PW_SPURIOUS=.05 GI_PW_FLICKER=1.25 GI_PLAYER_WALK_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # The player's sun shadow in first person (mcopt.shade.ptgi.test.playerSun): on the ground where two sun directions put
    # it, on the frame the model is set; none with the switch off or in third person.
    step GI_PLAYER_SUN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # The ground under the player's feet in first person (mcopt.shade.ptgi.test.playerFeet): lit as the open ground in the
    # shade, unchanged in third person, the sun shadow's root no darker than the shadow beside it, a lamp's shadow of the body
    # starting at the footprint's edge.
    step GI_PLAYER_SUN_FEET=1 GI_PLAYER_SUN_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 compute 2
    # The player's model in the traced glass mirror: where the mirrored ray returns to the eye, and nowhere else; lit by the
    # corner cache at both glass scales.
    step GI_PLAYER_GLASS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # The reflected player as bright as terrain of its albedo in its place: glass (both scales) and water, night and day.
    step GI_PLAYER_MATCH_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    # Mobs and items in the traced water and glass mirrors (mcopt.shade.ptgi.test.reflections.mobs): where the geometry puts
    # them, on and off screen, as bright as terrain of their albedo, nothing else changed, the player hit once, steady.
    step GI_MIRROR_MOBS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=300 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 480 raw 2
    step GI_REUSE_EDITS=1 GI_TIMING_ONLY=1 GI_HEIGHT=96 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 144 raw 1
    # The Nether's traced ambient (mcopt.shade.ptgi.test.dimensions): exact on an open plane, a sealed cavern's floor and haze
    # against a CPU reference with nothing below the floor and no sky through a shaft, the lights' light unchanged; the End's
    # sky against its analytic answer; and no sky or sun in a sealed Overworld tunnel whose rays leave the volume.
    # (quick: the feature's one check)
    step GI_DIMENSIONS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 compute 2
    # Specular highlights (mcopt.shade.ptgi.test.highlights): the Java and Metal surface tables agree, the lobe reflects no
    # more light than it receives, a polished floor matches a CPU GGX reference under a torch and under the sun with nothing
    # in shadow, compose adds exactly the highlight image, a held view repeats per jitter phase and gains no specks, and the
    # moon's highlight stops at the raster's cap for the moon.
    step GI_HIGHLIGHTS_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 raw 2
    # Their GPU cost at the game's 480x300 trace grid, switch on against off (a line to read, not a check; time it alone).
    step --alone --full GI_HIGHLIGHTS_ONLY=1 GI_HIGHLIGHT_TIMING=1 GI_TIMING_ONLY=1 GI_HEIGHT=600 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 960 compute 2
    # The player's model for traced reflections: a known quad set in its own structure returns its distances, triangles,
    # texels, tints, holes and normals; a resolve with it set gives the same frame and keeps the main scene's instances.
    step GI_PLAYER_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 96 compute 2
    for divisor in 4 3 2.5 2 1; do
        step GI_ACTOR_COVERAGE_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=64 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 100 compute "$divisor"
    done
    build exterior
    step --same-switches "$OUT/exterior" "$ROOT/metal/src/main/resources/mcopt/shade"
    build conductor
    step --same-switches "$OUT/conductor" "$ROOT/metal/src/main/resources/mcopt/shade"
    build geometry
    step --same-switches "$OUT/geometry" "$ROOT/metal/src/main/resources/mcopt/shade"
    build entities
    step --same-switches "$OUT/entities" "$ROOT/metal/src/main/resources/mcopt/shade"
    # The shared absorption march returns the inlined march's frames in every scene and ray-pipeline variant, and in
    # scenes without glass or water the pipelines with the march compiled out (GI_RAY_NO_ABSORBERS) return them too.
    build fasttrace
    step --long --same-switches "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade"
    # The many-light switch keeps the mean at 4 to 576 lights, lowers noise at equal time where its direct light is, drops a
    # removed lamp from the next frame's trace, and gives the same frames in two processes (one step: the two processes
    # share a hash file). Both are the complete run's (the many-light mean line above is its quick check).
    step --long --same-switches --full "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade" manylights
    step --same-switches --full sh -c 'rm -f "$1/manylights.hash" && "$1/fasttrace" "$2" manyrepeat "$1/manylights.hash" && "$1/fasttrace" "$2" manyrepeat "$1/manylights.hash"' manyrepeat "$OUT" "$ROOT/metal/src/main/resources/mcopt/shade"
    # Surface light paths (mcopt.shade.ptgi.test.surfacePaths): light subpaths from surface emitters keep the mean in lava
    # scenes and under torches, cut the lava lake's noise by a third, and change no frame where nothing glows as a surface.
    # (quick: the feature's one check)
    step --long --same-switches GI_SURFACE_PATHS_ONLY=1 "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade"
    # Bounce sample reuse (mcopt.shade.ptgi.test.bounceReuse): borrowing neighbours' first-bounce samples keeps the mean in
    # every scene and either side of a partition, lowers the noise at equal time, follows a closed door and removed lamps
    # as fast as before, and leaves no image, pipeline or changed frame when off (quick: the feature's check). Then its
    # negative control: without the pass's shadow rays the strips beside the partition must show the error (complete run).
    step --long --same-switches GI_BOUNCE_REUSE_ONLY=1 "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade"
    step --long --same-switches --full GI_BOUNCE_BLIND=1 GI_BOUNCE_REUSE_ONLY=1 "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade"
    # Bounce sample reuse's raw jumps under the game's flicker meter, held, panning and across cuts, with both filters: more
    # texels rise past their own mean (each found sample is shared), but the raw change and outliers fall, no texel gets
    # much brighter than without the switch, and neither filter flickers more (quick: under a minute).
    step --same-switches GI_BOUNCE_JUMPS_ONLY=1 "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade"
    # The filter keeps the mean of the light while the camera moves: the filtered light of the partition room against the
    # raw light of the same frames and texels, at rest and under a pan of 0.5 to 4 trace texels a frame (quick: the same).
    step --same-switches GI_PAN_MEANS=1 "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade"
    # MetalFX energy (mcopt.shade.ptgi.test.metalfxEnergy): MetalFX's denoiser loses a fifth of the light of a torch-lit
    # cavern at the game's night exposure without the switch, and keeps it within 2% with it, at rest and panning (quick: the same).
    step --same-switches GI_METALFX_ENERGY_ONLY=1 "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade"
    # It follows a lamp placed and removed as MetalFX alone does and adds no flicker to a steady lamp-lit room (quick: the same).
    step --same-switches GI_ENERGY_LAMP_ONLY=1 GI_TIMING_ONLY=1 GI_HEIGHT=200 "$OUT/check" "$ROOT/metal/src/main/resources/mcopt/shade" 320 denoise 2
    # The first glass or water entering a scene and the last leaving it switch between those pipelines on the next
    # frame, with no frame changed and nothing compiled on the render thread. (quick: the no-absorber pipelines' identity)
    step --same-switches "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade" switch
    # The profile's ablations find their text in today's shaders, and the visibility one removes the shadow rays.
    # (march-walk and march-terms are left out: their text is found twice, README)
    step --same-switches "$OUT/fasttrace" "$ROOT/metal/src/main/resources/mcopt/shade" ablations search proposal direct-only march noinline noinline-direct direct visibility nee16 hit
    # GI test captures (mcgicapture.m): synthetic scenes written through the game's capture path replay bit for bit,
    # and so do the committed ones (regenerate with: replay <shaders> write <scene> <new dir>). A held capture
    # looped over its jitter period gives the frames of a capture that goes on, bit for bit. A capture keeps every trace
    # dispatch's flags in all 64 bits and the switches behind them, and a replay runs them from the capture alone, frames
    # the game traced while those features' pipelines were still building without them.
    build replay
    step --long --same-switches "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" roundtrip "$HERE/captures/models" "$HERE/captures/actors"
    # Two replays of one published scene give identical frames; two that each build the scene are judged by their
    # statistics, since rebuilt acceleration structures may pick the other of two coincident triangles (README).
    step --same-switches GI_CHECK_TRY= "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "$HERE/captures/models" check
    # shadertime times with the light cache's counters off and counts in a run of its own: each side into its own
    # counters, from the frames after the warm-up, settled by the threshold it ran with; a side without the cache counts nothing.
    step --same-switches GI_LIGHT_CACHE=3 GI_LIGHT_CACHE_B=0 GI_LIGHT_CACHE_TUNE=2,8,16 GI_LIGHT_CACHE_STATS=1 GI_FRAMES=48 GI_WARMUP=16 "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "$HERE/captures/models" shadertime
    # Real captures are not committed: GI_CAPTURES=<dir> replays every capture in it as a regression check,
    # and counts specks (specks.h) in those that hold the camera still, looped over their jitter period. Folders
    # that hold no usable capture (no manifest, an unfinished or older capture) are passed over with a SKIP line.
    # (Their checks clear the test switches themselves: GI_PASSES replays them in its first pass only.)
    if ! steps_first_pass; then
        :
    elif [ -n "${GI_CAPTURES:-}" ] && [ -d "$GI_CAPTURES" ]; then
        found=0
        for capture in "$GI_CAPTURES"/*/; do
            step --sync "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "${capture%/}" usable || continue
            found=1
            step --long --full "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "${capture%/}" check
            # The MetalFX denoise path: MetalFX with the energy correction on against off changes brightness only
            # (a SKIP line for a capture taken with the compute filter, which has no MetalFX frame).
            step --full GI_FILTER=game "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "${capture%/}" energychroma
            if "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "${capture%/}" cycle >/dev/null; then
                step --long --full "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "${capture%/}" specks
                # The steady history limits: lamp-lit texels keep their histories under a rising sky, the per-texel
                # limit adds no specks over the global one, and a sky stepped once a tick keeps the smooth rise's.
                step --long --full "$OUT/replay" "$ROOT/metal/src/main/resources/mcopt/shade" "${capture%/}" steady
            fi
        done
        [ "$found" = 1 ] || say "SKIP no usable GI captures in $GI_CAPTURES"
    else
        say "SKIP real GI captures: set GI_CAPTURES=<dir> to replay them"
    fi
fi
}
for pass in ${GI_PASSES:--}; do
    steps_pass "$pass"
    suite
done
steps_done
