# TAA / TAAU + dynamic resolution (shader bible E18) — branch `m2-taau`

Native shading (`-Dmcopt.shade=true`) renders the world at a **render scale** (0.60–1.00 of the output) into a fixed-size
**world target**, with a sub-pixel **Halton(2,3) jitter inside the projection matrix**, and resolves it with a single
fragment **TAAU** pass into a native-resolution **history**, which (sharpened) becomes the main target **before the hand
and GUI**: the HUD, hand and screen effects stay native and crisp. A GPU-time-driven controller moves the scale to hold
the preset's frame rate. At scale 1.0 the same pass is plain TAA (fixes M1's leaf-shadow shimmer and glint aliasing).

Everything is gated: `mcopt.shade=false` loads none of it (mixins in the shade config, every backend hook behind the
static finals `ShadeBindings.ON` / `ShadeTaa.ON`); `mcopt.shade.taa=false` gives back M1's native, unjittered frame.

**Status (2026-10-06):** working in game on `mcopt DEV` (Metal + Sodium, 3024x1964 fullscreen) at every preset; headless
correctness/perf test (`tools/shade/taatest`), `tools/shade/validate.sh` green (both `TAA_HDR` variants, debug variant).
Stills are as crisp as native and anti-aliased (leaf edges, glints, thin lines); rotation is clean; strafing softens
distant pixel-art texture somewhat (classic TAA, mitigated, see "Motion"). **2026-10-07: merged into `m2`** (HDR, bloom,
VL, water, Distant Horizons): see "Integration into M2" here and M2_STATUS.md for the numbers.

## Flags (system properties or `config/mcopt.properties`)

| Flag | Default | Meaning |
|---|---|---|
| `mcopt.shade.taa` | `true` | TAA/TAAU on (with `mcopt.shade=true`). `false` = M1's native render. |
| `mcopt.shade.preset` | `balanced` (m2) | `performance` / `balanced` / `quality` / `ultra` (the same flag M2's `ShadeConfig.TIER` reads). |
| `mcopt.shade.scale` | preset's | Start scale. |
| `mcopt.shade.scaleMin`, `scaleMax` | preset's | Dynamic-resolution range. Targets are allocated at `scaleMax`. Floor 0.60. |
| `mcopt.shade.drs` | `true` | Dynamic resolution. `false` = fixed at `scale`. |
| `mcopt.shade.drsFps` | preset's | Frame rate the controller holds. |
| `mcopt.shade.taaMode` | preset's | `responsive` (α_min 0.12, clip γ 1.0) / `stable` (0.08, 1.25); γ +0.5 while the camera is still. |
| `mcopt.shade.sharpen` | by scale | 0..1. Default 0.25 at native rising to 0.40 at 0.67x. |
| `mcopt.shade.mipBias` | `true` | Texture LOD bias log2(scale): textures stay as sharp as at native. |
| `mcopt.shade.taaLossy` | `false` | Lossy framebuffer compression for the colour history (Apple8+). Measured no faster (the pass is ALU/latency bound); kept for M2's heavier frames. |
| `mcopt.shade.taaDebug` | `0` | 1 history age (red→green), 2 rejection (red clip, green disocclusion, blue off-screen/no history), 3 no history (raw jittered input). |
| `mcopt.shade.taa.stillCycle` | `1` | Live. On a still camera below ~0.8x the history spans the jitter cycle and a still pixel takes a clip over a few frames ("The still picture rippled"). `0` = as up to 2.0.1. |
| `mcopt.shade.taa.groundHold` | `1` | Live, 0–1. Hold unclipped history on wildflowers, pink petals and leaf litter in the RGBA16F scene. Zero disables the local hold. |
| `mcopt.shade.taa.groundFullPx` / `groundZeroPx` | `1` / `2` | Live. The ground-cover hold is whole below this motion (output px a frame) and gone from the second. |
| `mcopt.shade.taa.particleMask` | `true` | Live. In the HDR world, drop the clip holds where particles are or were last frame. |
| `mcopt.shade.drsLog` | `false` | Log every scale change with the controller's GPU ms. |
| `mcopt.shade.dh.taaDepth` | `true` | Live. Use DH distance for motion in the direct RGBA16F composite. Set to `false` to compare against the earlier sky fallback. |
| `mcopt.shade.dh.taaStability` | `1` | Live, 0–1. Protect missed highlights on DH terrain in motion and at rest. Zero keeps the depth reprojection alone. |
| `mcopt.shade.dh.taaFix` | `true` | Startup switch for both DH reprojection and the fallback from #82. `mcopt.shade.dh.taaRef` sets the fallback distance (250 blocks). |

Presets (bible §5; "never default below 0.67x", critique C2):

| Preset | Start | Range | Holds | Mode |
|---|---|---|---|---|
| performance | 0.67 | 0.60–0.75 | 120 fps | responsive |
| balanced | 0.80 | 0.67–0.90 | 120 fps | stable |
| quality | 1.00 | 0.85–1.00 | 80 fps | stable |
| ultra | 1.00 | 0.90–1.00 | 60 fps | stable (MetalFX option: see "Not done") |

`mcopt.fx.scale` (upstream MetalFX) is ignored while `ShadeTaa.ON` (one owner of the render scale; a log line says so).

## Per-frame flow (M1 path, this branch)

| When (hook) | What | Code |
|---|---|---|
| `Camera.extractRenderState` TAIL | DRS picks this frame's scale; the camera projection is pre-multiplied by a translation of (2jx/w, 2jy/h) NDC, Halton(2,3) with N = clamp(round(8/s²), 8, 32) phases. Every world draw copies this projection (vanilla, Sodium, Distant Horizons via `MixinProjectionMatrixBuffer`), so all of them jitter alike. | `ShadeTaaCameraMixin`, `ShadeTaa.jitter` |
| `GameRenderer.render`, first `RenderSystem.getDevice()` | The **world target** (a `MainTarget` allocated once at `scaleMax`) replaces `GameRenderer.mainRenderTarget`; `MetalBridge.setSubRect` makes the backend draw every pass on its colour/depth into (0,0,w,h). `levelRenderer.resize(alloc)` so entity outlines / post chains match. | `ShadeTaaGameRendererMixin.mcopt$taaBeginWorld`, `ShadeTaa.beginWorld`, `MetalEncoder.setSubRect/inSubRect` |
| `GlobalSettingsUniform.update` args | `ScreenSize` = the live sub-rect (line widths, texel maths in world shaders). | `mcopt$taaWidth/Height` |
| `ShadeFrameUpdater` | `ShadeFrame.screen` = sub-rect size, `jitter.xy` = NDC jitter (zw last frame's), `cameraBlock.w` = mip scale. | `ShadeFrameUpdater` |
| Sodium terrain fragment | `dfdx/dfdy(uv) *= cameraBlock.w` → LOD bias log2(s). | `sodium_terrain.fs.metal` (MCOPT_SHADE) |
| `GameRenderer.renderLevel` at `setProjectionMatrix` | Unjittered view-projection (jitter removed from the final projection, view bobbing included) + camera position, for reprojection. | `mcopt$taaCamera`, `ShadeTaa.camera` |
| `GameRenderer.render3dHud` HEAD (before the hand clears depth) | Main target back; **TAAU resolve** world sub-rect + history → new history, then the **sharpen/output** pass into the real main target. Sub-rect off. | `mcopt$taaResolve`, `ShadeTaa.resolve` → `resolveTextures` → `mc_taa_resolve` |
| `FogRenderer.endFrame` | Safety net: a frame that never reached `render3dHud` puts the main target back and resets the history. | `mcopt$taaEndFrame`, `ShadeTaa.endFrame` |
| command buffer retire | GPU start/end → DRS. | `MetalEncoder` retire → `ShadeTaa.gpuFrame` |

History cut (fresh accumulation): first frame, resize, level change, > 0.5 s since the last resolve (menus/loading), camera
moved > 8 blocks (teleport).

## The resolve (`metal/src/main/resources/mcopt/shade/taa.metal`, `metal/src/main/native/mctaa.m`)

Pass 1 `taau_fs`, once per **output** pixel q, MRT into two compressible targets (private, `RenderTarget|ShaderRead`):
`color(0)` RGBA16F history (rgb in the input's encoding, a = age in frames) and `color(1)` R16F linear view depth.

1. Input position: `pin = q·(in/out) + jitter` (pixels of the jittered input sub-rect).
2. 3×3 input neighbourhood: Gaussian (Blackman–Harris fit, r ≈ 1 input px, separable: 6 exps) reconstruction `current`;
   mean/σ for the clip box. HDR input (`TAA_HDR`, function constant 0): every sample range-compressed c/(1+luma) (Karis).
   RGB box, not YCoCg (no better on taatest, costs ALU); a 5-tap cross was 0.06 ms cheaper but flickered 20–25% more.
3. Motion from depth: nearest of the 2×2 depths (one gather, reversed Z max) → camera-relative world → last frame's
   unjittered clip (`prevVP` re-based on this frame's camera, so no large-coordinate precision loss).
4. History: 5-tap Catmull-Rom (MJP, MIT; Jimenez' corner drop) in half; age = the centre tap's alpha.
5. Disocclusion: |stored linear depth − expected| > 3%·d + 0.1 blocks fades the age to 0. Off-screen → no history.
6. Variance clip toward the mean (γσ, AABB-line clip that keeps hue). `outside` = how far out, in box units.
7. α = max(1/(age+1), α_min) · mix(0.35, 1, w_nearest) (confidence: output pixels between input samples trust history);
   α ≥ 0.5·saturate((outside−1)/4) (anti-ghosting: something changed); α ≥ 0.85·reactive (when a mask is bound).
8. NaN/Inf guard → current.

Pass 2 `taa_output_fs`: history → destination (any format; PSO per format), contrast-limited 4-neighbour unsharp mask
clamped to the local min/max (no halos). Skipped when `dst == 0` (M2: the final pass sharpens).

Cost (headless `tools/shade/taatest/run.sh perf`, 2026x1316 → 3024x1964, M4 10-core, timed while holding the bench's GPU
lock so no game runs alongside, min of 3–4 interleaved runs):

| shader | resolve (0.67x) | resolve + output (0.67x) | resolve + output (native TAA) |
|---|---|---|---|
| before this session (`a33be44`) | 1.26–1.32 ms (session A) / 1.62 (session B) | 1.63–1.70 / 2.06 | 2.08 (B) |
| now (half precision, age from the centre tap, offset-sampled 3x3, reactive read only with a mask) | 1.09 (A) / 1.30 (B) | 1.42 (A) / 1.77 (B) | 1.80 (B) |

(Sessions A and B ran ~2 h apart at different GPU clocks; within a session the variants are interleaved, so the ~20%
saving is the reliable number.)

The pass is ALU/latency bound, not bandwidth bound: a pass that only reads and writes the same bytes costs 0.20–0.27 ms;
lossy history compression changed nothing; the 3x3 neighbourhood costs ~0.3 ms, the history fetch chain ~0.5 ms, the clip
~0.1 ms. Bible budget 0.72 ms (0.67x): still ~0.3 ms over (see "Next"). In game, native + TAA costs +1.3–1.5 ms GPU over
M1 native (`taau6-qual` vs `-off`).

Quality (headless, synthetic checkered ground with 1/16-block texels and thin lines vs a 4×4 supersampled truth; err =
mean abs error /255, flicker = mean frame-to-frame change of a still scene):

| case (960x600 output) | plain (bilinear upscale) err | TAAU err | TAAU flicker |
|---|---|---|---|
| still 1.00 / 0.80 / 0.67 | 5.09 / 4.25 / 4.92 | **2.26 / 2.90 / 3.44** | 0.58 / 0.65 / 0.74 |
| turning (~2 px/frame) | 5.07 / 4.23 / 4.92 | 3.01 / 3.45 / 3.85 | 3.65 / 3.50 / 3.39 |
| moving (translation) | 5.14 / 4.30 / 4.99 | 3.22 / 3.67 / 4.11 | 6.46 / 6.05 / 5.75 |
| creep (~0.3 px/frame) | 5.10 / 4.23 / 4.91 | 2.92 / 3.39 / 3.84 | 1.04 / 1.05 / 1.11 |
| still 0.67 + sharpen 0.4 | 4.92 | 3.04 | 0.83 |

(The flicker of a moving camera includes real image change; compare it between variants, not with still.)

## The still picture rippled (2026-12-06, M1 Max)

A player's report: with the camera still, a far terraced hillside flickers about 5 times a second (a screen recording: pixel
sized dark dips on the lit tops of the steps, coming back slowly; peaks at 4.9 / 9.9 / 14.8 Hz). Dynamic resolution was holding
0.55–0.65.

- Cause: one frame holds scale² of the output's pixels and the jitter needs 8 / scale² frames to visit them all (`phases`: 12
  at 0.8, 19 at 0.65, 26 at 0.55). Below ~0.8 two things then go wrong on a still camera, on detail finer than an input pixel:
  - Stable's α_min 0.08 keeps about 12 frames, less than a cycle: the average never spans one and the picture ripples at
    fps / phases (5.0 Hz at 130 fps and 0.55, 6.8 Hz at 0.65, 9.8 Hz at 118 fps and 0.8).
  - On the phases whose nine samples all miss the detail (the lit top of a far step), the clip box closes on what they did
    hit, and the history, which was right, is clipped at once and built up again: the dips. In the game this is the larger part.
- Why it showed here: with the frame cap off (130 fps, target 120) the controller sits at its floor, 0.55, reading 13–14 ms
  of GPU time against its 7.5 ms target, for frames a 60 Hz display never shows. With `mcopt.shade.drsFps=60` it left the
  floor: up to 0.90 and held in one run, wandering between 0.64 and 0.81 in another.
- Fix: `mcopt.shade.taa.stillCycle` (live, **1**; 0 = before), three parts, all three for still pixels only (what moves on
  a still camera, an entity or a leaf with its sway mask, is resolved as before) and none of them at native scale:
  - `TaaParams.still.z` (`TaaConfig.alphaMin(stillFrames, phases)`): their floor follows a running average since the camera
    stopped, 1 / (stillFrames + 1), never above α_min and never below one cycle, 1 / phases.
  - `TaaParams.still.x` (`TaaConfig.stillSoft`): a still pixel holds back 1 − √(8 / phases) of each clip and of its boost
    (0 at native, 0.18 at 0.8, 0.35 at 0.65, 0.45 at 0.55), over the first cycle after a stop. A rejection has to last a few
    frames, which a real change does and one phase's miss does not.
  - `TaaParams.still.y` (`TaaConfig.stillAge`): where the depth the resolve stores has two layers (an edge, or a surface that
    came or went in the last ~10 frames: a mob that walked on, a block broken) the pixel is kept at the age of a moving one,
    1 / α_min − 1, and the share above grows with the age from there: such a pixel has the weights and the whole clip of
    before.

Headless (`TAAHDR=1 tools/shade/taatest/run.sh ripple`, new: 960x600 output, still camera, Stable; levels of 255). Ripple:
each pixel's peak-to-peak luma over two cycles once settled. Change: a shadow and a dark patch appear at once (59.7 levels
on the pixels they touch), mean error on those N frames later. Trail: a ball crosses in front of the ground at ~7 px a
frame, mean error on the ground it uncovered N frames ago.

| scale (phases) | still cycle | ripple, mean | pixels over 8 / 16 levels | flicker | change, +1 / +4 / +16 | trail, +1 / +2 / +8 |
|---|---|---|---|---|---|---|
| 1.00 (8) | off = on | 0.68 | 0.56 % / 0.06 % | 0.260 | 9.5 / 5.2 / 3.3 | 16.2 / 7.9 / 5.4 |
| 0.80 (12) | off | 0.97 | 1.05 % / 0.12 % | 0.281 | 10.3 / 5.7 / 3.7 | 19.2 / 8.9 / 6.2 |
| | on | 0.94 | 0.85 % / 0.08 % | 0.272 | 14.8 / 7.0 / 3.9 | 19.3 / 9.1 / 6.3 |
| 0.67 (18) | off | 1.31 | 1.79 % / 0.22 % | 0.300 | 11.0 / 6.1 / 4.1 | 22.3 / 9.9 / 6.9 |
| | on | 0.92 | 0.63 % / 0.08 % | 0.206 | 20.3 / 8.5 / 5.0 | 22.4 / 10.1 / 7.0 |
| 0.55 (26) | off | 1.70 | 2.98 % / 0.31 % | 0.319 | 11.6 / 6.6 / 4.5 | 26.2 / 11.1 / 7.7 |
| | on | **0.89** | **0.56 % / 0.03 %** | 0.157 | 24.9 / 10.3 / 6.1 | 26.3 / 11.3 / 7.7 |

In game (main 7135513 + this; 2560x1440 output, frame cap off, ~130 fps at 0.55, render distance 32, vanilla textures, the
report's view, camera still; `mcbench.ab` switching the key live in one run, 9 s phases; a 60 Hz recording of the display's
own pixels, a 1400x300 crop of the far hillside, 6 s of each phase). Cloud shadows were off for the run
(`mcopt.shade.clouds.shadows=false`): with them the lit share of that hillside went from 5 % to 14 % within one run, and
its flicker with it. Jumps: pixel changes of more than 12 levels between two recorded frames, per 10 000 pixels a frame.
Band: rms of each pixel's 3–25 Hz part.

| scale | still cycle | rms frame difference | band | jumps | pixels whose band is over 2 / 4 levels |
|---|---|---|---|---|---|
| 0.55 (DRS at its floor) | 0 | 1.93 / 1.93 / 1.96 | 1.43 / 1.43 / 1.44 | 20.4 / 20.6 / 22.0 | 13.2 % / 2.3 % |
| | 1 | 1.06 / 1.08 / 1.07 | 0.83 / 0.83 / 0.82 | **0.92 / 0.99 / 0.97** | 2.3 % / 0.09 % |
| 0.65 (`drs.pause`) | 0 | 1.79 / 1.79 | 1.25 / 1.25 | 26.6 / 26.9 | 9.0 % / 2.0 % |
| | 1 | 1.17 / 1.17 | 0.84 / 0.84 | 2.4 / 2.4 | 3.8 % / 0.11 % |
| 0.80 (`drs.pause`) | 0 | 1.12 / 1.12 | 0.85 / 0.84 | 12.2 / 12.0 | 3.2 % / 0.9 % |
| | 1 | 1.04 / 1.05 | 0.78 / 0.78 | 7.8 / 8.0 | 2.7 % / 0.6 % |

Responsive (`mcopt.shade.taaMode=responsive`, α_min 0.12; the table is Stable's, the preset's), same view and run setup,
0.55, two pairs: frame difference 2.60 / 2.68 → 1.10 / 1.13, band 1.79 / 1.86 → 0.86 / 0.87, jumps 57.1 / 65.5 → 1.16 / 1.31
(Stable in that run: 22.1 → 0.98). Its ghost after a change of light was not measured: `taatest ripple` packs Stable's weights.

With the cloud shadows on, as by default (pairs in the order run): jumps 1.3 → 0.6 with 5–6 % of the hillside lit,
9.8 → 1.0 and 12.8 → 1.1 with 10–13 %; at 0.65, 15.5 → 1.3. With a 64x resource pack and the open pull requests merged
(~142 fps at 0.55): 13.1 / 13.1 → 0.49 / 0.53. In the reporter's own game: the ripple is gone, and nothing is left behind a
mob that walks past or a block placed and removed.

GPU, the two TAAU passes (`taatest perf`, `TAAHDR=1`, medians of 5, variants alternated, the first figure being main's
`taa.metal` under the same binary): 2560x1440 from 0.55, moving 0.970 → 0.973 ms, still (`TAASTILL=1` / `2`) 0.781 →
0.789 / 0.788; 3024x1964 from 0.67, moving 1.568 → 1.576, still 1.265 → 1.278 / 1.281. The clip multiplies by a reciprocal
where it divided: of the figures `taatest` prints by default, one moves in its last digit (4.23 → 4.22 % bad pixels) and one
with `TAAHDR=1` (3.39 → 3.40 %); the rest are main's.

- What is left: the cycle's rate is still the band's largest peak, at about half its amplitude (band × √share: 1.20 →
  0.58 at 0.55). At 0.8 less changes (12 phases: the floor is α_min, the share 0.18). A reduced scale still shows scale² of
  the samples a frame; pixels at an edge (two layers: leaves against the sky, a skyline) are as before.
- The price: a change of light on a still pixel's own surface (a lamp lit, a shadow's edge) takes about 4 frames more to
  settle at 0.55 (the change column). What comes or goes in front is as before (the trail column).
- What animates on a still camera without being a mover (the resolve gets no reactive mask: water is a still pixel, and so
  is a swaying plant where the leaf mask does not cover it): another view at 0.55 and 95 fps, three pairs. A river: mean
  gradient (sharpness) 1.81 / 1.80 / 1.79 → 1.80 / 1.79 / 1.79, 3–25 Hz band 0.49 / 0.49 / 0.52 → 0.41 / 0.42 / 0.43,
  jumps 0.11 → 0. Grass swaying up close: gradient 2.01 / 2.02 / 2.02 → 2.00 / 2.00 / 1.99 (1 % softer; 3 % on its most
  moving pixels), jumps 15.0 / 13.9 / 14.4 → 13.0 / 11.1 / 15.1.
- Dropped on the way:
  - no clip on a still camera (γ 100): the calmest and it ghosts, 44.6 / 34.9 / 14.5 levels 1 / 4 / 16 frames after the change;
  - the share on every still pixel: the trail grew, 40.0 / 23.5 / 11.4 against 26.2 / 11.1 / 7.7 at 0.55;
  - a depth test of its own (the stored depth against the range of the frame's four samples, 3 % + 0.1): the trail of the
    two-layer test, and +0.04 ms on a still camera at 2560x1440 from 0.55 (0.779 → 0.819, on or off);
  - the clip as it was, `mean + v / outside`, then a `mix` toward the history: +0.009 ms on the moving path too;
  - a larger share (0.7 at 0.55, headless only): 0.19 % of pixels over 8 levels, and 17.2 levels of error 4 frames after a
    change instead of 10.3.
- Ruled out while diagnosing (with the open pull requests merged, a 64x pack): the cloud dome and PCSS off change nothing.
- Measuring it again: the harness' phase starts are known to the second, so keep the analysed window 2 s inside each phase
  (a first table had 1–2 s of the next phase in every row, and a variant looked worse only because "0" came after it).
  Cloud shadows drifting over the view change how much of it flickers from one phase to the next: switch them off for the
  run, and judge a variant against its neighbour in time.
  `taatest`'s `run.sh` builds to the same `$TMPDIR/mcopt-taatest/taatest` from every checkout: the last one run wins.

## Horizon and canopy flicker at 80–90% (2026-12-12)

A still recording reported with DH 3.3.4 shows 5 Hz on the terraces and distant
trees at 60 fps, 2048×1152 → 2560×1440. The spyglass recording without DH shows
6 Hz at 2304×1296 → 2560×1440. These are the 12- and 10-frame jitter cycles.
Reproduced on an M1 Max in a fresh mcbench test world (the poses below are in it),
Minecraft 26.3, a 64x resource pack, Balanced, 32 chunks, 60 fps cap.

* Compute the variance around the first tap as the GI crease resolve already did.
  FP16 cancellation in one nearly flat channel sometimes clipped all three. In
  `tools/shade/taatest/run.sh moments`, one red half-step moved resolved green from
  0.331543 to 0.256104 in the standard resolve. Both now give 0.331543. This alone
  made little difference to the periodic signal in the game.
* On a still camera, far steps can alternate between lit grass and a dark side
  inside the clip box. With the still cycle active, reduce the current sample's
  weight over 64–128 blocks and ages 4–8, down to half without pushing an already
  small weight below 0.04. Leave the clip boost and reactive mask in charge of
  larger changes. A subtle change of lighting at distance can take longer to settle.
* Even with the camera still, leaves use motion reprojection. A different leaf
  visible through a hole made the nearest depth jump and throw away the whole
  colour history. Adjusting the depth coverage alone barely helped. Keep the
  reprojected history for subpixel sway outside moving objects, still clipping
  colour. The fixture checks history age 17 there and 1 when the camera moves.

For a repeat, use `mcbench.ab` at `still=1467.149,107,-1351.546,47.9,3.1,8300`
and `still=1433.564,77,-1183.948,45.2,9.2,8300`, `mcopt.shade.drs=false`,
`mcopt.shade.scale=0.8`, `mcopt.shade.clouds.shadows=false`,
`mcopt.shade.clouds.freeze=true`, `mcopt.rec.everyFrame=true`. The measurement
used a temporary shader switch between the old and new maths inside one run
with DH. From each hold, skip 76 frames and use the next 168. Average 8-bit
luma at each pixel by frame number modulo 12, then take the RMS deviation from
that pixel's mean. For the swaying leaves count one-frame peaks more than 12
levels above **both** neighbours per 10,000 pixel-frames instead.

| Region (x, y, width, height in output pixels) | Measure | Before | After |
|---|---|---:|---:|
| Terraces (1680, 720, 516, 160) | cycle RMS | 0.424 | 0.262 |
| Distant trees (832, 620, 365, 130) | cycle RMS | 0.571 | 0.350 |
| Leaves (895, 570, 550, 166) | peaks per 10,000 | 15.78 | 1.68 |

The mean absolute vertical luma gradient was 12.20 → 12.17 on the terraces,
3.73 → 3.70 in the forest and 5.64 → 5.27 on the moving leaves. The latter
includes the lost flashes as well as any loss of detail. Wind differs between holds.

### Lateral motion

The still-camera changes left the moving view almost unchanged. The depth test
only looked for a second layer among this frame's four taps. Sometimes **all**
the taps jump to the next terrace. For two non-sky depths beyond 96 blocks,
outside moving objects, estimate the screen separation along the current ray
from the translation in the previous view-projection matrix. Keep history below
0.12 pixels of parallax, fading back to the usual rejection at 0.4 pixels. The
colour clip and motion floor still apply. The `moments` fixture tests both sides
of the transition with depths of 100 and 160 blocks.

In mcbench cine, near (1475, 108, −1353), yaw 39.9°, pitch 6.8°, strafe about
2.5 blocks back and forth in six seconds (positions sampled every half second
from the reported recording). With DH, changing only this depth test reduced
consecutive luma jumps over 8 levels per 10,000 pixel-frames from 38.64 to
20.26 on the hill and 42.35 to 14.87 in the forest. Repeating the control gave
39.66 and 42.45. Vertical gradients were 10.06 → 10.06 and 3.53 → 3.48.
These jumps include real movement. Reducing the new sample's weight during
motion too softened the trees (3.30), so the weight change stayed on still pixels.

Repeating the comparison without DH, with all fixes together, gave 38.67 →
21.13 jumps on the hill and 41.00 → 11.36 in the forest. The stationary views
gave cycle RMS 0.426 → 0.262 and 0.516 → 0.315, and 22.37 → 3.63 leaf peaks.
The spyglass itself was measured only in the submitted recording.

GPU cost on M1 Max, headless `taatest perf 2560 1440 0.8`, HDR and linear
history, median of three interleaved runs of 320 frames per variant. Resolve
plus output took 0.791 → 0.849 ms still (`TAASTILL=2`) and 0.939 → 1.024 ms
moving. These are timings for the two passes alone.

### Moving Distant Horizons terrain

At 8 chunks the hillside fills much of the frame with DH geometry. Its pixels
have clear vanilla depth. The resolve used the sky ray for motion and #82
raised the current frame's weight by the estimated parallax at 250 blocks.
Walking bob made this particularly visible on the alternating lit and dark
faces. Removing that floor alone left the history in the wrong place.

* In direct RGBA16F mode, `ShadeDh.directFlag` selects the same packing for
  both passes. In DH's intermediate RGBA8 alpha, codes 0–127 represent the
  far fade and 128–255 represent full coverage with a quantized
  `sqrt(16 / radial distance)`. The fade gets 7 bits of precision. The copy
  writes negative reciprocal distance to HDR alpha only at full coverage.
  Leaf sway still uses values above 1.5. The bridge, RG11B10F and unmarked
  sky rays retain #82. No new textures or passes.
* Take the marker from the centre tap of the existing colour neighbourhood
  only when all four native depth taps are clear. Convert to reciprocal view
  depth using the ray length and solve the inverse projection's W row for Z.
  This includes the current and previous eye offsets in the reprojection.
  Using just the previous offset visibly softened the hillside during steps.
  Keep the two-layer depth output unchanged for post effects.
* Give tagged history a two-sigma clip box. Ease small clips over ages 3–8,
  reducing that allowance back to zero at three box radii. Keep averaging
  distant steps through translation while retaining the motion floor, large
  clip response and reactive mask. Small lighting changes can settle more
  slowly. The `moments` GPU fixture checks the actual sample location on an
  off-axis ray at 240 and 480 blocks and on unmarked sky.

For the in-game comparison use the same world and Balanced settings above, DH
3.3.4 and `mcbench.cine` with `mcopt.shade.dh.taaDepth=false`, then `true`.
For the 32-chunk holds, measure the 12-phase cycle RMS on 192 frames after
skipping 70. The test harness used a 7° field of view for the spyglass views.
The coast camera was raised seven blocks to clear a tree in the test world.

| View (feet x, y, z, yaw, pitch) | Output region (x, y, w, h) | Before | After |
|---|---|---:|---:|
| Snow at 7° (1474.721, 108, −1352.863, 120.6, 1.2) | 980, 530, 860, 356 | 0.85 | 0.58 |
| Same position at 70° (yaw 115.8, pitch 2.3) | 1030, 632, 470, 105 | 0.66 | 0.44 |
| Coast at 7° (1489.637, 117, −1355.291, −97.8, 4.1) | 1370, 811, 535, 82 | 0.27 | 0.18 |

At 8 chunks, replay the recording's lateral path around (1493, 110, −1327),
yaw −14.3°, pitch 0°, time 3600. For the walking pair, use `mcbench.bob=0.1`
with the test harness's step clock reset for each clip at 60 fps. On the
hillside (500, 805, 256, 128), take 300 frames after skipping 70. Estimate
translation between neighbours by windowed cross-correlation with a quadratic
subpixel fit. Shift both halfway using bilinear sampling and drop ten pixels
at each edge. Count absolute 8-bit luma changes over 8 per 10,000 comparisons.
This still includes some real motion, especially in flight.

| Motion | Before | After | Mean absolute vertical gradient before → after |
|---|---:|---:|---:|
| Walking | 503.1 | 60.8 | 6.81 → 5.73 |
| Walking repeat | 503.5 | 61.0 | 6.79 → 5.73 |
| Strafe without bob | 203.6 | 21.0 | 5.57 → 5.30 |
| Fast lateral flight | 1869.8 | 91.1 | 7.37 → 5.29 |

The gradient includes both detail and aliasing. Fine steps look softer in
fast flight. Halving the motion floor across the whole hillside reduced
flicker further but softened it during walking. The depth-only comparison
above keeps the normal floor. On a fixed camera the 12-phase cycle RMS on
this patch fell from 1.01 to 0.56.

The M1 Max median over three interleaved 320-frame samples of the resolve
and output was 1.063 → 1.079 ms moving and 0.846 → 0.886 ms still. This
used a temporary `taatest perf 2560 1440 0.8` scene with RGBA16F input, the
middle half of the image at clear depth with negative reciprocal distances
of 128–640 blocks, and a 0.06-block lateral shift for motion. It excludes
DH's own rendering, the far fade and the copy.

### Sunlit steps during walking

Distance reprojection still left a sparkle on the thin sunlit tops between
dark block sides. At 8 chunks, yaw −39.69°, pitch 9.48°, the lower slope
(950, 682, 264, 104) showed 66.2 aligned luma jumps per 10,000 comparisons
while walking. Setting direct light visibility to zero on DH geometry in
a test shader brought that to 1.0. Shadowing just the upward faces also
gave 1.0. These diagnostic overrides were confined to the test JAR.

A bright face can fit between taps for a frame, leaving very little variance
in the current 3×3 patch. A tight clip then removes its contribution from
history. The next bright sample comes back strongly at the motion floor.
The resolve now checks the alpha of the nine taps it already reads. When all
are DH samples, a pixel with established history gets up to 0.018 extra
clip range in compressed colour. In motion, the floor drops by up to 76%.
The running average, reactive mask and disocclusion checks remain active.

The response ramps in over ages 3–8 and fades out at 2–6 pixels per frame.
Use the larger of the neighbourhood deviation and the difference between
history and mean to detect contrast even during a miss. Leave flat shade
alone below 0.002 and reach full strength at 0.012. A history mismatch of
0.125–0.25 fades out the adjustment. The `moments` test includes a missed
highlight, a patch adjoining sky, and a sudden change of colour.

To reproduce the comparison, use the same 8-chunk setup and path origin as
above, yaw −41.4°, pitch 9.85° (estimated from the recording). Walk back
and forth along (0.75, 0, −0.66) for about nine blocks in total with
`mcbench.bob=0.07`. Keep distance reprojection on and toggle
`mcopt.shade.dh.taaStability` from 0 to 1.
Use 240 frames after skipping 70 with the alignment and threshold above.
Cloud shadows were off except for the shadow pair with frozen clouds.

| Patch and motion | Jumps per 10,000 off → on | Aligned luma RMS off → on | Mean absolute vertical gradient off → on |
|---|---:|---:|---:|
| Top (1010, 575, 220, 96), walking | 86.9 → 3.9 | 1.88 → 1.01 | 3.54 → 3.58 |
| Top, walking with a 4.4° turn | 82.0 → 3.9 | 1.83 → 1.00 | 3.28 → 3.31 |
| Top, walking under cloud shadow | 5.5 → 3.7 | 0.96 → 0.90 | 1.84 → 1.69 |
| Lower slope, walking | 46.2 → 4.8 | 1.86 → 1.33 | 7.99 → 7.07 |
| Second view (1460, 621, 220, 96), yaw −58.4°, pitch 6.85° | 92.8 → 0.6 | 1.92 → 0.93 | 3.68 → 3.82 |

Fine steps can look softer on the lower slope during motion. Mean luma
on the sunlit top rose from 120.9 to 122.5 as more highlights survived.
In cloud shadow it stayed at 118.5. The lighting calculation is unchanged.

Repeating the M1 Max synthetic timing above with the depth-only shader
and the motion-only fix gave 1.089 → 1.136 ms moving and 0.891 → 0.920 ms still
for resolve plus output (median of three 320-frame runs per variant).

### Stopping after a walk

The motion-only fix removed the extra clip range when `stillPx` became
true. Jitter continues at rest. The first phase to miss a thin sunlit
step clipped its history down to the dark sides, even when motion had
just resolved that step correctly. Use the same clip range at zero speed.
The still path keeps its exact history read and zero motion floor.

Run `tools/shade/taatest/run.sh moments` to check the same missed step
on both sides of the transition. Resolved green used to fall from 0.3364
to 0.3071. Both now give 0.3364. The control with a large lighting change
still gives 0.0431 with or without the extra range.

For an in-game check, stop at (1494.255, 110, −1328.104), yaw −41.4°,
pitch 9.85°. The test clip starts with a one-second hold and walks for
2.67 seconds. The test harness ramps bob from 0.07 to zero over frames
216–226 and holds the camera for another 3.6 seconds. Use the side of
the hill (1334, 610, 228, 124). Count pixels whose 8-bit luma exceeds
the average three rows above and below by more than 12. This measures
thin bright lines on this patch. Compare frames 89–208 with 290–433.

| Clip | Bright pixels during walk | Bright pixels at rest | At-rest 12-phase RMS |
|---|---:|---:|---:|
| Motion-only protection | 9.86% | 7.74% | 0.51 |
| Protection through stop | 9.85% | 10.60% | 0.35 |
| Same end pose held throughout, protection on | — | 10.62% | 0.35 |

Detail sharpens as resampling ends. The last row checks that the settled
result is also reached without first accumulating highlights in motion.

### Falling particles at canopy edges (#137)

The edge hold and motion lock can keep a falling leaf's colour when the grass behind it has the same depth.
The frame's colour box alone cannot distinguish this from a gap in the canopy missed by one jitter phase.

* `ShadePost` alternates two R8Unorm targets at the HDR allocation size. Clear the live area on the first
  shared pass (Sky, merged DH composite, Main or Solid). Encoder restarts load it with the scene. The
  particle fragments write coverage after cutout, subject to the scene depth test. Opaque writes 1,
  translucent writes alpha and overlaps take the maximum. Only these pipelines write the attachment,
  at index 1 or after the three PTGI guides. Forcing vanilla OIT puts translucent draws in separate passes
  outside this path.
* `mctaa.m` binds the current and previous masks at textures 4 and 7. Buffer 6 carries the previous
  live size and jitter. Gather the four nearest samples at the current input position and at the
  reprojected history UV mapped back to the previous raster. Use the greater coverage for the 0.85
  reactive floor. Any coverage cancels the holds and sets stored age to `still.y`. A cut or an absent
  mask drops previous coverage. Switching off restores the original attachment layout and skips both reads.
* `tools/shade/taatest/run.sh compile` includes a synthetic two-layer history with a change of scale and
  jitter. For an in-game comparison toggle the live key, let each layout warm up, and compare falling
  leaves against grass, unoccluded canopy gaps against sky, and smoke against detailed terrain. Force
  `mcopt.shade.hdrFormat=rg11b10f` and `rgba16f` in separate runs. GPU cost and visual results are unmeasured.

### A mob that leaves its spot (2026-12-19)

A mob that stands still long enough becomes a still two-layer edge, like a canopy: a skeleton's ribs against
the ground behind. The edge hold then keeps its history. When the mob is knocked back, the pixels it left keep
the mob's colour, and the colour box does not clip it. Seen in game 2026-12-19 as a large ghost of an attacked
skeleton. `edgeSoft=0` removed the ghost and brought the canopy sparkle back.

* `taaMoverLeft` tests the history's near layer (`pd.b`), unprojected to camera-relative world, against the
  `TaaMovers` boxes shifted back by their delta: that point lay inside a mob that has since moved. Such a pixel
  gets no edge hold and no lock, and its stored age is capped at `still.y`. The test runs only on edge and lock
  candidates, and only when this frame has movers.
* Offline jump test (`taatest`, a dim ribbed ball that stands still and then jumps). Error where it stood:

| Frames after the jump | +1 | +2 | +4 | +8 | +16 |
|---|---:|---:|---:|---:|---:|
| Edge hold (before) | 52.5 | 17.5 | 10.5 | 6.9 | 5.0 |
| `edgeSoft=0` | 9.7 | 8.2 | — | — | — |
| Mover test | 10.2 | 7.4 | 6.0 | 5.0 | 4.3 |

  Without movers the output is identical to before. Ripple and trail scenes are identical too. Seen in game
  2026-12-19: no ghost after a knockback, no canopy sparkle. GPU cost is unmeasured (at most 32 boxes, edge
  and lock candidates only).

Against the sky or Distant Horizons' land the ghost stayed (seen in game 2026-12-20: a creeper's head hung for
about a second where a hit had thrown it, and a walking mob left one too). With the camera still, the pixel the
mob left is outside this frame's boxes, so it takes the still path, which skips the depth test, and where the
native depth is the sky (`zmax` 0: sky or LOD) `hasMovers` is false and no mover test ran. The LOD holds then
kept the mob's history. Now, before `reuseDepth`, a pixel whose history's near layer lay in a mover's box last
frame and which no longer shows that surface (`taaSameLayer`) is a full disocclusion, whatever is behind it.
`(p.invCur * v4).xyz` is the ray's point at view depth 1 for any `v4.z`, so the test holds on sky pixels too.

`tools/shade/taatest/run.sh mobghost [scale]`: a ball stands still, is thrown up and back for 8 frames (one
`TaaMovers` box) and stands again, still camera, scale 0.8. Error where it stood, and the share of those pixels
nearer the ball than the truth:

| Background | +2 | +4 | +8 | +16 | +32 | nearer the ball at +2 / +4 |
|---|---:|---:|---:|---:|---:|---|
| sky, before | 97.9 | 63.8 | 18.9 | 1.2 | 0.4 | 82 % / 50 % |
| sky, after | 1.0 | 0.3 | 0.2 | 0.9 | 0.3 | 0 % / 0 % |
| DH land, before | 27.1 | 20.6 | 12.5 | 7.6 | 4.7 | 87 % / 66 % |
| DH land, after | 2.3 | 1.9 | 1.8 | 2.1 | 1.8 | 0 % / 0 % |
| ground, before | 28.2 | 12.8 | 6.8 | 4.4 | 3.2 | 32 % / 8 % |
| ground, after | 25.5 | 11.0 | 5.5 | 4.1 | 3.1 | 25 % / 6 % |

What stays on the ground is fresh ground's aliasing: the trail scene's ground uncovered one frame ago is 26.8.
Scenes without movers are identical (ripple, trail, the correctness runs). Seen in game 2026-12-20: no ghost.

A dropped item left the same ghost above itself (seen in game 2026-12-20: a spyglass thrown from the eye, a
fading stack of its top over the far land). Its mover box was the 0.25 block entity box plus `PAD` 0.3, but
vanilla's `ItemEntityRenderer` draws the model from 1/16 above the feet plus its bob (up to 0.2), and a flat
item is 0.5 tall: up to 0.76 above the feet. The top stayed outside the box, so it was neither followed nor
dropped where it left. `ShadeMotion` now pads a dropped item's box by `ITEM_TOP` 0.7 above. Seen in game
2026-12-20: no ghost.

## Dynamic resolution (`DynamicResolution.java`)

Busy GPU time per frame (union of command-buffer intervals) → EMA over 12 frames → target 0.86 × budget (7.2 ms at
120 fps). s' = s·√(T*/T), quantised to 1/64, applied if |Δ| > 0.015 or at a bound. **Asymmetric** so it doesn't hunt:
down by up to 0.04 after 8 frames; up by at most 0.02 after 45 frames and only while T < 0.92·T*. In-flight frames of
the old scale are skipped. Targets never reallocate (viewport sub-rect), so a change costs nothing and Distant Horizons
(which reallocates on every main-target resize) sees a constant size.

## In-game results

`mcopt DEV`, Sodium, 3024x1964 fullscreen, RD 16, `--seconds 15`, GPU ms/frame from gputimes, all runs in the same
session interleaved with other agents' runs (the GPU is shared, so ±5%). M1 shading (shadows, sky, clouds, water) on.

| run | spin fps | spin GPU ms | flight fps | flight GPU ms |
|---|---|---|---|---|
| TAA off (M1 native) ×3 | 226 / 230 / 243 | 4.41 / 4.33 / 4.11 | 205 / 204 / 208 | 4.87 / 4.89 / 4.81 |
| **performance** (DRS → settles at 0.75, the preset max) ×4 | 226 / 220 / 220 / 233 | 4.43 / 4.53 / 4.55 / 4.29 | 198 / 193 / 194 / 208 | 5.05 / 5.17 / 5.16 / 4.81 |
| performance fixed 0.67 | 247 | 4.05 | 215 | 4.66 |
| balanced fixed 0.80 | 212 | 4.71 | 188 | 5.32 |
| quality (native + TAA) ×2 | 168 / 176 | 5.95 / 5.67 | 154 / 161 | 6.49 / 6.22 |

Reading: on M1's content the world is partly geometry/shadow bound, so 0.67x saves ~1.8 ms of world work and TAAU spends
~1.4 of it back: the performance preset runs at **M1-native speed (~200–240 fps, far above 120) with anti-aliasing**, and
the controller spends the headroom on resolution (it climbs to the preset's 0.75 cap). The real win comes with M2's
per-pixel effects (VL, SSR, water, fog, bloom at internal res), which scale with s²; the DRS then drops toward 0.67/0.60
to hold 120. Quality (native TAA) costs ~25% fps vs M1 and is the clean-image option at 60+ fps targets.

DRS under pressure (`taau6-drs200b`: performance preset told to hold 200 fps, a 4.3 ms target right at this frame's
cost): it tracked the spin/flight load between 0.60 and 0.75 (73 changes in ~90 s, never two within 8 frames, steps of
1/64, no reallocation), and the run held 245 / 233 fps (GPU 4.08 / 4.28 ms). At the default 120 fps target it never
needed to move off the 0.75 cap on M1 content.

Screenshots (`bench-results/<run>/screenshots`, motion shots via `-Dmcbench.motionShots=forest;overview;sunset`):
`20261006-210412-taau6-perfb` (performance, current code), `20261006-210200-taau6-qual` (quality),
`20261006-190036-taau2-off` (TAA off), debug views `20261006-194834-taau4-dbg2` (rejection) and
`20261006-200320-taau5-dbg4` (reprojection check).
- **Still** (forest close-up, noon overview, sunset water, night torches, rain): at 0.75x TAAU is as sharp as native and
  better anti-aliased (leaf cut-out edges, distant tree silhouettes, water glints); quality (native TAA) cleaner still.
- **Rotation** (forest pan 30°/s): clean, slightly softer than native, no ghosting on leaves against the sky.
- **Translation** (overview strafe 8 blocks/s): reprojection is exact (debug 4: no doubled edges) but distant pixel-art
  texture softens (cobblestone, spruce leaves) — repeated sub-pixel history resampling. The motion weight floor reduced
  it; still the main visible TAA cost. Rising smoke particles leave short trails (no reactive mask yet).

## Integration into M2 (done: branch `m2`, merge `095ce42`)

What the merge did (frame diagram and module rules: M2_INTEGRATION.md section 6):

1. Both TAA mixins and `MetalEncoder.setSubRect` stay. `MetalEncoder` now also clips **redirected** passes (M2's HDR
   format redirect) to the sub-rect when the pass's original attachments are the world target's, so `ShadePost.redirect`
   is unchanged.
2. `ShadeTaa` defaults `hdrInput` to `ShadeConfig.HDR` (the first `get()` happens at the camera jitter, before ShadePost
   exists). New: `resolveHdr(color, depth, reactive)` (resolve without an output pass, returns `history()`), `outputTarget()` (the
   real main target), `allocWidth/allocHeight()`.
3. `ShadePost.beforeHand` (runs right before render3dHud, i.e. before the TAA mixin's HEAD inject): hooks (VL) on the
   sub-rect -> `resolveHdr` -> bloom L0 from the **internal** HDR scene (uv scaled to the sub-rect, bible E19) -> exposure
   -> `shade_final` reads the history at output size, **sharpens it** (the module's contrast-limited cross, moved into the
   final pass: one full-resolution pass less) and writes the game's real main target. The mixin at render3dHud HEAD then
   only gives the main target back (`swapped()` is false after `resolveHdr`).
4. Exposure: the resolve binds `ShadeGpu.exposure` (buffer 1, offset 176) and rescales the history by x / z on the GPU
   (`mc_shade_gpu_buffer`); M1 / taatest bind (misc.x, 0, 1, 0) instead, so the CPU rescale still works there.
5. `ShadeLook.viewProjNoJitter/prevViewProjNoJitter` = the jitter translation removed; `renderScale` = (scale, mip bias,
   live w, live h). `cameraBlock.w` keeps the mip scale for Sodium terrain.
6. VL: targets sized from the texture (allocation) size, `VlParams.size.zw` = live size (the VL image always covers the
   live area; the final pass's uv upsample is then exact). The jittered matrices are kept on purpose: positions come from
   this frame's jittered depth.
7. Water: `SHADE_WATER_SUBRECT` always defined, `SHADE_WATER_TAA` makes the SSR step jitter change per frame; SSR's
   colour source (`prevScene`) is the TAA history. The scene/depth copies still copy the whole allocation (simple; the
   region copy of a depth texture is not worth the risk for ~0.1 ms).
8. Presets: one parser (`Shade.TIER`, default **balanced**); quality holds 80 fps (was 60).

9. Distant Horizons: fixed scale while DH is loaded (`ShadeTaa.FIXED_FOR_DH`; DH copies its full-viewport targets 1:1
   into main, which breaks under a smaller sub-rect). Verified on DEV-DH (`ti4-dh`).

Still open: reactive mask producers (rain/water), per-object motion vectors, MetalFX as the ultra upscaler,
FT2's merged scene distance as the resolve's depth for DH pixels.

## Per-object motion (plan, M3)

Today motion is the camera's only (static world). Moving entities, falling blocks, pistons and the held item rely on the
clip (they ghost a little at high speed but never smear for long: α rises with `outside`). Plan (bible E09 M3):
entity pipelines get an MRT variant writing `color4` RG16F = current clip − previous clip (previous pose from a cache
keyed by entity id + part); the resolve reads it where non-zero instead of the depth reprojection, and marks pixels
without a previous pose reactive 0.5. Hand pixels never reach TAAU (resolved before the hand).

## Motion

Every moving frame resamples the history at a new sub-pixel offset; Catmull-Rom at a half-pixel offset passes a 2.5 px
period at 0.45, and fed back with a weight of ~0.07 that leaves ~0.12 of it. So without countermeasures fine texture
melts while strafing even with exact reprojection. Current countermeasures: a floor on the current frame's weight that
is full from 0.5 px/frame of motion (`TaaConfig.motionAlpha`: Responsive 0.25, Stable 0.18), plus the contrast-limited
sharpen. A sharper resampling cubic (Keys a = −0.75) helped motion error a little but flickered more; a 5-tap cross
neighbourhood flickered 20–25% more; both rejected (taatest numbers in the shader comments).

## Waving plants and still leaves (2026-12-15, branch `fix/taau-grass-flicker`)

Reported by a player on an M1 Max (1440p output, world at 75 %, Faithful 64x): near grass flickered and left trails over
the sky, later blades looked soft with a mesh of the shadow filter's noise on them, and autumn canopies sparkled under
`/tick freeze`. Measured in the lab on a copy of the player's world with the same pack; the metrics are scripts over an
every-frame recording (one-frame blinks in a crop; ghost darkening over the sky). In order:

1. `taa.plantSway`: plants carry a flag in the scene alpha, so they are not held as still pixels. The flag needed a leaf
   among the nine taps to be read at all (dead for grass alone), and narrowing the box for flagged pixels combed the
   blade edges: both fixed. Every swaying plant flagged made the far grass band blink 3 -> ~100 a frame: only plants
   moving more than `plantMinPx` (0.25 px) a frame, or nearer than `plantNear` (6 blocks), are resolved as moving.
2. A short history for near grass (`plantHold`, the plant2 trial) removed the flicker and trails but softened the blades.
3. `taa.plantMotion`: own_vs rebuilds last frame's sway (ShadeSway.prev.x, the phases' step), the step on the screen rides
   in the scene alpha (1024 + 32 qx + qy, square-root steps up to 0.02 NDC; under 2048 so the block outline blended over
   a plant reads as no plant), and the resolve reprojects the blade by it. With the blade's history long, the pixel it
   leaves inherited a ghost of it, kept by the still cycle, edge hold, lock and flicker hold: a moving plant's age is
   stored negative and such a pixel drops to `plantLeave` (1) frames with no holds. Ghost darkening over the sky 8339
   (no flag) / 8730 (motion without the mark) / 5330 (with it). A box without the plant taps (a `plantClip` trial, from a
   GPT report) striped the sky beside the blades: removed.
4. `taa.leafMinPx` (0.02 px): a leaf (or near plant) that doesn't move resolves as still. Autumn canopy blinks with the
   leaves stopped, near / far 7.5 / 50 -> 0.2 / 1.1; in the wind 7.1 / 34 -> 6.7 / 17. At 0.25 px the near canopy in the
   wind went to 57.

Review fixes (2026-12-16, a code review and Codex's):
- the plant code's band ended at 1984 while the encoder reaches 2014: blades moving fast to the right lost their mark.
- the moving plant's mark moved from a negative colour age (averaged with its neighbours' by the bilinear and Catmull-Rom
  history reads) to the history depth's g, stored as -1 - g and read nearest (dof, the final pass and vl undo it).
- a pixel "left by a plant" only where no plant is now: a plant slowing under `plantMinPx` kept its history.
- the sway's 48-block cut is decided per quad (its centre): a quad across it blended the marker 5 with 1 into the leaf and
  non-foliage bands.
- last frame's sway uses last frame's wind direction and strength (ShadeSway.prev.yzw).
- translucent terrain into the RGBA16F scene writes its own alpha (mcown.m ownAttachments): stained glass at 0.25 over a
  still plant (1519) blended to 1140, a ~16 px step.
- the cutout pre-pass and own_fs clamp the vertex alpha markers to 1; the god rays'
  history depth (`vl.stableDepth` bit 1) is looked up at the surface's own point, so the camera's move is in it.
- not taken: `layerKeep` only on a two-layer history (pTwo, the review's idea). Flowers and blades half a block before the
  ground keep their two depths closer than pTwo's 22 % + 0.5, and the shimmer after walking came back in game.

The very nearest blade can move more than the code's range (~14 px a frame at 1440p) and stays soft.
The resolve timings below exclude terrain draws, so the varying's cost remains unmeasured.

## Ground cover (#137)

Wildflowers, pink petals and leaf litter (and their stems) are flat, sub-pixel detail at 10-30 blocks: the jitter shows
and hides them, and the global `taa.flickerHold` that holds them costs ~7 % sharpness everywhere. `ShadeFoliage` class 7
marks their sprites (by name, and through the blocks' models for resource packs); they stay still and keep their lighting.
Within the foliage lookup range (48 blocks) the cutout pass writes scene alpha 1.4375 and the resolve takes (1.004, 1.4375]
as ground cover. Translucent terrain (glass, water) writes its own alpha into the RGBA16F scene, so ground cover seen
through it is not tagged and keeps the plain resolve. Only the nearest depth tap can claim the
pixel, and particle coverage cancels it. The resolve then uses the greater of `taa.flickerHold` and `taa.groundHold`,
whole below `groundFullPx` of motion a frame and gone from `groundZeroPx`: a sub-pixel drift (a crouch's eye easing, the
end of a stop) keeps it, a real turn or walk drops it, since a held history would smear there.

Lab (M1 Max, native 2294x1440, still camera, flickerHold 0): the flower crop 7.3 -> 1.3 jumps per 1e4
px (global flickerHold 1: 0.3), sharpness of the rest unchanged (96.2 / 96.1). In game: petals smooth at rest,
also behind tinted glass; while turning, single petal pixels still blink as all fine detail does.

## Resolve cost after #137 (2026-12-16, exp/taa-cost)

Headless Apple M1 Max (24 GPU cores), 1920×1080 → 2560×1440, RGBA16F, linear history, DH fallback compiled,
no movers. GPU ms for the resolve only. Medians of three interleaved runs, 320 timed frames each after 80 warm-up
frames. Both paths use the same view and alternate two jitter phases. The moving column forces the moving code path.
These are synthetic checks, with no world draws in the timed loop.

| Input | Still before → after | Moving before → after |
|---|---:|---:|
| New features off (main 15ec1a40 took 0.784 / 0.937) | 1.131 → 0.939 | 1.316 → 1.132 |
| Features on, empty R8 masks bound | 1.183 → 1.010 | 1.370 → 1.204 |
| Same plus resting and moving plant codes and ground cover | 1.281 → 1.097 | 1.371 → 1.214 |

Before is 1a565cbf. To repeat after building, save its `taa.metal` with `git show` and run
`tools/shade/taatest/run.sh cost plants /path/to/before.metal metal/src/main/resources/mcopt/shade/taa.metal`.
Use `off` and `on` for the first two rows. The final colour and depth hashes (including age and signed coverage)
matched before and after for all six cases. The test bypasses the Java particle-bind tracking and terrain stages.

The nine samples already contain the nearest depth corner's alpha. Reuse it with the original depth tie order
and clamped base. That drops two sets of nine range tests and counts, plus the conditional tenth scene read.
Only canopy rejection uses the leaf count. That change alone took the last row to 1.171 / 1.282 ms.
Skip decoding a resting blade (1336; 1519 before the re-encoding below), skip rejection where it was
unconditionally cleared, and reuse the near match for the layer update and lock. History depth still takes one
read per valid pixel. Keep checking both layers for layerKeep even when the depths are close.

The one live control for the lab defaults to true.

* `mcopt.shade.taa.costCut1` skips the mask gathers when neither this nor the previous resolve had a possible
  particle writer. A bind counts even if the draw is empty. The first empty frame still consumes the old mask.
  Check falling leaves that disappear and switching particleMask live. The R8 attachment stays in the shared pass.
* Not kept: skipping the previous wind's rebuild when unchanged (no measurable gain in the lab, 3 runs). The shadow
  caster no longer builds the step (it never used it).

## Not done / next

- MetalFX as the Ultra upscaler (bible E18 option: depth at H7, exposure texture, reactive mask, inputContentWidth for
  DRS). `MetalFx` is simply disabled while `ShadeTaa.ON`; Ultra = native + TAA for now.
- Resolve cost: ~0.3 ms over the bible's 0.72 ms. Next candidates: one combined reprojection matrix
  (`prevVP·invCur`, view depth = 1/h.w: −0.04 ms measured by removing both), a cheaper clip, and in M2 dropping the
  output pass (−0.33 ms; the final pass sharpens).
- Motion softness while strafing (above): candidates are a motion-aware sharpen in the output/final pass and FSR2-style
  "locks" on thin features.
- Distant Horizons currently carries distance for reprojection only. The
  two-layer post depth still describes the vanilla world.
- Further reactive mask producers (rain, water) belong to E09/E14.

## Plant codes that nothing can forge (2026-12-16, review follow-up)

The plant motion code (`soPlantAlpha`) had 31 levels an axis, 1024..2014. What blends over a plant later can land back in
that band: the block outline (0.4 + 0.6 × alpha) took codes from 1706 up to 1024..1209, and a translucent particle over a
still blade (1519) made 1140, both read as a moving plant with a false step. The code now has 25 levels an axis (-12..12,
`1024 + 25 qx + qy`, 1024..1648, a still blade 1336): the outline lands at 989 at most. A pixel the particle mask covers this
frame is never decoded as a plant either (the mask's gather is taken before the plant decode; it was taken after). Steps
keep their square-root spacing up to 0.02 NDC (12 levels instead of 15 a side). Gates: validate, own/check, taatest
(correctness, moments, crease) as before; resolve cost with plants 1.141 → 1.134 ms still, 1.262 → 1.276 moving (noise).

## Worlds without plant codes, rain and Distant Horizons' fade (2026-12-23)

- **RG11B10F worlds** (the performance preset without Distant Horizons, the default on Macs with up to 8 GPU cores) have no
  alpha, so the resolve can't tell a swaying blade from a still edge. `edgeSoft` and `lock` held on to the blade's old place all
  the same: a dotted, doubled rim on grass in the wind. `ShadeTaa` now packs both as 0 unless the world is RGBA16F, as it did the
  leaf and plant rules. Lab, M1 Max with `mcopt.shade.hdrFormat=rg11b10f`, tall grass in the wind, holds on against off,
  alternated: by eye the rim is there with them on and gone with them off; mean difference between neighbouring pixels 1.93
  against 1.84. With `rgba16f` 1.82 both ways, and no rim.
- **Rain**: the game's weather pipeline blended over the scene's alpha too. A streak of alpha 0.1 turns a resting blade's 1336
  into 1202, another valid code, a step of 7 x 10 pixels. That pipeline no longer writes the alpha of an RGBA16F world
  (`MetalPipeline.describe`). Found in the code; three attempts to see it in game did not show it.
- **Distant Horizons' fade over near ground**, in the mode without packed depth, kept the leaf and plant codes but wrote over the
  ground cover's 1.4375 (`dh_copy.fs.metal`). It keeps it now. Found in the code.
- **Cost at 4K** (M1 Max, output 3840x2036 at 75 %, Distant Horizons, AO High, still camera, frame interval in ms, 6 s phases
  within 0.04 of each other). This branch, #164 and #165 included; the keys switched live in one game, each column with the
  ones before it; `main`'s jar timed before and after:

  | | `main` | everything on | `vl.airEdgeSteps` 1 | `vl.stableDepth` 0 | the keys here off |
  |---|---|---|---|---|---|
  | under the trees, noon | 17.88 | 19.05 | 18.72 | 18.67 | 18.47 |
  | open sea, noon | 27.00 / 27.08 | 27.87 | 27.79 | 27.76 | 27.58 |

  1.2 and 0.8 ms in all, more than the 0.25 ms once measured over a grass field at 1440p. The part that stays with every key off
  (`particleMask`, `plantSway`, `plantMotion`, `layerKeep`, `edgeSoft`, `lock`, `groundHold`, `calmPx`) is mostly the resolve
  itself: the stretch of the frame it runs in is 0.4 ms longer, and every pixel pays for the longer code. A cheaper resolve is
  open work.

## Integrating #137 with terrain warm-up and water stars

The live particle mask defaults to on. With it off the HDR world uses one colour target (four during GI capture).
There is no R8 allocation, clear, store or particle output. With it on, warm both layouts for every solid, cutout
and translucent kind, including water pre-passes. Keep the kind flags and POM vertex specialization unchanged.
The depth and colour histories of the resolve itself are always required.

For a headless comparison use `tools/shade/taatest/run.sh cost off`. Without coverage, layerKeep, plantSway,
edgeSoft, lock, groundHold or drift blending, Metal specializes those branches out of the regular resolve.
Debug and GI crease draws keep the general shader. Decode leafMinPx after stripping +16 for reflected stars.
All two-layer updates collapse weights above 0.985 or below 0.015 before writing depth. Only then may plantLeave
encode the coverage sign. VL, DOF and the final pass decode the sign before use.

**Port to v204-264.** In `dh_composite.fs.metal` line 59 change only the mode 1 shore guard from
`dst.a <= 1.5` to `dst.a <= 1.004`, matching `dh_copy.fs.metal`. Keep `!sky`, `!u.coverageAlpha`,
`keep == 1.0`, the shore flag and the mode 2 distance encoding. Otherwise the shore marker -1 erases
ground cover at 1.4375. Leaf and plant motion codes must also survive this pass.
