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
#include <os/lock.h>

#import "mcgireuse.h"

// The ray-variant flags (GI_RAY_* below): 64 bits, as the 32-bit word filled up.
typedef uint64_t GiRayFlags;
typedef struct {
	id<MTLComputePipelineState> pipeline;
	GiRayFlags flags;
	id<MTLFunctionHandle> alpha, actorAlpha;
	id<MTLIntersectionFunctionTable> table;
	id<MTLBuffer> texels, actors;
} GiRayPipeline;
enum : GiRayFlags {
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
	GI_RAY_LIVE_SOLAR = 1u << 15, // window sun mode 3: each receiver traces its own donor point
	GI_RAY_SECOND_PAIR = 1u << 17, // GI_TRY_SECOND_PAIR is on: function constant 48
	GI_RAY_ENTITY_LIGHTS = 1u << 30, // GI_TEST_ENTITY_LIGHTS is on: function constant 47 (not 30, which no constant uses), set only then
	GI_RAY_MANY_LIGHTS = 1u << 18, // GI_TRY_MANY_LIGHTS: resampled emitter proposals, function constant 53
	GI_RAY_SURFACE_PATHS = 1u << 20, // GI_TEST_SURFACE_PATHS: light subpaths from surface emitters only, function constant 56, set only then
	GI_RAY_RESERVOIRS = 1u << 23, // GI_TEST_BOUNCE_RESERVOIRS: the path kernel hands its bounce sample to the reuse pass, function constant 62, set only then
	// Flags 0-16 are their own function constant index (the list in giRayBuildVariant); 17 and up name theirs above.
	GI_RAY_NO_ABSORBERS = 1u << 16, // the scene has no glass or water: the absorption march is compiled out
	GI_RAY_REFLECT_PLAYER = 1u << 19, // the water and glass mirrors bind the player structure: function constant 49
	// mcopt.shade.ptgi.test.reflections.mobs: the water and glass mirrors bind the frame's entity triangles (giPixelMirrorActors),
	// function constant 73
	GI_RAY_REFLECT_ACTORS = 1u << 27,
	GI_RAY_MATERIALS = 1u << 21, // mcopt.shade.ptgi.test.materials, set by giRayCompileVariant and giRayAsync while on: function constant 58
	// A dimension without sky light under mcopt.shade.ptgi.test.dimensions (sky.w 2): function constant 59
	GI_RAY_DIMENSIONS = 1u << 22,
	// mcopt.shade.ptgi.test.look.cloudSun (mcgilook.h): the author's cloud shadow on the sun at path vertices, function constant 55
	GI_RAY_LOOK_CLOUD_SUN = 1u << 24,
	// mcopt.shade.ptgi.test.refraction with water in the volume: the diffuse trace bends the sun at vertices under still
	// water (ptgi_refraction.metal), function constant 64, set only then
	GI_RAY_REFRACT_LIGHT = 1u << 25,
	// mcopt.shade.ptgi.test.leafLight (GI_TEST_LEAF_LIGHT): light through leaves in the diffuse and translucent-volume paths,
	// function constant 67 (ptgi.metal GI_LEAF_LIGHT), set only then
	GI_RAY_LEAF_LIGHT = 1u << 28,
	// mcopt.shade.ptgi.test.youngPaths (mcgiyoung.h): more paths on young texels, function constant 71, and settled texels
	// skipping every other frame, function constant 72 (the compute filter's temporal kernel takes 72 as well); set only then
	GI_RAY_YOUNG_PATHS = 1u << 29,
	GI_RAY_YOUNG_SKIP = 1u << 12,
	// mcopt.shade.ptgi.test.reflections.history: the water and glass mirrors' kernels also write each texel's hit for their
	// history (giMirrorHistory), function constant 120, set only then (not 7, which the list in giRayBuildVariant leaves
	// out: constant 7 is composition's water-light store)
	GI_RAY_MIRROR_HITS = 1u << 7,
	// mcopt.shade.ptgi.test.lightCache (mcgicache.h): the diffuse trace deposits into the light cache (function constant 75)
	// and the polished, water and glass mirrors and the rough reflections read it (constant 76), set only then
	GI_RAY_LIGHT_CACHE = 1ull << 32,
	// mcopt.shade.ptgi.test.lightCache.bounce (mcgicache.h): the diffuse trace's first-bounce vertices read the cache's bounce
	// part (function constant 77), set only then and only with GI_RAY_LIGHT_CACHE
	GI_RAY_LIGHT_CACHE_BOUNCE = 1ull << 33,
	// mcopt.shade.ptgi.test.bounceScale (mcgibounce.h): the path kernel's direct pass (function constant 79, also the bounce
	// sample reuse pass's lattice-aware variant) and its bounce pass (80)
	GI_RAY_BOUNCE_SPLIT = 1ull << 34,
	GI_RAY_BOUNCE_PASS = 1ull << 35,
	// mcopt.shade.ptgi.test.entityShade (mc_gipixel_entity_shade, the option "Fast player shadows", off by default): the path
	// kernel shortens the history by the share of a receiver's light that a moving body's shadow from a nearby placed light
	// changed (ptgi_pixel.metal GI_ACTOR_SHADE, function constant 140, giActorShadeMovers), set only with traced entities and
	// their history
	GI_RAY_ACTOR_SHADE = 1ull << 36,
	// mcopt.shade.ptgi.test.playerFeet (mc_gipixel_player_feet, on by default): in first person, rays leaving from under the
	// player's feet pass through its model (the entity cutout built with function constant 141, gi_entity_cutout), set only
	// with the model in the trace
	GI_RAY_PLAYER_FEET = 1ull << 37,
	// Above every flag, moved with a new highest one: a remembered record with a flag from here up is dropped (mcgihold.h)
	GI_RAY_FLAGS_END = GI_RAY_PLAYER_FEET << 1
};
typedef enum { GI_DIFFUSE_KERNEL, GI_MIRROR_KERNEL, GI_SOLAR_KERNEL, GI_LIGHT_KERNEL, GI_HIGHLIGHT_KERNEL, GI_SHAFT_KERNEL, GI_ROUGH_KERNEL, GI_WATER_KERNEL, GI_WATER_LIGHT_KERNEL, GI_WATER_RESOLVE_KERNEL,
	GI_GLASS_KERNEL, GI_GLASS_LIGHT_KERNEL, GI_RESERVOIR_KERNEL, GI_RESERVOIR_HISTORY_KERNEL, GI_REFRACT_KERNEL, GI_TRANSLUCENT_KERNEL, GI_CACHE_KERNEL } GiRayKernel;
typedef struct GiRayVariant {
	struct GiRayVariant *next;
	GiRayPipeline ray;
	GiRayKernel kernel;
	GiRayFlags flags;
	atomic_bool ready; // set once compiled: at once on the render thread, or by the worker that built it (giRayAsync)
	bool neighbors; // the game: its scene neighbours were started (giHoldNeighbors, mcgihold.h)
	uint32_t movingNeighbors; // the game: the moving-light scene bits its neighbour was started with (giHoldNeighbors)
	uint64_t askedNs; // the game: when a worker was given it (giRayStartQos), for the wait ledger (mc_gipixel_waited)
} GiRayVariant;
// Render-thread stalls on ray pipelines (mc_gipixel_stalls): compiles done in the frame that needed them, and waits for a
// worker's compile of the same record, with their total and longest time. Render thread only.
static uint32_t giStallCount;
static double giStallMs, giStallWorst;
static __thread bool giPreparing; // the preparation worker's compiles are no stall
static __thread bool giWarmPrep; // throwaway preparation, captured before dispatching work to other threads
static inline bool giWarmStop(bool probe); // mcgiwarm.h
static void giStall(uint64_t start) {
	if (giPreparing) return;
	double ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) * 1e-6;
	giStallCount++;
	giStallMs += ms;
	if (ms > giStallWorst) giStallWorst = ms;
}
// {count, total ms, longest ms} since the last call.
void mc_gipixel_stalls(double *out) {
	out[0] = giStallCount;
	out[1] = giStallMs;
	out[2] = giStallWorst;
	giStallCount = 0;
	giStallMs = giStallWorst = 0;
}
typedef struct {
	id<MTLFunction> temporalFunction, spatialFunction;
	id<MTLComputePipelineState> temporal, spatial;
	// GI_TEST_DETAIL: the same two kernels with function constant 57 set, compiled on the first frame that asks for them.
	id<MTLComputePipelineState> temporalDetail, spatialDetail;
	bool detailTried;
	// mcopt.shade.ptgi.test.youngClamp: the temporal kernel with function constant 52 set, without and with 57, the two
	// kernels that share out lone bright paths and their images (giFilterYoung).
	id<MTLComputePipelineState> temporalYoung[2], youngExcess;
	id<MTLTexture> youngExcessImage, youngTiles; // (youngTiles: mc_gipixel_young_tiles)
	bool youngTried[2], youngKernelsTried;
	// mcopt.shade.ptgi.test.youngPrior and youngPaths (mcgiyoung.h): the temporal kernel by the four switches that specialise
	// it (giYoungTemporal: 1 detail, 2 young clamp, 4 the prior, constant 78, 8 the skip, constant 72, 16 the prior read from
	// an image, constant 74, the fixtures' only), gi_young_excess with
	// 72, and the image the prior's blend is written to for the first spatial step.
	id<MTLComputePipelineState> temporalVariant[32], youngExcessSkip;
	bool temporalVariantTried[32], youngExcessSkipTried;
	id<MTLTexture> priorShown;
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
// A planar mirror's history (giMirrorHistoryEncode): each texel's hit and its averaged light, two of each, and the frame
// they belong to.
typedef struct {
	id<MTLTexture> hits[2], kept[2];
	int read;
	bool valid;
	simd_float4x4 steady; // that frame's unjittered view-projection
	simd_float4 grid;     // its grid corner relative to the camera
	int32_t origin[4];    // its world origin and side
	uint64_t serial;
	uint32_t light[4];    // how its hits were lit (paths, on-screen reads, the glass sky pass, the player's look)
} GiMirrorHistory;
typedef struct {
	GiComputeFilter filter;
	id<MTLDevice> device;
	GiRayVariant *variants;
	dispatch_group_t building; // GI_RAY_NO_ABSORBERS records still compiling
	GiRayFlags tracedFlags;    // the diffuse variant of the last trace
	id<MTLLibrary> rayLibrary;
	id<MTLFunction> cutout, actorCutout, actorCutoutFeet;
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
	// The local player's model for reflection rays (mc_gipixel_player_set), built in giPixelResolve and released at its end.
	GiPlayer *player;
	GiPlayerFrame playerFrame;
	uint32_t playerDraws, playerQuads, playerBytes, playerMicros;
	bool playerMeasure;
	uint32_t playerLook; // mc_gipixel_player_look; bits 0-1 go to GiReflectFrame.player
	// mcopt.shade.ptgi.test.playerSun (look bit 6): the player's sun shadow traced in first person (giPixelPlayerSun)
	id<MTLComputePipelineState> playerSunPipeline;
	id<MTLTexture> playerSun;
	float playerSunShape[3]; // mc_gipixel_player_sun: the author's sun radius (tan), least blur (blocks), blocks per texel
	simd_float3 playerSunLo, playerSunHi; // the model's box this frame
	bool playerSunBox, playerSunDrawn;
	uint32_t playerSunFrame;
	// mcopt.shade.ptgi.test.plantGround (mc_gipixel_plant_ground): untraced plants take their ground's traced light
	// (giPixelPlantGround), into a half-size image composition reads (moverBounds[78].w 1)
	id<MTLComputePipelineState> plantGroundPipeline;
	id<MTLTexture> plantGround;
	bool plantGroundOn, plantGroundDrawn;
	simd_int4 plantGroundGrid; // the grid (world corner, side) its image's ground keys (grid-local cell indices) were written in
	uint32_t plantGroundFrame; // the light cache's frame the pass last ran on
	uint32_t playerLightQuads; // recorded into the GI actors this frame (mcopt.shade.ptgi.test.playerInLight)
	bool actorShade; // mc_gipixel_entity_shade: GI_RAY_ACTOR_SHADE
	bool playerFeet; // mc_gipixel_player_feet: GI_RAY_PLAYER_FEET
	uint64_t actorShadeHash; // the player's model and camera offset last frame, to tell whether it moved (giActorShadeMovers)
	simd_float3 actorShadeGrid, actorShadeLo, actorShadeHi, actorShadePrevLo, actorShadePrevHi; // its box this frame and last
	bool actorShadeMoved;
	// mcopt.shade.ptgi.test.reflections.mobs (mc_gipixel_reflection_actors), and the frame's entities kept for the mirrors
	// from the trace to the end of giPixelResolve: set only while the switch is on, the water mirror runs and some entity
	// besides the player's own model was recorded (giPixelMirrorActors).
	bool reflectionActors;
	GiActorFrame mirrorActors;
	id<MTLFunction> vs, fs, wetFs;
	id<MTLComputePipelineState> farTrace, farTraceCloud; // farTraceCloud: with function constant 55 (look.cloudSun)
	bool farCloudTried;
	atomic_bool farCloudReady; // farTraceCloud built (by a worker in the game, at once in fixtures)
	bool farTried;
	id<MTLFunction> farFunction;
	GiFarState *far;
	id<MTLBuffer> lastFarData;
	id<MTLComputePipelineState> environmentPipeline, sortVertices;
	bool triedSortVertices;
	id<MTLTexture> environment;
	bool environmentReady, connectedLast;
	// mcopt.shade.ptgi.test.look.cloudSun (mcgilook.h): the frame's packed ShadeLook for the author's cloud shadow at each vertex
	bool cloudSunOn;
	bool lookEmitters; // mcopt.shade.ptgi.test.look.emitters: compose keeps the raster's own colour on emitting cube faces
	uint8_t cloudSunLook[1536];
	uint32_t cloudSunLookSize;
	struct GiComposeVariant *composites; // giComposeVariant's records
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
	// mcopt.shade.ptgi.test.metalfxEnergy (mcgimetalfxenergy.h): the tiles' running means, built only while it is on
	bool energyOn;
	id<MTLComputePipelineState> energyTilesPipeline, energyApplyPipeline;
	id<MTLBuffer> energyTiles;
	// The MetalFX upscale trial (mcgimetalfxupscale.h, replay only): the feed asked for and the one allocated (0 off)
	int upscaleWanted, upscaleAllocated, upscaleW, upscaleH;
	bool upscaleComposed, upscaleJitterSet; // this frame composes from the upscaled image; the jitter is overridden
	float upscaleJitter[2], upscaleOffset[2];
	id<MTLTexture> upscaled, unlit, white;
	id<MTLComputePipelineState> unlitPipeline;
	int lightMemoryReady;
	// GI_TRY_BOUNCE_REUSE: per-texel remembered secondary hit points in grid-local coordinates, the
	// sampling and the learning memory side by side (64 bytes per traced texel over both textures).
	id<MTLTexture> bounceMemory[2];
	int bounceMemoryReady;
	simd_int4 bounceOrigin;
	uint32_t bounceFrame; // control.z of the last frame traced with it
	id<MTLTexture> mirrorIrradiance[2], mirrorKeys[2];
	// GI_TEST_HIGHLIGHTS: this frame's highlights (world raster) and each 8-block tile's nearest lights, made on first use.
	id<MTLTexture> highlights;
	id<MTLBuffer> highlightSlots;
	id<MTLComputePipelineState> highlightLights;
	bool highlightTried, highlightsWanted, highlightsDrawn;
	bool detailWanted; // GI_TEST_DETAIL in this frame's control word (giFilterEncode)
	float youngClamp; // mc_gipixel_young_clamp: the strength, 0 off (giFilterEncode)
	bool youngTilesOff; // mc_gipixel_young_tiles: the temporal pass gathers the young shares everywhere (mcgifilter.h)
	// mcgiyoung.h. youngPrior: mc_gipixel_young_prior, the prior's weight in frames, 0 off; priorVolume this frame's light
	// volume for it (not retained), priorWarm the volume's warm-up frames left (of priorWarmFrames). youngPaths: mc_gipixel_young_paths, bit 0
	// more paths on young texels, bit 1 settled ones skip every other frame; youngSchedule the ray flags the trace used for
	// it, youngTally what it did at each texel (the paths in bits 0-5, valid 64, young 128), for the fixtures.
	float youngPrior;
	id<MTLTexture> priorVolume, priorImage; // (priorImage: mc_gipixel_young_prior_image, the fixtures' only, not retained)
	int priorWarm, priorWarmFrames;
	uint32_t youngPaths, youngSchedule;
	GiRayFlags youngLastFlags; // the game: the last traced frame's diffuse flags, for the young schedule's stand-in (giPixelTrace)
	id<MTLTexture> youngTally;
	// youngResized: giPixelBegin's dynamic-resolution resize, seen by the next schedule; youngQuiet the frames left after
	// it without the added paths, youngQuieted this frame is one of them (giYoungSchedule).
	bool youngResized, youngQuieted;
	// mcopt.shade.ptgi.test.youngPaths.budget (mcgiyoung.h): the share, the counts' ring and its kernel (built with the tracer).
	float youngBudget;
	// mcopt.shade.ptgi.test.lampEditReach (on by default): a lamp edit restarts receivers more than GI_LAMP_EDIT_NEAR blocks
	// from it only where they see the lamp (ptgi_pixel.metal, emitterReject).
	bool lampEditReach;
	id<MTLBuffer> youngCounts[3];
	int youngCountFrame;
	id<MTLComputePipelineState> youngCount;
	int youngQuiet;
	bool lightEditsWanted; // GI_TEST_LIGHT_EDITS in this frame's control word (giPixelTrace)
	// The last light edit's cells and the frames since, to tell a lamp on a clock from one switched once.
	simd_float4 lightEditCells[4];
	int lightEditCount, lightEditAge;
	uint64_t mirrorSerial;
	int32_t mirrorOrigin[4]; // the volume the polished mirrors' history was traced in: world origin and side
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
	// From 4 on the light edits of a publication frame (GI_TEST_LIGHT_EDITS): minimum.w 1, or 2 for lamps that switched
	// a moment ago too, maximum.w the change in source power.
	GiChanges filterEdits[8];
	simd_float2 previousComputeJitter;
	uint32_t separatedHand;
	unsigned sustainedGuideExcess, sustainedGuideGrowth;
	// mcopt.shade.ptgi.test.reflections (mc_gipixel_reflections): the traced water mirror, which exists only while on.
	id<MTLTexture> waterReflection;
	// Its corner cache (ptgi_water_reflections.metal): hash table, listed texels and their count, paths per corner.
	id<MTLBuffer> reflectCorners, reflectPending, reflectCount, reflectPaths;
	uint32_t reflectPendingCapacity; // the listed texels reflectPending holds (giReflectCacheEnsure)
	bool reflections;
	// mcopt.shade.ptgi.test.refraction (mc_gipixel_refraction): the refracted view through water (ptgi_water_refraction.metal,
	// its texture exists only while on) and the refracted sun in the diffuse trace (GI_RAY_REFRACT_LIGHT).
	// mcopt.shade.ptgi.test.caustics (mc_gipixel_caustics): the water shader's caustics variant (constant 65), no GI state.
	id<MTLTexture> waterRefraction;
	bool refraction, caustics;
	// Its still water above each column (gi_water_columns, ptgi_refraction.metal) for the raster's sun under water
	// (terrain_own.metal constant 70), built for waterColumnsSerial.
	id<MTLComputePipelineState> waterColumnsPipeline;
	id<MTLTexture> waterColumns;
	uint64_t waterColumnsSerial;
	simd_float4 waterColumnsOrigin;
	// A test's override of how the mirror lights its hits (mc_gipixel_reflection_light); unset, the game's defaults.
	bool reflectionLightSet, reflectionOnScreen;
	uint32_t reflectionPaths;
	struct GiReference *reference; // mcgireference.h, only while mcopt.shade.ptgi.test.reference is on
	struct GiReservoirs *reservoirs; // mcgireservoirs.h, only once mcopt.shade.ptgi.test.bounceReuse has been on
	// mcopt.shade.ptgi.test.shafts (mcgishafts.h): the traced sun visibility the mod's volumetric light reads, only while on.
	id<MTLTexture> shaftVolume;
	simd_int4 shaftOrigin;   // the near grid's world corner and size when the volume was last refilled whole
	simd_float4 shaftCorner; // this frame's volume corner relative to the camera
	uint32_t shaftPhase;
	bool shafts;
	// mcopt.shade.ptgi.test.translucents (mcgitranslucent.h): the light volume for translucent surfaces and particles and the
	// count of estimates behind each texel, only while on; light through leaves (GI_TEST_LEAF_LIGHT) for the trace's variant.
	id<MTLTexture> translucentLight, translucentCount, translucentSpare[2]; // (the spare pair takes a moved volume)
	simd_int4 translucentWorld; // the volume's world corner (w its side); it follows the camera, the grid's corner apart
	uint32_t translucentFrame;
	bool translucents, leafLight, translucentLeaves, translucentSurfaces; // (translucentSurfaces: mcgiyoung.h's prior alone)
	bool paneLight; // mcopt.shade.ptgi.test.paneLight (mc_gipixel_pane_light): the volume for glass faces alone
	bool handLight; // mcopt.shade.handInScene (mc_gipixel_pane_light 2): the volume for the first-person hand too
	float handReach; // (mc_gipixel_hand_reach) with handLight: the texels within this many blocks of the camera, 0 every texel
	bool translucentNear; // the volume last kept only the texels near glass and the camera (mcgitranslucent.h, bit 3)
	float leafTransmit, translucentLeafShare; // (the share as set, and as the volume's estimates last used it)
	uint64_t translucentSerial; // the scene publication the volume last saw (its changed lamps restart texels once)
	// mcopt.shade.ptgi.test.farRange (mc_gipixel_far_range): the band where the near scene hands over to the distant terrain
	// (ptgi_far_band.metal). Its pipeline is made the first time the switch is on.
	bool farRange, farBandTried;
	float farBandWidth;
	// mcopt.shade.ptgi.test.edgeFade (mc_gipixel_edge_fade): composition's fade to the raster's light over the near cube's last
	// blocks, in blocks (0 off), while no distant terrain is traced
	float edgeFade;
	id<MTLFunction> farBandFunction;
	id<MTLComputePipelineState> farBand;
	// mcopt.shade.ptgi.test.roughReflections (mcgirough.h): rough-metal reflections, which exist only while on.
	struct GiRough *rough;
	bool roughReflections;
	uint32_t roughDebug;
	// mcopt.shade.ptgi.test.materials (mc_gipixel_materials): built-in surfaces in the rough passes, the highlights' skip of
	// the classes they cover, and the composition of built-in emission masks; function constant 58 in those pipelines.
	bool materials;
	// mcopt.shade.ptgi.test.reflections.glass under the switch above (mc_gipixel_glass_reflections): the traced glass mirror
	// (ptgi_glass_reflections.metal) and its blend into clear glass, which exist only while both are on.
	id<MTLTexture> glassReflection, glassInfo;
	id<MTLRenderPipelineState> glassBlend;
	MTLPixelFormat glassBlendFormat;
	// mcopt.shade.ptgi.test.refraction with the glass mirror: the blend's slab-shifted variant (function constant 69), built
	// off the render thread (giGlassRefractReady), and its copy of the frame to read behind the glass.
	id<MTLRenderPipelineState> glassBlendRefract;
	MTLPixelFormat glassRefractFormat;
	atomic_int glassRefractState; // 0 none, 1 building, 2 built (or failed: glassBlendRefract nil)
	id<MTLTexture> glassBehind;
	// The scene's glass bricks (gi_glass_bricks): count in word 0, then a bit per brick; built for glassBrickSerial and
	// read back (glassBrickCount, -1 until glassBrickJob completes) so a scene without glass skips the pass.
	id<MTLBuffer> glassBricks;
	id<MTLBuffer> glassKinds; // the glass kinds by block state id (mc_gipixel_glass_ids), as of glassKindsGeneration
	uint32_t glassKindsGeneration;
	id<MTLBuffer> glassThrough; // what a mirror ray keeps through each stained glass (mc_gipixel_glass_blend), as of glassThroughGeneration
	uint32_t glassThroughGeneration;
	uint32_t glassLeast; // the least glass reflectance in percent (mc_gipixel_glass_strength; 0 physical)
	// mcopt.shade.ptgi.test.reflections.glassScale (mc_gipixel_glass_scale): 2 traces the glass mirror over half the trace
	// grid into glassHalf and its face codes, which gi_glass_upsample brings to the trace grid; 1 (and anything else) as before.
	uint32_t glassScale;
	id<MTLTexture> glassHalf, glassHalfInfo, glassHalfHits;
	id<MTLComputePipelineState> glassUpsample, glassUpsampleHits; // (the second with the history: it writes each texel's hit)
	// The glass mirror's corner light sized by the claimed slots (gi_glass_corner_list, gi_glass_corner_sizes): the list of
	// claimed slots and the count with the light and resolve passes' indirect sizes.
	id<MTLComputePipelineState> glassCornerList, glassCornerSizes;
	id<MTLBuffer> glassList, glassListed;
	id<MTLComputePipelineState> glassBricksPipeline;
	// mcopt.shade.ptgi.test.reflections.glassSky (mc_gipixel_glass_sky): the author's sky where a mirrored ray leaves the
	// traced volume, a pass of the water module's library built in Java (ptgi_glass_sky.metal), and its indirect draw's
	// arguments (no vertices unless the mirror kernel found such a ray this frame).
	id<MTLRenderPipelineState> glassSky;
	id<MTLBuffer> glassSkyDraw;
	id<MTLCommandBuffer> glassBrickJob;
	// mcopt.shade.ptgi.test.reflections.history (mc_gipixel_mirror_history): the water and glass mirrors' histories
	// (giMirrorHistoryEncode), each over the grid its mirror is traced at, and their passes.
	uint32_t mirrorHistoryFrames; // the most frames a texel averages; 0 off
	GiMirrorHistory glassHistory, waterHistory;
	id<MTLComputePipelineState> glassHistoryPipeline, waterHistoryPipeline, mirrorApplyPipeline;
	float glassSample[2]; // test aid (mc_gipixel_glass_sample): the mirrors' rays moved within their texel
	uint64_t glassBrickSerial;
	int64_t glassBrickCount;
	int glassBrickSide;
	uint32_t glassBrickIds;
	bool glass;
	// The game's pipeline builds (mcgihold.h; fixtures compile at once, GI_RAY_SYNC): a pipeline this frame needs is still
	// compiling on a worker, so the frame is not drawn; the switches as set (the setters) and the hold's state.
	bool framePending;
	uint32_t sceneHeld; // scene bits this frame draws without (giHoldScene): GI_RAY_DISTANT and GI_RAY_PREPARED_RECEIVER read here
	bool materialsWanted, lookEmittersWanted;
	struct GiHold *hold;
	// mcopt.shade.ptgi.test.lightCache (mcgicache.h): the switch, the level from Java, and the table while on.
	bool lightCache, lightCacheBounce;
	int32_t cacheWorld;
	struct GiLightCache *cache;
	struct GiCacheBuild *cacheBuild; // its resolve and sizing pipelines, built once for the tracer's life off the render thread
	// mcopt.shade.ptgi.test.fixed.* (mc_gipixel_fixed): GI_FIXED_* bits. guideWrite: the raster guides' allocation has
	// shader write (always, unless GI_FIXED_GUIDE_WRITE); mirrorsAsked: the last resolve asked for the polished mirrors.
	uint32_t fixedBits;
	bool guideWrite, mirrorsAsked;
	// mcopt.shade.ptgi.test.bounceScale (mcgibounce.h): one texel in this many traces bounce each frame; 0 or 1 off.
	uint32_t bounceCycle;
} GiPixel;
// mcopt.shade.ptgi.test.lampEditReach (Java, every frame; on by default): see emitterReject in ptgi_pixel.metal.
void mc_gipixel_lamp_edit_reach(GiPixel *s, int on) {
	if (s) s->lampEditReach = on != 0;
}
// GI_FIXED_GUIDE_WRITE: the full-size raster guides (material, replaced) are allocated without shader write while the
// polished mirrors (the one kernel that writes them) are not asked for, so that Metal may keep them losslessly compressed:
// the world pass's writes, the guide clear and every later read move less memory. A frame that asks for the mirrors while
// the guides lack it draws without them; the next frame's guides are made again with it (a lighting restart). The game
// sets it by default (mcopt.shade.ptgi.test.fixed.guideWrite, false clears it); a tracer starts without it until Java
// passes the bits, so the fixtures keep the guides with write unless they ask for it (GI_ALSO=fixed).
#define GI_FIXED_GUIDE_WRITE 1u
// GI_FIXED_ROUGH_CENSUS (mcopt.shade.ptgi.test.fixed.roughCensus): the rough reflections' filter and composite run only on
// frames whose trace found a reflector texel (mcgirough.h).
#define GI_FIXED_ROUGH_CENSUS 2u
// GI_FIXED_ROUGH_FOLD (mcopt.shade.ptgi.test.fixed.roughFold): the rough reflections' trace and filter run before the
// composition, and their composite is drawn inside the composition's pass instead of a full-size pass of its own.
#define GI_FIXED_ROUGH_FOLD 4u
void mc_gipixel_fixed(GiPixel *s, int bits) {
	if (s) s->fixedBits = (uint32_t)bits;
}
typedef struct GiReference GiReference;
static void giReferenceFree(GiPixel *s);
#import "mcgipixelmeadow.h"
#import "mcgipixelcapture.h"
// Published after opaque lighting and valid for this world frame. The command buffer
// retains its resources; GiPixel owns the texture while the water encoder borrows it.
static id<MTLTexture> currentWaterLight;
// This frame's traced sun visibility for the volumetric light and its corner relative to the camera (mcgishafts.h).
static id<MTLTexture> currentShaftVolume;
static simd_float4 currentShaftCorner;
// This frame's light volume for translucent surfaces and particles (mcgitranslucent.h).
static id<MTLTexture> currentTranslucentVolume;
// The traced water mirror of this world frame (ptgi_water_reflections.metal), with the same lifetime.
static id<MTLTexture> currentWaterReflection;
// The traced glass mirror of this world frame (ptgi_glass_reflections.metal), for the translucent pass's stained glass.
static id<MTLTexture> currentGlassReflection, currentGlassInfo;
// The refracted view through water of this world frame (ptgi_water_refraction.metal), and whether the caustics variant runs.
static id<MTLTexture> currentWaterRefraction;
static bool currentWaterCaustics;
// The still water above each column of the last traced scene and its world corner (xyz, w the side), for the raster's sun
// under water in the next frames' terrain passes (mc_gipixel_water_columns).
static id<MTLTexture> currentWaterColumns;
static simd_float4 currentWaterColumnsOrigin;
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
void mc_gipixel_clear_water_light(void) {
	currentWaterLight = nil;
	currentWaterReflection = nil;
	currentWaterRefraction = nil;
	currentWaterCaustics = false;
	currentGlassReflection = currentGlassInfo = nil;
}
void mc_gipixel_clear_frame_guides(void) {
	currentShaftVolume = nil;
	currentTranslucentVolume = nil;
	currentWaterLight = nil;
	currentWaterReflection = nil;
	currentWaterRefraction = nil;
	currentWaterCaustics = false;
	currentGlassReflection = currentGlassInfo = nil;
	if (taaGuideOwner) giClearTaaGuides();
}
bool mc_gipixel_taa_guides(id<MTLTexture> depth, id<MTLTexture> *material, id<MTLTexture> *rasterDepth) {
	if (!taaGuideOwner || depth != taaWorldDepth) return false;
	*material = taaGuideOwner->material;
	*rasterDepth = taaGuideOwner->rasterDepth;
	return *material && *rasterDepth;
}
id<MTLTexture> mc_gipixel_water_light(void) { return currentWaterLight; }
id<MTLTexture> mc_gipixel_water_reflection(void) { return currentWaterReflection; }
id<MTLTexture> mc_gipixel_water_refraction(void) { return currentWaterRefraction; }
// Kept across frames (the terrain is drawn before the frame's GI); nil while the refraction switch is off or no water is traced.
id<MTLTexture> mc_gipixel_water_columns(float *origin) {
	if (currentWaterColumns && origin) memcpy(origin, &currentWaterColumnsOrigin, sizeof(currentWaterColumnsOrigin));
	return currentWaterColumns;
}
int mc_gipixel_water_caustics(void) { return currentWaterCaustics; }
id<MTLTexture> mc_gipixel_glass_reflection(void) { return currentGlassReflection; }
id<MTLTexture> mc_gipixel_glass_info(void) { return currentGlassInfo; }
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
#include "mcgiyoung.h"
typedef struct GiFlicker GiFlicker;
#include "mcgiflicker.h"
static int giRaySync; // (defined with GI_RAY_SYNC below)
#include "mcgimetalfxenergy.h"
#include "mcgimetalfxupscale.h"
static void giRoughReleaseImages(struct GiRough *r); // mcgirough.h
static void giReservoirsReleaseImages(struct GiReservoirs *r); // mcgireservoirs.h
static void giReservoirsFree(GiPixel *s);
static void giRoughRelease(GiPixel *s);
static void giMirrorHistoryDrop(GiMirrorHistory *h);
// Layout shared with the mirror shader. The first pass writes the sparse bank
// and the second reconstructs incident diffuse irradiance for the other pixels.
typedef struct {
	simd_uint2 extent;
	uint32_t epoch, stride, valid, fill;
	uint32_t editCap, unused; // editCap: after an edit publication, the most frames of history kept (0: no cap)
} GiMirrorDispatch;
_Static_assert(sizeof(GiMirrorDispatch) == 32, "mirror dispatch ABI");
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
	if (s->rough) giRoughReleaseImages(s->rough);
	giReservoirsReleaseImages(s->reservoirs);
	giFilterReleaseImages(&s->filter);
	[s->composeTaps release];
	s->composeTaps = nil;
	s->composeTapsTried = false;
	[s->playerSun release];
	s->playerSun = nil;
	[s->plantGround release];
	s->plantGround = nil;
	[s->highlights release];
	s->highlights = nil;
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
	giUpscaleRelease(s);
	s->w = s->h = 0;
	s->reset = 1;
	s->hasLighting = 0;
	s->sceneSerial = 0;
	s->editFrames = 0;
}
static void giReflectCacheRelease(GiPixel *s) {
	[s->reflectCorners release];
	[s->reflectPending release];
	[s->reflectCount release];
	[s->reflectPaths release];
	s->reflectCorners = s->reflectPending = s->reflectCount = s->reflectPaths = nil;
	s->reflectPendingCapacity = 0;
}
static void giRayRelease(GiRayPipeline *ray) {
	[ray->pipeline release];
	[ray->alpha release];
	[ray->actorAlpha release];
	[ray->actors release];
	[ray->table release];
	[ray->texels release];
}
// The per-machine binary archive (mcgiarchive.h), published once by the archive worker.
static _Atomic(id<MTLBinaryArchive>) giArchive;
static void giArchiveKeep(id desc, NSString *key, bool compiled);
static NSString *giArchiveKey(uint32_t kind, uint64_t flags);
// key: what identifies the pipeline for the archive (giArchiveKey; nil from a test fixture).
static bool giRayCreate(id<MTLDevice> device, GiRayPipeline *ray, id<MTLFunction> kernel, id<MTLFunction> cutout, id<MTLFunction> actorCutout, NSString *key, NSError **error) {
	if (!kernel || !cutout) return false;
	MTLComputePipelineDescriptor *desc = [[MTLComputePipelineDescriptor new] autorelease];
	desc.computeFunction = kernel;
	MTLLinkedFunctions *linked = [[MTLLinkedFunctions new] autorelease];
	linked.functions = actorCutout ? @[cutout,actorCutout] : @[cutout];
	desc.linkedFunctions = linked;
	id<MTLBinaryArchive> archive = atomic_load_explicit(&giArchive, memory_order_acquire);
	if (archive) desc.binaryArchives = @[archive];
	// (with an archive: looked up in it first, and added only when it was not there, so that its count of what was added,
	// which decides whether the file is written again, counts new pipelines only)
	ray->pipeline = archive ? [device newComputePipelineStateWithDescriptor:desc options:MTLPipelineOptionFailOnBinaryArchiveMiss
	                                                              reflection:nil error:NULL] : nil;
	if (!ray->pipeline) {
		ray->pipeline = [device newComputePipelineStateWithDescriptor:desc options:0 reflection:nil error:error];
		if (archive && ray->pipeline) giArchiveKeep(desc, key, true);
	} else {
		giArchiveKeep(desc, key, false); // (taken from the archive: noted for its rewrite, mcgiarchive.h)
	}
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
static GiRayFlags giRayVariantFlags(GiRayKernel kernel, GiRayFlags flags) {
	// The bounce reuse pass traces shadow rays through terrain and entities and marches absorbers, nothing else.
	// (and with the light cache, adds each receiver's bounce to the cache's deposit the path kernel recorded)
	if (kernel == GI_RESERVOIR_KERNEL) return flags & (GI_RAY_ACTORS | GI_RAY_NO_ABSORBERS | GI_RAY_BOUNCE_SPLIT | GI_RAY_LIGHT_CACHE | GI_RAY_PLAYER_FEET);
	if (kernel == GI_RESERVOIR_HISTORY_KERNEL) return flags & (GI_RAY_ACTORS | GI_RAY_NO_ABSORBERS | GI_RAY_PLAYER_FEET);
	if (kernel != GI_DIFFUSE_KERNEL) flags &= ~(GI_RAY_BOUNCE_SPLIT | GI_RAY_BOUNCE_PASS | GI_RAY_ACTOR_SHADE | GI_RAY_PLAYER_FEET);
	if (!(flags & GI_RAY_ACTORS)) flags &= ~GI_RAY_PLAYER_FEET;
	// The translucent preview's light volume (mcgitranslucent.h): terrain paths as the corner cache traces them, and light
	// through leaves when that switch is on.
	if (kernel == GI_TRANSLUCENT_KERNEL) return flags & (GI_RAY_LEAF_LIGHT | GI_RAY_MATERIALS);
	if (kernel != GI_DIFFUSE_KERNEL) flags &= ~(GI_RAY_RESERVOIRS | GI_RAY_YOUNG_PATHS | GI_RAY_YOUNG_SKIP);
	if (kernel != GI_DIFFUSE_KERNEL) flags &= ~(GI_RAY_SECONDARY | GI_RAY_SINGLE_PATH | GI_RAY_PREPARED_RECEIVER | GI_RAY_LIGHT_MEMORY | GI_RAY_BOUNCE_REUSE | GI_RAY_LIVE_SOLAR | GI_RAY_SECOND_PAIR | GI_RAY_MANY_LIGHTS | GI_RAY_DIMENSIONS | GI_RAY_LEAF_LIGHT);
	if (kernel != GI_DIFFUSE_KERNEL && kernel != GI_LIGHT_KERNEL) flags &= ~GI_RAY_SURFACE_PATHS;
	if (kernel != GI_DIFFUSE_KERNEL && kernel != GI_MIRROR_KERNEL && kernel != GI_SOLAR_KERNEL) flags &= ~GI_RAY_LOOK_CLOUD_SUN;
	if (kernel != GI_DIFFUSE_KERNEL) flags &= ~GI_RAY_REFRACT_LIGHT;
	if (kernel != GI_DIFFUSE_KERNEL && kernel != GI_MIRROR_KERNEL && kernel != GI_ROUGH_KERNEL && kernel != GI_WATER_KERNEL &&
	    kernel != GI_GLASS_KERNEL)
		flags &= ~GI_RAY_LIGHT_CACHE;
	if (kernel != GI_DIFFUSE_KERNEL || !(flags & GI_RAY_LIGHT_CACHE)) flags &= ~GI_RAY_LIGHT_CACHE_BOUNCE;
	if (kernel == GI_MIRROR_KERNEL) flags &= ~(GI_RAY_APERTURES | GI_RAY_DISTANT | GI_RAY_LIGHT_PATHS | GI_RAY_REUSE);
	if (kernel == GI_SOLAR_KERNEL) flags &= GI_RAY_ACTORS | GI_RAY_CONDUCTORS | GI_RAY_DISTANT | GI_RAY_NO_ABSORBERS | GI_RAY_LOOK_CLOUD_SUN;
	// The built-in materials (58) reach every kernel that evaluates an emitter's power (giAuthoredPower) and the highlights;
	// only the shafts trace terrain shadows alone.
	if (kernel == GI_HIGHLIGHT_KERNEL) flags &= GI_RAY_ACTORS | GI_RAY_MATERIALS;
	if (kernel == GI_SHAFT_KERNEL) flags = 0; // terrain shadows only, no trial state
	if (kernel == GI_ROUGH_KERNEL) flags &= GI_RAY_CONDUCTORS | GI_RAY_MATERIALS | GI_RAY_LIGHT_CACHE; // and the GGX response of its own light samples
	// The traced water and glass mirrors: terrain, sky, the player's model and the entities, no trial state.
	if (kernel == GI_WATER_KERNEL || kernel == GI_GLASS_KERNEL)
		flags &= GI_RAY_REFLECT_PLAYER | GI_RAY_REFLECT_ACTORS | GI_RAY_MATERIALS | GI_RAY_MIRROR_HITS | GI_RAY_LIGHT_CACHE;
	else if (kernel >= GI_WATER_KERNEL) flags &= GI_RAY_MATERIALS;
	else flags &= ~(GI_RAY_REFLECT_PLAYER | GI_RAY_REFLECT_ACTORS | GI_RAY_MIRROR_HITS);
	return flags;
}
// Compiles one specialization into its own record. It reads only the tracer's immutable
// library and functions, so the preparation worker can build several records at once.
static void giRayBuildVariant(GiPixel *s, GiRayVariant *v) {
	GiRayFlags flags = v->flags;
	v->ray.flags = flags;
	MTLFunctionConstantValues *options = [[MTLFunctionConstantValues new] autorelease];
	const unsigned indices[] = {0, 1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 13, 14, 15, 16};
	for (size_t i = 0; i < sizeof(indices)/sizeof(*indices); i++) {
		bool value = (flags & ((GiRayFlags)1 << indices[i])) != 0;
		[options setConstantValue:&value type:MTLDataTypeBool atIndex:indices[i]];
	}
	bool secondPair = (flags & GI_RAY_SECOND_PAIR) != 0;
	[options setConstantValue:&secondPair type:MTLDataTypeBool atIndex:48];
	if (flags & GI_RAY_ENTITY_LIGHTS) {
		bool on = true;
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:47];
	}
	if (flags & GI_RAY_SURFACE_PATHS) {
		bool on = true;
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:56];
	}
	if (flags & GI_RAY_RESERVOIRS) {
		bool on = true;
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:62];
	}
	bool manyLights = (flags & GI_RAY_MANY_LIGHTS) != 0;
	[options setConstantValue:&manyLights type:MTLDataTypeBool atIndex:53];
	bool player = (flags & GI_RAY_REFLECT_PLAYER) != 0;
	[options setConstantValue:&player type:MTLDataTypeBool atIndex:49];
	bool mobs = (flags & GI_RAY_REFLECT_ACTORS) != 0;
	[options setConstantValue:&mobs type:MTLDataTypeBool atIndex:73];
	if (flags & GI_RAY_MATERIALS) {
		bool on = true; // set only then: unset, every pipeline is the one built before the switch existed
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:58];
	}
	if (flags & GI_RAY_DIMENSIONS) {
		bool on = true; // ptgi.metal GI_DIMENSIONS: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:59];
	}
	if (flags & GI_RAY_LOOK_CLOUD_SUN) {
		bool on = true; // ptgi_look.metal GI_LOOK_CLOUD_SUN: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:55];
	}
	if (flags & GI_RAY_REFRACT_LIGHT) {
		bool on = true; // ptgi_refraction.metal GI_REFRACT_LIGHT: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:64];
	}
	if (flags & GI_RAY_LEAF_LIGHT) {
		bool on = true; // ptgi.metal GI_LEAF_LIGHT: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:67];
	}
	if (flags & GI_RAY_YOUNG_PATHS) {
		bool on = true; // ptgi_transport_types.metal GI_YOUNG_PATHS: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:71];
	}
	if (flags & GI_RAY_YOUNG_SKIP) {
		bool on = true; // ptgi_transport_types.metal GI_YOUNG_SKIP: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:72];
	}
	if (flags & GI_RAY_MIRROR_HITS) {
		bool on = true; // ptgi_water_reflections.metal GI_MIRROR_HITS: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:120];
	}
	if (flags & GI_RAY_LIGHT_CACHE) {
		bool on = true; // ptgi_cache.metal GI_CACHE_DEPOSIT and GI_CACHE_READ: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:75];
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:76];
	}
	if (flags & GI_RAY_LIGHT_CACHE_BOUNCE) {
		bool on = true; // ptgi_cache.metal GI_CACHE_BOUNCE: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:77];
	}
	if (flags & GI_RAY_BOUNCE_SPLIT) {
		bool on = true; // ptgi_transport_types.metal GI_BOUNCE_SPLIT: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:79];
	}
	if (flags & GI_RAY_BOUNCE_PASS) {
		bool on = true; // ptgi_transport_types.metal GI_BOUNCE_PASS: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:80];
	}
	if (flags & GI_RAY_ACTOR_SHADE) {
		bool on = true; // ptgi_emitters.metal GI_ACTOR_SHADE: left undefined in every other pipeline
		[options setConstantValue:&on type:MTLDataTypeBool atIndex:140];
	}
	GiRayKernel kernel = v->kernel;
	if (kernel == GI_ROUGH_KERNEL) {
		bool rough = true; // ptgi_rough_reflections.metal: compiled in only for its own pipelines
		[options setConstantValue:&rough type:MTLDataTypeBool atIndex:51];
	}
	NSString *name = kernel == GI_HIGHLIGHT_KERNEL ? @"gi_pixel_highlights" : kernel == GI_LIGHT_KERNEL ? @"gi_light_vertices" : kernel == GI_SOLAR_KERNEL ? @"gi_solar_donors" : kernel == GI_MIRROR_KERNEL ? @"gi_pixel_mirror"
		: kernel == GI_SHAFT_KERNEL ? @"gi_shaft_volume" : kernel == GI_ROUGH_KERNEL ? @"gi_rough_trace" : kernel == GI_WATER_KERNEL ? @"gi_water_reflect" : kernel == GI_WATER_LIGHT_KERNEL ? @"gi_water_reflect_light"
		: kernel == GI_WATER_RESOLVE_KERNEL ? @"gi_water_reflect_resolve"
		: kernel == GI_GLASS_KERNEL ? @"gi_glass_reflect" : kernel == GI_GLASS_LIGHT_KERNEL ? @"gi_glass_reflect_light"
		: kernel == GI_RESERVOIR_KERNEL ? @"gi_bounce_resample" : kernel == GI_RESERVOIR_HISTORY_KERNEL ? @"gi_bounce_reservoirs"
		: kernel == GI_REFRACT_KERNEL ? @"gi_water_refract"
		: kernel == GI_TRANSLUCENT_KERNEL ? @"gi_translucent_volume" : kernel == GI_CACHE_KERNEL ? @"gi_cache_feed" : @"gi_pixel_trace";
	NSError *error = nil;
	id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:name constantValues:options error:&error] autorelease];
	// (GI_RAY_PLAYER_FEET: the cutout that lets rays from under the player's feet through its model)
	id<MTLFunction> actorCutout = (flags & GI_RAY_ACTORS) ? (flags & GI_RAY_PLAYER_FEET ? s->actorCutoutFeet : s->actorCutout) : nil;
	if (((flags & GI_RAY_ACTORS) && !actorCutout) || !giRayCreate(s->device,&v->ray,fn,s->cutout,actorCutout,giArchiveKey(kernel,flags),&error)) {
		fprintf(stderr,"[mcopt] GI %s variant 0x%llx unavailable: %s\n",name.UTF8String,(unsigned long long)flags,error.localizedDescription.UTF8String ?: "missing function");
		giRayRelease(&v->ray);
		v->ray = (GiRayPipeline){0};
	}
}
// The fixtures judge a feature from its first frame, so there every variant compiles when first asked for, as before
// (fixture.h defines GI_RAY_SYNC). The game never compiles a ray or composition pipeline on the render thread: a worker
// builds it, and a frame that needs one still compiling is not drawn (mcgihold.h).
#ifndef GI_RAY_SYNC
#define GI_RAY_SYNC 0
#endif
static int giRaySync = GI_RAY_SYNC;
#if GI_RAY_SYNC
// The replay alone (fixtures define GI_RAY_SYNC; the game has none of this): the deferred features a captured frame traced
// without because their pipelines were still building in the game, so that the replay traces that frame without them too
// (tools/shade/gipixelcheck/replay.m replaySwitches). [0] the path kernel, the bounce split's passes built from it and the
// young paths' schedule; [1] the bounce sample reuse pass. A deferred lookup asking for one of these bits is answered as one
// still building is in the game; 0 (the fixtures) none.
static GiRayFlags giTestUnready[2], giTestUnreadyHeld; // (Held: the bits a lookup was refused for, for the replay's count)
static bool giTestHeld(GiRayKernel kernel, GiRayFlags flags) {
	int i = kernel == GI_DIFFUSE_KERNEL ? 0 : kernel == GI_RESERVOIR_KERNEL || kernel == GI_RESERVOIR_HISTORY_KERNEL ? 1 : -1;
	GiRayFlags held = i >= 0 ? flags & giTestUnready[i] : 0;
	giTestUnreadyHeld |= held;
	return held != 0;
}
#else
#define giTestHeld(kernel, flags) false
#endif
// What the game's frame drew with and what it waited for (mcgihold.h). Allocated on the first game frame, never in fixtures.
enum { GI_HOLD_RECORDS = 48, GI_HOLD_COMPOSES = 8 };
typedef struct {
	uint32_t control, bounces; // control.x (all its switch and budget bits) and control.y
	float debug, lights, sun, mirrors, conductor[2]; // settings.y, settings.w, sun.w, lightDir.w, conductor.xy
	bool materials, look; // mc_gipixel_materials, mc_gipixel_look_emitters
} GiSwitches;
typedef struct GiHold {
	GiRayVariant *used[GI_HOLD_RECORDS], *drawn[GI_HOLD_RECORDS];
	uint32_t composeUsed[GI_HOLD_COMPOSES], composeDrawn[GI_HOLD_COMPOSES];
	int usedCount, drawnCount, composeUsedCount, composeDrawnCount;
	atomic_bool *pending[GI_HOLD_RECORDS], *wait[2 * GI_HOLD_RECORDS];
	int pendingCount, waitCount;
	GiSwitches held, target, applied;
	bool heldValid, holding, probing, waiting, heldAny, resetSeen;
	// Scene changes held the same way (giHoldScene): the scene bits the last drawn frame had, those this frame leaves out,
	// the ones being waited for, and their pipelines.
	uint32_t sceneDrawn, sceneApplied, sceneTarget;
	atomic_bool *sceneWait[2 * GI_HOLD_RECORDS];
	int sceneWaitCount;
	bool sceneHolding, sceneProbing, sceneHeldAny;
	uint64_t sceneStart;
	// The scene bits a first moving light would add to this frame's (giHoldScene), for giHoldNeighbors.
	uint32_t movingBits;
	uint64_t holdStart, waitStart;
} GiHold;
static void giHoldRemember(GiPixel *s);
static void giHoldPrewarm(GiPixel *s);
static void giHoldUsed(GiPixel *s, GiRayVariant *v) {
	GiHold *h = s->hold;
	if (!h) return;
	for (int i = 0; i < h->usedCount; i++)
		if (h->used[i] == v) return;
	if (h->usedCount < GI_HOLD_RECORDS) h->used[h->usedCount++] = v;
}
// What frames were not drawn for (12 December 2026): each pipeline a frame waited for, with when it was asked for, the
// first and last frame that waited and how many did, since the last read (mc_gipixel_waited). Render thread.
enum { GI_WAITED_MAX = 24 };
static struct { uint32_t kernel; uint64_t flags, asked, first, last; uint32_t frames; } giWaited[GI_WAITED_MAX];
static int giWaitedCount;
static void giWaitedNote(uint32_t kernel, uint64_t flags, uint64_t asked) {
	uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	for (int i = 0; i < giWaitedCount; i++)
		if (giWaited[i].kernel == kernel && giWaited[i].flags == flags) {
			giWaited[i].last = now;
			giWaited[i].frames++;
			return;
		}
	if (giWaitedCount == GI_WAITED_MAX) return;
	giWaited[giWaitedCount].kernel = kernel;
	giWaited[giWaitedCount].flags = flags;
	giWaited[giWaitedCount].asked = asked ? asked : now;
	giWaited[giWaitedCount].first = giWaited[giWaitedCount].last = now;
	giWaited[giWaitedCount].frames = 1;
	giWaitedCount++;
}
// Per pipeline waited for, longest wait first, at most cap: {kernel (255: a composition), flags or key, then ms ago: asked,
// first waited, last waited, then frames}; returns how many; reset clears the ledger. Render thread.
int mc_gipixel_waited(double *out, int cap, int reset) {
	uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	int n = 0;
	bool used[GI_WAITED_MAX] = {false};
	while (n < cap) {
		int best = -1;
		for (int i = 0; i < giWaitedCount; i++)
			if (!used[i] && (best < 0 || giWaited[i].last - giWaited[i].asked > giWaited[best].last - giWaited[best].asked)) best = i;
		if (best < 0) break;
		used[best] = true;
		double *o = out + 6 * n++;
		o[0] = giWaited[best].kernel;
		o[1] = (double) giWaited[best].flags;
		o[2] = (now - giWaited[best].asked) * 1e-6;
		o[3] = (now - giWaited[best].first) * 1e-6;
		o[4] = (now - giWaited[best].last) * 1e-6;
		o[5] = giWaited[best].frames;
	}
	if (reset) giWaitedCount = 0;
	return n;
}
// A pipeline the frame needs that a worker is still building: the frame is not drawn.
static void giHoldPending(GiPixel *s, atomic_bool *ready, uint32_t kernel, uint64_t flags, uint64_t asked) {
	giWaitedNote(kernel, flags, asked);
	s->framePending = true;
	GiHold *h = s->hold;
	if (h && h->pendingCount < GI_HOLD_RECORDS) h->pending[h->pendingCount++] = ready;
}
// The record for a specialization, made and handed to a worker if new (s->building). NULL only without memory.
// The QoS of a build a frame or a held change of the player's waits for (giRayStartUrgent): user-initiated with the warm-up
// on (mc_gipixel_pipeline_qos), so that it goes ahead of the warm-up's background builds at utility; utility otherwise, as before.
// Urgent: every build a frame is held for (giRayCompileVariant, the held switch and scene changes, the entities' variants,
// giRayDiscover) or drawn without its feature until it is ready (giRayDeferred, the composition variants, the distant
// trace's cloud shadow, the refracted glass blend, TAA's GI variant in mctaa.m). Utility: what is built only in case it is
// needed (the neighbours of drawn variants, mcgihold.h; the lean GI_RAY_NO_ABSORBERS pairs, which only trace faster) and
// the warm-up. A record keeps the QoS of the build that first asked for it.
static qos_class_t giUrgentQos = QOS_CLASS_USER_INITIATED;
// "Needed now": the urgent builds and the tracer's preparation in flight. While any is, the warm-up's lanes start no new
// record (mcgiwarm.h, giWarmGate), so that Metal's compiler works on what a frame waits for first. Also what the first
// traced frame's log line says (mc_gipixel_urgent_status): urgent builds asked for by kind (ray, composition, other), when
// the first and the last were asked and when the last was ready, and the preparation's times. Any thread.
static _Atomic int giUrgentPending;
static _Atomic uint32_t giUrgentAsked[3], giUrgentDone;
static _Atomic uint64_t giUrgentFirstNs, giUrgentLastNs, giUrgentReadyNs, giPrepAskedNs, giPrepStartNs, giPrepDoneNs;
static void giUrgentBegin(int kind) {
	uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), zero = 0;
	atomic_fetch_add(&giUrgentPending, 1);
	if (kind < 0) return;
	atomic_fetch_add(&giUrgentAsked[kind], 1);
	atomic_compare_exchange_strong(&giUrgentFirstNs, &zero, now);
	atomic_store(&giUrgentLastNs, now);
}
static void giUrgentEnd(int kind) {
	if (kind >= 0) {
		atomic_store(&giUrgentReadyNs, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
		atomic_fetch_add(&giUrgentDone, 1);
	}
	atomic_fetch_sub(&giUrgentPending, 1);
}
// Pipelines being compiled now by the warm-up or for a frame, by (kernel, flags) or (GI_FLIGHT_COMPOSE, key): Metal's
// compiler does not join two requests for the same pipeline (tools/shade/giwarm, step twice: the second was a whole
// compile again), so a warm-up record a frame's build has in flight is skipped, and a frame's build of one the warm-up
// is compiling waits for it and then takes it from the cache. Any thread.
enum { GI_FLIGHT_MAX = 64 };
#define GI_FLIGHT_COMPOSE 0xffu
static os_unfair_lock giFlightLock = OS_UNFAIR_LOCK_INIT;
static struct { uint32_t kernel; uint64_t flags; } giFlight[GI_FLIGHT_MAX];
static int giFlightCount;
static _Atomic int giFlightJoined; // (frames' builds that waited for the warm-up's, and warm-up records skipped)
// true: registered (or the table is full): the caller compiles and calls giFlightEnd; false: someone compiles it now.
static int giFlightOff; // (giwarm, GIWARM_FLIGHT=0: as before, every request compiles)
static bool giFlightBegin(uint32_t kernel, uint64_t flags) {
	if (giFlightOff) return true;
	os_unfair_lock_lock(&giFlightLock);
	for (int i = 0; i < giFlightCount; i++)
		if (giFlight[i].kernel == kernel && giFlight[i].flags == flags) {
			os_unfair_lock_unlock(&giFlightLock);
			return false;
		}
	if (giFlightCount < GI_FLIGHT_MAX) {
		giFlight[giFlightCount].kernel = kernel;
		giFlight[giFlightCount].flags = flags;
		giFlightCount++;
	}
	os_unfair_lock_unlock(&giFlightLock);
	return true;
}
static void giFlightEnd(uint32_t kernel, uint64_t flags) {
	os_unfair_lock_lock(&giFlightLock);
	for (int i = 0; i < giFlightCount; i++)
		if (giFlight[i].kernel == kernel && giFlight[i].flags == flags) {
			giFlight[i] = giFlight[--giFlightCount];
			break;
		}
	os_unfair_lock_unlock(&giFlightLock);
}
// A frame's build: the warm-up's compile of the same pipeline is waited for (then this build is a cache hit).
static void giFlightJoin(uint32_t kernel, uint64_t flags) {
	if (giFlightBegin(kernel, flags)) return;
	atomic_fetch_add(&giFlightJoined, 1);
	while (!giFlightBegin(kernel, flags)) usleep(2000);
}
// Other work a first traced frame waits for, counted as in flight while it runs (ShadeTerrain's twins of own terrain's
// layouts, GiWarmUp.neededNow): 1 begins, 0 ends. Any thread.
void mc_gipixel_urgent_hold(int on) {
	if (on) giUrgentBegin(-1);
	else giUrgentEnd(-1);
}
// {in flight now, ray, composition and other builds asked, then milliseconds ago (-1: never): first asked, last asked, last
// ready, preparation asked, started, finished; then the builds finished, then the builds joined to the warm-up's}. Counts and times since the last preparation was
// asked for. Any thread.
void mc_gipixel_urgent_status(double *out) {
	uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	_Atomic uint64_t *at[6] = {&giUrgentFirstNs, &giUrgentLastNs, &giUrgentReadyNs, &giPrepAskedNs, &giPrepStartNs, &giPrepDoneNs};
	out[0] = atomic_load(&giUrgentPending);
	for (int i = 0; i < 3; i++) out[1 + i] = atomic_load(&giUrgentAsked[i]);
	for (int i = 0; i < 6; i++) {
		uint64_t t = atomic_load(at[i]);
		out[4 + i] = t ? (now - t) * 1e-6 : -1;
	}
	out[10] = atomic_load(&giUrgentDone);
	out[11] = atomic_load(&giFlightJoined);
}
// mctaa.m: the QoS its GI variant's build starts at (giUrgentQos).
unsigned mc_gipixel_urgent_qos(void) {
	return (unsigned)giUrgentQos;
}
static GiRayVariant *giRayStartQos(GiPixel *s, GiRayKernel kernel, GiRayFlags flags, qos_class_t qos);
static GiRayVariant *giRayStart(GiPixel *s, GiRayKernel kernel, GiRayFlags flags) {
	return giRayStartQos(s, kernel, flags, QOS_CLASS_UTILITY);
}
static GiRayVariant *giRayStartUrgent(GiPixel *s, GiRayKernel kernel, GiRayFlags flags) {
	return giRayStartQos(s, kernel, flags, giUrgentQos);
}
static GiRayVariant *giRayStartQos(GiPixel *s, GiRayKernel kernel, GiRayFlags flags, qos_class_t qos) {
	for (GiRayVariant *v = s->variants; v; v = v->next)
		if (v->kernel == kernel && v->flags == flags) return v;
	if (!s->building) s->building = dispatch_group_create();
	GiRayVariant *v = s->building ? calloc(1, sizeof(*v)) : NULL;
	if (!v) return NULL;
	v->next = s->variants;
	v->kernel = kernel;
	v->flags = flags;
	v->askedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	s->variants = v;
	int kind = qos == giUrgentQos ? 0 : -2; // (needed now: counted, and the warm-up waits; -2 neither)
	if (kind == 0) giUrgentBegin(0);
	dispatch_group_async(s->building, dispatch_get_global_queue(qos, 0), ^{
		if (kind == 0) giFlightJoin((uint32_t) kernel, flags); // (not compiled twice beside the warm-up)
		@autoreleasepool { giRayBuildVariant(s, v); }
		if (kind == 0) giFlightEnd((uint32_t) kernel, flags);
		atomic_store_explicit(&v->ready, true, memory_order_release);
		if (kind == 0) giUrgentEnd(0);
	});
	return v;
}
// A failed variant is cached and the caller can retain a simpler working path. In fixtures (and on the preparation
// worker) a variant nobody built yet is compiled here at once (on the render thread a stall, counted), and one a worker is
// still compiling is waited for rather than compiled twice. In the game neither: the variant is handed to a worker and,
// until it is ready, NULL with s->framePending set, which the trace takes as "not this frame" rather than as a failure.
static GiRayPipeline *giRayCompileVariant(GiPixel *s, GiRayKernel kernel, GiRayFlags flags) {
	if (s->materials) flags |= GI_RAY_MATERIALS; // mcopt.shade.ptgi.test.materials: constant 58 wherever a kernel uses it
	flags = giRayVariantFlags(kernel, flags);
	if (!giRaySync && !giPreparing) {
		GiRayVariant *v = giRayStartUrgent(s, kernel, flags); // (a frame is not drawn until it is built)
		if (!v) return NULL;
		if (!atomic_load_explicit(&v->ready, memory_order_acquire)) {
			giHoldPending(s, &v->ready, (uint32_t) v->kernel, v->flags, v->askedNs);
			return NULL;
		}
		if (v->ray.pipeline) giHoldUsed(s, v);
		return v->ray.pipeline ? &v->ray : NULL;
	}
	for (GiRayVariant *v = s->variants; v; v = v->next)
		if (v->kernel == kernel && v->flags == flags) {
			if (!atomic_load_explicit(&v->ready, memory_order_acquire)) {
				uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
				while (!atomic_load_explicit(&v->ready, memory_order_acquire)) usleep(100);
				giStall(start);
			}
			return v->ray.pipeline ? &v->ray : NULL;
		}
	GiRayVariant *v = calloc(1, sizeof(*v));
	if (!v) return NULL;
	v->next = s->variants;
	v->kernel = kernel;
	v->flags = flags;
	s->variants = v;
	uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	giRayBuildVariant(s, v);
	giStall(start);
	atomic_store_explicit(&v->ready, true, memory_order_release);
	return v->ray.pipeline ? &v->ray : NULL;
}
// The first traced frame at the default one-path budget asks for a single-path diffuse
// specialization: with prepared receivers under Metal compute at a 2x to 4x grid, and with
// sun apertures once a window is in the scene (giPixelTrace). Build those on the
// preparation worker so that starting GI does not compile a ray pipeline on the render thread,
// each also without the absorption march (GI_RAY_NO_ABSORBERS) for scenes with no glass or water.
static void giRayPrewarm(GiPixel *s) {
	bool probe = giWarmPrep;
	enum { shapes = 6, count = 2 * shapes };
	const GiRayFlags single = GI_RAY_SINGLE_PATH, prepared = GI_RAY_SINGLE_PATH | GI_RAY_PREPARED_RECEIVER;
	const GiRayFlags flags[shapes] = {0, GI_RAY_APERTURES, single, single | GI_RAY_APERTURES, prepared, prepared | GI_RAY_APERTURES};
	GiRayVariant **records = calloc(count, sizeof(*records));
	if (!records) return;
	for (int i = 0; i < count; i++) {
		GiRayFlags f = flags[i % shapes] | (i < shapes ? 0 : GI_RAY_NO_ABSORBERS);
		if (!f) continue; // the baseline, built and checked by giPixelBuild
		if ((f & GI_RAY_PREPARED_RECEIVER) && !s->prepareReceiver) continue;
		bool started = false; // (the first frame's set, giHoldStartRemembered, may have it building already)
		for (GiRayVariant *v = s->variants; v && !started; v = v->next) started = v->kernel == GI_DIFFUSE_KERNEL && v->flags == f;
		if (started || !(records[i] = calloc(1, sizeof(GiRayVariant)))) continue;
		records[i]->kernel = GI_DIFFUSE_KERNEL;
		records[i]->flags = f;
	}
	dispatch_apply(count, DISPATCH_APPLY_AUTO, ^(size_t i) {
		if (giWarmStop(probe)) return;
		if (records[i]) @autoreleasepool { giRayBuildVariant(s, records[i]); }
	});
	for (int i = 0; i < count; i++) {
		if (!records[i]) continue;
		atomic_store_explicit(&records[i]->ready, true, memory_order_relaxed); // published with the tracer
		records[i]->next = s->variants;
		s->variants = records[i];
	}
	free(records);
}
// A variant compiled off the render thread: the pipeline once it is ready, else NULL, with *pending set while a worker
// compiles it (the first call starts that) and clear once it has failed. The caller draws without it meanwhile.
//
// A pipeline without the march returns the same light in a scene without absorbers. The default
// one-path records are prebuilt (giRayPrewarm); any other GI_RAY_NO_ABSORBERS record compiles off the
// render thread and the ordinary variant traces until it is ready. Every lean record pairs with an
// ordinary one that is built already, so neither the last glass or water leaving the traced volume
// nor the first returning compiles anything on the render thread, and the records at most double.
// Whether the pipeline for these flags is built (as giRayCompileVariant would key it), without starting it. Render thread.
static bool giRayBuilt(GiPixel *s, GiRayKernel kernel, GiRayFlags flags) {
	if (s->materials) flags |= GI_RAY_MATERIALS;
	flags = giRayVariantFlags(kernel, flags);
	for (GiRayVariant *v = s->variants; v; v = v->next)
		if (v->kernel == kernel && v->flags == flags) return atomic_load_explicit(&v->ready, memory_order_acquire) && v->ray.pipeline;
	return false;
}
static GiRayPipeline *giRayAsyncQos(GiPixel *s, GiRayKernel kernel, GiRayFlags flags, bool *pending, qos_class_t qos) {
	bool ignored;
	if (!pending) pending = &ignored;
	*pending = false;
	if (s->materials) flags |= GI_RAY_MATERIALS;
	flags = giRayVariantFlags(kernel, flags);
	GiRayVariant *v = giRayStartQos(s, kernel, flags, qos);
	if (!v) return NULL;
	if (!atomic_load_explicit(&v->ready, memory_order_acquire)) {
		*pending = true;
		return NULL;
	}
	if (v->ray.pipeline) giHoldUsed(s, v);
	return v->ray.pipeline ? &v->ray : NULL;
}
// At utility: the lean pairs (giRayVariant), which only trace faster than the ordinary variant the frame draws meanwhile.
static GiRayPipeline *giRayAsync(GiPixel *s, GiRayKernel kernel, GiRayFlags flags, bool *pending) {
	return giRayAsyncQos(s, kernel, flags, pending, QOS_CLASS_UTILITY);
}
// Urgent: a frame is drawn without its feature, or held, until it is ready.
static GiRayPipeline *giRayAsyncUrgent(GiPixel *s, GiRayKernel kernel, GiRayFlags flags, bool *pending) {
	return giRayAsyncQos(s, kernel, flags, pending, giUrgentQos);
}
// A variant whose absence only means its feature is off this frame: giRayAsync in the game, compiled at once in fixtures.
static GiRayPipeline *giRayDeferred(GiPixel *s, GiRayKernel kernel, GiRayFlags flags, bool *pending) {
	if (pending) *pending = false;
	if (giTestHeld(kernel, flags)) return NULL; // (the replay: still building when the game traced this frame)
	return giRaySync ? giRayCompileVariant(s, kernel, flags) : giRayAsyncUrgent(s, kernel, flags, pending);
}
static GiRayPipeline *giRayVariant(GiPixel *s, GiRayKernel kernel, GiRayFlags flags) {
	if ((giRayVariantFlags(kernel, flags) & GI_RAY_NO_ABSORBERS) && !giTestHeld(kernel, flags)) {
		GiRayPipeline *lean = giRayAsync(s, kernel, flags, NULL);
		if (lean) return lean;
		flags &= ~GI_RAY_NO_ABSORBERS;
	}
	// Paired bounce lights and many lights only add code behind their function constants (48, 53); no shader reads their
	// control bits, so a pipeline without them traces exactly as with the switch off. Their pipeline compiles off the render
	// thread, and until it is ready (or if it fails) the frame traces as with the switch off: switching one on no longer
	// stops a frame for a ray pipeline compile.
	// The dimension ambient (59) likewise: until its pipeline is ready the trace zeroes the sky (giPixelTrace), which is the
	// Nether as with the switch off.
	// The clouds' shadow on the traced sun (55) too: until its pipeline is ready the sun is as with the switch off.
	// And the refracted sun under water (64), and light through leaves (67): until its pipeline is ready leaves reflect only,
	// as with the switch off.
	// And the light cache (GI_RAY_LIGHT_CACHE): until its pipeline is ready nothing deposits or reads, as with the switch off.
	// And the entities' shadows from placed lights (GI_RAY_ACTOR_SHADE): until its pipeline is ready they follow as before.
	// And the ground under the player's feet (GI_RAY_PLAYER_FEET): until its pipeline is ready it is as before.
	GiRayFlags deferred = giRayVariantFlags(kernel, flags) & (GI_RAY_SECOND_PAIR | GI_RAY_MANY_LIGHTS | GI_RAY_DIMENSIONS | GI_RAY_LOOK_CLOUD_SUN |
	                                                        GI_RAY_REFRACT_LIGHT | GI_RAY_LEAF_LIGHT | GI_RAY_LIGHT_CACHE |
	                                                        GI_RAY_LIGHT_CACHE_BOUNCE | GI_RAY_ACTOR_SHADE | GI_RAY_PLAYER_FEET);
	if (deferred) {
		GiRayPipeline *full = giRayDeferred(s, kernel, flags, NULL);
		if (full) return full;
		flags &= ~deferred;
	}
	GiRayPipeline *ray = giRayCompileVariant(s, kernel, flags);
	GiRayFlags fast = GI_RAY_SINGLE_PATH | GI_RAY_PREPARED_RECEIVER;
	// (a variant still compiling is no failure: no fallback for it, and none started)
	if (!ray && !s->framePending && kernel == GI_DIFFUSE_KERNEL && (flags & fast))
		ray = giRayCompileVariant(s, kernel, flags & ~fast);
	return ray;
}
#include "mcgiarchive.h"
// The composition pipelines (giComposeVariant) and the rough reflections' (mcgirough.h), each in a record like a ray
// variant's, kept for the tracer's life.
typedef struct GiComposeVariant {
	struct GiComposeVariant *next;
	uint32_t key;
	id pipeline; // owned; nil once a build failed
	atomic_bool ready;
	uint64_t askedNs; // when it was asked for (the wait ledger)
} GiComposeVariant;
// Its key: bit 0 wet, 1 packed, 2 highlights, 3 materials, 4 look emitters, 5 to 28 the pixel format; or one of the rough
// reflections' pipelines (constant 51): their composition (with bit 3 and the format, and bit 0 for the variant drawn in a
// wet composition's pass, mcopt.shade.ptgi.test.fixed.roughFold), filter kernels.
enum { GI_ROUGH_SPATIAL_KEY = 1u << 29, GI_ROUGH_TEMPORAL_KEY = 1u << 30, GI_ROUGH_COMPOSE_KEY = 1u << 31, GI_UPSCALE_KEY = 3u << 27 };
static void giComposeBuild(GiPixel *s, GiComposeVariant *v) {
	uint32_t key = v->key;
	bool wet = key & 1, packed = (key >> 1) & 1, highlights = (key >> 2) & 1, materials = (key >> 3) & 1, look = (key >> 4) & 1;
	int upscale = (int)((key & GI_UPSCALE_KEY) >> 27);
	MTLPixelFormat format = (MTLPixelFormat)((key & ~(GI_ROUGH_SPATIAL_KEY | GI_ROUGH_TEMPORAL_KEY | GI_ROUGH_COMPOSE_KEY | GI_UPSCALE_KEY)) >> 5);
	NSError *error = nil;
	if (key & (GI_ROUGH_SPATIAL_KEY | GI_ROUGH_TEMPORAL_KEY | GI_ROUGH_COMPOSE_KEY)) {
		MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
		bool on = true;
		[constants setConstantValue:&on type:MTLDataTypeBool atIndex:51];
		if (materials) [constants setConstantValue:&materials type:MTLDataTypeBool atIndex:58];
		NSString *name = key & GI_ROUGH_COMPOSE_KEY ? @"gi_rough_compose" : key & GI_ROUGH_TEMPORAL_KEY ? @"gi_rough_temporal" : @"gi_rough_spatial";
		id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:name constantValues:constants error:&error] autorelease];
		if (fn && (key & GI_ROUGH_COMPOSE_KEY)) {
			MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
			pd.vertexFunction = s->vs;
			pd.fragmentFunction = fn;
			pd.colorAttachments[0].pixelFormat = format;
			if (wet) {
				pd.colorAttachments[1].pixelFormat = MTLPixelFormatRG11B10Float; // (the water bed's light, left alone)
				pd.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
			}
			v->pipeline = giArchiveRender(s->device, pd, giArchiveKey(0xffu, key), &error);
		} else if (fn) {
			v->pipeline = [s->device newComputePipelineStateWithFunction:fn error:&error];
		}
		if (!v->pipeline) fprintf(stderr, "[mcopt] GI rough reflection %s: %s\n", name.UTF8String, error.localizedDescription.UTF8String ?: "missing function");
		return;
	}
	id<MTLFunction> fragment = wet ? s->wetFs : s->fs;
	if (packed || highlights || materials || look || upscale) {
		MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
		[constants setConstantValue:&wet type:MTLDataTypeBool atIndex:7];
		[constants setConstantValue:&packed type:MTLDataTypeBool atIndex:12];
		if (highlights) [constants setConstantValue:&highlights type:MTLDataTypeBool atIndex:46];
		if (materials) [constants setConstantValue:&materials type:MTLDataTypeBool atIndex:58];
		if (look) [constants setConstantValue:&look type:MTLDataTypeBool atIndex:61];
		if (upscale) [constants setConstantValue:&upscale type:MTLDataTypeInt atIndex:90];
		fragment = [[s->rayLibrary newFunctionWithName:@"gi_pixel_compose" constantValues:constants error:&error] autorelease];
	}
	id<MTLRenderPipelineState> pipeline = nil;
	if (fragment) {
		MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
		pd.vertexFunction = s->vs;
		pd.fragmentFunction = fragment;
		pd.colorAttachments[0].pixelFormat = format;
		if (wet) pd.colorAttachments[1].pixelFormat = MTLPixelFormatRG11B10Float;
		pipeline = giArchiveRender(s->device, pd, giArchiveKey(0xffu, key), &error);
	}
	if (!pipeline) fprintf(stderr, "[mcopt] GI compose: %s\n", error.localizedDescription.UTF8String);
	v->pipeline = pipeline;
}
// The record for a composition key, built at once in fixtures and on the preparation worker (on the render thread a stall
// like a ray pipeline's, giStall), else by a worker: NULL with *pending set until it is ready.
static GiComposeVariant *giComposeRecord(GiPixel *s, uint32_t key, bool *pending) {
	*pending = false;
	for (GiComposeVariant *v = s->composites; v; v = v->next)
		if (v->key == key) {
			if (atomic_load_explicit(&v->ready, memory_order_acquire)) return v;
			*pending = true;
			return NULL;
		}
	bool now = giRaySync || giPreparing;
	if (!now && !s->building) s->building = dispatch_group_create();
	GiComposeVariant *v = calloc(1, sizeof(*v));
	if (!v) return NULL;
	v->key = key;
	v->askedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	v->next = s->composites;
	s->composites = v;
	if (now || !s->building) {
		uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		@autoreleasepool { giComposeBuild(s, v); }
		giStall(start);
		atomic_store_explicit(&v->ready, true, memory_order_release);
		return v;
	}
	giUrgentBegin(1);
	dispatch_group_async(s->building, dispatch_get_global_queue(giUrgentQos, 0), ^{ // (a frame waits for it: urgent)
		giFlightJoin(GI_FLIGHT_COMPOSE, key);
		@autoreleasepool { giComposeBuild(s, v); }
		giFlightEnd(GI_FLIGHT_COMPOSE, key);
		atomic_store_explicit(&v->ready, true, memory_order_release);
		giUrgentEnd(1);
	});
	*pending = true;
	return NULL;
}
// The game: a variant a frame waiting for others will ask for once they are ready, started now (not waited for).
static void giRayDiscover(GiPixel *s, GiRayKernel kernel, GiRayFlags flags) {
	giRayAsyncUrgent(s, kernel, flags & ~GI_RAY_NO_ABSORBERS, NULL);
	if (flags & GI_RAY_NO_ABSORBERS) giRayAsync(s, kernel, flags, NULL);
}
#include "mcgicache.h"
#include "mcgirough.h"
#include "mcgishafts.h"
#include "mcgitranslucent.h"
#include "mcgireservoirs.h"
#include "mcgibounce.h"
// Polished metal mirrors: off (as with the option off) until their baseline pipeline has compiled off the render thread.
int mc_gipixel_mirrors(GiPixel *s) {
	return s && giRayDeferred(s, GI_MIRROR_KERNEL, 0, NULL) != NULL;
}
static _Atomic(GiPixel *) farRangeOwner;
static void giPixelFreeRest(GiPixel *s);
// Tracers whose release waits in the background for builds still in flight (mc_gipixel_free).
static dispatch_group_t giFreeing;
static dispatch_once_t giFreeingOnce;
// Waits up to ms for the tracers being freed in the background: GiWarmUp before it writes the binary archive, which their
// last builds add to. 1 if none is left. Any thread.
int mc_gipixel_frees_wait(int ms) {
	dispatch_once(&giFreeingOnce, ^{ giFreeing = dispatch_group_create(); });
	return dispatch_group_wait(giFreeing, dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * NSEC_PER_MSEC)) == 0;
}
// Render thread (or a worker for a tracer it built). What other state points at (the TAA guides, the volumes and mirror
// images later passes read, the distant range's guides) and what the next tracer's preparation reads (the records this one
// drew with) are let go here at once, with the images. A worker may still be compiling into a variant record or a pipeline
// slot (path tracing switched off, or the world left, while builds were in flight: once about 20 s): in the game the
// rest then waits for those builds and is released on a background queue, so the render thread never waits for a compile.
// Fixtures (GI_RAY_SYNC) and a tracer with nothing in flight release everything here, as before.
void mc_gipixel_free(GiPixel *s) {
	if (!s)
		return;
	if (s->farRange) {
		GiPixel *owner = s;
		atomic_compare_exchange_strong(&farRangeOwner, &owner, NULL);
	}
	giHoldRemember(s); // (the game: what this tracer drew with, for the next one's preparation; workers write no record's key)
	giPixelReleaseImages(s); // (and the TAA guides, taaGuideOwner: render-thread state)
	if (s->waterLight && currentWaterLight == s->waterLight) currentWaterLight = nil;
	if (s->waterReflection && currentWaterReflection == s->waterReflection) currentWaterReflection = nil;
	if (s->waterRefraction && currentWaterRefraction == s->waterRefraction) currentWaterRefraction = nil;
	if (s->glassReflection && currentGlassReflection == s->glassReflection) currentGlassReflection = currentGlassInfo = nil;
	if (s->waterColumns && currentWaterColumns == s->waterColumns) currentWaterColumns = nil;
	if (s->shaftVolume && currentShaftVolume == s->shaftVolume) currentShaftVolume = nil;
	if (s->translucentLight && currentTranslucentVolume == s->translucentLight) currentTranslucentVolume = nil;
	if (s->building && !giRaySync && dispatch_group_wait(s->building, DISPATCH_TIME_NOW) != 0) {
		dispatch_once(&giFreeingOnce, ^{ giFreeing = dispatch_group_create(); });
		dispatch_group_async(giFreeing, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ giPixelFreeRest(s); });
		return;
	}
	giPixelFreeRest(s);
}
static void giPixelFreeRest(GiPixel *s) {
	// A worker may still be compiling into a variant record.
	if (s->building) {
		dispatch_group_wait(s->building, DISPATCH_TIME_FOREVER);
		dispatch_release(s->building);
	}
	free(s->hold);
	[s->filter.temporalFunction release];
	[s->filter.spatialFunction release];
	[s->filter.temporal release];
	[s->filter.spatial release];
	[s->filter.temporalDetail release];
	[s->filter.spatialDetail release];
	for (int i = 0; i < 2; i++) [s->filter.temporalYoung[i] release];
	[s->filter.youngExcess release];
	for (int i = 0; i < 32; i++) [s->filter.temporalVariant[i] release];
	[s->filter.youngExcessSkip release];
	[s->youngTally release];
	for (int i = 0; i < 3; i++) [s->youngCounts[i] release];
	[s->youngCount release];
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
	[s->farBandFunction release];
	[s->farBand release];
	[s->farFunction release];
	[s->farTrace release];
	[s->farTraceCloud release];
	[s->actorCutout release];
	[s->actorCutoutFeet release];
	[s->emptyActors release];
	giFlickerFree(s);
	giEnergyFree(s);
	[s->energyTilesPipeline release];
	[s->energyApplyPipeline release];
	[s->unlitPipeline release];
	giReferenceFree(s);
	giReservoirsFree(s);
	giRoughRelease(s);
	giCacheRelease(s);
	giCacheBuildFree(s);
	[s->solarSamples release];
	[s->lightVertices release];
	giReuseRelease(&s->reuse);
	giActorsFree(s->actors);
	giActorsReleaseFrame(&s->mirrorActors);
	giPlayerReleaseFrame(&s->playerFrame);
	giPlayerFree(s->player);
	[s->windSlots release];
	[s->windPipeline release];
	[s->vs release];
	[s->fs release];
	[s->wetFs release];
	[s->environmentPipeline release];
	[s->sortVertices release];
	[s->environment release];
	[s->waterLight release];
	[s->waterReflection release];
	[s->waterRefraction release];
	[s->glassReflection release];
	[s->glassInfo release];
	[s->glassBlend release];
	[s->glassBlendRefract release];
	[s->glassBehind release];
	[s->glassSky release];
	[s->glassSkyDraw release];
	giReflectCacheRelease(s);
	[s->glassBricks release];
	[s->glassKinds release];
	[s->glassThrough release];
	[s->glassHalf release];
	[s->glassHalfInfo release];
	[s->glassHalfHits release];
	s->glassHalfHits = nil;
	[s->glassUpsample release];
	[s->glassUpsampleHits release];
	[s->glassCornerList release];
	[s->glassCornerSizes release];
	[s->glassList release];
	[s->glassListed release];
	[s->glassBricksPipeline release];
	giMirrorHistoryDrop(&s->glassHistory);
	giMirrorHistoryDrop(&s->waterHistory);
	[s->glassHistoryPipeline release];
	[s->waterHistoryPipeline release];
	[s->mirrorApplyPipeline release];
	[s->waterColumnsPipeline release];
	[s->waterColumns release];
	[s->glassBrickJob release];
	while (s->composites) {
		GiComposeVariant *current = s->composites;
		s->composites = current->next;
		[current->pipeline release];
		free(current);
	}
	[s->shaftVolume release];
	[s->translucentLight release];
	[s->translucentCount release];
	[s->translucentSpare[0] release];
	[s->translucentSpare[1] release];
	[s->prepareCompose release];
	[s->playerSunPipeline release];
	[s->plantGroundPipeline release];
	[s->prepareReceiver release];
	[s->highlightSlots release];
	[s->highlightLights release];
	[s->device release];
	free(s);
}
// The preparation's steps and their milliseconds, as the last giPixelBuild took them (mc_gipixel_prepare_steps): the
// library from source, the functions specialized from it, the small pipelines, the first frame's set started, the
// prewarmed ray pipelines, the wait for the side-by-side rest (the baseline ray pipeline, distant trace, filter, previews'
// kernels), and that rest's own wall time; then the whole. giPrepSerial (giwarm, GIWARM_PREP_SERIAL=1): the rest one after another, as before.
enum { GI_PREP_STEPS = 8 };
static double giPrepSteps[GI_PREP_STEPS];
static os_unfair_lock giPrepStepsLock = OS_UNFAIR_LOCK_INIT;
static int giPrepSerial;
void mc_gipixel_prepare_steps(double *out) {
	os_unfair_lock_lock(&giPrepStepsLock);
	memcpy(out, giPrepSteps, sizeof giPrepSteps);
	os_unfair_lock_unlock(&giPrepStepsLock);
}
static void giHoldStartRemembered(GiPixel *s);
static bool giFrameSettingsKnown(void);
static GiPixel *giPixelBuild(id<MTLDevice> device, NSString *source, char *err, int cap) {
	@autoreleasepool {
		bool probe = giWarmPrep;
		if (!mcGiDeviceSupported(device)) {
			snprintf(err, cap, "Experimental GI requires hardware ray tracing (Apple M3 or newer)");
			return NULL;
		}
		uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), t = t0;
		double steps[GI_PREP_STEPS] = {0};
#define GI_PREP_STEP(i) do { uint64_t n_ = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); steps[i] = (n_ - t) * 1e-6; t = n_; } while (0)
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
		GI_PREP_STEP(0);
		if (giWarmStop(probe)) return NULL;
		GiPixel *s = calloc(1, sizeof(*s));
		if (!s) {
			snprintf(err, cap, "Cannot allocate GI tracer");
			return NULL;
		}
		s->device = [device retain];
		s->leafTransmit = .5f; // (the author's back light at his default Leaf light, until Java sets it)
		s->lampEditReach = true; // (as in the game; fixtures turn it off with mc_gipixel_lamp_edit_reach to compare)
		s->rayLibrary = [lib retain];
		// The filter kernels declare function constant 57 (GI_TEST_DETAIL), so they are specialized here with it left
		// undefined: the kernels without the detail code. giFilterDetail builds the other pair.
		MTLFunctionConstantValues *plain = [[MTLFunctionConstantValues new] autorelease];
		s->filter.temporalFunction = [lib newFunctionWithName:@"gi_filter_temporal" constantValues:plain error:&e];
		s->filter.spatialFunction = [lib newFunctionWithName:@"gi_filter_spatial" constantValues:plain error:&e];
		// The distant kernels declare function constant 55 (look.cloudSun, ptgi_far.metal), specialized here with it left
		// undefined: the kernels without it. giFarCloudPipeline builds the trace with it.
		s->farFunction = [lib newFunctionWithName:@"gi_far_trace" constantValues:plain error:&e];
		s->farBandFunction = [lib newFunctionWithName:@"gi_far_band" constantValues:plain error:&e];
		s->vs = [lib newFunctionWithName:@"gi_pixel_vs"];
		MTLFunctionConstantValues *constants = [[MTLFunctionConstantValues new] autorelease];
		bool wet = false;
		[constants setConstantValue:&wet type:MTLDataTypeBool atIndex:7];
		s->fs = [lib newFunctionWithName:@"gi_pixel_compose" constantValues:constants error:&e];
		wet = true;
		[constants setConstantValue:&wet type:MTLDataTypeBool atIndex:7];
		s->wetFs = [lib newFunctionWithName:@"gi_pixel_compose" constantValues:constants error:&e];
		s->cutout = [lib newFunctionWithName:@"gi_cutout"];
		{
			// (both specialised: the plain one with 141 undefined; constants left unresolved fail the pipelines that link it)
			s->actorCutout = [lib newFunctionWithName:@"gi_entity_cutout" constantValues:[[MTLFunctionConstantValues new] autorelease] error:NULL];
			MTLFunctionConstantValues *feet = [[MTLFunctionConstantValues new] autorelease];
			bool on = true; // ptgi_entities.metal GI_PLAYER_FEET (mcopt.shade.ptgi.test.playerFeet): undefined in the plain cutout
			[feet setConstantValue:&on type:MTLDataTypeBool atIndex:141];
			s->actorCutoutFeet = [lib newFunctionWithName:@"gi_entity_cutout" constantValues:feet error:NULL];
		}
		s->emptyActors = [device newBufferWithLength:64 options:MTLResourceStorageModeShared];
		GI_PREP_STEP(1);
		if (giWarmStop(probe)) {
			mc_gipixel_free(s);
			return NULL;
		}
		id<MTLFunction> receiver = [[lib newFunctionWithName:@"gi_prepare_receiver"] autorelease];
		if (receiver) s->prepareReceiver = [device newComputePipelineStateWithFunction:receiver error:NULL];
		GI_PREP_STEP(2);
		// The rest that no ray record depends on, side by side on this thread's QoS while the ray pipelines build here (12
		// December 2026; one after another before): each writes only its own fields.
		dispatch_group_t rest = dispatch_group_create();
		dispatch_queue_t workers = dispatch_get_global_queue(qos_class_self(), 0);
		void (^aside)(dispatch_block_t) = ^(dispatch_block_t b) {
			if (giWarmStop(probe)) return;
			if (giPrepSerial) b();
			else dispatch_group_async(rest, workers, b);
		};
		uint64_t restStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		__block uint64_t restEnd = restStart;
		dispatch_block_t (^timed)(dispatch_block_t) = ^dispatch_block_t(dispatch_block_t b) {
			return [[^{
				if (giWarmStop(probe)) return;
				@autoreleasepool { b(); }
				uint64_t n = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
				@synchronized(rest) { if (n > restEnd) restEnd = n; }
			} copy] autorelease];
		};
		// mcopt.shade.ptgi.test.youngPaths.budget's count (mcgiyoung.h): built here with the tracer, off the render thread.
		aside(timed(^{
			id<MTLFunction> youngCount = [[lib newFunctionWithName:@"gi_young_count"] autorelease];
			if (youngCount) s->youngCount = [device newComputePipelineStateWithFunction:youngCount error:NULL];
		}));
		aside(timed(^{
			id<MTLFunction> prepare = [[lib newFunctionWithName:@"gi_prepare_compose"] autorelease];
			if (prepare) s->prepareCompose = [device newComputePipelineStateWithFunction:prepare error:NULL];
		}));
		aside(timed(^{
			id<MTLFunction> sun = [[lib newFunctionWithName:@"gi_player_sun"] autorelease];
			if (sun) s->playerSunPipeline = [device newComputePipelineStateWithFunction:sun error:NULL];
		}));
		aside(timed(^{
			id<MTLFunction> ground = [[lib newFunctionWithName:@"gi_plant_ground"] autorelease];
			if (ground) s->plantGroundPipeline = [device newComputePipelineStateWithFunction:ground error:NULL];
		}));
		aside(timed(^{
			id<MTLFunction> environment = [[lib newFunctionWithName:@"gi_prepare_environment"] autorelease];
			if (environment) s->environmentPipeline = [device newComputePipelineStateWithFunction:environment error:NULL];
			if (s->environmentPipeline)
				s->environment = giPixelTexture(s, MTLPixelFormatRGBA16Float, 32, 32, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI atmospheric environment");
		}));
		// (and the distant trace, which mc_gipixel_set_far would otherwise build on the render thread)
		bool preparing = giPreparing;
		if (preparing && s->farFunction) aside(timed(^{
			s->farTrace = [device newComputePipelineStateWithFunction:s->farFunction error:NULL];
			s->farTried = s->farTrace != nil;
		}));
		aside(timed(^{ giFilterCompile(s); }));
		// The small pipelines the previews build on their first frame (glass bricks, highlight lights), here
		// on the preparation worker instead of in that frame: plain functions, no specialization, so a few milliseconds each.
		// Each site still builds its own if this one failed.
		// (and gi_glass_upsample: the glass mirror's half grid, reflections.glassScale 2; the glass corner list and its sizes)
		// (and the light subpaths' sort, which the first frame with light subpaths builds otherwise)
		// (and the MetalFX energy switch's two kernels, mcgimetalfxenergy.h)
		// (and the refraction switch's water columns, gi_water_columns)
		// (and the mirrors' histories, gi_glass_history and gi_water_history)
		static NSString *const extras[] = {@"gi_glass_bricks", @"gi_highlight_lights", @"gi_glass_upsample",
		                                   @"gi_glass_corner_list", @"gi_glass_corner_sizes", @"gi_sort_light_vertices",
		                                   @"gi_metalfx_energy_tiles", @"gi_metalfx_energy_apply", @"gi_water_columns",
		                                   @"gi_glass_history", @"gi_water_history", @"gi_mirror_history_apply"};
		id<MTLComputePipelineState> *slots[] = {&s->glassBricksPipeline, &s->highlightLights, &s->glassUpsample,
		                                         &s->glassCornerList, &s->glassCornerSizes, &s->sortVertices,
		                                         &s->energyTilesPipeline, &s->energyApplyPipeline, &s->waterColumnsPipeline,
		                                         &s->glassHistoryPipeline, &s->waterHistoryPipeline, &s->mirrorApplyPipeline};
		for (int i = 0; i < 12; i++) {
			id<MTLComputePipelineState> *slot = slots[i];
			NSString *name = extras[i];
			aside(timed(^{
				// (specialized with no constant set: gi_glass_upsample declares the history's, 120, unset here)
				id<MTLFunction> fn = [[lib newFunctionWithName:name constantValues:[[MTLFunctionConstantValues new] autorelease]
				                                         error:NULL] autorelease];
				if (fn) *slot = [device newComputePipelineStateWithFunction:fn error:NULL];
			}));
		}
		// The game: what the last tracer (or the last session, mcopt-cache/ptgi) drew with, so that turning path tracing on
		// again starts with them (mcgihold.h): started now at the urgent QoS beside the rest, not waited for here.
		if (giPreparing && !probe) giHoldStartRemembered(s);
		GI_PREP_STEP(3);
		// The baseline ray pipeline beside the prewarmed ones (one after the other before), into a record of its own that
		// joins the tracer's list here once built.
		GiRayVariant *base = s->emptyActors && s->vs && s->fs ? calloc(1, sizeof(GiRayVariant)) : NULL;
		if (base) {
			base->kernel = GI_DIFFUSE_KERNEL;
			base->flags = giRayVariantFlags(GI_DIFFUSE_KERNEL, 0);
			aside(^{ if (!giWarmStop(probe)) @autoreleasepool { giRayBuildVariant(s, base); } });
		}
		// Actor, conductor, distant and mirror combinations remain lazy. The fixed one-path shapes below are a guess without
		// the settings' constants (materials, models, shared bounces...); with the settings known (the game, GiWarmUp) the
		// first frame's set started above is the real one, and this guess only took the compiler from it (12 December 2026).
		if (base && !giWarmStop(probe) && !giFrameSettingsKnown()) giRayPrewarm(s);
		if (giPreparing && probe && !giWarmStop(probe)) giHoldPrewarm(s);
		GI_PREP_STEP(4);
		dispatch_group_wait(rest, DISPATCH_TIME_FOREVER);
		dispatch_release(rest);
		bool baseline = base && base->ray.pipeline;
		if (base) {
			atomic_store_explicit(&base->ready, true, memory_order_relaxed); // published with the tracer
			base->next = s->variants;
			s->variants = base;
		}
		GI_PREP_STEP(5);
		steps[6] = (restEnd - restStart) * 1e-6;
		steps[7] = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) * 1e-6;
#undef GI_PREP_STEP
		if (!probe) {
			os_unfair_lock_lock(&giPrepStepsLock);
			memcpy(giPrepSteps, steps, sizeof steps);
			os_unfair_lock_unlock(&giPrepStepsLock);
		}
		if (!baseline) {
			snprintf(err,cap,"Cannot create baseline hardware ray or composition pipeline");
			mc_gipixel_free(s);
			return NULL;
		}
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

// The preparation worker's queue, shared with the warm-up (mc_gipixel_warm). Each block runs at giPipelineQos: utility
// unless the warm-up's test switch is off (mc_gipixel_pipeline_qos), where it is user-initiated as before. Metal's compiler
// service compiles a request at its sender's QoS: with four busy game-like threads, a cold preparation at user-initiated
// delayed their work by up to 175 ms and a user-interactive thread's by 189 ms; at utility by 8 ms, as with nothing compiling,
// for a preparation of 7.9 s instead of 5.3 s (tools/shade/giwarm, M4 Pro).
static qos_class_t giPipelineQos = QOS_CLASS_UTILITY;
void mc_gipixel_pipeline_qos(int lowered) {
	giPipelineQos = lowered ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED;
	giUrgentQos = lowered ? QOS_CLASS_USER_INITIATED : QOS_CLASS_UTILITY;
}
#include <Block.h>
static void giPipelineAsyncAt(qos_class_t qos, dispatch_block_t work) {
	static dispatch_queue_t queue;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		queue = dispatch_queue_create("mcopt.gi.pipeline", DISPATCH_QUEUE_SERIAL);
	});
	dispatch_block_t block = dispatch_block_create_with_qos_class(DISPATCH_BLOCK_ENFORCE_QOS_CLASS, qos, 0, work);
	dispatch_async(queue, block);
	Block_release(block);
}

// The next preparation at user-initiated instead of giPipelineQos (GiWarmUp: while the world-loading screen is up, nothing
// else needs the frame time and the frames wait for it; 12 December 2026). Any thread; read when the preparation is asked.
static _Atomic int giPrepareUrgent;
void mc_gipixel_prepare_urgent(int on) {
	atomic_store(&giPrepareUrgent, on != 0);
}
McGiPreparation *mc_gipixel_prepare(Ctx *ctx, const char *source) {
	@autoreleasepool {
		id<MTLDevice> device = ctx->device;
		NSString *text = [NSString stringWithUTF8String:source];
		if (!device || !text) return nil;
		McGiPreparation *job = [McGiPreparation new];
		// (needed now: the warm-up starts no new record until it has finished; the log line's counts start again here)
		for (int i = 0; i < 3; i++) atomic_store(&giUrgentAsked[i], 0);
		atomic_store(&giUrgentDone, 0);
		atomic_store(&giUrgentFirstNs, 0);
		atomic_store(&giUrgentLastNs, 0);
		atomic_store(&giUrgentReadyNs, 0);
		atomic_store(&giPrepStartNs, 0);
		atomic_store(&giPrepDoneNs, 0);
		atomic_store(&giPrepAskedNs, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
		giUrgentBegin(-1);
		giPipelineAsyncAt(atomic_load(&giPrepareUrgent) ? QOS_CLASS_USER_INITIATED : giPipelineQos, ^{
			@autoreleasepool {
				@synchronized(job) {
					if (job->abandoned) {
						giUrgentEnd(-1);
						return;
					}
				}
				atomic_store(&giPrepStartNs, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
				giPreparing = true;
				GiPixel *built = giPixelBuild(device, text, job->error, sizeof(job->error));
				giPreparing = false;
				@synchronized(job) {
					job->result = built;
					job->finished = YES;
				}
				atomic_store(&giPrepDoneNs, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
				giUrgentEnd(-1);
			}
		});
		return job;
	}
}

#include "mcgiwarm.h"

// Whether the preparation has finished (built or failed), without taking it: ShadeTerrain keeps the terrain's stage plain
// until then (GiWarmUp). Render thread.
int mc_gipixel_prepared(McGiPreparation *job) {
	@synchronized(job) { return job->finished ? 1 : 0; }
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
			// (the upscale trial: the render size, mcgimetalfxupscale.h)
			d.outputWidth = s->upscaleWanted ? s->renderW : w;
			d.outputHeight = s->upscaleWanted ? s->renderH : h;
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
			if (denoiser && s->upscaleWanted && !giUpscaleAllocate(s, w, h, usage.raw, usage.diffuse, usage.output)) {
				[s->denoiser release];
				s->denoiser = nil;
				giUpscaleRelease(s);
				return (GiGuideUsage){0};
			}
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
		bool guideWrite = !(s->fixedBits & GI_FIXED_GUIDE_WRITE) || s->mirrorsAsked;
		if (s->allocW != aw || s->allocH != ah || !s->material || !s->rasterDepth || !s->replaced || guideWrite != s->guideWrite) {
			giDropTaaOwner(s);
			[s->material release];
			[s->rasterDepth release];
			[s->replaced release];
			MTLTextureUsage use = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
			MTLTextureUsage write = guideWrite ? MTLTextureUsageShaderWrite : 0;
			s->material = giPixelTexture(s, MTLPixelFormatRGBA16Float, aw, ah, use | write, @"GI raster material");
			s->rasterDepth =
			    giPixelTexture(s, MTLPixelFormatR32Float, aw, ah, use, @"GI exact raster depth");
			s->replaced =
			    giPixelTexture(s, MTLPixelFormatRGBA16Float, aw, ah, use | write, @"GI previous lighting contribution");
			s->guideWrite = guideWrite;
			s->allocW = aw;
			s->allocH = ah;
			s->reset = 1;
		}
		// Callers selecting raw or compute lighting do not need the neural scaler or
		// its material textures. Rendering attachments retain their current lifetime.
		bool skipMetalFX = (allocationFlags & 2) != 0;
		bool resized = s->w != w || s->h != h || !s->raw || skipMetalFX != s->skipMetalFX;
		// (the upscale trial: its feed, or the render size its output has, changed; mcgimetalfxupscale.h)
		if (!skipMetalFX && (s->upscaleWanted != s->upscaleAllocated || (s->upscaled && (s->upscaleW != rw || s->upscaleH != rh))))
			resized = true;
		if (resized) s->youngResized = dynamicGrid && (s->w != w || s->h != h); // (mcgiyoung.h, youngPaths)
		if (resized) {
			giPixelReleaseImages(s);
			s->skipMetalFX = skipMetalFX;
			GiGuideUsage usage = skipMetalFX ? (GiGuideUsage){0} : giCreateDenoiser(s, w, h);
			s->upscaleAllocated = skipMetalFX ? 0 : s->upscaleWanted;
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
		if (mc_gi_timing_on) mc_gi_time_open(s->device, enc); // (the clears below are this frame's first stamps)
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
			if (s->white) { // (the upscale trial's white albedo)
				fixed.colorAttachments[2].texture=s->white;
				fixed.colorAttachments[2].loadAction=MTLLoadActionClear;
				fixed.colorAttachments[2].storeAction=MTLStoreActionStore;
				fixed.colorAttachments[2].clearColor=MTLClearColorMake(1,1,1,1);
			}
			if (mc_gi_timing_on) mc_gi_time_render(cb, fixed, GI_TIME_GUIDES);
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
		if (mc_gi_timing_on) mc_gi_time_render(cb, rp, GI_TIME_GUIDES);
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
// The sun's (or moon's) change counts against the brighter of it and the sky (a radiance: times pi, the light a surface
// facing it takes in). ShadeSky fades the sun out between 0.035 and -0.015 of sun height: at the end of that fade each
// step loses more than 15% of the sun's own light while the sun is under 1% of the sky's, and must not restart history.
static BOOL giPixelSunChanged(simd_float4 a, simd_float4 b, simd_float4 skyA, simd_float4 skyB) {
	float sky = (float)M_PI * fmaxf(simd_reduce_max(skyA.xyz), simd_reduce_max(skyB.xyz));
	float peak = fmaxf(sky, fmaxf(simd_reduce_max(a.xyz), simd_reduce_max(b.xyz)));
	return simd_reduce_max(simd_abs(a.xyz - b.xyz)) > fmaxf(.0001f, peak * .15f);
}
static BOOL giPixelLightingChanged(GiPixel *s, const GiPixelParams *p) {
	if (!s->hasLighting)
		return YES;
	if (giPixelSunChanged(s->previousSun, p->sun, s->previousSky, p->sky) || giPixelRadianceChanged(s->previousSky, p->sky))
		return YES;
	if (simd_reduce_max(p->sun.xyz) > .001f && simd_reduce_max(s->previousSun.xyz) > .001f) {
		float lengths = simd_length(s->previousLightDir.xyz) * simd_length(p->lightDir.xyz);
		if (lengths > 1e-8f && simd_dot(s->previousLightDir.xyz, p->lightDir.xyz) < lengths * .9961947f)
			return YES; // 5 degrees
	}
	return NO;
}
#include "mcgireference.h"
// The newest published geometry can invalidate reprojection on its first frame. Keep
// the temporal response to older publications spatially separate from that hard reject.
typedef struct {
	GiChanges geometry;
	GiEmitterEdit emitter;
	GiChanges earlier[3];
	// mcopt.shade.ptgi.test.lampEditReach: the publication's changed lamps one by one (local cell, peak change), and
	// lampInfo.x their number (0: more than four or the switch off: the box above alone), as ptgi_pixel.metal's GiChanges.
	simd_float4 lamps[4];
	simd_uint4 lampInfo;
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
#include "mcgilook.h"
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
	if (giRaySync) {
		if (!giRayVariant(s, GI_DIFFUSE_KERNEL, GI_RAY_ACTORS)) return 0;
	} else {
		// The game: the entities are recorded at once; until the pipelines with them are built GI holds the frame without
		// them (giHoldScene, mcgihold.h). Start the last trace's variants with them now. Only a failed baseline turns them off.
		GiRayFlags traced = (s->tracedFlags & ~(GI_RAY_NO_ABSORBERS | GI_RAY_MATERIALS)) | GI_RAY_ACTORS;
		giRayAsyncUrgent(s, GI_MIRROR_KERNEL, traced, NULL);
		giRayAsyncUrgent(s, GI_DIFFUSE_KERNEL, traced, NULL);
		bool building;
		if (!giRayAsyncUrgent(s, GI_DIFFUSE_KERNEL, GI_RAY_ACTORS, &building) && !building) return 0;
	}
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
// mcopt.shade.ptgi.test.reflections: this frame's player model (ShadePlayerGeometry), consumed by the next resolve. count 0
// frees it. measure 1 times the next build (mc_gipixel_player_cost). Returns 1 when the set is kept.
int mc_gipixel_player_set(GiPixel *s, const void *vertices, int quads, const GiPlayerDrawInput *draws, int count, int measure) {
	if (!s) return 0;
	if (count <= 0 || quads <= 0) {
		giPlayerFree(s->player);
		s->player = NULL;
		return 0;
	}
	if (!s->player) s->player = giPlayerNew(s->device);
	s->playerMeasure = measure != 0;
	return giPlayerSet(s->player, vertices, (uint32_t)quads, draws, (uint32_t)count);
}
// How the mirror shows the player's model: bit 0 flat magenta at full strength (placement check), bit 1 block light.
// mcopt.shade.ptgi.test.playerInLight: bit 2 records the model into the GI actors, so it blocks and bounces traced light;
// bit 3 the view is first person (the head is left out); bit 4 the entity tap runs ("Trace entity models"), so draws it
// records itself are left out. Bit 5: the model is for the light trace only ("You in reflections" off while "Your body" is
// on): no mirror structure is built, so the mirrors run as with no model captured.
// mcopt.shade.ptgi.test.playerSun: the author's soft shadow's spread, each frame the shadow is wanted (look bit 6): the tangent
// of his sun radius for the penumbra, his least blur in blocks and his near cascade's blocks per shadow texel.
void mc_gipixel_player_sun(GiPixel *s, float tanSun, float least, float blocksPerTexel) {
	if (!s) return;
	s->playerSunShape[0] = tanSun > 0 ? tanSun : 0;
	s->playerSunShape[1] = least > 0 ? least : 0;
	s->playerSunShape[2] = blocksPerTexel > 0 ? blocksPerTexel : 1.f / 32;
}
void mc_gipixel_player_look(GiPixel *s, int flags) {
	if (s) s->playerLook = (uint32_t)flags & 0xff7fu; // bits 8-15: the strength look in percent, for the placement check
}
uint32_t mc_gipixel_player_light_quads(GiPixel *s) {
	return s ? s->playerLightQuads : 0;
}
uint64_t mc_gipixel_player_stats(GiPixel *s) {
	return s ? ((uint64_t)s->playerDraws << 32u) | s->playerQuads : 0;
}
uint64_t mc_gipixel_player_cost(GiPixel *s) {
	return s ? ((uint64_t)s->playerBytes << 32u) | s->playerMicros : 0;
}
static GiFarParams giPixelFarParams(GiPixel *s, const GiPixelParams *p, GiScene *near);
// GI_TEST_HIGHLIGHTS, at the end of the trace encoder, whose bindings it shares (scene, cells, parameters, lights,
// exposure, absorbers, actors, guides): each 8-block tile picks its nearest placed lights, then every world pixel on a
// block with a built-in surface class gets its sun and lamp highlights (ptgi_highlights.metal), which compose adds.
// Nothing here runs, and nothing is allocated, while the switch is off.
static bool giPixelHighlights(GiPixel *s, GiScene *g, id<MTLComputeCommandEncoder> c, id<MTLCommandBuffer> cb,
                              const GiActorFrame *actors) {
	enum { tileLimit = 12, slots = 8 }; // 96-block scenes in 8-block tiles; GI_HIGHLIGHT_SLOTS
	if (!s->highlightTried) {
		s->highlightTried = true;
		NSError *error = nil;
		id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:@"gi_highlight_lights"] autorelease];
		if (fn) s->highlightLights = [s->device newComputePipelineStateWithFunction:fn error:&error];
		s->highlightSlots = [s->device newBufferWithLength:tileLimit * tileLimit * tileLimit * slots * sizeof(uint16_t)
		                                           options:MTLResourceStorageModePrivate];
		if (!s->highlightLights || !s->highlightSlots)
			fprintf(stderr, "[mcopt] GI highlights unavailable: %s\n", error.localizedDescription.UTF8String ?: "no memory");
	}
	uint32_t tiles = (g->params.info[0] + 7) / 8;
	if (!s->highlightLights || !s->highlightSlots || tiles > tileLimit) return false;
	if (!s->highlights)
		s->highlights = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->allocW, s->allocH,
		                               MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI specular highlights (test)");
	// (compiled off the render thread: no highlights until ready, as with the switch off). With the built-in materials on,
	// the classes their rough reflections cover are left out (function constant 58).
	GiRayFlags materials = s->materials ? GI_RAY_MATERIALS : 0;
	GiRayPipeline *ray = giRayDeferred(s, GI_HIGHLIGHT_KERNEL, (actors->scene ? GI_RAY_ACTORS : 0) | materials, NULL);
	bool withActors = ray && actors->scene;
	if (!ray && actors->scene) ray = giRayDeferred(s, GI_HIGHLIGHT_KERNEL, materials, NULL);
	if (!ray || !s->highlights) return false;
	[c setComputePipelineState:s->highlightLights];
	[c setBuffer:s->highlightSlots offset:0 atIndex:20];
	[c dispatchThreads:MTLSizeMake(tiles, tiles, tiles) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
	[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
	if (!giRayBind(c, cb, ray, g->texels, ray->actorAlpha ? actors->arguments : nil)) return false;
	[c setAccelerationStructure:withActors ? actors->scene : g->scene atBufferIndex:0];
	[c setTexture:s->highlights atIndex:27];
	[c dispatchThreads:MTLSizeMake(s->renderW, s->renderH, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	return true;
}
// GI_RAY_ACTOR_SHADE, before the actors are built: whether the player's model in the trace moved since last frame (its
// vertices or the camera's place), with its box this frame and last (in this frame's camera-relative space), and for each
// body that moved (the game's movers, then the player's model) the GI_ACTOR_LAMPS placed lights near it that light the most:
// within 16 blocks of the box around both its places, by brightest channel over the square of that distance (at least a
// quarter). gi_pixel_trace shortens a receiver's history by the share of its light that the body's shadow from those lamps
// changed (giActorShadowsMoved: the segments to seven spots of each lamp that meet the body's box, not widened, now against
// last frame), whichever lamp it sampled.
static void giActorShadeMovers(GiPixel *s, const GiScene *g, const GiPixelParams *p) {
	if (!s->actorShade) {
		s->actorShadeMoved = false;
		s->actorShadeHash = 0;
		return;
	}
	bool was = s->actorShadeMoved;
	s->actorShadeMoved = false;
	simd_float4 lamps[GI_ACTOR_LAMP_SLOTS * GI_ACTOR_LAMPS] = {};
	simd_float3 lo, hi;
	uint64_t hash;
	if (s->playerLightQuads && giPlayerBox(s->player, &lo, &hi, &hash)) {
		// (last frame's box where it lies now: boxes are camera-relative, and the grid offset moves against the camera)
		simd_float3 step = p->grid.xyz - s->actorShadeGrid;
		s->actorShadeMoved = hash != s->actorShadeHash || !simd_equal(s->actorShadeGrid, p->grid.xyz);
		s->actorShadePrevLo = s->actorShadeLo + step;
		s->actorShadePrevHi = s->actorShadeHi + step;
		if (!was && s->actorShadeMoved && s->actorShadeHash == 0) s->actorShadePrevLo = lo, s->actorShadePrevHi = hi;
		s->actorShadeHash = hash;
		s->actorShadeGrid = p->grid.xyz;
		s->actorShadeLo = lo;
		s->actorShadeHi = hi;
	} else
		s->actorShadeHash = 0;
	uint32_t movers = MIN(p->movers.x, 32u);
	if (!s->actorShade || !g->lights || !g->lightCount || (!movers && !s->actorShadeMoved)) {
		giActorsSetLamps(s->actors, lamps);
		return;
	}
	const GiLight *lights = g->lights.contents;
	for (uint32_t m = 0; m < GI_ACTOR_LAMP_SLOTS; m++) {
		simd_float3 a, b;
		if (m < movers) {
			simd_float3 t = p->moverBounds[3 * m + 2].xyz;
			a = simd_min(p->moverBounds[3 * m].xyz, p->moverBounds[3 * m].xyz - t);
			b = simd_max(p->moverBounds[3 * m + 1].xyz, p->moverBounds[3 * m + 1].xyz - t);
		} else if (m == GI_ACTOR_LAMP_SLOTS - 1 && s->actorShadeMoved) {
			a = simd_min(s->actorShadeLo, s->actorShadePrevLo);
			b = simd_max(s->actorShadeHi, s->actorShadePrevHi);
		} else continue;
		float best[GI_ACTOR_LAMPS] = {0};
		for (uint32_t j = 0; j < g->lightCount; j++) {
			simd_float3 at = lights[j].position.xyz + p->grid.xyz;
			simd_float3 out = simd_max(simd_max(a - at, at - b), 0);
			float d2 = simd_dot(out, out);
			if (d2 > 16 * 16) continue;
			simd_float3 power = lights[j].power.xyz;
			float score = MAX(power.x, MAX(power.y, power.z)) / MAX(d2, .25f);
			if (!(score > best[GI_ACTOR_LAMPS - 1])) continue;
			int k = GI_ACTOR_LAMPS - 1;
			for (; k > 0 && score > best[k - 1]; k--) {
				best[k] = best[k - 1];
				lamps[m * GI_ACTOR_LAMPS + k] = lamps[m * GI_ACTOR_LAMPS + k - 1];
			}
			best[k] = score;
			lamps[m * GI_ACTOR_LAMPS + k] = (simd_float4){at.x, at.y, at.z, MAX(MAX(power.x, power.y), MAX(power.z, 1e-6f))};
		}
	}
	giActorsSetLamps(s->actors, lamps);
}
// The test capture's record of the trace (mcgicapture.h GiCaptureTrace): what each dispatch ran with, in all 64 bits, and
// the switches behind it. A few stores a traced frame, as the notes.
static void giCaptureTraceNote(GiPixel *s, GiScene *g, const GiRayPipeline *diffuse, const GiRayPipeline *direct,
                               const GiRayPipeline *bounce, const GiPixelParams *traceParams) {
	GiCaptureTrace *t = &giCaptureTrace;
	t->ran = 1;
	t->diffuse = diffuse->flags & ~(GiRayFlags)GI_RAY_NO_ABSORBERS;
	t->direct = direct ? direct->flags & ~(GiRayFlags)GI_RAY_NO_ABSORBERS : 0;
	t->bounce = bounce ? bounce->flags & ~(GiRayFlags)GI_RAY_NO_ABSORBERS : 0;
	t->reuse = 0; // (set once the reuse pass is encoded)
	t->sceneSerial = g->serial;
	t->youngSchedule = s->youngSchedule;
	t->lightCache = (s->lightCache ? 1u : 0u) | (s->lightCacheBounce ? 2u : 0u);
	t->cacheLive = s->cache && s->cache->live;
	t->cacheSpacing = s->cache ? s->cache->args.bounceSpacing : giCacheTune[0] > 0 ? (int32_t)giCacheTune[0] : GI_CACHE_BOUNCE_SPACING;
	t->cacheConfident = s->cache ? s->cache->args.bounceConfident : giCacheTune[1] > 0 ? giCacheTune[1] : GI_CACHE_BOUNCE_CONFIDENT;
	t->cacheRefresh = s->cache ? s->cache->args.bounceRefresh : giCacheTune[2] > 0 ? (uint32_t)giCacheTune[2] : GI_CACHE_BOUNCE_REFRESH;
	t->bounceCycle = s->bounceCycle;
	t->bounceTurn = traceParams->moverBounds[80].w;
	t->youngPaths = s->youngPaths;
	t->youngBudget = s->youngBudget;
	t->youngLane = traceParams->moverBounds[86].w;
	t->entityShade = s->actorShade;
	t->playerFeet = s->playerFeet;
}
// A frame the trace gives up on after giCaptureTraceNote (a bind failure, a kernel still building): it is not drawn, so the
// capture records no dispatch and no variant for it, as for a frame that traced nothing.
static void giCaptureUntraced(void) {
	giCaptureNotes[GI_NOTE_DIFFUSE] = giCaptureNotes[GI_NOTE_MIRROR] = ~0u;
	giCaptureTrace.ran = 0;
}
static BOOL giPixelTrace(GiPixel *s, GiScene *g, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p,
                         id<MTLTexture> depth, id<MTLBuffer> gpu, const GiActorFrame *actors, GiEmitterEdit emitter,
                         const GiLightEdits *lights) {
	const GiFarScene *outer = mc_fargi_scene(s->far);
	bool connected = outer && s->farTrace && !(s->sceneHeld & GI_RAY_DISTANT);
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
	// A light edit (a lamp placed, removed or switched) restarts receivers in the trace by an inverse-square bound
	// against this frame's one noisy sample, without regard to walls. With GI_TEST_LIGHT_EDITS the compute filter
	// answers it as well (giLightEditHistory): by the share of each receiver's settled light the edit can account
	// for, where the lamp can reach the receiver. For a lamp switched once the trace's restart stays, so no receiver
	// follows later than without the switch: light that comes round a corner (through a doorway, off the next
	// room's walls) is beyond what the filter's sight tests find. For a clock (the same lamps again within 64 frames)
	// the trace's restart is withheld and the filter alone answers, so receivers behind a wall and those the lamp
	// barely lights keep their history through the blinking. The light memory always needs the trace to know.
	// The same lamps switching again within about a second are a clock: minimum.w is then 2, and the filter answers
	// only where their share is larger (GI_LIGHT_EDIT_REPEAT), so a lamp that blinks does not keep every receiver it
	// reaches at a history of a few frames.
	if (s->lightEditAge < 1 << 20) s->lightEditAge++;
	if (s->lightEditsWanted && filterEdits && changes.emitter.minimum.w > 0) {
		int count = lights->count >= 1 && lights->count <= 4 ? lights->count : 0;
		bool again = s->lightEditAge <= 64 && count == s->lightEditCount;
		for (int i = 0; i < count && again; i++) again = simd_all(lights->at[i].xyz == s->lightEditCells[i].xyz);
		if (!count) again = again && simd_all(changes.emitter.minimum.xyz == s->lightEditCells[0].xyz) &&
		                    simd_all(changes.emitter.maximum.xyz == s->lightEditCells[1].xyz);
		for (int i = 0; i < count; i++) {
			simd_float4 at = lights->at[i];
			s->filterEdits[4 + i].minimum = (simd_float4){at.x, at.y, at.z, again ? 2 : 1};
			s->filterEdits[4 + i].maximum = (simd_float4){at.x + 1, at.y + 1, at.z + 1, at.w};
			s->lightEditCells[i] = at;
		}
		if (!count) {
			s->filterEdits[4].minimum = changes.emitter.minimum;
			s->filterEdits[4].maximum = changes.emitter.maximum;
			s->filterEdits[4].maximum.w = changes.emitter.minimum.w;
			s->filterEdits[4].minimum.w = again ? 2 : 1;
			s->lightEditCells[0] = changes.emitter.minimum;
			s->lightEditCells[1] = changes.emitter.maximum;
		}
		s->lightEditCount = count;
		s->lightEditAge = 0;
		if (again && !(p->control.x & GI_TRY_LIGHT_MEMORY)) changes.emitter.minimum.w = 0;
	}
	// The changed lamps one by one, for the trace's bounded restart (mcopt.shade.ptgi.test.lampEditReach).
	if (changes.emitter.minimum.w > 0) {
		if (s->lampEditReach && lights->count >= 1 && lights->count <= 4) {
			for (int i = 0; i < lights->count; i++)
				changes.lamps[i] = (simd_float4){lights->at[i].x, lights->at[i].y, lights->at[i].z, lights->peak[i]};
			changes.lampInfo.x = (uint32_t)lights->count;
		}
	}
	// Receivers this close to the changed cells lose their reprojection on the publication frame.
	if (changes.geometry.maximum.w > 0) changes.geometry.maximum.w = filterEdits ? 1e-6f : 6.0f;
	// With only point lights (or none), the surface distribution is identical and no
	// diffuse ray can hit an emitter. Keep the cheaper terminal visibility query.
	GiPixelParams traceParams = *p;
	// GI_RAY_ACTOR_SHADE: the player's model as one more mover (giActorShadeMovers): its box now at moverBounds[70..75].w,
	// last frame's at [64..69].w, 1 at [76].w.
	if (s->actorShadeMoved)
		for (int k = 0; k < 3; k++) {
			traceParams.moverBounds[64 + k].w = s->actorShadePrevLo[k];
			traceParams.moverBounds[67 + k].w = s->actorShadePrevHi[k];
			traceParams.moverBounds[70 + k].w = s->actorShadeLo[k];
			traceParams.moverBounds[73 + k].w = s->actorShadeHi[k];
		}
	traceParams.moverBounds[76].w = s->actorShadeMoved;
	traceParams.control.x &= ~(1u<<20);
	// GI_TEST_SURFACE_PATHS: where surface emitters light the scene (lava), most of a receiver's noise is which way its
	// first bounce goes: the bright patches their light falls on cover a small part of its hemisphere. Light subpaths
	// reach those patches from the emitter's side, so the switch starts them (four candidates per connection, unless
	// "Emitter path samples" asks for a number) from surface emitters only and connects them at the receiver and, with
	// two or more bounces, at its first hit (bit 21). Point lights keep next-event estimation alone (function constant
	// 56): their subpaths added noise in a torch-lit hall. Without a surface emitter the frame is the switch-off frame.
	bool surfacePaths = (p->control.x & GI_TEST_SURFACE_PATHS) && p->settings.w > 1.5f && g->areaLightCount;
	traceParams.control.x &= ~(GI_TEST_SURFACE_PATHS | GI_TEST_BOUNCE_RESERVOIRS);
	if (surfacePaths) {
		if (!((traceParams.control.x >> 16u) & 15u)) traceParams.control.x |= 4u << 16u;
		if (traceParams.control.y > 1) traceParams.control.x |= 1u << 21;
	}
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
	bool previouslyReused = s->reuse.ready, newEpoch = false;
	// The light cache's table for this frame (mcgicache.h): its resolve runs before the trace. It binds the deep-bounce
	// cache's buffer slot in the trace, so that cache stands aside while it is on.
	bool cache = giCacheBegin(s, cb, p, g, emitter, lights);
	// The deep diffuse cache assumes fixed visibility throughout its epoch.
	bool staticVisibility = !actors->scene && !connected && s->windQuads == 0;
	bool reuse = !cache && giReusePrepare(&s->reuse, s->device, s->rayLibrary, cb, g, p, staticVisibility, &newEpoch);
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
	// mcopt.shade.ptgi.test.youngPaths (mcgiyoung.h): the path budget by history length.
	s->youngSchedule = giYoungSchedule(s, p, filterEdits, giPixelLightingChanged(s, p), reuse);
	// The schedule refines a frame that is drawn as well without it: while its pipeline (the last frame's with the schedule)
	// builds, this frame traces without it, as the frames before it did, and never waits (12 December 2026; before, the
	// schedule's first frame waited about 3 s for it in a cold start).
	if (s->youngSchedule && !giRaySync && s->youngLastFlags) {
		bool pending = false;
		GiRayFlags want = (s->youngLastFlags & ~(GI_RAY_YOUNG_PATHS | GI_RAY_YOUNG_SKIP | GI_RAY_SINGLE_PATH)) | s->youngSchedule;
		if (!giRayAsyncUrgent(s, GI_DIFFUSE_KERNEL, want, &pending) && pending) s->youngSchedule = 0;
	}
	if (giTestHeld(GI_DIFFUSE_KERNEL, s->youngSchedule)) s->youngSchedule = 0; // (the replay, as just above in the game)
	if (s->youngSchedule && s->youngQuieted) traceParams.moverBounds[86].w = 1; // (the frames after a resize: no added paths)
	else if (s->youngSchedule & GI_RAY_YOUNG_PATHS) traceParams.moverBounds[86].w = -giYoungBudgetChance(s); // (0: no budget)
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_TRACE, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
	c.label = @"GI per-pixel hardware paths";
	s->environmentReady = giPrepareEnvironment(s,c,p);
	giLookCloudSunBind(s,c);
	traceParams.environment.w = s->environmentReady;
	[c setTexture:s->environment ?: s->material atIndex:22];
	bool guide = p->sun.w > 0 && g->portalCount && (simd_any(p->sky.xyz > 0) || (p->sun.w > 2.5 && simd_any(p->sun.xyz > 0)));
	id<MTLBuffer> actorArgs = actors->arguments ?: s->emptyActors;
	[c setBuffer:actorArgs offset:0 atIndex:21];
	GiRayFlags flags = (actors->scene ? GI_RAY_ACTORS : 0) | (g->absorbers.minimum.w ? 0 : GI_RAY_NO_ABSORBERS);
	if (s->actorShade && actors->scene && (p->movers.w & 1u)) flags |= GI_RAY_ACTOR_SHADE; // (the marks live in the entity history)
	if (s->playerFeet && actors->scene && s->playerLightQuads && (s->playerLook & 8u)) flags |= GI_RAY_PLAYER_FEET; // (first person)
	// A fixed one-path budget removes the sample loop without changing its sequence.
	// Fractional budgets retain the spatially interleaved scheduling in giPathBudget.
	if ((p->control.x & 0x30fu) == 1u && !s->youngSchedule) flags |= GI_RAY_SINGLE_PATH;
	flags |= s->youngSchedule; // (the schedule's added paths need the sample loop)
	if (s->prepareReceiver && !(s->sceneHeld & GI_RAY_PREPARED_RECEIVER) && p->settings.z > 1.5f && simd_all(p->screen.xy > 1.9f * p->screen.zw) &&
	    simd_all(p->screen.xy <= 4.f * p->screen.zw)) flags |= GI_RAY_PREPARED_RECEIVER;
	bool lightPaths=((traceParams.control.x>>16u)&15u) && p->settings.w>.5f && g->lightCount && (!g->areaLightCount || p->settings.w>1.5f);
	if (lightPaths) flags |= GI_RAY_LIGHT_PATHS | (surfacePaths ? GI_RAY_SURFACE_PATHS : 0);

	if (p->conductor.x>0 && g->relayedSun.w) flags |= GI_RAY_CONDUCTORS;
	if ((flags & GI_RAY_CONDUCTORS) && p->conductor.y > 0 && g->mirrorLights) {
		const uint32_t *counts = g->mirrorLights.contents;
		if (moving || (p->settings.w > .5f && counts[1])) flags |= GI_RAY_MIRROR_POINTS;
	}
	if (reuse) flags |= GI_RAY_REUSE;
	if (remember) flags |= GI_RAY_LIGHT_MEMORY;
	// The many-light trial changes only how stationary emitters are chosen; without two of them it has nothing to choose.
	if ((p->control.x & GI_TRY_MANY_LIGHTS) && traceParams.settings.w > .5f && g->lightCount > 1) flags |= GI_RAY_MANY_LIGHTS;
	if (reuseBounces) flags |= GI_RAY_BOUNCE_REUSE;
	if (p->control.x & GI_TRY_SECOND_PAIR) flags |= GI_RAY_SECOND_PAIR;
	// Entity lights tagged in the moving-light ring (DynLights) are decoded only by this variant.
	if ((p->control.x & GI_TEST_ENTITY_LIGHTS) && moving) flags |= GI_RAY_ENTITY_LIGHTS;
	// Only the dimensions test switch sends sky.w 2 (a dimension without sky light): its ambient floor and no sky rays.
	bool dimensions = p->sky.w > 1.5f;
	if (dimensions) flags |= GI_RAY_DIMENSIONS;
	if (giLookCloudSunOn(s)) flags |= GI_RAY_LOOK_CLOUD_SUN;
	// The refraction preview bends the sun and the rays leaving water; without water in the volume there is nothing to bend.
	if (s->refraction && g->absorbers.maximum.w) flags |= GI_RAY_REFRACT_LIGHT;
	if (s->leafLight) flags |= GI_RAY_LEAF_LIGHT; // (GI_TEST_LEAF_LIGHT, cleared from the word before the trace)
	if (cache) flags |= GI_RAY_LIGHT_CACHE | (s->lightCacheBounce && p->control.y >= 2 ? GI_RAY_LIGHT_CACHE_BOUNCE : 0);
	// Sun mode 3 traces each receiver's window-sun donor in the path kernel; higher modes read the shared cache
	// below, which falls back to mode 3 (and this variant) if its pass cannot run.
	if (guide && p->sun.w > 2.5f && p->sun.w <= 3.5f && simd_any(p->sun.xyz > 0)) flags |= GI_RAY_LIVE_SOLAR;
	GiRayFlags rayFlags = flags | (guide ? GI_RAY_APERTURES : 0);
	// Compile the extra source connections only when they can sample a path.
	// A failed optional specialization keeps the existing diffuse integrator.
	if (p->control.y > 1 && (traceParams.control.x & (1u<<21)) &&
	    (lightPaths || (guide && p->sun.w > 3.5f && simd_any(p->sun.xyz > 0)))) {
		GiRayFlags requested = rayFlags | GI_RAY_SECONDARY | (connected ? GI_RAY_DISTANT : 0);
		if (giRayVariant(s, GI_DIFFUSE_KERNEL, requested)) {
			flags |= GI_RAY_SECONDARY;
			rayFlags |= GI_RAY_SECONDARY;
		}
	}
	// Bounce sample reuse (mcgireservoirs.h): the path kernel hands the first bounce's sample to a pass of its own. Not
	// with the deep-bounce cache or light subpaths, whose estimators at and after the first hit are weighted by the
	// receiver's own densities, nor under the reference image, which is the plain estimator's mean. Both pipelines must
	// exist before the trace leaves the sample out of its light.
	// mcopt.shade.ptgi.test.bounceScale (mcgibounce.h) traces bounce on a lattice and needs this reuse to give it to every
	// texel: it turns the reuse on. Not with the remembered bounces, whose estimators at the receiver take the whole path,
	// nor with reservoirs kept between frames (a test). With the young paths' skip the lattice turns every second frame
	// (giBounceFrame), so that a settled tile's traced frames meet each texel's turn. With the light cache (mcgicache.h)
	// the bounce pass reads and feeds its bounce part at the first bounce vertex, and the receiver's deposit takes its
	// bounce in the reuse pass.
	bool split = s->bounceCycle > 1 && !reuse && !lightPaths && !s->reference && !reuseBounces &&
	             giReservoirCap(s->reservoirs) == 0;
	bool reservoirs = ((p->control.x & GI_TEST_BOUNCE_RESERVOIRS) || split) && !reuse && !lightPaths && !s->reference;
	GiRayPipeline *resample = NULL;
	// Shared bounces refine a frame that is drawn as well without them (not the bounce lattice, which needs them): while
	// either pipeline builds, this frame traces without them and does not wait (12 December 2026).
	if (reservoirs && !split && !giRaySync) {
		bool a = false, b = false;
		GiRayKernel kernel = giReservoirCap(s->reservoirs) ? GI_RESERVOIR_HISTORY_KERNEL : GI_RESERVOIR_KERNEL;
		bool readyA = giRayAsyncUrgent(s, kernel, flags, &a) != NULL || !a;
		bool readyB = giRayAsyncUrgent(s, GI_DIFFUSE_KERNEL, rayFlags | GI_RAY_RESERVOIRS | (connected ? GI_RAY_DISTANT : 0), &b) != NULL || !b;
		// Without them only if the plain kernel is ready already: one not even started would be a whole cold compile
		// beside the pair in flight, so the frame waits for the pair instead (a cold start waited 2.1 s for the plain one).
		if ((!readyA || !readyB) && giRayBuilt(s, GI_DIFFUSE_KERNEL, rayFlags | (connected ? GI_RAY_DISTANT : 0))) reservoirs = false;
	}
	if (reservoirs) {
		reservoirs = giReservoirsEnsure(s) && (resample = giRayVariant(s, giReservoirCap(s->reservoirs) ? GI_RESERVOIR_HISTORY_KERNEL : GI_RESERVOIR_KERNEL, flags)) != NULL &&
		             giRayVariant(s, GI_DIFFUSE_KERNEL, rayFlags | GI_RAY_RESERVOIRS | (connected ? GI_RAY_DISTANT : 0)) != NULL;
		if (reservoirs) {
			flags |= GI_RAY_RESERVOIRS;
			rayFlags |= GI_RAY_RESERVOIRS;
		}
	}
	GiRayPipeline *diffuse = connected ? giRayVariant(s, GI_DIFFUSE_KERNEL, rayFlags | GI_RAY_DISTANT) : NULL;
	// (In the game a pipeline still building is no failure (s->framePending): none of the fallbacks below runs for it, and
	// the frame is not drawn.)
	if (connected && !diffuse && !s->framePending && (flags & GI_RAY_MIRROR_POINTS)) {
		diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,(rayFlags & ~GI_RAY_MIRROR_POINTS) | GI_RAY_DISTANT);
		if (diffuse) flags &= ~GI_RAY_MIRROR_POINTS;
	}
	connected = diffuse != NULL || (connected && s->framePending);
	if (diffuse && connected) {
		GiFarParams region = giPixelFarParams(s, p, g);
		[c setAccelerationStructure:outer->scene atBufferIndex:16];
		[c setBuffer:outer->data offset:0 atIndex:17];
		[c setBytes:&region length:sizeof(region) atIndex:18];
	} else if (!connected) {
		diffuse = giRayVariant(s, GI_DIFFUSE_KERNEL, rayFlags);
		if (!diffuse && reuse && !s->framePending) {
			giReuseDiscard(&s->reuse);
			s->reuse.failed = true;
			s->reset = 1;
			flags &= ~GI_RAY_REUSE;
			reuse = false;
			diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags | (guide ? GI_RAY_APERTURES : 0));
		}
		if (!diffuse && !s->framePending && (flags & GI_RAY_MIRROR_POINTS)) {
			flags &= ~GI_RAY_MIRROR_POINTS;
			diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags | (guide ? GI_RAY_APERTURES : 0));
		}
		if (!diffuse && !s->framePending && guide) diffuse = giRayVariant(s, GI_DIFFUSE_KERNEL, flags);
	}
	if (s->connectedLast != connected) s->reset = 1;
	s->connectedLast = connected;
	if (!diffuse && !s->framePending && (flags & GI_RAY_CONDUCTORS)) {
		flags &= ~(GI_RAY_CONDUCTORS|GI_RAY_MIRROR_POINTS);
		diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags | (guide ? GI_RAY_APERTURES : 0));
		if (!diffuse && !s->framePending && guide) diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags);
	}
	// A device may reject a complex specialization. Disable both reciprocal
	// camera weights and the source pass together in the simpler variant.
	if (!diffuse && !s->framePending && (flags & GI_RAY_LIGHT_PATHS)) {
		flags &= ~GI_RAY_LIGHT_PATHS;
		diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags | (guide ? GI_RAY_APERTURES : 0));
		if (!diffuse && !s->framePending && guide) diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags);
	}
	// Keep the same Metal pipeline as the hand appears or disappears. A valid
	// output binding is available even when this dispatch does not write it.
	s->separatedHand = traceParams.moving.w > 1.5f && traceParams.settings.z > 1.5f && traceParams.settings.y != 3 && giFilterBuild(s);
	if (!s->separatedHand && traceParams.moving.w > 1.5f) traceParams.moving.w = 1;
	if (diffuse) s->tracedFlags = diffuse->flags;
	// A pipeline without the ambient floor would read sky.w 2 as the End's sky: no environment light rather than that.
	if (dimensions && diffuse && !(diffuse->flags & GI_RAY_DIMENSIONS)) traceParams.sky = (simd_float4){0};
	if (s->framePending) {
		// The game, a pipeline still building: not this frame. Start what it would ask for after the trace too, so that
		// those compiles run beside the trace's rather than after it.
		GiRayFlags traced = rayFlags | (outer && s->farTrace ? GI_RAY_DISTANT : 0);
		if (flags & GI_RAY_LIGHT_PATHS)
			giRayDiscover(s, GI_LIGHT_KERNEL, traced & (GI_RAY_ACTORS | GI_RAY_CONDUCTORS | GI_RAY_APERTURES | GI_RAY_NO_ABSORBERS | GI_RAY_SURFACE_PATHS));
		if (guide && traceParams.sun.w > 3.5f && simd_any(p->sun.xyz > 0))
			giRayDiscover(s, GI_SOLAR_KERNEL, flags | (traced & GI_RAY_DISTANT));
		if (p->lightDir.w > .5f)
			giRayDiscover(s, GI_MIRROR_KERNEL, flags | (p->lightDir.w > 1.5f && p->settings.z > .5f && p->settings.y != 3 ? GI_RAY_MIRROR_HISTORY : 0));
		[c endEncoding]; [c release];
		return NO;
	}
	if (!diffuse || !giRayBind(c, cb, diffuse, g->texels, actors->arguments)) {
		[c endEncoding]; [c release];
		return NO;
	}
	reservoirs = reservoirs && (diffuse->flags & GI_RAY_RESERVOIRS);
	// The light cache with bounce sample reuse (mcgicache.h): the reuse pass adds each receiver's bounce to the deposit the
	// path kernel recorded, so both have the cache or neither (a record not written this frame is never read).
	id<MTLTexture> cacheRecord = reservoirs && (diffuse->flags & GI_RAY_LIGHT_CACHE) ? giReservoirsCacheRecord(s) : nil;
	if (reservoirs && (resample->flags & GI_RAY_LIGHT_CACHE) && !cacheRecord) {
		resample = giRayVariant(s, GI_RESERVOIR_KERNEL, resample->flags & ~GI_RAY_LIGHT_CACHE);
		if (!resample) reservoirs = false;
	}
	// The split's three pipelines; until each is ready (in the game) the frame traces as without it.
	GiRayPipeline *directPass = NULL, *bouncePass = NULL;
	if (split && reservoirs && giBounceResidual(s)) {
		directPass = giRayDeferred(s, GI_DIFFUSE_KERNEL, diffuse->flags | GI_RAY_BOUNCE_SPLIT, NULL);
		bouncePass = directPass ? giRayDeferred(s, GI_DIFFUSE_KERNEL, diffuse->flags | GI_RAY_BOUNCE_PASS, NULL) : NULL;
		GiRayPipeline *lattice = bouncePass ? giRayDeferred(s, GI_RESERVOIR_KERNEL, resample->flags | GI_RAY_BOUNCE_SPLIT, NULL) : NULL;
		if (lattice) resample = lattice;
		else bouncePass = NULL;
	}
	split = bouncePass != NULL;
	traceParams.moverBounds[80].w = split ? (s->youngPaths & 2u ? -1.f : 1.f) * (float)s->bounceCycle : 0;
	// Captures name the estimator; whether its lean build (GI_RAY_NO_ABSORBERS) was ready yet is a timing detail. The notes
	// keep flags 0-31 of the base pipeline, as captures always had them; giCaptureTrace keeps every dispatch in all 64 bits.
	giCaptureNotes[GI_NOTE_DIFFUSE] = (uint32_t)(diffuse->flags & ~GI_RAY_NO_ABSORBERS);
	giCaptureTraceNote(s, g, diffuse, split ? directPass : NULL, split ? bouncePass : NULL, &traceParams);
	if (reuse) {
		[c setBuffer:s->reuse.table offset:0 atIndex:26];
		[c setBuffer:s->reuse.samples offset:0 atIndex:27];
	}
	// (the polished mirrors below, in this encoder, read it at the same slot)
	if (diffuse->flags & GI_RAY_LIGHT_CACHE) giCacheBind(s, c, 26);
	else flags &= ~(GI_RAY_LIGHT_CACHE | GI_RAY_LIGHT_CACHE_BOUNCE);
	if (cacheRecord) [c setTexture:cacheRecord atIndex:25];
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
		if (s->framePending) {
			// (its kernel still building: the frame is not drawn)
		} else if (solar && giRayBind(c,cb,solar,g->texels,actors->arguments)) {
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
				giCaptureNotes[GI_NOTE_DIFFUSE] = (uint32_t)(diffuse->flags & ~GI_RAY_NO_ABSORBERS);
				giCaptureTrace.diffuse = diffuse->flags & ~(GiRayFlags)GI_RAY_NO_ABSORBERS;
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
		GiRayPipeline *vertices=s->lightVertices ? giRayVariant(s,GI_LIGHT_KERNEL,diffuse->flags & (GI_RAY_ACTORS | GI_RAY_CONDUCTORS | GI_RAY_APERTURES | GI_RAY_NO_ABSORBERS | GI_RAY_SURFACE_PATHS)) : NULL;
		if (vertices && giRayBind(c,cb,vertices,g->texels,actors->arguments)) {
			[c setBuffer:s->lightVertices offset:0 atIndex:25];
			[c dispatchThreads:MTLSizeMake(1024,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			if (!s->triedSortVertices && !s->sortVertices) {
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
	if (reservoirs) {
		// The path kernel's light goes to the reuse pass, which writes the raw image.
		[c setTexture:s->reservoirs->traced atIndex:3];
		[c setTexture:s->reservoirs->foundPoint atIndex:19];
		[c setTexture:s->reservoirs->foundLight atIndex:20];
	}
	// Light through leaves: the transmitted share at most, from the author's Leaf light (mc_gipixel_leaf_transmit).
	if (diffuse->flags & GI_RAY_LEAF_LIGHT) [c setBytes:&s->leafTransmit length:sizeof(float) atIndex:22];
	// The young paths' schedule reads the filter's last history (its count) and counts what it traced.
	if (diffuse->flags & (GI_RAY_YOUNG_PATHS | GI_RAY_YOUNG_SKIP)) {
		[c setTexture:s->filter.color[s->filter.read] atIndex:23];
		[c setTexture:s->youngTally atIndex:24];
	}
	s->youngSchedule = diffuse->flags & (GI_RAY_YOUNG_PATHS | GI_RAY_YOUNG_SKIP);
	s->youngLastFlags = diffuse->flags;
	if (diffuse->flags & GI_RAY_PREPARED_RECEIVER) {
		[c setComputePipelineState:s->prepareReceiver];
		[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeTextures];
		[c setComputePipelineState:diffuse->pipeline];
		[c setIntersectionFunctionTable:diffuse->table atBufferIndex:9];
	}
	if (split) {
		// The bounce pass first: it reads the prepared receivers, which the direct pass's depth guide then overwrites. Its
		// residual image stands at the raw light's slot.
		if (!giRayBind(c, cb, bouncePass, g->texels, actors->arguments)) {
			[c endEncoding]; [c release];
			giCaptureUntraced(); // (not drawn: the capture records no dispatch)
			return NO;
		}
		[c setTexture:s->reservoirs->residual atIndex:3];
		[c dispatchThreads:giBounceGrid(s->w, s->h, s->bounceCycle) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeTextures];
		if (!giRayBind(c, cb, directPass, g->texels, actors->arguments)) {
			[c endEncoding]; [c release];
			giCaptureUntraced(); // (not drawn: the capture records no dispatch)
			return NO;
		}
		[c setTexture:s->reservoirs->traced atIndex:3];
		s->tracedFlags = directPass->flags;
	}
	[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	if (s->youngSchedule & GI_RAY_YOUNG_PATHS) {
		giYoungBudgetCount(s, c);
		// giYoungBudgetCount binds youngTally at texture(0) and its counter buffer at buffer(0);
		// restore the trace encoder's material texture and acceleration structure for mirrors and highlights below.
		[c setTexture:s->material atIndex:0];
		[c setAccelerationStructure:actors->scene ?: g->scene atBufferIndex:0];
	}
	s->mirrorsAsked = p->lightDir.w > .5f;
	if (p->lightDir.w > .5f && s->guideWrite && mc_gipixel_mirrors(s)) {
		bool requested = p->lightDir.w > 1.5f && p->settings.z > .5f && p->settings.y != 3;
		if (!requested && s->mirrorIrradiance[0])
			giMirrorReleaseHistory(s);
		uint32_t sampleQuarters = 4u * (p->control.x & 15u) + ((p->control.x >> 8u) & 3u);
		uint32_t divisor = s->scaleNumerator == s->scaleDenominator || sampleQuarters >= 6u ? 2u : 4u;
		bool reconstruction = requested && giMirrorHistory(s, divisor);
		GiRayPipeline *mirror =
		    giRayVariant(s, GI_MIRROR_KERNEL, flags | (reconstruction ? GI_RAY_MIRROR_HISTORY : 0));
		if (!mirror && !s->framePending && reconstruction) {
			reconstruction = false;
			mirror = giRayVariant(s, GI_MIRROR_KERNEL, flags);
		}
		if (!mirror && !s->framePending && (flags & GI_RAY_MIRROR_POINTS))
			mirror = giRayVariant(s, GI_MIRROR_KERNEL, flags & ~GI_RAY_MIRROR_POINTS);
		if (!mirror && !s->framePending && (flags & GI_RAY_CONDUCTORS))
			mirror = giRayVariant(s, GI_MIRROR_KERNEL, flags & ~(GI_RAY_CONDUCTORS | GI_RAY_MIRROR_POINTS));
		if (!mirror && !s->framePending) {
			mirror = giRayVariant(s, GI_MIRROR_KERNEL, 0);
			[c setAccelerationStructure:g->scene atBufferIndex:0];
		}
		if (!mirror || !giRayBind(c, cb, mirror, g->texels, mirror->actorAlpha ? actors->arguments : nil)) {
			s->mirrorHistoryValid = false;
			[c endEncoding]; [c release];
			giCaptureUntraced(); // (not drawn: the capture records no dispatch)
			return NO;
		}
		giCaptureNotes[GI_NOTE_MIRROR] = (uint32_t)(mirror->flags & ~GI_RAY_NO_ABSORBERS);
		[c setTexture:s->replaced atIndex:3];
		[c setBytes:g->params.worldOrigin length:16 atIndex:15];
		if (reconstruction) {
			uint32_t previous = s->mirrorRead;
			// A new publication of the same volume keeps the history, as the rough reflections' does (mcgirough.h): the game
			// republishes a held view's scene several times a second, and a history that started again on each one never
			// grew. One that edits the scene keeps at most GI_ROUGH_EDIT_FRAMES of it; a moved or resized volume starts again.
			bool sameVolume = s->mirrorOrigin[0] == g->params.worldOrigin[0] && s->mirrorOrigin[1] == g->params.worldOrigin[1] &&
			                  s->mirrorOrigin[2] == g->params.worldOrigin[2] && s->mirrorOrigin[3] == (int32_t)g->params.info[0];
			bool republished = s->mirrorSerial != g->serial;
			bool valid = s->mirrorHistoryValid && (!republished || sameVolume) && !p->control.w && !s->reset &&
			             !giPixelLightingChanged(s, p) && s->mirrorW == s->renderW && s->mirrorH == s->renderH &&
			             s->mirrorDivisor == divisor;
			// Stamp only the pixels that wrote a new irradiance sample. A skipped or
			// non-reflective pixel cannot validate its older slot on a later frame.
			s->mirrorEpoch += 2u;
			GiMirrorDispatch history = {
			    .extent = {(s->renderW + divisor - 1) / divisor, (s->renderH + divisor - 1) / divisor},
			    .epoch = s->mirrorEpoch,
			    .stride = divisor,
			    .valid = valid,
			    .editCap = republished && g->changes.minimum.w > 0 ? GI_ROUGH_EDIT_FRAMES : 0};
			giMirrorBindings(c, s, previous, &history);
			[c dispatchThreads:MTLSizeMake(history.extent.x, history.extent.y, 1)
			    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
			// The full-resolution pass reads current-frame irradiance written above.
			[c memoryBarrierWithScope:MTLBarrierScopeTextures];
			history.fill = 1;
			giMirrorBindings(c, s, previous ^ 1u, &history);
			s->mirrorRead ^= 1;
			s->mirrorSerial = g->serial;
			for (int i = 0; i < 3; i++) s->mirrorOrigin[i] = g->params.worldOrigin[i];
			s->mirrorOrigin[3] = (int32_t)g->params.info[0];
			s->mirrorW = s->renderW;
			s->mirrorH = s->renderH;
			s->mirrorDivisor = divisor;
		}
		s->mirrorHistoryValid = reconstruction;
		[c dispatchThreads:MTLSizeMake(s->renderW, s->renderH, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	} else if (s->mirrorIrradiance[0]) {
		giMirrorReleaseHistory(s);
	}
	s->highlightsDrawn = s->highlightsWanted && p->settings.y == 0 && giPixelHighlights(s, g, c, cb, actors);
	[c endEncoding];
	[c release];
	if (s->framePending) {
		// The game: a kernel after the trace (window sun donors, light subpaths) still building. Its dispatches are
		// encoded, but the frame is not drawn, and nothing below records it as a traced frame.
		s->mirrorHistoryValid = false;
		giCaptureUntraced(); // (not drawn: the capture records no dispatch)
		return NO;
	}
	if (reservoirs) {
		// A removed lamp or a changed sun or sky may be in any kept sample's light: every reservoir starts anew.
		bool history = !s->reset && !p->control.w && !(changes.emitter.minimum.w > 0) && !giPixelLightingChanged(s, p);
		if (giReservoirsResample(s, g, cb, &traceParams, actors, resample, history, changes.geometry, split ? s->reservoirs->residual : nil))
			giCaptureTrace.reuse = resample->flags & ~(GiRayFlags)GI_RAY_NO_ABSORBERS;
		else {
			id<MTLBlitCommandEncoder> copy = giOtherBlit(cb);
			[copy copyFromTexture:s->reservoirs->traced toTexture:s->raw];
			[copy endEncoding];
		}
	} else {
		giReservoirsReleaseImages(s->reservoirs);
	}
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
// The band's width in blocks on the near side of the near cube's face (mc_gipixel_far_band_width overrides it for tests).
#define GI_FAR_BAND_WIDTH 4.0f
typedef struct { simd_float4 band; } GiFarBand;
static bool giFarBandPipeline(GiPixel *s) {
	if (!s->farBandTried && s->farBandFunction) {
		s->farBandTried = true;
		NSError *error = nil;
		s->farBand = [s->device newComputePipelineStateWithFunction:s->farBandFunction error:&error];
		if (!s->farBand) fprintf(stderr, "[mcopt] Distant GI band pipeline: %s\n", error.localizedDescription.UTF8String);
	}
	return s->farBand != nil;
}
// Built off the render thread the first frame look.cloudSun meets distant terrain, like the deferred ray variants (giRayAsync):
// until it is ready the distant trace keeps the unshadowed sun. Fixtures (GI_RAY_SYNC) build it at once; mc_gipixel_free waits.
static bool giFarCloudPipeline(GiPixel *s) {
	if (!s->farCloudTried) {
		s->farCloudTried = true;
		void (^build)(void) = ^{
			@autoreleasepool {
				NSError *error = nil;
				MTLFunctionConstantValues *values = [[MTLFunctionConstantValues new] autorelease];
				bool on = true;
				[values setConstantValue:&on type:MTLDataTypeBool atIndex:55];
				id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:@"gi_far_trace" constantValues:values error:&error] autorelease];
				id<MTLComputePipelineState> pipeline = fn ? [s->device newComputePipelineStateWithFunction:fn error:&error] : nil;
				if (!pipeline) fprintf(stderr, "[mcopt] Distant GI cloud pipeline: %s\n", error.localizedDescription.UTF8String);
				s->farTraceCloud = pipeline;
				atomic_store_explicit(&s->farCloudReady, true, memory_order_release);
			}
		};
		if (!giRaySync && !s->building) s->building = dispatch_group_create();
		if (giRaySync || !s->building) build();
		else {
			giUrgentBegin(2);
			dispatch_group_async(s->building, dispatch_get_global_queue(giUrgentQos, 0), ^{ // (drawn without it until ready: urgent)
				build();
				giUrgentEnd(2);
			});
		}
	}
	return atomic_load_explicit(&s->farCloudReady, memory_order_acquire) && s->farTraceCloud != nil;
}
static void giPixelFarTrace(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, GiScene *near,
                            id<MTLTexture> depth) {
	const GiFarScene *far=mc_fargi_scene(s->far);
	if (!far || !s->farTrace) return;
	GiFarParams params=giPixelFarParams(s,p,near);
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_DISTANT, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc,cb,MTLDispatchTypeSerial);
	c.label=@"GI distant exterior hardware paths";
	// mcopt.shade.ptgi.test.look.cloudSun: the trace with the author's cloud shadow at its sunlit vertices (mcgilook.h)
	bool clouded = giLookCloudSunOn(s) && giFarCloudPipeline(s);
	[c setComputePipelineState:clouded ? s->farTraceCloud : s->farTrace];
	if (clouded) giLookCloudSunBind(s, c);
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
	if (s->farRange && giFarBandPipeline(s)) {
		// Near receivers within the band blend their daylight into the distant trace's (ptgi_far_band.metal). The same
		// textures stay bound; the near trace's radiance is read and written in place, after the distant texels.
		GiFarBand band = {{s->farBandWidth > 0 ? s->farBandWidth : GI_FAR_BAND_WIDTH, 0, 0, 0}};
		skyParams.settings.w = 0;
		[c setComputePipelineState:s->farBand];
		[c setBytes:&skyParams length:sizeof(skyParams) atIndex:3];
		[c setBytes:&band length:sizeof(band) atIndex:19];
		[c dispatchThreads:MTLSizeMake(s->w,s->h,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
	}
	[c endEncoding]; [c release];
	if (s->lastFarData != far->data) {
		[s->lastFarData release]; s->lastFarData=[far->data retain];
	}
}

// mcopt.shade.ptgi.test.farRange, a preview that changes the image: Java passes it each frame before the world pass, already
// off without the distant terrain. Off, the band kernel is neither built nor encoded, and the terrain guides keep their rule.
void mc_gipixel_far_range(GiPixel *s, int on) {
	if (s) s->farRange = on != 0;
	atomic_store(&farRangeOwner, s && on ? s : NULL);
}
// Read by mcown.m when it picks a terrain pipeline: the capture variants with function constant 54 while the switch is on.
int mc_gipixel_far_range_guides(void) { return atomic_load(&farRangeOwner) != NULL; }
void mc_gipixel_far_band_width(GiPixel *s, float blocks) {
	if (s) s->farBandWidth = blocks;
}
// mcopt.shade.ptgi.test.edgeFade, every frame from Java: the width in blocks (0 off) over which composition fades from the
// traced light to the raster's towards the near cube's faces, where nothing traced lies beyond. Composition reads it from
// the distant parameters' reserved word (GiFarParams.info.w, as a float), set only while no distant terrain is bound (the
// far ramp, or far range, owns the edge then); 0 leaves that word as it was and the frame as before.
void mc_gipixel_edge_fade(GiPixel *s, float blocks) {
	if (s) s->edgeFade = blocks > 0 ? blocks : 0;
}
// mcopt.shade.ptgi.test.reflections, a preview that changes the image. Java passes it each frame, already off under
// water and outside the Overworld. Off, nothing is compiled, allocated or encoded.
// mcopt.shade.ptgi.test.look.emitters, every frame from Java: the visible faces of emitting full cubes keep the raster's own
// colour, as lava's already do (gi_pixel_compose, function constant 61). Off, compose is built as before.
void mc_gipixel_look_emitters(GiPixel *s, int on) {
	if (s) s->lookEmitters = s->lookEmittersWanted = on != 0; // (the game may hold the earlier value: mcgihold.h)
}
void mc_gipixel_reflections(GiPixel *s, int on) {
	if (s) s->reflections = on != 0;
}
// mcopt.shade.ptgi.test.entityShade, every frame from Java (the option "Fast player shadows", off by default and in no
// preset): an entity's shadow from placed lights follows it (GI_RAY_ACTOR_SHADE). Off, the path kernel is built as before.
void mc_gipixel_entity_shade(GiPixel *s, int on) {
	if (s) s->actorShade = on != 0;
}
// mcopt.shade.ptgi.test.playerFeet, every frame from Java (on by default): in first person the ground under the player's
// feet is lit as if the model were not over it (GI_RAY_PLAYER_FEET). Off, the trace is built as before.
void mc_gipixel_player_feet(GiPixel *s, int on) {
	if (s) s->playerFeet = on != 0;
}
// mcopt.shade.ptgi.test.reflections.mobs: the traced mirrors show the entities GI traces ("Mobs and items", recorded by
// ShadeEntityGeometry). Java passes it each frame; off (the default, and in every fixture that does not set it) the mirrors
// bind and compile nothing for them.
void mc_gipixel_reflection_actors(GiPixel *s, int on) {
	if (s) s->reflectionActors = on != 0;
}
// The entities a mirror pass binds (at 27 to 29), or NULL: none kept this frame (giPixelResolve).
static const GiActorFrame *giPixelMirrorActors(GiPixel *s) {
	return s->mirrorActors.leaf ? &s->mirrorActors : NULL;
}
// A mirror's pipeline with the player's model and the entities it asks for, else without the entities, else without either:
// compiled off the render thread, the mirror runs without what is still building (as with its switch off). Clears what
// the returned pipeline does not take.
// The light cache's reader (mcgicache.h) is asked for while its table is live; until that pipeline is built, the mirror
// lights its hits as with the switch off.
static GiRayPipeline *giMirrorPipeline(GiPixel *s, GiRayKernel kernel, GiRayFlags extra, const GiPlayerFrame **body,
                                       const GiActorFrame **mobs) {
	if (giCacheFlag(s) && !(extra & GI_RAY_LIGHT_CACHE)) {
		const GiPlayerFrame *cachedBody = *body;
		const GiActorFrame *cachedMobs = *mobs;
		GiRayPipeline *cached = giMirrorPipeline(s, kernel, extra | GI_RAY_LIGHT_CACHE, &cachedBody, &cachedMobs);
		if (cached && (cached->flags & GI_RAY_LIGHT_CACHE)) {
			*body = cachedBody;
			*mobs = cachedMobs;
			return cached;
		}
	}
	GiRayFlags want = (*body ? GI_RAY_REFLECT_PLAYER : 0) | (*mobs ? GI_RAY_REFLECT_ACTORS : 0) | extra;
	GiRayPipeline *ray = giRayDeferred(s, kernel, want, NULL);
	if (!ray && *mobs) {
		*mobs = NULL;
		want &= ~GI_RAY_REFLECT_ACTORS;
		ray = giRayDeferred(s, kernel, want, NULL);
	}
	if (!ray && *body) {
		*body = NULL;
		ray = giRayDeferred(s, kernel, extra, NULL);
	}
	return ray;
}
// Whether the water mirror can see any of the entities: a flat mirror at height h shows exactly what the eye would see of
// the scene mirrored through it, so the entities' box mirrored through every height water may have (the liquid's half-open
// bounds) must reach into the view frustum. Conservative: out only when all eight corners lie outside the same one of the
// frustum's side planes (widened a little for the jitter) or behind the eye, each a half-space in clip coordinates, so
// whatever the sign of w; none seen, the mirror binds nothing for them and runs its pipeline as without them.
static bool giWaterMirrorSees(const GiPixelParams *p, const GiScene *g, const GiActorFrame *mobs) {
	simd_float3 lo = mobs->boundsLo.xyz, hi = mobs->boundsHi.xyz;
	float low = g->absorbers.minimum.y, high = g->absorbers.maximum.y;
	float y0 = 2 * low - hi.y, y1 = 2 * high - lo.y;
	simd_float4x4 viewProj = simd_inverse(p->invViewProj);
	uint32_t outside = 31; // bits x < -w, x > w, y < -w, y > w, w < 0: each kept while every corner is beyond it
	for (int i = 0; i < 8; i++) {
		simd_float4 corner = {(i & 1 ? hi.x : lo.x) + p->grid.x, (i & 2 ? y1 : y0) + p->grid.y, (i & 4 ? hi.z : lo.z) + p->grid.z, 1};
		simd_float4 c = simd_mul(viewProj, corner);
		float w = c.w * 1.05f + .05f;
		outside &= (c.x < -w ? 1u : 0) | (c.x > w ? 2u : 0) | (c.y < -w ? 4u : 0) | (c.y > w ? 8u : 0) | (c.w < -.05f ? 16u : 0);
	}
	return outside == 0;
}
// The entity triangles alone (the frame's leaf, not its instance structure: the mirrors trace terrain through their own),
// their arguments, and the vertices and skins those address.
static void giMirrorBindActors(id<MTLComputeCommandEncoder> c, const GiActorFrame *mobs) {
	if (!mobs) return;
	[c setAccelerationStructure:mobs->leaf atBufferIndex:27];
	[c setBuffer:mobs->arguments offset:0 atIndex:28];
	simd_float4 bounds[2] = {mobs->boundsLo, mobs->boundsHi};
	[c setBytes:bounds length:sizeof(bounds) atIndex:29];
	[c useResource:mobs->vertices usage:MTLResourceUsageRead];
	for (id<MTLTexture> t in mobs->textures) [c useResource:t usage:MTLResourceUsageRead];
}
// Test aid: paths per off-screen hit (0: P1's sky term) and whether hits the eye sees read the composed frame;
// paths < 0 restores the defaults. paths 0 with onScreen 0 lights hits exactly as P1 did.
void mc_gipixel_reflection_light(GiPixel *s, int paths, int onScreen) {
	if (!s) return;
	s->reflectionLightSet = paths >= 0;
	s->reflectionPaths = paths < 0 ? 0 : (uint32_t)paths;
	s->reflectionOnScreen = onScreen != 0;
}
// What a mirror ray keeps through each stained glass as the author draws it (GiGlassBlend in ptgi_water_reflections.metal, buffer 26 of both mirror kernels):
// a count word, then a word per block state id (linear RGB x 255 in bits 0-23, bit 24 for glass), from Java
// (ShadeGiMaterials.glassBlend) when its materials load. Unset, the mirrors see through glass by its absorption as before.
static NSData *giGlassBlendTable;
static uint32_t giGlassBlendGeneration;
void mc_gipixel_glass_blend(const uint32_t *words, int count) {
	count = MAX(count, 0);
	NSMutableData *table = [NSMutableData dataWithLength:4 * (1 + (NSUInteger)count)];
	uint32_t n = (uint32_t)count;
	memcpy(table.mutableBytes, &n, 4);
	if (count) memcpy((uint8_t *)table.mutableBytes + 4, words, 4 * (size_t)count);
	[giGlassBlendTable release];
	giGlassBlendTable = [table retain];
	giGlassBlendGeneration++;
}
static id<MTLBuffer> giGlassBlendBuffer(GiPixel *s) {
	if (!s->glassThrough || s->glassThroughGeneration != giGlassBlendGeneration) {
		[s->glassThrough release];
		uint32_t none = 0;
		s->glassThrough = giGlassBlendTable ? [s->device newBufferWithBytes:giGlassBlendTable.bytes length:giGlassBlendTable.length
		                                                          options:MTLResourceStorageModeShared]
		                                  : [s->device newBufferWithBytes:&none length:4 options:MTLResourceStorageModeShared];
		s->glassThrough.label = @"GI glass as drawn, by block state";
		s->glassThroughGeneration = giGlassBlendGeneration;
	}
	return s->glassThrough;
}
// GiReflectFrame in ptgi_water_reflections.metal.
typedef struct {
	simd_float4x4 viewProj;
	uint32_t paths, onScreen, corners, pending;
	uint32_t player, glassSky; // player: mc_gipixel_player_look; glassSky: the glass mirror's sky pass follows
	float sample[2];           // the mirrors' rays moved within their texel (a test aid, mc_gipixel_glass_sample; 0 in the game)
} GiWaterReflectFrame;
_Static_assert(sizeof(GiWaterReflectFrame) == 96, "mirror frame ABI");
// The corner cache's size: hash slots (a power of two; a lake view claims about 2,000) and listed texels (a lake view
// lists about 30,000 off-screen hits at 864x542). Beyond the slots, texels keep P1's sky term. The list holds at least
// GI_REFLECT_PENDING texels and never fewer than the trace grid has (a texel lists one hit at most): a list shorter than
// the texels that claimed corners left the last of them, in the order the GPU happened to run them, without block and
// indirect light, a pattern that changed from frame to frame (a glass wall filling the full trace grid at 480x300 lost 9%).
enum { GI_REFLECT_CORNERS = 32768, GI_REFLECT_PENDING = 131072 };
static bool giReflectCacheEnsure(GiPixel *s, uint32_t paths) {
	uint32_t listed = MAX((uint32_t)GI_REFLECT_PENDING, (uint32_t)(s->w * s->h));
	if (s->reflectPending && s->reflectPendingCapacity < listed) {
		[s->reflectPending release];
		s->reflectPending = nil;
	}
	if (!s->reflectPending) {
		s->reflectPending = [s->device newBufferWithLength:(NSUInteger)listed * 48 options:MTLResourceStorageModePrivate];
		s->reflectPending.label = @"GI traced water mirror listed texels";
		s->reflectPendingCapacity = s->reflectPending ? listed : 0;
	}
	if (!s->reflectCorners) {
		s->reflectCorners = [s->device newBufferWithLength:GI_REFLECT_CORNERS * 4 options:MTLResourceStorageModePrivate];
		s->reflectCount = [s->device newBufferWithLength:16 options:MTLResourceStorageModePrivate];
		s->reflectCorners.label = @"GI traced water mirror corners";
	}
	NSUInteger bytes = (NSUInteger)GI_REFLECT_CORNERS * MAX(paths, 1u) * 16;
	if (!s->reflectPaths || s->reflectPaths.length < bytes) {
		[s->reflectPaths release];
		s->reflectPaths = [s->device newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
		s->reflectPaths.label = @"GI traced water mirror corner paths";
	}
	return s->reflectCorners && s->reflectPending && s->reflectCount && s->reflectPaths;
}
// GiMirrorHistoryFrame in ptgi_water_reflections.metal.
typedef struct {
	simd_float4x4 previous;
	simd_float4 shift, editLow, editHigh;
	uint32_t limit, editCap, unused[2];
} GiMirrorHistoryFrame;
_Static_assert(sizeof(GiMirrorHistoryFrame) == 128, "mirror history frame ABI");
// The longest history a mirror texel keeps through a publication that edits the scene (frames, before this one's).
#define GI_MIRROR_EDIT_FRAMES 3u
static void giMirrorHistoryDrop(GiMirrorHistory *h) {
	for (int i = 0; i < 2; i++) {
		[h->hits[i] release];
		[h->kept[i] release];
		h->hits[i] = h->kept[i] = nil;
	}
	h->valid = false;
}
// The history's textures at the grid its mirror is traced at (a new size starts it again); false: none this frame.
static bool giMirrorHistoryEnsure(GiPixel *s, GiMirrorHistory *h, NSUInteger width, NSUInteger height) {
	if (h->hits[0] && h->hits[0].width == width && h->hits[0].height == height) return true;
	giMirrorHistoryDrop(h);
	for (int i = 0; i < 2; i++) {
		h->hits[i] = giPixelTexture(s, MTLPixelFormatRGBA32Float, (int)width, (int)height,
		                            MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI traced mirror hits");
		h->kept[i] = giPixelTexture(s, MTLPixelFormatRGBA16Float, (int)width, (int)height,
		                            MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI traced mirror history");
	}
	if (h->hits[0] && h->hits[1] && h->kept[0] && h->kept[1]) return true;
	giMirrorHistoryDrop(h);
	return false;
}
// The texture the mirror kernel writes its hits to this frame (bound at 6).
static id<MTLTexture> giMirrorHistoryHits(const GiMirrorHistory *h) { return h->hits[h->read ^ 1]; }
// The camera's unjittered view-projection this frame, and its move in the world since the history's frame.
static simd_float4x4 giMirrorSteady(const GiPixelParams *p) {
	simd_float4x4 projection = p->projection;
	projection.columns[2].x = projection.columns[2].y = 0; // TAA's jitter (giReflectSteady)
	return simd_mul(projection, p->view);
}
static simd_float3 giMirrorMoved(const GiMirrorHistory *h, const GiPixelParams *p, const GiScene *g) {
	simd_float3 origin = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2]};
	simd_float3 before = {h->origin[0], h->origin[1], h->origin[2]};
	return (origin - before) - (p->grid.xyz - h->grid.xyz);
}
// A mirror's history pass (gi_glass_history, gi_water_history), in the mirror's encoder after its corner light: each texel
// averages its frames along its reflected point's path. Last frame's camera is this frame's moved by the camera's move in
// the world (the scene's world origin less the grid's corner, both frames), its hits moved by the change of origin when the
// volume moved. It starts again after a reset or a change of the light (GI's own, or how the mirror lights its hits), and
// keeps at most GI_MIRROR_EDIT_FRAMES of itself through an edit (texels whose hit lies in the edited box, widened by a
// block, start again). grid: the params of the grid the mirror is traced at; target its texture, info the glass faces (or
// nil); light how the hits were lit, sampled the test aid's moved rays (no history then).
static void giMirrorHistoryEncode(GiPixel *s, GiMirrorHistory *h, id<MTLComputeCommandEncoder> c, id<MTLComputePipelineState> pass,
                                  const GiPixelParams *p, const GiScene *g, const uint32_t light[4], bool sampled,
                                  const GiPixelParams *grid, id<MTLTexture> target, id<MTLTexture> info) {
	simd_float4x4 steady = giMirrorSteady(p);
	simd_float3 origin = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2]};
	simd_float3 before = {h->origin[0], h->origin[1], h->origin[2]};
	simd_float3 moved = giMirrorMoved(h, p, g); // the camera's move in the world
	bool valid = h->valid && !s->lastReset && h->origin[3] == (int32_t)g->params.info[0] && !memcmp(light, h->light, sizeof h->light) &&
	             simd_length(moved) < 16 && !sampled;
	simd_float4x4 shiftCamera = matrix_identity_float4x4;
	shiftCamera.columns[3].xyz = moved;
	GiMirrorHistoryFrame frame = {.previous = simd_mul(h->steady, shiftCamera), .limit = s->mirrorHistoryFrames};
	frame.shift.xyz = before - origin;
	frame.shift.w = valid ? 1 : 0;
	if (valid && h->serial != g->serial && g->changes.minimum.w > 0) {
		frame.editCap = GI_MIRROR_EDIT_FRAMES;
		frame.editLow = g->changes.minimum - 1;
		frame.editHigh = g->changes.maximum + 1;
		frame.editLow.w = 1;
	}
	[c setComputePipelineState:pass];
	[c setBytes:grid length:sizeof(*grid) atIndex:3];
	[c setBytes:&frame length:sizeof(frame) atIndex:16];
	[c setTexture:target atIndex:0];
	if (info) [c setTexture:info atIndex:3];
	int now = h->read ^ 1;
	[c setTexture:h->hits[now] atIndex:6];
	[c setTexture:h->hits[now ^ 1] atIndex:7];
	[c setTexture:h->kept[now ^ 1] atIndex:8];
	[c setTexture:h->kept[now] atIndex:9];
	[c dispatchThreads:MTLSizeMake((NSUInteger)grid->screen.z, (NSUInteger)grid->screen.w, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	// (the first pass reads the 3x3 around each texel of the mirror's texture, so the averaged light goes in after it)
	[c setComputePipelineState:s->mirrorApplyPipeline];
	[c dispatchThreads:MTLSizeMake((NSUInteger)grid->screen.z, (NSUInteger)grid->screen.w, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	h->read = now;
	h->valid = true;
	h->steady = steady;
	h->grid = p->grid;
	for (int i = 0; i < 3; i++) h->origin[i] = g->params.worldOrigin[i];
	h->origin[3] = (int32_t)g->params.info[0];
	h->serial = g->serial;
	memcpy(h->light, light, sizeof h->light);
}
static inline const GiPlayerFrame *giPixelMirrorPlayer(const GiPixel *s) {
	return s->playerFrame.structure && !(s->playerLook & 32u) ? &s->playerFrame : NULL;
}
// The traced water mirror over the trace grid (ptgi_water_reflections.metal), in its own encoder and pipeline after
// composition: a hit the eye also sees reads the composed scene. Terrain, sky and the player's own model (GiPlayer in
// mcgientities.m, bound at 23 and 24 when captured; 17-20 are the corner cache's) and, under the mobs switch, the entity
// triangles at 27 to 29 (giPixelMirrorActors).
// Returns the texture the water shader reads this frame, or nil (switch off, no water in the traced volume, pipeline
// unavailable).
static id<MTLTexture> giPixelWaterReflect(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, GiScene *g,
                                          id<MTLTexture> depth, id<MTLTexture> scene, id<MTLBuffer> gpu) {
	if (!s->reflections) {
		if (s->waterReflection && currentWaterReflection == s->waterReflection) currentWaterReflection = nil;
		[s->waterReflection release];
		s->waterReflection = nil;
		if (!s->refraction) giReflectCacheRelease(s); // (the refracted view uses the same corner cache)
		giMirrorHistoryDrop(&s->waterHistory);
		return nil;
	}
	if (!g->absorbers.maximum.w) {
		giMirrorHistoryDrop(&s->waterHistory);
		return nil;
	}
	const GiPlayerFrame *body = giPixelMirrorPlayer(s); // the player's model, when captured for mirrors
	const GiActorFrame *mobs = giPixelMirrorActors(s);
	if (mobs && !giWaterMirrorSees(p, g, mobs)) mobs = NULL;
	const GiActorFrame *seen = mobs;
	// Compiled off the render thread: no traced mirror until its pipelines are ready (as with the switch off), and the mirror
	// without the player's model or the entities until that variant is; with the history (mcopt.shade.ptgi.test.reflections
	// .history), the kernel that also writes its hits, and until that one is ready the mirror without its history.
	bool pending;
	bool history = s->mirrorHistoryFrames && s->waterHistoryPipeline && s->mirrorApplyPipeline;
	GiRayPipeline *ray = history ? giMirrorPipeline(s, GI_WATER_KERNEL, GI_RAY_MIRROR_HITS, &body, &mobs) : NULL;
	if (!ray) {
		history = false;
		body = giPixelMirrorPlayer(s);
		mobs = seen;
		ray = giMirrorPipeline(s, GI_WATER_KERNEL, 0, &body, &mobs);
	}
	if (!ray) return nil;
	if (!history) giMirrorHistoryDrop(&s->waterHistory);
	else if (!giMirrorHistoryEnsure(s, &s->waterHistory, (NSUInteger)s->w, (NSUInteger)s->h)) {
		// (no textures for it: the pipeline without the hits)
		history = false;
		body = giPixelMirrorPlayer(s);
		mobs = seen;
		ray = giMirrorPipeline(s, GI_WATER_KERNEL, 0, &body, &mobs);
		if (!ray) return nil;
	}
	GiWaterReflectFrame frame = {.viewProj = simd_inverse(p->invViewProj), .paths = 8, .onScreen = 1,
	                             .corners = GI_REFLECT_CORNERS, .pending = GI_REFLECT_PENDING};
	if (s->reflectionLightSet) {
		frame.paths = s->reflectionPaths;
		frame.onScreen = s->reflectionOnScreen;
	}
	// The corner cache's two passes; without them (or with no paths) off-screen hits keep P1's sky term.
	GiRayPipeline *lightRay = frame.paths ? giRayDeferred(s, GI_WATER_LIGHT_KERNEL, 0, &pending) : NULL;
	if (frame.paths && pending) return nil; // (the corner cache still compiling: no mirror yet rather than a partial one)
	GiRayPipeline *resolveRay = lightRay ? giRayDeferred(s, GI_WATER_RESOLVE_KERNEL, 0, &pending) : NULL;
	if (lightRay && pending) return nil;
	if (!resolveRay || !giReflectCacheEnsure(s, frame.paths)) {
		frame.paths = 0;
		resolveRay = lightRay = NULL;
	} else
		frame.pending = s->reflectPendingCapacity;
	if (!s->waterReflection || s->waterReflection.width != (NSUInteger)s->w || s->waterReflection.height != 2 * (NSUInteger)s->h) {
		if (s->waterReflection && currentWaterReflection == s->waterReflection) currentWaterReflection = nil;
		[s->waterReflection release];
		s->waterReflection = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, 2 * s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                                    @"GI traced water mirror");
		if (!s->waterReflection) return nil;
	}
	if (frame.paths) {
		id<MTLBlitCommandEncoder> clear = giOtherBlit(cb);
		clear.label = @"GI traced water mirror corners cleared";
		[clear fillBuffer:s->reflectCorners range:NSMakeRange(0, s->reflectCorners.length) value:0];
		[clear fillBuffer:s->reflectCount range:NSMakeRange(0, s->reflectCount.length) value:0];
		[clear endEncoding];
	}
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_REFLECT, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
	c.label = @"GI traced water mirror";
	if (!giRayBind(c, cb, ray, g->texels, nil)) {
		[c endEncoding]; [c release];
		return nil;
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
	[c setBuffer:gpu offset:0 atIndex:5];
	[c setBytes:g->params.worldOrigin length:16 atIndex:15];
	frame.player = s->playerLook & 0xff03u;
	frame.sample[0] = s->glassSample[0]; // (the test aid's fixed point, mc_gipixel_glass_sample: no history then)
	frame.sample[1] = s->glassSample[1];
	bool sampled = frame.sample[0] != 0 || frame.sample[1] != 0;
	[c setBytes:&frame length:sizeof(frame) atIndex:16];
	[c setBuffer:giGlassBlendBuffer(s) offset:0 atIndex:26]; // (what a mirror ray keeps through stained glass)
	if (frame.paths) {
		[c setBuffer:s->reflectCorners offset:0 atIndex:17];
		[c setBuffer:s->reflectPending offset:0 atIndex:18];
		[c setBuffer:s->reflectCount offset:0 atIndex:19];
		[c setBuffer:s->reflectPaths offset:0 atIndex:20];
	} else {
		[c setBuffer:s->emptyActors offset:0 atIndex:17];
		[c setBuffer:s->emptyActors offset:0 atIndex:18];
		[c setBuffer:s->emptyActors offset:0 atIndex:19];
		[c setBuffer:s->emptyActors offset:0 atIndex:20];
	}
	if (body) {
		[c setAccelerationStructure:body->structure atBufferIndex:23];
		[c setBuffer:body->arguments offset:0 atIndex:24];
		[c useResource:body->vertices usage:MTLResourceUsageRead];
		for (id<MTLTexture> t in body->textures) [c useResource:t usage:MTLResourceUsageRead];
	}
	giMirrorBindActors(c, mobs);
	if (ray->flags & GI_RAY_LIGHT_CACHE) giCacheBind(s, c, 25);
	[c setTexture:s->waterReflection atIndex:0];
	[c setTexture:scene atIndex:1];
	[c setTexture:depth atIndex:2];
	[c setTexture:s->environment ?: s->material atIndex:22];
	if (history) [c setTexture:giMirrorHistoryHits(&s->waterHistory) atIndex:6];
	[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	// The encoder is serial: each dispatch sees the one before it complete.
	if (frame.paths && giRayBind(c, cb, lightRay, g->texels, nil)) {
		[c dispatchThreads:MTLSizeMake((NSUInteger)GI_REFLECT_CORNERS * frame.paths, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		if (giRayBind(c, cb, resolveRay, g->texels, nil))
			[c dispatchThreads:MTLSizeMake(frame.pending, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	}
	if (history) {
		uint32_t light[4] = {frame.paths, frame.onScreen, 0, frame.player};
		giMirrorHistoryEncode(s, &s->waterHistory, c, s->waterHistoryPipeline, p, g, light, sampled, p, s->waterReflection, nil);
	}
	[c endEncoding];
	[c release];
	return s->waterReflection;
}
// The refraction switch's still water above each column (gi_water_columns), once per published scene, published for the
// raster's sun under water: the terrain passes of the next frames read it (mcwater.m, texture 37). Off or dry: nothing.
static void giPixelWaterColumns(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, const GiScene *g) {
	if (!s->refraction || !g->absorbers.maximum.w || !s->waterColumnsPipeline) {
		if (s->waterColumns && currentWaterColumns == s->waterColumns) currentWaterColumns = nil;
		[s->waterColumns release];
		s->waterColumns = nil;
		return;
	}
	int side = (int)g->params.info[0];
	if (!s->waterColumns || (int)s->waterColumns.width != side) {
		if (s->waterColumns && currentWaterColumns == s->waterColumns) currentWaterColumns = nil;
		[s->waterColumns release];
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG32Float width:side height:side
		                                                                             mipmapped:NO];
		td.storageMode = MTLStorageModePrivate;
		td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
		s->waterColumns = [s->device newTextureWithDescriptor:td];
		s->waterColumns.label = @"GI still water above each column";
		s->waterColumnsSerial = 0;
		if (!s->waterColumns) return;
	}
	if (s->waterColumnsSerial != g->serial) {
		id<MTLComputeCommandEncoder> c = giOtherCompute(cb);
		c.label = @"GI still water above each column";
		[c setComputePipelineState:s->waterColumnsPipeline];
		[c setBuffer:g->cells offset:0 atIndex:2];
		[c setBytes:p length:sizeof(*p) atIndex:3];
		[c setTexture:s->waterColumns atIndex:0];
		[c dispatchThreads:MTLSizeMake(side, side, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[c endEncoding];
		s->waterColumnsSerial = g->serial;
		s->waterColumnsOrigin = (simd_float4){g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2], side};
	}
	currentWaterColumns = s->waterColumns;
	currentWaterColumnsOrigin = s->waterColumnsOrigin;
}
// mcopt.shade.ptgi.test.refraction and mcopt.shade.ptgi.test.caustics, previews that change the image. Java passes them
// each frame. Off, nothing is compiled, allocated or encoded, and the water shader takes its variants without them.
void mc_gipixel_refraction(GiPixel *s, int on) {
	if (s) s->refraction = on != 0;
}
void mc_gipixel_caustics(GiPixel *s, int on) {
	if (s) s->caustics = on != 0;
}
// The refracted view through still water over the trace grid (ptgi_water_refraction.metal), in its own encoder after the
// mirrors (timed as its own stage): a hit the eye also sees goes to the water shader as a raster position, any other is
// lit as the water mirror lights its hits, with the mirror's corner cache (its buffers, cleared again here, and its light
// and resolve passes). Returns the texture the water shader reads this frame, or nil (switch off, no water in the traced
// volume, pipelines not ready).
static id<MTLTexture> giPixelWaterRefract(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, GiScene *g,
                                          id<MTLTexture> depth, id<MTLTexture> scene, id<MTLBuffer> gpu) {
	if (!s->refraction) {
		if (s->waterRefraction && currentWaterRefraction == s->waterRefraction) currentWaterRefraction = nil;
		[s->waterRefraction release];
		s->waterRefraction = nil;
		if (!s->reflections) giReflectCacheRelease(s);
		return nil;
	}
	if (!g->absorbers.maximum.w) return nil;
	// Compiled off the render thread: until its pipelines are ready the water is drawn as with the switch off.
	bool pending;
	GiRayPipeline *ray = giRayDeferred(s, GI_REFRACT_KERNEL, 0, &pending);
	if (!ray) return nil;
	GiWaterReflectFrame frame = {.viewProj = simd_inverse(p->invViewProj), .paths = 8, .onScreen = 1,
	                             .corners = GI_REFLECT_CORNERS, .pending = GI_REFLECT_PENDING};
	if (s->reflectionLightSet) {
		frame.paths = s->reflectionPaths;
		frame.onScreen = s->reflectionOnScreen;
	}
	GiRayPipeline *lightRay = frame.paths ? giRayDeferred(s, GI_WATER_LIGHT_KERNEL, 0, &pending) : NULL;
	if (frame.paths && pending) return nil;
	GiRayPipeline *resolveRay = lightRay ? giRayDeferred(s, GI_WATER_RESOLVE_KERNEL, 0, &pending) : NULL;
	if (lightRay && pending) return nil;
	if (!resolveRay || !giReflectCacheEnsure(s, frame.paths)) {
		frame.paths = 0;
		resolveRay = lightRay = NULL;
	} else
		frame.pending = s->reflectPendingCapacity;
	if (!s->waterRefraction || s->waterRefraction.width != (NSUInteger)s->w || s->waterRefraction.height != 2 * (NSUInteger)s->h) {
		if (s->waterRefraction && currentWaterRefraction == s->waterRefraction) currentWaterRefraction = nil;
		[s->waterRefraction release];
		s->waterRefraction = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, 2 * s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                                    @"GI refracted view through water");
		if (!s->waterRefraction) return nil;
	}
	if (frame.paths) {
		id<MTLBlitCommandEncoder> clear = giOtherBlit(cb);
		clear.label = @"GI refracted view corners cleared";
		[clear fillBuffer:s->reflectCorners range:NSMakeRange(0, s->reflectCorners.length) value:0];
		[clear fillBuffer:s->reflectCount range:NSMakeRange(0, s->reflectCount.length) value:0];
		[clear endEncoding];
	}
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_REFRACT, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
	c.label = @"GI refracted view through water";
	if (!giRayBind(c, cb, ray, g->texels, nil)) {
		[c endEncoding]; [c release];
		return nil;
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
	[c setBuffer:gpu offset:0 atIndex:5];
	[c setBytes:g->params.worldOrigin length:16 atIndex:15];
	[c setBytes:&frame length:sizeof(frame) atIndex:16];
	if (frame.paths) {
		[c setBuffer:s->reflectCorners offset:0 atIndex:17];
		[c setBuffer:s->reflectPending offset:0 atIndex:18];
		[c setBuffer:s->reflectCount offset:0 atIndex:19];
		[c setBuffer:s->reflectPaths offset:0 atIndex:20];
	} else {
		[c setBuffer:s->emptyActors offset:0 atIndex:17];
		[c setBuffer:s->emptyActors offset:0 atIndex:18];
		[c setBuffer:s->emptyActors offset:0 atIndex:19];
		[c setBuffer:s->emptyActors offset:0 atIndex:20];
	}
	[c setTexture:s->waterRefraction atIndex:0];
	[c setTexture:depth atIndex:2];
	[c setTexture:s->environment ?: s->material atIndex:22];
	[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	// The encoder is serial: each dispatch sees the one before it complete. The resolve adds the corner light to this
	// texture's listed texels (bound at 0, as the mirror's own).
	if (frame.paths && giRayBind(c, cb, lightRay, g->texels, nil)) {
		[c dispatchThreads:MTLSizeMake((NSUInteger)GI_REFLECT_CORNERS * frame.paths, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		if (giRayBind(c, cb, resolveRay, g->texels, nil))
			[c dispatchThreads:MTLSizeMake(frame.pending, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	}
	[c endEncoding];
	[c release];
	return s->waterRefraction;
}
// The glass kind of every block state id (GiGlassIds in ptgi_glass_reflections.metal: a count word, then a byte per id),
// the same for every world of a game: Java passes it when its materials load (ShadeGiMaterials.glassIds). Unset, the
// table covers no id and only the cells' own glass marks count.
static NSData *giGlassKinds;
static uint32_t giGlassIdsGeneration; // a new table rebuilds every scene's glass bricks
// The count word and a bit for each of the at most 16³ bricks (4³ bricks of a 64-block scene).
enum { GI_GLASS_BRICK_WORDS = 1 + 4096 / 32 };
void mc_gipixel_glass_ids(const uint8_t *kinds, int count) {
	count = MAX(count, 0);
	NSMutableData *table = [NSMutableData dataWithLength:4 + (NSUInteger)count];
	uint32_t n = (uint32_t)count;
	memcpy(table.mutableBytes, &n, 4);
	if (count) memcpy((uint8_t *)table.mutableBytes + 4, kinds, (size_t)count);
	[giGlassKinds release];
	giGlassKinds = [table retain];
	giGlassIdsGeneration++;
}
// This state's copy of the table, made again when Java passes a new one.
static id<MTLBuffer> giGlassKindsBuffer(GiPixel *s) {
	if (!s->glassKinds || s->glassKindsGeneration != giGlassIdsGeneration) {
		[s->glassKinds release];
		uint32_t none = 0;
		s->glassKinds = giGlassKinds ? [s->device newBufferWithBytes:giGlassKinds.bytes length:giGlassKinds.length options:MTLResourceStorageModeShared]
		                             : [s->device newBufferWithBytes:&none length:4 options:MTLResourceStorageModeShared];
		s->glassKinds.label = @"GI glass kinds by block state";
		s->glassKindsGeneration = giGlassIdsGeneration;
	}
	return s->glassKinds;
}
// mcopt.shade.ptgi.test.reflections.strength for clear glass's blend: the least reflectance in percent, as for water.
void mc_gipixel_glass_scale(GiPixel *s, int scale) {
	if (s) s->glassScale = scale == 2 ? 2u : 1u;
}
void mc_gipixel_glass_strength(GiPixel *s, int percent) {
	if (s) s->glassLeast = (uint32_t)MAX(MIN(percent, 100), 0);
}
// mcopt.shade.ptgi.test.reflections.glass: glass mirrors as well, only while mc_gipixel_reflections is on too.
void mc_gipixel_glass_reflections(GiPixel *s, int on) {
	if (s) s->glass = on != 0;
}
// mcopt.shade.ptgi.test.reflections.glassSky: the full-screen pipeline of ptgi_glass_sky.metal (gi_glass_sky_vs and
// gi_glass_sky_fs into RGBA16Float, GiGlassSky.java builds it from the water module's library), or nil for the GI sky as
// before. Retained here.
void mc_gipixel_glass_sky(GiPixel *s, id<MTLRenderPipelineState> pipeline) {
	if (!s || s->glassSky == pipeline) return;
	[s->glassSky release];
	s->glassSky = [pipeline retain];
}
const void *mc_shade_frame_bytes(void);                  // mcshade.m: this frame's ShadeFrame, NULL before the first
int mc_shade_bind_render(id<MTLRenderCommandEncoder> r); // mcshade.m: the shade globals on an encoder of our own
// The author's sky where the mirrored rays left the traced volume (ptgi_glass_sky.metal), over the glass texture the
// mirror kernel just wrote (the half grid's before its upsample). p: the kernel's parameters.
static void giPixelGlassSky(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, id<MTLTexture> glass,
                            id<MTLTexture> info, id<MTLTexture> depth) {
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = glass;
	rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	if (mc_gi_timing_on) mc_gi_time_render(cb, rp, GI_TIME_GLASS_BLEND); // (timed with the blend: the sky is its share)
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	r.label = @"GI traced glass mirror, the author's sky";
	[r setRenderPipelineState:s->glassSky];
	mc_shade_bind_render(r);
	struct {
		simd_float4x4 invViewProj;
		simd_float4 screen, steady;
	} sky = {p->invViewProj, p->screen,
	         {p->projection.columns[2].x * .5f * p->screen.x, p->projection.columns[2].y * .5f * p->screen.y, 0, 0}};
	[r setFragmentBytes:&sky length:sizeof(sky) atIndex:0];
	[r setFragmentTexture:info atIndex:0];
	[r setFragmentTexture:depth atIndex:1];
	[r drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:s->glassSkyDraw indirectBufferOffset:0];
	[r endEncoding];
}
// mcopt.shade.ptgi.test.reflections.history: the most frames a water or glass mirror texel averages, 0 none (the mirrors as
// before, nothing kept).
void mc_gipixel_mirror_history(GiPixel *s, int frames) {
	if (!s) return;
	s->mirrorHistoryFrames = (uint32_t)MAX(MIN(frames, 64), 0);
	if (!s->mirrorHistoryFrames) {
		giMirrorHistoryDrop(&s->glassHistory);
		giMirrorHistoryDrop(&s->waterHistory);
	}
}
// Test aid: the glass and water mirrors' rays leave from (x, y) within their texel instead of its centre (0, 0); each in -.5
// to .5.
void mc_gipixel_glass_sample(GiPixel *s, float x, float y) {
	if (!s) return;
	s->glassSample[0] = x;
	s->glassSample[1] = y;
}
static void giPixelGlassDrop(GiPixel *s) {
	giMirrorHistoryDrop(&s->glassHistory);
	if (s->glassReflection && currentGlassReflection == s->glassReflection) currentGlassReflection = currentGlassInfo = nil;
	[s->glassReflection release];
	[s->glassInfo release];
	[s->glassHalf release];
	[s->glassHalfInfo release];
	[s->glassHalfHits release];
	s->glassHalfHits = nil;
	s->glassReflection = s->glassInfo = s->glassHalf = s->glassHalfInfo = nil;
}
// mcopt.shade.ptgi.test.refraction with the glass mirror: whether the slab-shifted blend (function constant 69) and the
// copy of the frame are ready for scene's format. The pipeline is built off the render thread (fixtures: at once); until
// then the blend is the one without refraction.
static bool giGlassRefractReady(GiPixel *s, id<MTLTexture> scene) {
	if (atomic_load(&s->glassRefractState) == 2 && s->glassRefractFormat != scene.pixelFormat) {
		[s->glassBlendRefract release];
		s->glassBlendRefract = nil;
		atomic_store(&s->glassRefractState, 0);
	}
	if (atomic_load(&s->glassRefractState) == 0) {
		atomic_store(&s->glassRefractState, 1);
		s->glassRefractFormat = scene.pixelFormat;
		MTLPixelFormat format = scene.pixelFormat;
		void (^build)(void) = ^{
			@autoreleasepool {
				MTLFunctionConstantValues *values = [[MTLFunctionConstantValues new] autorelease];
				bool on = true;
				[values setConstantValue:&on type:MTLDataTypeBool atIndex:69];
				NSError *error = nil;
				id<MTLFunction> fragment = [[s->rayLibrary newFunctionWithName:@"gi_glass_blend" constantValues:values error:&error] autorelease];
				MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
				pd.label = @"GI traced glass blend, refracted";
				pd.vertexFunction = s->vs;
				pd.fragmentFunction = fragment;
				pd.colorAttachments[0].pixelFormat = format;
				id<MTLRenderPipelineState> pipeline = fragment ? [s->device newRenderPipelineStateWithDescriptor:pd error:&error] : nil;
				if (!pipeline) fprintf(stderr, "[mcopt] GI refracted glass blend: %s\n", error.localizedDescription.UTF8String ?: "missing function");
				s->glassBlendRefract = pipeline;
				atomic_store(&s->glassRefractState, 2);
			}
		};
		if (!giRaySync && !s->building) s->building = dispatch_group_create();
		if (giRaySync || !s->building) build();
		else {
			giUrgentBegin(2);
			dispatch_group_async(s->building, dispatch_get_global_queue(giUrgentQos, 0), ^{ // (drawn without it until ready: urgent)
				build();
				giUrgentEnd(2);
			});
		}
	}
	if (atomic_load(&s->glassRefractState) != 2 || !s->glassBlendRefract) return false;
	if (!s->glassBehind || s->glassBehind.width != scene.width || s->glassBehind.height != scene.height ||
	    s->glassBehind.pixelFormat != scene.pixelFormat) {
		[s->glassBehind release];
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:scene.pixelFormat width:scene.width
		                                                                             height:scene.height mipmapped:NO];
		td.storageMode = MTLStorageModePrivate;
		td.usage = MTLTextureUsageShaderRead;
		s->glassBehind = [s->device newTextureWithDescriptor:td];
		s->glassBehind.label = @"GI frame behind the glass";
	}
	return s->glassBehind != nil;
}
// The traced glass mirror over the trace grid (gi_glass_reflect), after the water mirror and like it after composition,
// then the blend of its clear faces into the composed frame (gi_glass_blend, a full-screen pass that reads the frame in
// place). Stained glass is left to the translucent pass, which reads the textures (mc_gipixel_glass_reflection). Returns
// whether this frame has them.
static bool giPixelGlassReflect(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, GiScene *g,
                                id<MTLTexture> depth, id<MTLTexture> scene, id<MTLBuffer> gpu) {
	if (!s->reflections || !s->glass) {
		giPixelGlassDrop(s);
		[s->glassBricks release];
		[s->glassBrickJob release];
		s->glassBricks = nil;
		s->glassBrickJob = nil;
		return false;
	}
	// The glass bricks of this scene (gi_glass_bricks), built once per publication. Once the build has completed, a scene
	// with no glass at all skips the pass: no dispatch, no textures, no blend.
	int side = (int)g->params.info[0];
	bool rebuild = !s->glassBricks || s->glassBrickSerial != g->serial || s->glassBrickSide != side ||
	               s->glassBrickIds != giGlassIdsGeneration;
	if (!rebuild && s->glassBrickCount < 0 && s->glassBrickJob && s->glassBrickJob.status == MTLCommandBufferStatusCompleted) {
		s->glassBrickCount = (int64_t)((const uint32_t *)s->glassBricks.contents)[0];
		[s->glassBrickJob release];
		s->glassBrickJob = nil;
	}
	if (!rebuild && s->glassBrickCount == 0) {
		giPixelGlassDrop(s);
		return false;
	}
	const GiPlayerFrame *body = giPixelMirrorPlayer(s); // the player's model, as the water mirror
	const GiActorFrame *mobs = giPixelMirrorActors(s); // and the entities
	// (compiled off the render thread, as the water mirror's; with the history, the kernel that also writes the hits, and
	// until that one is ready the mirror without its history)
	bool pending;
	bool history = s->mirrorHistoryFrames && s->glassHistoryPipeline && s->mirrorApplyPipeline;
	GiRayPipeline *ray = history ? giMirrorPipeline(s, GI_GLASS_KERNEL, GI_RAY_MIRROR_HITS, &body, &mobs) : NULL;
	if (!ray) {
		history = false;
		body = giPixelMirrorPlayer(s);
		mobs = giPixelMirrorActors(s);
		ray = giMirrorPipeline(s, GI_GLASS_KERNEL, 0, &body, &mobs);
	}
	if (!ray) return false;
	if (rebuild) {
		if (!s->glassBricksPipeline) {
			id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:@"gi_glass_bricks"] autorelease];
			if (fn) s->glassBricksPipeline = [s->device newComputePipelineStateWithFunction:fn error:NULL];
			if (!s->glassBricksPipeline) return false;
		}
		if (!s->glassBricks) {
			s->glassBricks = [s->device newBufferWithLength:GI_GLASS_BRICK_WORDS * 4 options:MTLResourceStorageModeShared];
			s->glassBricks.label = @"GI traced glass bricks";
			if (!s->glassBricks) return false;
		}
		id<MTLBlitCommandEncoder> clear = giOtherBlit(cb);
		[clear fillBuffer:s->glassBricks range:NSMakeRange(0, s->glassBricks.length) value:0];
		[clear endEncoding];
		id<MTLComputeCommandEncoder> b = giOtherCompute(cb);
		b.label = @"GI traced glass bricks";
		[b setComputePipelineState:s->glassBricksPipeline];
		[b setBuffer:g->cells offset:0 atIndex:2];
		[b setBytes:p length:sizeof(*p) atIndex:3];
		[b setBuffer:giGlassKindsBuffer(s) offset:0 atIndex:21];
		[b setBuffer:s->glassBricks offset:0 atIndex:22];
		[b dispatchThreads:MTLSizeMake((NSUInteger)side * side * side, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[b endEncoding];
		s->glassBrickSerial = g->serial;
		s->glassBrickSide = side;
		s->glassBrickIds = giGlassIdsGeneration;
		s->glassBrickCount = -1;
		[s->glassBrickJob release];
		s->glassBrickJob = [cb retain];
	}
	if (!s->glassReflection || s->glassReflection.width != (NSUInteger)s->w || s->glassReflection.height != (NSUInteger)s->h) {
		giPixelGlassDrop(s);
		s->glassReflection = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h,
		                                    MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget,
		                                    @"GI traced glass mirror"); // (a render target for the author's sky, giPixelGlassSky)
		s->glassInfo = giPixelTexture(s, MTLPixelFormatR8Uint, s->w, s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                              @"GI traced glass faces");
		if (!s->glassReflection || !s->glassInfo) {
			giPixelGlassDrop(s);
			return false;
		}
	}
	bool halfGrid = s->glassScale == 2;
	if (halfGrid) {
		if (!s->glassUpsample) {
			id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:@"gi_glass_upsample"
			                                          constantValues:[[MTLFunctionConstantValues new] autorelease] error:NULL] autorelease];
			if (fn) s->glassUpsample = [s->device newComputePipelineStateWithFunction:fn error:NULL];
		}
		NSUInteger hw = ((NSUInteger)s->w + 1) / 2, hh = ((NSUInteger)s->h + 1) / 2;
		if (s->glassUpsample && (!s->glassHalf || s->glassHalf.width != hw || s->glassHalf.height != hh)) {
			[s->glassHalf release];
			[s->glassHalfInfo release];
			s->glassHalf = giPixelTexture(s, MTLPixelFormatRGBA16Float, (int)hw, (int)hh,
			                              MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget,
			                              @"GI traced glass mirror, half grid");
			s->glassHalfInfo = giPixelTexture(s, MTLPixelFormatR8Uint, (int)hw, (int)hh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
			                                  @"GI traced glass faces, half grid");
		}
		halfGrid = s->glassUpsample && s->glassHalf && s->glassHalfInfo;
	}
	if (!halfGrid && s->glassHalf) {
		[s->glassHalf release];
		[s->glassHalfInfo release];
		s->glassHalf = s->glassHalfInfo = nil;
	}
	// The history's textures, at the grid the mirror is traced at (test flag 64: at the trace grid after the half grid's
	// upsample, with the half grid's hits in a texture of their own).
	if (history && halfGrid && !s->glassUpsampleHits) {
		MTLFunctionConstantValues *values = [[MTLFunctionConstantValues new] autorelease];
		bool on = true;
		[values setConstantValue:&on type:MTLDataTypeBool atIndex:120];
		id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:@"gi_glass_upsample" constantValues:values error:NULL] autorelease];
		if (fn) s->glassUpsampleHits = [s->device newComputePipelineStateWithFunction:fn error:NULL];
	}
	if (history && halfGrid && (!s->glassHalfHits || s->glassHalfHits.width != s->glassHalf.width || s->glassHalfHits.height != s->glassHalf.height)) {
		[s->glassHalfHits release];
		s->glassHalfHits = giPixelTexture(s, MTLPixelFormatRGBA32Float, (int)s->glassHalf.width, (int)s->glassHalf.height,
		                                  MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI traced glass mirror hits, half grid");
	}
	if (halfGrid && (!s->glassUpsampleHits || !s->glassHalfHits)) history = false;
	if (!history) giMirrorHistoryDrop(&s->glassHistory);
	else history = giMirrorHistoryEnsure(s, &s->glassHistory, (NSUInteger)s->w, (NSUInteger)s->h);
	// A pipeline without the hits after all (its history variant not ready): bind the one without them.
	if (!history && (ray->flags & GI_RAY_MIRROR_HITS)) {
		body = giPixelMirrorPlayer(s);
		mobs = giPixelMirrorActors(s);
		ray = giMirrorPipeline(s, GI_GLASS_KERNEL, 0, &body, &mobs);
		if (!ray) return false;
	}
	if (!s->glassBlend || s->glassBlendFormat != scene.pixelFormat) {
		[s->glassBlend release];
		s->glassBlend = nil;
		NSError *error = nil;
		// (specialized with no constants set: constant 69 is the refraction preview's, giGlassRefractReady)
		id<MTLFunction> fragment = [[s->rayLibrary newFunctionWithName:@"gi_glass_blend"
		                                                constantValues:[[MTLFunctionConstantValues new] autorelease] error:&error] autorelease];
		if (fragment) {
			MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
			pd.label = @"GI traced glass blend";
			pd.vertexFunction = s->vs;
			pd.fragmentFunction = fragment;
			pd.colorAttachments[0].pixelFormat = scene.pixelFormat;
			s->glassBlend = [s->device newRenderPipelineStateWithDescriptor:pd error:&error];
		}
		if (!s->glassBlend) {
			fprintf(stderr, "[mcopt] GI glass blend: %s\n", error.localizedDescription.UTF8String ?: "missing function");
			return false;
		}
		s->glassBlendFormat = scene.pixelFormat;
	}
	// Off-screen hits take block and indirect light from the water mirror's corner cache: its buffers (cleared again after
	// the water mirror is done with them) and its two later passes, the resolve writing into the glass texture.
	GiWaterReflectFrame frame = {.viewProj = simd_inverse(p->invViewProj), .paths = 8, .onScreen = 1,
	                             .corners = GI_REFLECT_CORNERS, .pending = GI_REFLECT_PENDING};
	if (s->reflectionLightSet) {
		frame.paths = s->reflectionPaths;
		frame.onScreen = s->reflectionOnScreen;
	}
	// The light pass is the glass mirror's own, sized by the slots claimed (gi_glass_reflect_light; the same light as the
	// water mirror's pass, which launches a thread for every slot), and the resolve is the water mirror's, sized the same way.
	GiRayPipeline *lightRay = frame.paths ? giRayDeferred(s, GI_GLASS_LIGHT_KERNEL, 0, &pending) : NULL;
	if (frame.paths && pending) return false; // (the corner cache still compiling: no mirror yet rather than a partial one)
	GiRayPipeline *resolveRay = lightRay ? giRayDeferred(s, GI_WATER_RESOLVE_KERNEL, 0, &pending) : NULL;
	if (lightRay && pending) return false;
	if (resolveRay) {
		static NSString *const names[] = {@"gi_glass_corner_list", @"gi_glass_corner_sizes"};
		id<MTLComputePipelineState> *slots[] = {&s->glassCornerList, &s->glassCornerSizes};
		for (int i = 0; i < 2; i++)
			if (!*slots[i]) {
				id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:names[i]] autorelease];
				if (fn) *slots[i] = [s->device newComputePipelineStateWithFunction:fn error:NULL];
			}
		if (!s->glassList) s->glassList = [s->device newBufferWithLength:GI_REFLECT_CORNERS * 4 options:MTLResourceStorageModePrivate];
		if (!s->glassListed) s->glassListed = [s->device newBufferWithLength:32 options:MTLResourceStorageModePrivate];
	}
	if (!resolveRay || !s->glassCornerList || !s->glassCornerSizes || !s->glassList || !s->glassListed ||
	    !giReflectCacheEnsure(s, frame.paths)) {
		frame.paths = 0;
		resolveRay = lightRay = NULL;
	} else
		frame.pending = s->reflectPendingCapacity;
	// The author's sky (reflections.glassSky) where the shade globals exist this frame: the kernel marks the texels for it
	// and gives the pass's indirect draw its triangle, which starts each frame with none.
	bool sky = s->glassSky && mc_shade_frame_bytes();
	if (sky && !s->glassSkyDraw) {
		s->glassSkyDraw = [s->device newBufferWithLength:sizeof(MTLDrawPrimitivesIndirectArguments) options:MTLResourceStorageModePrivate];
		s->glassSkyDraw.label = @"GI traced glass mirror, the sky's draw";
		sky = s->glassSkyDraw != nil;
	}
	frame.glassSky = sky;
	frame.sample[0] = s->glassSample[0];
	frame.sample[1] = s->glassSample[1];
	bool sampled = frame.sample[0] != 0 || frame.sample[1] != 0; // (the test aid's fixed point: no history then)
	if (frame.paths || sky) {
		id<MTLBlitCommandEncoder> clear = giOtherBlit(cb);
		clear.label = @"GI traced glass mirror corners cleared";
		if (frame.paths) {
			[clear fillBuffer:s->reflectCorners range:NSMakeRange(0, s->reflectCorners.length) value:0];
			[clear fillBuffer:s->reflectCount range:NSMakeRange(0, s->reflectCount.length) value:0];
			[clear fillBuffer:s->glassListed range:NSMakeRange(0, s->glassListed.length) value:0];
		}
		if (sky) [clear fillBuffer:s->glassSkyDraw range:NSMakeRange(0, s->glassSkyDraw.length) value:0];
		[clear endEncoding];
	}
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_GLASS, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
	c.label = @"GI traced glass mirror";
	if (!giRayBind(c, cb, ray, g->texels, nil)) {
		[c endEncoding]; [c release];
		return false;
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
	[c setBuffer:gpu offset:0 atIndex:5];
	[c setBytes:g->params.worldOrigin length:16 atIndex:15];
	frame.player = s->playerLook & 0xff03u;
	[c setBytes:&frame length:sizeof(frame) atIndex:16];
	[c setBuffer:giGlassBlendBuffer(s) offset:0 atIndex:26]; // (what a mirror ray keeps through stained glass)
	if (body) {
		[c setAccelerationStructure:body->structure atBufferIndex:23];
		[c setBuffer:body->arguments offset:0 atIndex:24];
		[c useResource:body->vertices usage:MTLResourceUsageRead];
		for (id<MTLTexture> t in body->textures) [c useResource:t usage:MTLResourceUsageRead];
	}
	giMirrorBindActors(c, mobs);
	if (ray->flags & GI_RAY_LIGHT_CACHE) giCacheBind(s, c, 25); // (the light cache's reader, mcgicache.h)
	// (unbound when the cache is off: the kernel touches them only while frame.paths is set)
	if (frame.paths) {
		[c setBuffer:s->reflectCorners offset:0 atIndex:17];
		[c setBuffer:s->reflectPending offset:0 atIndex:18];
		[c setBuffer:s->reflectCount offset:0 atIndex:19];
		[c setBuffer:s->reflectPaths offset:0 atIndex:20];
	} else {
		[c setBuffer:s->emptyActors offset:0 atIndex:17];
		[c setBuffer:s->emptyActors offset:0 atIndex:18];
		[c setBuffer:s->emptyActors offset:0 atIndex:19];
		[c setBuffer:s->emptyActors offset:0 atIndex:20];
	}
	[c setBuffer:giGlassKindsBuffer(s) offset:0 atIndex:21];
	[c setBuffer:s->glassBricks offset:0 atIndex:22];
	[c setBuffer:sky ? s->glassSkyDraw : s->emptyActors offset:0 atIndex:30];
	// Half grid (glassScale 2): the mirror and its corner cache over half the trace grid's width and height, then
	// gi_glass_upsample to the trace grid (ptgi_glass_reflections.metal).
	bool half = halfGrid;
	GiPixelParams coarse = *p;
	if (half) {
		coarse.screen.z = s->glassHalf.width;
		coarse.screen.w = s->glassHalf.height;
		[c setBytes:&coarse length:sizeof(coarse) atIndex:3];
	}
	[c setTexture:half ? s->glassHalf : s->glassReflection atIndex:0];
	[c setTexture:scene atIndex:1];
	[c setTexture:depth atIndex:2];
	[c setTexture:half ? s->glassHalfInfo : s->glassInfo atIndex:3];
	[c setTexture:s->environment ?: s->material atIndex:22];
	if (history) [c setTexture:half ? s->glassHalfHits : giMirrorHistoryHits(&s->glassHistory) atIndex:6];
	[c dispatchThreads:MTLSizeMake((NSUInteger)coarse.screen.z, (NSUInteger)coarse.screen.w, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	if (frame.paths) {
		[c setBuffer:s->glassListed offset:0 atIndex:25];
		[c setBuffer:s->glassList offset:0 atIndex:26];
		[c setComputePipelineState:s->glassCornerList];
		[c dispatchThreads:MTLSizeMake(GI_REFLECT_CORNERS, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[c setComputePipelineState:s->glassCornerSizes];
		[c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		if (giRayBind(c, cb, lightRay, g->texels, nil)) {
			[c dispatchThreadgroupsWithIndirectBuffer:s->glassListed indirectBufferOffset:4 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			if (giRayBind(c, cb, resolveRay, g->texels, nil))
				[c dispatchThreadgroupsWithIndirectBuffer:s->glassListed indirectBufferOffset:16 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		}
	}
	// The history, at the trace grid: here at the full grid, after the upsample at the half grid.
	uint32_t light[4] = {frame.paths, frame.onScreen, frame.glassSky, frame.player};
	if (history && !half) giMirrorHistoryEncode(s, &s->glassHistory, c, s->glassHistoryPipeline, p, g, light, sampled, p, s->glassReflection, s->glassInfo);
	if (sky) {
		// the sky pass between the mirror and the upsample (which mixes half texels: it must see the sky, not the marks)
		[c endEncoding];
		[c release];
		giPixelGlassSky(s, cb, half ? &coarse : p, half ? s->glassHalf : s->glassReflection, half ? s->glassHalfInfo : s->glassInfo, depth);
		c = nil;
		if (half) {
			MTLComputePassDescriptor *again = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_GLASS, MTLDispatchTypeSerial) : nil;
			c = again ? [[cb computeCommandEncoderWithDescriptor:again] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
			c.label = @"GI traced glass mirror, upsample";
			[c setBuffer:g->cells offset:0 atIndex:2];
			[c setBuffer:giGlassKindsBuffer(s) offset:0 atIndex:21];
			[c setBuffer:s->glassBricks offset:0 atIndex:22];
			[c setTexture:depth atIndex:2];
		}
	}
	if (half) {
		[c setComputePipelineState:history ? s->glassUpsampleHits : s->glassUpsample];
		[c setBytes:p length:sizeof(*p) atIndex:3];
		[c setTexture:s->glassReflection atIndex:0];
		[c setTexture:s->glassInfo atIndex:3];
		[c setTexture:s->glassHalf atIndex:4];
		[c setTexture:s->glassHalfInfo atIndex:5];
		if (history) {
			// (the half grid's hits in, an estimate of each trace texel's hit out for the history)
			[c setTexture:s->glassHalfHits atIndex:6];
			[c setTexture:giMirrorHistoryHits(&s->glassHistory) atIndex:7];
		}
		[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		if (history) giMirrorHistoryEncode(s, &s->glassHistory, c, s->glassHistoryPipeline, p, g, light, sampled, p, s->glassReflection, s->glassInfo);
	}
	if (c) {
		[c endEncoding];
		[c release];
	}
	// The refraction preview: the slab-shifted blend reads the frame behind the glass from a copy of it.
	bool refract = s->refraction && giGlassRefractReady(s, scene);
	if (refract) {
		id<MTLBlitCommandEncoder> copy = giOtherBlit(cb);
		copy.label = @"GI frame behind the glass";
		[copy copyFromTexture:scene toTexture:s->glassBehind];
		[copy endEncoding];
	} else if (!s->refraction && s->glassBehind) {
		[s->glassBehind release];
		s->glassBehind = nil;
	}
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = scene;
	rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	if (mc_gi_timing_on) mc_gi_time_render(cb, rp, GI_TIME_GLASS_BLEND);
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	r.label = @"GI traced glass blend";
	[r setViewport:(MTLViewport){0, 0, s->renderW, s->renderH, 0, 1}];
	[r setRenderPipelineState:refract ? s->glassBlendRefract : s->glassBlend];
	[r setFragmentBytes:p length:sizeof(*p) atIndex:0];
	[r setFragmentBuffer:gpu offset:0 atIndex:1];
	[r setFragmentBytes:&s->glassLeast length:sizeof(s->glassLeast) atIndex:2];
	[r setFragmentTexture:s->glassReflection atIndex:0];
	[r setFragmentTexture:s->glassInfo atIndex:1];
	[r setFragmentTexture:depth atIndex:2];
	if (refract) {
		simd_float4x4 viewProj = simd_inverse(p->invViewProj);
		[r setFragmentTexture:s->glassBehind atIndex:3];
		[r setFragmentBuffer:g->cells offset:0 atIndex:3];
		[r setFragmentBuffer:giGlassKindsBuffer(s) offset:0 atIndex:4];
		[r setFragmentBytes:&viewProj length:sizeof(viewProj) atIndex:5];
	}
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
	return true;
}

static id<MTLTexture> giPixelDenoise(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, const GiScene *scene) {
	id<MTLTexture> result = s->raw;
	int method = p->settings.z > .5 && p->settings.y != 3 ? (s->denoiser && p->settings.z < 1.5 ? 2 : 3) : 1;
	s->lastReset = s->reset || p->control.w != 0 || s->denoisedLast != method || giPixelLightingChanged(s, p);
#if GI_HAS_METALFX_DENOISER
	if (@available(macOS 26.0, *)) {
		if (method == 2) {
			id<MTLFXTemporalDenoisedScaler> d = s->denoiser;
			// (the upscale trial: to the render size, feed 1 without the albedo; mcgimetalfxupscale.h)
			bool up = s->upscaled != nil, unlit = up && s->upscaleAllocated == 1 && giUpscaleUnlit(s, cb);
			d.colorTexture = unlit ? s->unlit : s->raw;
			d.depthTexture = s->depth;
			d.motionTexture = s->motion;
			d.diffuseAlbedoTexture = unlit ? s->white : s->diffuse;
			d.specularAlbedoTexture = s->specular;
			d.normalTexture = s->normal;
			d.roughnessTexture = s->roughness;
			d.denoiseStrengthMaskTexture = s->mask;
			d.reactiveMaskTexture = s->reactive;
			d.outputTexture = up ? s->upscaled : s->output;
			d.exposureTexture = s->exposure;
			d.preExposure = 1;
			d.depthReversed = YES;
			d.motionVectorScaleX = 1;
			d.motionVectorScaleY = 1;
			// Denoise the current raster grid 1:1. Its full jitter is included in motion. The existing TAA
			// remains responsible for antialiasing/upscaling the composed scene, so no second unjitter occurs.
			d.jitterOffsetX = !up ? 0 : s->upscaleJitterSet ? s->upscaleJitter[0] : -s->upscaleOffset[0];
			d.jitterOffsetY = !up ? 0 : s->upscaleJitterSet ? s->upscaleJitter[1] : -s->upscaleOffset[1];
			d.shouldResetHistory = s->lastReset;
			d.worldToViewMatrix = p->view;
			simd_float4x4 projection = p->projection;
			// mcopt stores framebuffer rows in GL order, flipped only at presentation.
			for (int i = 0; i < 4; i++)
				projection.columns[i].y = -projection.columns[i].y;
			d.viewToClipMatrix = projection;
			if (mc_gi_timing_on) mc_gi_time_denoiser(); // (the readout's denoise: the gap around these passes)
			[d encodeToCommandBuffer:cb];
			giEnergyEncode(s, cb, s->lastReset, unlit ? s->unlit : s->raw, up ? s->upscaled : s->output);
			result = up ? s->upscaled : s->output;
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
// highlights (GI_TEST_HIGHLIGHTS) adds the frame's highlight image; without it function constant 46 stays undefined.
// The built-in materials (mcopt.shade.ptgi.test.materials, s->materials) limit the visible glow of blocks with a built-in
// emission mask to their glowing texels, with function constant 58, reading the scene's details and texels at fragment
// buffers 6 and 7; without it 58 stays undefined.
// A composition record this frame needs that a worker is still building (giHoldPending).
static void giComposePending(GiPixel *s, uint32_t key) {
	for (GiComposeVariant *v = s->composites; v; v = v->next)
		if (v->key == key) giHoldPending(s, &v->ready, 255, key, v->askedNs);
}
static uint32_t giComposeKey(GiPixel *s, MTLPixelFormat format, bool wet, bool packed, bool highlights) {
	// mcopt.shade.ptgi.test.look.emitters (mc_gipixel_look_emitters): function constant 61, else undefined
	// the upscale trial's feed (mcgimetalfxupscale.h), bits 27 and 28: constant 90, else undefined
	return ((uint32_t)(s->upscaleComposed ? s->upscaleAllocated : 0) << 27) | ((uint32_t)format << 5) | ((uint32_t)s->lookEmitters << 4) |
	       ((uint32_t)s->materials << 3) | ((uint32_t)highlights << 2) | ((uint32_t)packed << 1) | (uint32_t)wet;
}
static id<MTLRenderPipelineState> giComposeVariant(GiPixel *s, MTLPixelFormat format, bool wet, bool packed, bool highlights) {
	bool pending;
	uint32_t key = giComposeKey(s, format, wet, packed, highlights);
	GiComposeVariant *v = giComposeRecord(s, key, &pending);
	if (pending) {
		// (the game: still building; giPixelComposeReady has kept this frame from being drawn)
		return nil;
	}
	GiHold *h = s->hold;
	if (v && v->pipeline && h && h->composeUsedCount < GI_HOLD_COMPOSES) {
		bool seen = false;
		for (int i = 0; i < h->composeUsedCount; i++) seen |= h->composeUsed[i] == key;
		if (!seen) h->composeUsed[h->composeUsedCount++] = key;
	}
	return v ? v->pipeline : nil;
}
static id<MTLRenderPipelineState> giCompositePipeline(GiPixel *s, MTLPixelFormat format, bool wet, bool packed) {
	return giComposeVariant(s, format, wet, packed, false);
}
static id<MTLRenderPipelineState> giPrepareCompose(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p,
                                                   id<MTLTexture> result, MTLPixelFormat format, bool wet) {
	// A 1:1 ray grid has no spatial reuse. Keep the direct gather there and
	// whenever the optional pipeline or scratch texture is unavailable.
	if (!s->prepareCompose || (s->w == s->renderW && s->h == s->renderH) || s->upscaleComposed) return nil;
	id<MTLRenderPipelineState> compose = giComposeVariant(s, format, wet, true, s->highlightsDrawn);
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
// mcopt.shade.ptgi.test.playerSun: the player's sun shadow in first person (ptgi_compose.metal gi_player_sun), into an
// R8 visibility at half the render size that composition reads (moverBounds[77].w 1). Only with the player's model built this
// frame (look bit 6, which Java sets in first person only) and a sun or moon that lights; false otherwise, and composition
// is as without it.
static bool giPixelPlayerSun(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, id<MTLTexture> depth) {
	if (!s->playerSunBox || !s->playerFrame.structure || !s->playerSunPipeline || !simd_any(p->sun.xyz > 0)) return false;
	int w = (s->renderW + 1) / 2, h = (s->renderH + 1) / 2;
	if (!s->playerSun || s->playerSun.width != (NSUInteger)w || s->playerSun.height != (NSUInteger)h) {
		[s->playerSun release];
		s->playerSun = giPixelTexture(s, MTLPixelFormatR8Unorm, w, h,
		                              MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI player sun visibility");
		if (!s->playerSun) return false;
	}
	struct { simd_float4 lo, hi, shape; } args = {
		{s->playerSunLo.x, s->playerSunLo.y, s->playerSunLo.z, s->playerSunShape[0]},
		{s->playerSunHi.x, s->playerSunHi.y, s->playerSunHi.z, s->playerSunShape[1]},
		{s->playerSunShape[2], (float)(s->playerSunFrame++ & 63u), 0, 0}};
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_COMPOSE, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [cb computeCommandEncoderWithDescriptor:timed] : [cb computeCommandEncoder];
	if (!c) return false;
	c.label = @"GI player sun shadow";
	[c setComputePipelineState:s->playerSunPipeline];
	[c setBytes:p length:sizeof(*p) atIndex:0];
	[c setBytes:&args length:sizeof(args) atIndex:1];
	const GiPlayerFrame *body = &s->playerFrame;
	[c setAccelerationStructure:body->structure atBufferIndex:2];
	[c setBuffer:body->arguments offset:0 atIndex:3];
	[c useResource:body->vertices usage:MTLResourceUsageRead];
	for (id<MTLTexture> t in body->textures) [c useResource:t usage:MTLResourceUsageRead];
	[c setTexture:s->material atIndex:0];
	[c setTexture:depth atIndex:1];
	[c setTexture:s->playerSun atIndex:2];
	[c dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
	return true;
}
// mcopt.shade.ptgi.test.plantGround, from Java every frame: on while the switch is and Grass and flowers is off (the plants
// are not traced). The pass runs only on frames with the light cache's table (giCacheFlag) and its pipeline built.
void mc_gipixel_plant_ground(GiPixel *s, int on) {
	if (s) s->plantGroundOn = on != 0;
}
// The ground's light under each untraced plant (ptgi_compose.metal gi_plant_ground), into an RGBA16Float image at half the
// render size that composition reads (moverBounds[78].w 1): the light cache's on the top the plant stands on (five nodes
// round its cell's centre) and its weight, and the ground's key (the pass's memory of it next frame). Reads the cache (claims and lists nodes for this frame's feed, giCacheFeed) and
// traces nothing. Timed with the light cache (GI_TIME_CACHE). False when it did not run, and composition is as without it.
static bool giPixelPlantGround(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, id<MTLTexture> depth, const GiScene *g) {
	if (!s->plantGroundOn || !s->plantGroundPipeline || !giCacheFlag(s) || p->settings.y != 0) return false;
	int w = (s->renderW + 1) / 2, h = (s->renderH + 1) / 2;
	// (the image holds last frame's light and ground key too, which the pass reads before it writes: the memory of a ground.
	// A new image, an emptied table, a history reset, a moved or grown grid (where a key names another cell) or a frame after
	// one the pass did not run on (a table emptied or a history reset then went unseen) start without it.)
	simd_int4 grid = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2], (int32_t)g->params.info[0]};
	bool remember = s->plantGround && !s->cache->cleared && !p->control.w && simd_all(s->plantGroundGrid == grid) &&
	                s->plantGroundFrame + 1 == s->cache->frame;
	s->plantGroundGrid = grid;
	if (!s->plantGround || s->plantGround.width != (NSUInteger)w || s->plantGround.height != (NSUInteger)h) {
		[s->plantGround release];
		s->plantGround = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h,
		                                MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI plants' ground light");
		if (!s->plantGround) return false;
		remember = false;
	}
	// (the pooled samples of its five nodes at which their light takes its whole weight: what five nodes unseen for two seconds
	// keep of their old mean; negative: no memory this frame)
	float full = (remember ? 1 : -1) * 5 * GI_CACHE_FADED;
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_CACHE, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [cb computeCommandEncoderWithDescriptor:timed] : [cb computeCommandEncoder];
	if (!c) return false;
	c.label = @"GI plants' ground";
	[c setComputePipelineState:s->plantGroundPipeline];
	[c setBytes:p length:sizeof(*p) atIndex:0];
	[c setBytes:&full length:sizeof(full) atIndex:1];
	[c setBuffer:g->cells offset:0 atIndex:2];
	giCacheBind(s, c, 25);
	[c setTexture:s->material atIndex:0];
	[c setTexture:depth atIndex:1];
	[c setTexture:s->rasterDepth atIndex:2];
	[c setTexture:s->plantGround atIndex:3];
	[c dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
	s->plantGroundFrame = s->cache->frame;
	return true;
}
static void giPixelCompose(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, id<MTLTexture> scene,
                           id<MTLTexture> depth, id<MTLBuffer> gpu, id<MTLRenderPipelineState> compose,
                           id<MTLTexture> result, GiScene *near, bool wet) {
	// The upscale trial (mcgimetalfxupscale.h): the render size's light from the scaler, its own composition variant.
	s->upscaleComposed = result != nil && result == s->upscaled;
	if (s->upscaleComposed) {
		id<MTLRenderPipelineState> upscaled = giComposeVariant(s, scene.pixelFormat, wet, false, false);
		if (upscaled) compose = upscaled;
		else s->upscaleComposed = false;
	}
	// A highlight variant that fails to build composes the frame without them.
	if (s->highlightsDrawn) {
		id<MTLRenderPipelineState> lit = giComposeVariant(s, scene.pixelFormat, wet, false, true);
		if (lit) compose = lit;
		else s->highlightsDrawn = false;
	}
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
	GiPixelParams sunlit;
	if (s->playerSunDrawn || s->plantGroundDrawn) { // (the player's sun shadow: giPixelPlayerSun; the plants' ground: giPixelPlantGround)
		sunlit = *p;
		if (s->playerSunDrawn) sunlit.moverBounds[77].w = 1;
		if (s->plantGroundDrawn) sunlit.moverBounds[78].w = 1;
		p = &sunlit;
	}
	[r setFragmentTexture:s->playerSunDrawn ? s->playerSun : s->material atIndex:13];
	[r setFragmentTexture:s->plantGroundDrawn ? s->plantGround : s->material atIndex:14];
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
	if (params.info.x == 0 && s->edgeFade > 0) { // (mc_gipixel_edge_fade)
		uint32_t bits;
		memcpy(&bits, &s->edgeFade, sizeof bits);
		params.info.w = bits;
	}
	[r setFragmentBuffer:(far ? far->data : near->cells) offset:0 atIndex:3];
	[r setFragmentBytes:&params length:sizeof(params) atIndex:4];
	id<MTLTexture> ins[] = {s->upscaleComposed ? s->raw : result, s->raw,    s->material, s->replaced, s->rasterDepth,
	                        depth,  s->normal, s->depth,    s->diffuse};
	[r setFragmentTextures:ins withRange:NSMakeRange(1, 9)];
	if (s->upscaleComposed) [r setFragmentTexture:result atIndex:12];
	if (packed) [r setFragmentTexture:s->composeTaps atIndex:10];
	if (s->highlightsDrawn) [r setFragmentTexture:s->highlights atIndex:11];
	if (s->materials) {
		[r setFragmentBuffer:near->details offset:0 atIndex:6];
		[r setFragmentBuffer:near->texels offset:0 atIndex:7];
	}
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	// mcopt.shade.ptgi.test.fixed.roughFold: the rough reflections' composite over it in the same pass (it reads the
	// composed colour from the tile as its own pass read it from memory), when giPixelRoughTrace ran before this pass.
	if (s->fixedBits & GI_FIXED_ROUGH_FOLD) giRoughDraw(s, r, p, near, depth, gpu);
	[r endEncoding];
}
#include "mcgihold.h"
static int giPixelResolve(GiPixel *s, GiState *gi, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                          const GiPixelParams *p) {
	@autoreleasepool {
		if (giCaptureArmed == 1) giCaptureResolve(s, gi, enc, scene, depth, p);
		GiPixelParams packed = *p;
		// The game: the switches GI draws this frame with, which a change's pipelines still building holds (mcgihold.h).
		if (!giRaySync) giHoldBegin(s, &packed);
		// The highlight switch only selects work here; no shader sees its bit.
		s->highlightsWanted = (packed.control.x & GI_TEST_HIGHLIGHTS) != 0;
		s->highlightsDrawn = false;
		packed.control.x &= ~GI_TEST_HIGHLIGHTS;
		// Nor the detail switch's: it selects the compute filter's kernels (giFilterEncode).
		s->detailWanted = (packed.control.x & GI_TEST_DETAIL) != 0;
		packed.control.x &= ~GI_TEST_DETAIL;
		// Nor the light edits': it moves the answer to a light edit from the trace to the filter (giPixelTrace).
		s->lightEditsWanted = (packed.control.x & GI_TEST_LIGHT_EDITS) != 0;
		packed.control.x &= ~GI_TEST_LIGHT_EDITS;
		// Nor the translucent and leaf previews': they select the light volume's pass and the trace's variant.
		s->translucents = (packed.control.x & GI_TEST_TRANSLUCENTS) != 0;
		s->leafLight = (packed.control.x & GI_TEST_LEAF_LIGHT) != 0;
		packed.control.x &= ~(GI_TEST_TRANSLUCENTS | GI_TEST_LEAF_LIGHT);
		packed.screen.z = s->w;
		packed.screen.w = s->h;
		if (packed.settings.z > .5 && !s->denoiser) packed.settings.z = 2;
		if (s->reference) giReferenceBegin(s, gi, &packed);
		p = &packed;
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
		s->playerLightQuads = (s->playerLook & 4u) && s->actors && giPlayerQuads(s->player)
		    ? giPlayerAddToActors(s->player, s->actors, (s->playerLook & 8u) != 0, (s->playerLook & 16u) != 0, s->playerFeet) : 0;
		giActorsWantBounds(s->actors, s->reflections && s->reflectionActors); // (giPixelMirrorActors)
		giActorShadeMovers(s, g, p);
		giActorsBuild(s->actors, g, cb, -p->grid.xyz, &actors);
		s->actorDraws=actors.draws; s->actorQuads=actors.quads;
		s->actorBytes=actors.allocatedBytes; s->actorMicros=actors.buildMicros;
		bool wet = gi->current.absorbers.maximum.w != 0 && s->wetFs;
		// The game: what the scene asks for that GI has not drawn yet is left out of the whole frame until its pipelines
		// are built (giHoldScene, mcgihold.h), as if it were not there yet; fixtures never leave anything out.
		GiActorFrame tracedActors = actors;
		GiScene heldScene;
		s->sceneHeld = giRaySync ? 0 : giHoldScene(s, g, &actors, &packed, wet);
		if (s->sceneHeld) {
			if (s->sceneHeld & GI_RAY_ACTORS) tracedActors.scene = nil, tracedActors.arguments = nil;
			if (s->sceneHeld & (GI_RAY_APERTURES | GI_RAY_CONDUCTORS | GI_RAY_MIRROR_POINTS)) {
				heldScene = *g;
				if (s->sceneHeld & GI_RAY_APERTURES) heldScene.portalCount = 0;
				if (s->sceneHeld & GI_RAY_CONDUCTORS) heldScene.relayedSun.w = 0;
				if (s->sceneHeld & GI_RAY_MIRROR_POINTS) heldScene.mirrorLights = nil;
				g = &heldScene;
			}
			if (s->sceneHeld & GI_RAY_LIGHT_PATHS) packed.control.x &= ~((15u << 16) | GI_TEST_SURFACE_PATHS);
			if (s->sceneHeld & GI_RAY_SURFACE_PATHS) packed.control.x &= ~GI_TEST_SURFACE_PATHS;
			if (s->sceneHeld & GI_RAY_ENTITY_LIGHTS) packed.moving.w = 0;
			if (s->sceneHeld & GI_SCENE_WET) wet = false;
		}
		if (wet && (!s->waterLight || s->waterLight.width != s->allocW || s->waterLight.height != s->allocH)) {
			[s->waterLight release];
			s->waterLight = giPixelTexture(s, MTLPixelFormatRG11B10Float, s->allocW, s->allocH,
			                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, @"GI transported water-bed light");
			wet = s->waterLight != nil;
		}
		bool composing;
		uint32_t composeKey = giComposeKey(s, scene.pixelFormat, wet, false, false);
		GiComposeVariant *composeRecord = giComposeRecord(s, composeKey, &composing);
		// (the game: still building, so this frame is not drawn; its trace still finds what else it needs)
		if (composing) giComposePending(s, composeKey);
		id<MTLRenderPipelineState> compose = composing ? nil : giCompositePipeline(s, scene.pixelFormat, wet, false);
		if ((!composeRecord || !compose) && !composing) {
			giActorsReleaseFrame(&actors);
			giActorsClear(s->actors);
			return 0;
		}
		BOOL traced = giPixelTrace(s, g, enc, cb, p, depth, gpu, &tracedActors, gi->emitterEdit, &gi->lightEdits);
		// The mirrors' entities (mcopt.shade.ptgi.test.reflections.mobs): the frame's own, kept to the end of this frame while
		// any besides the player's model (which its own structure shows) were recorded and the trace used them; nothing
		// otherwise, so the mirrors bind and run what they did without the switch.
		giActorsReleaseFrame(&s->mirrorActors);
		if (traced && s->reflections && s->reflectionActors && tracedActors.scene && actors.leaf && actors.draws > actors.playerDraws &&
		    actors.boundsLo.w > 0) {
			s->mirrorActors = actors;
			actors = (GiActorFrame){0};
		}
		giActorsReleaseFrame(&actors);
		giActorsClear(s->actors);
		// Reflection rays only: a structure of its own, never part of the scene the trace above used.
		giPlayerReleaseFrame(&s->playerFrame);
		// (for the water mirror, which needs water in the volume, and for the glass mirror, whose clear glass leaves no absorber)
		// (not for a model captured for the light trace alone, look bit 5)
		// (and for the player's sun shadow, look bit 6, in first person, bit 3: giPixelPlayerSun)
		uint64_t unused;
		s->playerSunBox = traced && (s->playerLook & 72u) == 72u && giPlayerBox(s->player, &s->playerSunLo, &s->playerSunHi, &unused);
		if (traced && giPlayerQuads(s->player) && ((s->reflections && !(s->playerLook & 32u) && (g->absorbers.maximum.w || s->glass)) || s->playerSunBox))
			giPlayerBuild(s->player, cb, -p->grid.xyz, g->params.info[0], s->playerMeasure, &s->playerFrame);
		s->playerDraws = s->playerFrame.draws; s->playerQuads = s->playerFrame.quads;
		s->playerBytes = s->playerFrame.allocatedBytes; s->playerMicros = s->playerFrame.buildMicros;
		giPlayerClear(s->player);
		if (!traced)
			return s->framePending ? giHoldWaiting(s) : 0;
		// The game: the composition pipelines this frame will use, before the filter records it.
		if (!giRaySync && (!giPixelComposeReady(s, scene.pixelFormat, wet) || s->framePending)) return giHoldWaiting(s);
		giPixelFarTrace(s, enc, cb, p, g, depth);
		// The sun's visibility for the volumetric light's march later this frame (mcgishafts.h); the frame itself is unchanged.
		id<MTLTexture> shafts = giPixelShafts(s, enc, cb, p, g);
		// The light for translucent surfaces and particles drawn later this frame (mcgitranslucent.h); the frame is unchanged.
		id<MTLTexture> translucent = giPixelTranslucent(s, enc, cb, p, g, gi->emitterEdit, &gi->lightEdits);
		s->priorVolume = s->youngPrior > 0 ? translucent : nil; // (mcopt.shade.ptgi.test.youngPrior, mcgiyoung.h)
		id<MTLTexture> result = giPixelDenoise(s, cb, p, g);
		s->priorVolume = nil;
		if (s->reference) result = giReferenceAccumulate(s, cb);
		giFlickerMeasure(s, cb, result, s->lastReset);
		bool fold = (s->fixedBits & GI_FIXED_ROUGH_FOLD) != 0; // (mcopt.shade.ptgi.test.fixed.roughFold)
		if (fold) giPixelRoughTrace(s, enc, cb, p, g, depth, scene.pixelFormat, wet);
		s->playerSunDrawn = giPixelPlayerSun(s, cb, p, depth);
		s->plantGroundDrawn = giPixelPlantGround(s, cb, p, depth, g);
		giPixelCompose(s, cb, p, scene, depth, gpu, compose, result, g, wet);
		if (!fold) giPixelRough(s, enc, cb, p, g, depth, scene, gpu);
		id<MTLTexture> reflection = giPixelWaterReflect(s, enc, cb, p, g, depth, scene, gpu);
		bool glass = giPixelGlassReflect(s, enc, cb, p, g, depth, scene, gpu);
		id<MTLTexture> refraction = giPixelWaterRefract(s, enc, cb, p, g, depth, scene, gpu);
		giCacheFeed(s, enc, cb, p, g); // (after every reader of the light cache)
		giPixelWaterColumns(s, cb, p, g);
		currentWaterLight = wet ? s->waterLight : nil;
		currentWaterReflection = reflection;
		currentWaterRefraction = wet ? refraction : nil;
		currentWaterCaustics = wet && s->caustics;
		currentShaftVolume = shafts;
		currentTranslucentVolume = s->translucents || s->paneLight ? translucent : nil; // (the young prior's alone is the filter's)
		currentShaftCorner = s->shaftCorner;
		currentGlassReflection = glass ? s->glassReflection : nil;
		currentGlassInfo = glass ? s->glassInfo : nil;
		giPlayerReleaseFrame(&s->playerFrame);
		giActorsReleaseFrame(&s->mirrorActors);
		if (p->settings.y == 0) giPublishTaaGuides(s, depth, g->cells, g->modelRects, p->grid);
		else giClearTaaGuides();
		if (!giRaySync) giHoldDrawn(s);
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
		mc_gi_time_end(method == GI_RESOLVE_WAITING ? 0 : method); // (a frame not drawn has no stage times)
	}
	return method;
}

// Classic transparency shares its logical pass with solid draws. Restore the live attachments
// and renderer state so water refraction, glass and particles consume the lit opaque scene.
int mc_gipixel_resolve_opaque(GiPixel *s, GiState *gi, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                              const GiPixelParams *p) {
	// The optional TAA particle mask follows the guides and is loaded again by mc_render_reopen.
	if (!s || !enc || !enc->render || (enc->colorCount != 4 && !(enc->colorCount == 5 && enc->colors[4].pixelFormat == MTLPixelFormatR8Unorm)) ||
	    enc->colors[0] != scene || enc->depth != depth ||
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
