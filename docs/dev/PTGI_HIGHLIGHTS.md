# Built-in surfaces and specular highlights

Roadmap items 10 and 7 ([PTGI_ROADMAP.md](PTGI_ROADMAP.md)). The surface table is always written; the highlights are a test switch, `mcopt.shade.ptgi.test.highlights`, off by default ([PTGI_ISOLATION.md](PTGI_ISOLATION.md#test-switches)).

## The surface table

Without a labPBR pack no vanilla block has a specular response. [`ShadeGiSurfaces`](../../metal/src/main/java/mcopt/metal/shade/ShadeGiSurfaces.java) gives the blocks where one matters a class: a Fresnel reflectance at normal incidence (F0, linear RGB) and a perceptual roughness (GGX alpha is its square).

| Class | Blocks | F0 | Roughness |
| --- | --- | --- | --- |
| Water | water | .02 | .05 |
| Ice, packed ice, blue ice | ice and frosted ice; packed ice; blue ice | .018 | .10, .30, .15 |
| Glass | glass, tinted, stained, panes | .04 | .03 |
| Polished stone | polished andesite, diorite and granite, with their stairs and slabs | .045 | .40 |
| Polished deepslate, blackstone, basalt, tuff | the polished blocks and their shapes (not polished blackstone bricks); smooth basalt goes with basalt | .04 | .45, .40, .55, .55 |
| Quartz, smooth quartz | quartz block, pillar, bricks, chiseled, stairs, slabs; smooth quartz | .045 | .35, .25 |
| Terracotta, glazed terracotta | all colours | .04 | .80, .15 |
| Concrete | all colours (not powder) | .04 | .65 |
| Iron, gold, netherite | the blocks (iron doors and trapdoors too) | (.56, .57, .58), (1, .71, .29), (.30, .28, .28) | .35, .30, .35 |
| Copper, exposed, weathered, oxidized | blocks, cut, chiseled, grates, bulbs, doors, trapdoors, waxed or not | (.95, .64, .54), (.80, .56, .47), (.25, .30, .27), .04 | .35, .45, .65, .75 |
| Obsidian, amethyst, mud | obsidian and crying obsidian; amethyst block and budding; mud | .04, .045, .02 | .20, .25, .40 |
| Cast iron | anvils, cauldrons, iron bars and chains, hoppers, the heavy pressure plate (the light one is gold) | (.56, .57, .58) | .55 (new) |
| Waxed copper, four stages | the copper blocks above, waxed | as unwaxed | .25, .35, .55, .65 (new) |
| Diamond, emerald | the blocks | .17, .05 (new) | .10, .15 (new) |

F0 follows the refractive index, ((n − 1)/(n + 1))², for water (1.33), ice (1.31), glass and glaze (1.5), and quartz and feldspar stone (about 1.55); the metals use measured reflectance. Roughness is kept modest: Minecraft's polished textures are not mirrors, and an ice or glazed floor that read as a mirror would look wrong beside them. Oxidized copper is its patina, a dielectric. Diamond (n 2.42) and emerald (beryl, n 1.58) follow their refractive indices; waxed copper is .10 smoother than bare copper at each stage (the wax fills its scratches); cast and wrought iron is rougher than a worked block. The mod itself defines no gloss for opaque blocks (Glossy glass covers translucent ones, labPBR comes from a pack), so this table is the only one; the rows marked new came with the built-in materials and are the ones to review.

**Where it lives.** A cell carries its class in the fraction of its block state id (`GiCell.sky.y` = id + class/128, exact for ids below 2^17), which no shader read before; the fraction's top bit (64/128) is not part of the class but marks a block vanilla draws full-bright, for look.emitters (`giFullBrightRaster`). So the table needs no memory, no upload and no new binding, and a frame with the switch off cannot change. [`ptgi_surface_defaults.metal`](../../metal/src/main/resources/mcopt/shade/ptgi_surface_defaults.metal) holds the same rows in the same order and decodes them (`giSurfaceClass`, `giSurfaceDefaults`); `GI_HIGHLIGHTS_ONLY` in the pixel fixture fails if the two tables part. Water, ice and glass are there for the reflection work (items 6 and 8); only opaque blocks are highlight receivers, since water, ice and glass are drawn after the guides.

**labPBR wins.** A block any of whose sprites has a specular map in the loaded pack gets no class (`ShadeGiPbr.specularMap`). Its look comes from the pack: the raster's GGX sun highlight (`soPbrGgx` in `terrain_own.metal`) and, for polished metals, the mirror pass. That is also how a pack's highlight is never doubled.

## Built-in materials

`mcopt.shade.ptgi.test.materials` (off by default, [PTGI_ISOLATION.md](PTGI_ISOLATION.md#preview-features)) reads the same table for blurry reflections, and gives full-cube light sources a texture-derived emission mask.

**Reflections.** Every class with roughness at most .6 that is not water, ice or glass (`giSurfaceReflects`) is traced by the rough-reflection passes (`ptgi_rough_reflections.metal`) at its roughness: one visible-normal GGX ray and one light sample per trace texel, the sun through the lobe, the sky where a ray leaves the volume, and the specular filter. The block stays the mod's block with a reflection on it: the composition replaces a share k of the raster colour, the class's Fresnel reflectance (Schlick, its grazing rise held down by the roughness) but at most a third at normal incidence, rising to all of it at grazing, and a metal's reflection is filtered by the block's own raster colour: colour = raster (1 - k) + reflection x albedo x k. Gold reflecting a white floor shows gold-tinted white, and an iron, gold or copper block on a bright floor by day keeps its hue and saturation exactly and about 0.86-0.89 of its brightness (the reflection of the floor and sky is dimmer than the sunlit raster face; `GI_MATERIALS_ONLY` part r). A dielectric reflects its few percent, untinted, under the cap, and its k fades with roughness as the raster's environment reflection on a rough dielectric does (`envRoughVis` in `terrain_own.metal`, 1 − smoothstep(.25, .72, roughness)): polished deepslate keeps .61 of it, polished blackstone and andesite .76, polished basalt and tuff .30, quartz .88, the classes at most .25 rough all of it, metals all of it. Without the fade a near-black polished block under a bright sky reflected about as much light as its own colour and read as wet. Polished blackstone bricks and their shapes have no class: their texture is cracked brick, as deepslate bricks'. A pack's rough guide wins where the terrain wrote one, and a block the pack gives a specular map has no class. Concrete, terracotta and the other matte classes keep the highlights only; with both switches on, the highlights leave the reflecting classes to the rough passes.

**Emission masks.** `ShadeGiEmission` derives, from the vanilla texture, which texels of an already-emitting full cube glow: one smoothstep rule per family on the texel's value, saturation or luma (veins: magma, lit redstone ore, crying obsidian, a charged respawn anchor; fire: a lit furnace's, smoker's and blast furnace's front; lantern: jack o'lantern, lit copper bulbs; framed: redstone lamp, glowstone). The cell then uses the per-texel path a pack's emission map uses, and every glowing face emits on average exactly what that face of the uniform emitter emitted, in its colour (the light level's power in ColorLights' colour where the mod gives one): `giAuthoredPower` emits mask x uniform emission / the mask's mean, under function constant 58 (which every kernel that evaluates an emitter's power takes while the switch is on). The mask decides only where the light comes from: a furnace lights what is in front of it from its low fire and its back and sides stay dark, magma's light comes from its cracks. In composition the visible face shows the switch-off glow (each texel at its brightness against the face's mean, the uniform emission) on its glowing texels only, and the other texels are lit like any surface: magma's cracks glow as before and its crust is dark, a furnace's fire glows and its stone does not. Nothing is concentrated; the mask only removes glow.

## The highlights

`gi_pixel_highlights` ([`ptgi_highlights.metal`](../../metal/src/main/resources/mcopt/shade/ptgi_highlights.metal)) runs once per world pixel at the end of the trace encoder, after the mirror pass, reusing its bindings. It is a separate kernel and never part of `gi_pixel_trace`. For a terrain receiver whose block has a class it adds:

- the sun (or moon): GGX with height-correlated Smith masking and Schlick Fresnel (`giConductorResponse`, the BRDF the conductor paths already use), times `p.sun` and the cosine, times a shadow ray with the volume's exterior skylight and glass or water transmission;
- the brightest placed lights near the receiver: a small pre-pass (`gi_highlight_lights`) keeps the eight lights with the most flux over squared distance for each 8-block tile, within 24 blocks; each is evaluated the same way, as a point (torch, lantern) or as the visible faces of a glowing block, with its own shadow ray to the light or to the block's surface.

Each light's lobe is widened by half the source's angular size (`alpha + r / 2d`, Karis 2013): a torch counts as a sphere of 1/8 block, a block emitter as a sphere of its projected area, the sun as 0.02 radians. That keeps the peak of a near-mirror at or below F times the light's own radiance, so a smooth floor shows the light's reflection rather than an infinitely bright point. A shadow ray is cast only where the unshadowed highlight would be visible after exposure (above 1/4096, fading in up to twice that so the cut leaves no contour), so most pixels, and all pixels of blocks without a class, cost a guide read and a cell read.

Composition adds the image under function constant 46. Without the switch, nothing is dispatched or allocated, and compose is built with the constant undefined.

**Temporal behaviour.** A highlight is view-dependent, so it does not go through the GI filter's history at all. It is recomputed every frame for the pixel's jittered receiver, deterministically: a held view repeats exactly per jitter phase (the fixture checks this bit for bit) and the game's TAA resolves it as it resolves raster shading; a moving camera sees the current view's highlight, so nothing smears.

**What it costs.** One guide and depth read per pixel, a cell read on terrain, and for classed blocks one shadow ray per light whose highlight shows. The pre-pass is at most 1,728 threads over the light list. `GI_HIGHLIGHTS_ONLY=1 GI_HIGHLIGHT_TIMING=1` prints the frame time with the switch on and off; `replay ... stages` with `GI_HIGHLIGHTS=1` and `GI_HIGHLIGHT_CLASS=6` times a real capture with every block polished, the worst case.

## Not done yet

- Held and moving lights (the torch in hand, entity lights) give no highlight; only placed lights in the scene's light list do.
- A pack with specular maps gets no highlights from placed lights on its blocks, only the raster's sun highlight. Carrying the pack's F0 and roughness into the cells would allow it.
- Face normals only: no normal maps, so a highlight on a block is smooth across its face.
- Without the built-in materials (`mcopt.shade.ptgi.test.materials`, on from the Quality preset), non-metals get no sky or environment reflection; with them, classed non-metals of roughness at most .6 get the rough-reflection passes' traced reflection, faded with roughness as the raster's is (see Reflections above). The diffuse term is not reduced by the reflected share (at most a few percent except at grazing views).
- Tile lists are rebuilt every frame, and a tile keeps eight lights: in a room with more than eight strong lights within 24 blocks, a dim one's highlight can stop at a tile boundary.
