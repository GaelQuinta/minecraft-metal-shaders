# Realistic style (`mcopt.shade.look=realistic`)

The photographic end of the engine, for play with a labPBR resource pack. It is built in phases, one branch each:

| Phase | What | State |
|---|---|---|
| 0 | `mcbench-run --resourcepack <zip\|dir>\|none`, `mcbench-setup-official` (no Prism) | done, used in the runs below |
| 1 | the style, the rest of labPBR, SSR on glossy blocks | done, seen and timed in the game |
| 2 | soft block edges (shading from the block occupancy) | done, seen and timed in the game |
| 3 | GTAO (quality, ultra, Realistic) | dropped in the 2026-12-17 rebase: `main`'s CORTAO and SSGI (#145) are the AO now |
| 3b | natural terrain in the mesher (slopes for steps; render only, collision stays blocky) | split off in the 2026-12-17 rebase: a branch of its own, not in #140 |
| 3c | smooth shading of the natural terrain (corner normals in the quad records, vanilla's cube AO out on the slopes) | with 3b |
| 3d | parallax occlusion mapping with the labPBR height, with its own shadows | done, seen and timed in the game |
| 4 | hardware ray tracing on Ultra (spike first) | open |
| land | the phases above merged onto `main` (branch `realistic/land`, 2026-12-13) | done, seen and timed in the game, path tracing checked |
| rebase | phases 0-2 and 3d rebased onto `main` `15ec1a40` for 2.0.4 (2026-12-17) | see below |

## 2.0.4 integration

The Realistic profile enables CORTAO. The four quality presets keep their own settings. POM runs on solid faces.
Cutouts keep the original atlas UVs for the depth pre-pass, alpha test and firefly mask.

Every shader variant uses the same 1456-byte `ShadeLook`. Fireflies occupy 1280 and 1296, GI 1312 and 1328,
PBR SSR 1344, `pbr2` 1360, `pbr3` 1376, `occOrigin` 1392 and `pom` 1408. The End black hole keeps
`lookEm.zw`. Bytes 1424 through 1439 are reserved for sky settings. `handGlow` starts at 1440.
The single-tap switch uses `pbr2.w`. Lava noise strength and range use `pbr3.xw`.
The lava range only applies with noise above zero. The following sections describe earlier revisions.

## Rebased onto `main` (2026-12-17, `15ec1a40`)

`main` had moved on again (2.0.3: CORTAO and SSGI #145, Toksvig mips #153, the GI layout filter, the hue-keeping grade).
Rebased as the net change of `realistic/land` over its merge base, without GTAO and the natural terrain:

- **ShadeLook layout.** `main`'s fields keep their offsets (lava 1216 / 1232, `lookEm` 1248, sea lantern 1264, GI 1280 /
  1296, `pbrSsr` 1312). The realistic fields follow: `pbr2` 1328, `pbr3` 1344, `occOrigin` 1360, `pom` 1376. `SIZE` is
  1392 in every variant: `shade_look.metal` pads the GI slots without `MCOPT_GI` (`_giPad`) and `pbrSsr` without
  `SHADE_PBR_SSR` (`_ssrPad`). The `ao` slot is gone. The offline copies of the size moved to 1392
  (`gipixelcheck/look.h`, `lookcost.h`, `skystrokecheck`, `raincheck`).
- **GTAO dropped.** `main`'s CORTAO and SSGI (#145) occlude the same ambient terms; `ShadeResources` slot 17 is their
  history. `ao.metal`, `mcao.m`, `shade/ao/` and `shadeLit2`'s `aoAmb` stay on `realistic/land`.
- **Natural terrain split off** (`OwnSmooth`, the quad records' corner normals, `tools/shade/smooth`, the remesh on its
  keys): a branch of its own. POM's `shadeRect` varying stays; its mapping still inverts skewed quads.
- **No shared march.** The glossy blocks use #110's `pbr_ssr.metal`, so `shade_ssr.metal` had no second caller: the
  puddles keep `main`'s march in `weather_surface.metal`.
- **One-tap labPBR maps** (`mcopt.shade.pbr.singleTap`) belong to #141 now (`lookEm.w`): `pbr3.w` is reserved.
- **POM's variant bit.** `ShadeMsl` bits 10 and 11 are `main`'s AO and SSGI: `PBR_POM` is bit 12. The stage key's bit 30
  is AO's, so POM marks bit 6 of the opaque byte (DEV, like NOFALLS in bit 7, is translucent only).
- **Porosity.** `main`'s `ShadeWet.porous` (a heuristic: less film and fewer puddles on earth and grass) stays;
  `ShadeWet.por` (labPBR porosity) scales the wet darkening as before.

Checks (M4 Pro, no game): `validate.sh` ALL OK; `own/check.sh` 0 failures (85 OK lines, the POM and GI + POM variants
included); `lightingcheck` 10 OK; `tools/lang/check.py` 1032 texts, 0 problems; `pbrcheck` 14 checks passed;
`skystrokecheck` OK. (`raincheck/run.py` stops at its arguments on `main` too.)

**Timed in the game** (run `rb140ab`, 2026-12-17: M4 Pro, AC, `profile=realistic`, ultra, 3024x1964, DRS off, Optimum
Realism R4.2.2 64x, the route, 9 phases of 20 s: each feature off between full phases, three rounds; GPU ms per frame):

| Phases | Round 1 | Round 2 | Round 3 | Median | The feature costs |
|---|---|---|---|---|---|
| all on | 33.08 | 32.42 | 33.61 | **33.08** | |
| POM off (`mcopt.shade.pbr.pom=false`) | 30.49 | 30.35 | 30.18 | 30.35 | **2.73** (`land-ab1`: 2.06) |
| soft edges off (`mcopt.shade.edges=0`) | 32.76 | 33.06 | 32.92 | 32.92 | **0.16** (`land-ab1`: 0.22) |

The stage key switched with POM between `72767` and `72727` (bit 6: the POM variant in and out). The whole frame is
~2.5 ms above `land-ab1`'s with GTAO gone: `main`'s commits in between, not split further, and POM costs ~0.7 ms more
than then (not explained by this run). `main`'s CORTAO was off throughout: `mcopt.shade.ao` defaults to false and
`profile=realistic` does not set it (GTAO was on by default with Realistic before).

**Seen in the game** (run `rb140look`, same setup, variant shots inside one run, `land-look1`'s test wall and poses): the
wall, the grazing view and the overview look as in `land-look1` (POM's relief and shadows on bricks, cobbles and bark; the
march's steps on the stone-brick floor as before). PSNR on / off: POM 24.6 dB (wall), 18.6 dB (grazing); soft edges
36.9 dB (wall), 41.3 dB (ground); Realistic / Natural style 40.8 dB (overview).

## First landing on `main` (branch `realistic/land`, 2026-12-13; superseded by the rebase above)

The phase branches started from 2.0.2 (`0e44a746`); `main` had moved 164 commits on (PTGI, #110's labPBR SSR, the ore
masks, the lava emissives). One merge of `realistic/phase3d-pom` instead of 14 cherry-picks (the same ShadeLook conflict in
nearly every commit), with these decisions:

- **ShadeLook layout.** `main`'s fields keep their offsets (lava 1216 / 1232, GI 1248 / 1264, `pbrSsr` 1280). The realistic
  fields follow: `pbr2` 1296, `pbr3` 1312, `occOrigin` 1328, `ao` 1344, `pom` 1360. `SIZE` is 1376 in every variant:
  `shade_look.metal` pads the GI slots without `MCOPT_GI` (`_giPad`) and `pbrSsr` without `SHADE_PBR_SSR` (`_ssrPad`), so
  the realistic fields sit at the same place in every terrain library. The ring slot (`ShadeBindings`, 2560 bytes from
  1024) leaves 1536. The offline tools with a copy of the size (`gipixelcheck/look.h`, `lookcost.h`, `skystrokecheck`) moved
  to 1376.
- **One SSR on glossy blocks.** `main`'s `pbr_ssr.metal` (#110: a ray per pixel, blurred hits, off while a traced scene
  runs) stays; phase 1's `shadeSsrGlossy` is gone, and `pbr2.w` is reserved. Phase 1's measured gate moved into #110's
  weight: no plants or leaves (`!thin && !foliage`; short grass in Optimum Realism has smoothness 0.49 and cost 4.8 ms at
  native before the gate) and the visibility times the material's AO. `mcopt.shade.pbr.ssr` is #110's startup key:
  `profile=realistic` sets it; every other profile keeps #110's default (off). `shade_ssr.metal` keeps only the puddles'
  shared march.
- **roughFresnel.** `main`'s specular (#102) already damps the environment Fresnel by roughness (Lagarde 2011) in every
  style, so `mcopt.shade.pbr.roughFresnel` is gone and `pbr3.x` is reserved. Phase 1's two optimisations were carried
  into `main`'s model: the hard-coded metals (`pbr2.x`, default off) and the sky LUT skipped where the ambient colour
  replaces it (perceptual roughness past 1/1.4); the cloud dome's early-out uses `main`'s cloud weight (gone past
  perceptual roughness 0.55).
- **AO history slot.** `ShadeResources` slot 16 is `main`'s `oreMask`: the AO history (`aoHist`) is slot 17
  (`ShadeAo.RESOURCE`), `SHADE_RESOURCES` 18.
- **POM's variant bit.** `ShadeMsl.GI` took bit 9; `PBR_POM` is bit 10, and the stage key marks POM with bit 30 (29 is the
  traced variant's).
- **Path tracing.** GTAO is off while a traced scene runs (`ShadeAo.strength`: the traced light replaces the ambient terms
  the AO would darken); the GI branch of `shadeLit2`'s call passes no AO. The soft edges and POM stay (they shape the
  surface, not its light); `OwnDump` writes the GI + POM variant too.
- **Grade.** `main`'s outdoor- and cave-dependent Purkinje and black floor stay; the Realistic style's vibrance (0.04) and
  bloom spectrum (0.2) come on top.

Checks (M4 Pro, no game): `validate.sh` ALL OK; `lightingcheck` OK (ShadeLook at 1376 bytes);
`tools/lang/check.py` 883 texts, 0 problems; `pbrcheck` 6/6; `tools/shade/smooth/run.sh` ALL OK. `own/check.sh`: plain OK, and
each of the 66 shaded fragment variants OK in an owncheck process of its own (the one-process run stalled twice in
MTLCompilerService, at 0 % CPU, after many uncached compiles; each variant alone compiles in under a second).

**Timed in the game** (run `land-ab1`, 2026-12-14: M4 Pro, AC, `profile=realistic`, ultra, 3024x1964, DRS off, Optimum
Realism R4.2.2 64x, the route, 15 phases of 20 s: each feature off between full phases, three rounds; GPU ms per frame):

| Phases | Round 1 | Round 2 | Round 3 | Median | The feature costs |
|---|---|---|---|---|---|
| all on | 30.40 | 30.56 | 30.65 | **30.56** | |
| GTAO off (`mcopt.shade.ao=0`) | 29.75 | 29.66 | 29.74 | 29.74 | **0.82** (phase 3: 1.1) |
| POM off (`mcopt.shade.pbr.pom=false`) | 28.50 | 28.55 | 28.27 | 28.50 | **2.06** (phase 3d: 0.85-1.14, ground pose / spin) |
| glossy-block SSR off (`ssrStrength=0`) | 29.30 | 29.30 | 28.89 | 29.30 | **1.26** (#110's march, 24 steps + 10 taps at ultra, with the gate; phase 1's 12 steps: 0.75) |
| soft edges off (`mcopt.shade.edges=0`) | 30.34 | 30.34 | 29.79 | 30.34 | **0.22** (phase 2: 0.2) |

The whole frame is ~3 ms above phase 3d's route (26.4-27.2 ms then): `main`'s 164 commits in between (path-tracing
plumbing, ore masks, clouds) and #110's longer march; not split further. POM on the route (2.06 ms) is the largest item;
its earlier 0.85-1.14 ms were the ground pose and the spin, and phase 3d's own route number priced the execution only.

**Seen in the game** (run `land-look1`, same setup, variant shots inside one run; a test wall of bricks, stone bricks,
cobblestone and oak log with a stone-brick floor built over the torch field and taken down afterwards): POM gives the cobbles
and the bark real relief with their own shadows (flat paint without it); GTAO darkens the plants' feet, step edges and the
ground under trees (amplified diff of `ground_all` / `ground_noao`).

**Path tracing on** (run `ptgi-check2`: `-Dmcopt.shade.experimental=true -Dmcopt.shade.ptgi=true`, the same wall): the GTAO pass
never starts (no "ambient occlusion on" in the log), the shots with and without `mcopt.shade.ao=0` differ only by the noise of
two identical shots (PSNR 41.7 vs 41.5 dB), the wall with POM renders as without path tracing. (Without
`mcopt.shade.experimental` the path tracing is not compiled in at all: run `ptgi-check1` measured nothing.)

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
  - `metals` (default **off**, any style): green 230-237 as conductors with labPBR 1.3's n, k. The colour comes from
    n, k; the texture gives only the detail (the texel's luminance over its sprite's mean). Tried in the game with Optimum
    Realism R4.2 and left off:
    - ab2, albedo as a full multiply (the standard's "the albedo tints the reflection"): gold coloured twice (orange),
      iron at a third of its reflectance. The pack paints each metal's colour into its albedo (gold 231,162,0).
    - ab3, n, k's colour with the texture's detail only: physically plausible but read wrong: gold pale green under a
      blue sky, copper near white (linear F0 1.0/0.77/0.34 is a pale yellow in sRGB).
    - Off = "albedo = F0" for all of 230-255, which the labPBR page says many shaders do; the pack is made for that. The closed form gives F0 iron 0.53/0.51/0.50, gold 0.94/0.78/0.37, silver 0.96/0.95/0.92 (checked in
    Python against the table). 238-255 keep "albedo = F0".
  - `porosity` (default: Realistic only): blue 1-64 scales the wet darkening (`ShadeWet.por`). Blue 0 counts as "not
    given" (darkens as before): Optimum Realism R4.2 ships blue 0 on sand, stone and snow, and the standard's reading
    (0 % porous) would have kept them dry in the rain. Metals (green >= 230) never soak. A sprite without `_s` reads
    B = 64 (`ShadePbr.empty`).
  - `sss` (default: Realistic only): blue 65-255 wraps the sun's light past the terminator (`soPbrSss`), on blocks that
    are not leaves or plants (those keep shadeLit2's foliage terms).
  - `ssr` (default: Realistic, or the quality preset up with any style): reflections of last frame's image on glossy
    blocks (`shadeSsrGlossy`, 12 steps per pixel, the ray spread by roughness for the TAA to blur, faded out by
    roughness 0.35, 48 blocks). Not in the translucent stage.
- **Shared march.** `shadeWxHistMarch` moved unchanged into `shade_ssr.metal` (prelude) as `shadeSsrMarch`; the puddles
  called it under that name. Undone in the 2026-12-17 rebase (no second caller left).
- Not done from the plan: the two copies of the labPBR sampling in `terrain_own.metal` were left in place (both got the
  same new condition) rather than merged into one helper.

## Phase 2: soft block edges (`mcopt.shade.edges`, `.width`)

- `shade_edges.metal` (prelude), called in `shade_own_fs` after the labPBR normal, opaque stages only, not on plants,
  leaves or water: on a face of a full cube, within `width` (default 1/8 block since 2026-12-08, 1/16 before) of an edge whose in-plane neighbour is
  not a full cube, the shading normal turns toward that neighbour along a circular fillet (45 degrees at the edge, where
  the neighbouring face's band meets it). Inside edges are left to vanilla's AO. Fades where the band is under ~2 pixels
  wide and past 32-48 blocks. Silhouettes stay straight (shading only); slabs, stairs and other partial blocks get none.
- Input: the dynamic lights' block occupancy (`Occupancy`, `isSolidRender`, 128^3 around the camera), now also kept and
  uploaded when no light needs it but the edges do (`DynLights.uploadOccupancy`), bound at fragment buffer 22 by
  `mc_dl_bind`. `ShadeLook.occOrigin` (int4 at 1248, SIZE 1264) is the window of the copy on the GPU; w 0 = off. The
  code compiles under `SHADE_DL_OCC` (set with the module and its occlusion), which unlike `SHADE_DYNLIGHT` stays in the
  `SHADE_LEAN_NODL` variants. Without the dynamic lights module the edges are off.
- Default: strength 1 with the Realistic style, 0 with the others.

## Phases 3, 3b, 3c

GTAO (phase 3) and the natural terrain with its smooth shading (3b, 3c) are not in this branch since the 2026-12-17
rebase (see above). Their notes and numbers are on `realistic/land` (`docs/dev/REALISTIC.md` there).

## Phase 3d: parallax occlusion mapping (`mcopt.shade.pbr.pom`, `.pomDepth`, `.pomSteps`, `.pomDistance`, `.pomShadow`; live)

- **What.** `terrain_own.metal soPom`, before every atlas read of `shade_own_fs` (solid and cutout layers; not translucent,
  not crossed plants): a linear search along the view ray through the labPBR height field (normal map alpha, 1 = surface,
  0 = `pomDepth` blocks down, default 0.25), then one secant step; every later read (colour, labPBR maps, wetness) takes the
  shifted uv. Steps: `pomSteps` (32) at a grazing view, a quarter of them looking straight on; one tap where the field is at
  its surface (a flat sprite costs one sample). Faded out over the last quarter of `pomDistance` (24 blocks). No depth
  written: silhouettes and the shadow map stay the geometry's, and the opaque pass keeps the GPU's hidden-surface removal.
- **Self-shadow** (`pomShadow`, 0..1, default 1): 8 taps from the hit up toward `lightDirWorld`; fully dark a tenth of the
  depth under the field. It multiplies the sun / moon shadow.
- **Mapping.** World to atlas from the screen derivatives (dp/du, dp/dv, the Jacobian labPBR's TBN already used; least
  squares, so a natural-terrain slope's skewed quad inverts too). The sprite's rectangle comes from own_vs: `ownQuadRect`,
  the quad's 4 corners' uv (a record's two u and two v codes; a stub's or a compact quad's vertices), a new flat varying
  `shadeRect`. A square rectangle (a whole sprite) wraps as block textures tile; any other (a slab's side) is clamped.
- **Uniforms.** `ShadeLook.pom` at 1280 (SIZE 1296); the ring slot grew from 2304 to 2560 bytes (`ShadeBindings`).
- **Default.** On with the ultra preset or the Realistic style (`ShadePbr.pomDefault`), off below; nothing without a labPBR
  pack or with the normal strength at 0. Menu: "Depth (POM)" under PBR (Spanish / English, zh_cn / zh_tw entries).
- **The pack.** Optimum Realism R4.2.2 has a height in 537 of its 725 normal maps (alpha < 250 somewhere): cobblestone
  133-255, bricks 159-255, oak log 114-255, stone bricks 151-255, sand 224-255; the grass side overlay is flat (255) while
  the grass side under it is not (180-255), so on grass sides the overlay stays at the surface over a shifted base (not
  looked at yet).
- **Seen** (run pom1: a test wall and floor of oak log, stone bricks, bricks and cobblestone built in the air over the torch
  field with `variantSetup`, `replace air`, and taken down with `variantTeardown`; `pomA` 6000 and 10500, `pomB` grazing
  along the wall): bricks stand out of their mortar, cobbles out of their gaps, stone bricks get chiselled edges; with the
  shadows the gaps darken. The march's layers show as small steps on the stone bricks' edges up close (32 steps, nearest
  height texels). The noon pair's floor differs in brightness by a cloud's shadow, not by POM (the 10500 pair matches).
- **Cost** (run pom1, M4 Pro, ultra, 3024x1964, DRS off, 3 alternated phases each, POM with its shadows on vs off; the
  execution only: the code itself cost ~0.9 ms more until it got a variant of its own, see "Where the part that doesn't
  scale goes"):
  route 26.51 / 26.38 / 26.38 -> 27.20 / 27.16 / 27.28 ms (+0.82 ms median); the ground pose `wxdry` (2.6 blocks over
  grass, panning) 14.11 / 14.11 / 14.10 -> 14.71 / 14.73 / 14.73 ms (+0.62 ms). Shadows alone not timed apart.
- **Not done / not checked.** Pixel depth (silhouettes, contact with other geometry); TAA in motion over POM surfaces; the
  grass side overlay (above); Fabric API's path (no Fabric API in the dev instance; it feeds the same quads).

## Optimising Ultra with the pack (after phase 3)

Same-run A/B on the route (ultra, 3024x1964, DRS off; runs opt2, ao1, opt3):

| Block | Cost |
|---|---|
| labPBR maps (normal 1.1, specular 2.0-2.3, glossy SSR 0.75) | 4.5 ms |
| water SSR (ultra: 32 steps, 512 blocks) | 2.6 ms |
| volumetric clouds | 2.3 ms |
| VL scale 0.5 -> 0.25 saves | 1.0 ms |
| GTAO | 1.1 ms (3 instead of 4 steps: no measurable difference) |
| dynamic lights | ~0 |
| PBR maps with one tap instead of RGSS (`mcopt.shade.pbr.singleTap`) | 0.07 ms: not the bottleneck (key kept, default off) |
| specular: skip the sky LUT past roughness 0.625 and the cloud dome past 0.75 (exact) | 2.25 -> 2.0 ms (noise level) |

Dynamic resolution (`mcopt.shade.scaleMin=0.67`, now in `profile=realistic`): ultra 20 ms (~50 fps), quality 19 ms
(~52 fps) at scale 0.67 (runs drs1, drs2). 27 -> 20 ms for 0.45x the pixels: most of the frame does not scale with the
render scale here. Runs final-a/final-b could not enter fullscreen (CGDisplaySwitchToMode error: the Mac was
probably locked) and benched at 3024x1382: not comparable.

### Where the part that doesn't scale goes (2026-12-08)

`profile=realistic`, ultra, Optimum Realism 64x, M4 Pro, 3024x1964, AC; the perf spin (overview point over the lake), render
scale held with `mcopt.shade.drs.pause` 1.0 / 0.6 in alternated phases. Whole frame: 22.9 / 15.3 ms (run scale1, 3 phases
each) -> t(s) = F + V s^2 with **F ~ 11 ms that no render scale removes**, V ~ 12 ms.

Per pass from Metal System Trace (`xcrun xctrace record --template 'Metal System Trace' --all-processes`, 6 s inside each
phase, run scale3; encoder intervals summed per label and frame, so passes that overlap others read high; the scratch
parser is not in tools/): fixed part per pass, ms a frame:

| Pass | 1.0 | 0.6 | fixed |
|---|---|---|---|
| main opaque pass (`game Sky + Main`, fragment + vertex) | 7.1 | 5.2 | ~4.1: geometry (HSR / rasterising many small far triangles), not pixels |
| `mcopt shadow tint cull (own)` (compute) | 2.1 | 1.7 | 1.5 in the trace, but **0.46 ms** of frame by A/B (`tintDev=2`, run fixed1): mostly overlap |
| clouds (march + resolve + dome) | 1.7 | 1.8 | all of it: sized by the output, not the render scale; **1.65 ms** by A/B (`clouds.pause`) |
| TAAU + final (XDR) + XDR compose | 2.5 | 2.4 | ~2.3: output size, by design |
| own cull + frag cull (compute) | 1.3 | 0.8 | ~0.6 |
| VL, GTAO, water SSR / translucent pass | | | scale with the pixels |

Clouds at `clouds.scale` 0.5 instead of ultra's 0.67 (live, runs vary-*): -0.5 to -1.0 ms (median ~0.75) at scale 1.0.
User's choice 2026-12-08: the clouds stay at 0.67 (not lowered); clouds following DRS not tried.

**POM's code** (runs vary-*, v2-*: two scratch jars, alternated with the base jar, 2 runs each): with the fragment's POM
and smooth-normal code compiled out (`in.shadeRect` / `in.shadeNrm` read as 0) the frame is 21.2 ms instead of 22.6, and
F drops 11.0 -> 10.1 ms; also dropping the two varyings from own_vs changes nothing more (21.22 / 21.27 vs 21.24 / 21.23):
**the vertex outputs cost nothing, the code does**. POM switched off live in the base jar saved only 0.45 ms of the 1.35:
code that a uniform skips still costs every opaque pixel its registers (the far terrain's many small triangles too, hence
the fixed part). Phase 3d's +0.82 ms (pom1) priced only the execution.

Fix (`ShadeMsl.PBR_POM`, `SHADE_POM`): POM's code is in an opaque variant of its own, taken while POM is on
(`ShadePbr.pomActive`; ShadeTerrain.frame, stage key bit 29); without it the code is compiled out. Run pomvar1 (same
setup, 3 / 2 alternated phases): spin POM on 22.58 / off 21.44 ms (**1.14 ms**, was 0.45 by the live switch), ground pose
`wxdry` 14.47 / 13.62 ms (**0.85 ms**, was 0.62). The first switch builds the other variant on the render thread (~0.6 s
once, as PBR on / off does). Look: the POM test wall (pomA, pomAeve) unchanged on and off. User's choice 2026-12-08: POM
stays on by default with Realistic / ultra (its ~0.85-1.14 ms at native kept for the look).

## Checks run (M4 Pro, no game)

`validate.sh` ALL OK; `own/check.sh` (every own fragment variant, PBR and puddle-SSR ones included) OK; `lightingcheck`
OK; `pbrcheck` 6/6; `tools/lang/check.py` 517 texts, 0 problems.

Phase 3d: `validate.sh` ALL OK; `own/check.sh` OK (`shadeRect` linked with every shade_own_fs variant, the PBR ones
with soPom); `lightingcheck` OK (ShadeLook at 1296 bytes packed and read back); `tools/lang/check.py` 519 texts, 0
problems; `pbrcheck` 6/6; `tools/shade/smooth/run.sh` ALL OK.

Phase 3c: `validate.sh` ALL OK; `own/check.sh` OK (own_vs with the new varying linked with every shade_own_fs variant);
`lightingcheck` OK; `tools/lang/check.py` 517 texts, 0 problems; `tools/shade/smooth/run.sh` ALL OK.

## In the game (M4 Pro 16-core GPU, 3024x1964, ultra, DRS off, AC; Optimum Realism R4.2.2 64x)

Runs in `bench/bench-results/` (git-ignored): pictures by `-Dmcbench.variantShots` inside one run, timings by
`-Dmcbench.ab` on the perf route, phases alternated, GPU ms per frame, median of 2-3 phases each.

| Run | Compared | GPU ms | Note |
|---|---|---|---|
| ab5 | natural / realistic | 30.5 / 28.9 | the style itself: noise |
| ab5 | realistic with / without glossy-block SSR | 28.2 / 23.4 | 4.8 ms: the first gate let short grass (pack smoothness 0.49) and F0 0.04 at normal incidence through |
| ab5 | realistic with / without the labPBR maps | 28.7 / 20.7 | the maps' sampling (RGSS on normal and specular) ~3 ms + that SSR |
| ab6 | realistic with / without glossy-block SSR, gate fixed | 24.6 / 23.8 | 0.75 ms (no plants or leaves; Fresnel x roughness fade > 0.08) |
| ab6 | realistic with / without soft edges | 24.2 / 24.0 | 0.2 ms |

Looks:
- ab1/ab2: the frost-like speckle on leaves and wet grass came from the labPBR specular's plain Schlick (also with the
  Natural style); `mcopt.shade.pbr.roughFresnel` (Lagarde 2011, default with Realistic) removes it.
- ab2/ab3: hard-coded metals, see `metals` above (left off).
- ab1: porosity with this pack changes nothing visible (its blue is 0 nearly everywhere: "not given").
- ab6: the soft edges at 1/16 block read as worn stone (a light catch on the top edges, the vertical edges softened);
  1/8 reads clearly rounded. 1/16 kept as the default then.
- edges2 (2026-12-08, natural terrain off, ticks frozen, variants off / 1/16 / 3/32 / 1/8 / 1/16 again at four poses: the
  stone-brick steps with a polished andesite pillar at 4500 and 10500, the sand terraces at 6000, the beach at 10000): 1/8
  became the default, the user having chosen rounded edges over the natural terrain's slopes. At 1/16 the rounding shows
  only up close: past ~20 blocks the band is under ~2 pixels and fades out (by design), so the sand terraces look nearly
  as with the edges off. At 3/32 and 1/8 the pillar's edges read as rounded and its vertical edge catches the low sun;
  the terraces' top edges soften. No artefacts seen. The stone bricks' own dark border hides most of their rounding.
  Shots of the same variant differ (PSNR 21-30 dB: water, clouds, exposure), so only the edges themselves were compared.
  Cost not timed (the whole effect was 0.2 ms at 1/16 in ab6; a wider band only sends more pixels down the same path).

The ultra preset at native Retina with this 64x pack runs at ~24 ms (~41 fps) on the route, not the 60 fps the plan
aimed at; without the labPBR maps 20.7 ms.

## Not measured yet

- balanced on the perf route (≥ 120 fps expected: nothing new is on there by default except with the Realistic style).
