# Fantasy profile

The `fantasy` profile combines the existing Fantasy lighting style with the optional painterly HDR post filter. It is intended for Apple Silicon Macs running Metal Shaders; it is not a generic Iris shader-pack preset.

## Enable it

In `<game directory>/config/mcopt.properties`, set:

```properties
profile=fantasy
```

Restart Minecraft. The profile keeps mcopt's own terrain renderer enabled, enables Metal Shaders, selects the Fantasy look and balanced quality, chooses turquoise water, and sets a restrained painterly finish. Explicit `mcopt.*` values in this config file and JVM `-Dmcopt.*` options override profile defaults.

The painterly pass is enabled at 35% by this profile. Set `mcopt.shade.fantasy.painterly=0` to disable the brush on the world; the painted sky is set separately by `mcopt.shade.fantasy.paintedSky` and does not need the brush, so `painterly=0` with the painted sky left on paints the sky and leaves the world alone. With both at zero the pass is not encoded at all. You can also adjust the settings live from **Pause → Shaders... → Fantasy**.

## What the look uses

- Softened direct-light terminators and violet-blue shadow fill, with warmer, stronger daytime sun.
- Broader block-light falloff; the existing coloured-light system remains active.
- Lower valley mist, using the shader's height-aware atmosphere.
- A pale, high sky: the chroma is pulled out of the sky LUT at constant luminance and the top of the dome is lifted a little, so a deep blue reads as a light lilac and an evening stays softly pink. Because it is baked into the LUT, the water's reflections and the fog fading into the sky follow it.
- The existing HDR bloom and filmic tone curve. The bloom's fog glow is a separate, player-facing knob (`mcopt.shade.user.fogGlow`) rather than something this profile pins.
- An optional structure-tensor pass and oriented 8-sector Kuwahara filter after temporal resolve and before bloom/tonemapping, with a distance-scaled brush and subtle grain.
- A painted sky: the world's brush cannot paint the sky (it takes its orientation from the image's structure tensor, and a smooth sky has no edges, so the tensor is flat and the sky comes out as a soft blur of itself). So the sky is painted by a **model** rather than a filter: the strokes are bands at constant latitude — which is what makes them curve like a dome — each with its own slightly different value and hue, with bristle streaks inside it. It is painted by the brush's pass, so the sky costs no extra target and no extra full-resolution read+write, but it does not require the brush: the sky is painted before the brush's own loop and the shader returns early when the brush's strength is zero, so `paintedSky` alone (with `painterly=0`) paints the sky and leaves the world unpainted.
- The existing layered wave water/reflection renderer, with the profile choosing a turquoise palette.

Foliage backlighting and volumetric cloud scattering remain provided by the renderer's existing foliage and cloud systems; this profile does not add a new foliage vertex format or replace the cloud marcher.

## Tuning

The profile values can be overridden in `config/mcopt.properties`:

| Setting | Default | Effect |
|---|---:|---|
| `mcopt.shade.fantasy.painterly` | `0.35` | Brush strength, 0–1; zero skips the brush on the world (the painted sky is its own setting) |
| `mcopt.shade.fantasy.brush` | `3.0` | Brush radius in output pixels, 2–5 |
| `mcopt.shade.fantasy.grain` | `0.35` | Paper-grain mix, 0–1 |
| `mcopt.shade.fantasy.paintFade` | `96` | Distance in blocks where the brush has fully shrunk, 16–512 |
| `mcopt.shade.fantasy.paintedSky` | `0.55` | The painted sky's strength, 0–1; zero leaves the sky unpainted. At 0.55 the bands move the sky's radiance about −6 % to +15 % |
| `mcopt.shade.fantasy.paintedSkyStrokes` | `9` | How many strokes lie between the horizon and the zenith, 2–40 |
| `mcopt.shade.fantasy.paintedSkyWander` | `0.5` | How much the strokes' edges drift as they curve around the dome, 0–1 |
| `mcopt.shade.fantasy.softness` | `0.85` | Soft terminator strength, 0–1 |
| `mcopt.shade.fantasy.shadowTint` | `0.55` | Cool shaded-side fill, 0–1 |
| `mcopt.shade.fantasy.blockLight` | `0.5` | Broader torch-light falloff, 0–1 |
| `mcopt.shade.fantasy.sunColor` | `1.0` | Warmer, stronger direct sunlight, 0–1 |
| `mcopt.shade.fantasy.mist` | `1.0` | Valley mist strength, 0–1 |
| `mcopt.shade.fantasy.pastelSky` | `0.55` | Chroma pulled out of the sky at constant luminance, 0–1 |
| `mcopt.shade.fantasy.splitTone` | `0.45` | Cool shade / warm light split-tone grade, 0–1 |
| `mcopt.shade.fantasy.shadowLift` | `1.6` | Lifted blacks (the black floor's multiplier), 0–4 |
| `mcopt.shade.fantasy.bloomVignette` | `0.7` | The vignette sparing what glows, 0–1 |
| `mcopt.shade.fantasy.iridescence` | `0.5` | Iridescent rim on silhouettes, 0–1; scaled by the surface's own light, so it stays a glint at night |
| `mcopt.shade.fantasy.bloomDispersion` | `0.5` | Chromatic dispersion and starburst in the bloom, 0–1 |
| `mcopt.shade.fantasy.mistGlow` | `0` | The mist's own violet light; off, so the air stays what the sun makes of it |
| `mcopt.shade.fantasy.motes` | `0.7` | Blue points of light inside the fog march, 0–1 |

For a lighter GPU load, turn the painterly setting off or choose the `performance` shader quality preset. The painterly filter is an optional additional cost when enabled.
