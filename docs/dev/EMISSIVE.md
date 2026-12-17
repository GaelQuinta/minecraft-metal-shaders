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
