// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "../../../metal/src/main/native/mcgi.m"
#include "../../../metal/src/main/native/mcfargi.m"
#include "../../../metal/src/main/native/mcgientities.m"
#include "../../../metal/src/main/native/mcgipixel.m"
#include <math.h>
#include <unistd.h>

// This fixture has no active render pass to resume. The Prism transparency scene exercises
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
static id<MTLBuffer> testGpu, testMoving;
id<MTLBuffer> mc_dl_frame_buffer(void) { return testMoving; }
id<MTLBuffer> mc_shade_gpu_buffer(void) {
	return testGpu;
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
id<MTLComputeCommandEncoder> mc_profiled_compute(Enc *e, id<MTLCommandBuffer> cb, MTLDispatchType t) {
	return [[cb computeCommandEncoderWithDispatchType:t] retain];
}
static void check(int v, const char *msg) {
	if (!v) {
		fprintf(stderr, "FAIL %s\n", msg);
		exit(1);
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
