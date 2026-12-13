# Port to Minecraft 26.4

Branch `port/26.4` (from `main` 0e44a74, 2.0.2-alpha). What 26.4 changed under the mod, where each change landed, and what
is still to be checked in game. The numbers and pictures of in-game runs go in the section at the end.

## Build

- `minecraft_version=26.4`, Fabric Loader 0.20.1, Fabric API 0.169.2+26.4 (renderer API 18.0.1, api-base 2.1.2), Loom
  1.19-SNAPSHOT (1.17 fails on 26.4's version string: `NumberFormatException: "3-mojang"`), Gradle 9.8.2 (Loom 1.19 wants
  9.8+). Both `fabric.mod.json` depend on `~26.4` and loader `>=0.20.1`. bench/mcbench the same.

- **`metal/build.gradle`'s compile-only FRAPI** (`fabric-renderer-api-v1`, `fabric-api-base`) must follow Fabric API too:
  it stayed at 26.3's 17.0.15 at first, so `OwnFrapi` compiled against 26.3's `QuadView.buffer(int, VertexConsumer)` and
  crashed every 26.4 game with Fabric API installed (Indigo meshes through `OwnFrapi`) at the first glass pane:
  `NoSuchMethodError` (`dh264-metal`; Distant Horizons brings Fabric API inside its jar). 18.0.1's `buffer` takes a
  `PoseStack.Pose` (identity: our quads are already in place). The mixin check can't see this: FRAPI is no mixin target.

## How to find what broke (keep for the next version)

- Compile errors first (`-Xmaxerrs` high: javac stops at 100, and errors in imports hide later phases).
- **`tools/mixins/check.sh`** (new): every mixin against the game jar without launching it: targets, shadows, accessors,
  invokers, injector selectors, `@At` INVOKE/FIELD/NEW with ordinals, `@ModifyConstant` constants, handler signatures.
  `OLD=26.3 tools/mixins/check.sh` also lists each injector target whose bytecode changed: read those by hand. 26.4 had
  17 errors the compiler can't see (removed methods, changed handler signatures, a moved lambda) and 85 changed targets.
- Decompile both versions (Loom's `genSources` gives 26.4; Vineflower on the 26.3 merged jar) and diff the classes the mod
  restates or hooks.

## Rebased on upstream main (45e486a, 2026-12-09)

The port started from 0e44a74 (2.0.2-alpha); upstream had 55 commits more by then (path-traced GI, glowing ores, depth of
field, cave look, gem sparkles...: 26.3 code). Textual conflicts only in `MetalPipeline.describe` (GI's guide attachments
next to the subpass's depth format) and `fabric.mod.json`. What the new code needed for 26.4, found by the compiler and
`tools/mixins/check.sh` (138 mixins):

- `PathGiDebugMixin`: F3 groups are `DebugGroup` objects now (`DebugGroup.Builder.titleless()`), not identifiers.
- `ShadePlayerGeometry`: `RenderType.pipeline()` is gone (`GiRenderTypeAccess` reads `nonOitPipeline`, what the game
  draws with outside OIT, which the shaders keep off); `TextureHandle.getTextureView()` → `textureView()`.
- `PathGiHudMixin`: `Hud.extractRenderState` and `extractDemoOverlay` lost their `DeltaTracker`.
- Read by hand (`OLD=26.3` lists their targets as changed): `PathGiKeyOptionsMixin` (`Options.<init>`, before `load()`),
  `PathGiExplosionMixin` (`handleExplosion` TAIL, after the hand-over to the render thread), `PathGiScreenshotMixin`
  (`GameRenderer.render` RETURN), upstream's new `ShadePostMixin.afterHand` (after `render3dHud`): same shape in 26.4.
- `tools/shade/own/check.sh` prints 95 `FAIL pso ... shadeNrm,shadeColor,shadeRect` lines (and exits 0): the same 95 on
  upstream main under 26.3, so the check, not the port (it hasn't kept up with upstream's terrain stages).
- `tools/shade/gipixelcheck/run.sh` fails one case ("virtual point matches deterministic colored inverse-square path"),
  the same one on upstream main (M4 Pro). `gibudget` OK (487 checks). `gioffcheck` compares GI's isolation byte for byte
  with the commit before GI, so it can't pass on a port that changes those files for 26.4.
- In game (`rebase-a`, `rebase-b`, DEV-26.4, `-Dmcopt.shade.experimental=true`): standard shots, stress (reload, resize,
  nether) and perf without errors; in-run variants at the night torch field and the forest close-up: GI ran ("PTGI: 64
  blocks, 2 bounce(s), 1 spp at 40%, MetalFX denoised") and changed 19.6 % of the forest's pixels by more than 16 (2.5 %
  at night), depth of field 47.9 %; ore glow ran but no ore shows at those poses. Both runs went windowed (focus lost),
  so their timings are no measurement.

## The backend (renderpearl API)

| 26.4 | Metal backend |
|---|---|
| `RenderPassDescriptor` = a `RenderPassLayout` (attachment formats, subpasses with color / depth / input attachments) + one attachment per layout entry, each with load / store flags and a nullable clear | `PassAttachments` gives a subpass's color and depth attachments in 26.3's shape (clear only at the attachment's first use); `MetalEncoder.createRenderPass` opens subpass 0, `MetalRenderPass.nextSubpass` → `MetalEncoder.beginSubpass` opens the next one's attachments in a new render encoder. `load=false` → don't care; `store=false` is ignored (stored). |
| Input attachments (`UniformType.INPUT_ATTACHMENT`, only vanilla's OIT uses them) | bound as a texture at the uniform's slot; SPIRV-Cross reads a `subpassInput` at the fragment position. The writing subpass's encoder has ended and stored it. |
| Multi-subpass passes (vanilla's OIT: depth bounds, cull, transmittance, accumulate, composite) | plain path: no redirect, delegate or lazy clears. Native shading turns OIT off anyway (`ShadeOitMixin`). |
| `CompiledRenderPipeline.CreateInfo`: shaders are `SpvModule`s, uniforms have a binding (= their list index, also what the frontend binds by), color formats come from the subpass (not `ColorTargetState`) | `MetalPipeline.colorPixelFormat` / `depthFormat` |
| `RenderPass.setViewport` | `mc_r_viewport`; put back to full at the pass's end (a merged next pass would keep it) |
| `copyTextureToBuffer` without callback | callers use `RenderSystem.queueFencedTask` (as vanilla's screenshot) |
| `clearStencilTexture`, stencil test | unsupported (nothing in the game uses stencil) |
| `DeviceFeatures.dxgiSurface`, `DeviceLimits.maxTexelBufferElements` (2^28), `createDevice(name, version, debug)`, `createSurface(.., dxgi)`, `isDXGI` | trivial |

## The game

- **Terrain format.** Vanilla's sections are a per-face format now (`SectionBufferBuilder`: packed origin, one colour, a
  brightness and RG8 light per corner, a table of baked quads; the terrain shader pulls them from a texel buffer). Our
  terrain only reads what our mesher makes: `OwnTerrain.init` stays off without `OwnMesher.ON` (the indie profile has it),
  and `mcopt.own.mesh=verify` is off (it compared against vanilla's meshes as BLOCK vertices).
- **QuadInstance**: one colour (the tint) and a brightness per corner instead of four colours. `OwnBlockRenderer`
  restates 26.4's `BlockModelLighter` (setBrightness / scaleBrightness); `OwnQuads.vertexColor` makes 26.3's corner colour
  (`ARGB.scaleRGB(tint, brightness)`), or the AO split under native shading (tint, brightness in the alpha) — so
  `OwnIntAoMixin` is gone. `UVPair.pack` swapped u and v (u is the low half now): `OwnQuads.put` unpacks through `UVPair`.
- **FluidRenderer** hands over a `BakedQuad` per face (`Output.put`) instead of four vertices: `OwnQuads.FluidBuilders`
  turns it back into 26.3's vertices (`putFluidQuad`), so `OwnWaterMerge` and `ShadeFluidLight` keep working on vertices.
  `OwnWaterMerge`'s flat-face colour follows 26.4 (brightness rounded to 8 bits, then the tint).
- **Translucent layer.** When our terrain draws it: BLOCK vertices as before, sorted by `OwnMesher.sortTranslucent`
  (vanilla's `sortQuads` reads the per-face format now). When the game draws it (improved transparency without native
  shading, or `mcopt.own.translucent=false`): written in the game's format (`SectionBufferBuilder`; FRAPI quads through
  `OwnSectionSink`), and `OwnRenderSectionMixin` leaves the upload to the game.
- **Fluids**: one `Fluids.WATER` (flowing water is water that isn't a source); `isSame` → `FluidState.is`.
- **Biomes** are stored per block: `getNoiseBiome` / `getBiomeManager` are gone (`getBiome(x, y, z)`); `BiomeSource`
  resolvers are `NoiseBiomeResolver`; chunk sections hold noise biomes and block biomes (`PalettedContainerFactory`: our
  fast codec now wraps the block states only).
- **Worldgen** (far terrain's `LodNoise`): `InterpolatedFunction` → `UpscaleFunction` (the overworld's cells: linear 4x8x4),
  `WorldGenerationContext` and the settings' default block are gone, `MaterialRuleContext` is public and takes a
  `BiomeResolver`; `RandomState.materialSystem()`. Worker-side terrain fill: `NoiseBasedChunkGenerator.buildTerrain(...,
  NoiseSettings)`; biome steps `generateNoiseBiomes` + `upscaleBiomes`.
- **Textures**: `TextureAtlas` is no `AbstractTexture`: it holds a `TextureResources` record, also registered with the
  `TextureManager` (`TextureHandle.textureView()`). `AtlasDouble` swaps the record and re-registers it. The animation tick
  moved to `AtlasManager.tick` (`TextureAtlas.cycleAnimationFrames`); `releaseTextures` → `clearTextureData`.
- **Frame**: `GameRenderer.render` clears the main target only when no level is drawn; the level's main pass clears it
  (fog colour) and, without improved fog, draws the sky inside the main pass (improved fog: a sky target, blitted; kept
  off under shading, see "Improved Fog" below). TAAU
  takes the main target's place before the global settings uniform (was: at the frame's first device call).
- **Pipelines** have generated names: `entity_<variant>`, `block_<variant>`, `item_<variant>`, `particles_<variant>`,
  `terrain_<variant>[_improved_fog][_with_clouds][_multi_draw][_wireframe]`, OIT ones `oit_<stage>_...`; sky elements
  `sky_disc`, `sky_occluder`, `sunrise_sunset`, `celestial`, `stars`, `end_sky`; `clouds` / `clouds_flat`; rain and snow
  `particles_weather`; lightning (and the dragon's rays) `additive_visual_effect__quads|__triangles`, the beacon `beacon_beam__opaque|__translucent`
  (a postfix brings its own `_`: two of them). Gone: the entity
  offset-forward / z-offset pipelines, `armor_translucent`. Core shaders merged with defines (`core/entity`, `core/block`,
  `core/item`, `core/terrain`, `core/particle`).
- Smaller: `Camera.getFogType` (was `getFluidInCamera`), `FogRenderer.setupFog(.., shouldCreateBossFog)`,
  `LevelRenderer.render(allocator, outline, camera, fogBuffer, consistentDepth)`, `ChunkSectionsToRender.renderGroup(..,
  ImprovedFogTextures, wireframe, hasWaterMask)` (our terrain ignores improved fog and the water mask), `SectionTask`'s
  cancel flag is a volatile boolean, `SectionCopy` has no debug-world case, `Hud.extractRenderState(graphics)`, the
  loading overlay's fade divisors in `fadeOutAnim` / `fadeInAnim`, the vignette is `GuiPipeline.VIGNETTE` (its shaders
  now include `dynamictransforms.glsl` / `projection.glsl`: the no-op guard hashes those too), Blocks' registry loop is
  `lambda$static$435`.

## Bench harness

The 26.4 runs used two instances of their own next to the 26.3 one (a run would upgrade the bench world, which 26.3 then
can't open): `mcopt DEV-26.4` and `mcopt DEV-DH-26.4` (Distant Horizons). They were made from the official launcher with the
realistic branches' harness (4d39e21: `mcbench-setup-official`, given `--mc 26.4 --name <instance>`, and `mcbench-direct`
reading the version and assets from its meta file); this branch carries only what doesn't depend on it: `mcbench-run`
accepts the two names, `MCBENCH_JAR` picks the bench mod's build, and the mcbench mod builds against 26.4
(`getFirstFreeHeight` for 26.3's `getBaseHeight`; bob view after `Options.extractRenderState`), so a 26.3 run needs a 26.3
build of it.

## Not checked yet / known gaps

- **Distant Horizons on 26.4**: the only build is 3.4.1-26.4 (Modrinth, 2026-12-09; Fabric API 0.169.2+26.4 comes inside
  it as jar-in-jar). Checked offline (javap on the jar): every class, field, method and enum constant `ShadeDh`,
  `ShadeClouds` and `DistantHorizons` reach by name, and `DhRenderApiMixin`'s target `getMcRenderingApi`, are still there.
  What changed under the mod:
  - **LOD vertex format** (3.3's six attributes → five, 24 bytes): RGBA16 uint position + meta, RGBA8 unorm colour, RGBA8
    uint material / face / tile (16-bit tile: z | w << 8), offset in 256ths + flags (bit 0 model: own texture coordinates,
    signed position; bit 1 flat model, pulled 0.1 % toward the camera), model uv / normal. `vertUniqueUniformBlock` is an
    `ivec3` now and the shared block splits the camera into `ivec3` whole blocks + `vec3` fraction (std140: int3 at 32,
    float3 at 48, matrix at 64; checked with `static_assert` on our structs). `dh_terrain.vs/fs.metal` follow it: a model's
    uv rides in `cell.xy` with a model bit (27) in the packed word, and its clear texels are cut out as DH does.
    `validate.sh` builds the four DH pairs on that exact format (`pipecheck dh`). Seen in game in `dh264-metal3` (below).
  - **Compositing**: DH draws Minecraft's sky into its own colour texture (`SkyRenderer.render`, so our sky stages run
    there too) and composites into Minecraft's pass with a depth test (`mc_composite_reverse_z` / `_forward_z`, new; the
    far fade is folded into it). The direct path keeps DH's vertex stage and world depth test. Its replacement fragment
    reads the current RGBA16F pixel, mixes in the LOD colour once and writes negative reciprocal distance for TAAU
    only at fully covered pixels. `mcopt.shade.dh.direct=false`, DH's own AA and RG11B10F use the generated stages.
    `tools/shade/validate.sh` exercises the fragment on Metal with a synthetic vertex stage and two binding orders.
    In game, check for the log line "Distant Horizons composite directly into HDR" and compare against the bridge
    on the same route. The measurements below predate the direct path.
  - **Version gate** (`DhCompat.MIN/MAX`): was 3.3.3-3.3.4, so with 3.4.1 the mod went to the game's own renderer on
    purpose (`dh264-first` ran on Vulkan / MoltenVK; it showed DH 3.4.1 itself works on 26.4). Now 3.4.1 only.
  - **`vanillaFadeMode`**: DH 3.4 writes its config as `_version = 6` (3.3: 5), and `DhCompat.fixVanillaFade` only
    edited version 5, so DH's default `DOUBLE_PASS` stayed and covered the whole near world (`dh264-metal2`: the LODs,
    sky and clouds right, everything within the render distance flat magenta). Same table and key in 6.
  - **In game** (`dh264-metal3`, instance `mcopt DEV-DH-26.4`, M4 Pro, 3024x1964, balanced preset, DH 64 chunks): the
    standard shots right: near world, shaded LODs out to the horizon, clouds, night. Spin 81 fps / flight 85 fps, 1 % lows
    ~69, GPU ~12 ms a frame (first runs of a fresh world; no 26.3 number on this machine to compare). The log says
    "bridging them through the HDR frame": DH 3.4 composites inside the game's main pass (Fabric `MixinLevelRenderer`:
    `executeClassicTransparency` HEAD), so `ShadePost`'s direct path (FT2: DH's last copy into main redirected into the
    HDR target) never matched and the bridge (~0.7 ms at 0.80 scale, profdh1) ran every frame.
    Models in the LODs (3.4's plants with their own uv) not looked at up close.
  - **After the rebase** (`dh264-rebase`, same instance, machine, preset and command as `dh264-metal3`, fullscreen): the
    five standard shots look as before, the log has the same DH lines (Metal backend, bridge) and no errors besides the
    offline account's. Spin 75.9 fps (1 % low 52.4), flight 81.0 fps (1 % low 65.1), GPU 13.2 / 12.4 ms a frame: one run
    each, so the gap to `dh264-metal3` is no measurement (upstream's 55 commits came in between).
- Native shading's patches of vanilla pipelines (`ShadeEntity`, weather, lightning, sky) against 26.4's merged core
  shaders: a patch that doesn't match logs "vertex shape" / "fragment shape" or "registry MSL ... failed", and the pipeline
  keeps the game's look. Checked offline: `MCOPT_GEN_DIR=<the run's -Dmcopt.metal.dumpMsl dir> tools/shade/validate.sh`
  builds all 34 entity / item / particle pipelines `ShadeEntity` patches, the weather and lightning stages, and the 95 game
  fragments converted for the HDR target; the `port264-shade1` run logged none of the three messages. The `*_glint`
  variants (and `entity_end_crystal_beam`) stay on the M2 path as in 26.3: 26.3 had `armor_cutout_no_cull_glint` and
  `entity_solid_glint` as pipelines of their own too, and its glinted `item_cutout` failed the fragment shape check.
- **Sky occluder** (new in 26.4, `sky_occluder`): after the stars a full-screen triangle fades everything below -1° (40°
  underwater, 15° below the world) into the flat fog colour, only with the overworld's sky box. 26.3 had no occluder (its
  dark disc drew with the sky pipeline, i.e. our atmosphere), so under shading it is dropped (`sky_occluder.vs.metal`;
  validate.sh builds it against `tools/shade/gen_sky_occluder.fs.metal`). Proven in game with a magenta fragment through
  `-Dmcopt.metal.overrideMsl` (`occl-magenta`: no magenta). Over the shaded sky it darkened the band between the horizon
  and the far terrain toward the fog colour.
- **Improved Fog** (video setting, default on): 26.4 then draws the sky in a pass of its own into an **RGBA8** target and
  copies it into the main pass after the solid terrain (`LevelRenderer.addSkyPass` / `blitSky`). Under shading that hid
  the volumetric clouds above -1° (every 26.4 run before this read as a clear sky: not the weather), put a hard edge 1°
  below the horizon, and took the sky through 8 bits (night sky row median 198 against 230). `ShadeImprovedFogMixin`
  keeps it off while the shaders run (as `ShadeOitMixin` does Improved Transparency): the sky draws first in the main
  pass, as in 26.3. `-Dmcopt.shade.improvedFog=true` (live) uses it anyway. In-run A/B `improvedfog-ab` (overview pose,
  night 18000 and noon 6000, M4 Pro, 3024x1964): off = overcast night and noon as in 26.3's `night263`, smooth across -1°;
  on = clear sky, the step at -1°.
- Our terrain with improved fog and **without** shading: no sky-coloured fog (vanilla's terrain samples the sky target
  then). Under shading improved fog is kept off (above).
