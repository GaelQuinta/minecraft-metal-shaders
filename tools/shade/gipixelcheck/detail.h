// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_DETAIL_ONLY=1: how much light detail the compute filter keeps, and what it costs in noise, with the detail switch
// (mcopt.shade.ptgi.test.detail, GI_TEST_DETAIL) off and on. Run at `check <shaders> 640 compute 2` with GI_HEIGHT=400.
//
// Two scenes of full blocks, rasterized into the guides from a pitched camera under the game's 32-phase jitter, so the
// receivers are real geometry: floor, walls, steps, posts and single blocks, with corners and contact shadows.
//   room   a closed room lit by two torches: hard shadows of the blocks, bounce light behind them
//   yard   a house front with a roofed porch at night under a full moon (Weather.java's moon and sky): the ground and
//          the house lit by the dim sky and by the moon's bounce
//   porch  only when named in GI_DETAIL_SCENES: porch.h's night porch with its railing, whose wall sees most torches
//          only past an edge or by a bounce, so its light comes from few bright paths (the speck checks' noisiest
//          ordinary scene): what the switch does to detail where the noise is heavy
// The reference is the mean of raw eight-path frames over the same jitter, in two independent halves A and B, so that
// products of differences from A and from B hold no reference noise. All figures are over "interior" trace texels,
// whose pixels and their neighbours lie on one block plane (edge texels mix two surfaces under the jitter).
//   blur    the error of the settled filter that two seeds share: sum (f1 - A)(f2 - B) over texels, f1 and f2 the
//           temporal means of two seeds, as rms over the mean level; split by a Gaussian of 2 texels into its fine and
//           its smooth part; and the share of the reference's gradient (between neighbours on one plane) that the
//           filtered mean keeps, as a projection (gradient kept) and as energy
//   noise   per-texel temporal spread on the held view (flicker), the spread of window means between seeds (crawl),
//           and the bright specks of speckcount.h per jitter phase
//   mean    the filtered mean over the reference's
// Then the first second after a history reset (every texel revealed at once), after one of the room's torches is
// removed and after it is put back: the smooth part of single frames' error against the reference of the new state (patches), split into what
// all runs share (blur, or light still held from before) and what differs from run to run (blotches), and the grain.
// Then a camera pan across the scene at 3 and 0.75 degrees a frame, swinging through the reference pose: the same blur
// figures for the frames taken at that pose.
// The check fails if the switch adds specks (speckcount.h's rule) or moves the mean by more than 1%, or, with
// GI_DETAIL_ASSERT=1, if it does not lower the settled blur of both scenes by 30%.
//   GI_DETAIL_SCENES=room,yard   GI_DETAIL_SEEDS=3   GI_DETAIL_PARTS=shp (settled, history, pan)
//   GI_DETAIL_SETTLE=320   GI_DETAIL_FRAMES=256   GI_DETAIL_REFERENCE=128 (frames per half, a multiple of 32)
//   GI_DETAIL_PNG=<dir>          crops of the composed light (reference | switch off | switch on) and error pictures
//   GI_DETAIL_CONTROL=<mask>     bits ORed into the control word of the "on" side instead of GI_TEST_DETAIL
//   GI_DETAIL_BOTH=<mask>        bits ORed into the control word of both sides (the history part)
//   GI_DETAIL_DIAG=1             covariances of the fine parts of two runs and the two reference halves: each texel's
//                                sampling sequence leaves a fixed pattern in a 1-path history that the 8-path reference
//                                does not share (GI_DETAIL_REFERENCE_PATHS=1 gives a 1-path reference), a floor of a
//                                few tenths of a percent under the fine figures
//   GI_DETAIL_COST=1             the filter stage's GPU time instead, switch off against on (detailCost below)
enum { DETAIL_PHASES = 32 };
typedef struct {
	const char *name;
	int kind;            // 0 room, 1 yard, 2 porch
	simd_double3 camera; // in the traced volume
	double yaw, pitch;
	simd_float4 sun, sky, lightDir;
} DetailScene;
typedef struct {
	int w, h, tw, th, n;
	const GiCell *cells;
	const DetailScene *scene;
	simd_float4x4 base, projection[DETAIL_PHASES];
	_Float16 *material; // [phase][w * h * 4]
	float *z;           // [phase][w * h]
	uint8_t *interior;  // [tw * th]
	uint32_t *key;      // [tw * th]: the block plane of an interior texel
	unsigned count;     // interior texels
} DetailGuides;

static void detailFill(GiCell *cells, int n, int x0, int x1, int y0, int y1, int z0, int z1, float r, float g, float b) {
	for (int z = z0; z <= z1; z++)
		for (int y = y0; y <= y1; y++)
			for (int x = x0; x <= x1; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				memset(c, 0, sizeof *c);
				c->albedo[0] = r; c->albedo[1] = g; c->albedo[2] = b; c->albedo[3] = 1;
			}
}
static void detailAir(GiCell *cells, int n, int x0, int x1, int y0, int y1, int z0, int z1, float sky) {
	for (int z = z0; z <= z1; z++)
		for (int y = y0; y <= y1; y++)
			for (int x = x0; x <= x1; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				memset(c, 0, sizeof *c);
				c->sky[0] = sky;
			}
}
static void detailTorch(GiCell *cells, int n, int x, int y, int z) {
	GiCell *c = cells + giIndex(x, y, z, n);
	c->emission[0] = 2.09f; c->emission[1] = 1.25f; c->emission[2] = .5f;
}
static const int detailSecondTorch[3] = {18, 8, 9};
// secondTorch: the room's second torch, which the light-change part removes.
static void detailCells(GiCell *cells, int n, int kind, bool secondTorch) {
	if (kind == 2) {
		porchScene(cells, (uint32_t)n, true);
		return;
	}
	if (kind == 0) {
		detailFill(cells, n, 0, n - 1, 0, n - 1, 0, n - 1, .6f, .45f, .3f);
		detailFill(cells, n, 0, n - 1, 0, 4, 0, n - 1, .5f, .5f, .5f);
		detailFill(cells, n, 0, n - 1, 11, n - 1, 0, n - 1, .7f, .7f, .7f);
		detailAir(cells, n, 4, 20, 5, 10, 4, 20, 0);
		detailAir(cells, n, 16, 17, 5, 7, 3, 3, 0);                                             // an alcove in the back wall
		for (int k = 0; k < 4; k++) detailFill(cells, n, 9 + k, 9 + k, 5, 5 + k, 4, 5, .55f, .55f, .5f); // steps
		detailFill(cells, n, 8, 8, 5, 5, 10, 10, .5f, .35f, .2f);                               // single blocks on the floor
		detailFill(cells, n, 12, 12, 5, 5, 12, 12, .6f, .6f, .6f);
		detailFill(cells, n, 6, 7, 5, 5, 14, 14, .45f, .45f, .45f);
		detailFill(cells, n, 4, 4, 7, 7, 9, 9, .5f, .35f, .2f);                                 // a shelf on the left wall
		detailFill(cells, n, 15, 15, 5, 10, 11, 11, .45f, .45f, .45f);                          // a pillar
		detailTorch(cells, n, 6, 8, 6);
		if (secondTorch) detailTorch(cells, n, detailSecondTorch[0], detailSecondTorch[1], detailSecondTorch[2]);
		return;
	}
	detailAir(cells, n, 0, n - 1, 0, n - 1, 0, n - 1, 1);
	detailFill(cells, n, 0, n - 1, 0, 4, 0, n - 1, .42f, .42f, .4f);
	detailFill(cells, n, 0, n - 1, 5, 15, 0, 6, .6f, .45f, .3f); // the house
	detailFill(cells, n, 5, 19, 10, 10, 7, 11, .4f, .3f, .2f);   // the porch roof, with an opening
	detailAir(cells, n, 9, 10, 10, 10, 8, 9, 1);
	for (int x = 5; x <= 19; x += 7) detailFill(cells, n, x, x, 5, 9, 11, 11, .5f, .38f, .25f); // posts
	for (int k = 0; k < 3; k++) detailFill(cells, n, 17 + k, 17 + k, 5, 5 + k, 14, 15, .5f, .5f, .48f); // steps
	detailFill(cells, n, 8, 8, 5, 5, 13, 13, .5f, .35f, .2f);
	detailFill(cells, n, 10, 10, 5, 6, 15, 15, .55f, .55f, .55f);
	detailFill(cells, n, 3, 6, 5, 5, 16, 16, .45f, .45f, .45f); // a low wall
}
enum { DETAIL_SCENES = 3 };
static const DetailScene detailScenes[DETAIL_SCENES] = {
	{"room", 0, {12.3, 7.7, 19.2}, .06, .12, {0, 0, 0, 0}, {0, 0, 0, 0}, {0, 1, 0, 0}},
	// Weather moon 0: the full moon's light and the sky at midnight; the moon high behind the camera.
	{"yard", 1, {12.2, 7.6, 22.5}, -.05, .1, {.050680771f, .051746685f, .059506834f, 0}, {.0056085181f, .011722050f, .029728945f, 0},
	 {0, .8660254f, .5f, 0}},
	{"porch", 2, {10.3, 8.2, 17.5}, .04, .1, {0, 0, 0, 0}, {.004f, .005f, .012f, 0}, {0, 1, 0, 0}},
};
static simd_float4x4 detailView(double yaw, double pitch) {
	float c = (float)cos(pitch), s = (float)sin(pitch), cy = (float)cos(yaw), sy = (float)sin(yaw);
	simd_float4x4 tilt = {.columns = {{1, 0, 0, 0}, {0, c, s, 0}, {0, -s, c, 0}, {0, 0, 0, 1}}};
	simd_float4x4 turn = {.columns = {{cy, 0, sy, 0}, {0, 1, 0, 0}, {-sy, 0, cy, 0}, {0, 0, 0, 1}}};
	return simd_mul(tilt, turn);
}
static simd_float4x4 detailProjection(int w, int h) {
	const float near = .1f, far = 100, p11 = 1.5f;
	return (simd_float4x4){.columns = {{p11 * h / w, 0, 0, 0}, {0, p11, 0, 0}, {0, 0, near / (far - near), -1}, {0, 0, near * far / (far - near), 0}}};
}
// First solid cell along a ray (Amanatides and Woo). face: 2 * axis + (stepping up the axis).
static bool detailMarch(const GiCell *cells, int n, simd_double3 o, simd_double3 d, double *hitT, int *face) {
	int cell[3] = {(int)floor(o.x), (int)floor(o.y), (int)floor(o.z)}, step[3];
	double tMax[3], tDelta[3];
	for (int a = 0; a < 3; a++) {
		step[a] = d[a] > 0 ? 1 : -1;
		tDelta[a] = d[a] != 0 ? fabs(1 / d[a]) : INFINITY;
		tMax[a] = d[a] != 0 ? ((cell[a] + (d[a] > 0)) - o[a]) / d[a] : INFINITY;
	}
	for (;;) {
		int a = tMax[0] < tMax[1] ? (tMax[0] < tMax[2] ? 0 : 2) : (tMax[1] < tMax[2] ? 1 : 2);
		double t = tMax[a];
		cell[a] += step[a];
		if (cell[a] < 0 || cell[a] >= n) return false;
		tMax[a] += tDelta[a];
		if (cells[giIndex(cell[0], cell[1], cell[2], n)].albedo[3] == 1) {
			*hitT = t;
			*face = 2 * a + (step[a] > 0);
			return true;
		}
	}
}
// The opaque pass's guides from the camera: material (a uniform albedo, the face and full coverage) and depth; keys, when
// given, name each pixel's block plane (0 none).
static void detailRaster(const DetailGuides *gd, simd_float4x4 viewProj, _Float16 *material, float *z, uint32_t *keys) {
	const int w = gd->w, h = gd->h;
	simd_float4x4 inverse = simd_inverse(viewProj);
	memset(material, 0, (size_t)w * h * 8);
	memset(z, 0, (size_t)w * h * 4);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = x + y * w, face;
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (x + .5f) / w - 1, 2 * (y + .5f) / h - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			double t;
			if (keys) keys[i] = 0;
			if (!detailMarch(gd->cells, gd->n, gd->scene->camera, d, &t, &face)) continue;
			simd_double3 rel = t * d;
			simd_float4 clip = simd_mul(viewProj, (simd_float4){(float)rel.x, (float)rel.y, (float)rel.z, 1});
			z[i] = clip.z / clip.w;
			uint16_t bits = (uint16_t)(((1u + (unsigned)face) << 11) | 2047u);
			material[4 * i] = material[4 * i + 1] = material[4 * i + 2] = .5f;
			memcpy(material + 4 * i + 3, &bits, 2);
			if (keys) keys[i] = 1u + (uint32_t)face + 8u * (uint32_t)lround(gd->scene->camera[face / 2] + rel[face / 2]);
		}
}
static void detailGuidesFree(DetailGuides *gd) {
	free(gd->material); free(gd->z); free(gd->interior); free(gd->key);
}
static DetailGuides detailGuides(GiPixel *s, int w, int h, const GiCell *cells, int n, const DetailScene *scene) {
	DetailGuides gd = {.w = w, .h = h, .tw = s->w, .th = s->h, .n = n, .cells = cells, .scene = scene, .base = detailProjection(w, h)};
	gd.material = malloc((size_t)DETAIL_PHASES * w * h * 8);
	gd.z = malloc((size_t)DETAIL_PHASES * w * h * 4);
	gd.interior = calloc((size_t)gd.tw * gd.th, 1);
	gd.key = calloc((size_t)gd.tw * gd.th, sizeof(uint32_t));
	simd_float4x4 view = detailView(scene->yaw, scene->pitch);
	for (int k = 0; k < DETAIL_PHASES; k++) {
		gd.projection[k] = fixtureJitteredProjection(gd.base, (unsigned)k, DETAIL_PHASES, w, h);
		detailRaster(&gd, simd_mul(gd.projection[k], view), gd.material + (size_t)k * w * h * 4, gd.z + (size_t)k * w * h, NULL);
	}
	uint32_t *keys = malloc((size_t)w * h * sizeof(uint32_t));
	_Float16 *material = malloc((size_t)w * h * 8);
	float *z = malloc((size_t)w * h * 4);
	detailRaster(&gd, simd_mul(gd.base, view), material, z, keys);
	// A trace texel is interior when its pixels and one more all round lie on one block plane.
	const int scale = w / gd.tw;
	for (int ty = 1; ty < gd.th - 1; ty++)
		for (int tx = 1; tx < gd.tw - 1; tx++) {
			uint32_t key = keys[tx * scale + ty * scale * w];
			bool same = key != 0;
			for (int y = ty * scale - 1; y <= (ty + 1) * scale && same; y++)
				for (int x = tx * scale - 1; x <= (tx + 1) * scale && same; x++) same = keys[x + y * w] == key;
			gd.interior[tx + ty * gd.tw] = same;
			gd.key[tx + ty * gd.tw] = same ? key : 0;
			gd.count += same;
		}
	free(keys); free(material); free(z);
	return gd;
}
static void detailUpload(GiPixel *s, Enc *e, id<MTLTexture> depth, id<MTLTexture> scene, const _Float16 *material, const float *z) {
	filterUpload(e, s->material, material, 8);
	filterUpload(e, s->rasterDepth, z, 4);
	filterUpload(e, depth, z, 4);
	_Float16 zero[4] = {0, 0, 0, 1};
	fill(e, scene, zero, 8);
	zero[3] = 0;
	fill(e, s->replaced, zero, 8);
}
static void detailCamera(GiPixelParams *p, const DetailScene *sc, simd_float4x4 projection, simd_float4x4 view, simd_float4x4 previous) {
	p->view = view;
	p->projection = projection;
	p->invViewProj = simd_inverse(simd_mul(projection, view));
	p->prevViewProj = previous;
	p->grid = (simd_float4){(float)-sc->camera.x, (float)-sc->camera.y, (float)-sc->camera.z, p->grid.w};
	p->lightDir = sc->lightDir;
	p->sun = sc->sun;
	p->sky = sc->sky;
}
static void detailPublish(GiState *g, GiCell *cells, GiParams *gp, const DetailScene *sc, bool secondTorch) {
	detailCells(cells, (int)gp->info[0], sc->kind, secondTorch);
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) {
		params.dir[k] = sc->lightDir[k];
		params.sun[k] = sc->sun[k];
		params.sky[k] = sc->sky[k];
	}
	publish(g, cells, &params);
}
// One frame of the held view at frame number f of its run: the guides and matrices of its jitter phase.
static void detailHeld(GiPixel *s, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, const DetailGuides *gd, int f) {
	const int k = f % DETAIL_PHASES, before = (k + DETAIL_PHASES - 1) % DETAIL_PHASES;
	const size_t pixels = (size_t)gd->w * gd->h;
	simd_float4x4 view = detailView(gd->scene->yaw, gd->scene->pitch);
	detailCamera(p, gd->scene, gd->projection[k], view, simd_mul(gd->projection[before], view));
	detailUpload(s, e, depth, scene, gd->material + k * pixels * 4, gd->z + k * pixels);
}
static float *detailLuma(const float *rgba, size_t texels) {
	float *l = malloc(texels * sizeof(float));
	for (size_t i = 0; i < texels; i++) l[i] = rgba[4 * i + 3] > 0 ? speckLuma(rgba + 4 * i) : 0;
	return l;
}
// The reference: raw eight-path frames over whole jitter periods on sequences from seed, as mean luminance per texel.
static float *detailReference(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                              const DetailGuides *gd, int frames, uint32_t seed) {
	const size_t texels = (size_t)gd->tw * gd->th;
	double *sum = calloc(texels, sizeof(double)), *count = calloc(texels, sizeof(double));
	p.settings = (simd_float4){1, 1, 0, 3};
	p.control = (simd_uint4){getenv("GI_DETAIL_REFERENCE_PATHS") ? (uint32_t)atoi(getenv("GI_DETAIL_REFERENCE_PATHS")) : 8, 2, seed, 1};
	for (int f = 0; f < frames; f++) @autoreleasepool {
		p.control.z++;
		detailHeld(s, e, scene, depth, &p, gd, f);
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "detail reference resolve");
		p.control.w = 0;
		float *raw = pixels(e, s->raw);
		for (size_t i = 0; i < texels; i++)
			if (raw[4 * i + 3] >= .5f) { sum[i] += speckLuma(raw + 4 * i); count[i]++; }
		free(raw);
	}
	float *mean = malloc(texels * sizeof(float));
	for (size_t i = 0; i < texels; i++) mean[i] = count[i] ? (float)(sum[i] / count[i]) : 0;
	free(sum); free(count);
	return mean;
}
// A Gaussian over the masked texels only.
static void detailBlur(const float *in, const uint8_t *mask, float *out, int w, int h, float sigma) {
	int radius = (int)ceilf(3 * sigma);
	float kernel[64];
	for (int k = -radius; k <= radius; k++) kernel[k + radius] = expf(-.5f * k * k / (sigma * sigma));
	float *tv = calloc((size_t)w * h, sizeof(float)), *tm = calloc((size_t)w * h, sizeof(float));
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			float a = 0, m = 0;
			for (int k = -radius; k <= radius; k++) {
				int xx = x + k;
				if (xx < 0 || xx >= w || !mask[y * w + xx]) continue;
				a += kernel[k + radius] * in[y * w + xx];
				m += kernel[k + radius];
			}
			tv[y * w + x] = a; tm[y * w + x] = m;
		}
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			float a = 0, m = 0;
			for (int k = -radius; k <= radius; k++) {
				int yy = y + k;
				if (yy < 0 || yy >= h) continue;
				a += kernel[k + radius] * tv[yy * w + x];
				m += kernel[k + radius] * tm[yy * w + x];
			}
			out[y * w + x] = m > 1e-6f && mask[y * w + x] ? a / m : 0;
		}
	free(tv); free(tm);
}
typedef struct {
	double mean, reference; // mean levels over the interior texels
	double error, fine, smooth; // rms of the error and of its parts, over the reference level
	double gradient, energy;    // the reference's gradient kept: projection onto it, and gradient energy over its own
} DetailFigures;
static double detailRoot(double sum, double count, double level) {
	return (sum < 0 ? -1 : 1) * sqrt(fabs(sum) / fmax(count, 1)) / fmax(level, 1e-30);
}
// f1, f2: two independent images of the filter (means over frames, or single frames); a, b: the reference's halves.
static DetailFigures detailFigures(const float *f1, const float *f2, const float *a, const float *b, const DetailGuides *gd) {
	const int w = gd->tw, h = gd->th;
	const size_t texels = (size_t)w * h;
	float *d1 = calloc(texels, sizeof(float)), *d2 = calloc(texels, sizeof(float)), *l1 = malloc(texels * sizeof(float)),
	      *l2 = malloc(texels * sizeof(float));
	DetailFigures r = {0};
	double n = 0, error = 0, fine = 0, smooth = 0, kept = 0, energy = 0, own = 0;
	for (size_t i = 0; i < texels; i++) {
		if (!gd->interior[i]) continue;
		d1[i] = f1[i] - a[i];
		d2[i] = f2[i] - b[i];
		n++;
		r.mean += .5 * (f1[i] + f2[i]);
		r.reference += .5 * (a[i] + b[i]);
		error += (double)d1[i] * d2[i];
	}
	detailBlur(d1, gd->interior, l1, w, h, 2);
	detailBlur(d2, gd->interior, l2, w, h, 2);
	for (size_t i = 0; i < texels; i++) {
		if (!gd->interior[i]) continue;
		smooth += (double)l1[i] * l2[i];
		fine += (double)(d1[i] - l1[i]) * (d2[i] - l2[i]);
	}
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = x + y * w;
			if (!gd->interior[i]) continue;
			for (int side = 0; side < 2; side++) {
				int j = side ? i + w : i + 1;
				if ((side ? y + 1 >= h : x + 1 >= w) || !gd->interior[j] || gd->key[j] != gd->key[i]) continue;
				double ga = a[j] - a[i], gb = b[j] - b[i], g1 = f1[j] - f1[i], g2 = f2[j] - f2[i];
				kept += .5 * (g1 * gb + g2 * ga);
				energy += g1 * g2;
				own += ga * gb;
			}
		}
	r.mean /= fmax(n, 1);
	r.reference /= fmax(n, 1);
	r.error = detailRoot(error, n, r.reference);
	r.fine = detailRoot(fine, n, r.reference);
	r.smooth = detailRoot(smooth, n, r.reference);
	r.gradient = kept / fmax(own, 1e-30);
	r.energy = energy / fmax(own, 1e-30);
	free(d1); free(d2); free(l1); free(l2);
	return r;
}
static void detailPng(const char *path, const uint8_t *rgba, int w, int h) {
	CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef context = CGBitmapContextCreate((void *)rgba, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
	CGImageRef image = CGBitmapContextCreateImage(context);
	CGImageDestinationRef dest = CGImageDestinationCreateWithURL((CFURLRef)[NSURL fileURLWithPath:@(path)], CFSTR("public.png"), 1, NULL);
	check(dest != NULL, "detail picture file");
	CGImageDestinationAddImage(dest, image, NULL);
	CGImageDestinationFinalize(dest);
	CFRelease(dest);
	CGImageRelease(image);
	CGContextRelease(context);
	CGColorSpaceRelease(space);
	printf("DETAIL_PNG %s\n", path);
}
// Crops of three composed frames (the reference image, switch off, switch on) side by side, enlarged, at one exposure
// that puts the reference crop's mean at a quarter of white.
static void detailCrops(const char *dir, const char *scene, const char *what, float *const frames[3], int w, int h, int x0, int y0, int cw,
                        int ch) {
	const int zoom = 3, gap = 6, W = 3 * cw * zoom + 2 * gap, H = ch * zoom;
	uint8_t *out = calloc((size_t)W * H, 4);
	double mean = 0;
	for (int y = 0; y < ch; y++)
		for (int x = 0; x < cw; x++) mean += speckLuma(frames[0] + 4 * ((x0 + x) + (size_t)(y0 + y) * w)) / (cw * ch);
	const double gain = .25 / fmax(mean, 1e-12);
	for (int k = 0; k < 3; k++)
		for (int y = 0; y < H; y++)
			for (int x = 0; x < cw * zoom; x++) {
				const float *c = frames[k] + 4 * ((x0 + x / zoom) + (size_t)(y0 + ch - 1 - y / zoom) * w);
				uint8_t *o = out + 4 * ((size_t)(k * (cw * zoom + gap) + x) + (size_t)y * W);
				for (int ch3 = 0; ch3 < 3; ch3++) {
					double v = fmin(fmax(c[ch3] * gain, 0), 1);
					v = v <= .0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - .055;
					o[ch3] = (uint8_t)lround(v * 255);
				}
				o[3] = 255;
			}
	char path[1024];
	snprintf(path, sizeof path, "%s/%s-%s.png", dir, scene, what);
	detailPng(path, out, W, H);
	free(out);
}
// The error of a filtered mean against the reference on the trace grid, enlarged: mid grey is none, white and black are
// a tenth of the mean level above and below; texels that are not interior are tinted.
static void detailErrorPicture(const char *dir, const char *scene, const char *what, const float *f, const float *a, const float *b,
                               const DetailGuides *gd, double level) {
	const int zoom = 3, W = gd->tw * zoom, H = gd->th * zoom;
	uint8_t *out = calloc((size_t)W * H, 4);
	for (int y = 0; y < H; y++)
		for (int x = 0; x < W; x++) {
			const int i = x / zoom + (gd->th - 1 - y / zoom) * gd->tw;
			double v = fmin(fmax(.5 + 5 * (f[i] - .5 * (a[i] + b[i])) / level, 0), 1);
			uint8_t *o = out + 4 * ((size_t)x + (size_t)y * W);
			o[0] = o[1] = o[2] = (uint8_t)lround(255 * v);
			if (!gd->interior[i]) o[2] = 255;
			o[3] = 255;
		}
	char path[1024];
	snprintf(path, sizeof path, "%s/%s-%s.png", dir, scene, what);
	detailPng(path, out, W, H);
	free(out);
}
typedef struct {
	float *mean;      // per texel: mean luminance over the measured frames
	double flicker;   // per-texel temporal variance over the interior texels, summed
	SpeckTotals specks;
	float *composed;  // the last composed frame, when asked for
} DetailRun;
// A held view from a reset: settle, the speck meter's reference window, then the measured frames.
static DetailRun detailRun(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, const DetailGuides *gd,
                           uint32_t control, uint32_t seed, int settle, int window, int frames, bool composed) {
	const size_t texels = (size_t)gd->tw * gd->th;
	DetailRun r = {0};
	double *sum = calloc(texels, sizeof(double)), *square = calloc(texels, sizeof(double));
	SpeckMeter meter;
	speckMeterOpen(&meter, (uint32_t)gd->tw, (uint32_t)gd->th, DETAIL_PHASES, window);
	p.settings = (simd_float4){1, 1, 2, 3};
	p.control = (simd_uint4){1 | control, 2, seed, 1};
	for (int f = 0; f < settle + window + frames; f++) @autoreleasepool {
		p.control.z++;
		detailHeld(s, e, scene, depth, &p, gd, f);
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "detail resolve");
		p.control.w = 0;
		if (f < settle) {
			finish(e);
			continue;
		}
		float *filtered = pixels(e, s->output);
		if (f < settle + window) speckMeterReference(&meter, f, filtered);
		else {
			float *raw = pixels(e, s->raw);
			speckMeterMeasure(&meter, f, filtered, raw, &r.specks);
			free(raw);
		}
		for (size_t i = 0; i < texels; i++) {
			double l = filtered[4 * i + 3] > 0 ? speckLuma(filtered + 4 * i) : 0;
			sum[i] += l;
			square[i] += l * l;
		}
		free(filtered);
		if (composed && f == settle + window + frames - 1) r.composed = pixels(e, scene);
	}
	speckMeterTotals(&meter, &r.specks);
	speckMeterClose(&meter);
	const double n = window + frames;
	r.mean = malloc(texels * sizeof(float));
	for (size_t i = 0; i < texels; i++) {
		r.mean[i] = (float)(sum[i] / n);
		if (gd->interior[i]) r.flicker += fmax(square[i] / n - (sum[i] / n) * (sum[i] / n), 0);
	}
	free(sum); free(square);
	return r;
}
// The reference image's composed frame (mcopt.shade.ptgi.test.reference) of the held view, for the pictures.
static float *detailReferencePicture(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                     const DetailGuides *gd) {
	mc_gipixel_reference(s, 1);
	p.settings = (simd_float4){1, 1, 2, 3};
	p.control = (simd_uint4){4, 2, 900000, 1};
	float *picture = NULL;
	for (int f = 0; f < 256; f++) @autoreleasepool {
		p.control.z++;
		detailHeld(s, e, scene, depth, &p, gd, f);
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "detail reference picture");
		p.control.w = 0;
		if (f == 255) picture = pixels(e, scene);
		else finish(e);
	}
	mc_gipixel_reference(s, 0);
	return picture;
}
static bool detailPart(char part) {
	const char *parts = getenv("GI_DETAIL_PARTS");
	return !parts || strchr(parts, part);
}
// Single frames at given ages after an event, against the reference of the new state. The smooth part of the error
// (a Gaussian of 2 texels) is what shows as patches; it is split into what all runs share (light the filter has blurred
// or still holds from before the event: the product of two halves of the runs' mean errors) and the rest, which differs
// from run to run: the blotches of too few rays. The fine part is grain.
enum { DETAIL_AGES = 7 };
static const int detailAges[DETAIL_AGES] = {1, 2, 4, 8, 16, 32, 60};
typedef struct {
	double smooth[DETAIL_AGES], fine[DETAIL_AGES], level[DETAIL_AGES];
	float *half[2][DETAIL_AGES]; // the runs' mean frame, even and odd runs
} DetailAfter;
static void detailAfterAdd(DetailAfter *t, int age, int run, const float *frame, const float *a, const float *b, const DetailGuides *gd, int runs) {
	const size_t texels = (size_t)gd->tw * gd->th;
	float *l = detailLuma(frame, texels);
	DetailFigures f = detailFigures(l, l, a, b, gd);
	t->smooth[age] += f.smooth * f.smooth / runs;
	t->fine[age] += f.fine * f.fine / runs;
	t->level[age] += f.mean / f.reference / runs;
	if (!t->half[run & 1][age]) t->half[run & 1][age] = calloc(texels, sizeof(float));
	for (size_t i = 0; i < texels; i++) t->half[run & 1][age][i] += l[i] / (float)((runs + 1 - (run & 1)) / 2);
	free(l);
}
static void detailAfterPrint(const char *scene, const char *event, const char *side, DetailAfter *t, const float *a, const float *b,
                             const DetailGuides *gd, const char *png) {
	double shared[DETAIL_AGES];
	for (int k = 0; k < DETAIL_AGES; k++) {
		DetailFigures f = detailFigures(t->half[0][k], t->half[1][k], a, b, gd);
		shared[k] = f.smooth * fabs(f.smooth);
		if (png && (detailAges[k] == 8 || detailAges[k] == 60)) {
			char what[48];
			snprintf(what, sizeof what, "%s-%s-frame%d", event, side, detailAges[k]);
			detailErrorPicture(png, scene, what, t->half[0][k], a, b, gd, f.reference);
		}
	}
	printf("DETAIL %-5s %-5s %-3s frame:", scene, event, side);
	for (int k = 0; k < DETAIL_AGES; k++) printf(" %d", detailAges[k]);
	printf(" | patches");
	for (int k = 0; k < DETAIL_AGES; k++) printf(" %.3f", sqrt(t->smooth[k]));
	printf(" = shared");
	for (int k = 0; k < DETAIL_AGES; k++) printf(" %.3f", sqrt(fmax(shared[k], 0)));
	printf(" + blotches");
	for (int k = 0; k < DETAIL_AGES; k++) printf(" %.3f", sqrt(fmax(t->smooth[k] - shared[k], 0)));
	printf(" | grain");
	for (int k = 0; k < DETAIL_AGES; k++) printf(" %.3f", sqrt(t->fine[k]));
	printf(" | level");
	for (int k = 0; k < DETAIL_AGES; k++) printf(" %.3f", t->level[k]);
	printf("\n");
	for (int k = 0; k < DETAIL_AGES; k++) { free(t->half[0][k]); free(t->half[1][k]); }
}
static void detailCheck(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	const int w = (int)depth.width, h = (int)depth.height, n = (int)gp->info[0];
	const size_t texels = (size_t)s->w * s->h;
	const int seeds = getenv("GI_DETAIL_SEEDS") ? atoi(getenv("GI_DETAIL_SEEDS")) : 3;
	const int settle = getenv("GI_DETAIL_SETTLE") ? atoi(getenv("GI_DETAIL_SETTLE")) : 320, window = 256;
	const int frames = getenv("GI_DETAIL_FRAMES") ? atoi(getenv("GI_DETAIL_FRAMES")) : 256;
	const int referenceFrames = getenv("GI_DETAIL_REFERENCE") ? atoi(getenv("GI_DETAIL_REFERENCE")) : 128;
	const char *only = getenv("GI_DETAIL_SCENES"), *png = getenv("GI_DETAIL_PNG");
	const uint32_t bit = getenv("GI_DETAIL_CONTROL") ? (uint32_t)strtoul(getenv("GI_DETAIL_CONTROL"), NULL, 0) : GI_TEST_DETAIL;
	const uint32_t both = getenv("GI_DETAIL_BOTH") ? (uint32_t)strtoul(getenv("GI_DETAIL_BOTH"), NULL, 0) : 0;
	check(seeds >= 2 && seeds <= 8 && w == 2 * s->w && h == 2 * s->h && referenceFrames % DETAIL_PHASES == 0, "GI_DETAIL_ONLY sizes (divisor 2)");
	giTrialsWithheld = 255u << 24;
	p.grid.w = n;
	p.settings = (simd_float4){1, 1, 2, 3};
	bool failed = false;
	double unit[2];
	speckUnits((uint32_t)s->w, (uint32_t)s->h, frames, unit);
	printf("DETAIL grid=%dx%d seeds=%d settle=%d window=%d frames=%d reference=2x%dx8 paths; on side control |= 0x%x\n", s->w, s->h, seeds, settle,
	       window, frames, referenceFrames, bit);
	for (int k = 0; k < DETAIL_SCENES; k++) {
		const DetailScene *sc = detailScenes + k;
		if (only ? !strstr(only, sc->name) : k >= 2) continue;
		detailPublish(g, cells, gp, sc, true);
		DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
		float *a = detailReference(s, g, e, scene, depth, p, &gd, referenceFrames, 700000);
		float *b = detailReference(s, g, e, scene, depth, p, &gd, referenceFrames, 800000);
		DetailFigures own = detailFigures(a, a, b, b, &gd);
		printf("DETAIL %-5s interior texels %u of %zu, level %.6f, reference halves apart %.4f (their noise), %u lights\n", sc->name, gd.count, texels,
		       own.reference, sqrt(fabs(own.error * own.error)), g->current.lightCount);
		fflush(stdout);
		float *pictures[3] = {NULL, NULL, NULL};
		double settledBlur[2] = {0, 0};
		if (detailPart('s')) {
			DetailRun (*runs)[8] = calloc(2, sizeof *runs);
			SpeckTotals (*totals)[16] = calloc(2, sizeof *totals);
			for (int seed = 0; seed < seeds; seed++)
				for (int on = 0; on < 2; on++) {
					runs[on][seed] = detailRun(s, g, e, scene, depth, p, &gd, on ? bit : 0, 300000u + 10007u * (uint32_t)seed + 977u * (uint32_t)k, settle,
					                           window, frames, png && seed == 0);
					totals[on][seed] = runs[on][seed].specks;
					if (runs[on][seed].composed) pictures[1 + on] = runs[on][seed].composed;
				}
			double level[2] = {0, 0};
			for (int on = 0; on < 2; on++) {
				DetailFigures sum = {0};
				double flicker = 0, crawl = 0;
				for (int seed = 0; seed < seeds; seed++) {
					const float *f1 = runs[on][seed].mean, *f2 = runs[on][(seed + 1) % seeds].mean;
					DetailFigures f = detailFigures(f1, f2, a, b, &gd);
					sum.mean += f.mean / seeds; sum.reference += f.reference / seeds;
					sum.error += f.error * fabs(f.error) / seeds; sum.fine += f.fine * fabs(f.fine) / seeds; sum.smooth += f.smooth * fabs(f.smooth) / seeds;
					sum.gradient += f.gradient / seeds; sum.energy += f.energy / seeds;
					flicker += runs[on][seed].flicker / seeds;
					for (size_t i = 0; i < texels; i++)
						if (gd.interior[i]) crawl += .5 * (f1[i] - f2[i]) * (double)(f1[i] - f2[i]) / seeds;
				}
				level[on] = sum.mean;
				settledBlur[on] = sqrt(fmax(sum.error, 0));
				if (png) detailErrorPicture(png, sc->name, on ? "error-on" : "error-off", runs[on][0].mean, a, b, &gd, sum.reference);
				printf("DETAIL %-5s settled %-3s blur %.4f (fine %.4f smooth %.4f) gradient kept %.3f energy %.3f | noise flicker %.4f crawl %.4f | mean %.4f of the reference\n",
				       sc->name, on ? "on" : "off", settledBlur[on], sqrt(fmax(sum.fine, 0)), sqrt(fmax(sum.smooth, 0)), sum.gradient, sum.energy,
				       sqrt(flicker / gd.count) / sum.reference, sqrt(crawl / gd.count) / sum.reference, sum.mean / sum.reference);
			}
			if (getenv("GI_DETAIL_DIAG")) {
				// Covariances of the fine parts (each image less its 2-texel Gaussian) of the four images, over the level squared.
				const float *im[4] = {runs[1][0].mean, runs[1][1].mean, a, b};
				float *hf[4];
				for (int q = 0; q < 4; q++) {
					hf[q] = malloc(texels * sizeof(float));
					detailBlur(im[q], gd.interior, hf[q], s->w, s->h, 2);
					for (size_t i = 0; i < texels; i++) hf[q][i] = gd.interior[i] ? im[q][i] - hf[q][i] : 0;
				}
				printf("DETAIL %-5s diag fine covariance x1e6 (on seed 0, on seed 1, A, B):", sc->name);
				for (int q = 0; q < 4; q++)
					for (int r2 = q; r2 < 4; r2++) {
						double c = 0;
						for (size_t i = 0; i < texels; i++) c += (double)hf[q][i] * hf[r2][i];
						printf(" %d%d=%.2f", q, r2, 1e6 * c / gd.count / (own.reference * own.reference));
					}
				printf("\n");
				for (int q = 0; q < 4; q++) free(hf[q]);
			}
			double worst = 0;
			for (int on = 0; on < 2; on++) {
				char name[32];
				snprintf(name, sizeof name, "detail-%s", sc->name);
				bool adds = speckLine(name, on, on ? bit : 0, totals, seeds, unit, &worst);
				if (on && adds) failed = true;
			}
			const double shift = level[1] / level[0] - 1;
			printf("DETAIL %-5s detail error (blur) %+.1f%%, mean shift %+.3f%%\n", sc->name, 100 * (settledBlur[1] / fmax(settledBlur[0], 1e-30) - 1), 100 * shift);
			if (fabs(shift) > .01) { printf("FAIL the detail switch moves the mean of %s\n", sc->name); failed = true; }
			if (getenv("GI_DETAIL_ASSERT") && settledBlur[1] > .7 * settledBlur[0]) {
				printf("FAIL the detail switch lowers the detail error of %s by less than 30%%\n", sc->name);
				failed = true;
			}
			for (int on = 0; on < 2; on++)
				for (int seed = 0; seed < seeds; seed++) free(runs[on][seed].mean);
			free(runs); free(totals);
			fflush(stdout);
		}
		if (png && pictures[1]) {
			pictures[0] = detailReferencePicture(s, g, e, scene, depth, p, &gd);
			static const int crops[DETAIL_SCENES][2][4] = {{{0, 160, 150, 100}, {200, 70, 200, 110}}, {{140, 100, 150, 100}, {470, 100, 150, 100}},
			                                               {{120, 150, 200, 110}, {330, 150, 200, 110}}};
			for (int c = 0; c < 2; c++) {
				char what[16];
				snprintf(what, sizeof what, "crop%d", c + 1);
				detailCrops(png, sc->name, what, pictures, w, h, crops[k][c][0] * w / 640, crops[k][c][1] * h / 400, crops[k][c][2] * w / 640,
				            crops[k][c][3] * h / 400);
			}
			detailCrops(png, sc->name, "whole", pictures, w, h, 0, 0, w, h);
		}
		for (int c = 0; c < 3; c++) free(pictures[c]);
		// The first second after a reset, after the room's second torch goes, and after it is put back.
		if (detailPart('h')) {
			const int runsAfter = 2 * seeds;
			for (int event = 0; event < (sc->kind == 0 ? 3 : 1); event++) {
				float *ea = a, *eb = b;
				if (event == 1) {
					detailPublish(g, cells, gp, sc, false);
					ea = detailReference(s, g, e, scene, depth, p, &gd, referenceFrames, 710000);
					eb = detailReference(s, g, e, scene, depth, p, &gd, referenceFrames, 810000);
				}
				for (int on = 0; on < 2; on++) {
					DetailAfter after = {0};
					for (int run = 0; run < runsAfter; run++) {
						GiPixelParams q = p;
						q.control = (simd_uint4){1 | both | (on ? bit : 0), 2, 500000u + 1009u * (uint32_t)run + 131u * (uint32_t)k, 1};
						int f = 0;
						if (event) {
							detailPublish(g, cells, gp, sc, event == 1);
							for (; f < 192; f++) @autoreleasepool {
								q.control.z++;
								detailHeld(s, e, scene, depth, &q, &gd, f);
								check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "detail resolve before the light change");
								q.control.w = 0;
								finish(e);
							}
							detailPublish(g, cells, gp, sc, event != 1);
						}
						for (int age = 1, next = 0; next < DETAIL_AGES; age++, f++) @autoreleasepool {
							q.control.z++;
							detailHeld(s, e, scene, depth, &q, &gd, f);
							check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "detail resolve after an event");
							q.control.w = 0;
							if (age == detailAges[next]) {
								float *frame = pixels(e, s->output);
								detailAfterAdd(&after, next++, run, frame, ea, eb, &gd, runsAfter);
								free(frame);
							} else finish(e);
						}
					}
					detailAfterPrint(sc->name, event == 2 ? "place" : event ? "torch" : "reset", on ? "on" : "off", &after, ea, eb, &gd, png);
					fflush(stdout);
				}
				if (event == 1) {
					free(ea); free(eb);
					detailPublish(g, cells, gp, sc, true);
				}
			}
		}
		// A pan: the yaw swings in a triangle wave through the reference pose, which it crosses twice a period.
		if (detailPart('p')) {
			static const struct { double degrees; int period; } pans[2] = {{3, 32}, {.75, 64}};
			const size_t pixelCount = (size_t)w * h;
			for (int speed = 0; speed < 2; speed++) {
				const int period = pans[speed].period, periods = 9;
				const double amplitude = pans[speed].degrees * M_PI / 180 * period / 4;
				_Float16 *material = malloc((size_t)period * pixelCount * 8);
				float *z = malloc((size_t)period * pixelCount * 4);
				simd_float4x4 views[64];
				for (int f = 0; f < period; f++) {
					double t = (double)f / period, wave = 4 * fabs(t - floor(t + .5)) - 1;
					if (f == period / 4 || f == 3 * period / 4) wave = 0;
					views[f] = detailView(sc->yaw + amplitude * wave, sc->pitch);
					detailRaster(&gd, simd_mul(gd.projection[f % DETAIL_PHASES], views[f]), material + (size_t)f * pixelCount * 4, z + (size_t)f * pixelCount,
					             NULL);
				}
				for (int on = 0; on < 2; on++) {
					double *group[2] = {calloc(texels, sizeof(double)), calloc(texels, sizeof(double))};
					int counts[2] = {0, 0};
					GiPixelParams q = p;
					q.control = (simd_uint4){1 | (on ? bit : 0), 2, 600000u + 131u * (uint32_t)k + 17u * (uint32_t)speed, 1};
					for (int f = 0; f < periods * period; f++) @autoreleasepool {
						const int at = f % period, before = (at + period - 1) % period;
						q.control.z++;
						detailCamera(&q, sc, gd.projection[at % DETAIL_PHASES], views[at], simd_mul(gd.projection[before % DETAIL_PHASES], views[before]));
						detailUpload(s, e, depth, scene, material + (size_t)at * pixelCount * 4, z + (size_t)at * pixelCount);
						check(mc_gipixel_resolve(s, g, e, scene, depth, &q) == 3, "detail resolve in a pan");
						q.control.w = 0;
						if (f >= period && (at == period / 4 || at == 3 * period / 4)) {
							float *frame = pixels(e, s->output);
							const int which = (f / period) & 1;
							for (size_t i = 0; i < texels; i++) group[which][i] += frame[4 * i + 3] > 0 ? speckLuma(frame + 4 * i) : 0;
							counts[which]++;
							free(frame);
						} else finish(e);
					}
					float *f1 = malloc(texels * sizeof(float)), *f2 = malloc(texels * sizeof(float));
					for (size_t i = 0; i < texels; i++) { f1[i] = (float)(group[0][i] / counts[0]); f2[i] = (float)(group[1][i] / counts[1]); }
					DetailFigures f = detailFigures(f1, f2, a, b, &gd);
					printf("DETAIL %-5s pan %.2f deg/frame %-3s blur %.4f (fine %.4f smooth %.4f) gradient kept %.3f energy %.3f | mean %.4f of the reference (%d frames at the pose)\n",
					       sc->name, pans[speed].degrees, on ? "on" : "off", f.error, f.fine, f.smooth, f.gradient, f.energy, f.mean / f.reference,
					       counts[0] + counts[1]);
					fflush(stdout);
					free(f1); free(f2); free(group[0]); free(group[1]);
				}
				free(material); free(z);
			}
		}
		free(a); free(b);
		detailGuidesFree(&gd);
	}
	giTrialsWithheld = 0;
	printf("%s detail: the switch %s\n", failed ? "FAIL" : "PASS", failed ? "adds specks, moves the mean or keeps too little" : "adds no specks and keeps the mean");
	check(!failed, "the detail switch adds specks, moves the mean or keeps too little detail");
}
static int detailCompareDouble(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}
// GI_DETAIL_COST=1: the GPU time of the filter stage (the in-game readout) in the lamp-lit room's held view, switch off
// against on in ABBA blocks of eight frames (the first two of each left out), at the requested size: run it at
// `check <shaders> 1280 compute 2` with GI_HEIGHT=784 for a 640x392 trace grid. GI_DETAIL_PAIRS sets the ABBA rounds (24).
// A line to read, not a check, and only as good as the GPU is idle.
static void detailCost(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp) {
	const int w = (int)depth.width, h = (int)depth.height, n = (int)gp->info[0];
	const int rounds = getenv("GI_DETAIL_PAIRS") ? atoi(getenv("GI_DETAIL_PAIRS")) : 24, block = 8, skip = 2;
	const DetailScene *sc = detailScenes + (getenv("GI_DETAIL_SCENES") && strstr(getenv("GI_DETAIL_SCENES"), "yard") ? 1 : 0);
	check(w == 2 * s->w && h == 2 * s->h && rounds >= 2 && rounds <= 256, "GI_DETAIL_COST sizes (divisor 2)");
	giTrialsWithheld = 255u << 24;
	p.grid.w = n;
	detailPublish(g, cells, gp, sc, true);
	DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
	p.settings = (simd_float4){1, 1, 2, 3};
	p.control = (simd_uint4){1, 2, 650000, 1};
	int f = 0;
	// Both pairs of kernels compiled and a settled history before the clock starts.
	for (int warm = 0; warm < 96; warm++, f++) @autoreleasepool {
		p.control.x = 1 | (warm & 8 ? GI_TEST_DETAIL : 0);
		p.control.z++;
		detailHeld(s, e, scene, depth, &p, &gd, f);
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "detail cost warm-up");
		p.control.w = 0;
		finish(e);
	}
	mc_gi_timing_enable(1);
	detailHeld(s, e, scene, depth, &p, &gd, f++);
	check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "detail cost first timed frame");
	finish(e);
	usleep(30000);
	const int capacity = rounds * 2 * (block - skip);
	double *filter[2] = {malloc(capacity * sizeof(double)), malloc(capacity * sizeof(double))};
	double *total[2] = {malloc(capacity * sizeof(double)), malloc(capacity * sizeof(double))};
	int counts[2] = {0, 0};
	for (int round = 0; round < rounds; round++)
		for (int quarter = 0; quarter < 4; quarter++) {
			const int on = quarter == 1 || quarter == 2;
			for (int i = 0; i < block; i++, f++) @autoreleasepool {
				p.control.x = 1 | (on ? GI_TEST_DETAIL : 0);
				p.control.z++;
				detailHeld(s, e, scene, depth, &p, &gd, f);
				mc_gi_timing_enable(0);
				mc_gi_timing_enable(1);
				check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "detail cost resolve");
				finish(e);
				float v[GI_TIMING_VALUES];
				check(readTimes(v) > 0, "a timed frame reports its stage times");
				if (i < skip) continue;
				filter[on][counts[on]] = v[GI_TIMING_DENOISE];
				total[on][counts[on]++] = v[GI_TIMING_TOTAL];
			}
		}
	mc_gi_timing_enable(0);
	double median[2][2];
	for (int on = 0; on < 2; on++) {
		qsort(filter[on], counts[on], sizeof(double), detailCompareDouble);
		qsort(total[on], counts[on], sizeof(double), detailCompareDouble);
		median[on][0] = filter[on][counts[on] / 2];
		median[on][1] = total[on][counts[on] / 2];
		printf("DETAIL_COST %-4s %s trace grid %dx%d: filter stage median %.3f ms (quartiles %.3f .. %.3f), GI total %.3f ms, %d frames\n", sc->name,
		       on ? "on " : "off", s->w, s->h, median[on][0], filter[on][counts[on] / 4], filter[on][3 * counts[on] / 4], median[on][1], counts[on]);
	}
	printf("DETAIL_COST %-4s the switch adds %+.3f ms to the filter stage (%+.1f%%), %+.3f ms to the GI total\n", sc->name, median[1][0] - median[0][0],
	       100 * (median[1][0] / fmax(median[0][0], 1e-9) - 1), median[1][1] - median[0][1]);
	for (int on = 0; on < 2; on++) { free(filter[on]); free(total[on]); }
	detailGuidesFree(&gd);
	giTrialsWithheld = 0;
}
