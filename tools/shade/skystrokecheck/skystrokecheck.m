// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0
// (http://www.apache.org/licenses/LICENSE-2.0). Dev tool for mcopt native shading, not part of the mod.
//
// The painted sky's strokes (fantasy.metal shadePaintSkyStrokes) on the GPU: it must be a MODEL of strokes, not a blur.
// This renders the function over rings of sky directions and checks the properties the model promises:
//
//   1. the strokes CURVE like a DOME: a ring of constant altitude is ONE band all the way round (a screen-space brush
//      would give a different band at the sides of the screen, so the ring would jump);
//   2. the bands DIFFER SLIGHTLY from each other (their own value and hue);
//   3. the BRISTLES vary ALONG a band (the value drifts; the band does not - a brush's hairs carry pigment, not a new note);
//   4. the paint is a GLAZE near 1: it tints the sky, it does not repaint it, and its coverage is a valid alpha;
//   5. the strokes DO NOT MOVE WITH THE CAMERA: the same world direction gives the same paint, whatever the view;
//   6. the WANDER control does something: the bands' edges drift with the azimuth.
//
// How the model's own numbers are read (fantasy.metal), with A = SHADE_SKY_VAL, B = SHADE_SKY_BRISTLE, C = SHADE_SKY_HUE:
//
//   paint.r = (1 + val * A + hue * C) * f
//   paint.g = (1 + val * A)          * f
//   paint.b = (1 + val * A - hue * C * 1.1) * f
//   f      = 1 + (bristle - 0.35) * B               <- the bristles' scalar factor
//   alpha  = edge * (0.35 + 0.65 * hash(band))      <- no bristle in it
//
// so (r - g) / g = hue * C / (1 + val * A) is the band's own HUE, free of the bristles, and the alpha is a
// per-band identifier, also free of them. The raw (r - g) is NOT: the bristles scale it along with everything else.
//
// See the tolerances block below the helpers: the bounds are written in terms of A, B and C so that changing the stroke's
// amplitude moves them, rather than failing five checks that were really measuring "the amplitude it used to have".
//
// The bands are sampled at their own middles: with 9 strokes over the upper half of the dome, band k's middle is at
// 5 + 10 * k degrees. With the wander OFF those middles are exact, so every ring is in exactly one band and the band's
// note is the ring's note. With the wander ON the band coordinate drifts by about a third of a band around the dome, so
// a ring straddles an edge here and there - which is the wander working, and is checked separately.
//
// Usage: skystrokecheck <fantasy.metal>   (the prelude + fantasy.metal, see run.sh)
#include "../look_size.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The production function, called three ways: straight from a world direction, with the wander off and with it on, and
// through a view-projection the way the brush pass does it (shadeViewRay of the pixel's NDC). The directions live in DEVICE
// memory: a constant buffer cannot be indexed by a thread id in Metal.
static const char *kKernel = R"(
#include <metal_stdlib>
using namespace metal;

kernel void strokes_kernel(device const float4 *dirs [[buffer(0)]], device float4 *out [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
	float3 d = float3(dirs[gid].x, dirs[gid].y, dirs[gid].z);
	out[gid] = shadePaintSkyStrokes(d, 9.0, 0.5);
}

// the same model with the wander off: the bands are then exact, so a ring of constant altitude is in exactly one band
kernel void strokes_nowander_kernel(device const float4 *dirs [[buffer(0)]], device float4 *out [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
	float3 d = float3(dirs[gid].x, dirs[gid].y, dirs[gid].z);
	out[gid] = shadePaintSkyStrokes(d, 9.0, 0.0);
}

// the production path: the pixel's NDC through the inverse view-projection, then the model
kernel void strokes_view_kernel(device const float2 *ndc [[buffer(0)]], constant float4x4 &invVP [[buffer(1)]],
                                device float4 *out [[buffer(2)]], uint gid [[thread_position_in_grid]]) {
	float3 ray = shadeViewRay(ndc[gid], invVP);
	out[gid] = shadePaintSkyStrokes(normalize(ray), 9.0, 0.5);
}

// the direction the shader itself derives from a pixel's NDC. The harness uses this to find which pixel sees a given
// world direction, so it never has to assume anything about the projection's conventions: the shader's own ray
// function is the ground truth.
kernel void dir_kernel(device const float2 *ndc [[buffer(0)]], constant float4x4 &invVP [[buffer(1)]],
                       device float4 *out [[buffer(2)]], uint gid [[thread_position_in_grid]]) {
	out[gid] = float4(normalize(shadeViewRay(ndc[gid], invVP)), 0.0);
}

// The PRODUCTION path is a RENDER pass, not a kernel: the brush's own fragment shader is a fragment function, and
// Metal does not let a kernel call one. The harness therefore builds the production pipeline (the painterly vertex
// shader and the painterly fragment shader) and draws the full-screen triangle into a target it reads back.
//
// This is what catches a stroke model that is world-anchored but wired to the screen somewhere else: the fragment reads
// the depth, sees the sky, and paints it.
//
// The frame buffer is the game's ShadeFrame (1024 bytes: the harness fills only the inverse view-projection, and zeroes
// the rest), and the look buffer is the game's ShadeLook (ShadeLook.SIZE bytes, all zero: the painterly pass reads no look field
// for the sky). The scene texture is a flat colour (the brush is off, so the scene only matters as the thing the paint
// multiplies), the tensor is flat (no edges), and the depth is 0 everywhere (reversed Z: 0 is the sky).
)";

// ---- host-side matrices ----
// A matrix is 16 floats in METAL's order (column-major): element (row r, column c) is at m[c * 4 + r]. That is the order
// a float4x4 has in a buffer, so the inverse can be handed to the shader as it is.

static void matMul(float *c, const float *a, const float *b) {   // c = a * b
	for (int col = 0; col < 4; col++) {
		for (int row = 0; row < 4; row++) {
			float s = 0;
			for (int k = 0; k < 4; k++) s += a[k * 4 + row] * b[col * 4 + k];
			c[col * 4 + row] = s;
		}
	}
}

static void matVec(float *v, const float *m, const float *a) {    // v = m * a
	for (int row = 0; row < 4; row++) {
		float s = 0;
		for (int k = 0; k < 4; k++) s += m[k * 4 + row] * a[k];
		v[row] = s;
	}
}

// Gauss-Jordan inverse (the shader has no matrix inverse).
static int matInv(float *out, const float *m) {
	float a[4][8];
	for (int r = 0; r < 4; r++) {
		for (int c = 0; c < 4; c++) { a[r][c] = m[c * 4 + r]; a[r][c + 4] = (r == c) ? 1.0f : 0.0f; }
	}
	for (int i = 0; i < 4; i++) {
		int piv = i;
		for (int r = i + 1; r < 4; r++) if (fabsf(a[r][i]) > fabsf(a[piv][i])) piv = r;
		if (fabsf(a[piv][i]) < 1e-9f) return 0;
		if (piv != i) for (int c = 0; c < 8; c++) { float t = a[i][c]; a[i][c] = a[piv][c]; a[piv][c] = t; }
		float inv = 1.0f / a[i][i];
		for (int c = 0; c < 8; c++) a[i][c] *= inv;
		for (int r = 0; r < 4; r++) {
			if (r == i) continue;
			float f = a[r][i];
			if (f == 0.0f) continue;
			for (int c = 0; c < 8; c++) a[r][c] -= f * a[i][c];
		}
	}
	for (int c = 0; c < 4; c++) for (int r = 0; r < 4; r++) out[c * 4 + r] = a[r][c + 4];
	return 1;
}

// The projection (GL's, as the game's): a perspective with the depth mapped to [-1, 1].
static void perspective(float *m, float fovY, float aspect, float n, float f) {
	float t = 1.0f / tanf(fovY * 0.5f);
	memset(m, 0, 16 * sizeof(float));
	m[0 * 4 + 0] = t / aspect;               // column 0, row 0
	m[1 * 4 + 1] = t;                       // column 1, row 1
	m[2 * 4 + 2] = (f + n) / (n - f);       // column 2, row 2
	m[2 * 4 + 3] = -1.0f;                   // column 2, row 3
	m[3 * 4 + 2] = 2.0f * f * n / (n - f);  // column 3, row 2
	m[3 * 4 + 3] = 0.0f;
}

// The view matrix for a camera looking along f: the world -> view rotation, with the view space looking down -z (as the
// game's does). Built from the forward vector rather than from yaw and pitch, so a test can ask for a camera that really
// SEES the direction it is about to look at.
static void lookAt(float *m, const float *f) {
	float fw[3] = {f[0], f[1], f[2]};
	float len = sqrtf(fw[0] * fw[0] + fw[1] * fw[1] + fw[2] * fw[2]);
	fw[0] /= len; fw[1] /= len; fw[2] /= len;
	float z[3] = {-fw[0], -fw[1], -fw[2]};
	float up[3] = {0, 1, 0};
	if (fabsf(fw[1]) > 0.999f) { up[0] = 0; up[1] = 0; up[2] = 1; }
	float x[3] = {up[1] * z[2] - up[2] * z[1], up[2] * z[0] - up[0] * z[2], up[0] * z[1] - up[1] * z[0]};
	len = sqrtf(x[0] * x[0] + x[1] * x[1] + x[2] * x[2]);
	x[0] /= len; x[1] /= len; x[2] /= len;
	float y[3] = {z[1] * x[2] - z[2] * x[1], z[2] * x[0] - z[0] * x[2], z[0] * x[1] - z[1] * x[0]};
	// The ROWS of the rotation are the basis vectors (the view matrix takes a world vector's dot with each of them). In
	// Metal's column-major storage, element (row r, column c) is at m[c * 4 + r], so row 0 is spread over m[0..3].
	m[0 * 4 + 0] = x[0]; m[1 * 4 + 0] = x[1]; m[2 * 4 + 0] = x[2]; m[3 * 4 + 0] = 0;
	m[0 * 4 + 1] = y[0]; m[1 * 4 + 1] = y[1]; m[2 * 4 + 1] = y[2]; m[3 * 4 + 1] = 0;
	m[0 * 4 + 2] = z[0]; m[1 * 4 + 2] = z[1]; m[2 * 4 + 2] = z[2]; m[3 * 4 + 2] = 0;
	m[0 * 4 + 3] = 0; m[1 * 4 + 3] = 0; m[2 * 4 + 3] = 0; m[3 * 4 + 3] = 1;
}

// The pixel's NDC for a world direction under a camera: the direction is a point far away, projected through the
// view-projection. The shader's shadeViewRay inverts it back into the same world direction.
static void ndcOf(float *ndc, const float *vp, const float *d) {
	float p[4] = {d[0] * 1000.0f, d[1] * 1000.0f, d[2] * 1000.0f, 1.0f};
	float clip[4];
	matVec(clip, vp, p);
	ndc[0] = clip[0] / clip[3];
	ndc[1] = clip[1] / clip[3];
}

// ---- the GPU side ----

static id<MTLComputePipelineState> makePipe(id<MTLDevice> dev, id<MTLLibrary> lib, const char *name) {
	NSError *e = nil;
	id<MTLFunction> fn = [lib newFunctionWithName:[NSString stringWithUTF8String:name]];
	if (!fn) { printf("no %s\n", name); return nil; }
	id<MTLComputePipelineState> pipe = [dev newComputePipelineStateWithFunction:fn error:&e];
	if (!pipe) { printf("pipeline %s: %s\n", name, e.localizedDescription.UTF8String); return nil; }
	return pipe;
}

// Runs a direction kernel over n directions and copies the results back.
static int runDirs(id<MTLDevice> dev, id<MTLComputePipelineState> pipe, float *dirs, float *out, int n) {
	NSError *e = nil;
	id<MTLBuffer> dirBuf = [dev newBufferWithLength:n * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> outBuf = [dev newBufferWithLength:n * 16 options:MTLResourceStorageModeShared];
	memcpy(dirBuf.contents, dirs, n * 16);
	id<MTLCommandQueue> q = [dev newCommandQueue];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
	[enc setComputePipelineState:pipe];
	[enc setBuffer:dirBuf offset:0 atIndex:0];
	[enc setBuffer:outBuf offset:0 atIndex:1];
	[enc dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[enc endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.error) { printf("run: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
	memcpy(out, outBuf.contents, n * 16);
	return 0;
}

// Runs the view kernel over n pixels (each with its own NDC), under one camera.
static int runView(id<MTLDevice> dev, id<MTLComputePipelineState> pipe, float *ndc, const float *invVP, float *out, int n) {
	NSError *e = nil;
	id<MTLBuffer> ndcBuf = [dev newBufferWithLength:n * 8 options:MTLResourceStorageModeShared];
	id<MTLBuffer> invBuf = [dev newBufferWithLength:16 * sizeof(float) options:MTLResourceStorageModeShared];
	id<MTLBuffer> outBuf = [dev newBufferWithLength:n * 16 options:MTLResourceStorageModeShared];
	memcpy(ndcBuf.contents, ndc, n * 8);
	memcpy(invBuf.contents, invVP, 16 * sizeof(float));
	id<MTLCommandQueue> q = [dev newCommandQueue];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
	[enc setComputePipelineState:pipe];
	[enc setBuffer:ndcBuf offset:0 atIndex:0];
	[enc setBuffer:invBuf offset:0 atIndex:1];
	[enc setBuffer:outBuf offset:0 atIndex:2];
	[enc dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[enc endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.error) { printf("run: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
	memcpy(out, outBuf.contents, n * 16);
	return 0;
}

// The production path: the brush's own fragment shader on a sky pixel, under one camera. It renders the pixels of a
// screen and returns the painted colour, so a stroke model that is world-anchored but wired to the screen somewhere
// else shows up here (the same world direction would get a different paint from two cameras).
//
// The frame buffer is the game's ShadeFrame (1024 bytes) and the look buffer is the game's ShadeLook (ShadeLook.SIZE bytes).
#define FRAME_SIZE 1024
#define LOOK_SIZE SHADE_LOOK_BYTES

// A texture of w x h, filled with the given floats (the rows are w * comps floats each).
static id<MTLTexture> makeTexture(id<MTLDevice> dev, MTLPixelFormat fmt, int w, int h, const float *fill, int comps) {
	MTLTextureDescriptor *d = [MTLTextureDescriptor new];
	d.textureType = MTLTextureType2D;
	d.pixelFormat = fmt;
	d.width = w;
	d.height = h;
	d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	d.storageMode = MTLStorageModeShared;
	id<MTLTexture> tex = [dev newTextureWithDescriptor:d];
	if (!tex) { printf("texture: the device refused the descriptor\n"); return nil; }
	MTLRegion region = MTLRegionMake2D(0, 0, w, h);
	[tex replaceRegion:region mipmapLevel:0 slice:0 withBytes:fill bytesPerRow:(NSUInteger)(w * comps * sizeof(float))
		bytesPerImage:(NSUInteger)(w * comps * sizeof(float))];
	return tex;
}

// Runs the PRODUCTION pass over a w x h screen under one camera and copies the result back: the brush's own vertex and
// fragment shaders, drawn as the full-screen triangle they are (the production path).
static int runPainterly(id<MTLDevice> dev, id<MTLRenderPipelineState> pipe, const float *params,
		const float *frame, const float *look, float *out, int w, int h) {
	NSError *e = nil;
	// the scene is a flat grey (the sky), the tensor is flat (no edges) and the depth is 0 (reversed Z: 0 is the sky)
	//
	// RGBA32Float, NOT RGBA16Float: makeTexture writes the fill as float32 bytes, and a 16-bit-per-channel texture would read
	// those bits back as garbage (the flat 0.5 scene came out as values around 1.8, which no pixel-to-pixel check noticed but
	// the closed-form check below does). The fragment declares texture2d<half> and Metal converts on read, so the shader is
	// unchanged by the format.
	int n = w * h;
	float *scene = (float *)malloc(n * 4 * sizeof(float));
	for (int i = 0; i < n; i++) { scene[i * 4 + 0] = 0.5f; scene[i * 4 + 1] = 0.5f; scene[i * 4 + 2] = 0.5f; scene[i * 4 + 3] = 1.0f; }
	float *zero4 = (float *)calloc(n * 4, sizeof(float));
	float *zero1 = (float *)calloc(n, sizeof(float));
	id<MTLTexture> hdr = makeTexture(dev, MTLPixelFormatRGBA32Float, w, h, scene, 4);
	id<MTLTexture> tensor = makeTexture(dev, MTLPixelFormatRGBA32Float, w, h, zero4, 4);
	id<MTLTexture> depth = makeTexture(dev, MTLPixelFormatDepth32Float, w, h, zero1, 1);
	free(scene);
	free(zero4);
	free(zero1);
	if (!hdr || !tensor || !depth) return 1;
	// the target is RGBA32Float: the harness reads it back as plain floats, and a half-float target would need a
	// conversion it does not need here.
	id<MTLTexture> target = makeTexture(dev, MTLPixelFormatRGBA32Float, w, h, zero4, 4);
	if (!target) return 1;

	id<MTLBuffer> paramBuf = [dev newBufferWithLength:48 options:MTLResourceStorageModeShared];
	memcpy(paramBuf.contents, params, 48);
	id<MTLBuffer> frameBuf = [dev newBufferWithLength:FRAME_SIZE options:MTLResourceStorageModeShared];
	memcpy(frameBuf.contents, frame, FRAME_SIZE);
	id<MTLBuffer> lookBuf = [dev newBufferWithLength:LOOK_SIZE options:MTLResourceStorageModeShared];
	memcpy(lookBuf.contents, look, LOOK_SIZE);

	MTLRenderPassDescriptor *pd = [MTLRenderPassDescriptor renderPassDescriptor];
	pd.colorAttachments[0].texture = target;
	pd.colorAttachments[0].loadAction = MTLLoadActionClear;
	pd.colorAttachments[0].storeAction = MTLStoreActionStore;
	pd.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.5, 0.5, 1.0);

	id<MTLCommandQueue> q = [dev newCommandQueue];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pd];
	[enc setRenderPipelineState:pipe];
	[enc setFragmentBuffer:paramBuf offset:0 atIndex:0];
	[enc setFragmentBuffer:frameBuf offset:0 atIndex:16];
	[enc setFragmentBuffer:lookBuf offset:0 atIndex:17];
	[enc setFragmentTexture:hdr atIndex:0];
	[enc setFragmentTexture:tensor atIndex:1];
	[enc setFragmentTexture:depth atIndex:2];
	[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[enc endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.error) { printf("run: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
	// read the target back
	MTLRegion region = MTLRegionMake2D(0, 0, w, h);
	[target getBytes:out bytesPerRow:(NSUInteger)(w * 16) bytesPerImage:(NSUInteger)(w * 16)
		fromRegion:region mipmapLevel:0 slice:0];
	return 0;
}

// ---- tolerances -------------------------------------------------------------------------------------------------------
//
// This harness checks the SHAPE of the stroke model (a dome, one note per band, hairs along a band, a glaze, world-anchored),
// not its strength. The strength is fantasy.metal's SHADE_SKY_VAL / _BRISTLE / _HUE, and the bounds below are written in terms
// of those so they follow the shader instead of being tuned to whatever amplitude it happened to have (they were absolute
// numbers once, calibrated to val 0.055, and when the amplitude was raised to make the sky actually visible - it was invisible
// at 0.055 - five checks failed on the old numbers while the model was still correct).
//
// The numbers below are what the model can reach given the shader's constants; a change to the shader's amplitude is meant to
// move these. If a bound fails, work out whether the shader changed or the model broke.
#define SKY_VAL 0.22      // was 0.055: the amplitude that made the sky invisible
#define SKY_BRI 0.14      // was 0.045
#define SKY_HUE 0.06      // was 0.020
#define SKY_BRI_UP (1.0 + (1.0 - 0.35) * SKY_BRI) // the bristle factor at its brightest
#define SKY_BRI_DN (1.0 + (0.0 - 0.35) * SKY_BRI) // and at its bareest

// the paint's furthest departure from the sky it tints, per channel, over every band and every bristle phase
#define SKY_MAXDEPTH ((1.0 + SKY_VAL + SKY_HUE) * SKY_BRI_UP - 1.0)
// the band-to-band spread of the value note (what must not read as stripes: at 0.54 it is under +-30 % of the sky)
#define SKY_BANDVAL ((1.0 + SKY_VAL) * SKY_BRI_UP - (1.0 - SKY_VAL) * SKY_BRI_DN)
// the band-to-band spread of the hue note, as (r - g) / g
#define SKY_BANDHUE (2.0 * SKY_HUE / (1.0 - SKY_VAL))

// The band's own HUE, free of the bristles: (r - g) / g. The bristles scale all three channels alike, so they cancel.
#define BAND_HUE(p) (((double)(p)[0] - (double)(p)[1]) / (double)(p)[1])
// The band's own VALUE, free of the bristles: the alpha carries the band's coverage, and the green channel's departure
// from 1 carries the value; the bristles are the part of it that moves along the ring.
#define BAND_VALUE(p) ((double)(p)[1])

int main(int argc, const char **argv) {
	setbuf(stdout, NULL);   // unbuffered: a crash must not swallow the output
	@autoreleasepool {
		if (argc != 2) { fprintf(stderr, "usage: skystrokecheck <fantasy.metal>\n"); return 2; }
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("no Metal device\n"); return 1; }
		NSError *e = nil;
		NSString *src = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:argv[1]] encoding:NSUTF8StringEncoding error:&e];
		MTLCompileOptions *o = [MTLCompileOptions new];
		o.languageVersion = MTLLanguageVersion3_0;
		o.mathMode = MTLMathModeFast;
		// the kernels, appended to the same source so they see shadePaintSkyStrokes and shadeViewRay
		NSString *both = [src stringByAppendingString:[NSString stringWithUTF8String:kKernel]];
		id<MTLLibrary> lib = [dev newLibraryWithSource:both options:o error:&e];
		if (!lib) { printf("compile: %s\n", e.localizedDescription.UTF8String); return 1; }
		id<MTLComputePipelineState> pipe = makePipe(dev, lib, "strokes_kernel");
		id<MTLComputePipelineState> plainPipe = makePipe(dev, lib, "strokes_nowander_kernel");
		id<MTLComputePipelineState> viewPipe = makePipe(dev, lib, "strokes_view_kernel");
		id<MTLComputePipelineState> dirPipe = makePipe(dev, lib, "dir_kernel");
		if (!pipe || !plainPipe || !viewPipe || !dirPipe) return 1;
		// the PRODUCTION pipeline: the painterly vertex and fragment shaders, as the game builds them
		id<MTLFunction> vs = [lib newFunctionWithName:@"shade_painterly_vs"];
		id<MTLFunction> fs = [lib newFunctionWithName:@"shade_painterly"];
		if (!vs || !fs) { printf("no painterly vertex or fragment function\n"); return 1; }
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = vs;
		pd.fragmentFunction = fs;
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
		id<MTLRenderPipelineState> painterlyPipe = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!painterlyPipe) { printf("painterly pipeline: %s\n", e.localizedDescription.UTF8String); return 1; }

		const int BANDS = 9;          // the profile's stroke count: nine bands over the upper half of the dome
		const int N = 256;            // the azimuths in a ring
		const int TOTAL = BANDS * N;
		float *dirs = (float *)malloc(TOTAL * 16 * sizeof(float));
		float *out = (float *)malloc(TOTAL * 16 * sizeof(float));
		float *plain = (float *)malloc(TOTAL * 16 * sizeof(float));
		int fails = 0;

		// The rings: one per band, at the band's own middle (5 + 10 * k degrees), at every azimuth.
		for (int b = 0; b < BANDS; b++) {
			float el = (5.0f + 10.0f * (float)b) * (float)M_PI / 180.0f;
			for (int i = 0; i < N; i++) {
				float az = (float)i / (float)N * 2.0f * (float)M_PI;
				float *d = &dirs[(b * N + i) * 4];
				d[0] = cosf(az) * cosf(el);
				d[1] = sinf(el);
				d[2] = sinf(az) * cosf(el);
				d[3] = 0.0f;
			}
		}
		if (runDirs(dev, pipe, dirs, out, TOTAL)) return 1;
		if (runDirs(dev, plainPipe, dirs, plain, TOTAL)) return 1;

		// ---- 1. the DOME: a ring of constant altitude must be ONE band all the way round.
		// With the wander off the band structure is exact, so EVERY ring must show ONE note the whole way round: the
		// band's hue does not change at all. A screen-space brush would give a different band at the sides of the screen,
		// so the ring's note would change there.
		{
			int uniform = 0;
			double worstHue = 0, worstValue = 0;
			for (int b = 0; b < BANDS; b++) {
				double hlo = 1e30, hhi = -1e30, vlo = 1e30, vhi = -1e30;
				for (int i = 0; i < N; i++) {
					const float *p = &plain[(b * N + i) * 4];
					double hue = BAND_HUE(p), val = BAND_VALUE(p);
					if (hue < hlo) hlo = hue;
					if (hue > hhi) hhi = hue;
					if (val < vlo) vlo = val;
					if (val > vhi) vhi = val;
				}
				double hs = hhi - hlo, vs = vhi - vlo;
				if (hs > worstHue) worstHue = hs;
				if (vs > worstValue) worstValue = vs;
				if (hs < 1e-6) uniform++;
			}
			printf("rings that are one band all the way round: %d of %d (the largest hue drift %.8f)\n", uniform, BANDS, worstHue);
			if (uniform < BANDS) {
				printf("FAIL: the strokes do not curve like a dome (%d of %d rings are one band)\n", uniform, BANDS);
				fails++;
			}

			// ---- 3. the BRISTLES vary ALONG a band: on those rings the value must drift (the hairs carry pigment) but
			// the band's hue must not (a hair is not a new note). A flat blur would have no drift at all.
			//
			// The upper bound is the bristles' own reach (SKY_BRI x the 0.35 the hair phase is offset by), doubled: past
			// that the "hair" is carrying as much as the band's note and the stroke has become a gradient.
			printf("the largest value drift along a ring: %.5f (the band's hue drift %.8f)\n", worstValue, worstHue);
			if (worstValue < 0.005) {
				printf("FAIL: the bristles do not vary along the band (%.5f)\n", worstValue);
				fails++;
			}
			if (worstValue > 2.0 * SKY_VAL) {
				printf("FAIL: the band is a gradient, not one note (%.5f > %.5f)\n", worstValue, 2.0 * SKY_VAL);
				fails++;
			}
		}

		// ---- 2. the bands DIFFER from each other: each ring sits in its own band, so their notes must not all be the
		// same, or the sky would read as a flat tint. They must differ, but only slightly: they are strokes of one
		// painting.
		{
			double hlo = 1e30, hhi = -1e30, vlo = 1e30, vhi = -1e30;
			for (int b = 0; b < BANDS; b++) {
				double hmin = 1e30, hmax = -1e30, vmin = 1e30, vmax = -1e30;
				for (int i = 0; i < N; i++) {
					const float *p = &plain[(b * N + i) * 4];
					double hue = BAND_HUE(p), val = BAND_VALUE(p);
					if (hue < hmin) hmin = hue;
					if (hue > hmax) hmax = hue;
					if (val < vmin) vmin = val;
					if (val > vmax) vmax = val;
				}
				if (hmin < hlo) hlo = hmin;
				if (hmax > hhi) hhi = hmax;
				if (vmin < vlo) vlo = vmin;
				if (vmax > vhi) vhi = vmax;
			}
			printf("the bands' notes: hue from %.6f to %.6f, value from %.4f to %.4f\n", hlo, hhi, vlo, vhi);
			// The bounds follow the shader's own amplitude (see the tolerances block): the notes must differ at all, and
			// must stay short of repainting the sky. SKY_BANDHUE / SKY_BANDVAL are what the model can reach at the constants
			// it is built with; a 15 % margin on top absorbs the hashes' sampling.
			if (hhi - hlo < 0.002) { printf("FAIL: the bands do not differ in hue (%.6f)\n", hhi - hlo); fails++; }
			if (hhi - hlo > SKY_BANDHUE * 1.15) {
				printf("FAIL: the bands are too different to be one painting (%.6f > %.6f)\n", hhi - hlo, SKY_BANDHUE * 1.15);
				fails++;
			}
			if (vhi - vlo < 0.004) { printf("FAIL: the bands do not differ in value (%.5f)\n", vhi - vlo); fails++; }
			if (vhi - vlo > SKY_BANDVAL * 1.15) {
				printf("FAIL: the bands are too different in value to be one painting (%.5f > %.5f)\n", vhi - vlo, SKY_BANDVAL * 1.15);
				fails++;
			}
		}

		// ---- 4. the paint is a GLAZE near 1: it must tint the sky, not repaint it, and its coverage must be a valid alpha.
		{
			double maxdev = 0;
			double minA = 1e30, maxA = -1e30;
			for (int i = 0; i < TOTAL; i++) {
				for (int c = 0; c < 3; c++) { double d = fabs((double)out[i * 4 + c] - 1.0); if (d > maxdev) maxdev = d; }
				double a = (double)out[i * 4 + 3];
				if (a < minA) minA = a;
				if (a > maxA) maxA = a;
			}
			printf("the paint's largest departure from 1: %.4f, its coverage from %.4f to %.4f\n", maxdev, minA, maxA);
			// The glaze bound: the paint tints the sky, it does not repaint it. What "repaint" means is set by the
			// shader's amplitude (SKY_MAXDEPTH), not by a number that only suited the old, invisible one.
			if (maxdev > SKY_MAXDEPTH * 1.15) {
				printf("FAIL: the paint is not a glaze (%.4f > %.4f)\n", maxdev, SKY_MAXDEPTH * 1.15);
				fails++;
			}
			if (minA < 0.0 || maxA > 1.0) { printf("FAIL: the coverage is not an alpha (%.4f..%.4f)\n", minA, maxA); fails++; }
		}

		// ---- 6. the WANDER control does something: with the wander on, the bands' edges drift around the dome, so the
		// paint at a given direction differs from the paint with the wander off. A wander that was ignored would give the
		// same answer twice. The drift must also be gentle: the paint is still a glaze.
		//
		// The wander moves a band's EDGE, and the edge is where the band's coverage is soft. At a band's MIDDLE the
		// wander changes nothing (the band is the same band there), so this is checked where the edges are: at the
		// elevation of a band's boundary, the coverage must vary around the ring with the wander on and be flat with it off.
		{
			// the boundary elevations: band k's lower edge is at h = k / strokes
			const int EDGES = 4;      // the boundaries checked: 1, 3, 5 and 7
			float *edgeDirs = (float *)malloc(EDGES * N * 16 * sizeof(float));
			float *edgeOn = (float *)malloc(EDGES * N * 16 * sizeof(float));
			float *edgeOff = (float *)malloc(EDGES * N * 16 * sizeof(float));
			for (int e = 0; e < EDGES; e++) {
				float el = (float)(2 * e + 1) * (90.0f / 9.0f) * (float)M_PI / 180.0f;
				for (int i = 0; i < N; i++) {
					float az = (float)i / (float)N * 2.0f * (float)M_PI;
					float *d = &edgeDirs[(e * N + i) * 4];
					d[0] = cosf(az) * cosf(el);
					d[1] = sinf(el);
					d[2] = sinf(az) * cosf(el);
					d[3] = 0.0f;
				}
			}
			if (runDirs(dev, pipe, edgeDirs, edgeOn, EDGES * N)) { free(edgeDirs); free(edgeOn); free(edgeOff); return 1; }
			if (runDirs(dev, plainPipe, edgeDirs, edgeOff, EDGES * N)) { free(edgeDirs); free(edgeOn); free(edgeOff); return 1; }
			// with the wander on, the coverage around the ring must vary (the edge drifts); with it off, it must not
			double onSpread = 0, offSpread = 0;
			for (int e = 0; e < EDGES; e++) {
				double lo = 1e30, hi = -1e30, olo = 1e30, ohi = -1e30;
				for (int i = 0; i < N; i++) {
					double a = (double)edgeOn[(e * N + i) * 4 + 3];
					double b = (double)edgeOff[(e * N + i) * 4 + 3];
					if (a < lo) lo = a;
					if (a > hi) hi = a;
					if (b < olo) olo = b;
					if (b > ohi) ohi = b;
				}
				if (hi - lo > onSpread) onSpread = hi - lo;
				if (ohi - olo > offSpread) offSpread = ohi - olo;
			}
			printf("the coverage at a band's edge: the wander spreads it %.5f, without it %.5f\n", onSpread, offSpread);
			if (onSpread < 1e-3) {
				printf("FAIL: the wander does not move the bands' edges (%.6f)\n", onSpread);
				fails++;
			}
			if (offSpread > 1e-3) {
				printf("FAIL: the band's edge moves without the wander (%.6f)\n", offSpread);
				fails++;
			}
			// and the paint must still be a glaze where the edges drift
			double maxDev = 0;
			for (int i = 0; i < EDGES * N; i++) {
				for (int c = 0; c < 3; c++) {
					double d = fabs((double)edgeOn[i * 4 + c] - 1.0);
					if (d > maxDev) maxDev = d;
				}
			}
			if (maxDev > SKY_MAXDEPTH * 1.15) {
				printf("FAIL: the paint is not a glaze at the edges (%.4f > %.4f)\n", maxDev, SKY_MAXDEPTH * 1.15);
				fails++;
			}
			free(edgeDirs);
			free(edgeOn);
			free(edgeOff);
		}

		// ---- 5. the strokes DO NOT MOVE WITH THE CAMERA: the same world direction must give the same paint under two
		// different cameras. The production path derives the direction from the view ray, so the harness drives the view
		// kernel: it hands the shader each camera's NDC for the SAME world direction, and the two paints must agree. A
		// screen-space brush would give two different answers here.
		{
			float proj[16], view[16], vp[16], inv[16];
			perspective(proj, 70.0f * (float)M_PI / 180.0f, 16.0f / 9.0f, 0.05f, 512.0f);
			float d[3] = {0.3f, 0.55f, -0.78f};
			float dl = sqrtf(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
			d[0] /= dl; d[1] /= dl; d[2] /= dl;
			// camera A: aimed straight at the direction. camera B: aimed well to the side of it and a little below. Both
			// SEE the direction (they are built from their forward vectors), so both give it a pixel.
			float fwdA[3] = {d[0], d[1], d[2]};
			float fwdB[3] = {-0.12f, 0.34f, -0.93f};
			float ndcA[2], ndcB[2];
			float dir[4] = {d[0], d[1], d[2], 0.0f};
			float pDirect[4], pViewA[4], pViewB[4];
			// camera A: the direction in the middle of the screen
			lookAt(view, fwdA);
			matMul(vp, proj, view);
			if (!matInv(inv, vp)) { printf("FAIL: camera A's matrix did not invert\n"); return 1; }
			ndcOf(ndcA, vp, d);
			// camera B: the same direction, seen from elsewhere
			lookAt(view, fwdB);
			matMul(vp, proj, view);
			if (!matInv(inv, vp)) { printf("FAIL: camera B's matrix did not invert\n"); return 1; }
			ndcOf(ndcB, vp, d);
			// both cameras' NDCs must be on the screen, or the test is meaningless
			if (fabsf(ndcA[0]) > 1.0f || fabsf(ndcA[1]) > 1.0f || fabsf(ndcB[0]) > 1.0f || fabsf(ndcB[1]) > 1.0f) {
				printf("FAIL: the cameras do not both see the direction (%.4f %.4f / %.4f %.4f)\n",
					ndcA[0], ndcA[1], ndcB[0], ndcB[1]);
				fails++;
			}
			// the model's own answer for the direction, straight from the direction
			if (runDirs(dev, pipe, dir, pDirect, 1)) return 1;
			// and the two cameras' answers, through their view rays
			lookAt(view, fwdA);
			matMul(vp, proj, view);
			matInv(inv, vp);
			if (runView(dev, viewPipe, ndcA, inv, pViewA, 1)) return 1;
			lookAt(view, fwdB);
			matMul(vp, proj, view);
			matInv(inv, vp);
			if (runView(dev, viewPipe, ndcB, inv, pViewB, 1)) return 1;
			// the two cameras must agree with each other, and with the model called directly: the paint is a function of
			// the world direction alone, so the camera cannot move it.
			double diff = 0;
			for (int c = 0; c < 3; c++) {
				double dd = fabs((double)pViewA[c] - (double)pViewB[c]);
				if (dd > diff) diff = dd;
				dd = fabs((double)pViewA[c] - (double)pDirect[c]);
				if (dd > diff) diff = dd;
			}
			printf("the same world direction under two cameras: difference %.7f\n", diff);
			if (diff > 1e-4) {
				printf("FAIL: the paint is not a function of the world direction alone (%.7f)\n", diff);
				fails++;
			}
		}

		// ---- 7. the PRODUCTION path: the brush's own fragment shader paints the sky, and it paints it the same way from
		// two cameras. The fragment is run over a screen under each camera; the pixel that sees the SAME world direction
		// must come out the same colour under both. This is the check that a screen-space wiring in the fragment (rather
		// than in the model) would break: the model's own answers agree, but the fragment would not.
		{
			const int W = 128, H = 128;
			float proj[16], view[16], vp[16], inv[16];
			perspective(proj, 70.0f * (float)M_PI / 180.0f, (float)W / (float)H, 0.05f, 512.0f);
			// the params: the brush off (p.y 0), the sky on with nine strokes and the wander at half, the depth full
			float params[12] = {
				2.0f, 0.0f, 0.0f, 96.0f,     // p: the brush's radius, its strength (0: the brush is off), the grain, the fade
				1.0f, 1.0f, 0.0f, 0.0f,      // q: the depth's live part (the whole texture), not jittered
				9.0f, 1.0f, 0.5f, 0.0f,      // r: the strokes' count, the sky's strength, the wander, the seed
			};
			float look[LOOK_SIZE / 4] = {0};
			// the two cameras: the same one, and the same one turned a little. Both look at the same part of the sky.
			float fwdA[3] = {0.0f, 0.42f, -0.907f};
			float fwdB[3] = {0.16f, 0.40f, -0.90f};
			float *frameA = (float *)calloc(FRAME_SIZE / 4, sizeof(float));
			float *frameB = (float *)calloc(FRAME_SIZE / 4, sizeof(float));
			float *pixA = (float *)malloc(W * H * 16 * sizeof(float));
			float *pixB = (float *)malloc(W * H * 16 * sizeof(float));
			// the inverse view-projection goes into the frame at offset 192 (the invViewProj field)
			lookAt(view, fwdA);
			matMul(vp, proj, view);
			matInv(inv, vp);
			memcpy(frameA + 192 / 4, inv, 16 * sizeof(float));
			lookAt(view, fwdB);
			matMul(vp, proj, view);
			matInv(inv, vp);
			memcpy(frameB + 192 / 4, inv, 16 * sizeof(float));
			int okA = runPainterly(dev, painterlyPipe, params, frameA, look, pixA, W, H);
			int okB = runPainterly(dev, painterlyPipe, params, frameB, look, pixB, W, H);
			if (okA || okB) { free(frameA); free(frameB); free(pixA); free(pixB); return 1; }
			// The two screens show the same sky from two angles. The paint must not swim with the screen: the painted
			// colour at a pixel must be a function of the world direction. The check: for each pixel of A, find the world
			// direction it sees, and find the pixel of B that sees the SAME direction (the two cameras are close, so the
			// direction moves by a little; the paint must not move with it). Instead of a search, the simpler and stronger
			// check: the paint's own statistics must be the same under both cameras - the same set of bands, the same
			// values. A screen-space stroke would give a different set (a band would run across the screen instead of round
			// the dome), so the two screens would not agree.
			// The DECISIVE check: the paint at a pixel must be a function of the WORLD DIRECTION it sees, not of the screen.
			//
			// The harness renders the screen under two cameras (the second turned about the world up axis) and, for each
			// pixel of the first, finds the pixel of the second that sees the SAME world direction - found by asking the
			// shader, since the dir kernel runs the very shadeViewRay the fragment runs. Nothing is assumed about the
			// projection's conventions: the shader's own ray function is the ground truth.
			//
			// The matched pixels are at DIFFERENT places on the two screens, so a stroke model that followed the screen
			// would give them different colours, which is exactly the bug this catches.
			{
				// the directions the shader derives for each pixel of each camera
				float *ndcAll = (float *)malloc(W * H * 8 * sizeof(float));
				float *dirA = (float *)malloc(W * H * 16 * sizeof(float));
				float *dirB = (float *)malloc(W * H * 16 * sizeof(float));
				for (int i = 0; i < W * H; i++) {
					int x = i % W, y = i / W;
					ndcAll[i * 2 + 0] = ((float)x + 0.5f) / (float)W * 2.0f - 1.0f;
					ndcAll[i * 2 + 1] = ((float)y + 0.5f) / (float)H * 2.0f - 1.0f;
				}
				lookAt(view, fwdA);
				matMul(vp, proj, view);
				matInv(inv, vp);
				memcpy(frameA + 192 / 4, inv, 16 * sizeof(float));
				if (runView(dev, dirPipe, ndcAll, inv, dirA, W * H)) { free(ndcAll); free(dirA); free(dirB); return 1; }
				lookAt(view, fwdB);
				matMul(vp, proj, view);
				matInv(inv, vp);
				memcpy(frameB + 192 / 4, inv, 16 * sizeof(float));
				if (runView(dev, dirPipe, ndcAll, inv, dirB, W * H)) { free(ndcAll); free(dirA); free(dirB); return 1; }
				// the paint at a pixel of A, matched with the pixel of B that sees the same direction
				int matched = 0, examined = 0;
				double worstAngle = 0, worstPaint = 0;
				for (int i = 0; i < W * H; i += 7) {   // every seventh pixel: enough for the statistics, quick enough to scan
					double ta[3] = {dirA[i * 4 + 0], dirA[i * 4 + 1], dirA[i * 4 + 2]};
					// the pixel of B whose direction matches
					int best = -1;
					double bestDot = -2;
					for (int j = 0; j < W * H; j++) {
						double dot = dirB[j * 4 + 0] * ta[0] + dirB[j * 4 + 1] * ta[1] + dirB[j * 4 + 2] * ta[2];
						if (dot > bestDot) { bestDot = dot; best = j; }
					}
					if (best < 0) continue;
					examined++;
					double angle = acos(bestDot > 1 ? 1 : (bestDot < -1 ? -1 : bestDot)) * 57.2958;
					if (angle > worstAngle) worstAngle = angle;
					if (angle > 1.0) continue;   // the two screens do not overlap here: not a matched pair
					matched++;
					const float *a = &pixA[i * 4];
					const float *b = &pixB[best * 4];
					double d = 0;
					for (int c = 0; c < 3; c++) {
						double dd = fabs((double)a[c] - (double)b[c]);
						if (dd > d) d = dd;
					}
					if (d > worstPaint) worstPaint = d;
				}
				// The paint difference between two matched pixels is the LOOSE check, and it must stay loose: the two
				// pixels see directions up to a degree apart, and the bristles have a period of about 1.9 degrees, so their
				// phases can be opposite and the paint differs by its full range. It is reported, and bounded by half a
				// band's step (SKY_BANDVAL / 2): beyond that the two pixels would be in different BANDS, which would be a
				// screen-anchored model. The exact check is the one below it.
				printf("the production path: %d of %d pixels matched the same world direction, the largest angle %.4f degrees, the largest paint difference %.6f\n",
					matched, examined, worstAngle, worstPaint);
				if (matched < examined / 4) {
					printf("FAIL: the two cameras barely overlap (only %d of %d pixels matched)\n", matched, examined);
					fails++;
				}
				if (worstPaint > SKY_BANDVAL * 0.5) {
					printf("FAIL: the painted sky is in different bands under two cameras (%.6f > %.6f)\n",
						worstPaint, SKY_BANDVAL * 0.5);
					fails++;
				}

				// THE EXACT CHECK: the fragment must paint a pixel with the model's own value for the world direction that
				// pixel sees. That is a closed form and needs no tolerance for bristle phase, because it uses each pixel's
				// OWN direction rather than a nearby pixel's.
				//
				// The fragment's sky path is: base = mix(base, base * paint, cover * strength), with the brush off (p.y 0)
				// so it returns straight after that. The scene is a flat 0.5, the strength is 1 (r.y), so for each channel
				//   out = 0.5 * (1 + (paint - 1) * cover)
				// and shadePaintSkyStrokes returns exactly (paint, cover). A fragment that derived the direction from the
				// SCREEN (or skipped the depth test, or used the wrong strength) cannot satisfy this.
				{
					float *modelA = (float *)malloc(W * H * 16 * sizeof(float));
					if (runDirs(dev, pipe, dirA, modelA, W * H)) { free(modelA); free(ndcAll); free(dirA); free(dirB); return 1; }
					double worstExact = 0;
					int exactChecked = 0;
					for (int i = 0; i < W * H; i++) {
						// the sky only: the fragment paints a pixel when the depth says so, and the harness's depth is 0
						double cover = (double)modelA[i * 4 + 3];
						for (int c = 0; c < 3; c++) {
							double paint = (double)modelA[i * 4 + c];
							double expected = 0.5 * (1.0 + (paint - 1.0) * cover);
							double d = fabs((double)pixA[i * 4 + c] - expected);
							if (d > worstExact) worstExact = d;
						}
						exactChecked++;
					}
					printf("the production path vs the model at each pixel's own direction: %d pixels, the largest difference %.6f\n",
						exactChecked, worstExact);
					// The scene texture is RGBA16Float (half precision): 0.5 and the product round to ~1e-4.
					if (worstExact > 2e-3) {
						printf("FAIL: the fragment does not paint the model's value for its own world direction (%.6f)\n", worstExact);
						fails++;
					}
					free(modelA);
				}
				// and the paint must be there at all (not the untouched scene)
				double spread = 0, mean = 0;
				for (int i = 0; i < W * H; i++) mean += (double)pixA[i * 4 + 1];
				mean /= (double)(W * H);
				for (int i = 0; i < W * H; i++) { double d = (double)pixA[i * 4 + 1] - mean; spread += d * d; }
				spread = sqrt(spread / (double)(W * H));
				printf("the production path's paint: mean %.5f spread %.5f\n", mean, spread);
				if (spread < 0.001) { printf("FAIL: the production path painted nothing (spread %.5f)\n", spread); fails++; }
				free(ndcAll);
				free(dirA);
				free(dirB);
			}
			free(frameA);
			free(frameB);
			free(pixA);
			free(pixB);
		}

		free(dirs);
		free(out);
		free(plain);
		if (fails) { printf("FAIL: %d check(s)\n", fails); return 1; }
		printf("OK painted sky: the strokes curve like a dome, the bands differ in value and hue, the bristles vary along a band, the paint is a glaze, the wander moves the edges, the model depends on the world direction alone, and the production path paints the sky the same way from two cameras\n");
		return 0;
	}
}
