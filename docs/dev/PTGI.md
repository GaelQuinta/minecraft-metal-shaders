# Path-traced global illumination

A torch around a corner can light the wall in front of you. Sunlight hitting a sandstone floor can carry its color onto the ceiling. The native Metal renderer computes these effects by tracing light through a finite piece of the Minecraft world, including surfaces outside the camera view. Rasterization still determines which surface is visible at each world pixel. The path tracer estimates illumination for that surface, and the compositor applies it to the original texture.

## Trying it

Global illumination (GI) is an experimental feature and defaults to off. First turn on Shaders → Experimental → Experimental features and restart the game; until then GI has no options, no key and no code in the renderer. After that, enable the HDR shader pipeline and Improved lighting, then press K in a world. The action bar shows the new setting. The controls are on their own page, Shaders → Experimental → Path-traced lighting. [How GI is kept apart from the rest of the renderer](PTGI_ISOLATION.md) Rebind the shortcut under Options → Controls → Key Binds → Gameplay → Toggle path-traced lighting. Test switches for estimators still being compared are off by default; their bindings exist only with `-Dmcopt.shade.ptgi.dev=true` and are unbound. They are described in [PTGI_ISOLATION.md](PTGI_ISOLATION.md#test-switches). To compare the lighting, keep the camera still after each toggle and allow the new estimate to settle.

GI requires the native shader pipeline and a Metal device reporting both hardware ray tracing and Apple GPU family 9 support, which includes M3 and later Macs. When GI cannot run (an older Mac, HDR or Improved lighting off, or one of its hooks missing after a clash with another mod or a game update), its switch on the page is greyed out and names the reason, and the action bar says it once when the switch is on; an error while tracing turns GI off with a line in the action bar and the details in the log. Automatic denoising selects the Metal compute denoiser, which is available on hardware supported by GI; the moving-light channel, lamp changes and light detail work only under it. The MetalFX temporal denoised scaler can be chosen by name on a compatible macOS 26+ runtime and device when the build includes its SDK interface, and falls back to Metal compute where it is missing. Use the debug HUD to confirm the active method.

| Control | Default | What it changes |
| --- | --- | --- |
| Preset | Same as shaders | Follows the shader preset (Performance, Balanced, Quality, Ultra), or picks one, or None; sets ray resolution, bounces, scene size, distant terrain and the effects it names together. A setting changed by hand stays and shows Custom; Back to preset undoes it ([levels](PTGI_ISOLATION.md#quality-levels-and-the-frame-budget)). |
| Hold frame rate | Off | Lowers the ray resolution, then the costliest effect, while the Target FPS is missed. |
| Scene size | the preset's (64 blocks) | Width of the near-world cube. Choose 32, 64 or 96 blocks to trade scene coverage for build and tracing cost. |
| Ray resolution | the preset's (Auto without one) | Manual tiers are 25%, 33%, 40%, 50% and 100% of the world raster on each axis. Half resolution traces about a quarter of the locations. |
| Rays per pixel | 1 (every preset) | Camera paths at each traced location, adjustable up to 8. Fractional settings distribute the extra paths across pixels and frames. |
| Bounces | the preset's (2 without one) | Maximum number of surface bounces on a path, adjustable from 1 to 8. |
| Denoiser | Automatic | Automatic (Metal compute), explicit Metal compute, or MetalFX. Denoise (Advanced) also exposes the unfiltered result when disabled. |
| Show timings (Advanced) | Off | GPU time of tracing, denoising and scene upkeep in the top left corner (also in F3). |

The page's other sections (Reflections, Lights, Shadows, Sky and atmosphere) hold the phase 2 effects under player names, and its Advanced sub-page the look-matching switches, light path methods, trials and developer views ([isolation](PTGI_ISOLATION.md#preview-features)).

World resolution controls the rasterized geometry and texture detail. GI resolution controls how many of those locations get fresh lighting estimates. Auto evaluates 50%, 40% and one-third against a target of 500,000 traced locations at the output allocation size, then falls back to 25%. The active ray grid follows the world viewport. For a repeatable test, fix both resolutions and record the actual world and ray dimensions from the HUD. [Settings](../../metal/src/main/java/mcopt/metal/shade/ShadeGiOptions.java) · [Grid selection](../../metal/src/main/java/mcopt/metal/shade/ShadePixelGi.java)

## From a loaded world to a lit pixel

### Publishing a ray scene

`ShadePathGi.frame` gates the feature on the experimental switch (`ShadeExperimental.PTGI`, read at startup) and on shader, HDR and lighting settings. It starts the near scene and asks Metal to accept the device before enabling GI work. With the feature disabled, the renderer uses its ordinary raster path and its ordinary shader variants; the GI variants of the terrain, entity and TAA shaders are built only while a traced scene runs. An unsupported device can keep a saved GI preference without starting section capture or prewarming GI shader variants. Disconnecting or changing worlds releases the old scene and image history. Passing through an unsupported fog medium suspends tracing and clears history so a later frame can resume on the retained world. [Lifecycle](../../metal/src/main/java/mcopt/metal/shade/ShadePathGi.java) · [Near-scene controller](../../metal/src/main/java/mcopt/metal/shade/ShadeChunkGi.java)

The render thread snapshots loaded 16³ block sections around the camera. A worker builds Metal acceleration structures for intersections, alongside material and emitter data. A publication keeps the geometry, origin and associated data together. This matters when walking across a section boundary or placing a block while the GPU is tracing an earlier frame. Local block and skylight changes mark sections for an update; an update that leaves a section's shapes as they were (an observer clock, redstone power) keeps its acceleration structure and replaces only its material data. Until a usable publication covers a visible receiver, that surface can retain its raster lighting. [Section capture](../../metal/src/main/java/mcopt/metal/shade/ShadeGiSections.java) · [Native publication](../../metal/src/main/native/mcgi.m)

Full blocks supply faces directly. Supported partial models supply baked rectangles with their sprite coordinates. A fence rail and a stair tread can then receive and occlude light at their actual positions. Any other block with a collision shape, a chest, bed, anvil, hopper, cauldron, path block or another mod's furniture, is traced as the boxes of its outline in its model's colour; blocks a player walks through (flowers, signs, banners, rails), light sources (their light is a point inside them), see-through full cubes, panes and other glass (another mod's glass slab) stay out ([classification check](../../tools/shade/gipixelcheck/blocks.sh)). These boxes only stop and bounce light: the visible model's faces keep their raster light, and a surface inside the boxes (a bell inside its frame's box, the floor under it) starts its rays outside them ([furniture check](../../tools/shade/gipixelcheck/furniture.h)). Material data provides the color that a bounce carries onward. Other mods' blocks are read by what the game says about them: their glass (tagged `c:glass_blocks` or `c:glass_panes`, or a block that does not occlude, sounds like glass and draws no solid quad) absorbs by its texture's colour as stained glass does, a liquid with the water tag is traced as water, a light source that is not a full cube and has no colour in the coloured-light table shines in its brightest texture's colour, and the built-in emission masks match vanilla textures only. Optional modes add posed entity models and alpha-tested grass or flowers, increasing geometry and update work. Distant terrain lighting extends transport to the surface of loaded Overworld terrain out to about 192 blocks. Its simplified exterior cannot reconstruct the cavities or interiors beyond the detailed near scene. A preview switch, `mcopt.shade.ptgi.test.farRange` (off by default), removes the strip of raster lighting where the near scene meets it and ramps one trace into the other ([far range](../../metal/src/main/resources/mcopt/shade/ptgi_far_band.metal), [isolation](PTGI_ISOLATION.md#preview-features)). [Baked model geometry](../../metal/src/main/java/mcopt/metal/shade/ShadeGiArchitecture.java) · [Materials](../../metal/src/main/java/mcopt/metal/shade/ShadeGiMaterials.java) · [Distant terrain](../../metal/src/main/java/mcopt/metal/shade/ShadeFarGi.java)

### Following the light

The opaque HDR pass records a material guide, the depth of the exact rasterized receiver and the lighting contribution eligible for replacement. The tracer reconstructs a world position at selected locations on the ray grid. The visible surface provides the start of the path, so an offscreen lamp or sunlit wall can contribute if a ray reaches it. The module manifest lists the production Metal sources in compilation order and is also used by the native test harness. [Frame integration](../../metal/src/main/java/mcopt/metal/shade/ShadePost.java) · [Receiver guides](../../metal/src/main/resources/mcopt/shade/ptgi_guides.metal) · [Shader manifest](../../metal/src/main/resources/mcopt/shade/ptgi_pipeline.txt)

At a diffuse surface the integrator samples an outgoing direction, weights the remaining light by the surface response and intersects the ray with the scene. A hit can contribute emission or another reflected bounce. A ray that reaches the environment can sample directional sky light. The renderer also samples likely light sources and tests visibility to them. This helps a small lamp or a sunlit opening contribute even when an unguided diffuse ray would seldom find it. Source selection probabilities enter the estimate. Colored glass and water attenuate paths as they cross supported volumes. The finite scene, simplified materials, bounce limit and user-adjustable bounce strength all affect how closely the result approximates light transport. The directional light is the one the raster terrain is lit by: the sun by day and, once the sun is 0.06 below the horizon, the moon, with its phase (a new moon gives 35% of a full one), its cool tint, rain's dimming and the shadow pass's quantised direction, all from `ShadeSky`. The tracer cannot tell them apart, so moonlight bounces, passes windows and casts traced shadows as sunlight does; the receiver's own direct sun or moon stays the raster's shadow-mapped term. Between sunset and moonrise there is an interval with neither, in raster and GI alike, and the light swaps inside it. Rain and thunder dim the sun and grey the sky over five seconds; the compute filter's steady history limit follows such changes without restarting history (`GI_WEATHER` in the [pixel fixture](../../tools/shade/gipixelcheck/README.md)). [Path integrator](../../metal/src/main/resources/mcopt/shade/ptgi_integrator.metal) · [Intersections](../../metal/src/main/resources/mcopt/shade/ptgi_world_trace.metal) · [Emitter sampling](../../metal/src/main/resources/mcopt/shade/ptgi_emitters.metal)

Traced block lights, moving lights and secondary light connections have separate controls. On the compute path the primary handheld light can be evaluated separately from the accumulated indirect light, so a moving hand can change a shadow while a static wall retains its bounce estimate. Smooth metals in a compatible labPBR pack can also opt into polished reflections. A preview switch, `mcopt.shade.ptgi.test.reflections` (off by default), lets still water mirror terrain and sky with one traced ray per trace-grid texel in a kernel of its own, handing anything it cannot see back to the screen-space reflection, and glass mirror them with Schlick's Fresnel for n = 1.5 (sub-switch `.glass`) ([traced water mirror](../../metal/src/main/resources/mcopt/shade/ptgi_water_reflections.metal), [isolation](PTGI_ISOLATION.md#preview-features)). A second preview, `mcopt.shade.ptgi.test.roughReflections`, gives rough labPBR metals a blurry traced reflection with a specular filter of its own ([rough metal reflections](../../metal/src/main/resources/mcopt/shade/ptgi_rough_reflections.metal), [isolation](PTGI_ISOLATION.md#preview-features)). These material and source paths have different visibility costs. A one-path setting therefore describes the camera sampling budget, and the actual number of hardware intersections depends on the lights and surfaces encountered. [Light connections](../../metal/src/main/resources/mcopt/shade/ptgi_light_paths.metal) · [Mirror paths](../../metal/src/main/resources/mcopt/shade/ptgi_mirror_paths.metal)

### Reconstructing a sparse estimate

One sample on a dark receiver might reach a bright lamp while the next misses it. Metal compute reprojects prior observations using backward motion, then checks depth, orientation and surface identity before blending them. A steady block face can accumulate up to 320 observations. Ordinary movement brings the limit down to 32, or up to 64 for a validated grazing plane. Changes in lighting shorten the history. A camera jump of more than four blocks in one frame, a long frame gap or a change in sampling configuration resets it. When an edited scene is published, local rejection also lets a lamp or a newly placed shutter change the affected region without clearing an entire settled room. A shape edit (a door, trapdoor or fence gate turning, a block placed or broken) counts only the cells whose shape boxes changed, not their whole 16-block section. Under the compute filter, receivers within 12 blocks that can see those cells (a line walked through the opaque cells) keep a history of at most 6 frames while the edit is marked (24 frames), so their light follows the change within 16 to 19 frames instead of restarting; receivers that see none of them keep their history. With the light memory or bounce reuse switches on, receivers within 12 blocks of the changed cells also start those memories anew on the publication frame. Receivers whose sampled direct light passes through the changed cells, up to its nearest blocker, still restart on the publication frame, as do receivers on the changed cells. MetalFX keeps the reactive mask: full within 4 blocks, none beyond 12. [Compute filter](../../metal/src/main/resources/mcopt/shade/ptgi_denoise.metal) · [Native filter dispatch](../../metal/src/main/native/mcgifilter.h)

At reduced ray resolution, a thin model can fall between regular sample centers. The compute path can move selected observations within their original pixel footprints and carry their true positions through reconstruction. Baked face identity helps stop disconnected, coplanar slats from sharing light. Spatial filtering and composition check neighboring observations against the surface being shaded. Reconstruction estimates lighting per color channel, then applies the world-raster texture. This distinction matters for saturated book spines or a dark mortar line beside bright stone. Missing support at a thin edge can still reveal raster lighting or produce a visible transition. [Composition](../../metal/src/main/resources/mcopt/shade/ptgi_compose.metal)

MetalFX consumes the same traced scene but runs Apple's temporal denoiser, with linear HDR color, diffuse and specular material guides, normal, roughness, depth, backward motion and a reactive mask. It denoises the ray grid at 1:1. Its result is not linear in its input: where much of the light comes as rare bright samples, as round a lamp at night, it returns less light than was traced (22% less in a lamp-lit room's captures, 9% outdoors by day, where the compute filter keeps it within 0.3%); by default its result is scaled back to the traced light at low frequency (`mcopt.shade.ptgi.test.metalfxEnergy`, on unless set false; in game the lamp-lit room went from 12% to 1% below the compute filter's picture) ([PTGI_ISOLATION.md](PTGI_ISOLATION.md#metalfx-energy)). The existing temporal upscaler handles antialiasing and display resolution after composition. The composed opaque lighting is normally available before water, translucent geometry and particles. Farther downstream, the temporal upscaler can use GI guides at a stationary, validated geometric edge to resolve partial pixel coverage. Two intersecting opaque faces or a supported foreground model can supply that evidence. Motion or an ambiguous silhouette returns the pixel to ordinary temporal reconstruction. [MetalFX setup and resolve](../../metal/src/main/native/mcgipixel.m) · [Temporal upscale](../../metal/src/main/resources/mcopt/shade/taa.metal)

## Measurements

### Standalone fullscreen performance

A 20-GPU-core M4 Pro rendered a torch-lit bookshelf at 3456 × 2168 on its 120 Hz built-in display. World resolution was fixed at 59%. Both GI runs used one-third ray resolution, one path and two diffuse bounces. Each entry covers ten seconds in the same scene. The moving camera followed a repeated lateral sway. Native drawable presentation timestamps measured displayed frames, with image readback disabled during timing.

| Renderer | Fixed camera FPS | Moving camera FPS | Moving 99th-percentile presentation interval |
| --- | ---: | ---: | ---: |
| Upstream `7135513`, GI off | 115.6 | 119.7 | 8.3 ms |
| Standalone, GI off | 120.0 | 117.5 | 16.7 ms |
| Standalone, MetalFX GI | — | 50.9 | 25.0 ms |
| Standalone, Metal compute GI | — | 59.6 | 25.0 ms |

One-third resolution with Metal compute is a practical starting point on that M4 Pro. The GI-off trials were close to the 120 FPS cap and varied between runs. A longer paired route is needed to estimate small overheads or predict sustained performance. The standalone client also accepted K during play, selected MetalFX automatically on that system and stayed on raster lighting when the master shader switch was disabled with GI still requested.

### Earlier low-light stability survey

The following image-quality measurements come from the earlier `.10` preview. They have a different purpose and configuration from the standalone timing above. A fixed bookshelf scene at 1920 × 1200 used a 59% world raster, Metal compute, one path and two bounces. Each tier settled for 320 frames and was recorded for 92 frames, covering four complete 23-phase jitter cycles. The analysis sampled one display texel per 2 × 2 area. It selected 256,319 dark sites that varied by less than one 8-bit luminance code in GI-off imagery and two independently seeded 512-path full-grid references.

| GI tier | Active ray grid | Dark sites with temporal standard deviation above 4 codes |
| --- | ---: | ---: |
| Off | — | 0 |
| 25% | 284 × 177 | 43 |
| 33% | 378 × 236 | 3 |
| 40% | 454 × 284 | 1 |
| 50% | 567 × 354 | 0 |
| 100% | 1133 × 708 | 5,043 |

Each count identifies a screen location over the whole sequence. A count of zero still permits a short single-frame jump or fluctuations below the threshold. Full resolution was measured after a live switch from 50%. The cause of its regression and the result of starting cold at 100% remain open. For gameplay on the M4 Pro, use 33% to 50% as a starting range. At 50%, the ray grid samples more thin geometry at a higher frame cost.

## Visual reference

The portal cave was captured on an earlier preview at 1920 × 1200 and 40% ray resolution, using the same camera and matched exposure. Look at the stone under the overhang, where light from the portal reaches beyond the emissive blocks.

![Portal cave with GI off on the left and on on the right. Violet light reaches the stone under the overhang.](../../media/ptgi/portal-cave-gi.jpg)

The arcade compares upstream lighting with an earlier two-bounce preview. Camera position and aim matched, and the measured exposure difference was under 0.002%. The sandstone floor in sunlight adds warm reflected light to the wall behind the bookcase and the shaded ceiling.

![Sandstone arcade with upstream lighting on the left and GI on the right. Warm reflected light reaches the shaded wall.](../../media/ptgi/sandstone-arcade-gi.jpg)

## Reproducing and extending the tests

From the repository root, build with JDK 25 and run the hardware fixtures on a supported Mac with Xcode command-line tools. The native suite uses the production shaders and includes independent area-light integrals, real intersections, moving receivers, local edits and disconnected rails. The upscale fixtures isolate temporal edge coverage and HDR neighborhood variance. [Native fixture runner](../../tools/shade/gipixelcheck/run.sh) · [Temporal upscale runner](../../tools/shade/taatest/run.sh)

```sh
./gradlew :metal:build
GI_FILTER=compute tools/shade/gipixelcheck/run.sh
tools/shade/taatest/run.sh compile
tools/shade/taatest/run.sh crease
tools/shade/taatest/run.sh moments
```

For an isolated GPU timing run at one-third scale, use `GI_TIMING_ONLY=1 GI_WIDTH=1920 GI_HEIGHT=1200 GI_DIVISOR=3 GI_FILTER=compute tools/shade/gipixelcheck/run.sh`. Its timing covers the fixture workload. Use physical presentation timestamps from the running game for FPS comparisons. Record the device, drawable, world and ray extents, active denoiser, paths, bounces, camera motion, warmup and capture length alongside the result.

| Regression to look for | Check in game |
| --- | --- |
| Lost offscreen transport or light leaking through a wall | Face a white wall in a sealed room with sea lanterns behind the camera. Add an opaque divider, then try red and blue stained glass. Compare the Indirect only view with exposure held fixed. |
| Stale lighting after edits or motion | Remove a torch, close a doorway and walk sideways past a bright opening. Watch the newly exposed wall in motion and after stopping. Compare Raw rays and Scene to separate sampling from history. |
| Detail loss or flicker around thin geometry | Frame a fence against a differently lit wall. Compare 33% and 50%, then check Coverage. Green indicates where traced lighting is applied. Check the contrast on both sides of the edge. |
| Incorrect state after a change | Toggle GI and Improved lighting, change world, and return from an unsupported fog medium. Check the HUD and compare GI off against the same camera in upstream. |

Further tests that would narrow the remaining uncertainties include a cold-start versus live-switch 100% capture with the same random seeds, long moving low-light comparisons of both denoisers, and physically measured fallback on M1/M2. Base M4 performance, Distant Horizons compatibility and sustained fullscreen behavior across VSync and dynamic world-resolution settings also need independent runs.

Planned work: [PTGI_ROADMAP.md](PTGI_ROADMAP.md).
