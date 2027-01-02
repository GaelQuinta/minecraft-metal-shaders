# Blood moon

An occasional night when the full moon turns red: its disc, the glow around it, the moonlight and with it everything
the moonlight reaches (the ground, the clouds, the water's glint, the night sky's own scattering). Issue #174, part 2.
The code is `ShadeBloodMoon.java`, three helpers in `shade_common.metal` (`shadeBloodMoon`, `shadeMoonTint`,
`shadeMoonDiscTint`) and the blood moon's disc in `shade_m2.metal` (`shadeBloodDisc`, `shadeMoonDiscColour`). Off by
default: `mcopt.shade.bloodMoon=off`, and then nothing is written and every colour is the constant it was.

## One value

There is one value, the strength (0 none .. 1 the moon fully turned), worked out once a frame in
`ShadeBloodMoon.update`. Everything else follows it:

| Where | What it takes |
|---|---|
| `ShadeSky.compute`, `ShadeSky.radiance` (the moonlight on the ground, the sky's light on faces, GI's sky) | `ShadeSky.moonTint` in place of `MOON_TINT`, `moonLight` in the moon's intensity (both written by `ShadeBloodMoon`) |
| `shadeSkyRadiance` (the sky LUT) | `shadeMoonTint(f)` in place of the constant `(0.85, 0.95, 1.25)` |
| the moon's disc (`shadeSkyRadiance2`) and its mirror image on wet ground (`weather_surface.metal`) | `shadeMoonDiscColour`: the plain disc (`shadeMoonDisc`), mixed toward `shadeBloodDisc` by how far a blood moon has turned (`ShadeLook.celestial[2].w`, `ShadeBloodMoon.turned()`) |
| a kept moon texture (`celestial.fs.metal`, `mcopt.shade.moon=false`) | `shadeMoonDiscTint(f)`, a flat tint over the plain disc's, only while the strength is above 0 |
| the haze's glow around the moon (`shadeMoonGlow`, `ShadeSky.Sky.moonGlow`) and the halo (`ShadeLook`, user5.w) | times what a blood moon keeps of it, down to `GLOW` = 0.25 |
| the disc's size (`ShadeLook.moonScale`: sunGeom.z, and the lunar orbit's eclipses) | times `ShadeBloodMoon.size()`, 1.3 the whole of a blood moon's night |
| the water's glint, the clouds, the wet ground's highlight | nothing new: they are lit by `ShadeFrame.sunColor`, the moonlight by night |

The shaders get the strength and the tone as the second and third bytes of `ShadeFrame.ambientAway.w`
(`ShadeBloodMoon.packFrame`), beside the glow squid's first byte. No struct grows. The CPU works with the same bytes
(`strength()` is the byte over 255), so the sky's light on the ground and the sky drawn agree. `ShadeSky` does not call
`ShadeBloodMoon`: it has the tint, the light and the glow as fields of its own that `ShadeBloodMoon` writes, because
`tools/shade/gipixelcheck` compiles `ShadeSky.java` by itself. The sky's cache (`ShadeSky.compute`) has their stamp in
its key, and the dark nights' reference midnight
(`ShadeLook.darkNightEv`) is computed with the same tint, so the exposure follows a dimmer, redder moon as it follows a
thinner one.

## The lunar orbit's eclipses (issue #191, `MOON.md`)

A lunar eclipse of the lunar orbit turns the moonlight red through the same value, so the ground, GI, the sky LUT and the glow
have one tint to read whichever made it. `update` takes the eclipse's share of the disc in the umbra (`ShadeFrame.moonRed`):
the strength is the larger of the two and the tone the mean of `TONE` and `ECLIPSE_TONE` (0.32: `(1.47, 0.55, 0.33)`, the copper
the Earth's shadow has on the disc) weighed by each one's part. The blood moon keeps three things to itself:

- its disc: `turned()` (`ShadeFrame.moonRedExt`, `celestial[2].w`) is the blood moon's strength without the eclipse's. In an
  eclipse the Earth's shadow crosses the disc pixel by pixel (`shadeMoonDisc`), and `shadeBloodDisc` over it would hide it;
- the light it keeps (`light`): an eclipse has its own share, `ShadeFrame.moonLit`; on a night with both they multiply;
- its size.

A kept moon texture turns the orbit off, so only the blood moon reaches `shadeMoonDiscTint`.

## Which nights, and when in the night

- Only the game's full moon turns (its own phase: with "Moon phases" off every moon is drawn full, which makes none of
  them an eclipse). That is one night in eight. In the lunar orbit's Realistic mode, which the game's phase says nothing
  about, it is the orbit's own full moon, one night in 29.5 (`LunarOrbit.fullMoonTonight`: the night the full moon falls in,
  asked once a night).
- Among the full moons, the share the menu sets: rare 1 in 4, often 1 in 2, "every full moon". The roll is a hash of
  the night's number, a night belonging to the day it starts in, as the aurora's nights
  (`Math.floorDiv(clock - 6000, 24000)`). Its own hash: a blood moon says nothing about the night's aurora or weather.
- Through the night the strength follows the time of day (`envelope`, on `ShadeFrame.dayTime`): 0 until 0.27, 1 from
  0.34 to 0.66, 0 again from 0.73. The moon rises as on any night and turns once the sun's light has left the ground
  (the handover to the moonlight ends at 0.271), and it is back before the sunrise, which is also when the game's phase
  moves on, so nothing steps. The sun's angle is not linear in ticks: 0.27 is tick 13250 and 0.34 tick 14740, a turn
  of 75 seconds.

## The light

The moonlight's colour over the sun's goes from `MOON_TINT` to a blood tint between copper `(1.45, 0.70, 0.40)` and
crimson `(1.50, 0.22, 0.18)`, at `mcopt.shade.bloodMoon.tone` (0.8). The moon keeps `mcopt.shade.bloodMoon.light`
(0.8) of its light: with the tint's lower luminance a blood night's moonlight is about half a plain full moon's, a
darker night but not a black one (0.6 and 0.45 were tried: the land away from the moon was hard to read).

## The disc

The first disc was the plain one under a red tint, and in game it was the dullest thing in the sky: a flat salmon
circle (the tone curve takes a bright red to pink), its craters a grid of dots, inside a red glow brighter than itself
and beside clouds brighter still. What was wrong, and what `shadeBloodDisc` does about each:

- **Flat.** The eclipsed moon is deeper in the Earth's shadow on one side than the other. The disc goes from a dark
  limb `(0.16, 0.010, 0.008)` over a red face `(0.66, 0.040, 0.018)` to a copper limb `(1.0, 0.15, 0.03)`, along a
  fixed direction in the disc's own frame (the limb turns with the maria as the moon crosses the sky). Greener ends
  (`0.30` at the limb, `0.065` on the face) came out orange and yellow at this brightness.
- **No face.** The plain disc's maria are 0.09 against 0.17 and its craters small rings; in the shadow's flat light the
  maria are all there is to see: 0.38 against 1, over a little uneven ground, no craters. The blood disc had five soft patches
  of its own, near the old plain disc's; since the plain disc has the real maria (#209) it takes those (`lunarMare`), turned by
  the same libration and roll, or the face would change while the moon turns. The shadow's direction is the sky's, not the face's.
- **Dim next to the sky around it.** The disc is 2.2 times the plain highlands' radiance (at 1.2 a cirrus in the
  moonlight outshone it, at 3.5 to 4.5 the face went orange), and the haze's glow and the halo keep a quarter of
  theirs. All of the glow gone left the disc pasted on; 0.4 began to veil it again.
- **Small.** The disc is 1.3 times its size on a blood moon's night (`mcopt.shade.bloodMoon.size`, 1 to 2), from
  moonrise on, so it does not grow while it turns. The night's number moves on at noon and the game's phase at sunrise,
  so from sunrise to noon the phase is already the next night's: `update` decides whether a night is a blood moon's
  only while the phase is that night's own, and after the sunrise keeps the answer while the night and the setting are
  the same. (Decided on the phase alone, the setting moon of the night before a full moon grew by 1.3 in one frame at
  sunrise, and a plain moon kept the size after the menu was changed.)

Looked at in the lab (M1 Max, 3840x2036, one run per comparison, live keys between the shots): the light's tones 0,
0.5, 0.6, 0.8 and 1 with the light at 1, 0.8, 0.7, 0.6 and 0.45; the disc at 0.6, 1.2, 2, 3, 3.5 and 4.5 times the
highlands, the glow at 0, 0.15, 0.3, 0.4 and 1, the size at 1, 1.3 and 1.6, in a clear sky and behind cirrus; the turn
at ticks 12900 to 15400 of night 8; the seeded nights (night 8, a full moon whose roll is 0.104: red with rare, often
and always; night 9, no full moon: plain with always; night 0, a full moon whose roll is 0.752: plain with rare, red
with always). These looks were before the maria were the plain disc's (#209): since then the disc has only been drawn offline. Its shape was first worked out without the game, in a copy of `tools/shade/clouds` whose
composite draws the moon.

## Dev keys

- `mcopt.shade.bloodMoon.strength` (live): holds the strength whatever the night (-1, the default: by the night).
- `mcopt.shade.bloodMoon.tone`, `mcopt.shade.bloodMoon.light`, `mcopt.shade.bloodMoon.size` (live): as above.

## Cost

None measured. M1 Max, 3840x2036, the moon in the view, medians of 10 s phases, four runs in mirrored order (main's
jar, this branch, this branch, main's jar), the key switched between the phases of this branch's runs:

- main's jar: 21.984, 22.001, 21.955, 21.961, 21.999, 21.993, 22.014 and 21.982 ms (mean 21.986);
- this branch, off: 21.914, 21.930, 21.978 and 21.961 ms (mean 21.946);
- this branch, a blood moon at full strength: 22.044, 21.941, 21.968 and 22.001 ms (mean 21.989).

The phases of one jar differ by more (0.10 ms) than the three means do (0.04 ms). The new code is a mix of constants in
the sky LUT's pass and in the glow around the moon, and the eclipsed disc on the moon's own pixels on a blood moon's
night.
