// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Diffuse transport into a sealed, staggered corridor from an unseen placed reflector/light.
static void reuseWorld(GiCell *cells, int n, int closed, int lamp) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 6; z <= 28; z++)
		for (int y = 4; y <= 14; y++)
			for (int x = 4; x <= 23; x++) {
				bool shell = x == 4 || x == 23 || y == 4 || y == 14 || z == 6 || z == 28;
				bool baffle = (z == 17 && x <= 15) || (z == 20 && x >= 12) || (z == 23 && x <= 15);
				if (!shell && !baffle && !(closed && z == 20)) continue;
				GiCell *cell = cells + giIndex(x, y, z, n);
				cell->albedo[0] = cell->albedo[1] = cell->albedo[2] = .74;
				cell->albedo[3] = 1;
				if (lamp && z == 28 && x > 4 && x < 23 && y > 4 && y < 14) {
					cell->emission[0] = 15;
					cell->emission[1] = 6;
					cell->emission[2] = 2;
				}
			}
}
static simd_double3 reuseRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
							 GiPixelParams *p, int frames, int window, const char *phase) {
	simd_double3 rgb = 0;
	double gpu = 0;
	int count = 0;
	size_t covered = 0;
	const char *out = getenv("GI_REUSE_OUTPUT");
	int x0 = s->w / 3, x1 = 2 * s->w / 3, y0 = s->h / 3, y1 = 2 * s->h / 3;
	size_t pixelsInRoi = (size_t)(x1 - x0) * (y1 - y0);
	double *moments = out ? calloc(pixelsInRoi * 12, sizeof(double)) : NULL;
	for (int f = 0; f < frames; f++) {
		p->control.z++;
		p->control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, p) > 0, "trace sealed diffuse cache room");
		id<MTLCommandBuffer> cb = [enc->cmd retain];
		finish(enc);
		if (f >= frames - window) {
			gpu += cb.GPUEndTime - cb.GPUStartTime;
			float *raw = pixels(enc, s->raw), *filtered = NULL;
			if (out && p->settings.z > 0) filtered = pixels(enc, s->output);
			simd_double3 v = 0;
			int num = 0;
			for (int y = s->h / 3; y < 2 * s->h / 3; y++)
				for (int x = s->w / 3; x < 2 * s->w / 3; x++) {
					float *c = raw + 4 * (x + y * s->w);
					covered += c[3] > .99;
					v += (simd_double3){c[0], c[1], c[2]};
					if (moments) {
						float *r = filtered ? filtered + 4 * (x + y * s->w) : c;
						for (int k = 0; k < 3; k++) {
							double a = c[k], b = r[k];
							moments[12 * num + k] += a;
							moments[12 * num + 3 + k] += a * a;
							moments[12 * num + 6 + k] += b;
							moments[12 * num + 9 + k] += b * b;
						}
					}
					num++;
				}
			rgb += v / num;
			count++;
			free(raw);
			free(filtered);
		}
		[cb release];
	}
	if (moments) {
		static int seq;
		char file[1024];
		snprintf(file, sizeof(file), "%s/%02d-%s.bin", out, ++seq, phase);
		FILE *writer = fopen(file, "wb");
		check(writer != NULL, "create reuse irradiance report");
		uint32_t header[4] = {0x31525547, (uint32_t)(x1 - x0), (uint32_t)(y1 - y0), (uint32_t)count};
		fwrite(header, sizeof(header), 1, writer);
		float data[12];
		for (size_t i = 0; i < pixelsInRoi; i++) {
			for (int k = 0; k < 12; k++)
				data[k] = (float)(moments[12 * i + k] / count);
			fwrite(data, sizeof(data), 1, writer);
		}
		fclose(writer);
		free(moments);
	}
	unsigned resident = 0, trained = 0;
	if (s->reuse.table) {
		uint32_t *raw = s->reuse.table.contents;
		for (int i = 0; i < 65536; i++) {
			if (raw[i * 6]) resident++;
			if (raw[i * 6 + 1] >= 4) trained++;
		}
	}
	double coverage = (double)covered / (count * pixelsInRoi);
	check(coverage > .99, "registered target is a ray-traced opaque receiver");
	rgb /= count;
	printf("DIFFUSE_REUSE phase=%s frames=%d window=%d rgb=%.9g,%.9g,%.9g resident=%u trained=%u coverage=%.6f "
		   "gpuMs=%.4f\n",
		   phase, frames, window, rgb.x, rgb.y, rgb.z, resident, trained, coverage, 1000 * gpu / count);
	fflush(stdout);
	return rgb;
}
static void reuseCorridor(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
						  GiCell *cells, GiParams *gp) {
	int side = gp->info[0];
	p.sun = p.sky = (simd_float4){0};
	p.control = (simd_uint4){8, 8, 15, 1};
	p.settings = (simd_float4){1, 1, 0, 2};
	reuseWorld(cells, side, 0, 1);
	publish(g, cells, gp);
	bool study = getenv("GI_REUSE_OUTPUT") != NULL;
	int gold = study ? 192 : 64;
	simd_double3 reference = reuseRun(s, g, enc, scene, depth, &p, gold, gold, "reference8");
	if (study) {
		reuseRun(s, g, enc, scene, depth, &p, gold, gold, "independent-reference8");
		p.control.x = 1;
		p.settings.z = 1;
		reuseRun(s, g, enc, scene, depth, &p, 128, 96, "one-spp-eight-bounces");
		p.control.y = 3;
		reuseRun(s, g, enc, scene, depth, &p, 128, 96, "one-spp-three-bounces");
	}
	p.control.x = 1;
	p.control.y = 2;
	simd_double3 two = reuseRun(s, g, enc, scene, depth, &p, 64, 64, "baseline2");
	p.conductor.z = 1;
	if (study) reuseRun(s, g, enc, scene, depth, &p, 16, 16, "reuse-cold");
	for (int j = 0; j < 4; j++)
		reuseRun(s, g, enc, scene, depth, &p, study ? 160 : 90, study ? 96 : 16, "reuse2");
	reuseWorld(cells, side, 1, 1);
	publish(g, cells, gp);
	simd_double3 closed = reuseRun(s, g, enc, scene, depth, &p, 1, 1, "shutter-first-frame");
	reuseRun(s, g, enc, scene, depth, &p, 96, 16, "shutter-settled");
	// A live light shines in the near chamber while the placed source is sealed away.
	// Removing the live source leaves the native scene and every cached key untouched.
	testMoving = [enc->ctx->device newBufferWithLength:sizeof(MovingTestFrame) options:MTLResourceStorageModeShared];
	MovingTestFrame *moving = testMoving.contents;
	memset(moving, 0, sizeof(*moving));
	moving->grid = (simd_float4){-64, -48, -64, .125};
	moving->params.y = 1;
	moving->lights[5] =
		(MovingTestSource){.position = {10.5, 8.5, 12.5, 15}, .color = {.1, .3, 1.2, 1}, .shape = {.5, 0, 0, 1}};
	moving->lights[5].position.xyz += p.grid.xyz;
	movingMask(moving, 1u << 5, 0);
	p.moving = (simd_float4){1, 1, 1, 1};
	simd_double3 live = reuseRun(s, g, enc, scene, depth, &p, 96, 12, "moving-light");
	p.moving = (simd_float4){0};
	simd_double3 removed = reuseRun(s, g, enc, scene, depth, &p, 1, 1, "moving-removed-same-scene");
	check(live.z > .002 && simd_reduce_max(removed) < 1e-6, "held light is visible and leaves no cached radiance");
	[testMoving release];
	testMoving = nil;
	reuseWorld(cells, side, 0, 0);
	publish(g, cells, gp);
	simd_double3 off = reuseRun(s, g, enc, scene, depth, &p, 2, 2, "lamp-removed");
	check(simd_reduce_max(off) < 1e-6 && simd_reduce_max(closed) < 1e-6 && reference.x > two.x,
		  "edited paths and high-bounce reference");
}

// Two sealed rooms share a one-block wall. A reversed camera looks at the other
// face of the exact same world cells while the trained light scene stays published.
static void reuseEditRoom(GiCell *cells, int side, int color) {
	reuseWorld(cells, side, 0, 1);
	for (int z = 1; z <= 28; z++) {
		for (int y = 4; y <= 14; y++) {
			for (int x = 4; x <= 23; x++) {
				GiCell *cell = cells + giIndex(x, y, z, side);
				if (z < 6 && (z == 1 || x == 4 || x == 23 || y == 4 || y == 14)) {
					cell->albedo[3] = 1;
					cell->albedo[0] = cell->albedo[1] = cell->albedo[2] = .74;
				}
				if (cell->emission[0] > 0) {
					cell->emission[0] = cell->emission[1] = cell->emission[2] = 15;
				} else if (z > 6 && cell->albedo[3] == 1) {
					cell->albedo[0] = cell->albedo[1] = cell->albedo[2] = 0;
					cell->albedo[color] = .74;
				}
			}
		}
	}
}

static void reuseView(GiPixel *s, Enc *enc, GiPixelParams *p, simd_float4x4 projection, bool reverse) {
	simd_float4x4 rotation = matrix_identity_float4x4;
	if (reverse) {
		rotation.columns[0].x = -1;
		rotation.columns[2].z = -1;
	}
	p->view = rotation;
	p->prevViewProj = simd_mul(projection, rotation);
	p->invViewProj = simd_inverse(p->prevViewProj);
	p->grid.z = reverse ? 3 : -16;
	_Float16 a[4] = {.8, .8, .8, 0};
	uint16_t bits = ((reverse ? 6u : 5u) << 11) | 2047u;
	memcpy(a + 3, &bits, sizeof bits);
	fill(enc, s->material, a, 8);
	finish(enc);
}

static void reuseEdits(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
					   GiCell *cells, GiParams *gp) {
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 1, 2};
	p.control = (simd_uint4){8, 8, 50, 1};
	int n = gp->info[0];
	reuseEditRoom(cells, n, 0);
	publish(g, cells, gp);
	simd_double3 referenceRed = reuseRun(s, g, enc, scene, depth, &p, 128, 100, "red-reference");
	p.control.x = 1;
	p.control.y = 2;
	p.conductor.z = 1;
	simd_double3 red = reuseRun(s, g, enc, scene, depth, &p, 512, 120, "red-cache");
	uint64_t serial = s->reuse.serial;
	check(s->reuse.ready && serial == g->current.serial, "cache trained before camera disocclusion");
	reuseView(s, enc, &p, p.projection, true);
	simd_double3 behind = reuseRun(s, g, enc, scene, depth, &p, 1, 1, "unseen-opposite-face-first");
	simd_double3 behindSettled = reuseRun(s, g, enc, scene, depth, &p, 64, 24, "unseen-opposite-face-settled");
	check(serial == s->reuse.serial && s->reuse.ready, "camera turn retains the same world-space training");
	check(simd_reduce_max(behind) == 0 && simd_reduce_max(behindSettled) == 0,
		  "opposite side of the illuminated wall remains dark with the trained cache");
	reuseView(s, enc, &p, p.projection, false);
	simd_double3 revisited = reuseRun(s, g, enc, scene, depth, &p, 64, 32, "return-to-trained-red");
	reuseEditRoom(cells, n, 2);
	publish(g, cells, gp);
	simd_double3 freshBlue = reuseRun(s, g, enc, scene, depth, &p, 4, 4, "blue-repaint-first");
	check(serial != s->reuse.serial && s->reuse.serial == g->current.serial, "new static material epoch published");
	simd_double3 blue = reuseRun(s, g, enc, scene, depth, &p, 512, 120, "blue-repaint-settled");
	p.control.x = 8;
	p.control.y = 8;
	p.conductor.z = 0;
	simd_double3 referenceBlue = reuseRun(s, g, enc, scene, depth, &p, 128, 100, "blue-reference");
	check(referenceRed.x > 1e-5 && referenceBlue.z > 1e-5 && red.x > 1e-5 && revisited.x > 1e-5 && blue.z > 1e-5,
		  "trained paths retain the deep donor color and direction");
	check(red.z < 1e-7 && revisited.z < 1e-7 && freshBlue.x < 1e-7 && blue.x < 1e-7,
		  "original donor color is rejected immediately on surface repaint");
	p.control.x = 1u | (2u << 16);
	p.control.y = 2;
	p.conductor.z = 1;
	simd_double3 pairedBlue = reuseRun(s, g, enc, scene, depth, &p, 128, 32, "blue-with-light-subpaths");
	check(pairedBlue.z > 1e-6 && pairedBlue.x < 1e-7, "source-launched paths and deep reuse coexist");
	check(giRayVariant(s, GI_DIFFUSE_KERNEL, GI_RAY_REUSE | GI_RAY_LIGHT_PATHS | GI_RAY_APERTURES | GI_RAY_CONDUCTORS) != NULL,
		  "deep reuse specializes with conductor, aperture and source-side estimators");
	p.conductor.z = 0;
	reuseRun(s, g, enc, scene, depth, &p, 1, 1, "fresh-source-subpaths");
	// A real eight-bounce setting has no tail, so switching back to a short
	// path recreates storage. Temporary restrictions clear its visibility epoch.
	p.control.x = 1;
	p.control.y = 2;
	p.conductor.z = 1;
	bool newEpoch = false;
	check(giReusePrepare(&s->reuse, s->device, s->rayLibrary, mc_frame_cmd(enc), &g->current, &p, true, &newEpoch) &&
			  newEpoch,
		  "reactivating a short path starts a fresh visibility epoch");
	finish(enc);
	check(s->reuse.table.length + s->reuse.samples.length == 2883584, "2.75 MiB radiance cache cap");
	check(!giReusePrepare(&s->reuse, s->device, s->rayLibrary, mc_frame_cmd(enc), &g->current, &p, false, &newEpoch) &&
			  !s->reuse.ready,
		  "posed or exterior geometry takes the fresh integrator");
	check(giReusePrepare(&s->reuse, s->device, s->rayLibrary, mc_frame_cmd(enc), &g->current, &p, true, &newEpoch) &&
			  newEpoch,
		  "returning to a static scene rejects earlier visibility");
	finish(enc);
	p.conductor.z = 0;
	check(!giReusePrepare(&s->reuse, s->device, s->rayLibrary, mc_frame_cmd(enc), &g->current, &p, true, &newEpoch) &&
			  !s->reuse.table && !s->reuse.samples,
		  "disabling the source releases both GPU buffers");
	finish(enc);
	giReuseRelease(&s->reuse);
	check(!s->reuse.merge && !s->reuse.table && !s->reuse.samples,
		  "world shutdown frees the merge pipeline and all cache storage");
	printf("PASS deep diffuse visibility, material revision, fallback, toggle and shutdown\n");
}

// All configurations use the same one-path camera, the same MetalFX output and
// identical source/scene geometry. GPU command-buffer elapsed time includes
// the trace, optional training merge, reconstruction and the final composition.
static void reuseCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
					  GiCell *cells, GiParams *gp) {
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 1, 2};
	p.control = (simd_uint4){1, 2, 0, 1};
	reuseWorld(cells, gp->info[0], 0, 1);
	publish(g, cells, gp);
	int modes[] = {2, 12, 3, 8, 8, 3, 12, 2};
	for (unsigned i = 0; i < sizeof(modes) / sizeof(*modes); i++) {
		int mode = modes[i];
		p.control.y = mode == 12 ? 2 : mode;
		p.conductor.z = mode == 12 ? 1 : 0;
		double ms[40];
		for (int f = 0; f < 64; f++) {
			p.control.z++;
			p.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) > 0, "fixed native-resolution diffuse cost");
			id<MTLCommandBuffer> cb = [enc->cmd retain];
			finish(enc);
			if (f >= 24) ms[f - 24] = (cb.GPUEndTime - cb.GPUStartTime) * 1000;
			[cb release];
		}
		printf("REUSE_COST pass=%u bounces=%u reuse=%u size=%dx%d samplesMs=", i, p.control.y, p.conductor.z > 0,
			   s->renderW, s->renderH);
		for (int q = 0; q < 40; q++)
			printf(q ? ",%.5f" : "%.5f", ms[q]);
		printf("\n");
		fflush(stdout);
	}
}
