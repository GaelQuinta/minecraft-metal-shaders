# Path-traced lighting: roadmap

Where path-traced lighting stands and what is still to do, one row per feature. The item numbers and phases are fixed, so other notes can refer to them. Checked against the code on 14 December 2026.

- What was measured, taken up or set aside: [PTGI_FINDINGS.md](PTGI_FINDINGS.md).
- How each switch works and how to check it: [PTGI_ISOLATION.md](PTGI_ISOLATION.md).
- Settings and presets for players: [PTGI.md](PTGI.md#trying-it).

Status words:

- **Preset**: on for players from the preset named and in every preset above it (Performance, Balanced, Quality, Ultra).
- **Switch**: built and checked offline, off until its `mcopt.shade.ptgi.test.*` property is set.
- **Part**: some of it is in a preset, the rest is open.
- **Open**: not started.

"Lamp" in these notes means any placed block that gives light (a torch, a lantern, a glowing block), not only the redstone lamp.

## Where it stands

The four phases list every feature, 20 items in all, in the order they are worth having. They are the map, and their numbers do not change. A phase is finished when none of its rows has anything left under "Still open". None is finished yet; the counts say how far each has come.

| Phase | Items | In a preset | In part | Behind a switch | Not started | Stages that take it further |
|---|---|---|---|---|---|---|
| 1: make what exists dependable | 1 to 5 | 2 | 2 | 1 | 0 | 1, 3, 4, 5 |
| 2: the features people notice | 6 to 11 | 5 | 0 | 1 | 0 | 1, 5 |
| 3: coverage and scale | 12 to 16 | 1 | 2 | 2 | 0 | 5 |
| 4: long horizon | 17 to 20 | 0 | 3 | 1 | 0 | 1, 2 |
| All | 20 | 8 | 7 | 5 | 0 | |

Every item has been started: 8 are on for players, 7 are partly on, and 5 wait behind a switch.

## Next

The stages are the order of work from here, in five steps. A stage is not a phase: each takes up open points of the items it names, wherever they sit in the phases, and no stage finishes a phase alone. Each piece of work becomes an issue before it starts ([CONTRIBUTING.md](../../CONTRIBUTING.md)). A fix for a fault may change a default; new behaviour ships off, behind its own switch.

| Stage | Items | What | Why here | Done when |
|---|---|---|---|---|
| 1. Lose no light, measure honestly | 2, 8, 18 | Done: the six known faults are fixed (below), a capture records every switch and all ray flags, and the replay counts the light cache's work for each run. Left: build the shared test world below with fixed routes (a held view, a strafe, a fast turn, a placed light switched on and off), and find the noise band of paired runs | Small, checkable offline, and everything later is judged through them | A light placed in a dark room shows in a rough metal floor within 16 frames (met: in the game it is there in the first shot, under 0.1 s); paired runs agree within a known noise band (open) |
| 2. Slower Macs | 18 | Hold frame rate waits for the frame to settle after its own change and after arriving (it lowers six things in fourteen seconds at Quality now). First measurements on a base M3 or M4; a default preset by GPU and memory; the frame-time spikes at Ultra | Every number so far is from one M4 Pro | Balanced holds 60 fps on the M4 Pro (1.7 ms away in a village at night); a measured target exists for a base chip |
| 3. Placed lights and visibility | 3, 4, 5 | For placed lights (torches, lanterns, glowing blocks): keep whether a surface can see a light apart from the light it gives. Skip shadow rays to lights that full blocks hide. Answer a placed or removed light at once, by tracing the same sample with and without it | Most samples of placed lights go to hidden ones, and bounced light lingers for more than a second after one is removed | Trace time falls in scenes with many placed lights; light after a removed one settles in half the time, and walls it does not reach stay steady |
| 4. Light that stays with the world | 2 | Two replay tests first: the trace time with the scattered ray skipped at every settled full-block receiver, and each receiver's cached light against its own converged light, by distance to a corner. Only if both pass: settled receivers take their indirect light from the light cache | The largest gain on offer, most of it while the view turns. Lamp light read from the cache saved nothing in the game, so this has to earn its place | The first test shows a saving worth the work, and the second shows corners keep their shade |
| 5. The switches, seen in a world | 4, 6, 9, 13, 14 | Judge shafts, lit translucents, light through leaves, refraction, caustics and light detail in play. Try full-rate glass rays only beside placed lights at Balanced | They pass their checks and have not been judged in play | Each is in a preset or set aside with a reason |

### The faults fixed in stage 1

Six faults were found by reading the code; none had been reported from play. All six are fixed, each with a check that failed before and passes now. In the order a player would notice them:

1. **A light placed in a dark room was slow to show in a rough metal floor, or never did** (item 8; Quality and Ultra). In the game, with a light placed in a sealed dark room over an iron floor, the reflection stood at a third of its strength for half a second and was not all there after three; it is all there in the first shot now.
2. **A polished tile's reflection bled into a rough tile beside it** (item 8). Neighbours are weighed by how alike their roughness is.
3. **Hold frame rate could drop a feature that cost nothing** (item 18). A feature whose pass is not running is never dropped, and dropping a mirror counts what goes with it. In the game it still lowers more than the target needs, because it judges the frame too soon after its own changes: that is the first work of stage 2.
4. **In a held view, about half the settled tiles never refreshed the light cache** (item 2). Every settled tile now refreshes about once in 32 frames, at no measurable cost.
5. **The daylight share of cached light was off at dawn, at dusk and in rain** (item 2). It agrees with the traced path within 0.002 now.
6. **Captures did not record every setting.** They do, and the replay follows what each frame ran.

Two more came from play and are fixed with them: the strip of a waving leaf face that slides past its block was left at the raster's light ([leaves](PTGI_ISOLATION.md#waving-leaves-going-dark)), and a walking player's shadow from placed lights restarted more history than its light changed ([shadows](PTGI_ISOLATION.md#the-players-shadows-in-a-playtest)). With that corrected a playtest still found the noise around the moving player not worth it, so lamp shadows that keep up with a moving entity are the option "Fast player shadows", off by default and in no preset.

What each fix measured, and the faults found on the way that are still open: [PTGI_FINDINGS.md](PTGI_FINDINGS.md#known-faults).

## Phase 1: make what exists dependable

Everything later is judged through the noise floor and the frame budget, so these come first.

Standing: 2 of 5 in a preset, 2 in part, 1 behind a switch.

| # | Feature | Status | On from | Still open | Detail |
|---|---|---|---|---|---|
| 1 | Timing readout and quality presets | Preset | Every preset | Times for what runs inside the trace | [Levels](PTGI_ISOLATION.md#quality-levels-and-the-frame-budget), [F3](PTGI_ISOLATION.md#where-a-frames-time-goes-f3) |
| 2 | Bounce light reused across pixels and frames | Preset | Balanced (light cache), Quality (shared bounce samples) | Samples kept between frames made the filtered image worse | [Notes](PTGI_FINDINGS.md#item-2-bounce-reuse) |
| 3 | Light memory for hidden lights | Switch | | Remembers three lights and costs a fifth to a half more trace; lamps chosen by sight may take its place | [Notes](PTGI_FINDINGS.md#item-3-light-memory) |
| 4 | Denoiser robustness | Part | Every preset (speck filter, lamp changes bounded by sight) | Light that lingers after a lamp is removed; blur while the view turns; light detail and lamp changes in the filter are switches | [Filter](PTGI_FINDINGS.md#item-4-history-and-the-filter), [detail](PTGI_FINDINGS.md#item-4-light-detail), [lamp changes](PTGI_FINDINGS.md#item-4-lamp-changes) |
| 5 | Trace cost in heavy scenes | Part | Every preset (a third cheaper), Quality (many lights) | The glass and water march; direct-light sampling, half of what remains | [Notes](PTGI_FINDINGS.md#item-5-trace-cost) |

## Phase 2: the features people notice

Standing: 5 of 6 in a preset, 1 behind a switch.

| # | Feature | Status | On from | Still open | Detail |
|---|---|---|---|---|---|
| 6 | Water and glass reflections, with the player in them | Preset | Balanced (glass at full detail from Quality) | Entities in the mirror; terrain beyond the traced scene; ripples | [Notes](PTGI_FINDINGS.md#item-6-reflections) |
| 7 | Highlights from the sun and lamps on smooth surfaces | Preset | Balanced | Held lights; a pack's surfaces under placed lamps | [PTGI_HIGHLIGHTS.md](PTGI_HIGHLIGHTS.md#the-highlights) |
| 8 | Blurry reflections on rough metals | Preset | Quality | Entities and moving lights in the reflection; rough non-metals | [Notes](PTGI_FINDINGS.md#item-8-rough-reflections) |
| 9 | Light shafts and lit fog | Switch | | Lamps lighting the air; tinted shafts; under water. Outdoors the mod's own shafts look the same for none of the cost | [Notes](PTGI_FINDINGS.md#item-9-light-shafts) |
| 10 | Built-in materials for vanilla blocks | Preset | Quality (highlights read the table from Balanced) | Listed in [PTGI_HIGHLIGHTS.md](PTGI_HIGHLIGHTS.md#not-done-yet) | [Materials](PTGI_HIGHLIGHTS.md#built-in-materials) |
| 11 | Light from entities and effects | Preset | Balanced | A sky-wide lightning flash; bounced light from explosions and fireworks | [Notes](PTGI_FINDINGS.md#item-11-light-from-entities-and-effects) |

## Phase 3: coverage and scale

Standing: 1 of 5 in a preset, 2 in part, 2 behind a switch.

| # | Feature | Status | On from | Still open | Detail |
|---|---|---|---|---|---|
| 12 | Seamless range beyond 64 blocks | Preset | Ultra | Lamps beyond the line keep raster light; its cost alone | [Notes](PTGI_FINDINGS.md#item-12-seamless-range) |
| 13 | Translucent things receiving traced light | Switch | | Clouds; light tinted by stained glass | [Notes](PTGI_FINDINGS.md#item-13-translucents) |
| 14 | Water refraction and caustics | Switch | | Panes and flowing water | [Notes](PTGI_FINDINGS.md#item-14-refraction-and-caustics) |
| 15 | Nether and other dimensions | Part | Every preset (the Nether's ambient light) | Lava fields as many lights, which needs items 3 and 5 | [Preview features](PTGI_ISOLATION.md#preview-features) |
| 16 | Weather and time of day | Part | Every preset (moon, dusk, dawn and storms without a history restart), Quality (cloud-dimmed sun) | A traced reflection on wet ground | [Notes](PTGI_FINDINGS.md#item-16-weather-and-time-of-day) |

## Phase 4: long horizon

Standing: none of 4 wholly in a preset, 3 in part, 1 behind a switch.

| # | Feature | Status | On from | Still open | Detail |
|---|---|---|---|---|---|
| 17 | Adaptive sampling | Part | Every preset (catch-up rays where the view just changed) | More rays where the image is still noisy | [Test switches](PTGI_ISOLATION.md#test-switches) |
| 18 | Hardware tiers | Part | Four presets, Hold frame rate, ray grids from 25% to 100% | Untested below an M4 Pro; no default preset by GPU or memory | [Levels](PTGI_ISOLATION.md#quality-levels-and-the-frame-budget) |
| 19 | Reference and photo mode | Switch | | A mode a player can use for screenshots | [Notes](PTGI_FINDINGS.md#item-19-reference-image) |
| 20 | Mod and pack compatibility | Part | Balanced (real block models) | The model registry holds 65,536 faces, which a large mod pack may fill; modded emission; resource reloads | [Notes](PTGI_FINDINGS.md#item-20-the-model-registrys-limit) |

## Outside the numbered list

| Feature | Status | On from | Still open | Detail |
|---|---|---|---|---|
| The player's and mobs' shadows | Preset | Every preset (the player's sun shadow in first person), Balanced (lit ground at the feet, the player's lamp shadow), Quality (mobs'); lamp shadows that keep up with a moving entity are an option, off by default | Fast player shadows adds noise around a moving player | [Shadows](PTGI_ISOLATION.md#the-players-shadows-in-a-playtest) |
| Steady light on waving leaves | Preset | Every preset | A moving camera; rain | [Leaves](PTGI_ISOLATION.md#waving-leaves-going-dark) |
| Start-up: shaders prepared from the title screen and saved per machine | Preset | Every preset | The saved file's size after days of play | [Warm-up](PTGI_ISOLATION.md#warm-up) |
| Agreement with the mod's own look (sky light, lamp colours) | Preset | Every preset | Lamp reach and lamp power by the mod's curve stay switches | [Test switches](PTGI_ISOLATION.md#test-switches) |
| A shared test world | Open | | See below | |

### A shared test world

Planned: a data pack, so that it lives in the repository as text. On load it builds numbered stations in an empty flat world (a night porch, a lamp hidden behind a wall, post shadows, stained glass, water, lava, glowing blocks, a daylit room), and a function per station sets the player, the time and the weather. An unattended tour then takes a capture at each station for the offline replay. Every flicker or brightness fault found in play gets a station.
