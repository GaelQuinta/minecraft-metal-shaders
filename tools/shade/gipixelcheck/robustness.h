// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Robustness of the compute filter at one path per texel on the half-resolution grid, measured
// through the whole tracer: receivers revealed by camera motion, columns one traced texel wide
// or narrower, and moving or edited lights. Every case compares the filtered output with an
// unfiltered many-path reference. Run GI_ROBUST_ONLY=1 at 96x64 with divisor 2, optionally with
// GI_ROBUST_CASES naming d (revealed), t (thin) and l (lights), and GI_TRY=32 for the filter
// changes; GI_ROBUST_ASSERT=1 with GI_TRY=32 also asserts what the filter trial must keep (thin columns, moving
// lights). GI_ROBUST_COST=1 times the filter alone, both ways, at the requested size.
typedef struct { float x0, x1, z0, z1; } RobustBox; // a full-height column in world x and z
typedef struct {
	int side;
	simd_float3 base;     // world position of cell zero; the camera starts at the world origin
	float p00, p11, wall; // focal terms and the distance of the receiving wall's face
	int boxCount;
	RobustBox boxes[24];
} RobustScene;
typedef struct {
	int surface;     // 1 the wall, 2 + n box n
	int face;        // terrain face code: 5 +Z, 2 -X, 1 +X
	float x, y;      // world position of the hit
	float behindX, behindY; // where the same ray meets the wall
} RobustTexel;
typedef struct {
	double out, ref, square, n;
} RobustSum;

static float robustHalton(unsigned i, unsigned b) {
	float f = 1, r = 0;
	for (; i; i /= b) { f /= b; r += f * (i % b); }
	return r;
}
static simd_float2 robustJitter(unsigned frame, int width, int height) {
	return (simd_float2){(robustHalton(frame % 8 + 1, 2) - .5f) * 2 / width, (robustHalton(frame % 8 + 1, 3) - .5f) * 2 / height};
}
static simd_float4x4 robustProjection(const RobustScene *sc) {
	const float near = .1f, far = 100;
	return (simd_float4x4){.columns = {{sc->p00, 0, 0, 0}, {0, sc->p11, 0, 0}, {0, 0, near / (far - near), -1}, {0, 0, near * far / (far - near), 0}}};
}
// Nearest column along a ray from (ox, 0, 0) with direction (dx, ., -1). Zero when none is nearer than limit.
static int robustHit(const RobustScene *sc, float ox, float dx, float limit, float *t, int *face) {
	int surface = 0;
	float best = limit;
	for (int k = 0; k < sc->boxCount; k++) {
		const RobustBox *b = sc->boxes + k;
		float near = -b->z1, far = -b->z0;
		int f = 5;
		if (dx != 0) {
			float a = (b->x0 - ox) / dx, c = (b->x1 - ox) / dx;
			if (fminf(a, c) > near) { near = fminf(a, c); f = dx > 0 ? 2 : 1; }
			far = fminf(far, fmaxf(a, c));
		} else if (ox < b->x0 || ox > b->x1) continue;
		if (near <= far && near > 0 && near < best) { best = near; surface = 2 + k; *face = f; }
	}
	*t = best;
	return surface;
}
static bool robustHidden(const RobustScene *sc, float wallX, float camera) {
	float t;
	int face;
	return robustHit(sc, camera, (wallX - camera) / sc->wall, sc->wall - 1e-3f, &t, &face) != 0;
}
// Rasterize the wall and, optionally, the columns into the guide inputs, and describe each traced texel's ray.
static void robustRaster(GiPixel *s, Enc *e, id<MTLTexture> depth, const RobustScene *sc, float camera, simd_float2 jitter,
                         bool columns, RobustTexel *texels) {
	const int width = (int)depth.width, height = (int)depth.height;
	const simd_float4x4 proj = robustProjection(sc);
	RobustScene shown = *sc;
	if (!columns) shown.boxCount = 0;
	_Float16 *material = malloc((size_t)width * height * 8);
	float *z = malloc((size_t)width * height * 4);
	RobustTexel *pixel = malloc((size_t)width * height * sizeof(*pixel));
	for (int y = 0; y < height; y++) for (int x = 0; x < width; x++) {
		int i = x + y * width;
		float dx = (2 * (x + .5f) / width - 1 - jitter.x) / sc->p00, dy = (2 * (y + .5f) / height - 1 - jitter.y) / sc->p11, t;
		int face = 5, surface = robustHit(&shown, camera, dx, sc->wall, &t, &face);
		if (!surface) surface = 1;
		uint16_t bits = (uint16_t)((face << 11) | 2047);
		material[4*i] = material[4*i+1] = material[4*i+2] = .8f;
		memcpy(material + 4*i + 3, &bits, 2);
		z[i] = proj.columns[3].z / t - proj.columns[2].z;
		pixel[i] = (RobustTexel){surface, face, camera + dx * t, dy * t, camera + dx * sc->wall, dy * sc->wall};
	}
	filterUpload(e, s->material, material, 8);
	filterUpload(e, s->rasterDepth, z, 4);
	filterUpload(e, depth, z, 4);
	for (int y = 0; y < s->h; y++) for (int x = 0; x < s->w; x++)
		texels[x + y * s->w] = pixel[(int)((x + .5f) * width / s->w) + width * (int)((y + .5f) * height / s->h)];
	free(material); free(z); free(pixel);
}
static void robustCamera(GiPixelParams *p, const RobustScene *sc, float camera, simd_float2 jitter,
                         simd_float4x4 *previous, float *previousCamera) {
	simd_float4x4 proj = robustProjection(sc);
	proj.columns[2].x = -jitter.x;
	proj.columns[2].y = -jitter.y;
	simd_float4x4 moved = matrix_identity_float4x4;
	moved.columns[3].x = camera - *previousCamera;
	p->projection = proj;
	p->view = matrix_identity_float4x4;
	p->invViewProj = simd_inverse(proj);
	p->prevViewProj = simd_mul(*previous, moved);
	p->grid = (simd_float4){sc->base.x - camera, sc->base.y, sc->base.z, sc->side};
	*previous = proj;
	*previousCamera = camera;
}
static float robustLuma(const float *rgba, int i) {
	return .2126f * rgba[4*i] + .7152f * rgba[4*i+1] + .0722f * rgba[4*i+2];
}
// Unfiltered eight-path mean luminance per traced texel at a fixed, unjittered camera; NaN where invalid.
static float *robustReference(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                              const RobustScene *sc, float camera, bool columns, unsigned frames, RobustTexel *texels) {
	simd_float4x4 previous = robustProjection(sc);
	float previousCamera = camera;
	robustCamera(&p, sc, camera, (simd_float2){0, 0}, &previous, &previousCamera);
	robustRaster(s, e, depth, sc, camera, (simd_float2){0, 0}, columns, texels);
	p.settings = (simd_float4){1, 1, 0, 3};
	p.control = (simd_uint4){8, 2, 70001 + 977 * (unsigned)(camera * 64) + (columns ? 31 : 0), 1};
	const int count = s->w * s->h;
	float *sum = calloc(count, sizeof(float));
	for (unsigned f = 0; f < frames; f++) {
		@autoreleasepool {
			p.control.z++;
			check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "robustness reference resolve");
			p.control.w = 0;
			float *raw = pixels(e, s->raw);
			for (int i = 0; i < count; i++) sum[i] += raw[4*i+3] < .5f ? NAN : robustLuma(raw, i) / frames;
			free(raw);
		}
	}
	return sum;
}
// Bilinear lookup in a wall reference taken at camera, unjittered, at divisor 2.
static float robustWallReference(const float *ref, const RobustScene *sc, int width, int height, int w, int h, float camera,
                                 float x, float y) {
	float rx = ((x - camera) / sc->wall * sc->p00 + 1) * width / 2 - .5f, ry = (y / sc->wall * sc->p11 + 1) * height / 2 - .5f;
	float tx = (rx - .5f) * w / width, ty = (ry - .5f) * h / height;
	int x0 = (int)floorf(tx), y0 = (int)floorf(ty);
	if (x0 < 0 || y0 < 0 || x0 + 1 >= w || y0 + 1 >= h) return NAN;
	float fx = tx - x0, fy = ty - y0;
	const float *r = ref + x0 + y0 * w;
	return (r[0] * (1 - fx) + r[1] * fx) * (1 - fy) + (r[w] * (1 - fx) + r[w+1] * fx) * fy;
}
static void robustAdd(RobustSum *a, double out, double ref) {
	a->out += out; a->ref += ref; a->square += (out - ref) * (out - ref); a->n++;
}
static void robustPrint(const char *label, const char *bucket, const RobustSum *a) {
	if (a->n < 1) { printf("%s %-14s texels=0\n", label, bucket); return; }
	printf("%s %-14s samples=%-6.0f bias=%+.3f rms=%.3f\n", label, bucket, a->n, a->out / a->ref - 1, sqrt(a->square / a->n) / (a->ref / a->n));
}
static void robustWall(GiCell *cells, int side, int z, float albedo) {
	for (int y = 0; y < side; y++) for (int x = 0; x < side; x++) {
		GiCell *c = cells + giIndex(x, y, z, side);
		c->albedo[0] = c->albedo[1] = c->albedo[2] = albedo;
		c->albedo[3] = 1;
	}
}
static void robustColumn(GiCell *cells, int side, int x, int z) {
	for (int y = 0; y < side; y++) {
		GiCell *c = cells + giIndex(x, y, z, side);
		c->albedo[0] = c->albedo[1] = c->albedo[2] = .8f;
		c->albedo[3] = 1;
	}
}

// (i) A one-block pillar 4 blocks away hides a strip of a wall 9 blocks away. The camera either steps
// half a block sideways in one frame or walks it over 16 frames, revealing a strip 0.6 block wide.
// The wall is lit by a torch and a dim lamp, or by skylight alone, which is noisier. Texels near the
// pillar's silhouette carry a steady bias of their own: compare the young ages with age-33-48.
static void robustDisocclusion(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiParams gp) {
	const int width = (int)depth.width, height = (int)depth.height, w = s->w, h = s->h, count = w * h;
	RobustScene sc = {.side = 32, .base = {-10.5f, -8.5f, -16}, .p00 = 4.f * height / width, .p11 = 4, .wall = 9,
	                  .boxCount = 1, .boxes = {{-.5f, .5f, -5, -4}}};
	GiCell *cells = calloc((size_t)32 * 32 * 32, sizeof(*cells));
	RobustTexel *texels = malloc(count * sizeof(*texels));
	const float refCamera = .25f;
	gp.info[0] = 32;
	enum { settle = 64, moving = 48, frames = settle + moving, bucketCount = 10 };
	static const char *buckets[] = {"settled", "age-1", "age-2", "age-3-4", "age-5-8", "age-9-16", "age-17-32", "age-33-48", "stable-edge", "stable"};
	for (int lighting = 0; lighting < 2; lighting++) {
		memset(cells, 0, (size_t)32 * 32 * 32 * sizeof(*cells));
		for (int i = 0; i < 32 * 32 * 32; i++) cells[i].sky[0] = lighting;
		robustWall(cells, 32, 6, .8f);
		robustColumn(cells, 32, 10, 11);
		const float torch[3] = {2.4f, 1.2f, .48f}, blue[3] = {.3f, .5f, 1.2f};
		if (!lighting) {
			memcpy(cells[giIndex(7, 9, 8, 32)].emission, torch, sizeof(torch));
			memcpy(cells[giIndex(14, 10, 10, 32)].emission, blue, sizeof(blue));
		}
		simd_float4 sky = lighting ? (simd_float4){.2f, .25f, .4f, 0} : (simd_float4){0};
		memcpy(gp.sky, &sky, sizeof(gp.sky));
		p.sky = sky;
		publish(g, cells, &gp);
		float *wallRef = robustReference(s, g, e, scene, depth, p, &sc, refCamera, false, 256, texels);
		for (int scenario = 0; scenario < 2; scenario++) {
			float cameras[frames];
			RobustSum sums[bucketCount] = {};
			double stableFrame[frames] = {}, stableCount[frames] = {};
			// Per-texel temporal moments over the 16 static frames after the step.
			double *tsum = calloc(count, sizeof(double)), *tsq = calloc(count, sizeof(double)), *tref = calloc(count, sizeof(double));
			int *tkind = calloc(count, sizeof(int));
			simd_float4x4 previous = robustProjection(&sc);
			float previousCamera = 0;
			p.settings = (simd_float4){1, 1, 2, 3};
			for (int f = 0; f < frames; f++) {
				@autoreleasepool {
					int k = f - settle;
					cameras[f] = k < 0 ? 0 : scenario == 0 ? .5f : .5f * fminf(k + 1, 16) / 16;
					simd_float2 jitter = robustJitter(f, width, height);
					robustCamera(&p, &sc, cameras[f], jitter, &previous, &previousCamera);
					robustRaster(s, e, depth, &sc, cameras[f], jitter, true, texels);
					p.control = (simd_uint4){1, 2, 81000 + 7919 * scenario + 3301 * lighting + f, f == 0};
					check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "revealed wall filtered resolve");
					if (f < settle - 16) continue;
					float *out = pixels(e, s->output);
					for (int y = 2; y < h - 2; y++) for (int x = 2; x < w - 2; x++) {
						int i = x + y * w;
						const RobustTexel *t = texels + i;
						if (t->surface != 1 || out[4*i+3] < .5f) continue;
						float ref = robustWallReference(wallRef, &sc, width, height, w, h, refCamera, t->x, t->y);
						if (!(ref > 0)) continue;
						int age = 0;
						for (int b = f - 1; b >= 0 && !age; b--) if (robustHidden(&sc, t->x, cameras[b])) age = f - b;
						int edge = 0;
						for (int d = -3; d <= 3; d++) edge |= x + d >= 0 && x + d < w && texels[i + d].surface != 1;
						int bucket = k < 0 ? 0 : !age ? (edge ? 8 : 9) : age <= 1 ? 1 : age <= 2 ? 2 : age <= 4 ? 3 : age <= 8 ? 4 : age <= 16 ? 5 : age <= 32 ? 6 : 7;
						float v = robustLuma(out, i);
						robustAdd(sums + bucket, v, ref);
						if (!age && !edge) { stableFrame[f] += v / ref; stableCount[f]++; }
						if (scenario == 0 && k >= 1 && k <= 16) {
							int kind = age ? 1 : 2;
							if (k == 1) tkind[i] = kind;
							else if (tkind[i] != kind) tkind[i] = -1;
							tsum[i] += v; tsq[i] += (double)v * v; tref[i] = ref;
						}
					}
					free(out);
				}
			}
			char label[64];
			snprintf(label, sizeof label, "ROBUST-REVEAL %s %s", lighting ? "sky" : "torch", scenario ? "walk" : "step");
			for (int b = 0; b < bucketCount; b++) robustPrint(label, buckets[b], sums + b);
			double settled = 0, n = 0, worst = 0;
			for (int f = settle - 16; f < settle; f++) { settled += stableFrame[f]; n += stableCount[f]; }
			settled /= n;
			for (int f = settle; f < frames; f++) worst = fmax(worst, fabs(stableFrame[f] / stableCount[f] - settled));
			printf("%s stable-region settled_bias=%+.3f largest_frame_shift=%.3f\n", label, settled - 1, worst);
			if (scenario == 0) {
				double spread[3] = {}, refs[3] = {}, texelCount[3] = {};
				for (int i = 0; i < count; i++) {
					if (tkind[i] <= 0) continue;
					double mean = tsum[i] / 16;
					spread[tkind[i]] += sqrt(fmax(tsq[i] / 16 - mean * mean, 0));
					refs[tkind[i]] += tref[i];
					texelCount[tkind[i]]++;
				}
				printf("%s temporal_spread_16_frames revealed=%.3f (%.0f texels) stable=%.3f (%.0f texels)\n", label,
				       spread[1] / refs[1], texelCount[1], spread[2] / refs[2], texelCount[2]);
			}
			fflush(stdout);
			check(sums[1].n > 0 && sums[9].n > 0, "revealed and stable wall texels are measured");
			free(tsum); free(tsq); free(tref); free(tkind);
		}
		free(wallRef);
	}
	p.sky = (simd_float4){0};
	free(texels); free(cells);
}

// (ii) Columns one block wide, 8 blocks apart, stand 12 blocks away, where a block spans one traced
// texel at 96x64, or 24 blocks away, half a texel, in front of a wall 28 blocks away. A row of lamps between them lights
// the wall but not the columns' faces, or a row in front lights the columns brightly.
static void robustThin(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiParams gp) {
	const int width = (int)depth.width, height = (int)depth.height, w = s->w, h = s->h, count = w * h, side = 64;
	const bool trialAssert = getenv("GI_ROBUST_ASSERT") && (giTrials() & GI_TRY_FILTER);
	GiCell *cells = calloc((size_t)side * side * side, sizeof(*cells));
	RobustTexel *texels = malloc(count * sizeof(*texels)), *before = malloc(count * sizeof(*texels));
	float *previousOut = calloc(count, sizeof(float));
	gp.info[0] = side;
	for (int distance = 12; distance <= 24; distance += 12) {
		RobustScene sc = {.side = side, .base = {-32, -32, -30}, .p00 = 2.f * 12 / w, .wall = 28};
		sc.p11 = sc.p00 * width / height;
		for (int k = -3; k <= 3; k++) sc.boxes[sc.boxCount++] = (RobustBox){8.f * k, 8.f * k + 1, -distance - 1.f, -distance};
		for (int lighting = 0; lighting < 2; lighting++) {
			memset(cells, 0, (size_t)side * side * side * sizeof(*cells));
			robustWall(cells, side, 1, .8f);
			for (int k = -3; k <= 3; k++) robustColumn(cells, side, 8 * k + 32, 29 - distance);
			// Behind: 1.5 blocks in front of the wall. In front: 1.5 blocks in front of the columns.
			int lampZ = lighting == 0 ? 3 : 31 - distance;
			for (int x = 8; x <= 56; x += 3) for (int y = 28; y <= 36; y += 4)
				for (int c = 0; c < 3; c++) cells[giIndex(x, y, lampZ, side)].emission[c] = 1.5f;
			publish(g, cells, &gp);
			float *wallRef = robustReference(s, g, e, scene, depth, p, &sc, 0, false, 128, texels);
			float *columnRef = robustReference(s, g, e, scene, depth, p, &sc, 0, true, 128, texels);
			// Mean reference per column, face and row.
			double *faceSum = calloc(24 * 3 * h, sizeof(double)), *faceCount = calloc(24 * 3 * h, sizeof(double));
			for (int i = 0; i < count; i++) {
				if (texels[i].surface < 2 || isnan(columnRef[i])) continue;
				int key = ((texels[i].surface - 2) * 3 + (texels[i].face == 5 ? 0 : texels[i].face == 2 ? 1 : 2)) * h + i / w;
				faceSum[key] += columnRef[i]; faceCount[key]++;
			}
			for (int motion = 0; motion < 2; motion++) {
				// GI_ROBUST_ASSERT=1 with GI_TRY_FILTER: the same frames run first with the trial withheld, and the trial
				// may add at most half a point of flicker to the columns, the wall beside them and the open wall.
				double trialOff[3] = {0};
				for (int pass = trialAssert ? 0 : 1; pass < 2; pass++) {
					giTrialsWithheld = pass ? 0 : GI_TRY_FILTER;
					enum { settle = 64, frames = 128 };
					RobustSum column = {}, adjacent = {}, far = {};
					double columnPull = 0, adjacentPull = 0, flicker[3] = {}, flickerCount[3] = {};
					simd_float4x4 previous = robustProjection(&sc);
					float previousCamera = 0;
					p.settings = (simd_float4){1, 1, 2, 3};
					for (int f = 0; f < frames; f++) {
						@autoreleasepool {
							float camera = motion && f >= settle ? .05f * (f - settle + 1) : 0;
							simd_float2 jitter = robustJitter(f, width, height);
							memcpy(before, texels, count * sizeof(*texels));
							robustCamera(&p, &sc, camera, jitter, &previous, &previousCamera);
							robustRaster(s, e, depth, &sc, camera, jitter, true, texels);
							p.control = (simd_uint4){1, 2, 91000 + 4001 * distance + 1009 * lighting + 503 * motion + f, f == 0};
							check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "thin column filtered resolve");
							if (f < settle - 1) continue;
							float *out = pixels(e, s->output);
							for (int y = h / 4; y < 3 * h / 4 && f >= settle; y++) for (int x = w / 4; x < 3 * w / 4; x++) {
								int i = x + y * w;
								const RobustTexel *t = texels + i;
								if (out[4*i+3] < .5f) continue;
								float v = robustLuma(out, i), ref, other;
								int group;
								if (t->surface >= 2) {
									int key = ((t->surface - 2) * 3 + (t->face == 5 ? 0 : t->face == 2 ? 1 : 2)) * h + y;
									if (!faceCount[key]) continue;
									ref = faceSum[key] / faceCount[key];
									other = robustWallReference(wallRef, &sc, width, height, w, h, 0, t->behindX, t->behindY);
									group = 0;
								} else {
									ref = robustWallReference(wallRef, &sc, width, height, w, h, 0, t->x, t->y);
									other = NAN;
									double neighbors = 0, n = 0;
									for (int d = -1; d <= 1; d += 2) {
										const RobustTexel *o = texels + i + d;
										int key = ((o->surface - 2) * 3 + (o->face == 5 ? 0 : o->face == 2 ? 1 : 2)) * h + y;
										if (o->surface >= 2 && faceCount[key]) { neighbors += faceSum[key] / faceCount[key]; n++; }
									}
									group = n ? 1 : 2;
									if (n) other = neighbors / n;
								}
								if (!(ref > 0) || group < 0) continue;
								if (group == 0) { robustAdd(&column, v, ref); columnPull += other - ref; }
								else if (group == 1) { robustAdd(&adjacent, v, ref); adjacentPull += other - ref; }
								else robustAdd(&far, v, ref);
								if (before[i].surface == t->surface && before[i].face == t->face && previousOut[i] > 0) {
									double jump = (v - previousOut[i]) / ref;
									flicker[group] += jump * jump; flickerCount[group]++;
								}
							}
							for (int i = 0; i < count; i++) previousOut[i] = out[4*i+3] < .5f ? 0 : robustLuma(out, i);						free(out);
						}
					}
					char label[96];
					snprintf(label, sizeof label, "ROBUST-THIN %s %s %s", distance == 12 ? "one-texel" : "half-texel",
					         lighting ? "bright-on-dark" : "dark-on-bright", motion ? "walking" : "static");
					if (!pass) strlcat(label, " filter-trial-off", sizeof label);
					printf("%s column samples=%.0f ref=%.4f bias=%+.3f bleed=%+.3f flicker=%.3f | adjacent ref=%.4f bias=%+.3f bleed=%+.3f flicker=%.3f"
					       " | open bias=%+.3f flicker=%.3f\n", label, column.n, column.ref / fmax(column.n, 1), column.out / column.ref - 1,
					       (column.out - column.ref) / columnPull, sqrt(flicker[0] / fmax(flickerCount[0], 1)),
					       adjacent.ref / fmax(adjacent.n, 1), adjacent.out / adjacent.ref - 1, (adjacent.out - adjacent.ref) / adjacentPull,
					       sqrt(flicker[1] / fmax(flickerCount[1], 1)), far.out / far.ref - 1, sqrt(flicker[2] / fmax(flickerCount[2], 1)));
					fflush(stdout);
					check(column.n > 0 && adjacent.n > 0 && far.n > 0, "thin columns and their background are measured");
					for (int k = 0; k < 3; k++) {
						double value = sqrt(flicker[k] / fmax(flickerCount[k], 1));
						if (!pass) trialOff[k] = value;
						else if (trialAssert) check(value <= trialOff[k] + .005, "the filter trial adds no flicker to thin columns or the wall around them");
					}
				}
				giTrialsWithheld = 0;
			}
			free(wallRef); free(columnRef); free(faceSum); free(faceCount);
		}
	}
	free(cells); free(texels); free(before); free(previousOut);
}

// Region-mean progress from the old reference level to the new one: frames until 90%, overshoot.
typedef struct {
	double oldLevel, newLevel, progress[512];
	int frames;
} RobustTrack;
// Frames after `from` until 90% of the change (-1: never), and the largest overshoot past the new level.
static int robustTrackReach(const RobustTrack *t, int from, double *over) {
	int reach = -1;
	*over = 0;
	for (int f = from; f < t->frames; f++) {
		if (reach < 0 && t->progress[f] >= .9) reach = f - from;
		*over = fmax(*over, t->progress[f] - 1);
	}
	return reach;
}
static void robustTrackPrint(const char *label, const char *region, const RobustTrack *t, int from) {
	double over;
	int reach = robustTrackReach(t, from, &over);
	printf("%s %-8s old=%.4f new=%.4f at_change=%.2f +4=%.2f +16=%.2f +64=%.2f frames_to_90%%=%d overshoot=%.3f\n", label, region,
	       t->oldLevel, t->newLevel, t->progress[from], t->progress[MIN(from + 4, t->frames - 1)], t->progress[MIN(from + 16, t->frames - 1)],
	       t->progress[MIN(from + 64, t->frames - 1)], reach, over);
}
static void robustTrackFrame(RobustTrack *t, const float *out, const float *oldRef, const float *newRef, const uint8_t *mask, int count, int f) {
	double sum = 0, a = 0, b = 0;
	for (int i = 0; i < count; i++) if (mask[i] && out[4*i+3] > .5f) { sum += robustLuma(out, i); a += oldRef[i]; b += newRef[i]; }
	t->oldLevel = a; t->newLevel = b;
	t->progress[f] = (sum - a) / (b - a);
	t->frames = f + 1;
}
static void robustMasks(const float *a, const float *b, uint8_t *rising, uint8_t *falling, int w, int h) {
	for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
		int i = x + y * w;
		bool inside = x >= 2 && y >= 2 && x < w - 2 && y < h - 2 && a[i] > 0 && b[i] > 0;
		rising[i] = inside && b[i] > 1.67f * a[i];
		falling[i] = inside && a[i] > 1.67f * b[i];
	}
}

// (iii) A dynamic light 1.5 blocks in front of the wall moves three blocks: in one frame, at a quick
// 0.2 and a walking 0.05 block per frame, with the reactivity DynLights gives it (3 x distance per
// frame). Then a placed torch appears for 64 frames beside a dim lamp and is removed.
static void robustLights(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiParams gp) {
	const int width = (int)depth.width, height = (int)depth.height, w = s->w, h = s->h, count = w * h;
	RobustScene sc = {.side = 32, .base = {-10, -8.5f, -16}, .p00 = 4.f * height / width, .p11 = 4, .wall = 9};
	GiCell *cells = calloc((size_t)32 * 32 * 32, sizeof(*cells));
	robustWall(cells, 32, 6, .8f);
	// A floor below the view returns some of each light as noisy bounced light.
	for (int z = 0; z < 32; z++) for (int y = 0; y <= 4; y++) for (int x = 0; x < 32; x++) {
		GiCell *c = cells + giIndex(x, y, z, 32);
		c->albedo[0] = c->albedo[1] = c->albedo[2] = .6f;
		c->albedo[3] = 1;
	}
	gp.info[0] = 32;
	publish(g, cells, &gp);
	RobustTexel *texels = malloc(count * sizeof(*texels));
	uint8_t *rising = malloc(count), *falling = malloc(count);
	testMoving = [e->ctx->device newBufferWithLength:sizeof(MovingTestFrame) options:MTLResourceStorageModeShared];
	MovingTestFrame *ring = testMoving.contents;
	memset(ring, 0, sizeof(*ring));
	ring->grid = (simd_float4){-64, -48, -64, .125};
	ring->params.y = 1;
	movingMask(ring, 1, 0);
	MovingTestSource *lamp = ring->lights;
	*lamp = (MovingTestSource){.position = {0, 0, 0, 15}, .color = {1, .8f, .6f, 1}, .shape = {.75f, 0, 0, 0}, .volume = {0, 0, 0, -1}};
	const simd_float3 from = {-1.5f, 0, -7.5f}, to = {1.5f, 0, -7.5f};
	p.moving = (simd_float4){1, 1, 1, 1};
	float *refs[2];
	for (int end = 0; end < 2; end++) {
		lamp->position.xyz = end ? to : from;
		refs[end] = robustReference(s, g, e, scene, depth, p, &sc, 0, false, 128, texels);
	}
	robustMasks(refs[0], refs[1], rising, falling, w, h);
	static const float speeds[] = {3, .2f, .05f};
	for (int run = 0; run < 3; run++) {
		const int settle = 96, steps = (int)lroundf(3 / speeds[run]), frames = settle + steps + 96;
		RobustTrack arriving = {}, leaving = {};
		simd_float4x4 previous = robustProjection(&sc);
		float previousCamera = 0;
		p.settings = (simd_float4){1, 1, 2, 3};
		for (int f = 0; f < frames; f++) {
			@autoreleasepool {
				int k = f - settle + 1;
				float along = k <= 0 ? 0 : fminf(1, (float)k / steps);
				lamp->position.xyz = from + (to - from) * along;
				lamp->shape.w = k > 0 && k <= steps ? fminf(1, 3 * speeds[run]) : 0;
				simd_float2 jitter = robustJitter(f, width, height);
				robustCamera(&p, &sc, 0, jitter, &previous, &previousCamera);
				robustRaster(s, e, depth, &sc, 0, jitter, false, texels);
				p.control = (simd_uint4){1, 2, 61000 + 3001 * run + f, f == 0};
				check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "moving light filtered resolve");
				if (f < settle - 1) continue;
				float *out = pixels(e, s->output);
				robustTrackFrame(&arriving, out, refs[0], refs[1], rising, count, f - settle + 1);
				robustTrackFrame(&leaving, out, refs[0], refs[1], falling, count, f - settle + 1);
				free(out);
			}
		}
		char label[64];
		snprintf(label, sizeof label, "ROBUST-MOVING-LIGHT speed=%.2f steps=%d", speeds[run], steps);
		robustTrackPrint(label, "arriving", &arriving, steps);
		robustTrackPrint(label, "leaving", &leaving, steps);
		printf("%s during_motion arriving_half=%.2f leaving_half=%.2f\n", label, arriving.progress[steps / 2], leaving.progress[steps / 2]);
		fflush(stdout);
		// GI_ROBUST_ASSERT=1 with GI_TRY_FILTER: the trial keeps its gains on moving lights. A light that leaves
		// three blocks in one frame is followed to 90% within 12 frames (never, without the trial), one moving
		// 0.2 block a frame within 35 frames after it stops, and neither overshoots.
		if (getenv("GI_ROBUST_ASSERT") && (giTrials() & GI_TRY_FILTER) && run < 2) {
			double overArriving, overLeaving;
			int reachArriving = robustTrackReach(&arriving, steps, &overArriving), reachLeaving = robustTrackReach(&leaving, steps, &overLeaving);
			const int limit = run == 0 ? 12 : 35;
			check(reachLeaving >= 0 && reachLeaving <= limit && reachArriving >= 0 && reachArriving <= limit, "the filter trial follows a moving light");
			check(overArriving < .02 && overLeaving < .02, "the filter trial does not overshoot a moving light");
		}
	}
	free(refs[0]); free(refs[1]);
	p.moving = (simd_float4){0};
	[testMoving release];
	testMoving = nil;
	// A dim blue lamp stays; a torch is placed and later removed.
	const float torch[3] = {2.4f, 1.2f, .48f}, blue[3] = {.3f, .5f, 1.2f};
	memcpy(cells[giIndex(14, 10, 8, 32)].emission, blue, sizeof(blue));
	float *placed[2];
	for (int on = 0; on < 2; on++) {
		memcpy(cells[giIndex(7, 9, 8, 32)].emission, on ? torch : (float[3]){0, 0, 0}, sizeof(torch));
		publish(g, cells, &gp);
		placed[on] = robustReference(s, g, e, scene, depth, p, &sc, 0, false, 128, texels);
	}
	robustMasks(placed[0], placed[1], rising, falling, w, h);
	memset(cells[giIndex(7, 9, 8, 32)].emission, 0, sizeof(torch));
	publish(g, cells, &gp);
	RobustTrack lit = {}, removed = {};
	simd_float4x4 previous = robustProjection(&sc);
	float previousCamera = 0;
	p.settings = (simd_float4){1, 1, 2, 3};
	const int settle = 96, frames = settle + 128;
	for (int f = 0; f < frames; f++) {
		@autoreleasepool {
			int k = f - settle;
			if (k == 0 || k == 64) {
				memcpy(cells[giIndex(7, 9, 8, 32)].emission, k == 0 ? torch : (float[3]){0, 0, 0}, sizeof(torch));
				publish(g, cells, &gp);
			}
			simd_float2 jitter = robustJitter(f, width, height);
			robustCamera(&p, &sc, 0, jitter, &previous, &previousCamera);
			robustRaster(s, e, depth, &sc, 0, jitter, false, texels);
			p.control = (simd_uint4){1, 2, 51000 + f, f == 0};
			check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "placed torch filtered resolve");
			if (k < 0) continue;
			float *out = pixels(e, s->output);
			if (k < 64) robustTrackFrame(&lit, out, placed[0], placed[1], rising, count, k);
			else robustTrackFrame(&removed, out, placed[1], placed[0], rising, count, k - 64);
			free(out);
		}
	}
	robustTrackPrint("ROBUST-PLACED-TORCH", "placed", &lit, 0);
	robustTrackPrint("ROBUST-PLACED-TORCH", "removed", &removed, 0);
	fflush(stdout);
	free(placed[0]); free(placed[1]); free(texels); free(rising); free(falling); free(cells);
}

static void robustnessStatistics(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiParams *gp) {
	check((int)depth.width == 2 * s->w && (int)depth.height == 2 * s->h, "robustness fixture runs at divisor 2 with even sizes");
	p.sun = p.sky = (simd_float4){0};
	p.movers = (simd_uint4){0};
	GiParams dark = *gp;
	for (int k = 0; k < 4; k++) dark.sun[k] = dark.sky[k] = 0;
	const char *cases = getenv("GI_ROBUST_CASES") ? getenv("GI_ROBUST_CASES") : "dtl";
	if (strchr(cases, 'd')) robustDisocclusion(s, g, e, scene, depth, p, dark);
	if (strchr(cases, 't')) robustThin(s, g, e, scene, depth, p, dark);
	if (strchr(cases, 'l')) robustLights(s, g, e, scene, depth, p, dark);
}

// GPU time of the compute filter alone, alternating the switch every frame on the same traced input.
static void robustnessCost(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p) {
	p.settings = (simd_float4){1, 0, 2, 3};
	p.screen.zw = (simd_float2){s->w, s->h}; // the resolve fills these in its own copy
	const int rounds = getenv("GI_COST_ROUNDS") ? atoi(getenv("GI_COST_ROUNDS")) : 200;
	double sum[2] = {}, square[2] = {}, best[2] = {1e9, 1e9};
	double *times[2] = {calloc(rounds + 16, sizeof(double)), calloc(rounds + 16, sizeof(double))};
	int n[2] = {};
	for (int i = 0; i < 2 * rounds + 32; i++) {
		@autoreleasepool {
			int on = i & 1;
			p.control = (simd_uint4){1 | (on ? GI_TRY_FILTER : 0), 2, 300 + i, i == 0};
			check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "cost resolve");
			finish(e);
			p.control.w = 0;
			id<MTLCommandBuffer> cb = mc_frame_cmd(e);
			giPixelDenoise(s, cb, &p, &g->current);
			id<MTLCommandBuffer> timed = [cb retain];
			finish(e);
			double ms = (timed.GPUEndTime - timed.GPUStartTime) * 1000;
			[timed release];
			if (i < 32) continue;
			sum[on] += ms; square[on] += ms * ms; times[on][n[on]++] = ms;
			best[on] = fmin(best[on], ms);
		}
	}
	for (int on = 0; on < 2; on++) {
		double mean = sum[on] / n[on];
		for (int a = 1; a < n[on]; a++) for (int b = a; b > 0 && times[on][b-1] > times[on][b]; b--) {
			double t = times[on][b]; times[on][b] = times[on][b-1]; times[on][b-1] = t;
		}
		printf("ROBUST-COST filter=%s trace_grid=%dx%d median_ms=%.4f mean_ms=%.4f sd_ms=%.4f min_ms=%.4f frames=%d\n", on ? "try" : "off",
		       s->w, s->h, times[on][n[on] / 2], mean, sqrt(fmax(square[on] / n[on] - mean * mean, 0)), best[on], n[on]);
		free(times[on]);
	}
}
