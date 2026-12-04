# Path-traced diffuse lighting checks

Run the native fixture on an Apple M3 or newer with a macOS 15 or newer SDK and runtime. It uses real Metal acceleration structures, the production compute and composition shaders, and the available temporal denoising backend.

```sh
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 tools/shade/gipixelcheck/run.sh
```

The standard functional run uses a 320-pixel-wide output. Image-error thresholds compare that fixed workload against its numerical references. Other sizes can be profiled using the timing command below.

The white-wall fixture supplies a fixed camera, exposure, and raster guides. A red floor outside the guides lights the wall through an open doorway. Closing it tests both visibility and the time taken to reject old lighting. A 64-sample reference checks the one-sample reconstruction. Other cases exercise foreground depth rejection, camera motion vectors, scene edits, foliage alpha, and dynamic resolution. The exterior-skylight fixture changes only the Minecraft skylight at the edge of the traced volume.

The posed entity fixture traces the original indexed quad, skin UVs and vertex tint. It checks an opaque texel, a transparent texel, a gap inside the mesh bounds, light-source self-occlusion, camera motion and pose changes. It releases the CPU draw records and linked ray pipeline before submitting the frame. A final pose beyond the local scene must miss.

The geometry fixture casts rays at individual cube faces and half-height slabs on section boundaries. It checks geometric normals, textured foliage opacity, tint, and immutable material snapshots. All transport bytes are compared for both a fully dense, high-entropy scene and a scene containing a mix of dense sections and palette-compressed sections. The 96-block fixture builds all 216 sections and hits a material 41 blocks from the receiver. Ray-segment transmission is checked in both 32- and 96-block scenes, including colored glass, all sixteen stained pane connections, waterlogged panes, shallow flowing water and full homogeneous bricks. The refraction fixture checks the transported component of the finished HDR receiver in the water pass’s packed RGB format.

For emitter sampling, 128 lights behind the wall compete with one visible source. The fixture compares global and spatial sampling of the same point or area source against its inverse-square solution or a numerical integral over the emitting faces.

A dark-room fixture frames a 2×2 roof opening and two 3×2 side windows, including stained glass on a negative-facing wall. It compares raw and denoised diffuse lighting against an independent area integral through the full thickness of the opening. A closed shutter and an outdoor receiver exercise ordinary cosine sampling. A separate run places an area source behind the opening to check both sampling densities together. A directional sunlight fixture projects a small skylight onto a red surface and integrates the resulting footprint on that donor. Its white receiver cannot see the skylight. A tinted pane, a roof shutter and a second shutter between donor and receiver check each segment.

A black shelf then blocks the receiver’s direct view of the sky. The only light comes from an offscreen red wall, whose reflected contribution is integrated over both the donor and the roof opening.

For isolated GPU timings, turn off validation and choose output size and tracing divisor. The fixture warms up 32 frames, then prints 48 command-buffer durations in milliseconds.

```sh
GI_TIMING_ONLY=1 GI_WIDTH=1920 GI_HEIGHT=1200 GI_DIVISOR=2 tools/shade/gipixelcheck/run.sh
```

The fixture accepts trace divisors 1, 2, 2.5, 3 and 4. Set `GI_DIVISOR=2.5` for the 40% tier. The startup line reports the actual trace grid. Those timings cover tracing, guide generation, denoising, and composition in the synthetic room. Use matched in-game runs to measure gameplay frame times. Set `GI_IMAGE_PREFIX=/path/to/prefix` in a correctness run to save raw, denoised, and reference views.

`GI_STAGE_TIMES=1` on the compiled `check` binary exercises the in-game timing readout (`mcgitiming.h`). It resolves 48 frames untimed, then the same frames timed, and requires identical images. Each timed frame's stamped GI total must fit inside the command buffer's own GPU time. `STAGES` lines print individual frames and `STAGE_MEANS` the mean per stage (trace, distant, denoise, compose, refit) beside the command buffer time. The full run does this for the compute filter and MetalFX. `GI_SPP` and `GI_BOUNCES` set the path budget of this mode, to compare the quality presets' costs.

The conductor fixtures compare the GPU's visible-normal GGX sampler with independent hemisphere quadrature at four roughnesses and three viewing angles. A black room routes daylight or a directional sun via an offscreen colored metal plate. The checks include Fresnel tint, two finite roughnesses, an opaque shutter and a two-mirror reflection of an area source.

Use `GI_FILTER=compute` to exercise the temporal Metal compute backend. `GI_FILTER_ONLY=1` checks exact material colors across motion, changes in depth, local edits and disappearing receivers. The fixture also measures stationary shadow-edge contrast through 96 alternating projection phases, separates raster jitter from actual motion, and confirms that a nearby drop in light output shortens only the affected history. For the full moving-source and fallback guide check, use `GI_MOVING_ONLY=1 GI_TIMING_ONLY=1 GI_WIDTH=192 GI_FILTER=compute tools/shade/gipixelcheck/run.sh`. The shipped mod selects MetalFX when available. To compare the compute backend on the same Mac, set `mcopt.shade.ptgi.denoiser=compute`.

The reconstruction fixture places traced and raster-only terrain side by side within one ray footprint. It checks that an unsupported receiver keeps its original lighting when the neighboring ray is valid. The uniform-light reflectance check publishes the full test plane and measures dark and zero-channel textures across the frame. To check output-pixel coverage at an opaque terrain crease, run `tools/shade/taatest/run.sh crease` on a Metal device. The suite includes authored foreground rectangles, occlusion and an HDR texture whose red channel changes by one FP16 step. Run `tools/shade/taatest/run.sh moments` to isolate that texture case.

The actor coverage check places a thin foreground model over an opaque surface at all five ray resolutions. It checks which surface receives the ray and whether the result reaches the final color. At half resolution it exercises jittered actor history, rotation without translation, changes in material and depth, actor removal and return, root translation and camera motion. Set `GI_ACTOR_COVERAGE_ONLY=1` on the compiled fixture to run this case in isolation.

The standard validation also traces moving, differently lit rails at all five resolution tiers. It checks the selected raster coordinates, rejects disconnected coplanar faces, exercises the full range of baked face IDs and follows connected beams across block seams. The `GI_ALTERNATE_MODEL_ONLY=1` fixture alternates two separated, differently lit faces in one ray texel for 600 frames. It measures color, history length and immediate invalidation on source edits, motion, camera cuts, missed frames and scene publication. Run `GI_RAILS_ONLY=1` on the compiled fixture to isolate those checks. `GI_TEXTURE_ONLY=1` checks incident light at neighboring black or single-channel texture texels.

`GI_FRAME_EDGE_ONLY=1` alternates projection jitter on both near and distant terrain at the viewport boundary, then checks immediate rejection on a real cut. `GI_STEADY_LIGHT_ONLY=1` holds an opaque receiver until its 320-frame history settles, then ramps the skylight, rotates the sun and removes the light. The measured history and radiance must follow each change.

A perfectly smooth finite mirror fixture compares torch and held-light irradiance against their unfolded point-source positions. Cases include a shutter, a tinted pane crossed twice, and more candidate planes than the fixed sampling budget. To measure full-resolution trace and composition with the mirror sampler toggled on the same scene, run:

```sh
GI_MIRROR_POINT_COST=1 GI_TIMING_ONLY=1 GI_WIDTH=1920 GI_HEIGHT=1200 GI_FILTER=raw tools/shade/gipixelcheck/run.sh
```

The emitter-path fixtures integrate a finite source, a point source, a mixture, a glass partition and two rotated or mirrored sparse emission masks. A neutral source and colored donor isolate the bounced component of the visible wall. Closing a black shutter must reduce it to zero. Set `GI_AREA_VERTICES_ONLY=1` or `GI_POINT_VERTICES_ONLY=1` when invoking the compiled `check` binary to run each case independently.

Set `GI_DEEP_LIGHT_ONLY=1` to test the optional secondary emitter connection. A torch illuminates a colored donor on the same plane as the receiver. Light from the donor must bounce off a second, neutral wall to reach it. Independent quadrature over both walls checks the transport and its path-depth limit.

Use `GI_DEEP_SOLAR_ONLY=1` to check a sunlit donor on the same plane as the receiver. The reference integrates the projected strip of sunlight and both wall-to-wall reflections. Closing the roof, darkening the second wall, or limiting the path to one bounce must remove the signal.

Set `GI_REMOTE_LIGHT_EDIT=1` when running the compiled `check` binary to exercise a placed light 20.5 blocks from a receiver. The fixture compares its steady irradiance with the inverse-square solution, removes and restores the lamp, changes its color at constant power, and checks history on a weak light change and an unrelated block edit. Run once per denoiser.

Use `GI_REMOTE_SHADOW_EDIT=1` to move an opaque or stained shutter across the path from a fixed lamp. The same edit outside the visibility segment must preserve the receiver’s history.

Use `GI_PLACED_COLORS_ONLY=1` with the compiled `check` binary to compare twelve colored point lights against analytic RGB irradiance with and without an opaque partition. The same check places a red light beside a wall, adds a distant blue source and checks both the adjacent face and the voxel above it at one sample per pixel. It exercises both scene distributions, closes a shutter on the blue source and removes the red source. Two overlapping lights of different colors also check incoming energy against an independent visibility integral and track four-frame estimates as the receiver crosses a voxel boundary. `GI_ORIENTED_ONLY=1` also exercises light-table reuse on a color edit, followed by invalidation on geometry and source-power edits. The finite-emitter case compares RGB irradiance with numerical integration across a cube’s visible faces, including tinted and opaque shutters, a moved lamp and a removed lamp.

Set `GI_SEPARATED_EDITS=1` on the `check` executable to publish opposite-side edits on consecutive frames. The fixture reads back motion and reactivity for a stationary point-lit receiver, exercises a real blocking shutter and a removed lamp, then checks that the previous surface’s soft response expires.

Set `GI_SPECKS=1` (compute filter, `check <shaders> 960 compute 2` with `GI_HEIGHT=600` for the game's 480x300 trace grid) to count the flicker a player notices: rare texels of the filtered image that brighten for a few frames. The camera is held under the game's projection jitter, a texel counts while it is 25%, 50% or 100% above its own settled level, and touching texels form one speck. Each scene reports specks on screen and speck starts per second at 480x300 and 60 frames a second, for every `GI_TRY` mask in `GI_SPECK_TRY` (default `"1 2"`) against all switches clear over the same seeds. A switch fails when it adds more than a quarter of the baseline plus a small allowance (at 50%, one start every four seconds or an eighth of a speck on screen; four times that at 25%), beyond three standard errors of the paired difference. Scenes are the night porch with and without its railing, the flash scenes, and `GI_SPECK_FUZZ` seeded random scenes (lamps in and out of view, posts, slabs, glowing blocks, stained glass, water; night, dusk and day) starting at `GI_SPECK_FUZZ_FIRST`. `GI_SPECK_SEEDS`, `GI_SPECK_FRAMES` and `GI_SPECK_SCENE=<part of a name>` size and narrow a run; the first line prints how many seconds of play each comparison watches.
