// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
// Headless M4-compatible check of the production two-plane reconstruction, using a real Depth32Float raster.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>
#include <math.h>
#include <stdio.h>

typedef struct {
	simd_float4x4 invCur, prevVP;
	simd_float4 ground, input, output, jitter, blend, misc, sharpen;
	simd_float4x4 reproj;
	simd_float4 leaf[3];
	simd_float4 still; // TaaParams.still: xyz still cycle, w DH stability
	simd_float4 edge; // TaaParams.edge (#137): 0 = as before
	simd_float4 calm; // TaaParams.calm (TaaConfig.calmPx, layerKeep, plantSway): 0 = off
} Params;
_Static_assert(sizeof(Params) == 400, "TaaParams shader ABI");
typedef struct { simd_float4 size, geometry, lower, upper; uint32_t mode; } Scene;

static void require(id value, NSError *error) {
	if (!value) { fprintf(stderr, "Metal: %s\n", error.localizedDescription.UTF8String); exit(1); }
}
static NSString *source(const char *path, bool gi) {
	NSError *error = nil;
	NSString *text = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:path] encoding:NSUTF8StringEncoding error:&error];
	require(text, error);
	// taa.metal as path-traced GI compiles it: MCOPT_GI, with ptgi_taa.metal where it is included
	NSString *include = @"#include \"ptgi_taa.metal\"";
	if (gi && [text containsString:include]) {
		NSString *helpers = [NSString stringWithContentsOfFile:[[[NSString stringWithUTF8String:path] stringByDeletingLastPathComponent]
			stringByAppendingPathComponent:@"ptgi_taa.metal"] encoding:NSUTF8StringEncoding error:&error];
		require(helpers, error);
		text = [@"#define MCOPT_GI\n" stringByAppendingString:[text stringByReplacingOccurrencesOfString:include withString:helpers]];
	}
	return text;
}
static id<MTLTexture> target(id<MTLDevice> device, MTLPixelFormat format, int width, int height) {
	MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
	desc.storageMode = MTLStorageModePrivate;
	desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	return [device newTextureWithDescriptor:desc];
}
// Resolve an actual stationary texture edge through taau_fs. Compressing the two colours
// makes their reds nearly identical. Loss of the red variance can then clip *all* channels.
static bool checkMomentContinuity(id<MTLDevice> device, id<MTLCommandQueue> queue, id<MTLLibrary> lib,
                                  MTLFunctionConstantValues *fc, bool gi) {
	NSError *error = nil;
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [lib newFunctionWithName:@"taa_vs"];
	pd.fragmentFunction = [lib newFunctionWithName:@"taau_fs" constantValues:fc error:&error];
	require(pd.fragmentFunction, error);
	pd.colorAttachments[0].pixelFormat = pd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
	id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:pd error:&error];
	require(pipeline, error);

	enum { side = 3 };
	MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
	                                                                              width:side height:side mipmapped:NO];
	desc.storageMode = MTLStorageModeShared;
	desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	id<MTLTexture> current = [device newTextureWithDescriptor:desc], resolved = [device newTextureWithDescriptor:desc];
	id<MTLTexture> depth = target(device, MTLPixelFormatDepth32Float, side, side);
	id<MTLTexture> history = [device newTextureWithDescriptor:desc];
	id<MTLTexture> historyDepth = target(device, MTLPixelFormatRGBA16Float, side, side);
	id<MTLTexture> zero = target(device, MTLPixelFormatRGBA16Float, side, side);
	id<MTLTexture> opaque = target(device, MTLPixelFormatR32Float, side, side);
	id<MTLTexture> nextDepth = [device newTextureWithDescriptor:desc];

	Params p = {0};
	p.invCur = p.prevVP = p.reproj = matrix_identity_float4x4;
	float distance = gi ? 1.f : 160.f;
	p.invCur.columns[3].w = 1.f / distance;
	p.prevVP.columns[3].w = distance;
	p.input = simd_make_float4(side, side, 0, 5);
	p.output = simd_make_float4(side, side, 1.f/side, 1.f/side);
	p.jitter = simd_make_float4(.32578125f, -.44685185f, 1, 1);
	p.blend = simd_make_float4(.12, 1.5, 80, -1);
	p.misc = simd_make_float4(1, 3, 0, 0);
	p.still = simd_make_float4(0, 1 / p.blend.x - 1, p.blend.x, 0);

	id<MTLCommandBuffer> setup = [queue commandBuffer];
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLTexture> fixed[] = {history, historyDepth, zero, opaque};
	MTLClearColor values[] = {MTLClearColorMake(.624,.338,.0826,16), MTLClearColorMake(distance,1,distance,distance),
	                          MTLClearColorMake(0,0,0,0), MTLClearColorMake(.5,0,0,0)};
	for (unsigned i = 0; i < 4; i++) {
		rp.colorAttachments[i].texture = fixed[i];
		rp.colorAttachments[i].loadAction = MTLLoadActionClear;
		rp.colorAttachments[i].storeAction = MTLStoreActionStore;
		rp.colorAttachments[i].clearColor = values[i];
	}
	rp.depthAttachment.texture = depth;
	rp.depthAttachment.loadAction = MTLLoadActionClear;
	rp.depthAttachment.storeAction = MTLStoreActionStore;
	rp.depthAttachment.clearDepth = .5;
	[[setup renderCommandEncoderWithDescriptor:rp] endEncoding];
	[setup commit];

	// Two adjacent representable red values, with both greens held constant.
	enum { redA, redB, distant, groundOff, groundOn, groundGlobal, groundMoving, groundBehind,
	       leafStill, leafMoving, smallParallax, largeParallax, dhNear, dhFar, sky, dhShore, dhMin, dhMax,
	       dhMiss, dhHold, dhOutline, dhChange, dhStop, dhStopBaseChange, dhStopChange, cases };
	simd_float4 result[cases];
	simd_half4 terraceDepth = {0};
	for (int test = 0; test < (gi ? distant : cases); test++) {
		float red = test == redA ? .6611328125f : .66162109375f;
		float alpha = 1;
		// Repeat the second patch with the reduced-scale still cycle enabled.
		p.still.x = test == distant ? .18f : 0.f;
		bool ground = test >= groundOff && test <= groundBehind;
		p.input.z = test == groundGlobal ? 1 : 0;
		p.ground.x = ground && test != groundOff && test != groundGlobal ? 1 : 0;
		if (ground) p.blend.w = test == groundMoving ? 0 : -1;
		if (test == leafStill || test == leafMoving) {
			// A leaf at 8 blocks replaces a far sample through a cutout. Only
			// the stationary camera may keep history across that depth jump.
			alpha = 2.02f;
			p.leaf[2].w = 1;
			p.invCur.columns[3].w = 1.f / 8;
			p.prevVP.columns[3].w = 8;
			p.blend.w = test == leafStill ? -1 : 0;
		}
		if (test == smallParallax || test == largeParallax) {
			// A step from 160 to 100 blocks. In the 3-pixel target the translations
			// below separate the layers by 0.09 and 0.45 pixels respectively.
			float tx = test == smallParallax ? 16.f : 80.f;
			p.leaf[2].w = 0;
			p.invCur.columns[2] = simd_make_float4(0, 0, 0, .02f);
			p.invCur.columns[3] = simd_make_float4(0, 0, 1, 0);
			p.prevVP.columns[2] = simd_make_float4(0, 0, 0, 1);
			p.prevVP.columns[3] = simd_make_float4(tx, 0, 50, 0);
			p.reproj = simd_mul(p.prevVP, p.invCur);
			p.blend.w = 0;
		}
		if (test == dhNear) {
			// DH leaves vanilla depth clear. Give the history a horizontal age
			// gradient so the resolved age reveals where the shader sampled it.
			rp.colorAttachments[0].texture = historyDepth;
			rp.colorAttachments[0].clearColor = MTLClearColorMake(65000,1,65000,65000);
			for (int i = 1; i < 4; i++) rp.colorAttachments[i].texture = nil;
			rp.depthAttachment.clearDepth = 0;
			id<MTLCommandBuffer> clear = [queue commandBuffer];
			[[clear renderCommandEncoderWithDescriptor:rp] endEncoding];
			[clear commit];
			[clear waitUntilCompleted];
			simd_half4 gradient[side * side];
			for (int k = 0; k < side * side; k++) gradient[k] = (simd_half4){.624, .338, .0826, 24 - 8 * (k % side)};
			[history replaceRegion:MTLRegionMake2D(0,0,side,side) mipmapLevel:0 withBytes:gradient bytesPerRow:side*sizeof(gradient[0])];
			// Off-axis ray (0,.75,1) has length 1.25. With both eye offsets
			// the net translation is 128, shifting 1 px at a distance of
			// 240 (view depth 192), 0.5 px at 480 and almost zero for sky.
			p.invCur.columns[3].w = 1.f / 8192;
			p.invCur.columns[3].y = .75f;
			p.invCur.columns[2].x = -32 * p.invCur.columns[2].w;
			p.invCur.columns[3].x = -32 * p.invCur.columns[3].w;
			p.prevVP.columns[2].y = -.75f;
			p.prevVP.columns[3].x = 160;
			p.reproj = simd_mul(p.prevVP, p.invCur);
		}
		if (test == dhNear || test == dhFar) alpha = -1.f / (test == dhNear ? 240 : 480);
		// Mode 1 marks coverage only. The two saturated mode-2 codes also lack a usable distance.
		if (test == dhShore) alpha = -1.f;
		if (test == dhMin) alpha = -1.f / 16;
		if (test == dhMax) alpha = -1.f / 16384;
		if (test >= dhMiss) {
			alpha = -1.f / 480;
			p.sharpen.y = .18f;
			p.still.w = test == dhMiss || test == dhStopBaseChange ? 0 : 1;
			// The same missed highlight just after walking stops. Keep the
			// history, but let a real lighting change through at rest too.
			if (test >= dhStop) {
				p.blend.w = -1;
				p.still.x = .18f;
			}
		}
		simd_half4 patch[side * side];
		for (int k = 0; k < side*side; k++) {
			patch[k] = k < side ? (simd_half4){red, .4325, .0801, alpha} : (simd_half4){.534, .1511, .0867, alpha};
			if (ground) {
				// A wide box around history. Only the nearest tap at (2,0) changes owner.
				patch[k] = k < side ? (simd_half4){1.5, .81, .20, 1.4375} : (simd_half4){.29, .16, .04, 1.4375};
				if (test == groundBehind && k == 2) patch[k].w = 1;
			}
			// A narrow lit step slipped between samples. A sky tap at the
			// silhouette or a large colour change should still reject history.
			if (test >= dhMiss) patch[k] = (simd_half4){.602, .305, .081, alpha};
			if (test == dhOutline && k == 0) patch[k].w = 1;
			if (test == dhChange || test >= dhStopBaseChange) patch[k] = (simd_half4){.05, .04, .03, alpha};
		}
		[current replaceRegion:MTLRegionMake2D(0,0,side,side) mipmapLevel:0 withBytes:patch bytesPerRow:side*sizeof(patch[0])];
		id<MTLCommandBuffer> cb = [queue commandBuffer];
		if (test == groundOff) {
			// Reversed Z. Restore the uniform depth before the following leaf cases.
			id<MTLTexture> near = target(device, MTLPixelFormatDepth32Float, 1, 1);
			MTLRenderPassDescriptor *one = [MTLRenderPassDescriptor renderPassDescriptor];
			one.depthAttachment.texture = near;
			one.depthAttachment.loadAction = MTLLoadActionClear;
			one.depthAttachment.storeAction = MTLStoreActionStore;
			one.depthAttachment.clearDepth = .75;
			[[cb renderCommandEncoderWithDescriptor:one] endEncoding];
			id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
			[blit copyFromTexture:near sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(1,1,1)
				toTexture:depth destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(2,0,0)];
			[blit endEncoding];
		}
		if (test == leafStill) [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
		MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
		pass.colorAttachments[0].texture = resolved;
		pass.colorAttachments[1].texture = nextDepth;
		for (unsigned i = 0; i < 2; i++) {
			pass.colorAttachments[i].loadAction = MTLLoadActionDontCare;
			pass.colorAttachments[i].storeAction = MTLStoreActionStore;
		}
		id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
		[enc setRenderPipelineState:pipeline];
		simd_float4 exposure = {1,0,1,0};
		simd_uint4 empty[1 + 3 * 32] = {0}; // TaaMovers.count + boxes; model table starts empty.
		[enc setFragmentBytes:&p length:sizeof p atIndex:0];
		[enc setFragmentBytes:&exposure length:sizeof exposure atIndex:1];
		[enc setFragmentBytes:empty length:sizeof empty atIndex:2];
		for (unsigned i = 3; i <= 6; i++) [enc setFragmentBytes:empty length:sizeof empty[0] atIndex:i];
		id<MTLTexture> inputs[] = {current, depth, history, historyDepth, zero, zero, opaque, zero};
		[enc setFragmentTextures:inputs withRange:NSMakeRange(0,8)];
		[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[enc endEncoding];
		[cb commit];
		[cb waitUntilCompleted];
		if (cb.error) { fprintf(stderr, "%s\n", cb.error.description.UTF8String); return false; }
		simd_half4 sample;
		[resolved getBytes:&sample bytesPerRow:sizeof sample fromRegion:MTLRegionMake2D(1,1,1,1) mipmapLevel:0];
		result[test] = simd_make_float4(sample.x, sample.y, sample.z, sample.w);
		if (test == smallParallax) {
			[nextDepth getBytes:&terraceDepth bytesPerRow:sizeof terraceDepth fromRegion:MTLRegionMake2D(1,1,1,1) mipmapLevel:0];
		}
	}

	// In double precision, compression, 3x3 Gaussian reconstruction and history clipping
	// give green .33152378 and .33152354. Allow the ordinary FP16 rounding of the resolve.
	const float expectedGreen = .331524f;
	bool plausible = fabsf(result[redA].y - expectedGreen) < .004f && fabsf(result[redB].y - expectedGreen) < .004f;
	float delta = simd_reduce_max(simd_abs(result[redB].xyz - result[redA].xyz));
	bool ok = plausible && result[redA].w == 17 && result[redB].w == 17 && delta < .004f;
	printf("%s %s stationary colour edge: resolved green %.6f, %.6f, max RGB step %.6f\n",
	       ok ? "OK" : "FAIL", gi ? "GI" : "standard", result[redA].y, result[redB].y, delta);
	if (!gi) {
		// At 160 blocks the new sample should move the settled green about half
		// as far from history (.338) as the same sample with the cycle disabled.
		float ratio = (.338f - result[distant].y) / (.338f - result[redB].y);
		bool steady = ratio > .4f && ratio < .6f && result[distant].w == 17;
		printf("%s distant edge response %.3f\n", steady ? "OK" : "FAIL", ratio);
		bool local = fabsf(result[groundOn].x - result[groundOff].x) > .002f &&
			result[groundOn].x == result[groundGlobal].x && result[groundOff].x == result[groundBehind].x &&
			fabsf(result[groundMoving].x - result[groundOff].x) < .001f;
		printf("%s ground hold red: off %.5f, local %.5f, global %.5f, moving %.5f, occluded %.5f\n",
			local ? "OK" : "FAIL", result[groundOff].x, result[groundOn].x, result[groundGlobal].x,
			result[groundMoving].x, result[groundBehind].x);
		ok &= local;
		bool leaf = result[leafStill].w == 17 && result[leafMoving].w == 1;
		printf("%s leaf history age: still %.1f, moving %.1f\n", leaf ? "OK" : "FAIL", result[leafStill].w, result[leafMoving].w);
		bool parallax = result[smallParallax].w == 17 && result[largeParallax].w == 1;
		printf("%s terrace history age: small parallax %.1f, large %.1f\n", parallax ? "OK" : "FAIL",
		       result[smallParallax].w, result[largeParallax].w);
		// Keep the colour history, but never carry the old 160-block terrace into the depth used for haze.
		bool singleLayer = terraceDepth.x == 100 && terraceDepth.y == 1 && terraceDepth.z == 100 && terraceDepth.w == 100;
		printf("%s small parallax depth: nearest %.1f, weight %.3f, layers %.1f/%.1f\n", singleLayer ? "OK" : "FAIL",
		       (float)terraceDepth.x, (float)terraceDepth.y, (float)terraceDepth.z, (float)terraceDepth.w);
		bool reprojection = fabsf(result[dhNear].w - 9) < .1f && fabsf(result[dhFar].w - 13) < .1f && result[sky].w > 16.5f;
		printf("%s DH history age: 240 blocks %.2f, 480 blocks %.2f, sky %.2f\n", reprojection ? "OK" : "FAIL",
		       result[dhNear].w, result[dhFar].w, result[sky].w);
		// A mistaken one-block reprojection leaves the target and resets history age to 1.
		bool noDepth = result[dhShore].w == result[sky].w && result[dhMin].w == result[sky].w && result[dhMax].w == result[sky].w;
		printf("%s DH fallback age: shore %.2f, 16 blocks %.2f, 16384 blocks %.2f, sky %.2f\n", noDepth ? "OK" : "FAIL",
		       result[dhShore].w, result[dhMin].w, result[dhMax].w, result[sky].w);
		bool coverage = result[dhHold].y > result[dhMiss].y + .01f
			&& fabsf(result[dhOutline].y - result[dhMiss].y) < .002f && result[dhChange].y < .042f;
		printf("%s DH missed step: baseline %.4f, held %.4f, outline %.4f, change %.4f\n", coverage ? "OK" : "FAIL",
		       result[dhMiss].y, result[dhHold].y, result[dhOutline].y, result[dhChange].y);
		bool stop = fabsf(result[dhStop].y - result[dhHold].y) < .003f && result[dhStopChange].y < .045f
			&& fabsf(result[dhStopChange].y - result[dhStopBaseChange].y) < .001f;
		printf("%s DH stop: moving %.4f, still %.4f, changed %.4f\n", stop ? "OK" : "FAIL",
		       result[dhHold].y, result[dhStop].y, result[dhStopChange].y);
		ok &= steady && leaf && parallax && singleLayer && reprojection && noDepth && coverage && stop;
	}
	return ok;
}

static float halton(int n, int base) {
	float result = 0, step = 1;
	for (; n > 0; n /= base) { step /= base; result += step * (n % base); }
	return result;
}

int main(int argc, char **argv) {
	if (argc != 3) return 2;
	@autoreleasepool {
		id<MTLDevice> device = MTLCreateSystemDefaultDevice();
		id<MTLCommandQueue> queue = [device newCommandQueue];
		NSError *error = nil;
		MTLCompileOptions *options = [MTLCompileOptions new];
		options.languageVersion = MTLLanguageVersion3_0;
		options.mathMode = MTLMathModeFast;
		bool momentsOnly = !strcmp(argv[2], "moments");
		options.preprocessorMacros = @{@"TAA_LINEAR_HISTORY": @1}; // Default ShadeTaa history format.
		MTLFunctionConstantValues *fc = [MTLFunctionConstantValues new];
		bool enabled = true;
		[fc setConstantValue:&enabled type:MTLDataTypeBool atIndex:0];
		if (momentsOnly) {
			options.preprocessorMacros = @{@"TAA_LINEAR_HISTORY": @1, @"TAA_DH_SKY": @250};
			// The ordinary HDR resolve has no GI helper functions or crease constant.
			id<MTLLibrary> standard = [device newLibraryWithSource:source(argv[1], false) options:options error:&error];
			require(standard, error);
			if (!checkMomentContinuity(device, queue, standard, fc, false)) return 1;
		}
		NSString *shader = source(argv[1], true);
		if (!momentsOnly) shader = [NSString stringWithFormat:@"%@\n%@", shader, source(argv[2], true)];
		id<MTLLibrary> lib = [device newLibraryWithSource:shader options:options error:&error];
		require(lib, error);
		[fc setConstantValue:&enabled type:MTLDataTypeBool atIndex:2];
		if (!checkMomentContinuity(device, queue, lib, fc, true)) return 1;
		if (momentsOnly) return 0;
		id<MTLFunction> check = [lib newFunctionWithName:@"crease_read" constantValues:fc error:&error];
		require(check, error);
		id<MTLComputePipelineState> compute = [device newComputePipelineStateWithFunction:check error:&error];
		require(compute, error);
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"taa_vs"];
		pd.fragmentFunction = [lib newFunctionWithName:@"crease_scene"];
		pd.colorAttachments[0].pixelFormat = pd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
		pd.colorAttachments[2].pixelFormat = MTLPixelFormatR32Float;
		pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
		id<MTLRenderPipelineState> raster = [device newRenderPipelineStateWithDescriptor:pd error:&error];
		require(raster, error);
		MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
		dd.depthCompareFunction = MTLCompareFunctionAlways;
		dd.depthWriteEnabled = YES;
		id<MTLDepthStencilState> depthState = [device newDepthStencilStateWithDescriptor:dd];
		enum { width = 48, height = 32, outWidth = width * 2, outHeight = height * 2 };
		id<MTLTexture> color = target(device, MTLPixelFormatRGBA16Float, width, height);
		id<MTLTexture> guide = target(device, MTLPixelFormatRGBA16Float, width, height);
		id<MTLTexture> opaque = target(device, MTLPixelFormatR32Float, width, height);
		id<MTLTexture> depth = target(device, MTLPixelFormatDepth32Float, width, height);
		id<MTLBuffer> output = [device newBufferWithLength:outWidth * outHeight * sizeof(simd_float4) options:MTLResourceStorageModeShared];
		for (int scenario = 0; scenario < 26; scenario++) {
			int test = scenario >= 24 ? scenario - 12 : scenario % 12;
			bool modeled = scenario >= 12;
			// Exercise both dense and indexed immutable cells, including a model ID beyond 16 bits.
			uint32_t first = test == 8 ? 65537 : 0, count = test == 1 || test == 12 ? 2 : 1, tableSize = (test & 1) ? 4 : 0;
			uint32_t cellWords[4 + 4 + 36] = {tableSize};
			simd_float4 entry[9] = {};
			entry[0].w = test == 2 ? 0 : 2;
			entry[1].z = test == 13 ? -8 : -(float)(first + 1);
			entry[1].w = count;
			memcpy(cellWords + 4 + tableSize, entry, sizeof entry);
			uint32_t total = first + count;
			id<MTLBuffer> registry = [device newBufferWithLength:16 + total * 16 options:MTLResourceStorageModeShared];
			uint32_t *header = registry.contents;
			header[0] = total;
			uint16_t front[8] = {lroundf(.505f*32768), lroundf(.12f*32768), lroundf(.65f*32768),
			                     lroundf(.85f*32768), lroundf(.88f*32768), lroundf(.65f*32768), 4, 0};
			uint16_t *records = (uint16_t *)(header + 4) + 8*first;
			for (uint32_t i = 0; i < count; i++) memcpy(records + 8*i, front, sizeof front);
			if (test == 12) records[8+6] |= 8; // coplanar cutout over an otherwise opaque silhouette
			int accepted = 0, mixed = 0, covered = 0;
			float maxError = 0;
			for (int phase = 1; phase <= 23; phase++) @autoreleasepool {
				Scene s = {0};
				s.size = simd_make_float4(width, height, outWidth, outHeight);
				s.geometry = simd_make_float4(test == 9 ? .073f : test == 10 ? .22f : 0, 16.227f, 0, 0);
				s.mode = (modeled ? 16u : 0u) | (test < 8 ? test : 0);
				s.lower = test == 11 ? simd_make_float4(.68,.025,.01,1) : simd_make_float4(.03,.05,.07,1);
				s.upper = test == 8 ? simd_make_float4(.02,.07,.88,1) : simd_make_float4(.61,.4,.2,1);
				Params p = {0};
				p.invCur = (simd_float4x4){{simd_make_float4(1, -s.geometry.x*.35f*width/height, 0, 0),
					simd_make_float4(0,.25f,-.1f,0), simd_make_float4(0,1,1,0), simd_make_float4(0,0,0,1)}};
				if (modeled) p.invCur = (simd_float4x4){{simd_make_float4(.25f,0,0,0), simd_make_float4(-.25f*s.geometry.x*height/width,.25f,0,0),
					simd_make_float4(0,0,1,0), simd_make_float4(.5f,.5f,0,1)}};
				p.input = simd_make_float4(width, height, 0, 5);
				p.output = simd_make_float4(outWidth, outHeight, 1.f/outWidth, 1.f/outHeight);
				p.jitter = simd_make_float4(halton(phase, 2)-.5f, halton(phase, 3)-.5f, .5f, .5f);
				id<MTLCommandBuffer> cb = [queue commandBuffer];
				MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
				id<MTLTexture> attachments[] = {color, guide, opaque};
				for (int i = 0; i < 3; i++) {
					rp.colorAttachments[i].texture = attachments[i];
					rp.colorAttachments[i].loadAction = MTLLoadActionDontCare;
					rp.colorAttachments[i].storeAction = MTLStoreActionStore;
				}
				rp.depthAttachment.texture = depth;
				rp.depthAttachment.loadAction = MTLLoadActionDontCare;
				rp.depthAttachment.storeAction = MTLStoreActionStore;
				id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:rp];
				[render setRenderPipelineState:raster];
				[render setDepthStencilState:depthState];
				[render setFragmentBytes:&p length:sizeof p atIndex:0];
				[render setFragmentBytes:&s length:sizeof s atIndex:1];
				[render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
				[render endEncoding];
				id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
				[encoder setComputePipelineState:compute];
				[encoder setBytes:&p length:sizeof p atIndex:0];
				[encoder setBuffer:output offset:0 atIndex:1];
				[encoder setBytes:cellWords length:sizeof cellWords atIndex:2];
				[encoder setBuffer:registry offset:0 atIndex:3];
				[encoder setBytes:&s.mode length:sizeof s.mode atIndex:4];
				[encoder setTexture:color atIndex:0];
				[encoder setTexture:depth atIndex:1];
				[encoder setTexture:guide atIndex:2];
				[encoder setTexture:opaque atIndex:3];
				[encoder dispatchThreads:MTLSizeMake(outWidth,outHeight,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
				[encoder endEncoding];
				[cb commit];
				[cb waitUntilCompleted];
				if (cb.error) { fprintf(stderr, "%s\n", cb.error.description.UTF8String); return 1; }
				const simd_float4 *samples = output.contents;
				for (int y = 0; y < outHeight; y++) for (int x = 8; x < outWidth - 8; x++) {
					if (modeled && (y < 8 || y >= outHeight - 8)) continue;
					// Independent quadrature over the exact physical box footprint.
					float fraction = 0;
					for (int i = 0; i < 32; i++) {
						float line = s.geometry.y + s.geometry.x * ((x + (i+.5f)/32) * .5f - width*.5f);
						float partial = modeled ? outWidth*.51f + s.geometry.x * (y + (i+.5f)/32 - outHeight*.5f) - x : 2*line - y;
						fraction += fminf(1, fmaxf(0, partial)) / 32;
					}
					bool partial = fraction > .001f && fraction < .999f;
					mixed += partial;
					simd_float4 sample = samples[y*outWidth + x];
					if (sample.w < 0) { fprintf(stderr, "Rejected reconstruction wrote the output\n"); return 1; }
					if (!sample.w) continue;
					accepted++;
					covered += partial;
					for (int k = 0; k < 3; k++) {
						float truth = s.upper[k] + fraction * (s.lower[k] - s.upper[k]);
						maxError = fmaxf(maxError, fabsf(sample[k] - truth));
					}
				}
			}
			bool eligible = test == 0 || test == 8 || test == 9 || test == 11;
			// A tilted mesh may match the unmixed neighbouring face. Its mixed pixels must fall back.
			bool ok = eligible ? covered > .80f*mixed && maxError < .0015f : !modeled && test == 2 ? covered == 0 && maxError < .0015f : accepted == 0;
			printf("%s crease case %d: %d/%d mixed samples, maximum linear RGB error %.6g\n", ok ? "OK" : "FAIL", scenario, covered, mixed, maxError);
			if (!ok) return 1;
		}
		return 0;
	}
}
