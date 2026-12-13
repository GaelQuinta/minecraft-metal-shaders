// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_YOUNG_ONLY=1: the young-history switch (mcopt.shade.ptgi.test.youngClamp, mc_gipixel_young_clamp; ptgi_denoise.metal
// giYoung), which shares a young history's lone bright paths out over their surface, off and on in the first frames after
// a history reset. Run at `check <shaders> 640 compute 2` with GI_HEIGHT=400. Uses detail.h's scenes, guides and reference.
//
// Three scenes, each held from a reset under the game's 32-phase jitter, the compute filter's output read at frames 1, 2,
// 4, 8, 16, 32 and 64 of the new history and compared with the mean of raw eight-path frames (two halves, as detail.h):
//   room    detail.h's closed room lit by two torches: a dim lamp-lit interior
//   porch   porch.h's night porch, whose wall sees most torches past an edge or by a bounce (few bright paths)
//   window  a closed dark room under a lamp room, whose four torches shine down through one open block and a slit one
//           block wide: small bright patches of direct light on the floor, and the dark room lit by their bounce (the
//           sun's direct light is the raster's, so lamps stand in for a sunlit window)
//   glow    the room without its torches, lit by four glowing blocks in its walls and two light points on its floor
// Over the interior texels (detail.h), per frame age, the mean of the runs:
//   specks    texels that are the brightest in the 7x7 around them and above twice (four times) their reference level
//             (floored at the speck meter's floor of the image mean, speckcount.h), per frame at the game's 480x300 trace
//             grid, and the light their 3x3 holds above the reference, as a share of all the reference's light
//   outliers  every texel above twice (four times) its reference level, blotches and blur included, and their light
//   mean      the filtered mean over the reference's; and on over off (the same seeds, so the shift is the switch's)
//   patches   window: the light of the lit patches (reference above four times the image mean) over the reference's
// The check fails if the filtered mean of frame 1 after the restart is more than GI_YOUNG_FIRST (.05) from the
// reference's in any scene, off or at the first strength (the first frame shows the converged light's level, not a
// multiple of it); if, at the first strength, the switch moves the image mean from the switch off by more than
// GI_YOUNG_BIAS (.02) at any age in any scene, takes more than 1% of the patches' light at any age, or does not remove at
// least half of the specks over twice the reference, summed over the ages, at the porch and the window (the room has
// too few to count).
//   GI_YOUNG_SCENES=room,porch,window,glow   GI_YOUNG_RUNS=8   GI_YOUNG_REFERENCE=128 (frames per half, a multiple of 32)
//   GI_YOUNG_STRENGTHS="1"     the strengths compared with off (the first is asserted)
//   GI_YOUNG_BOTH=<mask>       bits ORed into the control word of both sides (1024: bounce sample reuse)
//   GI_YOUNG_PNG=<dir>         the first run's frames and the reference as pictures
//   GI_YOUNG_KEEP=.002         the conservation cases' limit (youngConservation); GI_YOUNG_SKIP_KEEP=1 leaves them out
enum { YOUNG_AGES = 7 };
static const int youngAges[YOUNG_AGES] = {1, 2, 4, 8, 16, 32, 64};
static void youngWindowCells(GiCell *cells, int n) {
	detailFill(cells, n, 0, n - 1, 0, n - 1, 0, n - 1, .6f, .5f, .4f);
	detailFill(cells, n, 0, n - 1, 0, 4, 0, n - 1, .55f, .55f, .55f);
	detailAir(cells, n, 4, 20, 5, 10, 4, 20, 0);
	detailAir(cells, n, 6, 18, 12, 20, 5, 13, 0); // a lamp room above, behind a floor one block thick
	for (int k = 0; k < 4; k++) detailTorch(cells, n, 11 + (k & 1), 20, 8 + (k >> 1));
	detailAir(cells, n, 12, 12, 11, 11, 9, 9, 0);              // one block open between them
	detailAir(cells, n, 8, 8, 11, 11, 6, 12, 0);               // and a slit one block wide
	detailFill(cells, n, 15, 15, 5, 7, 12, 12, .5f, .5f, .5f); // a post
}
static const DetailScene youngWindow = {"window", 3, {12.3, 9.4, 19.6}, .02, .42, {0, 0, 0, 0}, {0, 0, 0, 0}, {0, 1, 0, 0}};
// glow: detail.h's closed room without its torches, lit by four glowing blocks set into the walls (shroomlights) and two
// light points on the floor (end rods): the light comes from broad surface emitters and from emitters in view.
static void youngGlowCells(GiCell *cells, int n) {
	detailFill(cells, n, 0, n - 1, 0, n - 1, 0, n - 1, .6f, .45f, .3f);
	detailFill(cells, n, 0, n - 1, 0, 4, 0, n - 1, .5f, .5f, .5f);
	detailAir(cells, n, 4, 20, 5, 10, 4, 20, 0);
	static const int glowing[4][3] = {{8, 8, 3}, {16, 7, 3}, {3, 7, 12}, {21, 8, 10}};
	for (int k = 0; k < 4; k++) {
		GiCell *c = cells + giIndex(glowing[k][0], glowing[k][1], glowing[k][2], n);
		c->albedo[0] = .8f; c->albedo[1] = .55f; c->albedo[2] = .35f;
		c->emission[0] = 1.6f; c->emission[1] = 1.0f; c->emission[2] = .55f;
	}
	for (int k = 0; k < 2; k++) {
		GiCell *c = cells + giIndex(k ? 17 : 7, 5, 9, n);
		c->emission[0] = 1.4f; c->emission[1] = 1.35f; c->emission[2] = 1.3f;
	}
}
static const DetailScene youngGlow = {"glow", 4, {12.3, 7.7, 19.2}, .06, .12, {0, 0, 0, 0}, {0, 0, 0, 0}, {0, 1, 0, 0}};
static void youngPublish(GiState *g, GiCell *cells, GiParams *gp, const DetailScene *sc) {
	if (sc->kind != 3 && sc->kind != 4) {
		detailPublish(g, cells, gp, sc, true);
		return;
	}
	if (sc->kind == 4) youngGlowCells(cells, (int)gp->info[0]);
	else youngWindowCells(cells, (int)gp->info[0]);
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) {
		params.dir[k] = sc->lightDir[k];
		params.sun[k] = sc->sun[k];
		params.sky[k] = sc->sky[k];
	}
	publish(g, cells, &params);
}
typedef struct {
	double outliers[2][YOUNG_AGES], excess[2][YOUNG_AGES], level[YOUNG_AGES], patch[YOUNG_AGES];
	double specks[2][YOUNG_AGES], speckLight[2][YOUNG_AGES];
	double sum[YOUNG_AGES], seen[YOUNG_AGES]; // filtered and reference light, for the on/off ratio
} YoungFigures;
static void youngMeasure(YoungFigures *t, int age, const float *frame, const float *reference, const uint8_t *patch, const DetailGuides *gd,
                         double floorLevel, int runs) {
	const size_t texels = (size_t)gd->tw * gd->th;
	const double scale = 480. * 300 / texels;
	double sum = 0, seen = 0, patchSum = 0, patchSeen = 0, over[2] = {0, 0}, excess[2] = {0, 0};
	for (size_t i = 0; i < texels; i++) {
		if (!gd->interior[i]) continue;
		const double L = frame[4 * i + 3] > 0 ? speckLuma(frame + 4 * i) : 0, r = reference[i], level = fmax(r, floorLevel);
		sum += L;
		seen += r;
		if (patch && patch[i]) { patchSum += L; patchSeen += r; }
		for (int k = 0; k < 2; k++)
			if (L > (k ? 4 : 2) * level) { over[k]++; excess[k] += L - r; }
	}
	// Specks: texels that are the brightest of the interior texels in the 7x7 around them and above twice (four times) their
	// reference level. Light the filter has blurred into a shadow falls away from the light and is not a peak; a lamp's hot
	// spot is a peak of the reference too and is not above it. Their light: what the 3x3 around each holds above the reference.
	float *L = detailLuma(frame, texels);
	const int w = gd->tw, h = gd->th;
	double specks[2] = {0, 0}, speckLight[2] = {0, 0};
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			const int i = x + y * w;
			if (!gd->interior[i] || L[i] <= 2 * fmax(reference[i], floorLevel)) continue;
			bool peak = true;
			for (int dy = -3; dy <= 3 && peak; dy++)
				for (int dx = -3; dx <= 3 && peak; dx++) {
					const int u = x + dx, v = y + dy;
					if ((dx || dy) && u >= 0 && v >= 0 && u < w && v < h && gd->interior[u + v * w] && L[u + v * w] > L[i]) peak = false;
				}
			if (!peak) continue;
			double light = 0;
			for (int dy = -1; dy <= 1; dy++)
				for (int dx = -1; dx <= 1; dx++) {
					const int u = x + dx, v = y + dy;
					if (u >= 0 && v >= 0 && u < w && v < h && gd->interior[u + v * w]) light += fmax(L[u + v * w] - reference[u + v * w], 0);
				}
			for (int k = 0; k < 2; k++)
				if (L[i] > (k ? 4 : 2) * fmax(reference[i], floorLevel)) { specks[k]++; speckLight[k] += light; }
		}
	free(L);
	for (int k = 0; k < 2; k++) {
		t->specks[k][age] += specks[k] * scale / runs;
		t->speckLight[k][age] += speckLight[k] / fmax(seen, 1e-30) / runs;
		t->outliers[k][age] += over[k] * scale / runs;
		t->excess[k][age] += excess[k] / fmax(seen, 1e-30) / runs;
	}
	t->level[age] += sum / fmax(seen, 1e-30) / runs;
	t->sum[age] += sum;
	t->seen[age] += seen;
	if (patch) t->patch[age] += patchSum / fmax(patchSeen, 1e-30) / runs;
}
// GI_YOUNG_PNG=<dir>: the first run's filtered luminance at each age, enlarged, at an exposure that puts the image's
// reference level at a fifth of white; the reference itself as frame 0.
static void youngPicture(const char *dir, const char *scene, const char *side, int age, const float *rgba, const float *luminance,
                         const DetailGuides *gd, double level) {
	const int zoom = 2, W = gd->tw * zoom, H = gd->th * zoom;
	uint8_t *out = calloc((size_t)W * H, 4);
	for (int y = 0; y < H; y++)
		for (int x = 0; x < W; x++) {
			const int i = x / zoom + (gd->th - 1 - y / zoom) * gd->tw;
			double L = rgba ? (rgba[4 * i + 3] > 0 ? speckLuma(rgba + 4 * i) : 0) : luminance[i];
			double v = fmin(fmax(.2 * L / level, 0), 1);
			v = v <= .0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - .055;
			uint8_t *o = out + 4 * ((size_t)x + (size_t)y * W);
			o[0] = o[1] = o[2] = (uint8_t)lround(255 * v);
			o[3] = 255;
		}
	char path[1024];
	snprintf(path, sizeof path, "%s/%s-%s-frame%d.png", dir, scene, side, age);
	detailPng(path, out, W, H);
	free(out);
}
static void youngPrint(const char *scene, const char *side, const YoungFigures *t, bool window) {
	printf("YOUNG %-6s %-7s frame:", scene, side);
	for (int k = 0; k < YOUNG_AGES; k++) printf(" %d", youngAges[k]);
	printf(" | specks 2x");
	for (int k = 0; k < YOUNG_AGES; k++) printf(" %.1f", t->specks[0][k]);
	printf(" light %%");
	for (int k = 0; k < YOUNG_AGES; k++) printf(" %.3f", 100 * t->speckLight[0][k]);
	printf(" 4x");
	for (int k = 0; k < YOUNG_AGES; k++) printf(" %.1f", t->specks[1][k]);
	printf(" | over 2x");
	for (int k = 0; k < YOUNG_AGES; k++) printf(" %.1f", t->outliers[0][k]);
	printf(" light %%");
	for (int k = 0; k < YOUNG_AGES; k++) printf(" %.2f", 100 * t->excess[0][k]);
	printf(" | over 4x");
	for (int k = 0; k < YOUNG_AGES; k++) printf(" %.1f", t->outliers[1][k]);
	printf(" light %%");
	for (int k = 0; k < YOUNG_AGES; k++) printf(" %.2f", 100 * t->excess[1][k]);
	printf(" | mean");
	for (int k = 0; k < YOUNG_AGES; k++) printf(" %.4f", t->level[k]);
	if (window) {
		printf(" | patches");
		for (int k = 0; k < YOUNG_AGES; k++) printf(" %.4f", t->patch[k]);
	}
	printf("\n");
	fflush(stdout);
}
// First, on exact ray and guide textures (filter.h's injection, the game's own filter dispatch): the frame's light is kept
// where neighbouring histories have different ages. One face turned to the camera, albedo 1, a dim sample on every texel and
// a bright one on about one texel in 48, drawn anew each frame:
//   mixed   a held view for 160 frames; at frame 140 a reactive mask restarts every other band of three columns, so over the
//           last 8 frames bands of a 13- to 20-frame history (youth .90 to .85) alternate with bands of a 160-frame one (youth 0);
//   moving  64 frames of a view moving one texel a frame (history limit 32), each revealing a new column at one edge (no
//           bright samples within 12 columns of it, so no light crosses into the spatial seed's texels).
// From the temporal pass's output T (its count n in alpha) and the history it took, H (the previous output at the
// reprojected texel), a texel's fresh estimate after the sharing is n T - (n - 1) H: summed over the texels past the
// spatial seed (n > 8) it must equal the sum of their fresh samples within GI_YOUNG_KEEP (.002) on the last 8 frames of
// each case; and the moving view's filtered mean over its last 32 frames must stay within GI_YOUNG_BIAS of the switch off.
static float youngNoise(uint32_t i, uint32_t frame, uint32_t salt) {
	uint32_t h = i * 0x9e3779b1u ^ frame * 0x85ebca77u ^ salt * 0xc2b2ae3du;
	h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15; h *= 0x846ca68bu; h ^= h >> 16;
	return (h >> 8) * (1.f / 16777216.f);
}
static bool youngConservation(GiPixel *s, Enc *e, GiPixelParams params, float z, float strength) {
	const int w = s->w, h = s->h, count = w * h;
	const double keep = getenv("GI_YOUNG_KEEP") ? atof(getenv("GI_YOUNG_KEEP")) : .002;
	const double biasLimit = getenv("GI_YOUNG_BIAS") ? atof(getenv("GI_YOUNG_BIAS")) : .02;
	_Float16 *rgba = calloc((size_t)count * 4, sizeof(*rgba)), *albedo = calloc((size_t)count * 4, sizeof(*albedo));
	_Float16 *normals = calloc((size_t)count * 4, sizeof(*normals)), *motion = calloc((size_t)count * 2, sizeof(*motion));
	uint8_t *reactive = calloc(count, 1);
	float *depth = calloc(count, sizeof(float)), *fresh = calloc(count, sizeof(float));
	params.screen.z = w; params.screen.w = h;
	params.prevViewProj = simd_inverse(params.invViewProj);
	params.movers = (simd_uint4){0};
	params.control.x = 1;
	for (int i = 0; i < count; i++) {
		for (int c = 0; c < 4; c++) albedo[4 * i + c] = 1;
		normals[4 * i + 2] = 1;
		depth[i] = z;
	}
	filterUpload(e, s->diffuse, albedo, 8);
	filterUpload(e, s->normal, normals, 8);
	filterUpload(e, s->depth, depth, 4);
	bool ok = true;
	for (int moving = 0; moving < 2; moving++) {
		double worst = 0, filtered[2] = {0, 0};
		for (int side = 0; side < 2; side++) {
			mc_gipixel_young_clamp(s, side ? strength : 0);
			const int frames = moving ? 64 : 160;
			for (int frame = 0; frame < frames; frame++) @autoreleasepool {
				for (int i = 0; i < count; i++) {
					const int x = i % w;
					float v = .1f * (.75f + .5f * youngNoise(i, frame, 1)); // never twice another: no excess
					if ((!moving || x < w - 12) && youngNoise(i, frame, 2) < 1.f / 48) v = 24 * (.6f + .8f * youngNoise(i, frame, 3));
					fresh[i] = rgba[4 * i] = rgba[4 * i + 1] = rgba[4 * i + 2] = v;
					rgba[4 * i + 3] = 1;
					motion[2 * i] = moving && frame > 0 ? 1 : 0;
					reactive[i] = !moving && frame == frames - 20 && (x / 3) % 2 ? 255 : 0;
				}
				const bool measured = frame >= frames - 8;
				float *before = measured ? pixels(e, s->filter.color[s->filter.read]) : NULL;
				filterUpload(e, s->raw, rgba, 8);
				filterUpload(e, s->motion, motion, 4);
				filterUpload(e, s->reactive, reactive, 1);
				check(denoiseFixtureFrame(s, mc_frame_cmd(e), &params, frame == 0, NULL), "young conservation dispatch");
				const bool averaged = moving && frame >= frames - 32;
				if (averaged) {
					float *out = pixels(e, s->output);
					for (int i = 0; i < count; i++) filtered[side] += out[4 * i];
					free(out);
				}
				if (!before) {
					if (!averaged) finish(e);
					continue;
				}
				float *after = pixels(e, s->filter.color[s->filter.read]);
				double sum = 0, kept = 0;
				int seeded = 0;
				for (int i = 0; i < count; i++) {
					const int x = i % w, from = moving ? i + 1 : i;
					const double n = after[4 * i + 3];
					if (n <= 8 || (moving && x == w - 1)) { seeded++; continue; }
					sum += fresh[i];
					kept += n * after[4 * i] - (n - 1) * before[4 * from];
				}
				const double shift = kept / sum - 1;
				if (side && fabs(shift) > fabs(worst)) worst = shift;
				if (frame == frames - 1)
					printf("YOUNG_KEEP %-6s strength %g frame %d: fresh light %.1f, after the sharing %.1f (%+.4f%%), %d texels in the seed\n",
					       moving ? "moving" : "mixed", side ? strength : 0, frame + 1, sum, kept, 100 * shift, seeded);
				free(before); free(after);
			}
		}
		printf("YOUNG_KEEP %-6s worst change of the frame's fresh light over the last 8 frames %+.4f%% (limit %.2f%%)", moving ? "moving" : "mixed",
		       100 * worst, 100 * keep);
		if (moving) printf(", filtered mean on over off %+.3f%%", 100 * (filtered[1] / filtered[0] - 1));
		printf("\n");
		if (fabs(worst) > keep) {
			printf("FAIL the young clamp does not keep the frame's light where history ages differ (%s)\n", moving ? "moving" : "mixed");
			ok = false;
		}
		if (moving && fabs(filtered[1] / filtered[0] - 1) > biasLimit) {
			printf("FAIL the young clamp moves the moving view's mean by %+.2f%%\n", 100 * (filtered[1] / filtered[0] - 1));
			ok = false;
		}
	}
	mc_gipixel_young_clamp(s, 0);
	free(rgba); free(albedo); free(normals); free(motion); free(reactive); free(depth); free(fresh);
	return ok;
}
// mcopt.shade.ptgi.test.youngTiles (mc_gipixel_young_tiles): the cheaper young clamp, its youth tested first and its gather
// skipped under tiles without a giver, gives the same filtered frames bit for bit. Injected frames as above (a few bright
// paths over a dim floor, reactive texels, a held then a moving view), the young clamp on, tiles on against off.
static bool youngTilesIdentity(GiPixel *s, Enc *e, GiPixelParams params, float z, float strength) {
	const int w = s->w, h = s->h, count = w * h;
	_Float16 *rgba = calloc((size_t)count * 4, sizeof(*rgba)), *albedo = calloc((size_t)count * 4, sizeof(*albedo));
	_Float16 *normals = calloc((size_t)count * 4, sizeof(*normals)), *motion = calloc((size_t)count * 2, sizeof(*motion));
	uint8_t *reactive = calloc(count, 1);
	float *depth = calloc(count, sizeof(float));
	params.screen.z = w; params.screen.w = h;
	params.prevViewProj = simd_inverse(params.invViewProj);
	params.movers = (simd_uint4){0};
	params.control.x = 1;
	for (int i = 0; i < count; i++) {
		for (int c = 0; c < 4; c++) albedo[4 * i + c] = 1;
		normals[4 * i + 2] = 1;
		depth[i] = z;
	}
	filterUpload(e, s->diffuse, albedo, 8);
	filterUpload(e, s->normal, normals, 8);
	filterUpload(e, s->depth, depth, 4);
	uint64_t hashes[2] = {1469598103934665603ull, 1469598103934665603ull};
	int differing = 0;
	mc_gipixel_young_clamp(s, strength);
	for (int side = 0; side < 2; side++) {
		mc_gipixel_young_tiles(s, side == 0);
		const int frames = 224;
		for (int frame = 0; frame < frames; frame++) @autoreleasepool {
			const bool moving = frame >= 160;
			for (int i = 0; i < count; i++) {
				const int x = i % w;
				float v = .1f * (.75f + .5f * youngNoise(i, frame, 1));
				if (youngNoise(i, frame, 2) < 1.f / 400) v = 24 * (.6f + .8f * youngNoise(i, frame, 3));
				rgba[4 * i] = rgba[4 * i + 1] = rgba[4 * i + 2] = v;
				rgba[4 * i + 3] = 1;
				motion[2 * i] = moving ? 1 : 0;
				reactive[i] = frame == 100 && (x / 3) % 2 ? 255 : 0;
			}
			filterUpload(e, s->raw, rgba, 8);
			filterUpload(e, s->motion, motion, 4);
			filterUpload(e, s->reactive, reactive, 1);
			check(denoiseFixtureFrame(s, mc_frame_cmd(e), &params, frame == 0, NULL), "young tiles dispatch");
			float *out = pixels(e, s->output);
			uint64_t hash = 1469598103934665603ull;
			const uint8_t *bytes = (const uint8_t *)out;
			for (size_t b = 0; b < (size_t)count * 4 * sizeof(float); b++) hash = (hash ^ bytes[b]) * 1099511628211ull;
			hashes[side] = (hashes[side] ^ hash) * 1099511628211ull;
			static uint64_t first[224];
			if (side == 0) first[frame] = hash;
			else differing += first[frame] != hash;
			free(out);
		}
	}
	mc_gipixel_young_tiles(s, 1);
	mc_gipixel_young_clamp(s, 0);
	printf("YOUNG_TILES frames=224 differing=%d hash_on=%016llx hash_off=%016llx\n", differing, (unsigned long long)hashes[0],
	       (unsigned long long)hashes[1]);
	free(rgba); free(albedo); free(normals); free(motion); free(reactive); free(depth);
	return differing == 0;
}
static void youngCheck(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	const int w = (int)depth.width, h = (int)depth.height, n = (int)gp->info[0];
	const size_t texels = (size_t)s->w * s->h;
	const int runs = getenv("GI_YOUNG_RUNS") ? atoi(getenv("GI_YOUNG_RUNS")) : 8;
	const int referenceFrames = getenv("GI_YOUNG_REFERENCE") ? atoi(getenv("GI_YOUNG_REFERENCE")) : 128;
	const uint32_t both = getenv("GI_YOUNG_BOTH") ? (uint32_t)strtoul(getenv("GI_YOUNG_BOTH"), NULL, 0) : 0;
	const double biasLimit = getenv("GI_YOUNG_BIAS") ? atof(getenv("GI_YOUNG_BIAS")) : .02;
	const double firstLimit = getenv("GI_YOUNG_FIRST") ? atof(getenv("GI_YOUNG_FIRST")) : .05;
	const char *only = getenv("GI_YOUNG_SCENES");
	float strengths[8] = {0};
	int configs = 1;
	{
		char list[128];
		snprintf(list, sizeof list, "%s", getenv("GI_YOUNG_STRENGTHS") ? getenv("GI_YOUNG_STRENGTHS") : "1");
		for (char *word = strtok(list, " ,"); word && configs < 8; word = strtok(NULL, " ,"))
			if (atof(word) > 0) strengths[configs++] = (float)atof(word);
	}
	check(configs >= 2 && runs >= 2 && runs <= 64 && w == 2 * s->w && h == 2 * s->h && referenceFrames % DETAIL_PHASES == 0,
	      "GI_YOUNG_ONLY sizes (divisor 2) and strengths");
	if (!getenv("GI_YOUNG_SKIP_KEEP")) {
		// p is check.m's own camera here, the one filter.h's injected frames use; z its plane's depth (check.m).
		const float near = .1f, far = 100;
		const bool kept = youngConservation(s, e, p, (near * far / (far - near)) / 9 - near / (far - near), strengths[1]);
		printf("%s young clamp keeps the frame's light where history ages differ\n", kept ? "PASS" : "FAIL");
		check(kept, "the young clamp keeps the frame's light where history ages differ, and the moving view's mean");
	}
	{
		const float near = .1f, far = 100;
		const bool same = youngTilesIdentity(s, e, p, (near * far / (far - near)) / 9 - near / (far - near), strengths[1]);
		printf("%s the cheaper young clamp (mcopt.shade.ptgi.test.youngTiles) gives the same frames bit for bit\n", same ? "PASS" : "FAIL");
		check(same, "the cheaper young clamp gives the same frames");
	}
	giTrialsWithheld = 255u << 24;
	p.grid.w = n;
	p.settings = (simd_float4){1, 1, 2, 3};
	bool failed = false;
	printf("YOUNG grid=%dx%d runs=%d reference=2x%dx8 paths, both sides control |= 0x%x, strengths", s->w, s->h, runs, referenceFrames, both);
	for (int c = 1; c < configs; c++) printf(" %g", strengths[c]);
	printf("\n");
	const DetailScene *list[4] = {detailScenes + 0, detailScenes + 2, &youngWindow, &youngGlow};
	for (int k = 0; k < 4; k++) {
		const DetailScene *sc = list[k];
		if (only && !strstr(only, sc->name)) continue;
		const bool window = sc->kind == 3;
		youngPublish(g, cells, gp, sc);
		DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
		float *a = detailReference(s, g, e, scene, depth, p, &gd, referenceFrames, 720000);
		float *b = detailReference(s, g, e, scene, depth, p, &gd, referenceFrames, 820000);
		float *reference = malloc(texels * sizeof(float));
		double level = 0;
		for (size_t i = 0; i < texels; i++) {
			reference[i] = .5f * (a[i] + b[i]);
			if (gd.interior[i]) level += reference[i] / gd.count;
		}
		uint8_t *patch = NULL;
		unsigned patchTexels = 0;
		if (window) {
			patch = calloc(texels, 1);
			for (size_t i = 0; i < texels; i++) patchTexels += patch[i] = gd.interior[i] && reference[i] > 4 * level;
		}
		printf("YOUNG %-6s interior texels %u, level %.6f%s", sc->name, gd.count, level, window ? "" : "\n");
		if (window) printf(", lit patch texels %u\n", patchTexels);
		if (getenv("GI_YOUNG_PNG")) youngPicture(getenv("GI_YOUNG_PNG"), sc->name, "reference", 0, NULL, reference, &gd, level);
		YoungFigures *fig = calloc((size_t)configs, sizeof *fig);
		for (int c = 0; c < configs; c++) {
			mc_gipixel_young_clamp(s, strengths[c]);
			for (int run = 0; run < runs; run++) {
				GiPixelParams q = p;
				q.control = (simd_uint4){1 | both, 2, 540000u + 1009u * (uint32_t)run + 131u * (uint32_t)k, 1};
				for (int f = 0, next = 0; next < YOUNG_AGES; f++) @autoreleasepool {
					q.control.z++;
					detailHeld(s, e, scene, depth, &q, &gd, f);
					check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "young resolve");
					q.control.w = 0;
					if (f + 1 == youngAges[next]) {
						float *frame = pixels(e, s->output);
						if (getenv("GI_YOUNG_PNG") && run == 0) {
							char side[16];
							snprintf(side, sizeof side, c ? "on%g" : "off", strengths[c]);
							youngPicture(getenv("GI_YOUNG_PNG"), sc->name, side, youngAges[next], frame, NULL, &gd, level);
						}
						youngMeasure(fig + c, next++, frame, reference, patch, &gd, GI_FLICKER_FLOOR * level, runs);
						free(frame);
					} else finish(e);
				}
			}
		}
		mc_gipixel_young_clamp(s, 0);
		for (int c = 0; c < configs; c++) {
			char side[16];
			snprintf(side, sizeof side, c ? "on %g" : "off", strengths[c]);
			youngPrint(sc->name, side, fig + c, window);
		}
		// The first frame after the restart shows the light of the converged image, not a multiple of it: the filtered mean
		// of frame 1 within GI_YOUNG_FIRST (5%) of the reference's, off and at the first strength.
		for (int c = 0; c < configs && c < 2; c++) {
			const double first = fig[c].sum[0] / fmax(fig[c].seen[0], 1e-30);
			printf("YOUNG_FIRST %-6s %-6s frame 1 mean %.4f of the converged (frame 2 %.4f, 4 %.4f, 64 %.4f)\n", sc->name, c ? "on" : "off", first,
			       fig[c].sum[1] / fmax(fig[c].seen[1], 1e-30), fig[c].sum[2] / fmax(fig[c].seen[2], 1e-30),
			       fig[c].sum[YOUNG_AGES - 1] / fmax(fig[c].seen[YOUNG_AGES - 1], 1e-30));
			if (fabs(first - 1) > firstLimit) {
				printf("FAIL the first frame after a restart in %s (%s) shows %.3f times the converged light\n", sc->name, c ? "on" : "off", first);
				failed = true;
			}
		}
		for (int c = 1; c < configs; c++) {
			double worstShift = 0, worstPatch = 0, before = 0, after = 0;
			printf("YOUNG %-6s on %g over off: mean", sc->name, strengths[c]);
			for (int age = 0; age < YOUNG_AGES; age++) {
				const double shift = fig[c].sum[age] / fmax(fig[0].sum[age], 1e-30) - 1;
				printf(" %+.2f%%", 100 * shift);
				if (fabs(shift) > fabs(worstShift)) worstShift = shift;
				if (window) worstPatch = fmin(worstPatch, fig[c].patch[age] / fmax(fig[0].patch[age], 1e-30) - 1);
				before += fig[0].specks[0][age];
				after += fig[c].specks[0][age];
			}
			printf(" | specks over 2x, all ages %.1f -> %.1f (%+.0f%%)", before, after, 100 * (after / fmax(before, 1e-30) - 1));
			if (window) printf(" | lit patches worst %+.2f%%", 100 * worstPatch);
			printf("\n");
			if (c != 1) continue;
			if (fabs(worstShift) > biasLimit) {
				printf("FAIL the young clamp moves the mean of %s by %+.2f%%\n", sc->name, 100 * worstShift);
				failed = true;
			}
			if (window && worstPatch < -.01) {
				printf("FAIL the young clamp takes %.2f%% of the lit patches' light\n", -100 * worstPatch);
				failed = true;
			}
			if ((k == 1 || k == 2) && after > .5 * before) {
				printf("FAIL the young clamp removes less than half of the specks in %s\n", sc->name);
				failed = true;
			}
		}
		fflush(stdout);
		free(fig); free(patch); free(reference); free(a); free(b);
		detailGuidesFree(&gd);
	}
	giTrialsWithheld = 0;
	printf("%s young clamp: %s\n", failed ? "FAIL" : "PASS",
	       failed ? "it moves the mean, dims the lit patches or keeps the specks" : "fewer specks, the mean and the lit patches kept");
	check(!failed, "the young clamp moves the mean, dims small bright light or keeps the specks");
}
// GI_YOUNG_COST=1: the GPU time of the filter stage (the in-game readout), switch off against on in ABBA blocks of eight
// frames (the first two of each left out), in the porch's held view with the history reset every 16 frames, so that
// most texels are young; GI_YOUNG_COST=2 the same without the resets. Run at `check <shaders> 960 compute 2` with
// GI_HEIGHT=600 for the game's 480x300 trace grid. A line to read, not a check, and only as good as the GPU is idle.
static void youngCost(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	const int w = (int)depth.width, h = (int)depth.height, n = (int)gp->info[0], rounds = 24, block = 8, skip = 2;
	const bool held = atoi(getenv("GI_YOUNG_COST")) == 2; // 2: a held view, the history never reset (settled texels)
	check(w == 2 * s->w && h == 2 * s->h, "GI_YOUNG_COST sizes (divisor 2)");
	giTrialsWithheld = 255u << 24;
	p.grid.w = n;
	const DetailScene *sc = detailScenes + 2;
	youngPublish(g, cells, gp, sc);
	DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
	p.settings = (simd_float4){1, 1, 2, 3};
	p.control = (simd_uint4){1, 2, 660000, 1};
	int f = 0;
	for (int warm = 0; warm < 32; warm++, f++) @autoreleasepool {
		mc_gipixel_young_clamp(s, warm & 8 ? 1 : 0);
		p.control.z++;
		detailHeld(s, e, scene, depth, &p, &gd, f);
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "young cost warm-up");
		p.control.w = 0;
		finish(e);
	}
	mc_gi_timing_enable(1);
	detailHeld(s, e, scene, depth, &p, &gd, f++);
	check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "young cost first timed frame");
	finish(e);
	usleep(30000);
	const int capacity = rounds * 2 * (block - skip);
	double *filter[2] = {malloc(capacity * sizeof(double)), malloc(capacity * sizeof(double))};
	int counts[2] = {0, 0};
	for (int round = 0; round < rounds; round++)
		for (int quarter = 0; quarter < 4; quarter++) {
			const int on = quarter == 1 || quarter == 2;
			mc_gipixel_young_clamp(s, on);
			for (int i = 0; i < block; i++, f++) @autoreleasepool {
				p.control.z++;
				p.control.w = held ? 0 : f % 16 == 0;
				detailHeld(s, e, scene, depth, &p, &gd, f);
				mc_gi_timing_enable(0);
				mc_gi_timing_enable(1);
				check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "young cost resolve");
				finish(e);
				float v[GI_TIMING_VALUES];
				check(readTimes(v) > 0, "a timed frame reports its stage times");
				if (i >= skip) filter[on][counts[on]++] = v[GI_TIMING_DENOISE];
			}
		}
	mc_gi_timing_enable(0);
	mc_gipixel_young_clamp(s, 0);
	double median[2];
	for (int on = 0; on < 2; on++) {
		qsort(filter[on], counts[on], sizeof(double), detailCompareDouble);
		median[on] = filter[on][counts[on] / 2];
		printf("YOUNG_COST %s trace grid %dx%d: filter stage median %.3f ms (quartiles %.3f .. %.3f), %d frames\n", on ? "on " : "off", s->w, s->h,
		       median[on], filter[on][counts[on] / 4], filter[on][3 * counts[on] / 4], counts[on]);
		free(filter[on]);
	}
	printf("YOUNG_COST the switch adds %+.3f ms to the filter stage (%+.1f%%)\n", median[1] - median[0], 100 * (median[1] / fmax(median[0], 1e-9) - 1));
	detailGuidesFree(&gd);
	giTrialsWithheld = 0;
}
