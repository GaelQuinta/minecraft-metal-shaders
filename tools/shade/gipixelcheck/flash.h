// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Low-light stability of the compute filter. A receiver wall is lit by a dim visible lamp
// while a much brighter lamp sits behind an occluder, or reaches the wall only by leaking
// under it onto the floor. Each case reports the filtered estimate's bias against a
// many-path reference, its temporal spread and its largest single-frame jumps, shortly
// after a reset (short history) and once settled. Run with GI_FLASH_ONLY=1, and with
// GI_TRY=1 to measure remembered emitters. The settled bias of a clean signal wanders
// by about a percent between runs: the faint bounce off the occluder arrives rarely.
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

static const char *flashNames[] = {"visible-lamp", "blocked-30x", "blocked-300x", "leak-under-wall", "five-lamps-blocked", "glowing-blocks", "five-lamps-open"};
// Scene 4 puts five dim lamps in view of the wall, more than a texel remembers, beside the hidden one.
// Scene 5 repeats scene 2 with luminous solid blocks, whose faces are also found by bounce rays.
// Scene 6 is scene 4 with nothing hidden: ordinary sampling at its best.
// Scene 7 puts posts between three lamps and the wall and shades a slightly different point
// of each texel every frame, as the game's projection jitter does. Along every shadow edge a
// lamp is then visible in some frames only, which a memory of visibility must survive.
static void flashScene(GiCell *cells, uint32_t side, unsigned scenario) {
	memset(cells, 0, (size_t)side * side * side * sizeof(*cells));
	for (uint32_t y = 0; y < side; y++) for (uint32_t x = 0; x < side; x++) {
	}
	if (scenario == 3)
		for (uint32_t zz = 7; zz < side; zz++) for (uint32_t x = 0; x < side; x++) {
			GiCell *floor = cells + giIndex(x, 4, zz, side);
			floor->albedo[0] = floor->albedo[1] = floor->albedo[2] = .8f;
			floor->albedo[3] = 1;
		}
	if (scenario != 3)
		for (unsigned c = 0; c < 3; c++) cells[giIndex(10, 8, 12, side)].emission[c] = 1;
	if (scenario == 7) {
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
static bool flashJittered(unsigned scenario) { return scenario == 7 || getenv("GI_FLASH_JITTER") != NULL; }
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
// give the standard error of each mean. Run with GI_MEMORY_MEAN_ONLY=1.
static void lightMemoryMean(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                            GiPixelParams p, GiCell *cells, GiParams *gp) {
	const uint32_t side = gp->info[0], width = s->w, height = s->h;
	// GI_MEAN_RESTARTS=1 clears the history before each batch, which measures the frames spent learning.
	const unsigned batches = getenv("GI_MEAN_BATCHES") ? atoi(getenv("GI_MEAN_BATCHES")) : 16, perBatch = getenv("GI_MEAN_FRAMES") ? atoi(getenv("GI_MEAN_FRAMES")) : 96;
	const bool restarts = getenv("GI_MEAN_RESTARTS") != NULL;
	const unsigned paths = getenv("GI_MEAN_PATHS") ? atoi(getenv("GI_MEAN_PATHS")) : 8;
	giTrialsWithheld = GI_TRY_LIGHT_MEMORY;
	GiParams dark = *gp;
	for (unsigned k = 0; k < 4; k++) dark.sun[k] = dark.sky[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 0, 3};
	const simd_float4x4 base = p.projection;
	for (unsigned scenario = 1; scenario < 8; scenario++) {
		if (scenario == 3) continue;
		flashScene(cells, side, scenario);
		publish(g, cells, &dark);
		double mean[2], error[2];
		for (unsigned on = 0; on < 2; on++) {
			p.projection = p.prevViewProj = base;
			p.invViewProj = simd_inverse(base);
			p.control = (simd_uint4){(on ? paths | GI_TRY_LIGHT_MEMORY : 8), 2, 40000 + 5000 * scenario, 1};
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
		printf("MEMORY_MEAN %-18s off=%.6f on=%.6f difference=%+.4f standard_error=%.4f (off %.4f, on %.4f)\n", flashNames[scenario],
		       mean[0], mean[1], difference, noise, error[0] / mean[0], error[1] / mean[0]);
		fflush(stdout);
		check(fabs(difference) < 4 * noise + .002, "remembered emitters change the expected light");
	}
	giTrialsWithheld = 0;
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
	for (unsigned scenario = 0; scenario < 7; scenario++) {
		flashScene(cells, side, scenario);
		publish(g, cells, &dark);
		p.projection = p.prevViewProj = base;
		p.invViewProj = simd_inverse(base);
		// Reference: unfiltered, eight paths per texel, averaged over many frames.
		p.settings = (simd_float4){1, 1, 0, 3};
		p.control = (simd_uint4){8, 2, 9000 + 1000 * scenario, 1};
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
