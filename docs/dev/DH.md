# Distant Horizons terrain and water: the border with the chunks

Issue #116: a line where the game's chunks end and DH's terrain begins. On `main`, 9c99b87c already matches the far
water's Fresnel and roughness to the near water's, gives the far sea the near water's deep-water limit (from the view
angle and the distance) and gives DH terrain the outer-cascade sky-light shadow. What this note adds sits on top of that.
There are four switches, all on by default and all live. They are in the menu (Distant Horizons, "Edge with distant
terrain") and are read each frame through `ShadeLook.dhFlags`.

| Key | Default | Behaviour |
| --- | --- | --- |
| `mcopt.shade.dh.grass` | true | DH's grass tops get the light of a crossed grass blade, fading out over 190–360 blocks. By colour (green only) up to DH 3.4, by block from 3.5. |
| `mcopt.shade.dh.glow` | true | Lamps glow in DH's terrain as in the chunks (DH 3.5: see "Block ids"). |
| `mcopt.shade.dh.blocks` | true | At startup, DH 3.5: supply the block ids. false: the grass by its colour, no glow. |
| `mcopt.shade.dh.absorption` | true | DH water absorbs along the real path down to its bed, as the near water does (direct mode). |
| `mcopt.shade.dh.shore` | true | Where the near water's ray runs off the end of the last chunk's mesh, the DH surface behind it is used. |
| `mcopt.shade.dh.hazeShadow` | true | The haze a LOD adds takes the clouds' shadow on the air, as the near terrain's does through the volumetric light's air mode (#167, below). Not in the menu. |
| `mcopt.shade.dh.debug` | 0 | 1: DH opaque magenta, DH translucent cyan, near water over full coverage green. 2: up faces and thin cutouts green on both meshes. 3: the block classes (plant green, warm lamp yellow, sea lantern or water blue). |

The flags are bits 1–6 of `ShadeLook.user1.y` (`shadeDh`). Bit 0 stays the far water's screen-space switch, which every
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
  bed: a strip of deep-water colour several pixels wide. `dh_copy` marks fully covered LOD pixels with a negative HDR
  alpha. That is -1 in direct mode 1. With #127's packed distance (mode 2) its negative reciprocal distance already
  marks them. The leaf sway tag (> 1.5) is never overwritten. `terrain_own.metal` then takes the covered DH surface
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

## DH 3.5: faces read from records

DH 3.5.0 (API 7.4.0) dropped the vertex attributes of its terrain on 26.3. A face is one 32-byte record in a 1024-texel-wide
RGBA16 texture (`uQuadRecords`), indexed by `vertex_id / 4`, and the corners of block models are shared through a texel
buffer (`uModelQuadTable`, RGBA32_UINT, four texels a face). DH documents both in `EDhApiTerrainVertexFormat`. Pipeline names,
uniform blocks, pass labels, config schema (v6), the settings we override and the LOD database are those of 3.4.1.

- `DhCompat.Format.RECORD_35` picks the layout. An unknown DH version (a later patch too) still falls back to OpenGL without
  the shaders: see `Profile.distantHorizons`.
- The texture lies on a buffer of ours (`MetalDevice.createTexture`, `ShadeDh.quadRecords`): uploads go to the buffer and the vertex
  stage reads it there, see "Where 3.5's time goes".
- `dh_terrain.vs.metal` decodes the record itself (`dhCorner`, under `SHADE_DH_35`). `SHADE_DH_34` stays defined with it, for the
  uniform blocks and the model faces, so the fragment stage is that of 3.4 except for glass.
- `MetalPipeline.dhTerrainLayout` wants no vertex input and both resources, by name and type.
- DH 3.5 gives translucent faces their texture's opacity, so a pane has a frame and a clear middle. Ours does the same, except on
  water (material 12), whose body and absorption need DH's own alpha.

Checked against DH's GLSL decoder on 1,048,576 random corners (GPU, both decoders in one kernel): light, colour, material, face,
tile, flags, UV and micro offset equal on all. Position differs on 95 corners of waterlogged models, by 1/256 block (a tie in the
rounding of the lowered surface).

Cost and memory with the records still read from the texture, this branch on both versions, M1 Max, 2560x1440 at render scale 0.80, LOD radius 64, DH quality MEDIUM, clouds
frozen. Three launches of each, alternated, each pose timed twice for 8 s in mirrored order; medians of the GPU time per frame:

| Pose | 3.4.1 | 3.5.0 | |
|---|---|---|---|
| hills and the seam | 9.76 ms | 9.97 ms | +0.21 |
| river | 9.85 ms | 10.02 ms | +0.17 |
| plain, eye level | 8.70 ms | 9.00 ms | +0.30 |
| from y 260 | 7.90 ms | 8.04 ms | +0.14 |

GPU memory of the whole game (the 60 s diagnostic line): 1309-1368 MB with 3.4.1, 1109-1167 MB with 3.5.0.

### Where 3.5's time goes

GPU timestamps on every encoder (`mcopt.own.int.encLog`), one launch each, the poses above: the added time is in the vertex stage of
DH's terrain pass, +0.10 to +0.19 ms. Its fragment stage moved by 0.06 ms at most and the draws are the same (286 and 287 from y 260).
Triangles are within 1 % (1.8 to 2.1 million), except on the plain: 1.83 million against 1.70.

A bench of that vertex stage alone (1,024,000 faces in 250 draws, half of them model faces, a record texture a draw; medians of 7):

| Records read from | GPU time | over 3.4's vertices |
|---|---|---|
| 3.4's vertex attributes | 0.692 ms | |
| the texture, as DH's stage does | 0.806 ms | +0.114 |
| the texture, uncompressed / linear | 0.789 / 0.785 ms | +0.097 / +0.092 |
| the texture, through an integer view | 0.765 ms | +0.072 |
| a buffer | 0.743 ms | +0.050 |
| a buffer, the model table too | 0.743 ms | +0.051 |

Reading the third texel only for the faces that need it was slower in every mix (+0.18 against +0.10 ms in an earlier run).

In the game, a test build that switched between the two readings live (5 s phases, buffer texture texture buffer, twice; three launches):

| Pose | texture -> buffer, each launch | median |
|---|---|---|
| hills and the seam | -0.133, -0.141, -0.161 ms | -0.14 |
| plain, eye level | -0.152, -0.129, +0.023 ms (one phase of 9.65 ms among 8.9 to 9.1) | -0.13 |
| from y 260 | -0.177, -0.124, -0.139 ms | -0.14 |

Pictures of the two readings in one run differ as much as two pictures of the same reading. GPU memory: 1081-1084 MB, against
1108-1130 MB with the texture and 1324-1338 MB with 3.4.1, same day. What is left over 3.4.1 was not settled: nine separate launches
that day drifted by up to 0.5 ms (other programs on the CPU) and did not even show the gain above. Compare by switching inside one run.

### Block ids

A record also holds a 24-bit block id, which a shader mod supplies through
`AbstractDhApiRenderDefinition.getBlockId(IDhApiBlockStateWrapper)` (0 by default; called from DH's workers;
`clearRenderDataCache()` when the ids change). DH merges two faces only when their ids are equal (`BufferQuad.tryMerge`), so an id
for each block would split faces and give back the memory 3.5 saves. `DhBlocks` gives four classes instead, through
`DhBlockIdMixin`: 0 (everything lit alike), plant, warm lamp, sea lantern. They travel in the four material bits of
`DhOut.pk`, where our stages only read water (12), so there is no new varying.

- **Plants.** DH's folded grass keeps the id of the grass itself, not of the block under it (seen with `dh.debug=3`). The colour test
  it replaces wanted green over red: the grass of savannas and badlands never passed it and stayed flat and pale.
  Leaf litter, petals and wildflowers are vegetation to the game too, but lie flat: they stay at 0 (`DhBlocks.kind`).
- **Lamps.** The chunks find a lamp's hot texels by their colour. Far away the texture is close to its mean and has none left, so a
  lamp takes the mean of that glow over its texture. Computed from the game's sprites with the formulas of `terrain_own.metal`, it
  is the mean linear colour times 1.1 to 1.9 (glowstone 1.1, shroomlight 1.3, redstone lamp 1.5, ochre froglight 1.9 in red): one
  factor, (1.25, 1.25, 0.7), and 0.76 of the light received. Lit pumpkins are left out: they glow on one face and an id can't say which.
- **Night.** DH's target is 8 bits and ends at display white. Lamps passed it, red stopped there while green went on, and orange
  turned yellow, with or without the glow. `dh_terrain.fs` now scales a lamp's colour to 0.98 of display white.

Mean display colour of a 10 x 12 wall of each block, 95 blocks away in the chunks and 155 away in DH's terrain (more air in between):

| | chunks | DH, glow | DH, no glow |
|---|---|---|---|
| shroomlight, noon | 215 149 99 | 206 150 103 | 197 127 95 |
| glowstone, noon | 187 133 92 | 175 136 99 | 161 112 92 |
| sea lantern, noon | 107 142 145 | 135 144 137 | 161 155 139 |
| shroomlight, midnight | 252 171 80 | 229 149 32 | 229 168 27 |
| ochre froglight, midnight | 252 238 199 | 227 212 147 | 227 223 140 |
| sea lantern, midnight | 194 216 215 | 208 211 190 | 221 215 151 |

- **Lava, tried and dropped.** `shadeLavaGlow` made far lava worse at night: 228 159 42 against 241 140 5 in the chunks and 230 141 10
  without it (the hold above keeps the blue that the chunks' display curve takes out). At noon it was better: 204 147 96 against
  209 138 83, and 229 152 94 without it. Compare lava inside one run: its texture is animated, two runs show different frames.

Cost, with the classes (lava still among them) against a build without the code, both on 3.5.0, set up as above, three alternated
launches of each: hills 9.86 -> 9.97 ms, river 9.94 -> 10.03, plain 8.98 -> 9.01, from y 260 8.03 -> 8.14. GPU memory did not move
(1109-1139 MB and 1109-1130 MB).

## The haze on the LODs (#167)

Same rays on both meshes (the seam views of `mcopt.shade.dh.debug`, #228) had shown the lighting equal and the haze a LOD
adds brighter than the haze over the chunk in front of it. The cause: the near terrain gets its haze in the final pass
with the sun whole, and the volumetric light's air mode then takes out of it the glow of the air that lies in shadow,
under a broken sky the clouds' shadow; the LODs are not in that pass's depth, so nothing took it out of theirs.

`dhHazeSun` (`dh_terrain.fs.metal`, `mcopt.shade.dh.hazeShadow`) gives the LODs the lit share of their ray's air from
three taps of the clouds' shadow map, each weighted by the air layer's density as the march weights its steps and faded
for air up in the cloud layer as `shadeCloudShadowRay` fades it. Air past the map counts as lit. The share is scaled by
the air mode's own gain (`mcopt.shade.vl.airShadow`), which `ShadeVl` hands to `ShadeLook` each frame it runs and which
travels in `handGlow.w`: 0 while the air mode is not running (two frames' memory), so the chunks and the LODs keep the sun
whole together then, and 0 while the march cuts the sky's haze itself (`mcopt.shade.vl.airSkyCut` above 0 without the
froxels, which do not follow that key: the LODs are sky to the march). The clouds' dev switch that takes their shadow out
of the march takes it out here too.

Not the same as the chunks with `mcopt.shade.mistSun` away from 1: the share scales the haze's whole sun term, the mist's
gain included, while the air mode takes the mist's sun part back without that gain. Not measured; at the default of 1 the
two agree.

DH − chunks over the same rays, fog over black, then the final picture (M1 Max, 2560 × 1440, Balanced, 8 chunks, DH 3.4.1,
frozen clouds, fixed exposure, about 83,000 pairs at a mean range of 120 blocks, 283,000 in the down view; one launch, the
key switched between shots; % of the chunks' luma; two shots of one setting differ by up to about 1 point):

| View | Fog over black, off | on | Final picture, off | on |
| --- | ---: | ---: | ---: | ---: |
| hilltop, noon | +16.9 | +2.3 | +6.6 | +2.6 |
| hilltop, 1000, toward the sun | +25.4 | +8.5 | +16.9 | +7.4 |
| hilltop, 9000 | +27.4 | −0.2 | +15.7 | +3.7 |
| hilltop, 11500 | +38.7 | +12.4 | +30.0 | +14.6 |
| from above, noon, looking down 35° | +20.3 | +3.0 | +11.7 | +8.1 |

- At 11500 the terrain's own long shadows darken the chunks' air. A LOD has no shadow map to read, so that part stays.
  With the clouds' shadows switched off altogether (`mcopt.shade.clouds.shadows=false`) the difference there was +21.9 %
  in an earlier launch: that is the terrain's shadows alone.
- Toward the morning sun what stays is the aerial blend's glow around the sun (`shadeAerialSunGlow`), which the air mode
  shadows on the chunks too. Taking its share out of the LODs as well was tried: fog over black went from +8.6 % to −6.9 %
  there (the final picture from +7.5 % to −1.6 %), the other four views moved by less than 1 point, and the cost on top
  of `main` about doubled (0.35 to 0.61 ms in the three views below). Left out.
- What is left of the final picture's difference in the down view is lighting, not haze.
- Two taps left +3.6 % of fog at noon, four +2.6 % against three's +2.5 % (an earlier launch, on the earlier `main`).
- Tried and left out, since neither came closer to the chunks than the noise between shots: the mist layer's density
  added to the weights (fog over black +3.7 against +2.7 at noon, +14.4 against +13.5 at 11500, the final picture within
  0.4 everywhere), and ending the taps where the air march ends (measured at render distance 12:
  +2.2 against +1.7 at noon, +1.3 against +0.8 at 9000, +2.9 against +2.5 looking down).

Cost, GPU ms a frame, same settings, three still views, uncapped: three launches of this branch alternated with three of
`main` (bca5f867), and inside each launch the key off and on in alternated 6-second phases.

| View | `main` | key off | key on | on − off in each launch |
| --- | ---: | ---: | ---: | --- |
| from above (y 200, down 15°), noon | 9.12 | 8.97 | 9.25 | +0.28, +0.29, +0.25 |
| hilltop, noon | 10.62 | 10.42 | 10.62 | +0.20, +0.21, +0.17 |
| hilltop, 1000, toward the sun | 10.93 | 10.93 | 11.13 | +0.19, +0.19, +0.13 |

Against `main` the launches themselves differ by as much as the key does (`main`'s three gave 9.09 to 9.16, 10.59 to 10.63
and 10.84 to 11.07), so the columns say only that the key off is not dearer than `main`; the cost is the last column.

The same function marked `noinline` (an earlier form of it) cost +0.90, +0.58 and +0.61 ms with the key on and +0.55,
+0.39 and +0.36 ms with it off (four launches against four of `main`): a call in this fragment is dearer than the code.

## Open

- A DH water fragment over another translucent DH surface (ice, the side of a fall) reads that surface's alpha as a
  bed code, which can make shallow-looking patches. Its frequency is not measured.
- With blindness or the border fog, the shore's DH surface is fogged twice.
- With DH's dithered hand-over to the chunks (its fragment uniform `dither`), the band can lose the bed code where
  DH's opaque surfaces overdraw.
- The far water still mirrors no terrain.
