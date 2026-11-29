# Native path-traced global illumination

Open **Shaders → Lighting → Global illumination** and switch on **Path-traced lighting**. The HDR shader pipeline and **Improved lighting** must be active. The GPU must support hardware ray tracing in the Apple9 family or later, which includes M3 and M4 Macs. MetalFX denoising uses the macOS 26 temporal denoised scaler when the operating system and device expose it. Earlier systems can trace raw samples.

The default captures a 64-block cube around the camera. At 50% tracing resolution, one ray is generated for each four pixels of the internal 3D render, with up to two diffuse bounces. The world and UI retain their configured resolutions. Wider scenes include more offscreen emitters and occluders. Additional samples reduce noise in difficult rooms and cost the most when nearby terrain fills the screen.

## Rendering

* The renderer builds Metal acceleration structures from loaded Minecraft sections. Full blocks, supported partial-block shapes, alpha-tested leaves and exposed lava surfaces have world-space geometry. Secondary terrain hits read per-face texture coordinates, linear albedo and biome tint.
* Visible opaque terrain and supported opaque entity models supply receiver depth, normal and material guides. The renderer replaces the corresponding baked lighting with the traced contribution and preserves direct sunlight, atmospheric effects and transparent overlays. Dynamic entities can receive indirect light. Their rasterized models do not enter the terrain acceleration structure.
* Paths sample the sun, visible sky, block-sized area emitters, small point emitters and diffuse surface reflections. Held and dropped lights use their live positions and colors for hardware-tested shadows and diffuse bounces. The **Traced moving lights** switch restores the renderer’s usual dynamic-light treatment when switched off. A nearby-area proposal and cosine-direction sampling share consistent probabilities. Lighting through full tinted and stained glass depends on the distance traveled inside the block. A resource pack can paint emissive texels on a supported full-block face using its labPBR specular alpha channel.
* Lighting fades out near the boundary of the traced scene. The Overworld supports cameras in air or water. The Nether supports cameras in air. The Nether traces local sources with its biome atmosphere and fog. Whole-height and flowing lava use only exposed faces. A flowing surface has one representative height per cell. Water attenuates diffuse and shadow rays by their distance below the fluid surface using the biome color and the water clarity setting. Refraction applies the remaining camera-to-surface attenuation to the reconstructed bed lighting.
* The native worker publishes geometry, light distributions, material palettes and world origin together. A new scene can expand from its central 32-block region as additional sections arrive. Loaded terrain outside the local scene uses the renderer's usual lighting.
* MetalFX consumes linear HDR radiance with surface, depth, backward-motion and reactivity guides. Nearby block edits, disocclusions, camera cuts, resolution changes and level changes invalidate the appropriate history. Composition runs before the transparent world pass when its render targets can be identified.

## Verification

The **Traced lighting view** control can isolate indirect radiance, raw paths or scene coverage. Green coverage identifies pixels that received traced lighting in that frame. The debug HUD reports the active scene size and reconstruction status.

For a manual offscreen-light check, build a sealed room with a white wall and a second wall of sea lanterns. Stand between them facing the white wall and use fixed exposure. Insert an opaque floor-to-ceiling divider **behind** the camera. In the indirect view, the receiver should darken and brighten again when the divider is removed. Replace the divider with full red and blue stained glass to compare transmitted light. The source and divider should stay outside the camera view.

The standalone Metal fixture checks the estimator against numerical references, exercises actual GPU intersections and verifies temporal behavior. Run it on a supported Mac with the macOS 26 or newer SDK. [Native GPU test instructions](../../tools/shade/gipixelcheck/README.md)

For gameplay performance, measure rendered frame intervals with a warmed world and fixed output size, world scale, preset and ray settings. Record the amount of the image covered by GI. A camera looking toward distant hills can have far fewer active receiver pixels than a camera in an enclosed workshop even when both frames report an active scene.
