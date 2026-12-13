// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The GI flicker meter (mcgiflicker.h) against CPU statistics of the same frames.
//   GI_FLICKER_ONLY=1   validation, part of run.sh: in flash.h's scenes with flashWindow's
//                       fixed reference the meter's big jumps and largest jump equal
//                       flashWindow's; with its running mean every counter equals a CPU
//                       replica; a static scene reads zero.
//   GI_FLICKER_PORCH=1  the light memory clear and set in a night porch, per image region,
//                       over several seeds.
typedef struct {
	double v[GI_FLICKER_VALUES];
} FlickerTotals;

// One resolve, then the meter's totals for it once its completion handler has run.
static void flickerFrame(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, const GiPixelParams *p,
                         int method, FlickerTotals *sum) {
	check(mc_gipixel_resolve(s, g, enc, scene, depth, p) == method, "flicker meter resolve");
	finish(enc);
	double v[GI_FLICKER_VALUES] = {0};
	for (int tries = 0; tries < 2000; tries++) {
		check(mc_gipixel_flicker(s, v, GI_FLICKER_VALUES) == GI_FLICKER_VALUES, "flicker meter readback");
		if (v[GI_FLICKER_VALUES - 1] > 0) break;
		usleep(500);
	}
	check(v[GI_FLICKER_VALUES - 1] == 1, "one measured frame per resolve");
	for (int i = 0; i < GI_FLICKER_VALUES; i++)
		sum->v[i] = i % GI_FLICKER_IMAGE == GI_FLICKER_MAX_JUMP && i < 2 * GI_FLICKER_IMAGE ? fmax(sum->v[i], v[i]) : sum->v[i] + v[i];
}

// CPU replica of ptgi_flicker.metal for one image, optionally restricted to a region.
typedef struct {
	float *previous, *mean;
	double frameMean; // the whole image's previous mean, for the floor
	bool ready;
	// Texel-frames whose jump sits on a counted threshold (25%, 50%, 100%) to within 1e-5 of it. The kernel and the
	// replica may round those to different sides. A texel whose history halves lands on 50% exactly: common where
	// the filter leaves a young texel's light unmixed or mixes it by weights that do not depend on the light.
	double ties[3];
	// The jump energy of those on the 25% threshold, falling and rising: the energy counters may differ by it.
	double tiedEnergy[2];
} FlickerHistory;
static void flickerReplica(FlickerHistory *h, const float *image, const float *filtered, unsigned texels, float reference,
                           const uint8_t *region, double *t) {
	float floorLevel = fmaxf(1e-6f, GI_FLICKER_FLOOR * (float)h->frameMean);
	double energy = 0, valid = 0;
	for (unsigned i = 0; i < texels; i++) {
		const float *c = image + 4 * i;
		bool ok = c[3] > 0;
		float L = ok ? .2126f * c[0] + .7152f * c[1] + .0722f * c[2] : 0;
		bool compared = ok && h->ready && h->previous[i] >= 0;
		float level = reference > 0 ? reference : fmaxf(h->mean[i], floorLevel);
		float delta = compared ? L - h->previous[i] : 0, jump = compared ? fabsf(delta) / fmaxf(level, 1e-20f) : 0;
		energy += L;
		valid += ok;
		if (!region || region[i]) {
			bool up = delta > 0;
			t[GI_FLICKER_VALID] += ok;
			t[GI_FLICKER_ENERGY] += L;
			t[GI_FLICKER_COMPARED] += compared;
			t[GI_FLICKER_UP25] += up && jump > .25f;
			t[GI_FLICKER_UP50] += up && jump > .5f;
			t[GI_FLICKER_UP100] += up && jump > 1;
			t[GI_FLICKER_DOWN25] += !up && jump > .25f;
			t[GI_FLICKER_DOWN50] += !up && jump > .5f;
			t[GI_FLICKER_DOWN100] += !up && jump > 1;
			if (jump > .25f) t[up ? GI_FLICKER_UP_ENERGY : GI_FLICKER_DOWN_ENERGY] += fabsf(delta);
			t[GI_FLICKER_MAX_JUMP] = fmax(t[GI_FLICKER_MAX_JUMP], jump);
			for (int k = 0; k < 3; k++) h->ties[k] += compared && fabsf(jump - .25f * (float)(1 << k)) < 2.5e-6f * (float)(1 << k);
			if (compared && fabsf(jump - .25f) < 2.5e-6f) h->tiedEnergy[up] += fabsf(delta);
			if (filtered) {
				const float *f = filtered + 4 * i;
				float scale = fmaxf(ok ? .2126f * f[0] + .7152f * f[1] + .0722f * f[2] : 0, floorLevel);
				if (ok && L > 8 * scale) { t[GI_FLICKER_OUT8]++; t[GI_FLICKER_OUT8_ENERGY] += L; }
				if (ok && L > 32 * scale) { t[GI_FLICKER_OUT32]++; t[GI_FLICKER_OUT32_ENERGY] += L; }
			}
		}
		h->mean[i] = ok ? (compared ? h->mean[i] + (L - h->mean[i]) * GI_FLICKER_RATE : L) : 0;
		h->previous[i] = ok ? L : -1;
	}
	h->frameMean = valid ? (float)(energy / valid) : h->frameMean;
	h->ready = true;
}
static bool flickerClose(double a, double b, double relative, double absolute) {
	return fabs(a - b) <= absolute + relative * fmax(fabs(a), fabs(b));
}
static void flickerCompare(const char *what, const double *gpu, const double *cpu, bool outliers, const FlickerHistory *h) {
	static const char *names[] = {"valid", "energy", "compared", "up25", "up50", "up100", "down25", "down50", "down100",
	                              "upE", "downE", "max", "out8", "out32", "out8E", "out32E"};
	for (int k = 0; k < (outliers ? GI_FLICKER_IMAGE : GI_FLICKER_OUT8); k++) {
		// Float sums in a different order, and threshold ties of half-precision inputs: two by chance, and every
		// texel-frame the replica found on that counter's threshold. The jump energies may differ by those
		// texel-frames' jumps (one tie on the young filter's flash scenes is 2e-4 of a run's falling energy).
		bool counts = k != GI_FLICKER_ENERGY && k != GI_FLICKER_UP_ENERGY && k != GI_FLICKER_DOWN_ENERGY && k != GI_FLICKER_MAX_JUMP &&
		              k != GI_FLICKER_OUT8_ENERGY && k != GI_FLICKER_OUT32_ENERGY;
		double tied = k >= GI_FLICKER_UP25 && k <= GI_FLICKER_DOWN100 ? h->ties[(k - GI_FLICKER_UP25) % 3]
		            : k == GI_FLICKER_UP_ENERGY ? h->tiedEnergy[1] : k == GI_FLICKER_DOWN_ENERGY ? h->tiedEnergy[0] : 0;
		bool same = counts ? flickerClose(gpu[k], cpu[k], 2e-4, 2 + tied) : flickerClose(gpu[k], cpu[k], 2e-4, 1e-6 + tied);
		if (!same) fprintf(stderr, "FLICKER %s %s gpu=%.9g cpu=%.9g\n", what, names[k], gpu[k], cpu[k]);
		check(same, "flicker meter equals its CPU replica");
	}
}

static void flickerValidation(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                              GiPixelParams p, GiCell *cells, GiParams *gp) {
	const uint32_t side = gp->info[0], texels = s->w * s->h;
	GiParams dark = *gp;
	for (unsigned k = 0; k < 4; k++) dark.sun[k] = dark.sky[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	const unsigned frames = 64;
	float *luma = malloc((size_t)frames * texels * sizeof(float));
	uint8_t *mask = calloc(texels, 1);
	FlickerHistory hist[2] = {{calloc(texels, 4), calloc(texels, 4)}, {calloc(texels, 4), calloc(texels, 4)}};
	static const unsigned scenarios[] = {0, 2, 4, 5};
	for (unsigned n = 0; n < sizeof scenarios / sizeof *scenarios; n++) {
		unsigned scenario = scenarios[n];
		flashScene(cells, side, scenario);
		publish(g, cells, &dark);
		// flashWindow's reference: unfiltered, eight paths, averaged.
		p.settings = (simd_float4){1, 1, 0, 3};
		p.control = (simd_uint4){8, 2, 9000 + 1000 * scenario, 1};
		double reference = 0;
		unsigned counted = 0;
		for (unsigned f = 0; f < 64; f++) @autoreleasepool {
			p.control.z++;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "flicker reference resolve");
			p.control.w = 0;
			float *frame = pixels(enc, s->raw);
			for (unsigned i = 0; i < texels; i++) {
				reference += .2126 * frame[4*i] + .7152 * frame[4*i+1] + .0722 * frame[4*i+2];
				counted++;
			}
			free(frame);
		}
		reference /= counted;
		for (int mode = 0; mode < 2; mode++) {
			// Mode 0 fixes flashWindow's reference, mode 1 is the meter as in play.
			mc_gipixel_flicker_configure(s, 1, mode ? 0 : (float)reference);
			p.settings.z = 2;
			p.control = (simd_uint4){1, 2, 70000 + 1000 * scenario, 1};
			FlickerTotals gpu = {};
			double cpu[2][GI_FLICKER_IMAGE] = {};
			for (int i = 0; i < 2; i++) {
				hist[i].ready = false, hist[i].frameMean = 0;
				memset(hist[i].ties, 0, sizeof hist[i].ties), memset(hist[i].tiedEnergy, 0, sizeof hist[i].tiedEnergy);
			}
			for (unsigned f = 0; f < frames; f++) @autoreleasepool {
				p.control.z++;
				flickerFrame(s, g, enc, scene, depth, &p, 3, &gpu);
				p.control.w = 0;
				float *filtered = pixels(enc, s->output), *raw = pixels(enc, s->raw);
				for (unsigned i = 0; i < texels; i++) {
					luma[(size_t)f * texels + i] = .2126f * filtered[4*i] + .7152f * filtered[4*i+1] + .0722f * filtered[4*i+2];
					if (!f) mask[i] = filtered[4*i+3] > 0;
				}
				flickerReplica(hist, filtered, NULL, texels, mode ? 0 : (float)reference, NULL, cpu[0]);
				flickerReplica(hist + 1, raw, filtered, texels, mode ? 0 : (float)reference, NULL, cpu[1]);
				free(filtered); free(raw);
			}
			mc_gipixel_flicker_configure(s, 0, 0);
			const double *fil = gpu.v;
			double big = (fil[GI_FLICKER_UP25] + fil[GI_FLICKER_DOWN25]) / fmax(fil[GI_FLICKER_COMPARED], 1);
			if (!mode) {
				FlashWindow w = flashWindow(luma, mask, texels, 0, frames, reference);
				printf("FLICKER_FLASH %-14s reference=%.6f flashWindow big_jumps=%.6f max_jump=%.4f | meter big_jumps=%.6f max_jump=%.4f"
				       " compared=%.0f\n", flashNames[scenario], reference, w.bigJumps, w.maxJump, big, fil[GI_FLICKER_MAX_JUMP],
				       fil[GI_FLICKER_COMPARED]);
				check(flickerClose(big, w.bigJumps, 1e-3, 1e-6) && flickerClose(fil[GI_FLICKER_MAX_JUMP], w.maxJump, 1e-4, 1e-6),
				      "meter agrees with flashWindow");
			} else {
				printf("FLICKER_RUNNING %-14s filtered up25=%.6f down25=%.6f max=%.3f | raw up25=%.6f out8=%.6f out8E=%.4f\n",
				       flashNames[scenario], fil[GI_FLICKER_UP25] / fil[GI_FLICKER_COMPARED], fil[GI_FLICKER_DOWN25] / fil[GI_FLICKER_COMPARED],
				       fil[GI_FLICKER_MAX_JUMP], gpu.v[GI_FLICKER_IMAGE + GI_FLICKER_UP25] / gpu.v[GI_FLICKER_IMAGE + GI_FLICKER_COMPARED],
				       gpu.v[GI_FLICKER_IMAGE + GI_FLICKER_OUT8] / gpu.v[GI_FLICKER_IMAGE + GI_FLICKER_VALID],
				       gpu.v[GI_FLICKER_IMAGE + GI_FLICKER_OUT8_ENERGY] / gpu.v[GI_FLICKER_IMAGE + GI_FLICKER_ENERGY]);
			}
			flickerCompare("filtered", gpu.v, cpu[0], false, hist);
			flickerCompare("raw", gpu.v + GI_FLICKER_IMAGE, cpu[1], true, hist + 1);
		}
	}
	// A static scene: the same seed every frame, so the raw image repeats exactly.
	flashScene(cells, side, 0);
	publish(g, cells, &dark);
	mc_gipixel_flicker_configure(s, 1, 0);
	p.settings = (simd_float4){1, 1, 2, 3};
	p.control = (simd_uint4){1, 2, 4242, 1};
	FlickerTotals settle = {}, still = {};
	for (int f = 0; f < 96; f++) @autoreleasepool { flickerFrame(s, g, enc, scene, depth, &p, 3, &settle); p.control.w = 0; }
	for (int f = 0; f < 32; f++) @autoreleasepool { flickerFrame(s, g, enc, scene, depth, &p, 3, &still); }
	mc_gipixel_flicker_configure(s, 0, 0);
	// The raw image repeats exactly. The filtered one still moves by about 0.1% a frame with
	// identical input, far below the smallest counted jump.
	double jumps = 0;
	for (int i = 0; i < 2; i++)
		for (int k = GI_FLICKER_UP25; k < GI_FLICKER_MAX_JUMP; k++) jumps += still.v[i * GI_FLICKER_IMAGE + k];
	jumps += still.v[GI_FLICKER_IMAGE + GI_FLICKER_OUT8] + still.v[GI_FLICKER_IMAGE + GI_FLICKER_OUT8_ENERGY];
	printf("FLICKER_STATIC compared=%.0f/%.0f jump counts, jump energy and outliers=%g, largest jump filtered %.5f raw %.5f\n",
	       still.v[GI_FLICKER_COMPARED], still.v[GI_FLICKER_IMAGE + GI_FLICKER_COMPARED], jumps, still.v[GI_FLICKER_MAX_JUMP],
	       still.v[GI_FLICKER_IMAGE + GI_FLICKER_MAX_JUMP]);
	check(still.v[GI_FLICKER_COMPARED] > 0 && jumps == 0 && still.v[GI_FLICKER_IMAGE + GI_FLICKER_MAX_JUMP] == 0 &&
	      still.v[GI_FLICKER_MAX_JUMP] < .01, "a static scene reads zero");
	// The meter must not change the picture: the same seeds with it off and on.
	flashScene(cells, side, 4);
	publish(g, cells, &dark);
	double difference = 0;
	float *off[8];
	for (int on = 0; on < 2; on++) {
		mc_gipixel_flicker_configure(s, on, 0);
		p.control = (simd_uint4){1, 2, 5150, 1};
		for (int f = 0; f < 8; f++) @autoreleasepool {
			p.control.z++;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "flicker image resolve");
			p.control.w = 0;
			float *frame = pixels(enc, s->output);
			if (!on) off[f] = frame;
			else {
				for (unsigned i = 0; i < 4 * texels; i++) difference = fmax(difference, fabs(frame[i] - off[f][i]));
				free(frame); free(off[f]);
			}
		}
	}
	mc_gipixel_flicker_configure(s, 0, 0);
	printf("FLICKER_IMAGE largest filtered difference with the meter on %g\n", difference);
	check(difference == 0, "the meter leaves the filtered image unchanged");
	for (int i = 0; i < 2; i++) { free(hist[i].previous); free(hist[i].mean); }
	free(luma); free(mask);
	printf("PASS flicker meter: flashWindow agreement, CPU replica, static scene\n");
}
