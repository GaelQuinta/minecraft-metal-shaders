# Screen-space reflections on labPBR terrain

**PBR SSR is off by default on every preset.** Enable it under **Lighting → PBR (resource packs)** and restart Minecraft.
Use a labPBR resource pack with specular maps, HDR and TAA or TAAU. A polished block can then reflect nearby
objects visible in the previous frame. A rougher surface blurs them more, especially at a distance.

## Material model from #102

`ShadePbr` builds normal and specular atlases alongside the block atlas. The normal map supplies the normal and
material ambient occlusion (AO). In the specular map, red gives perceptual smoothness and green gives linear
reflectance at normal incidence (`F0`). Green values from 230 through 255 identify conductors, which take their
`F0` from the albedo. Alpha supplies emission, with 255 decoded to zero before filtering.

In `terrain_own.metal`, `shadeOwnOther` evaluates reflections inside the specular branch. Both the specular
setting and the largest component of `F0` must be positive. The environment and screen reflections share the
same material normal, mirror direction and roughness terms.

- `perRough = clamp(1 - smoothness, 0.045, 1)` is perceptual roughness.
- `rough = max(perRough², 0.0025)` is GGX alpha. It controls the screen reflection's blur and cut-off.
- `F_env` is the roughness-aware Fresnel term. For dielectrics, `envRoughVis` fades the environment out as
  `perRough` rises from 0.25 to 0.72. Conductors keep `envRoughVis = 1`.

The existing environment includes sky, clouds, ambient light and local cave lighting. The Nether and End have their
own ambient colours. A screen hit replaces a fraction of this environment before the shader applies `F_env`,
`envRoughVis`, material AO and specular strength. Direct sunlight and the pack's emission remain separate.

## Per-pixel trace

1. Require valid colour and depth history (`ShadeLook.ssr.xy`), positive previous exposure and positive SSR strength.
   Plants and leaves never trace (thin or foliage surfaces: crossed blades show no mirror image, and a pack's glossy
   grass cost 4.8 ms at native before this gate, `REALISTIC.md`). Visibility is
   `max(F_env) × envRoughVis × min(specular, 1) × material AO`. The weight rises smoothly from zero at `ssrGate`
   to one at `1.8 × ssrGate`, then fades with GGX alpha from `0.6 × ssrRough` to `ssrRough`. A zero weight skips the trace.
2. Each eligible pixel traces its own ray in `pbr_ssr.metal`. Cutout fragments can discard neighbours, so this path
   uses no quad shuffles. The ray starts 0.02 blocks above the face and follows the normal map's reflection direction
   through the previous frame's unjittered projection. Steps are closer together near the origin.
3. Compare the ray with linear view depth in `prevDepth`. Each candidate crossing gets three bisection steps and a
   thickness test. A rejected thin obstruction can serve as a fallback if the ray finds no better hit. Hits fade near
   the screen edge and the end of the ray. A miss keeps the environment.
4. Sample `prevScene` at the hit. The blur radius in blocks is `distance × rough × ssrBlur`. Project it into texture
   coordinates and limit its larger axis to 6% of the image. Above 0.0008 in UV space, a rotated Vogel disc adds
   weighted samples. The bilateral option reduces the contribution of samples at other depths.
5. Undo the previous exposure and limit radiance to 256 per channel. Apply distance haze only in the Overworld
   when enabled and allowed by the fog state. The returned alpha includes the material weight from step 1, so the
   replacement fades smoothly even at the roughness cut-off. The final blend uses `saturate(alpha × ssrStrength)`.

## Settings

All keys below use the prefix `mcopt.shade.pbr.` in system properties or `config/mcopt.properties`.
Preset values run from Performance through Balanced and Quality to Ultra.

| Key | Default | When read | Effect |
|---|---|---|---|
| `ssr` | false | Startup | Compile the SSR variant. Restart after changing this switch. |
| `ssrStrength` | 1 | Live | Blend strength from 0 to 2. Zero bypasses the trace. |
| `ssrBlur` | 1 | Live | Radius multiplier from 0.25 to 4. |
| `ssrRough` | 0.55 | Live | GGX alpha cut-off from 0.1 to 1. |
| `ssrGate` | 0.05 | Live | Visibility threshold from 0.005 to 0.5. |
| `ssrSteps` | 8 / 12 / 16 / 24 | Startup | Up to this many steps per pixel, plus three refinements per crossing. Range 4–64. |
| `ssrDist` | 96 | Startup | Maximum length in blocks, from 8 to 256. |
| `ssrTaps` | 4 / 6 / 8 / 10 | Startup | Extra samples per filtered hit, from 0 to 16. Zero keeps the centre sample only. |
| `ssrBilateral` | true | Startup | Weight each additional sample by depth agreement. |

## Variants and limits

`ShadeMsl.ownFragmentSource` includes the module only for HDR raster terrain with PBR materials, including cutouts.
The **PTGI terrain variant excludes PBR SSR** and uses its own reflection path. When raster rendering resumes,
the startup choice applies again. Translucent terrain, water and wet film retain their own reflection paths.
Rain can therefore add a second reflection over a polished block.

`ShadeLook` is 1376 bytes in every variant (the Realistic fields follow at 1296, `REALISTIC.md`). Without the SSR
compiled in, its float4 at byte 1280 is padding. The SSR shader reads strength, threshold, cut-off and blur from there.

History can lag moving objects by a frame. Off-screen geometry is unavailable, and thin fences or panes can leak
background colour. The first frame after history invalidation uses the environment alone.

## Measuring cost

Compare identical mcbench views with `mcopt.shade.pbr.ssr` off and on in separate launches under the same conditions.
Include a matte scene and a close view of polished blocks. Within an enabled run, setting `ssrStrength=0` isolates
the trace and filter cost. Restart with `ssrTaps=0` to isolate filtering. Each filtered hit costs one centre colour
read plus the extra colour taps and, when bilateral weighting is enabled, one depth read per extra tap.
