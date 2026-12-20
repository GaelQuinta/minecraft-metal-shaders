// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// Headless check of the TAAU passes (mctaa.m + resources/mcopt/shade/taa.metal), no game: a synthetic scene (a checkered
// ground with thin lines under a sky, the kind of high-frequency pixel-art content that shimmers in Minecraft) is ray-cast
// per pixel with the jittered projection into a sub-rect of fixed-size input textures (colour RGBA8 + reversed-Z
// Depth32Float, like the game's world target), resolved by the real mc_taa_resolve into an output-size RGBA8 target, and
// compared with a 4x4-supersampled, unjittered ground truth at output size.
//   taatest <taa.metal> correct      error vs ground truth: plain (no AA) vs TAAU, still / turning / moving camera, 3 scales
//   taatest <taa.metal> perf W H S   GPU time of the two TAAU passes alone at output W x H from scale S (TAASTILL=1: the still
//                                    camera's path, TAASTILL=2: with the still cycle)
//   taatest <taa.metal> ripple [S..] a still camera at each scale (1.0 0.8 0.67 0.55), without / with the still cycle
//                                    (mcopt.shade.taa.stillCycle): how much the settled picture still moves, how fast it takes a
//                                    change of the scene, and the trail on the ground behind a ball that crosses it
// Links the jar build's libmcmetal.dylib (Ctx/Enc from mcmetal.m, mc_taa_* from mctaa.m).
#import <Metal/Metal.h>
#import <simd/simd.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#import "mcmetal.h"

typedef struct Taa Taa;
Ctx *mc_create(char *name, int nameCap, char *err, int errCap);
Enc *mc_enc_new(Ctx *ctx);
id<MTLCommandBuffer> mc_enc_commit(Enc *enc);
Taa *mc_taa_new(Ctx *ctx, const char *source, int flags, char *err, int errCap);
int mc_taa_resize(Taa *t, Ctx *ctx, int width, int height);
id<MTLTexture> mc_taa_history(Taa *t);
id<MTLTexture> mc_taa_history_depth(Taa *t);
void mc_taa_free(Taa *t);
void mc_taa_resolve(Enc *enc, Taa *t, id<MTLTexture> color, id<MTLTexture> depth, id<MTLTexture> reactive, id<MTLTexture> dst,
	const void *params, int paramsLength);
void mc_taa_movers(Taa *t, const void *data, int length);

// Same layout as TaaParams in taa.metal.
typedef struct {
	simd_float4x4 invCur, prevVP;
	simd_float4 ground, input, output, jitter, blend, misc, sharpen;
	simd_float4x4 reproj; // prevVP x invCur (FT2.8)
	simd_float4 leafNow, leafPrev, leafCam, still; // 0: no swaying leaves, the whole clip at once
	simd_float4 edge; // still two-layer edges (#137): 0 = as before
	simd_float4 calm; // a drifting camera (TaaConfig.calmPx), the layer test (layerKeep): 0 = off
} Params;
_Static_assert(sizeof(Params) == 400, "TaaParams shader ABI");

static NSString *sceneSource = @
	"#include <metal_stdlib>\n"
	"using namespace metal;\n"
	"struct Scene { float4x4 invVP; float4x4 VP; float4 camera; float4 size; float4 mover; };\n"
	"struct V { float4 position [[position]]; };\n"
	"vertex V scene_vs(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); V v; v.position = float4(p * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
	// the scene at NDC ndc: rgb (an sRGB-like value, like the game's tonemapped output) and reversed-Z depth
	"static float4 shadeAt(float2 ndc, constant Scene &s, thread float &depth) {\n"
	"  float4 a = s.invVP * float4(ndc, 1.0, 1.0), b = s.invVP * float4(ndc, 0.0, 1.0);\n"
	"  float3 o = a.xyz / a.w, d = normalize(b.xyz / b.w - o);\n"
	"  float t = d.y > -1e-4 ? 1e9 : (-2.0 - o.y) / d.y;\n"
	"  if (s.mover.w > 0.0) {\n"                                         // a ball in front of the ground (trail): xyz centre, w radius
	"    float3 oc = o - s.mover.xyz;\n"
	"    float bq = dot(d, oc), h = bq * bq - dot(oc, oc) + s.mover.w * s.mover.w, ts = -bq - sqrt(max(h, 0.0));\n"
	"    if (h > 0.0 && ts > 0.0 && ts < t) {\n"
	"      float3 ps = o + d * ts;\n"
	"      float4 cs = s.VP * float4(ps, 1.0);\n"
	"      depth = cs.z / cs.w;\n"
	"      return float4(float3(0.75, 0.1, 0.55) * (0.7 + 0.3 * (ps.y - s.mover.y) / s.mover.w), 1.0);\n"
	"    }\n"
	"  }\n"
	"  if (d.y > -1e-4 && s.camera.w > 1.5) {\n"                     // camera.w 2 (mobghost): Distant Horizons' far land there instead
	"    depth = 0.0; float2 a = floor(float2(atan2(d.x, d.z), d.y) * 160.0);\n"
	"    float k = fmod(abs(a.x + a.y), 2.0);\n"
	"    return float4(k < 0.5 ? float3(0.22, 0.30, 0.18) : float3(0.30, 0.27, 0.20), -1.0 / 300.0);\n"
	"  }\n"
	"  if (d.y > -1e-4) { depth = 0.0; return float4(mix(float3(0.75, 0.85, 1.0), float3(0.3, 0.5, 0.9), saturate(d.y * 2.0)), 1.0); }\n"
	"  float3 p = o + d * t;\n"
	"  float4 c = s.VP * float4(p, 1.0);\n"
	"  depth = c.z / c.w;\n"
	"  float3 w = p + s.camera.xyz;\n"                                  // absolute position: the pattern is fixed in the world
	"  float2 cell = floor(w.xz);\n"
	"  float k = fmod(abs(cell.x + cell.y), 2.0);\n"
	"  float3 col = k < 0.5 ? float3(0.35, 0.55, 0.25) : float3(0.55, 0.45, 0.3);\n"
	"  float2 f = fract(w.xz * 0.25);\n"
	"  if (f.x < 0.03 || f.y < 0.03) col = float3(0.95, 0.95, 0.9);\n"   // thin lines every 4 blocks (aliasing bait)
	"  float2 g = fract(w.xz * 16.0);\n"                                // 1/16-block texels, like a pixel-art atlas
	"  col *= (g.x < 0.5) == (g.y < 0.5) ? 1.0 : 0.85;\n"
	"  if (s.camera.w > 0.5 && w.x > 6.0) col *= 0.45;\n"              // camera.w 1 (ripple): the scene changed, a shadow over one side
	"  if (s.camera.w > 0.5 && w.x > -6.0 && w.x < -2.0 && w.z < -10.0 && w.z > -40.0) col = float3(0.1, 0.1, 0.5);\n" // and a dark patch
	// cost plants: patches of resting blades, moving blades and ground cover in the scene alpha.
	"  if (s.camera.w < 0.0) return float4(col, k < 0.5 ? (f.x < 0.35 ? 1336.0 : 1387.0) : (f.x < 0.1 ? 1.4375 : 1.0));\n"
	"  return float4(col, 1.0);\n"
	"}\n"
	"struct Out { float4 color [[color(0)]]; float depth [[depth(any)]]; };\n"
	"fragment Out scene_fs(V v [[stage_in]], constant Scene &s [[buffer(0)]]) {\n"
	"  Out o; float z;\n"
	"  o.color = shadeAt(v.position.xy / s.size.xy * 2.0 - 1.0, s, z);\n"
	"  o.depth = z; return o;\n"
	"}\n"
	"fragment float4 truth_fs(V v [[stage_in]], constant Scene &s [[buffer(0)]]) {\n"
	"  float4 sum = 0.0; float z;\n"
	"  for (int j = 0; j < 4; j++) for (int i = 0; i < 4; i++) {\n"
	"    float2 p = floor(v.position.xy) + (float2(i, j) + 0.5) / 4.0;\n"
	"    sum += shadeAt(p / s.size.xy * 2.0 - 1.0, s, z);\n"
	"  }\n"
	"  return sum / 16.0;\n"
	"}\n"
	// bilinear upscale of the plain (unjittered) input's sub-rect: what render scale without TAAU would look like
	"fragment float4 upscale_fs(V v [[stage_in]], constant Scene &s [[buffer(0)]], texture2d<float> t [[texture(0)]]) {\n"
	"  constexpr sampler lin(filter::linear, address::clamp_to_edge);\n"
	"  return t.sample(lin, v.position.xy / s.size.xy * s.size.zw / float2(t.get_width(), t.get_height()));\n"
	"}\n";

typedef struct { simd_float4x4 invVP, VP; simd_float4 camera, size, mover; } Scene;

static simd_float4x4 perspective(float fovY, float aspect, float n, float f) {
	float y = 1.0f / tanf(fovY * 0.5f), x = y / aspect;
	// reversed Z: near -> 1, far -> 0 (renderpearl's), view space looks down -z
	simd_float4x4 m = {{{x, 0, 0, 0}, {0, y, 0, 0}, {0, 0, n / (f - n), -1}, {0, 0, n * f / (f - n), 0}}};
	return m;
}
static simd_float4x4 rotation(float yaw, float pitch) {
	float cy = cosf(yaw), sy = sinf(yaw), cp = cosf(pitch), sp = sinf(pitch);
	simd_float4x4 ry = {{{cy, 0, -sy, 0}, {0, 1, 0, 0}, {sy, 0, cy, 0}, {0, 0, 0, 1}}};
	simd_float4x4 rx = {{{1, 0, 0, 0}, {0, cp, sp, 0}, {0, -sp, cp, 0}, {0, 0, 0, 1}}};
	return simd_mul(rx, ry);
}
static simd_float4x4 translation(float x, float y, float z) {
	simd_float4x4 m = matrix_identity_float4x4;
	m.columns[3] = simd_make_float4(x, y, z, 1);
	return m;
}
static float halton(int i, int b) {
	float r = 0, f = 1;
	for (; i > 0; i /= b) {
		f /= b;
		r += f * (i % b);
	}
	return r;
}

static id<MTLDevice> dev;
static id<MTLRenderPipelineState> scenePso, truthPso, upscalePso;
static id<MTLDepthStencilState> depthAlways;

static id<MTLTexture> tex(MTLPixelFormat f, int w, int h, MTLTextureUsage u) {
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
	d.storageMode = MTLStorageModePrivate;
	d.usage = u;
	return [dev newTextureWithDescriptor:d];
}

static void drawScene(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> pso, id<MTLTexture> color, id<MTLTexture> depth, int vw, int vh,
	Scene *s, id<MTLTexture> src) {
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = color;
	rp.colorAttachments[0].loadAction = MTLLoadActionClear;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	if (depth) {
		rp.depthAttachment.texture = depth;
		rp.depthAttachment.loadAction = MTLLoadActionClear;
		rp.depthAttachment.clearDepth = 0;
		rp.depthAttachment.storeAction = MTLStoreActionStore;
	}
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	[r setViewport:(MTLViewport) {0, 0, vw, vh, 0, 1}];  // the live sub-rect, like the game's dynamic resolution
	[r setRenderPipelineState:pso];
	if (depth) [r setDepthStencilState:depthAlways];
	[r setFragmentBytes:s length:sizeof *s atIndex:0];
	if (src) [r setFragmentTexture:src atIndex:0];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
}

static uint8_t *readback(id<MTLTexture> t, id<MTLCommandQueue> q) {
	int w = (int) t.width, h = (int) t.height;
	id<MTLBuffer> b = [dev newBufferWithLength:(NSUInteger) w * h * 4 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
	[bl copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:b
		destinationOffset:0 destinationBytesPerRow:w * 4 destinationBytesPerImage:(NSUInteger) w * h * 4];
	[bl endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	uint8_t *p = malloc((size_t) w * h * 4);
	memcpy(p, b.contents, (size_t) w * h * 4);
	return p;
}

// mean absolute error (0-255 scale, rgb), and the share of pixels off by more than 24/255
static void compare(const uint8_t *a, const uint8_t *b, int n, double *mae, double *bad) {
	double s = 0;
	long big = 0;
	for (int i = 0; i < n; i++) {
		int e = 0;
		for (int c = 0; c < 3; c++) {
			int d = abs(a[i * 4 + c] - b[i * 4 + c]);
			s += d;
			if (d > e) e = d;
		}
		if (e > 24) big++;
	}
	*mae = s / (3.0 * n);
	*bad = 100.0 * big / n;
}

typedef struct { float yawRate, speed; } Motion;

// Runs `frames` frames of a camera motion at scale s; returns the TAAU result's error vs truth on the last frame, plus the
// plain (no AA, bilinear upscale) error and frame-to-frame flicker of the TAAU output over the last 8 frames (still camera).
static void run(Ctx *ctx, Enc *enc, Taa *taa, const char *name, Motion m, float s, int W, int H, int frames, float sharpen) {
	int aw = (int) lroundf(W * s), ah = (int) lroundf(H * s);
	int allocW = (int) lroundf(W * fminf(1.0f, s + 0.1f)), allocH = (int) lroundf(H * fminf(1.0f, s + 0.1f));
	id<MTLTexture> color = tex(MTLPixelFormatRGBA8Unorm, allocW, allocH, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> depth = tex(MTLPixelFormatDepth32Float, allocW, allocH, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> plain = tex(MTLPixelFormatRGBA8Unorm, allocW, allocH, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> plainDepth = tex(MTLPixelFormatDepth32Float, allocW, allocH, MTLTextureUsageRenderTarget);
	id<MTLTexture> out = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> truth = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> up = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	mc_taa_resize(taa, ctx, 1, 1);
	mc_taa_resize(taa, ctx, W, H);
	simd_float4x4 proj = perspective(70.0f * M_PI / 180.0f, (float) W / H, 0.05f, 512.0f);
	simd_float4x4 prevVP = matrix_identity_float4x4;
	simd_float3 prevCam = 0;
	int phases = (int) fmaxf(8, fminf(32, roundf(8 / (s * s))));
	double flicker = 0;
	uint8_t *last = NULL;
	for (int f = 0; f < frames; f++) {
		float t = f / 120.0f;
		simd_float3 cam = {0.3f, 0.0f, -m.speed * t};
		simd_float4x4 view = rotation(0.4f + m.yawRate * t, 0.35f);
		float jx = halton(f % phases + 1, 2) - 0.5f, jy = halton(f % phases + 1, 3) - 0.5f;
		simd_float4x4 vp = simd_mul(proj, view);
		simd_float4x4 vpJit = simd_mul(translation(2 * jx / aw, 2 * jy / ah, 0), vp);
		Scene sc = {simd_inverse(vpJit), vpJit, simd_make_float4(cam, 0), simd_make_float4(aw, ah, aw, ah)};
		id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
		drawScene(cb, scenePso, color, depth, aw, ah, &sc, nil);
		[cb commit];
		Params p;
		memset(&p, 0, sizeof p);
		p.invCur = simd_inverse(vp);
		p.prevVP = f == 0 ? vp : simd_mul(prevVP, translation(cam.x - prevCam.x, cam.y - prevCam.y, cam.z - prevCam.z));
		p.reproj = simd_mul(p.prevVP, p.invCur);
		p.input = simd_make_float4(aw, ah, 0, 0);
		p.output = simd_make_float4(W, H, 1.0f / W, 1.0f / H);
		p.jitter = simd_make_float4(jx, jy, (float) aw / W, (float) ah / H);
		bool still = m.yawRate == 0 && m.speed == 0;
		p.blend = simd_make_float4(0.08f, still ? 1.75f : 1.25f, 32, f == 0 ? 1 : 0);
		p.misc = simd_make_float4(1, 0, 0, 0);
		p.sharpen = simd_make_float4(sharpen, 0.18f, 0, 0); // Stable's motion floor (TaaConfig.motionAlpha)
		mc_taa_resolve(enc, taa, color, depth, nil, out, &p, sizeof p);
		id<MTLCommandBuffer> c = mc_enc_commit(enc);
		[c waitUntilCompleted];
		if (c.error) { printf("GPU error: %s\n", c.error.description.UTF8String); exit(1); }
		prevVP = vp;
		prevCam = cam;
		if (f >= frames - 9) {
			uint8_t *now = readback(out, ctx->queue);
			if (last) {
				double mae, bad;
				compare(now, last, W * H, &mae, &bad);
				flicker += mae / 8;
			}
			free(last);
			last = now;
		}
		if (f == frames - 1) {
			Scene truthScene = {simd_inverse(vp), vp, simd_make_float4(cam, 0), simd_make_float4(W, H, W, H)};
			Scene plainScene = {simd_inverse(vp), vp, simd_make_float4(cam, 0), simd_make_float4(aw, ah, aw, ah)};
			Scene upScene = {simd_inverse(vp), vp, simd_make_float4(cam, 0), simd_make_float4(W, H, aw, ah)};
			id<MTLCommandBuffer> tb = [ctx->queue commandBuffer];
			drawScene(tb, truthPso, truth, nil, W, H, &truthScene, nil);
			drawScene(tb, scenePso, plain, plainDepth, aw, ah, &plainScene, nil);
			drawScene(tb, upscalePso, up, nil, W, H, &upScene, plain);
			[tb commit];
			[tb waitUntilCompleted];
			uint8_t *a = readback(truth, ctx->queue), *b = readback(up, ctx->queue);
			double maeTaa, badTaa, maePlain, badPlain;
			compare(last, a, W * H, &maeTaa, &badTaa);
			const char *dump = getenv("TAATEST_DUMP");  // dir: raw RGBA dumps (truth, plain, taau) for a look
			if (dump) {
				const uint8_t *imgs[3] = {a, b, last};
				const char *kinds[3] = {"truth", "plain", "taau"};
				for (int k = 0; k < 3; k++) {
					char path[1024];
					snprintf(path, sizeof path, "%s/%s_%.2f_%s_%dx%d.rgba", dump, name, s, kinds[k], W, H);
					FILE *fp = fopen(path, "wb");
					if (fp) { fwrite(imgs[k], 4, (size_t) W * H, fp); fclose(fp); }
				}
			}
			compare(b, a, W * H, &maePlain, &badPlain);
			printf("%-8s scale %.2f (%4dx%-4d -> %dx%d)  plain: err %5.2f, %5.2f%% bad   TAAU: err %5.2f, %5.2f%% bad   flicker %5.2f\n", name, s, aw, ah, W, H,
				maePlain, badPlain, maeTaa, badTaa, flicker);
			free(a);
			free(b);
		}
	}
	free(last);
}

static inline float lumaOf(const uint8_t *p) { return 0.25f * p[0] + 0.5f * p[1] + 0.25f * p[2]; }

// TaaParams.still as ShadeTaa packs it on Stable (TaaConfig.stillSoft, stillAge), stillFrames frames after the camera stopped
static simd_float4 stillOf(int cycle, int phases, int stillFrames) {
	float soft = cycle ? 1 - sqrtf(8.0f / phases) : 0;
	float floor = cycle ? fminf(0.08f, fmaxf(1.0f / phases, 1.0f / (stillFrames + 1.0f))) : 0.08f;
	return simd_make_float4(soft * fminf(1, stillFrames / (float) phases), 1 / 0.08f - 1, floor, 0);
}

// The game's still camera at scale s (blend.w = -1: the resolve's still path), with (cycle 1) or without (0) TaaConfig's
// stillCycle. After a warm-up of six jitter cycles: the output's ripple over two more cycles (each pixel's peak-to-peak luma,
// and the share of pixels moving by more than 8 and 16 levels), its mean frame-to-frame change, its error against the truth.
// Then the scene changes at once (a shadow over one side and a dark patch, 15 % of the picture): the mean error of the changed
// pixels against the new truth, 1 to 48 frames later (what a slower clip costs: ghosting).
static void ripple(Ctx *ctx, Enc *enc, Taa *taa, float s, int W, int H, int cycle) {
	int aw = (int) lroundf(W * s), ah = (int) lroundf(H * s), n = W * H;
	id<MTLTexture> color = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> depth = tex(MTLPixelFormatDepth32Float, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> out = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> truth = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	mc_taa_resize(taa, ctx, 1, 1);
	mc_taa_resize(taa, ctx, W, H);
	int phases = (int) fmaxf(8, fminf(32, roundf(8 / (s * s))));
	int warm = phases * 6 < 96 ? 96 : phases * 6, meas = phases * 2, switchAt = warm + meas, after = 48;
	simd_float3 cam = {0.3f, 0.0f, 0.0f};
	simd_float4x4 vp = simd_mul(perspective(70.0f * M_PI / 180.0f, (float) W / H, 0.05f, 512.0f), rotation(0.4f, 0.35f));
	uint8_t *tr[2]; // the truth before and after the change
	for (int c = 0; c < 2; c++) {
		Scene ts = {simd_inverse(vp), vp, simd_make_float4(cam, c), simd_make_float4(W, H, W, H)};
		id<MTLCommandBuffer> tb = [ctx->queue commandBuffer];
		drawScene(tb, truthPso, truth, nil, W, H, &ts, nil);
		[tb commit];
		[tb waitUntilCompleted];
		tr[c] = readback(truth, ctx->queue);
	}
	uint8_t *mask = malloc(n); // the pixels the change touches, and by how much on average
	long maskN = 0;
	double step = 0;
	for (int i = 0; i < n; i++) {
		int e = 0, sum = 0;
		for (int c = 0; c < 3; c++) {
			int d = abs(tr[0][i * 4 + c] - tr[1][i * 4 + c]);
			sum += d;
			if (d > e) e = d;
		}
		maskN += mask[i] = e > 8;
		if (mask[i]) step += sum / 3.0;
	}
	step /= maskN ? maskN : 1;
	float *mn = malloc(sizeof(float) * n), *mx = malloc(sizeof(float) * n);
	for (int i = 0; i < n; i++) { mn[i] = 1e9f; mx[i] = -1e9f; }
	double flicker = 0, err = 0, bad, resid[48];
	uint8_t *last = NULL;
	for (int f = 0; f < switchAt + after; f++) {
		int changed = f >= switchAt;
		float jx = halton(f % phases + 1, 2) - 0.5f, jy = halton(f % phases + 1, 3) - 0.5f;
		simd_float4x4 vpJit = simd_mul(translation(2 * jx / aw, 2 * jy / ah, 0), vp);
		Scene sc = {simd_inverse(vpJit), vpJit, simd_make_float4(cam, changed), simd_make_float4(aw, ah, aw, ah)};
		id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
		drawScene(cb, scenePso, color, depth, aw, ah, &sc, nil);
		[cb commit];
		Params p;
		memset(&p, 0, sizeof p);
		p.invCur = simd_inverse(vp);
		p.prevVP = vp;
		p.reproj = simd_mul(p.prevVP, p.invCur);
		p.input = simd_make_float4(aw, ah, 0, 0);
		p.output = simd_make_float4(W, H, 1.0f / W, 1.0f / H);
		p.jitter = simd_make_float4(jx, jy, (float) aw / W, (float) ah / H);
		// Stable's weights; the still cycle's in still
		p.blend = simd_make_float4(0.08f, 1.75f, 32, f == 0 ? 1 : -1);
		p.misc = simd_make_float4(1, 3, 0, 0);
		p.sharpen = simd_make_float4(0, 0.18f, 0, 1);
		p.still = stillOf(cycle, phases, f);
		p.edge = simd_make_float4(getenv("TAAEDGE") ? (float) atof(getenv("TAAEDGE")) : 1.0f, getenv("TAABREAK") ? (float) atof(getenv("TAABREAK")) : 2.0f, getenv("TAALOCK") ? (float) atof(getenv("TAALOCK")) : 1.0f, getenv("TAALOCKPX") ? (float) atof(getenv("TAALOCKPX")) : 1.0f); // TaaConfig.edgeSoft, edgeBreak, lock, lockPx (#137): the shipping defaults
		p.calm = simd_make_float4(0, 0, 0, 0); // TaaConfig.calmPx / layerKeep: off (the resolve as before)
		mc_taa_resolve(enc, taa, color, depth, nil, out, &p, sizeof p);
		id<MTLCommandBuffer> c = mc_enc_commit(enc);
		[c waitUntilCompleted];
		if (c.error) { printf("GPU error: %s\n", c.error.description.UTF8String); exit(1); }
		if (f < warm) continue;
		uint8_t *now = readback(out, ctx->queue);
		if (!changed) {
			for (int i = 0; i < n; i++) {
				float l = lumaOf(now + i * 4);
				mn[i] = fminf(mn[i], l);
				mx[i] = fmaxf(mx[i], l);
			}
			if (last) { double mae; compare(now, last, n, &mae, &bad); flicker += mae / (meas - 1); }
			if (f == switchAt - 1) compare(now, tr[0], n, &err, &bad);
			free(last);
			last = now;
		} else {
			double r = 0;
			for (int i = 0; i < n; i++) if (mask[i]) for (int ch = 0; ch < 3; ch++) r += abs(now[i * 4 + ch] - tr[1][i * 4 + ch]);
			resid[f - switchAt] = r / (3.0 * (maskN ? maskN : 1));
			free(now);
		}
	}
	double p2p = 0;
	long over8 = 0, over16 = 0;
	for (int i = 0; i < n; i++) {
		float d = mx[i] - mn[i];
		p2p += d;
		over8 += d > 8;
		over16 += d > 16;
	}
	printf("ripple  scale %.2f (%2d phases) still cycle %s  peak-to-peak %4.2f, over 8: %4.2f%%, over 16: %4.2f%%  flicker %5.3f  err %4.2f  |  "
		"after a change of %4.1f, frames +1 %4.1f  +2 %4.1f  +4 %4.1f  +8 %4.1f  +16 %4.1f  +48 %4.1f\n", s, phases, cycle ? "on " : "off", p2p / n,
		100.0 * over8 / n, 100.0 * over16 / n, flicker, err, step, resid[0], resid[1], resid[3], resid[7], resid[15], resid[47]);
	free(mn); free(mx); free(mask); free(last); free(tr[0]); free(tr[1]);
}

// The same still camera, and a ball that crosses the picture in front of the ground (about 7 output pixels a frame): the mean
// error against the truth on the ground it uncovered 1, 2, 4 and 8 frames ago (a trail behind what moves), without / with the
// still cycle. The ball has no entry in TaaMovers: only the ground behind it is judged.
static void trail(Ctx *ctx, Enc *enc, Taa *taa, float s, int W, int H, int cycle) {
	int aw = (int) lroundf(W * s), ah = (int) lroundf(H * s), n = W * H;
	id<MTLTexture> color = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> depth = tex(MTLPixelFormatDepth32Float, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> out = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	id<MTLTexture> truth = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
	mc_taa_resize(taa, ctx, 1, 1);
	mc_taa_resize(taa, ctx, W, H);
	int phases = (int) fmaxf(8, fminf(32, roundf(8 / (s * s))));
	int warm = phases * 6 < 96 ? 96 : phases * 6, cross = 56;
	enum { KEEP = 9 };
	static const int ages[4] = {1, 2, 4, 8};
	simd_float3 cam = {0.3f, 0.0f, 0.0f};
	simd_float4x4 vp = simd_mul(perspective(70.0f * M_PI / 180.0f, (float) W / H, 0.05f, 512.0f), rotation(0.4f, 0.35f));
	simd_float4x4 inv = simd_inverse(vp);
	// the ball's path: across the middle of the picture, 0.6 of the way to the ground
	simd_float4 a4 = simd_mul(inv, simd_make_float4(0, 0, 1, 1)), b4 = simd_mul(inv, simd_make_float4(0, 0, 0, 1));
	simd_float3 o = simd_make_float3(a4.x, a4.y, a4.z) / a4.w, d = simd_normalize(simd_make_float3(b4.x, b4.y, b4.z) / b4.w - o);
	simd_float3 right = simd_normalize(simd_cross(d, simd_make_float3(0, 1, 0)));
	simd_float3 mid = o + d * (0.6f * (-2.0f - o.y) / d.y);
	Scene ts = {inv, vp, simd_make_float4(cam, 0), simd_make_float4(W, H, W, H)};
	id<MTLCommandBuffer> tb = [ctx->queue commandBuffer];
	drawScene(tb, truthPso, truth, nil, W, H, &ts, nil);
	[tb commit];
	[tb waitUntilCompleted];
	uint8_t *tr = readback(truth, ctx->queue), *masks[KEEP] = {0};
	double err[4] = {0}, steady = 0, bad;
	long count[4] = {0};
	for (int f = 0; f < warm + cross; f++) {
		int j = f - warm; // the crossing's frame
		simd_float4 mover = j < 0 ? simd_make_float4(0, 0, 0, 0) : simd_make_float4(mid + right * (-1.75f + 0.0625f * j), 0.5f);
		float jx = halton(f % phases + 1, 2) - 0.5f, jy = halton(f % phases + 1, 3) - 0.5f;
		simd_float4x4 vpJit = simd_mul(translation(2 * jx / aw, 2 * jy / ah, 0), vp);
		Scene sc = {simd_inverse(vpJit), vpJit, simd_make_float4(cam, 0), simd_make_float4(aw, ah, aw, ah), mover};
		id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
		drawScene(cb, scenePso, color, depth, aw, ah, &sc, nil);
		[cb commit];
		Params p;
		memset(&p, 0, sizeof p);
		p.invCur = inv;
		p.prevVP = vp;
		p.reproj = simd_mul(p.prevVP, p.invCur);
		p.input = simd_make_float4(aw, ah, 0, 0);
		p.output = simd_make_float4(W, H, 1.0f / W, 1.0f / H);
		p.jitter = simd_make_float4(jx, jy, (float) aw / W, (float) ah / H);
		p.blend = simd_make_float4(0.08f, 1.75f, 32, f == 0 ? 1 : -1);
		p.misc = simd_make_float4(1, 3, 0, 0);
		p.sharpen = simd_make_float4(0, 0.18f, 0, 1);
		p.still = stillOf(cycle, phases, f);
		p.edge = simd_make_float4(getenv("TAAEDGE") ? (float) atof(getenv("TAAEDGE")) : 1.0f, getenv("TAABREAK") ? (float) atof(getenv("TAABREAK")) : 2.0f, getenv("TAALOCK") ? (float) atof(getenv("TAALOCK")) : 1.0f, getenv("TAALOCKPX") ? (float) atof(getenv("TAALOCKPX")) : 1.0f); // TaaConfig.edgeSoft, edgeBreak, lock, lockPx (#137): the shipping defaults
		p.calm = simd_make_float4(0, 0, 0, 0); // TaaConfig.calmPx / layerKeep: off (the resolve as before)
		mc_taa_resolve(enc, taa, color, depth, nil, out, &p, sizeof p);
		id<MTLCommandBuffer> c = mc_enc_commit(enc);
		[c waitUntilCompleted];
		if (c.error) { printf("GPU error: %s\n", c.error.description.UTF8String); exit(1); }
		if (j < -1) continue;
		uint8_t *now = readback(out, ctx->queue);
		if (j == -1) {
			compare(now, tr, n, &steady, &bad);
			free(now);
			continue;
		}
		// where the ball is this frame: where the truth with it differs from the truth without
		Scene tm = {inv, vp, simd_make_float4(cam, 0), simd_make_float4(W, H, W, H), mover};
		id<MTLCommandBuffer> mb = [ctx->queue commandBuffer];
		drawScene(mb, truthPso, truth, nil, W, H, &tm, nil);
		[mb commit];
		[mb waitUntilCompleted];
		uint8_t *with = readback(truth, ctx->queue), *mask = malloc(n);
		for (int i = 0; i < n; i++) {
			int e = 0;
			for (int ch = 0; ch < 3; ch++) e = fmax(e, abs(with[i * 4 + ch] - tr[i * 4 + ch]));
			mask[i] = e > 8;
		}
		free(with);
		free(masks[KEEP - 1]);
		memmove(masks + 1, masks, sizeof(masks[0]) * (KEEP - 1));
		masks[0] = mask; // masks[k]: k frames ago
		for (int a = 0; a < 4; a++) {
			int k = ages[a];
			if (j < k) continue;
			for (int i = 0; i < n; i++) {
				if (!masks[k][i] || masks[k - 1][i]) continue; // uncovered k frames ago
				for (int ch = 0; ch < 3; ch++) err[a] += abs(now[i * 4 + ch] - tr[i * 4 + ch]);
				count[a]++;
			}
		}
		free(now);
	}
	printf("trail   scale %.2f (%2d phases) still cycle %s  error on the ground the ball uncovered, frames +1 %4.1f  +2 %4.1f  +4 %4.1f  +8 %4.1f"
		"  (settled, no ball: %4.2f)\n", s, phases, cycle ? "on " : "off", err[0] / (3.0 * fmax(count[0], 1)), err[1] / (3.0 * fmax(count[1], 1)),
		err[2] / (3.0 * fmax(count[2], 1)), err[3] / (3.0 * fmax(count[3], 1)), steady);
	for (int k = 0; k < KEEP; k++) free(masks[k]);
	free(tr);
}

// (mobghost) A mob knocked back on a still camera (seen in game 2026-12-20: a creeper's head stayed for a second where it had
// been, against Distant Horizons' far land). A ball stands still for six jitter cycles (no TaaMovers entry: a still mob is no
// mover), then is thrown up and back for 8 frames (one TaaMovers box with its delta), then stands still again. The mean error
// against the truth on the pixels the ball covered before the throw and no longer covers, 1 to 32 frames after it started.
// bg 0: the plain sky behind the ball, 1: DH land (TAA_DH_SKY), 2: the ground.
static void mobghost(Ctx *ctx, Enc *enc, Taa *taa, float s, int W, int H, int bg) {
	int aw = (int) lroundf(W * s), ah = (int) lroundf(H * s), n = W * H;
	MTLTextureUsage u = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	id<MTLTexture> color = tex(MTLPixelFormatRGBA16Float, W, H, u), depth = tex(MTLPixelFormatDepth32Float, W, H, u);
	id<MTLTexture> out = tex(MTLPixelFormatRGBA8Unorm, W, H, u), truth = tex(MTLPixelFormatRGBA8Unorm, W, H, u);
	mc_taa_resize(taa, ctx, 1, 1);
	mc_taa_resize(taa, ctx, W, H);
	int phases = (int) fmaxf(8, fminf(32, roundf(8 / (s * s))));
	int warm = phases * 6 < 96 ? 96 : phases * 6, throwN = 8, after = 40;
	simd_float3 cam = {0.3f, 0.0f, 0.0f};
	simd_float4x4 vp = simd_mul(perspective(70.0f * M_PI / 180.0f, (float) W / H, 0.05f, 512.0f), rotation(0.4f, bg == 2 ? 0.35f : -0.05f));
	simd_float4x4 inv = simd_inverse(vp);
	// the ball 4 blocks out along the ray through the picture's centre (bg 0/1: above the horizon; bg 2: on the ground side)
	simd_float4 a4 = simd_mul(inv, simd_make_float4(0, bg == 2 ? 0 : 0.25f, 1, 1)), b4 = simd_mul(inv, simd_make_float4(0, bg == 2 ? 0 : 0.25f, 0, 1));
	simd_float3 o = simd_make_float3(a4.x, a4.y, a4.z) / a4.w, d = simd_normalize(simd_make_float3(b4.x, b4.y, b4.z) / b4.w - o);
	simd_float3 c0 = o + d * 4.0f, step = d * 0.12f + simd_make_float3(0, 0.10f, 0); // knocked up and away, about 9 blocks/s
	float r = 0.45f;
	float camW = bg == 1 ? 2 : 0;
	uint8_t *mask0 = NULL, *old0 = NULL;
	double err[6] = {0}, steady = 0, ghost[6] = {0};
	long count[6] = {0};
	static const int at[6] = {1, 2, 4, 8, 16, 32};
	for (int f = 0; f < warm + throwN + after; f++) {
		int j = f - warm; // frames since the throw started
		simd_float3 c = c0 + step * (float) (j < 0 ? 0 : j < throwN ? j : throwN), cPrev = c0 + step * (float) (j - 1 < 0 ? 0 : j - 1 < throwN ? j - 1 : throwN);
		simd_float4 ball = simd_make_float4(c, r);
		struct { simd_uint4 count; simd_float4 box[3]; } mv = {{0}};
		bool moving = j >= 0 && j < throwN;
		if (moving) {
			mv.count.x = 1;
			mv.box[0] = simd_make_float4(c - (r + 0.1f), 0);
			mv.box[1] = simd_make_float4(c + (r + 0.1f), 0);
			mv.box[2] = simd_make_float4(c - cPrev, 0);
		}
		mc_taa_movers(taa, &mv, sizeof mv);
		float jx = halton(f % phases + 1, 2) - 0.5f, jy = halton(f % phases + 1, 3) - 0.5f;
		simd_float4x4 vpJit = simd_mul(translation(2 * jx / aw, 2 * jy / ah, 0), vp);
		Scene sc = {simd_inverse(vpJit), vpJit, simd_make_float4(cam, camW), simd_make_float4(aw, ah, aw, ah), ball};
		id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
		drawScene(cb, scenePso, color, depth, aw, ah, &sc, nil);
		[cb commit];
		Params p;
		memset(&p, 0, sizeof p);
		p.invCur = inv;
		p.prevVP = vp;
		p.reproj = simd_mul(p.prevVP, p.invCur);
		p.input = simd_make_float4(aw, ah, 0, 5);
		p.output = simd_make_float4(W, H, 1.0f / W, 1.0f / H);
		p.jitter = simd_make_float4(jx, jy, (float) aw / W, (float) ah / H);
		p.blend = simd_make_float4(0.08f, 1.75f, 32, f == 0 ? 1 : moving ? -2 : -1); // still camera; -2: movers this frame
		p.misc = simd_make_float4(1, 3, 0, 0);
		p.sharpen = simd_make_float4(0, 0.18f, 0, 1);
		p.still = stillOf(1, phases, f);
		p.still.w = 1; // mcopt.shade.dh.taaStability (lodHold)
		p.edge = simd_make_float4(1, 2, 1, 1); // TaaConfig.edgeSoft, edgeBreak, lock, lockPx: the shipping defaults
		p.calm = simd_make_float4(1, .5, .5, 7 | (5<<10) | (6<<16) | (1<<22));
		mc_taa_resolve(enc, taa, color, depth, nil, out, &p, sizeof p);
		id<MTLCommandBuffer> e = mc_enc_commit(enc);
		[e waitUntilCompleted];
		if (e.error) { printf("GPU error: %s\n", e.error.description.UTF8String); exit(1); }
		if (j < -1) continue;
		// the truth with the ball where it is now; its mask: where the truth with the ball differs from the truth without
		Scene tb = {inv, vp, simd_make_float4(cam, camW), simd_make_float4(W, H, W, H), ball}, tn = tb;
		tn.mover = simd_make_float4(0, 0, 0, 0);
		id<MTLCommandBuffer> mb = [ctx->queue commandBuffer];
		drawScene(mb, truthPso, truth, nil, W, H, &tn, nil);
		[mb commit];
		uint8_t *without = readback(truth, ctx->queue);
		mb = [ctx->queue commandBuffer];
		drawScene(mb, truthPso, truth, nil, W, H, &tb, nil);
		[mb commit];
		uint8_t *with = readback(truth, ctx->queue), *now = readback(out, ctx->queue), *mask = malloc(n);
		for (int i = 0; i < n; i++) {
			int e2 = 0;
			for (int ch = 0; ch < 3; ch++) e2 = fmax(e2, abs(with[i * 4 + ch] - without[i * 4 + ch]));
			mask[i] = e2 > 8;
		}
		if (j == -1) { // settled, before the throw: the error over the ball's pixels
			double sum = 0; long cn = 0;
			for (int i = 0; i < n; i++) if (mask[i]) { for (int ch = 0; ch < 3; ch++) sum += abs(now[i * 4 + ch] - with[i * 4 + ch]); cn++; }
			steady = sum / (3.0 * fmax(cn, 1));
			mask0 = mask;
			old0 = with; with = NULL; // the truth with the mob where it stood
		} else {
			for (int a = 0; a < 6; a++) {
				if (j + 1 != at[a]) continue;
				for (int i = 0; i < n; i++) {
					if (!mask0[i] || mask[i]) continue; // where the ball stood and no longer is
					int dn = 0, dg = 0;
					for (int ch = 0; ch < 3; ch++) {
						err[a] += abs(now[i * 4 + ch] - with[i * 4 + ch]);
						dn += abs(now[i * 4 + ch] - with[i * 4 + ch]);
						dg += abs(now[i * 4 + ch] - old0[i * 4 + ch]);
					}
					ghost[a] += dg < dn; // nearer the mob than what is there now: a ghost
					count[a]++;
				}
			}
			free(mask);
		}
		free(without); free(with); free(now);
	}
	static const char *bgName[3] = {"sky   ", "DH    ", "ground"};
	printf("mobghost %s scale %.2f  error where the mob stood, frames +1 %5.1f  +2 %5.1f  +4 %5.1f  +8 %5.1f  +16 %5.1f  +32 %5.1f  (on the mob, settled: %4.2f)\n",
		bgName[bg], s, err[0] / (3.0 * fmax(count[0], 1)), err[1] / (3.0 * fmax(count[1], 1)), err[2] / (3.0 * fmax(count[2], 1)),
		err[3] / (3.0 * fmax(count[3], 1)), err[4] / (3.0 * fmax(count[4], 1)), err[5] / (3.0 * fmax(count[5], 1)), steady);
	printf("         %s             nearer the mob than the truth: +2 %4.0f%%  +4 %4.0f%%  +8 %4.0f%%  +16 %4.0f%%  +32 %4.0f%%\n", bgName[bg],
		100 * ghost[1] / fmax(count[1], 1), 100 * ghost[2] / fmax(count[2], 1), 100 * ghost[3] / fmax(count[3], 1), 100 * ghost[4] / fmax(count[4], 1),
		100 * ghost[5] / fmax(count[5], 1));
	mc_taa_movers(taa, NULL, 0);
	free(mask0); free(old0);
}

// Same-depth particle on a mature two-layer pixel (#137). Seed the same red history each time so the
// second resolve can only reject it by finding the previous mask, across a change of scale and jitter.
static bool checkParticles(Ctx *ctx, Enc *enc, Taa *t, MTLPixelFormat format, bool still) {
	enum { n = 16 };
	mc_taa_resize(t, ctx, n, n);
	MTLTextureUsage usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	id<MTLTexture> color = tex(format, n, n, usage), depth = tex(MTLPixelFormatDepth32Float, n, n, usage);
	MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:n height:n mipmapped:NO];
	desc.storageMode = MTLStorageModeShared;
	desc.usage = MTLTextureUsageShaderRead;
	id<MTLTexture> mask[2] = {[dev newTextureWithDescriptor:desc], [dev newTextureWithDescriptor:desc]};
	id<MTLBuffer> pixels = [dev newBufferWithLength:n * n * sizeof(simd_half4) options:MTLResourceStorageModeShared];
	Params p = {0};
	p.invCur = p.prevVP = p.reproj = matrix_identity_float4x4;
	p.output = simd_make_float4(n, n, 1.f/n, 1.f/n);
	p.blend = simd_make_float4(.08, 1.75, 32, still ? -1 : 0);
	p.still = simd_make_float4(.25, 11.5, .08, 0);
	p.edge = simd_make_float4(1, 0, 1, 1);
	p.calm = simd_make_float4(0, 0, 0, 0); // TaaConfig.calmPx / layerKeep: off (the resolve as before)
	bool ok = true;
	for (int f = 0; f < 4; f++) {
		int size = f == 0 ? n : 12;
		float jitter = f == 0 ? .25f : -.25f;
		p.input = simd_make_float4(size, size, 0, 0);
		p.jitter = simd_make_float4(jitter, jitter, (float)size/n, (float)size/n);
		p.misc = simd_make_float4(1, 3, f == 3 ? 0 : .85, 0);
		uint8_t a[n*n] = {0};
		if (f == 0) a[9*n+9] = 255;
		[mask[f&1] replaceRegion:MTLRegionMake2D(0,0,n,n) mipmapLevel:0 withBytes:a bytesPerRow:n];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = color;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0,1,0,1);
		rp.colorAttachments[1].texture = mc_taa_history(t);
		rp.colorAttachments[1].clearColor = MTLClearColorMake(1,0,0,32);
		rp.colorAttachments[2].texture = mc_taa_history_depth(t);
		rp.colorAttachments[2].clearColor = MTLClearColorMake(1,.5,1,65000);
		for (int i = 0; i < 3; i++) {
			rp.colorAttachments[i].loadAction = MTLLoadActionClear;
			rp.colorAttachments[i].storeAction = MTLStoreActionStore;
		}
		rp.depthAttachment.texture = depth;
		rp.depthAttachment.loadAction = MTLLoadActionClear;
		rp.depthAttachment.clearDepth = .5;
		rp.depthAttachment.storeAction = MTLStoreActionStore;
		[[mc_frame_cmd(enc) renderCommandEncoderWithDescriptor:rp] endEncoding];
		mc_taa_resolve(enc, t, color, depth, f == 3 ? nil : mask[f&1], nil, &p, sizeof p);
		id<MTLBlitCommandEncoder> bl = [mc_frame_cmd(enc) blitCommandEncoder];
		[bl copyFromTexture:mc_taa_history(t) sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(n,n,1)
			toBuffer:pixels destinationOffset:0 destinationBytesPerRow:n*sizeof(simd_half4) destinationBytesPerImage:pixels.length];
		[bl endEncoding];
		id<MTLCommandBuffer> cb = mc_enc_commit(enc);
		[cb waitUntilCompleted];
		// Four output pixels apart: identical subpixel phase at both scales.
		simd_half4 *data = pixels.contents, center = data[8*n+8], other = data[4*n+4];
		ok &= !cb.error && other.x > .8 && other.w == 32;
		ok &= f < 2 ? center.x < .01 && center.y > .98 && center.w == 11.5 : center.x == other.x && center.w == other.w;
	}
	printf("%s   particle mask, format %lu, %s: current, previous, empty, off\n", ok ? "OK" : "FAIL", (unsigned long)format, still ? "still" : "lock");
	[pixels release]; [mask[0] release]; [mask[1] release]; [color release]; [depth release];
	return ok;
}

// Read back after timing. Include age and the signed coverage in the two RGBA16Float histories.
static uint64_t historyHash(Ctx *ctx, id<MTLTexture> t) {
	NSUInteger row = t.width * sizeof(simd_half4);
	id<MTLBuffer> data = [dev newBufferWithLength:row * t.height options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
	id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
	[bl copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(t.width,t.height,1)
		toBuffer:data destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:data.length];
	[bl endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.error) { fprintf(stderr, "%s\n", cb.error.description.UTF8String); exit(1); }
	const uint64_t *words = data.contents;
	uint64_t hash = 14695981039346656037ULL;
	for (NSUInteger i = 0; i < t.width * t.height; i++) hash = (hash ^ words[i]) * 1099511628211ULL;
	[data release];
	return hash;
}

int main(int argc, const char **argv) {
	@autoreleasepool {
		if (argc < 3) {
			fprintf(stderr, "usage: taatest <taa.metal> correct | perf W H S\n");
			return 2;
		}
		char name[256], err[4096];
		Ctx *ctx = mc_create(name, sizeof name, err, sizeof err);
		if (!ctx) { printf("mc_create: %s\n", err); return 1; }
		dev = ctx->device;
		Enc *enc = mc_enc_new(ctx);
		NSString *src = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:argv[1]] encoding:NSUTF8StringEncoding error:nil];
		bool cost = argc == 7 && !strcmp(argv[2], "perf"), ghostMode = !strcmp(argv[2], "mobghost");
		bool features = cost && strcmp(argv[6], "off");
		if (cost || ghostMode) src = [@"#define TAA_LINEAR_HISTORY\n#define TAA_DH_SKY 250.0\n" stringByAppendingString:src];
		Taa *taa = mc_taa_new(ctx, src.UTF8String, (getenv("TAALOSSY") ? 2 : 0) | (getenv("TAAHDR") ? 1 : 0), err, sizeof err); // TAAHDR: the M2 (TAA_HDR) variant
		if (!taa) { printf("FAIL compile taa.metal: %s\n", err); return 1; }
		NSError *e = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:sceneSource options:nil error:&e];
		if (!lib) { printf("scene: %s\n", e.description.UTF8String); return 1; }
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"scene_vs"];
		pd.fragmentFunction = [lib newFunctionWithName:@"scene_fs"];
		MTLPixelFormat sceneFormat = cost || ghostMode ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
		pd.colorAttachments[0].pixelFormat = sceneFormat;
		pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
		scenePso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		pd.depthAttachmentPixelFormat = MTLPixelFormatInvalid;
		if (ghostMode) pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm; // its truth is read back as 8-bit
		pd.fragmentFunction = [lib newFunctionWithName:@"truth_fs"];
		truthPso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		pd.fragmentFunction = [lib newFunctionWithName:@"upscale_fs"];
		upscalePso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!scenePso || !truthPso || !upscalePso) { printf("scene pso: %s\n", e.description.UTF8String); return 1; }
		MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
		dd.depthCompareFunction = MTLCompareFunctionAlways;
		dd.depthWriteEnabled = YES;
		depthAlways = [dev newDepthStencilStateWithDescriptor:dd];
		printf("OK   taa.metal compiled, pipelines built on %s\n", name);

		if (strcmp(argv[2], "compile") == 0) { // validate.sh: both TAA_HDR variants, a resolve into each destination format
			for (int v = 0; v < 4; v++) { // TAA_HDR 0/1, each also with the debug view (flags bit 2)
				int hdr = v & 1, dbg = v >> 1;
				Taa *t = mc_taa_new(ctx, src.UTF8String, hdr | (dbg ? 4 : 0), err, sizeof err);
				if (!t) { printf("FAIL compile taa.metal (hdr %d): %s\n", hdr, err); return 1; }
				mc_taa_resize(t, ctx, 64, 64);
				id<MTLTexture> c = tex(MTLPixelFormatRGBA8Unorm, 48, 48, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
				id<MTLTexture> d = tex(MTLPixelFormatDepth32Float, 48, 48, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
				MTLPixelFormat formats[2] = {MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA16Float};
				for (int k = 0; k < 2; k++) {
					id<MTLTexture> o = tex(formats[k], 64, 64, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
					Params p = {matrix_identity_float4x4, matrix_identity_float4x4, {0}, simd_make_float4(48, 48, 0, 0),
						simd_make_float4(64, 64, 1 / 64.0f, 1 / 64.0f), simd_make_float4(0, 0, 0.75f, 0.75f), simd_make_float4(0.1f, 1, 32, 1),
						simd_make_float4(1, 0, 0, 0), simd_make_float4(0.3f, 0, 0, 0)};
					mc_taa_resolve(enc, t, c, d, nil, o, &p, sizeof p);
					id<MTLCommandBuffer> cb = mc_enc_commit(enc);
					[cb waitUntilCompleted];
					if (cb.error) { printf("FAIL taa resolve (hdr %d, format %lu): %s\n", hdr, (unsigned long) formats[k], cb.error.description.UTF8String); return 1; }
				}
				printf("OK   taa.metal: TAAU %s (TAA_HDR %d) to RGBA8Unorm and RGBA16Float\n", dbg ? "debug resolve" : "resolve + output", hdr);
				if (hdr && !dbg && (!checkParticles(ctx, enc, t, MTLPixelFormatRG11B10Float, true)
					|| !checkParticles(ctx, enc, t, MTLPixelFormatRGBA16Float, false))) return 1;
				mc_taa_free(t);
			}
			return 0;
		}
		if (strcmp(argv[2], "perf") == 0) {
			int W = argc > 3 ? atoi(argv[3]) : 3024, H = argc > 4 ? atoi(argv[4]) : 1964;
			float s = argc > 5 ? atof(argv[5]) : 0.67f;
			int aw = (int) lroundf(W * s), ah = (int) lroundf(H * s);
			id<MTLTexture> color = tex(sceneFormat, aw, ah, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
			id<MTLTexture> depth = tex(MTLPixelFormatDepth32Float, aw, ah, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
			id<MTLTexture> out = tex(MTLPixelFormatRGBA8Unorm, W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
			mc_taa_resize(taa, ctx, W, H);
			simd_float4x4 proj = perspective(70.0f * M_PI / 180.0f, (float) W / H, 0.05f, 512.0f);
			// Only the TAAU passes run in the timed loop, over two pre-rendered inputs (different jitter, so successive frames
			// differ: identical re-renders are short-circuited by the hardware, apple-gpu.md), with the queue kept full like the
			// game; the cost per frame is the GPU span of the loop divided by its frames.
			id<MTLTexture> color2 = tex(sceneFormat, aw, ah, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
			id<MTLTexture> depth2 = tex(MTLPixelFormatDepth32Float, aw, ah, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
			simd_float4x4 vp = simd_mul(proj, rotation(0.4f, 0.35f));
			id<MTLTexture> mask[2] = {};
			for (int k = 0; k < 2; k++) {
				float jx = halton(k + 1, 2) - 0.5f, jy = halton(k + 1, 3) - 0.5f;
				simd_float4x4 vpJit = simd_mul(translation(2 * jx / aw, 2 * jy / ah, 0), vp);
				Scene sc = {simd_inverse(vpJit), vpJit, simd_make_float4(0, 0, 0, 0), simd_make_float4(aw, ah, aw, ah)};
				if (cost && !strcmp(argv[6], "plants")) sc.camera.w = -1;
				id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
				if (features) {
					mask[k] = tex(MTLPixelFormatR8Unorm, aw, ah, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
					MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
					rp.colorAttachments[0].texture = mask[k];
					rp.colorAttachments[0].loadAction = MTLLoadActionClear;
					rp.colorAttachments[0].storeAction = MTLStoreActionStore;
					[[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
				}
				drawScene(cb, scenePso, k ? color2 : color, k ? depth2 : depth, aw, ah, &sc, nil);
				[cb commit];
				[cb waitUntilCompleted];
			}
			int frames = 400, from = 80;
			int stillMode = getenv("TAASTILL") ? atoi(getenv("TAASTILL")) : 0; // 1: the still camera's path, 2: with the still cycle
			int phases = (int) fmaxf(8, fminf(32, roundf(8 / (s * s))));
			NSMutableArray<id<MTLCommandBuffer>> *cbs = [NSMutableArray array];
			for (int f = 0; f < frames; f++) {
				float jx = halton(f % 2 + 1, 2) - 0.5f, jy = halton(f % 2 + 1, 3) - 0.5f;
				Params p = {simd_inverse(vp), vp, {0},
					simd_make_float4(aw, ah, 0, 0), simd_make_float4(W, H, 1.0f / W, 1.0f / H), simd_make_float4(jx, jy, (float) aw / W, (float) ah / H),
					simd_make_float4(0.08f, stillMode ? 1.75f : 1.25f, 32, f == 0 ? 1 : stillMode ? -1 : 0),
					simd_make_float4(1, 0, 0, 0), simd_make_float4(getenv("NOSHARP") ? 0.0f : 0.3f, 0, 0, 0)};
				p.reproj = simd_mul(p.prevVP, p.invCur);
				p.still = stillOf(stillMode == 2, phases, f);
				if (cost) {
					p.leafCam.w = 1.02f;
					p.input.w = 5;
					p.misc.y = 3;
					p.sharpen.y = .18f;
					p.sharpen.w = 1;
				}
				if (features) {
					p.misc.z = 1.85f;
					p.ground = simd_make_float4(stillMode ? 1 : 0, 1, 2, 0);
					p.edge = simd_make_float4(1, 2, 1, 1);
					p.calm = simd_make_float4(stillMode ? 1 : 0, .5, .5, 7 | (5<<10) | (6<<16) | (1<<22));
				}
				mc_taa_resolve(enc, taa, f % 2 ? color2 : color, f % 2 ? depth2 : depth, mask[f%2], getenv("NOOUT") ? nil : out, &p, sizeof p);
				[cbs addObject:mc_enc_commit(enc)];
				if (cbs.count > 3) [cbs[cbs.count - 4] waitUntilCompleted];
			}
			[cbs.lastObject waitUntilCompleted];
			if (cost) {
				for (id<MTLCommandBuffer> cb in cbs) if (cb.error) { fprintf(stderr, "%s\n", cb.error.description.UTF8String); return 1; }
				printf("history: %016llx depth: %016llx\n", historyHash(ctx, mc_taa_history(taa)), historyHash(ctx, mc_taa_history_depth(taa)));
			}
			int n = frames - from;
			double total = cbs.lastObject.GPUEndTime - cbs[from].GPUStartTime;
			printf("perf: %dx%d -> %dx%d (scale %.2f%s): TAAU resolve%s %.3f ms GPU (GPU span / %d frames, queue kept full)\n", aw, ah, W, H, s,
				stillMode == 2 ? ", still camera, still cycle" : stillMode ? ", still camera" : "", getenv("NOOUT") ? "" : " + output", total / n * 1e3, n);
			return 0;
		}

		if (ghostMode) {
			float s = argc > 3 ? atof(argv[3]) : 0.8f;
			for (int bg = 0; bg < 3; bg++) mobghost(ctx, enc, taa, s, 960, 600, bg);
			return 0;
		}
		if (strcmp(argv[2], "ripple") == 0) { // the still camera's ripple and its ghosting, without and with the still cycle
			static const char *defaults[] = {"1.0", "0.8", "0.67", "0.55"};
			for (int i = 0; i < (argc > 3 ? argc - 3 : 4); i++) {
				float s = (float) atof(argc > 3 ? argv[i + 3] : defaults[i]);
				ripple(ctx, enc, taa, s, 960, 600, 0);
				ripple(ctx, enc, taa, s, 960, 600, 1);
				trail(ctx, enc, taa, s, 960, 600, 0);
				trail(ctx, enc, taa, s, 960, 600, 1);
			}
			return 0;
		}

		int W = 960, H = 600;
		// creep: a slow turn, ~0.3 px/frame: sub-pixel motion is where repeated history resampling blurs most
		Motion still = {0, 0}, turn = {0.35f, 0}, move = {0, 4.0f}, creep = {0.05f, 0};
		float scales[] = {1.0f, 0.8f, 0.67f};
		for (int i = 0; i < 3; i++) {
			run(ctx, enc, taa, "still", still, scales[i], W, H, 48, 0);
			run(ctx, enc, taa, "turning", turn, scales[i], W, H, 48, 0);
			run(ctx, enc, taa, "moving", move, scales[i], W, H, 48, 0);
			run(ctx, enc, taa, "creep", creep, scales[i], W, H, 48, 0);
		}
		run(ctx, enc, taa, "sharp", still, 0.67f, W, H, 48, 0.4f);
		return 0;
	}
}
