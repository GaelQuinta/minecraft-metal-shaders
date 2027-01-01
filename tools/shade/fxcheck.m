// Copyright 2027 mcopt-shade contributors. SPDX-License-Identifier: Apache-2.0
// Render the real gameplay pass twice. Changing only the unused DRS border must not change a single output pixel.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static void require(BOOL ok, NSString *reason) {
	if (!ok) { fprintf(stderr, "FAIL gameplay DRS: %s\n", reason.UTF8String); exit(1); }
}

int main(int argc, const char **argv) { @autoreleasepool {
	require(argc == 2, @"expected fx.metal");
	id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
	id<MTLCommandQueue> queue = [dev newCommandQueue];
	NSError *error = nil;
	NSString *source = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&error];
	require(source != nil, error.description);
	id<MTLLibrary> lib = [dev newLibraryWithSource:source options:nil error:&error];
	require(lib != nil, error.description);
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [lib newFunctionWithName:@"shade_fx_vs"];
	pd.fragmentFunction = [lib newFunctionWithName:@"shade_fx_fs"];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
	id<MTLRenderPipelineState> pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
	require(pipe != nil, error.description);
	enum { W = 128, H = 96, AW = 91, AH = 63 };
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:W height:H mipmapped:NO];
	td.storageMode = MTLStorageModeShared;
	td.usage = MTLTextureUsageShaderRead;
	id<MTLTexture> src = [dev newTextureWithDescriptor:td];
	td.width = AW; td.height = AH; td.pixelFormat = pd.colorAttachments[0].pixelFormat; td.usage = MTLTextureUsageRenderTarget;
	id<MTLTexture> dst = [dev newTextureWithDescriptor:td];
	require(src && dst, @"texture allocation");
	uint32_t pixels[2][AW * AH];
	for (int mode = 0; mode < 3; mode++) {
		// First five float4s as in ShadeFx.apply, then the records and tile masks from ShadeDroplets.pack.
		struct { float base[20], trails[48][4], drops[96][4]; uint32_t cells[96][4]; } p = {0};
		p.base[3] = 3.5f; p.base[9] = (float)AW / AH;
		p.base[12] = (float)AW / W; p.base[13] = (float)AH / H;
		if (mode == 0) { p.base[4] = .22f; p.base[5] = 2; p.base[8] = 1; }
		if (mode == 1) { p.base[6] = .1f; p.base[7] = 1; }
		if (mode == 2) {
			p.base[15] = 1;
			p.drops[0][0] = p.base[9] - .015f; p.drops[0][1] = .02f;
			p.drops[0][2] = .06f; p.drops[0][3] = 1.25f;
			for (int i = 0; i < 96; i++) p.cells[i][0] = 1;
		}
		for (int fill = 0; fill < 2; fill++) {
			__fp16 data[H][W][4];
			for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) for (int c = 0; c < 4; c++)
				data[y][x][c] = x < AW && y < AH ? (x + y + 1.f) / (AW + AH) : fill * 100.f;
			[src replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:data bytesPerRow:sizeof data[0]];
			MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
			rp.colorAttachments[0].texture = dst; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
			id<MTLCommandBuffer> cb = [queue commandBuffer];
			id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
			[enc setRenderPipelineState:pipe];
			[enc setFragmentTexture:src atIndex:0];
			[enc setFragmentBytes:&p length:sizeof p atIndex:0];
			[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[enc endEncoding]; [cb commit]; [cb waitUntilCompleted];
			require(cb.status == MTLCommandBufferStatusCompleted, cb.error.description);
			[dst getBytes:pixels[fill] bytesPerRow:4 * AW fromRegion:MTLRegionMake2D(0,0,AW,AH) mipmapLevel:0];
		}
		require(pixels[0][0] != pixels[0][AW*AH-1], @"missing scene");
		require(!memcmp(pixels[0], pixels[1], sizeof pixels[0]), [NSString stringWithFormat:@"border leaked in mode %d", mode]);
	}
	printf("OK gameplay DRS: 3/3, %d pixels each, no border leaks\n", AW * AH);
	return 0;
} }
