// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_FLICKER_PORCH=1: the flicker meter's statistics (flicker.h) with GI_TRY_LIGHT_MEMORY
// clear and set in a night porch, per image region, both over the same independent seeds
// after the filter has settled.
//
// The porch fills the 32-block fixture volume. The receivers are check.m's wall (the plank
// front of the house, z = 6, seen from z = 16); a grass floor, three fence posts, a roof
// overhang just above the top of the view, five torches in front at different distances
// (two standing on posts), two more inside the house that the wall hides, and a dim sky.
// No surface emitter, as at a real torch-lit porch: native code lowers the light mode.
// GI_PORCH_RAILING=1 adds a three-block railing in front of the wall and lowers the front
// torches behind it, so most of the wall sees them only past its edge or by a bounce, and
// a tall post beside a raised torch throws a vertical hard shadow edge across the view.
// GI_PORCH_JITTER=1 holds the camera under TAA's sub-pixel jitter (fixtureJitter), which
// moves every receiver across those edges from frame to frame as in play.
static void porchScene(GiCell *cells, uint32_t n, bool railing) {
	static const float planks[3] = {.6f, .45f, .3f}, grass[3] = {.25f, .45f, .15f}, roof[3] = {.4f, .3f, .2f}, post[3] = {.5f, .38f, .25f};
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (uint32_t z = 0; z < n; z++)
		for (uint32_t y = 0; y < n; y++)
			for (uint32_t x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				const float *rgb = NULL;
				if (z == 6 || (z < 6 && (x == 2 || x == 18 || y == 4 || y == 12 || z == 0))) rgb = planks;
				else if (y <= 4) rgb = grass;
				else if (y == 11 && z >= 7 && z <= 10 && x >= 3 && x <= 17) rgb = roof;
				else if (y >= 5 && y <= 6 && ((x == 8 && z == 9) || (x == 12 && z == 9) || (x == 15 && z == 11))) rgb = post;
				else if (railing && z == 8 && y >= 5 && y <= 7 && x >= 3 && x <= 17) rgb = post;
				else if (railing && x == 12 && z == 9 && y >= 5 && y <= 10) rgb = post;
				if (rgb) {
					c->albedo[0] = rgb[0]; c->albedo[1] = rgb[1]; c->albedo[2] = rgb[2]; c->albedo[3] = 1;
				} else c->sky[0] = z > 6 ? 1 : 0;
			}
	static const int torches[][3] = {{8, 7, 9}, {12, 7, 9}, {15, 7, 11}, {24, 6, 20}, {4, 6, 25}, {10, 8, 3}, {6, 9, 2}},
	                 low[][3] = {{8, 5, 10}, {11, 5, 9}, {13, 9, 10}, {24, 6, 20}, {4, 6, 25}, {10, 8, 3}, {6, 9, 2}};
	for (int i = 0; i < 7; i++) {
		const int *q = railing ? low[i] : torches[i];
		GiCell *c = cells + giIndex(q[0], q[1], q[2], n);
		c->emission[0] = 2.09f; c->emission[1] = 1.25f; c->emission[2] = .5f;
	}
}
enum { PORCH_REGIONS = 8 };
// "edge": texels whose 3x3 neighbourhood of the settled image spans more than a factor of 1.5,
// which here are the hard shadow edges; "flat" is the rest.
static const char *porchRegionNames[PORCH_REGIONS] = {"all", "left", "right", "top", "bottom", "centre", "edge", "flat"};
typedef struct { int counter; const char *name; } PorchMetric;
// A per-seed value of one metric: a rate per compared texel, a share of energy, the mean or the largest jump.
static double porchValue(const double *v, int k, bool raw) {
	if (k == GI_FLICKER_MAX_JUMP) return v[k];
	if (k == GI_FLICKER_ENERGY) return v[k] / fmax(v[GI_FLICKER_VALID], 1);
	if (k == GI_FLICKER_UP_ENERGY || k == GI_FLICKER_DOWN_ENERGY || k == GI_FLICKER_OUT8_ENERGY || k == GI_FLICKER_OUT32_ENERGY)
		return v[k] / fmax(v[GI_FLICKER_ENERGY], 1e-30);
	if (raw && (k == GI_FLICKER_OUT8 || k == GI_FLICKER_OUT32)) return v[k] / fmax(v[GI_FLICKER_VALID], 1);
	return v[k] / fmax(v[GI_FLICKER_COMPARED], 1);
}
// Mean and spread over seeds per combination; the change against the switch clear,
// paired by seed, with its t statistic.
enum { PORCH_COMBOS = 2 };
static void porchPrint(const char *label, const char *name, int seeds, double value[PORCH_COMBOS][16]) {
	printf("PORCH %-13s %-6s", label, name);
	for (int c = 0; c < PORCH_COMBOS; c++) {
		double mean = 0, var = 0, dm = 0, dv = 0;
		for (int s = 0; s < seeds; s++) { mean += value[c][s] / seeds; dm += (value[c][s] - value[0][s]) / seeds; }
		for (int s = 0; s < seeds; s++) {
			var += (value[c][s] - mean) * (value[c][s] - mean) / (seeds - 1);
			double d = value[c][s] - value[0][s] - dm;
			dv += d * d / (seeds - 1);
		}
		printf(" | try%d %.4g±%.2g", c, mean, sqrt(var));
		if (c) printf(" (%+.1f%% t=%+.1f)", 100 * dm / fmax(mean - dm, 1e-30), dv > 0 ? dm / sqrt(dv / seeds) : 0.);
	}
	printf("\n");
}
static void porchComparison(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                            GiPixelParams p, GiCell *cells, GiParams *gp) {
	const uint32_t side = gp->info[0], w = s->w, h = s->h, texels = w * h;
	const int seeds = getenv("GI_PORCH_SEEDS") ? atoi(getenv("GI_PORCH_SEEDS")) : 4;
	const int settle = 64, frames = getenv("GI_PORCH_FRAMES") ? atoi(getenv("GI_PORCH_FRAMES")) : 256;
	check(seeds >= 2 && seeds <= 16, "2 to 16 porch seeds");
	GiParams night = *gp;
	for (unsigned k = 0; k < 4; k++) night.sun[k] = 0;
	night.sky[0] = .004f; night.sky[1] = .005f; night.sky[2] = .012f; night.sky[3] = 0;
	bool railing = getenv("GI_PORCH_RAILING") != NULL, jitter = getenv("GI_PORCH_JITTER") != NULL;
	simd_float4x4 base = p.projection;
	porchScene(cells, side, railing);
	publish(g, cells, &night);
	check(g->current.areaLightCount == 0 && g->current.lightCount == 7, "porch publishes seven point torches");
	p.sun = (simd_float4){0};
	p.sky = (simd_float4){.004f, .005f, .012f, 0};
	p.settings = (simd_float4){1, 1, 2, 3};
	uint8_t *regions[PORCH_REGIONS];
	for (int r = 0; r < PORCH_REGIONS; r++) regions[r] = calloc(texels, 1);
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++) {
			uint32_t i = x + y * w;
			regions[0][i] = 1;
			regions[1][i] = x < w / 3;
			regions[2][i] = x >= w - w / 3;
			regions[3][i] = y < h / 4;
			regions[4][i] = y >= h - h / 4;
			regions[5][i] = x >= w / 3 && x < w - w / 3 && y >= h / 4 && y < h - h / 4;
		}
	// Find the shadow edges in a long average with both switches clear.
	float *settled = calloc(texels, sizeof(float));
	p.control = (simd_uint4){1, 2, 990000, 1};
	for (int f = 0; f < 192; f++) @autoreleasepool {
		p.control.z++;
		if (jitter) fixtureJitter(&p, base, f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "porch edge resolve");
		p.control.w = 0;
		float *frame = pixels(enc, s->output);
		if (f >= 64)
			for (uint32_t i = 0; i < texels; i++) settled[i] += .2126f * frame[4*i] + .7152f * frame[4*i+1] + .0722f * frame[4*i+2];
		free(frame);
	}
	unsigned edges = 0;
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++) {
			float lo = INFINITY, hi = 0;
			for (int dy = -1; dy <= 1; dy++)
				for (int dx = -1; dx <= 1; dx++) {
					int u = (int)x + dx, v = (int)y + dy;
					if (u < 0 || v < 0 || u >= (int)w || v >= (int)h) continue;
					lo = fminf(lo, settled[u + v * w]);
					hi = fmaxf(hi, settled[u + v * w]);
				}
			bool edge = hi > 1.5f * fmaxf(lo, 1e-6f);
			regions[6][x + y * w] = edge;
			regions[7][x + y * w] = !edge;
			edges += edge;
		}
	free(settled);
	printf("PORCH edge texels %u of %u\n", edges, texels);
	// [combination][seed][region or the raw image][counter]
	double (*t)[16][PORCH_REGIONS + 1][GI_FLICKER_IMAGE] = calloc(PORCH_COMBOS, sizeof *t);
	// The traced light itself on and off the shadow edges: [edge or flat][combination][seed].
	double rawMean[2][PORCH_COMBOS][16] = {};
	FlickerHistory hist[PORCH_REGIONS + 1];
	for (int r = 0; r <= PORCH_REGIONS; r++) hist[r] = (FlickerHistory){calloc(texels, 4), calloc(texels, 4)};
	for (int seed = 0; seed < seeds; seed++)
		for (int combo = 0; combo < PORCH_COMBOS; combo++) {
			p.control = (simd_uint4){1 | (combo & 1 ? GI_TRY_LIGHT_MEMORY : 0), 2,
			                         200000 + 10000 * seed, 1};
			for (int r = 0; r <= PORCH_REGIONS; r++) hist[r].ready = false, hist[r].frameMean = 0;
			for (int f = 0; f < settle + frames; f++) @autoreleasepool {
				p.control.z++;
				if (jitter) fixtureJitter(&p, base, f, 32, s->renderW, s->renderH);
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "porch resolve");
				p.control.w = 0;
				float *filtered = pixels(enc, s->output), *raw = pixels(enc, s->raw);
				double scratch[GI_FLICKER_IMAGE] = {};
				bool measured = f >= settle;
				for (int r = 0; r < PORCH_REGIONS; r++) {
					// Each region keeps the whole image's floor, as the meter does.
					flickerReplica(hist + r, filtered, NULL, texels, 0, regions[r], measured ? t[combo][seed][r] : scratch);
					if (r) hist[r].frameMean = hist[0].frameMean;
				}
				flickerReplica(hist + PORCH_REGIONS, raw, filtered, texels, 0, NULL, measured ? t[combo][seed][PORCH_REGIONS] : scratch);
				if (measured)
					for (uint32_t i = 0; i < texels; i++)
						rawMean[regions[6][i] ? 0 : 1][combo][seed] += (.2126 * raw[4*i] + .7152 * raw[4*i+1] + .0722 * raw[4*i+2]) / frames;
				free(filtered); free(raw);
			}
		}
	static const PorchMetric metrics[] = {{GI_FLICKER_ENERGY, "mean"}, {GI_FLICKER_UP25, "up25"}, {GI_FLICKER_UP50, "up50"},
	                                      {GI_FLICKER_UP100, "up100"}, {GI_FLICKER_DOWN25, "down25"}, {GI_FLICKER_DOWN50, "down50"},
	                                      {GI_FLICKER_UP_ENERGY, "upE"}, {GI_FLICKER_MAX_JUMP, "max"}};
	static const PorchMetric rawMetrics[] = {{GI_FLICKER_ENERGY, "mean"}, {GI_FLICKER_UP25, "up25"}, {GI_FLICKER_OUT8, "out8"},
	                                         {GI_FLICKER_OUT32, "out32"}, {GI_FLICKER_OUT8_ENERGY, "out8E"}, {GI_FLICKER_OUT32_ENERGY, "out32E"}};
	printf("PORCH %s%s seeds=%d settle=%d frames=%d grid=%ux%u (try bit 1 = light memory)\n", railing ? "railing" : "open", jitter ? " jittered" : "",
	       seeds, settle, frames, w, h);
	for (int r = 0; r <= PORCH_REGIONS; r++) {
		const PorchMetric *list = r < PORCH_REGIONS ? metrics : rawMetrics;
		size_t count = r < PORCH_REGIONS ? sizeof metrics / sizeof *metrics : sizeof rawMetrics / sizeof *rawMetrics;
		char label[32];
		snprintf(label, sizeof label, r < PORCH_REGIONS ? "filtered/%s" : "raw/all", r < PORCH_REGIONS ? porchRegionNames[r] : "");
		for (size_t m = 0; m < count; m++) {
			double value[PORCH_COMBOS][16];
			for (int c = 0; c < PORCH_COMBOS; c++)
				for (int sd = 0; sd < seeds; sd++) value[c][sd] = porchValue(t[c][sd][r], list[m].counter, r == PORCH_REGIONS);
			porchPrint(label, list[m].name, seeds, value);
		}
	}
	for (int r = 0; r < 2; r++) {
		double value[PORCH_COMBOS][16];
		unsigned count = 0;
		for (uint32_t i = 0; i < texels; i++) count += regions[6 + r][i];
		for (int c = 0; c < PORCH_COMBOS; c++)
			for (int sd = 0; sd < seeds; sd++) value[c][sd] = rawMean[r][c][sd] / fmax(count, 1);
		porchPrint(r ? "raw/flat" : "raw/edge", "mean", seeds, value);
	}
	for (int r = 0; r <= PORCH_REGIONS; r++) { free(hist[r].previous); free(hist[r].mean); }
	for (int r = 0; r < PORCH_REGIONS; r++) free(regions[r]);
	free(t);
}
