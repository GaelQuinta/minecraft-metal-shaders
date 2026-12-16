# Screen-space diffuse bounce on M1 and M2 · #139

**Recommend the wider gather for an opt-in PR, with Normal at strength 1 and a four-block radius.**
Keep it off by default. At the grove it costs 0.619 ms over AO Normal on the M1 Max. Low costs
0.375 ms. Outdoor differences are small and the stills and slow turns look stable overall. A small
increase in the noisiest pixels at two poses merits longer motion testing.

The strongest result is the shaded white wall beside a sunlit orange threshold. It gained 28.4 red
levels of 255 across nine fixed tiles. Across a two-block gap the facing white concrete gained
6.0 red and lost 4.4 green. Grass was subtler. The main problem in v1 was reach. The new gather
recovers 81–94% of the offline reference's dominant channel on these three receivers, without
boosting strength for the captures.

## Implementation

| Live property | Default | Meaning |
|---|---|---|
| `mcopt.shade.ssgi` | `false` | Lighting → Screen-space bounce light. Independent of the AO toggle. Requires Improved lighting and native HDR in the Overworld. |
| `mcopt.shade.ssgi.strength` | `1` | 0 skips SSGI. At 1 use the measured incoming radiance with the feedback bound below. The menu goes to 2. |
| `mcopt.shade.ssgi.quality` | `normal` | Low traces one extra ray with three probes. Normal traces two with five probes each. Both filter the result. |
| `mcopt.shade.ssgi.radius` | `4` | World-space search limit, 2–6 blocks in sixteenths. Property only. CORTAO keeps its original radius. |

The earlier implementation used only the first coverage of [cosine ray masks](https://arxiv.org/abs/2301.11376).
Keep that estimator where it reaches. The new code uses the same 32 directions as CORTAO, its stochastic
surface mips and its existing render-pass split. CORTAO attribution and licence remain in place.

1. `ShadeAo.requested` selects a live opaque stage. `ShadeMsl.SSGI` is bit 11, paired with AO. The native
   key uses bit 7 of the opaque byte. NOFALLS uses that bit only for translucency. Wait for the variant
   to warm. `ShadeTerrain` and `ShadePost.beginAo` keep the existing whole-frame path tracing exclusion.
   A traced or skipped frame invalidates history. No path tracing code changed.
2. At the end of opaque rendering, first coverage gets `popcount(mask & ~bits) / 32` of the emitter.
   Back faces may block without supplying colour. With AO, its chosen 4, 6 or 12 taps stay unchanged.
   Without AO, use four for Low or six for Normal and force visibility to one in the reader.
3. Select one stratified direction per sample from the same rotated cosine spiral. Skip a ray whose bit
   is already covered. Probe quadratic distances along the projected world ray. At a depth crossing,
   intersect the candidate's plane and reproject the hit. Require agreeing depth and normal at the refined
   pixel before using its colour. Infer the projection from the inverse view-projection basis. No extra
   matrices, geometry export or ray-tracing hardware. Above the 12-bit frame phase in `AoParams.sampling.z`,
   bits 12–19 carry radius × 16 and bit 20 selects Normal. The stochastic mip choice uses only low bits.
4. Each traced hit contributes RGB and weight `1 / rayCount`. Divide both the combined RGB and hit fraction
   by the larger of one and the combined weight. Keep visibility and linear depth in AO's RG16F. The second
   colour attachment is RGBA16F with scene-linear incident light and the cosine-weighted hit fraction.
   The two RGBA histories and the filtered copy cost 13.5 MiB at 1024×576 in total. A larger DRS backing
   costs more. They can stay allocated after use.
5. Reproject both histories with the same previous transform and live rectangle. Accept GI below both
   2.5% and 0.2 blocks depth error, with 5.5% new light on a match and full replacement otherwise. Fade
   from 48 to 80 blocks. Filter only the reader's copy using 13 depth-weighted taps in a diamond. Do not
   feed that copy back into the temporal average. World changes, jumps, tier or radius changes, skipped
   frames and reallocations reset history.
6. The next opaque and cutout terrain draw samples resource 18, using the same depth test against slot 17.
   Let `h` be the hit fraction, `B` the incoming RGB and `s` the strength in `dimTint.x`. After AO,
   use `k = min(s, 0.95 / max(h, 0.001))` and `fill = fill × (1 − min(k, 1) × h) + k × B`. This bounds
   the return from uniform diffuse radiance to 0.95 before albedo, including at 200%. The explicit sky,
   direct sun, cave minimum and torch equations are unchanged. Entities have no reader. Opaque
   [Distant Horizons terrain](AO.md#distant-horizons-terrain-138) shares the reader and merged depth,
   including when SSGI runs alone. The bounce fade still ends at 80 blocks.

In play the source includes the previous return. The result approximates multiple bounces and can include
specular, emissive and fog contributions. The reference comparison freezes the source for a single bounce.

## Why the short gather missed the light

The first version gathered only from CORTAO samples. Its radius is
`min(1.75, 48 × z × 2 tan(FOVy/2) / H)`, with view depth `z` in blocks and half-resolution height `H`.
There is also a 48-texel screen offset limit and a hard 1.75-block 3D cutoff. At 70° vertical FOV and
576 rows, the projected radius at depths 2, 4 and 8 is 0.23, 0.47 and 0.93 blocks. The pixel cap matters most
near the camera. At fixed world separation it gets easier to fit as depth increases, until the
1.75-block limit wins. With 120 rows and the old test projection the radius at depth 4 already reaches
1.75 blocks. The original half-block gap between the small red and white cubes hid the problem.

To isolate reach, the unchanged v1 shader ran on three analytical scenes at 2048×1152, 70° vertical
FOV. The four-block reference uses the same 2048 cosine rays per selected white receiver as the small
tests. The fixtures approximate the geometry and sun angles in the captures. They use a unit
white sun, shadow rays, a flat 0.035 sky and plausible linear material colours, without game grading.
Display RGB in the game is measured separately. The sample regions were the inward shaded wall
2–8 blocks along the channel, the bottom metre of the grass wall or the inside face beside the opening.
At one sample every four half-resolution texels per axis these regions contain 2470, 3419 and 1235 receivers.

| Receiver | Reference RGB | v1 Normal RGB before gain | Fraction of dominant channel after 0.45 gain |
|---|---:|---:|---:|
| Red wall across two blocks | .11374 / .00386 / .00317 | .00007 / .00007 / .00007 | 0.03% |
| Grass below white concrete | .04337 / .09239 / .01961 | .01055 / .02247 / .00477 | 10.9% |
| Orange floor through opening | .05969 / .01153 / .00141 | .00139 / .00027 / .00003 | 1.0% |

Sunlight was present. In the test world the v1 red inner wall had a tile at 116 red versus 50 on the
unlit end. The orange floor read 219 / 136 / 25 in sun and 85 / 31 / 16 in shade. At noon the old room's
three-block-high opening and 30° sun tilt let sun reach about 1.73 blocks in from the **outer** edge
of the one-block-thick wall. Much of the inside strip was in shadow. These observations explain why the
old pose was particularly hard. Even at the new fixtures, v1 moved the white tiles by at most 0.1 level
on average per channel.

### Units and the existing light

* The opaque target at the split already contains direct sunlight. `shadeLit2` includes
  `sunColor × N·L × shadow × gate` and the source albedo. `ShadeSky` already divides the direct
  irradiance by π. `shadeFinish2` calls `shadeOut`, which multiplies radiance by `shadeExposure`
  (HDR uses `ShadeGpu.exposure.x`). Fog and other surface effects can be present.
* Read the actual representative's texel. Divide by the same exposure from buffer 18, byte 176,
  then clamp to 0–6 per channel. Cosine-weighted sampling estimates irradiance divided by π directly.
  Apply neither a second cosine nor another π divisor. The terrain reader adds this light after AO
  and before the single multiplication by the receiver's linear albedo and face factor.
* For scale, evaluating `ShadeSky.compute` at 1850 ticks gives sun direction (0.768, 0.555, 0.320)
  and light (5.758, 5.013, 4.078). With the daytime 1.2 sun scale, sky=gate=1, a shaded −X face,
  the daytime ambient tints and 0.55 sky scale, the model gives sky ambient ≈ (0.283, 0.459, 0.636)
  and warm fill ≈ (0.154, 0.121, 0.078). These are illustrative linear terms before AO, receiver
  albedo and face grading. They omit weather, light grading and any Natural attenuation. The sky
  integral itself contains a half-ground approximation on side faces. A sky value of 0.5 gives
  `g = 0.2`, so fill falls to 4% even before the gate, while sky falls to 20%.
* The reference red return of 0.11374 per unit sun corresponds to about 0.79 at that sun scale,
  versus 0.154 red fill. A near face with albedo 0.82 and face factor 0.94 × 0.88 would return
  about 0.53 linear red from this bounce. At exposure 1/16 a radiance of 0.53 becomes 0.033 in the
  target and recovers to 0.53 on read. This example scales the reference's uniform sky together with
  its sun. Actual post-tonemap levels depend on surface lighting and grading.

The explicit `fill` in `shadeLit2` already represents warm light from neighbouring ground and walls.
Replace its share for measured directions, leave it on misses and keep the sky term. This avoids paying
for the same warm fill twice on a hit. The ground in sky ambient and prior-frame diffuse feedback still
make this an approximation. An extra scalar gain alone could never recover a wall outside both caps.

## Offline results

`tools/shade/ssgicheck.sh compare` runs the shipping shader code on the Apple M1 Max. With AO Normal,
the white receivers give the following linear RGB after 64 frames, before receiver albedo. The last two
columns report mean absolute channel error and mean signed error for Normal. Negative bias means missing
light. The default strength needs no scene-dependent gain.

| Receiver | Low RGB | Normal RGB | Normal hit fraction | Dominant channel vs reference | MAE | Bias |
|---|---:|---:|---:|---:|---:|---:|
| Facing walls | .06671 / .00225 / .00185 | .09199 / .00306 / .00250 | .565 | 81% | .007821 | −.007741 |
| Grass | .03428 / .07300 / .01549 | .03769 / .08026 / .01704 | .364 | 87% | .006828 | −.006793 |
| Orange threshold | .05508 / .01001 / .00054 | .05604 / .01020 / .00056 | .334 | 94% | .002260 | −.001944 |

For the facing walls the Normal hit fraction replaces about 0.087 of the example red fill, leaving
0.067. At the same unit conversion as above, the gather supplies about 0.636 red versus a 0.786
reference. At the grass wall Low retains 79% of reference green, in the doorway 92% of reference red
and across the gap only 59% of reference red. A hit can be a dark wall or floor. Hit fraction measures the
share with data, including unlit surfaces.

On the original 320×240 scenes the CPU now also traces to four blocks. All valid receivers count.
Compare mean absolute error / signed bias at frame 64. The mask-only control uses six taps, the current
filter and no extra rays. The initial investigation's smaller 1.75-block reference gave a very different
answer, with mean error 0.002927 for its filtered six-tap version.

| Scene | Reference mean | Mask only | Low | Normal |
|---|---:|---:|---:|---:|
| Floor-wall | .032124 | .022766 / −.022129 | .009163 / −.007915 | .007472 / −.006471 |
| Room | .021828 | .017521 / −.017232 | .011013 / −.010322 | .010504 / −.009672 |
| Red-white cubes | .032908 | .007753 / −.005332 | .006029 / −.002305 | .006188 / −.002371 |
| Open ground | .000000 | .000000 / .000000 | .000000 / .000000 | .000000 / .000000 |
| Canopy | .010881 | .010633 / −.010632 | .008494 / −.008357 | .007280 / −.007251 |
| Equal scene weights | | .011734 / −.011065 | .006940 / −.005780 | .006289 / −.005153 |
| Room GPU ms, first run | | .40144 | .58665 | .76076 |
| Room GPU ms, repeat | | .40269 | .57755 | .78182 |

GPU time is the median of seven rotated batches of 32 frames at 1024×576 output. Includes AO, prepass,
history and filtering. Excludes terrain, the pass split and one-time table bake. The first unfiltered
wide Low test had .022445 MAE on the threshold. With filtering and longer history it fell to .003298.
The standalone hierarchical march in the tool still uses its original short reach.
It tests eight distances per ray using 4×4 depth bounds. In the first investigation at 1.75 blocks,
four such rays gave slightly lower error than the six-tap mask (.002769 vs .002927), but a larger
signed bias (−.002177 vs −.000563) and cost .77329 ms vs .36364 ms. That experiment led to sharing
the AO work. The new sparse search retains the mask, uses the candidate plane to refine a crossing
and only traces uncovered rays. Both approaches still miss surfaces hidden from the camera.

### Feedback and exposure

The quick check re-lights the source using the maximum slider gain and receiver albedo. The first
128-frame check failed its 4% limit. Mean green at frames 113–128 was 6.04% above frames 49–64 on
Low and 6.88% above on Normal. Repeating at **fixed exposure** reproduced those ratios exactly. The
longer history was still converging. The check now compares fixed exposure to a four-stop drop at
frame 65 over 384 frames and evaluates the same 4% stability limit after warm-up.

| Mode | Frames 353–384 / 161–192 | Worst relative exposure difference | Green retained on black input | After depth jump |
|---|---:|---:|---:|---:|
| Low with AO Normal | 1.000987 | .000000 | .068975 | .000000 |
| Normal with AO Normal | .999723 | .000000 | .075493 | .000000 |
| Standalone Low | .999708 | .000000 | .066174 | .000000 |

Also check zero on open ground, bounded RGB and coverage, red on the facing white cube, daylight in the
room, canopy, green on the wall and minimum return on the three large fixtures. This synthetic feedback
test uses the nearest receiver on the CPU and no artistic warm fill.

## Same-launch pictures

In the test world, fixed exposure, clear skies, balanced, scale 0.8, 3212×1440 output and 1285×576
bounce pass. The harness used `fill` overhead for the fixtures and ran teardown commands
before leaving each launch. In the channel, morning sun reaches the red wall above the shadow of a
two-block-high white wall. The grass wall faces south so its foot stays lit. The new
room opens east onto orange concrete. The smaller original room opens south onto a red strip.

| Scene | Pose x, y, z, yaw, pitch | Time |
|---|---|---:|
| Channel | `1449,170,-1187,0,0` | 1850 |
| Grass | `1406,170,-1180,180,15` | 6000 |
| Entry | `1428,170,-1207.7,-72,14` | 2600 |
| Original room | `1430,146,-1186,0,12` | 6000 |
| Steps | `1430,74,-1184,84,8` | 6000 |
| Grove | `1433.564,77,-1183.948,80,19` | 6000 |
| Hollow | `1440,71,-1180,-57,7` | 6000 |

Each group held Off, Normal, Low and Off again with AO Normal. Each setting settled for 2.8 seconds
before taking a pair one second apart. Both On tiers use strength 1. Average each pair, then subtract
the mean of that launch's two Off pairs. Compare effects between builds only after this subtraction.
The separate original-room views at 200% and with AO disabled do not enter the main comparisons.

### Colour on the white receivers

RGB changes in display levels of 255. Tiles are 64×28 from the upper left, zero-based. Use the same
nine interior tiles per new receiver for both builds. The original room uses the first investigation's
tile (22, 27). Off drift is the second Off pair minus the first, measured on the same tiles.

| Receiver | v1 Normal | v2 Low | v2 Normal | v2 Off drift |
|---|---:|---:|---:|---:|
| Channel | 0.00 / 0.00 / 0.00 | +3.47 / −2.68 / −0.84 | +5.99 / −4.38 / −1.48 | +0.01 / +0.01 / +0.04 |
| Grass | −0.09 / −0.04 / −0.09 | −0.92 / +0.94 / −0.44 | −1.00 / +1.39 / −0.44 | −0.35 / −0.23 / −0.32 |
| Entry | +0.02 / +0.01 / +0.02 | +28.03 / +3.14 / −0.23 | +28.37 / +3.14 / −0.28 | +0.29 / +0.25 / +0.23 |
| Original room | +3.70 / +0.22 / +0.25 | +10.81 / −0.61 / +0.37 | +11.78 / −0.08 / +0.97 | −0.05 / −0.17 / −0.19 |

The orange threshold gives the clearest visible effect. The white wall just inside the opening picks
up a warm patch that falls away into the room. Across the gap the blue-grey shaded wall is visibly less
cool, with a pink cast toward the red end. The grass contribution is weak. The original room also
brightens from its white surfaces, with far less red on the front of the block than on the side.

| v2 Normal | Row | Columns (left to right) | Left ΔRGB | Middle ΔRGB | Right ΔRGB |
|---|---:|---|---:|---:|---:|
| Channel | 25 | 15, 18, 20 | +4.90 / −2.41 / −0.83 | +7.50 / −4.44 / −1.43 | +9.28 / −6.20 / −2.13 |
| Channel | 29 | 15, 18, 20 | +4.58 / −2.38 / −0.83 | +6.69 / −4.41 / −1.49 | +7.16 / −6.40 / −2.22 |
| Channel | 33 | 15, 18, 20 | +4.22 / −2.34 / −0.72 | +5.44 / −4.45 / −1.46 | +4.16 / −6.37 / −2.19 |
| Grass | 20 | 20, 25, 30 | −0.62 / +1.02 / −0.26 | −0.63 / +1.05 / −0.27 | −0.65 / +0.94 / −0.28 |
| Grass | 24 | 20, 25, 30 | −1.15 / +1.33 / −0.54 | −1.21 / +1.31 / −0.55 | −1.18 / +1.32 / −0.53 |
| Grass | 26 | 20, 25, 30 | −1.15 / +1.82 / −0.50 | −1.21 / +1.86 / −0.52 | −1.20 / +1.84 / −0.49 |
| Entry | 17 | 29, 31, 33 | +35.40 / +3.83 / −0.60 | +29.21 / +3.34 / −0.13 | +21.73 / +2.58 / +0.23 |
| Entry | 21 | 29, 31, 33 | +37.53 / +4.02 / −0.86 | +29.93 / +3.34 / −0.26 | +22.23 / +2.66 / +0.17 |
| Entry | 24 | 29, 31, 33 | +31.98 / +3.15 / −0.83 | +26.61 / +2.91 / −0.30 | +20.74 / +2.45 / +0.08 |

### Stability

Full-frame luma in display levels using RGB weights 0.2126, 0.7152 and 0.0722. The last three columns
are the 99th / 99.9th percentiles of absolute luma change within each pair. Mean change and the 99.5th
percentile of increases compare Normal to the bracketed reference.

| Pose | Mean change | Off drift | p99.5 increase | Still Off | Still Normal | Still Off again |
|---|---:|---:|---:|---:|---:|---:|
| Channel | −0.182 | +0.006 | 1.21 | 1.79 / 2.07 | 1.79 / 2.07 | 1.79 / 2.07 |
| Grass | +1.304 | −0.222 | 5.18 | 1.72 / 2.00 | 1.07 / 1.93 | 1.07 / 2.00 |
| Entry | +1.050 | +0.094 | 10.50 | 1.72 / 2.00 | 1.43 / 2.14 | 1.79 / 2.00 |
| Original room | +5.542 | +0.147 | 12.86 | 1.93 / 2.07 | 1.72 / 2.15 | 1.79 / 2.00 |
| Steps | +0.167 | +0.013 | 3.87 | 2.00 / 6.21 | 2.21 / 7.79 | 2.28 / 7.15 |
| Grove | +0.015 | −0.344 | 3.47 | 2.64 / 9.94 | 2.43 / 10.84 | 2.93 / 11.20 |
| Hollow | +0.066 | −0.126 | 4.09 | 2.07 / 6.87 | 2.21 / 7.51 | 2.00 / 5.72 |

The grove and hollow mean shifts remain below drift. The grove's p99.9 is between the Off samples.
At steps and hollow it is 0.64 above the larger Off sample in both cases. Low is noisier around the
threshold and in the room, with p99.9 of 2.85 and 3.00. These pairs show no widespread flicker. They
cannot exclude brief sparkle. Two slow turns toward the grove from yaw 68° and 92° at ±8°/s for
1.5 seconds show no obvious trailing silhouette on the birch, glowstone or step edges at native scale.
Torch particles and leaves differ between views. Longer motion and disocclusion tests remain useful.

## In-game GPU time

Apple M1 Max on AC power, 2560×1440 output, 2048×1152 internal, balanced, fixed exposure, DRS and VSync
off, maxFps 260, Distant Horizons 3.4.1, vanilla textures, render distance 8. Clear noon in the test world.
Grove as above and hilltop `1494.797,110,-1327.633,-100,-13`. Three rounds alternating PR #136
(`ao`) and the new build (`v2`). The previous investigation already measured three v1 launches. Its
grove increments were 0.1030 ms for Low and 0.1645 ms for Normal. We used v1 this round for the new
picture controls only.

Each launch has a warm-up and two six-second phases per setting per pose, rotating the starting
configuration across launches. Values are GPU ms/frame, median of the two phases, then median across
launches. Four decimals preserve half steps. Off disables both effects. AO is AO Normal alone. Low and
Normal add the corresponding bounce tier to AO Normal. Costs include the terrain reader and render-pass
split, excluding first-use compilation and table bake.

| Pose | Jar | Setting | Launch 1 | Launch 2 | Launch 3 | Median |
|---|---|---|---:|---:|---:|---:|
| Grove | ao | Off | 10.5015 | 10.5590 | 10.4465 | 10.5015 |
| Grove | ao | AO | 10.9880 | 11.0400 | 10.9305 | 10.9880 |
| Grove | v2 | Off | 10.5130 | 10.5385 | 10.4815 | 10.5130 |
| Grove | v2 | AO | 10.9905 | 10.9995 | 10.9345 | 10.9905 |
| Grove | v2 | Low | 11.3655 | 11.3750 | 11.3490 | 11.3655 |
| Grove | v2 | Normal | 11.6090 | 11.6365 | 11.5680 | 11.6090 |
| Hilltop | ao | Off | 8.1930 | 8.2320 | 8.2625 | 8.2320 |
| Hilltop | ao | AO | 8.3605 | 8.3500 | 8.4220 | 8.3605 |
| Hilltop | v2 | Off | 8.2145 | 8.2725 | 8.1990 | 8.2145 |
| Hilltop | v2 | AO | 8.3690 | 8.4565 | 8.3685 | 8.3690 |
| Hilltop | v2 | Low | 8.5565 | 8.5955 | 8.5620 | 8.5620 |
| Hilltop | v2 | Normal | 8.6200 | 8.6700 | 8.6275 | 8.6275 |

Differences of medians in GPU ms/frame. The paired control is AO alone in the same build.

| Pose | Off vs PR Off | AO vs PR AO | Low over v2 AO | Normal over v2 AO | Low over PR AO | Normal over PR AO |
|---|---:|---:|---:|---:|---:|---:|
| Grove | +0.0115 | +0.0025 | +0.3750 | +0.6185 | +0.3775 | +0.6210 |
| Hilltop | -0.0175 | +0.0085 | +0.1930 | +0.2585 | +0.2015 | +0.2670 |

The three Normal increments at the grove were +0.6185 / +0.6370 / +0.6335 ms within launches.
Low added +0.3750 / +0.3755 / +0.4145 ms. At the hilltop the corresponding values were
+0.2510 / +0.2135 / +0.2590 and +0.1875 / +0.1390 / +0.1935 ms. Within-launch medians can
differ from the differences of medians in the table. The Off shifts are smaller than the variation
between launches. Normal fits the 1 ms grove budget and Low costs about 39% less than Normal there.

## Verification

The Metal and FPS HUD build and all eight gates passed on M1 Max. These included shader validation,
own terrain with and without PBR, lighting, translations, mixins, TAA moments, TAA crease and the
SSGI quick check. The mixin check reported zero errors or warnings and skipped `DhRenderApiMixin`
because its external target is absent from the game jar. The game runs included Distant Horizons.
Both offline comparisons gave the same reference and error tables. The shader resources and
translations matched the measured jar byte for byte.

In a separate `mcopt.shade=false` launch with AO enabled and the SSGI toggle exercised at the grove,
no shading pass was logged. The unshaded
captures differed by 0.119 levels per channel on average in absolute value. The moving scene limits
this to a smoke test. All completed picture and timing launches had no harness warnings or settle
timeouts.

## Limits and next checks

* Screen-space gathering loses sources behind the camera, behind objects and outside the viewport.
  Sparse steps can skip thin blockers or miss a grazing emitter. A coarse AO disk can also mask a good
  ray. The dark canopy still misses two thirds of the reference mean at Normal.
* The lighting is approximate. Source clamping can change hue and the scene contains fog, highlights
  and past bounces. Coverage replaces only the warm fill term. The sky model retains a ground component.
  Stronger settings can visibly brighten an entire light-coloured interior.
* At 5.5% new history weight, old light has a half-life of about 12 frames at matching depth. Check
  reveals, moving lights, cutout shimmer and rapid camera changes in continuous motion. Test additional
  pairs at steps and hollow, and inspect RGB at silhouettes and thin walls. Test live radius extremes,
  DRS changes and memory on a base M1 and M2. Only the M1 Max was measured.
* Verify raster-to-traced transitions on M3 or newer. The exclusion was reviewed in code only on this
  machine. Keep the whole-frame gate in place.

## Scope over PR #136

The prototype was measured on `feat/ssgi` above `531e2b58` (AO over main `0f450e86`). These are
all edits to existing files. The second column includes the work from the first investigation.

| File | SSGI use |
|---|---|
| `ShadeAo.java` | Live settings, packed phase, joint pass, history and filtered copy |
| `ShadeFrameUpdater.java`, `ShadeMsl.java`, `terrain/ShadeTerrain.java` | Select and warm the opaque variant |
| `ShadeNative.java`, `mcshade.m` | Scene and history handles, second attachment, filter inputs and slot 18 |
| `cortao.metal` | Conditional first coverage and return of the ray mask |
| `shade_look.metal`, `terrain_own.metal`, `shade_m2.metal` | Declare and reproject the RGB and coverage, replace covered fill |
| `ShadeOptions.java`, `lang/zh_cn.json`, `lang/zh_tw.json` | Three Lighting options and translations |
| `tools/shade/own/OwnDump.java` | Validate the additional opaque variants, including PBR |

Relative to v1, this round needed changes only to `ShadeAo.java`, `mcshade.m`, `cortao.metal`,
`shade_look.metal`, `terrain_own.metal`, `shade_m2.metal`, `ShadeOptions.java` and the two translations.
New files across both rounds are `docs/dev/SSGI.md`, `ssgi.metal`, `tools/shade/ssgicheck.m`,
`tools/shade/ssgicheck.sh` and the offline-only `tools/shade/ssgimarch.metal`. The original MSL uses
the existing attributed CORTAO code. No other pack code was used. Uniform sizes, the AO injection,
post hook, AO test and path-tracing sources are unchanged.
