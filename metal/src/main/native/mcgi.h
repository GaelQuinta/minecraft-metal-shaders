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
} GiState;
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
// Bit 30 was the fast trace (GI_TRY_FAST_TRACE), now always on: one shared absorption march.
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
enum { GI_TIME_TRACE, GI_TIME_DISTANT, GI_TIME_FILTER, GI_TIME_COMPOSE, GI_TIME_MODELS, GI_TIME_PLANTS, GI_TIME_STAGES };
enum { GI_TIMING_TOTAL, GI_TIMING_TRACE, GI_TIMING_DISTANT, GI_TIMING_DENOISE, GI_TIMING_COMPOSE, GI_TIMING_REFIT,
	GI_TIMING_BUILDS, GI_TIMING_JOBS, GI_TIMING_VALUES };
extern int mc_gi_timing_on;
void mc_gi_timing_enable(int on);
int mc_gi_timing_read(float *out, int count);
void mc_gi_time_begin(id<MTLDevice> device, Enc *enc);
void mc_gi_time_end(int method);
void mc_gi_time_job(id<MTLCommandBuffer> job);
// nil (or rp left alone) when this frame is not timed: the caller then makes its encoder as it always has.
MTLComputePassDescriptor *mc_gi_time_compute(id<MTLCommandBuffer> cb, int stage, MTLDispatchType type);
MTLAccelerationStructurePassDescriptor *mc_gi_time_structure(id<MTLCommandBuffer> cb, int stage);
void mc_gi_time_render(id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *rp, int stage);
