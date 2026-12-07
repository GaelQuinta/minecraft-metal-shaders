// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// mcopt.shade.ptgi.test.shafts: the mod's volumetric light (mcvl.m, vl.metal) with traced visibility. Included by
// mcgipixel.m after the ray pipelines; GI-only.
//
// GI traces the sun's (or moon's) visibility into a volume over the near scene (gi_shaft_volume in ptgi_shafts.metal) and
// compiles the volumetric light's march once more with MCOPT_GI defined, which reads that volume in place of the shadow
// map inside it (vlTracedShadow). mcvl.m asks for both with one guarded call (mc_gipixel_vl_traced) and otherwise runs as
// it always has: its medium, colour, phase, range, strength, sliders, temporal pass and final-pass blend are the author's,
// and nothing else is added to the frame.
enum { GI_SHAFT_VOLUME_BLOCKS = 64, GI_SHAFT_TEXELS_PER_BLOCK = 2, GI_SHAFT_SLICES = 8 };
typedef struct {
	simd_int4 origin; // the volume's corner in grid-local blocks, w the slice phase (-1: all)
	simd_uint4 size;  // texels, w texels per block
} GiShaftVolume;
_Static_assert(sizeof(GiShaftVolume) == 32, "GI shaft volume ABI");

// The volumetric light's march compiled with MCOPT_GI (plain and the air-mode far-cascade variant), built off the render
// thread from the source Java hands over once (mc_gipixel_vl_source); nil until ready or if the build failed.
static id<MTLRenderPipelineState> giVlMarch[2];
static atomic_int giVlMarchState; // 0 none, 1 building, 2 done (either way)

// indoor (mcopt.shade.ptgi.test.shafts.indoor, 0 to 1): how far the volumetric light's air sun, gated indoors by the sky
// light around the camera, opens where the traced volume says the sun reaches (vlTracedIndoor); 0 keeps the author's gate.
static float giShaftIndoor = 1;
void mc_gipixel_shafts(GiPixel *s, int on, float indoor) {
	if (!s) return;
	s->shafts = on != 0;
	giShaftIndoor = fminf(fmaxf(indoor, 0), 1);
	if (!s->shafts) {
		if (currentShaftVolume == s->shaftVolume) currentShaftVolume = nil;
		[s->shaftVolume release];
		s->shaftVolume = nil;
	}
}

// The volumetric light's source with MCOPT_GI defined in front of vl.metal (ShadePixelGi). Builds its march pipelines as
// mcvl.m does (psoFc: the HDR constant, the air-mode far-cascade pair, RGBA16F + R8 + R16F targets) on a background queue.
void mc_gipixel_vl_source(GiPixel *s, const char *source) {
	if (!s || !source) return;
	int expected = 0;
	if (!atomic_compare_exchange_strong(&giVlMarchState, &expected, 1)) return;
	NSString *text = [[NSString alloc] initWithUTF8String:source];
	id<MTLDevice> device = [s->device retain];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		@autoreleasepool {
			MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
			o.languageVersion = MTLLanguageVersion3_0;
			o.mathMode = mc_math();
			NSError *e = nil;
			id<MTLLibrary> lib = [[device newLibraryWithSource:text options:o error:&e] autorelease];
			if (!lib) fprintf(stderr, "[mcopt] GI traced volumetric light: %s\n", e.localizedDescription.UTF8String);
			for (int airFar = 0; lib && airFar < 2; airFar++) {
				MTLFunctionConstantValues *fc = [[MTLFunctionConstantValues new] autorelease];
				bool yes = true;
				[fc setConstantValue:&yes type:MTLDataTypeBool atIndex:0];
				if (airFar) {
					[fc setConstantValue:&yes type:MTLDataTypeBool atIndex:1];
					[fc setConstantValue:&yes type:MTLDataTypeBool atIndex:2];
				}
				id<MTLFunction> fs = [[lib newFunctionWithName:@"vl_march" constantValues:fc error:&e] autorelease];
				MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
				pd.label = airFar ? @"vl_march_air_far (traced)" : @"vl_march (traced)";
				pd.vertexFunction = [[lib newFunctionWithName:@"vl_vs"] autorelease];
				pd.fragmentFunction = fs;
				pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
				pd.colorAttachments[1].pixelFormat = MTLPixelFormatR8Unorm;
				pd.colorAttachments[2].pixelFormat = MTLPixelFormatR16Float;
				id<MTLRenderPipelineState> p = fs ? [device newRenderPipelineStateWithDescriptor:pd error:&e] : nil;
				if (!p) fprintf(stderr, "[mcopt] GI traced volumetric light march: %s\n", e.localizedDescription.UTF8String ?: "missing function");
				giVlMarch[airFar] = p;
			}
		}
		[text release];
		[device release];
		atomic_store(&giVlMarchState, 2);
	});
}

// mcvl.m's one call: this frame's traced visibility for its march, with the march pipeline that reads it and the float4 that
// follows VlParams for it (vl.metal VlParams.traced: x indoor, yzw the volume's corner relative to the camera, blocks). nil:
// march as always.
id<MTLTexture> mc_gipixel_vl_traced(int airFar, id<MTLRenderPipelineState> *pipeline, float traced[4]) {
	if (!currentShaftVolume || atomic_load(&giVlMarchState) != 2) return nil;
	id<MTLRenderPipelineState> p = giVlMarch[airFar ? 1 : 0];
	if (!p) return nil;
	*pipeline = p;
	traced[0] = giShaftIndoor;
	for (int k = 0; k < 3; k++) traced[1 + k] = currentShaftCorner[k];
	return currentShaftVolume;
}

// Fills (part of) the volume after the diffuse trace, in its own encoder and timing stage. Returns the volume, or nil.
static id<MTLTexture> giPixelShafts(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, GiScene *g) {
	if (!s->shafts) return nil;
	GiRayPipeline *ray = giRayDeferred(s, GI_SHAFT_KERNEL, 0, NULL); // (off the render thread: none until ready)
	if (!ray) return nil;
	int side = (int)p->grid.w;
	int blocks = MIN(side, GI_SHAFT_VOLUME_BLOCKS), n = blocks * GI_SHAFT_TEXELS_PER_BLOCK;
	bool fresh = false;
	if (!s->shaftVolume || (int)s->shaftVolume.width != n) {
		[s->shaftVolume release];
		MTLTextureDescriptor *d = [MTLTextureDescriptor new];
		d.textureType = MTLTextureType3D;
		d.pixelFormat = MTLPixelFormatR8Unorm;
		d.width = d.height = d.depth = (NSUInteger)n;
		d.storageMode = MTLStorageModePrivate;
		d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
		s->shaftVolume = [s->device newTextureWithDescriptor:d];
		[d release];
		s->shaftVolume.label = @"GI traced sun visibility for the volumetric light";
		if (!s->shaftVolume) return nil;
		fresh = true;
	}
	// A moved near grid (a recentre) or a reset: refill every slice this frame, so the volume never shows another
	// position's shadows. Edits and the moving light reach every slice within GI_SHAFT_SLICES frames.
	simd_int4 origin = {(side - blocks) / 2, (side - blocks) / 2, (side - blocks) / 2, 0};
	simd_int4 world = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2], side};
	bool moved = fresh || simd_any(world != s->shaftOrigin) || p->control.w != 0;
	s->shaftOrigin = world;
	origin.w = moved ? -1 : (int)(s->shaftPhase++ % GI_SHAFT_SLICES);
	GiShaftVolume v = {origin, {(uint32_t)n, (uint32_t)n, (uint32_t)n, GI_SHAFT_TEXELS_PER_BLOCK}};
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_SHAFTS, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
	c.label = @"GI traced sun visibility";
	if (!giRayBind(c, cb, ray, g->texels, nil)) {
		[c endEncoding];
		[c release];
		return nil;
	}
	[c setAccelerationStructure:g->scene atBufferIndex:0];
	for (id<MTLAccelerationStructure> leaf in g->leaves)
		[c useResource:leaf usage:MTLResourceUsageRead];
	[c useResource:g->texels usage:MTLResourceUsageRead];
	[c setBuffer:g->cells offset:0 atIndex:2];
	[c setBytes:p length:sizeof(*p) atIndex:3];
	[c setBytes:&g->absorbers length:sizeof(g->absorbers) atIndex:14];
	[c setBytes:&v length:sizeof(v) atIndex:15];
	[c setTexture:s->shaftVolume atIndex:0];
	[c dispatchThreads:MTLSizeMake((NSUInteger)n, (NSUInteger)n, moved ? (NSUInteger)n : (NSUInteger)(n / GI_SHAFT_SLICES))
	threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
	[c release];
	s->shaftCorner = (simd_float4){p->grid.x + origin.x, p->grid.y + origin.y, p->grid.z + origin.z, 0};
	return s->shaftVolume;
}
