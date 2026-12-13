// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_GLASS_REFLECT_ONLY: the traced glass mirror (ptgi_glass_reflections.metal; mcopt.shade.ptgi.test.reflections and its
// sub-switch .glass). A closed box around the eye whose camera-side walls, floor and ceiling emit, and in front of the eye a
// vertical wall of glass facing +Z (x 4-28, y 6-20) with a dark backdrop behind it. Sun and sky are off and hits are lit as
// P1 lit them (mc_gipixel_reflection_light(s, 0, 0)), so a mirrored ray's radiance is exactly the emission it reaches.
// Each trace texel is compared with a CPU reference: the view ray's crossing of the glass face (z = 15 for blocks, the
// pane bar's face z = 14 + 9/16 for panes), the mirrored ray walked through the cells to its first opaque block, that
// block's emission, the face code and the distance. Texels within .02 block of the glass region's edge or of an emitter's
// edge are left out. Cases: (a) clear glass blocks, colour-coded emitters, with a band of raster rows whose depth is the
// glass face itself (the frame of a clear glass texture), which must show no glass; (b) a clear pane wall; (c) stained
// glass blocks and (d) stained panes, coded as stained and left to the translucent pass; in every case the blend into the
// composed frame must equal its CPU replica from the kernel's own output. (e) Fresnel: one uniform emission, a clear glass
// wall three blocks away whose centre pixel meets it head-on, at 45 and at 70 degrees, the blended frame against
// scene (1 - F) + F emission with Schlick's F for n = 1.5 from each pixel's own view ray. (f) Switch off: with the glass sub-switch off, and with the master switch off, no glass
// texture is exported and the composed frame is the same bit for bit (GI_GLASS_HASH=1 prints those frames' hashes alone,
// with no new API, to compare against a build without the glass mirror). (g) Seams: lamp-lit walls through the corner
// cache, no larger step across block edges than inside blocks. (h) A scene without glass skips the pass. (i) Jitter: a held
// camera under two TAA jitters gives the same glass mirror at the full and the half grid. (k) The author's sky
// (reflections.glassSky): in front of open sky every texel whose mirrored ray leaves the volume, times its Fresnel, is his
// glossy glass's reflection there (shadeGlossy: his sky and the sun's glint) within 3%; texels whose ray hits a wall, the
// floor or a roof are as without the sky pass, bit for bit; the blend equals its replica; and two jitters keep every texel.
// (l) Glass seen in glass: stained glass composed as the translucent pass composes it shows no step along a traced region's
// edge, and mirrored rays through the other wall take its transmission whether they hit or leave to the sky.
#include <float.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

// GL_MIXED_BLOCKS and GL_MIXED_PANES: one wall of every glass family side by side, two columns each in view (glFamily).
enum { GL_CLEAR_BLOCK, GL_CLEAR_PANE, GL_STAINED_BLOCK, GL_STAINED_PANE, GL_NO_GLASS, GL_MIXED_BLOCKS, GL_MIXED_PANES };
// Block state ids in the glass-kind table as Java passes it (mc_gipixel_glass_ids): clear glass 100; a stained glass the
// cells do not mark (white, light grey or grey: zero density) 101; the clear pane's 32 states from 200 and such a stained
// pane's from 300, state k with arms k & 15, so state 3 (west and east) makes one continuous bar along x.
#define GL_BLOCK_ID 100.f
#define GL_UNMARKED_BLOCK_ID 101.f
#define GL_PANE_FIRST 200.f
#define GL_UNMARKED_PANE_FIRST 300.f
#define GL_PANE_STATE 3
// The family of a mixed wall's column x (4..27) and whether the translucent pass draws it. Blocks: clear glass, stained
// glass the cells mark, stained glass they do not, tinted glass. Panes: clear, stained marked, stained unmarked, a
// waterlogged clear pane (marked as a pane with zero density).
static int glFamily(int x) { return x < 12 ? 0 : x > 19 ? 3 : (x - 12) / 2; } // (the view spans x 12-20)
static bool glFamilyStained(int family, bool pane) { return family == 1 || family == 2 || (family == 3 && !pane); }

// The glass wall's cells are at z = glWall: 14, or 20 for the Fresnel case, which needs glass at grazing angles.
static int glWall = 14;
static bool glEmits(int x, int y, int z, int n) {
	return z > glWall && (y <= 5 || y == n - 1 || x == 0 || x == n - 1 || z == n - 1);
}
// coded: 0 one uniform emission, 1 colour-coded emitters, 2 no emitting walls but three lamps under the ceiling behind the
// eye (the walls are lit by them through the corner cache)
static void glScene(GiCell *cells, int n, int glass, int coded) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				bool opaque = y <= 5 || y == n - 1 || x == 0 || x == n - 1 || z == n - 1 || z <= glWall - 6;
				if (opaque) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .3f;
					c->albedo[3] = 1;
					if (coded != 2 && glEmits(x, y, z, n)) {
						c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
						if (coded) {
							c->emission[0] = (x % 4 + 1) / 4.f;
							c->emission[1] = (y % 3 + 1) / 3.f;
							c->emission[2] = ((x / 4 + y / 3 + z) & 1) ? 1.f : .25f;
						} else {
							c->emission[0] = 1;
							c->emission[1] = .5f;
							c->emission[2] = .25f;
						}
					}
					continue;
				}
				if (z != glWall || x < 4 || x >= 28 || y < 6 || y >= 20 || glass == GL_NO_GLASS) continue;
				if (glass == GL_MIXED_BLOCKS || glass == GL_MIXED_PANES) {
					int family = glFamily(x);
					bool pane = glass == GL_MIXED_PANES;
					if (family == 0) c->sky[1] = pane ? GL_PANE_FIRST + GL_PANE_STATE : GL_BLOCK_ID;
					else if (family == 2) c->sky[1] = pane ? GL_UNMARKED_PANE_FIRST + GL_PANE_STATE : GL_UNMARKED_BLOCK_ID;
					else if (pane && family == 3) { // waterlogged clear pane: no density, its liquid's height in faces[0]
						c->sky[2] = 3;
						c->sky[3] = GL_PANE_STATE;
						c->faces[0][3] = 1; // (a liquid without absorption: the reference has none, and mirrored rays start in it)
					} else {
						float density = family == 3 ? 16 : 1; // tinted glass, or a stained one the cells mark
						c->albedo[0] = .8f * density;
						c->albedo[1] = .4f * density;
						c->albedo[2] = .1f * density;
						c->sky[2] = pane ? 3 : 1;
						if (pane) c->sky[3] = GL_PANE_STATE;
					}
					continue;
				}
				if (glass == GL_CLEAR_BLOCK) c->sky[1] = GL_BLOCK_ID;
				else if (glass == GL_CLEAR_PANE) c->sky[1] = GL_PANE_FIRST + GL_PANE_STATE;
				else {
					c->albedo[0] = .8f; // stained glass's optical density
					c->albedo[1] = .4f;
					c->albedo[2] = .1f;
					c->sky[2] = glass == GL_STAINED_BLOCK ? 1 : 3;
					if (glass == GL_STAINED_PANE) c->sky[3] = GL_PANE_STATE;
				}
			}
	if (coded == 2)
		for (int k = 0; k < 3; k++) {
			GiCell *c = cells + giIndex(8 + 8 * k, n - 2, k == 1 ? 29 : 22, n);
			c->albedo[0] = c->albedo[1] = c->albedo[2] = .8f;
			c->albedo[3] = 1;
			c->emission[0] = 2.4f;
			c->emission[1] = 1.9f;
			c->emission[2] = 1.2f;
			c->emission[3] = 1;
		}
}
static double glFacePlane(int glass) { return glWall + (glass == GL_CLEAR_BLOCK || glass == GL_STAINED_BLOCK ? 1 : 9.0 / 16); }
static simd_float4x4 glYaw(float degrees) {
	float a = degrees * (float)M_PI / 180, c = cosf(a), s = sinf(a);
	return (simd_float4x4){.columns = {{c, 0, -s, 0}, {0, 1, 0, 0}, {s, 0, c, 0}, {0, 0, 0, 1}}};
}
// The pixel's (or texel's) unit view ray from the eye, grid-local origin.
static void glRay(const GiPixelParams *p, float px, float py, double o[3], double d[3]) {
	float eye[3], q[3];
	wrEye(p, eye);
	wrUnproject(p, px, py, .5f, q);
	double len = 0;
	for (int k = 0; k < 3; k++) {
		d[k] = q[k] - eye[k];
		len += d[k] * d[k];
	}
	len = sqrt(len);
	for (int k = 0; k < 3; k++) {
		d[k] /= len;
		o[k] = eye[k] - p->grid[k];
	}
}
// Raster rows from..to that see the glass take the glass face's own depth, as a clear glass texture's frame does.
static void glFrameBand(float *depth, const GiPixelParams *p, simd_float4x4 viewProj, int w, int from, int to, int glass) {
	float eye[3];
	wrEye(p, eye);
	for (int y = from; y < to; y++)
		for (int x = 0; x < w; x++) {
			double o[3], d[3];
			glRay(p, x + .5f, y + .5f, o, d);
			double t = (glFacePlane(glass) - o[2]) / d[2];
			double gx = o[0] + d[0] * t, gy = o[1] + d[1] * t;
			if (d[2] >= 0 || gx < 4 || gx >= 28 || gy < 6 || gy >= 20) continue;
			simd_float4 clip = simd_mul(viewProj, (simd_float4){eye[0] + d[0] * t, eye[1] + d[1] * t, eye[2] + d[2] * t, 1});
			depth[y * w + x] = clip.z / clip.w;
		}
}
typedef struct {
	int kind; // -1 masked, 0 no glass, 1 glass
	float rgb[3], distance;
	double x; // where the view ray meets the glass face, along x
	int code;
	int cell[3], face; // the mirrored hit's block and the face entered (axis * 2 + positive)
} GlassRef;
static double glOpaqueDistance(const GiPixelParams *p, const float *depth, float px, float py, const double d[3]) {
	int w = (int)p->screen.x, h = (int)p->screen.y;
	int rx = (int)fminf(px, w - 1), ry = (int)fminf(py, h - 1);
	float z = depth[ry * w + rx], eye[3], q[3];
	if (z <= 0) return INFINITY;
	wrEye(p, eye);
	wrUnproject(p, px, py, z, q);
	return (q[0] - eye[0]) * d[0] + (q[1] - eye[1]) * d[1] + (q[2] - eye[2]) * d[2];
}
static GlassRef glReference(const GiCell *cells, int n, const GiPixelParams *p, const float *depth, int tx, int ty, int glass) {
	GlassRef r = {0};
	float px = (tx + .5f) * p->screen.x / p->screen.z, py = (ty + .5f) * p->screen.y / p->screen.w;
	double o[3], d[3];
	glRay(p, px, py, o, d);
	if (d[2] >= 0 || glass == GL_NO_GLASS) return r;
	double t = (glFacePlane(glass) - o[2]) / d[2];
	double s[3] = {o[0] + d[0] * t, o[1] + d[1] * t, glFacePlane(glass)};
	double edge = fmin(fmin(s[0] - 4, 28 - s[0]), fmin(s[1] - 6, 20 - s[1]));
	if (fabs(edge) < .02) {
		r.kind = -1;
		return r;
	}
	if (edge < 0) return r;
	double limit = glOpaqueDistance(p, depth, px, py, d), margin = .02 + .001 * t;
	if (fabs(t - (limit - margin)) < .01) {
		r.kind = -1;
		return r;
	}
	if (t >= limit - margin) return r;
	double m[3] = {s[0], s[1], s[2] + .003}, md[3] = {d[0], d[1], -d[2]};
	int cell[3];
	double normal[3], near;
	double hit = wrWalk(cells, n, m, md, 1e9, cell, normal, &near);
	if (hit < 0 || near < .02) {
		r.kind = -1;
		return r;
	}
	const GiCell *c = cells + giIndex(cell[0], cell[1], cell[2], n);
	r.kind = 1;
	for (int k = 0; k < 3; k++) r.rgb[k] = c->emission[k];
	r.distance = (float)t;
	r.x = s[0];
	r.code = 6 | (glass == GL_STAINED_BLOCK || glass == GL_STAINED_PANE ? 8 : 0); // the +Z face (index 5) + 1
	int axis = normal[0] != 0 ? 0 : normal[1] != 0 ? 1 : 2;
	for (int k = 0; k < 3; k++) r.cell[k] = cell[k];
	r.face = 2 * axis + (normal[axis] > 0);
	return r;
}
static uint8_t *glReadInfo(Enc *enc, id<MTLTexture> t) {
	int pitch = (int)((t.width + 255) & ~255);
	id<MTLBuffer> b = [enc->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
	          toBuffer:b destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:pitch * t.height];
	[c endEncoding];
	finish(enc);
	uint8_t *v = calloc(t.width * t.height, 1);
	for (int y = 0; y < (int)t.height; y++) memcpy(v + y * t.width, (char *)b.contents + y * pitch, t.width);
	[b release];
	return v;
}
// The least reflectance the look option sets (mc_gipixel_glass_strength, a fraction; 0 physical).
static float glLeast;
static float glFresnel(double cosine) {
	double m = 1 - fmin(fmax(cosine, 0), 1), m2 = m * m;
	return fmaxf((float)(.04 + .96 * m2 * m2 * m), glLeast);
}
// The blend's CPU replica (gi_glass_blend) from the kernel's own output: each pixel's expected value from the composed frame
// before it. Returns the largest error relative to the value; counts the pixels changed and the frame pixels kept.
static double glBlendReplica(const GiPixelParams *p, const float *depth, const float *before, const float *after, const float *glass,
                             const uint8_t *info, int w, int h, int tw, int th, float exposure, int *changed, double fresnel[3],
                             const float uniform[3], double *worstFresnel) {
	double worst = 0;
	*changed = 0;
	*worstFresnel = 0;
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			double o[3], d[3];
			glRay(p, x + .5f, y + .5f, o, d);
			double opaque = glOpaqueDistance(p, depth, x + .5f, y + .5f, d);
			double tpx = (x + .5) * tw / w - .5, tpy = (y + .5) * th / h - .5;
			int fx = (int)floor(tpx), fy = (int)floor(tpy);
			double ax = tpx - fx, ay = tpy - fy, sum[3] = {0}, weights = 0, heaviest = 0;
			int face = 0;
			bool unsure = false;
			for (int i = 0; i < 4; i++) {
				int ox = i & 1, oy = i >> 1;
				int qx = fx + ox < 0 ? 0 : fx + ox >= tw ? tw - 1 : fx + ox, qy = fy + oy < 0 ? 0 : fy + oy >= th ? th - 1 : fy + oy;
				double weight = (ox ? ax : 1 - ax) * (oy ? ay : 1 - ay);
				int code = info[qy * tw + qx];
				if (weight <= 0 || !code || (code & 8)) continue;
				const float *g = glass + 4 * (qy * tw + qx);
				double margin = .02 + .002 * g[3];
				if (fabs(g[3] - (opaque - margin)) < 1e-3 * g[3]) unsure = true;
				if (g[3] >= opaque - margin) continue;
				for (int k = 0; k < 3; k++) sum[k] += g[k] * weight;
				weights += weight;
				if (weight > heaviest) {
					heaviest = weight;
					face = (code & 7) - 1;
				}
			}
			if (unsure || fabs(weights - .5) < 1e-3) continue;
			const float *a = before + 4 * (y * w + x), *b = after + 4 * (y * w + x);
			double expected[3];
			bool blend = weights >= .5;
			double normal[3] = {0};
			normal[face >> 1] = (face & 1) ? 1 : -1;
			float F = glFresnel(fabs(d[0] * normal[0] + d[1] * normal[1] + d[2] * normal[2]));
			for (int k = 0; k < 3; k++) expected[k] = blend ? a[k] + F * (sum[k] / weights * exposure - a[k]) : a[k];
			if (blend) {
				(*changed)++;
				fresnel[0] += F;
				fresnel[1] = fmin(fresnel[1], F);
				fresnel[2] = fmax(fresnel[2], F);
				if (uniform && fabs(uniform[0] * exposure - a[0]) > .1) {
					// against the analytic answer: F from the blended frame itself, Schlick's from the CPU
					double measured = (b[0] - a[0]) / (uniform[0] * exposure - a[0]);
					*worstFresnel = fmax(*worstFresnel, fabs(measured - F));
				}
			}
			for (int k = 0; k < 3; k++) {
				double e = fabs(b[k] - expected[k]);
				if (!blend) {
					if (b[k] != a[k]) worst = INFINITY; // no glass: the frame bit for bit
				} else
					worst = fmax(worst, e / (fabs(expected[k]) + 1e-2));
			}
		}
	return worst;
}
static void glSetCamera(GiPixelParams *p, simd_float4x4 proj, simd_float4x4 view) {
	simd_float4x4 viewProj = simd_mul(proj, view);
	p->view = view;
	p->invViewProj = simd_inverse(viewProj);
	p->prevViewProj = viewProj;
}
static uint64_t glFrame(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, float **image) {
	_Float16 base[4] = {.5, .5, .5, 1};
	fill(enc, scene, base, 8);
	check(mc_gipixel_resolve(s, g, enc, scene, depth, p) >= 1, "resolve the glass scene");
	finish(enc);
	float *v = pixels(enc, scene);
	uint64_t hash = wrHash(v, scene.width * scene.height * 4);
	if (image) *image = v;
	else free(v);
	return hash;
}
// GI_GLASS_HASH: the composed frames of the four glass scenes and the scene without glass, both switches off, with no API
// the glass mirror added, so a build without it prints the same hashes.
static void glassHashes(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                        GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 0};
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){2, 1.8f, 1.6f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	mc_gipixel_reflections(s, 0);
	const char *names[] = {"clear blocks", "clear panes", "stained blocks", "stained panes", "no glass"};
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	p.settings.w = 2; // lights: the emitters light the box too
	for (int glass = 0; glass <= GL_NO_GLASS; glass++) {
		glScene(cells, n, glass, true);
		for (int z = 0; z < n; z++) // an open roof: sun and sky reach the glass and the floor
			for (int x = 1; x < n - 1; x++) {
				GiCell *c = cells + giIndex(x, n - 1, z, n);
				memset(c, 0, sizeof(*c));
				c->sky[0] = 1;
			}
		publish(g, cells, gp);
		glSetCamera(&p, proj, glYaw(20));
		// raster guides and the raster's sun term, so the composed frame carries the traced light of this scene
		free(wrRaster(enc, s, scene, depth, cells, n, &p, simd_mul(proj, p.view), false, 1, false, ids));
		p.control.z = 500 + glass;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the glass scene");
		finish(enc);
		float *image = pixels(enc, scene), *raw = pixels(enc, s->raw);
		double mean = 0, rawMean = 0;
		for (int i = 0; i < w * h; i++) mean += image[4 * i];
		for (NSUInteger i = 0; i < s->raw.width * s->raw.height; i++) rawMean += raw[4 * i];
		printf("GLASS_HASH %s: composed %016llx (mean red %.4f), traced %016llx (mean red %.4f)\n", names[glass],
		       wrHash(image, (size_t)w * h * 4), mean / (w * h), wrHash(raw, s->raw.width * s->raw.height * 4),
		       rawMean / (s->raw.width * s->raw.height));
		free(image);
		free(raw);
	}
	free(ids);
}
#ifndef GI_GLASS_BASE
static void glIds(void) {
	uint8_t kinds[332] = {0};
	kinds[(int)GL_BLOCK_ID] = 1;
	kinds[(int)GL_UNMARKED_BLOCK_ID] = 1 | 4;
	for (int k = 0; k < 32; k++) {
		kinds[(int)GL_PANE_FIRST + k] = (uint8_t)(2 | (k & 15) << 4);
		kinds[(int)GL_UNMARKED_PANE_FIRST + k] = (uint8_t)(2 | 4 | (k & 15) << 4);
	}
	// GI_GLASS_OLD_TABLE=1: only what the mirror knew before every family had an entry (clear glass and clear panes), to
	// show that the family check catches the gap
	if (getenv("GI_GLASS_OLD_TABLE")) {
		kinds[(int)GL_UNMARKED_BLOCK_ID] = 0;
		for (int k = 0; k < 32; k++) kinds[(int)GL_UNMARKED_PANE_FIRST + k] = 0;
	}
	mc_gipixel_glass_ids(kinds, (int)sizeof kinds);
}
// (i) Every family: a wall of glass blocks (clear, stained the cells mark, stained they do not, tinted) and one of panes
// (clear, stained marked, stained unmarked, waterlogged clear), two columns each in view. Every family must mirror the colour-coded
// box on its own texels (at least 99.5% against the CPU reference, coded clear or stained as the family is drawn).
static void glFamilyCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                         GiCell *cells, GiParams *gp, int wall, double share) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	glScene(cells, n, wall, 1);
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(0)); // (the eye on a block boundary: view rays through cell edges and corners)
	float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	mc_gipixel_glass_reflections(s, 1);
	p.control.z += 2;
	glFrame(s, g, enc, scene, depth, &p, NULL);
	glFrame(s, g, enc, scene, depth, &p, NULL); // (the second frame after a publication: the glass bricks are read back)
	float *gpu = pixels(enc, mc_gipixel_glass_reflection());
	uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
	GiPixelParams packed = p;
	packed.screen.z = s->w;
	packed.screen.w = s->h;
	int counted[4] = {0}, matched[4] = {0}, coded[4] = {0}, near[4] = {0};
	GlassRef *refs = calloc((size_t)s->w * s->h, sizeof(GlassRef));
	for (int i = 0; i < s->w * s->h; i++)
		refs[i] = glReference(cells, n, &packed, opaque, i % s->w, i / s->w, wall == GL_MIXED_PANES ? GL_CLEAR_PANE : GL_CLEAR_BLOCK);
	for (int y = 0; y < s->h; y++)
		for (int x = 0; x < s->w; x++) {
			GlassRef r = refs[y * s->w + x];
			if (r.kind != 1) continue;
			int family = glFamily((int)floor(r.x));
			if (glFamily((int)floor(r.x - .02)) != family || glFamily((int)floor(r.x + .02)) != family) continue; // a boundary
			const float *v = gpu + 4 * (y * s->w + x);
			int code = 6 | (glFamilyStained(family, wall == GL_MIXED_PANES) ? 8 : 0);
			bool ok = info[y * s->w + x] == code && fabs(v[3] - r.distance) <= 1e-3 * r.distance;
			coded[family] += ok;
			for (int k = 0; k < 3 && ok; k++) ok = fabs(v[k] - r.rgb[k]) <= 1e-3 * fabs(r.rgb[k]) + 1e-4;
			counted[family]++;
			matched[family] += ok;
			// within the range of the references around this texel (3x3 at the full grid; 5x5, one half texel each way, at the
			// half grid, whose bilinear image mixes across that): softened, never a colour that is not there
			int reach = s->glassScale == 2 ? 2 : 1;
			bool inside = info[y * s->w + x] == code;
			for (int k = 0; k < 3 && inside; k++) {
				double lo = INFINITY, hi = -INFINITY;
				for (int dy = -reach; dy <= reach; dy++)
					for (int dx = -reach; dx <= reach; dx++) {
						int qx = x + dx, qy = y + dy;
						if (qx < 0 || qy < 0 || qx >= s->w || qy >= s->h || refs[qy * s->w + qx].kind != 1) continue;
						lo = fmin(lo, refs[qy * s->w + qx].rgb[k]);
						hi = fmax(hi, refs[qy * s->w + qx].rgb[k]);
					}
				inside = v[k] >= lo - 2e-3 * fabs(lo) - 1e-4 && v[k] <= hi + 2e-3 * fabs(hi) + 1e-4;
			}
			near[family] += inside;
			static int shown;
			if (!ok && share >= .995 && shown++ < 6)
				fprintf(stderr, "GLASS_FAMILY texel %d,%d x %.3f family %d gpu code %d (%.4f,%.4f,%.4f,%.4f) ref code %d (%.4f,%.4f,%.4f,%.4f)\n", x, y,
				        r.x, family, info[y * s->w + x], v[0], v[1], v[2], v[3], code, r.rgb[0], r.rgb[1], r.rgb[2], r.distance);
		}
	const char *names[2][4] = {{"clear glass", "stained glass (marked)", "stained glass (unmarked: white, light grey, grey)", "tinted glass"},
	                           {"clear pane", "stained pane (marked)", "stained pane (unmarked)", "waterlogged clear pane"}};
	for (int f = 0; f < 4; f++) {
		printf("GLASS_FAMILY %s%s: %d of %d texels mirror the box exactly, %d within their neighbours' references, %d with the "
		       "right face code and distance\n", names[wall == GL_MIXED_PANES][f], s->glassScale == 2 ? " (half grid)" : "", matched[f],
		       counted[f], near[f], coded[f]);
		check(counted[f] > 300 && coded[f] >= .995 * counted[f], "every glass family is found with its face and distance");
		check(matched[f] >= share * counted[f] && near[f] >= .995 * counted[f], "every glass family mirrors the scene");
	}
	free(refs);
	free(gpu);
	free(info);
	free(opaque);
}
// One case of (a)-(d): the kernel against the CPU reference, then the blend against its replica.
static void glCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp, const char *label, int glass, bool band) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	glScene(cells, n, glass, true);
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(20));
	simd_float4x4 viewProj = simd_mul(proj, p.view);
	float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
	if (band) glFrameBand(opaque, &p, viewProj, w, h * 9 / 20, h / 2, glass);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	mc_gipixel_glass_reflections(s, 0);
	p.control.z += 2;
	float *before, *after;
	glFrame(s, g, enc, scene, depth, &p, &before);
	check(mc_gipixel_glass_reflection() == nil && s->glassReflection == nil, "the glass sub-switch off keeps no glass mirror");
	mc_gipixel_glass_reflections(s, 1);
	glFrame(s, g, enc, scene, depth, &p, &after);
	id<MTLTexture> t = mc_gipixel_glass_reflection(), ti = mc_gipixel_glass_info();
	check(t != nil && ti != nil, "the switch exports this frame's traced glass mirror");
	int tw = (int)t.width, th = (int)t.height;
	check(tw == s->w && th == s->h, "the glass mirror covers the trace grid");
	float *gpu = pixels(enc, t);
	uint8_t *info = glReadInfo(enc, ti);
	GiPixelParams packed = p;
	packed.screen.z = s->w;
	packed.screen.w = s->h;
	int counted = 0, matched = 0, masked = 0, kinds[2] = {0}, shown = 0, bandTexels = 0;
	double worst = 0, worstDistance = 0;
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			GlassRef r = glReference(cells, n, &packed, opaque, x, y, glass);
			if (r.kind < 0) {
				masked++;
				continue;
			}
			const float *v = gpu + 4 * (y * tw + x);
			int code = info[y * tw + x];
			counted++;
			kinds[r.kind]++;
			bool ok = r.kind ? code == r.code : code == 0 && v[0] == 0 && v[3] == 0;
			if (ok && r.kind) {
				double dd = fabs(v[3] - r.distance) / r.distance;
				worstDistance = fmax(worstDistance, dd);
				ok = dd <= 1e-3;
				for (int k = 0; k < 3; k++) {
					double e = fabs(v[k] - r.rgb[k]);
					worst = fmax(worst, e / (fabs(r.rgb[k]) + 1e-4));
					ok &= e <= 1e-3 * fabs(r.rgb[k]) + 1e-4;
				}
			}
			if (band && !r.kind) {
				float py = (y + .5f) * h / th;
				bandTexels += py >= h * 9 / 20 && py < h / 2;
			}
			if (!ok && shown < 4) {
				fprintf(stderr, "GLASS_REFLECT %s texel %d,%d gpu code %d (%.5f,%.5f,%.5f,%.5f) ref kind %d code %d (%.5f,%.5f,%.5f,%.5f)\n", label,
				        x, y, code, v[0], v[1], v[2], v[3], r.kind, r.code, r.rgb[0], r.rgb[1], r.rgb[2], r.distance);
				shown++;
			}
			matched += ok;
		}
	double share = counted ? (double)matched / counted : 0;
	printf("GLASS_REFLECT %s: %d of %d unmasked texels match (%.3f%%), %d masked; reference glass %d, none %d%s; worst radiance error "
	       "%.2e relative, worst distance %.2e relative\n",
	       label, matched, counted, 100 * share, masked, kinds[1], kinds[0], band ? " (frame band included)" : "", worst, worstDistance);
	check(share >= .995, "traced glass mirror matches the CPU reference on at least 99.5% of texels");
	check(kinds[1] > counted / 4, "the view shows enough glass to judge");
	if (band) check(bandTexels > tw / 2, "the frame band's texels show no glass");
	int changed;
	double fresnel[3] = {0, 1, 0}, worstFresnel;
	double blendError = glBlendReplica(&p, opaque, before, after, gpu, info, w, h, tw, th, 1, &changed, fresnel, NULL, &worstFresnel);
	bool stained = glass == GL_STAINED_BLOCK || glass == GL_STAINED_PANE;
	printf("GLASS_BLEND %s: %d pixels blended, worst error against the replica %.2e relative%s\n", label, changed, blendError,
	       stained ? " (stained: none expected)" : "");
	check(blendError <= 2e-3, "the blend equals its CPU replica and leaves pixels without clear glass bit for bit");
	if (stained) check(changed == 0, "stained glass is left to the translucent pass");
	else check(changed > w * h / 5, "the blend reaches the clear glass");
	free(gpu);
	free(info);
	free(before);
	free(after);
	free(opaque);
}
// (e) Fresnel at three angles against the analytic answer.
static void glFresnelCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                          GiParams *gp, float yaw, int least) {
	mc_gipixel_glass_strength(s, least);
	glLeast = least * .01f;
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	const float uniform[3] = {1, .5f, .25f};
	glWall = 20; // three blocks from the eye: the centre pixel meets the glass at the yaw itself, up to 70 degrees
	glScene(cells, n, GL_CLEAR_BLOCK, false);
	glWall = 14;
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(yaw));
	float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	p.control.z += 2;
	float *before, *after;
	mc_gipixel_glass_reflections(s, 0);
	glFrame(s, g, enc, scene, depth, &p, &before);
	mc_gipixel_glass_reflections(s, 1);
	glFrame(s, g, enc, scene, depth, &p, &after);
	float *gpu = pixels(enc, mc_gipixel_glass_reflection());
	uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
	int glassTexels = 0, uniformTexels = 0;
	for (int i = 0; i < s->w * s->h; i++) {
		if (!info[i]) continue;
		glassTexels++;
		uniformTexels += gpu[4 * i] == uniform[0] && gpu[4 * i + 1] == uniform[1] && gpu[4 * i + 2] == uniform[2];
	}
	int changed;
	double fresnel[3] = {0, 1, 0}, worstFresnel;
	double blendError = glBlendReplica(&p, opaque, before, after, gpu, info, w, h, s->w, s->h, 1, &changed, fresnel, uniform, &worstFresnel);
	// The centre pixel: its view ray's angle to the glass and the F the blended frame shows there.
	int cx = w / 2, cy = h / 2;
	double o[3], d[3];
	glRay(&p, cx + .5f, cy + .5f, o, d);
	const float *a = before + 4 * (cy * w + cx), *b = after + 4 * (cy * w + cx);
	double measured = (b[0] - a[0]) / (uniform[0] - a[0]);
	printf("GLASS_FRESNEL yaw %.0f, least %d%%: centre pixel %.1f degrees from the normal, F measured %.5f, Schlick %.5f; %d pixels blended, F %.4f-%.4f "
	       "(mean %.4f), worst |F measured - F Schlick| %.2e, worst error against the replica %.2e; %d of %d glass texels uniform\n",
	       yaw, least, acos(fabs(d[2])) * 180 / M_PI, measured, glFresnel(fabs(d[2])), changed, fresnel[1], fresnel[2],
	       changed ? fresnel[0] / changed : 0, worstFresnel, blendError, uniformTexels, glassTexels);
	check(glassTexels > 0 && uniformTexels == glassTexels, "every glass texel mirrors the uniform emission");
	check(changed > w * h / 10, "the blend reaches the glass");
	check(fabs(measured - glFresnel(fabs(d[2]))) <= 2e-3, "the centre pixel's Fresnel is Schlick's for n = 1.5 (or the least set)");
	check(worstFresnel <= 3e-3, "every blended pixel's Fresnel is Schlick's for n = 1.5");
	check(blendError <= 2e-3, "the blend equals its CPU replica");
	free(gpu);
	free(info);
	free(before);
	free(after);
	free(opaque);
}
// (g) Seams: the box lit only by three lamps under its ceiling, the walls' light off screen in the glass taken from the
// corner cache as in the game. Neighbouring texels whose hits lie on one plane, across a block edge or inside one block:
// light that changed tone from block to block would make the first step larger than the second.
static void glSeamCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	glScene(cells, n, GL_CLEAR_BLOCK, 2);
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(20));
	float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	p.settings.w = 2; // the lamps light the walls
	p.control.z += 2;
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_glass_reflections(s, 1);
	glFrame(s, g, enc, scene, depth, &p, NULL);
	float *gpu = pixels(enc, mc_gipixel_glass_reflection());
	int tw = s->w, th = s->h;
	GiPixelParams packed = p;
	packed.screen.z = tw;
	packed.screen.w = th;
	GlassRef *refs = calloc((size_t)tw * th, sizeof(GlassRef));
	double *lum = calloc((size_t)tw * th, sizeof(double)), sum = 0;
	int lit = 0;
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			int i = y * tw + x;
			refs[i] = glReference(cells, n, &packed, opaque, x, y, GL_CLEAR_BLOCK);
			const float *v = gpu + 4 * i;
			lum[i] = .2126 * v[0] + .7152 * v[1] + .0722 * v[2];
			if (refs[i].kind == 1) {
				sum += lum[i];
				lit++;
			}
		}
	double seam[2][2] = {{0}};
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++)
			for (int k = 0; k < 2; k++) {
				int a = y * tw + x, b = k ? a + tw : a + 1;
				if (k ? y + 1 >= th : x + 1 >= tw) continue;
				const GlassRef *ra = refs + a, *rb = refs + b;
				if (ra->kind != 1 || rb->kind != 1 || ra->face != rb->face) continue;
				int axis = ra->face >> 1;
				if (ra->cell[axis] != rb->cell[axis] || lum[a] + lum[b] <= 1e-4) continue;
				bool across = memcmp(ra->cell, rb->cell, sizeof ra->cell) != 0;
				seam[across][0] += fabs(lum[a] - lum[b]) / (.5 * (lum[a] + lum[b]));
				seam[across][1]++;
			}
	double within = seam[0][1] ? seam[0][0] / seam[0][1] : 0, across = seam[1][1] ? seam[1][0] / seam[1][1] : 0;
	printf("GLASS_SEAMS lamp-lit box in the glass: %d texels, mean luminance %.4f; neighbours on one plane, mean relative step "
	       "across a block edge %.4f (%.0f pairs), inside a block %.4f (%.0f pairs)\n", lit, lit ? sum / lit : 0, across, seam[1][1],
	       within, seam[0][1]);
	check(lit > tw * th / 4 && sum / lit > 1e-3, "the lamps light the walls the glass mirrors");
	check(seam[1][1] > 100 && across <= within + .015, "the glass mirror's off-screen light has no seams at block edges");
	free(refs);
	free(lum);
	free(gpu);
	free(opaque);
	mc_gipixel_reflection_light(s, 0, 0);
}
// (h) A scene without glass: once its glass bricks are read back, the pass is skipped (nothing exported, the frame the
// master-off frame); a scene with glass counts its glass cells.
static void glSkipCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	glScene(cells, n, GL_CLEAR_BLOCK, 1);
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(180)); // the glass behind the eye: none on screen, yet the scene holds it
	float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	mc_gipixel_glass_reflections(s, 1);
	p.control.z += 2;
	glFrame(s, g, enc, scene, depth, &p, NULL);
	glFrame(s, g, enc, scene, depth, &p, NULL);
	uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
	int found = 0;
	for (int i = 0; i < s->w * s->h; i++) found += info[i] != 0;
	free(info);
	int64_t withGlass = s->glassBrickCount;
	glScene(cells, n, GL_NO_GLASS, 1);
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(20));
	opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	glFrame(s, g, enc, scene, depth, &p, NULL); // builds the bricks
	uint64_t skipped = glFrame(s, g, enc, scene, depth, &p, NULL);
	bool none = mc_gipixel_glass_reflection() == nil && s->glassReflection == nil;
	mc_gipixel_reflections(s, 0);
	uint64_t off = glFrame(s, g, enc, scene, depth, &p, NULL);
	mc_gipixel_reflections(s, 1);
	printf("GLASS_SKIP glass behind the eye: %d texels found glass, the scene counts %lld glass cells; a scene without glass "
	       "counts %lld and %s (frame %016llx, master off %016llx)\n", found, (long long)withGlass, (long long)s->glassBrickCount,
	       none ? "skips the pass" : "still runs the pass", skipped, off);
	check(found == 0 && withGlass == 24 * 14, "glass behind the eye shows nowhere and the bricks count every glass cell");
	check(s->glassBrickCount == 0 && none, "a scene without glass skips the glass mirror once its bricks are read");
	check(skipped == off, "the skipped pass leaves the master-off frame");
}
// At the half grid a family's texels need not match the CPU reference exactly where the reflected emitters change colour
// (about 70% do in this box); every one must lie within the references of the texels one half texel around it.
#define GL_HALF_SHARE .6
// (j) Half grid (glassScale 2). Every family again, faces and distances exact, the mirrored image a half-grid one (its
// colour-coded emitters blur over a texel at their edges). The edge-bleed probe: clear blocks with the frame band, every
// texel that shows no glass (frame rows included, beside glass texels) has no face code and no light. Against the full
// grid on the lamp-lit box, as the game lights it: mean and worst difference per texel and the bias.
static void glHalfGridCases(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                            GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	mc_gipixel_glass_scale(s, 2);
	glFamilyCase(s, g, enc, scene, depth, p, cells, gp, GL_MIXED_BLOCKS, GL_HALF_SHARE);
	glFamilyCase(s, g, enc, scene, depth, p, cells, gp, GL_MIXED_PANES, GL_HALF_SHARE);
	// edge bleed
	glScene(cells, n, GL_CLEAR_BLOCK, 1);
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(20));
	simd_float4x4 viewProj = simd_mul(proj, p.view);
	float *opaque = wrDepth(cells, n, &p, viewProj, w, h);
	glFrameBand(opaque, &p, viewProj, w, h * 9 / 20, h / 2, GL_CLEAR_BLOCK);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	p.control.z += 2;
	glFrame(s, g, enc, scene, depth, &p, NULL);
	float *gpu = pixels(enc, mc_gipixel_glass_reflection());
	uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
	int tw = s->w, th = s->h, beside = 0, bled = 0, none = 0;
	GiPixelParams packed = p;
	packed.screen.z = tw;
	packed.screen.w = th;
	int *kind = calloc((size_t)tw * th, sizeof(int));
	for (int i = 0; i < tw * th; i++) kind[i] = glReference(cells, n, &packed, opaque, i % tw, i / tw, GL_CLEAR_BLOCK).kind;
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			int i = y * tw + x;
			if (kind[i] != 0) continue;
			none++;
			bool next = (x > 0 && kind[i - 1] == 1) || (x + 1 < tw && kind[i + 1] == 1) || (y > 0 && kind[i - tw] == 1) ||
			            (y + 1 < th && kind[i + tw] == 1);
			beside += next;
			const float *v = gpu + 4 * i;
			bled += info[i] != 0 || v[0] != 0 || v[1] != 0 || v[2] != 0 || v[3] != 0;
		}
	printf("GLASS_HALF edge bleed: %d texels without glass (%d beside glass texels), %d with a face code or light\n", none, beside, bled);
	check(beside > 100 && bled == 0, "no texel without glass takes a reflection at the half grid");
	free(kind);
	free(gpu);
	free(info);
	free(opaque);
	// against the full grid on the lamp-lit box
	glScene(cells, n, GL_CLEAR_BLOCK, 2);
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(20));
	opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	p.settings.w = 2;
	p.control.z += 2;
	mc_gipixel_reflection_light(s, -1, 1);
	float *image[2];
	uint8_t *codes[2];
	for (int k = 0; k < 2; k++) {
		mc_gipixel_glass_scale(s, k ? 2 : 1);
		glFrame(s, g, enc, scene, depth, &p, NULL);
		image[k] = pixels(enc, mc_gipixel_glass_reflection());
		codes[k] = glReadInfo(enc, mc_gipixel_glass_info());
	}
	double sum[2] = {0}, difference = 0, worst = 0;
	int both = 0, codeDiffers = 0, distanceDiffers = 0;
	for (int i = 0; i < tw * th; i++) {
		codeDiffers += codes[0][i] != codes[1][i];
		if (!codes[0][i] || !codes[1][i]) continue;
		distanceDiffers += image[0][4 * i + 3] != image[1][4 * i + 3]; // (the face's distance, as stored)
		double l[2];
		for (int k = 0; k < 2; k++) l[k] = .2126 * image[k][4 * i] + .7152 * image[k][4 * i + 1] + .0722 * image[k][4 * i + 2];
		sum[0] += l[0];
		sum[1] += l[1];
		double d = fabs(l[1] - l[0]) / fmax(l[0], 1e-3);
		difference += d;
		worst = fmax(worst, d);
		both++;
	}
	double bias = sum[1] / fmax(sum[0], 1e-9) - 1, mean = both ? difference / both : 0;
	printf("GLASS_HALF against the full grid, lamp-lit box: %d texels, mean luminance %.5f full, %.5f half (bias %+.2f%%); mean "
	       "difference per texel %.2f%%, worst %.1f%%; %d texels whose face code differs, %d whose stored distance does\n", both,
	       sum[0] / fmax(both, 1), sum[1] / fmax(both, 1), 100 * bias, 100 * mean, 100 * worst, codeDiffers, distanceDiffers);
	check(codeDiffers == 0 && distanceDiffers == 0, "the half grid finds the full grid's glass, texel for texel");
	check(fabs(bias) <= .02 && mean <= .05, "the half grid's reflection keeps the full grid's light");
	for (int k = 0; k < 2; k++) {
		free(image[k]);
		free(codes[k]);
	}
	mc_gipixel_reflection_light(s, 0, 0);
	mc_gipixel_glass_scale(s, 1);
}
// (m) Through stained glass: the box of case (a) with one uniform emission and a blue stained pane wall (z = 27, a bar
// along x, the density writeGlass gives vanilla blue stained glass) behind the eye, before the far wall. A mirrored ray that
// crosses the pane must see the wall as the author draws the pane over it, (1 - a) + a x colour of its texture (the
// table mc_gipixel_glass_blend takes; here a = .64 and vanilla blue's sRGB 51, 76, 178), within 3% per colour ratio: not
// the absorption the diffuse paths use for light through glass, which leaves the wall almost pure blue.
static void glTintCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	glScene(cells, n, GL_CLEAR_BLOCK, false);
	const int paneId = 450, paneZ = 27;
	for (int y = 6; y < 20; y++)
		for (int x = 1; x < n - 1; x++) {
			GiCell *c = cells + giIndex(x, y, paneZ, n);
			memset(c, 0, sizeof(*c));
			c->sky[0] = 1;
			c->sky[1] = paneId;
			c->sky[2] = 3;
			c->sky[3] = 3; // arms west and east: one bar along x
			c->albedo[0] = 5.41f; // vanilla blue's density (writeGlass)
			c->albedo[1] = 3.68f;
			c->albedo[2] = 0;
		}
	publish(g, cells, gp);
	const float alpha = .64f, srgb[3] = {51 / 255.f, 76 / 255.f, 178 / 255.f};
	float factor[3];
	uint32_t word = 1u << 24;
	for (int k = 0; k < 3; k++) {
		float linear = srgb[k] <= .04045f ? srgb[k] / 12.92f : powf((srgb[k] + .055f) / 1.055f, 2.4f);
		factor[k] = 1 - alpha + alpha * linear;
		word |= (uint32_t)lroundf(factor[k] * 255) << (8 * k);
		factor[k] = lroundf(factor[k] * 255) / 255.f; // (as the table holds it)
	}
	uint32_t *table = calloc(paneId + 1, sizeof(uint32_t));
	table[paneId] = word;
#ifndef GI_GLASS_TINT_BASE
	mc_gipixel_glass_blend(table, paneId + 1);
#endif
	free(table);
	glSetCamera(&p, proj, glYaw(10));
	float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	mc_gipixel_glass_reflections(s, 1);
	p.control.z += 2;
	glFrame(s, g, enc, scene, depth, &p, NULL);
	float *gpu = pixels(enc, mc_gipixel_glass_reflection());
	int tw = s->w, th = s->h, through = 0, right = 0;
	double sum[3] = {0};
	GiPixelParams packed = p;
	packed.screen.z = tw;
	packed.screen.w = th;
	for (int y = 0; y < th; y++)
		for (int x = 0; x < tw; x++) {
			GlassRef r = glReference(cells, n, &packed, opaque, x, y, GL_CLEAR_BLOCK);
			if (r.kind != 1 || r.cell[2] != n - 1) continue;
			// where the mirrored ray crosses the pane's plane: inside the pane wall, away from its edges
			double o[3], d[3];
			glRay(&packed, (x + .5f) * w / tw, (y + .5f) * h / th, o, d);
			double t = (glFacePlane(GL_CLEAR_BLOCK) - o[2]) / d[2], sx = o[0] + d[0] * t, sy = o[1] + d[1] * t;
			double u = (paneZ + .5 - glFacePlane(GL_CLEAR_BLOCK)) / -d[2], px = sx + d[0] * u, py = sy + d[1] * u;
			if (px < 1.1 || px > n - 1.1 || py < 6.1 || py > 19.9) continue;
			const float *v = gpu + 4 * (y * tw + x);
			through++;
			bool ok = true;
			for (int k = 0; k < 3; k++) {
				double expected = r.rgb[k] * factor[k];
				sum[k] += v[k] / fmax(r.rgb[k], 1e-6);
				ok &= fabs(v[k] - expected) <= .03 * expected + 1e-3;
			}
			right += ok;
		}
	double mean[3] = {sum[0] / fmax(through, 1), sum[1] / fmax(through, 1), sum[2] / fmax(through, 1)};
	printf("GLASS_TINT the wall in the mirror through a blue pane: kept r %.3f g %.3f b %.3f (as drawn %.3f %.3f %.3f; blue over red "
	       "%.2f against %.2f); %d of %d texels within 3%%\n", mean[0], mean[1], mean[2], factor[0], factor[1], factor[2],
	       mean[2] / fmax(mean[0], 1e-6), factor[2] / factor[0], right, through);
	check(through > tw * th / 20, "enough mirrored rays cross the pane");
	check(right >= .99 * through, "a mirror sees through stained glass as the author draws it");
	free(gpu);
	free(opaque);
#ifndef GI_GLASS_TINT_BASE
	mc_gipixel_glass_blend(NULL, 0);
#endif
}
// (i) A held camera under TAA's jitter: two frames whose projections carry different sub-pixel jitter, as ShadeTaa.jitter
// shifts them (up to half a world pixel each way), with the depth drawn through them, give the same glass mirror texel for
// texel at the full and the half grid: the mirror is traced on the unjittered texel centres (giReflectSteady). Jittered rays
// moved its reflections from frame to frame, and nothing averages the mirror over frames. With history (the mirrors'
// history, mcopt.shade.ptgi.test.reflections.history) the second frame keeps the first's history: a held camera reprojects
// every texel onto itself, and the mirror must still be the same.
static void glJitterCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                         GiCell *cells, GiParams *gp, int scale, int history) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	mc_gipixel_glass_scale(s, scale);
	glScene(cells, n, GL_CLEAR_BLOCK, true);
	publish(g, cells, gp);
	mc_gipixel_glass_reflections(s, 1);
#ifndef GI_MIRROR_MOTION_BASE
	mc_gipixel_mirror_history(s, history);
#endif
	const float jitter[2][2] = {{.45f, .3f}, {-.4f, -.45f}};
	float *mirror[2];
	uint8_t *codes[2];
	for (int f = 0; f < 2; f++) {
		simd_float4x4 shift = matrix_identity_float4x4;
		shift.columns[3].x = 2 * jitter[f][0] / w;
		shift.columns[3].y = 2 * jitter[f][1] / h;
		simd_float4x4 jittered = simd_mul(shift, proj);
		p.projection = jittered;
		glSetCamera(&p, jittered, glYaw(20));
		float *opaque = wrDepth(cells, n, &p, simd_mul(jittered, p.view), w, h);
		wrUpload(enc, depth, opaque);
		wrUpload(enc, s->rasterDepth, opaque);
		free(opaque);
		p.control.z += 2;
		p.control.w = f == 0 || !history;
		glFrame(s, g, enc, scene, depth, &p, NULL);
		mirror[f] = pixels(enc, mc_gipixel_glass_reflection());
		codes[f] = glReadInfo(enc, mc_gipixel_glass_info());
	}
	int texels = s->w * s->h, glass = 0, same = 0, codeDiffers = 0;
	for (int i = 0; i < texels; i++) {
		if (!codes[0][i] && !codes[1][i]) continue;
		glass++;
		bool equal = codes[0][i] == codes[1][i];
		codeDiffers += !equal;
		for (int c = 0; c < 4 && equal; c++) equal = fabsf(mirror[0][4 * i + c] - mirror[1][4 * i + c]) <= 1e-3f * fmaxf(1, fabsf(mirror[0][4 * i + c]));
		same += equal;
	}
	printf("GLASS_JITTER %s grid%s: two jitters, held camera: %d of %d glass texels the same (%d with another face code)\n",
	       scale == 2 ? "half" : "full", history ? ", history" : "", same, glass, codeDiffers);
	check(glass > texels / 8 && same >= .999 * glass, "a held camera's glass mirror does not move with TAA's jitter");
	for (int f = 0; f < 2; f++) {
		free(mirror[f]);
		free(codes[f]);
	}
	mc_gipixel_glass_scale(s, 1);
#ifndef GI_MIRROR_MOTION_BASE
	mc_gipixel_mirror_history(s, 0);
#endif
}
// (k) The author's sky (mcopt.shade.ptgi.test.reflections.glassSky, ptgi_glass_sky.metal): where a mirrored ray leaves the
// traced volume, the glass shows his sky as his glossy glass shows it, and only there. The sky pass's library is composed as
// GiGlassSky.java composes it (the water module's pass library, then ptgi_glass_sky.metal), with this check's defines in place
// of the game's (no screen reflections: the atmosphere LUT, a gradient here; clouds and aurora off), and the shade globals of
// a sunny frame (fixture.h's mc_shade_bind_render). A probe kernel compiled beside it calls the author's shadeGlossy as
// terrain_own.metal calls it for stained glass, for a fragment of clear glass on each texel's face along its view ray, open
// to the sky and in the sun: its reflection term (sky x Fresnel + glint) is what a missed texel times its Fresnel must equal.
static NSString *glSkySource(NSString *dir) {
	NSMutableString *src = [NSMutableString stringWithString:@"#define MCOPT_HDR\n#define MCOPT_SHADE\n#define SHADE_HAZE_EDGE 1\n#define SHADE_HAZE_MIE_G 0.5\n"];
	NSArray *parts = @[@"shade_look.metal", @"shade_common.metal", @"shade_clouds.metal", @"shade_m2.metal", @"shade_dims.metal",
	                   @"shade_dynlight.metal", @"shade_post.metal", @"#define SHADE_WATER 1\n#define SHADE_GLOSSY 1\n#define SHADE_SSR_PREV 1\n",
	                   @"water.metal", @"ptgi_glass_sky.metal"];
	for (NSString *name in parts) {
		if ([name hasPrefix:@"#"]) {
			[src appendString:name];
			continue;
		}
		NSError *error = nil;
		NSString *part = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:&error];
		check(part != nil, error.localizedDescription.UTF8String);
		[src appendFormat:@"%@\n", part];
	}
	[src appendString:@
		"struct GlSkyProbe { float4 v; float4 n; }; // v: the unit view ray and the face's distance, n: the face normal\n"
		"kernel void gl_sky_probe(device const GlSkyProbe *in [[buffer(0)]], device float4 *out [[buffer(1)]],\n"
		"                         constant ShadeWaterParams &wp [[buffer(2)]], constant ShadeFrame &f [[buffer(16)]],\n"
		"                         constant ShadeLook &L [[buffer(17)]], constant ShadeResources &R [[buffer(19)]],\n"
		"                         texture2d<half> lut [[texture(17)]], sampler lutS [[sampler(13)]], depth2d<float> depth [[texture(1)]],\n"
		"                         texture2d<float> hz [[texture(2)]], uint i [[thread_position_in_grid]]) {\n"
		"	float3 p = shadeEye(f.invViewProj) + in[i].v.xyz * in[i].v.w;\n"
		"	float4 g = shadeGlossy(0.0, 0.0, p, in[i].n.xyz, float2(0.0), half(1.0), half(1.0), 1.0, 0.0, f, &L, &R, wp, lut, lutS, lut,\n"
		"	                       depth, lut, hz);\n"
		"	out[i] = float4(g.rgb * g.a, g.a);\n"
		"}\n"];
	// (l) stained glass as the translucent pass composes it: terrain_own.metal's own soGlassTraced, soGlassShare and
	// soGlassMix (its fenced block, read from the file), and a probe that follows shade_own_fs's call: the traced mirror,
	// the Glossy glass path where the share is below one, mixed by the share
	NSError *error = nil;
	NSString *terrain = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"terrain_own.metal"]
	                                              encoding:NSUTF8StringEncoding error:&error];
	check(terrain != nil, error.localizedDescription.UTF8String);
	NSRange from = [terrain rangeOfString:@"#if defined(MCOPT_GI) && defined(SHADE_WATER)\n// The traced glass mirror over a stained glass fragment"];
	check(from.location != NSNotFound, "terrain_own.metal still has the stained glass mirror's block");
	NSRange to = [terrain rangeOfString:@"\n#endif\n" options:0 range:NSMakeRange(from.location, terrain.length - from.location)];
	check(to.location != NSNotFound, "the stained glass mirror's block ends");
	[src appendFormat:@"#define MCOPT_GI 1\n%@\n#endif\n", [terrain substringWithRange:NSMakeRange(from.location, to.location - from.location)]];
	[src appendString:@
		"struct GlComposeIn { float4 v; float4 n; float4 lit; }; // the unit view ray and the face's distance, the face normal, the lit glass (a 0: none)\n"
		"kernel void gl_compose_probe(device const GlComposeIn *in [[buffer(0)]], device float4 *out [[buffer(1)]],\n"
		"                             constant ShadeWaterParams &wp [[buffer(2)]], constant uint2 &size [[buffer(3)]],\n"
		"                             constant uint &mode [[buffer(4)]], constant ShadeFrame &f [[buffer(16)]],\n"
		"                             constant ShadeLook &L [[buffer(17)]], constant ShadeResources &R [[buffer(19)]],\n"
		"                             texture2d<half> lut [[texture(17)]], sampler lutS [[sampler(13)]], depth2d<float> depth [[texture(1)]],\n"
		"                             texture2d<float> hz [[texture(2)]], texture2d<half> scene [[texture(3)]],\n"
		"                             texture2d<half> glass [[texture(4)]], texture2d<uint> info [[texture(5)]], uint2 xy [[thread_position_in_grid]]) {\n"
		"	if (any(xy >= size)) return;\n"
		"	uint i = xy.y * size.x + xy.x;\n"
		"	float3 radiance = in[i].lit.rgb;\n"
		"	float alpha = in[i].lit.a;\n"
		"	if (alpha <= 0.0) { out[i] = 0.0; return; }\n"
		"	float3 p = shadeEye(f.invViewProj) + in[i].v.xyz * in[i].v.w;\n"
		"	float3 traced = radiance;\n"
		"	float tracedAlpha = alpha;\n"
		"	float weights = soGlassTraced(traced, tracedAlpha, p, half3(in[i].n.xyz), float2(xy) + 0.5, f, scene, glass, info, 0.0);\n"
		"	// mode 1: the switch at one half that came before soGlassShare (GI_GLASS_HALO_SWITCH)\n"
		"	float share = mode == 1 ? (weights >= 0.5 ? 1.0 : 0.0) : soGlassShare(weights);\n"
		"	if (share < 1.0) {\n"
		"		float4 g = shadeGlossy(radiance, alpha, p, in[i].n.xyz, float2(xy) + 0.5, half(1.0), half(1.0), 1.0, 0.0, f, &L, &R, wp, lut,\n"
		"		                       lutS, lut, depth, lut, hz);\n"
		"		radiance = g.rgb;\n"
		"		alpha = g.a;\n"
		"	}\n"
		"	if (share > 0.0) soGlassMix(radiance, alpha, traced, tracedAlpha, share);\n"
		"	out[i] = float4(radiance * alpha, weights);\n"
		"}\n"];
	return src;
}
static id<MTLRenderPipelineState> glSkyPipeline;
static id<MTLComputePipelineState> glSkyProbe, glComposeProbe;
static id<MTLTexture> glSkyHz;
// The shade globals of a sunny frame with the sun at sun (unit) and the camera of p, as ShadeFrame lays them out
// (shade_common.metal: viewProj 128, invViewProj 192, sunDirWorld 480, moonDirWorld 512, lightDirWorld 528, sunColor 544,
// screen 848); the look, ShadeGpu and every other field zero (no screen reflections, haze, clouds or aurora).
static void glSkyGlobals(id<MTLDevice> device, NSString *dir, const GiPixelParams *p, simd_float4x4 viewProj, const double sun[3],
                         int w, int h) {
	if (!glSkyPipeline) {
		NSError *error = nil;
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		o.mathMode = MTLMathModeFast; // (as mc_shade_library)
		id<MTLLibrary> lib = [device newLibraryWithSource:glSkySource(dir) options:o error:&error];
		check(lib != nil, error.localizedDescription.UTF8String);
		MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
		pd.vertexFunction = [[lib newFunctionWithName:@"gi_glass_sky_vs"] autorelease];
		pd.fragmentFunction = [[lib newFunctionWithName:@"gi_glass_sky_fs"] autorelease];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float; // (as GiGlassSky through mc_shade_pso)
		glSkyPipeline = [device newRenderPipelineStateWithDescriptor:pd error:&error];
		check(glSkyPipeline != nil, "the glass sky pipeline builds");
		glSkyProbe = [device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"gl_sky_probe"] autorelease] error:&error];
		check(glSkyProbe != nil, "the shadeGlossy probe builds");
		glComposeProbe = [device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"gl_compose_probe"] autorelease] error:&error];
		check(glComposeProbe != nil, "the stained glass composition probe builds");
		[lib release];
		// the atmosphere: a LUT whose every texel differs (a gradient over both axes), so a wrong direction shows
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:128 height:64 mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead;
		testShadeLut = [device newTextureWithDescriptor:td];
		_Float16 *lut = calloc(128 * 64 * 4, sizeof(_Float16));
		for (int y = 0; y < 64; y++)
			for (int x = 0; x < 128; x++) {
				_Float16 *t = lut + 4 * (y * 128 + x);
				t[0] = (_Float16)(.2f + .6f * x / 127);
				t[1] = (_Float16)(.3f + .5f * y / 63);
				t[2] = (_Float16)(.9f - .4f * x / 127 + .2f * y / 63);
				t[3] = 1;
			}
		[testShadeLut replaceRegion:MTLRegionMake2D(0, 0, 128, 64) mipmapLevel:0 withBytes:lut bytesPerRow:128 * 4 * sizeof(_Float16)];
		free(lut);
		td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:1 height:1 mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead;
		testShadeDummy = [device newTextureWithDescriptor:td];
		td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:1 height:1 mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead;
		glSkyHz = [device newTextureWithDescriptor:td];
		MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor new] autorelease];
		sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
		sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
		testShadeLinear = [device newSamplerStateWithDescriptor:sd];
		testShadeLook = [device newBufferWithLength:2048 options:MTLResourceStorageModeShared];
		testShadeGpu = [device newBufferWithLength:512 options:MTLResourceStorageModeShared];
		testShadeResources = [device newBufferWithLength:64 * 8 options:MTLResourceStorageModeShared];
		uint64_t *ids = testShadeResources.contents;
		for (int i = 0; i < 64; i++) ids[i] = testShadeDummy.gpuResourceID._impl;
	}
	if (!testShadeFrame) testShadeFrame = [device newBufferWithLength:1024 options:MTLResourceStorageModeShared];
	char *f = testShadeFrame.contents;
	memset(f, 0, 1024);
	memcpy(f + 128, &viewProj, 64);
	memcpy(f + 192, &p->invViewProj, 64);
	float s4[4] = {(float)sun[0], (float)sun[1], (float)sun[2], (float)sun[1]}, moon[4] = {0, -1, 0, 1};
	float light[4] = {s4[0], s4[1], s4[2], 1}, color[4] = {3, 2.7f, 2.4f, 2.8f}, screen[4] = {(float)w, (float)h, 1.f / w, 1.f / h};
	memcpy(f + 480, s4, 16);
	memcpy(f + 512, moon, 16);
	memcpy(f + 528, light, 16);
	memcpy(f + 544, color, 16);
	memcpy(f + 848, screen, 16);
}
static void glSkyGlobalsOff(void) {
	[testShadeFrame release];
	testShadeFrame = nil; // (the rest stays for the next case: mc_shade_frame_bytes alone says whether there is a frame)
}
// The probe for every trace texel: the texel's view ray (unjittered, as the kernel's) and face from its code, the distance
// from the texture; out[i] = his glossy glass's reflection term (rgb) and its Fresnel (a).
static float *glSkyExpected(Enc *enc, const GiPixelParams *p, const float *mirror, const uint8_t *info, int tw, int th) {
	id<MTLDevice> device = enc->ctx->device;
	id<MTLBuffer> in = [device newBufferWithLength:(NSUInteger)tw * th * 32 options:MTLResourceStorageModeShared];
	id<MTLBuffer> out = [device newBufferWithLength:(NSUInteger)tw * th * 16 options:MTLResourceStorageModeShared];
	float *v = in.contents;
	float eye[3];
	wrEye(p, eye);
	for (int ty = 0; ty < th; ty++)
		for (int tx = 0; tx < tw; tx++) {
			int i = ty * tw + tx;
			float q[3];
			float px = (tx + .5f) * p->screen.x / tw - p->projection.columns[2].x * .5f * p->screen.x;
			float py = (ty + .5f) * p->screen.y / th - p->projection.columns[2].y * .5f * p->screen.y;
			wrUnproject(p, px, py, .5f, q);
			float d[3] = {q[0] - eye[0], q[1] - eye[1], q[2] - eye[2]}, len = sqrtf(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
			int code = info[i], face = (code & 7) - 1;
			float *e = v + 8 * i;
			for (int k = 0; k < 3; k++) e[k] = d[k] / len;
			e[3] = fabsf(mirror[4 * i + 3]);
			e[4] = e[5] = e[6] = e[7] = 0;
			if (code) e[4 + (face >> 1)] = (face & 1) ? 1 : -1;
			else e[6] = 1;
		}
	float wp[36] = {0};
	wp[14] = 1; // tune.z: the reflection strength at its default
	id<MTLComputeCommandEncoder> c = [mc_frame_cmd(enc) computeCommandEncoder];
	[c setComputePipelineState:glSkyProbe];
	[c setBuffer:in offset:0 atIndex:0];
	[c setBuffer:out offset:0 atIndex:1];
	[c setBytes:wp length:sizeof wp atIndex:2];
	[c setBuffer:testShadeFrame offset:0 atIndex:16];
	[c setBuffer:testShadeLook offset:0 atIndex:17];
	[c setBuffer:testShadeResources offset:0 atIndex:19];
	[c useResource:testShadeDummy usage:MTLResourceUsageRead];
	[c setTexture:testShadeLut atIndex:17];
	[c setSamplerState:testShadeLinear atIndex:13];
	[c setTexture:glSkyHz atIndex:1]; // (read only with screen reflections from last frame, off here)
	[c setTexture:glSkyHz atIndex:2];
	[c dispatchThreads:MTLSizeMake((NSUInteger)tw * th, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[c endEncoding];
	finish(enc);
	float *r = malloc((size_t)tw * th * 16);
	memcpy(r, out.contents, (size_t)tw * th * 16);
	[in release];
	[out release];
	return r;
}
// The scenes: 0 open (the glass wall and the floor in front of it, nothing else on the eye's side), 1 the closed box (every
// mirrored ray hits a wall), 2 the open scene under a roof one block above the glass (the upper glass mirrors the roof).
// Emitting floor, walls and roof (the uniform emission), so a hit shows, and the GI's own sun and sky stay off.
static void glSkyScene(GiCell *cells, int n, int kind) {
	glScene(cells, n, GL_CLEAR_BLOCK, false);
	if (kind == 1) return;
	for (int z = glWall + 1; z < n; z++)
		for (int y = 6; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				memset(c, 0, sizeof(*c));
				c->sky[0] = 1;
				if (kind == 2 && y == 21) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
					c->albedo[3] = 1;
					c->emission[0] = 1;
					c->emission[1] = .5f;
					c->emission[2] = .25f;
				}
			}
}
// What the texel's mirrored ray does by the CPU walk: 0 no clear glass texel, 1 a hit, 2 it leaves the volume, -1 too close
// to call (an edge of the glass, or a ray within .02 block of an edge it passes or meets).
static int glSkyRay(const GiCell *cells, int n, const GiPixelParams *p, const float *depth, int tx, int ty) {
	GlassRef r = glReference(cells, n, p, depth, tx, ty, GL_CLEAR_BLOCK);
	if (r.kind == 1) return 1;
	if (r.kind == 0) return 0;
	// glReference masks misses too: walk again, and call it a miss only if nearby rays miss as well
	float px = (tx + .5f) * p->screen.x / p->screen.z, py = (ty + .5f) * p->screen.y / p->screen.w;
	int misses = 0;
	for (int k = 0; k < 5; k++) {
		double o[3], d[3];
		glRay(p, px + (k == 1) * .05f - (k == 2) * .05f, py + (k == 3) * .05f - (k == 4) * .05f, o, d);
		if (d[2] >= 0) return -1;
		double t = (glFacePlane(GL_CLEAR_BLOCK) - o[2]) / d[2];
		double s[3] = {o[0] + d[0] * t, o[1] + d[1] * t, glFacePlane(GL_CLEAR_BLOCK)};
		if (fmin(fmin(s[0] - 4, 28 - s[0]), fmin(s[1] - 6, 20 - s[1])) < .02) return -1;
		double m[3] = {s[0], s[1], s[2] + .003}, md[3] = {d[0], d[1], -d[2]}, normal[3], near;
		int cell[3];
		misses += wrWalk(cells, n, m, md, 1e9, cell, normal, &near) == -1;
	}
	return misses == 5 ? 2 : -1;
}
typedef struct {
	int glass, hits, misses, hitsChanged, missesOff, glint;
	double worstMiss, worstBlend, brightest, frameOff;
	uint64_t on, off;
} GlSkyResult;
// One scene, three frames: the glass mirror off, on with the GI sky (no sky pass), on with the author's sky.
static GlSkyResult glSkyRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p,
                            GiCell *cells, GiParams *gp, NSString *dir, int kind, float pitch, float yaw) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	GlSkyResult r = {0};
	glSkyScene(cells, n, kind);
	publish(g, cells, gp);
	simd_float4x4 proj = p->projection;
	glSetCamera(p, proj, simd_mul(wrPitch(pitch), glYaw(yaw)));
	float *opaque = wrDepth(cells, n, p, simd_mul(proj, p->view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	// the sun in the mirrored direction of the centre pixel
	double o[3], d[3];
	glRay(p, w / 2 + .5f, h / 2 + .5f, o, d);
	double sun[3] = {d[0], d[1], -d[2]};
	check(sun[1] > .05, "the glass sky scene's centre mirrors a ray above the horizon");
	glSkyGlobals(enc->ctx->device, dir, p, simd_mul(proj, p->view), sun, w, h);
	float *before, *plain, *after;
	p->control.z += 3;
	mc_gipixel_glass_reflections(s, 0);
	glFrame(s, g, enc, scene, depth, p, &before);
	mc_gipixel_glass_reflections(s, 1);
	mc_gipixel_glass_sky(s, nil);
	glFrame(s, g, enc, scene, depth, p, &plain);
	float *mirrorOff = pixels(enc, mc_gipixel_glass_reflection());
	// GI_GLASS_SKY_BASE=1: the frame drawn without the sky pass, as the commit before it drew it, to show the case fails there
	mc_gipixel_glass_sky(s, getenv("GI_GLASS_SKY_BASE") ? nil : glSkyPipeline);
	glFrame(s, g, enc, scene, depth, p, &after);
	float *mirror = pixels(enc, mc_gipixel_glass_reflection());
	uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
	float *expected = glSkyExpected(enc, p, mirror, info, s->w, s->h);
	GiPixelParams packed = *p; // (the trace grid's size in screen.zw, as the kernel's parameters carry it)
	packed.screen.z = s->w;
	packed.screen.w = s->h;
	for (int i = 0; i < s->w * s->h; i++) {
		int ray = glSkyRay(cells, n, &packed, opaque, i % s->w, i / s->w);
		if (ray == 0 || !info[i]) continue;
		r.glass++;
		bool same = !memcmp(mirror + 4 * i, mirrorOff + 4 * i, 16);
		if (ray == 1) {
			r.hits++;
			r.hitsChanged += !same;
		} else if (ray == 2) {
			r.misses++;
			r.missesOff += mirrorOff[4 * i] != 0 || mirrorOff[4 * i + 1] != 0 || mirrorOff[4 * i + 2] != 0;
			const float *e = expected + 4 * i;
			for (int k = 0; k < 3; k++) {
				double got = mirror[4 * i + k] * e[3];
				r.worstMiss = fmax(r.worstMiss, fabs(got - e[k]) / (e[k] + 1e-3));
			}
			double luma = mirror[4 * i] + mirror[4 * i + 1] + mirror[4 * i + 2];
			r.brightest = fmax(r.brightest, luma);
			r.glint += luma > 10; // (the gradient sky gives at most about 3: the sun's glint is far brighter)
		}
	}
	int changed;
	double fresnel[3] = {0, 1, 0}, worstF;
	r.worstBlend = glBlendReplica(p, opaque, before, after, mirror, info, w, h, s->w, s->h, 1, &changed, fresnel, NULL, &worstF);
	r.on = wrHash(after, (size_t)w * h * 4);
	r.off = wrHash(plain, (size_t)w * h * 4);
	free(before);
	free(plain);
	free(after);
	free(mirrorOff);
	free(mirror);
	free(info);
	free(expected);
	free(opaque);
	return r;
}
static void glSkyCases(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                       GiCell *cells, GiParams *gp, NSString *dir) {
	const char *names[] = {"open sky", "closed box", "under a roof"};
	const float pitch[] = {-12, -12, -12};
	for (int kind = 0; kind < 3; kind++) {
		GlSkyResult r = glSkyRun(s, g, enc, scene, depth, &p, cells, gp, dir, kind, pitch[kind], 10);
		printf("GLASS_SKY %s: %d clear glass texels, %d mirror a hit (%d changed by the sky), %d leave the volume (worst |texel x F - "
		       "shadeGlossy's reflection| / it %.2e, %d sunlit by the glint, brightest %.1f, %d lit before by the GI sky); blend against "
		       "its replica %.2e; frame %s the GI sky's\n",
		       names[kind], r.glass, r.hits, r.hitsChanged, r.misses, r.worstMiss, r.glint, r.brightest, r.missesOff, r.worstBlend,
		       r.on == r.off ? "=" : "!=");
		check(r.hitsChanged == 0, "the author's sky leaves every texel whose mirrored ray hits something as it was");
		check(r.worstBlend <= 2e-3, "the blend of the glass with the author's sky equals its CPU replica");
		if (kind == 0) {
			check(r.misses > r.glass / 4, "the open scene's glass mirrors the sky");
			check(r.worstMiss <= .03, "a missed texel times its Fresnel is the author's glossy glass reflection (sky and glint) within 3%");
			check(r.glint > 0, "the sun's glint shows where the mirror looks at the sun");
		}
		if (kind == 1) {
			check(r.misses == 0 && r.on == r.off, "where every mirrored ray hits a wall, the sky pass changes nothing");
		}
		if (kind == 2) {
			check(r.hits > r.glass / 5, "the roof catches the upper glass's mirrored rays");
			check(r.misses > 0 && r.worstMiss <= .03, "the rays that pass under the roof show the author's sky");
		}
	}
	// a held camera under two jitters keeps every glass texel, the sky's included, at the full and the half grid
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	glSkyScene(cells, n, 0);
	publish(g, cells, gp);
	const float jitter[2][2] = {{.45f, .3f}, {-.4f, -.45f}};
	for (int scale = 1; scale <= 2; scale++) {
		mc_gipixel_glass_scale(s, scale);
		float *mirror[2];
		uint8_t *codes[2];
		for (int f = 0; f < 2; f++) {
			simd_float4x4 shift = matrix_identity_float4x4;
			shift.columns[3].x = 2 * jitter[f][0] / w;
			shift.columns[3].y = 2 * jitter[f][1] / h;
			simd_float4x4 jittered = simd_mul(shift, proj);
			p.projection = jittered;
			glSetCamera(&p, jittered, simd_mul(wrPitch(-12), glYaw(10)));
			float *opaque = wrDepth(cells, n, &p, simd_mul(jittered, p.view), w, h);
			wrUpload(enc, depth, opaque);
			wrUpload(enc, s->rasterDepth, opaque);
			free(opaque);
			double sun[3] = {0, .5, .866};
			glSkyGlobals(enc->ctx->device, dir, &p, simd_mul(jittered, p.view), sun, w, h);
			p.control.z += 2;
			glFrame(s, g, enc, scene, depth, &p, NULL);
			mirror[f] = pixels(enc, mc_gipixel_glass_reflection());
			codes[f] = glReadInfo(enc, mc_gipixel_glass_info());
		}
		p.projection = proj;
		int texels = s->w * s->h, glass = 0, same = 0, sky = 0;
		for (int i = 0; i < texels; i++) {
			if (!codes[0][i] && !codes[1][i]) continue;
			glass++;
			bool equal = codes[0][i] == codes[1][i];
			for (int c = 0; c < 4 && equal; c++) equal = fabsf(mirror[0][4 * i + c] - mirror[1][4 * i + c]) <= 1e-3f * fmaxf(1, fabsf(mirror[0][4 * i + c]));
			same += equal;
			sky += mirror[0][4 * i + 2] > .3f; // (the gradient's blue: the emitting floor has little)
		}
		printf("GLASS_SKY_JITTER %s grid: two jitters, held camera: %d of %d glass texels the same, %d showing the sky\n",
		       scale == 2 ? "half" : "full", same, glass, sky);
		check(glass > texels / 8 && sky > glass / 4 && same >= .999 * glass, "a held camera's glass mirror with the author's sky does not move with TAA's jitter");
		for (int f = 0; f < 2; f++) {
			free(mirror[f]);
			free(codes[f]);
		}
	}
	// At the half grid, the edge between the roof the upper glass mirrors and the sky below it (scene 2) follows the trace
	// grid: a trace texel beside that edge shows what its own mirrored ray reaches (the sky and its glint, or the roof's light),
	// where it showed the half texel's, in steps two trace texels wide (the morning sun's glint in glass, with its stepped edge).
	{
		glSkyScene(cells, n, 2);
		publish(g, cells, gp);
		mc_gipixel_glass_scale(s, 2);
		p.projection = proj;
		glSetCamera(&p, proj, simd_mul(wrPitch(-12), glYaw(10)));
		float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
		wrUpload(enc, depth, opaque);
		wrUpload(enc, s->rasterDepth, opaque);
		double sun[3] = {0, .5, .866};
		glSkyGlobals(enc->ctx->device, dir, &p, simd_mul(proj, p.view), sun, w, h);
		p.control.z += 2;
		glFrame(s, g, enc, scene, depth, &p, NULL);
		float *mirror = pixels(enc, mc_gipixel_glass_reflection());
		int tw = s->w, th = s->h, edge = 0, right = 0;
		GiPixelParams packed = p;
		packed.screen.z = tw;
		packed.screen.w = th;
		int *kind = malloc(sizeof(int) * tw * th);
		for (int y = 0; y < th; y++)
			for (int x = 0; x < tw; x++) kind[y * tw + x] = glSkyRay(cells, n, &packed, opaque, x, y);
		for (int y = 1; y < th - 1; y++)
			for (int x = 1; x < tw - 1; x++) {
				int i = y * tw + x, k = kind[i];
				if (k != 1 && k != 2) continue;
				bool beside = false;
				for (int d = 0; d < 4; d++) {
					int j = i + (d == 0 ? 1 : d == 1 ? -1 : d == 2 ? tw : -tw);
					beside |= (kind[j] == 1 || kind[j] == 2) && kind[j] != k;
				}
				if (!beside) continue;
				edge++;
				// the roof's light keeps its emission's ratios (1, .5, .25); the sky, its glint and anything mixed do not
				const float *v = mirror + 4 * i;
				bool roofLike = v[0] > 0 && fabsf(v[1] / v[0] - .5f) < .03f && fabsf(v[2] / v[0] - .25f) < .03f;
				right += roofLike == (k == 1);
			}
		printf("GLASS_SKY_EDGE half grid, the roof's edge in the glass: %d of %d trace texels beside it show what their own mirrored "
		       "ray reaches\n", right, edge);
		check(edge > 40 && right >= .9 * edge, "the edge between a mirrored hit and the sky follows the trace grid at the half grid");
		free(kind);
		free(mirror);
		free(opaque);
	}
	mc_gipixel_glass_scale(s, 1);
	mc_gipixel_glass_sky(s, nil);
	glSkyGlobalsOff();
}
// (l) Glass seen in glass: two walls of blue stained glass meeting at a right angle (wall A along x, facing +z; wall B along
// z, facing +x), five blocks high on an emitting floor, under a clear glass roof, the open sky above and beyond, a low
// emitting bank behind each wall. The eye stands inside, looking into the corner a little upwards, so each wall mirrors the
// other (the mirrored rays cross the other wall's glass) and, above the bank, the sky through it. Each stained fragment is
// composed as the translucent pass composes it (gl_compose_probe: terrain_own.metal's own functions, the Glossy glass path
// its fallback), from the frame's glass textures with the author's sky. Along the edge of a traced region (the roof above
// each wall, the corner, the floor below) a fragment must stay within the range of the fully traced fragments of its own
// face around it (radius 3 pixels), per channel, to a bound of 4% of their mean plus .0005 (half-float and bilinear slack).
// Before soGlassShare a fragment there switched to the Glossy glass path below half the bilinear weight, and that strip
// showed the author's untinted sky (GI_GLASS_HALO_SWITCH=1 draws it so, to show the case failing).
static void glWritePng(const char *path, const float *rgba, int w, int h, float gain);
#define GL_HALO_TOP 15 // the walls' cells y 10-14, the roof's at y 15
static void glHaloScene(GiCell *cells, int n, bool panes) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int i = 0; i < n * n * n; i++) cells[i].sky[0] = 1;
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool floor = y <= 9, bank = y <= 12 && ((x == 3 && z >= 9) || (z == 9 && x >= 3)); // the bank: two blocks high
				if (floor || bank) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
					c->albedo[3] = 1;
					c->emission[0] = floor ? .9f : .35f;
					c->emission[1] = floor ? .6f : .3f;
					c->emission[2] = floor ? .4f : .25f;
					continue;
				}
				bool wallA = z == 14 && x >= 8 && x < 28 && y < GL_HALO_TOP, wallB = x == 8 && z >= 14 && z < 28 && y < GL_HALO_TOP;
				if (wallA || wallB) {
					c->albedo[0] = 5.41f; // blue stained glass's optical density as writeGlass derives it from the texture
					c->albedo[1] = 3.68f;
					c->albedo[2] = 0;
					c->sky[2] = panes ? 3 : 1;
					if (panes) c->sky[3] = wallA && wallB ? 2 | 8 : wallA ? 1 | 2 : 4 | 8; // the corner joins east and south
					continue;
				}
				if (y == GL_HALO_TOP && x >= 8 && x < 28 && z >= 14 && z < 28) c->sky[1] = GL_BLOCK_ID; // the clear roof
			}
}
typedef struct {
	int fragments, traced, edge, partial, glossy, hits, misses;
	double worst, mean, worstBlue, worstHit, worstMiss, through[3];
} GlHaloResult;
// The length of o + t d (t in 0..limit) inside the box lo..hi; -1 when the ray passes within .02 of one of its edges.
static double glHaloInside(const double o[3], const double d[3], double limit, const double lo[3], const double hi[3]) {
	double t0 = 0, t1 = limit;
	for (int k = 0; k < 3; k++) {
		if (fabs(d[k]) < 1e-12) {
			if (o[k] <= lo[k] || o[k] >= hi[k]) return 0;
			continue;
		}
		double a = (lo[k] - o[k]) / d[k], b = (hi[k] - o[k]) / d[k];
		t0 = fmax(t0, fmin(a, b));
		t1 = fmin(t1, fmax(a, b));
	}
	if (t1 <= t0) return 0;
	for (int e = 0; e < 2; e++) { // the entry and the exit (unless a hit ends the ray inside): on one face, off its edges
		double at = e ? t1 : t0;
		int faces = 0;
		for (int k = 0; k < 3; k++) faces += fabs(o[k] + d[k] * at - lo[k]) < .02 || fabs(o[k] + d[k] * at - hi[k]) < .02;
		if (faces > 1 && !(e && t1 >= limit)) return -1;
	}
	return t1 - t0;
}
static GlHaloResult glHaloRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p,
                              GiCell *cells, GiParams *gp, NSString *dir, bool panes, int scale, uint32_t mode, const char *png) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	GlHaloResult r = {0};
	glHaloScene(cells, n, panes);
	publish(g, cells, gp);
	simd_float4x4 proj = p->projection;
	glSetCamera(p, proj, simd_mul(wrPitch(-8), glYaw(-38)));
	float *opaque = wrDepth(cells, n, p, simd_mul(proj, p->view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	double sun[3] = {.3, .9, -.3};
	glSkyGlobals(enc->ctx->device, dir, p, simd_mul(proj, p->view), sun, w, h);
	mc_gipixel_glass_scale(s, scale);
	mc_gipixel_glass_reflections(s, 1);
	mc_gipixel_glass_sky(s, glSkyPipeline);
	p->control.z += 3;
	glFrame(s, g, enc, scene, depth, p, NULL);
	// Blocks: each trace texel's mirrored ray, walked on the CPU, against the texel. Where it crosses the other wall, what
	// it reaches (the bank or the floor it hits, or the author's sky it leaves to) must arrive times that wall's
	// transmission, exp2(-density x length), the same on both sides of the edge between hits and sky.
	if (!panes) {
		int tw = s->w, th = s->h;
		float *mirror = pixels(enc, mc_gipixel_glass_reflection());
		uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
		float *expected = glSkyExpected(enc, p, mirror, info, tw, th);
		const double density[3] = {5.41, 3.68, 0};
		for (int ty = 0; ty < th; ty++)
			for (int tx = 0; tx < tw; tx++) {
				int i = ty * tw + tx, code = info[i];
				if (code != (6 | 8) && code != (2 | 8)) continue;
				bool onA = code == (6 | 8);
				int axis = onA ? 2 : 0;
				double o[3], d[3];
				glRay(p, (tx + .5f) * p->screen.x / tw, (ty + .5f) * p->screen.y / th, o, d);
				double t = ((onA ? 14 : 8) + 1 - o[axis]) / d[axis], sp[3], md[3];
				for (int k = 0; k < 3; k++) {
					sp[k] = o[k] + d[k] * t;
					md[k] = k == axis ? -d[k] : d[k];
				}
				sp[axis] += .003;
				if (sp[1] < 10.05 || sp[1] > GL_HALO_TOP - .05 || sp[onA ? 0 : 2] < 9.05) continue;
				int cell[3];
				double normal[3], near;
				double hit = wrWalk(cells, n, sp, md, 1e9, cell, normal, &near);
				if (hit >= 0 && near < .02) continue;
				const double loB[3] = {8, 10, 14}, hiB[3] = {9, GL_HALO_TOP, 28}, loA[3] = {8, 10, 14}, hiA[3] = {28, GL_HALO_TOP, 15};
				double inside = glHaloInside(sp, md, hit >= 0 ? hit : 1e9, onA ? loB : loA, onA ? hiB : hiA);
				if (inside < .1) continue; // (not through the other wall, or too close to one of its edges)
				const float *got = mirror + 4 * i, *e = expected + 4 * i;
				const GiCell *c = hit >= 0 ? cells + giIndex(cell[0], cell[1], cell[2], n) : NULL;
				double worst = 0;
				for (int k = 0; k < 3; k++) {
					double transmission = exp2(-density[k] * inside), measured, slack;
					if (c) {
						measured = got[k] / c->emission[k];
						slack = 2e-3 / c->emission[k];
					} else {
						if (e[k] < 1e-2) continue;
						measured = got[k] * e[3] / e[k];
						slack = 2e-3 / e[k];
						r.through[k] += measured;
					}
					worst = fmax(worst, fabs(measured - transmission) / (.03 * transmission + slack));
				}
				if (c) {
					r.hits++;
					r.worstHit = fmax(r.worstHit, worst);
				} else {
					r.misses++;
					r.worstMiss = fmax(r.worstMiss, worst);
				}
			}
		for (int k = 0; k < 3; k++) r.through[k] /= r.misses ? r.misses : 1;
		free(mirror);
		free(info);
		free(expected);
	}
	// each raster pixel's stained face (the pane bar's face, 9/16 into its cell, or the block's): wall A's +z or wall B's +x
	double inset = panes ? 9.0 / 16 : 1;
	id<MTLDevice> device = enc->ctx->device;
	id<MTLBuffer> in = [device newBufferWithLength:(NSUInteger)w * h * 48 options:MTLResourceStorageModeShared];
	id<MTLBuffer> out = [device newBufferWithLength:(NSUInteger)w * h * 16 options:MTLResourceStorageModeShared];
	float *v = in.contents;
	int *face = calloc((size_t)w * h, sizeof(int));
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = y * w + x;
			double o[3], d[3];
			glRay(p, x + .5f, y + .5f, o, d);
			float *e = v + 12 * i;
			memset(e, 0, 48);
			double best = INFINITY, opaqueAt = glOpaqueDistance(p, opaque, x + .5f, y + .5f, d);
			for (int k = 0; k < 2; k++) { // k 0: wall A (plane z), 1: wall B (plane x)
				int axis = k ? 0 : 2, along = k ? 2 : 0;
				double plane = (k ? 8 : 14) + inset;
				if (d[axis] >= 0) continue;
				double t = (plane - o[axis]) / d[axis], q = o[along] + d[along] * t, qy = o[1] + d[1] * t;
				if (t <= 0 || t >= best || t >= opaqueAt || q < 8 + inset || q >= 28 || qy < 10 || qy >= GL_HALO_TOP) continue;
				best = t;
				face[i] = k + 1;
			}
			if (!face[i]) continue;
			for (int k = 0; k < 3; k++) e[k] = (float)d[k];
			e[3] = (float)best;
			e[face[i] == 1 ? 6 : 4] = 1;
			e[8] = .02f; // the lit glass: dark blue, as blue stained glass by day
			e[9] = .03f;
			e[10] = .12f;
			e[11] = .6f;
			r.fragments++;
		}
	float wp[36] = {0};
	wp[14] = 1; // tune.z: the reflection strength at its default
	uint32_t size[2] = {(uint32_t)w, (uint32_t)h};
	id<MTLComputeCommandEncoder> c = [mc_frame_cmd(enc) computeCommandEncoder];
	[c setComputePipelineState:glComposeProbe];
	[c setBuffer:in offset:0 atIndex:0];
	[c setBuffer:out offset:0 atIndex:1];
	[c setBytes:wp length:sizeof wp atIndex:2];
	[c setBytes:size length:sizeof size atIndex:3];
	[c setBytes:&mode length:sizeof mode atIndex:4];
	[c setBuffer:testShadeFrame offset:0 atIndex:16];
	[c setBuffer:testShadeLook offset:0 atIndex:17];
	[c setBuffer:testShadeResources offset:0 atIndex:19];
	[c useResource:testShadeDummy usage:MTLResourceUsageRead];
	[c setTexture:testShadeLut atIndex:17];
	[c setSamplerState:testShadeLinear atIndex:13];
	[c setTexture:glSkyHz atIndex:1];
	[c setTexture:glSkyHz atIndex:2];
	[c setTexture:scene atIndex:3];
	[c setTexture:mc_gipixel_glass_reflection() atIndex:4];
	[c setTexture:mc_gipixel_glass_info() atIndex:5];
	[c dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
	finish(enc);
	const float *front = out.contents;
	// the fully traced fragments (weight 1) and the edge (above 0 and below 1, or 0 with a fully traced one beside it)
	for (int i = 0; i < w * h; i++) {
		if (!face[i]) continue;
		float weight = front[4 * i + 3];
		if (weight >= .9999f) r.traced++;
		else if (weight > 0) r.partial++;
		if (weight < .25f) r.glossy++;
	}
	double sum = 0;
	int counted = 0;
	for (int y = 3; y < h - 3; y++)
		for (int x = 3; x < w - 3; x++) {
			int i = y * w + x;
			if (!face[i] || front[4 * i + 3] >= .9999f) continue;
			double lo[3] = {INFINITY, INFINITY, INFINITY}, hi[3] = {-INFINITY, -INFINITY, -INFINITY}, mean[3] = {0};
			int m = 0;
			for (int dy = -3; dy <= 3; dy++)
				for (int dx = -3; dx <= 3; dx++) {
					int j = i + dy * w + dx;
					if (face[j] != face[i] || front[4 * j + 3] < .9999f) continue;
					for (int k = 0; k < 3; k++) {
						lo[k] = fmin(lo[k], front[4 * j + k]);
						hi[k] = fmax(hi[k], front[4 * j + k]);
						mean[k] += front[4 * j + k];
					}
					m++;
				}
			if (m < 4) continue;
			r.edge++;
			for (int k = 0; k < 3; k++) {
				mean[k] /= m;
				double got = front[4 * i + k], outside = fmax(0, fmax(got - hi[k], lo[k] - got));
				double step = outside / (.04 * mean[k] + .0005);
				r.worst = fmax(r.worst, step);
				if (k == 2) r.worstBlue = fmax(r.worstBlue, outside / (mean[k] + 1e-4));
				sum += step;
				counted++;
			}
		}
	r.mean = counted ? sum / counted : 0;
	if (png) {
		float *rgba = calloc((size_t)w * h * 4, sizeof(float));
		for (int i = 0; i < w * h; i++)
			for (int k = 0; k < 3; k++) rgba[4 * i + k] = face[i] ? front[4 * i + k] : 0;
		glWritePng(png, rgba, w, h, 8);
		free(rgba);
	}
	[in release];
	[out release];
	free(face);
	free(opaque);
	mc_gipixel_glass_sky(s, nil);
	mc_gipixel_glass_scale(s, 1);
	return r;
}
static void glHaloCases(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                        GiCell *cells, GiParams *gp, NSString *dir) {
	uint32_t mode = getenv("GI_GLASS_HALO_SWITCH") ? 1 : 0;
	const char *pictures = getenv("GI_GLASS_HALO_PICTURES");
	for (int panes = 0; panes < 2; panes++)
		for (int scale = 1; scale <= 2; scale++) {
			char png[1024];
			if (pictures) snprintf(png, sizeof png, "%s/halo-%s-%d-%s.png", pictures, panes ? "panes" : "blocks", scale, mode ? "switch" : "share");
			GlHaloResult r = glHaloRun(s, g, enc, scene, depth, &p, cells, gp, dir, panes, scale, mode, pictures ? png : NULL);
			printf("GLASS_HALO %s, %s grid%s: %d stained fragments, %d fully traced, %d partly, %d below a quarter; %d on a region's "
			       "edge beside traced ones: worst step outside their range %.2f of the bound (4%% of their mean + .0005), mean %.3f, "
			       "worst in blue %.1f%% of their mean\n",
			       panes ? "stained panes" : "stained blocks", scale == 2 ? "half" : "full", mode ? " (switch at one half)" : "",
			       r.fragments, r.traced, r.partial, r.glossy, r.edge, r.worst, r.mean, 100 * r.worstBlue);
			check(r.fragments > (int)(scene.width * scene.height / 4) && r.traced > r.fragments / 2 && r.edge > 100,
			      "both walls fill the view and are traced, with edges to compare");
			check(r.worst <= 1, "along a traced region's edge, stained glass shows no step against the traced glass beside it");
			if (!panes) {
				printf("GLASS_HALO_THROUGH %s grid: mirrored rays through the other wall: %d hit the bank or floor (worst |light / emission - "
				       "transmission| %.2f of the bound, 3%% + half-float slack), %d leave to the sky (worst |texel x F / his sky - "
				       "transmission| %.2f of it); the sky arrives times r %.4f g %.4f b %.4f\n",
				       scale == 2 ? "half" : "full", r.hits, r.worstHit, r.misses, r.worstMiss, r.through[0], r.through[1], r.through[2]);
				check(scale == 2 || (r.hits > 100 && r.misses > 100), "the mirrored rays through the other wall reach both the bank and the sky");
				check(scale == 2 || (r.worstHit <= 1 && r.worstMiss <= 1),
				      "the hits and the sky behind the other wall take the same transmission through it");
			}
		}
	glSkyGlobalsOff();
}
static void glassReflectionTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                GiCell *cells, GiParams *gp, NSString *dir) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the glass fixture uses the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 0}; // raw: each frame stands alone
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = p.sky = (simd_float4){0};
	// No raster light to replace: the composed frame keeps the .5 base (the box is dark to the diffuse trace), so the blend
	// shows its scene (1 - F) term as well as its F reflection term.
	_Float16 none[4] = {0, 0, 0, 1};
	fill(enc, s->replaced, none, 8);
	glIds();
	mc_gipixel_reflections(s, 1);
	mc_gipixel_reflection_light(s, 0, 0);
	if (getenv("GI_GLASS_HALO_ONLY")) { // (l) alone
		glHaloCases(s, g, enc, scene, depth, p, cells, gp, dir);
		mc_gipixel_glass_reflections(s, 0);
		mc_gipixel_reflection_light(s, -1, 1);
		printf("PASS glass seen in glass\n");
		return;
	}
	glCase(s, g, enc, scene, depth, p, cells, gp, "clear blocks", GL_CLEAR_BLOCK, true);
	glCase(s, g, enc, scene, depth, p, cells, gp, "clear panes", GL_CLEAR_PANE, false);
	glCase(s, g, enc, scene, depth, p, cells, gp, "stained blocks", GL_STAINED_BLOCK, false);
	glCase(s, g, enc, scene, depth, p, cells, gp, "stained panes", GL_STAINED_PANE, false);
	glFresnelCase(s, g, enc, scene, depth, p, cells, gp, 0, 0);
	glFresnelCase(s, g, enc, scene, depth, p, cells, gp, 45, 0);
	glFresnelCase(s, g, enc, scene, depth, p, cells, gp, 70, 0);
	// mcopt.shade.ptgi.test.reflections.strength=15: at least 15% where Schlick gives less, Schlick's where it gives more
	glFresnelCase(s, g, enc, scene, depth, p, cells, gp, 0, 15);
	glFresnelCase(s, g, enc, scene, depth, p, cells, gp, 70, 15);
	mc_gipixel_glass_strength(s, 0);
	glLeast = 0;
	glFamilyCase(s, g, enc, scene, depth, p, cells, gp, GL_MIXED_BLOCKS, .995);
	glFamilyCase(s, g, enc, scene, depth, p, cells, gp, GL_MIXED_PANES, .995);
	glSeamCase(s, g, enc, scene, depth, p, cells, gp);
	for (int history = 0; history <= 8; history += 8) {
		glJitterCase(s, g, enc, scene, depth, p, cells, gp, 1, history);
		glJitterCase(s, g, enc, scene, depth, p, cells, gp, 2, history);
	}
	glSkyCases(s, g, enc, scene, depth, p, cells, gp, dir);
	glTintCase(s, g, enc, scene, depth, p, cells, gp);
	glHaloCases(s, g, enc, scene, depth, p, cells, gp, dir);
	glHalfGridCases(s, g, enc, scene, depth, p, cells, gp);
	glSkipCase(s, g, enc, scene, depth, p, cells, gp);
	// (f) Off: the sub-switch off and the master switch off keep nothing and compose the same frame.
	glScene(cells, n, GL_CLEAR_BLOCK, true);
	publish(g, cells, gp);
	glSetCamera(&p, proj, glYaw(20));
	float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	p.control.z = 1000;
	mc_gipixel_glass_reflections(s, 1);
	uint64_t on = glFrame(s, g, enc, scene, depth, &p, NULL);
	mc_gipixel_glass_reflections(s, 0);
	uint64_t subOff = glFrame(s, g, enc, scene, depth, &p, NULL);
	check(mc_gipixel_glass_reflection() == nil && s->glassReflection == nil && s->glassInfo == nil, "glass off exports and keeps nothing");
	mc_gipixel_glass_reflections(s, 1);
	mc_gipixel_reflections(s, 0);
	uint64_t off = glFrame(s, g, enc, scene, depth, &p, NULL);
	check(mc_gipixel_glass_reflection() == nil && s->glassReflection == nil, "the master switch off keeps no glass mirror");
	printf("GLASS_REFLECT switch off: frame %016llx with the glass switch off, %016llx with the master off, %016llx on\n", subOff, off, on);
	check(subOff == off, "the glass switch off composes the master-off frame");
	check(on != off, "the glass mirror changes the frame while on");
	mc_gipixel_glass_reflections(s, 0);
	mc_gipixel_reflection_light(s, -1, 1);
	printf("PASS traced glass mirror: clear blocks with a frame band, clear panes, stained blocks and panes, Fresnel at three "
	       "angles, the author's sky where the mirror misses, switch off\n");
}
// GI_GLASS_PICTURES=<dir>: PNGs to judge by eye, each with the glass switch off and on, through the whole GI pipeline
// (raster guides drawn by wrRaster, P4's light at the hit). "night": inside a lamp-lit room at night, looking out through
// a clear glass window, lamps behind the eye (GI_GLASS_SCALE=2: the half grid); "day": outside in the sun, looking at a house's window with coloured
// pillars behind the eye; "pane": the day view with a clear pane window. Tone mapped x / (1 + x), gamma 2.2.
static void glWritePng(const char *path, const float *rgba, int w, int h, float gain) {
	uint8_t *bytes = calloc((size_t)w * h * 4, 1);
	for (int i = 0; i < w * h; i++) {
		int row = h - 1 - i / w, o = 4 * (row * w + i % w); // the fixture's rows run bottom to top
		for (int k = 0; k < 3; k++) {
			float v = fmaxf(rgba[4 * i + k], 0) * gain;
			bytes[o + k] = (uint8_t)lrintf(255 * powf(v / (1 + v), 1 / 2.2f));
		}
		bytes[o + 3] = 255;
	}
	CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
	CGContextRef context = CGBitmapContextCreate(bytes, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
	CGImageRef image = CGBitmapContextCreateImage(context);
	CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, strlen(path), false);
	CGImageDestinationRef out = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
	CGImageDestinationAddImage(out, image, NULL);
	check(CGImageDestinationFinalize(out), "write a PNG");
	CFRelease(out);
	CFRelease(url);
	CGImageRelease(image);
	CGContextRelease(context);
	CGColorSpaceRelease(space);
	free(bytes);
}
static void glPictureCell(GiCell *cells, int n, int x, int y, int z, float r, float g, float b, float e) {
	GiCell *c = cells + giIndex(x, y, z, n);
	memset(c, 0, sizeof(*c));
	c->sky[0] = 1;
	c->albedo[0] = r;
	c->albedo[1] = g;
	c->albedo[2] = b;
	c->albedo[3] = 1;
	if (e > 0) {
		c->emission[0] = 2.4f * e;
		c->emission[1] = 1.9f * e;
		c->emission[2] = 1.2f * e;
		c->emission[3] = 1;
	}
}
// A house with its window wall at z = 14 (window x 11-21, y 7-12): night = the room on the eye's side (z 15-28) with lamps
// on its back wall behind the eye; day = the room beyond the window, the eye outside on grass with coloured pillars behind.
static void glPictureScene(GiCell *cells, int n, bool night, int glass) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int i = 0; i < n * n * n; i++) cells[i].sky[0] = 1;
	for (int z = 0; z < n; z++)
		for (int x = 0; x < n; x++)
			for (int y = 0; y <= 5; y++) glPictureCell(cells, n, x, y, z, y == 5 ? .2f : .35f, y == 5 ? .45f : .3f, y == 5 ? .12f : .25f, 0);
	int z0 = night ? 14 : 4, z1 = night ? 28 : 14; // the room's walls
	for (int z = z0; z <= z1; z++)
		for (int y = 6; y <= 16; y++)
			for (int x = 4; x <= 27; x++) {
				bool wall = x == 4 || x == 27 || z == z0 || z == z1 || y == 16;
				if (!wall) continue;
				bool window = z == 14 && x >= 11 && x <= 21 && y >= 7 && y <= 12;
				if (window) {
					GiCell *c = cells + giIndex(x, y, z, n);
					if (glass == GL_CLEAR_PANE) c->sky[1] = GL_PANE_FIRST + GL_PANE_STATE;
					else c->sky[1] = GL_BLOCK_ID;
					continue;
				}
				glPictureCell(cells, n, x, y, z, .55f, .4f, .25f, 0); // planks
			}
	if (night) {
		for (int x = 8; x <= 24; x += 8) glPictureCell(cells, n, x, 11, 27, .8f, .7f, .5f, 1); // lamps on the back wall
		for (int x = 6; x <= 25; x++) glPictureCell(cells, n, x, 6, 26, .6f, .1f, .1f, 0); // a red bench under them
		for (int x = 0; x < n; x++) // a dark hill outside
			for (int y = 6; y <= 7 + (x % 5 == 0); y++) glPictureCell(cells, n, x, y, 2, .2f, .3f, .15f, 0);
	} else {
		const float colours[4][3] = {{.8f, .15f, .1f}, {.9f, .8f, .1f}, {.1f, .3f, .9f}, {.9f, .9f, .9f}};
		for (int k = 0; k < 4; k++)
			for (int y = 6; y <= 6 + 3 + k; y++) glPictureCell(cells, n, 8 + 5 * k, y, 28, colours[k][0], colours[k][1], colours[k][2], 0);
		for (int y = 6; y <= 9; y++) glPictureCell(cells, n, 16, y, 9, .5f, .5f, .5f, 0); // a post inside the room
	}
}
static void glassPictures(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                          GiParams *gp, const char *dir) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.control = (simd_uint4){1, 2, 0, 1};
	p.settings = (simd_float4){1, 0, 1, 2};
	glIds();
	mc_gipixel_glass_scale(s, getenv("GI_GLASS_SCALE") ? atoi(getenv("GI_GLASS_SCALE")) : 1); // (2: the half grid)
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	const char *names[3] = {"night", "day", "pane"};
	for (int view = 0; view < 3; view++) {
		bool night = view == 0;
		glPictureScene(cells, n, night, view == 2 ? GL_CLEAR_PANE : GL_CLEAR_BLOCK);
		publish(g, cells, gp);
		p.lightDir = (simd_float4){.3f, .7f, .65f, 0};
		p.lightDir.xyz = simd_normalize(p.lightDir.xyz);
		p.sun = night ? (simd_float4){0} : (simd_float4){3, 2.8f, 2.5f, 0};
		p.sky = night ? (simd_float4){.004f, .005f, .01f, 0} : (simd_float4){.25f, .35f, .55f, 0};
		glSetCamera(&p, proj, simd_mul(wrPitch(night ? 4 : 6), glYaw(night ? 0 : 12)));
		float *rgba[2];
		for (int on = 0; on < 2; on++) {
			mc_gipixel_reflections(s, on);
			mc_gipixel_glass_reflections(s, on);
			// the same history both ways: 24 frames from a reset, raster guides rewritten for each
			for (int f = 0; f < 24; f++) {
				free(wrRaster(enc, s, scene, depth, cells, n, &p, simd_mul(proj, p.view), false, 1, false, ids));
				p.control.z = 3000 + f;
				p.control.w = f == 0;
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve a picture");
				finish(enc);
			}
			rgba[on] = pixels(enc, scene);
		}
		double mean[2] = {0};
		for (int on = 0; on < 2; on++)
			for (int i = 0; i < w * h; i++) mean[on] += rgba[on][4 * i] + rgba[on][4 * i + 1] + rgba[on][4 * i + 2];
		float gain = (float)(1.5 * w * h * 3 / fmax(mean[0], 1e-6)); // the off frame's mean at about .4 after tone mapping
		char path[1024];
		float *difference = calloc((size_t)w * h * 4, sizeof(float));
		for (int i = 0; i < w * h; i++)
			for (int k = 0; k < 3; k++) difference[4 * i + k] = fabsf(rgba[1][4 * i + k] - rgba[0][4 * i + k]) * 8;
		for (int on = 0; on < 3; on++) {
			snprintf(path, sizeof path, "%s/glass-%s-%s.png", dir, names[view], on == 2 ? "difference-x8" : on ? "on" : "off");
			glWritePng(path, on == 2 ? difference : rgba[on], w, h, gain);
			printf("GLASS_PICTURE %s\n", path);
		}
		printf("GLASS_PICTURE %s: mean rgb off %.4f, on %.4f (gain %.2f)\n", names[view], mean[0] / (w * h * 3), mean[1] / (w * h * 3), gain);
		free(difference);
		free(rgba[0]);
		free(rgba[1]);
	}
	mc_gipixel_reflections(s, 0);
	mc_gipixel_glass_reflections(s, 0);
	free(ids);
}
// GI_GLASS_REFLECT_COST: GPU time of the glass mirror's stage and of its blend, and of the GI resolve, switches off against on
// (master and glass) in ABBA blocks, each frame read alone from the in-game timing readout. The scene is the clear glass
// wall under sun and sky, lit as in the game; GI_GLASS_REFLECT_SCENE=none takes the same box without glass (the march
// alone), =pane the pane wall, =open the wall in front of open sky (case (k)); GI_GLASS_SKY=1 adds the author's sky.
// Prints medians and quartiles and the count of trace texels that found glass. Take the GPU timing lock first.
static void glassReflectionCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                GiCell *cells, GiParams *gp, NSString *dir) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings.y = 0;
	p.control = (simd_uint4){1, 2, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	const char *which = getenv("GI_GLASS_REFLECT_SCENE") ? getenv("GI_GLASS_REFLECT_SCENE") : "block";
	int glass = !strcmp(which, "none") ? GL_NO_GLASS : !strcmp(which, "pane") ? GL_CLEAR_PANE : GL_CLEAR_BLOCK;
	bool open = !strcmp(which, "open"); // (the glass wall in front of open sky, case (k)'s view: every mirrored ray misses)
	glIds();
	if (open) glSkyScene(cells, n, 0);
	else glScene(cells, n, glass, true);
	publish(g, cells, gp);
	glSetCamera(&p, proj, open ? simd_mul(wrPitch(-12), glYaw(10)) : glYaw(20));
	// GI_GLASS_SKY=1: with the author's sky (reflections.glassSky) and a sunny frame's shade globals
	if (getenv("GI_GLASS_SKY")) {
		double sun[3] = {0, .5, .866};
		glSkyGlobals(enc->ctx->device, dir, &p, simd_mul(proj, p.view), sun, w, h);
		mc_gipixel_glass_sky(s, glSkyPipeline);
	}
	float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	free(opaque);
	_Float16 base[4] = {.5, .5, .5, 1};
	fill(enc, scene, base, 8);
	finish(enc);
	mc_gipixel_glass_reflections(s, 1);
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
	int found = 0; // (no texture at all: the scene has no glass and the pass is skipped)
	if (mc_gipixel_glass_info()) {
		uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
		for (int i = 0; i < s->w * s->h; i++) found += info[i] != 0;
		free(info);
	}
	const int blocks = 8, frames = 24;
	float *kernel = calloc(blocks * frames, sizeof(float)), *blend = calloc(blocks * frames, sizeof(float)), *total[2], *trace[2];
	for (int k = 0; k < 2; k++) {
		total[k] = calloc(blocks * frames, sizeof(float));
		trace[k] = calloc(blocks * frames, sizeof(float));
	}
	int count[2] = {0}, onCount = 0;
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
			if (i < 4) continue;
			total[on][count[on]] = v[GI_TIMING_TOTAL];
			trace[on][count[on]++] = v[GI_TIMING_TRACE];
			if (on) {
				kernel[onCount] = v[GI_TIMING_GLASS];
				blend[onCount++] = v[GI_TIMING_GLASS_BLEND];
			} else
				check(v[GI_TIMING_GLASS] == 0 && v[GI_TIMING_GLASS_BLEND] == 0, "no glass stages while the switch is off");
		}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_reflections(s, 0);
	mc_gipixel_glass_reflections(s, 0);
	mc_gipixel_glass_sky(s, nil);
	float k[3], bl[3], t0[3], t1[3], g0[3], g1[3];
	wrQuartiles(kernel, onCount, k);
	wrQuartiles(blend, onCount, bl);
	wrQuartiles(trace[0], count[0], t0);
	wrQuartiles(trace[1], count[1], t1);
	wrQuartiles(total[0], count[0], g0);
	wrQuartiles(total[1], count[1], g1);
	printf("GLASS_REFLECT_COST author's sky %s\n", getenv("GI_GLASS_SKY") ? "on" : "off");
	printf("GLASS_REFLECT_COST scene %s, world %dx%d, grid %dx%d (%d texels), %d found glass (%.1f%%), %d frames per state in ABBA blocks\n",
	       which, w, h, s->w, s->h, s->w * s->h, found, 100.0 * found / (s->w * s->h), count[1]);
	printf("GLASS_REFLECT_COST glass mirror stage median %.3f ms (quartiles %.3f-%.3f), blend %.3f ms (%.3f-%.3f)\n", k[1], k[0], k[2],
	       bl[1], bl[0], bl[2]);
	printf("GLASS_REFLECT_COST trace stage off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms\n", t0[1], t0[0], t0[2], t1[1], t1[0], t1[2]);
	printf("GLASS_REFLECT_COST GI total off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms\n", g0[1], g0[0], g0[2], g1[1], g1[0], g1[2]);
	free(kernel);
	free(blend);
	for (int i = 0; i < 2; i++) {
		free(total[i]);
		free(trace[i]);
	}
}
// GI_GLASS_SCALE_COST: the glass mirror at the full trace grid (glassScale 1) against the half grid (2), both on, in ABBA
// blocks, lit as in the game: the glass stage (mirror, corner cache, upsample) and the blend, and the GI total, medians and
// quartiles. GI_GLASS_REFLECT_SCENE=block (default) the box with a wall of glass filling the view, =window the lamp-lit
// room looking out through one window of glass blocks. Run alone on the GPU.
static void glassScaleCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 1, 2};
	p.control = (simd_uint4){1, 2, 0, 1};
	const char *which = getenv("GI_GLASS_REFLECT_SCENE") ? getenv("GI_GLASS_REFLECT_SCENE") : "block";
	bool window = !strcmp(which, "window");
	glIds();
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	if (window) {
		glPictureScene(cells, n, true, GL_CLEAR_BLOCK);
		p.lightDir = (simd_float4){0, .6f, .8f, 0};
		p.sun = (simd_float4){0};
		p.sky = (simd_float4){.004f, .005f, .01f, 0};
		glSetCamera(&p, proj, simd_mul(wrPitch(4), glYaw(0)));
	} else {
		glScene(cells, n, GL_CLEAR_BLOCK, 2);
		p.lightDir = (simd_float4){0, .6f, .8f, 0};
		p.sun = (simd_float4){3, 2.7f, 2.4f, 0};
		p.sky = (simd_float4){.2f, .28f, .4f, 0};
		glSetCamera(&p, proj, glYaw(20));
	}
	publish(g, cells, gp);
	free(wrRaster(enc, s, scene, depth, cells, n, &p, simd_mul(proj, p.view), false, 1, false, ids));
	free(ids);
	mc_gipixel_reflections(s, 1);
	mc_gipixel_glass_reflections(s, 1);
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gi_timing_enable(1);
	for (int scale = 1; scale <= 2; scale++) {
		mc_gipixel_glass_scale(s, scale);
		for (int i = 0; i < 8; i++) {
			p.control.z++;
			p.control.w = i == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "warm-up resolve");
			finish(enc);
		}
	}
	usleep(30000);
	int found = 0;
	if (mc_gipixel_glass_info()) {
		uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
		for (int i = 0; i < s->w * s->h; i++) found += info[i] != 0;
		free(info);
	}
	const int blocks = 8, frames = 24;
	float *stage[2], *blend[2], *total[2];
	int count[2] = {0};
	for (int k = 0; k < 2; k++) {
		stage[k] = calloc(blocks * frames, sizeof(float));
		blend[k] = calloc(blocks * frames, sizeof(float));
		total[k] = calloc(blocks * frames, sizeof(float));
	}
	for (int b = 0; b < blocks; b++) {
		int half = b % 4 == 1 || b % 4 == 2; // A B B A
		mc_gipixel_glass_scale(s, half ? 2 : 1);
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
			stage[half][count[half]] = v[GI_TIMING_GLASS];
			blend[half][count[half]] = v[GI_TIMING_GLASS_BLEND];
			total[half][count[half]++] = v[GI_TIMING_TOTAL];
		}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_glass_scale(s, 1);
	mc_gipixel_reflections(s, 0);
	mc_gipixel_glass_reflections(s, 0);
	printf("GLASS_SCALE_COST scene %s, world %dx%d, grid %dx%d, %d texels found glass (%.1f%%), %d frames per state in ABBA blocks\n",
	       which, w, h, s->w, s->h, found, 100.0 * found / (s->w * s->h), count[0]);
	for (int k = 0; k < 2; k++) {
		float a[3], b2[3], c[3];
		wrQuartiles(stage[k], count[k], a);
		wrQuartiles(blend[k], count[k], b2);
		wrQuartiles(total[k], count[k], c);
		printf("GLASS_SCALE_COST scale %d: glass stage %.3f ms (%.3f-%.3f), blend %.3f (%.3f-%.3f), GI total %.3f (%.3f-%.3f)\n", k + 1,
		       a[1], a[0], a[2], b2[1], b2[0], b2[2], c[1], c[0], c[2]);
		free(stage[k]);
		free(blend[k]);
		free(total[k]);
	}
}
// GI_GLASS_LIST_ONLY: the corner cache's list of texels waiting for their light holds every texel of a glass wall that
// fills a trace grid larger than its old fixed length (131,072). The lamp-lit box of case (g) at the full grid, its walls
// lit only through the corner cache (no emission, sun or sky), so a texel left off the list shows black: every clear glass
// texel whose mirrored ray hits a wall must have light. Run at a trace grid of more than 131,072 texels (480x300).
static void glassListCase(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                          GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the glass list fixture uses the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 2}; // raw; the lamps light the walls
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = p.sky = (simd_float4){0};
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) params.sun[k] = params.sky[k] = 0;
	glIds();
	glScene(cells, n, GL_CLEAR_BLOCK, 2);
	publish(g, cells, &params);
	glSetCamera(&p, proj, glYaw(20));
	float *opaque = wrDepth(cells, n, &p, simd_mul(proj, p.view), w, h);
	wrUpload(enc, depth, opaque);
	wrUpload(enc, s->rasterDepth, opaque);
	mc_gipixel_reflections(s, 1);
	mc_gipixel_glass_reflections(s, 1);
	mc_gipixel_glass_scale(s, 1);
	mc_gipixel_reflection_light(s, 8, 0);
	int tw = s->w, th = s->h, glass = 0, dark = 0;
	for (int frame = 0; frame < 2; frame++) {
		p.control.z = 9000 + frame;
		glFrame(s, g, enc, scene, depth, &p, NULL);
		float *mirror = pixels(enc, mc_gipixel_glass_reflection());
		uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
		GiPixelParams packed = p;
		packed.screen.z = tw;
		packed.screen.w = th;
		for (int y = 0; y < th; y++)
			for (int x = 0; x < tw; x++) {
				int i = y * tw + x;
				if (!info[i] || glReference(cells, n, &packed, opaque, x, y, GL_CLEAR_BLOCK).kind != 1) continue;
				glass++;
				dark += .2126 * mirror[4 * i] + .7152 * mirror[4 * i + 1] + .0722 * mirror[4 * i + 2] <= 0;
			}
		free(mirror);
		free(info);
	}
	printf("GLASS_LIST trace grid %dx%d (%d texels): %d clear glass texels over two frames hit a lamp-lit wall, %d of them without light\n",
	       tw, th, tw * th, glass, dark);
	check(glass > 2 * 131072, "the glass wall fills more texels than the corner cache's old list length");
	check(dark == 0, "no glass mirror texel loses its corner light when the grid outgrows the old list");
	free(opaque);
	mc_gipixel_reflection_light(s, -1, 1);
	mc_gipixel_glass_reflections(s, 0);
	mc_gipixel_reflections(s, 0);
	printf("PASS glass mirror texels all listed for their corner light\n");
}
// GI_GLASS_MOTION_ONLY: the glass mirror while the camera moves (waterreflect.h's meter, MmHit and mmFrame). The box of
// case (g), lit only by three lamps under its ceiling, with a block checker of albedo .65 and .18 on its walls and a glowing
// patch on the wall behind the eye; the glass wall six blocks ahead, the eye turned 15 degrees, the raster drawn for every
// frame (guides and depth through TAA's jittered projection) and the compute filter, as at the game's Quality level (its
// trace grid at the run's divisor, the glass at glassScale 2 and then 1). Each case runs 16 frames still, then 64 measured
// ones: held, then strafing and turning at walking and running speed at 60 and 120 frames a second (mmMotion). Sequences:
// the converged reference (256 paths a corner and no on-screen reads, so every hit is lit the same deterministic way), the
// mirror as the game lights it without the history and with it (mc_gipixel_mirror_history), and without the history with
// on-screen reads off (what the corner cache alone changes). GI_GLASS_MOTION_ASSERT=1 asserts the history's numbers.
// The walls carry a 16x16 texture as block textures do (mc_gi_details: one record per face axis), its texels from a fixed
// hash between sRGB 60 and 230, so a mirror sampling it point by point at a distance aliases as it would in the game.
static void glMotionScene(GiState *g, GiCell *cells, int n) {
	glScene(cells, n, GL_CLEAR_BLOCK, 2);
	uint32_t texels[256];
	double mean = 0;
	for (int i = 0; i < 256; i++) {
		uint32_t hash = (uint32_t)i * 2654435761u;
		hash ^= hash >> 15;
		hash *= 2246822519u;
		hash ^= hash >> 13;
		int v = 60 + (int)(hash % 171);
		texels[i] = 0xff000000u | (uint32_t)v << 16 | (uint32_t)v << 8 | (uint32_t)v;
		double srgb = v / 255.0;
		mean += srgb > .04045 ? pow((srgb + .055) / 1.055, 2.4) : srgb / 12.92;
	}
	mean /= 256;
	GiDetail details[3] = {{.u = {0, 0, 1, 0}, .v = {0, 1, 0, 0}, .mean = {mean, mean, mean, 0}, .texture = {0, 16, 16, 0}},
	                       {.u = {1, 0, 0, 0}, .v = {0, 0, 1, 0}, .mean = {mean, mean, mean, 0}, .texture = {0, 16, 16, 0}},
	                       {.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .mean = {mean, mean, mean, 0}, .texture = {0, 16, 16, 0}}};
	check(mc_gi_details(g, details, 3, texels, 256), "install the walls' texture");
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				if (c->albedo[3] != 1 || c->emission[3] != 0) continue;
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
	for (int y = 10; y < 13; y++)
		for (int x = 13; x < 16; x++) {
			GiCell *c = cells + giIndex(x, y, n - 1, n);
			c->albedo[0] = c->albedo[1] = c->albedo[2] = .8f;
			c->emission[0] = 2.4f;
			c->emission[1] = 1.2f;
			c->emission[2] = .6f;
			c->emission[3] = 1;
		}
}
// The meter's CPU hit of trace texel (tx, ty) through clear glass blocks (face z = 15), on p's unjittered rays.
static MmHit glMotionHit(const GiCell *cells, int n, const GiPixelParams *p, const float *depth, int tx, int ty) {
	MmHit r = {0};
	float px = (tx + .5f) * p->screen.x / p->screen.z, py = (ty + .5f) * p->screen.y / p->screen.w;
	double o[3], d[3];
	glRay(p, px, py, o, d);
	if (d[2] >= 0) return r;
	double plane = glFacePlane(GL_CLEAR_BLOCK), t = (plane - o[2]) / d[2];
	double at[3] = {o[0] + d[0] * t, o[1] + d[1] * t, plane};
	double edge = fmin(fmin(at[0] - 4, 28 - at[0]), fmin(at[1] - 6, 20 - at[1]));
	if (fabs(edge) < .02) {
		r.kind = -1;
		return r;
	}
	if (edge < 0) return r;
	double limit = glOpaqueDistance(p, depth, px, py, d), margin = .02 + .001 * t;
	if (fabs(t - (limit - margin)) < .01) {
		r.kind = -1;
		return r;
	}
	if (t >= limit - margin) return r;
	double m[3] = {at[0], at[1], at[2] + .003}, md[3] = {d[0], d[1], -d[2]};
	int cell[3];
	double normal[3], near;
	double hit = wrWalk(cells, n, m, md, 1e9, cell, normal, &near);
	if (hit < 0) return r;
	if (near < .02) {
		r.kind = -1;
		return r;
	}
	r.kind = 1;
	int axis = normal[0] != 0 ? 0 : normal[1] != 0 ? 1 : 2;
	r.face = 2 * axis + (normal[axis] > 0);
	r.path = t + hit;
	for (int dz = -1; dz <= 1; dz++)
		for (int dy = -1; dy <= 1; dy++)
			for (int dx = -1; dx <= 1; dx++) {
				int x = cell[0] + dx, y = cell[1] + dy, z = cell[2] + dz;
				if (x < 0 || y < 0 || z < 0 || x >= n || y >= n || z >= n) continue;
				const GiCell *c = cells + giIndex(x, y, z, n);
				if (c->emission[0] + c->emission[1] + c->emission[2] > 0) r.near = MAX(r.near, dx || dy || dz ? 1 : 2);
			}
	for (int k = 0; k < 3; k++) {
		r.hit[k] = m[k] + md[k] * hit;
		r.seen[k] = o[k] + d[k] * r.path;
	}
	return r;
}
enum { GL_MOTION_REFERENCE, GL_MOTION_BASE, GL_MOTION_HISTORY, GL_MOTION_OFFSCREEN, GL_MOTION_OFFSCREEN_HISTORY, GL_MOTION_VARIANTS };
static const char *const glMotionVariants[] = {"reference", "no history", "history", "no history, corner cache only",
                                               "history, corner cache only"};
// The reference's rays per texel, a 4x4 stratified pattern (mc_gipixel_glass_sample).
enum { GL_MOTION_SAMPLES = 16 };
// One sequence of a case: 16 still frames, then 64 measured. The reference sequence (no still frames: nothing in it keeps
// state) traces the full grid GL_MOTION_SAMPLES times a frame with the rays moved within their texels and keeps the mean
// luminance where at least half of them found clear glass; the others read it.
static bool glMotionWater; // the water twin (GI_WATER_MOTION_ONLY): waterreflect.h's pool, the water mirror's texture
static void glMotionSequence(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             const GiCell *cells, int n, simd_float4x4 proj, int which, int variant, int scale, int frames,
                             float **reference, unsigned *counter, MmStats *st) {
	bool isReference = variant == GL_MOTION_REFERENCE;
	mc_gipixel_glass_scale(s, isReference ? 1 : scale);
	int w = (int)scene.width, h = (int)scene.height, tw = s->w, th = s->h, texels = tw * th;
	const simd_float4 grid = glMotionWater ? (simd_float4){-16, -12, -24, n} : (simd_float4){-16, -12, -21, n};
	bool offscreen = variant == GL_MOTION_OFFSCREEN || variant == GL_MOTION_OFFSCREEN_HISTORY;
	mc_gipixel_reflection_light(s, isReference ? 256 : offscreen ? 8 : -1, !isReference && !offscreen);
#ifndef GI_MIRROR_MOTION_BASE
	mc_gipixel_mirror_history(s, variant == GL_MOTION_HISTORY || variant == GL_MOTION_OFFSCREEN_HISTORY ? frames : 0);
#endif
	simd_float4x4 previousJittered = matrix_identity_float4x4;
	float previousOffset = 0;
	MmCamera before = {0};
	MmHit *hits = calloc((size_t)texels, sizeof(MmHit)), *hitsBefore = calloc((size_t)texels, sizeof(MmHit));
	float *lumBefore = calloc((size_t)texels, sizeof(float)), *lum = malloc(sizeof(float) * texels);
	double *sum = malloc(sizeof(double) * texels);
	int *seen = malloc(sizeof(int) * texels);
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	*st = (MmStats){0};
	int first = isReference ? 0 : -16;
	for (int f = first; f < 64; f++) {
		float offset = 0, yaw = 0;
		if (f > 0) mmMotion(which, f, &offset, &yaw);
		simd_float4x4 view = glMotionWater ? simd_mul(wrPitch(16), glYaw(yaw)) : glYaw(15 + yaw);
		MmCamera camera = mmSetCamera(&p, proj, view, grid, offset, *counter, w, h, f == first, &previousJittered, &previousOffset);
		float *opaque = wrRaster(enc, s, scene, depth, cells, n, &p, simd_mul(p.projection, view), false, 1, false, ids);
		memset(sum, 0, sizeof(double) * texels);
		memset(seen, 0, sizeof(int) * texels);
		int samples = isReference ? GL_MOTION_SAMPLES : 1;
		for (int k = 0; k < samples; k++) {
#ifndef GI_MIRROR_MOTION_BASE
			if (isReference) mc_gipixel_glass_sample(s, ((k & 3) + .5f) / 4 - .5f, ((k >> 2) + .5f) / 4 - .5f);
#endif
			p.control.z = 7000 + 2 * (*counter)++;
			p.control.w = f == first;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the moving glass view");
			finish(enc);
			if (f < 0) break;
			if (glMotionWater) {
				float *mirror = pixels(enc, mc_gipixel_water_reflection()); // (rows 0 to th - 1: the mirror)
				for (int i = 0; i < texels; i++)
					if (mirror[4 * i + 3] < 0 && mirror[4 * i] >= 0) {
						sum[i] += mmLuminance(mirror + 4 * i);
						seen[i]++;
					}
				free(mirror);
			} else {
				float *mirror = pixels(enc, mc_gipixel_glass_reflection());
				uint8_t *info = glReadInfo(enc, mc_gipixel_glass_info());
				for (int i = 0; i < texels; i++)
					if (info[i] && !(info[i] & 8)) {
						sum[i] += mmLuminance(mirror + 4 * i);
						seen[i]++;
					}
				free(mirror);
				free(info);
			}
		}
#ifndef GI_MIRROR_MOTION_BASE
		mc_gipixel_glass_sample(s, 0, 0);
#endif
		if (f < 0) {
			free(opaque);
			before = camera;
			continue;
		}
		GiPixelParams steady = p;
		steady.invViewProj = simd_inverse(simd_mul(proj, view));
		steady.screen.z = tw;
		steady.screen.w = th;
		for (int y = 0; y < th; y++)
			for (int x = 0; x < tw; x++)
				hits[y * tw + x] = glMotionWater ? wrMotionHit(cells, n, &steady, opaque, x, y) : glMotionHit(cells, n, &steady, opaque, x, y);
		free(opaque);
		for (int i = 0; i < texels; i++) lum[i] = 2 * seen[i] >= samples ? (float)(sum[i] / seen[i]) : -1;
		if (isReference) memcpy(reference[f], lum, sizeof(float) * texels);
		double was = st->error2, wasCount = st->compared;
		mmFrame(st, hits, f ? hitsBefore : NULL, lum, lumBefore, reference[f], f && !isReference ? reference[f - 1] : NULL, before,
		        tw, th, w, h, 2 / (proj.columns[1][1] * th));
		if (getenv("GI_GLASS_MOTION_TRACE") && !isReference && f % 4 == 0)
			printf("GLASS_MOTION_TRACE %s frame %d error rms %.4f\n", glMotionVariants[variant], f,
			       sqrt((st->error2 - was) / fmax(st->compared - wasCount, 1)));
		memcpy(lumBefore, lum, sizeof(float) * texels);
		MmHit *swap = hits;
		hits = hitsBefore;
		hitsBefore = swap;
		before = camera;
	}
	free(hits);
	free(hitsBefore);
	free(lumBefore);
	free(lum);
	free(sum);
	free(seen);
	free(ids);
}
static void glassMotion(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                        GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the mirror motion fixture uses the 32-block scene");
	glMotionWater = getenv("GI_WATER_MOTION_ONLY") != NULL;
	const char *tag = glMotionWater ? "WATER_MOTION" : "GLASS_MOTION";
	// A game-like lens: 70 degrees vertically.
	float near = .1f, far = 100, f = 1 / tanf(35 * (float)M_PI / 180);
	simd_float4x4 proj = {.columns = {{f * h / w, 0, 0, 0}, {0, f, 0, 0}, {0, 0, near / (far - near), -1}, {0, 0, near * far / (far - near), 0}}};
	p.settings.x = 1;
	p.settings.y = 0;
	p.settings.w = glMotionWater ? 3 : 2; // the lamps light the walls
	p.control = (simd_uint4){1, 2, 0, 1};
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = p.sky = (simd_float4){0};
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) params.sun[k] = params.sky[k] = 0;
	glIds();
	glMotionScene(g, cells, n); // (and the walls' texture)
	if (glMotionWater) wrMotionScene(cells, n);
	publish(g, cells, &params);
	mc_gipixel_reflections(s, 1);
	mc_gipixel_glass_reflections(s, !glMotionWater);
	bool assert = getenv("GI_GLASS_MOTION_ASSERT") != NULL;
	const char *only = getenv("GI_GLASS_MOTION_CASES"); // e.g. "14": walking and running at 60 (held always runs)
	int frames = getenv("GI_GLASS_MOTION_FRAMES") ? atoi(getenv("GI_GLASS_MOTION_FRAMES")) : 8; // the history's length (the game's)
	unsigned counter = 0;
	mc_gipixel_glass_scale(s, 1);
	int texels = s->w * s->h;
	float **reference = malloc(sizeof(float *) * 64);
	for (int i = 0; i < 64; i++) reference[i] = malloc(sizeof(float) * texels);
	MmStats held[3][GL_MOTION_VARIANTS] = {{{0}}};
	for (int which = 0; which < 5; which++) {
		if (only && which && !strchr(only, '0' + which)) continue;
		MmStats truth;
		glMotionSequence(s, g, enc, scene, depth, p, cells, n, proj, which, GL_MOTION_REFERENCE, 1, frames, reference, &counter, &truth);
		for (int scale = 2; scale >= 1; scale--) {
			if (getenv("GI_GLASS_MOTION_SCALE") && atoi(getenv("GI_GLASS_MOTION_SCALE")) != scale) continue;
			if (glMotionWater && scale == 2) continue; // (the water mirror has the trace grid only)
			MmStats st[GL_MOTION_VARIANTS] = {{0}};
			st[GL_MOTION_REFERENCE] = truth;
			int variants = getenv("GI_GLASS_MOTION_VARIANTS") ? atoi(getenv("GI_GLASS_MOTION_VARIANTS")) : ~0; // a bit per variant
			for (int v = GL_MOTION_BASE; v < GL_MOTION_VARIANTS; v++)
				if (variants & (1 << v)) glMotionSequence(s, g, enc, scene, depth, p, cells, n, proj, which, v, scale, frames, reference, &counter, st + v);
			char label[96];
			snprintf(label, sizeof label, "%s scale %d, %s,", tag, scale, mmCaseNames[which]);
			for (int v = 0; v < GL_MOTION_VARIANTS; v++)
				if (!v || (variants & (1 << v))) {
					mmPrint(label, glMotionVariants[v], st + v);
					if (v) mmPrintNear(label, glMotionVariants[v], st + v);
				}
			if (!which) {
				memcpy(held[scale], st, sizeof held[scale]);
				if (assert)
					check(mmFlicker(st + GL_MOTION_HISTORY) <= mmFlicker(st + GL_MOTION_BASE) + 1e-3,
					      "held, the history changes the mirror no more than before");
				continue;
			}
			const MmStats *still = held[scale], *before = st + GL_MOTION_BASE, *after = st + GL_MOTION_HISTORY;
			printf("%s scale %d, %s: flicker %.4f without the history, %.4f with it (%.2fx; held %.4f and %.4f); error against the "
			       "reference, rms over its mean %.4f and %.4f, mean relative %.4f and %.4f, rms relative %.4f and %.4f\n", tag, scale,
			       mmCaseNames[which], mmFlicker(before), mmFlicker(after), mmFlicker(after) / fmax(mmFlicker(before), 1e-6),
			       mmFlicker(still + GL_MOTION_BASE), mmFlicker(still + GL_MOTION_HISTORY), mmNormalError(before), mmNormalError(after),
			       mmMeanError(before), mmMeanError(after), mmError(before), mmError(after));
			if (assert) {
				check(mmFlicker(after) <= .8 * mmFlicker(before), "the history takes a fifth or more of the mirror's flicker in motion");
				check(mmNormalError(after) <= mmNormalError(before) + .005 && mmMeanError(after) <= 1.05 * mmMeanError(before),
				      "the history leaves the mirror no further from the antialiased reference");
			}
			fflush(stdout);
		}
	}
	for (int i = 0; i < 64; i++) free(reference[i]);
	free(reference);
	mc_gipixel_glass_scale(s, 1);
	mc_gipixel_reflection_light(s, -1, 1);
#ifndef GI_MIRROR_MOTION_BASE
	mc_gipixel_mirror_history(s, 0);
#endif
	mc_gipixel_glass_reflections(s, 0);
	mc_gipixel_reflections(s, 0);
	printf("PASS glass mirror in motion measured\n");
}
#endif
