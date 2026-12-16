// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The path kernels share one out-of-line absorption march (giSharedMarch, once the
// GI_TRY_FAST_TRACE switch). It must return the same light as the march inlined at every
// call site, as the trace did before. The reference is the same shaders with giTransmission
// calling giMarch: equal seeds give equal raw frames in every scene and in each ray-pipeline
// variant the game selects. The scenes are caves and an open floor, with the absorbers and light counts
// that make the trace expensive: glass panes, waterlogged cells and partial liquids,
// a lava lake of hundreds of surface emitters and a hall of many torches. The reference keeps
// the march compiled in everywhere, so in scenes without glass or water the shipped kernel's
// pipelines with it compiled out (GI_RAY_NO_ABSORBERS) are held to the same frames.
//
//   fasttrace <shaders>                                            equality check (part of run.sh)
//   fasttrace <shaders> switch                                     glass and water entering and leaving (part of run.sh)
//   fasttrace <shaders> time <scene> <w> <h> <divisor> [pairs] [bounces]     inlined (base) against shared march
//   fasttrace <shaders> ablate <part> <scene> <w> <h> <divisor> [pairs] [bounces]
//   fasttrace <shaders> versus <other shaders> <scene> <w> <h> <divisor> [pairs] [bounces]
//   fasttrace <shaders> ablations [part...]   (the parts, all by default, find their text; visibility removes the shadow rays)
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
typedef enum { CAVE, OPEN, LAVA, HALL, HOUSE, ROOM, SHORE, SUNROOM } Shape;
typedef struct {
	const char *name;
	Shape shape;
	bool glowstone, torches, water, panel, panes;
	int lava;    // side of the square lava lake
	int lamps;   // ROOM: lamps on a grid over the ceiling
	bool points; // ROOM: torches below the ceiling instead of glowing ceiling blocks
	bool hall;   // the hall's torches as well
	int split;   // SUNROOM: a partition stands out from the viewed wall as far as this z (0: none)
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
	// The house's closed room without glass or water, lit only through an open doorway in its +X wall:
	// a low sun (sceneParams) makes a patch on the floor, and the viewed wall gets most of its light by bounce.
	{"sunroom", SUNROOM},
	// The sunroom with a partition from the viewed wall five blocks into the room, between the doorway's side and the
	// other: neighbouring receivers either side of it see different halves of the room, and the sunlit patch lies in one.
	{"sunroom-split", SUNROOM, .split = 11},
	// How the trace scales with the light count: the cavern with 4 to 1,024 glowing
	// ceiling blocks (surface emitters) or as many torches (point lights) on a grid.
	{"room-area-4", ROOM, .lamps = 4}, {"room-area-16", ROOM, .lamps = 16}, {"room-area-64", ROOM, .lamps = 64},
	{"room-area-256", ROOM, .lamps = 256}, {"room-area-1024", ROOM, .lamps = 1024},
	{"room-point-4", ROOM, .lamps = 4, .points = true}, {"room-point-16", ROOM, .lamps = 16, .points = true},
	{"room-point-64", ROOM, .lamps = 64, .points = true}, {"room-point-256", ROOM, .lamps = 256, .points = true},
	{"room-point-1024", ROOM, .lamps = 1024, .points = true},
	// A 16-wide lava pool whose shore is the lit wall.
	{"lava-shore", SHORE, .lava = 16},
	// The lava lake under the hall's torches: surface emitters and point lights in one scene.
	{"lava-torches", LAVA, .lava = 24, .hall = true},
};
enum { SUNROOM_DOOR_TOP = 9, SUNROOM_DOOR_Z0 = 9, SUNROOM_DOOR_Z1 = 11 };
static const simd_float3 SUNROOM_SUN = {.8f, .5f, .2f}; // toward the sun, before normalizing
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
	bool sky = scene->shape == OPEN || scene->shape == HOUSE || scene->shape == SUNROOM;
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = sky;
				if (scene->shape == HOUSE || scene->shape == SUNROOM) {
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
	if (scene->shape == SUNROOM) {
		// The doorway: open air in the +X wall, framed by the wall and the ground (a portal).
		for (int z = SUNROOM_DOOR_Z0; z <= SUNROOM_DOOR_Z1; z++)
			for (int y = 7; y <= SUNROOM_DOOR_TOP; y++) {
				GiCell *c = cells + giIndex(15, y, z, n);
				memset(c, 0, sizeof *c);
				c->sky[0] = .9f;
			}
		for (int z = 7; z <= scene->split; z++)
			for (int y = 7; y <= 12; y++) solid(cells + giIndex(10, y, z, n), .8, .8, .8);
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
	if (scene->shape == HALL || scene->hall)
		for (int z = 8; z <= 53; z += 3)
			for (int x = 2; x <= 53; x += 3) {
				int y = (x + z) % 2 ? 7 : 12;
				if (cells[giIndex(x, y, z, n)].albedo[3]) continue; // not in the lava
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
	// Direct light at the receiver alone: the path's indirect part (and emission its first ray finds) is dropped.
	{"direct-only", "light += weight * incoming;", "if (p.control.y > 99) light += weight * incoming;"},
	// The absorption march (every caller sees transmittance one).
	{"march", "if (GI_NO_ABSORBERS || !a.minimum.w) return 1;\n\treturn giSharedMarch", "return 1;\n\treturn giSharedMarch"},
	// The march after its clip to the absorber bounds, and its per-cell terms alone.
	{"march-walk", "if (start>=stop) return 1;", "if (start>=stop) return 1;\n\tif (distance > 0) return exp2(-.001*(stop-start));"},
	{"march-terms", "if (populated) {", "if (side > 99999 && populated) {"},
	// One out-of-line march shared by every call site.
	{"noinline", "static float3 giTransmission(", "__attribute__((noinline)) static float3 giTransmission("},
	{"noinline-direct", "static float3 giDirectLights(", "__attribute__((noinline)) static float3 giDirectLights("},
	// Direct light at every vertex: emitter selection, its shadow ray and transmission.
	{"direct", "const float3 luminance = float3(.2126, .7152, .0722);\n\tfloat3 adjacentLight = 0;",
	 "if (p.control.y < 99) return 0;\n\tconst float3 luminance = float3(.2126, .7152, .0722);\n\tfloat3 adjacentLight = 0;"},
	// Only the shadow ray and transmission of each direct sample: giLightVisibility (ptgi_emitters.metal) returns unit
	// transmission at its entry. Its whole signature is matched, so a changed one fails the ablation rather than missing it.
	{"visibility",
	 "static float3 giLightVisibility(float3 origin, float3 direction, float distance, float core, GiAcceleration scene,\n"
	 "                                 device const GiActorArgs &actors, GiGrid cells, uint side, constant GiAbsorbers &absorbers,\n"
	 "                                 intersection_function_table<triangle_data, instancing> alpha, uint marker, thread uint *actorShadow,\n"
	 "                                 thread GiShadowEdit *edit = nullptr) {\n",
	 "static float3 giLightVisibility(float3 origin, float3 direction, float distance, float core, GiAcceleration scene,\n"
	 "                                 device const GiActorArgs &actors, GiGrid cells, uint side, constant GiAbsorbers &absorbers,\n"
	 "                                 intersection_function_table<triangle_data, instancing> alpha, uint marker, thread uint *actorShadow,\n"
	 "                                 thread GiShadowEdit *edit = nullptr) {\n"
	 "\tif (side < 99999) return 1;\n"},
	// Direct light at every path vertex after the receiver averaged over 16 samples: what is left of a bounce's
	// noise is the choice of its direction (for splitting variance, not timing).
	{"nee16", "result += throughput * giDirectLights(", "for (uint k16 = 0; k16 < 16; k16++) result += (1./16) * throughput * giDirectLights("},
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
// The equality reference also keeps the march where nothing absorbs: the shipped kernel's pipelines without it
// (GI_RAY_NO_ABSORBERS) must return the frames of the full one.
static NSString *fullMarch(NSString *source) {
	NSString *lean = @"if (GI_NO_ABSORBERS || !a.minimum.w) return 1;";
	NSRange r = [source rangeOfString:lean];
	check(r.location != NSNotFound, "giTransmission has the lean pipelines' switch");
	return [source stringByReplacingCharactersInRange:r withString:@"if (!a.minimum.w) return 1;"];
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

// Keep only some terms of the estimate, to split a view's variance by path type. Bit 0 is direct light at the receiver,
// bit 1 + 2b the emission a path's hit b finds (b = 0 is the first hit: the BSDF side of direct light), bit 2 + 2b direct
// light sampled at hit b (b = 0: one bounce). With two bounces, bits 0-1 are direct light, 2-3 the first bounce, 4-5 the second.
static NSString *keepTerms(NSString *source, unsigned mask) {
	static const char *const sites[][2] = {
		{"light += giDirectLights(origin,n,scene,cells,sampler,p,aperture,rng,", "if (GI_NOISE_TERMS & 1u) light += giDirectLights(origin,n,scene,cells,sampler,p,aperture,rng,"},
		{"result += throughput * giHitEmission(", "if (GI_NOISE_TERMS & (2u << (2u*bounce))) result += throughput * giHitEmission("},
		{"result += throughput * giDirectLights(origin, normal,", "if (GI_NOISE_TERMS & (4u << (2u*bounce))) result += throughput * giDirectLights(origin, normal,"},
	};
	for (size_t i = 0; i < sizeof sites / sizeof *sites; i++) {
		NSRange r = [source rangeOfString:@(sites[i][0])];
		check(r.location != NSNotFound, "term site found");
		source = [source stringByReplacingCharactersInRange:r withString:@(sites[i][1])];
	}
	return [NSString stringWithFormat:@"#define GI_NOISE_TERMS %uu\n%@", mask, source];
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
// The bench parameters with the scene's sun: the sunroom's sun is low enough to shine through its doorway.
// Every other scene traces b->p unchanged. (GiParams.dir is not read by the trace or the portal tables:
// the solar donors take the sun from lightDir.)
static GiPixelParams sceneParams(Bench *b, const Scene *scene) {
	GiPixelParams p = b->p;
	if (scene->shape == SUNROOM) {
		simd_float3 sun = simd_normalize(SUNROOM_SUN);
		p.lightDir = (simd_float4){sun.x, sun.y, sun.z, p.lightDir.w};
	}
	return p;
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

static void leanWait(Bench *b, int k, const GiPixelParams *p);
// Side 0 against side 1, ABBA per seed, once every pipeline either side asked for is built.
static void timing(Bench *b, const Scene *scene, int pairs, int bounces, const char *label) {
	load(b, scene);
	GiPixelParams p = b->p;
	p.control.y = bounces;
	for (int i = 0; i < 16; i++) frame(b, i & 1, 1000 + i, &p);
	for (int k = 0; k < 2; k++) leanWait(b, k, &p);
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

// Noise against light count. A many-path reference (GI_NOISE_REF frames of 8 paths, every switch
// clear) gives each texel's expected light; each GI_TRY mask in GI_NOISE_TRY then traces `frames`
// consecutive one-path frames from a reset (the light memory learns across them; the first
// GI_NOISE_WARM are left out). Per texel: the temporal variance of the raw luminance and the mean
// square error against the reference, over texels the reference lights; the image mean in
// GI_NOISE_BATCHES batches against the reference's, with standard errors; and the trace stage's
// GPU time (GI_STAGE_TIMES' stamps, median). "Equal time" scales the variance by the time ratio:
// noise at equal time = variance x trace time against the mask-0 line of the same scene.
// rawMean: with NoiseConfig.rawToo, when the filtered image is judged, the raw image's mean over the same frames and texels.
typedef struct { double relNoise, relRmse, mean, error, traceMs, efficiency, blockNoise, blotch8, blotch16, rawMean; } NoiseResult;
static int noiseSide; // the bench side the noise runs trace
static int readStageTimes(float *v) {
	int got = 0;
	for (int tries = 0; tries < 2000 && (got = mc_gi_timing_read(v, GI_TIMING_VALUES)) == 0; tries++) usleep(100);
	return got;
}
static float *luminance(Enc *e, id<MTLTexture> t, int *count) {
	float *v = pixels(e, t);
	int n = (int)(t.width * t.height);
	for (int i = 0; i < n; i++) v[i] = .2126f * v[4 * i] + .7152f * v[4 * i + 1] + .0722f * v[4 * i + 2];
	*count = n;
	return v;
}
// Correlation metrics of a measured run (NULL for the reference runs). block_noise: per texel, the variance of the
// means of consecutive blocks of `block` judged frames, times `block`. blotch: per frame and per SxS box of the trace
// grid whose texels are all lit, the box mean of the frame minus that of the reference (S = 8, 16).
typedef struct {
	int block, w, h;
	double *blockAcc, *blockSum, *blockSquare; // per texel: the current block's sum, sums of block means and their squares
	int *boxes[2], boxCount[2];                 // first texel of each fully lit box
	double *refBox[2], blotch[2];               // the reference's box means; sum of squared box differences
} NoiseExtra;
static const int BLOTCH_SIZE[2] = {8, 16};
// One run of frames from a reset: per-texel sums, batch means over the lit mask, trace times.
// With reset > 0 the history restarts every `reset` frames and each sample is the last frame before a restart.
// What moves during a noise run, for checks under motion (every run of a noiseScene call moves alike, the reference too).
// pan: the camera rises and sinks by this many blocks in a triangle wave of 64 frames, so every receiver changes each
// frame while a vertical edge keeps its columns. As in the game the camera stays the origin of the positions: the grid
// moves against it, and the previous view lies the camera's step away, so the filter follows each receiver. untold
// leaves the previous view where it was: the filter then takes the view for still while the scene slides under it,
// which no camera does (panMeans shows what that costs). mob: an entity, a quad one block wide and two high, walks along the
// daylit room's +X wall past the doorway and back in 64 frames, in the sunlight's way while it passes.
typedef struct { float p[3]; uint8_t color[4]; float uv[2]; } NoiseMobVertex;
static struct { float pan; bool mob, untold; id<MTLBuffer> vertices; id<MTLTexture> skin; } noiseMotion;
static void noiseMove(Bench *b, GiPixelParams *p, const GiPixelParams *base, int f) {
	int k = f % 64;
	float t = (k < 32 ? k : 64 - k) / 32.f;
	if (noiseMotion.pan > 0) {
		int before = f > 0 ? (f - 1) % 64 : 0;
		simd_float4x4 step = matrix_identity_float4x4;
		step.columns[3].y = noiseMotion.pan * (t - (before < 32 ? before : 64 - before) / 32.f);
		p->grid.y = base->grid.y - noiseMotion.pan * t;
		p->prevViewProj = noiseMotion.untold ? base->prevViewProj : simd_mul(base->prevViewProj, step);
	}
	if (!noiseMotion.mob) return;
	if (!noiseMotion.vertices) {
		noiseMotion.vertices = [b->ctx.device newBufferWithLength:4 * sizeof(NoiseMobVertex) options:MTLResourceStorageModeShared];
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2 height:1 mipmapped:NO];
		td.storageMode = MTLStorageModeShared;
		td.usage = MTLTextureUsageShaderRead;
		noiseMotion.skin = [b->ctx.device newTextureWithDescriptor:td];
		uint8_t pixels[8] = {200, 160, 120, 255, 200, 160, 120, 255};
		[noiseMotion.skin replaceRegion:MTLRegionMake2D(0, 0, 2, 1) mipmapLevel:0 withBytes:pixels bytesPerRow:8];
	}
	// Camera-relative positions, as the game records entity draws.
	float z = 7.5f + 5 * t;
	const float corners[4][3] = {{14.5f, 7, z}, {14.5f, 7, z + 1}, {14.5f, 9, z + 1}, {14.5f, 9, z}};
	NoiseMobVertex *v = noiseMotion.vertices.contents;
	for (int c = 0; c < 4; c++)
		v[c] = (NoiseMobVertex){{corners[c][0] + p->grid.x, corners[c][1] + p->grid.y, corners[c][2] + p->grid.z}, {255, 255, 255, 255}, {c == 1 || c == 2, c >= 2}};
	Side *side = b->side + noiseSide;
	check(mc_gipixel_actor_begin(side->s, 1), "entity geometry for the noise run");
	check(mc_gipixel_actor_record(side->s, noiseMotion.vertices, 0, 1, sizeof(NoiseMobVertex), 16, 12, noiseMotion.skin, .1f), "entity draw for the noise run");
}
static void noiseRun(Bench *b, GiPixelParams p, uint32_t seed, int warm, int frames, int batches, const uint8_t *lit,
                     double *sum, double *square, double *err2, const float *reference, double *batchMeans, double *traceMs, int reset,
                     NoiseExtra *x, double *rawMean) {
	int perBatch = frames / batches, step = reset > 0 ? reset : 1, timed = 0;
	double *times = calloc((size_t)frames * step, sizeof(double));
	const GiPixelParams base = p;
	for (int f = 0; f < warm + frames * step; f++) {
		@autoreleasepool {
			noiseMove(b, &p, &base, f);
			p.control.z = seed + f;
			p.control.w = f == 0 || (reset > 0 && f >= warm && (f - warm) % step == 0);
			if (traceMs) { mc_gi_timing_enable(0); mc_gi_timing_enable(1); }
			Side *t = b->side + noiseSide;
			check(mc_gipixel_resolve(t->s, b->g, &b->enc, t->scene, t->depth, &p) >= 1, "noise resolve");
			finish(&b->enc);
			float v[GI_TIMING_VALUES];
			if (traceMs && f >= warm) {
				check(readStageTimes(v) > 0, "a timed frame reports its stage times");
				times[timed++] = v[GI_TIMING_TRACE];
			}
			if (f < warm || (f - warm) % step != step - 1) continue;
			int n;
			float *l = luminance(&b->enc, p.settings.z > .5f ? t->s->output : t->s->raw, &n);
			float *unfiltered = rawMean && lit && p.settings.z > .5f ? luminance(&b->enc, t->s->raw, &n) : NULL;
			double frameMean = 0, frameRaw = 0;
			int counted = 0;
			for (int i = 0; i < n; i++) {
				if (sum) sum[i] += l[i];
				if (square) square[i] += (double)l[i] * l[i];
				if (reference) { double d = l[i] - reference[i]; err2[i] += d * d; }
				if (lit && lit[i]) { frameMean += l[i]; counted++; if (unfiltered) frameRaw += unfiltered[i]; }
			}
			if (unfiltered) *rawMean += frameRaw / counted / frames;
			free(unfiltered);
			int sample = (f - warm) / step, batch = sample / perBatch;
			if (lit && batch < batches) batchMeans[batch] += frameMean / counted / perBatch;
			if (x) {
				for (int i = 0; i < n; i++) x->blockAcc[i] += l[i];
				if (sample % x->block == x->block - 1)
					for (int i = 0; i < n; i++) {
						double m = x->blockAcc[i] / x->block;
						x->blockSum[i] += m; x->blockSquare[i] += m * m; x->blockAcc[i] = 0;
					}
				for (int k = 0; k < 2; k++) {
					int size = BLOTCH_SIZE[k];
					for (int j = 0; j < x->boxCount[k]; j++) {
						double box = 0;
						for (int v = 0; v < size; v++)
							for (int u = 0; u < size; u++) box += l[x->boxes[k][j] + v * x->w + u];
						double d = box / (size * size) - x->refBox[k][j];
						x->blotch[k] += d * d;
					}
				}
			}
			free(l);
		}
	}
	if (traceMs) *traceMs = quantile(times, timed, .5);
	free(times);
}
// One timed frame starts the clock calibration, which needs 20 ms between its two samples.
static void timingStart(Bench *b, GiPixelParams p) {
	mc_gi_timing_enable(1);
	p.control.w = 1;
	Side *t = b->side + noiseSide;
	check(mc_gipixel_resolve(t->s, b->g, &b->enc, t->scene, t->depth, &p) >= 1, "first timed resolve");
	finish(&b->enc);
	usleep(30000);
}
static void noiseBatches(const double *means, int batches, double *mean, double *error) {
	double s = 0, q = 0;
	for (int i = 0; i < batches; i++) { s += means[i]; q += means[i] * means[i]; }
	*mean = s / batches;
	*error = sqrt(fmax(q / batches - *mean * *mean, 0) / (batches - 1));
}
typedef struct {
	int warm, refFrames, batches, frames, reset, side;
	uint32_t bounces;
	float filter;
	const char *masks;
	bool quiet;
	float stripLow, stripHigh; // judge only the columns from stripLow to stripHigh of the width (both 0: all of it)
	float sun;                 // above 0: the guided-sun mode (sun.w), as GI_NOISE_SUN
	uint32_t paths;            // whole paths per texel of the measured runs (0: one), as GI_NOISE_PATHS
	bool rawToo;               // a filtered run also reads the raw image: its mean over the same frames and texels (rawMean)
} NoiseConfig;
static NoiseConfig noiseConfig(int frames) {
	NoiseConfig c = {getenv("GI_NOISE_WARM") ? atoi(getenv("GI_NOISE_WARM")) : 16, getenv("GI_NOISE_REF") ? atoi(getenv("GI_NOISE_REF")) : 256,
	                     getenv("GI_NOISE_BATCHES") ? atoi(getenv("GI_NOISE_BATCHES")) : 16, frames,
	                     getenv("GI_NOISE_RESET") ? atoi(getenv("GI_NOISE_RESET")) : 0, 0,
	                     getenv("GI_NOISE_BOUNCES") ? (uint32_t)atoi(getenv("GI_NOISE_BOUNCES")) : 2,
	                     getenv("GI_NOISE_FILTER") ? (float)atof(getenv("GI_NOISE_FILTER")) : 0,
	                     getenv("GI_NOISE_TRY") ? getenv("GI_NOISE_TRY") : "0 1"};
	// GI_NOISE_STRIP=<low>,<high>: judge only those columns, as fractions of the width.
	if (getenv("GI_NOISE_STRIP")) sscanf(getenv("GI_NOISE_STRIP"), "%f,%f", &c.stripLow, &c.stripHigh);
	// GI_NOISE_PATHS=<n>: the measured runs trace n whole paths per texel (1 to 7) instead of one.
	if (getenv("GI_NOISE_PATHS")) c.paths = (uint32_t)atoi(getenv("GI_NOISE_PATHS"));
	return c;
}
// Returns the number of masks measured; out[k] and refOut hold the results.
static int noiseScene(Bench *b, const Scene *scene, NoiseConfig c, NoiseResult *out, NoiseResult *refOut) {
	load(b, scene);
	noiseSide = c.side;
	Side *t = b->side + c.side;
	int n = t->s->w * t->s->h, measured = 0;
	GiPixelParams p = sceneParams(b, scene);
	p.control.y = c.bounces;
	timedVariant(&p);
	// GI_NOISE_SUN=<mode>: the guided-sun mode (sun.w; 6 is the game's by day). GI_NOISE_NOSUN=1: no sunlight at all.
	if (getenv("GI_NOISE_SUN")) p.sun.w = (float)atof(getenv("GI_NOISE_SUN"));
	if (c.sun > 0) p.sun.w = c.sun;
	if (getenv("GI_NOISE_NOSUN") && atoi(getenv("GI_NOISE_NOSUN"))) p.sun.xyz = 0;
	uint32_t pathBits = p.control.x & 0x00ffffffu & ~15u;
	// filter: judge the filtered image instead of the raw one (settings.z 2: the compute filter).
	if (c.filter > 0) p.settings.z = c.filter;
	// The reference: 8 paths a frame, every switch clear, on sequences no measured run uses.
	p.control.x = pathBits | 8;
	double *refSum = calloc(n, sizeof(double)), *refBatch = calloc(c.batches, sizeof(double));
	noiseRun(b, p, 5000000, 0, c.refFrames, 1, NULL, refSum, NULL, NULL, NULL, NULL, NULL, 0, NULL, NULL);
	float *reference = calloc(n, sizeof(float));
	double level = 0;
	for (int i = 0; i < n; i++) { reference[i] = (float)(refSum[i] / c.refFrames); level += reference[i] / n; }
	// Texels the reference lights (the view also holds the floor's inside, which no light reaches); in a strip, every
	// texel any light reaches, however dim.
	uint8_t *lit = calloc(n, 1);
	int litCount = 0;
	double litLevel = 0;
	for (int i = 0; i < n; i++)
		if (c.stripHigh > c.stripLow ? reference[i] > 0 && i % t->s->w >= c.stripLow * t->s->w && i % t->s->w < c.stripHigh * t->s->w : reference[i] > .02 * level) {
			lit[i] = 1; litCount++; litLevel += reference[i];
		}
	litLevel /= litCount;
	// The reference's own image mean in batches, from a second set of sequences.
	noiseRun(b, p, 6000000, 0, c.refFrames, c.batches, lit, NULL, NULL, NULL, NULL, refBatch, NULL, 0, NULL, NULL);
	double refMean, refError;
	noiseBatches(refBatch, c.batches, &refMean, &refError);
	if (refOut) *refOut = (NoiseResult){0, 0, refMean, refError};
	if (!c.quiet)
		printf("MANY_NOISE_REF scene=%s lights=%u area=%u trace=%dx%d bounces=%u frames=%dx8 lit=%d mean=%.6f standard_error=%.6f\n",
		       scene->name, b->g->current.lightCount, b->g->current.areaLightCount, t->s->w, t->s->h, c.bounces,
		       c.refFrames, litCount, refMean, refError);
	// GI_NOISE_BLOCK=<B> (16): the block length of block_noise; frames must be a multiple of it.
	NoiseExtra x = {getenv("GI_NOISE_BLOCK") ? atoi(getenv("GI_NOISE_BLOCK")) : 16, t->s->w, t->s->h};
	// The quiet callers (the switches' checks) may run frame counts that do not divide; they then get none of it.
	bool extra = x.block >= 1 && c.frames % x.block == 0 && c.frames / x.block >= 2;
	check(c.quiet || extra, "noise frames are a multiple of GI_NOISE_BLOCK, two blocks or more");
	check(x.w * x.h == n, "the judged image is the trace grid");
	for (int k = 0; k < 2; k++) {
		int size = BLOTCH_SIZE[k];
		x.boxes[k] = calloc((size_t)(x.w / size) * (x.h / size) + 1, sizeof(int));
		x.refBox[k] = calloc((size_t)(x.w / size) * (x.h / size) + 1, sizeof(double));
		for (int by = 0; by + size <= x.h; by += size)
			for (int bx = 0; bx + size <= x.w; bx += size) {
				bool all = true;
				double box = 0;
				for (int v = 0; v < size; v++)
					for (int u = 0; u < size; u++) {
						int i = (by + v) * x.w + bx + u;
						all &= lit[i] != 0;
						box += reference[i];
					}
				if (!all) continue;
				x.boxes[k][x.boxCount[k]] = by * x.w + bx;
				x.refBox[k][x.boxCount[k]++] = box / (size * size);
			}
	}
	x.blockAcc = calloc(n, sizeof(double)); x.blockSum = calloc(n, sizeof(double)); x.blockSquare = calloc(n, sizeof(double));
	double baseEfficiency = 0;
	timingStart(b, p);
	for (const char *cursor = c.masks; *cursor;) {
		if (*cursor < '0' || *cursor > '9') { cursor++; continue; } // masks are separated by spaces or commas
		char *end;
		long mask = strtol(cursor, &end, 10);
		if (end == cursor) break;
		cursor = end;
		// A mask's low byte is the GI_TRY byte; bits from 8 up are control bits as they stand (16384: bit 14).
		p.control.x = pathBits | (c.paths ? MIN(c.paths, 7u) : 1u) | (uint32_t)(mask & 255) << 24 | ((uint32_t)mask & 0x00ffff00u);
		double *sum = calloc(n, sizeof(double)), *square = calloc(n, sizeof(double)), *err2 = calloc(n, sizeof(double));
		double *batch = calloc(c.batches, sizeof(double)), traceMs = 0;
		// reset k: judge the k-th frame after a reset, as after a camera cut or on newly revealed surfaces.
		// Every mask traces the same sequences.
		memset(x.blockAcc, 0, n * sizeof(double)); memset(x.blockSum, 0, n * sizeof(double)); memset(x.blockSquare, 0, n * sizeof(double));
		x.blotch[0] = x.blotch[1] = 0;
		double rawMean = 0;
		noiseRun(b, p, 7000000, c.warm, c.frames, c.batches, lit, sum, square, err2, reference, batch, &traceMs, c.reset, extra ? &x : NULL, c.rawToo ? &rawMean : NULL);
		double var = 0, mse = 0, blockVar = 0;
		int blocks = extra ? c.frames / x.block : 2;
		for (int i = 0; i < n; i++) {
			if (!lit[i]) continue;
			double m = sum[i] / c.frames;
			var += fmax(square[i] / c.frames - m * m, 0) * c.frames / (c.frames - 1);
			mse += err2[i] / c.frames;
			double bm = x.blockSum[i] / blocks;
			blockVar += fmax(x.blockSquare[i] / blocks - bm * bm, 0) * blocks / (blocks - 1) * x.block;
		}
		var /= litCount; mse /= litCount; blockVar /= litCount;
		double blotch[2];
		for (int k = 0; k < 2; k++) blotch[k] = x.boxCount[k] ? sqrt(x.blotch[k] / ((double)c.frames * x.boxCount[k])) / litLevel : NAN;
		NoiseResult r = {sqrt(var) / litLevel, sqrt(mse) / litLevel};
		r.blockNoise = sqrt(blockVar) / litLevel; r.blotch8 = blotch[0]; r.blotch16 = blotch[1]; r.rawMean = rawMean;
		noiseBatches(batch, c.batches, &r.mean, &r.error);
		r.traceMs = traceMs;
		r.efficiency = var * traceMs;
		if (!mask || !baseEfficiency) baseEfficiency = r.efficiency;
		double z = (r.mean - refMean) / fmax(sqrt(r.error * r.error + refError * refError), 1e-30);
		if (!c.quiet)
			printf("MANY_NOISE scene=%s lights=%u try=%ld rel_noise=%.4f rel_rmse=%.4f mean=%.6f difference=%+.4f z=%+.2f trace_ms=%.3f "
			       "var_x_time=%.4g equal_time_noise=%.3f lit=%d variance_sum=%.5g block_noise=%.4f block=%d blotch8=%.5f blotch16=%.5f "
			       "boxes8=%d boxes16=%d sun_mode=%g portals=%u traced=0x%x\n",
			       scene->name, b->g->current.lightCount, mask, r.relNoise, r.relRmse, r.mean, r.mean / refMean - 1, z, r.traceMs,
			       r.efficiency, sqrt(r.efficiency / baseEfficiency), litCount, var * litCount, sqrt(blockVar) / litLevel, x.block,
			       blotch[0], blotch[1], x.boxCount[0], x.boxCount[1], p.sun.w, b->g->current.portalCount, (uint32_t)t->s->tracedFlags);
		if (out) out[measured] = r;
		measured++;
		free(sum); free(square); free(err2); free(batch);
	}
	mc_gi_timing_enable(0);
	for (int k = 0; k < 2; k++) { free(x.boxes[k]); free(x.refBox[k]); }
	free(x.blockAcc); free(x.blockSum); free(x.blockSquare);
	free(refSum); free(refBatch); free(reference); free(lit);
	noiseSide = 0;
	return measured;
}
// The many-light switch (GI_TRY_MANY_LIGHTS, mcopt.shade.ptgi.test.manyLights, mask 2), as run.sh runs it.
// Means: with the switch, the raw image mean equals the one without it at every light count, in batches with
// standard errors. Noise: the receiver's direct light (the part the switch changes) and the whole image of the
// glowing-ceiling room are less noisy by at least the stated margin once the variance is scaled by the switch's
// cost, measured apart and fixed here (MANY_TIME_RATIO): a run shares the GPU, so its own times only print.
// Removal: a lamp switched off stops contributing to the raw trace on the first frame of the new scene, and
// the filtered image follows exactly as fast as without the switch.
enum { MANY_TRY = 2 };
static const double MANY_TIME_RATIO = 1.40; // trace time with the switch over without, the most found (OPTIMIZATION_LOG.md, "Many lights")
static void manyMeans(Bench *b) {
	static const char *names[] = {"room-point-4", "room-point-16", "room-point-64", "room-point-256", "room-area-4", "room-area-16",
	                              "room-area-64", "room-area-256", "lava-small", "lava", "lava-shore", "torches"};
	for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
		NoiseConfig c = {.warm = 8, .refFrames = 8, .batches = 16, .frames = 256, .bounces = 2, .masks = "0 2", .quiet = true};
		NoiseResult r[2];
		check(noiseScene(b, findScene(names[i]), c, r, NULL) == 2, "two masks measured");
		double difference = r[1].mean / r[0].mean - 1, error = sqrt(r[0].error * r[0].error + r[1].error * r[1].error) / r[0].mean;
		printf("MANY_MEAN %-15s lights=%u off=%.6f on=%.6f difference=%+.4f standard_error=%.4f noise off=%.3f on=%.3f\n", names[i],
		       b->g->current.lightCount, r[0].mean, r[1].mean, difference, error, r[0].relNoise, r[1].relNoise);
		check(fabs(difference) < 4 * error + .002, "the many-light switch changes the expected light");
	}
}
// side 1 traces the receiver's direct light alone (the direct-only ablation).
static void manyNoise(Bench *b) {
	typedef struct { const char *scene; int side; double most; } Case;
	// most: the largest noise at equal time allowed, against 1 without the switch. Measured (README) with margin.
	// Torches: the hall's lamps are mostly nominated as local points, which the switch leaves alone; it must cost no
	// more noise there than its time.
	static const Case cases[] = {{"room-point-64", 1, .80}, {"room-area-256", 1, .70}, {"lava", 1, .75}, {"lava-shore", 1, .85},
	                             {"torches", 1, 1.25}, {"room-area-256", 0, .95}};
	for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
		NoiseConfig c = {.warm = 8, .refFrames = 32, .batches = 8, .frames = 128, .bounces = 2, .masks = "0 2", .side = cases[i].side, .quiet = true};
		NoiseResult r[2];
		check(noiseScene(b, findScene(cases[i].scene), c, r, NULL) == 2, "two masks measured");
		double variance = r[1].relNoise * r[1].relNoise / (r[0].relNoise * r[0].relNoise);
		double equalTime = sqrt(variance * MANY_TIME_RATIO);
		printf("MANY_NOISE_CHECK %-13s %s noise off=%.4f on=%.4f variance_ratio=%.3f equal_time_noise=%.3f (at %.2fx the time; this run's own "
		       "trace %.3f -> %.3f ms) most=%.2f\n", cases[i].scene, cases[i].side ? "direct" : "image ", r[0].relNoise, r[1].relNoise, variance,
		       equalTime, MANY_TIME_RATIO, r[0].traceMs, r[1].traceMs, cases[i].most);
		check(equalTime <= cases[i].most, "the many-light switch lowers noise at equal time by the stated margin");
	}
}
// The mean of the lit wall in one frame of side 0.
static double manyWallMean(Bench *b, GiPixelParams *p, bool filtered) {
	Side *t = b->side;
	check(mc_gipixel_resolve(t->s, b->g, &b->enc, t->scene, t->depth, p) >= 1, "removal resolve");
	finish(&b->enc);
	int n;
	float *l = luminance(&b->enc, filtered ? t->s->output : t->s->raw, &n);
	double sum = 0;
	int counted = 0;
	// The wall above the floor in the middle of the view (rows of the upper half).
	for (int y = t->s->h / 8; y < t->s->h / 2; y++)
		for (int x = t->s->w / 4; x < t->s->w * 3 / 4; x++) { sum += l[x + y * t->s->w]; counted++; }
	free(l);
	return sum / counted;
}
static void manyRemoval(Bench *b) {
	const Scene *scene = findScene("room-point-16");
	enum { BEFORE = 32, AFTER = 12, RUNS = 24 };
	GiParams gp = {.dir = {0, 1, 0, 0}, .sun = {4, 4, 4, 0}, .sky = {.2, .25, .4, 0}, .info = {SIDE, 0, 0, 0}};
	for (int filtered = 0; filtered < 2; filtered++) {
		// Per frame after the edit: the wall's mean with the switch off and on, and in a run started in the edited scene.
		double after[2][AFTER] = {}, fresh = 0, before = 0;
		for (int run = 0; run < RUNS; run++)
			for (int on = 0; on < 3; on++) {
				GiPixelParams p = b->p;
				p.control.y = 2;
				p.settings.z = filtered ? 2 : 0;
				p.control.x = 1 | (on == 1 ? MANY_TRY << 24 : 0);
				build(b->cells, scene);
				// The lamp nearest the view, at (2, 16, 8), and its neighbour on the grid, at (19, 16, 8).
				bool edited = on == 2;
				for (int k = 0; k < 2; k++)
					if (edited) memset(b->cells[giIndex(k ? 19 : 2, 16, 8, SIDE)].emission, 0, sizeof b->cells->emission);
				publish(b->g, b->cells, &gp);
				uint32_t seed = 9100000 + 1000 * (uint32_t)run;
				for (int f = 0; f < (edited ? AFTER * 4 : BEFORE); f++) {
					@autoreleasepool {
						p.control.z = seed + f;
						p.control.w = f == 0;
						double m = manyWallMean(b, &p, filtered);
						if (edited && f >= AFTER * 2) fresh += m / (AFTER * 2 * RUNS);
						if (!edited && f >= BEFORE - 8) before += m / (8 * 2 * RUNS);
					}
				}
				if (edited) continue;
				for (int k = 0; k < 2; k++) memset(b->cells[giIndex(k ? 19 : 2, 16, 8, SIDE)].emission, 0, sizeof b->cells->emission);
				publish(b->g, b->cells, &gp);
				for (int f = 0; f < AFTER; f++) {
					@autoreleasepool {
						p.control.z = seed + BEFORE + f;
						p.control.w = 0;
						after[on][f] += manyWallMean(b, &p, filtered) / RUNS;
					}
				}
			}
		printf("MANY_REMOVAL %s before=%.5f settled_after=%.5f frames after the edit, off/on:", filtered ? "filtered" : "raw     ", before, fresh);
		for (int f = 0; f < AFTER; f++) printf(" %.4f/%.4f", after[0][f], after[1][f]);
		printf("\n");
		double drop = before - fresh;
		check(drop > .1 * before, "removing the two lamps darkens the wall");
		if (!filtered) {
			// The raw trace: from the first frame of the new scene the switch's wall is at the new level, as without it.
			double mean = 0;
			for (int f = 0; f < AFTER; f++) mean += after[1][f] / AFTER;
			printf("MANY_REMOVAL raw: frames 1-%d after the edit with the switch at %.5f, settled %.5f (%.2f%% of the drop left)\n", AFTER, mean, fresh,
			       100 * (mean - fresh) / drop);
			check(fabs(after[1][0] - fresh) < .05 * drop && fabs(mean - fresh) < .02 * drop, "a removed lamp stops contributing on the next frame");
		} else {
			// The filter follows the edit as fast with the switch as without (within 5% of the drop each frame), and is
			// within 10% of the drop of the new level by the twelfth frame.
			for (int f = 0; f < AFTER; f++)
				check(fabs(after[1][f] - after[0][f]) < .05 * drop, "the filtered image follows a removed lamp as fast as without the switch");
			check(fabs(after[1][AFTER - 1] - fresh) < .1 * drop, "the filtered image reaches the new level within twelve frames");
		}
	}
}
// Raw frames with the switch on, hashed: the same in every process (run.sh runs this twice).
static void manyRepeat(Bench *b, const char *file) {
	static const char *names[] = {"room-area-64", "lava", "torches"};
	uint64_t hash = 1469598103934665603ull;
	for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
		load(b, findScene(names[i]));
		GiPixelParams p = b->p;
		p.control.y = 2;
		p.control.x = 1 | MANY_TRY << 24;
		for (int f = 0; f < 8; f++) {
			@autoreleasepool {
				p.control.z = 9500000 + f;
				p.control.w = f == 0;
				check(mc_gipixel_resolve(b->side[0].s, b->g, &b->enc, b->side[0].scene, b->side[0].depth, &p) >= 1, "repeat resolve");
				finish(&b->enc);
				float *v = pixels(&b->enc, b->side[0].s->raw);
				size_t count = 4 * (size_t)b->side[0].s->w * b->side[0].s->h;
				for (size_t k = 0; k < count; k++) {
					uint32_t bits;
					memcpy(&bits, v + k, 4);
					hash = (hash ^ bits) * 1099511628211ull;
				}
				free(v);
			}
		}
	}
	char text[32];
	snprintf(text, sizeof text, "%016llx", (unsigned long long)hash);
	FILE *f = fopen(file, "r");
	if (!f) {
		f = fopen(file, "w");
		check(f != NULL, "hash file written");
		fputs(text, f);
		fclose(f);
		printf("MANY_REPEAT first process: raw frames with the switch hash to %s\n", text);
		return;
	}
	char stored[32] = "";
	check(fgets(stored, sizeof stored, f) != NULL, "hash file read");
	fclose(f);
	printf("MANY_REPEAT second process: %s, first %s\n", text, stored);
	check(!strcmp(text, stored), "the many-light switch gives the same frames in every process");
	printf("PASS the many-light switch repeats across processes\n");
}
// Trace time of two GI_TRY masks on one scene, alternating blocks of frames in ABBA order. Each
// block starts from the frame after the last one of its mask, so memories carry on.
static void maskTiming(Bench *b, const Scene *scene, uint32_t maskA, uint32_t maskB, int blocks) {
	load(b, scene);
	GiPixelParams p = sceneParams(b, scene);
	p.control.y = getenv("GI_NOISE_BOUNCES") ? (uint32_t)atoi(getenv("GI_NOISE_BOUNCES")) : 2;
	timedVariant(&p);
	if (getenv("GI_NOISE_SUN")) p.sun.w = (float)atof(getenv("GI_NOISE_SUN")); // as in noise
	uint32_t pathBits = (p.control.x & 0x00ffffffu & ~15u) | 1;
	const int length = 8, skip = 2;
	timingStart(b, p);
	double *times[2] = {calloc(blocks * length, sizeof(double)), calloc(blocks * length, sizeof(double))};
	int counts[2] = {0, 0};
	uint32_t next[2] = {8000000, 9000000};
	for (int k = 0; k < 2 * blocks; k++) {
		int side = ((k + 1) / 2) & 1; // A B B A A B ...
		uint32_t mask = side ? maskB : maskA; // as in noise: the low byte is the GI_TRY byte, higher bits are control bits
		p.control.x = pathBits | (mask & 255) << 24 | (mask & 0x00ffff00u);
		for (int f = 0; f < length; f++) {
			p.control.z = next[side]++;
			p.control.w = next[side] == (side ? 9000001u : 8000001u);
			mc_gi_timing_enable(0); mc_gi_timing_enable(1);
			check(mc_gipixel_resolve(b->side[0].s, b->g, &b->enc, b->side[0].scene, b->side[0].depth, &p) >= 1, "timed resolve");
			finish(&b->enc);
			float v[GI_TIMING_VALUES];
			check(readStageTimes(v) > 0, "a timed frame reports its stage times");
			if (f >= skip) times[side][counts[side]++] = v[GI_TIMING_TRACE];
		}
	}
	double a = quantile(times[0], counts[0], .5), bb = quantile(times[1], counts[1], .5);
	double a25 = quantile(times[0], counts[0], .25), a75 = quantile(times[0], counts[0], .75);
	double b25 = quantile(times[1], counts[1], .25), b75 = quantile(times[1], counts[1], .75);
	printf("MANY_TIME scene=%s lights=%u trace=%dx%d try_a=%u try_b=%u frames=%d a_ms=%.3f (%.3f..%.3f) b_ms=%.3f (%.3f..%.3f) ratio=%.3f\n",
	       scene->name, b->g->current.lightCount, b->side[0].s->w, b->side[0].s->h, maskA, maskB, counts[0], a, a25, a75, bb, b25, b75,
	       bb / a);
	mc_gi_timing_enable(0);
	free(times[0]); free(times[1]);
}
// Lean pipelines (GI_RAY_NO_ABSORBERS): the default ones are prebuilt with the tracer, any other compiles off the render
// thread while the full one traces. leanSettled: no lean record of this tracer is still compiling.
static bool leanSettled(GiPixel *s) {
	for (GiRayVariant *v = s->variants; v; v = v->next)
		if ((v->flags & GI_RAY_NO_ABSORBERS) && !atomic_load_explicit(&v->ready, memory_order_acquire)) return false;
	return true;
}
static int records(GiPixel *s) {
	int n = 0;
	for (GiRayVariant *v = s->variants; v; v = v->next) n += v->kernel != GI_WATER_KERNEL;
	return n;
}
// Trace side k until every lean pipeline it asked for is built, so that the next frame runs the lean ones.
static void leanWait(Bench *b, int k, const GiPixelParams *p) {
	for (int spin = 0; spin < 600 && !leanSettled(b->side[k].s); spin++) {
		usleep(50000);
		frame(b, k, 90001, p);
	}
	check(leanSettled(b->side[k].s), "lean pipelines finish compiling");
}
// The first glass or water entering a scene, and the last leaving it, switch the variant on the next frame: every frame
// equals the full reference's on its seed, nothing compiles on the render thread at the switch, and the lean
// variant is traced exactly while the published scene has no absorbers.
static void leanSwitch(Bench *b, const Variant *v) {
	const Scene *scene = findScene("cave-torches");
	load(b, scene);
	GiPixelParams p = b->p;
	p.control.x = v->control;
	p.control.y = v->bounces;
	p.settings.z = v->denoise;
	p.sun.w = v->sunMode;
	GiParams gp = {.dir = {0, 1, 0, 0}, .sun = {4, 4, 4, 0}, .sky = {.2, .25, .4, 0}, .info = {SIDE, 0, 0, 0}};
	GiPixel *s = b->side[1].s;
	frame(b, 1, 90001, &p);
	leanWait(b, 1, &p);
	// Step 0: no absorber, 1: a stained glass block, 2: none, 3: a water cell, 4: none.
	int before = records(s), switches = 0;
	long differing = 0;
	double slowest = 0;
	for (int step = 0; step < 5; step++) {
		build(b->cells, scene);
		if (step == 1) medium(b->cells + giIndex(8, 8, 9, SIDE), 1, 0, .1, .9, .3);
		if (step == 3) medium(b->cells + giIndex(12, 7, 13, SIDE), 2, .9f, .6, .12, .08);
		if (step) publish(b->g, b->cells, &gp);
		bool absorbers = step & 1;
		check((b->g->current.absorbers.minimum.w != 0) == absorbers, "the switch scene publishes the intended absorbers");
		for (int f = 0; f < 4; f++) {
			uint32_t seed = 91000 + 8 * step + f;
			frame(b, 0, seed, &p);
			float *reference = pixels(&b->enc, b->side[0].s->raw);
			double start = NSProcessInfo.processInfo.systemUptime;
			frame(b, 1, seed, &p);
			slowest = fmax(slowest, 1000 * (NSProcessInfo.processInfo.systemUptime - start));			float *shipped = pixels(&b->enc, s->raw);
			for (int i = 0; i < 4 * s->w * s->h; i++) differing += reference[i] != shipped[i];
			free(reference); free(shipped);
			check(((s->tracedFlags & GI_RAY_NO_ABSORBERS) != 0) == !absorbers, "the lean variant is traced exactly while nothing absorbs");
			switches += f == 0 && step;
		}
	}
	int after = records(s);
	printf("FAST_TRACE_LEAN_SWITCH variant=%s switches=%d differing_channels=%ld records=%d->%d slowest_frame_ms=%.2f\n", v->name, switches,
	       differing, before, after, slowest);
	check(differing == 0, "every frame across the switches equals the full pipeline's");
	check(after == before, "switching between lean and full pipelines compiles nothing on the render thread");
}

// Surface light paths (GI_TEST_SURFACE_PATHS, mcopt.shade.ptgi.test.surfacePaths, noise mask 16384), as run.sh runs it with
// GI_SURFACE_PATHS_ONLY=1. Means: with the switch the raw image mean equals the one without it, in batches with standard
// errors, in lava scenes, a glowstone room and the lava lake under torches (where point lights keep next-event estimation
// alone and must lose no light). Noise: the lava lake's per-texel noise at the same paths falls by at least a third, and
// the torch hall's is printed beside it. Identity: in a scene without surface emitters the switch changes no frame and no
// pipeline, so the torch hall's raw frames are the switch-off frames bit for bit; the lava lake's frames trace the
// pipeline with function constant 56 and light paths, and its frames without the switch trace neither.
enum { SURFACE_TRY = 16384 };
static void surfacePathsCheck(Bench *b) {
	static const char *names[] = {"lava-small", "lava", "lava-wide", "lava-shore", "lava-torches", "room-area-64", "torches"};
	for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
		NoiseConfig c = {.warm = 8, .refFrames = 8, .batches = 16, .frames = 256, .bounces = 2, .masks = "0 16384", .quiet = true};
		NoiseResult r[2];
		check(noiseScene(b, findScene(names[i]), c, r, NULL) == 2, "two masks measured");
		uint32_t traced = b->side[0].s->tracedFlags;
		bool surfaces = b->g->current.areaLightCount > 0;
		double difference = r[1].mean / r[0].mean - 1, error = sqrt(r[0].error * r[0].error + r[1].error * r[1].error) / r[0].mean;
		printf("SURFACE_MEAN %-13s lights=%u area=%u off=%.6f on=%.6f difference=%+.4f standard_error=%.4f noise off=%.3f on=%.3f traced=0x%x\n",
		       names[i], b->g->current.lightCount, b->g->current.areaLightCount, r[0].mean, r[1].mean, difference, error, r[0].relNoise,
		       r[1].relNoise, traced);
		check(fabs(difference) < 4 * error + .002, "surface light paths change the expected light");
		check(((traced & GI_RAY_SURFACE_PATHS) != 0) == surfaces && ((traced & GI_RAY_LIGHT_PATHS) != 0) == surfaces,
		      "surface light paths trace their pipeline exactly where the scene has a surface emitter");
	}
	// Noise at the same paths, against the bound the brief set: a third less on the lava lake.
	static const struct { const char *scene; double most; } cases[] = {{"lava", 2. / 3}, {"lava-torches", 1}, {"torches", 1.0001}};
	for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
		NoiseConfig c = {.warm = 8, .refFrames = 32, .batches = 8, .frames = 128, .bounces = 2, .masks = "0 16384", .quiet = true};
		NoiseResult r[2];
		check(noiseScene(b, findScene(cases[i].scene), c, r, NULL) == 2, "two masks measured");
		printf("SURFACE_NOISE %-13s noise off=%.4f on=%.4f ratio=%.3f (this run's trace %.3f -> %.3f ms, shared GPU) most=%.3f\n", cases[i].scene,
		       r[0].relNoise, r[1].relNoise, r[1].relNoise / r[0].relNoise, r[0].traceMs, r[1].traceMs, cases[i].most);
		check(r[1].relNoise <= cases[i].most * r[0].relNoise, "surface light paths lower the noise by the stated margin");
	}
	// Identity where there is nothing to start a subpath from, and the switch-off pipeline where there is.
	static const char *still[] = {"torches", "lava"};
	for (int k = 0; k < 2; k++) {
		load(b, findScene(still[k]));
		long differing = 0;
		uint32_t offFlags = 0, onFlags = 0;
		for (int f = 0; f < 8; f++) {
			GiPixelParams p = b->p;
			p.control.y = 2;
			float *pair[2];
			for (int on = 0; on < 2; on++) {
				p.control.x = 1 | (on ? SURFACE_TRY : 0);
				frame(b, 0, 9600000 + f, &p);
				(on ? &onFlags : &offFlags)[0] |= b->side[0].s->tracedFlags;
				pair[on] = pixels(&b->enc, b->side[0].s->raw);
			}
			for (int i = 0; i < 4 * b->side[0].s->w * b->side[0].s->h; i++) differing += pair[0][i] != pair[1][i];
			free(pair[0]); free(pair[1]);
		}
		printf("SURFACE_IDENTITY %-8s differing_channels=%ld traced off=0x%x on=0x%x\n", still[k], differing, offFlags, onFlags);
		check(!(offFlags & (GI_RAY_SURFACE_PATHS | GI_RAY_LIGHT_PATHS)), "without the switch neither light paths nor constant 56 are traced");
		if (!k) {
			check(differing == 0 && onFlags == offFlags, "without a surface emitter the switch changes no frame and no pipeline");
		} else {
			check(differing > 0 && (onFlags & GI_RAY_SURFACE_PATHS), "with a surface emitter the switch traces its pipeline");
		}
	}
	printf("PASS surface light paths keep the mean, lower the lava lake's noise by a third and leave scenes without surface emitters as they were\n");
}

// Bounce sample reuse (GI_TEST_BOUNCE_RESERVOIRS, mcopt.shade.ptgi.test.bounceReuse, noise mask 1024), as run.sh runs it with
// GI_BOUNCE_REUSE_ONLY=1.
// Identity: before the switch is ever on nothing of it exists; switched on it traces its pipeline and runs its pass; switched
// off again the raw frames are those from before, bit for bit, and its images are gone.
// Means: the raw image mean with the switch equals the one without it, in batches with standard errors, in the four
// measured scenes, behind glass and water, with the game's guided sun, among surface emitters, at two and three paths a
// texel (the path kernel then chooses one of its samples to hand over), and in the room built to
// break it: a partition stands out from the viewed wall, so that receivers either side of it see different halves of
// the room and only one half holds the sunlit patch (the dark side's wall has an eightieth of the lit side's light).
// The partition is 36 trace texels thick here, more than the 24 texels lenders are drawn from, so that room is also
// judged in strips either side of the partition with lenders drawn from 64 texels, which reach across it.
// The kept-reservoir pass (for measurement) is held to the same mean there, six frames after a reset.
// With GI_BOUNCE_BLIND=1 the pass's shadow rays answer "seen" every time, and the step passes only if the strips beside
// the partition then show the error (the dark side several times too bright, the lit side too dark): the negative control.
// Noise: at the same paths the raw frame's per-texel noise falls by the stated margin in the daylit rooms (the doorway
// room with a plain and with the game's guided sun, the glazed house with the guided sun) and the lava
// lake once scaled by the pass's cost (each scene's measured trace-time ratio, in bounceNoise), and is lower in the torch
// hall and outdoors too; the filtered image's error against the reference, eight frames after a reset and on a settled
// view, stays within a stated margin per scene at equal time (below 1 everywhere), and its blotches (16-texel box
// means) are no worse in any of them.
// Motion: under a camera pan and past a walking entity the means are those without the switch (bounceMotion).
// Change: with the doorway of the daylit room closed, and with two lamps of the lamp room removed, the raw wall is at
// its new level on the first frame and the filtered wall follows as fast as without the switch.
enum { BOUNCE_TRY = 1024 };
// The reuse pass with its shadow rays answered "seen" every time, as a reuse that trusted its neighbours would be.
static NSString *bounceBlind(NSString *source) {
	NSString *from = @"if (span < .004) return true;";
	check([source rangeOfString:from].location != NSNotFound, "the reuse pass's shadow ray found");
	return [source stringByReplacingOccurrencesOfString:from withString:@"if (span < 1e9) return true;"];
}
static uint64_t bounceFrames(Bench *b, uint32_t control, uint32_t *flags) {
	uint64_t hash = 1469598103934665603ull;
	GiPixelParams p = b->p;
	p.control.y = 2;
	p.control.x = control;
	for (int f = 0; f < 6; f++) {
		frame(b, 0, 9700000 + f, &p);
		*flags |= b->side[0].s->tracedFlags;
		float *v = pixels(&b->enc, b->side[0].s->raw);
		for (int i = 0; i < 4 * b->side[0].s->w * b->side[0].s->h; i++) {
			uint32_t bits;
			memcpy(&bits, v + i, 4);
			hash = (hash ^ bits) * 1099511628211ull;
		}
		free(v);
	}
	return hash;
}
static void bounceIdentity(Bench *b) {
	static const char *names[] = {"sunroom", "lava", "cave-panes"};
	GiPixel *s = b->side[0].s;
	check(s->reservoirs == NULL, "before the switch is on nothing of bounce sample reuse exists");
	for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
		load(b, findScene(names[i]));
		uint32_t offFlags = 0, onFlags = 0, againFlags = 0;
		uint64_t before = bounceFrames(b, 1, &offFlags);
		check(!s->reservoirs || !s->reservoirs->traced, "without the switch bounce sample reuse holds no image");
		uint64_t passes = mc_gipixel_reservoir_passes(s);
		uint64_t on = bounceFrames(b, 1 | BOUNCE_TRY, &onFlags);
		check(mc_gipixel_reservoir_passes(s) == passes + 6 && s->reservoirs->traced && !s->reservoirs->point[0],
		      "with the switch every frame runs the reuse pass, and keeps nothing between frames");
		passes += 6;
		uint64_t again = bounceFrames(b, 1, &againFlags);
		printf("BOUNCE_IDENTITY %-10s off=%016llx on=%016llx off_again=%016llx traced off=0x%x on=0x%x\n", names[i], before, on, again, offFlags, onFlags);
		check(again == before && againFlags == offFlags && !(offFlags & GI_RAY_RESERVOIRS), "switched off, the frames are those from before the switch was on");
		check(on != before && (onFlags & GI_RAY_RESERVOIRS), "switched on, the path kernel hands its bounce sample to the reuse pass");
		check(mc_gipixel_reservoir_passes(s) == passes && !s->reservoirs->traced, "switched off, the reuse pass does not run and its images are released");
	}
}
static void bounceMeans(Bench *b, bool blind) {
	static const struct { const char *scene; float sun, low, high; int cap, radius, paths; } cases[] = {
		{"sunroom"}, {"sunroom", 6}, {"lava"}, {"torches"}, {"open-unlit"}, {"cave-panes"}, {"house", 6}, {"room-area-64"},
		{"sunroom", .paths = 2}, {"lava", .paths = 3},
		{"sunroom-split"}, {"sunroom-split", 0, 0, 0, 0, 64},
		{"sunroom-split", 0, .25f, .4f, 0, 64}, {"sunroom-split", 0, .4f, .5f, 0, 64}, {"sunroom-split", 0, .65f, .75f, 0, 64}, {"sunroom-split", 0, .75f, .9f, 0, 64},
		{"sunroom-split", 0, 0, 0, 16, 64}, {"sunroom-split", 0, .4f, .5f, 16, 64}, {"sunroom-split", 0, .65f, .75f, 16, 64},
	};
	int caught = 0;
	for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
		bool beside = cases[i].radius && !cases[i].cap && cases[i].low >= .4f && cases[i].high <= .75f;
		if (blind && !beside) continue;
		NoiseConfig c = {.warm = 8, .refFrames = 32, .batches = 16, .frames = 256, .bounces = 2, .masks = "0 1024", .quiet = true,
		                 .stripLow = cases[i].low, .stripHigh = cases[i].high, .sun = cases[i].sun, .paths = cases[i].paths};
		// Kept reservoirs share samples between frames: judge the sixth frame after a reset, so that the batches are independent.
		if (cases[i].cap) { c.reset = 6; c.warm = 0; c.frames = 192; }
		mc_gipixel_reservoir_limits(b->side[0].s, cases[i].cap ? cases[i].cap : -1, cases[i].radius ? cases[i].radius : -1, -1);
		NoiseResult r[2], ref;
		check(noiseScene(b, findScene(cases[i].scene), c, r, &ref) == 2, "two masks measured");
		uint32_t traced = b->side[0].s->tracedFlags;
		double difference = r[1].mean / r[0].mean - 1, error = sqrt(r[0].error * r[0].error + r[1].error * r[1].error) / r[0].mean;
		printf("BOUNCE_MEAN %-13s sun=%g paths=%d strip=%.2f-%.2f kept=%-2d radius=%-2d off=%.6f on=%.6f difference=%+.4f standard_error=%.4f reference=%.6f noise off=%.3f on=%.3f traced=0x%x%s\n",
		       cases[i].scene, cases[i].sun, cases[i].paths ? cases[i].paths : 1, cases[i].low, cases[i].high, cases[i].cap, cases[i].radius ? cases[i].radius : GI_RESERVOIR_DEFAULT_RADIUS,
		       r[0].mean, r[1].mean, difference, error, ref.mean, r[0].relNoise, r[1].relNoise, traced, blind ? " (no shadow rays)" : "");
		if (blind) caught += fabs(difference) > 8 * error + .02;
		else check(fabs(difference) < 4 * error + .002, "bounce sample reuse changes the expected light");
		check(traced & GI_RAY_RESERVOIRS, "the scene traces the reuse pipeline");
	}
	mc_gipixel_reservoir_limits(b->side[0].s, -1, -1, -1);
	if (blind) check(caught == 2, "a reuse without its shadow rays is caught on both sides of the partition");
}
static void bounceNoise(Bench *b) {
	// cost: the trace stage's time with the switch over without it in that scene, as the timing queue measured it alone
	// at the game's 480x300 trace grid (bounce-switch.sh, 4 December 2026, eight lenders, quartiles within 1%: 0.28
	// to 0.38 ms more whatever the scene, so the ratio is largest where the trace is cheapest; the doorway room's is
	// used for both of its suns; the kernel before its lenders were taken one at a time read 1.68, 1.39, 1.43, 1.59
	// and 1.69 in the same run). raw, reset, settled: the most the on-over-off ratio may be once multiplied by the square root of the
	// cost, which is what the same time spent on more paths would reach at 1. raw: per-texel noise of the raw frame;
	// reset and settled: the filtered image's error against the reference eight frames after a reset and on a held
	// view. sun 6 is the game's guided sun by day, which the switch replaces at the texels that reuse.
	// Measured, in the same order as the bounds: 0.54 0.68 0.79, 0.65 0.66 0.70, 0.53 0.56 0.60, 0.60 0.72 0.79,
	// 0.78 0.79 0.83, 0.55 0.85 0.92.
	static const struct { const char *scene; float sun; double cost, raw, reset, settled; } cases[] = {
		{"sunroom", 0, 1.41, .59, .74, .86}, {"sunroom", 6, 1.41, .71, .72, .77}, {"house", 6, 1.20, .58, .62, .66},
		{"lava", 0, 1.24, .66, .78, .86}, {"torches", 0, 1.31, .85, .86, .90}, {"open-unlit", 0, 1.37, .60, .92, .99}};
	for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
		double scale = sqrt(cases[i].cost);
		NoiseResult raw[2], reset[2], settled[2];
		NoiseConfig c = {.warm = 8, .refFrames = 64, .batches = 8, .frames = 128, .bounces = 2, .masks = "0 1024", .quiet = true, .sun = cases[i].sun};
		check(noiseScene(b, findScene(cases[i].scene), c, raw, NULL) == 2, "two masks measured");
		c.filter = 2;
		check(noiseScene(b, findScene(cases[i].scene), c, settled, NULL) == 2, "two masks measured");
		c.reset = 8; c.warm = 0; c.frames = 32;
		check(noiseScene(b, findScene(cases[i].scene), c, reset, NULL) == 2, "two masks measured");
		printf("BOUNCE_NOISE %-10s sun=%g raw noise %.4f -> %.4f (%.3f; block %.4f -> %.4f) | filtered error 8 frames after a reset %.4f -> %.4f (%.3f), "
		       "blotch16 %.5f -> %.5f | settled %.4f -> %.4f (%.3f), blotch16 %.5f -> %.5f | at equal time (cost %.2f) raw %.3f reset %.3f settled %.3f\n",
		       cases[i].scene, cases[i].sun, raw[0].relNoise, raw[1].relNoise, raw[1].relNoise / raw[0].relNoise, raw[0].blockNoise, raw[1].blockNoise,
		       reset[0].relRmse, reset[1].relRmse, reset[1].relRmse / reset[0].relRmse, reset[0].blotch16, reset[1].blotch16,
		       settled[0].relRmse, settled[1].relRmse, settled[1].relRmse / settled[0].relRmse, settled[0].blotch16, settled[1].blotch16, cases[i].cost,
		       scale * raw[1].relNoise / raw[0].relNoise, scale * reset[1].relRmse / reset[0].relRmse, scale * settled[1].relRmse / settled[0].relRmse);
		check(raw[1].relNoise * scale <= cases[i].raw * raw[0].relNoise, "bounce sample reuse lowers the raw noise by the stated margin at equal time");
		check(raw[1].blockNoise * scale <= raw[0].blockNoise, "bounce sample reuse leaves 16-frame means no noisier at equal time");
		check(reset[1].relRmse * scale <= cases[i].reset * reset[0].relRmse, "bounce sample reuse lowers the filtered error after a reset at equal time");
		check(settled[1].relRmse * scale <= cases[i].settled * settled[0].relRmse, "bounce sample reuse keeps a settled view within the stated margin at equal time");
		check(reset[1].blotch16 <= reset[0].blotch16 && settled[1].blotch16 <= 1.05 * settled[0].blotch16, "bounce sample reuse adds no blotches");
	}
}
// The middle of the wall after an edit, frame by frame: closing the daylit room's doorway (door) or removing two lamps.
static void bounceRemoval(Bench *b, bool door) {
	const Scene *scene = findScene(door ? "sunroom" : "room-point-16");
	enum { BEFORE = 40, AFTER = 40, RUNS = 8 };
	GiParams gp = {.dir = {0, 1, 0, 0}, .sun = {4, 4, 4, 0}, .sky = {.2, .25, .4, 0}, .info = {SIDE, 0, 0, 0}};
	for (int filtered = 0; filtered < 2; filtered++) {
		double after[2][AFTER] = {}, fresh = 0, before = 0;
		for (int run = 0; run < RUNS; run++)
			for (int on = 0; on < 3; on++) {
				GiPixelParams p = sceneParams(b, scene);
				p.control.y = 2;
				p.settings.z = filtered ? 2 : 0;
				p.control.x = 1 | (on == 1 ? BOUNCE_TRY : 0);
				bool edited = on == 2;
				for (int state = edited ? 1 : 0; state < 2; state++) {
					build(b->cells, scene);
					if (state) {
						if (door) {
							for (int z = SUNROOM_DOOR_Z0; z <= SUNROOM_DOOR_Z1; z++)
								for (int y = 7; y <= SUNROOM_DOOR_TOP; y++) solid(b->cells + giIndex(15, y, z, SIDE), .8, .8, .8);
						} else {
							for (int k = 0; k < 2; k++) memset(b->cells[giIndex(k ? 19 : 2, 16, 8, SIDE)].emission, 0, sizeof b->cells->emission);
						}
					}
					publish(b->g, b->cells, &gp);
					uint32_t seed = 9800000 + 1000 * (uint32_t)run;
					int frames = edited ? AFTER * 3 : state ? AFTER : BEFORE;
					for (int f = 0; f < frames; f++) {
						@autoreleasepool {
							p.control.z = seed + (state && !edited ? BEFORE : 0) + f;
							p.control.w = f == 0 && (edited || !state);
							double m = manyWallMean(b, &p, filtered);
							if (edited) { if (f >= AFTER * 2) fresh += m / (AFTER * RUNS); }
							else if (!state) { if (f >= BEFORE - 8) before += m / (8 * 2 * RUNS); }
							else after[on][f] += m / RUNS;
						}
					}
				}
			}
		double drop = before - fresh;
		check(drop > .1 * before, "the edit darkens the wall");
		int reached[2] = {AFTER, AFTER};
		for (int on = 0; on < 2; on++)
			for (int f = AFTER - 1; f >= 0 && fabs(after[on][f] - fresh) < .05 * drop; f--) reached[on] = f;
		printf("BOUNCE_REMOVAL %s %s before=%.5f settled_after=%.5f within 5%% of the drop from frame off=%d on=%d; frames 1,2,4,8,16,32 off/on:",
		       door ? "door " : "lamps", filtered ? "filtered" : "raw     ", before, fresh, reached[0] + 1, reached[1] + 1);
		for (int f = 0; f < AFTER; f = f ? 2 * f + 1 : 1) printf(" %.4f/%.4f", after[0][f], after[1][f]);
		printf("\n");
		if (!filtered) {
			double mean = 0;
			for (int f = 0; f < 12; f++) mean += after[1][f] / 12;
			check(fabs(after[1][0] - fresh) < .1 * drop && fabs(mean - fresh) < .02 * drop, "with the switch the raw light is at its new level on the first frame after the edit");
		} else {
			for (int f = 0; f < AFTER; f++)
				check(fabs(after[1][f] - after[0][f]) < .05 * drop, "the filtered image follows the edit as fast with the switch as without");
			check(reached[1] <= reached[0] + 2, "the filtered image reaches its new level as soon with the switch as without");
		}
	}
}
// Under motion. Nothing of the pass outlives a frame, so a moving camera or entity can leave nothing behind; these runs
// hold it to that. A pan: the camera rises and sinks two blocks (about two trace texels a frame here) in the partition
// room, whose partition keeps its columns, with lenders reaching across it; the raw means either side of the partition and
// of the whole view, and the filtered mean of the whole view, must be those without the switch. An entity: a quad the
// size of a mob walks past the daylit room's doorway and back, in the way of the sunlight; the raw and filtered means
// must again agree, the entity must be in the traced structure and must matter to the light.
// A raw row and a filtered row are not to be read against each other: each run counts the texels its own reference
// lights, and the filtered reference lights more of them, more dimly (the filter spreads light into texels no ray
// lights). Under the pan the raw light of the filtered row's texels is 0.0540 where that of the raw row's is 0.0650. A
// filtered row therefore also prints the raw light of its own frames and texels, and the filtered mean must stay
// within 2% of that (measured -0.02% under the pan, +0.05% past the entity): the filter keeps the mean of the light
// while the view moves (panMeans, GI_PAN_MEANS=1, has it by speed).
static void bounceMotion(Bench *b) {
	static const struct { const char *name, *scene; float pan; bool mob; float low, high, filter; int radius; } cases[] = {
		{"pan", "sunroom-split", 2, false, 0, 0, 0, 64}, {"pan", "sunroom-split", 2, false, .4f, .5f, 0, 64}, {"pan", "sunroom-split", 2, false, .65f, .75f, 0, 64},
		{"pan", "sunroom-split", 2, false, 0, 0, 2, 64},
		{"entity", "sunroom", 0, true}, {"entity", "sunroom", 0, true, 0, 0, 2}, {"still", "sunroom"},
	};
	double withMob = 0;
	for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
		// A batch is one whole cycle of the motion (64 frames), so that the batches' spread is the sampling error alone.
		NoiseConfig c = {.warm = 8, .refFrames = 64, .batches = 8, .frames = 512, .bounces = 2, .masks = "0 1024", .quiet = true,
		                 .stripLow = cases[i].low, .stripHigh = cases[i].high, .filter = cases[i].filter, .rawToo = true};
		noiseMotion.pan = cases[i].pan;
		noiseMotion.mob = cases[i].mob;
		if (!cases[i].mob) mc_gipixel_actor_begin(b->side[0].s, 0);
		mc_gipixel_reservoir_limits(b->side[0].s, -1, cases[i].radius ? cases[i].radius : -1, -1);
		NoiseResult r[2], ref;
		check(noiseScene(b, findScene(cases[i].scene), c, r, &ref) == 2, "two masks measured");
		uint32_t traced = b->side[0].s->tracedFlags;
		double difference = r[1].mean / r[0].mean - 1, error = sqrt(r[0].error * r[0].error + r[1].error * r[1].error) / r[0].mean;
		printf("BOUNCE_MOTION %-6s %-13s strip=%.2f-%.2f %s off=%.6f on=%.6f difference=%+.4f standard_error=%.4f traced=0x%x", cases[i].name, cases[i].scene,
		       cases[i].low, cases[i].high, cases[i].filter > 0 ? "filtered" : "raw     ", r[0].mean, r[1].mean, difference, error, traced);
		if (cases[i].filter > 0) {
			printf(" | raw light of the same frames and texels off=%.6f on=%.6f, filtered against it %+.4f %+.4f", r[0].rawMean, r[1].rawMean,
			       r[0].mean / r[0].rawMean - 1, r[1].mean / r[1].rawMean - 1);
			for (int k = 0; k < 2; k++)
				check(fabs(r[k].mean / r[k].rawMean - 1) < .02, "the filter keeps the mean of the light under motion");
		}
		printf("\n");
		// The filter's batches share history, so their spread understates the error: a filtered mean gets 1% besides.
		check(fabs(difference) < 4 * error + (cases[i].filter > 0 ? .01 : .002), "bounce sample reuse changes the expected light under motion");
		check(traced & GI_RAY_RESERVOIRS, "the scene traces the reuse pipeline");
		if (cases[i].mob) {
			check(traced & GI_RAY_ACTORS, "the entity is in the traced structure");
			if (!(cases[i].filter > 0)) withMob = r[0].mean;
		} else if (!strcmp(cases[i].name, "still")) {
			printf("BOUNCE_MOTION the entity takes %.1f%% of the wall's light\n", 100 * (1 - withMob / r[0].mean));
			check(withMob < .97 * r[0].mean, "the entity in the doorway shades the room");
		}
	}
	noiseMotion.pan = 0;
	noiseMotion.mob = false;
	mc_gipixel_reservoir_limits(b->side[0].s, -1, -1, -1);
}
// GI_PAN_MEANS=1: the filter keeps the mean of the light while the camera moves. The partition room under noiseMove's
// pan at 0, 0.5, 1, 2 and 4 trace texels a frame (GI_PAN_SPEEDS; the step's own pan of two blocks is 2.2), one cycle of
// warm-up and four measured. Each frame's raw light, the temporal pass's history (its incident light times
// the albedo guide) and the filtered image are summed per texel and compared over every texel of the grid, over the
// texels the raw light reaches (the filter also spreads light into texels no ray lights, which that count leaves out),
// over the brighter and the darker half of those, and over the texels that are receivers in every frame and in some
// frames only (the guide plane cuts through the floor and the walls, so a moving view takes texels in and out of them).
// The filtered light of the whole grid, and the history's, must be within 1% of the raw light at every speed (measured
// -0.05% to -0.12%, with the detail switch -0.02% to -0.14%).
//   GI_PAN_UNTOLD=1        the previous view stays where it was while the scene moves (noiseMotion.untold): nothing is
//                          asserted. Texels that are receivers in every frame keep their mean; texels that pass through
//                          the solid restart as they come out of it and then hold a running mean of whatever passes
//                          under them, which weighs the frames just after the restart most. The last figures are that
//                          running mean computed here from the raw frames: it gives the filter's loss at 2 and 4
//                          texels a frame (-1.4% and -2.5% of the whole view), and more than the filter loses at 0.5
//                          and 1 (the history's first eight frames also take the neighbours' rays, which lie ahead).
//   GI_PAN_CONTROL=<mask>  bits ORed into the control word (32768: the detail switch)
//   GI_PAN_FILTER=1        MetalFX's denoiser instead of the compute filter: nothing is asserted, and it has no history
//                          to read (that column says -100%); the outlier energy of the raw light is printed
//   GI_PAN_SCENE=<name>    another scene of this file
//   GI_PAN_EXPOSURE=<x>    the exposure MetalFX is told (ShadeGpu[44], 1 by default; the game's is the eye-adapted one)
//   GI_PAN_ENERGY=1        the MetalFX energy test switch (mcopt.shade.ptgi.test.metalfxEnergy)
static double panFiltered[8]; // the filtered light of the whole view against the raw, in percent, per speed of the last run
static int panRuns;
// When set (metalfxEnergyCheck), each measured frame's filtered colour summed per 8x8 block of texels the raw light reaches
// (r, g, b, texels), per speed in turn, and a hash of the raw frames, to compare two runs of the same frames.
enum { PAN_BLOCK = 8 };
static float *panBlocks;
static uint64_t panRawHash;
static void panMeans(Bench *b) {
	const Scene *scene = findScene(getenv("GI_PAN_SCENE") ? getenv("GI_PAN_SCENE") : "sunroom-split");
	load(b, scene);
	noiseSide = 0;
	Side *t = b->side;
	const int n = t->s->w * t->s->h, warm = 64, frames = 256;
	GiPixelParams base = sceneParams(b, scene);
	base.control.y = 2;
	base.control.x = 1 | (getenv("GI_PAN_CONTROL") ? (uint32_t)strtoul(getenv("GI_PAN_CONTROL"), NULL, 0) & 0x00fffff0u : 0);
	base.settings.z = getenv("GI_PAN_FILTER") ? (float)atof(getenv("GI_PAN_FILTER")) : 2;
	((float *)testGpu.contents)[44] = getenv("GI_PAN_EXPOSURE") ? (float)atof(getenv("GI_PAN_EXPOSURE")) : 1;
	mc_gipixel_metalfx_energy(t->s, getenv("GI_PAN_ENERGY") && atoi(getenv("GI_PAN_ENERGY")));
	const bool metalfx = base.settings.z > .5f && base.settings.z < 1.5f;
	panRuns = 0;
	mc_gipixel_actor_begin(t->s, 0);
	const char *speeds = getenv("GI_PAN_SPEEDS") ? getenv("GI_PAN_SPEEDS") : "0 0.5 1 2 4";
	noiseMotion.untold = getenv("GI_PAN_UNTOLD") != NULL;
	noiseMotion.mob = false;
	const bool asserted = !noiseMotion.untold && base.settings.z > 1.5f;
	char *copy = strdup(speeds), *state = NULL;
	for (char *word = strtok_r(copy, " ", &state); word; word = strtok_r(NULL, " ", &state)) {
		// The guide plane lies 9 blocks from the camera (setup): a trace texel there is 2 * 9 / (projection[1][1] * rows)
		// blocks, and the pan travels its blocks in 32 frames.
		const float speed = (float)atof(word);
		noiseMotion.pan = speed * 32 * 2 * 9 / (base.projection.columns[1].y * t->s->h);
		// 0 raw, 1 history, 2 filtered, 3 a plain running mean of the texel's own raw light since it last was no
		// receiver, at most 320 frames long: what the temporal pass keeps of a texel it believes still.
		double *sum[4], age = 0, *model = calloc(n, sizeof(double)), *modelCount = calloc(n, sizeof(double));
		int *receiver = calloc(n, sizeof(int));
		float *rawFrames = metalfx ? calloc((size_t)n * frames, sizeof(float)) : NULL; // for the outlier energy
		for (int k = 0; k < 4; k++) sum[k] = calloc(n, sizeof(double));
		const int bw = (t->s->w + PAN_BLOCK - 1) / PAN_BLOCK, bh = (t->s->h + PAN_BLOCK - 1) / PAN_BLOCK;
		GiPixelParams p = base;
		for (int f = 0; f < warm + frames; f++) @autoreleasepool {
			noiseMove(b, &p, &base, f);
			p.control.z = 7000000u + (uint32_t)f;
			p.control.w = f == 0;
			int method = mc_gipixel_resolve(t->s, b->g, &b->enc, t->scene, t->depth, &p);
			check(method >= 1, "pan resolve");
			check(!metalfx || method == 2, "GI_PAN_FILTER=1 runs MetalFX's denoiser (needs macOS 26 and a device it supports)");
			finish(&b->enc);
			float *raw = pixels(&b->enc, t->s->raw);
			for (int i = 0; i < n; i++) {
				const float *r = raw + 4 * i;
				if (r[3] < .5f) { model[i] = modelCount[i] = 0; continue; }
				modelCount[i] = fmin(modelCount[i] + 1, 320);
				model[i] += (.2126 * r[0] + .7152 * r[1] + .0722 * r[2] - model[i]) / modelCount[i];
				if (f >= warm) { sum[3][i] += model[i]; receiver[i]++; }
			}
			if (f < warm) { free(raw); continue; }
			float *out = pixels(&b->enc, t->s->output), *albedo = pixels(&b->enc, t->s->diffuse);
			float *history = base.settings.z > 1.5f ? pixels(&b->enc, t->s->filter.color[t->s->filter.read]) : NULL;
			if (panBlocks && panRuns < 8) {
				float *blocks = panBlocks + ((size_t)panRuns * frames + (f - warm)) * bw * bh * 4;
				memset(blocks, 0, (size_t)bw * bh * 4 * sizeof(float));
				for (int i = 0; i < n; i++) {
					const float *r = raw + 4 * i, *o = out + 4 * i;
					for (int k = 0; k < 4; k++) panRawHash = (panRawHash ^ *(const uint32_t *)&r[k]) * 1099511628211ull;
					if (r[3] < .5f) continue;
					float *q = blocks + 4 * ((i / t->s->w / PAN_BLOCK) * bw + (i % t->s->w) / PAN_BLOCK);
					for (int k = 0; k < 3; k++) q[k] += fmaxf(o[k], 0);
					q[3] += 1;
				}
			}
			for (int i = 0; i < n; i++) {
				const float *r = raw + 4 * i, *o = out + 4 * i, *a = albedo + 4 * i;
				sum[0][i] += .2126 * r[0] + .7152 * r[1] + .0722 * r[2];
				if (rawFrames) rawFrames[(size_t)(f - warm) * n + i] = .2126 * r[0] + .7152 * r[1] + .0722 * r[2];
				sum[2][i] += .2126 * o[0] + .7152 * o[1] + .0722 * o[2];
				if (history) {
					const float *h = history + 4 * i;
					sum[1][i] += .2126 * h[0] * a[0] + .7152 * h[1] * a[1] + .0722 * h[2] * a[2];
					age += h[3] / n / frames;
				}
			}
			free(raw); free(out); free(albedo); free(history);
		}
		// 0 every texel, 1 those the raw light reaches, 2 and 3 their brighter and darker half, 4 receivers in every
		// frame, 5 receivers in some frames only
		double of[6][4] = {{0}}, level = 0;
		int count[6] = {0};
		for (int i = 0; i < n; i++)
			if (sum[0][i] > 0) level += sum[0][i], count[1]++;
		level /= fmax(count[1], 1);
		for (int i = 0; i < n; i++) {
			const bool in[6] = {true, sum[0][i] > 0, sum[0][i] > 0 && sum[0][i] >= level, sum[0][i] > 0 && sum[0][i] < level,
			                    receiver[i] == frames, receiver[i] > 0 && receiver[i] < frames};
			for (int g = 0; g < 6; g++) {
				if (!in[g]) continue;
				count[g] += g != 1;
				for (int k = 0; k < 4; k++) of[g][k] += sum[k][i];
			}
		}
		// MetalFX: the share of the raw light in samples above ten times their texel's mean (replay's outlier_energy), the
		// rare bright samples whose light that denoiser does not keep
		double outlierEnergy = 0;
		if (rawFrames) {
			double energy = 0, excess = 0;
			for (int i = 0; i < n; i++) {
				const double mean = sum[0][i] / frames;
				if (mean <= 0) continue;
				for (int f = 0; f < frames; f++) {
					const double v = rawFrames[(size_t)f * n + i];
					energy += v;
					if (v > 10 * mean) excess += v - 10 * mean;
				}
			}
			outlierEnergy = excess / fmax(energy, 1e-30);
			free(rawFrames);
		}
		#define PAN_CHANGE(g, k) (of[g][0] > 0 ? 100 * (of[g][k] / of[g][0] - 1) : 0.)
		printf("PAN %s %.1f texels a frame%s: raw %.6f | every texel: after the temporal pass %+.2f%%, filtered %+.2f%% | texels the raw light reaches (%d): %+.2f%% %+.2f%%,"
		       " brighter half %+.2f%% %+.2f%%, darker half %+.2f%% %+.2f%% | receivers in every frame (%d, %.1f%% of the light): %+.2f%% %+.2f%% | receivers in"
		       " some frames (%d, %.1f%%): %+.2f%% %+.2f%% | history %.1f frames",
		       scene->name, speed, noiseMotion.untold ? " (the filter not told)" : "", of[1][0] / fmax(count[1], 1) / frames, PAN_CHANGE(0, 1),
		       PAN_CHANGE(0, 2), count[1], PAN_CHANGE(1, 1), PAN_CHANGE(1, 2), PAN_CHANGE(2, 1), PAN_CHANGE(2, 2), PAN_CHANGE(3, 1), PAN_CHANGE(3, 2), count[4],
		       100 * of[4][0] / of[0][0], PAN_CHANGE(4, 1), PAN_CHANGE(4, 2), count[5], 100 * of[5][0] / of[0][0], PAN_CHANGE(5, 1), PAN_CHANGE(5, 2), age);
		if (metalfx) printf(" | outlier energy %.3f", outlierEnergy);
		if (panRuns < 8) panFiltered[panRuns++] = PAN_CHANGE(0, 2);
		if (noiseMotion.untold)
			printf(" | a running mean of each texel's own raw light: every texel %+.2f%%, receivers in every frame %+.2f%%, in some %+.2f%%", PAN_CHANGE(0, 3),
			       PAN_CHANGE(4, 3), PAN_CHANGE(5, 3));
		printf("\n");
		fflush(stdout);
		if (asserted) {
			check(of[0][0] > 0 && fabs(PAN_CHANGE(0, 2)) < 1, "the filtered light of the whole view is the raw light's while the camera moves");
			check(fabs(PAN_CHANGE(0, 1)) < 1, "the history's light is the raw light's while the camera moves");
		}
		#undef PAN_CHANGE
		for (int k = 0; k < 4; k++) free(sum[k]);
		free(model); free(modelCount); free(receiver);
	}
	free(copy);
	noiseMotion.pan = 0;
	noiseMotion.untold = false;
	if (asserted) printf("PASS the filter keeps the mean of the light under a camera pan of up to 4 trace texels a frame\n");
}
// GI_METALFX_ENERGY_ONLY=1: MetalFX's denoiser keeps the light under the MetalFX energy switch
// (mcopt.shade.ptgi.test.metalfxEnergy, mcgimetalfxenergy.h). A cavern lit by four torches under its ceiling, at the
// exposure of a lamp-lit room at night in the game (2.4): its walls get much of their light as rare bright samples (a
// fifth of the raw light is in samples above ten times their texel's mean; 0.31 in the game's lamp-lit room). Without
// the switch MetalFX returns a fifth less light than was traced, at rest and under a pan of 1 and 4 trace texels a
// frame (measured -20.6%, -20.9% at 4; the game's lamp-lit room -22% held, -27% panning): the step fails if that loss
// is no longer there, as then the case no longer shows the defect. With it the filtered light of the whole view must be
// within 2% of the raw light at every speed (measured -0.06% to -0.15%). Both runs trace the same raw frames (hashed), and
// the switch must change brightness only: per 8x8 block of lit texels, the r and b shares of the filtered colour with it
// may differ from those without it by less than 0.005, over all blocks and over the rows the pan brings into view
// (measured at most 0.00007).
static void metalfxEnergyCheck(Bench *b) {
	setenv("GI_PAN_SCENE", "room-point-4", 0);
	setenv("GI_PAN_EXPOSURE", "2.4", 0);
	setenv("GI_PAN_SPEEDS", "0 1 4", 0);
	setenv("GI_PAN_FILTER", "1", 1);
	double off[8];
	// The two runs trace the same frames (the same seeds, a reset at their start): their filtered colours are compared
	// per 8x8 block, the switch must change brightness only.
	const int w = b->side[0].s->w, h = b->side[0].s->h, bw = (w + PAN_BLOCK - 1) / PAN_BLOCK, bh = (h + PAN_BLOCK - 1) / PAN_BLOCK;
	const size_t perRun = (size_t)8 * 256 * bw * bh * 4;
	float *blocks[2] = {calloc(perRun, sizeof(float)), calloc(perRun, sizeof(float))};
	uint64_t rawHash[2];
	setenv("GI_PAN_ENERGY", "0", 1);
	panBlocks = blocks[0], panRawHash = 1469598103934665603ull;
	panMeans(b);
	rawHash[0] = panRawHash;
	const int runs = panRuns;
	memcpy(off, panFiltered, sizeof off);
	setenv("GI_PAN_ENERGY", "1", 1);
	panBlocks = blocks[1], panRawHash = 1469598103934665603ull;
	panMeans(b);
	rawHash[1] = panRawHash;
	panBlocks = NULL;
	mc_gipixel_metalfx_energy(b->side[0].s, 0);
	check(runs > 0 && panRuns == runs, "both runs measured every speed");
	check(rawHash[0] == rawHash[1], "both runs trace the same raw frames");
	for (int i = 0; i < runs; i++) {
		// Chroma (the r and b shares of r + g + b) of each lit block, with the switch against without; over every block
		// and over the blocks of the top and bottom 32 texel rows, where the vertical pan brings new surfaces into view and
		// a tile has the fewest frames behind it.
		double worst = 0, edgeWorst = 0, gainLow = 1e9, gainHigh = 0;
		for (int f = 0; f < 256; f++)
			for (int k = 0; k < bw * bh; k++) {
				const float *a = blocks[0] + (((size_t)i * 256 + f) * bw * bh + k) * 4, *c = blocks[1] + (((size_t)i * 256 + f) * bw * bh + k) * 4;
				double ta = a[0] + a[1] + a[2], tc = c[0] + c[1] + c[2];
				if (a[3] < PAN_BLOCK * PAN_BLOCK / 2 || ta < 1e-4 * a[3] || tc <= 0) continue;
				double shift = fmax(fabs(a[0] / ta - c[0] / tc), fabs(a[2] / ta - c[2] / tc));
				gainLow = fmin(gainLow, tc / ta), gainHigh = fmax(gainHigh, tc / ta);
				worst = fmax(worst, shift);
				const int by = k / bw;
				if (by * PAN_BLOCK < 32 || (by + 1) * PAN_BLOCK > h - 32) edgeWorst = fmax(edgeWorst, shift);
			}
		printf("METALFX_ENERGY speed %d: filtered against raw %+.2f%% without the switch, %+.2f%% with it; chroma shift per 8x8 block at most"
		       " %.5f (entering rows %.5f), block gain %.3f-%.3f\n", i, off[i], panFiltered[i], worst, edgeWorst, gainLow, gainHigh);
		check(off[i] < -10, "MetalFX loses the light of rare bright samples without the switch (the case shows the defect)");
		check(fabs(panFiltered[i]) < 2, "with the MetalFX energy switch the filtered light is the raw light's within 2%");
		check(worst < .005 && edgeWorst < .005, "the MetalFX energy switch changes brightness only: no block's chroma moves by .005");
	}
	free(blocks[0]);
	free(blocks[1]);
	printf("PASS MetalFX's denoiser keeps the light of a torch-lit cavern under the energy switch, at rest and in motion\n");
}
static void bounceReuseCheck(Bench *b, bool blind) {
	if (blind) {
		bounceMeans(b, true);
		printf("PASS the partition's strips catch a bounce sample reuse that trusts what its neighbours saw\n");
		return;
	}
	// GI_BOUNCE_PART=<identity|means|noise|change|motion> runs one part alone (run.sh runs them all).
	const char *part = getenv("GI_BOUNCE_PART");
	if (part) {
		if (!strcmp(part, "identity")) bounceIdentity(b);
		else if (!strcmp(part, "means")) bounceMeans(b, false);
		else if (!strcmp(part, "noise")) bounceNoise(b);
		else if (!strcmp(part, "change")) { bounceRemoval(b, true); bounceRemoval(b, false); }
		else if (!strcmp(part, "motion")) bounceMotion(b);
		else check(0, "GI_BOUNCE_PART: identity, means, noise, change or motion");
		printf("PASS bounce sample reuse, part %s\n", part);
		return;
	}
	bounceIdentity(b);
	bounceMeans(b, false);
	bounceNoise(b);
	bounceRemoval(b, true);
	bounceRemoval(b, false);
	bounceMotion(b);
	printf("PASS bounce sample reuse keeps the mean in every scene, at a partition, under a pan and past a walking entity, lowers the noise at equal time, follows a closed door and removed lamps as before, and leaves nothing when off\n");
}

// GI_BOUNCE_JUMPS_ONLY=1: the game's flicker meter (ptgi_flicker.metal) on the raw and the filtered image with bounce
// sample reuse off and on, the same frames and seeds for both, held, under a slow pan and across jump cuts.
// The meter's raw jump at a texel is its rise from the frame before over its own running mean (a sixteenth a frame,
// floored at 5% of the frame mean): up100 counts the texels that rise by more than their mean, upE is the light of the
// rises over a quarter of it as a share of all the light. Neither weighs how far a texel rises past the threshold.
// Besides the meter, from the raw frames read back: rms, the rms change of a texel from one frame to the next over the
// mean (the noise of the change, which weighs the size of every jump), and spread, the share of receivers that hold
// light this frame (luminance above 5% of the frame mean).
//   GI_JUMPS_SCENES=<scene[:sun],...>  (default sunroom,sunroom:6,house:6,open-unlit,lava)
//   GI_JUMPS_FRAMES=<n>                measured frames a run (256, after 16)
//   GI_JUMPS_MOTIONS=<still,pan,cut>   which motions
//   GI_JUMPS_FILTERS=<z,...>           settings.z of the runs: 2 the compute filter, 1 MetalFX's denoiser (default 2,1)
//   GI_JUMPS_LENDERS=<n,...>           a lender sweep of the reuse side instead (0 lenders: the texel's own sample alone)
//   GI_JUMPS_ASSERT=0                  print only
typedef struct { double v[GI_FLICKER_VALUES], change2, level, spread, peak; int frames; } JumpTotals;
// motion 0 held, 1 a slow pan (the camera rises and sinks one block in 64 frames, about one trace texel a frame),
// 2 jump cuts (every 32 frames the camera jumps 1.5 blocks up or back, and the history restarts as at a teleport).
static void jumpsRun(Bench *b, const Scene *scene, float sun, uint32_t mask, int motion, float filter, int warm, int frames, JumpTotals *out) {
	*out = (JumpTotals){0};
	Side *t = b->side;
	GiPixel *s = t->s;
	noiseSide = 0;
	mc_gipixel_actor_begin(s, 0);
	GiPixelParams base = sceneParams(b, scene);
	base.control.y = 2;
	base.control.x = 1 | (mask & 255) << 24 | (mask & 0x00ffff00u);
	if (sun > 0) base.sun.w = sun;
	base.settings.z = filter;
	noiseMotion.pan = motion == 1 ? 1 : 0;
	noiseMotion.mob = false;
	mc_gipixel_flicker_configure(s, 1, 0);
	const int n = t->s->w * t->s->h; // the trace grid
	float *previous = calloc(n, sizeof(float));
	bool havePrevious = false;
	GiPixelParams p = base;
	for (int f = 0; f < warm + frames; f++) @autoreleasepool {
		noiseMove(b, &p, &base, f);
		bool cut = motion == 2 && f > 0 && f % 32 == 0;
		if (motion == 2) p.grid.y = base.grid.y - ((f / 32) % 2 ? 1.5f : 0);
		p.control.z = 8100000u + (uint32_t)f;
		p.control.w = f == 0 || cut;
		check(mc_gipixel_resolve(s, b->g, &b->enc, t->scene, t->depth, &p) >= 1, "jumps resolve");
		finish(&b->enc);
		double v[GI_FLICKER_VALUES] = {0};
		for (int tries = 0; tries < 4000; tries++) {
			check(mc_gipixel_flicker(s, v, GI_FLICKER_VALUES) == GI_FLICKER_VALUES, "flicker meter readback");
			if (v[GI_FLICKER_VALUES - 1] > 0) break;
			usleep(250);
		}
		check(v[GI_FLICKER_VALUES - 1] == 1, "one measured frame per resolve");
		float *raw = pixels(&b->enc, s->raw);
		double sum = 0, change2 = 0;
		int valid = 0, lit = 0;
		for (int i = 0; i < n; i++) {
			const float *r = raw + 4 * i;
			if (r[3] <= 0) continue;
			valid++;
			sum += .2126 * r[0] + .7152 * r[1] + .0722 * r[2];
		}
		double mean = valid ? sum / valid : 0;
		for (int i = 0; i < n; i++) {
			const float *r = raw + 4 * i;
			float L = r[3] > 0 ? .2126f * r[0] + .7152f * r[1] + .0722f * r[2] : -1;
			if (L >= 0 && L > .05 * mean) lit++;
			if (f >= warm && L > out->peak * mean) out->peak = L / fmax(mean, 1e-30);
			if (havePrevious && !cut && L >= 0 && previous[i] >= 0) change2 += (double)(L - previous[i]) * (L - previous[i]);
			previous[i] = L;
		}
		havePrevious = true;
		free(raw);
		if (f < warm) continue;
		for (int i = 0; i < GI_FLICKER_VALUES; i++)
			out->v[i] = i % GI_FLICKER_IMAGE == GI_FLICKER_MAX_JUMP && i < 2 * GI_FLICKER_IMAGE ? fmax(out->v[i], v[i]) : out->v[i] + v[i];
		if (!cut) { out->change2 += change2 / fmax(valid, 1); out->level += mean; out->frames++; }
		out->spread += (double)lit / fmax(valid, 1) / frames;
	}
	mc_gipixel_flicker_configure(s, 0, 0);
	noiseMotion.pan = 0;
	free(previous);
}
// The meter's figures of one image (GI_FLICKER_IMAGE values from k), as ShadePixelGi prints them.
typedef struct { double up25, up50, up100, upE, out8, out32, rise, mean, max; } JumpFigures;
static JumpFigures jumpFigures(const double *v) {
	double valid = fmax(v[GI_FLICKER_VALID], 1), energy = fmax(v[GI_FLICKER_ENERGY], 1e-30), compared = fmax(v[GI_FLICKER_COMPARED], 1);
	return (JumpFigures){v[GI_FLICKER_UP25] / compared, v[GI_FLICKER_UP50] / compared, v[GI_FLICKER_UP100] / compared, v[GI_FLICKER_UP_ENERGY] / energy,
	                     v[GI_FLICKER_OUT8] / valid, v[GI_FLICKER_OUT32] / valid,
	                     // the mean rise of a counted upward jump, in frame means
	                     v[GI_FLICKER_UP25] > 0 ? v[GI_FLICKER_UP_ENERGY] / v[GI_FLICKER_UP25] / (energy / valid) : 0, energy / valid, v[GI_FLICKER_MAX_JUMP]};
}
static void bounceJumps(Bench *b) {
	const char *scenes = getenv("GI_JUMPS_SCENES") ? getenv("GI_JUMPS_SCENES") : "sunroom,sunroom:6,house:6,open-unlit,lava";
	const char *motions = getenv("GI_JUMPS_MOTIONS") ? getenv("GI_JUMPS_MOTIONS") : "still,pan,cut";
	const char *filters = getenv("GI_JUMPS_FILTERS") ? getenv("GI_JUMPS_FILTERS") : "2,1";
	const char *lenderList = getenv("GI_JUMPS_LENDERS");
	const int frames = getenv("GI_JUMPS_FRAMES") ? atoi(getenv("GI_JUMPS_FRAMES")) : 256, warm = 16;
	const bool asserted = !getenv("GI_JUMPS_ASSERT") || atoi(getenv("GI_JUMPS_ASSERT"));
	static const char *motionNames[] = {"still", "pan", "cut"};
	char *sceneCopy = strdup(scenes), *sceneState = NULL;
	for (char *word = strtok_r(sceneCopy, ",", &sceneState); word; word = strtok_r(NULL, ",", &sceneState)) {
		char name[64];
		float sun = 0;
		snprintf(name, sizeof name, "%s", word);
		char *colon = strchr(name, ':');
		if (colon) { *colon = 0; sun = (float)atof(colon + 1); }
		const Scene *scene = findScene(name);
		load(b, scene);
		for (int motion = 0; motion < 3; motion++) {
			if (!strstr(motions, motionNames[motion])) continue;
			char *filterCopy = strdup(filters), *filterState = NULL;
			for (char *fw = strtok_r(filterCopy, ",", &filterState); fw; fw = strtok_r(NULL, ",", &filterState)) {
				float filter = (float)atof(fw);
				// Without a lender sweep: off, then on with the shipped lenders. With one: off, then each lender count.
				char sweep[128];
				snprintf(sweep, sizeof sweep, "%s", lenderList ? lenderList : "8");
				JumpTotals off;
				mc_gipixel_reservoir_limits(b->side[0].s, -1, -1, -1);
				jumpsRun(b, scene, sun, 0, motion, filter, warm, frames, &off);
				JumpFigures offRaw = jumpFigures(off.v + GI_FLICKER_IMAGE), offFiltered = jumpFigures(off.v);
				double offRms = sqrt(off.change2 / fmax(off.frames, 1)) / fmax(off.level / fmax(off.frames, 1), 1e-30);
				char *lenderState = NULL;
				for (char *lw = strtok_r(sweep, ",", &lenderState); lw; lw = strtok_r(NULL, ",", &lenderState)) {
					int lenders = atoi(lw);
					mc_gipixel_reservoir_limits(b->side[0].s, -1, -1, lenderList ? lenders : -1);
					JumpTotals on;
					jumpsRun(b, scene, sun, BOUNCE_TRY, motion, filter, warm, frames, &on);
					JumpFigures onRaw = jumpFigures(on.v + GI_FLICKER_IMAGE), onFiltered = jumpFigures(on.v);
					double onRms = sqrt(on.change2 / fmax(on.frames, 1)) / fmax(on.level / fmax(on.frames, 1), 1e-30);
					printf("BOUNCE_JUMPS %-10s sun=%g %-5s %-7s lenders=%d | filtered up25 %.4f -> %.4f up100 %.4f -> %.4f upE %.4f -> %.4f | raw up25 %.4f -> %.4f"
					       " up50 %.4f -> %.4f up100 %.4f -> %.4f upE %.3f -> %.3f out8 %.4f -> %.4f out32 %.5f -> %.5f max %.3g -> %.3g rise %.2f -> %.2f rms %.3f -> %.3f"
					       " spread %.3f -> %.3f peak %.1f -> %.1f mean %.5f %.5f\n",
					       name, sun, motionNames[motion], filter > 1.5f ? "compute" : "metalfx", lenders, offFiltered.up25, onFiltered.up25, offFiltered.up100,
					       onFiltered.up100, offFiltered.upE, onFiltered.upE, offRaw.up25, onRaw.up25, offRaw.up50, onRaw.up50, offRaw.up100, onRaw.up100,
					       offRaw.upE, onRaw.upE, offRaw.out8, onRaw.out8, offRaw.out32, onRaw.out32, offRaw.max, onRaw.max, offRaw.rise, onRaw.rise, offRms, onRms,
					       off.spread, on.spread, off.peak, on.peak, offRaw.mean, onRaw.mean);
					fflush(stdout);
					if (!asserted || lenderList) continue;
					// The rise of the raw counts is the light of each found sample shared among the texels that borrow it:
					// more texels rise past their own mean, each by less. Bounded with margin over the measured (README).
					check(onRaw.up100 <= 2.6 * offRaw.up100 + .002, "bounce sample reuse at most 2.6 times as many raw texels rising past their mean");
					check(onRaw.upE <= 1.35 * offRaw.upE + .01, "bounce sample reuse at most 1.35 times the raw light in upward jumps");
					check(onRms <= .65 * offRms, "bounce sample reuse cuts the raw frame-to-frame change by over a third");
					check(onRaw.out32 <= .5 * offRaw.out32 + 1e-5, "bounce sample reuse halves the raw outliers");
					// The texel's own sample, when a lender that faced it far better than this texel could not see it, was
					// once multiplied by the ratio of the two: the brightest texels of the daylit room then reached 2.5 times
					// the brightest without the switch, and the largest jump after a cut 2.5 times the largest without.
					check(on.peak <= fmax(2 * off.peak, 10) && onRaw.max <= 1.5 * offRaw.max + 1,
					      "bounce sample reuse makes no texel much brighter than the brightest without it, nor a much larger jump");
					if (filter > 1.5f)
						check(onFiltered.up25 <= offFiltered.up25 + .0002 && onFiltered.up100 <= offFiltered.up100 + .0001,
						      "bounce sample reuse adds no flicker after the compute filter");
					else
						check(onFiltered.up25 <= 1.1 * offFiltered.up25 + .0005 && onFiltered.up100 <= 1.1 * offFiltered.up100 + .0002,
						      "bounce sample reuse adds no flicker after MetalFX's denoiser");
				}
			}
			free(filterCopy);
		}
	}
	free(sceneCopy);
	mc_gipixel_reservoir_limits(b->side[0].s, -1, -1, -1);
	if (asserted && !lenderList)
		printf("PASS bounce sample reuse's extra raw jumps are smaller ones: the raw change and outliers fall, and no filter flickers more\n");
}

int main(int argc, char **argv) {
	@autoreleasepool {
		check(argc > 1, "shader directory argument");
		setvbuf(stdout, NULL, _IOLBF, 0); // a failed check exits without flushing
		NSString *source = fixtureShaders([NSString stringWithUTF8String:argv[1]]);
		Bench b = {};
		if (argc > 2 && !strcmp(argv[2], "noise")) {
			check(argc > 6, "noise <scene[,scene...]> <width> <height> <divisor> [frames]");
			// GI_NOISE_ABLATE=<part> measures a part of the light alone (direct-only: the receiver's direct light).
			// GI_NOISE_CANDIDATES=<n> traces the many-light switch with n proposals instead of the shipped count.
			if (getenv("GI_NOISE_CANDIDATES"))
				source = [source stringByReplacingOccurrencesOfString:@"constant uint GI_MANY_CANDIDATES = 8;"
				                                           withString:[NSString stringWithFormat:@"constant uint GI_MANY_CANDIDATES = %s;", getenv("GI_NOISE_CANDIDATES")]];
			// GI_NOISE_TERMS=<mask> keeps only those terms of the estimate (keepTerms).
			if (getenv("GI_NOISE_TERMS")) source = keepTerms(source, (unsigned)strtoul(getenv("GI_NOISE_TERMS"), NULL, 0));
			// GI_NOISE_FILTER_TAU=<frames>: the compute filter takes its history as count / tau independent samples when it
			// sizes the spatial filter (an experiment for inputs whose frames are correlated, such as reused bounce samples).
			if (getenv("GI_NOISE_FILTER_TAU")) {
				NSString *from = @"float error = sqrt(max(second - mean*mean, 0.) / max(1., count-1));";
				check([source rangeOfString:from].location != NSNotFound, "the filter's error line found");
				source = [source stringByReplacingOccurrencesOfString:from withString:[NSString stringWithFormat:
				    @"float error = sqrt(max(second - mean*mean, 0.) / max(1., (count-1) / %f));", atof(getenv("GI_NOISE_FILTER_TAU"))]];
			}
			// GI_BOUNCE_BLIND=1: bounce sample reuse without its shadow rays (every sample taken as seen): what the checks guard against.
			if (getenv("GI_BOUNCE_BLIND")) source = bounceBlind(source);
			// GI_BOUNCE_TRUST=<expression>: another weight of a lender's sample against the texel's own (GI_RESERVOIR_TRUST).
			if (getenv("GI_BOUNCE_TRUST")) {
				NSString *from = @"const float trust = GI_RESERVOIR_TRUST;";
				check([source rangeOfString:from].location != NSNotFound, "the lenders' trust line found");
				source = [source stringByReplacingOccurrencesOfString:from withString:[NSString stringWithFormat:@"const float trust = %s;", getenv("GI_BOUNCE_TRUST")]];
			}
			setup(&b, getenv("GI_NOISE_ABLATE") ? ablate(source, getenv("GI_NOISE_ABLATE")) : source, nil, atoi(argv[4]), atoi(argv[5]), argv[6]);
			// GI_BOUNCE_CAP=<count>: bounce sample reuse with reservoirs kept between frames, up to that count (0, the default:
			// this frame's samples alone). GI_BOUNCE_RADIUS=<texels>, GI_BOUNCE_LENDERS=<n>: how far and how many texels lend.
			if (getenv("GI_BOUNCE_CAP") || getenv("GI_BOUNCE_RADIUS") || getenv("GI_BOUNCE_LENDERS"))
				mc_gipixel_reservoir_limits(b.side[0].s, getenv("GI_BOUNCE_CAP") ? atoi(getenv("GI_BOUNCE_CAP")) : -1,
				                            getenv("GI_BOUNCE_RADIUS") ? atoi(getenv("GI_BOUNCE_RADIUS")) : -1,
				                            getenv("GI_BOUNCE_LENDERS") ? atoi(getenv("GI_BOUNCE_LENDERS")) : -1);
			char *names = strdup(argv[3]);
			for (char *name = strtok(names, ","); name; name = strtok(NULL, ","))
				noiseScene(&b, findScene(name), noiseConfig(argc > 7 ? atoi(argv[7]) : 256), NULL, NULL);
			free(names);
			return 0;
		}
		if (getenv("GI_SURFACE_PATHS_ONLY")) {
			setup(&b, source, nil, 480, 320, "2");
			surfacePathsCheck(&b);
			return 0;
		}
		if (getenv("GI_METALFX_ENERGY_ONLY")) {
			setup(&b, source, nil, 480, 320, "2");
			metalfxEnergyCheck(&b);
			return 0;
		}
		if (getenv("GI_PAN_MEANS")) {
			setup(&b, source, nil, 480, 320, "2");
			panMeans(&b);
			return 0;
		}
		if (getenv("GI_BOUNCE_JUMPS_ONLY")) {
			setup(&b, source, nil, 480, 320, "2");
			bounceJumps(&b);
			return 0;
		}
		if (getenv("GI_BOUNCE_REUSE_ONLY")) {
			bool blind = getenv("GI_BOUNCE_BLIND") != NULL;
			setup(&b, blind ? bounceBlind(source) : source, nil, 480, 320, "2");
			bounceReuseCheck(&b, blind);
			return 0;
		}
		if (argc > 2 && !strcmp(argv[2], "hashes")) {
			// One hash of the raw frames of every scene and repeatable ray variant, for comparing builds in two processes
			// (the shipped kernel only; light-subpath variants are not repeatable and are left out).
			int width = getenv("GI_FAST_TRACE_WIDTH") ? atoi(getenv("GI_FAST_TRACE_WIDTH")) : 240;
			setup(&b, source, nil, width, width * 2 / 3, "2");
			for (size_t i = 0; i < sizeof scenes / sizeof *scenes; i++) {
				load(&b, scenes + i);
				for (size_t j = 0; j < sizeof variants / sizeof *variants; j++) {
					if (variants[j].stochastic) continue;
					GiPixelParams p = b.p;
					p.control.x = variants[j].control;
					p.control.y = variants[j].bounces;
					p.settings.z = variants[j].denoise;
					p.sun.w = variants[j].sunMode;
					uint64_t hash = 1469598103934665603ull;
					for (int s = 0; s < 2; s++) {
						frame(&b, 0, 70000 + 31 * s + (uint32_t)j, &p);
						float *v = pixels(&b.enc, b.side[0].s->raw);
						size_t count = 4 * (size_t)b.side[0].s->w * b.side[0].s->h;
						for (size_t k = 0; k < count; k++) {
							uint32_t bits;
							memcpy(&bits, v + k, 4);
							hash = (hash ^ bits) * 1099511628211ull;
						}
						free(v);
					}
					printf("FAST_TRACE_HASH scene=%s variant=%s hash=%016llx\n", scenes[i].name, variants[j].name, (unsigned long long)hash);
				}
			}
			return 0;
		}
		if (argc > 2 && !strcmp(argv[2], "manylights")) {
			setup(&b, source, ablate(source, "direct-only"), 480, 320, "2");
			manyMeans(&b);
			manyNoise(&b);
			manyRemoval(&b);
			printf("PASS the many-light switch keeps the mean at every light count, lowers noise at equal time and drops a removed lamp at once\n");
			return 0;
		}
		if (argc > 3 && !strcmp(argv[2], "manyrepeat")) {
			setup(&b, source, nil, 480, 320, "2");
			manyRepeat(&b, argv[3]);
			return 0;
		}
		if (argc > 2 && !strcmp(argv[2], "masktime")) {
			check(argc > 8, "masktime <scene[,scene...]> <width> <height> <divisor> <try a> <try b> [blocks]");
			// GI_BOUNCE_BLIND=1, GI_BOUNCE_RADIUS=<texels> as in noise; GI_BOUNCE_LENDERS=<n[,n...]> times each scene once
			// per lender count (a BOUNCE_LIMITS line precedes its MANY_TIME lines), to split the reuse pass's cost.
			setup(&b, getenv("GI_BOUNCE_BLIND") ? bounceBlind(source) : source, nil, atoi(argv[4]), atoi(argv[5]), argv[6]);
			char *counts = strdup(getenv("GI_BOUNCE_LENDERS") ? getenv("GI_BOUNCE_LENDERS") : "-1"), *countState = NULL;
			for (char *count = strtok_r(counts, ",", &countState); count; count = strtok_r(NULL, ",", &countState)) {
				int lenders = atoi(count), radius = getenv("GI_BOUNCE_RADIUS") ? atoi(getenv("GI_BOUNCE_RADIUS")) : -1;
				if (lenders >= 0 || radius >= 0) {
					mc_gipixel_reservoir_limits(b.side[0].s, -1, radius, lenders);
					printf("BOUNCE_LIMITS lenders=%d radius=%d%s\n", lenders, radius, getenv("GI_BOUNCE_BLIND") ? " no shadow rays" : "");
				}
				char *names = strdup(argv[3]), *nameState = NULL;
				for (char *name = strtok_r(names, ",", &nameState); name; name = strtok_r(NULL, ",", &nameState))
					maskTiming(&b, findScene(name), (uint32_t)atoi(argv[7]) & 0x00ffffffu, (uint32_t)atoi(argv[8]) & 0x00ffffffu, argc > 9 ? atoi(argv[9]) : 12);
				free(names);
			}
			free(counts);
			return 0;
		}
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
		if (argc > 2 && !strcmp(argv[2], "ablations")) {
			// The named ablations (all without names) find their text once in today's shaders (ablate fails otherwise), and
			// the visibility ablation does what it says: on the same seed, the lava lake under the hall's torches is brighter
			// without shadow rays where a torch or the lava was hidden, and the same everywhere else.
			for (size_t i = 0; i < sizeof ablations / sizeof *ablations; i++) {
				if (i && !strcmp(ablations[i - 1].name, ablations[i].name)) continue;
				bool named = argc <= 3;
				for (int k = 3; k < argc; k++) named |= !strcmp(argv[k], ablations[i].name);
				if (!named) continue;
				ablate(source, ablations[i].name);
				printf("ABLATION %s: its text is found once\n", ablations[i].name);
			}
			setup(&b, source, ablate(source, "visibility"), 120, 80, "2");
			const Scene *scene = findScene("lava-torches");
			load(&b, scene);
			GiPixelParams p = sceneParams(&b, scene);
			double mean[2] = {0};
			long differing = 0;
			float *pair[2];
			for (int k = 0; k < 2; k++) {
				frame(&b, k, 4242, &p);
				pair[k] = pixels(&b.enc, b.side[k].s->raw);
			}
			int n = b.side[0].s->w * b.side[0].s->h;
			for (int i = 0; i < n; i++) {
				for (int k = 0; k < 2; k++) mean[k] += (.2126 * pair[k][4 * i] + .7152 * pair[k][4 * i + 1] + .0722 * pair[k][4 * i + 2]) / n;
				differing += memcmp(pair[0] + 4 * i, pair[1] + 4 * i, 3 * sizeof(float)) != 0;
			}
			free(pair[0]);
			free(pair[1]);
			printf("ABLATION visibility in %s: raw mean %.5g with shadow rays, %.5g without (x%.3f), %ld of %d texels changed\n", scene->name, mean[0],
			       mean[1], mean[0] > 0 ? mean[1] / mean[0] : 0, differing, n);
			check(mean[0] > 0 && mean[1] > mean[0] && differing > 0, "the visibility ablation removes the shadow rays");
			printf("PASS the ablations find their text, and the visibility ablation removes the shadow rays\n");
			return 0;
		}
		if (argc > 2 && !strcmp(argv[2], "switch")) {
			// On a fresh tracer: each variant's first frames build what it needs, then the switches must find it built.
			setup(&b, fullMarch(inlined(source)), source, 240, 160, "2");
			for (size_t j = 0; j < sizeof variants / sizeof *variants; j++)
				if (!variants[j].stochastic) leanSwitch(&b, variants + j);
			printf("PASS glass or water entering and leaving a scene switches the march in and out with no frame changed\n");
			return 0;
		}
		// Divisor 2 lets the compute filter prepare receivers, as at the in-game half resolution.
		// GI_FAST_TRACE_WIDTH widens the frames (height 2/3 of it); GI_FAST_TRACE_SCENE picks one scene.
		int width = getenv("GI_FAST_TRACE_WIDTH") ? atoi(getenv("GI_FAST_TRACE_WIDTH")) : 240;
		setup(&b, fullMarch(inlined(source)), source, width, width * 2 / 3, "2");
		int seeds = getenv("GI_FAST_TRACE_SEEDS") ? atoi(getenv("GI_FAST_TRACE_SEEDS")) : 2;
		const char *only = getenv("GI_FAST_TRACE_SCENE");
		int leanTraced = 0;
		for (size_t i = 0; i < sizeof scenes / sizeof *scenes; i++) {
			if (only && strcmp(only, scenes[i].name)) continue;
			load(&b, scenes + i);
			bool lean = !b.g->current.absorbers.minimum.w;
			for (size_t j = 0; j < sizeof variants / sizeof *variants; j++) {
				if (variants[j].stochastic) {
					sameMeans(&b, scenes + i, variants + j, 12);
					continue;
				}
				long differing = 0;
				double worst = 0;
				bool lit = false;
				uint32_t traced = 0;
				if (lean) {
					GiPixelParams p = b.p;
					p.control.x = variants[j].control;
					p.control.y = variants[j].bounces;
					p.settings.z = variants[j].denoise;
					p.sun.w = variants[j].sunMode;
					frame(&b, 1, 90001, &p);
					leanWait(&b, 1, &p);
				}
				for (int s = 0; s < seeds; s++)
					lit |= sameFrames(&b, scenes + i, variants + j, 70000 + 31 * s + (uint32_t)j, &differing, &worst, &traced);
				// traced: the GI_RAY_* bits of the diffuse pipeline that the shipped kernel ran.
				printf("FAST_TRACE_EQUAL scene=%s variant=%s traced=0x%x seeds=%d differing_channels=%ld max_diff=%.3g\n", scenes[i].name,
				       variants[j].name, traced, seeds, differing, worst);
				check(lit, "the scene receives light");
				check(differing == 0, "equal seeds give equal frames with the shared march");
				check(((traced & GI_RAY_NO_ABSORBERS) != 0) == lean, "the march is compiled out exactly where nothing absorbs");
				leanTraced += lean;
			}
		}
		check(only || leanTraced > 0, "a lean pipeline was compared with the full one");
		printf("PASS the shared march returns identical frames in caves, panes, water, lava, lamp rooms and torch halls\n");
		return 0;
	}
}
