// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_PANE_LIGHT_ONLY: traced light on glass panes' faces (mcopt.shade.ptgi.test.paneLight, mc_gipixel_pane_light; the
// translucent light volume of mcgitranslucent.h and ptgi_translucent.metal, read by giTranslucentFaceLight in
// ptgi_guides.metal as the translucent terrain reads it). Panes are drawn after composition with the author's lighting, whose
// sky and block light follow vanilla's flood fill, which passes through glass: a pane between a lamp-lit room and a dark one
// was as bright on the dark side as on the lit one. Needs translucent.h (its scene helpers and the CPU's direct light).
//
// Checks:
// (a) off, no volume is kept or offered (the panes keep the raster's light); on without the translucents preview the volume
//     is offered, its corner texel says only panes read it (w 2), the particles are not told of it, and the composed frame
//     is the one composed with the switch off.
// (b) a pane window in the closed wall between the black torch room's two halves (no bounce): on the lamp's side a pane's
//     glass face takes the CPU's direct light at the face (the trilinear blend of the texels it reads, within 3%, and the
//     light an opaque face at that place gets, within 5%), on the dark side none, as the wall beside it there; a face on a
//     block face (a glass block's, ice's) or at 6/16 (a nether portal's) takes nothing from the volume while only panes
//     read it, and with the translucents preview on as well every face reads it again.
// (c) the same window of blue stained panes: the lamp side's faces the CPU's light within 3% per channel, the pane's own texel
//     seeing the lamp through half the bar (1/16 of glass: at least .85 of the clear window's), the dark side none, and the dark room's far wall the light through the bar,
//     2^-(density x 2/16), within 3% per channel.
// (d) a pane window in the wall of a black closed room under the sky: the outside faces take between .7 and 1 of what a
//     face in front of the wall takes (they sit 7/16 deep in the wall), the inside faces none; under the sun alone the volume
//     holds nothing (the sun on a pane stays the author's, with his shadow map, as on every receiver).
// GI_PANE_LIGHT_BASE=1 runs the checks with the switch off, as before it: (b) fails at the dark side, which keeps the raster.
// GI_PANE_LIGHT_COST=1: the translucent stage, the trace and the GI total with the switch off and on, ABBA, in the suite's
// lit house as published.
enum { PL_WINDOW_Y0 = 11, PL_WINDOW_Z0 = 15, PL_WINDOW = 3, PL_WALL = 16, PL_PANE_ID = 7, PL_BLOCK_ID = 9 };
// The glass kinds by block state id as ShadeGiMaterials.glassIds gives them (a byte per id, 1 a block, 2 a pane with its
// arms above): the cells name a clear pane's or clear glass block's state in sky.y and carry no other mark.
static void plGlassIds(void) {
	uint8_t kinds[PL_BLOCK_ID + 1] = {0};
	kinds[PL_PANE_ID] = 2 | 12 << 4;
	kinds[PL_BLOCK_ID] = 1;
	mc_gipixel_glass_ids(kinds, PL_BLOCK_ID + 1);
}
static const float plBlue[3] = {2.0f, 1.2f, .2f}; // base-2 optical depth per block of the stained case's glass

// kind 0: the black torch room of translucent.h with a full partition at x 16 and a 3x3 window of panes in it (y 11-13,
// z 15-17, arms north and south, so their glass faces look along x), stained with plBlue when `stained`; kind 1: open sky
// over a black floor (y <= 3), and a closed black room (x 16-28, y 4-14, z 10-23) whose -X wall (x 16) has the window
// (y 6-8, z 15-17). Clear dry panes leave their cells empty, as writeGlass does.
static void plScene(GiCell *cells, int n, int kind, bool stained, bool blocks) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	int wy0 = kind == 0 ? PL_WINDOW_Y0 : 6;
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool window = x == PL_WALL && y >= wy0 && y < wy0 + PL_WINDOW && z >= PL_WINDOW_Z0 && z < PL_WINDOW_Z0 + PL_WINDOW;
				if (kind == 0) {
					bool inside = x >= 4 && x < 28 && y >= 4 && y < 20 && z >= 4 && z < 28;
					if (!inside || (x == PL_WALL && !window)) c->albedo[3] = 1; // black: no bounce
				} else {
					bool shell = x >= PL_WALL && x <= 28 && y >= 3 && y <= 15 && z >= 9 && z <= 24;
					bool hollow = x > PL_WALL && x < 28 && y > 3 && y < 15 && z > 9 && z < 24;
					c->sky[0] = shell ? 0 : 1;
					if (y <= 3 || (shell && !hollow && !window)) c->albedo[3] = 1;
				}
				if (window) c->sky[1] = blocks ? PL_BLOCK_ID : PL_PANE_ID;
				if (window && stained) {
					for (int k = 0; k < 3; k++) c->albedo[k] = plBlue[k];
					c->sky[2] = 3;  // a pane
					c->sky[3] = 12; // arms north and south
				}
			}
	if (kind == 0) {
		GiCell *t = cells + giIndex((int)trTorch[0], (int)trTorch[1], (int)trTorch[2], n);
		for (int k = 0; k < 3; k++) t->emission[k] = (float)trPower[k];
		t->emission[3] = 1;
	}
}
// giTranslucentFaceLight (ptgi_guides.metal) at camera-relative face points, as the translucent terrain calls it; with
// corner.w above 0, giTranslucentLight half a block in front of them instead, as every face read the volume before.
static const char *plProbeSource =
	"kernel void pl_probe(texture3d<half> volume [[texture(0)]], device const float4 *points [[buffer(0)]],\n"
	"                     device const float4 *normals [[buffer(1)]], constant float4 &corner [[buffer(2)]],\n"
	"                     device float4 *out [[buffer(3)]], uint i [[thread_position_in_grid]]) {\n"
	"	out[i] = corner.w > 0 ? giTranslucentLight(volume, corner.xyz, points[i].xyz + .5 * normals[i].xyz, normals[i].xyz)\n"
	"	                      : giTranslucentFaceLight(volume, corner.xyz, points[i].xyz, normals[i].xyz);\n"
	"}\n";
static void plProbe(Enc *enc, const char *dir, id<MTLTexture> volume, simd_float4 corner, const simd_float4 *points,
                    const simd_float4 *normals, int count, simd_float4 *out) {
	static id<MTLComputePipelineState> k;
	if (!k) {
		NSString *guides = [NSString stringWithContentsOfFile:[@(dir) stringByAppendingPathComponent:@"ptgi_guides.metal"]
		                                             encoding:NSUTF8StringEncoding error:NULL];
		check(guides != nil, "read ptgi_guides.metal");
		NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n%@\n%s", guides, plProbeSource];
		NSError *e = nil;
		id<MTLLibrary> lib = [[enc->ctx->device newLibraryWithSource:source options:nil error:&e] autorelease];
		check(lib != nil, e.localizedDescription.UTF8String ?: "pane probe library");
		k = [enc->ctx->device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"pl_probe"] autorelease] error:&e];
		check(k != nil, "pane probe pipeline");
	}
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
// The CPU's light for face `face` at grid-local q read as the volume is read there: the trilinear blend of the texel centres
// around q, open cells only, renormalised (giTranslucentLight divides by the blended validity). False if a corner is left out.
// tint: the stained case's glass, through which a texel inside a pane's bar (x 16, at its middle) sees the torch: half the
// bar, (1/16) / |d.x| of glass (NULL: clear).
static bool plBlend(const GiCell *cells, int n, const double q[3], int face, double out[3], const float *tint) {
	double b[3] = {q[0] - .5, q[1] - .5, q[2] - .5}, weight = 0;
	int c0[3] = {(int)floor(b[0]), (int)floor(b[1]), (int)floor(b[2])};
	double f[3] = {b[0] - c0[0], b[1] - c0[1], b[2] - c0[2]};
	for (int k = 0; k < 3; k++) out[k] = 0;
	for (int corner = 0; corner < 8; corner++) {
		int c[3] = {c0[0] + (corner & 1), c0[1] + ((corner >> 1) & 1), c0[2] + (corner >> 2)};
		double w = ((corner & 1) ? f[0] : 1 - f[0]) * ((corner >> 1) & 1 ? f[1] : 1 - f[1]) * ((corner >> 2) ? f[2] : 1 - f[2]);
		if (w <= 0 || trSolid(cells, n, c[0], c[1], c[2])) continue;
		double at[3] = {c[0] + .5, c[1] + .5, c[2] + .5}, e[3];
		if (!trExpected(cells, n, at, face, e)) return false;
		if (tint && c[0] == PL_WALL) {
			double d[3], len = 0;
			for (int k = 0; k < 3; k++) d[k] = trTorch[k] - at[k], len += d[k] * d[k];
			double chord = (1. / 16) / (fabs(d[0]) / sqrt(len));
			for (int k = 0; k < 3; k++) e[k] *= exp2(-tint[k] * chord);
		}
		for (int k = 0; k < 3; k++) out[k] += w * e[k];
		weight += w;
	}
	if (weight <= 0) return false;
	for (int k = 0; k < 3; k++) out[k] /= weight;
	return true;
}
static bool plBase(void) { return getenv("GI_PANE_LIGHT_BASE") != NULL; }
static void plResolve(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, uint32_t frame,
                      bool reset) {
	mc_gipixel_pane_light(s, plBase() ? 0 : 1);
	trResolve(s, g, enc, scene, depth, p, frame, reset);
}
// The pane faces of the window: lamp side (normal -X, the bar's face at 7/16) and the far side (+X, at 9/16), at the window's
// centre and off it, as camera-relative points. Returns the count.
enum { PL_POINTS = 5 };
static const double plSpots[PL_POINTS][2] = {{12.5, 16.5}, {11.5, 15.5}, {13.25, 17.6}, {12.0, 16.0}, {11.8, 17.3}};
static void plFaces(GiPixelParams p, int wy0, bool lampSide, simd_float4 *pts, simd_float4 *nrm, double local[][3]) {
	double offset = PL_WINDOW_Y0 - wy0;
	for (int i = 0; i < PL_POINTS; i++) {
		local[i][0] = PL_WALL + (lampSide ? 7. : 9.) / 16;
		local[i][1] = plSpots[i][0] - offset;
		local[i][2] = plSpots[i][1];
		pts[i] = (simd_float4){(float)local[i][0] + p.grid.x, (float)local[i][1] + p.grid.y, (float)local[i][2] + p.grid.z, 0};
		nrm[i] = (simd_float4){lampSide ? -1 : 1, 0, 0, 0};
	}
}
// (e) Walking toward a window: in a 64-block scene the camera walks along x toward a pane face 20 blocks ahead, a quarter
// block a frame; the volume follows it in steps of up to five blocks. The weight a pane's face takes the volume's light
// with must change by at most .16 from one frame to the next (its fade over the last 2.5 blocks of 8 from the camera), where
// reading the volume as other faces do (its own fade over its last blocks) jumps from the raster's light to the traced.
static void plWalk(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiParams *gp,
                   const char *dir) {
	const int n = 64;
	GiCell *cells = calloc((size_t)n * n * n, sizeof(*cells)); // open, dark: only the weights are read
	cells[giIndex(44, 32, 32, n)].sky[1] = PL_PANE_ID; // the pane (a clear one: named by its state alone)
	GiParams wide = *gp;
	wide.info[0] = n;
	publish(g, cells, &wide);
	const double pane[3] = {44 + 7. / 16, 32.5, 32.5};
	double worst = 0, worstOld = 0, previous = -1, previousOld = -1, full = 0, gone = 0;
	for (int step = 0; step <= 80; step++) {
		double cx = 24 + .25 * step;
		GiPixelParams q = p;
		q.grid = (simd_float4){(float)-cx, -32.5f, -32.5f, n};
		plResolve(s, g, enc, scene, depth, &q, (uint32_t)(4000 + step), step == 0);
		simd_float4 at = {(float)(pane[0] - cx), 0, 0, 0}, normal = {-1, 0, 0, 0}, now, old;
		plProbe(enc, dir, currentTranslucentVolume, (simd_float4){q.grid.x, q.grid.y, q.grid.z, 0}, &at, &normal, 1, &now);
		plProbe(enc, dir, currentTranslucentVolume, (simd_float4){q.grid.x, q.grid.y, q.grid.z, 1}, &at, &normal, 1, &old);
		if (previous >= 0) {
			worst = fmax(worst, fabs(now.w - previous));
			worstOld = fmax(worstOld, fabs(old.w - previousOld));
		}
		previous = now.w;
		previousOld = old.w;
		double d = pane[0] - cx;
		if (d <= 5.5) full = fmin(full == 0 ? 1 : full, now.w);
		if (d >= 8) gone = fmax(gone, now.w);
	}
	printf("PANE walking toward a window: largest change of a pane face's weight between frames %.3f (read as other faces: %.3f); "
	       "within 5.5 blocks at least %.3f, beyond 8 at most %.3f\n", worst, worstOld, full, gone);
	check(worst <= .16, "a pane takes the traced light gradually as the camera comes near, with no step as the volume moves");
	check(full > .999 && gone < 1e-6, "a pane takes all of the traced light within 5.5 blocks and none beyond 8");
	free(cells);
}
static void paneLightTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          GiCell *cells, GiParams *gp, const char *dir) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == TR_SIDE, "the pane fixture uses the 32-block scene");
	p.grid = (simd_float4){-12, -12, -16, n}; // the eye at grid-local (12, 12, 16), on the lamp's side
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
	simd_float4 corner = {p.grid.x, p.grid.y, p.grid.z, 0};
	plGlassIds();
	// (a) off, then on
	plScene(cells, n, 0, false, false);
	publish(g, cells, gp);
	mc_gipixel_pane_light(s, 0);
	trResolve(s, g, enc, scene, depth, &p, 100, true);
	float *frame = pixels(enc, scene);
	uint64_t offHash = trHash(frame, (size_t)w * h * 16);
	free(frame);
	check(s->translucentLight == nil && currentTranslucentVolume == nil, "switched off, no volume is kept or offered: panes keep the raster's light");
	plResolve(s, g, enc, scene, depth, &p, 100, true);
	frame = pixels(enc, scene);
	uint64_t onHash = trHash(frame, (size_t)w * h * 16);
	free(frame);
	printf("PANE switch: composed frame off %016llx, on %016llx\n", offHash, onHash);
	check(offHash == onHash, "the GI frame does not depend on the pane switch");
	id<MTLTexture> volume = currentTranslucentVolume;
	if (!plBase()) {
		check(volume != nil && volume == s->translucentLight && (int)volume.width == n, "the resolve offers the volume for panes");
		check(mc_gipixel_translucent_ready(s) == 0, "the particles are not told of a volume only panes read");
		float *v = trVolume(enc, volume);
		printf("PANE volume corner %.0f,%.0f,%.0f, readers %.0f (2: panes alone)\n", v[4 * (size_t)n * n * 6 * n], v[4 * (size_t)n * n * 6 * n + 1],
		       v[4 * (size_t)n * n * 6 * n + 2], v[4 * (size_t)n * n * 6 * n + 3]);
		check(v[4 * (size_t)n * n * 6 * n + 3] == 2, "the volume's corner says only panes read it");
		free(v);
	}
	// (b) the clear window between the lamp's half and the dark half
	simd_float4 pts[PL_POINTS], nrm[PL_POINTS], lit[PL_POINTS], dark[PL_POINTS];
	double local[PL_POINTS][3];
	plFaces(p, PL_WINDOW_Y0, true, pts, nrm, local);
	if (volume) plProbe(enc, dir, volume, corner, pts, nrm, PL_POINTS, lit);
	else memset(lit, 0, sizeof lit);
	double worst = 0, worstFace = 0, litMean = 0;
	for (int i = 0; i < PL_POINTS; i++) {
		double blend[3], face[3];
		check(plBlend(cells, n, local[i], 0, blend, NULL) && trExpected(cells, n, local[i], 0, face), "the pane faces' answers are judged");
		for (int k = 0; k < 3; k++) {
			worst = fmax(worst, fabs(lit[i][k] - blend[k]) / blend[k]);
			worstFace = fmax(worstFace, fabs(lit[i][k] - face[k]) / face[k]);
		}
		litMean += lit[i].x / PL_POINTS;
		if (i == 0)
			printf("PANE lamp side at the window's centre: %.4f %.4f %.4f (weight %.2f); trilinear cpu %.4f, an opaque face there %.4f\n",
			       lit[i].x, lit[i].y, lit[i].z, lit[i].w, blend[0], face[0]);
	}
	plFaces(p, PL_WINDOW_Y0, false, pts, nrm, local);
	if (volume) plProbe(enc, dir, volume, corner, pts, nrm, PL_POINTS, dark);
	else memset(dark, 0, sizeof dark);
	double darkest = 0, darkWeight = 1;
	for (int i = 0; i < PL_POINTS; i++) {
		double face[3];
		check(trExpected(cells, n, local[i], 1, face) && face[0] == 0, "the dark side's faces get no direct light on the CPU");
		darkest = fmax(darkest, fmax(dark[i].x, fmax(dark[i].y, dark[i].z)));
		darkWeight = fmin(darkWeight, dark[i].w);
	}
	// the wall beside the window on the dark side, an opaque receiver facing +X at x 17 (the CPU: no light), and on the lamp side
	double wallDark[3] = {0}, wallLit[3] = {0}, wallAt[2][3] = {{PL_WALL + 1.06, 12.5, 14.5}, {PL_WALL - .06, 12.5, 14.5}};
	check(trExpected(cells, n, wallAt[0], 1, wallDark) && trExpected(cells, n, wallAt[1], 0, wallLit), "the walls beside the window are judged");
	printf("PANE clear window, %d faces a side: lamp side worst %.2f%% off the trilinear cpu, %.2f%% off an opaque face's light; "
	       "dark side brightest %.2e (weight %.2f, the wall beside it %.2e); lamp-side wall beside it %.4f\n",
	       PL_POINTS, 100 * worst, 100 * worstFace, darkest, darkWeight, wallDark[0], wallLit[0]);
	check(darkWeight > .999, "the pane's dark side takes the traced light, not the raster's (which vanilla's flood fill makes its lit side's)");
	check(darkest <= 1e-6 + wallDark[0] && darkest <= .01 * litMean, "the pane's dark side is as dark as the wall beside it");
	for (int i = 0; i < PL_POINTS; i++) check(lit[i].w > .999, "the pane's lamp side takes the traced light");
	check(worst < .03, "the pane's lamp side is the CPU's light, read as the volume is read");
	check(worstFace < .05, "the pane's lamp side gets the light an opaque face in its place gets");
	// faces that are not a pane's: on a block face (a glass block, ice) and at 6/16 (a nether portal)
	{
		simd_float4 other[2] = {{PL_WALL + p.grid.x, 12.5f + p.grid.y, 16.5f + p.grid.z, 0},
		                        {PL_WALL + 6.f / 16 + p.grid.x, 12.5f + p.grid.y, 16.5f + p.grid.z, 0}};
		simd_float4 on[2] = {{-1, 0, 0, 0}, {-1, 0, 0, 0}}, got[2] = {0};
		if (volume) plProbe(enc, dir, volume, corner, other, on, 2, got);
		printf("PANE faces not a pane's while only panes read the volume: block face weight %.2f, at 6/16 %.2f\n", got[0].w, got[1].w);
		check(got[0].w == 0 && got[1].w == 0, "only a pane's faces read a volume made for panes");
		GiPixelParams both = p;
		both.control.x |= GI_TEST_TRANSLUCENTS;
		plResolve(s, g, enc, scene, depth, &both, 100, true);
		float *v = trVolume(enc, s->translucentLight);
		float readers = v[4 * (size_t)n * n * 6 * n + 3];
		free(v);
		plProbe(enc, dir, currentTranslucentVolume, corner, other, on, 2, got);
		simd_float4 again[PL_POINTS];
		plFaces(p, PL_WINDOW_Y0, true, pts, nrm, local);
		plProbe(enc, dir, currentTranslucentVolume, corner, pts, nrm, PL_POINTS, again);
		printf("PANE with the translucents preview too: readers %.0f, block face weight %.2f, pane face %.4f (panes alone %.4f)\n", readers,
		       got[0].w, again[0].x, lit[0].x);
		check(readers == 1 && got[0].w > .999 && mc_gipixel_translucent_ready(s) == 1, "with the translucents preview every face reads the volume");
		check(again[0].x == lit[0].x, "a pane's face reads the volume alike with the preview");
	}
	// texels with no glass within a cell are not estimated (0, validity 0); those beside the window are. Only the texels within
	// 11 blocks of the camera are dispatched (the rest are read by no glass face and keep whatever they held)
	if (!plBase()) {
		plResolve(s, g, enc, scene, depth, &p, 100, true);
		float *v = trVolume(enc, currentTranslucentVolume);
		int estimated = 0, open = 0;
		for (int z = 0; z < n; z++)
			for (int y = 0; y < n; y++)
				for (int x = 0; x < n; x++) {
					if (trSolid(cells, n, x, y, z) || abs(x - 12) > 11 || abs(y - 12) > 11 || abs(z - 16) > 11) continue;
					open++;
					estimated += trTexel(v, n, x, y, z, 0)[3] > 0;
				}
		bool beside = trTexel(v, n, PL_WALL - 1, 12, 16, 0)[3] == 1 && trTexel(v, n, PL_WALL, 12, 16, 1)[3] == 1;
		printf("PANE texels estimated: %d of %d open within 11 blocks of the camera (those within a cell of the window)\n", estimated, open);
		free(v);
		check(beside && estimated == 2 * 5 * 5 + 3 * 3 && estimated < open / 20, "only the texels a glass face reads are estimated");
	}
	// (b2) the same window of clear glass blocks (named by their state alone): a block's face reads the volume half a block in
	// front of it, as the preview reads every face, and is dark on the dark side; the partition's face beside it reads nothing
	plScene(cells, n, 0, false, true);
	publish(g, cells, gp);
	plResolve(s, g, enc, scene, depth, &p, 150, true);
	{
		double worstBlock = 0, darkBlock = 0, minWeight = 1;
		for (int side = 0; side < 2; side++) {
			simd_float4 bp[PL_POINTS], bn[PL_POINTS], got[PL_POINTS];
			double bl[PL_POINTS][3];
			for (int i = 0; i < PL_POINTS; i++) {
				bl[i][0] = PL_WALL + side;
				bl[i][1] = plSpots[i][0];
				bl[i][2] = plSpots[i][1];
				bp[i] = (simd_float4){(float)bl[i][0] + p.grid.x, (float)bl[i][1] + p.grid.y, (float)bl[i][2] + p.grid.z, 0};
				bn[i] = (simd_float4){side ? 1 : -1, 0, 0, 0};
			}
			if (currentTranslucentVolume) plProbe(enc, dir, currentTranslucentVolume, corner, bp, bn, PL_POINTS, got);
			else memset(got, 0, sizeof got);
			for (int i = 0; i < PL_POINTS; i++) {
				minWeight = fmin(minWeight, got[i].w);
				if (side) {
					darkBlock = fmax(darkBlock, fmax(got[i].x, fmax(got[i].y, got[i].z)));
					continue;
				}
				double at[3] = {bl[i][0] - .5, bl[i][1], bl[i][2]}, blend[3];
				check(plBlend(cells, n, at, 0, blend, NULL), "the glass block faces' answers are judged");
				for (int k = 0; k < 3; k++) worstBlock = fmax(worstBlock, fabs(got[i][k] - blend[k]) / blend[k]);
			}
		}
		simd_float4 wall = {PL_WALL + p.grid.x, 12.5f + p.grid.y, 13.5f + p.grid.z, 0}, wn = {-1, 0, 0, 0}, wallGot = {0};
		if (currentTranslucentVolume) plProbe(enc, dir, currentTranslucentVolume, corner, &wall, &wn, 1, &wallGot);
		printf("PANE window of glass blocks: lamp side worst %.2f%% off the cpu, dark side brightest %.2e, least weight %.2f; the wall "
		       "beside it weight %.2f\n", 100 * worstBlock, darkBlock, minWeight, wallGot.w);
		check(minWeight > .999 && darkBlock <= 1e-6, "a glass block's dark side takes the traced light and is dark");
		check(worstBlock < .03, "a glass block's lamp side takes the CPU's light half a block in front");
		check(wallGot.w == 0, "a wall's face beside the glass reads nothing from a volume made for glass");
	}
	// (c) the stained window
	plScene(cells, n, 0, true, false);
	publish(g, cells, gp);
	plResolve(s, g, enc, scene, depth, &p, 200, true);
	simd_float4 litStained[PL_POINTS], darkStained[PL_POINTS];
	plFaces(p, PL_WINDOW_Y0, true, pts, nrm, local);
	plProbe(enc, dir, currentTranslucentVolume, corner, pts, nrm, PL_POINTS, litStained);
	plFaces(p, PL_WINDOW_Y0, false, pts, nrm, local);
	plProbe(enc, dir, currentTranslucentVolume, corner, pts, nrm, PL_POINTS, darkStained);
	double stainedWorst = 0, stainedDark = 0, tinted = 1;
	for (int i = 0; i < PL_POINTS; i++) {
		double blend[3];
		plFaces(p, PL_WINDOW_Y0, true, pts, nrm, local);
		check(plBlend(cells, n, local[i], 0, blend, plBlue), "the stained pane faces' answers are judged");
		for (int k = 0; k < 3; k++) {
			stainedWorst = fmax(stainedWorst, fabs(litStained[i][k] - blend[k]) / blend[k]);
			stainedDark = fmax(stainedDark, darkStained[i][k]);
			tinted = fmin(tinted, litStained[i][k] / lit[i][k]);
		}
	}
	// the dark room's far wall straight behind the window, its -X face: the torch's light through the bar, 2/16 of glass (with
	// the translucents preview, which estimates every texel: one far from glass is not estimated for glass alone)
	GiPixelParams every = p;
	every.control.x |= GI_TEST_TRANSLUCENTS;
	plResolve(s, g, enc, scene, depth, &every, 200, true);
	float *v = trVolume(enc, currentTranslucentVolume);
	const int behind[3] = {24, 12, 16};
	double q[3] = {behind[0] + .5, behind[1] + .5, behind[2] + .5}, e[3], farWorst = 0;
	check(trExpected(cells, n, q, 0, e) && e[0] > 0, "the far wall behind the window sees the torch through it");
	const float *t = trTexel(v, n, behind[0], behind[1], behind[2], 0);
	for (int k = 0; k < 3; k++) farWorst = fmax(farWorst, fabs(t[k] / (e[k] * exp2(-plBlue[k] * 2. / 16)) - 1));
	printf("PANE stained window: lamp side worst %.2f%% off the cpu (its texel sees the lamp through half the bar: down to %.3f of the "
	       "clear window's), dark side brightest %.2e; behind it %.4f %.4f %.4f, cpu through the bar %.4f %.4f %.4f (%.2f%% off)\n",
	       100 * stainedWorst, tinted, stainedDark, t[0], t[1], t[2],
	       e[0] * exp2(-plBlue[0] * 2. / 16), e[1] * exp2(-plBlue[1] * 2. / 16), e[2] * exp2(-plBlue[2] * 2. / 16), 100 * farWorst);
	free(v);
	check(stainedWorst < .03 && tinted > .85, "a stained pane's lamp side takes the light of that side, through half its bar at most");
	check(stainedDark <= 1e-6, "a stained pane's dark side is dark");
	check(farWorst < .03, "the light through a stained pane is tinted by its bar, as before");
	// (d) a window under the sky into a black closed room; then the sun alone
	plScene(cells, n, 1, false, false);
	publish(g, cells, gp);
	GiPixelParams day = p;
	day.grid = (simd_float4){-12, -8, -16, n}; // outside, before the window
	day.sky = (simd_float4){.2f, .25f, .4f, 0};
	simd_float4 dayCorner = {day.grid.x, day.grid.y, day.grid.z, 0};
	int updates = getenv("GI_TRANSLUCENT_UPDATES") ? atoi(getenv("GI_TRANSLUCENT_UPDATES")) : 48;
	plResolve(s, g, enc, scene, depth, &day, 300, true);
	for (int f = 1; f < 6 * updates; f++) plResolve(s, g, enc, scene, depth, &day, 300 + f, false);
	simd_float4 outside[PL_POINTS], inside[PL_POINTS];
	plFaces(day, 6, true, pts, nrm, local);
	plProbe(enc, dir, currentTranslucentVolume, dayCorner, pts, nrm, PL_POINTS, outside);
	plFaces(day, 6, false, pts, nrm, local);
	plProbe(enc, dir, currentTranslucentVolume, dayCorner, pts, nrm, PL_POINTS, inside);
	v = trVolume(enc, currentTranslucentVolume);
	double front = 0, out = 0, in = 0;
	for (int y = 6; y < 6 + PL_WINDOW; y++)
		for (int z = PL_WINDOW_Z0; z < PL_WINDOW_Z0 + PL_WINDOW; z++) front += trTexel(v, n, PL_WALL - 1, y, z, 0)[2] / (PL_WINDOW * PL_WINDOW);
	free(v);
	for (int i = 0; i < PL_POINTS; i++) {
		out += outside[i].z / PL_POINTS;
		in = fmax(in, fmax(inside[i].x, fmax(inside[i].y, inside[i].z)));
	}
	printf("PANE sky window: outside faces %.4f (blue), a face before the wall %.4f (ratio %.2f); inside faces brightest %.2e\n", out, front,
	       out / fmax(front, 1e-9), in);
	check(front > 0 && out >= .7 * front && out <= 1.0 * front, "a pane's outside takes the sky a face before the wall takes, less what the wall's depth hides");
	check(in <= 1e-6, "a pane's inside, facing a black closed room, takes nothing");
	day.sky = (simd_float4){0};
	day.sun = (simd_float4){3, 2.8f, 2.5f, 0};
	day.lightDir = simd_normalize((simd_float4){-.6f, .5f, .1f, 0}); // the sun on the window's outside
	plResolve(s, g, enc, scene, depth, &day, 900, true);
	plFaces(day, 6, true, pts, nrm, local);
	plProbe(enc, dir, currentTranslucentVolume, dayCorner, pts, nrm, PL_POINTS, outside);
	double sun = 0;
	for (int i = 0; i < PL_POINTS; i++) sun = fmax(sun, fmax(outside[i].x, fmax(outside[i].y, outside[i].z)));
	printf("PANE sun alone on the window's outside: the volume brings %.2e (the author's sun stays, with his shadow map)\n", sun);
	check(sun <= 1e-6, "the volume brings panes no direct sun, which stays the author's");
	plWalk(s, g, enc, scene, depth, p, gp, dir);
	mc_gipixel_pane_light(s, 0);
}
static void plCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, const char *label) {
	int pairs = getenv("GI_TRANSLUCENT_PAIRS") ? atoi(getenv("GI_TRANSLUCENT_PAIRS")) : 6, frames = 48;
	double stage[2] = {0}, trace[2] = {0}, total[2] = {0};
	int counted[2] = {0};
	for (int i = 0; i < 2 * pairs; i++) {
		int state = (i % 4 == 0 || i % 4 == 3) ? 0 : 1; // A B B A
		mc_gipixel_pane_light(s, state);
		for (int f = 0; f < frames; f++) {
			trResolve(s, g, enc, scene, depth, &p, (uint32_t)(5000 + i * frames + f), f == 0);
			float v[GI_TIMING_VALUES];
			if (f >= frames * 3 / 4 && mc_gi_timing_read(v, GI_TIMING_VALUES)) {
				stage[state] += v[GI_TIMING_TRANSLUCENT];
				trace[state] += v[GI_TIMING_TRACE];
				total[state] += v[GI_TIMING_TOTAL];
				counted[state]++;
			}
		}
	}
	mc_gipixel_pane_light(s, 0);
	for (int k = 0; k < 2; k++) counted[k] = counted[k] ? counted[k] : 1;
	printf("PANE cost, %s, trace grid %dx%d: translucent stage off %.3f on %.3f ms, trace off %.3f on %.3f ms, GI total off %.3f on %.3f ms (x%.3f)\n",
	       label, s->w, s->h, stage[0] / counted[0], stage[1] / counted[1], trace[0] / counted[0], trace[1] / counted[1],
	       total[0] / counted[0], total[1] / counted[1], (total[1] / counted[1]) / fmax(total[0] / counted[0], 1e-9));
}
static void paneLightCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                          GiParams *gp) {
	if (!mc_gi_timing_on) mc_gi_timing_enable(1);
	plGlassIds();
	p.settings = (simd_float4){1, 0, 2, 3};
	p.control = (simd_uint4){1, 2, 0, 1};
	plCost(s, g, enc, scene, depth, p, "lit house, no glass");
	plScene(cells, gp->info[0], 0, false, false);
	publish(g, cells, gp);
	p.grid = (simd_float4){-12, -12, -16, gp->info[0]};
	plCost(s, g, enc, scene, depth, p, "a 3x3 pane window");
}
