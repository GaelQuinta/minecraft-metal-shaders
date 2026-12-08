// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_ENERGY_LAMP_ONLY=1 (check <shaders> 320 denoise 2, GI_HEIGHT=200): the MetalFX energy switch
// (mcopt.shade.ptgi.test.metalfxEnergy, mcgimetalfxenergy.h) follows a lamp as fast as MetalFX alone and adds no flicker.
// lightedits.h's rooms, lit by its lamps alone, denoised by MetalFX (settings.z 1), its switched lamp removed and placed
// once, over the same seeds with the switch off and on. Per case, for the receivers whose settled light differs by over
// 25% between the two states: the frames until the group's mean has reached 90% of the change and stays there, its
// largest overshoot past the new level (and dip below it) after that, as a share of the change, and the worst 32x32
// texel tile's mean against its settled new level from frame 16 after the edit on. In the steady state with all lamps:
// the spread of each texel's frames about their mean over that mean (the replay's spread), the share of texel frames
// rising over 25%, 50% and 100% of the texel's mean above the frame before (the flicker meter's up25/50/100), and the
// largest such rise. The switch must reach 90% within 2 frames of the switch-off figure, overshoot no more than 8
// points of the change past it, and raise neither the spread nor up50 by more than 25% over the switch off.
// GI_ENERGY_LAMP_SEEDS (2); GI_ENERGY_LAMP_CURVE=1 prints the first seed's progress over the first 64 frames.
// Measured (2 seeds): 90% after 1 and 1.5 frames either way; overshoot past the new level off +0.096 on +0.158 for the
// removed lamp, +0.040 and +0.059 for the placed one: the switch does add a little, about 2% of the receivers' light for
// some 16 frames after a lamp goes (MetalFX's loss differs with and without the lamp, and the scale follows it over a few
// frames: a tile whose denoised light moves by a tenth keeps 3 frames). Steady: spread 0.0139 and 0.0140, up25 7e-5
// both, no texel frame rising by half its mean.
enum { ENERGY_LAMP_SETTLE = 160, ENERGY_LAMP_AFTER = 128, ENERGY_LAMP_TILE = 32 };
// One run: settle in state before, then after from frame ENERGY_LAMP_SETTLE; keeps the filtered luminance of every frame
// from the edit on (rows) and of the 128 frames before it (steady).
static void energyLampRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          simd_float4x4 base, GiCell *cells, GiParams *world, uint32_t seed, unsigned before, unsigned after,
                          float *rows, float *steady) {
	const uint32_t texels = s->w * s->h, n = world->info[0];
	lightRoomScene(cells, n, before);
	publish(g, cells, world);
	p.control = (simd_uint4){0, 2, seed, 1};
	for (int f = 0; f < ENERGY_LAMP_SETTLE + ENERGY_LAMP_AFTER; f++) @autoreleasepool {
		if (f == ENERGY_LAMP_SETTLE && after != before) {
			lightRoomScene(cells, n, after);
			publish(g, cells, world);
		}
		p.control.z++;
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 2, "MetalFX lamp resolve");
		p.control.w = 0;
		if (f < ENERGY_LAMP_SETTLE - 128) {
			finish(enc);
			continue;
		}
		float *filtered = pixels(enc, s->output), *raw = pixels(enc, s->raw);
		float *row = f < ENERGY_LAMP_SETTLE ? steady + (size_t)(f - (ENERGY_LAMP_SETTLE - 128)) * texels
		                                    : rows + (size_t)(f - ENERGY_LAMP_SETTLE) * texels;
		for (uint32_t i = 0; i < texels; i++) row[i] = raw[4 * i + 3] >= .5f ? steadyLuma(filtered + 4 * i) : -1;
		free(filtered);
		free(raw);
	}
}
static void energyLamp(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	check(s->denoiser != nil, "MetalFX's denoiser exists (macOS 26 and a device it supports)");
	const uint32_t texels = s->w * s->h;
	const int seeds = getenv("GI_ENERGY_LAMP_SEEDS") ? atoi(getenv("GI_ENERGY_LAMP_SEEDS")) : 2;
	check(seeds >= 1 && seeds <= 8, "energy lamp seeds");
	const simd_float4x4 base = p.projection;
	GiParams world = *gp;
	for (unsigned k = 0; k < 4; k++) world.sun[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 1, 3};
	float *rows = calloc((size_t)ENERGY_LAMP_AFTER * texels, sizeof(float)), *steady = calloc((size_t)128 * texels, sizeof(float));
	float *scratch = calloc((size_t)128 * texels, sizeof(float));
	double *ref[2] = {calloc(texels, sizeof(double)), calloc(texels, sizeof(double))};
	static const unsigned states[2] = {7, 5}; // all lamps; without the switched one
	static const struct { const char *name; int before, after; } cases[2] = {{"removed", 0, 1}, {"placed", 1, 0}};
	double reach[2][2] = {{0}}, over[2][2] = {{0}}, dip[2][2] = {{0}}, tile[2][2] = {{0}};
	double spread[2] = {0}, up[2][3] = {{0}}, rise[2] = {0};
	const int tw = (s->w + ENERGY_LAMP_TILE - 1) / ENERGY_LAMP_TILE, th = (s->h + ENERGY_LAMP_TILE - 1) / ENERGY_LAMP_TILE;
	for (int on = 0; on < 2; on++) {
		mc_gipixel_metalfx_energy(s, on);
		for (int seed = 0; seed < seeds; seed++) {
			const uint32_t first = 860000u + 7919u * (uint32_t)seed;
			// The settled level of each state: the last 128 frames of a run that stays in it.
			for (int k = 0; k < 2; k++) {
				energyLampRun(s, g, enc, scene, depth, p, base, cells, &world, first, states[k], states[k], rows, steady);
				memset(ref[k], 0, texels * sizeof(double));
				for (int r = 0; r < ENERGY_LAMP_AFTER; r++)
					for (uint32_t i = 0; i < texels; i++) ref[k][i] += fmax(rows[(size_t)r * texels + i], 0) / ENERGY_LAMP_AFTER;
				if (k) continue;
				// Flicker of the steady state with all lamps, over its 128 + 128 frames.
				double sp = 0, counted = 0, ups[3] = {0}, compared = 0;
				for (uint32_t i = 0; i < texels; i++) {
					if (ref[0][i] <= 0) continue;
					double m = 0, v = 0, prev = -1;
					for (int r = 0; r < 256; r++) {
						float x = r < 128 ? steady[(size_t)r * texels + i] : rows[(size_t)(r - 128) * texels + i];
						m += fmax(x, 0) / 256;
					}
					for (int r = 0; r < 256; r++) {
						float x = r < 128 ? steady[(size_t)r * texels + i] : rows[(size_t)(r - 128) * texels + i];
						v += pow(fmax(x, 0) - m, 2) / 256;
						if (prev >= 0 && x >= 0 && m > 0) {
							double jump = (x - prev) / m;
							ups[0] += jump > .25, ups[1] += jump > .5, ups[2] += jump > 1;
							rise[on] = fmax(rise[on], jump);
							compared++;
						}
						prev = x;
					}
					if (m > 0) sp += sqrt(v) / m, counted++;
				}
				spread[on] += sp / fmax(counted, 1) / seeds;
				for (int j = 0; j < 3; j++) up[on][j] += ups[j] / fmax(compared, 1) / seeds;
			}
			for (int c = 0; c < 2; c++) {
				const double *a = ref[cases[c].before], *b = ref[cases[c].after];
				energyLampRun(s, g, enc, scene, depth, p, base, cells, &world, first, states[cases[c].before], states[cases[c].after], rows,
				              scratch);
				double from = 0, to = 0, progress[ENERGY_LAMP_AFTER];
				unsigned count = 0;
				for (uint32_t i = 0; i < texels; i++)
					if (a[i] > 0 && fabs(a[i] - b[i]) > .25 * fmax(a[i], b[i])) from += a[i], to += b[i], count++;
				check(count > 100, "the switched lamp changes enough receivers");
				for (int f = 0; f < ENERGY_LAMP_AFTER; f++) {
					double m = 0;
					for (uint32_t i = 0; i < texels; i++)
						if (a[i] > 0 && fabs(a[i] - b[i]) > .25 * fmax(a[i], b[i])) m += fmax(rows[(size_t)f * texels + i], 0);
					progress[f] = (m - from) / (to - from);
				}
				if (getenv("GI_ENERGY_LAMP_CURVE") && !seed) {
					printf("ENERGY_LAMP_CURVE %s %s:", cases[c].name, on ? "on " : "off");
					for (int f = 0; f < 64; f += f < 16 ? 1 : 8) printf(" %d:%.3f", f, progress[f]);
					printf("\n");
				}
				int reached = ENERGY_LAMP_AFTER;
				for (int f = 0; f + 3 < ENERGY_LAMP_AFTER; f++)
					if (progress[f] >= .9 && progress[f + 1] >= .9 && progress[f + 2] >= .9 && progress[f + 3] >= .9) { reached = f + 1; break; }
				double most = 0, least = 0;
				for (int f = reached - 1; f < ENERGY_LAMP_AFTER && f >= 0; f++) most = fmax(most, progress[f] - 1), least = fmin(least, progress[f] - 1);
				reach[c][on] += (double)reached / seeds;
				over[c][on] += most / seeds;
				dip[c][on] += least / seeds;
				// Tiles: from frame 16 on, the worst tile's mean against its settled new level.
				double worst = 0;
				for (int ty = 0; ty < th; ty++)
					for (int tx = 0; tx < tw; tx++) {
						double settledSum = 0;
						unsigned n = 0;
						for (int y = ty * ENERGY_LAMP_TILE; y < MIN((int)s->h, (ty + 1) * ENERGY_LAMP_TILE); y++)
							for (int x = tx * ENERGY_LAMP_TILE; x < MIN((int)s->w, (tx + 1) * ENERGY_LAMP_TILE); x++)
								if (b[y * s->w + x] > 0) settledSum += b[y * s->w + x], n++;
						if (n < ENERGY_LAMP_TILE * ENERGY_LAMP_TILE / 4 || settledSum <= 0) continue;
						for (int f = 16; f < ENERGY_LAMP_AFTER; f++) {
							double m = 0;
							for (int y = ty * ENERGY_LAMP_TILE; y < MIN((int)s->h, (ty + 1) * ENERGY_LAMP_TILE); y++)
								for (int x = tx * ENERGY_LAMP_TILE; x < MIN((int)s->w, (tx + 1) * ENERGY_LAMP_TILE); x++)
									if (b[y * s->w + x] > 0) m += fmax(rows[(size_t)f * texels + y * s->w + x], 0);
							worst = fmax(worst, fabs(m / settledSum - 1));
						}
					}
				tile[c][on] += worst / seeds;
			}
		}
	}
	mc_gipixel_metalfx_energy(s, 0);
	for (int c = 0; c < 2; c++)
		printf("ENERGY_LAMP %-7s frames to 90%%: off %.1f on %.1f | overshoot off %+.3f on %+.3f | dip off %+.3f on %+.3f | worst 32x32 tile from"
		       " frame 16: off %.3f on %.3f\n", cases[c].name, reach[c][0], reach[c][1], over[c][0], over[c][1], dip[c][0], dip[c][1], tile[c][0],
		       tile[c][1]);
	printf("ENERGY_LAMP steady: spread off %.4f on %.4f | up25 off %.5f on %.5f | up50 off %.5f on %.5f | up100 off %.5f on %.5f |"
	       " largest rise off %.2f on %.2f\n", spread[0], spread[1], up[0][0], up[1][0], up[0][1], up[1][1], up[0][2], up[1][2], rise[0], rise[1]);
	for (int c = 0; c < 2; c++) {
		check(reach[c][1] <= reach[c][0] + 2, "with the MetalFX energy switch a lamp's light reaches 90% as soon as without it");
		check(over[c][1] <= over[c][0] + .08, "the MetalFX energy switch adds little overshoot after a lamp change");
	}
	check(spread[1] <= 1.25 * spread[0] && up[1][1] <= 1.25 * up[0][1] + 1e-5, "the MetalFX energy switch adds no flicker to a steady lamp-lit room");
	printf("PASS the MetalFX energy switch follows a lamp as MetalFX does and adds no flicker\n");
	free(rows);
	free(steady);
	free(scratch);
	free(ref[0]);
	free(ref[1]);
}
