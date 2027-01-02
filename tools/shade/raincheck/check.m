// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include "../look_size.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>

static void ok(BOOL b, NSString *s) {
	if (!b) {
		fprintf(stderr, "FAIL %s\n", s.UTF8String);
		exit(1);
	}
}

enum { Samples = 160, LegacyScenes = 7, Styles = 3, LookBytes = SHADE_LOOK_BYTES };

int main(int argc, const char **argv) {
	@autoreleasepool {
		ok(argc == 4, @"usage: check source-dir probe.metal fixture-dir");
		NSError *err = nil;
		id<MTLDevice> d = MTLCreateSystemDefaultDevice();
		ok(d != nil, @"GPU unavailable");
		id<MTLCommandQueue> q = [d newCommandQueue];
		NSString *dir = @(argv[1]), *fd = @(argv[3]);
		NSString *probe = [NSString stringWithContentsOfFile:@(argv[2]) encoding:NSUTF8StringEncoding error:&err];
		ok(probe != nil, err.description);
		NSData *ff = [NSData dataWithContentsOfFile:[fd stringByAppendingPathComponent:@"noon_up.frame"]];
		NSData *ll = [NSData dataWithContentsOfFile:[fd stringByAppendingPathComponent:@"noon_up.look"]];
		ok(ff.length >= 1024 && ll.length >= 1088 && ll.length <= LookBytes, @"fixture sizes");
		float before[LegacyScenes][Samples * 4], unlit[Samples * 4];
		int cases = 0;
		for (int lite = 0; lite < 2; lite++) for (int version = 0; version < 2; version++) {
			NSString *src = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:version ? @"after.metal" : @"before.metal"]
				encoding:NSUTF8StringEncoding error:&err];
			ok(src != nil, err.description);
			// Supply the new vertex varying through two otherwise unused snow-line coordinates in the compute probe.
			NSString *column = version ? @"#define shadeWeather3(...) shadeWeather3(__VA_ARGS__, f.wxLine.xy)" : @"";
			src = [NSString stringWithFormat:@"#define MCOPT_HDR\n%@%@\n%@\n%@", lite ? @"#define SHADE_WX_LITE\n" : @"", src, column, probe];
			MTLCompileOptions *opt = [MTLCompileOptions new];
			opt.languageVersion = MTLLanguageVersion3_0;
			id<MTLLibrary> lib = [d newLibraryWithSource:src options:opt error:&err];
			ok(lib != nil, err.description);
			id<MTLComputePipelineState> p = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"rain_probe"] error:&err];
			ok(p != nil, err.description);
			MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:1 height:1 mipmapped:NO];
			td.usage = MTLTextureUsageShaderRead;
			td.storageMode = MTLStorageModeShared;
			id<MTLTexture> lut = [d newTextureWithDescriptor:td];
			uint16_t sky[4] = {0x4900, 0x4500, 0x4000, 0x3c00};
			[lut replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:sky bytesPerRow:8];
			id<MTLBuffer> o = [d newBufferWithLength:sizeof unlit options:MTLResourceStorageModeShared];
			// Seven legacy scenes, paired unlit/lit rain columns for each visible style, then snow in all four styles.
			for (int scene = 0; scene < LegacyScenes + (version ? 2 * Styles + 4 : 0); scene++) {
				int test = scene - LegacyScenes;
				BOOL packed = test >= 0, snow = test >= 2 * Styles;
				int style = snow ? test - 2 * Styles : test / 2;
				float f[256], l[LookBytes / 4] = {0}, g[128] = {0};
				memcpy(f, ff.bytes, sizeof f);
				memcpy(l, ll.bytes, ll.length);
				g[176 / 4] = 1;
				l[496 / 4 + 3] = scene == 0 ? .2f : 1;
				// Deliberately put the camera on the opposite side of the rain/snow boundary.
				l[512 / 4 + 3] = scene == 2 || (packed && !snow);
				l[768 / 4 + 3] = scene == 3 ? 2 : 0;
				f[1008 / 4] = packed && (snow || (test & 1)) ? 1 : 0;
				f[1008 / 4 + 1] = packed ? (snow ? 1 : 0) : -1;
				f[1008 / 4 + 3] = packed ? (8192 | (35 << 6) | (style << 4) | 15) : 15;
				if (scene == 4 || (packed && !snow)) for (int j = 0; j < 3; j++) {
					f[544 / 4 + j] *= .001f;
					f[560 / 4 + j] *= .001f;
				}
				if (scene == 5) f[608 / 4 + 3] = 1;
				if (scene == 6) ((int *)f)[960 / 4] = 1;
				id<MTLCommandBuffer> b = [q commandBuffer];
				id<MTLComputeCommandEncoder> e = [b computeCommandEncoder];
				[e setComputePipelineState:p];
				[e setBuffer:o offset:0 atIndex:0];
				[e setBytes:f length:sizeof f atIndex:16];
				[e setBytes:l length:sizeof l atIndex:17];
				[e setBytes:g length:sizeof g atIndex:18];
				[e setTexture:lut atIndex:17];
				[e dispatchThreads:MTLSizeMake(Samples, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
				[e endEncoding];
				[b commit];
				[b waitUntilCompleted];
				ok(b.status == MTLCommandBufferStatusCompleted, b.error.description);
				cases++;
				float *v = o.contents;
				for (int i = 0; i < Samples; i++) {
					float alpha = v[i * 4 + 3], tex = (i % 16) / 15.f;
					int distance = (i / 16) % 5; // 0.25, 2, 6, 16, 32 blocks
					for (int c = 0; c < 4; c++) ok(isfinite(v[i * 4 + c]) && v[i * 4 + c] >= 0, @"finite nonnegative rain");
					ok(alpha <= 1, @"rain alpha bounded");
					if (!version) continue;
					if (tex == 0) ok(alpha == 0, @"empty rain texel opaque");
					if (snow || scene == 2 || scene == 5 || scene == 6) {
						for (int c = 0; c < 4; c++)
							ok(fabsf(v[i * 4 + c] - before[snow ? 2 : scene][i * 4 + c]) < .00001f, @"snow/media/dimension regression");
					} else if (!packed) {
						if (distance == 2) ok(fabsf(alpha - (.24f + .24f * l[496 / 4 + 3]) * tex) < .0001f, @"legacy detailed fallback");
					} else if (style == 0) {
						if (distance == 0 || distance >= 3) ok(alpha == 0, @"soft fade endpoints");
						if (distance == 2) ok(fabsf(alpha - .23f * .896f * tex) < .0001f, @"soft six-block opacity");
					} else if (style == 1) {
						ok(fabsf(alpha - tex) < .0001f, @"classic coverage");
					} else ok(fabsf(alpha - before[4][i * 4 + 3]) < .0001f, @"detailed coverage");
				}
				if (!version) memcpy(before[scene], v, sizeof unlit);
				else if (packed && !snow) {
					if (!(test & 1)) memcpy(unlit, v, sizeof unlit);
					else {
						int j = 4 * (2 * 16 + 15); // full-alpha blue texel at six blocks
						float red = v[j] - unlit[j], blue = v[j + 2] - unlit[j + 2];
						ok(red > .01f && red > blue, @"torch must warm blue rain");
						ok(v[j + 3] == unlit[j + 3], @"torch changed rain coverage");
					}
				}
			}
		}
		printf("PASS %d rain cases (full/lite, legacy, live styles, torch, snow borders, lightning, media, dimension)\n", cases);
	}
	return 0;
}
