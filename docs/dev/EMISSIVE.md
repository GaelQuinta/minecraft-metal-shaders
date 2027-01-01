# Emissives, lava and block light (look pass, 2026-12)

What the look pass changed for glowing blocks, the keys that switch it, and what the A/B runs measured. Grading, the highlight
keep and exposure are in `GRADE.md`.

## The faults (HEAD 2cbfc68, bench lab scenes, `bench/mcbench` lavaLab)

- Lava read flat yellow-white: the old ramp (orange to yellow, gain 2.2..17.2 on luma²) sent most texels past white, and lava
  was also lit by its own block light 15 (torch-coloured) on top of its glow. Display pixels: lava body hue 33-41°, S .5-.8,
  34-36 % of the pool clipped at night.
- Lava's light on its surroundings had the torch's colour (warm yellow), not lava's.
- Block light flooded: 45 torches on a night meadow lit one flat yellow field.
- Glowstone, shroomlight and lanterns: their hot texels pure white (8 % of a glowstone top clipped).

## Keys (all live, `Live.*`; old look = 0)

| key | default (epic / iteration) | what |
|---|---|---|
| `mcopt.shade.lava.look` | 1 / 1 | lava glows in its own texture's colours (`shade_m2.metal` shadeLavaGlow2), keeps 0.15 of the light it gets |
| `mcopt.shade.emissive.look` | 1 / 1 | warm emitters in their own hue, capped under white, keep 0.35 of their own light (shadeWarmGlow2) |
| `mcopt.shade.lava.churn` | 1 / 0 | slow drift of hot and cool patches across lava (0..3) |
| `mcopt.shade.lava.core` | 1 / 0.2 | how far lava's hottest texels go toward a warm white (0..1) |
| `mcopt.shade.lava.light` | 1 / 1 | lava's cast light in the colour-light volume has lava's colour (id 234, `colorlight.metal`) |
| `mcopt.shade.light.pool` | 1 / 1 | outdoors (overworld sky light over ~0.4, and the Nether) block light's steeper curve 0.4 b^12 + 0.6 b^5; indoors the old 0.76 b^9 + 0.24 b^3.2 (`shadeIndoor`) |
| `mcopt.shade.light.ember` | 1 / 1 | 0..1: outdoors (overworld, faded out by `shadeIndoor`), the block-light term sees a green albedo pulled toward its own luminance in a warm grey (1.35, .85, .5) (`shadeEmberWeight` / `shadeEmberAlbedo`); under path tracing the receiver's GI albedo gets it by the block light's share (`shadeLit2` giAlbedo) |
| `mcopt.shade.emissive.tint` | 1 / 1 | warm emitters' hottest texels keep their own hue (hue hold k 3, gain 3 instead of a pale (1, .86, .62) at 4.8x); a pale cool emitter on its own block light 15 (sea lantern) keeps 0.15 of that light and glows in its own aqua (`shadeCoolGlow`, terrain_own.metal) |

The first five and the pool flag are packed into `ShadeLook.lookEm.x` (offset 1248) (`ShadeLook.emissiveLook()`, bit table there and in
`shade_m2.metal`); the colour volume gets the pool flag as the sign of `ShadeColorLights.tune.z`. Style defaults follow
`ShadeSettings.iteration()`; a set key wins. `mcopt.shade.user.torchKelvin` has no style default (see below).

## Measured (display pixels of the bench PNGs, 3600x2338)

- lv3/lv4 (epic): lava body hue 24-33°, S .75-.98, veins 34-40°, vein/body luminance 1.4-2.4x, 0 % clipped near and in the
  Nether. Far lava (nether_lava_sea band) S .60 hue 21° against near S .97 27°: a step, acceptable.
- Crust→vein gain span: 10x (0.8·2^(3.3 h^1.5)) read as polka dots and made the cold end go near-black under water (ab1 lwater
  cells); 4.6x (0.9·2^(2.2 h)) fixed both. Vanilla's sprite spans ~1.7x.
- Stone lit by lava: hue 31-33° with lava.light=0, 20-25° with it on (the lava body's range).
- ab2/ab3 white lava blobs: the pool flag sat at bit 11, inside the churn field, so churn decoded as 6.1 (iteration 5.1) and
  pushed slow patches to heat 1 (white) and 0 (black). Fixed by moving it to bit 19 and masking the fields.
- Crimson casts (lv3): colorlight.metal still used the old curve for the tint term F·w·(tint−1) while the white term used the
  pool curve (~3x smaller at mid levels): channels a tint lacks went negative. Both now use one curve, the tint term is
  clamped at −0.7 F, and the sums are clamped at 0.
- Pool curve: 0.75 b^12 + 0.25 b^7 left dark gaps in a base torched every 4-5 blocks; 0.7 b^12 + 0.3 b^5 (ab2) gave the night
  meadow local pools but left glowstone/lantern rooms near-black; 0.68 b^12 + 0.32 b^4 (lv5) still took 20 % off a lit room (lroom
  wall 46→37, floor 35→27 sRGB); 0.4 b^12 + 0.6 b^5 (lv6) still took 0.34 EV off lroom (metered log2 -6.57 → -6.90, exposure at
  its bound 3.09) and gave `night` the same flat field as HEAD (p50 98 both). Now indoors (sky light < ~0.4) fades back to the
  old curve (rooms and caves = HEAD by construction; not shot), outdoors 0.4 b^12 + 0.6 b^5. The colour volume gets the same split
  (ColorLights tune.z = -16.25 in the overworld).
- lwater_noon dark-green cells (lava.look=1, raster, noon, lava under glass and water; ab1-ab6, lv5, lv6): not the hue keep, the
  pool flag, caustics (user.caustics=0 and water.torchCaustics=0 columns had it) or the GI composition (lv6 made lava no GI
  receiver: still there). Cause by code: terrain_own.metal adds shadeShadowTintDelta, albedo · sun · (tint − 1), after the lava
  branch scaled radiance (the sun term included) by 0.15: where the sun came through water (tint red < 1, green/blue > 1) the
  full-strength delta removed ~all red from the glow and added green, veins (brighter) survived. lv8 scales the delta by the
  same keep, so sun + delta stay ≥ 0 as with lava.look=0. Not shot yet (no game run allowed at the end of the pass). Unexplained: the
  path-traced columns (ptepic, ptiter) never had the cells, although the tint delta is added on that path too.
- torchKelvin under iteration: 2900/3500/4200 K gave the lhall floor at the torch S .43/.30/.17 at 37-44°: a beige light
  from an orange flame. No style default; the torch's own colour stays.
- Colour-volume cost over the Nether lava sea, lava.light 0 vs 1 (ColorLights log, 600-frame windows, M-series, balanced):
  0.12-0.17 ms CPU a frame either way, 0 slots spreading once settled; no measurable difference.

## Torches on grass and hot emitter texels (lt pass, 2026-12-14)

Why torch pools on grass were lime: the RGB product. The torch light's bright end is ~(3.8, 1.62, .38) (no blue), grass albedo has
red low and green high, so the product keeps the light's red and the grass's green and nothing else: (133,118,8) on screen, hue 54°.
Not the grade (hue keep is gated to the shoulder), not exposure (the pool sits mid-tone). Real leaves reflect strongly past ~700 nm
where a flame puts most of its light, so under a flame they read brown-olive. The ember key pulls a green albedo (weight
(g - max(r, b)) / g, smoothstep .1-.4: grass/leaves ~.6, stone/sand/wood/flowers ~0) toward its own luminance in a warm grey, for
the block-light term only, outdoors only. Under PT the traced light (sky and block light in one) is multiplied by the GI albedo in
`ptgi_compose.metal`, so the receiver writes mix(albedo, ember albedo, block light's luminance share).

Measured in one run (lt9, display sRGB, 2560x1600, final grey (1.35, .85, .5); each look's old shot after a discarded warm-up shot of
the same look, PT also old again after new; lmeadow_night box 1750,1060-2250,1200 at the near torch, night box 1100,1000-1800,1300):

| hue / S, old -> new | lmeadow pool, raster | lmeadow pool, PT | night field, raster | night field, PT |
|---|---|---|---|---|
| epic | 54.2 / .90 -> 32.9 / .91 | 58.6 / .73 -> 32.6 / .78 | 54.7 -> 33.8 | 59.1 -> 34.0 |
| iteration | 54.0 / .88 -> 31.8 / .89 | 58.0 / .72 -> 32.2 / .78 | 54.5 -> 33.1 | 58.5 -> 33.6 |
| storybook | 54.6 / .94 -> 34.3 / .96 | 58.5 / .80 -> 34.7 / .85 | 54.7 -> 34.3 | 58.3 -> 35.2 |
| natural | 53.7 / .72 -> 30.8 / .77 | 58.3 / .57 -> 31.0 / .67 | 54.7 -> 32.0 | 59.0 -> 32.7 |
| fantasy | 53.7 / .95 -> 36.5 / .96 | 58.3 / .78 -> 34.7 / .84 | 53.2 -> 35.7 | 57.0 -> 35.4 |

The pool keeps its luminance (the grey keeps the albedo's). Between the torches the grass is unchanged (hue 170, S .39). A torch held
in the hand on grass (lab_meadow_down, the moving-light term takes the same albedo when the held light is warm): 56.2 -> 30.8 (epic),
56.3 -> 32.4 (fantasy); a soul torch in the hand unchanged (162.6). lab_greens (lgreens_night): lime / green concrete, green wool,
emerald, moss and a creeper beside a torch unchanged (the plant gate is the vertex tint: biome-tinted grass and leaves only); a sea
lantern's or verdant froglight's own cyan/green light on grass stays green (the coloured light's red cut fades ember out), the
torch's pool next to it is orange, with the hue change at the edge where the coloured light gives way. Rooms (lroom, lhall,
lroomclose, lglow_night), every look raster and PT iteration/fantasy (lroom/lhall all PT looks too): whole-frame mean old / new /
old within 0.3 levels.

Hot texels (lt9 lroom, every look, raster and PT the same), share of the block's box with min channel >= 235, old -> new:
glowstone 7.3 % (epic) / 0.3 (iteration) / 6.2 (storybook) / 8.4 (natural) / 5.0 (fantasy) -> 0 %, top 5 % (255,251,231) ->
(254,242,218); shroomlight 8.1 / 2.6 / 7.0 / 8.9 / 3.1 % -> 0 %, top 5 % (255,253,241) -> (255,243,204), fantasy (255,242,149)
(rv round 1 had (255,225,11) at a full k 3: an already coloured hot texel now gets half the chroma raise); sea lantern cream
(244,237,230) -> (227,227,221) with its aqua frame. lt2/lt3 tuned the hot hold k (2..5) and gain (2..3.4): k 3, gain 3 is the first
with 0 % at min >= 235 and a visibly tinted top; the sea lantern's gain (.4..1.5) barely moved its centre (225-236). The sea lantern
glow is keyed to its sprite (ShadePbr -> ShadeLook gradeOut[1..2].w / gradeInInv[2].w), so snow, quartz, beacon, froglights and a
lit copper bulb at block light 15 are untouched (lgreens_night).

## Open (end of the look pass)

- Fault 3 outdoors: `night` (45 torches) epic = HEAD; lmeadow only slightly tighter (p50 31 vs 38). ab2's 0.7 b^12 + 0.3 b^5 gave
  local pools; with shadeIndoor it could go back outdoors.
- Torch on grass lime: fixed by `light.ember` (above). `night` (a torch every ~3 blocks) still reads as one lit field, now warm:
  that density lights the whole patch. Fantasy stays a few degrees yellower (36-39°) than the others (33-37°).
- Glowstone/shroomlight hot texels: fixed by `emissive.tint` (above); the glowstone body is still a deep orange (234,156,6).
- Lava's cast drifts red with distance: lglow floor 24.9° near, 16.9° six blocks out (HEAD 25.8°): move the lava light's tint a few
  degrees toward orange.
- PT: lglow stone beside the pool is grey under PT in both ptold and ptepic (lava casts little traced light), pre-existing.

## Coloured glow only on the emitters (issue #179, 2026-12-17)

The soul (blue) and copper / verdant (green) glow of `terrain_own.metal` was told from a texel's colour and the coloured light the
surface *receives*. A verdant froglight's light passes the blue test too (relative to a torch its largest correction is the blue
channel), so diamond blocks, ice, light blue wool and concrete glowed white-blue near it, down to about block light 9, with a hard
edge where the light crosses the threshold. 252 of `diamond_block`'s 256 texels pass the colour test.

- Now `own_vs` marks the quads of 13 sprites (`ShadePbr.GLOW_SPRITES`, rectangles after the colour volume's header at vertex buffer
  15) with `shadeColor.a = -1`, only where coloured light arrives; the fragment stage glows nothing else. It tests the quad's
  centre, since a corner may lie on two sprites' shared edge. A pack's or mod's emitter under another sprite name doesn't glow.
- One run, old / new switched live, night, vanilla textures: the false glow is gone (diamond (249,252,252) -> (27,160,126), the same
  as with `user.emissive=0`); soul torch, lantern, campfire and fire, copper torch and lantern and verdant froglight keep theirs
  (mean difference under 1 level, the noise).
- GPU, M1 Max, 2560x1440 at scale 1, grove by day, medians per launch: the sprite tests in the fragment stage cost 0.1 to 0.3 ms with no
  coloured light in the fixture; from `own_vs`, with the two tests kept side by side in the fragment stage, +0.07 (four launches
  each, mirrored order: 7.44 -> 7.51); nested under the one compare, as it is now, no cost found (7.54 -> 7.46, two launches each).
  Launches differ by about 0.1 ms: mirror their order, an always-first jar read 0.1 to 0.4 ms slower.
- The red branch next to them was left as it was, but for the 13 sprites' own quads, which no longer reach it. It showed no effect in
  any case tried: glow on against `user.emissive=0` in one run, every difference under the noise, for a standing and a wall redstone
  torch, a poppy, red tulip and cherry leaves beside a torch, and a poppy, red mushroom, sweet berry bush, red tulip, cherry leaves and
  nether wart beside lit redstone ore. So no false glow of #179's kind there, and no glow on the redstone torch either. Why is not
  established: the branch is cutout only and the torch's glowing quads read as solid in vanilla's models, but that does not explain
  the cutout plants beside the lit ore. Not tried: repeater, comparator, path tracing.
- The header at buffer 15 is bound by value, and MSL rounds `OwnColorLights` (96 + 13 x 8 = 200 bytes) up to 208: bound at 200, Metal's
  validation reported one error per terrain draw (204710 in a one-minute run; none on `main`, none at 208) while the picture and
  every offline check stayed fine. When a struct bound with `setVertexBytes` grows, run the game once with `MTL_DEBUG_LAYER=1`
  (`bench/HARNESS.md`, `--env`).

## The first-person hand: held lamps and the hand in the scene

A lantern or torch held in the first-person hand looked dull beside the same block placed: the placed block's glowing texels
get the glow above, then bloom and the display curve; the hand got neither. Two settings change that.

- Held lamps glow (`mcopt.shade.handGlow`): a lamp held in the first-person hand glows as the placed block does, with the
  same texels, colour and strength.
- Hand in the scene (`mcopt.shade.handInScene`): the hand and what it holds draw into the HDR image after TAA, before bloom
  and the tone map, instead of after the final pass into the display image. The hand then takes bloom, the final pass's
  haze, volumetric light, vignette, Purkinje and tone map like the world, and passes SDR white on an XDR display. With path
  tracing on it takes its sky, fill and placed lamps' light from the traced light volume around the camera, and a lamp the
  player holds keeps lighting its own sprite, the arm and the other hand at its level.

Both are on by themselves while path tracing is on at its Balanced preset or higher, and off otherwise. A choice in the
menu or the config always wins. Cost: 0.3 to 0.6 ms a frame at 3456x2168 under path tracing (below). With both off nothing
is built or bound.

### Settings

| key | row | default | what |
|---|---|---|---|
| `mcopt.shade.handInScene` | Hand in the scene / Mano en la escena | automatic | the hand draws into the HDR scene |
| `mcopt.shade.handGlow` | Held lamps glow / Brillo en la mano | automatic | a held lamp's glowing texels glow as the placed block's |

Both are read live. The rows sit after "Lit hand" on the Performance page, with their Chinese texts, and are greyed out
while "Lit hand" is off in this run (it applies at the next start); the scene row also while TAA (`mcopt.shade.taa`, no
row) is off. The first Spanish name, "Brillo de lo que sostienes", measured 147 pixels with its value, one over a half row.

Test properties, no row, for comparisons in one launch (all live):

| key | default | what |
|---|---|---|
| `mcopt.shade.handInScene.traced` | true | with path tracing, the hand takes the light volume's traced light; false keeps the raster's |
| `mcopt.shade.handInScene.depth` | 0.5 | the distance in blocks the final pass's haze and volumetric light see at the hand's pixels |
| `mcopt.shade.handInScene.reach` | 10.5 | the volume's texels estimated for the hand: those within this many blocks of the camera; 0 every texel (the first form) |
| `mcopt.shade.handInScene.depthPass` | false | true: the hand's depth reaches the final pass through a separate fix-up pass (the first form) |

### The automatic default

One rule holds it, `ShadeEntity.handAuto`: on while path tracing is on (`ShadePathGi.enabled`: the switch, an M3 or newer,
HDR and Improved lighting) and its level is Balanced or higher (`ShadeGiQuality.level() >= GiBudget.BALANCED`). Both keys
read it as their default (`ShadeEntity.inScene`, `ShadeHandGlow.on`), and so do their rows. For plain off, `handAuto`
returns false; that is the one line to change.

The level is the preset chosen on path tracing's page (`mcopt.shade.ptgi.test.preset`); "Same as shaders" resolves by the
shader preset (`Shade.TIER`, fixed for the run). It is not what the frame budget does in play: "Hold frame rate" lowers the
trace scale and turns off previews through their own properties, never the preset, so the hand does not switch with the
budget. "None" (every setting by hand) counts as below Balanced, as does `mcopt.shade.ptgi.test.presets=false`.

The rows show the setting in effect. Unset, a row shows what the rule gives now. A choice from the row is kept for the run
and saved, also when it equals what the rule gives (`ShadeOption.automatic`), and "Reset page" or "Reset all" clears it, so
the setting follows path tracing again. A "true" or "false" in `config/mcopt.properties` is a choice too.

Seen in the game (19 December 2026, 3456x2168, a lantern held at night, both keys unset, path tracing switched every 15 s
in one launch): at Balanced the hand draws into the scene and the lantern glows while path tracing is on, and the old hand
without glow returns while it is off, in both directions and with no error; at the Performance preset the old hand stays in
both states; with the scene row set to off at Balanced the late hand stays and its lantern still glows while path tracing
is on. With path tracing off and both keys set to true the hand in the scene works the same: the held lamp's glowing
texels take the glow and the bloom, under the raster's light. Not seen in the game: the rows, "Reset page", and the stall
when path tracing is switched on.

Switching path tracing on or off, or changing its preset, takes effect the next frame, without a restart. Off, nothing of
the hand is built; the hand-in-scene target is let go the first frame the setting is off. Switched on in play, the hand's
variants, the final pass's library with the hand's depth and the copy's library are built on the render thread the first
frame they are needed (the world, with the hand, still draws behind the options screen). Offline on an M4 Pro a hand
variant took 0.17 to 0.19 s to compile and about 0.07 s to build its pipeline cold: expect one stall of roughly half a
second to a second, and about a quarter of a second the first time a new kind of item (another pipeline) is drawn. This
falls in the same seconds as path tracing's own warm-up but is not part of it: that warm-up compiles in the background
(`GiWarmUp`), the hand's variants on the render thread. With path tracing on at Balanced or higher at start, the hand's
variants are built with the others.

### Held lamps glow

Why the held lamp was dull, by code:

- The hand ("Item in hand") draws after the final pass into the display-referred RGBA8 main target (`ShadePost.handRedirect`,
  `ShadeEntity.HAND_FORMAT`), shaded and tone-mapped in its own fragment (`shade_entity.metal`, `MCOPT_HAND`: `shadeFinish2`
  for exposure, then `shadeDisplayFinal` and the sRGB encoding, clamped to 1). No fog, no bloom, and not the final pass's
  vignette, Purkinje and vibrance.
- The terrain finds a glowing texel by the texel's own block light (the lamp's own level, 15 for a lantern, 14 for a torch)
  and its colour (`terrain_own.metal`, the emissive branch: lava by its sprite, warm flames by `texel.r > 0.86` and a warm,
  bright texel, the sea lantern by its sprite, soul, copper and redstone flames by the colour-light volume's colour there).
- The hand's shader gets the item's texture, texture coordinates, vertex colour, normal and the player's light coordinates.
  It is not told what the item is. Its block light is the light where the player stands (raised to the held light's level
  by the dynamic lights' `DynLightEntityRendererMixin`, so up to 14 or 15 with the dynamic lights on), never the item's
  own, and the shader had no glow term for the hand.
- With XDR output (`mcopt.shade.xdr`) the final pass writes the SDR image into main with alpha 0 and the highlights' excess
  above SDR white into a separate target; the present adds the excess only where main's alpha is 0 (`mcxdr.m`). The late
  hand writes alpha 1, so its pixels never pass SDR white on an HDR display, while placed lamps' cores do (knee 2.0, see
  `ShadeXdr`).

How it works. Each frame `ShadeHandGlow` looks up what the local player holds in each hand in the dynamic lights' table
(`DynLightTable`: a block item's own light level, and the light's colour) and packs it per side of the screen into
`ShadeLook.handGlow.x` (right) and `y` (left), at `ShadeLook.HAND_GLOW`. The hand's fragment (`shadeHandGlow`) takes that level in
place of the texel's block light and runs the terrain's tests and gains on the item's texel: the same texels glow, with the
same colour and strength and the same share of their own light kept, and go through the hand's exposure and display curve.
The lava bucket's lava and the sea lantern are found by their colour (an item draws from its own sprite, not the block's).
The side is chosen by the sign of the view-space x (the view rotation `f.view` applied to the stage's position, which is
world-aligned): the main hand on the right for a right-handed player.

Which texels the tests pick on the 26.3 sprites the hand draws (a CPU copy of the tests, at the table's level and colour;
mean coverage in brackets): torch 3 of 20 opaque texels (.64, its level 14 takes .84 off, as on the placed torch), lantern
item 18 of 56 (.68; the same 18 flame texels as the block's sprite), glowstone 62 of 256 (.76), campfire item 17 of 126
(.54), lava bucket 32 of 146 (1.0, none of the iron), soul lantern 16 of 56 and soul torch 2 of 20 (soul branch, colour
light on), copper lantern 8 of 56 and copper torch 1 of 20 (green branch), redstone torch 14 of 30 (red branch).

Checked in the game: on the late hand, with a lantern in the main hand and a soul lantern in the off hand, facing north,
south, west and east, each hand's lamp glows in its own colour on its own side in all four. (A first form took the stage's
own x, which is the world's: the sides were right facing north, swapped facing south, and facing east or west both hands
took one side's lamp.)

With the setting off the packed words are 0 and the shader returns before any test: the hand reads one extra float4 at byte 1440.
The End black hole keeps lookEm.zw, and bytes 1424 through 1439 stay reserved for sky controls.

Not covered: items in third-person hands (the player's and mobs'), dropped items and item frames (they draw in the world
pass through the entity pipelines and are lit, not boosted; nothing tells their shader which item is which), GUI items,
and the Nether and the End (there the hand keeps the game's colour). Items with no light level in the table (a lava bucket
has one, 15; an end rod's white texels and a magma block at level 10 don't glow placed either) are unchanged. On the late
hand there is no bloom halo and, under XDR, no headroom; the hand in the scene has both.

### The hand in the HDR scene

Where it draws. The world is traced at a reduced grid, denoised, composed and resolved by TAA at the render scale; the hand
draws in `render3dHud` with its own projection (a fixed field of view) after the game clears the window's depth. Two places
were weighed: before TAA at the render scale (the tracer's grid could take the hand's pixels, but the hand would be soft at
50 % scale, would enter the TAA history while the world moves behind it, and its own depth would replace the world's that
fog, depth of field, motion blur, the volumetric light and the next frame's reflections read), or after TAA at the output
size (sharp, out of every history, but out of the tracer's grid). It draws after TAA: under TAA the window's depth belongs
to the hand alone and the world's depth stays as the post passes read it, so most of the depth problems do not arise, and
the traced light reaches the hand another way (below).

The frame with the setting on (`ShadePost`):

1. `beforeHand` runs the world's chain as before through TAA, motion blur, depth of field, ShadeFx and Fantasy, copies the
   finished image into a target of its own (`shade_hand_copy`; the TAA history, which the next frame and the reflections
   read, never sees the hand) and stops.
2. The "Item in hand" pass draws into that copy, on the window's depth, through variants tagged by `handSceneFormat`
   from the last filter texture (RGBA16Float or RG11B10Float with tag 1): the hand's lighting (`MCOPT_HAND`) with its radiance left pre-exposed like the world's
   (`MCOPT_HAND_SCENE`); glint and the other unpatched pipelines take the HDR world target's conversion.
3. Right after `renderItemInHand` (an injection in `ShadePostMixin`; render3dHud's end and the GUI's start as fallbacks, and
   any other pass that comes first) the rest runs on the copy: bloom, the final pass (haze, volumetric light, vignette,
   Purkinje, tone map, the XDR output) and the exposure meter. The screen effects then draw over main as before.
4. The final pass fogs by the TAA depth. It runs in a variant that also reads the hand pass's depth at texture 7
   (`shade_post.metal` `SHADE_HAND_DEPTH`) and takes the hand's pixels (where that depth differs from its clear value) as
   one layer half a block away (`mcopt.shade.handInScene.depth`), so the haze, the fog glow and the volumetric light's
   upsample see the hand, not the mountain behind it. The full path's raster depth (the Nether, the End, sky haze mode 1,
   the volumetric light's edge fix) gets the hand's distance the same way.

Frames with no hand. `GameRenderer.renderItemInHand` returns early for a panorama, no player, a third-person camera, a
sleeping camera entity, a hidden HUD (F1) and spectator mode. The fields it tests are public in the render state the game
extracts before the level renders (`gameRenderer.gameRenderState()`), so `ShadePost.handDrawnThisFrame` reads the same
fields where the copy is decided, right before `render3dHud`; no mixin was needed. On those frames the frame without the
hand in the scene runs and no copy is made. The light volume still runs in its hand mode on them with path tracing:
switching it off for a third-person view or F1 would free and rebuild it, and the hand's light would start again from a
new running mean.

Traced light on the hand. The hand's pixels are not in the tracer's grid. Instead, with path tracing on, the hand reads the
light volume the translucent preview and glass panes use (`ptgi_translucent.metal`: an ambient cube of traced block light,
sky light and bounce per block around the camera, a running mean, never the direct sun) at its own position and facing, as
the particles do (`giTranslucentLight`), in place of the raster's sky, fill and block light (`MCOPT_HAND_GI`). The hand's
position and normal need no reconstruction: in 26.3 `renderItemInHand` turns the pose by the inverse view rotation and the
model-view by the view rotation, so the stage's position is camera-relative and world-aligned like a mob's. The sun keeps
the raster's shadow map. The volume runs in a third mode for this (`mc_gipixel_pane_light` 2, below); a native query
(`mc_gipixel_hand_volume`) says the frame has it, and Java then sets bit 512 of `handGlow.x`, which the hand's variant tests
before it samples texture 38. With GI variants enabled, `mc_shade_bind` binds the volume even with water off and after
an encoder restarts. A 1×1×1 3D texture fills the slot while the volume is unavailable or tracing is off.

How this meets the expected problems:

- Projection and depth: no world position is rebuilt from depth; the stage's own position is used.
- Rays shadowed by the player's body or the hand: the volume's rays start at cell centres and the player's model is in
  GI's light trace only under `mcopt.shade.ptgi.test.playerInLight` (off); the hand is not traced at all.
- World light bleeding onto the hand through the denoiser or TAA: the hand is drawn after both and is in neither history.
- Fog, depth of field, motion blur, volumetric light, reflections: depth of field and motion blur run before the hand (it
  stays sharp); reflections read the TAA history (no hand); the final pass reads the hand's depth (step 4).

A held lamp's own light. With the volume's light alone, a held torch or lantern at night in a dark place had bright,
blooming flame texels and lit the ground, but its stick or metal frame was nearly black, as were the arm and what the
other hand held. Why, by code:

- The late hand gets a held lamp's light as its block light: `DynLightEntityRendererMixin` raises the player's packed light
  to `DynLights.levelAt` at its light probe (the player's own light sits at the eye with a 1.5 block core: a lantern gives
  13.5, rounded to 14; a torch 13). `shadeLit2` turns that into its torch term. The moving lights' own term
  (`shadeDynamicLightsVol`) skips the hand, and the hand passes no position to `shadeLit2`.
- With the volume, the hand passes `replaced` to `shadeLit2` with `traceBlock` (`mcopt.shade.ptgi.blockLights`, on): ambient,
  fill and that torch term are all taken out and the volume's light put in their place.
- The volume holds no moving light in any moving-lights mode: `gi_translucent_volume` builds its light sampler with no
  moving lights (`GiLightSampler.moving` is null), so its estimates sample placed lamps, sky and bounce only. The moving
  lights reach traced receivers only through the pixel trace (`p.moving`, modes 1 and 2), never the volume.
- So the held lamp's light was subtracted and nothing gave it back. The glow texels kept theirs (`shadeHandGlow` adds them
  after), and the ground has the traced moving light.

So after the resolve, with bit 512, `ShadePixelGi` packs the level the player's held lamps give where it stands
(`ShadeHandGlow.heldLevel`: `levelAt` at the light probe as the mixin computes it; 0 when neither hand holds a lamp or the
hand light is off) into `handGlow.x` bits 10 to 13. While that level is above 0 and the volume is read, the hand's variant
calls `shadeLit2` with that level as its block light and without `traceBlock`: the volume replaces the sky and fill only
and adds every placed lamp's light, and the hand keeps the raster's torch term at the held lamp's level, as the late hand
had it, with its warm block light colour (the late hand never took a coloured lamp's tint either; the glow texels keep
their colours). The level does not depend on `handGlow`. With nothing held that glows the packed level is 0 and nothing
changes.

A first form kept the raster's block light only where the held level was the hand's block light (at least the block light
level less a half), and replaced it otherwise. In the game a torch and a lantern were right with it, but a soul lantern
held a few blocks from brighter placed lamps still had a black frame: there the hand's block light is the placed lamps',
it was replaced by the volume's light, which is far less than the game's flood fill at that spot, and the lamp in the hand
got nothing from itself again. Hence the level is taken alone, whatever the placed lamps give.

Weighed and not taken: adding the moving lights' own term at the hand's position (`shadeDynamicLightsVol`; the hand's p is
world-aligned in the scene). It would give coloured lamps their tint, but its curve at the player's core gives a lantern
.47 and a torch .28 of the block light colour, against the late hand's .66 and .44: the hand would be a third darker than
before.

Checked in the game (an overworld night, a torch, a lantern and a soul lantern held in turn, the setting flipped every 8 s
against the late hand): without the held level the lantern's frame is black in the scene and lit on the late hand; with it
the torch's stick and both lanterns' frames are lit in the scene, a little dimmer than on the late hand (the late hand
took the game's flood-filled block light of the placed lamps near the player, the scene's hand takes the held level and
the traced light of those lamps). A placed lamp next to the player now adds the volume's light on top of the held lamp's,
where the late hand took the brighter of the two. With `mcopt.shade.handInScene.traced=false`, or without path tracing,
the hand never takes the volume and keeps the whole raster light.

### The light volume for the hand

The volume is 32 texels a side (`GI_TRANSLUCENT_BLOCKS`, `mcgitranslucent.h`; less only if the near grid is smaller), one
thread per texel. Mode 1 (glass panes) estimates only open texels within a cell of glass and 10.5 blocks of the camera; the
rest write zeros. It runs only while a pane lies within 16 blocks; with no pane (mode 0) nothing is dispatched and its four
textures (32 x 32 x 225, two RGBA16F and two R16F, 4.6 MB) are freed. Mode 2, the hand's, estimates the texels mode 1
estimates near glass plus every open texel whose centre lies within the reach of the camera on every axis
(`mcopt.shade.handInScene.reach`, 10.5: at most 21 cells a side, 9261 texels, 28 % of the volume), one face a frame each,
all six on a new volume, a reset, a move past its width, a changed lamp near it, or a texel coming within reach. Only glass
reads it in the world, as with mode 1. The kernel takes the reach from the volume's `shift.w` (bit 4, half blocks in bits
8 to 15), which only mode 2 sets; modes 0 and 1 run as before. So the hand in the scene with path tracing keeps the volume
and its textures every frame, where the world without panes near has none.

Why 10.5: the hand reads the volume only beside the camera (`giTranslucentLight`: the camera's cell and its neighbours,
trilinear). Walking straight, a volume estimated in full takes in new texels 11 to 15 cells ahead of the camera (it moves
once the camera is 5 blocks off its centre); at 10.5 they come in 10 ahead, so the hand reads texels about as old.

Measured offline (`tools/shade/gipixelcheck` with scratch steps not kept; the suite's lit house at the game's 864x542 trace
grid, ABBA blocks of 48 frames; Apple M4 Pro, macOS 27.2; other GPU work not held off):

- The stage, every texel estimated (the first form) against mode 1 and off: 0.21 to 0.23 ms against 0.09 and 0.01 with no
  glass; 0.26 to 0.29 against 0.29 to 0.31 beside a 3x3 pane window. Runs of one mode against itself differed by 0.005 ms
  on the stage; the GI total moved by up to 3 % between identical blocks, more than the stage's share, so no change of the
  total was measurable.
- The stage with the reach (another run, where the GI totals moved by up to 60 % between blocks and the stage by 0.004 to
  0.01 ms between blocks of one state): every texel 0.23 to 0.32 ms, reach 10.5 0.15 to 0.21 ms, mode 1 0.10 ms; about a
  third of the stage, 0.07 to 0.11 ms, saved. Beside the pane window (a 32-block scene, nearly all of it within reach) no
  change: 0.29 to 0.33 ms either way. Reach 6.5 and 3.5 were no cheaper than 10.5 (texels beyond the reach but within 10.5
  blocks still test for glass around them, as in mode 1), so a smaller reach is not worth its younger texels.
- The texels the hand reads, same seeds and frames, camera still: within the reach every face is bit for bit the full
  volume's beside the pane window (63888 of 63888) and after one frame in the lit house (52668 of 52668); after 40 frames
  in the lit house 23959 of 52668 are, exactly as many as when the full volume is run twice (the fixture carries state
  between runs there). Beyond the reach every face is 0.
- The hand's read itself (`giTranslucentLight` at a point beside the eye, six facings), a 64-block room with grey walls and
  a torch, 200 frames still and then a straight walk: still, the reach and the full volume differ as two full runs do.
  Walking at 4.3 blocks a second (27 fps) the mean difference to the full volume was 2.1 % of the read (2.6 % at 11 blocks
  a second), against 1.4 to 1.8 % between two full runs; the worst single frame and face 20 to 28 % against 16 to 20 %. At
  reach 6.5 2.6 to 3.5 %, at 3.5 3.9 to 6.0 %. So at 10.5 the hand is a little noisier only while moving, by less than half
  of the running mean's own noise.

Seen in the game (19 December 2026, 3456x2168, an overworld night, path tracing at Balanced, an oak fence held, one state a
launch, three shots a state from 120 s, the three alike in every state): beside a soul lantern standing on grass two blocks
from the camera the fence keeps the raster's saturated orange with path tracing off and with path tracing on and the late
hand, and with the hand in the scene it is pale and cool, lit as the grass around the lamp is. In a corner of smooth quartz
with a lantern on a block two blocks away the states differ less: the late hand's fence is a little brighter and flatter
than the scene's, which is shaded as the blocks around it are.

### The hand's depth in the final pass

A first form wrote a copy of the TAA depth with the hand's values in a full-screen pass of its own (`shade_hand_depth`, an
RGBA16F target, 7.5 million pixels at 3456x2168, 20 bytes each, 60 MB), kept behind `mcopt.shade.handInScene.depthPass`.
The final pass now reads the hand's depth in variants built only while the hand is in the scene, and sets the same values
at the hand's pixels (`half4(d, 1, d, d)` from the same parameter, so the final pass sees the very values it saw before).
Without `SHADE_HAND_DEPTH` the final pass's source is the same token for token after the preprocessor as before (checked
with `clang -E`, with and without `SHADE_HAZE_EDGE`), so the pipelines without the hand are unchanged. Offline at 3456x2168
(a scratch harness on the real post library, best of 22 runs, ABBA): the fix-up pass took 0.20 ms; the variants cost 0.02
to 0.07 ms more than the plain final passes; so about 0.13 to 0.18 ms a frame less. The harness's look and frame
parameters left the haze off, so it showed only that the variants build and run (final, lean, dims, XDR lean); the values
are the same by the code. The full HDR variants were compiled with the library but not built into pipelines or run
offline.

The copy of the HDR image is kept. The images after TAA that a later pass writes fresh (motion blur's, depth of field's) are
RG11B10F, while the hand's variants draw in the HDR world format, RGBA16F at this tier: drawing into them would need
another set of hand variants and would put the hand at 11 and 10 bits. TAA's output is its history (`resolveHdr` returns
it), so there is nothing else to draw into. Bloom's first level reads the output-size image while the hand is in the
scene (it must, to see the hand), where otherwise it reads the render-scale world.

### Cost

Frame time in the game: Apple M4 Pro, macOS 27.2, 3456x2168 output, world at 50 %, dynamic resolution off, path tracing on,
an overworld night. The setting is flipped live every 8 s and each state's frame time is the mean of 8 window medians of
the frame log; one launch a row, not repeated.

The first form (every texel of the volume, the depth fix-up pass), quality preset (864x542 trace grid, about 36 ms a
frame), a lantern held:

| View | Flipped | On | Off | Cost |
|---|---|---|---|---|
| Open slope, no placed lamp near | `mcopt.shade.handInScene` | 36.96 ms (36.64 to 37.35) | 36.12 ms (35.62 to 36.37) | +0.84 ms |
| Beside a door with a placed lantern | `mcopt.shade.handInScene` | 33.17 ms (32.67 to 34.70) | 32.28 ms (31.92 to 33.34) | +0.89 ms |
| Open slope | `mcopt.shade.handInScene.traced`, the hand in the scene | 36.62 ms (36.39 to 36.87) | 36.32 ms (36.03 to 36.54) | +0.30 ms |

About 0.85 ms a frame, 2.3 to 2.8 % of these frames: about 0.3 ms the volume estimated over every texel (the game's timer
showed the stage at 0.58 ms), about 0.55 ms the two full-screen passes and the hand drawn into a floating-point target.

The present form (reach 10.5, the depth in the final pass), nothing else on the GPU:

| View | Preset, held | Flipped | On | Off | Cost |
|---|---|---|---|---|---|
| Open slope | quality, a lantern | `mcopt.shade.handInScene` | 36.51 ms (36.32 to 36.66) | 35.89 ms (35.41 to 36.09) | +0.63 ms |
| Beside a door with a placed lantern | quality, a lantern | `mcopt.shade.handInScene` | 32.78 ms (32.39 to 33.46) | 32.44 ms (31.80 to 33.01) | +0.34 ms |
| Open slope | quality, a lantern | `mcopt.shade.handInScene.depthPass`, the hand in the scene | 36.52 ms (36.20 to 36.81) | 36.45 ms (36.13 to 36.66) | +0.07 ms for the old pass |
| Open slope | balanced, a lantern | `mcopt.shade.handInScene` | 23.15 ms (22.94 to 23.47) | 22.54 ms (22.31 to 23.26) | +0.61 ms, 2.7 % |
| Open slope | quality, nothing held | `mcopt.shade.handInScene` | 29.87 ms (29.51 to 30.53) | 29.52 ms (28.97 to 29.84) | +0.35 ms, 1.2 % |

So 0.3 to 0.6 ms a frame at this output size, 1 to 3 % of these frames, where the first form cost about 0.85. The game's
timer shows the volume's stage at 0.39 ms, 0.58 in the first form. The depth pass alone is worth 0.07 ms here, within the
windows' spread, less than the 0.13 to 0.18 ms the offline harness gave. The door view's windows overlap, so its 0.34 is
the less certain figure. The held lantern looks as in the first form in a still view (its frame lit, the glow and its
bloom).

What it is made of: one full-screen pass at the output size (the copy of the HDR image), one texture at that size (HDR
format, 60 MB at 3456x2168), the hand's tagged variants, the final pass's variants with the hand's depth, and with path
tracing the volume's estimates within 10.5 blocks of the camera and its 4.6 MB kept. `handGlow` costs one branch in the
hand's fragment. Not measured: without path tracing, at other output sizes, at 60 fps (0.6 ms would be about 4 % there).

### Fallbacks and output modes

The hand in the scene falls back to the late hand (no bloom, as before) without TAA (the window's depth is then the
world's, which the game clears for the hand before the final pass would read it), with the TAAU output mode at a scaled
output, with a hand pass of another size, with depth of field blurring the hand (Sharp hand off) under the XDR output, and
on frames with no first-person hand. By the code:

| Mode | The hand in the scene |
|---|---|
| HDR off (`mcopt.shade.hdr=false`) | Nothing changes: no HDR chain and no lit hand, both rows greyed out |
| HDR on, SDR screen or XDR off | Correct: bloom, haze, vignette and tone map of the final pass |
| XDR, highlights (`hdrMode` not `scene`) | Correct: the hand's pixels are written with the world's (alpha 0), so their excess above white is presented; with a menu or inventory open the frame takes the SDR pass, as the world does |
| XDR, full scene (`hdrMode=scene`) | Correct: the hand is in the HDR world image at the scene's brightness (`hdrSceneBrightness`); the late hand took the UI's (`hdrUiBrightness`, whose row still says it sets the hand's) |
| Motion blur | Correct: it runs before the hand, which stays sharp as the late hand did |
| Depth of field, Sharp hand on | Correct: it runs before the hand, which stays sharp |
| Depth of field, Sharp hand off | SDR: correct, `ShadeDof.afterHand` blurs main where the hand's depth is, as before. Under the XDR output: falls back to the late hand (the blur changes main's colours only, so a held lamp's highlights in the excess or HDR image would stay sharp on a blurred hand) |
| Dynamic resolution | Correct: the hand draws after TAA at the output size; the copy does not change with the render scale |
| `mcopt.shade.output` below native, window mode (default) | Correct: the window reports the output size and everything draws at it |
| `mcopt.shade.output` below native, `outputMode=taau` | Falls back (TAA's output is scaled) |
| No TAA | Falls back; the row is greyed out |
| Fire, under water, inside a block | Correct: the screen effects draw in `render3dHud` after `renderItemInHand`, after the chain ran, over the tone-mapped image and the hand, as before |
| Pumpkin, spyglass, portal overlays | Correct: GUI layers, drawn later |
| Menus and the inventory | Correct: the world and the hand still draw behind a screen, the hand in the scene's image |
| Third person, F1, sleeping, spectator | Falls back: the game draws no hand, no copy is made |

### Limits

- The traced light on the hand is one texel per block around the camera: the hand takes the light of the camera's cell and
  its neighbours, with the facing. A lamp beside the player lights the hand's side toward it; there are no sharp shadows on
  the hand and no occlusion of a lamp by the hand or arm itself.
- The volume is a running mean: after a lamp is placed or switched the hand follows as glass does (the changed-lamp
  restart); moving fast it may lag a little.
- A held lamp's own light on the hand is the raster's at its level, warm, without a coloured lamp's tint.
- The hand enters the exposure meter (bloom level 2): a bright held lamp filling the screen's corner can lower the exposure
  a little. The final pass's sharpening and vignette touch the hand.
- Outside the overworld the hand keeps the game's colour, now as scene radiance.
- In the full-scene HDR mode the hand follows the scene's brightness, not the UI's.

Not checked in the game: the rows and the automatic default, the stall when the hand first goes into the scene, F1 and the
other no-hand frames, every row of the output modes table, the hand's light while walking and flying through lamp-lit rooms
(reach 10.5 against 0), and the haze on the hand in fog, in the Nether and the End (`depthPass` false against true).

With both settings off no pass, target, pipeline, variant or binding is built or bound: the frame is the late hand's, whose
variants carry the glow's branch on a word that is then 0.

### A bloom halo for the late hand (not built)

The bloom chain reads only the HDR scene (`shade_bloom_down0`); the late hand draws after the final pass, so it cannot feed
this frame's bloom. One frame late would need: a second colour attachment in the hand pass (a small RG11B10Float target with
the hand's glow only, cleared each frame), so a new tagged format for every hand pipeline variant (compiled at prewarm, as
`HAND_FORMAT` is now); a texture binding in `shade_bloom_down0` that adds it to the scene's level 0 (scaled to bloom's
size, and by the exposure the hand used); and the target's lifetime and resize with the output size. The halo would trail
the item by a frame during a swing, the composite would put it over the world around the item only (the hand then draws
over its own pixels), and with the setting off the variants would still be built unless the format is chosen per frame.
That is a new pipeline variant set and a binding, not a small change; the hand in the scene gives the halo instead.
