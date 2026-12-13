// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
// Ray pipeline variants compile when first asked for, so a check sees a feature from its first frame (mcgipixel.m GI_RAY_SYNC;
// GI_ASYNC_ONLY in check.m covers the game's deferred compiles).
#define GI_RAY_SYNC 1
#include "../../../metal/src/main/native/mcgi.m"
#include "../../../metal/src/main/native/mcfargi.m"
#include "../../../metal/src/main/native/mcgientities.m"
#include "../../../metal/src/main/native/mcgipixel.m"
#include "../../../metal/src/main/native/mcgicapture.m"
#include <math.h>
#include <unistd.h>

// This fixture has no active render pass to resume. In the game, a scene with translucent layers exercises
// the live split; this guard must reject our between-pass resolve before trying to reopen it.
const char *mc_reopen_why;
void mc_render_reopen(Enc *enc) {
	(void)enc;
	abort();
}

static const void *testPlantSway;
const void *mco_gi_plant_sway(void) {
	return testPlantSway;
}

static id<MTLTexture> testAtmosphere, testCloudDome;
id<MTLTexture> mc_gi_atmosphere(void) { return testAtmosphere; }
id<MTLTexture> mc_gi_cloud_dome(void) { return testCloudDome; }
static id<MTLTexture> testCloudShadow;
id<MTLTexture> mc_gi_cloud_shadow(void) { return testCloudShadow; }
static id<MTLBuffer> testGpu, testMoving;
id<MTLBuffer> mc_dl_frame_buffer(void) { return testMoving; }
id<MTLBuffer> mc_shade_gpu_buffer(void) {
	return testGpu;
}
// The shade globals (mcshade.m in the game) for the glass mirror's sky pass (ptgi_glass_sky.metal): a check that wants the
// pass sets them (glassreflect.h glSkyGlobals); unset, mc_shade_frame_bytes says there is no frame yet and the pass is skipped.
static id<MTLBuffer> testShadeFrame, testShadeLook, testShadeGpu, testShadeResources;
static id<MTLTexture> testShadeLut, testShadeDummy;
static id<MTLSamplerState> testShadeLinear;
const void *mc_shade_frame_bytes(void) {
	return testShadeFrame ? testShadeFrame.contents : NULL;
}
int mc_shade_bind_render(id<MTLRenderCommandEncoder> r) {
	if (!r || !testShadeFrame) return 0;
	[r setFragmentBuffer:testShadeFrame offset:0 atIndex:16];
	[r setFragmentBuffer:testShadeLook offset:0 atIndex:17];
	[r setFragmentBuffer:testShadeGpu offset:0 atIndex:18];
	[r setFragmentBuffer:testShadeResources offset:0 atIndex:19];
	[r useResource:testShadeDummy usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
	[r setFragmentTexture:testShadeLut atIndex:17];
	[r setFragmentSamplerState:testShadeLinear atIndex:13];
	return 1;
}
id<MTLCommandBuffer> mc_frame_cmd(Enc *e) {
	if (e->render) {
		[e->render endEncoding];
		e->render = nil;
	}
	if (!e->cmd)
		e->cmd = [[e->ctx->queue commandBuffer] retain];
	return e->cmd;
}
MTLMathMode mc_math(void) { return MTLMathModeFast; } // (mcmetal.m's default: the volumetric light's march as GI rebuilds it)
id<MTLComputeCommandEncoder> mc_profiled_compute(Enc *e, id<MTLCommandBuffer> cb, MTLDispatchType t) {
	return [[cb computeCommandEncoderWithDispatchType:t] retain];
}
// Output into a file or pipe (run.sh's logged steps) stays line-buffered as on a terminal, so measurement lines and the
// FAIL lines on stderr keep their order, and a kept-going run that ends through _exit loses nothing it printed.
__attribute__((constructor)) static void fixtureLineBuffered(void) { setvbuf(stdout, NULL, _IOLBF, 0); }
static void failed(void) { fflush(stdout); _exit(1); }
// GI_KEEP_GOING=1 lists every failing check of a run instead of stopping at the first.
static void check(int v, const char *msg) {
	static int failures;
	if (!v) {
		fprintf(stderr, "FAIL %s\n", msg);
		if (!getenv("GI_KEEP_GOING")) exit(1);
		if (!failures++) atexit(failed);
	}
}
static void finish(Enc *e) {
	[e->cmd commit];
	[e->cmd waitUntilCompleted];
	check(e->cmd.status == MTLCommandBufferStatusCompleted, e->cmd.error.description.UTF8String);
	[e->cmd release];
	e->cmd = nil;
}

// Feed actual cached sections. The GPU only sees a complete, asynchronously published TLAS.
static void publishModels(GiState *g, const GiCell *cells, const GiParams *params, const GiModelFace *models, int count) {
	int n = params->info[0];
	GiCell *section = malloc(4096 * sizeof(*section));
	check(section != NULL, "fixture section allocation");
	for (int z = 0; z < n; z += 16)
		for (int y = 0; y < n; y += 16)
			for (int x = 0; x < n; x += 16) {
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						memcpy(section + giIndex(0, dy, dz, 16), cells + giIndex(x, y + dy, z + dz, n),
						       16 * sizeof(*section));
				check(mc_gi_chunk_put_models(g, x / 16, y / 16, z / 16, section, NULL, 0, models, count) > 0, "chunk upload");
			}
	free(section);
	check(mc_gi_chunks_submit(g, params) == 1, "build streamed scene");
	int status = 0;
	for (int i = 0; i < 10000 && status == 0; i++) {
		status = mc_gi_poll_publish(g, 1);
		if (!status)
			usleep(1000);
	}
	check(status == 1, "coherent scene publication");
}

// A held camera under TAA, as in play: ShadeTaa.jitter shifts the world projection by a
// Halton (2, 3) sub-pixel offset of the world raster, cycling over `phases` frames (32 at
// 50% resolution), and the GI resolve unprojects its receivers with that projection
// (ShadeFrameUpdater, ShadePixelGi, gi_pixel_trace). Sets this frame's jittered matrices
// and the previous frame's as the reprojection. `base` is the unjittered projection, the view is identity.
static float fixtureHalton(int index, int base) {
	float result = 0, f = 1;
	for (int i = index; i > 0; i /= base) {
		f /= base;
		result += f * (i % base);
	}
	return result;
}
static simd_float4x4 fixtureJitteredProjection(simd_float4x4 base, unsigned frame, unsigned phases, int width, int height) {
	int phase = (int)(frame % phases) + 1;
	float jx = fixtureHalton(phase, 2) - .5f, jy = fixtureHalton(phase, 3) - .5f;
	simd_float4x4 shift = matrix_identity_float4x4;
	shift.columns[3].x = 2 * jx / width;
	shift.columns[3].y = 2 * jy / height;
	return simd_mul(shift, base);
}
static void fixtureJitter(GiPixelParams *p, simd_float4x4 base, unsigned frame, unsigned phases, int width, int height) {
	simd_float4x4 now = fixtureJitteredProjection(base, frame, phases, width, height);
	p->prevViewProj = fixtureJitteredProjection(base, frame + phases - 1, phases, width, height);
	p->projection = now;
	p->invViewProj = simd_inverse(now);
}

static void publish(GiState *g, const GiCell *cells, const GiParams *params) {
	publishModels(g, cells, params, NULL, 0);
}

static NSString *fixtureShaders(NSString *dir) {
	NSMutableString *source = [NSMutableString stringWithString:@"#define MCOPT_GI\n"]; // as ShadePixelGi.shaderSource
	NSError *listError = nil;
	NSString *list = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"ptgi_pipeline.txt"]
	                                           encoding:NSUTF8StringEncoding error:&listError];
	check(list != nil, listError.localizedDescription.UTF8String);
	for (NSString *name in [list componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
		if (!name.length) continue;
		NSError *error = nil;
		NSString *part = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:name]
		                                           encoding:NSUTF8StringEncoding
		                                              error:&error];
		check(part != nil, error.localizedDescription.UTF8String);
		[source appendFormat:@"#line 1 \"%@\"\n%@\n", name, part];
	}
	return source;
}
