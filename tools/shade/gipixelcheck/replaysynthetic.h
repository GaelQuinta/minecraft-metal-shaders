// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The round trip without the game: synthetic scenes are driven the way ShadePixelGi drives the resolve (guides
// allocated and filled every frame, entity draws recorded, then the resolve) with the capture armed through the
// same mc_gicap_begin the game calls, so the hook in mc_gipixel_resolve and mcgicapture.m write the files. The
// replay of those files must give the frames the scene gave directly, bit for bit.
//   models  textured faces, a baked block model with an alpha aperture, leaves, a slab's box, a swaying plant card,
//           two glowstones, and a second publication mid-run when a lamp is placed
//   actors  a posed, skinned entity quad, a moving light, the atmosphere and cloud-dome textures, the plant-sway
//           frame and distant terrain
// Outside the active render region the guides, colour and depth hold junk the game never has there: equal frames
// also show that the resolve reads nothing outside the region a capture keeps.
typedef struct {
	simd_float4 position, color, volume, shape;
} SynthMovingSource;
typedef struct {
	simd_uint4 info;
	simd_float4 grid, params, irradiance;
	SynthMovingSource lights[64];
	simd_uint2 cells[16 * 12 * 16];
	float powerChange[64];
} SynthMovingFrame; // DynLights' ring ABI, as moving.h
_Static_assert(sizeof(SynthMovingFrame) == 28992, "dynamic light ring ABI");
typedef struct {
	float p[3];
	uint8_t color[4];
	float uv[2];
} SynthVertex;

//   held    the models scene without the edit, the camera held under the game's jitter: every input of frame f is
//           that of f mod period, the reprojection is the previous frame's jittered projection
//   switches the actors scene traced with the switches whose flags lie above bit 31: the light cache and its bounce part,
//           the bounce split (bounceScale 25) and the entity shadow, with the young paths under a budget; the replay
//           sets none of them itself and must take them from the capture
//   late    the switches scene taken as the game takes it when those switches were just turned on: after synchronous
//           warm-up frames without them (bounce sample reuse on, so the pipelines a frame cannot do without are built),
//           the pipelines compile on workers as in the game (giRaySync 0), and the first frames trace without the
//           features whose pipelines are still building; from frame SYN_LATE on each frame first waits for the builds
typedef struct {
	const char *name;
	bool models, actors;
	int frames;
	int period;    // held: the jitter period
	bool switches; // the switches scene
	bool late;     // the late scene
} SynthScene;
static const SynthScene synthScenes[] = {{"models", true, false, 10, 0}, {"actors", false, true, 10, 0}, {"held", true, false, 16, 8},
                                         {"switches", false, true, 10, 0, true}, {"late", false, true, 12, 0, true, true}};
enum { SYN_LATE = 5, SYN_WARM = 3 };
enum { SYN_N = 32, SYN_AW = 104, SYN_AH = 72, SYN_RW = 96, SYN_RH = 64, SYN_EDIT = 5 };

static const SynthScene *synthFind(const char *name) {
	for (size_t i = 0; i < sizeof synthScenes / sizeof *synthScenes; i++)
		if (!strcmp(synthScenes[i].name, name)) return &synthScenes[i];
	check(0, "synthetic scene: models, actors, held, switches or late");
	return NULL;
}
static void synthSolid(GiCell *c, float r, float g, float b) {
	c->albedo[0] = r;
	c->albedo[1] = g;
	c->albedo[2] = b;
	c->albedo[3] = 1;
}
static void synthCells(GiCell *cells, const SynthScene *sc, int f) {
	const int n = SYN_N;
	memset(cells, 0, (size_t)n * n * n * sizeof(GiCell));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				if (y <= 6 || x == 5 || x == 15 || z == 6) synthSolid(c, .8, y <= 6 ? .3 : .8, y <= 6 ? .2 : .8);
			}
	if (!sc->models) return;
	// The wall's +Z faces carry a 2x2 texture, detail 0.
	for (int y = 7; y < 16; y++)
		for (int x = 6; x < 15; x++) {
			GiCell *c = cells + giIndex(x, y, 6, n);
			c->faces[5][0] = .7f, c->faces[5][1] = .6f, c->faces[5][2] = .5f, c->faces[5][3] = 2;
		}
	GiCell *model = cells + giIndex(10, 7, 10, n); // the two rails of geometry.m's architecture test
	model->albedo[3] = 2;
	model->sky[0] = 1;
	model->sky[2] = -1;
	model->sky[3] = 2;
	GiCell *leaves = cells + giIndex(8, 7, 9, n);
	leaves->albedo[3] = 3;
	for (int k = 0; k < 6; k++) leaves->faces[k][0] = .2f, leaves->faces[k][1] = .5f, leaves->faces[k][2] = .2f, leaves->faces[k][3] = 3;
	GiCell *plant = cells + giIndex(11, 7, 12, n); // geometry.m's meadow card, registry faces 2 and 3
	plant->albedo[3] = 2;
	plant->sky[0] = 1;
	plant->sky[2] = -3;
	plant->sky[3] = 2;
	plant->faces[0][0] = .2f, plant->faces[0][1] = 0, plant->faces[0][2] = .25f, plant->faces[0][3] = -1;
	plant->faces[1][0] = .5f, plant->faces[1][1] = .75f, plant->faces[1][2] = 1, plant->faces[1][3] = 2;
	GiCell *slab = cells + giIndex(12, 7, 11, n);
	slab->albedo[0] = slab->albedo[1] = slab->albedo[2] = .6f;
	slab->albedo[3] = 2;
	GiCell *lamp = cells + giIndex(13, 9, 8, n);
	synthSolid(lamp, .7, .6, .4);
	lamp->emission[0] = 1.8f, lamp->emission[1] = 1.4f, lamp->emission[2] = .8f;
	if (f >= SYN_EDIT && !sc->period) {
		GiCell *placed = cells + giIndex(7, 10, 9, n);
		synthSolid(placed, .7, .6, .4);
		placed->emission[0] = .9f, placed->emission[1] = .8f, placed->emission[2] = 1.2f;
	}
}
static const GiModelFace synthRails[] = {
	{.minimum = {8192, 0, 0}, .maximum = {8192, 12288, 32768}, .flags = 8, .material = 2},
    {.minimum = {16384, 20480, 0}, .maximum = {16384, 32768, 32768}, .flags = 0, .material = 2},
    {.minimum = {0, 0, 0}, .maximum = {32768, 32768, 32768}, .flags = 8 | 6 | 32, .material = 2},
    {.minimum = {0, 0, 0}, .maximum = {32768, 32768, 32768}, .flags = 8 | 6 | 64, .material = 3}};
// As ShadeChunkGi: materials, every section with its boxes and the registry, one submission.
static void synthPublish(GiState *g, const GiCell *cells, const SynthScene *sc) {
	GiParams gp = {.dir = {0, 1, 0, 0}, .sun = {4, 4, 4, 0}, .sky = {.2, .25, .4, 0}, .info = {SYN_N, 0, 0, 0}};
	GiBox slab = {.minimum = {12, 7, 11, giIndex(12, 7, 11, 16)}, .maximum = {13, 7.5f, 12, 0}};
	const GiModelFace *models = sc->models ? synthRails : NULL;
	int modelCount = sc->models ? 4 : 0;
	if (sc->models) check(mc_gi_model_registry(g, synthRails, 4), "synthetic model registry");
	GiCell *section = malloc(4096 * sizeof(GiCell));
	for (int z = 0; z < SYN_N; z += 16)
		for (int y = 0; y < SYN_N; y += 16)
			for (int x = 0; x < SYN_N; x += 16) {
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						memcpy(section + giIndex(0, dy, dz, 16), cells + giIndex(x, y + dy, z + dz, SYN_N), 16 * sizeof(GiCell));
				bool first = !x && !y && !z && sc->models;
				check(mc_gi_chunk_put_models(g, x / 16, y / 16, z / 16, section, first ? &slab : NULL, first, models, modelCount) > 0,
				      "synthetic section upload");
			}
	free(section);
	check(mc_gi_chunks_submit(g, &gp) == 1, "synthetic scene submission");
	int status = 0;
	for (int i = 0; i < 20000 && status == 0; i++) {
		status = mc_gi_poll_publish(g, 1);
		if (!status) usleep(500);
	}
	check(status == 1, "synthetic scene publication");
}
static void synthDetails(GiState *g) {
	// Detail 0 is opaque; detail 1, on the leaves, has a transparent texel.
	uint32_t texels[] = {0xff3050c0, 0xffc05030, 0xff30c050, 0xffc0c0c0, 0xff208020, 0x00000000, 0xff40a040, 0xff60c060};
	GiDetail details[2];
	for (int i = 0; i < 2; i++)
		details[i] = (GiDetail){.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .mean = {.4f, .4f, .4f, 0}, .texture = {4u * i, 2, 2, 0}};
	check(mc_gi_details(g, details, 2, texels, 8), "synthetic materials");
}

// A whole texture from a function: inside the active region the frame's data, outside it junk.
typedef void (*SynthTexel)(void *out, int x, int y, int f, bool inside);
static void synthFill(Enc *e, id<MTLTexture> t, int bpp, SynthTexel texel, int f) {
	size_t pitch = t.width * bpp;
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	for (NSUInteger y = 0; y < t.height; y++)
		for (NSUInteger x = 0; x < t.width; x++)
			texel((uint8_t *)b.contents + y * pitch + x * bpp, (int)x, (int)y, f, x < SYN_RW && y < SYN_RH);
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch * t.height
	       sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0
	destinationOrigin:MTLOriginMake(0, 0, 0)];
	[c endEncoding];
	[b release];
}
static float synthDepth(void) {
	float near = .1f, far = 100;
	return (near * far / (far - near)) / 9 - near / (far - near); // the z = 7 face of the wall, nine blocks away
}
static void synthMaterial(void *out, int x, int y, int f, bool inside) {
	_Float16 *v = out;
	if (!inside) { for (int c = 0; c < 4; c++) v[c] = 7; return; }
	v[0] = .3f + .4f * ((x * 7 + y * 3 + f) % 5) / 4;
	v[1] = .3f + .4f * ((x * 3 + y * 5) % 7) / 6;
	v[2] = .5f;
	uint16_t encoded = (5u << 11u) | 2047u; // +Z, full coverage
	memcpy(v + 3, &encoded, sizeof encoded);
}
static void synthRasterDepth(void *out, int x, int y, int f, bool inside) {
	*(float *)out = inside ? synthDepth() : .5f;
}
static void synthReplaced(void *out, int x, int y, int f, bool inside) {
	_Float16 *v = out;
	for (int c = 0; c < 4; c++) v[c] = inside ? .05f * (1 + (x + y + c + f) % 4) : 9;
}
static void synthColor(void *out, int x, int y, int f, bool inside) {
	_Float16 *v = out;
	for (int c = 0; c < 4; c++) v[c] = inside ? .1f + .02f * ((x * 5 + y * 11 + c * 3 + f) % 13) : 3;
}

typedef struct {
	Side side;
	GiCell *cells;
	id<MTLTexture> skin;
	id<MTLBuffer> vertices;
	bool edited;
} Synth;

static bool synthWarming; // the late scene's warm-up frames
static void synthSwitchesOn(GiPixel *s) {
	mc_gipixel_light_cache(s, 3, 1);
	mc_gipixel_bounce_scale(s, 25);
	mc_gipixel_entity_shade(s, 1);
	mc_gipixel_young_paths(s, 1);
	mc_gipixel_young_budget(s, .5f);
}
static GiPixelParams synthParams(const SynthScene *sc, int f) {
	float near = .1f, far = 100, w = SYN_RW, h = SYN_RH;
	simd_float4x4 proj = {.columns = {{4.0f * h / w, 0, 0, 0}, {0, 4, 0, 0}, {0, 0, near / (far - near), -1}, {0, 0, near * far / (far - near), 0}}};
	simd_float3 sun = simd_normalize((simd_float3){.35f, .85f, .25f});
	GiPixelParams p = {.invViewProj = simd_inverse(proj), .prevViewProj = proj, .view = matrix_identity_float4x4, .projection = proj,
	                   .grid = {-10 - .02f * f, -8.5f, -16, SYN_N}, .lightDir = {sun.x, sun.y, sun.z, 0}, .sun = {4, 4, 4, 0},
	                   .sky = {.2f, .25f, .4f, 0}, .control = {1, 2, 3000 + f, f == 0}, .screen = {w, h, 0, 0}, .settings = {1, 0, 2, 3}};
	if (sc->period) {
		// ShadeTaa.jitter's projection, and ShadePixelGi's reprojection: the previous frame's, or this one's after a reset.
		simd_float4x4 now = fixtureJitteredProjection(proj, (unsigned)f, (unsigned)sc->period, SYN_RW, SYN_RH);
		p.projection = now;
		p.invViewProj = simd_inverse(now);
		p.prevViewProj = f ? fixtureJitteredProjection(proj, (unsigned)f - 1, (unsigned)sc->period, SYN_RW, SYN_RH) : now;
		p.grid.x = -10;
	}
	if (sc->actors) {
		p.moving = (simd_float4){1, .8f, .6f, 1};
		p.environment = (simd_float4){sun.x, sun.z, 1, 1};
		p.control.y = 3;
	}
	if (sc->switches) p.movers.w = 1; // (the entity history is kept: GI_RAY_ACTOR_SHADE)
	if (synthWarming) p.control.x |= GI_TEST_BOUNCE_RESERVOIRS; // (the late scene's warm-up: bounce sample reuse's pipelines)
	return p;
}
static void synthActorInputs(Replay *r, Synth *s, GiPixelParams *p, int f) {
	SynthMovingFrame *moving = testMoving.contents;
	memset(moving, 0, sizeof(*moving));
	moving->grid = (simd_float4){-64, -48, -64, .125};
	moving->params.y = 1;
	moving->info.x = 1;
	for (size_t i = 0; i < 16 * 12 * 16; i++) moving->cells[i] = (simd_uint2){1, 0};
	moving->lights[0] = (SynthMovingSource){.position = {11.5f - .1f * f, 9.5f, 11.5f, 15}, .color = {1, .7f, .4f, 1},
	                                         .shape = {.75f, 0, 0, 1}};
	moving->lights[0].position.xyz += p->grid.xyz;
	_Float16 *sky = calloc(256 * 128 * 4, sizeof(_Float16));
	for (int i = 0; i < 128 * 80; i++) sky[4 * i] = .3f + .001f * f, sky[4 * i + 1] = .4f, sky[4 * i + 2] = .7f, sky[4 * i + 3] = 1;
	[testAtmosphere replaceRegion:MTLRegionMake2D(0, 0, 128, 80) mipmapLevel:0 withBytes:sky bytesPerRow:128 * 8];
	for (int i = 0; i < 256 * 128; i++) sky[4 * i] = sky[4 * i + 1] = sky[4 * i + 2] = .9f, sky[4 * i + 3] = .5f + .4f * ((i + f) % 7) / 6;
	[testCloudDome replaceRegion:MTLRegionMake2D(0, 0, 256, 128) mipmapLevel:0 withBytes:sky bytesPerRow:256 * 8];
	free(sky);
	// A trapezoid between the camera and the wall, in camera-relative positions; its left half is opaque red skin.
	float lift = .05f * f;
	SynthVertex *v = s->vertices.contents;
	const float corners[4][2] = {{8, 8}, {12, 8}, {11, 11}, {9, 11}};
	for (int k = 0; k < 4; k++) {
		v[k] = (SynthVertex){{corners[k][0] + p->grid.x, corners[k][1] + lift + p->grid.y, 12 + p->grid.z}, {255, 255, 255, 255},
		                     {k == 1 || k == 2, k >= 2}};
	}
	check(mc_gipixel_actor_begin(s->side.s, 1), "synthetic entity geometry");
	check(mc_gipixel_actor_record(s->side.s, s->vertices, 0, 1, sizeof(SynthVertex), 16, 12, s->skin, .1f), "synthetic entity draw");
}
static void synthOpen(Replay *r, Synth *s, const SynthScene *sc) {
	memset(s, 0, sizeof(*s));
	sideOpen(r, &s->side, NULL, nil);
	if (sc->switches && !sc->late) synthSwitchesOn(s->side.s);
	s->cells = calloc((size_t)SYN_N * SYN_N * SYN_N, sizeof(GiCell));
	synthDetails(s->side.g);
	synthCells(s->cells, sc, 0);
	synthPublish(s->side.g, s->cells, sc);
	s->side.color = giPixelTexture(s->side.s, MTLPixelFormatRGBA16Float, SYN_AW, SYN_AH, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, @"synthetic scene");
	s->side.depth = giPixelTexture(s->side.s, MTLPixelFormatDepth32Float, SYN_AW, SYN_AH, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, @"synthetic depth");
	[testGpu release];
	testGpu = [r->ctx.device newBufferWithLength:512 options:MTLResourceStorageModeShared];
	((float *)testGpu.contents)[44] = 1;
	[testMoving release];
	[testAtmosphere release];
	[testCloudDome release];
	testMoving = nil;
	testAtmosphere = testCloudDome = nil;
	testPlantSway = NULL;
	if (!sc->actors) return;
	testMoving = [r->ctx.device newBufferWithLength:sizeof(SynthMovingFrame) options:MTLResourceStorageModeShared];
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:128 height:80 mipmapped:NO];
	td.storageMode = MTLStorageModeShared;
	td.usage = MTLTextureUsageShaderRead;
	testAtmosphere = [r->ctx.device newTextureWithDescriptor:td];
	td.width = 256;
	td.height = 128;
	testCloudDome = [r->ctx.device newTextureWithDescriptor:td];
	td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2 height:1 mipmapped:NO];
	td.storageMode = MTLStorageModeShared;
	s->skin = [r->ctx.device newTextureWithDescriptor:td];
	uint8_t pixels[8] = {255, 0, 0, 255, 0, 0, 255, 0};
	[s->skin replaceRegion:MTLRegionMake2D(0, 0, 2, 1) mipmapLevel:0 withBytes:pixels bytesPerRow:8];
	s->vertices = [r->ctx.device newBufferWithLength:4 * sizeof(SynthVertex) options:MTLResourceStorageModeShared];
	// Flat distant ground around the local volume, its top a block below the local floor.
	enum { FAR = 48 };
	GiFarCell *columns = calloc(FAR * FAR, sizeof(GiFarCell));
	for (int i = 0; i < FAR * FAR; i++) {
		for (int k = 0; k < 4; k++) {
			columns[i].bounds[k] = 6 + (i % 5 == 0);
			columns[i].topColor[k] = 0x405060u + (uint32_t)(i % 3);
			columns[i].wallColor[k] = 0x303030u;
		}
		columns[i].flags = 0xf0fu;
	}
	s->side.far = mc_fargi_new(&r->ctx);
	check(s->side.far && mc_fargi_submit(s->side.far, -32, -32, FAR, columns), "synthetic distant terrain");
	free(columns);
	int state = 0;
	for (int i = 0; i < 20000 && !(state & 12); i++) {
		state = mc_fargi_poll(s->side.far);
		if (!(state & 12)) usleep(500);
	}
	check(state & 4, "synthetic distant terrain publication");
}
static void synthClose(Synth *s) {
	[s->skin release];
	[s->vertices release];
	free(s->cells);
	sideClose(&s->side);
}
// One frame as ShadePixelGi runs it: begin, the world pass's guides, entity draws, then the resolve.
static FrameResult synthFrame(Replay *r, Synth *s, const SynthScene *sc, int f) {
	Enc *e = &r->enc;
	GiPixel *px = s->side.s;
	if (sc->models && !sc->period && f >= SYN_EDIT && !s->edited) {
		synthCells(s->cells, sc, f);
		synthPublish(s->side.g, s->cells, sc);
		s->edited = true;
	}
	// A held scene's inputs follow the jitter phase: rasterised under the same jitter, the guides repeat with it.
	const int phase = sc->period ? f % sc->period : f;
	mc_gipixel_set_far(px, s->side.far);
	check(mc_gipixel_begin_scaled(px, e, SYN_AW, SYN_AH, SYN_RW, SYN_RH, 1, 2, 3) != 0, "synthetic guides");
	synthFill(e, px->material, 8, synthMaterial, phase);
	synthFill(e, px->rasterDepth, 4, synthRasterDepth, phase);
	synthFill(e, px->replaced, 8, synthReplaced, phase);
	synthFill(e, s->side.color, 8, synthColor, phase);
	synthFill(e, s->side.depth, 4, synthRasterDepth, phase);
	GiPixelParams p = synthParams(sc, f);
	// geometry.m's wind and pusher, with a gust that changes every frame.
	static float sway[60];
	memset(sway, 0, sizeof sway);
	sway[0] = .57f, sway[1] = .81f, sway[3] = .29f, sway[4] = sway[5] = 1, sway[7] = 1.7f, sway[9] = .27f + .03f * phase;
	sway[12] = sway[13] = sway[15] = 1, sway[16] = 1.5f, sway[17] = -1, sway[18] = -4, sway[19] = 1.6f, sway[48] = 2;
	testPlantSway = sway;
	if (sc->actors) synthActorInputs(r, s, &p, f);
	// The notes are left alone: an armed capture reads the previous frame's at the top of this resolve.
	int method = mc_gipixel_resolve(px, s->side.g, e, s->side.color, s->side.depth, &p);
	check(method > 0, "synthetic resolve");
	return frameResult(e, px, s->side.color, method);
}
// frames are returned in out (when given); with a directory the capture is armed and written there first.
static void synthRun(Replay *r, const SynthScene *sc, int frames, const char *directory, int options, FrameResult *out) {
	Synth s;
	synthOpen(r, &s, sc);
	if (sc->late) {
		synthWarming = true;
		for (int w = 0; w < SYN_WARM; w++) @autoreleasepool {
			FrameResult result = synthFrame(r, &s, sc, 0);
			frameRelease(&result);
		}
		synthWarming = false;
		if (s.side.s->building) dispatch_group_wait(s.side.s->building, DISPATCH_TIME_FOREVER);
		synthSwitchesOn(s.side.s);
		giRaySync = 0;
	}
	if (directory) {
		NSString *notes = [NSString stringWithFormat:@"{\"synthetic\":\"%s\",\"frames\":%d}", sc->name, frames];
		check(mc_gicap_begin(directory, notes.UTF8String, frames, options) == 1, "arm the capture");
	}
	// The capture records a frame's outcome when the next one starts: one more frame finishes it.
	for (int f = 0; f < frames + (directory ? 1 : 0); f++) {
		@autoreleasepool {
			if (sc->late && f >= SYN_LATE && s.side.s->building) dispatch_group_wait(s.side.s->building, DISPATCH_TIME_FOREVER);
			FrameResult result = synthFrame(r, &s, sc, f);
			if (out && f < frames) out[f] = result;
			else frameRelease(&result);
		}
	}
	if (directory) {
		int state = 0;
		char message[1200];
		for (int i = 0; i < 120000 && state != 4 && state != -1; i++) {
			state = mc_gicap_poll(message, sizeof message);
			if (state != 4 && state != -1) usleep(1000);
		}
		check(state == 4, message);
	}
	if (sc->late && s.side.s->building) dispatch_group_wait(s.side.s->building, DISPATCH_TIME_FOREVER);
	giRaySync = GI_RAY_SYNC;
	synthClose(&s);
}
static void replayFrames(Replay *r, NSString *dir, int frames, FrameResult *out) {
	Capture c;
	captureOpen(&c, dir);
	check(frames == c.frames, "capture frame count");
	Side d;
	sideOpen(r, &d, NULL, nil);
	RunSpec spec = {0, 0, -1, true};
	RunCheck rc = {0};
	for (int f = 0; f < frames; f++) @autoreleasepool { out[f] = sideFrame(r, &d, &c, f, &spec, &rc); }
	printChecks(dir.lastPathComponent.UTF8String, &rc);
	check(rc.compared == frames && rc.methodsMatched == frames && rc.variantsMatched == frames && rc.gridsMatched == frames,
	      "the replay runs every frame with the game's filter, variant and grid");
	sideClose(&d);
	captureClose(&c);
}
// The composite inside the active region: outside it the direct run's junk stays, the replay's texture is clear.
static bool sameRegion(const FrameResult *a, const FrameResult *b) {
	if (a->colorW != b->colorW || a->colorBytes != b->colorBytes) return false;
	size_t row = (size_t)a->colorW * a->colorBytes;
	for (int y = 0; y < SYN_RH; y++)
		if (memcmp((const uint8_t *)a->color.bytes + y * row, (const uint8_t *)b->color.bytes + y * row, (size_t)SYN_RW * a->colorBytes)) return false;
	return true;
}
static bool sameFrames(const char *what, FrameResult *direct, FrameResult *replayed, int frames) {
	int raw = 0, filtered = 0, composed = 0;
	for (int f = 0; f < frames; f++) {
		raw += [direct[f].raw isEqualToData:replayed[f].raw];
		filtered += [direct[f].output isEqualToData:replayed[f].output];
		composed += sameRegion(&direct[f], &replayed[f]);
	}
	printf("ROUNDTRIP %s frames=%d raw_identical=%d filtered_identical=%d composed_identical=%d trace=%dx%d\n", what, frames, raw, filtered,
	       composed, direct[0].w, direct[0].h);
	return raw == frames && filtered == frames && composed == frames;
}
static long long directoryBytes(NSString *dir) {
	long long total = 0;
	for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL])
		total += [[NSFileManager.defaultManager attributesOfItemAtPath:[dir stringByAppendingPathComponent:name] error:NULL] fileSize];
	return total;
}

static int modeWrite(Replay *r, const char *scene, const char *directory) {
	const SynthScene *sc = synthFind(scene);
	check(![NSFileManager.defaultManager fileExistsAtPath:[NSString stringWithUTF8String:directory]], "write into a new directory");
	synthRun(r, sc, sc->frames, directory, 2, NULL); // LZFSE: the committed copy is the smallest
	printf("WROTE %s: %s, %lld bytes\n", sc->name, directory, directoryBytes([NSString stringWithUTF8String:directory]));
	return 0;
}
// The switches scene's capture keeps the flags above bit 31 of every dispatch (the strict replay above has compared them
// frame by frame), and a replay that leaves the captured switches aside, as replays did before captures kept them, runs
// other pipelines and gives other frames: the control that shows the replay takes them from the capture.
static void replaySides(Replay *r, Capture *c, int sides, const RunSpec *specs, int frames, Metrics *m, RunCheck *checks, bool shared);
static bool synthSwitches(Replay *r, NSString *dir, FrameResult *direct, int frames) {
	NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"manifest.json"]]
	                                                         options:0 error:NULL];
	uint64_t seen = 0;
	int kept = 0;
	for (NSDictionary *row in manifest[@"frame"]) {
		uint64_t d[4];
		if (!captureDispatch(row, d)) continue;
		kept++;
		seen |= d[0] | d[1] | d[2] | d[3];
	}
	const uint64_t want = GI_RAY_LIGHT_CACHE | GI_RAY_LIGHT_CACHE_BOUNCE | GI_RAY_BOUNCE_SPLIT | GI_RAY_BOUNCE_PASS | GI_RAY_ACTOR_SHADE;
	Capture c;
	captureOpen(&c, dir);
	Side d;
	sideOpen(r, &d, NULL, nil);
	RunSpec spec = {0, 0, -1, false};
	RunCheck rc = {0};
	int raw = 0;
	replayIgnoresSwitches = true;
	for (int f = 0; f < frames; f++) @autoreleasepool {
		FrameResult result = sideFrame(r, &d, &c, f, &spec, &rc);
		raw += [result.raw isEqualToData:direct[f].raw];
		frameRelease(&result);
	}
	replayIgnoresSwitches = false;
	sideClose(&d);
	captureClose(&c);
	printf("SWITCHES rows_with_dispatch=%d/%d high_flags=0x%llx (want 0x%llx: %s); without the captured switches: dispatch_matched=%d/%d "
	       "raw_identical=%d/%d\n", kept, frames, (unsigned long long)(seen >> 32 << 32), (unsigned long long)want,
	       capVariantName64(seen & ~0xffffffffull).UTF8String, rc.dispatchMatched, rc.dispatchCompared, raw, frames);
	bool ok = kept == frames && (seen & want) == want && rc.dispatchMatched < rc.dispatchCompared && raw < frames;
	if (!ok) printf("FAIL the capture does not keep the high flags, or the replay does not need them\n");
	// An override for one side leaves the other side the captured switch: compare's side B without the cache
	// (GI_LIGHT_CACHE_B=0) beside a side A that keeps the cache the capture was taken with.
	check(!getenv("GI_LIGHT_CACHE") && !getenv("GI_LIGHT_CACHE_B"), "the round trip sets the light cache's environment itself");
	setenv("GI_LIGHT_CACHE_B", "0", 1);
	captureOpen(&c, dir);
	RunSpec specs[2] = {{0, 0, -1, false}, {0, 0, -1, false}};
	RunCheck sides[2] = {};
	Metrics m;
	metricsOpen(&m, @"switches", frames, 2);
	replaySides(r, &c, 2, specs, frames, &m, sides, false);
	metricsClose(&m);
	captureClose(&c);
	unsetenv("GI_LIGHT_CACHE_B");
	printf("ONE_SIDED GI_LIGHT_CACHE_B=0: side A dispatch_matched=%d/%d (the captured cache), side B %d/%d (without it)\n", sides[0].dispatchMatched,
	       sides[0].dispatchCompared, sides[1].dispatchMatched, sides[1].dispatchCompared);
	bool sided = sides[0].dispatchMatched == frames && sides[1].dispatchMatched < frames;
	if (!sided) printf("FAIL an override for side B alone changed side A's captured switch\n");
	return ok && sided;
}
// The late scene: its first frames traced without the features whose pipelines were still building, the later ones with
// them; no row records a dispatch for a frame that was not drawn. The replay follows what ran (the strict replay above
// matched every dispatch and frame), and counts the frames it held a feature back on; a control replay that traces every
// frame with what its switches ask for, as the replay did before, differs on the early frames.
static void synthReplayCount(Replay *r, Capture *c, FrameResult *direct, int frames, RunCheck *rc, int *raw) {
	Side d;
	sideOpen(r, &d, NULL, nil);
	RunSpec spec = {0, 0, -1, false};
	*raw = 0;
	for (int f = 0; f < frames; f++) @autoreleasepool {
		FrameResult result = sideFrame(r, &d, c, f, &spec, rc);
		*raw += [result.raw isEqualToData:direct[f].raw];
		frameRelease(&result);
	}
	sideClose(&d);
}
static bool synthLate(Replay *r, NSString *dir, FrameResult *direct, int frames) {
	NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"manifest.json"]]
	                                                         options:0 error:NULL];
	int cacheWithout = 0, cacheWith = 0, splitWithout = 0, splitWith = 0, drawnWithout = 0, undrawnWith = 0;
	for (NSDictionary *row in manifest[@"frame"]) {
		uint64_t d[4];
		bool kept = captureDispatch(row, d);
		bool drawn = [row[@"method"] intValue] > 0 && [row[@"method"] intValue] != GI_RESOLVE_WAITING;
		drawnWithout += drawn && !kept;
		undrawnWith += !drawn && kept;
		if (!kept) continue;
		uint64_t traced = d[0] | d[1] | d[2];
		bool cacheOn = ([row[@"switches"][@"lightCache"] intValue] & 1) != 0, splitOn = [row[@"switches"][@"bounceCycle"] intValue] > 1;
		cacheWithout += cacheOn && !(traced & GI_RAY_LIGHT_CACHE);
		cacheWith += cacheOn && (traced & GI_RAY_LIGHT_CACHE);
		splitWithout += splitOn && !d[1];
		splitWith += splitOn && d[1];
	}
	Capture c;
	captureOpen(&c, dir);
	RunCheck follow = {0}, control = {0};
	int followRaw, controlRaw;
	synthReplayCount(r, &c, direct, frames, &follow, &followRaw);
	replayIgnoresUnready = true;
	synthReplayCount(r, &c, direct, frames, &control, &controlRaw);
	replayIgnoresUnready = false;
	captureClose(&c);
	printf("LATE frames=%d light cache asked: traced without %d, with %d; bounce split asked: without %d, with %d; drawn frames without a "
	       "dispatch %d, undrawn frames with one %d; replay following what ran: dispatch_matched=%d/%d raw_identical=%d/%d "
	       "traced_without_unready=%d (cache %d, split %d, shade %d, feet %d, young %d); every frame with what its switches ask: "
	       "dispatch_matched=%d/%d raw_identical=%d/%d\n", frames, cacheWithout, cacheWith, splitWithout, splitWith, drawnWithout, undrawnWith,
	       follow.dispatchMatched, follow.dispatchCompared, followRaw, frames, follow.unready, follow.unreadyKinds[0], follow.unreadyKinds[1],
	       follow.unreadyKinds[2], follow.unreadyKinds[3], follow.unreadyKinds[4], control.dispatchMatched, control.dispatchCompared,
	       controlRaw, frames);
	bool ok = cacheWithout > 0 && cacheWith > 0 && drawnWithout == 0 && undrawnWith == 0 && follow.unready > 0 &&
	          follow.dispatchMatched == follow.dispatchCompared && followRaw == frames && control.dispatchMatched < control.dispatchCompared &&
	          controlRaw < frames;
	if (!ok) printf("FAIL the late capture does not show frames traced before their pipelines were ready, or the replay does not follow them\n");
	return ok;
}
// The loop a held capture is replayed in (specks) must be indistinguishable from a capture that goes on: two jitter
// periods captured and looped twice against four periods captured, from the same synthetic run. As a control, the
// loop again with captured frame 0's own reprojection at the wrap (reset cleared), which a wrong carry would equal.
static int replayCycle(Replay *r, Capture *c, int frames, const RunSpec *spec, FrameResult *out) {
	Side d;
	sideOpen(r, &d, NULL, nil);
	RunCheck rc = {0};
	for (int f = 0; f < frames; f++) @autoreleasepool { out[f] = sideFrame(r, &d, c, f, spec, &rc); }
	sideClose(&d);
	return rc.frames;
}
static void countSame(const FrameResult *a, const FrameResult *b, int frames, int *raw, int *filtered, int *composed) {
	*raw = *filtered = *composed = 0;
	for (int f = 0; f < frames; f++) {
		*raw += [a[f].raw isEqualToData:b[f].raw];
		*filtered += [a[f].output isEqualToData:b[f].output];
		*composed += [a[f].color isEqualToData:b[f].color];
	}
}
static bool synthWrap(Replay *r, NSString *tmp) {
	const SynthScene *sc = synthFind("held");
	const int P = sc->period, frames = 4 * P;
	NSString *shortDir = [tmp stringByAppendingPathComponent:@"held-2"], *longDir = [tmp stringByAppendingPathComponent:@"held-4"];
	synthRun(r, sc, 2 * P, shortDir.fileSystemRepresentation, 0, NULL);
	synthRun(r, sc, frames, longDir.fileSystemRepresentation, 0, NULL);
	Capture a, b;
	captureOpen(&a, shortDir);
	captureOpen(&b, longDir);
	Cycle ca = captureCycle(&a), cb = captureCycle(&b);
	cyclePrint("held-2", &ca);
	cyclePrint("held-4", &cb);
	bool ok = ca.held && cb.held && ca.period == P && cb.period == P && ca.loop == 2 * P && cb.loop == frames &&
	          ca.previousMatched == ca.previousCompared && !strcmp(ca.differing, "none") && !strcmp(cb.differing, "none");
	if (!ok) printf("FAIL the held captures do not show a jitter period of %d with nothing else changing\n", P);
	FrameResult *looped = calloc(frames, sizeof(FrameResult)), *straight = calloc(frames, sizeof(FrameResult)),
	            *control = calloc(frames, sizeof(FrameResult));
	GiPixelParams own = ca.across;
	own.prevViewProj = ca.first.prevViewProj;
	RunSpec loop = {0, 0, -1, false, ca.loop, &ca.across, false}, plain = {0, 0, -1, false}, wrong = {0, 0, -1, false, ca.loop, &own, false};
	replayCycle(r, &a, frames, &loop, looped);
	replayCycle(r, &b, frames, &plain, straight);
	replayCycle(r, &a, frames, &wrong, control);
	int raw, filtered, composed, controlRaw, controlFiltered, controlComposed;
	countSame(looped, straight, frames, &raw, &filtered, &composed);
	countSame(control, straight, frames, &controlRaw, &controlFiltered, &controlComposed);
	printf("WRAP held: %d frames looped over %d captured against %d captured: raw_identical=%d filtered_identical=%d composed_identical=%d; "
	       "with frame 0's own reprojection at the wrap: raw_identical=%d filtered_identical=%d composed_identical=%d\n",
	       frames, 2 * P, frames, raw, filtered, composed, controlRaw, controlFiltered, controlComposed);
	ok &= raw == frames && filtered == frames && composed == frames;
	ok &= controlRaw + controlFiltered < 2 * frames; // the comparison sees what the wrap carries
	for (int f = 0; f < frames; f++) {
		frameRelease(&looped[f]);
		frameRelease(&straight[f]);
		frameRelease(&control[f]);
	}
	free(looped);
	free(straight);
	free(control);
	captureClose(&a);
	captureClose(&b);
	return ok;
}
static int modeRoundTrip(Replay *r, int count, char **captures) {
	bool ok = true;
	NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"mcopt-giroundtrip-%d", getpid()]];
	for (size_t i = 0; i < sizeof synthScenes / sizeof *synthScenes; i++) {
		const SynthScene *sc = &synthScenes[i];
		int frames = sc->frames + 2;
		NSString *dir = [tmp stringByAppendingPathComponent:@(sc->name)];
		FrameResult *direct = calloc(frames, sizeof(FrameResult)), *replayed = calloc(frames, sizeof(FrameResult));
		synthRun(r, sc, frames, dir.fileSystemRepresentation, 0, direct);
		printf("CAPTURED %s: %d frames, %lld bytes\n", sc->name, frames, directoryBytes(dir));
		replayFrames(r, dir, frames, replayed);
		ok &= sameFrames(sc->name, direct, replayed, frames);
		if (sc->switches && !sc->late) ok &= synthSwitches(r, dir, direct, frames);
		if (sc->late) ok &= synthLate(r, dir, direct, frames);
		for (int f = 0; f < frames; f++) {
			frameRelease(&direct[f]);
			frameRelease(&replayed[f]);
		}
		free(direct);
		free(replayed);
		[NSFileManager.defaultManager removeItemAtPath:dir error:NULL];
	}
	ok &= synthWrap(r, tmp);
	// Committed captures stay replayable: their scene is made anew by today's code and compared with the replay.
	for (int i = 0; i < count; i++) {
		NSString *dir = [NSString stringWithUTF8String:captures[i]];
		NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"manifest.json"]] options:0 error:NULL];
		NSString *scene = manifest[@"game"][@"synthetic"];
		check(scene != nil, "a committed capture names its synthetic scene");
		const SynthScene *sc = synthFind(scene.UTF8String);
		int frames = [manifest[@"frames"] intValue];
		FrameResult *direct = calloc(frames, sizeof(FrameResult)), *replayed = calloc(frames, sizeof(FrameResult));
		synthRun(r, sc, frames, NULL, 0, direct);
		replayFrames(r, dir, frames, replayed);
		ok &= sameFrames([NSString stringWithFormat:@"%@ (committed)", dir.lastPathComponent].UTF8String, direct, replayed, frames);
		for (int f = 0; f < frames; f++) {
			frameRelease(&direct[f]);
			frameRelease(&replayed[f]);
		}
		free(direct);
		free(replayed);
	}
	[NSFileManager.defaultManager removeItemAtPath:tmp error:NULL];
	check(ok, "replayed frames are bit-identical to the frames the scenes gave directly");
	printf("PASS GI capture round trip: synthetic scenes captured through the game's path replay bit for bit\n");
	return 0;
}
