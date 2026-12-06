# The cloudlike fog module

A volumetric medium over the valleys, built out of the cumulus pipeline itself: `fog.metal`'s density is `clouds.metal`'s
`cloudDensity` (the weather map's cells with their `core` falloff, the egg-shaped vertical profile, the billow and detail
erosion weighted by how thin the medium is, the edge sharpening with height) moved from the sky's cloud slab to a band
over the valleys. The light is the cloud module's scattering model: multiple-scattering octaves of a forward lobe, the
powder term, the sky's diffuse fill. Its extinction multiplies the scene, so it restricts vision the way clouds do.

That reuse is the point. Two earlier attempts hand-rolled a density that merely resembled cloud (noise eroded by a height
profile) and both read as haze, because the cloud look is not "noise in the air" - it is that specific construction, and in
particular the weather map's cells, which are what give a cloud an EDGE. Noise alone cannot make an edge. The one thing
that had to change is the map's frequency: its cells are ~250 blocks wide, so across a fog band it is a constant; sampled at
8x (`mcopt.shade.fog.weatherScale`) they are ~31 blocks and a valley holds a few distinct banks.

## The two fog systems, and who owns the distance

There are two fog systems in the look, and only one of them can own the distance at a time:

- the **analytic haze** (`ShadeLook`: a Rayleigh-like exponential layer, plus the low **ground mist**): what the look always
  had, and what the module replaces;
- the **march** (this module): a real medium with banks, wisps and its own light.

`ShadeFog.weight()` says how far the module owns the distance, 0..1, and `ShadeLook.pack` scales the analytic haze down by
it. It is 0 whenever the module is not the fog (off, another dimension, the game's own fog in force, no clouds to shape it):
then the analytic haze is exactly as it was before the module existed.

The weight does **not** follow the march's density any more. It used to, so that a low sigma would not snap the analytic
haze off while the march added almost nothing; but that made a thin bank - or a fog burnt off at 9 am - hand the distance
back to a haze nobody had been seeing, so the fog vanished and a veil appeared in its place. Now the module either owns the
distance or it does not.

The one term left is geometric: the march only covers ONE SLAB of air, so it can only fog what it can see. From 100 blocks
above the deck it tints the band below and nothing else, and the far field would be clear; from well below the floor it is
the same. So the ownership fades out as the camera leaves the band (24 blocks above its top, 16 below its floor) and the
analytic haze takes the distance back smoothly rather than in one step. `mcopt.shade.fog.hazeResidual` is the player's share
of both behaviours.

## The band

The band is **world-anchored**: `bandFloor .. bandFloor + bandLid`, the same slab of air for every pixel and every ray, so
fog does not change when you climb and looking up sees the same medium as looking down. The floor sits ON the water
(`SEA + 1`, y 64), not under it: the densest part of every bank is the flat base at the floor, and at `SEA - 4` (y 59) that
base rendered inside the water column, so looking at a river you saw fog filling the water.

There is deliberately no test on the camera's y in the pass. The old ground-anchored band - one stacked on each pixel's
surface - needed one, to stop it filling the water column; a world-anchored slab does not. The march's own clip decides
what a ray crosses: above the band you look down into it, inside it you are in the fog, below it you see the layer overhead.

The per-pixel depth probe survives only as a bounded **2x hollow gain**: a floor sitting below its surroundings gathers up
to twice as much. The daylight gate keeps it out of caves (a cave's sky light at the eye is ~0) while a valley in the open
stays full. It cannot relocate the band.

## The burn-off

`ShadeLook.fogBurn` is the shape: 1 from dusk through the early morning, down to 0 as the sun climbs (gone by 22 degrees
of sun), and back from dusk, so an evening fog forms rather than switching on at sunset. Only the RISING side burns: the sun
is losing its heat on the way down, and a fog that has formed stays. Rain holds it (the ground does not warm) - up to 60 %
of the fog survives.

The module turns it into the medium thinning in the order a real bank goes:

1. the weather map's **coverage** falls first, so the sheet breaks into a few separate wisps and **SHRINKS** rather than
   merely fading - a small patch of fog is still opaque where you look through it, so area goes before density;
2. the **erosion** climbs, so what is left is torn into tongues rather than being a smaller copy of the bank;
3. the **density** is the last thing to go (`smoothstep(0, 0.45, burn)`): still whole at half burn, gone in the final
   quarter.

Multiplying the density by the fall in area as well would thin the banks and shrink them at the same time, and the burn
would read as a fade instead of as banks breaking up.

## The modes

`mcopt.shade.fog.mode` is live (the settings screen switches it without a restart - unlike the module's own flag
`mcopt.shade.fog`, which is a startup one because the pass's pipelines are built at setup):

| mode | what runs |
|---|---|
| `volumetric` | the march. The analytic haze stands down (the scene is already fogged by the march's own extinction, and letting both run would put two extinctions on the far field). The ground mist stays: it is the low mist in the valleys, not the haze's distance. |
| `classic` | neither. The analytic haze and the ground mist are the fog, exactly as the look was tuned around. Cheap. |
| `off` | nothing. No shader fog and no ground mist. |

"Classic" is not "the module off": with the module off the analytic haze takes the distance back, which is exactly the
classic look, but the module's own pass would still be encoded. Classic runs neither.

## Where the numbers live

**`FogDefaults` is the single source.** Every knob the module reads is there with its default and the range it clamps to,
and so is every knob the settings screen shows: the screen builds its slider from the same entry, so there is only one
number to be wrong about. A slider whose default differed from the module's own would show one number and the shader would
use another, and nothing would say so.

The two agree by construction, not by convention:

- a slider's positions map onto the key's own unit, and the module's clamp range always CONTAINS what the slider can
  write - so the shader never silently clips a value the player chose;
- the slider's default position is the one whose value is the default.

`FogModeCheck` (in `tools/shade/regression127/`) re-derives both from the menu's own options and fails if they stop
holding, at EVERY slider position, round-tripped through the property. It is the thing that fails when one side is changed
and the other is not.

## The keys

| key | default | range | what it does |
|---|---|---|---|
| `mcopt.shade.fog.mode` | `volumetric` | - | the three modes above |
| `mcopt.shade.fog.sigma` | 0.13 | 0..0.6 | extinction at density 1, 1/block, before the player's haze slider. The one thickness knob: T = exp(-sigma x distance) through a fully dense bank, so 0.13 is T 0.07 at 20 blocks. |
| `mcopt.shade.fog.coverage` | 0.72 | 0.05..0.95 | how much of the weather map holds a bank. |
| `mcopt.shade.fog.type` | 0.15 | 0..1 | the cloud type: 0 = a flat deck, 1 = towering. Low keeps the banks flat with only their cores standing up. |
| `mcopt.shade.fog.base` | +1 over sea level | -64..128 | the band's floor, as an offset from sea level. The screen shows the absolute height (y 64). |
| `mcopt.shade.fog.lid` | 22 | 4..200 | the band's thickness in blocks. A fog deck, not a cloud column. |
| `mcopt.shade.fog.burnOff` | 1 | 0..1 | how far the dawn fog burns off. 0 = a fog that stays all day. |
| `mcopt.shade.fog.hazeResidual` | 0 | 0..1 | how much of the analytic haze survives once the fog has taken the distance over. 0 = the marcher is the only fog, which is the point. |
| `mcopt.shade.fog.scale` | 0.5 | 0.125..1 | the march resolution against the render target. The medium is large and soft, so a half is plenty. |
| `mcopt.shade.fog.steps` | 24 | 4..96 | the most march samples per pixel. A ray that crosses less of the band uses fewer. |
| `mcopt.shade.fog.weatherScale` | 8 | 1..32 | the cumulus weather map's frequency multiplier. The single most important number for "does it look like clouds". |
| `mcopt.shade.fog.billowScale` | 1 | 0.25..8 | the billow noise's scale. |
| `mcopt.shade.fog.erosion` | 0.75 | 0..1 | how hard the billows eat the thin edges. |
| `mcopt.shade.fog.wisps` | 0.55 | 0..1 | the same for the fine layer. |
| `mcopt.shade.fog.edge` | 1 | 0.25..3 | the density edges' exponent, before the height-dependent sharpening. |
| `mcopt.shade.fog.detailScale` | 1 | 0.25..8 | the fine noise's scale. |
| `mcopt.shade.fog.blend` | 0.85 | 0..0.98 | the temporal history's weight. 0 draws the raw march (noisier, but a valid A/B). |
| `mcopt.shade.fog.daylight` | 0.25 | 0..1 | the daylight gate that keeps the medium out of caves. 0 disables the test. |
| `mcopt.shade.fog.valleyRadius` | 28 | 8..96 | the depth probe's radius: how wide a hollow has to be to gather the extra density. |
| `mcopt.shade.fog.near` | 2 | 0..32 | where the march starts, blocks from the camera. |
| `mcopt.shade.fog.dist` | 0 | 0..512 | how far the march runs, blocks. 0 = the render distance's fog end. |

## Notes

- Both density textures come from the cloud module, so **without the clouds there is no field to march**: the fog stays idle
  and logs why, and the analytic haze keeps the distance.
- The composite applies `scene * T + S` in place to the HDR world target, which is exactly what the VL fold does later to
  the same target; the two therefore compose in either order and the final pass grades one already-fogged scene. That is
  why this module needs no slot in `ShadePost.setVolumetric`.
- The hook is registered once and then runs EVERY frame, so its own guard (`if (!owns) return;`) matters: without it the
  pass would run in lava, with the medium composited on top of the lava fog and the analytic haze back on as well - two fog
  systems at once.
