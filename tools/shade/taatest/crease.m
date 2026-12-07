// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
// Headless M4-compatible check of the production two-plane reconstruction, using a real Depth32Float raster.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>
#include <math.h>
#include <stdio.h>

typedef struct {
	simd_float4x4 invCur, prevVP;
	simd_float4 row, input, output, jitter, blend, misc, sharpen;
	simd_float4x4 reproj;
	simd_float4 leaf[3];
	simd_float4 still; // TaaParams.still: (0, 1 / blend.x - 1, blend.x, 0) is the still cycle off, as the game packs it then
} Params;
_Static_assert(sizeof(Params) == 368, "TaaParams shader ABI");
typedef struct { simd_float4 size, geometry, lower, upper; uint32_t mode; } Scene;

static void require(id value, NSError *error) {
	if (!value) { fprintf(stderr, "Metal: %s\n", error.localizedDescription.UTF8String); exit(1); }
}
static NSString *source(const char *path) {
	NSError *error = nil;
	NSString *text = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:path] encoding:NSUTF8StringEncoding error:&error];
	require(text, error);
	// taa.metal as path-traced GI compiles it: MCOPT_GI, with ptgi_taa.metal where it is included
	NSString *include = @"#include \"ptgi_taa.metal\"";
	if ([text containsString:include]) {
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
                                  MTLFunctionConstantValues *fc) {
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
	id<MTLTexture> history = target(device, MTLPixelFormatRGBA16Float, side, side);
	id<MTLTexture> historyDepth = target(device, MTLPixelFormatRGBA16Float, side, side);
	id<MTLTexture> zero = target(device, MTLPixelFormatRGBA16Float, side, side);
	id<MTLTexture> opaque = target(device, MTLPixelFormatR32Float, side, side);
	id<MTLTexture> nextDepth = target(device, MTLPixelFormatRGBA16Float, side, side);

	Params p = {0};
	p.invCur = p.prevVP = p.reproj = matrix_identity_float4x4;
	p.row.w = 1;
	p.input = simd_make_float4(side, side, 0, 5);
	p.output = simd_make_float4(side, side, 1.f/side, 1.f/side);
	p.jitter = simd_make_float4(.32578125f, -.44685185f, 1, 1);
	p.blend = simd_make_float4(.12, 1.5, 80, -1);
	p.misc = simd_make_float4(1, 3, 0, 0);
	p.still = simd_make_float4(0, 1 / p.blend.x - 1, p.blend.x, 0);

	id<MTLCommandBuffer> setup = [queue commandBuffer];
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLTexture> fixed[] = {history, historyDepth, zero, opaque};
	MTLClearColor values[] = {MTLClearColorMake(.624,.338,.0826,16), MTLClearColorMake(1,1,1,1),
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
	const float upperRed[] = {.6611328125f, .66162109375f};
	simd_float4 result[2];
	for (int test = 0; test < 2; test++) {
		simd_half4 patch[side * side];
		for (int k = 0; k < side*side; k++) {
			patch[k] = k < side ? (simd_half4){upperRed[test], .4325, .0801, 1} : (simd_half4){.534, .1511, .0867, 1};
		}
		[current replaceRegion:MTLRegionMake2D(0,0,side,side) mipmapLevel:0 withBytes:patch bytesPerRow:side*sizeof(patch[0])];
		id<MTLCommandBuffer> cb = [queue commandBuffer];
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
		for (unsigned i = 3; i <= 5; i++) [enc setFragmentBytes:empty length:sizeof empty[0] atIndex:i];
		id<MTLTexture> inputs[] = {current, depth, history, historyDepth, zero, zero, opaque};
		[enc setFragmentTextures:inputs withRange:NSMakeRange(0,7)];
		[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[enc endEncoding];
		[cb commit];
		[cb waitUntilCompleted];
		if (cb.error) { fprintf(stderr, "%s\n", cb.error.description.UTF8String); return false; }
		simd_half4 sample;
		[resolved getBytes:&sample bytesPerRow:sizeof sample fromRegion:MTLRegionMake2D(1,1,1,1) mipmapLevel:0];
		result[test] = simd_make_float4(sample.x, sample.y, sample.z, sample.w);
	}

	// In double precision, compression, 3x3 Gaussian reconstruction and history clipping
	// give green .33152378 and .33152354. Allow the ordinary FP16 rounding of the resolve.
	const float expectedGreen = .331524f;
	bool plausible = fabsf(result[0].y - expectedGreen) < .004f && fabsf(result[1].y - expectedGreen) < .004f;
	float delta = simd_reduce_max(simd_abs(result[1].xyz - result[0].xyz));
	bool ok = plausible && result[0].w == 17 && result[1].w == 17 && delta < .004f;
	printf("%s stationary colour edge: resolved green %.6f, %.6f, max RGB step %.6f\n",
	       ok ? "OK" : "FAIL", result[0].y, result[1].y, delta);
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
		NSString *shader = momentsOnly ? source(argv[1]) : [NSString stringWithFormat:@"%@\n%@", source(argv[1]), source(argv[2])];
		options.preprocessorMacros = @{@"TAA_LINEAR_HISTORY": @1}; // Default ShadeTaa history format.
		id<MTLLibrary> lib = [device newLibraryWithSource:shader options:options error:&error];
		require(lib, error);
		MTLFunctionConstantValues *fc = [MTLFunctionConstantValues new];
		bool enabled = true;
		[fc setConstantValue:&enabled type:MTLDataTypeBool atIndex:0];
		[fc setConstantValue:&enabled type:MTLDataTypeBool atIndex:2];
		if (!checkMomentContinuity(device, queue, lib, fc)) return 1;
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
