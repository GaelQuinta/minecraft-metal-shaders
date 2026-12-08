# Path-traced lighting: roadmap

Features in the order they are worth doing, looking ahead to a complete path-traced lighting system. Written on 3 December 2026. Effort is a rough guess. "Unchecked" marks an item whose current state in the code was not confirmed when this was written.

## Phase 1: make what exists dependable

Everything later is judged through the noise floor and the frame budget, so these come first.

| # | Feature | Why here | Effort |
|---|---|---|---|
| 1 | In-game timing readout and quality presets | Done: F3 (and the `mcopt.shade.ptgi.showTimings` HUD line) shows each stage's GPU time and which test switches are on, and a Low/Medium/High/Ultra preset row heads the GI page. Trace time is one number: what the light memory or bounce reuse adds inside it is measured in the fixtures, not on screen. | Done |
| 2 | Bounce-light reuse across pixels and frames | The largest remaining visible flaw: light that arrives only by bounce still flickers after a reset. The same idea as the light memory, applied to indirect paths. | Weeks |
| 3 | Finish the light memory | Ship the light memory and extend it past three lights. Short rays were measured and dropped (`PTGI_ISOLATION.md`). | 1 week |
| 4 | Denoiser robustness | Newly revealed areas, thin geometry (fences, bars, leaves) and moving lights are where half-resolution tracing shows. Also a specular channel for the compute filter, which item 8 needs. | Weeks |
| 5 | Trace cost in heavy scenes | The glass and water absorption march costs about 1.6 ms in a water cave, and many-light scenes need to scale. This buys the budget for phase 2. | 1–2 weeks |

In the game, the first light memory added small flashes (about ten on screen) at a torch-lit porch at night. It now steers a texel only where most of its light is hidden, which removed them, and `GI_SPECKS=1` in the pixel fixture counts such specks for every test switch.

Where the rest of phase 1 stands:

- Item 2: bounce reuse is in behind a test switch (remembered bounces, `mcopt.shade.ptgi.try.bounceReuse`). It calms bounce-lit scenes in the fixtures for about a tenth to a quarter more trace time, but it has no mean check with the deep-bounce cache on and has not been tried in a world yet.
- Item 3: the light memory steers only where most light is hidden (above). It has not shipped, and still remembers three lights.
- Item 4: the steady history limit now applies per texel, in proportion to the share of its light that comes from the sky and sun, so torch-lit rooms no longer fill with specks at dawn and dusk. The filter trial (`mcopt.shade.ptgi.try.filter`), which restarts history a moved light has left stale, no longer restarts settled texels in held views by chance. It is still a test switch, and the compute filter has no specular channel yet.
- Item 5: a cheaper trace that shares one absorption march and returns identical frames is in behind `mcopt.shade.ptgi.try.fastTrace` (no key), checked and timed in heavy fixture scenes; it has not shipped. Scaling to many lights is still open.
- Outside the list: banners keep their dyed colours under path-traced lighting, and `mcopt.test.screenshot.after=<seconds>` (with `-Dmcopt.shade.ptgi.dev=true`) saves the finished frame to PNG without anyone at the screen, so unattended test runs can be judged by eye.

### A shared test world

Planned: one standard world that holds every scene the tests care about, so any developer can load it and see or measure the same thing. The plan is a data pack rather than a saved world, so it lives in the repository as text: on load it builds numbered stations in an empty flat world (the night porch with and without its railing, a bright lamp hidden behind a wall, post shadows, stained glass, water, lava, glowing blocks, a daylit room with a window, plus stations generated from the same seeds as the fixture's random scenes), and a function per station places the player, the time and the weather. An unattended tour then visits each station with the flicker meter on and takes a GI capture there, which gives the offline replay its regression set. Every flicker or brightness regression found in play gets a station.

## Phase 2: the features people notice

| # | Feature | Why here | Effort |
|---|---|---|---|
| 6 | Glass and water reflections, with the player's own body in the ray scene | Highest visual return: flat mirrors need no extra denoising, and glass and water are everywhere. | 2–3 weeks |
| 7 | Specular highlights from torches and sun on smooth non-metals | Glints on polished stone, ice and wet ground. Cheap next to full reflections, and it makes materials read as materials. | 1 week |
| 8 | Blurry reflections on rough metals | Most of a PBR pack is rough, not polished. Needs item 4's specular channel and several rays, so it is the costliest per frame. | Weeks |
| 9 | Light shafts and lit fog | Sun through windows, leaves and cave mouths; torchlight in mist; shafts underwater. Reuses visibility the tracer already computes. | 2 weeks |
| 10 | Built-in materials for vanilla blocks (unchecked) | Without a labPBR pack most of items 6–8 would not show. Defaults for water, ice, glass, metal blocks and polished stone make the system work out of the box. | 1 week |
| 11 | Light from entities and effects (unchecked beyond held lights) | Fire, blazes, glow squid, lightning, explosions. Held and moving lights exist; this extends the list of sources. | 1–2 weeks |

## Phase 3: coverage and scale

| # | Feature | Why here | Effort |
|---|---|---|---|
| 12 | Seamless range beyond 64 blocks | The handover to the coarser distant fallback is most visible in open terrain and large builds. | Weeks |
| 13 | Translucent things receiving traced light | Particles, clouds, stained glass and light passing through leaves sit outside the traced result. | 2 weeks |
| 14 | Water refraction and simple caustics | The step after item 6 for water; noticeable in pools and shorelines, less so elsewhere. | Weeks |
| 15 | Nether and other dimensions (unchecked) | Lava fields are the worst case for many lights, and there is no sky. Depends on items 3 and 5. | 2 weeks |
| 16 | Weather and time of day | Wet reflective ground in rain, moonlight, lightning flashes handled without a history reset. | 1–2 weeks |

## Phase 4: long horizon

| # | Feature | Why here | Effort |
|---|---|---|---|
| 17 | Adaptive sampling | Spend extra paths only where the image is still noisy, instead of a fixed one per pixel. | Weeks |
| 18 | Hardware tiers | Presets that hold a frame rate from the base M-series up, tied to dynamic resolution. Needs item 1. | 1–2 weeks |
| 19 | Reference / photo mode | Accumulate many paths on a still camera for screenshots. It doubles as ground truth for checking everything above. | 1 week |
| 20 | Mod and pack compatibility | Modded block models and emission, resource reloads, and a documented way for packs to tune materials. | Ongoing |

Two judgement calls in the order: the readout is first because it is nearly free and unblocks tuning, and built-in materials (10) come after reflections, since they only matter once there is something for them to show.
