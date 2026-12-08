// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_REFRACTION_ONLY, GI_CAUSTICS_ONLY, GI_REFRACTION_COST and GI_REFRACTION_HASH: refraction where a ray changes medium
// and the caustics (mcopt.shade.ptgi.test.refraction and .caustics; ptgi_refraction.metal, ptgi_water_refraction.metal,
// water.metal constants 63 and 65).
//
// A deep pool: the bed's top at y=6, full water in y=6 and 7, still water of height .875 in y=8, so the surface is the
// plane y=8.875 (exact in half and float); a dry bank along x < 3 up to y=9. Each check compares the refracted view's
// texture (ptgi_water_refraction.metal has the encoding) with a CPU reference built from Snell's law in double with the
// index the kernel takes from the surface table (water F0 .02, n = (1 + sqrt .02) / (1 - sqrt .02)):
//  (a) from above: every texel whose view ray meets the pool's surface sees the bed point the bent ray reaches, at the
//      raster position its projection gives (on-screen hits) within a fifteenth of a pixel, with the bent ray's length in
//      the water, or a lit off-screen hit where the eye does not see that point;
//  (b) from below (the eye in the water, looking up): inside Snell's window the ray leaves into the air (the sky here),
//      past the critical angle it is reflected whole (negative share) with the reflected ray's length to the bed;
//  (c) the sun under water: an overhang over the pool shades the bed where the refracted sun puts its shadow, not where
//      the straight sun would (off-screen hits lit by the sun alone), at (1 - F) of the sun across a level bed;
//  (d) switched off: nothing exported or kept, and a frame after it equals one before it was ever on, bit for bit;
//  (e) a held jittered view gives the same texture per phase over two loops; no non-finite value and no lone bright texel;
//  rays rising out of the water bend (Fresnel's share through with n^2, else reflected; always past the critical angle): a
//  dark bed under the sky then receives the sky times the mean transmission through the surface;
//  (g) glass: through a wall of full glass blocks the scene shifts as the slab shifts it; panes are left alone.
// GI_CAUSTICS_ONLY measures, on the GPU with the author's shadeCausticFocus taken from shade_m2.metal, that the caustics
// over their mean (shadeCausticMean) keep the light: their mean over the bottom and the water clock is 1 at every depth,
// and over one 16x16-block patch at one instant within 3%; the author's 0.8 factor is printed beside for comparison.
#include <float.h>

static const double rfWaterIndex = (1 + 0.14142135623730951) / (1 - 0.14142135623730951); // F0 .02
static const double rfSurface = 8.875, rfBed = 6;

static void rfScene(GiCell *cells, int n, bool overhang, float density) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				if (y <= 5 || (y <= 8 && x < 3)) {
					// a checker, so that a misplaced lookup would change colour
					bool odd = ((x + z) & 1) != 0;
					c->albedo[0] = odd ? .5f : .3f;
					c->albedo[1] = .4f;
					c->albedo[2] = odd ? .2f : .35f;
					c->albedo[3] = 1;
				} else if (y <= 8) {
					c->albedo[0] = .1f * density; // water's optical density
					c->albedo[1] = .05f * density;
					c->albedo[2] = .02f * density;
					c->sky[2] = 2;
					c->sky[3] = y == 8 ? .875f : 1;
				}
			}
	if (overhang)
		for (int z = 0; z < n; z++)
			for (int x = 10; x < 14; x++) {
				GiCell *c = cells + giIndex(x, 12, z, n);
				memset(c, 0, sizeof(*c));
				c->sky[0] = 1;
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .4f;
				c->albedo[3] = 1;
			}
}
// Snell at the flat surface (normal facing d), as giRefract: false on total internal reflection (t is then the mirror ray).
static bool rfRefract(const double d[3], const double normal[3], double eta, double t[3], double *transmitted) {
	double cosI = -(d[0] * normal[0] + d[1] * normal[1] + d[2] * normal[2]);
	double sin2T = eta * eta * (1 - cosI * cosI);
	if (sin2T >= 1) {
		for (int k = 0; k < 3; k++) t[k] = d[k] + 2 * cosI * normal[k];
		if (transmitted) *transmitted = 0;
		return false;
	}
	double cosT = sqrt(1 - sin2T), len = 0;
	for (int k = 0; k < 3; k++) {
		t[k] = eta * d[k] + (eta * cosI - cosT) * normal[k];
		len += t[k] * t[k];
	}
	for (int k = 0; k < 3; k++) t[k] /= sqrt(len);
	double f0 = (eta - 1) / (eta + 1);
	f0 *= f0;
	double m = 1 - (eta > 1 ? cosT : cosI);
	if (transmitted) *transmitted = 1 - (f0 + (1 - f0) * m * m * m * m * m);
	return true;
}
static void rfViewRay(const GiPixelParams *p, int tx, int ty, double eye[3], double view[3], float *px, float *py) {
	float e[3], q[3];
	wrEye(p, e);
	*px = (tx + .5f) * p->screen.x / p->screen.z;
	*py = (ty + .5f) * p->screen.y / p->screen.w;
	wrUnproject(p, *px, *py, .5f, q);
	double len = 0;
	for (int k = 0; k < 3; k++) {
		eye[k] = e[k];
		view[k] = q[k] - e[k];
		len += view[k] * view[k];
	}
	for (int k = 0; k < 3; k++) view[k] /= sqrt(len);
}
// The first opaque distance from a grid-local point along d (rays leaving the volume: -1).
static double rfFirstHit(const GiCell *cells, int n, const double o[3], const double d[3]) {
	int cell[3];
	double normal[3], near;
	return wrWalk(cells, n, o, d, 1e9, cell, normal, &near);
}
static void rfPrepare(Enc *enc, GiPixel *s, GiPixelParams *p, id<MTLTexture> depth, GiCell *cells, int n, simd_float4x4 proj,
                      float pitch, simd_float4x4 *viewProjOut, float **opaqueOut) {
	simd_float4x4 view = wrPitch(pitch), viewProj = simd_mul(proj, view);
	p->view = view;
	p->invViewProj = simd_inverse(viewProj);
	p->prevViewProj = viewProj;
	float *opaque = wrDepth(cells, n, p, viewProj, (int)depth.width, (int)depth.height);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	*viewProjOut = viewProj;
	*opaqueOut = opaque;
}
static uint64_t rfHash(const float *v, size_t count) { return wrHash(v, count); }

#ifndef GI_REFRACTION_BASE
static float *rfResolve(Enc *enc, GiPixel *s, GiState *g, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, const char *what) {
	_Float16 base[4] = {.5, .5, .5, 1};
	fill(enc, scene, base, 8);
	p->control.z++;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, p) >= 1, what);
	finish(enc);
	id<MTLTexture> t = mc_gipixel_water_refraction();
	check(t != nil, "the switch exports this frame's refracted view");
	check((int)t.width == s->w && (int)t.height == 2 * s->h, "the refracted view covers the trace grid twice");
	return pixels(enc, t);
}

// (a) From above.
static void rfAbove(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                    int n, GiParams *gp, simd_float4x4 proj) {
	rfScene(cells, n, false, 1);
	publish(g, cells, gp);
	p.sun = (simd_float4){2, 1.8f, 1.6f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	simd_float4x4 viewProj;
	float *opaque;
	rfPrepare(enc, s, &p, depth, cells, n, proj, 34, &viewProj, &opaque);
	float *gpu = rfResolve(enc, s, g, scene, depth, &p, "resolve with the refracted view from above");
	GiPixelParams packed = p;
	packed.screen.z = s->w;
	packed.screen.w = s->h;
	int w = (int)p.screen.x, h = (int)p.screen.y, tw = s->w, th = s->h;
	int counted = 0, matched = 0, onScreen = 0, offScreen = 0, masked = 0, bad = 0, keyBad = 0;
	double worstPixel = 0, worstPath = 0, straightShift = 0;
	const double up[3] = {0, 1, 0};
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			double eye[3], view[3], local[3];
			float px, py;
			rfViewRay(&packed, x, y, eye, view, &px, &py);
			for (int k = 0; k < 3; k++) local[k] = eye[k] - packed.grid[k];
			const float *a = gpu + 4 * (y * tw + x), *e = gpu + 4 * ((y + th) * tw + x);
			if (view[1] >= 0) continue;
			double ts = (rfSurface - local[1]) / view[1], S[3];
			for (int k = 0; k < 3; k++) S[k] = local[k] + view[k] * ts;
			if (S[0] < 3.05 || S[2] < .05 || S[0] > n - .05 || S[2] > n - .05) {
				masked += a[3] != 0;
				continue;
			}
			double t[3];
			rfRefract(view, up, 1 / rfWaterIndex, t, NULL);
			double tb = (rfSurface - rfBed) / -t[1], P[3];
			for (int k = 0; k < 3; k++) P[k] = S[k] + t[k] * tb;
			if (P[0] < 3.1 || P[2] < .1 || P[0] > n - .1 || P[2] > n - .1 || fabs(P[0] - round(P[0])) < .02 || fabs(P[2] - round(P[2])) < .02) {
				masked++;
				continue;
			}
			// Does the eye see P? Its first opaque hit along the straight line to it, within .02.
			double toP[3], dist = 0;
			for (int k = 0; k < 3; k++) {
				toP[k] = P[k] - local[k];
				dist += toP[k] * toP[k];
			}
			dist = sqrt(dist);
			for (int k = 0; k < 3; k++) toP[k] /= dist;
			double first = rfFirstHit(cells, n, local, toP);
			simd_float4 clip = simd_mul(viewProj, (simd_float4){P[0] + packed.grid.x, P[1] + packed.grid.y, P[2] + packed.grid.z, 1});
			double qx = (clip.x / clip.w * .5 + .5) * w, qy = (clip.y / clip.w * .5 + .5) * h;
			bool inside = qx > 1.5 && qy > 1.5 && qx < w - 1.5 && qy < h - 1.5;
			bool sees = first > 0 && fabs(first - dist) < .02;
			if ((first > 0 && fabs(first - dist) >= .02 && fabs(first - dist) < .3) || (inside != (qx > 0 && qy > 0 && qx < w && qy < h))) {
				masked++;
				continue;
			}
			counted++;
			double height = rfSurface + packed.grid.y - eye[1];
			bool key = a[3] < 0 && fabs(a[3] - height) <= 1e-3 * fabs(height);
			keyBad += !key;
			bool ok = key;
			double path = sqrt((P[0] - S[0]) * (P[0] - S[0]) + (P[1] - S[1]) * (P[1] - S[1]) + (P[2] - S[2]) * (P[2] - S[2]));
			if (sees && inside) {
				double ox = qx - px, oy = qy - py, err = hypot(e[0] - ox, e[1] - oy);
				worstPixel = fmax(worstPixel, err);
				ok &= a[0] == -3 && err <= .067 + 1e-3 * hypot(ox, oy);
				onScreen += ok;
				// how far the straight (unbent) view would have looked from here
				double straightT = (rfBed - local[1]) / view[1];
				simd_float4 c2 = simd_mul(viewProj, (simd_float4){local[0] + view[0] * straightT + packed.grid.x, rfBed + packed.grid.y,
				                                                  local[2] + view[2] * straightT + packed.grid.z, 1});
				straightShift = fmax(straightShift, hypot((c2.x / c2.w * .5 + .5) * w - qx, (c2.y / c2.w * .5 + .5) * h - qy));
			} else {
				ok &= a[0] >= 0 && isfinite(a[0]) && isfinite(a[1]) && isfinite(a[2]);
				offScreen += ok;
			}
			double ep = fabs(e[2] - path);
			worstPath = fmax(worstPath, ep / path);
			ok &= ep <= 2e-3 * path + 1e-2 && fabs(e[3] - fmin(fmax(fmin(fmin(P[0], n - P[0]), fmin(P[2], n - P[2])) / 3, 0), 1)) <= 2e-3;
			if (!ok && bad++ < 4)
				fprintf(stderr, "REFRACTION above texel %d,%d gpu (%.4f,%.4f,%.4f,%.4f | %.3f,%.3f,%.4f,%.4f) expected %s offset %.3f,%.3f path %.4f\n",
				        x, y, a[0], a[1], a[2], a[3], e[0], e[1], e[2], e[3], sees && inside ? "on screen" : "lit", qx - px, qy - py, path);
			matched += ok;
		}
	free(gpu);
	free(opaque);
	// The still water above each column (gi_water_columns), which the terrain passes read for the sun under water: the
	// pool's columns hold its surface (8.875) and bottom (6), the bank's none; its corner is the scene's world origin.
	float origin[4];
	id<MTLTexture> columns = mc_gipixel_water_columns(origin);
	check(columns != nil && (int)columns.width == n && (int)columns.height == n, "the refraction switch publishes the water columns");
	int pitch = (int)((columns.width * 8 + 255) & ~255);
	id<MTLBuffer> rb = [enc->ctx->device newBufferWithLength:pitch * columns.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> bc = [mc_frame_cmd(enc) blitCommandEncoder];
	[bc copyFromTexture:columns sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(n, n, 1)
	           toBuffer:rb destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:pitch * n];
	[bc endEncoding];
	finish(enc);
	float *col = calloc((size_t)n * n * 2, sizeof(float));
	for (int z = 0; z < n; z++) memcpy(col + 2 * z * n, (char *)rb.contents + z * pitch, (size_t)n * 8);
	[rb release];
	int columnsRight = 0;
	for (int z = 0; z < n; z++)
		for (int x = 0; x < n; x++) {
			const float *v = col + 2 * (z * n + x);
			columnsRight += x < 3 ? v[0] == -1 && v[1] == -1 : v[0] == 8.875f && v[1] == 6;
		}
	free(col);
	printf("REFRACTION water columns: %d of %d right, corner (%.0f, %.0f, %.0f) side %.0f\n", columnsRight, n * n, origin[0], origin[1], origin[2], origin[3]);
	check(columnsRight == n * n && origin[3] == n && origin[0] == gp->worldOrigin[0] && origin[1] == gp->worldOrigin[1] && origin[2] == gp->worldOrigin[2],
	      "every column holds the still water above it, at the scene's corner");
	printf("REFRACTION from above: %d of %d texels match (%d on screen, %d lit off screen), %d masked, %d wrong surface key; worst "
	       "offset error %.4f px, worst path error %.2e relative; the bend moves the bed up to %.1f px from the straight view\n",
	       matched, counted, onScreen, offScreen, masked, keyBad, worstPixel, worstPath, straightShift);
	check(counted > tw * th / 8, "the view shows enough of the pool to judge");
	check(matched >= .995 * counted, "a point on the bed appears where Snell's law puts it on at least 99.5% of texels");
	check(onScreen > counted / 4 && offScreen > 50, "the view has bent hits on and off the screen");
	check(straightShift > 4, "the case tells the bent view from the straight one");
}
// (b) From below: the eye in the water at y=7, looking up.
static void rfBelow(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                    int n, GiParams *gp, simd_float4x4 proj) {
	rfScene(cells, n, false, 1);
	publish(g, cells, gp);
	p.grid = (simd_float4){-16, -7.25f, -24, n};
	p.sun = (simd_float4){2, 1.8f, 1.6f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	simd_float4x4 viewProj;
	float *opaque;
	rfPrepare(enc, s, &p, depth, cells, n, proj, -38, &viewProj, &opaque);
	float *gpu = rfResolve(enc, s, g, scene, depth, &p, "resolve with the refracted view from below");
	GiPixelParams packed = p;
	packed.screen.z = s->w;
	packed.screen.w = s->h;
	int tw = s->w, th = s->h;
	int counted = 0, matched = 0, window = 0, whole = 0, masked = 0, bad = 0;
	double worstPath = 0;
	const double down[3] = {0, -1, 0};
	double critical = asin(1 / rfWaterIndex) * 180 / M_PI;
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			double eye[3], view[3], local[3];
			float px, py;
			rfViewRay(&packed, x, y, eye, view, &px, &py);
			for (int k = 0; k < 3; k++) local[k] = eye[k] - packed.grid[k];
			if (view[1] <= 0) continue;
			double ts = (rfSurface - local[1]) / view[1], S[3];
			for (int k = 0; k < 3; k++) S[k] = local[k] + view[k] * ts;
			const float *a = gpu + 4 * (y * tw + x), *e = gpu + 4 * ((y + th) * tw + x);
			double angle = acos(fmin(view[1], 1)) * 180 / M_PI;
			if (S[0] < 3.05 || S[2] < .05 || S[0] > n - .05 || S[2] > n - .05 || fabs(angle - critical) < .05) {
				masked++;
				continue;
			}
			double t[3];
			bool through = rfRefract(view, down, rfWaterIndex, t, NULL);
			double height = rfSurface + packed.grid.y - eye[1];
			bool ok = a[3] > 0 && fabs(a[3] - height) <= 1e-3 * fabs(height);
			if (through) {
				// out into the air: nothing above the pool, so the sky through the top, or deferred through a side
				double exits[3];
				for (int k = 0; k < 3; k++) exits[k] = (t[k] >= 0 ? n - S[k] : S[k]) / fmax(fabs(t[k]), 1e-7);
				double sideways = fmin(exits[0], exits[2]);
				if (fabs(exits[1] - sideways) < .05) {
					masked++;
					continue;
				}
				ok &= e[3] > 0 && a[0] == (exits[1] <= sideways ? -1 : -2);
				window += ok;
			} else {
				double path = (rfSurface - rfBed) / -t[1], P[3];
				for (int k = 0; k < 3; k++) P[k] = S[k] + t[k] * path;
				if (P[0] < 3.1 || P[2] < .1 || P[0] > n - .1 || P[2] > n - .1) {
					masked++;
					continue;
				}
				double ep = fabs(e[2] - path);
				worstPath = fmax(worstPath, ep / path);
				ok &= e[3] < 0 && (a[0] >= 0 || a[0] == -3) && ep <= 2e-3 * path + 1e-2;
				whole += ok;
			}
			counted++;
			if (!ok && bad++ < 4)
				fprintf(stderr, "REFRACTION below texel %d,%d gpu (%.4f,%.4f,%.4f,%.4f | %.3f,%.3f,%.4f,%.4f) expected %s, %.2f degrees from the normal\n",
				        x, y, a[0], a[1], a[2], a[3], e[0], e[1], e[2], e[3], through ? "the window" : "total reflection", angle);
			matched += ok;
		}
	free(gpu);
	free(opaque);
	printf("REFRACTION from below: %d of %d texels match (%d through Snell's window, %d totally reflected; critical angle %.2f "
	       "degrees), %d masked, worst reflected path error %.2e relative\n", matched, counted, window, whole, critical, masked, worstPath);
	check(window > counted / 10 && whole > counted / 10, "the view from below sees both the window and total reflection");
	check(matched >= .995 * counted, "Snell's window and total internal reflection from below match on at least 99.5% of texels");
}
// (c) The sun under water: off-screen hits lit by the sun alone (no paths, no on-screen reads, no sky), clear water.
static void rfSun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                  int n, GiParams *gp, simd_float4x4 proj) {
	rfScene(cells, n, true, 0);
	publish(g, cells, gp);
	double l[3] = {.62, .55, 0}, ll = sqrt(l[0] * l[0] + l[1] * l[1]);
	l[0] /= ll;
	l[1] /= ll;
	p.lightDir = (simd_float4){(float)l[0], (float)l[1], 0, 0};
	p.sun = (simd_float4){2, 1.8f, 1.6f, 0};
	p.sky = (simd_float4){0};
	mc_gipixel_reflection_light(s, 0, 0);
	p.grid.x = -7; // (the eye above x 7: the overhang's shadow on the bed, x 3 to 9, in view)
	simd_float4x4 viewProj;
	float *opaque;
	rfPrepare(enc, s, &p, depth, cells, n, proj, 40, &viewProj, &opaque);
	float *gpu = rfResolve(enc, s, g, scene, depth, &p, "resolve with the sun under water");
	mc_gipixel_reflection_light(s, -1, 1);
	GiPixelParams packed = p;
	packed.screen.z = s->w;
	packed.screen.w = s->h;
	int tw = s->w, th = s->h;
	const double up[3] = {0, 1, 0}, lIn[3] = {-l[0], -l[1], 0};
	double lw[3], T;
	rfRefract(lIn, up, 1 / rfWaterIndex, lw, &T);
	for (int k = 0; k < 3; k++) lw[k] = -lw[k];
	int counted = 0, matched = 0, lit = 0, shaded = 0, differs = 0, masked = 0, bad = 0;
	double worst = 0;
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			double eye[3], view[3], local[3];
			float px, py;
			rfViewRay(&packed, x, y, eye, view, &px, &py);
			for (int k = 0; k < 3; k++) local[k] = eye[k] - packed.grid[k];
			if (view[1] >= 0) continue;
			double ts = (rfSurface - local[1]) / view[1], S[3], t[3];
			for (int k = 0; k < 3; k++) S[k] = local[k] + view[k] * ts;
			if (S[0] < 3.05 || S[2] < .05 || S[0] > n - .05 || S[2] > n - .05) continue;
			double seen = rfFirstHit(cells, n, local, view);
			if (seen > 0 && seen < ts + .05) continue; // (the overhang hides the surface there)
			rfRefract(view, up, 1 / rfWaterIndex, t, NULL);
			double tb = (rfSurface - rfBed) / -t[1], P[3];
			for (int k = 0; k < 3; k++) P[k] = S[k] + t[k] * tb;
			if (P[0] < 3.1 || P[2] < .1 || P[0] > n - .1 || P[2] > n - .1 || fabs(P[0] - round(P[0])) < .02 || fabs(P[2] - round(P[2])) < .02) continue;
			// lit by the refracted sun: up to the surface, then straight; tested at P and around it (edges are masked)
			int litRef = 0, litStraight = 0;
			for (int j = 0; j < 5; j++) {
				double q[3] = {P[0] + (j == 1 ? .04 : j == 2 ? -.04 : 0), rfBed + .003, P[2] + (j == 3 ? .04 : j == 4 ? -.04 : 0)};
				double up2 = (rfSurface - q[1]) / lw[1], out[3];
				for (int k = 0; k < 3; k++) out[k] = q[k] + lw[k] * up2;
				litRef += rfFirstHit(cells, n, out, l) < 0;
				litStraight += rfFirstHit(cells, n, q, l) < 0;
			}
			const float *a = gpu + 4 * (y * tw + x);
			if ((litRef != 0 && litRef != 5) || a[0] == -3) {
				masked++;
				continue;
			}
			counted++;
			bool on = litRef == 5;
			differs += on != (litStraight == 5);
			const GiCell *c = cells + giIndex((int)floor(P[0]), 5, (int)floor(P[2]), n);
			bool ok = a[0] >= 0;
			for (int k = 0; k < 3 && ok; k++) {
				double expected = on ? c->albedo[k] * p.sun[k] * T * l[1] : 0;
				double err = fabs(a[k] - expected);
				worst = fmax(worst, err / (expected + 1e-3));
				ok &= err <= 2e-3 * expected + 2e-3;
			}
			lit += on && ok;
			shaded += !on && ok;
			if (!ok && bad++ < 4)
				fprintf(stderr, "REFRACTION sun texel %d,%d gpu (%.4f,%.4f,%.4f) expected %s (straight sun: %s)\n", x, y, a[0], a[1], a[2],
				        on ? "lit" : "shaded", litStraight == 5 ? "lit" : "shaded");
			matched += ok;
		}
	free(gpu);
	free(opaque);
	printf("REFRACTION sun under water: %d of %d bed texels match (%d lit at (1 - F) = %.4f of the level sun, %d in the overhang's "
	       "refracted shadow), %d where the straight sun would light or shade otherwise, %d masked, worst %.2e relative\n",
	       matched, counted, lit, T, shaded, differs, masked, worst);
	check(lit > 100 && shaded > 100, "the bed shows sun and the overhang's shadow");
	check(differs > 50, "the case tells the refracted shadow from the straight one");
	check(matched >= .995 * counted, "underwater shadows fall where refraction puts them, at (1 - F) of the sun");
}
// (d, e) Off, held jitter, no specks.
static void rfStates(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     int n, GiParams *gp, simd_float4x4 proj) {
	int w = (int)scene.width, h = (int)scene.height;
	rfScene(cells, n, true, 1);
	publish(g, cells, gp);
	p.sun = (simd_float4){2, 1.8f, 1.6f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	simd_float4x4 viewProj;
	float *opaque;
	rfPrepare(enc, s, &p, depth, cells, n, proj, 30, &viewProj, &opaque);
	free(opaque);
	// raster guides (wrRaster), so the bed and banks are receivers of the trace and the refracted sun reaches its frame
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	p.control.y = 2;
	_Float16 base[4] = {.5, .5, .5, 1};
	uint64_t before = 0, after = 0, onFrame = 0;
	double rawMean[3];
	for (int pass = 0; pass < 3; pass++) {
		mc_gipixel_refraction(s, pass == 1);
		free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
		p.control.z = 5000;
		p.control.w = 1;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with the switch toggled");
		finish(enc);
		float *image = pixels(enc, scene), *raw = pixels(enc, s->raw);
		uint64_t hsh = rfHash(image, (size_t)w * h * 4) ^ (rfHash(raw, (size_t)s->w * s->h * 4) * 31);
		double sum = 0;
		for (int i = 0; i < s->w * s->h; i++) sum += isfinite(raw[4 * i]) ? raw[4 * i] + raw[4 * i + 1] + raw[4 * i + 2] : 1e9;
		rawMean[pass] = sum / (s->w * s->h);
		free(image);
		free(raw);
		if (pass == 0) before = hsh;
		else if (pass == 1) onFrame = hsh;
		else after = hsh;
	}
	free(ids);
	printf("REFRACTION switch: frame before %016llx, on %016llx, after %016llx\n", before, onFrame, after);
	check(mc_gipixel_water_refraction() == nil && s->waterRefraction == nil, "switch off exports and keeps no refracted view");
	check(before == after, "a frame after the switch was on equals one before, bit for bit");
	check(onFrame != before, "the switch changes the traced light under water (the refracted sun)");
	printf("REFRACTION traced light, mean of the raw frame: off %.5f, on %.5f (x%.4f)\n", rawMean[0], rawMean[1], rawMean[1] / rawMean[0]);
	// (with the bent rays the traced light under water rises: past the critical angle a rising ray no longer escapes to the
	// sky but is reflected onto the sunlit bed, as the surface seen from below mirrors the bottom; the bias guard is part e)
	check(isfinite(rawMean[1]) && rawMean[1] > .85 * rawMean[0] && rawMean[1] < 1.6 * rawMean[0], "the refraction keeps the traced light within reason");
	// (e) a held jittered view: the same texture per phase, loop after loop; finite, no lone bright texel
	mc_gipixel_refraction(s, 1);
	const unsigned phases = 8;
	uint64_t first[8];
	int same = 0, lone = 0, nonfinite = 0, litTexels = 0;
	simd_float4x4 view = p.view;
	for (unsigned f = 0; f < 2 * phases; f++) {
		simd_float4x4 now = fixtureJitteredProjection(proj, f, phases, w, h);
		p.invViewProj = simd_inverse(simd_mul(now, view));
		p.prevViewProj = simd_mul(fixtureJitteredProjection(proj, f + phases - 1, phases, w, h), view);
		p.control.z = 6000 + f % phases;
		p.control.w = f == 0;
		fill(enc, scene, base, 8);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "jittered resolve");
		finish(enc);
		float *t = pixels(enc, mc_gipixel_water_refraction());
		uint64_t hsh = rfHash(t, (size_t)s->w * s->h * 8);
		if (f < phases) first[f] = hsh;
		else same += first[f - phases] == hsh;
		if (f == 0)
			for (int y = 1; y < s->h - 1; y++)
				for (int x = 1; x < s->w - 1; x++) {
					const float *v = t + 4 * (y * s->w + x);
					for (int k = 0; k < 8; k++) nonfinite += !isfinite(t[4 * ((y + (k >> 2) * s->h) * s->w + x) + (k & 3)]);
					if (v[0] < 0) continue;
					litTexels++;
					float centre = v[0] + v[1] + v[2], most = 0;
					int around = 0;
					for (int dy = -1; dy <= 1; dy++)
						for (int dx = -1; dx <= 1; dx++) {
							const float *u = t + 4 * ((y + dy) * s->w + x + dx);
							if ((dx || dy) && u[0] >= 0 && u[3] == v[3]) {
								most = fmaxf(most, u[0] + u[1] + u[2]);
								around++;
							}
						}
					lone += around >= 4 && centre > 4 * most + .05f;
				}
		free(t);
	}
	printf("REFRACTION held jittered view: %d of %u phases identical in the second loop; %d lit texels, %d lone bright, %d non-finite\n",
	       same, phases, litTexels, lone, nonfinite);
	check(same == (int)phases, "a held view's refracted view is identical frame to frame per jitter phase");
	check(nonfinite == 0 && lone == 0, "no non-finite values and no lone bright texels");
	mc_gipixel_refraction(s, 0);
}
// (g) Glass: through a wall of clear glass blocks the scene behind shifts as a 1-block slab of n 1.5 shifts it. Each pixel
// of the blend is compared between refraction on and off with the glass mirror on (the reflected part cancels: behind =
// base + (on - off) / (1 - F)) against the colour-coded box seen along the parallel ray displaced by the slab (CPU,
// double). A wall of clear panes is left alone, bit for bit.
static void rfGlassColour(const GiCell *cells, int n, const double o[3], const double d[3], float out[3]) {
	int cell[3];
	double normal[3], near;
	out[0] = out[1] = out[2] = -1;
	if (wrWalk(cells, n, o, d, 1e9, cell, normal, &near) < 0) return;
	const GiCell *c = cells + giIndex(cell[0], cell[1], cell[2], n);
	for (int k = 0; k < 3; k++) out[k] = c->emission[k];
}
static void rfGlass(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                    int n, GiParams *gp, simd_float4x4 proj, int glass) {
	int w = (int)scene.width, h = (int)scene.height;
	glScene(cells, n, glass, 1);
	// what lies behind the glass emits, colour-coded by block, so a shifted view shows another colour
	for (int z = 0; z < glWall; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				if (c->albedo[3] != 1) continue;
				c->emission[0] = (x % 4 + 1) / 4.f;
				c->emission[1] = (y % 3 + 1) / 3.f;
				c->emission[2] = ((x / 4 + y / 3 + z) & 1) ? 1.f : .25f;
			}
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(25));
	p.sun = p.sky = (simd_float4){0};
	simd_float4x4 viewProj = simd_mul(proj, p.view);
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	mc_gipixel_reflections(s, 1);
	mc_gipixel_glass_reflections(s, 1);
	mc_gipixel_reflection_light(s, 0, 0);
	float *frames[2], *base = NULL;
	for (int on = 0; on < 2; on++) {
		mc_gipixel_refraction(s, on);
		float *opaque = wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, true, ids);
		if (!base) base = pixels(enc, scene);
		free(opaque);
		p.control.z = 8000 + glass;
		p.control.w = 1;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the glass wall");
		finish(enc);
		frames[on] = pixels(enc, scene);
	}
	mc_gipixel_refraction(s, 1);
	mc_gipixel_reflection_light(s, -1, 1);
	int counted = 0, matched = 0, masked = 0, kept = 0, changed = 0, bad = 0;
	double worst = 0, largest = 0, eta = 1 / 1.5;
	const double face[3] = {0, 0, 1};
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = 4 * (y * w + x);
			bool differs = memcmp(frames[0] + i, frames[1] + i, 12) != 0;
			changed += differs;
			if (glass != GL_CLEAR_BLOCK) continue;
			double o[3], d[3];
			glRay(&p, x + .5f, y + .5f, o, d);
			if (d[2] >= 0) continue;
			double ts = (glWall + 1 - o[2]) / d[2], P[3];
			for (int k = 0; k < 3; k++) P[k] = o[k] + d[k] * ts;
			if (P[0] < 4.05 || P[0] > 27.95 || P[1] < 6.05 || P[1] > 19.95) continue; // the wall's face, away from its rim
			double t[3], tb, E[3], shift[3], dot = 0;
			rfRefract(d, face, eta, t, NULL);
			tb = 1 / -t[2];
			for (int k = 0; k < 3; k++) {
				E[k] = t[k] * tb;
				dot += E[k] * d[k];
			}
			for (int k = 0; k < 3; k++) shift[k] = E[k] - d[k] * dot;
			largest = fmax(largest, sqrt(shift[0] * shift[0] + shift[1] * shift[1] + shift[2] * shift[2]));
			// the parallel ray from the eye displaced by the shift (the walk passes the glass, which is not opaque)
			double o2[3] = {o[0] + shift[0], o[1] + shift[1], o[2] + shift[2]};
			float want[3], probe[3];
			rfGlassColour(cells, n, o2, d, want);
			// the colour 2.5 pixels around the hit must be the same (bilinear sampling and the depth step mix there)
			int cell[3];
			double normal[3], near, dist = wrWalk(cells, n, o2, d, 1e9, cell, normal, &near);
			double pixel = dist * 2 / (p.projection.columns[1][1] * h), r = 2.5 * pixel;
			bool edge = want[0] < 0 || dist < 0;
			for (int j = 0; j < 4 && !edge; j++) {
				double o3[3] = {o2[0], o2[1], o2[2]};
				o3[(j & 1) ? 1 : 0] += (j & 2) ? r : -r;
				rfGlassColour(cells, n, o3, d, probe);
				edge = memcmp(probe, want, 12) != 0;
			}
			if (edge) {
				masked++;
				continue;
			}
			double F = glFresnel(fabs(d[2]));
			const float *b = base + i, *on = frames[1] + i, *off = frames[0] + i;
			counted++;
			bool ok = true;
			for (int k = 0; k < 3; k++) {
				double behind = b[k] + (on[k] - off[k]) / (1 - F), e = fabs(behind - want[k]);
				worst = fmax(worst, e);
				ok &= e <= .01 + .01 * want[k];
			}
			kept += !differs;
			if (!ok && bad++ < 4)
				fprintf(stderr, "REFRACTION glass pixel %d,%d base (%.3f,%.3f,%.3f) on (%.3f,%.3f,%.3f) off (%.3f,%.3f,%.3f) want (%.3f,%.3f,%.3f)\n",
				        x, y, b[0], b[1], b[2], on[0], on[1], on[2], off[0], off[1], off[2], want[0], want[1], want[2]);
			matched += ok;
		}
	free(frames[0]);
	free(frames[1]);
	free(base);
	free(ids);
	if (glass == GL_CLEAR_BLOCK) {
		printf("REFRACTION glass blocks: %d of %d pixels show the box where the slab shifts it (%d unchanged by the switch), %d masked "
		       "at colour edges, %d pixels changed in all, worst %.4f; the slab shifts the view up to %.3f blocks\n",
		       matched, counted, kept, masked, changed, worst, largest);
		check(counted > w * h / 20 && changed > counted / 4, "the case tells the shifted view from the straight one");
		check(matched >= .99 * counted, "what is seen through a glass block shifts as the slab shifts it on 99% of pixels");
	} else {
		printf("REFRACTION glass panes: %d pixels changed by the switch\n", changed);
		check(changed == 0, "panes are left alone, bit for bit");
	}
	mc_gipixel_glass_reflections(s, 0);
	mc_gipixel_reflections(s, 0);
}
// (e) Bounce and sky rays leaving the water: a bed of near-zero albedo under a uniform sky (no sun), far from the bank, one
// bounce. Without the switch every rising ray reaches the sky straight; with it the ray bends at the surface, crosses with
// Fresnel's share (n^2 for the radiance it brings back into the water) or is reflected down to the dark bed, and past the
// critical angle always is. The bed's traced light must then be the sky's times the cosine-weighted mean of Schlick's
// transmission over the air-side directions (the light through the surface's area is conserved), against the CPU integral
// (weighted by the sky's own rise toward the zenith).
static void rfBend(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   int n, GiParams *gp, simd_float4x4 proj) {
	int w = (int)scene.width, h = (int)scene.height;
	rfScene(cells, n, false, 0);
	for (int z = 0; z < n; z++)
		for (int x = 0; x < n; x++) {
			for (int y = 0; y <= 5; y++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .001f;
			}
			if (x < 3) // no bank: the water reaches the volume's sides, so the straight rays see the open sky everywhere too
				for (int y = 6; y <= 8; y++) cells[giIndex(x, y, z, n)] = cells[giIndex(10, y, z, n)];
		}
	publish(g, cells, gp);
	p.sun = (simd_float4){0};
	p.sky = (simd_float4){.5f, .5f, .5f, 0};
	p.control.y = 1;
	p.settings = (simd_float4){1, 3, 0, 0}; // the raw traced light
	simd_float4x4 viewProj;
	float *opaque;
	rfPrepare(enc, s, &p, depth, cells, n, proj, 60, &viewProj, &opaque);
	free(opaque);
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	GiPixelParams packed = p;
	packed.screen.z = s->w;
	packed.screen.w = s->h;
	// the bed texels far from the bank and the volume's sides
	int tw = s->w, th = s->h, count = 0;
	bool *use = calloc((size_t)tw * th, 1);
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			double eye[3], view[3], local[3], t[3];
			float px, py;
			rfViewRay(&packed, x, y, eye, view, &px, &py);
			for (int k = 0; k < 3; k++) local[k] = eye[k] - packed.grid[k];
			if (view[1] >= 0) continue;
			double tb = (rfBed - local[1]) / view[1];
			for (int k = 0; k < 3; k++) t[k] = local[k] + view[k] * tb;
			use[y * tw + x] = t[0] > 12 && t[0] < n - 9 && t[2] > 9 && t[2] < n - 9;
			count += use[y * tw + x];
		}
	double mean[2] = {0};
	const int frames = 32;
	for (int on = 0; on < 2; on++) {
		mc_gipixel_refraction(s, on);
		for (int f = 0; f < frames; f++) {
			free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
			p.control.z = 9000 + f;
			p.control.w = 1;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the dark bed");
			finish(enc);
			float *raw = pixels(enc, s->raw);
			for (int i = 0; i < tw * th; i++)
				if (use[i]) mean[on] += raw[4 * i + 1];
			free(raw);
		}
		mean[on] /= (double)frames * count;
	}
	free(use);
	free(ids);
	// the CPU integral: cosine-weighted mean of 1 - F over the air side, F Schlick's with the pair's F0 at the air's angle
	// the sky's radiance by height, .35 + .65 y (giSkyRadiance), weights it
	double f0 = (rfWaterIndex - 1) / (rfWaterIndex + 1), expected = 0, weights = 0;
	f0 *= f0;
	const int steps = 20000;
	for (int i = 0; i < steps; i++) {
		double u = (i + .5) / steps, c = sqrt(1 - u), m = 1 - c, sky = .35 + .65 * c; // cos-weighted: sin^2 uniform
		expected += (1 - (f0 + (1 - f0) * m * m * m * m * m)) * sky;
		weights += sky;
	}
	expected /= weights;
	double ratio = mean[1] / mean[0];
	printf("REFRACTION rays leaving the water: the dark bed's traced light %.5f without, %.5f with the switch (x%.4f), expected "
	       "x%.4f (the mean transmission through the surface) over %d texels and %d frames\n", mean[0], mean[1], ratio, expected,
	       count, frames);
	check(count > 1000, "enough of the bed in view");
	check(fabs(ratio - expected) < .02, "rays leaving the water bend and keep the light through the surface (within 2%)");
}
static void refractionTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	check(n == 32, "the pool fixture uses the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 0}; // raw: each frame stands alone
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	mc_gipixel_refraction(s, 1);
	const char *only = getenv("GI_REFRACTION_PARTS");
	if (!only || strchr(only, 'a')) rfAbove(s, g, enc, scene, depth, p, cells, n, gp, proj);
	if (!only || strchr(only, 'b')) rfBelow(s, g, enc, scene, depth, p, cells, n, gp, proj);
	if (!only || strchr(only, 'c')) rfSun(s, g, enc, scene, depth, p, cells, n, gp, proj);
	if (!only || strchr(only, 'd')) rfStates(s, g, enc, scene, depth, p, cells, n, gp, proj);
	if (!only || strchr(only, 'e')) rfBend(s, g, enc, scene, depth, p, cells, n, gp, proj);
	if (!only || strchr(only, 'g')) {
		glIds();
		_Float16 none[4] = {0, 0, 0, 1};
		fill(enc, s->replaced, none, 8);
		rfGlass(s, g, enc, scene, depth, p, cells, n, gp, proj, GL_CLEAR_BLOCK);
		rfGlass(s, g, enc, scene, depth, p, cells, n, gp, proj, GL_CLEAR_PANE);
	}
	mc_gipixel_refraction(s, 0);
	printf("PASS refraction: Snell from above, the window and total reflection from below, the refracted sun's shadow, off, held jitter, "
	       "rays leaving the water, glass blocks and panes\n");
}

// GI_REFRACTION_COST: GPU time with the switch off and on, alternating in ABBA blocks inside one process over the sunlit
// pool seen from above (the refracted view's stage, the trace stage with the refracted sun, the GI total), each frame read
// alone from the timing readout. GI_REFRACTION_PITCH (degrees down, 34). Run it at the game's grid: 1728 wide, GI_HEIGHT 1084,
// divisor 2 (864x542 trace texels).
static void refractionCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings.y = 0;
	p.control = (simd_uint4){1, 2, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	bool glassCase = getenv("GI_REFRACTION_COST_GLASS") != NULL; // a wall of clear glass blocks (the slab-shifted blend)
	if (glassCase) {
		glIds();
		glScene(cells, n, GL_CLEAR_BLOCK, 1);
		publish(g, cells, gp);
		glSetCamera(&p, proj, glYaw(25));
		float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), (int)depth.width, (int)depth.height);
		wrUpload(enc, depth, opaque);
		wrUpload(enc, s->rasterDepth, opaque);
		free(opaque);
		mc_gipixel_reflections(s, 1);
		mc_gipixel_glass_reflections(s, 1);
	} else {
		rfScene(cells, n, true, 1);
		publish(g, cells, gp);
		simd_float4x4 viewProj;
		float *opaque;
		rfPrepare(enc, s, &p, depth, cells, n, proj, getenv("GI_REFRACTION_PITCH") ? (float)atof(getenv("GI_REFRACTION_PITCH")) : 34, &viewProj, &opaque);
		free(opaque);
	}
	_Float16 base[4] = {.5, .5, .5, 1};
	fill(enc, scene, base, 8);
	finish(enc);
	enum { blocks0 = 8, frames0 = 24 };
	mc_gi_timing_enable(1);
	for (int on = 0; on < 2; on++) {
		mc_gipixel_refraction(s, on);
		for (int i = 0; i < 8; i++) {
			p.control.z++;
			p.control.w = i == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "warm-up resolve");
			finish(enc);
		}
	}
	usleep(30000);
	int water = 0, onScreen = 0;
	if (!glassCase) {
		float *t = pixels(enc, mc_gipixel_water_refraction());
		for (int i = 0; i < s->w * s->h; i++) {
			water += t[4 * i + 3] != 0;
			onScreen += t[4 * i] == -3;
		}
		free(t);
	}
	float *blend[2] = {calloc(blocks0 * frames0, sizeof(float)), calloc(blocks0 * frames0, sizeof(float))};
	const int blocks = blocks0, frames = frames0;
	float *stage = calloc(blocks * frames, sizeof(float)), *total[2], *trace[2];
	for (int k = 0; k < 2; k++) {
		total[k] = calloc(blocks * frames, sizeof(float));
		trace[k] = calloc(blocks * frames, sizeof(float));
	}
	int count[2] = {0}, stageCount = 0;
	for (int b = 0; b < blocks; b++) {
		int on = b % 4 == 1 || b % 4 == 2; // A B B A
		mc_gipixel_refraction(s, on);
		for (int i = 0; i < frames; i++) {
			p.control.z++;
			p.control.w = 0;
			mc_gi_timing_enable(0);
			mc_gi_timing_enable(1);
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "timed resolve");
			finish(enc);
			float v[GI_TIMING_VALUES];
			check(readTimes(v) > 0, "a timed frame reports its stage times");
			if (i < 4) continue;
			blend[on][count[on]] = v[GI_TIMING_GLASS_BLEND];
			total[on][count[on]] = v[GI_TIMING_TOTAL];
			trace[on][count[on]++] = v[GI_TIMING_TRACE];
			if (on) stage[stageCount++] = v[GI_TIMING_REFRACT];
			else check(v[GI_TIMING_REFRACT] == 0, "no refraction stage while the switch is off");
		}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_refraction(s, 0);
	float q[3], t0[3], t1[3], g0[3], g1[3];
	wrQuartiles(stage, stageCount, q);
	wrQuartiles(trace[0], count[0], t0);
	wrQuartiles(trace[1], count[1], t1);
	wrQuartiles(total[0], count[0], g0);
	wrQuartiles(total[1], count[1], g1);
	printf("REFRACTION_COST grid %dx%d (%d texels), %d see water (%.1f%%), %d of them on screen, %d frames per state in ABBA blocks\n",
	       s->w, s->h, s->w * s->h, water, 100.0 * water / (s->w * s->h), onScreen, count[1]);
	printf("REFRACTION_COST refracted view stage median %.3f ms (quartiles %.3f-%.3f)\n", q[1], q[0], q[2]);
	printf("REFRACTION_COST trace stage off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms: x%.3f (the refracted sun)\n", t0[1], t0[0], t0[2],
	       t1[1], t1[0], t1[2], t1[1] / fmaxf(t0[1], 1e-6f));
	printf("REFRACTION_COST GI total off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms: x%.3f\n", g0[1], g0[0], g0[2], g1[1], g1[0], g1[2],
	       g1[1] / fmaxf(g0[1], 1e-6f));
	if (glassCase) {
		float b0[3], b1[3];
		wrQuartiles(blend[0], count[0], b0);
		wrQuartiles(blend[1], count[1], b1);
		printf("REFRACTION_COST glass blend off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms (the copy of the frame and the slab walk)\n",
		       b0[1], b0[0], b0[2], b1[1], b1[0], b1[2]);
		mc_gipixel_glass_reflections(s, 0);
		mc_gipixel_reflections(s, 0);
	}
	free(stage);
	for (int k = 0; k < 2; k++) {
		free(total[k]);
		free(trace[k]);
		free(blend[k]);
	}
}
#endif

// GI_REFRACTION_HASH: the composed and raw traced frames of the pool scenes (sun and sky, from above and from below, raw and
// filtered) with every switch off, printed as hashes, using no API the refraction added: build check.m with
// -DGI_REFRACTION_BASE against a tree without it and compare.
static void refractionHash(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){2, 1.8f, 1.6f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	for (int c = 0; c < 4; c++) {
		rfScene(cells, n, c & 1, 1);
		publish(g, cells, gp);
		p.grid = (simd_float4){-16, c < 2 ? -12 : -7.25f, -24, n};
		p.settings = (simd_float4){1, (float)(c & 1 ? 0 : 3), 0, 0};
		p.control = (simd_uint4){1, 2, 7000 + c, 1};
		mc_gipixel_reflections(s, c & 1); // (the water mirror shares giReflectShade with the refracted view)
		simd_float4x4 viewProj;
		float *opaque;
		rfPrepare(enc, s, &p, depth, cells, n, proj, c < 2 ? 34 : -38, &viewProj, &opaque);
		free(opaque);
		uint64_t frames[2];
		for (int f = 0; f < 2; f++) {
			free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
			p.control.z++;
			p.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the pool");
			finish(enc);
			float *image = pixels(enc, scene), *raw = pixels(enc, s->raw);
			frames[f] = rfHash(image, (size_t)w * h * 4) ^ (rfHash(raw, (size_t)s->w * s->h * 4) * 31);
			if (mc_gipixel_water_reflection()) {
				float *mirror = pixels(enc, mc_gipixel_water_reflection());
				frames[f] ^= rfHash(mirror, (size_t)s->w * s->h * 8) * 131;
				free(mirror);
			}
			free(image);
			free(raw);
		}
		printf("REFRACTION_HASH scene %d: %016llx %016llx\n", c, frames[0], frames[1]);
	}
	mc_gipixel_reflections(s, 0);
	free(ids);
}

#ifndef GI_REFRACTION_BASE
// GI_CAUSTICS_ONLY: the energy of the caustics (water.metal shadeWaterCausticsGi), with the author's shadeCausticFocus and
// the mean table compiled from shade_m2.metal's own text.
static void causticsTest(id<MTLDevice> device, NSString *shaders) {
	NSString *m2 = [NSString stringWithContentsOfFile:[shaders stringByAppendingPathComponent:@"shade_m2.metal"] encoding:NSUTF8StringEncoding error:nil];
	check(m2 != nil, "shade_m2.metal is readable");
	NSRange from = [m2 rangeOfString:@"#define SHADE_CAUSTIC_COUNT"], mean = [m2 rangeOfString:@"static inline float shadeCausticMean"];
	check(from.location != NSNotFound && mean.location != NSNotFound, "the caustics and their mean are in shade_m2.metal");
	NSRange end = [m2 rangeOfString:@"#endif" options:0 range:NSMakeRange(mean.location, m2.length - mean.location)];
	NSString *body = [m2 substringWithRange:NSMakeRange(from.location, end.location + 6 - from.location)];
	NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n#define MCOPT_GI\n%@\n"
		"kernel void caustic_means(constant float &kk [[buffer(0)]], constant float2 &origin [[buffer(1)]], constant float &time [[buffer(2)]],\n"
		"                          device float2 *out [[buffer(3)]], uint2 id [[thread_position_in_grid]]) {\n"
		"	float2 x = origin + (float2(id) + 0.5) * (16.0 / 512.0);\n"
		"	float t = time < 0.0 ? float((id.x * 7919u + id.y * 104729u) %% 4096u) : time;\n"
		"	float c = shadeCausticFocus(x, t, kk);\n"
		"	out[id.y * 512 + id.x] = float2(c / shadeCausticMean(kk), 0.8 * c);\n"
		"}\n", body];
	NSError *error = nil;
	id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&error];
	check(lib != nil, error.localizedDescription.UTF8String);
	id<MTLComputePipelineState> pso = [device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"caustic_means"] autorelease] error:&error];
	check(pso != nil, "the caustics kernel builds");
	id<MTLCommandQueue> queue = [device newCommandQueue];
	id<MTLBuffer> out = [device newBufferWithLength:512 * 512 * 8 options:MTLResourceStorageModeShared];
	const float depths[] = {.5f, 1, 2, 3, 4, 5, 6, 7, 8};
	double worstLong = 0, worstPatch = 0, oldLow = 1e9, oldHigh = 0;
	for (int d = 0; d < 9; d++) {
		float kk = depths[d];
		// the long run: many patches over the clock (time < 0: each texel its own instant)
		double sum = 0, old = 0;
		int samples = 0;
		for (int patch = 0; patch < 16; patch++) {
			simd_float2 origin = {(float)(patch * 97 % 2048), (float)(patch * 389 % 2048)};
			float time = -1;
			id<MTLCommandBuffer> cb = [queue commandBuffer];
			id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
			[c setComputePipelineState:pso];
			[c setBytes:&kk length:4 atIndex:0];
			[c setBytes:&origin length:8 atIndex:1];
			[c setBytes:&time length:4 atIndex:2];
			[c setBuffer:out offset:0 atIndex:3];
			[c dispatchThreads:MTLSizeMake(512, 512, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
			[c endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			const simd_float2 *v = out.contents;
			for (int i = 0; i < 512 * 512; i++) {
				sum += v[i].x;
				old += v[i].y;
			}
			samples += 512 * 512;
		}
		double longMean = sum / samples, oldMean = old / samples;
		// one 16x16-block patch at single instants
		double patchWorst = 0;
		for (int instant = 0; instant < 8; instant++) {
			simd_float2 origin = {(float)(instant * 211 % 2048), (float)(instant * 53 % 2048)};
			float time = 37.5f * instant;
			id<MTLCommandBuffer> cb = [queue commandBuffer];
			id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
			[c setComputePipelineState:pso];
			[c setBytes:&kk length:4 atIndex:0];
			[c setBytes:&origin length:8 atIndex:1];
			[c setBytes:&time length:4 atIndex:2];
			[c setBuffer:out offset:0 atIndex:3];
			[c dispatchThreads:MTLSizeMake(512, 512, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
			[c endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			const simd_float2 *v = out.contents;
			double s2 = 0;
			for (int i = 0; i < 512 * 512; i++) s2 += v[i].x;
			patchWorst = fmax(patchWorst, fabs(s2 / (512 * 512) - 1));
		}
		printf("CAUSTICS kk %.1f: mean over the bottom and the clock %.4f (the author's 0.8 x focus: %.4f), worst 16x16-block patch "
		       "at one instant off by %.2f%%\n", kk, longMean, oldMean, 100 * patchWorst);
		worstLong = fmax(worstLong, fabs(longMean - 1));
		worstPatch = fmax(worstPatch, patchWorst);
		oldLow = fmin(oldLow, oldMean);
		oldHigh = fmax(oldHigh, oldMean);
	}
	printf("CAUSTICS worst long-run mean off by %.2f%%, worst patch %.2f%%; the author's factor ranges %.3f to %.3f\n", 100 * worstLong,
	       100 * worstPatch, oldLow, oldHigh);
	check(worstLong <= .01, "the caustics over their mean keep the light's mean at every depth (within 1%)");
	check(worstPatch <= .03, "over one 16x16-block patch at one instant within 3%");
	[out release];
	[queue release];
	[pso release];
	[lib release];
	printf("PASS caustics: energy kept at every depth\n");
}
#endif
