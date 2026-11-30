// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A sub-block emitter behind the +Z-facing receiver is visible only in the wall mirror.
// The unfolded world has a virtual point source at z=27.5. No Monte Carlo reference is needed.
static void mirrorPointDecoys(GiCell *cells, int side) {
	for (int z = 8; z < 24; z++)
		cells[giIndex(22 + z % 3, 6 + z % 2, z, side)] = cells[giIndex(8, 8, 17, side)];
}

// GPU timestamps include trace and composition at the selected world and GI resolutions.
static void mirrorPointCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
							GiPixelParams p, GiCell *cells, GiParams *gp) {
	p.control.y = 2;
	p.settings.y = 0;
	for (int layout = 0; layout < 2; layout++) {
		if (layout)
			mirrorPointDecoys(cells, gp->info[0]);
		publish(g, cells, gp);
		unsigned planes = ((uint32_t *)g->current.mirrorLights.contents)[0];
		for (int pass = 0; pass < 4; pass++) {
			p.conductor.y = pass == 1 || pass == 2;
			for (int i = 0; i < 32; i++) {
				p.control.z++;
				p.control.w = i == 0;
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) > 0, "mirror point GPU timing");
				id<MTLCommandBuffer> cb = [enc->cmd retain];
				finish(enc);
				if (i >= 8)
					printf("MIRROR_COST planes=%u pass=%d active=%d ms=%.5f\n", planes, pass, (int)p.conductor.y,
						   1000 * (cb.GPUEndTime - cb.GPUStartTime));
				[cb release];
			}
		}
	}
}

static void checkMirrorPoint(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
							 GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	int n = gp->info[0];
	Window opening = {.axis = 2, .outward = -1, .corner = {8, 10, 6}, .width = 5, .height = 3};
	windowWorld(cells, n, 0, true, opening);
	// The wall remains opaque below the source so the visible diffuse receiver is unchanged.
	for (int y = 10; y <= 12; y++)
		for (int x = 8; x <= 12; x++)
			memset(cells + giIndex(x, y, 6, n), 0, sizeof(GiCell));
	GiCell *lamp = cells + giIndex(10, 11, 6, n);
	lamp->emission[0] = 8;
	lamp->emission[1] = 6;
	lamp->emission[2] = 4;
	GiDetail detail = {.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .mean = {1, 1, 1, 2}, .texture = {0, 1, 1, 0}};
	uint32_t words[] = {0xffffffff, 0, 4, 0xffff};
	check(mc_gi_details(g, &detail, 1, words, 4), "install an ideal conductor");
	for (int x = 6; x < 15; x++)
		for (int y = 6; y < 13; y++) {
			GiCell *c = cells + giIndex(x, y, 17, n);
			c->faces[4][0] = .76;
			c->faces[4][1] = .26;
			c->faces[4][2] = .08;
			c->faces[4][3] = 2;
		}
	p.sky = p.sun = (simd_float4){0};
	p.control = (simd_uint4){1, 1, 19, 1};
	p.settings = (simd_float4){1, 1, 0, 1};
	p.conductor = (simd_float4){1, 1, 0, 0};
	if (getenv("GI_MIRROR_POINT_COST")) {
		mirrorPointCost(s, g, enc, scene, depth, p, cells, gp);
		return;
	}
	simd_double3 expected = {0}, tinted = {0}, movingReference = {0}, nearReference = {0};
	int count = 0;
	for (int y = s->h / 3; y < s->h * 2 / 3; y++)
		for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
			int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
			simd_float4 h = simd_mul(
				p.invViewProj, (simd_float4){(rx + .5f) / p.screen.x * 2 - 1, (ry + .5f) / p.screen.y * 2 - 1, z, 1});
			simd_double3 q = __builtin_convertvector(h.xyz / h.w - p.grid.xyz, simd_double3);
			q.z += .003;
			simd_double3 wi = (simd_double3){10.5, 11.5, 27.5} - q;
			double d2 = simd_length_squared(wi);
			wi /= sqrt(d2);
			simd_double3 mirror = q + wi * ((17 - q.z) / wi.z);
			simd_double3 exit = mirror + ((simd_double3){10.5, 11.5, 6.5} - mirror) * ((17 - 7.) / (17. - 6.5));
			if (mirror.x >= 6 && mirror.x < 15 && mirror.y >= 6 && mirror.y < 13 && exit.x >= 8 && exit.x < 13 &&
				exit.y >= 10 && exit.y < 13) {
				simd_double3 f0 = {.76, .26, .08};
				simd_double3 energy = .8 * (simd_double3){8, 6, 4} * wi.z / d2 * (f0 + (1. - f0) * pow(1. - wi.z, 5));
				expected += energy;
				tinted += energy * (simd_double3){exp2(-.90 / wi.z), exp2(-.30 / wi.z), 1};
				simd_double3 unfolded = (simd_double3){10.5, 11.5, 17.5} - q;
				double l = simd_length(unfolded);
				unfolded /= l;
				simd_double3 fresnel = f0 + (1. - f0) * pow(1. - unfolded.z, 5);
				nearReference += .8 * (simd_double3){8, 6, 4} * unfolded.z / (l * l) * fresnel;
				double level = fmax(0, fmin(1, (15 - l) / 15));
				double strength = (2.2 * pow(level, 7) + .55 * pow(level, 2.4)) / 2.75 * fmax(0, fmin(1, 13 - l));
				movingReference += .8 * (simd_double3){.15, .7, 1.2} * unfolded.z * strength * fresnel;
			}
			count++;
		}
	expected /= count;
	tinted /= count;
	movingReference /= count;
	nearReference /= count;
	testMoving = [enc->ctx->device newBufferWithLength:sizeof(MovingTestFrame) options:MTLResourceStorageModeShared];
	check(testMoving != nil, "moving mirror source buffer");
	MovingTestFrame *moving = testMoving.contents;
	memset(moving, 0, sizeof(*moving));
	moving->grid = (simd_float4){-64, -48, -64, .125};
	moving->params.y = 1;
	moving->lights[38] =
		(MovingTestSource){.position = {10.5, 11.5, 6.5, 15}, .color = {.15, .7, 1.2, 1}, .shape = {.5, 0, 0, 1}};
	moving->lights[38].position.xyz += p.grid.xyz;
	movingMask(moving, 0, 1u << 6);
	for (int mode = 0; mode < 7; mode++) {
		p.conductor.y = mode > 0;
		if (mode == 2)
			for (int x = 6; x < 15; x++)
				for (int y = 6; y < 13; y++)
					cells[giIndex(x, y, 14, n)].albedo[3] = 1;
		if (mode == 3)
			for (int x = 6; x < 15; x++)
				for (int y = 6; y < 13; y++) {
					GiCell *pane = cells + giIndex(x, y, 14, n);
					pane->albedo[3] = 0;
					pane->sky[2] = 1;
					pane->albedo[0] = .45;
					pane->albedo[1] = .15;
				}
		if (mode == 4) {
			for (int x = 6; x < 15; x++)
				for (int y = 6; y < 13; y++) {
					cells[giIndex(x, y, 12, n)] = cells[giIndex(x, y, 17, n)];
					memset(cells + giIndex(x, y, 14, n), 0, sizeof(GiCell));
				}
			p.settings.w = 0;
			p.moving = (simd_float4){1, 1, 1, 1};
		}
		if (mode == 5)
			p.settings.w = 1;
		if (mode == 6)
			mirrorPointDecoys(cells, n);
		publish(g, cells, gp);
		check(g->current.mirrorLights != nil, "build per-scene image-plane and point-light tables");
		if (mode == 6)
			check(((const uint32_t *)g->current.mirrorLights.contents)[0] > 8, "exercise systematic plane subsampling");
		simd_double3 measured = {0};
		int frames = mode == 6 ? 96 : mode >= 4 ? 32 : 1;
		for (int frame = 0; frame < frames; frame++) {
			p.control.z++;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) > 0, "resolve mirror point lighting");
			float *raw = pixels(enc, s->raw);
			for (int y = s->h / 3; y < s->h * 2 / 3; y++)
				for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
					float *v = raw + 4 * (x + y * s->w);
					measured += (simd_double3){v[0], v[1], v[2]};
				}
			free(raw);
		}
		measured /= (count * frames);
		simd_double3 reference = mode == 3	 ? tinted
								 : mode == 4 ? movingReference
								 : mode >= 5 ? movingReference + nearReference
											 : expected;
		printf("POINT MIRROR mode=%d rgb=%.8f,%.8f,%.8f analytic=%.8f,%.8f,%.8f\n", mode, measured.x, measured.y,
			   measured.z, reference.x, reference.y, reference.z);
		if (mode == 1 || mode >= 3)
			check(simd_reduce_max(reference) > .00001 && simd_reduce_max(simd_abs(measured / reference - 1)) < .035,
				  "virtual point matches deterministic colored inverse-square path");
		else
			check(simd_reduce_max(measured) < 1e-6, "disabled or shuttered virtual point is dark");
	}
	[testMoving release];
	testMoving = nil;
}
