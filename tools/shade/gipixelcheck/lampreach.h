// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_LAMP_REACH_ONLY=1 (check <shaders> 320 compute 2, GI_HEIGHT=200): how far a placed light that changes restarts the
// lighting history (ptgi_pixel.metal emitterReject; mcopt.shade.ptgi.test.lampEditReach, on in the game, the fixtures'
// default too, compared here with it off through mc_gipixel_lamp_edit_reach).
//
// The trace restarts a receiver on the frame that publishes a changed lamp when an inverse-square bound of the change
// passes a tenth of the receiver's own light (or a floor set by the exposure). In a dim view that floor is low: in the
// game, at Ultra's 96 blocks in a village at night, one lamp switching anywhere in the scene, behind any wall, made 79 to
// 98% of the view young for six frames (a burst of frames over 50 ms). With the switch a receiver more than 12 blocks from
// the changed lamps restarts only for one it can see.
//
// The scene is lightedits.h's room in view, dimly lit by one lamp, inside stone (everything outside the rooms is solid),
// with five lamps sealed in that stone 13 to 25 blocks from the wall in view. Cases, each with the switch off and on, over
// the same seeds:
//   sealed   one sealed lamp goes out after the scene has settled: the share of the wall's receivers whose history
//            restarted on the publication (a history of at most 2 frames on the frame after it), and the change of the
//            wall's mean light (none: the lamp is walled off). With the switch the share must be at most
//            GI_LAMP_REACH_MAX (1%), and without it at least half (else the edit never reached the trace);
//   near     lightedits.h's switched lamp, in the room in view, is placed: frames until the receivers whose settled light
//            changes by over 25% show 80% of the change as a group; with the switch no later than without it, and
//            both within the frames shown;
//   held     no edit: the frames are the same bit for bit with the switch off and on.
enum { REACH_SETTLE = 160, REACH_AFTER = 64 };
static const int reachSealed[5][3] = {{26, 8, 26}, {28, 20, 10}, {10, 22, 28}, {24, 6, 20}, {29, 9, 29}};
// lamps: bit 0 the sealed lamp that the sealed case switches (the last of the five), bit 1 the room's switched lamp.
static void lampReachScene(GiCell *cells, uint32_t n, unsigned lamps) {
	lightRoomScene(cells, n, lamps & 2 ? 2 : 0);
	GiCell *dim = cells + giIndex(16, 10, 13, n);
	dim->emission[0] = .0021f; dim->emission[1] = .00125f; dim->emission[2] = .0005f; // (a dim room: a night view)
	// Each sealed lamp is a point light in a closed 3x3x3 pocket of air in the stone (a lamp in a room the view cannot see).
	for (int k = 0; k < 5; k++) {
		const int *at = reachSealed[k];
		for (int z = at[2] - 1; z <= at[2] + 1; z++)
			for (int y = at[1] - 1; y <= at[1] + 1; y++)
				for (int x = at[0] - 1; x <= at[0] + 1; x++) memset(cells + giIndex((uint32_t)x, (uint32_t)y, (uint32_t)z, n), 0, sizeof(*cells));
		if (k == 4 && !(lamps & 1)) continue;
		GiCell *c = cells + giIndex((uint32_t)at[0], (uint32_t)at[1], (uint32_t)at[2], n);
		c->emission[0] = 6.27f; c->emission[1] = 3.75f; c->emission[2] = 1.5f;
	}
}
// One run: settles in `before`, shows `after` from REACH_SETTLE on; keeps each frame's filtered luminance and history age
// from REACH_SETTLE - 8.
static void lampReachRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, simd_float4x4 base,
                         GiCell *cells, GiParams *world, uint32_t seed, bool reach, unsigned before, unsigned after, float *luma, float *age) {
	const uint32_t texels = s->w * s->h, n = world->info[0];
	mc_gipixel_lamp_edit_reach(s, reach);
	lampReachScene(cells, n, before);
	publish(g, cells, world);
	p.control = (simd_uint4){0, 2, seed, 1};
	for (int f = 0; f < REACH_SETTLE + REACH_AFTER; f++) @autoreleasepool {
		if (f == REACH_SETTLE && after != before) {
			lampReachScene(cells, n, after);
			publish(g, cells, world);
		}
		p.control.z++;
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "lamp reach resolve");
		p.control.w = 0;
		if (f < REACH_SETTLE - 8) {
			finish(enc);
			continue;
		}
		float *filtered = pixels(enc, s->output), *history = pixels(enc, s->filter.color[s->filter.read]);
		size_t row = (size_t)(f - (REACH_SETTLE - 8)) * texels;
		for (uint32_t i = 0; i < texels; i++) {
			luma[row + i] = filtered[4 * i + 3] > 0 ? steadyLuma(filtered + 4 * i) : 0;
			age[row + i] = history[4 * i + 3];
		}
		free(filtered);
		free(history);
	}
	mc_gipixel_lamp_edit_reach(s, true);
}
static void lampReach(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                      GiParams *gp) {
	const uint32_t texels = s->w * s->h;
	const int seeds = getenv("GI_LAMP_REACH_SEEDS") ? atoi(getenv("GI_LAMP_REACH_SEEDS")) : 2;
	const double most = getenv("GI_LAMP_REACH_MAX") ? atof(getenv("GI_LAMP_REACH_MAX")) : .01;
	check(seeds >= 1 && seeds <= 8, "lamp reach seeds");
	const simd_float4x4 base = p.projection;
	GiParams world = *gp;
	for (unsigned k = 0; k < 4; k++) world.sun[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 2, 3};
	enum { ROWS = 8 + REACH_AFTER };
	const size_t kept = (size_t)ROWS * texels;
	float *luma[2], *age[2];
	for (int k = 0; k < 2; k++) luma[k] = calloc(kept, sizeof(float)), age[k] = calloc(kept, sizeof(float));
	double restarted[2] = {0}, meanChange[2] = {0}, reach80[2] = {0};
	bool identical = true;
	for (int seed = 0; seed < seeds; seed++) {
		uint32_t first = 830000u + 7919u * (uint32_t)seed;
		// held: no edit, off and on
		lampReachRun(s, g, enc, scene, depth, p, base, cells, &world, first, false, 1, 1, luma[0], age[0]);
		lampReachRun(s, g, enc, scene, depth, p, base, cells, &world, first, true, 1, 1, luma[1], age[1]);
		identical = identical && !memcmp(luma[0], luma[1], kept * sizeof(float)) && !memcmp(age[0], age[1], kept * sizeof(float));
		// The settled mean of the held run (all sealed lamps on), for the sealed case's change.
		// (the wall's mean light over the last 32 frames: a dim view is noisy frame to frame)
		double heldMean = 0;
		unsigned heldCount = 0;
		for (int r = ROWS - 32; r < ROWS; r++)
			for (uint32_t i = 0; i < texels; i++)
				if (luma[1][(size_t)r * texels + i] > 0) heldMean += luma[1][(size_t)r * texels + i], heldCount++;
		heldMean /= MAX(1u, heldCount);
		// sealed: the fifth sealed lamp goes out
		for (int on = 0; on < 2; on++) {
			lampReachRun(s, g, enc, scene, depth, p, base, cells, &world, first, on, 1, 0, luma[on], age[on]);
			unsigned valid = 0, fresh = 0, lit = 0;
			double mean = 0;
			for (uint32_t i = 0; i < texels; i++) {
				size_t r = (size_t)(8 + 1) * texels + i; // the frame after the publication
				if (luma[on][r] <= 0) continue;
				valid++;
				fresh += age[on][r] <= 2;
			}
			for (int row = ROWS - 32; row < ROWS; row++)
				for (uint32_t i = 0; i < texels; i++)
					if (luma[on][(size_t)row * texels + i] > 0) mean += luma[on][(size_t)row * texels + i], lit++;
			restarted[on] += (double)fresh / MAX(1u, valid) / seeds;
			meanChange[on] += (mean / MAX(1u, lit) / heldMean - 1) / seeds;
		}
		// near: the room's switched lamp is placed; its receivers' progress against a run settled in the new state
		float *target = calloc(kept, sizeof(float)), *targetAge = calloc(kept, sizeof(float));
		lampReachRun(s, g, enc, scene, depth, p, base, cells, &world, first + 1, true, 3, 3, target, targetAge);
		for (int on = 0; on < 2; on++) {
			lampReachRun(s, g, enc, scene, depth, p, base, cells, &world, first, on, 1, 3, luma[on], age[on]);
			int reached = REACH_AFTER;
			for (int f = 0; f < REACH_AFTER && reached == REACH_AFTER; f++) {
				double progress = 0;
				unsigned count = 0;
				for (uint32_t i = 0; i < texels; i++) {
					double a = luma[on][(size_t)7 * texels + i], b = target[(size_t)(ROWS - 1) * texels + i];
					if (a <= 0 || b <= 0 || fabs(b - a) <= .25 * fmax(a, b)) continue;
					progress += fmin(1.5, fmax(-.5, (luma[on][(size_t)(8 + f) * texels + i] - a) / (b - a)));
					count++;
				}
				if (count && progress / count >= .8) reached = f + 1;
			}
			reach80[on] += (double)reached / seeds;
		}
		free(target);
		free(targetAge);
	}
	for (int on = 0; on < 2; on++)
		printf("LAMP_REACH switch %s: sealed lamp out: %.1f%% of the wall restarted, its light %+.2f%%; room lamp placed: 80%% of the change "
		       "after %.1f frames\n", on ? "on " : "off", 100 * restarted[on], 100 * meanChange[on], reach80[on]);
	check(identical, "lamp reach: without an edit the frames are the same bit for bit with the switch off and on");
	// (the comparisons below hold only if the edits reach the trace: without the switch the sealed lamp restarts most of the
	// view, and the room's lamp is followed within the frames shown)
	check(restarted[0] >= .5, "lamp reach: without the switch a sealed lamp going out restarts most of the view (the edit reaches the trace)");
	check(reach80[0] < REACH_AFTER && reach80[1] < REACH_AFTER, "lamp reach: the room's lamp placed is followed at all, with the switch and without");
	check(restarted[1] <= most, "lamp reach: a sealed lamp going out restarts at most GI_LAMP_REACH_MAX of the view with the switch");
	check(reach80[1] <= reach80[0] + .5, "lamp reach: the room's lamp is followed no later with the switch");
	printf("PASS lamp reach: the sealed lamp restarts %.1f%% of the view (%.1f%% without the switch); the room's lamp reaches 80%% after "
	       "%.1f frames (%.1f without)\n", 100 * restarted[1], 100 * restarted[0], reach80[1], reach80[0]);
	for (int k = 0; k < 2; k++) free(luma[k]), free(age[k]);
}
