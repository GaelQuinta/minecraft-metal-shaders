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

The first five and the pool flag are packed into `ShadeLook.rainbow.w` (`ShadeLook.emissiveLook()`, bit table there and in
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

## Open (end of the look pass)

- Fault 3 outdoors: `night` (45 torches) epic = HEAD; lmeadow only slightly tighter (p50 31 vs 38). ab2's 0.7 b^12 + 0.3 b^5 gave
  local pools; with shadeIndoor it could go back outdoors.
- Torch on grass is lime (hue 54°, S .93, blue 8), as in HEAD: the block light's bright end has ~no blue. Lever: a slightly whiter
  colour near the source, warm further out; must keep lhall's stone floor S ≥ .6.
- Glowstone/shroomlight hot texels: lroomclose glowstone 14.4 % clipped (HEAD 17.8 %), body deep orange (229,146,23): cut
  shadeWarmGlow2's span as lava's was and keep the body nearer the sprite's tan-yellow.
- Lava's cast drifts red with distance: lglow floor 24.9° near, 16.9° six blocks out (HEAD 25.8°): move the lava light's tint a few
  degrees toward orange.
- PT: lglow stone beside the pool is grey under PT in both ptold and ptepic (lava casts little traced light), pre-existing.
