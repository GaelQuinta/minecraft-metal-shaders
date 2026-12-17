# Natural terrain (`mcopt.own.mesh.smooth`), experimental

The ground's cubes drawn as slopes by mcopt's own mesher, and shaded smooth. Rendering only: collision and block targeting
stay cubes, so feet may float or sink up to 3/4 of a block on a slope. Off everywhere; built 2026-12-07 as phases 3b and 3c
of the Realistic work (#140), split off on 2026-12-17. Kept as an experiment: not convincing enough in play to turn on
by default, but parts of it may serve elsewhere (per-corner normals in the quad records, the ground classification, the
remesh on a live key).

Keys (all live; a change remeshes every section): `mcopt.own.mesh.smooth` (off), `.amount` (1), `.passes` (2), `.normals`
(true), `.vanillaAo` (false). The smooth normals need the quad records (`mcopt.own.mesh.qrec`, on in `profile=indie`).

## On `main` (2026-12-17, `15ec1a40`)

Split off from #140 and rebased alone onto `main`: no dependence on #140. With #140 it needs two one-line hooks: the soft
edges skip a quad with a smooth normal, and POM's `slanted` test lets such a quad through.

- **Timed** (run `natab`: M4 Pro, AC, `profile=indie` with `mcopt.shade=true`, ultra, 3024x1964, DRS off, vanilla
  textures, the route, 3 alternated phases of 20 s, GPU ms per frame): off 17.27 / 17.28 / 17.04, on 17.10 / 17.03 /
  16.98; medians 17.27 / 17.03: no cost measurable (on is 0.24 ms lower, as large as the spread within the off phases).
- **Seen** (run `natlook`, variant shots inside one run, off / on): the sand terraces of the overview (noon and 10500)
  become dunes; the grass hill near the torch field rolls, plants and torches follow the ground. Where a grass slope
  shows former block sides, their dirt reads as brown patches. PSNR off / on 27.2-29.5 dB.
- Checks: `validate.sh` ALL OK; `own/check.sh` 0 failures (in a fresh output folder: the default one keeps other branches'
  fragment sources); `tools/shade/smooth/run.sh` ALL OK; `lightingcheck` 10 OK; `tools/lang/check.py` 0 problems.

## The slopes (`.smooth`, `.amount`, `.passes`)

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
  another orientation with their own vanilla AO): the smooth shading below removes it.
- Under Fabric API every block goes through `OwnFrapi.emitted`, which never called `OwnSmooth.apply`: the terrain stayed
  cubic there until the smooth shading (fixed: both paths go through `OwnQuads.smoothQuad`).
- Frame cost: none measurable (run smooth-cost, route, ultra native, DRS off: 28.20 ms on / 28.24 ms off, 2 phases each),
  though the sloped quads land in the any-facing bucket the facing cull can't skip. Not measured: the meshing cost on the
  compile threads (22^3 cells and 21^3 corners per section). Collision stays blocky (up to 3/4 block).
- Default off everywhere. It was on in the Realistic profile (#140) from 2026-12-07 to 2026-12-08; then cubes with rounded
  edges (#140's soft edges) were chosen over flattened blocks. The key and its code stay, opt-in and experimental.

## Smooth shading (`.normals`, `.vanillaAo`)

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
  `mcopt.own.mesh.qrec`, on in indie).
- **Shading.** `shade_own_fs`: where `shadeNrm` is set it replaces the face normal for everything downstream (lighting,
  labPBR's TBN, the shadow lookup's offset, dynamic lights), and `thin` is false. (With #140, the soft edges skip the quad.)
- **Vanilla's AO out** (`.vanillaAo=false`, the default): at a smooth quad's corners that touch only ground, open cells and
  decorations, the vertex colour becomes the tint times the face's shade (`OwnBlockRenderer`'s hint: exact); without the
  hint (vanilla's or Fabric API's renderer) the quad's brightest vertex's colour stands in. Corners touching anything else
  (a trunk's foot) keep vanilla's AO. A screen-space AO (`mcopt.shade.ao`) shades the slopes as they are drawn.
- **Seen** (runs smooth5, smooth6; Optimum Realism, ultra; `p3b` = `.normals=false`, same run; on the Realistic branch, before #140 was rebased): the sand terraces and the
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
- **Fabric API.** Its path (`OwnFrapi`) now smooths too (see above), but was not run: the dev instance has no Fabric API.
- Offline check: `tools/shade/smooth/run.sh` (flat ground, a straight step, a diagonal terrace, section borders, coverage of
  every moved face, a trunk's foot, the octahedral code).
