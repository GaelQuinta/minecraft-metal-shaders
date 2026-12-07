# Realistic style (`mcopt.shade.look=realistic`)

The photographic end of the engine, for play with a labPBR resource pack. It is built in phases, one branch each:

| Phase | What | State |
|---|---|---|
| 0 | `mcbench-run --resourcepack <zip\|dir>\|none` | done, offline only |
| 1 | the style, the rest of labPBR, SSR on glossy blocks | done, offline only |
| 2 | soft block edges (shading from the block occupancy) | open |
| 3 | GTAO with bent normals (quality, ultra) | open |
| 4 | hardware ray tracing on Ultra (spike first) | open |

## What phase 1 changed

- **Style.** `Realistic.java` (`LOOK = 4`), the fifth entry of every per-style table in `ShadeLook`:
  - chroma gamma 0.9, saturation +0, contrast 1.0, bloom ×0.6, auto-exposure share 0.75, inset 0.24, VL ×0.8;
  - bloom spectrum 0.2, evening rose 0.5, vibrance 0.04.
  These are starting values (Natural's restraint with less art), not tuned in the game yet.
- **Profile** `profile=realistic`: `include=indie` (Profile.java now lets a profile start from another one), then the
  style, the ultra preset, `mcopt.shade.lighting=natural` and the labPBR maps. `fantasy.properties` does not include
  indie, so a `profile=fantasy` game runs without indie's own-renderer settings (unchanged here; worth a look).
- **labPBR** (`terrain_own.metal`, `ShadeLook.pbr2`, keys `mcopt.shade.pbr.{metals,porosity,sss,ssr}`, live, each `true`,
  `false` or 0..2; all 0 without a pack, see `ShadePbr.extra`):
  - `metals` (default: Realistic only): green 230-237 as conductors, with labPBR 1.3's n, k and the albedo tinting the
    reflection. The closed form gives F0 iron 0.53/0.51/0.50, gold 0.94/0.78/0.37, silver 0.96/0.95/0.92 (checked in
    Python against the table). 238-255 keep "albedo = F0".
  - `porosity` (default: Realistic only): blue 0-64 scales the wet darkening (`ShadeWet.por`). A sprite without `_s`
    now reads B = 64 (`ShadePbr.empty`), so blocks the pack doesn't cover darken exactly as before.
  - `sss` (default: Realistic only): blue 65-255 wraps the sun's light past the terminator (`soPbrSss`), on blocks that
    are not leaves or plants (those keep shadeLit2's foliage terms).
  - `ssr` (default: Realistic, or the quality preset up with any style): reflections of last frame's image on glossy
    blocks (`shadeSsrGlossy`, 12 steps per pixel, the ray spread by roughness for the TAA to blur, faded out by
    roughness 0.35, 48 blocks). Not in the translucent stage.
- **Shared march.** `shadeWxHistMarch` moved unchanged into `shade_ssr.metal` (prelude) as `shadeSsrMarch`; the puddles
  call it under that name.
- Not done from the plan: the two copies of the labPBR sampling in `terrain_own.metal` were left in place (both got the
  same new condition) rather than merged into one helper.

## Checks run (M4 Pro, no game)

`validate.sh` ALL OK; `own/check.sh` (every own fragment variant, PBR and puddle-SSR ones included) OK; `lightingcheck`
OK; `pbrcheck` 6/6; `tools/lang/check.py` 517 texts, 0 problems.

## Not measured yet

Nothing here has been seen or timed in the game: this Mac has no Prism dev instances (`bench/HARNESS.md`), and no labPBR
pack has been chosen. Before merging, in one run with the pack (`--resourcepack`):

- `-Dmcbench.variantShots` over `mcopt.shade.look` (natural / realistic) and each `mcopt.shade.pbr.*` key;
- `-Dmcbench.ab` for `mcopt.shade.pbr.ssr` on a glossy-heavy view (target ≤ 0.3 ms at native);
- a puddle shot in rain (the moved march);
- balanced, the perf route, ≥ 120 fps.
