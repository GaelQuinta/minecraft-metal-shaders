# Shader compiles and Metal's cache (issue #219)

Metal keeps every compiled library and pipeline on disk, per app. With that cache empty (the first launch, a mod update that
changes the MSL, a macOS update) whatever nobody built beforehand is built by the frame that first draws with it, and the
game stands still for it. `ShadeCompile` builds things ahead on a pool; this note is about what it left out until 2.0.3.

## What was missing

Own terrain and its shaded stages were only built from the first world frame on, and their pipelines from frame 30, for the
layouts met by then. Everything before that was built in the draw (`mcown.m` ownPipeline). M1 Max, macOS 26.5.2, 1708x960,
Ultra, an ocean world, cache empty, render thread:

| | ms |
|---|---|
| own's library and compute pipelines (`OwnTerrain.<init>`) and the first opaque frame | 4312, 4680, 4217 |
| the next frame (the opaque pipelines of a second variant, clouds, shadows) | 1069, 1160, 1125 |
| the water's colour pipeline, lean part (kind 0xc0003), first drawn | 1559, 1615, 1555 |
| the water's colour pipeline, rich part (kind 0x40003), first drawn, about 1.6 s later | 1629, 1668, 1638 |

The two water pipelines are the same variant: each half of the draw compiles its own specialization of the whole water.

## What is done now (`mcopt.shade.compile.terrain`, default true)

- `OwnTerrain.warmUp`: the native part is built on the pool from the game's start; the world takes it over. With it the
  compute kernels a frame made when it first used them (`mco_kernels_warm`: the classified cull, the fast unit test, the
  grouped finishes, the animation's copy); the unit test only runs at full resolution, so with Distant Horizons.
- `ShadeTerrain.warmUp`: the layouts a world draws with follow from the session's flags and the GPU's cores
  (`OwnTerrain.worldKinds`: eight on a large GPU, more where phase A2 draws from the exact table), so each stage variant's
  library is followed at once by its pipelines. A new draw kind has to be added there and pass `mco_shade_seen_import`. All of
  it waits until the game's own shaders are in (`ShadeCompile.afterLoad`).
- The clear day's three variants and the two full stages (lean 0) go first. Until another variant is ready the full stage
  stands in for it (`readyOrFull`: the lean variants only leave out code that cannot run), so rain, a torch or the Nether
  soon after joining waits for nothing. While even the full stage's pipelines are pending its library alone is used: a world's
  first frame has a tag of its own (22, no dimension yet) and once built that variant's library itself, 0.6 s.
- The ambient occlusion's and the bounced light's passes joined the warm-up (623 ms in their first frame before).

Sum of the frames over 100 ms from the opening of the world to the end of a 24 s dive with rain, cache empty (each number one
run; about 0.5 s of each is the game's own load of the world's data, on or off):

| | key off | key on |
|---|---|---|
| Ultra | 9.4, 10.1, 10.2, 12.6, 14.8 s | 1.2, 1.3 s; with one or two `nextDrawable` pauses of 1.0 (below) 2.3, 2.3, 2.4, 2.4, 2.6, 3.1 s |
| Balanced with AO and bounced light | 7.6 s | 1.2, 1.2 s |
| the same with Distant Horizons 3.4.1 | 9.7 s | 2.2, 2.5 s; with a pause 3.3 s |
| Ultra, 3 compile threads | not run | 1.8 s |
| Fantasy profile | not run | 0.9 s |

The two highest runs without the key were made on another evening than the other three. With Distant Horizons 1.8 to 2.0 s
are one frame that waits for Distant Horizons' own pipelines, which the game's pipeline cache compiles when its renderer first
draws (`PipelineCache.get`); the game's closing is left out of that row.

With the cache warm: 0.9 s on. The resource load takes the same 4 to 5 s.

## Tried and reverted

- Every variant on the pool from the game's start: the resource load went from 4 s to 27 (Metal runs ten compiles at once and
  the game's own waited).
- After the load, ten at a time at the pool's QoS: the opening world's data load went from 0.6 s to 9.3 (its workers had no cores).
- Ten at a time at QoS utility: the render thread's own compiles waited for a slot (a 4.2 s frame). Hence a third of the
  threads, at utility.

## Not explained by compiles

- A frame of 1.0 s in `nextDrawable` now and then, also with the cache warm, with the key off and before this change. On some
  evenings in most runs, on others in none.
- One frame of 1371 ms in `extract` while diving, once in five runs without the change; no Java or native samples in it.
- A material pack's variants (PBR_MATERIALS) are still built by the frame that needs them.

## Measuring it again

An empty cache without touching the game's: a copy of the Java runtime with another bundle id of the same length in `bin/java`,
signed again ad hoc, has a cache of its own (`$(getconf DARWIN_USER_CACHE_DIR)<id>`). Same jar, key on and off.
`-Dmcopt.shade.terrain.log=true` prints each stage as it is built. The path-traced variants were not run (no M3 or later here).
Two of about 320 lab starts hung while the game was still loading, before any stage variant had started, with the Java flight
recorder on; the last 257 of them did not, and the cause is not known. The same loop was not run without the change.
