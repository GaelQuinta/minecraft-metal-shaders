# Contributing to Metal Shaders

Thanks for helping! Metal Shaders is a Fabric mod that adds native Metal shaders to Minecraft: Java Edition on Apple
Silicon Macs. It is a fork of [mcopt](https://github.com/noahdunnagan/mcopt). Bug reports, screenshots, FPS numbers from
your Mac, translations, docs and code are all welcome.

- **Found a bug?** Open a [bug report](https://github.com/GaelQuinta/minecraft-metal-shaders/issues/new?template=bug_report.yml).
  The form asks for what we need to see what you see. [Reading F3](#reading-f3) below explains the numbers it asks for.
- **Have an idea?** Open a [feature request](https://github.com/GaelQuinta/minecraft-metal-shaders/issues/new?template=feature_request.yml).
- **Want to write code?** Read on. `CLAUDE.md` at the root has more detail on the build, the checks and the traps. It is
  written for AI coding sessions, but humans can use it too.

## 1. Claim the work before you start

Several people work on this at once, so say what you're doing before you start:

- **Comment "I'm working on this"** on the issue, or open a feature request and tick *I'd like to work on this*.
  A maintainer then assigns the issue to you, so anyone can see at a glance that it's taken.
- **Open a draft pull request early**, even if it only has a first commit. It shows the direction you're taking, and
  others can avoid building the same thing.
- **Check the roadmap first.** [`docs/research/packs/comparison-2026-12.md`](docs/research/packs/comparison-2026-12.md)
  compares our features with 17 current shader packs and suggests a roadmap in four tiers. The repository's
  **Projects** board (*Ideas / Claimed / In progress / In review*) tracks who is on what. Also look at the open pull
  requests: a fix may already be waiting there.
- **If you stop**, say so on the issue so someone else can pick it up. That's completely fine.

## 2. Which branch?

| Your change | Target branch | What happens next |
|---|---|---|
| A feature or a fix that applies to both versions | `main` (Minecraft 26.3) | Maintainers merge `main` into `mc/26.4` regularly |
| A fix that only concerns 26.4 (its render passes with subpasses, its generated pipelines, ...) | `mc/26.4` | Stays on 26.4 |

The two versions differ in places. To keep the sync to `mc/26.4` a clean merge:

- **Water:** test fluids with `fluidState.is(FluidTags.WATER)`. 26.4 has a single `Fluids.WATER` (flowing water is water
  that isn't a source) and no `isSame`, so comparisons with `Fluids.WATER` / `Fluids.FLOWING_WATER` break there.
- **Packed UVs:** read them with `UVPair.unpackU(packed)` / `UVPair.unpackV(packed)`, never with shifts and masks:
  26.4 swapped the two halves (u is the low half now).
- **Pipeline names:** 26.4 generates the names of vanilla pipelines (`entity_<variant>`, `block_<variant>`,
  `terrain_<variant>...`, the sky's `sky_disc` instead of 26.3's `sky`). If your code picks a vanilla pipeline by name,
  keep the name in one constant (as `ShadeMsl.SKY` does) and note the other version's name next to it, or accept both.
- **Menu translations:** the tables in `metal/src/main/resources/mcopt/shade/lang/` are keyed by the English text.
  Insert a new entry next to the related keys (the same page or setting), not at the end of the file, so two branches
  that each add entries don't conflict on the same last lines.
- **Mixins:** `OLD=26.4 tools/mixins/check.sh` on `main` lists the injection targets whose bytecode differs in 26.4
  (on `mc/26.4`, use `OLD=26.3`). If your new mixin hooks one of those, say so in the pull request.

## 3. Ground rules

These keep the mod stable for players and let us accept changes with confidence.

1. **`mcopt.shade=false` behaves like upstream mcopt.** With the shaders off, your code must not change anything:
   gate every new hook and pass behind the shaders being on.
2. **Every new effect or look gets its own `mcopt.shade.*` setting, read live.** Read it through `Live.f/i/b/s` each
   time it's used; don't copy it into a `static` at startup. That lets the settings screen switch it in game, and the
   bench switch it for side-by-side comparisons in one run.
3. **New looks are opt-in: OFF by default.** The default picture is the project's atmosphere. A new style, colour
   grade or effect ships disabled, with a menu option to turn it on. Fixes for clear bugs (flicker, leaks, black
   pixels) are not "looks" and can change the default.
4. **Measure performance before and after, in the same session.** Same Mac, resolution, preset, place and time of day,
   with nothing else using the GPU (close browsers and video calls; plugged in). Alternate the two versions rather than
   running one after the other, and give the numbers as FPS or ms with the Mac and resolution, e.g. *"M4 10-core,
   3024x1964, balanced: 141 to 138 fps (-2 %)"*. A gain that wasn't measured doesn't exist, and a cost should be named.
   For repeatable numbers, the in-game harness (`bench/bin/mcbench-run`, see `bench/HARNESS.md`, "Gotchas" included)
   flies a fixed path on a test world and can switch live settings inside one run (`-Dmcbench.ab`,
   `-Dmcbench.variantShots`). Run it on a separate test instance, never on your own worlds.
5. **Don't regress these invariants** (each one fixed a bug players saw):
   - **120 Hz pacing.** On a 120 Hz ProMotion display, VSync on holds a steady 120 fps (direct FIFO presentation and the
     VSync-aware frame limiter), and VSync off with Max Framerate 120 also locks without dropped frames. Don't add
     waits or extra presents on the present path, and test with VSync both on and off.
   - **Dynamic resolution (DRS).** *Resolution: Auto* steers the render scale from the frame's GPU time, and pauses in
     menus (`mcopt.shade.drsPauseMenu`). After your change it should settle at about the same scale in the same light
     scene (F3's `Shaders: mundo ...` line shows it), and must not climb during a pause.
   - **`taaDepth`.** Post passes after TAAU that need depth read the temporally resolved TAA depth (`taaDepth`), not the
     raw depth buffer: the raw one moves with the sub-pixel jitter and brought back dark god-ray blotches and 60 Hz
     outlines on leaf edges (2.0.1h).
   - **`airNegCap`.** `mcopt.shade.vl.airNegCap` stays at its default of 1. Values above 1 bring the dark god-ray
     blotches back.
6. **Licences.** The project is Apache-2.0:
   - New files carry the Apache-2.0 header of their neighbours. Files under the PolyForm Shield licence (derived from
     Sodium, e.g. `terrain_own.metal`) keep their header when you edit them.
   - Other shader packs are **reference only**: write original MSL. Code may be ported only from a verified
     permissive source, with attribution in `NOTICE` and `LICENSES/`. The list of allowed sources and their exclusions
     is in [`docs/shader-bible.md`](docs/shader-bible.md) §8 (e.g. Photon at commit `26c2906e`, MIT, minus the excluded
     files). **Never** copy code from Complementary, BSL, SEUS or current Photon; studying their techniques is fine.
   - Distant Horizons is LGPL: we talk to its jar, unmodified, and never copy its code.
7. **Style.** Java and MSL are indented with tabs. What your change found out (numbers, what you tried and reverted)
   goes in the commit message and the effect's note in `docs/dev/`.

## 4. Build and offline checks

JDK 25 is required, by the build and by every script under `tools/`. None of these checks launches the game. All need
a build first, and each takes under 20 seconds:

```sh
export JAVA_HOME=/path/to/jdk-25
./gradlew :metal:build :fpshud:build   # the jar: metal/build/libs/

tools/shade/validate.sh                # every shader variant compiles and links; last line: validate: ALL OK
tools/shade/own/check.sh               # the own terrain library compiles, with and without shading
tools/shade/lightingcheck/run.sh       # lighting and exposure maths: both halves print OK lines
tools/mixins/check.sh                  # every mixin resolves against the game jar: "mixin check: N mixins, 0 errors"
python3 tools/lang/check.py            # translation tables vs the menu's English texts
```

- The effect you touch may have its own check: `tools/shade/shadowtest/run.sh` (sun shadows),
  `tools/shade/taatest/run.sh` (TAAU), `tools/shade/pbrcheck.sh` (labPBR), `tools/shade/clouds/run.sh` (cloud pictures
  and GPU timings), `tools/shade/orevolume/run.sh` (Glowing ores). Each script's header says what it proves.
- `tools/mixins/check.sh` checks target classes, shadows, accessors, invokers, each injector's method and `@At`, and the
  handler signatures. With `OLD=<version>` it also lists the injection targets that differ between two versions
  (see [Which branch?](#2-which-branch)). It proves the mixins resolve, not that they still do what they did.
- **If a check fails, run it on `main` first.** `tools/lang/check.py` also lists entries that were already missing,
  so compare the counts with `main`. Some older scripts under `tools/` no longer run.

Before you ask for a review: the checks pass, the shaders-off game still behaves like mcopt, a new look is off by
default, and the pull request states the before/after FPS (or ms) with the Mac and resolution, plus screenshots for
anything visual.

## Reading F3

Press **F3** in game (on a MacBook: `fn` + `F3`, unless your function keys are set as standard keys). **F3 + F6**
opens Minecraft's debug options, where you can pick which lines to show and switch between the *Default* and
*Performance* profiles.

### The lines that matter

| Line (where) | Example | What it means |
|---|---|---|
| FPS (top left) | `138 fps T: inf (immediate) @120Hz` | Frames per second. `T:` is your *Max Framerate* (`inf` = unlimited). `(fifo)` means VSync is on, `(immediate)` that it's off. `@120Hz` is the display's refresh rate. |
| Shaders (top right) | `Shaders: mundo 2218x1440 (73 %) → salida 1920x1080 · Auto · balanced` | Added by Metal Shaders (the words are Spanish: *mundo* = world, *salida* = output). The size the world is really rendered at and its share of the output, the output size if you lowered it in the pause menu, the *Resolution* choice and the preset. With *Resolution: Auto* the world size moves as the GPU gets busier. |
| Display (right column) | `Display: 3024x1964 (Apple)` | The window's size. It never changes with the *Resolution* or *Output* buttons: read the `Shaders:` line for those. |
| `GI ...` (only with path-traced lighting on) | `GI frame 9.1 ms · GPU 8.4 · GI CPU 0.30` | The experimental path-traced lighting's own lines (it needs an M3 or newer). Here F3 does show GPU time, in ms: the whole frame's GPU time, and on the line above it the GI stages'. |
| `GPU: N%` (Performance profile) | `GPU: 0%` | Vanilla's GPU load. **Not measured on the Metal renderer**: ignore it. |

### GPU timings: what they are and where to find them

A frame's **time** is easier to compare than FPS: 1000 ÷ FPS gives milliseconds (ms) per frame. 60 fps is 16.7 ms,
120 fps is 8.3 ms. An effect that "costs 1 ms" is a big deal at 120 fps (it drops to about 107 fps) and a small one at
40 fps (about 38.5 fps).

- **The GPU's time** is how long the graphics chip spends drawing a frame. When it's the slow part (it usually is with
  shaders at high resolution), FPS is about 1000 ÷ GPU ms. Lowering *Resolution* or the preset helps then. If the CPU or
  Java is the slow part (many entities, chunk loading, a long render distance), lowering the resolution barely changes
  FPS.
- **On F3**, only the path-traced lighting lines show a GPU time. For everything else, the FPS line and the `Shaders:`
  line are what to report.
- **In `logs/latest.log`**, the mod writes one line a minute about your own session:

  ```text
  [mcopt] shade: diag 60 s: 131.4 fps, 2 hitches > 50 ms (longest 74 ms), GC 18 ms in 4, thermal fair, render scale 0.73, GPU memory ...
  ```

  The average FPS over that minute, the *hitches* (frames over 50 ms, felt as stutter) and the longest one, Java's
  garbage-collection time, the Mac's thermal state (`nominal`, `fair`, `serious`, `critical`: macOS slows the chip
  down from `serious`), the render scale (0.73 = 73 % of the output) and the GPU memory in use. These lines are the
  most useful part of a performance report.

### Measuring for a report

1. Go to the spot, fix the time and weather (`/time set 6000`, `/weather clear`), and stand still looking the same way.
2. Wait about 10 seconds for the FPS to settle, then note the FPS line and the `Shaders:` line (or take a screenshot
   with F3 open).
3. For the shaders' cost: pause menu → **Shaders...** → **Shaders: Off**, restart the game, and repeat at the same spot.
4. For a before/after of a setting, set *Resolution* to a fixed value (e.g. 75 %) first. With *Auto*, the FPS stays
   similar while the world's resolution changes, and the comparison hides the difference.
5. Attach `logs/latest.log` so we also get the `diag` lines.
