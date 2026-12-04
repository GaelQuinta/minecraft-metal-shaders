// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_SPECKS=1: rare bright specks in the filtered image, the flicker a player notices.
//
// A handful of texels that brighten for a few frames are a vanishing share of the image, so
// rates per texel hide them. This counts them as a player would: with the camera held under
// the game's projection jitter, a texel is "above" while its filtered luminance exceeds its
// own settled level by 25%, 50% or 100%. Touching texels above form one speck. Reported per
// scene and switch, scaled to the game's 480x300 trace grid at 60 frames a second:
//   on screen   specks visible in an average frame
//   starts/s    specks that appear, having had no texel above the frame before
// and for the cause, the raw samples more than 32 times their filtered level.
//
// Every GI_TRY switch is compared with all switches clear over the same seeds. A switch
// fails when it adds more than a quarter of the baseline's specks plus a small allowance
// (at 50%, one start every four seconds or an eighth of a speck on screen; four times that
// at 25%), beyond three standard errors of the paired difference (never less than the
// counting noise of the specks seen): one new speck a second is plainly visible in play.
//
// Scenes: the night porch with and without its railing (porch.h), the flash scenes
// (flash.h), and seeded random scenes: lamps and torches in and out of view, posts, slabs,
// glowing blocks, stained glass, water, at night, dusk and by day.
//   GI_SPECK_TRY="1 2 3"   switch masks to compare, as GI_TRY (default "1 8 32")
//   GI_SPECK_SEEDS=4       independent runs of each (2 to 16)
//   GI_SPECK_FRAMES=384    measured frames of each run
//   GI_SPECK_FUZZ=6        random scenes, GI_SPECK_FUZZ_FIRST=0 their first seed
//   GI_SPECK_SCENE=name    only scenes whose name contains this
// A run at 240x160 for 384 frames watches as many texel-frames as 1.7 seconds of play.
// The count, the meter and the pass rule are in speckcount.h, shared with replay.m's specks mode.
#include "speckcount.h"
typedef struct {
	const char *name;
	int kind; // 0 porch, 1 flash scene, 2 random scene
	unsigned index;
} SpeckScene;

static uint32_t speckRandom(uint32_t *state) {
	uint32_t x = *state;
	x ^= x << 13; x ^= x >> 17; x ^= x << 5;
	return *state = x;
}
static uint32_t speckBelow(uint32_t *state, uint32_t n) { return speckRandom(state) % n; }
static float speckUnit(uint32_t *state) { return (speckRandom(state) >> 8) / 16777216.f; }
static void speckSolid(GiCell *c, float r, float g, float b) {
	memset(c, 0, sizeof *c);
	c->albedo[0] = r; c->albedo[1] = g; c->albedo[2] = b; c->albedo[3] = 1;
}
// A random scene in front of check.m's receiver wall (z = 6, seen from cell 10, 8, 16).
// Returns the sky: 0 night, 1 dusk, 2 day.
static int speckFuzzScene(GiCell *cells, uint32_t n, uint32_t seed, char *summary, size_t length) {
	uint32_t r = seed * 2654435761u + 0x9e3779b9u;
	for (int i = 0; i < 8; i++) speckRandom(&r);
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	float wall = .3f + .5f * speckUnit(&r);
	bool floor = speckBelow(&r, 10) < 7, ceiling = speckBelow(&r, 10) < 3;
	int skyKind = speckBelow(&r, 20);
	skyKind = skyKind < 12 ? 0 : skyKind < 17 ? 1 : 2;
	for (uint32_t z = 0; z < n; z++)
		for (uint32_t y = 0; y < n; y++)
			for (uint32_t x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				if (z == 6) speckSolid(c, wall, wall * .9f, wall * .8f);
				else if (floor && y == 4 && z > 6) speckSolid(c, .25f, .45f, .15f);
				else if (ceiling && y == 13 && z > 6 && z < 13) speckSolid(c, .4f, .3f, .2f);
				else if (z > 6) c->sky[0] = 1;
			}
	// Posts, beams and slabs between the lights and the wall.
	int blockers = (int)speckBelow(&r, 7);
	for (int i = 0; i < blockers; i++) {
		uint32_t x = 3 + speckBelow(&r, 16), y = 5 + speckBelow(&r, 7), z = 8 + speckBelow(&r, 5);
		uint32_t kind = speckBelow(&r, 4), length2 = 2 + speckBelow(&r, 6);
		float shade = .05f + .5f * speckUnit(&r);
		for (uint32_t k = 0; k < length2; k++) {
			uint32_t px = x + (kind == 1 ? k : 0), py = (kind == 0 || kind == 3 ? 5 + k : y), pz = z + (kind == 2 ? k : 0);
			if (px > 18 || py > 12 || pz > 13) continue;
			speckSolid(cells + giIndex(px, py, pz, n), shade, shade, shade);
			// A slab: the post repeated along z.
			if (kind == 3) for (uint32_t d = 1; d < 3 && pz + d <= 13; d++) speckSolid(cells + giIndex(px, py, pz + d, n), shade, shade, shade);
		}
	}
	// Stained glass and water in the light's way.
	int glass = speckBelow(&r, 10) < 4 ? 1 + (int)speckBelow(&r, 2) : 0, water = speckBelow(&r, 4) == 0;
	for (int i = 0; i < glass; i++) {
		uint32_t x = 3 + speckBelow(&r, 12), y = 5 + speckBelow(&r, 4), z = 8 + speckBelow(&r, 4), wide = 2 + speckBelow(&r, 4), tall = 2 + speckBelow(&r, 4);
		float density[3] = {.1f + 1.4f * speckUnit(&r), .1f + 1.4f * speckUnit(&r), .1f + 1.4f * speckUnit(&r)};
		for (uint32_t u = 0; u < wide; u++)
			for (uint32_t v = 0; v < tall; v++) {
				GiCell *c = cells + giIndex(x + u, y + v, z, n);
				if (c->albedo[3] != 0) continue;
				memset(c, 0, sizeof *c);
				for (int k = 0; k < 3; k++) c->albedo[k] = density[k];
				c->sky[2] = 1;
			}
	}
	if (water) {
		uint32_t x = 3 + speckBelow(&r, 10), z = 8 + speckBelow(&r, 3), wide = 3 + speckBelow(&r, 5), deep = 2 + speckBelow(&r, 3);
		for (uint32_t u = 0; u < wide; u++)
			for (uint32_t d = 0; d < deep; d++)
				for (uint32_t y = 5; y < 7; y++) {
					GiCell *c = cells + giIndex(x + u, y, z + d, n);
					if (c->albedo[3] != 0) continue;
					memset(c, 0, sizeof *c);
					c->albedo[0] = .45f; c->albedo[1] = .12f; c->albedo[2] = .05f;
					c->sky[2] = 2; c->sky[3] = 1;
				}
	}
	// Dim lights in view of the wall, bright ones mostly behind something, glowing blocks.
	int dim = 1 + (int)speckBelow(&r, 8), bright = (int)speckBelow(&r, 3), glowing = speckBelow(&r, 10) < 3 ? 1 + (int)speckBelow(&r, 3) : 0;
	int placed = 0;
	for (int i = 0; i < dim + bright + glowing; i++) {
		uint32_t x = 3 + speckBelow(&r, 16), y = 5 + speckBelow(&r, 8), z = 8 + speckBelow(&r, 7);
		GiCell *c = cells + giIndex(x, y, z, n);
		if (c->albedo[3] != 0 || c->sky[2] != 0 || c->emission[0] > 0) continue;
		bool isBright = i >= dim && i < dim + bright, isGlowing = i >= dim + bright;
		float power = isBright ? 10 * exp2f(5 * speckUnit(&r)) : .5f + 2.5f * speckUnit(&r);
		float tint = speckUnit(&r);
		if (isGlowing) speckSolid(c, .8f, .8f, .8f);
		c->emission[0] = power; c->emission[1] = power * (.55f + .45f * tint); c->emission[2] = power * (.2f + .8f * tint);
		placed++;
		if (isBright && speckBelow(&r, 10) < 7 && z > 8) {
			// A dark screen between it and the wall, open at the sides.
			for (int dy = -2; dy <= 2; dy++)
				for (int dx = -1; dx <= 1; dx++) {
					int px = (int)x + dx, py = (int)y + dy;
					if (px < 0 || py < 5 || py > 12 || px >= (int)n) continue;
					GiCell *b = cells + giIndex((uint32_t)px, (uint32_t)py, z - 1, n);
					if (b->emission[0] > 0) continue;
					speckSolid(b, .05f, .05f, .05f);
				}
		}
	}
	if (!placed) {
		GiCell *c = cells + giIndex(10, 8, 12, n);
		memset(c, 0, sizeof *c);
		c->emission[0] = 2.09f; c->emission[1] = 1.25f; c->emission[2] = .5f;
	}
	snprintf(summary, length, "%s, %d dim %d bright %d glowing, %d blockers%s%s%s%s", skyKind == 0 ? "night" : skyKind == 1 ? "dusk" : "day",
	         dim, bright, glowing, blockers, glass ? ", glass" : "", water ? ", water" : "", floor ? ", floor" : "", ceiling ? ", ceiling" : "");
	return skyKind;
}

static void speckRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, simd_float4x4 base,
                     uint32_t control, uint32_t seed, int frames, SpeckTotals *t) {
	SpeckMeter m;
	speckMeterOpen(&m, s->w, s->h, 1, SPECK_REFERENCE);
	p.control = (simd_uint4){control, 2, seed, 1};
	for (int f = 0; f < SPECK_SETTLE + SPECK_REFERENCE + frames; f++) @autoreleasepool {
		p.control.z++;
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "speck resolve");
		p.control.w = 0;
		if (f < SPECK_SETTLE) continue;
		float *filtered = pixels(enc, s->output);
		if (!speckMeterReferenced(&m)) speckMeterReference(&m, f, filtered);
		else {
			float *raw = pixels(enc, s->raw);
			speckMeterMeasure(&m, f, filtered, raw, t);
			free(raw);
		}
		free(filtered);
	}
	speckMeterTotals(&m, t);
	speckMeterClose(&m);
}

static void speckComparison(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                            GiPixelParams p, GiCell *cells, GiParams *gp) {
	const uint32_t side = gp->info[0];
	const int seeds = getenv("GI_SPECK_SEEDS") ? atoi(getenv("GI_SPECK_SEEDS")) : 4;
	const int frames = getenv("GI_SPECK_FRAMES") ? atoi(getenv("GI_SPECK_FRAMES")) : 384;
	const int fuzz = getenv("GI_SPECK_FUZZ") ? atoi(getenv("GI_SPECK_FUZZ")) : 6;
	const int fuzzFirst = getenv("GI_SPECK_FUZZ_FIRST") ? atoi(getenv("GI_SPECK_FUZZ_FIRST")) : 0;
	const char *only = getenv("GI_SPECK_SCENE");
	check(seeds >= 2 && seeds <= 16 && frames >= 32 && fuzz >= 0 && fuzz <= 4096, "speck run sizes");
	// Switch masks, the baseline first. The test sets them itself.
	uint32_t tries[9];
	const int configs = speckTries(tries);
	giTrialsWithheld = 255u << 24;
	static const unsigned flashScenes[] = {1, 2, 3, 4, 5, 6, 7, 8, 9};
	static char names[4104][40];
	SpeckScene *scenes = calloc(4104, sizeof *scenes);
	int count = 0;
	scenes[count++] = (SpeckScene){"porch-open", 0, 0};
	scenes[count++] = (SpeckScene){"porch-railing", 0, 1};
	for (unsigned i = 0; i < sizeof flashScenes / sizeof *flashScenes; i++) scenes[count++] = (SpeckScene){flashNames[flashScenes[i]], 1, flashScenes[i]};
	for (int i = 0; i < fuzz; i++) {
		snprintf(names[count], sizeof names[count], "random-%d", fuzzFirst + i);
		scenes[count] = (SpeckScene){names[count], 2, (unsigned)(fuzzFirst + i)};
		count++;
	}
	const simd_float4x4 base = p.projection;
	const double seconds = speckSeconds(frames, s->w, s->h);
	printf("SPECKS grid=%ux%u seeds=%d frames=%d: each run watches %.1f s of play at 480x300, %.0f s for each switch in each scene\n",
	       s->w, s->h, seeds, frames, seconds, seconds * seeds);
	int failures = 0, compared = 0;
	double worst = 0, unit[2];
	speckUnits(s->w, s->h, frames, unit);
	for (int n = 0; n < count; n++) {
		if (only && !strstr(scenes[n].name, only)) continue;
		GiParams world = *gp;
		GiPixelParams q = p;
		char summary[160] = "";
		int skyKind = 0;
		if (scenes[n].kind == 0) porchScene(cells, side, scenes[n].index);
		else if (scenes[n].kind == 1) { flashScene(cells, side, scenes[n].index); skyKind = -1; }
		else skyKind = speckFuzzScene(cells, side, scenes[n].index, summary, sizeof summary);
		// Night keeps a dim sky, dusk the fixture's sky without its sun, the flash scenes neither.
		if (skyKind != 2) {
			for (unsigned k = 0; k < 4; k++) world.sun[k] = 0;
			q.sun = (simd_float4){0};
		}
		if (skyKind == 0) {
			world.sky[0] = .004f; world.sky[1] = .005f; world.sky[2] = .012f; world.sky[3] = 0;
			q.sky = (simd_float4){.004f, .005f, .012f, 0};
		} else if (skyKind < 0) {
			for (unsigned k = 0; k < 4; k++) world.sky[k] = 0;
			q.sky = (simd_float4){0};
		}
		q.settings = (simd_float4){1, 1, 2, 3};
		publish(g, cells, &world);
		if (summary[0]) printf("SPECKS %-18s %s; %u lights (%u surface)\n", scenes[n].name, summary, g->current.lightCount, g->current.areaLightCount);
		SpeckTotals (*t)[16] = calloc((size_t)configs, sizeof *t);
		for (int seed = 0; seed < seeds; seed++)
			for (int c = 0; c < configs; c++)
				speckRun(s, g, enc, scene, depth, q, base, 1u | tries[c] << 24, 300000u + 10007u * (uint32_t)seed + 977u * (uint32_t)n, frames, &t[c][seed]);
		for (int c = 0; c < configs; c++) {
			bool failed = speckLine(scenes[n].name, c, tries[c], t, seeds, unit, &worst);
			if (c) {
				failures += failed;
				compared++;
			}
		}
		free(t);
	}
	giTrialsWithheld = 0;
	free(scenes);
	printf("%s specks: %d of %d comparisons add visible specks, largest added rate %.3g starts/s\n", failures ? "FAIL" : "PASS", failures, compared, worst);
	check(failures == 0, "a GI_TRY switch adds visible specks");
}
