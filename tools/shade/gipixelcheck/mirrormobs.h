// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_MIRROR_MOBS_ONLY: the entities GI traces in the traced water and glass mirrors (mcopt.shade.ptgi.test.reflections.mobs,
// mc_gipixel_reflection_actors; giReflectActorHit and giReflectActor in ptgi_water_reflections.metal). The "mobs" are boxes
// recorded through the same call the game's entity tap uses (mc_gipixel_actor_record), one draw each, with a 1x1 skin of
// sRGB 188 (linear .503), against terrain blocks of albedo .5 in the same place. The mirrors run with the game's lighting
// (the corner cache's paths) and, except in (b), without on-screen reads, which the fixture's flat composed frame cannot give.
// (a) Water, noon and night (a lamp beside the pool), and glass, noon, at both glass scales: a pillar one block wide
//     standing in the pool (glass: in front of the glass wall), on screen, and over the water a block floating above the
//     eye's height, which the camera does not see (no pixel's view ray meets it) and the mirror does. Each mirror texel
//     whose mirrored ray the CPU sends into a face of a shape (away from its edges) and which the terrain run lights must
//     show the mob, within 30% of the terrain's value; per face seen by 20 texels or more, the mob's mean must be within 5%
//     of the terrain's. Every texel whose mirrored ray misses the shapes grown by .05 must equal the mirror without any
//     shape, bit for bit (water, and glass at the full grid). The same scenes with the mobs switch off: the mirror without
//     any shape, bit for bit.
// (b) On-screen hits: with the pillar mob drawn into the depth (as the game's entities are when the eye sees them), its
//     mirror texels read the composed frame where they project, as a terrain hit would (wrOnScreen, which the exact lookup
//     of waterreflect.h checks); without it in the depth, the read refuses it and the texel is the traced value.
// (c) The player is not hit twice: with "Your body" (playerInLight) the player's model is recorded into the same actors.
//     With the player's own structure as well, drawn with the placement check, its texels show exactly the placement colour
//     and the mirror is the one without "Your body"; with "You in reflections" off (look bit 5) the mirror is the one without
//     a player at all, while the mob still shows.
// (d) A held camera under two TAA jitters gives the same mirror with the mobs, every water texel.
// GI_MIRROR_MOBS_COST: the water mirror's stage time with no entities, 20 mobs over the pool, 20 mobs away from it (behind
// the eye), and 20 over the pool with the mobs switch off, in blocks of frames read alone from the in-game timing readout.
// Take the GPU timing lock first.

typedef struct {
	double lo[3], hi[3];
} MmBox;
// The mobs: a box per draw, their vertices camera-relative (the camera at grid-local toGrid), each draw 6 quads.
typedef struct {
	id<MTLBuffer> vertices;
	id<MTLTexture> skin;
	int draws;
} MmMobs;
static MmMobs mmMobs(id<MTLDevice> device, const MmBox *boxes, int count, simd_float3 toGrid, id<MTLTexture> skin) {
	PlayerVertex *v = calloc((size_t)count * 24, sizeof(PlayerVertex));
	for (int i = 0; i < count; i++)
		playerLightBox(v + 24 * i, (simd_float3){boxes[i].lo[0], boxes[i].lo[1], boxes[i].lo[2]},
		               (simd_float3){boxes[i].hi[0], boxes[i].hi[1], boxes[i].hi[2]}, toGrid);
	MmMobs m = {[device newBufferWithBytes:v length:(NSUInteger)count * 24 * sizeof(PlayerVertex) options:MTLResourceStorageModeShared],
	            [skin retain], count};
	free(v);
	return m;
}
static void mmFree(MmMobs *m) {
	[m->vertices release];
	[m->skin release];
	memset(m, 0, sizeof(*m));
}
// The frame's entities as the game records them before the resolve: begin, then a draw per mob (none for NULL).
static void mmRecord(GiPixel *s, const MmMobs *m) {
	check(mc_gipixel_actor_begin(s, 1) == 1, "entity recording begins");
	if (!m) return;
	for (int i = 0; i < m->draws; i++)
		check(mc_gipixel_actor_record(s, m->vertices, (uint64_t)i * 24 * sizeof(PlayerVertex), 6, sizeof(PlayerVertex), 12, 20,
		                              m->skin, .1f) == 1, "mob draw recorded");
}
static void mmBlock(GiCell *cells, int n, int x, int y, int z, float albedo) {
	GiCell *b = cells + giIndex(x, y, z, n);
	memset(b, 0, sizeof(*b));
	b->sky[0] = 1;
	b->albedo[0] = b->albedo[1] = b->albedo[2] = albedo;
	b->albedo[3] = 1;
}
static void mmLamp(GiCell *cells, int n, const int at[3]) {
	mmBlock(cells, n, at[0], at[1], at[2], .5f);
	GiCell *l = cells + giIndex(at[0], at[1], at[2], n);
	l->emission[0] = 6, l->emission[1] = 4.5f, l->emission[2] = 3;
}
// Distance along the ray (o, d) to the box grown by grow on every side, or -1.
static double mmRayBox(const double o[3], const double d[3], MmBox b, double grow) {
	double t0 = 0, t1 = 1e9;
	for (int k = 0; k < 3; k++) {
		double lo = b.lo[k] - grow, hi = b.hi[k] + grow;
		if (fabs(d[k]) < 1e-12) {
			if (o[k] < lo || o[k] > hi) return -1;
			continue;
		}
		double a = (lo - o[k]) / d[k], c = (hi - o[k]) / d[k];
		t0 = fmax(t0, fmin(a, c));
		t1 = fmin(t1, fmax(a, c));
	}
	return t0 <= t1 ? t0 : -1;
}
// Whether texel (tx, ty)'s view ray, mirrored at position[axis] = plane, comes within grow of box (no terrain test).
static bool mmMirroredNear(const GiPixelParams *p, int tx, int ty, int axis, double plane, MmBox box, double grow) {
	float px = (tx + .5f) * p->screen.x / p->screen.z, py = (ty + .5f) * p->screen.y / p->screen.w;
	double o[3], d[3];
	glRay(p, px, py, o, d);
	if (d[axis] >= 0) return false;
	double t = (plane - o[axis]) / d[axis], s[3], m[3];
	for (int k = 0; k < 3; k++) {
		s[k] = o[k] + d[k] * t;
		m[k] = k == axis ? -d[k] : d[k];
	}
	return mmRayBox(s, m, box, grow) >= 0;
}
// The opaque depth with box drawn into it where the eye sees it before the terrain (reversed Z, as wrDepth). Returns the
// pixels it covers.
static int mmDepthBox(float *depth, const GiPixelParams *p, simd_float4x4 viewProj, int w, int h, MmBox box) {
	int covered = 0;
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			double o[3], d[3];
			glRay(p, x + .5f, y + .5f, o, d);
			double t = mmRayBox(o, d, box, 0);
			if (t <= 0) continue;
			simd_float4 world = {o[0] + d[0] * t + p->grid.x, o[1] + d[1] * t + p->grid.y, o[2] + d[2] * t + p->grid.z, 1};
			simd_float4 clip = simd_mul(viewProj, world);
			float z = clip.z / clip.w;
			if (z > depth[y * w + x]) { // (reversed Z: nearer is larger)
				depth[y * w + x] = z;
				covered++;
			}
		}
	return covered;
}
static double mmLuma(const float *c) {
	return .2126 * c[0] + .7152 * c[1] + .0722 * c[2];
}

static void checkMirrorMobs(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                            GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the mirror fixtures use the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.control = (simd_uint4){1, 1, 0, 1};
	simd_float3 toGrid = {16, 12, 24};
	const uint8_t half[4] = {188, 188, 188, 255}; // sRGB 188: linear .503
	id<MTLTexture> skin = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, half);
	_Float16 none[4] = {0, 0, 0, 1}, base[4] = {.5, .5, .5, 1};
	fill(enc, s->replaced, none, 8);
	glIds();
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 8, 0);
	int failures = 0;
	// ---- (a) presence and brightness against terrain ----
	struct {
		bool water, night;
		int scale;
	} cases[] = {{true, false, 1}, {true, true, 1}, {false, false, 1}, {false, false, 2}};
	for (int ci = 0; ci < 4; ci++) {
		bool water = cases[ci].water, night = cases[ci].night;
		int scale = cases[ci].scale;
		// The shapes: the pillar (on screen) and, over the water, a block floating above the eye's height (off screen).
		MmBox shapes[2];
		int count = water ? 2 : 1;
		if (water) {
			shapes[0] = (MmBox){{12, 8, 11}, {13, 11, 12}};
			shapes[1] = (MmBox){{12, 12, 7}, {13, 13, 8}};
		} else
			shapes[0] = (MmBox){{13, 6, 17}, {14, 8, 18}};
		int lamp[3] = {water ? 15 : 11, water ? 9 : 7, water ? 13 : 15};
		int axis = water ? 1 : 2;
		double plane = water ? 8.875 : 15;
		p.settings = (simd_float4){1, 0, 0, 1};
		p.sun = night ? (simd_float4){0} : (simd_float4){3, 2.7f, 2.4f, 0};
		p.sky = night ? (simd_float4){0} : (simd_float4){.2f, .28f, .4f, 0};
		simd_float3 sunDir = water ? (simd_float3){0, .9f, .4359f} : simd_normalize((simd_float3){.5f, .7f, -.5f});
		p.lightDir = (simd_float4){sunDir.x, sunDir.y, sunDir.z, 0};
		simd_float4x4 view = wrPitch(water ? 16 : 15), viewProj = simd_mul(proj, view);
		p.view = view;
		p.invViewProj = simd_inverse(viewProj);
		p.prevViewProj = viewProj;
		mc_gipixel_glass_reflections(s, !water);
		mc_gipixel_glass_scale(s, scale);
		MmMobs mobs = mmMobs(enc->ctx->device, shapes, count, toGrid, skin);
		// runs: 0 terrain shapes, 1 mobs, 2 nothing, 3 mobs with the switch off
		float *mirror[4];
		for (int run = 0; run < 4; run++) {
			if (water) wrScene(cells, n, 0);
			else {
				glWall = 14;
				glScene(cells, n, GL_CLEAR_BLOCK, 2);
				for (int z = 0; z < n; z++) // an open roof and low walls: sun and sky reach the shapes
					for (int y = 10; y < n; y++)
						for (int x = 0; x < n; x++) {
							GiCell *c = cells + giIndex(x, y, z, n);
							if (c->albedo[3] != 1) continue;
							memset(c, 0, sizeof(*c));
							c->sky[0] = 1;
						}
			}
			if (night) mmLamp(cells, n, lamp);
			if (run == 0)
				for (int i = 0; i < count; i++)
					for (int y = (int)shapes[i].lo[1]; y < (int)shapes[i].hi[1]; y++)
						mmBlock(cells, n, (int)shapes[i].lo[0], y, (int)shapes[i].lo[2], .5f);
			publish(g, cells, gp);
			float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
			if (water && run == 0) {
				// The floating block is off screen: no pixel's view ray meets it.
				float *probe = calloc((size_t)w * h, sizeof(float));
				check(mmDepthBox(probe, &p, viewProj, w, h, shapes[1]) == 0, "the floating mob is out of the camera's view");
				free(probe);
			}
			wrUpload(enc, depth, opaque);
			wrUpload(enc, s->rasterDepth, opaque);
			free(opaque);
			mmRecord(s, run == 1 || run == 3 ? &mobs : NULL);
			mc_gipixel_reflection_actors(s, run != 3);
			mc_gipixel_player_look(s, 0);
			p.control.z = 470 + ci;
			if (water) {
				fill(enc, scene, base, 8);
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the mirror with mobs");
				finish(enc);
				mirror[run] = pixels(enc, mc_gipixel_water_reflection());
			} else {
				glFrame(s, g, enc, scene, depth, &p, NULL);
				mirror[run] = pixels(enc, mc_gipixel_glass_reflection());
			}
		}
		mc_gipixel_actor_begin(s, 0);
		GiPixelParams packed = p;
		packed.screen.z = s->w;
		packed.screen.w = s->h;
		// The CPU's walk needs the cells without the shapes (the mob runs' cells).
		if (water) wrScene(cells, n, 0);
		else {
			glScene(cells, n, GL_CLEAR_BLOCK, 2);
			for (int z = 0; z < n; z++)
				for (int y = 10; y < n; y++)
					for (int x = 0; x < n; x++) {
						GiCell *c = cells + giIndex(x, y, z, n);
						if (c->albedo[3] != 1) continue;
						memset(c, 0, sizeof(*c));
						c->sky[0] = 1;
					}
		}
		if (night) mmLamp(cells, n, lamp);
		const char *where = water ? (night ? "water, night" : "water, noon") : scale == 2 ? "glass, glassScale 2" : "glass";
		double sum[2][2][6] = {{{0}}}; // [shape][terrain, mob][face]
		int faceCount[2][6] = {{0}}, seen[2] = {0}, shown[2] = {0}, elsewhere = 0, changed = 0, offChanged = 0;
		for (int ty = 0; ty < s->h; ty++)
			for (int tx = 0; tx < s->w; tx++) {
				int i = ty * s->w + tx;
				const float *t = mirror[0] + 4 * i, *m = mirror[1] + 4 * i, *e = mirror[2] + 4 * i, *off = mirror[3] + 4 * i;
				bool tValid = water ? t[3] < 0 && t[0] >= 0 : t[3] > 0, mValid = water ? m[3] < 0 && m[0] >= 0 : m[3] > 0;
				offChanged += memcmp(off, e, 4 * sizeof(float)) != 0 || (water && memcmp(off + 4 * s->w * s->h, e + 4 * s->w * s->h,
				                                                                          4 * sizeof(float)) != 0);
				bool near = false;
				for (int k = 0; k < count; k++) {
					double at[3];
					int f = playerMirroredFace(cells, n, &packed, tx, ty, axis, plane,
					                           (PlayerBoxShape){{shapes[k].lo[0], shapes[k].lo[1], shapes[k].lo[2]},
					                                            {shapes[k].hi[0], shapes[k].hi[1], shapes[k].hi[2]}}, at);
					near = near || mmMirroredNear(&packed, tx, ty, axis, plane, shapes[k], .05);
					if (f < 0 || !tValid) continue;
					seen[k]++;
					double tl = mmLuma(t), ml = mValid ? mmLuma(m) : -1;
					shown[k] += mValid && fabs(ml - tl) <= .3 * tl + 1e-3;
					if (!mValid) continue;
					sum[k][0][f] += tl;
					sum[k][1][f] += ml;
					faceCount[k][f]++;
				}
				if (!near && (water || scale == 1)) {
					elsewhere++;
					changed += memcmp(m, e, 4 * sizeof(float)) != 0 || (water && memcmp(m + 4 * s->w * s->h, e + 4 * s->w * s->h,
					                                                                   4 * sizeof(float)) != 0);
				}
			}
		for (int k = 0; k < count; k++) {
			const char *what = k ? "floating mob (off screen)" : "pillar mob (on screen)";
			printf("MIRROR_MOBS %s, %s: %d of %d texels the geometry puts on it show it\n", where, what, shown[k], seen[k]);
			bool present = seen[k] >= 40 && shown[k] >= .98 * seen[k];
			failures += !present;
			check(present || getenv("GI_KEEP_GOING"), "a mob shows in the mirror where the geometry says it must");
			double brightest = 0;
			for (int f = 0; f < 6; f++)
				if (faceCount[k][f] >= 20) brightest = fmax(brightest, sum[k][0][f] / faceCount[k][f]);
			for (int f = 0; f < 6; f++) {
				if (faceCount[k][f] < 20) continue;
				double terrain = sum[k][0][f] / faceCount[k][f], mob = sum[k][1][f] / faceCount[k][f];
				bool lit = terrain >= .1 * brightest && terrain > 1e-3;
				printf("MIRROR_MOBS %s, %s, face %s%s%s: terrain %.4f, mob %.4f (%.3f), %d texels\n", where, what, (f & 1) ? "-" : "+",
				       f / 2 == 0 ? "x" : f / 2 == 1 ? "y" : "z", lit ? "" : " (unlit)", terrain, mob, terrain > 1e-6 ? mob / terrain : 0,
				       faceCount[k][f]);
				if (!lit) continue;
				bool ok = fabs(mob / terrain - 1) < .05;
				failures += !ok;
				check(ok || getenv("GI_KEEP_GOING"), "a mob in the mirror is as bright as terrain of its albedo in its place");
			}
		}
		if (water || scale == 1) {
			printf("MIRROR_MOBS %s: %d of %d texels away from the mobs differ from the mirror without them\n", where, changed, elsewhere);
			failures += changed != 0;
			check(changed == 0 || getenv("GI_KEEP_GOING"), "the mobs change no mirror texel away from them");
		}
		printf("MIRROR_MOBS %s, mobs switch off: %d texels differ from the mirror without mobs\n", where, offChanged);
		failures += offChanged != 0;
		check(offChanged == 0 || getenv("GI_KEEP_GOING"), "with the mobs switch off the mirror is the one without mobs");
		for (int run = 0; run < 4; run++) free(mirror[run]);
		mmFree(&mobs);
	}
	mc_gipixel_glass_scale(s, 1);
	mc_gipixel_glass_reflections(s, 0);
	// The water pool at noon for (b)-(d).
	p.settings = (simd_float4){1, 0, 0, 1};
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	p.lightDir = (simd_float4){0, .9f, .4359f, 0};
	simd_float4x4 view = wrPitch(16), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	GiPixelParams packed = p;
	packed.screen.z = s->w;
	packed.screen.w = s->h;
	MmBox pillar = {{12, 8, 11}, {13, 11, 12}};
	MmMobs mobs = mmMobs(enc->ctx->device, &pillar, 1, toGrid, skin);
	wrScene(cells, n, 0);
	publish(g, cells, gp);
	// ---- (b) on-screen reads ----
	{
		float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
		float *drawn = malloc((size_t)w * h * sizeof(float));
		memcpy(drawn, opaque, (size_t)w * h * sizeof(float));
		check(mmDepthBox(drawn, &p, viewProj, w, h, pillar) > 500, "the pillar mob is in the camera's view");
		float *mirror[3], *image = NULL;
		// runs: 0 traced (no reads), 1 reads without the mob in the depth, 2 reads with it
		for (int run = 0; run < 3; run++) {
			wrUpload(enc, depth, run == 2 ? drawn : opaque);
			wrUpload(enc, s->rasterDepth, run == 2 ? drawn : opaque);
			mc_gipixel_reflection_light(s, 8, run != 0);
			mmRecord(s, &mobs);
			mc_gipixel_reflection_actors(s, 1);
			fill(enc, scene, base, 8);
			p.control.z = 480 + run;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the on-screen reads");
			finish(enc);
			mirror[run] = pixels(enc, mc_gipixel_water_reflection());
			if (run == 2) image = pixels(enc, scene);
		}
		int refused = 0, refusedSame = 0, looked = 0, lookedRight = 0, unsure = 0;
		float exposure = ((float *)testGpu.contents)[44];
		for (int ty = 0; ty < s->h; ty++)
			for (int tx = 0; tx < s->w; tx++) {
				double at[3];
				int f = playerMirroredFace(cells, n, &packed, tx, ty, 1, 8.875,
				                           (PlayerBoxShape){{12, 8, 11}, {13, 11, 12}}, at);
				int i = ty * s->w + tx;
				const float *traced = mirror[0] + 4 * i, *without = mirror[1] + 4 * i, *with = mirror[2] + 4 * i;
				if (f < 0 || !(traced[3] < 0 && traced[0] >= 0)) continue;
				refused++;
				refusedSame += memcmp(traced, without, 3 * sizeof(float)) == 0;
				if (!(with[3] < 0)) continue; // (the mob in the depth hides this texel's water)
				WaterRef r = {0};
				for (int k = 0; k < 3; k++) {
					r.hit[k] = at[k];
					r.normal[k] = 0;
				}
				r.normal[f / 2] = (f & 1) ? -1 : 1;
				float expected[3];
				int rule = wrOnScreen(&p, viewProj, drawn, image, exposure, &r, expected);
				if (rule < 0) {
					unsure++;
					continue;
				}
				if (rule == 0) continue;
				looked++;
				bool ok = true;
				for (int k = 0; k < 3; k++) ok &= fabs(with[k] - expected[k]) <= 2e-3 * fabs(expected[k]) + 2e-3;
				lookedRight += ok;
			}
		printf("MIRROR_MOBS on-screen reads: not in the depth, %d of %d mob texels keep the traced value; in the depth, %d of %d "
		       "read the composed frame where they project (%d too close to the rule's thresholds)\n",
		       refusedSame, refused, lookedRight, looked, unsure);
		bool ok = refused >= 40 && refusedSame == refused && looked >= 40 && lookedRight >= .99 * looked;
		failures += !ok;
		check(ok || getenv("GI_KEEP_GOING"), "a mob the eye sees reads the composed frame, one it does not is traced");
		for (int run = 0; run < 3; run++) free(mirror[run]);
		free(image);
		free(drawn);
		free(opaque);
	}
	mc_gipixel_reflection_light(s, 8, 0);
	float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	// ---- (c) the player is not hit twice ----
	{
		PlayerVertex body[24];
		playerLightBox(body, (simd_float3){18, 8, 11}, (simd_float3){19, 10, 12}, toGrid);
		const uint8_t white[4] = {255, 255, 255, 255};
		id<MTLTexture> bodySkin = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, white);
		GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)bodySkin, 0, 6, .1f, 0};
		// runs: 0 mob alone, 1 mob and player (structure, placement check), 2 the same with "Your body", 3 mob and "Your body"
		// with "You in reflections" off
		const uint32_t looks[4] = {0, 1, 1 | 4, 4 | 32};
		float *mirror[4];
		for (int run = 0; run < 4; run++) {
			mmRecord(s, &mobs);
			mc_gipixel_reflection_actors(s, 1);
			if (run) check(mc_gipixel_player_set(s, body, 6, &draw, 1, 0) == 1, "player model kept");
			mc_gipixel_player_look(s, looks[run]);
			fill(enc, scene, base, 8);
			p.control.z = 490 + run;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the mob beside the player");
			finish(enc);
			mirror[run] = pixels(enc, mc_gipixel_water_reflection());
			if (run >= 2) check(mc_gipixel_player_light_quads(s) == 6, "the player's model in GI's entity trace");
		}
		mc_gipixel_player_look(s, 0);
		mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
		size_t bytes = (size_t)s->w * s->h * 2 * 4 * sizeof(float);
		int magenta = 0, figureTexels = 0, mobTexels = 0;
		for (int ty = 0; ty < s->h; ty++)
			for (int tx = 0; tx < s->w; tx++) {
				double at[3];
				int i = ty * s->w + tx;
				const float *c = mirror[2] + 4 * i;
				if (playerMirroredFace(cells, n, &packed, tx, ty, 1, 8.875, (PlayerBoxShape){{18, 8, 11}, {19, 10, 12}}, at) >= 0 &&
				    c[3] < 0) {
					figureTexels++;
					magenta += c[1] == 0 && c[0] > 90 && c[0] == c[2];
				}
				if (playerMirroredFace(cells, n, &packed, tx, ty, 1, 8.875, (PlayerBoxShape){{12, 8, 11}, {13, 11, 12}}, at) >= 0 &&
				    mirror[3][4 * i + 3] < 0)
					mobTexels += mirror[3][4 * i] >= 0;
			}
		bool once = !memcmp(mirror[1], mirror[2], bytes), away = !memcmp(mirror[0], mirror[3], bytes);
		printf("MIRROR_MOBS the player beside a mob: %d of %d of the player's texels the placement colour with \"Your body\" on; "
		       "mirror %s without it; with \"You in reflections\" off the mirror %s the mob's alone (mob on %d texels)\n",
		       magenta, figureTexels, once ? "the same as" : "differs from", away ? "is" : "is not", mobTexels);
		bool ok = figureTexels >= 40 && magenta == figureTexels && once && away && mobTexels >= 40;
		failures += !ok;
		check(ok || getenv("GI_KEEP_GOING"), "the player's model is hit once, through its own structure, beside the mobs");
		for (int run = 0; run < 4; run++) free(mirror[run]);
		[bodySkin release];
	}
	// ---- (d) a held camera under two TAA jitters ----
	{
		const float jitter[2][2] = {{.45f, .3f}, {-.4f, -.45f}};
		float *mirror[2];
		for (int f = 0; f < 2; f++) {
			simd_float4x4 shift = matrix_identity_float4x4;
			shift.columns[3].x = 2 * jitter[f][0] / w;
			shift.columns[3].y = 2 * jitter[f][1] / h;
			simd_float4x4 jittered = simd_mul(shift, proj), jv = simd_mul(jittered, view);
			GiPixelParams q = p;
			q.projection = jittered;
			q.invViewProj = simd_inverse(jv);
			q.prevViewProj = jv;
			float *o = wrDepth(cells, n, &q, jv, w, h);
			wrUpload(enc, depth, o);
			wrUpload(enc, s->rasterDepth, o);
			free(o);
			mmRecord(s, &mobs);
			mc_gipixel_reflection_actors(s, 1);
			fill(enc, scene, base, 8);
			q.control.z = 495 + f;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &q) >= 1, "jittered resolve of the held pool with a mob");
			finish(enc);
			mirror[f] = pixels(enc, mc_gipixel_water_reflection());
		}
		int texels = s->w * s->h, waterTexels = 0, same = 0, mob = 0;
		for (int i = 0; i < texels; i++) {
			const float *a = mirror[0] + 4 * i, *b = mirror[1] + 4 * i, *a2 = a + 4 * texels, *b2 = b + 4 * texels;
			if (a[3] >= 0 && b[3] >= 0) continue;
			waterTexels++;
			int tx = i % s->w, ty = i / s->w;
			double at[3];
			mob += playerMirroredFace(cells, n, &packed, tx, ty, 1, 8.875, (PlayerBoxShape){{12, 8, 11}, {13, 11, 12}}, at) >= 0;
			bool equal = true;
			for (int c = 0; c < 4 && equal; c++)
				equal = fabsf(a[c] - b[c]) <= 1e-3f * fmaxf(1, fabsf(a[c])) && fabsf(a2[c] - b2[c]) <= 1e-3f * fmaxf(1, fabsf(a2[c]));
			same += equal;
		}
		printf("MIRROR_MOBS two jitters, held camera: %d of %d water texels the same (%d on the mob)\n", same, waterTexels, mob);
		bool ok = waterTexels > texels / 8 && mob >= 40 && same == waterTexels;
		failures += !ok;
		check(ok || getenv("GI_KEEP_GOING"), "a held camera's mirror with mobs does not move with TAA's jitter");
		for (int f = 0; f < 2; f++) free(mirror[f]);
	}
#ifndef GI_MIRROR_MOTION_BASE
	// ---- (e) a moving mob under the mirrors' history (mcopt.shade.ptgi.test.reflections.history) ----
	// The pillar mob walks a quarter block a frame over the pool for 8 frames under a held camera, the history on; the last
	// frame must be the frame a fresh mirror without history gives for the mob where it stands: no texel keeps the mob where
	// it was (a smear) or terrain where it now is.
	{
		simd_float4x4 jv = simd_mul(proj, view);
		GiPixelParams q = p;
		q.projection = proj;
		q.invViewProj = simd_inverse(jv);
		q.prevViewProj = jv;
		float *o = wrDepth(cells, n, &q, jv, w, h);
		wrUpload(enc, depth, o);
		wrUpload(enc, s->rasterDepth, o);
		free(o);
		float *mirror[2] = {NULL, NULL};
		for (int run = 0; run < 2; run++) {
			mc_gipixel_mirror_history(s, run ? 0 : 8);
			for (int f = run ? 8 : 0; f <= 8; f++) {
				MmBox box = {{10 + .25 * f, 8, 11}, {11 + .25 * f, 11, 12}};
				MmMobs walker = mmMobs(enc->ctx->device, &box, 1, toGrid, skin);
				mmRecord(s, &walker);
				mc_gipixel_reflection_actors(s, 1);
				fill(enc, scene, base, 8);
				q.control.z = 600 + 20 * run + f;
				q.control.w = f == (run ? 8 : 0);
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &q) >= 1, "resolve the pool with a walking mob");
				finish(enc);
				mmFree(&walker);
			}
			mirror[run] = pixels(enc, mc_gipixel_water_reflection());
		}
		int texels = s->w * s->h, waterTexels = 0, differ = 0;
		for (int i = 0; i < texels; i++) {
			const float *a = mirror[0] + 4 * i, *b = mirror[1] + 4 * i;
			if (a[3] >= 0 && b[3] >= 0) continue;
			waterTexels++;
			bool equal = true;
			for (int c = 0; c < 4 && equal; c++) equal = fabsf(a[c] - b[c]) <= 2e-3f * fmaxf(1, fabsf(b[c]));
			differ += !equal;
		}
		printf("MIRROR_MOBS a mob walking under the history: %d of %d water texels differ from a fresh mirror of its last place\n",
		       differ, waterTexels);
		bool ok = waterTexels > texels / 8 && differ == 0;
		failures += !ok;
		check(ok || getenv("GI_KEEP_GOING"), "a walking mob leaves no trail in the mirror's history");
		for (int run = 0; run < 2; run++) free(mirror[run]);
		mc_gipixel_mirror_history(s, 0);
	}
#endif
	mc_gipixel_actor_begin(s, 0);
	mc_gipixel_reflection_actors(s, 0);
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_reflections(s, 0);
	mmFree(&mobs);
	[skin release];
	check(!failures, "the mobs in the mirrors pass every case");
	if (!failures) printf("PASS mobs in the traced mirrors: shown where the geometry puts them, on and off screen, as bright as terrain of their "
	       "albedo (water noon and night, glass at both scales), nothing else changed, nothing with the switch off, the player hit "
	       "once, steady under jitter, no trail under the history\n");
}

// GI_MIRROR_MOBS_COST: see the top of this file. ABCDDCBA blocks of 24 frames (the first 4 of each left out).
static void mirrorMobsCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings.y = 0;
	p.control = (simd_uint4){1, 2, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	simd_float3 toGrid = {16, 12, 24};
	wrScene(cells, n, 2);
	publish(g, cells, gp);
	simd_float4x4 view = wrPitch(16), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	_Float16 base[4] = {.5, .5, .5, 1};
	fill(enc, scene, base, 8);
	finish(enc);
	const uint8_t half[4] = {188, 188, 188, 255};
	id<MTLTexture> skin = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, half);
	// 20 mob-sized boxes (0.9 wide, 1.6 high, 1.4 long) standing on the riverbed in front of the wall, 0.7 above the water,
	// and the same 20 floating behind the eye, where no mirrored ray goes.
	MmBox near[20], away[20];
	for (int i = 0; i < 20; i++) {
		double x = 5 + (i % 5) * 5, z = 7 + (i / 5) * 3;
		near[i] = (MmBox){{x, 8, z}, {x + .9, 9.6, z + 1.4}};
		away[i] = (MmBox){{x, 14, 27 + (i / 5)}, {x + .9, 15.6, 28.4 + (i / 5)}};
	}
	MmMobs mobs[2] = {mmMobs(enc->ctx->device, near, 20, toGrid, skin), mmMobs(enc->ctx->device, away, 20, toGrid, skin)};
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_actors(s, 1);
	mc_gi_timing_enable(1);
	// states: 0 no entities, 1 the mobs over the pool, 2 the mobs behind the eye, 3 the mobs over the pool with the mobs switch
	// off (the mirror's pipeline without them, with the entities in the rest of GI as in 1)
	const MmMobs *recorded[4] = {NULL, &mobs[0], &mobs[1], &mobs[0]};
	for (int state = 0; state < 4; state++)
		for (int i = 0; i < 8; i++) {
			mmRecord(s, recorded[state]);
			mc_gipixel_reflection_actors(s, state != 3);
			p.control.z++;
			p.control.w = i == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "warm-up resolve");
			finish(enc);
		}
	usleep(30000);
	const int order[8] = {0, 1, 2, 3, 3, 2, 1, 0}, frames = 24;
	float *reflect[4], *total[4];
	int count[4] = {0};
	for (int k = 0; k < 4; k++) {
		reflect[k] = calloc(2 * frames, sizeof(float));
		total[k] = calloc(2 * frames, sizeof(float));
	}
	for (int b = 0; b < 8; b++) {
		int state = order[b];
		mc_gipixel_reflection_actors(s, state != 3);
		for (int i = 0; i < frames; i++) {
			mmRecord(s, recorded[state]);
			p.control.z++;
			p.control.w = 0;
			mc_gi_timing_enable(0);
			mc_gi_timing_enable(1);
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "timed resolve");
			finish(enc);
			float v[GI_TIMING_VALUES];
			check(readTimes(v) > 0, "a timed frame reports its stage times");
			if (i < 4) continue;
			reflect[state][count[state]] = v[GI_TIMING_REFLECT];
			total[state][count[state]++] = v[GI_TIMING_TOTAL];
		}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_actor_begin(s, 0);
	mc_gipixel_reflection_actors(s, 0);
	mc_gipixel_reflections(s, 0);
	const char *names[4] = {"no entities", "20 mobs over the pool", "20 mobs behind the eye", "20 mobs over the pool, mobs switch off"};
	for (int k = 0; k < 4; k++) {
		float q[3], t[3];
		wrQuartiles(reflect[k], count[k], q);
		wrQuartiles(total[k], count[k], t);
		printf("MIRROR_MOBS_COST %s: mirror stage median %.3f ms (quartiles %.3f-%.3f), GI total %.3f ms (%.3f-%.3f), %d frames\n",
		       names[k], q[1], q[0], q[2], t[1], t[0], t[2], count[k]);
		free(reflect[k]);
		free(total[k]);
	}
	mmFree(&mobs[0]);
	mmFree(&mobs[1]);
	[skin release];
}
