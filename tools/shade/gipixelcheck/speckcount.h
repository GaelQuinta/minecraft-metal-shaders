// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The speck count itself, shared by check.m's GI_SPECKS (specks.h, synthetic scenes) and replay.m's specks mode (real
// captures), so the two judge alike. Needs check() and GI_FLICKER_FLOOR (mcgiflicker.h), which fixture.h brings in.
//
// A run resets the history, settles for SPECK_SETTLE frames, takes each texel's settled level as the mean filtered
// luminance over a reference window (SPECK_REFERENCE frames in specks.h; floored at GI_FLICKER_FLOOR of the image
// mean), per jitter phase when asked, then measures. A texel is
// "above" while its filtered luminance exceeds its settled level by a level of speckLevels; 8-connected groups of
// texels above are one speck, and a speck starts when none of its texels was above the frame before.
#pragma once
enum { SPECK_LEVELS = 3, SPECK_SETTLE = 96, SPECK_REFERENCE = 128 };
static const float speckLevels[SPECK_LEVELS] = {.25f, .5f, 1};
// What a switch may add before it fails, at 25% and at 50%: specks on screen, starts a second.
static const double speckAllowance[2][2] = {{.5, 1}, {.125, .25}};
typedef struct {
	double above[SPECK_LEVELS], specks[SPECK_LEVELS], starts[SPECK_LEVELS];
	double largest, out32, mean;
} SpeckTotals;

static float speckLuma(const float *rgba) {
	return .2126f * rgba[0] + .7152f * rgba[1] + .0722f * rgba[2];
}

// Specks of one frame at one level: 8-connected groups of texels above. A group starts when
// none of its texels was above in the previous frame.
static void speckCount(const uint8_t *above, const uint8_t *before, uint32_t w, uint32_t h, uint32_t *stack, uint8_t *seen,
                       double *specks, double *starts) {
	memset(seen, 0, (size_t)w * h);
	for (uint32_t i = 0; i < w * h; i++) {
		if (!above[i] || seen[i]) continue;
		uint32_t top = 0;
		bool old = false;
		stack[top++] = i;
		seen[i] = 1;
		while (top) {
			uint32_t j = stack[--top];
			old |= before[j];
			int x = (int)(j % w), y = (int)(j / w);
			for (int dy = -1; dy <= 1; dy++)
				for (int dx = -1; dx <= 1; dx++) {
					int u = x + dx, v = y + dy;
					if (u < 0 || v < 0 || u >= (int)w || v >= (int)h) continue;
					uint32_t k = (uint32_t)u + (uint32_t)v * w;
					if (!above[k] || seen[k]) continue;
					seen[k] = 1;
					stack[top++] = k;
				}
		}
		*specks += 1;
		*starts += !old;
	}
}

// One run's meter. Frames go in after the settle: the reference window, then the measured ones. Filtered and raw
// images are RGBA floats on the trace grid, rows tight; a filtered texel with alpha 0 is not traced.
// With phases > 1 every texel has one settled level per jitter phase (frame mod phases), the mean over that phase's
// frames of the window: jitter that moves a texel across a block or shadow edge repeats every period, the game's TAA
// averages it away, and judged against one level for all phases it would read as specks. specks.h uses one phase.
typedef struct {
	uint32_t w, h, texels, phases;
	int window, referenced, measured;
	double level;
	float *reference; // [phase][texel]
	uint8_t *above[SPECK_LEVELS], *before[SPECK_LEVELS], *seen;
	uint32_t *stack;
} SpeckMeter;
static void speckMeterOpen(SpeckMeter *m, uint32_t w, uint32_t h, uint32_t phases, int window) {
	check(phases >= 1 && window >= (int)phases && window % phases == 0, "speck reference window of whole jitter periods");
	memset(m, 0, sizeof(*m));
	m->w = w;
	m->h = h;
	m->texels = w * h;
	m->phases = phases;
	m->window = window;
	m->reference = calloc((size_t)m->texels * phases, sizeof(float));
	m->seen = malloc(m->texels);
	m->stack = malloc(m->texels * sizeof(uint32_t));
	for (int l = 0; l < SPECK_LEVELS; l++) m->above[l] = calloc(m->texels, 1), m->before[l] = calloc(m->texels, 1);
}
static void speckMeterClose(SpeckMeter *m) {
	for (int l = 0; l < SPECK_LEVELS; l++) { free(m->above[l]); free(m->before[l]); }
	free(m->reference); free(m->seen); free(m->stack);
	memset(m, 0, sizeof(*m));
}
static bool speckMeterReferenced(const SpeckMeter *m) {
	return m->referenced == m->window;
}
// frame: the frame's index in the run, which gives its jitter phase.
static void speckMeterReference(SpeckMeter *m, int frame, const float *filtered) {
	check(m->referenced < m->window, "speck reference frames");
	const int perPhase = m->window / (int)m->phases;
	float *reference = m->reference + (size_t)(frame % m->phases) * m->texels;
	for (uint32_t i = 0; i < m->texels; i++) reference[i] += speckLuma(filtered + 4 * i) / perPhase;
	if (++m->referenced < m->window) return;
	const uint32_t all = m->texels * m->phases;
	for (uint32_t i = 0; i < all; i++) m->level += m->reference[i] / all;
	// A speck in the dark is judged against the picture around it, as the meter's floor.
	for (uint32_t i = 0; i < all; i++) m->reference[i] = fmaxf(m->reference[i], fmaxf(1e-6f, GI_FLICKER_FLOOR * (float)m->level));
}
static void speckMeterMeasure(SpeckMeter *m, int frame, const float *filtered, const float *raw, SpeckTotals *t) {
	check(speckMeterReferenced(m), "speck measurement after the reference window");
	const double level = m->level;
	const float *reference = m->reference + (size_t)(frame % m->phases) * m->texels;
	for (uint32_t i = 0; i < m->texels; i++) {
		bool valid = filtered[4*i+3] > 0;
		float L = valid ? speckLuma(filtered + 4 * i) : 0;
		float excess = L / reference[i] - 1;
		for (int l = 0; l < SPECK_LEVELS; l++) {
			m->above[l][i] = excess > speckLevels[l];
			t->above[l] += m->above[l][i];
		}
		t->largest = fmax(t->largest, excess);
		t->mean += L;
		float R = speckLuma(raw + 4 * i);
		t->out32 += valid && R > 32 * fmaxf(L, GI_FLICKER_FLOOR * (float)level);
	}
	for (int l = 0; l < SPECK_LEVELS; l++) {
		double specks = 0, starts = 0;
		speckCount(m->above[l], m->before[l], m->w, m->h, m->stack, m->seen, &specks, &starts);
		t->specks[l] += specks;
		// The first measured frame has no frame before it.
		if (m->measured) t->starts[l] += starts;
		uint8_t *swap = m->before[l]; m->before[l] = m->above[l]; m->above[l] = swap;
	}
	m->measured++;
}
// What one speck in one frame, or one start, adds to a run's scaled value: the counting noise's unit.
static void speckUnits(uint32_t w, uint32_t h, int frames, double unit[2]) {
	unit[0] = 480. * 300 / (w * h) / frames;
	unit[1] = 480. * 300 / (w * h) * 60 / fmax(frames - 1, 1);
}

// Per frame at the game's trace grid, and per second for the starts.
static void speckMeterTotals(const SpeckMeter *m, SpeckTotals *t) {
	const int frames = m->measured;
	const double scale = 480. * 300 / m->texels;
	for (int l = 0; l < SPECK_LEVELS; l++) {
		t->above[l] *= scale / frames;
		t->specks[l] *= scale / frames;
		t->starts[l] *= scale * 60 / fmax(frames - 1, 1);
	}
	t->out32 *= scale / frames;
	t->mean /= (double)frames * m->texels;
}
// Seconds of play at 480x300 and 60 frames a second that one run of `frames` measured frames on a w x h grid watches.
static double speckSeconds(int frames, uint32_t w, uint32_t h) {
	return (double)frames * w * h / (480. * 300 * 60);
}

// Mean over seeds, and the paired difference from the baseline with its standard error.
static void speckPaired(const double *value, const double *baseline, int seeds, double *mean, double *difference, double *error) {
	double m = 0, d = 0, v = 0;
	for (int i = 0; i < seeds; i++) { m += value[i] / seeds; d += (value[i] - baseline[i]) / seeds; }
	for (int i = 0; i < seeds; i++) { double e = value[i] - baseline[i] - d; v += e * e / (seeds - 1); }
	*mean = m; *difference = d; *error = sqrt(v / seeds);
}
// A switch fails at 25% or 50% (level 0 or 1) when it adds, beyond three standard errors (never less than counting
// noise, see speckLine), more than a quarter of the
// baseline's own specks (k 0) or starts (k 1) plus the allowance.
// GI_SPECK_STRICT=1 is the stricter rule for a switch meant to add nothing to a held view (GI_TRY_FILTER): it fails
// when it adds more than two standard errors and more than a tenth of the baseline, with no allowance.
static bool speckFails(int level, int k, double mean, double difference, double error) {
	if (getenv("GI_SPECK_STRICT")) return level < 2 && difference > 2 * error && difference > .1 * (mean - difference);
	return level < 2 && difference - 3 * error > .25 * (mean - difference) + speckAllowance[level][k];
}

// "GI_SPECK_TRY" as a list of switch masks after the baseline 0; returns how many configurations there are. A mask's
// low byte is the GI_TRY byte; bits from 8 up are control bits as they stand (1024: bounce sample reuse), as in fasttrace.
// The word "energy" is the MetalFX energy switch (replay specks with GI_FILTER=game only), listed as SPECK_ENERGY.
enum { SPECK_ENERGY = 1u << 24 };
static int speckTries(uint32_t tries[9]) {
	memset(tries, 0, 9 * sizeof(uint32_t));
	int configs = 1;
	char list[128];
	snprintf(list, sizeof list, "%s", getenv("GI_SPECK_TRY") ? getenv("GI_SPECK_TRY") : "1 8 32");
	for (char *word = strtok(list, " ,"); word && configs < 9; word = strtok(NULL, " ,"))
		if (!strcmp(word, "energy")) tries[configs++] = SPECK_ENERGY;
		else if (atoi(word) > 0) tries[configs++] = (uint32_t)atoi(word) & 0x00ffffffu;
	return configs;
}

// One line of the report for configuration c (0 the baseline) over the seeds; returns whether the switch fails.
// worst collects the largest added rate of starts at 50%. unit: speckUnits.
static bool speckLine(const char *name, int c, uint32_t mask, SpeckTotals (*t)[16], int seeds, const double unit[2], double *worst) {
	printf("SPECKS %-18s try=%-3u", name, mask);
	bool failed = false;
	for (int l = 0; l < SPECK_LEVELS; l++) {
		double value[16], reference[16], mean, difference, error;
		for (int k = 0; k < 2; k++) {
			for (int i = 0; i < seeds; i++) {
				value[i] = k ? t[c][i].starts[l] : t[c][i].specks[l];
				reference[i] = k ? t[0][i].starts[l] : t[0][i].specks[l];
			}
			speckPaired(value, reference, seeds, &mean, &difference, &error);
			// A few specks are counts: their difference is never surer than counting noise.
			error = fmax(error, sqrt(unit[k] * fmax(2 * mean - difference, 0) / seeds));
			if (k) printf(" starts/s %.3g", mean);
			else printf(" | +%.0f%% on screen %.3g", 100 * speckLevels[l], mean);
			if (c) printf(" (%+.3g ±%.2g)", difference, error);
			// Beyond the baseline's own specks and the noise of the comparison.
			if (c && speckFails(l, k, mean, difference, error)) failed = true;
			if (c && l == 1 && k) *worst = fmax(*worst, difference);
		}
	}
	double largest = 0, out32 = 0, mean = 0;
	for (int i = 0; i < seeds; i++) { largest = fmax(largest, t[c][i].largest); out32 += t[c][i].out32 / seeds; mean += t[c][i].mean / seeds; }
	printf(" | largest +%.0f%% raw>32x %.3g/frame mean %.5f", 100 * largest, out32, mean);
	if (c) printf(" | %s", failed ? "FAIL" : "ok");
	printf("\n");
	fflush(stdout);
	return failed;
}
