// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_FAR_RANGE=1: the handover from the detailed near scene to the distant terrain (mcopt.shade.ptgi.test.farRange).
//
// A corridor, two blocks wide walls four high on either side of a stone floor, runs straight away from the camera across
// the -Z face of the 64-block near scene and far on into the distant terrain (ptgi_far.metal), lit by the sun and sky
// (day) or by glowing blocks along both walls (night). Its light along the corridor is smooth: the answer has no step
// where the near scene ends. Each pixel is walked on the CPU to its face, and the raster guides follow terrain_own.metal's
// rule for the near and distant receivers (frGuide), so the composed frame shows what the game shows at the line: the
// near trace, the band where the raster lighting shows through, then the distant trace.
//
// The floor's light, the composed frame less the raster sun over the albedo, is averaged in one-block bins along the
// corridor over many settled frames, for the 64-block scene and for a 96-block reference scene whose edge is 32 blocks
// farther (its own band lies outside the window). Printed: the largest step between neighbouring bins within four blocks of
// the line, the largest bin's departure from the reference, and the mean ratio to the reference on each side. A recentre
// moves the 64-block scene 16 blocks under a still camera, as walking does, and the pop is the largest change of a bin
// from the settled frame before to each of the first frames after.
//
// The raster stands in for the game's: its sky term (what GI replaces) is FR_RASTER_SKY of the sky's radiance, and its
// block light falls off as the square of (15 - Manhattan distance) / 15, as a light level. Neither is the game's exact
// term, so the step through the raster band depends on them; the steps between traced answers do not.
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

enum { FR_GROUND = 32, FR_WALL_TOP = 36, FR_FAR_SIDE = 128, FR_BINS = 20, FR_FIRST_BIN = -10, FR_MAX_BINS = 40 };
// The bins' window, and whether the distant terrain is bound (the guides' far receivers): GI_EDGE_FADE widens the one and
// clears the other; the far-range runs keep FR_BINS from FR_FIRST_BIN, with distant terrain.
static int frBins = FR_BINS, frFirstBin = FR_FIRST_BIN;
static bool frDistant = true;
static const float FR_RASTER_SKY = .6f, FR_RASTER_BLOCK = .11f;
static float FR_EYE[3] = {32.25f, 40.1f, 20.3f}; // world; the 64-block scene's centre is within 12 blocks
static const int FR_FAR_X = -96, FR_FAR_Z = -108;     // the distant terrain's corner (2-block columns)

static inline float frQuant(int c) { return (c / 255.f) * (c / 255.f); } // a reflectance the distant columns store exactly
static bool frWall(int x) { return (x >= 24 && x < 26) || (x >= 38 && x < 40); }
// Lamps: glowing blocks on the floor at the foot of each wall, every eight blocks, staggered.
static bool frLamp(int x, int y, int z) {
	if (y != FR_GROUND) return false;
	if (x == 26) return ((z % 8) + 8) % 8 == 4;
	if (x == 37) return ((z % 8) + 8) % 8 == 0;
	return false;
}
static int frSolid(int x, int y, int z) { // 0 air, 1 floor, 2 wall, 3 lamp
	if (z < FR_FAR_Z || z >= FR_FAR_Z + 2 * FR_FAR_SIDE || x < FR_FAR_X || x >= FR_FAR_X + 2 * FR_FAR_SIDE) return 0;
	if (y < FR_GROUND) return y >= 0 ? 1 : 0;
	if (frLamp(x, y, z)) return 3;
	if (y < FR_WALL_TOP && frWall(x)) return 2;
	return 0;
}
static float frAlbedo(int kind) { return kind == 2 ? frQuant(198) : kind == 3 ? frQuant(230) : frQuant(180); }
static const float FR_LAMP[3] = {1, .85f, .6f};

// The world as the native code sees it: a near cube of side n at world corner o.
static GiCell *frCells(int n, const int o[3], bool lamps) {
	GiCell *cells = calloc((size_t)n * n * n, sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				int kind = frSolid(o[0] + x, o[1] + y, o[2] + z);
				if (!kind) {
					c->sky[0] = 1;
					continue;
				}
				float a = frAlbedo(kind);
				c->albedo[0] = c->albedo[1] = c->albedo[2] = a;
				c->albedo[3] = 1;
				if (kind == 3 && lamps)
					for (int k = 0; k < 3; k++) c->emission[k] = FR_LAMP[k];
			}
	return cells;
}
static uint32_t frPack(float r, float g, float b) {
	return (uint32_t)lroundf(255 * sqrtf(r)) | ((uint32_t)lroundf(255 * sqrtf(g)) << 8) | ((uint32_t)lroundf(255 * sqrtf(b)) << 16);
}
// The distant terrain as ShadeFarGi captures it: per block column its top, the run of surface below, colours, emission.
static float frFarWall = -1; // the ramp case: the distant walls' reflectance differs from the near ones'
static void frFar(GiFarState *far, bool lamps) {
	GiFarCell *cells = calloc(FR_FAR_SIDE * FR_FAR_SIDE, sizeof(*cells));
	for (int gz = 0; gz < FR_FAR_SIDE; gz++)
		for (int gx = 0; gx < FR_FAR_SIDE; gx++) {
			GiFarCell *c = cells + gx + gz * FR_FAR_SIDE;
			c->flags = 0xf0f;
			for (int sub = 0; sub < 4; sub++) {
				int x = FR_FAR_X + 2 * gx + (sub & 1), z = FR_FAR_Z + 2 * gz + (sub >> 1), top = FR_GROUND;
				while (frSolid(x, top, z)) top++;
				int kind = frSolid(x, top - 1, z), under = frSolid(x, top - 2, z);
				c->bounds[sub] = (top & 65535) | ((top - 16) << 16);
				float a = frAlbedo(kind), b = frAlbedo(under == 3 ? 1 : under);
				if (frFarWall >= 0 && kind == 2) a = b = frFarWall;
				c->topColor[sub] = frPack(a, a, a);
				c->wallColor[sub] = frPack(b, b, b);
				c->emission[sub] = kind == 3 && lamps ? frPack(FR_LAMP[0] * .25f, FR_LAMP[1] * .25f, FR_LAMP[2] * .25f) : 0;
			}
		}
	check(mc_fargi_submit(far, FR_FAR_X, FR_FAR_Z, FR_FAR_SIDE, cells), "publish the distant corridor");
	free(cells);
	int ready = 0;
	for (int i = 0; i < 10000 && !ready; i++) {
		ready = mc_fargi_poll(far) & 4;
		if (!ready) usleep(1000);
	}
	check(ready && mc_fargi_scene(far), "distant corridor ready");
}
// Amanatides-Woo walk over frSolid from a world point. Returns the distance or -1, the cell and the outward face normal.
static double frWalk(const double o[3], const double d[3], double tmax, int cell[3], int normal[3]) {
	int c[3], step[3];
	double next[3], delta[3];
	for (int k = 0; k < 3; k++) {
		c[k] = (int)floor(o[k]);
		step[k] = d[k] > 0 ? 1 : -1;
		delta[k] = fabs(d[k]) < 1e-12 ? 1e30 : fabs(1 / d[k]);
		double edge = d[k] > 0 ? c[k] + 1 - o[k] : o[k] - c[k];
		next[k] = fabs(d[k]) < 1e-12 ? 1e30 : edge * delta[k];
		normal[k] = 0;
	}
	double t = 0;
	for (int i = 0; i < 4096 && t <= tmax; i++) {
		if (c[1] < 0 || c[1] > 80) return -1;
		if (frSolid(c[0], c[1], c[2])) {
			memcpy(cell, c, sizeof c);
			return t;
		}
		int k = next[0] < next[1] ? (next[0] < next[2] ? 0 : 2) : (next[1] < next[2] ? 1 : 2);
		t = next[k];
		next[k] += delta[k];
		c[k] += step[k];
		normal[0] = normal[1] = normal[2] = 0;
		normal[k] = -step[k];
	}
	return -1;
}
// terrain_own.metal's guide rule (SO_GI_RECEIVER): coverage from the distance to the near cube's faces; the distant
// guide where the receiver is outside it, faces up or sideways and sees the sky. farRange: the rule under
// mcopt.shade.ptgi.test.farRange (function constant 54), full coverage on both sides of the face.
static float frGuide(const float local[3], int n, int ny, bool farRange, bool *far) {
	float inside = 1e9f;
	for (int k = 0; k < 3; k++) inside = fminf(inside, fminf(local[k], n - local[k]));
	float t = fminf(fmaxf((inside - 1) / 2, 0), 1), weight = t * t * (3 - 2 * t);
	bool farOk = ny >= 0 && frDistant; // the corridor is open to the sky; the distant terrain is bound
	*far = false;
	if (farOk && inside < 0) {
		*far = true;
		float u = fminf(fmaxf(-inside / 3, 0), 1);
		weight = farRange ? 1 : u * u * (3 - 2 * u);
	} else if (farRange && farOk)
		weight = 1;
	return weight;
}
typedef struct {
	int bin; // floor of the corridor by one-block bin along z, -1 elsewhere
	float albedo, sun[3];
} FrPixel;
typedef struct {
	int w, h;
	_Float16 *material, *replaced, *base;
	float *depth;
	FrPixel *px;
} FrRaster;
static simd_float4x4 frViewProj(const GiPixelParams *p) { return simd_mul(p->projection, p->view); }
static void frRasterFree(FrRaster *r) {
	free(r->material); free(r->replaced); free(r->base); free(r->depth); free(r->px);
}
static FrRaster frRaster(const GiPixelParams *p, int n, const int o[3], bool farRange, bool lamps) {
	FrRaster r = {(int)p->screen.x, (int)p->screen.y};
	size_t count = (size_t)r.w * r.h;
	r.material = calloc(count * 4, sizeof(_Float16));
	r.replaced = calloc(count * 4, sizeof(_Float16));
	r.base = calloc(count * 4, sizeof(_Float16));
	r.depth = calloc(count, sizeof(float));
	r.px = calloc(count, sizeof(FrPixel));
	simd_float4x4 viewProj = frViewProj(p);
	double l[3] = {p->lightDir.x, p->lightDir.y, p->lightDir.z};
	for (int y = 0; y < r.h; y++)
		for (int x = 0; x < r.w; x++) {
			size_t i = (size_t)y * r.w + x;
			r.px[i].bin = -1;
			r.base[4 * i + 3] = 1;
			float q[3];
			wrUnproject(p, x + .5f, y + .5f, .5f, q);
			double d[3], o3[3], len = sqrt((double)q[0] * q[0] + (double)q[1] * q[1] + (double)q[2] * q[2]);
			for (int k = 0; k < 3; k++) {
				d[k] = q[k] / len;
				o3[k] = FR_EYE[k];
			}
			int cell[3], normal[3];
			double t = frWalk(o3, d, 400, cell, normal);
			if (t < 0) continue;
			float hit[3], local[3];
			simd_float4 world = {0, 0, 0, 1};
			for (int k = 0; k < 3; k++) {
				hit[k] = (float)(o3[k] + d[k] * t);
				world[k] = (float)(d[k] * t);
				local[k] = hit[k] - o[k];
			}
			simd_float4 clip = simd_mul(viewProj, world);
			r.depth[i] = clip.z / clip.w;
			int kind = frSolid(cell[0], cell[1], cell[2]);
			float a = frAlbedo(kind);
			int axis = normal[0] ? 0 : normal[1] ? 1 : 2, face = axis * 2 + (normal[axis] < 0);
			bool far;
			float weight = frGuide(local, n, normal[1], farRange, &far);
			float sky[3] = {p->sky.x * FR_RASTER_SKY, p->sky.y * FR_RASTER_SKY, p->sky.z * FR_RASTER_SKY}, block[3] = {0, 0, 0};
			if (lamps)
				for (int lz = cell[2] - 16; lz <= cell[2] + 16; lz++)
					for (int lx = 26; lx <= 37; lx += 11) {
						if (!frLamp(lx, FR_GROUND, lz)) continue;
						int m = abs(lx - (cell[0] + normal[0])) + abs(FR_GROUND - (cell[1] + normal[1])) + abs(lz - (cell[2] + normal[2]));
						float level = fmaxf(15 - m, 0) / 15.f;
						for (int k = 0; k < 3; k++) block[k] += FR_RASTER_BLOCK * FR_LAMP[k] * level * level;
					}
			float sun = 0;
			double cosine = normal[0] * l[0] + normal[1] * l[1] + normal[2] * l[2];
			if (cosine > 0 && p->sun.x > 0) {
				double from[3];
				int c2[3], n2[3];
				for (int k = 0; k < 3; k++) from[k] = hit[k] + .003 * normal[k];
				if (frWalk(from, l, 300, c2, n2) < 0) sun = (float)cosine;
			}
			for (int k = 0; k < 3; k++) {
				r.px[i].sun[k] = a * p->sun[k] * sun;
				r.base[4 * i + k] = (_Float16)(r.px[i].sun[k] + a * (sky[k] + block[k]) + (kind == 3 && lamps ? FR_LAMP[k] : 0));
			}
			r.px[i].albedo = a;
			if (kind == 1 && normal[1] == 1 && cell[0] >= 27 && cell[0] < 37) {
				int b = cell[2] - frFirstBin;
				if (b >= 0 && b < frBins) r.px[i].bin = b;
			}
			if (weight <= 0 || kind == 3) continue;
			uint16_t guide = far ? (uint16_t)(0xc400u + ((unsigned)face << 10) + (unsigned)lroundf(weight * 1023))
			                     : (uint16_t)(((1u + face) << 11u) | (unsigned)lroundf(weight * 2047));
			for (int k = 0; k < 3; k++) {
				r.material[4 * i + k] = (_Float16)a;
				// The distant receiver keeps its raster block light (terrain_own.metal leaves it out of replaced).
				r.replaced[4 * i + k] = (_Float16)(a * (sky[k] + (far ? 0 : block[k])));
			}
			memcpy(r.material + 4 * i + 3, &guide, sizeof guide);
			r.replaced[4 * i + 3] = 1;
		}
	return r;
}
static void frUpload(Enc *enc, GiPixel *s, id<MTLTexture> depth, const FrRaster *r) {
	wrUpload(enc, depth, r->depth);
	wrUpload(enc, s->rasterDepth, r->depth);
	filterUpload(enc, s->material, r->material, 8);
	filterUpload(enc, s->replaced, r->replaced, 8);
	finish(enc);
}
static void frPublish(GiState *g, GiParams *gp, int n, const int o[3], bool lamps) {
	GiCell *cells = frCells(n, o, lamps);
	gp->info[0] = n;
	for (int k = 0; k < 3; k++) gp->worldOrigin[k] = o[k];
	// As publishModels, with the sections at their world coordinates (the scene's origin is a multiple of 16).
	GiCell *section = malloc(4096 * sizeof(*section));
	for (int z = 0; z < n; z += 16)
		for (int y = 0; y < n; y += 16)
			for (int x = 0; x < n; x += 16) {
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						memcpy(section + giIndex(0, dy, dz, 16), cells + giIndex(x, y + dy, z + dz, n), 16 * sizeof(*section));
				check(mc_gi_chunk_put_models(g, (o[0] + x) / 16, (o[1] + y) / 16, (o[2] + z) / 16, section, NULL, 0, NULL, 0) > 0,
				      "far-range section upload");
			}
	free(section);
	check(mc_gi_chunks_submit(g, gp) == 1, "build the far-range scene");
	int status = 0;
	for (int i = 0; i < 10000 && status == 0; i++) {
		status = mc_gi_poll_publish(g, 1);
		if (!status) usleep(1000);
	}
	check(status == 1, "far-range scene publication");
	free(cells);
}
static void frGrid(GiPixelParams *p, int n, const int o[3]) {
	p->grid = (simd_float4){o[0] - FR_EYE[0], o[1] - FR_EYE[1], o[2] - FR_EYE[2], n};
}
// One-block bins of the floor's light (composed less the raster sun, over the albedo), luminance.
static void frProfile(const FrRaster *r, const float *image, double bins[FR_MAX_BINS], double counts[FR_MAX_BINS]) {
	for (size_t i = 0; i < (size_t)r->w * r->h; i++) {
		int b = r->px[i].bin;
		if (b < 0) continue;
		double e = 0;
		const double lum[3] = {.2126, .7152, .0722};
		for (int k = 0; k < 3; k++) e += lum[k] * (image[4 * i + k] - r->px[i].sun[k]) / r->px[i].albedo;
		bins[b] += e;
		counts[b] += 1;
	}
}
// Tone-mapped, upright. With contrast > 1, only rows first..last, three times larger, contrast stretched about mid grey.
static void frPng(const char *path, const float *image, int w, int h, float exposure, int first, int last, float contrast) {
	int scale = contrast > 1 ? 3 : 1, rows = contrast > 1 ? last - first + 1 : h, ow = w * scale, oh = rows * scale;
	if (contrast <= 1) first = 0;
	uint8_t *out = malloc((size_t)ow * oh * 4);
	for (int oy = 0; oy < oh; oy++)
		for (int ox = 0; ox < ow; ox++) {
			int y = first + rows - 1 - oy / scale, x = ox / scale;
			long i = (long)y * w + x, o = 4 * ((long)oy * ow + ox);
			for (int c = 0; c < 3; c++) {
				double v = fmax(image[4 * i + c] * exposure, 0);
				v /= 1 + v;
				v = v <= .0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - .055;
				if (contrast > 1) v = (v - .5) * contrast + .5;
				out[o + c] = (uint8_t)lround(fmin(fmax(v, 0), 1) * 255);
			}
			out[o + 3] = 255;
		}
	w = ow;
	h = oh;
	CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef context = CGBitmapContextCreate(out, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
	CGImageRef img = CGBitmapContextCreateImage(context);
	CGImageDestinationRef dest = CGImageDestinationCreateWithURL((CFURLRef)[NSURL fileURLWithPath:@(path)], CFSTR("public.png"), 1, NULL);
	if (dest) {
		CGImageDestinationAddImage(dest, img, NULL);
		CGImageDestinationFinalize(dest);
		CFRelease(dest);
	}
	CGImageRelease(img);
	CGContextRelease(context);
	CGColorSpaceRelease(space);
	free(out);
}
typedef struct {
	double bins[FR_MAX_BINS];
	float *image; // mean composed frame
	// Floor pixels within four blocks of the line: mean temporal spread over their own level, and the share of their
	// frames more than 50% above it (bright specks).
	double spread, bright;
} FrRun;
// settle frames from a reset, then the mean of `frames` composed frames.
static FrRun frRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p,
                   const FrRaster *r, int settle, int frames, bool reset) {
	FrRun run = {{0}};
	double counts[FR_MAX_BINS] = {0};
	size_t count = (size_t)r->w * r->h * 4, pixelsTotal = (size_t)r->w * r->h, band = 0;
	run.image = calloc(count, sizeof(float));
	int *index = calloc(pixelsTotal, sizeof(int));
	for (size_t i = 0; i < pixelsTotal; i++) {
		int z = r->px[i].bin + frFirstBin;
		index[i] = r->px[i].bin >= 0 && z >= -4 && z < 4 ? (int)band++ : -1;
	}
	float *values = calloc(band * (size_t)(frames > 0 ? frames : 1), sizeof(float));
	for (int f = 0; f < settle + frames; f++) {
		filterUpload(enc, scene, r->base, 8);
		p->control.z++;
		p->control.w = reset && f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, p) >= 1, "far-range resolve");
		finish(enc);
		if (f < settle) continue;
		float *image = pixels(enc, scene);
		frProfile(r, image, run.bins, counts);
		for (size_t i = 0; i < count; i++) run.image[i] += image[i] / frames;
		for (size_t i = 0; i < pixelsTotal; i++)
			if (index[i] >= 0)
				values[(size_t)index[i] * frames + (f - settle)] =
				    (.2126f * image[4 * i] + .7152f * image[4 * i + 1] + .0722f * image[4 * i + 2]);
		free(image);
	}
	for (int b = 0; b < frBins; b++) run.bins[b] = counts[b] > 0 ? run.bins[b] / counts[b] : NAN;
	double spread = 0, bright = 0;
	for (size_t k = 0; k < band; k++) {
		double mean = 0, var = 0;
		for (int f = 0; f < frames; f++) mean += values[k * frames + f] / frames;
		for (int f = 0; f < frames; f++) {
			double d = values[k * frames + f] - mean;
			var += d * d / frames;
			bright += values[k * frames + f] > 1.5 * mean;
		}
		spread += mean > 0 ? sqrt(var) / mean : 0;
	}
	run.spread = band ? spread / band : 0;
	run.bright = band && frames ? bright / ((double)band * frames) : 0;
	free(values);
	free(index);
	return run;
}
typedef struct {
	double step, departure, nearRatio, farRatio, level;
} FrSeam;
// The line is between bins -1 and 0 (world z = 0, the 64-block scene's -Z face).
static FrSeam frSeam(const double *bins, const double *reference) {
	FrSeam m = {0};
	double level = 0, a = 0, b = 0, ra = 0, rb = 0;
	for (int i = 0; i < frBins; i++) level += reference[i] / frBins;
	m.level = level;
	for (int i = 0; i < frBins; i++) {
		int z = i + frFirstBin;
		// Steps beside the line, against the reference's own (the lamps make the light vary along the corridor).
		if (i + 1 < frBins && z >= -2 && z < 2) {
			double jump = fabs((bins[i + 1] - bins[i]) - (reference[i + 1] - reference[i])) / level;
			if (jump > m.step) m.step = jump;
		}
		if (z >= -4 && z < 4) m.departure = fmax(m.departure, fabs(bins[i] - reference[i]) / level);
		if (z >= 0 && z < 8) { a += bins[i]; ra += reference[i]; }
		if (z < 0 && z >= -8) { b += bins[i]; rb += reference[i]; }
	}
	m.nearRatio = a / ra;
	m.farRatio = b / rb;
	return m;
}
static void frPrintBins(const char *label, const double *bins) {
	printf("FAR_RANGE %s", label);
	for (int i = 0; i < frBins; i++) printf(" %.4f", bins[i]);
	printf("\n");
}

static void farRangeTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p) {
	const char *dir = getenv("GI_FAR_RANGE_PNG");
	int settle = getenv("GI_FAR_SETTLE") ? atoi(getenv("GI_FAR_SETTLE")) : 128,
	    frames = getenv("GI_FAR_FRAMES") ? atoi(getenv("GI_FAR_FRAMES")) : 96;
	bool assert = getenv("GI_FAR_ASSERT") != NULL;
	int mode = getenv("GI_FAR_RANGE_ON") ? atoi(getenv("GI_FAR_RANGE_ON")) : 1; // 0 off only, 1 off and on
	float aspect = p.screen.x / p.screen.y;
	float nearPlane = .1f, farPlane = 1000;
	simd_float4x4 proj = {.columns = {{2.4f / aspect, 0, 0, 0}, {0, 2.4f, 0, 0}, {0, 0, nearPlane / (farPlane - nearPlane), -1},
	                                  {0, 0, nearPlane * farPlane / (farPlane - nearPlane), 0}}};
	simd_float4x4 view = wrPitch(20);
	p.projection = proj;
	p.view = view;
	p.invViewProj = simd_inverse(simd_mul(proj, view));
	p.prevViewProj = simd_mul(proj, view);
	p.settings = (simd_float4){1, 0, 2, 2};
	p.control = (simd_uint4){1, 2, 1000, 1};
	p.environment = (simd_float4){0};
	if (getenv("GI_FAR_BAND")) mc_gipixel_far_band_width(s, (float)atof(getenv("GI_FAR_BAND")));
	GiFarState *far = mc_fargi_new(enc->ctx);
	check(far != NULL, "distant corridor state");
	const int o64[3] = {0, 0, 0}, o96[3] = {-16, -16, -32}, moved[3] = {0, 0, -16};
	// Day: the traced answers on both sides should meet (step and departure within 5% of the level, each side's energy
	// within 3% of the reference, a recentre's pop within 8%), and with the switch off the raster band must show (a step
	// of 15% at least). Night: beyond the line the lamps' light stays the raster's (terrain_own.metal keeps block light
	// out of what the distant receivers replace), so its model sets the far side; on the near side the energy must be
	// within 4% of the reference, the step at most half and the pop at most .7 of what they are with the switch off.
	struct {
		const char *name;
		float sun, sky;
		bool lamps, strict;
	} cases[] = {{"day", 3, .3f, true, true}, {"night", 0, .01f, true, false}};
	for (int c = 0; c < 2; c++) {
		simd_float3 l = simd_normalize((simd_float3){.45f, .8f, -.2f});
		p.lightDir = (simd_float4){l.x, l.y, l.z, 0};
		p.sun = (simd_float4){cases[c].sun, cases[c].sun * .96f, cases[c].sun * .9f, 0};
		p.sky = (simd_float4){cases[c].sky * .8f, cases[c].sky, cases[c].sky * 1.4f, 0};
		GiParams gp = {.dir = {l.x, l.y, l.z, 0}, .sun = {p.sun.x, p.sun.y, p.sun.z, 0}, .sky = {p.sky.x, p.sky.y, p.sky.z, 0}};
		frFar(far, cases[c].lamps && !getenv("GI_FAR_DARK_COLUMNS"));
		check(mc_gipixel_set_far(s, far), "attach the distant corridor");
		// Reference: the 96-block scene, whose -Z face is 32 blocks past the 64-block one.
		mc_gipixel_far_range(s, 0);
		frPublish(g, &gp, 96, o96, cases[c].lamps);
		frGrid(&p, 96, o96);
		FrRaster rr = frRaster(&p, 96, o96, false, cases[c].lamps);
		frUpload(enc, s, depth, &rr);
		FrRun ref = frRun(s, g, enc, scene, depth, &p, &rr, settle, frames, true);
		frPrintBins(cases[c].name, ref.bins);
		float exposure = .18f / fmaxf((float)ref.bins[frBins / 2], 1e-4f);
		// The rows that show the floor within six blocks of the line, for the enlarged pictures.
		int cropFirst = rr.h, cropLast = 0;
		for (int i = 0; i < rr.w * rr.h; i++)
			if (rr.px[i].bin >= 4 && rr.px[i].bin < 16) {
				cropFirst = MIN(cropFirst, i / rr.w);
				cropLast = MAX(cropLast, i / rr.w);
			}
		char path[1024];
		if (dir) {
			snprintf(path, sizeof path, "%s/%s-reference96.png", dir, cases[c].name);
			frPng(path, ref.image, rr.w, rr.h, exposure, 0, 0, 1);
			snprintf(path, sizeof path, "%s/%s-reference96-line.png", dir, cases[c].name);
			frPng(path, ref.image, rr.w, rr.h, exposure, cropFirst, cropLast, 3);
		}
		FrSeam offSeam = {0};
		double offPop = 0;
		for (int on = 0; on <= mode; on++) {
			mc_gipixel_far_range(s, on);
			frPublish(g, &gp, 64, o64, cases[c].lamps);
			frGrid(&p, 64, o64);
			FrRaster r = frRaster(&p, 64, o64, on, cases[c].lamps);
			frUpload(enc, s, depth, &r);
			FrRun run = frRun(s, g, enc, scene, depth, &p, &r, settle, frames, true);
			char label[64];
			snprintf(label, sizeof label, "%s %s", cases[c].name, on ? "on" : "off");
			frPrintBins(label, run.bins);
			FrSeam m = frSeam(run.bins, ref.bins);
			if (dir) {
				snprintf(path, sizeof path, "%s/%s-%s.png", dir, cases[c].name, on ? "on" : "off");
				frPng(path, run.image, r.w, r.h, exposure, 0, 0, 1);
				snprintf(path, sizeof path, "%s/%s-%s-line.png", dir, cases[c].name, on ? "on" : "off");
				frPng(path, run.image, r.w, r.h, exposure, cropFirst, cropLast, 3);
			}
			// Recentre: the scene moves 16 blocks under the still camera. The pop is the largest change of a bin between
			// the settled frame before and any of the first eight frames after, against the step a settled view has.
			frPublish(g, &gp, 64, moved, cases[c].lamps);
			frGrid(&p, 64, moved);
			FrRaster after = frRaster(&p, 64, moved, on, cases[c].lamps);
			frUpload(enc, s, depth, &after);
			double pop = 0;
			for (int f = 0; f < 8; f++) {
				FrRun one = frRun(s, g, enc, scene, depth, &p, &after, 0, 1, false);
				for (int i = 0; i < frBins; i++) pop = fmax(pop, fabs(one.bins[i] - run.bins[i]) / m.level);
				free(one.image);
			}
			FrRun settled = frRun(s, g, enc, scene, depth, &p, &after, settle, frames, false);
			double drift = 0;
			for (int i = 0; i < frBins; i++) drift = fmax(drift, fabs(settled.bins[i] - run.bins[i]) / m.level);
			printf("FAR_RANGE %s %s step=%.4f departure=%.4f near=%.4f far=%.4f level=%.5f pop=%.4f settledChange=%.4f "
			       "spread=%.4f (reference %.4f) bright=%.5f (reference %.5f)\n",
			       cases[c].name, on ? "on" : "off", m.step, m.departure, m.nearRatio, m.farRatio, m.level, pop, drift,
			       run.spread, ref.spread, run.bright, ref.bright);
			if (assert && !on && cases[c].strict)
				check(m.step >= .15, "far range off: the check sees the raster band at the near scene's face");
			if (assert && on && cases[c].strict) {
				check(m.step < .05 && m.departure < .05, "far range: no step at the near scene's face, light as the large scene");
				check(fabs(m.nearRatio - 1) < .03 && fabs(m.farRatio - 1) < .03, "far range: energy on both sides as the large scene");
				check(pop < .08, "far range: no pop when the near scene recentres");
			}
			if (assert && on && !cases[c].strict) {
				check(fabs(m.nearRatio - 1) < .04, "far range at night: the near side's energy as the large scene");
				check(m.step < .5 * offSeam.step && pop < .7 * offPop, "far range at night: the step at most half, the pop at most .7");
			}
			// No added specks: the floor within four blocks of the line flickers no more than the large scene's there.
			if (assert && on)
				check(run.bright <= ref.bright + 1e-3 && run.spread <= 2 * ref.spread + .002, "far range: no added specks or noise");
			if (!on) {
				offSeam = m;
				offPop = pop;
			}
			free(settled.image); free(run.image);
			frRasterFree(&r); frRasterFree(&after);
		}
		free(ref.image);
		frRasterFree(&rr);
	}
	// The ramp: the distant walls are made darker than the near ones (.2 against .6), as the coarse distant terrain can
	// differ from the blocks, so the two traces disagree by the walls' bounce light. With the band all but closed the
	// floor's light steps at the face; with the default band it must ramp, its largest step between neighbouring bins
	// within three blocks of the line at most .6 of the hard switch's.
	{
		simd_float3 l = simd_normalize((simd_float3){.45f, .8f, -.2f});
		p.lightDir = (simd_float4){l.x, l.y, l.z, 0};
		p.sun = (simd_float4){3, 2.88f, 2.7f, 0};
		p.sky = (simd_float4){.24f, .3f, .42f, 0};
		GiParams gp = {.dir = {l.x, l.y, l.z, 0}, .sun = {p.sun.x, p.sun.y, p.sun.z, 0}, .sky = {p.sky.x, p.sky.y, p.sky.z, 0}};
		frFarWall = frQuant(114);
		frFar(far, false);
		frFarWall = -1;
		check(mc_gipixel_set_far(s, far), "attach the darker distant corridor");
		mc_gipixel_far_range(s, 1);
		frPublish(g, &gp, 64, o64, false);
		frGrid(&p, 64, o64);
		FrRaster r = frRaster(&p, 64, o64, true, false);
		frUpload(enc, s, depth, &r);
		double steps[2], level = 0;
		const char *names[2] = {"hard", "band"};
		for (int k = 0; k < 2; k++) {
			mc_gipixel_far_band_width(s, k ? 0 : .001f);
			FrRun run = frRun(s, g, enc, scene, depth, &p, &r, settle, frames, true);
			char label[64];
			snprintf(label, sizeof label, "ramp %s", names[k]);
			frPrintBins(label, run.bins);
			if (!k)
				for (int i = 0; i < frBins; i++) level += run.bins[i] / frBins;
			steps[k] = 0;
			for (int i = 0; i + 1 < frBins; i++) {
				int z = i + frFirstBin;
				if (z >= -3 && z < 3) steps[k] = fmax(steps[k], fabs(run.bins[i + 1] - run.bins[i]) / level);
			}
			if (dir) {
				char path[1024];
				snprintf(path, sizeof path, "%s/ramp-%s.png", dir, names[k]);
				frPng(path, run.image, r.w, r.h, .18f / (float)level, 0, 0, 1);
			}
			free(run.image);
		}
		printf("FAR_RANGE ramp hardStep=%.4f bandStep=%.4f level=%.5f\n", steps[0], steps[1], level);
		if (assert) check(steps[1] < .6 * steps[0], "far range: the band turns the step between the traces into a ramp");
		mc_gipixel_far_band_width(s, getenv("GI_FAR_BAND") ? (float)atof(getenv("GI_FAR_BAND")) : 0);
		frRasterFree(&r);
	}
	mc_gipixel_far_range(s, 0);
	mc_gipixel_set_far(s, NULL);
	mc_fargi_free(far);
}

// GI_EDGE_FADE=1: the near cube's edge with nothing traced beyond it (the levels without distant terrain), under
// mcopt.shade.ptgi.test.edgeFade (mc_gipixel_edge_fade): composition fades from the traced light to the raster's over the
// cube's last blocks. The corridor without the distant terrain, the camera at the cube's centre (the line 32 blocks
// ahead, as a player sees it), the floor binned from 8 blocks past the line to 22 inside, each width in
// GI_EDGE_FADE_WIDTHS (default "0 4 8 12") against the 96-block reference without the fade. Printed per width and case:
// the step at the line (within two blocks, as GI_FAR_RANGE), the largest step between neighbouring bins from 4 blocks past
// the line to 16 inside, each side's energy against the reference (8 blocks), the interior's (13 to 22 blocks inside,
// past every width) against the same run without the fade, the pop on a 16-block recentre, and the floor's temporal
// spread and bright share within four blocks of the line. With GI_EDGE_FADE_ASSERT=1: the interior within 0.5% of the
// run without the fade at every width and in both cases, and by day no width's step at the line larger than without it.
static void edgeFadeTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p) {
	int settle = getenv("GI_FAR_SETTLE") ? atoi(getenv("GI_FAR_SETTLE")) : 128,
	    frames = getenv("GI_FAR_FRAMES") ? atoi(getenv("GI_FAR_FRAMES")) : 96;
	bool assert = getenv("GI_EDGE_FADE_ASSERT") != NULL;
	float widths[8] = {0, 4, 8, 12};
	int nw = 4;
	if (getenv("GI_EDGE_FADE_WIDTHS")) {
		nw = 0;
		char *copy = strdup(getenv("GI_EDGE_FADE_WIDTHS")), *save = NULL;
		for (char *t = strtok_r(copy, " ,", &save); t && nw < 8; t = strtok_r(NULL, " ,", &save)) widths[nw++] = (float)atof(t);
		free(copy);
	}
	float eye = FR_EYE[2];
	FR_EYE[2] = 32.3f;
	frBins = 30;
	frFirstBin = -8;
	frDistant = false;
	float aspect = p.screen.x / p.screen.y;
	float nearPlane = .1f, farPlane = 1000;
	simd_float4x4 proj = {.columns = {{2.4f / aspect, 0, 0, 0}, {0, 2.4f, 0, 0}, {0, 0, nearPlane / (farPlane - nearPlane), -1},
	                                  {0, 0, nearPlane * farPlane / (farPlane - nearPlane), 0}}};
	simd_float4x4 view = wrPitch(20);
	p.projection = proj;
	p.view = view;
	p.invViewProj = simd_inverse(simd_mul(proj, view));
	p.prevViewProj = simd_mul(proj, view);
	p.settings = (simd_float4){1, 0, 2, 2};
	p.control = (simd_uint4){1, 2, 1000, 1};
	p.environment = (simd_float4){0};
	mc_gipixel_set_far(s, NULL);
	mc_gipixel_far_range(s, 0);
	const int o64[3] = {0, 0, 0}, o96[3] = {-16, -16, -32}, moved[3] = {0, 0, -16};
	struct {
		const char *name;
		float sun, sky;
	} cases[] = {{"day", 3, .3f}, {"night", 0, .01f}};
	for (int c = 0; c < 2; c++) {
		simd_float3 l = simd_normalize((simd_float3){.45f, .8f, -.2f});
		p.lightDir = (simd_float4){l.x, l.y, l.z, 0};
		p.sun = (simd_float4){cases[c].sun, cases[c].sun * .96f, cases[c].sun * .9f, 0};
		p.sky = (simd_float4){cases[c].sky * .8f, cases[c].sky, cases[c].sky * 1.4f, 0};
		GiParams gp = {.dir = {l.x, l.y, l.z, 0}, .sun = {p.sun.x, p.sun.y, p.sun.z, 0}, .sky = {p.sky.x, p.sky.y, p.sky.z, 0}};
		mc_gipixel_edge_fade(s, 0);
		frPublish(g, &gp, 96, o96, true);
		frGrid(&p, 96, o96);
		FrRaster rr = frRaster(&p, 96, o96, false, true);
		frUpload(enc, s, depth, &rr);
		FrRun ref = frRun(s, g, enc, scene, depth, &p, &rr, settle, frames, true);
		frPrintBins(cases[c].name, ref.bins);
		double level = 0, baseInterior = 0, baseStep = 0;
		for (int i = 0; i < frBins; i++) level += ref.bins[i] / frBins;
		for (int k = 0; k < nw; k++) {
			mc_gipixel_edge_fade(s, widths[k]);
			frPublish(g, &gp, 64, o64, true);
			frGrid(&p, 64, o64);
			FrRaster r = frRaster(&p, 64, o64, false, true);
			frUpload(enc, s, depth, &r);
			FrRun run = frRun(s, g, enc, scene, depth, &p, &r, settle, frames, true);
			char label[64];
			snprintf(label, sizeof label, "%s fade %g", cases[c].name, widths[k]);
			frPrintBins(label, run.bins);
			FrSeam m = frSeam(run.bins, ref.bins);
			double ramp = 0, interior = 0;
			int interiorBins = 0;
			for (int i = 0; i < frBins; i++) {
				int z = i + frFirstBin;
				if (i + 1 < frBins && z >= -4 && z < 16)
					ramp = fmax(ramp, fabs((run.bins[i + 1] - run.bins[i]) - (ref.bins[i + 1] - ref.bins[i])) / level);
				if (z >= 13 && z < 22) { interior += run.bins[i]; interiorBins++; }
			}
			interior /= interiorBins;
			frPublish(g, &gp, 64, moved, true);
			frGrid(&p, 64, moved);
			FrRaster after = frRaster(&p, 64, moved, false, true);
			frUpload(enc, s, depth, &after);
			double pop = 0;
			for (int f = 0; f < 8; f++) {
				FrRun one = frRun(s, g, enc, scene, depth, &p, &after, 0, 1, false);
				for (int i = 0; i < frBins; i++) pop = fmax(pop, fabs(one.bins[i] - run.bins[i]) / level);
				free(one.image);
			}
			if (k == 0) { baseInterior = interior; baseStep = m.step; }
			printf("EDGE_FADE %s width=%g step=%.4f ramp=%.4f near=%.4f far=%.4f interior=%.4f pop=%.4f spread=%.4f (reference %.4f) "
			       "bright=%.5f (reference %.5f)\n",
			       cases[c].name, widths[k], m.step, ramp, m.nearRatio, m.farRatio, interior / baseInterior, pop, run.spread, ref.spread,
			       run.bright, ref.bright);
			if (assert && widths[k] > 0) {
				check(fabs(interior / baseInterior - 1) < .005, "edge fade: the interior unchanged");
				if (c == 0) check(m.step <= baseStep + .005, "edge fade: no larger step at the line by day");
			}
			free(run.image);
			frRasterFree(&r); frRasterFree(&after);
		}
		free(ref.image);
		frRasterFree(&rr);
	}
	mc_gipixel_edge_fade(s, 0);
	FR_EYE[2] = eye;
	frBins = FR_BINS;
	frFirstBin = FR_FIRST_BIN;
	frDistant = true;
}

// GI_FAR_COST=1: GPU stage times (mcgitiming.h) in the sunlit corridor at the game's trace grid (run at 960x600, divisor 2),
// in ABBA blocks: no distant terrain (the Low and Medium presets), the distant terrain with the switch off (High, Ultra),
// and with it on. Medians and quartiles per frame of the GI total, the trace and the distant stage (which holds the band).
// Take the GPU timing lock.
static int frCompareFloat(const void *a, const void *b) {
	float x = *(const float *)a, y = *(const float *)b;
	return x < y ? -1 : x > y;
}
static void farRangeCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p) {
	float aspect = p.screen.x / p.screen.y, nearPlane = .1f, farPlane = 1000;
	simd_float4x4 proj = {.columns = {{2.4f / aspect, 0, 0, 0}, {0, 2.4f, 0, 0}, {0, 0, nearPlane / (farPlane - nearPlane), -1},
	                                  {0, 0, nearPlane * farPlane / (farPlane - nearPlane), 0}}};
	simd_float4x4 view = wrPitch(20);
	p.projection = proj;
	p.view = view;
	p.invViewProj = simd_inverse(simd_mul(proj, view));
	p.prevViewProj = simd_mul(proj, view);
	p.settings = (simd_float4){1, 0, 2, 2};
	p.control = (simd_uint4){1, 2, 1000, 1};
	p.environment = (simd_float4){0};
	simd_float3 l = simd_normalize((simd_float3){.45f, .8f, -.2f});
	p.lightDir = (simd_float4){l.x, l.y, l.z, 0};
	p.sun = (simd_float4){3, 2.88f, 2.7f, 0};
	p.sky = (simd_float4){.24f, .3f, .42f, 0};
	GiParams gp = {.dir = {l.x, l.y, l.z, 0}, .sun = {p.sun.x, p.sun.y, p.sun.z, 0}, .sky = {p.sky.x, p.sky.y, p.sky.z, 0}};
	const int o64[3] = {0, 0, 0};
	GiFarState *far = mc_fargi_new(enc->ctx);
	frFar(far, true);
	frPublish(g, &gp, 64, o64, true);
	frGrid(&p, 64, o64);
	FrRaster rasters[2] = {frRaster(&p, 64, o64, false, true), frRaster(&p, 64, o64, true, true)};
	enum { BLOCKS = 4, WARM = 8, TIMED = 24 };
	static const int order[] = {0, 1, 2, 2, 1, 0};
	float *values[3][3];
	int counts[3] = {0};
	for (int c = 0; c < 3; c++)
		for (int k = 0; k < 3; k++) values[c][k] = calloc(BLOCKS * 2 * TIMED, sizeof(float));
	mc_gi_timing_enable(1);
	for (int b = 0; b < BLOCKS; b++)
		for (int o = 0; o < 6; o++) {
			int c = order[o];
			mc_gipixel_set_far(s, c ? far : NULL);
			mc_gipixel_far_range(s, c == 2);
			const FrRaster *r = &rasters[c == 2];
			frUpload(enc, s, depth, r);
			for (int f = 0; f < WARM + TIMED; f++) {
				filterUpload(enc, scene, r->base, 8);
				p.control.z++;
				p.control.w = f == 0;
				mc_gi_timing_enable(0);
				mc_gi_timing_enable(1);
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "timed far-range resolve");
				finish(enc);
				float v[GI_TIMING_VALUES];
				if (f < WARM) continue;
				check(readTimes(v) > 0, "a timed far-range frame reports its stages");
				values[c][0][counts[c]] = v[GI_TIMING_TOTAL];
				values[c][1][counts[c]] = v[GI_TIMING_TRACE];
				values[c][2][counts[c]] = v[GI_TIMING_DISTANT];
				counts[c]++;
			}
		}
	mc_gi_timing_enable(0);
	const char *names[3] = {"no distant terrain", "distant, switch off", "distant, switch on"}, *stages[3] = {"GI", "trace", "distant"};
	for (int c = 0; c < 3; c++) {
		printf("FAR_COST %-20s", names[c]);
		for (int k = 0; k < 3; k++) {
			qsort(values[c][k], counts[c], sizeof(float), frCompareFloat);
			int n = counts[c];
			printf("  %s %.3f [%.3f %.3f]", stages[k], values[c][k][n / 2], values[c][k][n / 4], values[c][k][3 * n / 4]);
			free(values[c][k]);
		}
		printf(" ms, %d frames\n", counts[c]);
	}
	frRasterFree(&rasters[0]);
	frRasterFree(&rasters[1]);
	mc_gipixel_far_range(s, 0);
	mc_gipixel_set_far(s, NULL);
	mc_fargi_free(far);
}
