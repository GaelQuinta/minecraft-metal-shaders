// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The reference image (mcopt.shade.ptgi.test.reference, mcgireference.h): while nothing moves, every frame's raw traced
// radiance is summed and composition shows the mean. GI_REFERENCE_ONLY=1 checks, on the white-wall room:
//   - the sum equals a CPU sum of the same raw frames bit for bit, and the image the correctly rounded mean;
//   - the image converges to a many-path answer (referenceRawMean, raw frames on other seeds) with its squared error
//     falling as one over the frame count at 16, 64 and 256 frames (each frame's paths are independent);
//   - TAA jitter and a republished scene that changes nothing keep the sum; a small turn of the sun keeps it and traces
//     the held sun (bit for bit the frames of a held sun); a camera move, a scene edit, a large turn of the sun, a moved
//     entity and a settings change restart it;
//   - switched off, it leaves nothing behind: the frames that follow are those of a run that never had it.
// referenceRawMean is the many-path answer other checks compute by hand (check.m's 64-sample QUALITY reference,
// flash.h, robustness.h's robustReference, flicker.h): raw frames on given seeds, averaged per texel.

// A whole texture read back tightly packed (the bytes per texel of its format).
static void *referenceRead(Enc *e, id<MTLTexture> t, int bytes) {
	int pitch = (int)((t.width * bytes + 255) & ~255);
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
	          toBuffer:b destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:pitch * t.height];
	[c endEncoding];
	finish(e);
	uint8_t *out = malloc(t.width * t.height * bytes);
	for (NSUInteger y = 0; y < t.height; y++) memcpy(out + y * t.width * bytes, (uint8_t *)b.contents + y * pitch, t.width * bytes);
	[b release];
	return out;
}
static uint64_t referenceHash(const void *data, size_t length) {
	uint64_t h = 1469598103934665603ull;
	for (size_t i = 0; i < length; i++) h = (h ^ ((const uint8_t *)data)[i]) * 1099511628211ull;
	return h;
}

// Raw frames (no filter) on sequences seed, seed + 1, ..., averaged per texel in double precision over the frames in which
// the texel had a receiver; texels that never had one are NaN. p's paths, bounces and camera are used as given.
static double *referenceRawMean(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                int frames, uint32_t seed) {
	size_t texels = (size_t)s->w * s->h;
	double *sum = calloc(texels * 3, sizeof(double)), *count = calloc(texels, sizeof(double));
	p.settings.z = 0;
	p.control.w = 1;
	for (int f = 0; f < frames; f++) @autoreleasepool {
		p.control.z = seed + f;
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "many-path reference resolve");
		p.control.w = 0;
		_Float16 *raw = referenceRead(e, s->raw, 8);
		for (size_t i = 0; i < texels; i++) {
			if (raw[4 * i + 3] < .5f) continue;
			for (int c = 0; c < 3; c++) sum[3 * i + c] += raw[4 * i + c];
			count[i]++;
		}
		free(raw);
	}
	for (size_t i = 0; i < texels; i++)
		for (int c = 0; c < 3; c++) sum[3 * i + c] = count[i] ? sum[3 * i + c] / count[i] : NAN;
	free(count);
	return sum;
}

static int referenceStatus(GiPixel *s, int *reason) {
	*reason = 0;
	return mc_gipixel_reference_status(s, reason);
}
// One frame on the given sequence; returns the frames in the sum afterwards.
static int referenceFrame(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, uint32_t sequence,
                          int *reason) {
	p->control.z = sequence;
	check(mc_gipixel_resolve(s, g, e, scene, depth, p) == 1, "reference frames run the raw estimator, whatever filter is asked");
	p->control.w = 0;
	finish(e);
	return referenceStatus(s, reason);
}

// 24 filtered frames from a history reset under TAA jitter, hashed (raw, filtered, composed): the frames with the switch off.
static void referenceOffHashes(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                               simd_float4x4 base, uint64_t hashes[3]) {
	_Float16 colour[4] = {.5, .5, .5, 1};
	for (int k = 0; k < 3; k++) hashes[k] = 1469598103934665603ull;
	p.control.w = 1;
	for (int f = 0; f < 24; f++) @autoreleasepool {
		fill(e, scene, colour, 8);
		fixtureJitter(&p, base, f, 8, (int)p.screen.x, (int)p.screen.y);
		p.control.z = 4000 + f;
		int method = mc_gipixel_resolve(s, g, e, scene, depth, &p);
		check(method >= 1, "resolve with the reference off");
		p.control.w = 0;
		id<MTLTexture> images[3] = {s->raw, method > 1 ? s->output : s->raw, scene};
		for (int k = 0; k < 3; k++) {
			void *data = referenceRead(e, images[k], 8);
			hashes[k] = (hashes[k] ^ referenceHash(data, images[k].width * images[k].height * 8)) * 1099511628211ull;
			free(data);
		}
	}
}

static void referenceChecks(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                            GiParams *gp) {
	const size_t texels = (size_t)s->w * s->h;
	const int manyFrames = getenv("GI_REFERENCE_FRAMES") ? atoi(getenv("GI_REFERENCE_FRAMES")) : 512;
	const simd_float4x4 base = p.projection;
	int reason;
	// One path a frame, asked for the compute filter (the reference runs the raw estimator whatever is asked).
	p.control.x = 1;
	p.settings.z = 2;
	const GiPixelParams start = p;
	// The frames with the switch off, before it was ever on.
	uint64_t never[3], after[3];
	check(referenceStatus(s, &reason) == -1, "the reference is off by default");
	referenceOffHashes(s, g, e, scene, depth, start, base, never);
	// The answer: eight paths a frame on sequences no accumulated frame uses.
	GiPixelParams many = p;
	many.control.x = 8;
	double *truth = referenceRawMean(s, g, e, scene, depth, many, manyFrames, 700000);

	p.control.w = 1;
	mc_gipixel_reference(s, 1);
	check(referenceStatus(s, &reason) == 0 && reason == GI_REFERENCE_STARTED, "reference image switched on, nothing summed yet");
	float *sum = calloc(texels * 4, sizeof(float));
	double *square = calloc(texels * 3, sizeof(double)), *mean1 = calloc(texels * 3, sizeof(double));
	const int checkpoints[] = {16, 64, 256};
	double error[3] = {0}, variance = 0, shownMean = 0, truthMean = 0;
	size_t judged = 0;
	for (int f = 1, k = 0; f <= 256; f++) @autoreleasepool {
		int frames = referenceFrame(s, g, e, scene, depth, &p, 1000 + f, &reason);
		check(frames == f, "a still view adds every frame to the sum");
		check(f > 1 || reason == GI_REFERENCE_STARTED, "the first frame starts the sum");
		_Float16 *raw = referenceRead(e, s->raw, 8);
		for (size_t i = 0; i < texels; i++) {
			if (raw[4 * i + 3] < .5f) continue;
			for (int c = 0; c < 3; c++) {
				sum[4 * i + c] += (float)raw[4 * i + c]; // in float, in frame order, as the GPU adds
				square[3 * i + c] += (double)raw[4 * i + c] * raw[4 * i + c];
				mean1[3 * i + c] += raw[4 * i + c];
			}
			sum[4 * i + 3] += 1;
		}
		free(raw);
		if (f != checkpoints[k]) continue;
		id<MTLTexture> sumTexture = nil, image = mc_gipixel_reference_image(s, &sumTexture);
		check(image && sumTexture, "reference textures exist while on");
		float *gpuSum = referenceRead(e, sumTexture, 16);
		_Float16 *shown = referenceRead(e, image, 8);
		check(!memcmp(gpuSum, sum, texels * 16), "the reference sum equals the CPU sum of the same raw frames, bit for bit");
		size_t exact = 0;
		double squared = 0;
		judged = 0;
		for (size_t i = 0; i < texels; i++) {
			bool same = true;
			for (int c = 0; c < 3; c++) {
				_Float16 want = sum[4 * i + 3] > 0 ? (_Float16)(sum[4 * i + c] / sum[4 * i + 3]) : (_Float16)0;
				same &= !memcmp(&want, &shown[4 * i + c], sizeof want);
				if (sum[4 * i + 3] > 0 && !isnan(truth[3 * i + c])) {
					squared += pow((double)shown[4 * i + c] - truth[3 * i + c], 2);
					judged++;
					if (k == 2) shownMean += shown[4 * i + c], truthMean += truth[3 * i + c];
				}
			}
			exact += same;
		}
		printf("REFERENCE frames=%d exact_mean_texels=%zu/%zu\n", f, exact, texels);
		check(exact == texels, "the reference image is the correctly rounded mean of the same raw frames");
		error[k] = squared / fmax(judged, 1);
		free(gpuSum);
		free(shown);
		k++;
	}
	// Per-texel variance of one path, from the 256 frames, and what each checkpoint's squared error should be: that variance
	// over the frames, plus the answer's own (over its 8 x manyFrames paths).
	for (size_t i = 0; i < texels; i++)
		for (int c = 0; c < 3; c++) {
			if (sum[4 * i + 3] < 2 || isnan(truth[3 * i + c])) continue;
			double n = sum[4 * i + 3], m = mean1[3 * i + c] / n;
			variance += (square[3 * i + c] - n * m * m) / (n - 1);
		}
	variance /= fmax(judged, 1);
	// The sampler's sequences run across frames, so frames are not independent draws: the mean converges faster than
	// independent paths would (the squared error is about a third of that), but no slower.
	bool bounded = true;
	for (int k = 0; k < 3; k++) {
		double expected = variance / checkpoints[k] + variance / (8.0 * manyFrames);
		printf("REFERENCE frames=%d mse=%.6g independent_paths=%.6g ratio=%.3f rms=%.5f\n", checkpoints[k], error[k], expected, error[k] / expected,
		       sqrt(error[k]));
		bounded &= error[k] < 1.35 * expected;
	}
	double r1 = sqrt(error[0] / error[1]), r2 = sqrt(error[1] / error[2]);
	printf("REFERENCE rms 16/64=%.3f 64/256=%.3f (2 for one over the square root); image mean %.6f, answer %.6f (%+.3f%%)\n", r1, r2,
	       shownMean / fmax(judged, 1), truthMean / fmax(judged, 1), 100 * (shownMean / truthMean - 1));
	check(bounded, "the reference image's error is no larger than independent paths give");
	check(r1 > 1.6 && r1 < 2.5 && r2 > 1.6 && r2 < 2.5, "the reference image converges to the many-path answer, its error halving for each fourfold count");
	check(fabs(shownMean / truthMean - 1) < .005, "the reference image's mean is the many-path answer's");

	// Held view under TAA's jitter: the sum goes on.
	int frames = referenceStatus(s, &reason);
	for (int f = 0; f < 8; f++) {
		fixtureJitter(&p, base, f, 8, (int)p.screen.x, (int)p.screen.y);
		check(referenceFrame(s, g, e, scene, depth, &p, 2000 + f, &reason) == ++frames, "TAA jitter keeps the sum");
	}
	p.projection = p.prevViewProj = base;
	p.invViewProj = simd_inverse(base);
	// A camera move restarts it.
	p.grid.x += .25f;
	check(referenceFrame(s, g, e, scene, depth, &p, 2300, &reason) == 1 && reason == GI_REFERENCE_CAMERA, "a camera move restarts the sum");
	p.grid.x -= .25f;
	check(referenceFrame(s, g, e, scene, depth, &p, 2301, &reason) == 1 && reason == GI_REFERENCE_CAMERA, "moving back restarts it too");
	// A sun turned by 2 degrees keeps the sum and the held sun: the raw frames are those of a sun that did not turn.
	simd_float4 sun = p.lightDir;
	p.control.w = 1;
	check(referenceFrame(s, g, e, scene, depth, &p, 2400, &reason) == 1 && reason == GI_REFERENCE_HISTORY, "a history reset restarts the sum");
	_Float16 *held[4];
	for (int f = 0; f < 4; f++) {
		check(referenceFrame(s, g, e, scene, depth, &p, 2401 + f, &reason) == 2 + f, "held sun");
		held[f] = referenceRead(e, s->raw, 8);
	}
	p.control.w = 1;
	check(referenceFrame(s, g, e, scene, depth, &p, 2400, &reason) == 1 && reason == GI_REFERENCE_HISTORY, "restart for the turning sun");
	float turn = 2 * M_PI / 180;
	p.lightDir.xyz = simd_make_float3(sun.x * cosf(turn) - sun.y * sinf(turn), sun.x * sinf(turn) + sun.y * cosf(turn), sun.z);
	bool same = true;
	for (int f = 0; f < 4; f++) {
		check(referenceFrame(s, g, e, scene, depth, &p, 2401 + f, &reason) == 2 + f, "a 2 degree turn of the sun keeps the sum");
		_Float16 *raw = referenceRead(e, s->raw, 8);
		same &= !memcmp(raw, held[f], texels * 8);
		free(raw);
		free(held[f]);
	}
	check(same, "while the sum runs the tracer sees the sun of the frame that started it");
	p.lightDir.xyz = simd_make_float3(sun.x * cosf(3 * turn) - sun.y * sinf(3 * turn), sun.x * sinf(3 * turn) + sun.y * cosf(3 * turn), sun.z);
	check(referenceFrame(s, g, e, scene, depth, &p, 2500, &reason) == 1 && reason == GI_REFERENCE_LIGHT, "a 6 degree turn of the sun restarts the sum");
	p.lightDir = sun;
	check(referenceFrame(s, g, e, scene, depth, &p, 2501, &reason) == 1 && reason == GI_REFERENCE_LIGHT, "and turning it back too");
	// A moving entity and a settings change restart it.
	p.movers.x = 1;
	p.moverBounds[2] = (simd_float4){.1f, 0, 0, 0};
	check(referenceFrame(s, g, e, scene, depth, &p, 2600, &reason) == 1 && reason == GI_REFERENCE_ENTITIES, "a moving entity restarts the sum");
	p.moverBounds[2] = (simd_float4){0};
	check(referenceFrame(s, g, e, scene, depth, &p, 2601, &reason) == 2, "a still one does not");
	p.movers.x = 0;
	p.control.y = 3;
	check(referenceFrame(s, g, e, scene, depth, &p, 2700, &reason) == 1 && reason == GI_REFERENCE_SETTINGS, "more bounces restart the sum");
	p.control.y = 2;
	check(referenceFrame(s, g, e, scene, depth, &p, 2701, &reason) == 1 && reason == GI_REFERENCE_SETTINGS, "and back");

	// Switched off: the frames that follow are those of the run before it was ever on, bit for bit.
	mc_gipixel_reference(s, 0);
	check(referenceStatus(s, &reason) == -1 && !mc_gipixel_reference_image(s, NULL), "switched off, the reference keeps nothing");
	referenceOffHashes(s, g, e, scene, depth, start, base, after);
	printf("REFERENCE_OFF before raw=%016llx filtered=%016llx composed=%016llx; after raw=%016llx filtered=%016llx composed=%016llx\n",
	       never[0], never[1], never[2], after[0], after[1], after[2]);
	check(!memcmp(never, after, sizeof never), "switched off, the reference leaves the frames that follow as they were");

	// Publications, last (a rebuilt structure need not repeat the off frames above bit for bit: README, replay check).
	mc_gipixel_reference(s, 1);
	p.control.w = 1;
	check(referenceFrame(s, g, e, scene, depth, &p, 5000, &reason) == 1 && reason == GI_REFERENCE_STARTED, "switched on again");
	check(referenceFrame(s, g, e, scene, depth, &p, 5001, &reason) == 2, "second frame");
	publish(g, cells, gp);
	check(referenceFrame(s, g, e, scene, depth, &p, 5002, &reason) == 3, "a republished scene that changes nothing keeps the sum");
	GiCell saved = cells[giIndex(12, 10, 10, 32)];
	for (int c = 0; c < 3; c++) cells[giIndex(12, 10, 10, 32)].albedo[c] = .8f;
	cells[giIndex(12, 10, 10, 32)].albedo[3] = 1;
	publish(g, cells, gp);
	check(referenceFrame(s, g, e, scene, depth, &p, 5003, &reason) == 1 && reason == GI_REFERENCE_SCENE, "a scene edit restarts the sum");
	cells[giIndex(12, 10, 10, 32)] = saved;
	publish(g, cells, gp);
	check(referenceFrame(s, g, e, scene, depth, &p, 5004, &reason) == 1 && reason == GI_REFERENCE_SCENE, "undoing the edit restarts it too");
	check(referenceFrame(s, g, e, scene, depth, &p, 5005, &reason) == 2, "and the sum goes on after it");
	mc_gipixel_reference(s, 0);
	printf("PASS reference image: the exact mean of the raw frames, converging as one over the square root; kept by jitter, a "
	       "small turn of the sun and an empty publication; restarted by motion, edits, a turned sun and changes; off leaves nothing\n");
	free(truth);
	free(sum);
	free(square);
	free(mean1);
}
