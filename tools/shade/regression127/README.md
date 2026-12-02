# 1.2.7 regressions

Build with JDK 25 on an Apple Silicon Mac first.

```sh
./gradlew --no-daemon :metal:build
BASELINE_JAR=/absolute/path/to/metal-shaders-1.2.6-alpha.jar \
  python3 tools/shade/regression127/java-check.py
python3 tools/shade/regression127/run.py
```

`JAVA_HOME` must point to JDK 25. The Java runner uses locally cached JOML and Prism's LWJGL 3.4.3, like the other shader tools.
It checks all positions of the twelve sliders fixed by #21 in four presets, property values, file persistence,
reload, removal of default overrides, and the intentionally non-unit physical bases. It also checks invalid saved VL scales.
The same walk now covers the Fantasy style's `pastelSky` and `mistGlow`, which are unit multipliers of the same shape.

The sky fixture compares 1,024 sun/weather results with a baseline JAR, exercising reuse of one result across changing inputs.
It separately checks the optional opposite-sunset control and reports CPU time and allocated bytes. Timing this small routine
does not establish a game-wide FPS or GC improvement.

`FogBurnCheck` covers the cloudlike fog's dawn burn-off (ShadeLook.fogBurn): the fog is whole through the night and the first
hours of sun, the curve falls monotonically to nothing by 22 degrees of sun, it never starts burning while the sun is setting
(so an evening fog forms rather than switching on at sunset), rain holds it, and `mcopt.shade.fog.burnOff=0` keeps it all day.
It asserts the SHAPE; that the medium actually breaks into wisps and shrinks needs the GPU.

`FogModeCheck` covers the fog's three modes (`volumetric`, `classic`, `off`) and the Fog settings page. The modes must parse
to the codes the module uses, an unreadable value must fall back to `volumetric`, and every slider on the page must write the
value the module reads for that key - at its default position and at EVERY position, round-tripped through the property. The
module's defaults live in one registry (`FogDefaults`), so the menu and the shader cannot drift apart by construction; this
check re-derives both from the menu's own options anyway, and it is the thing that fails when one side is changed and the
other is not. It also requires each slider's extremes to be inside the module's clamp range, so a slider cannot offer a value
the shader then silently clips.

The GPU runner extracts **the production functions** from `shade_post.metal` and `vl.metal` and executes both on Metal.
Eight fixtures cover constant light/transmission, sky hidden by foreground texels, an outer same-depth observation, very close
geometry against sky, live texture subrects, valid negative haze corrections, and missing distant geometry. The original
1.2.6 shader fails the foreground-to-background borrowing assertion. Optional arguments: output directory and an alternate
directory holding the two shader source files, for checking the baseline.

These tiny fixtures demonstrate the depth reconstruction defect and its correction. They do not reproduce every Minecraft
scene, the specific M5 Pro video in #19, or the long-session native M5 crash in #16. Run the normal MSL/terrain checks and
`mcbench-run` game comparisons separately; don't collect performance timings while compiling or decoding recordings.
