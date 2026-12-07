// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_TRY_SECOND_PAIR (paired bounce lights): the second diffuse vertex of a path samples lights as the first does. In a
// small room lit by lamps standing on the floor beside its walls, much of a far wall's noise comes from paths whose second
// vertex lands near the lamp, where an ordinary light sample is rare and bright. Run with GI_PAIRED_BOUNCE_ONLY=1
// (check <shaders> 240 raw 2, GI_HEIGHT=160). Both sides trace one path per texel and two bounces over the same frame
// numbers, with the switch withheld and set. The raw means must agree within four standard errors and 0.2%, in the
// lamp room and in the flash scenes (flash.h), and in the lamp room the per-texel variance of the wall must fall to
// 0.6 of the ordinary sampling's or less. GI_PAIRED_FRAMES sets the frames per side (default 384).
static void pairedRoom(GiCell *cells, uint32_t side) {
	memset(cells, 0, (size_t)side * side * side * sizeof(*cells));
	// A closed room 9 blocks wide, 5 high and 11 deep around the camera (cell 10, 8.5, 16): the wall in view at z 6.
	for (uint32_t z = 6; z <= 18; z++)
		for (uint32_t x = 5; x <= 15; x++)
			for (uint32_t y = 3; y <= 9; y++) {
				bool shell = z == 6 || z == 18 || x == 5 || x == 15 || y == 3 || y == 9;
				if (shell) flashBlock(cells, side, x, y, z, .7f);
			}
	// Four lamps stand on the floor against the side walls and in the corners, outside the narrow view.
	static const uint8_t lamps[4][3] = {{6, 4, 14}, {14, 4, 12}, {6, 4, 8}, {14, 4, 17}};
	for (unsigned i = 0; i < 4; i++)
		for (unsigned c = 0; c < 3; c++) cells[giIndex(lamps[i][0], lamps[i][1], lamps[i][2], side)].emission[c] = c == 0 ? 3.f : c == 1 ? 2.f : 1.f;
}
static void pairedBounceCheck(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                              GiCell *cells, GiParams *gp) {
	const uint32_t side = gp->info[0], width = s->w, height = s->h;
	const unsigned frames = getenv("GI_PAIRED_FRAMES") ? atoi(getenv("GI_PAIRED_FRAMES")) : 384;
	giTrialsWithheld = GI_TRY_SECOND_PAIR;
	GiParams dark = *gp;
	for (unsigned k = 0; k < 4; k++) dark.sun[k] = dark.sky[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 0, 3};
	const simd_float4x4 base = p.projection;
	const size_t texels = (size_t)width * height;
	double *sum = calloc(texels, sizeof(double)), *square = calloc(texels, sizeof(double));
	// Scene -1 is the lamp room; the others are the flash scenes.
	for (int scenario = -1; scenario < FLASH_SCENES; scenario++) {
		if (scenario < 0) pairedRoom(cells, side);
		else flashScene(cells, side, (unsigned)scenario);
		publish(g, cells, &dark);
		double mean[2], error[2], variance[2];
		for (unsigned on = 0; on < 2; on++) {
			memset(sum, 0, texels * sizeof(double));
			memset(square, 0, texels * sizeof(double));
			p.projection = p.prevViewProj = base;
			p.invViewProj = simd_inverse(base);
			p.control = (simd_uint4){1 | (on ? GI_TRY_SECOND_PAIR : 0), 2, 120000 + 7000 * (unsigned)(scenario + 1), 1};
			double frameSum = 0, frameSquare = 0;
			for (unsigned f = 0; f < frames; f++) {
				@autoreleasepool {
					p.control.z++;
					check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "paired bounce resolve");
					p.control.w = 0;
					float *frame = pixels(enc, s->raw);
					double region = 0;
					unsigned counted = 0;
					for (unsigned y = height / 3; y < height * 2 / 3; y++)
						for (unsigned x = width / 4; x < width * 3 / 4; x++) {
							size_t i = x + (size_t)y * width;
							double v = .2126 * frame[4*i] + .7152 * frame[4*i+1] + .0722 * frame[4*i+2];
							region += v, counted++;
							sum[i] += v, square[i] += v * v;
						}
					free(frame);
					region /= counted;
					frameSum += region, frameSquare += region * region;
				}
			}
			mean[on] = frameSum / frames;
			error[on] = sqrt(fmax(frameSquare / frames - mean[on] * mean[on], 0) / (frames - 1));
			double v = 0;
			unsigned counted = 0;
			for (unsigned y = height / 3; y < height * 2 / 3; y++)
				for (unsigned x = width / 4; x < width * 3 / 4; x++) {
					size_t i = x + (size_t)y * width;
					double m = sum[i] / frames;
					v += fmax(square[i] / frames - m * m, 0), counted++;
				}
			variance[on] = v / counted / fmax(mean[on] * mean[on], 1e-20);
		}
		double difference = mean[1] / mean[0] - 1, noise = sqrt(error[0]*error[0] + error[1]*error[1]) / mean[0];
		const char *name = scenario < 0 ? "lamp-room" : flashNames[scenario];
		printf("PAIRED_BOUNCE %-18s off=%.6f on=%.6f difference=%+.4f standard_error=%.4f relative_variance %.3f -> %.3f (ratio %.3f)\n", name,
		       mean[0], mean[1], difference, noise, variance[0], variance[1], variance[1] / fmax(variance[0], 1e-20));
		fflush(stdout);
		check(fabs(difference) < 4 * noise + .002, "paired bounce lights change the expected light");
		if (scenario < 0) check(variance[1] <= .6 * variance[0], "paired bounce lights calm a wall lit across the room by a lamp beside a wall");
	}
	free(sum);
	free(square);
	giTrialsWithheld = 0;
}
