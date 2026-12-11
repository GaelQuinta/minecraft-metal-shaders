// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_LIGHT_CACHE_ONLY: the world-space light cache, stage 1 (mcopt.shade.ptgi.test.lightCache; mcgicache.h, ptgi_cache.metal).
// GI_LIGHT_CACHE_PARTS picks parts by letter (default all but e):
// (a) converged nodes against a path-traced reference: a lamp-lit room, a room lit by the sun through a window, a yard at
//     night under the moon and a torch. After 200 frames, up to 3000 settled nodes in view get 1024 paths each of their own
//     (the feed in reference mode: one direct-light sample and one diffuse path from a point of the node's square, into
//     sums of their own); the cache's light (lamp + onward) against it: the aggregate within 3%, the rms per node printed
//     beside that of a second reference against the first (the reference's own spread).
// (b) a closed white room (albedo .8) lit by a torch, 2000 frames: the cached light over the nodes held at frame 200 does
//     not grow (the last 500 frames' mean within 2% of frames 200 to 700, no reading 3% above it).
// (c) edits: a torch removed, then a wall placed between a torch and half the room; for 64 frames after each, the nodes the
//     edit changed by over 20% against the reference of the new scene, among those a frame has seen or read since the edit
//     (the others, behind the new wall, are no reader's and are counted apart). Passes when their aggregate is within 5% of
//     it by frame 16 (the torch) and 24 (the wall) and stays there.
// (d) the water mirror in motion (glassreflect.h's meter, the water pool at night): its off-screen hits lit by the corner
//     cache alone and by the light cache, held, walking and running: error against the meter's 256-path reference and the
//     flicker beyond the reference's own change, without and with the mirror's history. Held, with the history (as the
//     game runs it), the cache's flicker is no higher than the corner cache's (+.001; the corner cache's fixed paths do not
//     change at all); in motion it is no higher (5%), and the off-screen hits' error no worse (+.01 rms, mean no higher).
//     GI_LIGHT_CACHE_MIRROR_FLAT=1 takes the walls' texture away, whose aliasing is most of the flicker in motion.
// (e) cost (GI_LIGHT_CACHE_PARTS=e alone): the pool scene with the water mirror at the run's trace grid, the switch off and
//     on in ABBA blocks, held and walking: trace, mirror (reflect) and cache stages and the GI total; the table's memory.
// (f) recentre and growth: the grid moved 16 blocks keeps every node still inside it with its samples, frees those that
//     left; a 32-block scene grown to the 64-block scene around it keeps its nodes; a new level empties the table.
// (g) off: frames before the switch was ever on and after it went off are the same bit for bit; nothing is kept.
// GI_LIGHT_CACHE_HASH=1: composed and traced frames of the lamp-lit and window rooms and the water and glass mirrors'
// images with the switch off, using no API the cache added: build check.m with -DGI_LIGHT_CACHE_BASE against a tree
// without it (adding this file and its dispatch lines) and compare.
#ifndef GI_LIGHT_CACHE_BASE
// GiCacheNode's floats (touched, lamp rgb, onward rgb, daylight, daylight / level, count, sun, sun count)
enum { LC_FLOATS = 12 };
#endif
enum { LC_ROOM, LC_WINDOW, LC_NIGHT, LC_WHITE };
static const double lcTorch[3] = {10.5, 12.5, 16.5}, lcTorch2[3] = {22.5, 8.5, 10.5};
// kind LC_ROOM and LC_WHITE: a closed room (interior 4..27 x 4..19 x 4..27) of albedo a with a pillar; torch (bit 0),
// second torch (bit 1), wall at x 14 from floor to y 15 (bit 2). LC_WINDOW: the room with an opening through its +X wall,
// open to the sky beyond. LC_NIGHT: ground up to y 4 with a few walls and pillars, open sky, a torch.
static void lcScene(GiCell *cells, int n, int kind, float a, int extras) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool solid;
				if (kind == LC_NIGHT) {
					solid = y <= 4 || (x == 20 && y <= 9 && z >= 8 && z < 24) || ((x == 12 || x == 13) && (z == 20 || z == 21) && y <= 12);
					c->sky[0] = solid ? 0 : 1;
				} else {
					bool inside = x >= 4 && x < 28 && y >= 4 && y < 20 && z >= 4 && z < 28;
					bool pillar = x >= 18 && x < 20 && z >= 14 && z < 16 && y < 14;
					bool wall = (extras & 4) && x == 14 && y < 16;
					bool window = kind == LC_WINDOW && x >= 28 && y >= 9 && y < 14 && z >= 12 && z < 19;
					solid = (!inside && !window) || pillar || wall;
					c->sky[0] = window ? 1 : 0;
				}
				if (!solid) continue;
				float albedo = kind == LC_NIGHT && y <= 4 ? .35f : a;
				c->albedo[0] = albedo;
				c->albedo[1] = albedo * (kind == LC_WHITE ? 1 : .92f);
				c->albedo[2] = albedo * (kind == LC_WHITE ? 1 : .8f);
				c->albedo[3] = 1;
				for (int f = 0; f < 6; f++)
					for (int k = 0; k < 3; k++) c->faces[f][k] = c->albedo[k];
			}
	const double *torches[2] = {lcTorch, lcTorch2};
	for (int i = 0; i < 2; i++) {
		if (kind == LC_WINDOW || !(extras & (1 << i))) continue;
		const double *t = kind == LC_NIGHT ? (const double[3]){16.5, 6.5, 14.5} : torches[i];
		GiCell *c = cells + giIndex((int)t[0], (int)t[1], (int)t[2], n);
		c->emission[0] = 2.4f;
		c->emission[1] = 1.9f;
		c->emission[2] = 1.3f;
		c->emission[3] = 1;
	}
}
// The scene's light and camera (a 70-degree lens; the eye at grid-local eye, pitched down `pitch`, turned `yaw` from -Z).
static void lcLight(GiPixelParams *p, int kind) {
	p->settings = (simd_float4){1, 0, p->settings.z, 3};
	p->control = (simd_uint4){1, 2, 0, 1};
	p->moving = (simd_float4){0};
	p->sun = p->sky = (simd_float4){0};
	p->lightDir = (simd_float4){0, 1, 0, 0};
	if (kind == LC_WINDOW) {
		p->sun = (simd_float4){3.2f, 3, 2.7f, 0};
		p->lightDir = simd_normalize((simd_float4){.8f, .5f, .15f, 0});
		p->sky = (simd_float4){.2f, .25f, .4f, 0};
	} else if (kind == LC_NIGHT) {
		p->sun = (simd_float4){.05f, .06f, .09f, 0};
		p->lightDir = simd_normalize((simd_float4){-.3f, .8f, .4f, 0});
		p->sky = (simd_float4){.008f, .01f, .02f, 0};
	}
}
static simd_float4x4 lcLens(int w, int h) {
	float near = .1f, far = 100, f = 1 / tanf(35 * (float)M_PI / 180);
	return (simd_float4x4){.columns = {{f * h / w, 0, 0, 0}, {0, f, 0, 0}, {0, 0, near / (far - near), -1}, {0, 0, near * far / (far - near), 0}}};
}
static void lcCamera(GiPixelParams *p, simd_float4x4 proj, simd_float3 eye, float pitch, float yaw, int n) {
	simd_float4x4 view = shView(pitch, yaw), viewProj = simd_mul(proj, view);
	p->grid = (simd_float4){-eye.x, -eye.y, -eye.z, n};
	p->view = view;
	p->projection = proj;
	p->invViewProj = simd_inverse(viewProj);
	p->prevViewProj = viewProj;
}
static void lcView(GiPixelParams *p, simd_float4x4 proj, int kind, int n) {
	if (kind == LC_WINDOW) lcCamera(p, proj, (simd_float3){8, 12, 9}, 22, 105, n);
	else if (kind == LC_NIGHT) lcCamera(p, proj, (simd_float3){7, 9, 7}, 15, 135, n);
	else lcCamera(p, proj, (simd_float3){6, 15, 6}, 25, 135, n);
}
// One frame: the raster guides of cells for p's view (wrRaster), then the resolve.
static void lcFrame(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, const GiCell *cells,
                    int n, uint32_t frame, bool reset) {
	int w = (int)scene.width, h = (int)scene.height;
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	free(wrRaster(enc, s, scene, depth, cells, n, p, simd_mul(p->projection, p->view), false, 1, false, ids));
	free(ids);
	p->control.z = frame;
	p->control.w = reset;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, p) >= 1, "resolve with the light cache");
	finish(enc);
}
static uint64_t lcHash(const void *v, size_t bytes) {
	uint64_t h = 1469598103934665603ull;
	const uint8_t *b = v;
	for (size_t i = 0; i < bytes; i++) h = (h ^ b[i]) * 1099511628211ull;
	return h;
}
// The frame's composed and traced images, hashed.
static void lcHashes(GiPixel *s, Enc *enc, id<MTLTexture> scene, uint64_t out[2]) {
	float *composed = pixels(enc, scene), *raw = pixels(enc, s->raw);
	out[0] = lcHash(composed, scene.width * scene.height * 16);
	out[1] = lcHash(raw, s->raw.width * s->raw.height * 16);
	free(composed);
	free(raw);
}
#ifndef GI_LIGHT_CACHE_BASE
static void *lcRead(Enc *enc, id<MTLBuffer> b) {
	id<MTLBuffer> shared = [enc->ctx->device newBufferWithLength:b.length options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c copyFromBuffer:b sourceOffset:0 toBuffer:shared destinationOffset:0 size:b.length];
	[c endEncoding];
	finish(enc);
	void *out = malloc(b.length);
	memcpy(out, shared.contents, b.length);
	[shared release];
	return out;
}
typedef struct {
	uint32_t *keys;
	float *nodes;
	int slots;
} LcTable;
static LcTable lcTable(GiPixel *s, Enc *enc) {
	GiLightCache *k = s->cache;
	check(k && k->keys, "the light cache's table exists");
	return (LcTable){lcRead(enc, k->keys), lcRead(enc, k->nodes), (int)k->buckets * 8};
}
static void lcFree(LcTable *t) {
	free(t->keys);
	free(t->nodes);
	*t = (LcTable){0};
}
static double lcLum(const float *v) { return .2126 * v[0] + .7152 * v[1] + .0722 * v[2]; }
// A node's mean light (lamp + onward per unit albedo, luminance), and its samples; -1 without any.
static double lcMean(const float *nodes, int slot, double *count) {
	const float *v = nodes + LC_FLOATS * slot;
	*count = v[9];
	if (v[9] <= 0) return -1;
	float sum[3] = {v[1] + v[4], v[2] + v[5], v[3] + v[6]};
	return lcLum(sum) / v[9];
}
// A key's grid-local node and face (giCacheNodeAt), false outside the grid.
static bool lcNodeAt(uint32_t key, const int32_t origin[4], double at[3], int *face) {
	*face = (int)(key >> 29) - 1;
	if (*face < 0 || *face > 5) return false;
	int axis = *face >> 1, a0 = axis == 0 ? 1 : 0, a1 = axis == 2 ? 1 : 2, side = origin[3];
	int plane = (int)(((key >> 18) - (uint32_t)(origin[axis] * 16)) & 2047u);
	int u = (int)(((key >> 9) - (uint32_t)(origin[a0] * 4)) & 511u), v = (int)((key - (uint32_t)(origin[a1] * 4)) & 511u);
	if (plane > side * 16 || u > side * 4 || v > side * 4) return false;
	at[axis] = plane / 16.0;
	at[a0] = u / 4.0;
	at[a1] = v / 4.0;
	return true;
}
// Reference light at the given slots: the feed in reference mode, `frames` x `paths` estimates each into sums of their own.
static double *lcReference(GiPixel *s, GiState *g, Enc *enc, const GiPixelParams *p, const int *slots, int count, int frames, int paths,
                           uint32_t seed) {
	GiLightCache *k = s->cache;
	id<MTLDevice> device = enc->ctx->device;
	id<MTLBuffer> sums = [device newBufferWithLength:k->nodes.length options:MTLResourceStorageModePrivate];
	id<MTLBuffer> staging = [device newBufferWithLength:(NSUInteger)(count + 1) * 4 options:MTLResourceStorageModeShared];
	uint32_t *list = staging.contents;
	list[0] = (uint32_t)count;
	for (int i = 0; i < count; i++) list[1 + i] = (uint32_t)slots[i];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c fillBuffer:sums range:NSMakeRange(0, sums.length) value:0];
	[c copyFromBuffer:staging sourceOffset:0 toBuffer:k->list destinationOffset:0 size:staging.length];
	[c endEncoding];
	finish(enc);
	GiPixelParams q = *p;
	for (int f = 0; f < frames; f++) {
		GiCacheArgs args = k->args;
		args.flags = GI_CACHE_REFERENCE;
		args.reference = sums.gpuAddress;
		args.youngPaths = (uint32_t)paths;
		args.capacity = (uint32_t)count;
		args.frame = 0x40000 + seed + (uint32_t)f;
		giCacheFeedWith(s, enc, mc_frame_cmd(enc), &q, &g->current, &args, sums);
		if (f % 8 == 7) finish(enc);
	}
	if (enc->cmd) finish(enc);
	float *v = lcRead(enc, sums);
	double *out = malloc(sizeof(double) * count);
	for (int i = 0; i < count; i++) {
		double unused;
		out[i] = lcMean(v, slots[i], &unused);
	}
	free(v);
	[sums release];
	[staging release];
	return out;
}
// Up to `most` slots of nodes holding at least `least` samples, evenly over the table.
static int lcPick(const LcTable *t, double least, int most, int *slots) {
	int found = 0;
	for (int i = 0; i < t->slots; i++) {
		double count;
		if (t->keys[i] && lcMean(t->nodes, i, &count) >= 0 && count >= least) found++;
	}
	int step = found > most ? (found + most - 1) / most : 1, picked = 0, seen = 0;
	for (int i = 0; i < t->slots && picked < most; i++) {
		double count;
		if (!t->keys[i] || lcMean(t->nodes, i, &count) < 0 || count < least) continue;
		if (seen++ % step == 0) slots[picked++] = i;
	}
	return picked;
}
// The cache's light at slots against a reference: aggregate (signed), rms per node over the reference's mean, median |error|.
typedef struct {
	double bias, rms, median;
	int count;
} LcError;
static int lcCompareDoubles(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}
static LcError lcError(const double *cache, const double *reference, const int *use, int count) {
	double sum = 0, ref = 0, sq = 0;
	double *rel = malloc(sizeof(double) * (count + 1));
	int m = 0;
	for (int i = 0; i < count; i++) {
		if ((use && !use[i]) || reference[i] <= 0 || cache[i] < 0) continue;
		sum += cache[i];
		ref += reference[i];
		sq += (cache[i] - reference[i]) * (cache[i] - reference[i]);
		rel[m++] = fabs(cache[i] - reference[i]) / reference[i];
	}
	qsort(rel, m, sizeof(double), lcCompareDoubles);
	LcError e = {ref > 0 ? sum / ref - 1 : 0, ref > 0 ? sqrt(sq * m) / ref : 0, m ? rel[m / 2] : 0, m};
	free(rel);
	return e;
}
static void lcOn(GiPixel *s, bool on) { mc_gipixel_light_cache(s, on, 1); }

// (a)
static void lcConverged(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                        GiParams *gp) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	const char *names[] = {"lamp-lit room", "window room by day", "yard at night"};
	for (int kind = LC_ROOM; kind <= LC_NIGHT; kind++) {
		lcScene(cells, n, kind, .6f, 1);
		GiParams params = *gp;
		lcLight(&p, kind);
		for (int k = 0; k < 3; k++) params.sun[k] = p.sun[k], params.sky[k] = p.sky[k], params.dir[k] = p.lightDir[k];
		publish(g, cells, &params);
		lcView(&p, proj, kind, n);
		lcOn(s, true);
		for (int f = 0; f < 200; f++) lcFrame(s, g, enc, scene, depth, &p, cells, n, 30000 + kind * 1000 + f, f == 0);
		LcTable t = lcTable(s, enc);
		int *slots = malloc(sizeof(int) * 3000), live = 0;
		for (int i = 0; i < t.slots; i++) live += t.keys[i] != 0;
		int count = lcPick(&t, GI_CACHE_LEAST, 3000, slots);
		double *cache = malloc(sizeof(double) * count);
		for (int i = 0; i < count; i++) {
			double unused;
			cache[i] = lcMean(t.nodes, slots[i], &unused);
		}
		double *reference = lcReference(s, g, enc, &p, slots, count, 128, 8, 0);
		LcError e = lcError(cache, reference, NULL, count);
		// a second reference from other seeds: how much of the spread per node is the reference's own
		double *again = lcReference(s, g, enc, &p, slots, count, 128, 8, 0x10000);
		LcError self = lcError(again, reference, NULL, count);
		printf("LIGHT_CACHE converged, %s: %d nodes live, %d judged against 1024 paths each: aggregate %+.2f%%, rms per node %.3f of "
		       "the mean, median |error| %.3f (two references against each other: rms %.3f, median %.3f)\n", names[kind], live, e.count,
		       100 * e.bias, e.rms, e.median, self.rms, self.median);
		free(again);
		check(count >= 500, "enough settled nodes in view to judge");
		check(fabs(e.bias) < .03, "the converged cache is the path-traced reference within 3% in aggregate");
		free(cache);
		free(reference);
		free(slots);
		lcFree(&t);
		lcOn(s, false);
		lcFrame(s, g, enc, scene, depth, &p, cells, n, 39999, true);
	}
}
// (b)
static void lcClosedRoom(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                         GiParams *gp) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	lcScene(cells, n, LC_WHITE, .8f, 1);
	lcLight(&p, LC_WHITE);
	publish(g, cells, gp);
	lcView(&p, proj, LC_WHITE, n);
	lcOn(s, true);
	int *slots = NULL, count = 0;
	double first = 0, firstMax = 0, last = 0;
	int firstN = 0, lastN = 0, highest = 0;
	double highestValue = 0;
	for (int f = 0; f < 2000; f++) {
		lcFrame(s, g, enc, scene, depth, &p, cells, n, 50000 + f, f == 0);
		if (f < 200 || f % 50) continue;
		LcTable t = lcTable(s, enc);
		if (!slots) {
			slots = malloc(sizeof(int) * 8000);
			count = lcPick(&t, GI_CACHE_LEAST, 8000, slots);
		}
		double sum = 0;
		for (int i = 0; i < count; i++) {
			double c, m = lcMean(t.nodes, slots[i], &c);
			sum += m > 0 ? m : 0;
		}
		lcFree(&t);
		if (f <= 700) first += sum, firstN++, firstMax = fmax(firstMax, sum);
		if (f >= 1500) last += sum, lastN++;
		if (sum > highestValue) highestValue = sum, highest = f;
	}
	first /= firstN;
	last /= lastN;
	printf("LIGHT_CACHE closed white room over 2000 frames: %d nodes, their light summed %.4f in frames 200-700, %.4f in 1500-2000 "
	       "(%+.2f%%), highest %.4f at frame %d (%+.2f%%)\n", count, first, last, 100 * (last / first - 1), highestValue, highest,
	       100 * (highestValue / first - 1));
	check(count >= 500, "enough settled nodes to follow");
	check(fabs(last / first - 1) < .02, "the closed room's cached light holds its level over 2000 frames");
	check(highestValue <= 1.03 * first, "no reading rises 3% above it: no energy gained");
	free(slots);
	lcOn(s, false);
	lcFrame(s, g, enc, scene, depth, &p, cells, n, 52999, true);
}
// (c) One edit: converge in `before`, publish `after`, follow the changed nodes for 64 frames against the new reference.
static void lcEdit(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp, int extrasBefore, int extrasAfter, const char *label, int byFrame) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	lcScene(cells, n, LC_ROOM, .6f, extrasBefore);
	lcLight(&p, LC_ROOM);
	publish(g, cells, gp);
	lcView(&p, proj, LC_ROOM, n);
	lcOn(s, true);
	uint32_t frame = 60000 + (uint32_t)extrasAfter * 1000;
	for (int f = 0; f < 200; f++) lcFrame(s, g, enc, scene, depth, &p, cells, n, frame++, f == 0);
	LcTable t = lcTable(s, enc);
	int *slots = malloc(sizeof(int) * 3000);
	int count = lcPick(&t, GI_CACHE_LEAST, 3000, slots);
	double *old = malloc(sizeof(double) * count);
	uint32_t *keys = malloc(sizeof(uint32_t) * count);
	for (int i = 0; i < count; i++) {
		double c;
		old[i] = lcMean(t.nodes, slots[i], &c);
		keys[i] = t.keys[slots[i]];
	}
	lcFree(&t);
	lcScene(cells, n, LC_ROOM, .6f, extrasAfter);
	publish(g, cells, gp);
	enum { FRAMES = 64 };
	double *seen = malloc(sizeof(double) * count * FRAMES);
	uint32_t edited = s->cache->frame + 1; // (the cache's number for the frame that publishes the edit)
	int unseenStale = 0;
	for (int f = 0; f < FRAMES; f++) {
		lcFrame(s, g, enc, scene, depth, &p, cells, n, frame++, false);
		LcTable now = lcTable(s, enc);
		for (int i = 0; i < count; i++) {
			double c;
			// (a node restarted without samples yet, which no reader takes, is left out of that frame)
			// (a node no frame has seen or read since the edit, behind the new wall, is no reader's: judged apart)
			uint32_t touched;
			memcpy(&touched, now.nodes + LC_FLOATS * slots[i], 4);
			bool fresh = now.keys[slots[i]] == keys[i] && (touched >> 1) >= edited;
			seen[f * count + i] = fresh ? lcMean(now.nodes, slots[i], &c) : -1;
			if (f == FRAMES - 1 && !fresh && now.keys[slots[i]] == keys[i] && lcMean(now.nodes, slots[i], &c) >= 0) unseenStale++;
		}
		lcFree(&now);
	}
	double *reference = lcReference(s, g, enc, &p, slots, count, 128, 8, 0);
	int *changed = calloc(count, sizeof(int)), changedCount = 0;
	for (int i = 0; i < count; i++)
		if (reference[i] > 0 && fabs(old[i] - reference[i]) > .2 * fmax(old[i], reference[i])) changed[i] = 1, changedCount++;
	int within = -1;
	double atBy = 0;
	printf("LIGHT_CACHE %s: %d nodes followed, %d changed by over 20%%; aggregate against the new reference by frame:", label, count, changedCount);
	for (int f = 0; f < FRAMES; f++) {
		LcError e = lcError(seen + f * count, reference, changed, count);
		if (f < 8 || f % 8 == 7) printf(" %d:%+.1f%%", f + 1, 100 * e.bias);
		if (fabs(e.bias) < .05) {
			if (within < 0) within = f + 1;
		} else
			within = -1;
		if (f + 1 == byFrame) atBy = e.bias;
	}
	LcError settled = lcError(seen + (FRAMES - 1) * count, reference, NULL, count);
	printf("; within 5%% from frame %d on; the nodes seen since the edit at frame %d: aggregate %+.2f%%, rms per node %.3f (%d); "
	       "%d not seen since, holding their old light until a reader lists them\n", within, FRAMES, 100 * settled.bias, settled.rms,
	       settled.count, unseenStale);
	check(changedCount >= 100, "the edit changes enough nodes to judge");
	check(within > 0 && within <= byFrame, "the changed nodes reach the new reference within 5% in time and stay there");
	(void)atBy;
	free(keys);
	free(seen);
	free(reference);
	free(changed);
	free(old);
	free(slots);
	lcOn(s, false);
	lcFrame(s, g, enc, scene, depth, &p, cells, n, frame, true);
}
// (d)
static void lcMirror(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	glMotionWater = true;
	float near = .1f, far = 100, f = 1 / tanf(35 * (float)M_PI / 180);
	simd_float4x4 proj = {.columns = {{f * h / w, 0, 0, 0}, {0, f, 0, 0}, {0, 0, near / (far - near), -1}, {0, 0, near * far / (far - near), 0}}};
	p.settings.x = 1;
	p.settings.y = 0;
	p.settings.w = 3;
	p.control = (simd_uint4){1, 2, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = p.sky = (simd_float4){0};
	p.moving = (simd_float4){0};
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) params.sun[k] = params.sky[k] = 0;
	glIds();
	glMotionScene(g, cells, n);
	wrMotionScene(cells, n);
	// GI_LIGHT_CACHE_MIRROR_FLAT=1: the walls without their texture, so the meter's flicker is the light's alone (with it, the
	// texture's aliasing in motion is most of it, the same for both)
	bool flat = getenv("GI_LIGHT_CACHE_MIRROR_FLAT") != NULL;
	if (flat)
		for (int i = 0; i < n * n * n; i++)
			for (int f = 0; f < 6; f++)
				if (cells[i].faces[f][3] >= 2) cells[i].faces[f][3] = 1;
	publish(g, cells, &params);
	mc_gipixel_reflections(s, 1);
	mc_gipixel_glass_scale(s, 1);
	unsigned counter = 0;
	int texels = s->w * s->h;
	float **reference = malloc(sizeof(float *) * 64);
	for (int i = 0; i < 64; i++) reference[i] = malloc(sizeof(float) * texels);
	const char *only = getenv("GI_LIGHT_CACHE_MIRROR_CASES"); // default "012": held, walking and running at 60
	for (int which = 0; which < 5; which++) {
		if (!strchr(only ? only : "012", '0' + which)) continue;
		// Off-screen hits only (every hit lit by the corner cache or the light cache), without and with the mirror's history,
		// and the mirror as the game runs it (on-screen reads and the history); the cache warmed by one sequence first.
		enum { PLAIN, HISTORY, GAME, KINDS };
		const int variant[KINDS] = {GL_MOTION_OFFSCREEN, GL_MOTION_OFFSCREEN_HISTORY, GL_MOTION_HISTORY};
		const char *what[KINDS] = {"off-screen hits", "off-screen hits with the history", "as in the game (history on)"};
		MmStats truth, warm, st[2][KINDS];
		lcOn(s, false);
		glMotionSequence(s, g, enc, scene, depth, p, cells, n, proj, which, GL_MOTION_REFERENCE, 1, 8, reference, &counter, &truth);
		for (int k = 0; k < KINDS; k++)
			glMotionSequence(s, g, enc, scene, depth, p, cells, n, proj, which, variant[k], 1, 8, reference, &counter, &st[0][k]);
		lcOn(s, true);
		glMotionSequence(s, g, enc, scene, depth, p, cells, n, proj, which, GL_MOTION_OFFSCREEN, 1, 8, reference, &counter, &warm);
		for (int k = 0; k < KINDS; k++)
			glMotionSequence(s, g, enc, scene, depth, p, cells, n, proj, which, variant[k], 1, 8, reference, &counter, &st[1][k]);
		lcOn(s, false);
		char label[96];
		snprintf(label, sizeof label, "LIGHT_CACHE mirror%s, %s,", flat ? " (untextured)" : "", mmCaseNames[which]);
		mmPrint(label, "light cache warming (first sequence)", &warm);
		for (int k = 0; k < KINDS; k++) {
			char name[128];
			snprintf(name, sizeof name, "%s, corner cache", what[k]);
			mmPrint(label, name, &st[0][k]);
			snprintf(name, sizeof name, "%s, light cache", what[k]);
			mmPrint(label, name, &st[1][k]);
			printf("LIGHT_CACHE mirror%s, %s, %s: corner cache against light cache: flicker %.4f and %.4f, error rms over the "
			       "reference's mean %.4f and %.4f, mean relative %.4f and %.4f\n", flat ? " (untextured)" : "", mmCaseNames[which],
			       what[k], mmFlicker(&st[0][k]), mmFlicker(&st[1][k]), mmNormalError(&st[0][k]), mmNormalError(&st[1][k]),
			       mmMeanError(&st[0][k]), mmMeanError(&st[1][k]));
		}
		if (!which) {
			// held: no more flicker than the corner cache's, which does not change at all, with the history as the game runs it
			check(mmFlicker(&st[1][GAME]) <= mmFlicker(&st[0][GAME]) + .001, "held, the mirror with the light cache flickers no more than with the corner cache");
			check(mmFlicker(&st[1][HISTORY]) <= mmFlicker(&st[0][HISTORY]) + .001, "held, its off-screen hits with the history flicker no more");
		} else {
			check(mmFlicker(&st[1][HISTORY]) <= 1.05 * mmFlicker(&st[0][HISTORY]) + .001, "in motion the light cache's mirror flickers no more");
			check(mmNormalError(&st[1][PLAIN]) <= mmNormalError(&st[0][PLAIN]) + .01 && mmMeanError(&st[1][PLAIN]) <= mmMeanError(&st[0][PLAIN]),
			      "and its off-screen hits are no further from the reference");
		}
		fflush(stdout);
	}
	for (int i = 0; i < 64; i++) free(reference[i]);
	free(reference);
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_reflections(s, 0);
}
// (e)
static void lcCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp) {
	if (!mc_gi_timing_on) mc_gi_timing_enable(1);
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = lcLens(w, h);
	p.settings = (simd_float4){1, 0, 2, 3};
	p.control = (simd_uint4){1, 2, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = p.sky = p.moving = (simd_float4){0};
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) params.sun[k] = params.sky[k] = 0;
	glIds();
	glMotionScene(g, cells, n);
	wrMotionScene(cells, n);
	publish(g, cells, &params);
	mc_gipixel_reflections(s, 1);
	int pairs = getenv("GI_LIGHT_CACHE_PAIRS") ? atoi(getenv("GI_LIGHT_CACHE_PAIRS")) : 4, frames = 64;
	for (int moving = 0; moving < 2; moving++) {
		double trace[2] = {0}, reflect[2] = {0}, cache[2] = {0}, total[2] = {0};
		uint64_t bytes = 0;
		int counted[2] = {0};
		uint32_t frame = 80000 + (uint32_t)moving * 10000;
		for (int i = 0; i < 2 * pairs; i++) {
			int state = (i % 4 == 0 || i % 4 == 3) ? 0 : 1; // A B B A
			lcOn(s, state);
			for (int f = 0; f < frames; f++) {
				float offset = 0, yaw = 0;
				if (moving) mmMotion(1, f % 64, &offset, &yaw);
				lcCamera(&p, proj, (simd_float3){16 + offset, 12, 24}, 16, yaw, n);
				lcFrame(s, g, enc, scene, depth, &p, cells, n, frame++, f == 0);
				if (state) bytes = mc_gipixel_light_cache_bytes(s);
				float v[GI_TIMING_VALUES];
				if (f >= frames / 2 && mc_gi_timing_read(v, GI_TIMING_VALUES)) {
					trace[state] += v[GI_TIMING_TRACE];
					reflect[state] += v[GI_TIMING_REFLECT];
					cache[state] += v[GI_TIMING_CACHE];
					total[state] += v[GI_TIMING_TOTAL];
					counted[state]++;
				}
			}
		}
		for (int k = 0; k < 2; k++) counted[k] = counted[k] ? counted[k] : 1;
		printf("LIGHT_CACHE cost, pool at night, %s, trace grid %dx%d: trace off %.3f on %.3f ms, mirror off %.3f on %.3f ms, cache stage "
		       "on %.3f ms, GI total off %.3f on %.3f ms; table %.1f MB\n", moving ? "walking" : "held", s->w, s->h,
		       trace[0] / counted[0], trace[1] / counted[1], reflect[0] / counted[0], reflect[1] / counted[1], cache[1] / counted[1],
		       total[0] / counted[0], total[1] / counted[1], bytes / 1048576.0);
		fflush(stdout);
	}
	lcOn(s, false);
	mc_gipixel_reflections(s, 0);
}
// Publishes cells (side gp->info[0]) as the scene with world corner origin, sections at their world coordinates.
static void lcPublishAt(GiState *g, const GiCell *cells, GiParams *gp, const int origin[3]) {
	int n = gp->info[0];
	for (int k = 0; k < 3; k++) gp->worldOrigin[k] = origin[k];
	GiCell *section = malloc(4096 * sizeof(*section));
	for (int z = 0; z < n; z += 16)
		for (int y = 0; y < n; y += 16)
			for (int x = 0; x < n; x += 16) {
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						memcpy(section + giIndex(0, dy, dz, 16), cells + giIndex(x, y + dy, z + dz, n), 16 * sizeof(*section));
				check(mc_gi_chunk_put_models(g, (origin[0] + x) / 16, (origin[1] + y) / 16, (origin[2] + z) / 16, section, NULL, 0, NULL, 0) > 0,
				      "section upload");
			}
	free(section);
	check(mc_gi_chunks_submit(g, gp) == 1, "build the moved scene");
	int status = 0;
	for (int i = 0; i < 10000 && status == 0; i++) {
		status = mc_gi_poll_publish(g, 1);
		if (!status) usleep(1000);
	}
	check(status == 1, "moved scene publication");
}
// The world cells of a 32-block room scene at world corner (0, 0, 0), as seen by a grid of side m at world corner origin
// (the rest open air).
static void lcShift(const GiCell *room, int n, GiCell *out, int m, const int origin[3]) {
	memset(out, 0, (size_t)m * m * m * sizeof(*out));
	for (int z = 0; z < m; z++)
		for (int y = 0; y < m; y++)
			for (int x = 0; x < m; x++) {
				int wx = origin[0] + x, wy = origin[1] + y, wz = origin[2] + z;
				GiCell *c = out + giIndex(x, y, z, m);
				if (wx >= 0 && wy >= 0 && wz >= 0 && wx < n && wy < n && wz < n) *c = room[giIndex(wx, wy, wz, n)];
				else c->sky[0] = 1;
			}
}
// (f) One move: the nodes before it, and after one frame on the moved grid: kept (still inside, same key, samples not
// restarted) and freed (left the grid).
static void lcMoveCheck(GiPixel *s, Enc *enc, const LcTable *before, const int32_t oldOrigin[4], const int32_t newOrigin[4], const char *label) {
	LcTable after = lcTable(s, enc);
	int inside = 0, kept = 0, left = 0, freed = 0;
	for (int i = 0; i < before->slots; i++) {
		double count;
		if (!before->keys[i] || lcMean(before->nodes, i, &count) < 0 || count < GI_CACHE_LEAST) continue;
		double at[3];
		int face;
		check(lcNodeAt(before->keys[i], oldOrigin, at, &face), "a live node lies inside its grid");
		double world[3] = {at[0] + oldOrigin[0], at[1] + oldOrigin[1], at[2] + oldOrigin[2]};
		bool in = true;
		for (int k = 0; k < 3; k++) in = in && world[k] >= newOrigin[k] && world[k] <= newOrigin[k] + newOrigin[3];
		double c2;
		bool same = after.keys[i] == before->keys[i] && lcMean(after.nodes, i, &c2) >= 0 && c2 >= .9 * fmin(count, GI_CACHE_LEAST);
		if (in) inside++, kept += same;
		else left++, freed += after.keys[i] != before->keys[i];
	}
	printf("LIGHT_CACHE %s: %d settled nodes still inside the grid, %d kept with their samples; %d left it, %d freed\n", label, inside,
	       kept, left, freed);
	check(inside > 300 && kept == inside, "every node still inside the moved grid keeps its key and samples");
	check(freed == left, "every node that left the grid is freed");
	lcFree(&after);
}
static void lcMoves(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                    GiParams *gp) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	GiCell *room = malloc((size_t)n * n * n * sizeof(*room)), *big = malloc((size_t)64 * 64 * 64 * sizeof(*big));
	lcScene(room, n, LC_ROOM, .6f, 1);
	lcLight(&p, LC_ROOM);
	const int zero[3] = {0, 0, 0}, moved[3] = {16, 0, 0}, grown[3] = {-16, -16, -16};
	GiParams params = *gp;
	lcPublishAt(g, room, &params, zero);
	lcView(&p, proj, LC_ROOM, n);
	lcOn(s, true);
	uint32_t frame = 90000;
	for (int f = 0; f < 120; f++) lcFrame(s, g, enc, scene, depth, &p, room, n, frame++, f == 0);
	// The recentre: the grid's corner moves 16 blocks along +x (the camera with the world: grid offset moves too)
	LcTable before = lcTable(s, enc);
	int32_t o0[4] = {0, 0, 0, n}, o1[4] = {16, 0, 0, n};
	lcShift(room, n, cells, n, moved);
	lcPublishAt(g, cells, &params, moved);
	p.grid.x += 16;
	lcFrame(s, g, enc, scene, depth, &p, cells, n, frame++, false);
	check(!s->cache->cleared, "a recentre keeps the table");
	lcMoveCheck(s, enc, &before, o0, o1, "recentre by 16 blocks");
	lcFree(&before);
	// Growth: back at the first corner, then the 64-block scene around it (corner -16 on every axis)
	lcPublishAt(g, room, &params, zero);
	p.grid.x -= 16;
	for (int f = 0; f < 60; f++) lcFrame(s, g, enc, scene, depth, &p, room, n, frame++, false);
	before = lcTable(s, enc);
	GiParams wide = params;
	wide.info[0] = 64;
	lcShift(room, n, big, 64, grown);
	lcPublishAt(g, big, &wide, grown);
	GiPixelParams q = p;
	q.grid = (simd_float4){p.grid.x - 16, p.grid.y - 16, p.grid.z - 16, 64};
	lcFrame(s, g, enc, scene, depth, &q, big, 64, frame++, false);
	check(!s->cache->cleared, "a scene grown around the last keeps the table");
	int32_t o2[4] = {-16, -16, -16, 64};
	lcMoveCheck(s, enc, &before, o0, o2, "growth from the 32-block to the 64-block scene");
	lcFree(&before);
	// A new level: emptied
	mc_gipixel_light_cache(s, 1, 2);
	lcFrame(s, g, enc, scene, depth, &q, big, 64, frame++, false);
	check(s->cache->cleared && !strcmp(s->cache->clearReason, "level"), "a new level empties the table");
	printf("LIGHT_CACHE a new level empties the table\n");
	lcOn(s, false);
	params = *gp;
	lcPublishAt(g, room, &params, zero);
	free(room);
	free(big);
}
#endif
// (g) and GI_LIGHT_CACHE_HASH
static void lcOffHashes(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                        GiParams *gp, uint64_t out[8]) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	int at = 0;
	for (int kind = LC_ROOM; kind <= LC_WINDOW; kind++) {
		lcScene(cells, n, kind, .6f, 1);
		GiParams params = *gp;
		lcLight(&p, kind);
		for (int k = 0; k < 3; k++) params.sun[k] = p.sun[k], params.sky[k] = p.sky[k], params.dir[k] = p.lightDir[k];
		publish(g, cells, &params);
		lcView(&p, proj, kind, n);
		for (int f = 0; f < 6; f++) lcFrame(s, g, enc, scene, depth, &p, cells, n, 70000 + kind * 100 + f, f == 0);
		lcHashes(s, enc, scene, out + at);
		at += 2;
	}
	// the water mirror and the glass mirror (the motion fixtures' scenes, off-screen hits by the corner cache)
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) params.sun[k] = params.sky[k] = 0;
	lcLight(&p, LC_ROOM);
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	glIds();
	for (int water = 1; water >= 0; water--) {
		glMotionScene(g, cells, n);
		if (water) wrMotionScene(cells, n);
		publish(g, cells, &params);
		mc_gipixel_reflections(s, 1);
		mc_gipixel_glass_reflections(s, !water);
		mc_gipixel_reflection_light(s, 8, 0);
		lcCamera(&p, proj, (simd_float3){16, 12, water ? 24 : 21}, water ? 16 : 0, water ? 0 : 15, n);
		for (int f = 0; f < 4; f++) lcFrame(s, g, enc, scene, depth, &p, cells, n, 71000 + f, f == 0);
		id<MTLTexture> mirror = water ? mc_gipixel_water_reflection() : mc_gipixel_glass_reflection();
		check(mirror != nil, "the mirror traced");
		float *v = pixels(enc, mirror), *composed = pixels(enc, scene);
		out[at++] = lcHash(v, mirror.width * mirror.height * 16);
		out[at++] = lcHash(composed, scene.width * scene.height * 16);
		free(v);
		free(composed);
	}
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_glass_reflections(s, 0);
	mc_gipixel_reflections(s, 0);
}
static void lightCacheTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                           GiParams *gp) {
	int n = gp->info[0];
	check(n == 32, "the light cache fixture uses the 32-block scene");
	const char *names[8] = {"lamp-lit room composed", "lamp-lit room traced", "window room composed", "window room traced",
	                        "water mirror", "water mirror composed", "glass mirror", "glass mirror composed"};
	if (getenv("GI_LIGHT_CACHE_HASH")) {
		uint64_t h[8];
		lcOffHashes(s, g, enc, scene, depth, p, cells, gp, h);
		for (int i = 0; i < 8; i++) printf("LIGHT_CACHE_HASH %s %016llx\n", names[i], h[i]);
		return;
	}
#ifndef GI_LIGHT_CACHE_BASE
	const char *parts = getenv("GI_LIGHT_CACHE_PARTS") ? getenv("GI_LIGHT_CACHE_PARTS") : "abcdfg";
	if (strchr(parts, 'g')) {
		// (g) off before, on, off after: the same frames, nothing kept
		uint64_t before[8], after[8];
		lcOffHashes(s, g, enc, scene, depth, p, cells, gp, before);
		check(s->cache == NULL, "switched off, no table exists");
		lcOn(s, true);
		uint64_t during[8];
		lcOffHashes(s, g, enc, scene, depth, p, cells, gp, during);
		check(s->cache != NULL && s->cache->live, "switched on, the table is live");
		lcOn(s, false);
		lcOffHashes(s, g, enc, scene, depth, p, cells, gp, after);
		check(s->cache == NULL, "switched off again, the table is gone");
		int same = 0;
		for (int i = 0; i < 8; i++) {
			printf("LIGHT_CACHE off %s: before %016llx, after %016llx%s\n", names[i], before[i], after[i], before[i] == after[i] ? "" : " DIFFER");
			same += before[i] == after[i];
		}
		check(same == 8, "switched off, every frame is the one from before it was on");
		printf("PASS light cache off: no table, frames unchanged\n");
	}
	if (strchr(parts, 'a')) lcConverged(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'b')) lcClosedRoom(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'c')) {
		lcEdit(s, g, enc, scene, depth, p, cells, gp, 3, 2, "a torch removed", 16);
		lcEdit(s, g, enc, scene, depth, p, cells, gp, 1, 1 | 4, "a wall placed between the torch and half the room", 24);
	}
	if (strchr(parts, 'd')) lcMirror(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'e')) lcCost(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'f')) lcMoves(s, g, enc, scene, depth, p, cells, gp);
	printf("PASS light cache\n");
#endif
}
