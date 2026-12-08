// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_SKYSTEPS_ONLY=<table>: steps in the traced light over a whole day. The table is Weather.java's sweep: one row per
// 0.005 of sun height round the day, each with the sky, the sun (or moon) and the light direction that the mod's ShadeSky
// gives there, time held. Each row lights check.m's open scene (floor, side walls, the receiver wall; no lamp) and the
// raw traced light of the wall is averaged over GI_SKYSTEPS_FRAMES (4) frames on the same seeds every row, so neighbouring
// rows differ by what their inputs change and not by noise. A step is a change between neighbouring rows of more than 2%
// of the larger in some channel that is also more than twice the change on either side (a discontinuity, not a steep
// dusk). Every step is printed with its sun height; a table written with "blend" (its sky column the fill the trace takes
// under the preview mcopt.shade.ptgi.test.skyBlend, ShadeGiSky) fails on any, one without only records them. That the
// visible sky is the same either way is Weather.java's sweep check (it compares every ShadeSky output).
static void skySteps(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *gp) {
	const char *path = getenv("GI_SKYSTEPS_ONLY");
	FILE *file = fopen(path, "r");
	check(file != NULL, "GI_SKYSTEPS_ONLY=<table from java Weather sweep>");
	char line[512], kind[32] = "";
	double fps = 0;
	int phase = 0, rows = 0;
	check(fgets(line, sizeof line, file) && sscanf(line, "# %31s fps=%lf phase=%d frames=%d", kind, &fps, &phase, &rows) == 4 && rows > 16 &&
	      !strncmp(kind, "sweep", 5), "GI_SKYSTEPS_ONLY: a sweep table from Weather.java");
	fclose(file);
	int count = 0;
	WeatherFrame *t = weatherLoad(path, &count, kind, sizeof kind);
	const bool blend = strstr(kind, "blend") != NULL;
	const int frames = getenv("GI_SKYSTEPS_FRAMES") ? atoi(getenv("GI_SKYSTEPS_FRAMES")) : 4;
	check(frames >= 1 && frames <= 64, "GI_SKYSTEPS_FRAMES");
	const uint32_t side = gp->info[0], texels = s->w * s->h;
	giTrialsWithheld = 0;
	steadyDawnScene(cells, side);
	GiCell *torch = cells + giIndex(7, 8, 8, side);
	memset(torch, 0, sizeof *torch);
	torch->sky[0] = 1;
	publish(g, cells, gp);
	p.settings = (simd_float4){1, 1, 2, 3};
	const simd_float4x4 base = p.projection;
	simd_float3 *wall = calloc((size_t)count, sizeof *wall);
	for (int r = 0; r < count; r++) @autoreleasepool {
		GiPixelParams q = p;
		weatherApply(t + r, &q);
		q.control = (simd_uint4){1, 2, 900000u, 1};
		simd_double3 sum = 0;
		double n = 0;
		for (int f = 0; f < frames; f++) {
			q.control.z = 900000u + (uint32_t)f;
			fixtureJitter(&q, base, (unsigned)f, 32, s->renderW, s->renderH);
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &q) >= 2, "sky-step resolve");
			q.control.w = 1; // every frame from a reset: the raw light of these seeds alone
			float *raw = pixels(enc, s->raw);
			for (uint32_t i = 0; i < texels; i++)
				if (raw[4 * i + 3] > 0) sum += simd_make_double3(raw[4 * i], raw[4 * i + 1], raw[4 * i + 2]), n++;
			free(raw);
		}
		wall[r] = simd_make_float3((float)(sum.x / fmax(n, 1)), (float)(sum.y / fmax(n, 1)), (float)(sum.z / fmax(n, 1)));
	}
	float *d = calloc((size_t)count, sizeof(float));
	for (int r = 0; r < count; r++) {
		simd_float3 a = wall[(r + count - 1) % count], b = wall[r];
		for (int k = 0; k < 3; k++) {
			float peak = fmaxf(a[k], b[k]);
			if (peak > 1e-12f) d[r] = fmaxf(d[r], fabsf(b[k] - a[k]) / peak);
		}
	}
	int steps = 0;
	float steepest = 0;
	for (int r = 0; r < count; r++) {
		float before = d[(r + count - 1) % count], after = d[(r + 1) % count];
		if (t[r].sunY > -0.30f && t[r].sunY < -0.10f) steepest = fmaxf(steepest, d[r]);
		if (d[r] > .02f && d[r] > 2 * fmaxf(before, after)) {
			steps++;
			const WeatherFrame *a = t + (r + count - 1) % count;
			printf("SKYSTEP sun height %+.4f -> %+.4f: traced wall %.4g %.4g %.4g -> %.4g %.4g %.4g, largest channel %.1f%%, neighbours %.2f%% %.2f%%\n",
			       a->sunY, t[r].sunY, wall[(r + count - 1) % count].x, wall[(r + count - 1) % count].y, wall[(r + count - 1) % count].z, wall[r].x,
			       wall[r].y, wall[r].z, 100 * d[r], 100 * before, 100 * after);
		}
	}
	bool ok = !blend || steps == 0;
	printf("%s sky steps: phase %d, %s, %d rows of %d frames: %d step(s) in the traced wall; steepest row from sun height -0.30 to -0.10 %.1f%%%s\n",
	       ok ? "PASS" : "FAIL", phase, blend ? "with the sky blend" : "as today (recorded, not judged)", count, frames, steps, 100 * steepest,
	       blend ? "" : " | ok");
	free(d); free(wall); free(t);
	check(ok, "the traced light steps at some sun height with the sky blend on");
}
