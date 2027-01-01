# 3D grass, 3D plants and trampling

Working note for the 3D grass blades, the 3D short and tall grass, and how vegetation reacts to what walks through it.
Tested in game by the project's user on an Apple M4 (Minecraft 26.3, Fabric). No frame-time measurements are recorded here.

## Map of the code

Paths are under `metal/src/main/`.

| Part | Java (`java/mcopt/metal/shade/`) | Native (`native/`) | Shader (`resources/mcopt/`) |
|---|---|---|---|
| Grass blades | `ShadeGrass` | `mcgrass.m` | `shade/grass.metal` |
| 3D plants | `ShadePlants` | `mcgrass.m` | `shade/plants.metal` |
| Wind and live pushers | `ShadeFoliage` | `mcown.m` | `own/terrain.metal` (`ownSway`) |
| Trample map | `TrampleMap` | ring buffers in `mcown.m`, `mcgrass.m` | `swayTrample` in each sway shader |
| Ray-traced plant pose | | `mcgipixel.m`, `mcgipixelmeadow.h` | `shade/ptgi_plant_sway.metal` |
| Plant shadow casting | `shadow/ShadowNative`, `shadow/ShadowPass` | `mcgrass.m` (`mc_flora_cast`), `mcshadow.m` | `plants_cast_*` |

The grass and plant shader libraries are compiled **at run time** from `ShadeMsl.prelude()` plus the `.metal` file. A
compile error does not stop the build: the feature switches itself off and the log says why (search for `grass shader`).

## Grass blades

- One instance per exposed grass block, scanned in `ShadeGrass`. Blades are built in the vertex shader.
- Toward a side with a neighbouring grass block, blades use their raw random position, so they reach the border and
  meadows have no seams. On exposed sides they stay inset.
- Three detail tiers by distance (`lod1`, `lod2`, `lodScale`, `fadeStart`).
- Colour: biome tint, per-blade brightness, and a very subtle hue drift (per blade plus broad patches).
- The block under a blade darkens it the same way: vanilla-style corner AO is computed per block in Java and blended at
  the blade's root, with the extra night and cave strength the terrain uses. Screen-space AO is **not** applied: `aoPrev`
  only exists with `SHADE_AO`, which this library does not define.

### The instance's `y` word

| Bits | Content |
|---|---|
| 0..13 | relative Y (signed) |
| 14..15, 18..23 | corner AO, 2 bits per top corner |
| 16..17 | short or tall grass beside or on the block |
| 24..31 | neighbour grass count and edge mask (-X, +X, -Z, +Z) |

## Shadows

- **Blades** do not cast into the shadow map. Each near-tier blade draws a very soft oval on its block, multiplied onto
  the picture. It is round under a high sun, stretches away from a low one, is fainter where the ground is already
  shaded, and is trimmed at exposed edges. Each oval's strength follows the blade count, so density does not change how
  dark a meadow looks (the `0.26` in `float each`).
- **3D plants** cast real shadows into the near cascade. The pass replays the previous frame's plant draws, shifted by
  how far the camera moved, and writes every other texel so that filtering softens them. Plants outside the view were
  not drawn, so they cast nothing.

Cast blade shadows were tried and rejected: noisy and not worth their cost.

## Trampling

Each kind of vegetation has its own style: `normal` (no memory), `springy` (swings back and forth for about 1.4 s) or
`trampled` (stays down, then rises over `recover` seconds).

Two inputs reach the shaders:

1. **Live pushers**: the nearest living entities (the local player always included), eased in and out in Java so that
   nothing pops. Their sideways push fades to zero at the centre, so a blade does not flip sides as something passes over.
2. **Trample map**: 96 x 96 cells of half a block around the camera, world anchored and wrapping. Every living thing on
   the ground stamps it. A vertex reads the four cells around it, so trail length and herd size cost the GPU nothing extra.
   Players press a slightly wider area, last about 40 % longer, and mobs do not overwrite their fresh footprints.

Dropped items, arrows and vehicles do not trample.

### `ShadeSway` layout

The struct is declared **four times** (`terrain.metal`, `ptgi_plant_sway.metal`, `grass.metal`, `plants.metal`). Change all
of them, plus every size constant, together:

| Offset | Content |
|---|---|
| 0 | wind phases, direction, amplitudes, info |
| 64 | `push[32]` |
| 576 | `pushH[8]` |
| 704 | `leafPhase` |
| 720 | `trample`: style, recover seconds, camera position in cells |
| 736 | `map[9216]`, `uint2` each: age as float; push x, z and height as int8, strength as uint8 |

Total: **74464 bytes**. Where the size is repeated: `TrampleMap.BYTES`, `OWN_SWAY_BYTES` (`mcown.m`), `GI_SWAY_BYTES`
(`mcgicapture.m`), `restFrame` (`mcgipixel.m`) and `mcgipixelmeadow.h`.

It is too large for `setBytes`, so each upload uses a ring of shared buffers. Do not go back to `setBytes`.

## Lighting

Blades and plants use the terrain's lighting, plus the three things it needs to add itself:

- the dynamic light volume (held items, burning mobs, dropped glowing items), bound by `mc_dl_bind_render`;
- the coloured light volume, sampled per vertex;
- a warmer plant albedo under flame light (`shadeEmberAlbedo`), so the light's tint shows over the green. Lights with
  their own colour, such as soul fire, keep the plant's colour.

## Settings

Read live. Prefix `mcopt.shade.`

| Key | Default | Meaning |
|---|---|---|
| `grass` | off | 3D blades |
| `grass.distance` / `.density` | 36 / 32 | draw distance in blocks, blades per block (4 to 64) |
| `grass.height` / `.width` / `.bend` / `.variation` | 1 | blade shape |
| `grass.style` | `tapered` | blade style |
| `grass.wind` / `.push` / `.pushRadius` | 1 | wind and push strength, push reach |
| `grass.shadows` | true | blade shadows, including the ovals |
| `grass.underPlants` / `.underSnow` | true / false | where blades also grow |
| `grass.debugLod` | false | colour the detail tiers |
| `plants` | off | 3D short and tall grass |
| `plants.density` / `.distance` / `.seed` | 0.7 / 80 / 1 | amount, draw distance, variation seed |
| `plants.shortType` / `.tallType` | `auto` | force one species |
| `plants.deform` | true | false: blades swing as stiff pieces, textures unwarped |
| `plants.detail` / `.detailDistance` / `.simple` | `auto` / 1 / false | level of detail |
| `foliage.pushStyle`, `plants3d.pushStyle`, `grass3d.pushStyle` | `normal` | trampling style: vanilla foliage, 3D plants, blades |
| `foliage.recover` | 10 | seconds for trampled vegetation to rise (2 to 60); not in the menu |
| `flora.castShadows` | true | 3D plants cast shadows |

Note the two spellings: most settings are `grass.*` and `plants.*`, but the trampling styles are `grass3d` and `plants3d`.

## Checklist after a change

The shaders can only be checked on a Mac, so after a full rebuild and restart:

1. Log: no `grass shader` or plant pipeline errors.
2. Meadow at noon and at sunset: ovals under blades, shadows from plants.
3. Walk, jump and circle in each trampling style; let animals cross your trail.
4. Night: torch, soul torch and redstone torch, held and placed; compare blades with the ground under them.
5. A wall on a grass field: blades darken at its foot.
6. FPS in a dense meadow, compared with the previous build.
