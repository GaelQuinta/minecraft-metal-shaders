# M3 weather: rain, wetness, puddles, ripples, lightning, snow cover, coloured shadows (branch `m3-weather` from `m2.1`)

Shader bible E13 (rain, wetness, puddles, ripples, snow) and E08's coloured shadows. Everything is behind
`mcopt.shade=true` and the module flag `mcopt.shade.weather` (default on); with `mcopt.shade.weather=false` the shaders
are M2.1's (the weather prelude is empty), and `mcopt.shade=false` is upstream.


## Status (2026-10-07 23:20) — finished, ready to merge into M3

**Done in the last round (22:45-23:20, head after this doc commit):**
- The 22:22 WIP (2d55f33: dev bits 32/64/128 as budget candidates) was real work: built, validated, priced in game (wx19)
  and kept (80c385e). mcbench e5eac1b records the candidate phases and adds `wxrain_notint`.
- **Rain budget at balanced met within noise without touching the mirror:** new flag `mcopt.shade.weatherLite` (default on
  for performance/balanced, off for quality/ultra) turns on six look-preserving gates (Flags table). In-session rain cost
  (wxrain vs wxrain_dry, the bench's puddle-heavy ground pan, 37 % of the ground in view under puddles):
  **0.86 ms (wx19, before) -> 0.60 (wx20, 4 gates) -> 0.56 ms (wx21, all 6 gates, AC power, drift 0.004 ms)**.
  wx17 (AC, before any gate) was 0.80. Puddle reflections (SSR) are unchanged: still ~0.16-0.22 ms, still mirror-like at
  grazing views, torches and sky reflected (`work/release/M3-weather-screenshots/lite_*`). Quality/ultra keep the full look.
- The 22:00 fixes are now tested in game: coloured shadows still render (wx19/wx21 `wx_glass_noon`, `rect_wx_glass_noon.png`:
  the tint rectangle clips nothing visible); snowfall looked at (`wx_snowfall.png`: white flakes, M2.1-like opacity, no warm
  torch tint).
- Checked by reading (already committed before this round): water out of the tint pass with the water module on (663e6e7),
  quad-shuffle guard `quadPuddle &&` (ea7e071), `COLOR_SHADOWS` requires `ShadeConfig.HDR` (ea7e071), LDR lite field (756a5a6).
- Build OK, `validate.sh` ALL OK (also with `MCOPT_GEN_DIR` = the 402-stage dump: weather/HDR weather/lightning variants).

**What is left (not blocking the merge):**
1. **Dry cost near glass: ~0.18 ms** (wx19 0.14, wx20 0.20, wx21 0.18; budget ~0.1). The light-space rectangle did not lower
   it measurably in the bench view (the glass roof stands beside the pose; the tint pass itself, a separate render pass into
   the 1024^2 RGBA16F map, is probably most of it). Away from stained glass, ice, slime and honey there are no casters
   (plain water no longer counts with the water module on) and the receivers skip the lookup. Options: `mcopt.shade.colorShadows=false` on
   balanced (-0.18 near glass), or fold the tint draw into the cascade-0 pass / a smaller map (M4).
2. Rain 0.56 vs 0.50: within the ±0.05-0.1 session noise, in a worst-case view (37 % puddles; 31 % on average). Further
   options, each with a small look cost, for Gael to choose: raise the SSR gate to F x P 0.06 (puddles within ~3 blocks of
   the feet lose a 5 % reflection, ~-0.02), ripples fade out nearer (0.02-0.045 blocks/pixel: no rings beyond ~10 blocks,
   ~-0.03), 8 SSR steps on balanced (thin things like torches can be missed in the reflection, ~-0.05).
3. Not done: the moving-view video (`wxmove`, item 5 of the 21:55 list) and a DH re-run after this round (wx18 DH sanity
   was clean; this round changed only weather shaders and `ShadowPass`'s tint condition).

## What it does (in game)

| Effect | How |
|---|---|
| **Wet surfaces** | While it rains where rain falls (the camera's biome: rain, not snow, not deserts), `wetness` soaks in (rise τ 14 s) and dries slowly (τ 75 s). Surfaces under open sky (sky light 15; 14 at an overhang's edge gets a little) darken (porous look: albedo^(1+0.65ω)) and get a water film: Fresnel (f0 0.02, roughness-aware) reflection of the sky, the sun's GGX sheen. Walls get 55 %, undersides none, foliage 70 %, crossed plants 45 %. Vegetation (green albedo) holds less of a film than stone, wood and paths. |
| **Puddles** | `puddles` follow wetness with a lag (rise τ 10 s once the ground is wet, dry τ 110 s). Only on open, up-facing, non-foliage surfaces. Procedural world-space mask (value noise: 8/4/2-block cells on a 32-block swell, ~31 % of open ground at full), **baked once** into a 256-block tile (`ShadeResources` 4, RG16F 1024², 4 MB; the snow drifts in its green channel) instead of 16-24 hashes per pixel, a darker wet rim. Every lattice repeats every 256 blocks (invisible: the ground is never seen that far at once). In a puddle: albedo ×0.7, roughness 0.03, water Fresnel, **reflections**: screen-space from **last frame's image**, marched only where the water film's Fresnel makes them visible (F·P > 0.035, a ramp to 0.07: grazing views; straight down a puddle reflects 2 % and the sky reflection stands in) (the TAA history and its depth: the opaque pass has no copy of this frame), sky elsewhere (the rendered sky from the history where it is on screen, the atmosphere LUT beyond). |
| **Ripples** | Raindrop rings (two staggered 0.7-block grids, a drop every 0.45-0.85 s per cell; one grid with drops every 0.33-0.61 s on performance/balanced, rings at 0.42 blocks/s, analytic slope) on puddles and on water under open sky (water.metal, after the wave normal), scaled by rain intensity, faded out where they would alias. |
| **Rain streaks** | Lit from the sky in their own view direction (never darker than the sky behind), a forward-scattering sun glow, torch light from vanilla's lightmap, the lightning flash; mostly transparent; the columns right in front of the eye fade out; leaned with the wind (vertex patch: 0.12-0.34 blocks per block, more in thunder, gusting). |
| **Lightning** | Bolts near the camera (≤ 256 blocks) light the scene from their direction (terrain under open sky + the sky, a flickering envelope from the bolt's seed, then a 0.12 s afterglow); the bolt itself is written as bright HDR (bloom). The game's "Hide Lightning Flashes" turns the light off. |
| **Rainbow** (2026-12) | After rain, with the sun out and low (`weather.Rainbow`, pure maths; `ShadeLook.user6`). The shower's memory fills over 40 s of rain (where rain falls) and empties over 300 s after the last drop; the bow shows while it lasts, once the rain's cloud deck opens (coverage back under 0.98; at once with vanilla's clouds), with the sun above the horizon and under 46..54 degrees: on the default tilted sun path, from sunrise to about 09:00 (gone by 10:00) and from about 14:00 (whole from 15:00) to sunset. With the coherent weather: 0.2 / 0.6 / 1.0 / 0.9 / 0.35 of it at 45 / 75 / 120 / 180 / 240 s after the rain. It keeps the place it formed at (`user6.yz`: the sun it formed under, along the sun's path): a real bow stands opposite the sun, but a Minecraft day lasts twenty minutes, its sun moves 0.3 degrees a second, and a bow that followed it rose or sank by 18 degrees a minute. A bow that forms under a sun more than 27 degrees up its path stands as if under that one, its top 19 degrees up, not the low arc a high sun leaves of it. `mcopt.shade.rainbowFollow=true`: it follows the sun as a real one does. The sky draws it over its clouds (`shadeRainbow`, shade_m2.metal, laid in last by sky.fs.metal): rain hangs under the clouds, between the eye and them. Primary bow at 42 degrees from the point opposite the sun, secondary at 52 (0.2x, colours reversed), lit by the sun's light at the ground (red at sunset), with a pale veil inside the primary, rosy under the violet (0.12 of the bow's own light). The drops are a curtain of rain as well: grey with the sky's light (0.15 of `ambientSky`, half its colour), it takes up to 0.46 of what lies behind it low over the horizon opposite the sun (0.6 x the height's 0.76; whole from 9 degrees up: it rises out of the horizon's haze, into which the far land fades; reaching down to the land, the fogged far land stood out white against it), less higher up and to the sides: the darker ground a bow stands out against. The shower has moved off: its near edge is `mcopt.shade.rainbowNear` blocks away (60; the far one 3x), and where the clouds' base is nearer along a ray the eye reaches no drop under them, so the bow fades toward its top with the eye close under the clouds (none in or over them). (History: the final pass first added the bow over the sky, every cloud and distant land; then the sky drew it behind every cloud, where a clouded sky hid it; then behind the near clouds only, which still covered its top.) Without a bow the sky runs what it ran before, behind one uniform branch (0.01 ms or less). While one shows, the sky pixels within 80 degrees of the point opposite the sun pay the curtain and those inside the bow its light: about 0.2 ms at 3024x1964 if every pixel were such a sky, twice the ring alone as it was behind the clouds (fragbench, M1 Max: 0.17..0.19 with the GPU clocked up as a running game has it, 0.43 on its idle clock). In game (2026-12-04, M1 Max, cumulus layer at 380..530): the whole bow over a 0.69-covered evening sky, its clouds greyed by the curtain, and over a clearing morning one; with the clock running (the rain over at 15:00) the bow kept its place from 35 s to 150 s after the rain, the series' end at sunset, while one that followed the sun grew from a sliver on the horizon to a tall arc between 35 and 130 s. `mcopt.shade.user.rainbow` (menu, 0..200 %, 0 = none) scales the bow's light and the curtain together, the curtain up to 0.9 (150 %): with the light alone the range past 100 % hardly showed, the tone curve takes most of it back (the red band's display levels over the same sky +13 % / +23 % at 150 / 200 %; +19 % / +37 % with the curtain following, one evening sky in game). Gain 0.15 and curtain 0.6 are 75 % of the first tuning (0.20 / 0.8), which read as too strong next to the sky in game. `mcopt.shade.rainbow` (0..1) forces it for shots (it follows the sun then). The sky LUT and the reflection dome don't carry it: a reflection shows it only where it takes the rendered sky from the screen. **Rainbow colours and distant terrain (2026-12).** `mcopt.shade.rainbowColours` (live, default 1, 0 = legacy) overlaps compact red, green, blue and violet-side responses across the same two arcs. The legacy outer red added almost pure red over a blue sky and read pink after the display curve. The first trial trimmed the blue excess and softened the inner veil. It read peach in game, with a pink fringe where the trim faded. The final profile adds a narrow red lift, reduces green overlap at the crest and keeps more of the blue trim through the outer fade. The bow gain is 0.15. Through the CPU tone curve on a sky matched to the crop, the red crest at `t = 0.88` moves from `(191, 172, 162)` in the first trial to `(195, 163, 159)`, with peak luma above the curtain essentially equal. `mcopt.shade.rainbowLand` (live, default 1, 0 = sky only, capped at 2) adds ring light to native opaque and cutout terrain and shaded opaque Distant Horizons terrain through the air fog before exposure and the foreground cloud composite. The sky keeps the curtain and veil. The land contribution is zero through 96 blocks and fades in through 192, limited by the ray’s overlap with the shower from `rainbowNear` to three times that distance and by the cloud base. At full reach, land strength 1 uses 0.55 of the sky ring gain, as in the in-game trial. Both settings use the former `ShadeLook.sunArt` slot at byte 272. In game (2026-12-05, M1 Max, 2560x1440, a forced bow at 10500 from the hilltop and the lake, clouds frozen, the keys switched live in one run): the legacy top read pink, the first trial peach, the final profile salmon-red, the bands smooth; with the land on, the bow's feet stand in front of the far hill and the far shore's forest, livelier there than over the sky (the owner kept strength 1). Not yet looked at: the bow across a ridgeline while walking toward it, and with the eye close under the clouds. |
| **Dark nights** (2026-12) | Every night's exposure sits pinned at `ShadeSky.EXPOSURE_MAX` with the meter's +0.6 EV on top, so whatever took light away from there on landed on the picture whole and the land read black for as long as it lasted: a rainy night (85 % of the moonlight gone, the closed deck's shadow, the overcast's -0.7 EV), the minute after the rain while its deck still covers the moon, and every dusk and dawn (the meter's twilight allowance of 1.75 EV is gone with the sun 10 degrees under the horizon, when the moon's light has barely come in). Measured in game, the ground close by (mean of 255, black = 16; a clear midnight is 27 at the full moon and 19 at the new): dusk 18.5 at the full moon (t13500), the 45 s after a thunderstorm 17.2 to 18.0, a storm 16.0 to 16.4. Under the open sky the eye now keeps adapting (`ShadeLook.darkNightEv`, CPU only, at most 3 stops) until the ground's own light reaches a level: without rain 0.8 of the same night's clear midnight and at least the rain's level, so a night is about as bright from dusk to dawn and under its clouds as its moon makes it; in rain `DARK_STORM`, 0.052 exposed (x1.2 in thunder), whatever the moon. The ground's light is the frame's graded light under the clouds' shadow (`ShadeFrame.cloudShade`, from `ShadeClouds.groundShade`), the sky's ambient and the game's Brightness; what the meter itself may add counts, so the twilight it still covers gets no lift. In game at the full moon: dusk 31 / 29 / 26 / 26 / 25 / 27 at t12500 / 13000 / 13500 / 14200 / 15500 / 18000; after a thunderstorm 20 for the first 30 s, 21 at 45 to 60 s, 25 at 90 s, 27 from 2 minutes (the ground is still wet and darker for it); the storm itself 24 (picture mean: rain 40, thunder 36). The new moon's night stays as dark as it is (19): 18.6 at dusk instead of 16.5, 17.2 to 19.5 after a storm instead of 16.2 to 17.6, a storm 21 (picture mean: rain 28, thunder 26; brighter than its clear night, deliberately: nothing else shows in a storm). Nothing by day, in the twilight, at a clear midnight, in a cave or outside the overworld (lightingcheck `Fixtures` holds them at four moon phases and every sun angle, and that the rain's ground only darkens from sunset into the night). The lift does not amplify a lightning flash (`pack` takes it out of the flash's strength). `mcopt.shade.user.darkAdapt` (live, "Night adaptation" on the lighting page, 0 to 200 %): the levels' multiplier, 0 = as dark as before. With it, the haze's glow around the moon follows the visible disc and goes out in the rain (`shadeMoonGlow`, mirrored by `ShadeSky.Sky.moonGlow`): the rain's haze (mie x4.3) left a white patch on the horizon under the closed deck, at the new moon too. |
| **Moon on wet ground** (2026-12) | By night the highlight of wet ground and puddles stood for the moon's mirror image with the sun's numbers: a plateau of 60 x the light, which is 1.5 x the sun's disc (40 x its light) but about 20 x the full moon's (disc about 0.19, light 0.2 / pi: the moon's disc is dim next to its light), as wide as the full disc whatever the phase (the light keeps 35 % at the new moon) and seen through the clouds in front of a low moon: a white capsule on every puddle and soaked stretch, under a thin crescent too. With `mcopt.shade.wetMoon` (3; 0 = as before; `ShadeFrame.sunDirView.w`) the plateau stops at that many times the moonlight (3 is about the full disc's own radiance), the highlight follows the disc's brightness and the clouds in front of it as the water's glint does (`shadeGlintDisc`, `shadeGlintClouds`), and standing water mirrors the disc itself, phase included (`shadeWxMoon`, added to the LUT's sky where the mirror ray leaves the screen; on screen the history's sky has it already), fading in with the moonlight. The day's highlight takes the same code path as before. Measured in one run per scene (M1 Max, 2.0.2-alpha + this, 2706x1440, clouds frozen, wetness forced, the key switched live between 0 and 3; luma max / p98 in a 340 x 260 px crop around the mirror point, before -> after): soaked grass, day-5 crescent 146 / 128 -> 46 / 24 (the same four numbers when repeated in the run), full moon 190 / 175 -> 62 / 55; a stone platform's puddle, crescent 186 / 118 -> 97 / 35 (what is left is the mirrored crescent), full moon 218 / 167 -> 138 / 116 (the mirrored disc); its soaked stone off the puddles, full moon 224 / 219 -> 102 / 97. By day nothing moves: the puddle 153 / 131 in four shots (0, 3, 0, 3), the soaked grass 214 / 209 in three. GPU: 14.30 -> 14.32 ms busy per frame, the means of four alternated 12 s phases each on the soaked hilltop under the full moon, DRS off (the pairs: +0.05, +0.04, +0.01, -0.02, in a run that drifts up by 0.14 from its first phase to its seventh: not measurable). Tried: the water's two factors alone leave the patch (crescent 108 / 91, full moon 192 / 177); the disc on every film smooth enough to show the sky, not only standing water, drew a sharp moon on soaked grass (`mcopt.shade.debug=8` shows no puddle there), which blurs it in life; the lobe scaled down instead of capped (x 0.05 to 0.2) gives a tighter halo and dims every film's sheen with it. |
| **Snow cover** | Where it snows at the camera, top faces under open sky (leaves included) get patchy snow (τ 30 s up, 240 s down). |
| **Snow glow** (`mcopt.shade.snowGlow`, 2026-12) | The cover's own scattering (`shadeSnowGlow`, shade_m2.metal; `ShadeLook.lookExtra.x`, 1 = as released). The cover was lit by `shadeLit2`'s plain N.L, which falls to nothing as the sun grazes it: snowfields went grey-brown into the sunset instead of staying white to the horizon. Two terms, both of them light only the cover's scattering can supply: a 0.35 Lambert wrap of the terminator (`saturate((N.L + 0.35) / 1.35) - saturate(N.L)`), and the light that crosses the cover from behind (a drift's far side, a dune's crest against a low sun), which is the only part that takes the grains' hue (0.40, 0.70, 1.00 mixed in by the through-light, so snow against a low sun is blue where a tint on the diffuse would have moved every field's white balance all day). Scaled by the cover, the key light's visibility and the same sky gate as `shadeLit2`'s sun term (one `shadeSunGate`, shared so the two can't drift). Where the weather module isn't compiled in, the cover is 0 and the term costs one compare. |
| **Snow glow, checked** | Offline: `metal:build`, `validate.sh` (`validate: ALL OK`), `own/check.sh`, `lightingcheck/run.sh` (all `OK`: the `shadeSunGate` extraction leaves `shadeLit2`'s and `shadeLit2Direct`'s gate byte-identical), `lang/check.py` (1034 texts, 0 problems); the new `lookExtra` lane at byte 1328 measured with a probe kernel against the real `shade_look.metal` in all four variants. **Not measured in game**: its look or its cost. Next: one run of `-Dmcbench.variantShots` with `mcopt.shade.snowGlow` 0 | 1 on a snowfall shot and on a snowy sunset, and the same for a snowy plain at noon where the wrap should be invisible. |
| **Coloured shadows** | The shadow pass draws Sodium's translucent terrain (stained glass and panes, ice, slime, honey, water) of the **near cascade** into a tint map (RGBA16F, 1024² default, 2048² on ultra): rgb = the light they let through (MIN blend), a = the light depth of the one nearest the light (MAX blend). Receivers more than a quarter block below it take the tint on their direct light. Water casters let through ~2 blocks of the biome water's absorption (deeper floors stay bluish-green). |
| **Water caustics** | Not in the shadow pass: M2's water module already draws physically based caustics (the refracted sun's inverse Jacobian) on the bottom seen through the surface (`mcopt.shade.caustics`, water.metal). A tint-map pattern was tried (2026-10-07) and dropped because it would double them. |

## Rainbow after rain · #131

The Rainbow row above describes the default picture. The three controls beside Rainbow in Weather are live
percentages. The table gives the property values.

| Property | Default | Suggested | Menu |
|---|---:|---:|---|
| `mcopt.shade.rainbow.secondChance` | 1 | 0.4 | Double rainbow |
| `mcopt.shade.rainbow.feet` | 0 | 0.8 | Rainbow fade |
| `mcopt.shade.rainbow.shadows` | 0 | 0.4 | Rainbow shadows |

At byte 272, `ShadeLook.rainbow.x` still packs an exact integer. Bit 0 selects the colour profile, bits 1–9
hold the secondary loss in 511 steps and bits 10–16 and 17–23 hold the two dimming amounts in whole percent.
The largest word is 13,210,623. With defaults the word is still 0 or 1. No uniform grew or gained a binding.

### Secondary bow

At 100% the original reversed secondary always has 0.2 of the primary's gain. At 0% it disappears. In between,
two separate 24-bit parts of one SplitMix64 draw decide whether it appears and how bright it is. A hit gives
50–100% of the old gain times the square of the primary strength before the menu multiplier. The chance slider
retests the same draw. `mcopt.shade.rainbow.seed` (development, default −1) accepts a non-negative integer to
repeat a draw for shots.

`ShadeFrameUpdater` passes the current global rain level (`getRainLevel(1f)`) and absolute world clock
(`getDefaultClockTime()`) into `Rainbow.step`. The first decrease in global rain records the world hour
(`floor(ticks / 1000)`, including whole days). Rising rain arms the next clearing. Local rain and cloud cover
still decide when the bow forms. Placement uses the recorded hour and holds the draw through the fade, even if
a clock jump moves the arc. Without an observed clearing, placement uses its own world hour. A late join or a
reset can lose the shower altogether. An early local break, joining during the rain ramp or clock skew at an
hour boundary can give different draws. Clearings in the same hour repeat the draw.

At 40%, `RainbowCheck` found 4,071 hits in 10,000 showers at t10500 on successive days. On hits the mean
secondary gain was 15.00% of the primary at full strength, 3.75% at half and 0.94% at a quarter. The multiplier
held for 300 one-second updates per shower. In 2,000 paired simulations at 24 and 120 fps, with 60 and 32 s
of rain and local breaks 12 and 72 s after clearing began, all 2,000 results agreed. With two ticks of skew,
1,997 agreed including brightness and 1,998 agreed on presence. These tests compare the draw at equal primary
strength. Actual visibility still depends on local conditions.

### Fade near the horizon

At 100%, `smoothstep(-0.03, 0.16, dir.y)` takes the light from zero about 1.7° below the horizon to full
just over 9° above it. Both bows, the red correction and the veil follow this curve. The grey curtain has
its own falloff. Over native and Distant Horizons terrain the ring follows the same curve and nothing else: an
aerial blend to the middle of the shower cost too much there (see the GPU time below). The 96–192 block distance
ramp stays. **Limit** — the fade follows
elevation. Above about 9° a bow in front of a tall, nearby mountain face can still lie on it at full strength.

In the earlier shore test, a full fade nearly erased the foot below the horizon. At 80% enough remained to
follow the arc over land. Mean display luma added above the curtain along the primary's green band follows.

| Elevation | 12° | 10° | 8° | 6° | 4° | 2° | 0° | −2° |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Shore, default | 31.23 | 30.98 | 24.40 | 25.63 | 23.26 | 22.76 | 21.10 | 24.20 |
| Shore, fade 0.8 | 31.27 | 30.98 | 23.96 | 21.41 | 15.25 | 10.22 | 5.87 | 5.61 |

### Cloud shadows

The shadow slider controls how much light a fully shadowed drop loses. `shadeRainbowSun` mixes 1 with the
mean sunlight at the midpoints of three equal sections of the visible shower (normally 80, 120 and 160
blocks). The result multiplies the rings, colour correction and veil. The ambient curtain stays. At zero,
without a map or with cloud shadows off, the factor is 1. Only the sky's bow is dimmed: the ring over land
keeps its light, because the taps cost too much in the terrain shaders (see the GPU time below). At the
recommended 40% the difference is a fifth of a faint ring, and at the poses above it was not visible.

`CloudParams` projects each drop along the light onto the cloud layer. The horizontal offset is the height
to the reference plane times `light.xz / max(light.y, 0.05)`. `shadeCloudRay` computes the map coordinates
along the view ray once and `shadeCloudShadowRay` samples them at the three distances. This accounts for a
low sun shining under a cloud edge. The map's own strength (0.8 here), low-sun, map-edge and height fades
still apply. A gap narrower than the sample spacing can be missed.

### Measurements

Apple M1 Max, balanced, 2560×1440, fixed scale 0.8, HDR, 8 chunks, Distant Horizons 3.3.4. Each comparison
switched live settings in one launch at fixed exposure with clouds held still.

| Pose | Time | x, y, z, yaw, pitch |
|---|---:|---|
| Hill | 10500 | 1494.797, 110, −1327.633, −100, −13 |
| Shore | 1500 | 1795, 74, −1365, 107, −8 |
| River | 10500 | 1433.564, 77, −1183.948, −104, −8 |

A temporary comparison build could select the original bow functions from `2f46cbc7` or keep just the grey
curtain. At 75% coverage, across both rings in all three views, mean luma differed from the
original by less than 0.015 levels with defaults, unset or explicit. Repeating the original shifted it
by up to 0.027. The 95th percentile absolute channel difference was one level in every case.

For each coverage a separate launch fixed `mcopt.shade.clouds.coverage`. Stills used the bow override with
`1 − smoothstep(0.70, 0.98, coverage)`, the coverage fade for a full shower memory, low sun and no remaining
local rain. Foot fade was off. Measured light is mean added display luma (0–255) over the matching curtain-only
frame, across the primary ring (about 39.6–42.8° radius, elevation above −3°). Off averages two controls.
Each percentage compares the three-pose mean to off within the same launch.

| Coverage | Bow gain | Off | Shadows 40% | Shadows 60% | Shadows 100% |
|---|---:|---:|---:|---:|---:|
| 75% | 0.916 | 14.303 | 11.659 (82%) | 10.094 (71%) | 6.447 (45%) |
| 85% | 0.447 | 7.044 | 5.482 (78%) | 4.577 (65%) | 2.606 (37%) |
| 95% | 0.032 | 0.447 | 0.347 (78%) | 0.284 (63%) | 0.147 (33%) |

**40%** kept a continuous arc at 75% and 85% coverage. At 85% the green band at the shore, 2–8° above
the horizon, kept 76% on one side and 95% on the other. At the hill, 40% kept 73% of the primary, 60%
kept 57% and full shadows left only 24%, a few faint patches. At 95% coverage **no setting gave a clear bow**.
Even with shadows off the mean signal was under half a display level. Forcing full brightness at the same
coverages, 40% shadows retained 82%, 80% and 79%. Keep the projected lookup. The early fade at 95% comes
from the weather curve, which stays unchanged.

### GPU time

The cost of a bow is measured as the difference between phases with a bow and phases with none
(`mcopt.shade.rainbow=0`) in one launch: shore pose above, 0.60 coverage, clouds frozen, exposure fixed, VSync off,
unlimited frame rate, phases of 6 s in the order bow / none / bow / none / land0 / bow / none / land0, where land0 is
`mcopt.shade.rainbowLand=0` (the sky's bow only). One jar per launch, `gpuMsPerFrame`. Main's jar in its own launches
is the reference. Toggling a key inside the new jar can't see a cost that the new code adds with the key at 0, and
that is what happened first:

| Jar | Launches | bow − none, ms | land0 − none, ms |
|---|---:|---|---|
| main 2f46cbc7 | 6 | 0.71, 0.71, 0.73, 0.74, 0.73, 0.76 | 0.00 .. 0.02 |
| first version, defaults | 1 | 4.60 | 0.06 |
| first version without the shadow taps on land | 1 | 2.71 | 0.07 |
| first version without the land feet | 1 | 1.82 | 0.06 |
| first version without either | 1 | 0.71 | 0.05 |
| both in noinline helpers, defaults | 3 | 5.05 .. 5.15 (and 1.5 more with no bow) | 0.01 .. 0.06 |
| land feet = height × the fog's exponential | 3 | 1.02 .. 1.05 | 0.06 .. 0.07 |
| **final (land feet = height only), defaults** | 3 | **0.67, 0.70, 0.70** | 0.04 .. 0.06 |
| **final, all three at the recommended values** | 2 | **0.72, 0.72** | 0.08 |

The land's ring runs in a noinline function on every terrain pixel inside the bow beyond 96 blocks. Code compiled
into it costs time even where it never runs, because the function's registers rise (the shadow taps and the aerial
blend with its cave and haze terms). In helpers of their own it was worse, and the frame with no bow also got
slower. So the final land path has only the height fade, one smoothstep. The terrain shaders are unchanged from
main, and the cloud shadows act only in the sky, where the bow is drawn once per pixel of sky. With the defaults
and with the recommended values a bow costs what it costs on main, within 0.05 ms. With no bow every frame
matched main (10.4–10.6 ms in all launches).

Repeated on main 58f447ac with #132 (its DH grass fix; without it every frame at this pose was about 6 ms slower,
which hid this measurement), three launches each, alternated: a bow costs 0.77 / 0.78 / 0.78 ms on main, 0.86 / 0.85 /
0.84 ms with this change at the defaults and 0.82 / 0.84 / 0.81 ms at the suggested values (medians 0.78, 0.85,
0.82). With no bow the frame matched main (10.8–11.0 ms).

The shots of the three poses at the recommended values, the first version against the final one in separate
launches, gave the same added light along the bow (mean within 0.05 levels; the per-pixel difference was the
size of the difference between two shots of one launch).

## Flags (system properties or config/mcopt.properties; read once at startup)

| Flag | Default | |
|---|---|---|
| `mcopt.shade.weather` | true | the module |
| `mcopt.shade.puddles` | true | puddles |
| `mcopt.shade.puddleSsr` | preset (off for performance) | puddle reflections from last frame's image (needs TAA: `mcopt.shade.taa`) |
| `mcopt.shade.puddleQuad` | true (false on ultra) | the 2x2 quad shares one reflection ray, each lane marching a quarter |
| `mcopt.shade.puddleSteps` | quad 12 / 12 / 20 / 24 (per pixel 8 / 10 / 14 / 20) | march steps per ray (+3 bisection) |
| `mcopt.shade.puddleDist` | 64 | max reflection ray length (blocks) |
| `mcopt.shade.ripples` | true | raindrop rings on puddles and water |
| `mcopt.shade.rippleLayers` | 1 (performance, balanced) / 2 | raindrop grids |
| `mcopt.shade.weatherLite` | true on performance/balanced, false on quality/ultra | budget gates that keep the look: no sun highlight on wet surfaces in heavy rain (rain 0.5-0.8 fade; the sun is at <= 32 % there), raindrop rings only where the puddle mirror shows them (flat Fresnel x puddle >= 0.02-0.035), rain streaks lit by the sky's mean light (no sky-view LUT per streak fragment), coloured shadows fade out in heavy rain (rain 0.5-0.8) and the tint pass is skipped above 0.8, wet films off the puddles see the overcast sky's mean light in heavy rain (no LUT lookup; fades in over rain 0.6-0.8), puddle reflections marched from F x P 0.05 (ramp to 0.09) instead of 0.035 (to 0.07): puddles within ~4.5 blocks of the feet (they reflect 2-5 %) keep the sky reflection alone. **The mirror at grazing views is untouched** |
| `mcopt.shade.snowCover` | true | snow on top faces while it snows |
| `mcopt.shade.rainSlant` | true | rain leans with the wind |
| `mcopt.shade.lightning` | true | flash light + HDR bolt |
| `mcopt.shade.colorShadows` / `.colorShadowRes` | true / 1024 (2048 ultra) | coloured shadows |
| `mcopt.shade.weatherTime` | 1 | time scale of wetting and drying (the bench uses 10) |
| `mcopt.shade.wetness`, `mcopt.shade.snowAmount` | -1 | force wetness+puddles / snow cover (look development) |
| `mcopt.shade.wetMoon` (read every frame) | 3 | where the moon's highlight on wet ground stops, in times its light (the day's stops at 60), with the disc's phase and the clouds in front of it, and puddles mirroring the disc; 0 = the highlight of before |
| `mcopt.shade.flashLight` | 5 | the flash's light (radiance on a white surface, before exposure) |
| `mcopt.shade.debug=8` | | debug view: red = wetness, green = puddles, blue = snow |
| `mcopt.shade.dev` bits (read every frame) | 0 | pricing: the weatherLite gates one by one where weatherLite is off (32 sun gate, 64 ripple gate, 128 lite rain streaks, 256 coloured shadows fade in heavy rain, 512 films' mean sky in heavy rain, 131072 SSR gate from F x P 0.05; with weatherLite they are always on), 1024 no puddle SSR, 2048 no ripples, 4096 dry terrain, 8192 M2 rain shading, 16384 no coloured shadows (tint pass and lookup), 32768 per-pixel noise instead of the baked tile, 65536 puddle SSR without the Fresnel gate |

## Integration (what changed outside the new files)

New files: `metal/src/main/resources/mcopt/shade/weather_surface.metal` (receiver side: wet layer, puddles, ripples,
history SSR, flash, shadow tint), `metal/src/main/java/mcopt/metal/shade/weather/ShadeWeather.java` (flags, CPU state,
ShadeLook packing, MSL prelude; no game types), `WeatherFrame.java` (game-typed per-frame update: precipitation at the
camera, lightning bolts).

| Where | Change |
|---|---|
| `shade_look.metal` | `ShadeLook.wet` (x wetness, y puddles, z snow, w rain intensity), `wind` (xy dir, z slant, w snowfall at the camera), `flash` (xyz dir, w light) now documented and written; `ssr.y` = 1 when `ShadeResources.prevDepth` is valid, `ssr.z` = 1 when the noise tile is baked, `ssr.w` = 1 when the tint map has casters and **608 `tintRect`** (was `heldLight`, reserved and unused by every branch) = their rectangle in the near cascade's light clip space, both written **after the shadow pass, the same frame** (`ShadeBindings.setShadowTint`; `ShadeWeather.pack` writes "none" first). `ShadeResources` entries **4 = `weatherNoise`** (baked puddle/snow tile), **5 = `prevDepth`** (TAA history linear view depth, R16F, output size) and **6 = `shadowTint`** (were `reserved4/5/6`). Entry 7 stays free. **Merge note:** m3-lights took none of these (its data is `buffer(24)` / `texture(23-25)`, BASE.md 8.3), so 4-6 stay weather's; with clouds' 12-14 the struct has 16 entries. If a later module needs slot 4, move the weather noise (it is only read through `sr.weatherNoise`). |
| `ShadeLook.pack` | calls `ShadeWeather.pack(b)` at the end (zeros when the module is off). |
| `ShadeFrameUpdater.update` | `WeatherFrame.update(...)` after `LOOK.update`, before packing; `ShadeWeather.bakeNoise(enc)` (once, HDR only) after the water bake; the `mcopt.shade.log` line gets the weather state. |
| `ShadePost.beginWorld` | publishes `ShadeResources.prevDepth` (5) = `taa.historyDepth()` when the history is valid, and `ShadeBindings.setPrevDepthValid` (`ssr.y`). General infrastructure: any pass can march last frame's image with it. |
| `ShadeMsl.terrain` | `ShadeWeather.prelude()` (defines + weather_surface.metal) in front of every terrain **fragment**, before the water module's prelude. |
| `ShadeMsl.weather` / `weatherVertex` / `lightning` | the weather fragment calls `shadeWeather3` (gets `[[position]]` and the sky LUT); the weather vertex stage is patched to lean the rain (`shadeRainSlant`); `minecraft:pipeline/lightning` is registered (bolt ×30-40 in HDR). |
| `sodium_terrain.fs.metal` (PolyForm) | `constant ShadeResources& sr [[buffer(19)]]` is now declared for HDR variants with the water **or** weather module; in the non-water branch: `shadeWetSurface` → wet albedo → `shadeLit2` → emissive → coloured-shadow delta (`shadeShadowTintDelta`) → flash (`shadeWxFlash`) → `shadeWetShade`; debug 8. |
| `water.metal` | ripples added to the top-face wave normal in `shadeWaterAbove` (`#if SHADE_WEATHER && SHADE_RIPPLES`). |
| `sky.fs.metal` | the flash lights the sky (`sl.flash`). |
| `weather.metal` | `shadeWeather3`, `shadeRainSlant` (M2's `shadeWeather` kept for the module off). |
| `shadow.metal`, `mcshadow.m`, `ShadowNative`, `ShadowCasters`, `ShadowPass` | coloured shadows: `shadow_tint_vs/fs`, `mc_shadow_tint_init/texture/render`; `ShadowCasters.KIND_TRANSLUCENT` lists (near cascade only); `ShadowPass` draws them after cascade 0, publishes the map as ShadeResources 6 and, via `publishTint`, ssr.w + `tintRect` (the listed sections' boxes through cascade 0's matrix): receivers outside the rectangle skip the lookup. With the water module on, the tint pass leaves water out (`ShadowTintParams.mode.x`, 48 B) and `ShadowCasters` skips sections whose palette has no translucent block model (`LevelChunkSection.maybeHas`, `BakedQuad.FLAG_TRANSLUCENT`: plain water draws nothing). |
| `ShadeBindings` | `setPrevDepthValid` (ssr.y), `setShadowTint` (ssr.w, tintRect): both write this frame's ShadeLook slot after the pack. |
| `ShadeLook.flash` (768) | **shared with m3-skydims** (`ShadeDims.pack` writes the End's flashes there, same meaning: xyz toward the flash, w its light). Order after the merge: `LOOK.pack` (ends with `ShadeWeather.pack`, which writes the lightning flash or 0) **then** `ShadeDims.pack` (overwrites it only while the Nether/End are lit): keep that order and both work. In the End the terrain's `shadeWxFlash` is gated by sky light (0 there) and `sky.fs.metal`'s weather flash term reads the same field. |
| dev bits | weather uses `mcopt.shade.dev` 32, 64, 128, 256, 512, 131072 (weatherLite gates), 1024-65536 (prices); M2 uses 1-16; no other M3 branch defines dev bits (checked m3, m3-lights, m3-clouds, m3-skydims 22:50). |
| `ShadowPass` (tint) | the tint pass is skipped while `ShadeWeather.tintHidden()` (weatherLite and rain >= 0.8). |
| `ShadeMsl.weather` | with weatherLite the HDR weather fragment gets `#define SHADE_WX_LITE` after `#define SHADE_WEATHER` (the terrain gets it from `ShadeWeather.prelude`). |
| `ShadeLook.java` | `HELD_LIGHT` (608) renamed `TINT_RECT` (m3's `shade_dynlight.metal` comment still names heldLight as reserved: update it at the merge). |
| `WaterFrame.rects` | the water sprites' atlas rectangles (for the tint pass). |
| `tools/shade` | `ShadeMslDump` writes the weather vertex, HDR weather and lightning variants (with `MCOPT_GEN_DIR`); `validate.sh` compiles them. The terrain variants include the weather prelude automatically. |

**For other M3 modules:** `shadeShadowTintDelta` duplicates `shadeLit2`'s direct-light term (wrap, gate); if the lighting
module changes that term, change it there too (or make `shadeLit2` take a tinted shadow). `shadeWxFlash` is an additive
light like a dynamic light; the dynamic-lights module can treat a flash as one more directional light instead. The puddle
SSR reads `ShadeResources.prevScene`/`prevDepth`: any module may use them (TAA on; `ssr.x`/`ssr.y` say when valid).

## Bench (mcbench `WeatherShots`, `-Dmcbench.weather=true|perf,rain,sunset,night,water,storm,glass,caustics`)

See `work/HARNESS.md` (8f). Typical look-dev run:
`mcbench-run --instance "mcopt DEV" --mods <jar> --mods <sodium> --jvm "-Dmcopt.shade=true -Dmcopt.shade.weatherTime=10
-Dmcbench.weather=true -Dmcbench.standardShots=false" --scenes all --seconds 15`.

## Results

All numbers: GPU ms per frame (mcopt `gpuTimes`, the union of the frame's command buffers on the GPU timeline), the mcbench
weather ground pose (2.6 blocks above a grassy plain with a 7x7 torch grid, panning +-25 degrees for 10 s), preset
**balanced** (TAAU 0.80, DRS off), 3024x1964 fullscreen, M4 on **AC power**. Each run prices every part **inside one
session** with the `mcopt.shade.dev` bits (`-Dmcbench.weather=price`): a phase with the part switched off, compared with
`wxrain` / `wxdry` of the same session (drift check: `wxrain2` at the end). cpu-load.txt stayed at 90-290 % during the
perf phases of every run listed (clean; the >350 % samples are the world loading before them). Provisional: clean final
numbers come after the M3 integration.

### Budget round: weatherLite (2026-10-07 22:45-23:15, the final balanced prices)

Same pose and phases as below (`-Dmcbench.weather=price,glass,...`, 10 s pans, glass roof in range, balanced, TAAU 0.80).
Prices are in-session differences against the mean of `wxrain` and `wxrain2` (wx19: drift-adjusted linearly, its drift was
+0.12 ms; wx20 and wx21 drifted -0.01 and +0.004 ms). Script: `work/notes/m3-2026-10-07/weather/wxprice.py <run dir>`.

| | wx19 22:49 (2d55f33, battery) | wx20 22:59 (80c385e, battery) | **wx21 23:08 (2799c87, AC)** |
|---|---|---|---|
| gates on at balanced | none (candidates priced by dev bit) | sun, ripple, lite rain, rain tint | **all six** |
| **Rain, everything** (wxrain vs wxrain_dry) | 0.86 | 0.60 | **0.56** |
| puddle reflections (SSR, quad, 12 steps) | 0.15 | 0.22 | 0.16 |
| saved by the SSR Fresnel gate | 0.09 | 0.08 | 0.14 |
| raindrop ripples (1 grid) | 0.12 | 0.08 | 0.08 |
| lit, slanted rain streaks (vs M2 rain) | 0.11 | 0.06 | 0.06 |
| coloured shadows in rain | 0.20 | 0 (skipped in heavy rain) | 0 |
| candidate: sun gate (dev 32) | 0.10 | (on) | (on) |
| candidate: ripple gate (dev 64) | 0.03 | (on) | (on) |
| candidate: lite rain streaks (dev 128) | 0.11 | (on) | (on) |
| **Dry: coloured shadows** (wxdry, wxdry2 vs wxdry_notint) | 0.14 | 0.20 | 0.18 |
| saved by the baked noise | 0.83 | 0.77 | 0.74 |

Plain words: in heavy rain at balanced the weather now costs **~0.56 ms** (was ~0.8-0.9) in a view where 37 % of the ground
is puddle, and the puddles still mirror the sky, torches and grass. Where the savings came from: the sun's glint on wet
ground (the sun is behind the clouds in heavy rain: ~0.1 ms), the rain streaks' per-pixel sky lookup (~0.1 ms), the coloured
shadows (they fade out in heavy rain, where the sun they colour is at a third or less: ~0.2 ms near glass), the wet ground's
sky lookup in heavy rain and a slightly later start of the puddle reflection near the feet (~0.04 ms together), the ripple
gate (~0.03 ms). Quality/ultra keep all of it (their dev bits still price each gate).

### What each part costs (ms of GPU time per frame)

Method: each run prices every part **inside one session** with the `mcopt.shade.dev` bits (a 10 s phase with that part
off, against `wxrain`/`wxdry` of the same session). Two biases showed up and are corrected with **a run of the same phases
with the module off** (`wx14`, `mcopt.shade.weather=false`: the dev bits do nothing there, so any difference between its
phases is pure bias): (1) the first phase (`wxdry`) is ~0.17 ms slower than the second in every run, module on or off
(warm-up; in wx16 only 0.04 ms, so this correction is unreliable for the tint column: wx17's bracketed A/B/A later measured
the coloured shadows at **0.19 ms**, see below); (2) the GPU drifts up
0.0-0.3 ms through a session (wxrain2 - wxrain), more in some sessions than others. Corrected = in-session difference
minus the same difference in the module-off run.

| Part | wx7 15:00 pre-pause (raw) | wx10 18:32 (corrected) | wx11 18:55 (corrected) | wx13 19:15 final (corrected with wx14) | wx15 19:38 final (corrected with wx16) |
|---|---|---|---|---|---|
| Puddles in the view (ground pose) | ~49 % (old pattern) | ~22 % | ~37 % | ~37 % | ~37 % |
| **Dry**: coloured shadows (tint pass + lookup, glass roof in range) | | -0.01 | 0.01 | -0.01 | 0.17 (?) |
| **Rain, everything** (vs the dev-bit "all off") | 1.16 | 0.94 | 1.09 | 0.77 | 0.61 |
| puddle reflections (SSR) | 0.39 | 0.22 | 0.31 | 0.24 | 0.06 |
| saved by the Fresnel gate | | 0.12 | 0.13 | 0.18 | 0.27 |
| saved by the baked noise | | 0.72 | 0.72 | 0.82 | 0.90 |
| raindrop ripples | 0.12 | 0.10 | 0.25 (2 grids) | ~0 (1 grid; drift-noisy) | ~0 (1 grid; drift-noisy) |
| lit, slanted rain streaks | 0.05 | 0.21 | 0.20 | ~0 (drift-noisy) | ~0 (drift-noisy) |
| drift left after correction | 0.13 | -0.12 | -0.11 | +0.16 | +0.29 |

**The module as a whole, on vs off** (four launches alternating on/off/on/off, wx13 / wx14 / wx15 / wx16, all on AC,
cpu-load 90-290 % during the phases; the same 10 s pans; wx14 had no glass roof, the others did):

| | on (wx13, wx15) | off = M2.1 (wx14, wx16) | module cost |
|---|---|---|---|
| dry (wxdry) | 6.90, 7.02 | 6.76, 6.68 | **+0.24** (+0.14 / +0.33 pairwise) |
| rain (wxrain) | 8.27, 8.38 | 7.30, 7.53 | **+0.91** (+0.98 / +0.85 pairwise) |

**Cleanest single session: wx17** (19:57, a 10 s unrecorded warm-up first, drift wxrain2 - wxrain only +0.04 ms, cpu-load
100-180 % during the phases), raw in-session differences, ms:

| Part | wx17 |
|---|---|
| **Dry: coloured shadows** (glass roof in range), bracketed wxdry 6.696 / wxdry_notint 6.508 / wxdry2 6.709 | **0.19** |
| **Rain, everything** (wxrain 8.010 vs wxrain_dry 7.212) | **0.80** |
| puddle reflections (SSR, 12 steps, quad) | 0.16 |
| saved by the Fresnel gate | 0.11 |
| saved by the baked noise | 0.75 |
| raindrop ripples (1 grid) | 0.08 |
| lit, slanted rain streaks | 0.08 |
| the rest (wet darkening and film, sky reflection, sun sheen, puddle mask, coloured shadows ~0.19) | ~0.48 |

So with glass nearby the coloured shadows cost ~0.19 ms (the receivers' lookup runs on every sunlit pixel once any
translucent caster is in the near cascade); away from glass and water the lookup is skipped and only the empty tint pass
(a clear) remains.

Reading: numbers move by ±0.1 ms between sessions on this shared machine (five agents, builds, thermal state), so trust
the big items: the **baked noise saves ~0.75 ms**, the **Fresnel gate ~0.15 ms**, puddle **reflections cost ~0.25 ms**,
coloured shadows **~0.19 ms** whenever translucent casters (glass **or water**: before the 22:00 fix any water within 32
blocks turned the lookup on for every sunlit pixel) were in the near cascade, and **rain costs ~0.8-1.0 ms
over a dry frame with ~37 % of the ground in view under puddles** (less with fewer puddles: 0.8 in wx10 at ~22 %).

### Before / after this session (plain words)

- **The puddle pattern is now baked** into a small texture once, instead of being computed for every pixel every frame:
  that alone saves **~0.75-0.9 ms** in rain (0.75 in the cleanest session; the biggest single win).
- **Puddle reflections are only traced where you can actually see them** (looking across a puddle, not straight down
  into it): saves **~0.1-0.2 ms**, no visible change (where the trace is skipped the puddle reflects 2-4 % of the light).
- **Soaked grass and damp ground no longer look up the sky** they would blur away anyway; with no glass or water near,
  the terrain skips the coloured-shadow lookup.
- **Balanced** uses one raindrop grid (drops come faster, so about as many rings) and 12 reflection steps instead of 16;
  quality/ultra keep two grids and 20/24 steps.
- With all that, **rain at balanced costs ~0.9 ms more than M2.1** in this puddle-heavy view (37 % of the ground in view
  is puddle; before the pause it measured 1.16 ms over a dry frame with the old pattern). **Dry: 0.19 ms** with the
  glass roof in the coloured-shadow range (wx17's bracketed A/B/A; the on/off launches agree within their ±0.1 ms noise).
- **Update 23:15: the weatherLite gates bring rain at balanced to 0.56 ms (wx21; see "Budget round" above) with the
  mirror untouched; dry near glass stays ~0.18 ms.** The paragraph below is the state before that round.
- **Budget (bible §7: ~0.1 ms dry, <= 0.5 ms in rain at balanced): not met (before weatherLite).** Rain is 0.3-0.4 ms over (0.80 ms in the
  cleanest session, ~0.9 ms on/off); dry is 0.19 ms with glass or water in range (the lookup was skipped only without either; since 22:00 water no longer
  counts and the lookup is limited to the casters' rectangle: see the wx19 prices).
  What would close it, in order of size, for the integrator / Gael to choose: puddle reflections off on balanced
  (`mcopt.shade.puddleSsr=false`, the bible's plan for P/B: -0.1 to -0.3 ms, puddles then mirror only the sky),
  a deferred puddle pass at half resolution (new work, M4), coloured shadows only on quality+ (`mcopt.shade.colorShadows`,
  -0.19 ms near glass) or a light-space rectangle of the casters so only receivers under them do the lookup (small change, untested).
  Gael loves reflections, so this branch keeps them on at balanced.

### How it looks (screenshots in `work/release/M3-weather-screenshots/`)

- **Puddles** (`wx_wet_sunset`, `wx_rain_ground`): after the rain clears at sunset, puddles are clear mirrors of the grass,
  torches and sky; in the rain they read as grey sheets reflecting the overcast sky with rings, and torches reflect in
  them. No puddles under cover (they need sky light 15; one block of overhang stops them, its edge gets only a little
  wetness). The puddle edges are soft over ~0.3 blocks (no shimmer in the stills; the history-based reflection can lag one
  frame when turning fast).
- **Wet ground**: darker and glossy, not black (`wx_rain_ground`); grass holds less of a water film than stone and paths.
- **Rain streaks**: thin, lit by the sky behind them (white-grey against the overcast sky, not dark lines), leaning with
  the wind; at night they almost vanish except near torches (like real rain).
- **Lightning** (`wx_storm`): a bright HDR bolt that blooms and reflects in the water as a long streak.
- **Snow cover** (`wx12-snowlook`, forced full snow): white tops, plants and tall grass stay green, shadows and coloured
  light on the snow.
- **Coloured shadows** (`wx_glass_noon`, `wx_glass_evening`): six stained-glass colours cast evenly coloured light on the
  ground, also on snow.
- **Not ours, noticed**: vanilla's rain splash particles show as small saturated blue dots on the dark wet ground (particle
  pipeline, M3 base / entity lighting).

### Runs

| Run | Build | What |
|---|---|---|
| `20261007-150059-wx7-price` | fa09002 | pre-pause prices (analytic noise, no gate) |
| `20261007-181640-wx8-price-shots` | d7c5823 | baked noise + Fresnel gate; shots showed fewer puddles in view (the 256-block lattice moved the pattern) |
| `20261007-183259-wx10-price-shots` | fb42a8c | puddle threshold 0.575 (31 % of open ground at full) |
| `20261007-185602-wx11-price-shots` | 4d5c812 | swell seed with puddles in the bench view; tint flag; rough films skip the sky lookup |
| `20261007-190041-wx12-snowlook` | 4d5c812 | `-Dmcopt.shade.snowAmount=1`: snow cover look |
| `20261007-191550-wx13-price-shots` | ccaad51 | final balanced prices + all shots (session drift +0.29) |
| `20261007-192037-wx14-off-price` | ccaad51 | `mcopt.shade.weather=false`, same phases (bias of each phase position), no glass roof |
| `20261007-193854-wx15-price` | ccaad51 | final balanced prices again (price + glass, no shots) |
| `20261007-194245-wx16-off-price` | ccaad51 | `mcopt.shade.weather=false`, price + glass |
| `20261007-195738-wx17-price` | ccaad51 | warm-up + dry A/B/A bracket of the coloured shadows (mcbench 6a2531f); cleanest session |
| `20261007-201040-wx18-dh-sanity` | ccaad51 | DH sanity (mcopt DEV-DH + Distant Horizons 3.3.4): glass, rain, wet sunset shots render, no errors in the log |
| `20261007-224923-wx19-price-cand` | 2d55f33 | prices of the budget candidates (dev 32/64/128/224) + coloured shadows in rain (mcbench e5eac1b); glass, rain, snowfall shots; battery |
| `20261007-225903-wx20-price-lite` | 80c385e | weatherLite with 4 gates: rain 0.60; glass, rain, wet sunset shots; battery |
| `20261007-230849-wx21-price-lite2` | 2799c87 | weatherLite with all 6 gates: **rain 0.56**, dry tint 0.18; glass, rain, wet sunset, night rain shots (`lite_*`); AC |
