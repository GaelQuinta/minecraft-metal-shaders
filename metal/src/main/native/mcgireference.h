// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Reference image, a test aid off by default (mcopt.shade.ptgi.test.reference). While the camera, the scene and the
// settings hold still, every frame's raw traced radiance is added to a per-texel float sum (ptgi_reference.metal) and
// composition shows the mean in place of the filtered image: the estimator's own mean, for screenshots and as ground
// truth for other features. The resolve runs the raw estimator meanwhile (no filter); the sun, sky and light direction
// are held at the values of the frame that started the sum, until the live ones part from them as far as the filter's
// lighting-change rule allows (giPixelRadianceChanged, 5 degrees). Off, nothing exists: s->reference is NULL.
enum {
	GI_REFERENCE_STARTED = 1, // the mode was just switched on
	GI_REFERENCE_HISTORY,     // the caller or the resolve restarted the history (options, a jump, a long gap, a resize)
	GI_REFERENCE_CAMERA,      // the unjittered view, projection or camera position moved
	GI_REFERENCE_SIZE,        // render or trace size
	GI_REFERENCE_SETTINGS,    // paths, bounces, strength, view, lights and the other per-frame switches
	GI_REFERENCE_SCENE,       // a publication changed cells light can see, or moved the volume; distant terrain changed
	GI_REFERENCE_LIGHT,       // the live sun, sky or light direction parted from the held ones
	GI_REFERENCE_ENTITIES,    // an entity moved, or the held light changed
};
// The sum stops growing here (float32 keeps it exact enough); the image then holds.
enum { GI_REFERENCE_CAP = 65536 };
// GiReferenceFrame in ptgi_reference.metal.
typedef struct {
	simd_uint2 size;
	uint32_t first, accumulate;
} GiReferenceFrame;
struct GiReference {
	id<MTLComputePipelineState> pipeline;
	bool tried;
	id<MTLTexture> sum, mean;
	uint32_t frames; // frames in the sum
	int reason;      // why the sum last started (GI_REFERENCE_*)
	GiPixelParams key; // the frame that started the sum: camera, settings and the held sky
	uint64_t serial;
	simd_int4 origin;
	id farData;
	int w, h, renderW, renderH;
};

static void giReferenceFree(GiPixel *s) {
	GiReference *r = s->reference;
	if (!r) return;
	[r->pipeline release];
	[r->sum release];
	[r->mean release];
	[r->farData release];
	free(r);
	s->reference = NULL;
}
// on = 0 frees everything; the filter's history restarts, since it saw none of the frames meanwhile.
void mc_gipixel_reference(GiPixel *s, int on) {
	if (!s || (on != 0) == (s->reference != NULL)) return;
	s->reset = 1;
	if (!on) {
		giReferenceFree(s);
		return;
	}
	s->reference = calloc(1, sizeof(GiReference));
	if (s->reference) s->reference->reason = GI_REFERENCE_STARTED;
}
// Frames in the sum of the last resolved frame (each holds the frame's paths per texel), or -1 while off; *reason, when
// given, is why the sum last started.
int mc_gipixel_reference_status(GiPixel *s, int *reason) {
	if (!s || !s->reference) return -1;
	if (reason) *reason = s->reference->reason;
	return (int)s->reference->frames;
}
// The image the reference shows (half RGBA, the trace grid), for tests; nil while off.
id<MTLTexture> mc_gipixel_reference_image(GiPixel *s, id<MTLTexture> *sum) {
	if (sum) *sum = s && s->reference ? s->reference->sum : nil;
	return s && s->reference ? s->reference->mean : nil;
}

static bool giReferenceSameView(const GiPixelParams *a, const GiPixelParams *b) {
	// The projection's m20 and m21 carry TAA's sub-pixel jitter (ShadePixelGi.unjitteredEqual): a held camera
	// changes them every frame, and the sum averages each texel over them.
	simd_float4x4 pa = a->projection, pb = b->projection;
	pa.columns[2].xy = pb.columns[2].xy = 0;
	return simd_equal(a->view, b->view) && simd_equal(pa, pb) && simd_equal(a->grid, b->grid);
}
static int giReferenceChange(GiReference *r, GiPixel *s, const GiState *gi, const GiPixelParams *p) {
	const GiScene *g = &gi->current;
	const GiPixelParams *k = &r->key;
	if (r->reason == GI_REFERENCE_STARTED && !r->frames) return GI_REFERENCE_STARTED;
	if (s->reset || p->control.w) return GI_REFERENCE_HISTORY;
	if (r->w != s->w || r->h != s->h || r->renderW != s->renderW || r->renderH != s->renderH ||
	    simd_any(p->screen.xy != k->screen.xy))
		return GI_REFERENCE_SIZE;
	if (!giReferenceSameView(p, k)) return GI_REFERENCE_CAMERA;
	if (p->control.x != k->control.x || p->control.y != k->control.y || p->settings.x != k->settings.x ||
	    p->settings.y != k->settings.y || p->settings.w != k->settings.w || p->lightDir.w != k->lightDir.w ||
	    p->sun.w != k->sun.w || p->sky.w != k->sky.w || simd_any(p->environment.zw != k->environment.zw) ||
	    p->conductor.x != k->conductor.x || p->movers.w != k->movers.w)
		return GI_REFERENCE_SETTINGS;
	simd_int4 origin = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2], (int32_t)g->params.info[0]};
	if (simd_any(origin != r->origin)) return GI_REFERENCE_SCENE;
	// A publication that changes no cell light can see (a new block state id alone, a reflectance change under the
	// edit floor: giCellLightChanged) leaves the sum; anything else restarts it.
	if (g->serial != r->serial) {
		if (g->changes.minimum.w > 0) return GI_REFERENCE_SCENE;
		r->serial = g->serial;
	}
	const GiFarScene *far = mc_fargi_scene(s->far);
	if ((far ? far->data : nil) != r->farData) return GI_REFERENCE_SCENE;
	// The held light's colour flickers with the torch and is averaged; its mode switching is a change.
	if (p->moving.w != k->moving.w) return GI_REFERENCE_ENTITIES;
	for (uint32_t i = 0; i < MIN(p->movers.x, 32u); i++)
		if (simd_any(p->moverBounds[3 * i + 2].xyz != 0)) return GI_REFERENCE_ENTITIES;
	if (giPixelRadianceChanged(k->sun, p->sun) || giPixelRadianceChanged(k->sky, p->sky)) return GI_REFERENCE_LIGHT;
	if (simd_reduce_max(p->sun.xyz) > .001f && simd_reduce_max(k->sun.xyz) > .001f) {
		float lengths = simd_length(k->lightDir.xyz) * simd_length(p->lightDir.xyz);
		if (lengths > 1e-8f && simd_dot(k->lightDir.xyz, p->lightDir.xyz) < lengths * .9961947f) return GI_REFERENCE_LIGHT; // 5 degrees
	}
	return 0;
}
// Before the trace: restarts the sum when anything it depends on changed, holds the sky, and selects the raw estimator.
static void giReferenceBegin(GiPixel *s, const GiState *gi, GiPixelParams *p) {
	GiReference *r = s->reference;
	int change = giReferenceChange(r, s, gi, p);
	if (change) {
		const GiScene *g = &gi->current;
		const GiFarScene *far = mc_fargi_scene(s->far);
		r->reason = change;
		r->frames = 0;
		r->key = *p;
		r->serial = g->serial;
		r->origin = (simd_int4){g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2], (int32_t)g->params.info[0]};
		[r->farData release];
		r->farData = [(far ? far->data : nil) retain];
		r->w = s->w, r->h = s->h, r->renderW = s->renderW, r->renderH = s->renderH;
	}
	p->sun.xyz = r->key.sun.xyz;
	p->sky.xyz = r->key.sky.xyz;
	p->lightDir.xyz = r->key.lightDir.xyz;
	p->environment.xy = r->key.environment.xy;
	p->settings.z = 0;
}
// After the trace: adds the raw frame and returns the mean for composition, or the raw frame when the pass is unavailable.
static id<MTLTexture> giReferenceAccumulate(GiPixel *s, id<MTLCommandBuffer> cb) {
	GiReference *r = s->reference;
	if (!r->pipeline && !r->tried) {
		r->tried = true;
		NSError *error = nil;
		id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:@"gi_reference_accumulate"] autorelease];
		r->pipeline = fn ? [s->device newComputePipelineStateWithFunction:fn error:&error] : nil;
		if (!r->pipeline) fprintf(stderr, "[mcopt] GI reference image unavailable: %s\n", error.localizedDescription.UTF8String ?: "no kernel");
	}
	if (!r->pipeline) return s->raw;
	if (!r->sum || r->sum.width != (NSUInteger)s->w || r->sum.height != (NSUInteger)s->h) {
		[r->sum release];
		[r->mean release];
		r->sum = giPixelTexture(s, MTLPixelFormatRGBA32Float, s->w, s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                        @"GI reference sum");
		r->mean = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                         @"GI reference mean");
		r->frames = 0;
		if (!r->sum || !r->mean) {
			[r->sum release];
			[r->mean release];
			r->sum = r->mean = nil;
			return s->raw;
		}
	}
	GiReferenceFrame frame = {{(uint32_t)s->w, (uint32_t)s->h}, r->frames == 0, r->frames < GI_REFERENCE_CAP};
	// Timed as the denoise stage, which it replaces.
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_FILTER, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [cb computeCommandEncoderWithDescriptor:timed] : [cb computeCommandEncoder];
	c.label = @"GI reference image";
	[c setComputePipelineState:r->pipeline];
	[c setBytes:&frame length:sizeof frame atIndex:0];
	id<MTLTexture> textures[] = {s->raw, r->sum, r->mean};
	[c setTextures:textures withRange:NSMakeRange(0, 3)];
	[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
	if (frame.accumulate) r->frames++;
	return r->mean;
}
