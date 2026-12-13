// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Two prototypes for a young lighting history (after a reset, on a newly revealed surface, on a moving model), each behind a
// test switch that is off by default (docs/dev/PTGI_ISOLATION.md). Included by mcgipixel.m after the compute filter;
// GI-only. Off, nothing here is compiled into a kernel, allocated, encoded or bound.
//
// mcopt.shade.ptgi.test.youngPrior (mc_gipixel_young_prior): a world-space prior. The translucent preview's light volume
// (mcgitranslucent.h: an ambient cube per block over GI_TRANSLUCENT_BLOCKS around the camera, refreshed one face a frame
// into a running mean, never the direct sun) also runs for it, and the compute filter shows a young history blended with
// that volume's light at its surface (ptgi_denoise.metal giYoungPrior): the prior counts as `frames` frames of history
// while the history is young and as nothing from GI_PRIOR_FADE frames on. The history keeps the texel's own samples. With
// the prior on, a lighting reset does not restart the volume (it holds world-space light, which a camera jump, a hitch or a
// change of options leaves as it was); a new or moved-away volume adds an estimate to all six faces of every texel for
// `warm` frames after its first (its warm-up), then one face a frame again.
//
// mcopt.shade.ptgi.test.youngPaths (mc_gipixel_young_paths): the path budget follows the history's length. Bit 0
// (GI_RAY_YOUNG_PATHS): a texel whose history is under GI_YOUNG_FRAMES frames traces GI_YOUNG_EXTRA more paths per path.
// Bit 1 (GI_RAY_YOUNG_SKIP): a texel whose history is GI_YOUNG_SETTLED frames or more traces only on every other frame in
// a held view under a held sky, which pays for the young texels' paths over time; the compute filter keeps its history as
// it was on the other frames. Only with the compute filter (MetalFX keeps its own history and cannot be told a texel has no
// sample), not under the reference image and not with the deep-bounce cache (GI_RAY_REUSE, whose estimates assume the
// receiver's own sampling). youngTally records what the trace did at each texel, for the fixtures. A dynamic-resolution
// resize (Hold frame rate changing the trace grid) restarts every texel's history on a frame that is already over budget:
// for GI_YOUNG_QUIET frames after it the young texels trace their plain paths (the trace's moverBounds[86].w, a lane
// nothing else uses, set to 1), unless another restart (a reset, a teleport, a change of options, a recentred scene)
// comes in between, which keeps its added paths.
enum { GI_YOUNG_QUIET = 4 }; // (ptgi_transport_types.metal GI_YOUNG_FRAMES: the histories a resize restarted are young that long)
void mc_gipixel_young_prior(GiPixel *s, float frames, int warm) {
	if (!s) return;
	s->youngPrior = isfinite(frames) && frames > 0 ? fminf(frames, 16) : 0;
	s->priorWarmFrames = warm < 0 ? 0 : warm > 15 ? 15 : warm;
}
// The fixtures only: the prior read per texel from this image (incident light per unit albedo in rgb, its weight in alpha,
// at the trace grid) instead of the light volume, as a finer world-space cache's lookup would hand it over. nil: the volume.
void mc_gipixel_young_prior_image(GiPixel *s, id<MTLTexture> image) {
	if (s) s->priorImage = image;
}
void mc_gipixel_young_paths(GiPixel *s, int mode) {
	if (s) s->youngPaths = (uint32_t)mode & 3u;
}
// mcopt.shade.ptgi.test.youngPaths.budget: at most this share (0 to 1) of the valid trace texels take the added young paths in
// a frame; 0 (the default) none is set and every young texel takes them, as before. From the young and valid counts of two
// frames back (gi_young_count, shared buffers in a ring of three, so the read never waits), each young texel takes them with
// the chance budget x valid / young (a hashed ticket per 8x8 tile that changes every frame, in the trace: a SIMD group
// takes the added paths together or not at all), so every young texel gets its turn; the added paths are plain samples, so
// taking fewer biases nothing. The counts are two frames old: on the first two frames of a sudden reveal (a fast turn, a cut)
// the chance is still the one from before it, usually no limit, and the budget binds from the third frame; during a steady
// turn it binds every frame.
void mc_gipixel_young_budget(GiPixel *s, float share) {
	if (s) s->youngBudget = isfinite(share) && share > 0 ? fminf(share, 1) : 0;
}
// The chance for this frame (0: no limit), before the trace.
static float giYoungBudgetChance(GiPixel *s) {
	if (!(s->youngBudget > 0) || !s->youngCounts[(s->youngCountFrame + 1) % 3]) return 0;
	const uint32_t *c = s->youngCounts[(s->youngCountFrame + 1) % 3].contents; // written two frames ago
	if (!c[0] || !c[1]) return 0;
	float chance = s->youngBudget * (float)c[1] / (float)c[0];
	return chance >= 1 ? 0 : fmaxf(chance, 1e-4f);
}
// After the trace, in its encoder: count this frame's young and valid texels into the ring's next buffer.
static void giYoungBudgetCount(GiPixel *s, id<MTLComputeCommandEncoder> c) {
	if (!(s->youngBudget > 0) || !s->youngTally || !s->youngCount) return; // (the kernel is built with the tracer)
	s->youngCountFrame = (s->youngCountFrame + 1) % 3;
	id<MTLBuffer> b = s->youngCounts[s->youngCountFrame];
	if (!b) b = s->youngCounts[s->youngCountFrame] = [s->device newBufferWithLength:16 options:MTLResourceStorageModeShared];
	memset(b.contents, 0, 8);
	[c memoryBarrierWithScope:MTLBarrierScopeTextures];
	[c setComputePipelineState:s->youngCount];
	[c setTexture:s->youngTally atIndex:0];
	[c setBuffer:b offset:0 atIndex:0];
	[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}
static void giYoungRelease(GiPixel *s) {
	[s->youngTally release];
	s->youngTally = nil;
}
// The ray flags of this frame's schedule, before the trace: with the compute filter only, once its history exists, and the
// skip only while the global steady history limit is the held sky's and the frame does not restart the history for a
// change of light (the trace cannot tell that restart: it reads the history's old lengths, so no texel gets the added paths
// on that frame; one the filter restarts by itself, a reset, a resize or a camera jump, the trace does see, from the
// raster jitter the filter hands it).
static uint32_t giYoungSchedule(GiPixel *s, const GiPixelParams *p, bool computeFilter, bool lightingChanged, bool reuse) {
	GiComputeFilter *f = &s->filter;
	// The quiet frames: the resize's own (which, the filter's images new, traces without a schedule) and GI_YOUNG_QUIET more.
	if (s->youngResized) s->youngQuiet = GI_YOUNG_QUIET + 1;
	else if (s->reset || p->control.w) s->youngQuiet = 0;
	s->youngResized = false;
	s->youngQuieted = s->youngQuiet > 0;
	if (s->youngQuiet > 0) s->youngQuiet--;
	if (!s->youngPaths || !computeFilter || s->reference || reuse || p->settings.y == 3 || !f->scratch || !f->color[f->read]) {
		giYoungRelease(s);
		return 0;
	}
	GiRayFlags flags = (s->youngPaths & 1u) ? GI_RAY_YOUNG_PATHS : 0;
	if ((s->youngPaths & 2u) && !lightingChanged && giSteadyHistoryLimit(s, p) >= 320) flags |= GI_RAY_YOUNG_SKIP;
	if (flags && (!s->youngTally || (int)s->youngTally.width != s->w || (int)s->youngTally.height != s->h)) {
		giYoungRelease(s);
		s->youngTally = giPixelTexture(s, MTLPixelFormatR8Uint, s->w, s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                               @"GI young paths per texel");
	}
	return s->youngTally ? flags : 0;
}
// The compute filter's temporal kernel for the switches that specialise it: 1 detail (57), 2 young clamp (52), 4 the prior
// (78), 8 the skip (72), 16 the prior from an image (74, the fixtures' only). Compiled on the first frame that asks for it, on the render thread (a one-off pause, as the detail
// kernels). Variants without 4 and 8 are the filter's own (giFilterCompile, giFilterDetail, giFilterYoung).
static id<MTLComputePipelineState> giYoungTemporal(GiPixel *s, int key) {
	GiComputeFilter *f = &s->filter;
	key &= 31;
	if (!f->temporalVariantTried[key]) {
		f->temporalVariantTried[key] = true;
		uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); // (a render-thread compile: the hitch counter counts it)
		MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
		bool on = true;
		if (key & 1) [constants setConstantValue:&on type:MTLDataTypeBool atIndex:57];
		if (key & 2) [constants setConstantValue:&on type:MTLDataTypeBool atIndex:52];
		if (key & 4) [constants setConstantValue:&on type:MTLDataTypeBool atIndex:78];
		if (key & 8) [constants setConstantValue:&on type:MTLDataTypeBool atIndex:72];
		if (key & 16) [constants setConstantValue:&on type:MTLDataTypeBool atIndex:74];
		NSError *error = nil;
		id<MTLFunction> temporal = [[s->rayLibrary newFunctionWithName:@"gi_filter_temporal" constantValues:constants error:&error] autorelease];
		if (temporal) f->temporalVariant[key] = [s->device newComputePipelineStateWithFunction:temporal error:&error];
		if (!f->temporalVariant[key])
			fprintf(stderr, "[mcopt] GI compute denoiser, young history kernel %d: %s\n", key, error.localizedDescription.UTF8String ?: "missing kernel");
		giStall(start);
	}
	return f->temporalVariant[key];
}
// gi_young_excess for texels that may have skipped (function constant 72), likewise.
static id<MTLComputePipelineState> giYoungExcessSkip(GiPixel *s) {
	GiComputeFilter *f = &s->filter;
	if (!f->youngExcessSkipTried) {
		f->youngExcessSkipTried = true;
		uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
		bool on = true;
		[constants setConstantValue:&on type:MTLDataTypeBool atIndex:72];
		NSError *error = nil;
		id<MTLFunction> excess = [[s->rayLibrary newFunctionWithName:@"gi_young_excess" constantValues:constants error:&error] autorelease];
		if (excess) f->youngExcessSkip = [s->device newComputePipelineStateWithFunction:excess error:&error];
		if (!f->youngExcessSkip)
			fprintf(stderr, "[mcopt] GI compute denoiser, young excess kernel with skipping: %s\n", error.localizedDescription.UTF8String ?: "missing kernel");
		giStall(start);
	}
	return f->youngExcessSkip;
}
// The image the prior's blend goes to (the first spatial step's input while the prior is on), or nil.
static id<MTLTexture> giYoungShownImage(GiPixel *s) {
	GiComputeFilter *f = &s->filter;
	if (!f->priorShown)
		f->priorShown = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                               @"GI young history shown with its prior");
	return f->priorShown;
}
