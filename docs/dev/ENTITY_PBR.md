# PBR and emissives on mobs, items and the hand

`ShadeEntityPbr.java` finds the companion maps of whatever an entity or item draw samples (`MetalRenderPass` binds them at
fragment textures 40-43); `shade_entity.metal` (`SHADE_ENT_PBR`) reads them.

| Sampler0 | maps |
|---|---|
| a texture of its own (`textures/entity/...`) | `_n`, `_s`, `_e` beside it |
| the items, chest, shulker, bed, sign... atlases | parallel atlases from each sprite's `_n`, `_s`, `_e` file |
| the blocks atlas | the terrain's `_n` / `_s` (ShadePbr), plus an `_e` atlas |

Set `mcopt.shade.entityPbr=true` and restart to opt in. With the default of false, draws skip the companion map
lookup and bindings, and the entity shader has no map inputs. The shader also requires native shading and HDR entities.
`mcopt.shade.entityPbr.eyes` sets the gain of eye and energy layers at startup and defaults to 2.5.
The `mcopt.shade.pbr` switch and its normal, specular and emission strengths apply live. SSR follows
`mcopt.shade.pbr.ssr`. Set `mcopt.shade.pbr.ssrHand=false` and restart to disable SSR for the hand alone.

The hand and held items get sky and cloud reflections, plus SSR when it is on, but no sun highlight. Their positions,
normals and mirror directions go through the hand's model-view matrix and the camera's axes into the world first.
World surfaces captured for path tracing keep their maps and skip SSR. The first-person hand can still use SSR.

## Hand and GI integration

The Java patcher and `shadeEntityShade` append optional arguments in this order on every path.

| Argument | Binding |
|---|---|
| Dynamic lights | Buffer 24 and textures 24, 25 |
| Coloured lights | Buffer 15 and textures 33, 39 |
| Entity PBR | Textures 40 through 43 for normal, specular, emissive and settings |
| Hand model-view matrix | From the draw's transforms when the hand uses PBR |
| GI volume | Texture 38, including a 3D fallback on new and reopened encoders when no volume is ready |
| GI guides | Output for captured entities only |

`MCOPT_HAND_SCENE` implies `MCOPT_HAND`. After TAA, motion blur, DoF, ShadeFx and the Fantasy filter, the
hand pass copies the latest filtered image in its actual HDR format. Bloom and exposure metering use the result
with the hand. The final pass tone maps it for the display before the HUD. See [Emissive lighting](EMISSIVE.md)
for the held-light fields and the conditions for drawing the hand in HDR.

Each texel takes the brighter component of labPBR emission and the pack's `_e` colour. A texel with pack emission
uses that source even at zero gain. Other texels retain the built-in mob or held-lamp glow, including the lava bucket.

Shoulder Surfing Reloaded draws worn armour through its own pipelines (`shouldersurfing:pipeline/armor_translucent_no_cull`
and its `_glint` form); both are listed in `ShadeEntity` and `EntityCasters`.

Enchanted armour, tridents, shields and translucent items in 26.3's combined glint pipelines are lit and get the maps too; the game's own
glint lookup is added back on top.

Not done: parallax, porosity / SSS, animated map frames, armour trims, `emissive.properties` suffixes other than `_e`.

The original contributor tested SPBR 23 in game on 26.3. Performance and individual eye or energy pipeline names
remain unverified. `tools/shade/validate.sh` exercises the production patcher with synthetic inputs, including
GI guides, both tagged HDR formats, combined glint, PBR on and off, and shading disabled.

## Java port to Minecraft 26.4

- In `ShadePost.handRedirect`, use `mcopt.metal.PassAttachments.singleColor(d)` and
  `mcopt.metal.PassAttachments.depth(d)`. Reject a missing colour attachment or a non-null
  `attachment.clearValue()`. Read the views with `textureView()`. The pending depth clear still uses
  `Double.NaN`. The first-person visibility checks and the `GameRenderer.render3dHud` call to
  `renderItemInHand(CameraRenderState, PlayerRenderState, GpuTextureView)` keep the same shape.
- In `ShadeEntityPbr.nameOf`, remove the `AbstractTexture` import and value cast. The texture manager now stores
  package-private `TextureManager.Entry` values. Iterate existing identifier keys in `byPath` and use the public
  handle to compare the GPU texture by identity. Looking up only registered keys avoids loading a new texture
  while traversing that map.

  ```java
  var handle = manager.getTexture(id);
  var view = handle == null ? null : handle.textureView();
  if (view != null && view.texture() == texture) return id;
  ```

- In `MetalRenderPass`, retain 26.4's `CompiledRenderPipeline.CreateInfo.Uniform`, `bindPipeline(p)`,
  depth subpass, Distant Horizons and `INPUT_ATTACHMENT` handling when adding the Sampler0 bindings.
- In `ShadeEntity`, including `opaqueReceiver`, and `EntityCasters`, use
  `minecraft:pipeline/entity_armor_cutout_no_cull_glint` for enchanted armour. Keep the branch's other renamed
  pipeline keys, including `entity_armor_cutout_no_cull`, `entity_banner_pattern`, `block_solid`,
  `block_cutout` and `particles_translucent`. The `entity_solid_glint` and `item_translucent_glint` names still apply.
