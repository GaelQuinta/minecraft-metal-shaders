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
  (live, default true): ambient Nether motes' albedo luminance lifted to a floor of 0.16, hue kept. r3 shots: spores now blue
  specks instead of black dots (`work/release/M3.3-screenshots/dims_nether_warped_before.png` / `_after.png`, full-res crops);
  basalt's white ash unchanged (no dark specks in either). Originally applied to every `SHADE_ENT_PARTICLE` in the Nether,
  which also boosted dark block-breaking particles (`TerrainParticle`, darkened by 0.6x vertex colour) to a uniform bright
  floor (e.g. glowing red Netherrack debris); `DimsMoteParticleMixin` now tags only `SuspendedParticle` and `AshParticle`
  with `ShadeSelfLit.TAG_MOTE` (14) in `UV2.y`'s low nibble so `shadeDimsMote` runs only on them.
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


