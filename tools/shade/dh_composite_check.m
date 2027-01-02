// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
// Run the 26.4 DH fragment on one pixel. The test triangle supplies the generated vertex stage's locn0 interface.
#include "look_size.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>

typedef struct {
	float inverse[16], start, end;
	uint32_t fade, reverse, zeroToOne, coverageAlpha, padding[2];
} Composite;
_Static_assert(sizeof(Composite) == 96, "DH std140 size");

static id<MTLTexture> texture(id<MTLDevice> dev, MTLPixelFormat format) {
	MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:1 height:1 mipmapped:NO];
	desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	desc.storageMode = format == MTLPixelFormatDepth32Float ? MTLStorageModePrivate : MTLStorageModeShared;
	return [dev newTextureWithDescriptor:desc];
}

int main(int argc, const char **argv) {
	@autoreleasepool {
		if (argc != 5) {
			fprintf(stderr, "usage: dh_composite_check FILE UNIFORM_SLOT COLOR_SLOT DEPTH_SLOT\n");
			return 2;
		}
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { NSLog(@"FAIL no Metal device"); return 1; }
		NSError *error = nil;
		NSString *src = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&error];
		if (!src) { NSLog(@"FAIL reading DH shader %@", error); return 1; }
		src = [src stringByAppendingString:
			@"\nstruct TestOut { float4 p [[position]]; float2 uv [[user(locn0)]]; };\n"
			@"vertex TestOut testVertex(uint i [[vertex_id]], constant float &farZ [[buffer(0)]]) {\n"
			@"  float2 p = float2(i == 1 ? 3 : -1, i == 2 ? 3 : -1);\n"
			@"  return {float4(p, farZ, 1), float2(0.5)}; }\n"];
		MTLCompileOptions *options = [MTLCompileOptions new];
		options.languageVersion = MTLLanguageVersion3_0;
		options.mathMode = MTLMathModeFast;
		id<MTLLibrary> lib = [dev newLibraryWithSource:src options:options error:&error];
		if (!lib) { NSLog(@"FAIL DH shader %@", error); return 1; }
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"testVertex"];
		pd.fragmentFunction = [lib newFunctionWithName:@"main0"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
		pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
		id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
		if (!pso) { NSLog(@"FAIL DH pipeline %@", error); return 1; }

		MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
		ds.depthCompareFunction = MTLCompareFunctionGreaterEqual;
		id<MTLDepthStencilState> reverse = [dev newDepthStencilStateWithDescriptor:ds];
		ds.depthCompareFunction = MTLCompareFunctionLessEqual;
		id<MTLDepthStencilState> forward = [dev newDepthStencilStateWithDescriptor:ds];
		id<MTLCommandQueue> queue = [dev newCommandQueue];
		id<MTLTexture> color = texture(dev, MTLPixelFormatRGBA8Unorm), depth = texture(dev, MTLPixelFormatDepth32Float);
		id<MTLTexture> dst = texture(dev, MTLPixelFormatRGBA16Float), world = texture(dev, MTLPixelFormatDepth32Float);
		MTLRegion one = MTLRegionMake2D(0, 0, 1, 1);
		uint8_t pixel[] = {128, 128, 128, 0}; // even alpha-zero water owns a ray when DH AA is off
		// Identity grade and Lottes x / (1 + x/2): middle grey decodes to a known radiance.
		float look[SHADE_LOOK_FLOATS] = {0};
		for (int i = 0; i < 3; i++) look[368/4+i] = look[912/4+5*i] = look[960/4+5*i] = 1;
		look[384/4] = look[388/4] = look[396/4] = look[412/4] = 1;
		look[392/4] = 0.5;
		float y = powf((128/255.f + 0.055f) / 1.055f, 2.4f);
		float radiance = y / (1 - y / 2);
		// Synthetic homogeneous point: (0, 0, scale * ndc.z, w). The clear has a distinct HDR alpha.
		struct Case { const char *name; int rev, zero, mode, fade, aa; float z, scale, w, keep, alpha; uint8_t coverage; bool occluded, shore, leaf; float dstAlpha; } cases[] = {
			{"reverse sky", 1,1,2,0,0, 0,100,1, 0,0.75, 0,false},
			{"forward sky", 0,1,2,0,0, 1,100,1, 0,0.75, 0,false},
			{"reverse 0..1", 1,1,2,0,0, 0.25,652,1, 1,-1.f/163, 0,false},
			{"forward -1..1", 0,0,2,0,0, 0.25,652,1, 1,-1.f/326, 0,false},
			{"fade start", 1,1,2,1,0, 0.5,200,1, 1,-1.f/100, 0,false},
			{"fade edge", 0,1,2,1,0, 0.5,300,1, 0.5,0.75, 0,false},
			{"fade end", 1,1,2,1,0, 0.5,400,1, 0,0.75, 0,false},
			{"shore disabled", 1,1,1,0,0, 0.5,400,1, 1,0.75, 0,false},
			{"shore full", 1,1,1,0,0, 0.5,400,1, 1,-1, 0,false, .shore=true},
			{"shore fade", 0,1,1,1,0, 0.5,300,1, 0.5,0.75, 0,false, .shore=true},
			{"shore partial AA", 1,1,1,0,1, 0.5,400,1, 128.f/255,0.75, 128,false, .shore=true},
			{"shore full AA", 1,1,1,0,1, 0.5,400,1, 1,0.75, 255,false, .shore=true},
			{"shore leaf", 0,1,1,0,0, 0.5,400,1, 1,2, 0,false, .shore=true, .leaf=true},
			{"shore plant", 0,1,1,0,0, 0.5,400,1, 1,1.4375f, 0,false, .shore=true, .dstAlpha=1.4375f},
			{"shore sky", 1,1,1,0,0, 0,400,1, 0,0.75, 0,false, .shore=true},
			{"shore with TAA depth", 1,1,2,0,0, 0.5,400,1, 1,-1.f/200, 0,false, .shore=true},
			{"no DH coverage", 1,1,2,0,1, 0.5,400,1, 0,0.75, 0,false},
			{"partial coverage", 1,1,2,0,1, 0.5,400,1, 128.f/255,0.75, 128,false},
			{"AA with fade", 0,1,2,1,1, 0.5,300,1, 64.f/255,0.75, 128,false},
			{"reverse occlusion", 1,1,2,0,0, 0.5,400,1, 0,0.75, 0,true},
			{"forward occlusion", 0,1,2,0,0, 0.5,400,1, 0,0.75, 0,true},
			{"near clamp", 1,1,2,0,0, 0.5,2,1, 1,-1.f/16, 0,false},
			{"far clamp", 0,1,2,0,0, 0.5,65536,1, 1,-1.f/16384, 0,false},
			{"zero w", 1,1,2,0,0, 0.5,200,0, 1,0.75, 0,false},
			{"nonfinite w", 1,1,2,0,0, 0.5,200,NAN, 1,0.75, 0,false},
			{"nonfinite distance", 0,1,2,0,0, 0.5,INFINITY,1, 1,0.75, 0,false},
		};
		int count = sizeof(cases)/sizeof(cases[0]);
		for (int i = 0; i < count; i++) {
			struct Case t = cases[i];
			pixel[3] = t.coverage;
			[color replaceRegion:one mipmapLevel:0 withBytes:pixel bytesPerRow:4];
			Composite u = {.start=100, .end=200, .fade=t.fade, .reverse=t.rev, .zeroToOne=t.zero, .coverageAlpha=t.aa};
			u.inverse[10] = t.scale;
			u.inverse[15] = t.w;
			look[564/4] = t.mode;
			look[1044/4] = t.shore ? 2 * 4 : 0; // user1.y packs SHADE_DH_SHORE above the SSR bit.
			id<MTLCommandBuffer> cb = [queue commandBuffer];
			MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
			pass.depthAttachment.texture = depth;
			pass.depthAttachment.loadAction = MTLLoadActionClear;
			pass.depthAttachment.storeAction = MTLStoreActionStore;
			pass.depthAttachment.clearDepth = t.z;
			[[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
			// Exercise the far-plane depth test separately from sampling DH's own depth.
			float farZ = t.rev ? 0 : 1;
			pass.depthAttachment.texture = world;
			pass.depthAttachment.clearDepth = t.occluded ? 0.5 : farZ;
			pass.colorAttachments[0].texture = dst;
			pass.colorAttachments[0].loadAction = MTLLoadActionClear;
			pass.colorAttachments[0].storeAction = MTLStoreActionStore;
			pass.colorAttachments[0].clearColor = MTLClearColorMake(2, 2, 2, t.dstAlpha != 0 ? t.dstAlpha : (t.leaf ? 2 : 0.75));
			id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
			[enc setRenderPipelineState:pso];
			[enc setDepthStencilState:t.rev ? reverse : forward];
			[enc setVertexBytes:&farZ length:sizeof(farZ) atIndex:0];
			[enc setFragmentBytes:look length:sizeof(look) atIndex:17];
			[enc setFragmentBytes:&u length:sizeof(u) atIndex:atoi(argv[2])];
			[enc setFragmentTexture:color atIndex:atoi(argv[3])];
			[enc setFragmentTexture:depth atIndex:atoi(argv[4])];
			[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[enc endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			if (cb.error) { NSLog(@"FAIL DH draw %@", cb.error); return 1; }
			_Float16 got[4];
			[dst getBytes:got bytesPerRow:8 fromRegion:one mipmapLevel:0];
			float expected = 2 + (radiance - 2) * t.keep;
			if (!(fabsf(got[0] - expected) < 0.002f && fabsf(got[3] - t.alpha) <= 0.001f * fabsf(t.alpha))) {
				printf("FAIL %s %s: red/alpha %g %g expected %g %g\n", argv[1], t.name, (double)got[0], (double)got[3], expected, t.alpha);
				return 1;
			}
		}
		printf("OK   %s (%d RGBA16F blend and depth checks)\n", argv[1], count);
	}
	return 0;
}
