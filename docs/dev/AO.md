# Ambient occlusion (CORTAO) · #135

The Lighting page offers contact shading for nearby opaque and cutout blocks in the Overworld: creases between blocks,
trunk bases, the ground under leaves and the inside of rooms. It needs native HDR and Improved lighting, it is off by
default, and every setting is live. The occlusion comes from CORTAO, a screen-space ray-mask method, chosen over GTAO
(also implemented, then removed) because it is 2.4–2.6 times closer to a ray-traced reference for a small extra cost
(below). It switches off for the whole frame while path tracing replaces the raster ambient light.

| Property | Default | Effect |
|---|---|---|
| `mcopt.shade.ao` | `false` | Apply ambient visibility. Screen-space bounce light can run the same pass independently |
| `mcopt.shade.ao.strength` | `1` | 0–2, shown as 0–200%. The reader raises visibility to the power 2 × strength. Zero skips the effect |
| `mcopt.shade.ao.quality` | `normal` | `low`, `normal` or `high`: 4, 6 or 12 depth samples a pixel, 32 rays each |
| `mcopt.shade.ao.blockLight` | `0.5` | 0–1: how much of the block (torch) light the occlusion also darkens. Half by default: the full share looked right next to torches too, and the effect as a whole is off by default |
| `mcopt.shade.ao.specular` | `false` | Attenuate the environment reflection on labPBR and built-in materials with the same CORTAO visibility |
| `mcopt.shade.ao.contact` | `false` | Contact shadows (below). Needs the AO or the bounce light on |
| `mcopt.shade.ao.contact.strength` | `1` | 0–1, no menu entry |
| `mcopt.shade.ao.debug` | `false` | Shows the visibility buffer as the image (no menu entry) |

## One frame

1. `ShadeFrameUpdater` reads the settings through `ShadeAo.requested`. `ShadeTerrain.frame` selects the opaque library
   with `ShadeMsl.AO` (bit 10, native pipeline key bit 30), prewarmed in the background like the water variants. Until it
   is ready ordinary lighting continues. With both AO and [SSGI](SSGI.md) off the terrain stage has no AO sample or
   extra parameter and the pass does not run.
2. `ShadePost.beginAo` publishes the previous RG16F history in `ShadeResources` slot 17 (R visibility, G linear view depth
   in blocks). `ShadeLook.bounce.w` carries the previous live width and height as two 12-bit fractions (below 2²⁴; zero =
   no history); `dimTint.y` / `dimTint.z` carry the exponent and the block-light share (`ShadeDims.pack` clears both in
   the Overworld; AO never runs elsewhere). With valid AO, `surfaceFx.x` enables specular occlusion when requested.
3. `shadeAoLight` (`shade_m2.metal`) reprojects the camera-relative position with `ShadeFrame.prevViewProj` (camera
   translation and last frame's jitter included), takes one linear sample and accepts it inside the view at a depth error
   under 3%; otherwise visibility is 1. After the exponent, `shadeLit2` attenuates sky ambient and bounce fill
   (and the block light by the `blockLight` share). Direct sun and moon, the cave floor, vanilla AO and labPBR AO keep
   their own paths. Specular occlusion uses the Lagarde and de Rousiers fit from #142 by @bmachek, before screen-space
   hits replace the environment. It adds no texture reads and compiles out of terrain variants without AO.
4. At `LevelRenderer.executeSolid` return the opaque depth is complete and water has not written it yet. `mc_shade_ao`
   stores the attachments, runs a compute prepass and one full-screen triangle, then reopens with load and restores the
   frontend bindings. SSGI adds a second output to the draw and a spatial filter before reopening.
5. `ao.metal` holds what does not depend on the method: position from depth, the normal from the shorter one-sided depth difference on each
   axis (exact on block faces), and the history: reprojection with the same depth test, new weight 0.15 (Low and Normal) or 0.12
   (High), full weight on rejection. History resets on a world change, reallocation, skipped frame, a camera jump over
   eight blocks, a quality change, a change of depth sources or switching the effect off. Occlusion fades out at
   96–128 blocks with vanilla depth alone.

### CORTAO (`cortao.metal`)

Adapted from the reference implementation of CORTAO by Daniel Isheden (https://github.com/theagentd/CORTAO, commit
420b168, MIT; `NOTICE`, `LICENSES/MIT-CORTAO.txt`). The prepass packs depth and an octahedral world normal into one
R32Uint per half-resolution texel (5+5 normal bits keep the six block normals exact) and builds its mips by a random
representative per 2×2, chosen with the frame seed. The main pass takes 4 (Low), 6 (Normal) or 12 (High) samples on a
spiral skewed toward the pixel, inside a disk of 1.75 blocks capped at 48 half-resolution texels, at a
mip chosen by distance. Each sample in front of the surface becomes a disk facing the pixel, sized by its spiral ring and
by its slope toward the eye; a disk seen face-on is moved behind its sample so a flat surface does not shadow itself.
The 32 rays of a fixed cosine spiral are tested against each disk at once: the disk's direction in the surface's tangent
frame and its angular size index a 24 × 24 × 16 table of 32-bit ray masks (36 KiB, baked once on the GPU the first time
the method runs); the masks of all disks are OR-ed and visibility is the share of rays left. The table is faster than the
analytic test on this GPU (0.32 against 0.39 ms for the pass offline). There is no spatial filter: the shared history
integrates the per-frame rotation.

### GTAO, removed

The first version used GTAO: original MSL after equations 7–10 of Jimenez et al., *Practical Real-Time Strategies for
Accurate Indirect Occlusion* (2016), a slice rotated every frame and searched on both sides to the same reach, a fade from
0.65 to 1.5 blocks of rise to limit thin silhouettes, the lost arcs between each horizon and the projected normal's
tangent integrated. It was measured beside CORTAO on the same history and reader (tables below) and removed: too bright
in every scene, noisier on cutout leaves, and its High tier barely helped. Two methods would also have doubled the code
to maintain for a feature that is off by default. Its only advantage was cost (about 0.15 ms less at the grove); the Low
tier of CORTAO takes that place.

## Why the strength is an exponent

The first version multiplied the ambient by visibility (and a linear strength up to 2). Same-launch shots showed almost
nothing: mean luma darkening 0.4–1.0% of the frame, 0.4–1.5% at 200%, and rain or dusk no stronger than noon. The
visibility buffer itself was right (creases near 0.5 with CORTAO, as the reference says), but sky ambient and fill are a
small share of daylight in this lighting model, so physically scaled visibility barely moves the final colour, and a
linear strength above 1 clips creases to black. Squared visibility at 100% gives contact shading that reads at normal
viewing size without touching open ground (visibility 1 stays 1). Darkening (mean of the frame / 99.5th percentile in
levels of 255, CORTAO Normal, same launch, drift removed with an off shot before and after):

| Pose | 75% | **100%** | 150% | GTAO 100% |
|---|---:|---:|---:|---:|
| Steps `1430,74,-1184,84,8`, noon | 1.9% / 13.2 | 2.3% / 16.4 | 3.0% / 21.0 | 1.8% / 13.8 |
| Grove `1433.564,77,-1183.948,80,19`, noon | 1.8% / 14.0 | 2.2% / 16.4 | 2.9% / 20.6 | 1.4% / 11.0 |
| Forest edge `1436,75,-1182,-48,16`, noon | 1.0% / 11.8 | 1.3% / 14.0 | 1.7% / 18.0 | 0.8% / 10.6 |
| Grove, rain | 1.4% / 5.2 | 1.7% / 6.0 | 2.0% / 7.0 | 1.0% / 4.4 |
| Under the trees `1440,71,-1180,-57,7`, dusk | 0.8% / 7.2 | 1.1% / 8.6 | 1.5% / 10.6 | 0.8% / 6.2 |
| Hilltop `1494.797,110,-1327.633,-100,-13`, noon | 0.3% / 4.0 | 0.3% / 4.6 | 0.3% / 5.6 | 0.2% / 3.8 |

At 150% shaded creases start to go flat dark; 100% is the recommended value.

## Quality against a ray-traced reference

`tools/shade/aocheck.sh compare` runs the CORTAO tiers on synthetic box scenes and compares them with 2048 cosine rays per
pixel traced on the CPU, radius 1.75. Mean absolute error / signed bias (positive = too bright) after 64 frames of
history, and the pass's GPU time at the game's half-resolution size (1024 × 576, stairs scene, median of 7 × 32 frames,
M1 Max):

| Scene | GTAO Normal (removed) | GTAO High (removed) | CORTAO Low | CORTAO Normal | CORTAO High |
|---|---:|---:|---:|---:|---:|
| Stairs from eye height | 0.100 / +0.100 | 0.095 / +0.094 | 0.026 / +0.004 | 0.030 / −0.010 | 0.033 / −0.013 |
| Inside corner | 0.031 / +0.031 | 0.029 / +0.029 | 0.017 / +0.017 | 0.013 / +0.012 | 0.009 / +0.007 |
| Overhang | 0.030 / +0.030 | 0.029 / +0.029 | 0.014 / +0.014 | 0.011 / +0.010 | 0.011 / +0.006 |
| Floor at a grazing angle | 0.014 / +0.014 | 0.013 / +0.013 | 0.009 / +0.009 | 0.007 / +0.006 | 0.004 / +0.004 |
| Cube canopy over ground | 0.015 / +0.015 | 0.014 / +0.014 | 0.008 / +0.008 | 0.006 / +0.005 | 0.005 / +0.004 |
| One-block wall | 0.020 / +0.020 | 0.019 / +0.019 | 0.011 / −0.005 | 0.011 / −0.007 | 0.012 / −0.007 |
| Thin post (fence) | 0.0005 | 0.0005 | 0.0007 | 0.0008 | 0.0010 |
| Open plane | 0 | 0 | 0 | 0 | 0 |
| **Pass time** | **0.204 ms** | **0.465 ms** | **0.261 ms** | **0.334 ms** | **0.478 ms** |
| Mean error over the scenes | 0.0245 | 0.0232 | 0.0103 | 0.0094 | 0.0087 |

The GTAO columns come from the first version (same history and reader; the shader is gone). GTAO is too bright
everywhere (it misses occluders between its slices, and the slices skew at grazing angles), and its High tier barely
helps. CORTAO is nearly unbiased; Low keeps most of that (2.4 times GTAO Normal's accuracy) for 0.26 ms. In the game the difference is plain in the debug view: CORTAO's
creases are darker and cleaner, and the cutout leaves (whose holes make depth discontinuities) speckle much less.

## GPU cost

Apple M1 Max, 2560×1440 framebuffer, 2048×1152 internal, balanced, DRS off, fixed exposure, DH 3.4.1, render distance 8,
vanilla textures, clear noon in the test world, VSync off and maxFps 260 in every launch. GPU ms/frame; three launches
per jar alternated with main `0f450e86`, medians per launch, then across launches.

Final build, CORTAO only (each launch two six-second phases per setting and pose, order rotated between launches):

| Pose | Main | Off | Low | Normal | High |
|---|---:|---:|---:|---:|---:|
| Grove | 9.895 | 9.883 (−0.012) | 10.276 (+0.381) | 10.335 (+0.441) | 10.608 (+0.713) |
| Hilltop | 7.785 | 7.737 (−0.048) | 7.880 (+0.095) | 7.914 (+0.128) | 8.040 (+0.254) |

Per launch, grove main 9.895 / 9.876 / 9.898; AO jar off 9.798 / 9.927 / 9.883, Low 10.123 / 10.290 / 10.276, Normal
10.211 / 10.366 / 10.335, High 10.471 / 10.623 / 10.608. Hilltop main 7.785 / 7.766 / 7.817; off 7.737 / 7.822 / 7.736,
Low 7.893 / 7.867 / 7.880, Normal 7.925 / 7.896 / 7.914, High 8.040 / 8.000 / 8.046. The totals include the reader and
the render-pass split.

The earlier build with both methods, the same day as the offline comparison (three six-second phases per setting):

| Pose | Main | Off | GTAO Normal | CORTAO Normal | CORTAO High |
|---|---:|---:|---:|---:|---:|
| Grove | 10.473 | 10.479 (+0.006) | 10.792 (+0.319) | 10.962 (+0.489) | 11.182 (+0.709) |
| Hilltop | 8.310 | 8.318 (+0.008) | 8.345 (+0.035) | 8.480 (+0.170) | 8.588 (+0.278) |

The absolute times moved between the two days; the differences against main agree.

## Coverage and path tracing

`ShadePost.beginAo` runs after `ShadePost.beginWorld`. `ShadePixelGi.begin` clears `active` each frame and
`beginTraced` sets it when the receiver guides and `giControl.z` are ready for replacement; the gate is
`ShadeExperimental.PTGI && ShadePixelGi.active()` for the whole frame, and the GI terrain library has no reader either.
Returning to raster lighting starts with an empty history. Reviewed in code on an M1 Max; a traced frame needs M3 or
later, so the transition still needs a look on such a Mac. Keeping AO on the far terrain past the traced volume would
need the near and distant receiver weights and the transition ramps from the tracing side, and AO applied only to the
residual raster ambient: to agree with the path-tracing maintainer first.

Moving entities have no last-frame position for the lookup. Opaque entities in the native depth still occlude the
terrain around them.

## Distant Horizons terrain (#138)

DH draws at `prepareTranslucents` HEAD, before vanilla solid. Its RGBA8 composite reaches the world colour through the
direct copy or the bridge. Its D32 uses DH's own near/far planes and stays private. While raster AO or SSGI is active,
`ShadePost` adds a full-size R32F attachment to `distantHorizons:TerrainRenderer`. Only the opaque pipeline writes
vanilla clip w from the camera-relative position. The translucent pipeline preserves it, including under water.
The first pass clears R32F. Only a nonempty opaque registry draw selects the merged prepass. Empty and
translucent-only frames keep the vanilla prepass and 96–128 fade.
With both off or tracing active, DH keeps the original single-colour pipeline. Only tagged opaque variants define
`SHADE_AO` and, for bounce light, `SHADE_SSGI` before the shared prelude.

If the opaque variant fails, `MetalPipeline` retries the ordinary fragment with R32F writes masked. If that fails or another
pipeline cannot bind both attachments, the encoder reloads RGBA8 and D32 alone and restores the bindings.
These failures disable future captures. A DH allocation or `CORTAO_DH` pipeline failure logs once and leaves
the vanilla AO and SSGI pipelines available in the same frame.

At `executeSolid` return, the same half-resolution prepass takes vanilla depth wherever solid drew over DH, otherwise
the captured depth. This includes the four normal taps. Both meshes read one history through `shadeAoLight` and apply
the same ambient, fill and block-light weights, including the grass lighting differences. With DH capture, both use
`1 − loss × (1 − smoothstep(144, 224, z))` before temporal accumulation, with z in view-axis blocks. The eight-chunk
edge stays at full strength. Keeping the 1.75-block radius and fading before the disk gets too small avoids broad
shadows from coarse LODs. Longer render distances can put the whole seam beyond AO range.

`ShadeAo` caches the prepass, AO draw, joint SSGI draw and spatial filter separately for vanilla and `CORTAO_DH`.
The first opaque DH draw checks the depth source before lighting. A second check at `executeSolid` entry covers
frames without a capture. A change zeros the packed history scale for both readers and resets accumulation.
Only the prepass reads the extra texture (compute slot 2). The joint draw samples the merged surface and the
composited scene colour. The filter uses the
resulting RG16F depth. Bounce light keeps its 48–80 block fade, so it can reach nearby LODs but normally fades out
before an eight-chunk boundary. Both meshes accept filtered bounce from slot 18 only within 2.5% and 0.2 blocks of
the expected depth. DH skips the bounce lookup at 80 blocks and the visibility lookup at 224. With SSGI alone,
`dimTint.y` is zero and visibility stays at one. Bit 21 of `AoParams.sampling.z` limits receiver work to z < 80
in both depth modes. The prepass keeps potential emitters through 86.2 blocks for the longest ray and hit tolerance.

DH water can contribute reflected sky at the depth of its bed. The short gather projects a 1.75-block disk capped
at 48 half-resolution texels and rejects samples outside 1.75 blocks in 3D. The wider rays reach four blocks
by default (two to six) and require a matching normal and a depth error of at most 0.2 blocks at the refined hit.
Neither test distinguishes the water colour from the bed. For a head-on seam at 16 blocks per chunk, DH is inside
the bounce range at four chunks or fewer. Rays can cross the seam at five chunks. At six or more it is out of reach.
The fade uses view depth, so off-axis pixels and gaps in vanilla coverage can bring DH into range at higher settings.

Known costs include separate compilation of the spatial filter for each depth source and no DH terrain prewarm.
The first draw of a new variant can stall.

`tools/shade/aocheck.sh` compares a split step at 128 blocks with a continuous one and checks the fade at 184 and 224.
`tools/shade/ssgicheck.sh dh` compares filtered bounce with the right half of a floor and wall supplied by DH
and checks the receiver cutoff with and without AO.
For the picture, use the seam and water poses in [DH.md](DH.md) with `mcopt.shade.dh.debug=1` to locate the boundary,
then compare AO off/on and `mcopt.shade.ao.debug=true` in one run. Look for a light or dark band following the last
chunks, especially as grass and cutouts change mesh. The log text `from opaque depth + DH` confirms capture.

## Contact shadows (`contact.metal`)

The sun shadow map's texels are too coarse for the feet of grass and flowers, rails or buttons. With
`mcopt.shade.ao.contact` a short march toward the sun or moon runs over the surfaces the CORTAO prepass has just packed,
in the same compute encoder. The next frame's terrain (chunks and DH's opaque LODs) multiplies the result into the shadow
map's, through `shadeAoLight` and its depth test. It shades terrain only: entities and water do not receive it.

- **March**: 0.6 blocks, an occluder at most 0.3 blocks thick, one sample per 4 half-resolution texels and at most 48. The first
  hit is bisected four times. The shadow is full at the foot and fades with the occluder's distance, so its tip melts into the
  shadow map's softer edge. It fades out at 24–48 blocks. Close to the camera, where 0.6 blocks cover more than 192 texels, the
  reach shortens instead of the gap growing.
- **Filter**: a 3 × 3 tent over the texels at the receiver's depth. Both textures are R8 at half resolution.
- **No history.** The reprojection does not know how a plant sways, so an accumulated edge left one copy of itself per frame
  on moving grass. The march has no per-frame noise either, so there is nothing to accumulate.
- **Slots**: `ShadeResources` 19. Entries are read by offset, so 18 keeps a placeholder without SSGI. `dimTint.z` carries the
  block light's share plus twice the strength in percent.
- A failure to build it switches off the contact shadows alone.

Found on the way:

- 24 samples over the full reach put them tens of texels apart on a leaf next to the camera, and the shadow of a thin leaf
  became a comb with one tooth per sample. `aocheck.m` `bladeGate` compares thin leaves with a march at a quarter of a texel:
  13 % of the shadow's texels were wrong, 3.6 % with a gap of 4.
- Five bits an axis leave a crossed plant's normal 4° off, so a leaf lit from behind shaded itself (1 % of its texels in
  `backlitGate`). The own-plane test now widens with the distance from the receiver.
- A jittered cone toward the sun, for a penumbra, showed as hatching without a history. At 0.6 blocks the sun's real penumbra
  is about half a centimetre, so a sharp edge is close to the truth.
- `contactGate` compares the shadow of a block with traced rays: mean error 0.039 inside it, 0 outside.
- At night without other lights the difference was not visible in the scene tried.
- Not looked at in the game: the step at the chunks' edge at 2–3 chunks of render distance, the only place where the fade reaches
  the LODs.

GPU cost, M1 Max, 3840 × 2036, the grove at noon, balanced, one launch, four mirrored phases each: AO and contact off 21.19,
AO Normal 22.90, with contact shadows 23.29 ms (+0.39).
Those launches had the own-plane test before its last change (the backlit leaf above). The final shader was timed at 2716 × 1440 in
a build that also held other open pull requests, with the AO and the bounce light on: +0.21 ms at the grove, +0.17 ms at a lake.

## Tried and changed

- The terrain reader always compiled in, with a 1×1 white texture and the key off, cost +0.040 ms (medians 9.135 /
  9.225 / 9.122 against 9.175 / 9.255 / 9.164 at the river valley): replaced by the separate live stage.
- Running the pass inside the still-open render pass at the end of solid drawing drew nothing: the pass is split and
  reopened at the opaque boundary instead.
- A linear strength (`1 − s(1 − V)`) up to 200%: invisible at 100%, clipped to black above; replaced by the exponent.
- The first GTAO-only measurements (same method, linear strength): grove +0.352 / +0.568 ms (Normal / High), hilltop
  +0.110 / +0.128.
- The debug view left the parameter buffer at a 16-byte limit, and the next pass then threw and disabled AO for the
  session; the buffer is now cleared before each pass.

## Checks

`tools/shade/aocheck.sh` (also run by `tools/shade/validate.sh`) runs the shipping passes on synthetic D32F depth: an
open plane stays at 1, an inside corner and a one-block wall darken, depth beyond the thickness limit (GTAO) or a small
distant disk (CORTAO) stays light, a still camera changes little between frames, a translated camera follows its history
and a depth jump restores full visibility. The contact shadows have three gates of their own (above). `aocheck.sh compare` prints the tables above. `tools/shade/own/check.sh`
builds the reader with and without a material pack.

Stability, CORTAO Normal at 100%: still pairs three seconds apart in one launch, 99th / 99.9th percentile of the absolute
luma change, off against on: grove 2 / 8 against 2 / 6, steps 2 / 6 against 2 / 6, forest edge 2 / 8 against 2 / 5, under
the trees 2 / 6 against 2 / 5 (GTAO 2 / 5–8). The AO adds no flicker of its own. Shots turning into the grove at ±8°/s
show no trailing copies of corners. With `mcopt.shade=false` and the AO key on, a launch logs no renderer error. Sampled
frames cannot rule out brief shimmer or disocclusion artefacts in play.

Torches and canopies (ao8, one run, 1920×1080, still pairs one second apart, pixels changing over 12 levels per 10 000,
off / Normal / Low / High): under a canopy looking up 3 / 4 / 4 / 2, inside it 5 / 5 / 5 / 4, a forest from a hilltop
1 / 1 / 0 / 1. The remaining sparkle sits on the lower edges of leaf canopies against a bright background with the AO
off as well (a player's recording shows the same with AO off): it belongs to cutout leaves and the temporal resolve,
not to this pass. At night with two torches, a lantern and glowstone, and with a torch in the hand, the block light is
unchanged at `blockLight` 0 and nothing changes between the pair; `blockLight` 1 darkens the corners next to the
lights without halos or flicker. The default became 0.5 after that look.
