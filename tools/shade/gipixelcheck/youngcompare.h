// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_YOUNG_ONLY=1 GI_YOUNG_COMPARE=1: the remedies for a young history compared frame by frame (mcgiyoung.h): nothing,
// the young clamp (mcopt.shade.ptgi.test.youngClamp), the world-space prior (youngPrior, "A"), the path budget by history
// length (youngPaths, "B"), their combinations, and a uniform 1.25 paths a texel as the equal-cost control. Run at
// `check <shaders> 640 compute 2` with GI_HEIGHT=400, as GI_YOUNG_ONLY. Uses detail.h's scenes, guides and reference and
// young.h's window and glow scenes (the glow room has no stale case).
//
// Each run holds the view for YC_WARM frames (the history settled, the prior's light volume warm, B's skip in play), then:
//   restart  a full history restart (a hitch, a change of options), the light volume kept; then frames 1..32 measured and
//            the held view followed to frame 256 for the settled mean and the path budget
//   cold     the same with the light volume dropped too (a teleport to a place not seen before): the prior starts cold,
//            with its warm-up
//   band     the view held turned by YC_TURN radians, then turned back in one frame: the band it reveals is young, the rest
//            keeps its history; frames 1..32 over the band's texels
//   stale    a change while the surface was not watched, with a history restart: the room's second torch removed (an
//            emitter edit, which restarts the volume's texels it can reach) or the window scene's open block closed, its slit
//            left (a geometry edit, which the volume does not answer), measured against the new state's reference
// Per frame over the measured texels, the mean of the runs: specks (young.h's rule: brightest of the 7x7 and above twice
// the reference, per frame at 480x300), rms error over the reference level, mean over the reference, flicker (rms change
// from the frame before over the reference level), the GPU time of trace, filter, light volume and all of GI (median of
// the runs), and paths per valid texel (B's per-texel record; nominal otherwise).
// With GI_YC_ASSERT=1 the check fails if the prior moves the mean of a frame of the restart case from frame GI_PRIOR_FADE
// on by more than 2e-4 (the rounding of its own kernel build), if A,
// B or A+B moves the settled mean (frames 193..256) more than 1% from nothing, or if the stale light the prior shows
// is not gone (within 1% of nothing) by frame 16.
//   GI_YOUNG_SCENES=room,porch,window,glow   GI_YC_CASES=restart,cold,band,stale   GI_YOUNG_RUNS=4
//   GI_YC_CONFIGS=none,filter,A,B,A+B,A+B+filter,u125 (also B1: young paths without the skip, filter+A, filter+B)
//   GI_YC_PRIOR=4 (the prior's weight in frames)   GI_YC_WARM=7 (the volume's warm-up frames)   GI_YOUNG_REFERENCE=128
//   GI_YC_PNG=<dir>   the first run's frames 1, 4 and 16 and the reference as pictures
//   GI_YOUNG_BOTH=<mask>   bits ORed into every config's control word (1024: bounce sample reuse)
enum { YC_FRAMES = 32, YC_HELD = 256, YC_WARM = 160, YC_MAX_RUNS = 16 };
// GI_YC_TURN=<radians>: a wider band (a larger share of the view revealed at once), .1 by default.
#define YC_TURN (getenv("GI_YC_TURN") ? atof(getenv("GI_YC_TURN")) : .1)
typedef struct {
	const char *name;
	float clamp;
	bool prior;
	int paths;
	uint32_t control; // control.x: paths and quarters
	int image;        // the prior from an image (mc_gipixel_young_prior_image) instead of the light volume: 1 the texel's
	                  // converged light, 2 its mean over the block face, 3 over quarter-block squares of the face
} YoungConfig;
static const YoungConfig ycConfigs[] = {
	{"none", 0, false, 0, 1, 0},  {"filter", 1, false, 0, 1, 0}, {"A", 0, true, 0, 1, 0},       {"B", 0, false, 3, 1, 0},
	{"A+B", 0, true, 3, 1, 0},    {"A+B+filter", 1, true, 3, 1, 0}, {"u125", 0, false, 0, 1 | (1u << 8), 0}, {"B1", 0, false, 1, 1, 0},
	{"filter+A", 1, true, 0, 1, 0}, {"filter+B", 1, false, 3, 1, 0},
	{"Atexel", 0, true, 0, 1, 1}, {"Aface", 0, true, 0, 1, 2}, {"Aquarter", 0, true, 0, 1, 3},
	{"Aquarter+B", 0, true, 3, 1, 3}, {"Aquarter+filter", 1, true, 0, 1, 3}, {"Aquarter+B+filter", 1, true, 3, 1, 3},
};
enum { YC_CONFIGS = sizeof(ycConfigs) / sizeof(ycConfigs[0]) };
typedef struct {
	double specks[YC_FRAMES], rms[YC_FRAMES], sum[YC_FRAMES], seen[YC_FRAMES], flicker[YC_FRAMES];
	double paths[YC_HELD], valid[YC_HELD];
	double heldSum, heldSeen; // frames 193..256 (restart)
	double settledDev[YC_FRAMES], settledFloor; // (restart) mean |frame - the run's own settled image (the mean of frames 193
	                              // to 256)| over its mean, as the game's shots measure a restart against settled shots of the
	                              // same view; the floor: the same for the frames 193 to 256 themselves
	float times[4][YC_FRAMES][YC_MAX_RUNS]; // trace, filter, light volume, all
	int runs;
} YcFigures;
// One frame of view gd at frame number f, the last frame drawn from view `from` (gd itself for a held view).
static void ycHeld(GiPixel *s, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, const DetailGuides *gd,
                   const DetailGuides *from, int f) {
	const int k = f % DETAIL_PHASES, before = (k + DETAIL_PHASES - 1) % DETAIL_PHASES;
	const size_t pixels = (size_t)gd->w * gd->h;
	simd_float4x4 view = detailView(gd->scene->yaw, gd->scene->pitch), was = detailView(from->scene->yaw, from->scene->pitch);
	detailCamera(p, gd->scene, gd->projection[k], view, simd_mul(from->projection[before], was));
	detailUpload(s, e, depth, scene, gd->material + k * pixels * 4, gd->z + k * pixels);
}
// B's record of the frame (ptgi_pixel.metal youngTally): paths traced and valid texels (and of them young ones, if asked).
static void ycTallyYoung(GiPixel *s, Enc *e, double *paths, double *valid, double *young) {
	*paths = *valid = 0;
	if (young) *young = 0;
	if (!s->youngSchedule || !s->youngTally) return;
	const int w = s->w, h = s->h, pitch = (w + 255) & ~255;
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:(NSUInteger)pitch * h options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromTexture:s->youngTally sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
	          toBuffer:b destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:(NSUInteger)pitch * h];
	[c endEncoding];
	finish(e);
	const uint8_t *v = b.contents;
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			const uint8_t t = v[y * pitch + x];
			if (!(t & 64)) continue;
			*valid += 1;
			*paths += t & 63;
			if (young && (t & 128)) *young += 1;
		}
	[b release];
}
static void ycTally(GiPixel *s, Enc *e, double *paths, double *valid) {
	ycTallyYoung(s, e, paths, valid, NULL);
}
// The young paths after a dynamic-resolution resize (mcgiyoung.h GI_YOUNG_QUIET), in the lamp-lit room with B1 (young paths
// without the skip, one path a texel): the frames from the resize to the 4th after it trace the plain paths although their
// histories are young, and a reset of the history (a teleport, a change of options) still doubles the young texels' paths
// on its frame and the 3 after it. The resize is the one Hold frame rate makes (allocation flags 3, the same allocation,
// the render size cut to 3/4: a large change, taken at once), with the live size the game would then pass.
static bool ycResizeCheck(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	const int w = (int)depth.width, h = (int)depth.height, n = (int)gp->info[0];
	const int fullW = s->w, fullH = s->h;
	const DetailScene *sc = detailScenes + 0;
	youngPublish(g, cells, gp, sc);
	DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
	mc_gipixel_young_clamp(s, 0);
	mc_gipixel_young_prior(s, 0, 0);
	mc_gipixel_young_prior_image(s, nil);
	mc_gipixel_young_paths(s, 1);
	GiPixelParams q = p;
	q.control = (simd_uint4){1, 2, 610000, 1};
	bool ok = true;
	int f = 0;
	for (int m = 0; m < 40; m++, f++) @autoreleasepool {
		q.control.z++;
		detailHeld(s, e, scene, depth, &q, &gd, f);
		check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "young resize warm-up");
		q.control.w = 0;
		finish(e);
	}
	const int rw = w * 3 / 4, rh = h * 3 / 4;
	const uint64_t grid = mc_gipixel_begin_scaled(s, e, w, h, rw, rh, 1, 2, 3);
	finish(e);
	check(grid && (int)(grid >> 32) == (rw + 1) / 2 && s->w != fullW, "young resize: the dynamic grid reallocates");
	q.screen.x = rw;
	q.screen.y = rh;
	for (int phase = 0; phase < 2; phase++) {
		if (phase) q.control.w = 1; // (the reset, on the grid the resize left)
		printf("YC resize %-6s paths a valid texel (young share):", phase ? "reset" : "resize");
		for (int m = 0; m < 8; m++, f++) @autoreleasepool {
			q.control.z++;
			detailHeld(s, e, scene, depth, &q, &gd, f);
			check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "young resize resolve");
			q.control.w = 0;
			double paths, valid, young;
			ycTallyYoung(s, e, &paths, &valid, &young);
			const bool scheduled = s->youngSchedule != 0;
			const double perTexel = valid > 0 ? paths / valid : 1;
			printf(" %d:%s%.3f (%.2f)", m, scheduled ? "" : "unscheduled ", perTexel, valid > 0 ? young / valid : 0);
			if (!phase && m <= 4 && (perTexel != 1 || (m >= 1 && (!scheduled || valid <= 0)))) {
				printf("\nFAIL frame %d after a resize traces %.3f paths a texel, not the plain 1", m, perTexel);
				ok = false;
			}
			// GI_YC_BUDGET (mcopt.shade.ptgi.test.youngPaths.budget): its counts are two frames old, so the reset's frame and
			// the next still double every texel; on the third, the history still young everywhere, the added paths stay within the budget (three times it: whole
			// 8x8 tiles are granted, so a tile's settled texels count too) and above none.
			const float budget = s->youngBudget;
			if (phase && m <= (budget > 0 ? 1 : 3) && (!scheduled || valid <= 0 || perTexel < 1.95)) {
				printf("\nFAIL frame %d after a reset traces %.3f paths a texel, not about 2", m, perTexel);
				ok = false;
			}
			if (phase && budget > 0 && m == 3 && (perTexel > 1 + 3 * budget || perTexel <= 1)) {
				printf("\nFAIL frame %d after a reset traces %.3f paths a texel with a budget of %.0f%%", m, perTexel, 100 * budget);
				ok = false;
			}
		}
		printf("\n");
	}
	// Back to the run's own grid (a fixed size, which reallocates).
	check(mc_gipixel_begin_scaled(s, e, w, h, w, h, 1, 2, 0) != 0 && s->w == fullW && s->h == fullH, "young resize: the grid restored");
	finish(e);
	mc_gipixel_young_paths(s, 0);
	detailGuidesFree(&gd);
	printf("%s young paths: none added in the 4 frames after a resize, doubled after a reset%s\n", ok ? "PASS" : "FAIL",
	       s->youngBudget > 0 ? ", then within the budget" : "");
	fflush(stdout);
	return ok;
}
static void ycMeasure(YcFigures *t, int f, const float *frame, const float *previous, const float *reference, const uint8_t *mask,
                      const DetailGuides *gd, double floorLevel) {
	const int w = gd->tw, h = gd->th;
	const size_t texels = (size_t)w * h;
	float *L = detailLuma(frame, texels), *P = previous ? detailLuma(previous, texels) : NULL;
	double sum = 0, seen = 0, square = 0, change = 0, count = 0, specks = 0;
	for (size_t i = 0; i < texels; i++) {
		if (!mask[i]) continue;
		sum += L[i];
		seen += reference[i];
		square += (L[i] - reference[i]) * (double)(L[i] - reference[i]);
		if (P) change += (L[i] - P[i]) * (double)(L[i] - P[i]);
		count++;
	}
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			const int i = x + y * w;
			if (!mask[i] || L[i] <= 2 * fmax(reference[i], floorLevel)) continue;
			bool peak = true;
			for (int dy = -3; dy <= 3 && peak; dy++)
				for (int dx = -3; dx <= 3 && peak; dx++) {
					const int u = x + dx, v = y + dy;
					if ((dx || dy) && u >= 0 && v >= 0 && u < w && v < h && mask[u + v * w] && L[u + v * w] > L[i]) peak = false;
				}
			specks += peak;
		}
	const double level = seen / fmax(count, 1);
	t->specks[f] += specks * 480. * 300 / texels;
	t->rms[f] += sqrt(square / fmax(count, 1)) / fmax(level, 1e-30);
	t->sum[f] += sum;
	t->seen[f] += seen;
	if (P) t->flicker[f] += sqrt(change / fmax(count, 1)) / fmax(level, 1e-30);
	free(L);
	free(P);
}
static float ycMedian(const float *v, int n) {
	float c[YC_MAX_RUNS];
	memcpy(c, v, (size_t)n * sizeof(float));
	for (int i = 1; i < n; i++)
		for (int j = i; j > 0 && c[j] < c[j - 1]; j--) { float x = c[j]; c[j] = c[j - 1]; c[j - 1] = x; }
	return n ? (n & 1 ? c[n / 2] : .5f * (c[n / 2 - 1] + c[n / 2])) : 0;
}
static double ycTime(const YcFigures *t, int stage, int from, int to) { // frames from..to (1-based), mean of the medians
	double sum = 0;
	for (int f = from - 1; f < to; f++) sum += ycMedian(t->times[stage][f], t->runs);
	return sum / (to - from + 1);
}
static double ycPaths(const YcFigures *t, int from, int to, double nominal) {
	double paths = 0, valid = 0;
	for (int f = from - 1; f < to; f++) { paths += t->paths[f]; valid += t->valid[f]; }
	return valid > 0 ? paths / valid : nominal;
}
static void ycPrint(const char *scene, const char *event, const YoungConfig *c, const YcFigures *t, bool held) {
	static const int shown[] = {1, 2, 3, 4, 6, 8, 12, 16, 24, 32};
	const int n = t->runs;
	double specks = 0, rms8 = 0, rms32 = 0, flick8 = 0, flick32 = 0, worst = 0, late = 0;
	for (int f = 0; f < YC_FRAMES; f++) {
		specks += t->specks[f] / n;
		if (f < 8) rms8 += t->rms[f] / n / 8;
		rms32 += t->rms[f] / n / YC_FRAMES;
		if (f >= 1 && f < 8) flick8 += t->flicker[f] / n / 7;
		if (f >= 8) flick32 += t->flicker[f] / n / (YC_FRAMES - 8);
		const double bias = t->sum[f] / fmax(t->seen[f], 1e-30) - 1;
		if (fabs(bias) > fabs(worst)) worst = bias;
		if (f >= 23) late += bias / 9;
	}
	const double nominal = (double)(c->control & 15u) + ((c->control >> 8) & 3u) * .25;
	printf("YC %-6s %-7s %-10s specks(1-32) %6.1f rms(1-8) %.3f rms(1-32) %.3f bias worst %+.2f%% (24-32 %+.2f%%) flicker(2-8) %.3f (9-32) %.3f"
	       " | ms trace %.3f/%.3f filter %.3f/%.3f volume %.3f/%.3f all %.3f/%.3f (frames 1-4/5-32) | paths %.2f/%.2f",
	       scene, event, c->name, specks, rms8, rms32, 100 * worst, 100 * late, flick8, flick32, ycTime(t, 0, 1, 4), ycTime(t, 0, 5, 32),
	       ycTime(t, 1, 1, 4), ycTime(t, 1, 5, 32), ycTime(t, 2, 1, 4), ycTime(t, 2, 5, 32), ycTime(t, 3, 1, 4), ycTime(t, 3, 5, 32),
	       ycPaths(t, 1, 4, nominal), ycPaths(t, 5, 32, nominal));
	if (held)
		printf(" | held: mean(193-256) %+.2f%% paths(1-256) %.3f (193-256) %.3f", 100 * (t->heldSum / fmax(t->heldSeen, 1e-30) - 1),
		       ycPaths(t, 1, YC_HELD, nominal), ycPaths(t, 193, YC_HELD, nominal));
	printf("\n");
	printf("YC %-6s %-7s %-10s frame:", scene, event, c->name);
	for (int k = 0; k < 10; k++) printf(" %d", shown[k]);
	printf(" | specks");
	for (int k = 0; k < 10; k++) printf(" %.1f", t->specks[shown[k] - 1] / n);
	printf(" | rms");
	for (int k = 0; k < 10; k++) printf(" %.3f", t->rms[shown[k] - 1] / n);
	printf(" | mean");
	for (int k = 0; k < 10; k++) printf(" %.4f", t->sum[shown[k] - 1] / fmax(t->seen[shown[k] - 1], 1e-30));
	printf(" | flicker");
	for (int k = 1; k < 10; k++) printf(" %.3f", t->flicker[shown[k] - 1] / n);
	printf(" | all ms");
	for (int k = 0; k < 10; k++) printf(" %.2f", ycMedian(t->times[3][shown[k] - 1], n));
	printf("\n");
	if (held) {
		printf("YC %-6s %-7s %-10s from settled:", scene, event, c->name);
		for (int k = 0; k < 10; k++) printf(" %d:%.4f", shown[k], t->settledDev[shown[k] - 1] / n);
		printf(" | settled frames %.4f\n", t->settledFloor / n);
	}
	fflush(stdout);
}
// The converged light a texel receives, per unit albedo (raw eight-path frames over the jitter, divided by the albedo the
// trace filtered with), as rgb.
static float *ycIncident(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, const DetailGuides *gd,
                         int frames, uint32_t seed) {
	const size_t texels = (size_t)gd->tw * gd->th;
	double *sum = calloc(texels * 3, sizeof(double)), *count = calloc(texels, sizeof(double));
	p.settings = (simd_float4){1, 1, 0, 3};
	p.control = (simd_uint4){8, 2, seed, 1};
	float *albedo = NULL;
	for (int f = 0; f < frames; f++) @autoreleasepool {
		p.control.z++;
		detailHeld(s, e, scene, depth, &p, gd, f);
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "young compare incident light");
		p.control.w = 0;
		float *raw = pixels(e, s->raw);
		if (!albedo) albedo = pixels(e, s->diffuse);
		for (size_t i = 0; i < texels; i++)
			if (raw[4 * i + 3] >= .5f) {
				for (int c = 0; c < 3; c++) sum[3 * i + c] += raw[4 * i + c] / fmax(albedo[4 * i + c], 1. / 16384);
				count[i]++;
			}
		free(raw);
	}
	float *mean = calloc(texels * 4, sizeof(float));
	for (size_t i = 0; i < texels; i++)
		for (int c = 0; c < 3 && count[i]; c++) mean[4 * i + c] = (float)(sum[3 * i + c] / count[i]);
	free(sum); free(count); free(albedo);
	return mean;
}
typedef struct {
	int64_t bin;
	uint32_t texel;
} YcBinned;
static int ycCompareBins(const void *a, const void *b) {
	const YcBinned *x = a, *y = b;
	return x->bin < y->bin ? -1 : x->bin > y->bin ? 1 : (x->texel > y->texel) - (x->texel < y->texel);
}
// The prior image of config `image` for the interior texels (others none): the converged light per texel, or its mean over
// squares of side `1 / (image == 3 ? 4 : 1)` blocks of the texel's block face (the surface point from phase 0's depth).
static id<MTLTexture> ycPriorImage(GiPixel *s, Enc *e, const DetailGuides *gd, const float *incident, int image) {
	const int tw = gd->tw, th = gd->th, w = gd->w, h = gd->h;
	const size_t texels = (size_t)tw * th;
	const double cells = image == 3 ? 4 : 1;
	int64_t *bin = malloc(texels * sizeof(int64_t));
	simd_float4x4 inverse = simd_inverse(simd_mul(gd->base, detailView(gd->scene->yaw, gd->scene->pitch)));
	for (int ty = 0; ty < th; ty++)
		for (int tx = 0; tx < tw; tx++) {
			const int i = tx + ty * tw, x = 2 * tx + 1, y = 2 * ty + 1;
			bin[i] = -1;
			if (!gd->interior[i]) continue;
			if (image == 1) { bin[i] = i; continue; }
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (x + .5f) / w - 1, 2 * (y + .5f) / h - 1, gd->z[x + y * w], 1});
			simd_double3 at = {q.x / q.w + gd->scene->camera.x, q.y / q.w + gd->scene->camera.y, q.z / q.w + gd->scene->camera.z};
			const int face = (int)((gd->key[i] - 1) & 7), axis = face / 2, a0 = axis == 0 ? 1 : 0, a1 = axis == 2 ? 1 : 2;
			const int64_t u = (int64_t)floor(at[a0] * cells) & 1023, v = (int64_t)floor(at[a1] * cells) & 1023;
			bin[i] = ((int64_t)gd->key[i] << 20) | (u << 10) | v;
		}
	// Each bin's mean, over its texels sorted together.
	YcBinned *order = malloc(texels * sizeof(YcBinned));
	size_t listed = 0;
	for (size_t i = 0; i < texels; i++)
		if (bin[i] >= 0) order[listed++] = (YcBinned){bin[i], (uint32_t)i};
	qsort(order, listed, sizeof(YcBinned), ycCompareBins);
	_Float16 *data = calloc(texels * 4, sizeof(_Float16));
	for (size_t a = 0, b; a < listed; a = b) {
		double sum[3] = {0, 0, 0};
		for (b = a; b < listed && order[b].bin == order[a].bin; b++)
			for (int c = 0; c < 3; c++) sum[c] += incident[4 * order[b].texel + c];
		for (size_t k = a; k < b; k++) {
			for (int c = 0; c < 3; c++) data[4 * order[k].texel + c] = (_Float16)(sum[c] / (double)(b - a));
			data[4 * order[k].texel + 3] = 1;
		}
	}
	free(order); free(bin);
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:tw height:th mipmapped:NO];
	d.usage = MTLTextureUsageShaderRead;
	d.storageMode = MTLStorageModePrivate;
	id<MTLTexture> t = [e->ctx->device newTextureWithDescriptor:d];
	filterUpload(e, t, data, 8);
	finish(e);
	free(data);
	return t;
}
static void youngCompare(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	const int w = (int)depth.width, h = (int)depth.height, n = (int)gp->info[0];
	const size_t texels = (size_t)s->w * s->h;
	const int runs = getenv("GI_YOUNG_RUNS") ? atoi(getenv("GI_YOUNG_RUNS")) : 4;
	const int referenceFrames = getenv("GI_YOUNG_REFERENCE") ? atoi(getenv("GI_YOUNG_REFERENCE")) : 128;
	const uint32_t both = getenv("GI_YOUNG_BOTH") ? (uint32_t)strtoul(getenv("GI_YOUNG_BOTH"), NULL, 0) : 0;
	const float priorFrames = getenv("GI_YC_PRIOR") ? (float)atof(getenv("GI_YC_PRIOR")) : 4;
	const int warmFrames = getenv("GI_YC_WARM") ? atoi(getenv("GI_YC_WARM")) : 7;
	const char *only = getenv("GI_YOUNG_SCENES"), *cases = getenv("GI_YC_CASES") ? getenv("GI_YC_CASES") : "restart,cold,band,stale";
	const char *configList = getenv("GI_YC_CONFIGS") ? getenv("GI_YC_CONFIGS") : "none,filter,A,B,A+B,A+B+filter,u125";
	check(runs >= 1 && runs <= YC_MAX_RUNS && w == 2 * s->w && h == 2 * s->h && referenceFrames % DETAIL_PHASES == 0, "GI_YOUNG_COMPARE sizes");
	int chosen[YC_CONFIGS], configs = 0;
	{
		char list[256];
		snprintf(list, sizeof list, "%s", configList);
		for (char *word = strtok(list, ", "); word; word = strtok(NULL, ", "))
			for (int c = 0; c < YC_CONFIGS; c++)
				if (!strcmp(word, ycConfigs[c].name) && configs < YC_CONFIGS) chosen[configs++] = c;
	}
	check(configs > 0 && chosen[0] == 0, "GI_YC_CONFIGS starts with none");
	giTrialsWithheld = 255u << 24;
	p.grid.w = n;
	p.settings = (simd_float4){1, 1, 2, 3};
	bool failed = false;
	printf("YC grid=%dx%d runs=%d prior=%g frames (fade %d) warm-up=%d, turn %.2f rad, reference=2x%dx8 paths, every config's control |= 0x%x\n",
	       s->w, s->h, runs, priorFrames, 16, warmFrames, YC_TURN, referenceFrames, both);
	// One timed frame starts the timing's clock calibration.
	mc_gi_timing_enable(1);
	const DetailScene *list[4] = {detailScenes + 0, detailScenes + 2, &youngWindow, &youngGlow};
	static const char *events[4] = {"restart", "cold", "band", "stale"};
	for (int k = 0; k < 4; k++) {
		const DetailScene *sc = list[k];
		if (only && !strstr(only, sc->name)) continue;
		youngPublish(g, cells, gp, sc);
		DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
		DetailScene turned = *sc;
		turned.yaw += YC_TURN;
		DetailGuides gt = detailGuides(s, w, h, cells, n, &turned);
		float *a = detailReference(s, g, e, scene, depth, p, &gd, referenceFrames, 720000);
		float *b = detailReference(s, g, e, scene, depth, p, &gd, referenceFrames, 820000);
		float *reference = malloc(texels * sizeof(float));
		double level = 0;
		for (size_t i = 0; i < texels; i++) {
			reference[i] = .5f * (a[i] + b[i]);
			if (gd.interior[i]) level += reference[i] / gd.count;
		}
		// The band: interior texels of the view whose surface the turned view did not see (projected outside it).
		uint8_t *band = calloc(texels, 1);
		unsigned bandTexels = 0;
		{
			simd_float4x4 view = detailView(sc->yaw, sc->pitch), was = detailView(turned.yaw, turned.pitch);
			simd_float4x4 inverse = simd_inverse(simd_mul(gd.base, view)), before = simd_mul(gt.base, was);
			for (int ty = 0; ty < s->h; ty++)
				for (int tx = 0; tx < s->w; tx++) {
					const int i = tx + ty * s->w, x = 2 * tx + 1, y = 2 * ty + 1;
					if (!gd.interior[i]) continue;
					const float z = gd.z[x + y * w]; // (phase 0's raster: the unjittered surface is within a texel of it)
					simd_float4 q = simd_mul(inverse, (simd_float4){2 * (x + .5f) / w - 1, 2 * (y + .5f) / h - 1, z, 1});
					q /= q.w;
					simd_float4 o = simd_mul(before, q);
					const bool outside = o.w <= 0 || fabsf(o.x / o.w) > 1 || fabsf(o.y / o.w) > 1;
					bandTexels += band[i] = outside;
				}
		}
		printf("YC %-6s interior texels %u, level %.6f, band texels %u\n", sc->name, gd.count, level, bandTexels);
		// The prior images the chosen configs read (the old state's light in the stale case: a cache that missed the change).
		id<MTLTexture> images[4] = {nil, nil, nil, nil};
		{
			bool wanted = false;
			for (int ci = 0; ci < configs; ci++) wanted |= ycConfigs[chosen[ci]].image != 0;
			if (wanted) {
				float *incident = ycIncident(s, g, e, scene, depth, p, &gd, referenceFrames, 740000);
				for (int ci = 0; ci < configs; ci++) {
					const int image = ycConfigs[chosen[ci]].image;
					if (image && !images[image]) images[image] = ycPriorImage(s, e, &gd, incident, image);
				}
				free(incident);
			}
		}
		if (getenv("GI_YC_PNG")) youngPicture(getenv("GI_YC_PNG"), sc->name, "reference", 0, NULL, reference, &gd, level);
		for (int ev = 0; ev < 4; ev++) {
			if (!strstr(cases, events[ev])) continue;
			const bool stale = ev == 3, isBand = ev == 2, held = ev == 0;
			if (stale && (sc->kind == 2 || sc->kind == 4)) continue; // (the porch and the glow room have no stale case)
			// The stale case: the new state's guides and reference.
			DetailGuides gn = gd;
			float *referenceNew = reference;
			double levelNew = level;
			bool ownGuides = false;
			if (stale) {
				if (sc->kind == 3) {
					youngWindowCells(cells, n);
					detailFill(cells, n, 12, 12, 11, 11, 9, 9, .55f, .55f, .55f); // the open block closed (the slit stays)
					GiParams params = *gp;
					for (int c = 0; c < 4; c++) { params.dir[c] = sc->lightDir[c]; params.sun[c] = sc->sun[c]; params.sky[c] = sc->sky[c]; }
					publish(g, cells, &params);
					gn = detailGuides(s, w, h, cells, n, sc);
					ownGuides = true;
				} else detailPublish(g, cells, gp, sc, false); // the room's second torch removed
				float *an = detailReference(s, g, e, scene, depth, p, &gn, referenceFrames, 730000);
				float *bn = detailReference(s, g, e, scene, depth, p, &gn, referenceFrames, 830000);
				referenceNew = malloc(texels * sizeof(float));
				levelNew = 0;
				for (size_t i = 0; i < texels; i++) {
					referenceNew[i] = .5f * (an[i] + bn[i]);
					if (gn.interior[i]) levelNew += referenceNew[i] / gn.count;
				}
				free(an); free(bn);
				printf("YC %-6s stale: new state's level %.6f (%+.1f%%)\n", sc->name, levelNew, 100 * (levelNew / level - 1));
				youngPublish(g, cells, gp, sc); // back to the old state for the warm-up
			}
			const DetailGuides *measured = stale ? &gn : &gd;
			const uint8_t *mask = isBand ? band : measured->interior;
			YcFigures *fig = calloc(YC_CONFIGS, sizeof *fig);
			// The configs take turns within each run, so that the GPU's other work and clocks weigh on them alike.
			for (int run = 0; run < runs; run++)
				for (int ci = 0; ci < configs; ci++) {
					const YoungConfig *cfg = ycConfigs + chosen[ci];
					YcFigures *t = fig + ci;
					t->runs = runs;
					{
					mc_gipixel_young_clamp(s, cfg->clamp);
					mc_gipixel_young_prior(s, cfg->prior ? priorFrames : 0, warmFrames);
					mc_gipixel_young_paths(s, cfg->paths);
					mc_gipixel_young_budget(s, getenv("GI_YC_BUDGET") ? (float)atof(getenv("GI_YC_BUDGET")) / 100 : 0); // youngPaths.budget, percent
					mc_gipixel_young_prior_image(s, cfg->image ? images[cfg->image] : nil);
					giTranslucentRelease(s); // (every run starts with no light volume)
					if (stale) youngPublish(g, cells, gp, sc);
					GiPixelParams q = p;
					q.control = (simd_uint4){cfg->control | both, 2, 540000u + 1009u * (uint32_t)run + 131u * (uint32_t)k + 7u * (uint32_t)ev, 1};
					const DetailGuides *before = isBand ? &gt : &gd;
					int f = 0;
					for (int warm = 0; warm < YC_WARM; warm++, f++) @autoreleasepool {
						q.control.z++;
						ycHeld(s, e, scene, depth, &q, before, before, f);
						check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "young compare warm-up");
						q.control.w = 0;
						finish(e);
					}
					// The event.
					if (stale) {
						if (sc->kind == 3) {
							youngWindowCells(cells, n);
							detailFill(cells, n, 12, 12, 11, 11, 9, 9, .55f, .55f, .55f);
							GiParams params = *gp;
							for (int c = 0; c < 4; c++) { params.dir[c] = sc->lightDir[c]; params.sun[c] = sc->sun[c]; params.sky[c] = sc->sky[c]; }
							publish(g, cells, &params);
						} else detailPublish(g, cells, gp, sc, false);
					}
					if (ev != 2) q.control.w = 1;
					if (ev == 1) giTranslucentRelease(s);
					float *previous = NULL;
					const int frames = held ? YC_HELD : YC_FRAMES;
					float *kept = held ? malloc((size_t)(YC_FRAMES + YC_HELD - 192) * texels * sizeof(float)) : NULL;
					for (int m = 0; m < frames; m++, f++) @autoreleasepool {
						q.control.z++;
						ycHeld(s, e, scene, depth, &q, measured, m == 0 ? before : measured, f);
						mc_gi_timing_enable(0);
						mc_gi_timing_enable(1);
						check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "young compare resolve");
						q.control.w = 0;
						const bool look = m < YC_FRAMES || m >= 192;
						float *frame = look ? pixels(e, s->output) : NULL;
						if (!look) finish(e);
						float v[GI_TIMING_VALUES];
						if (m < YC_FRAMES && readTimes(v) > 0) {
							t->times[0][m][run] = v[GI_TIMING_TRACE];
							t->times[1][m][run] = v[GI_TIMING_DENOISE];
							t->times[2][m][run] = v[GI_TIMING_TRANSLUCENT];
							t->times[3][m][run] = v[GI_TIMING_TOTAL];
						}
						double paths, valid;
						ycTally(s, e, &paths, &valid);
						t->paths[m] += paths;
						t->valid[m] += valid;
						if (getenv("GI_YC_PNG") && run == 0 && (m == 0 || m == 3 || m == 15) && frame) {
							char side[64];
							snprintf(side, sizeof side, "%s-%s", events[ev], cfg->name);
							youngPicture(getenv("GI_YC_PNG"), sc->name, side, m + 1, frame, NULL, measured, stale ? levelNew : level);
						}
						if (m < YC_FRAMES) ycMeasure(t, m, frame, previous, stale ? referenceNew : reference, mask, measured, GI_FLICKER_FLOOR * (stale ? levelNew : level));
						if (m >= 192 && frame) {
							float *L = detailLuma(frame, texels);
							for (size_t i = 0; i < texels; i++)
								if (mask[i]) { t->heldSum += L[i]; t->heldSeen += reference[i]; }
							free(L);
						}
						if (kept && frame && (m < YC_FRAMES || m >= 192)) {
							float *L = detailLuma(frame, texels);
							memcpy(kept + (size_t)(m < YC_FRAMES ? m : YC_FRAMES + m - 192) * texels, L, texels * sizeof(float));
							free(L);
						}
						free(previous);
						previous = m < YC_FRAMES - 1 ? frame : NULL;
						if (!previous) free(frame);
					}
					free(previous);
					if (kept) {
						const int late = YC_HELD - 192;
						double *settled = calloc(texels, sizeof(double)), level = 0;
						for (int k = 0; k < late; k++)
							for (size_t i = 0; i < texels; i++) settled[i] += kept[(size_t)(YC_FRAMES + k) * texels + i] / late;
						for (size_t i = 0; i < texels; i++)
							if (mask[i]) level += settled[i];
						for (int k = 0; k < YC_FRAMES + late; k++) {
							double off = 0;
							for (size_t i = 0; i < texels; i++)
								if (mask[i]) off += fabs(kept[(size_t)k * texels + i] - settled[i]);
							if (k < YC_FRAMES) t->settledDev[k] += off / fmax(level, 1e-30);
							else t->settledFloor += off / fmax(level, 1e-30) / late;
						}
						free(settled);
						free(kept);
					}
				}
				}
			for (int ci = 0; ci < configs; ci++) ycPrint(sc->name, events[ev], ycConfigs + chosen[ci], fig + ci, held);
			// The settled mean, the prior's late frames and the stale light against nothing.
			for (int ci = 1; ci < configs; ci++) {
				const YoungConfig *cfg = ycConfigs + chosen[ci];
				const YcFigures *t = fig + ci, *none = fig;
				printf("YC %-6s %-7s %-10s over none: mean", sc->name, events[ev], cfg->name);
				int lastOver = 0;
				for (int f = 0; f < YC_FRAMES; f++) {
					const double shift = t->sum[f] / fmax(none->sum[f], 1e-30) - 1;
					if (f < 16 || f % 4 == 3) printf(" %+.2f%%", 100 * shift);
					if (fabs(shift) > .01) lastOver = f + 1;
				}
				printf(" | last frame more than 1%% from none: %d", lastOver);
				if (held) {
					const double settled = (t->heldSum / fmax(none->heldSum, 1e-30)) - 1;
					printf(" | settled mean %+.3f%%", 100 * settled);
					if (getenv("GI_YC_ASSERT") && strcmp(cfg->name, "u125") && strcmp(cfg->name, "filter") && fabs(settled) > .01) {
						printf("\nFAIL %s moves the settled mean of %s by %+.2f%%", cfg->name, sc->name, 100 * settled);
						failed = true;
					}
					if (cfg->prior && !cfg->paths && !cfg->clamp) {
						// From frame 16 the prior's weight is nothing: the frames are the switch off's up to the rounding of
						// the temporal kernel's own build (fast math contracts it differently with the prior compiled in).
						double late = 0;
						for (int f = 15; f < YC_FRAMES; f++) late = fmax(late, fabs(t->sum[f] / fmax(none->sum[f], 1e-30) - 1));
						printf(" | frames 16-32 from none at most %.1e", late);
						if (getenv("GI_YC_ASSERT") && late > 2e-4) {
							printf("\nFAIL the prior changes frames of %s from frame 16 on", sc->name);
							failed = true;
						}
					}
				}
				if (stale && getenv("GI_YC_ASSERT") && cfg->prior && !cfg->paths && !cfg->clamp && lastOver > 16) {
					printf("\nFAIL the prior's stale light in %s lasts to frame %d", sc->name, lastOver);
					failed = true;
				}
				printf("\n");
			}
			fflush(stdout);
			free(fig);
			if (stale) {
				free(referenceNew);
				if (ownGuides) detailGuidesFree(&gn);
				youngPublish(g, cells, gp, sc);
			}
		}
		mc_gipixel_young_prior_image(s, nil);
		for (int i = 0; i < 4; i++) [images[i] release];
		free(band); free(reference); free(a); free(b);
		detailGuidesFree(&gd);
		detailGuidesFree(&gt);
	}
	mc_gi_timing_enable(0);
	if (getenv("GI_YC_ASSERT") || strstr(cases, "resize")) failed |= !ycResizeCheck(s, g, e, scene, depth, p, cells, gp);
	mc_gipixel_young_clamp(s, 0);
	mc_gipixel_young_prior(s, 0, 0);
	mc_gipixel_young_paths(s, 0);
	giTrialsWithheld = 0;
	printf("%s young history comparison%s\n", failed ? "FAIL" : "PASS", getenv("GI_YC_ASSERT") ? "" : " (figures only: GI_YC_ASSERT=1 checks them)");
	check(!failed, "the young history remedies keep the settled mean, the prior leaves frames 16 on and stale light goes");
}
// GI_YOUNG_COMPARE=1 GI_YC_COST=1: the GPU time of each config by the history's age, at the game's 480x300 trace grid
// (`check <shaders> 960 compute 2`, GI_HEIGHT=600), in the porch (or the first of GI_YOUNG_SCENES). Cycles of a history
// restart and 32 frames, the configs taking turns in an order that reverses every cycle (ABBA), the median of the cycles
// at each age; then held views of YC_COST_HELD frames, the last 32 timed, likewise in turns. Lines to read, not a check,
// and only as good as the GPU is idle.   GI_YC_COST_CYCLES=24   GI_YC_COST_HELDS=4
enum { YC_COST_HELD = 192, YC_COST_MAX = 64 };
static int ycCompareFloat(const void *a, const void *b) {
	const float x = *(const float *)a, y = *(const float *)b;
	return (x > y) - (x < y);
}
static void youngCompareCost(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	const int w = (int)depth.width, h = (int)depth.height, n = (int)gp->info[0];
	const int cycles = getenv("GI_YC_COST_CYCLES") ? atoi(getenv("GI_YC_COST_CYCLES")) : 24;
	const int helds = getenv("GI_YC_COST_HELDS") ? atoi(getenv("GI_YC_COST_HELDS")) : 4;
	const float priorFrames = getenv("GI_YC_PRIOR") ? (float)atof(getenv("GI_YC_PRIOR")) : 4;
	const int warmFrames = getenv("GI_YC_WARM") ? atoi(getenv("GI_YC_WARM")) : 7;
	const char *configList = getenv("GI_YC_CONFIGS") ? getenv("GI_YC_CONFIGS") : "none,filter,A,B,A+B,A+B+filter,u125";
	check(w == 2 * s->w && h == 2 * s->h && cycles >= 2 && cycles <= YC_COST_MAX && helds >= 1 && helds <= YC_COST_MAX, "GI_YC_COST sizes");
	int chosen[YC_CONFIGS], configs = 0;
	{
		char list[256];
		snprintf(list, sizeof list, "%s", configList);
		for (char *word = strtok(list, ", "); word; word = strtok(NULL, ", "))
			for (int c = 0; c < YC_CONFIGS; c++)
				if (!strcmp(word, ycConfigs[c].name) && !ycConfigs[c].image && configs < YC_CONFIGS) chosen[configs++] = c;
	}
	check(configs > 0, "GI_YC_CONFIGS names a config without a prior image");
	giTrialsWithheld = 255u << 24;
	p.grid.w = n;
	p.settings = (simd_float4){1, 1, 2, 3};
	const char *only = getenv("GI_YOUNG_SCENES");
	const DetailScene *sc = only && strstr(only, "room") ? detailScenes + 0 : only && strstr(only, "window") ? &youngWindow : detailScenes + 2;
	youngPublish(g, cells, gp, sc);
	DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
	float (*t)[4][YC_FRAMES][YC_COST_MAX] = calloc((size_t)configs, sizeof *t);
	float (*held)[4][YC_FRAMES * YC_COST_MAX] = calloc((size_t)configs, sizeof *held);
	double (*paths)[2] = calloc((size_t)configs, sizeof *paths);
	mc_gi_timing_enable(1);
	int f = 0;
	GiPixelParams q = p;
	q.control = (simd_uint4){1, 2, 900000, 1};
	for (int phase = 0; phase < 2; phase++) {
		const int rounds = phase ? helds : cycles;
		for (int round = 0; round < rounds; round++)
			for (int k = 0; k < configs; k++) {
				const int ci = round & 1 ? configs - 1 - k : k;
				const YoungConfig *cfg = ycConfigs + chosen[ci];
				mc_gipixel_young_clamp(s, cfg->clamp);
				mc_gipixel_young_prior(s, cfg->prior ? priorFrames : 0, warmFrames);
				mc_gipixel_young_paths(s, cfg->paths);
					mc_gipixel_young_budget(s, getenv("GI_YC_BUDGET") ? (float)atof(getenv("GI_YC_BUDGET")) / 100 : 0); // youngPaths.budget, percent
				q.control.x = cfg->control;
				q.control.w = 1;
				// (a few untimed frames first, so that a config's first frame after another's is not its pipelines' first)
				const int untimed = phase ? YC_COST_HELD - YC_FRAMES : 4, frames = untimed + YC_FRAMES;
				for (int m = 0; m < frames; m++, f++) @autoreleasepool {
					q.control.z++;
					if (!phase && m == untimed) q.control.w = 1; // the restart the cycle measures
					detailHeld(s, e, scene, depth, &q, &gd, f);
					mc_gi_timing_enable(0);
					mc_gi_timing_enable(1);
					check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "young cost resolve");
					q.control.w = 0;
					finish(e);
					if (m < untimed) continue;
					float v[GI_TIMING_VALUES];
					const int age = m - untimed;
					if (readTimes(v) > 0) {
						const float stages[4] = {v[GI_TIMING_TRACE], v[GI_TIMING_DENOISE], v[GI_TIMING_TRANSLUCENT], v[GI_TIMING_TOTAL]};
						for (int st = 0; st < 4; st++) {
							if (phase) held[ci][st][round * YC_FRAMES + age] = stages[st];
							else t[ci][st][age][round] = stages[st];
						}
					}
					double traced, valid;
					ycTally(s, e, &traced, &valid);
					paths[ci][phase] += valid > 0 ? traced / valid : (double)(cfg->control & 15u) + ((cfg->control >> 8) & 3u) * .25;
				}
			}
	}
	mc_gi_timing_enable(0);
	printf("YC_COST %s trace grid %dx%d, %d restart cycles and %d held views each, medians (ms)\n", sc->name, s->w, s->h, cycles, helds);
	for (int ci = 0; ci < configs; ci++) {
		const YoungConfig *cfg = ycConfigs + chosen[ci];
		double age14[4] = {0}, age532[4] = {0}, settled[4];
		for (int st = 0; st < 4; st++) {
			for (int a = 0; a < YC_FRAMES; a++) {
				float c[YC_COST_MAX];
				memcpy(c, t[ci][st][a], (size_t)cycles * sizeof(float));
				qsort(c, (size_t)cycles, sizeof(float), ycCompareFloat);
				const double m = c[cycles / 2];
				if (a < 4) age14[st] += m / 4;
				else age532[st] += m / (YC_FRAMES - 4);
			}
			qsort(held[ci][st], (size_t)helds * YC_FRAMES, sizeof(float), ycCompareFloat);
			settled[st] = held[ci][st][helds * YC_FRAMES / 2];
		}
		printf("YC_COST %-10s trace %.3f %.3f %.3f | filter %.3f %.3f %.3f | volume %.3f %.3f %.3f | all GI %.3f %.3f %.3f  (frames 1-4, 5-32, held)"
		       " | paths a texel %.3f (cycles) %.3f (held)\n", cfg->name, age14[0], age532[0], settled[0], age14[1], age532[1], settled[1], age14[2],
		       age532[2], settled[2], age14[3], age532[3], settled[3], paths[ci][0] / (cycles * YC_FRAMES), paths[ci][1] / (helds * YC_FRAMES));
	}
	fflush(stdout);
	free(t); free(held); free(paths);
	detailGuidesFree(&gd);
	mc_gipixel_young_clamp(s, 0);
	mc_gipixel_young_prior(s, 0, 0);
	mc_gipixel_young_paths(s, 0);
	giTrialsWithheld = 0;
}
// GI_YOUNG_COMPARE=1 GI_YC_GROW=1: a camera jump as the game answers it. The jump restarts the history on the scene's
// 32-block centre (ShadeChunkGi publishes it first, then the whole scene); the 64-block scene around the same place
// replaces it GI_YC_GROW_AT frames later (30, about a quarter of a second at the game's 118 frames a second), its outer
// sections a copy of the centre's border. Today the larger scene restarts the history a second time (ShadePixelGi: a
// change of the scene's size); kept, the history built on the centre goes on. Per run, the frames' mean |frame - the
// run's own settled image (frames 193 to 256)| over its mean, at frames since the jump, and the settled image of both
// against each other. Run at `check <shaders> 640 compute 2` with GI_HEIGHT=400, as GI_YOUNG_ONLY.
//   GI_YOUNG_SCENES (room,porch,window,glow)   GI_YOUNG_RUNS=4   GI_YC_GROW_AT=30   GI_YOUNG_BOTH=<mask>
//   GI_YC_GROW_ASSERT=1: fails unless keeping the history lowers the mean deviation over frames GROW_AT+1 to 120 by a
//   quarter in every scene, moves the settled mean (frames 193 to 256) by under 0.5%, and if, kept, the frame after the
//   growth moves the mean by 2% or more from the frame before it.
static void ycPublishBig(GiState *g, const GiCell *cells, int big, const GiParams *gp, const DetailScene *sc);
static void ycGrowPublish(GiState *g, const GiCell *small, int n, const GiParams *gp, const DetailScene *sc) {
	const int big = 2 * n, half = n / 2;
	GiCell *cells = malloc((size_t)big * big * big * sizeof(GiCell));
	check(cells != NULL, "grow scene allocation");
	for (int z = 0; z < big; z++)
		for (int y = 0; y < big; y++)
			for (int x = 0; x < big; x++) {
				const int sx = MIN(MAX(x - half, 0), n - 1), sy = MIN(MAX(y - half, 0), n - 1), sz = MIN(MAX(z - half, 0), n - 1);
				cells[giIndex(x, y, z, big)] = small[giIndex(sx, sy, sz, n)];
				if (x - half != sx || y - half != sy || z - half != sz) // (no copied emitters in the margin)
					memset(cells[giIndex(x, y, z, big)].emission, 0, sizeof(cells->emission));
			}
	ycPublishBig(g, cells, big, gp, sc);
	free(cells);
}
// A scene twice the fixture's width around it (origin -n/2 on each axis), published from its cells as sections.
static void ycPublishBig(GiState *g, const GiCell *cells, int big, const GiParams *gp, const DetailScene *sc) {
	const int half = big / 4;
	GiParams params = *gp;
	params.info[0] = (uint32_t)big;
	for (int k = 0; k < 3; k++) params.worldOrigin[k] = -half;
	for (int k = 0; k < 4; k++) { params.dir[k] = sc->lightDir[k]; params.sun[k] = sc->sun[k]; params.sky[k] = sc->sky[k]; }
	GiCell *section = malloc(4096 * sizeof(*section));
	for (int z = 0; z < big; z += 16)
		for (int y = 0; y < big; y += 16)
			for (int x = 0; x < big; x += 16) {
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						memcpy(section + giIndex(0, dy, dz, 16), cells + giIndex(x, y + dy, z + dz, big), 16 * sizeof(*section));
				check(mc_gi_chunk_put_models(g, (x - half) / 16, (y - half) / 16, (z - half) / 16, section, NULL, 0, NULL, 0) > 0, "grow chunk upload");
			}
	free(section);
	check(mc_gi_chunks_submit(g, &params) == 1, "build the grown scene");
	int status = 0;
	for (int i = 0; i < 10000 && status == 0; i++) {
		status = mc_gi_poll_publish(g, 1);
		if (!status) usleep(1000);
	}
	check(status == 1, "grown scene publication");
}
static bool youngGrowDoor(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp);
static void youngGrow(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	enum { GROW_FRAMES = 256, GROW_SHOWN = 16 };
	static const int shown[GROW_SHOWN] = {1, 4, 12, 24, 30, 31, 32, 34, 38, 46, 60, 90, 120, 150, 180, 192};
	const int w = (int)depth.width, h = (int)depth.height, n = (int)gp->info[0];
	const size_t texels = (size_t)s->w * s->h;
	const int runs = getenv("GI_YOUNG_RUNS") ? atoi(getenv("GI_YOUNG_RUNS")) : 4;
	const int growAt = getenv("GI_YC_GROW_AT") ? atoi(getenv("GI_YC_GROW_AT")) : 30;
	const uint32_t both = getenv("GI_YOUNG_BOTH") ? (uint32_t)strtoul(getenv("GI_YOUNG_BOTH"), NULL, 0) : 0;
	const char *only = getenv("GI_YOUNG_SCENES");
	check(runs >= 1 && runs <= YC_MAX_RUNS && w == 2 * s->w && h == 2 * s->h && n == 32 && growAt >= 1 && growAt < 120, "GI_YC_GROW sizes");
	giTrialsWithheld = 255u << 24;
	p.settings = (simd_float4){1, 1, 2, 3};
	bool failed = false;
	printf("YC_GROW grid=%dx%d runs=%d, the 64-block scene replaces the 32-block one at frame %d after the jump's restart, control |= 0x%x\n",
	       s->w, s->h, runs, growAt, both);
	const DetailScene *list[4] = {detailScenes + 0, detailScenes + 2, &youngWindow, &youngGlow};
	for (int k = 0; k < 4; k++) {
		const DetailScene *sc = list[k];
		if (only && !strstr(only, sc->name)) continue;
		double dev[2][GROW_FRAMES] = {{0}}, mean[2][GROW_FRAMES] = {{0}}, settled[2] = {0, 0}, late[2] = {0, 0};
		youngPublish(g, cells, gp, sc);
		DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
		GiCell *small = malloc((size_t)n * n * n * sizeof(GiCell));
		memcpy(small, cells, (size_t)n * n * n * sizeof(GiCell));
		float *settledImage[2] = {calloc(texels, sizeof(float)), calloc(texels, sizeof(float))};
		for (int run = 0; run < runs; run++)
			for (int keep = 0; keep < 2; keep++) {
				youngPublish(g, cells, gp, sc);
				GiPixelParams q = p;
				q.grid.w = n;
				q.control = (simd_uint4){1 | both, 2, 560000u + 1009u * (uint32_t)run + 131u * (uint32_t)k, 1};
				float *kept = malloc((size_t)GROW_FRAMES * texels * sizeof(float));
				int f = 0, side = n;
				for (int warm = 0; warm < 64; warm++, f++) @autoreleasepool {
					q.control.z++;
					ycHeld(s, e, scene, depth, &q, &gd, &gd, f);
					q.grid.w = side;
					check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "grow warm-up");
					q.control.w = 0;
					finish(e);
				}
				q.control.w = 1; // the jump
				for (int m = 0; m < GROW_FRAMES; m++, f++) @autoreleasepool {
					if (m == growAt) {
						ycGrowPublish(g, small, n, gp, sc);
						side = 2 * n;
						if (!keep) q.control.w = 1; // the second restart the game makes today
					}
					q.control.z++;
					ycHeld(s, e, scene, depth, &q, &gd, &gd, f);
					if (side != n) q.grid = (simd_float4){q.grid.x - n / 2, q.grid.y - n / 2, q.grid.z - n / 2, (float)side};
					else q.grid.w = side;
					check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "grow resolve");
					q.control.w = 0;
					float *frame = pixels(e, s->output), *L = detailLuma(frame, texels);
					memcpy(kept + (size_t)m * texels, L, texels * sizeof(float));
					free(L); free(frame);
				}
				double *image = calloc(texels, sizeof(double)), level = 0;
				for (int m = 192; m < GROW_FRAMES; m++)
					for (size_t i = 0; i < texels; i++) image[i] += kept[(size_t)m * texels + i] / (GROW_FRAMES - 192);
				for (size_t i = 0; i < texels; i++)
					if (gd.interior[i]) { level += image[i]; settledImage[keep][i] += (float)(image[i] / runs); }
				for (int m = 0; m < GROW_FRAMES; m++) {
					double off = 0, sum = 0;
					for (size_t i = 0; i < texels; i++)
						if (gd.interior[i]) { off += fabs(kept[(size_t)m * texels + i] - image[i]); sum += kept[(size_t)m * texels + i]; }
					dev[keep][m] += off / fmax(level, 1e-30) / runs;
					mean[keep][m] += sum / fmax(level, 1e-30) / runs;
					if (m > growAt && m < 120) late[keep] += off / fmax(level, 1e-30) / runs / (119 - growAt);
				}
				settled[keep] += level / runs;
				free(image); free(kept);
				youngPublish(g, cells, gp, sc); // (back to the 32-block scene for the next run)
			}
		for (int keep = 0; keep < 2; keep++) {
			printf("YC_GROW %-6s %-7s from settled:", sc->name, keep ? "kept" : "restart");
			for (int j = 0; j < GROW_SHOWN; j++) printf(" %d:%.4f", shown[j], dev[keep][shown[j] - 1]);
			printf(" | mean over settled at %d: %.4f, %d: %.4f | frames %d-120 %.4f\n", growAt, mean[keep][growAt - 1], growAt + 1, mean[keep][growAt],
			       growAt + 1, late[keep]);
		}
		double diff = 0, sum = 0;
		for (size_t i = 0; i < texels; i++)
			if (gd.interior[i]) { diff += fabs(settledImage[1][i] - settledImage[0][i]); sum += settledImage[0][i]; }
		const double settledShift = settled[1] / fmax(settled[0], 1e-30) - 1, step = mean[1][growAt] / fmax(mean[1][growAt - 1], 1e-30) - 1;
		printf("YC_GROW %-6s kept over restart: deviation frames %d-120 %+.0f%%, settled mean %+.3f%% (images differ by %.4f of the mean), "
		       "kept: frame %d's mean over frame %d's %+.2f%%\n", sc->name, growAt + 1, 100 * (late[1] / fmax(late[0], 1e-30) - 1), 100 * settledShift,
		       diff / fmax(sum, 1e-30), growAt + 1, growAt, 100 * step);
		if (getenv("GI_YC_GROW_ASSERT") && (late[1] > .75 * late[0] || fabs(settledShift) > .005 || fabs(step) > .02)) {
			printf("FAIL keeping the history through the scene's growth in %s\n", sc->name);
			failed = true;
		}
		fflush(stdout);
		free(small); free(settledImage[0]); free(settledImage[1]);
		detailGuidesFree(&gd);
	}
	if (getenv("GI_YC_DOOR") || (only && strstr(only, "door"))) {
		const bool door = youngGrowDoor(s, g, e, scene, depth, p, cells, gp);
		if (getenv("GI_YC_GROW_ASSERT") && !door) failed = true;
	}
	giTrialsWithheld = 0;
	printf("%s scene growth after a jump%s\n", failed ? "FAIL" : "PASS", getenv("GI_YC_GROW_ASSERT") ? "" : " (figures only: GI_YC_GROW_ASSERT=1 checks them)");
	check(!failed, "keeping the history through the scene's growth lowers the deviation and keeps the settled image");
}
// GI_YC_GROW=1 GI_YC_DOOR=1 (or GI_YOUNG_SCENES naming door): the game's porch. detail.h's closed room with a doorway in
// its +x wall; a corridor leads out of the 32-block centre to a lamp 20 blocks from the camera, beyond the centre, whose
// light falls through the doorway onto the floor. Three ways the scene can follow a jump (frame 1 is the landing frame):
//   centre-restart  the centre alone (no lamp) from the jump, the whole scene GI_YC_GROW_AT frames later, history restarted
//   centre-kept     the same, the history kept through the growth (keepOnGrowth before it looked for added light)
//   whole           the whole scene from the jump (ShadeChunkGi reads it all on the landing frame)
// Per variant, the floor patch's light (interior texels above 2.5 times the mean of the run's settled image) over its
// settled light, frame by frame. GI_YC_GROW_ASSERT=1 fails unless, with the whole scene, the patch stays at or above 0.9
// of its settled light on every frame after the landing frame.
static void ycDoorCells(GiCell *cells, int big) {
	const int o = big / 4; // the centre's offset in the whole scene
	detailFill(cells, big, 0, big - 1, 0, big - 1, 0, big - 1, .6f, .45f, .3f);
	detailFill(cells, big, 0, big - 1, 0, o + 4, 0, big - 1, .5f, .5f, .5f);
	detailAir(cells, big, o + 4, o + 20, o + 5, o + 10, o + 4, o + 20, 0);   // the room
	detailAir(cells, big, o + 21, o + 21, o + 5, o + 7, o + 11, o + 12, 0);  // the doorway, 3 high and 2 wide
	detailAir(cells, big, o + 22, o + 36, o + 5, o + 9, o + 9, o + 14, 0);   // the corridor out of the centre (x >= o + 32)
	GiCell *lamp = cells + giIndex(o + 33, o + 8, o + 12, big);
	lamp->emission[0] = 12.f; lamp->emission[1] = 7.5f; lamp->emission[2] = 3.f;
}
static const DetailScene ycDoor = {"door", 5, {12.3, 7.7, 19.2}, .3, .25, {0, 0, 0, 0}, {0, 0, 0, 0}, {0, 1, 0, 0}};
static bool youngGrowDoor(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	enum { DOOR_FRAMES = 256, VARIANTS = 3, DOOR_SHOWN = 12 };
	static const int shown[DOOR_SHOWN] = {1, 2, 4, 8, 16, 30, 31, 32, 36, 48, 60, 120};
	static const char *names[VARIANTS] = {"centre-restart", "centre-kept", "whole"};
	const int w = (int)depth.width, h = (int)depth.height, n = (int)gp->info[0], big = 2 * n, o = n / 2;
	const size_t texels = (size_t)s->w * s->h;
	const int runs = getenv("GI_YOUNG_RUNS") ? atoi(getenv("GI_YOUNG_RUNS")) : 4;
	const int growAt = getenv("GI_YC_GROW_AT") ? atoi(getenv("GI_YC_GROW_AT")) : 30;
	const uint32_t both = getenv("GI_YOUNG_BOTH") ? (uint32_t)strtoul(getenv("GI_YOUNG_BOTH"), NULL, 0) : 0;
	const DetailScene *sc = &ycDoor;
	GiCell *whole = malloc((size_t)big * big * big * sizeof(GiCell));
	check(whole != NULL, "door scene allocation");
	ycDoorCells(whole, big);
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) cells[giIndex(x, y, z, n)] = whole[giIndex(x + o, y + o, z + o, big)];
	DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) { params.dir[k] = sc->lightDir[k]; params.sun[k] = sc->sun[k]; params.sky[k] = sc->sky[k]; }
	double patch[VARIANTS][DOOR_FRAMES] = {{0}};
	unsigned patchTexels = 0;
	for (int run = 0; run < runs; run++)
		for (int v = 0; v < VARIANTS; v++) {
			// Before the jump: the view held on the whole scene (the copy the player left), settled.
			ycPublishBig(g, whole, big, gp, sc);
			int side = big;
			GiPixelParams q = p;
			q.control = (simd_uint4){1 | both, 2, 580000u + 1009u * (uint32_t)run, 1};
			float *kept = malloc((size_t)DOOR_FRAMES * texels * sizeof(float));
			int f = 0;
			for (int m = -64; m < DOOR_FRAMES; m++, f++) @autoreleasepool {
				if (m == 0) { // the jump: the scene the game publishes for its landing frame, and a restart
					if (v < 2) {
						for (int c = 0; c < 4; c++) params.info[c] = gp->info[c];
						publish(g, cells, &params);
						side = n;
					}
					q.control.w = 1;
				}
				if (m == growAt && v < 2) {
					ycPublishBig(g, whole, big, gp, sc);
					side = big;
					if (v == 0) q.control.w = 1;
				}
				q.control.z++;
				ycHeld(s, e, scene, depth, &q, &gd, &gd, f);
				if (side != n) q.grid = (simd_float4){q.grid.x - o, q.grid.y - o, q.grid.z - o, (float)side};
				else q.grid.w = side;
				check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "door resolve");
				q.control.w = 0;
				if (m < 0) { finish(e); continue; }
				float *frame = pixels(e, s->output), *L = detailLuma(frame, texels);
				memcpy(kept + (size_t)m * texels, L, texels * sizeof(float));
				free(L); free(frame);
			}
			double *image = calloc(texels, sizeof(double)), level = 0;
			for (int m = 192; m < DOOR_FRAMES; m++)
				for (size_t i = 0; i < texels; i++) image[i] += kept[(size_t)m * texels + i] / (DOOR_FRAMES - 192);
			for (size_t i = 0; i < texels; i++)
				if (gd.interior[i]) level += image[i] / gd.count;
			double settledPatch = 0;
			unsigned count = 0;
			for (size_t i = 0; i < texels; i++)
				if (gd.interior[i] && image[i] > 2.5 * level) { settledPatch += image[i]; count++; }
			patchTexels = count;
			for (int m = 0; m < DOOR_FRAMES; m++) {
				double sum = 0;
				for (size_t i = 0; i < texels; i++)
					if (gd.interior[i] && image[i] > 2.5 * level) sum += kept[(size_t)m * texels + i];
				patch[v][m] += sum / fmax(settledPatch, 1e-30) / runs;
			}
			free(image); free(kept);
		}
	bool ok = patchTexels > 50;
	printf("YC_DOOR floor patch %u texels, the whole scene replacing the centre at frame %d\n", patchTexels, growAt + 1);
	for (int v = 0; v < VARIANTS; v++) {
		double low = 1e30;
		int at = 0;
		for (int m = 1; m < DOOR_FRAMES; m++)
			if (patch[v][m] < low) { low = patch[v][m]; at = m + 1; }
		printf("YC_DOOR %-14s patch over settled:", names[v]);
		for (int j = 0; j < DOOR_SHOWN; j++) printf(" %d:%.3f", shown[j], patch[v][shown[j] - 1]);
		printf(" | lowest after the landing frame %.3f at frame %d\n", low, at);
		if (v == 2 && low < .9) ok = false;
	}
	printf("%s the floor patch after a jump with the whole scene published for the landing frame stays at 0.9 of settled or more\n", ok ? "PASS" : "FAIL");
	fflush(stdout);
	free(whole);
	detailGuidesFree(&gd);
	youngPublish(g, cells, gp, detailScenes + 0);
	return ok;
}
