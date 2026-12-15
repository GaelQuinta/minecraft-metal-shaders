// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Waving leaves (GI_FOLIAGE_SWAY_ONLY=1, after translucent.h, whose leaf texture and hash it uses). The author's terrain
// shader waves leaves (own/terrain.metal ownSway: up to .075 of a block across, .025 up and down at the default strength,
// more in rain and storms) while the traced leaf is the still cube. A sunlit wall of leaf blocks faces the eye; its raster
// face is drawn at the rest plane and at offsets along the face's normal that the waving reaches, inward (into the leaf
// block) and outward (into the air in front of it). At every offset the wall must keep its traced light: the share of
// valid trace texels, their raw light and the composed frame within a few percent of the face at rest. Before the
// receiver took the face at rest, a face drawn inside the cube traced from inside it (its own face stopped the sun and
// the sky: the leaf went dark) and one drawn more than .03 in front of it was no receiver (the raster's light). A stone
// wall and the leaf wall at rest give the same frames as before (their hashes, printed for comparison across builds).
// The camera holds still, so the motion vectors the trace writes for the wall (the compute filter's and MetalFX's) must
// stay zero at every offset, as at rest: the light comes from the face at rest, the reprojection from the face drawn.
enum { FS_WALL = 20 };
// GI_FOLIAGE_SWAY_COST=1: the trace and composition stages' GPU times (mcgitiming.h, as GI_STAGE_TIMES) of the leaf wall at
// rest, drawn .05 in front of its plane, and of the leaves slid by a storm's amplitude, from the ninth frame of each run on,
// four times; no assertions.
static bool fsCost;
static double fsTraceSum, fsComposeSum;
static int fsTimedFrames;
static void fsTimeBefore(void) {
	if (fsCost) { mc_gi_timing_enable(0); mc_gi_timing_enable(1); } // (each frame's times read alone)
}
static void fsTimeAfter(int f) {
	float v[GI_TIMING_VALUES];
	if (!fsCost || readTimes(v) <= 0 || f < 8) return;
	fsTraceSum += v[GI_TIMING_TRACE];
	fsComposeSum += v[GI_TIMING_COMPOSE];
	fsTimedFrames++;
}
static void fsScene(GiCell *cells, int n, int type, const float a[3]) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				if (y <= 2) {
					c->albedo[3] = 1; // a black floor
				} else if (x == FS_WALL) {
					c->albedo[3] = (float)type;
					for (int k = 0; k < 3; k++) c->albedo[k] = a[k];
					for (int face = 0; face < 6; face++) {
						for (int k = 0; k < 3; k++) c->faces[face][k] = a[k];
						if (type == 3) c->faces[face][3] = face + 2; // trLeafDetails: an opaque white texel
					}
				}
			}
}
typedef struct {
	double raw, composed, valid, motion;
	uint64_t rawHash;
} FsResult;
// The largest motion vector (trace texels) over the wall's receivers in the trace's motion texture (RG16Float).
static double fsMotion(Enc *enc, GiPixel *s, const bool *interior, const float *raw) {
	id<MTLTexture> t = s->motion;
	int w = (int)t.width, h = (int)t.height, pitch = (w * 4 + 255) & ~255, rw = s->renderW, rh = s->renderH;
	id<MTLBuffer> b = [enc->ctx->device newBufferWithLength:(NSUInteger)pitch * h options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:b
	   destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:(NSUInteger)pitch * h];
	[c endEncoding];
	finish(enc);
	double most = 0;
	for (int y = 0; y < h && y < s->h; y++)
		for (int x = 0; x < w && x < s->w; x++) {
			int px = (int)((x + .5) * rw / s->w), py = (int)((y + .5) * rh / s->h);
			if (!interior[px + py * rw] || raw[4 * ((size_t)y * s->w + x) + 3] < .5f) continue;
			const _Float16 *v = (const _Float16 *)((const char *)b.contents + (size_t)y * pitch) + 2 * x;
			most = fmax(most, hypot((double)v[0], (double)v[1]));
		}
	[b release];
	return most;
}
// The wall's -X face drawn offset along its normal (x = FS_WALL - offset: above 0 in front of the cube, below 0 inside it), seen from the eye at (12.5, 14.5, 16.5) looking down +X.
static FsResult fsRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, int n,
                      bool foliage, const float a[3], double offset) {
	int w = s->renderW, h = s->renderH;
	const simd_double3 camera = {12.5, 14.5, 16.5};
	_Float16 *material = malloc((size_t)w * h * 8);
	float *z = malloc((size_t)w * h * 4);
	bool *interior = calloc((size_t)w * h, 1);
	memset(material, 0, (size_t)w * h * 8);
	memset(z, 0, (size_t)w * h * 4);
	simd_float4x4 viewProj = simd_mul(p.projection, p.view), inverse = p.invViewProj;
	int covered = 0;
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = x + y * w;
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (x + .5f) / w - 1, 2 * (y + .5f) / h - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			if (d.x <= .05) continue;
			double t = (FS_WALL - offset - camera.x) / d.x;
			simd_double3 at = camera + t * d;
			if (at.y <= 3 || at.y >= n || at.z <= 0 || at.z >= n) continue;
			simd_float4 clip = simd_mul(viewProj, (simd_float4){(float)(t * d.x), (float)(t * d.y), (float)(t * d.z), 1});
			z[i] = clip.z / clip.w;
			// giPackGuide: face -X (1), foliage or not, full coverage
			uint16_t bits = (uint16_t)(((foliage ? 8u : 2u) << 11) | 2047u);
			for (int k = 0; k < 3; k++) material[4 * i + k] = (_Float16)a[k];
			memcpy(material + 4 * i + 3, &bits, 2);
			interior[i] = fabs(at.y - round(at.y)) > .1 && fabs(at.z - round(at.z)) > .1 && at.y > 4 && at.y < 26 && at.z > 3 && at.z < n - 3;
			covered += interior[i];
		}
	check(covered > w * h / 8, "the wall fills the view");
	// The raster's own light is a marker far above the traced light: a pixel that composes it was left to the raster.
	const _Float16 marker[4] = {4, 4, 4, 1};
	FsResult r = {0};
	double rawSum = 0, composedSum = 0;
	long rawCount = 0, texels = 0, composedCount = 0;
	uint64_t hash = 1469598103934665603ull;
	const int frames = 24;
	for (int f = 0; f < frames; f++) {
		highlightUpload(s, enc, depth, scene, material, z);
		fill(enc, scene, marker, 8);
		fill(enc, s->replaced, marker, 8);
		p.control.z = 7000 + f;
		p.control.w = f == 0;
		fsTimeBefore();
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the leaf wall");
		finish(enc);
		fsTimeAfter(f);
		float *raw = pixels(enc, s->raw);
		for (int y = 0; y < s->h; y++)
			for (int x = 0; x < s->w; x++) {
				int px = (int)((x + .5) * w / s->w), py = (int)((y + .5) * h / s->h);
				if (!interior[px + py * w]) continue;
				const float *t = raw + 4 * ((size_t)y * s->w + x);
				check(isfinite(t[1]), "finite leaf wall");
				texels++;
				if (t[3] < .5f) continue;
				rawSum += t[1];
				rawCount++;
			}
		hash = trHash(raw, (size_t)s->w * s->h * 16) ^ (hash * 1099511628211ull);
		if (f > 0) r.motion = fmax(r.motion, fsMotion(enc, s, interior, raw)); // (frame 0 starts the history: no motion)
		free(raw);
		if (f >= frames / 2) {
			float *v = pixels(enc, scene);
			for (int i = 0; i < w * h; i++)
				if (interior[i]) composedSum += v[4 * i + 1], composedCount++;
			free(v);
		}
	}
	r.valid = (double)rawCount / fmax(texels, 1);
	r.raw = rawSum / fmax(rawCount, 1);
	r.composed = composedSum / fmax(composedCount, 1);
	r.rawHash = hash;
	free(material);
	free(z);
	free(interior);
	return r;
}
// A leaf face slid along its plane. The waving moves a leaf's vertices across as well (.075 of a block along x and z, .025
// along y at the default strength, 2.7 times that in a thunderstorm), so the drawn face leaves its cube's footprint by a strip
// that lies over the next cell. A face orientation (FsFace: the normal's axis a and sign s, and the two axes b and c of the
// plane) places, on the leaf layer FS_WALL, a leaf alone (b 13, c 14), two leaves side by side (b 15 and 16: the first
// slides into the second's footprint) and a leaf beside a plank (leaf b 18, plank b 19, the plank not waving and drawn where
// the leaf does not cover it), seen from 3.5 blocks in front of the plane at (b 16.5, c 14.5). Every leaf face slides by
// (sb, sc) along b and c and is drawn `offset` off the plane along its normal. The shader reaches .21 of a block past a cell
// edge, a third of that along y (giFoliageSlid); a strip texel over a cell that is no leaf is reachable when a leaf lies
// across an edge it is that near (texels within .01 of the reach's bound are not counted), and must then be a traced
// receiver; one beyond the reach must stay no receiver (no cell to take its light from). Before a slid face took the leaf it
// slid out of, every strip texel over an open cell or the plank was no receiver.
typedef struct {
	int a, s, b, c;
	const char *name;
} FsFace;
static const FsFace fsFaces[] = {{0, -1, 2, 1, "-X"}, {1, 1, 2, 0, "+Y (top)"}, {1, -1, 2, 0, "-Y (bottom)"}, {2, 1, 0, 1, "+Z"},
                                 {2, -1, 0, 1, "-Z"}};
enum { FS_ROW = 14, FS_ALONE = 13, FS_PAIR = 15, FS_PLANK = 19 };
// leaves and planks (b, c) on the layer FS_WALL; stones (world x, y, z)
typedef struct {
	int leaves[8][2], leafCount, planks[2][2], plankCount, stones[6][3], stoneCount;
} FsLayout;
static const FsLayout fsRow = {{{FS_ALONE, FS_ROW}, {FS_PAIR, FS_ROW}, {FS_PAIR + 1, FS_ROW}, {FS_PLANK - 1, FS_ROW}}, 4, {{FS_PLANK, FS_ROW}}, 1, {{0}}, 0};
// The nearer edge first (-X faces, b = z, c = y): leaves A (14, 14) and B (13, 15) on a diagonal, the cells (13, 14) and
// (14, 15) open. Slid by .03 along z and .06 along y, the strip over (14, 15) where y is nearer its cell's edge than z (and z
// within the reach) is A's top strip and must take A's light; taken across the farther edge it would take B's. B's face
// looks into a closed pocket of stone (its open front cell shut on its five other sides), so its light is far below A's.
static const FsLayout fsOrder = {{{14, 14}, {13, 15}}, 2, {{0}}, 0, {{18, 15, 13}, {19, 16, 13}, {19, 14, 13}, {19, 15, 12}, {19, 15, 14}}, 5};
static simd_int3 fsWorld(FsFace f, int layer, int b, int c) {
	simd_int3 w = {0, 0, 0};
	w[f.a] = layer;
	w[f.b] = b;
	w[f.c] = c;
	return w;
}
static void fsSetCell(GiCell *cells, int n, simd_int3 w, int type, const float a[3], bool leafTexels) {
	GiCell *c = cells + giIndex(w.x, w.y, w.z, n);
	c->albedo[3] = (float)type;
	for (int k = 0; k < 3; k++) c->albedo[k] = a[k];
	for (int face = 0; face < 6; face++) {
		for (int k = 0; k < 3; k++) c->faces[face][k] = a[k];
		if (leafTexels) c->faces[face][3] = face + 2;
	}
}
static void fsSlideScene(GiCell *cells, int n, FsFace f, const FsLayout *l, const float leaf[3], const float plank[3]) {
	const float stone[3] = {.5f, .5f, .5f};
	fsScene(cells, n, 0, (const float[3]){0});
	// a grey floor, so the bottom faces take its light too (they face away from the sky and the sun)
	for (int z = 0; z < n; z++)
		for (int y = 0; y <= 2; y++)
			for (int x = 0; x < n; x++)
				for (int k = 0; k < 3; k++) {
					GiCell *c = cells + giIndex(x, y, z, n);
					c->albedo[k] = .5f;
					for (int face = 0; face < 6; face++) c->faces[face][k] = .5f;
				}
	for (int i = 0; i < l->leafCount; i++) fsSetCell(cells, n, fsWorld(f, FS_WALL, l->leaves[i][0], l->leaves[i][1]), 3, leaf, true);
	for (int i = 0; i < l->plankCount; i++) fsSetCell(cells, n, fsWorld(f, FS_WALL, l->planks[i][0], l->planks[i][1]), 1, plank, false);
	for (int i = 0; i < l->stoneCount; i++)
		fsSetCell(cells, n, (simd_int3){l->stones[i][0], l->stones[i][1], l->stones[i][2]}, 1, stone, false);
}
static bool fsIsLeaf(const FsLayout *l, int b, int c) {
	for (int i = 0; i < l->leafCount; i++)
		if (l->leaves[i][0] == b && l->leaves[i][1] == c) return true;
	return false;
}
// 1: a leaf lies across a cell edge within the reach; 0: none; -1: within .01 of the reach's bound (not counted)
static int fsReachable(const FsLayout *l, FsFace f, double B, double C) {
	const double rb = f.b == 1 ? .07 : .21, rc = f.c == 1 ? .07 : .21, m = .01;
	int cb = (int)floor(B), cc = (int)floor(C);
	double fb = B - cb, fc = C - cc;
	if (fabs(fb - rb) < m || fabs(fb - (1 - rb)) < m || fabs(fc - rc) < m || fabs(fc - (1 - rc)) < m) return -1;
	int db = fb < rb ? -1 : fb > 1 - rb ? 1 : 0, dc = fc < rc ? -1 : fc > 1 - rc ? 1 : 0;
	if ((db && fsIsLeaf(l, cb + db, cc)) || (dc && fsIsLeaf(l, cb, cc + dc)) || (db && dc && fsIsLeaf(l, cb + db, cc + dc))) return 1;
	return 0;
}
static GiPixelParams fsFaceView(GiPixelParams p, FsFace f, int w, int h, int n, simd_double3 *camera) {
	double plane = FS_WALL + (f.s > 0);
	simd_double3 cam = {0, 0, 0}, forward = {0, 0, 0}, up = {0, 0, 0};
	cam[f.a] = plane + f.s * 3.5;
	cam[f.b] = 16.5;
	cam[f.c] = 14.5;
	forward[f.a] = -f.s;
	up[f.a == 1 ? 0 : 1] = 1;
	simd_double3 right = simd_cross(forward, up);
	simd_float4x4 view;
	for (int i = 0; i < 3; i++) view.columns[i] = (simd_float4){(float)right[i], (float)up[i], (float)-forward[i], 0};
	view.columns[3] = (simd_float4){0, 0, 0, 1};
	simd_float4x4 projection = highlightProjection(w, h), viewProj = simd_mul(projection, view);
	p.view = view;
	p.projection = projection;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	p.grid = (simd_float4){(float)-cam.x, (float)-cam.y, (float)-cam.z, n};
	*camera = cam;
	return p;
}
typedef struct {
	long leafTexels, notReceivers, stripTexels, beyondTexels, beyondTraced, plankTexels, plankValid;
	double stripRaw, restRaw, stripComposed, restComposed, plankRaw, stripFlicker, restFlicker, motion, orderRaw, litRaw, darkRaw;
	long orderTexels;
	uint64_t rawHash;
} FsSlide;
enum { FS_NONE, FS_REST, FS_STRIP, FS_BEYOND, FS_PLANK_FACE };
static FsSlide fsSlideRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, int n, FsFace f,
                          const FsLayout *l, const float leaf[3], const float plank[3], double sb, double sc, double offset) {
	int w = s->renderW, h = s->renderH;
	simd_double3 camera;
	p = fsFaceView(p, f, w, h, n, &camera);
	_Float16 *material = calloc((size_t)w * h * 4, sizeof(_Float16));
	float *z = calloc((size_t)w * h, sizeof(float));
	unsigned char *kind = calloc((size_t)w * h, 1);
	signed char *owner = malloc((size_t)w * h); // the leaf whose footprint a rest texel lies in; 100 + 0: the order region
	bool *leafMask = calloc((size_t)w * h, 1);
	memset(owner, -1, (size_t)w * h);
	simd_float4x4 viewProj = simd_mul(p.projection, p.view), inverse = p.invViewProj;
	const double plane = FS_WALL + (f.s > 0);
	const int face = f.a * 2 + (f.s < 0);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = x + y * w;
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (x + .5f) / w - 1, 2 * (y + .5f) / h - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			if (d[f.a] * -f.s <= .05) continue;
			// the leaves' drawn faces (offset in front of the plane), then the plank's (on the plane), the nearer one drawn
			double tLeaf = (plane + f.s * offset - camera[f.a]) / d[f.a], tPlank = (plane - camera[f.a]) / d[f.a], t = 0;
			simd_double3 at = camera + tLeaf * d, onPlank = camera + tPlank * d;
			double B = at[f.b], C = at[f.c];
			int what = FS_NONE;
			for (int k = 0; k < l->leafCount; k++)
				if (B >= l->leaves[k][0] + sb && B < l->leaves[k][0] + 1 + sb && C >= l->leaves[k][1] + sc && C < l->leaves[k][1] + 1 + sc) {
					what = FS_STRIP;
					t = tLeaf;
				}
			if (what == FS_STRIP) {
				int cb = (int)floor(B), cc = (int)floor(C);
				bool overLeaf = fsIsLeaf(l, cb, cc);
				for (int k = 0; k < l->leafCount; k++)
					if (l->leaves[k][0] == cb && l->leaves[k][1] == cc) owner[i] = (signed char)k;
				if (overLeaf) what = FS_REST;
				else {
					int reach = fsReachable(l, f, B, C);
					if (reach < 0) continue; // (at the reach's bound: neither counted nor drawn)
					what = reach ? FS_STRIP : FS_BEYOND;
					double fb = B - cb, fc = C - cc;
					if (l == &fsOrder && cb == 14 && cc == 15 && fc + .01 < fb && fb < .2 && fc < .06) owner[i] = 100;
				}
			}
			bool plankHit = false;
			for (int k = 0; k < l->plankCount; k++)
				plankHit |= onPlank[f.b] >= l->planks[k][0] && onPlank[f.b] < l->planks[k][0] + 1 && onPlank[f.c] >= l->planks[k][1] &&
				            onPlank[f.c] < l->planks[k][1] + 1;
			if (plankHit && (what == FS_NONE || tPlank < tLeaf)) {
				what = FS_PLANK_FACE;
				t = tPlank;
			}
			if (what == FS_NONE) continue;
			simd_float4 clip = simd_mul(viewProj, (simd_float4){(float)(t * d.x), (float)(t * d.y), (float)(t * d.z), 1});
			z[i] = clip.z / clip.w;
			bool foliage = what != FS_PLANK_FACE;
			uint16_t bits = (uint16_t)(((1u + face + (foliage ? 6u : 0u)) << 11) | 2047u); // giPackGuide, full coverage
			const float *a = foliage ? leaf : plank;
			for (int k = 0; k < 3; k++) material[4 * i + k] = (_Float16)a[k];
			memcpy(material + 4 * i + 3, &bits, 2);
			kind[i] = (unsigned char)what;
			leafMask[i] = foliage;
		}
	const _Float16 marker[4] = {4, 4, 4, 1};
	FsSlide r = {0};
	long stripRawCount = 0, restRawCount = 0, plankRawCount = 0, stripComposedCount = 0, restComposedCount = 0, flickerCount[2] = {0};
	long litCount = 0, darkCount = 0;
	double flicker[2] = {0};
	float *before = NULL;
	uint64_t hash = 1469598103934665603ull;
	const int frames = 24;
	for (int fr = 0; fr < frames; fr++) {
		highlightUpload(s, enc, depth, scene, material, z);
		fill(enc, scene, marker, 8);
		fill(enc, s->replaced, marker, 8);
		p.control.z = 7000 + fr;
		p.control.w = fr == 0;
		fsTimeBefore();
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the slid leaves");
		finish(enc);
		fsTimeAfter(fr);
		float *raw = pixels(enc, s->raw);
		for (int y = 0; y < s->h; y++)
			for (int x = 0; x < s->w; x++) {
				int px = (int)((x + .5) * w / s->w), py = (int)((y + .5) * h / s->h), at = px + py * w, k = kind[at];
				if (k == FS_NONE) continue;
				const float *t = raw + 4 * ((size_t)y * s->w + x);
				check(isfinite(t[1]), "finite slid leaves");
				bool valid = t[3] >= .5f;
				if (k == FS_PLANK_FACE) {
					r.plankTexels++;
					r.plankValid += valid;
					if (valid) r.plankRaw += t[1], plankRawCount++;
					continue;
				}
				if (k == FS_BEYOND) {
					r.beyondTexels++;
					r.beyondTraced += valid;
					continue;
				}
				r.leafTexels++;
				r.notReceivers += !valid;
				if (k == FS_STRIP) r.stripTexels++;
				if (!valid) continue;
				if (owner[at] == 100) r.orderRaw += t[1], r.orderTexels++;
				if (l == &fsOrder && k == FS_REST && owner[at] == 0) r.litRaw += t[1], litCount++;
				if (l == &fsOrder && k == FS_REST && owner[at] == 1) r.darkRaw += t[1], darkCount++;
				if (k == FS_STRIP) r.stripRaw += t[1], stripRawCount++;
				else r.restRaw += t[1], restRawCount++;
			}
		hash = trHash(raw, (size_t)s->w * s->h * 16) ^ (hash * 1099511628211ull);
		if (fr > 0) r.motion = fmax(r.motion, fsMotion(enc, s, leafMask, raw));
		free(raw);
		float *v = pixels(enc, scene);
		if (fr >= frames / 2)
			for (int i = 0; i < w * h; i++) {
				if (kind[i] != FS_STRIP && kind[i] != FS_REST) continue;
				int strip = kind[i] == FS_STRIP;
				if (strip) r.stripComposed += v[4 * i + 1], stripComposedCount++;
				else r.restComposed += v[4 * i + 1], restComposedCount++;
				if (fr > frames / 2) flicker[strip] += fabs(v[4 * i + 1] - before[4 * i + 1]), flickerCount[strip]++;
			}
		free(before);
		before = v;
	}
	free(before);
	r.stripRaw /= fmax(stripRawCount, 1);
	r.restRaw /= fmax(restRawCount, 1);
	r.plankRaw /= fmax(plankRawCount, 1);
	r.orderRaw /= fmax(r.orderTexels, 1);
	r.litRaw /= fmax(litCount, 1);
	r.darkRaw /= fmax(darkCount, 1);
	r.stripComposed /= fmax(stripComposedCount, 1);
	r.restComposed /= fmax(restComposedCount, 1);
	r.restFlicker = flicker[0] / fmax(flickerCount[0], 1);
	r.stripFlicker = flicker[1] / fmax(flickerCount[1], 1);
	r.rawHash = hash;
	free(material);
	free(z);
	free(kind);
	free(owner);
	free(leafMask);
	return r;
}
// Within 10% of the footprint, or within .002 where both are that dark.
static bool fsNear(double a, double b) { return fabs(a - b) < fmax(.1 * fabs(b), .002); }
static void foliageSlideTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             GiCell *cells, GiParams *gp, const float leaf[3]) {
	int n = gp->info[0];
	const float plank[3] = {.6f, .45f, .25f};
	// (sb, sc, offset along the normal); sc a third of sb where c is y, as the waving; the -X faces also by .03, on the plane
	// and .05 in front of and inside it, the other way (the far edges), and by .3 (beyond the reach); the others at the
	// default strength, a storm's both ways and beyond the reach, with sc .6 of sb where c is x or z (two edge distances)
	const double xCases[][3] = {{0, 0, 0}, {.03, .01, 0}, {.075, .025, 0}, {.2025, .0675, 0}, {.075, .025, .05}, {.075, .025, -.05},
	                            {.2025, .0675, .05}, {-.075, -.025, 0}, {-.2025, -.0675, 0}, {.3, .1, 0}};
	const double otherCases[][2] = {{0, 0}, {.075, 0}, {.2025, 0}, {-.2025, 0}, {.3, 0}};
	for (size_t fi = 0; fi < sizeof fsFaces / sizeof *fsFaces; fi++) {
		FsFace f = fsFaces[fi];
		fsSlideScene(cells, n, f, &fsRow, leaf, plank);
		publish(g, cells, gp);
		size_t count = fi == 0 ? sizeof xCases / sizeof *xCases : sizeof otherCases / sizeof *otherCases;
		FsSlide still = {0};
		for (size_t i = 0; i < count; i++) {
			double sb = fi == 0 ? xCases[i][0] : otherCases[i][0], offset = fi == 0 ? xCases[i][2] : otherCases[i][1];
			double sc = fi == 0 ? xCases[i][1] : f.c == 1 ? sb / 3 : .6 * sb;
			FsSlide r = fsSlideRun(s, g, enc, scene, depth, p, n, f, &fsRow, leaf, plank, sb, sc, offset);
			if (i == 0) still = r;
			printf("FOLIAGE SLIDE %s faces slid %+.4f along %c and %+.4f along %c, %+.3f along the normal, over 24 frames: leaf texels %ld, "
			       "not traced receivers %ld; strip texels %ld, raw green %.4f against %.4f in the footprint, composed %.4f against %.4f, "
			       "flicker %.5f against %.5f; beyond the reach %ld texels, %ld traced; plank texels %ld (%ld receivers), raw green %.4f; "
			       "largest motion %.5f texels",
			       f.name, sb, "xyz"[f.b], sc, "xyz"[f.c], offset, r.leafTexels, r.notReceivers, r.stripTexels, r.stripRaw, r.restRaw,
			       r.stripComposed, r.restComposed, r.stripFlicker, r.restFlicker, r.beyondTexels, r.beyondTraced, r.plankTexels,
			       r.plankValid, r.plankRaw, r.motion);
			if (i == 0) printf(", raw frames %016llx", r.rawHash);
			printf("\n");
			check(r.leafTexels > 0 && r.plankTexels > 0, "the slid leaves and the plank are in view");
			check(r.notReceivers == 0, "every texel of a slid leaf face within the reach is a traced receiver");
			check(r.beyondTraced == 0, "a strip beyond the reach takes no cell's light");
			check(r.plankValid == r.plankTexels, "the plank beside a slid leaf stays a receiver");
			check(r.motion < 1e-3, "a slid leaf under a still camera has no motion");
			if (i == 0) continue;
			check(r.stripTexels > 0, "the slid strips are in view");
			check(fabs(sb) < .25 || r.beyondTexels > 0, "a slide beyond the reach leaves texels beyond it");
			check(fsNear(r.stripRaw, r.restRaw), "a slid strip takes the traced light of its leaf");
			check(fsNear(r.stripComposed, r.restComposed), "a slid strip composes the traced light of its leaf");
			check(r.stripFlicker <= 1.5 * r.restFlicker + 1e-4, "a slid strip is as steady as its leaf in a held view");
			check(fabs(r.plankRaw - still.plankRaw) < fmax(.05 * still.plankRaw, .001), "the plank keeps its own light beside a slid leaf");
		}
	}
	fsSlideScene(cells, n, fsFaces[0], &fsOrder, leaf, plank);
	publish(g, cells, gp);
	FsSlide r = fsSlideRun(s, g, enc, scene, depth, p, n, fsFaces[0], &fsOrder, leaf, plank, .03, .06, 0);
	printf("FOLIAGE SLIDE nearer edge first: %ld texels where y is the nearer edge, raw green %.4f; the leaf beside (across y) %.4f, "
	       "the leaf across z in its stone pocket %.4f; not traced receivers %ld\n",
	       r.orderTexels, r.orderRaw, r.litRaw, r.darkRaw, r.notReceivers);
	check(r.orderTexels > 0 && r.darkRaw < .25 * r.litRaw, "the two leaves across the two edges differ in light");
	check(fabs(r.orderRaw - r.litRaw) < fabs(r.orderRaw - r.darkRaw), "a strip past two edges takes the leaf across the nearer one");
	check(r.notReceivers == 0, "every texel of the slid leaves is a traced receiver");
}
static void foliageSwayTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                            GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = s->renderW, h = s->renderH;
	check(n == TR_SIDE, "the waving leaves fixture uses the 32-block scene");
	const float leaf[3] = {.3f, .7f, .2f};
	simd_float4x4 projection = highlightProjection(w, h);
	// world +x is the view's -z, +y its +y, +z its +x
	simd_float4x4 view = {.columns = {{0, 0, -1, 0}, {0, 1, 0, 0}, {1, 0, 0, 0}, {0, 0, 0, 1}}};
	simd_float4x4 viewProj = simd_mul(projection, view);
	p.view = view;
	p.projection = projection;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	p.grid = (simd_float4){-12.5f, -14.5f, -16.5f, n};
	p.settings = (simd_float4){1, 0, 0, 0};
	p.sun = (simd_float4){3, 2.8f, 2.5f, 0};
	p.sky = (simd_float4){.2f, .25f, .4f, 0};
	p.lightDir = simd_normalize((simd_float4){-.5f, .8f, .3f, 0}); // the sun on the eye's side of the wall
	p.moving = (simd_float4){0};
	p.control = (simd_uint4){1, 1, 0, 1};
	// A stone wall: no foliage, nothing waves; its frames must not change.
	fsScene(cells, n, 1, leaf);
	publish(g, cells, gp);
	FsResult stone = fsRun(s, g, enc, scene, depth, p, n, false, leaf, 0);
	printf("FOLIAGE SWAY stone wall: valid %.3f, raw green %.4f, composed green %.4f, raw frames %016llx\n", stone.valid, stone.raw,
	       stone.composed, stone.rawHash);
	trLeafDetails(g);
	fsScene(cells, n, 3, leaf);
	publish(g, cells, gp);
	if (getenv("GI_FOLIAGE_SWAY_COST")) {
		fsCost = true;
		mc_gi_timing_enable(1);
		fsRun(s, g, enc, scene, depth, p, n, true, leaf, 0); // (warms up and starts the clock calibration)
		usleep(30000);
		const float plank[3] = {.6f, .45f, .25f};
		for (int rep = 0; rep < 4; rep++) {
			for (int which = 0; which < 3; which++) {
				fsTraceSum = fsComposeSum = 0;
				fsTimedFrames = 0;
				if (which < 2) {
					fsScene(cells, n, 3, leaf);
					publish(g, cells, gp);
					fsRun(s, g, enc, scene, depth, p, n, true, leaf, which ? .05 : 0);
				} else {
					fsSlideScene(cells, n, fsFaces[0], &fsRow, leaf, plank);
					publish(g, cells, gp);
					fsSlideRun(s, g, enc, scene, depth, p, n, fsFaces[0], &fsRow, leaf, plank, .2025, .0675, 0);
				}
				printf("FOLIAGE SWAY COST %s: %d frames, trace %.4f ms, compose %.4f ms\n",
				       which == 2 ? "leaves slid .2025" : which ? "leaf wall .05 in front" : "leaf wall at rest", fsTimedFrames, fsTraceSum / fmax(fsTimedFrames, 1),
				       fsComposeSum / fmax(fsTimedFrames, 1));
			}
		}
		mc_gi_timing_enable(0);
		return;
	}
	const double offsets[] = {0, -.002, -.01, -.025, -.05, -.075, .002, .01, .025, .05, .075};
	FsResult rest = {0}, r[sizeof offsets / sizeof *offsets];
	for (size_t i = 0; i < sizeof offsets / sizeof *offsets; i++) {
		r[i] = fsRun(s, g, enc, scene, depth, p, n, true, leaf, offsets[i]);
		if (i == 0) rest = r[i];
		printf("FOLIAGE SWAY leaf face %+.3f of a block %s its rest plane: valid %.3f, raw green %.4f (%.0f%% of at rest), composed green %.4f (%.0f%%), "
		       "largest motion %.5f texels",
		       offsets[i], offsets[i] < 0 ? "inside" : "in front of", r[i].valid, r[i].raw, 100 * r[i].raw / rest.raw, r[i].composed,
		       100 * r[i].composed / rest.composed, r[i].motion);
		if (i == 0) printf(", raw frames %016llx", r[i].rawHash);
		printf("\n");
	}
	check(rest.valid > .95 && rest.raw > .01, "the leaf wall at rest is traced");
	check(stone.motion < 1e-3 && rest.motion < 1e-3, "a still camera gives the still walls no motion");
	for (size_t i = 1; i < sizeof offsets / sizeof *offsets; i++) {
		check(r[i].valid > rest.valid - .03, "a waving leaf stays a receiver");
		check(fabs(r[i].raw / rest.raw - 1) < .05, "a waving leaf takes the traced light of its face at rest");
		check(fabs(r[i].composed / rest.composed - 1) < .05, "a waving leaf composes the traced light of its face at rest");
		check(r[i].motion <= rest.motion + 1e-3, "a waving leaf under a still camera has the motion of its face at rest (none)");
	}
	foliageSlideTest(s, g, enc, scene, depth, p, cells, gp, leaf);
}
