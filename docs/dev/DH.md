# Distant Horizons terrain and water: the border with the chunks

Issue #116: a line where the game's chunks end and DH's terrain begins. On `main`, 9c99b87c already matches the far
water's Fresnel and roughness to the near water's, gives the far sea the near water's deep-water limit (from the view
angle and the distance) and gives DH terrain the outer-cascade sky-light shadow. What this note adds sits on top of that.
There are three switches, all on by default and all live. They are in the menu (Distant Horizons, "Edge with distant
terrain") and are read each frame through `ShadeLook.dhFlags`.

| Key | Default | Behaviour |
| --- | --- | --- |
| `mcopt.shade.dh.grass` | true | DH's green grass tops get the light of a crossed grass blade, fading out over 190–360 blocks. |
| `mcopt.shade.dh.absorption` | true | DH water absorbs along the real path down to its bed, as the near water does (direct mode). |
| `mcopt.shade.dh.shore` | true | Where the near water's ray runs off the end of the last chunk's mesh, the DH surface behind it is used. |
| `mcopt.shade.dh.debug` | 0 | 1: DH opaque magenta, DH translucent cyan, near water over full coverage green. 2: up faces and thin cutouts green on both meshes. |

The flags are bits 1–5 of `ShadeLook.user1.y` (`shadeDh`). Bit 0 stays the far water's screen-space switch, which every
reader tests as `int(user1.y) & 1`. Absorption and shore need `mcopt.shade.dh.water` (startup) as well.

## Reproducing the line

Minecraft 26.3, DH 3.3.4, Balanced, 8 chunks, M1 Max. The framebuffer is 2560 × 1440 and the world is drawn at a fixed
render scale of 0.8. Exposure is fixed and the clouds are frozen. Use same-session variant shots
(`-Dmcbench.variantShots`). Settle with three warm-up shots, because DH streams its finer mesh for a while after a
teleport. Feet positions in the bench's test world at 6000 ticks:

| Pose | x, y, z | yaw, pitch |
| --- | --- | --- |
| seam | 1494.797, 110, -1327.633 | -38.3, 14.2 |
| water | 1494.797, 110, -1327.633 | -10, 22 |
| sea | 1795, 82, -1365 | -88, 12 |

## What makes the line

The LOD clip lies mostly under the chunks, so the visible line follows the last chunk faces drawn over DH.

- **Grass.** DH folds short grass into the colour of the block under it, so its tops are a flat, paler green. In the
  seam pose, leaving the crossed cutouts out of the chunks dropped the step on matched tops from 8.04 to 2.19 levels.
  Shadows, fog and the TAA history moved it by well under a level each. DH tags those tops UNKNOWN (0), while bare turf
  is GRASS (13). The light of a diagonal blade in the middle of each green cell restores most of the missing contrast.
  A plain square or a weaker blend left a visible change in the size and weight of the tufts.
- **Water.** DH's water has no bed depth, so `main` estimates it from the view angle and distance. A river that is
  shallow far away reads as deep there and milky at the line. In direct mode the far fade only asks whether DH's alpha
  is positive, so DH's opaque pass can carry the bed's world height in alpha codes 1–254 (y −64..189). DH water (12)
  reads that attachment in place (`[[color(0)]]`). The vertical depth and the slant path through it (divided by the
  downward view cosine) give the bed's transmission and the in-scatter, with `shadeWaterExtinction` / `shadeWaterScatter`
  shared with `water.metal` (now in `shade_m2.metal`). The tint estimate makes up for the grey sprite mean with a factor
  of 1.45. A 1.5-block minimum depth keeps the sand visible without bright steps. Lakes above y 188 and the bridge
  keep `main`'s estimate.
- **Shore.** Below a shallow surface in the last chunk, the near water's ray reaches the end of the mesh and finds no
  bed: a strip of deep-water colour several pixels wide. On 26.4, `dh_composite` marks fully covered LOD pixels with a
  negative HDR alpha. Mode 1 writes -1 and preserves leaf sway tags (> 1.5). Mode 2 writes the negative reciprocal
  distance directly to half precision, so the shore allows up to `d / 2047` blocks for rounding when recovering the
  distance. The generated path (`mcopt.shade.dh.direct=false`) skips the lookup. `terrain_own.metal` takes the covered DH surface
  where the near water has no opaque depth behind it, and undoes the height haze the final pass adds back.
  In mode 2 the distance tells DH's water, on the same surface and taken whole, from DH's bed or an underwater wall behind
  it. Those were drawn dry and sharp over the near water of a deep lake. They now fade with the water in front of them,
  along the same path and extinction as a bed of the near mesh.
  Mode 1 (no TAA) carries no distance and still takes any covered surface.

The material test is a proxy. It cannot give exact plant geometry, shadows past the cascades or real depth for
reflected terrain. Water sprite brightness depends on the resource pack.

## Numbers

Each number is the mean on the DH side minus the mean on the chunk side of one screenshot. The pairs are 4–14 pixels
above and below the coverage boundary (1–4 for water), with Y on 8-bit RGB (0.2126, 0.7152, 0.0722). Same session, vanilla
textures, all three switches off (= `main`) against on:

| Band | Pairs | Y off → on |
| --- | ---: | ---: |
| seam tops | 4813 | +9.67 → +4.90 |
| water tops | 5121 | +9.16 → +4.08 |
| seam channel | 395 | +4.05 → +2.26 |
| water channel | 377 | +4.30 → +2.28 |
| seam river | 1075 | +11.89 → +7.39 |
| water river | 954 | +11.13 → +6.76 |
| sea | 6000 | −1.44 → +3.44 (a repeat: +1.65) |

Repeating a variant moves the sea by up to ~2 levels, so there the change is within the noise. `main` already fixed the
sea. What absorption still does there is remove the blue channel's step (−5.0 → +1.1).

Each switch alone, in another session with a 64× resource pack (Y, seam pose / water pose):

| Switch | Tops | River |
| --- | --- | --- |
| all off | 7.63 / 6.98 | 11.40 / 10.46 |
| grass | 3.02 / 2.21 | 11.52 / 10.46 |
| absorption | 7.62 / 6.98 | 8.92 / 7.57 |
| shore | 7.68 / 7.03 | 4.01 / 3.67 |
| all on | 2.99 / 2.20 | 7.19 / 6.48 |

The shore alone gives the smallest river number because it pales the last near stretch toward the far water.
Absorption shows the far river's sandy bed, which lifts the far side again. Together they look the most continuous.

## Cost

Three sessions on AC power, M1 Max, 2560 × 1440 at 0.8, nothing else on the GPU. Each pose had four 5-second phases
(off, on, on, off; reversed in the middle session). The table gives the median GPU ms per frame per setting in each
session, then the median across sessions. Both settings run the same build.

| Pose | Off (ms) | On (ms) | Paired cost per session (ms) |
| --- | ---: | ---: | --- |
| seam | 13.501 | 13.598 | +0.149, +0.098, +0.022 |
| water | 13.631 | 13.841 | +0.210, +0.189, +0.255 |
| sea | 15.762 | 15.954 | +0.210, +0.180, +0.168 |

That table measured the work behind the keys, inside one build, and missed what the code costs by being compiled
in. The grass's second `shadeLit2` call in the opaque DH fragment raised its registers so much that every DH pixel got
slower, key on or off: at the shore pose of `WEATHER.md` (1795, 74, −1365, yaw 107, pitch −8, time 1500, clouds frozen
at 0.6, exposure fixed, uncapped frame rate) upstream main 58f447ac drew a frame in 16.84 ms (median of three
launches; 17.80, 16.84, 16.77), against 10.59 ms just before #129 was merged, and switching the three keys off left it
at 18.9 ms in one launch. The grass now derives the blade's light from the up face's own light: `dhGrassLight` adds
the terms that differ (sun N·L, side ambient, warm fill, the face factor and the blades' sheen) to the face's result,
which is the second call's result except for the fantasy look's twilight fill.

| Build, same pose | GPU ms per frame, no bow (launches) | Median |
| --- | --- | ---: |
| main 58f447ac | 17.80, 16.84, 16.77 | 16.84 |
| main without the grass block | 10.78, 10.88, 10.88 | 10.88 |
| this fix | 11.61, 10.80, 10.94, 10.92 | 10.93 |

The grass's look is unchanged: the mean change it makes to the DH grass pixels (on minus off, in one launch for each
build, four poses) agreed between main and the fix within 0.5 of a display level per channel. The bed read in the
translucent pass and the shore's lookup cost about 0.3 ms together (main with all three removed: 10.50 ms).

## Open

- A DH water fragment over another translucent DH surface (ice, the side of a fall) reads that surface's alpha as a
  bed code, which can make shallow-looking patches. Its frequency is not measured.
- With blindness or the border fog, the shore's DH surface is fogged twice.
- With DH's dithered hand-over to the chunks (its fragment uniform `dither`), the band can lose the bed code where
  DH's opaque surfaces overdraw.
- The far water still mirrors no terrain.
