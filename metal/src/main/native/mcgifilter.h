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
	f->read = 0;
}
static bool giFilterBuild(GiPixel *s) {
	GiComputeFilter *f = &s->filter;
	if (!f->attempted) {
		f->attempted = true;
		NSError *error = nil;
		if (f->temporalFunction) f->temporal = [s->device newComputePipelineStateWithFunction:f->temporalFunction error:&error];
		if (f->spatialFunction) f->spatial = [s->device newComputePipelineStateWithFunction:f->spatialFunction error:&error];
		if (!f->temporal || !f->spatial)
			fprintf(stderr, "[mcopt] GI compute denoiser: %s\n", error.localizedDescription.UTF8String ?: "missing kernels");
	}
	if (!f->temporal || !f->spatial) return false;
	if (f->scratch) return true;
	MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	for (int i = 0; i < 2; i++) {
		f->color[i] = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI diffuse irradiance history");
		f->moments[i] = giPixelTexture(s, MTLPixelFormatRG16Float, s->w, s->h, rw, @"GI log luminance moments");
		f->surface[i] = giPixelTexture(s, MTLPixelFormatRG32Uint, s->w, s->h, rw, @"GI surface guides and terrain plane");
		if (!f->color[i] || !f->moments[i] || !f->surface[i]) {
			giFilterReleaseImages(f);
			return false;
		}
	}
	f->scratch = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI spatial irradiance");
	if (!f->scratch) giFilterReleaseImages(f);
	return f->scratch != nil;
}
static bool giFilterEncode(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, uint32_t reset) {
	if (!giFilterBuild(s)) return false;
	GiComputeFilter *f = &s->filter;
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
	if (!c) return false;
	c.label = @"GI temporal and spatial irradiance denoising";
	int i = f->read, j = i ^ 1;
	id<MTLTexture> temporal[] = {s->raw, s->diffuse, s->normal, s->depth, s->motion, s->reactive,
	                              f->color[i], f->moments[i], f->surface[i], f->color[j], f->moments[j], f->surface[j]};
	MTLSize grid = MTLSizeMake(s->w, s->h, 1), group = MTLSizeMake(8, 8, 1);
	[c setComputePipelineState:f->temporal];
	[c setBytes:p length:sizeof(*p) atIndex:0];
	[c setBytes:&reset length:sizeof(reset) atIndex:1];
	// Projection jitter is real reprojection motion, but it does not move the camera.
	simd_float2 jitter = p->projection.columns[2].w != 0
	    ? p->projection.columns[2].xy / p->projection.columns[2].w : (simd_float2){0, 0};
	simd_float2 jitterMotion = reset ? (simd_float2){0, 0} : .5f * (s->previousComputeJitter - jitter) * p->screen.zw;
	s->previousComputeJitter = jitter;
	[c setBytes:&jitterMotion length:sizeof(jitterMotion) atIndex:2];
	[c setTextures:temporal withRange:NSMakeRange(0, 12)];
	[c dispatchThreads:grid threadsPerThreadgroup:group];
	[c setComputePipelineState:f->spatial];
	// Alternate the final output and the private scratch image. The last pass
	// restores albedo into the output, keeping the neural input guides immutable.
	for (uint32_t step = 1; step <= 4; step *= 2) {
		id<MTLTexture> spatial[] = {step == 1 ? f->color[j] : step == 2 ? s->output : f->scratch, f->surface[j], f->moments[j],
		                            s->normal, s->depth, s->diffuse, step == 2 ? f->scratch : s->output};
		[c setBytes:&step length:sizeof(step) atIndex:1];
		[c setTextures:spatial withRange:NSMakeRange(0, 7)];
		[c dispatchThreads:grid threadsPerThreadgroup:group];
	}
	[c endEncoding];
	f->read = j;
	return true;
}
