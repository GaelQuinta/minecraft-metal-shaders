// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Check the production MetalFX motion/capture and display composition against a known camera pan.
#import "../../../metal/src/main/native/mcframegen.m"
static BOOL hdr;

uint32_t mc_layer_display(CAMetalLayer *layer) {
	return 0;
}
int mc_xdr_on(void) {
	return hdr;
}
id<MTLCommandBuffer> mc_frame_cmd(Enc *enc) {
	return enc->cmd;
}

static void copyTexture(id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst) {
	id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
	[b copyFromTexture:src toTexture:dst];
	[b endEncoding];
}

int mc_xdr_snapshot(id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst) {
	copyTexture(cb, src, dst);
	return 1;
}
int mc_xdr_compose(id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst, int flip) {
	return 0;
}

static void require(BOOL condition, const char *reason) {
	if (!condition) {
		fprintf(stderr, "FAIL %s\n", reason);
		exit(1);
	}
}
static void finish(Enc *e) {
	[e->cmd commit];
	[e->cmd waitUntilCompleted];
	require(e->cmd.status == MTLCommandBufferStatusCompleted,
			e->cmd.error.localizedDescription.UTF8String ?: "Metal command failed");
	[e->cmd release];
	e->cmd = [[e->ctx->queue commandBuffer] retain];
}

static id<MTLTexture> shared(id<MTLDevice> d, MTLPixelFormat f, int w, int h) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
																				  width:w
																				 height:h
																			  mipmapped:NO];
	td.storageMode = MTLStorageModeShared;
	td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	return [d newTextureWithDescriptor:td];
}

static simd_float3 color(float x, float y, float k) {
	float bright = hdr ? 3.5f : .85f;
	return simd_make_float3((.56f + .39f * sinf(.086f * (x + k))) * bright,
							(.56f + .39f * cosf(.057f * (x + k) + .046f * y)) * bright,
							(.4f + .32f * sinf(.059f * (x + k) - .049f * y)) * bright);
}

static void put(id<MTLTexture> tex, int w, int h, float time) {
	BOOL half = tex.pixelFormat == MTLPixelFormatRGBA16Float;
	size_t bpp = half ? 8 : 4;
	void *buf = malloc((size_t)w * h * bpp);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			simd_float3 c = color(x, y, time);
			for (int i = 0; i < 4; i++) {
				float value = i == 3 ? 1 : c[i];
				size_t offset = 4 * (x + y * w) + i;
				if (half)
					((_Float16 *)buf)[offset] = value;
				else
					((uint8_t *)buf)[offset] = (uint8_t)lroundf(255.f * value);
			}
		}
	[tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:buf bytesPerRow:w * bpp];
	free(buf);
}

#if FG_HAS_METALFX
API_AVAILABLE(macos(26.0))
static void checkObjectMotion(Enc *enc, Fg *fg, Ctx *ctx, id<MTLTexture> depth, int w, int h) {
	int liveW=w/2,liveH=h/2;
	id<MTLTexture> guide=shared(ctx->device,MTLPixelFormatRGBA16Float,w,h);
	id<MTLTexture> raster=shared(ctx->device,MTLPixelFormatR32Float,w,h);
	uint16_t *tags=calloc(w*h*4,sizeof(*tags));
	float *z=calloc(w*h,sizeof(*z)),*recorded=calloc(w*h,sizeof(*recorded));
	for (int y=0; y<liveH; y++) for (int x=0; x<liveW; x++) {
		int i=x+w*y;
		z[i]=.03f;
		recorded[i]=(y<liveH/4) ? .08f : z[i];
		tags[4*i+3]=(x%5==0) ? 0x1000u : 0x8400u;
	}
	MTLRegion region=MTLRegionMake2D(0,0,w,h);
	[guide replaceRegion:region mipmapLevel:0 withBytes:tags bytesPerRow:w*8];
	[raster replaceRegion:region mipmapLevel:0 withBytes:recorded bytesPerRow:w*4];
	[depth replaceRegion:region mipmapLevel:0 withBytes:z bytesPerRow:w*4];
	free(tags);free(z);free(recorded);
	FgObjectMotion objects={.inverse=matrix_identity_float4x4,.previous=matrix_identity_float4x4,.info={2,1,0,0}};
	objects.bounds[0]=(simd_float4){-1,-1,0,0};objects.bounds[1]=(simd_float4){.2,1,1,0};
	objects.bounds[2]=(simd_float4){.2,0,0,0};
	objects.bounds[3]=(simd_float4){-.2,-1,0,0};objects.bounds[4]=(simd_float4){1,1,1,0};
	objects.bounds[5]=(simd_float4){-.1,0,0,0};
	simd_float4x4 camera=matrix_identity_float4x4;
	camera.columns[3].x=.04;
	mcf_motion_objects(enc,fg,depth,(float*)&camera,liveW,liveH,guide,raster,&objects);
	id<MTLBuffer> read=[ctx->device newBufferWithLength:w*h*4 options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> copy=[mc_frame_cmd(enc) blitCommandEncoder];
	[copy copyFromTexture:fg->motion sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
			   sourceSize:MTLSizeMake(w,h,1) toBuffer:read destinationOffset:0 destinationBytesPerRow:w*4 destinationBytesPerImage:w*h*4];
	[copy endEncoding];finish(enc);
	double error=0;int objectPixels=0,staticPixels=0;
	for (int y=0; y<h; y++) for(int x=0; x<w; x++) {
		float px=2*(x+.5f)/w-1;
		bool valid=(x/2)%5 && y/2>=liveH/4;
		float dx=valid && px<-.2 ? .2 : valid && px>.2 ? -.1 : 0;
		if(dx) objectPixels++;else staticPixels++;
		float observed=((_Float16*)read.contents)[2*(x+w*y)];
		error=fmax(error,fabs(observed-(.04-dx)*.5));
	}
	printf("OBJECT-MOTION actor=%d camera=%d max_normalized_error=%.8f\n",objectPixels,staticPixels,error);
	require(error<.0001,"opposing objects, overlapping bounds, depth occlusion, terrain and DRS use the appropriate motion");
	[read release];[guide release];[raster release];
}
API_AVAILABLE(macos(26.0))
static void checkMode(Ctx *ctx) {
	const int w = 384, h = 240;
	char err[512] = {0};
	Fg *fg = mcf_new(ctx, err, sizeof(err));
	require(fg != NULL, err);
	int format = hdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
	require(mcf_resize(ctx, fg, w, h, format, err, sizeof(err)), err);
	Enc enc = {.ctx = ctx, .cmd = [[ctx->queue commandBuffer] retain]};
	id<MTLTexture> source = shared(ctx->device, format, w, h),
				   depth = shared(ctx->device, MTLPixelFormatR32Float, w, h);
	float *z = malloc(w * h * sizeof(float));
	for (int i = 0; i < w * h; i++)
		z[i] = .03;
	[depth replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:z bytesPerRow:w * 4];
	free(z);
	simd_float4x4 previous = matrix_identity_float4x4;
	previous.columns[3].x = 4.f / w;
	int bpp = hdr ? 8 : 4;
	id<MTLBuffer> result = [ctx->device newBufferWithLength:w * h * bpp options:MTLResourceStorageModeShared];
	double errFx = 0, errRepeat = 0;
	float peak = 0;
	for (int frame = 0; frame < 22; frame++) {
		@autoreleasepool {
			put(source, w, h, frame * 2.f);
			mcf_motion(&enc, fg, depth, (const float *)&previous, w, h);
			mcf_capture(&enc, fg, source, nil);
			if (frame == 0) {
				finish(&enc);
				continue;
			}
			interpolate(enc.cmd, fg, 1.f / 60, .05, 512, 70, (float)w / h, frame == 1);
			if (frame >= 8) {
				id<MTLBlitCommandEncoder> blit = [enc.cmd blitCommandEncoder];
				[blit copyFromTexture:fg->out
								 sourceSlice:0
								 sourceLevel:0
								sourceOrigin:MTLOriginMake(0, 0, 0)
								  sourceSize:MTLSizeMake(w, h, 1)
									toBuffer:result
						   destinationOffset:0
					  destinationBytesPerRow:w * bpp
					destinationBytesPerImage:w * h * bpp];
				[blit endEncoding];
			}
			finish(&enc);
			if (frame < 8)
				continue;
			for (int y = 8; y < h - 8; y += 4)
				for (int x = 8; x < w - 8; x += 4) {
					simd_float3 truth = color(x, y, frame * 2.f - 1), repeat = color(x, y, frame * 2.f);
					for (int c = 0; c < 3; c++) {
						int i = 4 * (x + y * w) + c;
						float observed =
							hdr ? ((_Float16 *)result.contents)[i] : ((uint8_t *)result.contents)[i] / 255.f;
						require(isfinite(observed), "non-finite interpolation");
						peak = fmaxf(peak, observed);
						errFx += pow(observed - truth[c], 2);
						errRepeat += pow(repeat[c] - truth[c], 2);
					}
				}
		}
	}
	printf("%s midpoint MSE ratio %.5f, peak %.3f\n", hdr ? "HDR" : "SDR", errFx / errRepeat, peak);
	require(errFx < .72 * errRepeat, "interpolated pan must improve on repeating the newest real frame");
	if (hdr)
		require(peak > 2.5, "extended-linear highlights must survive frame interpolation");
	// Dynamic resolution leaves the active depth rectangle in the corner of an output-sized allocation.
	// Paint the unused region with a near-plane sentinel and verify the captured depth texel by texel.
	int liveW = w / 2, liveH = h / 2;
	float *depthPattern = malloc(w * h * sizeof(float));
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++)
			depthPattern[x + y * w] = x < liveW && y < liveH ? .01f + .001f * ((x + 3 * y) % 13) : .87f;
	[depth replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:depthPattern bytesPerRow:w * 4];
	mcf_motion(&enc, fg, depth, (const float *)&previous, liveW, liveH);
	id<MTLBlitCommandEncoder> depthRead = [enc.cmd blitCommandEncoder];
	[depthRead copyFromTexture:fg->depth
					 sourceSlice:0
					 sourceLevel:0
					sourceOrigin:MTLOriginMake(0, 0, 0)
					  sourceSize:MTLSizeMake(w, h, 1)
						toBuffer:result
			   destinationOffset:0
		  destinationBytesPerRow:w * 4
		destinationBytesPerImage:w * h * 4];
	[depthRead endEncoding];
	finish(&enc);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++)
			require(((float *)result.contents)[x + y * w] == depthPattern[x / 2 + (y / 2) * w],
					"dynamic-resolution depth rectangle");
	free(depthPattern);
	checkObjectMotion(&enc,fg,ctx,depth,w,h);

	[result release];
	[source release];
	[depth release];
	[enc.cmd release];
	mcf_free(fg);
}
#endif
int main(void) {
	@autoreleasepool {
#if FG_HAS_METALFX
		if (@available(macOS 26.0, *)) {
			id<MTLDevice> device = MTLCreateSystemDefaultDevice();
			if (device && [MTLFXFrameInterpolatorDescriptor supportsDevice:device]) {
				Ctx ctx = {.device = device, .queue = [device newCommandQueue]};
				checkMode(&ctx);
				hdr = YES;
				checkMode(&ctx);
				[ctx.queue release];
				[device release];
				return 0;
			}
		}
#endif
		puts("SKIP MetalFX frame interpolation requires a supported macOS 26+ device and SDK");
		return 0;
	}
}
