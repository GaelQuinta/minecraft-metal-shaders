# Sun shadow pass (M1, branch `m1-shadow`)

The native sun shadow map for the shading pipeline. Everything is gated behind `-Dmcopt.shade=true`; with the flag off,
none of the mixins apply and no shadow code runs.

## 1. What it does

Each frame, right before the level's frame graph runs, the shadow pass replays Sodium's solid and cutout terrain from
the light into a 2-slice depth array texture. The game's world passes ("Sky", "Main") come after it.

- **Cascade 0 (near):** half-width `mcopt.shade.shadowNear` (default `shadowDist / 4` = 32 blocks). Redrawn every frame.
  Its center sits 40% of its half-width ahead of the camera.
- **Cascade 1 (far):** half-width `mcopt.shade.shadowDist` (default 128 blocks), centered on the camera. It is redrawn
  when any of these happens:
  - every `mcopt.shade.shadowFarEvery` frames (default 4);
  - the quantized light direction changes (steps of `mcopt.shade.shadowSunStep`, default 0.1°);
  - the camera moves more than an eighth of the half-width.

  Between redraws, the far map and its world-anchored matrix are kept. The matrix is re-expressed against the moving
  camera every frame, in doubles. It is exact even at 29M blocks; `tools/shade/shadowtest` checks this.
- **Format:** Depth32Float, or Depth16Unorm with `mcopt.shade.shadowDepth=16`. Both have the same speed in the bench.
  - Resolution: `mcopt.shade.shadowRes`, default 2048 per cascade.
  - Memory: 2 × 16 MB at 2048 with Depth32Float.
- **Stable fitting:**
  - The cascade box is a fixed-size square in light space. Turning the camera never changes its size.
  - Its center is snapped to whole texels of a grid fixed in light space, and the depth range snaps the same way.
  - So static geometry keeps its texels while the camera moves. That gives no shimmer when walking or turning.
  - The near cascade's center sits ahead of the view, so turning moves it too. It snaps to whole texels of the tint map
    as well (`mcopt.shade.tintSnap`, live, default on): `res / gcd(res, tintRes)` depth texels, 2 with balanced's 2048 /
    1024, 3 with ultra's 3072 / 2048 (a hand-set `shadowRes` whose step would span more than 2 tint texels keeps the
    plain snap). With one depth texel the tint map's grid moved by half its texel on odd steps and
    coloured shadows' edges hopped by a sixteenth of a block while turning (2026-12-16, a player's report). Stills of a
    stained-glass shadow at 12 view angles 0.05 degrees apart, balanced: edge steps of -0.8 to -1.0 px per step with it,
    +-21.5 to 23.5 px every other step without it.
  - Shimmer only steps when the quantized sun moves: every 0.1°, about every 0.33 s of game time.
- **Light:** the sun, or the moon while the sun is below the horizon.
  - Direction: vanilla's celestial transform `RotY(-90°)·RotX(angle)·(0,1,0) = (-sin a, cos a, 0)`, using
    `SkyRenderState.sunAngle` / `moonAngle`.
  - It is quantized, and its elevation is raised to at least 2°.
  - There is no shadow map in the Nether or the End (`Skybox.NONE` / `END`), where `ShadowPass.enabled()` is false.
- **Bias:**
  - At raster time, casters get a constant bias of 1 texel of world size along the light (`mcopt.shade.shadowBiasTexels`),
    applied in the vertex stage.
  - They also get a slope-scaled `setDepthBias` (`mcopt.shade.shadowBias`, default 1, clamped).
  - Receivers apply `shade_shadow_offset()`: 0.75 texel along the normal, plus (0.5 + 0.75·tanθ) texels toward the light.
  - Depth clip mode is *clamp* ("pancaking"). Casters between the light and the cascade's near plane, up to 192 blocks
    toward the light, are drawn at depth 1, so the depth range stays tight.
  - Depth range per cascade: half-width + 32 blocks toward the light, and half-width + 96 (near) or + 64 (far) blocks away
    from it. A receiver outside a cascade's depth range falls back to the next cascade.
- **Faces:** with `mcopt.shade.shadowFaces=sun` (the default), only the face directions that face the light are drawn,
  plus Sodium's UNASSIGNED quads (plants, non-axis-aligned). This uses Sodium's per-facing vertex ranges.
  - Faces turned away from the light are in shadow by N·L ≤ 0 anyway.
  - `all` draws every face.
- **Cutout:**
  - Near cascade: leaves, grass and flowers are drawn with a fragment stage that discards when atlas alpha (level 0,
    nearest) × vertex alpha < 0.5. Sodium's cutout pass uses the same test.
  - Far cascade (`mcopt.shade.shadowFarCutout=opaque`, the default): at 1/8 block per texel, a leaf's 1/16-block holes
    are below the map's resolution. So axis-aligned cutout faces (leaves, glass, vines) are drawn as opaque, with no
    fragment stage and no discard, which keeps hidden surface removal working. Unassigned cutout quads (grass, flowers,
    crops) are left out of the far cascade. `test` alpha-tests them there too.
  - Solid terrain has no fragment function at all, and solid lists are drawn before cutout ones.
  - Translucent terrain (water, stained glass) does not cast.

## 2. Casters: `mcopt.shade.shadowCull=light|camera`

> M1 integration (branch `m1`): `light` is now the default. It was verified in game (debug tiles stay full when looking
> at the sky; ~250–390k far-cascade quads every 4 frames, about +0.15 ms GPU per frame on the bench route).


Both modes read Sodium's section render data directly:

- `SectionRenderDataStorage.getDataPointer(section)`;
- `SectionRenderDataUnsafe` base vertex;
- per-slot vertex count and facing list.

They build the same ranges Sodium's `DefaultChunkRenderer` would build, filtered by facing, merged, and cut into
32-quad chunks (64 until the M1 review: about a third of the vertex launches were padding past each range's last quad;
`ShadowCasters.CHUNK_QUADS` and `mcshadow.m` `CHUNK_QUADS` must match). Nothing in Sodium is written, so the result does not depend on mcopt's `cpu.lists`, `cullRecover` and
`cullReuse` mixins (critique C9).

- **`camera` (default, "step 1")** uses the sections in Sodium's render lists for *this* frame
  (`RenderSectionManager.getRenderLists()`). By the time the frame graph runs, `setupTerrain` and `prepareChunkRenders`
  are done, so the lists and uploads are current. Sections are then culled against each cascade box.
  - Limitation: casters the camera doesn't see are missing, for example a mountain behind you or a roof above the view.
    Their shadows can pop when turning.
  - Deviation from the plan's wording: the plan said "record the camera's multi-draws". This mode reads the same lists
    instead, at the start of the frame. Recording would deliver last frame's draws, after arenas may have moved. It would
    also lose the facings, because Sodium culls back-facing *camera* facings, which are often the sun-facing ones.
- **`light` ("step 2")** scans every loaded region (`rsm.regions.getLoadedRegions()`). Every section with geometry whose
  16³ box can cast into a cascade is drawn, whether or not the camera sees it. Region boxes are rejected first.
  - It is not a swap of Sodium's render tree (Iris's approach). It is a read-only light-frustum scan, so it cannot disturb
    the camera's culling or mcopt's list mixins.
  - It is **not verified in game yet**, which is why `camera` stays the default. If the debug view looks right, it
    should become the default: it is the correct one.

Ordering safety:

- MetalTerrain may hold Sodium arena copies back for its split. The pass calls `MetalBridge.flushHeldTerrainCopies`
  before encoding, so it reads arenas as Sodium's tables describe them.
- Every buffer it reads goes through `MetalBridge.useBuffer`, so the backend never writes an arena from the CPU while
  the GPU may still read it.

## 3. Conventions (the contract with receivers)

The full text is in `metal/src/main/resources/mcopt/shade/shade_common.metal` (SHADOW CONTRACT block) and
`shade_shadow.metal`.

| What | Value |
|---|---|
| Binding | `texture(16)` = map (`depth2d_array<float>`, slice 0 near, 1 far); `sampler(12)` = compare sampler. Vertex and fragment stages |
| Matrix input | **Camera-relative** world position: world minus the camera position, which is the origin of Sodium's terrain vertices this frame |
| Matrix output | Orthographic light clip: x, y in [-1, 1], z in [0, 1], w = 1. Column-major `float4x4[2]` |
| Z | **Reversed**: 1 = nearest the light, 0 = farthest; cleared to 0 (no caster) |
| UV | `(0.5 + 0.5·x, 0.5 − 0.5·y)`: no Y flip when rendering, so clip y = +1 is texel row 0 |
| Compare | `GreaterEqual`. Metal evaluates `ref OP texel` (verified on this M4), so the result is lit when the receiver's z ≥ the stored z. Linear filter = 2×2 PCF per tap; border depth 0 |
| Disabled | `ShadowPass.enabled() == false`: treat everything as lit |

Receiver code (in `shade_shadow.metal`; prepend it to the shader):

```metal
float vis = shade_shadow(map, cmp, posCam, normalWorld, lightDir,
                         frame.shadowViewProj[0], frame.shadowViewProj[1],
                         float2(splits.z, splits.w),   // ShadowPass.texelSize(0), (1)
                         frame.shadowTexelSize);       // 1 / resolution
```

- Near cascade inside 85% of its square, then a blend band into the far cascade.
- The far cascade fades to lit at its edge.
- It returns 0 for N·L ≤ 0. For two-sided foliage, pass a light-facing normal.
- `shade_shadow_cascade(...)` gives one cascade alone.

### Pixel-locked shadows (#144)

**Shadows → Pixel-locked shadows** sets `mcopt.shade.shadowPixel` live. Off (0, the default) keeps the usual
filters. Choose Auto (−1) or a fixed grid of 8, 16 or 32 texels per block.

On each block atlas reload, `ShadePbr.atlasUploaded` records the width of `minecraft:block/stone` (16 if absent).
Each frame, Auto takes the smaller of that width and `1 / cascadeTexel0` (the near cascade stores blocks per
texel), rounds down to a power of two and clamps to 8–32. Balanced covers 64 blocks with 2048 texels, so vanilla
resolves to 16 and both 32× and 64× packs resolve to 32. Manual settings bypass the cap. `ShadeFrame` writes
only the resolved value to the spare `horizon[0].w` lane, keeping the frame layout unchanged.

`terrain_own.metal` checks the geometric face normal, including on water. For axis-aligned faces,
`shadeShadowCenter` in `shade_common.metal` adds the camera fraction, rounds the two in-plane coordinates down
to the texel and moves to its centre, then subtracts the fraction. The integer camera block cancels, even at
negative coordinates. Slopes, entities and foliage keep their filters. The foliage check covers rooted plants
as well as leaves and vines, even when the plant has no sway amplitude in vertex alpha. This keeps the grid
from sliding across moving faces or switching on and off as the face tilts. It also leaves still foliage filtered.

Terrain and water choose the filter separately for each cascade. For a cascade texel size `t` in blocks,
`t × grid ≤ 1` selects one nearest depth comparison. Coarser maps keep the four linear PCF taps and normal
PCF bias at the snapped point. At the default 32/8 texels per block, grid 16 and 32 use nearest only in the
near map, while grid 8 uses it in both. The results blend over the existing 0.85–1.0 band of the near
square. The outer fade stays the same.

For nearest, the receiver offset in blocks is
`0.75 t N + min((0.5 + 0.75 min(tan θ, 12)) t, 1/16) L`. The nearest sample can be half a texel diagonal
away in the light plane, at most `sqrt(0.5) sin θ` texels along the face normal. The 0.75 normal offset
alone clears a planar receiver. In an orthographic map moving along L only changes depth, so an uncapped
9.5-texel shift could skip a blocker 0.297 or 1.188 blocks away on the default near or far map. The cap
limits that extra depth to 2 near or 0.5 far texels whenever nearest is active.

The GI refraction preview measures the water column at the original receiver, then shifts the already snapped
receiver for refraction: the shift is the same across a flat floor, so each floor texel keeps one lookup and the
cells stay on its texels as the sun moves. Glass tint in `weather_surface.metal` uses the snapped centre and
0.75-texel normal offset with linear sampling. The camera-relative tint rectangle can move across the block grid,
so a nearest tint sample would jump between texels at a pane's edge.

Checked in game (2026-12-16, M1 Max, 2940×1846, Balanced, vanilla textures, Off against 16 in one run): no acne on
flat grass or still water at dawn and dusk; the shadow meets a wall's foot at about 10 and 45–60 blocks with a low
sun (1/16 block into the shadow, the two modes differ by at most one 8-bit level); no line where the near map hands
over to the far one; sharper kelp and seagrass shadows on a sunlit lake floor. Auto matched 16 with vanilla
textures and 8 with `shadowNear=96` (2048 / 192 ≈ 10.7 texels per block). Then played in a survival world with a 64× pack
(Auto = 32) with no problem seen. Not checked in game: the GI refraction
preview (it needs ray-tracing hardware).

Cost (same session, M1 Max, Balanced, render scale 75 % of a 1440p output, uncapped, a hilltop over trees at noon,
Off and 16 alternated four times, 8 s each): median frame 13.30 ms off, 13.32 ms at 16; the pairs differ by
-0.06 to +0.09 ms, inside the drift between pairs (up to 1.4 ms). Both modes used the same shader.

Against main (`15ec1a40`), that shader (`e0468000`) with Off cost +0.77 ms GPU at noon and +1.13 ms at night
under water, about 10 blocks down looking up 34° through a lake. Above the lake looking down it cost +0.04 ms,
on grass −0.01 ms (M1 Max, 3840×2160, TAA scale 0.8, uncapped, four samples each). The full translucent
stage includes the view from below even when a uniform skips pixel locking.

`ShadeTerrain` now prewarms only the selected mode. Off omits `SHADE_SHADOW_PIXEL` in both terrain stages,
including the extra arguments to the out-of-line functions. On a live toggle the two stages switch together
after background compilation. Off sets the grid to zero immediately. Auto and 8/16/32 share one shader.
After it (same poses, main / `e0468000` / this alternated, mirrored, four samples each): under water +0.03 ms at
noon and +0.11 ms at night against main, where `e0468000` cost +1.05 / +1.24 ms in that run; above the lake +0.10
(`e0468000` +0.35), grass +0.10 (+0.15), all inside the run's spread (0.13-0.36 ms). Off -> 16 -> 8 -> Off switched
live within a 10 s hold each, with the pixel cells in the 16 and 8 shots and the soft edges back after.

After a live toggle the other terrain variants met so far (a torch in the hand, rain, under water) are now built for the new
mode in the background too (`ShadeTerrain.frame`). Only the two in use were, and each other one was compiled in the frame that
first needed it. Found in the code (2026-12-23); that stall was not timed.

## 4. Java API (`mcopt.metal.shade.shadow.ShadowPass`, render thread)

| Call | Returns |
|---|---|
| `beginFrame(CameraRenderState)` | Fits this frame's cascades and fixes the matrices. Idempotent within a frame; the shadow mixin calls it at `LevelRenderer.render` HEAD. **The ShadeFrame packer should call it before reading the values below**, so mixin order doesn't matter |
| `enabled()` | `ShadeFrame.shadowsEnabled` |
| `matrices(float[] out[, offset])`, `matrices(Matrix4f c0, Matrix4f c1)` | 32 floats: cascade 0, then cascade 1, column-major, camera-relative |
| `splits(float[4])` | {d0, d1, texel0, texel1}. d0 and d1 are the distances (blocks) within which cascade 0 / 1 covers every direction inside its blend margin: 14.4 and 92.8 by default. This is the `cascadeSplits.xy` layout, for receivers that pick a cascade by distance. texel0 / texel1 are blocks per texel |
| `receiverDepthBias()` | 0: casters are already biased at raster time |
| `texelSize(i)`, `texelUv()`, `resolution()` | blocks per texel of cascade i, 1 / res, res |
| `lightDir(float[3])`, `lightIsMoon()` | direction to the casting light (use it for N·L) |
| `texture()`, `sampler()` | `id<MTLTexture>` / `id<MTLSamplerState>` as long (0 before the first frame) |
| `bind(long enc)` | binds the map at texture(16) and the sampler at sampler(12) on the open native render encoder (`MetalBridge.enc(encoder)`), vertex and fragment. Call it at the infrastructure's rebind points |
| `TEXTURE_SLOT`, `SAMPLER_SLOT`, `CASCADES` | 16, 12, 2 |

Mapping onto the infrastructure branch's `ShadeFrame.setShadow(...)` (as of `m1-shade`):

```java
ShadowPass.beginFrame(cameraState);
float[] sp = new float[4];
ShadowPass.splits(sp);
ShadowPass.matrices(c0, c1);
frame.setShadow(ShadowPass.enabled(), ShadowPass.CASCADES, c0, c1, sp[0], sp[1], ShadowPass.resolution(),
	ShadowPass.receiverDepthBias(), 1.0f);
```

- `lightDirWorld` should be `ShadowPass.lightDir()`, with w = `lightIsMoon() ? 0 : 1`.
- The infrastructure's `shadeShadow()` offsets along the normal only. The headless tests (§7) show that grazing light
  also needs the toward-light term of `shade_shadow_offset()`.
- Selecting the cascade with the box test (`shade_shadow`) instead of distance uses the forward-pushed near cascade fully.

Native side (`metal/src/main/native/mcshadow.m`, in libmcmetal):

- `mc_shadow_new / free / texture / compare_sampler / render / bind / debug`.
- `mc_shadow_bind(Enc*, Shadow*, textureSlot, samplerSlot)` can also be called from C.

## 5. Debug view: `-Dmcopt.shade.debug=1`

Two tiles in the top-right corner of the screen: near cascade on the left, far on the right. Each is a quarter of the
screen height, with a yellow border.

- Dark blue: cleared (nothing casts there), or beyond the cascade's depth range.
- Gray: blocks toward the light from the camera, -96 (black) to +96 (white). A darker contour line every 4 blocks.
- The tiles are drawn into a small texture of their own and blitted into the main target, so the debug view costs
  almost nothing. The first version drew straight into the main target, which loaded and stored all of it.
- Orientation: light-space +x is to the right and +y is up. With vanilla's sun path, light-space y is world +Z.

In-game check list:

1. Terrain should appear in both tiles.
2. The near tile should be a zoomed-in part of the far one, ahead of where you look.
3. Walking should slide the content without shimmering.
4. Turning should not change the far tile, except for its 4-frame refresh.
5. With `shadowCull=camera`, looking at the sky shrinks the content to the visible sections. With `light` it stays full.

## 6. Cost

**Headless bench** (`tools/shade/shadowtest/run.sh perf`, M4 10-core, steady state, 200 passes per command buffer):

| Workload | GPU time |
|---|---|
| Empty pass (clear + store, 2048²) | ≈ 0.05 ms |
| 83k sun-facing quads (256×256 heightmap) into 2048² | ≈ 0.21–0.23 ms per cascade |
| Same quads, Depth16Unorm | same |

- The cost is vertex-bound: 4096² costs about the same.
- Expected in game: near cascade (≈20–40k quads) every frame plus far cascade (≈100–200k quads) every 4 frames, which is
  about **0.2–0.3 ms per frame**, well inside the plan's ≤ 1 ms.
- CPU: one walk over the listed sections per cascade drawn. That is a few thousand pointer reads; the far walk runs every
  4 frames.

**In game:**

- `-Dmcopt.metal.trace=N` prints one line per cascade with sections, quads, chunks and draws.
- With profiling it names the GPU encoder number the cascade took. Encoder numbers after it shift by one relative to the
  game's trace numbering.
- Encoders are labelled `mcopt shadow cascade 0/1` for Xcode GPU captures.

**One in-game sanity run** (`mcbench-run`, instance "mcopt DEV", 3024×1964 fullscreen, result dir
`work/bench-results/20261006-130614-m1-shadow-debug`). Flags: `-Dmcopt.shade=true -Dmcopt.shade.debug=1
-Dmcopt.shade.shadowCull=light`. It ran an *earlier* build (commit `ab2f9bf`).

- It ran all scenes without errors or crashes, and the debug tiles show terrain in both cascades.
- In that build the debug view loaded and stored the whole main target, and the far cascade alpha-tested every cutout quad.
- GPU per frame compared with the same instance's baseline runs on the same day (`test3-fs`, `test6`):

  | Scene | Baseline | This run | Difference |
  |---|---|---|---|
  | spin | 1.6–1.75 ms | 3.22 ms | +1.5 ms |
  | flight | 2.0–2.1 ms | 4.45 ms | +2.4 ms |

- That is over the ≤ 1 ms budget. The likely contributors, all fixed since:
  - the full-target debug pass (≈ 0.5–0.8 ms at 5.9 Mpx);
  - discard-based cutout over thousands of leaf blocks in the 256 × 256 far cascade;
  - `light` mode listing everything in the box.
- The next run should A/B, without debug and with `-Dmcopt.shade.shadowStats=true`:
  - `shadowCull=camera` vs `light`;
  - `shadowFarCutout=opaque` vs `test`;
  - `shadowDist` 128 vs 96.

  The stats line gives quads per cascade. At about 2 ns per quad in the vertex stage (headless bench), it tells whether
  the far cascade needs splitting over frames or a smaller default.

## 7. Verification done (headless)

`tools/shade/shadowtest/run.sh` builds against the jar's `libmcmetal.dylib` and the real `shadow.metal`,
`shade_shadow.metal` and `ShadowCascade.java`. It does the following:

1. Builds a synthetic Sodium arena: a floor, a floating occluder, a +X wall, and a half-transparent cutout quad.
   It uses the real 20-byte compact format (with Sodium's UV shrink), a non-zero first vertex, and a camera-relative
   region offset computed like Sodium's `CameraTransform` at x≈1000, z≈−2000.
2. Renders both cascades through `mc_shadow_render`.
3. Evaluates `shade_shadow` at about 3,600 receiver points against ray-cast ground truth. The checks cover zenith angles
   20–70° (sun toward +X and −X), Depth32 and Depth16, and each cascade alone.
   - Result: **0 acne and 0 light leaks** outside a 0.35-block band around shadow edges (PCF penumbra).
   - The cutout's transparent half casts nothing; its opaque half casts.
   - At 85° (5° elevation) a few grazing-angle errors appear near geometry edges, where N·L ≈ 0.09 anyway.
4. Checks that a cached far matrix re-expressed against a moved camera maps world points to the same clip position, at
   0, 3·10⁴ and 2.9·10⁷ blocks.
5. Checks that cascade snapping keeps static points on the same texel phase while the camera moves.

**In game:** one sanity run (§6). The mixins inject, Sodium's state is usable at the hook, the cascades render and the
overlay shows them. Shadow quality on receivers can't be judged yet, because terrain lighting lives on the infrastructure
branch.

## 8. Files

- New:
  - `metal/src/main/native/mcshadow.m`
  - `metal/src/main/resources/mcopt/shade/{shadow,shade_shadow,shade_common}.metal`
  - `metal/src/main/java/mcopt/metal/shade/shadow/{ShadowPass,ShadowCascade,ShadowCasters,ShadowConfig,ShadowNative}.java`
  - `.../shadow/mixin/{ShadowLevelRendererMixin,ShadowMixinPlugin}.java`
  - `metal/src/main/resources/mcopt-metal-shade-shadow.mixins.json`
  - `tools/shade/shadowtest/*`
- Patched (minimal):
  - `metal/build.gradle`: `mcshadow.m` added to `sources`.
  - `fabric.mod.json`: the mixin config.
  - `MetalBridge.java`: `useBuffer`, `flushHeldTerrainCopies`.
- Merge note: `shade_common.metal` here holds only the SHADOW CONTRACT comment block. Keep the infrastructure's
  `ShadeFrame` file and paste the block in.

## 9. Known limits and next steps

- **Frames in flight share one shadow map and one sky LUT.** Both are tracked (non-heap) textures on mcopt's single
  queue, so Metal's automatic hazard tracking orders frame N+1's LUT pass and near-cascade clear after frame N's last
  reads: correct, but it removes some overlap between frames. Never move them to a heap or untracked mode without a
  ring of 2-3 textures (rebound per frame through `ShadeBindings.setShadowMap`, as the ShadeFrame ring already is);
  that would also be the experiment to price the lost overlap.
- **Far cascade spike:** with light-space casters it redraws 250-460k quads every 4th frame (+0.3 ms spin, +0.5 ms
  flight on that frame, measured from gputimes.csv mod-4 phases in the M1 review). Options: cull far casters to the
  camera frustum extruded along -L with a margin, or amortize the redraw over its 4 frames into a back slice.

- Measure the current build in game (§6). If the far cascade is still heavy, two options:
  - split its redraw over its 4 frames into a back slice: per-frame lists by section hash, then one 16 MB copy into
    slice 1. That makes the cost even across frames;
  - default `shadowDist` to 96.

- `camera` casters miss off-screen casters. Verify `light` in game and make it the default.
- Entities, block entities and particles don't cast (M3). Translucent terrain doesn't cast; coloured glass shadows are M3.
- Far terrain (`mcopt.lod`) doesn't cast. Its columns are outside 128 blocks anyway.
- No contact-hardening or PCSS yet: a fixed 3×3 tent PCF.
- The vanilla sun path has no tilt, so at noon shadows fall straight down. A tilted sun path, as many packs use, would
  have to change both `ShadowPass.chooseLight` and the infrastructure's `sunDirWorld`. Use `ShadowPass.lightDir()` as
  the single source.
