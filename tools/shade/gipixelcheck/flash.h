// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Low-light stability of the compute filter. A receiver wall is lit by a dim visible lamp
// while a much brighter lamp sits behind an occluder, or reaches the wall only by leaking
// under it onto the floor. Each case reports the filtered estimate's bias against a
// many-path reference, its temporal spread and its largest single-frame jumps, shortly
// after a reset (short history) and once settled. Run with GI_FLASH_ONLY=1, and with
// GI_TRY=1 to measure remembered emitters, GI_TRY=8 for remembered bounces. The settled bias
// of a clean signal wanders by about a percent between runs: the faint bounce off the occluder
// arrives rarely. GI_FLASH_SCENES=<bit mask> selects scenes, GI_FLASH_SEED=<n> other paths.
typedef struct {
	double mean, spread, regionSpread, maxJump, bigJumps;
} FlashWindow;

static FlashWindow flashWindow(const float *luma, const uint8_t *mask, unsigned texels, unsigned first, unsigned last,
                               double reference) {
	FlashWindow r = {0};
	unsigned frames = last - first, counted = 0;
	double regionSum = 0, regionSquare = 0, jumps = 0;
	for (unsigned f = first; f < last; f++) {
		double region = 0;
		unsigned n = 0;
		for (unsigned i = 0; i < texels; i++) if (mask[i]) { region += luma[(size_t)f * texels + i]; n++; }
		region /= n;
		regionSum += region;
		regionSquare += region * region;
	}
	for (unsigned i = 0; i < texels; i++) {
		if (!mask[i]) continue;
		double sum = 0, square = 0;
		for (unsigned f = first; f < last; f++) {
			double v = luma[(size_t)f * texels + i];
			sum += v;
			square += v * v;
			if (f > first) {
				double jump = fabs(v - luma[(size_t)(f - 1) * texels + i]) / reference;
				r.maxJump = fmax(r.maxJump, jump);
				if (jump > .25) r.bigJumps++;
				jumps++;
			}
		}
		r.mean += sum / frames;
		r.spread += sqrt(fmax(square / frames - (sum / frames) * (sum / frames), 0));
		counted++;
	}
	r.mean /= counted;
	r.spread /= counted * reference;
	r.regionSpread = sqrt(fmax(regionSquare / frames - (regionSum / frames) * (regionSum / frames), 0)) / reference;
	r.bigJumps /= jumps;
	return r;
}

enum { FLASH_SCENES = 10 };
static const char *flashNames[FLASH_SCENES] = {"visible-lamp", "blocked-30x", "blocked-300x", "leak-under-wall", "five-lamps-blocked",
                                               "glowing-blocks", "five-lamps-open", "doorway", "lit-ceiling", "post-shadows"};
static void flashBlock(GiCell *cells, uint32_t side, uint32_t x, uint32_t y, uint32_t z, float albedo) {
	GiCell *c = cells + giIndex(x, y, z, side);
	c->albedo[0] = c->albedo[1] = c->albedo[2] = albedo;
	c->albedo[3] = 1;
}
// Scene 4 puts five dim lamps in view of the wall, more than a texel remembers, beside the hidden one.
// Scene 5 repeats scene 2 with luminous solid blocks, whose faces are also found by bounce rays.
// Scene 6 is scene 4 with nothing hidden: ordinary sampling at its best.
// Scenes 7 and 8 reach the wall only by bounce, unlike scene 3 from a broad patch: a lamp in the
// next room lights the floor through a doorway, and a lamp in a pit under the floor lights a ceiling.
// Scene 9 puts posts between three lamps and the wall and shades a slightly different point
// of each texel every frame, as the game's projection jitter does. Along every shadow edge a
// lamp is then visible in some frames only, which a memory of visibility must survive.
static void flashScene(GiCell *cells, uint32_t side, unsigned scenario) {
	memset(cells, 0, (size_t)side * side * side * sizeof(*cells));
	for (uint32_t y = 0; y < side; y++) for (uint32_t x = 0; x < side; x++) flashBlock(cells, side, x, y, 6, .8f);
	if (scenario == 7 || scenario == 8) {
		for (uint32_t zz = 7; zz < side; zz++) for (uint32_t x = 0; x < side; x++) {
			if (scenario == 8 && x == 10 && zz == 12) continue;
			flashBlock(cells, side, x, 4, zz, .8f);
			if (scenario == 8) flashBlock(cells, side, x, 14, zz, .8f);
		}
		if (scenario == 7)
			for (uint32_t y = 5; y <= 12; y++) for (uint32_t zz = 7; zz < side; zz++)
				if (y > 6 || zz < 10 || zz > 11) flashBlock(cells, side, 13, y, zz, .8f);
		unsigned lamp = scenario == 7 ? giIndex(19, 7, 11, side) : giIndex(10, 3, 12, side);
		for (unsigned c = 0; c < 3; c++) cells[lamp].emission[c] = 30;
		return;
	}
	if (scenario == 3)
		for (uint32_t zz = 7; zz < side; zz++) for (uint32_t x = 0; x < side; x++) {
			GiCell *floor = cells + giIndex(x, 4, zz, side);
			floor->albedo[0] = floor->albedo[1] = floor->albedo[2] = .8f;
			floor->albedo[3] = 1;
		}
	if (scenario != 3)
		for (unsigned c = 0; c < 3; c++) cells[giIndex(10, 8, 12, side)].emission[c] = 1;
	if (scenario == 9) {
		static const uint8_t lamps[2][3] = {{7, 9, 13}, {13, 7, 12}};
		for (unsigned i = 0; i < 2; i++)
			for (unsigned c = 0; c < 3; c++) cells[giIndex(lamps[i][0], lamps[i][1], lamps[i][2], side)].emission[c] = 1;
		for (uint32_t x = 6; x <= 15; x += 3) for (uint32_t y = 4; y <= 13; y++) {
			GiCell *post = cells + giIndex(x, y, 9, side);
			post->albedo[0] = post->albedo[1] = post->albedo[2] = .4f;
			post->albedo[3] = 1;
		}
	}
	if (scenario == 4 || scenario == 6) {
		static const uint8_t more[4][3] = {{6, 6, 11}, {8, 11, 12}, {11, 5, 11}, {7, 9, 13}};
		for (unsigned i = 0; i < 4; i++)
			for (unsigned c = 0; c < 3; c++) cells[giIndex(more[i][0], more[i][1], more[i][2], side)].emission[c] = 1;
	}
	if (scenario && scenario < 6) {
		float power = scenario == 1 ? 30 : 300;
		for (unsigned c = 0; c < 3; c++) cells[giIndex(16, 8, 9, side)].emission[c] = power;
		if (scenario == 5) {
			GiCell *glowing[2] = {cells + giIndex(10, 8, 12, side), cells + giIndex(16, 8, 9, side)};
			for (unsigned i = 0; i < 2; i++) {
				glowing[i]->albedo[0] = glowing[i]->albedo[1] = glowing[i]->albedo[2] = .8f;
				glowing[i]->albedo[3] = 1;
			}
		}
		for (uint32_t y = scenario == 3 ? 6 : 5; y <= 12; y++) for (uint32_t zz = 7; zz <= 12; zz++) {
			GiCell *blocker = cells + giIndex(14, y, zz, side);
			blocker->albedo[0] = blocker->albedo[1] = blocker->albedo[2] = .05f;
			blocker->albedo[3] = 1;
		}
	}
}
// Sixteen Halton offsets within a raster pixel, applied to the projection as the game applies them.
static bool flashJittered(unsigned scenario) { return scenario == 9 || getenv("GI_FLASH_JITTER") != NULL; }
static void flashJitter(GiPixelParams *p, simd_float4x4 base, unsigned frame) {
	unsigned i = frame % 16 + 1;
	float x = 0, y = 0, f = .5f;
	for (unsigned k = i; k; k >>= 1, f *= .5f) x += f * (k & 1);
	f = 1 / 3.f;
	for (unsigned k = i; k; k /= 3, f /= 3) y += f * (k % 3);
	p->prevViewProj = p->projection;
	p->projection = base;
	p->projection.columns[2].x = -(x - .5f) * 2 / p->screen.x;
	p->projection.columns[2].y = -(y - .5f) * 2 / p->screen.y;
	p->invViewProj = simd_inverse(p->projection);
}
// The remembered-emitter estimator must return the same light as the ordinary one. Compare
// the raw eight-path mean with the switch off and on over many frames, in batches that
// give the standard error of each mean. Run with GI_MEMORY_MEAN_ONLY=1. GI_MEAN_TRY=<mask>
// compares other switches the same way (8 remembered bounces, also in the scenes lit by bounce),
// and GI_MEAN_SCENES=<bit mask> selects scenes. GI_MEAN_REUSE=1 turns the deep-bounce cache
// (GI_HAS_REUSE, "Deep bounces") on for both sides, each side starting from an empty cache;
// GI_MEAN_SEED=<n> takes other paths.
static void bounceEpochGuard(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                             GiPixelParams p, GiCell *cells, GiParams *gp);
static void lightMemoryMean(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                            GiPixelParams p, GiCell *cells, GiParams *gp) {
	if (getenv("GI_MEAN_EPOCH")) {
		bounceEpochGuard(s, g, enc, scene, depth, p, cells, gp);
		return;
	}
	const uint32_t side = gp->info[0], width = s->w, height = s->h;
	// GI_MEAN_RESTARTS=1 clears the history before each batch, which measures the frames spent learning.
	const unsigned batches = getenv("GI_MEAN_BATCHES") ? atoi(getenv("GI_MEAN_BATCHES")) : 16, perBatch = getenv("GI_MEAN_FRAMES") ? atoi(getenv("GI_MEAN_FRAMES")) : 96;
	const bool restarts = getenv("GI_MEAN_RESTARTS") != NULL;
	const unsigned paths = getenv("GI_MEAN_PATHS") ? atoi(getenv("GI_MEAN_PATHS")) : 8;
	const uint32_t trial = (getenv("GI_MEAN_TRY") ? (uint32_t)atoi(getenv("GI_MEAN_TRY")) & 255 : 1) << 24;
	const bool bounces = (trial & GI_TRY_BOUNCE_REUSE) != 0, cache = getenv("GI_MEAN_REUSE") != NULL;
	const unsigned seed = getenv("GI_MEAN_SEED") ? atoi(getenv("GI_MEAN_SEED")) : 0;
	const unsigned scenes = getenv("GI_MEAN_SCENES") ? (unsigned)strtoul(getenv("GI_MEAN_SCENES"), NULL, 0) : ~0u;
	giTrialsWithheld = trial;
	GiParams dark = *gp;
	for (unsigned k = 0; k < 4; k++) dark.sun[k] = dark.sky[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 0, 3};
	p.conductor.z = cache ? 1 : 0;
	const simd_float4x4 base = p.projection;
	for (unsigned scenario = bounces ? 0 : 1; scenario < FLASH_SCENES; scenario++) {
		// Scenes 3, 7 and 8 are lit by bounce alone.
		if ((!bounces && (scenario == 3 || scenario == 7 || scenario == 8)) || !(scenes & (1u << scenario))) continue;
		flashScene(cells, side, scenario);
		publish(g, cells, &dark);
		double mean[2], error[2];
		for (unsigned on = 0; on < 2; on++) {
			if (cache && on) publish(g, cells, &dark); // a new scene revision empties the cache
			p.projection = p.prevViewProj = base;
			p.invViewProj = simd_inverse(base);
			p.control = (simd_uint4){(on ? paths | trial : 8), 2, 40000 + 5000 * scenario + 100000 * seed, 1};
			double sum = 0, square = 0;
			for (unsigned b = 0; b < batches; b++) {
				double batch = 0;
				unsigned counted = 0;
				if (restarts) p.control.w = 1;
				for (unsigned f = 0; f < perBatch; f++) {
					@autoreleasepool {
						p.control.z++;
						if (flashJittered(scenario)) flashJitter(&p, base, p.control.z);
						check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "memory mean resolve");
						p.control.w = 0;
						float *frame = pixels(enc, s->raw);
						for (unsigned y = height / 3; y < height * 2 / 3; y++)
							for (unsigned x = width / 4; x < width * 3 / 4; x++) {
								unsigned i = x + y * width;
								batch += .2126 * frame[4*i] + .7152 * frame[4*i+1] + .0722 * frame[4*i+2];
								counted++;
							}
						free(frame);
					}
				}
				batch /= counted;
				sum += batch;
				square += batch * batch;
			}
			mean[on] = sum / batches;
			error[on] = sqrt(fmax(square / batches - mean[on] * mean[on], 0) / (batches - 1));
		}
		double difference = mean[1] / mean[0] - 1, noise = sqrt(error[0]*error[0] + error[1]*error[1]) / mean[0];
		printf("%s%s %-18s off=%.6f on=%.6f difference=%+.4f standard_error=%.4f (off %.4f, on %.4f)\n",
		       trial == GI_TRY_LIGHT_MEMORY ? "MEMORY_MEAN" : "TRIAL_MEAN", cache ? "_CACHE" : "", flashNames[scenario],
		       mean[0], mean[1], difference, noise, error[0] / mean[0], error[1] / mean[0]);
		fflush(stdout);
		check(fabs(difference) < 4 * noise + .002, "a GI_TRY estimator changes the expected light");
		// With the cache on, remembered bounces stay off (mcgipixel.m): their memory is never even allocated.
		// (The cache merges its samples with atomics, so equal seeds do not give equal frames to compare.)
		if (cache && bounces) {
			printf("TRIAL_MEAN_CACHE %-18s bounce memory %s\n", flashNames[scenario], s->bounceMemory[0] ? "used" : "never allocated");
			check(!s->bounceMemory[0] && !s->bounceMemoryReady, "the deep-bounce cache keeps ordinary sampling with GI_TRY_BOUNCE_REUSE set");
		}
	}
	giTrialsWithheld = 0;
}

// Remembered bounces follow the caller's frame number in eight-frame epochs, and a frame must never
// sample from what its own paths learned. Tracing a frame number again (here the epoch start, where
// the learning memory becomes the sampling one) or stepping back into an epoch already traced must
// give the frame that a reset gives; the next frame on must use the memory (it differs from a reset).
// Run with GI_MEMORY_MEAN_ONLY=1 GI_MEAN_EPOCH=1.
enum { BOUNCE_EPOCH = 81920 }; // a multiple of the eight-frame epoch
// Warms the memory from a reset across two epoch starts up to `last`, then traces `frame`.
static float *bounceEpochFrame(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                               GiPixelParams p, uint32_t last, uint32_t frame, bool reset) {
	p.control = (simd_uint4){1 | GI_TRY_BOUNCE_REUSE, 2, 0, 1};
	for (uint32_t z = BOUNCE_EPOCH - 15; z <= last; z++) {
		@autoreleasepool {
			p.control.z = z;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "bounce epoch warm resolve");
			p.control.w = 0;
			finish(enc);
		}
	}
	p.control.z = frame;
	p.control.w = reset;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "bounce epoch resolve");
	return pixels(enc, s->raw);
}
static void bounceEpochGuard(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                             GiPixelParams p, GiCell *cells, GiParams *gp) {
	giTrialsWithheld = GI_TRY_BOUNCE_REUSE;
	GiParams dark = *gp;
	for (unsigned k = 0; k < 4; k++) dark.sun[k] = dark.sky[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 0, 3};
	const size_t channels = (size_t)s->w * s->h * 4;
	static const unsigned scenarios[] = {8, 3};
	static const struct { const char *name; uint32_t last, frame; bool fresh; } cases[] = {
		{"repeated-epoch-start", BOUNCE_EPOCH, BOUNCE_EPOCH, true},
		{"stepped-back", BOUNCE_EPOCH + 3, BOUNCE_EPOCH - 2, true},
		{"next", BOUNCE_EPOCH, BOUNCE_EPOCH + 1, false}};
	for (unsigned i = 0; i < sizeof scenarios / sizeof *scenarios; i++) {
		flashScene(cells, gp->info[0], scenarios[i]);
		publish(g, cells, &dark);
		for (unsigned c = 0; c < sizeof cases / sizeof *cases; c++) {
			float *again = bounceEpochFrame(s, g, enc, scene, depth, p, cases[c].last, cases[c].frame, false);
			float *reset = bounceEpochFrame(s, g, enc, scene, depth, p, cases[c].last, cases[c].frame, true);
			size_t differing = 0;
			for (size_t k = 0; k < channels; k++) differing += again[k] != reset[k];
			printf("BOUNCE_EPOCH %-16s %-20s frame=%u after=%u differing_channels=%zu\n", flashNames[scenarios[i]], cases[c].name,
			       cases[c].frame, cases[c].last, differing);
			fflush(stdout);
			check(cases[c].fresh ? differing == 0 : differing > 0,
			      cases[c].fresh ? "a frame number that does not advance starts the bounce memory empty"
			                     : "the next frame samples from the bounce memory");
			free(again);
			free(reset);
		}
	}
	giTrialsWithheld = 0;
	printf("PASS remembered bounces never steer the frame that learned them\n");
}

static void flashStatistics(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                            GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	(void)z;
	const uint32_t side = gp->info[0], width = s->w, height = s->h, texels = width * height;
	const char **names = flashNames;
	GiParams dark = *gp;
	for (unsigned k = 0; k < 4; k++) dark.sun[k] = dark.sky[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	uint8_t *mask = calloc(texels, 1);
	for (unsigned y = height / 3; y < height * 2 / 3; y++)
		for (unsigned x = width / 4; x < width * 3 / 4; x++) mask[x + y * width] = 1;
	const unsigned frames = 448, referenceFrames = 256;
	float *luma = malloc((size_t)frames * texels * sizeof(float));
	check(mask && luma, "flash statistics storage");
	const simd_float4x4 base = p.projection;
	const unsigned seed = getenv("GI_FLASH_SEED") ? atoi(getenv("GI_FLASH_SEED")) : 0;
	const unsigned chosen = getenv("GI_FLASH_SCENES") ? (unsigned)strtoul(getenv("GI_FLASH_SCENES"), NULL, 0) : (1u << FLASH_SCENES) - 1;
	for (unsigned scenario = 0; scenario < FLASH_SCENES; scenario++) {
		if (!(chosen & (1u << scenario))) continue;
		flashScene(cells, side, scenario);
		publish(g, cells, &dark);
		p.projection = p.prevViewProj = base;
		p.invViewProj = simd_inverse(base);
		// Reference: unfiltered, eight paths per texel, averaged over many frames.
		p.settings = (simd_float4){1, 1, 0, 3};
		p.control = (simd_uint4){8, 2, 9000 + 1000 * scenario + 100000 * seed, 1};
		double reference = 0;
		unsigned counted = 0;
		for (unsigned f = 0; f < referenceFrames; f++) {
			@autoreleasepool {
				p.control.z++;
				if (flashJittered(scenario)) flashJitter(&p, base, p.control.z);
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "flash reference resolve");
				p.control.w = 0;
				float *frame = pixels(enc, s->raw);
				for (unsigned i = 0; i < texels; i++) if (mask[i])
					reference += .2126 * frame[4*i] + .7152 * frame[4*i+1] + .0722 * frame[4*i+2];
				free(frame);
			}
		}
		for (unsigned i = 0; i < texels; i++) counted += mask[i];
		reference /= (double)referenceFrames * counted;
		// Candidate: the default one path per texel through the compute filter, from a reset.
		p.settings.z = 2;
		p.control.x = 1;
		p.control.w = 1;
		for (unsigned f = 0; f < frames; f++) {
			@autoreleasepool {
				p.control.z++;
				if (flashJittered(scenario)) flashJitter(&p, base, p.control.z);
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "flash filtered resolve");
				p.control.w = 0;
				float *frame = pixels(enc, s->output);
				for (unsigned i = 0; i < texels; i++)
					luma[(size_t)f * texels + i] = .2126f * frame[4*i] + .7152f * frame[4*i+1] + .0722f * frame[4*i+2];
				free(frame);
			}
		}
		FlashWindow early = flashWindow(luma, mask, texels, 8, 72, reference);
		FlashWindow settled = flashWindow(luma, mask, texels, 320, frames, reference);
		printf("FLASH %-16s reference=%.6f | early bias=%+.3f spread=%.3f region=%.4f max_jump=%.2f big_jumps=%.5f"
		       " | settled bias=%+.3f spread=%.3f region=%.4f max_jump=%.2f big_jumps=%.5f\n",
		       names[scenario], reference, early.mean / reference - 1, early.spread, early.regionSpread, early.maxJump, early.bigJumps,
		       settled.mean / reference - 1, settled.spread, settled.regionSpread, settled.maxJump, settled.bigJumps);
		fflush(stdout);
		check(reference > 0, "flash scene lights its receiver");
	}
	free(mask);
	free(luma);
}

// Paired GPU time of the raw one-path resolve with remembered bounces off and on, in blocks of
// frames that repeat the same seeds, alternating which state goes first. The first frames of
// each block are not timed, so the memory has refilled. Run with GI_BOUNCE_TIMING_ONLY=1.
// GI_BOUNCE_TIMING_SCENES lists flash scene numbers and porch or railing (porch.h, dim night sky),
// default 3,7,8,4. Besides the command buffer, the trace stage is read from the timing readout.
static void porchScene(GiCell *cells, uint32_t n, bool railing);
static void bounceTiming(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                         GiPixelParams p, GiCell *cells, GiParams *gp) {
	const uint32_t side = gp->info[0];
	const unsigned blocks = getenv("GI_TIMING_BLOCKS") ? atoi(getenv("GI_TIMING_BLOCKS")) : 24, warm = 8, timed = 16;
	giTrialsWithheld = GI_TRY_BOUNCE_REUSE;
	p.sun = (simd_float4){0};
	p.settings = (simd_float4){1, 0, 0, 3};
	char list[256];
	snprintf(list, sizeof list, "%s", getenv("GI_BOUNCE_TIMING_SCENES") ? getenv("GI_BOUNCE_TIMING_SCENES") : "3,7,8,4");
	// One timed frame starts the clock calibration, which needs 20 ms between its two samples.
	mc_gi_timing_enable(1);
	p.control = (simd_uint4){1, 2, 69000, 1};
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "first timed resolve");
	finish(enc);
	usleep(30000);
	for (char *next = list, *name; (name = strsep(&next, ",")) != NULL;) {
		if (!*name) continue;
		GiParams world = *gp;
		for (unsigned k = 0; k < 4; k++) world.sun[k] = world.sky[k] = 0;
		const char *label;
		if (!strcmp(name, "porch") || !strcmp(name, "railing")) {
			porchScene(cells, side, name[0] == 'r');
			world.sky[0] = .004f; world.sky[1] = .005f; world.sky[2] = .012f;
			label = name[0] == 'r' ? "porch-railing" : "porch-open";
		} else {
			unsigned scenario = (unsigned)atoi(name);
			check(scenario < FLASH_SCENES, "GI_BOUNCE_TIMING_SCENES: flash scene numbers, porch or railing");
			flashScene(cells, side, scenario);
			label = flashNames[scenario];
		}
		p.sky = (simd_float4){world.sky[0], world.sky[1], world.sky[2], 0};
		publish(g, cells, &world);
		double sum[2] = {0}, trace[2] = {0}, ratio = 0, ratioSquare = 0, traceRatio = 0, traceSquare = 0;
		for (unsigned b = 0; b < blocks; b++) {
			double block[2] = {0}, stage[2] = {0};
			for (unsigned order = 0; order < 2; order++) {
				unsigned on = order ^ (b & 1);
				p.control = (simd_uint4){1 | (on ? GI_TRY_BOUNCE_REUSE : 0), 2, 70000 + 100 * b, 1};
				for (unsigned f = 0; f < warm + timed; f++) {
					@autoreleasepool {
						p.control.z++;
						// (off and on again: the next frame's times replace the smoothed ones, so each frame is read alone)
						mc_gi_timing_enable(0);
						mc_gi_timing_enable(1);
						check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "bounce timing resolve");
						p.control.w = 0;
						id<MTLCommandBuffer> cb = [enc->cmd retain];
						finish(enc);
						if (f >= warm) {
							block[on] += (cb.GPUEndTime - cb.GPUStartTime) * 1000 / timed;
							float v[GI_TIMING_VALUES];
							int read = 0;
							for (int tries = 0; tries < 2000 && (read = mc_gi_timing_read(v, GI_TIMING_VALUES)) == 0; tries++) usleep(100);
							check(read > 0, "a timed frame reports its trace time");
							stage[on] += v[GI_TIMING_TRACE] / timed;
						}
						[cb release];
					}
				}
			}
			sum[0] += block[0] / blocks;
			sum[1] += block[1] / blocks;
			trace[0] += stage[0] / blocks;
			trace[1] += stage[1] / blocks;
			ratio += block[1] / block[0];
			ratioSquare += (block[1] / block[0]) * (block[1] / block[0]);
			traceRatio += stage[1] / stage[0];
			traceSquare += (stage[1] / stage[0]) * (stage[1] / stage[0]);
		}
		ratio /= blocks;
		traceRatio /= blocks;
		double error = sqrt(fmax(ratioSquare / blocks - ratio * ratio, 0) / (blocks - 1));
		double traceError = sqrt(fmax(traceSquare / blocks - traceRatio * traceRatio, 0) / (blocks - 1));
		printf("BOUNCE_TIMING %-18s trace %ux%u off=%.3f ms on=%.3f ms paired_ratio=%.4f standard_error=%.4f"
		       " | trace stage off=%.3f ms on=%.3f ms paired_ratio=%.4f standard_error=%.4f blocks=%u\n",
		       label, s->w, s->h, sum[0], sum[1], ratio, error, trace[0], trace[1], traceRatio, traceError, blocks);
		fflush(stdout);
	}
	mc_gi_timing_enable(0);
	giTrialsWithheld = 0;
}
