// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// MetalFX energy, a test switch (mcopt.shade.ptgi.test.metalfxEnergy, off by default; PTGI_ISOLATION.md). Apple's
// denoiser (method 2) is not linear in its input: where light arrives as rare bright samples, as in a lamp-lit room, it
// returns less than it is given (in the game's captures 22% less in a lamp-lit room at night, 9% on a lake shore by day),
// and the more so the higher the exposure it is told. It is fed as Apple documents (linear radiance, the albedo, normal,
// depth and motion guides, the exposure the image is shown at), so this is its own bias, not a wrong input. With the
// switch, two small kernels after it (ptgi_metalfx_energy.metal) keep a running mean of the raw and the denoised light
// per 32x32 tile of the trace grid and scale the denoised image by their ratio, as a smooth field, so the light it returns
// is the light traced. Off, nothing is built or encoded and the frame is the one before; the compute filter (method 3)
// never runs them.
typedef struct {
	simd_uint2 size, tiles;
	float rate, lowest, least, most;
} GiEnergyParams;
enum { GI_ENERGY_TILE = 32 }; // ptgi_metalfx_energy.metal's; each tile is summed by one 16x16 threadgroup
// The running mean's weight, after a plain mean of the first frames: about a second at 60 frames. Shorter brings back
// some of the noise of the raw light as a slow drift of the scale (1/32: 18% more frame-to-frame change in a lamp-lit
// room's captures, against 13% at 1/64).
static const float GI_ENERGY_RATE = 1.f / 64;

static void giEnergyFree(GiPixel *s) {
	[s->energyTiles release];
	s->energyTiles = nil;
}
// Java, every frame (and the fixtures): the switch, read live.
void mc_gipixel_metalfx_energy(GiPixel *s, int on) {
	if (!s) return;
	s->energyOn = on != 0;
	if (!s->energyOn) giEnergyFree(s);
}

// After MetalFX has written s->output, in the same command buffer. (The upscale trial, mcgimetalfxupscale.h: fed is the light it
// was given, denoised its render-size image.)
static void giEnergyEncode(GiPixel *s, id<MTLCommandBuffer> cb, bool reset, id<MTLTexture> fed, id<MTLTexture> denoised) {
	if (!s->energyOn) return;
	// Built with the tracer on the preparation worker (giPixelBuild); the game never compiles them on the render thread, so
	// if that failed the correction is simply not applied (it only scales brightness). Fixtures build them here as before.
	if ((!s->energyTilesPipeline || !s->energyApplyPipeline) && !giRaySync) return;
	if (!s->energyTilesPipeline || !s->energyApplyPipeline) {
		NSError *error = nil;
		id<MTLFunction> tiles = [[s->rayLibrary newFunctionWithName:@"gi_metalfx_energy_tiles"] autorelease];
		id<MTLFunction> apply = [[s->rayLibrary newFunctionWithName:@"gi_metalfx_energy_apply"] autorelease];
		s->energyTilesPipeline = tiles ? [s->device newComputePipelineStateWithFunction:tiles error:&error] : nil;
		s->energyApplyPipeline = apply ? [s->device newComputePipelineStateWithFunction:apply error:&error] : nil;
		if (!s->energyTilesPipeline || !s->energyApplyPipeline) {
			fprintf(stderr, "[mcopt] GI MetalFX energy: %s\n", error.localizedDescription.UTF8String ?: "missing kernels");
			[s->energyTilesPipeline release];
			[s->energyApplyPipeline release];
			s->energyTilesPipeline = s->energyApplyPipeline = nil;
			s->energyOn = false;
			return;
		}
	}
	GiEnergyParams e = {.size = {(uint32_t)fed.width, (uint32_t)fed.height}, .rate = GI_ENERGY_RATE,
	                    .lowest = 1e-8f, .least = .5f, .most = 2};
	e.tiles = (simd_uint2){(e.size.x + GI_ENERGY_TILE - 1) / GI_ENERGY_TILE, (e.size.y + GI_ENERGY_TILE - 1) / GI_ENERGY_TILE};
	NSUInteger length = (NSUInteger)e.tiles.x * e.tiles.y * sizeof(simd_float4);
	if (!s->energyTiles || s->energyTiles.length != length) {
		[s->energyTiles release];
		s->energyTiles = [s->device newBufferWithLength:length options:MTLResourceStorageModePrivate];
		if (!s->energyTiles) return;
		reset = true; // (its contents are undefined until the first frame has written every tile)
	}
	if (reset) e.rate = 1;
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	c.label = @"GI MetalFX energy";
	[c setBytes:&e length:sizeof e atIndex:0];
	[c setBuffer:s->energyTiles offset:0 atIndex:1];
	[c setComputePipelineState:s->energyTilesPipeline];
	[c setTexture:fed atIndex:0];
	[c setTexture:denoised atIndex:1];
	[c dispatchThreadgroups:MTLSizeMake(e.tiles.x, e.tiles.y, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
	[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
	[c setComputePipelineState:s->energyApplyPipeline];
	[c setTexture:denoised atIndex:0];
	[c dispatchThreads:MTLSizeMake(denoised.width, denoised.height, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
	[c endEncoding];
}
