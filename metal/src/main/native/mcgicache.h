// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// mcopt.shade.ptgi.test.lightCache (mc_gipixel_light_cache): the world-space light cache, stage 1. ptgi_cache.metal holds
// the design; this is its table, its frame and its passes. Included by mcgipixel.m after the ray pipelines; GI-only. Off,
// nothing is allocated, compiled, encoded or bound, and every pipeline is the one built without it.
//
// A frame with it on: giCacheBegin (before the trace) answers the publication's edits and runs gi_cache_resolve in an
// encoder of its own; the trace's variant with GI_RAY_LIGHT_CACHE deposits (function constant 75, the table's arguments at
// buffer 26, which the deep-bounce cache would bind: it stands aside while the cache is on); the polished, water and glass
// mirrors and the rough reflections read it (constant 76; buffer 26 in the trace's encoder, 25 in their own); giCacheFeed
// (after the last reader) traces the nodes they listed. The cache's two encoders are timed as GI_TIME_CACHE.
// Until a pipeline with the cache is built, its pass runs as with the switch off.
enum {
	GI_CACHE_LIST = 1 << 18,    // nodes the readers and the sweep list for the feed in a frame
	GI_CACHE_YOUNG_PATHS = 4,   // paths a young node takes a frame from the feed (until GI_CACHE_FILLED samples)
	GI_CACHE_SETTLED_SHARE = 8, // a settled node takes one in this many frames
	GI_CACHE_MAX_AGE = 600,     // frames a node is kept unseen
	GI_CACHE_EDIT_FRAMES = 24,  // frames a geometry edit shortens the window of the nodes near it
};
// A settled node is quiet: a frame's samples count 1/GI_CACHE_WINDOW of its light at most, and never more than one in
// GI_CACHE_LEAST, so a mirror held on it does not shimmer. What it gives up: a change nobody announces (light from beyond
// the scene, the sun's slow turn) reaches a node the feed alone keeps in about GI_CACHE_LEAST x GI_CACHE_SETTLED_SHARE
// frames, a node in view in GI_CACHE_WINDOW. Edits, lamps and the sky (its daylight share) are followed at once.
#define GI_CACHE_CONFIDENT 16.f  // samples a node needs before a reader takes its light
#define GI_CACHE_FILLED 128.f    // the feed gives a node GI_CACHE_YOUNG_PATHS a frame until it holds this many
#define GI_CACHE_WINDOW 128.f    // frames a settled node averages ...
#define GI_CACHE_LEAST 256.f     // ... unless that is fewer samples than this
#define GI_CACHE_MOST 16384.f    // samples a node keeps at most
#define GI_CACHE_THIN 4096.f     // from this many samples a node takes one frame's deposits in four
#define GI_CACHE_EDIT_WINDOW 8.f // the window near a geometry edit, frames
#define GI_CACHE_EDIT_LEAST 4.f  // and its least samples (also what a node near an edit keeps on its frame)
#define GI_CACHE_REACH 2.f       // blocks from a geometry edit's cells within which nodes start anew
#define GI_CACHE_RELAX 32.f      // and within which they average over the edit window for GI_CACHE_EDIT_FRAMES frames
#define GI_CACHE_UNSEEN 120      // frames unseen after which a node keeps at most GI_CACHE_FADED samples
#define GI_CACHE_FADED 2.f
// mcopt.shade.ptgi.test.lightCache.bounce (function constant 77, ray flag 33): a first-bounce vertex takes its node's bounce
// part once it holds GI_CACHE_BOUNCE_CONFIDENT samples; one in GI_CACHE_BOUNCE_REFRESH traces on all the same and adds what
// it finds. The bounce part keeps at least GI_CACHE_BOUNCE_LEAST samples (a mean over GI_CACHE_WINDOW frames above that).
#define GI_CACHE_BOUNCE_CONFIDENT 32.f
#define GI_CACHE_BOUNCE_REFRESH 16
#define GI_CACHE_BOUNCE_LEAST 256.f
#define GI_CACHE_BOUNCE_SPACING 2 // its lattice in quarter blocks: half a block (one node in four of the quarter lattice)
// The refresh sweep: slots a frame listed for one path of the feed, so a node nobody reads follows what nobody announces.
#define GI_CACHE_SWEEP 2048
// GiCacheArgs and GiCacheResolve in ptgi_cache.metal.
typedef struct {
	uint64_t keys, nodes, list, reference, stats;
	simd_int4 origin;
	uint32_t buckets, frame, capacity, flags;
	float level, confident;
	uint32_t youngPaths, settledShare;
	float thin, filled, bounceConfident;
	uint32_t bounceRefresh;
	int32_t bounceSpacing;
	uint32_t unused[3];
} GiCacheArgs;
_Static_assert(sizeof(GiCacheArgs) == 128, "GI light cache arguments ABI");
typedef struct {
	simd_float4 restartLow, restartHigh, relaxLow[4], relaxHigh[4], lamps[4];
	uint32_t lampCount;
	float window, least, most, editWindow, editLeast;
	uint32_t maxAge, clear;
	float restartReach;
	uint32_t unseen;
	float faded, relaxReach, bounceLeast;
	uint32_t sweepFirst, sweepCount, unused;
} GiCacheResolve;
_Static_assert(sizeof(GiCacheResolve) == 288, "GI light cache resolve ABI");
enum { GI_CACHE_NODE_BYTES = 64 }; // GiCacheNode
enum { GI_CACHE_NO_DEPOSITS = 1u, GI_CACHE_REFERENCE = 2u };
typedef struct GiLightCache {
	id<MTLBuffer> keys, nodes, list, sizes;
	id<MTLComputePipelineState> resolve, sizer; // (the tracer's GiCacheBuild's, not retained here)
	uint32_t buckets, frame;
	simd_int4 origin;      // the grid's world corner and side it last resolved for (w 0: none yet)
	uint64_t serial;       // the scene publication whose edits it answered
	simd_float4 signature; // what the cached light depends on (giCacheSignature)
	int32_t world;         // the level it holds light of (mc_gipixel_light_cache)
	GiChanges relax[4];    // the last geometry edits; minimum.w the frames they still shorten the window
	GiCacheArgs args;      // this frame's
	bool live;             // this frame has the table: the trace may deposit and the readers read
	bool readers;          // this frame has readers that list nodes for the feed (mirrors, rough reflections)
	bool cleared;          // test aid: the table was emptied this frame (why: clearReason)
	const char *clearReason;
	uint64_t bytes;
} GiLightCache;

// The switch and the level it is in (Java, every frame): a new level, or the switch going off, empties the table.
// on: bit 0 the cache (mcopt.shade.ptgi.test.lightCache), bit 1 its bounce part read by the trace (.lightCache.bounce).
void mc_gipixel_light_cache(GiPixel *s, int on, int world) {
	if (!s) return;
	s->lightCache = (on & 1) != 0;
	s->lightCacheBounce = (on & 3) == 3;
	s->cacheWorld = world;
}
static void giCacheRelease(GiPixel *s) {
	GiLightCache *k = s->cache;
	if (!k) return;
	[k->keys release];
	[k->nodes release];
	[k->list release];
	[k->sizes release];
	free(k);
	s->cache = NULL;
}
// A test aid (the fixtures and replays only; 0 keeps the defaults): the bounce part's lattice in quarter blocks, the
// samples it needs, one first-bounce vertex in how many refreshes it.
static float giCacheTune[5]; // (3: the sweep's slots a frame, -1 none; 4: 1 leaves the feed out)
// More of the test aid: the refresh sweep's slots a frame (-1 none) and whether the feed runs at all (for timing its parts).
void mc_gipixel_light_cache_tune_passes(int sweep, int noFeed) {
	giCacheTune[3] = (float)sweep;
	giCacheTune[4] = (float)noFeed;
}
static id<MTLBuffer> giCacheStats; // a test aid: first-bounce vertices that read the bounce part, traced on, refreshed (mc_gipixel_light_cache_stats)
void mc_gipixel_light_cache_stats(id<MTLBuffer> stats) {
	[giCacheStats release];
	giCacheStats = [stats retain];
}
void mc_gipixel_light_cache_tune(int spacing, float confident, int refresh) {
	giCacheTune[0] = (float)spacing;
	giCacheTune[1] = confident;
	giCacheTune[2] = (float)refresh;
}
// The table's slots (in buckets of 8) for a grid side: 2^19 up to the 64-block scene, so a scene growing from 32 to 64
// blocks keeps it; 2^20 for the 96-block scene.
static uint32_t giCacheBuckets(int side) { return (side > 64 ? 1u << 20 : 1u << 19) / 8; }
// What every cached value depends on beyond the scene: the bounce strength, the bounces, the light mode, and the switches
// that change what a path finds (built-in materials, light through leaves and its share, the dimension's sky mode).
static simd_float4 giCacheSignature(GiPixel *s, const GiPixelParams *p) {
	return (simd_float4){p->settings.x, (float)p->control.y + 16.f * p->settings.w + (s->lightCacheBounce ? 256.f : 0.f),
	                     (s->materials ? 1.f : 0.f) + (s->leafLight ? 2.f : 0.f) + 4.f * p->sky.w, s->leafLight ? s->leafTransmit : 0.f};
}
static id<MTLComputePipelineState> giCachePipeline(GiPixel *s, NSString *name) {
	NSError *error = nil;
	id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:name] autorelease];
	id<MTLComputePipelineState> pipeline = fn ? [s->device newComputePipelineStateWithFunction:fn error:&error] : nil;
	if (!pipeline) fprintf(stderr, "[mcopt] GI light cache %s unavailable: %s\n", name.UTF8String, error.localizedDescription.UTF8String ?: "missing function");
	return pipeline;
}
// The resolve and sizing pipelines, kept for the tracer's life (switching the cache off and on again builds nothing) and
// built off the render thread at the urgent QoS (giUrgentQos, as a variant a frame is drawn without until it is ready); in
// the fixtures (giRaySync) at once. Until both are ready the frame runs as with the switch off. Until 11 December 2026 they
// were built on the render thread on the first frame with the switch on, and again after each switch off and on.
typedef struct GiCacheBuild {
	id<MTLComputePipelineState> resolve, sizer;
	atomic_bool ready;
} GiCacheBuild;
static void giCacheBuildFree(GiPixel *s) {
	GiCacheBuild *b = s->cacheBuild;
	if (!b) return;
	[b->resolve release];
	[b->sizer release];
	free(b);
	s->cacheBuild = NULL;
}
static GiCacheBuild *giCacheBuildStart(GiPixel *s) {
	if (s->cacheBuild) return s->cacheBuild;
	GiCacheBuild *b = s->cacheBuild = calloc(1, sizeof(*b));
	if (!b) return NULL;
	if (giRaySync) {
		b->resolve = giCachePipeline(s, @"gi_cache_resolve");
		b->sizer = giCachePipeline(s, @"gi_cache_sizes");
		atomic_store_explicit(&b->ready, true, memory_order_release);
		return b;
	}
	if (!s->building) s->building = dispatch_group_create();
	if (!s->building) return NULL;
	// (mc_gipixel_free waits for s->building before giCacheBuildFree)
	dispatch_group_async(s->building, dispatch_get_global_queue(giUrgentQos, 0), ^{
		@autoreleasepool {
			b->resolve = giCachePipeline(s, @"gi_cache_resolve");
			b->sizer = giCachePipeline(s, @"gi_cache_sizes");
		}
		atomic_store_explicit(&b->ready, true, memory_order_release);
	});
	return b;
}
// The frame's table, before the trace: allocated on first use, emptied when what it holds no longer applies, its
// publication's edits answered and gi_cache_resolve encoded. False: no cache this frame (switch off, no memory, no pipeline).
static bool giCacheBegin(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, const GiScene *g, GiEmitterEdit emitter,
                         const GiLightEdits *lamps) {
	if (!s->lightCache) {
		giCacheRelease(s);
		return false;
	}
	GiCacheBuild *build = giCacheBuildStart(s);
	if (s->cache) s->cache->live = false;
	if (!build || !atomic_load_explicit(&build->ready, memory_order_acquire) || !build->resolve || !build->sizer) return false;
	GiLightCache *k = s->cache;
	if (!k && !(k = s->cache = calloc(1, sizeof(*k)))) return false;
	k->live = false;
	k->cleared = false;
	k->resolve = build->resolve;
	k->sizer = build->sizer;
	int side = (int)g->params.info[0];
	uint32_t buckets = giCacheBuckets(side);
	bool fresh = false;
	if (k->buckets != buckets) {
		[k->keys release];
		[k->nodes release];
		NSUInteger slots = (NSUInteger)buckets * 8;
		k->keys = [s->device newBufferWithLength:slots * 4 options:MTLResourceStorageModePrivate];
		k->nodes = [s->device newBufferWithLength:slots * GI_CACHE_NODE_BYTES options:MTLResourceStorageModePrivate];
		k->keys.label = @"GI light cache keys";
		k->nodes.label = @"GI light cache nodes";
		if (!k->list) {
			k->list = [s->device newBufferWithLength:(GI_CACHE_LIST + 1) * 4 options:MTLResourceStorageModePrivate];
			k->sizes = [s->device newBufferWithLength:16 options:MTLResourceStorageModePrivate];
			k->list.label = @"GI light cache listed nodes";
		}
		k->buckets = k->keys && k->nodes ? buckets : 0;
		k->bytes = k->buckets ? slots * (4 + GI_CACHE_NODE_BYTES) + (GI_CACHE_LIST + 1) * 4 + 16 : 0;
		fresh = true;
	}
	if (!k->buckets || !k->list || !k->sizes) return false;
	// Emptied: a new table, another level, other options, or a jump of the grid further than the 128-block window of the
	// keys allows (a node inside the grid would then share its key with another place).
	simd_int4 origin = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2], side};
	simd_float4 signature = giCacheSignature(s, p);
	const char *why = fresh ? "new table" : k->world != s->cacheWorld ? "level" : simd_any(signature != k->signature) ? "options" : NULL;
	if (!why && k->origin.w) {
		simd_int3 moved = simd_abs(origin.xyz - k->origin.xyz);
		if (simd_reduce_max(moved) > 128 - MAX(side, k->origin.w)) why = "jump";
	}
	k->world = s->cacheWorld;
	k->signature = signature;
	if (fresh) {
		id<MTLBlitCommandEncoder> blit = giOtherBlit(cb);
		blit.label = @"GI light cache emptied";
		[blit fillBuffer:k->keys range:NSMakeRange(0, k->keys.length) value:0];
		[blit fillBuffer:k->nodes range:NSMakeRange(0, k->nodes.length) value:0];
		[blit fillBuffer:k->list range:NSMakeRange(0, 4) value:0];
		[blit endEncoding];
	}
	GiCacheResolve r = {.window = GI_CACHE_WINDOW, .least = GI_CACHE_LEAST, .most = GI_CACHE_MOST, .editWindow = GI_CACHE_EDIT_WINDOW,
	                    .editLeast = GI_CACHE_EDIT_LEAST, .maxAge = GI_CACHE_MAX_AGE, .clear = why != NULL,
	                    .restartReach = GI_CACHE_REACH, .unseen = GI_CACHE_UNSEEN, .faded = GI_CACHE_FADED,
	                    .relaxReach = GI_CACHE_RELAX, .bounceLeast = GI_CACHE_BOUNCE_LEAST, .sweepCount = GI_CACHE_SWEEP};
	r.sweepFirst = (uint32_t)((uint64_t)k->frame * GI_CACHE_SWEEP % ((uint64_t)k->buckets * 8));
	// Only the mirrors, the rough reflections and the plants' ground (mcopt.shade.ptgi.test.plantGround, giPixelPlantGround)
	// read what the feed keeps (the bounce part is the trace's own): without them in the frame neither the sweep nor the feed
	// runs. (The feed's small dispatch costs its paths' latency, a few tenths of a millisecond, whatever their number.)
	k->readers = s->reflections || s->roughReflections || s->materials || p->lightDir.w > .5f || s->plantGroundOn;
	if (!k->readers) r.sweepCount = 0;
	if (giCacheTune[3] != 0) r.sweepCount = giCacheTune[3] < 0 ? 0 : (uint32_t)giCacheTune[3];
	if (why) {
		k->cleared = true;
		k->clearReason = why;
		memset(k->relax, 0, sizeof(k->relax));
	} else if (g->serial != k->serial) {
		// The publication's edits, once: nodes within GI_CACHE_REACH blocks of its changed cells start anew (of a box over
		// 32 blocks across, from edits far apart, they keep a few samples instead, so a burst of redstone does not empty the
		// cache), those within GI_CACHE_RELAX keep a short window for GI_CACHE_EDIT_FRAMES frames; changed lamps restart
		// the nodes they can reach.
		if (g->changes.minimum.w > 0) {
			simd_float3 span = g->changes.maximum.xyz - g->changes.minimum.xyz;
			r.restartLow = g->changes.minimum;
			r.restartHigh = g->changes.maximum;
			r.restartLow.w = simd_reduce_max(span) <= 32 ? 1 : 2;
			memmove(k->relax + 1, k->relax, 3 * sizeof(GiChanges));
			k->relax[0] = g->changes;
			k->relax[0].minimum.w = GI_CACHE_EDIT_FRAMES;
		}
		if (emitter.minimum.w > 0) {
			int count = lamps && lamps->count >= 1 && lamps->count <= 4 ? lamps->count : 0;
			for (int i = 0; i < count; i++) r.lamps[i] = lamps->at[i];
			r.lampCount = (uint32_t)count;
			if (!count) {
				r.lamps[0] = emitter.minimum;
				r.lamps[1] = emitter.maximum;
				r.lampCount = 5;
			}
		}
	}
	k->serial = g->serial;
	for (int i = 0; i < 4; i++) {
		if (k->relax[i].minimum.w <= 0) continue;
		r.relaxLow[i] = k->relax[i].minimum;
		r.relaxHigh[i] = k->relax[i].maximum;
		r.relaxLow[i].w = 1;
		k->relax[i].minimum.w--;
	}
	k->origin = origin;
	k->frame++;
	simd_float3 luminance = {.2126f, .7152f, .0722f};
	k->args = (GiCacheArgs){.keys = k->keys.gpuAddress, .nodes = k->nodes.gpuAddress, .list = k->list.gpuAddress,
	                        .reference = k->nodes.gpuAddress, .origin = origin, .buckets = k->buckets, .frame = k->frame,
	                        .capacity = GI_CACHE_LIST, .confident = GI_CACHE_CONFIDENT, .youngPaths = GI_CACHE_YOUNG_PATHS,
	                        .settledShare = GI_CACHE_SETTLED_SHARE, .thin = GI_CACHE_THIN, .filled = GI_CACHE_FILLED,
	                        .bounceConfident = GI_CACHE_BOUNCE_CONFIDENT, .bounceRefresh = GI_CACHE_BOUNCE_REFRESH,
	                        .bounceSpacing = GI_CACHE_BOUNCE_SPACING};
	// The frame's light includes moving lights (the held torch, entity lights): what the trace finds then moves with them,
	// so it adds nothing (the feed's paths leave them out).
	if (p->moving.w > 0) k->args.flags |= GI_CACHE_NO_DEPOSITS;
	if (giCacheStats) k->args.stats = giCacheStats.gpuAddress;
	if (giCacheTune[0] > 0) k->args.bounceSpacing = (int32_t)giCacheTune[0];
	if (giCacheTune[1] > 0) k->args.bounceConfident = giCacheTune[1];
	if (giCacheTune[2] > 0) k->args.bounceRefresh = (uint32_t)giCacheTune[2];
	k->args.level = simd_dot(p->sky.xyz, luminance) + simd_dot(p->sun.xyz, luminance);
	{
		id<MTLBlitCommandEncoder> blit = giOtherBlit(cb); // (this frame's list starts empty: the resolve's sweep fills it first)
		blit.label = @"GI light cache list emptied";
		[blit fillBuffer:k->list range:NSMakeRange(0, 4) value:0];
		[blit endEncoding];
	}
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_CACHE, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [cb computeCommandEncoderWithDescriptor:timed] : [cb computeCommandEncoder];
	c.label = @"GI light cache resolve";
	[c setComputePipelineState:k->resolve];
	[c setBytes:&r length:sizeof(r) atIndex:0];
	[c setBytes:&k->args length:sizeof(k->args) atIndex:25];
	[c useResource:k->keys usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[c useResource:k->nodes usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[c useResource:k->list usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[c dispatchThreads:MTLSizeMake((NSUInteger)k->buckets * 8, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
	[c endEncoding];
	k->live = true;
	return true;
}
// The ray flag of this frame's readers and trace: the cache's variants while the table is live.
static GiRayFlags giCacheFlag(GiPixel *s) { return s->cache && s->cache->live ? GI_RAY_LIGHT_CACHE : 0; }
// Binds the frame's table at index for a pipeline with GI_RAY_LIGHT_CACHE.
static void giCacheBind(GiPixel *s, id<MTLComputeCommandEncoder> c, NSUInteger index) {
	GiLightCache *k = s->cache;
	[c setBytes:&k->args length:sizeof(k->args) atIndex:index];
	if (giCacheStats) [c useResource:giCacheStats usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[c useResource:k->keys usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[c useResource:k->nodes usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[c useResource:k->list usage:MTLResourceUsageRead | MTLResourceUsageWrite];
}
// The feed, after the frame's last reader (gi_cache_feed): the listed nodes' paths, sized by the list (gi_cache_sizes).
// args: the frame's own, or a test's (GI_CACHE_REFERENCE, with the reference sums it makes resident in extra).
static void giCacheFeedWith(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, const GiScene *g,
                            const GiCacheArgs *args, id<MTLBuffer> extra) {
	GiLightCache *k = s->cache;
	GiRayPipeline *ray = giRayDeferred(s, GI_CACHE_KERNEL, 0, NULL); // (off the render thread: no feed until it is ready)
	if (!ray) return;
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_CACHE, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
	c.label = @"GI light cache feed";
	[c setComputePipelineState:k->sizer];
	[c setBytes:args length:sizeof(*args) atIndex:25];
	[c useResource:k->keys usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[c useResource:k->nodes usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[c useResource:k->list usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	if (extra) [c useResource:extra usage:MTLResourceUsageRead | MTLResourceUsageWrite];
	[c setBuffer:k->sizes offset:0 atIndex:0];
	[c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
	if (!giRayBind(c, cb, ray, g->texels, nil)) {
		[c endEncoding];
		[c release];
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
	[c setTexture:s->environment ?: s->material atIndex:22];
	[c dispatchThreadgroupsWithIndirectBuffer:k->sizes indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[c endEncoding];
	[c release];
}
static void giCacheFeed(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, const GiScene *g) {
	if (s->cache && s->cache->live && s->cache->readers && giCacheTune[4] == 0) giCacheFeedWith(s, enc, cb, p, g, &s->cache->args, nil);
}
// The table's memory in bytes, 0 while it does not exist (the fixtures' and the readout's).
uint64_t mc_gipixel_light_cache_bytes(GiPixel *s) { return s && s->cache ? s->cache->bytes : 0; }
