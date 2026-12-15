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
// GiCacheNode's floats (touched, lamp rgb, onward rgb, daylight, daylight / level, count, bounce rgb, its count, its daylight
// as found and / level)
enum { LC_FLOATS = 16 };
#endif
enum { LC_ROOM, LC_WINDOW, LC_NIGHT, LC_WHITE, LC_LAMPS, LC_FURNACE };
static const double lcTorch[3] = {10.5, 12.5, 16.5}, lcTorch2[3] = {22.5, 8.5, 10.5};
// kind LC_ROOM and LC_WHITE: a closed room (interior 4..27 x 4..19 x 4..27) of albedo a with a pillar; torch (bit 0),
// second torch (bit 1), wall at x 14 from floor to y 15 (bit 2). LC_WINDOW: the room with an opening through its +X wall,
// open to the sky beyond, and its torches only with bit 3. LC_NIGHT: ground up to y 4 with a few walls and pillars, open sky, a torch.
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
				bool grey = kind == LC_WHITE || kind == LC_FURNACE;
				c->albedo[1] = albedo * (grey ? 1 : .92f);
				c->albedo[2] = albedo * (grey ? 1 : .8f);
				c->albedo[3] = 1;
				for (int f = 0; f < 6; f++)
					for (int k = 0; k < 3; k++) c->faces[f][k] = c->albedo[k];
			}
	// LC_LAMPS: the room lit by 54 torches standing on the floor three blocks apart (a lamp-dense interior); LC_FURNACE: the
	// closed room of albedo a with every block of it glowing alike (its inner faces all emitters).
	if (kind == LC_LAMPS)
		for (int z = 6; z < 27; z += 3)
			for (int x = 6; x < 27; x += 3) {
				if (x >= 17 && x < 21 && z >= 13 && z < 17) continue; // (the pillar)
				GiCell *c = cells + giIndex(x, 4, z, n);
				c->emission[0] = 1.2f;
				c->emission[1] = .95f;
				c->emission[2] = .65f;
				c->emission[3] = 1;
			}
	if (kind == LC_FURNACE)
		for (int i = 0; i < n * n * n; i++)
			if (cells[i].albedo[3] == 1) {
				cells[i].emission[0] = cells[i].emission[1] = cells[i].emission[2] = .05f;
				cells[i].emission[3] = 1;
			}
	if (kind == LC_LAMPS || kind == LC_FURNACE) return;
	const double *torches[2] = {lcTorch, lcTorch2};
	for (int i = 0; i < 2; i++) {
		if ((kind == LC_WINDOW && !(extras & 8)) || !(extras & (1 << i))) continue;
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
#ifndef GI_LIGHT_CACHE_BASE
// ---- Stage 2: the trace's first-bounce vertices read the bounce part (mcopt.shade.ptgi.test.lightCache.bounce) ----
static void lcOnBounce(GiPixel *s, bool on) { mc_gipixel_light_cache(s, on ? 3 : 0, 1); }
// The traced image's luminance (the raw trace before the filter), -1 where the texel is not valid.
static float *lcRawLuminance(GiPixel *s, Enc *enc) {
	float *v = pixels(enc, s->raw);
	int texels = (int)(s->raw.width * s->raw.height);
	float *l = malloc(sizeof(float) * texels);
	for (int i = 0; i < texels; i++) l[i] = v[4 * i + 3] > 0 && isfinite(v[4 * i] + v[4 * i + 1] + v[4 * i + 2]) ? (float)lcLum(v + 4 * i) : -1;
	free(v);
	return l;
}
static float *lcComposedLuminance(Enc *enc, id<MTLTexture> scene) {
	float *v = pixels(enc, scene);
	int texels = (int)(scene.width * scene.height);
	float *l = malloc(sizeof(float) * texels);
	for (int i = 0; i < texels; i++) l[i] = (float)lcLum(v + 4 * i);
	free(v);
	return l;
}
// A converged two-bounce reference of the traced image with the cache off: the mean of `frames` frames.
static double *lcReferenceImage(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, const GiCell *cells,
                                int n, int frames, uint32_t *frame) {
	lcOn(s, false);
	int texels = s->w * s->h;
	double *sum = calloc(texels, sizeof(double));
	int *seen = calloc(texels, sizeof(int));
	for (int f = 0; f < frames; f++) {
		lcFrame(s, g, enc, scene, depth, p, cells, n, (*frame)++, f == 0);
		float *l = lcRawLuminance(s, enc);
		for (int i = 0; i < texels; i++)
			if (l[i] >= 0) sum[i] += l[i], seen[i]++;
		free(l);
	}
	for (int i = 0; i < texels; i++) sum[i] = seen[i] == frames ? sum[i] / frames : -1;
	free(seen);
	return sum;
}
// One sequence against the reference: frames from a history reset (held, or strafing at walking pace when moving), the
// traced image's error (the 64-frame mean against the reference, rms over its mean, and the aggregate), its noise (a single
// frame against the reference, rms over the mean) and the composed frame's change from frame to frame (frames 16 on,
// rms over the composed mean).
typedef struct { double bias, aggregate, noise, flicker; } LcImageStats;
static LcImageStats lcSequence(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                               const GiCell *cells, int n, const double *reference, bool moving, uint32_t *frame) {
	enum { FRAMES = 64 };
	int texels = s->w * s->h, w = (int)scene.width, h = (int)scene.height;
	double *mean = calloc(texels, sizeof(double)), noise2 = 0, ref2 = 0, refSum = 0, change2 = 0, composedSum = 0;
	int judged = 0, changes = 0;
	float *before = NULL;
	simd_float3 eye = {-p.grid.x, -p.grid.y, -p.grid.z};
	for (int f = 0; f < FRAMES; f++) {
		if (moving) p.grid.x = -(eye.x + .07f * f); // (4.3 blocks a second at 60 frames a second, along x)
		lcFrame(s, g, enc, scene, depth, &p, cells, n, (*frame)++, f == 0);
		float *l = lcRawLuminance(s, enc);
		for (int i = 0; i < texels; i++) {
			if (reference[i] < 0 || l[i] < 0) continue;
			mean[i] += l[i];
			if (!moving) noise2 += (l[i] - reference[i]) * (l[i] - reference[i]), judged++;
		}
		free(l);
		float *c = lcComposedLuminance(enc, scene);
		if (before && f >= 16)
			for (int i = 0; i < w * h; i++) change2 += (c[i] - before[i]) * (c[i] - before[i]), composedSum += c[i], changes++;
		free(before);
		before = c;
	}
	free(before);
	double bias2 = 0, sum = 0;
	int counted = 0;
	for (int i = 0; i < texels; i++) {
		if (reference[i] < 0) continue;
		double m = mean[i] / FRAMES;
		bias2 += (m - reference[i]) * (m - reference[i]);
		sum += m;
		refSum += reference[i];
		ref2 += reference[i];
		counted++;
	}
	free(mean);
	double refMean = refSum / fmax(counted, 1);
	LcImageStats st = {moving ? 0 : sqrt(bias2 / fmax(counted, 1)) / refMean, moving ? 0 : sum / fmax(refSum, 1e-30) - 1,
	                   judged ? sqrt(noise2 / judged) / refMean : 0, changes ? sqrt(change2 / changes) / (composedSum / changes) : 0};
	(void)ref2;
	return st;
}
// (h) The bounce part against today's path: per scene, a 1024-frame two-bounce reference with the cache off, then today's
// path and the cache's (warmed for 300 frames first), each held and strafing.
static void lcBounceImages(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                           GiParams *gp) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	const int kinds[] = {LC_ROOM, LC_WINDOW, LC_NIGHT, LC_LAMPS};
	const char *names[] = {"lamp-lit room", "window room by day", "yard at night", "room of 54 torches"};
	uint32_t frame = 100000;
	int frames = getenv("GI_LIGHT_CACHE_REFERENCE_FRAMES") ? atoi(getenv("GI_LIGHT_CACHE_REFERENCE_FRAMES")) : 1024;
	for (int k = 0; k < 4; k++) {
		int kind = kinds[k];
		lcScene(cells, n, kind, .6f, 1);
		GiParams params = *gp;
		lcLight(&p, kind);
		for (int c = 0; c < 3; c++) params.sun[c] = p.sun[c], params.sky[c] = p.sky[c], params.dir[c] = p.lightDir[c];
		publish(g, cells, &params);
		lcView(&p, proj, kind, n);
		double *reference = lcReferenceImage(s, g, enc, scene, depth, &p, cells, n, frames, &frame);
		LcImageStats st[2][2];
		id<MTLBuffer> counts = [enc->ctx->device newBufferWithLength:16 options:MTLResourceStorageModeShared];
		uint32_t *count = counts.contents;
		for (int on = 0; on < 2; on++) {
			lcOnBounce(s, on);
			if (on)
				for (int f = 0; f < 300; f++) lcFrame(s, g, enc, scene, depth, &p, cells, n, frame++, f == 0);
			memset(count, 0, 16);
			if (on) mc_gipixel_light_cache_stats(counts);
			for (int moving = 0; moving < 2; moving++) st[on][moving] = lcSequence(s, g, enc, scene, depth, p, cells, n, reference, moving, &frame);
			mc_gipixel_light_cache_stats(nil);
		}
		double eligible = fmax((double)count[0] + count[1] + count[2], 1);
		lcOnBounce(s, false);
		printf("LIGHT_CACHE bounce, %s: against the %d-frame reference, today's path and the cache's: error of the 64-frame mean rms "
		       "%.4f and %.4f (aggregate %+.2f%% and %+.2f%%); noise of a frame rms %.4f and %.4f; the filtered frame's change held "
		       "%.4f and %.4f, strafing %.4f and %.4f\n", names[k], frames, st[0][0].bias, st[1][0].bias, 100 * st[0][0].aggregate,
		       100 * st[1][0].aggregate, st[0][0].noise, st[1][0].noise, st[0][0].flicker, st[1][0].flicker, st[0][1].flicker, st[1][1].flicker);
		printf("LIGHT_CACHE bounce, %s: first-bounce vertices that could read the cache: %.1f%% read, %.1f%% traced on, %.1f%% refreshed\n",
		       names[k], 100.0 * count[0] / eligible, 100.0 * count[1] / eligible, 100.0 * count[2] / eligible);
		[counts release];
		check(st[1][0].bias <= st[0][0].bias * 1.02 + .002, "the bounce part's image is no further from the reference than today's path");
		check(fabs(st[1][0].aggregate) <= fabs(st[0][0].aggregate) + .01, "and keeps its level (within 1%)");
		check(st[1][0].noise <= st[0][0].noise * 1.02, "its frames are no noisier");
		check(st[1][0].flicker <= st[0][0].flicker * 1.05 + 1e-4 && st[1][1].flicker <= st[0][1].flicker * 1.05 + 1e-4,
		      "and the filtered frame changes no more, held or strafing");
		free(reference);
		fflush(stdout);
	}
}
// The traced image's mean over its valid texels, over `frames` frames.
static double lcImageMean(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, const GiCell *cells,
                          int n, int frames, uint32_t *frame, bool reset) {
	double sum = 0;
	long count = 0;
	for (int f = 0; f < frames; f++) {
		lcFrame(s, g, enc, scene, depth, p, cells, n, (*frame)++, reset && f == 0);
		float *l = lcRawLuminance(s, enc);
		for (int i = 0; i < s->w * s->h; i++)
			if (l[i] >= 0) sum += l[i], count++;
		free(l);
	}
	return count ? sum / count : 0;
}
// (i) The furnace room: a closed room whose every block glows alike, of albedo .5 and .8. With b traced bounces the light
// arriving anywhere is the glow's direct light D times 1 + a + ... + a^b, whatever the room's shape (a glowing block's power
// here follows its albedo, so D is taken out as the ratio of two bounces to one: (1 + a + a^2) / (1 + a)). The cache's bounce
// part must give today's two-bounce light (no light counted twice, the bounce strength once), at strength 1 and 1.5.
static void lcFurnace(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                      GiParams *gp) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	const float albedos[] = {.5f, .8f};
	uint32_t frame = 200000;
	for (int a = 0; a < 2; a++)
		for (int strong = 0; strong < 2; strong++) {
			lcScene(cells, n, LC_FURNACE, albedos[a], 0);
			lcLight(&p, LC_FURNACE);
			p.settings.x = strong ? 1.5f : 1;
			publish(g, cells, gp);
			lcView(&p, proj, LC_ROOM, n);
			lcOnBounce(s, false);
			GiPixelParams one = p;
			one.control.y = 1;
			double e1 = lcImageMean(s, g, enc, scene, depth, &one, cells, n, 256, &frame, true);
			double off = lcImageMean(s, g, enc, scene, depth, &p, cells, n, 256, &frame, true);
			lcOnBounce(s, true);
			lcImageMean(s, g, enc, scene, depth, &p, cells, n, 200, &frame, true);
			double on = lcImageMean(s, g, enc, scene, depth, &p, cells, n, 256, &frame, false);
			lcOnBounce(s, false);
			// (the bounce strength s scales everything past the first bounce: one bounce D(1 + s a), two D(1 + s a + s a^2))
			double r = albedos[a], k = p.settings.x, expected = (1 + k * r + k * r * r) / (1 + k * r);
			printf("LIGHT_CACHE furnace room, albedo %.1f, bounce strength %.1f: two bounces over one, today's path %.4f, the cache's "
			       "%.4f (closed form %.4f; %+.2f%% and %+.2f%%)\n", r, k, off / e1, on / e1, expected, 100 * (off / e1 / expected - 1),
			       100 * (on / e1 / expected - 1));
			check(fabs(on / off - 1) < .02, "the furnace room's light with the bounce part is today's within 2%");
			check(fabs(on / e1 / expected - 1) < .03, "and the closed form's within 3%");
		}
}
// (j) Edits with the bounce part: a torch removed, a wall placed; the traced image's mean against the new scene's reference
// frame by frame, today's path and the cache's.
static void lcBounceEdits(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                          GiParams *gp) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	const int before[2] = {3, 1}, after[2] = {2, 1 | 4};
	const char *names[2] = {"a torch removed", "a wall placed between the torch and half the room"};
	uint32_t frame = 300000;
	for (int e = 0; e < 2; e++) {
		enum { FRAMES = 48 };
		double seen[2][FRAMES];
		for (int on = 0; on < 2; on++) {
			lcScene(cells, n, LC_ROOM, .6f, before[e]);
			lcLight(&p, LC_ROOM);
			publish(g, cells, gp);
			lcView(&p, proj, LC_ROOM, n);
			lcOnBounce(s, on);
			lcImageMean(s, g, enc, scene, depth, &p, cells, n, 200, &frame, true);
			lcScene(cells, n, LC_ROOM, .6f, after[e]);
			publish(g, cells, gp);
			for (int f = 0; f < FRAMES; f++) seen[on][f] = lcImageMean(s, g, enc, scene, depth, &p, cells, n, 1, &frame, false);
			lcOnBounce(s, false);
		}
		double reference = lcImageMean(s, g, enc, scene, depth, &p, cells, n, 256, &frame, true);
		int within[2] = {-1, -1};
		for (int on = 0; on < 2; on++)
			for (int f = 0; f < FRAMES; f++) {
				// (a single frame's mean: within 5%, or within 5% plus its own noise, judged on 4-frame means)
				double m = 0;
				int c = 0;
				for (int k = f; k < FRAMES && k < f + 4; k++) m += seen[on][k], c++;
				m /= c;
				if (fabs(m / reference - 1) < .05) {
					if (within[on] < 0) within[on] = f + 1;
				} else
					within[on] = -1;
			}
		printf("LIGHT_CACHE bounce, %s: the traced image's mean within 5%% of the new scene's from frame %d with today's path, %d "
		       "with the cache's (frame 1: %+.1f%% and %+.1f%%; frame 8: %+.1f%% and %+.1f%%)\n", names[e], within[0], within[1],
		       100 * (seen[0][0] / reference - 1), 100 * (seen[1][0] / reference - 1), 100 * (seen[0][7] / reference - 1),
		       100 * (seen[1][7] / reference - 1));
		check(within[1] > 0 && within[1] <= within[0] + 2, "the cache's image follows the edit as fast as today's path");
	}
}
// The traced image's daylight share over `frames` frames: the luminance of its valid texels that the sky and sun carry
// (raw alpha is 1 + the share that is not daylight, with the compute filter) over their luminance.
static double lcDaylightShare(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p,
                              const GiCell *cells, int n, int frames, uint32_t *frame, bool reset) {
	double day = 0, all = 0;
	for (int f = 0; f < frames; f++) {
		lcFrame(s, g, enc, scene, depth, p, cells, n, (*frame)++, reset && f == 0);
		float *v = pixels(enc, s->raw);
		for (int i = 0; i < s->w * s->h; i++) {
			float a = v[4 * i + 3];
			if (a < 1 || a > 2 || !isfinite(v[4 * i] + v[4 * i + 1] + v[4 * i + 2])) continue;
			double l = lcLum(v + 4 * i);
			day += l * (2 - a);
			all += l;
		}
		free(v);
	}
	return all > 0 ? day / all : 0;
}
// (l) The daylight share of the bounce part's light after the daylight level changes under a settled cache (dawn, dusk): a
// node keeps its light with the daylight it held as found and moves that part to this frame's level as it is read
// (giCacheBounceRead), and the share it hands the path must be that of the light it returns. The traced image's daylight
// share (which sets the filter's history limit per texel), the cache's against today's path at the new level, frames 1 to
// 32 after the change: the window room at dawn (a fifth of the level to all of it) and at dusk, a closed room lit by a
// torch (no daylight reaches it: the share stays 0) and the window room with a torch at dawn and at dusk.
static void lcDaylightLevels(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	const int kinds[5] = {LC_WINDOW, LC_WINDOW, LC_ROOM, LC_WINDOW, LC_WINDOW}, extras[5] = {0, 0, 1, 1 | 8, 1 | 8};
	const float from[5] = {.2f, 1, 1, .2f, 1}, to[5] = {1, .2f, .2f, 1, .2f};
	const char *names[5] = {"window room at dawn", "window room at dusk", "torch-lit closed room at dusk", "window room with a torch at dawn",
	                        "window room with a torch at dusk"};
	uint32_t frame = 500000;
	for (int k = 0; k < 5; k++) {
		lcScene(cells, n, kinds[k], .6f, extras[k]);
		lcLight(&p, LC_WINDOW);
		publish(g, cells, gp);
		lcView(&p, proj, kinds[k], n);
		const simd_float4 sun = p.sun, sky = p.sky;
		double before[2], after[2], settledShare = 0;
		for (int on = 0; on < 2; on++) {
			lcOnBounce(s, on);
			p.sun = sun * from[k], p.sky = sky * from[k];
			before[on] = lcDaylightShare(s, g, enc, scene, depth, &p, cells, n, on ? 300 : 32, &frame, true);
			p.sun = sun * to[k], p.sky = sky * to[k];
			after[on] = lcDaylightShare(s, g, enc, scene, depth, &p, cells, n, 32, &frame, false);
		}
		lcOnBounce(s, false);
		settledShare = after[0];
		printf("LIGHT_CACHE daylight share, %s (level x%.1f to x%.1f): the traced image's share before the change %.4f with today's "
		       "path, %.4f with the cache's; frames 1 to 32 after it %.4f and %.4f (%+.4f)\n", names[k], from[k], to[k], before[0],
		       before[1], after[0], after[1], after[1] - after[0]);
		check(fabs(after[1] - after[0]) <= .01 + .02 * settledShare, "the cache's daylight share after a change of level is today's path's (within 0.01 + 2%)");
		if (kinds[k] == LC_ROOM) check(after[1] == 0 && after[0] == 0, "no daylight share where no daylight reaches");
		fflush(stdout);
	}
}
// The CPU's giHash (ptgi.metal).
static uint32_t lcHashWord(uint32_t v) {
	v ^= v >> 16;
	v *= 0x7feb352du;
	v ^= v >> 15;
	v *= 0x846ca68bu;
	return v ^ (v >> 16);
}
static NSString *lcShaderDir; // (the shaders the run was given, for the schedule probe)
// (m) The bounce part's refresh schedule against the young skip and the bounce lattice, enumerated on the GPU with the
// shaders' own functions (giCacheRefreshDue, giYoungSkipTurn, giBounceTexel, giBounceFrame) over 4096 frames at the 692x434
// and 864x542 trace grids. A settled 8x8 tile in a held view traces one frame of each pair; every such tile must still get
// a refresh on a frame it traces at least once in 34 frames (one in 32 on average), and before the skip applies one in 16
// (at most 17 apart). In the bounce pass (mcopt.shade.ptgi.test.bounceScale) a tile of packed threads refreshes at the lattice
// offset of its due frames: over the run every offset of cycles 2, 4, 9 and 16 must take its share (within 20%), the
// lattice turning each frame and every second frame (with the skip).
static void lcRefreshSchedule(Enc *enc) {
	static const char *probe =
		"\nkernel void lc_refresh_settled(constant uint4 *q [[buffer(0)]], device uint4 *out [[buffer(1)]], uint i [[thread_position_in_grid]]) {"
		"	if (i >= q[0].x * q[0].y) return;"
		"	uint2 tile = uint2(i % q[0].x, i / q[0].x);"
		"	uint last = q[1].x, longest = 0, traced = 0, due = 0, dueLongest = 0, dueLast = q[1].x;"
		"	for (uint f = q[1].x; f < q[1].x + q[0].z; f++) {"
		"		if (!giCacheRefreshDue(tile, f, q[0].w)) continue;"
		"		due++; dueLongest = max(dueLongest, f + 1 - dueLast); dueLast = f + 1;"
		"		if (giYoungSkipTurn(tile, f)) continue;"
		"		traced++; longest = max(longest, f + 1 - last); last = f + 1;"
		"	}"
		"	out[i] = uint4(traced, max(longest, q[1].x + q[0].z - last), due, max(dueLongest, q[1].x + q[0].z - dueLast));"
		"}\n"
		"kernel void lc_refresh_lattice(constant GiPixelParams &p [[buffer(0)]], constant uint4 *q [[buffer(1)]], device uint *out [[buffer(2)]],"
		"                               uint i [[thread_position_in_grid]]) {"
		"	if (i >= q[0].x * q[0].y) return;"
		"	uint2 tile = uint2(i % q[0].x, i / q[0].x), lane = tile * 8u;"
		"	uint cycle = giBounceCycle(p), side = cycle < 4u ? 2u : giBounceSide(cycle);"
		"	for (uint k = 0; k < 16u; k++) out[16u * i + k] = 0;"
		"	for (uint f = q[1].x; f < q[1].x + q[0].z; f++) {"
		"		if (!giCacheRefreshDue(tile, f, q[0].w)) continue;"
		"		uint2 at = giBounceTexel(lane, cycle, giBounceFrame(p, f));"
		"		uint k = cycle < 4u ? at.x - 2u * lane.x : (at.y - lane.y * side) * side + (at.x - lane.x * side);"
		"		out[16u * i + min(k, 15u)]++;"
		"	}"
		"}\n";
	NSError *err = nil;
	id<MTLLibrary> lib = [enc->ctx->device newLibraryWithSource:[fixtureShaders(lcShaderDir) stringByAppendingString:@(probe)] options:nil error:&err];
	check(lib != nil, err.localizedDescription.UTF8String);
	id<MTLFunction> settledFn = [lib newFunctionWithName:@"lc_refresh_settled"], latticeFn = [lib newFunctionWithName:@"lc_refresh_lattice"];
	id<MTLComputePipelineState> settled = [enc->ctx->device newComputePipelineStateWithFunction:settledFn error:&err];
	id<MTLComputePipelineState> lattice = settled ? [enc->ctx->device newComputePipelineStateWithFunction:latticeFn error:&err] : nil;
	check(settled && lattice, "the refresh schedule probe builds");
	enum { FRAMES = 4096, REFRESH = 16 };
	const uint32_t start = 1000003; // (any frame number: the schedule turns with it)
	const int grids[2][2] = {{692, 434}, {864, 542}};
	id<MTLBuffer> out = [enc->ctx->device newBufferWithLength:(size_t)16 * 4 * 120 * 72 options:MTLResourceStorageModeShared];
	bool ok = true;
	for (int gi = 0; gi < 2; gi++) {
		int w = grids[gi][0], h = grids[gi][1], tx = (w + 7) / 8, ty = (h + 7) / 8, tiles = tx * ty;
		uint32_t q[8] = {(uint32_t)tx, (uint32_t)ty, FRAMES, REFRESH, start, 0, 0, 0};
		id<MTLComputeCommandEncoder> e = [mc_frame_cmd(enc) computeCommandEncoder];
		[e setComputePipelineState:settled];
		[e setBytes:q length:sizeof q atIndex:0];
		[e setBuffer:out offset:0 atIndex:1];
		[e dispatchThreads:MTLSizeMake((NSUInteger)tiles, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[e endEncoding];
		finish(enc);
		const uint32_t *v = out.contents;
		int never = 0, longest = 0, dueLongest = 0, over = 0;
		long traced = 0, due = 0;
		for (int t = 0; t < tiles; t++) {
			never += v[4 * t] == 0;
			over += v[4 * t + 1] > 34;
			longest = v[4 * t + 1] > (uint32_t)longest ? (int)v[4 * t + 1] : longest;
			dueLongest = v[4 * t + 3] > (uint32_t)dueLongest ? (int)v[4 * t + 3] : dueLongest;
			traced += v[4 * t], due += v[4 * t + 2];
		}
		printf("LIGHT_CACHE refresh schedule, %dx%d trace grid (%d tiles), %d frames: settled tiles with no refresh on a traced frame %d, "
		       "with a wait over 34 frames %d, longest wait %d frames, refreshes traced 1 in %.1f tile-frames; before the skip: due 1 in "
		       "%.1f, longest wait %d\n", w, h, tiles, FRAMES, never, over, longest, (double)tiles * FRAMES / fmax(traced, 1),
		       (double)tiles * FRAMES / fmax(due, 1), dueLongest);
		ok = ok && never == 0 && over == 0 && dueLongest <= REFRESH + 1 && fabs((double)tiles * FRAMES / fmax(due, 1) - REFRESH) < .01 &&
		     fabs((double)tiles * FRAMES / fmax(traced, 1) - 2 * REFRESH) < .5;
		// The bounce pass's packed tiles
		const int cycles[4] = {2, 4, 9, 16};
		for (int c = 0; c < 4; c++)
			for (int half = 0; half < 2; half++) {
				int cycle = cycles[c], side = cycle < 4 ? 0 : cycle >= 16 ? 4 : cycle >= 9 ? 3 : 2;
				int lw = cycle < 4 ? (w + 1) / 2 : (w + side - 1) / side, lh = cycle < 4 ? h : (h + side - 1) / side;
				int ltx = (lw + 7) / 8, lty = (lh + 7) / 8, lt = ltx * lty, offsets = cycle < 4 ? 2 : cycle;
				GiPixelParams pp = {0};
				pp.moverBounds[80].w = half ? -cycle : cycle;
				uint32_t lq[8] = {(uint32_t)ltx, (uint32_t)lty, FRAMES, REFRESH, start, 0, 0, 0};
				e = [mc_frame_cmd(enc) computeCommandEncoder];
				[e setComputePipelineState:lattice];
				[e setBytes:&pp length:sizeof pp atIndex:0];
				[e setBytes:lq length:sizeof lq atIndex:1];
				[e setBuffer:out offset:0 atIndex:2];
				[e dispatchThreads:MTLSizeMake((NSUInteger)lt, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
				[e endEncoding];
				finish(enc);
				const uint32_t *o = out.contents;
				double least = 1e9, most = 0;
				int missing = 0;
				for (int t = 0; t < lt; t++) {
					double total = 0;
					for (int k = 0; k < offsets; k++) total += o[16 * t + k];
					bool miss = false;
					for (int k = 0; k < offsets; k++) {
						double share = o[16 * t + k] / fmax(total, 1) * offsets;
						least = fmin(least, share), most = fmax(most, share);
						miss |= o[16 * t + k] == 0;
					}
					missing += miss;
				}
				printf("LIGHT_CACHE refresh schedule, %dx%d, bounce cycle %d, lattice turning %s: per tile of packed threads, the due "
				       "frames' share at each lattice offset from %.2f to %.2f of an equal share; tiles that never refresh at some offset "
				       "%d of %d\n", w, h, cycle, half ? "every second frame" : "each frame", least, most, missing, lt);
				ok = ok && least >= .8 && most <= 1.25 && missing == 0;
			}
	}
	fflush(stdout);
	check(ok, "every settled tile refreshes on a traced frame within 34 frames, every tile once in 16 before the skip, and every "
	          "lattice offset takes its share of the refreshes");
	printf("PASS light cache refresh schedule\n");
	[out release];
	[settled release];
	[lattice release];
	[settledFn release];
	[latticeFn release];
	[lib release];
}
// (n) What the schedule does to the light (a measurement for choosing it; GI_LIGHT_CACHE_PARTS=n alone): the lamp-lit room,
// the room of 54 torches and the window room by day, held, with the bounce part and the young paths' skip (mode 2), as the
// game runs a settled view: against a converged reference with the cache off (GI_LIGHT_CACHE_REFERENCE_FRAMES, 512), the mean
// of the frames each texel traced over 256 frames after 300 of warm-up, by class: the trace tiles whose refreshes the
// even period put on skipped frames only (giHash(tile) + x + y odd) and the others; with GI_BOUNCE_SCALE (the split: its
// lattice at 25%, cycle 4), the texels at the lattice offset that period refreshed and the others. And the nodes' age: per
// node read on every frame of the 256, the frames between two changes of its mean (a deposit moves it; the window's decay
// does not). GI_LIGHT_CACHE_SEED=<n> starts at other frame numbers (other random sequences).
static void lcRefreshLight(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                           GiParams *gp) {
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	const int kinds[3] = {LC_ROOM, LC_LAMPS, LC_WINDOW};
	const char *names[3] = {"lamp-lit room", "room of 54 torches", "window room by day"};
	int frames = getenv("GI_LIGHT_CACHE_REFERENCE_FRAMES") ? atoi(getenv("GI_LIGHT_CACHE_REFERENCE_FRAMES")) : 512;
	int split = getenv("GI_BOUNCE_SCALE") ? atoi(getenv("GI_BOUNCE_SCALE")) : 0;
	// (GI_LIGHT_CACHE_SEED=<n>: other frame numbers, so other random sequences, for the spread of a run against itself)
	uint32_t frame = 600000 + (getenv("GI_LIGHT_CACHE_SEED") ? (uint32_t)atoi(getenv("GI_LIGHT_CACHE_SEED")) * 7919u : 0);
	for (int k = 0; k < 3; k++) {
		int kind = kinds[k];
		lcScene(cells, n, kind, .6f, 1);
		GiParams params = *gp;
		lcLight(&p, kind);
		for (int c = 0; c < 3; c++) params.sun[c] = p.sun[c], params.sky[c] = p.sky[c], params.dir[c] = p.lightDir[c];
		publish(g, cells, &params);
		lcView(&p, proj, kind, n);
		mc_gipixel_young_paths(s, 0);
		mc_gipixel_bounce_scale(s, 0);
		double *reference = lcReferenceImage(s, g, enc, scene, depth, &p, cells, n, frames, &frame);
		int texels = s->w * s->h;
		// The classes
		uint8_t *cls = calloc(texels, 1);
		for (int y = 0; y < s->h; y++)
			for (int x = 0; x < s->w; x++) {
				if (!split) {
					uint32_t tx = x >> 3, ty = y >> 3;
					cls[y * s->w + x] = ((tx + ty + lcHashWord(tx | (ty << 16))) & 1) != 0;
				} else {
					// (cycle 4, turning every second frame: the due frames f = -h mod 16 always meet (f >> 1) & 3 = (r >> 1) & 3)
					static const int order4[4] = {0, 3, 1, 2};
					uint32_t lx = x >> 1, ly = y >> 1, tx = lx >> 3, ty = ly >> 3, r = (0u - lcHashWord(tx | (ty << 16))) & 15u;
					int j = order4[(r >> 1) & 3];
					cls[y * s->w + x] = !((x & 1) == (j & 1) && (y & 1) == (j >> 1));
				}
			}
		mc_gipixel_young_paths(s, 2);
		if (split) mc_gipixel_bounce_scale(s, split);
		lcOnBounce(s, true);
		for (int f = 0; f < 300; f++) lcFrame(s, g, enc, scene, depth, &p, cells, n, frame++, f == 0);
		double *sum = calloc(texels, sizeof(double));
		int *seen = calloc(texels, sizeof(int)), skipped = 0, judged = 0;
		LcTable last = lcTable(s, enc);
		int slots = last.slots;
		int *lastChange = calloc(slots, sizeof(int)), *longest = calloc(slots, sizeof(int)), *reads = calloc(slots, sizeof(int));
		long gapSum = 0, gapCount = 0;
		enum { RUN = 256 };
		for (int f = 0; f < RUN; f++) {
			lcFrame(s, g, enc, scene, depth, &p, cells, n, frame++, false);
			float *v = pixels(enc, s->raw);
			for (int i = 0; i < texels; i++) {
				float a = v[4 * i + 3];
				if (a >= .5f && a < 1) skipped++;
				if (a < 1 || !isfinite(v[4 * i] + v[4 * i + 1] + v[4 * i + 2])) continue;
				sum[i] += lcLum(v + 4 * i), seen[i]++, judged++;
			}
			free(v);
			LcTable now = lcTable(s, enc);
			uint32_t stamp = 2 * s->cache->frame;
			for (int i = 0; i < slots; i++) {
				const float *a = last.nodes + LC_FLOATS * i, *b = now.nodes + LC_FLOATS * i;
				if (now.keys[i] != last.keys[i] || b[13] <= 0) {
					lastChange[i] = f, longest[i] = 0, reads[i] = 0;
					continue;
				}
				if ((((const uint32_t *)b)[0] >> 1) + 1 >= (stamp >> 1)) reads[i]++;
				double before = a[13] > 0 ? lcLum(a + 10) / a[13] : -1, after = lcLum(b + 10) / b[13];
				if (fabs(after - before) > 1e-6 * fmax(after, 1e-6)) {
					int gap = f - lastChange[i];
					if (gap > longest[i]) longest[i] = gap;
					if (reads[i] == f + 1) gapSum += gap, gapCount++;
					lastChange[i] = f;
				}
			}
			lcFree(&last);
			last = now;
		}
		// The nodes read on every frame: their longest wait for a deposit (counting the run's end as one)
		int readNodes = 0, over32 = 0, over64 = 0, worst = 0;
		for (int i = 0; i < slots; i++) {
			if (reads[i] != RUN) continue;
			int wait = longest[i] > RUN - 1 - lastChange[i] ? longest[i] : RUN - 1 - lastChange[i];
			readNodes++, over32 += wait > 32, over64 += wait > 64;
			if (wait > worst) worst = wait;
		}
		lcFree(&last);
		lcOnBounce(s, false);
		mc_gipixel_young_paths(s, 0);
		mc_gipixel_bounce_scale(s, 0);
		double m[2] = {0}, r[2] = {0}, e2[2] = {0};
		int c[2] = {0};
		for (int i = 0; i < texels; i++) {
			if (reference[i] < 0 || !seen[i]) continue;
			double mean = sum[i] / seen[i];
			int q = cls[i];
			m[q] += mean, r[q] += reference[i], e2[q] += (mean - reference[i]) * (mean - reference[i]), c[q]++;
		}
		printf("LIGHT_CACHE refresh and the light, %s%s: texels skipped %.1f%% of texel-frames; against the %d-frame reference, the "
		       "classes %s %d texels %+.2f%% (rms %.4f), %s %d texels %+.2f%% (rms %.4f); nodes read on every frame %d, the frames "
		       "between deposits %.2f on average, a wait over 32 frames on %d, over 64 on %d, longest %d\n", names[k],
		       split ? " (bounce split, cycle 4)" : "", 100.0 * skipped / fmax(skipped + judged, 1), frames,
		       split ? "off the refreshed offset" : "refreshed on skipped frames only", c[1], 100 * (m[1] / fmax(r[1], 1e-30) - 1),
		       sqrt(e2[1] / fmax(c[1], 1)) / (r[1] / fmax(c[1], 1)), split ? "at it" : "the others", c[0],
		       100 * (m[0] / fmax(r[0], 1e-30) - 1), sqrt(e2[0] / fmax(c[0], 1)) / (r[0] / fmax(c[0], 1)), readNodes,
		       gapCount ? (double)gapSum / gapCount : 0, over32, over64, worst);
		fflush(stdout);
		free(lastChange), free(longest), free(reads), free(sum), free(seen), free(cls), free(reference);
	}
}
// (k) Cost with the bounce part (with GI_LIGHT_CACHE_PARTS=k alone): the room of 54 torches and the pool at night, held, at
// the run's trace grid, in ABCD blocks: off, the cache with its bounce part, bounce sample reuse alone, both.
static void lcBounceCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                         GiParams *gp) {
	if (!mc_gi_timing_on) mc_gi_timing_enable(1);
	int n = gp->info[0];
	simd_float4x4 proj = lcLens((int)scene.width, (int)scene.height);
	const char *names[4] = {"off", "cache with its bounce part", "bounce sample reuse alone", "both"};
	// GI_LIGHT_CACHE_PASSES=sweep,nofeed: the cache's own passes changed for timing their parts (mc_gipixel_light_cache_tune_passes)
	if (getenv("GI_LIGHT_CACHE_PASSES")) {
		int sweep = 0, noFeed = 0;
		sscanf(getenv("GI_LIGHT_CACHE_PASSES"), "%d,%d", &sweep, &noFeed);
		mc_gipixel_light_cache_tune_passes(sweep, noFeed);
	}
	int rounds = getenv("GI_LIGHT_CACHE_PAIRS") ? atoi(getenv("GI_LIGHT_CACHE_PAIRS")) : 3, frames = 64;
	for (int sc = 0; sc < 2; sc++) {
		lcScene(cells, n, sc ? LC_ROOM : LC_LAMPS, .6f, 3);
		lcLight(&p, LC_LAMPS);
		p.settings.z = 2;
		publish(g, cells, gp);
		lcView(&p, proj, LC_ROOM, n);
		double trace[4] = {0}, cache[4] = {0}, total[4] = {0};
		int counted[4] = {0};
		uint32_t frame = 400000 + (uint32_t)sc * 100000;
		for (int r = 0; r < rounds; r++)
			for (int k = 0; k < 4; k++) {
				int state = (r & 1) ? 3 - k : k; // (the order turns each round)
				bool on = state == 1 || state == 3;
				lcOnBounce(s, on);
				GiPixelParams q = p;
				if (state >= 2) q.control.x |= GI_TEST_BOUNCE_RESERVOIRS;
				// (the table is made anew when the switch comes on: 160 frames to fill it first, untimed)
				for (int f = 0; on && f < 160; f++) lcFrame(s, g, enc, scene, depth, &q, cells, n, frame++, f == 0);
				for (int f = 0; f < frames; f++) {
					lcFrame(s, g, enc, scene, depth, &q, cells, n, frame++, f == 0 && !on);
					float v[GI_TIMING_VALUES];
					if (f >= frames / 2 && mc_gi_timing_read(v, GI_TIMING_VALUES)) {
						trace[state] += v[GI_TIMING_TRACE];
						cache[state] += v[GI_TIMING_CACHE];
						total[state] += v[GI_TIMING_TOTAL];
						counted[state]++;
					}
				}
			}
		lcOnBounce(s, false);
		for (int k = 0; k < 4; k++) {
			double c = fmax(counted[k], 1);
			printf("LIGHT_CACHE bounce cost, %s, trace grid %dx%d, %s: trace (with the reuse pass) %.3f ms, cache stage %.3f ms, GI total "
			       "%.3f ms\n", sc ? "lamp-lit room (2 torches)" : "room of 54 torches", s->w, s->h, names[k], trace[k] / c, cache[k] / c, total[k] / c);
		}
		fflush(stdout);
	}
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
	if (strchr(parts, 'h')) lcBounceImages(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'i')) lcFurnace(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'j')) lcBounceEdits(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'k')) lcBounceCost(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'l')) lcDaylightLevels(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'm')) lcRefreshSchedule(enc);
	if (strchr(parts, 'n')) lcRefreshLight(s, g, enc, scene, depth, p, cells, gp);
	printf("PASS light cache\n");
#endif
}
