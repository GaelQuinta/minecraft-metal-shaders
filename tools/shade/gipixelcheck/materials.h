// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_MATERIALS_ONLY: the built-in materials (test switch mcopt.shade.ptgi.test.materials, function constant 58): rough
// reflections on blocks with a built-in surface class and no pack, and built-in emission masks. Two scenes.
//
// R, reflections (the rough-metal fixture's floor and lamp box, roughreflect.h). The floor carries no rough guide: its
// pixels have the ordinary diffuse guide of a terrain receiver, and its cells a built-in surface class in the fraction of
// their block state id, as ShadeGiSurfaces writes it. With no sun and no sky, a texel's raw sample is the lamp's light
// through the class's GGX lobe, the same integral as for a pack's rough metal.
//  (a) a dielectric (smooth quartz, roughness .25), a metal (iron, .35) and a rougher metal (cast iron, .55): the raw
//      samples over a sparse set of trace texels, averaged over 256 frames, against the CPU GGX reference at alpha =
//      roughness squared (within three standard errors), so the floor reflects the lamp with no pack;
//  (b) blur ordering: the lamp's reflection, measured as the luminance-weighted spread of the mean samples over the floor
//      texels, grows with roughness (quartz < iron < cast iron), as it does in the reference, and each spread is within
//      15% of the reference's;
//  (c) the composed frame: with the switch on an iron floor shows the lamp's reflection (brighter than the switch off where
//      the reference reflection is strong), every pixel off the floor composes exactly as with the switch off, a floor of a
//      class that does not reflect (quartz bricks) composes bit for bit as with the switch off, a rough dielectric (polished
//      deepslate) replaces its Fresnel share faded by roughness as the raster's environment term is (its F_env x envRoughVis
//      for a labPBR dielectric), at the usual pitch and at a grazing view, its blur toward the ambient sky goes as far as
//      the air in front of it is open to the sky (none under a roof), and switched off nothing of the rough passes stays
//      allocated.
// E, emission masks. A closed room with a floating light block (a full cube emitting 1 in grey), the camera inside. The
// block is either a uniform emitter (emission code 1) or carries a built-in mask (code 3) on all six faces: an 8x8
// texture whose texels glow on one half of each face, scaled as ShadeGiMaterials scales a built-in mask (the six faces'
// mean masked emission equal to the uniform emitter's).
//  (d) the visible surface: in a black room, the composed frame on the block's face is exactly mask x colour x scale x
//      exposure: the glowing half shows its glow, the other half none; the uniform block shows its uniform glow;
//  (e) the room's light: with grey walls, the far wall's mean raw radiance with the mask matches the uniform emitter's
//      within 2% (or three standard errors), since the mask moves light and keeps its amount; and the centroid of its light
//      on the patch the block lights directly moves toward the glowing half (by more than .03 block; .07 measured), so
//      the light comes from the glowing texels.
// GI_MATERIALS_PNG=<prefix> writes composed frames instead: the iron, quartz and cast iron floors off and on, and the
// masked block's face, <prefix>-<name>.png.

enum { MT_POLISHED_DEEPSLATE = 7, MT_SMOOTH_QUARTZ = 12, MT_IRON = 16, MT_CAST_IRON = 28, MT_QUARTZ_BRICKS = 33 };
static const float mtRoughness[34] = {[MT_POLISHED_DEEPSLATE] = .55f, [MT_SMOOTH_QUARTZ] = .25f, [MT_IRON] = .35f, [MT_CAST_IRON] = .55f};

// The floor of the rough-metal fixture with a built-in surface class in every floor cell (ShadeGiSurfaces.encode).
static void mtFloor(GiCell *cells, int n, int surface, float albedo) {
	rrScene(cells, n, &rrLamp, 0);
	for (int z = 0; z < n; z++)
		for (int x = 0; x < n; x++)
			for (int y = 0; y <= 6; y++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[1] = 100 + surface / 128.f;
				c->albedo[0] = c->albedo[1] = c->albedo[2] = albedo;
			}
}
// The raster view of the floor scene with diffuse guides (no rough guide): the floor shows a dim raster colour, the box its
// emission, the sky dark blue. Returns the depth for the CPU reference.
static float *mtRaster(Enc *enc, GiPixel *s, id<MTLTexture> scene, id<MTLTexture> depthTexture, const GiPixelParams *p,
                       simd_float4x4 viewProj, float albedo) {
	int w = (int)scene.width, h = (int)scene.height;
	float *depth = calloc((size_t)w * h, sizeof(float)), eye[3];
	_Float16 *material = calloc((size_t)w * h * 4, sizeof(_Float16)), *replaced = calloc((size_t)w * h * 4, sizeof(_Float16)),
	         *base = calloc((size_t)w * h * 4, sizeof(_Float16));
	wrEye(p, eye);
	uint16_t guide = (uint16_t)((3u << 11) | 2047u); // giPackGuide: +Y face (band 1 + 2), full coverage
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			float q[3];
			wrUnproject(p, x + .5f, y + .5f, .5f, q);
			double d[3], len = 0, t;
			for (int k = 0; k < 3; k++) len += (d[k] = q[k] - eye[k]) * d[k];
			len = sqrt(len);
			for (int k = 0; k < 3; k++) d[k] /= len;
			int kind = rrCast(eye, d, &rrLamp, p->grid, &t), i = y * w + x;
			_Float16 *m = material + 4 * i, *b = base + 4 * i;
			b[3] = 1;
			if (kind == 0) {
				b[0] = .02f, b[1] = .03f, b[2] = .05f;
				continue;
			}
			simd_float4 clip = simd_mul(viewProj, (simd_float4){eye[0] + d[0] * t, eye[1] + d[1] * t, eye[2] + d[2] * t, 1});
			depth[i] = clip.z / clip.w;
			if (kind == 2) {
				for (int c = 0; c < 3; c++) b[c] = rrLamp.emission * (float)((float *)testGpu.contents)[44];
				continue;
			}
			for (int c = 0; c < 3; c++) {
				m[c] = albedo;
				b[c] = .02f;
			}
			memcpy(m + 3, &guide, 2);
		}
	wrUpload(enc, depthTexture, depth);
	wrUpload(enc, s->rasterDepth, depth);
	rrUploadHalf(enc, s->material, material);
	rrUploadHalf(enc, s->replaced, replaced);
	rrUploadHalf(enc, scene, base);
	free(material);
	free(replaced);
	free(base);
	return depth;
}
// Luminance-weighted spread (texels) of an image over the given texels.
static double mtSpread(const double *value, const int *index, int count, int w) {
	double sum = 0, mx = 0, my = 0;
	for (int i = 0; i < count; i++) {
		double v = fmax(value[i], 0);
		sum += v;
		mx += v * (index[i] % w);
		my += v * (index[i] / w);
	}
	mx /= sum;
	my /= sum;
	double var = 0;
	for (int i = 0; i < count; i++) {
		double v = fmax(value[i], 0), dx = index[i] % w - mx, dy = index[i] / w - my;
		var += v * (dx * dx + dy * dy);
	}
	return sqrt(var / sum);
}

// (a) and (b).
static void mtBias(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp) {
	int w = (int)scene.width;
	const int classes[3] = {MT_SMOOTH_QUARTZ, MT_IRON, MT_CAST_IRON}, frames = 256;
	const char *names[3] = {"smooth quartz", "iron", "cast iron"};
	double spread[3], refSpread[3];
	for (int c = 0; c < 3; c++) {
		mtFloor(cells, gp->info[0], classes[c], 0);
		publish(g, cells, gp);
		float *opaque = mtRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), .3f);
		GiPixelParams packed = rrPacked(s, p);
		double alpha = (double)mtRoughness[classes[c]] * mtRoughness[classes[c]];
		int texels = 0, cap = s->w * s->h;
		int *index = malloc(cap * sizeof(int));
		double *reference = malloc(cap * sizeof(double)), *mean = calloc(cap, sizeof(double)), referenceMean = 0;
		for (int ty = 0; ty < s->h; ty += 3)
			for (int tx = 0; tx < s->w; tx += 3) {
				simd_double3 P, v;
				if (!rrTexel(&packed, opaque, w, tx, ty, &P, &v)) continue;
				reference[texels] = rrReference(P, v, alpha, &rrLamp, p.grid, 96);
				referenceMean += reference[texels];
				index[texels++] = ty * s->w + tx;
			}
		referenceMean /= texels;
		double sum = 0, sum2 = 0;
		for (int f = 0; f < frames; f++) {
			p.control.z = 9000 + 1000 * c + f;
			p.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "built-in reflection resolve");
			check(s->rough && s->rough->sampled, "the rough passes run for built-in surfaces while the switch is on");
			float *raw = pixels(enc, s->rough->sampled);
			double frameMean = 0;
			for (int i = 0; i < texels; i++) {
				double l = (raw[4 * index[i]] + raw[4 * index[i] + 1] + raw[4 * index[i] + 2]) / 3;
				frameMean += l;
				mean[i] += l / frames;
				if (f == 0) check(raw[4 * index[i] + 3] == 0, "a built-in surface keeps no miss weight for the raster");
			}
			frameMean /= texels;
			sum += frameMean;
			sum2 += frameMean * frameMean;
			free(raw);
		}
		double m = sum / frames, sd = sqrt(fmax(sum2 / frames - m * m, 0) * frames / (frames - 1)), se = sd / sqrt(frames),
		       z = (m - referenceMean) / se;
		spread[c] = mtSpread(mean, index, texels, s->w);
		refSpread[c] = mtSpread(reference, index, texels, s->w);
		printf("MATERIALS_REFLECT %s (class %d, roughness %.2f, alpha %.4f): texels=%d gpu=%.6f reference=%.6f se=%.6f z=%.2f rel=%.4f;"
		       " spread %.2f texels (reference %.2f)\n",
		       names[c], classes[c], mtRoughness[classes[c]], alpha, texels, m, referenceMean, se, z, m / referenceMean - 1, spread[c],
		       refSpread[c]);
		check(referenceMean > 1e-3, "the lamp's reflection reaches the floor texels");
		check(fabs(z) < 3, "a built-in surface reflects the lamp as the CPU GGX reference does (|z| < 3)");
		check(fabs(spread[c] / refSpread[c] - 1) < .15, "the reflection's spread is the reference's within 15%");
		free(index);
		free(reference);
		free(mean);
		free(opaque);
	}
	check(refSpread[0] < refSpread[1] && refSpread[1] < refSpread[2], "the reference blurs more as roughness grows");
	check(spread[0] < spread[1] && spread[1] < spread[2], "smooth quartz reflects sharper than iron, iron sharper than cast iron");
}

// (c) The composed frame.
static int mtCompareDouble(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return (x > y) - (x < y);
}
static float *mtCompose(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, int on,
                        int frames, uint32_t seed) {
	mc_gipixel_materials(s, on);
	float *last = NULL;
	for (int f = 0; f < frames; f++) {
		free(mtRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), .3f));
		p.control.z = seed + f;
		p.control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "built-in reflection composition");
		if (f == frames - 1) last = pixels(enc, scene);
	}
	return last;
}
static void mtComposed(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	int w = (int)scene.width, h = (int)scene.height;
	// A floor that does not reflect (quartz bricks, roughness .70: a soft highlight only) composes as with the switch off,
	// bit for bit.
	mtFloor(cells, gp->info[0], MT_QUARTZ_BRICKS, .3f);
	publish(g, cells, gp);
	float *off = mtCompose(s, g, enc, scene, depth, p, 0, 8, 70000), *on = mtCompose(s, g, enc, scene, depth, p, 1, 8, 70000);
	check(!memcmp(off, on, (size_t)w * h * 4 * sizeof(float)), "a floor of a class that does not reflect composes as with the switch off");
	free(off);
	free(on);
	// An iron floor reflects the lamp; nothing off the floor changes.
	mtFloor(cells, gp->info[0], MT_IRON, .3f);
	publish(g, cells, gp);
	off = mtCompose(s, g, enc, scene, depth, p, 0, 24, 71000);
	check(s->rough == NULL, "the switch off frees every rough-reflection resource");
	on = mtCompose(s, g, enc, scene, depth, p, 1, 24, 71000);
	float *opaque = mtRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), .3f);
	int floorPixels = 0, offFloorSame = 0, offFloor = 0, strong = 0, weak = 0;
	double strongOn = 0, strongOff = 0, weakOn = 0, weakOff = 0;
	double alpha = (double)mtRoughness[MT_IRON] * mtRoughness[MT_IRON], peak = 0;
	GiPixelParams full = p;
	full.screen.z = full.screen.x;
	full.screen.w = full.screen.y;
	double *reference = calloc((size_t)w * h, sizeof(double));
	for (int y = 0; y < h; y += 2)
		for (int x = 0; x < w; x += 2) {
			simd_double3 P, v;
			if (rrTexel(&full, opaque, w, x, y, &P, &v)) peak = fmax(peak, reference[y * w + x] = rrReference(P, v, alpha, &rrLamp, p.grid, 24));
		}
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = y * w + x;
			float pos[3];
			bool floorPixel = false;
			if (opaque[i] > 0) {
				wrUnproject(&p, x + .5f, y + .5f, opaque[i], pos);
				floorPixel = fabsf(pos[1] - (7 + p.grid.y)) < 1e-3f;
			}
			if (!floorPixel) {
				offFloor++;
				offFloorSame += !memcmp(off + 4 * i, on + 4 * i, 4 * sizeof(float));
				continue;
			}
			floorPixels++;
			// (the reference is drawn on every second pixel each way)
			if (x % 2 || y % 2) continue;
			double l1 = on[4 * i] + on[4 * i + 1] + on[4 * i + 2], l0 = off[4 * i] + off[4 * i + 1] + off[4 * i + 2];
			if (reference[i] > .2 * peak) {
				strong++;
				strongOn += l1;
				strongOff += l0;
			} else if (reference[i] < .02 * peak) {
				weak++;
				weakOn += l1;
				weakOff += l0;
			}
		}
	// The reflection is a layer that replaces part of the floor's raster look: where it shows the lamp the floor gains
	// against off, relative to where it shows none.
	double strongRatio = strongOn / strongOff, weakRatio = weakOn / weakOff;
	printf("MATERIALS_COMPOSE iron floor: %d floor pixels; on/off where the lamp's reflection is strong (%d) x%.3f, where it is weak (%d)"
	       " x%.3f; off the floor %d of %d unchanged\n", floorPixels, strong, strongRatio, weak, weakRatio, offFloorSame, offFloor);
	check(strong > 20 && weak > 20 && strongRatio > 1.05 * weakRatio, "an iron floor shows the lamp's reflection with no pack");
	check(offFloorSame == offFloor, "nothing off the floor changes");
	free(reference);
	free(opaque);
	free(off);
	free(on);
	// A rough dielectric, polished deepslate (F0 .04, roughness .55): its reflection replaces the class's Fresnel share of
	// the raster colour faded as the raster fades a rough dielectric's environment reflection (terrain_own.metal's
	// envRoughVis, 1 - smoothstep(.25, .72, roughness), .298 here). The composed frame is off x (1 - k) + the reflection,
	// and the lighting view (settings.y 1) shows the reflection alone, so k is (off + reflection - on) / off. The raster's
	// share for a labPBR dielectric is F_env x envRoughVis, F_env Lagarde's Fresnel at the view's cosine floored at .05 (the
	// cap of gi_rough_compose never binds for a dielectric); the median over the floor of k against it, at the usual pitch
	// and at a grazing view (pitch 4: the floor out to 16 blocks from an eye 1.5 above it, the view's cosine down to about
	// .09, as along a strip of polished stone), only pixels whose view cosine is under .2 counted there (the median: where
	// no texel of the plane covers a pixel, or the volume's edge fades it, the pass leaves the pixel alone).
	mtFloor(cells, gp->info[0], MT_POLISHED_DEEPSLATE, .3f);
	publish(g, cells, gp);
	float roughness = mtRoughness[MT_POLISHED_DEEPSLATE];
	double t = (roughness - .25) / (.72 - .25), fade = 1 - t * t * (3 - 2 * t);
	const float pitches[2] = {16, 4};
	for (int view = 0; view < 2; view++) {
		GiPixelParams at = p;
		rrView(&at, pitches[view]);
		off = mtCompose(s, g, enc, scene, depth, at, 0, 24, 72000);
		on = mtCompose(s, g, enc, scene, depth, at, 1, 24, 72000);
		GiPixelParams layerView = at;
		layerView.settings.y = 1;
		float *layer = mtCompose(s, g, enc, scene, depth, layerView, 1, 24, 72000);
		opaque = mtRaster(enc, s, scene, depth, &at, simd_mul(at.projection, at.view), .3f);
		double *shares = malloc((size_t)w * h * sizeof(double)), measured = 0, expected = 0, cosines = 0, reflected = 0,
		       offMean = 0, onMean = 0;
		int count = 0, covered = 0;
		for (int y = 0; y < h; y++)
			for (int x = 0; x < w; x++) {
				int i = y * w + x;
				if (opaque[i] <= 0 || off[4 * i] < 1e-3f) continue;
				float pos[3], front[3];
				wrUnproject(&at, x + .5f, y + .5f, opaque[i], pos);
				if (fabsf(pos[1] - (7 + at.grid.y)) >= 1e-3f) continue;
				wrUnproject(&at, x + .5f, y + .5f, 1, front);
				simd_double3 v = simd_normalize((simd_double3){front[0] - pos[0], front[1] - pos[1], front[2] - pos[2]});
				if (view == 1 && v.y >= .2) continue;
				double grazing = pow(1 - fmax(v.y, .05), 5), F = .04 + (fmax(1 - roughness, .04) - .04) * grazing;
				double k = (off[4 * i] + layer[4 * i] - on[4 * i]) / off[4 * i];
				shares[count++] = k / (F * fade);
				cosines += v.y;
				if (k > .01 * F * fade) {
					covered++;
					measured += k;
					expected += F * fade;
					reflected += layer[4 * i];
					offMean += off[4 * i];
					onMean += on[4 * i];
				}
			}
		qsort(shares, count, sizeof(double), mtCompareDouble);
		double share = count ? shares[count / 2] : 0;
		// (also the mean reflection and the composed floor off and on where the pass covers it, red channel, for comparison
		// between versions)
		printf("MATERIALS_COMPOSE polished deepslate floor, pitch %.0f: %d pixels, mean view cosine %.3f, median k / (F_env x envRoughVis)"
		       " %.4f (envRoughVis %.4f); where covered (%d) k mean %.4f against %.4f, reflection mean %.3g, composed off %.3g on %.3g\n",
		       pitches[view], count, count ? cosines / count : 0, share, fade, covered, covered ? measured / covered : 0,
		       covered ? expected / covered : 0, covered ? reflected / covered : 0, covered ? offMean / covered : 0,
		       covered ? onMean / covered : 0);
		check(count > (view ? 300 : 1000) && fabs(share - 1) < .03,
		      view ? "at a grazing view a rough dielectric replaces the raster's own share for a labPBR dielectric, no more"
		           : "a rough dielectric's reflection is faded by roughness as the raster's environment reflection is");
		free(shares);
		free(opaque);
		free(layer);
		free(off);
		free(on);
	}
	// The blur toward the ambient sky goes as far as the pixel is open to the sky: above, the air has no sky light (a roof, a
	// cave, the Nether) and the reflection is left as traced; with the air open to the sky (sky light 15) under the
	// fixture's black ambient sky it is that reflection times 1 - saturate(1.4 roughness) (.23), the same traced samples.
	{
		GiPixelParams layerView = p;
		rrView(&layerView, pitches[0]);
		layerView.settings.y = 1;
		float *roofed = mtCompose(s, g, enc, scene, depth, layerView, 1, 24, 72000);
		const int n = gp->info[0];
		for (int i = 0; i < n * n * n; i++)
			if (cells[i].albedo[3] == 0) cells[i].sky[0] = 1;
		publish(g, cells, gp);
		float *open = mtCompose(s, g, enc, scene, depth, layerView, 1, 24, 72000);
		opaque = mtRaster(enc, s, scene, depth, &layerView, simd_mul(layerView.projection, layerView.view), .3f);
		double *ratios = malloc((size_t)w * h * sizeof(double)), roofedMean = 0, openMean = 0;
		int count = 0;
		for (int y = 0; y < h; y++)
			for (int x = 0; x < w; x++) {
				int i = y * w + x;
				float pos[3];
				if (opaque[i] <= 0 || roofed[4 * i] < 1e-4f) continue;
				wrUnproject(&layerView, x + .5f, y + .5f, opaque[i], pos);
				if (fabsf(pos[1] - (7 + layerView.grid.y)) >= 1e-3f) continue;
				ratios[count++] = open[4 * i] / roofed[4 * i];
				roofedMean += roofed[4 * i];
				openMean += open[4 * i];
			}
		qsort(ratios, count, sizeof(double), mtCompareDouble);
		double ratio = count ? ratios[count / 2] : 0, expected = 1 - fmin(1.4 * roughness, 1);
		printf("MATERIALS_COMPOSE polished deepslate floor, pitch %.0f: reflection mean under a roof %.3g, open to the sky %.3g;"
		       " median open / roofed %.4f (expected %.4f), %d pixels\n", pitches[0], count ? roofedMean / count : 0,
		       count ? openMean / count : 0, ratio, expected, count);
		check(count > 1000 && fabs(ratio / expected - 1) < .02,
		      "a rough dielectric's reflection is blurred toward the ambient sky as far as it is open to the sky, and left as traced under a roof");
		free(ratios);
		free(opaque);
		free(roofed);
		free(open);
	}
	mc_gipixel_materials(s, 0);
}

// E: the room and the light block.
enum { MT_ROOM_LO = 3, MT_ROOM_HI = 29, MT_EMITTER_X = 16, MT_EMITTER_Y = 16, MT_EMITTER_Z = 6 };
static const simd_float4 mtRoomGrid = {-16.5f, -16.5f, -16.5f, 32};
// The texel colour (sRGB 188, linear about .5) and the mask: texels with u < .5 glow.
static float mtLinear(int c) {
	float s = c / 255.f;
	return s <= .04045f ? s / 12.92f : powf((s + .055f) / 1.055f, 2.4f);
}
static bool mtGlows(float u) { return u < .5f; }
// Face f's mapping from the block-local point to the texture (u, v), as ShadeGiTextures registers a full cube face; on the
// four faces whose u runs along x it runs toward -x, so every glowing half lies at x > .5 and the block's light moves +x.
static void mtFaceMapping(int f, simd_float4 *u, simd_float4 *v) {
	switch (f) {
	case 0: *u = (simd_float4){0, 0, 1, 0}; *v = (simd_float4){0, -1, 0, 1}; break;  // -X
	case 1: *u = (simd_float4){0, 0, -1, 1}; *v = (simd_float4){0, -1, 0, 1}; break; // +X
	case 2: *u = (simd_float4){-1, 0, 0, 1}; *v = (simd_float4){0, 0, -1, 1}; break; // -Y
	case 3: *u = (simd_float4){-1, 0, 0, 1}; *v = (simd_float4){0, 0, 1, 0}; break;  // +Y
	case 4: *u = (simd_float4){-1, 0, 0, 1}; *v = (simd_float4){0, -1, 0, 1}; break; // -Z
	default: *u = (simd_float4){-1, 0, 0, 1}; *v = (simd_float4){0, -1, 0, 1}; break; // +Z
	}
}
// Room walls (albedo `wall`) and the light block, masked (code 3) or uniform (code 1), emitting 1 in grey on average.
// Returns the scale the masked block carries.
static float mtRoom(GiState *g, GiCell *cells, GiParams *gp, float wall, bool masked) {
	int n = gp->info[0];
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = MT_ROOM_LO - 1; z <= MT_ROOM_HI; z++)
		for (int y = MT_ROOM_LO - 1; y <= MT_ROOM_HI; y++)
			for (int x = MT_ROOM_LO - 1; x <= MT_ROOM_HI; x++) {
				bool inside = x >= MT_ROOM_LO && x < MT_ROOM_HI && y >= MT_ROOM_LO && y < MT_ROOM_HI && z >= MT_ROOM_LO && z < MT_ROOM_HI;
				if (inside) continue;
				GiCell *c = cells + giIndex(x, y, z, n);
				c->albedo[0] = c->albedo[1] = c->albedo[2] = wall;
				c->albedo[3] = 1;
			}
	// Texture: 64 colour words, 16 mask words, a 64-entry CDF over the 8x8 texels, and the face metadata header.
	enum { words = 146 };
	uint32_t data[words] = {0};
	float lin = mtLinear(188), total = 0, mass[64];
	for (int i = 0; i < 64; i++) {
		data[i] = 0xff000000u | 188u << 16 | 188u << 8 | 188u;
		float u = (i % 8 + .5f) / 8;
		uint8_t byte = mtGlows(u) ? 255 : 0;
		data[64 + i / 4] |= (uint32_t)byte << (8 * (i % 4));
		mass[i] = byte / 255.f * sqrtf(3) * lin;
		total += mass[i];
	}
	double cumulative = 0;
	for (int i = 0; i < 64; i++) {
		cumulative += (63.0 / 64) * mass[i] / total + 1.0 / (64 * 64);
		float prefix = i == 63 ? 1 : (float)cumulative;
		memcpy(data + 80 + i, &prefix, 4);
	}
	data[144] = 81; // the CDF, 1-based
	GiDetail details[6];
	for (int f = 0; f < 6; f++) {
		details[f] = (GiDetail){.mean = {lin, lin, lin, 145}, .texture = {0, 8, 8, 65}};
		mtFaceMapping(f, &details[f].u, &details[f].v);
	}
	check(mc_gi_details(g, details, 6, data, words), "light block texture");
	GiCell *c = cells + giIndex(MT_EMITTER_X, MT_EMITTER_Y, MT_EMITTER_Z, n);
	c->albedo[0] = c->albedo[1] = c->albedo[2] = lin;
	c->albedo[3] = 1;
	for (int f = 0; f < 6; f++) {
		c->faces[f][0] = c->faces[f][1] = c->faces[f][2] = lin;
		c->faces[f][3] = 2 + f;
	}
	// ShadeGiMaterials: the uniform emission (1, grey) and one over the glowing faces' mean mask (half of each face glows).
	float scale = 2;
	for (int k = 0; k < 3; k++) c->emission[k] = 1;
	c->emission[3] = masked ? 3 : 1;
	c->sky[3] = masked ? scale : 0;
	publish(g, cells, gp);
	return scale;
}
// The raster of the room from the eye: walls and the light block, diffuse guides; the block's face has its texel colour
// with an unlit ratio of 1, and the raster shows it at MT_RASTER_GLOW.
// kind out: 0 wall, 1 the block's face; u out: the texture's u there.
#define MT_RASTER_GLOW .3125f
static void mtRoomRaster(Enc *enc, GiPixel *s, id<MTLTexture> scene, id<MTLTexture> depthTexture, const GiPixelParams *p,
                         simd_float4x4 viewProj, float wall, int *kind, float *uOut, float *depthOut) {
	int w = (int)scene.width, h = (int)scene.height;
	float eye[3], lin = mtLinear(188);
	_Float16 *material = calloc((size_t)w * h * 4, sizeof(_Float16)), *replaced = calloc((size_t)w * h * 4, sizeof(_Float16)),
	         *base = calloc((size_t)w * h * 4, sizeof(_Float16));
	wrEye(p, eye);
	double lo = MT_ROOM_LO, hi = MT_ROOM_HI;
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = y * w + x;
			float q[3];
			wrUnproject(p, x + .5f, y + .5f, .5f, q);
			double o[3], d[3], len = 0;
			for (int k = 0; k < 3; k++) {
				o[k] = eye[k] - p->grid[k];
				len += (d[k] = q[k] - eye[k]) * d[k];
			}
			len = sqrt(len);
			for (int k = 0; k < 3; k++) d[k] /= len;
			// The room's inside: the nearest wall plane ahead.
			double t = 1e30;
			int axis = 0, sign = 0;
			for (int k = 0; k < 3; k++) {
				if (fabs(d[k]) < 1e-12) continue;
				double plane = d[k] > 0 ? hi : lo, s0 = (plane - o[k]) / d[k];
				if (s0 > 0 && s0 < t) { t = s0; axis = k; sign = d[k] > 0 ? -1 : 1; }
			}
			kind[i] = 0;
			// The light block from outside.
			double t0 = -1e30, t1 = 1e30;
			int enter = 0;
			const int cell[3] = {MT_EMITTER_X, MT_EMITTER_Y, MT_EMITTER_Z};
			for (int k = 0; k < 3; k++) {
				if (fabs(d[k]) < 1e-12) { if (o[k] < cell[k] || o[k] > cell[k] + 1) t1 = -1; continue; }
				double a = (cell[k] - o[k]) / d[k], b = (cell[k] + 1 - o[k]) / d[k];
				if (fmin(a, b) > t0) { t0 = fmin(a, b); enter = k; }
				t1 = fmin(t1, fmax(a, b));
			}
			if (t1 >= t0 && t0 > 0 && t0 < t) {
				t = t0;
				axis = enter;
				sign = d[enter] > 0 ? -1 : 1;
				kind[i] = 1;
			}
			double hit[3];
			for (int k = 0; k < 3; k++) hit[k] = o[k] + d[k] * t;
			simd_float4 clip = simd_mul(viewProj, (simd_float4){hit[0] + p->grid.x, hit[1] + p->grid.y, hit[2] + p->grid.z, 1});
			depthOut[i] = clip.z / clip.w;
			int face = axis * 2 + (sign > 0 ? 1 : 0); // the outward (block) or inward (wall) normal's face
			uint16_t guide = (uint16_t)(((1u + (uint32_t)(axis * 2 + (sign < 0))) << 11) | 2047u);
			_Float16 *m = material + 4 * i, *r = replaced + 4 * i, *b = base + 4 * i;
			b[3] = 1;
			memcpy(m + 3, &guide, 2);
			uOut[i] = -1;
			if (kind[i] == 1) {
				simd_float4 u, v, local = {hit[0] - cell[0], hit[1] - cell[1], hit[2] - cell[2], 1};
				mtFaceMapping(face, &u, &v);
				uOut[i] = simd_dot(u, local);
				for (int k = 0; k < 3; k++) {
					m[k] = lin;
					b[k] = MT_RASTER_GLOW; // the raster's own face colour
				}
				r[3] = 1;
			} else {
				for (int k = 0; k < 3; k++) m[k] = wall;
			}
		}
	wrUpload(enc, depthTexture, depthOut);
	wrUpload(enc, s->rasterDepth, depthOut);
	rrUploadHalf(enc, s->material, material);
	rrUploadHalf(enc, s->replaced, replaced);
	rrUploadHalf(enc, scene, base);
	free(material);
	free(replaced);
	free(base);
}
static void mtSetView(GiPixelParams *p, simd_float4x4 view) {
	simd_float4x4 viewProj = simd_mul(p->projection, view);
	p->view = view;
	p->invViewProj = simd_inverse(viewProj);
	p->prevViewProj = viewProj;
}
// (d) The visible surface.
static void mtVisible(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                      GiParams *gp) {
	int w = (int)scene.width, h = (int)scene.height;
	mtSetView(&p, matrix_identity_float4x4); // looking -Z at the block
	int *kind = malloc((size_t)w * h * sizeof(int));
	float *u = malloc((size_t)w * h * sizeof(float)), *opaque = malloc((size_t)w * h * sizeof(float));
	float exposure = ((float *)testGpu.contents)[44];
	mc_gipixel_materials(s, 1);
	for (int masked = 0; masked < 2; masked++) {
		mtRoom(g, cells, gp, 0, masked);
		float *frame = NULL;
		for (int f = 0; f < 4; f++) {
			mtRoomRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), 0, kind, u, opaque);
			p.control.z = 80000 + f;
			p.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "light block resolve");
		}
		frame = pixels(enc, scene);
		// Uniform: compose adds the traced emission to the raster face (lin / lin x 1 x exposure). Masked: the same on the
		// glowing texels and nothing on the others (the mask only removes glow).
		int face = 0, ok = 0;
		double worst = 0, sum = 0;
		const bool keep = giAlso("lookemitters");
		for (int i = 0; i < w * h; i++) {
			if (kind[i] != 1 || fabsf(u[i] - .5f) < .03f || u[i] < .02f || u[i] > .98f) continue;
			// (with look.emitters on, GI_ALSO=lookemitters, every emitting full cube keeps the raster's face: no glow is added)
			float expected = MT_RASTER_GLOW + (!keep && (!masked || mtGlows(u[i])) ? exposure : 0);
			float got = (frame[4 * i] + frame[4 * i + 1] + frame[4 * i + 2]) / 3;
			face++;
			sum += got;
			double e = fabs(got / expected - 1);
			worst = fmax(worst, e);
			ok += e < 2e-3;
		}
		printf("MATERIALS_VISIBLE %s block: %d face pixels, %d within 0.2%% of %s (worst %.5f; mean %.4f, raster face %.4f, glow %.4f)\n",
		       masked ? "masked" : "uniform", face, ok,
		       keep ? "the raster's own face" : masked ? "the uniform glow on its glowing texels only" : "the raster plus the uniform glow", worst,
		       face ? sum / face : 0, (double)MT_RASTER_GLOW, (double)exposure);
		check(face > 100 && ok == face, keep ? "with look.emitters on, an emitting block keeps the raster's own face"
		                                : masked ? "a block with a built-in mask shows the switch-off glow on its glowing texels only"
		                                       : "a uniform block shows its uniform glow");
		free(frame);
	}
	mc_gipixel_materials(s, 0);
	free(kind);
	free(u);
	free(opaque);
}
// (e) The room's light.
static void mtRoomLight(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                        GiParams *gp) {
	int w = (int)scene.width, h = (int)scene.height;
	mtSetView(&p, matrix_identity_float4x4); // looking -Z: the block three blocks before the far wall
	int *kind = malloc((size_t)w * h * sizeof(int));
	float *u = malloc((size_t)w * h * sizeof(float)), *opaque = malloc((size_t)w * h * sizeof(float));
	const int frames = 96;
	double mean[2], se[2], centroid[2];
	mc_gipixel_materials(s, 1);
	for (int masked = 0; masked < 2; masked++) {
		mtRoom(g, cells, gp, .5f, masked);
		mtRoomRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), .5f, kind, u, opaque);
		double sum = 0, sum2 = 0, cx = 0, cw = 0;
		for (int f = 0; f < frames; f++) {
			p.control.z = 90000 + f;
			p.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "room resolve");
			float *raw = pixels(enc, s->raw);
			GiPixelParams packed = rrPacked(s, p);
			double frameSum = 0;
			int count = 0;
			for (int ty = 0; ty < s->h; ty++)
				for (int tx = 0; tx < s->w; tx++) {
					int rx = (int)fminf((tx + .5f) * packed.screen.x / packed.screen.z, packed.screen.x - 1);
					int ry = (int)fminf((ty + .5f) * packed.screen.y / packed.screen.w, packed.screen.y - 1);
					float pos[3];
					wrUnproject(&p, rx + .5f, ry + .5f, opaque[ry * w + rx], pos);
					if (fabsf(pos[2] - (MT_ROOM_LO + p.grid.z)) > 1e-3f) continue; // the far wall only
					float *t = raw + 4 * (ty * s->w + tx);
					if (t[3] < .5f) continue;
					double l = (t[0] + t[1] + t[2]) / 3;
					frameSum += l;
					count++;
					// The centroid over the patch the block lights directly (within 3 blocks of it), where bounced light,
					// which a mask moves far less, does not dilute the shift.
					if (fabsf(pos[0]) < 3 && fabsf(pos[1]) < 3) {
						cx += l * pos[0];
						cw += l;
					}
				}
			free(raw);
			double fm = frameSum / count;
			sum += fm;
			sum2 += fm * fm;
		}
		mean[masked] = sum / frames;
		se[masked] = sqrt(fmax(sum2 / frames - mean[masked] * mean[masked], 0) / (frames - 1));
		centroid[masked] = cx / cw;
	}
	mc_gipixel_materials(s, 0);
	double ratio = mean[1] / mean[0], tolerance = fmax(.02, 3 * sqrt(se[0] * se[0] / (mean[0] * mean[0]) + se[1] * se[1] / (mean[1] * mean[1])));
	printf("MATERIALS_ROOM far wall: uniform %.6f (se %.6f), masked %.6f (se %.6f), ratio %.4f (tolerance %.4f); light centroid x"
	       " uniform %.3f, masked %.3f (glowing half toward +x)\n", mean[0], se[0], mean[1], se[1], ratio, tolerance, centroid[0], centroid[1]);
	check(fabs(ratio - 1) <= tolerance, "the mask moves the room's light without changing its amount");
	check(centroid[1] - centroid[0] > .03, "the far wall's light comes from the glowing half of the block's face");
	free(kind);
	free(u);
	free(opaque);
}

// GI_MATERIALS_PNG=<prefix>: composed frames for the eye.
static void mtPictures(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp, const char *prefix) {
	const int classes[3] = {MT_SMOOTH_QUARTZ, MT_IRON, MT_CAST_IRON};
	const char *names[3] = {"quartz", "iron", "castiron"};
	char path[1024];
	for (int c = 0; c < 3; c++) {
		mtFloor(cells, gp->info[0], classes[c], .3f);
		publish(g, cells, gp);
		for (int on = 0; on < 2; on++) {
			if (c > 0 && !on) continue;
			float *frame = mtCompose(s, g, enc, scene, depth, p, on, 64, 95000 + 100 * c);
			snprintf(path, sizeof path, "%s-%s-%s.png", prefix, on ? names[c] : "floor", on ? "on" : "off");
			rrSavePng(path, frame, (int)scene.width, (int)scene.height);
			free(frame);
		}
	}
	int w = (int)scene.width, h = (int)scene.height;
	GiPixelParams q = p;
	q.grid = mtRoomGrid;
	mtSetView(&q, matrix_identity_float4x4);
	int *kind = malloc((size_t)w * h * sizeof(int));
	float *u = malloc((size_t)w * h * sizeof(float)), *opaque = malloc((size_t)w * h * sizeof(float));
	for (int masked = 0; masked < 2; masked++) {
		mc_gipixel_materials(s, masked);
		mtRoom(g, cells, gp, .5f, masked);
		for (int f = 0; f < 64; f++) {
			mtRoomRaster(enc, s, scene, depth, &q, simd_mul(q.projection, q.view), .5f, kind, u, opaque);
			q.control.z = 96000 + f;
			q.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &q) >= 1, "picture resolve");
		}
		float *frame = pixels(enc, scene);
		snprintf(path, sizeof path, "%s-block-%s.png", prefix, masked ? "masked" : "uniform");
		rrSavePng(path, frame, w, h);
		free(frame);
	}
	mc_gipixel_materials(s, 0);
	free(kind);
	free(u);
	free(opaque);
}

static float mtEmitterLinear(bool front, int i, int channel); // (the emitter textures, below)
static bool mtEmitterFront;
// Scenes of solid cells seen from the eye: a voxel walk to the first cell with albedo.w == 1. Returns the cell index or -1,
// the distance, and the face entered (axis, sign of its normal).
static int mtWalk(const GiCell *cells, int n, simd_float4 grid, const double eye[3], const double d[3], double *tHit, int *axisOut,
                  int *signOut) {
	double o[3];
	int c[3], step[3];
	double next[3], delta[3];
	for (int k = 0; k < 3; k++) {
		o[k] = eye[k] - grid[k];
		c[k] = (int)floor(o[k]);
		step[k] = d[k] > 0 ? 1 : -1;
		delta[k] = fabs(d[k]) < 1e-12 ? 1e30 : fabs(1 / d[k]);
		next[k] = fabs(d[k]) < 1e-12 ? 1e30 : ((d[k] > 0 ? c[k] + 1 - o[k] : o[k] - c[k]) * delta[k]);
	}
	double t = 0;
	int axis = -1;
	for (int i = 0; i < 4 * n; i++) {
		if (c[0] < 0 || c[1] < 0 || c[2] < 0 || c[0] >= n || c[1] >= n || c[2] >= n) return -1;
		int index = giIndex(c[0], c[1], c[2], n);
		if (axis >= 0 && cells[index].albedo[3] == 1) {
			*tHit = t;
			*axisOut = axis;
			*signOut = -step[axis];
			return index;
		}
		axis = next[0] < next[1] ? (next[0] < next[2] ? 0 : 2) : (next[1] < next[2] ? 1 : 2);
		t = next[axis];
		next[axis] += delta[axis];
		c[axis] += step[axis];
	}
	return -1;
}
// The block light 15 a full-bright block's raster face is lit by (a warm stand-in for the mod's block light colour), strong
// enough that the raster's magma face is brighter than its traced glow, as in game, where magma emits only light level 3.
static const float MT_FULL_BRIGHT[3] = {4.f, 3.12f, 2.24f};
// The raster of a cell scene: diffuse guides on every face, the cell's colour as albedo, the raster's sun on the base colour
// (albedo x sun x cos, unshadowed; the traced sky and bounce come from the resolve). Emitting cells show their colour at
// MT_RASTER_GLOW. Fills cellOut (hit cell or -1) and positionOut (camera-relative hit point).
static void mtCellRaster(Enc *enc, GiPixel *s, id<MTLTexture> scene, id<MTLTexture> depthTexture, const GiPixelParams *p, const GiCell *cells,
                         int n, int *cellOut, float *positionOut, int *texelOut) {
	int w = (int)scene.width, h = (int)scene.height;
	float eye[3], *depth = calloc((size_t)w * h, sizeof(float));
	simd_float4x4 viewProj = simd_mul(p->projection, p->view);
	_Float16 *material = calloc((size_t)w * h * 4, sizeof(_Float16)), *replaced = calloc((size_t)w * h * 4, sizeof(_Float16)),
	         *base = calloc((size_t)w * h * 4, sizeof(_Float16));
	wrEye(p, eye);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = y * w + x;
			float q[3];
			wrUnproject(p, x + .5f, y + .5f, .5f, q);
			double e[3] = {eye[0], eye[1], eye[2]}, d[3], len = 0, t;
			for (int k = 0; k < 3; k++) len += (d[k] = q[k] - eye[k]) * d[k];
			len = sqrt(len);
			for (int k = 0; k < 3; k++) d[k] /= len;
			int axis, sign, hit = mtWalk(cells, n, p->grid, e, d, &t, &axis, &sign);
			_Float16 *m = material + 4 * i, *r = replaced + 4 * i, *b = base + 4 * i;
			b[3] = 1;
			cellOut[i] = hit;
			if (texelOut) texelOut[i] = -1;
			if (hit < 0) {
				b[0] = .02f, b[1] = .03f, b[2] = .05f;
				continue;
			}
			float pos[3];
			for (int k = 0; k < 3; k++) positionOut[3 * i + k] = pos[k] = (float)(e[k] + d[k] * t);
			simd_float4 clip = simd_mul(viewProj, (simd_float4){pos[0], pos[1], pos[2], 1});
			depth[i] = clip.z / clip.w;
			uint16_t guide = (uint16_t)(((1u + (uint32_t)(axis * 2 + (sign < 0))) << 11) | 2047u);
			memcpy(m + 3, &guide, 2);
			const GiCell *c = cells + hit;
			float cosine = fmaxf(0, sign * p->lightDir[axis]);
			bool emits = c->emission[0] + c->emission[1] + c->emission[2] > 0;
			int texel = -1;
			bool edge = false, stone = false;
			if (emits) {
				int cx = hit % n, cy = hit / n % n, cz = hit / (n * n), face = axis * 2 + (sign > 0);
				simd_float4 u, v, local = {pos[0] - p->grid.x - cx, pos[1] - p->grid.y - cy, pos[2] - p->grid.z - cz, 1};
				mtFaceMapping(face, &u, &v);
				int tx = (int)fminf(fmaxf(simd_dot(u, local), 0) * 8, 7), ty = (int)fminf(fmaxf(simd_dot(v, local), 0) * 8, 7);
				float fu = simd_dot(u, local) * 8 - floorf(simd_dot(u, local) * 8), fv = simd_dot(v, local) * 8 - floorf(simd_dot(v, local) * 8);
				edge = fminf(fminf(fu, 1 - fu), fminf(fv, 1 - fv)) < .15f; // (a texel boundary: left out of the face comparison)
				for (int k = 0; k < 3; k++) edge |= local[k] < -.01f || local[k] > 1.01f; // (a grazing ray the walk placed off the face)
				texel = tx + 8 * ty;
				// (the furnace-like block wears its fire texture on its front face alone, stone elsewhere, as a furnace's
				// top and sides do; an early version classified every face by the front's texture)
				if (mtEmitterFront && face != 5) stone = true;
			}
			// A block vanilla draws full-bright (sky.y's fraction at least 64 / 128, magma) has its raster face lit at block
			// light 15 whatever surrounds it; as in game, that block light is in the replaced term the trace takes away.
			bool fullBright = c->sky[1] - floorf(c->sky[1]) >= .5f;
			for (int k = 0; k < 3; k++) {
				m[k] = texel >= 0 ? mtEmitterLinear(mtEmitterFront, stone ? 0 : texel, k) : c->albedo[k];
				b[k] = texel >= 0 ? .05f * m[k] : c->albedo[k] * p->sun[k] * cosine;
				if (fullBright) r[k] = m[k] * MT_FULL_BRIGHT[k], b[k] += r[k];
			}
			if (texelOut) texelOut[i] = edge || stone ? -1 : texel;
			r[3] = 1;
		}
	wrUpload(enc, depthTexture, depth);
	wrUpload(enc, s->rasterDepth, depth);
	rrUploadHalf(enc, s->material, material);
	rrUploadHalf(enc, s->replaced, replaced);
	rrUploadHalf(enc, scene, base);
	free(depth);
	free(material);
	free(replaced);
	free(base);
}
static void mtHsv(const double rgb[3], double hsv[3]) {
	double mx = fmax(rgb[0], fmax(rgb[1], rgb[2])), mn = fmin(rgb[0], fmin(rgb[1], rgb[2])), c = mx - mn, hue = 0;
	if (c > 0) {
		if (mx == rgb[0]) hue = fmod((rgb[1] - rgb[2]) / c + 6, 6);
		else if (mx == rgb[1]) hue = (rgb[2] - rgb[0]) / c + 2;
		else hue = (rgb[0] - rgb[1]) / c + 4;
	}
	hsv[0] = 60 * hue;
	hsv[1] = mx > 0 ? c / mx : 0;
	hsv[2] = mx;
}
// (f) A row of iron, gold and copper blocks (their vanilla textures' mean linear colours) on a white floor by day, sun and
// sky: each block's mean composed colour with the switch on stays the block's colour with the switch off (hue within 8
// degrees, saturation at least 0.75 of off, value within -20% and +35%), and the reflection shows (the colour changes).
static const float mtRowColour[3][3] = {{.723f, .723f, .723f}, {.93f, .65f, .06f}, {.541f, .154f, .084f}};
static const int mtRowClass[3] = {MT_IRON, 17, 18}; // iron, gold, copper
static void mtRowScene(GiCell *cells, int n) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				if (y <= 5) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .8f;
					c->albedo[3] = 1;
				} else c->sky[0] = 1;
			}
	for (int b = 0; b < 3; b++) {
		GiCell *c = cells + giIndex(13 + 3 * b, 6, 12, n);
		memcpy(c->albedo, mtRowColour[b], sizeof(mtRowColour[b]));
		c->albedo[3] = 1;
		c->sky[0] = 0;
		c->sky[1] = 100 + mtRowClass[b] / 128.f;
	}
}
static void mtRowParams(GiPixelParams *p) {
	p->grid = (simd_float4){-16.5f, -8.2f, -20.5f, 32};
	p->sun = (simd_float4){3, 2.9f, 2.7f, 0};
	p->sky = (simd_float4){.35f, .42f, .55f, 0};
	simd_float3 l = simd_normalize((simd_float3){.35f, .8f, .5f});
	p->lightDir = (simd_float4){l.x, l.y, l.z, 1};
	mtSetView(p, wrPitch(18));
}
static float *mtRowFrame(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, int on,
                         const GiCell *cells, int n, int *cell, float *position) {
	mc_gipixel_materials(s, on);
	for (int f = 0; f < 48; f++) {
		mtCellRaster(enc, s, scene, depth, &p, cells, n, cell, position, NULL);
		p.control.z = 97000 + f;
		p.control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "block row resolve");
	}
	mc_gipixel_materials(s, 0);
	return pixels(enc, scene);
}
static void mtRow(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                  GiParams *gp, const char *png) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	mtRowScene(cells, n);
	publish(g, cells, gp);
	mtRowParams(&p);
	int *cell = malloc((size_t)w * h * sizeof(int));
	float *position = malloc((size_t)w * h * 3 * sizeof(float));
	float *frame[2];
	for (int on = 0; on < 2; on++) frame[on] = mtRowFrame(s, g, enc, scene, depth, p, on, cells, n, cell, position);
	for (int b = 0; b < 3; b++) {
		int target = giIndex(13 + 3 * b, 6, 12, n), count = 0;
		double mean[2][3] = {{0}}, hsv[2][3], change = 0;
		for (int i = 0; i < w * h; i++) {
			if (cell[i] != target) continue;
			count++;
			for (int on = 0; on < 2; on++)
				for (int k = 0; k < 3; k++) mean[on][k] += frame[on][4 * i + k];
			for (int k = 0; k < 3; k++) change += fabs(frame[1][4 * i + k] - frame[0][4 * i + k]);
		}
		for (int on = 0; on < 2; on++) {
			for (int k = 0; k < 3; k++) mean[on][k] /= count;
			mtHsv(mean[on], hsv[on]);
		}
		double dh = fabs(hsv[1][0] - hsv[0][0]);
		dh = fmin(dh, 360 - dh);
		double sat = hsv[0][1] > .05 ? hsv[1][1] / hsv[0][1] : 1, value = hsv[1][2] / hsv[0][2];
		bool grey = hsv[0][1] < .05;
		printf("MATERIALS_ROW %s: %d pixels, off (%.4f %.4f %.4f) hue %.1f sat %.3f value %.4f; on (%.4f %.4f %.4f) hue %.1f sat %.3f"
		       " value %.4f; hue %.1f deg, saturation x%.3f, value x%.3f, mean change %.4f\n", (const char *[]){"iron", "gold", "copper"}[b], count,
		       mean[0][0], mean[0][1], mean[0][2], hsv[0][0], hsv[0][1], hsv[0][2], mean[1][0], mean[1][1], mean[1][2], hsv[1][0], hsv[1][1],
		       hsv[1][2], dh, sat, value, change / (3.0 * count));
		check(count > 200, "the block row is in view");
		check(grey || dh <= 8, "a metal block keeps its hue with the switch on (within 8 degrees)");
		check(grey ? hsv[1][1] < .08 : sat >= .75, "a metal block keeps its saturation with the switch on (at least 0.75 of off)");
		check(value >= .8 && value <= 1.35, "a metal block keeps its brightness with the switch on (within -20% and +35%)");
		check(change / (3.0 * count) > 1e-3, "the reflection shows on the block");
	}
	if (png) {
		char path[1024];
		snprintf(path, sizeof path, "%s-row-off.png", png);
		rrSavePng(path, frame[0], w, h);
		snprintf(path, sizeof path, "%s-row-on.png", png);
		rrSavePng(path, frame[1], w, h);
	}
	free(frame[0]);
	free(frame[1]);
	free(cell);
	free(position);
}

// (g) The light an emitter casts, switch on (a built-in mask) against off (the uniform emitter), at night. A furnace-like
// block on a floor whose front (+Z) face glows on 12 of its 64 texels and whose other faces have no mask, free-standing
// and set in a wall (left, right, behind and above solid); and a magma-like floor (every face glows on a checker of 28
// of 64 texels) in a closed room. The floor's mean raw light one and four blocks in front of the furnace, and the room's
// far wall over the magma, with the switch on must be off's within 10% in luminance and in each channel's share.
// The texel at a texture position: glowing (fire or crack) and its sRGB colour.
static bool mtEmitterGlows(bool front, int i) {
	int x = i % 8, y = i / 8;
	return front ? (y >= 5 && x >= 2 && x <= 5) : ((x + y) % 2 == 0 && (x * 3 + y) % 8 != 0);
}
static uint32_t mtEmitterSrgb(bool front, int i) {
	return mtEmitterGlows(front, i) ? 0xffa040u : front ? (120u << 16 | 120u << 8 | 120u) : (60u << 16 | 20u << 8 | 20u);
}
static float mtEmitterLinear(bool front, int i, int channel) { return mtLinear((int)(mtEmitterSrgb(front, i) >> (16 - 8 * channel)) & 255); }
static float mtEmitterMean(bool front, int channel) {
	float sum = 0;
	for (int i = 0; i < 64; i++) sum += mtEmitterLinear(front, i, channel);
	return sum / 64;
}
static bool mtEmitterFront = true; // the texture mtEmitterTexture set last, for the raster
static void mtEmitterTexture(GiState *g, bool front, int *glowTexels) {
	enum { words = 146 };
	uint32_t data[words] = {0};
	float mass[64], total = 0, mean[3] = {mtEmitterMean(front, 0), mtEmitterMean(front, 1), mtEmitterMean(front, 2)};
	int glow = 0;
	mtEmitterFront = front;
	for (int i = 0; i < 64; i++) {
		bool on = mtEmitterGlows(front, i);
		data[i] = 0xff000000u | mtEmitterSrgb(front, i);
		data[64 + i / 4] |= (uint32_t)(on ? 255 : 0) << (8 * (i % 4));
		mass[i] = on ? 1 : 0;
		total += mass[i];
		glow += on;
	}
	double cumulative = 0;
	for (int i = 0; i < 64; i++) {
		cumulative += (63.0 / 64) * mass[i] / total + 1.0 / (64 * 64);
		float prefix = i == 63 ? 1 : (float)cumulative;
		memcpy(data + 80 + i, &prefix, 4);
	}
	data[144] = 81;
	GiDetail details[12];
	for (int f = 0; f < 6; f++) {
		// details 0-5 carry the mask, 6-11 the same colours without one
		details[f] = (GiDetail){.mean = {mean[0], mean[1], mean[2], 145}, .texture = {0, 8, 8, 65}};
		details[6 + f] = (GiDetail){.mean = {mean[0], mean[1], mean[2], 0}, .texture = {0, 8, 8, 0}};
		mtFaceMapping(f, &details[f].u, &details[f].v);
		mtFaceMapping(f, &details[6 + f].u, &details[6 + f].v);
	}
	check(mc_gi_details(g, details, 12, data, words), "emitter textures");
	*glowTexels = glow;
}
static void mtEmitterCell(GiCell *c, const float colour[3], bool masked, bool frontOnly, int glowTexels) {
	for (int k = 0; k < 3; k++) c->albedo[k] = mtEmitterMean(frontOnly, k);
	c->albedo[3] = 1;
	for (int f = 0; f < 6; f++) {
		for (int k = 0; k < 3; k++) c->faces[f][k] = c->albedo[k];
		c->faces[f][3] = 2 + (frontOnly && f != 5 ? 6 + f : f);
	}
	for (int k = 0; k < 3; k++) c->emission[k] = colour[k];
	c->emission[3] = masked ? 3 : 1;
	c->sky[3] = masked ? 64.f / glowTexels : 0; // ShadeGiMaterials: one over the glowing faces' mean mask
	// The magma-like block is drawn full-bright as vanilla draws magma (BlockState.emissiveRendering): block state id 0, class
	// 0, plus the 64 / 128 ShadeGiSurfaces.encode adds; mtCellRaster lights its raster face at MT_FULL_BRIGHT.
	if (!frontOnly) c->sky[1] = .5f;
}
static double mtLuma(const double v[3]) { return .2126 * v[0] + .7152 * v[1] + .0722 * v[2]; }
// The mean raw light over the trace texels whose surface point lies in a box (camera-relative), over frames.
static void mtCastMeasure(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          const GiCell *cells, int n, const float boxes[][6], int count, double out[][3], float **composed, int *texel) {
	int w = (int)scene.width, h = (int)scene.height;
	int *cell = malloc((size_t)w * h * sizeof(int));
	float *position = malloc((size_t)w * h * 3 * sizeof(float));
	mtCellRaster(enc, s, scene, depth, &p, cells, n, cell, position, texel);
	int *texels = calloc(count, sizeof(int));
	for (int b = 0; b < count; b++) out[b][0] = out[b][1] = out[b][2] = 0;
	const int frames = 64;
	GiPixelParams packed = rrPacked(s, p);
	for (int f = 0; f < frames; f++) {
		p.control.z = 98000 + f;
		p.control.w = f == 0;
		// (composition writes over the scene: give each frame the raster's colour again when the frame is wanted)
		if (composed && f > 0) mtCellRaster(enc, s, scene, depth, &p, cells, n, cell, position, texel);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "cast light resolve");
		if (composed && f == frames - 1) *composed = pixels(enc, scene);
		float *raw = pixels(enc, s->raw);
		for (int ty = 0; ty < s->h; ty++)
			for (int tx = 0; tx < s->w; tx++) {
				int rx = (int)fminf((tx + .5f) * packed.screen.x / packed.screen.z, packed.screen.x - 1);
				int ry = (int)fminf((ty + .5f) * packed.screen.y / packed.screen.w, packed.screen.y - 1);
				int i = ry * w + rx;
				float *t = raw + 4 * (ty * s->w + tx);
				if (cell[i] < 0 || t[3] < .5f) continue;
				const float *q = position + 3 * i;
				for (int b = 0; b < count; b++) {
					const float *box = boxes[b];
					if (q[0] < box[0] || q[0] > box[3] || q[1] < box[1] || q[1] > box[4] || q[2] < box[2] || q[2] > box[5]) continue;
					for (int k = 0; k < 3; k++) out[b][k] += t[k];
					if (f == 0) texels[b]++;
				}
			}
		free(raw);
	}
	for (int b = 0; b < count; b++) {
		check(texels[b] > 20, "the measured patch is in view");
		for (int k = 0; k < 3; k++) out[b][k] /= (double)texels[b] * frames;
	}
	free(texels);
	free(cell);
	free(position);
}
static void mtCompare(const char *what, const double off[3], const double on[3], bool judged) {
	double lo = mtLuma(off), ln = mtLuma(on), worstShare = 0;
	for (int k = 0; k < 3; k++) {
		double so = off[k] / (off[0] + off[1] + off[2]), sn = on[k] / (on[0] + on[1] + on[2]);
		worstShare = fmax(worstShare, fabs(sn / so - 1));
	}
	printf("MATERIALS_CAST %s: off (%.5f %.5f %.5f) on (%.5f %.5f %.5f) luminance x%.3f, worst channel share x%.3f%s\n", what, off[0], off[1],
	       off[2], on[0], on[1], on[2], ln / lo, 1 + worstShare, judged ? "" : " (reported)");
	check(worstShare <= .10, "a masked block's light keeps the uniform block's colour within 10% in each channel's share");
	if (!judged) return;
	check(fabs(ln / lo - 1) <= .10, "the light a masked block casts matches the uniform block's within 10%");
}
// The visible face of a masked emitter against the uniform one (switch off): the mean over its pixels, over its glowing
// texels and over the rest. The glowing texels show what they showed off (within 5%; 20% on the furnace, whose fire also takes
// more light from the floor in front, which its low fire lights more); the others lose their glow and are
// lit like any surface (darker than off, and at least three times darker than the glowing ones on magma); the face's mean
// is reported against off, and on magma, where the crust glowed little off, must stay within 10% of it.
static void mtFaceLook(const char *what, bool front, float *const frame[2], const int *texel, int pixels, bool wholeFace) {
	double sum[2][3] = {{0}}, channel[2][3] = {{0}};
	int count[3] = {0};
	for (int i = 0; i < pixels; i++) {
		if (texel[i] < 0) continue;
		int kind = mtEmitterGlows(front, texel[i]) ? 1 : 2;
		count[0]++;
		count[kind]++;
		for (int on = 0; on < 2; on++) {
			double l = (frame[on][4 * i] + frame[on][4 * i + 1] + frame[on][4 * i + 2]) / 3;
			sum[on][0] += l;
			sum[on][kind] += l;
			for (int k = 0; k < 3; k++) channel[on][k] += frame[on][4 * i + k];
		}
	}
	for (int on = 0; on < 2; on++)
		for (int k = 0; k < 3; k++) sum[on][k] /= fmax(count[k], 1);
	// (the red channel's share of the face: how red it reads)
	double red[2] = {channel[0][0] / fmax(channel[0][0] + channel[0][1] + channel[0][2], 1e-9),
	                 channel[1][0] / fmax(channel[1][0] + channel[1][1] + channel[1][2], 1e-9)};
	printf("MATERIALS_FACE %s: %d pixels; face mean off %.4f on %.4f (x%.3f); glowing texels off %.4f on %.4f (x%.3f); others off %.4f on %.4f"
	       " (x%.3f); red share off %.3f on %.3f\n", what, count[0], sum[0][0], sum[1][0], sum[1][0] / sum[0][0], sum[0][1], sum[1][1],
	       sum[1][1] / sum[0][1], sum[0][2], sum[1][2], sum[1][2] / sum[0][2], red[0], red[1]);
	check(count[1] > 6 && count[2] > 6, "the emitter's face is in view");
	// The magma-like block is drawn full-bright (mtEmitterCell), as vanilla draws magma: its raster face is lit at block light
	// 15 whatever its own level, so look.emitters leaves it to the trace and the checks below hold with it on as off: with
	// both switches on magma's face is the materials' alone (cracks glowing, crust lit, within 10% of the plain traced face).
	if (giAlso("lookemitters") && front) {
		// With look.emitters on (GI_ALSO=lookemitters) an emitting cube's visible face is the raster's with the materials on or
		// off: look.emitters keeps the author's face colour and wins on the visible face (the light it casts is the materials').
		check(fabs(sum[1][0] / sum[0][0] - 1) <= .01, "with look.emitters on, a masked emitter's face is the raster's as with the switch off");
		return;
	}
	if (giAlso("lookemitters"))
		check(sum[1][2] < .5 * sum[0][2], "with look.emitters on, magma (drawn full-bright) keeps its dark crust: its face is not the raster's");
	// (the glow is the same; a furnace's fire also picks up more light from the floor its low fire lights more brightly)
	check(fabs(sum[1][1] / sum[0][1] - 1) <= (front ? .2 : .05), "a masked emitter's glowing texels look as with the switch off (within 5%, 20% on a furnace)");
	check(sum[1][2] < sum[0][2], "its other texels no longer glow");
	if (!front) check(sum[1][1] > 3 * sum[1][2], "magma's cracks stay at least three times brighter than its crust");
	if (wholeFace) check(fabs(sum[1][0] / sum[0][0] - 1) <= .10, "magma's face stays within 10% of its switch-off look");
}
static void mtCast(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp) {
	int n = gp->info[0], glow;
	p.sun = p.sky = (simd_float4){0};
	mc_gipixel_materials(s, 1);
	// The furnace: on the floor at (16, 6, 12), front +Z. (1) The floor in front, seen from behind and above, free-standing
	// and in a wall: the fire is low in the face, so with the mask the floor next to it gets more and the floor farther off
	// less than from the uniform face (reported, not judged); in a wall the furnace casts what it casts free-standing.
	// (2) A wall facing the front two and five blocks off, at the furnace's height, seen over the furnace: judged.
	const float furnace[3] = {1.8f, 1.44f, 1.08f};
	const simd_float4x4 turn = {.columns = {{-1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, -1, 0}, {0, 0, 0, 1}}};
	double floorLight[2][2][2][3]; // [wall][masked][patch]
	int w = (int)scene.width, h = (int)scene.height, *faceTexel = malloc((size_t)w * h * sizeof(int));
	float *faceFrame[2] = {NULL, NULL}, *farFrame[2] = {NULL, NULL};
	int *farTexel = malloc((size_t)w * h * sizeof(int));
	for (int view = 0; view < 5; view++) {
		// views 0 and 1: the floor in front, free-standing and in a wall; 2 and 3: the wall it faces; 4: its face up close
		int wall = view == 1, facing = view == 2 ? 2 : view == 3 ? 5 : 0;
		double light[2][2][3];
		if (view == 4) {
			p.grid = (simd_float4){-16.5f, -6.6f, -15.5f, 32};
			mtSetView(&p, matrix_identity_float4x4);
		} else if (facing) {
			p.grid = (simd_float4){-16.5f, -11.5f, -8.5f, 32};
			mtSetView(&p, simd_mul(wrPitch(32), turn));
		} else {
			p.grid = (simd_float4){-16.5f, -9.5f, -21.5f, 32};
			mtSetView(&p, wrPitch(28));
		}
		float wz = 13 + facing - 8.5f;
		const float floorPatches[2][6] = {{-.4f, -3.6f, -8.5f, .4f, -3.4f, -7.6f}, {-.4f, -3.6f, -5.5f, .4f, -3.4f, -4.6f}};
		const float wallPatch[1][6] = {{-.4f, -5.4f, wz - .1f, .4f, -4.6f, wz + .1f}};
		for (int masked = 0; masked < 2; masked++) {
			mtEmitterTexture(g, true, &glow);
			memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
			for (int z0 = 0; z0 < n; z0++)
				for (int y = 0; y < n; y++)
					for (int x = 0; x < n; x++) {
						bool solid = y <= 5 || (facing && z0 == 13 + facing && y <= 9 && x >= 10 && x <= 22);
						if (!solid) continue;
						GiCell *c = cells + giIndex(x, y, z0, n);
						c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
						c->albedo[3] = 1;
					}
			if (wall) {
				const int around[4][3] = {{15, 6, 12}, {17, 6, 12}, {16, 6, 11}, {16, 7, 12}};
				for (int k = 0; k < 4; k++) {
					GiCell *c = cells + giIndex(around[k][0], around[k][1], around[k][2], n);
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
					c->albedo[3] = 1;
				}
			}
			mtEmitterCell(cells + giIndex(16, 6, 12, n), furnace, masked, true, glow);
			publish(g, cells, gp);
			if (view == 4) mtCastMeasure(s, g, enc, scene, depth, p, cells, n, wallPatch, 0, light[masked], &faceFrame[masked], faceTexel);
			else if (facing) mtCastMeasure(s, g, enc, scene, depth, p, cells, n, wallPatch, 1, light[masked], NULL, NULL);
			else {
				mtCastMeasure(s, g, enc, scene, depth, p, cells, n, floorPatches, 2, light[masked], view == 0 ? &farFrame[masked] : NULL,
				              view == 0 ? farTexel : NULL);
				memcpy(floorLight[wall][masked], light[masked], sizeof(light[masked]));
			}
		}
		char what[96];
		if (view == 4) continue;
		if (facing) {
			snprintf(what, sizeof what, "furnace free-standing, the wall it faces %d blocks off", facing);
			mtCompare(what, light[0][0], light[1][0], true);
		} else
			for (int d = 0; d < 2; d++) {
				snprintf(what, sizeof what, "furnace %s, floor %d block%s in front", wall ? "in a wall" : "free-standing", d ? 4 : 1, d ? "s" : "");
				mtCompare(what, light[0][d], light[1][d], false);
			}
	}
	for (int d = 0; d < 2; d++)
		check(fabs(mtLuma(floorLight[1][1][d]) / mtLuma(floorLight[0][1][d]) - 1) < .05,
		      "a masked furnace in a wall lights the floor in front as it does free-standing");
	mtFaceLook("furnace front up close", true, faceFrame, faceTexel, w * h, false);
	mtFaceLook("furnace front from across the floor", true, farFrame, farTexel, w * h, false);
	for (int k = 0; k < 2; k++) {
		free(faceFrame[k]);
		free(farFrame[k]);
	}
	free(farTexel);
	// The magma floor: emitters at y = 5 over x 11-21, z 6-16, walls around up to y 10 and a ceiling; looking -Z at the far
	// wall from inside.
	const float magma[3] = {1, .21f, .05f};
	p.grid = (simd_float4){-16.5f, -8.5f, -15.5f, 32};
	mtSetView(&p, wrPitch(8));
	const float farWall[1][6] = {{-4, -2.4f, -9.6f, 4, 1.5f, -9.4f}};
	double light[2][1][3];
	float *magmaFrame[2] = {NULL, NULL};
	for (int masked = 0; masked < 2; masked++) {
		mtEmitterTexture(g, false, &glow);
		memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
		for (int z = 5; z <= 17; z++)
			for (int y = 4; y <= 11; y++)
				for (int x = 10; x <= 22; x++) {
					bool inside = x > 10 && x < 22 && z > 5 && z < 17 && y > 5 && y < 11;
					if (inside) continue;
					GiCell *c = cells + giIndex(x, y, z, n);
					if (y == 5 && x > 10 && x < 22 && z > 5 && z < 17) {
						mtEmitterCell(c, magma, masked, false, glow);
						continue;
					}
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
					c->albedo[3] = 1;
				}
		publish(g, cells, gp);
		mtCastMeasure(s, g, enc, scene, depth, p, cells, n, farWall, 1, light[masked], &magmaFrame[masked], faceTexel);
	}
	mtCompare("magma floor, the room's far wall", light[0][0], light[1][0], true);
	mtFaceLook("magma floor", false, magmaFrame, faceTexel, w * h, true);
	free(magmaFrame[0]);
	free(magmaFrame[1]);
	free(faceTexel);
	mc_gipixel_materials(s, 0);
}

// (h) The visible glow of a masked emitter against its distance: a furnace-like block (front fire) and a magma-like one
// (cracks on every face) on a floor, seen head on from distances at which a texel covers 8, 4, 2 and 1 screen pixels,
// switch on against off: at each, the glowing texels must look as with the switch off (mtFaceLook's tolerances).
static void mtDistance(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	int n = gp->info[0], glow, w = (int)scene.width, h = (int)scene.height;
	p.sun = p.sky = (simd_float4){0};
	mtSetView(&p, matrix_identity_float4x4);
	// A wider view than the fixture's (a quarter of its focal length), so that a texel shrinks to one pixel inside the scene.
	p.projection.columns[0][0] *= .25f;
	p.projection.columns[1][1] *= .25f;
	mtSetView(&p, matrix_identity_float4x4);
	double focal = .5 * h * p.projection.columns[1][1]; // screen pixels per block at distance 1
	int *texel = malloc((size_t)w * h * sizeof(int));
	const float colour[2][3] = {{1.8f, 1.44f, 1.08f}, {1, .21f, .05f}};
	const int sizes[4] = {8, 4, 2, 1};
	mc_gipixel_materials(s, 1);
	for (int kind = 0; kind < 2; kind++) {
		bool front = kind == 0;
		for (int k = 0; k < 4; k++) {
			double distance = focal / 8 / sizes[k];
			check(distance < 27, "the farthest view fits the scene");
			float *frame[2] = {NULL, NULL};
			double unused[1][3];
			for (int masked = 0; masked < 2; masked++) {
				mtEmitterTexture(g, front, &glow);
				memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
				for (int z = 0; z < n; z++)
					for (int y = 0; y <= 5; y++)
						for (int x = 0; x < n; x++) {
							GiCell *c = cells + giIndex(x, y, z, n);
							c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
							c->albedo[3] = 1;
						}
				mtEmitterCell(cells + giIndex(16, 6, 3, n), colour[kind], masked, front, glow);
				publish(g, cells, gp);
				p.grid = (simd_float4){-16.5f, -6.5f, -(float)(4 + distance), 32};
				mtCastMeasure(s, g, enc, scene, depth, p, cells, n, NULL, 0, unused, &frame[masked], texel);
			}
			char what[96];
			snprintf(what, sizeof what, "%s at %d pixels a texel (%.1f blocks)", front ? "furnace front" : "magma block", sizes[k], distance);
			mtFaceLook(what, front, frame, texel, w * h, false);
			free(frame[0]);
			free(frame[1]);
		}
	}
	mc_gipixel_materials(s, 0);
	free(texel);
}

// GI_MATERIALS_COST: GPU time of the iron floor with the switch off and on, ABBA blocks, stage medians (reflection stage,
// trace, total). For the timing queue; builds nothing. GI_MATERIALS_COST=quality measures what the switch adds on top of the
// Quality level: rough reflections and highlights on in both states, as that level has them. GI_MATERIALS_SCENE=row times the
// block row's ordinary view (three metal blocks on a matte floor) instead of the iron floor filling the view.
static void mtCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp) {
	if (getenv("GI_MATERIALS_SCENE") && !strcmp(getenv("GI_MATERIALS_SCENE"), "row")) {
		// an ordinary view: a pale matte floor under the sun with three metal blocks (iron, gold, copper) in it
		int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
		mtRowScene(cells, n);
		publish(g, cells, gp);
		mtRowParams(&p);
		int *cell = malloc((size_t)w * h * sizeof(int));
		float *position = malloc((size_t)w * h * 3 * sizeof(float));
		mtCellRaster(enc, s, scene, depth, &p, cells, n, cell, position, NULL);
		free(cell);
		free(position);
	} else {
		mtFloor(cells, gp->info[0], MT_IRON, .3f);
		publish(g, cells, gp);
		free(mtRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), .3f));
	}
	int quality = strcmp(getenv("GI_MATERIALS_COST"), "quality") == 0;
	mc_gipixel_rough_reflections(s, quality);
	if (quality) p.control.x |= GI_TEST_HIGHLIGHTS;
	mc_gi_timing_enable(1);
	for (int on = 0; on < 2; on++) {
		mc_gipixel_materials(s, on);
		for (int i = 0; i < 8; i++) {
			p.control.z++;
			p.control.w = i == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "warm-up resolve");
			finish(enc);
		}
	}
	const int blocks = 8, frames = 24;
	float *v[2][3];
	int count[2] = {0};
	for (int k = 0; k < 2; k++)
		for (int j = 0; j < 3; j++) v[k][j] = calloc(blocks * frames, sizeof(float));
	for (int b = 0; b < blocks; b++) {
		int on = b % 4 == 1 || b % 4 == 2;
		mc_gipixel_materials(s, on);
		for (int i = 0; i < frames; i++) {
			p.control.z++;
			p.control.w = 0;
			mc_gi_timing_enable(0);
			mc_gi_timing_enable(1);
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "timed resolve");
			finish(enc);
			float t[GI_TIMING_VALUES];
			check(readTimes(t) > 0, "a timed frame reports its stage times");
			if (i < 4) continue;
			v[on][0][count[on]] = t[GI_TIMING_REFLECT];
			v[on][1][count[on]] = t[GI_TIMING_TRACE];
			v[on][2][count[on]++] = t[GI_TIMING_TOTAL];
		}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_materials(s, 0);
	mc_gipixel_rough_reflections(s, 0);
	const char *names[3] = {"reflection stage", "trace stage", "GI total"};
	for (int j = 0; j < 3; j++) {
		float q0[3], q1[3];
		wrQuartiles(v[0][j], count[0], q0);
		wrQuartiles(v[1][j], count[1], q1);
		printf("MATERIALS_COST %s off %.3f (%.3f-%.3f) on %.3f (%.3f-%.3f) ms\n", names[j], q0[1], q0[0], q0[2], q1[1], q1[0], q1[2]);
	}
	for (int k = 0; k < 2; k++)
		for (int j = 0; j < 3; j++) free(v[k][j]);
}

// (h) A held view keeps its rough reflection through the scene's publications. The game republishes the traced scene
// several times a second while the camera is still (a section rebuilt with the same cells, a light update); a
// publication whose cells match the last one's (no change box) must keep the rough history, and one with an edit keeps
// it at most three frames long (GiRoughFrame.editCap), where the history used to start again from one sample on every
// publication. A polished stone floor (roughness .50) under the lamp box, the camera and its TAA jitter sequence held,
// 96 frames: the history length on the floor texels after a publication with no change, and the mean change of the
// filtered reflection over the last 32 frames, republishing the same cells every 4th frame against not at all, with and
// without the jitter.
static float *mtFloats(Enc *e, id<MTLTexture> t) {
	int pitch = (int)((t.width * 16 + 255) & ~255);
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
	          toBuffer:b destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:pitch * t.height];
	[c endEncoding];
	finish(e);
	float *v = calloc(t.width * t.height * 4, sizeof(float));
	for (int y = 0; y < (int)t.height; y++) memcpy(v + y * t.width * 4, (char *)b.contents + y * pitch, t.width * 16);
	[b release];
	return v;
}
typedef struct {
	double change, phase, count, editCount, mean;
} MtHeld;
// Over the last 32 of 96 frames: change, the mean change from the frame before; phase, from the frame 32 before (the same
// jitter phase, so a reflection that follows the jittered receiver as the raster does is not counted as a change).
static MtHeld mtHeldRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                        GiParams *gp, int surface, bool republish, bool jitter, bool edit) {
	const int frames = 96, period = 4, from = frames - 32;
	int n = gp->info[0];
	mtFloor(cells, n, surface, 0);
	publish(g, cells, gp);
	simd_float4x4 base = p.projection, view = p.view;
	float *opaque = mtRaster(enc, s, scene, depth, &p, simd_mul(base, view), .3f);
	GiPixelParams packed = rrPacked(s, p);
	int cap = s->w * s->h, texels = 0, *index = malloc(cap * sizeof(int));
	for (int ty = 0; ty < s->h; ty += 2)
		for (int tx = 0; tx < s->w; tx += 2) {
			simd_double3 P, v;
			if (rrTexel(&packed, opaque, (int)scene.width, tx, ty, &P, &v)) index[texels++] = ty * s->w + tx;
		}
	free(opaque);
	double *luma = calloc((size_t)frames * texels, sizeof(double));
	MtHeld out = {0};
	int counted = 0;
	for (int f = 0; f < frames; f++) {
		if (jitter) {
			simd_float4x4 now = fixtureJitteredProjection(base, f, 32, (int)scene.width, (int)scene.height),
			              before = fixtureJitteredProjection(base, f + 31, 32, (int)scene.width, (int)scene.height);
			p.projection = now;
			p.invViewProj = simd_inverse(simd_mul(now, view));
			p.prevViewProj = simd_mul(before, view);
		}
		bool editing = edit && f == frames - period, publishing = f > 0 && f % period == 0 && (republish || editing);
		if (publishing) {
			// An edit far from the floor's reflections: a block in the volume's far corner, high above the floor.
			if (editing) cells[giIndex(n - 1, n - 1, n - 1, n)].albedo[3] = 1;
			publish(g, cells, gp);
		}
		free(mtRaster(enc, s, scene, depth, &p, simd_mul(p.projection, view), .3f));
		p.control.z = 41000 + f;
		p.control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "held built-in reflection resolve");
		float *now = pixels(enc, s->rough->filtered), *moments = mtFloats(enc, s->rough->moments[s->rough->read]);
		double count = 0;
		for (int i = 0; i < texels; i++) {
			const float *a = now + 4 * index[i];
			luma[(size_t)f * texels + i] = .2126 * a[0] + .7152 * a[1] + .0722 * a[2];
			count += moments[4 * index[i]] / texels;
		}
		if (republish && publishing && f >= from) {
			out.count += count;
			counted++;
		}
		if (!republish && f == frames - 1) out.count = count;
		if (editing) out.editCount = count;
		free(moments);
		free(now);
	}
	if (counted) out.count /= counted;
	for (int f = from; f < frames; f++) {
		double change = 0, phase = 0, mean = 0;
		for (int i = 0; i < texels; i++) {
			double l = luma[(size_t)f * texels + i];
			change += fabs(l - luma[(size_t)(f - 1) * texels + i]);
			phase += fabs(l - luma[(size_t)(f - 32) * texels + i]);
			mean += l;
		}
		out.change += change / fmax(mean, 1e-12) / (frames - from);
		out.phase += phase / fmax(mean, 1e-12) / (frames - from);
		out.mean += mean / texels / (frames - from);
	}
	free(luma);
	free(index);
	if (edit) cells[giIndex(n - 1, n - 1, n - 1, n)].albedo[3] = 0;
	return out;
}
static void mtHeld(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp) {
	mc_gipixel_materials(s, 1);
	// Polished stone (class 6, roughness .50: a class that still traces a reflection).
	MtHeld still[2], again[2];
	for (int j = 0; j < 2; j++) {
		still[j] = mtHeldRun(s, g, enc, scene, depth, p, cells, gp, 6, false, j, false);
		again[j] = mtHeldRun(s, g, enc, scene, depth, p, cells, gp, 6, true, j, false);
		printf("MATERIALS_HELD jitter=%d: change from the frame before %.4f held, %.4f republished every 4th frame (x%.2f);"
		       " from the same jitter phase %.4f held, %.4f republished; history %.1f frames held, %.1f on a publication with no"
		       " change; mean %.6f\n",
		       j, still[j].change, again[j].change, again[j].change / fmax(still[j].change, 1e-12), still[j].phase, again[j].phase,
		       still[j].count, again[j].count, still[j].mean);
		check(again[j].count >= .9 * still[j].count, "a publication with no change keeps the rough history");
		check(again[j].change <= 1.25 * still[j].change && again[j].phase <= 1.25 * still[j].phase,
		      "a held view's rough reflection changes no more between frames when the scene republishes unchanged");
	}
	printf("MATERIALS_HELD jitter's share: the held change from the same phase %.4f with jitter, %.4f without\n", still[1].phase,
	       still[0].phase);
	MtHeld edited = mtHeldRun(s, g, enc, scene, depth, p, cells, gp, 6, false, false, true);
	printf("MATERIALS_HELD history %.1f frames on the frame of an edit\n", edited.editCount);
	check(edited.editCount > 1.5 && edited.editCount <= 4.01, "an edit keeps the rough history, at most four frames long");
	mc_gipixel_materials(s, 0);
}

// (i) The moon on an iron floor open to the night sky, low in front of the camera so that the floor mirrors it in the middle
// of the view. The rough reflections give a built-in surface the sun's (or moon's) lobe; by night it stops at the raster's
// cap for the moon (moverBounds[50].w is 1 + that cap in times the moonlight, as ShadePixelGi sends it), as the highlights'
// does. The reflection layer (settings.y 1) on the same seeds with the cap against without: no floor pixel brighter, the
// brightest floor pixel at most half as bright (the uncapped lobe is many times the moonlight there), nothing off the
// floor changed.
static void mtMoon(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp) {
	int w = (int)scene.width, h = (int)scene.height, n = gp->info[0];
	mtFloor(cells, n, MT_IRON, .3f);
	for (int z = 0; z < n; z++)
		for (int y = 7; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				if (c->albedo[3] == 0) c->sky[0] = 1;
			}
	publish(g, cells, gp);
	const float pitch = 16;
	rrView(&p, pitch);
	float e = pitch * (float)M_PI / 180;
	p.lightDir = (simd_float4){0, sinf(e), -cosf(e), 0};
	p.sun = (simd_float4){.06f, .065f, .08f, 0};
	p.settings.y = 1;
	float *layers[2];
	for (int capped = 0; capped < 2; capped++) {
		p.moverBounds[50].w = capped ? 4 : 0;
		layers[capped] = mtCompose(s, g, enc, scene, depth, p, 1, 8, 73000);
	}
	float *opaque = mtRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), .3f);
	int floorPixels = 0, brighter = 0, offFloor = 0, offFloorSame = 0;
	double before = 0, after = 0;
	for (int i = 0; i < w * h; i++) {
		const float *u = layers[0] + 4 * i, *c = layers[1] + 4 * i;
		float pos[3];
		bool floorPixel = false;
		if (opaque[i] > 0) {
			wrUnproject(&p, i % w + .5f, i / w + .5f, opaque[i], pos);
			floorPixel = fabsf(pos[1] - (7 + p.grid.y)) < 1e-3f;
		}
		if (!floorPixel) {
			offFloor++;
			offFloorSame += !memcmp(u, c, 4 * sizeof(float));
			continue;
		}
		floorPixels++;
		double lu = .2126 * u[0] + .7152 * u[1] + .0722 * u[2], lc = .2126 * c[0] + .7152 * c[1] + .0722 * c[2];
		brighter += lc > lu * 1.001 + 1e-7;
		before = fmax(before, lu);
		after = fmax(after, lc);
	}
	printf("MATERIALS_MOON iron floor, moon %.0f degrees up in front: %d floor pixels, brightest reflection %.4f uncapped, %.4f capped "
	       "(moonlight %.4f); %d brighter with the cap; off the floor %d of %d unchanged\n", pitch, floorPixels, before, after,
	       .2126 * p.sun.x + .7152 * p.sun.y + .0722 * p.sun.z, brighter, offFloorSame, offFloor);
	check(floorPixels > 1000 && brighter == 0 && after < .5 * before, "by night the built-in reflections stop the moon's lobe at the raster's cap");
	check(offFloorSame == offFloor, "the moon's cap changes nothing off the floor");
	free(layers[0]);
	free(layers[1]);
	free(opaque);
	mc_gipixel_materials(s, 0);
}

static void materialsTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          GiCell *cells, GiParams *gp) {
	setvbuf(stdout, NULL, _IOLBF, 0);
	check(gp->info[0] == 32, "the materials fixture uses the 32-block scene");
	p.grid = rrGrid;
	p.settings = (simd_float4){1, 0, 2, 2};
	p.sun = p.sky = (simd_float4){0};
	p.lightDir = (simd_float4){0, 1, 0, 0};
	p.control = (simd_uint4){1, 1, 0, 1};
	rrView(&p, 16);
	GiPixelParams room = p;
	room.grid = mtRoomGrid;
	if (getenv("GI_MATERIALS_COST")) {
		mtCost(s, g, enc, scene, depth, p, cells, gp);
		return;
	}
	if (getenv("GI_MATERIALS_PNG")) {
		mtRow(s, g, enc, scene, depth, p, cells, gp, getenv("GI_MATERIALS_PNG"));
		mtPictures(s, g, enc, scene, depth, p, cells, gp, getenv("GI_MATERIALS_PNG"));
		return;
	}
	// GI_MATERIALS_PARTS picks parts by letter (default all): b bias and blur, c composition, v visible face, e room light,
	// r the block row's colours, l the light emitters cast, d the visible glow against distance, h the held view's history,
	// m the moon's cap.
	const char *parts = getenv("GI_MATERIALS_PARTS") ? getenv("GI_MATERIALS_PARTS") : "bcverldhm";
	if (strchr(parts, 'b')) {
		mc_gipixel_materials(s, 1);
		mtBias(s, g, enc, scene, depth, p, cells, gp);
		mc_gipixel_materials(s, 0);
	}
	if (strchr(parts, 'c')) mtComposed(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'v')) mtVisible(s, g, enc, scene, depth, room, cells, gp);
	if (strchr(parts, 'e')) mtRoomLight(s, g, enc, scene, depth, room, cells, gp);
	if (strchr(parts, 'r')) mtRow(s, g, enc, scene, depth, p, cells, gp, NULL);
	if (strchr(parts, 'l')) mtCast(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'd')) mtDistance(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'h')) mtHeld(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'm')) mtMoon(s, g, enc, scene, depth, p, cells, gp);
}
