// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The local player's model for reflection rays (mcopt.shade.ptgi.test.reflections; GiPlayer in mcgientities.m,
// giPlayerIntersect in ptgi_player.metal). A known quad set, recorded through the same call the game uses, built into its
// own primitive structure and probed by rays: distances, draws, triangles, texels, tints, holes and normals must equal
// the input. Then the full resolve: a frame with a player model set must equal one without, bit for bit, and the main
// scene must keep its instances.
typedef struct {
	float p[3], uv[2];
	uint8_t tint[4];
} PlayerVertex;
_Static_assert(sizeof(PlayerVertex) == GI_PLAYER_STRIDE, "player vertex layout");
#define GI_SHADER_SOURCE(...) @#__VA_ARGS__
static NSString *const playerProbeKernel = GI_SHADER_SOURCE(
kernel void player_probe(primitive_acceleration_structure player [[buffer(0)]], device const GiActorArgs &args [[buffer(1)]],
                         device const float4 *rays [[buffer(2)]], device float4 *out [[buffer(3)]],
                         uint i [[thread_position_in_grid]]) {
	float3 origin = rays[2 * i].xyz, direction = rays[2 * i + 1].xyz;
	GiPlayerHit hit = giPlayerIntersect(origin, direction, .001, rays[2 * i].w, player, args);
	float3 normal = 0, albedo = 0;
	if (hit.hit) giPlayerSurface(args, hit, direction, normal, albedo);
	out[3 * i] = float4(hit.distance, hit.geometry, hit.primitive, hit.hit ? 1 : 0);
	out[3 * i + 1] = float4(albedo, 0);
	out[3 * i + 2] = float4(normal, 0);
}
);
#undef GI_SHADER_SOURCE

static void playerQuad(PlayerVertex *v, simd_float3 a, simd_float3 b, simd_float3 c, simd_float3 d, const uint8_t tint[4]) {
	// Corners in the game's quad order; uv (0,1) (1,1) (1,0) (0,0), so v grows downwards as on a skin.
	const float uv[4][2] = {{0, 1}, {1, 1}, {1, 0}, {0, 0}};
	simd_float3 corners[4] = {a, b, c, d};
	for (int i = 0; i < 4; i++) {
		memcpy(v[i].p, &corners[i], 12);
		memcpy(v[i].uv, uv[i], 8);
		memcpy(v[i].tint, tint, 4);
	}
}
static id<MTLTexture> playerTexture(id<MTLDevice> device, MTLPixelFormat format, int width, int height, const uint8_t *rgba) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
	td.storageMode = MTLStorageModeShared;
	id<MTLTexture> t = [device newTextureWithDescriptor:td];
	[t replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:rgba bytesPerRow:4 * width];
	return t;
}
// The axis-aligned box quads around the camera, as a head around the eye: six faces, wound outwards.
static void playerBox(PlayerVertex *v, float r, const uint8_t tint[4]) {
	simd_float3 c[8];
	for (int i = 0; i < 8; i++) c[i] = (simd_float3){i & 1 ? r : -r, i & 2 ? r : -r, i & 4 ? r : -r};
	const int faces[6][4] = {{0, 1, 3, 2}, {4, 6, 7, 5}, {0, 4, 5, 1}, {2, 3, 7, 6}, {0, 2, 6, 4}, {1, 5, 7, 3}};
	for (int f = 0; f < 6; f++) playerQuad(v + 4 * f, c[faces[f][0]], c[faces[f][1]], c[faces[f][2]], c[faces[f][3]], tint);
}
static float playerSrgb(float c) {
	return c > .04045f ? powf((c + .055f) / 1.055f, 2.4f) : c / 12.92f;
}

static void checkPlayerStructure(Ctx *ctx, NSString *source) {
	MTLCompileOptions *options = [[MTLCompileOptions new] autorelease];
	options.languageVersion = MTLLanguageVersion3_0;
	NSError *error = nil;
	id<MTLLibrary> library = [[ctx->device newLibraryWithSource:[source stringByAppendingString:playerProbeKernel]
	                                                     options:options error:&error] autorelease];
	check(library != nil, error.localizedDescription.UTF8String);
	id<MTLFunction> fn = [[library newFunctionWithName:@"player_probe"] autorelease];
	id<MTLComputePipelineState> pipe = [[ctx->device newComputePipelineStateWithFunction:fn error:&error] autorelease];
	check(pipe != nil, error.localizedDescription.UTF8String);

	// Camera-relative quads: draw 0 (a 2x2 skin, one texel a hole) holds quad 0 at z=-1 and quad 1 at z=-3 off to the side;
	// draw 1 (a grey sRGB skin, orange tint) is a larger quad behind quad 0; draw 2 is a head box around the eye.
	const uint8_t white[4] = {255, 255, 255, 255}, orange[4] = {255, 128, 0, 255};
	enum { QUADS = 3 + 6 };
	PlayerVertex v[QUADS * 4];
	playerQuad(v, (simd_float3){1.5, -.5, -1}, (simd_float3){2.5, -.5, -1}, (simd_float3){2.5, .5, -1}, (simd_float3){1.5, .5, -1}, white);
	playerQuad(v + 4, (simd_float3){4.5, -.5, -3}, (simd_float3){5.5, -.5, -3}, (simd_float3){5.5, .5, -3}, (simd_float3){4.5, .5, -3}, white);
	playerQuad(v + 8, (simd_float3){1, -1, -2}, (simd_float3){3, -1, -2}, (simd_float3){3, 1, -2}, (simd_float3){1, 1, -2}, orange);
	playerBox(v + 12, .25f, white);
	const uint8_t skin[16] = {255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 0}, grey[4] = {188, 188, 188, 255},
	              yellow[4] = {255, 255, 0, 255};
	id<MTLTexture> a = playerTexture(ctx->device, MTLPixelFormatRGBA8Unorm, 2, 2, skin),
	               b = playerTexture(ctx->device, MTLPixelFormatRGBA8Unorm_sRGB, 1, 1, grey),
	               c = playerTexture(ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, yellow);
	GiPlayerDrawInput draws[3] = {{(uint64_t)(uintptr_t)a, 0, 2, .1f, 0}, {(uint64_t)(uintptr_t)b, 2, 1, .1f, 0},
	                              {(uint64_t)(uintptr_t)c, 3, 6, .1f, 0}};
	GiPlayer *player = giPlayerNew(ctx->device);
	// Invalid sets keep nothing.
	GiPlayerDrawInput bad = draws[2];
	bad.quads = 7;
	check(!giPlayerSet(player, v, QUADS, &bad, 1) && !giPlayerQuads(player), "a draw past the vertices is refused");
	bad = draws[0];
	bad.texture = 0;
	check(giPlayerSet(player, v, QUADS, &bad, 1) && giPlayerQuads(player) == QUADS, "a draw without a texture is kept (flat grey)");
	giPlayerClear(player);
	bad = draws[0];
	bad.cutoff = NAN;
	check(!giPlayerSet(player, v, QUADS, &bad, 1), "a draw without a cutoff is refused");
	check(!giPlayerSet(player, v, GI_PLAYER_QUADS + 1, draws, 3), "more quads than the budget are refused");
	check(giPlayerSet(player, v, QUADS, draws, 3) && giPlayerQuads(player) == QUADS, "the quad set is kept");
	// The set holds its own copies: the caller's vertices and textures may go.
	PlayerVertex kept[QUADS * 4];
	memcpy(kept, v, sizeof(v));
	memset(v, 0, sizeof(v));
	[a release];
	[b release];
	[c release];

	simd_float3 offset = {10, 9, 12}; // camera position in the traced volume
	typedef struct {
		simd_float3 origin, direction;
		float tMax;
		int hit, geometry, primitive;
		float distance;
		simd_float3 albedo, normal;
		const char *what;
	} Probe;
	// A slanted ray from (1.2, -1, .5) aimed at the eye enters the head box through its +x side.
	simd_float3 slantFrom = {1.2f, -1, .5f}, slant = simd_normalize(-slantFrom);
	float slantEntry = simd_length(slantFrom) * (1 - .25f / 1.2f);
	float greyLinear = playerSrgb(188 / 255.f);
	Probe probes[] = {
		{{1.75, .25, 0}, {0, 0, -1}, 16, 1, 0, -1, 1, {1, 0, 0}, {0, 0, 1}, "red texel of the first quad"},
		{{2.25, .25, 0}, {0, 0, -1}, 16, 1, 0, -1, 1, {0, 1, 0}, {0, 0, 1}, "green texel"},
		{{1.75, -.25, 0}, {0, 0, -1}, 16, 1, 0, -1, 1, {0, 0, 1}, {0, 0, 1}, "blue texel"},
		{{2.25, -.25, 0}, {0, 0, -1}, 16, 1, 1, -1, 2, {greyLinear, greyLinear * 128 / 255.f, 0}, {0, 0, 1},
		 "a hole passes to the tinted sRGB quad behind"},
		{{4.75, .25, 0}, {0, 0, -1}, 16, 1, 0, 3, 3, {1, 0, 0}, {0, 0, 1}, "second quad of a draw: its own triangle ids"},
		{{8, 0, 0}, {0, 0, -1}, 16, 0, 0, 0, 0, {0}, {0}, "a ray beside the model misses"},
		{{1.75, .25, 0}, {0, 0, -1}, .5, 0, 0, 0, 0, {0}, {0}, "a hit beyond tMax is not taken"},
		{{0, -2, 0}, {0, 1, 0}, 16, 1, 2, -1, 1.75, {1, 1, 0}, {0, -1, 0}, "a ray from below meets the face around the eye"},
		{slantFrom, slant, 16, 1, 2, -1, slantEntry, {1, 1, 0}, {1, 0, 0}, "a slanted ray to the eye meets the head's side"},
		{{0, 0, 0}, {0, 0, -1}, 16, 1, 2, -1, .25, {1, 1, 0}, {0, 0, 1}, "from the eye itself the head's inside is met"},
	};
	enum { PROBES = sizeof(probes) / sizeof(probes[0]) };

	id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
	GiPlayerFrame frame = {};
	check(giPlayerBuild(player, cb, offset, 32, true, &frame), "player structure built");
	check(frame.draws == 3 && frame.quads == QUADS && frame.allocatedBytes > 0, "player structure counts");
	giPlayerClear(player);
	id<MTLBuffer> rays = [ctx->device newBufferWithLength:PROBES * 2 * sizeof(simd_float4) options:MTLResourceStorageModeShared];
	id<MTLBuffer> out = [ctx->device newBufferWithLength:PROBES * 3 * sizeof(simd_float4) options:MTLResourceStorageModeShared];
	simd_float4 *r = rays.contents;
	for (int i = 0; i < PROBES; i++) {
		simd_float3 o = probes[i].origin + offset;
		r[2 * i] = (simd_float4){o.x, o.y, o.z, probes[i].tMax};
		r[2 * i + 1] = (simd_float4){probes[i].direction.x, probes[i].direction.y, probes[i].direction.z, 0};
	}
	id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
	[e setComputePipelineState:pipe];
	[e setAccelerationStructure:frame.structure atBufferIndex:0];
	[e setBuffer:frame.arguments offset:0 atIndex:1];
	[e setBuffer:rays offset:0 atIndex:2];
	[e setBuffer:out offset:0 atIndex:3];
	[e useResource:frame.vertices usage:MTLResourceUsageRead];
	for (id<MTLTexture> t in frame.textures) [e useResource:t usage:MTLResourceUsageRead];
	[e dispatchThreads:MTLSizeMake(PROBES, 1, 1) threadsPerThreadgroup:MTLSizeMake(PROBES, 1, 1)];
	[e endEncoding];
	giPlayerReleaseFrame(&frame);
	[cb commit];
	[cb waitUntilCompleted];
	check(cb.status == MTLCommandBufferStatusCompleted, cb.error.description.UTF8String);
	simd_float4 *o = out.contents;
	int passed = 0;
	for (int i = 0; i < PROBES; i++) {
		const Probe *q = &probes[i];
		simd_float4 h = o[3 * i], col = o[3 * i + 1], n = o[3 * i + 2];
		bool ok = (h.w == 1) == (q->hit == 1);
		if (q->hit) {
			ok = ok && fabsf(h.x - q->distance) < 1e-4f && h.y == q->geometry && (q->primitive < 0 || h.z == q->primitive);
			ok = ok && simd_length(col.xyz - q->albedo) < 2e-3f && simd_length(n.xyz - q->normal) < 1e-4f;
		}
		printf("PLAYER probe %d %s: hit=%.0f t=%.4f draw=%.0f triangle=%.0f albedo=(%.3f %.3f %.3f) normal=(%.2f %.2f %.2f)\n", i,
		       ok ? "ok" : "WRONG", h.w, h.x, h.y, h.z, col.x, col.y, col.z, n.x, n.y, n.z);
		check(ok, q->what);
		passed += ok;
	}
	printf("PLAYER probes %d/%d\n", passed, PROBES);
	[rays release];
	[out release];

	// Cost of a player-sized frame: skin, outer layer, two armour layers, an item; 512 quads in 8 draws.
	enum { COST_QUADS = 512, COST_DRAWS = 8, RUNS = 21 };
	PlayerVertex *many = calloc(COST_QUADS * 4, sizeof(*many));
	for (int q = 0; q < COST_QUADS; q++) {
		float x = (q % 16) * .06f - .5f, y = (q / 16) * .06f - 1.6f, z = (q % 3) * .1f - .3f;
		playerQuad(many + 4 * q, (simd_float3){x, y, z}, (simd_float3){x + .05f, y, z}, (simd_float3){x + .05f, y + .05f, z},
		           (simd_float3){x, y + .05f, z}, white);
	}
	id<MTLTexture> t = playerTexture(ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, yellow);
	GiPlayerDrawInput costDraws[COST_DRAWS];
	for (int d = 0; d < COST_DRAWS; d++) costDraws[d] = (GiPlayerDrawInput){(uint64_t)(uintptr_t)t, d * COST_QUADS / COST_DRAWS, COST_QUADS / COST_DRAWS, .1f, 0};
	double gpu[RUNS];
	uint32_t cpu[RUNS], bytes = 0;
	for (int run = 0; run < RUNS; run++) {
		check(giPlayerSet(player, many, COST_QUADS, costDraws, COST_DRAWS), "cost set kept");
		id<MTLCommandBuffer> timed = [ctx->queue commandBuffer];
		GiPlayerFrame f = {};
		check(giPlayerBuild(player, timed, offset, 32, true, &f), "cost build");
		cpu[run] = f.buildMicros;
		bytes = f.allocatedBytes;
		giPlayerReleaseFrame(&f);
		giPlayerClear(player);
		[timed commit];
		[timed waitUntilCompleted];
		gpu[run] = (timed.GPUEndTime - timed.GPUStartTime) * 1e6;
	}
	for (int i = 1; i < RUNS; i++)
		for (int j = i; j > 0 && gpu[j] < gpu[j - 1]; j--) { double s = gpu[j]; gpu[j] = gpu[j - 1]; gpu[j - 1] = s; }
	for (int i = 1; i < RUNS; i++)
		for (int j = i; j > 0 && cpu[j] < cpu[j - 1]; j--) { uint32_t s = cpu[j]; cpu[j] = cpu[j - 1]; cpu[j - 1] = s; }
	printf("PLAYER cost %d quads in %d draws: GPU build median %.1f us (min %.1f, max %.1f), CPU encode median %u us, %u bytes\n",
	       COST_QUADS, COST_DRAWS, gpu[RUNS / 2], gpu[0], gpu[RUNS - 1], cpu[RUNS / 2], bytes);
	[t release];
	free(many);
	giPlayerFree(player);
}

// The resolve with a player model set while the mirror does not run (switch off, no water): the frame is the same bit
// for bit, the main scene keeps its instances, and the model is consumed without building anything.
static void checkPlayerFrame(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             const _Float16 *material, const _Float16 *base, float z) {
	const uint8_t white[4] = {255, 255, 255, 255};
	PlayerVertex v[6 * 4];
	playerBox(v, .3f, white);
	const uint8_t yellow[4] = {255, 255, 0, 255};
	id<MTLTexture> t = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, yellow);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)t, 0, 6, .1f, 0};
	NSUInteger leaves = g->current.leaves.count;
	id<MTLAccelerationStructure> structure = g->current.scene;
	uint32_t hashes[3] = {0};
	for (int run = 0; run < 3; run++) {
		fill(enc, s->material, material, 8);
		fill(enc, s->rasterDepth, &z, 4);
		fill(enc, s->replaced, base, 8);
		fill(enc, scene, base, 8);
		clearDepth(enc, depth, z);
		finish(enc);
		bool with = run == 1;
		if (with) check(mc_gipixel_player_set(s, v, 6, &draw, 1, 1) == 1, "player model kept for the resolve");
		p.control.z = 1;
		p.control.w = 1;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) != 0, "resolve with and without a player model");
		finish(enc);
		check(s->playerFrame.structure == nil, "player structure released at the end of the resolve");
		check(!giPlayerQuads(s->player), "the resolve consumes the player model");
		check(s->playerQuads == 0 && s->playerDraws == 0, "no structure is built while the mirror does not run");
		check(g->current.leaves.count == leaves && g->current.scene == structure, "main scene unchanged");
		float *image = pixels(enc, scene);
		uint32_t h = 2166136261u;
		for (size_t i = 0; i < scene.width * scene.height * 4; i++) {
			uint32_t bits;
			memcpy(&bits, image + i, 4);
			h = (h ^ bits) * 16777619u;
		}
		free(image);
		hashes[run] = h;
	}
	[t release];
	printf("PLAYER frame hash without %08x, with %08x, without again %08x\n", hashes[0], hashes[1], hashes[2]);
	check(hashes[0] == hashes[2], "the frame repeats (the comparison is meaningful)");
	check(hashes[0] == hashes[1], "a player model leaves the GI frame unchanged");
	check(mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0) == 0 && s->player == NULL, "count 0 frees the player model");
}

// GI_PLAYER_POOL_ONLY: the player's model in the traced water mirror (giReflectPlayer in ptgi_water_reflections.metal).
// waterreflect.h's still pool (surface y=8.875) seen 16 degrees down, with two textured quads standing in it as a player
// model would: a 2x2 skin (red, green, grey, and a hole) across x 13-19, y 9-11.5 at z=12, and a magenta quad at z=2,
// x 13-15.5. Each trace texel is compared with a CPU reference: the view ray's crossing of the plane, the mirrored ray's
// nearest quad hit (holes passed through) against the terrain reference's hit, and a quad hit lit as the kernel lights
// it (skin colour times sun x cosine with an unblocked shadow ray, plus sky x skylight x (.5 + .5 n.y)). Every other
// texel must equal the mirror traced without the player model, bit for bit, and so must the composed frame. (a) No wall,
// sky light only: both quads show, the far one where the near one leaves room or has its hole. (b) waterreflect.h's
// sunlit wall at z=4: the near quad hides part of the wall and the wall hides the far quad, so the nearest hit wins
// either way.
typedef struct {
	float z, x0, x1, y0, y1;
	const uint8_t *texels;
	int width, height;
} PoolQuad;
static void checkPlayerPool(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                            GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the pool fixture uses the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 0};
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	const uint8_t skin[16] = {255, 0, 0, 255, 0, 255, 0, 255, 188, 188, 188, 255, 255, 255, 255, 0},
	              magenta[4] = {255, 0, 255, 255}, white[4] = {255, 255, 255, 255};
	const PoolQuad quads[2] = {{12, 13, 19, 9, 11.5f, skin, 2, 2}, {2, 13, 15.5f, 9, 11.5f, magenta, 1, 1}};
	simd_float3 toGrid = {-p.grid.x, -p.grid.y, -p.grid.z};
	PlayerVertex v[8];
	for (int q = 0; q < 2; q++) {
		const PoolQuad *k = &quads[q];
		playerQuad(v + 4 * q, (simd_float3){k->x0, k->y0, k->z} - toGrid, (simd_float3){k->x1, k->y0, k->z} - toGrid,
		           (simd_float3){k->x1, k->y1, k->z} - toGrid, (simd_float3){k->x0, k->y1, k->z} - toGrid, white);
	}
	id<MTLTexture> a = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 2, 2, skin),
	               b = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, magenta);
	GiPlayerDrawInput draws[2] = {{(uint64_t)(uintptr_t)a, 0, 1, .1f, 0}, {(uint64_t)(uintptr_t)b, 1, 1, .1f, 0}};
	struct {
		const char *label;
		int wall;
		float sun, sky;
		int minNear, minFar;
	} cases[] = {{"no wall, sky light", 0, 0, .4f, 40, 10}, {"sunlit wall behind", 2, 3, .4f, 40, 0}};
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 0, 0);
	_Float16 base[4] = {.5, .5, .5, 1};
	for (int c = 0; c < 2; c++) {
		wrScene(cells, n, cases[c].wall);
		publish(g, cells, gp);
		simd_float4x4 view = wrPitch(16), viewProj = simd_mul(proj, view);
		p.view = view;
		p.invViewProj = simd_inverse(viewProj);
		p.prevViewProj = viewProj;
		p.sun = (simd_float4){cases[c].sun, cases[c].sun * .9f, cases[c].sun * .8f, 0};
		p.sky = (simd_float4){cases[c].sky * .5f, cases[c].sky * .7f, cases[c].sky, 0};
		float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
		wrUpload(enc, depth, opaque);
		wrUpload(enc, s->rasterDepth, opaque);
		float *mirror[2];
		uint64_t composed[2];
		for (int with = 0; with < 2; with++) {
			fill(enc, scene, base, 8);
			if (with) check(mc_gipixel_player_set(s, v, 2, draws, 2, 0) == 1, "player quads kept for the mirror");
			p.control.z = 100 + c;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with the traced water mirror");
			finish(enc);
			check(s->playerQuads == (with ? 2u : 0u) && s->playerDraws == (with ? 2u : 0u), "the player structure is built for the mirror");
			check(s->playerFrame.structure == nil, "and released at the end of the resolve");
			check(mc_gipixel_water_reflection() != nil, "the mirror exists");
			mirror[with] = pixels(enc, mc_gipixel_water_reflection());
			float *image = pixels(enc, scene);
			composed[with] = wrHash(image, (size_t)w * h * 4);
			free(image);
		}
		GiPixelParams packed = p;
		packed.screen.z = s->w;
		packed.screen.w = s->h;
		int seen[2] = {0}, colours[3] = {0}, wrong = 0, otherSame = 0, other = 0, holes = 0, masked = 0;
		float eye[3];
		wrEye(&packed, eye);
		for (int ty = 0; ty < s->h; ty++)
			for (int tx = 0; tx < s->w; tx++) {
				WaterRef r = wrReference(cells, n, &packed, opaque, tx, ty);
				const float *with = mirror[1] + 4 * (ty * s->w + tx), *without = mirror[0] + 4 * (ty * s->w + tx);
				if (r.kind < 0) continue;
				// The mirrored ray, as wrReference builds it.
				float px = (tx + .5f) * packed.screen.x / packed.screen.z, py = (ty + .5f) * packed.screen.y / packed.screen.w;
				float q[3];
				wrUnproject(&packed, px, py, .5f, q);
				double dir[3], len = 0;
				for (int k = 0; k < 3; k++) {
					dir[k] = q[k] - eye[k];
					len += dir[k] * dir[k];
				}
				for (int k = 0; k < 3; k++) dir[k] /= sqrt(len);
				int best = -1, texel = -1;
				bool edge = false;
				double rgb[3] = {0};
				if (r.kind > 0) {
					double local[3] = {eye[0] - packed.grid.x, eye[1] - packed.grid.y, eye[2] - packed.grid.z};
					double ts = (8.875 - local[1]) / dir[1];
					double o[3] = {local[0] + dir[0] * ts, 8.875 + .003, local[2] + dir[2] * ts}, d[3] = {dir[0], -dir[1], dir[2]};
					double nearest = INFINITY;
					if (r.kind == 1)
						nearest = sqrt((r.hit[0] - o[0]) * (r.hit[0] - o[0]) + (r.hit[1] - o[1]) * (r.hit[1] - o[1]) +
						               (r.hit[2] - o[2]) * (r.hit[2] - o[2]));
					for (int k = 0; k < 2 && !edge; k++) {
						const PoolQuad *quad = &quads[k];
						double t = (quad->z - o[2]) / d[2];
						if (!(t > .001 && t < nearest)) continue;
						double x = o[0] + d[0] * t, y = o[1] + d[1] * t;
						double margin = fmin(fmin(x - quad->x0, quad->x1 - x), fmin(y - quad->y0, quad->y1 - y));
						if (margin < -.02) continue;
						if (margin < .02 || fabs(t - nearest) < .02) {
							edge = true;
							break;
						}
						double u = (x - quad->x0) / (quad->x1 - quad->x0) * quad->width,
						       vv = (1 - (y - quad->y0) / (quad->y1 - quad->y0)) * quad->height;
						if ((quad->width > 1 && fabs(u - 1) * (quad->x1 - quad->x0) / 2 < .02) ||
						    (quad->height > 1 && fabs(vv - 1) * (quad->y1 - quad->y0) / 2 < .02)) {
							edge = true;
							break;
						}
						int ti = (int)vv * quad->width + (int)u;
						const uint8_t *c8 = quad->texels + 4 * ti;
						if (c8[3] == 0) {
							holes++;
							continue;
						}
						best = k;
						texel = k == 0 ? ti : 3;
						nearest = t;
						// The faces look along +z, toward the mirrored rays' origins, and nothing blocks the sun above them.
						double cosine = fmax(0, p.lightDir.z);
						for (int ch = 0; ch < 3; ch++) rgb[ch] = playerSrgb(c8[ch] / 255.f) * (p.sun[ch] * cosine + p.sky[ch] * .5);
					}
				}
				if (edge) {
					masked++;
					continue;
				}
				if (best < 0) {
					other++;
					otherSame += !memcmp(with, without, 16);
					continue;
				}
				seen[best]++;
				if (texel < 3) colours[texel]++;
				bool ok = fabsf(with[3] - r.height) < 1e-3f;
				for (int ch = 0; ch < 3; ch++) ok = ok && fabs(with[ch] - rgb[ch]) <= 2e-3 * rgb[ch] + 1e-4;
				if (!ok && wrong++ < 5)
					printf("PLAYER_POOL %s texel %d,%d quad %d: got (%.4f %.4f %.4f h %.3f) want (%.4f %.4f %.4f h %.3f)\n",
					       cases[c].label, tx, ty, best, with[0], with[1], with[2], with[3], rgb[0], rgb[1], rgb[2], r.height);
			}
		printf("PLAYER_POOL %s: near quad %d texels (red %d, green %d, grey %d), far quad %d, %d wrong; other texels %d, "
		       "%d unchanged; %d hole crossings, %d at edges left out; composed frame %s\n", cases[c].label, seen[0],
		       colours[0], colours[1], colours[2], seen[1], wrong, other, otherSame, holes, masked,
		       composed[0] == composed[1] ? "unchanged" : "CHANGED");
		check(wrong == 0, "the player's quads show in the mirror at their place, colour and light");
		check(seen[0] >= cases[c].minNear && colours[0] > 4 && colours[1] > 4 && colours[2] > 4, "every texel of the near quad shows");
		check(cases[c].minFar ? seen[1] >= cases[c].minFar : seen[1] == 0, "the far quad shows only where nothing nearer is");
		check(otherSame == other, "texels whose mirrored ray misses the player are unchanged");
		check(composed[0] == composed[1], "the player's model leaves the composed frame unchanged");
		free(mirror[0]);
		free(mirror[1]);
		free(opaque);
	}
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_reflections(s, 0);
	[a release];
	[b release];
	printf("PASS the player's model in the traced water mirror\n");
}

// GI_PLAYER_COST_MOVE=1: the cost modes' figure moves every frame (alternating between two poses a hundredth of a block
// apart), so its structure is built every frame; unset, it holds still and an unchanged model reuses its structure.
static const PlayerVertex *playerCostPose(const PlayerVertex *still, PlayerVertex *moved, int quads, uint32_t frame) {
	static int move = -1;
	if (move < 0) move = getenv("GI_PLAYER_COST_MOVE") && atoi(getenv("GI_PLAYER_COST_MOVE")) != 0;
	if (!move || !(frame & 1)) return still;
	for (int i = 0; i < quads * 4; i++) {
		moved[i] = still[i];
		moved[i].p[0] += .01f;
	}
	return moved;
}
// GI_PLAYER_POOL_COST: what the player's model adds to a frame with the traced water mirror on, in ABBA blocks over the
// sunlit pool of GI_WATER_REFLECT_COST: the mirror stage, the model-structure builds (the "refit" readout, which also
// holds entity and plant work; none here), and the whole GI resolve. The model is a figure of 384 quads (a 0.6 x 1.8 x 0.3
// box, each face 8 x 8) standing under the eye, a player-sized load. GI_PLAYER_POOL_PITCH changes the view (degrees down,
// 16). Take the GPU timing lock first.
static void checkPlayerPoolCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings.y = 0;
	p.control = (simd_uint4){1, 2, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	float pitch = getenv("GI_PLAYER_POOL_PITCH") ? (float)atof(getenv("GI_PLAYER_POOL_PITCH")) : 16;
	wrScene(cells, n, 2);
	publish(g, cells, gp);
	simd_float4x4 view = wrPitch(pitch), viewProj = simd_mul(proj, view);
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
	// The figure: each face of the box split 8 x 8, camera-relative, the eye .18 below its top.
	enum { SPLIT = 8, QUADS = 6 * SPLIT * SPLIT };
	PlayerVertex *v = calloc(QUADS * 4, sizeof(*v)), *pose = calloc(QUADS * 4, sizeof(*pose));
	const uint8_t white[4] = {255, 255, 255, 255}, skin[4] = {200, 150, 120, 255};
	simd_float3 low = {-.3f, -1.62f, -.15f}, high = {.3f, .18f, .15f};
	int q = 0;
	for (int axis = 0; axis < 3; axis++)
		for (int sideOf = 0; sideOf < 2; sideOf++) {
			int a1 = (axis + 1) % 3, a2 = (axis + 2) % 3;
			for (int i = 0; i < SPLIT; i++)
				for (int j = 0; j < SPLIT; j++) {
					simd_float3 c[4];
					for (int k = 0; k < 4; k++) {
						float u = (i + (k == 1 || k == 2)) / (float)SPLIT, t = (j + (k >= 2)) / (float)SPLIT;
						c[k][axis] = sideOf ? high[axis] : low[axis];
						c[k][a1] = low[a1] + u * (high[a1] - low[a1]);
						c[k][a2] = low[a2] + t * (high[a2] - low[a2]);
					}
					playerQuad(v + 4 * q++, c[0], c[1], c[2], c[3], white);
				}
		}
	id<MTLTexture> t = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, skin);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)t, 0, QUADS, .1f, 0};
	mc_gipixel_reflections(s, 1);
	mc_gi_timing_enable(1);
	for (int with = 0; with < 2; with++)
		for (int i = 0; i < 8; i++) {
			if (with) mc_gipixel_player_set(s, playerCostPose(v, pose, QUADS, p.control.z + 1), QUADS, &draw, 1, 0);
			p.control.z++;
			p.control.w = i == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "warm-up resolve");
			finish(enc);
		}
	usleep(30000);
	const int blocks = 8, frames = 24;
	float *stage[2][3];
	int count[2] = {0};
	for (int k = 0; k < 2; k++)
		for (int m = 0; m < 3; m++) stage[k][m] = calloc(blocks * frames, sizeof(float));
	for (int b = 0; b < blocks; b++) {
		int with = b % 4 == 1 || b % 4 == 2; // A B B A
		for (int i = 0; i < frames; i++) {
			if (with) check(mc_gipixel_player_set(s, playerCostPose(v, pose, QUADS, p.control.z + 1), QUADS, &draw, 1, 0) == 1, "figure kept");
			p.control.z++;
			p.control.w = 0;
			mc_gi_timing_enable(0);
			mc_gi_timing_enable(1);
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "timed resolve");
			finish(enc);
			check(s->playerQuads == (with ? (uint32_t)QUADS : 0u), "the figure is built only in its frames");
			float values[GI_TIMING_VALUES];
			check(readTimes(values) > 0, "a timed frame reports its stage times");
			if (i < 4) continue;
			stage[with][0][count[with]] = values[GI_TIMING_REFLECT];
			stage[with][1][count[with]] = values[GI_TIMING_REFIT];
			stage[with][2][count[with]++] = values[GI_TIMING_TOTAL];
		}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_reflections(s, 0);
	const char *names[3] = {"mirror stage", "model builds", "GI total"};
	printf("PLAYER_POOL_COST grid %dx%d, pitch %.0f, figure of %d quads, %d frames per state in ABBA blocks\n", s->w, s->h, pitch,
	       QUADS, count[1]);
	for (int m = 0; m < 3; m++) {
		float without[3], with[3];
		wrQuartiles(stage[0][m], count[0], without);
		wrQuartiles(stage[1][m], count[1], with);
		printf("PLAYER_POOL_COST %s without %.3f (%.3f-%.3f), with %.3f (%.3f-%.3f) ms\n", names[m], without[1], without[0],
		       without[2], with[1], with[0], with[2]);
	}
	for (int k = 0; k < 2; k++)
		for (int m = 0; m < 3; m++) free(stage[k][m]);
	[t release];
	free(v);
	free(pose);
}

// GI_PLAYER_FIGURE_ONLY: a full-height figure in the traced water mirror, placed as the game places the player. A box
// 0.6 wide, 1.8 high and 0.3 deep stands either on a bank at the water's edge (feet at y=9, its front 0.1 from the
// water) or in the pool (feet on the riverbed at y=8, the surface at 8.875 crossing its legs). Its sides carry a texture
// of 18 colour bands, one per 0.1 block of height from the head (band 0, also the top face) down to the feet (band 17,
// also the bottom face), so a texel's colour says which height of the figure the mirrored ray met. The vertices are
// camera-relative, the feet 1.62 below the eye in first person, as ShadePlayerGeometry submits them.
// Cameras: third person 9 blocks back at three pitches and one low grazing view, and first person (the eye in the head)
// looking down at 60, 75 and 89 degrees. Every trace texel is compared with a CPU reference (the nearest of the six faces
// against the terrain, the band's colour lit by sun and sky as the kernel lights it); none may be wrong, every other texel
// must equal the mirror without the figure, and in the third-person views both the head band and the lowest band above
// the water (or the bank) must show. Prints, per view, the bands seen and Schlick's Fresnel of water at the figure's
// texels (mean, at the head and at the feet): the share of the reflection the water shader mixes in.
typedef struct {
	int axis, high; // the face's normal axis and side
	double plane, lo[3], hi[3];
} FigureFace;
static double figureFresnel(double cosine) {
	double m = 1 - fmin(fmax(cosine, 0), 1);
	return .0204 + .9796 * m * m * m * m * m;
}
static void checkPlayerFigure(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                              GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the pool fixture uses the 32-block scene");
	simd_float4x4 proj = p.projection;
	enum { BANDS = 18 };
	uint8_t bands[BANDS * 4];
	for (int b = 0; b < BANDS; b++) {
		bands[4 * b] = (uint8_t)(b * 14);
		bands[4 * b + 1] = (uint8_t)(255 - b * 14);
		bands[4 * b + 2] = (b & 1) ? 255 : 40;
		bands[4 * b + 3] = 255;
	}
	id<MTLTexture> texture = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, BANDS, bands);
	const uint8_t white[4] = {255, 255, 255, 255};
	struct {
		const char *label;
		int bank; // 1: the figure stands on a bank at the water's edge
		double eye[3];
		float pitch;
		int third;
		float fov; // vertical field of view in degrees (0: the fixture's narrow one)
		double hover; // > 0: the figure's feet this far above the water (held in the air, as an unattended run holds it)
	} views[] = {
	    {"in the water, third person, 10 degrees down", 0, {16, 12, 24}, 10, 1},
	    {"in the water, third person, 20 degrees down", 0, {16, 12, 24}, 20, 1},
	    {"in the water, third person, 30 degrees down", 0, {16, 12, 24}, 30, 1},
	    {"in the water, third person, low and grazing", 0, {16, 9.6, 24}, 2, 1},
	    {"at the edge, third person, 10 degrees down", 1, {16, 12, 24}, 10, 1},
	    {"at the edge, third person, 20 degrees down", 1, {16, 12, 24}, 20, 1},
	    {"at the edge, third person, low and grazing", 1, {16, 10.2, 24}, 3, 1},
	    {"in the water, first person, 60 degrees down", 0, {16, 9.62, 15}, 60, 0},
	    {"in the water, first person, 75 degrees down", 0, {16, 9.62, 15}, 75, 0},
	    {"in the water, first person, 89 degrees down", 0, {16, 9.62, 15}, 89, 0},
	    {"at the edge, first person, 75 degrees down", 1, {16, 10.62, 15.75}, 75, 0},
	    // The game's third-person camera: 4 blocks behind the eye (1.62 above the feet) along the view, at the game's
	    // 70 degree field of view, the figure standing in the water and at the edge.
	    {"in the water, game third person, 10 degrees down", 0, {16, 9.62 + 4 * .1736, 15 + 4 * .9848}, 10, 1, 70},
	    {"in the water, game third person, 30 degrees down", 0, {16, 9.62 + 4 * .5, 15 + 4 * .866}, 30, 1, 70},
	    {"at the edge, game third person, 30 degrees down", 1, {16, 10.62 + 4 * .5, 15.75 + 4 * .866}, 30, 1, 70},
	    // Feet 1.125 above the water: the mirror image hangs 2.25 below the feet, at 10 and 30 degrees down mostly below the
	    // screen's lower edge (printed); at 50 degrees it is on screen.
	    {"held above the water, game third person, 10 degrees down", 0, {16, 10 + 1.62 + 4 * .1736, 15 + 4 * .9848}, 10, 0, 70, 1.125},
	    {"held above the water, game third person, 30 degrees down", 0, {16, 10 + 1.62 + 4 * .5, 15 + 4 * .866}, 30, 0, 70, 1.125},
	    {"held above the water, game third person, 50 degrees down", 0, {16, 10 + 1.62 + 4 * .766, 15 + 4 * .6428}, 50, 1, 70, 1.125},
	};
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 0, 0);
	p.settings = (simd_float4){1, 0, 0, 0};
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	_Float16 base[4] = {.5, .5, .5, 1};
	int failures = 0, seenBy[2][BANDS] = {{0}};
	for (int vi = 0; vi < (int)(sizeof(views) / sizeof(views[0])); vi++) {
		int bank = views[vi].bank;
		wrScene(cells, n, 0);
		if (bank)
			for (int z = 13; z < 16; z++)
				for (int x = 0; x < n; x++) {
					GiCell *c = cells + giIndex(x, 8, z, n);
					memset(c, 0, sizeof(*c));
					c->sky[0] = 1;
					c->albedo[0] = .3f, c->albedo[1] = .25f, c->albedo[2] = .2f, c->albedo[3] = 1;
				}
		publish(g, cells, gp);
		double feet = views[vi].hover > 0 ? 8.875 + views[vi].hover : bank ? 9 : 8, top = feet + 1.8, z0 = bank ? 15.6 : 14.85, z1 = z0 + .3, x0 = 15.7, x1 = 16.3;
		double lo[3] = {x0, feet, z0}, hi[3] = {x1, top, z1};
		// The eye in the grid; the figure's vertices relative to it (the game's camera-relative positions).
		simd_float3 eye = {(float)views[vi].eye[0], (float)views[vi].eye[1], (float)views[vi].eye[2]};
		p.grid = (simd_float4){-eye.x, -eye.y, -eye.z, n};
		PlayerVertex v[24];
		int q = 0;
		FigureFace faces[6];
		for (int axis = 0; axis < 3; axis++)
			for (int high = 0; high < 2; high++) {
				int a1 = axis == 1 ? 0 : (axis == 0 ? 2 : 0), a2 = 1; // sides: across and up
				if (axis == 1) a2 = 2;
				simd_float3 c[4];
				for (int k = 0; k < 4; k++) {
					simd_float3 corner;
					corner[axis] = (float)(high ? hi[axis] : lo[axis]);
					corner[a1] = (float)((k == 1 || k == 2) ? hi[a1] : lo[a1]);
					corner[a2] = (float)(k >= 2 ? hi[a2] : lo[a2]);
					c[k] = corner - eye;
				}
				playerQuad(v + 4 * q, c[0], c[1], c[2], c[3], white);
				if (axis == 1) // top and bottom faces: one band each
					for (int k = 0; k < 4; k++) v[4 * q + k].uv[1] = high ? .5f / BANDS : (BANDS - .5f) / BANDS;
				faces[q] = (FigureFace){axis, high, high ? hi[axis] : lo[axis], {lo[0], lo[1], lo[2]}, {hi[0], hi[1], hi[2]}};
				q++;
			}
		GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)texture, 0, 6, .1f, 0};
		simd_float4x4 lens = proj;
		if (views[vi].fov > 0) {
			float f = 1 / tanf(views[vi].fov * (float)M_PI / 360);
			lens.columns[0].x = f * h / w;
			lens.columns[1].y = f;
		}
		simd_float4x4 view = wrPitch(views[vi].pitch), viewProj = simd_mul(lens, view);
		p.projection = lens;
		p.view = view;
		p.invViewProj = simd_inverse(viewProj);
		p.prevViewProj = viewProj;
		float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
		wrUpload(enc, depth, opaque);
		wrUpload(enc, s->rasterDepth, opaque);
		float *mirror[2];
		for (int with = 0; with < 2; with++) {
			fill(enc, scene, base, 8);
			if (with) check(mc_gipixel_player_set(s, v, 6, &draw, 1, 0) == 1, "figure kept for the mirror");
			p.control.z = 200 + vi;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with the traced water mirror");
			finish(enc);
			mirror[with] = pixels(enc, mc_gipixel_water_reflection());
		}
		GiPixelParams packed = p;
		packed.screen.z = s->w;
		packed.screen.w = s->h;
		float e[3];
		wrEye(&packed, e);
		int seen[BANDS] = {0}, hits = 0, wrong = 0, other = 0, otherSame = 0, masked = 0, rowLo = s->h, rowHi = -1;
		double fresnel = 0, fresnelBand[BANDS] = {0};
		for (int ty = 0; ty < s->h; ty++)
			for (int tx = 0; tx < s->w; tx++) {
				WaterRef r = wrReference(cells, n, &packed, opaque, tx, ty);
				const float *with = mirror[1] + 4 * (ty * s->w + tx), *without = mirror[0] + 4 * (ty * s->w + tx);
				if (r.kind <= 0) continue;
				float px = (tx + .5f) * packed.screen.x / packed.screen.z, py = (ty + .5f) * packed.screen.y / packed.screen.w;
				float qv[3];
				wrUnproject(&packed, px, py, .5f, qv);
				double dir[3], len = 0;
				for (int k = 0; k < 3; k++) {
					dir[k] = qv[k] - e[k];
					len += dir[k] * dir[k];
				}
				for (int k = 0; k < 3; k++) dir[k] /= sqrt(len);
				double local[3] = {e[0] - packed.grid.x, e[1] - packed.grid.y, e[2] - packed.grid.z};
				double ts = (8.875 - local[1]) / dir[1];
				double o[3] = {local[0] + dir[0] * ts, 8.875 + .003, local[2] + dir[2] * ts}, d[3] = {dir[0], -dir[1], dir[2]};
				double nearest = INFINITY;
				if (r.kind == 1)
					nearest = sqrt((r.hit[0] - o[0]) * (r.hit[0] - o[0]) + (r.hit[1] - o[1]) * (r.hit[1] - o[1]) +
					               (r.hit[2] - o[2]) * (r.hit[2] - o[2]));
				int best = -1, band = -1;
				bool edge = false;
				double point[3];
				for (int f = 0; f < 6; f++) {
					const FigureFace *face = &faces[f];
					if (fabs(d[face->axis]) < 1e-9) continue;
					double t = (face->plane - o[face->axis]) / d[face->axis];
					if (!(t > .001 && t < nearest + .02)) continue;
					double margin = INFINITY, at[3];
					for (int k = 0; k < 3; k++) {
						at[k] = o[k] + d[k] * t;
						if (k != face->axis) margin = fmin(margin, fmin(at[k] - face->lo[k], face->hi[k] - at[k]));
					}
					if (margin < -.02) continue;
					if (margin < .02 || fabs(t - nearest) < .02) {
						edge = true;
						break;
					}
					int b = face->axis == 1 ? (face->high ? 0 : BANDS - 1) : (int)floor((top - at[1]) / .1);
					if (face->axis != 1) {
						double within = (top - at[1]) / .1 - b;
						if (fmin(within, 1 - within) * .1 < .02) {
							edge = true;
							break;
						}
					}
					best = f;
					band = b;
					nearest = t;
					memcpy(point, at, sizeof(point));
				}
				if (edge) {
					masked++;
					continue;
				}
				if (best < 0) {
					other++;
					otherSame += !memcmp(with, without, 16);
					continue;
				}
				double normal[3] = {0, 0, 0};
				normal[faces[best].axis] = d[faces[best].axis] > 0 ? -1 : 1;
				double l[3] = {p.lightDir.x, p.lightDir.y, p.lightDir.z};
				double cosine = fmax(0, normal[0] * l[0] + normal[1] * l[1] + normal[2] * l[2]), from[3];
				for (int k = 0; k < 3; k++) from[k] = point[k] + .003 * normal[k];
				bool lit = cosine > 0 && !wrShadowed(cells, n, from, l);
				double rgb[3];
				for (int ch = 0; ch < 3; ch++)
					rgb[ch] = playerSrgb(bands[4 * band + ch] / 255.f) * ((lit ? p.sun[ch] * cosine : 0) + p.sky[ch] * (.5 + .5 * normal[1]));
				bool ok = fabsf(with[3] - r.height) <= fmaxf(1e-3f, fabsf(r.height) * 1e-3f); // (the height is stored in half precision)
				for (int ch = 0; ch < 3; ch++) ok = ok && fabs(with[ch] - rgb[ch]) <= 2e-3 * rgb[ch] + 1e-4;
				if (!ok && wrong++ < 3)
					printf("PLAYER_FIGURE %s texel %d,%d band %d: got (%.4f %.4f %.4f) want (%.4f %.4f %.4f)\n", views[vi].label, tx,
					       ty, band, with[0], with[1], with[2], rgb[0], rgb[1], rgb[2]);
				double F = figureFresnel(-dir[1]);
				rowLo = ty < rowLo ? ty : rowLo;
				rowHi = ty > rowHi ? ty : rowHi;
				hits++;
				seen[band]++;
				fresnel += F;
				fresnelBand[band] += F;
			}
		// The lowest band the mirror can show: above the bank's top, or the last with at least .05 of it above the water.
		int lowest = bank || views[vi].hover > 0 ? BANDS - 1 : (int)floor((top - 8.875 - .05) / .1);
		if (views[vi].hover > 0)
			printf("PLAYER_FIGURE %s: the image spans %.2f..%.2f of the screen height up from its lower edge\n", views[vi].label,
			       hits ? (rowLo + .5) / s->h : 0, hits ? (rowHi + .5) / s->h : 0);
		if (views[vi].third && views[vi].hover <= 0)
			for (int b = 0; b < BANDS; b++) seenBy[bank][b] += seen[b];
		char list[3 * BANDS + 1] = "";
		int firstBand = -1, lastBand = -1;
		for (int b = 0; b < BANDS; b++)
			if (seen[b]) {
				if (firstBand < 0) firstBand = b;
				lastBand = b;
				snprintf(list + strlen(list), sizeof(list) - strlen(list), "%d ", b);
			}
		printf("PLAYER_FIGURE %s: %d figure texels, %d wrong, %d other unchanged of %d, %d at edges; bands %s(head 0 .. "
		       "lowest above the surface %d); Fresnel at the figure mean %.3f, head %.3f, feet %.3f\n", views[vi].label, hits, wrong,
		       otherSame, other, masked, hits ? list : "none ", lowest, hits ? fresnel / hits : 0,
		       firstBand >= 0 ? fresnelBand[firstBand] / seen[firstBand] : 0, lastBand >= 0 ? fresnelBand[lastBand] / seen[lastBand] : 0);
		fflush(stdout);
		bool good = wrong == 0 && otherSame == other && (!views[vi].third || hits > 0);
		if (!good) failures++;
		check(wrong == 0, "the figure shows in the mirror at its place, height, colour and light");
		check(otherSame == other, "texels whose mirrored ray misses the figure are unchanged");
		if (views[vi].third) check(hits > 0 && lastBand <= lowest, "every third-person view shows the figure, nothing below the surface");
		free(mirror[0]);
		free(mirror[1]);
		free(opaque);
	}
	// Over the third-person views of each placement, the head band and the lowest band above the water or bank both show.
	for (int bank = 0; bank < 2; bank++) {
		int lowest = bank ? BANDS - 1 : (int)floor((1.8 - .875 - .05) / .1);
		printf("PLAYER_FIGURE %s, third person: head band %d texels, lowest band %d: %d texels\n", bank ? "at the edge" : "in the water",
		       seenBy[bank][0], lowest, seenBy[bank][lowest]);
		if (!seenBy[bank][0] || !seenBy[bank][lowest]) failures++;
		check(seenBy[bank][0] > 0 && seenBy[bank][lowest] > 0, "head and feet both show where they stand");
	}
	p.projection = proj;
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_reflections(s, 0);
	[texture release];
	if (!failures) printf("PASS a full-height figure in the traced water mirror, third and first person\n");
}

// GI_PLAYER_LOOK_ONLY: the two player looks of mc_gipixel_player_look, on waterreflect.h's pool at night (no sun, no
// sky) with one lamp block beside the water and the near quad of checkPlayerPool standing in it. Without block light
// (the flags clear) the quad's hits are black; with it (bit 1) the side the lamp sees is lit, and the frame repeats bit
// for bit (the samples are seeded by triangle); the placement check (bit 0) draws every hit exactly 2 / (.0204 x
// exposure) magenta. Texels that miss the quad stay as without the model in every look.
static void checkPlayerLook(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                            GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 1}; // raw; block lights on
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = p.sky = (simd_float4){0, 0, 0, 0};
	wrScene(cells, n, 0);
	GiCell *lamp = cells + giIndex(16, 10, 16, n); // in front of the quad, above the water
	memset(lamp, 0, sizeof(*lamp));
	lamp->sky[0] = 1;
	lamp->albedo[0] = lamp->albedo[1] = lamp->albedo[2] = .5f;
	lamp->albedo[3] = 1;
	lamp->emission[0] = 6, lamp->emission[1] = 4.5f, lamp->emission[2] = 3;
	publish(g, cells, gp);
	const uint8_t white[4] = {255, 255, 255, 255}, grey[4] = {188, 188, 188, 255};
	simd_float3 toGrid = {16, 12, 24};
	PlayerVertex v[4];
	playerQuad(v, (simd_float3){13, 9, 12} - toGrid, (simd_float3){19, 9, 12} - toGrid, (simd_float3){19, 11.5f, 12} - toGrid,
	           (simd_float3){13, 11.5f, 12} - toGrid, white);
	id<MTLTexture> t = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, grey);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)t, 0, 1, .1f, 0};
	simd_float4x4 view = wrPitch(16), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 0, 0);
	_Float16 base[4] = {.5, .5, .5, 1};
	// Runs: no model, model plain, model with block light (twice), model as the placement check.
	const int looks[5] = {-1, 0, 2, 2, 1};
	float *mirror[5];
	for (int r = 0; r < 5; r++) {
		fill(enc, scene, base, 8);
		if (looks[r] >= 0) check(mc_gipixel_player_set(s, v, 1, &draw, 1, 0) == 1, "quad kept");
		mc_gipixel_player_look(s, looks[r] < 0 ? 0 : looks[r]);
		p.control.z = 300;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with a player look");
		finish(enc);
		mirror[r] = pixels(enc, mc_gipixel_water_reflection());
	}
	mc_gipixel_player_look(s, 0);
	int quad = 0, black = 0, lit = 0, repeat = 0, magenta = 0, unchanged = 0, others = 0;
	float pink = 2 / .0204f / ((float *)testGpu.contents)[44]; // (strength 0)
	for (int i = 0; i < s->w * s->h; i++) {
		const float *none = mirror[0] + 4 * i, *plain = mirror[1] + 4 * i, *light = mirror[2] + 4 * i, *again = mirror[3] + 4 * i,
		            *debug = mirror[4] + 4 * i;
		bool onQuad = fabsf(debug[0] - pink) < .25f && debug[1] == 0 && fabsf(debug[2] - pink) < .25f;
		if (!onQuad) {
			others++;
			unchanged += !memcmp(none, plain, 16) && !memcmp(none, light, 16) && !memcmp(none, debug, 16);
			continue;
		}
		quad++;
		black += plain[0] == 0 && plain[1] == 0 && plain[2] == 0;
		lit += light[0] > 1e-3f && light[1] > 1e-3f && light[2] > 1e-3f;
		repeat += !memcmp(light, again, 16);
		magenta++;
	}
	printf("PLAYER_LOOK quad texels %d: black without block light %d, lit with it %d, repeated %d, magenta %d; other texels "
	       "%d, unchanged in every look %d\n", quad, black, lit, repeat, magenta, others, unchanged);
	fflush(stdout);
	check(quad > 1000, "the placement check marks the quad's texels");
	check(black == quad, "without block light the quad is black at night");
	check(lit > quad / 2, "block light reaches the quad's side that faces the lamp");
	check(repeat == quad, "block light on the model repeats frame to frame");
	check(unchanged == others, "the looks change only the model's texels");
	for (int r = 0; r < 5; r++) free(mirror[r]);
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_reflections(s, 0);
	[t release];
	printf("PASS the player looks: block light and the placement check\n");
}
#ifndef GI_GLASS_BASE
// GI_PLAYER_GLASS_ONLY: the player's model in the traced glass mirror (gi_glass_reflect binds the same structure as the water
// mirror). glassreflect.h's box with its clear glass wall in front of the eye, seen head on, and a head-sized box (0.8
// blocks) around the eye as the model, drawn with the placement check (mc_gipixel_player_look bit 0): the glass texels whose
// mirrored ray comes back to the eye must show exactly the placement colour, the centre texel among them, and every other
// texel of the glass mirror must equal the mirror without the model, bit for bit. Without the reflections switch the model
// changes no frame.
static void checkPlayerGlass(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the glass fixture uses the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 0};
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = p.sky = (simd_float4){0};
	_Float16 none[4] = {0, 0, 0, 1};
	fill(enc, s->replaced, none, 8);
	glIds();
	glWall = 14;
	glScene(cells, n, GL_CLEAR_BLOCK, 1);
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(0));
	float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	const uint8_t white[4] = {255, 255, 255, 255}, grey[4] = {188, 188, 188, 255};
	PlayerVertex v[24];
	playerBox(v, .4f, white);
	id<MTLTexture> t = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, grey);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)t, 0, 6, .1f, 0};
	mc_gipixel_reflections(s, 1);
	mc_gipixel_glass_reflections(s, 1);
	mc_gipixel_reflection_light(s, 0, 0);
	mc_gipixel_player_look(s, 1);
	float *mirror[2];
	for (int r = 0; r < 2; r++) {
		if (r) check(mc_gipixel_player_set(s, v, 6, &draw, 1, 0) == 1, "box kept");
		p.control.z = 400;
		glFrame(s, g, enc, scene, depth, &p, NULL);
		id<MTLTexture> m = mc_gipixel_glass_reflection();
		check(m != nil && (int)m.width == s->w, "the glass mirror runs");
		mirror[r] = pixels(enc, m);
	}
	// The switch off: the model is consumed and changes no frame.
	mc_gipixel_reflections(s, 0);
	p.control.z = 401;
	float *offA, *offB;
	glFrame(s, g, enc, scene, depth, &p, &offA);
	check(mc_gipixel_player_set(s, v, 6, &draw, 1, 0) == 1, "box kept");
	glFrame(s, g, enc, scene, depth, &p, &offB);
	bool offSame = !memcmp(offA, offB, (size_t)w * h * 16);
	free(offA); free(offB);
	mc_gipixel_player_look(s, 0);
	float pink = 2 / .0204f / ((float *)testGpu.contents)[44]; // (strength 0)
	int body = 0, others = 0, unchanged = 0;
	for (int i = 0; i < s->w * s->h; i++) {
		const float *a = mirror[0] + 4 * i, *b = mirror[1] + 4 * i;
		if (fabsf(b[0] - pink) < .5f && b[1] == 0 && fabsf(b[2] - pink) < .5f) { body++; continue; }
		others++;
		unchanged += !memcmp(a, b, 16);
	}
	const float *c = mirror[1] + 4 * ((s->h / 2) * s->w + s->w / 2);
	bool centre = fabsf(c[0] - pink) < .5f && c[1] == 0 && fabsf(c[2] - pink) < .5f;
	printf("PLAYER_GLASS model texels %d (centre %s), other texels %d, unchanged %d; switch off: frame %s\n", body,
	       centre ? "on the model" : "missed", others, unchanged, offSame ? "unchanged" : "CHANGED");
	fflush(stdout);
	check(body > 4 && centre, "the glass mirror shows the player's model where the mirrored ray returns to the eye");
	check(unchanged == others, "every other glass texel equals the mirror without the model");
	check(offSame, "with the reflections switch off the model changes no frame");
	free(mirror[0]); free(mirror[1]);
	// Lit through the corner cache as terrain is (giReflectPlayerQueue), at the full trace grid and on the half grid
	// (reflections.glassScale 2, whose corner light is dispatched by claimed slots): the walls behind the eye emit and
	// there is no sun or sky, so the model's texels are lit only if their corners were claimed, listed and resolved. The
	// emitting walls are behind the model's face that the mirror sees, so a lamp block stands in front of it, to the side
	// of the eye, with block lights on.
	GiCell *lamp = cells + giIndex(19, 11, 21, n);
	memset(lamp, 0, sizeof(*lamp));
	lamp->sky[0] = 1;
	lamp->albedo[0] = lamp->albedo[1] = lamp->albedo[2] = .5f;
	lamp->albedo[3] = 1;
	lamp->emission[0] = 6, lamp->emission[1] = 4.5f, lamp->emission[2] = 3;
	publish(g, cells, gp);
	opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	p.settings.w = 1;
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, -1, 1);
	for (int scale = 1; scale <= 2; scale++) {
		mc_gipixel_glass_scale(s, scale);
		float *lit[2];
		for (int look = 1; look >= 0; look--) {
			mc_gipixel_player_look(s, look);
			check(mc_gipixel_player_set(s, v, 6, &draw, 1, 0) == 1, "box kept");
			p.control.z = 410 + scale;
			glFrame(s, g, enc, scene, depth, &p, NULL);
			lit[look] = pixels(enc, mc_gipixel_glass_reflection());
		}
		int marked = 0, lighted = 0, finite = 0;
		for (int i = 0; i < s->w * s->h; i++) {
			const float *m = lit[1] + 4 * i, *l = lit[0] + 4 * i;
			if (!(fabsf(m[0] - pink) < .5f && m[1] == 0 && fabsf(m[2] - pink) < .5f)) continue;
			marked++;
			finite += isfinite(l[0]) && isfinite(l[1]) && isfinite(l[2]);
			lighted += l[0] > 1e-4f && l[1] > 1e-4f && l[2] > 1e-4f;
		}
		printf("PLAYER_GLASS lit at glassScale %d: model texels %d, lit by the corner cache %d, finite %d\n", scale, marked, lighted, finite);
		fflush(stdout);
		check(marked > 4 && finite == marked, "the lit model in the glass mirror is finite");
		check(lighted >= marked * 9 / 10, "the model in the glass mirror takes its corners' light at both glass scales");
		free(lit[0]); free(lit[1]);
	}
	mc_gipixel_glass_scale(s, 1);
	mc_gipixel_player_look(s, 0);
	mc_gipixel_reflections(s, 0);
	mc_gipixel_glass_reflections(s, 0);
	mc_gipixel_reflection_light(s, -1, 1);
	[t release];
	printf("PASS the player's model in the traced glass mirror\n");
}

// GI_PLAYER_MATCH_ONLY: the reflected player against a terrain block of the same albedo in the same place, in the glass
// mirror and in the water mirror, at night beside a lamp and by day. Two shapes stand in front of each mirror: a pillar one
// block wide and two (glass) or three (water) high on whole blocks, first as terrain blocks (albedo .5) and then as the
// player's model with a skin of the same colour; and a player-sized figure (0.6 x 1.8 x 0.3) in the middle of the same
// blocks, as the game places the body. The mirrors run with the game's lighting (the corner cache's paths) without
// on-screen reads, which the fixture's flat composed frame cannot give. Each mirror texel whose mirrored ray the CPU sends
// into a face of the shape (away from its edges, with no terrain before it) is counted for that face; per face seen by 20
// texels or more, the model's mean must be within 10% of the terrain pillar's on the same face. Glass runs at both glass
// scales. Prints the placement check's value beside it (the magenta of mc_gipixel_player_look bit 0).
typedef struct {
	double lo[3], hi[3];
} PlayerBoxShape;
static void playerLightBox(PlayerVertex *v, simd_float3 lo, simd_float3 hi, simd_float3 camera);
// The face of box (axis * 2, plus 1 for a negative normal) that texel (tx, ty)'s view ray, mirrored at the plane
// position[axis] = plane (its normal +axis), enters; -1 when it misses, passes within .03 of an edge, or terrain comes first.
static int playerMirroredFace(const GiCell *cells, int n, const GiPixelParams *p, int tx, int ty, int axis, double plane,
                              PlayerBoxShape box, double point[3]) {
	float px = (tx + .5f) * p->screen.x / p->screen.z, py = (ty + .5f) * p->screen.y / p->screen.w;
	double o[3], d[3];
	glRay(p, px, py, o, d);
	if (d[axis] >= 0) return -1;
	double t = (plane - o[axis]) / d[axis], s[3], m[3];
	for (int k = 0; k < 3; k++) {
		s[k] = o[k] + d[k] * t;
		m[k] = k == axis ? -d[k] : d[k];
	}
	s[axis] = plane + .003;
	double t0 = 0, t1 = 1e9;
	int entry = -1;
	for (int k = 0; k < 3; k++) {
		if (fabs(m[k]) < 1e-12) {
			if (s[k] < box.lo[k] || s[k] > box.hi[k]) return -1;
			continue;
		}
		double a = (box.lo[k] - s[k]) / m[k], b = (box.hi[k] - s[k]) / m[k];
		if (fmin(a, b) > t0) {
			t0 = fmin(a, b);
			entry = k;
		}
		t1 = fmin(t1, fmax(a, b));
	}
	if (entry < 0 || t0 > t1) return -1;
	for (int k = 0; k < 3; k++) {
		point[k] = s[k] + m[k] * t0;
		if (k != entry && (point[k] - box.lo[k] < .03 || box.hi[k] - point[k] < .03)) return -1;
	}
	int cell[3];
	double normal[3], near;
	double wall = wrWalk(cells, n, s, m, 1e9, cell, normal, &near);
	if (wall >= 0 && wall < t0) return -1;
	return entry * 2 + (m[entry] > 0);
}
static void checkPlayerMatch(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the mirror fixtures use the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.control = (simd_uint4){1, 1, 0, 1};
	simd_float3 toGrid = {16, 12, 24};
	const uint8_t half[4] = {188, 188, 188, 255}; // sRGB 188: linear .503
	id<MTLTexture> t = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, half);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)t, 0, 6, .1f, 0};
	_Float16 none[4] = {0, 0, 0, 1};
	fill(enc, s->replaced, none, 8);
	glIds();
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 8, 0);
	int failures = 0;
	for (int water = 0; water < 2; water++)
		for (int night = 1; night >= 0; night--)
			for (int scale = 1; scale <= (water ? 1 : 2); scale++) {
				// The pillar's blocks, the figure in their middle, the lamp, the mirror's plane and the view.
				int bx = water ? 12 : 13, by = water ? 8 : 6, bz = water ? 11 : 17, high = water ? 3 : 2;
				PlayerBoxShape pillar = {{bx, by, bz}, {bx + 1, by + high, bz + 1}};
				PlayerBoxShape figure = {{bx + .2, by, bz + .35}, {bx + .8, by + 1.8, bz + .65}};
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
				// runs: 0 terrain pillar, 1 pillar model, 2 figure model, 3 figure placement check
				float *mirror[4];
				float *opaque0 = NULL;
				for (int run = 0; run < 4; run++) {
					if (water) wrScene(cells, n, 0);
					else {
						glWall = 14;
						glScene(cells, n, GL_CLEAR_BLOCK, 2);
						if (!night) // an open roof and low walls: sun and sky reach the shapes; no lamps under the ceiling
							for (int z = 0; z < n; z++)
								for (int y = 10; y < n; y++)
									for (int x = 0; x < n; x++) {
										GiCell *c = cells + giIndex(x, y, z, n);
										if (c->albedo[3] != 1) continue;
										memset(c, 0, sizeof(*c));
										c->sky[0] = 1;
									}
					}
					if (night) {
						GiCell *l = cells + giIndex(lamp[0], lamp[1], lamp[2], n);
						memset(l, 0, sizeof(*l));
						l->sky[0] = 1;
						l->albedo[0] = l->albedo[1] = l->albedo[2] = .5f;
						l->albedo[3] = 1;
						l->emission[0] = 6, l->emission[1] = 4.5f, l->emission[2] = 3;
					}
					if (run == 0)
						for (int y = by; y < by + high; y++) {
							GiCell *b = cells + giIndex(bx, y, bz, n);
							memset(b, 0, sizeof(*b));
							b->sky[0] = 1;
							b->albedo[0] = b->albedo[1] = b->albedo[2] = .5f;
							b->albedo[3] = 1;
						}
					publish(g, cells, gp);
					float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
					wrUpload(enc, depth, opaque);
					wrUpload(enc, s->rasterDepth, opaque);
					if (run == 0) opaque0 = opaque;
					else free(opaque);
					PlayerVertex v[24];
					PlayerBoxShape shape = run == 1 ? pillar : figure;
					playerLightBox(v, (simd_float3){shape.lo[0], shape.lo[1], shape.lo[2]},
					               (simd_float3){shape.hi[0], shape.hi[1], shape.hi[2]}, toGrid);
					if (run) check(mc_gipixel_player_set(s, v, 6, &draw, 1, 0) == 1, "model kept");
					mc_gipixel_player_look(s, run == 3 ? 1 : 0);
					p.control.z = 420 + 4 * water + 2 * night + scale;
					if (water) {
						_Float16 base[4] = {.5, .5, .5, 1};
						fill(enc, scene, base, 8);
						check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the lit mirror");
						finish(enc);
						mirror[run] = pixels(enc, mc_gipixel_water_reflection());
					} else {
						glFrame(s, g, enc, scene, depth, &p, NULL);
						mirror[run] = pixels(enc, mc_gipixel_glass_reflection());
					}
				}
				mc_gipixel_player_look(s, 0);
				free(opaque0);
				GiPixelParams packed = p;
				packed.screen.z = s->w;
				packed.screen.w = s->h;
				// The CPU's walk needs the cells without the pillar (the model runs' cells).
				// sums: 0 terrain pillar, 1 pillar model, 2 figure model, 3 terrain pillar where the figure's face lies over it
				// (the corner light is bilinear over the face, so the figure is compared with the part of the face it covers)
				double sum[4][6] = {{0}}, pink = 0;
				int count[4][6] = {{0}}, pinkCount = 0;
				for (int ty = 0; ty < s->h; ty++)
					for (int tx = 0; tx < s->w; tx++) {
						int i = ty * s->w + tx;
						double at[3], unused[3];
						int fp = playerMirroredFace(cells, n, &packed, tx, ty, axis, plane, pillar, at);
						int ff = playerMirroredFace(cells, n, &packed, tx, ty, axis, plane, figure, unused);
						bool over = fp >= 0;
						for (int k = 0; k < 3; k++)
							if (k != fp / 2 && (at[k] - figure.lo[k] < .03 || figure.hi[k] - at[k] < .03)) over = false;
						for (int run = 0; run < 4; run++) {
							int f = run == 2 ? ff : fp;
							const float *c = mirror[run == 3 ? 0 : run] + 4 * i;
							bool valid = water ? c[3] < 0 && c[0] >= 0 : c[3] > 0;
							if (f < 0 || !valid || (run == 3 && !over)) continue;
							sum[run][f] += .2126 * c[0] + .7152 * c[1] + .0722 * c[2];
							count[run][f]++;
						}
						const float *m = mirror[3] + 4 * i;
						if (ff >= 0 && (water ? m[3] < 0 : m[3] > 0)) {
							pink += m[0];
							pinkCount++;
						}
					}
				const char *where = water ? "water" : scale == 2 ? "glass, glassScale 2" : "glass";
				// Faces the light reaches: a tenth of the brightest face's terrain mean or more. (A face in the pillar's own
				// shadow differs by the shadow the model does not cast on the floor around it, a few thousandths.)
				double brightest = 0;
				for (int f = 0; f < 6; f++)
					if (count[0][f] >= 20) brightest = fmax(brightest, sum[0][f] / count[0][f]);
				for (int f = 0; f < 6; f++) {
					if (count[0][f] < 20) continue;
					double terrain = sum[0][f] / count[0][f], under = count[3][f] ? sum[3][f] / count[3][f] : 0;
					double model = count[1][f] ? sum[1][f] / count[1][f] : 0, body = count[2][f] ? sum[2][f] / count[2][f] : 0;
					bool lit = terrain >= .1 * brightest;
					printf("PLAYER_MATCH %s, %s, face %s%s%s: terrain pillar %.4f (%d texels), pillar model %.4f (%.3f); under the figure "
					       "terrain %.4f (%d), figure %.4f (%.3f, %d texels)\n",
					       where, night ? "night" : "day", (f & 1) ? "-" : "+", f / 2 == 0 ? "x" : f / 2 == 1 ? "y" : "z",
					       lit ? "" : " (unlit)", terrain, count[0][f], model, terrain > 1e-6 ? model / terrain : 0, under,
					       count[3][f], body, under > 1e-6 ? body / under : 0, count[2][f]);
					fflush(stdout);
					if (!lit) continue;
					bool ok = count[1][f] >= 20 && fabs(model / terrain - 1) < .1;
					// (the figure's thin faces only where they cover enough texels to average: at the half grid their few texels
					// take the bilinear mix of the faces beside them)
					if (count[2][f] >= 100 && count[3][f] >= 100) ok = ok && fabs(body / under - 1) < .1;
					failures += !ok;
					check(ok || getenv("GI_KEEP_GOING"), "the reflected player is as bright as terrain of its albedo in its place");
				}
				printf("PLAYER_MATCH %s, %s: placement check %.2f over %d texels; exposure %.4f\n", where, night ? "night" : "day",
				       pinkCount ? pink / pinkCount : 0, pinkCount, ((float *)testGpu.contents)[44]);
				for (int run = 0; run < 4; run++) free(mirror[run]);
			}
	mc_gipixel_glass_scale(s, 1);
	mc_gipixel_glass_reflections(s, 0);
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_reflections(s, 0);
	mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
	[t release];
	check(!failures, "the reflected player matches terrain in every case");
	if (!failures) printf("PASS the reflected player as bright as terrain of its albedo in its place: glass and water, night and day\n");
}
#endif

// GI_PLAYER_LIGHT_ONLY: the player's model in GI's entity trace (mcopt.shade.ptgi.test.playerInLight, look bit 2:
// giPlayerAddToActors records it into the frame's actors). Raw radiance at the trace grid, averaged over frames.
// (a) Third person at night, a lamp behind the player: the body's shadow on the wall in front. Wall texels whose every
//     segment to five points of the lamp crosses the body lose most of their light; texels none of whose segments come
//     near the body keep theirs.
// (b) The body bounces light: a lamp beside the player lights its side while a baffle hides the lamp from part of the
//     wall, and every block is nearly black (albedo .02) while the skin is white. That part of the wall gains light.
// (c) First person, a held light at the eye inside the head and one inside the arm: the light reaching the wall equals
//     the held-light reference (moving.h) as without the model, though the held item's stick stands between the eye and
//     the middle of the wall beyond the source core, and the head's quads are left out of the trace (17 of the model's
//     24 quads recorded, all 24 under the third-person rule).
// (d) Off (bit 2 clear, the model still set), the frame equals the frame without any model, bit for bit.
// (e) A moving light at the same place that is not the player's own (shape.y 0): the stick shadows the wall behind it
//     (no light there) and the rest of the wall equals the reference.
static void playerLightBox(PlayerVertex *v, simd_float3 lo, simd_float3 hi, simd_float3 camera) {
	const uint8_t white[4] = {255, 255, 255, 255};
	simd_float3 c[8];
	for (int i = 0; i < 8; i++) c[i] = (simd_float3){i & 1 ? hi.x : lo.x, i & 2 ? hi.y : lo.y, i & 4 ? hi.z : lo.z} - camera;
	const int faces[6][4] = {{0, 1, 3, 2}, {4, 6, 7, 5}, {0, 4, 5, 1}, {2, 3, 7, 6}, {0, 2, 6, 4}, {1, 5, 7, 3}};
	for (int f = 0; f < 6; f++) playerQuad(v + 4 * f, c[faces[f][0]], c[faces[f][1]], c[faces[f][2]], c[faces[f][3]], white);
}
static bool playerSegmentHitsBox(const double a[3], const double b[3], simd_float3 lo, simd_float3 hi) {
	double t0 = 0, t1 = 1;
	for (int k = 0; k < 3; k++) {
		double d = b[k] - a[k];
		if (fabs(d) < 1e-12) {
			if (a[k] < lo[k] || a[k] > hi[k]) return false;
			continue;
		}
		double u = (lo[k] - a[k]) / d, w = (hi[k] - a[k]) / d;
		t0 = fmax(t0, fmin(u, w));
		t1 = fmin(t1, fmax(u, w));
	}
	return t0 <= t1;
}
// Mean raw radiance (luminance) over frames of the trace texels each class selects; classes from classify(point, ids).
typedef int (*PlayerTexelClass)(const double point[3], WrPixel id, const void *context);
static void playerLightMeans(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             const float *opaque, const WrPixel *ids, PlayerTexelClass classify, const void *context, int frames,
                             bool withModel, int look, const PlayerVertex *v, int quads, const GiPlayerDrawInput *draws, int drawCount,
                             double means[3], int counts[3]) {
	int w = (int)scene.width, h = (int)scene.height;
	double sums[3] = {0};
	int n[3] = {0};
	for (int f = 0; f < frames; f++) {
		mc_gipixel_actor_begin(s, 1);
		if (withModel) check(mc_gipixel_player_set(s, v, quads, draws, drawCount, 0) == 1, "model kept for the light trace");
		mc_gipixel_player_look(s, look);
		p.control.z = 5000 + f;
		p.control.w = 1;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with the player in the light");
		float *raw = pixels(enc, s->raw);
		for (int ty = 0; ty < s->h; ty++)
			for (int tx = 0; tx < s->w; tx++) {
				int rx = (int)((tx + .5f) * w / s->w), ry = (int)((ty + .5f) * h / s->h);
				float z = opaque[ry * w + rx];
				if (z <= 0) continue;
				float q[3];
				wrUnproject(&p, rx + .5f, ry + .5f, z, q);
				double point[3] = {q[0] - p.grid.x, q[1] - p.grid.y, q[2] - p.grid.z};
				int c = classify(point, ids[ry * w + rx], context);
				if (c < 0) continue;
				const float *t = raw + 4 * (ty * s->w + tx);
				sums[c] += .2126 * t[0] + .7152 * t[1] + .0722 * t[2];
				n[c]++;
			}
		free(raw);
	}
	for (int c = 0; c < 3; c++) {
		means[c] = n[c] ? sums[c] / n[c] : 0;
		counts[c] = n[c] / frames;
	}
	mc_gipixel_player_look(s, 0);
	mc_gipixel_actor_begin(s, 0);
}
typedef struct {
	simd_float3 lamp, lo, hi;
} PlayerShadowCase;
// Class 0: umbra (all five lamp segments cross the body shrunk by .05), 1: lit (none comes within .15), on the wall's
// front face (z = 5) only.
static int playerShadowClass(const double point[3], WrPixel id, const void *context) {
	const PlayerShadowCase *k = context;
	if (id.cell < 0 || fabs(point[2] - 5) > .01) return -1;
	int inner = 0, outer = 0;
	for (int j = 0; j < 5; j++) {
		double lamp[3] = {k->lamp.x + (j == 1 ? .45 : j == 2 ? -.45 : 0), k->lamp.y + (j == 3 ? .45 : j == 4 ? -.45 : 0), k->lamp.z};
		double from[3] = {point[0], point[1], point[2] + .01};
		inner += playerSegmentHitsBox(from, lamp, k->lo + .05f, k->hi - .05f);
		outer += playerSegmentHitsBox(from, lamp, k->lo - .15f, k->hi + .15f);
	}
	return inner == 5 ? 0 : outer == 0 ? 1 : -1;
}
// Class 0: the wall's front face between x 17 and 19, where the baffle hides the lamp and the body's lit side is seen.
static int playerBounceClass(const double point[3], WrPixel id, const void *context) {
	(void)context;
	if (id.cell < 0 || fabs(point[2] - 5) > .01) return -1;
	return point[0] > 17.1 && point[0] < 18.9 && point[1] > 8.1 && point[1] < 10.5 ? 0 : -1;
}
static void checkPlayerLight(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             GiCell *cells, GiParams *gp, float z) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the light fixture uses the 32-block scene");
	GiPixelParams base = p;
	simd_float4x4 proj = p.projection;
	const uint8_t whiteSkin[4] = {255, 255, 255, 255};
	id<MTLTexture> white = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm_sRGB, 1, 1, whiteSkin);
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	int failures = 0;
	// (a, b) Night: no sun, no sky; block lights on; raw, full transport (bounces included).
	p.grid = (simd_float4){-16.5f, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 3};
	p.sun = p.sky = (simd_float4){0};
	p.lightDir = (simd_float4){0, 1, 0, 0};
	simd_float3 camera = {16.5f, 12, 24};
	simd_float4x4 view = wrPitch(10), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	for (int part = 0; part < 2; part++) {
		bool bounce = part == 1;
		memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
		float albedo = bounce ? .02f : .6f;
		for (int zc = 0; zc < n; zc++)
			for (int y = 0; y < n; y++)
				for (int x = 0; x < n; x++) {
					GiCell *c = cells + giIndex(x, y, zc, n);
					bool solid = y <= 7 || (zc == 4 && y < 21) || (bounce && zc == 8 && x >= 18 && y >= 8 && y <= 12);
					if (!solid) continue;
					c->albedo[0] = c->albedo[1] = c->albedo[2] = albedo;
					c->albedo[3] = 1;
				}
		simd_float3 lampCell = bounce ? (simd_float3){19, 9, 10} : (simd_float3){16, 9, 14};
		GiCell *lamp = cells + giIndex((int)lampCell.x, (int)lampCell.y, (int)lampCell.z, n);
		lamp->albedo[0] = lamp->albedo[1] = lamp->albedo[2] = .5f;
		lamp->albedo[3] = 1;
		lamp->emission[0] = lamp->emission[1] = lamp->emission[2] = bounce ? 400 : 8; // (bounce: well above half precision)
		publish(g, cells, gp);
		PlayerShadowCase k = {lampCell + .5f, {16.2f, 8, 9.85f}, {16.8f, 9.8f, 10.15f}};
		PlayerVertex v[24];
		playerLightBox(v, k.lo, k.hi, camera);
		GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)white, 0, 6, .1f, 0};
		float *opaque = wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids);
		double off[3], on[3];
		int count[3];
		PlayerTexelClass classify = bounce ? playerBounceClass : playerShadowClass;
		playerLightMeans(s, g, enc, scene, depth, p, opaque, ids, classify, &k, 16, false, 0, v, 6, &draw, 1, off, count);
		playerLightMeans(s, g, enc, scene, depth, p, opaque, ids, classify, &k, 16, true, 4, v, 6, &draw, 1, on, count);
		if (!bounce) {
			double umbra = off[0] > 0 ? on[0] / off[0] : 1, lit = off[1] > 0 ? on[1] / off[1] : 0;
			printf("PLAYER_LIGHT shadow: umbra %d texels %.4f -> %.4f (%.2f of it), lit %d texels %.4f -> %.4f (%.3f)\n", count[0],
			       off[0], on[0], umbra, count[1], off[1], on[1], lit);
			fflush(stdout);
			bool ok = count[0] >= 15 && count[1] > 50 && umbra < .4 && lit > .95 && lit < 1.05;
			failures += !ok;
			check(ok, "a lamp behind the player casts the body's shadow on the wall; the rest of the wall keeps its light");
			// (d) Off with the model set: the frame equals the frame without one, bit for bit.
			uint64_t frames[2];
			for (int r = 0; r < 2; r++) {
				free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
				mc_gipixel_actor_begin(s, 0);
				if (r) check(mc_gipixel_player_set(s, v, 6, &draw, 1, 0) == 1, "model kept, switch off");
				mc_gipixel_player_look(s, 0);
				p.control.z = 7000;
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with the switch off");
				float *image = pixels(enc, scene);
				frames[r] = wrHash(image, (size_t)w * h * 4);
				free(image);
			}
			printf("PLAYER_LIGHT switch off: frame without a model %016llx, with one set %016llx\n", frames[0], frames[1]);
			fflush(stdout);
			failures += frames[0] != frames[1];
			check(frames[0] == frames[1], "with the switch off a set model changes nothing");
		} else {
			printf("PLAYER_LIGHT bounce: wall behind the baffle, %d texels, %.5f without the model, %.5f with it\n", count[0], off[0], on[0]);
			fflush(stdout);
			bool ok = count[0] > 20 && on[0] > 2 * off[0] && on[0] > 1e-3;
			failures += !ok;
			check(ok, "the body picks up the lamp's light and bounces it onto the wall");
		}
		free(opaque);
	}
	// (c) First person: the held light at the eye, then inside the arm; moving.h's wall at z=6 and camera.
	p = base;
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int y = 0; y < n; y++)
		for (int x = 0; x < n; x++) cells[giIndex(x, y, 6, n)].albedo[3] = 1;
	publish(g, cells, gp);
	_Float16 wallGuide[4] = {.8, .8, .8, 1};
	uint16_t encoded = (5u << 11u) | 2047u;
	memcpy(wallGuide + 3, &encoded, sizeof encoded);
	_Float16 grey[4] = {.5, .5, .5, 1};
	fill(enc, s->material, wallGuide, 8);
	fill(enc, s->rasterDepth, &z, 4);
	fill(enc, s->replaced, grey, 8);
	fill(enc, scene, grey, 8);
	clearDepth(enc, depth, z);
	finish(enc);
	testMoving = [enc->ctx->device newBufferWithLength:sizeof(MovingTestFrame) options:MTLResourceStorageModeShared];
	MovingTestFrame *frame = testMoving.contents;
	memset(frame, 0, sizeof(*frame));
	frame->grid = (simd_float4){-64, -48, -64, .125};
	frame->params.y = 1;
	p.settings = (simd_float4){0, 1, 0, 3};
	p.sky = p.sun = (simd_float4){0};
	p.moving = (simd_float4){2.4f, 1.2f, .48f, 1};
	simd_float3 eye = {-p.grid.x, -p.grid.y, -p.grid.z};
	// Head, body and the arm that holds the light, camera-relative as the game places them (the eye 1.62 above the feet),
	// and the held item's stick in the line of sight, 0.85 to 1 block in front of the eye: beyond the source core of 0.75,
	// so only the holder's own rule keeps it from shadowing the wall in the middle of the view.
	PlayerVertex model[24 * 4];
	playerLightBox(model, eye + (simd_float3){-.25f, -.12f, -.25f}, eye + (simd_float3){.25f, .38f, .25f}, eye);
	playerLightBox(model + 24, eye + (simd_float3){-.25f, -.87f, -.125f}, eye + (simd_float3){.25f, -.12f, .125f}, eye);
	playerLightBox(model + 48, eye + (simd_float3){.3f, -1, -.4f}, eye + (simd_float3){.55f, -.25f, -.1f}, eye);
	const simd_float3 stickLo = {.05f, -.35f, -1}, stickHi = {.25f, -.05f, -.85f};
	playerLightBox(model + 72, eye + stickLo, eye + stickHi, eye);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)white, 0, 24, .1f, 0};
	simd_float3 holds[2] = {{0, 0, 0}, {.42f, -.6f, -.25f}};
	for (int hold = 0; hold < 2; hold++) {
		MovingTestSource *hand = &frame->lights[0];
		*hand = (MovingTestSource){.position = {holds[hold].x, holds[hold].y, holds[hold].z, 14}, .color = {1, 1, 1, 0},
		                           .shape = {1.5, 1, 0, 0}, .volume = {0, 0, 0, -1}};
		movingMask(frame, 1, 0);
		p.moving.w = 1;
		for (int third = 0; third < 2; third++) {
			mc_gipixel_actor_begin(s, 1);
			check(mc_gipixel_player_set(s, model, 24, &draw, 1, 0) == 1, "first-person model kept");
			mc_gipixel_player_look(s, 4 | (third ? 0 : 8));
			p.control = (simd_uint4){1, 2, 12157, 1};
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "trace the held light with the model in the light");
			uint32_t recorded = mc_gipixel_player_light_quads(s);
			float *raw = pixels(enc, s->raw);
			double maxError = 0;
			int behind = 0;
			for (int y = s->h / 4; y < 3 * s->h / 4; y++)
				for (int x = s->w / 4; x < 3 * s->w / 4; x++) {
					int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
					simd_float4 q = simd_mul(p.invViewProj, (simd_float4){(rx + .5f) * 2 / p.screen.x - 1, (ry + .5f) * 2 / p.screen.y - 1, z, 1});
					simd_float3 receiver = q.xyz / q.w;
					receiver.z += .003f;
					double from[3] = {receiver.x, receiver.y, receiver.z}, to[3] = {hand->position.x, hand->position.y, hand->position.z};
					behind += playerSegmentHitsBox(from, to, stickLo, stickHi);
					simd_float3 value = p.moving.xyz * expectedMoving(receiver, *hand);
					for (int k = 0; k < 3; k++) maxError = fmax(maxError, fabs(raw[4 * (x + y * s->w) + k] - value[k]));
				}
			free(raw);
			printf("PLAYER_LIGHT held light %s, %s: %u of 24 quads in the trace, %d texels behind the held item, max rgb error %.7f\n",
			       hold ? "in the arm" : "at the eye", third ? "third-person rule" : "first person", recorded, behind, maxError);
			fflush(stdout);
			bool ok = maxError < .00005 && recorded == (third ? 24u : 17u) && (hold || behind > 100);
			failures += !ok;
			check(hold || behind > 100, "the held item stands between the held light and the middle of the wall");
			check(maxError < .00005, "a held light is not blocked by the hand, arm, held item or head that hold it");
			check(recorded == (third ? 24u : 17u), "first person leaves the head out of the trace");
		}
	}
	// (e) The same model and a light of the same place and reach that is not the player's own (ShadeDynLight.shape.y 0:
	// another player's or a mob's held light, or any moving light): the player's model blocks it as any traced entity does,
	// so the held item's stick, beyond the source core, shadows the wall behind it, and the rest of the wall is lit as
	// without the model.
	{
		MovingTestSource *other = &frame->lights[0];
		*other = (MovingTestSource){.position = {0, 0, 0, 14}, .color = {1, 1, 1, 0}, .shape = {1.5, 0, 0, 0}, .volume = {0, 0, 0, -1}};
		movingMask(frame, 1, 0);
		mc_gipixel_actor_begin(s, 1);
		check(mc_gipixel_player_set(s, model, 24, &draw, 1, 0) == 1, "model kept for another holder's light");
		mc_gipixel_player_look(s, 4 | 8);
		p.control = (simd_uint4){1, 2, 12158, 1};
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "trace another holder's light with the model in the light");
		float *raw = pixels(enc, s->raw);
		double shadowPeak = 0, clearError = 0;
		int behind = 0, clear = 0;
		const simd_float3 shrink = {.01f, .01f, .01f}, grow = {.03f, .03f, .03f};
		for (int y = s->h / 4; y < 3 * s->h / 4; y++)
			for (int x = s->w / 4; x < 3 * s->w / 4; x++) {
				int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
				simd_float4 q = simd_mul(p.invViewProj, (simd_float4){(rx + .5f) * 2 / p.screen.x - 1, (ry + .5f) * 2 / p.screen.y - 1, z, 1});
				simd_float3 receiver = q.xyz / q.w;
				receiver.z += .003f;
				double from[3] = {receiver.x, receiver.y, receiver.z}, to[3] = {0, 0, 0};
				const float *t = raw + 4 * (x + y * s->w);
				if (playerSegmentHitsBox(from, to, stickLo + shrink, stickHi - shrink)) {
					behind++;
					for (int k = 0; k < 3; k++) shadowPeak = fmax(shadowPeak, t[k]);
				} else if (!playerSegmentHitsBox(from, to, stickLo - grow, stickHi + grow)) {
					clear++;
					simd_float3 value = p.moving.xyz * expectedMoving(receiver, *other);
					for (int k = 0; k < 3; k++) clearError = fmax(clearError, fabs(t[k] - value[k]));
				}
			}
		free(raw);
		printf("PLAYER_LIGHT another holder's light at the eye: %d texels behind the held item, brightest %.7f; %d clear texels, max rgb "
		       "error %.7f\n", behind, shadowPeak, clear, clearError);
		fflush(stdout);
		bool ok = behind > 100 && shadowPeak < .00005 && clear > 1000 && clearError < .00005;
		failures += !ok;
		check(behind > 100 && shadowPeak < .00005, "the player's model shadows a light that is not the player's own");
		check(clear > 1000 && clearError < .00005, "the rest of the wall keeps that light");
	}
	mc_gipixel_player_look(s, 0);
	mc_gipixel_actor_begin(s, 0);
	mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
	[testMoving release];
	testMoving = nil;
	[white release];
	free(ids);
	if (!failures) printf("PASS the player's model in GI's entity trace: shadow, bounce, held light, switch off\n");
}

// GI_PLAYER_MOTION_ONLY: how fast the filtered picture follows the player's model as it moves in front of a lamp, under
// the compute filter (part (a)'s night scene: a lamp behind a player-sized box, the wall in front). The box stands at A for
// GI_PM_SETTLE frames (long enough for settled texels to skip under the young paths), then at B, one block over, for
// GI_PM_AFTER frames. For the wall texels in A's umbra only and in B's umbra only, the filtered luminance after the move is
// printed as the share of the way from its level before the move to its level at the end (1: caught up). GI_PM_YOUNG sets
// the young paths' mode (0 off, 3 both parts), GI_PM_BUDGET their budget in percent, GI_PM_LAMPS 2 adds a second lamp off
// to the side (more than one placed light in reach). GI_PM_SHADE=0 turns mcopt.shade.ptgi.test.entityShade off (on by default
// here, as the game has it with "Fast player shadows" on; off is the game's default). It also prints the noise with the box standing (the last 64 frames at A): the frame-to-frame spread of
// each texel's filtered luminance over its mean, averaged over A's umbra and over its penumbra. With the switch on (the
// default) it fails unless both regions come 80% of the way within GI_PM_BOUND frames (8).
static void checkPlayerMotion(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                              GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the motion fixture uses the 32-block scene");
	const int settle = getenv("GI_PM_SETTLE") ? atoi(getenv("GI_PM_SETTLE")) : 200;
	const int after = getenv("GI_PM_AFTER") ? atoi(getenv("GI_PM_AFTER")) : 160;
	const int young = getenv("GI_PM_YOUNG") ? atoi(getenv("GI_PM_YOUNG")) : 0;
	const float budget = getenv("GI_PM_BUDGET") ? (float)atof(getenv("GI_PM_BUDGET")) / 100 : 0;
	const int lamps = getenv("GI_PM_LAMPS") ? atoi(getenv("GI_PM_LAMPS")) : 1;
	const int shade = getenv("GI_PM_SHADE") ? atoi(getenv("GI_PM_SHADE")) : 1;
	const int bound = getenv("GI_PM_BOUND") ? atoi(getenv("GI_PM_BOUND")) : 8;
	mc_gipixel_entity_shade(s, shade);
	const uint8_t whiteSkin[4] = {255, 255, 255, 255};
	id<MTLTexture> white = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm_sRGB, 1, 1, whiteSkin);
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16.5f, -12, -24, n};
	p.settings = (simd_float4){1, 0, 2, 3};
	p.sun = p.sky = (simd_float4){0};
	p.lightDir = (simd_float4){0, 1, 0, 0};
	p.movers = (simd_uint4){0, 1, 0, 1};
	simd_float3 camera = {16.5f, 12, 24};
	simd_float4x4 view = wrPitch(10), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int zc = 0; zc < n; zc++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, zc, n);
				if (!(y <= 7 || (zc == 4 && y < 21))) continue;
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .6f;
				c->albedo[3] = 1;
			}
	simd_float3 lampCell = {16, 9, 14};
	// (two lamps: the second nine blocks to the side, as before; more: the others as bright, spread over the room behind the
	// camera, 11 to 17 blocks behind the first, so that the first one's share of the wall's light falls (to about two fifths
	// with nine lamps and a seventh with 32) while it stays the nearest to the box)
	for (int l = 0; l < lamps; l++) {
		simd_int3 at = l < 2 ? (simd_int3){(int)lampCell.x - 9 * l, (int)lampCell.y, (int)lampCell.z}
		                : (simd_int3){4 + (l * 11) % 25, 9 + (l * 5) % 3, 25 + (l * 3) % 7};
		GiCell *lamp = cells + giIndex(at.x, at.y, at.z, n);
		lamp->albedo[0] = lamp->albedo[1] = lamp->albedo[2] = .5f;
		lamp->albedo[3] = 1;
		lamp->emission[0] = lamp->emission[1] = lamp->emission[2] = 8;
	}
	publish(g, cells, gp);
	PlayerShadowCase a = {lampCell + .5f, {16.2f, 8, 9.85f}, {16.8f, 9.8f, 10.15f}};
	PlayerShadowCase b = {lampCell + .5f, a.lo + (simd_float3){1, 0, 0}, a.hi + (simd_float3){1, 0, 0}};
	PlayerVertex va[24], vb[24];
	playerLightBox(va, a.lo, a.hi, camera);
	playerLightBox(vb, b.lo, b.hi, camera);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)white, 0, 6, .1f, 0};
	mc_gipixel_young_paths(s, young);
	mc_gipixel_young_budget(s, budget);
	float *opaque = wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids);
	// The trace texels of each region: 0 in A's umbra and lit with B, 1 the reverse; for the noise, 2 A's umbra and 3 its
	// penumbra (the wall where some of the lamp is hidden by the box at A and some not).
	int sw = s->w, sh = s->h;
	int8_t *region = malloc((size_t)sw * sh), *still = malloc((size_t)sw * sh);
	int counts[2] = {0};
	for (int ty = 0; ty < sh; ty++)
		for (int tx = 0; tx < sw; tx++) {
			int rx = (int)((tx + .5f) * w / sw), ry = (int)((ty + .5f) * h / sh);
			float zz = opaque[ry * w + rx];
			region[ty * sw + tx] = -1;
			if (zz <= 0) continue;
			float q[3];
			wrUnproject(&p, rx + .5f, ry + .5f, zz, q);
			double point[3] = {q[0] - p.grid.x, q[1] - p.grid.y, q[2] - p.grid.z};
			int ca = playerShadowClass(point, ids[ry * w + rx], &a), cb = playerShadowClass(point, ids[ry * w + rx], &b);
			int r = ca == 0 && cb == 1 ? 0 : ca == 1 && cb == 0 ? 1 : -1;
			region[ty * sw + tx] = (int8_t)r;
			bool wall = ids[ry * w + rx].cell >= 0 && fabs(point[2] - 5) <= .01;
			still[ty * sw + tx] = (int8_t)(!wall ? -1 : ca == 0 ? 2 : ca == -1 ? 3 : -1);
			if (r >= 0) counts[r]++;
		}
	free(opaque);
	const int total = settle + after, held = settle < 64 ? settle : 64;
	double *series = calloc((size_t)total * 2, sizeof(double));
	double *sum = calloc((size_t)sw * sh * 2, sizeof(double)); // per texel, over the last frames at A: luminance and its square
	uint32_t schedule = 0;
	for (int f = 0; f < total; f++) @autoreleasepool {
		free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
		mc_gipixel_actor_begin(s, 1);
		check(mc_gipixel_player_set(s, f < settle ? va : vb, 6, &draw, 1, 0) == 1, "model kept for the motion fixture");
		mc_gipixel_player_look(s, 4);
		p.control = (simd_uint4){1, 2, 30000 + f, f == 0};
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "compute-filtered resolve with the player in the light");
		schedule |= s->youngSchedule;
		id<MTLTexture> out = s->output;
		float *v = pixels(enc, out);
		int ow = (int)out.width, oh = (int)out.height;
		double sums[2] = {0};
		for (int ty = 0; ty < sh; ty++)
			for (int tx = 0; tx < sw; tx++) {
				int r = region[ty * sw + tx];
				if (r < 0) continue;
				int ox = tx * ow / sw, oy = ty * oh / sh;
				const float *t = v + 4 * (oy * ow + ox);
				sums[r] += .2126 * t[0] + .7152 * t[1] + .0722 * t[2];
			}
		if (f >= settle - held && f < settle)
			for (int i = 0; i < sw * sh; i++) {
				if (still[i] < 0) continue;
				const float *t = v + 4 * ((i / sw) * oh / sh * ow + (i % sw) * ow / sw);
				double y = .2126 * t[0] + .7152 * t[1] + .0722 * t[2];
				sum[2 * i] += y;
				sum[2 * i + 1] += y * y;
			}
		free(v);
		for (int r = 0; r < 2; r++) series[2 * f + r] = counts[r] ? sums[r] / counts[r] : 0;
	}
	printf("PLAYER_MOTION entity shade %d, young paths %d, budget %.0f%%, %d lamp%s, schedule flags seen %u; texels: A only %d, B only %d\n",
	       shade, young, 100 * budget, lamps, lamps > 1 ? "s" : "", schedule, counts[0], counts[1]);
	double noise[2] = {0};
	int noisy[2] = {0};
	for (int i = 0; i < sw * sh; i++) {
		if (still[i] < 0) continue;
		double mean = sum[2 * i] / held, spread = sqrt(fmax(sum[2 * i + 1] / held - mean * mean, 0));
		if (mean <= 1e-6) continue;
		noise[still[i] - 2] += spread / mean;
		noisy[still[i] - 2]++;
	}
	printf("PLAYER_MOTION noise with the box standing (last %d frames at A, spread over mean): umbra %.4f (%d texels), penumbra %.4f (%d texels)\n",
	       held, noisy[0] ? noise[0] / noisy[0] : 0, noisy[0], noisy[1] ? noise[1] / noisy[1] : 0, noisy[1]);
	for (int r = 0; r < 2; r++) {
		double before = 0, end = 0;
		for (int f = settle - 8; f < settle; f++) before += series[2 * f + r] / 8;
		for (int f = total - 8; f < total; f++) end += series[2 * f + r] / 8;
		printf("PLAYER_MOTION %s: before %.5f, end %.5f; share of the way after +1 +2 +4 +8 +16 +32 +64:", r ? "B's umbra (darkens)" : "A's umbra (brightens)",
		       before, end);
		const int at[] = {1, 2, 4, 8, 16, 32, 64};
		for (int i = 0; i < 7; i++) {
			int f = settle - 1 + at[i];
			if (f >= total) break;
			printf(" %.3f", fabs(end - before) > 1e-9 ? (series[2 * f + r] - before) / (end - before) : 1);
		}
		int caught = -1;
		for (int f = settle; f < total; f++)
			if (fabs(end - before) > 1e-9 && (series[2 * f + r] - before) / (end - before) >= .8) { caught = f - settle + 1; break; }
		printf("; 80%% after %d frames\n", caught);
		if (shade) check(caught > 0 && caught <= bound, "an entity's shadow from a placed light follows it within the bound (GI_PM_BOUND)");
	}
	if (shade) printf("PASS a moving entity's shadow from a placed lamp follows within %d frames\n", bound);
	fflush(stdout);
	free(series);
	free(sum);
	free(still);
	free(region);
	mc_gipixel_young_paths(s, 0);
	mc_gipixel_young_budget(s, 0);
	mc_gipixel_player_look(s, 0);
	mc_gipixel_actor_begin(s, 0);
	mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
	mc_gipixel_entity_shade(s, 0);
	[white release];
	free(ids);
}

// GI_PLAYER_SUN_FEET's runs: the ground's mean luminance by 0.1-block ring around the body's axis (ring), by x along the line
// toward +x through it (line) and in the sun's umbra beyond the footprint (umbra), after 96 frames with the given look bits
// and mcopt.shade.ptgi.test.playerFeet.
typedef struct { double ring[24], line[24], umbra; } PlayerFeet;
typedef struct {
	GiPixel *s;
	GiState *g;
	Enc *enc;
	id<MTLTexture> scene, depth;
	GiCell *cells;
	int n;
	GiPixelParams *p;
	simd_float4x4 viewProj;
	WrPixel *ids;
	const PlayerVertex *model;
	const GiPlayerDrawInput *draw;
	int *frame;
	simd_float3 lo, hi;
} PlayerFeetRun;
static PlayerFeet playerFeetRun(const PlayerFeetRun *k, int look, int feetOn) {
	PlayerFeet r = {{0}};
	int w = (int)k->scene.width, h = (int)k->scene.height, rings[24] = {0}, lines[24] = {0}, umbras = 0;
	GiPixelParams *p = k->p;
	float *opaque = wrRaster(k->enc, k->s, k->scene, k->depth, k->cells, k->n, p, k->viewProj, false, 1, false, k->ids), *out = NULL;
	mc_gipixel_player_feet(k->s, feetOn);
	for (int f = 0; f < 96; f++) @autoreleasepool {
		free(wrRaster(k->enc, k->s, k->scene, k->depth, k->cells, k->n, p, k->viewProj, false, 1, false, k->ids));
		mc_gipixel_actor_begin(k->s, 1);
		check(mc_gipixel_player_set(k->s, k->model, 6, k->draw, 1, 0) == 1, "model kept for the feet check");
		mc_gipixel_player_look(k->s, look);
		p->control = (simd_uint4){1, 2, 60000 + (*k->frame)++, f == 0};
		check(mc_gipixel_resolve(k->s, k->g, k->enc, k->scene, k->depth, p) >= 1, "resolve for the feet check");
		if (f == 95) out = pixels(k->enc, k->scene);
	}
	mc_gipixel_player_feet(k->s, 0);
	double l[3] = {p->lightDir.x, p->lightDir.y, p->lightDir.z};
	for (int i = 0; i < w * h; i++) {
		if (opaque[i] <= 0 || k->ids[i].cell < 0) continue;
		float q[3];
		wrUnproject(p, i % w + .5f, i / w + .5f, opaque[i], q);
		double at[3] = {q[0] - p->grid.x, q[1] - p->grid.y, q[2] - p->grid.z};
		if (fabs(at[1] - 8) > .01) continue;
		double dx = at[0] - 16.5, dz = at[2] - 24, y = .2126 * out[4 * i] + .7152 * out[4 * i + 1] + .0722 * out[4 * i + 2];
		int ring = (int)(sqrt(dx * dx + dz * dz) * 10), along = (int)(dx * 10);
		if (ring < 24) { r.ring[ring] += y; rings[ring]++; }
		if (fabs(dz) < .1 && dx >= 0 && along < 24) { r.line[along] += y; lines[along]++; }
		double from[3] = {at[0], 8.003, at[2]}, to[3];
		for (int c = 0; c < 3; c++) to[c] = from[c] + 40 * l[c];
		if ((fabs(dx) > .45 || fabs(dz) > .3) && playerSegmentHitsBox(from, to, k->lo + .08f, k->hi - .08f)) { r.umbra += y; umbras++; }
	}
	for (int b = 0; b < 24; b++) {
		r.ring[b] = rings[b] ? r.ring[b] / rings[b] : 0;
		r.line[b] = lines[b] ? r.line[b] / lines[b] : 0;
	}
	r.umbra = umbras ? r.umbra / umbras : 0;
	free(opaque);
	free(out);
	return r;
}
static void playerFeetPrint(bool raw, const char *name, const double *with, const double *without) {
	printf("PLAYER_FEET %s %s:", raw ? "raw" : "filtered", name);
	for (int b = 0; b < 24; b++) if (without[b] > 0) printf(" %.1f:%.3f", b / 10., with[b] / without[b]);
	printf("\n");
}

// GI_PLAYER_SUN_ONLY: the player's sun shadow in first person (mcopt.shade.ptgi.test.playerSun, gi_player_sun): by day, a
// player-sized box standing on open ground with the eye inside its top (as the camera is in the player's head), looking down
// at the ground ahead; the raster draws the ground with the sun (wrRaster) and no part of the player. For two sun directions
// that put the shadow ahead to the left and ahead to the right, the composed frame's ground texels whose way to the sun
// passes through the box (shrunk by .08: the umbra) must fall under GI_PLAYER_SUN_UMBRA (.35) of the lit ground's mean (texels
// whose way misses the box widened by .15, within four blocks of it), on the first frame the model is set (no history);
// the other direction's umbra must stay lit (over .9 of it). With the switch off (no look bit 6) and in third person (no
// bit 3, where the author's casters draw the shadow) the umbra stays lit as well (over .9). GI_PLAYER_SUN_COST=1 adds a timing
// readout; GI_PLAYER_SUN_IMAGE=<folder> writes the first-person frames as PNG.
static void checkPlayerSun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the sun shadow fixture uses the 32-block scene");
	const float limit = getenv("GI_PLAYER_SUN_UMBRA") ? (float)atof(getenv("GI_PLAYER_SUN_UMBRA")) : .35f;
	const uint8_t whiteSkin[4] = {255, 255, 255, 255};
	id<MTLTexture> white = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm_sRGB, 1, 1, whiteSkin);
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	simd_float4x4 proj = p.projection;
	simd_float3 camera = {16.5f, 9.62f, 24};
	p.grid = (simd_float4){-camera.x, -camera.y, -camera.z, n};
	p.settings = (simd_float4){1, 0, 2, 3};
	p.sky = (simd_float4){0};
	p.sun = (simd_float4){3, 3, 3, 1};
	p.movers = (simd_uint4){0};
	simd_float4x4 view = wrPitch(50), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int zc = 0; zc < n; zc++)
		for (int y = 0; y <= 7; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, zc, n);
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
				c->albedo[3] = 1;
			}
	publish(g, cells, gp);
	simd_float3 lo = {16.2f, 8, 23.85f}, hi = {16.8f, 9.8f, 24.15f};
	PlayerVertex v[24];
	playerLightBox(v, lo, hi, camera);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)white, 0, 6, .1f, 0};
	mc_gipixel_player_sun(s, tanf(1.6f * (float)M_PI / 180), .1f, 1.f / 32);
	const simd_float3 suns[2] = {simd_normalize((simd_float3){.3f, .8f, .6f}), simd_normalize((simd_float3){-.4f, .8f, .5f})};
	int8_t *cls[2];
	int counts[2][2] = {{0}};
	int failures = 0, frame = 0;
	for (int d = 0; d < 2; d++) {
		p.lightDir = (simd_float4){suns[d].x, suns[d].y, suns[d].z, 0};
		float *opaque = wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids);
		cls[d] = malloc((size_t)w * h);
		for (int i = 0; i < w * h; i++) {
			cls[d][i] = -1;
			if (opaque[i] <= 0 || ids[i].cell < 0) continue;
			float q[3];
			wrUnproject(&p, i % w + .5f, i / w + .5f, opaque[i], q);
			double from[3] = {q[0] - p.grid.x, q[1] - p.grid.y + .003, q[2] - p.grid.z}, to[3];
			if (fabs(from[1] - 8.003) > .01) continue; // (the ground's top only)
			for (int k = 0; k < 3; k++) to[k] = from[k] + 40 * suns[d][k];
			double dx = from[0] - 16.5, dz = from[2] - 24;
			bool umbra = playerSegmentHitsBox(from, to, lo + .08f, hi - .08f), lit = !playerSegmentHitsBox(from, to, lo - .15f, hi + .15f);
			cls[d][i] = umbra ? 0 : lit && dx * dx + dz * dz < 16 ? 1 : -1;
			if (cls[d][i] >= 0) counts[d][cls[d][i]]++;
		}
		free(opaque);
		printf("PLAYER_SUN sun %d (%.2f %.2f %.2f): umbra %d texels, lit %d\n", d, suns[d].x, suns[d].y, suns[d].z, counts[d][0], counts[d][1]);
		check(counts[d][0] > 20 && counts[d][1] > 100, "the sun shadow fixture sees the shadow and the ground around it");
	}
	// 0 first person with the switch, 1 the switch off, 2 third person
	const int looks[3] = {8 | 32 | 64, 8 | 32, 32 | 64};
	const char *names[3] = {"first person", "switch off", "third person"};
	for (int d = 0; d < 2; d++)
		for (int c = 0; c < 3; c++) @autoreleasepool {
			p.lightDir = (simd_float4){suns[d].x, suns[d].y, suns[d].z, 0};
			free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
			mc_gipixel_actor_begin(s, 1);
			check(mc_gipixel_player_set(s, v, 6, &draw, 1, 0) == 1, "model kept for the sun shadow fixture");
			mc_gipixel_player_look(s, looks[c]);
			p.control = (simd_uint4){1, 2, 40000 + frame++, 1};
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "compute-filtered resolve with the player's sun shadow");
			float *out = pixels(enc, scene);
			if (getenv("GI_PLAYER_SUN_IMAGE") && c == 0) { // (a look at it: GI_PLAYER_SUN_IMAGE=<folder>)
				char path[1024];
				snprintf(path, sizeof path, "%s/player-sun-%d.png", getenv("GI_PLAYER_SUN_IMAGE"), d);
				glWritePng(path, out, w, h, .5f);
			}
			double sum[2][2] = {{0}};
			for (int i = 0; i < w * h; i++)
				for (int e = 0; e < 2; e++)
					if (cls[e][i] >= 0) sum[e][cls[e][i]] += .2126 * out[4 * i] + .7152 * out[4 * i + 1] + .0722 * out[4 * i + 2];
			free(out);
			double lit = sum[d][1] / counts[d][1], own = sum[d][0] / counts[d][0] / lit, other = sum[1 - d][0] / counts[1 - d][0] / lit;
			printf("PLAYER_SUN sun %d, %s: lit ground %.4f; umbra %.3f of it, the other sun's umbra %.3f\n", d, names[c], lit, own, other);
			bool want = c == 0;
			if (want ? !(own < limit) : !(own > .9)) {
				printf("FAIL the player's sun shadow, sun %d, %s: umbra at %.3f of the lit ground\n", d, names[c], own);
				failures++;
			}
			if (!(other > .9)) {
				printf("FAIL the player's sun shadow, sun %d, %s: the other sun's umbra at %.3f of the lit ground\n", d, names[c], other);
				failures++;
			}
		}
	for (int d = 0; d < 2; d++) free(cls[d]);
	if (getenv("GI_PLAYER_SUN_COST")) {
		// A readout (time it alone): the composition stage (which holds the sun pass) and the GI total, first person with the
		// switch against without it, the first sun's shadow in view, a figure of 384 quads posed anew each frame (its structure
		// is built every frame, as while walking), in ABBA blocks of 24 frames.
		enum { SPLIT = 8, QUADS = 6 * SPLIT * SPLIT };
		PlayerVertex *fig = calloc(QUADS * 4, sizeof(*fig)), *pose = calloc(QUADS * 4, sizeof(*pose));
		simd_float3 low = lo - camera, high = hi - camera;
		int q = 0;
		for (int axis = 0; axis < 3; axis++)
			for (int sideOf = 0; sideOf < 2; sideOf++) {
				int a1 = (axis + 1) % 3, a2 = (axis + 2) % 3;
				for (int i = 0; i < SPLIT; i++)
					for (int j = 0; j < SPLIT; j++) {
						simd_float3 c[4];
						for (int k = 0; k < 4; k++) {
							float u = (i + (k == 1 || k == 2)) / (float)SPLIT, t = (j + (k >= 2)) / (float)SPLIT;
							c[k][axis] = sideOf ? high[axis] : low[axis];
							c[k][a1] = low[a1] + u * (high[a1] - low[a1]);
							c[k][a2] = low[a2] + t * (high[a2] - low[a2]);
						}
						playerQuad(fig + 4 * q++, c[0], c[1], c[2], c[3], whiteSkin);
					}
			}
		GiPlayerDrawInput figure = {(uint64_t)(uintptr_t)white, 0, QUADS, .1f, 0};
		p.lightDir = (simd_float4){suns[0].x, suns[0].y, suns[0].z, 0};
		free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
		const int blocks = 8, frames = 24;
		float *stage[2][2];
		int count[2] = {0};
		for (int k = 0; k < 2; k++)
			for (int m = 0; m < 2; m++) stage[k][m] = calloc(blocks * frames, sizeof(float));
		mc_gi_timing_enable(1);
		for (int b = -1; b < blocks; b++) {
			int with = b < 0 ? 0 : (b % 4 == 1 || b % 4 == 2);
			for (int warm = 0; warm < (b < 0 ? 2 : 1); warm++)
				for (int i = 0; i < frames; i++) {
					int side = b < 0 ? warm : with;
					mc_gipixel_actor_begin(s, 1);
					check(mc_gipixel_player_set(s, playerCostPose(fig, pose, QUADS, frame + 1), QUADS, &figure, 1, 0) == 1, "figure kept");
					mc_gipixel_player_look(s, side ? 8 | 32 | 64 : 8 | 32);
					p.control = (simd_uint4){1, 2, 50000 + frame++, 0};
					if (b >= 0) {
						mc_gi_timing_enable(0);
						mc_gi_timing_enable(1);
					}
					check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "timed resolve");
					finish(enc);
					if (b < 0) {
						if (warm == 1 && i == frames - 1) usleep(30000);
						continue;
					}
					float values[GI_TIMING_VALUES];
					check(readTimes(values) > 0, "a timed frame reports its stage times");
					if (i < 4) continue;
					stage[side][0][count[side]] = values[GI_TIMING_COMPOSE];
					stage[side][1][count[side]++] = values[GI_TIMING_TOTAL];
				}
		}
		mc_gi_timing_enable(0);
		const char *stageNames[2] = {"composition stage", "GI total"};
		printf("PLAYER_SUN_COST output %dx%d, grid %dx%d, figure of %d quads, %d frames per side in ABBA blocks\n", w, h, s->w, s->h, QUADS, count[1]);
		for (int m = 0; m < 2; m++) {
			float without[3], withSun[3];
			wrQuartiles(stage[0][m], count[0], without);
			wrQuartiles(stage[1][m], count[1], withSun);
			printf("PLAYER_SUN_COST %s without %.3f (%.3f-%.3f), with %.3f (%.3f-%.3f) ms\n", stageNames[m], without[1], without[0],
			       without[2], withSun[1], withSun[0], withSun[2]);
		}
		for (int k = 0; k < 2; k++)
			for (int m = 0; m < 2; m++) free(stage[k][m]);
		free(fig);
		free(pose);
	}
	if (getenv("GI_PLAYER_SUN_FEET")) {
		// The ground under the feet with "Your body" (playerInLight, look bit 2) in first person (head left out), looking
		// straight down, after 96 frames of the compute filter (raw with GI_PLAYER_SUN_FEET=raw): the composed ground's luminance
		// over the same without a body, by distance from the body's axis in tenths of a block. (a) In the shade (sky alone):
		// mcopt.shade.ptgi.test.playerFeet off (the body's contact occlusion, about 0.04 at the axis) and on (at the axis 0.85 or
		// more); in third person the switch changes nothing. (b) In sun with the sun shadow: the shadow's root (within .1 of the
		// axis) with the switch on is under half the open ground and within 30% of the umbra beyond the footprint. (c) At night
		// beside a lamp three blocks off: the body's shadow from it starts at the footprint's edge (from .45 to .8 beyond the
		// axis, under .6 of the ground without a body), and the ground under the feet stays lit (within .2, over .7).
		bool raw = !strcmp(getenv("GI_PLAYER_SUN_FEET"), "raw");
		p.settings.z = raw ? 0 : 2;
		viewProj = simd_mul(proj, p.view = wrPitch(85)); // (looking at the feet)
		p.invViewProj = simd_inverse(viewProj);
		p.prevViewProj = viewProj;
		for (int zc = 0; zc < n; zc++)
			for (int y = 0; y < n; y++)
				for (int x = 0; x < n; x++) cells[giIndex(x, y, zc, n)].sky[0] = y >= 8;
		// One run: the ground's mean luminance by 0.1-block ring around the axis (rings) or by x along the lamp's line (line),
		// and in the sun's umbra beyond the footprint (umbra), with the given look bits and feet switch.
		PlayerFeetRun k = {s, g, enc, scene, depth, cells, n, &p, viewProj, ids, v, &draw, &frame, lo, hi};
#define run(look, feetOn) playerFeetRun(&k, look, feetOn)
#define print(name, with, without) playerFeetPrint(raw, name, with, without)
		// (a) the shade
		p.sun = (simd_float4){0};
		p.sky = (simd_float4){.6f, .7f, .9f, 0};
		publish(g, cells, gp);
		PlayerFeet open = run(8 | 32, 1), off = run(4 | 8 | 32, 0), on = run(4 | 8 | 32, 1);
		int third = frame; // (the same frames for both: in third person the switch must leave the frame as it was, bit for bit)
		PlayerFeet thirdOn = run(4 | 32, 1);
		frame = third;
		PlayerFeet thirdOff = run(4 | 32, 0);
		print("shade, first person, switch off", off.ring, open.ring);
		print("shade, first person, switch on", on.ring, open.ring);
		print("shade, third person, switch on", thirdOn.ring, open.ring);
		double axis = (on.ring[0] + on.ring[1]) / (open.ring[0] + open.ring[1]);
		if (!(axis >= .85)) { printf("FAIL the ground under the feet in first person: %.3f of the open ground at the axis\n", axis); failures++; }
		bool same = true;
		for (int b = 0; b < 24; b++) same &= thirdOn.ring[b] == thirdOff.ring[b];
		if (!same) { printf("FAIL the feet switch changes the ground in third person\n"); failures++; }
		// (b) in sun, with the sun shadow
		p.sun = (simd_float4){3, 3, 3, 1};
		p.lightDir = (simd_float4){suns[0].x, suns[0].y, suns[0].z, 0};
		PlayerFeet lit = run(8 | 32, 1), shadowOn = run(4 | 8 | 32 | 64, 1), shadowOff = run(4 | 8 | 32 | 64, 0);
		print("sun, first person, sun shadow, switch off", shadowOff.ring, lit.ring);
		print("sun, first person, sun shadow, switch on", shadowOn.ring, lit.ring);
		double root = (shadowOn.ring[0] + shadowOn.ring[1]) / 2, rootOff = (shadowOff.ring[0] + shadowOff.ring[1]) / 2, ground = (lit.ring[0] + lit.ring[1]) / 2;
		printf("PLAYER_FEET %s sun: root %.3f of the open ground (%.3f with the switch off), umbra beyond the footprint %.3f\n", raw ? "raw" : "filtered",
		       root / ground, rootOff / ground, shadowOn.umbra / ground);
		if (!(root < .5 * ground && fabs(root / shadowOn.umbra - 1) < .3)) {
			printf("FAIL the sun shadow's root under the feet: %.3f of the open ground, %.3f of the umbra beside it\n", root / ground, root / shadowOn.umbra);
			failures++;
		}
		// (c) at night beside a lamp
		p.sun = p.sky = (simd_float4){0};
		GiCell *lamp = cells + giIndex(13, 8, 24, n);
		lamp->albedo[0] = lamp->albedo[1] = lamp->albedo[2] = .5f;
		lamp->albedo[3] = 1;
		lamp->emission[0] = lamp->emission[1] = lamp->emission[2] = 8;
		publish(g, cells, gp);
		PlayerFeet dark = run(8 | 32, 1), lamped = run(4 | 8 | 32, 1);
		print("lamp, first person, switch on, along the lamp's line from the axis", lamped.line, dark.line);
		double under = 0, beyond = 0;
		int nu = 0, nb = 0;
		for (int b = 0; b < 24; b++) {
			if (dark.line[b] <= 0) continue;
			if (b < 2) { under += lamped.line[b] / dark.line[b]; nu++; }
			if (b >= 5 && b < 8) { beyond += lamped.line[b] / dark.line[b]; nb++; }
		}
		under = nu ? under / nu : 0;
		beyond = nb ? beyond / nb : 1;
		if (!(under > .7 && beyond < .6)) {
			printf("FAIL the body's lamp shadow at the feet: under the feet %.3f, from .5 to .8 beyond the axis %.3f\n", under, beyond);
			failures++;
		}
		lamp->emission[0] = lamp->emission[1] = lamp->emission[2] = 0;
		lamp->albedo[3] = 0;
#undef run
#undef print
	}
	mc_gipixel_player_look(s, 0);
	mc_gipixel_actor_begin(s, 0);
	mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
	[white release];
	free(ids);
	if (failures) exit(1);
	printf("PASS the player's sun shadow in first person: where the sun puts it, none with the switch off or in third person\n");
}

// GI_PLAYER_LIGHT_COST: what the player's model in GI's entity trace adds, in ABBA blocks over the lamp-lit wall of
// GI_PLAYER_LIGHT_ONLY (a): the trace stage, the model-structure builds ("refit" in the readout) and the GI total, with a
// 384-quad figure recorded into the actors (look bit 2) against none. Both sides run with the actor path on, so the
// difference is the player's geometry alone; GI_PLAYER_LIGHT_COST_ACTORS=0 runs side A without actors (the frame of a
// game with "Trace entity models" off).
static void checkPlayerLightCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                 GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16.5f, -12, -24, n};
	p.settings = (simd_float4){1, 0, 2, 3};
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	simd_float3 camera = {16.5f, 12, 24};
	simd_float4x4 view = wrPitch(10), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int zc = 0; zc < n; zc++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, zc, n);
				c->sky[0] = 1;
				if (!(y <= 7 || (zc == 4 && y < 21))) continue;
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .6f;
				c->albedo[3] = 1;
			}
	GiCell *lamp = cells + giIndex(16, 9, 14, n);
	lamp->albedo[0] = lamp->albedo[1] = lamp->albedo[2] = .5f;
	lamp->albedo[3] = 1;
	lamp->emission[0] = lamp->emission[1] = lamp->emission[2] = 8;
	publish(g, cells, gp);
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
	free(ids);
	// The figure of GI_PLAYER_POOL_COST, standing between the lamp and the wall.
	enum { SPLIT = 8, QUADS = 6 * SPLIT * SPLIT };
	PlayerVertex *v = calloc(QUADS * 4, sizeof(*v)), *pose = calloc(QUADS * 4, sizeof(*pose));
	const uint8_t white[4] = {255, 255, 255, 255}, skin[4] = {200, 150, 120, 255};
	simd_float3 low = (simd_float3){16.2f, 8, 9.85f} - camera, high = (simd_float3){16.8f, 9.8f, 10.15f} - camera;
	int q = 0;
	for (int axis = 0; axis < 3; axis++)
		for (int sideOf = 0; sideOf < 2; sideOf++) {
			int a1 = (axis + 1) % 3, a2 = (axis + 2) % 3;
			for (int i = 0; i < SPLIT; i++)
				for (int j = 0; j < SPLIT; j++) {
					simd_float3 c[4];
					for (int k = 0; k < 4; k++) {
						float u = (i + (k == 1 || k == 2)) / (float)SPLIT, t = (j + (k >= 2)) / (float)SPLIT;
						c[k][axis] = sideOf ? high[axis] : low[axis];
						c[k][a1] = low[a1] + u * (high[a1] - low[a1]);
						c[k][a2] = low[a2] + t * (high[a2] - low[a2]);
					}
					playerQuad(v + 4 * q++, c[0], c[1], c[2], c[3], white);
				}
		}
	id<MTLTexture> t = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, skin);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)t, 0, QUADS, .5f, 0};
	// Side A's actors: none (GI_PLAYER_LIGHT_COST_ACTORS=0), else one small static box away from everything.
	bool actorsA = !getenv("GI_PLAYER_LIGHT_COST_ACTORS") || atoi(getenv("GI_PLAYER_LIGHT_COST_ACTORS")) != 0;
	// GI_PLAYER_LIGHT_COST_SHADE=1: the figure on both sides, standing still, side B with mcopt.shade.ptgi.test.entityShade
	// (=walk: posed anew each frame, so that it moves)
	bool shadeCost = getenv("GI_PLAYER_LIGHT_COST_SHADE") != NULL;
	bool walking = shadeCost && !strcmp(getenv("GI_PLAYER_LIGHT_COST_SHADE"), "walk");
	// GI_PLAYER_LIGHT_COST_FEET=1: likewise in first person, side B with mcopt.shade.ptgi.test.playerFeet
	bool feetCost = getenv("GI_PLAYER_LIGHT_COST_FEET") != NULL;
	shadeCost |= feetCost;
	PlayerVertex stand[24];
	playerLightBox(stand, (simd_float3){2, 8, 20} - camera, (simd_float3){2.2f, 8.2f, 20.2f} - camera, (simd_float3){0, 0, 0});
	GiPlayerDrawInput standDraw = {(uint64_t)(uintptr_t)t, 0, 6, .5f, 0};
	mc_gi_timing_enable(1);
	const int blocks = 8, frames = 24;
	float *stage[2][3];
	int count[2] = {0};
	for (int k = 0; k < 2; k++)
		for (int m = 0; m < 3; m++) stage[k][m] = calloc(blocks * frames, sizeof(float));
	for (int b = -1; b < blocks; b++) {
		int with = b < 0 ? 0 : (b % 4 == 1 || b % 4 == 2); // A B B A, after a warm-up block of each
		for (int warm = 0; warm < (b < 0 ? 2 : 1); warm++)
			for (int i = 0; i < frames; i++) {
				int side = b < 0 ? warm : with;
				if (shadeCost) { // (both sides: the figure standing still; B with the entity shade switch)
					if (feetCost) mc_gipixel_player_feet(s, side);
					else mc_gipixel_entity_shade(s, side);
					mc_gipixel_actor_begin(s, 1);
					check(mc_gipixel_player_set(s, walking ? playerCostPose(v, pose, QUADS, p.control.z + 1) : v, QUADS, &draw, 1, 0) == 1, "figure kept");
					mc_gipixel_player_look(s, feetCost ? 4 | 8 : 4);
				} else {
				mc_gipixel_actor_begin(s, side || actorsA);
				if (side) check(mc_gipixel_player_set(s, playerCostPose(v, pose, QUADS, p.control.z + 1), QUADS, &draw, 1, 0) == 1, "figure kept");
				else if (actorsA) check(mc_gipixel_player_set(s, stand, 6, &standDraw, 1, 0) == 1, "stand-in kept");
				else mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
				mc_gipixel_player_look(s, side || actorsA ? 4 : 0);
				}
				p.control.z++;
				p.control.w = 0;
				if (b >= 0) {
					mc_gi_timing_enable(0);
					mc_gi_timing_enable(1);
				}
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "timed resolve");
				finish(enc);
				if (b < 0) {
					if (warm == 1 && i == frames - 1) usleep(30000); // (the clock calibration, as GI_WATER_REFLECT_COST)
					continue;
				}
				float values[GI_TIMING_VALUES];
				check(readTimes(values) > 0, "a timed frame reports its stage times");
				if (i < 4) continue;
				stage[side][0][count[side]] = values[GI_TIMING_TRACE];
				stage[side][1][count[side]] = shadeCost ? values[GI_TIMING_DENOISE] : values[GI_TIMING_REFIT];
				stage[side][2][count[side]++] = values[GI_TIMING_TOTAL];
			}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_entity_shade(s, 0);
	mc_gipixel_player_feet(s, 0);
	mc_gipixel_player_look(s, 0);
	mc_gipixel_actor_begin(s, 0);
	mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
	const char *names[3] = {"trace stage", shadeCost ? "filter" : "model builds", "GI total"};
	printf("PLAYER_LIGHT_COST grid %dx%d, figure of %d quads in the entity trace against %s, %d frames per side in ABBA blocks\n",
	       s->w, s->h, QUADS, feetCost ? "itself without playerFeet (first person, standing still)" : walking ? "itself without entityShade (walking)" : shadeCost ? "itself without entityShade (standing still)" : actorsA ? "a 6-quad stand-in" : "no actors", count[1]);
	for (int m = 0; m < 3; m++) {
		float without[3], with[3];
		wrQuartiles(stage[0][m], count[0], without);
		wrQuartiles(stage[1][m], count[1], with);
		printf("PLAYER_LIGHT_COST %s without %.3f (%.3f-%.3f), with %.3f (%.3f-%.3f) ms\n", names[m], without[1], without[0],
		       without[2], with[1], with[0], with[2]);
	}
	for (int k = 0; k < 2; k++)
		for (int m = 0; m < 3; m++) free(stage[k][m]);
	[t release];
	free(v);
	free(pose);
}

// GI_PLAYER_LIT_ONLY: the player's model in the traced water mirror lit as the mirror lights terrain. A pillar one block
// wide and three high stands in the pool, first as terrain blocks (albedo .5) and then, with those blocks removed, as the
// player's model: the same six faces as quads with a skin of the same colour. The mirror runs with the game's lighting
// (the corner cache's paths, no on-screen reads), so a texel on the pillar gets the sun through a shadow ray plus its
// corners' block light, sky and bounce. Each mirror texel that the terrain reference sees on a pillar face is compared:
// per face, the model's mean must be within 6% of the terrain's. Noon (sun high, sky): the sunlit +z face and the shaded
// +x face. Night: a lamp beside the pillar, no sun or sky. Before this, the model's hits had only P1's sun and sky terms:
// a face out of the sun, or under the sky, came out near black.
// The skin's colours: the same pillar with a six-texel skin, each face its own saturated colour (the texel taken through
// its uv), must give per face and per channel the terrain's light times the texel's linear colour over the terrain's .5,
// within 8%: the hit samples the skin where its uv says and is lit like terrain in every channel.
// "You in reflections" off with "Your body" on (look bits 2 and 5): at noon the model is in GI's entity trace but the
// mirrors build no structure for it. The mirror must equal the mirror without a model, bit for bit, while the traced
// light (the body's shadow and bounce) equals the one with bit 5 clear and differs from the one without a model.
static void checkPlayerLit(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the pool fixture uses the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 3};
	p.control = (simd_uint4){1, 1, 0, 1};
	simd_float3 toGrid = {16, 12, 24}, lo = {12, 8, 11}, hi = {13, 11, 12};
	PlayerVertex v[24], painted[24];
	playerLightBox(v, lo, hi, toGrid);
	const uint8_t half[4] = {188, 188, 188, 255}; // sRGB 188: linear .503
	id<MTLTexture> t = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 1, 1, half);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)t, 0, 6, .1f, 0};
	// The painted skin: texel q for quad q of playerLightBox (-z, +z, -y, +y, -x, +x), every corner at the texel's centre.
	const uint8_t colours[6][4] = {{230, 150, 110, 255}, {60, 90, 200, 255}, {80, 180, 80, 255},
	                               {220, 200, 60, 255}, {70, 190, 200, 255}, {200, 70, 170, 255}};
	const int quadFace[6] = {5, 4, 3, 2, 1, 0}; // the face index used below (axis * 2, plus 1 for a negative normal)
	memcpy(painted, v, sizeof(v));
	for (int q = 0; q < 6; q++)
		for (int k = 0; k < 4; k++) {
			painted[4 * q + k].uv[0] = (q + .5f) / 6;
			painted[4 * q + k].uv[1] = .5f;
		}
	id<MTLTexture> skin = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 6, 1, &colours[0][0]);
	GiPlayerDrawInput paintedDraw = {(uint64_t)(uintptr_t)skin, 0, 6, .1f, 0};
	struct {
		const char *label;
		bool night;
	} cases[] = {{"noon", false}, {"night, a lamp beside", true}};
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 8, 0);
	_Float16 base[4] = {.5, .5, .5, 1};
	int failures = 0;
	for (int c = 0; c < 2; c++) {
		bool night = cases[c].night;
		p.sun = night ? (simd_float4){0} : (simd_float4){3, 2.7f, 2.4f, 0};
		p.sky = night ? (simd_float4){0} : (simd_float4){.2f, .28f, .4f, 0};
		p.lightDir = (simd_float4){0, .9f, .4359f, 0};
		simd_float4x4 view = wrPitch(16), viewProj = simd_mul(proj, view);
		p.view = view;
		p.invViewProj = simd_inverse(viewProj);
		p.prevViewProj = viewProj;
		float *mirror[3], *opaque[3];
		GiPixelParams packed = p;
		// model: 0 terrain pillar, 1 grey model, 2 painted model
		for (int model = 0; model < 3; model++) {
			wrScene(cells, n, 0);
			if (night) {
				GiCell *lamp = cells + giIndex(15, 9, 13, n);
				memset(lamp, 0, sizeof(*lamp));
				lamp->sky[0] = 1;
				lamp->albedo[0] = lamp->albedo[1] = lamp->albedo[2] = .5f;
				lamp->albedo[3] = 1;
				lamp->emission[0] = 6, lamp->emission[1] = 4.5f, lamp->emission[2] = 3;
			}
			if (!model)
				for (int y = 8; y < 11; y++) {
					GiCell *b = cells + giIndex(12, y, 11, n);
					memset(b, 0, sizeof(*b));
					b->sky[0] = 1;
					b->albedo[0] = b->albedo[1] = b->albedo[2] = .5f;
					b->albedo[3] = 1;
				}
			publish(g, cells, gp);
			opaque[model] = wrDepth(cells, n, &p, viewProj, w, h);
			wrUpload(enc, depth, opaque[model]);
			wrUpload(enc, s->rasterDepth, opaque[model]);
			fill(enc, scene, base, 8);
			if (model == 1) check(mc_gipixel_player_set(s, v, 6, &draw, 1, 0) == 1, "pillar model kept");
			if (model == 2) check(mc_gipixel_player_set(s, painted, 6, &paintedDraw, 1, 0) == 1, "painted model kept");
			mc_gipixel_player_look(s, 0);
			p.control.z = 400 + c;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the lit mirror");
			finish(enc);
			mirror[model] = pixels(enc, mc_gipixel_water_reflection());
		}
		packed.screen.z = s->w;
		packed.screen.w = s->h;
		// Per face of the pillar (axis * 2 + negative), the terrain's and the model's mean luminance over the same texels.
		double sum[6][2] = {{0}}, rgb[6][2][3] = {{{0}}};
		int count[6] = {0};
		// The reference walks the terrain case's cells.
		wrScene(cells, n, 0);
		for (int y = 8; y < 11; y++) {
			GiCell *b = cells + giIndex(12, y, 11, n);
			memset(b, 0, sizeof(*b));
			b->sky[0] = 1;
			b->albedo[0] = b->albedo[1] = b->albedo[2] = .5f;
			b->albedo[3] = 1;
		}
		if (night) {
			GiCell *lamp = cells + giIndex(15, 9, 13, n);
			memset(lamp, 0, sizeof(*lamp));
			lamp->sky[0] = 1;
			lamp->albedo[0] = lamp->albedo[1] = lamp->albedo[2] = .5f;
			lamp->albedo[3] = 1;
		}
		for (int ty = 0; ty < s->h; ty++)
			for (int tx = 0; tx < s->w; tx++) {
				WaterRef r = wrReference(cells, n, &packed, opaque[0], tx, ty);
				if (r.kind != 1 || r.cell[0] != 12 || r.cell[2] != 11 || r.cell[1] < 8 || r.cell[1] > 10) continue;
				int axis = r.normal[0] != 0 ? 0 : r.normal[1] != 0 ? 1 : 2, face = axis * 2 + (r.normal[axis] < 0);
				const float *a = mirror[0] + 4 * (ty * s->w + tx), *b = mirror[1] + 4 * (ty * s->w + tx);
				const float *c2 = mirror[2] + 4 * (ty * s->w + tx);
				if (a[0] < 0 || b[0] < 0 || c2[0] < 0) continue;
				sum[face][0] += .2126 * a[0] + .7152 * a[1] + .0722 * a[2];
				sum[face][1] += .2126 * b[0] + .7152 * b[1] + .0722 * b[2];
				for (int k = 0; k < 3; k++) {
					rgb[face][0][k] += a[k];
					rgb[face][1][k] += c2[k];
				}
				count[face]++;
			}
		for (int f = 0; f < 6; f++) {
			if (count[f] < 20) continue;
			double terrain = sum[f][0] / count[f], body = sum[f][1] / count[f], ratio = terrain > 1e-6 ? body / terrain : 0;
			int axis = f / 2; // (face: axis * 2, plus 1 for a negative normal)
			printf("PLAYER_LIT %s, face %s%s: %d texels, terrain %.4f, player model %.4f (%.3f)\n", cases[c].label,
			       (f & 1) ? "-" : "+", axis == 0 ? "x" : axis == 1 ? "y" : "z", count[f], terrain, body, ratio);
			fflush(stdout);
			bool ok = terrain > 1e-3 && fabs(ratio - 1) < .06;
			failures += !ok;
			check(ok, "a hit on the player's model is lit as a terrain hit at the same place");
			// The painted skin, per channel: the terrain's light times the texel's linear colour over .5.
			int q = 0;
			while (quadFace[q] != f) q++;
			double got[3], want[3];
			bool coloured = true;
			for (int k = 0; k < 3; k++) {
				double light = rgb[f][0][k] / count[f];
				want[k] = light * playerSrgb(colours[q][k] / 255.f) / .5;
				got[k] = rgb[f][1][k] / count[f];
				coloured = coloured && light > 1e-4 && fabs(got[k] / want[k] - 1) < .08;
			}
			printf("PLAYER_LIT %s, face %s%s painted (%d, %d, %d): %.4f %.4f %.4f, expected %.4f %.4f %.4f\n", cases[c].label,
			       (f & 1) ? "-" : "+", axis == 0 ? "x" : axis == 1 ? "y" : "z", colours[q][0], colours[q][1], colours[q][2],
			       got[0], got[1], got[2], want[0], want[1], want[2]);
			fflush(stdout);
			failures += !coloured;
			check(coloured, "a hit on the player's model takes its skin's colour, lit as terrain in every channel");
		}
		check(count[4] >= 20 && count[0] >= 20, "the pillar's +z and +x faces show in the mirror");
		for (int k = 0; k < 3; k++) {
			free(mirror[k]);
			free(opaque[k]);
		}
		if (night) continue;
		// "You in reflections" off, "Your body" on: runs 0 no model, 1 model in the light trace and the mirrors (look 4),
		// 2 model in the light trace only (look 4 | 32).
		// (the sun from +x, so the body's shadow falls on the floor beside it, in view)
		p.lightDir = (simd_float4){.6f, .8f, 0, 0};
		uint64_t mirrorHash[3], frameHash[3];
		WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
		for (int r = 0; r < 3; r++) {
			wrScene(cells, n, 0);
			publish(g, cells, gp);
			free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids)); // (the trace's raster guides)
			mc_gipixel_actor_begin(s, 1);
			if (r) check(mc_gipixel_player_set(s, v, 6, &draw, 1, 0) == 1, "pillar model kept");
			mc_gipixel_player_look(s, r == 0 ? 0 : r == 1 ? 4 : 4 | 32);
			p.control.z = 410;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with the body in the light");
			finish(enc);
			float *image = pixels(enc, mc_gipixel_water_reflection());
			mirrorHash[r] = wrHash(image, (size_t)s->w * s->h * 2 * 4);
			free(image);
			if (r) check(mc_gipixel_player_light_quads(s) == 6, "the model's six quads in GI's entity trace");
			image = pixels(enc, s->raw);
			frameHash[r] = wrHash(image, (size_t)s->raw.width * s->raw.height * 4);
			free(image);
			mc_gipixel_actor_begin(s, 0);
		}
		free(ids);
		mc_gipixel_player_look(s, 0);
		printf("PLAYER_LIT mirror switch off, body on: mirror %016llx (no model %016llx, model in the mirror %016llx); traced light "
		       "%016llx (body in the light %016llx, no model %016llx)\n", mirrorHash[2], mirrorHash[0], mirrorHash[1],
		       frameHash[2], frameHash[1], frameHash[0]);
		fflush(stdout);
		bool absent = mirrorHash[2] == mirrorHash[0] && mirrorHash[1] != mirrorHash[0];
		bool body = frameHash[2] == frameHash[1] && frameHash[1] != frameHash[0];
		failures += !absent + !body;
		check(absent, "with \"You in reflections\" off the mirror does not see the model kept for the light trace");
		check(body, "with \"You in reflections\" off the body still shades and bounces traced light");
	}
	[skin release];
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_reflections(s, 0);
	mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
	[t release];
	if (!failures) printf("PASS the player's model in the mirror lit as terrain and coloured by its skin: noon and night; "
	                      "kept out of the mirror by its switch while the body stays in the light\n");
}

// GI_PLAYER_REUSE_ONLY: an unchanged player model reuses last frame's structure (giPlayerBuild's and giActorsBuild's
// caches), and every frame is what a fresh build gives. Mirror (the pool and its two quads): a frame with model A, the
// same again (no build: the CPU build time reads 0), model B, A at another camera offset (built fresh), the same again,
// then A at the first offset (the cached structure with a new argument buffer): each reused frame's mirror equals the
// frame built fresh for the same model and offset, bit for bit. Light (the lamp-lit wall of GI_PLAYER_LIGHT_ONLY with the
// figure in the entity trace): the same model twice gives the same raw frame with the second built from nothing, and a
// moved figure builds again.
static uint64_t playerImageHash(Enc *enc, id<MTLTexture> t) {
	float *image = pixels(enc, t);
	uint64_t h = wrHash(image, t.width * t.height * 4);
	free(image);
	return h;
}
static void checkPlayerReuse(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	int failures = 0;
	const uint8_t skin[16] = {255, 0, 0, 255, 0, 255, 0, 255, 188, 188, 188, 255, 255, 255, 255, 0}, white[4] = {255, 255, 255, 255};
	id<MTLTexture> t = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm, 2, 2, skin);
	GiPlayerDrawInput draw = {(uint64_t)(uintptr_t)t, 0, 2, .1f, 0};
	// (a) The mirror.
	p.settings = (simd_float4){1, 0, 0, 0};
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	wrScene(cells, n, 0);
	publish(g, cells, gp);
	simd_float4x4 view = wrPitch(16), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 0, 0);
	// Model A and B: the pool's quads, B moved a block to the side. Offsets: the camera at the grid's (16, 12, 24), or half
	// a block lower in it (camera-relative vertices unchanged, the water half a block nearer the eye and the model).
	PlayerVertex a[8], b[8];
	for (int m = 0; m < 2; m++) {
		PlayerVertex *v = m ? b : a;
		float dx = m ? 1.5f : 0;
		simd_float3 c = {16, 12, 24};
		playerQuad(v, (simd_float3){13 + dx, 9, 12} - c, (simd_float3){19 + dx, 9, 12} - c, (simd_float3){19 + dx, 11.5f, 12} - c,
		           (simd_float3){13 + dx, 11.5f, 12} - c, white);
		playerQuad(v + 4, (simd_float3){13 + dx, 9, 10} - c, (simd_float3){17 + dx, 9, 10} - c, (simd_float3){17 + dx, 11.5f, 10} - c,
		           (simd_float3){13 + dx, 11.5f, 10} - c, white);
	}
	struct {
		bool b;
		float gy;
		int sameAs; // the earlier step this one must equal, or -1
		bool reused;
	} steps[] = {{false, -12, -1, false}, {false, -12, 0, true}, {true, -12, -1, false}, {false, -12.5f, -1, false},
	             {false, -12.5f, 3, true}, {false, -12, 0, true}};
	uint64_t hashes[6];
	for (int k = 0; k < 6; k++) {
		p.grid = (simd_float4){-16, steps[k].gy, -24, n};
		float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
		wrUpload(enc, depth, opaque);
		wrUpload(enc, s->rasterDepth, opaque);
		free(opaque);
		_Float16 base[4] = {.5, .5, .5, 1};
		fill(enc, scene, base, 8);
		check(mc_gipixel_player_set(s, steps[k].b ? b : a, 2, &draw, 1, 1) == 1, "model kept");
		p.control.z = 600;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the mirror");
		finish(enc);
		uint32_t micros = (uint32_t)mc_gipixel_player_cost(s);
		hashes[k] = playerImageHash(enc, mc_gipixel_water_reflection());
		bool ok = (steps[k].sameAs < 0 || hashes[k] == hashes[steps[k].sameAs]) && (micros == 0) == steps[k].reused &&
		          s->playerQuads == 2 && (k != 3 || hashes[3] != hashes[0]);
		printf("PLAYER_REUSE mirror step %d (%s, camera %.1f above the grid floor): %s, CPU build %u us, mirror %016llx%s\n", k,
		       steps[k].b ? "B" : "A", -steps[k].gy, steps[k].reused ? "reused" : "built", micros, hashes[k], ok ? "" : "  WRONG");
		fflush(stdout);
		failures += !ok;
		check(ok, "a reused player structure gives the mirror a fresh build gives");
	}
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_reflections(s, 0);
	mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
	// (b) The entity trace: the lamp-lit wall, the figure between the lamp and the wall, at night.
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int zc = 0; zc < n; zc++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++)
				if (y <= 7 || (zc == 4 && y < 21)) {
					GiCell *c = cells + giIndex(x, y, zc, n);
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .6f;
					c->albedo[3] = 1;
				}
	GiCell *lamp = cells + giIndex(16, 9, 14, n);
	lamp->albedo[0] = lamp->albedo[1] = lamp->albedo[2] = .5f;
	lamp->albedo[3] = 1;
	lamp->emission[0] = lamp->emission[1] = lamp->emission[2] = 8;
	publish(g, cells, gp);
	p.grid = (simd_float4){-16.5f, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 3};
	p.sun = p.sky = (simd_float4){0};
	view = wrPitch(10);
	viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
	free(ids);
	simd_float3 camera = {16.5f, 12, 24};
	PlayerVertex figure[24], moved[24];
	playerLightBox(figure, (simd_float3){16.2f, 8, 9.85f}, (simd_float3){16.8f, 9.8f, 10.15f}, camera);
	playerLightBox(moved, (simd_float3){15.2f, 8, 9.85f}, (simd_float3){15.8f, 9.8f, 10.15f}, camera);
	id<MTLTexture> wt = playerTexture(enc->ctx->device, MTLPixelFormatRGBA8Unorm_sRGB, 1, 1, white);
	GiPlayerDrawInput box = {(uint64_t)(uintptr_t)wt, 0, 6, .1f, 0};
	const PlayerVertex *order[4] = {figure, figure, moved, figure};
	const bool reused[4] = {false, true, false, false};
	uint64_t raw[4];
	for (int k = 0; k < 4; k++) {
		mc_gipixel_actor_begin(s, 3); // (with the build's CPU time measured)
		check(mc_gipixel_player_set(s, order[k], 6, &box, 1, 0) == 1, "figure kept");
		mc_gipixel_player_look(s, 4);
		p.control.z = 700;
		p.control.w = 1;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with the player in the light");
		finish(enc);
		uint32_t micros = (uint32_t)mc_gipixel_actor_cost(s);
		raw[k] = playerImageHash(enc, s->raw);
		bool ok = (micros == 0) == reused[k] && (k != 1 || raw[1] == raw[0]) && (k != 3 || raw[3] == raw[0]) && (k != 2 || raw[2] != raw[0]);
		printf("PLAYER_REUSE light step %d (%s): %s, CPU build %u us, raw %016llx%s\n", k, order[k] == moved ? "moved" : "figure",
		       reused[k] ? "reused" : "built", micros, raw[k], ok ? "" : "  WRONG");
		fflush(stdout);
		failures += !ok;
		check(ok, "a reused actor structure gives the frame a fresh build gives");
	}
	mc_gipixel_player_look(s, 0);
	mc_gipixel_actor_begin(s, 0);
	mc_gipixel_player_set(s, NULL, 0, NULL, 0, 0);
	[t release];
	[wt release];
	if (!failures) printf("PASS an unchanged player model reuses its structures, frames as built fresh\n");
}
