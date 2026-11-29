# Native path-traced global illumination

Press **K** in a world to switch path-traced lighting on or off from the same camera position. The action bar shows the new setting. Change the shortcut under **Options → Controls → Key Binds → Gameplay → Toggle path-traced lighting**.

In **Shaders → Lighting → Global illumination**, enable **Path-traced lighting**. This requires the HDR shader pipeline, **Improved lighting**, and hardware ray tracing on an Apple9-family GPU or newer, including M3 and M4 Macs. The default uses one path per traced pixel, up to two diffuse bounces, a 64-block scene and automatic tracing resolution. Auto chooses the densest of 50%, 40%, one-third and 25% that fits 500,000 traced pixels at the full output allocation. Each axis rounds up independently. Larger displays use 25% when every tier exceeds the target. At native world resolution, 1600×900 selects 50% (800×450), 1920×1200 selects 40% (768×480), 2560×1440 selects one-third (854×480), and 3456×2168 selects 25% (864×542). UI resolution is independent.

![Matched stock and path-traced views of a village, library and woodland](../../media/ptgi/stock-and-path-traced-scenes.jpg)

The upper row shows the public 2.0.1-alpha renderer and the lower row shows the path tracer at the same camera position and aim. The sun directions matched and the largest exposure difference was 0.000684 EV. [Courtyard comparison](../../media/ptgi/courtyard.jpg)

## Playing on an M4 Pro

On a 20-core M4 Pro at 3456×2168, two lamp-lit interiors illustrate the tradeoff between ray density and world detail. With the world resolution targeting 60 FPS, 25% and one-third ray resolution both delivered 66–70 real FPS during movement. At 25%, the world pass covered 53% and 69% of the display pixels in the two interiors. At one-third, it covered 35% and 45%. These runs used one path per traced pixel, two diffuse bounces, MetalFX denoising, a fixed 77° field of view and disabled interpolation. Each measurement used the actual drawable presentation time.

The placed-light sampler tests a pair of candidate sources at each primary receiver. The source probabilities account for nearby geometry and light color, and the selected source gets a visibility ray. In a fixed 1920×1200 portal-wall view, normalized luminance error against a full-resolution, eight-sample reference fell from 36% with the previous one-third setting to 4.2% with the revised sampling at 40%. On a moving lantern edge, smoothing the rasterized emissive coverage reduced measured temporal variation by 14% at the same one-third ray setting. Both measures depend on the scene and camera.

These measurements compare public 2.0.1-alpha and the renderer at `f4f95d8f` on a 20-GPU-core M4 Pro with 24 GB of memory and the built-in 120 Hz display. They used Minecraft 26.3, Fabric Loader 0.19.5, Java 25 and macOS 27.2. World and output resolution were fixed at 1920×1200. The Lighting menu enabled the default path tracer, MetalFX denoising and direct presentation. Minecraft VSync was on and frame interpolation was off.

| Scene | Stock real FPS | Path-traced real FPS | Path-traced median input poll to display | Path-traced 99th-percentile display interval |
| --- | ---: | ---: | ---: | ---: |
| Village | 119.6 | 68.2 | 39.8 ms | 16.7 ms |
| Library | 118.4 | 60.9 | 42.4 ms | 25.0 ms |
| Forest | 116.5 | 79.3 | 39.7 ms | 16.7 ms |

Rates count distinct Metal drawable presentation times. All 2,922 measured path-traced frames had active GI. Scene coverage, world resolution, source count and path depth affect frame cost. In an earlier preview, fixed 2560×1600 world resolution and three bounces delivered 41–52 real FPS.

| Lighting control | What it changes |
| --- | --- |
| **Ray-tracing resolution** | Auto selects a tier from the output allocation. Manual choices trace one-quarter, one-third, two-fifths, one-half or all of each world-render axis. At 1920×1200, 40% traces 768×480. Fractional dimensions round up. World dynamic resolution adjusts the trace dimensions within the selected tier. Small viewport changes can keep the existing grid and history. |
| **Rays per pixel** | Trace 1–8 paths per receiver. Quarter steps distribute extra paths over different pixels each frame. |
| **Diffuse bounces** | Follow up to 1–8 surface reflections. An extra bounce lets light reach farther around corners. |
| **Traced scene width** | Capture a 32-, 64- or 96-block cube, including surfaces and sources outside the camera view. |
| **Denoising method** | **Automatic** uses the MetalFX temporal denoised scaler on supported macOS 26+ devices. **Metal compute** uses the renderer’s temporal filter. The switch takes effect live. |
| **Emitter path samples** | Connect a receiver to diffuse surfaces reached from the source. Raising the sample count considers more candidate surfaces before choosing one visibility ray. Zero uses camera paths. |
| **Secondary light connections** | At two or more bounces, connect the first camera hit to a source-lit patch. This improves convergence when a torch or sunlit patch reflects from two walls. Defaults off. |
| **Deep bounces for placed lights** | Reuse estimates of static diffuse illumination on opaque block faces up to eight bounces deep. Uses 2.75 MiB of additional GPU buffers and needs several frames to settle. Defaults off. |

At a 3456×2168 full-screen output, the preceding release’s automatic one-third ray tier and dynamic world resolution targeting 60 delivered 65.3–66.4 real FPS across two workshop passes, an overlook and a forest. The renderer used MetalFX denoising, VSync off and real frames. Median world scale ranged from 63% to 73% per axis. The 99th-percentile physical display interval ranged from 23.3 to 23.4 ms. MetalFX retained more detail through foliage than the compute denoiser in separate matched fixed-camera tests.

With a fixed 2074×1301 world raster and the same 3456×2168 output, the dense workshop displayed 49.4 real FPS at half tracing resolution, 75.5 at one-third and 89.4 at one-quarter using MetalFX denoising. The corresponding ray grids were 1037×651, 692×434 and 519×326. Only the trace grid changed. At a true 3456×2168 world raster in the same dense workshop, the three MetalFX tiers delivered 20.9, 36.4 and 49.3 real FPS. Metal compute delivered 27.3, 44.5 and 57.3. In separate 1920×1200 fixed-camera measurements against an eight-sample full-resolution reference, normalized RGB error in the village was 0.157, 0.204 and 0.288 at those three tiers. In the library it was 0.372, 0.417 and 0.438.

**Direct frame presentation** presents each real render from its own Metal command buffer. Minecraft VSync selects FIFO or immediate presentation. **Late input sampling** uses recent GPU and CPU times to schedule the next input poll. Both are enabled for path tracing. The title screen and unsupported worlds use the normal presentation policy. The direct presenter stays active behind in-world menus.

**Experimental MetalFX frame interpolation** can present one generated image between real game frames on compatible macOS 26+ devices. SDR and extended-linear Display P3 are supported. The renderer uses real frames through menus, camera cuts and world changes. The HUD counts physically displayed real and generated frames separately. In an earlier 112-emitter workshop run at 1920×1200, two samples and three bounces delivered 36.6 real FPS with interpolation off. Interpolation delivered 29.9 real plus 30.0 generated FPS. Median input-poll-to-real-display time rose from 36.1 to 65.2 ms. [SDR and HDR midpoint test](../../tools/shade/framegencheck/run.sh)

## Light transport

![A white receiver under an open or closed roof, with a hidden red or blue donor](../../media/ptgi/sunlit-floor.jpg)

Sunlight enters a small roof opening, hits an offscreen floor, and reflects onto the white wall. The lower row uses one fixed exposure for the raw HDR captures. With the sun held still, reopening the roof reproduced the red receiver within 0.23% across two repeats. Closing it removed the measured indirect light.

The path tracer samples the sun, directional sky, small point sources, finite emitting faces and diffuse surface reflections. Held and dropped lights use their live positions and colors. Minecraft block light, bright labPBR texels and exposed lava surfaces can act as sources. Rotated and flipped emissive masks keep their texture coordinates. Diffuse, source-launched and framed-window samples share their probability densities so enabling another sampler preserves the expected energy.

With several placed lights, a primary diffuse receiver evaluates two stratified source candidates. Surface-oriented sampling can also give a nearby point its own proposal when it accounts for at least 40% of the local power estimate. One candidate then evaluates the point directly. The other draws from the original distribution and contributes zero when it chooses the same point. A solid wall that separates the entire two-block receiver cell from the emitter restores ordinary two-candidate sampling. A gap, partial block or transparent material leaves visibility to the hardware ray. The renderer selects one candidate by luminance and reweights its RGB contribution before tracing that ray through cutouts, glass and liquids. The six-facing lookup shares the eight MiB selection budget and falls back to ordinary stratified sampling when that budget or its source-count limit is exceeded. Material-only edits can share the immutable sampling tables when source data and voxel occupancy still agree.

A filled rectangle of equal-power point emitters, such as the nine blocks of a Nether portal, can supply a second source distribution at receivers without a single dominant point. The tracer samples one real member and one ordinary scene light. Each point in the rectangle uses the sum of its two selection probabilities. Finite emitting faces keep their usual probability. A luminance-weighted choice gives the two estimates one actual shadow ray, so a shutter can hide just part of the rectangle. The CPU prepares at most 64 groups of 2×2 through 4×4 blocks, using 40 bytes per group within the existing lookup budget.

A framed skylight or window guides paths from a dim interior toward the opening. The tracer can also launch sunlight through the opening and connect the illuminated patch to a receiver, including when the receiver cannot see the opening. Static deep-bounce reuse stores continuation samples by remaining path depth, signed block face and surface location. Direct shadows and moving lights remain live. Edits, lighting-setting changes and world changes discard incompatible cached light. The spatial cache can overestimate or underestimate individual regions. Posed entity casters, moving plant geometry and distant-terrain tracing use the ordinary integrator.

In the same library at a fixed 1920×1200 world resolution, the deep-bounce mode rendered 73.4 real FPS with grouped reuse, compared with 67.3 for independent cache refreshes and 40.2 for two samples and eight uncached bounces. At four samples and eight uncached bounces, the renderer delivered 23.9 FPS and the lowest image error. The grouped cache is most useful on stationary, diffusely lit block faces. A fixed room containing 165 ferns also verified textured continuation rays through both sides of static plant sheets.

Glass and stained panes filter diffuse and shadow rays by distance traveled in the medium. Water uses biome color and the water-clarity setting. Waterlogged partial blocks preserve their solid geometry and attenuate the light in the surrounding water. The Overworld samples the active sky and clouds by direction. Each texel of the 32 × 32 diffuse sky map integrates nine solid-angle-weighted samples from the current cloud dome to reduce flicker as bright cloud edges move. In the Nether and End, paths use the dimension’s lighting and atmosphere. The End tracks the vertical extent of loaded terrain so rays may reach the void above and below exposed islands.

**Polished metal reflections** traces offscreen terrain, posed entities and emission from sufficiently smooth labPBR metals. Secondary surfaces use the material’s smoothness, metallic coverage and Fresnel color with GGX sampling. Ideal mirrors use a reflected ray. A flat cardinal mirror can project sunlight onto a diffuse surface. **Mirror-reflected point lights** adds torch and moving-light connections through qualifying mirrors. Each segment tests geometry and tinted transmission. A ray leaving the scene uses the existing environment reflection.

![Entering a naturally generated amethyst geode and changing the held torch](../../media/ptgi/torchlit-geode.jpg)

In the geode, the same 6,143 surface samples averaged 0.00676 linear red with an empty hand, 0.00672 with ordinary hand lighting and 0.02348 with the carried torch included in the path tracer. Removing the torch returned the mean to 0.00666. The route used the naturally generated chamber in seed 20261006.

## World geometry and reconstruction

The native worker publishes immutable section acceleration structures, materials, source distributions and world origin together. An initial 32-block scene can expand as more sections arrive. Full blocks, leaves, exposed lava and supported partial blocks provide geometry. Slabs, stairs, fences, gates, walls, doors, trapdoors, iron bars, carpets, snow, pressure plates, buttons and ladders use their baked rectangular surfaces, per-face UVs and sprite opacity where available. For slabs, stairs, walls, fences, gates, doors and trapdoors, an unsupported model can fall back to the block shape. Other unsupported partial surfaces can be absent from the ray scene. Flowing lava has one representative height per cell.

| Optional geometry | Coverage |
| --- | --- |
| **Distant terrain lighting** | Adds the top and exposed sides of loaded Overworld terrain within about 192 blocks. Distant paths can return to the exact near scene. Overhangs, interiors and water beyond the near cube use ordinary world lighting. |
| **Trace entity models** | Captures nearby supported posed opaque and cutout meshes with skin and tint. Mobs can receive and cast indirect light, appear in a mirror and cast shadows from offscreen. |
| **Trace grass and flowers** | Captures supported local rooted plants with seeded placement, texture alpha, biome tint, wind and entity push. Each camera-visible plant receiver is checked against the posed ray geometry. |

The grass path accepts vertical 45° cards with one tint index, up to 16 quads per model and 2,048 plant quads per traced section. Nearby acceleration structures are refitted before tracing. In a fixed field of 1,382 grass blocks at 1920×1200, wind-on gameplay delivered 96.8 FPS with grass tracing off and 76.8 FPS with it on. All 4,167 measured display intervals across eight phases stayed under 16.67 ms. The nine refitted sections used 15.2 MiB across three in-flight pose slots. Planar grass cards with matching front and reverse geometry can share their hardware intersections. The original reverse material and triangle normal select the correct texel on the back. A separate matched run measured 74.5 to 78.4 real FPS in still grass and 73.6 to 74.7 in wind. Deformation that separates opposite triangulation diagonals retains the original triangles.

The Metal compute denoiser accumulates up to 80 samples on a stationary receiver and up to 32 during camera motion. It removes raster jitter when measuring receiver motion. A stationary texel accumulates the subpixel samples inside its own footprint, preserving sharp incident-light boundaries. The filter blends back into ordinary reprojection as motion increases from 0.025 to 0.25 GI texels per frame. During the first eight samples it seeds irradiance and its second moment from neighboring rays on the same surface. A receiver near a fading dynamic light can shorten its own history immediately. Stable moving sources retain the usual motion response. The spatial passes compare irradiance luminance and color to preserve boundaries between differently colored lights. They reuse the plane coordinate of each axis-aligned block face. Entities and plants use their original geometric normals.

Each newly published scene edit invalidates affected history. Up to three preceding edits retain independent, expiring regions for nearby lighting changes. A later edit on the far side of the scene can therefore leave the lighting history of a settled local receiver intact.

The optional **Shaders → Shadows → Precise cloud shadows** setting refreshes the volumetric sunlight map every frame and takes four times as many samples through the cloud layer. It addresses brightness changes where cloud shadows reach the world. It can be switched during play and defaults to off.

Both denoisers receive linear HDR radiance, material and surface guides, depth, backward motion and local history rejection. The compute filter separates irradiance from albedo, tracks its second moment and exchanges light between compatible surfaces in three spatial passes. Composition precedes transparent rendering when its targets are available. Changes to placed emitters use their old and new powers to reject history at distant receivers where the estimated change is visible. Primary shadow rays also reject old light if their segment crosses recently edited geometry, including a distant opaque shutter or stained glass. The renderer preserves primary texture details and direct sunlight, and fades near the boundary of the local scene.

## Verifying a change

**Traced lighting view** can show indirect radiance, unfiltered paths or coverage. Green coverage marks pixels receiving traced light. The HUD identifies the active scene dimensions and reconstruction method.

For a repeatable in-game check, build a sealed room with a white receiving wall and sea lanterns on the opposite wall. Stand between them facing the white wall. With fixed exposure, place an opaque divider behind the camera and compare indirect radiance before and after. Red and blue stained glass in the same position test transmission.

The native fixture checks real GPU intersections, transport against independent area integrals, motion, edits, disocclusion and SDR/HDR reconstruction. The code builds against the macOS 15.2 SDK and later. MetalFX denoising tests require a compatible macOS 26+ SDK, runtime and device. When comparing gameplay performance, record physical presentation timestamps, world and trace resolution, ray settings and receiver coverage. [Native GPU tests](../../tools/shade/gipixelcheck/README.md)
