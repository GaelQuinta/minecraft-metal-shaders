// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_ASYNC_SWAP_ONLY=1: the game's pipeline builds off the render thread (mcgihold.h) from the render thread's side.
// Every other check compiles at once (GI_RAY_SYNC); here a tracer runs as the game does (giRaySync 0), on check.m's
// 32-block scene, through a script of logical frames:
//   start    a fresh tracer: frames are not drawn (GI_RESOLVE_WAITING) until the pipelines they need are built, and the
//            render thread never waits for one
//   switch   the built-in materials (constant 58) turned on, then light memory (GI_RAY_LIGHT_MEMORY), then both off: GI
//            keeps drawing with the earlier switches while the new ones' pipelines build, then swaps from one frame to the
//            next ("held"), and the render-thread call stays short throughout
//   entity   an entity (one skinned quad in the trace's entity structure) appears: a scene change, held like a switch:
//            every frame is drawn, without the entity until the pipelines with it are built, no frame is left undrawn and
//            the lighting history is never restarted (the synchronous run records the entity from the swap frame on)
//   budget   two paths a pixel instead of one: a change the hold cannot predict (the pipeline without the one-path loop),
//            so the first frame that tries it is not drawn, the hold goes on until that pipeline is built, and the frame
//            after the one not drawn starts the lighting history again (the synchronous run resets there too)
// A logical frame advances only when drawn. The same script then runs synchronously, as in the fixtures and as before
// this change, on another tracer, each switch flipped at the logical frame where the asynchronous run swapped: every
// frame the asynchronous run drew must equal the synchronous one bit for bit (so no frame mixed switches, and the first
// swapped frame is the synchronous result). Prints the render-thread time of each switch change both ways.
// GI_ASYNC_BOUND_MS (default 50, ShadeDiag's hitch) bounds every asynchronous resolve call.

typedef struct {
	GiPixel *s;
	uint64_t *hashes; // by logical frame
	double *callMs;   // by logical frame: the drawn frame's resolve call (synchronous run: includes its compiles)
	int drawn, waited, frames;
	double worstMs, waitMs;
} AsyncRun;
// Logical frames: materials asked for at AS_FIRST, each later change AS_GAP frames after the one before was drawn, and the
// script ends AS_GAP frames after the last; held frames are drawn frames, so the script is as long as the builds take.
// There is no frame limit: each change (and the fresh tracer's first frame) may wait up to GI_ASYNC_WAIT_S (default 60)
// seconds of wall-clock time for the background compiler, so that a busy machine only slows the script; past that the
// check fails as "timed out waiting for the compiler". AS_FRAMES only sizes the arrays (above 60 s of 4 ms frames).
enum { AS_FRAMES = 1 << 15, AS_FIRST = 6, AS_GAP = 4 };
static uint64_t asHash(const float *v, size_t count) {
	uint64_t h = 1469598103934665603ull;
	for (size_t i = 0; i < count; i++) {
		uint32_t bits;
		memcpy(&bits, v + i, 4);
		h = (h ^ bits) * 1099511628211ull;
	}
	return h;
}
static GiPixel *asTracer(Ctx *ctx, NSString *source, Enc *e, int w, int h, const _Float16 *a, const _Float16 *base, float z) {
	char err[4096] = {0};
	GiPixel *s = mc_gipixel_new(ctx, source.UTF8String, err, sizeof err);
	check(s != NULL, err);
	check(mc_gipixel_begin_scaled(s, e, w, h, w, h, 1, 2, 0) != 0, "async check: guides");
	fill(e, s->material, a, 8);
	fill(e, s->rasterDepth, &z, 4);
	fill(e, s->replaced, base, 8);
	finish(e);
	return s;
}
// One logical frame's switches: materials from `on[0]` and light memory from `on[1]`, each from its frame on.
static void asSwitches(GiPixel *s, GiPixelParams *p, int frame, const int on[2], const int off) {
	bool materials = frame >= on[0] && frame < off, memory = frame >= on[1] && frame < off;
	mc_gipixel_materials(s, materials);
	if (memory) p->control.x |= GI_TRY_LIGHT_MEMORY;
	else p->control.x &= ~GI_TRY_LIGHT_MEMORY;
}
// The script. async: asked[] and swaps[] receive the logical frames at which each change was asked for and first drawn,
// and asResets the frames drawn right after one that was not; sync: each flips at its swap and resets there.
static uint8_t asResets[AS_FRAMES];
typedef struct { float p[3]; uint8_t color[4]; float uv[2]; } AsMobVertex; // fasttrace's NoiseMobVertex
static id<MTLBuffer> asMob;
static id<MTLTexture> asSkin;
static void asEntity(GiPixel *s, const GiPixelParams *p) {
	if (!asMob) {
		id<MTLDevice> device = s->device;
		asMob = [device newBufferWithLength:4 * sizeof(AsMobVertex) options:MTLResourceStorageModeShared];
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2 height:1 mipmapped:NO];
		td.storageMode = MTLStorageModeShared;
		td.usage = MTLTextureUsageShaderRead;
		asSkin = [device newTextureWithDescriptor:td];
		uint8_t pixels[8] = {200, 160, 120, 255, 200, 160, 120, 255};
		[asSkin replaceRegion:MTLRegionMake2D(0, 0, 2, 1) mipmapLevel:0 withBytes:pixels bytesPerRow:8];
	}
	// Camera-relative positions, as the game records entity draws: a wall-sized quad standing in the scene.
	const float corners[4][3] = {{12.5f, 7, 8}, {12.5f, 7, 12}, {12.5f, 12, 12}, {12.5f, 12, 8}};
	AsMobVertex *v = asMob.contents;
	for (int c = 0; c < 4; c++)
		v[c] = (AsMobVertex){{corners[c][0] + p->grid.x, corners[c][1] + p->grid.y, corners[c][2] + p->grid.z}, {255, 255, 255, 255}, {c == 1 || c == 2, c >= 2}};
	check(mc_gipixel_actor_begin(s, 1), "async check: entity geometry");
	check(mc_gipixel_actor_record(s, asMob, 0, 1, sizeof(AsMobVertex), 16, 12, asSkin, .1f), "async check: entity draw");
}
static void asRun(AsyncRun *r, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                  const _Float16 *base, bool async, int asked[5], int swaps[5]) {
	giRaySync = !async;
	double stalls[3], waits[4];
	mc_gipixel_stalls(stalls);
	mc_gipixel_waits(waits);
	if (async) {
		asked[0] = AS_FIRST;
		asked[1] = asked[2] = asked[3] = asked[4] = swaps[0] = swaps[1] = swaps[2] = swaps[3] = swaps[4] = AS_FRAMES;
		memset(asResets, 0, sizeof(asResets));
	}
	int frame = 0, calls = 0, end = async ? AS_FRAMES : swaps[4] + AS_GAP;
	bool missed = false;
	double started = NSProcessInfo.processInfo.systemUptime;
	// async: the wall-clock time since the change now waited for (-1: the first frame, 0..4: asked[k]) was asked for
	const double waitLimit = getenv("GI_ASYNC_WAIT_S") ? atof(getenv("GI_ASYNC_WAIT_S")) : 60;
	int pending = -1;
	double pendingSince = started;
	while (frame < end) {
		int on[2] = {async ? asked[0] : swaps[0], async ? asked[1] : swaps[1]}, off = async ? asked[2] : swaps[2];
		double now = NSProcessInfo.processInfo.systemUptime;
		if (async) {
			int k = r->drawn == 0 ? -1 : 0;
			while (k >= 0 && k < 5 && swaps[k] != AS_FRAMES) k++;
			if (k >= 0 && (k == 5 || frame < asked[k])) k = 5; // (nothing asked for and not yet drawn)
			if (k != pending) pending = k, pendingSince = now;
			if (k < 5 && now - pendingSince >= waitLimit) {
				static const char *names[] = {"materials on", "light memory on", "both off", "two paths", "entity appears"};
				printf("ASYNC_TIMEOUT %s: not drawn %.1f s after it was asked for (logical frame %d)\n", k < 0 ? "the fresh tracer's first frame" : names[k],
				       now - pendingSince, frame);
				check(false, "async check: timed out waiting for the compiler (GI_ASYNC_WAIT_S)");
			}
			check(frame < AS_FRAMES - AS_GAP - 1, "async check: timed out waiting for the compiler (the frame arrays are full)");
		} else
			check(now - started < 600, "async check: the synchronous script finishes within ten minutes");
		GiPixelParams q = p;
		q.control.z = (uint32_t)frame;
		q.control.w = frame == 0 || (!async && asResets[frame]);
		if (frame >= (async ? asked[3] : swaps[3])) q.control.x = (q.control.x & ~0x30fu) | 2u;
		if (frame >= (async ? asked[4] : swaps[4])) asEntity(r->s, &q);
		else mc_gipixel_actor_begin(r->s, 0);
		asSwitches(r->s, &q, frame, on, off);
		fill(e, scene, base, 8);
		double before = NSProcessInfo.processInfo.systemUptime;
		int method = mc_gipixel_resolve(r->s, g, e, scene, depth, &q);
		double ms = 1000 * (NSProcessInfo.processInfo.systemUptime - before);
		calls++;
		check(method != 0, "async check: no failed resolve");
		if (ms > r->worstMs) r->worstMs = ms;
		float *v = pixels(e, scene);
		(void)mc_frame_cmd(e);
		if (method == GI_RESOLVE_WAITING) {
			check(async, "async check: the synchronous run draws every frame");
			r->waited++;
			r->waitMs += ms;
			missed = true;
			free(v);
			usleep(4000); // (about a game frame)
			continue;
		}
		if (async && missed) asResets[frame] = 1;
		missed = false;
		r->hashes[frame] = asHash(v, 4 * scene.width * scene.height);
		r->callMs[frame] = ms;
		free(v);
		if (async) {
			// Which switches did this frame draw with? (s->materials and the trace's flags are the effective ones.)
			bool materials = r->s->materials, memory = (r->s->tracedFlags & GI_RAY_LIGHT_MEMORY) != 0;
			check(!(frame < asked[0] && materials) && !(frame < asked[1] && memory), "async check: no switch drawn before it is asked for");
			if (swaps[0] == AS_FRAMES && materials) asked[1] = (swaps[0] = frame) + AS_GAP;
			if (swaps[1] == AS_FRAMES && memory) asked[2] = (swaps[1] = frame) + AS_GAP;
			bool two = !(r->s->tracedFlags & GI_RAY_SINGLE_PATH);
			check(!(frame < asked[3] && two), "async check: the budget not drawn before it is asked for");
			if (swaps[2] == AS_FRAMES && frame >= asked[2] && !materials && !memory) asked[3] = (swaps[2] = frame) + AS_GAP;
			bool entity = (r->s->tracedFlags & GI_RAY_ACTORS) != 0;
			check(!(frame < asked[4] && entity), "async check: the entity not drawn before it appears");
			if (swaps[3] == AS_FRAMES && two) asked[4] = (swaps[3] = frame) + AS_GAP;
			if (swaps[4] == AS_FRAMES && entity) end = (swaps[4] = frame) + AS_GAP;
			check(frame < asked[4] || !asResets[frame], "async check: no frame left undrawn, and no history restart, while the entity's pipelines build");
		}
		frame++;
		r->drawn++;
		if (async) usleep(4000);
	}
	r->frames = calls;
	mc_gipixel_stalls(stalls);
	mc_gipixel_waits(waits);
	printf("ASYNC_RUN %s calls=%d drawn=%d waited=%d worst_call_ms=%.2f render_thread_compiles=%.0f (worst %.0f ms) waits=%.0f (longest %.0f ms) held=%.0f (longest %.0f ms)\n",
	       async ? "async" : "sync", calls, r->drawn, r->waited, r->worstMs, stalls[0], stalls[2], waits[0], waits[1], waits[2], waits[3]);
	if (async) check(stalls[0] == 0, "async check: nothing compiled or waited for on the render thread");
	giRaySync = 1;
}
// GI_ASYNC_SWAP_ONLY=held: a held light appearing in the game, at night, in front of the scene's wall as a stone (no
// surface class) and as an iron floor (built-in class 16), with the switches of the balanced and the quality level (quality:
// built-in materials, rough reflections, bounce sample reuse, paired bounce lights). A fresh tracer as the game makes one
// (its own #line, so that Metal's cache hides no build) draws until every pipeline it started in the background is built;
// then a light tagged as the hand's (a mobile entity light) enters the moving-light ring, the first moving light in the
// scene. The brightness of the wall's middle is followed in wall-clock time: its rise over the level before, as a share of
// the rise once settled (the mean of the last 16 of at least 2 s of frames). At both levels and on both floors, the share
// 0.3 s after the light appeared must be at least .9: the pipelines with the moving light must already be built, so that
// GI does not draw the frame without it while they compile (mcgihold.h, giHoldNeighbors).
static double asHeldLuma(Enc *e, id<MTLTexture> scene) {
	float *v = pixels(e, scene);
	int w = (int)scene.width, h = (int)scene.height;
	double sum = 0;
	int n = 0;
	for (int y = 3 * h / 8; y < 5 * h / 8; y++)
		for (int x = 3 * w / 8; x < 5 * w / 8; x++, n++) sum += .2126 * v[4 * (y * w + x)] + .7152 * v[4 * (y * w + x) + 1] + .0722 * v[4 * (y * w + x) + 2];
	free(v);
	return sum / n;
}
static void asHeldLight(Ctx *ctx, NSString *source, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                        const _Float16 *a, const _Float16 *base, float z) {
	const int w = (int)scene.width, h = (int)scene.height, side = 32;
	GiCell *cells = calloc(side * side * side, sizeof(*cells));
	testMoving = [ctx->device newBufferWithLength:sizeof(MovingTestFrame) options:MTLResourceStorageModeShared];
	MovingTestFrame *ring = testMoving.contents;
	bool failed = false;
	// Metal keeps a specialized pipeline whatever the source's #line, and the two floors need the same pipelines: the first
	// two runs (iron at quality, stone at balanced) are the cold ones, the last two find their pipelines built.
	const int order[4][2] = {{1, 1}, {0, 0}, {1, 0}, {0, 1}};
	for (int run = 0; run < 4; run++) {
		const int floorKind = order[run][0], level = order[run][1];
		{
			// check.m's scene; the iron floor carries class 16 in every solid cell (ShadeGiSurfaces.encode)
			for (int cz = 0; cz < side; cz++)
				for (int cy = 0; cy < side; cy++)
					for (int cx = 0; cx < side; cx++) {
						GiCell *c = &cells[giIndex(cx, cy, cz, side)];
						memset(c, 0, sizeof(*c));
						c->sky[0] = 1;
						if (cy <= 6 || cx == 5 || cx == 15 || cz == 6) {
							c->albedo[0] = c->albedo[1] = c->albedo[2] = floorKind ? .45f : .5f;
							c->albedo[3] = 1;
							if (floorKind) c->sky[1] = 100 + 16 / 128.f;
						}
					}
			GiParams gp = {.dir = {0, 1, 0, 0}, .sun = {0, 0, 0, 0}, .sky = {.01f, .012f, .02f, 0}, .info = {32, 0, 0, 0}};
			publish(g, cells, &gp);
			GiPixelParams q = p;
			q.sun = (simd_float4){0, 0, 0, 0};
			q.sky = (simd_float4){.01f, .012f, .02f, 0};
			q.settings = (simd_float4){1, 0, 2, 1}; // compute filter, lights sampled
			q.control = (simd_uint4){1 | GI_TEST_ENTITY_LIGHTS | GI_TEST_HIGHLIGHTS |
			                             (level ? GI_TEST_BOUNCE_RESERVOIRS | GI_TRY_SECOND_PAIR : 0), 2, 0, 1};
			NSString *cold = [NSString stringWithFormat:@"#line 1 \"heldcheck%u.metal\"\n%@", arc4random(), source];
			giRememberedRayCount = giRememberedComposeCount = 0; // (the last tracer's records, the light's among them, are not prewarmed)
			GiPixel *s = asTracer(ctx, cold, e, w, h, a, base, z);
			mc_gipixel_materials(s, level);
			mc_gipixel_rough_reflections(s, level);
			giRaySync = 0;
			memset(ring, 0, sizeof(*ring));
			ring->grid = (simd_float4){-64, -48, -64, .125};
			ring->params.y = 1;
			// the hand's light, 2.5 blocks in front of the wall's middle: a level-14 torch, tagged mobile (shape.w -1)
			ring->lights[0] = (MovingTestSource){.position = {10 + q.grid.x, 8.5f + q.grid.y, 9.5f + q.grid.z, 14},
			                                     .color = {1, .8f, .6f, 1}, .shape = {.75f, 0, 0, -1}, .volume = {0, 0, 0, -1}};
			movingMask(ring, 1, 0);
			double started = NSProcessInfo.processInfo.systemUptime, baseline = 0;
			int frame = 0, drawn = 0, waited = 0;
			// draw until the tracer's background builds are done (at least 48 drawn frames)
			for (;;) {
				check(NSProcessInfo.processInfo.systemUptime - started < 240, "held light: the tracer's builds finish within four minutes");
				q.control.z = (uint32_t)frame++;
				q.moving = (simd_float4){1, 1, 1, 0};
				fill(e, scene, base, 8);
				int method = mc_gipixel_resolve(s, g, e, scene, depth, &q);
				check(method != 0, "held light: no failed resolve");
				q.control.w = method == GI_RESOLVE_WAITING;
				if (method == GI_RESOLVE_WAITING) {
					usleep(4000);
					continue;
				}
				double luma = asHeldLuma(e, scene);
				drawn++;
				baseline = drawn <= 40 ? luma : baseline + (luma - baseline) / 8;
				bool built = true;
				for (GiRayVariant *v = s->variants; v && built; v = v->next) built = atomic_load_explicit(&v->ready, memory_order_acquire);
				if (built && drawn >= 48) break;
				usleep(4000);
			}
			// the light appears
			enum { HELD_MAX = 4096 };
			double *t = calloc(HELD_MAX, sizeof(double)), *y = calloc(HELD_MAX, sizeof(double));
			int count = 0;
			double appeared = NSProcessInfo.processInfo.systemUptime, entered = -1;
			// until the light has been drawn for 1.5 s (and at least 2 s and 160 frames in all)
			while (count < HELD_MAX && (count < 160 || NSProcessInfo.processInfo.systemUptime - appeared < 2.0 || entered < 0 ||
			                            NSProcessInfo.processInfo.systemUptime - appeared - entered < 1.5)) {
				check(NSProcessInfo.processInfo.systemUptime - appeared < 120, "held light: drawn within two minutes");
				q.control.z = (uint32_t)frame++;
				q.moving = (simd_float4){1, 1, 1, 2};
				fill(e, scene, base, 8);
				int method = mc_gipixel_resolve(s, g, e, scene, depth, &q);
				check(method != 0, "held light: no failed resolve");
				q.control.w = 0;
				if (method == GI_RESOLVE_WAITING) {
					waited++;
					usleep(4000);
					continue;
				}
				t[count] = NSProcessInfo.processInfo.systemUptime - appeared;
				if (entered < 0 && (s->tracedFlags & GI_RAY_ENTITY_LIGHTS)) entered = t[count];
				y[count++] = asHeldLuma(e, scene);
				usleep(4000);
			}
			double settled = 0;
			for (int i = count - 16; i < count; i++) settled += y[i] / 16;
			double rise = settled - baseline, at[] = {0, .05, .1, .2, .3, .5, 1, 2}, share[8];
			int frames90 = -1;
			double t63 = -1, t90 = -1;
			for (int i = 0; i < count; i++) {
				double f = (y[i] - baseline) / rise;
				if (t63 < 0 && f >= .632) t63 = t[i];
				if (t90 < 0 && f >= .9) { t90 = t[i]; frames90 = i; }
			}
			for (int k = 0; k < 8; k++) {
				int j = 0;
				for (int i = 0; i < count; i++) if (t[i] <= at[k] + 1e-9) j = i;
				share[k] = (y[j] - baseline) / rise;
			}
			const char *floorName = floorKind ? "iron" : "stone", *levelName = level ? "quality" : "balanced";
			printf("HELD_LIGHT %s floor, %s: before %.5f settled %.5f (x%.2f); share of the rise at 0 / .05 / .1 / .2 / .3 / .5 / 1 / 2 s:"
			       " %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f; 63%% at %.3f s, 90%% at %.3f s (drawn frame %d); %d frames not drawn;"
			       " first drawn with it at %.3f s; %d drawn over %.2f s\n", floorName, levelName, baseline, settled, settled / fmax(baseline, 1e-9), share[0], share[1], share[2],
			       share[3], share[4], share[5], share[6], share[7], t63, t90, frames90, waited, entered, count, t[count - 1]);
			if (rise <= .2 * baseline) {
				printf("HELD_LIGHT FAIL %s %s: the held light does not brighten the wall\n", floorName, levelName);
				failed = true;
			}
			if (share[4] < .9) {
				printf("HELD_LIGHT FAIL %s %s: %.3f of the rise 0.3 s after the light appeared\n", floorName, levelName, share[4]);
				failed = true;
			}
			free(t);
			free(y);
			giRaySync = 1;
			mc_gipixel_free(s);
		}
	}
	check(!failed, "held light: a held light is at .9 of its settled rise or more 0.3 s after it appears, at both levels on both floors");
	printf("HELD_LIGHT ok\n");
	[testMoving release];
	testMoving = nil;
	free(cells);
}
static void asyncSwapTest(Ctx *ctx, NSString *source, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          const _Float16 *a, const _Float16 *base, float z) {
	setvbuf(stdout, NULL, _IOLBF, 0);
	if (!strcmp(getenv("GI_ASYNC_SWAP_ONLY"), "held")) {
		asHeldLight(ctx, source, g, e, scene, depth, p, a, base, z);
		return;
	}
	const double bound = getenv("GI_ASYNC_BOUND_MS") ? atof(getenv("GI_ASYNC_BOUND_MS")) : 50;
	const int w = (int)scene.width, h = (int)scene.height;
	p.control = (simd_uint4){1, 2, 0, 1};
	p.settings.y = 0;
	uint64_t (*hashes)[AS_FRAMES] = calloc(2, sizeof *hashes);
	double (*callMs)[AS_FRAMES] = calloc(2, sizeof *callMs);
	int asked[5], swaps[5];
	AsyncRun async = {.hashes = hashes[0], .callMs = callMs[0]}, sync = {.hashes = hashes[1], .callMs = callMs[1]};
	// Metal keeps compiled pipelines, between runs and within one; a #line unique to this run makes the source its own, so
	// that the figures are those of a first build. GI_ASYNC_SWAP_ONLY=before runs instead, in a process of its own, the
	// script as before this change (synchronous, the changes at fixed frames): its render-thread calls at the changes are
	// the compiles the game used to wait for.
	NSString *cold = [NSString stringWithFormat:@"#line 1 \"asynccheck%u.metal\"\n%@", arc4random(), source];
	if (!strcmp(getenv("GI_ASYNC_SWAP_ONLY"), "before")) {
		AsyncRun before = {.hashes = hashes[0], .callMs = callMs[0]};
		int fixed[5] = {AS_FIRST, AS_FIRST + 12, AS_FIRST + 24, AS_FIRST + 36, AS_FIRST + 48}, unused[5];
		memset(asResets, 0, sizeof(asResets));
		before.s = asTracer(ctx, cold, e, w, h, a, base, z);
		asRun(&before, g, e, scene, depth, p, base, false, unused, fixed);
		printf("ASYNC_BEFORE synchronous render-thread resolve call, ms: first frame %.1f, materials on %.1f, light memory on %.1f, both off %.1f, "
		       "two paths %.1f, entity appears %.1f\n", callMs[0][0], callMs[0][fixed[0]], callMs[0][fixed[1]], callMs[0][fixed[2]], callMs[0][fixed[3]],
		       callMs[0][fixed[4]]);
		mc_gipixel_free(before.s);
		free(hashes);
		free(callMs);
		return;
	}
	async.s = asTracer(ctx, cold, e, w, h, a, base, z);
	giHoldNeighborsOff = 1; // (else the entity's pipelines are built before it appears, and nothing is held)
	asRun(&async, g, e, scene, depth, p, base, true, asked, swaps);
	giHoldNeighborsOff = 0;
	int resets = 0;
	for (int f = asked[3]; f < asked[4]; f++) resets += asResets[f];
	printf("ASYNC_SWAP materials asked for at %d drawn at %d, light memory %d at %d, both off %d at %d, two paths %d at %d, entity appears %d "
	       "drawn at %d (logical frames, each drawn); %d frame(s) drawn after one that was not (two paths)\n", asked[0], swaps[0], asked[1], swaps[1],
	       asked[2], swaps[2], asked[3], swaps[3], asked[4], swaps[4], resets);
	check(resets >= 1 && swaps[3] >= asked[3], "async check: the budget's first try is not drawn, and it is drawn once its pipeline is built");
	// (on an idle machine the entity's pipelines can be ready within the frame that asks for them: then there is nothing to
	// hold, and "nothing compiled or waited for on the render thread" above is what shows that the frame did not build them)
	check(swaps[4] >= asked[4], "async check: the entity is not drawn before its pipelines are built");
	check(swaps[0] >= asked[0] && swaps[1] >= asked[1] && swaps[2] >= asked[2] && swaps[3] >= asked[3] && swaps[4] < AS_FRAMES,
	      "async check: each change is drawn after it is set (materials, light memory, both off)");
	check(async.waited > 0, "async check: a fresh tracer waits for its pipelines without drawing");
	check(async.worstMs < bound, "async check: every render-thread resolve call stays under the bound");
	double held[5] = {0};
	for (int k = 0; k < 5; k++)
		for (int f = asked[k]; f <= swaps[k]; f++) held[k] = fmax(held[k], callMs[0][f]);
	sync.s = asTracer(ctx, cold, e, w, h, a, base, z);
	asRun(&sync, g, e, scene, depth, p, base, false, asked, swaps);
	int same = 0, frames = swaps[4] + AS_GAP;
	for (int f = 0; f < frames; f++) same += hashes[0][f] == hashes[1][f];
	for (int f = 0; f < frames; f++)
		if (hashes[0][f] != hashes[1][f]) printf("ASYNC_FRAME %d async %016llx sync %016llx\n", f, hashes[0][f], hashes[1][f]);
	printf("ASYNC_IDENTICAL %d of %d logical frames bit for bit\n", same, frames);
	check(same == frames, "async check: every drawn frame equals the synchronous frame (no mixed switches; the swap is the synchronous result)");
	printf("ASYNC_TIMES render-thread resolve call at a switch change, ms: materials sync %.1f async %.1f (worst while held), "
	       "light memory sync %.1f async %.1f, both off sync %.1f async %.1f, two paths sync %.1f async %.1f, entity sync %.1f async %.1f; "
	       "first frame sync %.1f, async worst %.1f over %d frames not drawn\n", callMs[1][swaps[0]], held[0], callMs[1][swaps[1]], held[1],
	       callMs[1][swaps[2]], held[2], callMs[1][swaps[3]], held[3], callMs[1][swaps[4]], held[4], callMs[1][0], async.worstMs, async.waited);
	printf("ASYNC_SWAP ok\n");
	mc_gipixel_free(async.s);
	mc_gipixel_free(sync.s);
	free(hashes);
	free(callMs);
}
