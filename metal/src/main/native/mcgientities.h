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
} GiActorFrame;
GiActors *giActorsNew(id<MTLDevice> device);
void giActorsClear(GiActors *actors);
void giActorsMeasure(GiActors *actors, bool enabled);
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
