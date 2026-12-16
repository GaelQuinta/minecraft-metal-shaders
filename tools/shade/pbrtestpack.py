#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
# tools/shade/pbrtestpack.py OUT.zip : a labPBR test pack of our own (no third-party art) for the Toksvig smoothness mips
# (docs/dev/PBR_SSR.md): glossy, very bumpy normal maps on common ground blocks, over the base textures of whatever pack
# sits below it. Needs Pillow.
import sys, io, json, zipfile, random
from PIL import Image
out = sys.argv[1]
SIZE = 16
blocks = ['grass_block_top', 'dirt', 'stone', 'sand', 'gravel', 'coarse_dirt', 'andesite', 'deepslate_top']
rnd = random.Random(1234)
def normal_map():
	im = Image.new('RGBA', (SIZE, SIZE))
	for y in range(SIZE):
		for x in range(SIZE):
			# a checker of strong tilts (about 40 degrees) in four directions: averages cancel in the mips
			k = (x + 2 * y + rnd.randrange(2)) % 4
			nx, ny = [(0.64, 0), (-0.64, 0), (0, 0.64), (0, -0.64)][k]
			im.putpixel((x, y), (round((nx + 1) * 127.5), round((ny + 1) * 127.5), 255, 255))  # B: AO 1, A: height 1
	return im
def spec_map():
	# R smoothness 235 (glossy), G 10 (dielectric F0 ~4 %), B 0 (no porosity/SSS), A 255 (no emission)
	return Image.new('RGBA', (SIZE, SIZE), (235, 10, 0, 255))
with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
	z.writestr('pack.mcmeta', json.dumps({'pack': {'description': 'mcopt Toksvig test (labPBR, generated)', 'min_format': [65, 0], 'max_format': 120}}))
	for b in blocks:
		for suf, im in (('_n', normal_map()), ('_s', spec_map())):
			buf = io.BytesIO(); im.save(buf, 'PNG')
			z.writestr(f'assets/minecraft/textures/block/{b}{suf}.png', buf.getvalue())
print(out, len(blocks), 'blocks')
