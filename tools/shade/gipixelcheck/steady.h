// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_STEADY_SKY=1: the compute filter's per-texel steady history limit under a changing sky.
//
// While the sky or sun changes, giSteadyHistoryLimit shortens the history of still texels so that light following the
// sky lags by at most about 4%. The filter divides that limit by each texel's own daylight share (the share of its
// traced light that the sky and sun carry, which the tracer stores beside the radiance), never by less than
// GI_STEADY_SHARE_FLOOR, so lamplight indoors keeps its long history at dawn. GI_STEADY_GLOBAL (GI_STEADY=global in
// the replay) keeps the one global limit for comparison. Four checks, each at the sky ramp GI_STEADY_RAMP (default
// 0.2% a frame, a fast dawn):
//   identical  under a held sky the global limit is 320 and per texel changes nothing: every filtered frame is the
//              same bit for bit with GI_STEADY_GLOBAL set and clear
//   room       the railed porch's torches closed into a room, without and with a one-block opening in its roof, keeps
//              its specks (specks.h's count at 50%) under the ramp within 1.25 times its specks under a held sky, plus
//              the allowance and the noise; the global limit's count is printed beside it
//   lag        an open scene with one torch at dawn: per region of the wall (sky-lit, mixed, lamp-lit by the held
//              daylight share halfway through) the mean filtered brightness against the light it should have, E + D * k(f) (lamplight
//              E and daylight D from held runs with and without the sky, k the ramp). Sky-lit texels lag within half a
//              point of the global limit's lag; elsewhere the longer history adds at most the 4% of brightness that the
//              global limit allows light following the sky, plus noise
//   share      in the same run, the share each texel's limit is computed from: its mean against the true share per
//              region, and how much the resulting limit varies from frame to frame
// The global limit follows the lag a history would have behind the sky, sun and light direction over many frames, so
// that inputs the game moves in steps get the limit of their average rate (GI_STEADY_PER_FRAME, GI_STEADY_RATE=frame in
// the replay, takes it from each frame's change alone, as before). The game's sky moves every two or three frames and
// its shadow-map light direction in 0.1 degree steps, about every 40 frames at 120 frames a second. At 30, 60 and 120
// frames a second (a fast dawn of 12% a second, the sky stepping once a tick; the day's sun, stepping every 0.1 degree):
//   limits     (no GPU) the history a still daylit texel keeps under the stepped sky and direction is at least 0.9 times
//              that under the smooth change at the same rate, and the smooth change's limit is the per-frame rule's within
//              5% and a frame; a held sky and sun give exactly 320; a jump beyond the bound (sky x1.25, direction 0.05
//              radian) gives 8 on its own frame. The traces of those jumps and of small ones are printed
//   unchanged  under a held sky every filtered frame is the same bit for bit with GI_STEADY_PER_FRAME set and clear
//   stepped    the room with an opening keeps its specks under the tick-stepped sky within 1.25 times those under the
//              smooth one; in the open scene the sky-lit texels lag within half a point of the smooth sky's lag and
//              within the 4% bound; with the sun on the wall and its direction turning in steps, sun-lit texels lag
//              within half a point of a smoothly turning sun and within 4%. The per-frame rule's figures are printed
// GI_STEADY_SEEDS (default 3) independent runs of each. GI_STEADY_PARTS picks parts by letter (default "rds"): r the
// limit's own checks and the two rooms with their stepped specks, d the open scene's lag under the dawn sky and its
// stepped sky, s the turning sun. run.sh runs the three side by side; a part's runs and results do not depend on the others.
static float steadyLuma(const float *rgba) { return .2126f * rgba[0] + .7152f * rgba[1] + .0722f * rgba[2]; }

// How the sky and the light direction move over a run. The sky scales by (1 + skyRate)^n and the direction turns by
// sunRate radian a frame, n being the frame or, with a period, the frame of the last step (a step every `period` frames,
// which may be fractional, by that many frames' worth). From jumpFrame on (when > 0) the sky is also scaled by skyJump
// and the direction turned sunJump further. The direction is dir cos(a) + toward sin(a); a zero dir leaves it alone.
typedef struct {
	double skyRate, skyPeriod, sunRate, sunPeriod;
	int jumpFrame;
	double skyJump, sunJump;
	simd_float3 dir, toward;
} SteadyMotion;
static double steadyStepped(double period, int f) { return period > 0 ? period * floor(f / period) : f; }
static double steadySkyScale(const SteadyMotion *m, int f) {
	return pow(1 + m->skyRate, steadyStepped(m->skyPeriod, f)) * (m->jumpFrame > 0 && f >= m->jumpFrame && m->skyJump > 0 ? m->skyJump : 1);
}
static double steadySunAngle(const SteadyMotion *m, int f) {
	return m->sunRate * steadyStepped(m->sunPeriod, f) + (m->jumpFrame > 0 && f >= m->jumpFrame ? m->sunJump : 0);
}
static void steadyMove(const SteadyMotion *m, int f, simd_float4 sky, GiPixelParams *p) {
	p->sky.xyz = sky.xyz * (float)steadySkyScale(m, f);
	if (simd_length_squared(m->dir) > 0) {
		double a = steadySunAngle(m, f);
		p->lightDir.xyz = m->dir * (float)cos(a) + m->toward * (float)sin(a);
	}
}
// The motion's direction basis for a direction `middle` at angle `at`, turning toward `toward` (perpendicular to it).
static void steadyAim(SteadyMotion *m, simd_float3 middle, simd_float3 toward, double at) {
	m->dir = middle * (float)cos(at) - toward * (float)sin(at);
	m->toward = middle * (float)sin(at) + toward * (float)cos(at);
}

// The porch with its railing (porch.h: torches behind the railing, so most of the wall sees them past an edge or by a
// bounce, the flicker that specks count) closed into a room: side walls, a roof and a back wall behind the camera.
// opening: one block of the roof open to the sky.
static void steadyRoomScene(GiCell *cells, uint32_t n, bool opening) {
	porchScene(cells, n, true);
	static const float stone[3] = {.5f, .5f, .5f};
	for (uint32_t z = 7; z <= 21; z++)
		for (uint32_t y = 5; y <= 13; y++)
			for (uint32_t x = 1; x <= 19; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool hole = opening && x == 10 && y == 13 && z == 14;
				if ((x == 1 || x == 19 || y == 13 || z == 21) && !hole) {
					memset(c, 0, sizeof *c);
					c->albedo[0] = stone[0]; c->albedo[1] = stone[1]; c->albedo[2] = stone[2]; c->albedo[3] = 1;
				} else if (c->albedo[3] == 0) c->sky[0] = hole ? 1 : opening ? .5f : 0;
			}
}
// check.m's open scene (floor, two side walls, the receiver wall, open sky) with one torch near the left wall: the right
// of the wall is lit by the sky alone, the left mostly by the torch.
static void steadyDawnScene(GiCell *cells, uint32_t n) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (uint32_t z = 0; z < n; z++)
		for (uint32_t y = 0; y < n; y++)
			for (uint32_t x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				if (y <= 6 || x == 5 || x == 15 || z == 6) {
					c->albedo[0] = .8f;
					c->albedo[1] = c->albedo[2] = y <= 6 ? .02f : .8f;
					c->albedo[3] = 1;
					c->sky[0] = 0;
				}
			}
	// A fin out of the wall shades its right half from the torch.
	for (uint32_t y = 7; y <= 11; y++)
		for (uint32_t z = 7; z <= 8; z++) {
			GiCell *c = cells + giIndex(9, y, z, n);
			c->albedo[0] = c->albedo[1] = c->albedo[2] = .8f; c->albedo[3] = 1; c->sky[0] = 0;
		}
	GiCell *torch = cells + giIndex(7, 8, 8, n);
	torch->emission[0] = 2.09f; torch->emission[1] = 1.25f; torch->emission[2] = .5f;
}

typedef struct {
	SpeckTotals specks;
	double mean[4], expected[4], share[4], truth[4], limitSpread[4];
} SteadyRun;
enum { STEADY_REGIONS = 4 };
static const char *steadyRegionNames[STEADY_REGIONS] = {"all", "sky-lit", "mixed", "lamp-lit"};

// The light a run's texels should have, a + b k + c (angle - middle), k the sky's scale and angle the direction's turn at
// the frame (b or c NULL: no such term), measured per region; a NULL skips the lag and share statistics.
typedef struct {
	const float *a, *b, *c;
	double middle;
	const uint8_t *region;
} SteadyTruth;

// One run from a reset under a motion, specks counted after `preroll` frames, the settle and the reference window.
static void steadyRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                      simd_float4x4 base, uint32_t control, uint32_t seed, const SteadyMotion *motion, int preroll, int measured,
                      const SteadyTruth *truth, float limitFloor, SteadyRun *out, uint64_t *hashes) {
	const uint32_t texels = s->w * s->h;
	const simd_float4 sky = p.sky;
	const bool stats = truth && truth->a;
	const uint8_t *region = stats ? truth->region : NULL;
	SpeckMeter m;
	speckMeterOpen(&m, s->w, s->h, 1, SPECK_REFERENCE);
	memset(out, 0, sizeof *out);
	double count[STEADY_REGIONS] = {0}, shareCount[STEADY_REGIONS] = {0};
	float *limitSum = stats ? calloc(texels, sizeof(float)) : NULL, *limitSquares = stats ? calloc(texels, sizeof(float)) : NULL;
	int limitFrames = 0;
	p.control = (simd_uint4){control, 2, seed, 1};
	const int frames = preroll + SPECK_SETTLE + SPECK_REFERENCE + measured;
	for (int f = 0; f < frames; f++) @autoreleasepool {
		p.control.z++;
		const double k = steadySkyScale(motion, f), angle = steadySunAngle(motion, f);
		steadyMove(motion, f, sky, &p);
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		// The global limit this frame's filter is given (giSteadyHistoryLimit only reads the state).
		const float global = giSteadyHistoryLimit(s, &p);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "steady-sky resolve");
		p.control.w = 0;
		float *filtered = pixels(enc, s->output);
		if (hashes) {
			uint64_t h = 1469598103934665603ull;
			const uint8_t *b = (const uint8_t *)filtered;
			for (size_t i = 0; i < (size_t)texels * 16; i++) h = (h ^ b[i]) * 1099511628211ull;
			hashes[f] = h;
		}
		if (f >= preroll + SPECK_SETTLE) {
			if (!speckMeterReferenced(&m)) speckMeterReference(&m, f, filtered);
			else {
				float *raw = pixels(enc, s->raw);
				speckMeterMeasure(&m, f, filtered, raw, &out->specks);
				free(raw);
			}
		}
		if (stats && f >= frames - measured) {
			// The history's own daylight share and the limit it gives, as gi_filter_temporal computes them.
			float *color = pixels(enc, s->filter.color[s->filter.read]), *moments = pixels(enc, s->filter.moments[s->filter.read]);
			for (uint32_t i = 0; i < texels; i++) {
				if (filtered[4 * i + 3] <= 0 || !region[i]) continue;
				float daylight = truth->b ? truth->b[i] * (float)k : 0;
				float L = steadyLuma(filtered + 4 * i), expected = truth->a[i] + daylight + (truth->c ? truth->c[i] * (float)(angle - truth->middle) : 0);
				float mean = steadyLuma(color + 4 * i), share = fminf(fmaxf((moments[4 * i + 3] + 1e-6f) / (mean + 1e-6f), 0), 1);
				float limit = global >= 320 ? 320 : fminf(320, global / fmaxf(fminf(1, 1.25f * share), limitFloor)); // GI_STEADY_SHARE_MARGIN
				limitSum[i] += limit;
				limitSquares[i] += limit * limit;
				for (int r = 0; r < STEADY_REGIONS; r++) {
					if (!(region[i] & (1u << r))) continue;
					out->mean[r] += L;
					out->expected[r] += expected;
					out->share[r] += share;
					out->truth[r] += daylight / fmaxf(expected, 1e-9f);
					count[r]++;
				}
			}
			limitFrames++;
			free(color);
			free(moments);
		}
		free(filtered);
	}
	speckMeterTotals(&m, &out->specks);
	speckMeterClose(&m);
	if (stats) {
		// The limit's spread over frames, relative to its mean, averaged over the texels of each region.
		for (uint32_t i = 0; i < texels; i++) {
			if (!region[i] || limitSum[i] <= 0) continue;
			double mean = limitSum[i] / limitFrames, var = fmax(limitSquares[i] / limitFrames - mean * mean, 0);
			for (int r = 0; r < STEADY_REGIONS; r++)
				if (region[i] & (1u << r)) out->limitSpread[r] += sqrt(var) / mean, shareCount[r]++;
		}
		for (int r = 0; r < STEADY_REGIONS; r++) {
			double c = fmax(count[r], 1);
			out->mean[r] /= c; out->expected[r] /= c; out->share[r] /= c; out->truth[r] /= c;
			out->limitSpread[r] /= fmax(shareCount[r], 1);
		}
		free(limitSum);
		free(limitSquares);
	}
}

// The mean filtered luminance per texel over `frames` frames of a held sky, after the history has settled.
static float *steadyHeldLight(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                              simd_float4x4 base, uint32_t seed, int frames) {
	const uint32_t texels = s->w * s->h;
	float *sum = calloc(texels, sizeof(float));
	p.control = (simd_uint4){1, 2, seed, 1};
	for (int f = 0; f < 352 + frames; f++) @autoreleasepool {
		p.control.z++;
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "held-sky resolve");
		p.control.w = 0;
		if (f < 352) continue;
		float *filtered = pixels(enc, s->output);
		for (uint32_t i = 0; i < texels; i++) sum[i] += (filtered[4 * i + 3] > 0 ? steadyLuma(filtered + 4 * i) : 0) / frames;
		free(filtered);
	}
	return sum;
}

// The mean over seeds of a per-run value, and the standard error of that mean.
static void steadyMean(const double *v, int seeds, double *mean, double *noise) {
	double m = 0, m2 = 0;
	for (int i = 0; i < seeds; i++) m += v[i] / seeds, m2 += v[i] * v[i] / seeds;
	*mean = m;
	*noise = sqrt(fmax(m2 - m * m, 0) / (seeds - 1));
}
static void steadySpecks(SpeckTotals *t, int seeds, double *mean, double *noise) {
	double v[16];
	for (int i = 0; i < seeds; i++) v[i] = t[i].specks[1];
	steadyMean(v, seeds, mean, noise);
}
static void steadyLag(const SteadyRun *runs, int seeds, int region, double *lag, double *noise) {
	double v[16];
	for (int i = 0; i < seeds; i++) v[i] = 1 - runs[i].mean[region] / fmax(runs[i].expected[region], 1e-12);
	steadyMean(v, seeds, lag, noise);
}

// limits: giSteadyHistoryLimit under a motion without the GPU, as mc_gipixel_resolve calls it (a lighting change resets the
// history and restarts the remembered values), and the history a still daylit texel keeps: one more a frame, never
// above the limit.
static void steadySimulate(const SteadyMotion *m, simd_float4 sky, simd_float4 sun, int frames, bool perFrame, float *limit, float *history) {
	GiPixel *t = calloc(1, sizeof *t);
	float h = 1;
	for (int f = 0; f < frames; f++) {
		GiPixelParams p = {0};
		p.sun = sun;
		p.lightDir = (simd_float4){0, 1, 0, 0};
		steadyMove(m, f, sky, &p);
		p.control.x = perFrame ? GI_STEADY_PER_FRAME : 0;
		limit[f] = giSteadyHistoryLimit(t, &p);
		bool reset = !t->hasLighting || giPixelLightingChanged(t, &p);
		h = reset ? 1 : fminf(h + 1, limit[f]);
		history[f] = h;
		giSteadyRemember(t, &p, reset);
		t->previousSun = p.sun;
		t->previousSky = p.sky;
		t->previousLightDir = p.lightDir;
		t->hasLighting = 1;
	}
	free(t);
}
static double steadyAverage(const float *v, int from, int to) {
	double sum = 0;
	for (int f = from; f < to; f++) sum += v[f];
	return sum / (to - from);
}
static const double steadyFps[3] = {30, 60, 120};
static const double steadyDawn = .12;                              // the sky's rise a second: 0.2% a frame at 60
static const double steadySunSpeed = 2 * M_PI / 24000 * 20;        // radian a second, the day's sun
static const double steadySunStep = .1 * M_PI / 180;               // ShadowConfig.SUN_STEP_DEGREES

static int steadyLimits(simd_float3 dir, simd_float3 toward) {
	const simd_float4 sky = {.2f, .25f, .4f, 0}, sun = {2, 2, 2, 0};
	enum { FRAMES = 6000 };
	float *limit[4], *history[4];
	for (int k = 0; k < 4; k++) limit[k] = malloc(FRAMES * sizeof(float)), history[k] = malloc(FRAMES * sizeof(float));
	int failures = 0;
	// Stepped against smooth at each frame rate, and a falling sky at 60.
	for (int kind = 0; kind < 3; kind++)
		for (int fi = 0; fi < 3; fi++) {
			if (kind == 2 && fi != 1) continue;
			const double F = steadyFps[fi];
			SteadyMotion smooth = {0}, stepped;
			if (kind == 1) {
				smooth.sunRate = steadySunSpeed / F;
				smooth.dir = dir;
				smooth.toward = toward;
			} else smooth.skyRate = (kind ? -1 : 1) * steadyDawn / F;
			stepped = smooth;
			if (kind == 1) stepped.sunPeriod = steadySunStep / smooth.sunRate;
			else stepped.skyPeriod = F / 20;
			const SteadyMotion *motions[4] = {&smooth, &stepped, &smooth, &stepped};
			for (int k = 0; k < 4; k++) steadySimulate(motions[k], sky, sun, kind == 2 ? 1200 : FRAMES, k >= 2, limit[k], history[k]);
			const int to = kind == 2 ? 1200 : FRAMES, from = to / 2;
			double h[4], l[4];
			for (int k = 0; k < 4; k++) h[k] = steadyAverage(history[k], from, to), l[k] = steadyAverage(limit[k], from, to);
			double lowest = 320;
			for (int f = from; f < to; f++) lowest = fmin(lowest, history[1][f]);
			bool ok = h[1] >= .9 * h[0] && fabs(l[0] - l[2]) <= .05 * l[2] + 1;
			const char *what = kind == 1 ? "sun" : kind ? "dusk" : "sky";
			printf("STEADY limits %-4s %3.0f fps: %.3g%s a frame, a step every %.3g frames | history smooth %.1f, stepped %.1f (lowest %.1f) | "
			       "per-frame rule %.1f and %.1f | smooth limit %.1f, per-frame rule %.1f | %s\n", what, F,
			       kind == 1 ? smooth.sunRate : 100 * smooth.skyRate, kind == 1 ? " radian" : "%", kind == 1 ? stepped.sunPeriod : stepped.skyPeriod,
			       h[0], h[1], lowest, h[2], h[3], l[0], l[2], ok ? "ok" : "FAIL");
			failures += !ok;
		}
	// A held sky and sun: 320 on every frame.
	SteadyMotion held = {.dir = dir, .toward = toward};
	steadySimulate(&held, sky, sun, 1000, false, limit[0], history[0]);
	unsigned off = 0;
	for (int f = 0; f < 1000; f++) off += limit[0][f] != 320;
	printf("STEADY limits held: %u of 1000 frames below 320 | %s\n", off, off ? "FAIL" : "ok");
	failures += off != 0;
	// Single jumps after 400 held frames: beyond the bound (sky x1.10, direction 0.05 radian; under the 15% and 5 degrees
	// that reset the history) and within it (x1.02, 0.003 radian).
	static const struct { const char *name; double sky, sun; bool large; } jumps[4] = {
		{"sky x1.10", 1.10, 0, true}, {"sky x1.02", 1.02, 0, false}, {"direction 0.05", 1, .05, true}, {"direction 0.003", 1, .003, false}};
	static const int at[] = {-1, 0, 1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64};
	for (int j = 0; j < 4; j++) {
		SteadyMotion jump = {.jumpFrame = 400, .skyJump = jumps[j].sky, .sunJump = jumps[j].sun, .dir = dir, .toward = toward};
		steadySimulate(&jump, sky, sun, 480, false, limit[0], history[0]);
		steadySimulate(&jump, sky, sun, 480, true, limit[1], history[1]);
		for (int k = 0; k < 2; k++) {
			printf("STEADY jump %-15s %s limit at frames", jumps[j].name, k ? "per-frame rule" : "averaged      ");
			for (unsigned i = 0; i < sizeof at / sizeof *at; i++) printf(" %+d:%.0f", at[i], limit[k][400 + at[i]]);
			printf(" | history at +1, +8, +64: %.0f %.0f %.0f\n", history[k][401], history[k][408], history[k][464]);
		}
		bool ok = !jumps[j].large || (limit[0][400] == 8 && limit[1][400] == 8);
		if (!ok) printf("STEADY jump %s: FAIL, a jump beyond the bound must give 8 on its own frame\n", jumps[j].name);
		failures += !ok;
	}
	for (int k = 0; k < 4; k++) free(limit[k]), free(history[k]);
	return failures;
}

static void steadySky(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                      GiCell *cells, GiParams *gp) {
	const uint32_t side = gp->info[0], texels = s->w * s->h;
	const int seeds = getenv("GI_STEADY_SEEDS") ? atoi(getenv("GI_STEADY_SEEDS")) : 3;
	const double ramp = getenv("GI_STEADY_RAMP") ? atof(getenv("GI_STEADY_RAMP")) : .002;
	const int measured = 256;
	const float shareFloor = .0625f; // GI_STEADY_SHARE_FLOOR in ptgi_denoise.metal
	check(seeds >= 2 && seeds <= 16 && ramp > 0 && ramp < .05, "steady-sky run sizes");
	const char *parts = getenv("GI_STEADY_PARTS") ? getenv("GI_STEADY_PARTS") : "rds";
	const bool rooms = strchr(parts, 'r') != NULL, dawn = strchr(parts, 'd') != NULL, sun = strchr(parts, 's') != NULL;
	giTrialsWithheld = 0;
	const simd_float4x4 base = p.projection;
	const uint32_t texel = 1, global = 1 | GI_STEADY_GLOBAL, perFrame = 1 | GI_STEADY_PER_FRAME;
	double unit[2];
	speckUnits(s->w, s->h, measured, unit);
	printf("STEADY grid=%ux%u seeds=%d ramp=%.4g/frame (global steady limit %.1f frames): %.1f s of play at 480x300 per run\n", s->w, s->h,
	       seeds, ramp, fmax(8, .04 * (1 + ramp) / ramp), speckSeconds(measured, s->w, s->h));
	// The sun on the receiver wall (normal +z) at 60 degrees, turning to face it.
	const simd_float3 sunMiddle = simd_normalize((simd_float3){.35f, .8f, .5f});
	const simd_float3 sunToward = simd_normalize((simd_float3){0, 0, 1} - sunMiddle * sunMiddle.z);
	int failures = rooms ? steadyLimits(sunMiddle, sunToward) : 0;
	// Dawn without the sun: the fixture's sky, which the ramp raises.
	GiParams world = *gp;
	for (unsigned k = 0; k < 4; k++) world.sun[k] = 0;
	p.sun = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 2, 3};
	const SteadyMotion still = {0}, rising = {.skyRate = ramp};

	// identical, unchanged, room and the stepped sky's specks
	for (int opening = 0; rooms && opening < 2; opening++) {
		const char *name = opening ? "room-opening" : "room-closed";
		steadyRoomScene(cells, side, opening);
		publish(g, cells, &world);
		check(g->current.lightCount == 7, "the room publishes the porch's torches");
		SpeckTotals (*t)[16] = calloc(4, sizeof *t);
		unsigned differing = 0, compared = 0, changed = 0;
		const int frames = SPECK_SETTLE + SPECK_REFERENCE + measured;
		for (int seed = 0; seed < seeds; seed++) {
			uint32_t first = 510000u + 7919u * (uint32_t)seed + 104729u * (uint32_t)opening;
			uint64_t *a = calloc(frames, 8), *b = calloc(frames, 8);
			SteadyRun run;
			steadyRun(s, g, enc, scene, depth, p, base, texel, first, &still, 0, measured, NULL, shareFloor, &run, a);
			t[0][seed] = run.specks;
			steadyRun(s, g, enc, scene, depth, p, base, global, first, &still, 0, measured, NULL, shareFloor, &run, b);
			t[1][seed] = run.specks;
			for (int f = 0; f < frames; f++) differing += a[f] != b[f], compared++;
			if (!seed) {
				// unchanged: the per-frame rule under the held sky.
				steadyRun(s, g, enc, scene, depth, p, base, perFrame, first, &still, 0, measured, NULL, shareFloor, &run, b);
				for (int f = 0; f < frames; f++) changed += a[f] != b[f];
			}
			free(a); free(b);
			steadyRun(s, g, enc, scene, depth, p, base, texel, first, &rising, 0, measured, NULL, shareFloor, &run, NULL);
			t[2][seed] = run.specks;
			steadyRun(s, g, enc, scene, depth, p, base, global, first, &rising, 0, measured, NULL, shareFloor, &run, NULL);
			t[3][seed] = run.specks;
		}
		printf("STEADY %-12s identical: %u of %u held-sky filtered frames differ between the per-texel and the global limit\n", name,
		       differing, compared);
		failures += differing != 0;
		printf("STEADY %-12s unchanged: %u of %d held-sky filtered frames differ between the averaged and the per-frame limit | %s\n", name,
		       changed, frames, changed ? "FAIL" : "ok");
		failures += changed != 0;
		static const char *labels[4] = {"held texel", "held global", "ramp texel", "ramp global"};
		double specks[4], spread[4];
		for (int c = 0; c < 4; c++) {
			double v = 0, v2 = 0;
			for (int i = 0; i < seeds; i++) v += t[c][i].specks[1] / seeds, v2 += t[c][i].specks[1] * t[c][i].specks[1] / seeds;
			specks[c] = v;
			spread[c] = sqrt(fmax(v2 - v * v, 0) * seeds / (seeds - 1) / seeds);
		}
		printf("STEADY %-12s specks on screen at +50%%:", name);
		for (int c = 0; c < 4; c++) printf(" %s %.3g±%.2g%s", labels[c], specks[c], spread[c], c < 3 ? "," : "");
		// Counting noise of the two compared means, as speckLine.
		double noise = sqrt(unit[0] * (specks[0] + specks[2]) / seeds) + spread[0] + spread[2];
		bool roomOk = specks[2] <= 1.25 * specks[0] + speckAllowance[1][0] + noise;
		printf(" | ramp/held per texel %.2f, global %.2f | %s\n", specks[2] / fmax(specks[0], 1e-9), specks[3] / fmax(specks[1], 1e-9),
		       roomOk ? "ok" : "FAIL");
		failures += !roomOk;
		free(t);
		if (!opening) continue;
		// stepped specks: the sky rising at the dawn's rate a second, smooth and stepping once a tick, at each frame rate.
		for (int fi = 0; fi < 3; fi++) {
			const double F = steadyFps[fi];
			SteadyMotion smooth = {.skyRate = steadyDawn / F}, stepped = smooth;
			stepped.skyPeriod = F / 20;
			SpeckTotals u[3][16];
			for (int seed = 0; seed < seeds; seed++) {
				uint32_t first = 520000u + 7919u * (uint32_t)seed + 104729u * (uint32_t)fi;
				SteadyRun run;
				steadyRun(s, g, enc, scene, depth, p, base, texel, first, &smooth, 0, measured, NULL, shareFloor, &run, NULL);
				u[0][seed] = run.specks;
				steadyRun(s, g, enc, scene, depth, p, base, texel, first, &stepped, 0, measured, NULL, shareFloor, &run, NULL);
				u[1][seed] = run.specks;
				if (fi == 1) {
					steadyRun(s, g, enc, scene, depth, p, base, perFrame, first, &stepped, 0, measured, NULL, shareFloor, &run, NULL);
					u[2][seed] = run.specks;
				}
			}
			double m[3] = {0}, e[3] = {0};
			for (int c = 0; c < (fi == 1 ? 3 : 2); c++) steadySpecks(u[c], seeds, &m[c], &e[c]);
			double noise = sqrt(unit[0] * (m[0] + m[1]) / seeds) + e[0] + e[1];
			bool ok = m[1] <= 1.25 * m[0] + speckAllowance[1][0] + noise;
			printf("STEADY stepped specks %3.0f fps (sky %.3g%% a frame, a step every %.3g frames): smooth %.3g±%.2g, stepped %.3g±%.2g", F,
			       100 * smooth.skyRate, stepped.skyPeriod, m[0], e[0], m[1], e[1]);
			if (fi == 1) printf(", stepped with the per-frame rule %.3g±%.2g", m[2], e[2]);
			printf(" | %s\n", ok ? "ok" : "FAIL");
			failures += !ok;
		}
	}

	// lag and share: the open scene with one torch under a rising dawn sky.
	steadyDawnScene(cells, side);
	publish(g, cells, &world);
	const int middleFrame = SPECK_SETTLE + SPECK_REFERENCE + measured / 2;
	if (dawn) {
	GiPixelParams unlit = p;
	unlit.sky = (simd_float4){0};
	float *lamp = steadyHeldLight(s, g, enc, scene, depth, unlit, base, 620000u, 512);
	float *daylight = steadyHeldLight(s, g, enc, scene, depth, p, base, 630000u, 512);
	for (uint32_t i = 0; i < texels; i++) daylight[i] = fmaxf(daylight[i] - lamp[i], 0);
	uint8_t *region = calloc(texels, 1);
	unsigned members[STEADY_REGIONS];
	// Regions by the daylight share halfway through the measured frames.
#define STEADY_REGIONS_AT(k)                                                                                                     \
	do {                                                                                                                        \
		memset(members, 0, sizeof members);                                                                                     \
		memset(region, 0, texels);                                                                                              \
		const float middle = (float)(k);                                                                                        \
		for (uint32_t i = 0; i < texels; i++) {                                                                                 \
			float total = lamp[i] + middle * daylight[i];                                                                       \
			if (total <= 0) continue;                                                                                           \
			float share = middle * daylight[i] / total;                                                                         \
			region[i] = 1u | (share > .9f ? 2u : share > .2f ? 4u : 8u);                                                        \
			for (int r = 0; r < STEADY_REGIONS; r++) members[r] += (region[i] >> r) & 1u;                                       \
		}                                                                                                                       \
	} while (0)
	STEADY_REGIONS_AT(steadySkyScale(&rising, middleFrame));
	const SteadyTruth dawnTruth = {lamp, daylight, NULL, 0, region};
	SteadyRun runs[2][16];
	for (int seed = 0; seed < seeds; seed++)
		for (int c = 0; c < 2; c++) {
			steadyRun(s, g, enc, scene, depth, p, base, c ? global : texel, 640000u + 7919u * (uint32_t)seed, &rising, 0, measured, &dawnTruth,
			          shareFloor, &runs[c][seed], NULL);
		}
	for (int r = 0; r < STEADY_REGIONS; r++) {
		double lag[2], noise[2], share = 0, truth = 0, spread = 0;
		for (int c = 0; c < 2; c++) steadyLag(runs[c], seeds, r, &lag[c], &noise[c]);
		for (int i = 0; i < seeds; i++) share += runs[0][i].share[r] / seeds, truth += runs[0][i].truth[r] / seeds, spread += runs[0][i].limitSpread[r] / seeds;
		// Sky-lit texels as now (within half a point); elsewhere the longer history adds at most the 4% of brightness
		// the global limit allows light that follows the sky.
		double allowed = r == 1 ? .005 : .04;
		bool ok = members[r] == 0 || lag[0] - lag[1] <= allowed + 3 * (noise[0] + noise[1]);
		printf("STEADY lag %-8s %5u texels: brightness lag per texel %.2f%% ±%.2f, global %.2f%% ±%.2f | share %.3f (true %.3f), limit varies %.1f%% "
		       "frame to frame | %s\n", steadyRegionNames[r], members[r], 100 * lag[0], 100 * noise[0], 100 * lag[1], 100 * noise[1], share, truth,
		       100 * spread, ok ? "ok" : "FAIL");
		failures += !ok;
	}
	// stepped lag, sky: the same scene with the sky rising at the dawn's rate a second, smooth and once a tick.
	for (int fi = 0; fi < 3; fi++) {
		const double F = steadyFps[fi];
		SteadyMotion smooth = {.skyRate = steadyDawn / F}, stepped = smooth;
		stepped.skyPeriod = F / 20;
		STEADY_REGIONS_AT(steadySkyScale(&smooth, middleFrame));
		SteadyRun lagRuns[3][16];
		for (int seed = 0; seed < seeds; seed++) {
			uint32_t first = 660000u + 7919u * (uint32_t)seed + 104729u * (uint32_t)fi;
			steadyRun(s, g, enc, scene, depth, p, base, texel, first, &smooth, 0, measured, &dawnTruth, shareFloor, &lagRuns[0][seed], NULL);
			steadyRun(s, g, enc, scene, depth, p, base, texel, first, &stepped, 0, measured, &dawnTruth, shareFloor, &lagRuns[1][seed], NULL);
			if (fi == 1)
				steadyRun(s, g, enc, scene, depth, p, base, perFrame, first, &stepped, 0, measured, &dawnTruth, shareFloor, &lagRuns[2][seed], NULL);
		}
		for (int r = 0; r < 2; r++) {
			double lag[3] = {0}, noise[3] = {0};
			for (int c = 0; c < (fi == 1 ? 3 : 2); c++) steadyLag(lagRuns[c], seeds, r, &lag[c], &noise[c]);
			bool ok = r != 1 || (lag[1] - lag[0] <= .005 + 3 * (noise[0] + noise[1]) && lag[1] <= .04 + 3 * noise[1]);
			printf("STEADY stepped lag sky %3.0f fps %-8s %5u texels: smooth %.2f%% ±%.2f, stepped %.2f%% ±%.2f", F, steadyRegionNames[r], members[r],
			       100 * lag[0], 100 * noise[0], 100 * lag[1], 100 * noise[1]);
			if (fi == 1) printf(", stepped with the per-frame rule %.2f%% ±%.2f", 100 * lag[2], 100 * noise[2]);
			printf(" | %s\n", ok ? "ok" : "FAIL");
			failures += !ok;
		}
	}
#undef STEADY_REGIONS_AT
	free(lamp);
	free(daylight);
	free(region);
	}
	// stepped lag, sun: a held sky with the sun on the wall, its direction turning at the day's rate, smooth and in the
	// shadow maps' 0.1 degree steps. The light each texel should have is linear in the direction's angle about the middle
	// of the measured frames (held runs there and 0.02 radian on), so the frame rates share their held runs: each run starts
	// at the angle that brings its direction to the middle one at that frame. 512 frames before the speck settle let the
	// remembered direction and the history reach their steady lag.
	if (sun) {
		const int preroll = 512, sunMiddleFrame = preroll + middleFrame;
		const double offset = .02;
		GiPixelParams lit = p, dark = p;
		lit.sun = (simd_float4){2, 2, 2, 0};
		lit.lightDir.xyz = sunMiddle;
		float *at = steadyHeldLight(s, g, enc, scene, depth, lit, base, 670000u, 512);
		lit.lightDir.xyz = sunMiddle * (float)cos(offset) + sunToward * (float)sin(offset);
		float *beyond = steadyHeldLight(s, g, enc, scene, depth, lit, base, 680000u, 512);
		lit.lightDir.xyz = sunMiddle;
		dark.lightDir.xyz = sunMiddle;
		float *unsunned = steadyHeldLight(s, g, enc, scene, depth, dark, base, 690000u, 512);
		float *slope = calloc(texels, sizeof(float));
		uint8_t *sunRegion = calloc(texels, 1);
		unsigned sunMembers[2] = {0};
		for (uint32_t i = 0; i < texels; i++) {
			if (at[i] <= 0) continue;
			slope[i] = (beyond[i] - at[i]) / (float)offset;
			sunRegion[i] = 1u | ((at[i] - unsunned[i]) > .5f * at[i] ? 2u : 0u);
			for (int r = 0; r < 2; r++) sunMembers[r] += (sunRegion[i] >> r) & 1u;
		}
		static const char *sunNames[2] = {"all", "sun-lit"};
		{
			// How much of the sun-lit texels' traced light the sun brings and how fast it changes with the direction: the
			// lag a history lagging 0.01 radian behind the direction would show.
			double share = 0, change = 0;
			for (uint32_t i = 0; i < texels; i++)
				if (sunRegion[i] & 2u) share += (at[i] - unsunned[i]) / at[i], change += slope[i] / at[i];
			share /= fmax(sunMembers[1], 1);
			change /= fmax(sunMembers[1], 1);
			printf("STEADY stepped lag sun: sun-lit texels take %.0f%% of their traced light from the sun, which changes it by %.0f%% a radian "
			       "(a lag of %.2f%% at 0.01 radian behind)\n", 100 * share, 100 * change, change);
		}
		for (int fi = 0; fi < 3; fi++) {
			const double F = steadyFps[fi];
			SteadyMotion smooth = {.sunRate = steadySunSpeed / F}, stepped;
			steadyAim(&smooth, sunMiddle, sunToward, smooth.sunRate * sunMiddleFrame);
			stepped = smooth;
			stepped.sunPeriod = steadySunStep / smooth.sunRate;
			const SteadyTruth truth = {at, NULL, slope, smooth.sunRate * sunMiddleFrame, sunRegion};
			SteadyRun sunRuns[3][16];
			for (int seed = 0; seed < seeds; seed++) {
				uint32_t first = 700000u + 7919u * (uint32_t)seed + 104729u * (uint32_t)fi;
				steadyRun(s, g, enc, scene, depth, lit, base, texel, first, &smooth, preroll, measured, &truth, shareFloor, &sunRuns[0][seed], NULL);
				steadyRun(s, g, enc, scene, depth, lit, base, texel, first, &stepped, preroll, measured, &truth, shareFloor, &sunRuns[1][seed], NULL);
				if (fi == 2)
					steadyRun(s, g, enc, scene, depth, lit, base, perFrame, first, &stepped, preroll, measured, &truth, shareFloor, &sunRuns[2][seed], NULL);
			}
			for (int r = 0; r < 2; r++) {
				double lag[3] = {0}, noise[3] = {0};
				for (int c = 0; c < (fi == 2 ? 3 : 2); c++) steadyLag(sunRuns[c], seeds, r, &lag[c], &noise[c]);
				bool ok = r != 1 || (lag[1] - lag[0] <= .005 + 3 * (noise[0] + noise[1]) && lag[1] <= .04 + 3 * noise[1]);
				printf("STEADY stepped lag sun %3.0f fps %-8s %5u texels (a step every %.3g frames): smooth %.2f%% ±%.2f, stepped %.2f%% ±%.2f", F, sunNames[r],
				       sunMembers[r], stepped.sunPeriod, 100 * lag[0], 100 * noise[0], 100 * lag[1], 100 * noise[1]);
				if (fi == 2) printf(", stepped with the per-frame rule %.2f%% ±%.2f", 100 * lag[2], 100 * noise[2]);
				printf(" | %s\n", ok ? "ok" : "FAIL");
				failures += !ok;
			}
		}
		free(at); free(beyond); free(unsunned); free(slope); free(sunRegion);
	}
	printf("%s steady sky: %d failure(s)\n", failures ? "FAIL" : "PASS", failures);
	check(failures == 0, "the steady limit keeps lamplight steady at dawn, daylight current and stepped skies as calm as smooth ones");
}
