// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Bounce sample reuse, a test switch off by default (mcopt.shade.ptgi.test.bounceReuse, GI_TEST_BOUNCE_RESERVOIRS;
// ptgi_reservoirs.metal). While it is on, the diffuse path kernel is the variant with function constant 62
// (GI_RAY_RESERVOIRS): it writes its light without the first bounce's diffuse terrain hit to an image of this file's and
// the hit to two more, and gi_bounce_resample, in an encoder of its own after the trace's, adds the light of the sample
// each texel chooses among its own and those of nearby texels, and writes the raw image the filter reads. Nothing is
// kept between frames. Off, the images are released and nothing is compiled, bound or encoded.
// A test can ask for reservoirs kept between frames instead (mc_gipixel_reservoir_limits with a count; the kernel
// gi_bounce_reservoirs and two sets of 48 bytes a traced texel, read and written in turn), to measure them.
// GiReservoirFrame in ptgi_reservoirs.metal.
typedef struct {
	simd_float4 shift, editLow, editHigh;
	simd_uint4 limits;
} GiReservoirFrame;
struct GiReservoirs {
	id<MTLTexture> traced, foundPoint, foundLight; // the path kernel's light and bounce sample
	id<MTLTexture> residual; // mcgibounce.h: the bounce pass's light that was no sample, made on its first frame
	id<MTLTexture> cacheRecord; // mcgicache.h: per texel the light cache key the path kernel deposited to and its paths
	id<MTLTexture> point[2], light[2], receiver[2]; // only with a count to keep
	int w, h, read;
	bool ready; // last frame wrote the set this one reads
	simd_int4 origin;
	float moving;
	uint32_t frame;
	// Tuning, for tests (mc_gipixel_reservoir_limits), each stored one above its value so that zero means the default:
	// the largest count a reservoir keeps (0: none kept), the lenders' radius in trace texels and their number.
	uint32_t cap, radius, lenders;
	uint64_t passes; // frames resampled, for tests
};
enum { GI_RESERVOIR_DEFAULT_CAP = 0, GI_RESERVOIR_DEFAULT_RADIUS = 24, GI_RESERVOIR_DEFAULT_LENDERS = 8 };

static void giReservoirsReleaseImages(struct GiReservoirs *r) {
	if (!r) return;
	[r->traced release]; [r->foundPoint release]; [r->foundLight release]; [r->residual release]; [r->cacheRecord release];
	r->traced = r->foundPoint = r->foundLight = r->residual = r->cacheRecord = nil;
	for (int i = 0; i < 2; i++) {
		[r->point[i] release]; [r->light[i] release]; [r->receiver[i] release];
		r->point[i] = r->light[i] = r->receiver[i] = nil;
	}
	r->ready = false;
}
static void giReservoirsFree(GiPixel *s) {
	if (!s->reservoirs) return;
	giReservoirsReleaseImages(s->reservoirs);
	free(s->reservoirs);
	s->reservoirs = NULL;
}
// Tests only: a negative argument keeps the default.
void mc_gipixel_reservoir_limits(GiPixel *s, int cap, int radius, int lenders) {
	if (!s) return;
	if (!s->reservoirs && !(s->reservoirs = calloc(1, sizeof(struct GiReservoirs)))) return;
	struct GiReservoirs *r = s->reservoirs;
	uint32_t before = r->cap;
	r->cap = cap < 0 ? 0 : (uint32_t)MIN(cap, 255) + 1;
	r->radius = radius < 0 ? 0 : (uint32_t)radius + 1;
	r->lenders = lenders < 0 ? 0 : (uint32_t)lenders + 1;
	if (r->cap != before) giReservoirsReleaseImages(r);
}
uint64_t mc_gipixel_reservoir_passes(GiPixel *s) { return s && s->reservoirs ? s->reservoirs->passes : 0; }
static uint32_t giReservoirCap(const struct GiReservoirs *r) { return r && r->cap ? r->cap - 1 : GI_RESERVOIR_DEFAULT_CAP; }
// The images at the trace grid's size, made on the first frame with the switch on.
static bool giReservoirsEnsure(GiPixel *s) {
	if (!s->reservoirs && !(s->reservoirs = calloc(1, sizeof(struct GiReservoirs)))) return false;
	struct GiReservoirs *r = s->reservoirs;
	if (r->traced && r->w == s->w && r->h == s->h) return true;
	giReservoirsReleaseImages(r);
	MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	r->traced = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, usage, @"GI traced light without the bounce sample");
	r->foundPoint = giPixelTexture(s, MTLPixelFormatRGBA32Float, s->w, s->h, usage, @"GI bounce sample point");
	r->foundLight = giPixelTexture(s, MTLPixelFormatRGBA32Uint, s->w, s->h, usage, @"GI bounce sample light");
	bool ok = r->traced && r->foundPoint && r->foundLight;
	for (int i = 0; i < 2 && giReservoirCap(r) > 0; i++) {
		r->point[i] = giPixelTexture(s, MTLPixelFormatRGBA32Float, s->w, s->h, usage, @"GI reservoir sample point");
		r->light[i] = giPixelTexture(s, MTLPixelFormatRGBA32Uint, s->w, s->h, usage, @"GI reservoir sample light");
		r->receiver[i] = giPixelTexture(s, MTLPixelFormatRGBA32Uint, s->w, s->h, usage, @"GI reservoir receiver");
		ok = ok && r->point[i] && r->light[i] && r->receiver[i];
	}
	r->w = s->w, r->h = s->h;
	if (!ok) giReservoirsReleaseImages(r);
	return ok;
}
// The light cache's records (giCacheRecords in ptgi_cache.metal), made on the first frame that has both.
static id<MTLTexture> giReservoirsCacheRecord(GiPixel *s) {
	struct GiReservoirs *r = s->reservoirs;
	if (!r || !r->traced) return nil;
	if (!r->cacheRecord)
		r->cacheRecord = giPixelTexture(s, MTLPixelFormatRG32Uint, s->w, s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                                @"GI light cache deposit of each receiver");
	return r->cacheRecord;
}
// After the trace: the reuse pass in its own encoder, timed with the trace. history: last frame's reservoirs may be
// read (no reset, no emitter or lighting change); geometry: this frame's edit, marked on its publication frame. Both
// matter only with reservoirs kept.
static bool giReservoirsResample(GiPixel *s, GiScene *g, id<MTLCommandBuffer> cb, const GiPixelParams *p, const GiActorFrame *actors,
                                 GiRayPipeline *pass, bool history, GiChanges geometry, id<MTLTexture> residual) {
	struct GiReservoirs *r = s->reservoirs;
	uint32_t cap = giReservoirCap(r);
	simd_int4 origin = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2], (int32_t)g->params.info[0]};
	simd_int4 moved = r->origin - origin;
	// Kept samples are grid-local: a recentred volume shifts them, a jump or another size starts anew. So does a frame
	// number that does not advance (the same frame traced again would read what it wrote) and a change of the held
	// light's mode, which no publication announces.
	history = history && cap > 0 && r->ready && moved.w == 0 && simd_reduce_max(simd_abs(moved.xyz)) <= 32 &&
	          (int32_t)(p->control.z - r->frame) > 0 && r->moving == p->moving.w;
	GiReservoirFrame frame = {
	    .shift = {moved.x, moved.y, moved.z, history},
	    .editLow = {geometry.minimum.x, geometry.minimum.y, geometry.minimum.z, geometry.maximum.w > 0},
	    .editHigh = geometry.maximum,
	    .limits = {cap, r->radius ? r->radius - 1 : GI_RESERVOIR_DEFAULT_RADIUS, p->control.z, r->lenders ? r->lenders - 1 : GI_RESERVOIR_DEFAULT_LENDERS}};
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_TRACE, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [cb computeCommandEncoderWithDescriptor:timed] : [cb computeCommandEncoder];
	c.label = @"GI bounce sample reuse";
	bool bound = giRayBind(c, cb, pass, g->texels, actors->arguments);
	if (bound) {
		[c useResource:g->texels usage:MTLResourceUsageRead];
		for (id<MTLAccelerationStructure> leaf in g->leaves) [c useResource:leaf usage:MTLResourceUsageRead];
		if (actors->scene) {
			[c useResource:actors->leaf usage:MTLResourceUsageRead];
			[c useResource:actors->vertices usage:MTLResourceUsageRead];
			for (id<MTLTexture> skin in actors->textures) [c useResource:skin usage:MTLResourceUsageRead];
		}
		[c setAccelerationStructure:actors->scene ?: g->scene atBufferIndex:0];
		[c setBuffer:g->cells offset:0 atIndex:2];
		[c setBytes:p length:sizeof(*p) atIndex:3];
		[c setBytes:&g->absorbers length:sizeof(g->absorbers) atIndex:14];
		[c setBytes:&frame length:sizeof(frame) atIndex:15];
		id<MTLTexture> textures[] = {r->traced, s->diffuse, s->normal, s->depth, s->motion, r->foundPoint, r->foundLight};
		[c setTextures:textures withRange:NSMakeRange(0, 7)];
		if (cap > 0) {
			id<MTLTexture> sets[] = {r->point[r->read], r->light[r->read], r->receiver[r->read],
			                         r->point[r->read ^ 1], r->light[r->read ^ 1], r->receiver[r->read ^ 1]};
			[c setTextures:sets withRange:NSMakeRange(7, 6)];
			r->read ^= 1;
		}
		[c setTexture:s->raw atIndex:13];
		if (residual) [c setTexture:residual atIndex:14]; // (mcgibounce.h: the lattice-aware variant)
		// The light cache (mcgicache.h): the reuse adds each receiver's bounce to the deposit the path kernel recorded.
		if (pass->flags & GI_RAY_LIGHT_CACHE) {
			giCacheBind(s, c, 25);
			[c setTexture:r->cacheRecord atIndex:15];
		}
		[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		r->passes++;
	}
	[c endEncoding];
	r->ready = bound && cap > 0;
	r->origin = origin;
	r->frame = p->control.z;
	r->moving = p->moving.w;
	return bound;
}
