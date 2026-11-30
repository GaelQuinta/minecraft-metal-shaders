# Path-traced global illumination

The native Metal renderer rasterizes the visible world. With GI enabled, hardware rays trace light through loaded terrain and replace the corresponding portion of the rasterized lighting on supported surfaces. A portal can cast violet light on a stone overhang, and a patch of sunlit sandstone can brighten a shaded interior even when the source is outside the camera view.

## Trying it

In a world, press K or open Shaders → Lighting → Global illumination. The key is rebindable under Options → Controls → Key Binds → Gameplay → Toggle path-traced lighting. Stand in one spot, toggle, and give the scene and lighting history time to settle. The HUD action bar reports the setting.

GI defaults to off and requires the HDR pipeline, Improved lighting, and a Metal device that supports both ray tracing and Apple GPU family 9 (M3 or later on Mac). Automatic denoising uses the MetalFX temporal denoised scaler on supported macOS 26+ systems. Metal compute provides an alternative on hardware that supports GI. Selecting Metal compute in the menu lets players compare the two filters on the same scene.

| Control | Default | Effect |
| --- | --- | --- |
| Traced scene width | 64 blocks | Size of the near-world cube used for intersections. |
| Ray-tracing resolution | Auto | Selects a fraction of the world raster per axis. Manual tiers are 25%, 33%, 40%, 50%, and 100%. A setting of 50% traces about one quarter as many locations as the full world raster. |
| Rays per pixel | 1 | Paths launched at each traced location. More samples cost GPU time. |
| Diffuse bounces | 2 | Maximum surface bounces along each path. |
| Denoising method | Automatic | Selects MetalFX when supported, with Metal compute as the fallback. |

Start at 33% for fullscreen play on a 20-GPU-core M4 Pro. At a fixed world resolution, 50% gives thin geometry more samples and costs more GPU time. At 100% an earlier preview showed markedly worse low-light instability after a live switch from 50%. Its behavior on a cold start remains unverified.

## Rendering and integration

1. The render thread takes snapshots of loaded sections. A worker builds acceleration structures and publishes matching geometry, materials, emitters and scene origin together. Supported partial blocks use baked surface rectangles and sprite UVs. Optional modes include local held or dropped lights, posed entity geometry, wind-deformed plants, and smooth labPBR metal reflections.
2. The opaque HDR pass records the visible receiver's material, depth and lighting to replace. The path tracer samples directional sky, sun, local emitters and diffuse reflections in world space. Colored glass and water attenuate transmitted light. Surfaces outside supported coverage retain their existing lighting.
3. Metal compute or the MetalFX temporal denoised scaler reconstructs the lighting. The composition pass keeps the rasterized surface texture and applies the reconstructed irradiance before translucent geometry. The compute filter uses geometry, material identity, depth and reprojection to reject history when a surface or its lighting changes.
4. When traced guides are available, a specialized temporal upscale pass can reconstruct the coverage of thin, stationary edges. The world resolution controller still determines the raster size. The GI pass can resize its own ray grid to follow it.

The opt-in entry point is ShadePathGi. The near scene is in ShadeChunkGi and mcgi.m. Per-pixel guides, tracing, reconstruction and denoising are in ShadePixelGi, mcgipixel.m and the Metal modules listed in ptgi_pipeline.txt. The GI setting does not select a presentation path. Frame submission, VSync, ProMotion pacing and world dynamic resolution use the upstream implementation.

## Visual reference

These comparisons were captured with earlier builds of the same lighting implementation. They document the visual effect. Use the K toggle for comparisons on the standalone branch.

![Portal cave, with GI off on the left and on on the right. Violet light reaches the stone under the overhang.](../../media/ptgi/portal-cave-gi.jpg)

![Sandstone arcade, with upstream lighting on the left and GI on the right. Sunlight bounces onto the wall behind the bookcase.](../../media/ptgi/sandstone-arcade-gi.jpg)

## Validation and remaining work

Build with JDK 25 and `./gradlew :metal:build`. On a Mac with hardware ray tracing, run `tools/shade/gipixelcheck/run.sh` to exercise light transport, model coverage, moving receivers, denoising and scene edits. Set `GI_FILTER=compute` to exercise the compute denoiser explicitly. The temporal upscaler has separate `compile`, `crease` and `moments` checks under `tools/shade/taatest/run.sh`.

Low-light areas and small moving details can still show noise. Unsupported custom models, some translucent surfaces, and geometry outside the finite ray scene can lack a traced contribution. A change of world, camera cut or ray-grid resize can discard history and temporarily reveal noise. Physical base-M4 testing, M1/M2 fallback, Distant Horizons compatibility and broader VSync/DRS coverage are still needed before release.
