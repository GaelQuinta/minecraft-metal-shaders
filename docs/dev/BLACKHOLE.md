# Black hole (mcopt.shade.blackHole)

An opt-in Schwarzschild black hole among the stars, with a thin accretion disk and the light it bends: the shadow, the
far side of the disk lensed over the top and under the bottom, the photon rings, and the stars and the Milky Way pulled
into an Einstein ring. Night only, like the stars. **Off by default** (Night sky page: *Black hole* Off / Small / Large,
*Disk brightness*).

## Where it lives

- `shade_m2.metal`, between `// ---- (black hole)` and `// ---- end black hole`: `shadeBlackHole` (the trace),
  `shadeBhDisk` (the disk's light), `shadeBhWeak` (the weak-field bend), `shadeBhNoise`.
- `shadeSkyRadiance2` calls it where the stars and the Milky Way are looked up: it bends the star-space direction they are
  looked up along, multiplies what lies behind by its transmittance (0 in the shadow) and adds the disk. Everything in front
  (the atmosphere, the moon, clouds, the rainbow) is drawn as before. Water and glass that reflect the sky through
  `shadeSkyRadiance2` reflect it too.
- Settings: `ShadeLook.lookEm.z` = the shadow's angular radius in radians (`ShadeLook.blackHoleRadius`: Small 2°, Large
  4°; 0 = off), `lookEm.w` = `mcopt.shade.user.blackHoleDisk` (1 = as tuned, 0..4). Both lanes were written 0 before, so
  the struct's layout is unchanged.
- The hole sits at a fixed point of star space, `SHADE_BH_DIR`, 50° from the moon (which always stands at -x there): it
  wheels with the stars and stands about 40° up at midnight.

## The model

Schwarzschild radius 1. The eye is at D = (3√3/2) / tan(shadow radius): D = 74.4 for Small, 37.2 for Large.

- **Strong field** (impact parameter b < 12.5): the null geodesic in Cartesian form, x'' = −3/2 h² x / r⁵ (h = |x × v|,
  exact for the orbit's shape), leapfrog with dt = 0.1 r (0.015 to 2.5), at most 240 steps. Each crossing of the disk's
  plane between r = 3 (innermost stable orbit) and 11 adds the disk's light, front to back. Through the horizon (r < 1.02)
  or out of steps (circling the photon sphere): dark. On the way out past r = 25 the rest of the bend is closed form.
- **Weak field** (b ≥ 12.5, or the hole behind the eye): 2/b + (15π/16)/b² + (16/3)/b³ for the whole path. Along this
  equation the share of the bend still to come, from a point where the ray makes cos c with the outward radius, is
  (1 − c(3 − c²)/2)/2. It is *not* Newtonian gravity's (1 − c)/2: with (1 − c) the seam was off by 13′ to 31′. It fades
  out between 53° and 70° from the hole, so the rest of the sky costs one compare.
- **Disk**: a thin-disk temperature profile T ∝ r^−3/4 (1 − 0.92 √(3/r))^1/4 (softened at the inner edge so it stays
  bright there). Keplerian speed √(0.5/(r − 1)) with its Doppler factor toward the eye and the gravitational redshift
  √(1 − 1/r). Brightness ∝ T^2.5 × mix(1, g³, 0.7) (beaming toned down, as in the film renders), colour from a
  red → orange → warm white → blue-white ramp on T·g. Streaks: two octaves of value noise in (angle, log r) that orbit
  at the local angular speed (differential rotation). Its normal leans toward the sky's pole, rolled 14° and tipped 4° away
  from the eye: nearly edge-on, so the far side's image arches over the shadow.

## Measured

`tools/shade/blackhole/run.sh` runs the real functions (cut out of `shade_m2.metal`) over a test star field. It is not
the game's sky.

- **Seam** (traced vs closed form at b = 12.5..14, against an exact trace with dt = 0.004 r): under 2′ for both sizes,
  under a pixel at 1440p. Before the closed form was corrected, it was 13′ to 31′ (4 to 10 px).
- **Cost**, Apple M5, 3024×1964, 70° vertical field of view, the hole centred, test background off, median of 9:
  baseline 0.094 ms, Small 0.56 ms, Large 2.10 ms. That's an upper bound for the sky pass: it runs at the render scale's
  size, and only pixels within ~20° (Large) or ~10° (Small) of the hole trace. Off-screen, the hole costs the one compare.
- **Not measured in the game**: the brightness against the game's exposure and bloom. `Disk brightness` is there for that.

## Known limits

- The disk's streaks orbit on the sky's clock (`clock2.x`), which wraps every 65536 s (~18 h of play). At the wrap the
  streaks jump once, as the aurora's did before FT2.8. Their speed varies with radius, so there's no wrap-safe period.
- The moon isn't lensed (it's drawn in front). The hole stays 50° from it, so they never meet.
- Fixed in star space: every night it rises in the same place.
