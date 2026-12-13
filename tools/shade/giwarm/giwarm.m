// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// giwarm: how long path tracing's own shaders take to compile, through the mod's native code (mcgipixel.m, included as the
// fixtures include it) and the shipped shaders, cold or warm (run.sh gives every cold run a process identity of its own, so
// Metal's shader cache cannot hit; nobody else's cache is read, changed or emptied).
//   giwarm SHADER_DIR [steps...]
// Steps, in order given:
//   library      the tracer's library from source (newLibraryWithSource, MSL 3.0, as giPixelBuild)
//   prepare      the preparation worker's whole build (giPixelBuild with giPreparing: library, baseline, prewarm variants,
//                filter, distant trace, the previews' small kernels)
//   variants     after prepare: each later ray / composition variant and render-thread pipeline alone, one after another
//   parallel     after prepare: the same set at once on the variant workers' queue (QOS_CLASS_UTILITY), wall time
//   probe=LABEL  during the next step: game-like threads (one per performance core at default QoS, plus one at
//                user-interactive) each doing a fixed piece of work in a loop; prints how late it ran (starvation).
//                probe=idle measures them with nothing compiling first; GIWARM_PROBE_THREADS=N sets the default-QoS
//                threads (default: one per performance core, a fully loaded machine)
//   census       how many later pipelines each quality level's settings can ask for (mc_gipixel_warm_census)
//   cancel       cancel with the lanes gated, verify teardown and reset for another run
//   warmed[=L]   the warm-up as the game starts it at the title screen (mc_gipixel_warm, quality level L, default 4 =
//                ultra), then asserts that a first world's preparation, every pipeline of the census and the pipelines
//                the render thread builds itself all come from Metal's cache (each under WARM_MS, default 30); the
//                suffixes p, c and b below, and s: with "Fast player shadows" on (mcopt.shade.ptgi.test.entityShade)
//   launch=L     the title screen's warm-up: level L, then every other level and the A/B keys' other states, at the high QoS
//                (GIWARM_LOW=1: utility); prints the time
//   switch=A,B   the warm-up at level A with the other levels behind, then a switch to B: B's pipelines must all be cached
//   archive=DIR  open (or start) a binary archive in DIR (mcgiarchive.h): every later ray and composition pipeline names it
//   build=L      a first world at level L without warm-up: the preparation, then every census pipeline one after another
//   save[=grow]  write the archive (pipelines added, file size); with pipelines added since the last save it must be
//                written (=grow: and the file must have grown)
//   extra=N      after build=: the first N ray and the first N composition pipelines of ultra's census, one after another
//                (what a session at another level adds)
//   hits         every pipeline built since the archive was opened or last written came from it (none was added)
//   resave=N     after build=: the first N pipelines of ultra's census, the archive written after each; none may fail
//   fileok       the archive's file reads back as an archive (a new one, from the file)
//   farrange     the world's distant range guides stay on through a warm-up probe's end, and go with the world's tracer
//   cancelmid=L  a warm-up at level L stopped mid-compile ends as stopped within 10 s, and started again builds everything
//   twice[=D]    whether a pipeline asked for while the same one compiles in another tracer (the warm-up's) compiles twice
//   join=L[,N]   a cold first world (the needed-now gate's measure): the title screen's warm-up (N < 0: none, the warm-up
//                starts behind the world's preparation, as an automatic join), N ms later the tracer's
//                preparation and then a first frame's set through the game's urgent path; GIWARM_GATE=0 without the gate,
//                GIWARM_RESERVE=R slots kept free, GIWARM_RIVAL=K rival compiles at user-initiated, GIWARM_PREP_SERIAL=1 the
//                preparation's rest one after another, GIWARM_PREP_UI=1 the preparation at user-initiated, GIWARM_FRAMESET=1
//                the first frame's set started by the preparation, GIWARM_STAGES=K the frame's set asked in K parts,
//                GIWARM_FLIGHT=0 without the in-flight list, GIWARM_ASK_AFTER=MS the frame asks that long after the
//                preparation (the terrain gate's wait in game) (see the step)
//   urgent=L     a frame's builds behind a running warm-up: after the preparation, the title screen's warm-up (level L first,
//                everything behind, as launch=) starts at GIWARM_WARM_QOS (user-initiated, the default, or utility), and 1 s
//                later six ray pipelines no warm-up lists (the Nether's ambient, GI_RAY_DIMENSIONS) are asked for at once at
//                GIWARM_FRAME_QOS (user-initiated, the default: giUrgentQos; or utility); prints when each was ready. With
//                GIWARM_NOWARM=1 no warm-up runs (the builds alone)
// GIWARM_UTILITY=1: the prepare step at QoS utility (the game with the warm-up on) instead of user-initiated.
// Prints one line per item: "ITEM name ms" and a summary per step.
#include "../gipixelcheck/fixture.h"
#include <pthread.h>
#include <pthread/qos.h>
#include <sys/sysctl.h>
#include <sys/stat.h>

static double ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-6; }

// ---- starvation probe ----------------------------------------------------------------------------------------------
static volatile bool probing;
static double probeWorst[32], probeSum[32];
static int probeCount[32], probeLate[32];
static void *probeThread(void *arg) {
	int i = (int)(intptr_t)arg;
	pthread_set_qos_class_self_np(i == 0 ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_DEFAULT, 0);
	volatile double x = 1;
	while (probing) {
		double t0 = ms();
		// ~2 ms of arithmetic when the core is ours (calibrated below)
		for (int k = 0; k < 1500000; k++) x = x * 1.0000001 + 1e-9;
		double took = ms() - t0;
		if (took > probeWorst[i]) probeWorst[i] = took;
		probeSum[i] += took;
		probeCount[i]++;
		if (took > 8) probeLate[i]++;
	}
	return NULL;
}
static int probeThreads;
static pthread_t probes[32];
static void probeStart(void) {
	int perf = 0;
	size_t len = sizeof(perf);
	if (sysctlbyname("hw.perflevel0.physicalcpu", &perf, &len, NULL, 0) != 0 || perf <= 0) perf = 4;
	if (getenv("GIWARM_PROBE_THREADS")) perf = atoi(getenv("GIWARM_PROBE_THREADS")); // default-QoS threads (default: one per P core)
	probeThreads = perf + 1 > 32 ? 32 : perf + 1;
	memset(probeWorst, 0, sizeof probeWorst);
	memset(probeSum, 0, sizeof probeSum);
	memset(probeCount, 0, sizeof probeCount);
	memset(probeLate, 0, sizeof probeLate);
	probing = true;
	for (int i = 0; i < probeThreads; i++) pthread_create(&probes[i], NULL, probeThread, (void *)(intptr_t)i);
}
static void probeStop(const char *what) {
	probing = false;
	for (int i = 0; i < probeThreads; i++) pthread_join(probes[i], NULL);
	double worstUi = probeWorst[0], meanUi = probeCount[0] ? probeSum[0] / probeCount[0] : 0, worst = 0, sum = 0;
	int n = 0, late = 0;
	for (int i = 1; i < probeThreads; i++) {
		if (probeWorst[i] > worst) worst = probeWorst[i];
		sum += probeSum[i];
		n += probeCount[i];
		late += probeLate[i];
	}
	printf("PROBE %s: user-interactive thread chunk mean %.2f ms worst %.1f ms; %d default-QoS threads chunk mean %.2f ms worst %.1f ms, %d of %d chunks over 8 ms\n",
	       what, meanUi, worstUi, probeThreads - 1, n ? sum / n : 0, worst, late, n);
}

// ---- what is built ---------------------------------------------------------------------------------------------------
typedef struct { const char *name; GiRayKernel kernel; GiRayFlags flags; } RayItem;
// Later variants a session meets (not built by the preparation): the scene's actors, windows, a quality level's features.
static const RayItem rays[] = {
	{"diffuse actors", GI_DIFFUSE_KERNEL, GI_RAY_ACTORS},
	{"diffuse actors+apertures single prepared", GI_DIFFUSE_KERNEL, GI_RAY_ACTORS | GI_RAY_APERTURES | GI_RAY_SINGLE_PATH | GI_RAY_PREPARED_RECEIVER},
	{"diffuse actors+conductors+entity lights", GI_DIFFUSE_KERNEL, GI_RAY_ACTORS | GI_RAY_CONDUCTORS | GI_RAY_ENTITY_LIGHTS},
	{"diffuse +materials", GI_DIFFUSE_KERNEL, GI_RAY_ACTORS | GI_RAY_CONDUCTORS | GI_RAY_ENTITY_LIGHTS | GI_RAY_MATERIALS},
	{"diffuse +distant", GI_DIFFUSE_KERNEL, GI_RAY_ACTORS | GI_RAY_DISTANT | GI_RAY_ENTITY_LIGHTS | GI_RAY_MATERIALS},
	{"diffuse +paired+many", GI_DIFFUSE_KERNEL, GI_RAY_ACTORS | GI_RAY_ENTITY_LIGHTS | GI_RAY_MATERIALS | GI_RAY_SECOND_PAIR | GI_RAY_MANY_LIGHTS},
	{"diffuse +dimensions", GI_DIFFUSE_KERNEL, GI_RAY_ACTORS | GI_RAY_DIMENSIONS},
	{"mirror", GI_MIRROR_KERNEL, 0},
	{"mirror actors+conductors", GI_MIRROR_KERNEL, GI_RAY_ACTORS | GI_RAY_CONDUCTORS},
	{"highlights actors", GI_HIGHLIGHT_KERNEL, GI_RAY_ACTORS},
	{"highlights actors+materials", GI_HIGHLIGHT_KERNEL, GI_RAY_ACTORS | GI_RAY_MATERIALS},
	{"solar donors actors", GI_SOLAR_KERNEL, GI_RAY_ACTORS},
	{"light vertices actors", GI_LIGHT_KERNEL, GI_RAY_ACTORS},
	{"water mirror +player", GI_WATER_KERNEL, GI_RAY_REFLECT_PLAYER},
	{"water mirror light", GI_WATER_LIGHT_KERNEL, 0},
	{"water mirror resolve", GI_WATER_RESOLVE_KERNEL, 0},
	{"glass mirror +player", GI_GLASS_KERNEL, GI_RAY_REFLECT_PLAYER},
	{"glass mirror light", GI_GLASS_LIGHT_KERNEL, 0},
	{"rough metals +materials", GI_ROUGH_KERNEL, GI_RAY_CONDUCTORS | GI_RAY_MATERIALS},
};
enum { RAYS = sizeof(rays) / sizeof(*rays) };
static const MTLPixelFormat sceneFormat = MTLPixelFormatRGBA16Float;
// Composition keys (giComposeKey): bit 0 wet, 1 packed, 2 highlights, 3 materials, 4 look emitters, from 5 the format.
static const struct { const char *name; uint32_t key; } composes[] = {
	{"compose look", (uint32_t)MTLPixelFormatRGBA16Float << 5 | 16},
	{"compose look+highlights", (uint32_t)MTLPixelFormatRGBA16Float << 5 | 16 | 4},
	{"compose look+highlights+materials", (uint32_t)MTLPixelFormatRGBA16Float << 5 | 16 | 4 | 8},
	{"compose wet look", (uint32_t)MTLPixelFormatRGBA16Float << 5 | 16 | 1},
	{"rough temporal", GI_ROUGH_TEMPORAL_KEY},
	{"rough spatial", GI_ROUGH_SPATIAL_KEY},
};
enum { COMPOSES = sizeof(composes) / sizeof(*composes) };

// As mc_gipixel_prepare runs it: on a serial queue at QoS user-initiated (Metal compiles at its sender's QoS).
static GiPixel *prepared(NSString *source) {
	static char err[4096];
	__block GiPixel *s = NULL;
	dispatch_queue_t q = dispatch_queue_create("giwarm.prepare", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, getenv("GIWARM_UTILITY") ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED, 0));
	dispatch_group_t g = dispatch_group_create();
	dispatch_group_async(g, q, ^{
		@autoreleasepool {
			giPreparing = true;
			s = giPixelBuild(MTLCreateSystemDefaultDevice(), source, err, sizeof err);
			giPreparing = false;
		}
	});
	dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
	dispatch_release(g);
	dispatch_release(q);
	check(s != NULL, err);
	return s;
}

// The pipelines the game builds on the render thread the first time they are met (giFarBandPipeline, the glass blend).
static double renderThreadPipelines(GiPixel *s, bool print, uint32_t features) {
	double t0 = ms(), t;
	if (features & (GI_WARM_YOUNG_SKIP | GI_WARM_YOUNG_PRIOR)) {
		int base = (features & GI_WARM_YOUNG_CLAMP ? 2 : 0) | (features & GI_WARM_YOUNG_PRIOR ? 4 : 0);
		if (base & 4) check(giYoungTemporal(s, base) != nil, "young temporal kernel");
		if (features & GI_WARM_YOUNG_SKIP) check(giYoungTemporal(s, base | 8) && giYoungExcessSkip(s), "young skipping kernels");
	}
	if ((features & GI_WARM_GLASS) && (features & GI_WARM_MIRROR_HITS)) @autoreleasepool {
		MTLFunctionConstantValues *values = [[MTLFunctionConstantValues new] autorelease];
		bool on = true;
		[values setConstantValue:&on type:MTLDataTypeBool atIndex:120];
		id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:@"gi_glass_upsample" constantValues:values error:NULL] autorelease];
		id<MTLComputePipelineState> p = fn ? [s->device newComputePipelineStateWithFunction:fn error:NULL] : nil;
		check(p != nil, "glass upsample with hits");
		[p release];
	}
	if (print) printf("ITEM render thread: young kernels and glass upsample %.1f ms\n", ms() - t0);
	t = ms();
	if (features & GI_WARM_DISTANT) {
		s->farBandTried = false;
		[s->farBand release];
		s->farBand = nil;
		check(giFarBandPipeline(s), "distant band pipeline");
		if (print) printf("ITEM render thread: distant band (giFarBandPipeline) %.1f ms\n", ms() - t);
	}
	t = ms();
	if (features & GI_WARM_GLASS) @autoreleasepool {
		NSError *error = nil;
		id<MTLFunction> fragment = [s->rayLibrary newFunctionWithName:@"gi_glass_blend" constantValues:[[MTLFunctionConstantValues new] autorelease] error:&error];
		MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
		pd.label = @"GI traced glass blend"; // (as the game's, mcgipixel.m)
		pd.vertexFunction = s->vs;
		pd.fragmentFunction = fragment;
		pd.colorAttachments[0].pixelFormat = sceneFormat;
		id<MTLRenderPipelineState> p = fragment ? [s->device newRenderPipelineStateWithDescriptor:pd error:&error] : nil;
		check(p != nil, "glass blend pipeline");
		[p release];
		[fragment release];
	}
	if (print) printf("ITEM render thread: glass blend %.1f ms\n", ms() - t);
	t = ms();
	if (features & GI_WARM_LIGHT_CACHE) {
		id<MTLComputePipelineState> resolve = giCachePipeline(s, @"gi_cache_resolve"), sizer = giCachePipeline(s, @"gi_cache_sizes");
		check(resolve && sizer, "light cache resolve and sizing pipelines");
		[resolve release];
		[sizer release];
		if (print) printf("ITEM render thread: light cache resolve and sizing %.1f ms\n", ms() - t);
	}
	return ms() - t0;
}

static void buildRay(GiPixel *s, const RayItem *r) {
	GiRayVariant v = {0};
	v.kernel = r->kernel;
	v.flags = giRayVariantFlags(r->kernel, r->flags);
	@autoreleasepool { giRayBuildVariant(s, &v); }
	check(v.ray.pipeline != nil, r->name);
	giRayRelease(&v.ray);
}
static void buildCompose(GiPixel *s, uint32_t key, const char *name) {
	GiComposeVariant v = {0};
	v.key = key;
	@autoreleasepool { giComposeBuild(s, &v); }
	check(v.pipeline != nil, name);
	[v.pipeline release];
}

// GiWarmUp.features for each quality level's knobs (GiBudget.LEVELS) and the defaults of everything else.
static const char *levelNames[] = {"off", "performance", "balanced", "quality", "ultra"};
// Catch-up rays at 2/5/10/20% all use both schedule constants. From Balanced the cache includes bounce light.
// The warmed suffixes still force the schedule (p), the cache (c) or the cache with its bounce part (b), and s turns on
// "Fast player shadows" (GI_WARM_ACTOR_SHADE, mcopt.shade.ptgi.test.entityShade), which no level sets and is off by default.
static uint32_t levelFeatures(int level) {
	uint32_t f = GI_WARM_SINGLE | GI_WARM_PREPARED | GI_WARM_LOOK | GI_WARM_SOLAR | GI_WARM_YOUNG_CLAMP | GI_WARM_PANE;
	if (level >= 1) f |= GI_WARM_YOUNG | GI_WARM_YOUNG_SKIP;
	if (level >= 2) f |= GI_WARM_ACTORS | GI_WARM_ENTITY_LIGHTS | GI_WARM_WATER | GI_WARM_GLASS | GI_WARM_PLAYER | GI_WARM_HIGHLIGHTS |
	                     GI_WARM_MIRROR_MOBS | GI_WARM_MIRROR_HITS | GI_WARM_LIGHT_CACHE | GI_WARM_LIGHT_CACHE_BOUNCE |
	                     GI_WARM_PLAYER_FEET; // ("Your body" from Balanced; playerFeet on by default)
	if (level >= 3) f |= GI_WARM_ROUGH | GI_WARM_PAIRED | GI_WARM_MATERIALS | GI_WARM_MIRRORS | GI_WARM_CLOUD_SUN | GI_WARM_RESERVOIRS | GI_WARM_MANY;
	if (level >= 4) f |= GI_WARM_DISTANT;
	return f;
}

// What a frame with traced entities asks for beyond the census's records, as giPixelTrace sets it, independent of the
// census: with the entity history an entity's shadow from placed lamps (GI_RAY_ACTOR_SHADE, mcopt.shade.ptgi.test.entityShade)
// and, in first person with the player's model in the trace, the ground under its feet (GI_RAY_PLAYER_FEET, test.playerFeet,
// also the reuse passes'), asked for with every deferred constant these settings turn on (giRayVariant). From each census
// record with models and all of those constants, the first-person and the third-person frame's record where it differs; none
// with both switches off (entityShade is off by default: warmed=Ls turns it on). warmed= builds them after the warm-up: each must come from the cache.
static int entityFrameRecords(uint32_t features, const uint64_t *census, int n, uint64_t *out) {
	const GiRayFlags deferred = GI_RAY_SECOND_PAIR | GI_RAY_MANY_LIGHTS | GI_RAY_LOOK_CLOUD_SUN | GI_RAY_LEAF_LIGHT | GI_RAY_LIGHT_CACHE |
	                            GI_RAY_LIGHT_CACHE_BOUNCE;
	GiRayFlags on = (features & GI_WARM_PAIRED ? GI_RAY_SECOND_PAIR : 0) | (features & GI_WARM_MANY ? GI_RAY_MANY_LIGHTS : 0) |
	                (features & GI_WARM_CLOUD_SUN ? GI_RAY_LOOK_CLOUD_SUN : 0) | (features & GI_WARM_LEAF ? GI_RAY_LEAF_LIGHT : 0) |
	                (features & GI_WARM_LIGHT_CACHE ? GI_RAY_LIGHT_CACHE : 0) |
	                ((features & GI_WARM_LIGHT_CACHE) && (features & GI_WARM_LIGHT_CACHE_BOUNCE) ? GI_RAY_LIGHT_CACHE_BOUNCE : 0);
	GiRayFlags shade = features & GI_WARM_ACTOR_SHADE ? GI_RAY_ACTOR_SHADE : 0, feet = features & GI_WARM_PLAYER_FEET ? GI_RAY_PLAYER_FEET : 0;
	int m = 0;
	for (int i = 0; i < n; i++) {
		if (census[2 * i] == GI_WARM_COMPOSE) continue;
		GiRayKernel kernel = (GiRayKernel)census[2 * i];
		GiRayFlags f = census[2 * i + 1];
		if (!(f & GI_RAY_ACTORS) || (kernel != GI_DIFFUSE_KERNEL && kernel != GI_RESERVOIR_KERNEL && kernel != GI_RESERVOIR_HISTORY_KERNEL) ||
		    (f & deferred) != (giRayVariantFlags(kernel, on) & deferred))
			continue;
		const GiRayFlags views[2] = {shade | feet, shade};
		for (int v = 0; v < 2; v++) {
			GiRayFlags x = giRayVariantFlags(kernel, f | views[v]);
			bool known = x == f;
			for (int j = 0; j < m && !known; j++) known = out[2 * j] == (uint64_t)kernel && out[2 * j + 1] == x;
			if (!known && m < GI_WARM_MAX) {
				out[2 * m] = kernel;
				out[2 * m + 1] = x;
				m++;
			}
		}
	}
	return m;
}

int main(int argc, char **argv) {
	@autoreleasepool {
		check(argc > 1, "usage: giwarm SHADER_DIR [steps]");
		id<MTLDevice> device = MTLCreateSystemDefaultDevice();
		check(device && mcGiDeviceSupported(device), "a GPU with hardware ray tracing (M3 or newer)");
		NSString *source = fixtureShaders([NSString stringWithUTF8String:argv[1]]);
		printf("Device %s, identity %s, compiler tasks %lu, source %lu bytes\n", device.name.UTF8String,
		       NSBundle.mainBundle.bundleIdentifier.UTF8String ?: "(none)", (unsigned long)device.maximumConcurrentCompilationTaskCount,
		       (unsigned long)source.length);
		GiPixel *s = NULL;
		const char *probeQos = NULL;
		for (int a = 2; a < argc; a++) {
			const char *step = argv[a];
			if (!strcmp(step, "probe=idle")) {
				probeStart();
				usleep(3000000);
				probeStop("idle, no compile");
				continue;
			}
			if (!strncmp(step, "probe=", 6)) {
				probeQos = step + 6;
				continue;
			}
			if (probeQos) probeStart();
			double t0 = ms();
			if (!strcmp(step, "library")) {
				MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
				o.languageVersion = MTLLanguageVersion3_0;
				NSError *e = nil;
				id<MTLLibrary> lib = [device newLibraryWithSource:source options:o error:&e];
				check(lib != nil, e.localizedDescription.UTF8String ?: "library");
				printf("STEP library %.0f ms\n", ms() - t0);
				[lib release];
			} else if (!strcmp(step, "prepare")) {
				if (s) mc_gipixel_free(s);
				s = prepared(source);
				int n = 0;
				for (GiRayVariant *v = s->variants; v; v = v->next) n++;
				printf("STEP prepare %.0f ms (library, %d ray pipelines, filter, distant trace, small kernels)\n", ms() - t0, n);
			} else if (!strcmp(step, "variants")) {
				check(s != NULL, "variants needs prepare first");
				for (int i = 0; i < RAYS; i++) {
					double t = ms();
					buildRay(s, &rays[i]);
					printf("ITEM ray %s %.1f ms\n", rays[i].name, ms() - t);
				}
				for (int i = 0; i < COMPOSES; i++) {
					double t = ms();
					buildCompose(s, composes[i].key, composes[i].name);
					printf("ITEM %s %.1f ms\n", composes[i].name, ms() - t);
				}
				renderThreadPipelines(s, true, GI_WARM_DISTANT | GI_WARM_GLASS);
				printf("STEP variants %.0f ms one after another\n", ms() - t0);
			} else if (!strcmp(step, "parallel")) {
				check(s != NULL, "parallel needs prepare first");
				dispatch_group_t g = dispatch_group_create();
				dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
				for (int i = 0; i < RAYS; i++) dispatch_group_async(g, q, ^{ buildRay(s, &rays[i]); });
				for (int i = 0; i < COMPOSES; i++) dispatch_group_async(g, q, ^{ buildCompose(s, composes[i].key, composes[i].name); });
				dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
				dispatch_release(g);
				printf("STEP parallel %.0f ms for %d pipelines at once (utility)\n", ms() - t0, RAYS + COMPOSES);
			} else if (!strncmp(step, "archive=", 8)) {
				int r = mc_gipixel_archive_open(step + 8, "giwarm");
				printf("STEP archive %s (%d) %.0f ms\n", r == 1 ? "read from disk" : r == 2 ? "started empty" : "unavailable", r, ms() - t0);
				check(r != 0, "binary archive opened");
			} else if (!strcmp(step, "save") || !strcmp(step, "save=grow")) {
				struct stat st = {0};
				stat(giArchiveFile.fileSystemRepresentation, &st);
				long long before = st.st_size;
				int counted = atomic_load(&giArchiveAdded), added = mc_gipixel_archive_save();
				st.st_size = 0;
				stat(giArchiveFile.fileSystemRepresentation, &st);
				printf("STEP save: %d of %d pipelines added, file %.1f MB (was %.1f MB), %.0f ms\n", added, counted, st.st_size / 1048576.0, before / 1048576.0, ms() - t0);
				double anew[4];
				if (mc_gipixel_archive_anew(anew))
					printf("STEP save: written anew from %.1f MB to %.1f MB, kept the %d pipelines this session used, %.1f s\n", anew[0], anew[1], (int)anew[2], anew[3]);
				check(added >= 0, "binary archive written");
				check(!counted || added > 0, "the pipelines added since the last save are written");
				if (step[4]) check(st.st_size > before, "the file grew");
			} else if (!strncmp(step, "extra=", 6) || !strncmp(step, "resave=", 7)) {
				// the first N pipelines of ultra's census (a session at another level), with resave= the archive written after each
				check(s != NULL, "extra= and resave= need build= first");
				bool resave = step[0] == 'r';
				uint64_t out[2 * GI_WARM_MAX];
				int n = mc_gipixel_warm_census(levelFeatures(4), MTLPixelFormatRGBA16Float, out), want = atoi(strchr(step, '=') + 1), written = 0, failed = 0;
				int misses = atomic_load(&giArchiveAdded);
				// (extra=: the first N ray and the first N composition pipelines; resave=: the first N of the list)
				for (int i = 0, rays = 0, composes = 0; i < n && (resave ? i < want : rays < want || composes < want); i++) {
					bool compose = out[2 * i] == GI_WARM_COMPOSE;
					if (!resave && (compose ? composes++ : rays++) >= want) continue;
					if (compose) buildCompose(s, (uint32_t)out[2 * i + 1], "census composition");
					else buildRay(s, &(RayItem){"census ray variant", (GiRayKernel)out[2 * i], out[2 * i + 1]});
					if (!resave) continue;
					int r = mc_gipixel_archive_save();
					written += r > 0;
					failed += r < 0;
				}
				if (resave) printf("STEP resave: %d of %d pipelines, %d writes, %d failed, %.0f ms\n", want < n ? want : n, n, written, failed, ms() - t0);
				else printf("STEP extra: %d ray and %d composition pipelines of ultra's %d, %d not in the archive, %.0f ms\n", want, want, n, atomic_load(&giArchiveAdded) - misses, ms() - t0);
				check(!failed, "every write of the archive succeeded");
			} else if (!strcmp(step, "hits")) {
				int misses = atomic_load(&giArchiveAdded);
				printf("STEP hits: %d pipelines built since the archive was opened were not in it\n", misses);
				check(misses == 0, "every pipeline came from the archive");
			} else if (!strcmp(step, "fileok")) {
				MTLBinaryArchiveDescriptor *d = [[MTLBinaryArchiveDescriptor new] autorelease];
				d.url = [NSURL fileURLWithPath:giArchiveFile];
				NSError *error = nil;
				id<MTLBinaryArchive> a = [device newBinaryArchiveWithDescriptor:d error:&error];
				struct stat st = {0};
				stat(giArchiveFile.fileSystemRepresentation, &st);
				printf("STEP fileok: file %.1f MB %s\n", st.st_size / 1048576.0, a ? "reads back" : error.localizedDescription.UTF8String ?: "unreadable");
				check(a != nil && st.st_size > 0, "the archive's file reads back");
				[a release];
			} else if (!strcmp(step, "farrange")) {
				// the world's distant range guides (mc_gipixel_far_range) through a warm-up probe's own tracer and its end
				GiPixel *game = prepared(source);
				mc_gipixel_far_range(game, 1);
				mc_gipixel_warm_reset();
				check(mc_gipixel_warm(NULL, source.UTF8String, levelFeatures(1), MTLPixelFormatRGBA16Float) == 1, "warm-up started");
				double st[6];
				do {
					usleep(20000);
					mc_gipixel_warm_status(st);
				} while (st[0] == 1);
				int after = mc_gipixel_far_range_guides();
				printf("STEP farrange: the warm-up ended (state %d) in %.0f ms; the world's distant range guides %s after it\n", (int)st[0], ms() - t0, after ? "on" : "OFF");
				check(after == 1, "a warm-up's end leaves the world's distant range guides on");
				mc_gipixel_free(game);
				check(mc_gipixel_far_range_guides() == 0, "freeing the world's tracer turns its guides off");
				printf("FARRANGE ok: on through the warm-up's end, off with the world's tracer\n");
			} else if (!strncmp(step, "cancelmid", 9)) {
				// a warm-up stopped while its pipelines compile (not gated, as cancel): ends as stopped, soon, and runs again whole
				int level = step[9] == '=' ? atoi(step + 10) : 2;
				double st[6];
				mc_gipixel_warm_reset();
				check(mc_gipixel_warm(NULL, source.UTF8String, levelFeatures(level), MTLPixelFormatRGBA16Float) == 1, "warm-up started");
				do {
					usleep(10000);
					mc_gipixel_warm_status(st);
				} while (st[0] == 1 && st[4] + st[5] < 3);
				check(st[0] == 1, "the warm-up still runs when it is stopped");
				double asked = ms();
				mc_gipixel_warm_cancel();
				do {
					usleep(10000);
					mc_gipixel_warm_status(st);
				} while (st[0] == 1 && ms() - asked < 20000);
				double took = ms() - asked;
				printf("STEP cancelmid (%s): stopped at %d of %d, ended (state %d) %.0f ms after the cancel\n", levelNames[level], (int)(st[4] + st[5]), (int)st[3], (int)st[0], took);
				check(st[0] == 4, "a stopped warm-up ends as stopped, not done or failed");
				// (the compiles already in Metal's hands finish first: 2.3 and 4.3 s measured cold; the whole list takes 30 s or more)
				check(took < 10000, "a stopped warm-up ends within 10 s");
				check(st[4] + st[5] < st[3], "a stopped warm-up leaves the rest of its list");
				double again = ms();
				mc_gipixel_warm_reset();
				check(mc_gipixel_warm(NULL, source.UTF8String, levelFeatures(level), MTLPixelFormatRGBA16Float) == 1, "the warm-up starts again");
				do {
					usleep(20000);
					mc_gipixel_warm_status(st);
				} while (st[0] == 1);
				printf("CANCELMID ok: started again, it ran to its end (state %d) in %.0f ms: %d of %d, %d failed\n", (int)st[0], ms() - again, (int)st[4], (int)st[3], (int)st[5]);
				check(st[0] == 2 && st[4] == st[3] && st[5] == 0, "the warm-up started again builds everything");
			} else if (!strncmp(step, "build=", 6)) {
				// a first world at level L without a warm-up: the preparation, then every census pipeline, one after another
				uint64_t out[2 * GI_WARM_MAX];
				int n = mc_gipixel_warm_census(levelFeatures(atoi(step + 6)), MTLPixelFormatRGBA16Float, out);
				if (s) mc_gipixel_free(s);
				s = prepared(source);
				double prepMs = ms() - t0, worst = 0;
				for (int i = 0; i < n; i++) {
					double t = ms();
					if (out[2 * i] == GI_WARM_COMPOSE) buildCompose(s, (uint32_t)out[2 * i + 1], "census composition");
					else buildRay(s, &(RayItem){"census ray variant", (GiRayKernel)out[2 * i], out[2 * i + 1]});
					if (ms() - t > worst) worst = ms() - t;
				}
				printf("STEP build (%s): preparation %.0f ms, then %d pipelines %.0f ms (worst %.0f ms)\n", levelNames[atoi(step + 6)], prepMs, n, ms() - t0 - prepMs, worst);
			} else if (!strcmp(step, "cancel")) {
				// A gated lane must finish without waiting for the urgent work to end.
				uint32_t f = levelFeatures(2);
				mc_gipixel_urgent_hold(1);
				check(mc_gipixel_warm(NULL, source.UTF8String, f, sceneFormat) == 1, "warm-up started");
				check(mc_gipixel_warm(NULL, NULL, f, sceneFormat) == 0, "invalid request rejected");
				double st[6];
				do {
					usleep(20000);
					mc_gipixel_warm_status(st);
				} while (st[0] == 1 && !st[1] && ms() - t0 < 60000);
				check(st[0] == 1 && st[1] > 0 && st[2] == 0, "warm-up prepared and gated");
				mc_gipixel_warm_cancel();
				mc_gipixel_warm_cancel();
				double stop = ms();
				do {
					usleep(20000);
					mc_gipixel_warm_status(st);
				} while (st[0] == 1 && ms() - stop < 5000);
				mc_gipixel_urgent_hold(0);
				check(st[0] == 4 && st[2] >= st[1] && !st[4] && !st[5], "cancelled after cleanup without starting a record");
				mc_gipixel_warm_reset();
				mc_gipixel_warm_status(st);
				check(st[0] == 0, "cancelled warm-up can be reset");
				printf("STEP cancel ok: gated lanes drained in %.0f ms\n", ms() - stop);
			} else if (!strcmp(step, "census")) {
				// how many pipelines each quality level's settings can ask for beyond the preparation (GiWarmUp.features)
				uint64_t out[2 * GI_WARM_MAX];
				// (and how many of them the default-on playerFeet adds, and how many "Fast player shadows" would add: entityShade,
				// off by default and in no level)
				for (int l = 1; l <= 4; l++) {
					for (int off = 0; off <= 1; off++) {
						uint32_t features = levelFeatures(l);
						if (off) features &= ~(GI_WARM_YOUNG | GI_WARM_YOUNG_SKIP);
						int without = mc_gipixel_warm_census(features & ~GI_WARM_PLAYER_FEET, MTLPixelFormatRGBA16Float, out);
						// (GiWarmUp.features sets it only with traced entities, as the game traces it)
						int shaded = mc_gipixel_warm_census(features | (features & GI_WARM_ACTORS ? GI_WARM_ACTOR_SHADE : 0), MTLPixelFormatRGBA16Float, out);
						check(shaded < GI_WARM_MAX, "a level's census with Fast player shadows fits the warm-up's list");
						int n = mc_gipixel_warm_census(features, MTLPixelFormatRGBA16Float, out), rays = 0;
						check(n < GI_WARM_MAX, "a level's census fits the warm-up's list");
						for (int i = 0; i < n; i++) rays += out[2 * i] != GI_WARM_COMPOSE;
						printf("CENSUS %s%s: %d later pipelines (%d ray, %d composition; %d for the feet switch; %d more with Fast player shadows)\n",
						       levelNames[l], off ? " (catch-up off)" : "", n, rays, n - rays, n - without, shaded - n);
					}
				}
				// the title screen's warm-up lists every level's (and its own the other way, launch=): all of them fit its list
				static uint64_t all[2 * GI_WARM_MAX];
				int total = 0;
				for (int l = 1; l <= 4; l++)
					for (int off = 0; off <= 1; off++) {
						int n = mc_gipixel_warm_census(levelFeatures(l) ^ (off ? GI_WARM_YOUNG | GI_WARM_YOUNG_SKIP : 0), MTLPixelFormatRGBA16Float, out);
						for (int i = 0; i < n; i++) total = giWarmAdd(all, total, (uint32_t)out[2 * i], (GiRayFlags)out[2 * i + 1]);
					}
				check(total < GI_WARM_MAX, "every level's census fits the title screen's warm-up list");
				printf("CENSUS every level, catch-up either way: %d distinct pipelines (the warm-up's list holds %d)\n", total, GI_WARM_MAX);
			} else if (!strncmp(step, "launch=", 7)) {
				// "launch=L": the title screen's warm-up as the game starts it: every level and the A/B keys' other states (the light
				// cache, shared bounces, the young clamp) behind level L's, at the high QoS (GIWARM_LOW=1: the low one)
				int at = atoi(step + 7);
				uint32_t f = levelFeatures(at), sets[8];
				int k = 0;
				sets[k++] = f ^ (GI_WARM_YOUNG | GI_WARM_YOUNG_SKIP);
				for (int l = 4; l >= 1; l--) if (l != at) sets[k++] = levelFeatures(l);
				sets[k++] = f ^ (GI_WARM_LIGHT_CACHE | GI_WARM_LIGHT_CACHE_BOUNCE);
				sets[k++] = f ^ GI_WARM_RESERVOIRS;
				sets[k++] = f ^ GI_WARM_YOUNG_CLAMP;
				mc_gipixel_warm_also(sets, k);
				mc_gipixel_warm_qos(getenv("GIWARM_LOW") ? 0 : 1);
				check(mc_gipixel_warm(NULL, source.UTF8String, f, MTLPixelFormatRGBA16Float) == 1, "warm-up started");
				double st[6];
				do {
					usleep(20000);
					mc_gipixel_warm_status(st);
				} while (st[0] == 1);
				mc_gipixel_warm_also(NULL, 0);
				printf("STEP launch warm-up (%s first, everything, %s QoS): %.0f ms, preparation %.0f ms, %d of %d pipelines, %d failed\n", levelNames[at],
				       getenv("GIWARM_LOW") ? "utility" : "user-initiated", ms() - t0, st[1], (int)st[4], (int)st[3], (int)st[5]);
				check(st[5] == 0, "every pipeline built");
			} else if (!strncmp(step, "urgent=", 7)) {
				// the priority inversion of 11 December 2026: a frame's urgent builds queued behind a raised warm-up in Metal's compiler
				int at = atoi(step + 7);
				bool warmUtility = getenv("GIWARM_WARM_QOS") && !strcmp(getenv("GIWARM_WARM_QOS"), "utility");
				bool frameUtility = getenv("GIWARM_FRAME_QOS") && !strcmp(getenv("GIWARM_FRAME_QOS"), "utility");
				bool warm = !getenv("GIWARM_NOWARM");
				if (!s) s = prepared(source);
				if (warm) {
					uint32_t f = levelFeatures(at), sets[8];
					int k = 0;
					sets[k++] = f ^ (GI_WARM_YOUNG | GI_WARM_YOUNG_SKIP);
					for (int l = 4; l >= 1; l--) if (l != at) sets[k++] = levelFeatures(l);
					sets[k++] = f ^ (GI_WARM_LIGHT_CACHE | GI_WARM_LIGHT_CACHE_BOUNCE);
					sets[k++] = f ^ GI_WARM_RESERVOIRS;
					sets[k++] = f ^ GI_WARM_YOUNG_CLAMP;
					mc_gipixel_warm_also(sets, k);
					mc_gipixel_warm_qos(warmUtility ? 0 : 1);
					check(mc_gipixel_warm(NULL, source.UTF8String, f, MTLPixelFormatRGBA16Float) == 1, "warm-up started");
					usleep(1000000);
				}
				static const GiRayFlags extra[6] = {0, GI_RAY_ACTORS, GI_RAY_APERTURES, GI_RAY_ACTORS | GI_RAY_APERTURES, GI_RAY_SINGLE_PATH,
				                                    GI_RAY_SINGLE_PATH | GI_RAY_PREPARED_RECEIVER};
				static double readyAt[6];
				double st0[6];
				mc_gipixel_warm_status(st0);
				double asked = ms();
				dispatch_group_t g = dispatch_group_create();
				for (int i = 0; i < 6; i++)
					dispatch_group_async(g, dispatch_get_global_queue(frameUtility ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED, 0), ^{
						buildRay(s, &(RayItem){"frame pipeline", GI_DIFFUSE_KERNEL, GI_RAY_DIMENSIONS | extra[i]});
						readyAt[i] = ms() - asked;
					});
				dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
				dispatch_release(g);
				double st[6], first = 1e9, last = 0;
				mc_gipixel_warm_status(st);
				for (int i = 0; i < 6; i++) {
					if (readyAt[i] < first) first = readyAt[i];
					if (readyAt[i] > last) last = readyAt[i];
				}
				printf("STEP urgent: warm-up %s, frame builds at %s: 6 pipelines ready after %.0f to %.0f ms (warm-up built %d meanwhile)\n",
				       warm ? (warmUtility ? "at utility" : "at user-initiated") : "none", frameUtility ? "utility" : "user-initiated", first, last,
				       warm ? (int)(st[4] - st0[4]) : 0);
			} else if (!strncmp(step, "twice", 5)) {
				// "twice[=D]": whether a pipeline asked for while the same one is compiling elsewhere (the warm-up's throwaway tracer,
				// then a frame's urgent build) is compiled a second time: A starts a cold ray pipeline, B the same one D ms later (default
				// 300) in a second tracer; then C alone, a pipeline of the same weight never built, for the time of one compile.
				int delay = step[5] == '=' ? atoi(step + 6) : 300;
				if (!s) s = prepared(source);
				GiPixel *other = prepared(source); // (from the cache: the first one compiled it)
				__block double aEnd = 0, bEnd = 0;
				double t = ms();
				dispatch_group_t g = dispatch_group_create();
				dispatch_group_async(g, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
					buildRay(s, &(RayItem){"twice A", GI_DIFFUSE_KERNEL, GI_RAY_DIMENSIONS | GI_RAY_ACTORS | GI_RAY_LEAF_LIGHT});
					aEnd = ms();
				});
				usleep((useconds_t) delay * 1000);
				double bStart = ms();
				dispatch_group_async(g, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
					buildRay(other, &(RayItem){"twice B", GI_DIFFUSE_KERNEL, GI_RAY_DIMENSIONS | GI_RAY_ACTORS | GI_RAY_LEAF_LIGHT});
					bEnd = ms();
				});
				dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
				dispatch_release(g);
				double c = ms();
				buildRay(other, &(RayItem){"twice C", GI_DIFFUSE_KERNEL, GI_RAY_DIMENSIONS | GI_RAY_ACTORS | GI_RAY_LIGHT_MEMORY});
				c = ms() - c;
				double d = ms();
				buildRay(other, &(RayItem){"twice D", GI_DIFFUSE_KERNEL, GI_RAY_DIMENSIONS | GI_RAY_ACTORS | GI_RAY_LEAF_LIGHT});
				d = ms() - d;
				printf("STEP twice: A (utility) took %.0f ms; B (user-initiated, the same pipeline asked %d ms later in another tracer) took %.0f ms and ended %+.0f ms after A; "
				       "a cold one alone %.0f ms, the same again warm %.1f ms\n", aEnd - t, delay, bEnd - bStart, bEnd - aEnd, c, d);
				mc_gipixel_free(other);
			} else if (!strncmp(step, "join=", 5)) {
				// "join=L[,N]": a cold first world as the game starts it (12 December 2026). The title screen's warm-up (level L first,
				// then the young paths the other way and the other levels, nearest first, as GiWarmUp lists them) at user-initiated;
				// N ms later (default 3000) a world: the warm-up drops to utility, the tracer's preparation is asked for on the shared
				// queue (mc_gipixel_prepare, behind the warm-up's own), and once it is ready a first frame's set (level L's census
				// for one scene: models, a window, glass or water, no held light) is asked for through the game's urgent path at once.
				// Prints when the preparation and the set were ready. GIWARM_GATE=0: the warm-up as before the needed-now gate (every
				// compile slot, no pause); GIWARM_RESERVE=R: slots left free (default 4); GIWARM_RIVAL=K: K threads at user-initiated
				// compile other ray pipelines from the join on, as the author's terrain prewarm does in game (none by default).
				int at = atoi(step + 5), wait = strchr(step, ',') ? atoi(strchr(step, ',') + 1) : 3000;
				mc_gipixel_warm_gate(!getenv("GIWARM_GATE") || atoi(getenv("GIWARM_GATE")) != 0);
				giPrepSerial = getenv("GIWARM_PREP_SERIAL") ? atoi(getenv("GIWARM_PREP_SERIAL")) : 0;
				giFlightOff = getenv("GIWARM_FLIGHT") && atoi(getenv("GIWARM_FLIGHT")) == 0;
				mc_gipixel_prepare_urgent(getenv("GIWARM_PREP_UI") && atoi(getenv("GIWARM_PREP_UI")) != 0);
				int stages = getenv("GIWARM_STAGES") ? atoi(getenv("GIWARM_STAGES")) : 1;
				if (stages < 1) stages = 1;
				int frameSet = getenv("GIWARM_FRAMESET") ? atoi(getenv("GIWARM_FRAMESET")) : 0; // (2: the take set below as last session's)
				if (frameSet) mc_gipixel_frame_features(levelFeatures(at), MTLPixelFormatRGBA16Float);
				if (getenv("GIWARM_RESERVE")) atomic_store(&giWarmReserve, atoi(getenv("GIWARM_RESERVE")));
				uint32_t f = levelFeatures(at), sets[8];
				int k = 0;
				sets[k++] = f ^ (GI_WARM_YOUNG | GI_WARM_YOUNG_SKIP);
				for (int d = 1; d <= 4; d++)
					for (int side = 0; side < 2; side++) {
						int l = side ? at - d : at + d;
						if (l >= 1 && l <= 4) sets[k++] = levelFeatures(l);
					}
				mc_gipixel_warm_also(sets, k);
				// (N < 0: no title screen, as the game's automatic join: the warm-up starts behind the world's preparation)
				if (wait >= 0) {
					mc_gipixel_warm_qos(1);
					check(mc_gipixel_warm(NULL, source.UTF8String, f, MTLPixelFormatRGBA16Float) == 1, "warm-up started");
				}
				if (wait > 0) usleep((useconds_t) wait * 1000);
				double join = ms(), st[6];
				mc_gipixel_warm_qos(0);
				mc_gipixel_warm_status(st);
				int builtAtJoin = (int)st[4];
				__block volatile bool rivalOn = true;
				__block atomic_int rivalNext = 0, rivalBuilt = 0;
				int rivals = getenv("GIWARM_RIVAL") ? atoi(getenv("GIWARM_RIVAL")) : 0;
				GiPixel *rival = rivals ? prepared(source) : NULL; // (after the warm-up's preparation: from the cache)
				dispatch_group_t rg = dispatch_group_create();
				for (int r = 0; r < rivals; r++)
					dispatch_group_async(rg, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
						static const GiRayFlags bits[6] = {GI_RAY_LIGHT_MEMORY, GI_RAY_BOUNCE_REUSE, GI_RAY_LEAF_LIGHT, GI_RAY_REFRACT_LIGHT, GI_RAY_LIVE_SOLAR, GI_RAY_SECOND_PAIR};
						int i;
						while (rivalOn && (i = atomic_fetch_add(&rivalNext, 1)) < 64) {
							GiRayFlags fl = GI_RAY_DIMENSIONS | GI_RAY_ACTORS;
							for (int b = 0; b < 6; b++) if (i >> b & 1) fl |= bits[b];
							buildRay(rival, &(RayItem){"rival pipeline", GI_DIFFUSE_KERNEL, fl});
							atomic_fetch_add(&rivalBuilt, 1);
						}
					});
				// the first frame's set: one scene of level L's census
				uint64_t out[2 * GI_WARM_MAX];
				int n = mc_gipixel_warm_census(f, MTLPixelFormatRGBA16Float, out), want = 0, sawWater = 0, sawGlass = 0, sawLight = 0;
				const GiRayFlags scene = GI_RAY_ACTORS | GI_RAY_ENTITY_LIGHTS | GI_RAY_DISTANT | GI_RAY_APERTURES | GI_RAY_NO_ABSORBERS;
				uint64_t take[2 * GI_WARM_MAX];
				for (int i = 0; i < n; i++) {
					uint32_t kernel = (uint32_t) out[2 * i];
					uint64_t fl = out[2 * i + 1];
					bool keep;
					if (kernel == GI_WARM_COMPOSE) keep = (fl & (GI_ROUGH_SPATIAL_KEY | GI_ROUGH_TEMPORAL_KEY | GI_ROUGH_COMPOSE_KEY)) ||
						(((fl >> 1) & 1) == ((f & GI_WARM_PREPARED) != 0) && ((fl >> 2) & 1) == ((f & GI_WARM_HIGHLIGHTS) != 0));
					else if (kernel == GI_DIFFUSE_KERNEL || kernel == GI_RESERVOIR_KERNEL || kernel == GI_RESERVOIR_HISTORY_KERNEL || kernel == GI_SOLAR_KERNEL || kernel == GI_MIRROR_KERNEL)
						keep = (fl & scene) == (GI_RAY_ACTORS | GI_RAY_APERTURES) && !(fl & (GI_RAY_YOUNG_PATHS | GI_RAY_YOUNG_SKIP));
					else if (kernel == GI_WATER_KERNEL) keep = !sawWater++;
					else if (kernel == GI_GLASS_KERNEL) keep = !sawGlass++;
					else if (kernel == GI_TRANSLUCENT_KERNEL) keep = !sawLight++;
					else keep = true;
					if (keep) {
						take[2 * want] = kernel;
						take[2 * want + 1] = fl;
						want++;
					}
				}
				if (frameSet == 2) mc_gipixel_remembered_import(take, want);
				giRaySync = 0; // (the game's path from here: the preparation starts the first frame's set, each later build goes to an
				               // urgent worker and the frame polls)
				Ctx ctx = {0};
				ctx.device = device;
				McGiPreparation *job = mc_gipixel_prepare(&ctx, source.UTF8String);
				check(job != nil, "preparation started");
				if (wait < 0) check(mc_gipixel_warm(&ctx, source.UTF8String, f, MTLPixelFormatRGBA16Float) == 1, "warm-up started");
				while (!mc_gipixel_prepared(job)) usleep(2000);
				char err[4096];
				GiPixel *game = (GiPixel *) mc_gipixel_take(job, err, sizeof err);
				mc_gipixel_end_prepare(job);
				check((intptr_t) game > 0, err);
				double prepReady = ms() - join, u[12];
				mc_gipixel_urgent_status(u);
				double prepQueued = u[7] - u[8]; // (asked minus started, both "ms ago")
				// (GIWARM_ASK_AFTER=MS: the frame asks that long after the preparation, as the terrain gate holds it in game)
				if (getenv("GIWARM_ASK_AFTER")) usleep((useconds_t) atoi(getenv("GIWARM_ASK_AFTER")) * 1000);
				// (GIWARM_STAGES=K: asked in K parts, each once the part before is ready, as frames find what they need)
				double asked = ms();
				for (int stage = 1; stage <= stages; stage++) {
					int upto = want * stage / stages, ready;
					do {
						ready = 0;
						for (int i = 0; i < upto; i++) {
							bool pending = false;
							if (take[2 * i] == GI_WARM_COMPOSE) ready += giComposeRecord(game, (uint32_t) take[2 * i + 1], &pending) != NULL || !pending;
							else ready += giRayAsyncUrgent(game, (GiRayKernel) take[2 * i], take[2 * i + 1], &pending) != NULL || !pending;
						}
						if (ready < upto) usleep(16000); // (a frame)
					} while (ready < upto);
				}
				double setReady = ms() - asked, steps[8];
				mc_gipixel_prepare_steps(steps);
				printf("PREP library %.0f, functions %.0f, small %.0f, set started %.0f, prewarm %.0f, waited for the rest %.0f, the rest's own %.0f, whole %.0f ms (%s)\n",
				       steps[0], steps[1], steps[2], steps[3], steps[4], steps[5], steps[6], steps[7], giPrepSerial ? "one after another" : "side by side");
				rivalOn = false;
				dispatch_group_wait(rg, DISPATCH_TIME_FOREVER);
				dispatch_release(rg);
				mc_gipixel_warm_status(st);
				mc_gipixel_urgent_status(u);
				printf("STEP join (%s, gate %s, reserve %d, rivals %d, stages %d, frame set %s, flight %s, prep %s%s, title %d ms): joined %d; preparation ready %.0f ms after the join (queued %.0f ms), the frame's %d pipelines %.0f ms after asked, "
				       "traced at %.0f ms; warm-up built %d at the join, %d of %d now; rivals built %d\n",
				       levelNames[at], atomic_load(&giWarmGate) ? "on" : "off", atomic_load(&giWarmReserve), rivals, stages, atomic_load(&giFrameKnown) ? "on" : "off",
				       giFlightOff ? "off" : "on", atomic_load(&giPrepareUrgent) ? "user-initiated" : "utility", giPrepSerial ? " serial" : "", wait, (int) u[11], prepReady, prepQueued, want, setReady,
				       prepReady + setReady, builtAtJoin, (int)st[4], (int)st[3], atomic_load(&rivalBuilt));
				giRaySync = GI_RAY_SYNC;
				mc_gipixel_free(game);
				if (rival) mc_gipixel_free(rival);
			} else if (!strncmp(step, "switch=", 7)) {
				// "switch=A,B": the warm-up at level A as the game starts it (with the other levels behind, mc_gipixel_warm_also),
				// then a switch to level B: every pipeline B's census lists must come from the cache (each under WARM_MS)
				int from = atoi(step + 7), to = strchr(step, ',') ? atoi(strchr(step, ',') + 1) : 4;
				uint32_t others[4];
				int k = 0;
				for (int l = 4; l >= 1; l--) if (l != from) others[k++] = levelFeatures(l);
				mc_gipixel_warm_also(others, k);
				check(mc_gipixel_warm(NULL, source.UTF8String, levelFeatures(from), MTLPixelFormatRGBA16Float) == 1, "warm-up started");
				double st[6];
				do {
					usleep(20000);
					mc_gipixel_warm_status(st);
				} while (st[0] == 1);
				mc_gipixel_warm_also(NULL, 0);
				printf("STEP warm-up at %s with the other levels behind: %.0f ms, %d pipelines, %d failed\n", levelNames[from], ms() - t0, (int)st[4], (int)st[5]);
				double limit = getenv("WARM_MS") ? atof(getenv("WARM_MS")) : 30, t = ms(), worst = 0;
				GiPixel *fresh = prepared(source);
				uint64_t out[2 * GI_WARM_MAX];
				int n = mc_gipixel_warm_census(levelFeatures(to), MTLPixelFormatRGBA16Float, out);
				for (int i = 0; i < n; i++) {
					double one = ms();
					if (out[2 * i] == GI_WARM_COMPOSE) buildCompose(fresh, (uint32_t)out[2 * i + 1], "census composition");
					else buildRay(fresh, &(RayItem){"census ray variant", (GiRayKernel)out[2 * i], (GiRayFlags)out[2 * i + 1]});
					one = ms() - one;
					if (one > worst) worst = one;
					check(one < limit, "a pipeline of the level switched to comes from the cache");
				}
				double rt = renderThreadPipelines(fresh, false, levelFeatures(to));
				check(rt < limit, "the render-thread pipelines of the level switched to come from the cache");
				mc_gipixel_free(fresh);
				// (a held change probes the new switches once their predicted pipelines are built: with all of them cached, the probe
				// finds none missing, so no frame is drawn without path tracing; asserted per pipeline above)
				printf("SWITCH ok %s -> %s: the new level's %d pipelines ready in %.0f ms (worst %.1f ms), none compiled: 0 frames without path tracing\n",
				       levelNames[from], levelNames[to], n, ms() - t, worst);
			} else if (!strncmp(step, "warmed", 6)) {
				// "warmed" or "warmed=LEVEL": the warm-up as the game runs it (mc_gipixel_warm, from the title screen: no context),
				// then a first world's preparation, every census record and the render-thread pipelines must come from the cache
				int level = step[6] == '=' ? atoi(step + 7) : 4;
				uint32_t features = levelFeatures(level) | (step[6] == '=' && strchr(step + 7, 'p') ? GI_WARM_YOUNG | GI_WARM_YOUNG_SKIP : 0) |
				                    (step[6] == '=' && strchr(step + 7, 'c') ? GI_WARM_LIGHT_CACHE : 0) |
				                    (step[6] == '=' && strchr(step + 7, 'b') ? GI_WARM_LIGHT_CACHE | GI_WARM_LIGHT_CACHE_BOUNCE : 0) |
				                    (step[6] == '=' && strchr(step + 7, 's') ? GI_WARM_ACTOR_SHADE : 0);
				double limit = getenv("WARM_MS") ? atof(getenv("WARM_MS")) : 30;
				check(mc_gipixel_warm(NULL, source.UTF8String, features, MTLPixelFormatRGBA16Float) == 1, "warm-up started");
				check(mc_gipixel_warm(NULL, source.UTF8String, features, MTLPixelFormatRGBA16Float) == 0, "a second warm-up is refused while one runs");
				double st[6];
				do {
					usleep(20000);
					mc_gipixel_warm_status(st);
				} while (st[0] == 1);
				printf("STEP warm-up (%s) %.0f ms: preparation %.0f ms, %d of %d later pipelines (with the render thread's), %d failed\n", levelNames[level], ms() - t0, st[1],
				       (int)st[4], (int)st[3], (int)st[5]);
				check(st[0] == 2 && st[5] == 0, "the warm-up built everything");
				double t = ms();
				GiPixel *fresh = prepared(source);
				double prepMs = ms() - t;
				printf("ITEM after warm-up: preparation %.1f ms\n", prepMs);
				check(prepMs < 4 * limit, "the preparation comes from the cache after the warm-up");
				uint64_t out[2 * GI_WARM_MAX];
				int n = mc_gipixel_warm_census(features, MTLPixelFormatRGBA16Float, out);
				double worst = 0, sum = 0;
				for (int i = 0; i < n; i++) {
					t = ms();
					if (out[2 * i] == GI_WARM_COMPOSE) buildCompose(fresh, (uint32_t)out[2 * i + 1], "census composition");
					else buildRay(fresh, &(RayItem){"census ray variant", (GiRayKernel)out[2 * i], out[2 * i + 1]});
					double one = ms() - t;
					sum += one;
					if (one > worst) worst = one;
					check(one < limit, "every census pipeline comes from the cache after the warm-up");
				}
				// what a frame with traced entities asks for besides (entityFrameRecords: not taken from the census)
				static uint64_t frames[2 * GI_WARM_MAX];
				int e = entityFrameRecords(features, out, n, frames);
				double entityWorst = 0;
				for (int i = 0; i < e; i++) {
					t = ms();
					buildRay(fresh, &(RayItem){"entity frame ray variant", (GiRayKernel)frames[2 * i], (GiRayFlags)frames[2 * i + 1]});
					double one = ms() - t;
					if (one > entityWorst) entityWorst = one;
					if (one >= limit)
						printf("ITEM not from the cache: kernel %llu flags %llx, %.0f ms\n", (unsigned long long)frames[2 * i], (unsigned long long)frames[2 * i + 1], one);
					check(one < limit, "every pipeline a frame with traced entities asks for comes from the cache after the warm-up");
				}
				double rt = renderThreadPipelines(fresh, false, features);
				check(rt < limit, "the render-thread pipelines come from the cache after the warm-up");
				mc_gipixel_free(fresh);
				printf("WARMED ok (%s%s%s): afterwards the preparation took %.0f ms, %d pipelines %.0f ms in all (worst %.1f ms), %d more a frame with entities "
				       "asks for (worst %.1f ms), the render-thread ones %.1f ms (limit %.0f ms each)\n",
				       levelNames[level], features & GI_WARM_YOUNG ? ", play" : "", features & GI_WARM_ACTOR_SHADE ? ", fast player shadows" : "", prepMs, n, sum, worst, e, entityWorst, rt, limit);

			} else {
				check(0, "unknown step");
			}
			if (probeQos) {
				char what[64];
				snprintf(what, sizeof what, "during %s", step);
				probeStop(what);
				probeQos = NULL;
			}
		}
		if (s) mc_gipixel_free(s);
	}
	return 0;
}
