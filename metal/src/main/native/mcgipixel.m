// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#import "mcgi.h"
#import "mcfargi.h"
#import "mcgientities.h"
#if __has_include(<MetalFX/MTLFXTemporalDenoisedScaler.h>)
#import <MetalFX/MetalFX.h>
#define GI_HAS_METALFX_DENOISER 1
#else
#define GI_HAS_METALFX_DENOISER 0
#endif
#include <stdio.h>

#import "mcgireuse.h"

typedef struct {
	id<MTLComputePipelineState> pipeline;
	uint32_t flags;
	id<MTLFunctionHandle> alpha, actorAlpha;
	id<MTLIntersectionFunctionTable> table;
	id<MTLBuffer> texels, actors;
} GiRayPipeline;
enum {
	GI_RAY_APERTURES = 1u << 0,
	GI_RAY_DISTANT = 1u << 1,
	GI_RAY_LIGHT_MEMORY = 1u << 2,  // GI_TRY_LIGHT_MEMORY is on: its per-texel state is compiled in
	GI_RAY_BOUNCE_REUSE = 1u << 3,  // GI_TRY_BOUNCE_REUSE likewise
	GI_RAY_MIRROR_HISTORY = 1u << 4,
	GI_RAY_ACTORS = 1u << 5,
	GI_RAY_CONDUCTORS = 1u << 6,
	GI_RAY_MIRROR_POINTS = 1u << 8,
	GI_RAY_REUSE = 1u << 9,
	GI_RAY_LIGHT_PATHS = 1u << 10,
	GI_RAY_SECONDARY = 1u << 11,
	GI_RAY_SINGLE_PATH = 1u << 13,
	GI_RAY_PREPARED_RECEIVER = 1u << 14,
	GI_RAY_LIVE_SOLAR = 1u << 15 // window sun mode 3: each receiver traces its own donor point
};
typedef enum { GI_DIFFUSE_KERNEL, GI_MIRROR_KERNEL, GI_SOLAR_KERNEL, GI_LIGHT_KERNEL } GiRayKernel;
typedef struct GiRayVariant {
	struct GiRayVariant *next;
	GiRayPipeline ray;
	GiRayKernel kernel;
	uint32_t flags;
} GiRayVariant;
typedef struct {
	id<MTLFunction> temporalFunction, spatialFunction;
	id<MTLComputePipelineState> temporal, spatial;
	id<MTLTexture> color[2], moments[2], surface[2], scratch, alternate;
	simd_float4x4 alternateView;
	simd_float4 alternateGrid;
	simd_float2 alternateFov;
	uint32_t alternateFrame;
	uint64_t alternateScene;
	bool alternateActive, alternateTried;
	bool attempted;
	int read;
} GiComputeFilter;
typedef struct {
	GiComputeFilter filter;
	id<MTLDevice> device;
	GiRayVariant *variants;
	uint32_t tracedFlags; // the diffuse variant of the last trace
	id<MTLLibrary> rayLibrary;
	id<MTLFunction> cutout, actorCutout;
	GiActors *actors;
	id<MTLBuffer> emptyActors, solarSamples, lightVertices;
	GiDiffuseReuse reuse;
	NSMutableArray *windSlots;
	id lastWind;
	id<MTLComputePipelineState> windPipeline;
	bool windTried;
	uint32_t windQuads, windSections, windFallbacks, windPairs;
	uint64_t windBytes;
	double windMicros;
	uint32_t actorDraws, actorQuads, actorBytes, actorMicros;
	id<MTLFunction> vs, fs, wetFs;
	id<MTLComputePipelineState> farTrace;
	bool farTried;
	id<MTLFunction> farFunction;
	GiFarState *far;
	id<MTLBuffer> lastFarData;
	id<MTLComputePipelineState> environmentPipeline, sortVertices;
	bool triedSortVertices;
	id<MTLTexture> environment;
	bool environmentReady, connectedLast;
	NSMutableDictionary *composites;
	id<MTLComputePipelineState> prepareCompose, prepareReceiver;
	id<MTLTexture> composeTaps;
	bool composeTapsTried;
	id<MTLTexture> material, rasterDepth, replaced, waterLight;
	// Full-screen composition fetches the loaded scene colour directly from the tile.
	id<MTLTexture> raw, diffuse, normal, specular, roughness, motion, depth, mask, reactive, exposure, output;
	id<MTLTexture> entityHistory[2];
	int historyRead, entityHistoryReady;
	// GI_TRY_LIGHT_MEMORY: per-texel remembered emitters, read and written on the entity history's turn.
	id<MTLTexture> lightMemory[2];
	struct GiFlicker *flicker; // mcgiflicker.h, only while the meter is on
	int lightMemoryReady;
	// GI_TRY_BOUNCE_REUSE: per-texel remembered secondary hit points in grid-local coordinates, the
	// sampling and the learning memory side by side (64 bytes per traced texel over both textures).
	id<MTLTexture> bounceMemory[2];
	int bounceMemoryReady;
	simd_int4 bounceOrigin;
	uint32_t bounceFrame; // control.z of the last frame traced with it
	id<MTLTexture> mirrorIrradiance[2], mirrorKeys[2];
	uint64_t mirrorSerial;
	uint32_t mirrorW, mirrorH, mirrorRead, mirrorEpoch, mirrorDivisor;
	bool mirrorHistoryValid;
	id denoiser; // macOS 26 object, created only after the availability check
	bool skipMetalFX;
	int allocW, allocH, w, h, renderW, renderH, scaleNumerator, scaleDenominator;
	int reset, denoisedLast, hasLighting, lastReset;
	simd_float4 previousSun, previousSky, previousLightDir;
	// The sky, sun and light direction as histories of giSteadyLength(i) frames would hold them (mcgifilter.h).
	simd_float4 steadySky[GI_STEADY_LENGTHS], steadySun[GI_STEADY_LENGTHS], steadyDir[GI_STEADY_LENGTHS];
	uint64_t sceneSerial;
	simd_int4 sceneOrigin;
	GiChanges edits;
	int editFrames;
	GiChanges earlierEdits[3]; // minimum.w stores the remaining soft-reactive frames.
	// This frame's edit regions for the compute filter (newest first, minimum.w the strength; gi_filter_temporal).
	GiChanges filterEdits[4];
	simd_float2 previousComputeJitter;
	uint32_t separatedHand;
	unsigned sustainedGuideExcess, sustainedGuideGrowth;
} GiPixel;
#import "mcgipixelmeadow.h"
#import "mcgipixelcapture.h"
// Published after opaque lighting and valid for this world frame. The command buffer
// retains its resources; GiPixel owns the texture while the water encoder borrows it.
static id<MTLTexture> currentWaterLight;
// The scene can republish or be destroyed between the GI and TAA command buffers.
// Hold the exact snapshot through TAA's binding, even across an intervening submit.
static GiPixel *taaGuideOwner;
static id<MTLTexture> taaWorldDepth;
_Static_assert(sizeof(GiCell) == 9 * sizeof(simd_float4) && offsetof(GiCell, sky) == sizeof(simd_float4), "TAA scene cell ABI");
static id<MTLBuffer> taaCells, taaModels;
static simd_float4 taaGrid;
static void giClearTaaGuides(void) {
	taaGuideOwner = NULL;
	[taaWorldDepth release];
	[taaCells release];
	[taaModels release];
	taaWorldDepth = nil;
	taaCells = nil;
	taaModels = nil;
}
static void giDropTaaOwner(GiPixel *s) {
	// The pipeline worker may destroy an unpublished state. Only the render thread allocates raster targets.
	if (s->allocW > 0 && taaGuideOwner == s) giClearTaaGuides();
}
static void giPublishTaaGuides(GiPixel *s, id<MTLTexture> depth, id<MTLBuffer> cells, id<MTLBuffer> models, simd_float4 grid) {
	// Retain the incoming resources first; consecutive passes may use the same snapshot.
	[depth retain];
	[cells retain];
	[models retain];
	giClearTaaGuides();
	taaGuideOwner = s;
	taaWorldDepth = depth;
	taaCells = cells;
	taaModels = models;
	taaGrid = grid;
}
// ptgi_taa.metal: the GI variant of taa.metal includes it (mctaa.m builds that variant on the first eligible frame).
static NSString *giTaaSource;
void mc_gipixel_taa_source(const char *source) {
	[giTaaSource release];
	giTaaSource = source ? [[NSString alloc] initWithUTF8String:source] : nil;
}
NSString *mc_gipixel_taa_helpers(void) { return giTaaSource; }

bool mc_gipixel_taa_model(id<MTLBuffer> *cells, id<MTLBuffer> *rectangles, simd_float4 *grid) {
	if (!taaGuideOwner || !taaCells || !taaModels) return false;
	*cells = taaCells;
	*rectangles = taaModels;
	*grid = taaGrid;
	return true;
}
void mc_gipixel_clear_water_light(void) { currentWaterLight = nil; }
void mc_gipixel_clear_frame_guides(void) {
	currentWaterLight = nil;
	if (taaGuideOwner) giClearTaaGuides();
}
bool mc_gipixel_taa_guides(id<MTLTexture> depth, id<MTLTexture> *material, id<MTLTexture> *rasterDepth) {
	if (!taaGuideOwner || depth != taaWorldDepth) return false;
	*material = taaGuideOwner->material;
	*rasterDepth = taaGuideOwner->rasterDepth;
	return *material && *rasterDepth;
}
id<MTLTexture> mc_gipixel_water_light(void) { return currentWaterLight; }
extern id<MTLBuffer> mc_shade_gpu_buffer(void);
extern id<MTLBuffer> mc_dl_frame_buffer(void);
extern id<MTLTexture> mc_gi_atmosphere(void);
extern id<MTLTexture> mc_gi_cloud_dome(void);

static id<MTLTexture> giPixelTexture(GiPixel *s, MTLPixelFormat format, int w, int h, MTLTextureUsage usage,
                                     NSString *name) {
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
	                                                                             width:w
	                                                                            height:h
	                                                                         mipmapped:NO];
	d.storageMode = MTLStorageModePrivate;
	d.usage = usage;
	id<MTLTexture> t = [s->device newTextureWithDescriptor:d];
	t.label = name;
	return t;
}
#include "mcgifilter.h"
typedef struct GiFlicker GiFlicker;
#include "mcgiflicker.h"
// Layout shared with the mirror shader. The first pass writes the sparse bank
// and the second reconstructs incident diffuse irradiance for the other pixels.
typedef struct {
	simd_uint2 extent;
	uint32_t epoch, stride, valid, fill;
} GiMirrorDispatch;
_Static_assert(sizeof(GiMirrorDispatch) == 24, "mirror dispatch ABI");
static void giMirrorBindings(id<MTLComputeCommandEncoder> encoder, GiPixel *s, uint32_t read,
                             const GiMirrorDispatch *frame) {
	id<MTLTexture> textures[] = {s->mirrorIrradiance[read], s->mirrorKeys[read], s->mirrorIrradiance[read ^ 1u],
	                             s->mirrorKeys[read ^ 1u]};
	[encoder setBytes:frame length:sizeof(*frame) atIndex:22];
	[encoder setTextures:textures withRange:NSMakeRange(23, 4)];
}
static void giMirrorReleaseHistory(GiPixel *s) {
	for (int i = 0; i < 2; i++) {
		[s->mirrorIrradiance[i] release];
		s->mirrorIrradiance[i] = nil;
		[s->mirrorKeys[i] release];
		s->mirrorKeys[i] = nil;
	}
	s->mirrorHistoryValid = false;
}
static bool giMirrorHistory(GiPixel *s, uint32_t divisor) {
	uint32_t w = (s->allocW + divisor - 1u) / divisor, h = (s->allocH + divisor - 1u) / divisor;
	if (s->mirrorIrradiance[0] && s->mirrorIrradiance[0].width == w && s->mirrorIrradiance[0].height == h)
		return true;
	giMirrorReleaseHistory(s);
	for (int i = 0; i < 2; i++) {
		s->mirrorIrradiance[i] =
		    giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                   @"GI reflected diffuse history");
		s->mirrorKeys[i] =
		    giPixelTexture(s, MTLPixelFormatR32Uint, w, h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                   @"GI reflected hit history");
		if (!s->mirrorIrradiance[i] || !s->mirrorKeys[i]) {
			giMirrorReleaseHistory(s);
			return false;
		}
	}
	return true;
}
static void giPixelReleaseImages(GiPixel *s) {
	giDropTaaOwner(s);
	giMirrorReleaseHistory(s);
	giFilterReleaseImages(&s->filter);
	[s->composeTaps release];
	s->composeTaps = nil;
	s->composeTapsTried = false;
	[s->raw release];
	s->raw = nil;
	[s->diffuse release];
	s->diffuse = nil;
	[s->normal release];
	s->normal = nil;
	[s->specular release];
	s->specular = nil;
	[s->roughness release];
	s->roughness = nil;
	[s->motion release];
	s->motion = nil;
	[s->depth release];
	s->depth = nil;
	[s->mask release];
	s->mask = nil;
	for (int i = 0; i < 2; i++) {
		[s->entityHistory[i] release];
		s->entityHistory[i] = nil;
		[s->lightMemory[i] release];
		s->lightMemory[i] = nil;
		[s->bounceMemory[i] release];
		s->bounceMemory[i] = nil;
	}
	s->entityHistoryReady = 0;
	s->lightMemoryReady = 0;
	s->bounceMemoryReady = 0;
	[s->reactive release];
	s->reactive = nil;
	[s->exposure release];
	s->exposure = nil;
	[s->output release];
	s->output = nil;
	[s->denoiser release];
	s->denoiser = nil;
	s->w = s->h = 0;
	s->reset = 1;
	s->hasLighting = 0;
	s->sceneSerial = 0;
	s->editFrames = 0;
}
static void giRayRelease(GiRayPipeline *ray) {
	[ray->pipeline release];
	[ray->alpha release];
	[ray->actorAlpha release];
	[ray->actors release];
	[ray->table release];
	[ray->texels release];
}
static bool giRayCreate(id<MTLDevice> device, GiRayPipeline *ray, id<MTLFunction> kernel, id<MTLFunction> cutout, id<MTLFunction> actorCutout, NSError **error) {
	if (!kernel || !cutout) return false;
	MTLComputePipelineDescriptor *desc = [[MTLComputePipelineDescriptor new] autorelease];
	desc.computeFunction = kernel;
	MTLLinkedFunctions *linked = [[MTLLinkedFunctions new] autorelease];
	linked.functions = actorCutout ? @[cutout,actorCutout] : @[cutout];
	desc.linkedFunctions = linked;
	ray->pipeline = [device newComputePipelineStateWithDescriptor:desc options:0 reflection:nil error:error];
	ray->alpha = [[ray->pipeline functionHandleWithFunction:cutout] retain];
	if (actorCutout) ray->actorAlpha = [[ray->pipeline functionHandleWithFunction:actorCutout] retain];
	return ray->pipeline != nil && ray->alpha != nil && (!actorCutout || ray->actorAlpha != nil);
}
// Intersection tables and their atlas bindings remain immutable for each in-flight scene.
static bool giRayBind(id<MTLComputeCommandEncoder> enc, id<MTLCommandBuffer> cb, GiRayPipeline *ray, id<MTLBuffer> texels, id<MTLBuffer> actors) {
	if (!ray->table || ray->texels != texels || ray->actors != actors) {
		MTLIntersectionFunctionTableDescriptor *desc = [[MTLIntersectionFunctionTableDescriptor new] autorelease];
		desc.functionCount = ray->actorAlpha ? 2 : 1;
		id<MTLIntersectionFunctionTable> table = [ray->pipeline newIntersectionFunctionTableWithDescriptor:desc];
		if (!table) return false;
		[table setFunction:ray->alpha atIndex:0];
		if (ray->actorAlpha) {
			[table setFunction:ray->actorAlpha atIndex:1];
			[table setBuffer:actors offset:0 atIndex:1];
		}
		[table setBuffer:texels offset:0 atIndex:0];
		[ray->table release];
		[ray->texels release];
		ray->table = table;
		ray->texels = [texels retain];
		[ray->actors release];
		ray->actors = [actors retain];
	}
	// Linked tables are mutable driver resources. Replacing or tearing down this pipeline
	// while a command is in flight can silently discard all cutout intersections.
	NSArray *bindings = [[NSArray alloc] initWithObjects:ray->pipeline, ray->table, ray->alpha, ray->actorAlpha, nil];
	[cb addCompletedHandler:^(id<MTLCommandBuffer> completed) { [bindings release]; }];
	[enc setComputePipelineState:ray->pipeline];
	[enc setIntersectionFunctionTable:ray->table atBufferIndex:9];
	return true;
}
// Optional flags specialize only kernels which actually use them.
static uint32_t giRayVariantFlags(GiRayKernel kernel, uint32_t flags) {
	if (kernel != GI_DIFFUSE_KERNEL) flags &= ~(GI_RAY_SECONDARY | GI_RAY_SINGLE_PATH | GI_RAY_PREPARED_RECEIVER | GI_RAY_LIGHT_MEMORY | GI_RAY_BOUNCE_REUSE | GI_RAY_LIVE_SOLAR);
	if (kernel == GI_MIRROR_KERNEL) flags &= ~(GI_RAY_APERTURES | GI_RAY_DISTANT | GI_RAY_LIGHT_PATHS | GI_RAY_REUSE);
	if (kernel == GI_SOLAR_KERNEL) flags &= GI_RAY_ACTORS | GI_RAY_CONDUCTORS | GI_RAY_DISTANT;
	return flags;
}
// Compiles one specialization into its own record. It reads only the tracer's immutable
// library and functions, so the preparation worker can build several records at once.
static void giRayBuildVariant(GiPixel *s, GiRayVariant *v) {
	uint32_t flags = v->flags;
	v->ray.flags = flags;
	MTLFunctionConstantValues *options = [[MTLFunctionConstantValues new] autorelease];
	const unsigned indices[] = {0, 1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 13, 14, 15};
	for (size_t i = 0; i < sizeof(indices)/sizeof(*indices); i++) {
		bool value = (flags & (1u << indices[i])) != 0;
		[options setConstantValue:&value type:MTLDataTypeBool atIndex:indices[i]];
	}
	GiRayKernel kernel = v->kernel;
	NSString *name = kernel == GI_LIGHT_KERNEL ? @"gi_light_vertices" : kernel == GI_SOLAR_KERNEL ? @"gi_solar_donors" : kernel == GI_MIRROR_KERNEL ? @"gi_pixel_mirror" : @"gi_pixel_trace";
	NSError *error = nil;
	id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:name constantValues:options error:&error] autorelease];
	id<MTLFunction> actorCutout = (flags & GI_RAY_ACTORS) ? s->actorCutout : nil;
	if (((flags & GI_RAY_ACTORS) && !actorCutout) || !giRayCreate(s->device,&v->ray,fn,s->cutout,actorCutout,&error)) {
		fprintf(stderr,"[mcopt] GI %s variant 0x%x unavailable: %s\n",name.UTF8String,flags,error.localizedDescription.UTF8String ?: "missing function");
		giRayRelease(&v->ray);
		v->ray = (GiRayPipeline){0};
	}
}
// A failed variant is cached and the caller can retain a simpler working path. A variant
// that the preparation worker did not build is compiled here, on the render thread.
static GiRayPipeline *giRayCompileVariant(GiPixel *s, GiRayKernel kernel, uint32_t flags) {
	flags = giRayVariantFlags(kernel, flags);
	for (GiRayVariant *v = s->variants; v; v = v->next)
		if (v->kernel == kernel && v->flags == flags) return v->ray.pipeline ? &v->ray : NULL;
	GiRayVariant *v = calloc(1, sizeof(*v));
	if (!v) return NULL;
	v->next = s->variants;
	v->kernel = kernel;
	v->flags = flags;
	s->variants = v;
	giRayBuildVariant(s, v);
	return v->ray.pipeline ? &v->ray : NULL;
}
// The first traced frame at the default one-path budget asks for a single-path diffuse
// specialization: with prepared receivers under Metal compute at a 2x to 4x grid, and with
// sun apertures once a window is in the scene (giPixelTrace). Build those on the
// preparation worker so that starting GI does not compile a ray pipeline on the render thread.
static void giRayPrewarm(GiPixel *s) {
	enum { count = 5 };
	const uint32_t single = GI_RAY_SINGLE_PATH, prepared = GI_RAY_SINGLE_PATH | GI_RAY_PREPARED_RECEIVER;
	const uint32_t flags[count] = {GI_RAY_APERTURES, single, single | GI_RAY_APERTURES, prepared, prepared | GI_RAY_APERTURES};
	GiRayVariant **records = calloc(count, sizeof(*records));
	if (!records) return;
	for (int i = 0; i < count; i++) {
		if ((flags[i] & GI_RAY_PREPARED_RECEIVER) && !s->prepareReceiver) continue;
		if (!(records[i] = calloc(1, sizeof(GiRayVariant)))) continue;
		records[i]->kernel = GI_DIFFUSE_KERNEL;
		records[i]->flags = flags[i];
	}
	dispatch_apply(count, DISPATCH_APPLY_AUTO, ^(size_t i) {
		if (records[i]) @autoreleasepool { giRayBuildVariant(s, records[i]); }
	});
	for (int i = 0; i < count; i++) {
		if (!records[i]) continue;
		records[i]->next = s->variants;
		s->variants = records[i];
	}
	free(records);
}
static GiRayPipeline *giRayVariant(GiPixel *s, GiRayKernel kernel, uint32_t flags) {
	GiRayPipeline *ray = giRayCompileVariant(s, kernel, flags);
	uint32_t fast = GI_RAY_SINGLE_PATH | GI_RAY_PREPARED_RECEIVER;
	if (!ray && kernel == GI_DIFFUSE_KERNEL && (flags & fast))
		ray = giRayCompileVariant(s, kernel, flags & ~fast);
	return ray;
}
int mc_gipixel_mirrors(GiPixel *s) {
	return s && giRayVariant(s, GI_MIRROR_KERNEL, 0) != NULL;
}
void mc_gipixel_free(GiPixel *s) {
	if (!s)
		return;
	giPixelReleaseImages(s);
	[s->filter.temporalFunction release];
	[s->filter.spatialFunction release];
	[s->filter.temporal release];
	[s->filter.spatial release];
	[s->material release];
	[s->rasterDepth release];
	[s->replaced release];
	while (s->variants) {
		GiRayVariant *current = s->variants;
		s->variants = current->next;
		giRayRelease(&current->ray);
		free(current);
	}
	[s->rayLibrary release];
	[s->cutout release];
	[s->lastFarData release];
	[s->farFunction release];
	[s->farTrace release];
	[s->actorCutout release];
	[s->emptyActors release];
	giFlickerFree(s);
	[s->solarSamples release];
	[s->lightVertices release];
	giReuseRelease(&s->reuse);
	giActorsFree(s->actors);
	[s->windSlots release];
	[s->windPipeline release];
	[s->vs release];
	[s->fs release];
	[s->wetFs release];
	[s->environmentPipeline release];
	[s->sortVertices release];
	[s->environment release];
	if (s->waterLight && currentWaterLight == s->waterLight) currentWaterLight = nil;
	[s->waterLight release];
	[s->composites release];
	[s->prepareCompose release];
	[s->prepareReceiver release];
	[s->device release];
	free(s);
}
static GiPixel *giPixelBuild(id<MTLDevice> device, NSString *source, char *err, int cap) {
	@autoreleasepool {
		if (!mcGiDeviceSupported(device)) {
			snprintf(err, cap, "Experimental GI requires hardware ray tracing (Apple M3 or newer)");
			return NULL;
		}
		NSError *e = nil;
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		id<MTLLibrary> lib = [[device newLibraryWithSource:source
		                                                options:o
		                                                  error:&e] autorelease];
		if (!lib) {
			snprintf(err, cap, "Per-pixel GI shader: %s", e.localizedDescription.UTF8String);
			return NULL;
		}
		GiPixel *s = calloc(1, sizeof(*s));
		if (!s) {
			snprintf(err, cap, "Cannot allocate GI tracer");
			return NULL;
		}
		s->device = [device retain];
		s->rayLibrary = [lib retain];
		s->filter.temporalFunction = [lib newFunctionWithName:@"gi_filter_temporal"];
		s->filter.spatialFunction = [lib newFunctionWithName:@"gi_filter_spatial"];
        s->farFunction = [lib newFunctionWithName:@"gi_far_trace"];
		s->composites = [NSMutableDictionary new];
		id<MTLFunction> receiver = [[lib newFunctionWithName:@"gi_prepare_receiver"] autorelease];
		if (receiver) s->prepareReceiver = [device newComputePipelineStateWithFunction:receiver error:NULL];
		id<MTLFunction> prepare = [[lib newFunctionWithName:@"gi_prepare_compose"] autorelease];
		if (prepare) s->prepareCompose = [device newComputePipelineStateWithFunction:prepare error:&e];
		id<MTLFunction> environment = [[lib newFunctionWithName:@"gi_prepare_environment"] autorelease];
		if (environment) s->environmentPipeline = [device newComputePipelineStateWithFunction:environment error:&e];
		if (s->environmentPipeline)
			s->environment = giPixelTexture(s, MTLPixelFormatRGBA16Float, 32, 32, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI atmospheric environment");
		s->vs = [lib newFunctionWithName:@"gi_pixel_vs"];
		MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
		bool wet = false;
		[constants setConstantValue:&wet type:MTLDataTypeBool atIndex:7];
		s->fs = [lib newFunctionWithName:@"gi_pixel_compose" constantValues:constants error:&e];
		wet = true;
		[constants setConstantValue:&wet type:MTLDataTypeBool atIndex:7];
		s->wetFs = [lib newFunctionWithName:@"gi_pixel_compose" constantValues:constants error:&e];
		s->cutout = [lib newFunctionWithName:@"gi_cutout"];
		s->actorCutout = [lib newFunctionWithName:@"gi_entity_cutout"];
		s->emptyActors = [device newBufferWithLength:32 options:MTLResourceStorageModeShared];
		if (!s->emptyActors || !s->vs || !s->fs || !giRayVariant(s,GI_DIFFUSE_KERNEL,0)) {
			snprintf(err,cap,"Cannot create baseline hardware ray or composition pipeline");
			mc_gipixel_free(s);
			return NULL;
		}
		// Actor, conductor, distant and mirror combinations remain lazy.
		giRayPrewarm(s);
		giFilterCompile(s);
		s->reset = 1;
		return s;
	}
}
GiPixel *mc_gipixel_new(Ctx *ctx, const char *source, char *err, int cap) {
	@autoreleasepool {
		return giPixelBuild(ctx->device, [NSString stringWithUTF8String:source], err, cap);
	}
}

// The worker owns only the immutable source and device. A world can be closed
// while Metal is compiling without waiting or retaining any world resources.
@interface McGiPreparation : NSObject {
@public
	GiPixel *result;
	BOOL finished, abandoned;
	char error[4096];
}
@end
@implementation McGiPreparation
- (void)dealloc {
	mc_gipixel_free(result);
	[super dealloc];
}
@end

McGiPreparation *mc_gipixel_prepare(Ctx *ctx, const char *source) {
	@autoreleasepool {
		id<MTLDevice> device = ctx->device;
		NSString *text = [NSString stringWithUTF8String:source];
		if (!device || !text) return nil;
		McGiPreparation *job = [McGiPreparation new];
		static dispatch_queue_t queue;
		static dispatch_once_t once;
		dispatch_once(&once, ^{
			queue = dispatch_queue_create("mcopt.gi.pipeline", dispatch_queue_attr_make_with_qos_class(
				DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
		});
		dispatch_async(queue, ^{
			@autoreleasepool {
				@synchronized(job) {
					if (job->abandoned) return;
				}
				GiPixel *built = giPixelBuild(device, text, job->error, sizeof(job->error));
				@synchronized(job) {
					job->result = built;
					job->finished = YES;
				}
			}
		});
		return job;
	}
}

// 0 while pending, -1 with a diagnostic on failure, owned GiPixel on success.
// Exactly one render-thread caller takes the result and releases the ticket.
intptr_t mc_gipixel_take(McGiPreparation *job, char *err, int cap) {
	@synchronized(job) {
		if (!job->finished) return 0;
		if (!job->result) {
			snprintf(err, cap, "%s", job->error);
			return -1;
		}
		GiPixel *result = job->result;
		job->result = NULL;
		return (intptr_t)result;
	}
}

void mc_gipixel_end_prepare(McGiPreparation *job) {
	@synchronized(job) { job->abandoned = YES; }
	[job release];
}
// Matches the Metal GiLightVertexPool, including its final 16-byte alignment.
typedef struct {
	simd_float4 vertices[1024][3];
	uint32_t bounds[3][17], order[3][1024];
} GiLightVertexPoolStorage;
_Static_assert(sizeof(GiLightVertexPoolStorage) == 61648, "light vertex pool ABI");

typedef struct {
	MTLTextureUsage raw, diffuse, normal, specular, roughness, motion, depth, mask, reactive, output;
} GiGuideUsage;

static GiGuideUsage giCreateDenoiser(GiPixel *s, int w, int h) {
	GiGuideUsage usage = {0};
#if GI_HAS_METALFX_DENOISER
	if (@available(macOS 26.0, *)) {
		if ([MTLFXTemporalDenoisedScalerDescriptor supportsDevice:s->device]) {
			MTLFXTemporalDenoisedScalerDescriptor *d = [[MTLFXTemporalDenoisedScalerDescriptor new] autorelease];
			d.inputWidth = w;
			d.inputHeight = h;
			d.outputWidth = w;
			d.outputHeight = h;
			d.colorTextureFormat = MTLPixelFormatRGBA16Float;
			d.depthTextureFormat = MTLPixelFormatR32Float;
			d.motionTextureFormat = MTLPixelFormatRG16Float;
			d.diffuseAlbedoTextureFormat = MTLPixelFormatRGBA16Float;
			d.specularAlbedoTextureFormat = MTLPixelFormatRGBA16Float;
			d.normalTextureFormat = MTLPixelFormatRGBA16Float;
			d.roughnessTextureFormat = MTLPixelFormatR8Unorm;
			d.outputTextureFormat = MTLPixelFormatRGBA16Float;
			d.denoiseStrengthMaskTextureEnabled = YES;
			d.denoiseStrengthMaskTextureFormat = MTLPixelFormatR8Unorm;
			d.reactiveMaskTextureEnabled = YES;
			d.reactiveMaskTextureFormat = MTLPixelFormatR8Unorm;
			d.autoExposureEnabled = NO;
			id<MTLFXTemporalDenoisedScaler> denoiser = [d newTemporalDenoisedScalerWithDevice:s->device];
			s->denoiser = denoiser;
			usage.raw = denoiser.colorTextureUsage;
			usage.diffuse = denoiser.diffuseAlbedoTextureUsage;
			usage.normal = denoiser.normalTextureUsage;
			usage.specular = denoiser.specularAlbedoTextureUsage;
			usage.roughness = denoiser.roughnessTextureUsage;
			usage.motion = denoiser.motionTextureUsage;
			usage.depth = denoiser.depthTextureUsage;
			usage.mask = denoiser.denoiseStrengthMaskTextureUsage;
			usage.output = denoiser.outputTextureUsage;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
			if (@available(macOS 27.0, *))
				usage.reactive = denoiser.reactiveMaskTextureUsage;
			else
#endif
				usage.reactive = denoiser.reactiveTextureUsage;
		}
	}
#endif
	return usage;
}

// Clear only our guides. The world target keeps its normal clear/preserve semantics.
static int giPixelBegin(GiPixel *s, Enc *enc, int aw, int ah, int rw, int rh, int numerator, int denominator,
                        int allocationFlags) {
	giCaptureNotes[GI_NOTE_ALLOCATION] = allocationFlags;
	@autoreleasepool {
		if (rw < 1 || rh < 1 || aw < rw || ah < rh || numerator < 1 || denominator < numerator)
			return 0;
		int w = (int)(((int64_t)rw * numerator + denominator - 1) / denominator);
		int h = (int)(((int64_t)rh * numerator + denominator - 1) / denominator);
		// MetalFX has a fixed-size history. Keep the guide grid while Auto makes small changes
		// to the upstream viewport. Normalize the active viewport to that grid in the trace pass.
		// Large DRS moves, user-selected resolutions, window resizes and GI scale changes reallocate.
		bool sameAllocation = s->allocW == aw && s->allocH == ah && s->scaleNumerator == numerator && s->scaleDenominator == denominator;
		// When the compute grid stays materially over budget, let DRS reduce the ray count.
		// Brief dips keep their history; regrowth keeps the usual hysteresis to avoid oscillation.
		bool dynamicGrid = (allocationFlags & 1) && sameAllocation && s->w > 0 && s->h > 0;
		bool smallChange = dynamicGrid && abs(w - s->w) * 6 <= s->w && abs(h - s->h) * 6 <= s->h;
		bool overBudget = smallChange && (allocationFlags & 2) && w <= s->w && h <= s->h &&
		                  (int64_t)w*h*8 < (int64_t)s->w*s->h*7;
		// A brief recovery in the world pass must not immediately grow the freshly
		// reduced ray grid and discard its history again. Wait for two seconds at 60 FPS.
		bool growing = dynamicGrid && (allocationFlags & 2) && !smallChange && w >= s->w && h >= s->h;
		s->sustainedGuideExcess = overBudget ? s->sustainedGuideExcess + 1 : 0;
		s->sustainedGuideGrowth = growing ? s->sustainedGuideGrowth + 1 : 0;
		if ((smallChange && s->sustainedGuideExcess < 12) || (growing && s->sustainedGuideGrowth < 120)) {
			w = s->w;
			h = s->h;
		} else {
			if (growing) {
				// DRS measured the available headroom with the smaller grid. Grow by
				// one sixteenth per axis so a single step cannot consume that budget.
				w = MIN(w, s->w + MAX(1, s->w / 16));
				h = MIN(h, s->h + MAX(1, s->h / 16));
			}
			s->sustainedGuideExcess = s->sustainedGuideGrowth = 0;
		}
		s->scaleNumerator = numerator;
		s->scaleDenominator = denominator;

		s->renderW = rw;
		s->renderH = rh;
		if (s->allocW != aw || s->allocH != ah || !s->material || !s->rasterDepth || !s->replaced) {
			giDropTaaOwner(s);
			[s->material release];
			[s->rasterDepth release];
			[s->replaced release];
			MTLTextureUsage use = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
			s->material = giPixelTexture(s, MTLPixelFormatRGBA16Float, aw, ah, use | MTLTextureUsageShaderWrite, @"GI raster material");
			s->rasterDepth =
			    giPixelTexture(s, MTLPixelFormatR32Float, aw, ah, use, @"GI exact raster depth");
			s->replaced =
			    giPixelTexture(s, MTLPixelFormatRGBA16Float, aw, ah, use | MTLTextureUsageShaderWrite, @"GI previous lighting contribution");
			s->allocW = aw;
			s->allocH = ah;
			s->reset = 1;
		}
		// Callers selecting raw or compute lighting do not need the neural scaler or
		// its material textures. Rendering attachments retain their current lifetime.
		bool skipMetalFX = (allocationFlags & 2) != 0;
		bool resized = s->w != w || s->h != h || !s->raw || skipMetalFX != s->skipMetalFX;
		if (resized) {
			giPixelReleaseImages(s);
			s->skipMetalFX = skipMetalFX;
			GiGuideUsage usage = skipMetalFX ? (GiGuideUsage){0} : giCreateDenoiser(s, w, h);
			MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
			// MetalFX reports its exact required usage. Constant material guides are cleared at allocation. The trace kernel writes the remaining guides.
			s->raw = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | usage.raw, @"GI noisy linear radiance");
			s->diffuse = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | usage.diffuse, @"GI diffuse albedo");
			s->normal = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | usage.normal, @"GI world normals");
			if (s->denoiser) {
				MTLTextureUsage fixed=MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
				s->specular=giPixelTexture(s,MTLPixelFormatRGBA16Float,w,h,fixed | usage.specular,@"GI zero specular albedo");
				s->roughness=giPixelTexture(s,MTLPixelFormatR8Unorm,w,h,fixed | usage.roughness,@"GI diffuse roughness");
			}
			s->motion = giPixelTexture(s, MTLPixelFormatRG16Float, w, h, rw | usage.motion, @"GI camera motion");
			s->depth = giPixelTexture(s, MTLPixelFormatR32Float, w, h, rw | usage.depth, @"GI reversed depth");
			s->mask = giPixelTexture(s, MTLPixelFormatR8Unorm, w, h, rw | usage.mask, @"GI invalid surface mask");
			s->reactive =
			    giPixelTexture(s, MTLPixelFormatR8Unorm, w, h, rw | usage.reactive, @"GI local edit history mask");
			s->exposure = giPixelTexture(s, MTLPixelFormatR16Float, 1, 1, rw, @"GI exposure hint");
			s->output = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | usage.output,
			                           @"GI denoised radiance");
			for (int i = 0; i < 2; i++)
				s->entityHistory[i] = giPixelTexture(s, MTLPixelFormatR32Uint, w, h, rw, @"GI entity surface history");
			s->w = w;
			s->h = h;
		}
		if (!s->material || !s->rasterDepth || !s->replaced || !s->raw || !s->diffuse || !s->normal || (s->denoiser && (!s->specular || !s->roughness)) ||
		    !s->motion || !s->depth || !s->mask || !s->reactive || !s->exposure || !s->output || !s->entityHistory[0] || !s->entityHistory[1]) {
			giPixelReleaseImages(s);
			return 0;
		}
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		// The neural scaler accepts constant diffuse-material guides for the entire
		// allocated lifetime. A pair of tile clears avoids two stores per traced pixel.
		if (resized && s->denoiser) {
			MTLRenderPassDescriptor *fixed=[MTLRenderPassDescriptor renderPassDescriptor];
			fixed.colorAttachments[0].texture=s->specular;
			fixed.colorAttachments[0].loadAction=MTLLoadActionClear;
			fixed.colorAttachments[0].storeAction=MTLStoreActionStore;
			fixed.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,0);
			fixed.colorAttachments[1].texture=s->roughness;
			fixed.colorAttachments[1].loadAction=MTLLoadActionClear;
			fixed.colorAttachments[1].storeAction=MTLStoreActionStore;
			fixed.colorAttachments[1].clearColor=MTLClearColorMake(1,1,1,1);
			id<MTLRenderCommandEncoder> clear=[cb renderCommandEncoderWithDescriptor:fixed];
			clear.label=@"GI initialize constant denoiser guides";
			[clear endEncoding];
		}
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLTexture> ts[] = {s->material, s->rasterDepth, s->replaced};
		for (int i = 0; i < 3; i++) {
			rp.colorAttachments[i].texture = ts[i];
			rp.colorAttachments[i].loadAction = MTLLoadActionClear;
			rp.colorAttachments[i].storeAction = MTLStoreActionStore;
			rp.colorAttachments[i].clearColor = MTLClearColorMake(0, 0, 0, 0);
		}
		id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
		r.label = @"GI clear material guides";
		[r endEncoding];
		return s->denoiser ? 2 : 1;
	}
}
// The caller reports the actual grid. Small DRS changes can retain an earlier allocation.
uint64_t mc_gipixel_begin_scaled(GiPixel *s, Enc *enc, int aw, int ah, int rw, int rh, int numerator, int denominator,
                                 int allocationFlags) {
	if (!giPixelBegin(s, enc, aw, ah, rw, rh, numerator, denominator, allocationFlags)) return 0;
	return ((uint64_t)s->w << 32) | (uint32_t)s->h;
}

// Preserve the integer-divisor API and its denoiser availability return value.
int mc_gipixel_begin(GiPixel *s, Enc *enc, int aw, int ah, int rw, int rh, int divisor, int allocationFlags) {
	if (divisor < 1 || divisor > 4) divisor = 1;
	return giPixelBegin(s, enc, aw, ah, rw, rh, 1, divisor, allocationFlags);
}

uint64_t mc_gipixel_folded_pairs(GiPixel *s) {
	return s ? s->windPairs : 0;
}
void mc_gipixel_meadow_stats(GiPixel *s, double *out) {
	if (!s || !out) return;
	out[0] = s->windQuads;
	out[1] = s->windSections;
	out[2] = s->windBytes;
	out[3] = s->windSlots.count;
	out[4] = s->windMicros;
	out[5] = s->windFallbacks;
}
id<MTLTexture> mc_gipixel_target(GiPixel *s, int i) {
	return i == 0 ? s->material : i == 1 ? s->rasterDepth : s->replaced;
}
// Compare radiance before exposure: ordinary eye adaptation must not flush GI history.
// Gradual day/weather changes retain history; abrupt intensity/colour/direction changes do not.
static BOOL giPixelRadianceChanged(simd_float4 a, simd_float4 b) {
	float peak = fmaxf(simd_reduce_max(a.xyz), simd_reduce_max(b.xyz));
	return simd_reduce_max(simd_abs(a.xyz - b.xyz)) > fmaxf(.0001f, peak * .15f);
}
static BOOL giPixelLightingChanged(GiPixel *s, const GiPixelParams *p) {
	if (!s->hasLighting)
		return YES;
	if (giPixelRadianceChanged(s->previousSun, p->sun) || giPixelRadianceChanged(s->previousSky, p->sky))
		return YES;
	if (simd_reduce_max(p->sun.xyz) > .001f && simd_reduce_max(s->previousSun.xyz) > .001f) {
		float lengths = simd_length(s->previousLightDir.xyz) * simd_length(p->lightDir.xyz);
		if (lengths > 1e-8f && simd_dot(s->previousLightDir.xyz, p->lightDir.xyz) < lengths * .9961947f)
			return YES; // 5 degrees
	}
	return NO;
}
// The newest published geometry can invalidate reprojection on its first frame. Keep
// the temporal response to older publications spatially separate from that hard reject.
typedef struct {
	GiChanges geometry;
	GiEmitterEdit emitter;
	GiChanges earlier[3];
} GiFrameChanges;

static GiFrameChanges giPixelChanges(GiPixel *s, const GiScene *g, const GiPixelParams *p, GiEmitterEdit emitter) {
	simd_int4 origin = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2],
	                    g->params.info[0]};
	BOOL reset = s->reset || p->control.w || !s->sceneSerial || simd_any(origin != s->sceneOrigin);
	if (reset || g->serial == s->sceneSerial)
		emitter = (GiEmitterEdit){0};
	if (reset) {
		s->editFrames = 0;
		memset(s->earlierEdits, 0, sizeof(s->earlierEdits));
	}
	if (g->serial != s->sceneSerial) {
		if (!reset && g->changes.minimum.w > 0) {
			// On a fifth overlapping publication the oldest has already received four
			// publication-frame updates. Discard its soft tail, never its original hard reject.
			if (s->editFrames > 0 && (simd_any(s->edits.minimum.xyz != g->changes.minimum.xyz) ||
			                          simd_any(s->edits.maximum.xyz != g->changes.maximum.xyz))) {
				s->earlierEdits[2] = s->earlierEdits[1];
				s->earlierEdits[1] = s->earlierEdits[0];
				s->earlierEdits[0] = s->edits;
				s->earlierEdits[0].minimum.w = s->editFrames;
			}
			s->edits = g->changes;
			s->editFrames = 24;
		}
		s->sceneSerial = g->serial;
		s->sceneOrigin = origin;
	}
	GiFrameChanges out = {.geometry = s->edits, .emitter = emitter};
	out.geometry.minimum.w = MIN(1.0f, s->editFrames / 8.0f);
	out.geometry.maximum.w = s->editFrames == 24 ? 1.0f : 0.0f;
	if (s->editFrames > 0) s->editFrames--;
	for (int i = 0; i < 3 && s->earlierEdits[i].minimum.w > 0; i++) {
		out.earlier[i] = s->earlierEdits[i];
		out.earlier[i].minimum.w = MIN(1.0f, s->earlierEdits[i].minimum.w / 8.0f);
		s->earlierEdits[i].minimum.w--;
	}
	return out;
}
static BOOL giPrepareEnvironment(GiPixel *s, id<MTLComputeCommandEncoder> c, const GiPixelParams *p) {
	if (p->environment.w <= 0 || !s->environment || !s->environmentPipeline) return NO;
	id<MTLTexture> lut = mc_gi_atmosphere();
	if (!lut) return NO;
	id<MTLTexture> dome = p->environment.z > 0 ? mc_gi_cloud_dome() : nil;
	simd_float4 settings = p->environment;
	settings.z = dome && dome.width > 1;
	[c setComputePipelineState:s->environmentPipeline];
	[c setTexture:lut atIndex:0];
	[c setTexture:dome ?: lut atIndex:1];
	[c setTexture:s->environment atIndex:2];
	[c setBytes:&p->sky length:16 atIndex:0];
	[c setBytes:&settings length:16 atIndex:1];
	[c dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(128,1,1)];
	return YES;
}
int mc_gipixel_actor_begin(GiPixel *s, int on) {
	if (!s) return 0;
	if (!on) { giActorsFree(s->actors); s->actors=NULL; return 0; }
	if (!giRayVariant(s, GI_DIFFUSE_KERNEL, GI_RAY_ACTORS)) return 0;
	if (!s->actors) s->actors=giActorsNew(s->device);
	giActorsClear(s->actors);
	giActorsMeasure(s->actors, (on & 2) != 0);
	return s->actors!=NULL;
}
int mc_gipixel_actor_record(GiPixel *s, id<MTLBuffer> vertices, uint64_t offset, int quads, int stride,
                            int uv, int color, id<MTLTexture> skin, float cutoff) {
	return s && giActorsRecord(s->actors,vertices,offset,quads,stride,uv,color,skin,cutoff);
}
uint64_t mc_gipixel_actor_stats(GiPixel *s) {
	return s ? ((uint64_t)s->actorDraws<<32u)|s->actorQuads : 0;
}
uint64_t mc_gipixel_actor_cost(GiPixel *s) {
	return s ? ((uint64_t)s->actorBytes << 32u) | s->actorMicros : 0;
}
static GiFarParams giPixelFarParams(GiPixel *s, const GiPixelParams *p, GiScene *near);
static BOOL giPixelTrace(GiPixel *s, GiScene *g, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p,
                         id<MTLTexture> depth, id<MTLBuffer> gpu, const GiActorFrame *actors, GiEmitterEdit emitter) {
	const GiFarScene *outer = mc_fargi_scene(s->far);
	bool connected = outer && s->farTrace;
	GiFrameChanges changes = giPixelChanges(s, g, p, emitter);
	// The compute filter answers a geometry edit itself: it shortens the history of receivers that can see the changed
	// cells (gi_filter_temporal) instead of the trace restarting every receiver near them. The trace still restarts
	// receivers whose sampled light passes through the changed cells (GiShadowEdit) and those on the cells themselves.
	bool filterEdits = p->settings.z > .5 && p->settings.y != 3 && !(s->denoiser && p->settings.z < 1.5);
	memset(s->filterEdits, 0, sizeof(s->filterEdits));
	if (filterEdits) {
		s->filterEdits[0] = changes.geometry;
		s->filterEdits[0].maximum.w = 0;
		for (int i = 0; i < 3; i++) s->filterEdits[1 + i] = changes.earlier[i];
		changes.geometry.minimum.w = 0;
		for (int i = 0; i < 3; i++) changes.earlier[i].minimum.w = 0;
	}
	// Receivers this close to the changed cells lose their reprojection on the publication frame.
	if (changes.geometry.maximum.w > 0) changes.geometry.maximum.w = filterEdits ? 1e-6f : 6.0f;
	// With only point lights (or none), the surface distribution is identical and no
	// diffuse ray can hit an emitter. Keep the cheaper terminal visibility query.
	GiPixelParams traceParams = *p;
	traceParams.control.x &= ~(1u<<20);
	traceParams.conductor.yzw = __builtin_convertvector(g->relayedSun.xyz, simd_float3);
	id<MTLBuffer> moving = p->moving.w > 0 ? mc_dl_frame_buffer() : nil;
	if (!moving) traceParams.moving.w = 0;
	traceParams.movers.z = s->entityHistoryReady && !s->reset && !p->control.w;
	// The memory costs 32 bytes per traced texel, so it exists only once the switch has been used.
	bool remember = (p->control.x & GI_TRY_LIGHT_MEMORY) != 0;
	traceParams.control.x &= ~(GI_TRY_LIGHT_MEMORY | GI_LIGHT_MEMORY_READY);
	for (int i = 0; i < 2; i++)
		if (remember && !s->lightMemory[i])
			s->lightMemory[i] = giPixelTexture(s, MTLPixelFormatRGBA32Uint, s->w, s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
			                                   @"GI remembered visible emitters");
	remember = remember && s->lightMemory[0] && s->lightMemory[1];
	if (remember) traceParams.control.x |= GI_TRY_LIGHT_MEMORY | (s->lightMemoryReady && !s->reset && !p->control.w ? GI_LIGHT_MEMORY_READY : 0);
	if (!g->areaLightCount && traceParams.settings.w > 1.5)
		traceParams.settings.w = 1;
	bool previouslyReused = s->reuse.ready, newEpoch;
	// The deep diffuse cache assumes fixed visibility throughout its epoch.
	bool staticVisibility = !actors->scene && !connected && s->windQuads == 0;
	bool reuse = giReusePrepare(&s->reuse, s->device, s->rayLibrary, cb, g, p, staticVisibility, &newEpoch);
	// A distant donor edit can change the entire visible room. Local voxel
	// reactivity alone cannot reject the reconstructed radiance at its receiver.
	if (previouslyReused != reuse || newEpoch) s->reset = 1;
	// Remembered points are grid-local, so a moved volume starts the memory again. Its epochs follow
	// control.z: a frame number that does not advance would read what its own paths learned (at an
	// epoch start, or after stepping back into an epoch already traced), so that frame starts empty.
	// The deep-bounce cache (GI_HAS_REUSE) learns from the same first hits, which the remembered
	// points crowd towards: the two together brighten a bounce-lit ceiling by 1-3% (flash.h,
	// GI_MEAN_REUSE), so the cache keeps ordinary sampling.
	bool reuseBounces = (p->control.x & GI_TRY_BOUNCE_REUSE) != 0 && !reuse;
	traceParams.control.x &= ~(GI_TRY_BOUNCE_REUSE | GI_BOUNCE_REUSE_READY);
	for (int i = 0; i < 2; i++)
		if (reuseBounces && !s->bounceMemory[i])
			s->bounceMemory[i] = giPixelTexture(s, MTLPixelFormatRGBA32Uint, 2 * s->w, s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
			                                    @"GI remembered bounce hit points");
	reuseBounces = reuseBounces && s->bounceMemory[0] && s->bounceMemory[1];
	simd_int4 bounceOrigin = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2], (int32_t)g->params.info[0]};
	if (reuseBounces)
		traceParams.control.x |= GI_TRY_BOUNCE_REUSE | (s->bounceMemoryReady && !s->reset && !p->control.w &&
		                                                 simd_all(bounceOrigin == s->bounceOrigin) &&
		                                                 (int32_t)(p->control.z - s->bounceFrame) > 0 ? GI_BOUNCE_REUSE_READY : 0);
	s->bounceOrigin = bounceOrigin;
	s->bounceFrame = p->control.z;
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_TRACE, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
    c.label = @"GI per-pixel hardware paths";
	s->environmentReady = giPrepareEnvironment(s,c,p);
	traceParams.environment.w = s->environmentReady;
	[c setTexture:s->environment ?: s->material atIndex:22];
	bool guide = p->sun.w > 0 && g->portalCount && (simd_any(p->sky.xyz > 0) || (p->sun.w > 2.5 && simd_any(p->sun.xyz > 0)));
	id<MTLBuffer> actorArgs = actors->arguments ?: s->emptyActors;
	[c setBuffer:actorArgs offset:0 atIndex:21];
	uint32_t flags = actors->scene ? GI_RAY_ACTORS : 0;
	// A fixed one-path budget removes the sample loop without changing its sequence.
	// Fractional budgets retain the spatially interleaved scheduling in giPathBudget.
	if ((p->control.x & 0x30fu) == 1u) flags |= GI_RAY_SINGLE_PATH;
	if (s->prepareReceiver && p->settings.z > 1.5f && simd_all(p->screen.xy > 1.9f * p->screen.zw) &&
	    simd_all(p->screen.xy <= 4.f * p->screen.zw)) flags |= GI_RAY_PREPARED_RECEIVER;
	bool lightPaths=((p->control.x>>16u)&15u) && p->settings.w>.5f && g->lightCount && (!g->areaLightCount || p->settings.w>1.5f);
	if (lightPaths) flags |= GI_RAY_LIGHT_PATHS;

	if (p->conductor.x>0 && g->relayedSun.w) flags |= GI_RAY_CONDUCTORS;
	if ((flags & GI_RAY_CONDUCTORS) && p->conductor.y > 0 && g->mirrorLights) {
		const uint32_t *counts = g->mirrorLights.contents;
		if (moving || (p->settings.w > .5f && counts[1])) flags |= GI_RAY_MIRROR_POINTS;
	}
	if (reuse) flags |= GI_RAY_REUSE;
	if (remember) flags |= GI_RAY_LIGHT_MEMORY;
	if (reuseBounces) flags |= GI_RAY_BOUNCE_REUSE;
	// Sun mode 3 traces each receiver's window-sun donor in the path kernel; higher modes read the shared cache
	// below, which falls back to mode 3 (and this variant) if its pass cannot run.
	if (guide && p->sun.w > 2.5f && p->sun.w <= 3.5f && simd_any(p->sun.xyz > 0)) flags |= GI_RAY_LIVE_SOLAR;
	uint32_t rayFlags = flags | (guide ? GI_RAY_APERTURES : 0);
	// Compile the extra source connections only when they can sample a path.
	// A failed optional specialization keeps the existing diffuse integrator.
	if (p->control.y > 1 && (p->control.x & (1u<<21)) &&
	    (lightPaths || (guide && p->sun.w > 3.5f && simd_any(p->sun.xyz > 0)))) {
		uint32_t requested = rayFlags | GI_RAY_SECONDARY | (connected ? GI_RAY_DISTANT : 0);
		if (giRayVariant(s, GI_DIFFUSE_KERNEL, requested)) {
			flags |= GI_RAY_SECONDARY;
			rayFlags |= GI_RAY_SECONDARY;
		}
	}
	GiRayPipeline *diffuse = connected ? giRayVariant(s, GI_DIFFUSE_KERNEL, rayFlags | GI_RAY_DISTANT) : NULL;
	if (connected && !diffuse && (flags & GI_RAY_MIRROR_POINTS)) {
		diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,(rayFlags & ~GI_RAY_MIRROR_POINTS) | GI_RAY_DISTANT);
		if (diffuse) flags &= ~GI_RAY_MIRROR_POINTS;
	}
	connected = diffuse != NULL;
	if (connected) {
		GiFarParams region = giPixelFarParams(s, p, g);
		[c setAccelerationStructure:outer->scene atBufferIndex:16];
		[c setBuffer:outer->data offset:0 atIndex:17];
		[c setBytes:&region length:sizeof(region) atIndex:18];
	} else {
		diffuse = giRayVariant(s, GI_DIFFUSE_KERNEL, rayFlags);
		if (!diffuse && reuse) {
			giReuseDiscard(&s->reuse);
			s->reuse.failed = true;
			s->reset = 1;
			flags &= ~GI_RAY_REUSE;
			reuse = false;
			diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags | (guide ? GI_RAY_APERTURES : 0));
		}
		if (!diffuse && (flags & GI_RAY_MIRROR_POINTS)) {
			flags &= ~GI_RAY_MIRROR_POINTS;
			diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags | (guide ? GI_RAY_APERTURES : 0));
		}
		if (!diffuse && guide) diffuse = giRayVariant(s, GI_DIFFUSE_KERNEL, flags);
	}
	if (s->connectedLast != connected) s->reset = 1;
	s->connectedLast = connected;
	if (!diffuse && (flags & GI_RAY_CONDUCTORS)) {
		flags &= ~(GI_RAY_CONDUCTORS|GI_RAY_MIRROR_POINTS);
		diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags | (guide ? GI_RAY_APERTURES : 0));
		if (!diffuse && guide) diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags);
	}
	// A device may reject a complex specialization. Disable both reciprocal
	// camera weights and the source pass together in the simpler variant.
	if (!diffuse && (flags & GI_RAY_LIGHT_PATHS)) {
		flags &= ~GI_RAY_LIGHT_PATHS;
		diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags | (guide ? GI_RAY_APERTURES : 0));
		if (!diffuse && guide) diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags);
	}
	// Keep the same Metal pipeline as the hand appears or disappears. A valid
	// output binding is available even when this dispatch does not write it.
	s->separatedHand = traceParams.moving.w > 1.5f && traceParams.settings.z > 1.5f && traceParams.settings.y != 3 && giFilterBuild(s);
	if (!s->separatedHand && traceParams.moving.w > 1.5f) traceParams.moving.w = 1;
	if (diffuse) s->tracedFlags = diffuse->flags;
	if (!diffuse || !giRayBind(c, cb, diffuse, g->texels, actors->arguments)) {
		[c endEncoding]; [c release];
		return NO;
	}
	giCaptureNotes[GI_NOTE_DIFFUSE] = diffuse->flags;
	if (reuse) {
		[c setBuffer:s->reuse.table offset:0 atIndex:26];
		[c setBuffer:s->reuse.samples offset:0 atIndex:27];
	}
	[c setBuffer:g->details offset:0 atIndex:10];
	[c setBuffer:g->texels offset:0 atIndex:11];
	[c setBuffer:(flags & GI_RAY_MIRROR_POINTS) ? g->mirrorLights : s->emptyActors offset:0 atIndex:23];
	[c useResource:g->texels usage:MTLResourceUsageRead];
	[c setBuffer:g->instances offset:0 atIndex:8];
	for (id<MTLAccelerationStructure> leaf in g->leaves)
		[c useResource:leaf usage:MTLResourceUsageRead];
	if (actors->scene) {
		[c useResource:actors->leaf usage:MTLResourceUsageRead];
		[c useResource:actors->vertices usage:MTLResourceUsageRead];
		for (id<MTLTexture> skin in actors->textures) [c useResource:skin usage:MTLResourceUsageRead];
	}
	[c setAccelerationStructure:actors->scene ?: g->scene atBufferIndex:0];
	[c setBuffer:g->faces offset:0 atIndex:1];
	[c setBuffer:g->cells offset:0 atIndex:2];
	[c setBytes:&traceParams length:sizeof(traceParams) atIndex:3];
	[c setBuffer:g->lights offset:0 atIndex:4];
	[c setBuffer:gpu offset:0 atIndex:5];
	uint32_t tileShift = giLightTileShift(g->params.info[0]);
	simd_uint4 lightCounts = {g->lightCount, (p->settings.w > 1.5 || !g->areaLightCount) ? g->binCount : 0,
	                          g->params.info[0] >> tileShift, tileShift | (g->directionalBins ? 256u : 0u) | (p->settings.w>2.5 ? 512u : 0u) |
	                          (p->settings.w>2.5 && g->localPoints ? 1024u : 0u) | (g->nearPoints && g->areaLightCount < g->lightCount ? 2048u : 0u) |
	                          (p->settings.w>2.5 && g->solePointPanel ? 4096u : 0u) |
	                          (g->nearPoints && g->areaLightCount && g->lightCount > 1 ? 8192u : 0u)};
	[c setBytes:&lightCounts length:sizeof(lightCounts) atIndex:6];
	simd_float2 rasterJitter = !s->reset && !p->control.w && s->denoisedLast == 3
	    ? giFilterJitterMotion(s, p) : (simd_float2){1e6f,1e6f};
	[c setBytes:&rasterJitter length:sizeof(rasterJitter) atIndex:29];
	[c setBuffer:g->lightBins ?: g->lights offset:0 atIndex:12];
	[c setBuffer:g->lightReferences ?: g->lights offset:0 atIndex:13];
	[c setBuffer:g->nearPoints ?: g->lights offset:0 atIndex:28];
	if (g->modelRects) [c setBuffer:g->modelRects offset:0 atIndex:30];
	else {
		simd_uint4 empty = {};
		[c setBytes:&empty length:sizeof(empty) atIndex:30];
	}
	[c setBytes:&changes length:sizeof(changes) atIndex:7];
	[c setBuffer:moving ?: gpu offset:0 atIndex:19];
	[c setBytes:&g->absorbers length:sizeof(g->absorbers) atIndex:14];
	[c setBuffer:g->portals ?: g->cells offset:0 atIndex:15];
	// Small scenes use finer strata to avoid visible early spatial correlation.
	// The complete buffer stays below 16,384 samples for any supported portal count.
	// A failed allocation or PSO keeps exactly the same per-receiver estimator.
	if (guide && traceParams.sun.w > 3.5f && simd_any(p->sun.xyz > 0)) {
		unsigned maximumMode=g->portalCount<=8 ? 6 : g->portalCount<=32 ? 5 : 4;
		unsigned mode=MIN(maximumMode,(unsigned)p->sun.w);
		NSUInteger count=(NSUInteger)g->portalCount << (2u*(mode-1u));
		traceParams.sun.w=mode;
		[c setBytes:&traceParams length:sizeof(traceParams) atIndex:3];
		NSUInteger bytes = count * 2 * sizeof(simd_float4);
		if (s->solarSamples.length < bytes) {
			id<MTLBuffer> storage = [s->device newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
			if (storage) {
				storage.label = @"GI sunlit donor positions and radiance";
				[s->solarSamples release];
				s->solarSamples = storage;
			}
		}
		GiRayPipeline *solar = s->solarSamples.length >= bytes ? giRayVariant(s,GI_SOLAR_KERNEL,flags | (connected ? GI_RAY_DISTANT : 0)) : NULL;
		if (solar && giRayBind(c,cb,solar,g->texels,actors->arguments)) {
			[c setBuffer:s->solarSamples offset:0 atIndex:24];
			[c dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			[c setComputePipelineState:diffuse->pipeline];
			[c setIntersectionFunctionTable:diffuse->table atBufferIndex:9];
		} else {
			// Mode 3 needs the variant that traces donors; without it, no window sun rather than unwritten samples.
			GiRayPipeline *live = giRayVariant(s, GI_DIFFUSE_KERNEL, diffuse->flags | GI_RAY_LIVE_SOLAR);
			if (live && giRayBind(c, cb, live, g->texels, actors->arguments)) {
				diffuse = live;
				s->tracedFlags = diffuse->flags;
				giCaptureNotes[GI_NOTE_DIFFUSE] = diffuse->flags;
				traceParams.sun.w = 3;
			} else {
				traceParams.sun.w = 2;
			}
			[c setBytes:&traceParams length:sizeof(traceParams) atIndex:3];
		}
	}
	[c setBuffer:s->solarSamples ?: g->cells offset:0 atIndex:24];
	// Build 1,024 light subpaths for this frame. Receivers share the first light
	// segment, while the final visibility ray still sees the entire live scene.
	if (flags & GI_RAY_LIGHT_PATHS) {
		if (!s->lightVertices) {
			s->lightVertices=[s->device newBufferWithLength:sizeof(GiLightVertexPoolStorage) options:MTLResourceStorageModePrivate];
			s->lightVertices.label=@"GI light-launched diffuse vertices";
		}
		GiRayPipeline *vertices=s->lightVertices ? giRayVariant(s,GI_LIGHT_KERNEL,diffuse->flags & (GI_RAY_ACTORS | GI_RAY_CONDUCTORS | GI_RAY_APERTURES)) : NULL;
		if (vertices && giRayBind(c,cb,vertices,g->texels,actors->arguments)) {
			[c setBuffer:s->lightVertices offset:0 atIndex:25];
			[c dispatchThreads:MTLSizeMake(1024,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			if (!s->triedSortVertices) {
				s->triedSortVertices=true;
				NSError *error=nil;
				id<MTLFunction> fn=[[s->rayLibrary newFunctionWithName:@"gi_sort_light_vertices"] autorelease];
				if (fn) s->sortVertices=[s->device newComputePipelineStateWithFunction:fn error:&error];
			}
			if (s->sortVertices) {
				traceParams.control.x |= 1u<<20;
				[c setBytes:&traceParams length:sizeof(traceParams) atIndex:3];
				[c setComputePipelineState:s->sortVertices];
				[c dispatchThreadgroups:MTLSizeMake(3,1,1) threadsPerThreadgroup:MTLSizeMake(128,1,1)];
				[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			}
			[c setComputePipelineState:diffuse->pipeline];
			[c setIntersectionFunctionTable:diffuse->table atBufferIndex:9];
		} else {
			traceParams.control.x &= ~(15u<<16u);
			[c setBytes:&traceParams length:sizeof(traceParams) atIndex:3];
		}
	}
	[c setBuffer:s->lightVertices ?: g->cells offset:0 atIndex:25];
	id<MTLTexture> tex[] = {s->material,  s->rasterDepth, depth,    s->raw,  s->diffuse,  s->normal,  s->separatedHand ? s->filter.scratch : s->output,
	                        nil, s->motion,      s->depth, s->mask, s->exposure, s->reactive, s->entityHistory[s->historyRead], s->entityHistory[s->historyRead ^ 1]};
	[c setTextures:tex withRange:NSMakeRange(0, 15)];
	// Unused slots still need a texture of the declared type.
	[c setTexture:remember ? s->lightMemory[s->historyRead] : s->entityHistory[s->historyRead] atIndex:15];
	[c setTexture:remember ? s->lightMemory[s->historyRead ^ 1] : s->entityHistory[s->historyRead ^ 1] atIndex:16];
	[c setTexture:reuseBounces ? s->bounceMemory[s->historyRead] : s->entityHistory[s->historyRead] atIndex:17];
	[c setTexture:reuseBounces ? s->bounceMemory[s->historyRead ^ 1] : s->entityHistory[s->historyRead ^ 1] atIndex:18];
	if (diffuse->flags & GI_RAY_PREPARED_RECEIVER) {
		[c setComputePipelineState:s->prepareReceiver];
		[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeTextures];
		[c setComputePipelineState:diffuse->pipeline];
		[c setIntersectionFunctionTable:diffuse->table atBufferIndex:9];
	}
	[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	if (p->lightDir.w > .5f && mc_gipixel_mirrors(s)) {
		bool requested = p->lightDir.w > 1.5f && p->settings.z > .5f && p->settings.y != 3;
		if (!requested && s->mirrorIrradiance[0])
			giMirrorReleaseHistory(s);
		uint32_t sampleQuarters = 4u * (p->control.x & 15u) + ((p->control.x >> 8u) & 3u);
		uint32_t divisor = s->scaleNumerator == s->scaleDenominator || sampleQuarters >= 6u ? 2u : 4u;
		bool reconstruction = requested && giMirrorHistory(s, divisor);
		GiRayPipeline *mirror =
		    giRayVariant(s, GI_MIRROR_KERNEL, flags | (reconstruction ? GI_RAY_MIRROR_HISTORY : 0));
		if (!mirror && reconstruction) {
			reconstruction = false;
			mirror = giRayVariant(s, GI_MIRROR_KERNEL, flags);
		}
		if (!mirror && (flags & GI_RAY_MIRROR_POINTS))
			mirror = giRayVariant(s, GI_MIRROR_KERNEL, flags & ~GI_RAY_MIRROR_POINTS);
		if (!mirror && (flags & GI_RAY_CONDUCTORS))
			mirror = giRayVariant(s, GI_MIRROR_KERNEL, flags & ~(GI_RAY_CONDUCTORS | GI_RAY_MIRROR_POINTS));
		if (!mirror) {
			mirror = giRayVariant(s, GI_MIRROR_KERNEL, 0);
			[c setAccelerationStructure:g->scene atBufferIndex:0];
		}
		if (!mirror || !giRayBind(c, cb, mirror, g->texels, mirror->actorAlpha ? actors->arguments : nil)) {
			s->mirrorHistoryValid = false;
			[c endEncoding]; [c release];
			return NO;
		}
		giCaptureNotes[GI_NOTE_MIRROR] = mirror->flags;
		[c setTexture:s->replaced atIndex:3];
		[c setBytes:g->params.worldOrigin length:16 atIndex:15];
		if (reconstruction) {
			uint32_t previous = s->mirrorRead;
			bool valid = s->mirrorHistoryValid && s->mirrorSerial == g->serial && !p->control.w && !s->reset &&
			             !giPixelLightingChanged(s, p) && s->mirrorW == s->renderW && s->mirrorH == s->renderH &&
			             s->mirrorDivisor == divisor;
			// Stamp only the pixels that wrote a new irradiance sample. A skipped or
			// non-reflective pixel cannot validate its older slot on a later frame.
			s->mirrorEpoch += 2u;
			GiMirrorDispatch history = {
			    .extent = {(s->renderW + divisor - 1) / divisor, (s->renderH + divisor - 1) / divisor},
			    .epoch = s->mirrorEpoch,
			    .stride = divisor,
			    .valid = valid};
			giMirrorBindings(c, s, previous, &history);
			[c dispatchThreads:MTLSizeMake(history.extent.x, history.extent.y, 1)
			    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
			// The full-resolution pass reads current-frame irradiance written above.
			[c memoryBarrierWithScope:MTLBarrierScopeTextures];
			history.fill = 1;
			giMirrorBindings(c, s, previous ^ 1u, &history);
			s->mirrorRead ^= 1;
			s->mirrorSerial = g->serial;
			s->mirrorW = s->renderW;
			s->mirrorH = s->renderH;
			s->mirrorDivisor = divisor;
		}
		s->mirrorHistoryValid = reconstruction;
		[c dispatchThreads:MTLSizeMake(s->renderW, s->renderH, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	} else if (s->mirrorIrradiance[0]) {
		giMirrorReleaseHistory(s);
	}
	[c endEncoding];
	[c release];
	if (reuse) giReuseMerge(&s->reuse, cb, p->control.z);
    s->historyRead ^= 1;
	s->entityHistoryReady = p->movers.w != 0;
	s->lightMemoryReady = remember;
	s->bounceMemoryReady = reuseBounces;
	return YES;
}

int mc_gipixel_set_far(GiPixel *s, GiFarState *far) {
    if (!s) return 0;
    s->far = far;
    if (!far) { [s->lastFarData release]; s->lastFarData=nil; return 0; }
    if (!s->farTried && s->farFunction) {
        s->farTried = true;
        NSError *error=nil;
        s->farTrace=[s->device newComputePipelineStateWithFunction:s->farFunction error:&error];
        if (!s->farTrace) fprintf(stderr, "[mcopt] Distant GI pipeline: %s\n",error.localizedDescription.UTF8String);
    }
    return s->farTrace && mc_fargi_scene(far);
}
static GiFarParams giPixelFarParams(GiPixel *s, const GiPixelParams *p, GiScene *near) {
    const GiFarScene *far=mc_fargi_scene(s->far);
    if (!far || !s->farTrace) return (GiFarParams){0};
    return (GiFarParams){
        .origin={p->grid.x+(far->worldX-near->params.worldOrigin[0]), p->grid.y-near->params.worldOrigin[1],
                 p->grid.z+(far->worldZ-near->params.worldOrigin[2]), 0},
        .info={far->side,far->side*far->side*(sizeof(GiFarCell)/4),!s->lastFarData ? 2u : (s->lastFarData != far->data),0}
    };
}
static void giPixelFarTrace(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, GiScene *near,
                            id<MTLTexture> depth) {
    const GiFarScene *far=mc_fargi_scene(s->far);
    if (!far || !s->farTrace) return;
    GiFarParams params=giPixelFarParams(s,p,near);
    MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_DISTANT, MTLDispatchTypeSerial) : nil;
    id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc,cb,MTLDispatchTypeSerial);
    c.label=@"GI distant exterior hardware paths";
    [c setComputePipelineState:s->farTrace];
    [c setAccelerationStructure:far->scene atBufferIndex:16];
    [c setBuffer:far->data offset:0 atIndex:17];
    [c setBytes:&params length:sizeof(params) atIndex:18];
    GiPixelParams skyParams = *p;
    skyParams.environment.w = s->environmentReady;
    [c setBytes:&skyParams length:sizeof(skyParams) atIndex:3];
    simd_float2 rasterJitter = giFilterJitterMotion(s, p);
    [c setBytes:&rasterJitter length:sizeof(rasterJitter) atIndex:29];
    [c setTexture:s->environment ?: s->material atIndex:22];
    id<MTLTexture> tex[]={s->material,s->rasterDepth,depth,s->raw,s->diffuse,s->normal,nil,nil,s->motion,nil,s->mask,nil,s->reactive};
    [c setTextures:tex withRange:NSMakeRange(0,13)];
    [c dispatchThreads:MTLSizeMake(s->w,s->h,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    [c endEncoding]; [c release];
    if (s->lastFarData != far->data) {
        [s->lastFarData release]; s->lastFarData=[far->data retain];
    }
}

static id<MTLTexture> giPixelDenoise(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, const GiScene *scene) {
	id<MTLTexture> result = s->raw;
	int method = p->settings.z > .5 && p->settings.y != 3 ? (s->denoiser && p->settings.z < 1.5 ? 2 : 3) : 1;
	s->lastReset = s->reset || p->control.w != 0 || s->denoisedLast != method || giPixelLightingChanged(s, p);
#if GI_HAS_METALFX_DENOISER
	if (@available(macOS 26.0, *)) {
		if (method == 2) {
			id<MTLFXTemporalDenoisedScaler> d = s->denoiser;
			d.colorTexture = s->raw;
			d.depthTexture = s->depth;
			d.motionTexture = s->motion;
			d.diffuseAlbedoTexture = s->diffuse;
			d.specularAlbedoTexture = s->specular;
			d.normalTexture = s->normal;
			d.roughnessTexture = s->roughness;
			d.denoiseStrengthMaskTexture = s->mask;
			d.reactiveMaskTexture = s->reactive;
			d.outputTexture = s->output;
			d.exposureTexture = s->exposure;
			d.preExposure = 1;
			d.depthReversed = YES;
			d.motionVectorScaleX = 1;
			d.motionVectorScaleY = 1;
			// Denoise the current raster grid 1:1. Its full jitter is included in motion. The existing TAA
			// remains responsible for antialiasing/upscaling the composed scene, so no second unjitter occurs.
			d.jitterOffsetX = 0;
			d.jitterOffsetY = 0;
			d.shouldResetHistory = s->lastReset;
			d.worldToViewMatrix = p->view;
			simd_float4x4 projection = p->projection;
			// mcopt stores framebuffer rows in GL order, flipped only at presentation.
			for (int i = 0; i < 4; i++)
				projection.columns[i].y = -projection.columns[i].y;
			d.viewToClipMatrix = projection;
			[d encodeToCommandBuffer:cb];
			result = s->output;
		}
	}
#endif
	if (method == 3 && giFilterEncode(s, cb, p, s->lastReset, scene)) result = s->output;
	s->denoisedLast = result == s->raw ? 1 : method;
	s->reset = 0;
	giSteadyRemember(s, p, !s->hasLighting || s->lastReset);
	s->previousSun = p->sun;
	s->previousSky = p->sky;
	s->previousLightDir = p->lightDir;
	s->hasLighting = 1;
	return result;
}
static id<MTLRenderPipelineState> giCompositePipeline(GiPixel *s, MTLPixelFormat format, bool wet, bool packed) {
	NSNumber *key = @((format << 2) | (packed << 1) | wet);
	id cached = s->composites[key];
	if (cached) return cached == NSNull.null ? nil : cached;
	NSError *error = nil;
	id<MTLFunction> fragment = wet ? s->wetFs : s->fs;
	if (packed) {
		MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
		[constants setConstantValue:&wet type:MTLDataTypeBool atIndex:7];
		[constants setConstantValue:&packed type:MTLDataTypeBool atIndex:12];
		fragment = [[s->rayLibrary newFunctionWithName:@"gi_pixel_compose" constantValues:constants error:&error] autorelease];
	}
	id<MTLRenderPipelineState> pipeline = nil;
	if (fragment) {
		MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
		pd.vertexFunction = s->vs;
		pd.fragmentFunction = fragment;
		pd.colorAttachments[0].pixelFormat = format;
		if (wet) pd.colorAttachments[1].pixelFormat = MTLPixelFormatRG11B10Float;
		pipeline = [[s->device newRenderPipelineStateWithDescriptor:pd error:&error] autorelease];
	}
	if (!pipeline) fprintf(stderr, "[mcopt] GI compose: %s\n", error.localizedDescription.UTF8String);
	s->composites[key] = (id)pipeline ?: NSNull.null;
	return pipeline;
}
static id<MTLRenderPipelineState> giPrepareCompose(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p,
                                                   id<MTLTexture> result, MTLPixelFormat format, bool wet) {
	// A 1:1 ray grid has no spatial reuse. Keep the direct gather there and
	// whenever the optional pipeline or scratch texture is unavailable.
	if (!s->prepareCompose || (s->w == s->renderW && s->h == s->renderH)) return nil;
	id<MTLRenderPipelineState> compose = giCompositePipeline(s, format, wet, true);
	if (!compose) return nil;
	if (!s->composeTapsTried) {
		s->composeTapsTried = true;
		s->composeTaps = giPixelTexture(s, MTLPixelFormatRGBA32Uint, s->w, s->h,
		                               MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI composition samples");
	}
	if (!s->composeTaps) return nil;
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_COMPOSE, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [cb computeCommandEncoderWithDescriptor:timed] : [cb computeCommandEncoder];
	if (!c) return nil;
	c.label = @"GI prepare composition samples";
	[c setComputePipelineState:s->prepareCompose];
	[c setBytes:p length:sizeof(*p) atIndex:0];
	id<MTLTexture> textures[] = {p->settings.y == 3 ? s->raw : result, s->raw, s->diffuse, s->normal, s->depth, s->composeTaps};
	[c setTextures:textures withRange:NSMakeRange(0, 6)];
	[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
	return compose;
}
static void giPixelCompose(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, id<MTLTexture> scene,
                           id<MTLTexture> depth, id<MTLBuffer> gpu, id<MTLRenderPipelineState> compose,
                           id<MTLTexture> result, GiScene *near, bool wet) {
	id<MTLRenderPipelineState> packed = giPrepareCompose(s, cb, p, result, scene.pixelFormat, wet);
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = scene;
	rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	if (wet) {
		rp.colorAttachments[1].texture = s->waterLight;
		rp.colorAttachments[1].loadAction = MTLLoadActionDontCare;
		rp.colorAttachments[1].storeAction = MTLStoreActionStore;
	}
	if (mc_gi_timing_on) mc_gi_time_render(cb, rp, GI_TIME_COMPOSE);
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	r.label = @"GI composite or diagnostic";
	[r setViewport:(MTLViewport){0, 0, s->renderW, s->renderH, 0, 1}];
	[r setRenderPipelineState:packed ?: compose];
	[r setFragmentBytes:p length:sizeof(*p) atIndex:0];
	[r setFragmentBuffer:gpu offset:0 atIndex:1];
	[r setFragmentBuffer:near->cells offset:0 atIndex:2];
	if (near->modelRects) {
		[r setFragmentBuffer:near->modelRects offset:0 atIndex:5];
	} else {
		simd_uint4 empty = {};
		[r setFragmentBytes:&empty length:sizeof(empty) atIndex:5];
	}
    const GiFarScene *far=mc_fargi_scene(s->far);
    GiFarParams params=giPixelFarParams(s,p,near);
    [r setFragmentBuffer:(far ? far->data : near->cells) offset:0 atIndex:3];
    [r setFragmentBytes:&params length:sizeof(params) atIndex:4];
	id<MTLTexture> ins[] = {result, s->raw,    s->material, s->replaced, s->rasterDepth,
	                        depth,  s->normal, s->depth,    s->diffuse};
	[r setFragmentTextures:ins withRange:NSMakeRange(1, 9)];
	if (packed) [r setFragmentTexture:s->composeTaps atIndex:10];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
}
static int giPixelResolve(GiPixel *s, GiState *gi, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                          const GiPixelParams *p) {
	@autoreleasepool {
		if (giCaptureArmed == 1) giCaptureResolve(s, gi, enc, scene, depth, p);
		GiPixelParams packed = *p;
		packed.screen.z = s->w;
		packed.screen.w = s->h;
		if (packed.settings.z > .5 && !s->denoiser) packed.settings.z = 2;
		p = &packed;
		bool wet = gi->current.absorbers.maximum.w != 0 && s->wetFs;
		if (wet && (!s->waterLight || s->waterLight.width != s->allocW || s->waterLight.height != s->allocH)) {
			[s->waterLight release];
			s->waterLight = giPixelTexture(s, MTLPixelFormatRG11B10Float, s->allocW, s->allocH,
			                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, @"GI transported water-bed light");
			wet = s->waterLight != nil;
		}
		id<MTLRenderPipelineState> compose = giCompositePipeline(s, scene.pixelFormat, wet, false);
		if (!compose) return 0;
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		GiScene *g = &gi->current, view;
		s->windQuads = s->windSections = s->windPairs = 0;
		s->windMicros = 0;
		const void *plantFrame = g->windSources.count ? mco_gi_plant_sway() : NULL;
		static const simd_float4 restFrame[15];
		if (!plantFrame && s->lastWind && g->windSources.count)
			plantFrame = restFrame;
		if (plantFrame) {
			uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
			view = *g;
			if (giWindPose(s, &view, p, cb, plantFrame))
				g = &view;
			else {
				s->windFallbacks++;
				s->lastWind = nil;
			}
			s->windMicros = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) * .001;
		} else if (s->windSlots && !g->windSources.count) {
			[s->windSlots release];
			s->windSlots = nil;
			s->lastWind = nil;
			s->windBytes = 0;
		}
		if (!plantFrame)
			s->lastWind = nil;
		id<MTLBuffer> gpu = mc_shade_gpu_buffer();
		if (!gpu)
			return 0;
		GiActorFrame actors = {};
		giActorsBuild(s->actors, g, cb, -p->grid.xyz, &actors);
		s->actorDraws=actors.draws; s->actorQuads=actors.quads;
		s->actorBytes=actors.allocatedBytes; s->actorMicros=actors.buildMicros;
		BOOL traced = giPixelTrace(s, g, enc, cb, p, depth, gpu, &actors, gi->emitterEdit);
		giActorsReleaseFrame(&actors);
		giActorsClear(s->actors);
		if (!traced)
			return 0;
		giPixelFarTrace(s, enc, cb, p, g, depth);
		id<MTLTexture> result = giPixelDenoise(s, cb, p, g);
		giFlickerMeasure(s, cb, result, s->lastReset);
		giPixelCompose(s, cb, p, scene, depth, gpu, compose, result, g, wet);
		currentWaterLight = wet ? s->waterLight : nil;
		if (p->settings.y == 0) giPublishTaaGuides(s, depth, g->cells, g->modelRects, p->grid);
		else giClearTaaGuides();
		return s->denoisedLast;
	}
}

int mc_gipixel_resolve(GiPixel *s, GiState *gi, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                       const GiPixelParams *p) {
	if (!s || !gi || !gi->current.scene || !depth || !scene)
		return 0;
	if (!mc_gi_timing_on) return giPixelResolve(s, gi, enc, scene, depth, p);
	mc_gi_time_begin(s->device, enc);
	int method = 0;
	@try {
		method = giPixelResolve(s, gi, enc, scene, depth, p);
	} @finally {
		mc_gi_time_end(method);
	}
	return method;
}

// Classic transparency shares its logical pass with solid draws. Restore the live attachments
// and renderer state so water refraction, glass and particles consume the lit opaque scene.
int mc_gipixel_resolve_opaque(GiPixel *s, GiState *gi, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                              const GiPixelParams *p) {
	if (!s || !enc || !enc->render || enc->colorCount != 4 || enc->colors[0] != scene || enc->depth != depth ||
	    enc->colors[1] != s->material || enc->colors[2] != s->rasterDepth || enc->colors[3] != s->replaced)
		return -1;
	@try {
		return mc_gipixel_resolve(s, gi, enc, scene, depth, p);
	} @finally {
		if (!enc->render) {
			mc_reopen_why = "after diffuse GI";
			mc_render_reopen(enc);
		}
	}
}
