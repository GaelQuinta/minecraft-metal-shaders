# Path-traced lighting: findings

What was tried for path-traced lighting and what came of it, one row each with its headline number. Plans are in [PTGI_ROADMAP.md](PTGI_ROADMAP.md).

- Measured on an Apple M4 Pro under macOS 27.2 unless a row says otherwise.
- The last column leads to how a row was measured and how to run it again.
- "Not in the tree" marks a trial whose code and full record are not in this repository, so the row is all there is here.

## Taken up

| Tried | Result | On from | Record |
|---|---|---|---|
| Compile the trial switches' state only while a switch is on | Trace about a third cheaper: 12.8 to 8.6 ms in a lantern-lit room | Every preset | [Trace kernel](OPTIMIZATION_LOG.md#ptgi-trace-kernel) |
| Eight lamp proposals for each direct-light ray (many lights) | Direct-light noise 2 to 3 times lower for 1.1 to 1.4 times the trace | Quality | [Many lights](OPTIMIZATION_LOG.md#many-lights) |
| First-bounce samples shared among neighbouring texels | 0.53 to 0.60 of the noise that the same time spent on more paths leaves | Quality | [Item 2](#item-2-bounce-reuse) |
| Paired bounce lights | A lamp-lit wall's variance about 4.5 times lower at the same mean | Quality | [Item 4](#item-4-history-and-the-filter) |
| The light cache with its bounce part | Trace 11.7 to 9.0 ms on a night capture | Balanced | [Test switches](PTGI_ISOLATION.md#test-switches) |
| A speck filter for young history | Specks after a reset down 74% at a night porch | Every preset | [Test switches](PTGI_ISOLATION.md#test-switches) |
| Catch-up rays with a budget | While turning, 13 to 14% more trace at a 5% budget against 34 to 44% without a limit | Every preset | [Test switches](PTGI_ISOLATION.md#test-switches) |
| Lamp changes bounded by reach and sight | A sealed lamp going out restarted 100% of the view before and none of it after | Every preset | [PTGI.md](PTGI.md#a-placed-light-switching-anywhere-restarted-the-view-lampeditreach) |
| Real block models in place of outline boxes | Beds, chests and shelves take and cast light by their shape | Balanced | [Test switches](PTGI_ISOLATION.md#test-switches) |
| Waving leaves lit from the face at rest | A shaded leaf block holds at 28 to 29 of 255 where it swung between 25 and 42 | Every preset | [Leaves](PTGI_ISOLATION.md#waving-leaves-going-dark) |
| The strip a waving leaf face slides past its block, lit from the leaf it slid out of | Leaf texels left untraced: 2,232 to 29,184 by case to none; about 0.03 ms of trace where no face has slid | Every preset | [Leaves](PTGI_ISOLATION.md#waving-leaves-going-dark) |
| The player's sun shadow and lit feet in first person | The player casts a sun shadow where the game draws no body, and the ground under the feet is no longer black | Every preset (sun), Balanced (feet) | [Shadows](PTGI_ISOLATION.md#the-players-shadows-in-a-playtest) |
| Shaders prepared from the title screen and saved per machine | A launch with an empty system cache prepares in 4.6 s against 39.5 s | Every preset | [Warm-up](PTGI_ISOLATION.md#warm-up) |
| Build first what the first traced frame needs | First traced frame 8.2 s after the world's first frame on a first-ever launch | Every preset | [Warm-up](PTGI_ISOLATION.md#warm-up) |
| Ray grids of 42% and 37.5% | Error 3.70 and 3.73 against 3.65 at 50% in a lamp-lit interior | Ray resolution steps | [MetalFX upscale](PTGI_ISOLATION.md#metalfx-upscale-replay-only) |
| The light MetalFX's denoiser drops, given back | A lamp-lit room from 12% to 1% below the compute filter's picture | With MetalFX | [MetalFX energy](PTGI_ISOLATION.md#metalfx-energy) |

## Behind a switch

| Tried | Result so far | Waits for | Record |
|---|---|---|---|
| Lamp shadows that keep up with a moving entity, history shortened by the share of light that changed (the option "Fast player shadows") | The shadow follows within a few frames where it took about 110. Measured flicker near a walking player is 1.02 to 1.04 of a standing one, yet in play the noise around the moving player was still judged not worth it (15 December 2026), so it is off by default and in no preset | Less noise around a moving player | [Shadows](PTGI_ISOLATION.md#the-players-shadows-in-a-playtest) |
| Light memory for hidden lights | The best filtered image in a lit interior, at 1.36 times the trace; no gain where nothing is hidden | A cheaper way to know which lamps are hidden | [Lamp sampling trials](PTGI_ISOLATION.md#lamp-sampling-trials-that-were-not-taken-up) |
| Light detail in the filter's edge stop | Settled blur 2.06% to 1.22% of the level in a lamp-lit room | A look in play; flicker beside features one texel wide | [Item 4, detail](#item-4-light-detail) |
| Lamp changes answered by the filter | Error 16 frames after a torch is removed, 5.3% to 3.2% | A look in play | [Item 4, lamp changes](#item-4-lamp-changes) |
| Bounced light on fewer texels than direct light | Frame 27.0 to 23.2 ms at a quarter rate (Quality, 50% grid, night) | Its look in motion | [Bounce rate](PTGI_ISOLATION.md#bounce-light-at-a-lower-rate-bouncescale) |
| Traced light shafts | In open air the mod's own picture exactly; indoors his haze is lit | Lamps lighting the air; a reason to pay 0.4 to 1 ms | [Item 9](#item-9-light-shafts) |
| Lit translucents and light through leaves | 0.2 to 0.4 ms, and about 1% of the trace | A look in play | [Item 13](#item-13-translucents) |
| Traced refraction and caustics | 0.8 ms with water filling the view; caustics for nothing | A look in play | [Item 14](#item-14-refraction-and-caustics) |
| Surface light paths | Lava lake noise down 43%, torch hall up 31% | A way to turn it on only where it helps | [Test switches](PTGI_ISOLATION.md#test-switches) |
| Reference image | Averages every frame's raw light on a still view | A mode for players | [Item 19](#item-19-reference-image) |
| Lamps chosen by sight (lamp masks per cell) | Filtered noise 10 to 26% lower for 9 to 10% more trace | A look in the game | Not in the tree |
| Light kept on block faces | Offline, trace 2% lower at Balanced and 14% at Quality; in a village at night in the game, no saving | A lamp-lit interior timed in the game | Not in the tree |

## Set aside

| Tried | Result | Would reopen if | Record |
|---|---|---|---|
| Hold frame rate checking what a drop saved and putting it back | A drop judged while its pipeline still built, or from one noisy reading, came back and went again every few seconds | A step's saving can be checked without switching it | [Hold frame rate](PTGI_ISOLATION.md#hold-frame-rate-absent-stages-and-dependencies) |
| Handing the light cache's slot from the path pass to the sample-sharing pass | Correct on every record; trace 0.998 of before against 1.001 to 1.007 for the same shaders twice | The later deposit grows past its 0.7% of the trace | [Light cache](PTGI_ISOLATION.md#the-light-caches-bounce-refresh-and-daylight-share) |
| Letting a due cache refresh override the settled skip | Every tile refreshes, for 6% more trace | Never: turning the phase does the same for nothing | The same |
| MetalFX's denoised scaler as an upscaler | Costs more than a smaller grid saves; 1.5 to 2.8 times our edge error | Listed in the record | [MetalFX upscale](PTGI_ISOLATION.md#metalfx-upscale-replay-only) |
| Bounce samples kept between frames (reservoirs) | Raw frames far calmer, filtered image worse | The temporal filter no longer counts on independent frames | [Item 2](#item-2-bounce-reuse) |
| An any-hit query for a path's last segment (short rays) | Nothing saved; 2 to 5% slower in lit captures | | [Test switches](PTGI_ISOLATION.md#test-switches) |
| A lamp reservoir and three other lamp sampling trials | The reservoir lowered raw noise, not the filtered image's | | [Lamp sampling trials](PTGI_ISOLATION.md#lamp-sampling-trials-that-were-not-taken-up) |
| A short history beside the long one | Dark rooms 20 to 60% too bright | | [Test switches](PTGI_ISOLATION.md#test-switches) |
| A wider spatial filter for close-up surfaces | Noise down about a third, light detail blurred | | [Item 4](#item-4-history-and-the-filter) |
| A fourth, wider filter step for young history | A third fewer blotches for nearly three times the blur | | [Item 4, detail](#item-4-light-detail) |
| Compacted ray structures and merged faces | Half the bytes, no change in trace time | Something other than memory latency bounds the trace | [Trace time](PTGI.md#where-trace-time-goes-on-apple-gpus) |
| Holding the loading screen until traced light | Replaced by a progress bar after a playtest | | [Warm-up](PTGI_ISOLATION.md#warm-up) |
| The game's light levels as the filter's change signal | Only 17 to 30% of the receivers whose light changes are in the game's set | | Not in the tree |
| Block light levels or section connectivity as a guide to hidden lamps | Each predicts 0.0 to 0.4% of blocked lamp samples | Sealed rooms and caves, untested | Not in the tree |
| Exact face identity as the filter's edge stop | The filter already keys on exact planes: the error moves by -2.3% to +0.5% | | Not in the tree |
| A block-occupancy grid for short shadow rays | Same frames, trace about 5% slower | Shadow rays get a pass of their own | Not in the tree |
| Glowing ores as lights in the trace | A wall beside an ore gets 9% of the mod's halo | | Not in the tree |

## Questions answered

| Question | Answer | Record |
|---|---|---|
| How fast is each preset in the game? | 74.5, 54.4, 36.0 and 25.1 fps, Performance to Ultra | [Levels](PTGI_ISOLATION.md#quality-levels-and-the-frame-budget) |
| What bounds the trace on Apple GPUs? | Memory latency, not arithmetic: 4 to 15 times the triangles cost about 1% | [Trace time](PTGI.md#where-trace-time-goes-on-apple-gpus) |
| Where does the time go that a smaller grid does not shrink? | At a 25% grid, 3.9 ms of the 8.4 ms of GI stages is fixed work (composition, refits, reflections) | [Fixed part](PTGI.md#the-part-of-the-frame-the-grid-does-not-shrink) |
| How much lamp sampling goes to hidden lamps? | 89 to 98% of lamp proposals are blocked | Not in the tree |

## Still open

- Bounced light that lingers after a lamp is removed.
- Base M3 and M4 chips, and memory on an 8 GB machine.
- Waving leaves with a moving camera and in rain.
- The saved pipeline file's size after days of play.
- A traced reflection on wet ground, and a sky-wide lightning flash.

## Known faults

Six faults were confirmed by reading the code on 14 December 2026 and fixed the same day. Each fix has a check that fails on the old code.

| Fault | Fix | Measured | Record |
|---|---|---|---|
| A rough reflection whose history was black cut every later sample to black | The cap is at least twice the median of the neighbourhood where that median is four times the history's own cap, and the history starts anew there | 16 frames after a lamp is lit in a dark room: 0.98 to 0.99 of the reference where it was 0. In the game: all there under 0.1 s where it took more than 3 s | [Rough reflections](PTGI_ISOLATION.md#rough-metal-reflections-a-lamp-lit-in-the-dark-bleed-between-tiles-the-grid-map) |
| The rough reflections' pre-blur took neighbours of any roughness on the same plane | Neighbours weighed by how alike their roughness is; mirror and rough never mix | Bleed between tiles from up to 0.205 to 0.0001 or less | The same |
| The rough reflections' map from picture to ray grid assumed a whole-number ratio | The map is exact between the pixels two neighbouring texels sample | A settled reflection's offset 0.395 to 0.099 texel at a 40% grid | The same |
| The light cache's bounce refresh and the settled skip could align | The tile's refresh phase turns back by one every 16 frames | Settled tiles that never refresh: about half to none; trace time 0.999 to 1.001 of before | [Light cache](PTGI_ISOLATION.md#the-light-caches-bounce-refresh-and-daylight-share) |
| The cached bounce light's daylight share divided by the luminance from before its rescale | The share is taken after the rescale | A window room at dusk: 0.680 to 1.000 against the traced path's 1.000 | The same |
| Hold frame rate gave a feature with no measured time its estimate | A stage that is not running is never dropped; a drop counts what goes with it | Balanced with no glass in view: the ray grid steps at once, where the glass mirror was dropped first for nothing | [Hold frame rate](PTGI_ISOLATION.md#hold-frame-rate-absent-stages-and-dependencies) |
| Captures kept ray flags 0 to 31 only | Each frame records all flags of every pass, the switches and the cache's state; the replay follows them | A capture's dispatch matched by the replay: 10 of 10 frames where it was 0 of 10 | [Captures](PTGI_ISOLATION.md#what-a-gi-capture-holds-and-the-replays-measurements-14-december-2026) |

Found on the way and still open:

| Fault | Where | Effect |
|---|---|---|
| Any block edit shortens every rough reflection's history on screen to three frames | `GI_ROUGH_EDIT_FRAMES`, `ptgi_rough_reflections.metal`: one value for the frame, not for the edited region | A held rough floor under a small bright lamp goes from no specks to about 11 a frame while a block far away is edited. Limiting it to the edit's surroundings would leave a lamp put out across the room in the floor for longer |
| A lamp put out keeps about 15% of its rough reflection 16 frames after | The same file | The reflection of a removed light fades over about half a second |
| Hold frame rate judges the frame too soon after its own change, and after arriving | `GiBudget.step`: the next step may come 45 frames after the last, while a ray grid step makes the frame dearer until the history has refilled, and the first seconds in a world are not counted as loading | In the game at Quality it lowers six things in fourteen seconds and ends at a 25% ray grid and 73 fps for a target of 60. [Record](PTGI_ISOLATION.md#hold-frame-rate-absent-stages-and-dependencies) |
| Without stage timings Hold frame rate works from estimates | `GiBudget`: a GPU with no stage timestamps, a failed readout, or a view where the stamps overflow (every mirror at once) | It can still drop a feature that saves less than its estimate. It no longer flips |
| The replay of a capture taken at Quality runs without the built-in materials, the cloud-dimmed sun and the player's feet | `replay.m`: these are not among the switches it takes from a capture, and it has no player | The replayed frames are not the game's: 0 of 96 dispatches matched on a capture from the game. The replay says so for each frame. [Record](PTGI_ISOLATION.md#what-a-gi-capture-holds-and-the-replays-measurements-14-december-2026) |
| The replay's check of a real capture expects identical frames from identical seeds | `replay.m`, `check`: with the light cache on, its sums land in a different order each run | The step fails on any capture taken at Balanced or above unless `GI_LIGHT_CACHE=0` is set for it |
| With the bounce split on, a failed window-sun pass leaves the direct pass on the wrong sun variant | `mcgipixel.m`, the swap to the live sun: the split's passes were built before it | Wrong sunlight through windows, on a failure path of a switch that is off by default |
| A vine drawn within a fifth of a block of a leaf face in the same plane can take the leaf's light | `giFoliageSlid`, `ptgi_pixel.metal` | A thin strip of vine lit as the leaf beside it |

## Notes by roadmap item

These notes stood in the roadmap and are kept as written on the dates they carry. For what a preset turns on today, the [roadmap](PTGI_ROADMAP.md)'s tables are right.

### Item 2: bounce reuse

Bounce reuse is in behind a test switch (remembered bounces, `mcopt.shade.ptgi.try.bounceReuse`). It calms bounce-lit scenes in the fixtures for about a tenth to a quarter more trace time, but it has no mean check with the deep-bounce cache on and has not been tried in a world yet. A second test switch, bounce sample reuse (`mcopt.shade.ptgi.test.bounceReuse`, 4 December 2026), lets each texel choose among the first-bounce samples that it and eight nearby texels of the same surface found in the same frame, with one shadow ray, and keeps nothing between frames. In the fixtures it halves the raw noise of rooms lit through a door or window (also with the game's guided sun), of the lava lake and of open ground, takes a third off the torch hall's, and lowers the filtered image's error by about a third to a half after a reset and a quarter to a third on a held view, with unchanged means (also either side of a partition) and an unchanged response to a closed door or a removed lamp. It does not combine with light paths, surface light paths or the deep-bounce cache yet, its cost is one more pass over the trace grid, about 0.3 ms at 480x300 (1.2 to 1.4 times the fixture scenes' trace; 1.17 times the trace and 1.13 times all of GI in a captured room), which leaves 0.53 to 0.60 of the noise that the same time spent on paths would in the daylit rooms, the lava lake and outdoors. It is on from the Quality preset since 12 December 2026. Reservoirs kept between frames, the usual next step, were measured and left out: their raw frames are far calmer, but the frames stop being independent and the temporal filter, which counts on that, ends up worse (`PTGI_ISOLATION.md`, bit 15).

### Item 3: light memory

The light memory steers only where most light is hidden (below). It has not shipped, and still remembers three lights. Measured against light count (4 to 576 lights, `fasttrace noise`) it lowers no noise where nothing is hidden and costs a fifth to a half more trace time; past three lights, the many-light switch below takes its place for lights in view, and remembered visibility is what it still lacks for lights behind walls.

In the game, the first light memory added small flashes (about ten on screen) at a torch-lit porch at night. It now steers a texel only where most of its light is hidden, which removed them, and `GI_SPECKS=1` in the pixel fixture counts such specks for every test switch.

### Item 4: history and the filter

The steady history limit now applies per texel, in proportion to the share of its light that comes from the sky and sun, so torch-lit rooms no longer fill with specks at dawn and dusk. The filter trial (`mcopt.shade.ptgi.try.filter`), which restarts history a moved light has left stale, no longer restarts settled texels in held views by chance. It is still a test switch. The compute filter's specular channel exists for rough metals only (item 8, below): kernels of its own beside the diffuse filter, which is unchanged; MetalFX still gets constant specular guides. Grain on lamp-lit walls seen close up in small rooms came mostly from the second bounce: in a lantern room it carries about 3% of a wall's light and about 80% of its one-path variance. Paired bounce lights (`mcopt.shade.ptgi.test.pairedBounceLights`, `PTGI_ISOLATION.md`) let the second vertex sample lights as the first does, which cuts that wall's one-path variance about 4.5 times at the same mean; it is on from the Quality preset since 12 December 2026. Rooms lit by glowing blocks (froglights) do not gain from it, and a wider spatial filter for close-up surfaces was measured and set aside: it calmed the remaining noise by about a third but blurred light detail.

### Item 4: light detail

The compute filter blurs light edges and dim light more than its noise needs. Its edge stop works on log2(1 + 16 L) with an absolute floor that is 40% of a moonlit texel's level, and keeps a tolerance of 11.5 standard errors through all three steps. `mcopt.shade.ptgi.test.detail` (`PTGI_ISOLATION.md`, off by default) puts the stop in linear light, in standard errors that each step hands on reduced, and closes it across differences well beyond the error, tested for a tap together with the one opposite it so that a steady slope of light is averaged along rather than stopped at. In the fixture's lamp-lit room the settled blur against a converged reference falls from 2.06% of the mean level to 1.22% and in a moonlit yard from 0.74% to 0.48%, with no added specks, flicker or crawl (`GI_DETAIL_ONLY=1`), for no extra passes or texture reads; testing each tap alone gave 0.71% and 0.46% but 83% and 42% more crawl. Not yet seen in a world. Still open from the same measurements: after a lamp is removed, light kept in the history stays for more than a second (5% of the level; the trace restarts receivers only on the publication frame, against one noisy sample), which needs a change signal such as re-traced samples (temporal gradients) or an emitter edit that stays marked like a geometry edit; in a camera pan the blur is twice the settled one and the switch recovers only an eighth of it; beside a feature one texel wide the pair test stops at half strength, and in the thin-column stress scene a walking camera sees more flicker next to the column than without the switch (0.135 against 0.058 at 96x64); a fourth, wider step for young histories was measured and dropped (a third fewer blotches in the first two frames for nearly three times the blur).

### Item 4: lamp changes

`mcopt.shade.ptgi.test.lightEdits` (`PTGI_ISOLATION.md`, off by default) lets the compute filter answer a lamp placed, removed or switched by the share of each receiver's light it can account for, where the lamp can reach the receiver. In the detail fixture's room the error after a torch is removed falls from 5.9% of the level at frame 1, 5.3% at frame 16 and 4.3% at frame 60 to 4.9%, 3.2% and 2.7%, and after it is placed the curve is that of a history reset (2.6% at frame 16, against 4.1%); a lamp switched once keeps the trace's restart too, so nothing follows later than before; a lamp on a clock leaves receivers it gives under 5% of their light at 168 frames of history instead of 66 and those behind a wall untouched after its first toggle (`GI_LIGHT_EDITS=1`). Not yet seen in a world. Open: a lamp switched once still restarts receivers behind a wall (as before); the frames between the block change and the scene's publication are not touched (50 to 100 ms typically, from a 100 ms gate between publications and one scene job at a time in `ShadeChunkGi`).

### Item 5: trace cost

In progress. On 4 December 2026 the trace got about a third cheaper in captures of real scenes without changing a pixel (`OPTIMIZATION_LOG.md`, "PTGI trace kernel"): the trial switches' state compiles only when a switch is on (24-29%), the glass and water march is one shared copy (2-5%; it was the fast-trace switch, now the only trace), and the per-receiver window-sun donor compiles only for the sun mode that uses it (3-5%). A lantern-lit room at an 864x542 trace grid went from 12.8 to 8.6 ms. Scenes with no glass or water also drop the march (6-11% in such fixture scenes, measured before the window-sun change). Many lights already scale: 4 to 1,024 emitters add about 10% to the trace. Still open: the march, which costs 13-27% of trace time just by being compiled in even where no ray crosses an absorber; the window-guide code, which costs about 0.35 ms by being present; and direct-light sampling, half of the remaining time. Scaling to many lights: `mcopt.shade.ptgi.test.manyLights` (GI_TRY bit 25, fixture mask 2, function constant 53, on from the Quality preset) resamples eight emitter proposals for each direct-light ray. It lowers the noise of direct light from 4 to 576 lights two to three times at the same mean, for 1.1 to 1.4 times the trace time, but the whole image gains at equal trace time only where direct light is most of the noise (rooms of glowing blocks); in torch-lit halls and across a lava lake most of the noise is bounced light, which item 2 addresses ([measurements](OPTIMIZATION_LOG.md#many-lights)). Item 15 still needs that, and a visibility-aware weight for lights behind walls.

### Item 6: reflections

State of item 6 (4 December 2026): a preview behind `mcopt.shade.ptgi.test.reflections`, off by default ([isolation](PTGI_ISOLATION.md#preview-features)). Still water mirrors terrain and sky by a traced ray with light at the hit. Glass (sub-switch `.glass`) mirrors the same way: clear glass blocks and panes through a blend after composition, stained and tinted glass in the translucent pass, with Schlick's Fresnel for n = 1.5. Your own model shows in the mirror (`.player`). The water and glass mirrors are on from the Balanced preset (glass at half resolution below Quality). Bending the view through water and glass is item 14. Not yet: entities in the mirror, distant terrain beyond the traced volume, ripples, and judging it in play.

### Item 7: highlights

Specular highlights from the sun and placed lights are in behind a test switch (`mcopt.shade.ptgi.test.highlights`, [PTGI_HIGHLIGHTS.md](PTGI_HIGHLIGHTS.md)). They match a CPU GGX reference in the fixture, cast none in shadow and repeat exactly in a held view, and they have been seen in a world. On from the Balanced preset. Held lights and pack-provided surfaces under placed lights get none so far.

### Item 8: rough reflections

In behind a preview switch (`mcopt.shade.ptgi.test.roughReflections`, off by default): rough labPBR metals get one GGX visible-normal ray and one light sample per trace texel with a specular history reprojected through the reflected hit's virtual point, a firefly pre-blur and clamp, and a roughness-aware spatial filter. The fixtures check it against a CPU GGX reference at three roughnesses, against the mirror pass at roughness 0, for specks in a held view and for smear under a sliding camera. On from the Quality preset. Not yet tried in a world; entities and moving lights in the reflection, MetalFX's specular guides and rough non-metals are open.

### Item 9: light shafts

Behind a test switch (`mcopt.shade.ptgi.test.shafts`, `PTGI_ISOLATION.md`), the mod's own volumetric light gets traced visibility: the GI module traces the sun's (or moon's) visibility into a volume over the near scene and the volumetric light's march reads it in place of its shadow map there, so fence rails, leaves and small openings shape the author's shafts with his medium, colour and sliders, and nothing is added beside them. In open air it is his picture exactly (`GI_SHAFTS_ONLY=1`); indoors, where his gate on the camera's sky light hid the shafts, his haze now scatters the sun inside the traced volume up to its open-air level (`.indoor`, 0 = his gate). An earlier slice drew a medium of its own, much denser than his, and was replaced. In no preset: the mod's own shafts look the same outdoors for none of the cost. Still open: lamps lighting the air, tinted shafts through stained glass, the canopy-mist mode and the underwater curtains, and the look in play.

### Item 10: built-in materials

The built-in surface table (F0 and roughness for water, ice, glass, polished stones, quartz, glazed terracotta, metal blocks, gems, obsidian and a few others) is written into every traced cell; a labPBR pack's specular maps override it block by block. The highlights read it, and `mcopt.shade.ptgi.test.materials` ("Built-in materials") uses it for reflections and glowing surfaces without a pack: metals keep their colour in the mirror and lit furnaces glow. The materials are on in the Quality and Ultra presets (about 0.35 ms in an ordinary view, 1.09 ms with reflecting blocks filling it; the frame budget drops them first).

### Item 11: light from entities and effects

Where item 11 stands (checked 4 December 2026): moving lights (DynLights) already gave light to burning mobs, blazes, magma cubes, glow squid, light items held, dropped or in item frames, projectiles, lit TNT, rockets and lightning, and placed fire and campfires are ordinary emitters, so the list of sources was nearly complete; explosions and firework bursts had none. What was missing was time: the compute filter kept their light in its history, so a light walking at mob speed trailed by about 40 frames, and a flash lingered after it. `mcopt.shade.ptgi.test.entityLights` (`PTGI_ISOLATION.md`) adds explosions and firework bursts, takes all of these from one table, and keeps the direct light of up to four mobile lights and events a frame out of the history: in the fixtures a walking light is followed within 3 frames and a one-frame flash comes and goes on its frame, with no history shortened. On from the Balanced preset since 12 December 2026. Open: lightning lights only 24 blocks around the bolt (a sky-wide flash needs a sky term kept apart from the history, item 16), events give no bounced light, and the separate channel exists only under the compute filter.

### Item 12: seamless range

Where item 12 stands: `mcopt.shade.ptgi.test.farRange` (on in the Ultra preset) removes the strip of raster lighting where the near scene met the distant terrain and ramps the near trace into the distant one over four blocks. In a corridor fixture across the 64-block line (`GI_FAR_RANGE=1`) the step at the line falls from 34% to 1.4% of the light by day and the pop on a recentre from 53% to 4%. It turns the distant terrain on, which Ultra already does; the band itself is a separate pass in the distant stage. Its GPU cost was not yet measured alone (`GI_FAR_COST=1`). Lamps beyond the line keep raster light, and it has not been tried in a world yet.

### Item 13: translucents

Where item 13 stands (6 December 2026): in behind two test switches, off by default and in no preset, on the page's Water and translucent section. `mcopt.shade.ptgi.test.translucents` ("Lit translucents") gives stained glass, ice, slime, honey, the water's surface and particles traced light from a 32-block light volume that follows the camera: block light, sky light and bounce, darker in shade and tinted by lamps; the direct sun stays the raster's. It costs about 0.2 to 0.4 ms. `mcopt.shade.ptgi.test.leafLight` ("Light through leaves") lets leaves pass part of the light on, tinted by their colour, as much as the Leaf light slider says, for about 1% of the trace. The fixtures check the volume against a CPU torch reference and the light under a canopy within 1%. Not yet: clouds, light tinted by stained glass on what lies behind it, and judging either in play.

### Item 14: refraction and caustics

Where item 14 stands (6 December 2026): in behind two test switches, off by default and in no preset, governed by the author's Refraction and Caustics sliders. `mcopt.shade.ptgi.test.refraction` ("Traced refraction") bends the view through still water from above and from below (Snell's window and total internal reflection), shifts what is seen through clear glass blocks as a slab does, bends the sun at traced vertices and in the raster's shadows under water, and bends rays that leave water; about 0.8 ms with water filling the view. `mcopt.shade.ptgi.test.caustics` ("Traced caustics") makes the author's caustics follow the refracted sun and keep their mean light, at no cost. The fixtures check the bent view against Snell's law and the caustics' mean at every depth. Not yet: panes and flowing water (unchanged), and judging both in play.

### Item 16: weather and time of day

Item 16 so far: the moon was already the traced directional light at night (the tracer takes the raster's light, which `ShadeSky` hands from the sun to the moon at dusk), so moonlight bounces, passes windows and casts traced shadows with its phase and tint, and rain and thunder dim it at the game's rate. The pixel fixture now replays the game's own dusk, dawn and storm inputs through the filter (no history restart, lamp-lit texels keep their history, the light followed within 4% or 8 frames), checks the moon through an opening at a full and a new moon, and finds that the moon adds no specks at night. Wet reflective ground and lightning flashes belong to items 7 and 11. In rain today the author's wet layer stays whole under path tracing: the trace receives his darkened wet albedo, his film's dimming of the diffuse light (1 - F k) scales the traced light as it scales his, and his film and puddle reflections (last frame's finished image, so traced light shows in them, else his sky) and the sun's glint are kept on top, never replaced, so nothing is counted twice or lost; the rough-reflection pass does not know a surface is wet. Tracing the wet reflection needs two things the raster does not hand over yet: the pixel's wetness beside its diffuse guide (the guide is one half value, and the rough-metal code would take the diffuse guide's place and lose the ground's traced light) and his reflection term, so that a missed ray keeps his sky. A floor of rough reflectors filling the view costs 2.4 ms in the rough passes at the game's trace grid (`GI_ROUGH_COST=1`, 864x542), so Quality could afford puddles, not all wet ground. A lightning flash is the author's light on top of the frame, never part of the traced sky or sun, and a bolt is a brief event under the entity-lights switch, so neither restarts history.

### Item 19: reference image

A reference image is in behind a test switch (`mcopt.shade.ptgi.test.reference`, `PTGI_ISOLATION.md`): on a still view it averages the raw traced light of every frame at full ray resolution, and `replay ... reference` writes a converged picture of a real capture. Not yet tried in a world.

### Item 20: the model registry's limit

A known limit under item 20, not yet a problem: the baked-model registry that the real-models switch fills (`ShadeGiArchitecture`, `LIMIT`) addresses 65536 faces, 16 bits' worth. Every vanilla model in view at once takes roughly two thirds of that, so vanilla fits; a large mod pack, a resource pack with heavy models, or tinted models met in many biomes (baked once per tint colour) may not. When it fills, the game logs one line and further models keep their outline boxes, so nothing breaks, but those blocks lose their real geometry. The remedy, when it is needed, is 20-bit addressing (about a million faces): a wider start index per traced cell, a table that grows on demand instead of being allocated whole, and an upload of what changed instead of the whole table. Lookups are by index, so the wider table costs nothing per ray. Nothing is implemented; measure a real mod pack first.

### Outside the list

Banners keep their dyed colours under path-traced lighting, and `mcopt.test.screenshot.after=<seconds>` (with `-Dmcopt.shade.ptgi.dev=true`) saves the finished frame to PNG without anyone at the screen, so unattended test runs can be judged by eye.
