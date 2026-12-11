// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_WATER_REFLECT_ONLY: the traced flat-water mirror (ptgi_water_reflections.metal, mcopt.shade.ptgi.test.reflections).
// A still pool (riverbed top at y=8, water cells at y=8 with fluid height .875, so the surface is the plane y=8.875,
// exact in half and float) under a pitched-down camera. The opaque depth is the riverbed or what the eye sees directly,
// computed on the CPU and written into the depth texture. Each trace texel is compared with a CPU reference: the view
// ray's crossing of the plane, the mirrored ray walked through the cells to its first opaque block or out of the
// volume, and that block shaded with the kernel's model (emission, albedo x sun x cosine with a shadow ray, albedo x
// sky x skylight x (.5 + .5 n.y)). Texels within .02 block of a cell edge, a water-region edge, a shadow edge or an exit
// corner are left out. Cases: (a) an emissive colour-coded wall, sun and sky off; (b) a sunlit wall under an overhang
// with sky light; (c) no wall: a shallow view defers every mirrored ray to SSR, a steep one sends them to the sky; (d)
// switch off: no texture, no allocation, and the composed frame equals the frame with the switch on, bit for bit (the
// diffuse light is untouched); (e) a held, jittered view gives the same reflection texture per phase over two loops.
// Cases (a)-(c) light hits as P1 did (mc_gipixel_reflection_light(s, 0, 0)), so their references stay exact.
// P4, light at the hit: (f) on-screen hits read the composed frame where they project (a known image there); (g) a
// lamp-lit wall at night and (h) a sunlit wall with a shaded overhang, each against the same wall drawn directly by the GI
// pipeline from the eye mirrored below the water, on screen and off screen, with the step where the screen ends. (i) A held
// camera under two TAA jitters gives the same mirror (the rays are traced on the unjittered texel centres).
#include <float.h>

typedef struct {
	int kind; // -1 masked, 0 none, 1 hit, 2 sky, 3 defer
	float rgb[3], height;
	bool shadowed; // a hit facing the sun that the shadow ray finds blocked
	double hit[3], normal[3]; // a hit's grid-local point and the normal of the face the mirrored ray entered
	double ts, t; // a hit's distances: eye to the water surface, and the mirrored ray to the hit
	int cell[3];
} WaterRef;

static bool wrSolid(const GiCell *cells, int n, int x, int y, int z) {
	if (x < 0 || y < 0 || z < 0 || x >= n || y >= n || z >= n) return false;
	return cells[giIndex(x, y, z, n)].albedo[3] == 1;
}
// First opaque cell along o + t d for t in (tmin, tmax): Amanatides-Woo in double. Returns t, the cell and the axis/sign
// of the entered face; near = the smallest distance of the hit point to an edge of that face. Negative when nothing is hit.
static double wrWalk(const GiCell *cells, int n, const double o[3], const double d[3], double tmax, int cell[3],
                     double normal[3], double *near) {
	int c[3], step[3];
	double tNext[3], tDelta[3];
	for (int k = 0; k < 3; k++) {
		c[k] = (int)floor(o[k]);
		step[k] = d[k] > 0 ? 1 : -1;
		double boundary = d[k] > 0 ? c[k] + 1 : c[k];
		tNext[k] = fabs(d[k]) < 1e-12 ? DBL_MAX : (boundary - o[k]) / d[k];
		tDelta[k] = fabs(d[k]) < 1e-12 ? DBL_MAX : 1 / fabs(d[k]);
	}
	double t = 0;
	int axis = -1;
	for (int i = 0; i < 4 * n; i++) {
		if (c[0] < 0 || c[1] < 0 || c[2] < 0 || c[0] >= n || c[1] >= n || c[2] >= n) return -1;
		if (axis >= 0 && wrSolid(cells, n, c[0], c[1], c[2])) {
			for (int k = 0; k < 3; k++) {
				cell[k] = c[k];
				normal[k] = k == axis ? -step[k] : 0;
			}
			double best = 1;
			for (int k = 0; k < 3; k++) {
				if (k == axis) continue;
				double v = o[k] + d[k] * t, f = v - floor(v);
				best = fmin(best, fmin(f, 1 - f));
			}
			*near = best;
			return t;
		}
		axis = tNext[0] < tNext[1] ? (tNext[0] < tNext[2] ? 0 : 2) : (tNext[1] < tNext[2] ? 1 : 2);
		t = tNext[axis];
		if (t > tmax) return -2;
		tNext[axis] += tDelta[axis];
		c[axis] += step[axis];
	}
	return -2;
}
static bool wrShadowed(const GiCell *cells, int n, const double o[3], const double l[3]) {
	int cell[3];
	double normal[3], near;
	return wrWalk(cells, n, o, l, 1e9, cell, normal, &near) >= 0;
}
static void wrUnproject(const GiPixelParams *p, float px, float py, float z, float out[3]) {
	simd_float4 h = simd_mul(p->invViewProj, (simd_float4){px / p->screen.x * 2 - 1, py / p->screen.y * 2 - 1, z, 1});
	float s = h.w < 0 ? -1.f : 1.f;
	for (int k = 0; k < 3; k++) out[k] = h[k] / fmaxf(fabsf(h.w), 1e-8f) * s;
}
static void wrEye(const GiPixelParams *p, float eye[3]) {
	simd_float4 e = p->invViewProj.columns[2];
	for (int k = 0; k < 3; k++) eye[k] = e[k] / e.w;
}
// Raster depth of the opaque scene (water excluded, as in the game's opaque pass), reversed Z; 0 where only sky.
static float *wrDepth(const GiCell *cells, int n, const GiPixelParams *p, simd_float4x4 viewProj, int w, int h) {
	float *depth = calloc((size_t)w * h, sizeof(float)), eye[3];
	wrEye(p, eye);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			float q[3];
			wrUnproject(p, x + .5f, y + .5f, .5f, q);
			double o[3], d[3], len = 0;
			for (int k = 0; k < 3; k++) {
				d[k] = q[k] - eye[k];
				len += d[k] * d[k];
			}
			len = sqrt(len);
			for (int k = 0; k < 3; k++) {
				d[k] /= len;
				o[k] = eye[k] - p->grid[k];
			}
			int cell[3];
			double normal[3], near;
			double t = wrWalk(cells, n, o, d, 1e9, cell, normal, &near);
			if (t < 0) continue;
			simd_float4 world = {eye[0] + d[0] * t, eye[1] + d[1] * t, eye[2] + d[2] * t, 1};
			simd_float4 clip = simd_mul(viewProj, world);
			depth[y * w + x] = clip.z / clip.w;
		}
	return depth;
}
static void wrUpload(Enc *enc, id<MTLTexture> t, const float *values) {
	int pitch = (int)t.width * 4;
	id<MTLBuffer> b = [enc->ctx->device newBufferWithBytes:values length:(NSUInteger)pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch * t.height
	       sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0
	destinationOrigin:MTLOriginMake(0, 0, 0)];
	[c endEncoding];
	[b release];
	finish(enc);
}
// The CPU reference of one trace texel, following the kernel's mapping and its opaque-depth bound.
static WaterRef wrReference(const GiCell *cells, int n, const GiPixelParams *p, const float *depth, int tx, int ty) {
	WaterRef r = {0};
	int w = (int)p->screen.x, h = (int)p->screen.y;
	float px = (tx + .5f) * p->screen.x / p->screen.z, py = (ty + .5f) * p->screen.y / p->screen.w;
	int rx = (int)fminf(px, w - 1), ry = (int)fminf(py, h - 1);
	float eye[3], q[3], view[3];
	wrEye(p, eye);
	wrUnproject(p, px, py, .5f, q);
	float len = 0;
	for (int k = 0; k < 3; k++) {
		view[k] = q[k] - eye[k];
		len += view[k] * view[k];
	}
	len = sqrtf(len);
	for (int k = 0; k < 3; k++) view[k] /= len;
	float z = depth[ry * w + rx];
	double limit = INFINITY;
	if (z > 0) {
		float o[3];
		wrUnproject(p, px, py, z, o);
		limit = (o[0] - eye[0]) * view[0] + (o[1] - eye[1]) * view[1] + (o[2] - eye[2]) * view[2];
	}
	double local[3] = {eye[0] - p->grid.x, eye[1] - p->grid.y, eye[2] - p->grid.z};
	if (view[1] >= 0) return r;
	double ts = (8.875 - local[1]) / view[1];
	double s[3] = {local[0] + view[0] * ts, 8.875, local[2] + view[2] * ts};
	int cx = (int)floor(s[0]), cz = (int)floor(s[2]);
	bool inside = cx >= 0 && cz >= 0 && cx < n && cz < n;
	bool water = inside && cells[giIndex(cx, 8, cz, n)].sky[2] == 2;
	// Edges where the float kernel and this double reference may part ways.
	double fx = s[0] - floor(s[0]), fz = s[2] - floor(s[2]);
	if (inside && (fmin(fx, 1 - fx) < .02 || fmin(fz, 1 - fz) < .02)) {
		bool neighbours = true;
		for (int dz = -1; dz <= 1; dz++)
			for (int dx = -1; dx <= 1; dx++) {
				int ax = cx + dx, az = cz + dz;
				bool other = ax >= 0 && az >= 0 && ax < n && az < n && cells[giIndex(ax, 8, az, n)].sky[2] == 2;
				neighbours &= other == water;
			}
		if (!neighbours) {
			r.kind = -1;
			return r;
		}
	}
	if (fabs(ts - limit) < .02) {
		r.kind = -1;
		return r;
	}
	if (!water || ts > limit) return r;
	r.height = (float)(8.875 + p->grid.y - eye[1]);
	double o[3] = {s[0], s[1] + .003, s[2]}, d[3] = {view[0], -view[1], view[2]};
	int cell[3];
	double normal[3], near;
	double t = wrWalk(cells, n, o, d, 1e9, cell, normal, &near);
	if (t < 0) {
		// Out of the volume: through its top is the sky, through a side defers (the kernel's rule).
		double exits[3];
		for (int k = 0; k < 3; k++) exits[k] = (d[k] >= 0 ? n - o[k] : o[k]) / fmax(fabs(d[k]), 1e-7);
		double sideways = fmin(exits[0], exits[2]);
		if (fabs(exits[1] - sideways) < .05) r.kind = -1;
		else r.kind = d[1] > 0 && exits[1] <= sideways ? 2 : 3;
		return r;
	}
	if (near < .02) {
		r.kind = -1;
		return r;
	}
	r.kind = 1;
	r.ts = ts;
	r.t = t;
	const GiCell *c = cells + giIndex(cell[0], cell[1], cell[2], n);
	double hit[3], radiance[3];
	for (int k = 0; k < 3; k++) {
		hit[k] = o[k] + d[k] * t;
		radiance[k] = c->emission[k];
		r.hit[k] = hit[k];
		r.normal[k] = normal[k];
		r.cell[k] = cell[k];
	}
	double l[3] = {p->lightDir.x, p->lightDir.y, p->lightDir.z};
	double cosine = fmax(0, normal[0] * l[0] + normal[1] * l[1] + normal[2] * l[2]);
	if (cosine > 0 && (p->sun.x > 0 || p->sun.y > 0 || p->sun.z > 0)) {
		// A shadow edge through the texel's footprint is left out.
		int lit = 0;
		for (int j = 0; j < 5; j++) {
			double from[3];
			for (int k = 0; k < 3; k++) from[k] = hit[k] + .003 * normal[k];
			if (j) {
				int plane[2], m = 0;
				for (int k = 0; k < 3; k++)
					if (normal[k] == 0) plane[m++] = k;
				from[plane[(j & 1) != 0]] += (j & 2) ? .02 : -.02;
			}
			lit += !wrShadowed(cells, n, from, l);
		}
		if (lit != 0 && lit != 5) {
			r.kind = -1;
			return r;
		}
		if (lit)
			for (int k = 0; k < 3; k++) radiance[k] += c->albedo[k] * p->sun[k] * cosine;
		r.shadowed = !lit;
	}
	int air[3];
	for (int k = 0; k < 3; k++) air[k] = (int)fmin(fmax(cell[k] + normal[k], 0), n - 1);
	double open = fmin(fmax(cells[giIndex(air[0], air[1], air[2], n)].sky[0], 0), 1);
	for (int k = 0; k < 3; k++) radiance[k] += c->albedo[k] * p->sky[k] * open * (.5 + .5 * normal[1]);
	for (int k = 0; k < 3; k++) r.rgb[k] = (float)radiance[k];
	return r;
}
static float *wrReadReflection(Enc *enc, id<MTLTexture> t) { return pixels(enc, t); }
// Compares one resolved frame with the reference. Returns the counts by kind seen on the GPU among unmasked texels.
static void wrCompare(Enc *enc, const GiCell *cells, int n, const GiPixelParams *p, const float *depth, const char *label,
                      int expectKind, double expectShare) {
	id<MTLTexture> t = mc_gipixel_water_reflection();
	check(t != nil, "the switch exports this frame's traced water mirror");
	int tw = (int)t.width, th = (int)t.height / 2;
	check(tw == (int)p->screen.z && th == (int)p->screen.w && (int)t.height == 2 * th, "the mirror covers the trace grid twice");
	float *gpu = wrReadReflection(enc, t);
	int counted = 0, matched = 0, masked = 0, kinds[4] = {0}, wrongKind = 0, shadowed = 0, extras = 0, extrasRight = 0, fading = 0;
	double worst = 0, worstHeight = 0;
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			WaterRef r = wrReference(cells, n, p, depth, x, y);
			if (r.kind < 0) {
				masked++;
				continue;
			}
			const float *g = gpu + 4 * (y * tw + x);
			int kind = g[3] == 0 ? 0 : g[0] >= 0 ? 1 : g[0] == -1 ? 2 : g[0] == -2 ? 3 : -1;
			counted++;
			kinds[r.kind]++;
			shadowed += r.shadowed;
			bool ok = kind == r.kind;
			if (ok && r.kind) {
				double dh = fabs(g[3] - r.height) / fabs(r.height);
				worstHeight = fmax(worstHeight, dh);
				ok = dh <= 1e-3;
			}
			if (ok && r.kind == 1)
				for (int k = 0; k < 3; k++) {
					double e = fabs(g[k] - r.rgb[k]);
					worst = fmax(worst, e / (fabs(r.rgb[k]) + 1e-4));
					ok &= e <= 1e-3 * fabs(r.rgb[k]) + 1e-4;
				}
			// The second grid: a hit's traced share at the volume's side (1 to 0 over its last 3 blocks) and its share of the
			// way from the eye (P5: the grid-edge fade and the ripple shift); 0 for every other texel.
			if (ok) {
				const float *ex = gpu + 4 * ((y + th) * tw + x);
				double fade = 1, share = 0;
				if (r.kind == 1) {
					double edge = fmin(fmin(r.hit[0], n - r.hit[0]), fmin(r.hit[2], n - r.hit[2]));
					fade = fmin(fmax(edge / 3, 0), 1);
					double eyeToSurface = r.ts, mirrored = r.t;
					share = mirrored / (eyeToSurface + mirrored);
					fading += fade < 1;
				}
				extras++;
				extrasRight += r.kind == 1 ? fabs(ex[0] - fade) <= 2e-3 && fabs(ex[1] - share) <= 2e-3 * fmax(share, .05) + 1e-3
				                           : ex[0] == 0 && ex[1] == 0;
			}
			if (!ok && wrongKind < 4) {
				fprintf(stderr, "WATER_REFLECT %s texel %d,%d gpu kind %d (%.5f,%.5f,%.5f,%.5f) ref kind %d (%.5f,%.5f,%.5f,%.5f)\n", label, x, y,
				        kind, g[0], g[1], g[2], g[3], r.kind, r.rgb[0], r.rgb[1], r.rgb[2], r.height);
				wrongKind++;
			}
			matched += ok;
		}
	free(gpu);
	double share = counted ? (double)matched / counted : 0;
	printf("WATER_REFLECT %s: %d of %d unmasked texels match (%.3f%%), %d masked; reference none %d hit %d (%d in shadow) sky %d defer %d; "
	       "worst radiance error %.2e relative, worst height %.2e relative\n",
	       label, matched, counted, 100 * share, masked, kinds[0], kinds[1], shadowed, kinds[2], kinds[3], worst, worstHeight);
	check(share >= .995, "traced water mirror matches the CPU reference on at least 99.5% of texels");
	printf("WATER_REFLECT %s: grid-edge fade and ripple share right on %d of %d matched texels (%d hits fading)\n", label, extrasRight,
	       extras, fading);
	check(extrasRight >= .995 * extras, "the second grid holds each hit's fade at the volume's side and its share of the way");
	int water = kinds[1] + kinds[2] + kinds[3];
	check(water > counted / 10, "the view shows enough water to judge");
	if (expectKind) check(kinds[expectKind] >= expectShare * water, "the case reaches the kind of reflection it tests");
	if (p->sun.x > 0 && kinds[1]) check(shadowed > kinds[1] / 50 && shadowed < kinds[1] / 2, "the mirrored wall shows sun and shadow");
}
static void wrScene(GiCell *cells, int n, int wall) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				if (y <= 7 || (y == 8 && x < 3)) { // riverbed, and a dry bank along x
					c->albedo[0] = .3f;
					c->albedo[1] = .25f;
					c->albedo[2] = .2f;
					c->albedo[3] = 1;
				} else if (y == 8) {
					c->albedo[0] = .1f; // water's optical density
					c->albedo[1] = .05f;
					c->albedo[2] = .02f;
					c->sky[2] = 2;
					c->sky[3] = .875f;
				}
			}
	if (!wall) return;
	for (int y = 8; y < 21; y++)
		for (int x = 0; x < n; x++) {
			if (x >= 16 && y > 12) continue; // a lower right half: rays pass over it
			GiCell *c = cells + giIndex(x, y, wall == 3 ? 1 : 4, n);
			memset(c, 0, sizeof(*c));
			c->sky[0] = 1;
			c->albedo[3] = 1;
			if (wall != 2) { // (3: the same wall one block from the volume's side, where the traced share fades)
				// colour-coded emitters: orientation and position show in every channel
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
				c->emission[0] = (x % 4 + 1) / 4.f;
				c->emission[1] = (y % 3 + 1) / 3.f;
				c->emission[2] = ((x / 4 + y / 3) & 1) ? 1.f : .25f;
			} else {
				c->albedo[0] = .6f;
				c->albedo[1] = .5f;
				c->albedo[2] = .3f + .02f * (x % 8);
			}
		}
	if (wall == 2)
		for (int x = 8; x < 16; x++)
			for (int y = 13; y < 15; y++) { // an overhang that shades a band of the wall (y 9.25-11.25)
				GiCell *c = cells + giIndex(x, y, 10, n);
				memset(c, 0, sizeof(*c));
				c->sky[0] = 1;
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .4f;
				c->albedo[3] = 1;
			}
}
static simd_float4x4 wrPitch(float degrees) {
	float a = degrees * (float)M_PI / 180, c = cosf(a), s = sinf(a);
	return (simd_float4x4){.columns = {{1, 0, 0, 0}, {0, c, s, 0}, {0, -s, c, 0}, {0, 0, 0, 1}}};
}
static uint64_t wrHash(const float *v, size_t count) {
	uint64_t h = 1469598103934665603ull;
	const uint8_t *b = (const uint8_t *)v;
	for (size_t i = 0; i < count * sizeof(float); i++) h = (h ^ b[i]) * 1099511628211ull;
	return h;
}
// P4: light at the mirrored hit. A hit the eye also sees reads the composed frame there; any other hit is lit by the
// diffuse trace's model with a few paths seeded by its block and face.
//
// wrRaster draws a raster view of the pool for the GI pipeline: every pixel is walked on the CPU to its first opaque face
// (when mirrored, from the water plane on: the eye mirrored below the plane then sees the mirror image straight). It
// writes depth and raster depth, raster guides (albedo, face, full coverage, nothing replaced, emission ratio 1) and the
// raster's own sun term as the scene's base (albedo x sun x cosine where the sun is unblocked, times exposure). With
// fake it writes no guides, so composition keeps the base, and the base is the hit cell's emission times exposure.
// ids receives each pixel's cell and face (-1 for none). Returns the depth for the CPU.
typedef struct {
	int cell, face;
} WrPixel;
static float *wrRaster(Enc *enc, GiPixel *s, id<MTLTexture> scene, id<MTLTexture> depthTexture, const GiCell *cells, int n,
                       const GiPixelParams *p, simd_float4x4 viewProj, bool mirrored, float exposure, bool fake, WrPixel *ids) {
	int w = (int)scene.width, h = (int)scene.height;
	float *depth = calloc((size_t)w * h, sizeof(float)), eye[3];
	_Float16 *material = calloc((size_t)w * h * 4, sizeof(_Float16)), *replaced = calloc((size_t)w * h * 4, sizeof(_Float16)),
	         *base = calloc((size_t)w * h * 4, sizeof(_Float16));
	wrEye(p, eye);
	double l[3] = {p->lightDir.x, p->lightDir.y, p->lightDir.z};
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = y * w + x;
			ids[i] = (WrPixel){-1, -1};
			base[4 * i + 3] = 1;
			float q[3];
			wrUnproject(p, x + .5f, y + .5f, .5f, q);
			double o[3], d[3], len = 0;
			for (int k = 0; k < 3; k++) {
				d[k] = q[k] - eye[k];
				len += d[k] * d[k];
			}
			len = sqrt(len);
			for (int k = 0; k < 3; k++) {
				d[k] /= len;
				o[k] = eye[k] - p->grid[k];
			}
			double start = 0;
			if (mirrored) {
				if (d[1] <= 0) continue;
				start = (8.875 - o[1]) / d[1];
				if (start < 0) continue;
				for (int k = 0; k < 3; k++) o[k] += d[k] * start;
			}
			int cell[3];
			double normal[3], near;
			double t = wrWalk(cells, n, o, d, 1e9, cell, normal, &near);
			if (t < 0) continue;
			double hit[3];
			simd_float4 world = {0, 0, 0, 1};
			for (int k = 0; k < 3; k++) {
				hit[k] = o[k] + d[k] * t;
				world[k] = eye[k] + d[k] * (t + start);
			}
			simd_float4 clip = simd_mul(viewProj, world);
			depth[i] = clip.z / clip.w;
			const GiCell *c = cells + giIndex(cell[0], cell[1], cell[2], n);
			int axis = normal[0] != 0 ? 0 : normal[1] != 0 ? 1 : 2, face = axis * 2 + (normal[axis] < 0);
			ids[i] = (WrPixel){(int)giIndex(cell[0], cell[1], cell[2], n), face};
			if (fake) {
				for (int k = 0; k < 3; k++) base[4 * i + k] = (_Float16)(c->emission[k] * exposure);
				continue;
			}
			uint16_t guide = (uint16_t)(((1u + face) << 11u) | 2047u);
			for (int k = 0; k < 3; k++) material[4 * i + k] = (_Float16)c->albedo[k];
			memcpy(material + 4 * i + 3, &guide, sizeof guide);
			replaced[4 * i + 3] = 1;
			double cosine = normal[0] * l[0] + normal[1] * l[1] + normal[2] * l[2];
			if (cosine > 0 && p->sun.x + p->sun.y + p->sun.z > 0) {
				double from[3];
				for (int k = 0; k < 3; k++) from[k] = hit[k] + .003 * normal[k];
				if (!wrShadowed(cells, n, from, l))
					for (int k = 0; k < 3; k++) base[4 * i + k] = (_Float16)(c->albedo[k] * p->sun[k] * cosine * exposure);
			}
		}
	wrUpload(enc, depthTexture, depth);
	wrUpload(enc, s->rasterDepth, depth);
	filterUpload(enc, s->material, material, 8);
	filterUpload(enc, s->replaced, replaced, 8);
	filterUpload(enc, scene, base, 8);
	finish(enc);
	free(material);
	free(replaced);
	free(base);
	return depth;
}
// The kernel's on-screen rule (giReflectOnScreen) on the CPU for a hit of the reference: 1 the composed frame lights it
// (out: its bilinear value over the accepted taps of image, before exposure), 0 it does not, -1 too close to one of the
// rule's thresholds to tell in float.
static int wrOnScreen(const GiPixelParams *p, simd_float4x4 viewProj, const float *depth, const float *image, float exposure,
                      const WaterRef *r, float out[3]) {
	int w = (int)p->screen.x, h = (int)p->screen.y;
	float eye[3];
	wrEye(p, eye);
	double X[3], toEye[3], range = 0, facing = 0;
	for (int k = 0; k < 3; k++) {
		X[k] = r->hit[k] + p->grid[k];
		toEye[k] = eye[k] - X[k];
		range += toEye[k] * toEye[k];
		facing += toEye[k] * r->normal[k];
	}
	range = sqrt(range);
	if (fabs(facing - .08 * range) < .005 * range) return -1;
	if (facing <= .08 * range) return 0;
	simd_float4 clip = simd_mul(viewProj, (simd_float4){X[0], X[1], X[2], 1});
	if (clip.w <= 1e-6) return 0;
	double px = (clip.x / clip.w * .5 + .5) * w - .5, py = (clip.y / clip.w * .5 + .5) * h - .5;
	int fx = (int)floor(px), fy = (int)floor(py);
	double ax = px - fx, ay = py - fy;
	double plane = .02 + .002 * range, reach = .1 + 4 * range / (p->projection.columns[1][1] * h);
	double sum[3] = {0}, weights = 0;
	bool unsure = false;
	for (int i = 0; i < 4; i++) {
		int ox = i & 1, oy = i >> 1, x = fx + ox, y = fy + oy;
		double weight = (ox ? ax : 1 - ax) * (oy ? ay : 1 - ay);
		if (weight <= 0 || x < 0 || y < 0 || x >= w || y >= h) continue;
		float z = depth[y * w + x];
		if (z <= 0) continue;
		float seen[3];
		wrUnproject(p, x + .5f, y + .5f, z, seen);
		double dp = 0, dl = 0;
		for (int k = 0; k < 3; k++) {
			double v = seen[k] - X[k];
			dp += v * r->normal[k];
			dl += v * v;
		}
		dp = fabs(dp);
		dl = sqrt(dl);
		if (weight > .01 && (fabs(dp - plane) < .2 * plane || fabs(dl - reach) < .1 * reach)) unsure = true;
		if (dp > plane || dl > reach) continue;
		if (image)
			for (int k = 0; k < 3; k++) sum[k] += image[4 * (y * w + x) + k] * weight;
		weights += weight;
	}
	if (unsure || fabs(weights - .5) < .02) return -1;
	if (weights < .5) return 0;
	if (out)
		for (int k = 0; k < 3; k++) out[k] = (float)(sum[k] / (weights * exposure));
	return 1;
}
// (f) The exact lookup: the emissive wall with the composed frame replaced by a known image (each pixel the emission of
// the face it shows, at exposure .5, and no guides, so composition keeps it). Every hit the rule accepts must be the
// bilinear value of that image over the accepted taps, divided by the exposure; every other hit P1's emission.
static void wrLookupExact(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          GiCell *cells, int n, GiParams *gp, simd_float4x4 proj) {
	int w = (int)scene.width, h = (int)scene.height;
	wrScene(cells, n, 1);
	publish(g, cells, gp);
	simd_float4x4 view = wrPitch(16), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	p.sun = p.sky = (simd_float4){0};
	const float exposure = .5f;
	((float *)testGpu.contents)[44] = exposure;
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	float *opaque = wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, exposure, true, ids);
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 0, 1);
	p.control.z = 3000;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the exact lookup");
	finish(enc);
	((float *)testGpu.contents)[44] = 1;
	float *image = pixels(enc, scene);
	GiPixelParams packed = p;
	packed.screen.z = s->w;
	packed.screen.w = s->h;
	float *mirror = pixels(enc, mc_gipixel_water_reflection());
	int looked = 0, shaded = 0, unsure = 0, bad = 0;
	double worst = 0;
	for (int y = 0; y < s->h; y++)
		for (int x = 0; x < s->w; x++) {
			WaterRef r = wrReference(cells, n, &packed, opaque, x, y);
			if (r.kind != 1) continue;
			float expected[3];
			int rule = wrOnScreen(&p, viewProj, opaque, image, exposure, &r, expected);
			if (rule < 0) {
				unsure++;
				continue;
			}
			if (!rule) memcpy(expected, r.rgb, sizeof expected);
			looked += rule;
			shaded += !rule;
			const float *v = mirror + 4 * (y * s->w + x);
			bool ok = true;
			for (int k = 0; k < 3; k++) {
				double e = fabs(v[k] - expected[k]);
				worst = fmax(worst, e / (fabs(expected[k]) + 1e-3));
				ok &= e <= 2e-3 * fabs(expected[k]) + 2e-3;
			}
			if (!ok && bad++ < 4)
				fprintf(stderr, "WATER_LIGHT lookup texel %d,%d gpu (%.4f,%.4f,%.4f) expected (%.4f,%.4f,%.4f) rule %d\n", x, y, v[0],
				        v[1], v[2], expected[0], expected[1], expected[2], rule);
		}
	printf("WATER_LIGHT exact lookup: %d hits read the composed frame, %d shaded, %d too close to the rule's thresholds; %d differ, "
	       "worst %.2e relative\n", looked, shaded, unsure, bad, worst);
	check(looked > 2000 && shaded > 1000, "the view has hits on and off the screen");
	check(bad <= (looked + shaded) / 500, "a hit the eye sees reads the composed frame where it projects, divided by the exposure");
	free(mirror);
	free(image);
	free(opaque);
	free(ids);
}
// (g, h) The light cases: the mirror of a wall against the same wall drawn directly by the GI pipeline from the eye
// mirrored below the water, averaged over frames. Hits split by the on-screen rule; each part's mean luminance is
// compared with the reference over the same texels, for P4 and for P1's lighting. Off-screen hits must repeat bit for
// bit every frame, and hits read from the composed frame may vary no more than the frame does.
typedef struct {
	const char *label;
	int lamp; // 1 a lamp in front of the wall at night; 0 the sunlit wall under an overhang (its underside off screen)
	double onTolerance, offTolerance;
} WrLightCase;
static void wrLightCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                        GiCell *cells, int n, GiParams *gp, simd_float4x4 proj, WrLightCase c) {
	int w = (int)scene.width, h = (int)scene.height, tw = s->w, th = s->h;
	wrScene(cells, n, 2);
	GiParams params = *gp;
	if (c.lamp) {
		// No overhang; one lamp three blocks out from the wall, no sun or sky.
		for (int x = 8; x < 16; x++)
			for (int y = 13; y < 15; y++) {
				memset(cells + giIndex(x, y, 10, n), 0, sizeof(GiCell));
				cells[giIndex(x, y, 10, n)].sky[0] = 1;
			}
		for (int k = 0; k < 3; k++) cells[giIndex(14, 12, 7, n)].emission[k] = 40;
		for (int k = 0; k < 4; k++) params.sun[k] = params.sky[k] = 0;
		p.sun = p.sky = (simd_float4){0};
		p.settings = (simd_float4){1, 0, 0, 3};
	} else {
		p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
		p.sky = (simd_float4){.2f, .28f, .4f, 0};
		p.settings = (simd_float4){1, 0, 0, 0};
	}
	publish(g, cells, &params);
	p.control = (simd_uint4){4, 2, 4000, 1};
	simd_float4x4 view = wrPitch(16), viewProj = simd_mul(proj, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	// The eye mirrored in the plane y = 8.875: camera-relative, the grid moves down by twice the plane's height.
	GiPixelParams m = p;
	m.grid.y = -17.75f - p.grid.y;
	simd_float4x4 flip = {.columns = {{1, 0, 0, 0}, {0, -1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
	simd_float4x4 mirrorViewProj = simd_mul(viewProj, flip);
	m.view = simd_mul(view, flip);
	m.invViewProj = simd_inverse(mirrorViewProj);
	m.prevViewProj = mirrorViewProj;
	WrPixel *eyeIds = calloc((size_t)w * h, sizeof(WrPixel)), *mirrorIds = calloc((size_t)w * h, sizeof(WrPixel));
	const int frames = getenv("GI_WATER_LIGHT_FRAMES") ? atoi(getenv("GI_WATER_LIGHT_FRAMES")) : 24;
	double *reference = calloc((size_t)w * h * 3, sizeof(double)), *traced = calloc((size_t)tw * th * 3, sizeof(double));
	double *tracedSquare = calloc((size_t)tw * th, sizeof(double)), *referenceSquare = calloc((size_t)w * h, sizeof(double));
	float *first = NULL, *opaque = NULL, *p1 = NULL;
	int changed = 0;
	GiPixelParams packed = p;
	packed.screen.z = tw;
	packed.screen.w = th;
	for (int f = 0; f <= frames; f++) {
		// The reference: the wall seen straight from the mirrored eye, the mirror switched off.
		if (f < frames) {
			free(wrRaster(enc, s, scene, depth, cells, n, &m, mirrorViewProj, true, 1, false, mirrorIds));
			mc_gipixel_reflections(s, 0);
			m.control.z = 4000 + 2 * f;
			m.control.w = 1;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &m) >= 1, "resolve the mirrored reference");
			finish(enc);
			float *image = pixels(enc, scene);
			for (int i = 0; i < w * h; i++) {
				for (int k = 0; k < 3; k++) reference[3 * i + k] += image[4 * i + k];
				double lum = .2126 * image[4 * i] + .7152 * image[4 * i + 1] + .0722 * image[4 * i + 2];
				referenceSquare[i] += lum * lum;
			}
			free(image);
		}
		// The mirror, from the eye, over the eye's own composed frame. The last pass lights the hits as P1 did.
		free(opaque);
		opaque = wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, eyeIds);
		mc_gipixel_reflections(s, 1);
		// (GI_WATER_LIGHT_PATHS: another number of paths per off-screen hit than the game's)
		int paths = getenv("GI_WATER_LIGHT_PATHS") ? atoi(getenv("GI_WATER_LIGHT_PATHS")) : -1;
		mc_gipixel_reflection_light(s, f < frames ? paths : 0, f < frames);
		p.control.z = 4001 + 2 * f;
		p.control.w = 1;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the mirror");
		finish(enc);
		float *mirror = pixels(enc, mc_gipixel_water_reflection());
		if (f == frames) {
			p1 = mirror;
			break;
		}
		for (int i = 0; i < tw * th; i++) {
			for (int k = 0; k < 3; k++) traced[3 * i + k] += mirror[4 * i + k];
			double lum = .2126 * mirror[4 * i] + .7152 * mirror[4 * i + 1] + .0722 * mirror[4 * i + 2];
			tracedSquare[i] += lum * lum;
		}
		if (!first) {
			first = mirror;
			continue;
		}
		// The eye's raster is the same every frame: only hits lit from the composed frame may change, with its GI noise.
		for (int y = 0; y < th; y++)
			for (int x = 0; x < tw; x++) {
				int i = y * tw + x;
				if (!memcmp(first + 4 * i, mirror + 4 * i, 16)) continue;
				WaterRef r = wrReference(cells, n, &packed, opaque, x, y);
				if (r.kind == 1 && !wrOnScreen(&p, viewProj, opaque, NULL, 1, &r, NULL)) changed++;
			}
		free(mirror);
	}
	mc_gipixel_reflection_light(s, -1, 1);
	// Per texel: its part (-1 masked; 0 on screen, 1 off screen; +2 out of the sun) and the reference, P4 and P1 luminance.
	int *part = malloc(sizeof(int) * tw * th), masked = 0, *where = calloc((size_t)tw * th * 4, sizeof(int));
	double *R = calloc((size_t)tw * th, sizeof(double)), *now = calloc((size_t)tw * th, sizeof(double)),
	       *old = calloc((size_t)tw * th, sizeof(double)), varRef[2] = {0}, varNow[2] = {0};
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			int i = y * tw + x;
			part[i] = -1;
			WaterRef r = wrReference(cells, n, &packed, opaque, x, y);
			if (r.kind != 1) continue;
			int rule = wrOnScreen(&p, viewProj, opaque, NULL, 1, &r, NULL);
			// The texel's ray passes between raster pixels: the reference is the four around it, which must show its face.
			double px = (x + .5) * w / tw - .5, py = (y + .5) * h / th - .5, square = 0;
			int fx = (int)floor(px), fy = (int)floor(py), id = (int)giIndex(r.cell[0], r.cell[1], r.cell[2], n);
			int axis = r.normal[0] != 0 ? 0 : r.normal[1] != 0 ? 1 : 2, face = axis * 2 + (r.normal[axis] < 0);
			bool same = rule >= 0;
			for (int j = 0; j < 4 && same; j++) {
				int ax = fx + (j & 1), ay = fy + (j >> 1);
				if (ax < 0 || ay < 0 || ax >= w || ay >= h) {
					same = false;
					break;
				}
				int k = ay * w + ax;
				same = mirrorIds[k].cell == id && mirrorIds[k].face == face;
				R[i] += .25 * (.2126 * reference[3 * k] + .7152 * reference[3 * k + 1] + .0722 * reference[3 * k + 2]) / frames;
				square += .25 * referenceSquare[k] / frames;
			}
			if (!same) {
				masked++;
				continue;
			}
			double cosine = r.normal[0] * p.lightDir.x + r.normal[1] * p.lightDir.y + r.normal[2] * p.lightDir.z;
			bool shade = !(p.sun.x > 0) || cosine <= 0 || r.shadowed;
			part[i] = (rule ? 0 : 1) + (shade ? 2 : 0);
			where[4 * i] = r.cell[0], where[4 * i + 1] = r.cell[1], where[4 * i + 2] = r.cell[2], where[4 * i + 3] = face;
			now[i] = (.2126 * traced[3 * i] + .7152 * traced[3 * i + 1] + .0722 * traced[3 * i + 2]) / frames;
			old[i] = .2126 * p1[4 * i] + .7152 * p1[4 * i + 1] + .0722 * p1[4 * i + 2];
			varRef[!rule] += fmax(square - R[i] * R[i], 0);
			varNow[!rule] += fmax(tracedSquare[i] / frames - now[i] * now[i], 0);
		}
	// By part, and the two sides (by screen) together.
	double count[6] = {0}, ref[6] = {0}, cur[6] = {0}, prev[6] = {0}, error[6] = {0};
	for (int i = 0; i < tw * th; i++) {
		if (part[i] < 0) continue;
		for (int k = 0; k < 2; k++) {
			int slot = k ? 4 + (part[i] & 1) : part[i];
			count[slot]++;
			ref[slot] += R[i];
			cur[slot] += now[i];
			prev[slot] += old[i];
			double e = R[i] > 1e-3 ? now[i] / R[i] - 1 : 0;
			error[slot] += e * e;
		}
	}
	const char *parts[6] = {"on screen, sunlit", "off screen, sunlit", "on screen, shade", "off screen, shade", "on screen", "off screen"};
	for (int k = 0; k < 6; k++)
		if (count[k])
			printf("WATER_LIGHT %s, %s: %.0f texels, reference %.4f, P4 %.4f (ratio %.3f, texel rms %.3f), P1 %.4f (ratio %.3f)\n",
			       c.label, parts[k], count[k], ref[k] / count[k], cur[k] / count[k], cur[k] / ref[k], sqrt(error[k] / count[k]),
			       prev[k] / count[k], prev[k] / ref[k]);
	// The screen's edge: vertical neighbours on the same face, one lit from the composed frame and one shaded here.
	double edge[2][3] = {{0}};
	int pairs = 0;
	for (int y = 0; y + 1 < th; y++)
		for (int x = 0; x < tw; x++) {
			int a = y * tw + x, b = a + tw;
			if (part[a] < 0 || part[b] < 0 || (part[a] & 1) == (part[b] & 1) || (part[a] & 2) != (part[b] & 2)) continue;
			int on = (part[a] & 1) ? b : a, off = on == a ? b : a;
			edge[0][0] += R[on], edge[0][1] += now[on], edge[0][2] += old[on];
			edge[1][0] += R[off], edge[1][1] += now[off], edge[1][2] += old[off];
			pairs++;
		}
	double step = pairs ? (edge[1][1] / edge[1][0]) / (edge[0][1] / edge[0][0]) : 1;
	double stepP1 = pairs ? (edge[1][2] / edge[1][0]) / (edge[0][2] / edge[0][0]) : 1;
	double onRatio = cur[4] / ref[4], offRatio = cur[5] / ref[5];
	printf("WATER_LIGHT %s: %d texels masked at faces' edges; %d texel pairs across the screen's edge, step (off/on, against "
	       "the reference's) P4 %.3f, P1 %.3f; %d off-screen texels changed between frames; frame-to-frame spread on screen "
	       "P4 %.4f, reference %.4f\n", c.label, masked, pairs, step, stepP1, changed, sqrt(varNow[0] / count[4]),
	       sqrt(varRef[0] / count[4]));
	// Seams between blocks: neighbouring off-screen texels on one plane, on two blocks of it or on one. Light that changes
	// tone from block to block (the per-face paths before the corner cache) makes the first step larger than the second.
	double seam[2][2] = {{0}};
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++)
			for (int k = 0; k < 2; k++) {
				int a = y * tw + x, b = k ? a + tw : a + 1;
				if ((k ? y + 1 >= th : x + 1 >= tw) || part[a] < 0 || part[a] != part[b] || !(part[a] & 1)) continue;
				const int *wa = where + 4 * a, *wb = where + 4 * b;
				int axis = wa[3] >> 1;
				if (wa[3] != wb[3] || wa[axis] != wb[axis] || now[a] + now[b] <= 1e-4) continue;
				bool across = memcmp(wa, wb, 3 * sizeof(int)) != 0;
				seam[across][0] += fabs(now[a] - now[b]) / (.5 * (now[a] + now[b]));
				seam[across][1]++;
			}
	double within = seam[0][1] ? seam[0][0] / seam[0][1] : 0, across = seam[1][1] ? seam[1][0] / seam[1][1] : 0;
	printf("WATER_LIGHT %s: off-screen neighbours on one plane, mean relative step across a block edge %.4f (%.0f pairs), "
	       "inside a block %.4f (%.0f pairs)\n", c.label, across, seam[1][1], within, seam[0][1]);
	check(count[4] > 300 && count[5] > 300 && pairs > 20, "the light case has hits on and off the screen");
	check(fabs(onRatio - 1) <= c.onTolerance, "hits the eye sees match the wall drawn directly");
	check(fabs(offRatio - 1) <= c.offTolerance, "off-screen hits match the wall drawn directly");
	check(!count[3] || fabs(cur[3] / ref[3] - 1) <= c.offTolerance, "off-screen hits in shade match the wall drawn directly");
	check(fabs(step - 1) <= c.offTolerance, "no step in brightness where the screen ends");
	check(changed == 0, "off-screen hits are lit the same every frame");
	check(seam[1][1] > 100 && across <= within + .015, "off-screen light has no seams at block edges");
	check(sqrt(varNow[0] / count[4]) <= 1.1 * sqrt(varRef[0] / count[4]) + 1e-4,
	      "hits read from the composed frame vary no more than the frame itself");
	free(part);
	free(where);
	free(R);
	free(now);
	free(old);
	free(first);
	free(p1);
	free(opaque);
	free(reference);
	free(traced);
	free(tracedSquare);
	free(referenceSquare);
	free(eyeIds);
	free(mirrorIds);
}
// (i) A held camera under TAA's jitter, the water twin of glassreflect.h's case (i): two frames whose projections carry
// different sub-pixel jitter, as ShadeTaa.jitter shifts them (up to half a world pixel each way), with the depth drawn
// through them, give the same mirror texel for texel (both grids): it is traced on the unjittered texel centres
// (giReflectSteady). What may still change from frame to frame is held fixed here: the ripples are the water shader's
// (they shift its lookup of this texture, which they do not enter), and a hit the eye sees reads the composed frame, which
// carries the jitter and the traced light's noise, so on-screen reads are off; hits are lit as P1 did and through the
// corner cache, whose paths are seeded by world corners.
static void wrJitterCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                         GiCell *cells, int n, GiParams *gp, simd_float4x4 proj, int paths, int history) {
	int w = (int)scene.width, h = (int)scene.height;
	_Float16 base[4] = {.5, .5, .5, 1};
	wrScene(cells, n, 1);
	publish(g, cells, gp);
	simd_float4x4 view = wrPitch(16);
	p.view = view;
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, paths, 0);
#ifndef GI_MIRROR_MOTION_BASE
	mc_gipixel_mirror_history(s, history); // (with it, the second frame keeps the first's history: a held view must not change)
#endif
	const float jitter[2][2] = {{.45f, .3f}, {-.4f, -.45f}};
	float *mirror[2];
	for (int f = 0; f < 2; f++) {
		simd_float4x4 shift = matrix_identity_float4x4;
		shift.columns[3].x = 2 * jitter[f][0] / w;
		shift.columns[3].y = 2 * jitter[f][1] / h;
		simd_float4x4 jittered = simd_mul(shift, proj), viewProj = simd_mul(jittered, view);
		p.projection = jittered;
		p.invViewProj = simd_inverse(viewProj);
		p.prevViewProj = viewProj;
		float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
		wrUpload(enc, depth, opaque);
		wrUpload(enc, s->rasterDepth, opaque);
		free(opaque);
		fill(enc, scene, base, 8);
		p.control.z = 5000 + f;
		if (history) p.control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "jittered resolve of the held pool");
		finish(enc);
		mirror[f] = pixels(enc, mc_gipixel_water_reflection());
	}
	int texels = s->w * s->h, water = 0, same = 0, hits = 0;
	for (int i = 0; i < texels; i++) {
		const float *a = mirror[0] + 4 * i, *b = mirror[1] + 4 * i, *a2 = a + 4 * texels, *b2 = b + 4 * texels;
		if (a[3] >= 0 && b[3] >= 0) continue;
		water++;
		hits += a[0] >= 0;
		bool equal = true;
		for (int c = 0; c < 4 && equal; c++)
			equal = fabsf(a[c] - b[c]) <= 1e-3f * fmaxf(1, fabsf(a[c])) && fabsf(a2[c] - b2[c]) <= 1e-3f * fmaxf(1, fabsf(a2[c]));
		same += equal;
	}
	printf("WATER_JITTER %s%s: two jitters, held camera: %d of %d water texels the same (%d hit the wall)\n",
	       paths ? "corner cache" : "P1 light", history ? ", history" : "", same, water, hits);
	check(water > texels / 8 && hits > water / 4 && same >= .999 * water, "a held camera's water mirror does not move with TAA's jitter");
	for (int f = 0; f < 2; f++) free(mirror[f]);
	mc_gipixel_reflection_light(s, -1, 1);
#ifndef GI_MIRROR_MOTION_BASE
	mc_gipixel_mirror_history(s, 0);
#endif
}
static void waterReflectionTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the pool fixture uses the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 0}; // raw: each frame stands alone
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	_Float16 base[4] = {.5, .5, .5, 1};
	struct {
		const char *label;
		int wall;
		float pitch, sun, sky;
		int kind;
		double share;
	} cases[] = {
	    {"emissive wall", 1, 16, 0, 0, 1, .3},
	    {"sunlit wall", 2, 16, 3, .4f, 1, .3},
	    {"shallow, defer", 0, 12, 2, .4f, 3, .9},
	    {"steep, sky", 0, 62, 2, .4f, 2, .9},
	    {"emissive wall at the side", 3, 16, 0, 0, 1, .3},
	};
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 0, 0);
	for (int i = 0; i < 5; i++) {
		wrScene(cells, n, cases[i].wall);
		publish(g, cells, gp);
		simd_float4x4 view = wrPitch(cases[i].pitch), viewProj = simd_mul(proj, view);
		p.view = view;
		p.invViewProj = simd_inverse(viewProj);
		p.prevViewProj = viewProj;
		p.sun = (simd_float4){cases[i].sun, cases[i].sun * .9f, cases[i].sun * .8f, 0};
		p.sky = (simd_float4){cases[i].sky * .5f, cases[i].sky * .7f, cases[i].sky, 0};
		float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
		wrUpload(enc, depth, opaque);
		wrUpload(enc, s->rasterDepth, opaque);
		fill(enc, scene, base, 8);
		p.control.z++;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with the traced water mirror");
		finish(enc);
		GiPixelParams packed = p;
		packed.screen.z = s->w;
		packed.screen.w = s->h;
		wrCompare(enc, cells, n, &packed, opaque, cases[i].label, cases[i].kind, cases[i].share);
		free(opaque);
	}
	// (c2) Waterlogged plants: seagrass keeps only the plant in its cell (no liquid), while the raster draws water over it.
	// A patch of the surface layer stands empty above full water (height 1); its texels must still find the surface at
	// the height of the water beside it, through the patch's top and its sides, not report no water.
	wrScene(cells, n, 1);
	for (int z = 12; z < 20; z++)
		for (int x = 8; x < 14; x++) {
			GiCell *plant = cells + giIndex(x, 8, z, n), *below = cells + giIndex(x, 7, z, n);
			memset(plant, 0, sizeof(*plant));
			plant->sky[0] = 1;
			*below = cells[giIndex(24, 8, 24, n)]; // still water, outside the patch
			below->sky[3] = 1;
		}
	publish(g, cells, gp);
	{
		simd_float4x4 view = wrPitch(16), viewProj = simd_mul(proj, view);
		p.view = view;
		p.invViewProj = simd_inverse(viewProj);
		p.prevViewProj = viewProj;
		p.sun = p.sky = (simd_float4){0};
		float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
		wrUpload(enc, depth, opaque);
		wrUpload(enc, s->rasterDepth, opaque);
		fill(enc, scene, base, 8);
		p.control.z++;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve over waterlogged plants");
		finish(enc);
		float *gpu = pixels(enc, mc_gipixel_water_reflection());
		GiPixelParams packed = p;
		packed.screen.z = s->w;
		packed.screen.w = s->h;
		float eye[3];
		wrEye(&packed, eye);
		int patch = 0, found = 0;
		for (int y = 0; y < s->h; y++)
			for (int x = 0; x < s->w; x++) {
				float px = (x + .5f) * packed.screen.x / packed.screen.z, py = (y + .5f) * packed.screen.y / packed.screen.w, q[3], o[3];
				wrUnproject(&packed, px, py, .5f, q);
				double v[3] = {q[0] - eye[0], q[1] - eye[1], q[2] - eye[2]}, len = sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
				if (v[1] >= 0) continue;
				double ts = (8.875 + packed.grid.y - eye[1]) / v[1] * len;
				double sx = eye[0] - packed.grid.x + v[0] / len * ts, sz = eye[2] - packed.grid.z + v[2] / len * ts;
				if (sx < 8.05 || sx > 13.95 || sz < 12.05 || sz > 19.95) continue;
				float z = opaque[(int)fminf(py, h - 1) * w + (int)fminf(px, w - 1)];
				wrUnproject(&packed, px, py, z, o);
				double limit = ((o[0] - eye[0]) * v[0] + (o[1] - eye[1]) * v[1] + (o[2] - eye[2]) * v[2]) / len;
				if (z <= 0 || ts > limit - .05) continue;
				patch++;
				const float *t = gpu + 4 * (y * s->w + x);
				double height = 8.875 + packed.grid.y - eye[1];
				found += t[3] < 0 && fabs(t[3] - height) <= 1e-3 * fabs(height);
			}
		free(gpu);
		free(opaque);
		printf("WATER_REFLECT waterlogged plants: %d of %d texels over the patch find the water surface\n", found, patch);
		check(patch > 200 && found >= .995 * patch, "water over waterlogged plants keeps its traced mirror");
	}
	// (d) Off: nothing exported or allocated, and the composed frame is the one the switch-on frame composed.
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
	uint64_t frames[2];
	for (int on = 1; on >= 0; on--) {
		mc_gipixel_reflections(s, on);
		fill(enc, scene, base, 8);
		p.control.z = 1000;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with the switch toggled");
		finish(enc);
		float *image = pixels(enc, scene);
		frames[on] = wrHash(image, (size_t)w * h * 4);
		free(image);
	}
	printf("WATER_REFLECT switch off: frame %016llx, on %016llx\n", frames[0], frames[1]);
	check(mc_gipixel_water_reflection() == nil && s->waterReflection == nil, "switch off exports and keeps no mirror");
	check(frames[0] == frames[1], "the traced mirror leaves the composed frame unchanged");
	// (e) A held view under TAA jitter: the same reflection per phase, loop after loop, lit as in the game (the frame
	// number repeats with the phase, so the composed frame that on-screen hits read repeats too).
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, -1, 1);
	const unsigned phases = 8;
	uint64_t first[8];
	int same = 0;
	for (unsigned f = 0; f < 2 * phases; f++) {
		simd_float4x4 now = fixtureJitteredProjection(proj, f, phases, w, h);
		p.invViewProj = simd_inverse(simd_mul(now, view));
		p.prevViewProj = simd_mul(fixtureJitteredProjection(proj, f + phases - 1, phases, w, h), view);
		p.control.z = 2000 + f % phases;
		p.control.w = f == 0;
		fill(enc, scene, base, 8);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "jittered resolve");
		finish(enc);
		float *mirror = pixels(enc, mc_gipixel_water_reflection());
		uint64_t hash = wrHash(mirror, (size_t)s->w * s->h * 4);
		free(mirror);
		if (f < phases) first[f] = hash;
		else same += first[f - phases] == hash;
	}
	printf("WATER_REFLECT held jittered view: %d of %u phases identical in the second loop\n", same, phases);
	check(same == (int)phases, "a held view's traced mirror is identical frame to frame per jitter phase");
	wrJitterCase(s, g, enc, scene, depth, p, cells, n, gp, proj, 0, 0);
	wrJitterCase(s, g, enc, scene, depth, p, cells, n, gp, proj, 8, 0);
	wrJitterCase(s, g, enc, scene, depth, p, cells, n, gp, proj, 8, 8);
	// (f-h) P4: light at the hit.
	wrLookupExact(s, g, enc, scene, depth, p, cells, n, gp, proj);
	wrLightCase(s, g, enc, scene, depth, p, cells, n, gp, proj, (WrLightCase){"lamp-lit wall", 1, .03, .1});
	wrLightCase(s, g, enc, scene, depth, p, cells, n, gp, proj, (WrLightCase){"sunlit wall and shaded underside", 0, .03, .1});
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_reflections(s, 0);
	printf("PASS traced water mirror: emissive and sunlit walls, sky and defer codes, switch off, held jitter\n");
}

// GI_WATER_REFLECT_COST: GPU time of the mirror's own stage and of the whole GI resolve, switch off against on in ABBA
// blocks over the sunlit pool, each frame read alone from the in-game timing readout (mcgitiming.h). Prints medians and
// quartiles and the number of trace texels that found water. GI_WATER_REFLECT_PITCH changes the view (degrees down, 16);
// GI_WATER_REFLECT_P1=1 lights the hits as P1 did, GI_WATER_LIGHT_PATHS sets the paths per off-screen hit. Take the GPU
// timing lock first.
static int wrCompareFloat(const void *a, const void *b) {
	float x = *(const float *)a, y = *(const float *)b;
	return x < y ? -1 : x > y;
}
static void wrQuartiles(float *v, int n, float out[3]) {
	qsort(v, n, sizeof(float), wrCompareFloat);
	out[0] = v[n / 4];
	out[1] = v[n / 2];
	out[2] = v[3 * n / 4];
}
static void waterReflectionCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings.y = 0;
	p.control = (simd_uint4){1, 2, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	float pitch = getenv("GI_WATER_REFLECT_PITCH") ? (float)atof(getenv("GI_WATER_REFLECT_PITCH")) : 16;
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
	if (getenv("GI_WATER_REFLECT_P1")) mc_gipixel_reflection_light(s, 0, 0);
	else if (getenv("GI_WATER_LIGHT_PATHS")) mc_gipixel_reflection_light(s, atoi(getenv("GI_WATER_LIGHT_PATHS")), 1);
	// Warm both states (pipelines, allocations) and start the clock calibration.
	mc_gi_timing_enable(1);
	for (int on = 0; on < 2; on++) {
		mc_gipixel_reflections(s, on);
		for (int i = 0; i < 8; i++) {
			p.control.z++;
			p.control.w = i == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "warm-up resolve");
			finish(enc);
		}
	}
	usleep(30000);
	float *mirror = pixels(enc, mc_gipixel_water_reflection());
	int water = 0;
	for (int i = 0; i < s->w * s->h; i++) water += mirror[4 * i + 3] < 0;
	free(mirror);
	const int blocks = 8, frames = 24;
	float *reflect = calloc(blocks * frames, sizeof(float)), *total[2], *trace[2];
	for (int k = 0; k < 2; k++) {
		total[k] = calloc(blocks * frames, sizeof(float));
		trace[k] = calloc(blocks * frames, sizeof(float));
	}
	int count[2] = {0}, reflectCount = 0;
	for (int b = 0; b < blocks; b++) {
		int on = b % 4 == 1 || b % 4 == 2; // A B B A
		mc_gipixel_reflections(s, on);
		for (int i = 0; i < frames; i++) {
			p.control.z++;
			p.control.w = 0;
			mc_gi_timing_enable(0);
			mc_gi_timing_enable(1);
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "timed resolve");
			finish(enc);
			float v[GI_TIMING_VALUES];
			check(readTimes(v) > 0, "a timed frame reports its stage times");
			if (i < 4) continue; // (each block's first frames settle the switch)
			total[on][count[on]] = v[GI_TIMING_TOTAL];
			trace[on][count[on]++] = v[GI_TIMING_TRACE];
			if (on) reflect[reflectCount++] = v[GI_TIMING_REFLECT];
			else check(v[GI_TIMING_REFLECT] == 0, "no mirror stage while the switch is off");
		}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_reflections(s, 0);
	mc_gipixel_reflection_light(s, -1, 1);
	float q[3], t0[3], t1[3], g0[3], g1[3];
	wrQuartiles(reflect, reflectCount, q);
	wrQuartiles(trace[0], count[0], t0);
	wrQuartiles(trace[1], count[1], t1);
	wrQuartiles(total[0], count[0], g0);
	wrQuartiles(total[1], count[1], g1);
	printf("WATER_REFLECT_COST grid %dx%d (%d texels), %d found water (%.1f%%), pitch %.0f, %d frames per state in ABBA blocks\n", s->w,
	       s->h, s->w * s->h, water, 100.0 * water / (s->w * s->h), pitch, count[1]);
	printf("WATER_REFLECT_COST mirror stage median %.3f ms (quartiles %.3f-%.3f)\n", q[1], q[0], q[2]);
	printf("WATER_REFLECT_COST trace stage off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms\n", t0[1], t0[0], t0[2], t1[1], t1[0], t1[2]);
	printf("WATER_REFLECT_COST GI total off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms\n", g0[1], g0[0], g0[2], g1[1], g1[0], g1[2]);
	free(reflect);
	for (int k = 0; k < 2; k++) {
		free(total[k]);
		free(trace[k]);
	}
}
// The planar mirrors in motion (glassreflect.h's GI_GLASS_MOTION_ONLY and its water twin below). A smooth mirror's ray
// is deterministic, so what a mirror texel shows from one frame to the next should change only as the reflected point
// itself moves across the texel grid. The meter follows each texel's reflected point along its true path: the CPU walks
// the texel's unjittered view ray to the mirror and the mirrored ray to its hit, and the hit seen through the mirror (its
// virtual point: the eye plus the view ray times the whole path) is projected with the previous frame's unjittered camera.
// Last frame's mirror is read there, bilinearly over the texels whose own CPU hit lay on the same face and near the same
// point, and the residual is the change against it, relative to the converged reference of the texel (or a floor of a
// twentieth of the frame's mean, so dark texels do not dominate). The same is reported for the reference sequence itself
// (what sampling a moving image on a fixed grid changes by itself) and, per frame, the error against the reference.
typedef struct {
	int kind;      // 1 a hit the meter judges, 0 none, -1 too close to an edge to call
	int face;      // the face hit: axis * 2 + (positive normal)
	double hit[3]; // grid-local hit point
	double seen[3]; // its virtual point, grid-local: where the mirror shows it
	double path;   // eye to mirror to hit
	int near;      // the hit block emits light (2) or touches one that does (1): where an antialiased edge is brightest
} MmHit;
typedef struct {
	simd_float4x4 steady; // the unjittered camera-relative view-projection
	simd_float4 grid;     // the grid's corner relative to the camera
} MmCamera;
typedef struct {
	double change2, changed, error2, error1, judged, compared;
	double absolute2, referenceSum; // squared error and reference, unscaled: the error rms over the reference's mean
	double nearError2[3], nearCount[3]; // the squared relative error by MmHit.near
	double reference2, referenceJudged;
	double excess2, excessOver, excessJudged; // the change beyond the reference's own change at the same texel pair
	int dropped, expected;
} MmStats;
// Luminance, -1 where the mirror shows nothing.
static double mmLuminance(const float *v) { return .2126 * v[0] + .7152 * v[1] + .0722 * v[2]; }
// The previous frame's value at texel i's reflected point, or -1 where none of the texels around it saw that surface.
static double mmPrevious(const MmHit *now, const MmHit *before, const float *lumBefore, MmCamera camera, int i, int tw, int th,
                         int w, int h, double texelAngle) {
	const MmHit *a = now + i;
	simd_float4 at = {(float)a->seen[0] + camera.grid.x, (float)a->seen[1] + camera.grid.y, (float)a->seen[2] + camera.grid.z, 1};
	simd_float4 clip = simd_mul(camera.steady, at);
	if (clip.w <= 1e-6) return -1;
	double px = (clip.x / clip.w * .5 + .5) * w, py = (clip.y / clip.w * .5 + .5) * h;
	double tx = px * tw / w - .5, ty = py * th / h - .5;
	int fx = (int)floor(tx), fy = (int)floor(ty), axis = a->face >> 1;
	double ax = tx - fx, ay = ty - fy, sum = 0, weights = 0, reach = .02 + 2 * a->path * texelAngle;
	for (int k = 0; k < 4; k++) {
		int x = fx + (k & 1), y = fy + (k >> 1);
		double weight = ((k & 1) ? ax : 1 - ax) * ((k >> 1) ? ay : 1 - ay);
		if (weight <= 0 || x < 0 || y < 0 || x >= tw || y >= th) continue;
		const MmHit *b = before + y * tw + x;
		if (b->kind != 1 || b->face != a->face || fabs(b->hit[axis] - a->hit[axis]) > 1e-3 || lumBefore[y * tw + x] < 0) continue;
		double d = 0;
		for (int c = 0; c < 3; c++) d += (b->hit[c] - a->hit[c]) * (b->hit[c] - a->hit[c]);
		if (sqrt(d) > reach) continue;
		sum += lumBefore[y * tw + x] * weight;
		weights += weight;
	}
	return weights >= .5 ? sum / weights : -1;
}
// One frame of a sequence into st: lum and lumBefore the mirror's luminance (-1 none), reference the converged reference's
// (NULL while measuring the reference itself), referenceBefore its previous frame (for its own change).
static void mmFrame(MmStats *st, const MmHit *now, const MmHit *before, const float *lum, const float *lumBefore,
                    const float *reference, const float *referenceBefore, MmCamera camera, int tw, int th, int w, int h,
                    double texelAngle) {
	double mean = 0;
	int count = 0;
	for (int i = 0; i < tw * th; i++)
		if (now[i].kind == 1 && reference[i] >= 0) {
			mean += reference[i];
			count++;
		}
	double floor = count ? .05 * mean / count : 1e-3;
	for (int i = 0; i < tw * th; i++) {
		if (now[i].kind != 1) continue;
		st->expected++;
		if (lum[i] <= 0) {
			st->dropped++;
			continue;
		}
		double scale = fmax(reference[i], floor);
		if (reference[i] >= 0) {
			st->error2 += (lum[i] - reference[i]) * (lum[i] - reference[i]) / (scale * scale);
			st->error1 += fabs(lum[i] - reference[i]) / scale;
			st->absolute2 += (lum[i] - reference[i]) * (lum[i] - reference[i]);
			st->nearError2[now[i].near] += (lum[i] - reference[i]) * (lum[i] - reference[i]) / (scale * scale);
			st->nearCount[now[i].near]++;
			st->referenceSum += reference[i];
			st->compared++;
		}
		if (!before) continue;
		double previous = mmPrevious(now, before, lumBefore, camera, i, tw, th, w, h, texelAngle);
		if (previous >= 0) {
			double e = fabs(lum[i] - previous) / scale;
			st->change2 += e * e;
			st->changed += e > .1;
			st->judged++;
		}
		if (referenceBefore) {
			double r = mmPrevious(now, before, referenceBefore, camera, i, tw, th, w, h, texelAngle);
			if (r >= 0 && reference[i] >= 0) {
				double e = (reference[i] - r) / scale;
				st->reference2 += e * e;
				st->referenceJudged++;
				if (previous >= 0) {
					double x = fabs((lum[i] - previous) - (reference[i] - r)) / scale;
					st->excess2 += x * x;
					st->excessOver += x > .1;
					st->excessJudged++;
				}
			}
		}
	}
}
static void mmPrint(const char *label, const char *variant, const MmStats *st) {
	printf("%s %s: flicker (change beyond the reference's) rms %.4f, %.2f%% over 10%%; change along the reflected path rms %.4f, "
	       "%.2f%% over 10%% (%.0f texel pairs); against the reference rms %.4f (mean %.4f, over its mean %.4f); the reference's own change rms %.4f; "
	       "%d of %d mirror texels dropped\n",
	       label, variant, st->excessJudged ? sqrt(st->excess2 / st->excessJudged) : 0,
	       st->excessJudged ? 100 * st->excessOver / st->excessJudged : 0, st->judged ? sqrt(st->change2 / st->judged) : 0,
	       st->judged ? 100 * st->changed / st->judged : 0, st->judged, st->compared ? sqrt(st->error2 / st->compared) : 0,
	       st->compared ? st->error1 / st->compared : 0,
	       st->referenceSum > 0 ? sqrt(st->absolute2 * st->compared) / st->referenceSum : 0, st->referenceJudged ? sqrt(st->reference2 / st->referenceJudged) : 0,
	       st->dropped, st->expected);
}
static void mmPrintNear(const char *label, const char *variant, const MmStats *st) {
	printf("%s %s: error rms by place: away from emitters %.4f (%.0f), beside one %.4f (%.0f), on one %.4f (%.0f)\n", label, variant,
	       sqrt(st->nearError2[0] / fmax(st->nearCount[0], 1)), st->nearCount[0], sqrt(st->nearError2[1] / fmax(st->nearCount[1], 1)),
	       st->nearCount[1], sqrt(st->nearError2[2] / fmax(st->nearCount[2], 1)), st->nearCount[2]);
}
static double mmChange(const MmStats *st) { return st->judged ? sqrt(st->change2 / st->judged) : 0; }
static double mmFlicker(const MmStats *st) { return st->excessJudged ? sqrt(st->excess2 / st->excessJudged) : 0; }
static double mmMeanError(const MmStats *st) { return st->compared ? st->error1 / st->compared : 0; }
static double mmNormalError(const MmStats *st) { return st->referenceSum > 0 ? sqrt(st->absolute2 * st->compared) / st->referenceSum : 0; }
static double mmError(const MmStats *st) { return st->compared ? sqrt(st->error2 / st->compared) : 0; }
// The motion cases: 0 held (TAA's jitter only); 1 walking and 2 running at 60 frames a second, 3 and 4 at 120. Frames 1-32
// strafe sideways (4.3 or 5.6 blocks a second), 33-63 turn (45 or 90 degrees a second).
static const char *const mmCaseNames[] = {"held", "walking 60 fps", "running 60 fps", "walking 120 fps", "running 120 fps"};
static void mmMotion(int which, int frame, float *offset, float *yaw) {
	float speed = which == 0 ? 0 : (which & 1) ? 4.3f : 5.6f, turn = which == 0 ? 0 : (which & 1) ? 45 : 90;
	float fps = which >= 3 ? 120 : 60;
	int strafe = frame < 32 ? frame : 32, turning = frame < 32 ? 0 : frame - 32;
	*offset = speed / fps * strafe;
	*yaw = -turn / fps * turning;
}
// The camera of a meter frame: base view rotation times yaw, camera moved by offset blocks along x (the grid's corner moves
// the other way), the projection jittered as ShadeTaa does, the previous frame's jittered view-projection as the
// reprojection (shifted by the camera's move, as ShadeFrameUpdater does).
static MmCamera mmSetCamera(GiPixelParams *p, simd_float4x4 proj, simd_float4x4 view, simd_float4 grid, float offset,
                            unsigned frame, int w, int h, bool first, simd_float4x4 *previousJittered, float *previousOffset) {
	simd_float4x4 jittered = fixtureJitteredProjection(proj, frame, 32, w, h), viewProj = simd_mul(jittered, view);
	p->grid = grid;
	p->grid.x -= offset;
	p->view = view;
	p->projection = jittered;
	p->invViewProj = simd_inverse(viewProj);
	simd_float4x4 move = matrix_identity_float4x4;
	move.columns[3].x = offset - *previousOffset;
	p->prevViewProj = first ? viewProj : simd_mul(*previousJittered, move);
	*previousJittered = viewProj;
	*previousOffset = offset;
	return (MmCamera){simd_mul(proj, view), p->grid};
}
// The water twin of glassreflect.h's GI_GLASS_MOTION_ONLY (GI_WATER_MOTION_ONLY, run by glassMotion with water set): the
// pool with the wall of case (g, h) lit at night by the lamp of case (g), the riverbed and wall in a block checker of albedo
// .65 and .18 with the 16-texel texture of glMotionScene, under the eye pitched down 16 degrees. The wall is in view as well
// as in the water, so many hits read the composed frame (giReflectOnScreen).
static void wrMotionScene(GiCell *cells, int n) {
	wrScene(cells, n, 2);
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				if (c->albedo[3] != 1) continue;
				float a = ((x + y + z) & 1) ? .65f : .18f;
				c->albedo[0] = a;
				c->albedo[1] = a * .9f;
				c->albedo[2] = a * .8f;
				for (int f = 0; f < 6; f++) {
					c->faces[f][0] = c->albedo[0];
					c->faces[f][1] = c->albedo[1];
					c->faces[f][2] = c->albedo[2];
					c->faces[f][3] = 2 + f / 2;
				}
			}
	for (int k = 0; k < 3; k++) cells[giIndex(14, 12, 7, n)].emission[k] = 40;
}
// The meter's CPU hit of trace texel (tx, ty) on p's unjittered rays (wrReference's walk).
static MmHit wrMotionHit(const GiCell *cells, int n, const GiPixelParams *p, const float *depth, int tx, int ty) {
	MmHit r = {0};
	WaterRef w = wrReference(cells, n, p, depth, tx, ty);
	if (w.kind != 1) {
		r.kind = w.kind == -1 ? -1 : 0;
		return r;
	}
	float px = (tx + .5f) * p->screen.x / p->screen.z, py = (ty + .5f) * p->screen.y / p->screen.w, eye[3], q[3];
	wrEye(p, eye);
	wrUnproject(p, px, py, .5f, q);
	double view[3], len = 0;
	for (int k = 0; k < 3; k++) {
		view[k] = q[k] - eye[k];
		len += view[k] * view[k];
	}
	len = sqrt(len);
	r.kind = 1;
	int axis = w.normal[0] != 0 ? 0 : w.normal[1] != 0 ? 1 : 2;
	r.face = 2 * axis + (w.normal[axis] > 0);
	r.path = w.ts + w.t;
	for (int dz = -1; dz <= 1; dz++)
		for (int dy = -1; dy <= 1; dy++)
			for (int dx = -1; dx <= 1; dx++) {
				int x = w.cell[0] + dx, y = w.cell[1] + dy, z = w.cell[2] + dz;
				if (x < 0 || y < 0 || z < 0 || x >= n || y >= n || z >= n) continue;
				const GiCell *c = cells + giIndex(x, y, z, n);
				if (c->emission[0] + c->emission[1] + c->emission[2] > 0) r.near = MAX(r.near, dx || dy || dz ? 1 : 2);
			}
	for (int k = 0; k < 3; k++) {
		r.hit[k] = w.hit[k];
		r.seen[k] = eye[k] - p->grid[k] + view[k] / len * r.path;
	}
	return r;
}
