# PBR screen-space reflections, with rough reflections (2.1 candidate)

Shiny labPBR materials (metals, polished blocks, anything with a high smoothness / F0 in the pack's `_s` map) now mirror what is
on screen instead of only the analytic sky. Rough materials get a blurred reflection whose blur grows with the distance to the
mirrored thing. Screen space only: no ray tracing, no extra geometry, nothing outside the existing buffers' reach.

**Status: written and type-checked offline, NOT compiled with Metal and NOT run in the game.** Build, then run
`tools/shade/own/check.sh` (it dumps `frag_o_pbr_*.metal`, which include this module, and compiles them on the Mac's GPU) before
trusting any of it. No GPU numbers exist for it yet; see "Cost" for what to expect and how to measure.

## How the existing reflections work (what this builds on)

| | Water (`water.metal`) | Wet ground (`weather_surface.metal`) | PBR (`terrain_own.metal`, before) |
|---|---|---|---|
| Where | translucent terrain pass | opaque terrain pass | opaque terrain pass |
| Colour source | this frame's scene copy (taken at the first translucent draw), or last frame (`prevScene`, `ssrPrev`) | last frame's TAA image (`prevScene`) | none: sky LUT + ambient |
| Depth source | this frame's depth copy + coarse/pyramid depth | last frame's linear depth (`prevDepth`) | none |
| March | screen space, depth tested, quad shared, hierarchical exact trace on top | screen space, 12 steps, quad shared (`shadeWxHistMarch`) | none |
| Roughness | calm normal + waves; no cone | puddles mirror, films blur by a 3-tap vertical smear | `env = mix(sky, ambient, rough*1.6)`, i.e. a blurry sky only |

PBR is decoded in `terrain_own.metal`: `ShadePbr.java` builds parallel atlases (`_n` normal+AO, `_s` specular) with the block atlas'
layout, bound as `ShadeResources.pbrNormal/pbrSpecular`. labPBR 1.3: normal xy + AO in the normal map; specular R = perceptual
smoothness, G = F0 (>= 230: a metal id, the albedo is the F0), A = emission. `shadeOwnOther` then lights the albedo, dims it by the
specular share, and adds `env * F * AO + sunGGX * F`, with `rough = (1 - smoothness)^2`.

## What was added

1. **`pbr_ssr.metal`** (new, self-contained: it does not need the weather module). `shadePbrSsr()`:
   - gate: where `F x gloss x specular` is below `ssrGate` (0.05) nothing runs (dielectrics seen head-on, rough materials, no specular);
   - **march**: the puddles' march (last frame's image and depth, quad shared: the 2x2 quad marches one ray, each lane a quarter of the
     steps, nearest hit wins), started a hair off the surface;
   - **re-aim**: each lane keeps the shared hit's *distance* and goes that far along *its own* mirror ray, so labPBR normal maps still
     bend the reflection per pixel (a shared ray alone would flatten them into 2x2 blocks); checked against the history depth, else the
     shared hit stays;
   - **rough reflections**: the lobe's footprint at the hit is `distance x roughness x blur` blocks, projected to uv at the hit's depth
     (capped at 6 % of the screen); the hit is filtered with `ssrTaps` taps on a Vogel disc, rotated per pixel (interleaved gradient
     noise; TAA averages it), Gaussian weights, and (bilateral) down-weighted where a tap's depth differs from the hit's, so foreground
     and sky do not smear over the mirrored surface. Below one pixel of radius: no taps, a plain mirror. Contact hardening comes free:
     the footprint grows with the travelled distance;
   - haze: the hit gets the height haze/mist of its distance (the final pass adds it after the history is taken), as the puddles do;
   - misses (ray leaves the screen, passes behind things, reaches sky in the history) return weight 0: the analytic environment stays.
2. **`terrain_own.metal`**: the call sits before the lane-dependent specular branch (the quad shuffles need all four lanes) and the
   result is blended into the environment term after the cave fill: `env = mix(env, hit.rgb, hit.w)`; `F`, specular strength and AO
   apply to it as before. Opaque PBR variants only (the translucent stage is register-bound by the water).
3. **`ShadeLook.pbrSsr`** (16 bytes at 1280, after the optional PTGI fields `giScene`/`giControl`; `SIZE` -> 1296, still inside the 2560-byte ring slot; the field exists only in the
SSR-compiled variants, so every other struct stays as it was): strength, gate, roughness cut-off, blur.
4. **`ShadePbr.java`** (`ssrDefines`, `packSsr`), **`ShadeMsl.ownFragmentSource`** (defines + module), settings menu entries (+ zh tables).

## Flags (system properties / `config/mcopt.properties`; need `mcopt.shade=true` and labPBR on)

| Flag | Default | Read | |
|---|---|---|---|
| `mcopt.shade.pbr.ssr` | on from balanced up, off on performance | startup (compile) + live | compiled into the PBR variants at startup; false later = strength 0. Turning it on from performance needs a restart |
| `mcopt.shade.pbr.ssrStrength` | 1 (0..2) | live | weight of the screen's reflection over the sky's |
| `mcopt.shade.pbr.ssrBlur` | 1 (0.25..4) | live | rough-reflection blur scale (the lobe's tangent per unit roughness) |
| `mcopt.shade.pbr.ssrRough` | 0.55 | live | roughness cut-off (fades in from 0.6x of it): rougher materials keep the sky/ambient |
| `mcopt.shade.pbr.ssrGate` | 0.05 | live | gate on `F x gloss x specular` (higher: fewer pixels march) |
| `mcopt.shade.pbr.ssrSteps` | 12/16/24/32 by tier | startup | march steps per ray (quad: split over 4 lanes) + 3 bisection steps |
| `mcopt.shade.pbr.ssrDist` | 96 | startup | max ray length, blocks |
| `mcopt.shade.pbr.ssrTaps` | 4/6/8/10 by tier | startup | taps of the rough filter (0 = always mirror-sharp) |
| `mcopt.shade.pbr.ssrQuad` | false | startup | quad-shared march + re-aim (opt-in; cutout/discard lanes can make quad shuffles unsafe on some pipelines) |
| `mcopt.shade.pbr.ssrBilateral` | true | startup | depth-aware tap weights |

## Limits (known, by construction)

- **Needs the TAA history with depth** (`ShadeLook.ssr.x` and `.y`: TAA/TAAU on): without it the module does nothing and PBR looks as before.
- It mirrors **last frame's** image: one frame of lag on moving objects, nothing that was off screen, and no first-frame image after
  a resize/reallocation (the same as the puddles and film).
- Anything behind the camera, off the sides or above/below the screen is the analytic sky/ambient, as for the puddles. Hits near the screen edge fade out over 6 %.
- Translucent PBR materials (stained glass with a specular map) are not covered; the water, glossy translucents and wet film are unchanged.
- Rough reflections are a blur of the screen at the hit, not a lobe integral: far from physically exact for very wide lobes (hence the
  cut-off), and the filter's noise relies on TAA.
- A PBR surface that is also rained on gets its wet film's own reflection on top (two marches in that quad); the film is not aware of the PBR hit.
- Light leaks: depth is tested against last frame's depth with the puddles' thickness rule; thin things (fences, panes) are passed through.

## Cost (to measure)

Where nothing qualifies the cost is the gate (a few ALU ops per PBR pixel; no cost without a loaded material pack: the PBR variant
is not even built). A qualifying quad costs a 12-32 step march (3-8 per lane + 3 bisection reads) plus `1 + taps` colour reads
(`+ taps` depth reads with bilateral). Expect it to be close to a puddle quad when taps are small; a scene full of polished metal at
native resolution is the worst case. Measure as the water/wet notes do: the mcbench perf scenes with and without
`-Dmcopt.shade.pbr.ssr=false` in the same session, and `-Dmcopt.shade.pbr.ssrTaps=0` / `ssrQuad=false` to split the filter and the
re-aim. Cheaper dials: lower `ssrSteps`, `ssrTaps`, `ssrDist`; raise `ssrGate`; lower `ssrRough`.

## Tuning notes

- `rough` here is labPBR's `(1 - smoothness)^2` (what `shadeOwnOther` already calls roughness; its sun GGX squares it again). The blur
  tangent is `rough x ssrBlur`: smoothness 0.5 -> rough 0.25 -> the footprint is a quarter of the travelled distance.
- Metals always pass the gate unless rough; dielectrics only toward grazing angles (Schlick), like a real wet surface.
- If rough metals look noisy before TAA settles: more taps or a smaller `ssrBlur`. If they look milky: raise `ssrGate`/lower `ssrRough`.

## Path-traced GI (PTGI)

The screen reflections are switched off while path-traced lighting runs: the traced scene's own variant of the opaque terrain
(`ShadeMsl.GI`, built only while a traced scene runs) never gets `pbr_ssr.metal` or `SHADE_PBR_SSR`, so the PBR environment term is exactly
the traced mirror's (ptgi_guides.metal) there. Turning PTGI off brings the raster variant, with the SSR, back by itself. Nothing to set.
