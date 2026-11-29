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
		if (f->temporalFunction) f->temporal = [s->ctx->device newComputePipelineStateWithFunction:f->temporalFunction error:&error];
		if (f->spatialFunction) f->spatial = [s->ctx->device newComputePipelineStateWithFunction:f->spatialFunction error:&error];
		if (!f->temporal || !f->spatial)
			fprintf(stderr, "[mcopt] GI compute denoiser: %s\n", error.localizedDescription.UTF8String ?: "missing kernels");
	}
	if (!f->temporal || !f->spatial) return false;
	if (f->scratch) return true;
	MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	for (int i = 0; i < 2; i++) {
		f->color[i] = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI diffuse irradiance history");
		f->moments[i] = giPixelTexture(s, MTLPixelFormatRG16Float, s->w, s->h, rw, @"GI log luminance moments");
		f->surface[i] = giPixelTexture(s, MTLPixelFormatR32Uint, s->w, s->h, rw, @"GI previous surface guides");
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
	[c setTextures:temporal withRange:NSMakeRange(0, 12)];
	[c dispatchThreads:grid threadsPerThreadgroup:group];
	[c setComputePipelineState:f->spatial];
	// The ray pass clears the diffuse-only specular guide each frame. It doubles
	// as a scratch surface when the compute denoiser owns reconstruction.
	for (uint32_t step = 1; step <= 4; step *= 2) {
		id<MTLTexture> spatial[] = {step == 1 ? f->color[j] : step == 2 ? f->scratch : s->specular, f->color[j], f->moments[j],
		                            s->normal, s->depth, s->diffuse, step == 1 ? f->scratch : step == 2 ? s->specular : s->output};
		[c setBytes:&step length:sizeof(step) atIndex:1];
		[c setTextures:spatial withRange:NSMakeRange(0, 7)];
		[c dispatchThreads:grid threadsPerThreadgroup:group];
	}
	[c endEncoding];
	f->read = j;
	return true;
}
