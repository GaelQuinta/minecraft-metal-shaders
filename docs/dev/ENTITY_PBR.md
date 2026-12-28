# PBR and emissives on mobs, items and the hand

`ShadeEntityPbr.java` finds the companion maps of whatever an entity or item draw samples (`MetalRenderPass` binds them at
fragment textures 40-43); `shade_entity.metal` (`SHADE_ENT_PBR`) reads them.

| Sampler0 | maps |
|---|---|
| a texture of its own (`textures/entity/...`) | `_n`, `_s`, `_e` beside it |
| the items, chest, shulker, bed, sign... atlases | parallel atlases from each sprite's `_n`, `_s`, `_e` file |
| the blocks atlas | the terrain's `_n` / `_s` (ShadePbr), plus an `_e` atlas |

Opt-in. Keys: `mcopt.shade.entityPbr` (false, restart), `.entityPbr.eyes` (2.5, restart: gain of eye / energy layers). The
`mcopt.shade.pbr` switch and its normal / specular / emission strengths apply live. SSR follows `mcopt.shade.pbr.ssr`;
`mcopt.shade.pbr.ssrHand` (true, restart) turns it off for the hand alone.

The hand and held items get sky and cloud reflections, plus SSR when it is on, but no sun highlight. Their positions,
normals and mirror directions go through the hand's model-view matrix and the camera's axes into the world first.
Path tracing: entities get the maps; those it is capturing get no SSR.

Shoulder Surfing Reloaded draws worn armour through its own pipelines (`shouldersurfing:pipeline/armor_translucent_no_cull`
and its `_glint` form); both are listed in `ShadeEntity` and `EntityCasters`.

Enchanted armour, tridents and shields (26.3's combined glint pipelines) are lit and get the maps too; the game's own
glint lookup is added back on top.

Not done: parallax, porosity / SSS, animated map frames, armour trims, `emissive.properties` suffixes other than `_e`.

Tested in game on 26.3 with SPBR 23. Not checked: performance, and the eye / energy pipeline name matching
("eyes" / "emissive" / "energy_swirl") one by one.
