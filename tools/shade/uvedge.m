// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0
// (http://www.apache.org/licenses/LICENSE-2.0). Dev tool for mcopt native shading, not part of the mod.
// How far beyond its corners' range does a face's interpolated uv land on this GPU? The water module knows water by its sprite's
// atlas rectangle (shadeWaterSprite, water.metal), and FluidRenderer's still top face runs its uv exactly from one corner of
// that rectangle to the other: where a pixel's centre lies on the face's edge, the uv comes out beyond the rectangle by rounding.
// A lake of N x N unit faces (index order {0, 1, 2, 2, 3, 0}, as own draws them; positions relative to the eye, fov 70,
// 1470 x 864) in seven views, 16 x 16 sprites of three atlases. Per view: the fragments beyond the rectangle a frame (the exact
// test) and those the 2x2 quad's other lanes don't make up for (shadeQuadMax, as the terrain's stage takes it), the largest
// overshoot (uv units, ulp, and in pixels: over the uv's change a pixel) by how fast the uv changes, and what a tolerance of
// <px> pixels + <uv>, <cap> at most, leaves (shadeWaterSpriteTol: 1/16, 4e-6 and 2e-5).
// 2026-12-03, M1 Max, macOS 26: about 500 fragments a frame beyond the rectangle grazing along an axis (whole rows of pixels),
// 2 to 20 a frame in the other views; by 1.0e-5 = 169 ulp at most where the uv changes fastest (2e-5 pixels there) and by 3 ulp
// where it hardly changes (the eye 0.06 over the water looking down: 0.11 pixels there). 1/16 pixel alone leaves 100 fragments in
// 300 frames of that last view, 4e-6 alone 1506 in 300 frames of the grazing, turned one; both together none in 2100 frames.
// 2026-12-06: shadeWaterSpriteTol stops at 2e-5 since 5ef4992 (a sixteenth of the uv's change a pixel is several sprites wide
// where the uv changes by more than 1 a pixel, the far rows of the two grazing views), and the test here stops with it (cap, the
// fourth argument; 1 = none). Same machine, 2100 frames each: none left at 2e-5, at 1.5e-5, at 1.1e-5 or without the cap; 1 at
// 1e-5 (the largest overshoot), 70 at 8e-6, 867 at 5e-6. The cap is twice what the rounding reaches here.
//   clang -fobjc-arc -O1 -framework Foundation -framework Metal uvedge.m -o uvedge && ./uvedge [px [uv [frames [cap]]]]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>

static NSString *SRC = @""
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 pos [[position]]; float2 uv; };\n"
"struct U { float4x4 mvp; float4 rect; float4 tol; };\n" // tol.x: pixels (times the uv's change a pixel), tol.y: uv units, tol.z: the most (uv units)
"struct In { packed_float3 p; float pad; packed_float2 uv; packed_float2 pad2; };\n"
"vertex V vs(uint vid [[vertex_id]], const device In *v [[buffer(1)]], constant U &u [[buffer(0)]]) {\n"
"	V o; o.pos = u.mvp * float4(float3(v[vid].p), 1.0); o.uv = float2(v[vid].uv); return o;\n"
"}\n"
"static inline float qmax(float v) { v = max(v, quad_shuffle_xor(v, 1)); return max(v, quad_shuffle_xor(v, 2)); }\n"
"fragment float4 fs(V in [[stage_in]], constant U &u [[buffer(0)]]) {\n"
"	float2 uv = in.uv;\n"
"	float2 g = abs(dfdx(uv)) + abs(dfdy(uv));\n"
"	float2 o2 = max(u.rect.xy - uv, uv - u.rect.zw);\n" // above 0: beyond the rectangle
"	float pass = (all(uv >= u.rect.xy) && all(uv <= u.rect.zw)) ? 1.0 : 0.0;\n" // the exact test
"	float2 e = min(g * u.tol.x + u.tol.y, u.tol.z);\n"
"	float passT = (all(uv >= u.rect.xy - e) && all(uv <= u.rect.zw + e)) ? 1.0 : 0.0;\n" // with the tolerance
"	float opx = max(g.x > 0.0 ? o2.x / g.x : 0.0, g.y > 0.0 ? o2.y / g.y : 0.0);\n"
"	return float4(max(o2.x, o2.y), opx, 1.0 + pass + 2.0 * qmax(pass) + 4.0 * passT + 8.0 * qmax(passT), max(g.x, g.y));\n"
"}\n";

typedef struct { simd_float4x4 mvp; simd_float4 rect; simd_float4 tol; } U;
typedef struct { float p[3]; float pad; float uv[2]; float pad2[2]; } In;

static simd_float4x4 perspective(float fovy, float aspect, float n, float f) {
	float t = 1.0f / tanf(fovy * 0.5f);
	return (simd_float4x4) {{{t / aspect, 0, 0, 0}, {0, t, 0, 0}, {0, 0, f / (n - f), -1}, {0, 0, n * f / (n - f), 0}}};
}

// the view's rotation only (the positions come relative to the eye, as the game's): yaw about y, pitch down positive
static simd_float4x4 rotation(float yawDeg, float pitchDeg) {
	float y = yawDeg * (float) M_PI / 180.0f, p = pitchDeg * (float) M_PI / 180.0f;
	simd_float3 f = {sinf(y) * cosf(p), -sinf(p), cosf(y) * cosf(p)};
	simd_float3 s = simd_normalize(simd_cross(f, (simd_float3) {0, 1, 0})), u = simd_cross(s, f);
	return (simd_float4x4) {{{s.x, u.x, -f.x, 0}, {s.y, u.y, -f.y, 0}, {s.z, u.z, -f.z, 0}, {0, 0, 0, 1}}};
}

static uint32_t seed = 12345;
static float rnd(void) {
	seed = seed * 1664525u + 1013904223u;
	return (seed >> 8) / 16777216.0f;
}

int main(int argc, char **argv) {
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		id<MTLCommandQueue> queue = [dev newCommandQueue];
		MTLCompileOptions *o = [MTLCompileOptions new];
		o.languageVersion = MTLLanguageVersion3_0;
		NSError *e = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:SRC options:o error:&e];
		if (!lib) { NSLog(@"compile: %@", e); return 1; }
		const int W = 1470, H = 864, N = 320; // blocks a side
		const float tolPx = argc > 1 ? atof(argv[1]) : 1.0f / 16, tolUv = argc > 2 ? atof(argv[2]) : 4e-6f;
		const int FRAMES = argc > 3 ? atoi(argv[3]) : 100;
		const float tolCap = argc > 4 ? atof(argv[4]) : 2e-5f;
		MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
		cd.usage = MTLTextureUsageRenderTarget;
		cd.storageMode = MTLStorageModeShared;
		id<MTLTexture> tex = [dev newTextureWithDescriptor:cd];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"vs"];
		pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
		id<MTLRenderPipelineState> pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!pipe) { NSLog(@"pipeline: %@", e); return 1; }
		// a 16 x 16 sprite in a 1024 x 1024 atlas (corners that are round binary numbers, as the stitcher places them), one in a
		// 2048 x 1024 atlas, and one with corners that are not
		const float rects[3][4] = {{0.4375f, 0.578125f, 0.453125f, 0.59375f}, {0.71875f, 0.859375f, 0.7265625f, 0.875f}, {0.43751234f, 0.57813377f, 0.45313734f, 0.59375877f}};
		const char *rectName[3] = {"1024 atlas", "2048 x 1024 atlas", "odd corners"};
		// eyeY: the eye above the water; back: the lake's near shore ahead of the eye (below 0: the eye over the lake); fixed: no
		// jitter of the height and the pitch (a view along an axis keeps a block edge on a row of pixel centres)
		const struct { const char *name; float eyeY, pitch, yawJitter, back, eyeJitter; int fixed; } views[] = {
			{"far lake (eye +48, pitch 13.8)", 48.1f, 13.8f, 20.0f, 60.0f, 0.3f, 0},
			{"far lake along an axis (eye +48, pitch 13.8)", 48.1f, 13.8f, 0.0f, 60.0f, 0.0f, 1},
			{"grazing along an axis (eye +0.71, pitch 2)", 0.711f, 2.0f, 0.0f, 2.0f, 0.0f, 1},
			{"grazing, turned (eye +0.71, pitch 2)", 0.711f, 2.0f, 25.0f, 2.0f, 0.3f, 0},
			{"near and steep (eye +3, pitch 35)", 3.0f, 35.0f, 45.0f, 2.0f, 0.3f, 0},
			{"floating, looking down (eye +0.3, pitch 80)", 0.3f, 80.0f, 45.0f, -158.0f, 0.02f, 0},
			{"at the surface, looking down (eye +0.06, pitch 60)", 0.06f, 60.0f, 45.0f, -158.0f, 0.02f, 0}};
		const int VIEWS = sizeof views / sizeof views[0];
		const char *decade[8] = {"<1e-6", "<1e-5", "<1e-4", "<1e-3", "<1e-2", "<1e-1", "<1", "more"};
		float *px = malloc(sizeof(float) * 4 * W * H);
		long leftAll = 0;
		for (int r = 0; r < 3; r++) {
			printf("== sprite rectangle: %s; tolerance %g px + %g uv, at most %g; %d frames a view\n", rectName[r], tolPx, tolUv, tolCap, FRAMES);
			for (int vw = 0; vw < VIEWS; vw++) {
				long covered = 0, fail = 0, qfail = 0, failT = 0, qfailT = 0, envN[8] = {0};
				double envUv[8] = {0}, envPx[8] = {0};
				int maxRow = 0;
				for (int f = 0; f < FRAMES; f++) {
					// the eye somewhere within a block, the lake ahead of it
					float ex = N * 0.5f + rnd(), ez = -views[vw].back - rnd(), ey = views[vw].eyeY + rnd() * views[vw].eyeJitter;
					float yaw = (rnd() - 0.5f) * 2.0f * views[vw].yawJitter, pitch = views[vw].pitch + (views[vw].fixed ? 0.0f : rnd() - 0.5f);
					In *v = malloc(sizeof(In) * N * N * 6);
					int n = 0;
					const int idx[6] = {0, 1, 2, 2, 3, 0};
					const float *q = rects[r];
					for (int z = 0; z < N; z++) for (int x = 0; x < N; x++) {
						// a top face goes NW, SW, SE, NE
						float c[4][2] = {{x, z}, {x, z + 1}, {x + 1, z + 1}, {x + 1, z}}, t[4][2] = {{q[0], q[1]}, {q[0], q[3]}, {q[2], q[3]}, {q[2], q[1]}};
						for (int k = 0; k < 6; k++) v[n++] = (In) {{c[idx[k]][0] - ex, -ey, c[idx[k]][1] - ez}, 0, {t[idx[k]][0], t[idx[k]][1]}, {0, 0}};
					}
					id<MTLBuffer> buf = [dev newBufferWithBytes:v length:sizeof(In) * n options:MTLResourceStorageModeShared];
					free(v);
					U u = {simd_mul(perspective(70.0f * (float) M_PI / 180.0f, (float) W / H, 0.05f, 1024.0f), rotation(yaw, pitch)), {q[0], q[1], q[2], q[3]}, {tolPx, tolUv, tolCap, 0}};
					id<MTLCommandBuffer> cb = [queue commandBuffer];
					MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
					rp.colorAttachments[0].texture = tex;
					rp.colorAttachments[0].loadAction = MTLLoadActionClear;
					rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
					rp.colorAttachments[0].storeAction = MTLStoreActionStore;
					id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
					[re setRenderPipelineState:pipe];
					[re setCullMode:MTLCullModeNone];
					[re setVertexBytes:&u length:sizeof u atIndex:0];
					[re setFragmentBytes:&u length:sizeof u atIndex:0];
					[re setVertexBuffer:buf offset:0 atIndex:1];
					[re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:n];
					[re endEncoding];
					[cb commit];
					[cb waitUntilCompleted];
					[tex getBytes:px bytesPerRow:sizeof(float) * 4 * W fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
					for (int y = 0; y < H; y++) {
						int row = 0;
						for (int x = 0; x < W; x++) {
							const float *p = px + 4 * (y * W + x);
							int m = (int) p[2];
							if (m == 0) continue;
							m -= 1;
							covered++;
							if (!(m & 1)) {
								fail++;
								double gr = p[3];
								int d = gr < 1e-6 ? 0 : gr < 1e-5 ? 1 : gr < 1e-4 ? 2 : gr < 1e-3 ? 3 : gr < 1e-2 ? 4 : gr < 1e-1 ? 5 : gr < 1.0 ? 6 : 7;
								envN[d]++;
								if (p[0] > envUv[d]) envUv[d] = p[0];
								if (p[1] > envPx[d]) envPx[d] = p[1];
							}
							if (!(m & 2)) { qfail++; row++; }
							if (!(m & 4)) failT++;
							if (!(m & 8)) qfailT++;
						}
						if (row > maxRow) maxRow = row;
					}
				}
				leftAll += failT;
				printf("  %-50s %8.0f px a frame; beyond the rectangle %7.2f a frame, %7.2f after the quad's max (at most %d in a row); with the tolerance %ld, %ld in all\n",
					views[vw].name, (double) covered / FRAMES, (double) fail / FRAMES, (double) qfail / FRAMES, maxRow, failT, qfailT);
				printf("  %-50s by the uv's change a pixel:", "");
				// (an ulp of a float in [0.5, 1): 5.96e-8)
				for (int d = 0; d < 8; d++) if (envN[d]) printf(" [%s: %ld, to %.1e = %.0f ulp, %.1e px]", decade[d], envN[d], envUv[d], envUv[d] / 5.96e-8, envPx[d]);
				printf("\n");
			}
		}
		free(px);
		printf("%s: %ld fragments beyond the rectangle with the tolerance\n", leftAll ? "LEFT" : "OK", leftAll);
		return leftAll ? 1 : 0;
	}
}
