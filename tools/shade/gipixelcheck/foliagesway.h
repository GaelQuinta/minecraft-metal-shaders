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
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve the leaf wall");
		finish(enc);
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
}
