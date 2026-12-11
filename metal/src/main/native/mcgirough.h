// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// mcopt.shade.ptgi.test.roughReflections, a preview that changes the image: blurry reflections on rough labPBR metals and
// the specular channel of the compute filter they need (ptgi_rough_reflections.metal). Included once, by mcgipixel.m.
// Java passes the switch every frame (mc_gipixel_rough_reflections) and sets GI control bit 16, with which the terrain
// shader writes rough-metal guides. Off (the default) nothing is compiled, allocated, bound or encoded, and no guide of
// that kind exists. On, its passes run after the diffuse composition in an encoder and a render pass of their own,
// timed with the reflection stage (GI_TIME_REFLECT).

// GiRoughFrame in ptgi_rough_reflections.metal.
typedef struct {
	uint32_t valid, debug, editCap, unused;
} GiRoughFrame;
_Static_assert(sizeof(GiRoughFrame) == 16, "rough reflection frame ABI");
// The longest history a rough reflection keeps through a publication that edits the scene (frames, before this one's).
#define GI_ROUGH_EDIT_FRAMES 3u
typedef struct GiRough {
	id<MTLComputePipelineState> temporal, spatial;
	id<MTLRenderPipelineState> compose;
	MTLPixelFormat composeFormat;
	bool tried, composeMaterials;
	// Trace grid: this frame's samples (rgb hit light x weight, a miss weight), hit distance / hit / alpha, plane keys;
	// the history (colour, count and luminance moments, keys) in two banks; the filtered result.
	id<MTLTexture> sampled, aux, keys, history[2], moments[2], historyKeys[2], filtered;
	int w, h, read;
	uint64_t serial;
	int32_t origin[4]; // the volume the history was traced in: world origin and side
	bool historyValid;
} GiRough;

static void giRoughReleaseImages(GiRough *r) {
	id<MTLTexture> *all[] = {&r->sampled, &r->aux, &r->keys, &r->history[0], &r->history[1], &r->moments[0],
	                         &r->moments[1], &r->historyKeys[0], &r->historyKeys[1], &r->filtered};
	for (size_t i = 0; i < sizeof(all) / sizeof(*all); i++) {
		[*all[i] release];
		*all[i] = nil;
	}
	r->w = r->h = 0;
	r->historyValid = false;
}
static void giRoughRelease(GiPixel *s) {
	GiRough *r = s->rough;
	if (!r) return;
	giRoughReleaseImages(r);
	[r->temporal release];
	[r->spatial release];
	[r->compose release];
	free(r);
	s->rough = NULL;
}
static bool giRoughImages(GiPixel *s, GiRough *r) {
	if (r->sampled && r->w == s->w && r->h == s->h) return true;
	giRoughReleaseImages(r);
	MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	r->sampled = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI rough reflection samples");
	r->aux = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI rough reflection hit distance");
	r->keys = giPixelTexture(s, MTLPixelFormatR32Uint, s->w, s->h, rw, @"GI rough reflection planes");
	r->filtered = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI rough reflection filtered");
	bool ok = r->sampled && r->aux && r->keys && r->filtered;
	for (int i = 0; i < 2; i++) {
		r->history[i] = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, rw, @"GI rough reflection history");
		r->moments[i] = giPixelTexture(s, MTLPixelFormatRGBA32Float, s->w, s->h, rw, @"GI rough reflection moments");
		r->historyKeys[i] = giPixelTexture(s, MTLPixelFormatR32Uint, s->w, s->h, rw, @"GI rough reflection history planes");
		ok = ok && r->history[i] && r->moments[i] && r->historyKeys[i];
	}
	if (!ok) {
		giRoughReleaseImages(r);
		return false;
	}
	r->w = s->w;
	r->h = s->h;
	return true;
}
// The filter's kernels and the composition, specialized with constant 51 like the trace (GI_ROUGH_KERNEL).
static void giRoughAdopt(id *slot, id pipeline) {
	if (*slot == pipeline) return;
	[*slot release];
	*slot = [pipeline retain];
}
static bool giRoughPipelines(GiPixel *s, GiRough *r, MTLPixelFormat format) {
	// The game: the same three pipelines built by a worker (giComposeRecord), none of the passes until all are ready, as
	// with the trace's (giRayDeferred); kept for the tracer's life, so the switches flip without compiling again.
	if (!giRaySync) {
		bool pending[3];
		GiComposeVariant *temporal = giComposeRecord(s, GI_ROUGH_TEMPORAL_KEY, &pending[0]);
		GiComposeVariant *spatial = giComposeRecord(s, GI_ROUGH_SPATIAL_KEY, &pending[1]);
		GiComposeVariant *compose = giComposeRecord(s, GI_ROUGH_COMPOSE_KEY | ((uint32_t)format << 5) | ((uint32_t)s->materials << 3), &pending[2]);
		if (!temporal || !spatial || !compose) return false;
		giRoughAdopt(&r->temporal, temporal->pipeline);
		giRoughAdopt(&r->spatial, spatial->pipeline);
		giRoughAdopt(&r->compose, compose->pipeline);
		r->tried = true;
		r->composeFormat = format;
		r->composeMaterials = s->materials;
		return r->temporal && r->spatial && r->compose;
	}
	MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
	bool on = true;
	[constants setConstantValue:&on type:MTLDataTypeBool atIndex:51];
	NSError *error = nil;
	if (!r->tried) {
		r->tried = true;
		id<MTLFunction> temporal = [[s->rayLibrary newFunctionWithName:@"gi_rough_temporal" constantValues:constants error:&error] autorelease];
		id<MTLFunction> spatial = [[s->rayLibrary newFunctionWithName:@"gi_rough_spatial" constantValues:constants error:&error] autorelease];
		if (temporal) r->temporal = [s->device newComputePipelineStateWithFunction:temporal error:&error];
		if (spatial) r->spatial = [s->device newComputePipelineStateWithFunction:spatial error:&error];
		if (!r->temporal || !r->spatial)
			fprintf(stderr, "[mcopt] GI rough reflection filter unavailable: %s\n", error.localizedDescription.UTF8String ?: "missing function");
	}
	// The built-in materials' composition (function constant 58) lays their reflection over the raster colour.
	bool materials = s->materials;
	if (r->compose && (r->composeFormat != format || r->composeMaterials != materials)) {
		[r->compose release];
		r->compose = nil;
	}
	if (materials) [constants setConstantValue:&materials type:MTLDataTypeBool atIndex:58];
	if (!r->compose) {
		id<MTLFunction> fragment = [[s->rayLibrary newFunctionWithName:@"gi_rough_compose" constantValues:constants error:&error] autorelease];
		if (fragment) {
			MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
			pd.vertexFunction = s->vs;
			pd.fragmentFunction = fragment;
			pd.colorAttachments[0].pixelFormat = format;
			r->compose = [s->device newRenderPipelineStateWithDescriptor:pd error:&error];
		}
		if (!r->compose) fprintf(stderr, "[mcopt] GI rough reflection composition: %s\n", error.localizedDescription.UTF8String ?: "missing function");
		r->composeFormat = format;
		r->composeMaterials = materials;
	}
	return r->temporal && r->spatial && r->compose;
}
void mc_gipixel_rough_reflections(GiPixel *s, int on) {
	if (s) s->roughReflections = on != 0;
}
// mcopt.shade.ptgi.test.materials, passed every frame like the switch above: the rough passes also run for built-in
// surfaces (and while either switch is on), the highlights leave the classes they cover out, and composition shows
// built-in emission masks. Off, nothing of it is compiled, bound or encoded.
// In the game GI may hold the earlier value a few frames while the new one's pipelines build (mcgihold.h).
void mc_gipixel_materials(GiPixel *s, int on) {
	if (s) s->materials = s->materialsWanted = on != 0;
}
// Test aid (fixtures only): GiRoughFrame.debug, 1 no pre-blur or clamp, 2 reproject by the surface point, 4 no history.
void mc_gipixel_rough_debug(GiPixel *s, int bits) {
	if (s) s->roughDebug = (uint32_t)bits;
}
// After the diffuse composition, before the water mirror (which may read the composed metal). The trace reads the
// receiver guides of the whole frame, so it runs once the diffuse passes are done with them.
static void giPixelRough(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, GiScene *g,
                         id<MTLTexture> depth, id<MTLTexture> scene, id<MTLBuffer> gpu) {
	if (!s->roughReflections && !s->materials) {
		giRoughRelease(s);
		return;
	}
	if (!s->rough && !(s->rough = calloc(1, sizeof(GiRough)))) return;
	GiRough *r = s->rough;
	GiRayPipeline *ray = giRayDeferred(s, GI_ROUGH_KERNEL, GI_RAY_CONDUCTORS | (s->materials ? GI_RAY_MATERIALS : 0) | giCacheFlag(s), NULL); // (off the render thread: none until ready)
	// (the light cache's reader, mcgicache.h, until its pipeline is built: the reflections as with the switch off)
	if (!ray && giCacheFlag(s)) ray = giRayDeferred(s, GI_ROUGH_KERNEL, GI_RAY_CONDUCTORS | (s->materials ? GI_RAY_MATERIALS : 0), NULL);
	if (!ray || !giRoughPipelines(s, r, scene.pixelFormat) || !giRoughImages(s, r)) return;
	// A new publication of the same volume keeps the history: the game republishes a held view's scene several times a
	// second (a section rebuilt with the same cells, a light update), and a history that started again on each one never
	// grew past a few samples, which showed as flicker on every rough reflector. One whose cells match the last (no change
	// box) keeps it whole; an edit anywhere keeps it at most GI_ROUGH_EDIT_FRAMES long, so a changed reflection catches up
	// within a few frames. A moved or resized volume starts it again, as before.
	bool sameVolume = r->origin[0] == g->params.worldOrigin[0] && r->origin[1] == g->params.worldOrigin[1] &&
	                  r->origin[2] == g->params.worldOrigin[2] && r->origin[3] == (int32_t)g->params.info[0];
	bool republished = r->serial != g->serial;
	GiRoughFrame frame = {.valid = r->historyValid && (!republished || sameVolume) && !s->lastReset, .debug = s->roughDebug,
	                      .editCap = republished && g->changes.minimum.w > 0 ? GI_ROUGH_EDIT_FRAMES : 0};
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_REFLECT, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
	c.label = @"GI rough metal reflections";
	if (!giRayBind(c, cb, ray, g->texels, nil)) {
		[c endEncoding];
		[c release];
		r->historyValid = false;
		return;
	}
	[c setAccelerationStructure:g->scene atBufferIndex:0];
	for (id<MTLAccelerationStructure> leaf in g->leaves)
		[c useResource:leaf usage:MTLResourceUsageRead];
	[c useResource:g->texels usage:MTLResourceUsageRead];
	[c setBuffer:g->faces offset:0 atIndex:1];
	[c setBuffer:g->cells offset:0 atIndex:2];
	[c setBytes:p length:sizeof(*p) atIndex:3];
	[c setBuffer:g->lights offset:0 atIndex:4];
	uint32_t tileShift = giLightTileShift(g->params.info[0]);
	simd_uint4 lightCounts = {g->lightCount, (p->settings.w > 1.5 || !g->areaLightCount) ? g->binCount : 0,
	                          g->params.info[0] >> tileShift, tileShift | (g->directionalBins ? 256u : 0u)};
	[c setBytes:&lightCounts length:sizeof(lightCounts) atIndex:6];
	[c setBuffer:g->instances offset:0 atIndex:8];
	[c setBuffer:g->details offset:0 atIndex:10];
	[c setBuffer:g->texels offset:0 atIndex:11];
	[c setBuffer:g->lightBins ?: g->lights offset:0 atIndex:12];
	[c setBuffer:g->lightReferences ?: g->lights offset:0 atIndex:13];
	[c setBytes:&g->absorbers length:sizeof(g->absorbers) atIndex:14];
	[c setBytes:g->params.worldOrigin length:16 atIndex:15];
	[c setBytes:&frame length:sizeof(frame) atIndex:16];
	if (ray->flags & GI_RAY_LIGHT_CACHE) giCacheBind(s, c, 25);
	id<MTLTexture> traced[] = {s->material, s->rasterDepth, depth, s->replaced, r->sampled, r->aux, r->keys};
	[c setTextures:traced withRange:NSMakeRange(0, 7)];
	[c setTexture:s->environment ?: s->material atIndex:22];
	MTLSize grid = MTLSizeMake(s->w, s->h, 1), group = MTLSizeMake(8, 8, 1);
	[c dispatchThreads:grid threadsPerThreadgroup:group];
	[c memoryBarrierWithScope:MTLBarrierScopeTextures];
	id<MTLTexture> banks[] = {r->history[r->read], r->moments[r->read], r->historyKeys[r->read],
	                          r->history[r->read ^ 1], r->moments[r->read ^ 1], r->historyKeys[r->read ^ 1], r->filtered};
	[c setTextures:banks withRange:NSMakeRange(7, 7)];
	[c setComputePipelineState:r->temporal];
	[c dispatchThreads:grid threadsPerThreadgroup:group];
	[c memoryBarrierWithScope:MTLBarrierScopeTextures];
	[c setComputePipelineState:r->spatial];
	[c dispatchThreads:grid threadsPerThreadgroup:group];
	[c endEncoding];
	[c release];
	r->read ^= 1;
	r->serial = g->serial;
	for (int i = 0; i < 3; i++) r->origin[i] = g->params.worldOrigin[i];
	r->origin[3] = (int32_t)g->params.info[0];
	r->historyValid = true;

	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = scene;
	rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	if (mc_gi_timing_on) mc_gi_time_render(cb, rp, GI_TIME_REFLECT);
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
	e.label = @"GI rough metal reflections composite";
	[e setViewport:(MTLViewport){0, 0, s->renderW, s->renderH, 0, 1}];
	[e setRenderPipelineState:r->compose];
	[e setFragmentBytes:p length:sizeof(*p) atIndex:0];
	[e setFragmentBuffer:gpu offset:0 atIndex:1];
	[e setFragmentBytes:g->params.worldOrigin length:16 atIndex:2];
	[e setFragmentBuffer:g->cells offset:0 atIndex:3]; // the built-in surface classes (read only with constant 58)
	id<MTLTexture> ins[] = {r->filtered, r->keys, s->material, s->replaced, s->rasterDepth, depth};
	[e setFragmentTextures:ins withRange:NSMakeRange(1, 6)];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
}
