#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0 (http://www.apache.org/licenses/LICENSE-2.0).
"""
A numpy replica of the player's wake simulation (shade_water_wake_fs in water.metal, driven by WaterWake.java).

Run: python3 tools/shade/wake/replica.py          (needs numpy; a few seconds; no game, no GPU)

It proves: the step is stable with the shipped constants, and what slopes the stirring and the splash give at the shader's
gain (SHADE_WATER_WAKE_SLOPE): the numbers docs/dev/WAKE.md quotes, how fast the ripples travel and how long they last.
It says nothing about: the picture, the GPU's cost, half-precision rounding (RGBA16F), or the game's own movement speeds.

KEEP IN SYNC BY HAND with WaterWake.java (DELTA, SPRING, BOAT_*, the stirring's curve, pDamp/vDamp) and water.metal (the step,
SHADE_WATER_WAKE_SLOPE). If one changes and this doesn't, its table describes a wake the game doesn't have.
"""
import numpy as np

N, EXTENT = 512, 64.0                 # WaterWake.SIZE, EXTENT
T = EXTENT / N                        # a texel, in blocks (1/8)
DELTA, SPRING = 0.3, 0.0004           # WaterWake.DELTA (at "Ripple speed" 100 %), SPRING
P_DAMP, V_DAMP = 1 - 0.003, 0.001     # at "Ripple duration" 100 %
BOAT_SIZE, BOAT_PUSH = 1.3, 1.25
GAIN = 0.1                            # SHADE_WATER_WAKE_SLOPE


def smoothstep(a, b, x):
    t = np.clip((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)


yy, xx = np.mgrid[0:N, 0:N]
cx, cy = xx + 0.5, yy + 0.5
EDGE = 1 - smoothstep(0.25 * N, 0.49 * N, np.hypot(cx - N / 2, cy - N / 2))


def step(p, v, disc=None, splash=None):
    """One step of shade_water_wake_fs. disc / splash: (x, z, radius in texels, pressure), centres in texels."""
    pl, pr = np.roll(p, 1, 1), np.roll(p, -1, 1)
    pd, pu = np.roll(p, 1, 0), np.roll(p, -1, 0)
    v = v + DELTA * (pl + pr + pu + pd - 4 * p) * 0.25
    p = p + DELTA * v
    v = v - SPRING * DELTA * p
    v = v * (1 - V_DAMP * DELTA)
    p, v = p * P_DAMP * EDGE, v * EDGE
    for d in (disc, splash):
        if d:
            x, z, r, a = d
            p = p + a * (1 - smoothstep(0.7 * r, r, np.hypot(cx - x, cy - z)))
    return p, v, (pr - pl) * 0.5, (pu - pd) * 0.5


def slope(gx, gz):
    """The peak slope the water's fragments would add: the stored gradient (per texel) x the gain / the texel's size."""
    return float(np.hypot(gx, gz).max() * GAIN / T)


def stirring(speed, boat):
    """WaterWake.update's disc: radius (texels) and pressure per step for a horizontal speed in blocks/s."""
    s = 1 - np.exp(-speed / 2.2)
    return (0.35 + 0.2 * s) * (BOAT_SIZE if boat else 1) / T, (0.005 + 0.085 * s * s) * (BOAT_PUSH if boat else 1)


def walk(speed, boat, secs=10):
    p, v = np.zeros((N, N)), np.zeros((N, N))
    r, a = stirring(speed, boat)
    x, peak = N * 0.3, 0.0
    for i in range(int(secs * 60)):
        x += speed / 60 / T
        if x > N * 0.7:
            x = N * 0.3                # the real grid scrolls with the player; here the player wraps
        p, v, gx, gz = step(p, v, (x, N / 2, r, a))
        if i > 240:
            peak = max(peak, slope(gx, gz))
    return peak


if __name__ == "__main__":
    print(f"grid {N}^2 over {EXTENT:g} blocks, texel {T} block, shader gain {GAIN}")
    print("\nStirring: peak slope by speed (blocks/s)")
    for speed in (0.0, 0.5, 1.0, 2.0, 3.0, 4.3, 5.6):
        print(f"  {speed:3.1f}   player {walk(speed, False):.3f}   boat {walk(speed, True):.3f}")
    print("\nBoat speeds")
    for speed in (4.0, 8.0):
        print(f"  {speed:3.1f}   boat {walk(speed, True):.3f}")
    print("\nSplash (dent of 1 block radius, pressure -1.5; boat: x1.3 radius, x1.125 pressure): peak slope each second")
    for name, size, push in (("player", 1.0, 1.0), ("boat", BOAT_SIZE, BOAT_PUSH * 0.9)):
        p, v = np.zeros((N, N)), np.zeros((N, N))
        p, v, gx, gz = step(p, v, None, (N / 2, N / 2, size / T, -1.5 * push))
        out = []
        for i in range(1, 12 * 60 + 1):
            p, v, gx, gz = step(p, v)
            if i % 60 == 0:
                out.append(round(slope(gx, gz), 3))
        print(f"  {name:6s} {out}")
    p, v = np.zeros((N, N)), np.zeros((N, N))
    p, v, _, _ = step(p, v, None, (N / 2, N / 2, 1 / T, -1.5))
    for _ in range(120):
        p, v, _, _ = step(p, v)
    ring = np.hypot(cx - N / 2, cy - N / 2).flatten()[np.argmax(np.abs(p).flatten())] * T
    print(f"\nRipple front 2 s after a splash: {ring:.2f} blocks from it, ~{ring / 2:.2f} blocks/s")
    print("finite:", bool(np.isfinite(p).all()))
