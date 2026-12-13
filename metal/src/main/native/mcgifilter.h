// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Included by the pixel tracer after its texture allocator. No MetalFX SDK is required.
static void giFilterReleaseImages(GiComputeFilter *f) {
	for (int i = 0; i < 2; i++) {
		[f->color[i] release];
		[f->moments[i] release];
		[f->surface[i] release];
		f->color[i] = f->moments[i] = f->surface[i] = nil;
	}
	[f->scratch release];
	f->scratch = nil;
	[f->alternate release]; f->alternate = nil;
	[f->youngExcessImage release];
	f->youngExcessImage = nil;
	[f->youngTiles release];
	f->youngTiles = nil;
	[f->priorShown release];
	f->priorShown = nil;
	f->alternateActive = f->alternateTried = false;
	f->read = 0;
}
static void giFilterYoungCompile(GiPixel *s, bool detail);
// mcgiyoung.h (mcopt.shade.ptgi.test.youngPrior and youngPaths)
static id<MTLComputePipelineState> giYoungTemporal(GiPixel *s, int key);
static id<MTLComputePipelineState> giYoungExcessSkip(GiPixel *s);
static id<MTLTexture> giYoungShownImage(GiPixel *s);
// Kernels only, no images: the preparation worker calls this before the tracer is handed over.
static void giFilterCompile(GiPixel *s) {
	GiComputeFilter *f = &s->filter;
	if (f->attempted) return;
	f->attempted = true;
	NSError *error = nil;
	if (f->temporalFunction) f->temporal = [s->device newComputePipelineStateWithFunction:f->temporalFunction error:&error];
	if (f->spatialFunction) f->spatial = [s->device newComputePipelineStateWithFunction:f->spatialFunction error:&error];
	if (!f->temporal || !f->spatial)
		fprintf(stderr, "[mcopt] GI compute denoiser: %s\n", error.localizedDescription.UTF8String ?: "missing kernels");
	giFilterYoungCompile(s, false); // (mcopt.shade.ptgi.test.youngClamp is on by default: built here, off the render thread)
}
// mcopt.shade.ptgi.test.detail (GI_TEST_DETAIL): the filter kernels specialized with function constant 57. Compiled on the
// first frame that asks for them, on the render thread (a one-off pause); without them the frame keeps the usual kernels.
static bool giFilterDetail(GiPixel *s) {
	GiComputeFilter *f = &s->filter;
	if (!f->detailTried) {
		f->detailTried = true;
		uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); // (a render-thread compile: the hitch counter counts it)
		MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
		bool on = true;
		[constants setConstantValue:&on type:MTLDataTypeBool atIndex:57];
		NSError *error = nil;
		id<MTLFunction> temporal = [[s->rayLibrary newFunctionWithName:@"gi_filter_temporal" constantValues:constants error:&error] autorelease];
		id<MTLFunction> spatial = [[s->rayLibrary newFunctionWithName:@"gi_filter_spatial" constantValues:constants error:&error] autorelease];
		if (temporal) f->temporalDetail = [s->device newComputePipelineStateWithFunction:temporal error:&error];
		if (spatial) f->spatialDetail = [s->device newComputePipelineStateWithFunction:spatial error:&error];
		if (!f->temporalDetail || !f->spatialDetail)
			fprintf(stderr, "[mcopt] GI compute denoiser, detail kernels: %s\n", error.localizedDescription.UTF8String ?: "missing kernels");
		giStall(start);
	}
	return f->temporalDetail && f->spatialDetail;
}
// mcopt.shade.ptgi.test.youngClamp: a young history's lone bright paths shared out over their surface (ptgi_denoise.metal
// giYoung), at the strength given; 0 (the default) leaves the kernels without it. Read live: neither the history nor its
// layout changes, so a toggle keeps the lighting history.
void mc_gipixel_young_clamp(GiPixel *s, float strength) {
	s->youngClamp = isfinite(strength) && strength > 0 ? fminf(strength, 16) : 0;
}
// mcopt.shade.ptgi.test.youngTiles (on by default): gi_young_excess tests a texel's youth before its 3x3 bound (most texels
// of a settled view are not young), and the temporal pass reads one flag per 8x8 tile of the excess image (set by
// gi_young_excess where a texel of the tile gives up light) and skips its 7x7 gather where no tile under the window has a
// giver. The same frames bit for bit, for less of the filter's time; off, both work everywhere as before.
void mc_gipixel_young_tiles(GiPixel *s, int on) {
	if (s) s->youngTilesOff = !on;
}
// The temporal kernel with function constant 52 set, and 57 as the detail switch has it, and the kernel gi_young_excess.
// Without the detail switch they are built with the other filter kernels (giFilterCompile, on the preparation worker in
// the game); with it on the first frame that asks for them, on the render thread (a one-off pause), as the detail kernels.
static void giFilterYoungCompile(GiPixel *s, bool detail) {
	GiComputeFilter *f = &s->filter;
	NSError *error = nil;
	if (!f->youngKernelsTried) {
		f->youngKernelsTried = true;
		// (with no constant set: it declares 72, mcopt.shade.ptgi.test.youngPaths's, which mcgiyoung.h sets in a build of its own)
		MTLFunctionConstantValues *none = [[MTLFunctionConstantValues new] autorelease];
		id<MTLFunction> excess = [[s->rayLibrary newFunctionWithName:@"gi_young_excess" constantValues:none error:&error] autorelease];
		if (excess) f->youngExcess = [s->device newComputePipelineStateWithFunction:excess error:&error];
		if (!f->youngExcess)
			fprintf(stderr, "[mcopt] GI compute denoiser, young clamp kernels: %s\n", error.localizedDescription.UTF8String ?: "missing kernels");
	}
	if (!f->youngTried[detail]) {
		f->youngTried[detail] = true;
		MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
		bool on = true;
		[constants setConstantValue:&on type:MTLDataTypeBool atIndex:52];
		if (detail) [constants setConstantValue:&on type:MTLDataTypeBool atIndex:57];
		id<MTLFunction> temporal = [[s->rayLibrary newFunctionWithName:@"gi_filter_temporal" constantValues:constants error:&error] autorelease];
		if (temporal) f->temporalYoung[detail] = [s->device newComputePipelineStateWithFunction:temporal error:&error];
		if (!f->temporalYoung[detail])
			fprintf(stderr, "[mcopt] GI compute denoiser, young clamp kernel: %s\n", error.localizedDescription.UTF8String ?: "missing kernel");
	}
}
// The kernels and the excess image for this frame, or nil to draw without the switch.
static id<MTLComputePipelineState> giFilterYoung(GiPixel *s, bool detail) {
	GiComputeFilter *f = &s->filter;
	if (!f->youngKernelsTried || !f->youngTried[detail]) {
		uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); // (a render-thread compile: the hitch counter counts it)
		giFilterYoungCompile(s, detail);
		giStall(start);
	}
	if (!f->youngExcessImage) {
		MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
		f->youngExcessImage = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI young samples' excess");
	}
	if (!f->youngTiles)
		f->youngTiles = giPixelTexture(s, MTLPixelFormatR8Uint, (s->w + 7) / 8, (s->h + 7) / 8,
		                               MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI young excess tiles");
	return f->youngExcess && f->youngExcessImage && f->youngTiles ? f->temporalYoung[detail] : nil;
}
static bool giFilterBuild(GiPixel *s) {
	GiComputeFilter *f = &s->filter;
	giFilterCompile(s);
	if (!f->temporal || !f->spatial) return false;
	if (f->scratch) return true;
	MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	for (int i = 0; i < 2; i++) {
		f->color[i] = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI diffuse irradiance history");
		// Log second moment, spatial sigma and the GI_TRY_FILTER four-frame mean luminance.
		f->moments[i] = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI log luminance moments");
		f->surface[i] = giPixelTexture(s, MTLPixelFormatRG32Uint, s->w, s->h, rw, @"GI surface guides and terrain plane");
		if (!f->color[i] || !f->moments[i] || !f->surface[i]) {
			giFilterReleaseImages(f);
			return false;
		}
	}
	f->scratch = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI primary held-light radiance");
	if (!f->scratch) giFilterReleaseImages(f);
	return f->scratch != nil;
}
static simd_float2 giProjectionJitter(const GiPixelParams *p) {
	return p->projection.columns[2].w != 0
	    ? p->projection.columns[2].xy / p->projection.columns[2].w : (simd_float2){0, 0};
}
static simd_float2 giFilterJitterMotion(GiPixel *s, const GiPixelParams *p) {
	return .5f * (s->previousComputeJitter - giProjectionJitter(p)) * p->screen.zw;
}
// Bound the lifetime of a stationary estimate by the measured change in
// illumination. A frozen light field can accumulate longer than a moving sun.
static float giRelativeRadiance(simd_float3 a, simd_float3 b) {
	float peak = fmaxf(.001f, fmaxf(simd_reduce_max(a), simd_reduce_max(b)));
	return simd_reduce_max(simd_abs(a-b)) / peak;
}
// GI_STEADY_PER_FRAME: the limit from this frame's change alone. The game moves its sky and light direction in steps
// (the atmosphere is recomputed only once the sun has moved 1e-4, every two or three frames; the shadow maps' light
// direction is quantized to 0.1 degree, a step every ~30 frames at 120 fps), so this reads 8 on a step frame and 320
// between, whatever the average rate.
static float giSteadyFrameLimit(GiPixel *s, const GiPixelParams *p) {
	float radiance = fmaxf(giRelativeRadiance(s->previousSky.xyz, p->sky.xyz),
	                       giRelativeRadiance(s->previousSun.xyz, p->sun.xyz));
	// Limit lag to about 4% of radiance or 0.01 radian of solar movement.
	float limit = .04f / fmaxf(radiance, .04f / 320);
	if (simd_reduce_max(p->sun.xyz) > .001f && simd_reduce_max(s->previousSun.xyz) > .001f &&
	    simd_length_squared(p->lightDir.xyz) > 1e-8f && simd_length_squared(s->previousLightDir.xyz) > 1e-8f) {
		float direction = simd_distance(simd_normalize(p->lightDir.xyz), simd_normalize(s->previousLightDir.xyz));
		limit = fminf(limit, .01f / fmaxf(direction, .01f / 320));
	}
	return fmaxf(8, limit);
}
// The history lengths the lag is measured at: 9 to 321 frames, geometric.
static float giSteadyLength(int i) { return 9.f * powf(321.f / 9.f, (float)i / (GI_STEADY_LENGTHS - 1)); }
// The light direction counts only while the sun shines this frame and the last, as in the per-frame rule.
static bool giSteadySunShines(const GiPixel *s, const GiPixelParams *p) {
	return simd_reduce_max(p->sun.xyz) > .001f && simd_reduce_max(s->previousSun.xyz) > .001f &&
	       simd_length_squared(p->lightDir.xyz) > 1e-8f && simd_length_squared(s->previousLightDir.xyz) > 1e-8f;
}
// The longest history whose light stays within the bound of the sky and sun it follows. The state holds the sky, sun
// and light direction as a history of n = giSteadyLength(i) frames (blend 1/n, as the filter's) would hold them; the
// lag of each, after this frame's blend, is its distance from this frame's value, against 4%/1.04 of the radiance and
// 0.01 radian of the direction. The limit is n - 1 for the longest n within both, interpolated between the lengths.
// For a sky rising smoothly by r a frame a history of n lags by r (n - 1) / (1 + r n), so this is .04 (1 + r) / r, the
// per-frame rule's limit; a direction turning by d a frame lags by about d (n - 1), so .01 / d. A sky or direction that
// moves in steps gets the limit of its average rate: a step adds only its own size to the lag, half of it on average.
// A jump that alone exceeds the bound gives 8 on its frame, and the limit grows back as the short histories catch up.
// A held sky and sun stay at their own values bit for bit: 320, as before.
static float giSteadyHistoryLimit(GiPixel *s, const GiPixelParams *p) {
	if (!s->hasLighting) return 320;
	if (p->control.x & GI_STEADY_PER_FRAME) return giSteadyFrameLimit(s, p);
	const bool direction = giSteadySunShines(s, p);
	const simd_float3 dir = direction ? simd_normalize(p->lightDir.xyz) : (simd_float3){0};
	float before = 0;
	for (int i = 0; i < GI_STEADY_LENGTHS; i++) {
		const float n = giSteadyLength(i);
		simd_float3 sky = s->steadySky[i].xyz + (p->sky.xyz - s->steadySky[i].xyz) / n;
		simd_float3 sun = s->steadySun[i].xyz + (p->sun.xyz - s->steadySun[i].xyz) / n;
		float lag = fmaxf(giRelativeRadiance(sky, p->sky.xyz), giRelativeRadiance(sun, p->sun.xyz)) * (1.04f / .04f);
		if (direction) {
			simd_float3 held = s->steadyDir[i].xyz + (p->lightDir.xyz - s->steadyDir[i].xyz) / n;
			if (simd_length_squared(held) > 1e-12f) lag = fmaxf(lag, simd_distance(simd_normalize(held), dir) / .01f);
		}
		if (lag > 1) {
			if (i == 0) return 8;
			const float shorter = giSteadyLength(i - 1);
			return fminf(320, fmaxf(8, shorter + (n - shorter) * (1 - before) / (lag - before) - 1));
		}
		before = lag;
	}
	return 320;
}
// After the frame: blend this frame's sky, sun and direction into each length's. snap (no lighting yet, or a history
// reset) starts every length at this frame's values; the direction also restarts while the sun does not shine.
static void giSteadyRemember(GiPixel *s, const GiPixelParams *p, bool snap) {
	const bool direction = !snap && giSteadySunShines(s, p);
	for (int i = 0; i < GI_STEADY_LENGTHS; i++) {
		const float n = giSteadyLength(i);
		if (snap) {
			s->steadySky[i] = p->sky;
			s->steadySun[i] = p->sun;
		} else {
			s->steadySky[i].xyz += (p->sky.xyz - s->steadySky[i].xyz) / n;
			s->steadySun[i].xyz += (p->sun.xyz - s->steadySun[i].xyz) / n;
		}
		if (direction) s->steadyDir[i].xyz += (p->lightDir.xyz - s->steadyDir[i].xyz) / n;
		else s->steadyDir[i] = p->lightDir;
	}
}
// Only an unchanged camera can revisit the same two authored faces at this
// texel. Camera motion, quality changes and a new scene publication invalidate it.
static uint32_t giAlternateMode(GiPixel *s, const GiPixelParams *p, const GiScene *scene, bool reset) {
	GiComputeFilter *f = &s->filter;
	bool eligible = scene && scene->modelRects && (s->w < s->renderW || s->h < s->renderH);
	if (eligible && !f->alternateTried) {
		f->alternateTried = true;
		f->alternate = giPixelTexture(s, MTLPixelFormatRGBA32Uint, s->w, s->h,
		                             MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI alternate model face");
	}
	simd_float2 fov = {p->projection.columns[0].x, p->projection.columns[1].y};
	bool same = f->alternateActive && !reset && eligible && f->alternateScene == scene->serial && f->alternateFrame + 1 == p->control.z &&
	            !memcmp(&f->alternateView, &p->view, sizeof(p->view)) && simd_all(f->alternateGrid == p->grid) &&
	            simd_all(f->alternateFov == fov);
	f->alternateView = p->view; f->alternateGrid = p->grid; f->alternateFov = fov;
	f->alternateScene = scene ? scene->serial : 0;
	f->alternateFrame = p->control.z; f->alternateActive = eligible && f->alternate;
	return f->alternateActive ? (same ? 2u : 1u) : 0u;
}
static bool giFilterEncode(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, uint32_t reset, const GiScene *scene) {
	if (!giFilterBuild(s)) return false;
	GiComputeFilter *f = &s->filter;
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_FILTER, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [cb computeCommandEncoderWithDescriptor:timed] : [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
	if (!c) return false;
	c.label = @"GI temporal and spatial irradiance denoising";
	int i = f->read, j = i ^ 1;
	id<MTLTexture> temporal[] = {s->raw, s->diffuse, s->normal, s->depth, s->motion, s->reactive,
	                              f->color[i], f->moments[i], f->surface[i], f->color[j], f->moments[j], f->surface[j], f->scratch};
	MTLSize grid = MTLSizeMake(s->w, s->h, 1), group = MTLSizeMake(8, 8, 1);
	const bool detail = s->detailWanted && giFilterDetail(s);
	id<MTLComputePipelineState> young = s->youngClamp > 0 ? giFilterYoung(s, detail) : nil;
	// mcgiyoung.h: the prior (this frame's light volume, and the image its blend goes to) and texels that skipped this frame
	// (the trace's schedule), each a temporal kernel of its own; without either the frame's kernels are the ones above.
	const bool priorFromImage = s->youngPrior > 0 && s->priorImage && (int)s->priorImage.width == s->w && (int)s->priorImage.height == s->h;
	id<MTLTexture> shown = s->youngPrior > 0 && (s->priorVolume || priorFromImage) ? giYoungShownImage(s) : nil;
	const bool skip = (s->youngSchedule & GI_RAY_YOUNG_SKIP) != 0;
	id<MTLComputePipelineState> youngTemporal = shown || skip
	    ? giYoungTemporal(s, (detail ? 1 : 0) | (young ? 2 : 0) | (shown ? 4 : 0) | (skip ? 8 : 0) | (shown && priorFromImage ? 16 : 0)) : nil;
	if (!youngTemporal) shown = nil;
	id<MTLComputePipelineState> excess = young && skip ? giYoungExcessSkip(s) : f->youngExcess;
	// Projection jitter is real reprojection motion, but it does not move the camera.
	simd_float2 jitter = giProjectionJitter(p);
	simd_float2 jitterMotion = reset ? (simd_float2){0, 0} : giFilterJitterMotion(s, p);
	s->previousComputeJitter = jitter;
	if (young) {
		// mcopt.shade.ptgi.test.youngClamp: each fresh sample's excess over its neighbourhood times the youth of the history
		// it will take (from the old history bank, read before the temporal pass writes the other), then shared out around it.
		id<MTLTexture> fresh[] = {s->raw, s->diffuse, s->normal, s->depth, f->scratch, f->youngExcessImage, s->motion, s->reactive,
		                          f->color[i], f->surface[i]};
		[c setBytes:p length:sizeof(*p) atIndex:0];
		[c setBytes:&s->youngClamp length:sizeof(s->youngClamp) atIndex:1];
		[c setBytes:&s->separatedHand length:sizeof(s->separatedHand) atIndex:2];
		[c setBytes:&reset length:sizeof(reset) atIndex:3];
		[c setBytes:&jitterMotion length:sizeof(jitterMotion) atIndex:4];
		[c setTextures:fresh withRange:NSMakeRange(0, 10)];
		[c setTexture:f->youngTiles atIndex:10];
		uint32_t fast = !s->youngTilesOff;
		[c setBytes:&fast length:sizeof(fast) atIndex:5];
		[c setComputePipelineState:excess ?: f->youngExcess];
		[c dispatchThreads:grid threadsPerThreadgroup:group];
	}
	[c setComputePipelineState:youngTemporal ?: young ?: detail ? f->temporalDetail : f->temporal];
	if (young) {
		[c setTexture:f->youngExcessImage atIndex:14];
		[c setTexture:f->youngTiles atIndex:18];
		uint32_t tilesOn = !s->youngTilesOff;
		[c setBytes:&tilesOn length:sizeof(tilesOn) atIndex:10];
	}
	if (shown) {
		if (priorFromImage) [c setTexture:s->priorImage atIndex:17];
		else [c setTexture:s->priorVolume atIndex:15];
		[c setTexture:shown atIndex:16];
		[c setBytes:&s->youngPrior length:sizeof(s->youngPrior) atIndex:9];
	}
	[c setBytes:p length:sizeof(*p) atIndex:0];
	[c setBytes:&reset length:sizeof(reset) atIndex:1];
	[c setBytes:&jitterMotion length:sizeof(jitterMotion) atIndex:2];
	// Keep registered block planes independent of both the moving camera and the
	// current ray volume. Low integer bits retain partial-block precision worldwide.
	simd_int3 tile = s->sceneOrigin.xyz & (simd_int3){255, 255, 255};
	simd_float4 planeOrigin = {};
	planeOrigin.xyz = p->grid.xyz - simd_make_float3(tile.x, tile.y, tile.z);
	if (scene && scene->modelRects) {
		[c setBuffer:scene->cells offset:0 atIndex:5];
		planeOrigin.w = 1;
	} else {
		simd_uint4 empty = {};
		[c setBytes:&empty length:sizeof(empty) atIndex:5];
	}
	[c setBytes:&planeOrigin length:sizeof(planeOrigin) atIndex:3];
	float steadyLimit = giSteadyHistoryLimit(s, p);
	[c setBytes:&steadyLimit length:sizeof(steadyLimit) atIndex:6];
	[c setBytes:&s->separatedHand length:sizeof(s->separatedHand) atIndex:4];
	[c setTextures:temporal withRange:NSMakeRange(0, 13)];
	uint32_t alternateMode = giAlternateMode(s, p, scene, reset);
	[c setBytes:&alternateMode length:sizeof(alternateMode) atIndex:7];
	// The edit test walks the cells; without model rects planeOrigin.w stays 0, so partial keys still ignore them.
	GiChanges edits[8];
	memcpy(edits, s->filterEdits, sizeof(edits));
	if (!scene || !scene->cells) memset(edits, 0, sizeof(edits));
	else if (!scene->modelRects && (edits[0].minimum.w > 0 || edits[4].minimum.w > 0)) [c setBuffer:scene->cells offset:0 atIndex:5];
	[c setBytes:edits length:sizeof(edits) atIndex:8];
	[c setTexture:f->alternate ?: f->surface[i] atIndex:13];
	[c dispatchThreads:grid threadsPerThreadgroup:group];
	[c setComputePipelineState:detail ? f->spatialDetail : f->spatial];
	// The temporal pass has finished reading the old history bank. Reuse it
	// for the middle spatial step, leaving current held-light radiance intact.
	for (uint32_t step = 1; step <= 4; step *= 2) {
		id<MTLTexture> spatial[] = {step == 1 ? shown ?: f->color[j] : step == 2 ? s->output : f->color[i], f->surface[j], f->moments[j],
		                            s->normal, s->depth, s->diffuse, step == 2 ? f->color[i] : s->output, f->scratch};
		[c setBytes:&step length:sizeof(step) atIndex:1];
		[c setTextures:spatial withRange:NSMakeRange(0, 8)];
		[c dispatchThreads:grid threadsPerThreadgroup:group];
	}
	[c endEncoding];
	f->read = j;
	return true;
}
