// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_ENTITY_LIGHTS=1: entity and effect lights (mcopt.shade.ptgi.test.entityLights, GI_TEST_ENTITY_LIGHTS, function
// constant 47). The game's Java side (GiEntityLights, DynLights) tags lights in the moving-light ring: shape.w = -1 - r
// for a mobile light (r its reactivity), -4 for a brief event. With the switch on, the compute filter keeps their direct
// light out of its history. These cases publish such lights from here, as the ring carries them, through the real resolve
// (`check <shaders> 192 compute 2`, GI_HEIGHT=128; GI_ENTITY_CASES picks any of i, m, f, n):
//   i  identity: with the switch on and no light tagged, raw and filtered frames equal the switch off's, bit for bit
//   m  a light walking at mob speed (1/16 block a frame, 3.75 blocks a second at 60 fps) across a wall 1.5 blocks in front of
//      it: how many frames the lit region trails the light, how many the region it left stays lit, and both after it stops
//   f  a one-frame and a half-second (30-frame) flash beside a dim placed lamp: the light on the flash frame, the level the
//      frame after, and the history there and elsewhere
//   n  64 small lights moving at once: no light lost or added (mean against the switch off), every texel finite
// Each case runs the switch off (the light as DynLights gives it today) beside on. GI_ENTITY_ASSERT=1 asserts what the
// switch must achieve. GI_ENTITY_COST=1 instead times the trace and the filter with 0, 8 and 64 lights, the switch off and
// on in alternate frames (run it at 960x600 for the game's 480x300 trace grid).
typedef struct {
	MovingTestFrame *ring;
	int count;
} EntityRing;

static RobustScene entityScene(void) {
	// a wall 9 blocks ahead, seen 13.5 blocks wide and 9 high at 192x128
	RobustScene sc = {.side = 32, .base = {-10, -8.5f, -16}, .p00 = 2.f * 128 / 192, .p11 = 2, .wall = 9};
	return sc;
}
static void entityRoom(GiCell *cells, bool floor, bool lamp) {
	memset(cells, 0, (size_t)32 * 32 * 32 * sizeof(*cells));
	robustWall(cells, 32, 6, .8f);
	if (floor)
		for (int z = 0; z < 32; z++) for (int y = 0; y <= 4; y++) for (int x = 0; x < 32; x++) {
			GiCell *c = cells + giIndex(x, y, z, 32);
			c->albedo[0] = c->albedo[1] = c->albedo[2] = .6f;
			c->albedo[3] = 1;
		}
	// a dim lamp to the side keeps a settled level on the whole wall
	if (lamp) {
		const float dim[3] = {.25f, .2f, .15f};
		memcpy(cells[giIndex(4, 11, 8, 32)].emission, dim, sizeof(dim));
	}
}
static MovingTestSource entityLamp(simd_float3 at, float reach, simd_float3 color, float core, float tag) {
	return (MovingTestSource){.position = {at.x, at.y, at.z, reach}, .color = {color.x, color.y, color.z, 1}, .shape = {core, 0, 0, tag},
	                          .volume = {0, 0, 0, -1}};
}
// The ring as the game fills it: every light in every cell (the worst case: all of them reach every receiver).
static void entityPublish(MovingTestFrame *ring, int count) {
	uint64_t mask = count >= 64 ? ~0ull : (1ull << count) - 1;
	movingMask(ring, (uint32_t)mask, (uint32_t)(mask >> 32));
}
static bool entityTagged(const MovingTestFrame *ring, int count) {
	for (int i = 0; i < count; i++) if (ring->lights[i].shape.w < 0) return true;
	return false;
}
// One resolve with the ring as it stands: p.moving.w as giSourceMode gives it (2 with a tagged light) and the switch bit.
static void entityResolve(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, MovingTestFrame *ring,
                          int count, bool on, uint32_t extra, unsigned sequence, bool reset) {
	p.moving = (simd_float4){1, 1, 1, count == 0 ? 0 : on && entityTagged(ring, count) ? 2 : 1};
	p.control = (simd_uint4){1 | extra | (on ? GI_TEST_ENTITY_LIGHTS : 0), 2, sequence, reset};
	int method = mc_gipixel_resolve(s, g, e, scene, depth, &p);
	check(method == (p.settings.z > 1.5f ? 3 : 1), "entity light resolve");
	if (on && p.settings.z > 1.5f && count) check(s->separatedHand == entityTagged(ring, count), "tagged entity lights take the separate channel");
}
// Unfiltered eight-path reference luminance of the ring as it stands (tags read as ordinary lights: full light).
static float *entityReference(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, const RobustScene *sc,
                              MovingTestFrame *ring, int count, unsigned frames, unsigned seed, RobustTexel *texels) {
	simd_float4x4 previous = robustProjection(sc);
	float previousCamera = 0;
	robustCamera(&p, sc, 0, (simd_float2){0, 0}, &previous, &previousCamera);
	robustRaster(s, e, depth, sc, 0, (simd_float2){0, 0}, false, texels);
	p.settings = (simd_float4){1, 1, 0, 3};
	p.moving = (simd_float4){1, 1, 1, count ? 1 : 0};
	const int n = s->w * s->h;
	float *sum = calloc(n, sizeof(float));
	MovingTestFrame saved = *ring;
	for (int i = 0; i < count; i++) ring->lights[i].shape.w = 0;
	for (unsigned f = 0; f < frames; f++) {
		@autoreleasepool {
			p.control = (simd_uint4){8, 2, seed + f, f == 0};
			check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "entity light reference");
			float *raw = pixels(e, s->raw);
			for (int i = 0; i < n; i++) sum[i] += raw[4*i+3] < .5f ? NAN : robustLuma(raw, i) / frames;
			free(raw);
		}
	}
	*ring = saved;
	return sum;
}
static double entityRegion(const float *values, int stride, int channel, const uint8_t *mask, int n, bool luma) {
	double sum = 0;
	int k = 0;
	for (int i = 0; i < n; i++) if (mask[i]) { sum += luma ? robustLuma(values, i) : values[stride * i + channel]; k++; }
	return k ? sum / k : 0;
}

// (i) A moving untagged light: frames with the switch on equal those with it off, bit for bit (the variant compiled with
// constant 47 decodes nothing it is not given).
static void entityIdentity(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, MovingTestFrame *ring) {
	const RobustScene sc = entityScene();
	RobustTexel *texels = malloc(s->w * s->h * sizeof(*texels));
	const int n = s->w * s->h;
	float *frames[2][24] = {};
	for (int on = 0; on < 2; on++) {
		simd_float4x4 previous = robustProjection(&sc);
		float previousCamera = 0;
		for (int f = 0; f < 24; f++) {
			@autoreleasepool {
				ring->lights[0] = entityLamp((simd_float3){-2 + .25f * f, 0, -7.5f}, 15, (simd_float3){1, .8f, .6f}, .75f, .75f);
				ring->lights[1] = entityLamp((simd_float3){2, 1, -6}, 10, (simd_float3){.3f, .5f, 1}, .75f, 0);
				ring->powerChange[0] = f == 0;
				entityPublish(ring, 2);
				simd_float2 jitter = robustJitter(f, (int)depth.width, (int)depth.height);
				robustCamera(&p, &sc, 0, jitter, &previous, &previousCamera);
				robustRaster(s, e, depth, &sc, 0, jitter, false, texels);
				entityResolve(s, g, e, scene, depth, p, ring, 2, on, 0, 91000 + f, f == 0);
				float *raw = pixels(e, s->raw), *out = pixels(e, s->output);
				frames[on][f] = malloc(n * 8 * sizeof(float));
				memcpy(frames[on][f], raw, n * 4 * sizeof(float));
				memcpy(frames[on][f] + 4 * n, out, n * 4 * sizeof(float));
				free(raw); free(out);
			}
		}
	}
	int same = 0;
	for (int f = 0; f < 24; f++) {
		same += !memcmp(frames[0][f], frames[1][f], n * 8 * sizeof(float));
		free(frames[0][f]); free(frames[1][f]);
	}
	printf("ENTITY-IDENTITY untagged lights, switch on against off: %d of 24 raw and filtered frames identical\n", same);
	fflush(stdout);
	check(same == 24, "the entity-light switch changes nothing for lights it is not given");
	free(texels);
}

// Frames from `from` until a progress curve first reaches .9 (-1: never).
static int entityReach(const double *progress, int from, int to) {
	for (int f = from; f < to; f++) if (progress[f] >= .9) return f;
	return -1;
}

// (m) A light walks 8 blocks across the wall at 1/16 block a frame, then stops.
typedef struct { double lagArriving, lagLeaving, error; int stopArriving, stopLeaving, shiftArriving, shiftLeaving; double match; } EntityWalk;
static EntityWalk entityWalk(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, MovingTestFrame *ring,
                             float **refs, int refCount, const uint8_t *rising, const uint8_t *falling, int mode, const char *label) {
	const RobustScene sc = entityScene();
	const int n = s->w * s->h, settle = 96, steps = 128, hold = 96, frames = settle + steps + hold;
	const float speed = 1.f / 16, x0 = -4;
	RobustTexel *texels = malloc(n * sizeof(*texels));
	double *outArriving = calloc(frames, sizeof(double)), *outLeaving = calloc(frames, sizeof(double));
	double *trueArriving = calloc(frames, sizeof(double)), *trueLeaving = calloc(frames, sizeof(double));
	double a0 = 0, a1 = 0, l0 = 0, l1 = 0, error = 0, lagMatch = 0;
	int errorFrames = 0, matchFrames = 0;
	for (int i = 0; i < n; i++) {
		if (rising[i]) { a0 += refs[0][i]; a1 += refs[refCount - 1][i]; }
		if (falling[i]) { l0 += refs[0][i]; l1 += refs[refCount - 1][i]; }
	}
	simd_float4x4 previous = robustProjection(&sc);
	float previousCamera = 0;
	const bool on = mode >= 2;
	for (int f = 0; f < frames; f++) {
		@autoreleasepool {
			int k = f - settle;
			float along = k <= 0 ? 0 : fminf(k, steps) * speed;
			bool moving = k > 0 && k <= steps;
			// the reactivity DynLights gives it: 3 x the distance moved this frame
			float reactivity = moving ? 3 * speed : 0;
			ring->lights[0] = entityLamp((simd_float3){x0 + along, 0, -7.5f}, 15, (simd_float3){1, .8f, .6f}, .75f, on ? -1 - reactivity : reactivity);
			ring->powerChange[0] = 0;
			entityPublish(ring, 1);
			simd_float2 jitter = robustJitter(f, (int)depth.width, (int)depth.height);
			robustCamera(&p, &sc, 0, jitter, &previous, &previousCamera);
			robustRaster(s, e, depth, &sc, 0, jitter, false, texels);
			p.settings = (simd_float4){1, 1, 2, 3};
			entityResolve(s, g, e, scene, depth, p, ring, 1, on, mode & 1 ? GI_TRY_FILTER : 0, 120000 + 977 * mode + f, f == 0);
			float *out = pixels(e, s->output);
			// the reference where the light is now, between the two nearest of the half-block references
			float t = along * 2;
			int j = MIN((int)t, refCount - 2);
			float w = t - j;
			double sa = 0, sl = 0, ta = 0, tl = 0, err = 0, norm = 0;
			for (int i = 0; i < n; i++) {
				if (out[4*i+3] < .5f || isnan(refs[j][i])) continue;
				double now = (1 - w) * refs[j][i] + w * refs[j + 1][i], y = robustLuma(out, i);
				if (rising[i]) { sa += y; ta += now; }
				if (falling[i]) { sl += y; tl += now; }
				err += fabs(y - now); norm += now;
			}
			outArriving[f] = (sa - a0) / (a1 - a0); trueArriving[f] = (ta - a0) / (a1 - a0);
			outLeaving[f] = (sl - l0) / (l1 - l0); trueLeaving[f] = (tl - l0) / (l1 - l0);
			if (moving) { error += err / norm; errorFrames++; }
			// best-matching reference on the half-block steps: where the filtered image shows the light
			if (moving && k % 8 == 0) {
				double best = 1e30;
				int at = 0;
				for (int r = 0; r < refCount; r++) {
					double d = 0;
					for (int i = 0; i < n; i++) if (out[4*i+3] > .5f && !isnan(refs[r][i])) d += (robustLuma(out, i) - refs[r][i]) * (robustLuma(out, i) - refs[r][i]);
					if (d < best) { best = d; at = r; }
				}
				lagMatch += (k / 8 - at) * 8;
				matchFrames++;
			}
			free(out);
		}
	}
	EntityWalk r = {.error = error / errorFrames, .match = lagMatch / matchFrames};
	// frames the output's progress trails the light's own over each region, while it moves
	int ta = entityReach(trueArriving, settle, frames), oa = entityReach(outArriving, settle, frames);
	int tl = entityReach(trueLeaving, settle, frames), ol = entityReach(outLeaving, settle, frames);
	r.lagArriving = oa < 0 ? 999 : oa - ta;
	r.lagLeaving = ol < 0 ? 999 : ol - tl;
	// frames after it stops until each region is within 10% of its new level
	r.stopArriving = r.stopLeaving = -1;
	for (int f = settle + steps; f < frames; f++) {
		if (r.stopArriving < 0 && outArriving[f] >= .9) r.stopArriving = f - settle - steps;
		if (r.stopLeaving < 0 && outLeaving[f] >= .9) r.stopLeaving = f - settle - steps;
	}
	// the delay that best lines up each region's progress with the light's own over the walk
	int shift[2] = {};
	for (int region = 0; region < 2; region++) {
		const double *o = region ? outLeaving : outArriving, *t = region ? trueLeaving : trueArriving;
		double best = 1e30;
		for (int lag = 0; lag <= 48; lag++) {
			double d = 0;
			for (int f = settle + 48; f <= settle + steps; f++) d += fabs(o[f] - t[f - lag]);
			if (d < best) { best = d; shift[region] = lag; }
		}
	}
	r.shiftArriving = shift[0];
	r.shiftLeaving = shift[1];
	printf("ENTITY-WALK %-13s delay that best fits: lit region %d frames, region it left %d | 90%% of each change %.0f and %.0f frames after the light's own | "
	       "best-matching position %.1f frames behind | mean error while moving %.3f | at the stop %.3f and %.3f of the change, 90%% after %d and %d frames\n",
	       label, shift[0], shift[1], r.lagArriving, r.lagLeaving, r.match, r.error, outArriving[settle + steps], outLeaving[settle + steps],
	       r.stopArriving, r.stopLeaving);
	fflush(stdout);
	free(outArriving); free(outLeaving); free(trueArriving); free(trueLeaving); free(texels);
	return r;
}
static void entityWalks(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, MovingTestFrame *ring, GiParams gp) {
	const RobustScene sc = entityScene();
	GiCell *cells = malloc((size_t)32 * 32 * 32 * sizeof(*cells));
	entityRoom(cells, true, false);
	gp.info[0] = 32;
	publish(g, cells, &gp);
	const int n = s->w * s->h, refCount = 17;
	RobustTexel *texels = malloc(n * sizeof(*texels));
	float *refs[17];
	for (int r = 0; r < refCount; r++) {
		ring->lights[0] = entityLamp((simd_float3){-4 + .5f * r, 0, -7.5f}, 15, (simd_float3){1, .8f, .6f}, .75f, 0);
		entityPublish(ring, 1);
		refs[r] = entityReference(s, g, e, scene, depth, p, &sc, ring, 1, 64, 140000 + 64 * r, texels);
	}
	uint8_t *rising = malloc(n), *falling = malloc(n);
	robustMasks(refs[0], refs[refCount - 1], rising, falling, s->w, s->h);
	EntityWalk off = entityWalk(s, g, e, scene, depth, p, ring, refs, refCount, rising, falling, 0, "switch off");
	entityWalk(s, g, e, scene, depth, p, ring, refs, refCount, rising, falling, 1, "filter trial");
	EntityWalk on = entityWalk(s, g, e, scene, depth, p, ring, refs, refCount, rising, falling, 2, "switch on");
	entityWalk(s, g, e, scene, depth, p, ring, refs, refCount, rising, falling, 3, "on, trial too");
	if (getenv("GI_ENTITY_ASSERT")) {
		// The direct light follows on its own frame. What lags is the light the floor bounces onto the wall (about a tenth
		// of it), which stays in the history with the reactivity DynLights gives the light: measured 3 frames' delay, 90% of
		// each region's change 6 (arriving) and 10 (leaving) frames after the light's own, both at 90% when it stops.
		check(on.shiftArriving <= 4 && on.shiftLeaving <= 4, "a light walking at mob speed is followed within 4 frames, where it goes and where it left");
		check(on.lagArriving <= 12 && on.lagLeaving <= 12, "90% of the change follows the light's own within 12 frames");
		check(on.stopArriving >= 0 && on.stopArriving <= 2 && on.stopLeaving >= 0 && on.stopLeaving <= 2, "when it stops, both regions are at 90% within 2 frames");
		check(on.error < .25 * off.error, "while it walks, the image is closer to the light where it is than with the switch off");
	}
	for (int r = 0; r < refCount; r++) free(refs[r]);
	free(rising); free(falling); free(texels); free(cells);
}

// (f) A one-frame and a half-second flash beside a dim lamp that keeps the wall lit and its history settled.
static void entityFlashRun(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, MovingTestFrame *ring,
                           const float *before, const float *during, const uint8_t *region, const uint8_t *elsewhere, bool on, bool assert) {
	const RobustScene sc = entityScene();
	const int n = s->w * s->h, settle = 160, single = settle, longStart = settle + 64, longFrames = 30, frames = longStart + longFrames + 64;
	RobustTexel *texels = malloc(n * sizeof(*texels));
	double refBefore = entityRegion(before, 1, 0, region, n, false), refDuring = entityRegion(during, 1, 0, region, n, false);
	double refElsewhere = entityRegion(before, 1, 0, elsewhere, n, false);
	simd_float4x4 previous = robustProjection(&sc);
	float previousCamera = 0;
	double level[400] = {}, outside[400] = {}, age[400] = {}, ageOutside[400] = {};
	for (int f = 0; f < frames; f++) {
		@autoreleasepool {
			bool flash = f == single || (f >= longStart && f < longStart + longFrames);
			bool first = f == single || f == longStart, ended = f == single + 1 || f == longStart + longFrames;
			// an event as GiEntityLights tags it (-4); without the switch an ordinary light, reactive and restarting where it reaches
			ring->lights[0] = entityLamp((simd_float3){-4, 0, -7}, 8, (simd_float3){3, 3, 3}, 1.5f, on ? -4 : 1);
			ring->powerChange[0] = first ? 1 : 0;
			entityPublish(ring, flash ? 1 : 0);
			if (!flash) ring->info.x = 0;
			simd_float2 jitter = robustJitter(f, (int)depth.width, (int)depth.height);
			robustCamera(&p, &sc, 0, jitter, &previous, &previousCamera);
			robustRaster(s, e, depth, &sc, 0, jitter, false, texels);
			p.settings = (simd_float4){1, 1, 2, 3};
			entityResolve(s, g, e, scene, depth, p, ring, flash ? 1 : 0, on, 0, 160000 + 7919 * on + f, f == 0);
			(void)ended;
			float *out = pixels(e, s->output), *history = pixels(e, s->filter.color[s->filter.read]);
			level[f] = entityRegion(out, 4, 0, region, n, true);
			outside[f] = entityRegion(out, 4, 0, elsewhere, n, true);
			age[f] = entityRegion(history, 4, 3, region, n, false);
			ageOutside[f] = entityRegion(history, 4, 3, elsewhere, n, false);
			free(out); free(history);
		}
	}
	const char *name = on ? "switch on" : "switch off";
	double settled = 0;
	for (int f = settle - 16; f < settle; f++) settled += level[f] / 16;
	double longMean = 0;
	for (int f = longStart; f < longStart + longFrames; f++) longMean += level[f] / longFrames;
	printf("ENTITY-FLASH %-10s one frame: on the frame %.3f of the light | after it: +1 %+.4f +4 %+.4f +16 %+.4f of the level before | "
	       "history there %.0f before, %.0f after, elsewhere %.0f, %.0f\n", name, level[single] / refDuring,
	       level[single + 1] / settled - 1, level[single + 4] / settled - 1, level[single + 16] / settled - 1,
	       age[single - 1], age[single + 1], ageOutside[single - 1], ageOutside[single + 1]);
	printf("ENTITY-FLASH %-10s 30 frames: first frame %.3f, mean %.3f of the light | after it: +1 %+.4f +4 %+.4f +16 %+.4f | history there %.0f "
	       "before, %.0f after, elsewhere %.0f, %.0f | settled level %.4f of the reference, elsewhere %.4f\n", name, level[longStart] / refDuring,
	       longMean / refDuring, level[longStart + longFrames] / settled - 1, level[longStart + longFrames + 3] / settled - 1,
	       level[longStart + longFrames + 15] / settled - 1, age[longStart - 1], age[longStart + longFrames], ageOutside[longStart - 1],
	       ageOutside[longStart + longFrames], settled / refBefore, outside[settle - 1] / refElsewhere);
	fflush(stdout);
	if (assert) {
		check(fabs(level[single] / refDuring - 1) < .1 && fabs(level[longStart] / refDuring - 1) < .1 && fabs(longMean / refDuring - 1) < .05,
		      "a flash lights the wall fully on its own frames");
		check(fabs(level[single + 1] / settled - 1) < .02 && fabs(level[longStart + longFrames] / settled - 1) < .02,
		      "the frame after a flash is back at the level before it");
		check(age[single + 1] >= age[single - 1] && age[longStart + longFrames] >= age[longStart - 1] &&
		      ageOutside[single + 1] >= ageOutside[single - 1] && ageOutside[longStart + longFrames] >= ageOutside[longStart - 1],
		      "a flash shortens no history, where it shines or elsewhere");
	}
	free(texels);
}
static void entityFlashes(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, MovingTestFrame *ring, GiParams gp) {
	const RobustScene sc = entityScene();
	const int n = s->w * s->h;
	GiCell *cells = malloc((size_t)32 * 32 * 32 * sizeof(*cells));
	RobustTexel *texels = malloc(n * sizeof(*texels));
	gp.info[0] = 32;
	// The bounce the flash would give through a floor, which events leave out: a reference with the floor and one without.
	entityRoom(cells, true, true);
	publish(g, cells, &gp);
	ring->lights[0] = entityLamp((simd_float3){-4, 0, -7}, 8, (simd_float3){3, 3, 3}, 1.5f, 0);
	entityPublish(ring, 1);
	float *floorFlash = entityReference(s, g, e, scene, depth, p, &sc, ring, 1, 64, 170000, texels);
	ring->info.x = 0;
	float *floorDim = entityReference(s, g, e, scene, depth, p, &sc, ring, 0, 64, 171000, texels);
	entityRoom(cells, false, true);
	publish(g, cells, &gp);
	entityPublish(ring, 1);
	float *during = entityReference(s, g, e, scene, depth, p, &sc, ring, 1, 64, 172000, texels);
	ring->info.x = 0;
	float *before = entityReference(s, g, e, scene, depth, p, &sc, ring, 0, 64, 173000, texels);
	uint8_t *region = malloc(n), *elsewhere = malloc(n);
	double bounce = 0, full = 0;
	for (int i = 0; i < n; i++) {
		region[i] = !isnan(during[i]) && during[i] > 2 * before[i];
		elsewhere[i] = !isnan(during[i]) && during[i] < 1.05f * before[i];
		if (region[i] && !isnan(floorFlash[i]) && !isnan(floorDim[i])) { bounce += (floorFlash[i] - floorDim[i]) - (during[i] - before[i]); full += floorFlash[i] - floorDim[i]; }
	}
	int inRegion = 0, out = 0;
	for (int i = 0; i < n; i++) { inRegion += region[i]; out += elsewhere[i]; }
	printf("ENTITY-FLASH region %d texels, elsewhere %d | with a floor, %.1f%% of the flash's light on the wall arrives by bounce, "
	       "which events leave out\n", inRegion, out, 100 * bounce / full);
	check(inRegion > n / 20 && out > n / 20, "the flash lights part of the wall and leaves part of it");
	const bool assert = getenv("GI_ENTITY_ASSERT") != NULL;
	entityFlashRun(s, g, e, scene, depth, p, ring, before, during, region, elsewhere, false, false);
	entityFlashRun(s, g, e, scene, depth, p, ring, before, during, region, elsewhere, true, assert);
	free(floorFlash); free(floorDim); free(during); free(before); free(region); free(elsewhere); free(texels); free(cells);
}

// (n) 64 small lights wander in front of the wall at mob speed; the four strongest are tagged, as DynLights tags them.
static void entityCrowdPlace(MovingTestFrame *ring, int count, int f, bool on) {
	for (int i = 0; i < count; i++) {
		uint32_t h = (uint32_t)i * 2654435761u;
		float phase = (h & 1023) / 1023.f * 6.2832f, cx = -5 + 10 * ((h >> 10) & 1023) / 1023.f, cy = -2.5f + 5 * ((h >> 20) & 1023) / 1023.f;
		float angle = phase + f * (1.f / 16) / 1.5f; // a circle of radius 1.5 at 1/16 block a frame
		simd_float3 at = {cx + 1.5f * cosf(angle), cy + .5f * sinf(angle), -8.2f + .6f * sinf(angle * .7f)};
		simd_float3 color = {.4f + .6f * ((h >> 3) & 7) / 7.f, .4f + .6f * ((h >> 6) & 7) / 7.f, .4f + .6f * ((h >> 9) & 7) / 7.f};
		float reactivity = 3.f / 16;
		ring->lights[i] = entityLamp(at, 8, color * .6f, .75f, on && i < 4 ? -1 - reactivity : reactivity);
		ring->powerChange[i] = 0;
	}
	entityPublish(ring, count);
}
static void entityCrowd(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, MovingTestFrame *ring, GiParams gp) {
	const RobustScene sc = entityScene();
	const int n = s->w * s->h, settle = 64, frames = settle + 256;
	GiCell *cells = malloc((size_t)32 * 32 * 32 * sizeof(*cells));
	entityRoom(cells, true, false);
	gp.info[0] = 32;
	publish(g, cells, &gp);
	RobustTexel *texels = malloc(n * sizeof(*texels));
	double mean[2] = {}, gpu[2] = {};
	int bad[2] = {};
	for (int on = 0; on < 2; on++) {
		simd_float4x4 previous = robustProjection(&sc);
		float previousCamera = 0;
		for (int f = 0; f < frames; f++) {
			@autoreleasepool {
				entityCrowdPlace(ring, 64, f, on);
				simd_float2 jitter = robustJitter(f, (int)depth.width, (int)depth.height);
				robustCamera(&p, &sc, 0, jitter, &previous, &previousCamera);
				robustRaster(s, e, depth, &sc, 0, jitter, false, texels);
				p.settings = (simd_float4){1, 1, 2, 3};
				entityResolve(s, g, e, scene, depth, p, ring, 64, on, 0, 180000 + f, f == 0);
				id<MTLCommandBuffer> buffer = [e->cmd retain];
				float *out = pixels(e, s->output);
				if (f >= settle) {
					gpu[on] += (buffer.GPUEndTime - buffer.GPUStartTime) * 1000 / (frames - settle);
					double sum = 0;
					int k = 0;
					for (int i = 0; i < n; i++) {
						if (out[4*i+3] < .5f) continue;
						for (int c = 0; c < 3; c++) bad[on] += !isfinite(out[4*i+c]) || out[4*i+c] < 0;
						sum += robustLuma(out, i); k++;
					}
					mean[on] += sum / k / (frames - settle);
				}
				[buffer release];
				free(out);
			}
		}
	}
	printf("ENTITY-CROWD 64 lights, four tagged: mean wall level on/off %.4f, non-finite or negative channels off %d on %d, "
	       "frame GPU time off %.2f ms on %.2f ms (validation and readback included)\n", mean[1] / mean[0], bad[0], bad[1], gpu[0], gpu[1]);
	fflush(stdout);
	check(bad[0] == 0 && bad[1] == 0, "many moving entity lights give finite light");
	if (getenv("GI_ENTITY_ASSERT")) check(fabs(mean[1] / mean[0] - 1) < .03, "tagging lights neither adds nor loses light among many");
	free(texels); free(cells);
}

// GI_ENTITY_COST=1: trace and filter stage times with 0, 8 and 64 lights, the switch off and on in alternate frames.
static void entityCost(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, MovingTestFrame *ring, GiParams gp) {
	const RobustScene sc = entityScene();
	GiCell *cells = malloc((size_t)32 * 32 * 32 * sizeof(*cells));
	entityRoom(cells, true, true);
	gp.info[0] = 32;
	publish(g, cells, &gp);
	RobustTexel *texels = malloc(s->w * s->h * sizeof(*texels));
	const int counts[] = {0, 8, 64}, pairs = getenv("GI_ENTITY_PAIRS") ? atoi(getenv("GI_ENTITY_PAIRS")) : 96, warm = 32;
	mc_gi_timing_enable(1);
	p.settings = (simd_float4){1, 1, 2, 3};
	entityResolve(s, g, e, scene, depth, p, ring, 0, false, 0, 1, 1);
	finish(e);
	usleep(30000);
	for (int c = 0; c < 3; c++) {
		int count = counts[c];
		double *trace[2] = {calloc(pairs, sizeof(double)), calloc(pairs, sizeof(double))};
		double *filter[2] = {calloc(pairs, sizeof(double)), calloc(pairs, sizeof(double))};
		double *total[2] = {calloc(pairs, sizeof(double)), calloc(pairs, sizeof(double))};
		int got[2] = {};
		simd_float4x4 previous = robustProjection(&sc);
		float previousCamera = 0;
		for (int f = 0; f < warm + 2 * pairs; f++) {
			@autoreleasepool {
				// ABBA: off on on off ...
				int on = ((f >> 1) ^ f) & 1;
				entityCrowdPlace(ring, count, f, on);
				if (!count) ring->info.x = 0;
				simd_float2 jitter = robustJitter(f, (int)depth.width, (int)depth.height);
				robustCamera(&p, &sc, 0, jitter, &previous, &previousCamera);
				if (f == 0) robustRaster(s, e, depth, &sc, 0, jitter, false, texels);
				mc_gi_timing_enable(0); mc_gi_timing_enable(1);
				entityResolve(s, g, e, scene, depth, p, ring, count, on, 0, 200000 + f, f == 0);
				finish(e);
				float v[GI_TIMING_VALUES];
				check(readTimes(v) > 0, "entity light cost frame timed");
				if (f < warm || got[on] >= pairs) continue;
				trace[on][got[on]] = v[GI_TIMING_TRACE];
				filter[on][got[on]] = v[GI_TIMING_DENOISE];
				total[on][got[on]] = v[GI_TIMING_TOTAL];
				got[on]++;
			}
		}
		for (int on = 0; on < 2; on++) {
			double *lists[3] = {trace[on], filter[on], total[on]}, med[3], q1[3], q3[3];
			for (int l = 0; l < 3; l++) {
				double *v = lists[l];
				for (int a = 1; a < got[on]; a++) for (int b = a; b > 0 && v[b-1] > v[b]; b--) { double t = v[b]; v[b] = v[b-1]; v[b-1] = t; }
				med[l] = v[got[on] / 2]; q1[l] = v[got[on] / 4]; q3[l] = v[3 * got[on] / 4];
			}
			printf("ENTITY-COST lights=%d switch=%s trace_grid=%dx%d trace %.3f ms [%.3f-%.3f] filter %.3f ms [%.3f-%.3f] GI %.3f ms [%.3f-%.3f] frames=%d\n",
			       count, on ? "on " : "off", s->w, s->h, med[0], q1[0], q3[0], med[1], q1[1], q3[1], med[2], q1[2], q3[2], got[on]);
			free(trace[on]); free(filter[on]); free(total[on]);
		}
		fflush(stdout);
	}
	mc_gi_timing_enable(0);
	free(texels); free(cells);
}

static void entityLights(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiParams *gp, bool cost) {
	check((int)depth.width == 2 * s->w && (int)depth.height == 2 * s->h, "entity light fixture runs at divisor 2 with even sizes");
	p.sun = p.sky = (simd_float4){0};
	p.movers = (simd_uint4){0};
	GiParams dark = *gp;
	for (int k = 0; k < 4; k++) dark.sun[k] = dark.sky[k] = 0;
	testMoving = [e->ctx->device newBufferWithLength:sizeof(MovingTestFrame) options:MTLResourceStorageModeShared];
	MovingTestFrame *ring = testMoving.contents;
	memset(ring, 0, sizeof(*ring));
	ring->grid = (simd_float4){-64, -48, -64, .125};
	ring->params.y = 1;
	if (cost) {
		entityCost(s, g, e, scene, depth, p, ring, dark);
	} else {
		const char *cases = getenv("GI_ENTITY_CASES") ? getenv("GI_ENTITY_CASES") : "imfn";
		if (strchr(cases, 'i')) {
			GiCell *cells = malloc((size_t)32 * 32 * 32 * sizeof(*cells));
			entityRoom(cells, true, true);
			dark.info[0] = 32;
			publish(g, cells, &dark);
			free(cells);
			entityIdentity(s, g, e, scene, depth, p, ring);
		}
		if (strchr(cases, 'm')) entityWalks(s, g, e, scene, depth, p, ring, dark);
		if (strchr(cases, 'f')) entityFlashes(s, g, e, scene, depth, p, ring, dark);
		if (strchr(cases, 'n')) entityCrowd(s, g, e, scene, depth, p, ring, dark);
	}
	[testMoving release];
	testMoving = nil;
}
