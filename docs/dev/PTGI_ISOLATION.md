# How path-traced GI is kept apart from the renderer

Path-traced global illumination ([PTGI.md](PTGI.md)) is an experimental feature. This page describes how it is separated from the rest of Metal Shaders, what a player or maintainer who never turns it on is exposed to, and how to check that.

## The three states

| State | How you get there | What exists |
| --- | --- | --- |
| Experimental off | The default | No GI mixin is applied, no key binding is registered, no GI option is shown, no GI class is loaded by the renderer's hooks, and every shared shader is compiled from the same text as before the feature existed |
| Experimental on, path tracing off | Shader settings → Experimental → Experimental features: On, then restart | The GI mixins and the K binding exist and the Path-traced lighting page is reachable. The renderer still draws with the ordinary shader variants |
| Path tracing on | The toggle on that page, or K in a world | GI variants of the terrain, entity and TAA shaders are built in the background and used while a traced scene runs |

The developer aids (the "(test)" key bindings, the GI scene capture and the unattended screenshot, all under "Test switches" below) need one more switch on top of these: the JVM property `-Dmcopt.shade.ptgi.dev=true`, read once at startup into `ShadeExperimental.PTGI_DEV` (like every `mcopt.` flag, the same line in `config/mcopt.properties` also sets it). It is off by default, and nothing in the game writes it. Without it, with path tracing on or off, none of the aids is registered, applied or reachable.

The switch is `mcopt.shade.experimental` in `config/mcopt.properties`. It is read once at startup into `ShadeExperimental.PTGI`, a `static final boolean`, the same pattern as `Shade.ENABLED`. Changing it needs a restart, like the main Shaders switch. Once it is on, path tracing itself toggles live.

## What the feature does not touch

These files are byte-identical to the base commit:

- `mcmetal.m`, `mcxdr.m`, `MetalSurface.java`, `MetalEncoder.java`, `Native.java`, `Latency.java`: presentation, frame submission and pacing.
- `DynamicResolution.java`: dynamic resolution.
- `own/terrain.metal` and `OwnTerrain.java`: the base terrain shader, which also runs with `mcopt.shade=false`.
- `ShadeOptions.java`, every existing mixin and every existing mixin config. GI's mixins are new files in their own package and config (below).

GI reads the dynamic-resolution and TAA state. It does not write to either.

## Shared shaders

Ten shared shader files carry GI code: `taa.metal`, `terrain_own.metal`, `shade_entity.metal`, `shade_m2.metal`, `shade_dims.metal`, `shade_common.metal`, `shade_look.metal`, `dynlight.metal`, `water.metal` and `weather_surface.metal`.

Every GI line in them sits inside an `#ifdef MCOPT_GI` block (or a `SO_GI_RECEIVER` / `MCOPT_GI_ENTITY` block, both of which are only defined under `MCOPT_GI`). Where GI needed to change an existing line, such as a function signature that gains an optional output, the block has an `#else` holding the original line unchanged.

`MCOPT_GI` is never defined in a shader file. It is put in front of a source only when that source is being built for path tracing:

| Source | Without path tracing | For path tracing |
| --- | --- | --- |
| Terrain fragment stage (`ShadeMsl.ownFragmentSource`) | As before | A separate library per variant, selected by the `ShadeMsl.GI` bit, next to the existing lean and PBR bits. `ShadeTerrain` builds it in the background and switches to it only while a traced scene runs |
| Entity fragment stage (`ShadeEntity`) | As before | The capture variant, which already existed as its own source |
| `taa.metal` | The library `mc_taa_new` has always built | A second library, built on the first eligible GI frame, with `ptgi_taa.metal` placed where `taa.metal` includes it |
| The GI passes (`ptgi_pipeline.txt`) | Not built | Built by the GI module only |

The result is a property that can be checked without running the game: remove the `MCOPT_GI` blocks from a shared shader and the text that remains is the base commit's file, byte for byte.

Inside the GI variants, Metal function constants (42 and 43 in `terrain_own.metal`, 2 in `taa.metal`) still select the capture attachments and the crease resolve per pipeline. They only exist in the GI variants.

## Shared Java and native code

The remaining edits to existing files are additions. Each call from a shared file into the GI module starts with `ShadeExperimental.PTGI`, so with the switch off it is dead code.

| File | What was added | Runs when |
| --- | --- | --- |
| `MetalPipeline.java` | A world pipeline can describe three extra colour attachments (the receiver guides), with writes masked off unless its fragment stage writes them | A pass uses the four-target GI layout |
| `MetalRenderPass.java`, `MetalDrawTap.java` | A second draw tap that reports entity quads with their colour offset | The GI module registers a listener |
| `MetalDevice.java` | Releases the traced scene on close | Experimental on |
| `ShadeFrameUpdater.java`, `ShadePost.java` | The GI frame step; the capture targets on the world pass; the resolve before the hand and after the opaque world | Path tracing on |
| `ShadeMsl.java`, `ShadeEntity.java`, `ShadeTerrain.java` | The GI variant bit and sources described above | Path tracing on |
| `ShadeLook.java` | Two `float4` fields at the end of the struct (1168 → 1200 bytes) | Experimental on. Off, the struct and its size are the base's |
| `DynLights.java`, `dynlight.metal` | A per-light change value at the end of the buffer, and the light's reactivity in a spare component | Experimental on. Off, the buffer size is the base's |
| `ShadePbr.java` | A read-only accessor for the loaded pack's specular sprites | The GI module asks for them |
| `ShadeMotion.java`, `ShadeTaa.java` | A copy of the frame's entity motion for the GI denoiser | The GI denoiser asks for it |
| `ColorLights.java`, `EntityCasters.java`, `ShadeFoliage.java` | Small read-only accessors | The GI module calls them |
| `ShadeDiag.java` | The GI GPU times at the end of the once-a-minute diag line | Experimental on, while a scene is traced |
| `ShadeSettingsScreen.java` | The Experimental section on the main page; the quality preset row at the top of the GI page | Always. It is one row with the switch |
| `mcown.m` | Capture and water-light variants of the terrain pipelines, keyed separately | A pass uses the four-target GI layout |
| `mctaa.m` | The GI variant library and its two resolve pipelines | The first eligible GI frame |
| `mcshade.m`, `mcwater.m`, `mcdynlight.m` | Accessors for resources GI borrows, a per-frame guide reset, and the water-bed light binding | Every frame, as a null check, when no guides exist |

## Mixins and the key binding

The GI mixins are in their own package (`mcopt.metal.mixin.ptgi`) and their own config (`mcopt-metal-shade-ptgi.mixins.json`). `PtgiMixinPlugin` applies them only when `ShadeExperimental.PTGI` is true. This covers the K key binding, the block, section and sky-light change callbacks, the offscreen-entity redirect, the sprite pixel accessor, the F3 lines (status, stage times and the test switches that are on, as a group of their own below the shade priority line), the HUD line of "Show path-tracing timings", and the two hooks (leaving a world, the end of the opaque world) that previously sat in existing shade mixins.

Two things in that package also need `ShadeExperimental.PTGI_DEV`: `PtgiMixinPlugin` applies `PathGiScreenshotMixin` (the unattended test screenshot) only with it, and `PathGiKeyOptionsMixin` registers the four "(test)" key bindings described below (three from `GiTestKey`, one from `GiCapture`, all unbound until assigned) only with it. K is registered either way.

## Test switches

Every test switch and test aid on this page is off by default, exists only with the experimental switch on, and is written to `config/mcopt.properties` only when a developer changes it (by a test binding or by editing the file). None of the trial switches changes the expected image.

The key bindings, the GI scene capture and the unattended screenshot below exist only with `-Dmcopt.shade.ptgi.dev=true` as well. The switches themselves are properties and stay readable without it: `mcopt.shade.ptgi.try.*`, `.try.alternate`, `.flickerMeter`, `.perTexelSteadyLimit` and `.averagedSteadyLimit` (with their `.alternate`). They have no binding, option or page of their own without the developer switch, are off unless a line is added to the config file by hand, and keep the in-game comparisons and replayed captures matching the fixtures, which take the same bits from `GI_TRY`, `GI_STEADY` and `GI_STEADY_RATE`. While one is on, F3 and the timings line name it, so a changed image is never unexplained.

Estimators still being compared sit behind bits of the GI control word (`GI_TRY_*` in `mcgi.h`). The first is the light memory (bit 24, `GI_TRY_LIGHT_MEMORY`, shown as "Visible lights"). With the developer switch, `GiTestKey` adds a binding for it, "Toggle visibility-aware lights (test)", unbound until assigned under Options → Controls → Key Binds → Gameplay. A binding shows the new state above the hotbar and keeps it in `config/mcopt.properties` (`mcopt.shade.ptgi.try.lightMemory`); without one, set the property directly. The fixtures take the same bits from `GI_TRY=<mask>`. When a comparison is settled, the winning path loses its switch and its bindings go.

The per-texel state of the light memory and of remembered bounces (bit 27, below) is compiled only into the ray pipelines of frames that have the switch on (function constants 2 and 3, `GI_RAY_LIGHT_MEMORY` and `GI_RAY_BOUNCE_REUSE` in `mcgipixel.m`). Left in while the switches were off, it kept registers live through every path and cost about a quarter of the trace (3.6 ms of 12.7 in a lantern room at 864x542). The first frame with either switch on compiles its pipeline on the render thread, a one-off pause.

Short rays (bit 25) were dropped: deciding a last segment with an any-hit sky query instead of a closest hit saved nothing measurable in scenes with surface emitters, and cost 2-5% of trace time in real lit captures. The one part that paid, skipping the terminal sky query where the boundary skylight is zero (closed caves, about 3-5% of trace time in torch-lit caves), is now always on: it returns exactly the light the query would. Bit 25 is unused; a fixture mask that still sets it (such as `GI_TRY=107`) changes nothing.

Bit 30 was the fast trace (`GI_TRY_FAST_TRACE`), a cheaper trace that shares one out-of-line copy of the glass and water absorption march. It returns identical frames and was never slower beyond noise, so it became the only trace and its switch went. A saved `mcopt.shade.ptgi.try.fastTrace` line is now ignored, and a fixture mask with bit 64 (such as `GI_TRY=105`) runs the same as without it.

For an unattended comparison, `mcopt.shade.ptgi.try.alternate=<seconds>` flips the light memory at that interval without saving it, so one held view under `mcopt.shade.ptgi.flickerMeter` logs both states. `mcopt.shade.ptgi.flickerMeter=true` measures the frame-to-frame instability of the filtered GI image and of the raw traced radiance on the GPU (`mcgiflicker.h`, `ptgi_flicker.metal`) and logs one line a second; the image is unchanged. While any trial switch is on, F3's GI lines and the `showTimings` HUD line gain a short line naming them, such as `GI try lights filter` (`bounces` for the other).

Bit 22 of the same word (`GI_STEADY_GLOBAL`, below the `GI_TRY_*` byte beside the path-configuration bits) is not a trial but a comparison switch for a default: the compute filter divides a still texel's steady history limit by the share of its light that comes from the sky and sun, and `mcopt.shade.ptgi.perTexelSteadyLimit=false` sets the bit to keep the one global limit. `mcopt.shade.ptgi.perTexelSteadyLimit.alternate=<seconds>` flips it as `try.alternate` does; flicker meter lines carry `steady=texel` or `steady=global`. The fixtures take it from `GI_STEADY=global`.

Bit 23 (`GI_STEADY_PER_FRAME`) is a second comparison switch for the same limit, read only by the native code; no shader looks at it. The global limit follows the lag a history would have behind the sky, sun and light direction over many frames, so the game's stepped inputs (the sky recomputed every two or three frames, the shadow maps' light direction moving in 0.1 degree steps) get the limit of their average rate instead of 8 on every step frame. `mcopt.shade.ptgi.averagedSteadyLimit=false` sets the bit to take the limit from each frame's change alone, the earlier rule; `.alternate=<seconds>` flips it, and flicker meter lines then read `steady=texel,frame` while the old rule is on. The replay takes it from `GI_STEADY_RATE=frame`.

Bit 29 (`GI_TRY_FILTER`) lets the temporal filter restart history that a moved or removed light has left stale; its binding, "Toggle faster light changes (test)", toggles it (`mcopt.shade.ptgi.try.filter`). A restart needs the texel's four-frame mean to part from its history and the fresh rays around it to agree, on two frames running. Requiring two frames keeps a single bright path from restarting a settled texel; it delays a real restart by one frame.

Bit 27 (`GI_TRY_BOUNCE_REUSE`) aims part of each first bounce at points that returned light before, with the path weighted by the exact density it was drawn from; its binding, "Toggle remembered bounces (test)", toggles it (`mcopt.shade.ptgi.try.bounceReuse`). It costs about a tenth to a quarter more trace time. A read-through for bias found the estimator exact in the default configuration, and the mean checks agree. With the deep-bounce cache on (`GI_HAS_REUSE`, "Deep bounces") the two do not: first hits gather near remembered points and the cache averages each patch under a different weighting, which brightened the bounce-lit ceiling of the flash fixture by 1.0-2.6% over four seeds (`GI_MEAN_REUSE=1`). So while the cache is on, native code (`mcgipixel.m`) leaves the switch off and allocates no memory for it, and the kernel drops the code from the cache's pipelines. Its eight-frame epochs follow the caller's frame number: a frame whose number does not advance past the last one traced with the memory (the same number again, or a step back) starts from an empty memory, so no frame samples from what its own paths learned (`GI_MEAN_EPOCH=1`).

`GiCapture` adds a fourth binding, "Capture GI scene (test)", unbound until assigned under Controls because a capture is several gigabytes, and the `mcopt.gi.capture.*` properties. It writes everything the native resolve consumes over a run of frames to a directory for offline replay (`tools/shade/gipixelcheck/README.md`). It lives in GI-only files (`GiCapture.java`, `mcgicapture.m`, `mcgicapture.h`, `mcgicaptureformat.h`, `mcgipixelcapture.h`) and is reached only from `ShadePathGi` and the GI key mixin, both behind `ShadeExperimental.PTGI_DEV`: without the developer switch neither the binding nor `mcopt.gi.capture.after` can start a capture, and no `mc_gicap_*` function is called. The resolve reads one flag, which only `mc_gicap_begin` sets.

`TestScreenshot` writes the finished frame (HUD included, as F2 would grab it) to PNG without anyone at the keyboard, for scripted test runs. `mcopt.test.screenshot.after=<seconds>` takes the first shot once a world has been loaded that long; `.every=<seconds>` (default 5) and `.count=<n>` (default 1) take more; `.dir=<path>` is the destination (default `screenshots` in the game directory). `.flip=<property>` flips a live boolean property in memory after every shot but the last, so `.flip=mcopt.shade.ptgi` with `.every=20` and `.count=3` gives on, off, on of one held view in a single run (the log line names the state of each shot). Each file is `mcopt-<time>-<n>.png` and the log says `[mcopt] test screenshot <n> written to <path>`. Set the properties in `config/mcopt.properties` or as JVM properties; nothing writes them back. It is off by default and is reached only from `PathGiScreenshotMixin` (GameRenderer.render, at its return), which is applied only with the experimental and developer switches, so it works with path tracing on or off, for A/B pairs such as `mcopt.shade.ptgi=false`. Applied and unset, it costs one property read a frame.

## Checking it

```sh
./gradlew :metal:build
tools/shade/gioffcheck/run.sh <base-commit>      # text only: no game, no GPU
tools/shade/own/check.sh                          # terrain pipelines, ordinary and GI variants
tools/shade/taatest/run.sh compile && tools/shade/taatest/run.sh
tools/shade/taatest/run.sh crease && tools/shade/taatest/run.sh moments
GI_FILTER=compute tools/shade/gipixelcheck/run.sh && tools/shade/gipixelcheck/run.sh
```

`gioffcheck` verifies four things: the files listed under "What the feature does not touch" are unmodified, including every mixin and mixin config that exists in the base commit; every shared shader with its `MCOPT_GI` blocks removed equals the base commit's file byte for byte; the plant-sway function GI uses is the base terrain shader's, statement for statement; and the developer aids are reached only through `ShadeExperimental.PTGI_DEV` (the screenshot mixin is gated in `PtgiMixinPlugin`, every call into `GiCapture`, `GiTestKey` and `TestScreenshot` tests it, and the "(test)" bindings and the capture's natives exist nowhere else). Given a second commit it also checks that the shared shaders with `MCOPT_GI` defined contain that commit's code.

## What stays coupled, and why

- **The lighting functions.** `shadeLit2`, `shadeLitDimsExtra`, `shadeFogAir2`, `shadeWetShade` and the water surface gain optional outputs in the GI variant. GI replaces the baked diffuse term with traced light, so it needs to know exactly what the raster shader added. Recomputing that in GI-only code would drift whenever the look changes.
- **The world pass.** The receiver guides are written as extra colour attachments of the existing world pass. A separate guide pass would rasterize the terrain twice.
- **Plant sway.** `ptgi_plant_sway.metal` is a copy of the rooted-plant sway in `own/terrain.metal`, used when "Trace grass and flowers" is on. The base shader was left alone rather than refactored to share it. `gioffcheck` fails if the two diverge.

## Costs of the separation

- Enabling experimental features needs one restart.
- The first time path tracing is turned on in a session, the GI terrain variants compile in the background before tracing starts. A lean variant met for the first time while tracing is compiled in the frame that needs it, as any lean variant is.
- `taa.metal` is compiled a second time for the GI variant on the first eligible GI frame.

## Removing the feature

Delete the `ptgi_*` shader files, the `mcgi*` and `mcfargi*` native files, the `Shade*Gi*`, `PathGiKey`, `GiTestKey`, `GiCapture`, `TestScreenshot` and `ShadeEntityGeometry`/`ShadeEndColumns` classes, the `mixin/ptgi` package and its config, then remove the `MCOPT_GI` blocks (`unifdef -UMCOPT_GI`) and the lines that mention `ShadeExperimental.PTGI`.

Without `-Dmcopt.shade.ptgi.dev=true` the aids below are already inert. To keep path tracing but ship without their code, delete `GiTestKey`; `GiCapture` with `mcgicapture.m`, `mcgicapture.h`, `mcgicaptureformat.h` and `mcgipixelcapture.h` (and `mcgicapture.m` and `-lcompression` in `metal/build.gradle`); `TestScreenshot` and `PathGiScreenshotMixin`; and the flicker meter (`mcgiflicker.h`, `ptgi_flicker.metal`, `FLICKER_KEY` in `ShadePixelGi`). Then remove the calls into them (`ShadePathGi`, `ShadePixelGi`, `mcgi.m`, `mcgipixel.m`, `mcgientities.h`), their lines in `ptgi_pipeline.txt`, and their registrations in `PathGiKeyOptionsMixin` and the GI mixin config. The trial switches themselves go one by one, as each comparison is settled.
