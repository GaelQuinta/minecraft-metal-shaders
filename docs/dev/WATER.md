# Shade water and reflections (M2 module, branch `m2-water`, merged into `m2`)

**M2.1 (branch `m2.1`, release `work/release/mcopt-shade-M2.1.jar`):** fine ripples (own faster baked layer) + pixel texture, straight refraction, SSR to the screen sides, real-time water
clock (flags `mcopt.shade.waterDetail`, `ssrEdge`, `waterClock`): see WATER_M21.md.

**Status:** merged into the M2 HDR base on branch `m2` (via `m2-wint`). What changed in the merge (HDR wiring, reflections
from last frame's HDR world, baked waves, coarse-depth SSR) is in "M2 integration (done)" below and in M2_INTEGRATION.md
section 3; the m2-water history before it is unchanged.

Shader bible E14 (water), E15 basics (glossy translucents), E26 surface (seen from below). Built on `m1` as a
self-contained, integration-ready module for the M2 HDR base (`m2`), TAAU (`m2-taau`) and far terrain (`ft0`/FT2).
All code here is original (techniques: Schlick 1994, GGX/Walter 2007, Beer-Lambert, McGuire & Mara 2014 screen-space
marching, Tessendorf 2001 dispersion, caustics as the inverse Jacobian of the refraction map). No pack code was copied.

## What it does

| Feature | How |
|---|---|
| Scene + depth copy | Before translucent terrain that may sample the scene, Metal stores the main pass, blits colour attachment 0 and depth to private ShaderRead textures, and reloads the pass with `mc_render_reopen`. |
| Waves | 7 directional waves with sharpened crests, deep-water dispersion, each warping the next (no tiling), analytic slopes; LOD by pixel footprint, amplitude fades with distance (e^-d/90), grazing angles calm toward a mirror. Flowing water advects its waves along the current (from the flow sprite's uv orientation). Rain makes it choppier. |
| Fresnel | Schlick, n = 1.333 (f0 0.0204), wave-aware. |
| Sky reflection | M1 atmosphere LUT in the reflected direction, scaled by the sky light (no sky reflections under roofs). |
| Sun/moon glint | GGX, roughness grows with distance (long glitter roads at sunset) and in rain; hidden where SSR hit something. |
| SSR | View ray marched in screen space against the depth copy: 24 steps denser near the start + 4 bisection steps, thickness test in linear depth, screen-edge and far-end fade, sky fallback. **Quad-shared**: the 4 lanes of a 2x2 quad march one ray (their mean origin/direction) in four chunks and share the nearest hit (quad shuffles) = half-res SSR at 1/4 the cost, no extra pass. The ray follows a calmer normal than the shading (reflections wobble, don't shred). The march is in screen space, so a 512-block ray costs the same as a short one: distant shores mirror in open water at sunset. Skipped (faded) when looking within ~45-50 degrees of straight down (2 % reflectance, mirrored things are behind the camera). |
| Refraction | Bottom from the scene copy shifted by the waves' tilt x depth (view space), rejected when the shifted sample is in front of the water. |
| Absorption | Beer-Lambert from the biome water colour (vertex tint): pure-water red-first absorption + the tint's darkness; view path + the light's way down; single-scattering in-scatter. Swamps go green and murky, warm oceans clear cyan. |
| Caustics | On the bottom seen through the surface: 1/|det(I + k Hessian h)| of 6 short mutually warped waves, sampled up-sun of the bottom point; gives the bright cell network. Faded with depth, shadow, sky light and pixel footprint (no aliasing far away); skipped where invisible. |
| Foam | Thin shoreline foam from the bottom's distance to the surface, broken up by wave height. |
| Underwater | Snell's window (refracted world above from the copy, else the sky + the sun as a sparkling core + glare), total internal reflection outside (SSR into the underwater scene, else rippled water colour); vanilla underwater fog applies between the eye and the surface. |
| Glossy translucents (opt-in) | Stained glass, ice, slime, honey: n = 1.5 Fresnel mirror (sky + SSR + sun) over their lit alpha-blended colour, keeping transmittance (distant panes become mirror-like). Off by default until seen in game (the bench world has no ice or stained glass). |

## Files

| File | Role |
|---|---|
| `metal/src/main/resources/mcopt/shade/water.metal` | The whole shader module (include). Entry points: `shadeWaterSurface(ShadeWaterIn, ...)`, `shadeGlossy(...)`, `shadeSsr(...)`, `shadeWaterSprite`, `shadeWaterFlowDir`. |
| `metal/src/main/resources/mcopt/metal/msl/sodium_terrain.fs.metal` | (PolyForm Shield header kept) the translucent fragment's water branch under `SHADE_WATER`, glossy under `SHADE_GLOSSY`. |
| `metal/src/main/native/mcwater.m` | Copies, dummies, bindings (`mc_water_new/params/bind/capture`). |
| `metal/src/main/native/mcmetal.m` / `.h` | `mc_render_reopen` split out of `mc_render_resume`. |
| `metal/src/main/java/mcopt/metal/shade/water/ShadeWater.java` | Flags, MSL prelude (defines + water.metal), native state, per-frame params. Free of game types. |
| `.../shade/water/WaterFrame.java` | Game-typed per-frame part: water sprite uv rectangles (exact water detection on every face), surface height above the eye. |
| `.../shade/water/WaterNative.java` | FFM downcalls. |
| `OwnTerrain.drawTranslucent`, `MetalRenderPass.captureWater` | At most one capture per pass. Vanilla terrain triggers it through `setPipeline`. The reopen hook binds shade globals, water and lights once. Java restores the frontend bindings before the next pipeline. |
| `ShadeBindings.bind/rebind`, `ShadeFrameUpdater.update`, `ShadeMsl.terrain` | Bind the copies, feed the frame, assemble the translucent fragment with the module. |
| `tools/shade/validate.sh`, `ShadeMslDump.java` | Validates the translucent fragment with the module (opt-in glossy on) and without it (`shade_translucentnowater`). |

## Data contract (fragment stage, translucent terrain only)

| Slot | What |
|---|---|
| `texture(18)` `sceneCopy` `texture2d<half>` | Colour attachment 0 at the translucent switch (opaque scene: sky, terrain, entities, clouds if drawn before). Same format as the attachment: RGBA8 tone-mapped sRGB in M1, RGBA16F pre-exposed linear in M2 HDR. 1x1 dummy until the first capture. |
| `texture(19)` `depthCopy` `depth2d<float>` | Depth32Float reversed-Z at the same moment. |
| `texture(20)` `waterWaves` `texture2d<half>` | (m2) The baked wave field: RGBA16F 1024^2 + mips over a 64-block tile (slope xz, height, Laplacian). Dummy unless `state.w`. |
| `texture(21)` `waterCoarse` `texture2d<float>` | (m2) The SSR march's coarse depth: half-size R32F, nearest reversed-Z per 2x2 block, rendered after each copy. |
| `texture(32)` `waterGi` `texture2d<half>` | (path-traced GI only, function constant 43) The traced light that reached the riverbed: RG11B10F at the world target's size. |
| `texture(28)` `waterReflect` `texture2d<half>` | (path-traced GI only, function constant 44, preview `mcopt.shade.ptgi.test.reflections`) The traced flat-water mirror, RGBA16F, two GI trace grids stacked. Upper grid: `a < 0` the water surface's height relative to the eye, accepted when within 0.06 of the fragment's; `rgb >= 0` the mirrored terrain's radiance before exposure and Fresnel, `r = -1` sky, `r = -2` defer to SSR; `a = 0` no surface. Lower grid, for terrain hits: `r` the traced share (1, falling to 0 over the last 3 blocks before the traced volume's side) and `g` the hit's share of the way from the eye, t / (distance + t). The lookup is shifted by the ripples (the mirrored ray `rr` met t beyond the surface, whose image below the plane the flat mirror shows; at most 3% of the screen). Accepted terrain replaces the SSR hit in proportion to its traced share, accepted sky keeps the sky term, and a quad accepted on all four lanes at full share skips the SSR march. Encoding in `ptgi_water_reflections.metal`. |
| `buffer(19)` `ShadeResources` (m2 HDR variant) | `prevScene`: last frame's finished HDR world, the colour source of SSR hits and of the rendered sky in reflections. |
| `texture(44)` `waterWake` `texture2d<half>` | (WaterWake) the player's wake: RGBA16F 512^2 over 64 blocks (pressure, velocity, pressure gradient xz); only bound during simulation. |
| `buffer(23)` `ShadeWaterParams` (176 B, 192 B during simulation) | The fields are `still`, `flow`, `state`, `tune`, `swell`, `swell2`, `swell3`, `rhist`, `mirror`, `far`, `drift` and the optional `wake`. Read the scene and depth copies only when `state.x` is 1. |

Slot notes: textures 16/17 are M1's shadow map and sky LUT; M2's buffers 17/18/19 (ShadeLook, ShadeGpu, ShadeResources) do
not collide (buffer vs texture namespaces). Far terrain's own pipelines use buffers 22-28 but rebind shade (and with it
the water bindings, `ShadeBindings.rebind`) after drawing.

## Flags (system properties or `config/mcopt.properties`; all need `mcopt.shade=true`)

| Flag | Default | |
|---|---|---|
| `mcopt.shade.water` | true | The module. `false` = M1's still-water stand-in with byte-identical M1 shaders (validated as `shade_translucentnowater`). `mcopt.shade=false` stays upstream (nothing here runs: every hook tests `ShadeWater.ON`). |
| `mcopt.shade.ssr` | true | Screen-space reflections (false: sky + sun only). |
| `mcopt.shade.ssrQuad` | true | Quad-shared SSR (false: one ray per pixel). |
| `mcopt.shade.ssrSteps` | 24 | March steps (4-64) + 4 bisection steps; shared by the quad (6 per lane). |
| `mcopt.shade.ssrDist` | 512 | Max ray length (blocks). Screen-space march: longer costs nothing. |
| `mcopt.shade.waterWaves` | 1.0 | Wave strength (0 = mirror). |
| `mcopt.shade.water.wakeOn` | false | Player wake (opt-in, live). Its other keys (`wake`, `wakeSize`, `wakeSpeed`, `wakeLife`, `splash`) and `wakeCode` are in [WAKE.md](WAKE.md). |
| `mcopt.shade.caustics` | true | Caustics on the bottom. |
| `mcopt.shade.waterFoam` | true | Shoreline foam. |
| `mcopt.shade.waterReflect` | 1.0 | Artistic scale on Fresnel (0-2). |
| `mcopt.shade.water.swellGlowSky` | 1 | The sun's glow through the swell's crests (`mcopt.shade.water.swellGlow`) weighted by the water's sky light, as the sun on the terrain is. 0 = as before: the glow on any water that has the swell, a cave's pools under the sea included (see "The sun on water it does not reach"). Read every frame. |
| `mcopt.shade.water.lowSkyShadow` | 1 | Water with a little sky light (1 to 4) asks the shadow map before it draws the sun's glint, as the water in the open does (it was taken as lit: the sun's road on water 11 to 14 blocks in under a roof, looking down, with the sun behind the roof). 0 = as before. Read every frame. See "The sun on water it does not reach". |
| `mcopt.shade.glossy` | false | Glossy stained glass / ice / slime / honey (opt-in). |
| `mcopt.shade.ssrPrev` | true | (m2 HDR) Reflections read last frame's HDR world: SSR hit colours with clouds / translucents / LODs, and the rendered sky (sun disc, clouds, stars, DH LODs) where the reflected direction is on screen. |
| `mcopt.shade.waterBake` | true | (m2) Waves baked once per frame into a mipmapped texture (false: the 7 analytic waves per pixel). |
| `mcopt.shade.water.fogSky` | true | The underwater fog colour's floor of daylight (the deep sea's teal) only where the water over the eye has sky above it: none in a cave's pools. false = the floor everywhere, as before. Read every frame. See "Daylight in a cave's water". |
| `mcopt.shade.debug` | 0 | 7 (was 4 before the m2 merge; 4 is the base's log luminance) = footprint / flow / distance, 5 = SSR hit weight (r) / Fresnel (g), 6 = refracted path (r) / depth (g) / no floor (b). |
| `mcopt.shade.dev` bit 8 | | Pricing: water module off but the copy still taken (= copy cost). |
| `mcopt.shade.water.reflTop` | Ultra (`TIER >= 3`) | The reflections' panorama (what the view has shown) also stands in for mirrored rays that leave through the top of the screen, not only the sides. Defaults on Ultra (`+0.32 ms` on M4 Balanced 1440p over open water); live-overridable (`true`/`false`) on any preset. Read every frame. See "Reflections past the screen on Ultra" below. |
| `mcopt.shade.water.ssrBelow` | 32 | The water below mirrored in the surface, seen from under it: at most so many samples per pixel in its short search on screen (4 to 64). 0 = the exact march, as before. All presets; only with `mcopt.shade.water.ssrExact`. Read every frame. See "The surface seen from below: a short search". |
| `mcopt.shade.water.mirror` | 1 | The water below mirrored in the surface, seen from under it, read from a map of mirror images made once a frame: the short search's reflection without its two-pixel grain. 0 = the short search (`ssrBelow`; with that at 0, the exact march, this is off too). A surface at another height than the camera's water, and a current's sloped top, keep the search. Dev: 2 marks the map's parts, 3 to 6 price them (`ShadeWater.mirror`). Only with `mcopt.shade.water.ssrExact`. Read every frame. See "The surface seen from below: a mirror map". |
| `mcopt.shade.water.snell` | 1 | (issue #218) Snell's window, seen from under water: 1 = the real one (48.6 degrees, a mirror around it). Lower opens it, 0 = no total reflection. Read every frame. See "Snell's window opened". |
| `mcopt.shade.foreignSky` | true | (issue #216) With another mod's sky, the water shows that sky and the shader's clouds are not drawn. `false` = the shader's sky and clouds in the water, as before. Read every frame. See "Another mod's sky". |
| `mcopt.shade.water.cloudsBelow` | true | (issue #216) Minecraft's own clouds (Clouds: Minecraft) in Snell's window. `false` = none there, as before. Read every frame. Same section. |
| `mcopt.shade.water.prepass` | true | (issue #109) The water's depth before the translucent layer's colour: only the nearest water layer of a pixel is shaded. `false` = every layer, as before. See "Hidden water layers" below. |

## Performance (M4 10-core GPU, 3024x1964 native, mcbench perf scenes, GPU ms/frame, same-session A/B)

The perf "spin" scene looks over the bay from 33 blocks up: water is roughly half the screen (worst case for this
module). See the commit log and `bench-results/*-w5-*`, `*-w6-*` for the raw runs.

| Run | spin GPU ms | flight GPU ms | note |
|---|---|---|---|
| water off (`w5-off`) | 4.39 | 4.90 | M1 stand-in water |
| copy only (`w5-copy`, dev 8) | 5.23 | 5.95 | the pass split + blit of colour and depth: ~0.8 ms at native |
| per-pixel SSR, 16 steps (`w5-on`, `w5-on2`) | 8.3-8.9 | 7.0-7.8 | before optimisation |
| no SSR (`w5-nossr`) | 6.84 | 6.50 | SSR was ~1.8 ms |
| no caustics (`w5-nocaus`) | 8.32 | 7.28 | caustics were ~0.3-0.6 ms |
| quad SSR, 24 steps, Fresnel gate, caustic/wave early-outs (`w6-on`, `w6-on2`) | 6.85-6.94 | 6.39-6.43 | water off in the same session (`w6-off`): 4.28 / 4.84 |
| same, per-pixel SSR 16 steps (`w6-noquad`) | 7.64 | 6.64 | quad sharing saves ~0.8 ms |
| no waves, caustics or SSR (`w7-base`) | 5.34 | 5.59 | refraction, absorption, sky, glint, foam: ~0.1 ms over the copy |
| + waves (`w7-waves`) | 6.17 | 5.72 | the 7 analytic waves: ~0.8 ms (largest shader item) |
| everything (`w7-on`) | 6.96 | 6.43 | SSR + caustics: ~0.8 ms |
| + short-crested waves on all 7 (`w9-on`, `w9-on2`; `w9-off`, `w9-off2` = 4.21 / 4.20) | 7.23-7.44 | 6.54-6.79 | the crest sin cost ~0.4 ms; now applied to the 3 longest waves only (HEAD) |
| HEAD (`w10-on`, an "all" run with shots; `w10-off` = 4.13 / 4.72) | 8.37 | 8.73 | noisier session; see the note below |

Session-to-session spread: "water off" stays at 4.1-4.4 ms spin in every session, while "water on" with the same code
measured 6.85-6.94 (w6) and 7.2-7.4 (w9), and 8.4 in w10, with other agents' GPU work and builds running alongside.
Re-measure the HEAD in a quiet session before quoting one number. The attribution below comes from the same-session
matrices (w5, w7).

Cost split at native Retina in this worst-case view (~2.6 ms over water off): scene copy ~0.85, waves ~0.8, SSR
~0.5, caustics ~0.3, the rest ~0.1. Every item scales with the pixel count, so TAAU at 0.67x (0.45x pixels) brings it to
~1.2 ms. In that measurement Sodium triggered the copy (~0.85 ms native) on every switch to translucent terrain in a main pass.

## When the terrain renderer skips capture

`OwnTerrain` checks the current draw list. A meshing worker marks a section as dry only if all four UVs of each
translucent quad fit a known non-water sprite separated from both water rectangles. The mark belongs to one block atlas
upload. Water, currents, lake seams, unknown sprites, missing or remapped water rectangles and stale marks all keep
the copy. Glossy glass and the GI terrain variant also keep it, since glass can use the scene without water nearby.
If every listed section qualifies, the renderer skips the pass split, both blits, the reflection depth pyramid and the
water depth pre-pass. The translucent colour draw still runs.

## M2 integration (done, branch `m2`)

- HDR wiring exactly as planned below (steps 1-3, 5): `shadeLit2`, `exposure = ShadeGpu.exposure.x`, HDR scene copy in
  the attachment's format (RG11B10F by default), result through `shadeFogAir2` + `shadeFinish2`; the TIR fallback colour
  comes in as `ShadeWaterIn.fog` (`shadeLdrToHdr(fogColor, sl) / ex`, only computed under water).
- Step 4 + 6 done (`mcopt.shade.ssrPrev`): `shadeWaterHitColor` fetches SSR hit colours from `prevScene` (depth-copy point
  -> `invViewProj` -> `prevViewProj`, / `exposure.z`); `shadeWaterSkyRefl` reads the rendered sky in the reflected
  (calm-normal) direction where it is on screen and the depth copy holds sky or terrain beyond 160-320 blocks, faded into
  the LUT toward the screen edges. Clouds, the sun disc and aureole, stars and, with Distant Horizons, far LODs now
  mirror in open water.
- Wave bake done (`shade_water_bake_fs`, `mcopt.shade.waterBake`): the 7 waves on a 64-block lattice plus 7 off-axis
  extras (the two longest trains give part of their energy to them, which breaks up the diamond lattice in the glitter
  road), 1024^2 RGBA16F + mips, sampled with anisotropy. Caustics stay analytic.
- SSR: all of a lane's depth reads are issued before testing, against the half-size coarse depth (`shade_water_hz_fs`,
  rendered in `mc_water_capture` right after the blit); a crossing that only grazes the thickness limit fades instead of
  popping. ~0.6 ms saved at native in the bay view (same-session `wi4` vs `wi3`).
- Water fragments use M1's 4-tap tent shadow instead of PCSS (the shadow only gates glint and caustics).
- Numbers and shots: M2_STATUS.md (water section).

## Integration with the M2 HDR base (branch `m2`) — the plan, kept for reference

1. **Merge conflicts to expect:** `MetalRenderPass.java` (keep the capture in `setPipeline` + `restoreAfterReopen`; it
   must run on the redirected HDR pass, which it does since it acts on the open encoder's attachments),
   `ShadeBindings.java` (keep `if (ShadeWater.ON) ShadeWater.bind(ctx, enc)` in `bind` and `rebind`),
   `ShadeFrameUpdater.java` (keep `WaterFrame.update` before `f.pack`), `sodium_terrain.fs.metal` (m2 renamed `shadeLit`
   -> `shadeLit2(..., sl)`, `shadeFogAir2`, `shadeFinish2(..., ex)` and added `ShadeLook sl [[buffer(17)]]`,
   `ShadeGpu sg [[buffer(18)]]`), `ShadeMsl.java` (`terrain(source, water)` must also prepend shade_look/shade_m2 like
   m2's `prelude()`; ShadeWater.prelude goes last, after shade_m2.metal), `validate.sh`.
2. **In the translucent fragment's water branch:** `wi.lit = shadeLit2(half3(1.0h), up, ..., sf, sl)`;
   `wi.exposure = ex` (m2's pre-exposure, `sg.exposure.x`) instead of `sf.time.z`; the debug-4 line likewise. The
   result `radiance` then goes through `shadeFogAir2` + `shadeFinish2` like every other texel (the module stays in linear
   radiance, before exposure; it never tonemaps). Same for `shadeGlossy(..., ex, ...)`.
3. **HDR scene copy:** with `MCOPT_HDR` defined (m2 defines it for HDR variants) `shadeWaterSceneRadiance` reads the copy
   as pre-exposed linear radiance divided by the exposure; mcwater.m already allocates copies in the attachment's format
   (RGBA16F). Without HDR it undoes M1's tone curve. Fog colour (display-referred) always goes through
   `shadeWaterDisplayRadiance`; under the Filmic tonemap that inverse is approximate (only used for the TIR fallback).
4. **SSR source:** the bible wants SSR to sample last frame's TAA output (`ShadeResources.prevScene`, slot 1 of m2's
   argument buffer, reprojected with `prevViewProjNoJitter`, exposure ratio `sg.exposure.x / exposure.z`) so reflections
   include clouds, VL, translucents and fog. Today SSR samples this frame's scene copy (no translucents, no post VL).
   Switch inside `shadeSsr` where it samples `scene` (one line); the hit search keeps using the depth copy.
5. **Bloom/exposure:** the glint is clamped (60x sun colour) so bloom gets a strong but finite highlight; metering sees
   water like any other pixel.
6. **Clouds:** if M2 draws clouds after translucent terrain (vanilla order), sky reflections have no clouds. Cheap fix in
   the HDR base: sample `prevScene` at the SSR miss direction's screen position when it lies on screen and is sky.

## Integration with TAAU / dynamic resolution (branch `m2-taau`)

1. Define `SHADE_WATER_SUBRECT` in `ShadeWater.prelude()` once `ShadeFrame.screen` exists (m2-taau adds `float4 screen`
   = live render size): every NDC -> pixel mapping and uv in the module goes through `shadeWaterRenderSize`, so SSR and
   refraction stay inside the live sub-rect of the fixed-size targets and never read stale texels outside it.
2. The copies are allocated at the attachment size (the fixed maximum): no reallocation when the scale changes. Copy only
   the live sub-rect: in `mc_water_capture` use `copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:` with
   (0, 0, render size) — saves bandwidth at lower scales (the copy is ~0.8 ms at native).
3. Temporal: pass the frame index to `shadeNoise` in `shadeSsr` (jitter per frame, TAA integrates more SSR steps) and
   write `reactive = 0.25` for water if the TAA has a reactive mask (animated normals).
4. Jitter lives in the projection matrix (`f.viewProj`, `f.proj`): SSR and refraction use the jittered matrices
   consistently, nothing else to do.

## Integration with far terrain (Distant Horizons, FT2)

1. **Scene distance:** all depth reads go through `shadeWaterSceneW` (one function). With DH, make it read the merged
   min(MC, DH) view-depth image (far-terrain-plan 3.2-2) and the module's SSR, refraction depth, absorption and foam all
   see LOD terrain (far shores reflect at sunset).
2. **LOD water:** water.metal is a plain include: DH's transparent override (material 12) can fill a `ShadeWaterIn`
   and call `shadeWaterSurface` with `SHADE_SSR` undefined (env + glint only, R9), absorption from DH opaque depth. Build
   that variant without `SHADE_SSR` (or pass `wp.state.x = 0` so no copy is read).

## Screenshots

`bench-results/*-w4*/screenshots`, `*-w6-on`, `*-w8-on` and `*-w10-on/screenshots` (`water_sunset`, `water_shore_noon`, `water_shore_evening`,
`water_shallows`, `water_underwater_up`, plus the standard `sunset_water`). The opt-in water scenes are in mcbench
(`-Dmcbench.water=true`, see HARNESS.md step 8b).

## Hidden water layers: the depth pre-pass (issue #109, 2026-12-09)

Among waterfalls (a lush cave, several falls one behind the other) a frame took 21 ms on the GPU, 17 of them in the
translucent layer. The module draws its water with alpha 1 (what is behind it comes from the scene copy), but in the
blended translucent layer: far to near with the depth test passing, so every water layer on a pixel (a fall's near
face, its far side's inner face, each fall behind it) was shaded in full, the reflection's exact march included, and
then overwritten by the next. Only the nearest shows.

`mcopt.shade.water.prepass` (true, read every frame): the translucent layer's draws are issued once more before their
colour, as a depth pre-pass (`OwnFrag.K_WPRE`, mcown.m `OWN_K_WPRE`, kind bit 10). Its stage `shade_own_wpre_fs`
(terrain_own.metal) writes no colour, keeps the fragments `shade_own_fs` draws as the module's water and drops the rest.
The colour draws then find the nearest water's depth in place and shade that layer alone; whatever is behind it fails the
depth test, other translucents included (the water overwrote them as well). Same vertex stage and draw frame as the colour
draws, with `[[position, invariant]]` on `VOut.pos` (`own/terrain.metal` under `MCOPT_SHADE`) and `preserveInvariance = YES`
(`mcown.m`, `owncheck.m`), so the depths stay equal bit for bit under fast math and the depth test stays GreaterEqual.

- `[[position, invariant]]` + `preserveInvariance` is required (issue #149 / PR #147, diagnosed by `@HuthLiam` and fixed in
  `4239a904`): `shade_own_wpre_fs` does not read all vertex outputs that `shade_own_fs` reads (for example `flowNormal`), and
  under `MTLMathModeFast` Metal specializes `own_vs` per fragment stage; without position invariance, dead-stripping an unused
  varying can shift `pos` by 1 ULP and make whole 32-px tiles fail `GreaterEqual`, leaving see-through flickering water. Keeping
  position invariant fixes this for any future vertex output and also supports depth-`EQUAL` pre-passes (such as cutout).
- `shade_own_wpre_fs` has to follow `shade_own_fs`: a fragment it keeps that `shade_own_fs` blends or drops would hide what
  is behind it. Today: `waterFull`, and not the unlit Nether / End path nor the flat-light switch.
- Not issued with `mcopt.shade.water.far` (that stage blends) nor with `mcopt.shade.water.reflHist` (its history write is a
  side effect: the GPU runs the colour stage whatever the depth test says, so nothing would be spared).
- `tools/shade/own/check.sh` links the stage into its pipelines for every translucent variant. In game a pipeline that
  can't be made is said once on stderr and the layer drawn without the pre-pass.

M1 Max, 1353x720 (50 % of 1440p), preset Balanced, GPU ms per frame, 10 s phases alternated in one run (`-Dmcbench.ab`)
at the issue's seed and position, noon:

| | pre-pass off (as before) | on |
|---|---|---|
| defaults (three alternations) | 21.48 / 21.04 / 21.32 (47 fps) | 6.94 / 6.98 / 7.00 (144 fps) |
| Swell off | 20.86 | 6.84 |
| Scene Reflection off (`mcopt.shade.user.ssr=false`) | 8.60 | 5.27 |
| Scene Reflection off, Swell off | 8.26 | 5.15 |
| Reflection 0 % (`mcopt.shade.waterReflect=0`) | 7.44 | 4.96 |
| Reflection 0 %, Swell off | 7.36 | 4.86 |
| one layer only: a lake at eye level (three alternations) | 7.93 / 7.89 / 7.91 | 7.92 / 7.90 / 7.90 |
| the lake from a hill / from under its surface (medians of three) | 9.42 / 7.34 | 9.41 / 7.36 |

Where the time was (a diagnostic build that can skip or repeat the layer's colour draws, same pose): no translucent layer
4.32 ms; the pre-pass alone +0.03; the nearest water layer +2.7, of it the march 1.8; every layer +17.1, i.e. 14.4 ms on
water that never shows, 11 of them the march. The colour draws issued twice cost +2.7 with the pre-pass and +5.9 without,
though the same fragments pass the depth test the second time (the nearest layer's): a layer costs more after a stack of
blended layers than alone on this GPU, so a redraw underestimates what the pre-pass saves (the first estimate was 9 ms).
Not looked into further.

The picture is the same:
- a diagnostic build colouring the water by its march: the same water pixels drawn (25.67 % of the screen) and marching
  (8.86 %) with the pre-pass off and on, the two masks as far apart as two shots of one variant, the shares of pixels by
  intervals opened and by hit / miss equal to 0.1 point;
- the water clock frozen (`mcopt.shade.waterTime`), the clouds frozen, both variants held at 40 fps, three shots each
  in the order off on on off off on, at the issue's pose, a second one in the cave and the hill: 4, 0 and 0 pixels of
  3.9 million differ between the variants where each variant's own shots agree (within 2 levels, more than 8 apart).
  The nine other ways of splitting the six shots in two groups give 0 to 54; summed over the three poses the true split
  has 4, the others 1 to 64. The mean difference between the variants (0.9 level) is that between two shots of one;
- the same six shots, the leaves held still as well (`mcopt.shade.foliage.leaves=0`, `.plants=0`), of stained glass in
  front of and behind water and two built falls, an ice floe and glass standing in the lake, from three sides: 1, 8 and
  0 pixels (the other splits 0 to 8; summed 9, the others 1 to 15), every one a gap between a tree's leaves, none on the
  water, the glass, the ice or the falls;
- what such a comparison must hold still. Without the frame cap the lava's fine grain differs in the blue channel
  between 46 and 144 fps (its animation under the temporal filter). Shots taken off, on, off, on fall in step with the
  leaves' sway; and even out of step, with the leaves moving the lake's three views gave 54, 67 and 35 pixels to the true
  split (the others up to 59), all of them on foliage and its reflection.

Left as it is: on a fall's side faces the march runs near its worst case (seen from above the mirrored ray is clamped to
the horizon, the falls' ripples scatter the quad's four rays; 17 % of the marching pixels spend the 32 intervals, 80 % of
those find nothing). With only the nearest layer marching that is 0.9 ms here (diagnostic variants on top of the
pre-pass: no march on side faces 6.97 -> 6.03, none for the rays the clamp bent 6.2, the side faces' budget back to 8,
which d3aa5e0 raised against the pale strip beside near things, 6.6), and each of those changes the look.

## Daylight in a cave's water (2026-12-10)

Reported in game: in a dark cave by day, with the eye under a pool's water, the whole view turned a bright teal, as if
the sun lit the water; with the eye above the same water the cave stayed dark.

The colour is the underwater fog's (`ShadeFrameUpdater.waterFog`, through `ShadeFogMixin`: the fog and clear colour under
water, and `ShadeWaterIn.fog`, which the surface seen from below mirrors). It is the sun's and the sky's light scattered
in the water, darker with depth, and the depth is read from the sky light at the eye, with a floor of 15 % of daylight at
sky light 0: the deep sea's teal, 15 blocks down and more. A cave's pool has sky light 0 too, so it got the same floor,
and through a cave's exposure that read as daylight in every pixel (the walls, the surface from below, the mobs).

Found with throwaway switches in one run (noon, a sealed stone box with a pool, built in the sky; eye 2.8 under the
surface): the light shafts under water off, or the fog's reach (`user.underwaterView`) at 0.25 or 4, change nothing; the
fog colour forced to black makes the frame as dark as with the eye above the water; the sky seen through Snell's window
off changes nothing (the window shows the cave's ceiling from the copy).

Fix, `mcopt.shade.water.fogSky` (true, live): the floor is times the openness of the water to the sky,
max(sky light at the eye, the sky light just above the water's column over the eye) / 15, on the same curve as the eye's
term (x / (4 - 3x)). In the Overworld, `ShadeFrameUpdater.skyAboveWater` follows `FluidTags.WATER` from the submerged
eye to the first non-water block and reads its sky light. A column of water through `level.getMaxY()` counts as open
sky (15). This distinguishes deep flooded caves from the open sea. The scan runs only when fog or volumetric light
uses it. Both share `ShadeFrame.waterSkyLight`, cached for the same level, eye block and game tick.

Measured in game on 619ae93 with this change, M1 Max, the mod's default settings (preset Balanced), vanilla textures,
window 1920x1022 (frame 3840x2044), the key switched between shots of one run (`-Dmcbench.variantShots`, three shots per
setting, the places built by `variantSetup` and removed after). Mean sRGB of the frame; a pixel differs when a channel is
more than 2 levels apart:

| Place (noon) | false | true | pixels that differ, false vs true (of 7,848,960) | same setting, shot to shot |
|---|---|---|---|---|
| Sealed box, eye 2.8 under the surface | 26.1 35.3 37.1 | 6.0 6.9 7.8 | all, in each of the three pairs | up to 437,250 |
| The same box, eye above its water | 7.8 8.1 9.2 | 7.8 8.1 9.2 | 0, 0, 0 | up to 1 |
| Pool open to the sky, 31 deep, eye 27.8 down (sky light 0 there) | 26.4 35.2 36.9 | 26.4 35.2 36.9 | 11, 8, 19 | up to 21 |
| The same pool, eye 1.8 under the surface | red 57.5-71.9 by shot | red 63.6-70.6 | (the surface's animation moves 5.0-7.8 M pixels shot to shot) | |

Under the sealed box's water the frame is now about as dark as the cave seen from above its water. The CPU cost of
scanning a column on a cache miss has yet to be measured.

In a natural cave the light shafts under water lit the pool as well (the box's roof is in the shadow map, the rock over a
cave's pool may not be): `mcopt.shade.vl.waterSky` gates them on the same sky light (VL.md, "Under water in a cave's pool").

## Reflections past the screen on Ultra (2026-12-16)

Looking down at the water beside a shore on Ultra, the bank and the trees were missing from the reflection near the screen's
edges, along a line that swept over the water as the view tilted or turned. Three parts, all in `water.metal`:

- **The panorama's hits were dropped below the eye.** `shadeWaterPano` refuses a hit under `yFloor` (the water the ray starts
  from), and `shadeSsrResolve` defaults it to 0, which is the eye's height in camera-relative space. Only the quad path with
  `SHADE_SSRH_OWN` passed it. Ultra traces a ray per pixel (`ssrQuad` false) and took the default, so shores and trees lower
  than the eye never came back from the panorama. Both other calls pass `yFloor` now. Any new call has to.
- **Rays through the top** did not ask the panorama at all. When the view tilts down, what stands on the shore leaves the screen
  there (`mcopt.shade.water.reflTop`, default on Ultra; on Balanced 1440p AC M4 it adds `+0.32 ms/f` over open water so lower presets keep it opt-in live).
- **A thin dotted line** along the border of what the view has shown became visible with the first part fixed: the distance was
  sampled linearly, and between a texel never seen (0) and the sky (60000) it passes through every distance, so the ray hit
  nothing there. Distances are read one texel at a time; the colour stays linear where the texels around hold the same thing.

What the view has not shown yet still mirrors as the sky.

## The surface seen from below: a short search (2026-12-25)

From a sea floor in kelp, looking up, half of the frame was the mirrored water below. The exact march (`shadeSsrTraceQuadOwn`) opens
up to 32 intervals of 16 pixels, and in kelp nearly every interval holds something, so every pixel spent all of them. Priced on a
test build at 0.8 of the render scale: the search took about 13 of the reflection's 15 ms, the colour of its hits 2.

`shadeSsrBelow` (water.metal) replaces it for the camera under water only, on every preset (Ultra's march per pixel too). The quad
shares 4 n samples of the depth copy along its mean ray (n = `mcopt.shade.water.ssrBelow`, fewer where the ray is short on screen: one
every 4 pixels on average), then each pixel looks for the crossing on its own ray (`shadeSsrBelowHit`). The ray is short (28 blocks, as
before), which is what makes a fixed number of samples enough; the march from above is not touched.

What it needed to look like the march:

- **A fixed offset per quad.** One per frame made the hits blink: 11 times the pixels changing from frame to frame.
- **The colour of a silhouette from the hit's own texel**, since a filtered read mixed the water behind into the kelp (teal kelp); but
  **on one surface the crossing's place between the two reads and a filtered colour**, as the march does. With the texel alone a thin
  bright ledge mirrored as a fine comb that flickered, twice the march's flicker over a stone slope.
- **The small-thing test** (`shadeSsrhSmall`, from the march). Without it the drifting particles are mirrored as dotted streaks.
- **Going on.** A pixel whose own ray does not have the quad's crossing, or only passed behind the thing, walks on along its ray (up to
  24 growing steps) instead of giving up.
- **The second half in a call** (`SHADE_COLD`): inline it cost 0.4 to 1.4 ms more in the three views from below (separate launches).

GPU ms per frame, M1 Max, 3840x2036 native, Distant Horizons, still camera, ticks frozen, 3 s phases, two of each in a run
(`main` in a run of its own):

| | `main` | `ssrBelow` 0 | `ssrBelow` 32 | Ultra, 0 | Ultra, 32 |
|---|---|---|---|---|---|
| sea floor in kelp, looking up | 52.5 / 53.0 | 52.7 / 52.7 | 33.1 / 32.9 | 80.2 / 78.4 | 38.0 / 38.2 |
| stone slope | 36.4 / 36.1 | 36.4 / 36.3 | 30.5 / 30.5 | 43.3 / 43.5 | 35.7 / 35.8 |
| close under the surface, open sea | 26.8 / 26.9 | 27.2 / 26.9 | 28.2 / 27.9 | 33.9 / 34.1 | 33.3 / 33.1 |
| the sea from above | 42.1 / 42.1 | 42.3 / 42.6 | 42.0 / 42.4 | | |

Close under the surface in open water, where the march finds its intervals empty at once, the fixed samples cost 1 ms (not on Ultra).

Flicker, pixels changing by more than 8 levels from one recorded frame to the next (mean, of 7.8 million; the march twice, the search
once): the stone slope 840 / 833 -> 609, the kelp 99 / 101 -> 198. Take the mean: the recording repeats frames, and the median jumps
between 0 and 1000 with their share. The picture: a mean difference of 0.7 to 1.3 levels of 255 against the march. Far thin kelp is a
little weaker, greener and speckled at its rims, and a mirrored ledge a few pixels high keeps some of the comb, visible at 100 %.

Tried instead, on the march: a budget of 8 or 16 intervals, or a ray of 14 blocks. Both lose part of the mirrored kelp.

## The surface seen from below: a mirror map (2026-12-26)

The short search has a grain of its own: a quad shares the samples and their offset, so mirrored kelp and ledges come out chequered two
pixels wide (visible at 100 %), where the march has bars and dots. `mcopt.shade.water.mirror` (on; 0 = the search) draws the same
reflection without either, at about the search's price.

Seen from below, still water is a plane at one height (`ShadeWaterParams.state.y`), and what it mirrors is what the picture already
shows under it. Once a frame, after the copy, a compute pass (`shade_water_mirror`, dispatched in `mc_water_capture`) takes every pixel of
the depth copy under the plane, mirrors its point in the plane and writes its view depth where that image falls on screen, keeping the
nearest per pixel (an atomic min on a buffer of words) with the nearest per 8 x 8 and per 128 x 128 pixels beside it;
`shade_water_mirror_close` closes the one-pixel holes. The water's fragment (`shadeWaterMirror`, a cold call) follows its reflected ray,
mirrored, across that map: on flat water that is the view ray itself, one pixel; a wave's tilt makes it a walk of up to 96, stretches of
8 skipped where the cells hold nothing, stretches of 128 pixels where the four 128-cells around them hold nothing (past 96 pixels
the steps are longer than a pixel). The image met is unprojected,
mirrored back, and its colour read where the scene copy shows the thing itself. At 3840x2036 the map is 31 MB.

What it needed to look like the march:

- **Thickness.** A map holds surfaces; the march and the search take whatever lies within a thickness behind one. So behind each upper
  edge of a thing a wall of images is written: the points behind the edge's pixel along its view ray, as deep as the search's thickness
  (up to 192 pixels). A small thing (`shadeSsrhSmall`) gets none.
- **Joined pixels.** On a surface seen at a grazing angle the images of two adjacent pixels lie tens of pixels apart. The stretch
  between them is filled (up to 48 pixels) where the two are one surface, or lie in one plane with a third. In the offline bench a
  stone slope's missed pixels went from 1.33 % to 0.42 %.
- **The picture's edge.** A reflected ray that leaves the picture through a side or the top (the top corners) would mirror what the
  picture does not show, so the map is empty there; the search goes on against the edge's pixels, stretched outward. The fragment does
  that itself (`shadeMirrorEdge`): every pixel of the edge's column the ray passes, with the search's thickness rule. The second kernel
  writes that column's nearest and furthest depth per 16 pixels and its nearest per 128, so the walk skips what the ray cannot meet;
  it looks into at most 16 of the 16s (kelp along the edge: 33.1 ms so, 33.8 without the limit, the picture the same to 0.02 % of
  its pixels; 30.5 with nothing past the edge, which leaves the corners without a reflection).
- **Where on the edge the colour is read.** A few pixels of that column are drawn out over hundreds of the reflection's, so the place
  shows: on one surface, where the ray passes the line between the depths of the two pixels around the crossing (as the search puts a
  hit between its two reads); at a silhouette, the met pixel's centre.

Tried and dropped, with what was measured (the stone slope's top right corner, which mirrors a lit ledge a dozen pixels high in the
picture's last column; "changing" = by more than 8 levels from one game frame to the next, still camera, in the top right block of an
8 x 4 grid; the march 0.48 % of its pixels, the search 0.22 %, the map as it is 0.44 %):

- The edge's column written into the map as sheets past the sides and the top: 3.3 % changing. A sheet stretched from one row of
  pixels moves by many pixels when the frame's jitter moves that row's depth.
- The search called after the map found nothing, whole or only for the ray's part past the edge: the right picture, but a second call
  in the fragment function costs 1.3 to 1.8 ms wherever the surface shows, taken or not, and 2.4 to 3.3 ms more in the corners.
- 12 samples along the ray past the edge, or one row in three: stripes over a flight of steps, whose rows are met and missed in turn.
- The colour at the met pixel's centre always: 0.79 % changing, a quarter of them by more than 32, and a seam two pixels high between
  two lit faces drawn as a thin dark line around every patch of their reflection. At the place within the pixel where the ray's depth
  reaches the pixel's (the pixel's border for a thing met from behind): no lines, 1.42 % changing, whole patches together. A filter
  of 3 pixels either way on top of that: 2.29 %. The mean of 5 pixels along the edge: dim, banded patches. Their median: kelp's
  leaves go with the seam (the right 5 % of the kelp picture 0.99 from the march's, against 0.73).
- The search's other rule past the edge, a thing met only where the ray goes from in front to behind: kelp then needs far more rows
  than the 16 x 16, its reflections cut short (2.2 from the march's).

GPU ms per frame, M1 Max, 3840x2036 native, Distant Horizons, still camera, ticks frozen, 4 s phases, three of each alternated in a
run (medians):

| | no reflection | `ssrBelow` 0 | `mirror` 0 | `mirror` 1 |
|---|---|---|---|---|
| sea floor in kelp, looking up | 21.5 | 53.5 | 33.1 | 33.2 |
| stone slope | 20.6 | 36.3 | 30.5 | 29.0 |
| close under the surface, open sea | 20.6 | 27.3 | 28.2 | 26.3 |
| a slope, looking 60 degrees up | 16.5 | 22.7 | 22.0 | 21.3 |
| close under the surface in kelp | | 30.6 | 28.9 | 27.0 |
| close under the surface beside a slope, grazing | | 28.5 | 30.2 | 29.3 |

With the key at 0 the build is 0.3 to 0.4 ms slower under water than one without this code (the cold call's place in the fragment
function): kelp 32.93 / 32.92 against 32.58 / 32.54, close under the surface 27.97 / 28.02 against 27.71 / 27.68, the two jars in
mirrored order. From above the surface nothing: 41.64 / 41.83 against 41.70 / 41.78.

Flicker, the share of the picture's pixels changing by more than 8 levels from one game frame to the next (march / search / map):
the stone slope 0.023 / 0.014 / 0.035 %, the kelp 0.006 / 0.005 / 0.018 %. On three camera moves (swim, turn, rise; a common time
grid) the mean change is 4.65 / 4.71 / 4.83, 10.30 / 10.38 / 10.62 and 5.39 / 5.44 / 5.64.

The picture against the march's, mean difference in levels of 255 and the share of pixels differing by more than 16 (two shots of
the march itself: 0.7 to 0.8, under 0.01 %), search then map: the stone slope 0.97, 0.34 % / 1.07, 0.39 %; the kelp 0.89, 0.24 % /
1.13, 0.16 %; looking 60 degrees up 0.75, 0.02 % / 0.68, 0.03 %; close under the surface 0.92, 0.45 % / 0.91, 0.32 %.

Close under the surface beside a slope, at a grazing view, a mirrored edge comes out in steps a pixel high and a few pixels from
the march's place (the picture against the march's there: 1.55, of its pixels 0.39 % differing by more than 48 in a channel; the
search 0.64, 0.06 %): every pixel of the reflection that meets one pixel of the map shows that pixel's one place. Tried: the ray's
own point where it passes the line between the images under two steps, as the search places a hit. The steps went, dark streaks
came across mirrored faces (2.54, 1.36 %; kelp from below 0.66 % against 0.05 %), so the map's own pixel stayed.

Limits: the map holds one image per pixel, the nearest; it is made for the height of the water the camera is in, so a surface at
another height, and a current's sloped top, keep the search (the fragment compares its own height); inside the picture, thin lines
along mirrored stone edges shimmer more than the march's (one block of the slope picture 0.32 % changing against 0.09 %, a few
hundred pixels, measured on an earlier build of the map).

Metal's API and shader validation (`MTL_DEBUG_LAYER=1`, `MTL_SHADER_VALIDATION=1`) at four under-water poses: nothing from the two
kernels or the fragment's reads of the map; the only lines are issue #206's (colour attachment 2 without a texture).

## Stars in the water (2026-12-19, reworked 2026-12-21)

The water mirrors last frame's image of the sky, stars included, at full strength: a calm lake at night showed every star as
bright as the sky above it, and the far sea (Distant Horizons) showed them as round blobs, larger and whiter than the near
water's (seen in game 2026-12-19). A real lake reflects a few per cent of a star's light and its ripples break the point up.
The rippled mirror also made each star a handful of dots, one per facet, that rode the waves across the screen while the
camera walked (measured 8 to 33 pixels a frame at a walk), and the TAA, which reprojects the water with its surface, drew a
trail behind each.

Keys (all live; with `starRefl` at its default 100 the water is compiled without the code below and the picture is main's):

- `mcopt.shade.water.starRefl` (percent, default 100 = as released): the stars' share of the mirrored sky. 25 is the look
  chosen in game: the stars stay visible on calm water without matching the sky above.
- `.starReflSoft` (default on, used only below 100): the waves spread each star, keep / (1 + (|rs - rr| / 0.06)^2).
- `.starReflFixed` (default on, used only below 100): the rippled mirror's stars are taken out entirely and each star is put
  back once, where a flat mirror shows it (the face's own reflection direction), after the water's two temporal blends.
  It stays where the sky is while the camera walks: trail 0 px between frames, against 8 to 33 before.
- `mcopt.shade.taa.waterStars` (default 1, used only below starRefl 100, at night in the overworld): where a bright point
  sits on a water top, the TAA also reads the history where a point at infinity was, as for the sky, and keeps the one nearer
  this frame. The water is known by its height: a source's top lies 8/9 up its block, found on the nearest depth sample's own
  ray (the scene's alpha has no code left for it); on Distant Horizons' sea, by the LOD's height at y 63. It rides in
  TaaParams `leafCam.w` as + 16 (`taa.metal taaLeafW` / `taaWaterStars`), so the leaves keep the rest. 2 = by day too, only
  to time it.

How a star is found, in steps that each run only for the pixels the one before lets through:

1. the caller compares the mirrored pixel with `shadeStarGate`: 1.3 times the plain sky's brightest colour this frame, packed
   by `ShadeFrame.pack` in `horizon[7].w` (found in the shader from the uniforms, by every pixel, it cost 0.04 ms on a lake at
   4K). Most of a night sky stops here.
2. a point: brighter by 1.15 than last frame's image 4 px to either side (a cloud's lit edge, the moon's glow and land are
   not).
3. the catalogue: `shade_m2.metal shadeStarsSeen` draws the sky's own stars toward that direction, so only stars are cut, not
   a lit window on far land or a spark.

Written as one inlined function, the compiler flattened the three steps and every mirrored sky pixel paid both reads and the
catalogue: 0.27 ms on a lake at 4K, against 0.04 ms as separate `noinline` steps. The far sea makes all its star calls through
one `noinline` function (`dh_terrain.fs.metal dhWaterStar`): a second call site slowed every far pixel by 0.19 ms, star or
not, though one pixel in a thousand took it. The flat star is not read where the water returns under 1.25 % of a star
(Fresnel times the percent; looking down into the water), and on the far sea only past twice the gate (the star's core).

**The code is compiled in only while there are stars to dim** (`SHADE_WATER_STARS`, 2026-12-23): `starRefl` below 100, in the
Overworld, the sun a little under the height where the stars come out (`ShadeWater.starsNow`). The chunks' water has a variant
for it (`ShadeMsl.WATER_STARS`, stage key bit 17), Distant Horizons' sea a second pipeline (`ShadeDh.STARS`, a tag in the colour
format, `MetalPipeline.background`). Both are built in the background, the chunks' night variants ahead of time when `starRefl`
is below 100; until one is ready the water mirrors the stars as released. As first published a uniform skipped the code in
every variant, by day too.

Cost, M1 Max, output 3840x2036 at render 75 %, Distant Horizons, AO High, still camera, frame interval in ms, the mean of two
6 s phases a value (equal phases within 0.03 of each other), `main` timed before and after (the lake once):

| | `main` | first version, starRefl 100 / 25 | now, 100 / 25 |
|---|---|---|---|
| lake, night | 22.23 | not timed | 22.22 / 22.89 |
| open sea, night | 25.91 / 25.96 | 27.36 / 27.71 | 26.01 / 27.74 |
| open sea, noon | 26.90 / 27.00 | 28.56 / 28.62 | 27.08 / 27.09 |
| under trees, noon | 17.89 / 17.88 | 18.31 / 18.32 | 18.00 / 18.01 |

So the default costs 0.1 ms or less (the TAA's rule is still skipped by a uniform). Below 100 the stars cost 0.67 ms on a lake
and 1.73 ms over the open sea, at night only. Over the sea about 1.3 of it is in Distant Horizons' stage, and most of that is
paid for having the code there, not for the stars it finds: the first version paid 1.1 there by day too.

The steps alone, timed in the first version with the key switched in one run, night, alternated, 8 rounds. Both phases had the
code in the shader, so these leave out what having it costs, and were once given here as the whole cost:

| Scene | Cost |
|---|---|
| lake (water about half the picture) | +0.109 ms |
| far-sea panorama (Distant Horizons' sea to the horizon) | +0.316 ms (near water about 0.11, the far sea's read about 0.06, the rest star pixels entering the call) |
| the TAA rule alone, forced by day over a turning camera | +0.049 ms, +0.077 with the far sea |

Not done: Distant Horizons lakes above sea level (the TAA's LOD rule takes the sea at y 63). The walk at night was not timed
directly (the moving bench scenes are at noon). Any small bright point missing from the depth the water reads can still be
taken for a star where it matches the catalogue's position.
The gate is one value for the whole sky (1.3 times its brightest colour): a faint star over a zenith much darker than a
moonlit horizon is not looked at and keeps its full share. The steps run at night only (the share is 1 by day), and not in
the water variants whose sky reflection leaves out the on-screen sky (Fast, the far band). In the TAA rule the history at
infinity replaces a point's only when brighter by a quarter, so a torch's or the moon's glint on a ripple keeps its own.
A TAA change that read the history at infinity for every bright point (`taa.pointSky`, tried 2026-12-19) removed the trails
but could not tell water from land: it dropped the LOD holds on Distant Horizons' terraces and their flicker (#127) came back
(seen in game 2026-12-20). The water-top test above is what it lacked.

## Known issues / next

- (fixed on m2) Clouds in sky reflections and water reflecting water/glass: via `prevScene` (`ssrPrev`). The hit search
  still uses the opaque depth copy, so a translucent surface is only mirrored where something opaque is behind it.
- Distant water still shows a faint diamond pattern around the glint at sunset (less with the baked extra waves).
- The TIR region from below is the fog colour rippled (SSR into the underwater scene when it hits).
- Glossy translucents untested in game (no ice/stained glass in the bench world) -> opt-in.
- (done on m2: `mcopt.shade.waterBake`) **Bake the waves.** The analytic waves are the biggest shader item (~0.8 ms native worst case). Bake
  them once per frame into a tileable, mipmapped RGBA16F slope texture (e.g. 512² over a 32-block tile: long set in RG,
  a short set with an 8-block period in BA; wave vectors on the tile lattice; render it like the sky LUT in
  `mc_shade_lut_render`, then `generateMipmaps`), and sample it twice (scale/rotation offset octaves, anisotropic
  filtering) in the fragment. Expected ~0.6 ms saved at native plus less shimmer at distance (mips instead of the
  footprint LOD); the bake can afford 12+ waves. Bible E14 describes the same idea (FFT bake). Needs a texture slot:
  textures 17-19 are taken in this pass (sky LUT, copies), so either texture(20) (free in the Sodium terrain pipelines;
  far terrain's own pipelines use 20/21 but rebind shade afterwards) or an entry in M2's ShadeResources argument buffer.
- Short-crested waves reduce, but don't fully remove, a diagonal regularity in the distant glitter road.
- SSR is dithered per 2x2 quad without TAA: hit/miss edges of thin things (leaves) look speckled at 100 % zoom; temporal
  jitter under TAAU will resolve it (see TAAU step 3).

## M2 review changes (2026-10-07)

- `prevScene` is used only when `ShadeLook.ssr.x == 1` (it holds a finished frame); the first frame and the frame after
  an HDR or TAA reallocation use the scene copy and the LUT.
- Reflections read from `prevScene` get the final pass's height haze (`shadeWaterHazed`): SSR hits and the rendered sky at
  non-sky pixels by their reconstructed position; cloud pixels (absent from the opaque depth copy) by the distance to the
  cloud layer, weighted by how much the sample differs from the plain sky. Clouds now mirror as light clouds, not dark
  slabs; pixels above y 150 count as sky in the rendered-sky weight.
- The LUT sky in the reflection follows a calmer direction (60 % toward the SSR direction): no milky aureole veil on
  evening ripples; the glint carries the sun's sparkle.
- Foam: sparse patches (two-octave scrolling value noise, wave crests), only over up-facing floors (from the depth copy),
  within ~28 blocks, mix 0.3 of lit x 0.5: no white contour along every shore, no lilac band on submerged walls.
- Snell's window: a tight sun glare (exp((ct - 1) 400) x 0.35).
- Wave bake 512^2 for performance/balanced (`mcopt.shade.waterBakeSize`), skipped after a frame without translucent terrain.

## The sun on water it does not reach: cave pools at sunset, the glint under a roof (2026-12-09)

Two defects with one root: the water's shadow value is not the sun's reach where the sky light is low. Where the sky light
is <= 0.3 (4.5 of 15) `terrain_own.metal` skips the shadow map and passes 1. That is exact for the terrain, whose sun term
is times `shadeLit2`'s sky-light gate (`smoothstep(0.3, 0.8, sky)` with shadows on: 0 there; `sky^4` without). Two of the
water's terms read the value without that gate.

### The glow in cave pools under the sea

Reported with issue #109's cave (a lush cave whose pools lie 80 blocks under an open cold ocean, sky light 0): toward the
setting sun's azimuth the pools lit up, white-blue while the sun was still up, then cream, orange and red as it set, in
patches that crossed the pools in a few seconds. It read as the sunset, and in its white stage as a cloudy sky, mirrored
under ground. Two things meet there, and only under open water:

- The swell goes where the open-water map says, and that map is the surface's (`WaterOpenScan`: one column per cell from
  the heightmap). Still water below an open sea gets the sea's swell, a cave's pools included.
- The light through the swell's crests (`mcopt.shade.water.swellGlow`, 0.5) was weighted by the shadow value alone, which
  is 1 in every cave.

`mcopt.shade.water.swellGlowSky` (1, read every frame; `ShadeFrame.ambientSky.w`) multiplies the glow by the terrain's
gate; 0 is the glow as before.

Which of the water's features lit the pools was found by switching them off one at a time inside one run, at that pose at
12000 ticks (mean sRGB level of the 67,228 pool pixels the glow lit, of 3.9 M): as it was 73, 99, 136; `water.swell=0`
8, 10, 13; `water.swellGlow=0` 8, 9, 12; with screen reflections off, the reflections at 0 %, `water.reflPano=0`,
`water.reflTemporal=0`, the glint, the caustics or the foam at 0, or `water.caveSky=0`, 72-79, 98-106, 135-144.

Numbers, M1 Max, Balanced, 1353x720 (50 %), waves, clouds and leaves frozen, the key switched between shots of one run.
Mean sRGB level of the pool pixels the glow lit (67,212 of 3.9 M at 12000 ticks):

| Ticks | Before (`swellGlowSky=0`) | With the gate |
|---|---|---|
| 12000 | 72, 98, 135 | 8, 9, 12 |
| 12500 | 72, 68, 53 | 8, 10, 13 |
| 12600 | 62, 46, 25 | 8, 10, 13 |
| 12650 | 48, 29, 15 | 8, 10, 13 |
| 12700 | 34, 17, 13 | 8, 10, 13 |
| 12750 | 17, 11, 13 | 8, 10, 13 |

The same pixels with the swell off altogether: 8, 10, 13.

That the open sea keeps its glow: six shots in the order a1 b1 b2 a2 a3 b3, pixels where each variant's three shots agree
within 2 levels and every pair across differs by more than 8, against the nine other ways of splitting the six shots.

| View | Key | True grouping | The nine placebos |
|---|---|---|---|
| The cave, 12000 ticks | `swellGlowSky` 1 / 0 | 85,452 | 0 - 117 |
| The sea above it, toward the sun, 12000 | `swellGlowSky` 1 / 0 | 0 | 0 - 25 |
| | `swellGlow` 0.5 / 0 | 863 | 0 - 21 |
| The same, 12500 | `swellGlowSky` 1 / 0 | 0 | 0 - 9 |
| | `swellGlow` 0.5 / 0 | 6,313 | 0 - 3 |
| The cave at sunrise (0 ticks), from the pools' west | `swellGlowSky` 1 / 0 | 100,521 | 0 - 43 |
| The same, another pose | `swellGlowSky` 1 / 0 | 25,628 | 0 - 6 |

The `swellGlow` rows show that the glow is in those pictures of the sea, so the 0 above them is not for want of it. At
sunrise the pools light the same way, seen from their west (the last two rows, taken with both of this section's keys in
the build): the lit pixels' mean at 0 ticks 12, 19, 34 -> 6, 7, 9 (86,420 px) and 34, 51, 78 -> 7, 9, 12 (26,434 px), at
23700 ticks 38, 47, 57 -> 8, 10, 12 (23,465 px).

That the open-water map is the cause showed by itself. A 41 x 41 roof of stone laid 3 blocks above the sea over the cave
(for the glint's test below) reads as land in the map, and while it stood the pools under and next to it had no glow to
gate: at one pose at 0 ticks the key's six shots differed in 63 pixels (placebos 0 - 1); with the roof gone, at that pose
and tick, `swellGlow` 0.5 against 0 with the key at 0 differ in 147,058 (more than 8 levels, in both of two pairs). For the
same reason the key changes nothing on the water under such a roof, seen from its edge toward the setting sun: 0 pixels at
12000 ticks (placebos 0 - 98), 13 at 12500 (0 - 78).

Cost: none measured. GPU ms per frame, 10 s phases, the key 0 and 1 alternated three times, near sunset: the sea
11.55 / 11.57 / 11.58 -> 11.57 / 11.59 / 11.61 (+0.02 ms, in a run whose six phases rise by 0.06 ms in order as the sun
sets), the cave 5.40 / 5.39 / 5.40 -> 5.39 / 5.39 / 5.38.

### The glint under a roof

Not from a report: found by reading the water's other uses of the shadow value, then built in game. The glint is weighted
by the shadow value and by the sky's curve (`shadeSkyCurve`, sky / (4 - 3 sky)): 0 at sky light 0, but 1.8 % at 1 and 8 %
at 4, where the shadow value was the constant 1. The sun's disc mirrored is bright enough for that share to read as white,
so the sun's road was drawn on water the sun does not reach, wherever what hides the sun is not on screen for the
screen-space march to hit (looking down; or with the screen reflections off).

The test: the roof above, 10000 ticks (the sun 42 degrees up: a ray from the water meets the roof 3.4 blocks on, so the
water more than 4 blocks in is in its shadow), the camera under it 2 blocks above the water, looking 42 degrees down
toward the sun, the roof out of the picture. Pixels more than 30 levels brighter than with the glint off
(`mcopt.shade.user.glint=0`) and their mean sRGB level, on `main`'s shadow value:

| Blocks in from the roof's edge (sky light at the picture's centre) | Pixels | With the glint | Glint off |
|---|---|---|---|
| The open sea, 14 blocks outside (15) | 90,041 | 157, 162, 185 | 74, 102, 160 |
| 6 (9: the shadow map is asked) | 8 | | |
| 10 (5: the road is cut where the sky light passes 4.5) | 99,773 | 132, 127, 130 | 33, 39, 62 |
| 11 (4) | 84,469 | 116, 111, 114 | 22, 26, 49 |
| 12 (3) | 32,930 | 103, 98, 100 | 17, 20, 40 |
| 13 (2) | 21,038 | 82, 78, 81 | 13, 16, 32 |
| 15 (0) | 2,349, of brighter water than the near one (not located) | 110, 112, 126 | 69, 82, 109 |

The road lies 1 to 5 blocks to the sun's side of the picture's centre, so on less sky light than the centre's: projected on
the water's plane, its pixels have a sky light of 1.5 to 3.5 in the "11 (4)" picture and of 1.5 down to under 0.5 in the
"13 (2)" one.

`mcopt.shade.water.lowSkyShadow` (1, read every frame; `ShadeFrame.ambientGround.w`): the water's threshold becomes 0
(`shadowSkyMin` in `terrain_own.metal`), so water with any sky light asks the shadow map, and the clouds' shadow with it;
the terrain's stays 0.3. With no sky light nothing changes: the glint is 0 there, and a cave's water pays no lookup.

With the key, same set-up, six shots a1 b1 b2 a2 a3 b3 as above, the key 1 / 0:

| View | True grouping | The nine placebos |
|---|---|---|
| Under the roof, 12 blocks in (sky light 3), 10000 ticks | 82,052 | 0 - 0 |
| 6 blocks in (9) | 508 | 0 - 0 |
| The open sea next to the roof, 10000 | 0 | 0 - 41 |
| The low sun shining in under the roof (12300 ticks, 8 degrees up, in the picture), the camera where the sky light is 1 | 1 | 0 - 790 |
| The open sea toward the setting sun, 12300, no roof | 10 | 0 - 15 |
| Issue #109's cave, 12000, no roof | 0 | 0 - 11 |

The road's pixels (more than 30 levels brighter with the key at 0) fall to the levels of the glint switched off: at sky
light 4 84,006 px from 115, 110, 113 to 22, 26, 49, at 3 32,522 px from 103, 98, 100 to 17, 20, 39, at 2 20,678 px from
82, 78, 81 to 13, 16, 32; no pixel is brighter with the key. The 508 pixels of "6 blocks in" are a patch at the picture's
far left, where the sky light falls to 4.5: 13 levels darker with the key. Where the sun does reach, the road stays: in the
low sun's picture 5,990 px are more than 30 levels above the glint-off shot with the key and 5,984 without, on the open
sea 19,497 and 19,340.

Cost: GPU ms per frame, 10 s phases, the key 0 and 1 alternated three times, M1 Max, Balanced, 1353x720: under the roof 12
blocks in, looking down (the picture all water, sky light 0 to 8) 9.57 / 9.58 / 9.58 -> 9.64 / 9.64 / 9.64 (+0.06 ms);
the cave 5.39 / 5.38 / 5.38 -> 5.39 / 5.38 / 5.38.

### Left as it is

- The pools still get the sea's swell. With the glow gated it moves their mirrored images and Fresnel a little (735 of
  3.9 M pixels against the swell off, at most 50 levels, at the report's pose).
- The wet ground's sun highlight (`weather_surface.metal`) reads the terrain's shadow value times the same sky curve.
  Whether wet ground with sky light 1 to 4 shows the sun was not looked at.
- Far water (`dh_terrain.fs.metal`) has its own glint, and with the shadows off the shadow value says nothing anywhere.
  Neither was looked at.

## Snell's window opened (2027-01-01, issue #218)

From under water the world above fits in a cone of 48.6 degrees, and the surface around it is a mirror with a hard rim: right, but
some players find it in the way. `mcopt.shade.water.snell` (Water > Snell's window, 100 % by default) moves the index
`shadeWaterBelow` refracts with from water's 1.333 to the air's 1, in `ShadeLook.waterSky.x` (1 - the setting: a buffer of zeros is
the real window). The rim moves out to the horizon and the Fresnel ramp inside it widens with it, so there is no step between the
two looks. At 0 % the view goes up unbent, the sky lines up with the terrain in the scene copy (which was never bent), and only
Schlick's ramp is left toward the horizon. The mirror's share on a flat surface (`tools/shade/belowcheck/run.sh`, M4):

| Snell | 30 deg from up | 47 | 55 | 70 |
|---|---|---|---|---|
| 100 % | 0.021 | 0.302 | 1 | 1 |
| 75 % | 0.021 | 0.093 | 1 | 1 |
| 50 % | 0.021 | 0.045 | 0.192 | 1 |
| 25 % | 0.021 | 0.029 | 0.065 | 1 |
| 0 % | 0.020 | 0.024 | 0.034 | 0.141 |

At 100 % the probe draws the same bits as the shader before it. Under path tracing the traced refraction assumes the real index, so it
is left out while the window is opened. Not looked at in the game yet; its GPU cost is in the next section.

## Another mod's sky, and Minecraft's clouds in the window (2027-01-01, issue #216)

**Another mod's sky.** The water computed the shader's own sky (LUT, clouds, sun) for what it mirrors off screen and for all of Snell's
window, whatever was up there: with a mod that draws its own sky, the window showed a sky and volumetric clouds that didn't exist above. The
shader's sky lives in the game's sky pipeline, so `ForeignSky` watches for it (`MetalRenderPass.setPipeline`): a frame where the game would
draw its sky and that pipeline never came up had another mod's sky, or none. The next frame then sets `ShadeLook.waterSky.y`, and

- Snell's window reads the scene copy toward the refracted ray (`shadeWaterSeenSky`, the End's way); off screen, the game's fog colour at the
  horizon to its sky colour above (`shadeForeignSky`). Under water the game's fog is the water's: the air's last one is kept, scaled by the sky colour.
- The mirror keeps last frame's picture where it is on screen, and takes that same fallback for the rest. The far sea (DH) too.
- The stars' share of the mirror is off (they are the shader's stars), and `ShadeClouds` draws nothing: no march, no dome, no shadows on
  the land. The game's own clouds are no longer held back then.

Frames without a sky (a boss's fog, lava, powder snow, blindness) say nothing and keep the last answer. It can't tell a mod that draws its sky
through the game's own sky pipeline, nor one that draws over the game's sky: both look like ours. Puddles, glossy materials' cave
fill and the aurora's texture don't know about it.

**Minecraft's clouds.** The game draws them after the water, so its surface hid them and the window had none. While the eye is under water,
`ShadeClouds` borrows the blocky march for them (the same cells, height and drift) in the sky pass and in the window; nothing else of the
march is on then (no shadows, no cover for the exposure, the rainbow or the fog). Without the game's cloud texture it doesn't. The Blocky style
was already there. Compiling it is part of the startup warm-up, so the first dive doesn't wait for it.

Checked offline (`tools/shade/belowcheck/run.sh`, `BASELINE_JAR` = the build before it): with the shader's sky the window and the End's are the
same bits, the mirrored sky within 5.7e-5 (half of RGBA16F's step is 2.4e-4); with another mod's, neither changes with the shader's LUT.
Price of a whole 3024x1964 picture of water, M4, medians of 40, three runs, a bare probe without waves or clouds:

| | before #218 and #216 | after | after, another mod's sky |
|---|---|---|---|
| from above | 2.54 ms | 2.55 | 2.04 |
| from below | 1.27 ms | 1.34 | 1.56 |

Not measured: the borrowed march under water in the game. Not looked at in the game, nor with a real sky mod.

## A current's ripples turned to noise over a session: the drift bounded (2026-12-10)

Reported in game: in a cave pool fed by a fall from the ceiling (the water flowing down a block into the pool, the pool's
surface sloped), a glow squid seen through the flowing water broke into a spray of dots, more with the camera moving.
A fresh game looked fine.

Flowing water carries its waves downstream: `x = xz - flowDir * (t * SHADE_WATER_FLOW_SPEED)`, with t the water clock
(`f.sunPath.w`: real time, wrapped at 4096 s) and 1.40625 blocks/s, so up to 5760 blocks of drift. `flowDir` comes from screen
derivatives of the position and the atlas uv (`shadeWaterFlowDir`); their rounding differs from one 2x2 quad to the next, and
between the two triangles of a face (16-bit uvs make no exact rotation), by about 1e-3 rad. Times kilometres of drift that
puts neighbouring quads blocks apart in the wave field: the normals become per-quad noise, and so does everything they bend
(the refraction, the reflection). The TAA blurs it while the camera stands still. It starts over when the clock wraps
(68 min) or the game restarts, and short test sessions never showed it.

Reproduced with the clock pinned (`-Dmcopt.shade.waterTime`), the report's pool and settings (Native, 2706x1440,
refraction 1): a few dots on the brightest edges at 30 s, speckled edges at 120 s, bands of noise at 480 s, noise
everywhere at 3900 s; refraction 0 removes it.

Fix, `mcopt.shade.water.flowWrap` (live, seconds, 8; rounded to a power of two; 0 = the drift over the whole clock, as
before) and `mcopt.shade.water.flowFade` (live, 0.25): the drift starts over every period. The incoming layer fades in
over the last quarter and reaches zero drift at the wrap. `ShadeWater.drift` works it out once a frame on
the CPU from the water clock and hands the shader `ShadeWaterParams.drift` (16 bytes, 160 -> 176; `mcwater.m` copies the
struct as Java packs it): x the shown layer's distance downstream (blocks), y how much further on the next period's start
sits, z / w their weights. Per pixel the shader then does what the old drift did (`xz - flowDir * drift.x`, in
`shadeWaterNormal` for the long waves and `shadeWaterDetailIn` for the fine ripples), and only while w > 0 reads each wave
texture a second time, at `drift.y` blocks further along flowDir. The weights keep one field's spread: two unrelated
zero-mean fields (slope, height, Laplacian) add in quadrature, so they are (1 - n, n) / sqrt((1 - n)^2 + n^2). Still water
(flowDir 0) never takes the second read. By default the fade starts after 6 seconds, at about 8.4 blocks
(8 × 0.75 × 1.40625). The outgoing layer continues to drift up to 11.25 blocks (8 × 1.40625) as its weight falls to zero.
The period divides 4096, so the clock's wrap ends a period. With `flowWrap` 0 the shader gets the clock times the speed, the product it
used to take itself.

`WaterFlowScan` tracks currents even with `mcopt.shade.water.falls=0`. That setting controls the waterfall effects.
With no moving water detected nearby, `SHADE_LEAN_NOFALLS` omits all three second samples. Any current outside the
scan uses the continuous single-sample clock so that it cannot jump at the wrap of each short period.

A first version took the period and the fade's share and worked the drift out per pixel in the shader (an fmod and a
smoothstep, the reads held at float precision): with the same pictures it cost every water pixel, still water too
(below). The CPU version gives the same reads and weights (to 1e-14 for every 0.1 s of the clock, periods 0 to 32,
fades 0.05 to 1).

The period, chosen on pictures: a test build that reads `mcopt.shade.waterTime` every frame, the glow squid under the
flowing water seen from above at midnight, each period at its worst case (the fade's start). With no drift at all (the wave
field alone) the squid is crisp; 4.9 blocks crisp; 9.8 a few dots on the brightest edges; 19.7 more; 39.4 like the old
drift 30 s into a session; the old drift at 3900 s (5484 blocks) a blur of dots.

Cost, GPU ms per frame, M1 Max, preset Balanced, Native 2706x1440, 10 s phases (`-Dmcbench.ab`):

- In one run of the test build, the flowing pool seen from above at midnight, the clock pinned, the phases alternated three
  times: the old drift (`flowWrap` 0) at 3902 s 10.56 / 10.71 / 10.75; bounded, outside the fade (3890 s) 8.34 / 8.50 /
  8.48; bounded, mid-fade (3903 s, two reads) 8.38 / 8.46 / 8.46. After an hour the noise cost 2.2 ms in that view:
  neighbouring pixels' refraction and reflection reads land far apart. (The first version, in an earlier run of the same
  view: 17.00 against 13.18.)
- At the start of a session, against the build without this change (and without the shafts' gate of PR #119, which costs
  nothing on the GPU): six launches alternated, the clock pinned at 6 s, where the old drift and the new one are both 8.4
  blocks and the pictures match. Medians of the three launches of each:

| | before | first version (drift per pixel) | this version |
|---|---|---|---|
| the flowing pool from above | 8.343 | 8.383 | 8.387 (before: 8.340 in that series) |
| the same, mid-fade (two reads) | 8.343 | 8.419 | 8.369 (8.345) |
| eye in a cave pool, noon | 5.831 | 5.910 | 5.904 (5.856) |
| an open lake, still water | 13.646 | 13.815 | 13.838 (13.688) |
| the bench's overview spin | 12.747 | 12.831 | 12.972 (12.761) |

  Both versions cost 0.05 to 0.2 ms (about 1 %), still water too, so the price is not the arithmetic the CPU now does;
  most likely the second read's code in the water shader, which is register-bound. Not pursued further.

Left as it is: the per-quad error of `flowDir` itself (at 8.4 blocks of drift about 0.01 block from quad to quad); the
pattern's jump where still water meets a current, as before. The falls (`shadeWaterFallNormal`, `shadeWaterFallFoam`) scroll
along exact vertical directions and were not affected.

## The water's lighting call inlined (2026-12-21)

A frame-time investigation found the water pass spending most of its time in one place it did not expect: the call to
`shadeLit2` in `terrain_own.metal` (the white receiver facing up that gives the water its `wi.lit`). `shadeLit2` has several
callers in the translucent shader, so the compiler keeps it as one out-of-line function, and the water pays for entering and
leaving it, as `soOreEffects` did for ore pixels. Forcing it inline as a function attribute (`always_inline`) also inlines it at
every other caller; a clang statement attribute, `[[clang::always_inline]]` on the water's call, inlines it there alone.

Measured on an M1 Max, lab world, main 15ec1a40 + the change, 3840x2036 window at TAAU scale 0.8 (DH balanced), noon, still
camera, frame interval, phases alternated in one run (`-Dmcopt.shade.leanDev=SHADE_PRICE_LITCALL` compiles the call back in,
switched live with `mcopt.shade.leanDev.on`):

| Scene | Call (as before) | Inlined | Saved |
|---|---|---|---|
| Lake, water about 40 % of the picture | 34.31 / 34.23 ms | 30.20 / 30.15 ms | 4.1 ms |
| Sea view from y 90 | 38.82 / 38.44 ms | 34.11 / 34.38 ms | 4.1-4.7 ms |

Control: the same jar with `-Dmcopt.shade.leanDev=SHADE_PRICE_NOOP` (both variants inlined) gives 30.16 / 30.14 against
30.00 / 30.04 ms at the lake, so the LEAN_DEV variant itself adds nothing (it is 0.1 ms faster, if anything). With
`SHADE_PRICE_LITCALL` the source is main's. The gain is larger than the 1.7 ms that `always_inline` on the whole function
gave on a tree with more changes at 2716x1440 (3.9 MP against 5.0 MP here); the pixel count explains only part of it, so the
call costs more on main, which may hold more live state at the call.

The picture (same run, scene frozen: waterTime 100, clouds frozen, foliage still, TAA off, two shots of each version): over the
water, the two versions differ by a mean of 0.49 levels, less than two shots of the same version (0.80 and 0.82), with the
same 99.9th percentile (3 levels) and no shift in the mean (+-0.003). The compiler accepted the attribute silently; the timing
above is what shows it took effect. Not measured: pipeline compile time, the Medium / Fast quality variants' timings (they
compile: `tools/shade/own/check.sh` 75 OK).

## The player's wake (roadmap item 10, 2026-12-17)

Water that reacts to the player: ripples when you wade, swim or sail a boat, and a splash when you enter or leave the water.
**Off by default** (Water > Wake > Player wake, `mcopt.shade.water.wakeOn`); when off no pass runs and nothing is sampled. The
whole design, the equation, the numbers and how to tune it are in [WAKE.md](WAKE.md).
