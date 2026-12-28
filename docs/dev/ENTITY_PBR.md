# PBR and emissives on mobs, items and the hand

`ShadeEntityPbr.java` finds the companion maps of whatever an entity or item draw samples (`MetalRenderPass` binds them at
fragment textures 40-43); `shade_entity.metal` (`SHADE_ENT_PBR`) reads them.

| Sampler0 | maps |
|---|---|
| a texture of its own (`textures/entity/...`) | `_n`, `_s`, `_e` beside it |
| the items, chest, shulker, bed, sign... atlases | parallel atlases from each sprite's `_n`, `_s`, `_e` file |
| the blocks atlas | the terrain's `_n` / `_s` (ShadePbr), plus an `_e` atlas |

Keys: `mcopt.shade.entityPbr` (true, restart), `.entityPbr.eyes` (2.5, restart: gain of eye / energy layers). The
`mcopt.shade.pbr` switch and its normal / specular / emission strengths apply live. SSR follows `mcopt.shade.pbr.ssr`.

The hand gets sky and cloud reflections (its mirror direction is turned from view space into the world), no SSR and no
sun highlight. Path tracing: entities get the maps, not SSR.

Enchanted armour, tridents and shields (26.3's combined glint pipelines) are lit and get the maps too; the game's own
glint lookup is added back on top. Not yet run in game.

Not done: parallax, porosity / SSS, animated map frames, armour trims, `emissive.properties` suffixes other than `_e`.

Not checked: nothing here has been compiled or run (written without a JDK 25, a game jar or Metal). Unverified names:
the eye pipelines (matched by "eyes" / "emissive" / "energy_swirl"), the atlas ids, and that the hand's space is view space.
