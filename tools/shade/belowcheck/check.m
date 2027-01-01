// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Runs probe.metal on this Mac's GPU. Usage: check SOURCE_DIR FIXTURE_DIR PROBE [BASELINE_SOURCE_DIR]
#include "../look_size.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>

enum { W = 480, H = 480, WATER_SKY = 1424, N = W * H };
typedef struct { float c[4], d[4]; } Px;
static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static NSString *probe;

static void ok(BOOL b, NSString *s) {
	if (b) return;
	fprintf(stderr, "FAIL %s\n", s.UTF8String);
	exit(1);
}

static id<MTLRenderPipelineState> pipeline(NSString *dir, NSString *file) {
	NSError *e = nil;
	NSString *src = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:file] encoding:NSUTF8StringEncoding error:&e];
	ok(src != nil, e.description);
	MTLCompileOptions *o = [MTLCompileOptions new];
	o.languageVersion = MTLLanguageVersion3_0;
	id<MTLLibrary> lib = [dev newLibraryWithSource:[src stringByAppendingString:probe] options:o error:&e];
	ok(lib != nil, e.description);
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [lib newFunctionWithName:@"below_vs"];
	d.fragmentFunction = [lib newFunctionWithName:@"below_probe"];
	ok(d.fragmentFunction != nil, @"probe function");
	d.colorAttachments[0].pixelFormat = d.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA32Float;
	id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&e];
	ok(p != nil, e.description);
	return p;
}

static id<MTLTexture> target(MTLPixelFormat f, MTLTextureUsage u) {
	MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:W height:H mipmapped:NO];
	t.usage = u;
	t.storageMode = MTLStorageModeShared;
	return [dev newTextureWithDescriptor:t];
}

static id<MTLTexture> flat(float r, float g, float b) {
	id<MTLTexture> t = target(MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead);
	float *p = malloc(N * 16);
	for (int i = 0; i < N; i++) p[i * 4] = r, p[i * 4 + 1] = g, p[i * 4 + 2] = b, p[i * 4 + 3] = 1;
	[t replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:p bytesPerRow:W * 16];
	free(p);
	return t;
}

static id<MTLTexture> depthOf(float z) { // reversed-Z: 0 is the sky
	id<MTLTexture> t = target(MTLPixelFormatDepth32Float, MTLTextureUsageShaderRead);
	float *p = malloc(N * 4);
	for (int i = 0; i < N; i++) p[i] = z;
	[t replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:p bytesPerRow:W * 4];
	free(p);
	return t;
}

static Px *draw(id<MTLRenderPipelineState> p, const float *frame, const float *look, id<MTLTexture> depth) {
	static id<MTLTexture> lut, scene, zero;
	if (lut == nil) lut = flat(1, 0, 0), scene = flat(0, 1, 0), zero = flat(0, 0, 0);
	id<MTLTexture> c = target(MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget), d = target(MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget);
	MTLRenderPassDescriptor *r = [MTLRenderPassDescriptor new];
	r.colorAttachments[0].texture = c;
	r.colorAttachments[1].texture = d;
	for (int i = 0; i < 2; i++) r.colorAttachments[i].loadAction = MTLLoadActionClear, r.colorAttachments[i].storeAction = MTLStoreActionStore;
	id<MTLCommandBuffer> b = [queue commandBuffer];
	id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:r];
	float water[256] = {0};
	[e setRenderPipelineState:p];
	[e setFragmentBytes:frame length:1024 atIndex:0];
	[e setFragmentBytes:look length:SHADE_LOOK_BYTES atIndex:1];
	[e setFragmentBytes:water length:sizeof water atIndex:2];
	[e setFragmentBytes:water length:sizeof water atIndex:3];
	id<MTLTexture> t[] = {lut, scene, depth, zero, zero};
	for (int i = 0; i < 5; i++) [e setFragmentTexture:t[i] atIndex:i];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	[b commit];
	[b waitUntilCompleted];
	ok(b.status == MTLCommandBufferStatusCompleted, b.error.description);
	float *cc = malloc(N * 16), *dd = malloc(N * 16);
	[c getBytes:cc bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	[d getBytes:dd bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	Px *px = malloc(N * sizeof(Px));
	for (int i = 0; i < N; i++) {
		memcpy(px[i].c, cc + i * 4, 16);
		memcpy(px[i].d, dd + i * 4, 16);
		for (int j = 0; j < 4; j++) ok(isfinite(px[i].c[j]), @"finite radiance");
	}
	free(cc);
	free(dd);
	return px;
}

// The mirror's share (blue against the water's own colour, 0.65 + 0.5 x 0.3) at an angle from straight up, averaged.
static float mirror(const Px *p, float degrees) {
	double s = 0;
	int n = 0;
	for (int i = 0; i < N; i++) if (p[i].d[3] > 0 && fabs(acos(p[i].d[1]) * 180 / M_PI - degrees) < 0.5) s += p[i].c[2] / 0.8, n++;
	ok(n > 20, [NSString stringWithFormat:@"%g degrees in view", degrees]);
	return s / n;
}

int main(int argc, const char **argv) {
	@autoreleasepool {
		ok(argc >= 4, @"usage: check SOURCE_DIR FIXTURE_DIR PROBE [BASELINE_SOURCE_DIR]");
		dev = MTLCreateSystemDefaultDevice();
		ok(dev != nil, @"GPU");
		queue = [dev newCommandQueue];
		probe = [NSString stringWithContentsOfFile:@(argv[3]) encoding:NSUTF8StringEncoding error:nil];
		NSData *ff = [NSData dataWithContentsOfFile:[@(argv[2]) stringByAppendingPathComponent:@"noon_up.frame"]];
		NSData *ll = [NSData dataWithContentsOfFile:[@(argv[2]) stringByAppendingPathComponent:@"noon_up.look"]];
		ok(ff.length >= 1024 && ll.length == SHADE_LOOK_BYTES, @"fixture sizes");
		float frame[256], look[SHADE_LOOK_BYTES / 4];
		memcpy(frame, ff.bytes, sizeof frame);
		memcpy(look, ll.bytes, sizeof look);
		frame[528 / 4 + 3] = 0; // (no sun disc nor glare over the window: the parts stay apart)
		float *snell = look + WATER_SKY / 4;
		id<MTLTexture> sky = depthOf(0), block = depthOf(0.01);
		for (NSString *file in @[@"full.metal", @"lean_ow.metal"]) {
			id<MTLRenderPipelineState> p = pipeline(@(argv[1]), file);
			snell[0] = 0;
			Px *real = draw(p, frame, look, sky), *behind = draw(p, frame, look, block);
			ok(mirror(real, 47) < 0.6 && mirror(real, 50) > 0.999 && mirror(real, 60) > 0.999, @"the real window ends at 48.6 degrees");
			ok(mirror(real, 30) < 0.05, @"the real window is clear at 30 degrees");
			if (argc > 4) {
				id<MTLRenderPipelineState> q = pipeline(@(argv[4]), file);
				Px *a = draw(q, frame, look, sky), *b = draw(q, frame, look, block);
				ok(!memcmp(a, real, N * sizeof(Px)) && !memcmp(b, behind, N * sizeof(Px)), @"Snell 100 % draws the baseline's bits");
				printf("OK %s: the default window is the baseline's, bit for bit (%d pixels x 2 scenes)\n", file.UTF8String, N);
			}
			float last[3] = {2, 2, 2}, at[3] = {47, 55, 70};
			printf("   %s, mirror's share at 30 / 47 / 55 / 70 degrees from straight up:\n", file.UTF8String);
			for (int k = 0; k <= 4; k++) {
				snell[0] = k / 4.f;
				Px *v = draw(p, frame, look, sky);
				printf("   Snell %3d %%: %.3f %.3f %.3f %.3f\n", 100 - 25 * k, mirror(v, 30), mirror(v, 47), mirror(v, 55), mirror(v, 70));
				for (int j = 0; j < 3; j++) {
					float m = mirror(v, at[j]);
					ok(m <= last[j] + 1e-3, @"the mirror only recedes as the window opens");
					last[j] = m;
				}
				if (k == 4) ok(mirror(v, 55) < 0.05 && mirror(v, 70) < 0.25, @"no total reflection at 0 %");
				free(v);
			}
			printf("OK %s: Snell's window opens gradually\n", file.UTF8String);
			free(real);
			free(behind);
		}
	}
	return 0;
}
