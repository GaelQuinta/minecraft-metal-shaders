// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_FENCE_ONLY=1: daylight through a window filled with thin blocks.
//
// window.h's closed room (x 5..15, y 5..13, z 6..17, the receiver wall at z = 7 facing the camera) with one 3x2 window in
// the back wall (x 8..10, y 10..11, z = 17), behind the camera, sun and sky outside. The window holds, in turn: nothing,
// a lattice of fences (the game's baked fence model: a 4/16 post and two 2/16 rails on each side, every fence joined to
// its neighbours and to the stone frame, as Minecraft connects them), lone fence posts, and a solid wall. The Minecraft
// skylight of the cells is the same in every case, as in the game, where fences let skylight through.
// The room's settled light (the receiver wall's mean raw and filtered radiance) for each filling is compared with the
// open window's, for sky alone, sun alone and both. The references are geometric: the share of the window's rays
// that pass the filling (Monte Carlo over the boxes below), along the sun for the sun, and over the sky's radiance
// (cosine-weighted, above the horizon, through the framed window) for the sky. Head on a lattice is 47% open, but
// its 4/16-deep posts and 3/16-high rails hide more of oblique light: about 29% of the sky through this window.
// The references come from the model's boxes in sixteenths (fenceBoxes), not from the traced faces, so a fence traced
// as Minecraft's full-height outline shape (a solid 4/16 sheet across the window) fails. Checks, raw and filtered:
// the sun share within 15% of its reference; the sky share at least 0.8 times its reference and half the head-on open
// fraction (light the fence reflects inward adds to it), the sky-and-sun share at least 0.8 times the smaller
// reference, both no more than the head-on open fraction; and a solid window exactly dark.
typedef enum { FENCE_OPEN, FENCE_LATTICE, FENCE_POSTS, FENCE_SOLID, FENCE_FILLINGS } FenceFilling;
static const char *fenceNames[FENCE_FILLINGS] = {"open", "lattice", "posts", "solid"};
// Open fraction along the window normal: a post hides 4/16 of the width, the rails 6/16 of the height of the rest.
static const double fenceOpenFraction[FENCE_FILLINGS] = {1, 1 - (4. / 16 + 12. / 16 * 6. / 16), 1 - 4. / 16, 0};

enum { FENCE_UNIT = 32768 / 16 };
// The six faces of one box, in sixteenths of a block, as the baked model's quads. cull marks the faces whose quads
// carry a cullface in the vanilla model (their direction bit: 1 -X, 2 +X, 4 -Y, 8 +Y).
static int fenceBox(GiModelFace *out, int x0, int y0, int z0, int x1, int y1, int z1, unsigned cull) {
	int lo[3] = {x0, y0, z0}, hi[3] = {x1, y1, z1}, n = 0;
	for (int axis = 0; axis < 3; axis++)
		for (int sign = 0; sign < 2; sign++) {
			GiModelFace f = {.flags = (uint16_t)(axis * 2 + sign), .material = 2};
			for (int a = 0; a < 3; a++) {
				f.minimum[a] = (uint16_t)(lo[a] * FENCE_UNIT);
				f.maximum[a] = (uint16_t)(hi[a] * FENCE_UNIT);
			}
			if (sign) f.minimum[axis] = f.maximum[axis];
			else f.maximum[axis] = f.minimum[axis];
			if (cull & (1u << (axis * 2 + sign))) f.flags |= 16;
			out[n++] = f;
		}
	return n;
}
// Minecraft's fence_post and fence_side models in sixteenths (x0 y0 z0 x1 y1 z1 cull): the post, then the two rails
// of the west and the east arm. A lone post is the first box, a fence joined east and west all five.
static const int fenceBoxes[5][7] = {
	{6, 0, 6, 10, 16, 10, 4 | 8}, {0, 6, 7, 9, 9, 9, 1}, {0, 12, 7, 9, 15, 9, 1}, {7, 6, 7, 16, 9, 9, 2}, {7, 12, 7, 16, 15, 9, 2}};
static int fenceBoxCount(FenceFilling filling) { return filling == FENCE_LATTICE ? 5 : filling == FENCE_POSTS ? 1 : 0; }
// Two templates: [0, post) a lone post, [post, count) a post joined east and west.
static int fenceModels(GiModelFace *faces, int *post) {
	int n = 0;
	for (int t = 0; t < 2; t++) {
		if (t) *post = n;
		for (int b = 0; b < fenceBoxCount(t ? FENCE_LATTICE : FENCE_POSTS); b++) {
			const int *q = fenceBoxes[b];
			n += fenceBox(faces + n, q[0], q[1], q[2], q[3], q[4], q[5], (unsigned)q[6]);
		}
	}
	return n;
}
static const int fenceWindow[4] = {8, 10, 3, 2}; // x, y of the lower corner, width, height
static void fenceRoom(GiCell *cells, int n, FenceFilling filling, int post, int count) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				if (z == 6) { c->albedo[3] = 1; c->sky[0] = 0; }
				if (x < 5 || x > 15 || y < 5 || y > 13 || z < 6 || z > 17) continue;
				int lu = x - fenceWindow[0], lv = y - fenceWindow[1];
				bool window = z == 17 && lu >= 0 && lu < fenceWindow[2] && lv >= 0 && lv < fenceWindow[3];
				bool wall = x == 5 || x == 15 || y == 5 || y == 13 || z == 6 || z == 17;
				if (wall && (!window || filling == FENCE_SOLID)) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
					c->albedo[3] = 1;
					c->sky[0] = 0;
					continue;
				}
				// Minecraft skylight falls by one a block from the window, whatever fills it (fences let it through).
				int d = MAX(MAX(-lu, lu - fenceWindow[2] + 1), 0) + MAX(MAX(-lv, lv - fenceWindow[3] + 1), 0) + (17 - z);
				c->sky[0] = MAX(0, 15 - d) / 15.f;
				if (window && (filling == FENCE_LATTICE || filling == FENCE_POSTS)) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .3f;
					c->albedo[3] = 2;
					int first = filling == FENCE_POSTS ? 0 : post;
					c->sky[2] = -(float)(first + 1);
					c->sky[3] = (float)(filling == FENCE_POSTS ? post : count - post);
				}
			}
}
// The share of the window's rays from its inner face (z = 17) that leave through its outer face without meeting a
// box of the filling: along `sun`, or (sun NULL) cosine-weighted about the outward normal and weighted by the sky's
// radiance above the horizon. Relative to the open window, which the frame clips the same way.
static bool fenceBlocked(int boxes, simd_double3 o, simd_double3 d) {
	for (int x = fenceWindow[0]; x < fenceWindow[0] + fenceWindow[2]; x++)
		for (int y = fenceWindow[1]; y < fenceWindow[1] + fenceWindow[3]; y++)
			for (int b = 0; b < boxes; b++) {
				double lo[3], hi[3];
				for (int a = 0; a < 3; a++) lo[a] = fenceBoxes[b][a] / 16., hi[a] = fenceBoxes[b][a + 3] / 16.;
				double t0 = 0, t1 = 1e30;
				double base[3] = {x, y, 17};
				for (int a = 0; a < 3 && t0 < t1; a++) {
					double l = base[a] + lo[a], h = base[a] + hi[a];
					if (fabs(d[a]) < 1e-12) {
						if (o[a] < l || o[a] >= h) t1 = -1;
						continue;
					}
					double ta = (l - o[a]) / d[a], tb = (h - o[a]) / d[a];
					t0 = fmax(t0, fmin(ta, tb));
					t1 = fmin(t1, fmax(ta, tb));
				}
				if (t0 < t1) return true;
			}
	return false;
}
static double fenceReference(int boxes, const simd_float3 *sun) {
	uint32_t rng = 12345;
	double open = 0, passed = 0;
	for (int i = 0; i < 40000; i++) {
		double u[4];
		for (int k = 0; k < 4; k++) { rng = rng * 1664525u + 1013904223u; u[k] = (rng >> 8) / 16777216.; }
		simd_double3 o = {fenceWindow[0] + u[0] * fenceWindow[2], fenceWindow[1] + u[1] * fenceWindow[3], 17};
		simd_double3 d;
		double weight = 1;
		if (sun) d = simd_normalize((simd_double3){sun->x, sun->y, sun->z});
		else {
			double r = sqrt(u[2]), phi = 2 * M_PI * u[3];
			d = (simd_double3){r * cos(phi), r * sin(phi), sqrt(1 - u[2])};
			if (d.y <= 0) continue;
			weight = .35 + .65 * d.y;
		}
		simd_double3 exit = o + d / d.z;
		if (exit.x < fenceWindow[0] || exit.x >= fenceWindow[0] + fenceWindow[2] || exit.y < fenceWindow[1] ||
		    exit.y >= fenceWindow[1] + fenceWindow[3])
			continue;
		open += weight;
		if (!fenceBlocked(boxes, o, d)) passed += weight;
	}
	return passed / fmax(open, 1e-12);
}
typedef struct { double raw, filtered; } FenceLight;
// Mean receiver radiance (luminance) over `frames` frames after `settle`, from a reset.
static FenceLight fenceMeasure(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                               uint32_t seed, int settle, int frames) {
	FenceLight out = {0};
	p.control.z = seed;
	p.control.w = 1;
	double count = 0;
	for (int f = 0; f < settle + frames; f++) @autoreleasepool {
		p.control.z++;
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "fence-window resolve");
		p.control.w = 0;
		if (f < settle) continue;
		float *raw = pixels(e, s->raw), *filtered = pixels(e, s->output);
		for (uint32_t i = 0; i < s->w * s->h; i++) {
			if (filtered[4 * i + 3] <= 0) continue;
			out.raw += .2126 * raw[4 * i] + .7152 * raw[4 * i + 1] + .0722 * raw[4 * i + 2];
			out.filtered += .2126 * filtered[4 * i] + .7152 * filtered[4 * i + 1] + .0722 * filtered[4 * i + 2];
			count++;
		}
		free(raw);
		free(filtered);
	}
	out.raw /= fmax(count, 1);
	out.filtered /= fmax(count, 1);
	return out;
}
static void checkFenceWindow(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             GiCell *cells, GiParams *gp) {
	const int n = gp->info[0];
	const int settle = getenv("GI_FENCE_SETTLE") ? atoi(getenv("GI_FENCE_SETTLE")) : 192;
	const int frames = getenv("GI_FENCE_FRAMES") ? atoi(getenv("GI_FENCE_FRAMES")) : 256;
	GiModelFace faces[64];
	int post, count = fenceModels(faces, &post);
	uint32_t texel = 0xff959595u; // about .3 linear, a dark fence
	GiDetail detail = {.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .texture = {0, 1, 1, 0}, .mean = {.3f, .3f, .3f, 0}};
	check(mc_gi_details(g, &detail, 1, &texel, 1), "fence material");
	// The sun behind the camera, above the window: through the window it lands on the floor before the receiver wall.
	simd_float3 sun = simd_normalize((simd_float3){.15f, .5f, 1});
	GiParams world = *gp;
	world.dir[0] = sun.x; world.dir[1] = sun.y; world.dir[2] = sun.z;
	p.lightDir = (simd_float4){sun.x, sun.y, sun.z, 0};
	p.settings = (simd_float4){1, 1, p.settings.z, 3};
	// As the game sends daylight: windows shape sampling and share sunlit window patches (mode 6).
	const simd_float4 sky = {.2f, .25f, .4f, 0}, sunlight = {4, 4, 4, 6};
	static const char *lights[3] = {"sky", "sun", "both"};
	FenceLight result[3][FENCE_FILLINGS];
	unsigned portals[FENCE_FILLINGS];
	printf("FENCE grid=%ux%u settle=%d frames=%d window %dx%d, filter %s\n", s->w, s->h, settle, frames, fenceWindow[2], fenceWindow[3],
	       p.settings.z > 1.5f ? "compute" : p.settings.z > .5f ? "denoise" : "raw");
	for (int filling = 0; filling < FENCE_FILLINGS; filling++) {
		fenceRoom(cells, n, filling, post, count);
		publishModels(g, cells, &world, faces, count);
		portals[filling] = g->current.portalCount;
		for (int l = 0; l < 3; l++) {
			p.sky = l == 1 ? (simd_float4){0} : sky;
			p.sun = l == 0 ? (simd_float4){0, 0, 0, sunlight.w} : sunlight;
			result[l][filling] = fenceMeasure(s, g, e, scene, depth, p, 700000u + 7919u * filling + 104729u * l, settle, frames);
		}
	}
	// Geometric shares of the open window's light for each filling: [sky, sun].
	double reference[FENCE_FILLINGS][2] = {{1, 1}, {0, 0}, {0, 0}, {0, 0}};
	for (int filling = FENCE_LATTICE; filling <= FENCE_POSTS; filling++) {
		reference[filling][0] = fenceReference(fenceBoxCount(filling), NULL);
		reference[filling][1] = fenceReference(fenceBoxCount(filling), &sun);
	}
	int failures = 0;
	printf("FENCE portals:");
	for (int filling = 0; filling < FENCE_FILLINGS; filling++) printf(" %s %u", fenceNames[filling], portals[filling]);
	printf("\n");
	for (int l = 0; l < 3; l++) {
		const FenceLight open = result[l][FENCE_OPEN];
		printf("FENCE %-4s open    raw %.5f filtered %.5f\n", lights[l], open.raw, open.filtered);
		for (int filling = 1; filling < FENCE_FILLINGS; filling++) {
			FenceLight r = result[l][filling];
			double rawShare = r.raw / fmax(open.raw, 1e-12), filteredShare = r.filtered / fmax(open.filtered, 1e-12);
			bool ok = true;
			if (filling == FENCE_SOLID) ok = r.raw == 0 && r.filtered == 0;
			else if (l == 0) {
				// Light the fence reflects inward adds to the geometric share; nothing may pass beyond the head-on gaps.
				double low = fmax(.8 * reference[filling][0], .5 * fenceOpenFraction[filling]), high = fenceOpenFraction[filling] + .02;
				ok = rawShare >= low && rawShare <= high && filteredShare >= low && filteredShare <= high;
			} else if (l == 1) {
				double ref = reference[filling][1];
				ok = fabs(rawShare / ref - 1) <= .15 && fabs(filteredShare / ref - 1) <= .15;
			} else {
				double low = .8 * fmin(reference[filling][0], reference[filling][1]), high = fenceOpenFraction[filling] + .02;
				ok = rawShare >= low && rawShare <= high && filteredShare >= low && filteredShare <= high;
			}
			printf("FENCE %-4s %-7s raw %.5f filtered %.5f | share of the open window's: raw %.3f filtered %.3f; geometric %s %.3f, "
			       "head on %.3f | %s\n", lights[l], fenceNames[filling], r.raw, r.filtered, rawShare, filteredShare,
			       l == 1 ? "along the sun" : "of the sky", reference[filling][l == 1 ? 1 : 0], fenceOpenFraction[filling], ok ? "ok" : "FAIL");
			failures += !ok;
		}
	}
	printf("%s fence window: %d failure(s)\n", failures ? "FAIL" : "PASS", failures);
	check(failures == 0, "a fence-filled window passes the light its gaps allow and a solid one none");
}
