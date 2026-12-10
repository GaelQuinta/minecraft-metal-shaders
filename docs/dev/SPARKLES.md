# Gem sparkles

**Gem sparkles** flash small triangular facets on the gems of the nine gem ores (diamond, emerald, lapis, redstone and
nether quartz, in stone and in deepslate) when light reaches them. Off by default, HDR only, opaque terrain only. The
controls are a group of their own, **Lighting → Gem sparkles**, in `ShadeOptions.java`.

| Key | Default | Range | Menu control |
|---|---:|---:|---|
| `mcopt.shade.gemSparkles` | false | | **Gem sparkles**, the switch. |
| `mcopt.shade.oreShimmer` | 1 | 0–2 | **Strength**. |
| `mcopt.shade.oreRange` | 18 | 6–32 | **Range**, in blocks from the camera. |
| `mcopt.shade.gemSparkleSensitivity` | 0.5 | 0–1 | **Sensitivity**. Zero: a sparkle follows the light on the gem, as merged. |
| `mcopt.shade.gemSparkleSpeed` | 0.65 | 0.25–1.5 | **Speed**. |

As merged, the strength was the switch (0, the default, was off) and the four sliders sat among the torch and cave
controls. The switch is a key of its own so that the sliders can hold a look worth switching on as their defaults and
keep the player's values while the effect is off: after **Reset page** the sparkles are one click away, where the
strength, the range and the sensitivity had to be found again. A config that only sets `mcopt.shade.oreShimmer` shows
no sparkles until it also sets `mcopt.shade.gemSparkles=true` (the effect was in no release).

What the switch gives by itself, with a torch in the hand in the dark tunnel of the Sensitivity section (64x pack, M1
Max, 2706 x 1440; sparkles in a shot / median of their peaks, of 255):

| Blocks from the ores | No key, or the strength alone | The switch alone (two shots) | Switch, sensitivity 0 | Switch, 200%, range 32, sensitivity 100% |
|---:|---:|---:|---:|---:|
| 6 | 0 | 76–77 / 184–186 | 70 / 132 | 72 / 200 |
| 10 | 0 | 69–75 / 133–140 | 0 | 74 / 195 |
| 14 | 0 | 50–53 / 100–105 | 0 | 71 / 174 |

The same with the vanilla textures (the camera 12 degrees up, the other keys at their defaults):

| Blocks from the ores | Switch, sensitivity 0 | The switch alone (two shots) | Switch, sensitivity 100% | Sensitivity 100%, range 32 |
|---:|---:|---:|---:|---:|
| 8 | 94 / 86 | 89–93 / 158–171 | 94 / 198 | 107 / 193 |
| 11 | 0 | 96–105 / 131–138 | 99 / 182 | 105 / 167 |
| 14 | 0 | 75–76 / 108–110 | 84 / 146 | 100 / 154 |
| 20 | 0 | 0 | 0 | 104 / 156 |

At 20 blocks the default range of 18 has ended them.

## How it is drawn

- **Masks** (`ShadePbr.uploadGemMask`). One texture (`sr.oreMask`) holds a coarse lookup of the block atlas, one cell
  per 16 atlas pixels, followed by one mask per ore sprite at the sprite's own resolution: R is the sparkle weight (gem
  ores only, `oreWeight`), G the vein weight of **Glowing ores**. It is built when either effect is switched on and
  released when both are off: 0.56 MB with the vanilla textures (256 x 544 texels), 2.9 MB with a 64x pack (512 x 1408).
  Building it reads 18 sprites on the render thread: 2.0 to 2.3 ms with the 16x textures (4 to 5 ms the first time in a
  session), 3 to 8 ms with a 64x pack (15 to 18 ms the first time), the same before and after the per-grain bake below
  (six builds a run, M1 Max). The bake is 0.09 ms of that with the 64x pack (1.8 ms the first time) and nothing at 16x.
- **Grains** (`terrain_own.metal`, `soGemPulse`). A block face is 16 x 16 grains whatever the pack's resolution. A hash
  of the block's position and the grain picks one grain in four, its place in the cycle and one of four quarter turns
  for its facet; the view direction shifts the phase, so the faces of a block don't flash together. A grain is lit for
  28% of a cycle, which lasts 2.8 s at the default speed. The phase runs on real time (`ShadeLook.pack`): the sparkles
  keep twinkling while the game's ticks are frozen, and two screenshots never show the same ones.
- **Light** (`shadeOwnOther`). A facet adds up to 3 x weight x strength of the light that reaches its texel: block
  light, 35% of the direct sun where the sun's shadow is open, and dynamic lights, capped at 0.55, a quarter of it
  tinted by the gem. No light, no sparkle: a sky-lit face in shadow has none. Under a torch a facet is already near
  white at 100% (a peak of 229 of 255 over the picture without it, 239 at 200%): above 100% the strength mostly lifts
  the dim ones. The sensitivity (below) lifts that light before the cap.

## One weight per grain

As merged, the sparkle weight was one bilinear tap of the mask, cut at 0.12. A bilinear tap carries a gem texel's
weight half a texel into its neighbours, and a facet is drawn in every grain that finds weight under it. Two defects
followed:

- **16x textures: slivers on the rock.** Half a texel is half a grain at 16x, so each rock texel beside a gem showed the
  part of its own facet that fell inside the 0.12 contour. On the vanilla textures that is 672 rock grains with a piece
  of a facet for 540 gem grains with a whole one (nine ores). The bilinear tap still decides whether a gem is near, but
  the weight of a lit facet is now read as the block's own texture is (`soSampleNearestG`'s rule: the nearest texel, its
  edge one screen pixel wide, and the bilinear tap again once a texel is smaller than a pixel), so it ends where the
  gem's texel does.
- **Packs above 16x: facets cut by the gem's outline.** A 64x pack puts 4 x 4 texels in a grain and its gems don't
  follow the grain grid. Of the 675 grains a gem touches in the 64x pack measured here (nine ores), 636 lit up: 387
  whole facets, 55 trimmed ones and 194 fragments. `ShadePbr.sparkleGrains` now bakes one weight per grain: a grain
  sparkles when gem texels fill three quarters or more of its middle half (where the facet is drawn), and all its texels
  then share the mean weight of its gem texels, so the facet is whole and evenly lit. 403 grains sparkle, 35 to 54 a
  sprite (a vanilla sprite has 50 to 74 gem texels). The price of a whole facet: 5.5% of the facets' light is on rim
  texels that are not gem, against 3.8% as merged. At 16x a grain is one texel and the bake changes nothing.

Counted in game at four pinned phases of the cycle, the same four before and after (M1 Max, 2706 x 1440, a sealed stone
room with the nine gem ores on one wall, two torches). A blob of sparkle light counts as whole from 80% of a facet's
area, as a speck under 30%; blobs under 4 pixels are left out:

| Whole / partial / speck | as merged | now |
|---|---:|---:|
| 16x textures, 2.5 blocks from the wall | 284 / 76 / 356 | 289 / 50 / 7 |
| 16x, 1.5 blocks | 160 / 37 / 188 | 160 / 23 / 7 |
| 16x, 8 blocks | 377 / 170 / 34 | 371 / 108 / 9 |
| 16x, one ore block close up, seen obliquely | 176 / 131 / 164 | 174 / 83 / 5 |
| 64x pack, 2.5 blocks | 207 / 95 / 81 | 212 / 35 / 26 |
| 64x, 1.5 blocks | 133 / 55 / 55 | 135 / 18 / 31 |
| 64x, 8 blocks | 249 / 142 / 17 | 259 / 70 / 6 |
| 64x, one ore block close up, seen obliquely | 147 / 85 / 24 | 134 / 63 / 10 |

The summed sparkle light falls by 0.2 to 3.3% with the 16x textures and by 1.4 to 5.8% with the 64x pack; the brightest
pixel is unchanged. With the 16x textures two thirds of the partial blobs that remain are dim (a peak under 60 of 255,
where a whole one has 163): whole facets early or late in their pulse, of which only the middle clears the counter's
threshold. With the 64x pack a facet over a pale gem texel is split by the counter as well. Unpinned shots of the two
builds agree: at 2.5 blocks with the 16x textures, four moments, 275 / 71 / 338 before and 280 / 37 / 3 after.

Other rules for the packs above 16x, same pinned shots (2.5 blocks, then 1.5):

| Rule | 2.5 blocks | 1.5 blocks | |
|---|---:|---:|---|
| The middle half all gem, the facet trimmed by the gem's outline | 171 / 28 / 25 | 105 / 15 / 22 | The cleanest, and a fifth of the whole facets gone: a sprite keeps 28 to 48 sparkling grains. |
| Three quarters of the middle half, the facet trimmed | 198 / 49 / 27 | 120 / 33 / 22 | One facet in five loses 10 to 40% to the outline and reads as a fragment again. |
| Three quarters of the middle half, the facet whole (kept) | 211 / 36 / 27 | 134 / 19 / 22 | |

## Sensitivity

A facet's light is in proportion to the light on its texel, so the sparkles go out with the diffuse light, long before
the sparkle range has a say. A torch in the hand in a dark tunnel, the nine gem ores on its end wall (64x pack, strength
200%, range 24, M1 Max, 2706 x 1440; sparkles in a shot and the median of their peaks, of 255, over the shot without
them):

| Blocks from the ores | 2.5 | 4 | 6 | 8 | 10 | 12 and beyond |
|---|---:|---:|---:|---:|---:|---:|
| Sparkles in a shot | 51–85 | 81 | 74 | 66 | 11 | 0 |
| Median peak | 202 | 192 | 168 | 110 | 21 | – |

The hand's light is gone 12 blocks out (a torch's reach of 14 less `SHADE_DL_CUT`), and at 10 the sparkles' own
faint-light fade has already taken them. By the same rule the sparkles of a gem dim as a placed torch stands farther
from it (not measured).

`mcopt.shade.gemSparkleSensitivity` (at 0 nothing below happens) changes two things, both in
`terrain_own.metal`:

- **A lift per grain** (`soOreEffects`, `SO_GEM_LIFT`). A sparkling grain multiplies the light on it by up to 12 stops x
  the sensitivity x the grain's luck, a byte of its hash, before the 0.55 cap and the faint-light fade. A facet that
  faces a light squarely returns it from far away; most need it close. In faint light the lucky grains therefore reach
  the cap and the others stay dim, where an even gain would give every grain the same half-lit sparkle. Red caps first
  under a torch, so the glints go from orange to yellow to white as the lift grows.
- **The hand's light as a glint returns it** (`shadeOwnOther`). For the sparkle alone, the light in the player's hand
  (`dl.lights[0]` when it is omnidirectional) counts as the greater of its diffuse light and an inverse-square tail from
  what it gives at its core: `F(core) x (core / d)^2`. The two cross 8.8 blocks out for a torch, and the tail is still
  1.6% of the core's light at 12 blocks, 0.4% at 24: with the lift that is a full sparkle, and the sparkle range is
  what ends it. The range's maximum went from 24 to 32 blocks for that. The tail comes in over the first eighth of the
  slider, so the first step up from 0 changes nothing at once.

Light is still what makes a sparkle: with empty hands in the same tunnel there is none at any sensitivity. The tail
belongs to the player's own light as the mod draws it by default, one light at the eye
(`mcopt.shade.dynLights.playerLight`): with that key off the lights in the hands are points like any other light and the
sparkles end with their diffuse light.

The same tunnel with the sensitivity (strength 200%, range 32; sparkles in a shot / median peak, two or three shots
each):

| Blocks | 0% | 50% | 75% | 100% |
|---:|---:|---:|---:|---:|
| 6 | 78 / 157 | 79 / 194 | 73 / 198 | 83 / 209 |
| 8 | 70 / 118 | 83 / 189 | 74 / 190 | 78 / 200 |
| 10 | 14 / 24 | 78 / 165 | 74 / 189 | 75 / 190 |
| 12 | 0 | 67 / 151 | 71 / 171 | 68 / 185 |
| 16 | 0 | 54 / 114 | 68 / 146 | 75 / 159 |
| 20 | 0 | 47 / 102 | 60 / 166 | 73 / 177 |
| 24 | 0 | 42 / 93 | 57 / 144 | 66 / 181 |
| 27 | 0 | 34 / 86 | 49 / 123 | 59 / 165 |

At 27 blocks a grain is 1.9 pixels of the render (TAAU at 0.8). In a torch-lit room the sensitivity adds less, as the
facets there are near the cap already: the summed sparkle light of a shot at 100% strength rises about 1.5 times at 2.5
blocks and 2 times from 8 to 26 blocks between 0% and 50%, and no further at 100% (two shots each, which differ by a
fifth between themselves).

It costs nothing that these runs can see (the method of the next section; the build before and the build with the
sensitivity alternated, two runs each, the sensitivity at 0): gem sparkles on − off +0.141 against +0.160 ms at the ore
wall, +0.042 against +0.041 at 8 blocks, +0.014 against +0.015 on stone, and the frame with the sparkles off 4.290
against 4.300 ms at the ore wall, 11.462 against 11.499 in the open. The sensitivity from 0 to 100% with the sparkles
on (one run): +0.012 ms at the ore wall, +0.003 at 8 blocks and on stone. With a torch in the hand, where the tail runs
for every lit facet, 0 to 50%: +0.009 ms at the ore wall, −0.002 at 8 blocks, +0.002 on stone (medians of 6 pairs, two
runs; no pair further than 0.04 ms from zero). The bench's timed phases don't hold an item: these runs used a copy of it
that applies `mcbench.hand` in them, as its variant shots do.

## Cost

GPU ms per frame, M1 Max, 2706 x 1440 output, DRS off, a still camera, the key alternated off / on three times in a run
(`-Dmcbench.ab`, 8 s phases), medians of the on − off pairs. "Ore wall": the wall of ore blocks filling the view from
2.5 blocks, as when mining. "8 blocks": the same wall, about a third of the view. "Stone": a stone wall inside the
range, which pays the lookup alone. "Open": a hilltop with no ore in range.

| On − off | ore wall | 8 blocks | stone | open |
|---|---:|---:|---:|---:|
| Gem sparkles, as merged (4 runs) | +0.461 | +0.137 | +0.048 | +0.003 |
| Gem sparkles, now (3 runs) | +0.161 | +0.049 | +0.003 | +0.003 |
| Glowing ores (veins), as merged (1 run) | +0.425 | +0.179 | +0.082 | +0.004 |
| Glowing ores (veins), now (1 run) | +0.183 | +0.084 | +0.044 | −0.001 |
| Both, as merged (1 run) | +0.522 | +0.180 | +0.094 | +0.013 |
| Both, now (1 run) | +0.227 | +0.094 | +0.042 | +0.003 |

The whole frame with both effects off, medians of the runs (6 as merged, 5 now, alternated in time):

| | ore wall | 8 blocks | stone | open |
|---|---:|---:|---:|---:|
| As merged | 4.362 | 4.413 | 4.309 | 11.707 |
| Now | 4.315 | 4.372 | 4.258 | 11.490 |

The runs of the two builds don't overlap in the open view: 11.675 to 11.738 against 11.458 to 11.524.

What the +0.46 ms was. A test build returned early at each stage, one `mcopt.shade.dev` bit per stage, in one run at the
ore wall (off 4.332, everything on +0.497):

| Reached | on − off |
|---|---:|
| The lookup and its decoding, no call | +0.070 |
| The call to `soOreEffects`, returning at once | +0.358 |
| The mask tap, then return | +0.451 |
| Everything | +0.497 |

`soOreEffects` was a `noinline` call. Entering and leaving it cost +0.29 ms, more than the +0.14 ms of its work, as with
the water's detail helper (`WATER_M21.md`, m21c/m21d). Inlined it stays out of the way too: the terrain fragment is
faster with both effects off.

| Tried, gem sparkles on − off | ore wall | 8 blocks | stone |
|---|---:|---:|---:|
| `always_inline` and nothing else (2 runs) | +0.150 | +0.051 | +0.012 |
| Inlined, the grain's hash and pulse before the mask tap, so that only lit facets tap (3 runs) | +0.206 | +0.056 | +0.013 |
| Inlined, the tap first as merged, a second tap for the weight of lit facets only (kept, 3 runs) | +0.161 | +0.049 | +0.003 |

The hash before the tap lost: on an ore face about three pixels in four are rock, which the tap turns away for less than
the hash and the view term cost them.

### The three steps together, against `main`

`main` (45e486a) and the build with the one weight per grain, the sensitivity and the switch, alternated, three runs
each (9 on − off pairs a cell), the method above with a 64x pack. "On" is the strength at 100% on `main` and the switch
with the sensitivity at 0 now, like for like:

| | ore wall | 8 blocks | stone | open |
|---|---:|---:|---:|---:|
| The frame with the sparkles off, `main` | 4.348 | 4.413 | 4.311 | 11.714 |
| The frame with the sparkles off, now | 4.298 | 4.343 | 4.246 | 11.515 |
| On − off, `main` | +0.466 | +0.130 | +0.049 | +0.011 |
| On − off, now | +0.159 | +0.051 | +0.005 | +0.008 |
| Sensitivity 0 to 50%, now (1 run) | −0.003 | +0.011 | −0.024 | −0.001 |

With a torch in the hand (the copy of the bench that holds one in timed phases; one run a row, the last row two):

| | ore wall | 8 blocks | stone | open |
|---|---:|---:|---:|---:|
| On − off, `main` | +0.460 | +0.125 | +0.067 | −0.020 |
| On − off, now, the switch and its defaults | +0.152 | +0.049 | −0.011 | −0.010 |
| Sensitivity 0 to 50%, now | +0.009 | −0.002 | +0.002 | −0.004 |

Single pairs lie up to 0.1 ms from these medians, so the stone and open rows of the new build are zero within the
method. With the sparkles off the runs of the two builds overlap in none of the four views (in the open 11.705 to
11.744 against 11.508 to 11.540, at 8 blocks 4.397 to 4.426 against 4.342 to 4.350). The whole frame at the ore wall,
CPU included, in frames a second: 230 off and 207 on for `main`, 233 and 224 now.

Per frame the CPU side adds one float in `ShadeLook`'s block and, while the switch is on, three property reads: no
buffer, no texture, and no work on the render thread but the mask's build when the effect goes on.

Measured on an M1 Max only.

## Looking at it

Two shots never show the same sparkles, in one run or in two. The counts above came from a test build that pinned
the phase (`gemSparklePhase` in `ShadeLook.pack` set from a property) and switched the merged and the new sampling with
a `mcopt.shade.dev` bit, shot with `-Dmcbench.variantShots`. A pixel counted as sparkle light only by what it had over
the brightest pixel of the 3 x 3 neighbourhood in the shot with the effect off: the TAA leaves high-contrast texel edges
unsettled by a pixel from shot to shot, and a plain difference counts those as light.

The vein glow shares the function and the mask, so it was held against the build before the change, shot in the same
poses with the glow alone: the two builds differ there as two runs of one build do with every ore effect off (a mean
difference of 0.7 to 1.1 of 255, and the only clusters of pixels beyond that are the two torch flames).
