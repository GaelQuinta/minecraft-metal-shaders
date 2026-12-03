// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0
// (http://www.apache.org/licenses/LICENSE-2.0). Dev tool for mcopt native shading, not part of the mod.
// Do T-junctions between merged and unmerged coplanar quads leave pixels open on this GPU, and how wide a seam closes them?
// OwnWaterMerge merges a lake's flat faces into rectangles: where the corner of one quad lies on the edge of another, the
// rasterizer, which rounds each vertex by itself, may leave single pixels of that edge uncovered.
// A horizontal plane of 192 x 192 blocks drawn two ways into a coverage target (1470 x 864, fov 70):
//   reference: a quad a block (vanilla's water);
//   mixed: 16 x 16 sections, alternately one merged quad and 256 unit quads (a T-junction on every block of every section
//          border; the rim stays unit quads, so the outline is the reference's), with a seam over each edge of a merged quad:
//          stored half a block to either side of the edge's line and drawn <width> pixels to either side of it by the vertex
//          stage, half a block at most (the sums of own/terrain.metal's ownShade, OWN_WATER_SEAMS).
// Per view and seam width, over <frames> frames with the eye anywhere around the plane (the same for every width): the pixels
// the reference covers and the mixed mesh doesn't (open) a frame, the other way round (extra), and the fragments the seams
// draw a frame. Five views keep the plane large on screen (the eye 0.5 to 50 blocks over it, the nearer the lower); in the
// sixth it is a band 2 pixels high (the eye 0.5 to 2.5 blocks over it and 90 to 200 beyond its rim: a block is under 1/200
// pixel deep there). Exits 0 when no pixel is open or extra in the five at the width that ships (OwnWaterMerge.SEAM_PX, 1/8).
// 2026-12-03, M1 Max, macOS 26, 300 frames a view. The five views: 3.2 to 5.4 open pixels a frame without seams; none with
// seams from 1/256 pixel up (at 1/8 they draw 1177 to 1580 fragments a frame, 1.2 to 2.6 % of the plane's pixels); 1.0 to
// 1.8 open at 1/1024. The band: 3.1 a frame without seams, and 2 pixels in the 300 frames with seams of any width from 1/256
// pixel up: half a block is under the rasterizer's rounding there (1/256 pixel), and a seam is never wider (it would leave
// the faces beside its edge).
//   clang -fobjc-arc -O1 -framework Foundation -framework Metal tjunction.m -o tjunction && ./tjunction [frames]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>

static NSString *SRC = @""
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 pos [[position]]; float seam; };\n"
"struct U { float4x4 mvp; float2 screen; float seamPx; float pad; };\n"
"struct In { packed_float3 p; float kind; float side; packed_float3 pad; };\n"
// a seam's vertex: stored half a block to its side of the seam's line (kind 1: the line runs along z; 2: along x), drawn seamPx
// pixels to that side of it, half a block at most
"vertex V vs(uint vid [[vertex_id]], const device In *v [[buffer(1)]], constant U &u [[buffer(0)]]) {\n"
"	V o; float3 p = float3(v[vid].p); float kind = v[vid].kind, side = v[vid].side; o.seam = kind;\n"
"	if (kind > 0.5) {\n"
"		float3 across = kind < 1.5 ? float3(1, 0, 0) : float3(0, 0, 1);\n"
"		float3 q = p - side * 0.5 * across;\n" // on the line
"		float4 c = u.mvp * float4(q, 1.0), ca = u.mvp * float4(across, 0.0), cl = u.mvp * float4(across.zyx, 0.0);\n"
"		float w = 0.5;\n"
"		if (c.w > 1e-3) {\n"
			// pixels a block at the line point, across the line and along it; across, the part square to the line on screen
"			float2 hs = 0.5 * u.screen;\n"
"			float2 da = (ca.xy * c.w - c.xy * ca.w) / (c.w * c.w) * hs, dl = (cl.xy * c.w - c.xy * cl.w) / (c.w * c.w) * hs;\n"
"			float ll = length(dl);\n"
"			float perp = ll > 1e-6 ? abs(da.x * dl.y - da.y * dl.x) / ll : length(da);\n"
"			w = min(0.5, u.seamPx / max(perp, 1e-6));\n"
"		}\n"
"		p = q + side * w * across;\n"
"	}\n"
"	o.pos = u.mvp * float4(p, 1.0);\n"
"	return o;\n"
"}\n"
"fragment float4 fs(V in [[stage_in]]) { return float4(1.0); }\n"
// the seams' fragments, added up a pixel
"fragment float4 fs_count(V in [[stage_in]]) {\n"
"	if (in.seam < 0.5) discard_fragment();\n"
"	return float4(1.0 / 255.0);\n"
"}\n";

typedef struct { simd_float4x4 mvp; simd_float2 screen; float seamPx; float pad; } U;
typedef struct { float p[3]; float kind; float side; float pad[3]; } In;

static simd_float4x4 perspective(float fovy, float aspect, float n, float f) {
	float t = 1.0f / tanf(fovy * 0.5f);
	return (simd_float4x4) {{{t / aspect, 0, 0, 0}, {0, t, 0, 0}, {0, 0, f / (n - f), -1}, {0, 0, n * f / (n - f), 0}}};
}

static simd_float4x4 lookAt(simd_float3 eye, simd_float3 at) {
	simd_float3 f = simd_normalize(at - eye), s = simd_normalize(simd_cross(f, (simd_float3) {0, 1, 0})), u = simd_cross(s, f);
	return (simd_float4x4) {{{s.x, u.x, -f.x, 0}, {s.y, u.y, -f.y, 0}, {s.z, u.z, -f.z, 0}, {-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1}}};
}

static const int IDX[6] = {0, 1, 2, 0, 2, 3};

// a face over x0..x1, z0..z1 of the plane
static int face(In *v, int n, float x0, float z0, float x1, float z1) {
	const float c[4][2] = {{x0, z0}, {x0, z1}, {x1, z1}, {x1, z0}};
	for (int k = 0; k < 6; k++) v[n++] = (In) {{c[IDX[k]][0], 0, c[IDX[k]][1]}, 0, 0, {0, 0, 0}};
	return n;
}

// a seam over the line at l (kind 1: x = l, from..to in z; 2: z = l, from..to in x), stored half a block to either side
static int seam(In *v, int n, int kind, float l, float from, float to) {
	const float c[4][2] = {{-1, from}, {-1, to}, {1, to}, {1, from}};
	for (int k = 0; k < 6; k++) {
		float side = c[IDX[k]][0], t = c[IDX[k]][1];
		if (kind == 1) v[n++] = (In) {{l + side * 0.5f, 0, t}, 1, side, {0, 0, 0}};
		else v[n++] = (In) {{t, 0, l + side * 0.5f}, 2, side, {0, 0, 0}};
	}
	return n;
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
		const int W = 1470, H = 864, N = 192, S = N / 16; // blocks a side, sections a side
		const int FRAMES = argc > 1 ? atoi(argv[1]) : 300;
		MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:W height:H mipmapped:NO];
		cd.usage = MTLTextureUsageRenderTarget;
		cd.storageMode = MTLStorageModeShared;
		// the reference's coverage, the mixed mesh's, the seams' fragments
		id<MTLTexture> tex[3] = {[dev newTextureWithDescriptor:cd], [dev newTextureWithDescriptor:cd], [dev newTextureWithDescriptor:cd]};
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"vs"];
		pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
		id<MTLRenderPipelineState> pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!pipe) { NSLog(@"pipeline: %@", e); return 1; }
		pd.fragmentFunction = [lib newFunctionWithName:@"fs_count"];
		pd.colorAttachments[0].blendingEnabled = YES;
		pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
		pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
		id<MTLRenderPipelineState> countPipe = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!countPipe) { NSLog(@"count pipeline: %@", e); return 1; }
		In *ref = malloc(sizeof(In) * N * N * 6);
		int nRef = 0;
		for (int z = 0; z < N; z++) for (int x = 0; x < N; x++) nRef = face(ref, nRef, x, z, x + 1, z + 1);
		id<MTLBuffer> refBuf = [dev newBufferWithBytes:ref length:sizeof(In) * nRef options:MTLResourceStorageModeShared];
		free(ref);
		// (ships: OwnWaterMerge.SEAM_PX's default, which decides the exit status)
		const struct { const char *name; float px; int ships; } widths[] = {
			{"no seams", 0, 0}, {"seams 1/2 px either side", 0.5f, 0}, {"seams 1/4 px", 0.25f, 0}, {"seams 1/8 px (ships)", 0.125f, 1}, {"seams 1/16 px", 1.0f / 16, 0},
			{"seams 1/32 px", 1.0f / 32, 0}, {"seams 1/64 px", 1.0f / 64, 0}, {"seams 1/128 px", 1.0f / 128, 0}, {"seams 1/256 px", 1.0f / 256, 0},
			{"seams 1/1024 px", 1.0f / 1024, 0}};
		const int WIDTHS = sizeof widths / sizeof widths[0];
		// the eye's height over the plane (up to 2 blocks more) and how far beyond the plane's rim it stands (up to 110 blocks
		// more); band: the plane a band 2 pixels high, where half a block is under the rasterizer's rounding (reported apart)
		const struct { float height, back; int band; } views[] = {{0.5f, 5, 0}, {1, 10, 0}, {3, 20, 0}, {8, 40, 0}, {50, 90, 0}, {0.5f, 90, 1}};
		const int VIEWS = sizeof views / sizeof views[0];
		uint8_t *a = malloc(W * H), *b = malloc(W * H), *c = malloc(W * H);
		long bad = 0, bandLeft = 0;
		for (int h = 0; h < VIEWS; h++) {
			printf("== the eye %g to %g blocks over the plane, %g to %g beyond its rim%s; %d frames\n", views[h].height, views[h].height + 2.0f, views[h].back,
				views[h].back + 110.0f, views[h].band ? " (the band)" : "", FRAMES);
			for (int m = 0; m < WIDTHS; m++) {
				In *mix = malloc(sizeof(In) * (N * N + S * S * 4) * 6);
				int nMix = 0;
				for (int sz = 0; sz < S; sz++) for (int sx = 0; sx < S; sx++) {
					if (((sx + sz) & 1) && sx > 0 && sx < S - 1 && sz > 0 && sz < S - 1) {
						float x0 = sx * 16, z0 = sz * 16, x1 = x0 + 16, z1 = z0 + 16;
						nMix = face(mix, nMix, x0, z0, x1, z1);
						if (widths[m].px > 0) {
							nMix = seam(mix, nMix, 1, x0, z0, z1);
							nMix = seam(mix, nMix, 1, x1, z0, z1);
							nMix = seam(mix, nMix, 2, z0, x0, x1);
							nMix = seam(mix, nMix, 2, z1, x0, x1);
						}
					} else {
						for (int z = 0; z < 16; z++) for (int x = 0; x < 16; x++) nMix = face(mix, nMix, sx * 16 + x, sz * 16 + z, sx * 16 + x + 1, sz * 16 + z + 1);
					}
				}
				id<MTLBuffer> mixBuf = [dev newBufferWithBytes:mix length:sizeof(In) * nMix options:MTLResourceStorageModeShared];
				free(mix);
				long open = 0, extra = 0, covered = 0, framesOpen = 0, seamFrags = 0;
				uint32_t s = 777;
				for (int f = 0; f < FRAMES; f++) {
					s = s * 1664525u + 1013904223u; float r1 = (s >> 8) / 16777216.0f;
					s = s * 1664525u + 1013904223u; float r2 = (s >> 8) / 16777216.0f;
					s = s * 1664525u + 1013904223u; float r3 = (s >> 8) / 16777216.0f;
					// the eye on a circle around the plane's centre, from any side (the seams' lines at every angle on screen), looking at
					// about the centre
					float th = r1 * 6.2831853f, R = N * 0.5f + views[h].back + r3 * 110.0f;
					simd_float3 eye = {N * 0.5f + sinf(th) * R, views[h].height + r2 * 2.0f, N * 0.5f - cosf(th) * R};
					simd_float3 at = {N * 0.5f + (r2 - 0.5f) * 30.0f, 0.0f, N * 0.5f + (r3 - 0.5f) * 30.0f};
					U u = {simd_mul(perspective(70.0f * (float) M_PI / 180.0f, (float) W / H, 0.05f, 2000.0f), lookAt(eye, at)), {W, H}, widths[m].px, 0};
					id<MTLCommandBuffer> cb = [queue commandBuffer];
					for (int k = 0; k < 3; k++) {
						MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
						rp.colorAttachments[0].texture = tex[k];
						rp.colorAttachments[0].loadAction = MTLLoadActionClear;
						rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
						rp.colorAttachments[0].storeAction = MTLStoreActionStore;
						id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
						[r setRenderPipelineState:k == 2 ? countPipe : pipe];
						[r setVertexBytes:&u length:sizeof u atIndex:0];
						[r setVertexBuffer:k == 0 ? refBuf : mixBuf offset:0 atIndex:1];
						[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:k == 0 ? nRef : nMix];
						[r endEncoding];
					}
					[cb commit];
					[cb waitUntilCompleted];
					[tex[0] getBytes:a bytesPerRow:W fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
					[tex[1] getBytes:b bytesPerRow:W fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
					[tex[2] getBytes:c bytesPerRow:W fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
					long g = 0;
					for (int i = 0; i < W * H; i++) {
						seamFrags += c[i];
						if (a[i]) covered++;
						if (a[i] && !b[i]) g++;
						if (!a[i] && b[i]) extra++;
					}
					open += g;
					if (g) framesOpen++;
				}
				if (widths[m].ships) *(views[h].band ? &bandLeft : &bad) += open + extra;
				printf("  %-26s plane %6.0f px a frame; open %6.3f a frame (in %3ld of %d frames); extra %.3f; the seams' fragments %5.0f a frame\n",
					widths[m].name, (double) covered / FRAMES, (double) open / FRAMES, framesOpen, FRAMES, (double) extra / FRAMES, (double) seamFrags / FRAMES);
			}
		}
		free(a); free(b); free(c);
		printf("%s: %ld pixels open or extra with the seams as they ship (%ld more in the band, where half a block is under the rounding)\n",
			bad ? "LEFT" : "OK", bad, bandLeft);
		return bad ? 1 : 0;
	}
}
