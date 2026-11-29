// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Compare the refracted scene's transported component with the full-resolution
// untonemapped receiver, including RGB11/11/10 quantization.
static void checkWaterComposite(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
		GiCell *cell = cells + giIndex(x, y, 8, n);
		if (cell->sky[2] == 1) {
			cell->sky[2] = 2;
			cell->sky[3] = 1;
		}
	}
	publish(g, cells, gp);
	p.settings.y = 1;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "wet scene composite");
	id<MTLTexture> light = mc_gipixel_water_light();
	check(light && light.width == scene.width, "refraction receives this frame's full-resolution GI");
	int x = scene.width / 2, y = scene.height / 2;
	id<MTLBuffer> b = [enc->ctx->device newBufferWithLength:256 options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> blit = [mc_frame_cmd(enc) blitCommandEncoder];
	[blit copyFromTexture:light sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x,y,0)
	           sourceSize:MTLSizeMake(1,1,1) toBuffer:b destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256];
	[blit endEncoding];
	finish(enc);
	uint32_t bits = *(uint32_t*)b.contents;
	float *pixel = pixels(enc, scene);
	for (int channel=0; channel<3; channel++) {
		int mantissa = channel == 2 ? 5 : 6;
		unsigned code = (bits >> (channel * 11)) & ((1u << (mantissa+5)) - 1);
		int exponent = code >> mantissa;
		double fraction = (code & ((1u<<mantissa)-1)) / (double)(1u<<mantissa);
		double measured = exponent ? ldexp(1+fraction, exponent-15) : ldexp(fraction,-14);
		double expected = pixel[4*(x+y*scene.width)+channel];
		printf("WATER_COMPOSITE channel=%d transported=%.7f reconstructed=%.7f\n",channel,measured,expected);
		check(expected > .00001 && fabs(measured-expected) < expected*.035, "packed water-bed light preserves scene units");
	}
	[b release];
	free(pixel);
	mc_gipixel_clear_water_light();
	check(mc_gipixel_water_light() == nil, "next frame cannot sample old water lighting");
}
