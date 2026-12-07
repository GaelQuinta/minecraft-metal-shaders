// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#pragma once
#import "mcmetal.h"
#include <simd/simd.h>
// Every GI entry point that creates Metal state (mc_gi_new, mc_fargi_new, mc_gipixel_new / mc_gipixel_prepare) asks this first:
// hardware ray tracing and the Apple9 family (M3 or newer). An M1 or M2 gets NULL however it is reached.
static inline bool mcGiDeviceSupported(id<MTLDevice> device) {
	return device && device.supportsRaytracing && [device supportsFamily:MTLGPUFamilyApple9];
}
// Four exact block columns share their availability and history-distance metadata.
// Each column has signed world-Y extents and the measured top/side reflectance and emission.
// The low and high nibbles of the first two bytes mark observed and valid primary surfaces.
typedef struct {
	int32_t bounds[4];
	uint32_t topColor[4], wallColor[4], emission[4], flags;
} GiFarCell;
typedef struct {
	simd_float4 origin; // camera-relative world position of (first X, Y=0, first Z)
	simd_uint4 info;	// side in 2-block cells, quad offset in words, scene changed, reserved
} GiFarParams;
typedef struct {
	id<MTLAccelerationStructure> scene;
	id<MTLBuffer> data;
	int worldX, worldZ, side, quadCount;
	unsigned long long bytes, buildWorkingBytes, buildGpuBytes, buildHostBytes, peakGpuBytes;
	int failed;
	double buildMs;
} GiFarScene;
typedef struct GiFarState GiFarState;
GiFarState *mc_fargi_new(Ctx *ctx);
void mc_fargi_free(GiFarState *s);
int mc_fargi_submit(GiFarState *s, int x, int z, int side, const GiFarCell *cells);
int mc_fargi_poll(GiFarState *s);
void mc_fargi_stats(GiFarState *s, double *stats);
const GiFarScene *mc_fargi_scene(GiFarState *s);
// The side × side columns submitted for the active scene (GI test capture). The scene's own worldX/worldZ/side locate them.
NSData *mc_fargi_cells(GiFarState *s);
