// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include "fixture.h"

// Expand merged rectangles back to block faces and compare them against a naive
// exterior mesher, including missing columns and floating canopy shelves.
static void checkMesh(void) {
	enum { W = 19, N = W * W };
	int16_t h[N], low[N];
	unsigned seed = 7123561;
	for (int pattern = 0; pattern < 15; pattern++) {
		for (int z = 0; z < W; z++)
			for (int x = 0; x < W; x++) {
				int i = x + z * W;
				seed = 1664525 * seed + 1013904223;
				h[i] = pattern == 0 ? -5 : pattern == 1 ? ((x + z) % 3 ? -12 : -7) : (int16_t)((seed >> 26) / 6 - 11);
				low[i] = h[i] - 1 - (int16_t)((seed >> 17) & 7);
				if (pattern > 1 && (seed & 15) == 0)
					h[i] = INT16_MIN;
			}
		FarMesh mesh = {0};
		unsigned char coverage[N][6] = {};
		check(farTops(h, W, &mesh) && farWalls(h, low, W, &mesh), "complete greedy exterior mesh");
		for (size_t k = 0; k < mesh.count; k++) {
			FarQuad q = mesh.quads[k];
			for (int z = q.z; z < q.z + q.depth; z++)
				for (int x = q.x; x < q.x + q.width; x++) {
					int i = x + z * W;
					check(x < W && z < W && q.top == h[i] && !coverage[i][q.face]++, "coplanar surface emitted once");
					if (q.face != 3) {
						int j = i + (q.face == 0 ? -1 : q.face == 1 ? 1 : q.face == 4 ? -W : W);
						check(j >= 0 && j < N && q.bottom == MAX(low[i], h[j]), "side respects the observed underside");
					}
				}
		}
		const int faces[] = {0, 1, 4, 5};
		for (int i = 0; i < N; i++) {
			check(coverage[i][3] == (h[i] != INT16_MIN), "all observed top faces covered");
			for (int k = 0; k < 4; k++) {
				int x = i % W + (k == 0	  ? -1
								 : k == 1 ? 1
										  : 0),
					z = i / W + (k == 2	  ? -1
								 : k == 3 ? 1
										  : 0),
					j = x + z * W;
				bool expected = x >= 0 && x < W && z >= 0 && z < W && h[j] != INT16_MIN && h[i] > MAX(h[j], low[i]);
				check(coverage[i][faces[k]] == expected, "all exterior risers covered");
			}
		}
		free(mesh.quads);
	}
}
static uint32_t rgb(float r, float g, float b) {
	return (uint32_t)roundf(sqrtf(r) * 255) | ((uint32_t)roundf(sqrtf(g) * 255) << 8) |
		   ((uint32_t)roundf(sqrtf(b) * 255) << 16);
}
static simd_float3 measure(Ctx *ctx, GiFarState *far, id<MTLComputePipelineState> pso, bool red, bool blocked,
						   bool emitter, bool directional) {
	enum { SIDE = 64, SAMPLES = 32768 };
	GiFarCell *cells = calloc(SIDE * SIDE, sizeof(*cells));
	for (int z = 0; z < SIDE; z++)
		for (int x = 0; x < SIDE; x++) {
			bool wall = x >= 34 && x < 37 && z >= 20 && z < 44,
				 baffle = blocked && x >= 32 && x < 33 && z >= 17 && z < 47;
			int h = wall ? 28 : baffle ? 34 : 8;
			GiFarCell *c = cells + x + z * SIDE;
			for (int i = 0; i < 4; i++)
				c->bounds[i] = h;
			c->flags = 0xf0fu;
			for (int sub = 0; sub < 4; sub++) {
				c->topColor[sub] = c->wallColor[sub] = wall && red ? rgb(.78, .03, .02)
													   : wall	   ? rgb(.55, .55, .55)
																   : rgb(.14, .14, .14);
				c->emission[sub] = wall && emitter ? rgb(.6, .04, .01) : 0;
			}
		}
	// Unobserved subcolumn and samples below physical surfaces must never acquire a guide.
	cells[0].flags &= ~(1u << 8);
	// A single raised block entirely inside one 2x2 group produces a real one-block side.
	cells[2 + 2 * SIDE].bounds[0] = 9;
	check(mc_fargi_submit(far, 0, 0, SIDE, cells), "surface submission");
	free(cells);
	for (int i = 0; i < 10000 && !(mc_fargi_poll(far) & 4); i++)
		usleep(1000);
	const GiFarScene *g = mc_fargi_scene(far);
	check(g != NULL, "published exterior mesh");
	GiPixelParams p = {0};
	p.sky = (simd_float4){.5, .5, .5, 0};
	p.sun = (simd_float4){1, 1, 1, 0};
	p.lightDir = (simd_float4){-.55, .835, 0, 0};
	p.environment.w = directional;
	p.control = (simd_uint4){1, 2, 0, 0};
	p.settings = (simd_float4){1, 0, 0, 2};
	GiFarParams fp = {.info = {SIDE, SIDE * SIDE * (sizeof(GiFarCell) / 4), 0, 0}};
	id<MTLBuffer> result = [ctx->device newBufferWithLength:SAMPLES * sizeof(simd_float4)
													options:MTLResourceStorageModeShared];
	MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:1 height:1 mipmapped:NO];
	descriptor.storageMode = MTLStorageModeShared;
	id<MTLTexture> environment = [ctx->device newTextureWithDescriptor:descriptor];
	_Float16 sky[4] = {0.05, 1, 0.1, 1};
	[environment replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:sky bytesPerRow:8];
	id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:pso];
	[c setTexture:environment atIndex:22];
	[c setAccelerationStructure:g->scene atBufferIndex:16];
	[c setBuffer:g->data offset:0 atIndex:17];
	[c setBytes:&p length:sizeof(p) atIndex:3];
	[c setBytes:&fp length:sizeof(fp) atIndex:18];
	[c setBuffer:result offset:0 atIndex:0];
	[c dispatchThreads:MTLSizeMake(SAMPLES, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
	[c endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	check(cb.status == MTLCommandBufferStatusCompleted, cb.error.description.UTF8String);
	simd_double3 sum = 0;
	simd_float4 *v = result.contents;
	for (int i = 0; i < SAMPLES; i++) {
		check(v[i].w == 1 && simd_all(isfinite(v[i].xyz)), "exterior rejection");
		sum += simd_make_double3(v[i].x, v[i].y, v[i].z);
	}
	simd_float3 mean = simd_make_float3(sum.x / SAMPLES, sum.y / SAMPLES, sum.z / SAMPLES);
	printf(
		"red=%d blocker=%d emission=%d RGB %.6f %.6f %.6f, triangles %d scene %.3f MiB build %.3f ms trace %.3f ms\n",
		red, blocked, emitter, mean.x, mean.y, mean.z, g->quadCount * 2, g->bytes / 1048576., g->buildMs,
		1000 * (cb.GPUEndTime - cb.GPUStartTime));
	[environment release];
	[result release];
	return mean;
}
int main(int argc, const char **argv) {
	@autoreleasepool {
		checkMesh();
		if (argc == 2 && !strcmp(argv[1], "--mesh-only")) { puts("PASS exterior rectangle coverage"); return 0; }
		check(argc > 1, "shader path");
		Ctx ctx = {0};
		ctx.device = MTLCreateSystemDefaultDevice();
		ctx.queue = [ctx.device newCommandQueue];
		check(ctx.device.supportsRaytracing, "device");
		NSString *source = [fixtureShaders([NSString stringWithUTF8String:argv[1]])
			stringByAppendingString:
				@"\nkernel void exterior_test(primitive_acceleration_structure a [[buffer(16)]],device const uint *d "
				@"[[buffer(17)]], constant GiFarParams &f [[buffer(18)]],constant GiPixelParams &p "
				@"[[buffer(3)]],device float4 *result [[buffer(0)]],texture2d<half> environment [[texture(22)]],uint i [[thread_position_in_grid]]){"
				@"device const GiFarCell *cells=reinterpret_cast<device const GiFarCell *>(d);float3 "
				@"at=float3(60.2,8,63.7),o=at,up=float3(0,1,0),tmp=at;"
				@"uint code=i%12288u, face=(code>>10u)%6u; float3 faceN=0; faceN[face>>1u]=(face&1u)?-1.0:1.0;"
				@"half tag=giPackFarGuide(half3(faceN),float(code&1023u)/1023.0,(code>>10u)>=6u); GiGuide "
				@"decoded=giUnpackGuide(tag);"
				@"bool roundtrip=as_type<ushort>(tag)==0xc400u+code && decoded.far && !decoded.entity && "
				@"all(decoded.normal==faceN) && abs(decoded.coverage-float(code&1023u)/1023.0)<.00001;"
				@"uint metadata=0; bool valid=roundtrip && giFarReceiver(at,up,f.info.x,cells,o,metadata) && "
				@"!giFarReceiver(at-float3(0,3,0),up,f.info.x,cells,tmp,metadata) && "
				@"!giFarReceiver(float3(.2,8,.2),up,f.info.x,cells,tmp,metadata);"
				@"float3 edgeAt=float3(5,8.5,4.5),edgeOrigin=edgeAt; valid=valid && "
				@"giFarReceiver(edgeAt,float3(1,0,0),f.info.x,cells,edgeOrigin,metadata);"
				@"intersector<triangle_data> probe; auto "
				@"sideHit=probe.intersect(ray(float3(5.7,8.5,4.5),float3(-1,0,0),.001,1),a);"
				@"valid=valid && sideHit.type!=intersection_type::none && abs(sideHit.distance-.7)<.001;"
				@"uint rng=giHash(i+332351u); float3 dir=giCosineSample(up,giPrimarySample(192u,i)); "
				@"result[i]=float4(giFarIncoming(o,dir,a,d,f,p,rng,true,environment,nullptr,nullptr,environment),float(valid));}"];
		NSError *error = nil;
		MTLCompileOptions *opts = [MTLCompileOptions new];
		opts.languageVersion = MTLLanguageVersion3_0;
		id<MTLLibrary> lib = [ctx.device newLibraryWithSource:source options:opts error:&error];
		check(lib != nil, error.localizedDescription.UTF8String);
		id<MTLFunction> fn = [lib newFunctionWithName:@"exterior_test" constantValues:[[MTLFunctionConstantValues new] autorelease] error:nil]; // (the distant march declares function constant 55: left undefined)
		id<MTLComputePipelineState> pso = [ctx.device newComputePipelineStateWithFunction:fn error:&error];
		check(pso != nil, error.localizedDescription.UTF8String);
		GiFarState *s = mc_fargi_new(&ctx);
		simd_float3 white = measure(&ctx, s, pso, 0, 0, 0, false), red = measure(&ctx, s, pso, 1, 0, 0, false);
		simd_float3 whiteBlocked = measure(&ctx, s, pso, 0, 1, 0, false), redBlocked = measure(&ctx, s, pso, 1, 1, 0, false),
					emitted = measure(&ctx, s, pso, 1, 0, 1, false);
		check(red.x / red.y > white.x / white.y * 1.12, "off-screen red donor color bleeding");
		check(simd_length(whiteBlocked - redBlocked) < .12 * simd_length(white - red),
			  "opaque baffle removes reflected color change");
		check(emitted.x > red.x * 1.15, "emissive surface contributes through ray hits");
		simd_float3 greenSky = measure(&ctx, s, pso, 0, 0, 0, true);
		check(greenSky.y > 3.0*greenSky.x && greenSky.y > 2.0*greenSky.z, "exterior escapes sample the live environment");
		mc_fargi_free(s);
		[pso release];
		[fn release];
		[lib release];
		[opts release];
		[ctx.queue release];
		[ctx.device release];
		return 0;
	}
}
