// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// The black hole preview's host (run.sh builds and runs it): compiles the assembled MSL, renders one PNG per call, and with
// TIME=1 prints the kernel's GPU time (median of 9) with the hole alone over a flat background. Usage: preview SOURCE.metal OUT.png W H shadowR gain time fovDeg exposure aimDeg
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdlib.h>

typedef struct { float shadowR, gain, time, fovY, exposure, aimOffset; uint32_t w, h, noBackground; } PreviewParams;

static int cmp(const void *a, const void *b) { double x = *(const double *) a, y = *(const double *) b; return x < y ? -1 : x > y; }

int main(int argc, const char **argv) {
	@autoreleasepool {
		if (argc < 11) { fprintf(stderr, "usage: preview SOURCE.metal OUT.png W H shadowR gain time fovDeg exposure aimDeg\n"); return 2; }
		NSString *src = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
		PreviewParams p = {(float) atof(argv[5]), (float) atof(argv[6]), (float) atof(argv[7]), (float) (atof(argv[8]) * M_PI / 180.0),
			(float) atof(argv[9]), (float) (atof(argv[10]) * M_PI / 180.0), (uint32_t) atoi(argv[3]), (uint32_t) atoi(argv[4]), getenv("TIME") ? 1u : 0u};
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		NSError *err = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
		if (!lib) { fprintf(stderr, "compile: %s\n", err.localizedDescription.UTF8String); return 1; }
		id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"bh_preview"] error:&err];
		if (!ps) { fprintf(stderr, "pipeline: %s\n", err.localizedDescription.UTF8String); return 1; }
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:p.w height:p.h mipmapped:NO];
		td.usage = MTLTextureUsageShaderWrite;
		td.storageMode = MTLStorageModeShared;
		id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
		id<MTLCommandQueue> q = [dev newCommandQueue];
		int runs = getenv("TIME") ? 9 : 1;
		double ms[9];
		for (int i = 0; i < runs; i++) {
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
			[enc setComputePipelineState:ps];
			[enc setTexture:tex atIndex:0];
			[enc setBytes:&p length:sizeof p atIndex:0];
			[enc dispatchThreads:MTLSizeMake(p.w, p.h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
			[enc endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			ms[i] = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
		}
		if (runs > 1) {
			qsort(ms, runs, sizeof ms[0], cmp);
			printf("%s: %ux%u shadow %.4f rad: %.3f ms (median of %d)\n", argv[2], p.w, p.h, p.shadowR, ms[runs / 2], runs);
		}
		size_t row = p.w * 4;
		uint8_t *px = malloc(row * p.h);
		[tex getBytes:px bytesPerRow:row fromRegion:MTLRegionMake2D(0, 0, p.w, p.h) mipmapLevel:0];
		CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		CGContextRef ctx = CGBitmapContextCreate(px, p.w, p.h, 8, row, cs, (CGBitmapInfo) kCGImageAlphaNoneSkipLast);
		CGImageRef img = CGBitmapContextCreateImage(ctx);
		CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[2])], CFSTR("public.png"), 1, NULL);
		CGImageDestinationAddImage(d, img, NULL);
		CGImageDestinationFinalize(d);
		return 0;
	}
}
