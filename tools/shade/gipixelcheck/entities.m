// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include "fixture.h"
typedef struct {
	float p[3];
	uint8_t color[4];
	float uv[2];
} TestVertex;
// The fixture uses the same any-hit table and material decoder as the shipped trace kernels.
#define GI_SHADER_SOURCE(...) @#__VA_ARGS__
static NSString *const actorKernel = GI_SHADER_SOURCE(
kernel void actor_test(GiAcceleration scene [[buffer(0)]],
                       device float4 *out [[buffer(1)]],
                       constant float &pose [[buffer(2)]],
                       device const uint *grid [[buffer(3)]],
                       constant GiAbsorbers &tint [[buffer(4)]],
                       device const GiActorArgs &actors [[buffer(21)]],
                       intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
                       uint i [[thread_position_in_grid]]) {
	float2 points[] = {float2(9, 10 + pose), float2(10.5, 10 + pose), float2(8.1, 11.8 + pose), float2(9, 10)};
	float3 direction(0, 0, -1);
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	auto hit = trace.intersect(ray(float3(points[i], 20), direction, .001, 16), scene, alpha);
	float3 normal = 0, color = 0;
	bool skinned = hit.type != intersection_type::none &&
	    giActorSurface(actors, hit.instance_id, hit.geometry_id, hit.primitive_id, hit.triangle_barycentric_coord, direction, normal, color);
	out[i] = float4(color, skinned ? 1 : 0);

	float3 start(points[i == 1 ? 0 : i], 20);
	uint marker = 0;
	float3 visible = giLightVisibility(start, direction, i == 1 ? 8.25 : 10, .75, scene,
	                                   actors, giGrid(grid), 32, tint, alpha, 2u, &marker);
	bool escapes = !skinned || trace.intersect(ray(float3(points[i], 12) + normal * .003, normal, .001, 10), scene, alpha).type == intersection_type::none;
	out[i+4] = float4(visible.r, marker, escapes, 0);
}
);
#undef GI_SHADER_SOURCE

static void actorFrame(Ctx *ctx, GiScene *terrain, GiActors *actors, id<MTLFunction> kernel, id<MTLFunction> cutout,
                       id<MTLFunction> actorCutout, int phase) {
	GiRayPipeline pipe = {};
	NSError *error = nil;
	check(giRayCreate(ctx->device, &pipe, kernel, cutout, actorCutout, nil, &error), error.description.UTF8String);
	// The left half of a slanted trapezoid is red and opaque. The right half is fully transparent.
	// World shape is fixed in phases 0/1 although the source vertices change to the new camera.
	float cameraX = phase ? 13 : 10, poseY = phase == 3 ? 32 : phase == 2 ? 3 : 0;
	TestVertex v[4] = {{{8 - cameraX, poseY - 2, 0}, {255, 255, 255, 255}, {0, 0}},
	                   {{12 - cameraX, poseY - 2, 0}, {255, 255, 255, 255}, {1, 0}},
	                   {{11 - cameraX, poseY + 2, 0}, {255, 255, 255, 255}, {1, 1}},
	                   {{9 - cameraX, poseY + 2, 0}, {255, 255, 255, 255}, {0, 1}}};
	id<MTLBuffer> vertex = [ctx->device newBufferWithBytes:v length:sizeof(v) options:MTLResourceStorageModeShared];
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	                                                                              width:2
	                                                                             height:1
	                                                                          mipmapped:NO];
	td.storageMode = MTLStorageModeShared;
	id<MTLTexture> skin = [ctx->device newTextureWithDescriptor:td];
	uint8_t pixels[8] = {255, 0, 0, 255, 0, 0, 255, 0};
	[skin replaceRegion:MTLRegionMake2D(0, 0, 2, 1) mipmapLevel:0 withBytes:pixels bytesPerRow:8];
	check(!giActorsRecord(actors, vertex, sizeof(v), 1, sizeof(TestVertex), 16, 12, skin, .1),
	      "out of bounds draw rejected");
	check(giActorsRecord(actors, vertex, 0, 1, sizeof(TestVertex), 16, 12, skin, .1), "retained skinned quad");
	GiActorFrame frame = {};
	id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
	check(giActorsBuild(actors, terrain, cb, (simd_float3){cameraX, 10, 12}, &frame), "combined TLAS");
	giActorsClear(actors);
	[vertex release];
	[skin release];
	id<MTLBuffer> result = [ctx->device newBufferWithLength:8 * sizeof(simd_float4)
	                                                options:MTLResourceStorageModeShared];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	check(giRayBind(c, cb, &pipe, terrain->texels, frame.arguments), "entity any-hit table");
	[c setAccelerationStructure:frame.scene atBufferIndex:0];
	[c setBuffer:frame.arguments offset:0 atIndex:21];
	[c setBuffer:terrain->cells offset:0 atIndex:3];
	[c setBytes:&terrain->absorbers length:sizeof(terrain->absorbers) atIndex:4];
	[c setBuffer:result offset:0 atIndex:1];
	[c setBytes:&poseY length:sizeof(poseY) atIndex:2];
	[c useResource:frame.leaf usage:MTLResourceUsageRead];
	[c useResource:frame.vertices usage:MTLResourceUsageRead];
	for (id<MTLTexture> t in frame.textures) [c useResource:t usage:MTLResourceUsageRead];
	for (id<MTLAccelerationStructure> t in terrain->leaves) [c useResource:t usage:MTLResourceUsageRead];
	[c dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
	[c endEncoding];
	giActorsReleaseFrame(&frame);
	giRayRelease(&pipe);
	[cb commit];
	[cb waitUntilCompleted];
	check(cb.status == MTLCommandBufferStatusCompleted, cb.error.description.UTF8String);
	simd_float4 *out = result.contents;
	printf("POSED phase=%d opaque=(%.3f %.3f %.3f) center=%.1f alphaHole=%.1f trapezoidGap=%.1f oldPose=%.1f\n", phase,
	       out[0].x, out[0].y, out[0].z, out[0].w, out[1].w, out[2].w, out[3].w);
	if (phase == 3) {
		check(out[0].w == 0 && out[1].w == 0 && out[2].w == 0 && out[3].w == 0,
		      "visible but out-of-volume geometry does not shadow the local scene");
		[result release];
		return;
	}
	check(out[0].x > .99 && out[0].y < .001 && out[0].z < .001 && out[0].w == 1, "actual skin at posed triangle hit");
	check(out[4].x == 0 && out[4].y == 2 && out[5].x == 1 && out[5].y == 0 && out[6].x == 1,
	      "dynamic occlusion excludes the source core and passes through real skin holes");
	check(out[4].z == 1, "outward reflected ray avoids the originating posed surface");
	check(out[1].w == 0 && out[2].w == 0, "cutout holes and space inside model bounds pass light");
	check(out[3].w == (phase == 2 ? 0 : 1),
	      "new camera preserves transformed positions; changed pose vacates old pixels");
	[result release];
}
int main(int argc, char **argv) {
	@autoreleasepool {
		check(argc > 1, "shader directory");
		Ctx ctx = {};
		ctx.device = MTLCreateSystemDefaultDevice();
		ctx.queue = [ctx.device newCommandQueue];
		NSString *dir = [NSString stringWithUTF8String:argv[1]];
		NSMutableString *src = [fixtureShaders(dir) mutableCopy];
		[src appendString:actorKernel];
		NSError *err = nil;
		MTLCompileOptions *opt = [MTLCompileOptions new];
		opt.languageVersion = MTLLanguageVersion3_0;
		id<MTLLibrary> lib = [ctx.device newLibraryWithSource:src options:opt error:&err];
		check(lib != nil, err.description.UTF8String);
		MTLFunctionConstantValues *testOptions = [[MTLFunctionConstantValues new] autorelease];
		bool withActors = true;
		[testOptions setConstantValue:&withActors type:MTLDataTypeBool atIndex:5];
		id<MTLFunction> kernel = [lib newFunctionWithName:@"actor_test" constantValues:testOptions error:&err],
		                cutout = [lib newFunctionWithName:@"gi_cutout"],
		                actor = [lib newFunctionWithName:@"gi_entity_cutout" constantValues:[[MTLFunctionConstantValues new] autorelease] error:&err]; // (141 undefined, as mcgipixel.m)
		char e[1024] = {};
		GiState *g = mc_gi_new(&ctx, e, sizeof(e));
		check(g != NULL, e);
		GiCell *empty = calloc(32 * 32 * 32, sizeof(GiCell));
		GiParams gp = {.info = {32, 0, 0, 0}};
		publish(g, empty, &gp);
		free(empty);
		GiActors *a = giActorsNew(ctx.device);
		for (int p = 0; p < 4; p++) actorFrame(&ctx, &g->current, a, kernel, cutout, actor, p);
		giActorsFree(a);
		mc_gi_free(g);
		[kernel release];
		[cutout release];
		[actor release];
		[lib release];
		[opt release];
		[src release];
		[ctx.queue release];
		[ctx.device release];
		return 0;
	}
}
