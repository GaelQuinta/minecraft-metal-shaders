#!/usr/bin/env python3
"""Bake the real-moon maps (mcopt.shade.user.moonReal) from NASA's CGI Moon Kit.

  tools/moon/bake_moon.py                    download NASA's 2k colour map and the 4 ppd elevation map, bake, write the resources
  tools/moon/bake_moon.py --preset high      4k colour (16-bit sRGB tif, 59 MB) and the 16 ppd elevation map (63 MB)
  tools/moon/bake_moon.py --color a.jpg --dem b.tif     your own files (equirectangular, centred on 0 degrees longitude, north up)

Inputs (all NASA / Scientific Visualization Studio, "CGI Moon Kit", https://svs.gsfc.nasa.gov/4720, from LRO's camera and
laser altimeter teams; credit NASA's Scientific Visualization Studio):
  colour      lroc_color_2k.jpg, lroc_color_16bit_srgb_4k.tif, ...   LROC WAC mosaic, sRGB
  elevation   ldem_4.tif, ldem_16.tif   float32 kilometres relative to a 1737.4 km sphere (best: real units)
              ldem_4_uint.tif, ldem_16_uint.tif   uint16, half-metres + 20000
              ldem_3_8bit.jpg   8 bit, NASA does not document its scale: taken as a linear stretch of 19.96 km (LOLA's full
                                range) whose zero is the area-weighted mean of the picture (the mean elevation is ~0 against that sphere)

Outputs (metal/src/main/resources/mcopt/shade/moon/), read by ShadeMoonMaps.java and shade_m2.metal:
  moon_albedo.png   RGB. albedo = (v / 255)^2 * 0.36 (linear reflectance; squared so the dark maria keep their steps).
                    Luminance is scaled so the near side's area-weighted mean is 0.144, what the procedural moon averages, and
                    the colour is kept in full (the shader's Moon colour option mixes it toward grey).
  moon_topo.png     RG = the surface's slope toward east and north, (v / 255 * 2 - 1) * 0.35 (rise over run, east/north tangents);
                    B = 0. From the elevation map smoothed to ~0.4 degrees, so only what the picture resolves (basins, big
                    craters, mountains) is in it.

Needs numpy, scipy and Pillow; tifffile for 16-bit colour tifs. Downloads go to tools/moon/cache/.
"""
import argparse, math, pathlib, sys, urllib.request

import numpy as np
from PIL import Image
from scipy import ndimage

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / 'metal/src/main/resources/mcopt/shade/moon'
CACHE = pathlib.Path(__file__).resolve().parent / 'cache'
BASE = 'https://svs.gsfc.nasa.gov/vis/a000000/a004700/a004720/'
PRESETS = {'default': ('lroc_color_2k.jpg', 'ldem_4.tif'), 'high': ('lroc_color_16bit_srgb_4k.tif', 'ldem_16.tif')}

RADIUS_KM = 1737.4
ALBEDO_MAX = 0.36      # v = 255 is this reflectance (shade_m2.metal lunarAlbedoMax)
SLOPE_RANGE = 0.35     # v = 0 / 255 are -/+ this slope (shade_m2.metal)
NEAR_MEAN = 0.144      # the procedural moon's near-side mean albedo: 31 % maria at 0.082, the rest at 0.172


def fetch(name_or_path):
    p = pathlib.Path(name_or_path)
    if p.exists():
        return p
    CACHE.mkdir(exist_ok=True)
    dst = CACHE / pathlib.Path(name_or_path).name
    if not dst.exists():
        url = name_or_path if '://' in name_or_path else BASE + name_or_path
        print('downloading', url)
        urllib.request.urlretrieve(url, dst)
    return dst


def read(path):
    try:
        import tifffile
        if path.suffix.lower() in ('.tif', '.tiff'):
            return np.asarray(tifffile.imread(path))
    except ImportError:
        pass
    im = Image.open(path)
    return np.asarray(im)


def srgb_to_lin(c):
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def area_weights(h, w):
    lat = (0.5 - (np.arange(h) + 0.5) / h) * math.pi
    return np.cos(lat)[:, None] * np.ones((1, w))


def to_float_image(a):
    a = np.asarray(a)
    if a.ndim == 2:
        a = np.repeat(a[:, :, None], 3, axis=2)
    a = a[:, :, :3]
    return a.astype(np.float64) / (65535.0 if a.dtype == np.uint16 else 255.0)


def resize(a, w, h):
    """Lanczos resize of a float array (h0 x w0 [x c]) channel by channel."""
    if a.shape[1] == w and a.shape[0] == h:
        return a
    chans = [a] if a.ndim == 2 else [a[:, :, i] for i in range(a.shape[2])]
    out = [np.asarray(Image.fromarray(c.astype(np.float32), mode='F').resize((w, h), Image.LANCZOS), dtype=np.float64) for c in chans]
    return out[0] if a.ndim == 2 else np.stack(out, axis=2)


def bake_albedo(path, width):
    img = to_float_image(read(path))
    h0, w0 = img.shape[:2]
    lin = srgb_to_lin(img)
    wts = area_weights(h0, w0)
    lat = (0.5 - (np.arange(h0) + 0.5) / h0) * 180
    lon = ((np.arange(w0) + 0.5) / w0 - 0.5) * 360
    near = (np.abs(lat)[:, None] < 60) & (np.abs(lon)[None, :] < 90)
    Y = lin @ np.array([0.2126, 0.7152, 0.0722])
    k = NEAR_MEAN / ((Y * wts)[near].sum() / wts[near].sum())
    alb = resize(lin * k, width, width // 2)
    v = np.sqrt(np.clip(alb / ALBEDO_MAX, 0, 1))
    print(f'albedo: {w0}x{h0} -> {width}x{width // 2}, luminance x{k:.3f}, brightest {alb.max():.3f}, clipped {(alb > ALBEDO_MAX).mean() * 100:.3f} %')
    return np.round(v * 255).astype(np.uint8)


def dem_km(path):
    a = read(path)
    if a.ndim == 3:
        a = a[:, :, 0]
    if a.dtype == np.float32 or a.dtype == np.float64:
        return a.astype(np.float64), False
    if a.dtype == np.uint16:
        return (a.astype(np.float64) - 20000.0) / 2000.0, False
    v = a.astype(np.float64)
    wts = area_weights(*v.shape)
    mean = (v * wts).sum() / wts.sum()
    print(f'elevation: 8 bit, taken as 19.96 km over 255 steps with 0 km at {mean:.1f}')
    return (v - mean) / 255.0 * 19.96, True


def bake_topo(path, width, smooth_deg):
    h, eight = dem_km(path)
    h0, w0 = h.shape
    deg = 360.0 / w0
    sigma = (smooth_deg * (1.25 if eight else 1.0)) / deg
    hs = ndimage.gaussian_filter(h, sigma, mode=('nearest', 'wrap'))
    lat = (0.5 - (np.arange(h0) + 0.5) / h0) * math.pi
    dlon, dlat = 2 * math.pi / w0, math.pi / h0
    dh_dlon = (np.roll(hs, -1, axis=1) - np.roll(hs, 1, axis=1)) / (2 * dlon)
    dh_dlat = np.zeros_like(hs)
    dh_dlat[1:-1] = -(hs[2:] - hs[:-2]) / (2 * dlat)   # row 0 is north: latitude falls with the row
    dh_dlat[0], dh_dlat[-1] = dh_dlat[1], dh_dlat[-2]
    se = dh_dlon / (RADIUS_KM * np.maximum(np.cos(lat), 0.08)[:, None])
    sn = dh_dlat / RADIUS_KM
    out_h = width // 2
    se, sn = resize(se, width, out_h), resize(sn, width, out_h)
    mag = np.hypot(se, sn)
    print(f'slopes: median {np.median(mag):.3f}, 99th percentile {np.percentile(mag, 99):.3f}, max {mag.max():.3f}'
          f' (range {SLOPE_RANGE}; {(np.maximum(abs(se), abs(sn)) > SLOPE_RANGE).mean() * 100:.3f} % clipped)')
    enc = lambda s: np.round((np.clip(s / SLOPE_RANGE, -1, 1) * 0.5 + 0.5) * 255).astype(np.uint8)
    return np.stack([enc(se), enc(sn), np.zeros_like(enc(se))], axis=2)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--preset', choices=PRESETS, default='default')
    ap.add_argument('--color', help='colour map: a file, or a name from the Moon Kit page')
    ap.add_argument('--dem', help='elevation map: a file, or a name from the Moon Kit page')
    ap.add_argument('--width', type=int, default=2048, help='width of both outputs (height is half); default 2048')
    ap.add_argument('--smooth-deg', type=float, default=0.4, help='Gaussian sigma of the elevation before the slopes, degrees')
    ap.add_argument('--out', type=pathlib.Path, default=OUT)
    a = ap.parse_args()
    color, dem = PRESETS[a.preset]
    color, dem = fetch(a.color or color), fetch(a.dem or dem)
    a.out.mkdir(parents=True, exist_ok=True)
    Image.fromarray(bake_albedo(color, a.width), 'RGB').save(a.out / 'moon_albedo.png', optimize=True)
    Image.fromarray(bake_topo(dem, a.width, a.smooth_deg), 'RGB').save(a.out / 'moon_topo.png', optimize=True)
    print('wrote', a.out)


if __name__ == '__main__':
    sys.exit(main())
