# M1 optimization log (native shading, branch `m1`)

Everything here was measured in game. Setup:
- Runner: `work/bin/mcbench-run`, instance "mcopt DEV".
- Display: 3024x1964 exclusive fullscreen on the M4 14".
- Route: bench route (spin + flight), RD 16. Metrics come from results.json.
  - "GPU ms" is `gpu.{spin,flight}.gpuMsPerFrame`.
  - fps is CPU frames per second.

The machine was in use during every run (Safari, Chrome, Zoom, the Claude app, other agents' builds), so treat any
single number as ±10-15 %. Differences under about 0.3 ms GPU need several runs to be believed.

## Tools added for pricing

- **`-Dmcopt.shade.dev=<bits>`** (`ShadeFrame.sunPath.z`, `SHADE_DEV_*` in `shade_common.metal`): switches shading
  features off at runtime through uniform branches, with no rebuild.

  | Bit | Switches off |
  |---|---|
  | 1 | fog LUT lookup |
  | 2 | shadow lookups |
  | 4 | sky shading (sky becomes a flat colour) |
  | 8 | water reflection |
  | 16 | all terrain lighting (albedo only) |

- **`-Dmcopt.metal.trace=spin+N`** (`TracePhase`): mcopt's per-encoder GPU profile now starts N submits after the bench
  enters a phase. Before this, the profile needed a fixed submit index, which varied from 11k to 72k between runs.
  - The profile lines are now written with `println`. The game's log drops `printf` output, so before this change the
    profile never reached latest.log.
- **Encoder numbering:** the far cascade is drawn only every 4th frame, so it shifts the profile's encoder numbers.
  Use `-Dmcopt.shade.shadowFarEvery=1` when reading per-encoder numbers.

## Where the time goes

Shade-off reference: `m1-off`, `m1-off2`, `tr-off`.

| Config | Spin GPU ms | Flight GPU ms | Spin fps | Flight fps |
|---|---|---|---|---|
| shade off (upstream path) | 1.72 | 2.02–2.20 | 578 | 452–493 |
| shade on, `dev=31`, no shadows: everything off except the passes themselves | 2.17 | 2.76 | 460 | 358 |
| shade on, `dev=16`: no terrain lighting maths | 2.41–2.84 | 2.97 | 330–414 | 331–335 |
| shade on, no shadow map (`shadows=false`) | 3.32 | 3.52 | 298 | 281 |
| shade on, everything (final defaults) | 3.75 | 4.45–4.65 | 263 | 212–220 |

Per-encoder profile (`trd*` runs, far cascade every frame, µs averaged over 100 submits, under profiling overhead):

| Encoder | Vertex µs | Fragment µs | Notes |
|---|---|---|---|
| Near cascade | 10–20 | 40–50 | ~3–25k quads. Light-space casters push it to ~25k |
| Far cascade | 90–130 | 75–115 | ~35k quads with camera casters. Light mode: 250–390k quads every 4 frames, about +0.15 ms per frame on average |
| Sky + Main, shade off | 1010 | 1783 | |
| Sky + Main + its second encoder, shade on | 450–880 | 2450–2770 | |

Reading:
- **Terrain lighting** (shadeLit + tone curve + fog per pixel) is the largest item, ~0.7–1.3 ms.
- **Shadow lookups** cost ~0.3 ms. The shadow passes themselves cost ~0.25 ms.
- **Sky shading** costs 0.2–0.4 ms, because the full-screen sky triangle's pixels behind cutout leaves still get shaded.
- **Water reflection** costs ≤0.2 ms.

Total: shade on is about +2.0–2.4 ms of GPU per frame over upstream. That is ~4 ms per frame, or ~250 fps on the
route: twice the 120 fps target.

## Done (kept)

| Change | Effect |
|---|---|
| **Sky LUT height mapping `dir.y = v²`** instead of `elevation = v²·π/2` | Every sky and fogged-terrain pixel now looks up with a sqrt instead of an `asin`. Not separable from noise in game; the headless skytime test showed no regression |
| **No fog LUT lookup when the fog weight is under 0.002** (pixels within ~10 blocks) | Small, free |
| **No shadow lookups where sky light is below ~4** (the direct-light gate is 0 there: caves, under overhangs) | Saves the whole shadow cost underground. Not on the bench route |
| **Light-space caster culling by default** (`shadowCull=light`) | +0.0 ms spin, +0.15 ms flight, against a large stability win: no shadow popping when turning |
| **Blit-based debug tiles and opaque far cutout** (shadow branch, carried over) | |

## Tried / rejected / deferred

| Idea | Status |
|---|---|
| Lower Mie (haze) in clear weather to make the horizon bluer (`mie 1 → 0.55`) | **Rejected**: the horizon colour barely changed (the whitening is Rayleigh optical depth, not Mie), and sunsets lost glow. Used a sky saturation factor (1.3) instead |
| Water fog colour darkened under water | **Superseded in the review round**: `ShadeFogMixin` now changes the game's fog colour itself under water (which is also the clear colour), so the clear colour and the terrain fog agree: no band |
| Display-space sky LUT (bake exposure, tone curve and vanilla fog-mix into the LUT, so a sky pixel is one sample) | **Deferred to M2**: saves at most ~0.2 ms. The M2 HDR target and post tonemap change this code anyway |
| Per-vertex fog/sky colour (move the LUT lookup to the vertex stage) | **Deferred**: terrain is vertex-heavy on Apple, and an extra half3 varying costs every vertex. Not worth it at ~4 ms |
| Split the far cascade redraw over 4 frames (even cost per frame) | **Deferred**: with light-space casters the far redraw is ~0.6–0.8 ms every 4th frame. Frame-time data shows no 4-frame periodicity in the slow frames (they come in clusters at specific view directions), so it isn't the cause of the 1% lows |
| Depth16 shadow map | **Not needed**: same speed in the headless bench, and memory is not tight |

## 1% lows (diagnosed in the M1 review)

- The earlier reading ("slow frames are long on the GPU, in clusters at fixed view directions; suspects PSO compiles and
  Sodium uploads") was wrong. The bench CSVs show render-thread stalls instead: CPU frames of 15-22 ms while GPU frames
  stay at 3-6 ms, followed by GPU idle gaps of 7-12 ms (m1-final4: 41 of 70 slow spin frames sit next to an idle gap
  over 4 ms, only 6 are long on the GPU). The spin turns once in 20 s, so a "fixed view direction" is never revisited.
- Mechanism: the drawable is acquired on the render thread and presented from the frame's own command buffer. With
  ~4 ms GPU frames, 2 frames in flight and more presents than the 120 Hz panel shows, the drawables stay held long
  enough that `nextDrawable` blocks the render thread. At 1.7 ms (shade off) they free up sooner.
- Ruled out: GC (about 10 G1 pauses in 40 s against ~150 slow frames), shadow caster listing (0.07-0.10 ms CPU per
  frame), the ShadeFrame ring.
- **Fix (kept): `-Dmcopt.metal.presentQueue=acquire` is the default while `mcopt.shade=true`** (Shade.init sets it when
  the user didn't set the property; mcopt's own opt-in second-queue present that also acquires the drawable on the
  present side). Same-session A/B on the previous jar (occ pinned off): spin 1% low 93/71 -> 152 fps, flight 59 -> 111
  fps; it costs ~0.25 ms of GPU per frame (the staging copy).

## M1 review round (look and cost)

Same-session A/B, `-Dmcopt.metal.occ=false` pinned, perf scenes only (ab-old*/ab-new*/tr-* under
work/bench-results/20261006-15*/16*):

| Build | Spin GPU ms/frame | Flight GPU ms/frame | Notes |
|---|---|---|---|
| m1-final4 jar | 3.74-3.75 | 4.51-4.52 | presentQueue off |
| review build, first cut | 4.48-4.60 | 5.19-5.22 | presentQueue acquire (+~0.25) |
| review build, presentQueue off | 4.26 | 5.04 | |
| review build, cheaper tone curve, presentQueue off | 4.04 | 4.78 | trace run |

Per-encoder (trace, main pass): vertex 1389 -> 1085 us (no quad-normal corner fetches: the face normal now comes from
the position's screen derivatives in the fragment stage; vertex outputs 56 -> 52 B), fragment 2681 -> 2802 us (the
hue-preserving tone curve, emissive and foliage terms; the per-channel part of the curve now runs only for pixels
above 0.6 output). Net cost of the new look: ~+0.2 ms per frame; with the present queue ~+0.45 ms.

Other changes: 32-quad shadow chunks (fewer padding vertex launches). Not done: the far-cascade 4-frame spike (see
SHADOW.md section 9).

Method notes for future pricing: pin `-Dmcopt.metal.occ` (MetalOccPick alternates split and plain blocks during its
trials and the profile otherwise compares different render paths; its pick is now logged with println), interleave
A/B runs, and check `ioreg -r -c IOAccelerator | grep "Device Utilization"` before a run: during this review other apps
kept the GPU 50-90 % busy with no game running, which doubled shade-off frame times in some runs.

# PTGI frame path outside the trace kernel

Setup: M4 Pro (20 GPU cores), built-in 120 Hz display, macOS 27 with a 5K external display attached. A
lantern-lit room with the camera held still by a tick data pack, noon, clear weather. Settings: shader preset
balanced, world resolution 50%, ray-tracing resolution 50%, traced scene 96 blocks, compute denoiser, no trial
switches, dynamic resolution off, vsync on, max fps 120. The window asked for 1728x1084 and macOS fitted it to
1728x1056 points (render 1728x1056, trace grid 864x528 instead of the 864x542 a 1728x1084 window gives). PTGI flipped
live every 20 s by the screenshot aid (on, off, on, off, on). Measured with an instrumented build (not in the repository): one log line a second with frames,
frame wall time and the GPU time of the command buffers that ended in that second (`GpuTimes`), plus the GI stage
readout, and `mcopt.own.int.frameLog` for per-frame render-thread CPU time and waits.

**Measurement trap: the game's idle frame-rate cap.** `options.txt` has `inactivityFpsLimit:"afk"` (the vanilla
default). After a minute without keyboard or mouse input the game caps itself at 30 fps: every frame then takes exactly
33.3 ms, with PTGI on or off (GPU 18-76% busy). Every unattended run without input hits it after 60 s, and so does a
player who stands still reading F3. The runs below set `inactivityFpsLimit:"minimized"`. At the lower load the GPU also clocks down, so the
stage times read higher (trace 15.5 ms capped against 12.6 ms uncapped in the same view).

## Where the frame goes (lantern room, medians over 55 s on / 32 s off)

| | PTGI on | PTGI off |
|---|---|---|
| fps (frame wall time) | 45.8 (21.8 ms) | 120.0 (8.33 ms, vsync) |
| render thread CPU per frame | 7.8 ms | 5.5 ms |
| render thread waiting for a frame in flight (GPU) | 13.5 ms | 0 |
| render thread waiting for a drawable (display) | 0.03 ms | 2.8 ms |
| GPU time per command buffer | 24.9 ms (busy 117%: frames overlap on the GPU) | 6.3 ms (76%) |
| GI stages (GPU) | 15.5: trace 13.7, denoise 0.80, compose 0.97, scene builds 0.38 | - |
| GPU frame outside the GI stages | ~6.3 ms (21.8 - 15.5) | 6.3 ms |

The frame is GPU-bound with PTGI on: the render thread spends 13.5 of its 21.8 ms waiting for the GPU, its own CPU work
(7.8 ms) is hidden. Frames are not quantized to vsync steps (wall times spread over 2 and 3 display intervals). The
part of the frame outside the GI stages costs the same GPU time as the whole PTGI-off frame, so path tracing adds no
measurable GPU work outside its own stages (the guide attachments, the extra render-pass break and the GI TAA variant
are within the ~0.5 ms this method resolves). Render-thread CPU per frame is 2.1 ms higher with PTGI on (7.9 against
5.8 ms means: frame render +0.9 ms, the GI scene upkeep and resolve encoding; frame extract +0.5 ms; client tick +0.6 ms,
mostly because at 46 fps each frame carries more of the 20 ticks a second), but per second the render thread does less
work and allocates less (33 against 60 MB/s) than at 120 fps without it. At 7.9 ms the CPU would allow ~125 fps: it is
far from limiting the frame. A reading of 28 fps, 36 ms with 21 ms of GI matches the idle cap (33.3 ms) plus a view
whose GPU frame is over 33 ms at the cap's lower clocks, not ~15 ms of unexplained work.

Outdoors, looking up past banners and leaves: 35.5 fps, 28.2 ms; GI 21.2 ms (trace 19.6,
denoise 0.74, compose 0.90, scene builds 0.59), render thread CPU 8.0 ms, waiting for the GPU 19.9 ms.

## The 3 ms denoise reading

The denoise stage costs 0.74-0.80 ms in game in both views when nothing else uses the GPU, and 0.60-0.82 ms in replays of
five 864x542 captures of real scenes (not included in the repository; `replay ... stages`, with no other GPU work
running): temporal pass 0.20-0.25 ms, spatial passes 0.17-0.23, 0.11-0.16 and 0.13-0.19 ms (timed as separate encoders
in an instrumented build). No frame of 160 replayed frames had a pass over
1.6 ms. The stage times are spans between timestamps at the start and end of the stage's encoder, so any other GPU work
that runs in that span counts in it. With other GPU work running (two fixture processes), the same replays read
denoise 1.4-3.6 ms: a block of 2-3 ms appears in one of the four passes, a different one each frame, never in an
uncontended run. So a 3.0 ms denoise reading in game is the denoiser's span with something else on the GPU in it, not
the filter doing 4x the work: candidates are other applications and the mod's own scene build jobs, which run in their
own command buffers on the same queue at any time in the frame (the view that read 3.0 ms also showed "scene 2.0 ms").
Nothing in the filter's own cost depends on the view enough to explain it (young texels' seed path, foliage and entity
texels and sky texels all included in those captures).

## Done (kept)

| Change | Effect | Proof |
|---|---|---|
| **A rebuilt section with unchanged geometry keeps its acceleration structure** (`mc_gi_chunk_put_models`). An edit that changes only materials (an observer clock behind a wall, redstone power) rebuilt the section's BLAS from identical triangles every pulse; now the section's triangle counts and two 64-bit hashes of every vertex position and cutout record are compared with the old section's, and on a match the old structure (and its build job, if still running) is kept | Lantern room in game, four runs in ABBA order (old, new, new, old, ~56 s of PTGI each): scene builds 0.38/0.07/0.07/0.36 ms GPU per frame, GPU jobs 2.8x fewer; fps 45.8/45.9/45.8/45.7 and frame 21.83/21.77/21.85/21.87 ms, so no frame-rate change beyond noise (the builds ran in GPU time the frame did not need); render-thread CPU 7.76/7.31/7.30/7.33 ms, no change either. Outdoor banner view (old and new, one run each): scene builds 0.59 -> 0.10 ms per frame, GPU jobs 4.6x fewer, fps 35.5 -> 35.4. Replay of a lantern room capture (40 publications in 192 frames), ABBA x2: scene builds 0.29 -> 0.057 ms per frame, trace mean 10.5-10.7 -> 10.2-10.3 ms (builds no longer run beside it), GI mean 11.8-12.1 -> 11.55-11.66 ms | `GI_HIDDEN_EDITS`: the hidden clock's 12 republications keep their structure, and 48 raw and filtered frames are bit-identical to a run with the reuse switched off; synthetic captures (`held`, `models`, `actors`) hash-identical between builds; screenshots old vs new differ less than two screenshots of one build |

## Tried / measured, not kept

| Idea | Result |
|---|---|
| Clear only the live render region of the three guide targets (they are allocated for the whole 3456x2112 output) | The clear pass costs 0.05 ms at full size and 0.05 ms at the region (tile clears with lossless compression): nothing to gain |
| Filter and composition at the bandwidth they move | Temporal 0.2 ms, spatial 0.11-0.23 ms each, preparation 0.09 ms, composition 0.66-0.89 ms at 864x542 / 1728x1084. Each pass is within about 1.5x of the memory traffic it must do, so only format changes (which change output) or merging passes (two dispatches of ~0.1 ms) could pay; not attempted |

## Left as options (they change output or design)

| Idea | Estimate |
|---|---|
| The trace kernel is 13.7 of the 15.5 ms of GI in the lantern room and 19.6 of 21.2 in the outdoor banner view | The only lever that moves the frame rate much; see the next section |
| Separate edits in one publication are merged into one bounding box (`giSceneChanges`), so two clocks far apart restart the history of everything between them | A list of boxes would restart less history: a quality gain, not a cost one (fewer young texels take the 3x3 seed path, about 0.05 ms at most); it changes output, so not done here |
| Skip the publication's top-level structure build when every leaf is the one already published (now common: a material-only edit keeps its leaf) | One small build per publication (216 instances), well under 0.05 ms a frame at 10 publications a second |
| Queue scene build jobs after the frame's command buffer instead of whenever the render thread scans a section | Same GPU work; only keeps it out of the GI stage spans the HUD shows |
| Limit every world pass's render area to the live viewport (the attachments are allocated for the whole output) | Lives in `mcmetal.m`, which GI must not touch; the guide targets' load and store at full size cost ~0.02 ms a pass with lossless compression, so little to gain |

## PTGI trace kernel

Measured headless, not in game: an A/B replay timing harness built on `tools/shade/gipixelcheck/replay.m` replays a
real GI capture through two shader directories with the same switches and seeds, alternating which side traces first on
every frame (ABBA), and reads the trace stage's GPU time (`GI_STAGE_TIMES`) for each. `fasttrace ... time|versus|ablate`
does the same for the synthetic fixture scenes (whole raw resolve time). Every number below was measured with no
other GPU work running (no other fixture, replay or game process); medians over 32 frames (captures) or 24 seed pairs
(fixtures), spread is the interquartile range of the per-frame difference. The captures are of real scenes (not
included in the repository), 864x542 unless noted: a lantern-lit room, a lit flower wall, a froglight-lit room, two
rooms with fence-filled windows (A and B), and a porch at night and by day (both 480x300).

Identity: raw frames are hashed per frame on both sides. The lantern room, froglight room, fence windows B and porch
day captures repeat bit for bit run to run, so there an unchanged image means every frame's hash matches across builds;
the flower wall, fence windows A and porch night do not repeat even on one build, so there the check is seed-paired
image statistics.

| Change | Trace ms before → after (saved) | Proof that the image is unchanged |
|---|---|---|
| **Trial switches' trace state compiled only when on**: the light memory's and remembered bounces' per-texel state sits behind function constants 2 and 3 (`GI_RAY_LIGHT_MEMORY`, `GI_RAY_BOUNCE_REUSE`), set only on frames with the switch on | Lantern room 12.77 → 9.12 (3.6 ms, 28%), flower wall 10.21 → 7.36 (27%), froglight room 12.48 → 9.01 (27%), fence windows A 12.89 → 9.35 (24–27%) and B 12.45 → 9.24 (27–29%), porch night 2.64 → 1.99 and porch day 2.83 → 1.89 (24–25%, 480x300). Earlier figures for this change came from a timing pass with other GPU work running; these were re-taken with none | Raw frames bit-identical to the base build on every frame of the repeatable captures (`replay ... GI_HASH=1`); with `GI_TRY=9` identical frames in the lantern room; memory and bounce mean checks pass |
| **Shared absorption march, the only trace** (was the fast-trace switch, bit 30): every caller of `giTransmission` calls one out-of-line copy of the glass and water march instead of a dozen inlined copies | Captures, both side orders: lantern room 9.09 → 8.93 (1.8%), flower wall 7.35 → 7.01 (4.7%), froglight room 9.01 → 8.75 (2.7%), fence windows A 9.35 → 9.08 (2.9%) and B 9.24 → 8.97 (2.2%), porch night 1.99 → 1.93 (3.0%), porch day 1.89 → 1.87 (4.5%); every per-frame IQR above zero. Fixtures (`fasttrace time`, raw single path / in-game variant): water cave 7.21 → 6.26 and panes 7.98 → 6.81 ms at 864x542, 0.01–0.5 ms elsewhere; absorber-free scenes within ±0.03 ms (cave with torches −0.03 ms, open unlit −0.02 ms in the in-game variant at 864x542) | `fasttrace` equality: raw frames of the shipped kernel and of an inlined reference copy identical in every scene and ray variant; the closed-form glass/water check compares the two marches per segment |
| **Per-receiver window-sun donor compiled only for sun mode 3** (`GI_RAY_LIVE_SOLAR`, function constant 15): the primary path traced its own sunlit donor point (`giSolarDonor`: a ray, a textured material, a sun ray and the absorption march) only without the shared donor cache, yet the code sat in every daylit pipeline with a window | On top of the above: lantern room 8.96 → 8.56 (0.38 ms, 4.3%), flower wall −0.30 (3.5%), froglight room 8.76 → 8.43 (3.8%), fence windows A 9.10 → 8.72 (3.8%) and B 9.01 → 8.43 (5.1%) at 864x542; porch night and day −0.07 to −0.15 ms (2.6–3.7%). Two separate passes agree within 0.08 ms | Same frames: raw hashes identical on all 40 frames of the lantern room, froglight room, porch night and porch day; 34/40 in fence windows B, which repeats only 38/40 against itself; `GI_SOLAR_ONLY` (modes 2–6 against the projected-patch truth, mode 3 included) passes; `fasttrace` runs the mode-3 pipeline (`livesun` variant) |
| **Lean pipelines where nothing absorbs** (`GI_RAY_NO_ABSORBERS`, function constant 16): a scene whose published absorber set is empty traces a pipeline with the absorption march compiled out, and the full one again from the first frame that has glass or water. The default one-path pipelines are built both ways with the tracer, off the render thread; any other lean one compiles in the background while the full one traces, so no switch compiles on the render thread and the pipeline records at most double | Measured on the base before the window-sun row above (re-timing on the current base pending). Fixture scenes without glass or water (`fasttrace ... versus`, 864x542): torch cave 3.80 → 3.42 ms, unlit open field 3.51 → 3.18, lamp room 4.57 → 4.08, torch hall 4.77 → 4.28 (6–11%; 0.08–0.16 ms at 480x300); this also removes the 0.02–0.04 ms the shared march cost there (see "Tried" below). Scenes with absorbers unchanged (water cave, house within ±0.03 ms). The real captures all publish some glass or water and are unchanged; compiled out by hand, the march costs 13–27% of trace time even in captures whose rays never cross it, which is the next target | `fasttrace`: in every absorber-free scene and ray variant the lean pipelines are traced and return the frames of a reference with the march always compiled in (and are never traced where something absorbs); `fasttrace switch` publishes glass and water into a scene and removes them again, every frame identical to the reference and no pipeline added; the background preparation check requires the lean default pipelines to be built. Replays with this tree's shaders against the base shaders on one scene: 10/10 frames identical in both committed captures, 96/96 and 32/32 in two real captures, also with their absorber sets cleared so that the lean pipelines run. Capture notes name the variant without the lean bit, so replays stay comparable |

Where the remaining trace time sits (lantern room, 864x542, kernel with all of the above but the last row, one part removed
at a time). "Compiled out" removes the code; "off at run time" leaves it compiled and makes its condition false, so the
difference between the two is what the code costs by being present (registers and code size), not by running:

| Part | Compiled out | Off at run time |
|---|---|---|
| Every window (aperture) feature (`GI_HAS_APERTURES` false) | −1.27 ms (14%) | — |
| Window-sun estimators (`sunWindow` never set) | −0.80 ms | −0.03 ms |
| Per-receiver donor trace at the primary hit (fixed by the last row) | −0.49 ms | (dead at run time in mode 4–6) |
| Window-guided bounce sampling (`giContinuationPdf`/`giGuidedDirection` rectangle) | −0.35 ms | +0.09 ms |
| Solar MIS flag at bounce hits | −0.17 ms | +0.13 ms |
| Window guide at bounce vertices / at the primary hit | −0.08 / −0.05 ms | +0.10 / 0.00 ms |
| All runtime parts together | — | +0.02 ms |

Fence windows B and porch day give the same picture. Direct lights are about half of the trace; their
cost barely grows with the number of emitters (fixture cavern at 864x542: 5.74 ms with 4 glowing blocks, 6.32 ms with
1,024; 4.64 → 5.19 ms with point lights), because light choice is a binned CDF lookup per sample.

| Tried | Result |
|---|---|
| Out-of-line copy of the guide rectangle's density (`giPortalDensity`) | **Rejected**: 0.20 ms slower in both window rooms, and frames differ |
| Portal guide carried as its 32-bit key and decoded where used (two words instead of eight through every bounce) | **Rejected**: 0.06–0.20 ms faster, but frames are not bit-identical (26/40 in the lantern room with the mixture weight folded to a constant; with it kept as a float, 40/40 there but 24/40 in fence windows B) for about 1% |
| Out-of-line `giDirectLights`, `giStaticProposal`, `giHitEmission`, `giConnectSolar`, `giTexturedMaterial`, `giLightVisibility` (probes from an earlier pass with other GPU work running) | **Rejected**: each 3–10% slower |
| Shared march in scenes with no glass or water | Costs 0.02–0.04 ms (0.5–0.9%) at 864x542 in the in-game variant (torch cave, unlit open field; four repeats), within noise at 480x300. Kept: every real capture is 2–5% faster |

## Many lights

Measured headless with `fasttrace noise` (tools/shade/gipixelcheck/README.md) in the fixture's cavern: the receiver is the lit back wall at the game's 480x300 trace grid (960x600, divisor 2), one path, two bounces, raw frames. A reference of 128 frames of 8 paths with every switch clear gives each texel's expected light; each setting then traces 192 one-path frames on the same sequences. Noise is the per-texel temporal standard deviation of the raw luminance over its mean, over the texels the reference lights. "Direct" is the receiver's direct light alone (the `direct-only` ablation drops the path's indirect part), the part a light sampler can change; "image" is all of it. Trace time is the trace stage (`GI_STAGE_TIMES`) in alternating blocks of eight frames (`fasttrace masktime`, ABBA, one process): with the switch it took 1.32 to 1.36 times as long in the 256-block room and the lava lake, 1.26 with 64 torches and 1.11 in the torch hall (48 frames a side, quartiles within 5%, while other agents' fixture runs shared the GPU; a run on an idle GPU is queued, `timing-queue/manylights.sh`). The light memory took 1.2 to 1.5 times as long in the same runs. Equal-time noise below is noise times the square root of 1.40, the most found, against 1 for the switch off.

| Scene | Lights | Image noise off / memory / many | Direct noise off / many | Equal-time noise with many: direct / image |
|---|---:|---|---|---|
| room-point-4 | 4 | 5.674 / 5.686 / 5.668 | 0.873 / 0.277 | 0.38 / 1.18 |
| room-point-16 | 16 | 1.948 / 1.948 / 1.947 | 0.150 / 0.074 | 0.59 / 1.18 |
| room-point-64 | 64 | 1.060 / 1.062 / 1.054 | 0.296 / 0.158 | 0.63 / 1.18 |
| room-point-256 | 256 | 0.748 / 0.748 / 0.741 | 0.252 / 0.135 | 0.63 / 1.17 |
| room-area-4 | 4 | 2.088 / 2.087 / 2.046 | 1.106 / 0.442 | 0.47 / 1.16 |
| room-area-16 | 16 | 0.680 / 0.677 / 0.620 | 0.617 / 0.259 | 0.50 / 1.08 |
| room-area-64 | 64 | 0.499 / 0.503 / 0.389 | 0.594 / 0.280 | 0.56 / 0.92 |
| room-area-256 | 256 | 0.422 / 0.427 / 0.311 | 0.524 / 0.241 | 0.55 / 0.87 |
| lava-small | 64 | 1.466 / 1.465 / 1.405 | 1.042 / 0.452 | 0.51 / 1.13 |
| lava | 576 | 1.153 / 1.151 / 1.096 | 1.214 / 0.591 | 0.58 / 1.12 |
| lava-shore | 256 | 0.754 / 0.752 / 0.745 | 0.474 / 0.275 | 0.69 / 1.17 |
| torches | 288 | 0.610 / 0.609 / 0.593 | 0.542 / 0.496 | 1.08 / 1.15 |

What it shows:
- The light memory lowers no noise in any of these scenes (nothing is hidden in them) and costs a fifth to a half more trace time. It steers only where most light is hidden, which these scenes never are.
- Resampling eight proposals at the receiver lowers the noise of direct light two to three times (variance four to six times) from 4 to 576 lights, at 1.1 to 1.4 times the trace time; at equal time direct light is 0.4 to 0.7 as noisy, except in the torch hall, whose lamps the local-point nomination already owns (1.08).
- The whole image gains at equal time only where direct light is most of its noise: rooms lit by glowing blocks (0.87 to 0.92 from 64 lights up). In torch-lit rooms and across a lava lake the noise is mostly bounced light (a bounce ray that lands next to a torch, or on the lit ceiling above the lake), which no light sampler reaches; there the switch costs more time than it saves (1.1 to 1.2 at equal time, the lava shore included).

Tried on the way, all checked with the same tools:

| Tried | Result |
|---|---|
| The same eight proposals at the first bounce as well | Image noise of the 256-block room 0.31 → 0.28, but 1.78x the trace time instead of 1.35x: worse at equal time, dropped |
| Weight by unshadowed luminance alone, no floor | Direct noise lowest (0.19 in the 256-block room), but a dim lamp in view of a bright one behind a wall gains specks (flash scene five-lamps-blocked: +3.5 specks on screen at +50%); a floor of a quarter of the mean passes, an eighth does not; a square-root weight passes but keeps almost none of the gain |
| A streamed choice in proposal order instead of emitter order | Cheaper, but the stratified choice then moves each lamp's interval from path to path: the railed porch gains speck starts (+4.6 a second, strict rule) |
| MIS weights that count the resampled density eight times | Image noise across the lava lake 1.07 → 1.01, but the filtered wall at the lava shore 0.0094 → 0.0132 eight frames after a reset (near the emitter the boosted light sample is worse than the bounce): dropped |
| Four proposals instead of eight | Direct noise of the 256-block room 0.36 instead of 0.24 for about the same cost |
