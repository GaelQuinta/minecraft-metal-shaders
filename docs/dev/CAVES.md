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

## Open points

- Custom models that replace the lichen sprite fall back to the spill path.
- Eye-gated post effects can reach outdoor surfaces seen through a cave mouth.
- The distance-haze change looking down was imperceptible in the test caves. The existing sky gate
  can zero the aerial term in a sealed cave, while analytic haze and mist use separate controls.
