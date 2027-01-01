#!/usr/bin/env python3
"""The total eclipse's corona (shade_m2.metal shadeCorona) in numpy, to look at it and to tune it without the game.

  tools/moon/corona_preview.py [outdir] [seed]    writes corona.png (500x492, a moon the size of the sun, on black)

corona_new() is the shader's function, line by line (the shader has the parameters below baked in: spread 0.9, arm 0.6, haze 1,
strand 1, hvar 0.8, fade 1; seed = kCoronaSeed, 7). Change one, change the other: the numbers in the shader's comments say what each
does. The hydrogen-alpha prominences (shadeCoronaProm) are not here: they are hashed shapes only seen when the moon is no bigger
than the sun. preview.py uses this for its solar eclipse strip. The tone map is a stand-in for the game's.
"""
import math, pathlib, sys

import numpy as np
from PIL import Image


def ss(e0, e1, x):
    t = np.clip((x - e0) / (e1 - e0), 0, 1)
    return t * t * (3 - 2 * t)


def _hash(ix, iy, seed):
    h = (ix.astype(np.uint32) * np.uint32(374761393)) ^ (iy.astype(np.uint32) * np.uint32(668265263)) ^ np.uint32(seed * 2246822519 & 0xffffffff)
    h = (h ^ (h >> np.uint32(13))) * np.uint32(1274126177)
    h = h ^ (h >> np.uint32(16))
    return (h & np.uint32(0xffffff)).astype(np.float64) / float(0xffffff)


def vnoise(th, v, cells, seed):
    """Value noise: `cells` cells round the circle (th in radians), v in cell units along the radius. 0..1."""
    u = (th / (2 * math.pi) + 0.5) * cells
    iu, fu = np.floor(u), u - np.floor(u)
    iv, fv = np.floor(v), v - np.floor(v)
    fu = fu * fu * fu * (fu * (fu * 6 - 15) + 10)
    fv = fv * fv * fv * (fv * (fv * 6 - 15) + 10)
    i0 = np.mod(iu, cells); i1 = np.mod(iu + 1, cells)
    a, b = _hash(i0, iv, seed), _hash(i1, iv, seed)
    c, d = _hash(i0, iv + 1, seed), _hash(i1, iv + 1, seed)
    return (a * (1 - fu) + b * fu) * (1 - fv) + (c * (1 - fu) + d * fu) * fv


# ---------------------------------------------------------------- the old corona (shade_m2.metal)


def corona_new(rho, th, seed=7, fine=1.0, spread=0.9, arm=0.6, haze=1.0, strand=1.0, hvar=0.8, fade=1.0):
    """HDR radiance (same units as the old: ~0.75 at rho 1.25). rho in sun radii, th the angle round the sun.
    fine: 0..1 (a number or an array, per pixel) how much of the two finest strand layers to keep; the shader fades them with the pixel footprint.
    spread: 1 = deep lobes and dark gaps (streamers), 0 = the same glow all round; fibres are unaffected.
    arm: how bright the long arms (the lobes' far reach) are, 1 = as before.
    haze: the inner haze's brightness, 0 = as before, 1 = brighter, 1.6 = much.
    strand: the strands' fineness and count, 0 = as before, 1 = finer, 1.6 = finest.
    hvar: how much the inner haze varies round the sun (follows the lobes and a mottling), 0 = the same all round.
    fade: how fast the long arms die out with distance, 0 = as in v2, 1 = quicker."""
    r = np.maximum(rho, 0.95)
    k = np.maximum(r - 1.0, 0.0)
    kw = 1.0 - np.exp(-1.6 * k)                           # the bending saturates: far out the fibres stay radial overall

    # lobes and the gaps between them: low-frequency noise, leaning with the radius
    lean = 0.50 * kw * (vnoise(th, r * 0.7, 3, seed + 1) - 0.5)
    th_l = th + lean
    lobe = 0.62 * vnoise(th_l, r * 0.22, 5, seed + 2) + 0.38 * vnoise(th_l, r * 0.30 + 4.0, 8, seed + 3)
    lobe = ss(0.34, 0.68, lobe)
    lobe_raw = lobe
    env = 0.035 + 0.965 * lobe
    env = env ** (1.0 + 1.4 * kw)
    env = (1.0 - spread) + spread * env                    # spread < 1 lifts the gaps toward the lobes' level
    lobe = 0.5 + spread * (lobe - 0.5)                      # and the lobes' extra reach toward the average

    # the radial falloff; the long arms (the lobes' reach) are dimmed with distance by `arm`
    tail = 0.035 * (0.3 + 1.4 * lobe) * np.exp(-k / ((0.7 + 0.6 * lobe) * (1.0 - 0.38 * fade)))
    tail = tail * np.exp(-fade * 1.1 * lobe * np.maximum(k - 0.7, 0.0))                  # and the arms' far reach dies out sooner
    base = 1.55 * np.exp(-(k / (0.5 * (0.8 + 0.5 * lobe))) ** 2.4) + tail
    base = base * (1.0 - (1.0 - arm) * ss(0.30, 1.0, k) * (0.35 + 0.65 * lobe))

    # cirrus intortus: soft fibres along the radius, bent and tangled (the angle warped slowly: the family curves; quickly: each hooks)
    w1 = vnoise(th, r * 1.5, 9, seed + 4) - 0.5
    w2 = vnoise(th, r * 2.6, 27, seed + 5) - 0.5
    w3 = vnoise(th, r * 4.4, 71, seed + 6) - 0.5
    twist = np.sin(r * 4.6 + 9.0 * vnoise(th, r * 0.5, 5, seed + 7))
    th_f = th + (0.085 * w1 + 0.040 * twist * w2 + 0.008 * w3) * kw * 2.0 * (0.4 + 0.6 * ss(0.3, 1.0, k)) / (1.0 + 2.2 * np.maximum(k - 0.7, 0.0))
    c2, c3, c4 = int(140 * (0.85 + 0.45 * strand)), int(330 * (0.8 + 0.7 * strand)), int(700 * max(strand, 0.0))
    f1 = vnoise(th_f, r * 0.75, 46, seed + 8)
    f2 = vnoise(th_f + 0.25 * w2 * kw, r * 1.25 + 3.3, c2, seed + 9)
    f3 = vnoise(th_f, r * 1.05 + 7.1, c3, seed + 10)
    wts = np.array([0.40, 0.30, 0.20, 0.10 * min(strand, 1.6)])
    wts = wts / wts.sum()
    fib = wts[0] * ss(0.22, 0.86, f1) + wts[1] * ss(0.25, 0.85, f2) + wts[2] * fine * ss(0.34 - 0.03 * strand, 0.80 - 0.04 * strand, f3)
    if strand > 0:
        f4 = vnoise(th_f, r * 0.85 + 13.7, c4, seed + 12)      # the hair: very thin, very many
        fib = fib + wts[3] * fine * ss(0.33, 0.78, f4)
    mottle = 0.62 + 0.76 * vnoise(th_f, r * 0.55 + 11.0, 17, seed + 11)         # the milky mottling between the strands
    fibre = (0.30 + (1.0 + 0.30 * min(strand, 1.6)) * fib) * mottle
    fibre = 1.0 + (fibre - 1.0) * ss(0.0, 0.30, k) * (1.0 - 0.45 * ss(1.0, 2.2, k))   # the inner corona is smoother; far out the strands flatten

    out = base * env * fibre / ((1.0 - spread) + spread * 0.55)

    # the inner haze: a bright diffuse ring hugging the moon, the same all round (the gaps have it too), softly mottled
    hz = 0.60 + 0.40 * vnoise(th_f, r * 0.40 + 20.0, 12, seed + 13)
    var = ss(0.10, 0.90, 0.72 * lobe_raw + 0.28 * vnoise(th_f, r * 0.30 + 31.0, 7, seed + 14))   # where the haze is thick and where thin
    hmod = (1.0 - hvar) + hvar * (1.75 * var ** 1.25 + 0.04)
    inner = 2.0 * np.exp(-(k / 0.40) ** 1.2) + 0.12 * np.exp(-k / 0.55)
    out = out + haze * inner * hz * hmod * (0.80 + 0.20 * np.minimum(fibre, 1.6))
    return out


def main():
    out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else '.')
    seed = int(sys.argv[2]) if len(sys.argv) > 2 else 7
    out.mkdir(parents=True, exist_ok=True)
    w, h, cx, cy, unit = 500, 492, 249.0, 246.0, 113.0
    xx, yy = np.meshgrid(np.arange(w) + 0.5, np.arange(h) + 0.5)
    dx, dy = xx - cx, -(yy - cy)
    rho, th = np.hypot(dx, dy) / unit, np.arctan2(dy, dx)
    c = corona_new(rho, th, seed) * (rho >= 1.0)
    t = ss(1.2, 2.6, rho) * 0.35
    col = np.array([1.0, 0.955, 0.89]) * (1 - t)[..., None] + np.array([0.86, 0.93, 1.0]) * t[..., None]
    x = np.clip(col * c[..., None] * 0.55 / (1 + col * c[..., None] * 0.55), 0, 1)
    x = np.where(x <= 0.0031308, 12.92 * x, 1.055 * x ** (1 / 2.4) - 0.055)
    Image.fromarray(np.round(x * 255).astype(np.uint8), 'RGB').save(out / 'corona.png')
    print('wrote', out / 'corona.png')


if __name__ == '__main__':
    main()
