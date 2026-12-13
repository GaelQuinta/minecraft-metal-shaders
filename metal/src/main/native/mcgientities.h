// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#pragma once
#import "mcgi.h"

typedef struct GiActors GiActors;
// A single frame holds the skinned triangles, their bindless UV/skin arguments, and one
// combined top-level acceleration structure sharing all immutable terrain section BLASes.
typedef struct {
	id<MTLAccelerationStructure> leaf, scene;
	id<MTLBuffer> vertices, arguments;
	NSArray<id<MTLTexture>> *textures;
	uint32_t draws, quads, allocatedBytes, buildMicros;
	// The player's own model among the draws (giPlayerAddToActors): the first and the count, also in the argument header
	// (info.z, info.w), so the traced mirrors, which show the player through its own structure, can leave it out.
	uint32_t playerFirst, playerDraws;
	// With giActorsWantBounds: the box around every vertex of the draws other than the player's, in the traced volume's
	// coordinates (lo.w 1 when found; unbounded when a draw's vertices are not readable on the CPU, lo.w 0 when none).
	simd_float4 boundsLo, boundsHi;
} GiActorFrame;
GiActors *giActorsNew(id<MTLDevice> device);
void giActorsClear(GiActors *actors);
void giActorsMeasure(GiActors *actors, bool enabled);
// The next builds find GiActorFrame.boundsLo and boundsHi (the traced mirrors' entities, mcgipixel.m), reading the recorded
// vertices on the CPU; off, they are left zero and nothing is read.
void giActorsWantBounds(GiActors *actors, bool enabled);
void giActorsFree(GiActors *actors);
int giActorsRecord(GiActors *actors, id<MTLBuffer> vertices, uint64_t offset, uint32_t quads, uint32_t stride,
                   uint32_t uv, int color, id<MTLTexture> skin, float alpha);
bool giActorsBuild(GiActors *actors, GiScene *terrain, id<MTLCommandBuffer> cb, simd_float3 cameraToGrid,
                   GiActorFrame *frame);
void giActorsReleaseFrame(GiActorFrame *frame);
// What this frame recorded, for the GI test capture (mcgicapture.m).
uint32_t giActorsCount(GiActors *actors);
bool giActorsInput(GiActors *actors, uint32_t i, id<MTLBuffer> *vertices, uint64_t *offset, uint32_t *quads,
                   uint32_t *stride, uint32_t *uv, int32_t *color, id<MTLTexture> *skin, float *alpha);

// The local player's posed model for reflection rays only (mcopt.shade.ptgi.test.reflections). Java renders it on the CPU
// (ShadePlayerGeometry), since the game never draws the camera entity in first person, and hands over one frame's quads at
// once. They go into a primitive structure of their own, never into the instance structure that GI rays trace.
enum { GI_PLAYER_STRIDE = 24, GI_PLAYER_QUADS = 8192, GI_PLAYER_DRAWS = 64 };
// Vertex layout (GI_PLAYER_STRIDE bytes): camera-relative position float3 at 0, uv float2 at 12, RGBA8 tint at 20.
typedef struct {
	uint64_t texture; // MTLTexture view the quads sample; 0: a flat mid-grey stand-in (a texture Java could not find)
	uint32_t firstQuad, quads;
	float cutoff; // alpha below which a texel is a hole
	uint32_t flags; // bit 0: GI's entity draw tap records this draw itself (a pipeline GI's entity tracing takes)
} GiPlayerDrawInput;
_Static_assert(sizeof(GiPlayerDrawInput) == 24, "ShadePlayerGeometry draw record");
typedef struct GiPlayer GiPlayer;
// arguments has the GiActorArgs layout (ptgi_entities.metal): header, camera-to-grid offset and side, one GiActorDraw per
// geometry, so the kernels decode a player hit with giActorTriangle.
typedef struct {
	id<MTLAccelerationStructure> structure;
	id<MTLBuffer> vertices, arguments;
	NSArray<id<MTLTexture>> *textures;
	uint32_t draws, quads, allocatedBytes, buildMicros;
} GiPlayerFrame;
GiPlayer *giPlayerNew(id<MTLDevice> device);
void giPlayerFree(GiPlayer *player);
void giPlayerClear(GiPlayer *player);
// Replaces what an earlier call this frame gave. Returns 0 and keeps nothing for an invalid set.
int giPlayerSet(GiPlayer *player, const void *vertices, uint32_t quads, const GiPlayerDrawInput *draws, uint32_t count);
uint32_t giPlayerQuads(GiPlayer *player);
// The box around the kept model's vertices (camera-relative) and a hash of its vertices and draws; false with none kept.
bool giPlayerBox(GiPlayer *player, simd_float3 *lo, simd_float3 *hi, uint64_t *hash);
bool giPlayerBuild(GiPlayer *player, id<MTLCommandBuffer> cb, simd_float3 cameraToGrid, float side, bool measure,
                   GiPlayerFrame *frame);
void giPlayerReleaseFrame(GiPlayerFrame *frame);
// mcopt.shade.ptgi.test.playerInLight: records the kept model into this frame's GI actors, so it blocks and bounces traced
// light like a traced entity. firstPerson leaves out the head (quads within 0.7 of the neck, 0.12 below the eye, and
// above 0.2 below it), which holds the camera; skipTapped leaves out draws the entity tap records itself (third person
// with "Trace entity models" on). Returns the quads recorded.
// feet (mcopt.shade.ptgi.test.playerFeet, first person only): the box under the model's feet (giPlayerFeet) goes after the
// draw arguments, so that rays leaving from inside it pass through the player's model (gi_entity_cutout, constant 141).
uint32_t giPlayerAddToActors(GiPlayer *player, GiActors *actors, bool firstPerson, bool skipTapped, bool feet);
// mcopt.shade.ptgi.test.entityShade: the lamps near each body that moved this frame (GI_ACTOR_LAMPS float4 per mover slot,
// camera-relative, w its brightest channel's power where set (more than 0): the game's movers in slots 0-31, the player's model in 32), after the footprint box.
enum { GI_ACTOR_LAMPS = 4, GI_ACTOR_LAMP_SLOTS = 33 };
void giActorsSetLamps(GiActors *actors, const simd_float4 *lamps);
