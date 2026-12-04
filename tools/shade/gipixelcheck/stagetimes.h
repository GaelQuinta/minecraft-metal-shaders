// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_STAGE_TIMES: the in-game readout's stage timestamps (mcgitiming.h). The same frames are resolved untimed,
// then timed: the images must be identical, and the stamped total must fit inside the command buffer's own
// GPU time (which also holds the guide fills and readbacks around it).
static void restoreGuides(Enc *enc, GiPixel *s, id<MTLTexture> scene, const _Float16 *material, const _Float16 *base, float z) {
	fill(enc, s->material, material, 8);
	fill(enc, s->rasterDepth, &z, 4);
	fill(enc, s->replaced, base, 8);
	fill(enc, scene, base, 8);
	finish(enc);
}

// Waits briefly for the completion handler, which may run just after waitUntilCompleted returns.
static int readTimes(float *v) {
	int frames = 0;
	for (int tries = 0; tries < 2000 && (frames = mc_gi_timing_read(v, GI_TIMING_VALUES)) == 0; tries++) usleep(100);
	return frames;
}

static void stageTimes(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, int expect,
                       const _Float16 *material, const _Float16 *base, float z) {
	const int frames = 48, from = 16;
	// GI_SPP and GI_BOUNCES compare the cost of the quality presets' path budgets in this room.
	if (getenv("GI_SPP")) p.control.x = (p.control.x & ~15u) | (uint32_t)atoi(getenv("GI_SPP"));
	if (getenv("GI_BOUNCES")) p.control.y = (uint32_t)atoi(getenv("GI_BOUNCES"));
	// GI_STAGE_SKY_RAMP=<r>: the sky rises by r a frame, so the filter works under a changing sky as at dawn.
	const float skyRamp = getenv("GI_STAGE_SKY_RAMP") ? (float)atof(getenv("GI_STAGE_SKY_RAMP")) : 0;
	const simd_float4 sky = p.sky;
	id<MTLTexture> result = p.settings.z > .5f ? s->output : s->raw;
	// One timed frame starts the clock calibration, which needs 20 ms between its two samples.
	mc_gi_timing_enable(1);
	p.control.w = 1;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == expect, "first timed resolve");
	finish(enc);
	usleep(30000);
	float *reference = NULL;
	for (int timed = 0; timed < 2; timed++) {
		mc_gi_timing_enable(0);
		restoreGuides(enc, s, scene, material, base, z);
		double cb = 0, total = 0, trace = 0, denoise = 0, compose = 0, distant = 0, refit = 0;
		int n = 0, over = 0;
		for (int i = 0; i < frames; i++) {
			p.control.z = i;
			p.control.w = i == 0;
			p.sky.xyz = sky.xyz * powf(1 + skyRamp, (float)i);
			// (off and on again: the next frame's times replace the smoothed ones, so each frame is read alone)
			if (timed) { mc_gi_timing_enable(0); mc_gi_timing_enable(1); }
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == expect, "timed resolve");
			id<MTLCommandBuffer> buffer = [enc->cmd retain];
			finish(enc);
			double gpu = (buffer.GPUEndTime - buffer.GPUStartTime) * 1000;
			[buffer release];
			float v[GI_TIMING_VALUES];
			if (!timed || i < from) continue;
			check(readTimes(v) > 0, "a timed frame reports its stage times");
			check(v[GI_TIMING_TOTAL] > 0 && v[GI_TIMING_TRACE] > 0 && v[GI_TIMING_COMPOSE] > 0, "trace and composition are timed");
			check(expect == 1 || v[GI_TIMING_DENOISE] > 0, "the denoiser is timed");
			check(v[GI_TIMING_TRACE] + v[GI_TIMING_DISTANT] <= v[GI_TIMING_TOTAL] * 1.001f + .001f, "stages fit in the GI total");
			over += v[GI_TIMING_TOTAL] > gpu * 1.02 + .005;
			if (i < from + 4)
				printf("STAGES %d cb %.3f ms: GI %.3f, trace %.3f, distant %.3f, denoise %.3f, compose %.3f, refit %.3f\n", i, gpu,
				       v[GI_TIMING_TOTAL], v[GI_TIMING_TRACE], v[GI_TIMING_DISTANT], v[GI_TIMING_DENOISE], v[GI_TIMING_COMPOSE], v[GI_TIMING_REFIT]);
			cb += gpu;
			total += v[GI_TIMING_TOTAL];
			trace += v[GI_TIMING_TRACE];
			distant += v[GI_TIMING_DISTANT];
			denoise += v[GI_TIMING_DENOISE];
			compose += v[GI_TIMING_COMPOSE];
			refit += v[GI_TIMING_REFIT];
			n++;
		}
		float *image = pixels(enc, result);
		if (!timed) {
			reference = image;
			continue;
		}
		check(!memcmp(reference, image, result.width * result.height * 4 * sizeof(float)), "timing leaves the image unchanged");
		free(reference);
		free(image);
		check(over == 0, "the stamped GI total never exceeds the command buffer's GPU time");
		printf("STAGE_MEANS %d frames, %s: cb %.3f ms, GI %.3f, trace %.3f, distant %.3f, denoise %.3f, compose %.3f, refit %.3f\n", n,
		       expect == 2 ? "MetalFX" : expect == 3 ? "compute filter" : "raw", cb / n, total / n, trace / n, distant / n, denoise / n,
		       compose / n, refit / n);
	}
	// Off again: the resolve takes the untimed path and leaves the readout where it was.
	float before[GI_TIMING_VALUES], after[GI_TIMING_VALUES];
	mc_gi_timing_read(before, GI_TIMING_VALUES);
	mc_gi_timing_enable(0);
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == expect, "untimed resolve");
	finish(enc);
	usleep(1000);
	check(mc_gi_timing_read(after, GI_TIMING_VALUES) > 0 && !memcmp(before, after, GI_TIMING_BUILDS * sizeof(float)),
	      "no stamps while the readout is off");
	printf("PASS stage timing: identical images, totals within the command buffer\n");
}
