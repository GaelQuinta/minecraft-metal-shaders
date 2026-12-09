# Cave lighting

**Cave look** adds contrast to low-skylight terrain, broadens torch pools, and reduces the veil over cave detail.
Both controls are live under **Lighting → Torches and caves** in `ShadeOptions.java`.

| Key | Default | Range | Menu control |
|---|---:|---:|---|
| `mcopt.shade.caveLook` | 0 | 0–1 | **Cave look**. Zero preserves the previous picture bit for bit. |
| `mcopt.shade.caveGlow` | 1 | 0–2 | **Weak glowing blocks**. The weak diffuse contribution is 80% of default at 0, 100% at 1, and 200% at 2, in scene-linear light. |

`ShadeLook.java` (`pack`) requires Improved lighting, Overworld air, and normal vision. It uses the higher
of raw and 1.5 s smoothed eye skylight. The eye gate is full at levels 0–2 and fades to zero by 5, so the
look grows on entry and clears promptly in daylight. `shade_m2.metal` (`shadeCaveSurface`) also fades
diffuse changes with surface skylight from levels 0 to 5. Air and post effects follow the eye gate.

## Why caves looked flat

- **Exposure and floors.** `ShadeFrameUpdater.java` (`update`) sets the diffuse minimum from Brightness
  and **Cave light**. At zero eye skylight, Brightness 50%, and default Cave light, `ShadeFrame.java`
  (`updateAtmosphere`) computes `0.61 / sqrt(0.05 + 0.0125) ≈ 2.44` and caps it at 1.60. In Current,
  `ShadeLook.java` (`meterUp`) and `shade_post.metal` (`shade_exposure`) let the HDR histogram add up to
  +1.75 EV in a settled cave, for a ceiling of about 5.38× at default EV. Natural has a daytime
  reference floor and tighter meter bounds. The base SDR toe adds a 0.0025 display-linear black floor
  (`ShadeLook.java`, `pack`, and `shade_post.metal`, `shadeFinalEncode`). Together the diffuse fill and
  toe lift dark detail, while the exposed highlights can crowd into the tone shoulder.
- **Cool darks.** `shade_m2.metal` (`shadeLit2`) starts the zero-skylight minimum at RGB
  0.90/1.00/1.38. The dimmest pixels can blend up to 55% toward luma tinted by 0.72/0.88/1.30 at stock
  Purkinje strength (`shade_post.metal`, `shadeFinalScene`, and `shade_common.metal`, `shadeOutput`
  for LDR). Warm block light alongside that blue fill can make the mid-darks look magenta.
- **Face shade.** `ShadeFaceShadeMixin.java` (`mcopt$faceShadeOff`) flattens cardinal shade during
  meshing. The base factor in `shade_m2.metal` (`shadeLit2`) is 0.94 on east/west faces and 1.0 on
  the other axes, with additional Look2 side shading where applicable. Vanilla uses 0.5 down,
  0.6 east/west, 0.8 north/south, and 1.0 up. Baked AO remains in the vertex RGB used by
  `terrain_own.metal` (`shade_own_fs`).
- **Cave air and bloom.** The existing eye-skylight gate cuts sky and sun glow in sealed caves
  (`ShadeLook.java`, `pack`). Analytic haze and ground mist still supply optical depth for neutral cave
  scatter (`shade_m2.metal`, `shadeHazeInscatterFrom`, and `shade_post.metal`, `shadeHazeEdgeSlow`).
  Neutral scatter lifts dark texels, while the bloom mix in `shadeFinalScene` can soften local contrast.
- **Steep block-light tail.** The base `F(b) = (2.2 b^7 + 0.55 b^2.4) / 2.75` in `shade_m2.metal`
  (`shadeBlockCurve`) gives levels 4 and 8 about 0.8% and 5.4% of level-15 scene-linear radiance.
  The fringe therefore gets little light while the exposed core can bloom. Vanilla's corresponding
  lightmap values are about 8.3% and 22.2% before tint and Brightness lift, in display units.

## What full strength changes

These values apply at `caveLook=1` with eye and surface skylight at zero.

| Part | Full-strength behavior |
|---|---|
| Torch pool | `shade_m2.metal` (`shadeCaveTorchCurve`, `shadeCaveTorchTint`) takes the greater of the active curve and `b²(0.40 + 0.60b³) + 0.12b(1 − b)`, with `b` the normalized block light. Levels 4 and 8 reach at least 5.3% and 17.0% of peak. Torch RGB gains are 0.76/1.20/1.42. Held and dynamic lights share the tint through `shadeCaveDynamicColor` and use their own falloff. |
| Diffuse floor and toe | `shadeLit2` multiplies the existing minimum by RGB 0.58/0.56/0.30, giving a slight green bias at zero skylight. `ShadeLook.pack` keeps 28% of the base SDR toe (0.0007 display-linear before style scaling). The exposure reference and meter bounds stay the same. The meter can respond to the new radiance. |
| Dim-surface color | `shade_post.metal` (`shadeFinalScene`) and `shade_common.metal` (`shadeOutput`, LDR) fade the Purkinje shift to zero at 0.5 effective eye strength. |
| Faces and corners | `shadeLit2` blends 55% toward squared vanilla cardinal shade on non-thin, non-foliage surfaces. `terrain_own.metal` (`shadeOwnOther`) adds a diffuse multiplier of `AO × (0.5 + 0.5 AO)` on top of baked AO for neutral opaque vertex colors. Neutral material tint can enter that AO estimate. |
| Air | `ShadeLook.pack` retains 30% of analytic haze, ground mist, and fog glow, and 50% of the neutral cave-scatter coefficient. `shade_m2.metal` (`shadeCaveHazeDensity`) tapers in an extra density multiplier down to 0.65 on steep rays from 24 to 96 blocks. `shadeCaveAerialScale` keeps 25% of the outdoor aerial blend horizontally and 0% steeply down, after the existing sky gate. |
| Bloom and sharpen | `shade_post.metal` (`shadeFinalScene`) scales the bloom mix over geometry down to 45% at low bloom luma and restores it between 0.08 and 0.35 pre-exposed bloom luma. The existing clamped sharpen gains up to 50% on lit geometry, fading at near-black and on bright surfaces. A sharpen setting of zero still yields zero. |

## Weak emitters and torches

- `ColorLights.java` (`sourceOf`, `idOf`) tags non-flame emitters at levels 1–7, plus emissive cave
  vines with glow berries. Lichen, low-level amethyst, sculk catalysts, and magma use the weak class.
  Torches, lanterns, candles, flames, and lava use the ordinary class, including low-level flame sources.
- The existing fine RGBA8 volume holds ordinary and weak unboosted levels in the low and high nibbles
  of alpha. `ColorLights.java` (`near`, `emitCascade`) schedules the flood around both families,
  including torch-only sections. `colorlight.metal` (`shadeClSpreadSource`) propagates each maximum
  with cell dampening. `shadeClFineSources` decodes each tap before interpolating the two levels.
  Attribution uses the existing Colored lights module and up to eight exact fine-volume taps per
  lit cave vertex. The live Colored lights toggle controls RGB while Cave look can still use alpha.
- Baked UV2 drives weak spill through levels 0–7 in the absence of ordinary evidence. In
  `colorlight.metal` (`shadeClWeakCoverage`, `shadeColorLightAt`), ordinary light smoothly takes over as
  its estimate approaches the baked level, with a half-level allowance. An unsupported level above 7
  blends to the ordinary curve over one level. Confirmed stronger weak light extends the range for
  berries. At the fine-window edge the share blends toward the baked-level rule. The terrain fragment
  uses the interpolated share (`terrain_own.metal`, `shadeOwnOther`). An isolated pool falls off
  monotonically to zero weak contribution. Losing weak volume samples along that falloff leaves the
  baked weak tail in place. An established ordinary flood keeps the torch response through its fringe.
- `ShadePbr.java` (`atlasUploaded`) records the `minecraft:block/glow_lichen` sprite rectangle on each
  block atlas upload. `ShadeLook.pack` stores it in spare grade-matrix lanes. `shade_m2.metal`
  (`shadeCaveLichen`, `shadeCaveBlockResponse`) gives matching cutout faces the same level-7 self-light
  regardless of the sampled flood or baked levels below 7. Ordinary light blends in from baked levels
  7 to 8. **Weak glowing blocks** scales the lichen self-light and weak spill, with full weak weighting
  from 0.25 effective surface strength in a pure weak pool (`shadeCaveWeakBlend`).
- `shadeCaveWeakGlow` uses a fixed tint and a compressed high end for berries. **Torch light** and
  **Torch colour** leave the weak term alone, and `caveGlow` leaves the ordinary torch term alone.
  The shared auto-exposure can still react to changes elsewhere in the frame.

## Reverted approaches

Stacking a −0.75 EV ceiling cut, a 25% toe, a darker diffuse floor, and full squared face shading took
full-frame mean luma from 17.6 at `caveLook=0` to 4.9 at 1. The meter cut was removed and face shading
blended back. A later combination of stronger floor, toe, and scatter cuts crushed the image again,
to mean 5.7 at 0.75. Per-vertex confirmation also made level-7 lichen faces look like two different
materials and could invert a weak pool when confirmation disappeared. The visible pattern was a dark
diamond within about three blocks and a brighter band beyond. The sprite-based face response and
baked-level spill removed that dependency on continuous weak confirmation.

## In-game measurements

Noon, 1708×960 window, one run per table, live variant switches with a 10 s hold. Luma is measured in
8-bit sRGB. The earlier tuning sweep looks down into a cave with glow lichen spill.

| Cave look | Mean | p5 | p99 |
|---:|---:|---:|---:|
| 0 | 17.6 | 16 | 39 |
| 0.50 | 14.0 | 12 | 43 |
| 0.75 | 11.7 | 9 | 50 |
| 1 | 9.5 | 7 | 55 |

| Final comparison | Mean | p5 | p99 |
|---|---:|---:|---:|
| Same pose, Cave look 0.75, glow lichen spill, no torch | 9.5–9.6 | 8 | ~29 |
| Placed torch, Cave look 0.70, Torch light 30% | | | 177 |

The placed pool responded when **Torch light** went from 0% to 30%, and stayed the same at
`caveGlow=0` and `2`. Vanilla at the original pose averaged 9.4. Native resolution and DRS Auto gave
identical results at that pose, ruling out DRS as the source of the blur there.

## Checks

After building with JDK 25, run `tools/shade/lightingcheck/run.sh` on a Metal device. Look for these
cave-specific lines from the Java and GPU fixtures.

```text
OK live cave look, eye gate, exposure parity, black floor and exact reset
OK cave diffuse, sky-lit surface parity and unchanged GPU exposure bounds
OK weak emission and torch slider independence, and downward cave aerial blend
OK consistent level-7 lichen surfaces, weak glow minimum and ordinary light above level 7
OK cave source competition and live distance haze at an opening
```

For an in-game A/B, use `mcbench-run --windowed --window 1708x960 --scenes shots` with the dev instance
and shader jar, following [the benchmark harness](../../bench/HARNESS.md). Pass the following properties
space-separated in one quoted `--jvm` argument, replacing `POSE` with a fixed `x,y,z,yaw,pitch` looking down into a
lichen-lit cave. Keep all other settings fixed. Compare shadow p5, pool p99, the falloff to the fringe,
and adjoining lichen faces.

```text
-Dmcopt.shade=true
-Dmcbench.standardShots=false
-Dmcbench.variantHold=10
-Dmcbench.variantShots=cave@6000@POSE@clear@off:mcopt.shade.caveLook=0;mid:mcopt.shade.caveLook=0.5;high:mcopt.shade.caveLook=0.75;full:mcopt.shade.caveLook=1;reset:mcopt.shade.caveLook=0
```

For the torch check, repeat in the dev world with `-Dmcbench.variantSetup=setblock+X+Y+Z+minecraft:torch`
using a free block over a solid surface in view. Use `-Dmcbench.variantTeardown=setblock+X+Y+Z+minecraft:air`
to remove it. Keep Cave look at 0.7 in each variant and run these combinations at the same pose.

| Variant | `mcopt.shade.caveLook` | `mcopt.shade.user.torch` | `mcopt.shade.caveGlow` |
|---|---:|---:|---:|
| torch-off | 0.7 | 0 | 1 |
| torch-30 | 0.7 | 0.3 | 1 |
| glow-0 | 0.7 | 0.3 | 0 |
| glow-2 | 0.7 | 0.3 | 2 |

Compare the first pair for a torch response and the last pair for a stable torch pool. For the haze A/B,
toggle `mcopt.shade.user.distanceHaze` between 0 and 1 at a sealed downward pose and at a cave mouth.

## Cost

In game on an M1 Max (window 1708x960, vsync 60 Hz, noon, camera still), `mcbench.ab` alternating caveLook 0 and 0.7
in 8 s phases, three of each, GPU ms per frame (median of three): a lichen-lit cave 2.311 off, 2.319 on (+0.008); a cave
seen from above 2.991 off, 2.997 on (+0.006). Both inside the phase-to-phase spread (0.03-0.05 ms).

## Glowing ores: the bounce volume's reach

The Soft light style (and the walls' bounce in Veins) read a volume of ore light around the camera. It was 64^3 blocks
(`45e486a`: "the first flood" below), rebuilt whole (the seed and 4 steps) whenever its origin moved 4 blocks or any
section in it changed: the bounce ended ~27 blocks out, with a 5-block fade at the box's face that jumped as the box
stepped, so ores ~30 blocks ahead went dark when the player stepped back one block (PR #108 comment, 2026-12-08).

Now 144 x 96 x 144, stored by world position modulo the size (repeat sampler), origin snapped to 4 blocks across and 2 up,
faded by the distance from the eye: whole to 55.5 blocks across and gone at 63.5 (the Veins style shows an ore's own glow
to 64), whole to 35.5 blocks up and down and gone at 41.5. Short bands (8 and 6 blocks), so the light keeps its strength
nearly to the end. The ends are as far as the box allows: the eye's block sits at most 75 cells past the low face (49 up),
the last 4 cells before a face miss the ores beyond it, and the linear filter reads half a cell further. The fine window,
whose block ids the flood reads, allows 226 across and 98 up at most.

The volume's numbers (size, steps of the origin, decay, cut, range) are `SHADE_CL_ORE_*` in colorlight.metal and nowhere
else. `OreVolume` (no game classes) reads them from the shader's text, checks that they agree and that the box fits the
fine window, and gives the native side the size and the step count with each update.

### What a frame floods

Only what changed (`OreVolume.update`): the slab that came into the box, with the 4 blocks of the old box its ores reach,
and the blocks around a change the flood can tell. `ColorLights` compares a section's ids before and after each read: an
ore, a block that stops light or dims it by 2 or more count; a torch, a crop, water (it dims by 1: a division by one) or
light data alone don't, and flood nothing. One changed block floods the 9^3 blocks around it, a section changed all over
24^3; at most 8 changes a frame, the rest wait. The whole box is flooded only when Glowing ores turns on, when the first
ore comes into a box that had none, on another level, on a jump of half the box, or when over 64 sections changed at once.

### The flood's rule

The first flood's light is its 4 steps: every ore lights 4 blocks, each channel at 0.56^k of its colour. A flood in place,
of a region at a time, can't count steps for the whole box: its result has to be the one fixed point of a rule, with
nothing depending on anything further than the regions reach. It runs on a 3D checkerboard (a step writes one colour and
reads the other, so no thread reads a cell another writes), RANGE + 1 steps a region.

A cell holds the larger, per channel, of two lights:

- the nearest ore's, counted in blocks: its colour times 0.56 per block, 4 blocks far whatever its strength. Alpha carries
  the count and the ore's kind (of two ores as near, the later in `SHADE_CL_ORE_COLOR`);
- its brightest neighbour's times 0.56, per channel none once under 0.06 (no channel passes 4 blocks: 0.56^5 is under it).
  This is how the lights of different ores mix.

A first version of this change, never merged, had the cut alone, and the cut is not the 4 steps: it took a block or more
off every channel under 0.61, which is most of the table. Iron (0.46, 0.38, 0.30) ended 3 blocks out and its blue 2, so
its light was smaller and yellow; redstone's blue never left the ore; diamond's red ended at 2 blocks. In the check's cave
26 498 of the 44 351 cells lit by one kind of ore differed from the first flood's rule, by up to 15/255. In game, in a
cave, looking up at ores a few blocks away (all inside either volume), `mcopt.shade.oreGlow` 0 and 2 shot in one session,
the pixels of the 2706x1440 frame the ores light and the sum of on - off over it: the first flood 553 900-554 800 pixels
and 33.9-36.4 M (3 runs); the cut alone 458 100-458 700 and 30.0-31.3 M, its blue a quarter down (4 runs); now
556 800-557 500 and 34.4-36.7 M (3 runs).

With the counted light every cell lit by one kind of ore holds the first flood's light (to 1/255: 8 bits a step there, one
rounding here). Where kinds mix, or behind a block that dims by 2 or more, a cell can hold up to the cut less of the
further ore's weak channels: 1 025 of 4 357 such cells in the check's cave (2% of the rock is ore, of ten kinds at random:
far more mixed than a real cave). Never more light than the first flood's rule.

Rules that don't work, for the next attempt: a count per channel with the brightest light first lets a bright light on its
last block hide a dimmer one that had blocks left, so a change reaches 2 x RANGE - 1 blocks (regions of 15^3 a block); the
nearest ore first, alone, parts the colours between ores where they should mix; a lower cut alone lets the bright channels
run on (0.02 keeps iron's blue and takes the range to 6: slabs 10 thick and 7 steps, and 2 blocks less reach).

### Traps met on the way

- The kernel reads its update as plain ints: a region takes 6 of them, so every other region sits where an `int4`, which
  needs a multiple of 16 bytes, can't be read.
- The terrain's distance test is the sphere around the fade's cylinder (`SHADE_CL_ORE_FAR_SQ`), and only spares far
  terrain the call. A smaller sphere (56 blocks, at first) ends the light on a hard edge, at up to a quarter of its
  strength, on surfaces far away and well above or below the eye.
- The fade is measured from the eye. From the camera's block the far band steps, by up to ~19%, each time the player
  crosses a block.

### The check

`tools/shade/orevolume/run.sh` (after a build; last line `orevolume: ALL OK`) runs the mod's own `OreVolume` and the real
kernel outside the game: `Scenario.java` plays `ColorLights`' part on a synthetic cave (a window of sections that follows
the camera, sections read late) and floods the box itself by the first flood's rule; `orevolume.m` floods each update as
`mcdynlight.m` binds it. It proves, wherever the shading can read the volume:

- partial updates leave it as a flood of the whole box would, alpha included: a walk, single steps of the box, blocks
  mined and placed, whole sections, more changes than a frame floods, a jump, a random flight of 240 frames;
- it holds the first flood's light where one kind of ore lights a cell, at most the cut less elsewhere, none where that
  rule is dark;
- the shading returns each lit cell's value at that cell's place, and its light is whole and gone where the sums say.

It fails when the code is broken on purpose: regions reaching 3 blocks, 4 steps, the fade ending a block later, changes
of dimming blocks ignored, the cut alone, the counted light passing what dims light, the counted light a block further.
`run.sh SX SY SZ` tries another size.

### Cost

GPU per update on an M1 Max, medians of 31, three rounds (the counted light costs the whole box 3% over the cut alone,
0.71 ms, and the partial updates nothing that shows):

| Update | Cells | ms |
|---|---:|---:|
| the whole box | 1 990 656 | 0.73 |
| the box steps 4 blocks across | 110 592 | 0.12-0.14 |
| the box steps 2 blocks up | 124 416 | 0.09-0.15 |
| one block changed | 729 | 0.03 |
| a section changed all over | 13 824 | 0.07 |
| eight changes in a frame (the most) | 5 832 to 110 592 | 0.27-0.32 |

The first flood: 0.24 ms for its 64^3, every 4 blocks walked and every block changed in the box. A dispatch costs ~6 us
whatever its size (48 of them for eight changes), which is what a small region costs. Other sizes, same machine, with the
cut alone: 128 x 64 x 128 whole 0.33-0.64 ms; 160 x 96 x 160 whole 0.90, a step across 0.15 (whole to 63.5 blocks);
192 x 96 x 192 whole 1.28, a step 0.18 (whole to 79.5). VRAM: one 8 MB texture while Glowing ores is on (the first flood:
2 x 1 MB), allocated with the first whole flood and released at 0%.

In game (2026-12-09, M1 Max, window 1920x1022 pt = 2706x1440; render distance 32, a 64x resource pack, Cave look 0.7,
cave light 1.2, `oreGlow` 2, style soft; `mcopt.shade.drs=false`): the cave of the screenshots in PR #108's comment (ores
placed by hand, from a few blocks away to past the first flood's reach), `mcbench.ab` still pose, 10 s phases alternating
`oreGlow` 0 and 2 three times a run, the jars alternated. GPU ms per frame, on minus off (the camera still: no volume
update):

| | Runs | Phases | Median | Quartiles |
|---|---:|---:|---:|---|
| main `45e486a` (64^3) | 5 | 15 | +0.048 | +0.037 to +0.051 |
| the first version (128 x 64 x 128, the cut alone) | 3 | 9 | +0.069 | +0.048 to +0.074 |
| now (144 x 96 x 144) | 6 | 18 | +0.055 | +0.045 to +0.062 |

On a 4.2-4.4 ms frame: +0.007 ms over main, inside the spread of the phases, for a quarter more lit pixels: in that pose
the ores light 260 000 pixels with main and 327 000 now (274 000 with the cut alone); 20 blocks back, 192 000 and 266 000.
1% lows unchanged within noise.

With vanilla textures, one run a build (the pull request's pictures): at the second pose of PR #108's comment the ores
light 290 650 pixels with main and 356 808 now in the Soft style, 249 533 and 299 268 in Veins, whose own glow showed that
far already, without its bounce; 10 blocks further back 579 068 and 656 501 (Veins 528 580 and 589 717); looking up at
ores a few blocks away 546 487 and 550 354 (Veins 463 251 and 465 200), the same picture but for one far surface at the
frame's edge.

At the world's join the box is flooded whole 5 times while its sections stream in (0.73 ms each), then 320 to 360 regions,
8 a frame at most (0.3 ms): 13 M cells in the first 600 frames. Standing still nothing is flooded and no section is read:
the coloured lights' log line (`mcopt.shade.coloredLights.logEvery`) now ends with the ore volume's counts.

A block changed in game (a server command sets a diamond ore on the floor 5 blocks ahead, Glowing ores on): the log counts
1 section read again and 1 region of 729 cells, and the picture is the one a flood of the whole box gives (Glowing ores
off, then on): no pixel further than 13/255. Taken away the same way, 12 pixels of the frame differ by more than 8/255
from the whole flood's picture, and the cave is as it was.

Not built: ore light in the Soft style beyond the volume's reach (the Veins style's own glow ends at 64 blocks too).

## Open points

- Custom models that replace the lichen sprite fall back to the spill path.
- Eye-gated post effects can reach outdoor surfaces seen through a cave mouth.
- The distance-haze change looking down was imperceptible in the test caves. The existing sky gate
  can zero the aerial term in a sealed cave, while analytic haze and mist use separate controls.
