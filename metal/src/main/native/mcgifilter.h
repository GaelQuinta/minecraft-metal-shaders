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
	f->alternateActive = f->alternateTried = false;
	f->read = 0;
}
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
static float giSteadyHistoryLimit(GiPixel *s, const GiPixelParams *p) {
	if (!s->hasLighting) return 320;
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
	[c setComputePipelineState:f->temporal];
	[c setBytes:p length:sizeof(*p) atIndex:0];
	[c setBytes:&reset length:sizeof(reset) atIndex:1];
	// Projection jitter is real reprojection motion, but it does not move the camera.
	simd_float2 jitter = giProjectionJitter(p);
	simd_float2 jitterMotion = reset ? (simd_float2){0, 0} : giFilterJitterMotion(s, p);
	s->previousComputeJitter = jitter;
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
	[c setTexture:f->alternate ?: f->surface[i] atIndex:13];
	[c dispatchThreads:grid threadsPerThreadgroup:group];
	[c setComputePipelineState:f->spatial];
	// The temporal pass has finished reading the old history bank. Reuse it
	// for the middle spatial step, leaving current held-light radiance intact.
	for (uint32_t step = 1; step <= 4; step *= 2) {
		id<MTLTexture> spatial[] = {step == 1 ? f->color[j] : step == 2 ? s->output : f->color[i], f->surface[j], f->moments[j],
		                            s->normal, s->depth, s->diffuse, step == 2 ? f->color[i] : s->output, f->scratch};
		[c setBytes:&step length:sizeof(step) atIndex:1];
		[c setTextures:spatial withRange:NSMakeRange(0, 8)];
		[c dispatchThreads:grid threadsPerThreadgroup:group];
	}
	[c endEncoding];
	f->read = j;
	return true;
}
