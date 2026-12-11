// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_TRANSLUCENT_ONLY: traced light for translucent surfaces and particles (mcopt.shade.ptgi.test.translucents, control bit 6;
// mcgitranslucent.h, ptgi_translucent.metal) and light through leaves (mcopt.shade.ptgi.test.leafLight, control bit 7;
// GI_LEAF_LIGHT in ptgi.metal and ptgi_integrator.metal).
//
// Checks:
// (a) switched off: no volume kept or offered; with the translucent switch on the composed frame is the one composed with
//     it off (the GI frame does not depend on it). GI_TRANSLUCENT_HASH=1 prints the off frame's hash to compare builds.
// (b) a closed room with black walls (no bounce), one torch and a partition: every face of every open texel within 12
//     blocks of the torch is the CPU's direct light (power x cos / d^2, a voxel shadow walk to the torch's centre; faces
//     whose answer changes within .05 of the texel centre left out), within 3%; faces in the partition's shadow get none.
//     Through giTranslucentLight (ptgi_guides.metal, as the translucent terrain and particles read it): a receiver in the
//     torch's light against one in the partition's shadow, at texel centres and between them (the CPU's trilinear blend).
// (c) a held view: the same frames again from a reset give the same volume, bit for bit; every texel finite and no
//     brighter than the brightest the CPU allows (no specks).
// (d) light through leaves: a canopy of one leaf layer over a black floor, the sun straight down, no sky. Faces looking
//     up under it receive only what the leaves pass on: per channel min(.5 a, 1 - a) times the sun (ptgi.metal
//     giLeafTransmitRatio times the leaf colour a), times the cosine-weighted share of the sky the canopy covers there
//     (CPU quadrature). Means over 100 texels within 6%, for a green leaf (the clamp at 1 - a in green) and a near-white
//     one (transmitted plus reflected exactly one). Without the leaf switch the same faces get nothing.
// GI_TRANSLUCENT_COST (with GI_TRANSLUCENT_ONLY): the translucent stage and the GI total, switch off against on, ABBA.
enum { TR_SIDE = 32 };
static const double trTorch[3] = {10.5, 12.5, 16.5};
static const double trPower[3] = {2.0, 1.6, 1.1};

static bool trSolid(const GiCell *cells, int n, int x, int y, int z) {
	return x < 0 || y < 0 || z < 0 || x >= n || y >= n || z >= n || cells[giIndex(x, y, z, n)].albedo[3] != 0;
}
// kind 0: the black room (interior 4..27 x 4..19 x 4..27) with a torch and a partition at x 16 up to y 15; kind 1: a leaf
// canopy at y 24 over a black floor (y <= 2), leaf colour a; kind 3: the black room without its torch.
// Leaves are cutout geometry, which needs a texture per face: one opaque white texel each (mean white), as geometry.m's.
static void trLeafDetails(GiState *g) {
	GiDetail detail[6];
	uint32_t texel = 0xffffffffu;
	for (int face = 0; face < 6; face++) {
		int axis = face / 2;
		detail[face] = (GiDetail){.mean = {1, 1, 1, 0}, .texture = {0, 1, 1, 0}};
		detail[face].u[(axis + 1) % 3] = 1;
		detail[face].v[(axis + 2) % 3] = 1;
	}
	check(mc_gi_details(g, detail, 6, &texel, 1), "leaf detail upload");
}
static void trScene(GiCell *cells, int n, int kind, const float a[3]) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = kind == 0 || kind == 3 ? 0 : 1;
				if (kind == 0 || kind == 3) {
					bool inside = x >= 4 && x < 28 && y >= 4 && y < 20 && z >= 4 && z < 28;
					bool partition = x == 16 && y < 16;
					if (!inside || partition) c->albedo[3] = 1; // black: no bounce
				} else if (y <= 2) {
					c->albedo[3] = 1;
				} else if (y == 24) {
					c->albedo[3] = 3;
					for (int k = 0; k < 3; k++) c->albedo[k] = a[k];
					for (int face = 0; face < 6; face++) {
						for (int k = 0; k < 3; k++) c->faces[face][k] = a[k];
						c->faces[face][3] = face + 2; // trLeafDetails: an opaque white texel, so the leaf is its face colour
					}
				}
			}
	if (kind == 0) {
		GiCell *t = cells + giIndex((int)trTorch[0], (int)trTorch[1], (int)trTorch[2], n);
		for (int k = 0; k < 3; k++) t->emission[k] = (float)trPower[k];
		t->emission[3] = 1;
	}
}
// Whether the segment from o to the torch's centre crosses a solid cell (Amanatides and Woo).
static bool trBlocked(const GiCell *cells, int n, const double o[3]) {
	double d[3], len = 0;
	for (int k = 0; k < 3; k++) d[k] = trTorch[k] - o[k], len += d[k] * d[k];
	len = sqrt(len);
	int c[3], step[3];
	double tNext[3], tDelta[3];
	for (int k = 0; k < 3; k++) {
		d[k] /= len;
		c[k] = (int)floor(o[k]);
		step[k] = d[k] > 0 ? 1 : -1;
		tDelta[k] = fabs(d[k]) < 1e-12 ? 1e30 : 1 / fabs(d[k]);
		tNext[k] = fabs(d[k]) < 1e-12 ? 1e30 : ((d[k] > 0 ? c[k] + 1 : c[k]) - o[k]) / d[k];
	}
	int tc[3] = {(int)trTorch[0], (int)trTorch[1], (int)trTorch[2]};
	for (int i = 0; i < 8 * n; i++) {
		if (c[0] == tc[0] && c[1] == tc[1] && c[2] == tc[2]) return false;
		if (trSolid(cells, n, c[0], c[1], c[2])) return true;
		int axis = tNext[0] < tNext[1] ? (tNext[0] < tNext[2] ? 0 : 2) : (tNext[1] < tNext[2] ? 1 : 2);
		if (tNext[axis] > len) return false;
		tNext[axis] += tDelta[axis];
		c[axis] += step[axis];
	}
	return false;
}
// The CPU's direct light on face `face` (-X +X -Y +Y -Z +Z) at grid-local q, per channel; false where it is left out.
static bool trExpected(const GiCell *cells, int n, const double q[3], int face, double out[3]) {
	int seen = -1;
	for (int j = 0; j < 7; j++) {
		double o[3] = {q[0], q[1], q[2]};
		if (j) o[(j - 1) / 2] += (j & 1) ? .05 : -.05;
		int v = trBlocked(cells, n, o) ? 0 : 1;
		if (seen >= 0 && v != seen) return false;
		seen = v;
	}
	double l[3], d2 = 0;
	for (int k = 0; k < 3; k++) l[k] = trTorch[k] - q[k], d2 += l[k] * l[k];
	double cosine = fmax(0, (face & 1 ? 1 : -1) * l[face >> 1] / sqrt(d2));
	for (int k = 0; k < 3; k++) out[k] = seen * trPower[k] * cosine / fmax(d2, .25);
	return true;
}
// The volume, read back as floats (rgba, x fastest, the six slabs along z).
static float *trVolume(Enc *enc, id<MTLTexture> t) {
	size_t n = t.width, depth = t.depth, bytes = n * n * depth * 8;
	id<MTLBuffer> b = [enc->ctx->device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(n, n, depth)
	          toBuffer:b destinationOffset:0 destinationBytesPerRow:n * 8 destinationBytesPerImage:n * n * 8];
	[c endEncoding];
	finish(enc);
	float *v = malloc(n * n * depth * 16);
	const _Float16 *h = b.contents;
	for (size_t i = 0; i < n * n * depth * 4; i++) v[i] = (float)h[i];
	[b release];
	return v;
}
static uint64_t trHash(const void *v, size_t bytes) {
	uint64_t h = 1469598103934665603ull;
	const uint8_t *b = v;
	for (size_t i = 0; i < bytes; i++) h = (h ^ b[i]) * 1099511628211ull;
	return h;
}
static const float *trTexel(const float *vol, int n, int x, int y, int z, int face) {
	return vol + 4 * (((size_t)(z + face * n) * n + y) * n + x);
}
static void trResolve(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, uint32_t frame,
                      bool reset) {
	_Float16 base[4] = {.5, .5, .5, 1};
	fill(enc, scene, base, 8);
	p->control.z = frame;
	p->control.w = reset;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, p) >= 1, "resolve with the translucent light");
	finish(enc);
}
// giTranslucentLight (ptgi_guides.metal) at camera-relative points, as the translucent terrain and particles call it.
static const char *trProbeSource =
	"kernel void tr_probe(texture3d<half> volume [[texture(0)]], device const float4 *points [[buffer(0)]],\n"
	"                     device const float4 *normals [[buffer(1)]], constant float4 &corner [[buffer(2)]],\n"
	"                     device float4 *out [[buffer(3)]], uint i [[thread_position_in_grid]]) {\n"
	"	out[i] = giTranslucentLight(volume, corner.xyz, points[i].xyz, normals[i].xyz);\n"
	"}\n";
static void trProbe(Enc *enc, const char *dir, id<MTLTexture> volume, simd_float4 corner, const simd_float4 *points,
                    const simd_float4 *normals, int count, simd_float4 *out) {
	NSString *guides = [NSString stringWithContentsOfFile:[@(dir) stringByAppendingPathComponent:@"ptgi_guides.metal"]
	                                             encoding:NSUTF8StringEncoding error:NULL];
	check(guides != nil, "read ptgi_guides.metal");
	NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n%@\n%s", guides, trProbeSource];
	NSError *e = nil;
	id<MTLLibrary> lib = [[enc->ctx->device newLibraryWithSource:source options:nil error:&e] autorelease];
	check(lib != nil, e.localizedDescription.UTF8String ?: "probe library");
	id<MTLComputePipelineState> k = [[enc->ctx->device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"tr_probe"] autorelease]
	                                                                                 error:&e] autorelease];
	check(k != nil, "probe pipeline");
	id<MTLBuffer> pb = [enc->ctx->device newBufferWithBytes:points length:16 * count options:MTLResourceStorageModeShared];
	id<MTLBuffer> nb = [enc->ctx->device newBufferWithBytes:normals length:16 * count options:MTLResourceStorageModeShared];
	id<MTLBuffer> ob = [enc->ctx->device newBufferWithLength:16 * count options:MTLResourceStorageModeShared];
	id<MTLComputeCommandEncoder> c = [mc_frame_cmd(enc) computeCommandEncoder];
	[c setComputePipelineState:k];
	[c setTexture:volume atIndex:0];
	[c setBuffer:pb offset:0 atIndex:0];
	[c setBuffer:nb offset:0 atIndex:1];
	[c setBytes:&corner length:16 atIndex:2];
	[c setBuffer:ob offset:0 atIndex:3];
	[c dispatchThreads:MTLSizeMake(count, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
	[c endEncoding];
	finish(enc);
	memcpy(out, ob.contents, 16 * count);
	[pb release];
	[nb release];
	[ob release];
}
// Cosine-weighted share of the upper hemisphere at grid-local q whose rays meet the canopy's underside (y = 24, across the
// grid) before leaving the grid.
static double trCanopyShare(const double q[3], int n) {
	const int steps = 400;
	double sum = 0;
	for (int i = 0; i < steps; i++)
		for (int j = 0; j < steps; j++) {
			// cosine-weighted directions: r = sqrt(u), y = sqrt(1 - u)
			double u = (i + .5) / steps, phi = 2 * M_PI * (j + .5) / steps, r = sqrt(u), y = sqrt(1 - u);
			double dx = r * cos(phi), dz = r * sin(phi), t = (24 - q[1]) / y;
			double x = q[0] + dx * t, z = q[2] + dz * t;
			sum += x >= 0 && x <= n && z >= 0 && z <= n;
		}
	return sum / ((double)steps * steps);
}

// (e) On-screen leaf receivers (gi_pixel_trace's side of light through leaves): the camera under the canopy looking up at
// its underside, a black floor, an open sky above, no sun and no lamps. A leaf's near side sees only the black floor and the
// sky below the horizon (none), so all of its traced light comes through the block from its far face, which sees the whole
// sky: per texel the raw radiance must be min(.5 x Leaf light, (1 - a) / a) x a x sky (a the leaf colour, which is also
// the guide's), never above (1 - a) x sky, and 0 without the switch or at Leaf light 0.
static void trLeafReceivers(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                            GiCell *cells, GiParams *gp, const float a[3]) {
	int n = gp->info[0], w = s->renderW, h = s->renderH;
	trScene(cells, n, 1, a);
	publish(g, cells, gp);
	const simd_double3 camera = {16.5, 10.5, 16.5};
	simd_float4x4 projection = highlightProjection(w, h);
	simd_float4x4 view = {.columns = {{1, 0, 0, 0}, {0, 0, -1, 0}, {0, 1, 0, 0}, {0, 0, 0, 1}}}; // world +y is the view's -z
	simd_float4x4 viewProj = simd_mul(projection, view), inverse = simd_inverse(viewProj);
	p.view = view;
	p.projection = projection;
	p.invViewProj = inverse;
	p.prevViewProj = viewProj;
	p.grid = (simd_float4){(float)-camera.x, (float)-camera.y, (float)-camera.z, n};
	p.settings = (simd_float4){1, 0, 0, 0};
	p.sun = (simd_float4){0};
	p.sky = (simd_float4){.2f, .25f, .4f, 0};
	p.lightDir = (simd_float4){0, 1, 0, 0};
	p.control = (simd_uint4){1, 1, 0, 1};
	_Float16 *material = malloc((size_t)w * h * 8);
	float *z = malloc((size_t)w * h * 4);
	bool *interior = calloc((size_t)w * h, 1);
	memset(material, 0, (size_t)w * h * 8);
	memset(z, 0, (size_t)w * h * 4);
	int covered = 0;
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = x + y * w;
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (x + .5f) / w - 1, 2 * (y + .5f) / h - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			if (d.y <= .05) continue;
			double t = (24 - camera.y) / d.y;
			simd_double3 at = camera + t * d;
			if (at.x <= 0 || at.z <= 0 || at.x >= n || at.z >= n) continue;
			simd_float4 clip = simd_mul(viewProj, (simd_float4){(float)(t * d.x), (float)(t * d.y), (float)(t * d.z), 1});
			z[i] = clip.z / clip.w;
			uint16_t bits = (uint16_t)((10u << 11) | 2047u); // giPackGuide: face -Y (3), foliage, full coverage
			for (int k = 0; k < 3; k++) material[4 * i + k] = (_Float16)a[k];
			memcpy(material + 4 * i + 3, &bits, 2);
			interior[i] = fabs(at.x - round(at.x)) > .05 && fabs(at.z - round(at.z)) > .05;
			covered += interior[i];
		}
	check(covered > w * h / 4, "the canopy's underside fills the view");
	const struct { int leaf; float slider; } cases[] = {{0, 1}, {1, 1}, {1, 0}, {1, 2}};
	for (size_t c = 0; c < sizeof cases / sizeof *cases; c++) {
		double share = .5 * cases[c].slider;
		mc_gipixel_leaf_transmit(s, (float)share);
		GiPixelParams q = p;
		if (cases[c].leaf) q.control.x |= GI_TEST_LEAF_LIGHT;
		double sum[3] = {0};
		long count = 0;
		float peak = 0;
		const int frames = 48;
		for (int f = 0; f < frames; f++) {
			highlightUpload(s, enc, depth, scene, material, z);
			q.control.z = 3000 + f;
			q.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &q) >= 1, "resolve the leaf receivers");
			finish(enc);
			float *raw = pixels(enc, s->raw);
			for (int y = 0; y < s->h; y++)
				for (int x = 0; x < s->w; x++) {
					int px = (int)((x + .5) * w / s->w), py = (int)((y + .5) * h / s->h);
					const float *r = raw + 4 * ((size_t)y * s->w + x);
					if (!interior[px + py * w] || r[3] < .5f) continue;
					for (int k = 0; k < 3; k++) {
						check(isfinite(r[k]), "finite leaf receivers");
						sum[k] += r[k];
					}
					peak = fmaxf(peak, r[1]);
					count++;
				}
			free(raw);
		}
		check(count > (long)frames * s->w * s->h / 8, "leaf receivers are traced");
		bool passes = cases[c].leaf && share > 0;
		printf("TRANSLUCENT leaf receivers %s, Leaf light %.0f%%: raw", cases[c].leaf ? "with light through them" : "without", 100 * cases[c].slider);
		for (int k = 0; k < 3; k++) {
			double mean = sum[k] / count, want = passes ? fmin(share, (1 - a[k]) / a[k]) * a[k] * p.sky[k] : 0;
			printf(" %.4f (reference %.4f)", mean, want);
			if (passes) {
				check(fabs(mean - want) < .04 * want, "a visible leaf takes min(.5 x Leaf light, (1 - a) / a) x a of the light at its far face");
				check(mean <= (1 - a[k]) * p.sky[k] * 1.04, "a visible leaf passes on at most what reflection leaves");
			} else
				check(mean < 1e-6, "without the switch, or at Leaf light 0, a visible leaf passes nothing on");
		}
		printf(", %ld texel frames, brightest green %.3f\n", count, peak);
	}
	mc_gipixel_leaf_transmit(s, .5f);
	free(material);
	free(z);
	free(interior);
}
// (f) Lamp changes: the black room without its torch, settled; the torch placed, then removed. On the publishing frame the
// texels the change can reach start anew, so the volume's light over the lit faces must reach 90% of the CPU's direct light
// within two frames of the torch being placed, and fall below 10% of it within two frames of its removal. A held view whose
// scene is published again without a change must give the same volume as one never republished.
static void trLampEdits(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams on,
                        GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	const float none[3] = {0, 0, 0};
	trScene(cells, n, 0, none);
	size_t faces = (size_t)n * n * n * 6;
	float *expect = calloc(faces, sizeof(float));
	double total = 0;
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				if (trSolid(cells, n, x, y, z)) continue;
				double q[3] = {x + .5, y + .5, z + .5}, d2 = 0, e[3];
				for (int k = 0; k < 3; k++) d2 += (q[k] - trTorch[k]) * (q[k] - trTorch[k]);
				for (int face = 0; face < 6; face++)
					if (d2 <= 144 && d2 >= 2 && trExpected(cells, n, q, face, e) && e[0] > 0) {
						expect[(((size_t)z * n + y) * n + x) * 6 + face] = (float)e[0];
						total += e[0];
					}
			}
	// the share of the lit faces' expected light the volume holds
	#define TR_SHARE(vol) ({ double got_ = 0; \
		for (int z_ = 0; z_ < n; z_++) for (int y_ = 0; y_ < n; y_++) for (int x_ = 0; x_ < n; x_++) for (int f_ = 0; f_ < 6; f_++) \
			if (expect[(((size_t)z_ * n + y_) * n + x_) * 6 + f_] > 0) got_ += trTexel(vol, n, x_, y_, z_, f_)[0]; \
		got_ / total; })
	trScene(cells, n, 3, none);
	publish(g, cells, gp);
	trResolve(s, g, enc, scene, depth, &on, 7000, true);
	for (int f = 1; f < 12; f++) trResolve(s, g, enc, scene, depth, &on, 7000 + f, false);
	int placed = -1, removed = -1;
	double after[2][6];
	trScene(cells, n, 0, none);
	publish(g, cells, gp);
	for (int f = 0; f < 6; f++) {
		trResolve(s, g, enc, scene, depth, &on, 7012 + f, false);
		float *v = trVolume(enc, s->translucentLight);
		after[0][f] = TR_SHARE(v);
		free(v);
		if (placed < 0 && after[0][f] >= .9) placed = f + 1;
	}
	trScene(cells, n, 3, none);
	publish(g, cells, gp);
	for (int f = 0; f < 6; f++) {
		trResolve(s, g, enc, scene, depth, &on, 7018 + f, false);
		float *v = trVolume(enc, s->translucentLight);
		after[1][f] = TR_SHARE(v);
		free(v);
		if (removed < 0 && after[1][f] <= .1) removed = f + 1;
	}
	#undef TR_SHARE
	printf("TRANSLUCENT lamp edits: placed %.3f %.3f %.3f of the new light after 1-3 frames (90%% at frame %d); removed %.3f %.3f %.3f "
	       "left (10%% at frame %d)\n", after[0][0], after[0][1], after[0][2], placed, after[1][0], after[1][1], after[1][2], removed);
	check(placed >= 1 && placed <= 2, "translucent light reaches 90% of a placed torch's within two frames");
	check(removed >= 1 && removed <= 2, "translucent light loses 90% of a removed torch's within two frames");
	// held view: republished without a change against never republished
	trScene(cells, n, 0, none);
	publish(g, cells, gp);
	trResolve(s, g, enc, scene, depth, &on, 7100, true);
	for (int f = 1; f <= 12; f++) trResolve(s, g, enc, scene, depth, &on, 7100 + f, false);
	float *still = trVolume(enc, s->translucentLight);
	trResolve(s, g, enc, scene, depth, &on, 7100, true);
	for (int f = 1; f <= 12; f++) {
		if (f == 6) publish(g, cells, gp);
		trResolve(s, g, enc, scene, depth, &on, 7100 + f, false);
	}
	float *again = trVolume(enc, s->translucentLight);
	size_t bytes = faces * 16;
	printf("TRANSLUCENT held view across a publication without a change: %016llx then %016llx\n", trHash(still, bytes), trHash(again, bytes));
	check(memcmp(still, again, bytes) == 0, "a publication without a lamp change leaves the volume as it was");
	free(still);
	free(again);
	free(expect);
}
// (g) The volume follows the camera in a 64-block scene (it covers 32 blocks): placed around the camera, it stays while the
// camera moves a few blocks, then moves by whole blocks carrying its texels over (each world position keeps its light, bit
// for bit in the black room, whose direct light is exact), its corner in its last slice, and a receiver near the camera reads
// the light there before and after the move.
static void trFollow(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams on, GiParams *gp,
                     const char *dir) {
	const int n = 64, v = 32;
	GiCell *cells = calloc((size_t)n * n * n, sizeof(*cells));
	const float none[3] = {0, 0, 0};
	trScene(cells, n, 0, none);
	GiParams wide = *gp;
	wide.info[0] = n;
	publish(g, cells, &wide);
	GiPixelParams q = on;
	q.grid = (simd_float4){-12, -12, -16, n};
	trResolve(s, g, enc, scene, depth, &q, 8000, true);
	check(s->translucentLight && (int)s->translucentLight.width == v, "a 32-block volume in a 64-block scene");
	float *before = trVolume(enc, s->translucentLight);
	const float *corner = trTexel(before, v, 0, 0, 0, 6);
	printf("TRANSLUCENT follow: camera at 12,12,16 in a 64-block scene, volume corner %.0f,%.0f,%.0f\n", corner[0], corner[1], corner[2]);
	check(corner[0] == 0 && corner[1] == 0 && corner[2] == 0, "the volume lies around the camera, inside the scene");
	// a step within the slack keeps it; one beyond moves it
	q.grid.x = -14;
	trResolve(s, g, enc, scene, depth, &q, 8001, false);
	float *still = trVolume(enc, s->translucentLight);
	check(trTexel(still, v, 0, 0, 0, 6)[0] == 0, "two blocks of camera movement leave the volume where it was");
	q.grid.x = -26;
	trResolve(s, g, enc, scene, depth, &q, 8002, false);
	float *after = trVolume(enc, s->translucentLight);
	const float *moved = trTexel(after, v, 0, 0, 0, 6);
	int shift = (int)moved[0], same = 0, compared = 0;
	for (int z = 0; z < v; z++)
		for (int y = 0; y < v; y++)
			for (int x = 0; x + shift < v; x++)
				for (int face = 0; face < 6; face++) {
					compared++;
					same += !memcmp(trTexel(still, v, x + shift, y, z, face), trTexel(after, v, x, y, z, face), 16);
				}
	printf("TRANSLUCENT follow: camera at 26,12,16, volume corner %.0f,%.0f,%.0f; %d of %d carried faces unchanged\n", moved[0], moved[1],
	       moved[2], same, compared);
	check(shift == 26 - 16 && moved[1] == 0 && moved[2] == 0, "the volume moves to lie around the camera again");
	check(compared > 0 && same == compared, "a moved volume carries every world position's light over");
	// a receiver beside the camera, through the helper with the scene's corner only
	simd_float4 point = {14.5f + q.grid.x, 10.5f + q.grid.y, 16.5f + q.grid.z, 0}, normal = {-1, 0, 0, 0}, out;
	trProbe(enc, dir, s->translucentLight, (simd_float4){q.grid.x, q.grid.y, q.grid.z, 0}, &point, &normal, 1, &out);
	float *at = trTexel(after, v, 14 - shift, 10, 16, 0);
	printf("TRANSLUCENT follow: receiver at 14.5,10.5,16.5 reads %.4f (texel %.4f, weight %.2f)\n", out.x, at[0], out.w);
	check(out.w > .999 && fabsf(out.x - at[0]) < 1e-3f, "the helper finds the moved volume from its own corner");
	free(before);
	free(still);
	free(after);
	free(cells);
}
static void translucentTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                            GiCell *cells, GiParams *gp, const char *dir) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == TR_SIDE, "the translucent fixture uses the 32-block scene");
	p.grid = (simd_float4){-12, -12, -16, n}; // the eye at grid-local (12, 12, 16), in the room
	p.settings = (simd_float4){1, 0, 0, 3};
	p.control = (simd_uint4){1, 1, 0, 1};
	p.lightDir = (simd_float4){0, 1, 0, 0};
	p.sun = (simd_float4){0};
	p.sky = (simd_float4){0};
	p.moving = (simd_float4){0};
	simd_float4x4 view = shView(-4, 90), viewProj = simd_mul(p.projection, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	const float none[3] = {0, 0, 0};
	// (a) off, then on: the composed frame does not depend on the switch; off keeps and offers no volume
	trScene(cells, n, 0, none);
	publish(g, cells, gp);
	trResolve(s, g, enc, scene, depth, &p, 100, true);
	float *frame = pixels(enc, scene);
	uint64_t offHash = trHash(frame, (size_t)w * h * 16);
	free(frame);
	check(s->translucentLight == nil && currentTranslucentVolume == nil, "switched off, no volume is kept or offered");
	if (getenv("GI_TRANSLUCENT_HASH")) printf("TRANSLUCENT switch-off composed frame %016llx\n", offHash);
	GiPixelParams on = p;
	on.control.x |= GI_TEST_TRANSLUCENTS;
	trResolve(s, g, enc, scene, depth, &on, 100, true);
	frame = pixels(enc, scene);
	uint64_t onHash = trHash(frame, (size_t)w * h * 16);
	free(frame);
	check(s->translucentLight != nil && currentTranslucentVolume == s->translucentLight &&
	      (int)s->translucentLight.width == n && (int)s->translucentLight.depth == 7 * n + 1, "the resolve offers this frame's volume, six slabs, its corner and the glass blocks' marks");
	check(mc_gipixel_translucent_ready(s) == 1, "Java hears that the frame has the volume");
	printf("TRANSLUCENT switch: composed frame off %016llx, on %016llx\n", offHash, onHash);
	check(offHash == onHash, "the GI frame does not depend on the translucent switch");
	// (b) the room: direct light of the torch against the CPU
	float *vol = trVolume(enc, s->translucentLight);
	int judged = 0, lit = 0, dark = 0, shown = 0;
	double worst = 0, darkest = 0, brightest = 0;
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				if (trSolid(cells, n, x, y, z)) {
					for (int face = 0; face < 6; face++) check(trTexel(vol, n, x, y, z, face)[3] == 0, "solid cells take no part");
					continue;
				}
				double q[3] = {x + .5, y + .5, z + .5}, d2 = 0;
				for (int k = 0; k < 3; k++) d2 += (q[k] - trTorch[k]) * (q[k] - trTorch[k]);
				for (int face = 0; face < 6; face++) {
					const float *t = trTexel(vol, n, x, y, z, face);
					check(t[3] == 1 && isfinite(t[0]) && isfinite(t[1]) && isfinite(t[2]), "open cells hold a finite estimate");
					brightest = fmax(brightest, t[0] / trPower[0]);
					double e[3];
					if (d2 > 144 || d2 < 2 || !trExpected(cells, n, q, face, e)) continue;
					judged++;
					if (e[0] > 0) {
						lit++;
						for (int k = 0; k < 3; k++) {
							double err = fabs(t[k] - e[k]) / e[k];
							if (err > .03 && shown++ < 4)
								fprintf(stderr, "TRANSLUCENT texel %d,%d,%d face %d channel %d gpu %.4f cpu %.4f\n", x, y, z, face, k, t[k], e[k]);
							worst = fmax(worst, err);
						}
					} else if (e[0] == 0 && (face & 1 ? 1 : -1) * (trTorch[face >> 1] - q[face >> 1]) > 0) {
						dark++; // in the partition's shadow, facing the torch
						darkest = fmax(darkest, t[0]);
					}
				}
			}
	printf("TRANSLUCENT torch room: %d faces judged, %d lit worst %.2f%% off, %d facing the torch in shadow brightest %.2e\n",
	       judged, lit, 100 * worst, dark, darkest);
	check(lit > 3000 && dark > 300, "the room has lit and shadowed faces to judge");
	check(worst < .03, "the volume's light is the CPU's direct light within 3%");
	check(darkest < 1e-6, "faces in the partition's shadow get no light");
	check(brightest <= 1 / .25 + 1e-3, "no texel brighter than the torch allows (no specks)");
	// the receivers, through the helper: lit at a texel centre, in shadow, and between texels
	{
		enum { POINTS = 3 };
		const double local[POINTS][3] = {{12.5, 10.5, 16.5}, {20.5, 8.5, 16.5}, {12.0, 11.25, 15.75}};
		const int faces[POINTS] = {0, 0, 0}; // looking toward -X, at the torch's side for the first and the third
		simd_float4 pts[POINTS], nrm[POINTS], out[POINTS];
		for (int i = 0; i < POINTS; i++) {
			pts[i] = (simd_float4){(float)local[i][0] + p.grid.x, (float)local[i][1] + p.grid.y, (float)local[i][2] + p.grid.z, 0};
			nrm[i] = (simd_float4){-1, 0, 0, 0};
		}
		trProbe(enc, dir, s->translucentLight, (simd_float4){p.grid.x, p.grid.y, p.grid.z, 0}, pts, nrm, POINTS, out);
		// the CPU's trilinear blend of its own answers (all eight texels open and judged here)
		double expect[POINTS][3];
		for (int i = 0; i < POINTS; i++) {
			double b[3] = {local[i][0] - .5, local[i][1] - .5, local[i][2] - .5};
			int c0[3] = {(int)floor(b[0]), (int)floor(b[1]), (int)floor(b[2])};
			double f[3] = {b[0] - c0[0], b[1] - c0[1], b[2] - c0[2]};
			for (int k = 0; k < 3; k++) expect[i][k] = 0;
			for (int corner = 0; corner < 8; corner++) {
				int c[3] = {c0[0] + (corner & 1), c0[1] + ((corner >> 1) & 1), c0[2] + (corner >> 2)};
				double wgt = ((corner & 1) ? f[0] : 1 - f[0]) * ((corner >> 1) & 1 ? f[1] : 1 - f[1]) * ((corner >> 2) ? f[2] : 1 - f[2]);
				if (wgt <= 0) continue;
				double q[3] = {c[0] + .5, c[1] + .5, c[2] + .5}, e[3];
				check(trExpected(cells, n, q, faces[i], e), "the probe's texels are judged");
				for (int k = 0; k < 3; k++) expect[i][k] += wgt * e[k];
			}
		}
		printf("TRANSLUCENT receivers: lit %.4f (cpu %.4f, weight %.2f), shadowed %.2e (weight %.2f), between texels %.4f (cpu %.4f)\n",
		       out[0].x, expect[0][0], out[0].w, out[1].x, out[1].w, out[2].x, expect[2][0]);
		check(out[0].w > .999 && fabs(out[0].x - expect[0][0]) < .03 * expect[0][0], "a lit receiver takes the traced light, the CPU's");
		check(out[1].w > .999 && out[1].x < 1e-6 && expect[1][0] == 0, "a receiver in the partition's shadow gets none");
		check(out[2].w > .999 && fabs(out[2].x - expect[2][0]) < .03 * expect[2][0], "between texels the receiver takes the trilinear blend");
	}
	// (c) a held view: the same frames from a reset give the same volume
	for (int f = 1; f <= 12; f++) trResolve(s, g, enc, scene, depth, &on, 100 + f, false);
	float *first = trVolume(enc, s->translucentLight);
	trResolve(s, g, enc, scene, depth, &on, 100, true);
	for (int f = 1; f <= 12; f++) trResolve(s, g, enc, scene, depth, &on, 100 + f, false);
	float *second = trVolume(enc, s->translucentLight);
	size_t bytes = (size_t)n * n * 6 * n * 16;
	printf("TRANSLUCENT held view: volume %016llx then %016llx\n", trHash(first, bytes), trHash(second, bytes));
	check(memcmp(first, second, bytes) == 0, "a held view's frames repeat bit for bit from a reset");
	free(first);
	free(second);
	free(vol);
	// (d) light through leaves
	const float leaves[2][3] = {{.3f, .7f, .2f}, {.9f, .9f, .9f}};
	GiPixelParams day = on;
	day.sun = (simd_float4){3, 2.8f, 2.5f, 0};
	day.lightDir = (simd_float4){0, 1, 0, 0};
	day.settings.w = 0;
	day.grid = (simd_float4){-16, -10, -16, n};
	trLeafDetails(g);
	static double trShares[5 * 400];
	// cases: leaf colour, switch, the Leaf light slider (the share is .5 of it, as the author's back light)
	const struct { int kind, leaf; float slider; } cases[] = {{0, 0, 1}, {0, 1, 1}, {0, 1, 0}, {0, 1, 2}, {0, 1, 3}, {1, 0, 1}, {1, 1, 1}};
	int published = -1;
	for (size_t c = 0; c < sizeof cases / sizeof *cases; c++) {
		int kind = cases[c].kind, leaf = cases[c].leaf;
		double share = .5 * cases[c].slider;
		if (published != kind) {
			trScene(cells, n, 1, leaves[kind]);
			publish(g, cells, gp);
			published = kind;
		}
		mc_gipixel_leaf_transmit(s, (float)share);
		{
			GiPixelParams q = day;
			if (leaf) q.control.x |= GI_TEST_LEAF_LIGHT;
			trResolve(s, g, enc, scene, depth, &q, 1000, true);
			int updates = getenv("GI_TRANSLUCENT_UPDATES") ? atoi(getenv("GI_TRANSLUCENT_UPDATES")) : 48;
			for (int f = 1; f < 6 * updates; f++) trResolve(s, g, enc, scene, depth, &q, 1000 + f, false);
			float *v = trVolume(enc, s->translucentLight);
			// Up faces under the middle of the canopy, five layers: each against its own reference, the mean ratio and its
			// standard error per channel (the volume is a running mean of single-path estimates).
			double sum[3] = {0}, squares[3] = {0}, got[3] = {0}, want[3] = {0};
			int count = 0;
			for (int y = 8; y <= 12; y++)
				for (int z = 6; z < 26; z++)
					for (int x = 6; x < 26; x++) {
						int cell = (y - 8) * 400 + (z - 6) * 20 + (x - 6);
						if (!trShares[cell]) {
							double at[3] = {x + .5, y + .5, z + .5};
							trShares[cell] = trCanopyShare(at, n);
						}
						const float *t = trTexel(v, n, x, y, z, 3);
						for (int k = 0; k < 3; k++) {
							double a = leaves[kind][k], expect = fmin(share, (1 - a) / a) * a * day.sun[k] * trShares[cell];
							check(isfinite(t[k]) && t[k] <= 3 * (1 - a) * day.sun[k] + 1e-3, "no face far above what the leaf leaves of the light (no specks)");
							got[k] += t[k];
							want[k] += expect;
							if (expect > 0) {
								sum[k] += t[k] / expect;
								squares[k] += (t[k] / expect) * (t[k] / expect);
							}
						}
						count++;
					}
			bool passes = leaf && share > 0;
			printf("TRANSLUCENT leaves %.1f,%.1f,%.1f %s, Leaf light %.0f%%: up faces under the canopy %.4f %.4f %.4f, reference %.4f %.4f %.4f",
			       leaves[kind][0], leaves[kind][1], leaves[kind][2], leaf ? "with light through them" : "without", 100 * cases[c].slider,
			       got[0] / count, got[1] / count, got[2] / count, passes ? want[0] / count : 0, passes ? want[1] / count : 0, passes ? want[2] / count : 0);
			for (int k = 0; k < 3; k++) {
				double mean = sum[k] / count, error = sqrt(fmax(squares[k] / count - mean * mean, 0) / count);
				if (passes) printf("%s ratio %.3f +- %.3f", k ? "," : ";", mean, error);
				double a = leaves[kind][k];
				if (passes) check(fabs(mean - 1) < fmax(.04, 4 * error) && error < .03, "leaves pass on min(.5 x Leaf light x a, 1 - a) of the sun, tinted by the leaf");
				if (passes) check(mean * fmin(share, (1 - a) / a) * a <= (1 - a) * (1 + fmax(.04, 4 * error)), "transmitted plus reflected at most what arrived");
				else check(got[k] < 1e-6, "without the leaf switch, or at Leaf light 0, nothing passes through leaves");
			}
			printf("\n");
			free(v);
		}
	}
	mc_gipixel_leaf_transmit(s, .5f);
	trLeafReceivers(s, g, enc, scene, depth, on, cells, gp, leaves[0]);
	trLampEdits(s, g, enc, scene, depth, on, cells, gp);
	trFollow(s, g, enc, scene, depth, on, gp, dir);
}
// ABBA blocks of `frames` frames, switch bit off (A) and on (B); the last quarter of each block is read (the readout smooths).
static void trCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, uint32_t bit,
                   const char *label) {
	int pairs = getenv("GI_TRANSLUCENT_PAIRS") ? atoi(getenv("GI_TRANSLUCENT_PAIRS")) : 6, frames = 48;
	double stage[2] = {0}, trace[2] = {0}, total[2] = {0};
	int counted[2] = {0};
	for (int i = 0; i < 2 * pairs; i++) {
		int state = (i % 4 == 0 || i % 4 == 3) ? 0 : 1; // A B B A
		GiPixelParams q = p;
		if (state) q.control.x |= bit;
		for (int f = 0; f < frames; f++) {
			trResolve(s, g, enc, scene, depth, &q, (uint32_t)(5000 + i * frames + f), f == 0);
			float v[GI_TIMING_VALUES];
			if (f >= frames * 3 / 4 && mc_gi_timing_read(v, GI_TIMING_VALUES)) {
				stage[state] += v[GI_TIMING_TRANSLUCENT];
				trace[state] += v[GI_TIMING_TRACE];
				total[state] += v[GI_TIMING_TOTAL];
				counted[state]++;
			}
		}
	}
	for (int k = 0; k < 2; k++) counted[k] = counted[k] ? counted[k] : 1;
	printf("TRANSLUCENT cost, %s, trace grid %dx%d: translucent stage off %.3f on %.3f ms, trace off %.3f on %.3f ms, GI total off %.3f on %.3f ms (x%.3f)\n",
	       label, s->w, s->h, stage[0] / counted[0], stage[1] / counted[1], trace[0] / counted[0], trace[1] / counted[1],
	       total[0] / counted[0], total[1] / counted[1], (total[1] / counted[1]) / fmax(total[0] / counted[0], 1e-9));
}
static void translucentCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                            GiCell *cells, GiParams *gp) {
	if (!mc_gi_timing_on) mc_gi_timing_enable(1);
	p.settings = (simd_float4){1, 0, 2, 3};
	p.control = (simd_uint4){1, 2, 0, 1};
	// the fixture's lit house scene as published, then a leaf canopy in daylight
	trCost(s, g, enc, scene, depth, p, GI_TEST_TRANSLUCENTS, "translucent light, house");
	const float leaf[3] = {.3f, .7f, .2f};
	trLeafDetails(g);
	trScene(cells, gp->info[0], 1, leaf);
	publish(g, cells, gp);
	GiPixelParams day = p;
	day.sun = (simd_float4){3, 2.8f, 2.5f, 0};
	day.lightDir = simd_normalize((simd_float4){.3f, .9f, .2f, 0});
	day.sky = (simd_float4){.2f, .25f, .4f, 0};
	day.grid = (simd_float4){-16, -10, -16, gp->info[0]};
	trCost(s, g, enc, scene, depth, day, GI_TEST_LEAF_LIGHT, "light through leaves, under a canopy");
	trCost(s, g, enc, scene, depth, day, GI_TEST_TRANSLUCENTS, "translucent light, under a canopy");
}
