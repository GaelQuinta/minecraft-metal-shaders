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
