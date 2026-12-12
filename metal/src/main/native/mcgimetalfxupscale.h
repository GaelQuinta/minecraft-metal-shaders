// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// MetalFX upscale, a trial for the replay (mc_gipixel_metalfx_upscale; no game option, off by default). Apple's
// denoised scaler (method 2) runs from the trace grid to the render size instead of 1:1, and composition takes the light
// of each render pixel from its output instead of gathering the trace grid's taps (ptgi_compose.metal, function constant
// 90). The scaler accepts an output at most 3 times its input per axis on the GPUs it supports
// (supportedInputContentMaxScaleForDevice), so a grid of a quarter of the render size has no scaler and the frame falls
// back to the compute filter. Two feeds:
//   1  the light without its albedo (gi_metalfx_unlit: raw over the diffuse albedo guide, floored at .01) and a white
//      albedo, so the scaler sees the smooth irradiance; composition multiplies by the render size's material;
//   2  the light as the 1:1 path feeds it (raw with the albedo guide); composition divides by the albedo of the taps it
//      accepts, as it does for the 1:1 MetalFX image.
// Specular albedo stays 0 and roughness 1: the traced light is diffuse transport only. The jitter is the mean offset of
// the observed raster pixel from the trace texel's centre over the grid (a quarter of a texel at a half grid, none at a
// third), in trace texels, with the sign the scaler wants (measured on a capture: the opposite sign, or none, gave larger
// errors at edges); mc_gipixel_metalfx_jitter overrides it. The energy correction (mcgimetalfxenergy.h), when on, compares
// the raw light with the render size's image where each texel sits and scales the whole render-size image. Off, nothing is
// allocated, built or encoded, and every frame is the one before.
static void giUpscaleRelease(GiPixel *s) {
	[s->upscaled release];
	[s->unlit release];
	[s->white release];
	s->upscaled = s->unlit = s->white = nil;
	s->upscaleW = s->upscaleH = 0;
}
// 0 off, 1 or 2 the feed above. The next frame reallocates the trace grid's images and the scaler.
void mc_gipixel_metalfx_upscale(GiPixel *s, int mode) {
	if (!s) return;
	s->upscaleWanted = mode == 1 || mode == 2 ? mode : 0;
}
// The jitter given to the scaler, in trace texels, in place of the grid's mean offset (on = 0: that offset again).
void mc_gipixel_metalfx_jitter(GiPixel *s, int on, float x, float y) {
	if (!s) return;
	s->upscaleJitterSet = on != 0;
	s->upscaleJitter[0] = x;
	s->upscaleJitter[1] = y;
}
// The mean, over a grid of n trace texels across a render size of r pixels, of the observed raster pixel's centre less
// the texel's centre, both in render pixels, as trace texels (giObservedRaster without a receiver's offset).
static float giUpscaleOffset(int n, int r) {
	double scale = (double)r / n, sum = 0;
	for (int i = 0; i < n; i++) sum += floor((i + .5) * scale) + .5 - (i + .5) * scale;
	return (float)(sum / n / scale);
}
// After the scaler is made at the render size: its two extra trace-grid images and the render-size output.
static bool giUpscaleAllocate(GiPixel *s, int w, int h, MTLTextureUsage colorUsage, MTLTextureUsage albedoUsage, MTLTextureUsage outputUsage) {
	MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	s->unlit = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | colorUsage, @"GI unlit radiance for the scaler");
	s->white = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | albedoUsage,
	                          @"GI white albedo for the scaler");
	s->upscaled = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->renderW, s->renderH, MTLTextureUsageShaderRead | rw | outputUsage,
	                             @"GI upscaled radiance");
	s->upscaleW = s->renderW;
	s->upscaleH = s->renderH;
	s->upscaleOffset[0] = giUpscaleOffset(w, s->renderW);
	s->upscaleOffset[1] = giUpscaleOffset(h, s->renderH);
	return s->unlit && s->white && s->upscaled;
}
// Before the scaler: the unlit light (feed 1). Built here, in the replay's synchronous mode only.
static bool giUpscaleUnlit(GiPixel *s, id<MTLCommandBuffer> cb) {
	if (!s->unlitPipeline && giRaySync) {
		NSError *error = nil;
		id<MTLFunction> f = [[s->rayLibrary newFunctionWithName:@"gi_metalfx_unlit"] autorelease];
		s->unlitPipeline = f ? [s->device newComputePipelineStateWithFunction:f error:&error] : nil;
		if (!s->unlitPipeline) fprintf(stderr, "[mcopt] GI MetalFX upscale: %s\n", error.localizedDescription.UTF8String ?: "missing kernel");
	}
	if (!s->unlitPipeline) return false;
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	c.label = @"GI unlit radiance for the scaler";
	[c setComputePipelineState:s->unlitPipeline];
	[c setTexture:s->raw atIndex:0];
	[c setTexture:s->diffuse atIndex:1];
	[c setTexture:s->unlit atIndex:2];
	[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
	[c endEncoding];
	return true;
}
