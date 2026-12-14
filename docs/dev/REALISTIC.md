# Realistic style (`mcopt.shade.look=realistic`)

The photographic end of the engine, for play with a labPBR resource pack. It is built in phases, one branch each:

| Phase | What | State |
|---|---|---|
| 0 | `mcbench-run --resourcepack <zip\|dir>\|none`, `mcbench-setup-official` (no Prism) | done, used in the runs below |
| 1 | the style, the rest of labPBR, SSR on glossy blocks | done, seen and timed in the game |
| 2 | soft block edges (shading from the block occupancy) | done, seen and timed in the game |
| 3 | GTAO (quality, ultra, Realistic) | done, seen and timed in the game (no bent normals yet) |
| 3b | natural terrain in the mesher (slopes for steps; render only, collision stays blocky) | done, seen in the game (user's choice 2026-12-07: this rather than full marching cubes); off in `profile=realistic` since 2026-12-08 (user's choice: cubes with rounded edges, phase 2) |
| 3c | smooth shading of the natural terrain (corner normals in the quad records, vanilla's cube AO out on the slopes) | done, seen and timed in the game; only with 3b, so off with it |
| 3d | parallax occlusion mapping with the labPBR height, with its own shadows | done, seen and timed in the game |
| 4 | hardware ray tracing on Ultra (spike first) | open |
| B | built-in materials: vanilla blocks shine without a pack (branch `realistic/builtin-materials`) | done, seen and timed in the game |
| C | contact shadows and specular occlusion from the GTAO pass (branch `realistic/light`) | done, seen and timed in the game |
| land | the phases above merged onto `main` (branch `realistic/land`, 2026-12-13) | done, seen and timed in the game, path tracing checked |

## Landing on `main` (branch `realistic/land`, 2026-12-13)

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

## Phase B: built-in materials (`mcopt.shade.pbr.builtin`; live)

- **Why.** Complementary's signature (shader bible E12; pack comparison, tier 1 item 2): without a labPBR pack the whole PBR
  path stayed off, so polished stone, metal blocks and gems were as matte as dirt. Most players have no labPBR pack.
- **What.** When the block atlas' PBR maps are built (`ShadePbr.frame`), every sprite of a block whose surface class should
  shine gets a specular map made from its own texture, wherever the pack has none (a pack's map wins, sprite by sprite).
  The classes are `ShadeGiSurfaces`' table, the one path tracing reads: polished stones, quartz, glazed terracotta, iron,
  gold, copper with its oxidation stages and wax, netherite, diamond, emerald, obsidian, amethyst. Water, ice and glass get
  none (translucent, reflections of their own); terracotta, concrete and mud stay matte, as the table says.
- **The bake** (`BuiltinSpecular`, game-free): R smoothness = the class' 1 - roughness, moved by each texel's luminance against
  the sprite's mean (at most +0.08 for brighter texels, -0.20 for cracks, seams and rivets); G linear F0 x 255, labPBR's ids
  for iron 230 / gold 231 / copper 234 (the albedo as F0 unless `mcopt.shade.pbr.metals`), 255 for netherite and weathered
  copper; B porosity 8 / 64 for the polished dielectrics (they barely darken in the rain), 0 for metals; A no emission.
  Without a pack: 117 sprites in 67 ms on the render thread at the atlas' (re)load.
- **Downstream, unchanged:** the GGX sun highlight, environment and cloud reflections, #110's SSR where compiled in, the
  Realistic style's porosity. Without the pack's normal maps the normal strength is 0 (no taps) and the specular map takes
  one tap (`ShadePbr.builtinOnly`, `ShadeLook.pbr3.w`); POM needs the pack's normals (`ShadePbr.packNormals`).
- **Default:** from the quality preset up (`ShadePbr.builtinDefault`). Off while path tracing is enabled: its own built-in
  materials and highlights read the same table, and a raster highlight on top would count the sun twice. Menu: "Built-in
  materials" under PBR.
- **Seen** (run `builtin2`, vanilla textures, ultra: a wall of ten materials and a polished andesite floor built over the
  torch field and taken down afterwards; noon, 10500, a grazing view along the wall): the floor takes the sky's sheen
  toward the horizon, obsidian a glassy sheen, glazed terracotta and diamond a bright gloss; iron, gold and copper turn darker
  and reflect the sky instead of showing a diffuse colour (metals have none). Seen straight on in side light the difference is
  small; at grazing angles it is the look.
- **Cost** (M4 Pro, AC, ultra, 3024x1964, DRS off, vanilla textures, the route, 3 alternated phases each, against
  `mcopt.shade.pbr=false`): run `builtin2` 18.78 / 18.79 / 18.82 vs 17.35 / 17.33 / 17.32 ms, **+1.46 ms**: the PBR variant
  took the normal atlas' four RGSS taps on a flat 1x1 default and four for the specular map. Without any pack map the normal
  strength is now 0 and the specular map takes one tap: run `light1` **0.88 ms** (18.39 vs 17.51 ms medians).

## Phase C: contact shadows and specular occlusion (`mcopt.shade.contactShadows`; with GTAO)

- **Contact shadows** (`ao.metal aoContact`, in the GTAO pass at half resolution): from each depth pixel a short march toward
  the sun or moon (`.length` 0.75 blocks, `.steps` 8 on ultra / 6 below, linear with the AO's per-pixel jitter) through this
  frame's depth; a sample whose visible surface lies in front of the ray point by less than `.thickness` (0.35 blocks)
  occludes it, darker the nearer the occluder (t^2). Off past `.maxDist` (48 blocks) and on faces turned from the light (the
  shadow map's terminator). Filtered and accumulated with the AO (the history is RGBA16F now: AO, view depth, contact), read by
  the next frame's terrain where the AO is accepted and multiplied into the sun's shadow (`ShadeLook.ao.y` = strength,
  live 0..1, default as the AO's: Realistic or the quality preset up). What it adds: the small occluders the shadow map's
  texels are too coarse for, grass blades and flowers on each other and on the ground, plants' feet, step lips.
- **Specular occlusion** (`terrain_own.metal`, the labPBR / built-in specular): the environment reflection times Lagarde &
  de Rousiers' fit, saturate((n.v + ao)^(2^(-16 alpha - 1)) - 1 + ao), with GTAO's ao; 1 without AO. Corners, caves and the
  ground under trees reflect less sky. The screen reflections replace part of it afterwards with what is really there, so they
  are not occluded twice. No key of its own: it is the AO's.
- **Checks.** `validate.sh` now compiles `ao.metal` as `ShadeAo` assembles it (it was not covered: the first build of this
  phase had a function used before its definition, and only the new line found it); `own/check` per variant; lightingcheck.
- **Cost** (run `light1`, M4 Pro, AC, ultra, 3024x1964, DRS off, vanilla textures, the route, 3 alternated phases each): all on
  18.75 / 18.39 / 18.35 ms, contact shadows off 18.43 / 18.37 / 18.30: **~0.02 ms**, within the noise. (Same run: the
  built-in materials, now without normal-map taps and with one specular tap, 17.46 / 17.51 / 17.53 ms with
  `mcopt.shade.pbr=false`: **0.88 ms**, down from 1.46.)
- **Seen** (same run, `wxground` at 6000 and 11000, contact shadows on / off): the difference sits on the grass and flower
  sprites (blades shading each other toward the low sun) and at plants' feet; subtle at full view, no streaks or halos.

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
  call it under that name.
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

## Phase 3: GTAO (`mcopt.shade.ao`, `.radius`, `.slices`, `.steps`, `.thickness`, `.blend`, `.maxDist`)

- `ao.metal` + `mcao.m` + `shade/ao/` (ShadeAo, AoNative, AoLook): a before-tonemap hook (order 50) computes GTAO
  (Jimenez et al. 2016, our own code) at half the world target from the main depth (normals from depth, 2 slices x 4
  steps on ultra / 3 below, radius 1.75 blocks, thickness 1.5), a depth-aware cross filter and a temporal blend (0.15)
  into an RG16F history (AO, view depth). Drawn in the live part only (TAAU dynamic resolution).
- The next frame's terrain reads it (`ShadeResources.aoHist`, slot 16, SHADE_RESOURCES 17; `ShadeLook.ao` at 1264:
  strength, live fraction; SIZE 1280 = the ring slot's room) at the point's reprojection where the view depth agrees,
  and `shadeLit2(..., aoAmb)` darkens sky, bounce, block light and minimum only, with GTAO's multi-bounce fit.
- Default: strength 1 with Realistic or from the quality preset up. Offline: a compile of the library as ShadeAo builds
  it (prelude + ao.metal) and both pipelines (scratch tool, not in tools/).

## Phase 3b: natural terrain (`mcopt.own.mesh.smooth`, `.amount`, `.passes`; live: a change remeshes everything)

- `OwnSmooth` (own/), called from `OwnMesher`'s block loop and `OwnQuads.put` (section-relative float positions, before
  encoding; sloped quads land in the any-facing bucket on their own). Per section, the cells -3..18 are classified:
  natural ground (`isSolidRender` and `#substrate_overworld`, `#sand`, `#base_stone_*`, `#terracotta`, `#snow`, `#ores`,
  gravel, clay, sandstone...; 26.3's `#dirt` no longer holds grass blocks), open (air, liquids), decoration (no collision,
  and snow layers) and blocking (everything else). A corner's offset is (n/8 - 1/2) x 2 blocks for n ground cells of its 8,
  0 if any is blocking or the corner is not on the surface: flat ground stays, a step's edge drops 1/2 and its foot rises
  1/2 so they meet. Ground quads take the trilinear offset of their cell, decorations the ground's offset under them.
- Smoothing passes (default 2) move each moved corner halfway to the mean of its moved neighbours of the same sign at the
  same height. Averaging with flat corners too (first try, run smooth3) brought half steps back; same-sign only (smooth4)
  keeps the ramps. The field is computed 2 corners past the section from cells 3 past it, so shared corners agree.
- Seen (runs smooth1-smooth4): grass terraces become rolling slopes, cliff tops rounded, plants and torches follow the
  ground. Left: steps that run diagonally to the grid keep a zigzag in their shading (the former risers become slopes of
  another orientation with their own vanilla AO): phase 3c below removes it.
- Under Fabric API every block goes through `OwnFrapi.emitted`, which never called `OwnSmooth.apply`: the terrain stayed
  cubic there until phase 3c (fixed: both paths go through `OwnQuads.smoothQuad`).
- Frame cost: none measurable (run smooth-cost, route, ultra native, DRS off: 28.20 ms on / 28.24 ms off, 2 phases each),
  though the sloped quads land in the any-facing bucket the facing cull can't skip. Not measured: the meshing cost on the
  compile threads (22^3 cells and 21^3 corners per section). Collision stays blocky (up to 3/4 block).
- Default off everywhere. It was on in `profile=realistic` from 2026-12-07 to 2026-12-08; then the user chose cubes with
  rounded edges (phase 2's soft edges, which skip the smooth quads) over flattened blocks. The key and its code stay, opt-in.

## Phase 3c: smooth shading of the natural terrain (`mcopt.own.mesh.smooth.normals`, `.vanillaAo`; live, remesh)

- **Why.** After 3b the slopes were drawn as their triangles (the face normal comes from the position's screen derivatives)
  and kept vanilla's AO, which was computed for the cubes: a former step's foot stayed dark on the ramp it became. That AO
  was most of the zigzag of diagonal terraces (run smooth5: normals alone, `terr_nrm`, keep the stripes; normals with the
  AO out, `terr_full`, lose them). Also, every slope steeper than the face snap (~26 degrees) fell under `thin` in
  `shade_own_fs` and was lit as a two-sided plant (wrap, plant glow, no side-face darkening).
- **Normals (CPU).** `OwnSmooth.cornerNormal`: per section corner, the area-weighted sum of the moved faces of the ground's
  surface meeting there (the 12 unit squares around a corner, those with ground on one side and an open cell or a
  decoration on the other, oriented out of the ground; a collapsed riser adds nothing). Cached per corner, computed on
  demand. `face()` interpolates the face's 4 corner normals bilinearly at each vertex. A quad gets them if it moved, or if a
  corner's normal is not its own (flat ground beside a slope): flat ground far from slopes keeps its compact record and the
  shader's exact face normal. Refused only where a vertex normal is more than 120 degrees from the quad's own plane (first
  try 78 degrees left 15 % of the moved faces of a hilly world without normals, slivers of the slope whose corners point up;
  `tools/shade/smooth` now counts them: 0). Snow layers' tops take the ground's normals under them.
- **Field range.** The normals read the neighbours' offsets, so the field is now computed 3 corners past the section
  (cells 4 past it: 24^3 instead of 22^3); the smoothing passes stay at most 2. Shared corners agree to the bit (offline
  check, two neighbouring sections of a hilly world with trunks).
- **Transport.** The compact vertex has no free bit. The moved quads are quad-record stubs anyway (their positions take more
  than two codes per axis), and a stub uses 2 of its 10 words: `OwnQrec.stubNormals` sets bit 30 and puts the 4 corner
  normals in words 2..5, octahedral 16+16 bits (round trip within 0.004 degrees). `own/terrain.metal ownQrecNormal` decodes
  them, `ownVertex` writes them to a new varying `shadeNrm` (0 for every other record and without quad records:
  `mcopt.own.mesh.qrec`, on in indie and so in realistic).
- **Shading.** `shade_own_fs`: where `shadeNrm` is set it replaces the face normal for everything downstream (lighting,
  labPBR's TBN, the shadow lookup's offset, dynamic lights), `thin` is false, and the soft edges skip the quad.
- **Vanilla's AO out** (`.vanillaAo=false`, the default): at a smooth quad's corners that touch only ground, open cells and
  decorations, the vertex colour becomes the tint times the face's shade (`OwnBlockRenderer`'s hint: exact); without the
  hint (vanilla's or Fabric API's renderer) the quad's brightest vertex's colour stands in. Corners touching anything else
  (a trunk's foot) keep vanilla's AO. GTAO (on with Realistic) shades the slopes as they are drawn.
- **Seen** (runs smooth5, smooth6; Optimum Realism, ultra; `p3b` = `.normals=false`, same run): the sand terraces and the
  beach lose their stripes and sawtooth and read as dunes; at 10000 and 11500 the dune's form shows as soft light gradients.
  Left: on steep diagonal slopes the geometry still has small bumps (a diagonal stair's outer corners) that cast real
  shadows in a low sun (`terreve_*`: the same dark spots in both variants) and faint lines on gentle ones; grass blocks'
  side texture (a grass fringe over dirt) reads as scales on smoothed grass cliffs (`ground_*`, 3b already). Both need the
  geometry or the texture to change, not the normals.
- **Cost.** Frame: none measurable (run smooth6, route, ultra, 3024x1964, DRS off, 3 alternated phases each: p3b 26.81 /
  26.24 / 26.41 ms, smooth shading 25.67 / 26.55 / 26.36 ms; medians 26.41 / 26.36). Meshing, offline on the M4 Pro: the
  field 41 us a section; every one of a section's 4913 corner normals 0.27 ms more (with reflection's overhead; a compile
  asks only for the corners of its moved quads). The classification of the 2 extra cell layers was not timed. Memory: each
  smooth quad is a stub, 40 + 64 bytes instead of a 40-byte record (most of the moved ones were stubs already in 3b: more than two position codes an axis).
- **Fabric API.** Its path (`OwnFrapi`) now smooths too (see 3b), but was not run: the dev instance has no Fabric API.
- Offline check: `tools/shade/smooth/run.sh` (flat ground, a straight step, a diagonal terrace, section borders, coverage of
  every moved face, a trunk's foot, the octahedral code).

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

- balanced on the perf route (≥ 120 fps expected: nothing new is on there by default except with the Realistic style);
- a puddle close-up in rain for the moved march (the rain groups of ab1/ab2 show wet ground, not a puddle mirror).
