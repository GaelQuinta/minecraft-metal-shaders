# The moon: orbit, phases, eclipses, surface

`mcopt.shade.lunar` (**opt-in, off by default**) puts the sky's own moon on an orbit of its own. Off, or with the pack's moon kept
(`mcopt.shade.moon=false`), the moon is vanilla's: opposite the sun, up all night. All of it is original code. The Eclipse shader
pack was a reference for **what to have** only (its option list: real moon, normals, custom rotation, eclipses); its license is all
rights reserved, so none of its sources, textures or images were used, copied or ported. The procedural surface places features at the
public catalogue's positions (numbers, no image).

## Modes and settings

`mcopt.shade.user.lunarMode`:

* **rotation** (Rotation only): vanilla's phase index and brightness, the moon opposite the sun but on a path tilted by the orbit
  angle, the face rolled by Moon rotation. No eclipses (the moon never meets the sun's disc or the Earth's shadow here).
* **orbit** (default when on): the orbit with the game's own 8-day cycle. The phase index still *is* the game's at midnight, so slime
  spawning and local difficulty (which read the game's phase) agree with the sky; the moon's place moves through the day.
* **realistic**: the real Earth-Moon-Sun system (`LunarEphemeris.java`, Meeus' lunar theory): real orbit with its perturbations, real
  5.145 deg inclination, real synodic (29.530589 d),
  draconic (27.212221 d) and anomalistic (27.554550 d) months, real optical libration. One game day = one real day and game time 0.75 d
  (the first midnight) is the true full moon of 2000-02-19, so eclipses fall on their real dates counted in game days (checked against
  2009-07-22, 2017-08-21, 2022-11-08, 2023-10-14, 2024-04-08, 2025-03-14: conjunction times within 2 min, latitudes within 0.01 deg).
  Free of the game's phase. `lunarCycle` 29.5 = the real month; any other value scales the whole real clock. `moonOrbitAngle` and
  `eclipses` do not apply (`eclipses` 0 = never). The discs keep the real ratio and distance variation (sun 0.2666 deg, moon 0.259 deg at the
  means) but are drawn at the game's size, `LunarOrbit.REALISTIC_DISC_SCALE` = 7.506 times that (sun 2 deg); Sun size / Moon size scale them (100 % = that).
  The eclipse geometry is widened by the same factor so that each eclipse comes on its real date, as deep and as long: the moon is drawn that many
  times farther from the sun than it is within the discs' contact angle (`LunarOrbit.widen`, easing back to its true place by twice that factor
  times the contact; a new moon is dark, so the few degrees it moves are not seen), and the Earth's shadow is drawn that many times farther from
  the moon (`shadeMoonDisc`, mode 3, `kRealDiscScale`; the moon itself stays where it is).
  *Eclipses from the best spot* (`user.eclipseBestSpot`, on by default) moves the new moon across its path by the miss distance, at
  most by the parallax, so central eclipses are total or annular (`LunarOrbit.bestSpot`); the moon's size is still the one seen from
  the Earth's centre. With it off, the following holds.
  The moon is shown as seen from the Earth's centre (the shader takes the cover and the Earth's shadow from one direction), so a
  solar eclipse is rare and almost never total (the real moon only just covers the sun); `LunarOrbit.Params.parallax` (survey only)
  puts the observer on the ground. Not modelled: the sun's seasonal declination, the soft shadows' 1 degree sun (`SUN_RADIUS`).
  Eclipse survey: `tools/eclipse/run.sh [days [filter [file]]]` runs LunarOrbit.compute over any number of days and settings.
Other settings: `moonOrbitAngle` (the path's lean off the sun's, default 14.6 degrees; the eclipse odds below are for that),
`eclipses` (frequency; 0 = never), `moonRotation` (roll of the face, +-180), `dayMoon` (how visible it is with the sun up),
`moonRelief`, and `mcopt.shade.moonMap` (the real surface, opt-in too).

## Orbit (`LunarOrbit.java`, pure math)

* One lunation = the 8 vanilla phase days (orbit mode; the cycle setting in realistic mode); the vanilla phase index still names the phase **at midnight** (full at midnight on
  index 0, new on index 4). Age in days comes from the phase index plus the time of day (from the smoothed sun angle); near the
  day boundary the index and the angle may cross a frame apart, so the nearer neighbour is kept.
* Elongation `E = 2π·age/8 + 6.289°·sin(M)` (the orbit's ellipse). The moon's hour angle on the sun's path circle is
  `sunAngle − E` (the moon trails the sun's path by E), lifted by a latitude `i·sin(ω)`.
  `ω = ω0 + 2π·t/D` with t = game days, D = draconic month in game days (cycle × 27.2122/29.5306), so eclipse seasons keep to
  the world's clock, not to the phase index. `M` runs on the anomalistic month the same way.
* Result: a crescent follows the sun down, a first quarter shows in the afternoon and sets at midnight, a full moon rises
  at dusk, a new moon crosses the day sky unseen. Table checked offline: moon altitude and lit share for all 8 phases at
  noon, sunset, midnight and dawn.
* Phase: `lit = (1 − cos θ)/2` from the true sun-moon angle; light intensity and halo follow it (`ShadeFrame.moonPhase`).
* Disc size varies ±6.5 % through the orbit (perigee/apogee).
* Libration (optical, ±7.9° longitude, ±6.7° latitude) nods and turns the face a little through the month.

## Eclipses

* Solar: `sunCover` = overlap of the sun's disc and the moon's disc (circle lens area, `discOverlap`, mirrored in
  `shadeDiscOverlap`). The sun's light is multiplied by `(1 − cover)^1.15` (`ShadeFrame.sunVisible`, folded into
  `ShadeSky.Sky.sunIntensity()`, so direct light, sky and ground ambient dim together); the disc keeps its own radiance
  (a crescent stays as bright as the whole sun was); the moon's dark disc hides the sun's; at ≥90 % cover a corona fades in.
* Lunar: the Earth's shadow is centred on the antisolar point, umbra 2.7 and penumbra 4.9 moon radii (the real ratios).
  The disc is shaded per pixel (the shadow's curved edge sweeps across it, copper inside); the ground's moonlight is the
  same shadow averaged over the disc (`ShadeFrame.moonLit`, `LunarOrbit.shadowLight` mirrors `shadeMoonDisc`).
* Odds in REALISTIC: those of the real sky, from the Earth's centre (the game's view): over 100 game years, 0.97 solar eclipses a year (as seen from
  the Earth's centre, all partial; *Eclipses from the best spot* makes the central ones total or annular) and 2.3 lunar (1.4 umbral, 0.85 total; the real averages are 2.4, 1.5 and 0.7); every total lunar eclipse
  from 2000 to 2019 is on its real date. `eclipses` 0 = never holds at every Sun size / Moon size.
* Odds in ORBIT: the game's discs are ~8× wider than the real ones (2° and 2.5° radii), which with the real 5.145° inclination would
  eclipse nearly every month, so the inclination is scaled: `orbit angle / Eclipses` (14.6° at 100 %). Measured over 400 lunations at 100 %:
  partial solar eclipses in 19 % of new moons, **total** in ~1 %, lunar eclipses visible (<90 % light) in 50 %, deep (<10 %)
  in 22 %. 50 %: 12 / 1 / 25 / 12; 200 %: 42 / 5 / 100 / 49. 0 % ties the node to the elongation: never an eclipse.
  Totality needs the moon's disc bigger than the sun's by more than the miss distance (2.5° vs 2.0° by default): raise
  *Moon size* for more total eclipses; below ~80 % the moon is smaller than the sun and covers it only annularly.

## Surface (`shade_m2.metal`, `shadeMoonDisc`)

Height field (named craters with bowl, rim, ejecta, central peak; hashed craters at two scales that fade with the pixel size;
noise) → normal; albedo (24 maria as warped ellipses at their real places, bluer where titanium-rich; dark-floored craters;
ray systems for Tycho, Copernicus, Kepler, Aristarchus, Proclus, Eratosthenes; fresh hashed craters with bright ejecta that show at full moon; lava-flow variation inside the maria; a faint colour drift; mottling), opposition surge near full. Lommel–Seeliger on the perturbed
normal: flat at full moon, relief along the terminator. Earthshine on the dark side. Orientation: lunar north toward the sky's
north pole (`-celestial[2]`), so the face turns with the moon's path; sun side from the true sun direction, so waxing and
waning differ. The air reddens and dims a low moon (`shadeMoonAir`). *Moon relief* (`user.moonRelief`) scales the normals.

## The real surface (optional, NASA data)

(`make_moon_map.py`, which baked the shipped maps, is not in the repository yet: `tools/moon/bake_moon.py` is an earlier version that
writes another layout, two 2:1 maps without the mip chain, which `ShadeMoonMap` turns down.)

Two maps baked from NASA's CGI Moon Kit ship in the jar (`metal/src/main/resources/assets/mcopt-metal/shade/moon/`, credit in
`NASA_CREDIT.txt` beside them). To bake them again, with NASA's CGI Moon Kit (https://svs.gsfc.nasa.gov/4720: the LROC colour map and the LOLA height
map; credit "NASA's Scientific Visualization Studio", check the page's usage terms) the moon is the real one:

    pip install numpy pillow tifffile
    python3 tools/moon/make_moon_map.py --color lroc_color_16bit_srgb_4k.tif --height ldem_16_uint.tif --size 2048

Copy `moon_albedo.png` and `moon_normal.png` to `<minecraft dir>/config/mcopt-metal/moon/` (no rebuild) or to
`metal/src/main/resources/assets/mcopt-metal/shade/moon/` (ships in the jar). `ShadeMoonMap` uploads them once and
`mc_shade_moon_map` (mcshade.m) binds them as the sky pass's fragment textures 40 (albedo) and 41 (normals), a dummy while there are none
(`SHADE_RESOURCES` is not touched); `shadeMoonDisc` then reads them in place of the procedural surface: albedo from
the colour map, the normal from the heights' slope (`Moon relief` scales it), phases, eclipses, libration and orientation
unchanged. Each atlas is S x S: the S x S/2 equirectangular map on top, its mip chain stacked below, so the shader picks a
level from the pixel's footprint (the CPU texture has one mip). Switch: `mcopt.shade.moonMap` ("Real moon map", off by default). Missing or
bad files: the procedural moon, with a line in the log.

Checked offline: the script ran on a synthetic source baked from the procedural moon (1024x512 inputs), and the shader's map
path, run on the CPU, reproduced the procedural moon (same features, same orientation, relief in the right direction), after
fixing the mip rows' horizontal scale. The height unit is read off the file (NASA's float TIFFs are km, the uint16 ones half-metres offset by 20 km); the script
rescales to the moon's ~20 km range with a warning if the data looks otherwise (`--height-unit`). Source terms and credit: `NOTICE`, `LICENSES/NASA-CGI-MOON-KIT.txt`. Not checked: the real NASA files themselves, the Metal
build, the upload in the game.

## Night exposure, shadows, glint

* The moon's direction is the one `f.moonDir` everything reads: the moonlight's shadows (`ShadowPass` takes the orbit's hour angle and
  latitude, quantized), the glint on water and wet ground, the horizon tint, the stars' reflection. A moon up by day or down all
  night changes the light, not only the disc.
* `ShadeLook.darkNightEv` used to build "this night's clear midnight" with the moon at -sun. On the orbit it builds it with the moon
  where it will stand at tonight's midnight (`LunarOrbit.midnight`), lit as it will be: a moonless night has its own reference, and
  the eclipse's `moonLit`/`moonRed` stay inside it, so the exposure does not lift an eclipse back.

## Hooks for what comes next

* **Red moon (one path, for the lunar eclipse and the blood moon of #174):** `ShadeFrame.moonRed` is what the eclipse writes (the share
  of the disc in the umbra); `ShadeBloodMoon.update` takes it and makes one tint of it and of the blood moon's own strength, for the
  moonlight on the ground, GI, the sky LUT (`shadeMoonTint`) and the glow. `ShadeFrame.moonRedExt` (`celestial[2].w`) is the blood moon
  alone, for its disc (`shadeBloodDisc`). See `BLOODMOON.md`, "The lunar orbit's eclipses".
* **Sun visibility (lens effects, #170/#181):** `ShadeFrame.sunVisible` (1 = whole sun, 0 = covered) is the share of the sun's light the
  moon leaves; a flare that keys off the sun's visibility can read it. Baily's beads would come from the disc edge, not from this number.
* **Solar eclipse, beyond the basics:** here only the disc overlap, the light/sky dimming and a placeholder corona (shade_m2.metal, in
  `shadeSkyRadiance2`, "totality") exist; a better corona or diamond ring replaces that block, nothing else depends on it.
* **Not done:** keeping a resource pack's moon textures with the orbit (the idea: pick the nearest of the pack's numbered phases by the
  true phase; needs the quad moved by the vertex shader), and the real map in the wet-ground reflection of the disc (it has no access to
  the map textures there; it draws the procedural moon).

## Uniform lanes used (no layout change)

`ShadeLook.celestial[0].w` daytime moon gain (`user.dayMoon`), `celestial[1].w` the real map's atlas size S (0 = none), `celestial[2].w` how far a blood moon
has turned, `celestial[3]` = (libration lon, libration lat, mode + roll, relief) with mode 0 vanilla / 1 rotation / 2 true phase and the roll as +-0.4
of a half turn on top. `night.w` carries the true phase angle in orbit mode. `SUN_GEOM.z` carries the moon's current disc radius.

## Not done / known limits

* Kept moon/sun textures (resource pack) get neither phases nor eclipses; the orbit turns itself off with them.
* Auto exposure will partly undo an eclipse's darkening; tune by eye.
* Verified offline only: the orbit math in all three modes (plain JVM: phases, the cycle length, tonight's midnight, eclipse odds) and the moon surface function (run on the CPU through a C++ shim: phases,
  eclipse sequence, no NaNs). Since the merge it builds, `tools/shade/validate.sh` compiles every variant and the disc was
  drawn on the GPU offline (phases, both surfaces, libration, roll, the Earth's shadow crossing it, a blood moon). **Not run in game.**

## Eclipse light (metallic light and the totality horizon)

Two additions on top of the sun's share (`sunVisible`), in `ShadeSky.eclipseSky/eclipseLight` and mirrored term for term in `shade_common.metal`
`shadeEclipseSky` (the shader reads the share as `atmosphere.x / 20`, the sun's full intensity):

* Metallic light: through the partial phase (cover from about 0.3 of the sun's light lost) the direct light and the sky turn silvery-cool and 35-45 %
  less saturated, and fade out again as totality starts.
* Totality horizon: in the last ~10 % of the light, with the sun above ~2 deg and thinned by rain, a faint all-round band of peach (low) to dusty mauve
  (higher up) lifts the horizon, so the sky does not drop to plain night. Peak radiance `ECLIPSE_GLOW` = 0.004 x the sun's intensity, band `(1-|dy|)^6`.
  Deliberately not red. It also lights the ambient and the horizon fog, since those are built from the same sky function.

* Sharper shadows: `ShadeSky.eclipseSharpness(sunVisible)` scales the soft shadows' sun radius (`user0.x`) and smallest blur (`look2b.w`) from 1 down to
  0.08 as the cover grows (from ~20 % of the light lost, nearly crisp at totality), since the uncovered part of the sun is a thinning crescent.
  Nothing changes in the Metal shaders: they already read those two values. Tune the floor (0.92) and the ramp (0.20..0.995) in that function.

* Crescent shadows: in `shade_m2.metal` `shadeCrescent` / `shadeCrescentTap` the soft shadow's 8 taps are points on the sun's disc; while the moon
  covers part of it, each tap the moon covers moves to the moon's limb, so all taps sample the uncovered crescent. A leaf gap (a pinhole) then throws
  a crescent of light, and the shadow's centre of light shifts a little, as in reality. No new uniforms: it reads the sun and moon directions and the
  two disc radii the sky already has. The filter is widened by `SHADE_CRESCENT_BOOST` (3) while it is active, because at the sun's true size the
  images are about a texel wide and could not be seen. Limits: 8 taps per pixel, rotated per pixel and averaged by TAA, so crescents are soft and a
  little noisy, and only the near cascade (within 40 blocks) gets them. Low sun on the ground squashes the tap basis (`shadeGroundPcss`), which bends
  the crescents a bit. Not seen in game.

Settings (menu, next to the moon's; all default to the designed look, and each can be turned off with 0 / No): *Totality horizon glow*
(`user.eclipseGlow`, 0..300 %), *Eclipse metallic light* (`user.eclipseMetal`, 0..300 %), *Sharper shadows in eclipses* (`user.eclipseSharp`, 0..100 %) and
*Crescent shadows* (`user.eclipseCrescents`, on/off). Lanes, with no layout change: `ShadeFrame.horizon[2].w` and `[3].w` carry the glow's
and the metallic light's strengths (the sky function only sees the frame), `[4].w` the corona's seed, `[5].w` whether the soft shadows
throw crescents (1 only while the moon covers part of the sun and the option is on, so every other frame leaves `shadeCrescent` at its
first test); `[0]`, `[1]` and `[7].w` are other effects'. The sharpness amount scales the penumbra on the CPU. They only act in a solar eclipse of the lunar orbit, so they cost nothing otherwise. Translations: `lang/zh_cn.json`, `zh_tw.json`.

Constants to tune by eye: `ECLIPSE_STEEL`, `ECLIPSE_PEACH`, `ECLIPSE_ROSE`, `ECLIPSE_GLOW` (Java) and the same literals in `shadeEclipseSky` (Metal).
Not run in game.
