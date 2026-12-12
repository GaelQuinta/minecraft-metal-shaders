# Path-traced lighting page checks

Checks the Path-traced lighting settings page and its Advanced sub-page without starting the game. The tool loads the mod's built classes with the Minecraft jar and its libraries from Gradle's Fabric Loom cache. It then drives the page's options and the quality levels the way the page and its Reset button do. No window, no GPU, nothing launched. Build first with `./gradlew :metal:build`, then:

```sh
tools/shade/gimenu/run.sh            # the checks: PASS or FAIL lines, exit 1 on any FAIL
tools/shade/gimenu/run.sh page       # both pages as text, two rows to a line as on screen, and a table of every row
tools/shade/gimenu/run.sh values     # every setting as a reset leaves it, by level, one line each (for diffing two builds)
```

A pass ends with `gimenu: PASS`. It uses JDK 25 (`JAVA_HOME`) and Python 3.

## What the checks prove

`run.sh` runs `GiMenuCheck` twice, once without the developer switch and once with `-Dmcopt.shade.ptgi.dev=true`, since the page differs. Then `fit.py` measures every label either run wrote.

| Check | What it proves |
| --- | --- |
| rows | Every `ShadeOption` in `ShadeGiOptions` is on a page, or is part of a merged row. Developer rows (the `DEVELOPER` list and the bounce light's resolution) stay hidden without the switch unless their property is set. Ray resolution with its trace grid steps (100, 50, 42, 37.5, 33, 25%), catch-up rays, Hold frame rate and its target, the light cache, block models and the reflections are all on the main page. Reset page reaches every row except the main switch and the preset. |
| texts | Every row has a caption and a tooltip in Spanish and English. Both Chinese tables have its caption, tooltip and choice names, plus the section headers and the buttons. |
| labels | Every "caption: value" a row can show, in English, Spanish and both Chinese tables, fits its button. The widths come from `tools/shade/labelfit/check.py` (the game's font from the jar). Unlike labelfit, this reads the options as built, so merged rows, sliders of any kind and the developer rows are measured too, with the status row under the main switch (each preparation phase, the shader count at four digits) and the line over the progress bar at the bottom of the screen (within the narrowest GUI, 320 pixels). |
| reset | At each level (Same as shaders, Performance to Ultra, None), every row is changed and the preset shows Custom. Then Reset page runs as its button does. Path tracing stays on, the preset stays, nothing shows Custom, and every row and level setting reads the level's value. The next level is then picked, and the rows follow it. At None every row is the player's, so the rows follow the next level only after Reset page there. |
| choose | At each level every row is changed by hand, then the preset row is clicked (`ShadeGiPage.nextPreset`). The next preset shows no Custom and every setting it sets reads its value; None, which sets nothing, leaves the settings as they were. |
| follow | Each row a level sets is set away from the level's value and back to it, at each level. It then follows every other level and the preset shows no Custom. Traced edge is checked the same way: set from Seamless to a fade and back. |
| keys | Every key binding is in the tool's table, and each one switches the property of a row on the page or a test property listed as having no row. Every binding name is translated in `assets/mcopt-metal/lang` (es_es, zh_cn, zh_tw). |

Hold frame rate stays off throughout: when it is on, the budget measures frames, which needs the game.

## Limits

- Chinese glyph widths are estimates (labelfit counts 9 pixels a glyph). The "Force Unicode font" option is not checked.
- The greyed main switch's reasons, the tooltips' own length and F3 are not measured.
- The key table in `GiMenuCheck.KEYS` is kept by hand. A new binding fails the check until it is added there.
- Behaviour that only the game shows is not covered: the warm-up of a switch turned on, restart noise, how a row looks.

`values` reads only what every build of the page has, so it also runs against an older build. Point `GIMENU_CLASSES` at that build's classes directory and diff the two outputs. No line should change unless a default was meant to change.
