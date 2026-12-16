// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The start-up warm-up (GiWarmUp.java): the pipelines a session at the player's settings asks for, built in the background
// at QoS utility and dropped, so that Metal's shader cache (kept on disk per app) has them when the game's own code asks:
// at the title screen when path tracing is on, and when it is switched on in play. Included once, by mcgipixel.m, after
// mc_gipixel_prepare. Nothing the game draws with is made or kept here: the tracer's own preparation and its workers still
// build every pipeline they use, exactly as before, and find them in the cache (a cold ray variant 0.4 to 1.9 s, a warm
// one under 0.5 ms; tools/shade/giwarm). A failure is only logged in the result: the game then compiles as it did before.
#include <Block.h>
static bool giFarBandPipeline(GiPixel *s);

// What the player's settings turn on (GiWarmUp.features): which constants a frame's pipelines can carry.
enum {
	GI_WARM_ACTORS = 1 << 0,        // traced models (the player's in the light or mirror, mobs and items)
	GI_WARM_ENTITY_LIGHTS = 1 << 1, // entity lights with held lights on (constant 47)
	GI_WARM_MATERIALS = 1 << 2,     // the built-in materials (58)
	GI_WARM_HIGHLIGHTS = 1 << 3,    // specular highlights: their kernel and compositions
	GI_WARM_WATER = 1 << 4,         // the traced water mirror
	GI_WARM_GLASS = 1 << 5,         // and the glass mirror
	GI_WARM_PLAYER = 1 << 6,        // the player's model in those mirrors (49)
	GI_WARM_ROUGH = 1 << 7,         // rough metal reflections (51)
	GI_WARM_MIRRORS = 1 << 8,       // polished metals' mirror kernel
	GI_WARM_DISTANT = 1 << 9,       // the distant terrain: its variants, band and trace
	GI_WARM_PAIRED = 1 << 10,       // paired bounce lights (48)
	GI_WARM_MANY = 1 << 11,         // many lights (53)
	GI_WARM_CLOUD_SUN = 1 << 12,    // the clouds' shadow on the traced sun (55)
	GI_WARM_LIGHT_MEMORY = 1 << 13, // the light memory trial
	GI_WARM_SINGLE = 1 << 14,       // one path per pixel (every level)
	GI_WARM_PREPARED = 1 << 15,     // a trace grid 2x to 4x coarser than the raster (prepared receivers, packed composition)
	GI_WARM_LEAF = 1 << 16,         // light through leaves (67)
	GI_WARM_LOOK = 1 << 17,         // emitting cubes keep the raster's colour (61), on by default
	GI_WARM_SOLAR = 1 << 18,        // the window sun's shared donor cache (default on)
	GI_WARM_YOUNG = 1 << 19,        // more paths on young texels (youngPaths bit 0: constant 71)
	GI_WARM_YOUNG_SKIP = 1 << 20,   // settled texels skipping frames (youngPaths bit 1: 72, and its filter kernels)
	GI_WARM_YOUNG_CLAMP = 1 << 21,  // the young clamp's filter kernels (52, default on)
	GI_WARM_YOUNG_PRIOR = 1 << 22,  // the young prior's filter kernels (78) and its light volume
	GI_WARM_RESERVOIRS = 1 << 23,   // shared bounces (62) and their resampling kernels
	GI_WARM_MIRROR_MOBS = 1 << 24,  // the entities in the water and glass mirrors (73)
	GI_WARM_MIRROR_HITS = 1 << 25,  // the mirrors' history (120) and the glass half grid's upsample with it
	GI_WARM_PANE = 1 << 26,         // light on glass panes: the light volume (default on)
	GI_WARM_LIGHT_CACHE = 1 << 27,  // the light cache (mcgicache.h, a test switch): its readers' and feed's variants (75, 76)
	GI_WARM_LIGHT_CACHE_BOUNCE = 1 << 28, // and its bounce part read by the trace (77)
	GI_WARM_BOUNCE_SPLIT = 1 << 29, // bounced light on a lattice (mcgibounce.h, a test switch): shared bounces and the passes (79, 80)
	GI_WARM_ACTOR_SHADE = 1u << 30, // an entity's shadow from placed lamps follows it (mcopt.shade.ptgi.test.entityShade, 140)
	GI_WARM_PLAYER_FEET = 1u << 31, // the ground under the player's feet in first person (test.playerFeet, with "Your body": 141)
};
enum { GI_WARM_MAX = 1024, GI_WARM_COMPOSE = 0xffu };

static int giWarmAdd(uint64_t *out, int n, uint32_t kernel, GiRayFlags flags) {
	if (kernel != GI_WARM_COMPOSE) flags = giRayVariantFlags((GiRayKernel)kernel, flags);
	for (int i = 0; i < n; i++)
		if (out[2 * i] == kernel && out[2 * i + 1] == flags) return n;
	if (n >= GI_WARM_MAX) return n;
	out[2 * n] = kernel;
	out[2 * n + 1] = flags;
	return n + 1;
}
// The records a session at these settings asks for, as giPixelTrace and the previews pick them (kernel and flags, or
// GI_WARM_COMPOSE and a composition key), most likely first. Which ones a frame takes also depends on its scene (models in
// view, a window, glass or water near, a held light): every combination of those is listed, so a session needs a subset.
// Not listed, because no setting makes them likely: light subpaths (emitter paths, off), the deep-bounce cache, polished
// metal's sun relay and mirrored lamps (need a pack's metals), the window sun's per-receiver mode, the Nether's ambient.
// out holds 2 * GI_WARM_MAX words (kernel, then the 64-bit flags or the key); returns the number of records.
int mc_gipixel_warm_census(uint32_t features, uint32_t format, uint64_t *out) {
	int n = 0;
	// The light cache's variants (GI_RAY_LIGHT_CACHE): each frame's trace and readers ask for them first, without them until
	// they are ready; its feed kernel. (Its resolve and sizing pipelines: giWarmRenderThreadPipelines.)
	GiRayFlags cache = features & GI_WARM_LIGHT_CACHE ? GI_RAY_LIGHT_CACHE : 0;
	if (cache && (features & GI_WARM_LIGHT_CACHE_BOUNCE)) cache |= GI_RAY_LIGHT_CACHE_BOUNCE;
	uint32_t base = (features & GI_WARM_SINGLE ? GI_RAY_SINGLE_PATH : 0) | (features & GI_WARM_PREPARED ? GI_RAY_PREPARED_RECEIVER : 0) |
	                (features & GI_WARM_MATERIALS ? GI_RAY_MATERIALS : 0) | (features & GI_WARM_LIGHT_MEMORY ? GI_RAY_LIGHT_MEMORY : 0);
	// Optional constants (giRayVariant): the frame uses the pipeline with them once ready, else the one without.
	uint32_t optional = (features & GI_WARM_PAIRED ? GI_RAY_SECOND_PAIR : 0) | (features & GI_WARM_MANY ? GI_RAY_MANY_LIGHTS : 0) |
	                    (features & GI_WARM_CLOUD_SUN ? GI_RAY_LOOK_CLOUD_SUN : 0) | (features & GI_WARM_LEAF ? GI_RAY_LEAF_LIGHT : 0);
	// The young schedules a frame can trace with (mcgiyoung.h): none (the first frames, before the filter has a history),
	// more paths alone, and with settled texels skipping. A schedule drops the one-path loop (its added paths need it).
	// Most likely first: the settled schedule, none, then more paths alone (a lighting change turns the skip off).
	uint32_t young[3] = {0};
	int youngs = 1;
	uint32_t settled = (features & GI_WARM_YOUNG ? GI_RAY_YOUNG_PATHS : 0) | (features & GI_WARM_YOUNG_SKIP ? GI_RAY_YOUNG_SKIP : 0);
	if (settled) {
		young[0] = settled;
		young[1] = 0;
		youngs = 2;
		if (settled == (GI_RAY_YOUNG_PATHS | GI_RAY_YOUNG_SKIP)) young[youngs++] = GI_RAY_YOUNG_PATHS;
	}
	// Shared bounces: the path kernel with them (62) where the frame has no light subpaths, which the census leaves out.
	// (the bounce lattice turns them on: mcgibounce.h)
	uint32_t reservoirs = features & (GI_WARM_RESERVOIRS | GI_WARM_BOUNCE_SPLIT) ? GI_RAY_RESERVOIRS : 0;
	// The bounce lattice's direct and bounce passes beside each shared-bounces pipeline, and the reuse pass's variant.
	GiRayFlags split = features & GI_WARM_BOUNCE_SPLIT ? GI_RAY_BOUNCE_SPLIT : 0;
	// The traced entities' constants, deferred as the optional ones are and asked for with them: an entity's shadow from
	// placed lamps (GI_RAY_ACTOR_SHADE, with the entity history) and, in first person with the player's model in the trace,
	// the ground under its feet (GI_RAY_PLAYER_FEET, also the reuse passes'); first person, then third. (Without models in
	// the frame giRayVariantFlags drops them, and the record is one listed already.)
	GiRayFlags shade = features & GI_WARM_ACTOR_SHADE ? GI_RAY_ACTOR_SHADE : 0, feet = features & GI_WARM_PLAYER_FEET ? GI_RAY_PLAYER_FEET : 0;
	const GiRayFlags bodies[3] = {0, shade | feet, shade};
	uint32_t diffuse[32];
	int d = 0;
	// (a moving light, ENTITY_LIGHTS, comes with or without traced models: the player's torch, a mob's lantern)
	for (int actors = features & GI_WARM_ACTORS ? 1 : 0; actors >= 0; actors--)
		for (int lights = features & GI_WARM_ENTITY_LIGHTS ? 1 : 0; lights >= 0; lights--)
			for (int distant = features & GI_WARM_DISTANT ? 1 : 0; distant >= 0; distant--)
				for (int apertures = 1; apertures >= 0; apertures--)
					for (int absorbers = 0; absorbers <= 1; absorbers++) {
						uint32_t f = base | (actors ? GI_RAY_ACTORS : 0) | (lights ? GI_RAY_ENTITY_LIGHTS : 0) | (distant ? GI_RAY_DISTANT : 0) |
						             (apertures ? GI_RAY_APERTURES : 0) | (absorbers ? GI_RAY_NO_ABSORBERS : 0);
						if (d < 32) diffuse[d++] = f;
					}
	for (int i = 0; i < d; i++) {
		for (int y = 0; y < youngs; y++) {
			uint32_t f = young[y] ? (diffuse[i] & ~GI_RAY_SINGLE_PATH) | young[y] : diffuse[i];
			n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, f | reservoirs);
			if (reservoirs && !split) n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, f); // (drawn while shared bounces' pipelines build)
			if (optional) n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, f | reservoirs | optional);
			for (int o = 0; split && o <= (optional ? 1 : 0); o++) {
				n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, f | reservoirs | (o ? optional : 0) | GI_RAY_BOUNCE_SPLIT);
				n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, f | reservoirs | (o ? optional : 0) | GI_RAY_BOUNCE_PASS);
			}
			if (cache) n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, f | reservoirs | optional | cache);
			// (the light cache with the bounce lattice: both passes read and feed it)
			if (cache && split) {
				n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, f | reservoirs | optional | cache | GI_RAY_BOUNCE_SPLIT);
				n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, f | reservoirs | optional | cache | GI_RAY_BOUNCE_PASS);
			}
			// (the entities' constants: only with every deferred constant on, the one such a frame asks for)
			for (int b = 1; b < 3; b++) {
				if (!bodies[b]) continue;
				GiRayFlags full = f | reservoirs | optional | cache | bodies[b];
				n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, full);
				if (split) {
					n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, full | GI_RAY_BOUNCE_SPLIT);
					n = giWarmAdd(out, n, GI_DIFFUSE_KERNEL, full | GI_RAY_BOUNCE_PASS);
				}
			}
		}
		if (reservoirs) {
			n = giWarmAdd(out, n, GI_RESERVOIR_KERNEL, diffuse[i]);
			n = giWarmAdd(out, n, GI_RESERVOIR_HISTORY_KERNEL, diffuse[i]);
			if (split) n = giWarmAdd(out, n, GI_RESERVOIR_KERNEL, diffuse[i] | split);
			// (the light cache: the reuse adds each receiver's bounce to its deposit)
			if (cache) n = giWarmAdd(out, n, GI_RESERVOIR_KERNEL, diffuse[i] | split | GI_RAY_LIGHT_CACHE);
			if (cache && split) n = giWarmAdd(out, n, GI_RESERVOIR_KERNEL, diffuse[i] | GI_RAY_LIGHT_CACHE);
			// (the ground under the player's feet: the reuse passes take it too, with the light cache's constant where it is on)
			if (feet) {
				n = giWarmAdd(out, n, GI_RESERVOIR_KERNEL, diffuse[i] | (cache ? GI_RAY_LIGHT_CACHE : 0) | feet);
				if (split) n = giWarmAdd(out, n, GI_RESERVOIR_KERNEL, diffuse[i] | split | (cache ? GI_RAY_LIGHT_CACHE : 0) | feet);
				n = giWarmAdd(out, n, GI_RESERVOIR_HISTORY_KERNEL, diffuse[i] | feet);
			}
		}
		// the window sun's donors (sun mode 6, the default), traced from the same scene
		if ((features & GI_WARM_SOLAR) && (diffuse[i] & GI_RAY_APERTURES))
			n = giWarmAdd(out, n, GI_SOLAR_KERNEL, diffuse[i] | (optional & GI_RAY_LOOK_CLOUD_SUN));
	}
	uint32_t materials = features & GI_WARM_MATERIALS ? GI_RAY_MATERIALS : 0, actors = features & GI_WARM_ACTORS ? GI_RAY_ACTORS : 0;
	if (features & GI_WARM_MIRRORS) {
		n = giWarmAdd(out, n, GI_MIRROR_KERNEL, materials); // (mc_gipixel_mirrors' baseline)
		for (int i = 0; i < d; i++) {
			n = giWarmAdd(out, n, GI_MIRROR_KERNEL, diffuse[i]);
			n = giWarmAdd(out, n, GI_MIRROR_KERNEL, diffuse[i] | GI_RAY_MIRROR_HISTORY);
			if (cache) n = giWarmAdd(out, n, GI_MIRROR_KERNEL, diffuse[i] | GI_RAY_MIRROR_HISTORY | cache);
		}
	}
	if (features & GI_WARM_HIGHLIGHTS) {
		n = giWarmAdd(out, n, GI_HIGHLIGHT_KERNEL, actors | materials);
		n = giWarmAdd(out, n, GI_HIGHLIGHT_KERNEL, materials);
	}
	if (features & GI_WARM_WATER) {
		// giMirrorPipeline: the player and the entities as the frame has them, each fallback without them; with the history
		// (120) first, and without it until that one is ready.
		uint32_t body = features & GI_WARM_PLAYER ? GI_RAY_REFLECT_PLAYER : 0, mobs = features & GI_WARM_MIRROR_MOBS ? GI_RAY_REFLECT_ACTORS : 0;
		uint32_t hits[2] = {features & GI_WARM_MIRROR_HITS ? GI_RAY_MIRROR_HITS : 0, 0};
		const uint32_t shapes[4] = {body | mobs, body, mobs, 0};
		for (int k = 0; k < 2; k++)
			for (int h = 0; h < 2; h++) {
				uint32_t kernel = k ? GI_GLASS_KERNEL : GI_WATER_KERNEL;
				if (k && !(features & GI_WARM_GLASS)) continue;
				for (int j = 0; j < 4; j++) {
					n = giWarmAdd(out, n, kernel, shapes[j] | hits[h] | materials);
					if (cache) n = giWarmAdd(out, n, kernel, shapes[j] | hits[h] | materials | cache);
				}
			}
		n = giWarmAdd(out, n, GI_WATER_LIGHT_KERNEL, materials);
		n = giWarmAdd(out, n, GI_WATER_RESOLVE_KERNEL, materials);
		if (features & GI_WARM_GLASS) n = giWarmAdd(out, n, GI_GLASS_LIGHT_KERNEL, materials);
	}
	// The light volume (mcgitranslucent.h): light on glass panes (default on), and the young prior's surfaces.
	if (features & (GI_WARM_PANE | GI_WARM_YOUNG_PRIOR)) {
		n = giWarmAdd(out, n, GI_TRANSLUCENT_KERNEL, materials);
		if (features & GI_WARM_LEAF) n = giWarmAdd(out, n, GI_TRANSLUCENT_KERNEL, materials | GI_RAY_LEAF_LIGHT);
	}
	if (features & (GI_WARM_ROUGH | GI_WARM_MATERIALS)) {
		n = giWarmAdd(out, n, GI_ROUGH_KERNEL, GI_RAY_CONDUCTORS | materials);
		if (cache) n = giWarmAdd(out, n, GI_ROUGH_KERNEL, GI_RAY_CONDUCTORS | materials | cache);
		n = giWarmAdd(out, n, GI_WARM_COMPOSE, GI_ROUGH_TEMPORAL_KEY);
		n = giWarmAdd(out, n, GI_WARM_COMPOSE, GI_ROUGH_SPATIAL_KEY);
		n = giWarmAdd(out, n, GI_WARM_COMPOSE, GI_ROUGH_COMPOSE_KEY | format << 5 | (materials ? 8u : 0));
	}
	if (cache) n = giWarmAdd(out, n, GI_CACHE_KERNEL, materials);
	// The compositions (giComposeKey): packed on a coarser grid, highlights, the water bed's light (wet).
	for (int packed = features & GI_WARM_PREPARED ? 1 : 0; packed >= 0; packed--)
		for (int highlights = features & GI_WARM_HIGHLIGHTS ? 1 : 0; highlights >= 0; highlights--)
			for (int wet = 0; wet <= 1; wet++)
				n = giWarmAdd(out, n, GI_WARM_COMPOSE, format << 5 | (features & GI_WARM_LOOK ? 16u : 0) | (materials ? 8u : 0) |
				                                       (uint32_t)highlights << 2 | (uint32_t)packed << 1 | (uint32_t)wet);
	return n;
}

// The last warm-up's outcome: 0 none, 1 running (including teardown), 2 done, 3 done with failures, 4 cancelled.
// Serialize acquisition, cancellation and terminal publication. No compilation or teardown under this lock.
static os_unfair_lock giWarmLock = OS_UNFAIR_LOCK_INIT;
static _Atomic int giWarmState;
static _Atomic bool giWarmCancelled;
static _Atomic double giWarmPrepareMs, giWarmTotalMs;
static _Atomic int giWarmBuilt, giWarmFailed, giWarmRecords;

static inline bool giWarmStop(bool probe) {
	return probe && atomic_load(&giWarmCancelled);
}
void mc_gipixel_warm_cancel(void) {
	os_unfair_lock_lock(&giWarmLock);
	if (atomic_load(&giWarmState) == 1) atomic_store(&giWarmCancelled, true);
	os_unfair_lock_unlock(&giWarmLock);
}
static void giWarmFinish(uint64_t start, bool failed) {
	os_unfair_lock_lock(&giWarmLock);
	bool cancelled = atomic_load(&giWarmCancelled);
	if (failed && !cancelled) atomic_store(&giWarmFailed, 1);
	atomic_store(&giWarmTotalMs, (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) * 1e-6);
	atomic_store(&giWarmState, cancelled ? 4 : atomic_load(&giWarmFailed) ? 3 : 2);
	os_unfair_lock_unlock(&giWarmLock);
}

// The pipelines the game builds on the render thread the first time it meets them (the distant band, giFarBandPipeline;
// the glass mirror's blend), asked for here with the same descriptors so that the render thread finds them in the cache.
static bool giWarmRenderThreadPipelines(GiPixel *s, uint32_t features, MTLPixelFormat format) {
	bool ok = true;
	bool preparing = giPreparing;
	giPreparing = true; // (the filter's builds below count render-thread stalls otherwise: this is a worker)
	if (!atomic_load(&giWarmCancelled) && (features & GI_WARM_DISTANT)) ok &= giFarBandPipeline(s);
	// The compute filter's young kernels (mcgiyoung.h), built on the first frame that asks for them: the temporal kernel for
	// each schedule (key bits 2 clamp, 4 prior, 8 skip; detail, a test switch, left out) and the skipping excess kernel.
	if (!atomic_load(&giWarmCancelled) && (features & (GI_WARM_YOUNG_SKIP | GI_WARM_YOUNG_PRIOR))) {
		int base = (features & GI_WARM_YOUNG_CLAMP ? 2 : 0) | (features & GI_WARM_YOUNG_PRIOR ? 4 : 0);
		if (base & 4) ok &= giYoungTemporal(s, base) != nil;
		if (!atomic_load(&giWarmCancelled) && (features & GI_WARM_YOUNG_SKIP)) {
			ok &= giYoungTemporal(s, base | 8) != nil;
			if (!atomic_load(&giWarmCancelled)) ok &= giYoungExcessSkip(s) != nil;
		}
	}
	// The glass mirror's half-grid upsample with the history's hits (120), below ultra (glassScale 2).
	if (!atomic_load(&giWarmCancelled) && (features & GI_WARM_GLASS) && (features & GI_WARM_MIRROR_HITS) && !s->glassUpsampleHits) @autoreleasepool {
		MTLFunctionConstantValues *values = [[MTLFunctionConstantValues new] autorelease];
		bool on = true;
		[values setConstantValue:&on type:MTLDataTypeBool atIndex:120];
		id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:@"gi_glass_upsample" constantValues:values error:NULL] autorelease];
		if (fn) s->glassUpsampleHits = [s->device newComputePipelineStateWithFunction:fn error:NULL];
		ok &= s->glassUpsampleHits != nil;
	}
	giPreparing = preparing;
	if (atomic_load(&giWarmCancelled)) return ok;
	// The light cache's resolve and sizing pipelines (giCacheBuildStart builds them on a worker the first time the switch is on).
	if (features & GI_WARM_LIGHT_CACHE) @autoreleasepool {
		id<MTLComputePipelineState> resolve = giCachePipeline(s, @"gi_cache_resolve");
		ok &= resolve != nil;
		[resolve release];
		if (atomic_load(&giWarmCancelled)) return ok;
		id<MTLComputePipelineState> sizer = giCachePipeline(s, @"gi_cache_sizes");
		ok &= sizer != nil;
		[sizer release];
	}
	if (atomic_load(&giWarmCancelled)) return ok;
	if ((features & GI_WARM_WATER) && (features & GI_WARM_GLASS)) @autoreleasepool {
		NSError *error = nil;
		id<MTLFunction> fragment = [[s->rayLibrary newFunctionWithName:@"gi_glass_blend"
		                                                constantValues:[[MTLFunctionConstantValues new] autorelease] error:&error] autorelease];
		MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
		pd.label = @"GI traced glass blend";
		pd.vertexFunction = s->vs;
		pd.fragmentFunction = fragment;
		pd.colorAttachments[0].pixelFormat = format;
		id<MTLRenderPipelineState> blend = fragment ? [s->device newRenderPipelineStateWithDescriptor:pd error:&error] : nil;
		ok &= blend != nil;
		[blend release];
	}
	return ok;
}

// Starts a warm-up on the preparation's queue (so a world's preparation started later finds its pipelines compiled) and
// returns at once. On that queue: the preparation's whole build (giPixelBuild, a cache hit when a preparation has run),
// then on utility workers every census record and the render-thread pipelines, then everything is released. ctx may be
// NULL before a world (the title screen): the system's device, the one the game's context uses. 0 if none was started.
// The QoS the warm-up's builds start at (GiWarmUp): user-initiated while the title or a loading screen is up, utility once a
// world is on screen. Any thread.
static _Atomic int giWarmQos = QOS_CLASS_UTILITY;
void mc_gipixel_warm_qos(int high) {
	atomic_store(&giWarmQos, high ? QOS_CLASS_USER_INITIATED : QOS_CLASS_UTILITY);
}

// Further settings the next warm-up also lists the pipelines of, after the current ones (GiWarmUp: the other quality levels,
// the A/B keys' other states), up to eight.
static uint32_t giWarmAlso[8];
static int giWarmAlsoCount;
void mc_gipixel_warm_also(const uint32_t *sets, int n) {
	os_unfair_lock_lock(&giWarmLock);
	giWarmAlsoCount = !sets || n < 0 ? 0 : n > 8 ? 8 : n;
	for (int i = 0; i < giWarmAlsoCount; i++) giWarmAlso[i] = sets[i];
	os_unfair_lock_unlock(&giWarmLock);
}

// The first frame's set (mcgihold.h, giFrameSet): listed first.
enum { GI_FRAME_SET_MAX = 96 };
static int giFrameSet(uint32_t features, uint32_t format, uint64_t *out, bool urgent);

// Needed now first (12 December 2026): a lane takes no new record while a build a frame waits for, or the tracer's own
// preparation, is in flight (giUrgentPending, mcgipixel.m), and looks again GI_WARM_GATE_MS later; and the lanes leave
// giWarmReserve of Metal's concurrent compiles free for such builds. mc_gipixel_warm_gate(0)
// (mcopt.shade.ptgi.test.warmGate=false): every compile slot and no gate, as before. Any thread; read as each lane starts.
enum { GI_WARM_GATE_MS = 20 };
static _Atomic int giWarmGate = 1, giWarmReserve = 4;
void mc_gipixel_warm_gate(int on) {
	atomic_store(&giWarmGate, on != 0);
}

int mc_gipixel_warm(Ctx *ctx, const char *source, uint32_t features, uint32_t format) {
	@autoreleasepool {
		id<MTLDevice> device = ctx && ctx->device ? [ctx->device retain] : MTLCreateSystemDefaultDevice();
		NSString *text = source ? [[NSString alloc] initWithUTF8String:source] : nil;
		bool valid = device && text && mcGiDeviceSupported(device);
		os_unfair_lock_lock(&giWarmLock);
		if (!valid || atomic_load(&giWarmState) != 0) {
			os_unfair_lock_unlock(&giWarmLock);
			[device release];
			[text release];
			return 0;
		}
		uint32_t also[8];
		int alsoCount = giWarmAlsoCount;
		memcpy(also, giWarmAlso, sizeof also);
		atomic_store(&giWarmCancelled, false);
		atomic_store(&giWarmPrepareMs, 0);
		atomic_store(&giWarmTotalMs, 0);
		atomic_store(&giWarmBuilt, 0);
		atomic_store(&giWarmFailed, 0);
		atomic_store(&giWarmRecords, 0);
		atomic_store(&giWarmState, 1);
		os_unfair_lock_unlock(&giWarmLock);
		uint64_t *records = calloc(2 * GI_WARM_MAX, sizeof(uint64_t));
		int count = 0;
		// first what a first frame at these settings asked for last time (or the census's likeliest), then the rest
		if (records) {
			uint64_t first[2 * GI_FRAME_SET_MAX];
			int f = giFrameSet(features, format, first, false);
			for (int i = 0; i < f; i++) count = giWarmAdd(records, count, (uint32_t) first[2 * i], (GiRayFlags) first[2 * i + 1]);
			uint64_t more[2 * GI_WARM_MAX];
			int m = mc_gipixel_warm_census(features, format, more);
			for (int i = 0; i < m; i++) count = giWarmAdd(records, count, (uint32_t) more[2 * i], (GiRayFlags) more[2 * i + 1]);
		}
		uint32_t allFeatures = features;
		for (int a = 0; a < alsoCount && records && !atomic_load(&giWarmCancelled); a++) {
			uint64_t more[2 * GI_WARM_MAX];
			int m = mc_gipixel_warm_census(also[a], format, more);
			for (int i = 0; i < m; i++) count = giWarmAdd(records, count, (uint32_t) more[2 * i], (GiRayFlags) more[2 * i + 1]);
			allFeatures |= also[a];
		}
		atomic_store(&giWarmRecords, count + 1); // (and the render thread's pipelines, one task)
		uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		giPipelineAsyncAt((qos_class_t) atomic_load(&giWarmQos), ^{
			@autoreleasepool {
				char err[4096] = {0};
				giPreparing = true; // (as the preparation: nothing counted as a render-thread stall)
				giWarmPrep = true;
				GiPixel *s = records && !atomic_load(&giWarmCancelled) ? giPixelBuild(device, text, err, sizeof err) : NULL;
				giWarmPrep = false;
				giPreparing = false;
				atomic_store(&giWarmPrepareMs, (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) * 1e-6);
				[text release];
				if (!s || atomic_load(&giWarmCancelled)) {
					if (!atomic_load(&giWarmCancelled)) fprintf(stderr, "[mcopt] GI warm-up: %s\n", records ? err : "cannot allocate records");
					free(records);
					mc_gipixel_free(s);
					[device release];
					giWarmFinish(start, true);
					return;
				}
				// The records off this queue, so that a world's preparation queued behind it does not wait for them: as many at
				// once as Metal compiles at once, each dispatched at the QoS in effect when it starts (mc_gipixel_warm_qos: high
				// while the title or a loading screen is up, lowered once a world is on screen), so the remainder follows a change.
				int total = count + 1, lanes = (int) device.maximumConcurrentCompilationTaskCount;
				if (atomic_load(&giWarmGate)) lanes -= atomic_load(&giWarmReserve); // (slots kept for what a frame needs now)
				if (lanes < 2) lanes = 2;
				if (lanes > total) lanes = total;
				__block atomic_int next = 0, finished = 0;
				__block void (^lane)(void);
				void (^item)(int) = ^(int i) {
					@autoreleasepool {
						if (atomic_load(&giWarmCancelled)) return; // Once registered, always finish and leave the flight.
						bool ok;
						// (first the pipelines the render thread would otherwise build itself on a first traced frame)
						if (i == 0) {
							ok = giWarmRenderThreadPipelines(s, allFeatures, (MTLPixelFormat)format);
							if (atomic_load(&giWarmCancelled)) return;
						} else if (!giFlightBegin((uint32_t) records[2 * (i - 1)], records[2 * (i - 1) + 1])) {
							ok = true; // (a frame's build has it in flight: not compiled twice)
							atomic_fetch_add(&giFlightJoined, 1);
						} else if (records[2 * (i - 1)] == GI_WARM_COMPOSE) {
							GiComposeVariant v = {0};
							v.key = (uint32_t)records[2 * (i - 1) + 1];
							giComposeBuild(s, &v);
							ok = v.pipeline != nil;
							[v.pipeline release];
							giFlightEnd(GI_WARM_COMPOSE, v.key);
						} else {
							GiRayVariant v = {0};
							v.kernel = (GiRayKernel)records[2 * (i - 1)];
							v.flags = records[2 * (i - 1) + 1];
							giRayBuildVariant(s, &v);
							ok = v.ray.pipeline != nil;
							giRayRelease(&v.ray);
							giFlightEnd((uint32_t) records[2 * (i - 1)], records[2 * (i - 1) + 1]);
						}
						atomic_fetch_add(ok ? &giWarmBuilt : &giWarmFailed, 1);
					}
				};
				void (^done)(void) = ^{
					free(records);
					mc_gipixel_free(s);
					[device release];
					giWarmFinish(start, false);
				};
				lane = [^{
					int i;
					for (;;) {
						if (atomic_load(&giWarmCancelled)) break; // Even gated lanes must reach finished.
						// (needed now first: while a frame's build or the preparation is in flight, no new record; again shortly)
						if (atomic_load(&giWarmGate) && atomic_load(&giUrgentPending) > 0) {
							dispatch_after(dispatch_time(DISPATCH_TIME_NOW, GI_WARM_GATE_MS * NSEC_PER_MSEC),
							               dispatch_get_global_queue((qos_class_t) atomic_load(&giWarmQos), 0), lane);
							return;
						}
						if ((i = atomic_fetch_add(&next, 1)) >= total) break;
						item(i);
						if (atomic_load(&giWarmCancelled)) break;
						// (the next item at the QoS in effect now: on a fresh dispatch, so a lowered QoS takes hold)
						if ((qos_class_t) atomic_load(&giWarmQos) != qos_class_self()) {
							dispatch_async(dispatch_get_global_queue((qos_class_t) atomic_load(&giWarmQos), 0), lane);
							return;
						}
					}
					if (atomic_fetch_add(&finished, 1) == lanes - 1) {
						done();
						[lane release]; // (the dispatch running this holds its own reference until it returns)
					}
				} copy];
				for (int l = 0; l < lanes; l++) dispatch_async(dispatch_get_global_queue((qos_class_t) atomic_load(&giWarmQos), 0), lane);
			}
		});
		return 1;
	}
}

// {state (0 none, 1 running, 2 done, 3 done with failures, 4 cancelled), preparation ms, total ms, records, built, failed}.
void mc_gipixel_warm_status(double *out) {
	os_unfair_lock_lock(&giWarmLock);
	out[0] = atomic_load(&giWarmState);
	out[1] = atomic_load(&giWarmPrepareMs);
	out[2] = atomic_load(&giWarmTotalMs);
	out[3] = atomic_load(&giWarmRecords);
	out[4] = atomic_load(&giWarmBuilt);
	out[5] = atomic_load(&giWarmFailed);
	os_unfair_lock_unlock(&giWarmLock);
}
// A later warm-up may start (path tracing switched on again after the settings changed). Any thread; no-op while running.
void mc_gipixel_warm_reset(void) {
	os_unfair_lock_lock(&giWarmLock);
	if (atomic_load(&giWarmState) >= 2) atomic_store(&giWarmState, 0);
	os_unfair_lock_unlock(&giWarmLock);
}
