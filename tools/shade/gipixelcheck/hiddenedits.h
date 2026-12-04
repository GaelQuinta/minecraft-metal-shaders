// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_HIDDEN_EDITS=1 (check <shaders> 320 compute 2, GI_HEIGHT=200): a redstone clock hidden behind a lit wall.
//
// A scene publication that changes cells restarts the history of every receiver within 12 blocks of the change for 24
// frames (gi_pixel_trace's reactivity). In play an observer clock inside a wall republishes the scene every two ticks,
// each time changing only the observers' block state and one face texture, which no ray from the room can reach. Its
// receivers then never keep more than a two-frame history, and the spatial filter spreads that noise into soft patches.
//
// The room is steady.h's closed porch room; behind its lit plank wall, inside the house, two "observer" cells swap
// state every four frames, as the game's clock does: a new block state id and one face's reflectance changed by .015,
// shape, opacity and emission unchanged. Over the same seeds as a run without the clock, the wall in view must keep
// its history (mean age at least 90% of the clock-free run's) and its stillness (each texel's frame-to-frame spread
// about its own mean at most 1.15 times), with the same mean brightness within 1%. Then a visible edit, the floor in
// front of the wall turning from grass to white, must still shorten the wall's history on its publication frame to under half.
// Last, the clock's publications must keep the rebuilt section's acceleration structure (its geometry is unchanged), with
// frames bit-identical to a run that builds it anew.
static void hiddenClockCells(GiCell *cells, uint32_t n, bool lit) {
	for (uint32_t x = 9; x <= 11; x++) {
		GiCell *c = cells + giIndex(x, 7, 5, n);
		memset(c, 0, sizeof *c);
		for (int k = 0; k < 3; k++) c->albedo[k] = .3f;
		c->albedo[3] = 1;
		for (int face = 0; face < 6; face++) {
			for (int k = 0; k < 3; k++) c->faces[face][k] = .3f;
			c->faces[face][3] = 1;
		}
		c->sky[1] = lit ? 101 : 100; // the block state id, as ShadeChunkGi writes it
		c->faces[4][0] = lit ? .315f : .3f; // the back face's lit dot
	}
}
typedef struct {
	double age, spread, mean;
} HiddenRun;
static void hiddenRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, simd_float4x4 base,
                      GiCell *cells, GiParams *world, uint32_t seed, bool clock, const uint8_t *wall, HiddenRun *out) {
	const uint32_t side = world->info[0], texels = s->w * s->h;
	enum { settle = 160, measured = 192 };
	steadyRoomScene(cells, side, false);
	hiddenClockCells(cells, side, false);
	publish(g, cells, world);
	double *sum = calloc(texels, sizeof(double)), *squares = calloc(texels, sizeof(double)), age = 0, ages = 0;
	p.control = (simd_uint4){0, 2, seed, 1};
	for (int f = 0; f < settle + measured; f++) @autoreleasepool {
		if (clock && f % 4 == 0) {
			hiddenClockCells(cells, side, (f / 4) & 1);
			publish(g, cells, world);
		}
		p.control.z++;
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "hidden-clock resolve");
		p.control.w = 0;
		if (f < settle) continue;
		float *filtered = pixels(enc, s->output), *history = pixels(enc, s->filter.color[s->filter.read]);
		for (uint32_t i = 0; i < texels; i++) {
			if (!wall[i]) continue;
			double L = steadyLuma(filtered + 4 * i);
			sum[i] += L;
			squares[i] += L * L;
			age += history[4 * i + 3];
			ages++;
		}
		free(filtered);
		free(history);
	}
	double spread = 0, mean = 0, count = 0;
	for (uint32_t i = 0; i < texels; i++) {
		if (!wall[i]) continue;
		double m = sum[i] / measured;
		spread += sqrt(fmax(squares[i] / measured - m * m, 0)) / fmax(m, 1e-9);
		mean += m;
		count++;
	}
	out->age = age / fmax(ages, 1);
	out->spread = spread / fmax(count, 1);
	out->mean = mean / fmax(count, 1);
	free(sum);
	free(squares);
}
static void hiddenEdits(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                        GiParams *gp) {
	const uint32_t side = gp->info[0], texels = s->w * s->h;
	const int seeds = getenv("GI_HIDDEN_SEEDS") ? atoi(getenv("GI_HIDDEN_SEEDS")) : 2;
	check(seeds >= 1 && seeds <= 16, "hidden-edit seeds");
	giTrialsWithheld = 0;
	const simd_float4x4 base = p.projection;
	GiParams world = *gp;
	for (unsigned k = 0; k < 4; k++) world.sun[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 2, 3};
	// The wall in view: valid traced texels whose receiver is the plank face at z = 6, from one settled frame.
	steadyRoomScene(cells, side, false);
	hiddenClockCells(cells, side, false);
	publish(g, cells, &world);
	p.control = (simd_uint4){0, 2, 700000u, 1};
	for (int f = 0; f < 8; f++) {
		p.control.z++;
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "hidden-clock resolve");
		p.control.w = 0;
	}
	float *normals = pixels(enc, s->normal), *filtered = pixels(enc, s->output);
	uint8_t *wall = calloc(texels, 1);
	unsigned members = 0;
	for (uint32_t i = 0; i < texels; i++) {
		wall[i] = filtered[4 * i + 3] > 0 && normals[4 * i + 2] > .99f;
		members += wall[i];
	}
	free(normals);
	free(filtered);
	check(members > texels / 8, "the lit wall fills the view");
	HiddenRun runs[2][16];
	for (int seed = 0; seed < seeds; seed++)
		for (int clock = 0; clock < 2; clock++)
			hiddenRun(s, g, enc, scene, depth, p, base, cells, &world, 710000u + 7919u * (uint32_t)seed, clock, wall, &runs[clock][seed]);
	double age[2] = {0}, spread[2] = {0}, mean[2] = {0};
	for (int c = 0; c < 2; c++)
		for (int i = 0; i < seeds; i++) age[c] += runs[c][i].age / seeds, spread[c] += runs[c][i].spread / seeds, mean[c] += runs[c][i].mean / seeds;
	bool kept = age[1] >= .9 * age[0], still = spread[1] <= 1.15 * spread[0], same = fabs(mean[1] / mean[0] - 1) <= .01;
	printf("HIDDEN clock behind the wall (%u texels, %d seeds): mean history age %.1f, without the clock %.1f | per-texel spread %.4f, "
	       "without %.4f | mean %.5g, without %.5g | %s\n",
	       members, seeds, age[1], age[0], spread[1], spread[0], mean[1], mean[0], kept && still && same ? "ok" : "FAIL");
	// A visible edit still restarts history: the floor in front of the wall turns white.
	steadyRoomScene(cells, side, false);
	hiddenClockCells(cells, side, false);
	publish(g, cells, &world);
	p.control = (simd_uint4){0, 2, 720000u, 1};
	float before = 0, after = 0;
	for (int f = 0; f < 130; f++) @autoreleasepool {
		if (f == 129) {
			for (uint32_t x = 3; x <= 17; x++) {
				GiCell *c = cells + giIndex(x, 4, 7, side);
				for (int k = 0; k < 3; k++) c->albedo[k] = .9f;
			}
			publish(g, cells, &world);
		}
		p.control.z++;
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "hidden-clock resolve");
		p.control.w = 0;
		if (f < 128) continue;
		float *history = pixels(enc, s->filter.color[s->filter.read]);
		double a = 0, n = 0;
		for (uint32_t i = 0; i < texels; i++)
			if (wall[i]) a += history[4 * i + 3], n++;
		if (f == 128) before = (float)(a / fmax(n, 1));
		else after = (float)(a / fmax(n, 1));
		free(history);
	}
	bool restarted = before > 64 && after < .5f * before;
	printf("HIDDEN visible floor edit: wall history age %.1f before its publication, %.1f on it | %s\n", before, after, restarted ? "ok" : "FAIL");
	// The clock's publications change cells, not shapes: each section they rebuild keeps its acceleration structure
	// instead of building the same one again, and the frames are those of a run that builds it anew, bit for bit. (Of the
	// twelve publications the first repeats the scene as published and rebuilds nothing; the other eleven each rebuild the
	// clock's section.)
	uint64_t frameHash[2] = {0}, reused[2] = {0};
	for (int r = 0; r < 2; r++) {
		giSectionGeometryReuse = r == 1;
		steadyRoomScene(cells, side, false);
		hiddenClockCells(cells, side, false);
		publish(g, cells, &world);
		const uint64_t start = g->chunkGeometryReuses;
		uint64_t h = 0xcbf29ce484222325ull;
		p.control = (simd_uint4){0, 2, 730000u, 1};
		for (int f = 0; f < 48; f++) @autoreleasepool {
			if (f % 4 == 0) {
				hiddenClockCells(cells, side, (f / 4) & 1);
				publish(g, cells, &world);
			}
			p.control.z++;
			fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "hidden-clock resolve");
			p.control.w = 0;
			float *raw = pixels(enc, s->raw), *filtered = pixels(enc, s->output);
			const uint8_t *bytes[2] = {(const uint8_t *)raw, (const uint8_t *)filtered};
			for (int k = 0; k < 2; k++)
				for (size_t i = 0; i < (size_t)texels * 4 * sizeof(float); i++) h = (h ^ bytes[k][i]) * 0x100000001b3ull;
			free(raw);
			free(filtered);
		}
		frameHash[r] = h;
		reused[r] = g->chunkGeometryReuses - start;
	}
	giSectionGeometryReuse = true;
	bool shared = reused[0] == 0 && reused[1] >= 11 && frameHash[0] == frameHash[1];
	printf("HIDDEN clock publications: %llu sections kept their acceleration structure (built anew: %llu), frames %s | %s\n",
	       (unsigned long long)reused[1], (unsigned long long)reused[0], frameHash[0] == frameHash[1] ? "bit-identical" : "DIFFER",
	       shared ? "ok" : "FAIL");
	free(wall);
	bool ok = kept && still && same && restarted && shared;
	printf("%s hidden edits\n", ok ? "PASS" : "FAIL");
	check(ok, "an edit no light can cross keeps the history; a visible one restarts it");
}
