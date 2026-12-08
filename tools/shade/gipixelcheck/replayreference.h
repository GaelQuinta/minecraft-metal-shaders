// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// replay <shaders> <capture> reference: a converged picture of a real scene, as ground truth for other features. One
// captured frame (GI_REFERENCE_FRAME, default the last) is held: its camera, guides, draws and sky, with no motion and no
// reset after the first frame, and its jitter fixed, so each texel converges on its own surface point. The reference
// image (mcgireference.h) sums GI_REFERENCE_SAMPLES frames (default 1024) at full trace resolution (GI_GRID, default
// 1/1), each frame on its own sequence. At 16, 64, 256, ... frames and at the end it writes to GI_REFERENCE_OUT (default
// ./<capture>-reference):
//   <capture>-f<frame>-n<frames>-composed.png   the composed frame, tone-mapped like GI_DUMP
//   <capture>-f<frame>-n<frames>-light.png      the traced light alone (the image composition reads)
//   <capture>-f<frame>-n<frames>-light.pfm      that light as float RGB (PFM, rows bottom to top as in the GL-ordered texture)
//   <capture>-f<frame>-n<frames>-composed.pfm   the composed frame as float RGB (render size)
// and prints, per checkpoint, the light's relative rms difference from the final image, which for a converging image
// falls about as sqrt(1/n - 1/N).

static void referencePfm(NSString *path, const _Float16 *rgba, int w, int h) {
	FILE *f = fopen(path.UTF8String, "wb");
	check(f != NULL, "write reference PFM");
	fprintf(f, "PF\n%d %d\n-1.0\n", w, h);
	float *row = malloc((size_t)w * 3 * sizeof(float));
	for (int y = 0; y < h; y++) {
		for (int x = 0; x < w; x++)
			for (int c = 0; c < 3; c++) row[3 * x + c] = rgba[4 * ((size_t)y * w + x) + c];
		fwrite(row, sizeof(float), (size_t)w * 3, f);
	}
	free(row);
	fclose(f);
}

static int modeReference(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	if (!getenv("GI_GRID")) setenv("GI_GRID", "1/1", 1);
	const int hold = (int)envNumber("GI_REFERENCE_FRAME", c.frames - 1), total = (int)envNumber("GI_REFERENCE_SAMPLES", 1024);
	check(hold >= 0 && hold < c.frames && total >= 1, "GI_REFERENCE_FRAME within the capture, GI_REFERENCE_SAMPLES >= 1");
	NSString *name = dir.lastPathComponent;
	NSString *out = getenv("GI_REFERENCE_OUT") ? [NSString stringWithUTF8String:getenv("GI_REFERENCE_OUT")]
	                                           : [name stringByAppendingString:@"-reference"];
	[NSFileManager.defaultManager createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:NULL];
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	RunSpec spec = {0, tries, seedOverride(), false};
	spec.resetFirst = true;
	spec.hold = hold + 1;
	RunCheck rc = {0};
	Side side;
	sideOpen(r, &side, NULL, nil);
	mc_gipixel_reference(side.s, 1);
	int checkpoints[32], count = 0;
	for (int n = 16; n < total && count < 31; n *= 4) checkpoints[count++] = n;
	checkpoints[count++] = total;
	_Float16 *light[32] = {0};
	int w = 0, h = 0;
	double start = CFAbsoluteTimeGetCurrent();
	for (int f = 0, k = 0; f < total; f++) @autoreleasepool {
		FrameResult result = sideFrame(r, &side, &c, f, &spec, &rc);
		int reason = 0, frames = mc_gipixel_reference_status(side.s, &reason);
		if (frames != f + 1) fprintf(stderr, "frame %d: the reference holds %d frames (restarted: reason %d)\n", f, frames, reason);
		check(frames == f + 1, "a held capture frame adds every frame to the reference");
		if (f + 1 == checkpoints[k]) {
			id<MTLTexture> image = mc_gipixel_reference_image(side.s, NULL);
			check(image != nil, "reference image");
			id<MTLBuffer> read = encodeRead(&r->enc, image);
			finish(&r->enc);
			w = (int)image.width, h = (int)image.height;
			light[k] = malloc((size_t)w * h * 8);
			memcpy(light[k], read.contents, (size_t)w * h * 8);
			[read release];
			NSString *base = [out stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-f%d-n%d", name, hold, frames]];
			// The composed frame's active render region only (the colour texture has the allocation's size; GL row order puts the
			// region in the first rows). The trace grid covers the region, so the light is cropped the same way.
			int rw = MIN(side.s->renderW, result.colorW), rh = MIN(side.s->renderH, result.colorH);
			int lw = MIN(side.s->w, w), lh = MIN(side.s->h, h);
			uint8_t *region = malloc((size_t)rw * rh * result.colorBytes), *lit = malloc((size_t)lw * lh * 8);
			for (int y = 0; y < rh; y++)
				memcpy(region + (size_t)y * rw * result.colorBytes, (const uint8_t *)result.color.bytes + (size_t)y * result.colorW * result.colorBytes,
				       (size_t)rw * result.colorBytes);
			for (int y = 0; y < lh; y++) memcpy(lit + (size_t)y * lw * 8, (const uint8_t *)light[k] + (size_t)y * w * 8, (size_t)lw * 8);
			dumpImage([base stringByAppendingString:@"-composed.png"], region, rw, rh, result.colorBytes);
			dumpImage([base stringByAppendingString:@"-light.png"], lit, lw, lh, 8);
			referencePfm([base stringByAppendingString:@"-light.pfm"], (const _Float16 *)lit, lw, lh);
			if (result.colorBytes == 8) referencePfm([base stringByAppendingString:@"-composed.pfm"], (const _Float16 *)region, rw, rh);
			free(region);
			free(lit);
			printf("REFERENCE capture=%s frame=%d frames=%d grid=%dx%d render=%dx%d seconds=%.1f written=%s\n", name.UTF8String, hold, frames, lw, lh,
			       rw, rh, CFAbsoluteTimeGetCurrent() - start, base.UTF8String);
			fflush(stdout);
			k++;
		}
		frameRelease(&result);
	}
	// Relative rms difference of each checkpoint's light from the last, over texels with light.
	const _Float16 *last = light[count - 1];
	for (int k = 0; k + 1 < count; k++) {
		double diff = 0, level = 0;
		for (size_t i = 0; i < (size_t)w * h; i++)
			for (int ch = 0; ch < 3; ch++) {
				double a = light[k][4 * i + ch], b = last[4 * i + ch];
				if (!isfinite(a) || !isfinite(b)) continue;
				diff += (a - b) * (a - b);
				level += b * b;
			}
		printf("REFERENCE_CONVERGENCE capture=%s frames=%d rms_from_final=%.4f expected_ratio_to_previous=%.2f\n", name.UTF8String, checkpoints[k],
		       sqrt(diff / fmax(level, 1e-30)), k ? sqrt((1.0 / checkpoints[k - 1] - 1.0 / total) / (1.0 / checkpoints[k] - 1.0 / total)) : 0);
	}
	for (int k = 0; k < count; k++) free(light[k]);
	mc_gipixel_reference(side.s, 0);
	sideClose(&side);
	captureClose(&c);
	return 0;
}
