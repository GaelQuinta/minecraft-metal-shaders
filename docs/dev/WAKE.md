# The player's wake

Water that reacts to the player (roadmap item 10 in `docs/research/packs/comparison-2026-12.md`; Eclipse has a similar
effect, which was the reference for the idea, never a source of code). Part of the water module (`WATER.md`).

What it looks like: wading, swimming or sailing a boat on a water surface stirs ripples that travel outward slowly and
linger for seconds, so a moving player leaves a trail that curves where they turned. Entering or leaving the surface (a
jump in, climbing out, a dive) adds a splash: one bigger dent that rebounds into rings. A boat's wake is a little bigger
than a player's.

**Player wake** is off by default. With the option off, strength or waves at zero, or the simulation idle,
the translucent stage omits the wake, including texture 44 and the final 16 bytes of water parameters.
Java uses bit 15 of the fragment variant. The native key uses bit 16 for the wake and 17 for star reflections.
Only the opted-in variants are prewarmed. Once enabled, the simulation runs at 60 Hz while the player is
on water and for up to 14 seconds afterward. Disabling the option retires its textures after four frames.

## How it works, in the order a frame runs it

1. **`WaterFrame.update`** (once per frame, has the game types) finds where the player is, or the vehicle they ride, with the
   partial tick; asks `onSurface` (the fluid block at the feet or the one below is water with none above it, and the position
   is within 1.2 blocks under to 0.6 over its top: wading, swimming at the top, a boat; not diving, not on land) and checks for an
   `AbstractBoat`, including rafts and chest boats. It calls
   `WaterWake.update(...)`. Only the camera entity being the player counts (no wake in a spectator's view of someone else).
2. **`WaterWake.update`** (no game types: the offline checks load this class) decides everything else for the frame:
   - the settings: `wakeOn` and `wake` (strength; 0 = off), `wakeSize`, `wakeSpeed`, `wakeLife`, `splash`, all read live;
   - the speed: horizontal distance over real time, smoothed (a 10 Hz low-pass), so a stutter in the tick position doesn't stir;
   - the **splash**: `onSurface` changed since last frame and the 0.4 s cooldown has passed. Its size grows with the vertical
     speed (0.5x to 1.5x), so a jump from height hits harder than stepping in;
   - the **stirring**: the disc for this frame's steps, from the speed (below);
   - **idle**: 14 s without stirring or splashing and the sim stops (`running = false`); the next start begins from calm water;
   - the **grid**: its centre is the eye's texel (1/8 block each), so it is always aligned to whole texels. If the centre moved,
     the whole-texel shift is recorded for the pass; a jump over 128 texels (a teleport) restarts from calm water instead;
   - the params for the water: strength, 1/64, and the eye's position from the grid's corner (in blocks, small numbers: no
     precision problem far from the origin). `ShadeWater.frame` writes them into `ShadeWaterParams.wake` (176..191).
3. **`WaterWake.simulate`** (from `ShadeFrameUpdater`, right after the wave bake) runs the steps: a time accumulator gives
   0 to 3 steps of 1/60 s. With 0 steps a *shift-only* pass runs only if the grid moves or resets. Each pass is a full-screen draw into the other texture of a ping-pong pair (`shade_water_wake_fs`);
   the shift goes in the first, the splash in the first real step. The result texture is handed to the native side
   (`mc_water_set_wake`), which binds it at **texture(44)** for the water's draws.
4. **`terrain_own.metal`**, for a water top face: `shadeWaterWakeIn` samples texture(44) and puts the result in
   `ShadeWaterIn.wake`; **`shadeWaterNormal`** adds it to the baked waves' slope and height, before the normal is built.
   Reflections, refraction, foam and the rest see the stirred normal like any other.

## The simulation

State per texel (RGBA16F): `r` pressure *p* (the water's height, in made-up units), `g` its velocity *v*, `ba` the gradient of
*p* per texel (x, z) so the water's fragments read the slope without differencing. One step, with *d* the time step and the four
neighbours of the texel (read from the previous state, shifted by the grid's movement):

```
v += d * (pl + pr + pu + pd - 4p) * 0.25     the wave equation: the pressure pulls toward its neighbours' average
p += d * v                                    the pressure follows its velocity
v -= SPRING * d * p                           a weak spring toward 0: waves, not a sound that never dies
v *= 1 - V_DAMP * d                           friction on the velocity
p *= P_DAMP * edge,  v *= edge                friction on the pressure, and calm toward the grid's edge
p += stirring disc + splash dent              what the player adds this step
gradient = ((pr - pl) / 2, (pu - pd) / 2)     from the previous state (one step late, invisible)
```

- Waves travel `d / 2` texels a step: at the default `d = 0.3`, 0.15 texel x 60 = 9 texels/s = **1.125 blocks/s**. A walking
  player (2 to 4 blocks/s) outruns the ripples, which is why the trail stays where it was laid instead of sticking to them.
  The step is stable below `d = 1.4` (the menu stops at twice the default).
- `P_DAMP = 1 - 0.003 / life` per step: a pressure bump halves in about 3.8 s at 100 %, though the ring also spreads and thins,
  so what you see fades in several seconds. `V_DAMP = 0.001 / life`; `SPRING = 0.0004`.
- `edge` is 1 inside a radius of a quarter of the grid and falls to 0 at 0.49 of it, so ripples die before the border and the
  grid can scroll over still water.
- Outside the previous grid (after a shift) or after a restart the previous state counts as 0.

### The grid scrolls without resampling

The grid is snapped to whole texels around the eye. When the eye crosses a texel boundary, the next pass reads each texel of its
previous state from `own position + shift` (the shift being the whole texels moved), an exact copy, not an interpolation, so
scrolling never blurs the ripples. The water's shader finds a point at `(world - corner) / 64` blocks, where the corner is
that of the *current* grid, computed on the CPU in doubles and sent as the eye's offset from it.

### Stirring

While `onSurface`, a disc of pressure each step at the player's position: smoothstep falloff from 0.7 to 1 of its radius.

- `s = 1 - exp(-speed / 2.2)`: close to full at a walk (wading is 2 to 4 blocks/s, so the first version, tuned for sprinting
  at 6, was barely visible).
- radius = `(0.35 + 0.2 s)` blocks, pressure = `0.005 + 0.085 s^2` per step (times the *Wake size* setting for the radius).
  The square keeps a crawl from piling the disc up on itself: a slow-moving disc deposits many steps' pressure on the same
  texels. Measured: the peak slope is ~0.2 from 1 block/s up to sprinting and ~0.02 at half a block/s.

### Splash

`onSurface` changing either way (entering, leaving, diving, climbing out) puts one dent of **-1.5** pressure and 1 block of radius
(times *Wake size* and *Splash*, and times 0.5 to 1.5 by the vertical speed). A dent rebounds into outgoing rings. The same
step's stirring is added as usual. A 0.4 s cooldown keeps bobbing at the surface from repeating it. The splash waits for the
first real (non-shift-only) step of a frame.

### Boats

A boat or raft the player rides: the stirring's disc is **1.3x wider and 1.25x harder**, the splash 1.3x wider and 1.125x
harder: "a little bigger", about 35 % more slope than a player at a walk. Other vehicles (horses, minecarts) count as the player.
The wake is stirred at the boat's position, so it is under the boat, not behind it. Boats nobody rides, and other players' boats,
stir nothing: the grid has one stirrer.

### Reading it (`shadeWaterWakeIn`)

`q = (point from the eye + the eye from the grid's corner) / 64`. Fades:
- to 0 over the outer 1/12 of the grid on each side;
- to 0 for pixels coarser than ~2 texels (`footprint` 0.12 to 0.35 blocks): the texture has no mips, and a far pixel would only alias.

Then `slope = gradient x SHADE_WATER_WAKE_SLOPE (0.1) x 8` (1/texel size) and `height = p x SHADE_WATER_WAKE_H (0.02)`
blocks. The slope's gain is artistic: at the true ratio the wake would be a tenth of what the baked ripples show and invisible.
Only top faces (`n.y > 0.5`) and only on the baked-wave path (`SHADE_WAVE_BAKE`).

## Settings

All live, in Water > Wake. `mcopt.shade.water.wakeCode` (true, a startup flag) compiles the code in; it needs the wave bake.

| Key | Default | Range | What it does |
|---|---|---|---|
| `mcopt.shade.water.wakeOn` | false | on/off | The opt-in. Off: nothing runs. |
| `mcopt.shade.water.wake` | 1 | 0 to 3 | Strength: scales what the shader adds. 0 = off. Also off when *Waves* is 0. |
| `mcopt.shade.water.wakeSize` | 1 | 0.25 to 3 | The stirring disc's and the splash's radius. |
| `mcopt.shade.water.wakeSpeed` | 1 | 0.25 to 2 | The time step: how fast ripples travel (1.125 blocks/s at 1). |
| `mcopt.shade.water.wakeLife` | 1 | 0.25 to 3 | Divides the damping: how long ripples last. |
| `mcopt.shade.water.splash` | 1 | 0 to 3 | The splash's pressure; 0 = none. |

## Files

| What | Where |
|---|---|
| The step, the sampling, the normal's hook | `water.metal`: `shade_water_wake_fs`, `ShadeWakeStep`, `shadeWaterWakeIn`, `ShadeWaterIn.wake`, `shadeWaterNormal` |
| Binding the texture | `terrain_own.metal` (`waterWake` at texture(44)), `mcwater.m` (`mc_water_set_wake`, the dummy), `WaterNative.setWake` |
| Params (`wake` float4 at 176, 192 B in all) | `ShadeWaterParams` in `water.metal`, `WaterParams` in `mcwater.m`, `ShadeWater.PARAMS` / `frame` |
| Decisions, grid, passes | `WaterWake.java` (no game types) |
| The player, the water test, the boat test | `WaterFrame.wake`, `onSurface`, `AbstractBoat` |
| The pass call | `ShadeFrameUpdater`, right after `ShadeWater.bake` |
| Menu and translations | `ShadeOptions` (Water page), `lang/zh_cn.json`, `lang/zh_tw.json` |
| The replica | `tools/shade/wake/replica.py` |

## Measured (the replica: `python3 tools/shade/wake/replica.py`)

The step in numpy with the shipped constants: stable; peak slope at the shader's gain, by speed (blocks/s):

| Speed | 0 | 0.5 | 1 | 2 | 3 | 4.3 | 5.6 |
|---|---|---|---|---|---|---|---|
| Player | 0.002 | 0.019 | 0.226 | 0.207 | 0.201 | 0.204 | 0.194 |
| Boat | 0.003 | 0.020 | 0.266 | 0.289 | 0.275 | 0.282 | 0.275 |

A boat at 8 blocks/s: 0.238. A splash, peak slope at 1, 2, 3, 5, 8 and 12 s: player 0.311, 0.175, 0.113, 0.063, 0.030, 0.020;
boat 0.361, 0.215, 0.129, 0.068, 0.042, 0.022. The ripples' front is at ~0.66 blocks/s.

**Not measured: the picture, the GPU time, half-precision rounding.** To do in game (`bench/HARNESS.md` for how to launch):
1. The look: `SHADE_WATER_WAKE_SLOPE`, `_H`, and the amplitudes in `WaterWake.update`, with a player wading, a boat, a jump in.
2. The cost with the wake on, wading, against off: GPU ms on a named machine, medians of three or more.
3. That `onSurface` holds in rivers (flowing water's height), waterlogged blocks and a boat at rest.

## Known limits

- Only top faces seen from above; not from underwater, and not the underwater bottom (caustics, foam, refraction see the normal
  only).
- One stirrer: the player or their vehicle. Other entities and other players' boats stir nothing.
- The ripples live in a 64-block square around the eye and are calm past about 16 blocks from it.
- Flowing water: the ripples don't drift with the current.

## If it looks wrong

| It looks | Change |
|---|---|
| A stick that follows the player | `wakeSpeed` down (the ripples must be slower than the player), `wakeLife` up |
| Too faint, or too strong, when walking | `wake` (live), or the stirring's pressure in `WaterWake.update` |
| Too noisy at the standing player's feet | the constant 0.005 in the stirring's pressure |
| A splash too weak or too long | `splash`, `P_DAMP` (`wakeLife`) |
| Blocky or shimmering ripples far away | the footprint fade in `shadeWaterWakeIn` |
