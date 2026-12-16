#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
# tools/logo/make_logo.py [SIZE] > logo.svg : the project logo, a 16x16 pixel-art apple in brushed steel on a dark tile.
# PNGs: rsvg-convert -w 512 logo.svg -o media/logo/metal-shaders-logo-512.png (128 px for the mod icon).
import math
import sys

# 16x16 pixel map. A = apple body, L = leaf, S = stem.
MAP = [
	"................",
	"..........LL....",
	".........LLL....",
	"........SL......",
	"....AAA.S.AAA...",
	"...AAAAAAAAAAA..",
	"..AAAAAAAAAAAAA.",
	"..AAAAAAAAAAAAA.",
	"..AAAAAAAAAAAAA.",
	"..AAAAAAAAAAAAA.",
	"..AAAAAAAAAAAAA.",
	"...AAAAAAAAAAA..",
	"...AAAAAAAAAAA..",
	"....AAAAAAAAA...",
	".....AAA.AAA....",
	"................",
]

# Steel ramp, light to dark, with a faint cool tint.
STEEL = ["#E3EAF1", "#C3CDD8", "#A9B6C3", "#7F8D9B", "#5A6672", "#3B444D"]
LEAF = {"hi": "#8BEA8F", "mid": "#45B85A", "lo": "#23803C"}
STEM = "#7A5634"
BG_TOP, BG_BOTTOM = "#1B2129", "#0C0F13"


def body_tone(x, y):
	"""Banded light from the top-left, darker toward the bottom-right edge."""
	lx, ly = 4.5, 5.5
	d = math.hypot(x - lx, y - ly)
	edge = MAP[y + 1][x] != "A" if y + 1 < 16 else True
	right = MAP[y][x + 1] != "A" if x + 1 < 16 else True
	i = min(5, int(d / 2.1))
	if edge or right:
		i = min(5, i + 1)
	return STEEL[i]


def leaf_tone(x, y):
	if y == 1:
		return LEAF["hi"]
	if x <= 9:
		return LEAF["lo"]
	return LEAF["mid"]


def svg(size=512):
	px = size / 20  # 16 px art inside a 20-unit tile, 2 units of margin
	off = 2 * px
	out = [
		f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" viewBox="0 0 {size} {size}" shape-rendering="crispEdges">',
		'<defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">'
		f'<stop offset="0" stop-color="{BG_TOP}"/><stop offset="1" stop-color="{BG_BOTTOM}"/></linearGradient></defs>',
		f'<rect width="{size}" height="{size}" rx="{size * 0.22:.1f}" fill="url(#bg)"/>',
	]
	for y, row in enumerate(MAP):
		for x, c in enumerate(row):
			if c == ".":
				continue
			color = {"A": body_tone, "L": leaf_tone}.get(c, lambda *_: STEM)(x, y)
			out.append(f'<rect x="{off + x * px:.2f}" y="{off + y * px:.2f}" width="{px + 0.5:.2f}" height="{px + 0.5:.2f}" fill="{color}"/>')
	# Specular glints: the "metal" read.
	for gx, gy in ((4, 6), (3, 7)):
		out.append(f'<rect x="{off + gx * px:.2f}" y="{off + gy * px:.2f}" width="{px + 0.5:.2f}" height="{px + 0.5:.2f}" fill="#FFFFFF"/>')
	out.append("</svg>")
	return "\n".join(out)


if __name__ == "__main__":
	sys.stdout.write(svg(int(sys.argv[1]) if len(sys.argv) > 1 else 512))
