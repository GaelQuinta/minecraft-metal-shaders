// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_LOOK_TOTAL_ONLY=1: lamp light in a hall at night, traced against the author's raster light texel by texel, and the
// switch that keeps the traced total near his (mcopt.shade.ptgi.test.look.lampTotal; gi_pixel_compose). Run at
// `check <shaders> 320 compute 2` with GI_HEIGHT=200.
//
// The hall: 7 blocks wide, 5 high, 20 long, one lantern (a level-15 point light) hanging 1.5 blocks under the middle of the
// ceiling, every face of the hall of one albedo (0.2, 0.4, 0.6, 0.8), closed, half open (its right wall a colonnade, a
// pillar every other block) or open (no right wall, the roof kept) to a moonlit night (Weather.java's full moon at
// midnight and sky). The camera looks down the hall at the lamp, as a player standing in it; the guides are rasterized
// from the cells (detail.h). Every interior trace texel is classed (left wall, right wall or pillars, ceiling, floor, end
// wall, the ground outside) and binned by its distance to the lamp.
//
// The author's light at a texel (the light composition replaces): his block-light curve of the smooth-lit light level,
// F(b) = .76 b^9 + .24 b^3.2 (shadeBlockCurve, white torch), from vanilla's flood fill (15 at the lamp, one less per step
// through air, the face's corners averaging the cells in front of them); his night sky fill, the atmosphere's ambient
// (up, down or the sides' mean) times vanilla's sky curve of the smooth-lit sky level times the art layer's night tint;
// his warm fill where the moon does not reach (ambientArt.w = .06); all times his face term (shadeLit2). The cave look
// is off (its default); closed halls also print the game's lamp light over his under the cave look at full strength.
//
// The traced light, as the mean of raw eight-path frames over one jitter period: the lamp alone with every surface black
// (its direct light D), then with one, two and three bounces (control.y: the vertices after the visible surface that
// gather light; the game traces two), and without the lamp the sky alone and the moon alone with two bounces (the sky's
// light at the visible surface and its bounces; the moon only by its bounces, its direct light staying the raster's).
// LOOK_TOTAL lines give each part over his light per class and distance:
//   lamp: D, D + B1, D + B1 + B2 (the game's), D + B1 + B2 + B3, over his block-light term
//   night: sky S and moon M over his sky and fill, and the game's total (D + B1 + B2 + S + M) over his whole replaced light.
// Those parts print with GI_LOOK_TOTAL_PARTS=1 (GI_LOOK_TOTAL_YARD=1 adds detail.h's moonlit yard: open ground at night).
// Without it the check runs the switch through composition over the whole grid (ltCompose below): with it every wall bin
// from 2 to 8 blocks stays within 0.8 to 1.3 of his light (or, darker than that without it, unchanged), without it some
// pale wall runs above 1.3; at a ceiling of 0 the composed frames equal those without the floats, bit for bit; below the
// knee no pixel changes. GI_LOOK_TOTAL_ALBEDO="0.2 0.8", GI_LOOK_TOTAL_OPEN="0 2" pick parts of the grid;
// GI_LOOK_TOTAL_CONTROL=<mask> ORs bits into the control word (1024: bounce sample reuse); GI_LOOK_TOTAL_REACH=<s> sets
// look.reach's strength (0: off); GI_LOOK_TOTAL_FRAMES=32 (the parts, a multiple of 32).
enum { LT_CLASSES = 6, LT_BINS = 5 };
static const char *const ltClassNames[LT_CLASSES] = {"wallL", "wallR", "ceiling", "floor", "end", "outside"};
static const float ltBinEdges[LT_BINS + 1] = {1, 2, 4, 6, 8, 11};
static const int ltLampCell[3] = {8, 8, 12};
// Weather.java moon 0: the full moon's light and the sky at midnight (as detail.h's yard); ShadeSky's midnight ambient on
// faces turned toward and away from the sun's azimuth and on downward faces (ShadeSky.compute at midnight); the art
// layer's ambient tint at night (ShadeLook.KEYS[0]).
static const float ltMoon[3] = {.050680771f, .051746685f, .059506834f}, ltSkyFill[3] = {.0056085181f, .011722050f, .029728945f};
static const float ltToward[3] = {.00555f, .00948f, .01827f}, ltAway[3] = {.00670f, .01169f, .02350f};
static const float ltGround[3] = {.00642f, .00918f, .01346f}, ltArt[3] = {.52f, .58f, .84f};
static const double ltMoonDir[3] = {0, .8660254, .5};

static float ltCurve(float b) {
	if (b <= 0) return 0;
	float b3 = b * b * b;
	return .76f * b3 * b3 * b3 + .24f * powf(b, 3.2f);
}
static float ltSkyCurve(float s) { return s / (4 - 3 * s); }
static float ltLuma(const float c[3]) { return .2126f * c[0] + .7152f * c[1] + .0722f * c[2]; }
static bool ltOpaque(const GiCell *cells, int n, int x, int y, int z) {
	if (x < 0 || y < 0 || z < 0 || x >= n || y >= n || z >= n) return true;
	return cells[giIndex(x, y, z, n)].albedo[3] == 1;
}
// open: 0 closed, 1 a colonnade (a pillar every other block), 2 no right wall.
static void ltHall(GiCell *cells, int n, float albedo, int open, bool lamp) {
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				memset(c, 0, sizeof *c);
				bool hall = x >= 4 && x <= 12 && y >= 4 && y <= 10 && z >= 2 && z <= 23;
				bool interior = x >= 5 && x <= 11 && y >= 5 && y <= 9 && z >= 3 && z <= 22;
				bool air = interior;
				if (!hall) air = open && (y >= 11 || (x >= 13 && y >= 5));
				if (hall && x == 12 && y >= 5 && y <= 9 && z >= 3 && z <= 22) air = open == 2 || (open == 1 && (z & 1));
				if (!air) {
					float a = hall ? albedo : .4f;
					c->albedo[0] = c->albedo[1] = c->albedo[2] = a;
					c->albedo[3] = 1;
				}
			}
	if (lamp) {
		GiCell *c = cells + giIndex(ltLampCell[0], ltLampCell[1], ltLampCell[2], n);
		c->emission[0] = c->emission[1] = c->emission[2] = 1;
		c->emission[3] = 1;
	}
}
// Vanilla's light levels: block light by flood fill from the lamp (15), sky light 15 down every open column then flooded.
static void ltLevels(const GiCell *cells, int n, const int *lamp, int *block, int *sky) {
	const int dirs[6][3] = {{1,0,0},{-1,0,0},{0,1,0},{0,-1,0},{0,0,1},{0,0,-1}};
	int *queue = malloc((size_t)n * n * n * sizeof(int));
	for (int pass = 0; pass < 2; pass++) {
		int *level = pass ? sky : block, head = 0, tail = 0;
		memset(level, 0, (size_t)n * n * n * sizeof(int));
		if (!pass) {
			if (lamp) { level[giIndex(lamp[0], lamp[1], lamp[2], n)] = 15; queue[tail++] = giIndex(lamp[0], lamp[1], lamp[2], n); }
		} else {
			for (int z = 0; z < n; z++)
				for (int x = 0; x < n; x++)
					for (int y = n - 1; y >= 0 && !ltOpaque(cells, n, x, y, z); y--) {
						level[giIndex(x, y, z, n)] = 15;
						queue[tail++] = giIndex(x, y, z, n);
					}
		}
		while (head < tail) {
			int i = queue[head++], x = i % n, y = (i / n) % n, z = i / (n * n);
			for (int d = 0; d < 6; d++) {
				int a = x + dirs[d][0], b = y + dirs[d][1], c = z + dirs[d][2];
				if (ltOpaque(cells, n, a, b, c)) continue;
				int j = giIndex(a, b, c, n);
				if (level[j] < level[i] - 1) { level[j] = level[i] - 1; queue[tail++] = j; }
			}
		}
	}
	free(queue);
}
// Smooth lighting: the level at point q on the face of solid cell (x, y, z) along axis a (sign s), bilinear between the face's
// corners, each the mean of the open cells in front of it that touch the corner.
static float ltSmooth(const GiCell *cells, int n, const int *level, int x, int y, int z, int a, int s, simd_double3 q) {
	int t1 = (a + 1) % 3, t2 = (a + 2) % 3, front[3] = {x, y, z};
	front[a] += s;
	float corner[2][2];
	for (int i = 0; i < 2; i++)
		for (int j = 0; j < 2; j++) {
			float sum = 0;
			int count = 0;
			for (int k1 = 0; k1 < 2; k1++)
				for (int k2 = 0; k2 < 2; k2++) {
					int c[3] = {front[0], front[1], front[2]};
					c[t1] += i - 1 + k1;
					c[t2] += j - 1 + k2;
					if (ltOpaque(cells, n, c[0], c[1], c[2])) continue;
					sum += level[giIndex(c[0], c[1], c[2], n)];
					count++;
				}
			corner[i][j] = count ? sum / count : level[giIndex(front[0], front[1], front[2], n)];
		}
	double u = q[t1] - floor(q[t1]), v = q[t2] - floor(q[t2]);
	return (float)((1 - u) * ((1 - v) * corner[0][0] + v * corner[0][1]) + u * ((1 - v) * corner[1][0] + v * corner[1][1]));
}
typedef struct {
	int cls, bin;     // -1: not counted
	float torch;      // his block-light term (white torch), times his face term
	float cave;       // the same under his cave look at full strength (mcopt.shade.caveLook=1, no sky light): tint and pool curve
	float night;      // his sky fill and warm fill, times his face term
	float position[3], normal[3];
} LtTexel;
// The author's light for the receiver hit by a camera ray (NULL if none), as composition replaces it.
static bool ltRaster(const GiCell *cells, int n, const int *block, const int *sky, simd_double3 camera, simd_double3 d,
                     LtTexel *t, bool hall) {
	double hitT;
	int face;
	t->cls = t->bin = -1;
	if (!detailMarch(cells, n, camera, d, &hitT, &face)) return false;
	int a = face / 2, s = (face & 1) ? -1 : 1; // stepping up the axis hits the face turned down it
	simd_double3 q = camera + hitT * d;
	int cell[3] = {(int)floor(q.x - (a == 0) * s * 1e-4), (int)floor(q.y - (a == 1) * s * 1e-4), (int)floor(q.z - (a == 2) * s * 1e-4)};
	float nrm[3] = {0, 0, 0};
	nrm[a] = (float)s;
	float b = ltSmooth(cells, n, block, cell[0], cell[1], cell[2], a, s, q) / 15;
	float sl = ltSmooth(cells, n, sky, cell[0], cell[1], cell[2], a, s, q) / 15;
	float face2 = 1 - .06f * fabsf(nrm[0]);
	t->torch = ltCurve(b) * face2;
	// shadeCaveTorchCurve at cave 1 times the luminance of shadeCaveTorchTint's (.76, 1.2, 1.42)
	float pool = b * b * (.4f + .6f * b * b * b) + .12f * b * (1 - b);
	t->cave = fmaxf(ltCurve(b), pool) * (.2126f * .76f + .7152f * 1.2f + .0722f * 1.42f) * face2;
	float g = ltSkyCurve(sl), ambient[3], fill[3];
	double hit;
	int unused;
	simd_double3 o = q + 1e-3 * (simd_double3){nrm[0], nrm[1], nrm[2]};
	float nl = (float)(nrm[0] * ltMoonDir[0] + nrm[1] * ltMoonDir[1] + nrm[2] * ltMoonDir[2]);
	float lit = nl > 0 && !detailMarch(cells, n, o, (simd_double3){ltMoonDir[0], ltMoonDir[1], ltMoonDir[2]}, &hit, &unused) ? 1 : 0;
	float gateX = fminf(fmaxf((sl - .3f) / .5f, 0), 1), gate = gateX * gateX * (3 - 2 * gateX);
	for (int k = 0; k < 3; k++) {
		float side = .5f * (ltToward[k] + ltAway[k]);
		float v = nrm[1] > 0 ? ltSkyFill[k] : nrm[1] < 0 ? ltGround[k] : side;
		ambient[k] = v * g * ltArt[k];
		fill[k] = ltMoon[k] * .06f * (1 - lit * fmaxf(nl, 0)) * g * g * gate;
	}
	t->night = (ltLuma(ambient) + ltLuma(fill)) * face2;
	for (int k = 0; k < 3; k++) { t->position[k] = (float)q[k]; t->normal[k] = nrm[k]; }
	if (!hall) return true;
	// classes: the hall's left wall (+X at x = 5), right wall or pillars (-X), ceiling (-Y at y = 10), floor (+Y at y = 5),
	// end wall (+Z), the ground outside (+Y beyond x = 13)
	int cls = -1;
	if (a == 0 && s > 0 && q.x < 6) cls = 0;
	else if (a == 0 && s < 0 && q.x > 11) cls = 1;
	else if (a == 1 && s < 0 && q.x < 12.5) cls = 2;
	else if (a == 1 && s > 0 && q.x < 12) cls = 3;
	else if (a == 2 && s > 0) cls = 4;
	else if (a == 1 && s > 0) cls = 5;
	double c[3] = {ltLampCell[0] + .5, ltLampCell[1] + .5, ltLampCell[2] + .5};
	double dist = sqrt((q.x - c[0]) * (q.x - c[0]) + (q.y - c[1]) * (q.y - c[1]) + (q.z - c[2]) * (q.z - c[2]));
	int bin = -1;
	for (int k = 0; k < LT_BINS; k++) if (dist >= ltBinEdges[k] && dist < ltBinEdges[k + 1]) bin = k;
	t->cls = cls;
	t->bin = cls >= 0 ? bin : -1;
	return true;
}
// Mean raw luminance per trace texel over `frames` eight-path frames (one jitter period each 32), bounces as given.
static void ltTrace(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, const DetailGuides *gd,
                    int bounces, uint32_t control, const float *sun, const float *sky, int frames, uint32_t seed, double *mean) {
	const size_t texels = (size_t)gd->tw * gd->th;
	double *count = calloc(texels, sizeof(double));
	memset(mean, 0, texels * sizeof(double));
	p.settings = (simd_float4){1, 1, 0, 3};
	p.control = (simd_uint4){8 | control, (uint32_t)bounces, seed, 1};
	for (int f = 0; f < frames; f++) @autoreleasepool {
		p.control.z++;
		detailHeld(s, e, scene, depth, &p, gd, f);
		p.sun = (simd_float4){sun[0], sun[1], sun[2], 0};
		p.sky = (simd_float4){sky[0], sky[1], sky[2], 0};
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "look total resolve");
		p.control.w = 0;
		float *raw = pixels(e, s->raw);
		for (size_t i = 0; i < texels; i++)
			if (raw[4 * i + 3] >= .5f) { mean[i] += speckLuma(raw + 4 * i) / .5; count[i]++; } // the guides' albedo is .5
		free(raw);
	}
	for (size_t i = 0; i < texels; i++) mean[i] = count[i] ? mean[i] / count[i] : 0;
	free(count);
}
static void ltReach(GiPixelParams *p, float strength) {
	// look.reach's nine floats (lookreach.h, GiLampReach): strength, unit power, no cave
	const float v[9] = {strength, 1, 0, .12f, .76f, 1.2f, 1.42f, .4f, 0};
	for (int k = 0; k < 9; k++) p->moverBounds[k].w = strength > 0 ? v[k] : 0;
}
// The parts of one scene, per trace texel.
enum { LT_D, LT_B1, LT_B2, LT_B3, LT_SKY, LT_MOON, LT_PARTS };
static void ltTable(const char *scene, const LtTexel *tx, double *const parts[LT_PARTS], const uint8_t *interior, size_t texels,
                    bool night) {
	for (int cls = 0; cls < LT_CLASSES; cls++)
		for (int bin = 0; bin < LT_BINS; bin++) {
			double his = 0, hisNight = 0, hisCave = 0, sum[LT_PARTS] = {0};
			int count = 0;
			for (size_t i = 0; i < texels; i++) {
				if (!interior[i] || tx[i].cls != cls || tx[i].bin != bin) continue;
				count++;
				his += tx[i].torch;
				hisCave += tx[i].cave;
				hisNight += tx[i].night;
				for (int k = 0; k < LT_PARTS; k++) sum[k] += parts[k] ? parts[k][i] : 0;
			}
			if (count < 8) continue;
			double H = fmax(his, 1e-12);
			printf("LOOK_TOTAL %-20s %-7s d=%4.1f-%-4.1f n=%4d his: torch=%.5f night=%.5f | lamp/his: D=%.3f +B1=%.3f +B2=%.3f +B3=%.3f",
			       scene, ltClassNames[cls], ltBinEdges[bin], ltBinEdges[bin + 1], count, his / count, hisNight / count,
			       sum[LT_D] / H, sum[LT_B1] / H, sum[LT_B2] / H, sum[LT_B3] / H);
			if (!night) printf(" | his cave look: %.5f, the game's over it %.3f", hisCave / count, sum[LT_B2] / fmax(hisCave, 1e-12));
			if (night)
				printf(" | night: S=%.5f M=%.5f (S+M)/his=%.2f | total traced/his=%.3f",
				       sum[LT_SKY] / count, sum[LT_MOON] / count, (sum[LT_SKY] + sum[LT_MOON]) / fmax(hisNight, 1e-12),
				       (sum[LT_B2] + sum[LT_SKY] + sum[LT_MOON]) / fmax(his + hisNight, 1e-12));
			printf("\n");
		}
}
static void ltScene(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                    GiParams *gp, float albedo, int open, int frames, uint32_t control) {
	const int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	static const char *const openNames[3] = {"closed", "half", "open"};
	char name[64];
	snprintf(name, sizeof name, "albedo=%.1f %s", albedo, openNames[open]);
	static const float zero[3] = {0, 0, 0};
	DetailScene sc = {"hall", -1, {8.5, 7.2, 21.5}, 0, 0, {ltMoon[0], ltMoon[1], ltMoon[2], 0}, {ltSkyFill[0], ltSkyFill[1], ltSkyFill[2], 0},
	                  {(float)ltMoonDir[0], (float)ltMoonDir[1], (float)ltMoonDir[2], 0}};
	ltHall(cells, n, albedo, open, true);
	int *block = malloc((size_t)n * n * n * sizeof(int)), *sky = malloc((size_t)n * n * n * sizeof(int));
	ltLevels(cells, n, ltLampCell, block, sky);
	for (int i = 0; i < n * n * n; i++) if (cells[i].albedo[3] != 1) cells[i].sky[0] = sky[i] / 15.f;
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) { params.dir[k] = sc.lightDir[k]; params.sun[k] = sc.sun[k]; params.sky[k] = sc.sky[k]; }
	publish(g, cells, &params);
	DetailGuides gd = detailGuides(s, w, h, cells, n, &sc);
	const size_t texels = (size_t)gd.tw * gd.th;
	LtTexel *tx = calloc(texels, sizeof(LtTexel));
	simd_float4x4 inverse = simd_inverse(simd_mul(gd.base, detailView(sc.yaw, sc.pitch)));
	for (int ty = 0; ty < gd.th; ty++)
		for (int tw = 0; tw < gd.tw; tw++) {
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (tw + .5f) / gd.tw - 1, 2 * (ty + .5f) / gd.th - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			ltRaster(cells, n, block, sky, sc.camera, d, tx + tw + ty * gd.tw, true);
		}
	double *parts[LT_PARTS] = {0};
	for (int k = 0; k < LT_PARTS; k++) parts[k] = calloc(texels, sizeof(double));
	for (int b = 1; b <= 3; b++) ltTrace(s, g, e, scene, depth, p, &gd, b, control, zero, zero, frames, 91000 + 100 * b, parts[b]);
	for (int i = 0; i < n * n * n; i++) cells[i].albedo[0] = cells[i].albedo[1] = cells[i].albedo[2] = 0; // direct light alone
	publish(g, cells, &params);
	ltTrace(s, g, e, scene, depth, p, &gd, 1, control, zero, zero, frames, 91000, parts[LT_D]);
	if (open) {
		ltHall(cells, n, albedo, open, false);
		for (int i = 0; i < n * n * n; i++) if (cells[i].albedo[3] != 1) cells[i].sky[0] = sky[i] / 15.f;
		publish(g, cells, &params);
		ltTrace(s, g, e, scene, depth, p, &gd, 2, control, zero, ltSkyFill, frames, 92000, parts[LT_SKY]);
		ltTrace(s, g, e, scene, depth, p, &gd, 2, control, ltMoon, zero, frames, 93000, parts[LT_MOON]);
	}
	ltTable(name, tx, parts, gd.interior, texels, open != 0);
	for (int k = 0; k < LT_PARTS; k++) free(parts[k]);
	free(tx); free(block); free(sky);
	detailGuidesFree(&gd);
}
// detail.h's moonlit yard: the sky and the moon's bounce on open ground at night against his sky fill and warm fill.
static void ltYard(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp, int frames, uint32_t control) {
	const int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	const DetailScene *sc = &detailScenes[1];
	static const float zero[3] = {0, 0, 0};
	detailPublish(g, cells, gp, sc, false);
	int *block = malloc((size_t)n * n * n * sizeof(int)), *sky = malloc((size_t)n * n * n * sizeof(int));
	ltLevels(cells, n, NULL, block, sky);
	DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
	const size_t texels = (size_t)gd.tw * gd.th;
	LtTexel *tx = calloc(texels, sizeof(LtTexel));
	simd_float4x4 inverse = simd_inverse(simd_mul(gd.base, detailView(sc->yaw, sc->pitch)));
	for (int ty = 0; ty < gd.th; ty++)
		for (int tw = 0; tw < gd.tw; tw++) {
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (tw + .5f) / gd.tw - 1, 2 * (ty + .5f) / gd.th - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			ltRaster(cells, n, block, sky, sc->camera, d, tx + tw + ty * gd.tw, false);
		}
	double *skyLight = calloc(texels, sizeof(double)), *moonLight = calloc(texels, sizeof(double));
	ltTrace(s, g, e, scene, depth, p, &gd, 2, control, zero, ltSkyFill, frames, 94000, skyLight);
	ltTrace(s, g, e, scene, depth, p, &gd, 2, control, ltMoon, zero, frames, 95000, moonLight);
	// classes by the face: ground (+Y), walls turned toward the moon (+Z), walls turned away or aside, undersides
	const char *names[4] = {"up", "toward moon", "aside or away", "down"};
	for (int cls = 0; cls < 4; cls++) {
		double his = 0, sk = 0, mo = 0;
		int count = 0;
		for (size_t i = 0; i < texels; i++) {
			if (!gd.interior[i] || tx[i].night <= 0) continue;
			const float *nrm = tx[i].normal;
			int c = nrm[1] > 0 ? 0 : nrm[1] < 0 ? 3 : nrm[2] > 0 ? 1 : 2;
			if (c != cls) continue;
			count++; his += tx[i].night; sk += skyLight[i]; mo += moonLight[i];
		}
		if (count < 8) continue;
		printf("LOOK_TOTAL yard %-14s n=%5d his sky+fill=%.5f traced sky=%.5f moon bounce=%.5f  sky/his=%.2f (sky+moon)/his=%.2f\n",
		       names[cls], count, his / count, sk / count, mo / count, sk / fmax(his, 1e-12), (sk + mo) / fmax(his, 1e-12));
	}
	free(skyLight); free(moonLight); free(tx); free(block); free(sky);
	detailGuidesFree(&gd);
}
// The switch through composition: the guides, the author's light as the raster's replaced term (the guides' albedo .5
// times his light) and a scene colour equal to it, so the composed colour is the traced light that replaces it; the compute
// filter settled over `settle` frames, then the composed light averaged over `frames`, with the switch off (no floats),
// at 0 with the rest set, and on (lampTotal, the ceiling k = LT_K over his light). Per class and distance the composed
// light over his. Returns, through *violated, how many wall bins from 2 to 8 blocks fall outside the band without the switch.
static const float LT_K = 1.3f, LT_FLOOR = .0005f, LT_LOW = .8f, LT_HIGH = 1.3f;
static void ltTotal(GiPixelParams *p, float k, float strength, float floor) {
	p->moverBounds[93].w = k; p->moverBounds[94].w = strength; p->moverBounds[95].w = floor;
}
static void ltCompose(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                      GiParams *gp, float albedo, int open, int settle, int frames, int *violated, uint64_t *hashes) {
	const int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	static const char *const openNames[3] = {"closed", "half", "open"};
	DetailScene sc = {"hall", -1, {8.5, 7.2, 21.5}, 0, 0, {ltMoon[0], ltMoon[1], ltMoon[2], 0}, {ltSkyFill[0], ltSkyFill[1], ltSkyFill[2], 0},
	                  {(float)ltMoonDir[0], (float)ltMoonDir[1], (float)ltMoonDir[2], 0}};
	ltHall(cells, n, albedo, open, true);
	int *block = malloc((size_t)n * n * n * sizeof(int)), *sky = malloc((size_t)n * n * n * sizeof(int));
	ltLevels(cells, n, ltLampCell, block, sky);
	for (int i = 0; i < n * n * n; i++) if (cells[i].albedo[3] != 1) cells[i].sky[0] = sky[i] / 15.f;
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) { params.dir[k] = sc.lightDir[k]; params.sun[k] = sc.sun[k]; params.sky[k] = sc.sky[k]; }
	publish(g, cells, &params);
	DetailGuides gd = {.w = w, .h = h, .n = n, .cells = cells, .scene = &sc, .base = detailProjection(w, h)};
	simd_float4x4 view = detailView(sc.yaw, sc.pitch), viewProj = simd_mul(gd.base, view), inverse = simd_inverse(viewProj);
	const size_t count = (size_t)w * h;
	_Float16 *material = malloc(count * 8), *replaced = malloc(count * 8);
	float *z = malloc(count * 4);
	uint32_t *keys = malloc(count * 4);
	detailRaster(&gd, viewProj, material, z, keys);
	LtTexel *px = calloc(count, sizeof(LtTexel));
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			size_t i = (size_t)x + (size_t)y * w;
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (x + .5f) / w - 1, 2 * (y + .5f) / h - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			ltRaster(cells, n, block, sky, sc.camera, d, px + i, true);
			float his = .5f * (px[i].torch + px[i].night);
			replaced[4 * i] = replaced[4 * i + 1] = replaced[4 * i + 2] = his;
			replaced[4 * i + 3] = 0;
			// a pixel counts when it and its eight neighbours lie on one block plane
			bool same = keys[i] != 0 && x > 0 && y > 0 && x + 1 < w && y + 1 < h;
			for (int dy = -1; dy <= 1 && same; dy++) for (int dx = -1; dx <= 1 && same; dx++) same = keys[i + dx + dy * w] == keys[i];
			if (!same) px[i].cls = -1;
		}
	_Float16 *base = malloc(count * 8);
	for (size_t i = 0; i < count; i++) { for (int c = 0; c < 3; c++) base[4 * i + c] = replaced[4 * i + c]; base[4 * i + 3] = 1; }
	// three runs on the same seeds: off, at 0 with the rest set, on
	double *sum[3];
	float *lastOff = NULL;
	int changedBelow = 0;
	for (int run = 0; run < 3; run++) {
		sum[run] = calloc(count, sizeof(double));
		detailCamera(&p, &sc, gd.base, view, viewProj);
		p.settings = (simd_float4){1, 0, 2, 3};
		p.control = (simd_uint4){4, 2, 97000, 1};
		ltTotal(&p, run == 2 ? LT_K : 0, run ? 1 : 0, run ? LT_FLOOR : 0);
		uint64_t hash = 1469598103934665603ull;
		for (int f = 0; f < settle + frames; f++) @autoreleasepool {
			p.control.z++;
			filterUpload(e, s->material, material, 8);
			filterUpload(e, s->rasterDepth, z, 4);
			filterUpload(e, depth, z, 4);
			filterUpload(e, scene, base, 8);
			filterUpload(e, s->replaced, replaced, 8);
			check(mc_gipixel_resolve(s, g, e, scene, depth, &p) >= 1, "look total composition");
			p.control.w = 0;
			if (f < settle) continue;
			float *out = pixels(e, scene);
			const unsigned char *bytes = (const unsigned char *)out;
			for (size_t i = 0; i < count * 16; i++) hash = (hash ^ bytes[i]) * 1099511628211ull;
			for (size_t i = 0; i < count; i++) sum[run][i] += speckLuma(out + 4 * i) / frames;
			if (run == 0) {
				if (f == settle) { free(lastOff); lastOff = malloc(count * 4 * frames * sizeof(float)); }
				memcpy(lastOff + (size_t)(f - settle) * count * 4, out, count * 4 * sizeof(float));
			} else if (run == 2) {
				// below three quarters of the ceiling (the knee) the composed light is the switch off's, bit for bit
				const float *off = lastOff + (size_t)(f - settle) * count * 4;
				for (size_t i = 0; i < count; i++) {
					float ceiling = fmaxf(LT_K * (float)replaced[4 * i], LT_FLOOR * .5f);
					if (speckLuma(off + 4 * i) < .7f * ceiling && memcmp(off + 4 * i, out + 4 * i, 12)) changedBelow++;
				}
			}
			free(out);
		}
		hashes[run] = hash;
	}
	free(lastOff);
	printf("LOOK_TOTAL compose albedo=%.1f %-6s hash off %016llx at 0 %016llx on %016llx, pixels changed below the knee %d\n", albedo,
	       openNames[open], (unsigned long long)hashes[0], (unsigned long long)hashes[1], (unsigned long long)hashes[2], changedBelow);
	check(hashes[1] == hashes[0], "with lampTotal's ceiling at 0 the composed frames are those without its floats");
	check(changedBelow == 0, "below the knee of lampTotal's ceiling the composed light is unchanged");
	for (int cls = 0; cls < LT_CLASSES; cls++)
		for (int bin = 0; bin < LT_BINS; bin++) {
			double his = 0, off = 0, on = 0;
			int counted = 0;
			for (size_t i = 0; i < count; i++) {
				if (px[i].cls != cls || px[i].bin != bin) continue;
				counted++; his += replaced[4 * i]; off += sum[0][i]; on += sum[2][i];
			}
			if (counted < 50) continue;
			double rOff = off / fmax(his, 1e-12), rOn = on / fmax(his, 1e-12);
			bool wall = (cls == 0 || cls == 1) && bin >= 1 && bin <= 3;
			printf("LOOK_TOTAL compose albedo=%.1f %-6s %-7s d=%4.1f-%-4.1f n=%5d traced/his off=%.3f on=%.3f%s\n", albedo, openNames[open],
			       ltClassNames[cls], ltBinEdges[bin], ltBinEdges[bin + 1], counted, rOff, rOn, wall ? "  (band)" : "");
			if (!wall) continue;
			if (rOff < LT_LOW || rOff > LT_HIGH) (*violated)++;
			// within the band, or where the trace alone is darker than it (dark walls), as dark as without the switch
			check(rOn <= LT_HIGH && rOn >= fmin(LT_LOW, rOff) - 1e-6, "with lampTotal the walls 2 to 8 blocks from the lamp stay within 0.8 to 1.3 of the author's light");
		}
	for (int run = 0; run < 3; run++) free(sum[run]);
	free(material); free(replaced); free(base); free(z); free(keys); free(px); free(block); free(sky);
}
// look.lampPower's cave part through composition: the closed hall (albedo .4, no sky anywhere inside) composed with the cave
// floats at his full cave look against without them, on the same seeds: the composed light over it is the gain, pixel by
// pixel. Returns the mean of that ratio's luminance over the hall's faces.
static double lpCaveCompose(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                            GiParams *gp, float gain, int *mismatched) {
	const int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	DetailScene sc = {"hall", -1, {8.5, 7.2, 21.5}, 0, 0, {0, 0, 0, 0}, {0, 0, 0, 0}, {0, 1, 0, 0}};
	ltHall(cells, n, .4f, 0, true);
	GiParams params = *gp;
	publish(g, cells, &params);
	DetailGuides gd = {.w = w, .h = h, .n = n, .cells = cells, .scene = &sc, .base = detailProjection(w, h)};
	simd_float4x4 view = detailView(sc.yaw, sc.pitch), viewProj = simd_mul(gd.base, view);
	const size_t count = (size_t)w * h;
	_Float16 *material = malloc(count * 8), *replaced = calloc(count, 8), *base = malloc(count * 8);
	float *z = malloc(count * 4);
	uint32_t *keys = malloc(count * 4);
	detailRaster(&gd, viewProj, material, z, keys);
	for (size_t i = 0; i < count; i++) { for (int c = 0; c < 3; c++) base[4 * i + c] = 0; base[4 * i + 3] = 1; }
	double *sum[2];
	for (int run = 0; run < 2; run++) {
		sum[run] = calloc(count, sizeof(double));
		detailCamera(&p, &sc, gd.base, view, viewProj);
		p.settings = (simd_float4){1, 0, 2, 3};
		p.control = (simd_uint4){4, 2, 97500, 1};
		p.moverBounds[87].w = run ? 1 : 0;
		for (int k = 0; k < 3; k++) p.moverBounds[88 + k].w = run ? gain : 0;
		for (int f = 0; f < 24; f++) @autoreleasepool {
			p.control.z++;
			filterUpload(e, s->material, material, 8);
			filterUpload(e, s->rasterDepth, z, 4);
			filterUpload(e, depth, z, 4);
			filterUpload(e, scene, base, 8);
			filterUpload(e, s->replaced, replaced, 8);
			check(mc_gipixel_resolve(s, g, e, scene, depth, &p) >= 1, "look.lampPower cave composition");
			p.control.w = 0;
			if (f < 16) continue;
			float *out = pixels(e, scene);
			for (size_t i = 0; i < count; i++) sum[run][i] += speckLuma(out + 4 * i);
			free(out);
		}
	}
	double ratio = 0;
	int counted = 0;
	*mismatched = 0;
	for (size_t i = 0; i < count; i++) {
		if (!keys[i] || !(sum[0][i] > 1e-6)) continue;
		double r = sum[1][i] / sum[0][i];
		ratio += r; counted++;
		if (fabs(r - gain) > 2e-3 * gain) (*mismatched)++;
	}
	for (int run = 0; run < 2; run++) free(sum[run]);
	free(material); free(replaced); free(base); free(z); free(keys);
	return ratio / fmax(counted, 1);
}
static void lpTest(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp, const char *shaders, int frames);
static void lookTotalTest(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                          GiParams *gp, const char *shaders) {
	const int frames = getenv("GI_LOOK_TOTAL_FRAMES") ? atoi(getenv("GI_LOOK_TOTAL_FRAMES")) : 32;
	const uint32_t control = getenv("GI_LOOK_TOTAL_CONTROL") ? (uint32_t)strtoul(getenv("GI_LOOK_TOTAL_CONTROL"), NULL, 0) : 0;
	p.environment = (simd_float4){0};
	ltReach(&p, getenv("GI_LOOK_TOTAL_REACH") ? (float)atof(getenv("GI_LOOK_TOTAL_REACH")) : 0);
	float albedos[8] = {.2f, .4f, .6f, .8f};
	int na = 4, opens[3] = {0, 1, 2}, no = 3;
	if (getenv("GI_LOOK_TOTAL_ALBEDO")) {
		na = 0;
		for (char *t = strdup(getenv("GI_LOOK_TOTAL_ALBEDO")), *x = strtok(t, " ,"); x && na < 8; x = strtok(NULL, " ,")) albedos[na++] = (float)atof(x);
	}
	if (getenv("GI_LOOK_TOTAL_OPEN")) {
		no = 0;
		for (char *t = strdup(getenv("GI_LOOK_TOTAL_OPEN")), *x = strtok(t, " ,"); x && no < 3; x = strtok(NULL, " ,")) opens[no++] = atoi(x);
	}
	if (getenv("GI_LOOK_TOTAL_PHYSICAL")) { lpTest(s, g, e, scene, depth, p, cells, gp, shaders, frames); return; }
	if (getenv("GI_LOOK_TOTAL_PARTS")) {
		for (int a = 0; a < na; a++)
			for (int o = 0; o < no; o++) ltScene(s, g, e, scene, depth, p, cells, gp, albedos[a], opens[o], frames, control);
		if (getenv("GI_LOOK_TOTAL_YARD")) ltYard(s, g, e, scene, depth, p, cells, gp, frames, control);
		return;
	}
	int violated = 0;
	uint64_t hashes[3], all = 1469598103934665603ull;
	for (int a = 0; a < na; a++)
		for (int o = 0; o < no; o++) {
			ltCompose(s, g, e, scene, depth, p, cells, gp, albedos[a], opens[o], 48, 16, &violated, hashes);
			all = (all ^ hashes[0]) * 1099511628211ull;
		}
	printf("LOOK_TOTAL compose: %d wall bins outside %.1f to %.1f of his light without the switch; frames off hash %016llx\n", violated,
	       LT_LOW, LT_HIGH, (unsigned long long)all);
	if (na == 4 && no == 3) check(violated > 0, "without lampTotal pale walls run above 1.3 of the author's light");
}

// ---- GI_LOOK_TOTAL_PHYSICAL=1: the physical formulation (PTGI_ISOLATION.md, look.lampPower, look.bounceAlbedo, look.nightSky)
// Lamp power from a total-energy match: in the reference room (LP_REF: 7 wide, 5 high, 9 long inside, the lamp hanging 1.5
// blocks under the middle of the ceiling, every face of reflectance LP_REF_RHO) a level-L lamp's room-averaged light, direct
// plus the two bounces the game traces, equals his room average (area-weighted over every face: his curve of vanilla's
// flood-filled level, his face term). In a closed room of uniform reflectance rho the area-weighted mean of each bounce is
// rho times the one before, so the trace's room average is 4 pi I (1 + rho + rho^2) / A for a lamp of intensity I and
// surface area A; I per unit emission is fitted to the trace's direct light (cos / d^2) in the closed hall. That gives each
// level's power over a level-15 lamp's today, GiLampLight.MATCH, which the check reads from the Java source and recomputes.
// Then the grid: today's trace, and the formulation (that power, the bounce reflectance rule, the night sky as his source),
// beside his raster light, per class and distance, room averages, the contrast between the ceiling beside the lamp and the
// walls 6 to 8 blocks away, and the same after his exposure meter and tone curve (lpDisplay). The assertions are on physical
// consistency and on the intent, not on his numbers (README.md).
static const float LP_REF_RHO = .45f, LP_TORCH_LUMA = 1.9906f; // the default torch (3.8, 1.62, .38): its luminance
static const int LP_REF[3] = {7, 5, 9};
// the rule's ceiling and width when on (ShadePixelGi's defaults), and the night tint (ltArt) as look.nightSky applies it
// GI_LOOK_TOTAL_CEILING=<c> tries another ceiling (the growth and energy checks follow it)
static float LP_CEILING = .7f, LP_WIDTH = .2f;
static float lpRule(float a, float ceiling, float width) {
	if (!(ceiling > 0)) return a;
	float knee = ceiling - width;
	return a <= knee ? a : ceiling - width * expf((knee - a) / width);
}
static void lpBounce(GiPixelParams *p, float ceiling, float width) { p->moverBounds[91].w = ceiling; p->moverBounds[92].w = width; }
// GiLampLight.MATCH from the Java source: 16 floats, then GiLampLight.CAVE.
static bool lpJavaMatch(const char *shaders, float *match) {
	char path[2048];
	snprintf(path, sizeof path, "%s/../../../java/mcopt/metal/shade/light/GiLampLight.java", shaders);
	FILE *f = fopen(path, "rb");
	if (!f) return false;
	static char text[1 << 16];
	size_t got = fread(text, 1, sizeof text - 1, f);
	fclose(f);
	text[got] = 0;
	char *at = strstr(text, "MATCH = {");
	if (!at) return false;
	at += 9;
	for (int k = 0; k < 16; k++) {
		char *end;
		match[k] = strtof(at, &end);
		if (end == at) return false;
		at = end;
		while (*at == 'f' || *at == ',' || *at == ' ' || *at == '\n' || *at == '\t') at++;
	}
	char *cave = strstr(text, "CAVE = ");
	if (!cave) return false;
	match[16] = strtof(cave + 7, NULL);
	return true;
}
// His area-weighted room average for a level-L lamp in the reference room (every face of the box, 4x4 points a face).
static double lpHisRoom(GiCell *cells, int n, int level, bool cave) {
	const int x0 = 5, y0 = 5, z0 = 3, x1 = x0 + LP_REF[0] - 1, y1 = y0 + LP_REF[1] - 1, z1 = z0 + LP_REF[2] - 1;
	const int lamp[3] = {x0 + LP_REF[0] / 2, y1 - 1, z0 + LP_REF[2] / 2};
	for (int z = 0; z < n; z++) for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
		GiCell *c = cells + giIndex(x, y, z, n);
		memset(c, 0, sizeof *c);
		if (!(x >= x0 && x <= x1 && y >= y0 && y <= y1 && z >= z0 && z <= z1)) { c->albedo[0] = c->albedo[1] = c->albedo[2] = LP_REF_RHO; c->albedo[3] = 1; }
	}
	int *block = malloc((size_t)n * n * n * sizeof(int)), *sky = malloc((size_t)n * n * n * sizeof(int));
	ltLevels(cells, n, lamp, block, sky);
	for (int i = 0; i < n * n * n; i++) block[i] = block[i] - (15 - level) > 0 ? block[i] - (15 - level) : 0; // one source: 15 - d
	const int dirs[6][3] = {{1,0,0},{-1,0,0},{0,1,0},{0,-1,0},{0,0,1},{0,0,-1}};
	double sum = 0;
	long count = 0;
	for (int z = z0 - 1; z <= z1 + 1; z++) for (int y = y0 - 1; y <= y1 + 1; y++) for (int x = x0 - 1; x <= x1 + 1; x++) {
		if (!ltOpaque(cells, n, x, y, z)) continue;
		for (int d = 0; d < 6; d++) {
			int a = d / 2, s = dirs[d][a];
			if (ltOpaque(cells, n, x + dirs[d][0], y + dirs[d][1], z + dirs[d][2])) continue;
			int t1 = (a + 1) % 3, t2 = (a + 2) % 3, cell[3] = {x, y, z};
			for (int u = 0; u < 4; u++) for (int v = 0; v < 4; v++) {
				double q[3] = {x, y, z};
				q[a] += s > 0 ? 1 : 0;
				q[t1] = cell[t1] + (u + .5) / 4;
				q[t2] = cell[t2] + (v + .5) / 4;
				float b = ltSmooth(cells, n, block, x, y, z, a, s, (simd_double3){q[0], q[1], q[2]}) / 15;
				// his cave look at full strength: the pool curve in his cave tint (shadeCaveTorchCurve, shadeCaveTorchTint)
				float pool = b * b * (.4f + .6f * b * b * b) + .12f * b * (1 - b);
				float his = cave ? fmaxf(ltCurve(b), pool) * (.2126f * .76f + .7152f * 1.2f + .0722f * 1.42f) : ltCurve(b);
				sum += his * (1 - .06f * (a == 0));
				count++;
			}
		}
	}
	free(block); free(sky);
	return sum / count;
}
// What the player sees: his exposure meter (shade_post.metal shade_exposure: a centre-weighted histogram of log2 luminance,
// the mean of the 40th to 92nd percentiles, target = lambda (log2 .30 - mean) + (1 - lambda) logRef within logRef - 1.75 and
// logRef + up), at equilibrium, epic look (lambda .55), a room without sky at the eye (logRef = log2 1.6, the reference
// exposure's cap; up = .95 EV, his cave and sealed-room limit, .6 at night with the sky open), then his tone curve at night
// (Lottes through (.18, .2) and (12, 1), contrast 1.05 x 1.42, shoulder .92) and the sRGB encoding: display values 0 to 1.
// Grade matrices, bloom and the Purkinje shift are left out. Scene luminance = the visible albedo x the light x the torch's
// luminance (the fixture's lamp is a white torch of luminance 1). Returns the exposure.
static float lpLottes(float x) {
	const double a = 1.05 * 1.42, d = .92, white = 12, mid = .18, out = .2;
	double wa = pow(white, a), ma = pow(mid, a), wad = pow(white, a * d), mad = pow(mid, a * d);
	double b = (wa - ma / out) / (wad - mad), beta = ma / out - mad * b;
	double xa = pow(fmax(x, 1e-9), a);
	return (float)fmin(xa / (pow(fmax(x, 1e-9), a * d) * b + beta), 1);
}
static float lpSrgb(float v) { return v <= .0031308f ? 12.92f * v : 1.055f * powf(v, 1 / 2.4f) - .055f; }
static float lpExposure(const double *luminance, const uint8_t *valid, int tw, int th, float up) {
	enum { BINS = 64 };
	double bins[BINS] = {0}, total = 0;
	for (int y = 0; y < th; y++) for (int x = 0; x < tw; x++) {
		size_t i = (size_t)x + (size_t)y * tw;
		if (!valid[i]) continue;
		double l = log2(fmax(luminance[i], 1e-7)), t = (l + 14) / 22;
		int bin = (int)fmin(fmax(t * 64, 0), 63);
		double rx = (x + .5) / tw - .5, ry = (y + .5) / th - .5, w = exp(-(rx * rx + ry * ry) / .3);
		bins[bin] += w; total += w;
	}
	double lo = total * .4, hi = total * .92, acc = 0, sum = 0, wsum = 0;
	for (int i = 0; i < BINS; i++) {
		double a = fmax(lo - acc, 0), b = fmin(hi - acc, bins[i]), take = fmax(b - a, 0);
		sum += take * (-14 + (i + .5) / 64 * 22); wsum += take; acc += bins[i];
	}
	double mean = wsum > 0 ? sum / wsum : 0, logRef = log2(1.6), target = .55 * (log2(.30) - mean) + .45 * logRef;
	target = fmin(fmax(target, logRef - 1.75), logRef + up);
	return (float)exp2(target);
}
static float lpDisplay(double luminance, float exposure) { return lpSrgb(lpLottes((float)(luminance * exposure))); }
typedef struct { double his, today, phys, hisShown, todayShown, physShown; int count; } LpBin;
typedef struct { double room[3], near[3], far[3], shownRoom[3], shownNear[3], shownFar[3], exposure[3], hisCave; } LpSummary;
// One hall: today (emission 1, no rule, the atmosphere's fill) against the formulation (emission match15, the rule, the
// night sky as his source), the raw eight-path means over `frames`.
static LpSummary lpScene(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                         GiParams *gp, float albedo, int open, int frames, float match15, double *consistency, bool *offExact) {
	const int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	static const char *const openNames[3] = {"closed", "half", "open"};
	static const float zero[3] = {0, 0, 0};
	DetailScene sc = {"hall", -1, {8.5, 7.2, 21.5}, 0, 0, {ltMoon[0], ltMoon[1], ltMoon[2], 0}, {ltSkyFill[0], ltSkyFill[1], ltSkyFill[2], 0},
	                  {(float)ltMoonDir[0], (float)ltMoonDir[1], (float)ltMoonDir[2], 0}};
	ltHall(cells, n, albedo, open, true);
	int *block = malloc((size_t)n * n * n * sizeof(int)), *sky = malloc((size_t)n * n * n * sizeof(int));
	ltLevels(cells, n, ltLampCell, block, sky);
	for (int i = 0; i < n * n * n; i++) if (cells[i].albedo[3] != 1) cells[i].sky[0] = sky[i] / 15.f;
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) { params.dir[k] = sc.lightDir[k]; params.sun[k] = sc.sun[k]; params.sky[k] = sc.sky[k]; }
	publish(g, cells, &params);
	DetailGuides gd = detailGuides(s, w, h, cells, n, &sc);
	const size_t texels = (size_t)gd.tw * gd.th;
	LtTexel *tx = calloc(texels, sizeof(LtTexel));
	uint8_t *valid = calloc(texels, 1);
	simd_float4x4 inverse = simd_inverse(simd_mul(gd.base, detailView(sc.yaw, sc.pitch)));
	for (int ty = 0; ty < gd.th; ty++)
		for (int tw = 0; tw < gd.tw; tw++) {
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (tw + .5f) / gd.tw - 1, 2 * (ty + .5f) / gd.th - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			valid[tw + ty * gd.tw] = ltRaster(cells, n, block, sky, sc.camera, d, tx + tw + ty * gd.tw, true) && gd.interior[tw + ty * gd.tw];
		}
	enum { T0, T1, S0, S1, M0, M1, TOFF, TX, PARTS };
	double *part[PARTS] = {0};
	for (int k = 0; k < PARTS; k++) part[k] = calloc(texels, sizeof(double));
	GiPixelParams rule = p;
	lpBounce(&rule, LP_CEILING, LP_WIDTH);
	ltTrace(s, g, e, scene, depth, p, &gd, 2, 0, zero, zero, frames, 96000, part[T0]);
	ltTrace(s, g, e, scene, depth, rule, &gd, 2, 0, zero, zero, frames, 96000, part[T1]);
	if (offExact) {
		// the rule's floats with a ceiling of 0: today's frames
		GiPixelParams off = p;
		lpBounce(&off, 0, LP_WIDTH);
		ltTrace(s, g, e, scene, depth, off, &gd, 2, 0, zero, zero, frames, 96000, part[TOFF]);
		*offExact = !memcmp(part[TOFF], part[T0], texels * sizeof(double));
	}
	if (consistency) {
		// energy: the rule acts as the reflectance lpRule(albedo) itself (cells of that albedo, no rule), lamp at its power
		for (int i = 0; i < n * n * n; i++) if (cells[i].albedo[3] == 1) {
			float a = cells[i].albedo[0] == albedo ? lpRule(albedo, LP_CEILING, LP_WIDTH) : cells[i].albedo[0];
			cells[i].albedo[0] = cells[i].albedo[1] = cells[i].albedo[2] = a;
		}
		publish(g, cells, &params);
		ltTrace(s, g, e, scene, depth, p, &gd, 2, 0, zero, zero, frames, 96000, part[TX]);
		ltHall(cells, n, albedo, open, true);
		for (int i = 0; i < n * n * n; i++) if (cells[i].albedo[3] != 1) cells[i].sky[0] = sky[i] / 15.f;
		publish(g, cells, &params);
		double a = 0, b = 0;
		for (size_t i = 0; i < texels; i++) if (valid[i]) { a += part[T1][i]; b += part[TX][i]; }
		*consistency = a / fmax(b, 1e-20);
	}
	for (size_t i = 0; i < texels; i++) part[T1][i] *= match15; // emission is linear: the lamp at its matched power
	if (open) {
		ltHall(cells, n, albedo, open, false);
		for (int i = 0; i < n * n * n; i++) if (cells[i].albedo[3] != 1) cells[i].sky[0] = sky[i] / 15.f;
		publish(g, cells, &params);
		const float tinted[3] = {ltSkyFill[0] * ltArt[0], ltSkyFill[1] * ltArt[1], ltSkyFill[2] * ltArt[2]};
		ltTrace(s, g, e, scene, depth, p, &gd, 2, 0, zero, ltSkyFill, frames, 92000, part[S0]);
		ltTrace(s, g, e, scene, depth, rule, &gd, 2, 0, zero, tinted, frames, 92000, part[S1]);
		ltTrace(s, g, e, scene, depth, p, &gd, 2, 0, ltMoon, zero, frames, 93000, part[M0]);
		ltTrace(s, g, e, scene, depth, rule, &gd, 2, 0, ltMoon, zero, frames, 93000, part[M1]);
	}
	// what the player sees: each picture metered on its own (the visible albedo: the hall's, .4 outside)
	double *lum[3];
	for (int k = 0; k < 3; k++) lum[k] = calloc(texels, sizeof(double));
	for (size_t i = 0; i < texels; i++) {
		if (!valid[i]) continue;
		double vis = (tx[i].cls >= 0 && tx[i].cls <= 4) ? albedo : .4;
		lum[0][i] = vis * (tx[i].torch + tx[i].night) * LP_TORCH_LUMA;
		lum[1][i] = vis * (part[T0][i] + part[S0][i] + part[M0][i]) * LP_TORCH_LUMA;
		lum[2][i] = vis * (part[T1][i] + part[S1][i] + part[M1][i]) * LP_TORCH_LUMA;
	}
	LpSummary sum = {0};
	float exposure[3];
	for (int k = 0; k < 3; k++) sum.exposure[k] = exposure[k] = lpExposure(lum[k], valid, gd.tw, gd.th, open ? .6f : .95f);
	char name[64];
	snprintf(name, sizeof name, "albedo=%.1f %s", albedo, openNames[open]);
	int roomCount = 0, nearCount = 0, farCount = 0;
	for (int cls = 0; cls < LT_CLASSES; cls++)
		for (int bin = 0; bin < LT_BINS; bin++) {
			LpBin b = {0};
			for (size_t i = 0; i < texels; i++) {
				if (!valid[i] || tx[i].cls != cls || tx[i].bin != bin) continue;
				double v[3] = {tx[i].torch + tx[i].night, part[T0][i] + part[S0][i] + part[M0][i], part[T1][i] + part[S1][i] + part[M1][i]};
				b.his += v[0]; b.today += v[1]; b.phys += v[2];
				b.hisShown += lpDisplay(lum[0][i], exposure[0]); b.todayShown += lpDisplay(lum[1][i], exposure[1]); b.physShown += lpDisplay(lum[2][i], exposure[2]);
				b.count++;
				bool inside = cls <= 4, nearLamp = cls == 2 && bin == 0, farWall = (cls == 0 || cls == 1) && bin == 3;
				for (int k = 0; k < 3; k++) {
					double shown = lpDisplay(lum[k][i], exposure[k]);
					if (inside) { sum.room[k] += v[k]; sum.shownRoom[k] += shown; }
					if (nearLamp) { sum.near[k] += v[k]; sum.shownNear[k] += shown; }
					if (farWall) { sum.far[k] += v[k]; sum.shownFar[k] += shown; }
				}
				if (inside) sum.hisCave += tx[i].cave;
				roomCount += inside; nearCount += nearLamp; farCount += farWall;
			}
			if (b.count < 8) continue;
			printf("LOOK_PHYSICAL %-18s %-7s d=%4.1f-%-4.1f n=%4d his=%.5f today/his=%.3f physical/his=%.3f | shown his=%.3f today=%.3f physical=%.3f\n",
			       name, ltClassNames[cls], ltBinEdges[bin], ltBinEdges[bin + 1], b.count, b.his / b.count, b.today / fmax(b.his, 1e-12),
			       b.phys / fmax(b.his, 1e-12), b.hisShown / b.count, b.todayShown / b.count, b.physShown / b.count);
		}
	sum.hisCave /= fmax(roomCount, 1);
	for (int k = 0; k < 3; k++) {
		sum.room[k] /= fmax(roomCount, 1); sum.shownRoom[k] /= fmax(roomCount, 1);
		sum.near[k] /= fmax(nearCount, 1); sum.shownNear[k] /= fmax(nearCount, 1);
		sum.far[k] /= fmax(farCount, 1); sum.shownFar[k] /= fmax(farCount, 1);
	}
	printf("LOOK_PHYSICAL %-18s room his=%.5f today=%.5f (x%.2f) physical=%.5f (x%.2f) | contrast (ceiling by the lamp / walls 6-8) his=%.1f today=%.1f physical=%.1f"
	       " | shown: room his=%.3f today=%.3f physical=%.3f, contrast his=%.2f today=%.2f physical=%.2f, exposure his=%.2f today=%.2f physical=%.2f\n",
	       name, sum.room[0], sum.room[1], sum.room[1] / sum.room[0], sum.room[2], sum.room[2] / sum.room[0],
	       sum.near[0] / fmax(sum.far[0], 1e-12), sum.near[1] / fmax(sum.far[1], 1e-12), sum.near[2] / fmax(sum.far[2], 1e-12),
	       sum.shownRoom[0], sum.shownRoom[1], sum.shownRoom[2], sum.shownNear[0] / fmax(sum.shownFar[0], 1e-9),
	       sum.shownNear[1] / fmax(sum.shownFar[1], 1e-9), sum.shownNear[2] / fmax(sum.shownFar[2], 1e-9), exposure[0], exposure[1], exposure[2]);
	fflush(stdout);
	for (int k = 0; k < PARTS; k++) free(part[k]);
	for (int k = 0; k < 3; k++) free(lum[k]);
	free(tx); free(valid); free(block); free(sky);
	detailGuidesFree(&gd);
	return sum;
}
// I per unit emission: the trace's direct light (every surface black) against cos / d^2 from the lamp's centre, closed hall.
static double lpIntensity(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                          GiParams *gp, int frames) {
	const int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	static const float zero[3] = {0, 0, 0};
	DetailScene sc = {"hall", -1, {8.5, 7.2, 21.5}, 0, 0, {0, 0, 0, 0}, {0, 0, 0, 0}, {0, 1, 0, 0}};
	ltHall(cells, n, .4f, 0, true);
	int *block = malloc((size_t)n * n * n * sizeof(int)), *sky = malloc((size_t)n * n * n * sizeof(int));
	ltLevels(cells, n, ltLampCell, block, sky);
	DetailGuides gd = detailGuides(s, w, h, cells, n, &sc);
	const size_t texels = (size_t)gd.tw * gd.th;
	LtTexel *tx = calloc(texels, sizeof(LtTexel));
	simd_float4x4 inverse = simd_inverse(simd_mul(gd.base, detailView(sc.yaw, sc.pitch)));
	for (int ty = 0; ty < gd.th; ty++)
		for (int tw = 0; tw < gd.tw; tw++) {
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (tw + .5f) / gd.tw - 1, 2 * (ty + .5f) / gd.th - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			ltRaster(cells, n, block, sky, sc.camera, d, tx + tw + ty * gd.tw, true);
		}
	for (int i = 0; i < n * n * n; i++) cells[i].albedo[0] = cells[i].albedo[1] = cells[i].albedo[2] = 0;
	GiParams params = *gp;
	publish(g, cells, &params);
	double *direct = calloc(texels, sizeof(double)), traced = 0, model = 0;
	ltTrace(s, g, e, scene, depth, p, &gd, 1, 0, zero, zero, frames, 91000, direct);
	const double c[3] = {ltLampCell[0] + .5, ltLampCell[1] + .5, ltLampCell[2] + .5};
	for (size_t i = 0; i < texels; i++) {
		if (!gd.interior[i] || tx[i].cls < 0 || tx[i].cls > 4) continue;
		double v[3] = {c[0] - tx[i].position[0], c[1] - tx[i].position[1], c[2] - tx[i].position[2]};
		double d2 = v[0] * v[0] + v[1] * v[1] + v[2] * v[2], d = sqrt(d2);
		if (d < 2.5) continue;
		double cosine = (v[0] * tx[i].normal[0] + v[1] * tx[i].normal[1] + v[2] * tx[i].normal[2]) / d;
		if (cosine <= 0) continue;
		traced += direct[i]; model += cosine / d2;
	}
	free(direct); free(tx); free(block); free(sky);
	detailGuidesFree(&gd);
	return traced / fmax(model, 1e-20);
}
// A noon-like day in the open hall: the sun through the open side and the sky (look.h's noon ambientSky), lamp off, today's
// reflectance against the rule's. Prints the room average and the ceiling (lit by bounce alone) with and without the rule.
static void lpDay(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                  GiParams *gp, float albedo, int frames, double *change) {
	const int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	static const float sun[3] = {2.6f, 2.45f, 2.2f}, skyFill[3] = {.526f, 1.044f, 2.073f};
	DetailScene sc = {"hall", -1, {8.5, 7.2, 21.5}, 0, 0, {sun[0], sun[1], sun[2], 0}, {skyFill[0], skyFill[1], skyFill[2], 0}, {.5f, .8660254f, 0, 0}};
	ltHall(cells, n, albedo, 2, false);
	int *block = malloc((size_t)n * n * n * sizeof(int)), *sky = malloc((size_t)n * n * n * sizeof(int));
	ltLevels(cells, n, NULL, block, sky);
	for (int i = 0; i < n * n * n; i++) if (cells[i].albedo[3] != 1) cells[i].sky[0] = sky[i] / 15.f;
	GiParams params = *gp;
	for (int k = 0; k < 4; k++) { params.dir[k] = sc.lightDir[k]; params.sun[k] = sc.sun[k]; params.sky[k] = sc.sky[k]; }
	publish(g, cells, &params);
	DetailGuides gd = detailGuides(s, w, h, cells, n, &sc);
	const size_t texels = (size_t)gd.tw * gd.th;
	LtTexel *tx = calloc(texels, sizeof(LtTexel));
	simd_float4x4 inverse = simd_inverse(simd_mul(gd.base, detailView(sc.yaw, sc.pitch)));
	for (int ty = 0; ty < gd.th; ty++)
		for (int tw = 0; tw < gd.tw; tw++) {
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (tw + .5f) / gd.tw - 1, 2 * (ty + .5f) / gd.th - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			ltRaster(cells, n, block, sky, sc.camera, d, tx + tw + ty * gd.tw, true);
		}
	double *a = calloc(texels, sizeof(double)), *b = calloc(texels, sizeof(double));
	p.lightDir = sc.lightDir;
	GiPixelParams rule = p;
	lpBounce(&rule, LP_CEILING, LP_WIDTH);
	ltTrace(s, g, e, scene, depth, p, &gd, 2, 0, sun, skyFill, frames, 98000, a);
	ltTrace(s, g, e, scene, depth, rule, &gd, 2, 0, sun, skyFill, frames, 98000, b);
	double room[2] = {0, 0}, ceiling[2] = {0, 0}, floor[2] = {0, 0};
	for (size_t i = 0; i < texels; i++) {
		if (!gd.interior[i] || tx[i].cls < 0 || tx[i].cls > 4) continue;
		room[0] += a[i]; room[1] += b[i];
		if (tx[i].cls == 2) { ceiling[0] += a[i]; ceiling[1] += b[i]; }
		if (tx[i].cls == 3) { floor[0] += a[i]; floor[1] += b[i]; }
	}
	*change = room[1] / fmax(room[0], 1e-20);
	printf("LOOK_PHYSICAL day albedo=%.1f (rule %.3f) open hall at noon: room x%.3f, ceiling (bounce alone) x%.3f, floor x%.3f with look.bounceAlbedo\n",
	       albedo, lpRule(albedo, LP_CEILING, LP_WIDTH), *change, ceiling[1] / fmax(ceiling[0], 1e-20), floor[1] / fmax(floor[0], 1e-20));
	fflush(stdout);
	free(a); free(b); free(tx); free(block); free(sky);
	detailGuidesFree(&gd);
}
// The moonlit yard (detail.h): today's traced sky (the atmosphere's fill) and the night sky as his source (look.nightSky: his
// night tint), each with the moon's bounce (today's reflectance and the rule's), over his sky fill and warm fill, by face.
static void lpYard(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp, int frames) {
	const int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	const DetailScene *sc = &detailScenes[1];
	static const float zero[3] = {0, 0, 0};
	const float tinted[3] = {ltSkyFill[0] * ltArt[0], ltSkyFill[1] * ltArt[1], ltSkyFill[2] * ltArt[2]};
	detailPublish(g, cells, gp, sc, false);
	int *block = malloc((size_t)n * n * n * sizeof(int)), *sky = malloc((size_t)n * n * n * sizeof(int));
	ltLevels(cells, n, NULL, block, sky);
	DetailGuides gd = detailGuides(s, w, h, cells, n, sc);
	const size_t texels = (size_t)gd.tw * gd.th;
	LtTexel *tx = calloc(texels, sizeof(LtTexel));
	simd_float4x4 inverse = simd_inverse(simd_mul(gd.base, detailView(sc->yaw, sc->pitch)));
	for (int ty = 0; ty < gd.th; ty++)
		for (int tw = 0; tw < gd.tw; tw++) {
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (tw + .5f) / gd.tw - 1, 2 * (ty + .5f) / gd.th - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			ltRaster(cells, n, block, sky, sc->camera, d, tx + tw + ty * gd.tw, false);
		}
	GiPixelParams rule = p;
	lpBounce(&rule, LP_CEILING, LP_WIDTH);
	double *part[4];
	for (int k = 0; k < 4; k++) part[k] = calloc(texels, sizeof(double));
	ltTrace(s, g, e, scene, depth, p, &gd, 2, 0, zero, ltSkyFill, frames, 94000, part[0]);
	ltTrace(s, g, e, scene, depth, rule, &gd, 2, 0, zero, tinted, frames, 94000, part[1]);
	ltTrace(s, g, e, scene, depth, p, &gd, 2, 0, ltMoon, zero, frames, 95000, part[2]);
	ltTrace(s, g, e, scene, depth, rule, &gd, 2, 0, ltMoon, zero, frames, 95000, part[3]);
	const char *names[4] = {"up", "toward moon", "aside or away", "down"};
	for (int cls = 0; cls < 4; cls++) {
		double his = 0, v[4] = {0};
		int count = 0;
		for (size_t i = 0; i < texels; i++) {
			if (!gd.interior[i] || tx[i].night <= 0) continue;
			const float *nrm = tx[i].normal;
			if ((nrm[1] > 0 ? 0 : nrm[1] < 0 ? 3 : nrm[2] > 0 ? 1 : 2) != cls) continue;
			count++; his += tx[i].night;
			for (int k = 0; k < 4; k++) v[k] += part[k][i];
		}
		if (count < 8) continue;
		double H = fmax(his, 1e-12);
		printf("LOOK_PHYSICAL yard %-14s n=%5d his sky+fill=%.5f | today: sky/his=%.2f (sky+moon)/his=%.2f | night sky as his source: sky/his=%.2f (sky+moon)/his=%.2f\n",
		       names[cls], count, his / count, v[0] / H, (v[0] + v[2]) / H, v[1] / H, (v[1] + v[3]) / H);
		// the sky term, his source through the trace's own visibility, is not above his sky and fill by more than the
		// tint's share explains (the moon's bounce, what tracing adds, is reported beside it)
		if (cls == 0) check(v[1] / H <= 1.1 && v[1] < v[0], "on open ground at night the traced sky from his source is no brighter than his sky and fill");
	}
	fflush(stdout);
	for (int k = 0; k < 4; k++) free(part[k]);
	free(tx); free(block); free(sky);
	detailGuidesFree(&gd);
}
static void lpTest(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp, const char *shaders, int frames) {
	const int n = gp->info[0];
	if (getenv("GI_LOOK_TOTAL_CEILING")) LP_CEILING = (float)atof(getenv("GI_LOOK_TOTAL_CEILING"));
	// 1. the total-energy match
	double intensity = lpIntensity(s, g, e, scene, depth, p, cells, gp, frames);
	const double area = 2.0 * (LP_REF[0] * LP_REF[1] + LP_REF[1] * LP_REF[2] + LP_REF[0] * LP_REF[2]);
	const double series = 1 + LP_REF_RHO + LP_REF_RHO * LP_REF_RHO, perUnit = 4 * M_PI * intensity * series / area;
	float java[17];
	bool read = lpJavaMatch(shaders, java);
	check(read, "GiLampLight.MATCH reads from the Java source");
	double derived[16] = {0};
	printf("LOOK_PHYSICAL intensity per unit emission %.4f; reference room %dx%dx%d, area %.0f, reflectance %.2f, 1 + rho + rho^2 = %.4f: room light per unit emission %.5f\n",
	       intensity, LP_REF[0], LP_REF[1], LP_REF[2], area, LP_REF_RHO, series, perUnit);
	double hisRoom[16] = {0};
	for (int level = 1; level <= 15; level++) derived[level] = (hisRoom[level] = lpHisRoom(cells, n, level, false)) / perUnit;
	for (int level = 1; level <= 15; level++) {
		double his = hisRoom[level];
		printf("LOOK_PHYSICAL level %2d his room average %.6f -> power %.5f of a level-15 lamp's today (today (L/15)^2 = %.4f); MATCH %.5f\n", level,
		       his, derived[level], (level / 15.0) * (level / 15.0), read ? java[level] : -1);
		if (read) check(fabs(java[level] - derived[level]) <= .02 * derived[15] + .01 * derived[level], "GiLampLight.MATCH is the total-energy match the check derives");
	}
	// his cave look as one quantity: his cave curve's room average over his plain curve's, level 15
	const double caveDerived = lpHisRoom(cells, n, 15, true) / hisRoom[15];
	printf("LOOK_PHYSICAL cave: his cave look's room average over his plain one, level 15: %.4f; CAVE %.4f\n", caveDerived, read ? java[16] : -1);
	if (read) check(fabs(java[16] - caveDerived) <= .01 * caveDerived, "GiLampLight.CAVE is the ratio the check derives");
	fflush(stdout);
	const float match15 = read ? java[15] : (float)derived[15], cave = read ? java[16] : (float)caveDerived;
	int mismatched = 0;
	double caveRatio = lpCaveCompose(s, g, e, scene, depth, p, cells, gp, cave, &mismatched);
	printf("LOOK_PHYSICAL cave composition: composed light with the cave part at his full cave look over without it %.4f (CAVE %.4f), %d pixels off it\n",
	       caveRatio, cave, mismatched);
	check(mismatched == 0, "look.lampPower's cave part multiplies the composed light in a closed room by CAVE, pixel by pixel");
	// 2. the grid
	float albedos[8] = {.2f, .4f, .6f, .8f};
	int na = 4, opens[3] = {0, 1, 2}, no = 3;
	if (getenv("GI_LOOK_TOTAL_ALBEDO")) {
		na = 0;
		for (char *t = strdup(getenv("GI_LOOK_TOTAL_ALBEDO")), *x = strtok(t, " ,"); x && na < 8; x = strtok(NULL, " ,")) albedos[na++] = (float)atof(x);
	}
	if (getenv("GI_LOOK_TOTAL_OPEN")) {
		no = 0;
		for (char *t = strdup(getenv("GI_LOOK_TOTAL_OPEN")), *x = strtok(t, " ,"); x && no < 3; x = strtok(NULL, " ,")) opens[no++] = atoi(x);
	}
	LpSummary all[8][3];
	for (int a = 0; a < na; a++)
		for (int o = 0; o < no; o++) {
			double consistency = 0;
			bool offExact = false, first = a == 0 && o == 0, pale = albedos[a] >= .79f && opens[o] == 0;
			all[a][o] = lpScene(s, g, e, scene, depth, p, cells, gp, albedos[a], opens[o], frames, match15, pale ? &consistency : NULL, first ? &offExact : NULL);
			if (first) {
				printf("LOOK_PHYSICAL with look.bounceAlbedo's ceiling at 0 the traced frames are today's: %s\n", offExact ? "bit for bit" : "NO");
				check(offExact, "with look.bounceAlbedo's ceiling at 0 the traced frames are today's bit for bit");
			}
			if (pale) {
				printf("LOOK_PHYSICAL energy: albedo %.1f under the rule over cells of reflectance %.3f without it: %.4f\n", albedos[a], lpRule(albedos[a], LP_CEILING, LP_WIDTH), consistency);
				check(fabs(consistency - 1) < .03, "look.bounceAlbedo acts as the reflectance its rule gives, no more and no less");
			}
		}
	// 3. the intent and physical consistency over the grid
	const float CONTRAST_FLOOR = 6, SHOWN_FLOOR = 1.6f;
	for (int o = 0; o < no; o++) {
		int base = -1;
		for (int a = 0; a < na; a++) if (fabsf(albedos[a] - .2f) < .01f) base = a;
		for (int a = 0; a < na; a++) {
			const LpSummary *m = &all[a][o];
			double contrast = m->near[2] / fmax(m->far[2], 1e-12), todayContrast = m->near[1] / fmax(m->far[1], 1e-12);
			double shown = m->shownNear[2] / fmax(m->shownFar[2], 1e-9), shownToday = m->shownNear[1] / fmax(m->shownFar[1], 1e-9);
			double intent = m->room[2] / fmax(m->room[0], 1e-12);
			check(contrast >= CONTRAST_FLOOR, "the ceiling beside the lamp stays at least six times the light of the walls 6 to 8 blocks away");
			check(contrast >= todayContrast * .98, "the formulation keeps at least today's contrast between the lamp's pool and the far walls");
			check(shown >= SHOWN_FLOOR && shown >= shownToday * .98, "after his exposure and tone curve the pool beside the lamp stays brighter than the far walls, at least as today");
			check(intent >= .6 && intent <= 2, "the room's average light stays within 0.6 to 2 of his (his intent, not his numbers)");
			if (base >= 0 && opens[o] == 0) {
				// no runaway: the room average grows with the reflectance no faster than 1 / (1 - rho) with the rule applied
				double grow = m->room[2] / fmax(all[base][o].room[2], 1e-12);
				double bound = (1 - lpRule(.2f, LP_CEILING, LP_WIDTH)) / (1 - lpRule(albedos[a], LP_CEILING, LP_WIDTH));
				printf("LOOK_PHYSICAL growth closed albedo %.1f over 0.2: physical x%.3f (bound 1/(1-rho) x%.3f), today x%.3f, his x1\n", albedos[a], grow, bound,
				       m->room[1] / fmax(all[base][o].room[1], 1e-12));
				check(grow <= bound * 1.02, "the room's light grows with the reflectance no faster than 1 / (1 - rho) under the rule");
			}
		}
	}
	// the closed rooms under his cave look (no sky inside: the cave part at full strength multiplies the traced light by CAVE)
	for (int a = 0; a < na; a++)
		for (int o = 0; o < no; o++) {
			if (opens[o] != 0) continue;
			const LpSummary *m = &all[a][o];
			printf("LOOK_PHYSICAL cave look closed albedo %.1f: his cave room %.5f, today/his %.3f, physical with the cave part/his %.3f\n", albedos[a],
			       m->hisCave, m->room[1] / fmax(m->hisCave, 1e-12), m->room[2] * cave / fmax(m->hisCave, 1e-12));
			check(m->room[2] * cave >= m->room[1], "under his cave look the closed room is no darker than today");
		}
	// 4. the night outside: the yard's open ground with the night sky as his source
	lpYard(s, g, e, scene, depth, p, cells, gp, frames);
	// 5. daylight under the rule
	double day[8];
	for (int a = 0; a < na; a++) lpDay(s, g, e, scene, depth, p, cells, gp, albedos[a], frames, day + a);
}
