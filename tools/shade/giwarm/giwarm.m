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
//   warmed[=L]   the warm-up as the game starts it at the title screen (mc_gipixel_warm, quality level L, default 4 =
//                ultra), then asserts that a first world's preparation, every pipeline of the census and the pipelines
//                the render thread builds itself all come from Metal's cache (each under WARM_MS, default 30)
//   launch=L     the title screen's warm-up: level L, then every other level and the A/B keys' other states, at the high QoS
//                (GIWARM_LOW=1: utility); prints the time
//   switch=A,B   the warm-up at level A with the other levels behind, then a switch to B: B's pipelines must all be cached
//   archive=DIR  open (or start) a binary archive in DIR (mcgiarchive.h): every later ray and composition pipeline names it
//   build=L      a first world at level L without warm-up: the preparation, then every census pipeline one after another
//   save         write the archive (pipelines added, file size)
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
// The play settings (a level number followed by p, e.g. warmed=3p) add youngPaths=true (more paths and skipping), c the light
// cache (mcopt.shade.ptgi.test.lightCache, e.g. warmed=4c), b with its bounce part (.lightCache.bounce); the
// physical lamp switches (look.lampPower, look.bounceAlbedo, look.nightSky) set no function constant.
static uint32_t levelFeatures(int level) {
	uint32_t f = GI_WARM_SINGLE | GI_WARM_PREPARED | GI_WARM_LOOK | GI_WARM_SOLAR | GI_WARM_YOUNG_CLAMP | GI_WARM_PANE;
	if (level >= 2) f |= GI_WARM_ACTORS | GI_WARM_ENTITY_LIGHTS | GI_WARM_WATER | GI_WARM_PLAYER | GI_WARM_HIGHLIGHTS | GI_WARM_MIRROR_MOBS | GI_WARM_MIRROR_HITS;
	if (level >= 3) f |= GI_WARM_GLASS | GI_WARM_ROUGH | GI_WARM_PAIRED | GI_WARM_MATERIALS | GI_WARM_MIRRORS | GI_WARM_CLOUD_SUN | GI_WARM_RESERVOIRS;
	if (level >= 4) f |= GI_WARM_DISTANT | GI_WARM_MANY;
	return f;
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
			} else if (!strcmp(step, "save")) {
				int added = mc_gipixel_archive_save();
				struct stat st = {0};
				stat(giArchiveFile.fileSystemRepresentation, &st);
				printf("STEP save: %d pipelines added, file %.1f MB, %.0f ms\n", added, st.st_size / 1048576.0, ms() - t0);
				check(added >= 0, "binary archive written");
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
			} else if (!strcmp(step, "census")) {
				// how many pipelines each quality level's settings can ask for beyond the preparation (GiWarmUp.features)
				uint64_t out[2 * GI_WARM_MAX];
				for (int l = 1; l <= 4; l++) {
					for (int play = 0; play <= 1; play++) {
						int n = mc_gipixel_warm_census(levelFeatures(l) | (play ? GI_WARM_YOUNG | GI_WARM_YOUNG_SKIP : 0), MTLPixelFormatRGBA16Float, out), rays = 0;
						for (int i = 0; i < n; i++) rays += out[2 * i] != GI_WARM_COMPOSE;
						printf("CENSUS %s%s: %d later pipelines (%d ray, %d composition)\n", levelNames[l], play ? " (play: youngPaths)" : "", n, rays, n - rays);
					}
				}
			} else if (!strncmp(step, "launch=", 7)) {
				// "launch=L": the title screen's warm-up as the game starts it: every level and the A/B keys' other states (the light
				// cache, shared bounces, the young clamp) behind level L's, at the high QoS (GIWARM_LOW=1: the low one)
				int at = atoi(step + 7);
				uint32_t f = levelFeatures(at), sets[8];
				int k = 0;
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
				                    (step[6] == '=' && strchr(step + 7, 'b') ? GI_WARM_LIGHT_CACHE | GI_WARM_LIGHT_CACHE_BOUNCE : 0);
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
				double rt = renderThreadPipelines(fresh, false, features);
				check(rt < limit, "the render-thread pipelines come from the cache after the warm-up");
				mc_gipixel_free(fresh);
				printf("WARMED ok (%s%s): afterwards the preparation took %.0f ms, %d pipelines %.0f ms in all (worst %.1f ms), the render-thread ones %.1f ms (limit %.0f ms each)\n",
				       levelNames[level], features & GI_WARM_YOUNG ? ", play" : "", prepMs, n, sum, worst, rt, limit);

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
