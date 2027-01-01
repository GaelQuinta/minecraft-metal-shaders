# Grading and display transform: hue keep, the Iteration style

## Why bright orange turned yellow

`shadeDisplay` (`shade_look.metal`) runs the Lottes curve on each channel separately. A saturated, bright colour reaches
the shoulder one channel after another: lava, fire and torches (red, with green rising) slide toward yellow, then white,
and lose their saturation on the way. In an offline sim of the chain (epic, inset 0.12), lava's scene colour
(1, 0.28, 0.04), hue 15°, came out at hue 26° / 35° / 43° on screen at exposure x1 / x4 / x16. A bright sky drifts the
other way, toward cyan.

## The keep (`mcopt.shade.grade.hueKeep`, 0..1, live)

`shadeHueKeep` / `shadeDisplayFinal` in `shade_look.metal`. The per-channel result `y` keeps its top channel (value), its
max - min (saturation) and so its path to white. The middle channel is put back between min and max where the graded
scene colour had it (the scene's hue). The luminance is then matched back to `y`'s, capped at max(top, display white)
(the peak in full-HDR mode). The strength is faded:
- by blue leadership: blue on top goes to 1/4 of the strength, because an RGB-hue keep pushes a bright sky toward violet;
- by the scene colour's saturation ((max - min) / max, taken BEFORE the grade matrix so the gate doesn't move with the
  style's saturation, inset or time of day; 0.88 to 0.96). Lava ((1, .1-.25, .02-.04), S .96-.98) passes fully; torch
  and fire flames (S about .85-.9) only a little. A 0.75-0.9 gate (ab3) still turned the sunset sun's glint core from
  41° to 30° (rev8 crop /tmp/look/rev8/ab3/sunset.jpg), because its scene S sits in that band.
  rev8 found that gating after gradeIn gave iteration (sIn .76) less keep than epic. Golden-hour
  haze kept its golden skew: in ab2 a keep of 0.6 without this turned the sunset sun glow from 29° to 24° (peach-pink);
- it holds saturation as well as hue where the gate is open: h's bottom channel sits at top x (1 - scene S) when that is
  lower than y's. The per-channel shoulder lifted lava's weak channels, and in the darker styles a deep orange body came out
  salmon-cream at +2..+4 EV (lv3 run, iteration: lava body S .53, magma veins S .49). The whole keep fades out as the
  brightest graded channel goes from 6 to 24 (WHITE = 12), so a hot body still reaches white. Offline sim, iteration,
  cave grade, scene (1, .1, .02): display sRGB S at +2/+3/+4 EV .68/.54/.40 before -> .79/.78/.72 after; epic .81/.66 ->
  .82/.74 at +3/+4.
  The final pass can't tell an emitter from a lit surface, so saturated ALBEDO in bright sun goes through the same gate
  and comes out darker and deeper. rev8 sim, hk0 -> keep at k=4 (sand 228,225,210): epic orange wool (235,187,110) ->
  (235,152,76), Y -26%; pumpkin -21%; poppy -23%; yellow concrete -17%; gold block -12%; red sand -16%. Iteration: orange
  wool -38%, poppy -40%, pumpkin -30%. Sand, skin, grass and leaves are unchanged. Pending in-run shots (a row of
  saturated blocks in noon sun, hk0 | default, epic and iteration): if it reads garish or blotchy, the hold needs an
  emitter-only condition or a smaller daylight share;
- by y's own saturation (0.35 down to 0.12): near white, the per-channel path (pale yellow) wins. A red hue kept on an
  almost white pixel reads pink;
- by brightness: smoothstep of the top display channel from 0.45 to 0.9. Mid-tones (skin, sand, foliage) keep the old
  look. The skew only happens in the shoulder.

The luminance match may only lower: matching it with a gain > 1 lifted the bottom channel while the top one sat at the
cap, and an orange (1, .45, .1) whose middle channel the keep had lowered came out salmon-pink (lv_ab1, look=iteration,
glowstone and lava-lit walls). Now that orange lands at 26° (per-channel: 47°) with its saturation unchanged.

With 0.6 and before the fades, the same lava landed at 19° / 24° / 33° at the same luminance. Grass moved by under 3°.

Where it runs: the final pass (`shadeFinalSdr`, the XDR `y`, the HDR compatibility image), the full-HDR image
(`shadeFullHdr`, before the black floor and the peak bound) and the hand (`shade_entity.metal`), so a held torch matches
the world. It does NOT run in `shadeDisplay` itself. That transform must stay exactly invertible: `shadeLdrToHdr` and the
Distant Horizons bridge (`shade_bridge_*`, `dh_terrain.fs.metal`) round-trip display pixels through it.

Assumption: `grade2.rgb` = 0 and `grade3.rgb` = 1 (no tinted lift or gain). The channel order is taken from the scene and
the range from `y`. A tinted lift would give near-greys a random hue, so weaken or skip the keep if one is ever added.

Lane: `ShadeLook.lookEm.y` (offset 1252), a float4 added after lavaFlow with the sea lantern sprite after it; SIZE grew by 32.

Cost: `tools/shade/finaltime` (needs `SHADE_CLOUD_DEV_*` from `shade_clouds.metal` and `shade_dynlight.metal` in its
prelude now; ran with a patched copy), Apple M5 Pro, 3024x1964, worst case (every pixel coloured, keep on), best of 8 x 3
runs: `shade_final` 1.582 -> 1.612 ms (+0.03), `shade_final_xdr_dims` 1.704 -> 1.738 ms (+0.03).
Full-HDR path (`shade_final_hdr`, the keep runs twice per pixel: the SDR image and the excess), same tool and machine on
a busy machine, medians of 3 runs of best-of-8: `shade_final_hdr` 1.739 -> 1.884 ms (+0.15), `shade_final_hdr_dims`
within the noise (1.891 -> 1.847).

## Styles (`mcopt.shade.look`)

What iteration is after ab4: a mild variant of epic, not a palette of its own. It has epic's saturation and inset, a
softer contrast (0.98), a little less bloom (0.9), a higher meter share (0.6), no vibrance, a slightly stronger hue keep
(0.65), half the dark-scene exposure lift (darkLift 0.5) and its own torch temperature (lv). The neutral grade read from
the reference made warm light salmon and interiors grey on our per-channel curve, so it was dropped.

The green lava cells under water (lwater_noon) are not from the final pass: ab4 hk0 (keep off) shows them too (lv).

`iteration` is the 5th value (epic | storybook | natural | fantasy | iteration; default epic). It is a calm, filmic look
with neutral grading. The IterationRP pack's intent was read in words only; no code or constants were taken from it
(all rights reserved). The style supplies defaults; every individual key still overrides it. Read live through
`ShadeSettings.look()` / `ShadeSettings.iteration()`, never cached.

| per-style default (ShadeLook `PRESET_*`) | epic | storybook | natural | fantasy | iteration |
|---|---|---|---|---|---|
| gamma | 1.0 | 1.15 | 0.9 | 1.18 | 1.0 |
| saturation offset | 0.08 | 0.14 | 0.02 | 0.17 | 0.08 (was 0; ab4: warm light read salmon, blue lifted) |
| vibrance (GRADE0.z, x user.vibrance) | 0.10 | 0.18 | 0.10 | 0.10 | 0 |
| contrast | 1.05 | 0.97 | 0.95 | 0.93 | 0.98 |
| VL | 1.0 | 1.25 | 0.8 | 1.3 | 1.0 |
| spectrum | 0.6 | 0.9 | 0.3 | 0.95 | 0.6 |
| bloom | 1.0 | 1.25 | 0.8 | 1.35 | 0.9 |
| meter share lambda | 0.55 | 0.40 | 0.70 | 0.45 | 0.60 |
| inset | 0.20 | 0.16 | 0.24 | 0.14 | 0.20 (was 0.24, same reason) |
| grade.hueKeep | 0.6 | 0.6 | 0.6 | 0.6 | 0.65 (was 0.9; ab4: veins pulled to 27-31°, 4-6° from the body, a flat coral plate) |
| exposure.darkLift | 1 | 1 | 1 | 1 | 0.5 |
| user.torchKelvin (ShadeFrame, lv) | 0 (vanilla colour) | 0 | 0 | 0 | 3500 (pending an A/B of three temperatures in lhall) |

Emissive and lava keys (`mcopt.shade.lava.look`, `emissive.look`, `lava.churn`) belong to lv. See its note.

## Exposure

The meter (`shade_exposure`) averages the 40th to 92nd percentile of log luminance, follows the scene by lambda, and is
bounded at 1.75 EV down and 0.6 (night) / 0.95 (cave) / 1.75 EV up around the reference. Measured offsets
log2(gpu / ref) from the ab3 run (`-Dmcopt.shade.log=1`, `bench/bench-results/20261214-154958-ab3/latest.log`):

| scene | offset EV | meter asked |
|---|---|---|
| lroom, lroomclose, lhall (sealed rooms) | +0.95 (cave bound) | -5.4..-7.8 |
| lmeadow_night, night, ledge_night | +0.60 (night bound) | -4.5..-5.9 |
| lpool_night | +0.40..+0.54 | -3.2 |
| lclose_night, lwater_night (lava fills the frame) | -0.7 | -1.2 |
| lpool_noon, sunset | -0.2..+0.1 | |

No scene went near the 1.75 EV down bound: the top 8% excluded from the meter keeps a big emitter from darkening the
scene. A sealed room or a night meadow is lifted to the UP bound instead, so the wash there is the emitters' own
brightness times up to +0.95 EV. `mcopt.shade.exposure.darkLift` (0..1, live) scales that up bound: 1 in the old
styles (issue #66 raised the cave bound on purpose), 0.5 under iteration (caves and nights only a little lifted).

## Results (ab6, bench/bench-results/20261214-172715-ab6, jar of 17:26)

Lava, display pixels (mask: hk0 pixels red on top, V > .45, S > .6; body = darkest 60 %, veins = brightest 15 %), body hue / S
| veins hue / S:

| scene | hk0 (keep off) | epic (0.6) | iteration (0.65) |
|---|---|---|---|
| lpool_night | 19.8 / .71 \| 42.9 / .96 | 19.8 / .71 \| 34.0 / .95 | 19.9 / .68 \| 32.1 / .96 |
| ledge_night | 19.9 / .64 \| 43.2 / .93 | 19.9 / .64 \| 33.2 / .93 | 19.2 / .64 \| 32.1 / .93 |
| lglow_night | 23.2 / .66 \| 45.6 / .95 | 23.2 / .66 \| 34.1 / .96 | 22.8 / .64 \| 33.1 / .96 |
| lclose_night | 26.9 / .84 \| 40.3 / .95 | 26.8 / .84 \| 34.6 / .95 | 26.4 / .81 \| 35.1 / .94 |

The keep acts on the veins only: it holds them at 32-35 degrees, where per channel they went to 40-46 degrees (yellow). The
body is below the shoulder and unchanged. Iteration's salmon (ab4: S .64, blue +15) is gone since its saturation and inset
are epic's. Sunset (ab5, rev8): glow and core within 1.6 degrees of hk0, so the old styles keep 0.6.

## Lens effects (#170)

Opt-in, live controls under *Lens effects* in Colour and camera, all 0 % by default: **Sun glare**
(`mcopt.shade.sunGlare`) with its **Sun glare style** (`mcopt.shade.sunGlare.style`: `natural`, the default, or
`diffraction`), **Lens reflections** (`mcopt.shade.lensGhosts`), **Optical ring** (`mcopt.shade.lensRing`), each 0..200 %,
and **Chromatic aberration** (`mcopt.shade.chromaticAberration`). 100 % of the three is the balanced composition (lab 469,
"C"); 200 % doubles a component before the tonemap. The reflections' and the ring's weights were then doubled after
playing (200 % of both was the look wanted, now 100 %; the sun glare kept its own): the mix validated for play is all three
at 100 %, Natural. With all three at 0 neither the light's kernel nor the flare pass runs, the final pass doesn't read the flare's
target and the sky is the same as before.

- Reflections ("ghosts"): for the sun (and, dimmer, the moon), six ghosts on the line from the light through the screen's
  centre, each with its own radius, weight, edge, rim, body and shape, in three families (filled: a soft body; hollow: a
  clear inside and a soft rim; hybrid: a weak body, a slightly stronger rim), one of them hexagonal (a diaphragm). Weights
  at 100 %: the small ghosts the first design's, the medium 0.8, the large 0.6 (folded into the table; twice the weights
  first tuned, which read too faint in play). The weights keep
  the brightness per area close: a small ghost with a large weight is a near-opaque dot that draws the eye before the sun
  does. With the light near the centre they fade to 18 % (whole again 0.15 away) instead of stacking on the crosshair.
- The ring: radius 0.3 screen heights around a point beyond the centre, thin, red / blue a little apart at its edge (the
  channels mostly overlap, or it is a rainbow), weight 0.0072 (0.4 of the first design's; doubled like the ghosts). A broad halo around the sun (0.14
  to 0.30) was tried and dropped: over bright clouds it read as a band across them.
- Sun glare, Natural (the sun's only, as is Diffraction: the moon is too faint for one): seven broad positive lobes around a
  white core, each with its own direction (fixed on the screen), width (a von Mises bump: positive and smooth, so between
  two lobes the light thins and never reads as a dark wedge), strength, reach and radial falloff, wider near the sun where
  they merge into the core; an aureole a little wider than the disc; the lobes in the sun's colour pushed warmer
  (colour^1.5, luminance kept: orange at sunset; 1.7 and 2 turned a low sun red and tinted lit clouds beige, lab 538). No
  radial base under them (over a lit cloud it washed them out). Evaluated with dot products against the lobes' directions
  (no atan2, no cosine per lobe: within 3e-5 of the first form outside the disc), each lobe's mean over the angle at the
  disc's centre. Tried on the way (#170 rounds 8-10) and dropped: a soft diffraction, a glow shaped by low harmonics, a
  hybrid of it with a fifth of Diffraction, Natural with 6-12 % of Diffraction's rays inside it (barely visible, +0.03 ms).
- Natural and the sky's aureole: the near-white zone around a high sun is not the atmosphere's scattering but an extra Mie
  lobe the sky pass adds on top of it (`shade_m2.metal` `shadeSkyRadiance2`, HG 0.85 - HG 0.6: 10-15x the LUT's Mie out to
  ~21 degrees; the CPU sky that the exposure's reference uses has none). Measured by switching each source in one run
  (lab 535, rings around a noon sun): that aureole at 0 removes the halo (the 9-13 degree ring 205 -> 159 of 255); bloom
  -1..-4; the exposure meter +6..+10 if fixed; the volumetric light only darkens (its dark rays); clouds hide it. Over that
  halo the lobes only showed on clouds. So while Natural draws, the aureole goes down with the glare's strength to half at
  100 % (kept there to 200 %; `ShadeFrame.skyAureole`, `SUN_COLOR.w`) and the lobes carry 0.18 instead of 0.12: the rings
  9-18 degrees off the sun within -5..+6 of 255 of the effect off, the beams visible over the open sky (lab 540). The sky is
  untouched while the pipelines are still being built, with Diffraction, with only the reflections or the ring on (lab 540:
  within 1 of 255 of off), and where the glare can't draw (the camera in water, lava or powder snow). The reduction follows
  the setting, not the frame's visibility: tied to the glare's visibility, the sky around the sun would brighten and darken
  with every cloud and leaf that crosses the disc (Natural's visibility swung 0.27..1.0 under drifting clouds, lab 541).
  The cost of that choice: with the sun hidden behind terrain or out of the frame, the sky near it keeps the reduced
  aureole. Reflections that read
  last frame's image (water, puddles, PBR) mirror the sky as the screen shows it; putting the missing half back in the
  water's changed it by under 1/255 with the sun 3 and 5 degrees up (lab 540): not done. The exposure, the tonemap and the
  atmosphere's own scattering are unchanged.
- Sun glare, Diffraction ("D2"): 8 rays (an 8-bladed diaphragm) and 8 fainter ones between
  them, fixed on the screen, each of its own length, width and strength, within 0.35 screen heights. Each ray is a core and
  a glow (the "D2" profiles: the core (1 - (u/e)^2)^4 gone at 0.8..0.95 of the length, the glow (1 - u)^2 (1 + u) the whole
  length and narrowing toward the sun, so the end dissolves; never thinner than 0.75 of a texel of the pass, keeping its
  energy). Primary rays 0.6, secondary 0.5 of their first strength. Up to 1.5x when the sun is partly hidden (the sky's share
  around it 0.2..0.8: through leaves, at a ridge), as a camera shows it.

Everything is a share of the light's exposed luminance at its disc (capped at 100), tinted 35 % by the light's colour (each
ghost keeps its own tint: a sunset's flare is warm without every ghost turning the same orange).

The light is measured once a frame by `shade_flare_vis` (one compute thread, into `ShadeGpu.sunAtCamera` / `moonAtCamera`
and `sh[0..2]`): its uv from `f.viewProj` (direction, w 0; TAA jitter removed; GL's row order), then 25 taps over the
projected disc (1 at the centre, 8 at 0.447 and 16 at 0.825 of its radius, the centres of equal areas, turned 0.2 rad),
each the 2x2 depth texels around it (read where TAAU's jittered raster shows that point), taps outside the frame skipped.
The sky's share is the visibility; the brightness is the scene's at the wholly-sky taps of the centre and the inner ring,
divided by the disc's limb darkening there (the outer ring's only when the disc's edge alone shows). So the cover counts
once: a leaf's or a ridge's colour never enters the brightness, and a cloud in front (not in the depth) dims it as it dims
the disc. Visibility rises from half the threshold (10, exposed) to twice it, the moon's threshold a quarter; Natural's has
its own at 5 (`ShadeGpu.sh[2].y`): the disc is ~80 at noon but 6.5-8.5 three degrees up, where 10 left the glare at 3-15 %
(lab 535) and 5 gives 89 % (lab 540; whole from 5 degrees up either way). Behind a cloud the disc's luminance falls under
it (2.7 behind the low cloud of lab 540: 0.003), behind leaves the sky share does (0.33: 0.013); rising past a wall it
follows the disc's share smoothly (lab 540: 0.16 at 45 % sky, 0.57 at 81 %, 0.60 whole, the disc at 6.8). It fades out
toward the frame's edge. Visibility, colour and sky share ease in time, not frames (in over ~110 ms, out over ~45 ms;
afresh after a 0.25 s gap, a 16-block jump, or when the effects come back on); the position never lags. The brightness that
scales every look keeps its last lit value while no tap is open (a disc wholly covered for a frame, or the light leaving the
frame), so the looks fade out with the visibility instead of vanishing that frame; behind the camera or below the horizon
the reflections and the glare both go at once (the glare used to keep its old visibility there and came back at full
strength). None off screen, below the horizon, outside the Overworld, under water, in lava or in powder snow. Blocks that
write depth hide the light, glass included (a known limit). Distant Horizons' terrain writes no depth either (its composite
draws on the world's depth without writing it), so a sun behind far DH terrain is held back only by the brightness
threshold: the terrain's pixels there must stay under the threshold's lower end (2.5 for Natural, 5 for the rest) or the
looks show faintly through it (a known limit, not measured). The moon is measured only when its reflections draw.

Sampling, measured offline (a deterministic model of both patterns against a dense reference: horizontal, vertical and
diagonal edges, a central square, a small central opening, a thin peripheral opening, irregular openings and swaying
leaves; 720..1440 rows, FOV 70 / 90, sub-pixel positions and TAA jitter): the first design's 5x5 texels 2 apart at the
centre saw a sixth to a third of the disc's radius (it changed with the render scale and the FOV) and erred 0.24..0.71 of
the disc's area on edges and occluders (0.20..0.54 across dynamic resolution); the disc's taps err 0.02..0.05 (0..0.005
across dynamic resolution). Under leaves both are noisy: the 2x2 gather halves the concentric pattern's. The 0.2 rad turn
changes little on axis-aligned edges (mean error 0.020 -> 0.016). In game (lab 480) the disc's brightness is within
2..7 % of the centre's on a clear disc; before the limb correction and the skipped off-frame taps it read 52 instead of 88
with the sun near the frame's top.

Clouds and the sun glare: the cumulus shadow map read at the camera (the light's transmittance) was tried to fade the star
behind clouds (T^2, T, sqrt T, a smoothstep). At a cloud's edge (t3500) it read 0.06 while the disc was ~70 % visible: a
map with 4-block texels, blurred and read at the camera, is a poor stand-in for the line of sight to the disc. The disc's
measured brightness already sees every cloud as drawn (the storm deck, cirrus and altostratus included, with or without
cloud shadows): it dims the star by itself (-13 % there). No transmittance factor is applied.

The effects are drawn by their own pass (`shade_flare_pass`, RG11B10F at half the output's size per axis,
`ShadeResources` 20) and the final pass adds it with one bilinear read, in linear HDR after the bloom and before the grade
and the tonemap. Evaluated in the final pass itself the ghosts cost 0.2-0.4 ms at 2940x1846 for about 0.03 ms of
arithmetic: that pass keeps few threads in flight and hides little extra work. The two pipelines are built the first time
an effect is switched on, not with the post chain: built at start, the frame cost +0.18 ms with every effect off (10
alternated runs against main, M1 Max, labs 471-497; bisected to the two pipelines' creation, cause not found); built on
first use, +0.02 (noise, labs 507-514). They are built on the compile pool (`ShadeCompile.background`), not the render
thread, where the first frame took 73 ms with Metal's shader cache cold (lab 520); until both are ready nothing draws (and
the sky keeps its aureole), a failure switches the effects off once, and one build is ever requested. With every
effect back at 0 the half-size target (about 8 MB at 4K) is released, and outside the Overworld or with the camera in water,
lava or powder snow neither the lights' kernel nor the pass runs: they drew nothing there (2026-12-23).

Tried and dropped: ghosts mirrored from the bloom (they copied any bright shape, the silver lining of a cloud included, into
opaque blobs); the light's visibility read in the final pass (the same texels in every pixel: +0.35 ms at 1440p, each
SIMD group waiting on the texture); ghosts evaluated once per 2x2 quad (no change); solid discs with a bright rim
(bubbles); all ghosts as bells (white smudges).

**Chromatic aberration**: red read farther from the centre and blue nearer, by the square of the distance (0.004 uv at the
corners at 100 %), green the pixel itself; the output sharpen's own change is kept on the moved channels, so none loses it.

Cost (M1 Max, output 2940x1846 at 75 % render scale, uncapped, alternated in one run, medians of three, the sun on screen
near the centre; lab 518): any one effect on +0.12..0.14 ms, sun glare + reflections +0.21, all three at 100 % +0.16, at
200 % +0.15. Natural against Diffraction (lab 531): +0.147 against +0.156 ms over off; its first form (atan2) with 12 % of
Diffraction +0.246. The final configuration (lab 542, the same pose and machine, five alternated rounds, medians over off at 6.26 ms):
Diffraction +0.13, Natural +0.18, Natural with reflections 40 % and ring 15 % +0.21 ms (weights before the doubling: the strengths only
scale the pixels' sums, so they do not change the cost). Natural sat 0.05 above Diffraction
in every round there, where lab 531 (four rounds, noisier) had them level. The differences between combinations are within the lab's noise: the pass and the kernel are most of the cost,
so switching one component off saves nothing measurable. Aberration +0.06 to +0.09 ms.

## Open

- lcolors_noon (ab6, no cloud shadows), hk0 -> epic: red concrete unchanged, orange 30.7 -> 29.0 degrees, yellow 46 -> 43
  degrees with S .70 -> .75, green unchanged. Deeper, not garish or blotchy (rev8). Iteration gives the same numbers.
- The keep is fragile for lava seen through fog or water: anything that lowers the scene S below the .88-.96 gate turns it off.
- darkLift acts by only about 0.4 EV (lroom +0.54 vs +0.95 EV).
- Iteration differs from epic by at most 2 levels on every lab scene, so it isn't a look of its own yet.
- The body's S (.64-.71 over the mask, darker texels included) is under the .75 target. It's set by the lava's scene
  colour (lv), not by the curve, since the keep doesn't reach it.
- Torch pools on grass read yellow-green in every style (lmeadow_night): torch colour times the grass tint, below the
  shoulder. A warm-holding saturation for block light would be a new key.
- Iteration is a mild variant of epic (see Styles). A distinct palette (per-biome Nether fog, a cold blue night with
  warm block light, physical water colour) was not attempted.
