# Gameplay screen effects (ShadeFx, fx.metal)

All off by default; set on the menu page *Gameplay effects* or with `mcopt.shade.fx.*` (0..2): `hurt`, `lowHealth`,
`ripples`, `droplets`, `fire`, `poison`, `wither`, plus `droplets.sag` (boolean, default off), `droplets.rain` (boolean, default on), `droplets.shine` (boolean, default on), `lowHealth.hearts` (1..8, default 3). All read live.

## Where it runs
One pass in pre-exposed linear HDR after TAAU / motion blur / DoF, before the post filters and bloom. Its output never
enters the TAA history. The hand and HUD are drawn later, so they are not affected. No pass is encoded while there is
nothing to show; with every setting at 0 the texture is released. With shaders off `beforeHand` never reaches it.

## Behaviour
- Hurt: 0.5 s red wash, weighted to the edges; restarts when `hurtTime` goes up.
- Low health: desaturation that spares reds, edge veins on a double-thump heartbeat that speeds up.
- Poison / wither: green or black veins; strength from the level and the missing health. The damage flash takes their colour.
- Ripples: a ragged train of waves from the screen centre, then a sway that settles (2.2 s), on going under, only after 0.35 s dry (no restarts while bobbing).
- Droplets: after surfacing (only after 0.25 s under), a film that tears away within 0.8 s, then small still drops and a few big ones, some of which run. In rain on the camera (`Level.isRainingAt`, so not under a roof or in snow; `droplets.rain`, default on) drops keep landing, about 9/s at full rain and 24/s in a thunderstorm on 16:9, and run more readily and sooner than after a dive. `droplets.shine` (default on) off drops the specular dot and the dark rim, leaving only the lens bend.
- Droplet simulation (`ShadeDroplets`, CPU, at most 96 drops and 16 trails): running drops leave a trail with an occasional bulge (no outline of its own), which beads up into a drop and dries as the trail does; drops that touch merge over a few frames, keeping their combined area; one that grows heavy lets go. fx.metal draws them as one smooth union, through a 12x8 grid of bit masks; the data follows the parameters in buffer 0 (under 4 KB).
- Fire: rising shimmer at the bottom and sides, off under water.

## Orientation
The world image is stored bottom row first (seen in game: drips ran upwards). fx.metal flips y once, at the top.

## Sources
Original MSL. Eclipse Shader (all rights reserved, Chocapic13) was a reference for which effects to have only.

## Not measured yet
The droplet simulation and rain drops: not built with Gradle, not compiled as MSL, not seen in game, no GPU timing.
Written without a Mac or a JDK 25: not built, `validate.sh` not run, not seen in game, no GPU timing.
