// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#pragma once
#import "mcmetal.h"
#include <simd/simd.h>
#include <stdatomic.h>
#import <dispatch/dispatch.h>
// Linear reflectance by face (-X,+X,-Y,+Y,-Z,+Z). w=0 means legacy albedo, 1 means face average, >=2 indexes a
// GiDetail. A full-block pack emitter sets emission.w=2 and stores its power scale in sky.w.
// A baked partial model uses sky.z = -(first model face + 1), sky.w = face count.
// A nonemitting, waterlogged partial stores negative RGB medium density and negative fluid height in emission.
// For transparent cells albedo.rgb is optical density. sky.z selects full glass (1), water (2)
// or a pane (3). A pane stores four horizontal connection bits in sky.w and liquid density
// and height in faces[0] when waterlogged.
typedef struct {
	float albedo[4], sky[4], faces[6][4], emission[4];
} GiCell;
typedef struct {
	float dir[4], sun[4], sky[4];
	uint32_t info[4];
	int32_t worldOrigin[4];
} GiParams;
typedef struct {
	simd_float4 position, power, distribution, areaDistribution;
} GiLight;
// Keep emitter sampling and absorption metadata bounded as the traced volume grows.
static inline unsigned giLightTileShift(unsigned side) {
	return side > 64 ? 4 : 3;
}
static inline unsigned giAbsorberBrickShift(unsigned side) {
	return side > 64 ? 3 : 2;
}
// Conditional sampling: choose a light bin from the receiver's tile,
// then an emitter by its flux within that bin. CPU and Metal layouts match.
typedef struct { float cdf, probability; uint32_t first, count; } GiLightBin;
typedef struct { uint32_t index; float cdf; } GiLightReference;
_Static_assert(sizeof(GiLightBin)==16 && sizeof(GiLightReference)==8,"GI light lookup ABI");
typedef struct {
	simd_float4 minimum, maximum;
} GiBox;
typedef struct {
	simd_uint4 info; // Face-buffer offset for each BLAS geometry descriptor.
	simd_float4 origin;
} GiGeometry;
// Affine block-local UVs, untinted linear average, packed ARGB texture range.
// mean.w optionally indexes a two-word header in texels: emissive face CDF and
// conductor material map. All offsets use 1+index; zero means absent.
typedef struct {
	simd_float4 u, v, mean;
	simd_uint4 texture;
} GiDetail;
// Copied into the acceleration structure: alpha tests need only UVs and a texel range.
typedef struct {
	simd_float2 uv[3];
	uint32_t offset;
	uint16_t width, height;
} GiCutout;
_Static_assert(sizeof(GiDetail) == 64, "GI detail ABI");
_Static_assert(sizeof(GiCutout) == 32, "GI cutout ABI");
struct GiChunk;
// Local-cell bounds of edits in an accepted snapshot. minimum.w is the reactive strength; maximum.w requests
// disocclusion.
typedef struct {
	simd_float4 minimum, maximum;
} GiChanges;
// Source bounds in local block coordinates. minimum.w holds the summed
// maximum channel change in source power for the publication.
typedef struct { simd_float4 minimum, maximum; } GiEmitterEdit;
// The same publication's changed emitters one by one: each one's cell (xyz, local) and the luminance of its change in
// source power (w, a face source's times its 4.5). count 5: more than four changed, and GiEmitterEdit's bounds stand
// for them all.
// peak: each one's largest channel change in source power (a face source's times its 4.5), as GiEmitterEdit sums them.
typedef struct { simd_float4 at[4]; int count; float peak[4]; } GiLightEdits;
// Half-open local bounds and a bit for each 4³ brick containing an absorbing block.
typedef struct {
	simd_int4 minimum, maximum;
	uint32_t bricks[128], uniform[128];
} GiAbsorbers;
_Static_assert(sizeof(GiAbsorbers) == 1056, "GI absorption ABI");
typedef struct {
	id<MTLAccelerationStructure> scene;
	id<MTLBuffer> faces, cells, lights, lightBins, lightReferences, portals, instances, instanceDescriptors, details, texels, modelRects, mirrorLights;
	NSArray *leaves, *windSources;
	GiParams params;
	uint32_t lightCount, areaLightCount, binCount, portalCount;
	bool directionalBins, localPoints, solePointPanel;
	id<MTLBuffer> nearPoints;
	uint64_t serial;
	GiChanges changes;
	GiAbsorbers absorbers;
	simd_uint4 relayedSun; // packed mirror bounds, outward normal mask, any exposed conductor
} GiScene;
// The largest local cube contains six sections per axis.
// boxBases and boxDiff: the box revision each section was built over and the cells whose boxes changed (GiChunk).
typedef struct { uint64_t cells[6 * 6 * 6], boxes[6 * 6 * 6], boxBases[6 * 6 * 6]; int8_t boxDiff[6 * 6 * 6][6]; } GiSectionRevisions;
typedef struct GiState {
	Ctx *ctx;
	id<MTLCommandBuffer> job;
	double gpuMs, triangles, bytes;
	int failed;
	GiScene current, pending;
	uint64_t serial;
	struct GiChunk *chunks;
	uint64_t chunkBuilds, chunkReuses, chunkGeometryReuses;
	id<MTLBuffer> details, texels, modelRects;
	NSData *conductorMaterials;
	bool conductorMaterialsReady;
	uint64_t materialRevision;
	dispatch_queue_t prepareQueue;
	atomic_int preparing;
	struct GiState *prepared;
	double prepareMs;
	GiSectionRevisions currentSections, pendingSections;
	GiEmitterEdit emitterEdit, pendingEmitterEdit;
	GiLightEdits lightEdits, pendingLightEdits;
	// mcopt.shade.ptgi.test.fastIntersection (mc_gi_fast_intersection): section structures without swaying plants built
	// after it is set prefer intersection speed over build time (macOS 26 and later). Off by default.
	bool fastIntersection;
#ifdef GI_TEST_STRUCTURES
	// Replay-only measuring aids (tools/shade/gipixelcheck replay, which defines GI_TEST_STRUCTURES; never in the game):
	// testInset n > 0 adds to each section without plants every cube face's triangles again, each cut into n x n, set
	// 0.002 inside its block (more triangles and bytes, the same hits); testCompact compacts each section's structure after
	// its build; testMerge counts what a greedy merge of the unit cube faces into rectangles would leave.
	int testInset;
	bool testCompact, testMerge;
	uint64_t testInsetTriangles, testFaces, testMergeable, testRectsShape, testRectsMaterial;
#endif
} GiState;
// Returns whether the usage exists on this system; sets the switch only then.
int mc_gi_fast_intersection(GiState *s, int on);
_Static_assert(sizeof(GiLight) == 64, "GI emitter ABI");
_Static_assert(sizeof(GiCell) == 144, "GI cell ABI");
_Static_assert(sizeof(GiParams) == 80, "GI parameter ABI");
// Estimators under comparison in play. Each has the same expectation as the one it
// replaces, so switching one needs neither a history reset nor another ray pipeline.
#define GI_TRY_LIGHT_MEMORY (1u << 24) // first-surface light choice remembers which lights were visible
#define GI_LIGHT_MEMORY_READY (1u << 26) // set here, never by the caller: last frame wrote the memory this one reads
#define GI_TRY_BOUNCE_REUSE (1u << 27)  // bounced light reuses what earlier paths found
#define GI_BOUNCE_REUSE_READY (1u << 28) // set here, never by the caller: last frame wrote the state this one reads
#define GI_TRY_FILTER (1u << 29)        // compute filter changes for revealed areas, thin geometry and moving lights
// The second diffuse vertex of a path samples lights as the first does, with the adjacent and local point estimators
// and the antithetic pair (mcopt.shade.ptgi.test.pairedBounceLights). Compiled into the ray pipelines of frames that
// have it on (function constant 48, GI_RAY_SECOND_PAIR in mcgipixel.m).
#define GI_TRY_SECOND_PAIR (1u << 31)
// A test switch read only by the native resolve, never passed to a shader: specular highlights from the sun and placed
// lights on blocks with a built-in surface class (mcopt.shade.ptgi.test.highlights; ptgi_highlights.metal).
#define GI_TEST_HIGHLIGHTS (1u << 12)
// Bit 30 was the fast trace (GI_TRY_FAST_TRACE), now always on: one shared absorption march.
// Not a trial (it changes the image) but a test switch, mcopt.shade.ptgi.test.entityLights: entity lights tagged in the
// moving-light ring keep their direct light out of the compute filter's history (ptgi_emitters.metal, GI_RAY_ENTITY_LIGHTS).
// Bit 13, below the GI_TRY byte (bit 31 is paired bounce lights'): the entity-light check sets it itself; a replay takes
// GI_CONTROL=8192. Like GI_TEST_HIGHLIGHTS (bit 12) no shader reads it; the ray variant flag does.
#define GI_TEST_ENTITY_LIGHTS (1u << 13)
// A test switch read only by the native resolve, cleared before shaders see the word (mcopt.shade.ptgi.test.surfacePaths):
// in a scene with surface emitters, light subpaths start from them alone and connect at the receiver and at its first
// bounce (GI_RAY_SURFACE_PATHS, function constant 56). Fixture: the noise mask 16384, GI_SURFACE_PATHS_ONLY=1.
#define GI_TEST_SURFACE_PATHS (1u << 14)
// A test switch read only by the native resolve, never passed to a shader: the compute filter keeps more light detail
// (mcopt.shade.ptgi.test.detail; function constant 57 of the filter kernels in ptgi_denoise.metal).
// Bit 15: bit 14 on its branch, which the surface light paths already held when the two were merged.
#define GI_TEST_DETAIL (1u << 15)
// A test switch read only by the native resolve, cleared before shaders see the word (mcopt.shade.ptgi.test.bounceReuse):
// each texel chooses among the first-bounce samples that it and nearby texels found this frame, in a pass of its own
// between the trace and the filter (mcgireservoirs.h, GI_RAY_RESERVOIRS, function constant 62). Fixture: the noise mask 1024,
// GI_BOUNCE_REUSE_ONLY=1. Not to be confused with GI_TRY_BOUNCE_REUSE above, the older remembered bounces.
// Bit 10: bit 15 on its branch, which the compute-filter detail switch held when the two were merged.
#define GI_TEST_BOUNCE_RESERVOIRS (1u << 10)
// Another one read only by the native resolve: the compute filter answers a light edit (a lamp placed, removed or
// switched) by each receiver's share of light the edit can account for, with sight of it
// (mcopt.shade.ptgi.test.lightEdits; giPixelTrace, gi_filter_temporal's giLightEditHistory).
#define GI_TEST_LIGHT_EDITS (1u << 11)
// Two more read only by the native resolve and cleared before any shader sees the word. Bit 6: traced light on translucent
// surfaces and particles (mcopt.shade.ptgi.test.translucents): a light volume over the near scene (mcgitranslucent.h,
// ptgi_translucent.metal) that the translucent terrain (function constant 66) and particles read. Bit 7: light through
// leaves (mcopt.shade.ptgi.test.leafLight): the diffuse and volume kernels with function constant 67 (GI_RAY_LEAF_LIGHT).
#define GI_TEST_TRANSLUCENTS (1u << 6)
#define GI_TEST_LEAF_LIGHT (1u << 7)
// Bit 25 (fixture mask 2), once the dropped short rays' bit: a mask that still sets it (GI_TRY=107) now runs many lights.
#define GI_TRY_MANY_LIGHTS (1u << 25)   // direct light resamples several emitter proposals (mcopt.shade.ptgi.test.manyLights)
// Below the GI_TRY_* byte, beside the path-configuration bits: every still texel keeps the one global steady history
// limit instead of one scaled by its own sky and sun share (mcopt.shade.ptgi.perTexelSteadyLimit=false), for comparison.
#define GI_STEADY_GLOBAL (1u << 22)
// Read only by the native code, never by a shader: the global steady history limit follows each frame's change in sky,
// sun and light direction, as before it followed their lag over many frames (mcopt.shade.ptgi.averagedSteadyLimit=false),
// for comparison. The tracer and filter compile the same either way.
#define GI_STEADY_PER_FRAME (1u << 23)
// History lengths at which giSteadyHistoryLimit (mcgifilter.h) remembers the sky, sun and light direction.
enum { GI_STEADY_LENGTHS = 24 };
// Raster and ray stages exchange camera-relative matrices. Only completed scenes are visible.
typedef struct {
	simd_float4x4 invViewProj, prevViewProj, view, projection;
	simd_float4 grid, lightDir, sun, sky; // lightDir.w selects mirrors; sun.w selects guided primary/secondary paths
	simd_uint4 control;   // spp, bounces, frame index, reset; the top byte of x holds GI_TRY_* bits
	simd_float4 screen;   // live width/height, GI width/height (filled by native resolve)
	simd_float4 settings; // strength, debug, denoise requested, lights (0 off / 1 legacy points / 2 surfaces + MIS)
	simd_uint4 movers; // count, upstream motion available, previous guide available, entity receivers enabled
	simd_float4 moverBounds[32 * 3]; // TaaMovers ABI: lower, upper, render-position delta
	simd_float4 moving; // current torch RGB and live light mode (0 empty, 1 other emitters, 2 includes camera-held source)
	simd_float4 environment; // sun axis xz, valid cloud dome, directional sky requested
	simd_float4 conductor;	 // x: authored conductor BSDF weight
} GiPixelParams;
_Static_assert(offsetof(GiPixelParams, movers) == 368, "GI entity motion ABI");
_Static_assert(sizeof(GiPixelParams) == 1968, "GI pixel ABI");
// GPU timing of the GI stages (mcgitiming.h). Stages tag the encoders; values are what mc_gi_timing_read returns.
enum { GI_TIME_TRACE, GI_TIME_DISTANT, GI_TIME_FILTER, GI_TIME_COMPOSE, GI_TIME_MODELS, GI_TIME_PLANTS, GI_TIME_REFLECT, GI_TIME_SHAFTS,
	GI_TIME_GLASS, GI_TIME_GLASS_BLEND, GI_TIME_REFRACT,
	GI_TIME_TRANSLUCENT, // 11: the light volume of mcopt.shade.ptgi.test.translucents (mcgitranslucent.h)
	GI_TIME_CACHE,       // 12: the light cache's resolve and feed (mcopt.shade.ptgi.test.lightCache, mcgicache.h)
	GI_TIME_OTHER,       // 13: the resolve's encoders of no stage above: copies, clears, the glass bricks, the still-water columns
	GI_TIME_GUIDES,      // 14: giPixelBegin's clear of the raster guides, before the world pass (outside the GI span)
	GI_TIME_STAGES };
// REFLECT: the traced water mirror and the rough metals; SHAFTS: the light shafts' march; GLASS and GLASS_BLEND: the traced
// glass mirror and its blend into clear glass; REFRACT: the refracted view through water (test switches).
// ShadeGiTimings.VALUES follows GI_TIMING_VALUES.
enum { GI_TIMING_TOTAL, GI_TIMING_TRACE, GI_TIMING_DISTANT, GI_TIMING_DENOISE, GI_TIMING_COMPOSE, GI_TIMING_REFIT,
	GI_TIMING_BUILDS, GI_TIMING_JOBS, GI_TIMING_REFLECT, GI_TIMING_SHAFTS, GI_TIMING_GLASS, GI_TIMING_GLASS_BLEND, GI_TIMING_REFRACT,
	GI_TIMING_TRANSLUCENT, // 13: GI_TIME_TRANSLUCENT
	GI_TIMING_CACHE,       // 14: GI_TIME_CACHE
	GI_TIMING_OTHER,       // 15: GI_TIME_OTHER
	GI_TIMING_GUIDES,      // 16: GI_TIME_GUIDES (not in TOTAL: it runs before the world pass)
	GI_TIMING_WAIT,        // 17: time in the span before the trace's first encoder that no stamped GI encoder covers
	GI_TIMING_GAPS,        // 18: the same from the trace's start to the span's end
	GI_TIMING_OVERLAP,     // 19: the stages' sum less the time covered by their union (stages that ran at once)
	GI_TIMING_VALUES };
extern int mc_gi_timing_on;
void mc_gi_timing_enable(int on);
int mc_gi_timing_read(float *out, int count);
void mc_gi_time_begin(id<MTLDevice> device, Enc *enc);
void mc_gi_time_end(int method);
void mc_gi_time_denoiser(void);
void mc_gi_time_job(id<MTLCommandBuffer> job);
// nil (or rp left alone) when this frame is not timed: the caller then makes its encoder as it always has.
MTLComputePassDescriptor *mc_gi_time_compute(id<MTLCommandBuffer> cb, int stage, MTLDispatchType type);
MTLAccelerationStructurePassDescriptor *mc_gi_time_structure(id<MTLCommandBuffer> cb, int stage);
void mc_gi_time_render(id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *rp, int stage);
MTLBlitPassDescriptor *mc_gi_time_blit(id<MTLCommandBuffer> cb, int stage);
// giPixelBegin: the frame's stamps start with the guide clear (mc_gi_time_begin then continues the same slot).
void mc_gi_time_open(id<MTLDevice> device, Enc *enc);
// An encoder of GI_TIME_OTHER, stamped while timing (the same encoder otherwise).
static inline id<MTLBlitCommandEncoder> giOtherBlit(id<MTLCommandBuffer> cb) {
	MTLBlitPassDescriptor *d = mc_gi_timing_on ? mc_gi_time_blit(cb, GI_TIME_OTHER) : nil;
	return d ? [cb blitCommandEncoderWithDescriptor:d] : [cb blitCommandEncoder];
}
static inline id<MTLComputeCommandEncoder> giOtherCompute(id<MTLCommandBuffer> cb) {
	MTLComputePassDescriptor *d = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_OTHER, MTLDispatchTypeSerial) : nil;
	return d ? [cb computeCommandEncoderWithDescriptor:d] : [cb computeCommandEncoder];
}
