#!/usr/bin/env python3
"""Look at the real moon without the game: a numpy port of shadeMoonDiscReal (shade_m2.metal) and of the sun, the moon's dark
disc and the corona of a total solar eclipse (shadeSkyRadiance2), rendered on black like the other previews.

  tools/moon/preview.py [outdir]        writes moon-phases.png, lunar-eclipse.png, solar-eclipse.png

It reads the baked maps in metal/src/main/resources/mcopt/shade/moon/. The tone map is a stand-in (the game's exposure and
tonemap are not ported) and the sky is left out, so brightness is only roughly the game's; the shapes, the phases, the
relief, the Earth's shadow and the corona (corona_preview.py) follow the shader's formulas. Keep it in step with the shader when that changes.
"""
import math, pathlib, sys

import numpy as np
from PIL import Image
from scipy import ndimage

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from corona_preview import corona_new  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
MAPS = ROOT / 'metal/src/main/resources/mcopt/shade/moon'
SLOPE, GAIN = 0.35, 3.0          # kMoonSlope, kMoonSlopeGain
RM = math.radians(2.5)           # ShadeLook.MOON_DISC
RS = math.radians(2.0)           # ShadeLook.SUN_DISC
COLOUR = 0.45                    # user.moonRealColor
FRAME, DISC = 240, 108           # pixels: a frame, the disc's radius


def ss(e0, e1, x):
    t = np.clip((x - e0) / (e1 - e0), 0, 1)
    return t * t * (3 - 2 * t)


def mip_chain(img, squared):
    levels = [img.astype(np.float64)]
    while min(levels[-1].shape[:2]) > 1:
        a = levels[-1]
        h, w = a.shape[0] // 2 * 2, a.shape[1] // 2 * 2
        a = a[:h, :w]
        if squared:
            a = a ** 2
        m = (a[0::2, 0::2] + a[0::2, 1::2] + a[1::2, 0::2] + a[1::2, 1::2]) / 4
        levels.append(np.sqrt(m) if squared else m)
    return levels


def sample(levels, u, v, lod):
    """Trilinear sample, longitude wrapping, latitude clamped."""
    out = np.zeros(u.shape + (levels[0].shape[2],))
    l0 = np.clip(np.floor(lod).astype(int), 0, len(levels) - 1)
    l1 = np.minimum(l0 + 1, len(levels) - 1)
    f = (lod - np.floor(lod))[..., None]
    for lv in range(len(levels)):
        for sel, wgt in ((l0 == lv, None), (l1 == lv, 'hi')):
            if not sel.any():
                continue
            h, w = levels[lv].shape[:2]
            x, y = u[sel] * w - 0.5, np.clip(v[sel] * h - 0.5, 0, h - 1)
            val = np.stack([ndimage.map_coordinates(levels[lv][:, :, c], [y, x], order=1, mode='grid-wrap') for c in range(levels[lv].shape[2])], axis=1)
            w_ = f[sel] if wgt else 1 - f[sel]
            out[sel] += val * w_
    return out


def moon_light(q, sd, lib_mode=True, phase=0.0):
    """shadeMoonLight with md = +z, up = +y (right = -x). sd: unit direction to the sun."""
    right, up, md = np.array([-1.0, 0, 0]), np.array([0, 1.0, 0]), np.array([0, 0, 1.0])
    ls = np.array([sd @ right, sd @ up, -(sd @ md)])
    k_lit = 0.5 * (1 - sd @ md)
    aT = np.array([-sd @ right, -sd @ up])
    dv = q * RM - aT[None, None, :]
    dist = np.hypot(dv[..., 0], dv[..., 1])
    ru, rp = 2.7 * RM, 4.9 * RM
    pen = ss(rp, ru, dist)
    white = 1 - 0.55 * pen * pen
    u = ss(ru * 1.06, ru * 0.94, dist)
    red = 0.012 + 0.07 * np.exp(-np.maximum(ru - dist, 0) / (0.28 * ru))
    eclip = (1 - u)[..., None] * white[..., None] + u[..., None] * np.array([1.0, 0.33, 0.12]) * (red / 0.457)[..., None]
    return ls, k_lit, eclip


def moon_frame(alb_levels, topo_levels, sd, lib=(0.06, 0.04), relief=1.0, colour=COLOUR):
    ax = (np.arange(FRAME) + 0.5 - FRAME / 2) / DISC
    qx, qy = np.meshgrid(ax, -ax)
    q = np.stack([qx, qy], axis=-1)
    r2 = qx ** 2 + qy ** 2
    mu = np.sqrt(np.maximum(1 - r2, 0))
    n_geo = np.stack([qx, qy, mu], axis=-1)
    ls, k_lit, eclip = moon_light(q, sd)
    cs, sn = (math.cos(lib[0]), math.cos(lib[1])), (math.sin(lib[0]), math.sin(lib[1]))

    def rot(v):
        a = np.stack([cs[0] * v[..., 0] + sn[0] * v[..., 2], v[..., 1], -sn[0] * v[..., 0] + cs[0] * v[..., 2]], axis=-1)
        return np.stack([a[..., 0], cs[1] * a[..., 1] - sn[1] * a[..., 2], sn[1] * a[..., 1] + cs[1] * a[..., 2]], axis=-1)

    def rot_inv(o):
        ay, az = cs[1] * o[..., 1] + sn[1] * o[..., 2], -sn[1] * o[..., 1] + cs[1] * o[..., 2]
        return np.stack([cs[0] * o[..., 0] - sn[0] * az, ay, sn[0] * o[..., 0] + cs[0] * az], axis=-1)

    p0 = rot(n_geo)
    lon, lat = np.arctan2(p0[..., 0], p0[..., 2]), np.arcsin(np.clip(p0[..., 1], -1, 1))
    h, w = alb_levels[0].shape[:2]
    u, v = 0.5 + lon * 0.15915494, np.clip(0.5 - lat * 0.31830989, 0.5 / h, 1 - 0.5 / h)
    px = 1 / DISC
    pxe = px / np.maximum(mu, 0.2)
    lod = np.maximum(np.log2(np.maximum(pxe / np.maximum(np.cos(lat), 0.1) * 0.15915494 * w, pxe * 0.31830989 * h)), 0)
    a = sample(alb_levels, u, v, lod) / 255.0
    alb = a * a * 0.36
    y = alb @ np.array([0.2126, 0.7152, 0.0722])
    alb = np.maximum(y[..., None] + (alb - y[..., None]) * colour, 0)
    t = (sample(topo_levels, u, v, lod)[..., :2] / 255.0 * 2 - 1) * SLOPE
    sl, cl, sp, cp = np.sin(lon), np.cos(lon), np.sin(lat), np.cos(lat)
    east = np.stack([cl, np.zeros_like(cl), -sl], axis=-1)
    north = np.stack([-sp * sl, cp, -sp * cl], axis=-1)
    grad = rot_inv(t[..., 0:1] * east + t[..., 1:2] * north)
    n_p = n_geo - relief * GAIN * grad
    n_p /= np.linalg.norm(n_p, axis=-1, keepdims=True)
    mu0g = n_geo @ ls
    mu0p = np.maximum(n_p @ ls, 0)
    lit = mu0p / (mu0p + np.maximum(n_p[..., 2], 0.08)) * ss(-0.07, 0.03, mu0g) * (1 + 0.35 * ss(0.92, 1.0, ls[2]))
    earth = 0.012 * (1 - k_lit) * np.array([0.8, 0.95, 1.2])
    limb = ss(1.0, 1.0 - max(0.03, px), np.sqrt(r2))
    rad = alb * (lit[..., None] * 3.2 * eclip + earth) * limb[..., None]
    rad = rad * (r2 < 1.0)[..., None]
    return rad


def to_srgb(rad, exposure=1.6):
    x = np.clip(rad * exposure, 0, 1)
    return np.round(np.where(x <= 0.0031308, 12.92 * x, 1.055 * x ** (1 / 2.4) - 0.055).clip(0, 1) * 255).astype(np.uint8)


def sd_for(alpha):
    """Sun direction for phase angle alpha (0 full, pi new; negative: lit from the other side)."""
    return np.array([-math.sin(alpha), 0.0, -math.cos(alpha)])


def disc_overlap(rs, rm, d):
    if d >= rs + rm:
        return 0.0
    if d <= abs(rm - rs):
        return 1.0 if rm >= rs else rm * rm / (rs * rs)
    a = math.acos(max(-1, min(1, (d * d + rs * rs - rm * rm) / (2 * d * rs))))
    b = math.acos(max(-1, min(1, (d * d + rm * rm - rs * rs) / (2 * d * rm))))
    area = rs * rs * a + rm * rm * b - 0.5 * math.sqrt(max((-d + rs + rm) * (d + rs - rm) * (d - rs + rm) * (d + rs + rm), 0))
    return max(0.0, min(1.0, area / (math.pi * rs * rs)))


def solar_frame(d_deg, fov_deg=11.0):
    """The sun with the moon d degrees from its centre (moon on the left). Black sky; shadeSkyRadiance2's disc and corona."""
    ax = (np.arange(FRAME) + 0.5 - FRAME / 2) / FRAME * math.radians(fov_deg)
    X, Y = np.meshgrid(ax, -ax)
    ang = np.hypot(X, Y)
    d = math.radians(d_deg)
    cover = disc_overlap(RS, RM, d)
    sun_vis = max(1 - cover, 0) ** 1.15
    w = 1.5 * math.radians(fov_deg) / FRAME
    ang_m = np.hypot(X + d, Y)
    moon_sil = 1 - ss(RM - w, RM + w, ang_m)
    rho = ang / RS
    mu = np.sqrt(np.clip(1 - rho * rho, 0, 1))
    u, v = np.array([0.40, 0.55, 0.70]), np.array([0.25, 0.20, 0.12])
    I = 1 - u * (1 - mu)[..., None] - v * ((1 - mu) ** 2)[..., None]
    edge = 1 - ss(1 - w / RS, 1 + w / RS, rho)
    sun_col = np.array([1.0, 0.96, 0.88])
    rad = sun_col * 40.0 * I * (edge * (1 - moon_sil))[..., None] * (rho < 1.3)[..., None]
    # the air's own glow, which goes with the sun's light (an approximation: the sky is not ported)
    rad += sun_col * (0.9 * sun_vis / (1 + (rho * 1.4) ** 2.2))[..., None] * 0.35
    if cover > 0.9:
        px_rs = math.radians(fov_deg) / FRAME / RS
        ppc = 2 * math.pi * np.maximum(rho, 0.9) / 495 / px_rs        # pixels per strand of the fine layer: under a pixel it fades
        c = corona_new(np.maximum(rho, 0.9), np.arctan2(Y, X), 7, ss(1.0, 2.5, ppc))
        c = c * ss(0.9, 1.0, cover) * (1 - moon_sil) * (rho > 0.9)
        t_c = ss(1.2, 2.6, rho) * 0.35
        rad += (np.array([1.0, 0.955, 0.89]) * (1 - t_c)[..., None] + np.array([0.86, 0.93, 1.0]) * t_c[..., None]) * c[..., None]
    return rad, cover


def tonemap(rad, exposure=0.5):
    x = rad * exposure
    x = x / (1 + x)
    return np.round(np.where(x <= 0.0031308, 12.92 * x, 1.055 * x ** (1 / 2.4) - 0.055).clip(0, 1) * 255).astype(np.uint8)


def strip(frames):
    return Image.fromarray(np.concatenate(frames, axis=1), 'RGB')


def main():
    out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else '.')
    out.mkdir(parents=True, exist_ok=True)
    alb = mip_chain(np.asarray(Image.open(MAPS / 'moon_albedo.png').convert('RGB')), True)
    topo = mip_chain(np.asarray(Image.open(MAPS / 'moon_topo.png').convert('RGB')), False)
    strip([to_srgb(moon_frame(alb, topo, sd_for(math.radians(a)))) for a in (40, 90, 140, 172)]).save(out / 'moon-phases.png')
    ecl = [to_srgb(moon_frame(alb, topo, sd_for(-d * RM)), 1.6) for d in (5.6, 4.3, 2.7, 1.6, 0.0)]
    strip(ecl).save(out / 'lunar-eclipse.png')
    sol, covers = zip(*[solar_frame(d) for d in (4.35, 3.4, 1.9, 0.62, 0.0)])
    print('solar eclipse: share of the sun covered', [round(c, 3) for c in covers])
    strip([tonemap(r) for r in sol]).save(out / 'solar-eclipse.png')
    print('wrote', out)


if __name__ == '__main__':
    main()
