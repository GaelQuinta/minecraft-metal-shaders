// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The path kernels share one out-of-line absorption march (giSharedMarch, once the
// GI_TRY_FAST_TRACE switch). It must return the same light as the march inlined at every
// call site, as the trace did before. The reference is the same shaders with giTransmission
// calling giMarch: equal seeds give equal raw frames in every scene and in each ray-pipeline
// variant the game selects. The scenes are caves and an open floor, with the absorbers and light counts
// that make the trace expensive: glass panes, waterlogged cells and partial liquids,
// a lava lake of hundreds of surface emitters and a hall of many torches.
//
//   fasttrace <shaders>                                            equality check (part of run.sh)
//   fasttrace <shaders> time <scene> <w> <h> <divisor> [pairs] [bounces]     inlined (base) against shared march
//   fasttrace <shaders> ablate <part> <scene> <w> <h> <divisor> [pairs] [bounces]
//   fasttrace <shaders> versus <other shaders> <scene> <w> <h> <divisor> [pairs] [bounces]
//
// Timing alternates the two sides per frame in ABBA order with the same path seed,
// so drift and other GPU work affect both alike. ablate compares the shipped kernel
// with one whose named part is removed (see ablations[]): a profile by subtraction.
// versus times the kernel against another shader directory (a change against its
// base) with the same switches on both sides. GI_FAST_TRACE_VARIANT=<name> times one
// of variants[] below instead of the raw single path ("game" is the in-game default).
#include "fixture.h"

static void fill(Enc *e, id<MTLTexture> t, const void *values, int bytes) {
	int pitch = (int)((t.width * bytes + 255) & ~255);
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	for (int y = 0; y < t.height; y++)
		for (int x = 0; x < t.width; x++)
			memcpy((char *)b.contents + y * pitch + x * bytes, values, bytes);
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch * t.height
	       sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0
	destinationOrigin:MTLOriginMake(0, 0, 0)];
	[c endEncoding];
	[b release];
}
static float *pixels(Enc *e, id<MTLTexture> t) {
	int pitch = (int)((t.width * 8 + 255) & ~255);
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
	        sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b destinationOffset:0
	destinationBytesPerRow:pitch destinationBytesPerImage:pitch * t.height];
	[c endEncoding];
	finish(e);
	float *v = calloc(t.width * t.height * 4, sizeof(float));
	for (int y = 0; y < t.height; y++)
		for (int x = 0; x < t.width * 4; x++) {
			float q = ((_Float16 *)((char *)b.contents + y * pitch))[x];
			check(isfinite(q), "finite traced light");
			v[y * t.width * 4 + x] = q;
		}
	[b release];
	return v;
}

enum { SIDE = 64 };
typedef enum { CAVE, OPEN, LAVA, HALL, HOUSE, ROOM, SHORE } Shape;
typedef struct {
	const char *name;
	Shape shape;
	bool glowstone, torches, water, panel, panes;
	int lava;    // side of the square lava lake
	int lamps;   // ROOM: lamps on a grid over the ceiling
	bool points; // ROOM: torches below the ceiling instead of glowing ceiling blocks
} Scene;
static const Scene scenes[] = {
	{"cave", CAVE, true, true},
	{"cave-torches", CAVE, false, true},
	{"cave-water", CAVE, true, true, true},
	{"cave-panel", CAVE, false, false, false, true},
	// Connected and waterlogged panes, full glass, a uniform water brick, partial
	// liquids at every level and the liquid around waterlogged partial blocks.
	{"cave-panes", CAVE, true, true, false, false, true},
	{"open", OPEN, true},
	{"open-unlit", OPEN},
	{"open-panes", OPEN, true, false, false, false, true},
	// Lava lakes in a large closed cavern: exposed tops are surface emitters.
	{"lava-small", LAVA, false, false, false, false, false, 8},
	{"lava", LAVA, false, false, false, false, false, 24},
	{"lava-wide", LAVA, false, false, false, false, false, 40},
	// The same cavern lit by torches on a three-block grid.
	{"torches", HALL},
	// Daylight through a glass window and a roof light of panes into a closed room, a
	// pond outside: the window is an aperture (GI_RAY_APERTURES).
	{"house", HOUSE},
	// How the trace scales with the light count: the cavern with 4 to 1,024 glowing
	// ceiling blocks (surface emitters) or as many torches (point lights) on a grid.
	{"room-area-4", ROOM, .lamps = 4}, {"room-area-16", ROOM, .lamps = 16}, {"room-area-64", ROOM, .lamps = 64},
	{"room-area-256", ROOM, .lamps = 256}, {"room-area-1024", ROOM, .lamps = 1024},
	{"room-point-4", ROOM, .lamps = 4, .points = true}, {"room-point-16", ROOM, .lamps = 16, .points = true},
	{"room-point-64", ROOM, .lamps = 64, .points = true}, {"room-point-256", ROOM, .lamps = 256, .points = true},
	{"room-point-1024", ROOM, .lamps = 1024, .points = true},
	// A 16-wide lava pool whose shore is the lit wall.
	{"lava-shore", SHORE, .lava = 16},
};
static const Scene *findScene(const char *name) {
	for (size_t i = 0; i < sizeof scenes / sizeof *scenes; i++)
		if (!strcmp(scenes[i].name, name)) return scenes + i;
	check(0, "known scene name");
	return NULL;
}
static void solid(GiCell *c, float r, float g, float b) {
	c->albedo[0] = r; c->albedo[1] = g; c->albedo[2] = b; c->albedo[3] = 1;
}
static void emit(GiCell *c, float r, float g, float b) {
	c->emission[0] = r; c->emission[1] = g; c->emission[2] = b; c->emission[3] = 1;
}
static void medium(GiCell *c, float kind, float height, float r, float g, float b) {
	memset(c, 0, sizeof *c);
	c->sky[2] = kind; c->sky[3] = height;
	c->albedo[0] = r; c->albedo[1] = g; c->albedo[2] = b;
}
// The camera of check.m looks down -Z from local (10, 8.5, 16) at the +Z face
// of the z=6 wall. The cave room around it spans x 6..14, y 7..12, z 7..16; the
// cavern of the lava and torch scenes spans x 1..54, y 7..16, z 7..54.
static void build(GiCell *cells, const Scene *scene) {
	const int n = SIDE;
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	bool sky = scene->shape == OPEN || scene->shape == HOUSE;
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = sky;
				if (scene->shape == HOUSE) {
					bool shell = x >= 5 && x <= 15 && y >= 7 && y <= 13 && z >= 6 && z <= 17;
					if (y <= 6) solid(c, .55, .45, .3);
					else if (shell && (x == 5 || x == 15 || y == 13 || z == 6 || z == 17)) solid(c, .8, .8, .8);
					else if (shell) c->sky[0] = .25f;
				} else if (sky) {
					if (y <= 6) solid(c, .55, .45, .3);
					else if ((x == 5 || x == 15 || z == 6) && y <= 14 && z <= 20) solid(c, .8, .8, .8);
				} else if (scene->shape == CAVE) {
					bool room = x >= 6 && x <= 14 && y >= 7 && y <= 12 && z >= 7 && z <= 16;
					bool tunnel = x >= 15 && x <= 40 && y >= 8 && y <= 10 && z >= 11 && z <= 13;
					if (!room && !tunnel) solid(c, .5, .5, .5);
				} else {
					bool cavern = x >= 1 && x <= 54 && y >= 7 && y <= 16 && z >= 7 && z <= 54;
					if (!cavern) solid(c, .45, .42, .4);
				}
			}
	if (scene->glowstone) {
		const int lamps[][3] = {{8, 13, 9}, {12, 13, 14}, {5, 9, 12}};
		for (int i = 0; i < (sky ? 1 : 3); i++) {
			const int *q = sky ? (const int[]){30, 7, 30} : lamps[i];
			GiCell *c = cells + giIndex(q[0], q[1], q[2], n);
			solid(c, .7, .6, .4);
			emit(c, .9, .7, .4);
		}
	}
	for (int z = 9; scene->panel && z <= 11; z++)
		for (int x = 9; x <= 11; x++) {
			GiCell *c = cells + giIndex(x, 13, z, n);
			solid(c, .7, .6, .4);
			emit(c, .9, .7, .4);
		}
	if (scene->torches) {
		const int torches[][3] = {{13, 8, 8}, {7, 7, 15}};
		for (int i = 0; i < 2; i++) emit(cells + giIndex(torches[i][0], torches[i][1], torches[i][2], n), 1, .6, .25);
	}
	if (scene->water) {
		for (int z = 8; z <= 15; z++)
			for (int x = 7; x <= 13; x++) medium(cells + giIndex(x, 7, z, n), 2, .9f, .6, .12, .08);
		for (int y = 8; y <= 12; y++)
			for (int x = 6; x <= 14; x++)
				if (x != 10 || y > 9) medium(cells + giIndex(x, y, 12, n), 1, 0, .1, .9, .3);
	}
	if (scene->panes) {
		// A pane partition across the room, arms joined along X. Every third pane is
		// waterlogged to a different depth.
		for (int y = 7; y <= 12; y++)
			for (int x = 6; x <= 14; x++) {
				if (x == 10 && y <= 8) continue;
				GiCell *c = cells + giIndex(x, y, 12, n);
				medium(c, 3, (x > 6 ? 1 : 0) | (x < 14 ? 2 : 0), .3, .7, .9);
				if ((x + y) % 3 == 0) {
					c->faces[0][0] = .3f; c->faces[0][1] = .11f; c->faces[0][2] = .06f;
					c->faces[0][3] = (float)(1 + (x + y) % 9) / 9;
				}
			}
		// A full water brick, a full glass column and liquid at each of the nine levels.
		for (int z = 8; z <= 11; z++)
			for (int y = 8; y <= 11; y++)
				for (int x = 4 + 4 * sky; x <= 7 + 4 * sky; x++)
					if (!cells[giIndex(x, y, z, n)].albedo[3]) medium(cells + giIndex(x, y, z, n), 2, 1, .45, .18, .07);
		for (int y = 7; y <= 11; y++) medium(cells + giIndex(13, y, 9, n), 1, 0, .8, .2, .6);
		for (int x = 6; x <= 14; x++) medium(cells + giIndex(x, 7, 14, n), 2, (float)(1 + x % 9) / 9, .3, .11, .06);
		// Liquid around nonemitting partial blocks, which add no geometry here.
		for (int x = 7; x <= 13; x += 2) {
			GiCell *c = cells + giIndex(x, 7, 15, n);
			memset(c, 0, sizeof *c);
			c->albedo[3] = 2;
			c->emission[0] = -.3f; c->emission[1] = -.11f; c->emission[2] = -.06f;
			c->emission[3] = -(float)(3 + x % 6) / 9;
		}
	}
	if (scene->shape == HOUSE) {
		for (int z = 10; z <= 12; z++)
			for (int y = 9; y <= 10; y++) {
				medium(cells + giIndex(15, y, z, n), 1, 0, .2, .5, .9);
				cells[giIndex(15, y, z, n)].sky[0] = .9f;
			}
		for (int z = 9; z <= 11; z++)
			for (int x = 9; x <= 10; x++) {
				medium(cells + giIndex(x, 13, z, n), 3, (x > 9 ? 1 : 2) | (z > 9 ? 4 : 0) | (z < 11 ? 8 : 0), .5, .4, .1);
				cells[giIndex(x, 13, z, n)].sky[0] = .9f;
			}
		for (int z = 24; z <= 34; z++)
			for (int x = 22; x <= 34; x++)
				for (int y = 4; y <= 6; y++) {
					medium(cells + giIndex(x, y, z, n), 2, y < 6 ? 1 : 8.f / 9, .3, .11, .06);
					cells[giIndex(x, y, z, n)].sky[0] = 1;
				}
	}
	if (scene->lava) {
		// Source lava stands at 8/9; covered sides are not exposed, so each cell emits from its top.
		// The shore pool starts at the lit wall (z 7) on the cavern's west side.
		int lo = 30 - scene->lava / 2, x0 = scene->shape == SHORE ? 2 : lo, z0 = scene->shape == SHORE ? 7 : lo;
		for (int z = z0; z < z0 + scene->lava; z++)
			for (int x = x0; x < x0 + scene->lava; x++) {
				GiCell *c = cells + giIndex(x, 7, z, n);
				memset(c, 0, sizeof *c);
				c->albedo[3] = 4; c->sky[3] = 8.f / 9;
				emit(c, 2.4f, .28f * 2.4f, .045f * 2.4f);
			}
	}
	if (scene->lamps) {
		// A g x g grid over the cavern ceiling (x 2..53, z 8..53); grid points past the count stay dark.
		int g = 1;
		while (g * g < scene->lamps) g++;
		for (int i = 0; i < scene->lamps; i++) {
			int x = 2 + (i % g) * 51 / (g > 1 ? g - 1 : 1), z = 8 + (i / g) * 45 / (g > 1 ? g - 1 : 1);
			if (scene->points) emit(cells + giIndex(x, 16, z, n), 2.09f, 1.05f, .42f);
			else {
				GiCell *c = cells + giIndex(x, 17, z, n);
				solid(c, .7, .6, .4);
				emit(c, .9, .7, .4);
			}
		}
	}
	if (scene->shape == HALL)
		for (int z = 8; z <= 53; z += 3)
			for (int x = 2; x <= 53; x += 3) {
				int y = (x + z) % 2 ? 7 : 12;
				emit(cells + giIndex(x, y, z, n), 2.09f, 1.05f, .42f);
			}
}

typedef struct {
	GiPixel *s;
	id<MTLTexture> scene, depth;
	int w, h;
} Side;
typedef struct {
	Ctx ctx;
	GiState *g;
	Enc enc;
	Side side[2];
	GiPixelParams p;
	GiCell *cells;
} Bench;

// Remove one part of the trace for a profile by subtraction. Each replacement must match once;
// a part may list several consecutive entries under one name.
typedef struct { const char *name, *from, *to; } Ablation;
static const Ablation ablations[] = {
	// The two emitter searches of each proposal, replaced by a uniform pick of similar cost elsewhere.
	{"search", "while(lo<hi){uint mid=(lo+hi)/2;if(bins[mid].cdf<u)lo=mid+1;else hi=mid;}", "lo=min(uint(u*float(hi+1)),hi);"},
	{"search", "while(lo<hi){uint mid=(lo+hi)/2;if(sampler.references[mid].cdf<u)lo=mid+1;else hi=mid;}",
	 "lo=min(lo+uint(u*float(hi-lo+1)),hi);"},
	// Every proposal after the bin and member choice: face, point, response and MIS weight.
	{"proposal", "float3 pos = l.position.xyz, normal = 0;\n\tuint visible = 0, selectedFace=0;",
	 "if (p.x > -1e30) return {l.power.rgb, normalize(l.position.xyz - p), length(l.position.xyz - p), 0, 0u, sourceIndex, 1, selection};\n"
	 "\tfloat3 pos = l.position.xyz, normal = 0;\n\tuint visible = 0, selectedFace=0;"},
	// The absorption march (every caller sees transmittance one).
	{"march", "if (!a.minimum.w) return 1;\n\treturn giSharedMarch", "return 1;\n\treturn giSharedMarch"},
	// The march after its clip to the absorber bounds, and its per-cell terms alone.
	{"march-walk", "if (start>=stop) return 1;", "if (start>=stop) return 1;\n\tif (distance > 0) return exp2(-.001*(stop-start));"},
	{"march-terms", "if (populated) {", "if (side > 99999 && populated) {"},
	// One out-of-line march shared by every call site.
	{"noinline", "static float3 giTransmission(", "__attribute__((noinline)) static float3 giTransmission("},
	{"noinline-direct", "static float3 giDirectLights(", "__attribute__((noinline)) static float3 giDirectLights("},
	// Direct light at every vertex: emitter selection, its shadow ray and transmission.
	{"direct", "const float3 luminance = float3(.2126, .7152, .0722);\n\tfloat3 adjacentLight = 0;",
	 "if (p.control.y < 99) return 0;\n\tconst float3 luminance = float3(.2126, .7152, .0722);\n\tfloat3 adjacentLight = 0;"},
	// Only the shadow ray and transmission of each direct sample.
	{"visibility", "if (edit && !edit->crosses) edit->crosses", "if (side < 99999) return 1;\n\tif (edit && !edit->crosses) edit->crosses"},
	// Emission found by a path hit: the binary search and its MIS weight.
	{"hit", "device const GiLight *lights=sampler.lights;\n\tuint count=sampler.counts.x;\n\tuint lo = 0, hi = count;",
	 "if (cell < 0x7fffffffu) return 0;\n\tdevice const GiLight *lights=sampler.lights;\n\tuint count=sampler.counts.x;\n\tuint lo = 0, hi = count;"},
};
// The reference trace: the same shaders with the march inlined at every call site.
static NSString *inlined(NSString *source) {
	NSString *shared = @"return giSharedMarch(origin, dir, distance, cells, side, a);";
	NSRange r = [source rangeOfString:shared];
	check(r.location != NSNotFound, "giTransmission calls the shared march");
	return [source stringByReplacingCharactersInRange:r withString:@"return giMarch(origin, dir, distance, cells, side, a);"];
}
static NSString *ablate(NSString *source, const char *part) {
	bool found = false;
	for (size_t i = 0; i < sizeof ablations / sizeof *ablations; i++) {
		if (strcmp(ablations[i].name, part)) continue;
		NSString *from = @(ablations[i].from);
		NSRange r = [source rangeOfString:from];
		check(r.location != NSNotFound, "ablation target found");
		check([source rangeOfString:from options:0 range:NSMakeRange(r.location + 1, source.length - r.location - 1)].location == NSNotFound,
		      "ablation target unique");
		source = [source stringByReplacingCharactersInRange:r withString:@(ablations[i].to)];
		found = true;
	}
	check(found, "known ablation");
	return source;
}

static void sideSetup(Bench *b, Side *t, NSString *source, int w, int h, const char *divisor, float z) {
	char err[8192] = {0};
	t->s = mc_gipixel_new(&b->ctx, source.UTF8String, err, sizeof err);
	check(t->s != NULL, err);
	bool twoFifths = !strcmp(divisor, "2.5");
	check(mc_gipixel_begin_scaled(t->s, &b->enc, w, h, w, h, twoFifths ? 2 : 1, twoFifths ? 5 : atoi(divisor), 0) != 0,
	      "GI guides created");
	t->w = w; t->h = h;
	t->scene = giPixelTexture(t->s, MTLPixelFormatRGBA16Float, w, h, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, @"test scene");
	t->depth = giPixelTexture(t->s, MTLPixelFormatDepth32Float, w, h, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, @"test depth");
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.depthAttachment.texture = t->depth;
	rp.depthAttachment.loadAction = MTLLoadActionClear;
	rp.depthAttachment.clearDepth = z;
	rp.depthAttachment.storeAction = MTLStoreActionStore;
	[[mc_frame_cmd(&b->enc) renderCommandEncoderWithDescriptor:rp] endEncoding];
	_Float16 a[4] = {.8, .8, .8, 1}, base[4] = {.5, .5, .5, 1};
	uint16_t encoded = (5u << 11u) | 2047u; // +Z, full coverage
	memcpy(a + 3, &encoded, sizeof encoded);
	fill(&b->enc, t->s->material, a, 8);
	fill(&b->enc, t->s->rasterDepth, &z, 4);
	fill(&b->enc, t->s->replaced, base, 8);
	fill(&b->enc, t->scene, base, 8);
	finish(&b->enc);
}
static void sideFree(Side *t) {
	[t->scene release]; [t->depth release];
	mc_gipixel_free(t->s);
	*t = (Side){0};
}
// other may be nil: then both sides share one tracer.
static void setup(Bench *b, NSString *base, NSString *other, int w, int h, const char *divisor) {
	b->ctx.device = MTLCreateSystemDefaultDevice();
	check(b->ctx.device != nil, "device");
	b->ctx.queue = [b->ctx.device newCommandQueue];
	char err[8192] = {0};
	b->g = mc_gi_new(&b->ctx, err, sizeof err);
	check(b->g != NULL, err);
	testGpu = [b->ctx.device newBufferWithLength:512 options:MTLResourceStorageModeShared];
	((float *)testGpu.contents)[44] = 1;
	b->enc.ctx = &b->ctx;
	float near = .1, far = 100;
	simd_float4x4 proj = {.columns = {{4.0f * h / w, 0, 0, 0}, {0, 4, 0, 0}, {0, 0, near / (far - near), -1},
	                                  {0, 0, near * far / (far - near), 0}}};
	float z = (near * far / (far - near)) / 9 - near / (far - near);
	simd_float3 sun = simd_normalize((simd_float3){.35f, .85f, .25f});
	b->p = (GiPixelParams){.invViewProj = simd_inverse(proj), .prevViewProj = proj, .view = matrix_identity_float4x4,
	                       .projection = proj, .grid = {-10, -8.5, -16, SIDE}, .lightDir = {sun.x, sun.y, sun.z, 0},
	                       .sun = {4, 4, 4, 0}, .sky = {.2, .25, .4, 0}, .control = {1, 2, 0, 1},
	                       .screen = {w, h, 0, 0}, .settings = {1, 0, 0, 3}};
	sideSetup(b, &b->side[0], base, w, h, divisor, z);
	if (other) sideSetup(b, &b->side[1], other, w, h, divisor, z);
	else b->side[1] = b->side[0];
	b->cells = calloc((size_t)SIDE * SIDE * SIDE, sizeof(*b->cells));
}
static void load(Bench *b, const Scene *scene) {
	GiParams gp = {.dir = {0, 1, 0, 0}, .sun = {4, 4, 4, 0}, .sky = {.2, .25, .4, 0}, .info = {SIDE, 0, 0, 0}};
	build(b->cells, scene);
	publish(b->g, b->cells, &gp);
	bool absorbers = scene->water || scene->panes || scene->shape == HOUSE;
	check((b->g->current.absorbers.minimum.w != 0) == absorbers, "scene publishes the intended absorbers");
	check((b->g->current.areaLightCount > 0) == (scene->glowstone || scene->panel || scene->lava || (scene->lamps && !scene->points)),
	      "scene publishes the intended surface emitters");
	check(!scene->lamps || b->g->current.lightCount == (uint32_t)scene->lamps, "scene publishes every lamp");
}
// One raw frame on side k.
static double frame(Bench *b, int k, uint32_t seed, const GiPixelParams *base) {
	GiPixelParams p = *base;
	p.control.z = seed;
	p.control.w = 1;
	Side *t = b->side + k;
	check(mc_gipixel_resolve(t->s, b->g, &b->enc, t->scene, t->depth, &p) >= 1, "raw resolve");
	id<MTLCommandBuffer> cb = [b->enc.cmd retain];
	finish(&b->enc);
	double ms = (cb.GPUEndTime - cb.GPUStartTime) * 1000;
	[cb release];
	return ms;
}
static int compareDoubles(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}
static double quantile(double *v, int count, double q) {
	qsort(v, count, sizeof *v, compareDoubles);
	double at = q * (count - 1);
	int i = (int)at;
	return i + 1 < count ? v[i] + (at - i) * (v[i + 1] - v[i]) : v[i];
}

// Side 0 against side 1, ABBA per seed.
static void timing(Bench *b, const Scene *scene, int pairs, int bounces, const char *label) {
	load(b, scene);
	GiPixelParams p = b->p;
	p.control.y = bounces;
	for (int i = 0; i < 16; i++) frame(b, i & 1, 1000 + i, &p);
	double *clear = calloc(pairs, sizeof(double)), *set = calloc(pairs, sizeof(double)), *saved = calloc(pairs, sizeof(double));
	for (int i = 0; i < pairs; i++) {
		bool setFirst = i & 1;
		double first = frame(b, setFirst, 2000 + i, &p);
		double second = frame(b, !setFirst, 2000 + i, &p);
		clear[i] = setFirst ? second : first;
		set[i] = setFirst ? first : second;
		saved[i] = clear[i] - set[i];
	}
	// Other GPU work only adds time: the lower decile of each side is a second, less contended estimate.
	double c = quantile(clear, pairs, .5), sv = quantile(set, pairs, .5);
	double c10 = quantile(clear, pairs, .1), s10 = quantile(set, pairs, .1);
	double d25 = quantile(saved, pairs, .25), d50 = quantile(saved, pairs, .5), d75 = quantile(saved, pairs, .75);
	printf("FAST_TRACE_TIME %s scene=%s lights=%u area=%u trace=%dx%d bounces=%d pairs=%d base_ms=%.4f other_ms=%.4f saved_ms=%.4f "
	       "saved_iqr=%.4f..%.4f p10_saved_ms=%.4f (%.4f vs %.4f)\n",
	       label, scene->name, b->g->current.lightCount, b->g->current.areaLightCount, b->side[0].s->w, b->side[0].s->h, bounces, pairs,
	       c, sv, d50, d25, d75, c10 - s10, c10, s10);
	free(clear); free(set); free(saved);
}

// The variants the game selects, each run with the switch clear and set on equal seeds.
typedef struct {
	const char *name;
	uint32_t control; // spp and extra GI_TRY bits
	int bounces;
	float denoise, sunMode;
	bool stochastic; // light vertices are sorted with atomics: equal seeds differ even with the switch clear
} Variant;
static const Variant variants[] = {
	// The in-game default: one path, two bounces (GI_RAY_SINGLE_PATH).
	{"single", 1, 2, 0, 0},
	// Two paths keep the general sample loop.
	{"paths2", 2, 2, 0, 0},
	{"bounces3", 1, 3, 0, 0},
	// Remembered emitters rewrite light choice at the first surface.
	{"memory", 1 | GI_TRY_LIGHT_MEMORY, 2, 0, 0},
	// Compute denoise at a 2x grid adds prepared receivers; guided sun adds apertures in daylight,
	// and at mode 4 the solar donor kernel.
	{"prepared", 1, 2, 2, 0},
	{"apertures", 1, 2, 2, 4},
	// Without the shared donor cache (sun mode 3) each receiver traces its own donor (GI_RAY_LIVE_SOLAR).
	{"livesun", 1, 2, 2, 3},
	// Light subpaths add the light-vertex kernel; bit 21 the secondary connections.
	{"lightpaths", 1 | 2u << 16, 2, 0, 0, true},
	{"secondary", 1 | 2u << 16 | 1u << 21, 3, 2, 4, true},
	// Bounced-light reuse (GI_RAY_REUSE) where visibility is static.
	{"reuse", 1 | GI_TRY_BOUNCE_REUSE, 2, 0, 0},
	// The in-game default by day: compute filter, guided sun from the shared donor cache (mode 6).
	{"game", 1, 2, 2, 6},
};
// GI_FAST_TRACE_VARIANT=<name>: the timing modes trace that variant's paths, filter and sun mode.
static void timedVariant(GiPixelParams *p) {
	const char *name = getenv("GI_FAST_TRACE_VARIANT");
	if (!name) return;
	for (size_t j = 0; j < sizeof variants / sizeof *variants; j++)
		if (!strcmp(variants[j].name, name)) {
			p->control.x = variants[j].control;
			p->settings.z = variants[j].denoise;
			p->sun.w = variants[j].sunMode;
			return;
		}
	check(0, "known GI_FAST_TRACE_VARIANT");
}
static bool sameFrames(Bench *b, const Scene *scene, const Variant *v, uint32_t seed, long *differing, double *worst, uint32_t *traced) {
	GiPixelParams p = b->p;
	p.control.x = v->control;
	p.control.y = v->bounces;
	p.settings.z = v->denoise;
	p.sun.w = v->sunMode;
	float *pair[2];
	for (int k = 0; k < 2; k++) {
		frame(b, k, seed, &p);
		pair[k] = pixels(&b->enc, b->side[k].s->raw);
	}
	*traced |= b->side[1].s->tracedFlags;
	int n = 4 * b->side[0].s->w * b->side[0].s->h;
	bool any = false;
	for (int i = 0; i < n; i++) {
		double d = fabs(pair[0][i] - pair[1][i]);
		*differing += d > 0;
		*worst = fmax(*worst, d);
		any |= (i & 3) != 3 && pair[0][i] > 0;
	}
	free(pair[0]); free(pair[1]);
	return any;
}

// Where equal seeds cannot give equal frames, compare the image mean per channel over
// seed-paired frames: the paired difference cancels nearly all path noise.
static void sameMeans(Bench *b, const Scene *scene, const Variant *v, int frames) {
	GiPixelParams p = b->p;
	p.control.x = v->control;
	p.control.y = v->bounces;
	p.settings.z = v->denoise;
	p.sun.w = v->sunMode;
	double sum[3] = {}, square[3] = {}, level[3] = {};
	uint32_t traced = 0;
	for (int f = 0; f < frames; f++) {
		double mean[2][3] = {};
		for (int k = 0; k < 2; k++) {
			frame(b, k, 80000 + f, &p);
			if (k) traced |= b->side[1].s->tracedFlags;
			float *v = pixels(&b->enc, b->side[k].s->raw);
			int n = b->side[0].s->w * b->side[0].s->h;
			for (int i = 0; i < n; i++)
				for (int c = 0; c < 3; c++) mean[k][c] += v[4 * i + c] / n;
			free(v);
		}
		for (int c = 0; c < 3; c++) {
			double d = mean[1][c] - mean[0][c];
			sum[c] += d; square[c] += d * d; level[c] += mean[0][c] / frames;
		}
	}
	for (int c = 0; c < 3; c++) {
		double m = sum[c] / frames, sd = sqrt(fmax(square[c] / frames - m * m, 0) * frames / (frames - 1));
		double z = m / fmax(sd / sqrt(frames), 1e-30);
		printf("FAST_TRACE_MEAN scene=%s variant=%s traced=0x%x channel=%d frames=%d mean=%.6f relative=%+.5f z=%+.2f\n", scene->name,
		       v->name, traced, c, frames, level[c], m / fmax(level[c], 1e-30), z);
		check(level[c] > 0 && fabs(z) < 4.5, "the shared march keeps the mean where light paths are not repeatable");
	}
}

int main(int argc, char **argv) {
	@autoreleasepool {
		check(argc > 1, "shader directory argument");
		setvbuf(stdout, NULL, _IOLBF, 0); // a failed check exits without flushing
		NSString *source = fixtureShaders([NSString stringWithUTF8String:argv[1]]);
		Bench b = {};
		if (argc > 2 && !strcmp(argv[2], "time")) {
			check(argc > 6, "time <scene> <width> <height> <divisor> [pairs] [bounces]");
			setup(&b, inlined(source), source, atoi(argv[4]), atoi(argv[5]), argv[6]);
			timedVariant(&b.p);
			timing(&b, findScene(argv[3]), argc > 7 ? atoi(argv[7]) : 24, argc > 8 ? atoi(argv[8]) : 2, "inlined-vs-shared");
			return 0;
		}
		if (argc > 2 && (!strcmp(argv[2], "ablate") || !strcmp(argv[2], "versus"))) {
			bool versus = !strcmp(argv[2], "versus");
			check(argc > 7, versus ? "versus <other shaders> <scene> <width> <height> <divisor> [pairs] [bounces]"
			                       : "ablate <part> <scene> <width> <height> <divisor> [pairs] [bounces]");
			NSString *other = versus ? fixtureShaders([NSString stringWithUTF8String:argv[3]]) : ablate(source, argv[3]);
			setup(&b, source, other, atoi(argv[5]), atoi(argv[6]), argv[7]);
			timedVariant(&b.p);
			char label[256];
			snprintf(label, sizeof label, "%s=%s", argv[2], argv[3]);
			timing(&b, findScene(argv[4]), argc > 8 ? atoi(argv[8]) : 24, argc > 9 ? atoi(argv[9]) : 2, label);
			return 0;
		}
		// Divisor 2 lets the compute filter prepare receivers, as at the in-game half resolution.
		// GI_FAST_TRACE_WIDTH widens the frames (height 2/3 of it); GI_FAST_TRACE_SCENE picks one scene.
		int width = getenv("GI_FAST_TRACE_WIDTH") ? atoi(getenv("GI_FAST_TRACE_WIDTH")) : 240;
		setup(&b, inlined(source), source, width, width * 2 / 3, "2");
		int seeds = getenv("GI_FAST_TRACE_SEEDS") ? atoi(getenv("GI_FAST_TRACE_SEEDS")) : 2;
		const char *only = getenv("GI_FAST_TRACE_SCENE");
		for (size_t i = 0; i < sizeof scenes / sizeof *scenes; i++) {
			if (only && strcmp(only, scenes[i].name)) continue;
			load(&b, scenes + i);
			for (size_t j = 0; j < sizeof variants / sizeof *variants; j++) {
				if (variants[j].stochastic) {
					sameMeans(&b, scenes + i, variants + j, 12);
					continue;
				}
				long differing = 0;
				double worst = 0;
				bool lit = false;
				uint32_t traced = 0;
				for (int s = 0; s < seeds; s++)
					lit |= sameFrames(&b, scenes + i, variants + j, 70000 + 31 * s + (uint32_t)j, &differing, &worst, &traced);
				// traced: the GI_RAY_* bits of the diffuse pipeline that the shipped kernel ran.
				printf("FAST_TRACE_EQUAL scene=%s variant=%s traced=0x%x seeds=%d differing_channels=%ld max_diff=%.3g\n", scenes[i].name,
				       variants[j].name, traced, seeds, differing, worst);
				check(lit, "the scene receives light");
				check(differing == 0, "equal seeds give equal frames with the shared march");
			}
		}
		printf("PASS the shared march returns identical frames in caves, panes, water, lava, lamp rooms and torch halls\n");
		return 0;
	}
}
