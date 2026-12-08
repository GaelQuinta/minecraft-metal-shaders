// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_WEATHER=<table>: the sky, sun (or moon) and light direction of a dusk, a dawn or a storm, frame by frame, through the
// native resolve and compute filter. The table comes from Weather.java, which runs the mod's own ShadeSky as the game
// does (the moon taking over from the sun, its phase, rain and thunder moving 0.01 a tick, the shadow pass's quantised
// direction), so the inputs are the game's, not a model of them. The open scene with one torch (steady.h) is lit by them:
// the right of the wall by the sky and the light, the left by the torch.
//   resets   neither the CPU rule (giPixelLightingChanged on every frame of the table, with giSteadyHistoryLimit's trace)
//            nor the GPU run restarts the history at any frame: the moon swaps in while no light shines, rain and thunder
//            ramp, and the night sky's step where the sun's scattering ends (sun height -0.22, 15% under a new moon) is
//            left to the steady limit instead of restarting every texel
//   lamps    lamp-lit texels (under a fifth of their light from sky and light at the table's brightest frame) keep a mean
//            history of at least GI_WEATHER_LAMP_HISTORY (64) frames, twice a moving camera's on every frame after the settle
//   lag      at sample frames spread over the table's changes, per region (sky-lit over 90% daylight share, lamp-lit under
//            20%), the mean filtered brightness against held runs at that frame's inputs (the light it should have): within
//            4% or 8 frames' worth of the change over the 12 frames before, whichever is more, plus 1% and the noise;
//            printed in frames too
//   step     the largest single-frame sky step (over 5%) printed with the sky-lit residual 1, 8, 16 and 32 frames after it
// GI_WEATHER_SEEDS (default 2) runs of the table; GI_WEATHER_SAMPLES (default 8) sample frames. GI_STEADY=global gives
// every texel the one global steady limit in the table's runs, which lamps then fails (lamp-lit texels drop to 8 frames).
typedef struct {
	float sunY, rain, thunder;
	simd_float4 sky, sun, dir;
} WeatherFrame;

static WeatherFrame *weatherLoad(const char *path, int *count, char *kind, size_t kindLength) {
	FILE *file = fopen(path, "r");
	check(file != NULL, "GI_WEATHER: open the table (java Weather ... > table)");
	char line[512];
	int frames = 0, n = 0;
	double fps = 0;
	int phase = 0;
	check(fgets(line, sizeof line, file) && sscanf(line, "# %31s fps=%lf phase=%d frames=%d", kind, &fps, &phase, &frames) == 4 && frames > 64,
	      "GI_WEATHER: a table from Weather.java");
	(void)kindLength;
	WeatherFrame *t = calloc((size_t)frames, sizeof *t);
	while (n < frames && fgets(line, sizeof line, file)) {
		int i;
		WeatherFrame *f = t + n;
		float v[12];
		if (sscanf(line, "%d %f %f %f %f %f %f %f %f %f %f %f %f", &i, &v[0], &v[1], &v[2], &v[3], &v[4], &v[5], &v[6], &v[7], &v[8], &v[9],
		           &v[10], &v[11]) != 13)
			continue;
		f->sunY = v[0];
		f->sky = (simd_float4){v[1], v[2], v[3], 0};
		f->sun = (simd_float4){v[4], v[5], v[6], 0};
		f->dir = (simd_float4){v[7], v[8], v[9], 0};
		f->rain = v[10];
		f->thunder = v[11];
		n++;
	}
	fclose(file);
	check(n == frames, "GI_WEATHER: every frame of the table read");
	printf("WEATHER %s: %d frames at %.0f frames a second, moon phase %d\n", path, n, fps, phase);
	*count = n;
	return t;
}

// The frame's inputs; sun.w (the window-sun mode) and lightDir.w (mirrors) stay as the caller set them.
static void weatherApply(const WeatherFrame *f, GiPixelParams *p) {
	p->sky.xyz = f->sky.xyz;
	p->sun.xyz = f->sun.xyz;
	p->lightDir.xyz = f->dir.xyz;
}

static float weatherSkyStep(const WeatherFrame *t, int f) {
	float worst = 0;
	for (int k = 0; k < 3; k++) {
		float a = t[f - 1].sky[k], b = t[f].sky[k], peak = fmaxf(a, b), d = fabsf(a - b);
		if (d > 1e-4f) worst = fmaxf(worst, d / peak);
	}
	return worst;
}

// The mean over the region's texels of a per-texel luminance.
static double weatherRegionMean(const float *v, const uint8_t *region, uint32_t texels, uint8_t bit) {
	double sum = 0;
	unsigned n = 0;
	for (uint32_t i = 0; i < texels; i++)
		if (region[i] & bit) sum += v[i], n++;
	return n ? sum / n : 0;
}

// steady.h's open scene with its torch closed into a room on the left: a partition at x = 10 from the floor to a roof at
// y = 12, from the wall to the camera, so the left of the wall is lit by the torch and the right by the sky and the light
// even at night, when the torch outshines a new moon's light more than a hundred times.
static void weatherScene(GiCell *cells, uint32_t n) {
	steadyDawnScene(cells, n);
	for (uint32_t z = 7; z <= 16; z++)
		for (uint32_t y = 7; y <= 12; y++)
			for (uint32_t x = 5; x <= 10; x++) {
				if (x != 10 && y != 12) continue;
				GiCell *c = cells + giIndex(x, y, z, n);
				if (c->emission[0] > 0) continue;
				memset(c, 0, sizeof *c);
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .8f;
				c->albedo[3] = 1;
			}
	for (uint32_t z = 7; z <= 16; z++)
		for (uint32_t y = 7; y < 12; y++)
			for (uint32_t x = 6; x < 10; x++) cells[giIndex(x, y, z, n)].sky[0] = 0;
}

static void weatherCheck(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                         GiParams *gp) {
	char kind[32] = "";
	int frames = 0;
	WeatherFrame *t = weatherLoad(getenv("GI_WEATHER"), &frames, kind, sizeof kind);
	const int seeds = getenv("GI_WEATHER_SEEDS") ? atoi(getenv("GI_WEATHER_SEEDS")) : 2;
	const int samples = getenv("GI_WEATHER_SAMPLES") ? atoi(getenv("GI_WEATHER_SAMPLES")) : 8;
	const float lampHistory = getenv("GI_WEATHER_LAMP_HISTORY") ? (float)atof(getenv("GI_WEATHER_LAMP_HISTORY")) : 64;
	check(seeds >= 2 && seeds <= 8 && samples >= 1 && samples <= 32, "GI_WEATHER run sizes");
	const uint32_t side = gp->info[0], texels = s->w * s->h;
	int failures = 0;
	giTrialsWithheld = 0;

	// resets, CPU: the resolve's own rules over every frame of the table.
	{
		GiPixel *c = calloc(1, sizeof *c);
		int resets = 0, firstReset = -1, below32 = 0;
		float lowest = 320;
		for (int f = 0; f < frames; f++) {
			GiPixelParams q = {0};
			weatherApply(t + f, &q);
			float limit = giSteadyHistoryLimit(c, &q);
			bool reset = !c->hasLighting || giPixelLightingChanged(c, &q);
			if (reset && f) {
				resets++;
				if (firstReset < 0) firstReset = f;
			}
			if (f) lowest = fminf(lowest, limit), below32 += limit < 32;
			giSteadyRemember(c, &q, reset);
			c->previousSun = q.sun;
			c->previousSky = q.sky;
			c->previousLightDir = q.lightDir;
			c->hasLighting = 1;
		}
		free(c);
		printf("WEATHER resets (CPU rule): %d", resets);
		if (firstReset >= 0)
			printf(" (first at frame %d, sun height %.4f, sky step %.1f%%)", firstReset, t[firstReset].sunY, 100 * weatherSkyStep(t, firstReset));
		printf(" | steady limit: lowest %.1f, %d frames under 32 | %s\n", lowest, below32, resets ? "FAIL" : "ok");
		failures += resets != 0;
	}

	// The largest single-frame sky step, and the sample frames: spread evenly over the frames where the inputs change,
	// at least 64 frames in and 40 frames clear of a step over 5% and of the table's ends.
	int stepFrame = -1;
	float stepSize = 0;
	for (int f = 1; f < frames; f++) {
		float d = weatherSkyStep(t, f);
		if (d > stepSize) stepSize = d, stepFrame = f;
	}
	if (stepSize < .05f) stepFrame = -1;
	const int delta = 12;
	int *changing = calloc((size_t)frames, sizeof(int)), candidates = 0;
	for (int f = 64; f < frames - 40; f++) {
		bool moves = false;
		for (int k = 0; k < 3; k++) {
			float a = t[f - 1].sky[k], b = t[f + 1].sky[k], c = t[f - 1].sun[k], d = t[f + 1].sun[k];
			moves |= fabsf(a - b) > 1e-6f * fmaxf(a, b) || fabsf(c - d) > 1e-6f * fmaxf(c, d);
		}
		if (moves && (stepFrame < 0 || abs(f - stepFrame) > 40)) changing[candidates++] = f;
	}
	check(candidates >= samples, "GI_WEATHER: the table changes over enough frames to sample");
	int *sampleFrame = calloc((size_t)samples, sizeof(int));
	for (int k = 0; k < samples; k++) sampleFrame[k] = changing[(int)((k + .5) * candidates / samples)];
	free(changing);

	weatherScene(cells, side);
	GiParams world = *gp;
	for (int k = 0; k < 3; k++) world.sun[k] = t[0].sun[k], world.dir[k] = t[0].dir[k];
	publish(g, cells, &world);
	p.settings = (simd_float4){1, 1, 2, 3};
	const simd_float4x4 base = p.projection;

	// The light each texel should have at a frame's inputs: a held run there.
	GiPixelParams unlit = p;
	unlit.sky = unlit.sun = (simd_float4){0};
	float *lamp = steadyHeldLight(s, g, enc, scene, depth, unlit, base, 810000u, 64);
	int brightest = 0;
	float brightestLight = 0;
	for (int f = 0; f < frames; f++) {
		float l = steadyLuma((float *)&t[f].sky) + steadyLuma((float *)&t[f].sun);
		if (l > brightestLight) brightestLight = l, brightest = f;
	}
	GiPixelParams q = p;
	weatherApply(t + brightest, &q);
	float *bright = steadyHeldLight(s, g, enc, scene, depth, q, base, 811000u, 64);
	uint8_t *lampLit = calloc(texels, 1);
	unsigned lampTexels = 0;
	for (uint32_t i = 0; i < texels; i++)
		if (bright[i] > 0 && (bright[i] - lamp[i]) < .2f * bright[i]) lampLit[i] = 1, lampTexels++;
	float **truth = calloc((size_t)samples * 2, sizeof(float *));
	for (int k = 0; k < samples; k++)
		for (int j = 0; j < 2; j++) {
			q = p;
			weatherApply(t + sampleFrame[k] + (j - 1) * delta, &q);
			truth[2 * k + j] = steadyHeldLight(s, g, enc, scene, depth, q, base, 812000u + 3001u * (uint32_t)(3 * k + j), 64);
		}
	static const int after[4] = {1, 8, 16, 32};
	float *stepTruth[4] = {0};
	if (stepFrame >= 0)
		for (int j = 0; j < 4; j++)
			if (stepFrame + after[j] < frames) {
				q = p;
				weatherApply(t + stepFrame + after[j], &q);
				stepTruth[j] = steadyHeldLight(s, g, enc, scene, depth, q, base, 813000u + 17u * (uint32_t)j, 64);
			}

	// The table through the resolve, after a settle at its first frame.
	const int settle = 352;
	float *sampled = calloc((size_t)samples * seeds * texels, sizeof(float)), *stepped = calloc((size_t)4 * seeds * texels, sizeof(float));
	double lampLowest = 1e30, lampSum = 0;
	int gpuResets = 0, lampLowestAt = -1;
	for (int seed = 0; seed < seeds; seed++) {
		q = p;
		// GI_STEADY=global: the one global steady limit for every texel (GI_STEADY_GLOBAL), to show what lamps catches.
		q.control = (simd_uint4){1u | (getenv("GI_STEADY") && !strcmp(getenv("GI_STEADY"), "global") ? GI_STEADY_GLOBAL : 0u), 2,
		                         820000u + 100003u * (uint32_t)seed, 1};
		for (int f = -settle; f < frames; f++) @autoreleasepool {
			q.control.z++;
			weatherApply(t + (f < 0 ? 0 : f), &q);
			fixtureJitter(&q, base, (unsigned)(f + settle), 32, s->renderW, s->renderH);
			if (f > 0 && giPixelLightingChanged(s, &q)) gpuResets++;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &q) == 3, "weather resolve");
			q.control.w = 0;
			if (f < 0) continue;
			float *history = pixels(enc, s->filter.color[s->filter.read]);
			double age = 0;
			for (uint32_t i = 0; i < texels; i++)
				if (lampLit[i]) age += history[4 * i + 3];
			age /= fmax(lampTexels, 1);
			if (age < lampLowest) lampLowest = age, lampLowestAt = f;
			lampSum += age / frames / seeds;
			free(history);
			int k = -1;
			for (int j = 0; j < samples; j++)
				if (sampleFrame[j] == f) k = j;
			int a = -1;
			for (int j = 0; j < 4; j++)
				if (stepFrame >= 0 && f == stepFrame + after[j]) a = j;
			if (k < 0 && a < 0) continue;
			float *filtered = pixels(enc, s->output);
			float *into = k >= 0 ? sampled + ((size_t)k * seeds + seed) * texels : stepped + ((size_t)a * seeds + seed) * texels;
			for (uint32_t i = 0; i < texels; i++) into[i] = filtered[4 * i + 3] > 0 ? steadyLuma(filtered + 4 * i) : 0;
			free(filtered);
		}
	}
	printf("WEATHER resets (GPU run): %d over %d seeds | %s\n", gpuResets, seeds, gpuResets ? "FAIL" : "ok");
	failures += gpuResets != 0;
	bool lampsOk = lampTexels == 0 || lampLowest >= lampHistory;
	printf("WEATHER lamps %u texels: mean history %.1f over the run, lowest %.1f (frame %d, sun height %.4f) | %s\n", lampTexels, lampSum,
	       lampLowest, lampLowestAt, lampLowestAt >= 0 ? t[lampLowestAt].sunY : 0, lampsOk ? "ok" : "FAIL");
	failures += !lampsOk;

	// lag per sample and region.
	uint8_t *region = calloc(texels, 1);
	static const char *names[2] = {"sky-lit", "lamp-lit"};
	for (int k = 0; k < samples; k++) {
		const int f = sampleFrame[k];
		const float *at = truth[2 * k + 1];
		unsigned members[2] = {0};
		for (uint32_t i = 0; i < texels; i++) {
			region[i] = 0;
			if (at[i] <= 0) continue;
			float share = (at[i] - lamp[i]) / at[i];
			region[i] = share > .9f ? 1 : share < .2f ? 2 : 0;
			if (region[i]) members[region[i] - 1]++;
		}
		for (int r = 0; r < 2; r++) {
			if (members[r] < 16) continue;
			const uint8_t bit = (uint8_t)(1u << r);
			double expected = weatherRegionMean(at, region, texels, bit);
			// The rate the history has been following: over the frames before the sample (a central difference reads a ramp's
			// end, where the light stops changing, as slower than what the history lags behind).
			double slope = (expected - weatherRegionMean(truth[2 * k], region, texels, bit)) / delta;
			double lag[8], mean = 0, m2 = 0;
			for (int seed = 0; seed < seeds; seed++) {
				lag[seed] = 1 - weatherRegionMean(sampled + ((size_t)k * seeds + seed) * texels, region, texels, bit) / fmax(expected, 1e-12);
				mean += lag[seed] / seeds;
				m2 += lag[seed] * lag[seed] / seeds;
			}
			double noise = sqrt(fmax(m2 - mean * mean, 0) / (seeds - 1));
			double rate = fabs(slope) / fmax(expected, 1e-12);
			double allowed = fmax(.04, 8 * rate) + .01 + 3 * noise;
			bool ok = fabs(mean) <= allowed;
			printf("WEATHER lag frame %5d (sun height %+.4f, rain %.2f thunder %.2f) %-8s %5u texels: light %.4g changing %+.3f%% a frame, "
			       "lag %+.2f%% ±%.2f (%+.1f frames), allowed %.2f%% | %s\n", f, t[f].sunY, t[f].rain, t[f].thunder, names[r], members[r], expected,
			       100 * slope / fmax(expected, 1e-12), 100 * mean, 100 * noise, rate > 1e-5 ? mean / (slope / fmax(expected, 1e-12)) : 0, 100 * allowed,
			       ok ? "ok" : "FAIL");
			failures += !ok;
		}
	}
	if (stepFrame >= 0) {
		printf("WEATHER step: the sky changes by %.1f%% at frame %d (sun height %.4f); sky-lit residual after", 100 * stepSize, stepFrame, t[stepFrame].sunY);
		for (int j = 0; j < 4; j++) {
			if (!stepTruth[j]) continue;
			unsigned members = 0;
			for (uint32_t i = 0; i < texels; i++) {
				region[i] = stepTruth[j][i] > 0 && (stepTruth[j][i] - lamp[i]) > .9f * stepTruth[j][i];
				members += region[i];
			}
			double expected = weatherRegionMean(stepTruth[j], region, texels, 1), lag = 0;
			for (int seed = 0; seed < seeds; seed++)
				lag += (1 - weatherRegionMean(stepped + ((size_t)j * seeds + seed) * texels, region, texels, 1) / fmax(expected, 1e-12)) / seeds;
			printf(" %d: %+.2f%%", after[j], 100 * lag);
		}
		printf("\n");
	}
	for (int k = 0; k < samples * 2; k++) free(truth[k]);
	for (int j = 0; j < 4; j++) free(stepTruth[j]);
	free(truth); free(sampled); free(stepped); free(region); free(lampLit); free(lamp); free(bright); free(sampleFrame); free(t);
	printf("%s weather: %d failure(s)\n", failures ? "FAIL" : "PASS", failures);
	check(failures == 0, "the traced light follows dusk, dawn, the moon and the weather without restarting history or lagging");
}
