# Volumetric clouds (M3 module, branch `m3-clouds` from `m2.1`)

## The reflection dome blinked (2026-12-05, M1 Max)

A player's report: the clouds mirrored in a river or lake blink while the camera aims below the horizon and stop as soon
as the sky is on screen; the rate follows the frame rate; of all the switches only `mcopt.shade.clouds.dome=false` stops it.

- Cause: `cloud_dome` marches every texel once per update with few samples (10 at balanced, steps up to 64 blocks since
  2.0.1) at offsets drawn again at every update, and replaced 0.4 of the dome with that one march. So each update (every
  8th frame at performance / balanced) moved a texel by 40 % of the difference between two noisy marches: blobs one or two
  dome texels wide popping in the reflection, 7.5 times a second at 60 fps and 15 at 120. The water shows them wherever it
  reads the dome: where the mirrored sky is off screen (the camera aimed down), and on far water, which always reads it.
  Where the mirrored sky is on screen the reflection is last frame's image, which is why it stops there.
- It is in main 7135513 as it is in a build with the open sky pull requests merged (below): none of them brought it.
- Fix: `mcopt.shade.clouds.domeBlend` (live), **0.15** by default (0.4 = before). After a reset the first updates take
  1/2, 1/3, ... (the plain mean of the marches so far), so a fresh dome settles in a few updates. Same passes, same GPU time.
- Method: `mcbench.ab=still=...`, drifting clouds, 60 fps cap, 1920x1022-point window recorded at 60 fps (ffmpeg
  avfoundation, x264 crf 12, halved to 1920 wide), 10 s phases switching live keys. Over the water's crop, 8x8-pixel block
  means; **jump** = RMS of the blocks' frame-to-frame change on the frames where the dome flips, in excess of the other
  frames (levels of 255); **blocks** = blocks moving by more than 2 levels, per dome update. Dome GPU ms: the mod's timer
  (`mcopt.shade.clouds.gpuTimer`), per strip (a strip every 2nd frame at balanced). `sophie` hilltop 1264.7,111,1043.95,
  morning, clear; pose A yaw -121 pitch 20 (day time 1167), pose B yaw -100 pitch 22 (day time 1800). The clouds differ
  from run to run and drift within one: the same setting measured twice in a run differs by up to a third.

What was tried, on a build of main with the open pull requests #84 to #96 merged (the fork's `dev` 669feff) and switches
for the experiments (the step cap and the empty-air tests are not in this change):

| Setting (the rest as shipped) | Pose A: jump / blocks / dome ms | Pose B: jump / blocks / dome ms |
|---|---|---|
| blend 0.4 (before), start and end of the run | 0.277 / 3.4 / 0.357 and 0.367 / 7.3 / 0.343 | 0.284 / 9.5 / 0.362 and 0.287 / 9.8 / 0.353 |
| blend 0.3 | | 0.124 / 1.2 / 0.374 |
| blend 0.2 | | 0.056 / 0.1 / 0.378 |
| **blend 0.15** | 0.057 / 0.1 / 0.342 | 0.038 / 0.0 / 0.369 |
| blend 0.1 | | 0.038 / 0.0 / 0.373 |
| dome off (the method's floor) | 0.047 / 0.0 / 0 | 0.037 / 0.0 / 0 |
| `domeSteps` 40 | 0.071 / 0.1 / 0.633 | 0.049 / 0.0 / 0.675 |
| `domeSteps` 20 | 0.206 / 1.7 / 0.453 | |
| step cap 24 (the screen march's, the dome's before 2.0.1) | 0.127 / 0.6 / 0.525 | 0.081 / 0.6 / 0.573 |
| step cap 32 | 0.163 / 1.2 / 0.466 | |
| step cap 40 | 0.195 / 1.7 / 0.447 | |
| step cap 24 and `domeSteps` 20 | 0.174 / 1.0 / 0.609 | |
| empty-air tests at most 48 blocks apart (cap 64) | 0.246 / 3.1 / 0.474 | |

- main against that build, pose A, blend 0.4, start and end of each run: main 7135513 0.387 / 8.2 and 0.369 / 7.0;
  669feff 0.271 / 3.3 and 0.242 / 2.9 (and the table's 0.277 / 3.4, 0.367 / 7.3 in another run).
- **The fix on main 7135513**, 0.15 and 0.4 alternated in one run per pose, three 10 s phases each (jump / blocks):

  | | blend 0.4 (before) | blend 0.15 | dome off |
  |---|---|---|---|
  | Pose A | 0.237 / 3.2, 0.276 / 4.1, 0.269 / 3.8 | **0.037 / 0.0, 0.043 / 0.0, 0.026 / 0.0** | 0.032 / 0.0 |
  | Pose B | 0.262 / 7.6, 0.351 / 14.3, 0.359 / 14.2 | **0.130 / 0.0** (the first phase after the warm-up), **0.022 / 0.0, 0.048 / 0.0** | 0.037 / 0.0 |

  Dome GPU 0.41 to 0.45 ms per strip with either blend. (On 669feff, pose B: 0.15 0.043 / 0.0 and 0.053 / 0.0; 0.4
  0.280 / 9.6 and 0.340 / 14.4.)
- Tried and not kept: finer marches. The 2.0.1 step cap (64 blocks, was the screen march's 24) about doubled the jumps,
  but going back costs +0.17 to +0.21 ms per strip and still leaves 0.08 to 0.13; 40 steps reach the floor for +0.3 ms.
  Closer empty-air tests alone change nothing: the noise is in the in-cloud samples, not in clouds a long step misses.
- What the slower blend costs: the dome follows a change over ~6 updates instead of ~2 (~50 frames at performance /
  balanced: 0.4 s at 120 fps, 0.8 s at 60; half that at quality / ultra). The wind and the time of day are far slower.
  In a fast flight the mirrored clouds trail by that time: at 22 blocks/s and 60 fps about 18 blocks, 2 to 3 degrees for
  clouds 400 blocks away (two dome texels). Looked at after a dome off -> on switch (a reset): the mirrored clouds are
  there on the first frame and settle without speckle.
- Not looked at: motion over water by eye; quality / ultra (updates every 4th frame); the blocky style.
- The offline preview never drew new offsets for its dome (its `domeUpdates` stays 0, which now also makes its blend 1):
  its screen and shadow pictures are byte-identical with the fix, its 17 `_dome.png` change a little (mean 0.01 to 0.09 /
  255, the drifting clouds no longer averaged over the frames), and it cannot show this noise either way. (Run on 669feff,
  where #94 has the preview back in step with the shaders; on main it stops at its size check, issue #85.)

## Light after the density hit (2026-12-05, M1 Max)

`cloudMarch` issued the light march's fetches (`cloudLightDepthB` and the density above) in the same batch as the density
sample whenever the previous step was inside a cloud (`preL`, "2.0.1 opt"), and threw them away when the sample missed. It
now runs the light march only after a hit, the way the non-batched path always did: same positions and maths, the light
routine still batches its own fetches. Dev bit `PRE_LIGHT` (64, `mcopt.shade.clouds.dev`, read every frame) brings the
old pre-batched path back for in-session pricing.

- Offline (`tools/shade/clouds/run.sh time 3024 1964 0.4 24`, balanced, medians of three alternated runs, measured on the
  integration branch = main + the open PRs, as the tool does not run on main, #85): mean over the 17 scenes march
  **1.308 -> 0.932 ms**, dome **0.363 -> 0.271**, total **1.857 -> 1.389** (every scene faster: noon_toward 2.264 -> 1.659,
  noon_up 1.288 -> 1.010). Reference against itself: 0.020 ms march, 0.028 total at most. The bit's own test costs nothing
  measurable (bit clear 0.915 ms march, bit set 1.320, the old 1.307). `run.sh png` (1280x832): the 17 PNGs byte-identical
  to the old code, with the bit clear and set.
- In game (2560x1440 fullscreen, `sophie` hilltop 1265.9,111,1049.8 yaw -107.7 pitch -15, noon, `clearDays=0`, coherent
  weather off; `mcbench.ab` 6 x 20 s alternating the bit): GPU per frame **7.221 / 7.250 / 7.259 ms** against
  **7.904 / 7.941 / 7.893** with the bit, median **-0.65 ms** (the frame stayed on the 120 Hz cap, 8.33 ms, in both).
  Frozen-cloud shots new / bit / new, 8 s apart: the bit-vs-new difference (mean 0.84 / 255) looks like the new-vs-new
  one (0.50 / 255): speckle at terrain edges, no cloud shape. Motion not looked at.
- Tried and reverted (offline, same method; all PNGs identical): a paired coarse max map of the weather field to skip
  empty air (next step 1 below) **+0.064 ms** march: the extra fetch costs more than the steps it skips; an analytic cutoff
  of the empty tail above the cumulus **+0.065**; an out-of-line sequential light fallback on top of this change
  **+0.044**; a three-step light specialisation **-0.025** (noise). A step cap growing from 24 to 48 blocks between 500 and
  2500 blocks saved **0.211** ms but changed 15 of 17 scenes (horizon_sunset: 15.7 % of pixels, up to 45 / 255): not kept.

## M3.3 Status (2026-10-08 11:40, resumed session, merged in m3-int) - DONE

Run 4 (`bench-results/20261008-112734-m33c-4`, jar 2f215b7, **battery**, in-session so valid as A/B; `abprice.py`): 24 interleaved
6-s spins, drift-corrected: **M3.3 (stable 3x3) = M3.2's price** (old vs new +0.02 +- 0.02 ms), 4x4 checkerboard -0.05 +- 0.02 ms,
clouds off -0.61 ms (the whole module ~0.6 ms in this sky-heavy spin). GPU timers: march 0.33 (new) / 0.20 (c4) / 0.43 (old),
resolve 0.29 / 0.36 / 0.20 ms. Look, frozen clouds (`variantdiff.py fold fnew`): mean diff 1.2-2.8 / 255, `up` 2.4 levels darker
in the cloud bodies (hardly visible side by side); turning (`turn_south`): M3.2's diagonal hatching gone, a fine grain on the
edges remains. **Decision: defaults stay** (stable on, checker 3: the 4x4 saves 0.05 ms for more grain, not worth it). The comb
fix is the M3.3 change; the price target (<= 0.5 ms) is not reached: the march is latency-bound, the next real step is a
lower-resolution march for far clouds (left for later, documented in "M3.1 performance").

## M3.3 Status (2026-10-08 11:25) - resumed (new session after 52efc55)

Offline (quiet-ish GPU, `work/notes/m33-2026-10-08/clouds/pvchk.sh` -> `pvchk1.out`, 3024x1964, history 0.45, M3.3 modes,
3 alternations x 4 scenarios): **4x4 checkerboard: march 0.19-0.25 -> 0.12-0.13 ms (-40 %)**, resolve the same (0.22-0.25),
total 0.55-0.62 -> 0.48-0.53. Offline look (`pvprep.sh`/`pvpng.sh`, 240 frames at 60 fps with wind, full-size crops in
the scratchpad): still camera M3.2 combed, M3.3 3x3 and 4x4 clean (4x4 a little more grain); turning 30 deg/s: same fine
grain for both. 2d9de10 allows `mcopt.shade.clouds.checker=4` (default still 3) + dev bit 524288 (checkerAlt 4) for
in-session pricing + `mcopt.shade.clouds.freeze` (per frame: clouds stand still, for variant look shots); 2f215b7 keeps the
noise mips of 3x3 under 4x4 (angle x min(N, 3): no change of the far billows). Resolve experiment R16Unorm instead of
R16Uint data (`pvres2.sh` -> `pvres1.out`): no gain (0.26 both; M3.2's R8 resolve 0.20): dropped. Run 4 (`run4.sh`, jar
2f215b7, queued 11:22): in-session price new / c4 / old / off (24 x 6 s interleaved), comb shots (wind) old / new / c4,
frozen look shots fold / fnew / fc4 (noon_south, sunset_west, up, inside). Run 2's wind=0 look diff (old vs f9196f2, which
still had halfLight on): `up` mean 3.4/255, luma -2.9 (darker) -> halfLight (now off) is the suspect; run 4 re-checks.


Plan of the resumed session: (1) item 1 stays done; it is re-shot with the final jar in the last run. (2) Price: the
remaining lever with a size of ~0.1 ms is fewer march rays: a 4x4 checkerboard (`mcopt.shade.clouds.checker=4`, today
clamped to 3) priced offline first, then in game with an in-session switch (dev bit) against 3x3; also look for a cheaper
stable resolve (its +0.03-0.05 ms). Run 3 (robust interleaved price, never ran: `run3.out` empty) is folded into the next
game run together with the wind=0 look shots old vs new (imgdiff). (3) Horizon layering / far speckle only if cheap.

## M3.3 Status (2026-10-08 10:28) - branch `m3.3-clouds` from m3-int 397e241

Item 1 (comb): **fixed and confirmed in game** (b4ece4e, flag `mcopt.shade.clouds.stable`, default true, read every
frame; false = M3.2; dev bit 32768 = M3.2 way for in-session pricing). Run 1 (`bench-results/20261008-101319-m33c-1`,
`work/notes/m33-2026-10-08/clouds/run1.sh`, wind on, each scene shot with stable=false then true a few seconds apart):
noon_south still camera: M3.2 shows the vertical comb along the soft edges, M3.3 a clean edge
(`work/release/M3.3-screenshots/clouds_comb_quieto_antes_despues.jpg`); turning at 30 deg/s (shot mid-turn,
`turn_south`, `turn_sunset`): M3.2 diagonal hatching over whole clouds and combed sunset edges, M3.3 none (a fine random
grain remains where the turn just uncovered the sky, near the screen edge: `clouds_comb_girando_antes_despues.jpg`,
`clouds_comb_girando_atardecer_antes_despues.jpg`). Its in-session price in run 1 is unusable (whole-frame GPU ms jumped
between ~8.8 and ~10.9 ms between phases with nothing changed, residual sd 1.2 ms: GPU contention from outside the
game); run 3 repeats it with 24 short interleaved phases. Diagnosis (offline preview, which now turns / scales the
wind: `CLOUDS_YAWRATE`, `CLOUDS_WIND`; experiment shader kept as `work/notes/m33-2026-10-08/clouds/clouds_experiments.metal`):
- soft cloud parts are step-aliased: one march sample's result there depends almost entirely on its start offset (fixed
  offsets 0.1/0.3/0.5/0.7/0.9 give five different sets of lobes); only the average over visits is the soft cloud;
- the offset was IGN(pixel) + visit x golden ratio. IGN is linear in the pixel (mod 1), so a cloud carried across the
  pixels (wind, turning) met offsets stepping by a near-constant amount per visit that can cancel the golden step (one
  3-pixel block in -x per 9 frames: -0.665 + 0.618 = -0.047): it was marched at the same depth phase visit after visit,
  never averaged = the comb. Fixed offsets (no jitter) remove the comb (but alias); a per-pixel hash removes it too;
- the block's one march distance used to reproject all 9 pixels jumps between visits on soft clouds (slab entry for a
  clear ray, cloud depth for a hit): a band of speckle where the jumps were large. Fixed by carrying each pixel's own
  cloud distance in the history (as Photon's clouds_data) + nearest-cloud distance of the 2x2 footprint for reprojection;
- not the cause: the resolve's distance-jump clamp, the empty-space skip, Catmull-Rom vs bilinear, noiseDrift.
- what remains in motion is a fine random grain (the noise floor of 1/9-rate sampling under sub-pixel resampling; a
  2D model `sim_checker.py`/`sim2.py` shows the error grows with speed for any jitter: blur vs noise trade-off).

Item 2 (price), 10:15: the march is **latency-bound**, not fetch-bound: instrumented offline (march work counters,
`CLOUDS_RES`/`CLOUDS_DUMP`), an average ray does only ~4.5 loop iterations (~3 empty-air tests, ~2 in-cloud samples,
~1 light march; the clouds are dense: 2 samples reach T < 0.02), i.e. ~10 texture fetches, but in a chain of dependent
ones. Changes (each a mode bit, read every frame, with a dev bit back to M3.2's way for in-session pricing):
`halfLight` (light march on every other in-cloud sample, the ones between take the mean: look diff mean 0.5-0.7/255),
`batch` (a sample's fetches issued together incl. its light march and the cirrus' first fetch: same values, max diff
13/255 on a handful of pixels from float order), `pair` (empty-air tests two at a time: bit-exact). Run 2 (`run2.sh`,
m33c-2, jar symlink `jars/m3.3-clouds-run2.jar` -> f9196f2) prices each one in session; run 3 (`run3.sh`, m33c-3, same
jar) repeats new / old (all four dev bits) / off in 24 interleaved 4-s spins (MiscShots `-Dmcbench.ab`) because run 1's
whole-frame numbers jumped by ~2 ms between phases. f9196f2 also: the stable resolve reads its reprojection distance where
the pixel is (one dependent fetch round less; run 1's timer had the stable resolve at 0.26 vs 0.19 ms), young pixels lean
toward the upsampled march (less grain where a turn uncovers sky), the sky LUT and the shadow map's samples prefetched.
Offline after f9196f2 the harsh case (60 fps wind) is clean too (`work/notes/m33-2026-10-08/clouds/` crops).

1. Comb / hatching on soft cloud edges (still camera + wind + 3x3 checkerboard). Reproduce offline first
   (`tools/shade/clouds/run.sh png` with a still camera over a few hundred frames, crops at full size), find the cause
   with a debug output, fix behind a flag (off = M3.2), confirm in game (noon_south, still camera, wind on; and turning).
   Evidence: `work/release/M3.3-screenshots/clouds_comb_*`.
2. Price <= 0.5 ms at balanced (now ~0.65-0.71): empty-space skip (max-reduced weather mip), cheaper light march,
   fewer resolve bytes; in-session pricing with `clouds-m31` tools; look kept (wind=0 shots old vs new, imgdiff).
3. Only if cheap: far horizon band layering; speckle on far clouds from inside.
Scripts/evidence: `work/notes/m33-2026-10-08/clouds/`.

## Status (2026-10-08 08:30) - M3.1 performance pass (branch `m3.1-clouds`), stopped by the usage limit

Done (all committed, builds, validate ALL OK): price breakdown tools + six savings behind `mcopt.shade.clouds.lean`
(default true; false = M3 exactly). Measured in session: the clouds cost **~0.65-0.71 ms** at balanced (was ~0.77-0.87
with the M3 path in the same sessions). **Target <= 0.5 ms NOT reached.** Details, numbers and next steps: section
"M3.1 performance" at the end. Older status below.

## Status (2026-10-07 23:25) - ready for M3 integration

Finished this round (runs `work/bench-results/20261007-2247..2319-cf*`, scripts `work/notes/m3-2026-10-07/prefix-scripts/clouds-fx/run7*.sh, run8.sh`):
- **Gael's sunset report** (`work/notes/m3-2026-10-07/gael-report-sunset-lines/README.md`, "Resultado final"), all three
  items: (1) light lines + columns fixed (81d0eb8, fog looks the clouds up at the pixel's own direction); (3) horizon
  stripes mostly fixed (e9fe3a0, march steps capped at ~48 blocks on long grazing stretches; a softer layering remains in
  the farthest band); (2) **bright rectangles on the water: the sun glint, fixed (fe29a8f, `water.metal`, shared)**.
  Attribution (sunset_west): same with `ssrPrev=false` (not the rendered-sky reflection), debug view 6 shows deep water
  there (not the floor), with `shadows=false` they merge into one broad glow under the sun (`ab_sea_head_noshadows.jpg`).
  So: M2.1 widened the glint with distance (alpha 0.035 + 0.10 x dist/110) for long glitter roads; from a high camera the
  near water is far but seen steeply, the widened lobe of a low sun lit it as a broad glow and the terrain's long sunset
  shadows cut that into bright blocky patches. Fix: the widening only at grazing views (x (1 - smoothstep(0.1, 0.4, -v.y))),
  flag `mcopt.shade.waterGlintGraze` (default true; false = m2.1). Low over the water the glitter road is unchanged
  (`work/release/M3-clouds-screenshots/water_glint_graze_off_vs_on.jpg`); the patches are now faint glints in the sunlit
  gaps (`fix2_sea_before_after_glint.jpg`). Final before/after of the view: `final_*_antes_despues.jpg` in that folder.
- **noiseDrift** (666b4b4 WIP): built, tested on the still-camera comb with the same clouds (cf7 drift 1 vs cf2 drift
  0.82, `work/release/M3-clouds-screenshots/comb_still_noiseDrift1_vs_082.png`): the comb is the same, so the default went
  back to 0.82 (458afd6; flag kept, documented).
- **Price** (7.3, new rows): +0.67 / +0.78 ms at head-equivalent jars, +0.83 ms before the dt cap (other power state):
  e9fe3a0's horizon step cap costs nothing measurable (< 0.15 ms, the run-to-run noise). The module is ~0.7-0.8 ms at
  balanced in this sky-heavy scene, about 2x the E05 budget (0.30-0.45): open, ideas in 7.3.
- build OK, `validate.sh` ALL OK at fe29a8f.

Still open (for review / after integration):
1. **Comb on soft cloud edges, also with a still camera** (check finding): needs the wind (wind=0 clean) and the 3x3
   checkerboard (checker=1 clean); not the boil (noiseDrift=1 same). Next suspects: the non-marched pixels reproject the
   wind at the block's one march distance (`cloud_resolve`: `dNow = curDist.read(mp)`, sky pixels at the slab's middle)
   -> try a per-pixel (bilinear) distance, a debug output of |puv - uv| and age per slot; or an always-on neighbourhood
   clamp to the current march.
2. Over budget (~2x), see 7.3. 3. Sunset away from the sun looks taupe (art). 4. Farthest horizon band: soft layering.

### Status (2026-10-07 22:15) - fixing Gael's sunset report + check findings before M3 integration

Gael's report (`work/notes/m3-2026-10-07/gael-report-sunset-lines/`, sunset_west: "líneas raras de reflejo en el mar").
A/B runs at head 4611a6f (scene sunset_west + water, one flag per run; `work/bench-results/20261007-2149..2204-fx*`,
crops `ab_*.jpg` in that folder, scripts `prefix-scripts/clouds-fx/`):
1. **Thin light lines across the sea/land + bright vertical columns over the far terrain**: NOT VL (same with
   `vl=false`, `vl.ssTaps=0`), not the cloud shadow (`clouds.shadows=false` same), not SSR; gone with `clouds=false`.
   Cause: `shade_m2.metal shadeFogAir2` (m3-clouds code) looked the clouds up at the CLAMPED direction (horizon at the same
   azimuth) for terrain/water below the horizon, so every pixel under a horizon cloud/gap got its value = vertical streaks.
   **FIXED (81d0eb8, built, validate ALL OK, in game run fx3-fogfix 22:08)**: look up at the pixel's own direction v;
   below the horizon only from under the layer (smoothstep(0,24, clouds0.x)). Lines and columns gone
   (`gael-report-sunset-lines/fix1_full_before_after.jpg`, `fix1_sea_before_after_vanillawater.jpg`).
2. **Bright rectangular patches on the water (bottom centre)**: identical with `ssr=false` and with `clouds=false` -> not
   clouds, not SSR, and NOT terrain: gone with `-Dmcopt.shade.water=false` (vanilla water, run fx3-vanillawater). So it is
   M2.1's water shader (shared code, `water.metal`): suspects the "rendered sky" path of `shadeWaterSkyRefl` (far terrain
   at the render-distance edge taken as sky, weight smoothstep(160, 320, linearW)) or the refraction of the bottom. Next:
   `-Dmcopt.shade.waterReflect=...`/`mcopt.shade.debug` views to pin it; fix belongs on m3 after integration (shared).
3. **Horizontal stripes in the far clouds near the horizon**: same with `checker=1` and `wind=0` -> not the checkerboard /
   reprojection: the march itself at grazing angles (long steps over a long path; suspects: the loop cap
   `3n+4` iterations running out in dense far cloud, the start offset t0 + jitter*dt aliasing per row). Result (runs fx4-budget /
   fx4-steps60 22:16, crop `gael-report-sunset-lines/fix3_horizon_clouds_fogfix_budget_steps60.jpg`): a bigger loop budget
   changed nothing (reverted), `steps=60` removed most stripes = step-size aliasing (100-200-block steps on long stretches).
   **Fix e9fe3a0 (in game run fx5-dtcap 22:18)**: steps on long stretches capped at ~48 blocks (n up to 3x steps; only the
   horizon band pays). Most see-through stripes gone, like steps=60 (`fix3_horizon_clouds_before_after.jpg`); a softer
   layering remains in the farthest band. Price NOT measured yet: next run `-Dmcbench.clouds=perf` A/B (e9fe3a0 vs 210a644).

Next steps (in order): price of e9fe3a0 (perf A/B); item 2 (pin the water path with `-Dmcopt.shade.debug` water views
5/6 = SSR hits+Fresnel / path+depth+floor; suspect `bottom` refraction of a shallow sunlit floor or the prev-frame sky
path; shared code -> integration note); then the check findings (comb with a still camera: diagnose with wind=0/checker=1 crops at
noon_south; inside/above re-shoot at 20 steps); then Status/Results + price. Previous status (20:15) below.

### Status (2026-10-07 20:15)

Done this session (resume after the 15:06 pause), all committed:
- WIP finished and kept: finer steps near the camera inside the cloud layer (the checkerboard seen from inside is gone);
  shadow map every 4th frame, which now keeps its own frame (origin, plane, light) between updates (a moving camera no
  longer shifts the shadows by a texel).
- Fixed: from above the clouds the deck was flat grey haze (horizon fade only for a camera below the layer).
- Distant Horizons: DH's own LOD clouds are switched off through DH's config API while ours draw (verified in DEV-DH, runs
  c13/c17); clouds also composite over DH's LODs when the camera is above them.
- VL: the cloud shadow per VL step is cheaper (affine along the ray, skipped inside terrain shadow).
- Balanced: 20 march steps (was 24).
- All 13 cloud scenes reviewed (7.1), a video of the spin (7.2), in-session prices (7.3), per-pass timer (5).

Open (next):
1. **Comb / hatching on cloud edges while turning** (7.2): needs the 3x3 checkerboard (checker=1 is clean); history clamp
   and motion blend did not help (tried, reverted). Suspect: the reprojection is off by ~a pixel per frame while turning;
   check `prevViewProj` / jitter with a debug output.
2. **Over budget**: +0.6-0.9 ms vs 0.30-0.45 (7.3); cloud shadows are the biggest identifiable part; ideas in 7.3.
3. Sunset away from the sun looks taupe (7.1); art pass.
4. Minor: speckle on far clouds seen from inside the layer; in DEV-DH from above, DH's near LOD square is unfogged (FT0/DH
   fog, not clouds).

## 1. Files

| File | What |
|---|---|
| `metal/src/main/resources/mcopt/shade/clouds.metal` | All cloud MSL: `CloudParams` (448 B, `static_assert`ed), noise bakes (compute), density, light march, multiple scattering, cirrus, blocky style, aerial perspective, passes `cloud_march`, `cloud_resolve`, `cloud_dome`, `cloud_shadow`, `cloud_over` |
| `metal/src/main/resources/mcopt/shade/shade_clouds.metal` | **New part of `ShadeMsl.prelude()`**: what every other shader reads: `shadeCloudShadow(p, L, map)`, `shadeCloudsScreen(dir, L, tex)`, `shadeCloudsDome(dir, L, dome)` |
| `metal/src/main/native/mcclouds.m` | Pipelines, bakes (64^3 RGBA8 3D noise, 512^2 RGBA8 weather map; once, on their own command buffer), targets, per-frame encoding on the frame's command buffer, GPU timer, `mc_clouds_over` |
| `metal/src/main/java/mcopt/metal/shade/clouds/ShadeClouds.java` | Module glue: per frame (from `ShadeFrameUpdater`, after the sky LUT, before the sky pass), weather/wind, params, native render, ShadeResources 12-14, ShadeLook fields; the before-tonemap hook (order 80) for clouds in front of the world |
| `.../clouds/CloudParams.java` | Pure maths: packs `CloudParams` and the ShadeLook cloud fields (cloud shadow projection, layer, strength, feature bit) |
| `.../clouds/CloudWeather.java` | The daily weather (pure maths) |
| `.../clouds/CloudConfig.java` | Flags and preset defaults |
| `.../clouds/CloudNative.java` | FFM downcalls to `mc_clouds_*` |
| `tools/shade/clouds/` | Offline preview without the game: `run.sh png` (real passes over N frames, PNGs per scenario: noon, sunset, dusk, night, rain, storm, daily weather samples...), `run.sh time` (GPU ms per pass at a given output size), `cloudpreview ... stats` (noise histograms) |

Edits to shared files (all small, all behind the module's flags or no-ops when it is off):

| File | Change |
|---|---|
| `shade_look.metal` | `ShadeLook.cloudShadowVP`, `clouds0`, `clouds1` documented (were reserved); `SHADE_FEATURE_CLOUDS 4096`; **`ShadeResources` grows to 16 entries**: 8-11 reserved, **12 `cloudShadow`, 13 `cloudDome`, 14 `cloudScreen`**, 15 reserved |
| `native/mcshade.m` | `SHADE_RESOURCES 16` |
| `ShadeMsl.java` | prelude += `shade_clouds.metal` |
| `ShadeFrameUpdater.java` | calls `ShadeClouds.update` after `renderSkyLut` |
| `ShadeSky.java` | `transmittanceAbove(altitudeKm, mu, mie, out)` (public helper: the light the cloud layer gets) |
| `MetalRenderPass.java` | `drawIndexed`: skips vanilla's `clouds`/`flat_clouds` draw while `ShadeClouds.replacesVanilla()` |
| `sky.fs.metal` | HDR: `sky = sky * T + S` from `shadeCloudsScreen` (in front of sun, moon, stars; behind everything drawn later) |
| `sodium_terrain.fs.metal` (PolyForm, header kept) | `ShadeResources& sr` declared for every HDR variant (was water only); `shadow *= shadeCloudShadow(p, sl, sr.cloudShadow)` (sky light > 0.3); `wi.res = &sr` and `shadeGlossy(..., &sr, ...)` for the dome |
| `water.metal` | (fe29a8f, not clouds: Gael's sunset report item 2) the sun glint widens with distance only at grazing views (`SHADE_WATER_GLINT_GRAZE`, flag `mcopt.shade.waterGlintGraze` in `ShadeWater.java`); `ShadeWaterIn.res` (ShadeResources pointer); `shadeWaterSkyRefl` / `shadeGlossy` take `constant ShadeResources *R`: the LUT sky gets the dome's clouds; the M2 hack that hazes vanilla clouds read back from `prevScene` is skipped while the volumetric clouds draw (they are hazed already) |
| `vl.metal` | `vl_march` takes ShadeLook (17) + ShadeResources (19): HDR: the march's sun visibility x `shadeCloudShadow` (shafts from cloud gaps); the sky mask = the clouds' transmittance there (crepuscular streaks from the clouds around the sun) |
| `tools/shade/ShadeMslDump.java` | dumps `clouds_passes.metal` (validate.sh compiles it) |
| `metal/build.gradle` | `mcclouds.m` |
| `work/mcbench` (own repo) | `CloudShots.java`: `-Dmcbench.clouds=all` scenes (see HARNESS.md) |

## 2. Frame

```
LevelRenderer.render HEAD -> ShadeFrameUpdater.update
  ShadeFrame/ShadeLook packed -> sky LUT
  ShadeClouds.update (needs: overworld, clouds option not OFF, the dimension has clouds; else vanilla's draw as before)
    CPU: CloudWeather (day = clock ticks / 24000; hashed per day + mcopt.shade.clouds.seed; changes 19:00..sunrise;
         rain/thunder on top, smoothed tau 4 s), wind accumulation (cumulus, 3D noise x0.82, cirrus x1.7), CloudParams,
         ShadeLook.cloudShadowVP/clouds0/clouds1/feature bit
    GPU (mcclouds.m, frame command buffer, before the shadow pass and the sky):
      cloud_shadow  256^2 R16F   every 4th frame (3 mod 4) transmittance toward the light on the plane base + 0.35 thickness
      cloud_march   hist/N       every frame               this frame's checkerboard slot: cumulus + cirrus, aerial perspective
                                                           -> (S, T) RGBA16F + apparent distance R32F
      cloud_resolve hist size    every frame               reprojection (camera + wind, Catmull-Rom) + blend (1/age, age <= 10..12) -> RGBA16F + R8 age
      cloud_dome    128x64       every 4th frame           by direction, upper hemisphere, blended 0.4
    -> ShadeResources 12 shadow, 13 dome, 14 screen history
"Sky" pass (sky.fs.metal): sky * T + S                  (clouds behind DH / terrain / water / glass, in front of the sun)
terrain (H4): direct light x shadeCloudShadow            water: same shadow (glint, caustics), dome in sky reflections
render3dHud -> ShadePost.beforeHand hooks:
  80 clouds over the world (only when the camera is above base - 48): cloud_over into the HDR scene
  100 VL: shafts x cloud shadow; sky mask = cloud T (streaks)
```

## 3. Flags (`mcopt.shade.clouds.*`, read once; `CloudConfig`)

| Flag | Default | |
|---|---|---|
| `mcopt.shade.clouds` | true | needs `mcopt.shade=true` and HDR; false = vanilla's clouds lit by M2's `clouds.fs.metal`, exactly as m2.1 |
| `.style` | volumetric (`blocky` with `mcopt.shade.look=storybook`) | `blocky`: vanilla-style 12-block cells, `.blockThickness` (8) |
| `.scale` | P 0.4, B 0.45, Q 0.5, U 0.67 | history size relative to the output (window framebuffer; independent of TAAU's render scale) |
| `.checker` | P 3, B 3, Q 2, U 2 | N: one pixel of each N x N block marched per frame |
| `.steps` / `.lightSteps` | P 20/3, B 20/3 (was 24 until the 2026-10-07 evening pricing), Q 40/4, U 56/5 | primary / light samples (empty air crossed with double steps on the 2D footprint) |
| `.maxAge` | 10 (N=3), 12 | most march samples a history pixel averages |
| `.shadows` / `.shadowStrength` / `.shadowExtent` | true / 0.8 / 1024 | cloud shadow map (256^2 over the extent, oblique projection along the light onto the layer) |
| `.dome` / `.domeSteps` | true / P 8, B 10, Q 12, U 16 | reflection dome |
| `.cirrus` / `.cirrusAbove` | true / 900 | cirrus layer and its height above the cumulus base |
| `.base` / `.thickness` | vanilla cloud height + 8 / 150 | cumulus layer (absolute y / blocks) |
| `.coverage` / `.type` | -1 (daily) | force coverage 0..1 / type 0 flat .. 1 towering |
| `.wind` / `.seed` | 1 / 0 | wind speed multiplier / daily weather seed |
| `.noiseDrift` | 0.82 | speed of the billow noise relative to the cumulus (1 = rigid drift; < 1 "boil"). 1 was tried against the still-camera comb: no change (runs cf7/cf2), so 0.82 stays |
| `.density` / `.detail` | 1 / 1 | extinction / fine detail multipliers |
| `.altitudeScale` | 4 | blocks -> metres of the sky model's air for the light the layer gets (sunset light lingers on the clouds) |
| `.octaveWeight` / `.octaveExtinction` / `.skyExtinction` / `.sunsetFill` / `.apSunset` / `.lightStep` / `.odStep` / `.odMin` | 0.68 / 0.48 / 0.2 / 0.4 / 1.5 / 4 / 2.5 / 0.5 | art and sampling knobs (see CloudParams) |
| `.stormRelief` | 1 (live, 0..1) | the rain's and the storm's deck with dark masses and lighter seams ("Storm bases" below); 0 = the evenly lit deck |
| `.stormDeck` / `.stormHorizon` / `.stormCells` | 0 / 0 / 0 (live, 0..1) | the storm sky ("Storm sky" below), off by default: more contrast under the rain's deck / its far underside lighter low over the horizon / the thunder's deck in light and dark areas. At 0 the deck is the one of before, and no pipeline holds their code |
| `.withDh` | true | with Distant Horizons (which sets the Clouds option OFF) the volumetric clouds still draw |
| `.log` / `.gpuTimer` | false | a log line every 2 s (weather, sizes, light; with the timer: GPU ms per pass, upper bounds) |

## 4. How it works (short)

- **Coherent weather** (2026-12, `mcopt.shade.clouds.coherent`, live, default true; CPU only, `CloudWeather`): the daily
  weather follows the game's. The clouds gather over the 3 minutes before rain (single player only: the world's rain timer,
  which servers don't send) to a nearly closed sky (coverage 0.95) and break up over 150 s after it (0.95 / 0.81 at 20 / 75 s
  after the last drop on a day whose own coverage is 0.53), instead of the deck coming out of the day's sky and going back
  into it within seconds. The camera biome's humidity shifts the coverage (-0.25 over a desert, +0.18 over a jungle, followed
  over 45 s) and the hour scales it (most at 14:00, least at 02:00, by 10 to 25 % with the day's warmth). Each day keeps its
  own hashed values. false = the daily weather alone; the benchmarks and the offline preview pin it false.
- **Slab on a curved world**: base..top (vanilla cloud height + 8 .. +150), altitude along a ray `y0 + t dy + t^2 (1 - dy^2) / 2R`
  with R = 40 000 blocks, so the layer bends down to the horizon (clouds reach it) and a high camera sees over it.
- **Density** (blocks): the 512^2 weather map (tile 4096 blocks) gives regional coverage (r) and cumulus cells (g); with the
  day's coverage a column's "core" 0..1; the vertical profile has a flat base and a dome whose height grows with the core
  and the day's type; the 3D noise (64^3, tile 120 blocks, mipmapped, mip by footprint) erodes billows by Worley distance
  squared (more where the cloud is thin), a 60-block-tile octave adds detail (faded with step size); edges sharpen with
  height; wind shear leans the tops downwind. Noise is spread to ~uniform at bake time (logistic CDF with measured
  mean/deviation: `cloudpreview ... stats`), so coverage c covers about c of the sky.
  Rain and thunder take the coverage to 1.6 (`CloudWeather.RAIN_COVER`): above 1 the cells merge into one continuous
  deck, and the thinnest regions close from about 1.4, so the sky has no gaps. The blocky style with the game's cloud texture
  keeps its own cells and today's rain light. The regional
  coverage passes 1 only once the base does, so days without rain look the same at any Amount.
- **Lighting**: light march 3-6 steps from 4 blocks growing (reach ~90-110 blocks; first two with billows), 4
  multiple-scattering octaves (weight 0.68^i, extinction 0.48^i, phase lobes narrowing), phase = forward HG + a silver lining peak
  (HG 0.97, fading out as the deck closes, coverage 1 to 1.35) + a back lobe, powder on the sunlit side, sky light from
  above through what is left above (one sample) and bounce from below (both dying out 2.5x faster in thunder, for a dark,
  mottled base), the light at the layer from the sky model at the cloud's altitude (sunset light lingers), then the moon. Aerial
  perspective toward the LUT sky by apparent distance (lighter at low sun so sunsets stay coloured; shorter in rain,
  except under a closed deck, which has no clear sky behind it).
- **Storm bases** (2026-12, `mcopt.shade.clouds.stormRelief`, live, default 1): at coverage 1.6 every column of the rain's deck
  is thick, so its underside showed only the light from below (`ambBottom`, the same everywhere) and read as one flat grey
  sheet. With rain (`wind.w` = `CloudWeather.storm` x the option: 0.75 in rain, 1 in thunder, rising before the rain) a base
  loses up to 85 % of that light where much cloud stands above it (`cloudSampleLight`: the share of a full column above the
  sample, half from the column's shape, half from the sample's own density, none under 0.15 and all from 0.55): dark masses
  under the cells with ragged, lighter seams between them, which keep the brightness the flat deck had. Sky looking up in a
  thunderstorm, picture luma p10 / p50 / p90: 54 / 60 / 67 before, 34 / 44 / 59 now offline, and 48 / 57 / 67 against 32 /
  42 / 64 in game. Light only: the deck's shape and opacity are untouched, and with the option at 0 or without rain the picture is the one
  of before (0 to 7 pixels of 1 064 960 differ by one level of 255 in 17 offline scenes: the compiler's code, not the look).
  Cost: none measured (march at 3024x1964 balanced, M1 Max, medians of 3 alternating runs before -> after: clear noon 1.66 ->
  1.68 ms, rain 1.02 -> 1.02, thunder toward the horizon 0.99 -> 1.01, thunder looking up 0.93 -> 0.93; the runs spread
  0.02 to 0.05). Tried and dropped: lumps hanging under the thick columns (the base rising with the billow noise): a finer,
  more ragged underside, for 0.41 ms more march in a storm (rays cross the open pockets) and 0.11 ms on every clear day (the
  code alone, never run); the optical depth above a base as the measure (past 10 under the whole deck: it only darkened all
  of it); a lower rain coverage (blue holes from 1.4 down).
- **Storm sky** (2026-12, `mcopt.shade.clouds.stormDeck`, `.stormHorizon`, `.stormCells`, live, 0..1, all 0 by default): with
  the storm bases the rain's deck still had one tone from overhead to the horizon, and thunder only made that tone darker
  everywhere. Three looks for it, each on its own key. Light only: the deck's shape, opacity, shadow map and march are the
  ones of before.
  - `stormDeck`: more contrast under the deck. One grade per ray, after the march and before the air, by what the storm
    bases already measure (how much of the ground's bounce the ray kept, `cloudSampleLight`): the dark masses go down to
    0.71 of their light (0.57 in thunder), the seams up to 1.37.
  - `stormHorizon`: the closed deck's far underside (from 1100 blocks, under 11 degrees) takes the grey of the rain's haze
    behind it: a lighter band behind the dark near bases, which gives the deck its depth.
  - Both follow `CloudWeather.wetLook`: the rain or the thunder and, with the coherent weather, the gathering before it (up
    to 0.62) and the breaking up after it (0.68), over 9 s up and 16 s down (`rainSoon` drops to 0 at the first drops,
    before the rain's own level has risen: followed, the look crosses that handoff without a step).
  - `stormCells` (x the thunder's level): the thunder's deck in broad light and dark areas instead of one even darkness.
    One mip-filtered read of the weather map at 0.75 of its frequency, 18 blocks inside the deck where the ray enters it (a
    place the march's jitter cannot move, and the wind carries it with the clouds): thin stretches at 2.5 to 3.4 times
    their light with a little of the ground's bounce, cores at 0.4 to 0.7. Faded out over the lowest degrees above the
    horizon (the fog's colour stays the deck's), from 2800 to 5000 blocks, and for a camera in or above the deck. The
    reflection dome gets the same.
  - Pictures, offline (1280x832, luma p10 / p50 / p90, keys at 0 -> deck + horizon -> all three): thunder looking up 30 / 41 /
    58 -> 23 / 38 / 64 -> 21 / 46 / 80; thunder toward the horizon 52 / 82 / 133 -> 50 / 82 / 146 -> 50 / 83 / 149; rain
    toward the horizon 88 / 99 / 150 -> 90 / 106 / 163; rain looking up 68 / 82 / 102 -> 79 / 97 / 118 (in plain rain most
    of the underside counts as seam, so the deck gets lighter there as well as wider in range).
    In game (M1 Max, 2706x1440, the keys switched live in one run with the clouds frozen, the sky's luma in the same
    order): thunder toward the horizon 32 / 46 / 66 -> 28 / 47 / 69 -> 25 / 52 / 81 (its deviation 13.1 -> 15.5 -> 20.5)
    and 31 / 46 / 67 with the keys back at 0; thunder looking up 32 / 45 / 66 -> 26 / 52 / 85 with all three; rain over a
    lake 72 / 95 / 115 -> 77 / 102 / 124 with deck + horizon, and the same with the cells added (they need thunder); a
    fair afternoon with all three at 1 differs from the keys at 0 by 0.61 of a level in the mean, two shots with the keys
    at 0 by 0.56.
  - Pipelines: the looks are code in the march and in the dome, so a pipeline is built with them or without (function
    constant 3, `CLOUD_FC_SKY_LOOKS`: bit 0 the two wet looks, bit 1 the cells), and `CloudParams.looks` names the frame's
    (flag bits 8-9 of `mc_clouds_render`). mcclouds.m builds a look's march, dome and lean march the first time a frame
    needs them (`cloudLook`, `cloudLookLean`), and the warm-up compiles ahead only the looks the startup keys can reach
    (`CloudConfig.stormLooks`): a game with the keys at 0 compiles nothing more. A look is three pipelines, about 0.55 s
    cold on an M1 Max (march 230 ms, dome 165, lean march 145; the Metal cache emptied before each of 3 runs).
    `tools/shade/cloudcheck.m` builds them too, so validate.sh covers them.
  - Cost (offline, 3024x1964 balanced, M1 Max, medians of 3 alternated runs, the cloud passes' total). Keys at 0 against
    the code of before, 28 scenes: 1.617 -> 1.619 ms (the runs spread 0.01 to 0.06), and 41 scenes' screen, dome and
    shadow pictures pixel for pixel.
    Deck + horizon, 11 rain, thunder, gathering and clearing scenes: 1.233 -> 1.258 (+0.025, worst +0.046). All three:
    1.228 -> 1.296 (+0.068; worst +0.099, thunder toward the horizon; march +0.057, dome +0.010). The cells alone, 5
    thunder scenes: 1.102 -> 1.168 (+0.066). Outside rain, thunder and the minutes around them `looks` is 0 and the frame
    runs the pipelines of before, whatever the keys.
  - Tried and dropped: a low, fast scud layer under the deck (ragged patches at twice the deck's wind, +0.10 ms). With the
    clouds moving its patches smeared into streaks from the wind's vanishing point (the cloud history follows the deck's
    wind and depth, not a second layer's), a striped band showed where the flat layer was seen edge-on at the horizon, and
    with the clouds still the patches were flat dark cut-outs. `stormDeck` as the thunder's only look: more contrast, but
    the dark stayed over the whole sky, which is what the cells are for.
- **Cirrus**: one sample on a curved plane 900 blocks above the cumulus base, streaks along a fixed world axis, broad lobes.
- **Reconstruction**: march 1/N^2 of the history pixels per frame (N = 3 balanced), Bayer-like slot order, jittered
  start (IGN + golden ratio per visit), empty air crossed at double steps on the 2D footprint, in-cloud steps limited to
  2.5 optical depths; resolve reprojects the history with this frame's distances and the wind (Catmull-Rom), blends 1/age.
- **Blocky style**: 2D DDA over 12-block cells between the slab planes (8 thick), first filled cell's face lit (wrap,
  3-cell self shadow, sky/ground fill, forward rim), T = 0.08; same history path, shadows from the cells.
- **Cloud shadows**: 256^2 R16F over 1024 blocks, oblique projection along the light onto base + 0.35 thickness, 6 samples
  through the slab; consumers fade it near the map edge and above the base; strength 0.8, faded below 10 degrees of sun.

## 5. Cost (balanced, 3024x1964, M4 10-core GPU)

Whole-frame numbers are in section 7 (in-session A/B). Per pass, from `-Dmcopt.shade.clouds.gpuTimer=true` (counter samples
at the passes' fragment start/end; upper bounds; runs c11 and c12, 2026-10-07 18:08-18:52, AC, the overview point at noon):

| Pass | Size | How often | GPU ms when it runs | Per frame |
|---|---|---|---|---|
| march (`cloud_march`) | 454x295 rays (1/9 of the history) | every frame | 0.30-0.38 | 0.30-0.38 |
| resolve (`cloud_resolve`) | 1362x885 | every frame | 0.18-0.22 | 0.18-0.22 |
| shadow map (`cloud_shadow`) | 256x256 | every 4th frame | 0.03-0.04 | ~0.01 |
| dome (`cloud_dome`) | 128x64 | every 4th frame | 0.10-0.17 | ~0.03 |
| consumers: sky composite (1 fetch per sky pixel), terrain/water/VL cloud shadow (1 fetch per lit pixel / VL step), water dome | full res | every frame | (not timed separately) | |

Notes: the timer did not change the whole-frame A/B measurably (c12 with it +0.83 ms, c19 without it +0.83 ms, same
evening); the timed passes add up to ~0.55 ms per frame, the rest of the whole-frame difference is the consumers and the
passes' overlap with the frame. A history scale of 0.4
instead of 0.45 (21 % fewer rays and history pixels) did not move the timed passes nor the whole frame measurably (c12:
+0.84 vs +0.83 ms, both with the timer): at this size the passes are not limited by their pixel count.
Offline (`tools/shade/clouds/run.sh time`, needs a quiet GPU) the passes scale with: march ~ rays x in-cloud samples;
resolve ~ history pixels (bandwidth).

## 6. Integration notes (for the M3 integrator)

- **ShadeResources** now has 16 entries; clouds own 12-14. Other branches that extend it: keep 12-14, renumber yours.
- **Prelude order** is now shade_look + shade_common + **shade_clouds** + shade_m2 (shade_m2's `shadeFogAir2` uses
  `shadeCloudsScreen`; new optional last parameter `constant ShadeResources *R = nullptr`).
- **Other lit things** (entities, hand, particles, DH's own shaders in FT1/FT2, glass) should multiply their sun/moon
  term by `shadeCloudShadow(p, sl, sr.cloudShadow)` (needs `constant ShadeResources& sr [[buffer(19)]]`, HDR variants).
- **Sky pass** (`sky.fs.metal`) gets the composite inside `shadeSkyPixel` (HDR only); the aurora / End sky work (m3-skydims)
  touches the same function: keep `sky = sky * clouds.a + clouds.rgb` after everything that is behind clouds (stars,
  Milky Way, aurora) and before what is in front (nothing today).
- **Rain/wetness** (m3-weather): `CloudWeather` already darkens/thickens with `f.rain`/`f.thunder`; puddles could read
  `ShadeLook.clouds0` / the shadow map. A shared "weather state" could replace the rain smoothing here later.
- **VL** reads the cloud shadow per step and uses the clouds' T as its sky mask (HDR only); with VL off nothing changes.
- **Distant Horizons**: our clouds draw behind DH's LODs (sky pass). DH's own LOD clouds would draw on top of everything:
  while ours draw, `ShadeClouds.dhClouds` switches them off through DH's public config API (reflection:
  `DhApi.Delayed.configs.graphics().genericRendering().cloudRenderingEnabled().setValue(false)`, an API override that
  DistantHorizons.toml keeps nothing of; `clearValue()` when ours stop: pause, other dimension, failure). DH turns the
  game's Clouds option OFF; we ignore that while DH is loaded (`.withDh`). DH's LODs are not in the world depth, so the
  "clouds over the world" composite (camera above the layer) takes empty-depth pixels below the horizon as far terrain
  when DH drew this frame (`mc_clouds_over` mode 1).
- **`water.metal` glint (fe29a8f, also matters for m3 / m3-weather, which share the file)**: in `shadeWaterAbove` the
  glint's `alpha` line became `far = saturate(dist / 110) * (1 - smoothstep(0.1, 0.4, -v.y))` under
  `#ifdef SHADE_WATER_GLINT_GRAZE` (else the m2.1 `far = saturate(dist / 110)`), then `alpha = 0.035 + 0.10 * far + 0.06 *
  wp.state.z`. `ShadeWater.java`: flag `GLINT_GRAZE` (`mcopt.shade.waterGlintGraze`, default true), the define in
  `prelude()` after SHADE_SSR_EDGE, and the setup log line. The old line is unchanged on m3, m3-weather, m3-lights and
  m3-skydims (checked 23:25), so this should merge cleanly; if a later change touches the rain term (`wp.state.z`) keep
  both: only `dist / 110` gets the grazing factor.
- `mcopt.shade=false`: nothing of this runs (MetalRenderPass's skip is behind `ShadeClouds.ON`, a static final false).
  `mcopt.shade.clouds=false`: m2.1 behaviour (vanilla clouds, `clouds.fs.metal`), the prelude helpers return "no cloud".

## 7. Results (2026-10-07, provisional: final numbers are measured after the M3 integration)

Screenshots (full size JPEG) and a video: `work/release/M3-clouds-screenshots/`.

### 7.1 How it looks (in-game shots, `-Dmcbench.clouds=all`, runs c11 18:08 and c12 18:30)

| Scene | Verdict |
|---|---|
| noon, toward / away from the sun (`noon_south`, `noon_north`) | Big rounded cumulus with bright sunlit tops and grey bases, smaller ones to the horizon, which they reach and melt into the haze. Mirrored in the lake with their real shapes (the M2 complaint, "flat peach clouds in the water", is gone: `water`, `noon_south`). |
| looking up (`up`) | Thick cloud edge in front of the sun: bright silver lining along the edge, soft grey body. (The round glow around the sun with a visible rim is the sky's sun halo from M2, not the clouds.) |
| morning toward the sun (`morning_east`) | Strong forward scattering: the cloud in front of the sun glows white, silver rims; reflections in the water. |
| sunset toward the sun (`sunset_west`), dusk (`dusk`) | The best scenes: gold-lit sides, darker violet/grey bodies, orange-red undersides at dusk, god rays through the gaps. Close to Photon's look. |
| sunset away from the sun (`sunset_east`) | Correct but dull: taupe/brown clouds against a blue-grey sky (Photon gets pinker tops here). A variant with more sky fill (`sunsetFill=0.75`, run c15) changed little; left for the art pass. |
| night (`night`) | Moonlit grey-white cumulus with stars and the Milky Way between them. Very nice. |
| rain, thunder (`rain`, `thunder`) | The sky closes in: dark, heavy storm bases with lighter tops, a few blue gaps. (2026-12: no gaps now, rain and thunder close the sky into a deck, see section 4.) |
| above the clouds (`above`, 380 high) | **Fixed this session**: from above, the whole deck showed as flat grey haze (the "fade into the horizon" from the afternoon only makes sense for a camera below the layer). Now: white cauliflower tops in front of the hazy ground. `clouds_above_BEFORE-fix.jpg` vs `clouds_above.jpg`. |
| inside the cloud layer (`inside`, 250 high) | **Fixed by the WIP finished this session** (finer steps near the camera inside the layer): the checkerboard pattern on the clouds against the sky is gone; a little speckle remains on far clouds seen through near fog. `clouds_inside_BEFORE-fix.jpg` vs `clouds_inside.jpg`. |

### 7.2 While turning (video `nubes_giro_M3_vs_antes.mp4`: 12 s of our clouds turning a full circle, then 12 s of the old ones)

Recorded with the in-game recorder (run c16, 1512x982 60 fps; the bench turns 30 degrees per second). Most of the sky is
stable: no crawling noise, no smearing behind the clouds, the clouds keep their shapes. **Open problem:** some cloud edges
that move across the screen show a **comb / hatching pattern** (teeth ~6 history pixels apart, i.e. 2 march blocks), most
visible on bright edges against blue sky (frames `giro_peine_*.png`). The vanilla clouds in the same video are clean, so it
comes from our checkerboard reconstruction. Tried this session: clamping the reprojected history to this frame's march
range while the view moves (the usual TAA cure for resampling build-up): no visible change in the same frames (run c20),
so it was reverted. Diagnostics (same spin, same frame of the video, crops in `work/release/M3-clouds-screenshots/`):

| Run | Setting | Moving cloud edge |
|---|---|---|
| c16 / c20 | default (3x3 checkerboard) / + history clamp while moving | comb (`giro_peine_zoom.png`) / same comb |
| c22 | `checker=1` (every history pixel marched every frame) | **clean**, a little soft |
| c24 | non-marched pixels lean 60 % toward this frame's upsampled march while turning (tried, reverted) | same comb, hatching spreads inside the clouds |

Reading: the comb needs the checkerboard, and neither clamping nor feeding the current march into the history removes it.
That points at the **reprojection itself being off by a pixel or so per frame while turning** (under a pure rotation it
should be exact at any distance): each pixel is corrected only when it is marched (10 % weight, once every 9 frames), so
the error piles up differently per checkerboard slot = teeth; with checker=1 every pixel is corrected every frame, the
error stays small and uniform (soft edge instead of a comb). To check next: whether `prevViewProj` (ShadeFrameUpdater:
last frame's matrix shifted by the camera motion; with the TAA jitter removed in CloudParams.pack) really is the matrix
the history was rendered with on every frame (e.g. a frame where the level renders twice, or the jitter not being in
`f.viewProj`), e.g. with a debug mode that outputs |puv - true previous uv| while the bench turns.

### 7.3 Cost (in-session A/B: phases `clouds` / `clouds_off` / `clouds2`)

Balanced, DRS off, 3024x1964, noon, the overview point turning a full circle 8 degrees up in 12 s (about half the screen is
sky); `clouds_off` = `mcopt.shade.clouds.pause`, i.e. m2.1's vanilla clouds (which cost a little themselves). Whole-frame
GPU ms (`gpu.gpuMsPerFrame`).

| Run (time, power) | Build / flags | clouds | clouds_off | clouds2 | Cost (on - off) | Clean? (cpu-load during the phases) |
|---|---|---|---|---|---|---|
| c9 (14:38, battery) | 3e78c47-era, balanced | 8.38 | 7.83 | 8.33 | **+0.55 / +0.50** | yes (108-166 %) |
| c10 (14:58, AC) | same | 8.69 | 7.95 | 8.50 | **+0.74 / +0.54** | yes (112-195 %) |
| c11 (18:08, AC) | WIP + timer | 8.75 | 8.22 | 8.70 | +0.53 / +0.48 | no: 433-794 % in clouds_off |
| c12 (18:30, AC) | + fixes, timer | 8.97 | 8.14 | 8.97 | **+0.83 / +0.83** | yes except the first seconds |
| c12 (18:51, AC) | same, `scale=0.4` | 8.86 | 8.07 | 8.95 | +0.79 / +0.88 | partly (484 % at the start) |
| c19 (19:14, AC) | branch head code, no timer | 9.34 | 8.42 | 9.17 | **+0.92 / +0.74** | yes (101-117 %) |
| c19 (19:37, AC) | same, `steps=16` | (9.62) | 8.62 | 8.84 | (contaminated) / +0.22 | clouds phase no (544-761 %), rest yes |
| c19 (19:53, AC) | same, `shadows=false` (no cloud shadow map, no shadow fetch in terrain/water/VL) | 8.63 | 8.11 | 8.49 | **+0.52 / +0.38** | yes (106-137 %) |
| c23 (19:56, AC) | same, `steps=20` | 8.28 | 7.69 | 8.36 | **+0.58 / +0.66** | yes (101-141 %) |
| c23 (20:08, AC) | same, `steps=16` | 9.20 | 8.31 | 9.19 | **+0.89 / +0.89** | yes (106-189 %) |
| c26 (20:07, AC) | + VL cloud-shadow fetch along the ray / skipped in terrain shadow, `steps=24` | 8.64 | 7.97 | 8.67 | **+0.67 / +0.70** | yes (102-147 %) |
| c26 (20:12, AC) | **branch head** (+ VL change, 20 steps) | 9.13 | 8.24 | 8.86 | **+0.89 / +0.63** | yes (85-116 %) |
| fx6 (22:20, battery) | e9fe3a0 (fog fix + horizon dt cap), DRS off | 8.66 | 7.90 | 8.71 | **+0.76 / +0.80** | yes (120 %) |
| cf1 (22:48, battery) | 666b4b4 (+ noiseDrift 1; same cost) | 9.15 | 8.39 | 8.97 | **+0.76 / +0.58** | yes (109 %) |
| cf6 (23:07, AC) | 210a644 (fog fix, **before** the dt cap) | 9.10 | 8.25 | 9.05 | **+0.85 / +0.80** | yes (78 %) |

Reading, in plain words: the volumetric clouds cost **about 0.6-0.9 ms of GPU per frame at balanced** on this scene
(about 7-10 % of the frame; ~115 instead of ~125 fps here), against the bible's E05 budget of 0.30-0.45 ms: **over
budget, roughly by 2x**. Between runs the same build moves by +-0.15 ms (the whole frame itself drifted between 7.7 and
8.6 ms this evening with nothing changed: other agents, thermal state), so only the bracketed in-run deltas mean anything,
and differences under ~0.2 ms between runs are noise. What the variants say:
- the march's size does not drive it: history scale 0.4 vs 0.45 and 16 / 20 / 24 steps all land in the same 0.6-0.9 band
  (the one early "+0.22 ms at 16 steps" phase did not repeat: noise);
- the cloud shadows (the map plus one fetch per lit pixel in terrain/water and per VL step) are the biggest identifiable
  part: without them +0.38-0.52 ms. The VL fetch was made cheaper (no matrix, skipped inside terrain shadow; c26);
- the timed passes add up to ~0.55 ms per frame (section 5), the rest is the consumers and the extra render passes.
Balanced now marches 20 steps (same look in the shots, a little less work), but the saving is below the noise.
Ways to reach the budget (not done, for the integration/next step): shadow fetch only where the sun term is non-zero in
terrain (as done in VL), cloud shadow in VL every other step, the dome and shadow map in the same command encoder as the
march (fewer render passes), resolve + march at checker 3 with a smaller history for balanced, or accept ~0.6 ms as the
price (the sky is most of the screen in this scene: the worst case).

## M3.1 performance (2026-10-08, branch `m3.1-clouds` from m3-int 857bd0e)

### Tools (for pricing inside one session)
- `mcopt.shade.clouds.dev` (int bits, **read every frame**; 0 normally; `CloudConfig.DEV_*`): passes reach them in
  `CloudParams.lightDir.w`, consumers in `ShadeLook.clouds1.z` (`shadeCloudDev`, shade_clouds.metal).
  Pricing: 1 no march+resolve, 2 no shadow map/dome pass, 4 no sky composite, 8 no fog lookup, 16 no cloud-shadow use
  (clouds0.z = 0), 32 VL ignores clouds, 4096 history scale `mcopt.shade.clouds.scaleAlt` (0.4).
  M3 way back: 256 fog, 512 VL, 1024 resolve, 2048 march sky lookup, 8192 noise mips, 16384 dome cadence
  (28416 = all of them = M3; `mcopt.shade.clouds.lean=false` sets them all).
- mcbench (`CloudShots`): `-Dmcbench.cloudsDev=<bits|off>,...` adds phases `clouds_d1..d8` after `clouds` (each with
  those dev bits; `off` = paused like clouds_off) -> several A/B pairs per session. Script:
  `work/notes/m3-2026-10-07/clouds-m31/run.sh <jar> <label> <list> [jvm] [shots]`; analysis
  `clouds-m31/summary.py <result dir>` (per phase + least-squares fit gpu = a + b*phase + offset[dev]: drift-corrected
  price of each variant, with the residual sd); `clouds-m31/imgdiff.py` (PNG diffs).
- Offline: `CLOUDS_DEV=<bits> tools/shade/clouds/run.sh time 3024 1964 0.45 24` (real passes, quiet GPU).

### Where the cost is (run `20261008-075402-m31c-1`, balanced, DRS off, battery, perf spin 8 deg up)
Drift-fit offsets vs all on: no passes (dev 3) **-0.64 ms**; no sky composite +0.04, no fog -0.06 (lean fog already),
no cloud-shadow use -0.02, no VL clouds +0.02 (all noise); paused (vanilla clouds) -0.67. So **the price is the passes**;
the consumers are ~0 once gated (vanilla clouds in "off" cost about what the consumers do). In-game GPU timer per frame:
march **0.40-0.45**, resolve **0.19-0.21**, shadow 0.03-0.05 / 4, dome 0.11-0.12 per update.
Offline (quiet GPU): march 0.21-0.27, resolve 0.18 (= DRAM bandwidth: ~18 B/px at 1362x885), shadow 0.045, dome 0.10.
March split (offline experiments): pass overhead 0.04, primary density march ~0.11, light march ~0.10 (its 3D-noise
samples ~0.05), dUp ~0.01, fine detail ~0. The march does not scale with ray count (scale 0.36: -36 % rays, -20 % time;
checker 1: 9x rays, 4.8x time): fetch coherence and the long horizon rays dominate.

### What changed (each commit; flag `mcopt.shade.clouds.lean`, default true)
| Commit | Change | Dev bit (M3 way) | Measured |
|---|---|---|---|
| e8719e7 | `shadeFogAir2` (shade_m2.metal, shared): the clouds behind terrain are looked up only where their blend weight max(ap*0.6, border-fog edge) can show (faded in 1.5-3.5 %: terrain nearer than ~75 blocks skips the fetch; border fog keeps full clouds) | 256 | part of the run-2 OLD delta |
| e8719e7 | `vl.metal` (shared): cloud shadow fetched on at most every other lit VL step, held for the next | 512 | ~0 |
| e8719e7 | `cloud_resolve`: the 5 march distances by 2 gathers | 1024 | resolve -3..-6 % offline |
| e8719e7 | `cloudSky`: sky LUT lookup only where a cloud was hit (exact) | 2048 | march -2 % offline |
| 54d3c0c | **noise mips**: M3's `cloudRep` sampler had no mip filter, so `level(lod)` was ignored (level 0 at any distance). Now `cloudRepMip` (nearest level, lod dithered per sample; shadow map stays level 0) | 8192 | march and dome **-10..-15 % offline**; image diff mean 0.3/255 (far billows only) |
| b89cbb5 / 91fad2d | reflection dome every 8th frame at performance/balanced (`mcopt.shade.clouds.domeEvery`) | 16384 | ~-0.014 ms/frame |

### Prices (in session, drift-fit, balanced, DRS off, battery)
| Run | M3.1 (lean) vs paused | M3 path (dev bits) vs M3.1 | so M3 price |
|---|---|---|---|
| m31c-1 (07:54, jar 1) | +0.67 | +0.25 (dev 3840, one phase) | ~0.92 |
| m31c-2 (08:07, jar 2) | +0.65 | **+0.22** (3 old phases vs 4 new, sd 0.07) | ~0.87 |
| m31c-4 (08:14, jar 4, 3 off + 3 old + 4 new phases) | **+0.71** | **+0.06** (sd 0.07) | ~0.77 |
Reading: the clouds now cost **~0.65-0.71 ms** (before: ~0.77-0.92 in the same sessions). The two careful runs disagree
on the saving (0.22 vs 0.06 ms): the honest figure is **~0.1-0.2 ms saved**, target 0.5 not reached. History scale 0.4
(dev 4096, m31c-2): resolve timer 0.20 -> 0.15 but whole frame +0.03 +- 0.07 (no gain measured): not adopted.

### Look
Shots (`bench-results/20261008-080722-m31c-2` new, `20261008-081233-m31c-3-oldlook` M3; noon_south, sunset_west, water,
inside, above): same character, no new banding/comb/blocks; the sunset sea keeps Gael's fixes (no light lines, no
rectangles; the faint glints in the sunlit gaps are in both). The clouds moved between the runs (wind), so the pixel
diff is not meaningful: **next: re-shoot both with `-Dmcopt.shade.clouds.wind=0`** (same clouds) and diff.

### Tried and dropped (offline, run.sh time)
mip_filter::linear (no gain: two levels), far light samples with the noise mean (no gain), steps 12 (~0), 4x4 not tried
(comb risk), history scale 0.4/0.36 (resolve scales, march barely).

### Next steps (to reach <= 0.5 ms)
1. Empty-space skip in the march: a max-reduced mip of the weather map (g + 0.55 r) baked once, coarse steps of 64+ blocks
   where no cell can hold cloud (the primary density march is ~0.11 ms offline).
2. The light march (~40 % of the march): amortise (e.g. a low-res light-transmittance volume around the camera every few
   frames) instead of 3 samples per in-cloud step.
3. The resolve is DRAM-bound (18 B/px): only fewer pixels or fewer bytes help (R11G11B10 S + R8G8 T/age = 12 B/px, but
   watch requantisation banding).
4. Run the cloud passes off the critical path (async compute queue / the previous frame's history sampled with
   prevViewProj) so their latency-bound tails overlap terrain work.

### Shared files touched (integration)
`shade_m2.metal` (shadeFogAir2: `edge` computed before the clouds block, gate; behaviour otherwise identical),
`vl.metal` (cloud shadow hold, dev bits), `sky.fs.metal` (dev bit 4 only), `shade_clouds.metal` (dev helpers),
`clouds.metal`, `CloudConfig/CloudParams/ShadeClouds.java`, `tools/shade/clouds/*` (CLOUDS_DEV),
`work/mcbench` (`CloudShots.java`, `BenchDriver.REC_PHASES` + clouds_d1..d8; commits 862d838, a52ef55).
`ShadeLook.clouds1.z` now carries the dev bits (was reserved), `CloudParams.lightDir.w` too.

## M3.3 (2026-10-08, branch `m3.3-clouds` from m3-int 397e241): comb fix and price

### Flags (all read every frame; each off = M3.2's way; `CloudConfig.modeBits()` -> `CloudParams.shadowDir.w`)
| Flag | Default | Mode bit (shader) | Dev bit back to M3.2 | What |
|---|---|---|---|---|
| `mcopt.shade.clouds.stable` | true | 1 `CLOUD_MODE_STABLE` | 32768 | march start offsets from a per-pixel hash (not IGN); resolve `cloud_resolve_st` carries the clouds' distance in the history (R16Uint data: age 4 bits + log2 distance 12 bits), reprojects with the nearest cloud distance of the pixel's 2x2 history neighbourhood, young pixels (age < 3) lean toward this frame's upsampled march. Switching it drops the history once (different data target) |
| `mcopt.shade.clouds.halfLight` | true | 2 `CLOUD_MODE_LIGHT2` | 65536 | the light march (+ the sky-light sample above) on every other in-cloud sample; the samples between take the mean of their neighbours' |
| `mcopt.shade.clouds.batch` | true | 4 `CLOUD_MODE_BATCH` | 131072 | a march sample's texture fetches issued together (density + its light march + sky-light sample; the cirrus' first fetch and the sky LUT before the march; the shadow map's six samples): same values |
| `mcopt.shade.clouds.pair` | true | 8 `CLOUD_MODE_PAIR` | 262144 | empty-air tests two at a time (both fetches together; same tests, same order, bit-exact) |
All four off at once: `-Dmcopt.shade.clouds.dev=491520` (what the bench's "old" variants use).

Added in the resumed session (all clouds-owned files):
| Flag | Default | What |
|---|---|---|
| `mcopt.shade.clouds.m33` | true | master switch: false = every M3.3 change off at once (mode bits 0 and the M3.2 checkerboard defaults) = M3.2 exactly |
| `mcopt.shade.clouds.checker` | P 3, B 3, Q 2, U 2 (see Status for the 4x4 decision) | now 1..4 (was 1..3); 4 = 4x4 Bayer slot order, visit cap 8 (`maxAge`), the noise mips of 3x3 |
| `mcopt.shade.clouds.checkerAlt` + dev bit 524288 | 4 | in-session pricing: the dev bit switches the checkerboard to checkerAlt (the history is re-made once) |
| `mcopt.shade.clouds.freeze` | false | read every frame: no wind displacement (clouds stand still): variant look shots inside one session (bench) |

### Shared files touched (integration)
None of the shared list. Clouds-owned only: `clouds.metal` (passes), `native/mcclouds.m` (pipeline `cloud_resolve_st`,
R16Uint data targets `dataSt[2]` next to the R8 ones, render flag 16), `CloudConfig.java` (flags, mode bits, dev bits),
`CloudParams.java` (`mode` -> shadowDir.w), `ShadeClouds.java` (mode per frame, history drop when the stable bit changes,
flag 16), `CloudNative.java` (doc), `tools/shade/clouds/*` (offline preview: turning, wind scale, scenarios inside /
horizon_sunset, mode-aware resolve, `CLOUDS_DEFS` / `CLOUDS_RES` / `CLOUDS_DUMP` for experiments). `work/mcbench`
`CloudShots.java` (own file): `-Dmcbench.cloudsVariants`, scenes `turn_south` / `turn_sunset` (commit 89f72df).

### Price (item 2): where the time goes and what the M3.3 changes do
Offline profile (`work/notes/m33-2026-10-08/clouds/pvprof.sh`, `pvprof1.out`; `run.sh time` 3024x1964, history 0.45, M3.2
mode, instrumented copy via `CLOUDS_RES`): march 0.21-0.27 ms = pass overhead + output **0.04** (shader returning at once)
+ per-ray fixed work (segment, cirrus, sky LUT) ~0.01 + the loop **~0.12-0.14** + its light march **~0.05-0.08** (all light
removed: 0.16-0.19); cirrus and the four phase lobes ~0. Resolve 0.19-0.24 (bandwidth), dome 0.10 per update (1 in 8
frames), shadow 0.045 per update (1 in 4). Work counters (`CLOUDS_DUMP`): an average ray does ~4.5 loop iterations, ~3
empty-air tests, ~2 in-cloud samples and ~1 light march (dense clouds: 2 samples reach T < 0.02).

In game, run 2 (`bench-results/20261008-103827-m33c-2`, AC, wind 0, f9196f2; phases 12 s, dev bits per phase; residual
sd 0.03 ms, cpu median 113 %; the first phase was disturbed by an offline timing batch of ours and is left out):
whole-frame GPU ms: default 9.02 (2 phases), all M3.3 off 9.05 (2), halfLight off 9.03, batch off 9.00, stable off 9.00,
pair off 9.03, clouds paused 8.42 (2): **the clouds cost ~0.60 ms, M3.3's changes move it by less than the noise
(+-0.05)**. Pass timers (`timerphase.py`, median per phase type): march 0.395 (default) / 0.419 (all off) / 0.413 (batch
off) / 0.407 (pair off) / 0.394 (halfLight off); resolve 0.248 (default) / 0.219 (stable off) / 0.201 (all off); shadow
0.101 per update with the batched shadow samples vs 0.048 without (removed in 9898b7b). Reading: batch and pair save
~0.01-0.02 ms each on the march, halfLight nothing (now off by default: no gain for a look change), the comb fix's resolve
costs ~+0.03-0.05 ms (its 2-byte data target and the second gather). Net ~0, so **the target <= 0.5 ms is not reached**
(~0.6 ms at balanced in this sky-heavy spin). The march is not dominated by its fetch chain (batching it gained ~5 %) nor
by its light march (halving the light marches gained nothing measurable in game); a third of the offline march is pass
overhead and the resolve is DRAM-bound, so the remaining levers are fewer pixels (history scale 0.45 -> 0.4: resolve
timer 0.20 -> 0.15 in M3.1, whole frame not measurable then), a 4x4 checkerboard (now that the comb is fixed, march rays
-44 %, more grain in motion) or the async/previous-frame scheme of "M3.1 performance" step 4 - each a look/latency
trade-off for Gael to choose, not done here.

## Game ticks (/tick freeze, step, rate)

The game's own clouds move by game ticks, so `/tick freeze` stops them. Ours, their shadows and the waving foliage kept
moving: each integrated real frame time. They now run at the level's tick rate (`ShadeTicks.rate`: 0 while frozen, 1 at
20 ticks per second, scaled by `/tick rate`; a `/tick step` moves them for its ticks):

- `ShadeClouds`: the wind step (`move`), which also carries the cloud shadows and the blocky cells.
- `ShadeFoliage`: the wobble and gust phases of plants, leaves and vines.
- `ShadeFrameUpdater` / `ShadeWeather`: the weather's seconds (the wind's slow wander and gusts, the rain's slant), and the
  easing of the wind's direction, which ran on its own nanosecond clock and kept turning the plants for ~6-18 s after a freeze.

The water's and the sky's clocks stay on real time. `mcopt.shade.tickTime=false` (read every frame) restores real time
everywhere. `ShadeTicks.rate` takes the `TickRateManager`, not the level: passing a `ClientLevel` as a `Level` made the
verifier load game classes in `ShadeClouds`, which the offline checks reach (`ShadeLook.pack`), and lightingcheck died with
`NoClassDefFoundError`.

Measured on M1 Max, 2560 x 1440 at render scale 0.8, in the bench's variant shots, which freeze ticks around the shots
(five shots ~2 s apart, each compared with the first; mean absolute difference per channel, 8-bit):

| | main | this change |
|---|---|---|
| sky with clouds (top 45 %) | 5.86, 9.48, 12.02, 13.85 | 0.76, 0.76, 0.82, 0.80 |
| ground with grass, flowers and their shadows | 3.74, 4.24, 6.63, 7.69 | 0.58, 0.31, 0.45, 0.69 |

With foliage, leaves and push off in the same session the ground gives 0.64, 0.62, 0.20: what is left is TAA's noise. No GPU
work changes.

## Daily weather profiles and the high layers (merged from the old branch)

Brought from the branch that had the realistic-high-layers cloud work (its look was inspired by the pictures of other shader packs;
none of their code is in it); everything else on that branch was out of date and stayed behind. Nothing here is measured yet (no ms, no pictures): run `tools/shade/clouds/run.sh` and a bench variant shot first.

- **Daily weather** (`CloudWeather.DAILY`, `CloudConfig.dailyWeather()`, opt-in: default off): twenty profiles, each with cumulus,
  large-cumulus, altocumulus, cirrus and high-sheet coverage and density. The two cumulus families merge into this mod's one
  cumulus system (their union sets the coverage, the large share the type). `dailyMode` is 3 shuffled bag (the default), 0 sequence,
  1 deterministic random, 2 fixed (`dailyPreset`); `dailyOffset` shifts the sequence; `dailyTransition` is the blend time in seconds. Every value of
  every profile is a live key, `mcopt.shade.clouds.day<N>.<name>`. With the key off the humidity weather runs as before; clear
  days, coherent weather and rain still apply on top. The ticks change (see "Game ticks") reaches it: `WEATHER.update` takes
  the tick-scaled step.
- **Shuffled bag, rarity, gradual changes and daily variety** (`CloudWeather.dealt`, `weights`, `profile`; keys `dailyMode` 3,
  `dailyRarity`, `dailyGradual`, `dailyVariety`, `dailyLink`, `day<N>.weight`): in mode 3 each round of twenty days draws twenty
  cards from the profiles by their weights (`WEIGHT`: 2.0 for the common fair skies, 1.2, 0.8, 0.5 for the clear sky and the heavy
  overcast and towering ones, 0.3 for the full storm; systematic resampling, so a profile of weight w gets 20 w / sum cards: a
  common one about twice a round, the storm about once in 70 days; all weights equal = exactly one each). The cards are shuffled
  (hash of the round and `mcopt.shade.clouds.seed`) and then put in a better order by repeated best swaps, minimising a cost:
  the same profile twice running is ruled out, and with `dailyGradual` a step in `LOAD` (how much sky a profile closes, 0..1,
  derived from the table) above `MAX_STEP` (0.45) costs more the bigger it is. The last card never moves and the first is judged
  against the previous round's last card as drawn, so a day needs two rounds only and the answer does not depend on which day
  is asked first; the last two rounds are cached. Measured over 100 000 days: no profile twice running, appearances match the
  weights, 1.6 % of days still step above 0.45 (8.5 % without the fixing; what is left is forced by the cards: the heavy
  profiles have few close neighbours). Mode 1 (random) picks by the same weights. `dailyRarity` blends the weights toward all-equal
  (0 = the plain bag); `dailyOffset` shifts the days. On top, each day scales each of its profile's ten values by up to
  +-`dailyVariety` (0.15) from three signed rolls of the day number: the whole day's, the layer's (a layer's coverage and
  density share it) and the value's own, with `dailyLink` (0.7) the share of the first two (correlation of a layer's coverage
  and density 0.74 at 0.7, 1.0 at 1, 0 at 0; the deviation is at most `dailyVariety`, typically about half). A zero stays zero,
  the same day always gives the same values, and the blend into the next day stays continuous (0.0016 per step at most over
  200 days). Not looked at in the game yet: the 0.15 and the weights are untried guesses.
- **High layers** (`CloudConfig.MODE_REALISTIC` = 128, `mcopt.shade.clouds.realistic`, default on; the curled cirrus
  `cirrusIntortus` and the high sheet `highSheet` are each opt-in, default off): the curled cirrus (cirrus intortus,
  `cloudCirrusCurled` / `cloudCirrusIntortus`) a little above the fibratus, and a high sheet of broken blankets (`cloudStrat`)
  between the cumulus and the altocumulus. Not drawn in the blocky or vanilla styles. The cumulus keeps main's look. Rain and
  thunder close the sheet in (`rainCoverage`, `thunderCoverage`). The mode bit is read on the Java side only.
- **The sheet's shade on the cumulus** (`cloudSheetShade`, `CloudConfig.sheetShadow()`, key `mcopt.shade.clouds.sheetShadow`,
  default 0.5 = 50 %; only with the high sheet on): the cumulus' light is dimmed a little where a patch of the sheet stands
  between them and the sun, so the lighting agrees with the sheet's shadow on the ground. One value per ray, at the cumulus'
  hit distance: the sunward line is followed up to the sheet's altitude (the projection the ground shadow map uses), the sheet's
  shape is read from the weather map at mip 3 (`SHEET_SHADE_BLUR`) at that point and at four points 160 blocks around it
  (`SHEET_SHADE_RADIUS`), and the five are averaged, so no patch edge shows. Optics as the ground's (`exp(-0.16 tau)`), and the
  sun's dimming reaches the colour only by `sheetShadow` (the sky's light goes on lighting the cumulus). It scales `cu.S` before
  the aerial blend, so fog still mixes over it; the dome (reflections) takes it too. Costs ten weather-map fetches per cumulus
  pixel when a sheet is up, none otherwise. Not measured and not looked at yet: the strength and the blur are untried guesses,
  and the Metal source has only been read, not compiled (no Metal compiler where it was written).
- **Naming** (clean-up of the old "Eclipse" names): `MODE_ECLIPSE` is now `MODE_REALISTIC`, `CloudConfig.eclipse()` is
  `realistic()` and `cloudCirrusEclipse` is `cloudCirrusCurled`. Removed as never called: `cloudEclipseProfile`,
  `cloudEclipseErode`, `cloudSampleLightEclipse`, the `CLOUD_MODE_ECLIPSE` define, and the four keys that only they read
  (`eclipseErosion`, `eclipseBeer`, `eclipseGain`, `eclipseAmbient`). Their 16-byte slot at offset 560 stayed so no offset moved:
  it is now `sheetShade`.
- **Cloud shadows**: `shadowStrength` now runs 0 to 3 (default 1.6, was 0 to 1 and 0.8). `shade_clouds.metal` reads the map
  through a small blur (`shadeCloudShadowMap`) and clamps the weight at full occlusion; the shadow pass in `clouds.metal`
  also takes the sheet's, the curled cirrus' and the altocumulus' shadows, soft and low in contrast.
- **Layout**: `CloudParams.SIZE` is 640 bytes again (32 float4; the sheet-shade, curled-cirrus, sheet and HG blocks at 560 to 624).
  `tools/shade/clouds/cloudpreview.m` has `PB = 640`.
- **Menu**: the Clouds page's cirrus entries say "fibratus"; new pages "Daily weather" (the keys above and the twenty
  profiles) and "High clouds" (curl, filaments, size, softness, sheet height, thickness, holes, rain and thunder). New texts
  are in both translation tables.
- **Merged with main's `clouds.metal`**: main's temporal-reprojection reads (`now = cur.read(mp)` only where `mine`, `jump`
  or `drift` need it) are kept; the old branch read it unconditionally.

## Under another mod's sky, and Minecraft's clouds under water (2027-01-01, issue #216)

These clouds are composited by the shader's sky pass. When another mod draws the sky (`ForeignSky`) nothing shows them but the water, so
`ShadeClouds.update` skips them whole (`mcopt.shade.foreignSky`). With Clouds: Minecraft and the eye under water, it draws the game's clouds with the
blocky march instead (`ShadeClouds.borrowed`, `mcopt.shade.water.cloudsBelow`). Both are described in `WATER.md`, "Another mod's sky".
