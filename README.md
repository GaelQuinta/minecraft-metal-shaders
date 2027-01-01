<img src="media/logo/metal-shaders-logo-512.png" alt="Metal Shaders logo" width="112" align="right">

# Metal Shaders

**Native Metal shaders for Minecraft: Java Edition on Apple Silicon Macs.** Real-time shadows, volumetric clouds, god rays,
reflective water, HDR and more, written directly in Metal instead of going through OpenGL, at the full resolution of a
Retina display.

![Jungle island at sunset — Metal Shaders 2.0](media/2.0/jungle_island_sunset.jpg)

<p align="center">
  <a href="https://www.curseforge.com/minecraft/mc-mods/metal-shaders"><img alt="Download on CurseForge" src="https://img.shields.io/badge/CurseForge-Download-F16436?logo=curseforge&logoColor=white"></a>
  <a href="https://github.com/GaelQuinta/minecraft-metal-shaders/releases/latest"><img alt="GitHub Releases" src="https://img.shields.io/badge/GitHub-Releases-181717?logo=github&logoColor=white"></a>
</p>

<p align="center">
  <a href="https://www.curseforge.com/minecraft/mc-mods/metal-shaders"><b>CurseForge</b></a> ·
  <a href="https://github.com/GaelQuinta/minecraft-metal-shaders/releases/latest"><b>GitHub Releases</b></a> ·
  <a href="#install">Install</a> ·
  <a href="#performance">Performance</a> ·
  <a href="#features">Features</a> ·
  <a href="#support">☕ Support</a> ·
  <a href="#español">Español</a>
</p>

> **Alpha.** It runs well on the Mac it was built on (MacBook Pro M4), but expect bugs. Back up your worlds.

## Why

Every shader pack for Java Edition runs through Iris on OpenGL, and OpenGL on macOS has been frozen since 2011. On a
MacBook Pro M4 at its native 3024×1964, Iris + Complementary Reimagined runs at about **22 FPS**.

Metal Shaders is a fork of [mcopt](https://github.com/noahdunnagan/mcopt), a mod that gives Minecraft 26.3 a Metal
renderer and, since mcopt 0.3, its own terrain renderer (no Sodium needed). On top of it, every effect is written from
scratch in Metal Shading Language and runs inside the game's own frame, with Apple-GPU-specific tricks (tile memory,
compressed render targets, a custom temporal upscaler, and true 120 Hz ProMotion pacing). Same Mac: **140–160 FPS** at
1440p (Balanced + Auto dynamic resolution, or locked **120 FPS** with VSync on), and **85–115+ FPS** at full native
3024×1964.

## Videos

Watch on YouTube: **[Metal Shaders 2.0.1-alpha Showcase + Real-time 140+ FPS F3 Benchmark (1440p 60fps)](https://youtu.be/ZF8D87UaFPY)**

Recorded in-game on a base 14" MacBook Pro M4 (10-core GPU), unedited:

| [![2.0 Showcase video](media/2.0/video-showcase-2.0.jpg)](https://github.com/GaelQuinta/minecraft-metal-shaders/releases/download/v2.0.1-alpha/metal-shaders-2.0-alpha.mp4) | [![2.0.1 Real-time 1440p F3 gameplay](media/2.0/video-f3-2.0.1.jpg)](https://github.com/GaelQuinta/minecraft-metal-shaders/releases/download/v2.0.1-alpha/metal-shaders-2.0.1-1440p-lake-f3.mp4) |
|---|---|
| **2.0 Atmosphere Showcase** (105 s): sunsets, god rays, caves, caustics, auroras, Distant Horizons (Quality preset, scripted camera) | **2.0.1 Real-time 1440p with F3** (16 s): Balanced + Auto DRS, unlocked FPS (**141.7 fps** average while recording) |

### Gallery (2.0+ Atmosphere)

| | |
|---|---|
| ![Sunset with 2.0 atmosphere](media/2.0/sunset_2.0.jpg) | ![Morning clouds over the lake](media/2.0/lake_morning.jpg) |
| ![Cherry grove god rays](media/2.0/cherry_god_rays.jpg) | ![Birch hills at golden hour](media/2.0/birch_hills.jpg) |
| ![Coloured lights in a cave](media/2.0/cave_coloured_lights.jpg) | ![Underwater reef and light rays](media/2.0/reef_light_rays.jpg) |
| ![Aurora over the lake](media/2.0/aurora_lake.jpg) | ![Distant Horizons peaks at sunset](media/2.0/dh_peaks_sunset.jpg) |
| ![Lake at dusk](media/2.0/lake_dusk.jpg) | ![River valley sunset](media/2.0/river_sunset.jpg) |
| ![Thunderstorm and lightning](media/2.0/storm_lightning.jpg) | ![Nether soul sand valley](media/2.0/nether_soul_valley.jpg) |

## Performance

Measured in-game on a base **MacBook Pro 14" M4 (10-core GPU, 16 GB)**, macOS 26, Minecraft 26.3, **2.0.1-alpha**:

### 2.0.1-alpha real-world measurements (Balanced preset)

| Scenario | Output / Scaling | Measured FPS (2.0.1-alpha) | Notes |
|---|---|---|---|
| Lake shoreline (real-time F3 clip) | 2218×1440 · Auto DRS | **141.7 FPS** avg | Recorded live with F3 on, VSync off |
| Autumn forest god rays (real-time F3 clip) | 2218×1440 · Auto DRS | **157.9 FPS** avg | Recorded live with F3 on, VSync off |
| 120 Hz ProMotion gameplay (VSync ON or OFF) | 2218×1440 · Auto DRS | **120.0 FPS** locked | `99.5–99.8%` frames in `7–10 ms`, `0.0%` late frames, −12 ms E2E latency |
| Benchmark route (turn / flight, DRS off) | 2218×1440 · 75% fixed | **104.0 / 111.1 FPS** | `1% low` 74.6 / 97.0 FPS (`9.62 / 9.01 ms` GPU) |
| Full optimization + culling gain vs 2.0-alpha | 3024×1964 · DRS off | **+8.5–13.5% day / +13–17% night** | `1% low` up ~20% at night with dynamic lights + aurora; **+6.5–10%** with Distant Horizons |
| Water quality `Fast` (open sea, M4) | 3024×1964 | **93 → 132 FPS** | `Auto` picks `Fast` on 8-core or smaller Macs (M1 / base M2) |

For reference on the same M4 MacBook Pro: **Iris + Complementary Reimagined (OpenGL)** runs at **≈ 22 FPS** at native 3024×1964 and **≈ 43 FPS** at 1080p.

<details>
<summary>Preset × resolution baseline table (16 chunks, measured on M4 with F3 while recording)</summary>

| Preset | Output | Lake sunset | Cherry forest | Mountain sunrise |
|---|---|---|---|---|
| Performance | 3024×1964 (native) | 94 | 128 | 128 |
| Performance | 2218×1440 | 136 | 165 | 150 |
| Performance | 1662×1080 | 159 | 249 | 223 |
| Balanced | 3024×1964 (native) | 92 | 118 | 118 |
| Balanced | 2218×1440 | 137 | 148 | 142 |
| Balanced | 1662×1080 | 142 | 220 | 194 |
| Quality | 3024×1964 (native) | 55 | 85 | 78 |
| Quality | 2218×1440 | 86 | 119 | 107 |
| Quality | 1662×1080 | 113 | 179 | 155 |
| Ultra | 3024×1964 (native) | 42 | 70 | 63 |
| Ultra | 2218×1440 | 66 | 105 | 89 |
| Ultra | 1662×1080 | 92 | 155 | 126 |

*(Baseline recorded on 1.0-alpha; 2.0.1-alpha adds +8.5–17% FPS on top of 2.0-alpha plus overlap-aware DRS and true 120 Hz pacing.)*

</details>

## Features

- **New in 2.0.1: performance, true 120 Hz ProMotion smoothness, and cleaner reflections & god rays.** Full optimization pass
  across the Metal renderer and every shader pass (+5–10% FPS by day and with Distant Horizons, +13–17% at night), smart
  leaf and entity/block-entity occlusion culling, true tear-free 120 Hz VSync pacing (direct presentation, no 60 Hz frame-pairing
  cycle, no silent frame drops with VSync off, and overlap-aware dynamic resolution), cleaner water reflections without
  vertical tree-overhang curtains, and rock-steady god rays and leaf silhouettes without dark blotches or distant flickering.
- **New in 2.0: a new default atmosphere.** Golden light in the morning and afternoon, deeper shade, darker and more dramatic
  sunsets with pink and orange clouds, a blue-violet dusk, higher and smaller clouds with darker undersides, and grass and
  leaves that glow against the sun. Distant land at the edge of the render distance now melts into the sky behind it (no pale
  ghosts around mountains), the morning mist is lighter, and grass shadows are soft. **Shaders... → Atmosphere: Classic (1.2.8)**
  brings the old look back. Also new: **Water → Water quality** (Fast / Medium / Normal / Auto) for smaller Macs, where water
  settings that are off now cost nothing, and **Night sky → Shader sun** to use your resource pack's sun.
- **Shadows** from the sun and the moon (cascaded shadow maps, soft contact-hardening shadows), coloured shadows through
  stained glass, entity shadows.
- **Lighting**: sky light, block light and bounce, held lights (a torch in your hand lights the world around you, around
  corners), emissive blocks. Since 1.2.8: **coloured lights** for placed lights of a clearly different colour (soul torches
  and lanterns blue, redstone torches and ore red, copper torches green, amethyst, nether portals and crying obsidian purple,
  froglights, sea lanterns and conduits), the same colour near and far (about 384 blocks around you), stopped by walls
  (**Lighting → Coloured lights**).
- **Sky**: physically based atmosphere, sun and moon discs, stars and the Milky Way, **aurora** in cold biomes.
- **An in-game settings menu** (pause menu → **Shaders...**): about 150 settings on 12 pages (lighting, shadows, colour and
  camera, atmosphere, god rays, clouds, night sky, water, weather, foliage, Nether and End, performance), in English, Spanish, Simplified Chinese and Traditional Chinese, most
  of them applied live while you watch.
- **Volumetric clouds** with cloud shadows, lit by the sunset; or **blocky clouds**: Minecraft's own cloud shapes with volume,
  sunlight, shadows and reflections; or the game's normal clouds. Since 1.2.3, when you're up high (at the clouds' height or
  above them), the edges of clouds behind a hill or a tree no longer show through it. Since 1.2.7: smaller, better defined
  clouds with two-tone sunsets, optional altocumulus fields (**Clouds → Size / Altocumulus**).
- **God rays** (volumetric light) through forests, cave mouths and clouds; morning mist and forest air. Since 1.2.7: crisp
  shafts near you and a golden-hour mist.
- **Water**: waves, screen-space reflections, refraction, absorption, caustics, foam, **waterfalls with white water**,
  underwater fog and light shafts. Since 1.2.4, torch light fades smoothly across water (no flat square per block).
  Since 1.2.7: a long **swell** on open water (**Water → Swell**; lakes and rivers stay calm), reflections traced exactly
  for every pixel (mirrored trees and houses no longer flicker), and reflections that carry on past the screen's sides
  from what you saw a moment ago (**Water → Side reflections**). Since 1.2.8: caustics on the bottom seen from under water
  too, stronger and steadier from above (also under a cloud's shadow and at 1080p), and the clouds show in the sky seen from
  under water.
- **3D grass and plants** (experimental, off by default): generated grass blades on grass blocks and 3D short and tall
  grass. Soft shadows (ovals under blades, cast shadows from plants), trampling that can spring back or slowly rise,
  with a longer trail for you than for mobs, and lighting from held and coloured lights. Details and settings:
  [`docs/dev/GRASS.md`](docs/dev/GRASS.md).
- **Waving foliage** (since 1.2.7): leaves, grass, flowers and crops move in the wind, and plants make way when you or
  an animal walk through them (**Shaders → Foliage**). Since 1.2.8 short grass and ferns sway everywhere again, and
  resource-pack plants sway too.
- **Path-traced global illumination** (experimental): needs an M3 or newer Mac, the HDR shader pipeline (on by default; the
  experimental far terrain, `mcopt.lod`, turns it off) and **Shaders → Lighting → Improved lighting**. Turn on Shaders → Experimental → Experimental features
  and restart; it then has its own settings page there. It adds light reflected from loaded terrain and nearby emitters. Press K in a world
  to toggle it. The feature defaults to off. With it on, the game compiles the path tracer's shader pipelines for your Mac,
  for every quality level, from the title screen on (a line at the top left shows the progress), and keeps them: in macOS's
  shader cache and in a file in `mcopt-cache/ptgi` in the game folder (safe to delete; a few hundred MB, rebuilt after a mod,
  GPU or macOS update). The first time, and once after such an update, that takes about 40 seconds on an M4 Pro; later
  launches take a few seconds. Enter a world sooner and a bar at the bottom of the screen shows the shaders being prepared;
  the world shows the normal lighting until traced light is ready. A shader that fails to build is reported in the log and on screen. It is still experimental: if you try it, please report what you see in an
  [issue](https://github.com/GaelQuinta/minecraft-metal-shaders/issues) with your Mac model, the path-tracing preset and a screenshot.
  [Requirements, settings and validation](docs/dev/PTGI.md)
- **labPBR resource packs** (since 1.2.6): tangent-space normals, material AO, roughness/specular highlights,
  metal reflections and emissive pixels on near-terrain blocks. Enable a labPBR pack in Minecraft's Resource Packs, then
  **Shaders → Lighting → PBR (resource packs)** controls normals, specular and emission (0–200%). No change without a pack.
  Requires the HDR shader pipeline (on by default). Height/parallax, porosity/SSS and animated material maps are not implemented;
  material maps currently use their first frame. Predefined conductor IDs use an albedo-coloured F0 approximation.
- **Motion blur** (since 1.2.6): optional camera-motion blur in **Shaders → Colour and camera → Effects** (0–200%, off by default).
  Applied after TAA, before the hand and HUD; moving entities do not have their own blur vectors.
- **Weather**: wet surfaces and puddles, rain ripples, lightning. Since 1.2.8 (by metalnakls) rain streaks are more
  translucent and no longer form a white curtain in the distance.
- **HDR** pipeline with bloom, auto-exposure, a filmic tonemap, and **XDR/EDR** output on Liquid Retina XDR displays.
  Optional **Full scene** HDR is available under **Shaders → Colour and camera → HDR display → HDR mode**
  (`mcopt.shade.hdrMode=scene`); the existing Highlights mode remains the default. Scene and HUD brightness have separate
  controls. Requires HDR output enabled and available display headroom. Pause/inventory screens and F2 screenshots stay
  SDR. **Beacon beam brightness** under **Colour and camera → Effects** controls beam radiance (default 1x preserves
  the original brightness; `mcopt.shade.beaconBrightness=1..8`). Beam colour, alpha and fog fading are preserved.
  See [the implementation and GPU checks](tools/shade/hdrcheck/README.md).
- Optional **Natural** lighting (since 1.2.5; **Shaders → Lighting → Lighting mode**, `mcopt.shade.lighting=natural`): more
  contrast between daylight and interiors, slower adaptation to the dark; **Natural strength** sets how much (50% = the original).
- **TAAU** (temporal anti-aliasing and upscaling) and dynamic resolution; **Resolution** (since 1.2.4, a share of the output:
  85%, 75%, 67%, 59%, 50%, or Auto) and **Output** buttons in the pause menu.
- Nether and End looks.
- **Distant Horizons** support: the far LODs are lit by the same shaders (lighting, fog, water reflections).
- Presets: `performance`, `balanced`, `quality`, `ultra`; looks: `epic`, `storybook`, `natural`.
- Runs on **macOS 15 Sequoia, 26 and 27**. The shaders compile in the background, so the first world load after installing
  or updating macOS takes a fraction of a second instead of a few seconds.

## Install

You need:

- An **Apple Silicon Mac** (M1 or newer) on **macOS 15 Sequoia** or later
- **Minecraft: Java Edition 26.3** with **Fabric Loader 0.19.5** or newer, on **Java 25**

That's all: since 1.2 **Sodium is not needed** (mcopt 0.3 draws the terrain itself), and the game won't start with Sodium
installed next to it.

Steps:

1. Install Fabric for 26.3 ([installer](https://fabricmc.net/use/installer/), or in Prism Launcher / CurseForge App: new instance → 26.3 → Fabric).
2. Download **Metal Shaders** from [CurseForge](https://www.curseforge.com/minecraft/mc-mods/metal-shaders) or put `metal-shaders-<version>.jar` (from [GitHub Releases](https://github.com/GaelQuinta/minecraft-metal-shaders/releases/latest)) in your `mods` folder.
3. Start the game. The shaders are on from the first launch (balanced preset).

**Updating from 1.0:** take Sodium out of the `mods` folder and replace the old Metal Shaders jar. Your settings are kept
(the config's `profile=alpha` line changes to `profile=indie` by itself, the terrain renderer the shaders light).

**"Incompatible mods found!" with Sodium?** Fabric's message suggests replacing Metal Shaders with a version that is
compatible with Sodium. There isn't one, and none is needed: **remove Sodium** (`sodium-*.jar`) from the `mods` folder,
along with the mods that need it (Iris, Sodium Extra, Reese's Sodium Options...). Since 1.2, Metal Shaders draws the
terrain itself.

**Settings:** pause the game and press **Shaders...** (above the Resolution and Output buttons). Changes show at once behind
the menu; the ones marked with `*` apply after restarting the game. **Reset page** / **Reset all** bring back the defaults.
The **Fabulous** graphics preset works too (since 1.2.2; before, it made the water invisible).
**General → Shaders: On/Off** (since 1.2.1) turns the shaders off after a restart, so the game runs plain mcopt 0.3 (Metal
without effects, more FPS); the pause menu keeps its **Shaders...** button to turn them back on.
Everything you change is saved in `config/mcopt.properties` in your game folder (written on the first launch), where you can
also edit it by hand:

| Key | Values | Default |
|---|---|---|
| `mcopt.shade` | `true` / `false` (false = mcopt's plain Metal renderer) | `true` |
| `mcopt.shade.preset` | `performance`, `balanced`, `quality`, `ultra` | `balanced` |
| `mcopt.shade.look` | `epic`, `storybook`, `natural` | `epic` |
| `mcopt.shade.output` | `native`, `2160`, `1440`, `1200`, `1080`, `900` (also the **Output** button in the pause menu; `2160` is for 4K/5K monitors) | `native` |
| `mcopt.shade.resolution` | `auto`, `native`, `85%`, `75%`, `67%`, `59%`, `50%`: the world's internal resolution as a share of the output (also the **Resolution** button in the pause menu and **Shaders... → Performance**) | `auto` |
| `profile` | `indie` (mcopt's own terrain renderer, needed by the shaders), `none` | `indie` |

For the most FPS: Video Settings → VSync off, Max Framerate unlimited. To see your FPS, press **F3**.

**Distant Horizons** (optional): add Distant Horizons 3.3.4 or 3.4.x (3.4.0–3.4.1) for 26.3 and Fabric API to the mods folder. It runs on Metal
too, and its far terrain is lit by the same shaders (DH's own SSAO, anti-aliasing and fog are turned off while they run).
Since **1.2.2**, **Shaders... → Performance → Distant Horizons** picks DH's distance and detail from presets tested with the
shaders (DH's own / Performance 32 chunks / Balanced 64, the default / Quality 96 / Ultra 128 / Custom; on an M4 at 1080p with 8 normal
chunks: about 168 / 134 / 114 / 109 FPS), and DH's far water always gets the shaders' water, even with DH's transparency off.
With DH, 8 to 12 normal chunks look and run well. One known limit: from inside or above the cloud layer, clouds behind a far
DH mountain below the horizon can still show over it (DH's far terrain has no depth information at that point of the frame).

- **Bottom half of the screen dark with DH?** DH's *Vanilla Fade Mode* is on `DOUBLE_PASS` (DH's default), which clashes
  with the shaders. Since **1.0-alpha.2** the mod sets it to `NONE` by itself at startup. On 1.0-alpha: open
  `config/DistantHorizons.toml`, set `vanillaFadeMode = "NONE"` (or `SINGLE_PASS`), and restart the game (DH reads it only
  at startup).

## How it was made

- `metal/` — the mod (fork of mcopt 0.3.0-alpha.2). The shading code is in `metal/src/main/resources/mcopt/shade/*.metal`
  (the terrain's in `terrain_own.metal`) and `metal/src/main/java/mcopt/metal/shade/`. Everything new sits behind
  `mcopt.shade` flags: with `mcopt.shade=false` the mod behaves like upstream mcopt.
- `docs/shader-bible.md` — the design of every effect (E01–E27), frame budgets and licensing. `docs/research/` — studies
  of Apple GPUs, the 26.3 renderer, Iris, Distant Horizons and other packs' techniques. `docs/releases/` — notes of every
  version (in Spanish).
- `bench/` — the test harness: `mcbench` (an in-game benchmark mod: a fixed world, camera routes, screenshots, frame
  times, and the "cine" mode that recorded the videos above) and the scripts that launch the game and measure it.

Build: `./gradlew :metal:build` with JDK 25 → `metal/build/libs/`. See [CONTRIBUTING.md](CONTRIBUTING.md) for branches, claiming work, and offline checks.

<!-- support:start -->
## Support

Metal Shaders is free and open source, and it will stay that way. If you enjoy it and want to say thanks, you can buy me a
coffee on [Ko-fi](https://ko-fi.com/gaelquintanilla) or [GitHub Sponsors](https://github.com/sponsors/GaelQuinta). It helps me keep testing and adding things. It's built on [mcopt](https://github.com/noahdunnagan/mcopt)
by Noah Dunnagan, so a star on his repo is a nice thank-you too.

<p>
<a href="https://ko-fi.com/gaelquintanilla"><img alt="Support on Ko-fi" src="https://img.shields.io/badge/Ko--fi-Buy%20me%20a%20coffee-FF5E5B?logo=kofi&logoColor=white"></a>
<a href="https://github.com/sponsors/GaelQuinta"><img alt="GitHub Sponsors" src="https://img.shields.io/badge/GitHub%20Sponsors-Sponsor-EA4AAA?logo=githubsponsors&logoColor=white"></a>
</p>
<!-- support:end -->

## Credits and licences

- **mcopt** by Noah Dunnagan — Apache-2.0. Since 1.2 (mcopt 0.3) nothing is derived from Sodium; versions up to 1.0-alpha.4
  had Sodium-derived terrain shaders under the PolyForm Shield 1.0.0 licence.
- Portions of the clouds, the volumetric light and the golden-hour mist are adapted from **Photon Shaders** by
  sixthsurge, from its MIT-licensed snapshot `26c2906e` (`LICENSES/MIT-Photon.txt`). Other techniques credited in
  `NOTICE` (SE Natural Bloom, MJP's Catmull-Rom, public papers). No code from Complementary, BSL or SEUS: those were only studied.
- Distant Horizons is LGPL and is not included; install it separately.
- **Project logo & mod icon:** designed by [@aaravchour](https://github.com/aaravchour) (PR #160).
- **Community contributors:** huge thanks to [@andreaselias](https://github.com/andreaselias) (CORTAO AO, SSGI, Toksvig labPBR mips, cave lighting, gem sparkles, moonlight reflections, glowing ores, rainbow & DH improvements, water fixes), [@HuthLiam](https://github.com/HuthLiam) (hardware path-traced GI), [@bmachek](https://github.com/bmachek) (Minecraft 26.4 port, PTGI cutout pre-pass & mixin checker), [@Psipheron](https://github.com/Psipheron) (volumetric fog, painterly sky, Fantasy preset), [@Carmenpaca-droid](https://github.com/Carmenpaca-droid) (cirrus intortus, high-sheet clouds, daily weather, LabPBR SSR, DH TAA & PBR foliage improvements, testing and feedback), [@fatyzzz](https://github.com/fatyzzz) (lava, emissive & Nether portal colour preservation), [@ChocolatePapi](https://github.com/ChocolatePapi) (Ultra water edge reflections fix), and [@aaravchour](https://github.com/aaravchour) (project logo & mod icon, 26.4 install dialog).
- Shader code and the harness: Apache-2.0. Not affiliated with Mojang or Microsoft.

Made by Gael Quintanilla, with Claude (Anthropic) writing most of the code.

---

## Español

**Shaders nativos en Metal para Minecraft Java en Macs con Apple Silicon.** Sombras, nubes volumétricas, rayos de sol
(godrays), agua con reflejos, HDR y más, escritos directamente en Metal en lugar de pasar por OpenGL.

En una MacBook Pro M4 (GPU de 10 núcleos) a resolución completa (3024×1964), Iris + Complementary corre a ~22 FPS. Con Metal Shaders `2.0.1-alpha`,
la misma Mac da **140–160 FPS** a 1440p (preset balanceado + resolución dinámica Auto, o **120 FPS** clavados en pantalla ProMotion de 120 Hz) y **85–115+ FPS** en nativo 3024×1964.

**Instalación:** Mac con Apple Silicon y macOS 15 Sequoia o más nuevo (también 26 y 27), Minecraft 26.3 con Fabric 0.19.5 y
Java 25. Desde la 1.2 **ya no hace falta Sodium** (mcopt 0.3 dibuja el terreno por su cuenta; con Sodium instalado el juego no
arranca). Descárgalo desde [CurseForge](https://www.curseforge.com/minecraft/mc-mods/metal-shaders) o pon el jar de [Releases](https://github.com/GaelQuinta/minecraft-metal-shaders/releases/latest) en la carpeta `mods`
y abre el juego: los shaders se activan solos (preset balanceado). **Si vienes de la 1.0:** quita Sodium de `mods` y cambia el
jar viejo por el nuevo; tus ajustes se conservan. **¿Fabric dice "Incompatible mods found!" por Sodium?** Te sugiere cambiar
Metal Shaders por una versión compatible con Sodium, pero no existe ni hace falta: **quita Sodium** (`sodium-*.jar`) de `mods`,
junto con los mods que lo necesitan (Iris, Sodium Extra, Reese's Sodium Options...).

**Pasto y plantas 3D** (experimental, apagado de fábrica): briznas generadas sobre los bloques de césped y pasto corto y alto
en 3D, con sombras suaves, pisoteo que rebota o se levanta poco a poco y luz de antorchas en la mano y de colores. Detalles
y ajustes (en inglés): [`docs/dev/GRASS.md`](docs/dev/GRASS.md).

**Ajustes:** pausa el juego y entra a **Shaders...**: unos 120 ajustes en 11 páginas (iluminación, sombras, color y cámara,
atmósfera, rayos de sol, nubes, cielo de noche, agua, clima, Nether y End, rendimiento), en español e inglés según el idioma del
juego. Casi todos se ven al momento; los marcados con `*` se aplican al reiniciar. Nubes: volumétricas, **cuadradas** (las de
Minecraft con volumen, luz y sombras), las normales del juego, o ninguna. **General → Shaders: Sí/No** (desde la 1.2.1) los apaga al reiniciar para usar mcopt 0.3 tal cual (más FPS); el botón **Shaders...** sigue en el menú de pausa para volver a prenderlos. Desde la 1.2.5 (aportes de LiamHuth): HDR de **escena completa** opcional (Shaders... → Color y cámara → Pantalla HDR → Modo HDR), iluminación **Natural** opcional (Iluminación → Modo de iluminación), brillo del haz del faro y salida 2160p para monitores 4K. La resolución de salida se cambia con el botón
**"Salida"** del menú de pausa, y la interna con **"Resolución"** (desde la 1.2.4, en % de la salida: 85, 75, 67, 59 o 50 %, o Auto; también en **Shaders... → Rendimiento**). Compatible con Distant Horizons 3.3.4 o 3.4.x + Fabric API (opcional); desde la 1.2.2, en **Shaders... → Rendimiento → Distant Horizons** eliges presets de DH probados con los shaders (Rendimiento, Balanceado, Calidad, Ultra, Personalizado), y el agua lejana de DH siempre tiene los reflejos de los shaders. El preset gráfico **Fabulous** ya funciona (antes el agua se volvía invisible). Desde la 1.2.3, cuando estás alto (a la altura de las nubes o arriba de ellas), los bordes de las nubes ya no se ven a través de las lomas y los árboles que tienes enfrente; con DH, una nube detrás de una montaña lejana de DH, por debajo del horizonte, todavía puede verse encima de ella. Si con DH la mitad de
abajo de la pantalla se ve oscura (versión 1.0-alpha): en `config/DistantHorizons.toml` pon `vanillaFadeMode = "NONE"` y
reinicia el juego; desde la 1.0-alpha.2 el mod lo hace solo.

**Novedades de la 2.0.1:** optimización completa del renderizador Metal y todos los shaders (+5–10 % de FPS de día y con Distant Horizons, +13–17 % de noche) más culling de hojas y entidades ocultas; fluidez real a 120 Hz ProMotion (presentación directa en VSync, sin ciclo oculto de 60 Hz, sin cuadros descartados con VSync apagado y resolución dinámica consciente del solapamiento GPU); reflejos de agua sin cortinas verticales bajo árboles ni parpadeo, y god rays y bordes de hojas limpios sin manchas oscuras ni titileo lejano.

**Novedades de la 2.0:** **atmósfera nueva de fábrica**: luz dorada en la mañana y la tarde, sombras más profundas, atardeceres más oscuros con nubes rosa y naranja, anochecer azul-violeta, nubes más altas y chicas, y pasto y hojas que brillan a contraluz; el terreno en el borde de la distancia de render se funde con el cielo de atrás (sin halos pálidos alrededor de las montañas), la neblina de la mañana es más ligera y las sombras del pasto son suaves. **Shaders... → Atmósfera: Clásica (1.2.8)** regresa al look anterior. También: **Agua → Calidad del agua** (Rápida / Media / Normal / Auto) para Macs chicas (y lo que apagues en el agua ya no cuesta nada), **Cielo de noche → Sol del shader** para usar el sol de tu resource pack, y las cuevas ya no cambian de color con la lluvia o de noche.

**Novedades de la 1.2.8:** **luces de color** para las luces colocadas de un color muy distinto (antorchas y linternas de almas en azul, antorcha y mena de redstone en rojo, antorchas de cobre en verde, amatista, portal del Nether y obsidiana llorosa en morado, ranaluces, linternas marinas y conductos), del mismo color de cerca y de lejos (unos 384 bloques a tu alrededor) y sin atravesar paredes (**Iluminación → Luces de color**); cáusticas en el fondo vistas también desde dentro del agua, y desde fuera más fuertes y parejas (también bajo la sombra de una nube y a 1080p); nubes en el cielo visto desde dentro del agua; el pasto corto y los helechos vuelven a moverse en todos lados, y las plantas de los resource packs también; lluvia más transparente que ya no forma una cortina blanca a lo lejos (de metalnakls); arreglado: modelos estirados, movidos o invisibles (plantas, cadenas, ganchos, corales) después de cambiar de mundo o entrar a un servidor.

**Novedades de la 1.2.7:** reflejos del agua trazados con exactitud en cada pixel (los árboles y casas reflejados ya no parpadean) y que continúan cuando lo reflejado sale por un lado de la pantalla (**Agua → Reflejo a los lados**); oleaje en mar abierto (**Agua → Oleaje**); rayos de sol nítidos cerca de ti y neblina de la hora dorada; nubes más chicas y definidas con altocúmulos opcionales (**Nubes → Tamaño / Altocúmulos**); hojas, pasto y flores que se mueven con el viento (**Vegetación**); atardecer opuesto ajustable (**Atmósfera → Atardecer opuesto**).

**PBR y movimiento (1.2.6):** activa un pack **labPBR** en los paquetes de recursos de Minecraft. En
**Shaders... → Iluminación → PBR (packs de texturas)** ajustas relieve, brillo especular y emisión (0–200%).
Sin un pack compatible, la imagen se conserva. Se aplica a los bloques cercanos con HDR activado (de fábrica);
no incluye altura/parallax, porosidad/SSS ni animación de los mapas (se usa el primer cuadro). Los metales predefinidos
usan una aproximación de su reflectancia basada en el color del bloque. **Color y cámara → Efectos → Desenfoque de movimiento**
añade motion blur de cámara (apagado de fábrica, 0–200%); la mano y la interfaz permanecen nítidas. Los objetos en movimiento
no tienen desenfoque propio. **Resplandor / Bloom ya existía** en esa misma página.
Los menús también están disponibles en chino simplificado y tradicional.

Es una versión alfa: haz respaldo de tus mundos.

<!-- apoyo:start -->
**Apoyar el proyecto:** es gratis y lo seguirá siendo. Si te gusta y quieres invitarme un café: [Ko-fi](https://ko-fi.com/gaelquintanilla) o [GitHub Sponsors](https://github.com/sponsors/GaelQuinta).
<!-- apoyo:end -->
