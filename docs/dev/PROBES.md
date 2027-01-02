# Light probes without hardware ray tracing (issue #200)

Nothing of this is in the mod. It is the first step the issue agreed on: numbers from a bench that runs without the game,
`tools/shade/probebench/run.sh`, before any code in the mod. The idea under test: a grid of probes around the camera, each
gathering the light that reaches it along rays walked in software through a bitmap of the blocks, for Macs that cannot
run the path-traced GI (M1, M2).

## What the bench does

- The blocks: one bit a block for 128³ blocks, laid out as `mcopt.metal.shade.light.Occupancy` lays out its own, so the
  walk's memory pattern is the mod's. The bench fills it itself: hills over caves with tree trunks for the timings, a room
  on flat ground for the leaks. No world file is read.
- A ray: a 3D DDA through the bitmap (`pb_trace`). Where it leaves the blocks it takes the sky's light; where it hits, the
  sun's on that face times the block's colour, with a second walk toward the sun to know whether the face is lit.
- A probe: its rays folded into an ambient cube, the light arriving from each of the six axis directions (`pb_gather`).
- The bench checks itself: the GPU's walk against the same walk in C, a closed room that must get no light, open ground
  that must get the whole sky's.

## Ray cost

Apple M1 Max (24 GPU cores), nothing else on the GPU, medians of 21 passes, the rows alternated and sent back to back so
the GPU never idles between them; two more runs gave every number again within 0.02 ms. "Cells" is the mean number of
cells a ray walks, the sun's walk included: the number to scale by for other blocks.

Hills, probes around a point 2 blocks above the ground (60 % of them in the open, the others inside blocks and skipped):

| Rays sent | Probes | Reach | Colour + sun walk | Cells | Colour only | Walk alone |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 262,144 | 16³, 4 apart, 64 rays | 16 | 0.28 ms | 29 | | |
| | | 32 | 0.47 ms | 52 | 0.29 ms | 0.29 ms |
| | | 64 | 0.68 ms | 74 | | |
| 524,288 | 16³, 4 apart, 128 rays | 16 | 0.47 ms | 29 | | |
| | | 32 | 0.78 ms | 52 | 0.51 ms | 0.51 ms |
| | | 64 | 1.14 ms | 74 | | |
| 1,048,576 | 32³, 2 apart, 32 rays | 16 | 1.19 ms | 30 | | |
| | | 32 | 2.09 ms | 52 | 1.05 ms | 1.05 ms |
| | | 64 | 2.98 ms | 74 | | |

Caves under the same hills (a grid wholly underground, 24 % of its probes in the open): 1,048,576 rays of reach 32 take
0.48 ms with 14 cells a ray, 524,288 take 0.22 ms, 262,144 take 0.14 ms.

- Folding the rays into the probes costs 0.03 to 0.08 ms.
- Reading the hit block's colour costs nothing that shows (1.052 against 1.051 ms for a million rays).
- The walk toward the sun is the dear part: it doubles a ray over the hills (1.05 to 2.09 ms). A real version would read
  the sun's shadow map there instead, where the hit is inside it; that is not timed here.
- With the sun's walk the cost does not follow the ray count alone: 1.8, 1.5 and 2.0 ns a ray for the three grids at reach
  32, at the same 52 cells. The grids differ in rays a probe (64, 128, 32); why that matters was not looked into. Without
  the sun's walk the three are at 1.0 to 1.1 ns a ray.
- A base M1 has 8 GPU cores against this Mac's 24. Nobody has run the bench on one: three times these numbers is a guess
  from the core count, not a measurement.

## Memory

| What | For | Size |
| --- | --- | ---: |
| The blocks' bitmap | 128³ blocks | 256 KB (the mod has it already) |
| A colour a block, 5:6:5 bits | 128³ blocks | 4 MB |
| A probe's six sides, 16-bit floats | 4,096 probes | 192 KB |
| | 32,768 probes | 1.5 MB |

What keeping the colours up to date costs on the CPU (a block's colour has to come from its texture, and a section has to
be rewritten when a block changes) is not measured: the bench makes its colours up.

## How close the probes must be

A room of 7 × 5 × 7 blocks inside, walls and roof one block thick, on open ground, the sun three times as strong as the
sky. Each inner face reads the 8 probes around the middle of the open block in front of it. The number is the distance
between what it reads and what really reaches it (a probe of 4,096 rays on the face itself), in % of the open sky's light,
mean / worst face, over every place the grid can sit against the room. Probes stand at the middle of blocks.

| Room | Probes | All 8 | Those not inside a block | + weighted by facing | + only those the face sees |
| --- | --- | ---: | ---: | ---: | ---: |
| closed (nothing reaches it) | 4 apart | 16.3 / 91.0 | 22.2 / 112.1 | 15.5 / 99.8 | 0.0 / 0.0 |
| | 2 apart | 0.0 / 0.0 | 0.0 / 0.0 | 0.0 / 0.0 | 0.0 / 0.0 |
| | 1 apart | 0.0 / 0.0 | 0.0 / 0.0 | 0.0 / 0.0 | 0.0 / 0.0 |
| a door gap (0.2 % reaches it) | 4 apart | 16.5 / 91.0 | 22.5 / 112.1 | 15.8 / 99.9 | 0.3 / 21.6 |
| | 2 apart | 0.2 / 6.4 | 0.2 / 7.7 | 0.2 / 7.7 | 0.2 / 7.7 |
| | 1 apart | 0.2 / 1.5 | 0.2 / 1.5 | 0.2 / 1.5 | 0.2 / 1.5 |
| no roof (48.2 % reaches it) | 4 apart | 19.5 / 75.3 | 19.1 / 65.5 | 17.3 / 65.6 | 15.1 / 64.7 |
| | 2 apart | 14.6 / 68.7 | 6.5 / 42.2 | 6.4 / 42.2 | 6.3 / 42.2 |
| | 1 apart | 2.3 / 13.1 | 2.3 / 13.1 | 2.3 / 13.1 | 2.3 / 13.1 |

- **4 blocks apart leaks.** A closed room reads a sixth of the open sky's light on average and 91 % of it on its worst
  face. Leaving out the probes that stand inside blocks makes it worse (the dark ones no longer dilute the
  lit ones), and the facing weight of Majercik et al. 2019 barely helps against a wall this thin (15.5 %). Only asking each probe
  whether the face sees it stops the leak.
- **2 blocks apart does not leak through a full block.** With the probes at block middles and the face reading in front of
  itself, the probes on either side of that point are at most one block away: in the room or inside the wall, never
  beyond it. The bench reads at the middle of faces only; and slabs, stairs, panes and leaves count as open in the mod's
  bitmap, so light would pass them whatever the spacing.
- **Asking "does the face see this probe" is too dear to do for every pixel.** A million such walks take 0.45 ms (probes 4
  apart, 4.6 cells each) or 0.29 ms (2 apart). A 1920 × 1080 frame has 2.07 million pixels and 8 probes each: about 7 ms
  for probes 4 apart, by that arithmetic (not timed as such). So a grid 4 apart would need its visibility stored with the
  probes, as DDGI does with depth moments, which this bench does not try.
- **The lit room is where the spacing costs.** Even with no leak, probes 2 apart are 6 % of the sky's light off on average
  and 42 % on the worst face of a room the sun shines into; 1 apart, 2 % and 13 %. That is the blur of a sunlit patch's
  bounce, not a leak.

## Reading

- The rays are affordable on an M1 Max: a cube of 64 blocks with probes 2 apart is 32,768 probes, and a million rays a
  frame is 32 rays for each at about 2.1 ms over hills, 0.5 ms in caves. Spread over 8 frames it is a quarter of a
  millisecond a frame here, by that arithmetic.
- The two spacings trade differently: 4 apart is 8 times fewer probes but needs stored visibility; 2 apart needs none
  against full blocks and costs 8 times the probes. A dense grid near the camera only, as suggested on the issue, fits
  the second.
- Not answered here: the base M1, the CPU's share (the colours), light sources' own light (the mod's `ColorLights` has
  them), the look.
