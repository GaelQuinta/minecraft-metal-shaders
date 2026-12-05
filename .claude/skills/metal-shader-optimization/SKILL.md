---
name: metal-shader-optimization
description: Use when asked to make a Metal Shaders effect faster, optimize shader math (.metal / MSL) or GPU passes in this repo, reduce frame time, or judge whether an optimization idea (half precision, fast math, fewer texture reads, lower resolution, fewer layers) is worth it on Apple Silicon.
---

# Metal shader optimization (minecraft-metal-shaders)

## Core principle

**A gain that wasn't measured doesn't exist, and a gain is only worth what it saves of the frame.** Shading math is rarely
the cost on Apple GPUs. Bandwidth, passes, texture reads and geometry usually are. Most of this repo's big wins came from
changing the algorithm (reduced-resolution passes, early-outs that skip work, compressible render targets), not the arithmetic. Optimizations
that changed the image broke things: 2.0.1's aurora scale 0.35 caused vertical streaks near the horizon.

## The method (in this order)

1. **Find what's already known.** Before proposing anything, grep the effect's name in `docs/dev/*.md`,
   `docs/research/*.md` and `git log --grep=<effect>`. Commit messages and dev notes record ms numbers,
   e.g. `docs/dev/SKYDIMS.md`: the aurora costs ~0.4 ms in game, but the reduced pass saves only 0.03 ms of it.
2. **Measure the baseline, in ms, on this machine.** Pick the tool:
   - one function, isolated: `sh .claude/skills/metal-shader-optimization/scripts/fragbench.sh tests.metal t_empty t_new t_old`
     (run `tools/shade/validate.sh` first; subtract `t_empty`);
   - the repo's own benches, one pass each: `tools/shade/clouds/run.sh time` (volumetric clouds),
     `tools/shade/taatest/run.sh perf` (TAAU), `tools/shade/shadowtest/run.sh perf` (the sun shadow pass),
     `tools/shade/lightingcheck/run.sh <out dir> perf` (the lighting kernel at 4K) and
     `tools/shade/compilecheck/run.sh modules` (compile time). `vlbench.sh`, `finaltime/run.sh`, `dimstime/run.sh` and
     `compilebench.sh` have fallen behind the shaders and don't run (2026-12); fragbench covers what `dimstime` did;
   - the whole frame in game: `bench/mcbench` (see `bench/HARNESS.md`) and the live switches the code documents
     (`mcopt.shade.<effect>.pause`, `mcopt.shade.passLog=<tag>`), or an Xcode GPU capture for per-pass time, occupancy
     and bandwidth.
3. **Put it in the frame.** Scale the microbench to the real pixel count (a pass at render scale s costs about s² of
   full screen) and compare with the frame budget: 8.33 ms at 120 fps, 16.7 ms at 60 fps. If the whole effect is under
   ~2% of the frame, say so and stop. Don't polish a 0.02 ms pass.
4. **Classify the bottleneck with evidence**: bandwidth (full-screen targets, formats, load/store), texture reads, ALU,
   register pressure / occupancy, pass count, geometry, CPU. Evidence means a measurement that moves when you change only
   that factor: halve the resolution, drop a read, swap a format.
5. **Change one thing**, the one that attacks the measured bottleneck (see the reference table).
6. **Verify twice:** `tools/shade/validate.sh` must say ALL OK, and the image must match. Compare the same scene before
   and after inside one game run, switching the change with a live key (`-Dmcbench.variantShots`, documented in
   `bench/mcbench/src/main/java/mcbench/MiscShots.java`): two runs don't give the same pixels. Look near the horizon and
   in motion. TAA hides noise in stills, so look for crawling.
7. **Report** with the template below.

## Report template (every field is required)

```
Effect / function:            <name, file:line>
Prior knowledge:              <docs/commits found, with their numbers, or "none found">
Baseline:                     <tool, device, resolution, X.XXX ms>
Share of frame:               <ms in game at the real pixel count, % of a 8.33 / 16.7 ms frame>
Bottleneck + evidence:        <class, and the measurement that shows it>
Change:                       <one change>
After:                        <same tool, X.XXX ms, delta>
validate.sh:                  <ALL OK / failures>
Visual check:                 <what was compared, any difference>
Verdict:                      <ship / not worth it / needs in-game measurement>
```

Any number you didn't measure is written as `estimate:` and doesn't go in Baseline or After.

## Apple GPU reference (calibrated for this repo)

| Idea | Reality here |
|---|---|
| `fast::` functions, `x * (1/y)`, `fma()` | Already done: shaders compile with fast math (`mc_math()`, `mcmetal.m`). Writing them by hand changes nothing. |
| `half` everywhere | Use it for colours, normals, BRDF terms; keep `float` for positions, depth, matrices, noise coordinates (large values lose precision). On Apple9 (M3/M4), FP16 and FP32 issue in parallel; the win is mostly fewer registers and bandwidth, not 2x ALU. Measure. |
| `if/else` → `select()` | Often worse. Uniform branches are free, and early-outs that skip texture reads pay: 2.0.1's night and moonless early-outs are part of its +13–17% at night. Derivatives (`dfdx`, `fwidth`) need uniform control flow: take them before any early return. |
| `pow(x, 3.0)` → `x*x*x`, `dot(v,v) < r*r` | Fine, small. |
| Fewer full-screen passes, smaller formats | Usually the big win: an RGBA16F read+write pass is ~1 ms at 3024x1964 on M4; RG11B10F halves it; compressible render targets (private, no ShaderWrite) are 2–3x cheaper. See `docs/research/apple-gpu.md` §0–2. |
| Compute instead of fragment | Usually slower here (loses compression): tonemap 0.86 vs 0.40 ms. |
| Lower resolution for an effect | Saves s² of its cost but **must band-limit** what's finer than a texel (widen lines, fade detail by footprint, no per-frame dither). Otherwise: streaks, moiré, crawling. |
| Per-frame dither "integrated by TAA" | Only works at full resolution. In a reduced pass that's stretched up, use a fixed offset. |
| Struct shared with Java | `float3`/`float4` take 16 bytes in `constant` structs; offsets are listed in `ShadeLook.java` / `ShadeFrame.java` (`tools/shade/layoutcheck.m` checks ShadeFrame's). |

## Common mistakes

- Giving "% of the pass" gains without the pass's ms. 30% of 0.02 ms is nothing.
- Proposing a list of micro-optimizations before step 1. The idea has often been measured already, e.g. the 4-layer
  aurora was reverted because it saved nothing (0.49 vs 0.48 ms).
- Assuming fetch-bound or ALU-bound from reading the code. Prove it by changing one factor.
- Timing one command buffer at a time, or the same image over and over. The GPU clocks don't ramp (the same fragment
  reads up to 2x slower on some runs) and identical re-renders into a compressible target are short-circuited
  (`docs/research/apple-gpu.md` §1.3). Keep the queue full and vary the content, as fragbench and `taatest` do.
- Treating `validate.sh` as the whole check. It only proves the shaders compile and link; it says nothing about the image.
