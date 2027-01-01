// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_PLANT_GROUND_ONLY: plants the trace leaves out take their ground's traced light (mcopt.shade.ptgi.test.plantGround,
// gi_plant_ground and gi_pixel_compose in ptgi_compose.metal; the light cache, mcgicache.h). A yard at night, ground up to y 4,
// a lamp standing on it and a wall north to south two blocks east of the lamp; crossed plants drawn as the raster draws them
// with Grass and flowers off (their own guide, giPackPlantGroundGuide; the raster's flood-filled light in replaced, block
// light 10 in replaced.a), every one given the same raster light: 0.6 of the light cache's under A once settled. A faint
// moon and sky light the ground east of the wall:
//   A beside the lamp (west of the wall), B a two-cell plant east of the wall in the lamp's shadow, C hanging in the air
//   (no ground within three cells), D east of the wall with block light 15 (an emissive layer: a firefly bush's glow), E a
//   two-cell plant east of the wall behind a wall one block high that hides the ground round it from the camera (its nodes
//   take no deposits from the trace, only the feed's paths).
// (a) after 96 frames B's light per unit albedo is within 0.5 to 2 of the composed ground beside it and under a third of its
//     raster light; (b) A is its raster colour (within 0.5%); (c) D, (e) C: bit for bit their raster colour;
// (d) switch off: the frames with the plants' new guides equal those with the guides the raster wrote before (none: zero
//     albedo, raster depth and replaced light), composed and traced, bit for bit. GI_PLANT_GROUND_HASH=1 prints those frames'
//     hashes alone, using no API this switch added: build check.m with -DGI_PLANT_GROUND_BASE against a tree without it
//     (adding this file and its dispatch lines) and compare;
// (f) from an empty cache, B's and E's light on no frame falls under 0.8 of its settled light or rises by more than a tenth of
//     its way down from the raster's, and is never brighter than the raster's (the frames printed: B, its ground seen, is
//     dark from the first frame; E shows its raster light on the first and its ground's from the second);
// (g) the camera turned away for 150 frames (the ground's nodes unseen past GI_CACHE_UNSEEN keep GI_CACHE_FADED samples) and
//     back: on no frame of the first 16 is B or E over 1.25 of its settled light.
// (h) a lamp on a block (pglLampTest, its own scene; GI_PLANT_GROUND_ONLY=lamp runs it alone): F and G beside a full block with
//     a lamp standing on it, their ground in the block's shadow, each given its traced light (a CPU estimate) as its raster
//     light; over 4 starts from an empty cache (GI_PG_STARTS) of 300 frames (GI_PG_FRAMES), each start's mean over its last two
//     thirds is at least 0.85 of the traced light and the starts lie within 0.1 of the raster light of each other; on the
//     first 32 frames of each start none is under 0.6 of the settled light or over the raster's; turned away for 150 frames
//     and back, on the first 16 frames none is outside 0.8 to 1.25 of the settled light. H, on open ground, is printed only.
//     GI_PG_LAMPS (0 to 6 lamps besides the one on the block), GI_PG_MANY (more lamps, drawn once), GI_PG_FLIP (each start
//     ends with the switch off for 200 frames and on for 200, as the game's stills were taken), GI_PG_CSV (a file: every
//     frame's light of each plant and of its ground) and GI_PG_SETTLE (the frames before the GPU's ground light is read for
//     the CPU's scale, 400) are for study; with GI_PG_FLIP the least of the 150th to 249th frames
//     after the switch is back is printed too, and both over the starts sorted.
// (i) terraces at night (pgtTerraces; GI_PLANT_GROUND_ONLY=terraces alone): plants at the foot of each riser of a slope of
//     treads one block high, under the moon and sky; over 4 starts each must lie within 15% of its traced light (a CPU
//     estimate on its quads). The CPU's light on its ground, on the open ground beside it and on the step's top is printed
//     beside the pass's light.
// (j) day under a tree (pgjDayTest; GI_PLANT_GROUND_ONLY=day alone), printed only: the pass's light under a canopy and in
//     the open against the CPU's on the ground and on the plants' quads, with and without traced grass around them.
// (k) the nook (GI_PLANT_GROUND_ONLY=nook alone): (h) again with F between the block with the lamp and another block one high
//     opposite it, a column two high behind it, open ground on one side only, as the bush in the game stood; the same checks.
// (l) a stone step lit from afar (pgsStone; GI_PLANT_GROUND_ONLY=stone alone): a short plant on the far side of a stone block
//     one high from a lamp on a post two high three blocks off, its raster light 4.8 times its traced light; the block's top
//     takes the lamp's light, the plant's ground lies in the block's shadow. Nothing stands on the step, so the pass must read
//     the plant's ground alone, and the plant must not exceed its traced light.
// (m) edits elsewhere (GI_PG_EDITS=1, after (g), then stops): a lamp sealed in the ground switched on and off, a sealed albedo
//     change eight blocks off and a sealed edit under E's ground; the true light at B and E does not change, so on no frame
//     of the 24 after each may B or E leave 0.8 to 1.25 of its light before.
// GI_PLANT_GROUND_OFF=1 runs (a) to (l) with the switch off, as the base behaves: (a) fails.
// GI_PLANT_GROUND_COST=1 (alone): a field of plants filling the view, the switch off and on in ABBA blocks of 48 frames held:
// GI total, the cache stage (which holds the pass and the feed) and composition, medians and quartiles. =pass leaves the feed
// and the refresh sweep out on both sides (the pass alone); =steps puts a block one high on every third cell of the field, so
// every plant stands beside a step.
enum { PG_A, PG_B, PG_C, PG_D, PG_E, PG_PLANTS };
typedef struct {
	int cell[3], height; // the lowest cell and the cells it spans
	float blockLight;    // replaced.a
	float glow;          // an emissive layer's own light, in the colour and not in replaced
} PgPlant;
static const PgPlant pgPlants[PG_PLANTS] = {
	{{10, 5, 16}, 1, 10.f / 15, 0}, {{16, 5, 16}, 2, 10.f / 15, 0}, {{18, 12, 18}, 1, 10.f / 15, 0}, {{15, 5, 20}, 1, 1, .6f},
	{{20, 5, 24}, 2, 10.f / 15, 0}};
static const float pgAlbedo[3] = {.25f, .45f, .15f}, pgTorch[3] = {1, .85f, .6f};
// The yard: ground y <= 4 (albedo .35), the wall x 12, y 5..10, z 6..26, a low wall z 23, y 5, x 17..23, a lamp at (8, 5, 16)
// on the ground; field: no walls, a second lamp, for a field of plants (cost).
static void pgScene(GiCell *cells, int n, bool field) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool solid = y <= 4 || (!field && x == 12 && y <= 10 && z >= 6 && z <= 26) ||
				             (!field && z == 23 && y == 5 && x >= 17 && x <= 23);
				c->sky[0] = solid ? 0 : 1;
				if (!solid) continue;
				for (int k = 0; k < 3; k++) c->albedo[k] = .35f;
				c->albedo[3] = 1;
				for (int f = 0; f < 6; f++)
					for (int k = 0; k < 3; k++) c->faces[f][k] = .35f;
			}
	GiCell *lamp = cells + giIndex(8, 5, 16, n);
	lamp->emission[0] = 2.4f;
	lamp->emission[1] = 1.9f;
	lamp->emission[2] = 1.3f;
	lamp->emission[3] = 1;
	if (field) {
		lamp = cells + giIndex(20, 5, 20, n);
		lamp->emission[0] = 2.4f;
		lamp->emission[1] = 1.9f;
		lamp->emission[2] = 1.3f;
		lamp->emission[3] = 1;
	}
}
// The raster as the game draws it with Grass and flowers off: terrain as wrRaster draws it (no sun at night), the plants'
// crossed quads (two vertical planes through the cell's centre on its diagonals, .45 of a block out, .9 high in each
// cell) over it. Per pixel: the plant (0.., -1 none) and whether it is the ground's top near B (ring of .5 to 1.2 blocks).
typedef struct {
	int w, h;
	float *depth;
	_Float16 *material, *replaced, *base, *baseZero; // the new guides; base: the colour; baseZero: guides as before (none)
	_Float16 *materialZero, *replacedZero;
	float *rasterZero;
	int8_t *plant;
	uint8_t *ringB;
	float lr; // the raster's light per unit albedo on every plant
} PgRaster;
static void pgRasterFree(PgRaster *r) {
	free(r->depth);
	free(r->material);
	free(r->replaced);
	free(r->base);
	free(r->materialZero);
	free(r->replacedZero);
	free(r->rasterZero);
	free(r->plant);
	free(r->ringB);
	*r = (PgRaster){0};
}
// The plant cell's quads hit by o + t d with t in [t0, t1): the nearest t, or -1.
static double pgQuads(const int cell[3], double top, const double o[3], const double d[3], double t0, double t1) {
	double cx = cell[0] + .5, cz = cell[2] + .5, best = -1;
	for (int q = 0; q < 2; q++) {
		double nx = 1, nz = q ? 1 : -1, den = nx * d[0] + nz * d[2];
		if (fabs(den) < 1e-9) continue;
		double t = (nx * (cx - o[0]) + nz * (cz - o[2])) / den;
		if (t < t0 || t >= t1) continue;
		double x = o[0] + t * d[0] - cx, y = o[1] + t * d[1] - cell[1];
		if (fabs(x) > .45 || y < 0 || y > top) continue;
		if (best < 0 || t < best) best = t;
	}
	return best;
}
static void pgRaster(PgRaster *r, const GiCell *cells, int n, const int8_t *plantAt, const PgPlant *plants, const GiPixelParams *p,
                     simd_float4x4 viewProj, int w, int h, float lr, const double *each) {
	pgRasterFree(r);
	r->w = w;
	r->h = h;
	r->lr = lr;
	size_t count = (size_t)w * h;
	r->depth = calloc(count, sizeof(float));
	r->rasterZero = calloc(count, sizeof(float));
	r->material = calloc(count * 4, sizeof(_Float16));
	r->replaced = calloc(count * 4, sizeof(_Float16));
	r->base = calloc(count * 4, sizeof(_Float16));
	r->materialZero = calloc(count * 4, sizeof(_Float16));
	r->replacedZero = calloc(count * 4, sizeof(_Float16));
	r->plant = malloc(count);
	r->ringB = calloc(count, 1);
	float eye[3];
	wrEye(p, eye);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = y * w + x;
			r->plant[i] = -1;
			r->base[4 * i + 3] = 1;
			float q[3];
			wrUnproject(p, x + .5f, y + .5f, .5f, q);
			double o[3], d[3], len = 0;
			for (int k = 0; k < 3; k++) {
				d[k] = q[k] - eye[k];
				len += d[k] * d[k];
			}
			len = sqrt(len);
			for (int k = 0; k < 3; k++) {
				d[k] /= len;
				o[k] = eye[k] - p->grid[k];
			}
			int cell[3];
			double normal[3], near;
			double t = wrWalk(cells, n, o, d, 1e9, cell, normal, &near);
			// the plants: every plant cell the ray crosses before the terrain (a walk of its own)
			int c[3], step[3];
			double tNext[3], tDelta[3], tc = 0, plantT = -1;
			int plantId = -1;
			for (int k = 0; k < 3; k++) {
				c[k] = (int)floor(o[k]);
				step[k] = d[k] > 0 ? 1 : -1;
				double boundary = d[k] > 0 ? c[k] + 1 : c[k];
				tNext[k] = fabs(d[k]) < 1e-12 ? DBL_MAX : (boundary - o[k]) / d[k];
				tDelta[k] = fabs(d[k]) < 1e-12 ? DBL_MAX : 1 / fabs(d[k]);
			}
			for (int s = 0; s < 4 * n; s++) {
				int axis = tNext[0] < tNext[1] ? (tNext[0] < tNext[2] ? 0 : 2) : (tNext[1] < tNext[2] ? 1 : 2);
				double tOut = tNext[axis];
				if (t >= 0 && tc > t) break;
				if (c[0] >= 0 && c[1] >= 0 && c[2] >= 0 && c[0] < n && c[1] < n && c[2] < n) {
					int id = plantAt[giIndex(c[0], c[1], c[2], n)];
					if (id >= 0) {
						double hit = pgQuads(c, .9, o, d, tc, tOut);
						if (hit >= 0 && (t < 0 || hit < t)) {
							plantT = hit;
							plantId = id;
							break;
						}
					}
				}
				tc = tOut;
				tNext[axis] += tDelta[axis];
				c[axis] += step[axis];
			}
			if (plantId >= 0) {
				simd_float4 world = {eye[0] + d[0] * plantT, eye[1] + d[1] * plantT, eye[2] + d[2] * plantT, 1};
				simd_float4 clip = simd_mul(viewProj, world);
				r->depth[i] = clip.z / clip.w;
				r->plant[i] = (int8_t)plantId;
				const PgPlant *pl = plants + plantId;
				uint16_t guide = (uint16_t)(0x6e00u + 511u);
				for (int k = 0; k < 3; k++) {
					float replacedLight = pgAlbedo[k] * pgTorch[k] * (each ? (float)each[plantId] : lr);
					r->material[4 * i + k] = (_Float16)pgAlbedo[k];
					r->replaced[4 * i + k] = (_Float16)replacedLight;
					r->base[4 * i + k] = (_Float16)(replacedLight + pl->glow * pgTorch[k]);
				}
				memcpy(r->material + 4 * i + 3, &guide, sizeof guide);
				r->replaced[4 * i + 3] = (_Float16)pl->blockLight;
				continue;
			}
			if (t < 0) continue;
			simd_float4 world = {eye[0] + d[0] * t, eye[1] + d[1] * t, eye[2] + d[2] * t, 1};
			simd_float4 clip = simd_mul(viewProj, world);
			r->depth[i] = clip.z / clip.w;
			r->rasterZero[i] = r->depth[i];
			const GiCell *hitCell = cells + giIndex(cell[0], cell[1], cell[2], n);
			int axis = normal[0] != 0 ? 0 : normal[1] != 0 ? 1 : 2, face = axis * 2 + (normal[axis] < 0);
			uint16_t guide = (uint16_t)(((1u + face) << 11u) | 2047u);
			for (int k = 0; k < 3; k++) r->material[4 * i + k] = r->materialZero[4 * i + k] = (_Float16)hitCell->albedo[k];
			memcpy(r->material + 4 * i + 3, &guide, sizeof guide);
			memcpy(r->materialZero + 4 * i + 3, &guide, sizeof guide);
			r->replaced[4 * i + 3] = r->replacedZero[4 * i + 3] = 1;
			double hx = o[0] + d[0] * t, hy = o[1] + d[1] * t, hz = o[2] + d[2] * t;
			const PgPlant *b = plants + PG_B;
			double dx = hx - (b->cell[0] + .5), dz = hz - (b->cell[2] + .5), ring = sqrt(dx * dx + dz * dz);
			if (face == 2 && fabs(hy - 5) < 1e-3 && ring > .5 && ring < 1.2 && hx > 12.5) r->ringB[i] = 1;
		}
}
// One frame's raster uploaded: the new guides (zero false) or the ones before this switch (zero true).
static void pgUpload(Enc *enc, GiPixel *s, id<MTLTexture> scene, id<MTLTexture> depth, const PgRaster *r, bool zero) {
	wrUpload(enc, depth, r->depth);
	wrUpload(enc, s->rasterDepth, zero ? r->rasterZero : r->depth);
	filterUpload(enc, s->material, zero ? r->materialZero : r->material, 8);
	filterUpload(enc, s->replaced, zero ? r->replacedZero : r->replaced, 8);
	filterUpload(enc, scene, r->base, 8);
	finish(enc);
}
// The light cache on with an empty table (another level each time: a new level empties it).
static void pgFresh(GiPixel *s) {
	static int world = 100;
	mc_gipixel_light_cache(s, 1, ++world);
}
static void pgOn(GiPixel *s, bool on) {
#ifndef GI_PLANT_GROUND_BASE
	mc_gipixel_plant_ground(s, on && !getenv("GI_PLANT_GROUND_OFF"));
#else
	(void)s;
	(void)on;
#endif
}
static void pgFrame(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, const PgRaster *r,
                    bool zero, uint32_t frame, bool reset) {
	pgUpload(enc, s, scene, depth, r, zero);
	p->control.z = frame;
	p->control.w = reset;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, p) >= 1, "resolve with the plants' ground");
	finish(enc);
}
// Mean luminance per unit albedo of the composed image over a plant (id) or over the ground ring near B (id -2).
static double pgMean(const float *img, const PgRaster *r, int id, double albedo) {
	double sum = 0;
	int count = 0;
	for (int i = 0; i < r->w * r->h; i++) {
		if (id >= 0 ? r->plant[i] != id : !r->ringB[i]) continue;
		sum += .2126 * img[4 * i] + .7152 * img[4 * i + 1] + .0722 * img[4 * i + 2];
		count++;
	}
	return count ? sum / count / albedo : -1;
}
static int pgCount(const PgRaster *r, int id) {
	int count = 0;
	for (int i = 0; i < r->w * r->h; i++) count += id >= 0 ? r->plant[i] == id : r->ringB[i];
	return count;
}
static double pgAlbedoLum(void) { return .2126 * pgAlbedo[0] + .7152 * pgAlbedo[1] + .0722 * pgAlbedo[2]; }
// Whether every pixel of plant id is the same in a and b (bit for bit).
static bool pgSamePixels(const float *a, const float *b, const PgRaster *r, int id) {
	for (int i = 0; i < r->w * r->h; i++)
		if (r->plant[i] == id && memcmp(a + 4 * i, b + 4 * i, 3 * sizeof(float))) return false;
	return true;
}
static void pgPlantMap(int8_t *plantAt, int n, const PgPlant *plants, int count) {
	memset(plantAt, -1, (size_t)n * n * n);
	for (int i = 0; i < count; i++)
		for (int k = 0; k < plants[i].height; k++) plantAt[giIndex(plants[i].cell[0], plants[i].cell[1] + k, plants[i].cell[2], n)] = (int8_t)i;
}
static void pgLight(GiPixelParams *p) {
	p->settings = (simd_float4){1, 0, 2, 3};
	p->control = (simd_uint4){1, 2, 0, 1};
	p->moving = (simd_float4){0};
	// a faint moon (the ground east of the wall takes it alone) and sky
	p->sun = (simd_float4){.02f, .024f, .036f, 0};
	p->lightDir = simd_normalize((simd_float4){-.3f, .8f, .4f, 0});
	p->sky = (simd_float4){.004f, .005f, .01f, 0};
}
#ifndef GI_PLANT_GROUND_BASE
// gi_plant_ground's image (RGBA16Float, half the render size): the mean ground light (r) over the texels a plant's pixels
// read, and the least weight (g) among them.
static double pgGroundLight(GiPixel *s, Enc *enc, const PgRaster *r, int which, double *weight) {
	id<MTLTexture> t = s->plantGround;
	*weight = -1;
	if (!t) return -1;
	int pitch = (int)((t.width * 8 + 255) & ~255); // (RGBA16Float: light, weight, the ground's key)
	id<MTLBuffer> b = [enc->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
	          toBuffer:b destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:pitch * t.height];
	[c endEncoding];
	finish(enc);
	double sum = 0, least = 1;
	int count = 0;
	for (int i = 0; i < r->w * r->h; i++) {
		if (r->plant[i] != which) continue;
		int x = (i % r->w) / 2, y = (i / r->w) / 2;
		const _Float16 *v = (const _Float16 *)((const char *)b.contents + y * pitch) + 4 * x;
		sum += v[0];
		least = fmin(least, v[1]);
		count++;
	}
	[b release];
	*weight = least;
	return count ? sum / count : -1;
}
#endif
static void pgHashes(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, const PgRaster *r,
                     bool zero, uint32_t first, uint64_t out[2]) {
	pgFresh(s);
	uint64_t h[2] = {1469598103934665603ull, 1469598103934665603ull};
	for (int f = 0; f < 12; f++) {
		pgFrame(s, g, enc, scene, depth, p, r, zero, first + (uint32_t)f, f == 0);
		uint64_t frame[2];
		lcHashes(s, enc, scene, frame);
		for (int k = 0; k < 2; k++) h[k] = (h[k] ^ frame[k]) * 1099511628211ull;
	}
	out[0] = h[0];
	out[1] = h[1];
}
#ifndef GI_PLANT_GROUND_BASE
static void pgCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	if (!mc_gi_timing_on) mc_gi_timing_enable(1);
	pgScene(cells, n, true);
	// =steps: a block one high on every third cell of the field ((x + z) % 3 == 0), so that every plant stands beside a step
	bool steps = !strcmp(getenv("GI_PLANT_GROUND_COST"), "steps");
	for (int z = 8; z < 30 && steps; z++)
		for (int x = 2; x < 30; x++) {
			if ((x + z) % 3 || (x == 8 && z == 16) || (x == 20 && z == 20)) continue;
			GiCell *c = cells + giIndex(x, 5, z, n);
			*c = cells[giIndex(x, 4, z, n)];
		}
	publish(g, cells, gp);
	// a plant on every ground cell from x 2 to 29, z 8 to 29, but the lamps' cells (and the steps')
	PgPlant *field = calloc(28 * 22, sizeof(*field));
	int count = 0;
	for (int z = 8; z < 30; z++)
		for (int x = 2; x < 30; x++) {
			if ((x == 8 && z == 16) || (x == 20 && z == 20) || (steps && (x + z) % 3 == 0)) continue;
			field[count++] = (PgPlant){{x, 5, z}, 1, 10.f / 15, 0};
		}
	int8_t *plantAt = malloc((size_t)n * n * n);
	memset(plantAt, -1, (size_t)n * n * n);
	for (int i = 0; i < count; i++) plantAt[giIndex(field[i].cell[0], 5, field[i].cell[2], n)] = (int8_t)(i % 100);
	pgLight(&p);
	lcCamera(&p, lcLens(w, h), (simd_float3){16, 9.5f, 4}, 25, 180, n);
	PgRaster r = {0};
	pgRaster(&r, cells, n, plantAt, field, &p, simd_mul(p.projection, p.view), w, h, .5f, NULL);
	int plantPixels = 0;
	for (int i = 0; i < w * h; i++) plantPixels += r.plant[i] >= 0;
	pgFresh(s);
	// GI_PLANT_GROUND_COST=pass: the feed and the refresh sweep left out on both sides, so the cache stage's change is the pass
	bool passOnly = !strcmp(getenv("GI_PLANT_GROUND_COST"), "pass");
	if (passOnly) mc_gipixel_light_cache_tune_passes(-1, 1);
	const int blocks = 8, frames = 48;
	float *values[2][3];
	int counted[2] = {0};
	for (int k = 0; k < 2; k++)
		for (int m = 0; m < 3; m++) values[k][m] = calloc(blocks * frames, sizeof(float));
	uint32_t frame = 70000;
	for (int b = -1; b < blocks; b++) {
		int on = b < 0 ? 1 : (b % 4 == 1 || b % 4 == 2);
		pgOn(s, on);
		for (int f = 0; f < frames; f++) {
			pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, b < 0 && f == 0);
			float v[GI_TIMING_VALUES];
			if (b < 0 || f < 8 || !mc_gi_timing_read(v, GI_TIMING_VALUES)) continue;
			values[on][0][counted[on]] = v[GI_TIMING_TOTAL];
			values[on][1][counted[on]] = v[GI_TIMING_CACHE];
			values[on][2][counted[on]++] = v[GI_TIMING_COMPOSE];
		}
	}
	const char *names[3] = {"GI total", "cache stage", "composition"};
	printf("PLANT_GROUND_COST output %dx%d, trace grid %dx%d, plant pixels %.0f%% of the view, %d frames a side in ABBA blocks%s\n", w, h,
	       s->w, s->h, 100. * plantPixels / (w * h), counted[1], passOnly ? ", no feed or sweep" : "");
	if (passOnly) mc_gipixel_light_cache_tune_passes(0, 0);
	for (int m = 0; m < 3; m++) {
		float off[3], on[3];
		wrQuartiles(values[0][m], counted[0], off);
		wrQuartiles(values[1][m], counted[1], on);
		printf("PLANT_GROUND_COST %s off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms\n", names[m], off[1], off[0], off[2], on[1], on[0], on[2]);
	}
	for (int k = 0; k < 2; k++)
		for (int m = 0; m < 3; m++) free(values[k][m]);
	pgRasterFree(&r);
	free(plantAt);
	free(field);
	pgOn(s, false);
	mc_gipixel_light_cache(s, 0, 1);
}
#endif
#ifndef GI_PLANT_GROUND_BASE
// (h) A lamp on a block: a plant beside a full block with a lamp (a point light) standing on it, other lamps around, the
// same night. F east of the block, its ground hidden in part by the plant; G south of it, between the camera and the block;
// H on open ground. The ground at F's and G's feet is in the block's shadow while their tops see the lamp. Each plant's
// raster light is set to its traced light (a CPU estimate of the light on its crossed quads, both sides, lamps and two
// bounces, scaled by the GPU's light over the CPU's at its ground's nodes), as in the game, where the traced bush was as
// bright as the raster one. Several starts from an empty cache, each a few hundred frames.
enum { PGL_F, PGL_G, PGL_H, PGL_PLANTS };
static const PgPlant pglPlants[PGL_PLANTS] = {{{11, 5, 17}, 1, 10.f / 15, 0}, {{10, 5, 16}, 1, 10.f / 15, 0}, {{14, 5, 21}, 1, 10.f / 15, 0}};
static const int pglFixed[][3] = {{10, 6, 17}, {5, 5, 12}, {17, 5, 13}, {6, 5, 24}, {18, 5, 25}, {13, 5, 28}, {3, 5, 18}};
enum { PGL_FIXED = sizeof pglFixed / sizeof pglFixed[0], PGL_LAMPS_MOST = 256 };
static int pglLamps[PGL_LAMPS_MOST][3], pglLampTotal;
// (k), the nook (pglNook): as (h) but F stands between the block with the lamp (west) and another block one high (east), a
// column two high north of it, open ground south only, as the bush in the game stood. pglPart labels the lines.
static bool pglNook;
static const char *pglPart = "(h)";
// The lamps: the one on the block, `GI_PG_LAMPS` of the six others (default all), and `GI_PG_MANY` more (default none) at
// places drawn once, on the ground or a block or two above it, none within three blocks of the block or a plant.
static int pglLampCount(void) {
	if (pglLampTotal) return pglLampTotal < 0 ? 0 : pglLampTotal; // (-1: a scene of its own without lamps)
	const char *e = getenv("GI_PG_LAMPS"), *m = getenv("GI_PG_MANY");
	int k = e ? atoi(e) : PGL_FIXED - 1, many = m ? atoi(m) : 0;
	k = k < 0 ? 0 : k > PGL_FIXED - 1 ? PGL_FIXED - 1 : k;
	for (int i = 0; i <= k; i++) memcpy(pglLamps[pglLampTotal++], pglFixed[i], sizeof pglFixed[i]);
	uint32_t rng = 0x2545f491u;
	for (int tries = 0; many > 0 && pglLampTotal < PGL_LAMPS_MOST && tries < 100000; tries++) {
		rng ^= rng << 13;
		rng ^= rng >> 17;
		rng ^= rng << 5;
		int x = 1 + rng % 30, z = 1 + (rng >> 8) % 30, y = 5 + (rng >> 16) % 3;
		if (abs(x - 11) <= 3 && abs(z - 18) <= 3) continue;
		if (abs(x - 14) <= 2 && abs(z - 21) <= 2) continue;
		bool taken = false;
		for (int i = 0; i < pglLampTotal; i++) taken = taken || (pglLamps[i][0] == x && pglLamps[i][2] == z);
		if (taken) continue;
		pglLamps[pglLampTotal][0] = x;
		pglLamps[pglLampTotal][1] = y;
		pglLamps[pglLampTotal++][2] = z;
		many--;
	}
	return pglLampTotal;
}
static void pglScene(GiCell *cells, int n) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool solid = y <= 4 || (x == 10 && y == 5 && z == 17) ||
				             (pglNook && ((x == 12 && y == 5 && z == 17) || (x == 11 && (y == 5 || y == 6) && z == 18)));
				c->sky[0] = solid ? 0 : 1;
				if (!solid) continue;
				for (int k = 0; k < 3; k++) c->albedo[k] = .35f;
				c->albedo[3] = 1;
				for (int f = 0; f < 6; f++)
					for (int k = 0; k < 3; k++) c->faces[f][k] = .35f;
			}
	for (int i = 0; i < pglLampCount(); i++) {
		GiCell *lamp = cells + giIndex(pglLamps[i][0], pglLamps[i][1], pglLamps[i][2], n);
		lamp->emission[0] = 2.4f;
		lamp->emission[1] = 1.9f;
		lamp->emission[2] = 1.3f;
		lamp->emission[3] = 1;
	}
}
static uint32_t pglRandom(uint32_t *state) {
	uint32_t x = *state;
	x ^= x << 13;
	x ^= x >> 17;
	x ^= x << 5;
	return *state = x;
}
static double pglUniform(uint32_t *state) { return (pglRandom(state) >> 8) * (1.0 / 16777216.0); }
// (j)'s traced grass (pglCover > 0): crossed quads in every open cell of layer pglGrassY over ground, but the plant's own
// cell (pglSelf), each crossing blocking with probability pglCover (a texture's opaque share). The nearest blocking quad
// along o + t d, t < tmax, and its normal facing the ray; -1 if none. Elsewhere pglCover is 0 and nothing changes.
static double pglCover;
static int pglGrassY = 5, pglSelf[2] = {-1, -1};
static uint32_t pglCoverRng = 0x2f6b1d3u;
static double pglGrass(const GiCell *cells, int n, const double o[3], const double d[3], double tmax, double normal[3]) {
	if (!(pglCover > 0) || fabs(d[1]) < 1e-9) return -1;
	double ta = (pglGrassY - o[1]) / d[1], tb = (pglGrassY + .9 - o[1]) / d[1];
	if (ta > tb) {
		double t = ta;
		ta = tb;
		tb = t;
	}
	ta = fmax(ta, 0);
	tb = fmin(tb, tmax);
	if (ta >= tb) return -1;
	double best = -1;
	// the columns the segment crosses (a walk in x and z over [ta, tb])
	int c[2] = {(int)floor(o[0] + ta * d[0]), (int)floor(o[2] + ta * d[2])}, step[2];
	double tNext[2], tDelta[2], dd[2] = {d[0], d[2]}, oo[2] = {o[0], o[2]};
	for (int k = 0; k < 2; k++) {
		step[k] = dd[k] > 0 ? 1 : -1;
		double boundary = dd[k] > 0 ? c[k] + 1 : c[k];
		tNext[k] = fabs(dd[k]) < 1e-12 ? DBL_MAX : (boundary - oo[k]) / dd[k];
		tDelta[k] = fabs(dd[k]) < 1e-12 ? DBL_MAX : 1 / fabs(dd[k]);
	}
	double tc = ta;
	for (int i = 0; i < 64 && tc < tb; i++) {
		int axis = tNext[0] < tNext[1] ? 0 : 1;
		double tOut = fmin(tNext[axis], tb);
		int x = c[0], z = c[1];
		if (x >= 0 && z >= 0 && x < n && z < n && !(x == pglSelf[0] && z == pglSelf[1]) &&
		    cells[giIndex(x, pglGrassY, z, n)].albedo[3] == 0 && cells[giIndex(x, pglGrassY, z, n)].emission[3] == 0 &&
		    cells[giIndex(x, pglGrassY - 1, z, n)].albedo[3] != 0) {
			int cell[3] = {x, pglGrassY, z};
			double t = pgQuads(cell, .9, o, d, tc, tOut);
			if (t >= 0 && pglUniform(&pglCoverRng) < pglCover) {
				best = t;
				double nx = 1, nz = 0;
				// (the quad's plane: which diagonal the hit lies on)
				double hx = o[0] + t * d[0] - x - .5, hz = o[2] + t * d[2] - z - .5;
				nz = fabs(hx + hz) < fabs(hx - hz) ? 1 : -1;
				double sgn = nx * d[0] + nz * d[2] > 0 ? -1 : 1;
				normal[0] = sgn * nx / sqrt(2.);
				normal[1] = 0;
				normal[2] = sgn * nz / sqrt(2.);
				break;
			}
		}
		tc = tOut;
		tNext[axis] += tDelta[axis];
		c[axis] += step[axis];
	}
	return best;
}
// The point lamps' light per unit albedo at x (grid-local) facing nrm: power cos / max(d^2, 1/4) of each lamp in sight (the
// trace's point light, giScatterResponse 1 for a diffuse receiver).
static double pglDirect(const GiCell *cells, int n, const double x[3], const double nrm[3]) {
	double sum = 0, power = .2126 * 2.4 + .7152 * 1.9 + .0722 * 1.3;
	for (int i = 0; i < pglLampCount(); i++) {
		double d[3], d2 = 0;
		for (int k = 0; k < 3; k++) {
			d[k] = pglLamps[i][k] + .5 - x[k];
			d2 += d[k] * d[k];
		}
		double dist = sqrt(d2), c = 0;
		for (int k = 0; k < 3; k++) {
			d[k] /= dist;
			c += d[k] * nrm[k];
		}
		if (c <= 0) continue;
		int cell[3];
		double normal[3], near, o[3];
		for (int k = 0; k < 3; k++) o[k] = x[k] + 1e-4 * nrm[k];
		double t = wrWalk(cells, n, o, d, dist, cell, normal, &near), leaf[3];
		if (t >= 0 && t < dist) continue;
		if (pglGrass(cells, n, o, d, dist, leaf) >= 0) continue;
		sum += power * c / fmax(d2, .25);
	}
	return sum;
}
// A cosine-distributed direction about nrm.
static void pglCosine(const double nrm[3], uint32_t *rng, double out[3]) {
	double u = pglUniform(rng), v = pglUniform(rng), r = sqrt(u), phi = 2 * M_PI * v;
	double a[3] = {fabs(nrm[0]) < .9 ? 1 : 0, fabs(nrm[0]) < .9 ? 0 : 1, 0}, t[3], b[3];
	t[0] = a[1] * nrm[2] - a[2] * nrm[1];
	t[1] = a[2] * nrm[0] - a[0] * nrm[2];
	t[2] = a[0] * nrm[1] - a[1] * nrm[0];
	double l = sqrt(t[0] * t[0] + t[1] * t[1] + t[2] * t[2]);
	for (int k = 0; k < 3; k++) t[k] /= l;
	b[0] = nrm[1] * t[2] - nrm[2] * t[1];
	b[1] = nrm[2] * t[0] - nrm[0] * t[2];
	b[2] = nrm[0] * t[1] - nrm[1] * t[0];
	double z = sqrt(fmax(0, 1 - u));
	for (int k = 0; k < 3; k++) out[k] = r * cos(phi) * t[k] + r * sin(phi) * b[k] + z * nrm[k];
}
// The light per unit albedo at x facing nrm as the trace finds it at a visible surface: the lamps directly (no sun there:
// the raster's) and what `bounces` diffuse bounces bring (the lamps, the moon and the sky at their vertices).
static double pglLight(const GiCell *cells, int n, const GiPixelParams *p, const double x[3], const double nrm[3], int bounces, uint32_t *rng,
                      bool sun) {
	double light = pglDirect(cells, n, x, nrm);
	double l[3] = {p->lightDir.x, p->lightDir.y, p->lightDir.z};
	if (sun) {
		double c = l[0] * nrm[0] + l[1] * nrm[1] + l[2] * nrm[2];
		double leaf[3];
		if (c > 0 && !wrShadowed(cells, n, x, l) && pglGrass(cells, n, x, l, 1e9, leaf) < 0)
			light += (.2126 * p->sun.x + .7152 * p->sun.y + .0722 * p->sun.z) * c;
	}
	if (bounces <= 0) return light;
	double d[3], o[3], normal[3], near;
	int cell[3];
	pglCosine(nrm, rng, d);
	for (int k = 0; k < 3; k++) o[k] = x[k] + 1e-4 * nrm[k];
	double t = wrWalk(cells, n, o, d, 1e9, cell, normal, &near), leaf[3];
	double grass = pglGrass(cells, n, o, d, t < 0 ? 1e9 : t, leaf);
	if (grass >= 0) {
		t = grass;
		for (int k = 0; k < 3; k++) normal[k] = leaf[k];
	}
	if (t < 0) return light + (.2126 * p->sky.x + .7152 * p->sky.y + .0722 * p->sky.z);
	double y[3];
	for (int k = 0; k < 3; k++) y[k] = o[k] + t * d[k] + 1e-4 * normal[k];
	return light + .35 * pglLight(cells, n, p, y, normal, bounces - 1, rng, true);
}
// The CPU's light on the five nodes of a ground whose top is at height y in column (x, z) (the cell's top centre and a
// quarter block from it, each over its node's square), pooled.
static double pglGround(const GiCell *cells, int n, const GiPixelParams *p, int x0, int y, int z0, uint32_t *rng) {
	const double around[5][2] = {{0, 0}, {.25, 0}, {-.25, 0}, {0, .25}, {0, -.25}};
	double sum = 0, up[3] = {0, 1, 0};
	for (int k = 0; k < 5; k++) {
		double one = 0;
		for (int i = 0; i < 2048; i++) {
			double x[3] = {x0 + .5 + around[k][0] + (pglUniform(rng) - .5) * .25, y, z0 + .5 + around[k][1] + (pglUniform(rng) - .5) * .25};
			one += pglLight(cells, n, p, x, up, 2, rng, false);
		}
		sum += one;
	}
	return sum / (5 * 2048);
}
// The CPU's light on a plant's crossed quads (both sides, as the trace alternates them), whole, lower and upper half; and
// on its ground's five nodes.
static void pglReference(const GiCell *cells, int n, const GiPixelParams *p, const PgPlant *pl, double plant[3], double *ground) {
	uint32_t rng = 0x9e3779b9u ^ (uint32_t)(pl->cell[0] * 73856093 ^ pl->cell[2] * 19349663);
	const int grid = 8, paths = 256;
	double half[2] = {0, 0};
	for (int q = 0; q < 2; q++)
		for (int i = 0; i < grid; i++)
			for (int j = 0; j < grid; j++) {
				double a = -.45 + .9 * (i + .5) / grid, h = .9 * (j + .5) / grid, nz = q ? 1 : -1;
				double x[3] = {pl->cell[0] + .5 + a, pl->cell[1] + h, pl->cell[2] + .5 - a * nz};
				double sum = 0;
				for (int side = 0; side < 2; side++) {
					double nrm[3] = {(side ? -1 : 1) / sqrt(2.), 0, (side ? -1 : 1) * nz / sqrt(2.)};
					for (int k = 0; k < paths; k++) sum += pglLight(cells, n, p, x, nrm, 2, &rng, false);
				}
				half[j >= grid / 2] += sum / (2 * paths);
			}
	plant[1] = half[0] / (grid * grid);
	plant[2] = half[1] / (grid * grid);
	plant[0] = (plant[1] + plant[2]) / 2;
	*ground = pglGround(cells, n, p, pl->cell[0], pl->cell[1], pl->cell[2], &rng);
}
static int pglOrder(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}
// Returns the failures.
static int pglLampTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                      GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	pglScene(cells, n);
	publish(g, cells, gp);
	int8_t *plantAt = malloc((size_t)n * n * n);
	pgPlantMap(plantAt, n, pglPlants, PGL_PLANTS);
	pgLight(&p);
	simd_float4x4 proj = lcLens(w, h);
	lcCamera(&p, proj, (simd_float3){12.5f, 14, 8}, 40, 180, n);
	simd_float4x4 viewProj = simd_mul(p.projection, p.view);
	PgRaster r = {0};
	pgRaster(&r, cells, n, plantAt, pglPlants, &p, viewProj, w, h, 1, NULL);
	for (int i = 0; i < PGL_PLANTS; i++) printf("PLANT_GROUND %s plant %c: %d pixels\n", pglPart, 'F' + i, pgCount(&r, i));
	for (int i = 0; i < PGL_PLANTS; i++) check(pgCount(&r, i) > 40, "(h/k) every plant is in view");
	// The CPU's light on each plant and its ground; the GPU's on the ground (gi_plant_ground's, settled) scales the first.
	double cpuPlant[PGL_PLANTS][3], cpuGround[PGL_PLANTS], gpuGround[PGL_PLANTS], traced[PGL_PLANTS], lrEach[PGL_PLANTS];
	for (int i = 0; i < PGL_PLANTS; i++) pglReference(cells, n, &p, pglPlants + i, cpuPlant[i], cpuGround + i);
	pgOn(s, true);
	mc_gipixel_plant_ground(s, 1);
	pgFresh(s);
	uint32_t frame = 30000;
	int settle = getenv("GI_PG_SETTLE") ? atoi(getenv("GI_PG_SETTLE")) : 400;
	for (int f = 0; f < settle; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
	double torch = .2126 * pgTorch[0] + .7152 * pgTorch[1] + .0722 * pgTorch[2];
	for (int i = 0; i < PGL_PLANTS; i++) {
		double weight;
		gpuGround[i] = pgGroundLight(s, enc, &r, i, &weight);
		printf("PLANT_GROUND %s %c CPU: plant %.4f (lower half %.4f, upper %.4f), its ground's nodes %.4f; the pass's light %.4f (weight "
		       "%.2f; %s)\n", pglPart, 'F' + i, cpuPlant[i][0], cpuPlant[i][1], cpuPlant[i][2], cpuGround[i], gpuGround[i], weight,
		       i == PGL_H ? "its ground's nodes" : "with the step beside it");
	}
	// (one scale for all: the GPU's light over the CPU's on H's ground, which no step changes. Without the step rule the GPU
	// over the CPU on F's, G's and H's grounds was 0.996, 0.982 and 1.021: the CPU's light is the trace's)
	double scale = gpuGround[PGL_H] / cpuGround[PGL_H];
	printf("PLANT_GROUND %s the GPU's light over the CPU's on H's ground %.3f\n", pglPart, scale);
	for (int i = 0; i < PGL_PLANTS; i++) {
		traced[i] = cpuPlant[i][0] * scale;
		lrEach[i] = traced[i] / torch;
	}
	pgRaster(&r, cells, n, plantAt, pglPlants, &p, viewProj, w, h, 1, lrEach);
	int starts = getenv("GI_PG_STARTS") ? atoi(getenv("GI_PG_STARTS")) : 4, frames = getenv("GI_PG_FRAMES") ? atoi(getenv("GI_PG_FRAMES")) : 300;
	const char *csv = getenv("GI_PG_CSV");
	FILE *out = csv ? fopen(csv, "w") : NULL;
	if (out) fprintf(out, "start,frame,plant,composed,ground,weight\n");
	double raster[PGL_PLANTS];
	{
		pgOn(s, false);
		pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
		float *v = pixels(enc, scene);
		for (int i = 0; i < PGL_PLANTS; i++) raster[i] = pgMean(v, &r, i, pgAlbedoLum());
		free(v);
		pgOn(s, true);
	}
	double meanOf[16][PGL_PLANTS], lowOf[16][PGL_PLANTS], highOf[16][PGL_PLANTS], flipOf[16][PGL_PLANTS], flipLow[16][PGL_PLANTS], firstLow[PGL_PLANTS], firstHigh[PGL_PLANTS];
	for (int i = 0; i < PGL_PLANTS; i++) {
		firstLow[i] = 1e9;
		firstHigh[i] = 0;
	}
	if (starts > 16) starts = 16;
	for (int start = 0; start < starts; start++) {
		pgFresh(s);
		frame = 100000 * (start + 1);
		for (int i = 0; i < PGL_PLANTS; i++) {
			meanOf[start][i] = 0;
			lowOf[start][i] = 1e9;
			highOf[start][i] = 0;
		}
		int counted = 0;
		for (int f = 0; f < frames; f++) {
			pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
			float *v = pixels(enc, scene);
			bool late = f >= frames / 3;
			for (int i = 0; i < PGL_PLANTS; i++) {
				double c = pgMean(v, &r, i, pgAlbedoLum()), weight = 0, ground = out ? pgGroundLight(s, enc, &r, i, &weight) : 0;
				if (out) fprintf(out, "%d,%d,%c,%.5f,%.5f,%.3f\n", start, f, 'F' + i, c, ground, weight);
				if (f < 32) {
					firstLow[i] = fmin(firstLow[i], c);
					firstHigh[i] = fmax(firstHigh[i], c);
				}
				if (!late) continue;
				meanOf[start][i] += c;
				lowOf[start][i] = fmin(lowOf[start][i], c);
				highOf[start][i] = fmax(highOf[start][i], c);
			}
			counted += late;
			free(v);
		}
		for (int i = 0; i < PGL_PLANTS; i++) meanOf[start][i] /= counted;
		// GI_PG_FLIP: as the game's stills were taken, the switch off for 200 frames and on again for 200, then read
		if (getenv("GI_PG_FLIP")) {
			// (and the least of each frame from the 150th to the 249th after it: the stills' spread in time). GI_PG_FLIP=traced:
			// as the game's flip to traced plants and back, where each plant's cell becomes a model cell and back again, two
			// geometry edits (the light cache starts the nodes within two blocks of each anew); here empty model cells, so the
			// edits without the plants' shade, which the edit back wipes from the nodes near them in any case.
			bool traced = !strcmp(getenv("GI_PG_FLIP"), "traced");
			pgOn(s, false);
			if (traced) {
				for (int i = 0; i < PGL_PLANTS; i++) cells[giIndex(pglPlants[i].cell[0], pglPlants[i].cell[1], pglPlants[i].cell[2], n)].albedo[3] = 2;
				publish(g, cells, gp);
			}
			for (int f = 0; f < 200; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
			if (traced) {
				for (int i = 0; i < PGL_PLANTS; i++) cells[giIndex(pglPlants[i].cell[0], pglPlants[i].cell[1], pglPlants[i].cell[2], n)].albedo[3] = 0;
				publish(g, cells, gp);
			}
			pgOn(s, true);
			for (int i = 0; i < PGL_PLANTS; i++) flipLow[start][i] = 1e9;
			for (int f = 0; f < 250; f++) {
				pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
				if (f < 150) continue;
				float *v = pixels(enc, scene);
				for (int i = 0; i < PGL_PLANTS; i++) {
					double c = pgMean(v, &r, i, pgAlbedoLum());
					if (f == 199) flipOf[start][i] = c;
					flipLow[start][i] = fmin(flipLow[start][i], c);
				}
				free(v);
			}
		}
	}
	if (out) fclose(out);
	int failures = 0;
	if (getenv("GI_PG_FLIP"))
		for (int i = 0; i < PGL_PLANTS; i++) {
			printf("PLANT_GROUND %s %c after the switch off for 200 frames and on for 200, over the raster:", pglPart, 'F' + i);
			double at[16], least[16];
			for (int start = 0; start < starts; start++) printf(" %.3f", (at[start] = flipOf[start][i] / raster[i]));
			printf("\nPLANT_GROUND %s %c the least of frames 150 to 249 after it, over the raster:", pglPart, 'F' + i);
			for (int start = 0; start < starts; start++) printf(" %.3f", (least[start] = flipLow[start][i] / raster[i]));
			qsort(at, starts, sizeof(double), pglOrder);
			qsort(least, starts, sizeof(double), pglOrder);
			printf("\nPLANT_GROUND %s %c flip, %d starts: at frame 200 least %.3f, lowest quarter %.3f, median %.3f; the least of frames 150 "
			       "to 249 least %.3f, lowest quarter %.3f, median %.3f\n", pglPart, 'F' + i, starts, at[0], at[starts / 4], at[starts / 2], least[0],
			       least[starts / 4], least[starts / 2]);
		}
	double settled[PGL_PLANTS];
	for (int i = 0; i < PGL_PLANTS; i++) {
		double least = 1e9, most = 0, all = 0;
		printf("PLANT_GROUND %s %c raster %.4f, traced %.4f; with the switch, frames %d to %d of each start, mean (least-most):", pglPart, 'F' + i,
		       raster[i], traced[i], frames / 3, frames - 1);
		for (int start = 0; start < starts; start++) {
			printf(" %.4f (%.4f-%.4f)", meanOf[start][i], lowOf[start][i], highOf[start][i]);
			least = fmin(least, meanOf[start][i]);
			most = fmax(most, meanOf[start][i]);
			all += meanOf[start][i];
		}
		all /= starts;
		settled[i] = all;
		printf("\nPLANT_GROUND %s %c over the raster: mean %.3f, starts %.3f to %.3f; over its traced light %.3f\n", pglPart, 'F' + i, all / raster[i],
		       least / raster[i], most / raster[i], all / traced[i]);
		printf("PLANT_GROUND %s %c on the first 32 frames from an empty cache: %.3f to %.3f of its settled light\n", pglPart, 'F' + i,
		       firstLow[i] / all, firstHigh[i] / all);
		if (i == PGL_H) continue; // (open ground, no step beside it: what the ground gives; printed only)
		if (!(least > .85 * traced[i] && (most - least) < .1 * raster[i] && most <= raster[i] * 1.0001)) {
			printf("FAIL %s %c beside the block with the lamp: starts %.4f to %.4f, traced %.4f, raster %.4f\n", pglPart, 'F' + i, least, most,
			       traced[i], raster[i]);
			failures++;
		} else
			printf("PASS %s %c beside the block with the lamp: every start at least 0.85 of its traced light (%.3f to %.3f), within 0.1 of "
			       "its raster light of each other\n", pglPart, 'F' + i, least / traced[i], most / traced[i]);
		if (!(firstLow[i] > .6 * all && firstHigh[i] <= raster[i] * 1.0001)) {
			printf("FAIL %s %c from an empty cache: %.4f to %.4f, settled %.4f, raster %.4f\n", pglPart, 'F' + i, firstLow[i], firstHigh[i], all,
			       raster[i]);
			failures++;
		}
	}
	// Turned away for 150 frames and back: F and G on the first 16 frames back within 0.8 to 1.25 of their settled light.
	{
		GiPixelParams away = p;
		lcCamera(&away, proj, (simd_float3){12.5f, 14, 8}, 40, 0, n);
		PgRaster turned = {0};
		pgRaster(&turned, cells, n, plantAt, pglPlants, &away, simd_mul(away.projection, away.view), w, h, 1, lrEach);
		check(pgCount(&turned, PGL_F) == 0 && pgCount(&turned, PGL_G) == 0, "(h/k) turned away, F and G are out of view");
		for (int f = 0; f < 150; f++) pgFrame(s, g, enc, scene, depth, &away, &turned, false, frame++, f == 0);
		pgRasterFree(&turned);
		double low[2] = {1e9, 1e9}, high[2] = {0, 0}, back[2][16];
		for (int f = 0; f < 16; f++) {
			pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
			float *v = pixels(enc, scene);
			for (int k = 0; k < 2; k++) {
				double c = back[k][f] = pgMean(v, &r, k, pgAlbedoLum());
				low[k] = fmin(low[k], c);
				high[k] = fmax(high[k], c);
			}
			free(v);
		}
		for (int k = 0; k < 2; k++) {
			printf("PLANT_GROUND %s %c back after 150 frames, over its settled light by frame:", pglPart, 'F' + k);
			for (int f = 0; f < 16; f++) printf(" %.3f", back[k][f] / settled[k]);
			printf("\nPLANT_GROUND %s %c back after 150 frames: %.3f to %.3f of its settled light\n", pglPart, 'F' + k, low[k] / settled[k], high[k] / settled[k]);
			if (!(low[k] > .8 * settled[k] && high[k] < 1.25 * settled[k])) {
				printf("FAIL %s %c turned back\n", pglPart, 'F' + k);
				failures++;
			}
		}
	}
	pgRasterFree(&r);
	free(plantAt);
	return failures;
}
// (i) Terraces at night: a slope of treads one block high (GI_PG_DEPTH deep, default 2) rising away from the camera, plants
// S to X on the treads at the foot of each riser (beside a step), R on the flat top (no step), under the faint moon and the
// night sky alone, which give the plants the traced light the game's terraces had (0.0044). For study, GI_PG_TCORNERS (0 to
// 4) lamps at the yard's corners and GI_PG_TMANY more drawn once at least GI_PG_TFAR blocks (6) from every plant; lamps at a
// plant's height light its quads from the side and its ground at a grazing angle, as H's in (h). Each plant's raster light
// is 4.8 times its traced light (as on the game's terraces: 0.021 against 0.0044), so its share kept is its ground's light
// over its traced light. Over GI_PG_STARTS starts (4) of 300 frames, each plant beside a step must come within 15% of its
// traced light (the mean of each start's last two thirds). Printed beside: the CPU's light on each plant's ground, on the
// open ground of its height beside it and on the step's top, and the pass's light over the CPU's on its ground.
enum { PGT_PLANTS = 7 };
static int pgtDepth(void) {
	int d = getenv("GI_PG_DEPTH") ? atoi(getenv("GI_PG_DEPTH")) : 2;
	return d < 1 ? 1 : d > 4 ? 4 : d;
}
// The terrain's top in column z: y 4 before z 10, then a tread of `depth` cells for each block up, flat from 9.
static int pgtTop(int z, int depth) {
	int top = z < 10 ? 4 : 5 + (z - 10) / depth;
	return top > 9 ? 9 : top;
}
static void pgtScene(GiCell *cells, int n, int depth, PgPlant plants[PGT_PLANTS]) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool solid = y <= pgtTop(z, depth);
				c->sky[0] = solid ? 0 : 1;
				if (!solid) continue;
				for (int k = 0; k < 3; k++) c->albedo[k] = .35f;
				c->albedo[3] = 1;
				for (int f = 0; f < 6; f++)
					for (int k = 0; k < 3; k++) c->faces[f][k] = .35f;
			}
	// the plants: at the back of treads 1 to 3 (the riser of the next tread beside them), x 13 and 18; R on the flat top
	for (int k = 1, i = 0; k <= 3; k++)
		for (int s = 0; s < 2; s++, i++) {
			int z = 10 + depth * (k + 1) - 1;
			plants[i] = (PgPlant){{s ? 18 : 13, pgtTop(z, depth) + 1, z}, 1, 10.f / 15, 0};
		}
	plants[6] = (PgPlant){{15, 10, 10 + 5 * depth + 2}, 1, 10.f / 15, 0};
	const int corners[4][2] = {{2, 2}, {29, 3}, {2, 29}, {29, 28}};
	pglLampTotal = 0;
	for (int i = 0; i < (getenv("GI_PG_TCORNERS") ? atoi(getenv("GI_PG_TCORNERS")) : 0) && i < 4; i++) {
		pglLamps[pglLampTotal][0] = corners[i][0];
		pglLamps[pglLampTotal][1] = pgtTop(corners[i][1], depth) + 1;
		pglLamps[pglLampTotal++][2] = corners[i][1];
	}
	int many = getenv("GI_PG_TMANY") ? atoi(getenv("GI_PG_TMANY")) : 0, far = getenv("GI_PG_TFAR") ? atoi(getenv("GI_PG_TFAR")) : 6;
	uint32_t rng = 0x7f4a7c15u;
	for (int tries = 0; many > 0 && pglLampTotal < PGL_LAMPS_MOST && tries < 100000; tries++) {
		int x = 1 + pglRandom(&rng) % 30, z = 1 + pglRandom(&rng) % 30;
		bool near = false;
		for (int i = 0; i < PGT_PLANTS; i++) near = near || (abs(x - plants[i].cell[0]) < far && abs(z - plants[i].cell[2]) < far);
		for (int i = 0; i < pglLampTotal; i++) near = near || (pglLamps[i][0] == x && pglLamps[i][2] == z);
		if (near) continue;
		pglLamps[pglLampTotal][0] = x;
		pglLamps[pglLampTotal][1] = pgtTop(z, depth) + 1;
		pglLamps[pglLampTotal++][2] = z;
		many--;
	}
	for (int i = 0; i < pglLampTotal; i++) {
		GiCell *lamp = cells + giIndex(pglLamps[i][0], pglLamps[i][1], pglLamps[i][2], n);
		lamp->emission[0] = 2.4f;
		lamp->emission[1] = 1.9f;
		lamp->emission[2] = 1.3f;
		lamp->emission[3] = 1;
	}
	if (!pglLampTotal) pglLampTotal = -1; // (none: not the lamp on a block's)
}
// (l) A stone step lit from afar: the night yard, a stone block one high at (15, 5, 19), a lamp on a post two high at (15, 7,
// 22) north of it, the plant J south of the block at (15, 5, 18), in its shadow, its raster light 4.8 times its traced
// light. Returns the failures.
static int pgsStone(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                    GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool solid = y <= 4 || (x == 15 && ((y == 5 && z == 19) || ((y == 5 || y == 6) && z == 22)));
				c->sky[0] = solid ? 0 : 1;
				if (!solid) continue;
				for (int k = 0; k < 3; k++) c->albedo[k] = .35f;
				c->albedo[3] = 1;
				for (int f = 0; f < 6; f++)
					for (int k = 0; k < 3; k++) c->faces[f][k] = .35f;
			}
	GiCell *lamp = cells + giIndex(15, 7, 22, n);
	lamp->emission[0] = 2.4f;
	lamp->emission[1] = 1.9f;
	lamp->emission[2] = 1.3f;
	lamp->emission[3] = 1;
	pglLampTotal = 1;
	pglLamps[0][0] = 15;
	pglLamps[0][1] = 7;
	pglLamps[0][2] = 22;
	publish(g, cells, gp);
	const PgPlant plants[1] = {{{15, 5, 18}, 1, 10.f / 15, 0}};
	int8_t *plantAt = malloc((size_t)n * n * n);
	pgPlantMap(plantAt, n, plants, 1);
	pgLight(&p);
	lcCamera(&p, lcLens(w, h), (simd_float3){15.5f, 12, 10}, 40, 180, n);
	simd_float4x4 viewProj = simd_mul(p.projection, p.view);
	double plant[3], ground;
	pglReference(cells, n, &p, plants, plant, &ground);
	double torch = .2126 * pgTorch[0] + .7152 * pgTorch[1] + .0722 * pgTorch[2], lr = 4.8 * plant[0] / torch;
	PgRaster r = {0};
	pgRaster(&r, cells, n, plantAt, plants, &p, viewProj, w, h, 1, &lr);
	check(pgCount(&r, 0) > 40, "(l) the plant is in view");
	pgOn(s, true);
	mc_gipixel_plant_ground(s, 1);
	pgFresh(s);
	uint32_t frame = 800000;
	double mean = 0;
	for (int f = 0; f < 300; f++) {
		pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
		if (f < 200) continue;
		float *v = pixels(enc, scene);
		mean += pgMean(v, &r, 0, pgAlbedoLum()) / 100;
		free(v);
	}
	double weight, pass = pgGroundLight(s, enc, &r, 0, &weight), topGround;
	PgPlant step = {{15, 6, 19}, 1, 10.f / 15, 0}; // (the step's top, for the CPU's light on it)
	uint32_t rng = 0x6c8e9cf5u;
	topGround = pglGround(cells, n, &p, step.cell[0], step.cell[1], step.cell[2], &rng);
	printf("PLANT_GROUND (l) J beside a stone step lit from afar: CPU plant %.5f (lower %.5f, upper %.5f), its ground %.5f, the step's top %.5f; "
	       "the pass's light %.5f (%.3f of its ground's); J over its traced light %.3f\n", plant[0], plant[1], plant[2], ground, topGround, pass,
	       pass / ground, mean / plant[0]);
	int failures = 0;
	if (!(pass > .7 * ground && pass < 1.4 * ground && mean <= 1.0001 * plant[0] && topGround > 4 * ground)) {
		printf("FAIL (l) J beside a stone step lit from afar: the pass's light is not its ground's alone\n");
		failures++;
	} else
		printf("PASS (l) J beside a stone step lit from afar reads its ground alone (the step's top holds %.1f times its ground's light)\n",
		       topGround / ground);
	pgRasterFree(&r);
	free(plantAt);
	pglLampTotal = 0;
	return failures;
}
// (j) Day under a tree (printed only; GI_PLANT_GROUND_ONLY=day runs it alone): ground y 4 in daylight (a sun of luminance
// about 1 and a sky of about 0.3), a canopy of blocks two high (y 9 and 10, x 9 to 21, z 13 to 25, GI_PG_HOLES of its cells
// open, default 0.15, drawn once) on a trunk, plants J to M under it and N in the open. For each: the pass's light (its
// ground's nodes) beside the CPU's on its ground and on its quads (no direct sun: the raster's), and the same with every
// other open cell over ground holding grass whose quads stop GI_PG_COVER of the rays crossing them (default 0.5): what the
// trace sees with Grass and flowers on, where the plants are traced and shade each other, and what the light cache sees
// with them off, where they are not.
enum { PGJ_PLANTS = 5 };
static void pgjDay(GiPixelParams *p) {
	p->settings = (simd_float4){1, 0, 2, 3};
	p->control = (simd_uint4){1, 2, 0, 1};
	p->moving = (simd_float4){0};
	p->sun = (simd_float4){1.05f, .97f, .85f, 0};
	p->lightDir = simd_normalize((simd_float4){-.3f, .8f, .4f, 0});
	p->sky = (simd_float4){.24f, .3f, .4f, 0};
}
static void pgjDayTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	double holes = getenv("GI_PG_HOLES") ? atof(getenv("GI_PG_HOLES")) : .15, cover = getenv("GI_PG_COVER") ? atof(getenv("GI_PG_COVER")) : .5;
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	uint32_t rng = 0xabcdef1u;
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool canopy = y >= 9 && y <= 10 && x >= 9 && x <= 21 && z >= 13 && z <= 25 && pglUniform(&rng) >= holes;
				bool solid = y <= 4 || canopy || (x == 15 && z == 19 && y >= 5 && y <= 8);
				c->sky[0] = solid ? 0 : 1;
				if (!solid) continue;
				for (int k = 0; k < 3; k++) c->albedo[k] = .35f;
				c->albedo[3] = 1;
				for (int f = 0; f < 6; f++)
					for (int k = 0; k < 3; k++) c->faces[f][k] = .35f;
			}
	pglLampTotal = -1; // (no lamps)
	const PgPlant plants[PGJ_PLANTS] = {{{13, 5, 17}, 1, 10.f / 15, 0}, {{17, 5, 17}, 1, 10.f / 15, 0}, {{12, 5, 21}, 1, 10.f / 15, 0},
	                                    {{18, 5, 22}, 1, 10.f / 15, 0}, {{24, 5, 16}, 1, 10.f / 15, 0}};
	publish(g, cells, gp);
	int8_t *plantAt = malloc((size_t)n * n * n);
	pgPlantMap(plantAt, n, plants, PGJ_PLANTS);
	pgjDay(&p);
	simd_float4x4 proj = lcLens(w, h);
	lcCamera(&p, proj, (simd_float3){15.5f, 7.5f, 7}, 12, 180, n);
	PgRaster r = {0};
	pgRaster(&r, cells, n, plantAt, plants, &p, simd_mul(p.projection, p.view), w, h, .3f, NULL);
	printf("PLANT_GROUND (j) day under a tree, canopy %.0f%% open, traced grass stopping %.2f of the rays crossing a quad; plants' pixels:",
	       holes * 100, cover);
	for (int i = 0; i < PGJ_PLANTS; i++) printf(" %d", pgCount(&r, i));
	printf("\n");
	pgOn(s, true);
	mc_gipixel_plant_ground(s, 1);
	pgFresh(s);
	uint32_t frame = 900000;
	for (int f = 0; f < 300; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
	for (int i = 0; i < PGJ_PLANTS; i++) {
		double weight, gpu = pgGroundLight(s, enc, &r, i, &weight), plant[3], ground, plantGrass[3], groundGrass;
		pglCover = 0;
		pglReference(cells, n, &p, plants + i, plant, &ground);
		pglCover = cover;
		pglSelf[0] = plants[i].cell[0];
		pglSelf[1] = plants[i].cell[2];
		pglReference(cells, n, &p, plants + i, plantGrass, &groundGrass);
		pglCover = 0;
		printf("PLANT_GROUND (j) %c %s: the pass's light %.4f (weight %.2f), the CPU's on its ground %.4f (GPU over CPU %.3f); on its quads "
		       "%.4f, ground over quads %.2f. With traced grass: quads %.4f (lower %.4f, upper %.4f), ground %.4f; the pass's light over "
		       "those quads %.2f\n", "JKLMN"[i], i < 4 ? "under the canopy" : "in the open", gpu, weight, ground, gpu / ground, plant[0],
		       ground / plant[0], plantGrass[0], plantGrass[1], plantGrass[2], groundGrass, gpu / plantGrass[0]);
	}
	pgRasterFree(&r);
	free(plantAt);
	pglSelf[0] = pglSelf[1] = -1;
	pglLampTotal = 0;
}
static int pgtTerraces(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height, treads = pgtDepth();
	PgPlant plants[PGT_PLANTS];
	pgtScene(cells, n, treads, plants);
	publish(g, cells, gp);
	int8_t *plantAt = malloc((size_t)n * n * n);
	pgPlantMap(plantAt, n, plants, PGT_PLANTS);
	pgLight(&p);
	simd_float4x4 proj = lcLens(w, h);
	lcCamera(&p, proj, (simd_float3){15.5f, 15, 6}, 35, 180, n);
	simd_float4x4 viewProj = simd_mul(p.projection, p.view);
	PgRaster r = {0};
	pgRaster(&r, cells, n, plantAt, plants, &p, viewProj, w, h, 1, NULL);
	printf("PLANT_GROUND (i) terraces %d deep, %d lamps; plants' pixels:", treads, pglLampCount());
	for (int i = 0; i < PGT_PLANTS; i++) printf(" %d", pgCount(&r, i));
	printf("\n");
	for (int i = 0; i < PGT_PLANTS; i++) check(pgCount(&r, i) > 20, "(i) every plant is in view");
	// The CPU: each plant's quads and ground, the open ground of its height beside it and the step's top
	double traced[PGT_PLANTS], own[PGT_PLANTS], lrEach[PGT_PLANTS];
	double torch = .2126 * pgTorch[0] + .7152 * pgTorch[1] + .0722 * pgTorch[2];
	for (int i = 0; i < PGT_PLANTS; i++) {
		double plant[3];
		pglReference(cells, n, &p, plants + i, plant, own + i);
		traced[i] = plant[0];
		lrEach[i] = 4.8 * traced[i] / torch;
		int c[3] = {plants[i].cell[0], plants[i].cell[1] - 1, plants[i].cell[2]};
		const int beside[4][2] = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}};
		uint32_t rng = 0x51ed270bu ^ (uint32_t)i;
		printf("PLANT_GROUND (i) %c CPU: plant %.5f (lower %.5f, upper %.5f), its ground %.5f;", "STUVWXR"[i], plant[0], plant[1], plant[2], own[i]);
		for (int k = 0; k < 4; k++) {
			int x = c[0] + beside[k][0], z = c[2] + beside[k][1];
			float k0 = cells[giIndex(x, c[1], z, n)].albedo[3], k1 = cells[giIndex(x, c[1] + 1, z, n)].albedo[3],
			      k2 = cells[giIndex(x, c[1] + 2, z, n)].albedo[3];
			if (k0 >= 1 && k1 >= 1 && k2 == 0)
				printf(" step %+d,%+d top %.5f;", beside[k][0], beside[k][1], pglGround(cells, n, &p, x, c[1] + 2, z, &rng));
			else if (k0 >= 1 && k1 == 0)
				printf(" open %+d,%+d %.5f;", beside[k][0], beside[k][1], pglGround(cells, n, &p, x, c[1] + 1, z, &rng));
		}
		printf("\n");
	}
	pgRaster(&r, cells, n, plantAt, plants, &p, viewProj, w, h, 1, lrEach);
	pgOn(s, true);
	mc_gipixel_plant_ground(s, 1);
	int starts = getenv("GI_PG_STARTS") ? atoi(getenv("GI_PG_STARTS")) : 4, frames = getenv("GI_PG_FRAMES") ? atoi(getenv("GI_PG_FRAMES")) : 300;
	if (starts > 16) starts = 16;
	double meanOf[16][PGT_PLANTS], pass[16][PGT_PLANTS], weightOf[16][PGT_PLANTS], flipOf[16][PGT_PLANTS];
	uint32_t frame = 400000;
	for (int start = 0; start < starts; start++) {
		pgFresh(s);
		frame = 400000 + 100000 * start;
		int counted = 0;
		for (int i = 0; i < PGT_PLANTS; i++) meanOf[start][i] = pass[start][i] = 0;
		for (int f = 0; f < frames; f++) {
			pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
			if (f < frames / 3) continue;
			float *v = pixels(enc, scene);
			for (int i = 0; i < PGT_PLANTS; i++) meanOf[start][i] += pgMean(v, &r, i, pgAlbedoLum());
			free(v);
			counted++;
		}
		for (int i = 0; i < PGT_PLANTS; i++) {
			meanOf[start][i] /= counted;
			pass[start][i] = pgGroundLight(s, enc, &r, i, &weightOf[start][i]);
		}
		// GI_PG_FLIP: the switch off for 200 frames and on for 200, as the game's stills were taken (there the traced plants'
		// view between them), then read
		if (getenv("GI_PG_FLIP")) {
			pgOn(s, false);
			for (int f = 0; f < 200; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
			pgOn(s, true);
			for (int f = 0; f < 200; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
			float *v = pixels(enc, scene);
			for (int i = 0; i < PGT_PLANTS; i++) flipOf[start][i] = pgMean(v, &r, i, pgAlbedoLum()) / traced[i];
			free(v);
		}
	}
	int failures = 0;
	double worst = 1;
	for (int i = 0; i < PGT_PLANTS; i++) {
		double all = 0, least = 1e9, most = 0, read = 0, lightest = 1;
		printf("PLANT_GROUND (i) %c over its traced light, by start:", "STUVWXR"[i]);
		for (int start = 0; start < starts; start++) {
			double v = meanOf[start][i] / traced[i];
			printf(" %.3f", v);
			all += v / starts;
			least = fmin(least, v);
			most = fmax(most, v);
			read += pass[start][i] / starts;
			lightest = fmin(lightest, weightOf[start][i]);
		}
		printf("; mean %.3f; the pass's light %.5f (%.3f of the CPU's on its ground), least weight %.2f\n", all, read, read / own[i], lightest);
		if (getenv("GI_PG_FLIP")) {
			printf("PLANT_GROUND (i) %c after the switch off for 200 frames and on for 200, over its traced light:", "STUVWXR"[i]);
			for (int start = 0; start < starts; start++) printf(" %.3f", flipOf[start][i]);
			printf("\n");
		}
		if (i == 6) continue; // (R, no step: printed only)
		if (fabs(all - 1) > fabs(worst - 1)) worst = all;
		if (!(least > .85 && most < 1.15)) {
			printf("FAIL (i) %c on a terrace beside the step: %.3f to %.3f of its traced light\n", "STUVWXR"[i], least, most);
			failures++;
		}
	}
	if (!failures) printf("PASS (i) plants on terraces within 15%% of their traced light (furthest %.3f)\n", worst);
	pgRasterFree(&r);
	free(plantAt);
	pglLampTotal = 0; // (the lamp on a block's lamps are drawn again when next asked for)
	return failures;
}
// (n) Blades over the column beside (pgnEdges; GI_PLANT_GROUND_ONLY=edges alone): plants drawn with the game's offset (a
// quarter block towards x, as vanilla moves short grass and flowers) and swaying (their tops sheared by up to GI_PG_SWAY of a
// block, default 0.1, over a 40-frame cycle), under the TAA's jitter (32 phases), so that blades cross into the column beside
// and which pixel leads each 2x2 block moves from frame to frame. P at a ledge (the column beside drops four blocks), Q at a
// shore (the column beside is a trench two deep, its bed lit like the ground), S beside a block with a lamp on it (its blades
// over the open ground on the far side), T on open ground (the same offset and sway, no edge). Each plant's raster light is
// 0.1 per unit albedo. Over 64 frames after 300 settled: each plant's light per frame against its light held still without
// the jitter, the largest change from one frame to the next, the share of its pixels over three times that light and the
// share whose light doubles or halves from one frame to the next. With GI_PG_EDGES_ASSERT=1 a plant may change by at most a
// tenth between frames and at most 0.5% of its pixels may double or halve. GI_PG_SHIFT sets the offset (0: none).
enum { PGN_P, PGN_Q, PGN_S, PGN_T, PGN_PLANTS };
static const PgPlant pgnPlants[PGN_PLANTS] = {{{19, 5, 12}, 1, 10.f / 15, 0}, {{19, 5, 18}, 1, 10.f / 15, 0}, {{12, 5, 15}, 1, 10.f / 15, 0},
                                              {{15, 5, 21}, 1, 10.f / 15, 0}};
// One plant's crossed quads moved by `shift` (x, z) at its foot and sheared by `sway` (x, z) at its top, hit by o + t d
// with t in [t0, t1): the nearest t, or -1.
static double pgnQuads(const int cell[3], double top, const double shift[2], const double sway[2], const double o[3], const double d[3],
                       double t0, double t1) {
	double cx = cell[0] + .5 + shift[0], cz = cell[2] + .5 + shift[1], best = -1;
	for (int q = 0; q < 2; q++) {
		double nx = 1, nz = q ? 1 : -1;
		// nx (x - cx - sway.x h / top) + nz (z - cz - sway.z h / top) = 0, h = y - cell.y
		double a = nx * (d[0] - sway[0] * d[1] / top) + nz * (d[2] - sway[1] * d[1] / top);
		double b = nx * (o[0] - cx - sway[0] * (o[1] - cell[1]) / top) + nz * (o[2] - cz - sway[1] * (o[1] - cell[1]) / top);
		if (fabs(a) < 1e-12) continue;
		double t = -b / a;
		if (t < t0 || t >= t1) continue;
		double y = o[1] + t * d[1] - cell[1], x = o[0] + t * d[0] - cx - sway[0] * y / top;
		if (fabs(x) > .45 || y < 0 || y > top) continue;
		if (best < 0 || t < best) best = t;
	}
	return best;
}
// The raster with the plants moved and swayed: the terrain as pgRaster draws it (no plants), then each plant's quads
// tested on every pixel in front of the terrain.
static void pgnRaster(PgRaster *r, const GiCell *cells, int n, const int8_t *none, const GiPixelParams *p, simd_float4x4 viewProj, int w,
                      int h, double lr, const double sway[2]) {
	pgRaster(r, cells, n, none, pgnPlants, p, viewProj, w, h, (float)lr, NULL);
	float eye[3];
	wrEye(p, eye);
	const double shift[2] = {getenv("GI_PG_SHIFT") ? atof(getenv("GI_PG_SHIFT")) : .25, 0};
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = y * w + x;
			float q[3];
			wrUnproject(p, x + .5f, y + .5f, .5f, q);
			double o[3], d[3], len = 0;
			for (int k = 0; k < 3; k++) {
				d[k] = q[k] - eye[k];
				len += d[k] * d[k];
			}
			len = sqrt(len);
			for (int k = 0; k < 3; k++) {
				d[k] /= len;
				o[k] = eye[k] - p->grid[k];
			}
			int cell[3];
			double normal[3], near;
			double t = wrWalk(cells, n, o, d, 1e9, cell, normal, &near), best = -1;
			int id = -1;
			for (int k = 0; k < PGN_PLANTS; k++) {
				double hit = pgnQuads(pgnPlants[k].cell, .9, shift, sway, o, d, 0, t >= 0 ? t : 1e9);
				if (hit >= 0 && (best < 0 || hit < best)) {
					best = hit;
					id = k;
				}
			}
			if (id < 0) continue;
			simd_float4 world = {eye[0] + d[0] * best, eye[1] + d[1] * best, eye[2] + d[2] * best, 1};
			simd_float4 clip = simd_mul(viewProj, world);
			r->depth[i] = clip.z / clip.w;
			r->plant[i] = (int8_t)id;
			uint16_t guide = (uint16_t)(0x6e00u + 511u);
			for (int k = 0; k < 3; k++) {
				float light = pgAlbedo[k] * pgTorch[k] * (float)lr;
				r->material[4 * i + k] = (_Float16)pgAlbedo[k];
				r->replaced[4 * i + k] = (_Float16)light;
				r->base[4 * i + k] = (_Float16)light;
			}
			memcpy(r->material + 4 * i + 3, &guide, sizeof guide);
			r->replaced[4 * i + 3] = (_Float16)pgnPlants[id].blockLight;
		}
}
static int pgnEdges(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                    GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				// the ledge: x 20 and up, z 8 to 15, down to y 0; the trench: x 20 to 21, z 16 to 21, bed y 2; the block at 11, 5, 15
				bool pit = x >= 20 && z >= 8 && z <= 15 && y >= 1, trench = x >= 20 && x <= 21 && z >= 16 && z <= 21 && y >= 3;
				bool solid = (y <= 4 && !pit && !trench) || (x == 11 && y == 5 && z == 15);
				c->sky[0] = solid ? 0 : 1;
				if (!solid) continue;
				for (int k = 0; k < 3; k++) c->albedo[k] = .35f;
				c->albedo[3] = 1;
				for (int f = 0; f < 6; f++)
					for (int k = 0; k < 3; k++) c->faces[f][k] = .35f;
			}
	const int lamps[2][3] = {{11, 6, 15}, {6, 5, 9}};
	for (int i = 0; i < 2; i++) {
		GiCell *lamp = cells + giIndex(lamps[i][0], lamps[i][1], lamps[i][2], n);
		lamp->emission[0] = 2.4f;
		lamp->emission[1] = 1.9f;
		lamp->emission[2] = 1.3f;
		lamp->emission[3] = 1;
	}
	publish(g, cells, gp);
	int8_t *none = malloc((size_t)n * n * n);
	memset(none, -1, (size_t)n * n * n);
	pgLight(&p);
	simd_float4x4 proj = lcLens(w, h);
	lcCamera(&p, proj, (simd_float3){15.5f, 11, 6}, 35, 180, n);
	simd_float4x4 view = p.view;
	double sway = getenv("GI_PG_SWAY") ? atof(getenv("GI_PG_SWAY")) : .1, lr = .1 / (.2126 * pgTorch[0] + .7152 * pgTorch[1] + .0722 * pgTorch[2]);
	PgRaster r = {0};
	const double still[2] = {0, 0};
	pgnRaster(&r, cells, n, none, &p, simd_mul(p.projection, view), w, h, lr, still);
	printf("PLANT_GROUND (n) pixels:");
	for (int i = 0; i < PGN_PLANTS; i++) printf(" %c %d", "PQST"[i], pgCount(&r, i));
	printf("\n");
	for (int i = 0; i < PGN_PLANTS; i++) check(pgCount(&r, i) > 40, "(n) every plant is in view");
	pgOn(s, true);
	mc_gipixel_plant_ground(s, 1);
	pgFresh(s);
	uint32_t frame = 900000;
	for (int f = 0; f < 300; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
	// (still and unjittered, settled: each plant's light)
	double base[PGN_PLANTS];
	{
		float *v = pixels(enc, scene);
		for (int i = 0; i < PGN_PLANTS; i++) base[i] = pgMean(v, &r, i, pgAlbedoLum());
		free(v);
	}
	const int frames = 64;
	double light[PGN_PLANTS][64], speck[PGN_PLANTS] = {0}, flick[PGN_PLANTS] = {0};
	float *prev = NULL;
	int8_t *prevPlant = malloc((size_t)w * h);
	for (int f = 0; f < frames; f++) {
		double phase = 2 * M_PI * f / 40, sheared[2] = {sway * sin(phase), .5 * sway * cos(phase)};
		simd_float4x4 jittered = fixtureJitteredProjection(proj, frame, 32, w, h);
		p.projection = jittered;
		p.invViewProj = simd_inverse(simd_mul(jittered, view));
		p.prevViewProj = simd_mul(fixtureJitteredProjection(proj, frame + 31, 32, w, h), view);
		pgnRaster(&r, cells, n, none, &p, simd_mul(jittered, view), w, h, lr, sheared);
		pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
		float *v = pixels(enc, scene);
		for (int i = 0; i < PGN_PLANTS; i++) {
			light[i][f] = pgMean(v, &r, i, pgAlbedoLum());
			int bright = 0, count = 0;
			for (int k = 0; k < w * h; k++) {
				if (r.plant[k] != i) continue;
				double l = (.2126 * v[4 * k] + .7152 * v[4 * k + 1] + .0722 * v[4 * k + 2]) / pgAlbedoLum();
				bright += l > 3 * base[i];
				count++;
			}
			speck[i] = fmax(speck[i], count ? (double)bright / count : 0);
			// (pixels of the plant on both frames whose light doubled or halved from the last frame)
			int flicked = 0, both = 0;
			for (int k = 0; prev && k < w * h; k++) {
				if (r.plant[k] != i || prevPlant[k] != i) continue;
				double a = .2126 * v[4 * k] + .7152 * v[4 * k + 1] + .0722 * v[4 * k + 2];
				double b = .2126 * prev[4 * k] + .7152 * prev[4 * k + 1] + .0722 * prev[4 * k + 2];
				flicked += a > 2 * b || b > 2 * a;
				both++;
			}
			flick[i] = fmax(flick[i], both ? (double)flicked / both : 0);
		}
		free(prev);
		prev = v;
		memcpy(prevPlant, r.plant, (size_t)w * h);
	}
	int failures = 0;
	for (int i = 0; i < PGN_PLANTS; i++) {
		double lo = 1e9, hi = 0, step = 0, mean = 0;
		for (int f = 0; f < frames; f++) {
			lo = fmin(lo, light[i][f]);
			hi = fmax(hi, light[i][f]);
			mean += light[i][f] / frames;
			if (f) step = fmax(step, fabs(light[i][f] - light[i][f - 1]) / fmin(light[i][f], light[i][f - 1]));
		}
		printf("PLANT_GROUND (n) %c still %.5f (raster %.3f of it); swaying under the jitter %.5f to %.5f (mean %.3f of still), the largest "
		       "change between frames %.3f, pixels over three times the still light up to %.1f%%, pixels doubling or halving between frames "
		       "up to %.1f%%\n", "PQST"[i], base[i], .1 / base[i], lo, hi, mean / base[i], step, 100 * speck[i], 100 * flick[i]);
		if ((step > .1 || flick[i] > .005) && getenv("GI_PG_EDGES_ASSERT")) {
			printf("FAIL (n) %c changes by %.3f between frames, %.1f%% of its pixels double or halve\n", "PQST"[i], step, 100 * flick[i]);
			failures++;
		}
	}
	free(prev);
	free(prevPlant);
	pgRasterFree(&r);
	free(none);
	return failures;
}
#endif
static void plantGroundTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                            GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the plants' ground fixture uses the 32-block scene");
#ifndef GI_PLANT_GROUND_BASE
	if (getenv("GI_PLANT_GROUND_COST")) {
		pgCost(s, g, enc, scene, depth, p, cells, gp);
		return;
	}
	if (getenv("GI_PLANT_GROUND_ONLY") && !strcmp(getenv("GI_PLANT_GROUND_ONLY"), "day")) {
		pgjDayTest(s, g, enc, scene, depth, p, cells, gp);
		pgOn(s, false);
		mc_gipixel_light_cache(s, 0, 1);
		return;
	}
	if (getenv("GI_PLANT_GROUND_ONLY") && !strcmp(getenv("GI_PLANT_GROUND_ONLY"), "terraces")) {
		check(pgtTerraces(s, g, enc, scene, depth, p, cells, gp) == 0, "(i) plants on terraces");
		pgOn(s, false);
		mc_gipixel_light_cache(s, 0, 1);
		return;
	}
	if (getenv("GI_PLANT_GROUND_ONLY") && !strcmp(getenv("GI_PLANT_GROUND_ONLY"), "edges")) {
		check(pgnEdges(s, g, enc, scene, depth, p, cells, gp) == 0, "(n) blades over the column beside");
		pgOn(s, false);
		mc_gipixel_light_cache(s, 0, 1);
		return;
	}
	if (getenv("GI_PLANT_GROUND_ONLY") && !strcmp(getenv("GI_PLANT_GROUND_ONLY"), "stone")) {
		check(pgsStone(s, g, enc, scene, depth, p, cells, gp) == 0, "(l) a stone step lit from afar");
		pgOn(s, false);
		mc_gipixel_light_cache(s, 0, 1);
		return;
	}
	if (getenv("GI_PLANT_GROUND_ONLY") && !strcmp(getenv("GI_PLANT_GROUND_ONLY"), "nook")) {
		pglNook = true;
		pglPart = "(k)";
		check(pglLampTest(s, g, enc, scene, depth, p, cells, gp) == 0, "(k) the plant in a nook beside a lamp on a block");
		pgOn(s, false);
		mc_gipixel_light_cache(s, 0, 1);
		return;
	}
	if (getenv("GI_PLANT_GROUND_ONLY") && !strcmp(getenv("GI_PLANT_GROUND_ONLY"), "lamp")) {
		check(pglLampTest(s, g, enc, scene, depth, p, cells, gp) == 0, "(h) the plant beside a lamp on a block");
		pgOn(s, false);
		mc_gipixel_light_cache(s, 0, 1);
		return;
	}
#endif
	pgScene(cells, n, false);
	publish(g, cells, gp);
	int8_t *plantAt = malloc((size_t)n * n * n);
	pgPlantMap(plantAt, n, pgPlants, PG_PLANTS);
	pgLight(&p);
	simd_float4x4 proj = lcLens(w, h);
	lcCamera(&p, proj, (simd_float3){12.5f, 14, 8}, 40, 180, n);
	simd_float4x4 viewProj = simd_mul(p.projection, p.view);
	PgRaster r = {0};
	pgRaster(&r, cells, n, plantAt, pgPlants, &p, viewProj, w, h, 1, NULL);
	for (int i = 0; i < PG_PLANTS; i++) printf("PLANT_GROUND plant %c: %d pixels\n", 'A' + i, pgCount(&r, i));
	printf("PLANT_GROUND ground ring beside B: %d pixels\n", pgCount(&r, -2));
	for (int i = 0; i < PG_PLANTS; i++) check(pgCount(&r, i) > 40, "every plant of the fixture is in view");
	check(pgCount(&r, -2) > 40, "the ground beside B is in view");
	// (d) switch off: the new guides and the old ones give the same frames
	pgOn(s, false);
	uint64_t zero[2], guided[2];
	pgHashes(s, g, enc, scene, depth, &p, &r, true, 1000, zero);
	if (getenv("GI_PLANT_GROUND_HASH")) {
		printf("PLANT_GROUND_HASH composed %016llx traced %016llx\n", zero[0], zero[1]);
		pgRasterFree(&r);
		free(plantAt);
		mc_gipixel_light_cache(s, 0, 1);
		return;
	}
#ifndef GI_PLANT_GROUND_BASE
	pgHashes(s, g, enc, scene, depth, &p, &r, false, 1000, guided);
	printf("PLANT_GROUND_HASH composed %016llx traced %016llx (the plants' guides, switch off)\n", guided[0], guided[1]);
	printf("PLANT_GROUND (d) switch off, guides as before: composed %016llx traced %016llx; with the plants' guides: %016llx %016llx\n",
	       zero[0], zero[1], guided[0], guided[1]);
	check(zero[0] == guided[0] && zero[1] == guided[1], "(d) switch off: the plants' guides change no frame");
	// The raster's light: 0.6 of the light cache's under A once settled (what gi_plant_ground reads there), so A's support is
	// 1 / 0.6 and B's what the moon gives its ground over that.
	mc_gipixel_plant_ground(s, 1); // (the pass runs here even with GI_PLANT_GROUND_OFF: the raster's light is the same)
	pgFresh(s);
	uint32_t frame = 2000;
	for (int f = 0; f < 96; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
	double weightA, groundA = pgGroundLight(s, enc, &r, PG_A, &weightA);
	check(groundA > 0 && weightA == 1, "the ground under A has light and its whole weight");
	pgOn(s, true);
	double torch = .2126 * pgTorch[0] + .7152 * pgTorch[1] + .0722 * pgTorch[2];
	float lr = (float)(.6 * groundA / torch);
	printf("PLANT_GROUND the light cache under A %.4f per unit albedo: the plants' raster light %.4f (luminance %.4f)\n", groundA, lr,
	       lr * torch);
	pgRaster(&r, cells, n, plantAt, pgPlants, &p, viewProj, w, h, lr, NULL);
	double raster = lr * torch; // a plant's raster light per unit albedo (luminance), what the switch off shows
	for (int f = 0; f < 96; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
	float *on = pixels(enc, scene);
	pgOn(s, false);
	pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
	float *off = pixels(enc, scene);
	pgOn(s, true);
	double a = pgMean(on, &r, PG_A, pgAlbedoLum()), aOff = pgMean(off, &r, PG_A, pgAlbedoLum());
	double b = pgMean(on, &r, PG_B, pgAlbedoLum()), bOff = pgMean(off, &r, PG_B, pgAlbedoLum());
	double ground = pgMean(on, &r, -2, .35), weightB, nodeB = pgGroundLight(s, enc, &r, PG_B, &weightB);
	double weightE;
	pgGroundLight(s, enc, &r, PG_E, &weightE);
	printf("PLANT_GROUND the light cache under B %.4f (weight %.3f; E's %.3f)\n", nodeB, weightB, weightE);
	check(weightB == 1 && weightE == 1, "every pixel of B and E reads its ground at its whole weight (half-size texels at their edges too)");
	printf("PLANT_GROUND raster light %.4f; A on %.4f off %.4f; B on %.4f off %.4f, the ground beside B %.4f (B over it %.3f)\n",
	       raster, a, aOff, b, bOff, ground, b / ground);
	int failures = 0;
	if (!(b / ground > .5 && b / ground < 2 && b < bOff / 3)) {
		printf("FAIL (a) B in the lamp's shadow: %.4f, the ground beside it %.4f, its raster light %.4f\n", b, ground, bOff);
		failures++;
	} else printf("PASS (a) B in the lamp's shadow goes dark like the ground: %.3f of it, %.3f of its raster light\n", b / ground, b / bOff);
	if (!(fabs(a / aOff - 1) < .005)) {
		printf("FAIL (b) A beside the lamp: %.4f, its raster light %.4f\n", a, aOff);
		failures++;
	} else printf("PASS (b) A beside the lamp keeps its raster light (%.4f of it)\n", a / aOff);
	bool same[2] = {pgSamePixels(on, off, &r, PG_D), pgSamePixels(on, off, &r, PG_C)};
	if (!same[0]) {
		printf("FAIL (c) D, an emissive layer at block light 15, changed\n");
		failures++;
	} else printf("PASS (c) D, an emissive layer, is its raster colour bit for bit\n");
	if (!same[1]) {
		printf("FAIL (e) C, hanging with no ground below, changed\n");
		failures++;
	} else printf("PASS (e) C, with no ground found, is its raster colour bit for bit\n");
	free(on);
	free(off);
	// (f) from an empty cache; (g) turned away for 150 frames and back. B and E, each against its own settled and raster light.
	const int watched[2] = {PG_B, PG_E};
	double settled[2], rasterOf[2];
	{
		// (the settled frame of (a), drawn again with the switch on)
		pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
		float *v = pixels(enc, scene);
		for (int k = 0; k < 2; k++) settled[k] = pgMean(v, &r, watched[k], pgAlbedoLum());
		free(v);
		pgOn(s, false);
		pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
		v = pixels(enc, scene);
		for (int k = 0; k < 2; k++) rasterOf[k] = pgMean(v, &r, watched[k], pgAlbedoLum());
		free(v);
		pgOn(s, true);
		printf("PLANT_GROUND E settled %.4f, raster %.4f\n", settled[1], rasterOf[1]);
	}
	pgFresh(s);
	double first[2][32];
	for (int f = 0; f < 32; f++) {
		pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
		float *v = pixels(enc, scene);
		for (int k = 0; k < 2; k++) first[k][f] = pgMean(v, &r, watched[k], pgAlbedoLum());
		free(v);
	}
	for (int k = 0; k < 2; k++) {
		double lowest = 1e9, rise = 0, drop = fmax(rasterOf[k] - settled[k], 1e-6);
		printf("PLANT_GROUND (f) from an empty cache, %c by frame:", 'A' + watched[k]);
		for (int f = 0; f < 32; f++) {
			printf(" %.4f", first[k][f]);
			lowest = fmin(lowest, first[k][f]);
			if (f > 0) rise = fmax(rise, first[k][f] - first[k][f - 1]);
		}
		printf("\n");
		if (!(lowest > .8 * settled[k] && rise < .1 * drop && first[k][0] <= rasterOf[k] * 1.0001)) {
			printf("FAIL (f) %c from an empty cache: lowest %.4f (settled %.4f), largest rise %.4f (%.3f of the way down), first frame "
			       "%.4f (raster %.4f)\n", 'A' + watched[k], lowest, settled[k], rise, rise / drop, first[k][0], rasterOf[k]);
			failures++;
		} else printf("PASS (f) %c from an empty cache, no flash: lowest %.3f of settled, largest rise %.3f of the way down\n",
		              'A' + watched[k], lowest / settled[k], rise / drop);
	}
	for (int f = 0; f < 32; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
	GiPixelParams away = p;
	lcCamera(&away, proj, (simd_float3){12.5f, 14, 8}, 40, 0, n);
	PgRaster turned = {0};
	pgRaster(&turned, cells, n, plantAt, pgPlants, &away, simd_mul(away.projection, away.view), w, h, lr, NULL);
	check(pgCount(&turned, PG_B) == 0 && pgCount(&turned, PG_E) == 0, "(g) turned away, B and E are out of view");
	for (int f = 0; f < 150; f++) pgFrame(s, g, enc, scene, depth, &away, &turned, false, frame++, f == 0);
	pgRasterFree(&turned);
	double back[2][16], most[2] = {0, 0};
	for (int f = 0; f < 16; f++) {
		pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, f == 0);
		float *v = pixels(enc, scene);
		for (int k = 0; k < 2; k++) {
			back[k][f] = pgMean(v, &r, watched[k], pgAlbedoLum());
			most[k] = fmax(most[k], back[k][f]);
		}
		free(v);
	}
	for (int k = 0; k < 2; k++) {
		printf("PLANT_GROUND (g) back after 150 frames, %c by frame:", 'A' + watched[k]);
		for (int f = 0; f < 16; f++) printf(" %.4f", back[k][f]);
		printf("\n");
		if (!(most[k] < 1.25 * settled[k])) {
			printf("FAIL (g) %c turned back: up to %.4f, settled %.4f, raster %.4f\n", 'A' + watched[k], most[k], settled[k], rasterOf[k]);
			failures++;
		} else printf("PASS (g) %c turned back after its nodes faded: at most %.3f of its settled light\n", 'A' + watched[k], most[k] / settled[k]);
	}
	// (m) Edits elsewhere that change no light at B or E: a lamp sealed in the ground (every cell round it solid) switched on
	// and off, a cell inside the ground changing its albedo eight blocks from the plants, and one under E's ground block (within
	// the cache's restart reach of E's nodes, but sealed). The true light at B and E is the same before and after each; on no
	// frame of the 24 after it may B or E leave 0.8 to 1.25 of its settled light. GI_PG_EDITS=1 runs it after (g) and stops.
	if (getenv("GI_PG_EDITS")) {
		const char *names[4] = {"a sealed lamp on", "the sealed lamp off", "a sealed albedo change 8 blocks off", "a sealed edit under E"};
		for (int edit = 0; edit < 4; edit++) {
			for (int f = 0; f < 300; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
			double before[2];
			{
				float *v = pixels(enc, scene);
				for (int k = 0; k < 2; k++) before[k] = pgMean(v, &r, watched[k], pgAlbedoLum());
				free(v);
			}
			GiCell *c;
			switch (edit) {
			case 0:
				c = cells + giIndex(24, 2, 8, n);
				memset(c, 0, sizeof(*c));
				c->emission[0] = 2.4f;
				c->emission[1] = 1.9f;
				c->emission[2] = 1.3f;
				c->emission[3] = 1;
				break;
			case 1:
				c = cells + giIndex(24, 2, 8, n);
				for (int k = 0; k < 4; k++) c->emission[k] = 0;
				break;
			case 2:
				c = cells + giIndex(24, 1, 16, n);
				for (int k = 0; k < 3; k++) c->albedo[k] = .9f;
				for (int fc = 0; fc < 6; fc++)
					for (int k = 0; k < 3; k++) c->faces[fc][k] = .9f;
				break;
			default:
				c = cells + giIndex(20, 3, 24, n);
				for (int k = 0; k < 3; k++) c->albedo[k] = .9f;
				for (int fc = 0; fc < 6; fc++)
					for (int k = 0; k < 3; k++) c->faces[fc][k] = .9f;
				break;
			}
			publish(g, cells, gp);
			double low[2] = {1e9, 1e9}, high[2] = {0, 0}, seen[2][24];
			for (int f = 0; f < 24; f++) {
				pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
				float *v = pixels(enc, scene);
				for (int k = 0; k < 2; k++) {
					double x = seen[k][f] = pgMean(v, &r, watched[k], pgAlbedoLum()) / before[k];
					low[k] = fmin(low[k], x);
					high[k] = fmax(high[k], x);
				}
				free(v);
			}
			for (int k = 0; k < 2; k++) {
				printf("PLANT_GROUND (m) %s, %c over its light before, by frame:", names[edit], 'A' + watched[k]);
				for (int f = 0; f < 24; f++) printf(" %.3f", seen[k][f]);
				printf("\n");
				if (!(low[k] > .8 && high[k] < 1.25)) {
					printf("FAIL (m) %s: %c %.3f to %.3f of its light before (raster %.3f of it)\n", names[edit], 'A' + watched[k], low[k],
					       high[k], rasterOf[k] / before[k]);
					failures++;
				} else printf("PASS (m) %s: %c within %.3f to %.3f of its light before\n", names[edit], 'A' + watched[k], low[k], high[k]);
			}
		}
		// A ground that gets no samples after it starts anew (the feed left out, as with a full table or list; E's ground takes
		// no deposits): E may keep its old light on the first frame only, then must go back towards its raster light, at least
		// nine tenths of the way by the fifth frame.
		for (int f = 0; f < 300; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
		{
			float *v = pixels(enc, scene);
			double before = pgMean(v, &r, PG_E, pgAlbedoLum()), way[8];
			free(v);
			mc_gipixel_light_cache_tune_passes(0, 1);
			GiCell *c = cells + giIndex(20, 3, 24, n);
			for (int k = 0; k < 3; k++) c->albedo[k] = .35f;
			for (int fc = 0; fc < 6; fc++)
				for (int k = 0; k < 3; k++) c->faces[fc][k] = .35f;
			publish(g, cells, gp);
			printf("PLANT_GROUND (m) nothing fed after E's nodes start anew, E's way to its raster light by frame:");
			for (int f = 0; f < 8; f++) {
				pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
				v = pixels(enc, scene);
				way[f] = (pgMean(v, &r, PG_E, pgAlbedoLum()) - before) / (rasterOf[1] - before);
				free(v);
				printf(" %.3f", way[f]);
			}
			printf("\n");
			mc_gipixel_light_cache_tune_passes(0, 0);
			if (!(way[0] < .1 && way[4] > .9)) {
				printf("FAIL (m) nothing fed: E %.3f of the way on the first frame, %.3f on the fifth\n", way[0], way[4]);
				failures++;
			} else printf("PASS (m) nothing fed: E keeps its light one frame (%.3f), then goes back (%.3f of the way on the fifth)\n", way[0], way[4]);
		}
		// The grid moved by a section (the cells the same, so every key names the cell it named, 16 blocks further): the memory must
		// not be taken. E's ground is new and takes no deposits, so E shows its raster light on that frame.
		for (int f = 0; f < 300; f++) pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
		{
			float *v = pixels(enc, scene);
			double before = pgMean(v, &r, PG_E, pgAlbedoLum());
			free(v);
			const int moved[3] = {16, 0, 0}, home[3] = {0, 0, 0};
			lcPublishAt(g, cells, gp, moved);
			pgFrame(s, g, enc, scene, depth, &p, &r, false, frame++, false);
			v = pixels(enc, scene);
			double way = (pgMean(v, &r, PG_E, pgAlbedoLum()) - before) / (rasterOf[1] - before);
			free(v);
			lcPublishAt(g, cells, gp, home);
			if (!(way > .9)) {
				printf("FAIL (m) the grid moved: E %.3f of the way to its raster light, the memory was taken\n", way);
				failures++;
			} else printf("PASS (m) the grid moved: the memory is not taken (E %.3f of the way to its raster light)\n", way);
		}
		pgScene(cells, n, false);
		publish(g, cells, gp);
		pgRasterFree(&r);
		free(plantAt);
		pgOn(s, false);
		mc_gipixel_light_cache(s, 0, 1);
		check(failures == 0, "(a) to (g) and (m) edits elsewhere");
		printf("PASS plants' ground with edits elsewhere\n");
		return;
	}
	failures += pglLampTest(s, g, enc, scene, depth, p, cells, gp);
	pglNook = true;
	pglPart = "(k)";
	pglLampTotal = 0;
	failures += pglLampTest(s, g, enc, scene, depth, p, cells, gp);
	pglNook = false;
	pglPart = "(h)";
	pglLampTotal = 0;
	failures += pgtTerraces(s, g, enc, scene, depth, p, cells, gp);
	failures += pgsStone(s, g, enc, scene, depth, p, cells, gp);
	pgjDayTest(s, g, enc, scene, depth, p, cells, gp);
	check(failures == 0, "the plants' ground");
	printf("PASS plants' ground\n");
#endif
	pgRasterFree(&r);
	free(plantAt);
	pgOn(s, false);
	mc_gipixel_light_cache(s, 0, 1);
}
