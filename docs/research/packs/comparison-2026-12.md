# Other shader packs in December 2026: what they offer, and a suggested roadmap

This note compares Metal Shaders with 19 entries in the source list, counting related editions together and including
the Euphoria Patches add-on. The roadmap is a proposal for discussion.

**How the comparison was made (2026-12-11).** For most packs, the current release was downloaded from Modrinth and
its `shaders.properties` and lang files were read: together they list every menu option. Modrinth changelogs, GitHub
READMEs and documentation fill the gaps. The main sources of each pack are listed at the end.

- Some claims could not be checked against a primary source. Those are marked *(uncertain)*.
- **Costs are estimates, not measurements.** They are scaled from the M4 numbers in `docs/research/apple-gpu.md` and
  `docs/research/packs/photon-and-permissive.md` (section 6.3). Each item still needs its own before/after timing.
- **Other packs are references for design.** [Mellow](https://modrinth.com/shader/mellow) is MIT-licensed. Our
  [source policy](../../shader-bible.md#8-licensing-what-code-may-be-adapted-and-the-attribution-required) limits reuse
  to specific approved sources and revisions. Mellow is outside that list. For Photon, the policy covers only
  approved files from MIT snapshot `26c2906e`.

## Where we stand

Strengths that no pack running on Iris matches on a Mac:

- **We run on the Mac at full features.** Several packs say Apple GPUs are not supported:
  - Photon, Noble and Reverie say so;
  - the Photonics add-on says so;
  - Complementary forces coloured light off on macOS.

  The packs that do support Macs stay light (Steadfast, Super Duper Vanilla, Sildur's), or run through an OpenGL
  translation layer (Luster through GLA). The features the leading packs build on compute, SSBOs or voxels work here
  natively: coloured light, TAAU with dynamic resolution, MetalFX, HDR/XDR output.
- **Path-traced lighting on hardware ray tracing (M3 and later).** The packs either work in screen space or trace
  voxels in software.
- **Our own looks:**
  - painterly and Fantasy styles;
  - gem sparkles and the glowing ores volume;
  - cave look and cave air;
  - storm skies tied to coherent weather;
  - rainbows over far land.

  [PR #122](https://github.com/GaelQuinta/minecraft-metal-shaders/pull/122) proposes preserving glowing mobs' own
  colours and adding a separate look for the glow squid. Those changes were pending at the time of this comparison.
- **Water** on a par with the best packs: waves and swell, caustics, refraction, foam, waterfalls, reflected clouds,
  torch caustics.

## Feature comparison

✓ = has it · ~ = partly · ✗ = no

| Area | Metal Shaders | Photon | Eclipse | Complementary | Others worth noting |
|---|---|---|---|---|---|
| Physical sky, aurora, Milky Way, rainbows | ✓ | ✓ | ✓, plus a real moon orbit with eclipses | ✓ | Alpha Piscium: real constellations |
| Cloud types | cumulus, altocumulus, cirrus, storm, daily humidity variation | **6 named types, a different sky each day** | 4 layers; lightning lights the clouds | planar and volumetric | Nostalgia: shaped from the cloud texture |
| Soft and coloured shadows | ✓ | ✓, plus screen-space shadows | ✓, plus a flashlight | ✓ | Rethinking Voxels: sharp block-light shadows |
| Ambient occlusion | vanilla AO, labPBR material AO, traced AO on M3+ | SSAO / GTAO | from Bliss | SSAO | Bliss, Noble: ray-traced AO |
| Coloured block light | ✓ (volume) | ✓ (voxels) | ✓ (flood fill) | ✓ (voxels; items and mobs too) | |
| Global illumination | path traced, M3+ only | with Photonics | screen-space GI and Photonics support | ✗ | Kappa, Alpha Piscium: screen-space GI |
| labPBR | normal, AO, specular, emission | full, **POM** | full | full | |
| Built-in materials for vanilla blocks | traced path only | ~ | ~ | **its signature** | |
| Reflections on rough surfaces | roughness-aware labPBR environment reflections, optional screen reflections in #110 | ✓ | ✓ | ✓ (through voxels) | |
| Rain, puddles, ripples | ✓ | ✓, plus sandstorms | ✓, plus snow and sand storms | ✓ | |
| Water that reacts to the player | ✗ | ✗ | **✓** | ✗ | Rethinking Voxels |
| Foliage | waving, plants make way | ✓ | **generated grass blades** | ✓ | |
| Post | bloom, DOF, motion blur, vignette, sharpening | + lens flare, tonemap choice | + camera effects | + styles | Luster: local exposure, lens flare with ghosts |
| Stylised and accessibility | Fantasy, painterly | pixelated shadows | camera grid | outlines, pixelated light | MakeUp: colour-blindness modes |
| Nether and End | ✓ (fog, nebula, flash) | ✓ | ✓ | ✓ | Solas: End black hole with a disk; Euphoria: blood moon |
| Far terrain | Distant Horizons | DH, Voxy | DH, Voxy | DH | |
| Seasons | ✗ | ✗ | ✓ | with Euphoria | Bliss |

Features found in three packs or more that we could add or extend:
- GTAO/SSAO;
- screen-space detail in rough labPBR reflections (opt-in in #110);
- POM;
- built-in materials in the raster path;
- screen-space contact shadows;
- lens flare and chromatic aberration;
- biome atmospheres;
- more cloud shapes and biome-specific weather on top of `CloudWeather`'s daily humidity, warmth and wind.

## A suggested roadmap

**Path tracing needs M3 or later.** On M1 and M2, lighting is raster only, so the first tier is raster work that
improves every Mac.

The M1 column is the expected fit on a base M1 GPU (7–8 cores, 68 GB/s), estimated:
- **light:** fine on any M1;
- **moderate:** fine on M1 Pro/Max; on a base M1, only in the higher presets or at a lower resolution;
- **heavy:** Ultra on the biggest chips only.

The "Already in progress" column lists open work that the item touches.

### Tier 1: table stakes, for every Mac

| # | Feature | Why | M1 | Already in progress |
|---|---|---|---|---|
| 1 | GTAO, half resolution with temporal accumulation | The largest gap: corners and interiors look flat without M3. Its bent normals can also aim the sky light. About 0.10–0.25 ms on an M4 (estimate). | light | |
| 2 | Built-in materials for vanilla blocks in the raster path | Specular on polished stone, metal and ice without a resource pack. The table exists in the traced path (`ptgi_surface_defaults.metal`). | light | |
| 3 | Screen reflections on rough labPBR surfaces | A [synthetic M4 benchmark](../apple-gpu.md) measured 6.1 ms for 16 full-screen SSR steps at native resolution. The 0.3–0.5 ms estimate for selected pixels needs an in-game measurement of #110. | moderate | #110 |
| 4 | POM for labPBR, with self-shadowing | In every major pack that reads labPBR. Needs a distance limit. | moderate | |
| 5 | Screen-space contact shadows | Small details, and beyond the shadow map's reach. | moderate | |
| 6 | Lens flare and chromatic aberration | Cheap post effects that nearly every pack offers. | light | |
| 7 | Distant Horizons 3.4 | DH 3.4 changed the LOD data layout. The 26.4 port handles the new format. The 26.3 integration targets 3.4.0 and 3.4.1 alongside 3.3.3 and 3.3.4. | light | #117, #112 |

### Tier 2: visible differentiators, building on what exists

| # | Feature | Notes | M1 |
|---|---|---|---|
| 8 | More cloud types by biome | Build on the daily variation in `CloudWeather` with congestus, cumulonimbus, noctilucent and cirrocumulus clouds. The taller types need more march steps. | moderate |
| 9 | Biome atmospheres; lightning lighting the clouds | Sandstorms, snowstorms, humid jungles and swamps, mostly fog colour and density. | light |
| 10 | Water that reacts to the player | A small height simulation around the player, as in Eclipse. Done, opt-in: `docs/dev/WAKE.md`; needs a look and a price in game. | light |
| 11 | Night sky: shooting stars, eclipses, blood moon; fireflies | All in the sky pass or as particles. | light |
| 12 | A richer End sky (black hole with a disk) | Sky pass only. | light |
| 13 | Seasons: leaf colours, leaves and snow on the ground | Snow cover exists. | light |
| 14 | Generated grass blades | Much geometry and overdraw: Ultra only. | heavy |

### Tier 3: styles and accessibility (cheap, widens the audience)

| # | Feature | M1 |
|---|---|---|
| 15 | Outlines, pixelated shadows and light, cel shading | light |
| 16 | Colour-blindness modes, named colour schemes | light |
| 17 | Camera effects (water on the lens, damage, low health), tilt-shift, framing grid | light |
| 18 | Tonemap choice with a side-by-side comparison; local exposure | light |

### Tier 4: long horizon

| # | Feature | Notes |
|---|---|---|
| 19 | Finish phases 1–2 of `docs/dev/PTGI_ROADMAP.md` | Many of its features exist behind test switches and have not been seen in a world yet (#120). |
| 20 | Sharp shadows from block lights by ray tracing | The most praised feature of Rethinking Voxels and Photonics. Natural on M3+ hardware ray tracing. |
| 21 | Screen-space GI for M1/M2 | In the manner of Alpha Piscium (ReSTIR) or Kappa: the GI path for Macs without hardware ray tracing. heavy on M1. |

### Additions on 2026-12-17

New items from a second pass over the code. Each was checked against `main` (15ec1a40) so that none repeats what
already exists. The numbers continue from 21, and the Tier column says where each item would sit.

| # | Feature | Notes | Tier | M1 |
|---|---|---|---|---|
| 22 | Torches, lanterns and lava lighting the air | The fog banks and the light shafts scatter only the sun's and the moon's light, so a lantern in a misty cave lights the walls but not the mist. Bliss lights its fog from its flood-fill light. Our coloured-light volume (`colorlight.metal`) holds light levels and knows nothing of walls, so the march needs a visibility test first, or the light leaks through walls. | 2 | moderate |
| 23 | Weather that stays where it fell | Wetness, puddles and snow cover follow the camera's biome (`ShadeWeather`). A coarse grid around the player, with cells of about 4 blocks, would keep the snow in a snowy biome after the player walks into the plains, and dry the ground only where the rain has stopped. It is the base for item 13's snow on the ground. | 2 | light |
| 24 | One wind for foliage, rain, clouds and water | Foliage and rain share `ShadeWeather`'s wind. The clouds follow `CloudWeather`'s wind (vanilla's east to west by default), and the water's waves keep a fixed direction. One direction and the same gusts for all of them, with vanilla's cloud direction kept as a choice. | 2 | light |
| 25 | Block lights' highlights on polished surfaces | With item 2's materials, a sea lantern, glowstone or froglight next to polished stone or metal would leave a highlight in the shape of the block: an area light by linearly transformed cosines (Heitz et al. 2016), for the one to four nearest lights. Matte surfaces pay nothing. | 2 | moderate |
| 26 | Sun halo (22°) and sundogs | The daytime counterpart of item 11: a thin ring around the sun under cirrus, and sundogs when the sun is low. Sky pass only. | 2 | light |
| 27 | Heat shimmer over lava, fire and campfires | It exists only over distant Nether terrain (`shade_dims.metal`), not in the Overworld and not over nearby lava. A small screen-space offset above hot blocks. | 2 | light |
| 28 | Photo mode | A still camera accumulates many jittered frames in HDR, tone maps them once and saves a PNG (optionally a linear EXR), without the GUI. Costs nothing during play. | 3 | light |
| 29 | Steady thin foliage in the distance | Only if shimmer remains after #166: an alpha test with a threshold hashed in world space, which keeps the coverage of grass and leaves across mip levels (Wyman and McGuire 2017, hashed alpha testing). | 1 | light |
| 30 | A quality budget per effect | When frames run long, first lower the steps of the most expensive effects (SSR, SSGI, light shafts, clouds), with hysteresis, before dynamic resolution drops. Switched off while benchmarking, so that runs stay comparable. | 4 | light |
| 31 | Off-screen reflections on polished blocks | Water keeps a panorama of what has left the screen (`ShadeWaterPano`). Other polished surfaces fall back to the sky. A few small probes anchored in the world and filled from visible surfaces could answer SSR's misses. Stop if the panorama and the sky already cover most cases. | 4 | moderate |
| 32 | Light from behind the camera on M1/M2 | Screen-space GI (item 21) can't see a light behind the camera. The idea: sparse irradiance probes over a coarse occupancy grid, updated a few rays at a time (after DDGI, Majercik et al. 2019), without hardware ray tracing. Start with a research spike: can the chunk data give occupancy and emission cheaply? | 4 | heavy |

More detail on existing items:
- **10, water that reacts to the player:** a height field of 128 × 128 cells of a quarter block each (32 × 32 blocks
  around the player), and a damped wave equation in a compute pass at a fixed step. Up to 8–16 impulses a tick come
  from the player, boats, mobs and dropped items. The field's slope adds to the current wave normals and foam; the
  geometry doesn't move. With no water nearby there is no work. Target: about 0.25 ms on an M1 Max.
- **13, seasons:** shift the biome's grass and foliage tint, not the texture, so that resource packs keep their look.
  Apply the same curve to Distant Horizons terrain, and leave seasons off by default. The snow on the ground builds on
  item 23.
- **18, local exposure:** compute a low-resolution log luminance, blur it along edges, and cap the correction to a few
  tenths of a stop (0.3–0.7 EV), so that a cave mouth or a window stays readable without flattening the contrast. Off
  must leave the picture unchanged.

Considered and not proposed:
- MetalFX in place of our TAAU: [apple-gpu.md](../apple-gpu.md) measured MetalFX's temporal scaler alone at 3.3–5.5 ms
  on an M4 at 3024×1964, against 0.62–1.26 ms for a custom TAAU.
- Made-up texture detail on Distant Horizons terrain: the seam is LOD geometry (#167), and DH gives no texture to
  recover.
- Rebuilding the lighting around radiance cascades.

Not proposed: Voxy. Upstream needs OpenGL 4.6, and the one Apple Silicon port targets Minecraft 1.21.11 with Sodium on
OpenGL, bridging into it through an IOSurface. Its licence is all rights reserved. Distant Horizons stays the far-terrain
path.

### Status on 2026-12-26

Where each of the 32 items stands. "Merged" is on `main` (15ec1a40, 2026-12-16); "open" is a pull request waiting for
review, so it is built but not on `main` yet; "claimed" is an issue where the work has been agreed.

In short: 4 merged (1, 3, 7, 21), 7 built and open (2, 4, 5, 6, 10, 11, 12), 5 in part (8, 9, 15, 19, 20), 1 claimed (32)
and 15 not started (13, 14, 16, 17, 18, 22 to 31).

| # | Feature | Status | Where |
|---|---|---|---|
| 1 | GTAO / ambient occlusion | Merged: CORTAO at half resolution with temporal accumulation, three tiers. Open: on Distant Horizons terrain | #136; #154 |
| 2 | Built-in materials, raster path | Open | #141 |
| 3 | Screen reflections on rough labPBR surfaces | Merged, opt-in. Toksvig smoothness mips for labPBR are merged too | #110; #153 |
| 4 | POM with self-shadowing | Open, with soft block edges and labPBR porosity | #140 |
| 5 | Screen-space contact shadows | Open: on the CORTAO pass, opt-in. #142 will keep only its specular occlusion; #185 has a version of its own, and only one should land | #203 (on #154); #142, #185 |
| 6 | Lens flare and chromatic aberration | Open, opt-in: sun glare, lens reflections, an optical ring and chromatic aberration | #181 (#170) |
| 7 | Distant Horizons 3.4 | Merged: 3.3.x and 3.4.x both supported. Open: 3.5.0, with its new terrain format and block ids | 9c99b87c (#117, #134); #210 (#207) |
| 8 | More cloud types | In part: cirrus intortus and an altostratus high sheet, and a daily weather from 20 day types; not yet by biome | #150 |
| 9 | Biome atmospheres; lightning lighting the clouds | In part: a lightning flash lights the sky and the storm deck; no biome atmospheres yet | #99 |
| 10 | Water that reacts to the player | Open, opt-in: ripples and a wake for players and their boats; not yet for mobs or dropped items | #177 |
| 11 | Night sky: shooting stars, eclipses, blood moon; fireflies | Open, opt-in: shooting stars, star twinkle and Milky Way; meteor showers; blood moon; fireflies; stars mirrored in water; the night horizon. Eclipses come with an optional moon orbit | #194, #199, #202, #201, #195, #197 (#174); #209 (#191) |
| 12 | A richer End sky (black hole with a disk) | Open, opt-in | #161 |
| 13 | Seasons | Not started | |
| 14 | Generated grass blades | Not started | |
| 15 | Outlines, pixelated shadows and light, cel shading | In part: pixel-locked sun shadows open, opt-in. No outlines or cel shading yet | #173 (#144) |
| 16 | Colour-blindness modes, named colour schemes | Not started | |
| 17 | Camera effects, tilt-shift, framing grid | Not started | |
| 18 | Tonemap choice; local exposure | Not started | |
| 19 | PTGI roadmap phases 1–2 | In part: of its 20 items, 8 are in a preset, 7 in part, 5 behind a switch. Open: fixes, and traced light on the first-person hand | [PTGI_ROADMAP.md](../../dev/PTGI_ROADMAP.md), #120, #126, #148, #151; #178, #182, #188, #190, #193 |
| 20 | Sharp shadows from block lights by ray tracing | In part, inside path tracing: lamp light is traced with shadow rays to the lamps. Without path tracing, bmachek has a working prototype for M3 and later, with no pull request yet | [PTGI_ROADMAP.md](../../dev/PTGI_ROADMAP.md), #171 |
| 21 | Screen-space GI for M1/M2 | Merged: one bounce on the CORTAO pass, Low and Normal tiers. Open: on Distant Horizons terrain | #145; #154 |
| 22 | Torches, lanterns and lava lighting the air | Not started | |
| 23 | Weather that stays where it fell | Not started | |
| 24 | One wind for foliage, rain, clouds and water | Not started | |
| 25 | Block lights' highlights on polished surfaces | Not started; builds on item 2 | |
| 26 | Sun halo (22°) and sundogs | Not started. The optical ring of #181 is a reflection in the lens, not this halo in the sky | |
| 27 | Heat shimmer over lava, fire and campfires | Not started | |
| 28 | Photo mode | Not started | |
| 29 | Steady thin foliage in the distance | Not started: waits for #166, and is needed only if shimmer remains after it | |
| 30 | A quality budget per effect | Not started | |
| 31 | Off-screen reflections on polished blocks | Not started | |
| 32 | Light from behind the camera on M1/M2 | Claimed: probes for M1 and M2 first, starting with an offline bench | #200 |

Work outside the list since the proposal:

| Area | Merged | Open |
|---|---|---|
| Distant Horizons | Steady far terrain and a Custom preset (#127); the seam with the near terrain (#129, #132) | The dry lake bed over near water (#204); dark dots on near edges in the Nether (#212); the black End sky on 26.4 (#213) |
| Water | Waves that stay clean in long sessions (#121); no daylight in cave pools (#119); reflections at the screen's edges on Ultra (#152) | A cheaper lake (#196); a cheaper and cleaner reflection seen from below (#214, #215) |
| Flicker and resolution | | Canopies, particles, grass and plants (#166); light shafts on leaves (#165); shadow edges behind stained glass (#169); TAAU output with Distant Horizons (#164) |
| Light and colour | Lava, torches and the iteration style (#146); mobs that glow (#122) | Coloured glow only on the right blocks (#180); glow of held lamps (#193); white patches with server packs (#176) |
| Sky, fog and the End | A secondary rainbow and cloud shadows on the bow (#133); clouds that follow `/tick freeze` (#130) | Pale ghost hills at the border fog (#186); light shafts in a 3D grid (#208); the End's void and a fog page (#185) |
| Terrain and settings | | Natural terrain, experimental (#175); quality changes without a restart (#187) |

## The packs, one line each, with sources

- **Photon** (sixthsurge, v1.4, 2026-10). Six separately tuned cloud types with daily weather; per-biome Rayleigh/Mie
  fog; GTAO; variable-penumbra shadows; voxel coloured light; TAAU; Photonics and Voxy support. Says Apple GPUs are not
  supported. https://github.com/sixthsurge/photon,
  https://raw.githubusercontent.com/sixthsurge/photon/main/shaders/shaders.properties
- **Eclipse** (Merlin1809, GitHub only). An edit of Bliss, not a Photon derivative. Moon orbit with real eclipses;
  generated grass; water that reacts to the player; four cloud layers; lightning that lights the clouds; flashlight.
  The [project README](https://github.com/Merlin1809/Eclipse-Shader) lists Photonics support and the
  [shader settings](https://github.com/Merlin1809/Eclipse-Shader/blob/Unstable/shaders/shaders.properties) include a
  screen-space GI mode. The Modrinth project named "Eclipse" (`eclipseshaders`) is an unrelated
  low-end pack.
- **Complementary Reimagined / Unbound** (EminGT, r5.10, 2026-12). Hand-made materials for nearly every vanilla block;
  voxel coloured light from blocks, dropped items and mobs; reflections traced through the light voxels; pixelated
  light and outlines; profiles from Potato to Ultra. Coloured light forced off on macOS.
  https://modrinth.com/shader/complementary-reimagined,
  https://github.com/ComplementaryDevelopment/ComplementaryReimagined
- **Euphoria Patches** (add-on for Complementary). Seasons with ground cover; blood moon; End black hole and
  dragon-death effect; Nether heat haze; retro filters. https://modrinth.com/mod/euphoria-patches
- **BSL** (CaptTatsu, 10.1.9). Voxel coloured light with a screen-space fallback; outline styles, toon shading, world
  curvature; Perlin, Worley and blocky clouds; Voxy. https://modrinth.com/shader/bsl-shaders
- **Bliss** (X0nk, 2.1.2 plus an Unstable branch). Three cloud layers with ten daily weather profiles; screen-space GI
  and ray-traced AO modes; flood-fill coloured light that lights fog; seasons. https://github.com/X0nk/Bliss-Shader
- **Solas** (Septonious, 3.9). End disk and black hole; fireflies; tilt-shift; flood-fill light.
  https://modrinth.com/shader/solas-shader
- **Rethinking Voxels** (gri573; no release since 2025-06). Sharp ray-traced block-light shadows using a distance
  field; voxel GI and reflections. https://modrinth.com/shader/rethinking-voxels
- **SEUS PTGI** (E12 / HRR). Path-traced GI and reflections, OptiFine, Patreon only. Secondary sources only, since the
  Patreon pages could not be read *(uncertain)*. https://seusshaders.com/guides/seus-renewed-vs-ptgi/
- **Nostalgia / Kappa** (RRe36, 2025-02). Screen-space path tracing with a denoiser; TAAU; local exposure. Nostalgia
  shapes its clouds from the cloud texture; Kappa has volumetric water and random daily weather.
  https://modrinth.com/shader/nostalgia-shader, https://modrinth.com/shader/kappa-shader
- **Sildur's Vibrant / Enhanced Default.** Cheap; screen-space shadows past the shadow map; rain on the camera; cel
  shading; runs on Macs. https://modrinth.com/shader/sildurs-vibrant-shaders
- **MakeUp Ultra Fast** (9.6b). Every effect optional; named colour schemes; colour-blindness modes.
  https://modrinth.com/shader/makeup-ultra-fast-shaders
- **Noble** (v1.9.9). GTAO, SSAO or ray-traced AO; physical camera. https://modrinth.com/shader/noble
- **Super Duper Vanilla** (1.3.9). Settings per dimension; supports M1. https://modrinth.com/shader/super-duper-vanilla
- **Mellow** (3.5, MIT). https://modrinth.com/shader/mellow
- **Shrimple.** Sharp block-light shadows; the base Photonics targets. https://modrinth.com/shader/shrimple
- **New in 2025–26:**
  - **Alpha Piscium:** ReSTIR screen-space GI with ReBLUR denoising, epipolar light shafts, Nubis-style clouds.
    https://modrinth.com/shader/alpha-piscium
  - **Luster:** a Photon base with screen-space path tracing; lists Apple support through GLA.
    https://modrinth.com/shader/luster-shaders
  - **[Steadfast](https://modrinth.com/shader/steadfast-shaders)** targets low GPU cost and supports Apple Silicon.
- **Ecosystem.**
  - Iris features (compute, SSBOs, custom images, Distant Horizons programs, the `voxy.json` contract):
    https://raw.githubusercontent.com/IrisShaders/ShaderDoc/master/iris-features.md
  - Photonics, voxel ray tracing with ReSTIR, not supported on macOS: https://modrinth.com/mod/photonics
  - LabPBR standard: https://shaderlabs.org/wiki/LabPBR_Material_Standard
