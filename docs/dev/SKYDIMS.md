# M3 sky, dimensions and XDR (branch `m3-skydims`, from `m2.1`)

What this branch adds (bible E04 aurora, E23 XDR, E24 Nether, E25 End, E26 camera media), how it plugs into the M2 base,
and what an integrator merging it with the other M3 branches has to watch. Everything is behind `mcopt.shade=true` plus
its own flags; with `mcopt.shade=false` nothing here loads (the mixin plugin, the registry entry and the MetalSurface hook
all test `Shade.ENABLED`, a `static final false`).

## Optional End effects

The Nether/End fog page groups the existing Nether density, glow and heat shimmer controls with End fog.
All three additions from #185 by @Psipheron are live, range from 0 to 2 and default to zero.

| Page | Property | Effect |
|---|---|---|
| Nether and End | `mcopt.shade.endGalaxies` | Two slowly turning spiral galaxies behind the eclipse or the [black hole](BLACKHOLE.md) |
| Nether/End fog | `mcopt.shade.dims.endFog` | Violet fog around island height. Scales the existing `mcopt.shade.user.endFog` density on geometry, including DH |
| Nether/End fog | `mcopt.shade.endVoid` | Volumetric fog across open sky beneath the islands. An earlier 12-step version cost about 7 ms per frame looking down at 4K in the contributor's measurements |

Both sky paths use the same composition during and outside the dragon fight. The black hole bends the background
including the galaxies. The fog in front follows the original camera ray and reuses the noise baked into the Milky Way.
At zero the shader skips the march. The regular End fog pass leaves these sky pixels alone.

## M3.3 Status (2026-10-08 11:50, resumed session, merged in m3-int) - DONE

- **R5** (`bench-results/*-dims-dh5`, DEV-DH, jar 252f407): End + Distant Horizons: v1 (= M3.2) coloured-noise rims and a black
  void; now the End sky (nebula, stars, beams) everywhere DH leaves the clear colour, island clean; Nether + DH unchanged.
  `work/release/M3.3-screenshots/dims_end_dh_cielo_antes_despues.jpg`.
- **R4** (`bench-results/*-dims-r4`, DEV, **battery**, in-session `abtable.py`): aurora: `aurora.half` 6.403 / 6.425 ms vs
  per-pixel (M3.2) 6.439 / 6.443 vs no aurora 6.027 / 6.041: the half-resolution pass saves only ~0.03 ms (the aurora is ~0.39 ms
  either way); same look (`aurora_snow` vs v1). Kept (harmless; with the WIP commit d25a90b its size follows the render scale).
  Nether: ours (lean) 4.62 ms, M2.1 look (`dims.pause`) 4.08, vanilla light 4.83 (no gain). XDR skip, where it engages (vanilla
  Nether light): 4.72 vs 4.80 ms = -0.08 ms. End blob (`end_mobs`): M3.2 drew the blob under the real shadow, now only the real
  shadow (`dims_end_mobs_blob_antes_despues.jpg`).
Defaults: all M3.3 dims flags on (motes, endBlob, dhClear, aurora.half, netherLean, xdrSkip).

## M3.3 Status (2026-10-08 11:20) — agent "dims", branch `m3.3-dims` (from m3-int 397e241)

Plan (in this order; each item ends done with in-game before/after evidence, or with a precise note):
1. Nether dark specks. 2. End blob shadow next to the End key light's shadows. 3. End + Distant Horizons broken.
4. Aurora price. 5. Nether +0.6 ms. 6. XDR skip when nothing is above the knee.

Runs so far (all AC power, `work/bench-results/`): `20261008-093853-dims-dh1` (End+DH diagnosis), `20261008-101036-dims-dh2`
(End+DH fix, jar `m3.3-dims-9b16fb3`), `20261008-104241-dims-r3` (DEV shots v1 = every M3.3 flag off, in-session prices; same
jar; table: `python3 work/notes/m33-2026-10-08/dims/abtable.py <run>`). Running now: `work/notes/m33-2026-10-08/dims/r45.sh`
with jar `m3.3-dims-252f407` (R5 = DEV-DH End/Nether, R4 = DEV shots + 16 price phases; log `r45.log` next to it).

- **1. Nether specks: DONE.** They are warped spores (`opaque_particle`, vanilla colour 0.1/0.1/0.3) and soul-valley ash,
  already lit by `shadeLitDims` and fogged: dark because vanilla made them navy for its black fog. `mcopt.shade.dims.motes`
  (live, default true): Nether particles' albedo luminance lifted to a floor of 0.16, hue kept. r3 shots: spores now blue
  specks instead of black dots (`work/release/M3.3-screenshots/dims_nether_warped_before.png` / `_after.png`, full-res crops);
  basalt's white ash unchanged (no dark specks in either).
- **2. End blob** (`mcopt.shade.dims.endBlob`, live, default true): r3's `end_mobs` could not show it (the mobs stood in a
  pillar's shadow, camera above them). mcbench a423879 moves them to x = -18 (out of the pillars' shadows under the key
  light from +x +z at 55 degrees), 3 blocks apart. Shots in R4.
- **3. End + DH: root cause and fix DONE** (dh2: `end_island` clean with the fix, the v1 = M3.2 shot shows the coloured-noise
  feedback; `work/release/M3.3-screenshots/dims_end_dh_before_after.jpg`). Root cause: the End with the dragon alive has no
  sky pass, so Distant Horizons' first pass was the first to touch main; `ShadePost.openBridge` dropped main's pending clear,
  the HDR target kept the last frame, and DH's TAA + sharpen re-processed it every frame (a feedback loop). Fix
  `mcopt.shade.dhClear` (live, default true): the clear is applied to the HDR target first. Left over in dh2: with DH the End
  void was plain dark (the final pass skipped its End sky wherever DH drew). 252f407 paints it where the pixel still holds
  the clear colour (luma <= 1.5 x the fog colour's): check in R5.
- **4. Aurora**: r3 showed the 2x2-shared aurora (`aurora.lean`) saves nothing in game (6.43 vs 6.47 ms; the aurora costs
  ~0.40 ms there: `aurora.pause` 6.05 ms), and XDR stayed on in all those phases (no side effect). Replaced (252f407) by a
  reduced-resolution pass (`mcopt.shade.aurora.half`, live, default true; false = M3.2): `ShadeAurora` renders M3.2's
  `shadeAurora` unchanged into an RGBA16F texture of 0.4 x the output (`mcopt.shade.aurora.scale`), the sky pass reads it with
  one tap and draws with its lean variant (no per-pixel aurora code). Price + look in R4.
- **5. Nether**: `mcopt.shade.dims.netherLean` (live, default true) = the Nether's own lean terrain variant: r3 in-session
  4.505 ms vs 4.786 ms with it off = **-0.28 ms**, same look (r3 diff nether_wastes vs v1: differences only on animated lava
  and particles). `mcopt.shade.dims.netherLight=vanilla` (lightmap + our fog) measured 4.493 ms = no further gain (and XDR
  was skipped during it: even less). R4 re-measures against the M2.1 look (dims.pause) with XDR skip off throughout.
- **6. XDR skip** (`mcopt.shade.xdrSkip`, live, default true): r3: it almost never engages in the bench scenes (lava, End
  crystals, the moon keep a pixel near the knee): end_island / overview A/B within noise. It engages in the vanilla-light
  Nether: R4 prices it there (dab13-16).

Flags (all live): `mcopt.shade.dims.motes`, `mcopt.shade.dims.endBlob`, `mcopt.shade.dhClear`, `mcopt.shade.aurora.half`
(+ static `mcopt.shade.aurora.scale` 0.4), `mcopt.shade.dims.netherLean`, `mcopt.shade.dims.netherLight` (option, default
ours), `mcopt.shade.xdrSkip` (+ `mcopt.shade.xdrSkip.log`). Off = M3.2 for each. Dev switches (off by default):
`mcopt.shade.passLog=<tag>`, `mcopt.shade.dhDebug=1`, `mcopt.shade.taa.cut=true`, `mcopt.shade.aurora.pause=true`.
mcbench (DimShots): `-Dmcbench.dimsVariants`, `-Dmcbench.dimsAb`, scene `end_mobs` (`-Dmcbench.dims=...,endmobs`).

Integration notes (shared files touched on this branch, for the orchestrator's merge):
- `shade_look.metal`: ShadeResources `reserved11` -> `aurora` (slot 11, M3.3 dims). Another module claiming slot 11 must move.
- `ShadeLean.java`: LEAN_NOAURORA also while `ShadeAurora.active()`; LEAN_NETHER bit (16) for the Nether variant (`update`).
- `ShadeMsl.java`: LEAN_NETHER = 16 (LEAN_MASK 31), variant defines, prewarm sets for the Nether's four variants.
- `sodium_terrain.fs.metal`: `SHADE_LEAN_NETHER` (shadow / cloud / overworld fog code compiled out in the Nether).
- `ShadeFrameUpdater.java`: one line after `renderSkyLut`: `ShadeAurora.render(enc)`.
- `ShadePost.java`: `openBridge` applies main's pending clear to the HDR target (dhClear); final pass `endSkyHere` (shade_post.metal).
- `ShadeBindings.java`: `takeXdrHot()` (ShadeGpu offset 464). `shade_entity.metal`: Nether motes floor. `ShadeTaa.java`: dev `taa.cut`.
- `sky.fs.metal`: the aurora read (`shadeAuroraTex`) compiled into both sky variants.

## Status (2026-10-07 22:10) — pre-merge fixes

Fixes from the skeptic check (`work/notes/m3-2026-10-07/prefix-checks.json`, check:skydims), built + validate ALL OK:
- **Merge collisions (BASE.md section 8) resolved on this side:** (a) the overworld no longer writes `ShadeLook.FLASH`
  (it belongs to the weather module's lightning there; this module writes it only while the dims are lit); (b)
  `FLAG_DIMS_LIT` moved from 4096 (weather's `SHADE_DEV_WX_DRY`) to `1 << 23` (convention: `mcopt.shade.dev` toggles count
  up from 1, per-frame state flags count down from `1 << 23`); (c) `ShadeFinalParams.r.w` is a bit field: 1 = DH drew,
  2 = M2.2's VL unjitter (vl-stable ORs 2 in at the merge); the final pass tests `(int(P.r.w) & 1)`.
- Nether heat shimmer keeps the TAAU sharpen (it was dropped for every Nether terrain pixel).
- End sky: nebula and stars fade below the horizon (15 % at 25 degrees down; the void no longer shows big teal clouds).
- Master switch `mcopt.shade.skydims` (true): false turns dims, aurora, media and XDR off (= M2.1), for the after-merge
  "every module flag off" check. Note: only run `sdr-dh-m21` (the M2.1 jar) is a true M2.1 baseline in 6.6.
- XDR highlights stay on with the chat open (it draws no background); other screens still drop them.
- Open, for the merge: **Nether particles** read as dark unfogged specks over the lit haze (vanilla lightmap at block
  light 0): m3 routes particles through `shadeEntityShade`, whose dims-lit branch must cover them (BASE.md 8.6 row);
  recheck nether_basalt / nether_warped after the merge. Aurora price unchanged (below).

## (previous) Status (2026-10-07 20:07)

**Module finished** (pending the merge into m3, which is the next workflow). Done today after the pause: WIP terrain
refactor completed; XDR: SDR-only-screen fallback (+ `mcopt.shade.xdrTest` dev switch), knee 3 -> 2 so torches/lava
really use the headroom (verified with dumps), frame generation keeps it off (verified); final pass split into an
overworld variant (no dims cost in the overworld) and a `_dims` variant; End toned down (-0.4 EV, sparse low beams,
fainter nebula), less lava glow in the Nether haze; Nether fog now also works with Distant Horizons; live
`mcopt.shade.dims.pause` + mcbench in-session price A/B; prices and looks in section 6; screenshots in
`work/release/M3-skydims-screenshots/`.

Open / next:
- End + Distant Horizons is broken (6.6): pre-existing (the M2.1 jar + DH shows the same), not this module; for FT1 /
  the integrator. Nether + DH now works (haze fixed and checked), except DH's far LODs are not fogged.
- Aurora costs ~0.15-0.25 ms on aurora nights (bible: 0.06-0.12). A 4-layer variant gave no gain (reverted). Next idea:
  evaluate it in the final pass only where depth is empty (the sky pass pays for pixels terrain covers later).
- Nether +0.6 ms vs M2.1 (per-pixel lighting replacing vanilla's lightmap). Possible performance-preset option: keep the
  lightmap path with our fog only.
- Entities in the Nether/End: after the merge, light them like terrain (section 5).
- XDR on a real SDR external monitor (XZ3020) not tested live (no monitor connected today); simulated with xdrTest.

## 1. Features

| Feature | Where | Flag (default) |
|---|---|---|
| **Aurora** (night, clear, cold biomes; hashed per night, ~35 %) | sky pass: `shadeAurora` in `shade_dims.metal`, called from `sky.fs.metal`; CPU state in `ShadeDims.overworld` | `mcopt.shade.aurora` = `auto` / `always` / `off` |
| **Nether look**: per-pixel lit terrain (biome ambient over a warm neutral, lava up-light from below, Nether lava glow x1.4), layered glowing fog from depth (5 biome palettes, smoothed), heat shimmer (quality/ultra) | `shadeLitDims` (terrain), `shadeDimsFog`, `shadeShimmer` (final pass) | `mcopt.shade.dims` (true), `mcopt.shade.netherShimmer` (quality/ultra) |
| **End look**: violet key light ("dead star", 55 degrees up) **with shadows**, violet ambient, thin haze, own sky (indigo gradient, turning nebula, stars, beams rising from the void, End flash) | `shadeLitDims`, `shadeEndSky` (`end_sky.{vs,fs}.metal` override of `minecraft:pipeline/end_sky`; painted by the final pass during the dragon fight, when vanilla draws no sky), `ShadowPass` End light | `mcopt.shade.dims`, `mcopt.shade.endShadows` (true) |
| **Camera media**: inside lava (glowing churning orange, dark edges), powder snow (frost) | `shadeMedia` (final pass) | `mcopt.shade.media` (true) |
| **XDR / EDR output** for the Liquid Retina XDR panel: highlights above SDR white up to the screen's live headroom, GUI/hand/screenshots stay SDR | `ShadeXdr` + `mcxdr.m`, `shade_final_xdr`, hooks in `mcmetal.m` (layer, present) | `mcopt.shade.xdr` = `auto` (on when a screen reports EDR potential) / `on` / `off`; `mcopt.shade.xdrPeak` (4) |

Underwater keeps the M2.1 water module's treatment (it already looked right; E26 water absorption is a later polish).

### Night sky additions (#174, 2026-12-21)

Additions to the night sky Gael built (catalogue stars, Milky Way bake, moon). Every key is live, off by default, and the
defaults draw the sky as released.

- **Shooting stars** (`mcopt.shade.shootingStars`, 0 = off to 4 = 400 %). At 1, one meteor every 10 seconds across the clear
  overworld sky; at 4, one every 2.5 s. The camera sees only a fraction of the sky: the first rate (one in 30 s) showed one
  in 16 s looking up at 400 % and one in 30 to 40 s toward the horizon (seen in game 2026-12-18), so it was tripled.
  `ShadeMeteors` treats each second of the hourly clock as a slot that may start one meteor, anywhere inside it and for
  0.38 to 0.94 s, so only the current slot and the one before can be in flight. It works the path out from the slot alone
  (`slotPath`): a great-circle arc 14 to 70 degrees from the zenith, mostly falling, with a round head, a tapered tail, a
  tint and a Gaussian profile about 1.3 render pixels wide; `shade_m2.metal shadeMeteors` draws the meteors in flight from
  the buffer described under "Meteor showers, phase 1". The streaks take the stars' brightness, twilight, lunar glare and
  moon mask, fade at the horizon, stop in rain, and clouds and terrain cover them.
- **Meteor showers** (`mcopt.shade.meteorShower`: off, rare = one night in twelve, often = one in four, always). A shower is
  a whole night picked from the night's number (as the aurora's): meteors leave one point fixed among the stars, the
  radiant, 10 degrees from the anti-sun point toward the pole of the sun's path that lies under the horizon. With the
  path tilted 30 degrees that is 50 degrees up at midnight, lower before and after and just under the horizon at dusk
  and dawn. Few at dusk, most at the midnight peak, few before dawn: a steady fall of about 150 a minute across the sky
  and two or three bursts a minute (see "Meteor showers, phase 1"). With the daily weather on, 85 % of showers fall on
  clear nights. Three more options on the Night sky page say how a shower night looks ("Meteor showers, phase 3"):
  **Meteor colours** (100 %), **Fireballs** (Few: one a minute across the sky) and **Meteor storms** (Rare: one shower
  night in five).
- **Star twinkle** (`mcopt.shade.user.starTwinkle`, 100 % = as released, exactly). Below 100 it scales the released flicker, twilight's included.
  Above 100 the stars pulse over a second or two instead, the faint ones deeply (half of them are out at any moment), and
  about 120 big stars appear over the sky (`shadeBigStars`): a core as narrow as the pixels allow, two soft skirts, round on
  the screen, the peak under the display's white so it reads as a point with a glow. They have their own 12-cell grid per
  cube face with each star a quarter cell from the edges, so a pixel only evaluates its own cell's star: the first version
  searched 2x2 cells as the catalogue does and cost 0.49 ms at 4K.
- **Milky Way dust** (`mcopt.shade.milkyWayDust`: off, 13, 20 per cent of the band's light) and **hues**
  (`mcopt.shade.milkyWayHues`: off, 50, 100). Both change the Milky Way bake only (`shade_post.metal
  shade_milkyway_bake_<dust>_<hues>`, `ShadePost.milkyWay`): five layers of dark streaks at their own angles and patches
  plus two scales of mottling, around the band's mean so it stays as bright; the hues give a warm white core, a bluish
  grey middle and muted blue-violet ends at the released luminance. The look in use is baked when it is asked for
  (about 40 ms of GPU on an M1 Max) and only that one is kept (a dust bake is 16 MiB: 2048x1024 instead of 1024x512); a
  bake that fails leaves the released look.
- **Deeper night sky** (`mcopt.shade.nightDepth`: off, 10, 20): the night sky's picture 10 or 20 % darker toward the
  zenith, the horizon unchanged (`shadeNightDepth`; the looks at the plain sky of the water, the far sea and the puddles take
  it too, so the mirrors match; the clouds' sky term, labPBR's sky reflections and the sky seen from under water still read
  the plain table). The light on the land comes from the sky table, which is left alone (the terrain moved by less than 0.02
  of a display level in the lab, with a full moon and with none).

Cost, M1 Max, the sky function alone over 3840x2160 with every pixel in the star branch (the worst case; a synthetic LUT,
the old and the new function in one library, alternated, medians of 3 runs x 9 rounds x 25 frames): the defaults +0.010 ms
with a picture bit-identical to main's; one meteor in flight +0.027 ms, two +0.044 ms; Star twinkle above 100 % +0.141 ms
(the big stars). At Shooting stars 100 % a meteor is in flight 6.6 % of clear night frames (26.5 % at 400 %); the others pay
the idle cost. Night depth (one uniform test and a multiply) and the 2048x1024 dust texture were not timed in the sky
function after these numbers.


### Meteor showers, phase 1 (2026-12-21)

What a shower night looks like was chosen among four models, each counted, timed and filmed. The choice: **model d with
150 births a minute outside its bursts, and the radiant 50 degrees up at midnight**. `mcopt.shade.meteorShower.model`
(live, not in the menu) still switches to the others, for a comparison inside one run:

| model | births a minute across the sky at the peak | on screen, mean / most at once (1) | a medium or large one comes into view (2) | longest with none on screen |
|---|---|---|---|---|
| a, the first showers: the shooting stars' slots | 35, never more than two in flight | 0.13 / 2 | 75 % / 93 % | 24.7 s |
| b | 152 | 0.63 / 7 | 76 % / 93 % | 3.6 s |
| c | 301 | 1.25 / 8 | 94 % / 100 % | 2.7 s |
| d as first tried: 80 plus 2.5 bursts a minute, each 2 to 3 s of 12 to 20 births a second | 159 | 0.67 / 12 | 69 % / 91 % | 10.1 s |
| d with 150 (the default) | 231 | 0.97 / 13 | 81 % / 96 % | 3.6 s |

(1) a 16:9 view 70 degrees tall, 20 degrees up, toward the radiant. (2) share of 5 s / 10 s windows. Counted by
`tools/shade/meteors/run.sh` (the mod's own `ShadeMeteors`, 30 minutes of a peak at 60 frames a second; clouds and
terrain not counted), **with the radiant where it was then, 20 degrees up at midnight** (`.radiant=40`). a is too thin
(a quarter of a minute with nothing), c fills the gaps but has no moments, d has them but its fall of 80 left gaps of
10 s between the bursts: hence d with b's fall.

The radiant. The first showers' text said 50 degrees up at midnight; it was 20 (40 degrees from the anti-sun point,
which the sun's tilt puts 60 degrees up: the text forgot the tilt). At 20 degrees every meteor rises from one side of
the sky and a player facing the other way sees none: a shower could pass unseen. The same counts for the default model:

| radiant at midnight | 20 degrees up, toward it | 20 degrees up, away | 60 degrees up, away |
|---|---|---|---|
| 20 degrees up (`.radiant=40`) | 0.97 on screen | 0 | 0.12 |
| 50 degrees up (the default, `.radiant=10`) | 0.67, most 10; a medium or large one in 69 % / 92 % of the windows; 4.8 s | 0.05; 38 % / 61 % | 0.41; 87 % / 98 % |

80 degrees up (`.radiant=-40`) was filmed too with the first d: 0.27 toward it, 0.12 away, 0.46 looking up; it empties
the view a player has most of the time.

What phase 1 leaves open: in one frame a burst is still thin (3 or 4 meteors at once, though 10 to 16 streaks a second
cross the view), because a meteor lasts under half a second. More births would not change that much. Trails that stay
were tried for it and dropped (below); a storm night (phase 3) is the heavier sky.

How it is built:

- `ShadeMeteors` rebuilds the meteors in flight every frame from the hourly game clock and the night's number, with
  nothing kept between frames: the same moment gives every player the same sky and `/tick freeze` holds it. Two
  channels: the slots (one a second: the shooting stars and model a) and, for models b to d, the slices: each 1/32 s
  rolls twice for a birth at a moment of its own inside the slice. A slice's meteor has a size class (68 % small, 26 %
  medium, 6 % large) that sets how far from the radiant it starts (8-45, 20-70, 35-85 degrees), its path (short near the
  radiant: seen head-on), its life (0.22-0.45, 0.4-0.8, 0.8-1.3 s), its light (1.2-2.6, 3-6.5, 7-14; model a's are
  3-7) and, for the large, a wider streak.
- The night's strength (few at dusk, most at midnight) moves during a meteor's life, so a birth is not a hard test
  against it: a meteor comes in over 3 % of the strength (`SOFT`). `tools/shade/meteors/run.sh check` fails when one
  switches on or off in flight; with a hard test it does (6 to 28 of 900 to 3900 meteors in 20 minutes). A meteor
  whose streak goes wholly under the horizon in flight is left out from then on (with the radiant high they fall toward
  it): the sky's fade at the horizon has taken it by then, and the check counts those apart (3 to 8 of the same
  meteors).
- The radiant moves with the sun, and a meteor that would start too low starts on the other side of the radiant
  instead: so one whose start crossed that height in flight jumped across the sky. Rare (2 or 3 of 2200 to 3900
  meteors in 20 minutes with the sun swinging at up to twice its speed, which the check does since phase 3), and
  unseen until the check compared a meteor's path from one frame to the next. Now a meteor has no light when its start
  is at that height and all of it 0.03 above or below, as a sine (`RISE`).
- The buffer: `ShadeMeteorBuf` (5136 bytes: a count, the meteors' cones four to a `float4`, then 64 meteors of four
  `float4`), in the frame's ring slot after ShadeFrame and ShadeLook, bound at the fragment stage's buffer(20)
  (`mcshade.m`); `sky.fs.metal` hands it to `shadeSkyRadiance2`. The CPU has worked everything out (the path's plane,
  the vector back from the head, the tail's length, the light at the head and its fade, the light at the tail's end, a
  cone around the streak as it is now) and has dropped the meteors outside the view or under the horizon;
  `shadeMeteors` pays one dot product per four meteors and pixel, and the whole evaluation only inside a cone. The two
  `lookEm.zw` lanes are unused again.
- Room: 64, two of them the slots' and ten the fireballs' (phase 3). A slice's meteor that would be one too many is
  never born, decided from the births before it at the peak's rates (not tonight's strength, which would change the
  answer during its life): none is taken away in flight. With these models the most in flight over the whole sky was
  17, so the rule never acted; the check runs it with room for 3.
- Other keys (live): `.rate` (births a minute outside the bursts), `.bursts` (a minute), `.burstRate` (per cent),
  `.intensity` (per cent of the light), and for tests `.burstHold` (a burst all the time), `.strength` (holds the
  night's strength), `.radiant`.

Cost, M1 Max:

- CPU: 0.1 us a frame for model a, 0.7 to 1.1 us for b to d (the tool's timing of `build`, 192 hashes a frame).
- GPU, in game (lab run 827, 3840x2036 native, a still view 50 degrees up where the sky fills the screen, phases
  alternated in one run, medians of three, the sky pass's own fragment time): off 2.068 ms; a shower night with no
  meteor in flight 2.094 (the rounds differ by as much); a +0.04; b +0.06; c +0.15; a burst held all the time +0.39.
  The whole frame (8.6 ms) moves by the same amounts within its noise of 0.1 ms.
- GPU, the defaults at a player's view (lab run 834, same resolution, 20 degrees up toward the radiant, over land and
  water: a 15.2 ms frame; same method, 10 s phases): the sky pass off 1.766 ms, the default shower +0.05 (three rounds:
  +0.04 to +0.08, a round holding a burst or not), b +0.04, a burst held all the time +0.19.
- GPU, the loop alone at 3840x2036 (a scratch copy of the skill's fragbench, with one cone test per meteor as phase 1
  had it): about 0.045 ms for each meteor in the view, 0 with none. Tried then and not kept: the cones in an array of
  their own (no gain), a pass of cone tests that builds a bit mask before the evaluations (a quarter dearer). Four
  cones a test came in later (below). If a later phase puts many more on screen, draw them as their own
  geometry instead: the cost then follows the streaks' pixels, not the sky's.
- The Metal validation layer (`MTL_DEBUG_LAYER=1`, a short game with a burst held) reported nothing about the new
  binding.

### Meteor showers: four cones a test, and the wakes that were dropped (2026-12-21)

Phase 2 tried wakes: the path of a medium or large meteor staying lit for 0.5 to 4 s after it (`.trails`, off by
default), so that a burst would look fuller without more births. Built, measured, shown in six recordings, and
**dropped: the look was not liked**. Do not bring them back without a new reason. What it found:

- On screen at the default shower, 20 degrees up toward the radiant: 0.67 meteors on average without wakes, 0.96 with
  them, 1.25 at twice their length. At 30 % of the streak's light a wake left the eye well before its end.
- A wake that dies as the square of its age and gives up its light to its width shows for a third of its time only; a
  straight fall was needed.
- Cost: nothing that shows on an ordinary moment, but a burst's peak doubled (twice the entries on screen): a burst held
  all the time +0.16 ms without wakes, +0.32 with them (lab run 838, 3840x2036 native, the sky pass).

That peak is what brought in **four cones a test**, kept after the wakes went: the cones sit in arrays of their own,
four meteors to a `float4`, and one dot product of four rejects a pixel for four meteors. Phase 1 had measured it and
left it out (dearer for one meteor, the usual count then). The product's own function at 3840x2036, every pixel
(fragbench copy): 1 meteor 0.06 -> 0.09 ms, 2: 0.10 -> 0.09, 4: 0.19 -> 0.09, 8: 0.37 -> 0.17, 16: 0.73 -> 0.35, 32:
1.46 -> 0.69; 0 with none in both. In game the same held burst went from +0.16 to +0.10 ms (lab run 839).

### Meteor showers, phase 3: colours, fireballs, storm nights (2026-12-22)

Three keys, live, each an option of the Night sky page; they act on shower nights only (`mcopt.shade.meteorShower`,
off by default), and with colour 0, no fireballs and no storms the picture is phase 1's. The defaults are the looks
that were chosen from recordings: colours 100 %, one fireball a minute, storms on one shower night in five.

- `mcopt.shade.meteorShower.colour` (per cent, 0 to 100; 100). Four meteors in five burn in one of four hues, the head
  in one colour and the tail's end in another (`ShadeMeteors.HUES`): green to yellow-orange (30 % of the meteors),
  teal to blue-violet (15 %), yellow-orange to red (20 %), violet to pink (15 %); the rest keep the plain warm to
  blue-white. The small ones take 60 % of the setting, the medium 85 %. A hue is scaled up toward the light it would
  have white, or the red and violet ones come out dim. The hues are deep on purpose: a streak is a pixel wide and near
  the top of the tone curve, and the first set, half as deep and with a white core, came out white in the recordings.
  Judge the colours on single frames: a picture that keeps each pixel's brightest value over a clip turns every streak
  white.
- `mcopt.shade.meteorShower.fireballs` (a minute across the sky at the peak, 0 to 15; 1, the menu's None / Few / Many
  are 0 / 1 / 4). A fireball starts 40 to 85 degrees from the radiant and at least 14 degrees up, crosses a long arc
  in 1.6 to 3 s, 3 times a large meteor's light and about as wide at the head, its tail narrowing to 40 % of that at
  its end, with a white core. (Twice as wide and the same width all along at first: the tail read as too thick. On one
  fireball held still at 3840x2036 the middle of the tail was 9 px across then, 7 at 70 % of that width, 5 at half, 3
  to 4 at 35 %; half and narrowing was chosen. Next to the head it is 11 to 13 px in all of them: the glow's.) Its
  head, after a photograph of a real one: the hue's second, hotter colour at the head and the first left behind along
  the tail (the reverse of a meteor's), a spindle of glow half a degree wide that runs a degree back into the tail,
  and a faint round haze that never reaches white. Two round glows came first and read as a ball on a stick: one that
  clipped to a hard white disc 4 degrees across, then a soft one a degree wide. Between 55 and 75 % of its path it
  flares and breaks: it goes on at half its light and 2 to 4 pieces leave the break 2 to 6 degrees to either side,
  each for under a second. One cell of the clock (4 s) starts one at most, so two with their pieces are the most at
  once: ten entries of the buffer are theirs (`BALL_ROOM`). In the entry a negative width marks a fireball, and the
  fourth `float4` holds the tail's end's light and the core's.
- `mcopt.shade.meteorShower.storm` (off, rare = one shower night in five, always; rare): on a storm night the steady
  fall is 2.5 times the shower's, the bursts 1.6 times as many with 1.4 times the births, the fireballs 3 times as
  many.

Counted (`tools/shade/meteors/run.sh 30 d -D...`, 30 minutes at the peak):

| | births a minute | in flight over the sky, mean / most | on screen 20 degrees up toward the radiant, mean / most | 3 or more on screen | fireballs a minute over the sky | CPU a frame |
|---|---|---|---|---|---|---|
| shower, `.fireballs=1` | 235 | 1.78 / 18 | 0.67 / 10 | 5.8 % of the time | 0.93 | 1.8 us |
| storm, `.fireballs=1` | 552 | 4.23 / 27 | 1.57 / 14 | 19.4 % | 2.67 | 2.4 us |

Where the fireballs show: they start away from the radiant and fly on away from it, so a view 20 degrees up toward
the radiant holds next to none; at `.fireballs=1`, one enters a view 60 degrees up toward the radiant 0.43 times a
minute, 20 degrees up away from it 0.67, 60 degrees up away 0.73.

Cost, M1 Max, 3840x2036 native, the sky pass's own fragment time, phases alternated in one run, medians of three:

| a player's view, 20 degrees up toward the radiant (lab run 845) | off | shower | + colours 100 % | storm with colours and fireballs | a burst held | a storm with a burst held |
|---|---|---|---|---|---|---|
| | 1.794 ms | +0.04 | +0.05 | +0.07 | +0.10 | +0.14 |

| 60 degrees up away from the radiant, the sky filling the screen (lab run 846) | off | shower | + colours 100 % | + 15 fireballs a minute | storm with colours and fireballs |
|---|---|---|---|---|---|
| | 2.242 ms | +0.06 | +0.06 | +0.07 | +0.08 |

The colours cost nothing that can be read (a `mix` and one more `exp2` inside the streak), a fireball in the view
about 0.01 ms, a storm about half as much again as a shower.

With the final fireball and the defaults (lab run 852, the same view 60 degrees up): off 2.225 ms; a plain shower
+0.05; the defaults (colours, one fireball a minute) +0.06; a storm night +0.08; a storm with a burst held all the
time +0.17; 15 fireballs a minute +0.09.

The ordinary shooting stars give way on a shower night (2026-12-22). They start near the zenith and fall every way,
so across the shower's stream they read as meteors flying the wrong way: counted offline over 30 minutes with
Shooting stars at 400 %, looking 60 degrees up away from the radiant, 305 of the 1434 streaks in the view were
theirs and 151 of those flew sideways or upward, against none of the shower's 1129 (20 degrees up: 99 of 210, and
none of 257). Their light now falls to nothing as the shower's strength rises over `SOFT`, evenly (a star in flight
at a quarter, half, three quarters of it has 0.75, 0.50, 0.25 of its light), and they come back as the shower wanes.
`mcopt.shade.meteorShower.strays` (live, not in the menu, per cent, 0) keeps a share of them. A picture of every
streak of a 40 s recording shows it at once: each frame against the frames a second before and after, the largest
value over the clip.

Comparing two looks of a fireball: two game runs do not hold the same meteors at the same instants, and a run at 4
fireballs a minute may show none in 50 s. Use `-Dmcbench.variantShots` groups at several times of the night with
`.fireballs=15`, the looks as variants and one variant with `.fireballs=0`: the ticks are held, so every variant of a
group shows the same fireball, and the difference against the variant without finds it (the aurora and lit clouds
alone look like one).

`tools/shade/meteors/run.sh check` has two storm rounds (colours, the menu's most fireballs: twelve a minute on a
storm night), and counts a meteor that jumps to another path. The Metal validation layer reported nothing (a short
game, a storm with a burst held).

### Night horizon (#174 follow-up, 2026-12-21)

`mcopt.shade.nightHorizon` (Settings → Night sky → Night horizon, live, **off** by default; ShadeLook tier.y bit 9,
`SHADE_FEATURE_NIGHT_HORIZON`). It turns the low night sky toward a clear night's horizon, as night photographs show it:

- **Glow** (`sky_lut.metal shadeNightGlow`): in the lowest ~16 degrees, the sky-view table's lilac grey turns a teal blue at
  the same luminance. It is baked into the table, so the sky, the water's reflections, the border fog and the far clouds all
  fade into the same colour. Applied to the sky's picture alone, it left the reflections and the border fog lilac: a pale
  ghost round far terrain. Moonlight turns it a deeper blue, and greys a tenth of the moon's share. Neither happens at the
  new moon. Not in rain; it fades in with the night like the rest of it.
- **Stars down to the horizon** (`shadeSkyRadiance2`): the stars dim as through clear air, `exp(-0.045 airmass)`, instead
  of fading out with the table's transmittance, which leaves none 8-10 degrees up.
- **Dark far land** (`shade_m2.metal shadeNightLand`): at night the far land's aerial blend and the air layer's Rayleigh
  in-scatter take 61 % less of the sky behind, so distant hills stand as silhouettes. ShadeFrame works the factor out once
  a frame into `horizon[1].w`: worked out per pixel in the fog, it cost 0.36 ms over a lake. The border fog is left alone.
  What the shadows in the air take back (the haze's sunlit part, the aerial blend's glow) is scaled by the same factor since
  2026-12-23: they took back the full light, more than the darker air had added. It is a small thing: under a full moon behind
  a ridge they took at most 1.5 % of the hills' light before and take 1.1 % now, and two shots of the same settings differ by
  up to 1 %.

The values were picked in game from a test build with nine keys, 2026-12-18 to 19:

| Test key | Value | Meaning |
|---|---|---|
| `stars` | 3 | extinction 0.045 |
| `glow` | 7 | the glow at full |
| `land` | 5 | 5 × 0.85 / 7 = 61 % darker |
| `style` / `cyanCut` | H / 60 | narrower band, teal 60 % toward deep blue |
| `moonBlue` | 3 | + 0.42 × moon toward blue |
| `moonDesat` | 1 | 10 % |
| `warm`, `warmShape`, `dim` | 0 | dropped |

In that build the land's factor had drifted into `ShadeFrame.packShadow` while other branches were merged, and so did
nothing. Here it is written in `pack`. With the switch on, the sky matches the test build within 0.3 of 255 at the full and
the new moon (lab 819 / 820, same pose and time); only the land is darker.

**Default.** With the key off none of it runs: the two sky terms are behind the bit, and `horizon[1].w` stays 0, so the land
is multiplied by exactly 1.

**Cost** (lab 822, M1 Max, 1440p output, Distant Horizons, full moon, looking over far land at the horizon; frame interval,
in-run A/B, three rounds): off 13.014 / 13.001 / 13.015 ms, on 13.029 / 13.018 / 13.020 ms, so about +0.01 ms.


## 2. Files

New:
- `metal/src/main/resources/mcopt/shade/shade_dims.metal` (prelude, after `shade_m2.metal`): tileable noise lookups,
  `shadeLitDims`, `shadeEndSky`, `shadeAurora`, `shadeDimsFog`, `shadeShimmer`, `shadeMedia`, flags.
- `metal/src/main/resources/mcopt/shade/end_sky.{vs,fs}.metal`: the End sky box override.
- `metal/src/main/java/mcopt/metal/shade/dims/{DimsConfig, ShadeDims, ShadeXdr}.java`, `dims/mixin/{DimsMixinPlugin, DimsFogMixin}.java`,
  `metal/src/main/resources/mcopt-metal-shade-dims.mixins.json` (own mixin config, listed in `fabric.mod.json`).
- `metal/src/main/native/mcxdr.m` (added to `compileNative`; the build now links AppKit for `NSScreen`).

Touched (small, marked "M3" in comments):
- `ShadeMsl`: prelude + `shade_dims.metal`; registers `minecraft:pipeline/end_sky` (with `mcopt.shade.dims`).
- `ShadeFrameUpdater`: `ShadeDims.update` after the atmosphere update (before the shadow glue and the art layer),
  `ShadeDims.pack` after `ShadeLook.pack`, `ShadeXdr.frame`; a public `look()` accessor.
- `ShadePost`: final pass params grew to 96 B (`r.w` = Distant Horizons drew this frame, `x` = XDR); the XDR final pass
  (two targets) and its excess texture.
- `shade_post.metal`: `shade_final` split into `shadeFinalScene` + `shadeFinalEncode`, new `shade_final_xdr`; the dims fog,
  End sky (boss fog), media and shimmer are in `shadeFinalScene`; the Milky Way bake now writes a tileable fbm into alpha.
- `sodium_terrain.{vs,fs}.metal`: Nether/End lit per pixel when the sunPath.z bit says so (no lightmap in the vertex colour,
  `shadeLitDims` instead of `shadeLit2`, shadow lookups in the End, no overworld air fog there, Nether emissive x1.4).
- `sky.fs.metal`: `shadeAurora` added to the overworld sky.
- `ShadowPass.prepare`: in the End, the key light from `ShadeDims.endLight()` (constant: the far cascade stays cached).
- `MetalSurface.configure`: `ShadeXdr.configure` before `Native.layerConfigure`.
- `mcmetal.m`: EDR layer format; the present fill composes instead of blitting when XDR is on; RGBA16F present PSO.
- `tools/shade`: `ShadeMslDump` dumps the End sky variants; `pipecheck` has `postexcolor` and `mrt` layouts; `validate.sh`
  checks them and the XDR final pass.

## 3. Data contract additions

ShadeLook (no layout change; fields that were reserved):
- `night.z` = aurora strength 0..1.
- `dimTint` = (fog extinction 1/block, lava sea y, border-fog radius in blocks, 1 Nether / 2 End / 3 End without a sky pass).
- `flash` = (End flash direction, intensity).
- `tier.y` bits **1<<20** `SHADE_FEATURE_DIMS`, **1<<21** `SHADE_FEATURE_MEDIA`, **1<<22** `SHADE_FEATURE_SHIMMER` (chosen high
  to stay clear of other M3 modules counting up from 128).
- In the Nether/End: `exposureRef.y` (metering share) 0.3 / 0.4, `grade1.w` (Purkinje) 0, `bloom.x` +0.03 / +0.02.

ShadeFrame (no layout change):
- `sunPath.z` bit **4096** `SHADE_FLAG_DIMS_LIT`: Nether/End terrain lit per pixel (the vertex shader only binds ShadeFrame).
- Outside the overworld, `sunColor`/`lightDirWorld` = the End key light (0 in the Nether), `ambient*` = the dimension
  ambient, `horizon[0..7]` = the palette (`SHADE_DP_*`; M1's deprecated horizon table is unused there), `fogColor.a` = 0 in
  open air (our fog), `time.z` = 0.86 (the palettes' reference exposure).

ShadeResources: nothing new. `milkyWay.a` now holds a tileable fbm noise (1024x512, base lattice 16x8, 5 octaves),
read through `shadeDimsNoise` by the aurora, End sky, Nether fog and media: no extra texture or slot.

Vanilla fog: `DimsFogMixin` (FogRenderer.setupFog RETURN) pushes the environmental fog out of reach in the Nether and the
End in open air (no blindness/darkness), so vanilla pipelines (entities, particles) don't add vanilla's fog over ours; its
original end distance scales our density (`ShadeDims.vanillaFog`). The render-distance fog stays.

## 4. XDR, how it works

```
final pass (shade_final_xdr, MRT) --> main RGBA8: the same SDR image, alpha 0        --> hand, screen effects, GUI blend
                                  \-> excess RG11B10F: luminance above SDR white          over main (their alpha > 0)
present (mcmetal.m pqFill / mc_present): compose pass -> RGBA16F staging slot (or the drawable)
    out = M709->P3 * ( srgb->linear(main.rgb) + excess * (1 - main.a) )      layer: RGBA16Float, extendedLinearDisplayP3, EDR
```
- The SDR curve is untouched up to a knee (exposed scene luminance 2, `mcopt.shade.xdrKnee`: lit white walls, the sky); above it the brightness
  rises smoothly over 3.5 octaves to the peak, in the pixel's SDR hue. Peak = the screen's live EDR headroom
  (`NSScreen.maximumExtendedDynamicRangeColorComponentValue`, polled 4x/s, smoothed tau 0.5 s), capped by `mcopt.shade.xdrPeak`.
- The excess counts only for the present of the frame whose final pass wrote it (same command buffer), so menus never
  show stale highlights. GUI coverage comes from main's alpha: no second GUI draw.
- Screenshots (F2, the bench) read main: the SDR image. `MCOPT_XDR_DUMP=<prefix>` (environment) writes one composed frame
  every 8 s as raw RGBA16F for checking (`--env` in mcbench-run); `mcopt.shade.debug=8` shows the boost (red) and knee (green).
- Off with frame generation (its own present path).

## 5. Integration with the other M3 branches

- **Dynamic lights / held light**: Nether/End terrain calls the same single `shadeLit2(...)` as the overworld (sky light
  and sun shadow passed as 0 there) and then adds `shadeLitDimsExtra(...)` (the dimension ambient, lava up-light, End key
  light and flash). So a term added inside `shadeLit2`, or right after that call in `sodium_terrain.fs.metal`
  (`radiance += shadeDynamicLights(...)`), lights the Nether and the End with no extra work.
- **Entities (M3 base `shade_entity.metal`)**: the base keeps vanilla colours for entities outside the overworld. After the
  merge, `shadeEntityShade` should take the same branch as terrain when `shadeDimsLit(f)` is set (shadeLit2 with sky 0 +
  `shadeLitDimsExtra`), otherwise mobs in the Nether/End look flat next to the lit terrain. Not done here (this branch is
  from m2.1, without the entity lighting).
- **Clouds / weather**: aurora is added in `sky.fs.metal`'s `shadeSkyPixel` after `shadeSkyRadiance2`; a cloud layer drawn
  in the sky pass should composite over it. The dimension fog and media run in `shadeFinalScene` right after the overworld
  haze; anything else from depth there (rain fog, clouds composite) goes after it in the same order.
- **ShadeResources slots 4-7**: untouched here.
- **ShadeFinalParams** is 80 -> 96 bytes (`x`), `r.w` is now used: modules adding fields append after `x`.
- **mcbench**: `DimShots.java` (`-Dmcbench.dims`, `-Dmcbench.dimsPerf`); phases `nether`, `end` in REC_PHASES.
- **DH**: the Nether fog leaves empty-depth pixels alone when DH drew into the frame (`r.w`); End sky painting in the final
  pass is also skipped then. Distant Horizons in the overworld is unaffected except for XDR (DH pixels are SDR content).

## 6. Results

### 6.1 Price, in-session A/B (run `20261007-182336-sdr-r1`, AC power, balanced preset, DRS off, 3024x1964)

Each price is measured inside one game session: the same 10 s camera spin with the feature on, paused, and on again
(`mcopt.shade.dims.pause` / `mcopt.shade.xdrTest=sdr`, switched live by mcbench DimShots), so launch-to-launch drift and
other agents' load mostly cancel. GPU ms per frame (lower is better) and fps:

| Scene | On | Paused (= M2.1 look) | On again | Price |
|---|---|---|---|---|
| Nether (wastes, spin) | 4.65 ms (215 fps) | 4.10 ms (244 fps) | 4.60 ms (218 fps) | **+0.53 ms** (before the view-distance fix, see below) |
| End (main island, spin) | 4.20 ms (238 fps) | 3.10 ms (322 fps) | 4.21 ms (238 fps) | **+1.10 ms** (End shadows + sky + light) |
| Overworld noon, XDR highlights | 11.88 ms | 11.56 ms (SDR-screen mode) | 11.55 ms | **~0** (on-again equals paused; the first segment was still settling) |

Why the Nether costs +0.5 ms: M2.1 drew Nether terrain with vanilla's lightmapped colour (an early exit, almost free);
the dims look lights it per pixel like the overworld (block light, the biome ambient, lava up-light, no shadows) and adds
our fog in the final pass. First suspicion was Sodium's fog culling (it stops drawing chunks where vanilla's fog ends,
~96 blocks in the Nether, and our fog replaced vanilla's): a cut at 1.7x vanilla's fog end measured no gain (run
`sdr-r4`: on 4.54 / paused 4.02 / on 4.53 ms, the same +0.5 ms), so it stays off (`mcopt.shade.netherView` keeps it as an
option). The +0.5 ms is the lighting itself: the price of the look. The Nether frame is still ~4.5 ms (~220 fps).

The End's +1.1 ms buys what the overworld already pays for: a shadow-casting key light (cascades, far one cached), the
sky (nebula, stars, beams) and per-pixel light. The End frame (4.2 ms, ~240 fps) stays far below the overworld's (~11.5 ms
at noon with all M2 effects), and below the bible's End budget ("like the overworld minus clouds").

### 6.2 Final pass and XDR (GPU microbenchmark, `tools/shade/finaltime`, 3024x1964, every pixel on the haze path)

Measured with no game running (between other agents' runs), best of 8 rounds:

| Pass | m2.1 | this branch |
|---|---|---|
| final pass, overworld (`shade_final`) | 1.52 ms | 1.53 ms (+0.015) |
| final pass with XDR highlights (`shade_final_xdr`) | - | 1.62 ms (+0.10) |
| final pass in the Nether/End or inside lava/powder snow (`shade_final_dims`) | - | 1.68 ms (+0.16, worst case: every pixel fogged) |
| present copy: plain RGBA8 blit vs XDR compose into RGB9E5 | 0.133 ms | 0.150 ms (+0.017) |

Before the split into two variants the overworld final pass carried the dims code and cost +0.12 ms; now the overworld
pays nothing for it. In game the XDR highlights' on/off A/B (6.1, `sdr-r4`: 11.73 / 11.34 / 11.43 ms) is within
+0.1-0.4 ms: about +0.15 ms, inside the bible's E23 budget (+0.2-0.4 ms). The RGBA16F drawable itself (compositor side)
is not in these numbers.

### 6.3 XDR checks

- **Where it goes above SDR** (`MCOPT_XDR_DUMP`, 24 frames of run `sdr-r1`, analysed with `tools/shade/xdrdump/xdrdump.py`):
  with the first knee (3) nothing went above 1.2x SDR white in the Nether, the End, the aurora, lava or at noon, except
  one world-join frame while auto exposure was still adapting (27 % of the screen at up to 1.29x). That was too timid:
  lava, glowstone and torches never glowed. Knee lowered to 2 (3.5 octaves). Check (run `sdr-flip`, 9 dumps): at noon and
  in the evening fields nothing but small spots exceeds SDR white (lit snow, grass, sky stay at 0.5-0.66 of it); in the
  night-torches view the torch flames, and only they, go up to 2.8x (`work/release/M3-skydims-screenshots/xdr_map_night_torches.png`:
  left the SDR image, right the map of what is brighter than SDR white). The world-join frame (auto exposure still
  adapting) reaches 1.2x on a quarter of the screen for a moment; harmless.
- **GUI stays SDR**: main's alpha is the GUI coverage; while a screen is open no excess is written at all (the menu
  blur would otherwise show unblurred highlights). Screenshots read main: always SDR.
- **Frame generation**: run `sdr-fg` (`-Dmcopt.metal.framegen=true`, auto): log says "XDR output off (... frame
  generation: off)", perf segments completed with no error.
- **SDR-only screen** (Gael's XZ3020): no external monitor was connected today, so it was simulated: `auto` turns XDR on
  when any screen can show EDR (the built-in panel), then every 0.25 s checks the window's own screen; on an SDR-only
  screen the final pass goes back to the plain SDR variant (no excess written; the present is a plain conversion into the
  RGBA16F drawable, which an SDR screen shows exactly like the RGBA8 one). `mcopt.shade.xdrTest=sdr|flip` fakes it; the
  log shows "XDR paused (this screen is SDR only ...)" / "XDR resumed". Run `sdr-flip` flipped it every 10 s through
  the perf route and the shots: 8 transitions, no error, no hitch tied to them (spin 93 fps, flight 101 fps, normal). If the game starts with only the external monitor (lid closed), `auto` finds no EDR screen and the layer is
  the plain RGBA8 one from the start.
- **Never breaks presenting**: the EDR layer is used only when its compose/present pipelines built; otherwise the layer
  stays RGBA8 and the Java side turns XDR off.

### 6.4 Final in-session prices (run `20261007-191014-sdr-r6`, final build, AC power, balanced, DRS off)

| Scene | On | Paused (M2.1 look) | On again | Price | Bible budget |
|---|---|---|---|---|---|
| Nether (wastes, 360 spin) | 4.66 ms (215 fps) | 4.07 ms (246 fps) | 4.66 ms (215 fps) | **+0.60 ms** | P ~0, Q +0.2 (assumed per-pixel lighting already paid) |
| End (main island) | 4.41 ms (227 fps) | 3.26 ms (307 fps) | 4.44 ms (225 fps) | **+1.17 ms** | "like the overworld minus clouds" (shadows ~0.7-1.0 + VL beams 0.4-0.5) |
| Overworld noon, XDR highlights on / SDR-screen mode / on | 11.98 ms | 11.61 ms | 11.77 ms | **~+0.25 ms** | +0.2-0.4 (P) |
| Aurora (only on aurora nights) | - | - | - | **0.48 ms if every pixel were aurora sky**; ~0.15-0.25 ms in a real night view (30-50 % of the screen is sky above the horizon) | P 0.06 / Q 0.12: **over** |
| Camera in lava / powder snow | - | - | - | ~0 (one noise tap per pixel, only while inside) | ~0 |

Shader microbenchmarks (`tools/shade/dimstime`, every pixel of 3024x1964 paying, minus an empty pass, no game running):
aurora 0.48 ms, End sky 0.58 ms, Nether fog 0.14 ms, camera media ~0 ms.

Three runs (r1, r4, r6) gave the same prices within 0.1 ms. CPU load was normal during the perf segments (median 128 %; the
peaks are the game's own start-up). Every price is a difference inside one game session, so it is solid even though the
absolute numbers move between runs (other agents' games and builds share the Mac).

In plain words: **the Nether look costs about half a millisecond, the End look a bit over one millisecond, XDR a
quarter of a millisecond.** Both dimensions stay far faster than the overworld (Nether ~215 fps, End ~225 fps vs ~85 fps
at noon with everything on, DRS off), so nobody will feel it. The Nether is over the bible's line because the bible
assumed its terrain was already lit per pixel; in M2.1 it still used vanilla's flat lightmap.

### 6.6 Distant Horizons sanity (instance "mcopt DEV-DH", run `20261007-192932-sdr-dh`)

- Overworld shots with DH (noon, forest, sunset, night torches, rain): normal, no change from M2.1.
- **Nether with DH had no haze at all**: DH pushes vanilla's fog away itself, and our fog density followed vanilla's
  (now huge) fog end, so it went to zero. Fixed (`59a6d0d`): the density uses vanilla's own Nether distance whatever
  other mods did. Checked in run `20261007-195108-sdr-dh2`: all six Nether shots with DH now look like the ones
  without it. Remaining: DH's far LODs in the Nether are not fogged (our fog leaves the pixels DH drew, which have no
  depth for us), so a few distant shapes show as dark unfogged silhouettes (`dh_nether_soul.jpg`). Fogging them needs
  DH's depth: FT1 work.
- **Dark dots on near edges in front of the LODs (#205, 2026-12-25).** The fog went by this frame's jittered depth and the colour is
  the resolved one, so an edge pixel whose sample was empty kept its near terrain without fog. On an edge (the 2x2 depths hold both
  terrain and nothing) the fog is now weighed by the near share of TAA's two-layer depth, as in the End. Thin dark pixels within 3 px
  of those edges, main / fixed, one game run: soul sand valley 1758, 2133 / 75; warped forest 427, 420 / 69; lava sea 367, 351 / 70;
  basalt deltas 194, 200 / 59; wastes 127, 146 / 38; crimson forest 121, 114 / 56. Cost +0.10 ms (5.66 -> 5.76 ms, four 6 s spins
  each, M1 Max, 2560x1440 at 75 %, DH 3.4.1). Reading the resolved depth at every pixel cost +0.21 ms and removed no more. It was
  also wrong for a surface that just appeared: its share grows from 25 % over ~14 frames, so the fog came in late.
  Filmed in the soul sand valley, walking, turning, and with a wall placed in front of the LODs: no trail, and the wall has its
  settled fog from its first frame.
  The first form put the fog over the pixel's mixed colour, weighed by the near share w: too dark by w (1 - w) (1 - T) (LOD - near),
  a soft continuous line on a smooth wall (the lava sea; sharpening is not the cause, it is there without it). Now the LODs' colour
  is taken out first and only the near part gets the fog. It is the mean of the four neighbours past the edge's blend whose resolved
  depth has nothing near, and at most what the pixel holds. Line on the opening's top edge, median levels of 255, first form / now:
  4.7 / 1.3 at 75 %, 7.6 / 2.3 at 50 %. Pixels that change by more than 4 levels from frame to frame, still camera, lava sea: 1038 /
  57. Same cost (main 5.70, first form 5.82, now 5.81 ms, four spins each, one run). Tried: one neighbour, toward this frame's empty
  depths: a thinner line still (0.7 and 0.5), but it flickered as much as the first form or more (soul sand valley 1979 against 973).
  The near share settles slowly on a still camera (7 % a frame), so the outline of a block that just came or went could keep a wrong
  fog. On the test wall it does not show: the outline is within about 1 level of its settled look from the next frame on; when the
  wall goes, 2 levels fade in ~0.2 s (main: 3.5). Measured on the earlier forms, which take the same share.
  What stays: faint dashes, most in small openings, and a short dark line where a level edge lies on the render pixels' border.
  `mcopt.shade.vl.taaDepth=0` is the old picture.
- **End with DH is broken, but not by this module**: a grey checkerboard / coloured noise over the whole frame. A baseline
  with the End look off (`-Dmcopt.shade.dims=false`, run `20261007-194816-sdr-dh-base`, i.e. M2.1's End) is just as
  broken (worse: coloured noise over the sky, the island olive-green), so it comes from the M2 base + Distant Horizons
  in the End (FT0 only tested the overworld). Confirmed with the delivered M2.1 jar itself + DH (run
  `20261007-200443-sdr-dh-m21`, `dh_end_island_BROKEN_m21.jpg`): identical breakage. Gael's M2/M2.1 instances have no
  DH, so nobody sees it today. A temporary "End look off with DH" guard was reverted for that reason.
  Owner: the DH/FT1 work (or the M3 integrator). Repro: `mcbench-run --direct --instance "mcopt DEV-DH" ... --jvm
  "-Dmcopt.shade=true -Dmcbench.dims=end -Dmcbench.standardShots=false" --scenes shots`.

### 6.5 How it looks (work/release/M3-skydims-screenshots/)

- **Nether**: each biome has its own air: orange glowing haze over the wastes and the lava sea, deep red in the crimson
  forest, teal in the warped forest, blue-cyan smoke in the soul sand valley, grey ash in the basalt deltas. Distance
  dissolves into coloured smoke instead of vanilla's flat fog wall; ceilings glow warm from the lava below. The crimson
  forest is the most monochrome (orange-red everywhere, it is mostly above the lava sea).
- **End**: pale lilac island under a violet "dead star" with real shadows (the pillars cast them), a deep indigo sky with
  sharp stars, a faint nebula and a few groups of light beams rising from the void near the horizon. Tuned today: the
  first cut had a wall of beams all around and bright cyan nebula clouds; now -0.4 EV, sparse low beams, fainter nebula.
- **Aurora** (forced on for the shots): soft green curtains with violet lower edges and a faint crimson top, drifting
  slowly; no banding (6 dithered layers smoothed by TAA).
- **Inside lava**: a glowing, churning orange with darker edges; **inside powder snow**: bright cold frost.



## 7. The End's sky, 2026-12: galaxies, a black hole, and air in layers

Three additions to `shadeEndSky`/`shadeDimsFog`, each behind its own live key. They are End-only: the sky pass and the dims
fog run nowhere else, and the overworld pays one compare. The End's water fallback keeps the bare dark disc (it calls
`shadeEndEclipse` with `detailed=false` and no strength, as before).

| What | Key | Where | Notes |
|---|---|---|---|
| Two galaxies | `mcopt.shade.endGalaxies` (`lookExtra.z`) | `shadeEndGalaxy`/`shadeEndGalaxies`, `shadeEndSky` | Analytic on the direction: an exponential disc, a bulge with no arms inside it, a logarithmic spiral of 2 and 2 arms that turn slowly (`t * 0.0025` / `t * 0.0016`: about half an hour a turn), and a dust lane between them. Tinted from `horizon[6]/[7]`, so the styles keep the palette. World-fixed, like the End's stars (the dimension has no sun, so its sky does not turn). |
| A black hole | `mcopt.shade.endBlackHole` (`lookExtra2.x`) | `shadeEndEclipse`, `shadeEndHoleBeam` | The dark disc was already the anchor for the key light. Added: a tilted accretion disk (3.7 horizon radii, magenta to white-hot at its inner edge, beamed on the side turning toward the eye), and the photon ring, beamed the same way. The disk is worked out **before** the horizon's rim because that rim is additive light: the disk's near side can only hide it by taking it away first. Left whole, the rim read as the outline of an eye. |
| Air in layers | `mcopt.shade.dims.endFog` (`lookExtra.w`) | `shadeDimsSlab`, `shadeDimsFog` | The End's air was one homogeneous medium (the Nether already had `shadeLayerDepth`). Now a band: dense through the islands, thinning above into the void the discs hang in and below into the abyss, and its light goes the same way: the scatter is the palette's violet at island height, the light the old cool blue term added is now the same violet, and below the islands the in-scatter fades to under a third. The density carries the depth; only the light is taken away below, which is what makes the abyss read bottomless. |

**Measured** (offline, this M2 Mac, 3024x1964, every pixel paying — the real sky pass covers only the pixels terrain
doesn't): the two galaxies add +0.32 ms to the End sky fragment (1.28 → 1.60 ms, medians of 40). The black hole and the
fog were not timed separately: both are a few dozen instructions on the same pass, and the fog's noise sample was already
there.

### 7.1 The fog and the emitters are violet, not indigo (2026-12-18)

The fog's own colour was `0x1A1030`: linear red at 0.35 of the blue (an indigo), and `END_FOG` 0.05. Both changed:

| | before | after |
|---|---|---|
| `ShadeDims`, End fog (sRGB) | `0x1A1030` | `0x2A0F38` |
| its linear red / green over blue | 0.35 / 0.18 | 0.59 / 0.12 |
| `END_FOG` (luminance at `E_REF`) | 0.05 | 0.042 |
| the air's own colour on screen at island height, fully fogged (`v/(1+v)`, 2.2 gamma, offline harness) | (77, 56, 120) | (86, 45, 107) |

The offline check renders a strip of the End's stone receding from 8 to 900 blocks through `shadeDimsFog`, so the far end is
the air's own colour: the old fog arrived at a blue-indigo, the new one at a dark violet, its linear red 0.59 of its blue
(0.35 before) and its green nearly halved. Only geometry is fogged in the End (`shadeEndFogLayer` passes the sky through), so this is the colour distant islands
fade into.

The coloured lights got the same treatment, so the radii around the End's emitters are the dimension's purple rather than a
torch's orange:

| | before | after |
|---|---|---|
| `ColorLights.sourceOf`, class 4 ("purple") | nether portal, crying obsidian, amethyst, respawn anchor | + `end_rod`, `end_portal`, `end_gateway` |
| its colour, `SHADE_CL_CLASS[4]` / `EMITTER_COLORS[4]` | (0.68, 0.42, 1.00) | (0.62, 0.26, 1.00) |
| `DynLightTable.VIOLET` (that class's tint, items) | (0.69, 1.00, 10.15) | (1.02, 1.00, 16.40) |
| an End crystal's tint in the End (`DynLights.END_CRYSTAL`) | (0.83, 0.85, 7.35), pink-magenta, intensity 1.05 | `DynLightTable.VIOLET`, intensity 1.0 |

An end rod is the End's most common light (level 14) and it was torch-coloured: a warm orange pool on end stone. The class is
still as bright as a torch of its level (`SHADE_CL_LUMW` keeps the luminance), so this is hue, not brightness, except for the
crystal: its pink-magenta carried a luminance of 0.93 at intensity 1.05, the violet 1.00 at 1.0 (1.00 against 0.98, as bright).
Class 4 is shared with the Nether: the nether portal's pool loses 38 % of its green over its blue (0.42 → 0.26) and reads a
deeper violet. `tools/shade/gipixelcheck/LookLamps` (its palette copy follows) passes on the new class with the same hue
tolerance (largest channel difference 0.0002) and keeps every class's luminance at a torch's.

**Verified:** `metal:build`, `validate.sh` (`validate: ALL OK`), `lang/check.py` (1040 texts, 0 problems), and both new
`ShadeLook` lanes measured at their bytes with a probe kernel against the real `shade_look.metal` in all four variants
(`lookExtra` 1328, `lookExtra2` 1344, the older fields unmoved). The look was judged offline by rendering `shadeEndSky`
and `shadeDimsFog` through a throwaway harness (equirectangular, 62- and 70-degree views) before any of it was committed.

**Not checked:** any of it in game — in particular how the black hole reads at the End's own exposure (the offline
previews use a hand-set palette), whether the galaxies survive the End's bloom, and the cost of the fog on a real frame.

### 7.2 The air under the islands (2026-12-18, rewritten 2026-12-19 for the strips, reshaped for thick fog)

`shadeDimsFog` can only ever be a film on geometry — the final pass hands sky pixels through — so the space under the islands
stayed empty sky whatever the haze's colour was. `shadeEndVoid` (called at the end of `shadeEndSky`; `end_sky.fs` and the final
pass both pass their pixel for the jitter) is the medium itself, built to the recipe for Bliss's `lib/end_fog.glsl`.

**What it got wrong, and why the screen said so.**

| Symptom | Cause | Fix |
|---|---|---|
| Strips radiating from one point, smeared wedges, long thin bands along the view | the swell that sets the height of the mass's top was a **single value per ray**, probed 90 blocks out from the eye: one number over the whole column of air, so it shaded as strips drawn *along* the rays. The probe was also an **`atan2` about the world's y axis**, which has a pole wherever the probe crosses the eye's own `x, z` — the screen drew the pole as spokes fanning out of one pixel. | `shadeEndSwell`: the baked noise read through a coarse coordinate (12-block cells, drifting 2 blocks/s), evaluated **per step**. One texture read, no pole, no value shared down a ray. `hueMix` (which of the two deep colours a ray shows) stays per ray on purpose — it is low frequency and, without the `atan2`, smooth in direction. |
| Hard-edged dark rectangles and slivers of another colour | `exp(-tau)` cuts the sky behind the mass, so any *step* in `tau` at a fixed screen position draws its own contour: the tail term was still paid on a ray that broke out early, so `tau` stepped by up to 6.9 at whichever step the break landed on. | a ray that is already optically solid drops its tail (`lastDens = 0` before the break): it needs nothing behind it. |
| Flat patches with hard, jagged coasts — the ones that read as blotches | **the in-scatter was summed without a transmittance factor**: `sum += lit * ext * 0.30 * exp(-s * 0.0045)`, and `ext` is proportional to the step's *length*, so the far (long) steps counted as much as the near ones and nothing weighted a sample by the air in front of it. Anything that truncates the march — the early-out, the render distance, a thin ray's last step — then steps the brightness, and an opaque medium draws those steps as patches. Removing the early-out made the patches vanish, which is what pointed at it. | emission-absorption: `Ts = exp(-ext)`, `sum += lit * T * (1 - Ts) * kGlow`, `T *= Ts`, with the early-out on `T` rather than on `tau`. The sum is now bounded by `lit`, continuous in every parameter, and independent of where the march happens to stop. |
| Horizontal striping in the mass | four separate things, all of them y-only: the `0.1 sin(0.05 y)` ripple riding on the noise (a band every 126 blocks of height); a field flattened to 17 blocks vertically against 7.7 horizontally (the noise's y axis is the texture's, so the structure stacked in layers); a shoulder 35 blocks long, which drew the mass's whole top as one horizontal line; and the two-tone tint keyed to the optical depth reached at that *sample*, which switched between samples. | ripple removed; the field sheared with height and brought to 12 blocks vertically; the shoulder opened to 110 blocks; the tint keyed to height and the hue to the ray. |

**The field, as it stands — thick fog, not banks.**

| Piece | Here |
|---|---|
| Where it sits | the top of the mass is at `voidHeight = 30 ± 14`, *below* the islands (tops 60-75), so the eye looks down into the sea of fog instead of sitting in its top. At 58 the frame was crossed by the mass's own horizon and every band in it showed. |
| Height envelope | `exp(-max(y - 4, 0) * 0.060)` — an e-fold every 17 blocks — times a 110-block shoulder. The *steep* gradient is what makes it read as thick: an opaque mass shows only the air at the eye, and within 20 blocks of the eye every ray of the frame is inside one cell of the field, so it washes flat. Thin air up high pushes the visible surface 40-60 blocks down, where the rays have spread across several cells, and that surface is the billows. |
| 3D field | the dimension's tileable noise as a world-space fbm, `kFieldXz = 7` (~8 blocks) and `kNoiseY = 0.085` (~12 blocks up), **sheared with height** (`float2(0.031, -0.013) * y`) so its isosurfaces are tilted rather than flat |
| Density | `h * (0.25 + 0.75 * smoothstep(0.22, 0.85, n))`: a wide cut with a floor, so there are no gaps to read as separate clouds. (0.12 + 0.88 left thin patches for the sky to show through.) |
| Light | indigo/violet high (`0.18, 0.12, 0.32`), magenta and pale cyan deep (`0.30, 0.055, 0.24` / `0.10, 0.17, 0.26`), plus the End's flash from below. Two shadings on top: the *body* of a billow is darker than its thin edges (by its own density), and **the mass twelve blocks above the sample shadows it** — one extra read per step. That shadow is where the billows come from: the integral of a smooth density field along a ray is smooth in every direction and has no shape in it at all. |
| Budget | `kExt = 0.110` per block at full density (opaque by ~60 blocks down; the void is *full*, no star under the islands comes through), `kGlow = 1.05`, and the tail at `kTail = 2.6, kTailGlow = 0.35` — the far void is depth, not glow |
| March | 12 steps, `ds = max(2, 0.45 s)`, reaching ~110 blocks, then the tail; every step jittered inside its own length; early-out at `T < 0.008` |
| Gates | `mcopt.shade.endVoid` (live, 0-200 %, 1 = as released) in `ShadeLook.lookExtra2.w`, with its row on the menu's **Nether/End fog** page; a ray that never comes near the world costs one compare |

**Measured** (this machine, 3024x1964, `graze.metal` — a look out over the void, every pixel marching):

| | sky pass, void off | void on | the void's share |
|---|---|---|---|
| first version (8 steps, per-ray `atan2` swell) | 1.97 ms (p10 1.48) | 9.15 ms (p10 5.65) | ~7.2 ms |
| 12 steps, per-step swell, before the transmittance fix | 2.80 ms (p10 1.49) | 9.59 ms (p10 6.25) | ~6.8 ms |
| this one (12 steps, emission-absorption, one shadow read) | 1.53 ms (p10 1.51) | 7.42 ms (p10 7.36) | ~5.9 ms |

Absolute milliseconds on this machine drift by ±50 % between runs (it throttles: the 2.80 ms in the middle row and the 1.53
here are the *same* sky pass), so the on-minus-off difference within one session is the number to trust. The first attempt at
a per-step swell used three sines and cost **17.9 ms** — more than the entire march; that is why it is a texture read now.

**Harness fidelity, fixed 2026-12-19.** The offline preview encoded its fake fbm as half in `[0.5, 1)`, while the real bake
writes `saturate((fbm - 0.5) * 1.9 + 0.5)` over the whole of `[0, 1)`. Every preview before this — including the ones the
earlier tuning was judged on — understated the density contrast about fivefold.

**Known limits.** With 12 steps the samples are 10-70 blocks apart at the far end, so the deepest half of the mass carries no
detail and the *visible surface* can only sit at a sample position; the per-step jitter turns that edge into noise for the
temporal resolve, and this harness has no TAA, so it should read better in game than in the frames this was tuned on. Fixing
it properly is a resolution problem, not a shading one — see below.

**Next, in order:** the march belongs in a half- or quarter-resolution pass with a depth-weighted bilateral upsample, not in
the sky pass — 4x fewer pixels for a low-frequency medium, which buys 24-32 steps at under the current cost. The same pass can
clamp `tEnd` to `sceneLinearDepth` so island undersides get a soft contact fade on the last step
(`saturate((sceneDepth - tCurrent) / step)`) instead of being left to `shadeDimsFog`'s analytic in-scatter, and the slab clamp
(`tStart`/`tEnd` against `voidHeight + 25`) belongs there too: today a ray spends its first steps in clear air above the band,
because the sky pass has no depth. The per-step fbm should also become one or two `texture3d.sample` reads on a baked 64^3 R8
tileable tile (the clouds module already bakes one; R8 in L1 on Apple GPUs is cheaper than the reads here).

**Seen offline only.** The preview harness renders `shadeEndSky` from a hand-set palette and a synthetic fbm, at a fixed
camera; it shows the sea of fog, its billowing top, the two-tone and the filled void, but not the motion, the depth-buffer
contact, or the temporal resolve's handling of the jitter. Not verified in game.

### 7.3 Half-resolution End void pass (2026-12-31)

The march above (twelve steps, three noise reads a step) was paid per full-resolution sky pixel: ~5.9 ms at 3024x1964
when every pixel marched. It now runs in its own pass at **half the world's live render size**
(`ShadeEndVoid.java`, `shade_post.metal` `shade_end_void_volume`, `shade_dims.metal` `shadeEndVoidVolume`), before the
world passes, into `ShadeResources.endVoid` (slot 20, RGBA16F: in-scatter rgb, transmittance a). The sky passes
(`end_sky.fs` and `shade_post.metal`'s `shade_end_sky`) call `shadeEndSkyTex`: with `SHADE_DIMS_END_VOID` (bit 8 of
`ShadeLook.dimTint.w`, set only while the pass ran) they take one bilinear tap and compute `sky * a + rgb`; otherwise they
run the old inline march (`shadeEndSky` / `shadeEndVoid`), so the pass failing or being off is pixel-identical to before.
The texture size follows `mcopt.shade.endVoid.scale` (live, 0.25–1, default 0.5), in live render pixels (the TAAU
sub-rect), so DRS resolution changes reallocate only the small volume texture and no window resize is needed. The medium
is low-frequency, so half resolution keeps the look (the depth-weighted bilateral upsample and the scene-depth clamp
from the notes above still need a depth-aware pass and remain next). Inside the march, `shadeEndSwell` is skipped for
samples with `p.y <= 26`: `voidHeight` is at least 16, so `smoothstep(voidHeight + 10, ...)` is exactly zero there and h
is independent of the swell read — the same image with one fewer texture read per deep step. The pipeline is built with
the post chain in `ShadePost.init` (`shade_end_void_volume`, RGBA16F) and a failure leaves the inline fallback in place.
`ShadeResources` grew to 21 entries (`mcshade.m SHADE_RESOURCES`): the new `endVoid` is id 20, with padding in
`shade_look.metal` so both `contactPrev` (19) and `endVoid` (20) keep their ids in the variants without `SHADE_AO` or
`SHADE_SSGI` (checked with Metal reflection: milkyWay 0, aoPrev 17, ssgiPrev 18, contactPrev 19, endVoid 20).

Not measured in game: the GPU saving (expect ~4x less marched work, roughly 5.9 -> 1.5 ms of the full-screen worst case,
plus ~0.1 ms for the upsample) and the half-resolution edge on the void's visible billows. Check with the End sky view and
`mcopt.shade.endVoid.scale=1` as the inline-resolution reference.

### 7.4 Bliss-style End storm (2026-12-31)

The End look is now a storm wrapped around the main island instead of a quiet sea below it. It is gated by the two
existing live keys: `mcopt.shade.endVoid` (0..2) and `mcopt.shade.dims.endFog` (0..2); at their defaults (1) the storm
is on, setting either to 0 restores the earlier look.

- **Height**: `shadeEndVoidVolume` anchors at island level: `voidHeight = 85 + 25 * (swell - 0.5)` (72.5–97.5),
  `shoulder = mix(1, 0.15, smoothstep(voidHeight, voidHeight + 90, y))`, `h = exp(-max(y - 64, 0) * 0.018) * shoulder`.
  Full density now covers the island and obsidian pillars (y 60–110) and the shoulder thins over 90 blocks so straight
  up still shows a faint opening (~15 %). The old `y <= 26` swell skip is removed; the exact replacement skips the
  swell read only when `y <= 72` (below the minimum `voidHeight` the shoulder is 1 for every swell).
- **Swirl**: noise coordinates use polar twist about the island: `r = length(p.xz)`, `angle = atan2(p.z, p.x)`,
  `swirl = angle + r * 0.012 - t * 0.08`, `swirlXZ = (cos(swirl), sin(swirl)) * r`; `p.y` scale 0.065, time drift
  `(0.025, 0.012)`. A 2x density wall multiplies `smoothstep(35, 110, r)` outside the central arena.
- **Palette / flash**: `high = (0.14, 0.15, 0.22)`, `deepA = (0.09, 0.08, 0.16)`, `deepB = (0.12, 0.16, 0.24)`;
  the End flash adds `(0.62, 0.80, 1.0) * flash.w * 0.55 * smoothstep(0.2, 0.8, n)` across the whole volume instead of
  only the deep layer.
- **Geometry fog**: `shadeDimsFog` End band is now `shadeDimsSlab(mid.y, 0, 115, 55)` (pillars inside the dense band)
  and `END_FOG_SIGMA = 0.015` (was 0.0045), so outer islands dissolve. The below-y-34 0.3 in-scatter darkening is gone;
  `Sc` blends (75 % at `endFog = 1`) toward slate-indigo `(0.12, 0.14, 0.21) * (0.85 + 0.30 n)` plus the cold flash
  term, matching the skybox storm.
- **Sky** (`shadeEndSkyBase`, storm factor `saturate(min(endFog, endVoid))`): zenith gradient becomes deep slate-indigo
  `(0.03, 0.035, 0.06)` blending to the storm horizon; galaxies drop to 15 %, nebula to 45 % and stars to 55 %; the
  black hole's accretion disk/photon ring (`lookExtra2.x`) is hidden (the dark eclipse disc that anchors the key light
  stays); above the storm the 15 % shoulder keeps a faint starry opening.
- **Behind terrain only**: the void pass still runs before the world passes (behind terrain and pillars), not composited
  in front of them; a depth-aware composite would need the scene depth after the opaque pre-pass and a separate pass.

### 7.4.1 Visible billows and storm flashes (2026-12-31)

The first storm pass read as a smooth haze rather than clouds: the 0.25 density floor plus a 2x outer wall and
`kExt = 0.110` made every ray opaque in a few blocks (only the first noise cell was ever seen), the body/overhead shading
was low contrast, and the colour ramp saturated as soon as `tau` passed ~0.7. Changes:

- Density now has gaps and arms: `core = smoothstep(0.38, 0.80, n)`, `arm = mix(0.55, 1.35, hueMix)`,
  `dens = h * (0.05 + 0.95 * core) * arm * (1 + 0.6 * smoothstep(35, 110, r))`; `kExt = 0.085` (still opaque through the
  wall, but several billows are visible before it). Body/edge contrast: `lit *= mix(1.30, 0.42, smoothstep(0.25, 0.80, n))`
  and overhead shadow `0.18 + 0.82 * exp(-2.8 * smoothstep(0.10, 0.80, nUp))`.
- **Storm flashes** (`mcopt.shade.endStorm.flashes`, live, default true): the End had no weather lightning, only vanilla's
  `sky.endFlashIntensity` (dragon/End event), so the previous flash terms almost never fired in normal play. `ShadeDims`
  now schedules procedural flashes while the End storm is on: every 2.8–7.3 s, a 2–3 pulse event over 0.75 s (attack
  25 ms, decay ~85 ms), random azimuth, elevation 8–63°, peak 0.7–1.5 (plus the vanilla End flash, whichever is stronger).
  It drives `ShadeLook.flash.w` and `flash.xyz`, lighting the storm volume (directional phase toward the flash), the
  geometry fog (`Sc`), the End sky flash and End terrain (`shadeLitDimsExtra`).

### 7.4.2 Storm lighting: blue plasma inside, galaxy key outside (2026-12-31)

The storm blocks the End's normal sky, so the old ivory/lavender galaxy key light and its 12 % warm island bounce lit the
yellow end stone alone and the storm read warm/orange. Lighting now follows the camera's immersion in the storm:

- `ShadeLook.endStorm.x` (new field at byte 1360, `ShadeDims.stormInside`) is `1 - smoothstep(110, 160, cameraY)` while
  `endVoid` and `dims.endFog` are on: **1 inside** the storm, **0 above its ceiling**.
- **Inside**: the End key light and ambient blend (by `stormInside`) to a **blue plasma key** `(0.18, 0.52, 1.00)` at
  1.10× the old key luma, direction mostly straight down from the storm top (slight tilt along the old key's azimuth);
  ambient `(0.18, 0.44, 1.00)`, ground 0.62×, sides 0.85×, no warm bounce. Terrain in the storm is lit cool blue; the
  End stone stops reading orange. The End flash/storm flashes remain cyan-white and still add on top.
- **Plasma glow**: `shadeEndVoidVolume` adds `(0.10, 0.38, 1.00) * 0.55 * topGlow * (0.35 + 0.65 smoothstep(0.2, 0.8,
  nUp))` in the upper storm volume (p.y 55–150, fading at 210), and `shadeEndSkyBase` adds an overhead plasma glow
  (`0.10, 0.38, 1.00`, `smoothstep(0.08, 0.55, dir.y)`, noise-modulated) in storm sky. Both fade with `storm` / `endStorm.x`.
- **Exiting** (y 110–160): `endStorm.x` and `shadeEndStorm` fade to 0, so the key light/direction blend back to the
  galaxy/black-hole End key (`endLight`, lavender-white + ambient), the storm sky gradient/plasma/galaxy-dim/black-hole-hide
  fade out, and the normal End sky with galaxies, nebula, stars and the eclipse disc returns; the void medium's height
  envelope already thins above the island, so looking down from above still shows the storm below.

### 7.4.3 Cloud structure instead of a veil (2026-12-31)

The 7.4.1 field still integrated to a smooth veil: a 0.05 floor, wide `smoothstep(0.38,0.80)`, cell ~7.7 blocks and
full-step IGN jitter (which TAA averaged into haze while moving). Now:

- `kFieldXz = 10` (~6.6-block cells), `kNoiseY = 0.080`, plus a detail octave `nd = noise(a * 2.4 + (11.3, 4.7))`;
  `field = n + 0.22 * (nd - 0.5)`, `core = smoothstep(0.46, 0.68, field)` (narrow: clear gaps + crisp dense cores),
  floor 0.02, arms 0.35–1.45, outer wall 1.8x.
- Step jitter in the central half of each step (`0.25 + 0.5 * ign`) instead of the whole step: the moving-camera
  noise that TAA smeared into haze drops, while still frames keep noise instead of a step-lattice contour.
- Shading: `body = smoothstep(0.20, 0.70, field)`, `lit *= mix(1.55, 0.32, body)`, overhead `0.12 + 0.88 exp(-3.2 *
  smoothstep(0.20, 0.70, nUp))`, height lighting `mix(0.65, 1.25, smoothstep(55, 110, p.y))`, stronger top plasma glow
  (`0.10, 0.42, 1.00 * 0.90`), flash term ×0.85 on `field`.
- Geometry fog (`shadeDimsFog`) gets the same higher-contrast modulation in storm mode: `tau *= mix(0.35, 1.65,
  smoothstep(0.35, 0.72, n))` and storm colour `× (0.55 + 0.90 * nShape)`, so distant terrain fades through patchy banks
  rather than uniform fog.

### 7.4.4 Hurricane eye around the main island (2026-12-31)

The raised envelope (`h` full below y=64) covered the main island itself and dragged the old low void sea up to it. Now:

- **Radial eye**: `ring = smoothstep(55, 105, r)` from the island centre; the storm (height envelope and wall) only exists
  in the ring (and beyond, thickening 1.5x out to 170). The main island/arena (r < 55) and the obsidian pillars inside it
  are clear of storm cloud.
- **Low void sea stays low**: inside the eye the density is a separate low layer `hVoid = exp(-max(y - 12, 0) * 0.075) *
  (1 - smoothstep(45, 70, y))` — full only below y≈12 and gone by island height y≈70 — so the bottom void fog no longer
  sits up in the island. Outside the ring the storm wall (`hStorm * ring`) covers island height and the pillar and sky
  band; above the eye the 15 % shoulder opening still shows faint stars.
- All cloud structure, swirl, plasma, flash and lighting work unchanged; `shadeDimsFog` geometry fog still closes distant
  islands from the outside.

### 7.4.5 Gray denser fog, sky composite after TAA, world-anchored dither (2026-12-31)

Three problems from the first in-game look:

- **Too blue / too bright plasma**: storm palette is now gray-slate `high = (0.17, 0.18, 0.21)`, `deepA = (0.10, 0.10, 0.13)`,
  `deepB = (0.14, 0.16, 0.19)`; storm sky zenith/horizon gray (`(0.045, 0.048, 0.055)` to `(0.17, 0.18, 0.21)`), plasma key
  desaturated `(0.42, 0.55, 0.78)`, ambient `(0.40, 0.50, 0.70)`, plasma glow `(0.18, 0.36, 0.72)` at reduced strength.
- **Could see past it**: extinction back up (`kExt = 0.115`), a 12 % gray fog floor between billows
  (`dens = h * (0.12 + 0.88 * core) * arm * wall`), wider core (`smoothstep(0.42, 0.70, field)`), stronger outer wall
  (1.8× from r 70–160) and higher-contrast geometry fog remain so the wall closes long views.
- **Pixelated, pixels fixed to the screen**: two causes:
  1. The End void was composited in the sky pass, so TAA reprojected the finite storm volume with its rotation-only sky
     reprojection, anchoring/lagging it to screen direction and smearing it while moving. The half-res `endVoid` volume is now
     composited in `shadeFinalScene` **after TAA**, only over depthless (sky) pixels and before the dimension fog;
     `shadeEndSkyTex` emits only the base sky when the pass bit is set, still the inline fallback when it is not.
  2. The step dither hashed the screen pixel (`pixel.x/y`), a fixed screen-space grain. It now hashes the first sample's
     world position (`eye + dir * 1.5`), so the grain moves with the camera and world.

Not measured in game: the look at End exposure, the storm's cost at 4K (same half-resolution march; the swirl adds
`atan2`/`cos`/`sin` per step) and the interaction of the new fog density with Distant Horizons in the End.

### 7.4.6 Orange/blue fixes: blue-slate plasma, exposure on the volume, storm light direction (2026-12-31)

- **Plasma key/ambient**: `(0.42, 0.55, 0.78)` / `(0.40, 0.50, 0.70)` multiplied the yellow end-stone albedo
  (~0.72, 0.75, 0.35 linear) to a **green-cast** grey (simulated top face ~(167, 183, 160)); it no longer read orange but was
  not blue either. The plasma key/ambient are now `(0.36, 0.44, 0.95)` / `(0.34, 0.42, 0.92)`, chosen so blue dominates red
  and green after the albedo product; the simulated lit end stone is cold grey-blue (~(166, 180, 180) at the storm's
  exposure), and side faces only get the blue ambient.
- **Exposure on the storm volume**: the post-TAA composite added `sr.endVoid.rgb` (pre-exposed radiance) to `c` (exposed
  scene radiance) without multiplying by `ex`, so the storm clouds were up to `1/ex` too dark against the sky and terrain.
  Now `c = c * ev.a + ev.rgb * ex`, matching the inline sky path `shadeOut(sky * a + sum)`.
- **Storm light direction**: `ShadeDims.end` blended the key direction toward overhead inside the storm, but
  `ShadeShadows.beforePack` overwrote `f.sky.lightDir` with `ShadowPass.lightDir` (always the fixed 55-degree
  `endLight()`), so the terrain still shaded from the side. `ShadeDims.endLightNow()` now exposes the storm's overhead
  direction (a few degrees off vertical) to `ShadowPass.prepare`, which uses it for the End shadow map; only two directions
  exist (overhead inside, fixed galaxy key above), switched at `stormInside > 0.5` so the far cascade stays cached except
  on entry/exit.
- **Consistent storm gate**: `shadeEndVoidVolume` now checks `lookExtra.w` (`mcopt.shade.dims.endFog`) like the sky/lighting
  gate does, and `ShadeEndVoid.decide` skips the pass when it is off. Before, with `dims.endFog = 0` the clouds still drew
  while the storm sky and plasma key did not, leaving the old warm galaxy key under grey clouds.

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK), `tools/shade/own/check.sh`, `tools/shade/lightingcheck/run.sh`,
`tools/lang/check.py`. Not verified in game; the sRGB numbers above are CPU simulations of the palette and grade, not
captures.

### 7.4.7 The orange was the firework light and the fog slid with the camera (2026-12-31)

In-game report after 7.4.6: the End was still orange on the island (it stopped over the void) and the fog "teleported".

- **Orange = the elytra firework's dynamic light**: the 22:13 player save shows the tester was flying with elytra + firework
  rockets (`minecraft:firework_rocket` + elytra). `FireworkRocketEntity` is a level-13 `ROCKET` dynamic light at the player
  whose amber base `SHADE_DL_WARM` × tint `(0.90,1.58,4.13)` is warm white: on end stone it adds a strong orange radiance
  that swamps the plasma key within its 13-block reach — and with `mcopt.shade.user.endFog=3` (the tester's slider) the
  dense fog left only that near terrain visible, so the island glowed orange and the void (no terrain in reach) did not.
  End crystals and held torches did the same on a smaller scale.
  Fix: `shadeStormDynamic(c, L)` in `shade_m2.metal` cools a local dynamic light to luma × `(0.70, 0.84, 1.18)` and cuts it
  to 25 % inside the storm (`L.endStorm.x`), applied to terrain dynamic light (opaque, water, glint, GI-received), entity
  dynamic light, and `shadeLit2`'s `torch` term in the End storm. Outside the storm and in the other dimensions `endStorm.x`
  is 0 and the old numbers are returned exactly. Verified offline through the production shader: plasma-lit end stone
  displays sRGB ~(185,195,196); adding a 2-block firework light gives (189,199,198) cooled vs (205,207,201) uncooled.
- **Fog sliding/teleporting**: the storm's opacity/colour field was sampled at `mid` = camera + 0.5 × (surface - camera),
  so for a fixed piece of terrain the noise point moved at half the camera's speed; with the 3× user fog setting and the
  0.35..1.65 `nShape` modulation the fog banks visibly swept across the island while flying. The storm field now samples
  `pw` = the fragment's world position (`camera + wp`), and the height band uses `pw.y`. The radial band also now
  multiplies by the ray distance `d` (the old `1.5 * slab` term was a constant, not extinction per block) and is scaled to
  `8 * d` outside the eye (`ring = smoothstep(55, 105, r)`), with only 15 % inside the eye; `END_FOG_SIGMA` is back to the
  original 0.0045 so the base haze doesn't choke the arena (the tester's 3× slider had become 10× thicker with 0.015).
  Storm in-scatter is `(0.095, 0.110, 0.155) * (0.55 + 0.90 nShape)`, matched to the storm sky/void (~sRGB 90-120 instead
  of the previous bright grey ~160). Offline shader check at the End exposure: inside the eye at 15 blocks ~(175,186,187)
  (near the lit stone), fully fogged outside ~(93,90,123), storm sky ~(92,95,107), storm void ~(53,72,101).
- **Void volume jitter removed**: the half-resolution volume is composited after TAA, so its per-pixel step jitter was never
  temporally filtered; the "world-anchored" hash used `eye + dir * 1.5`, a point 1.5 blocks from the camera, so it churned
  several cycles per block of flight. Steps now sample their midpoints deterministically (same image, no temporal noise).

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK), `tools/shade/own/check.sh`, `tools/shade/lightingcheck/run.sh`,
`tools/lang/check.py`.

### 7.4.8 The orange while the dragon boss bar was up was the Nether palette (2027-01-01)

Report after 7.4.7: the End was still orange, but only until the boss bar disappeared; coming back afterwards was fine.

Root cause: `ShadeFrameUpdater` took the dimension from `SkyRenderState.skybox`, which is filled by
`SkyRenderer.extractRenderState`. `LevelExtractor` only calls that when `LevelRenderer.skyRenderer` is non-null, and that
object is built lazily by `addSkyPass` — the pass the game does not add while `BossOverlay.shouldCreateWorldFog()` is true
(the Ender Dragon fight). So during the fight `SkyRenderState.skybox` stayed `NONE` (its reset value) for the whole time;
`ShadeFrameUpdater` mapped `NONE` to `DIM_NETHER`, and the End was shaded with the Nether palette (orange fog, lava
up-light, warm ambient; `cloudlike fog idle: dimension 1` in the log, no `End void`, no End diagnostics). As soon as the
dragon died the boss bar vanished, `renderSky` came back, `SkyRenderer` was built and the skybox became `END`; on later
visits `SkyRenderer` already existed, so only the fight was orange. `ShadowPass.prepare` had the same dependency (no End
shadows during the fight).

Fix: `ShadeFrameUpdater.skybox(sky, level)` falls back to `ClientLevel.dimension()` when `SkyRenderState.skybox` is
`NONE` (Overworld / End; NONE in the Nether stays NONE). Both `ShadeFrameUpdater.update` and `ShadowPass.prepare` use it.
Temporary End diagnostics removed.

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK), `tools/shade/own/check.sh`, `tools/shade/lightingcheck/run.sh`,
`tools/lang/check.py`. Not verified in game yet.

### 7.4.9 The storm fog read as a spherical shell around the player (2027-01-01)

Report after 7.4.8: the fog was "really spherical around the player" once the End storm showed during the dragon fight.

Cause: both storm fogs used a clean radial eye around the island origin: `shadeEndVoidVolume` multiplied the storm height
envelope by `ring = smoothstep(55, 105, rXZ)` with a 12 % density floor, and `shadeDimsFog` multiplied the storm
extinction by `mix(0.15, 1, ring(smoothstep(55, 105, length(pw.xz))))` with only a `0.35..1.65` noise modulation. The
dragon fight is on the main island, inside that eye, so the smooth radial ramp surrounded the player as a round haze
shell; the density floor made the inner wall an even translucent sphere instead of cloud billows, and the geometry fog
multiplied the radial shape by `d` and the noise by `0.35..1.65`, so it stayed a uniform shell around the camera.

Fix: the eye boundary now follows the cloud field at the sample (`n` in the volume, `nStorm` in geometry fog):
`ring = smoothstep(52, 105, r + (n - 0.5) * 34)`, with r < 28 fully clear in the volume. In the volume the 12 % floor
fades in only from r 95 to 150 (`floorDens`), so the inner wall is made of cloud cores, not a smooth haze shell. In
geometry fog the bank modulation is now `mix(0.08, 1.9, nShape)` (clear gaps between dense cores) and the storm
in-scatter contrast is `(0.68 + 0.64 * nShape)`. Long views still close in the outer wall (`floorDens` from r 95-150,
the volume's outer wall factor).

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK), `tools/shade/own/check.sh`, `tools/shade/lightingcheck/run.sh`,
`tools/lang/check.py`. Not verified in game yet.

### 7.4.10 Geometry fog marched through the world storm field (2027-01-01)

Report after 7.4.9: the fog still read as spherical and tied to the player rather than the world.

Cause: `shadeDimsFog` still evaluated the storm at the fragment endpoint only and multiplied by camera distance
(`tau = sigma * L.lookExtra.w * 8 * d * shape(pw)`), with `sigma` already including `endFog` and the dragon's 1.5x
multiplier. So optical depth grew with the distance from the camera in every direction, not with the amount of storm air
between camera and fragment; moving the player moved the whole clear/fogged ball around them. The 8x factor was also on
top of `sigma` (endFog applied twice in that term), which made the ball opaque at ~10 blocks with the tester's slider.

Fix: `shadeDimsFog`'s End-storm path is now a 4-step world-space march from the camera to the fragment (`p = eyeW + wp *
(i + 0.5) / 4`), sampling the same world storm field as the sky volume (world-anchored 3D-ish noise, noise-displaced eye
`ring = smoothstep(52, 105, r + (n - 0.5) * 34)`, height band `shadeDimsSlab(y, 0, 115, 55)`, billow `core =
smoothstep(0.42, 0.70, n)`, outer floor from r 95-150, wall thickening). Optical depth is the line integral of
`sigma + stormK * density` (`stormK = 0.075 * endFog` per block at full density), so banks stay fixed in the world:
flying into one thickens the fog, clear gaps stay clear, and the fog no longer forms a shell around the camera. The storm
in-scatter is a single slate colour (no endpoint noise patchwork) plus the flash term; the old non-storm End/Nether paths
are unchanged.

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK), `tools/shade/own/check.sh`, `tools/shade/lightingcheck/run.sh`,
`tools/lang/check.py`. Not verified in game yet; the march adds 4 baked-noise reads per End terrain pixel in the final
pass (not yet measured in ms).

### 7.4.11 The sky storm read as strips (2027-01-01)

Report after 7.4.10: the fog still moved out of the way when approached (the geometry fog was still distance-keyed in the
build being tested; 7.4.10's world march addresses that), and the storm read as strips, not fog.

Cause of the strips: `shadeEndVoidVolume` folded the two horizontal coordinates into one before the 2D noise read:
`a = float2(dot(swirlXZ, float2(0.0152, 0.0107)) * kFieldXz, p.y * kNoiseY) + ...`. The noise was therefore constant along
the horizontal direction perpendicular to the dot vector, extruded into long (swirled) spiral sheets: stripes across the
sky. Fix: read the baked noise over both horizontal axes as a true 2D fbm and shear it with height:
`a = swirlXZ * 0.152 + p.y * float2(0.062, 0.055) + t * float2(0.025, 0.012)` (cells ~6.6 blocks horizontally, layers
~12 blocks vertically), and `nUp` samples `a + kFieldShear * 12.0`. The geometry-fog march uses the same construction
(2D horizontal noise, cell ~20 blocks, vertical shear `p.y * (0.035, 0.028)`).

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK), `tools/shade/own/check.sh`, `tools/shade/lightingcheck/run.sh`,
`tools/lang/check.py`. Not verified in game yet.

### 7.4.12 True 3D storm noise (2027-01-01)

Report after 7.4.11: viewed from inside the island the storm still read as diagonal wisps from bottom-left to top-right,
and they slid upward as the camera moved toward them.

Cause: both storm fields were a 2D noise sampled on a plane sheared with height (`q = xz * scale + y * shear`). Level sets
of that construction are extruded along a slanted 3D direction: on the cylindrical wall around the island it draws
parallel diagonal sheets, and moving horizontally shifts the samples along the extrusion, so the wisps slide. Changing the
shear direction only changed the direction of the wisps.

Fix: a real 3D tileable noise texture, independent of the clouds module: `mc_shade_noise3d` in `native/mcshade.m`
builds a 64^3 RGBA8 4-octave value fbm (tileable, periods 4/8/16/32) once, exposed as `ShadeResources` slot 21
(`texture3d<half> endNoise3d`; `SHADE_RESOURCES` 22, published in `ShadeFrameUpdater`). `shade_dims.metal` samples it
through `shadeDimsNoise3d`:
- `shadeEndVoidVolume`: `q = float3(swirlXZ, p.y) * (1/48) + drift`, `n = noise3d(q)`, `nUp = noise3d(q + y*12/48)`;
  the 2D detail read is gone (the 3D fbm has its own octaves), and the eye/height/shading formulas are unchanged.
- `shadeDimsFog` storm march: `nq = noise3d(p * (1/48) + drift)` at each of the four ray samples.
The geometry-fog and sky fields are now genuine world-space 3D densities: no diagonal extrusion, and approaching the wall
gives normal perspective rather than a slide.

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK), `tools/shade/lightingcheck/run.sh`, `tools/lang/check.py`.
Not verified in game yet.

### 7.4.13 See-through gaps, weird top (2027-01-01)

Report after 7.4.12: parts of the storm were still see-through, and the top part looked weird.

- **See-through**: the eye ring used the same noise sample `n` as the cloud density, so a low-density gap also pulled the
  inner wall inward; combined with the removed density floor and the tighter `core` threshold there were holes. The 3D
  noise texture now bakes an independent field in G (`mc_shade_noise3d`, 2 octaves), the eye ring uses `G` (`±22` blocks)
  while the clouds use `R`, the core threshold is `smoothstep(0.36, 0.68)`, and a 16 % fog floor is back throughout the
  storm air (no smooth shell now: the boundary is noise-displaced and decorrelated from the density).
- **Weird top**: two causes. `nUp` added its 12-block offset to `q.y` (a horizontal axis, because `q = (swirlXZ, y)` puts
  height in `q.z`), so the overhead lighting read a horizontal neighbour; it now offsets `q.z`. And the End eclipse disc
  and rim (at the galaxy key direction, 55 degrees up) were kept in the storm sky although the storm's key light is
  overhead; `shadeEndSkyBase` now fades the whole eclipse out with storm (`mix(sky, eclipse, 1 - storm)`), so the upper
  sky holds only storm clouds/plasma. Geometry fog samples the 3D texture at `p / 56` (14-block banks) for the 4-step
  ray march.

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK), `tools/shade/lightingcheck/run.sh`, `tools/lang/check.py`.
Not verified in game yet.

### 7.4.14 Infinite cyclone, plasma balls at the top (2027-01-01)

Report after 7.4.13: the top still looked like a static texture/wisps running into the top of a dome; wanted a raging cyclone
going infinitely high, with yellow and blue plasma balls at the top for light/ambience.

- **No ceiling**: `shadeEndVoidVolume` dropped the `shadeEndSwell` shoulder and the `exp(-(y-64)*0.018)` loss; `hStorm = 1`
  (the wall of the eye goes up indefinitely). The upper-hemisphere reject moved from y 240 to 900, and the End geometry
  fog's slab is now `shadeDimsSlab(y, 0, 1000, 100)` instead of capping at 115.
- **Raging motion**: cyclone twist grows with height (`angle + r*0.018 + y*0.006 - t*0.34`, was `- t*0.08`), and the 3D
  noise drifts faster with an updraft (`x +0.030, y(horizontal) -0.020, height -0.045` tiles/s; geometry fog uses the same
  drift) so the wall boils instead of sitting like a texture.
- **Plasma balls**: `shadeEndPlasmaOrbs(dir, t)` draws four orbiting yellow `(1.0, 0.80, 0.36)` / blue `(0.30, 0.52, 1.0)`
  glowing cores with halos and independent pulses high in the eye (above the storm, pre-exposed radiance so bloom catches
  them). The upper storm volume's glow is now the same yellow/blue plasma mix, pulsing with the cloud field (`topGlow`
  from y 70 up, no ceiling fade), replacing the old blue-only glow; terrain key/ambient stay blue-slate.

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK), `tools/shade/lightingcheck/run.sh`, `tools/lang/check.py`.
Not verified in game yet.

### 7.4.15 Plasma balls rise over the island centre and cross each other (2027-01-01)

Follow-up look: the plasma balls should move upward and pass through each other, with blue dominant directly above the End
island's centre, and the storm has no top because those balls are the top.

- `shadeEndPlasmaOrbs(dir, f, t)` is now a world-space set of five balls over the island centre, not sky directions: three
  blue (`0.28, 0.50, 1.00`, radius 22, stagger within 2.5 blocks of x/z = 0, 1.15x gain) climb the central column, two
  yellow (`1.00, 0.78, 0.34`, radius 15, circling ~12 blocks around it) climb at different speeds (18-38 blocks/s) over
  y = 100..860 and cross/overlap the blue ones on the way; each wraps with an envelope fade at the ends. Rendered from
  the camera's world position with angular-size cores and halos, so they have real parallax and bloom.
- The upper storm's plasma glow is biased blue directly above the island centre (`centreBlue = 1 - smoothstep(20, 75, rXZ)`
  added to the noise mix), yellow further out, and slightly stronger (`1.05`), so the top of the infinite cyclone reads
  as those plasma balls.

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK). Not verified in game yet.

### 7.4.16 Funnel cyclone, plasma top core with HG scattering, jittered 16-step march (2027-01-01)

Implemented the suggested raymarch/cyclone structure in the existing half-resolution End void pass (`shadeEndVoidVolume`):

- **Funnel wall**: `shadeEndFunnelR(y)` widens the vortex from 78 blocks at the island to 128 blocks by y 420 (anvil flare),
  still noise-displaced from the independent G field and kept open over the arena (`ring *= smoothstep(36, 62, rXZ)`).
  Geometry fog uses the same funnel radius.
- **16-step jittered march**: 16 steps growing 24 % each (covers ~190 blocks + tail), each jittered inside its step by a
  spatial interleaved-gradient offset (`ign`, static rather than animated because the volume is composited after TAA).
- **Plasma top core**: a blue core hangs over the island centre at y ~220 (`blueCore`, gentle vertical bob, turbulent
  tendrils perturbing its distance with the 3D noise) and a yellow core crosses it (`yellowCore`, orbiting 14 blocks and
  bobbing ±55 blocks). Direct emission is integrated along the ray (`emission * T * ds`), and each cloud step is lit by
  Henyey-Greenstein forward scattering (`shadeEndHG`, g = 0.65) from both cores (blue stronger, yellow weaker), so the
  inside of the cyclone wall glows toward the top. The sky layer still draws the rising yellow/blue balls that pass through
  each other above the island centre.
- The volume stays a pre-world half-res pass composited after TAA over sky pixels; terrain still gets the depth-aware
  side of the storm through `shadeDimsFog`'s world march (a depth-aware volume composite remains the documented
  follow-up).

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK). Not verified in game yet.

### 7.4.17 Denoise pass for the jittered End void march (2027-01-01)

Report: the 16-step jittered storm showed a diagonal grid/dithered grain.

Cause: the interleaved-gradient step jitter was static and the half-res `endVoid` buffer was composited raw in
`shadeFinalScene`, so the screen-space offset pattern read as a fixed diagonal pixel grid.

Fix:
- `shade_end_void_blur` in `shade_post.metal`: separable 7-tap Gaussian (binomial 1 6 15 20 15 6 1 / 64), run H then V at
  half resolution into a second RGBA16F target (`ShadeEndVoid.blurred`, `ShadePost.endVoidBlurPipeline`), and the result
  is what `ShadeResources.endVoid` publishes. The final composite already samples it with `filter::linear` and only over
  sky pixels (`d <= 0`), so no depth test is needed in this blur; terrain keeps the depth-aware fog path.
- Jitter is now animated per frame (`shadeNoise(pixel, f.flags2.x)`) so the residual noise is temporal rather than a fixed
  grid, and the blur averages it spatially before compositing.

Checked: `:metal:build`, `tools/shade/validate.sh` (ALL OK). Not verified in game yet.
