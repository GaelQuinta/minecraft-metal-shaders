# Notes for Claude Code sessions

Metal Shaders is a Fabric mod for Minecraft 26.3 on Apple Silicon: a fork of mcopt with a native Metal shading pipeline
behind the `mcopt.shade` flags. This file is loaded at the start of every session, so it holds only what a session
needs before it touches anything and can't find out cheaply. What concerns one effect belongs in that effect's
`docs/dev` note.

## Map

- `metal/`: the mod. Java in `metal/src/main/java/mcopt/metal/`, shaders (MSL) in
  `metal/src/main/resources/mcopt/shade/`.
- `docs/dev/*.md`: one working note per effect (CLOUDS, WATER, VL, SHADOW, TAAU, SKYDIMS, WEATHER, ...): what was
  measured, tried and reverted. `docs/shader-bible.md`: the design and its rules. `docs/research/`: Apple GPUs, the
  26.3 renderer, other shader packs. `docs/releases/`: release notes, in Spanish.
- `tools/`: checks and benches that run without the game. Each script's header says what it proves and how to run it.
- `bench/`: the in-game benchmark and screenshot harness. Read `bench/HARNESS.md`, "Gotchas" included, before
  launching the game.

## Build and checks

JDK 25 is required, by the build and by every script under `tools/`:

    export JAVA_HOME=<a JDK 25>
    ./gradlew :metal:build        # -> metal/build/libs/

With an older JDK gradle stops at "release version 25 not supported" and the scripts at "class file has wrong version
69.0".

There is no unit-test suite and no CI. These are the gates. All need a build first, none launches the game, and each
takes under 20 s on an M1 Max:

| Run | A pass proves | It says nothing about |
|---|---|---|
| `tools/shade/validate.sh` (last line `validate: ALL OK`) | every shader variant compiles and links into its pipeline, assembled as the game assembles it | the picture |
| `tools/shade/own/check.sh` | mcopt's own terrain library compiles, with and without shading | the picture |
| `tools/shade/lightingcheck/run.sh` (a Java half, then a GPU half: both print `OK` lines) | the lighting and exposure maths, on uniforms packed by the mod's own classes | anything but lighting |
| `tools/lang/check.py` | every English menu text has its entry in each translation table | |

- The effect you touch may have a check of its own: `tools/shade/shadowtest/run.sh` (sun shadows),
  `tools/shade/taatest/run.sh` (TAAU), `tools/shade/pbrcheck.sh` (labPBR mips), `tools/shade/clouds/run.sh` (cloud
  pictures and GPU timings without the game), `tools/shade/orevolume/run.sh` (the Glowing ores volume),
  `tools/shade/smooth/run.sh` (natural terrain's offsets and smooth normals).
- When a check fails, run it on `main` before debugging your change. Not every script under `tools/` has kept up with
  the shaders: several benches and one-off checks no longer run, and `tools/lang/check.py` also lists the entries that
  were already missing (compare the counts).
- The scripts that need LWJGL look for it in PrismLauncher's `libraries` folder, or where `LWJGL_DIR` points. The cloud
  preview's and lightingcheck's `run.sh` also look in the official launcher's.

## Before diagnosing or optimising

- Read the effect's `docs/dev` note and `git log --grep=<effect>` first: what was measured, and what was tried and
  reverted, is recorded there with its numbers.
- Look at the open pull requests and issues and at the local branches: a defect of `main` may already have its
  diagnosis or its fix waiting.
- A gain that was not measured does not exist: ms on a named machine and resolution, before and after.

## Looking and measuring

- The game is launched only through `bench/bin/mcbench-run`: dev instances, one game at a time, never the player's own
  instances or worlds. A run takes minutes, so try a look offline first where a tool exists.
- Two game runs do not give the same pixels (the clouds, the wind and the temporal history differ), so screenshots of
  two runs can't show that a change left the picture alone. Compare inside one run: `-Dmcbench.variantShots` and
  `-Dmcbench.ab` switch live `mcopt.shade.*` keys between shots or timed phases (see
  `bench/mcbench/src/main/java/mcbench/MiscShots.java`).
- GPU timings: nothing else on the GPU (no game running), the variants alternated, medians of three runs or more.

## Traps

- `ShadeFrame`, `ShadeLook` and `CloudParams` are packed by hand for MSL: `SIZE` and the offsets are in the Java class,
  and a `float3` takes 16 bytes. When one changes, grep `tools/` for its old size and offsets: offline tools copy them
  by hand, and a stale copy either stops the check or, worse, keeps running on misaligned values and gives plausible
  wrong pictures and timings.
- The offline checks run the mod's own classes (shader assembly, uniform packing) in a plain JVM with no Minecraft on
  the classpath. Code they reach can't touch game classes, or the checks die with `NoClassDefFoundError`.
- Settings are `mcopt.shade.*` system properties read through `Live.f/i/b/s`, cheap enough to read every frame. A value
  copied into a static is fixed at startup: neither the settings screen nor a bench variant can switch it.
- Menu texts are Spanish / English pairs in the Java sources (`ShadeOptions`, `ShadeLang.t`). The translation tables in
  `metal/src/main/resources/mcopt/shade/lang/` are keyed by the English text exactly as written: a new or reworded text
  needs its entry in each, or the menu falls back to English there.

## Conventions

- With `mcopt.shade=false` the mod must keep behaving like upstream mcopt. A new effect or look gets its own
  `mcopt.shade.*` key: that is also what lets a bench variant switch it for an in-run comparison.
- Other shader packs are reference only: we write original MSL. Porting code is allowed only from a verified permissive
  source, with attribution (`docs/shader-bible.md`, `NOTICE`, `LICENSES/`).
- New source files carry the Apache-2.0 header of their neighbours. Java and MSL are indented with tabs.
- What a change found out goes where the next session will look: the numbers in the commit message and in the effect's
  `docs/dev` note. This file gets only what every session needs.
