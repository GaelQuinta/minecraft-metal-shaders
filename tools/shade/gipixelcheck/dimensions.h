// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_DIMENSIONS_ONLY: the traced environment of the Nether and the End (mcopt.shade.ptgi.test.dimensions, GiDimensions.java,
// function constant 59), and sky light leaking underground in the Overworld. Scenes in the 32-block volume:
//   Nether-like: a sealed cavern of red rock (interior x 2-30, y 8-18, z 4-28) with a shaft through its roof to the top of the
//     volume whose cells say "sky", and three placed lights (glowstone, soul fire, shroomlight colours). The switch sends the
//     dimension's ambient radiance L in sky.rgb with sky.w 2 and no sun: half of it an unoccluded floor at every receiver, the
//     other half a glowing haze along each ray, 1 - exp(-t / 16) of it a segment and all of it on a ray that leaves.
//   End-like: a floating slab of end stone in the void (every air cell open to both halves of the sky, as ShadeEndColumns
//     marks the void), three end rods, the End's dim sky (sky.w 1) and ShadeDims' key light. The switch leaves it as it is.
//   Overworld: a tunnel through the whole volume (x 0-32) with no sky light anywhere, and the same tunnel whose far end is a
//     cave mouth (its last column's cells see the sky), under the day's sky and a low sun along the tunnel.
// Checks: (a) Nether, switch off: no traced light without placed lights (the raster keeps its flat ambient then); (b) on, an
// open plane holds exactly its albedo times L; (c) on, the sealed cavern's back wall against a CPU reference of floor and
// haze, no receiver below the floor, and no light through the shaft whose cells say sky (the End's sky model would let
// some in); (d) with the lights, on less off is at least the floor on every receiver and on average the cavern's ambient
// without lights (energy); (e) End: the slab's top against the analytic 1.0 x sky of the End's two-hemisphere model, and
// the key light, whose direct part the raster draws, adding nothing there; (f) Overworld: no sky or sun reaches the sealed
// tunnel although rays leave the volume through its open ends, and the cave mouth still lets both in.
// GI_DIMENSIONS_HASH=1 prints the raw and composed frames of the switch-off scenes and of the Overworld ones for a
// comparison against a base build (no API of this switch is used); GI_DIMENSIONS_PNG=<dir> writes the composed frames.

// The light-shaft fixture's scene helpers this fixture was written against; shafts.h no longer has them since the shafts
// became the volumetric light's traced visibility, so they live here now (copied unchanged).
// First opaque cell along o + t d (grid-local), Amanatides-Woo in double; -1 when none.
static double shWalk(const GiCell *cells, int n, const double o[3], const double d[3]) {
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
	for (int i = 0; i < 4 * n; i++) {
		if (c[0] < 0 || c[1] < 0 || c[2] < 0 || c[0] >= n || c[1] >= n || c[2] >= n) return -1;
		if (cells[giIndex(c[0], c[1], c[2], n)].albedo[3] == 1) return t;
		int axis = tNext[0] < tNext[1] ? (tNext[0] < tNext[2] ? 0 : 2) : (tNext[1] < tNext[2] ? 1 : 2);
		t = tNext[axis];
		tNext[axis] += tDelta[axis];
		c[axis] += step[axis];
	}
	return -1;
}
static void shUnproject(const GiPixelParams *p, float px, float py, float z, float out[3]) {
	simd_float4 h = simd_mul(p->invViewProj, (simd_float4){px / p->screen.x * 2 - 1, py / p->screen.y * 2 - 1, z, 1});
	float s = h.w < 0 ? -1.f : 1.f;
	for (int k = 0; k < 3; k++) out[k] = h[k] / fmaxf(fabsf(h.w), 1e-8f) * s;
}
static void shEye(const GiPixelParams *p, float eye[3]) {
	simd_float4 e = p->invViewProj.columns[2];
	for (int k = 0; k < 3; k++) eye[k] = e[k] / e.w;
}
static void shUpload(Enc *enc, id<MTLTexture> t, const void *values, int bytes) {
	int pitch = (int)t.width * bytes;
	id<MTLBuffer> b = [enc->ctx->device newBufferWithBytes:values length:(NSUInteger)pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch * t.height
	       sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0
	destinationOrigin:MTLOriginMake(0, 0, 0)];
	[c endEncoding];
	[b release];
	finish(enc);
}
// A raster view of the room for the GI pipeline: each pixel walked on the CPU to its first opaque face, with depth, raster
// depth, guides (albedo, face, full coverage) and the raster's own sun term as the scene's base. Returns the depth.
static float *shRaster(Enc *enc, GiPixel *s, id<MTLTexture> scene, id<MTLTexture> depthTexture, const GiCell *cells, int n,
                       const GiPixelParams *p, simd_float4x4 viewProj) {
	int w = (int)scene.width, h = (int)scene.height;
	float *depth = calloc((size_t)w * h, sizeof(float)), eye[3];
	_Float16 *material = calloc((size_t)w * h * 4, sizeof(_Float16)), *replaced = calloc((size_t)w * h * 4, sizeof(_Float16)),
	         *base = calloc((size_t)w * h * 4, sizeof(_Float16));
	shEye(p, eye);
	double l[3] = {p->lightDir.x, p->lightDir.y, p->lightDir.z};
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = y * w + x;
			base[4 * i + 3] = 1;
			float q[3];
			shUnproject(p, x + .5f, y + .5f, .5f, q);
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
			double t = shWalk(cells, n, o, d);
			if (t < 0) continue;
			simd_float4 world = {eye[0] + d[0] * t, eye[1] + d[1] * t, eye[2] + d[2] * t, 1};
			simd_float4 clip = simd_mul(viewProj, world);
			depth[i] = clip.z / clip.w;
			double hit[3], normal[3] = {0, 0, 0};
			for (int k = 0; k < 3; k++) hit[k] = o[k] + d[k] * t;
			// the entered face: the axis whose coordinate sits on a cell boundary
			int axis = 0;
			double best = 1;
			for (int k = 0; k < 3; k++) {
				double f = fabs(hit[k] - round(hit[k]));
				if (f < best) best = f, axis = k;
			}
			normal[axis] = d[axis] > 0 ? -1 : 1;
			int cell[3];
			for (int k = 0; k < 3; k++) cell[k] = (int)floor(hit[k] - .001 * normal[k]);
			const GiCell *c = cells + giIndex(cell[0], cell[1], cell[2], n);
			int face = axis * 2 + (normal[axis] < 0);
			uint16_t guide = (uint16_t)(((1u + face) << 11u) | 2047u);
			for (int k = 0; k < 3; k++) material[4 * i + k] = (_Float16)c->albedo[k];
			memcpy(material + 4 * i + 3, &guide, sizeof guide);
			replaced[4 * i + 3] = 1;
			double cosine = normal[0] * l[0] + normal[1] * l[1] + normal[2] * l[2];
			if (cosine > 0) {
				double from[3];
				for (int k = 0; k < 3; k++) from[k] = hit[k] + .003 * normal[k];
				if (shWalk(cells, n, from, l) < 0)
					for (int k = 0; k < 3; k++) base[4 * i + k] = (_Float16)(c->albedo[k] * p->sun[k] * cosine);
			}
		}
	shUpload(enc, depthTexture, depth, 4);
	shUpload(enc, s->rasterDepth, depth, 4);
	filterUpload(enc, s->material, material, 8);
	filterUpload(enc, s->replaced, replaced, 8);
	filterUpload(enc, scene, base, 8);
	finish(enc);
	free(material);
	free(replaced);
	free(base);
	return depth;
}
// Reinhard and sRGB at a fixed exposure, rows flipped upright (mcopt keeps GL row order).
static void shPNG(const char *path, const float *rgba, int w, int h, double exposure) {
	uint8_t *out = malloc((size_t)w * h * 4);
	for (long i = 0; i < (long)w * h; i++)
		for (int c = 0; c < 4; c++) {
			if (c == 3) {
				out[4 * ((long)(h - 1 - i / w) * w + i % w) + 3] = 255;
				continue;
			}
			double v = fmax(rgba[4 * i + c] * exposure, 0);
			v /= 1 + v;
			v = v <= .0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - .055;
			out[4 * ((long)(h - 1 - i / w) * w + i % w) + c] = (uint8_t)lround(fmin(v, 1) * 255);
		}
	CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef context = CGBitmapContextCreate(out, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
	CGImageRef image = CGBitmapContextCreateImage(context);
	CGImageDestinationRef dest = CGImageDestinationCreateWithURL((CFURLRef)[NSURL fileURLWithPath:@(path)], CFSTR("public.png"), 1, NULL);
	if (dest) {
		CGImageDestinationAddImage(dest, image, NULL);
		CGImageDestinationFinalize(dest);
		CFRelease(dest);
	}
	CGImageRelease(image);
	CGContextRelease(context);
	CGColorSpaceRelease(space);
	free(out);
	printf("SHAFTS picture %s\n", path);
}

enum { DM_X0 = 2, DM_X1 = 30, DM_Y0 = 8, DM_Y1 = 18, DM_Z0 = 4, DM_Z1 = 28, DM_H0 = 14, DM_H1 = 18 };
static const float dmRock[3] = {.375f, .125f, .125f}, dmStone[3] = {.875f, .875f, .75f};

static void dmSolid(GiCell *c, const float *rgb) {
	for (int k = 0; k < 3; k++) c->albedo[k] = rgb[k];
	c->albedo[3] = 1;
}
static void dmLamp(GiCell *c, float r, float g, float b) {
	c->emission[0] = r;
	c->emission[1] = g;
	c->emission[2] = b;
}
static void dmCavern(GiCell *cells, int n, bool lamps) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool inside = x >= DM_X0 && x < DM_X1 && y >= DM_Y0 && y < DM_Y1 && z >= DM_Z0 && z < DM_Z1;
				bool shaft = y >= DM_Y1 && x >= DM_H0 && x < DM_H1 && z >= DM_H0 && z < DM_H1;
				if (inside || shaft) c->sky[0] = 1; // a sky the Nether does not have: no ray may find it
				else dmSolid(c, dmRock);
			}
	if (!lamps) return;
	dmLamp(cells + giIndex(8, 17, 10, n), 2.4f * .95f, 2.4f * .80f, 2.4f * .45f); // glowstone
	dmLamp(cells + giIndex(24, 8, 14, n), .29f * 1.6f, .78f * 1.6f, 1.6f);        // soul fire
	dmLamp(cells + giIndex(20, 17, 22, n), 2.4f, 2.4f * .55f, 2.4f * .25f);        // shroomlight
}
static void dmIsland(GiCell *cells, int n, bool rods) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				if (y >= 6 && y < 9 && x >= 4 && x < 28 && z >= 4 && z < 28) dmSolid(c, dmStone);
				else c->sky[0] = -(1 + 3); // the void: both halves of the End's sky
			}
	if (!rods) return;
	static const int at[][3] = {{9, 9, 10}, {22, 9, 13}, {15, 9, 20}};
	for (int i = 0; i < 3; i++) dmLamp(cells + giIndex(at[i][0], at[i][1], at[i][2], n), .946f * 1.2f, .849f * 1.2f, 1.2f);
}
static void dmTunnel(GiCell *cells, int n, bool mouth) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool inside = y >= 8 && y < 15 && z >= 8 && z < 27;
				if (!inside) dmSolid(c, dmStone);
				else c->sky[0] = mouth && x == n - 1 ? 1 : 0; // the game's sky light: 0 underground, 15 at a mouth
			}
}
static float dmLinear(float c) { return c <= .04045f ? c / 12.92f : powf((c + .055f) / 1.055f, 2.4f); }
static float dmLuma(const float *c) { return .2126f * c[0] + .7152f * c[1] + .0722f * c[2]; }
// ShadeDims.nether in one biome, the same arithmetic: half the palette's ambient chromaticity over a warm neutral (1, .9, .8),
// at the luminance 0.26 / 0.86 (the player's Nether light 1). It is ambientGround, what GiDimensions sends the trace.
static simd_float4 dmDimsAmbient(unsigned paletteHex) {
	float c[3], amb[3];
	const float warm[3] = {1, .9f, .8f};
	for (int k = 0; k < 3; k++) c[k] = dmLinear((paletteHex >> (16 - 8 * k) & 255) / 255.f);
	float l = dmLuma(c);
	for (int k = 0; k < 3; k++) amb[k] = .5f * c[k] / l + .5f * warm[k];
	float y = .26f / .86f / dmLuma(amb);
	return (simd_float4){amb[0] * y, amb[1] * y, amb[2] * y, 0};
}
// The raster's flat Nether ambient on a face (shadeLitDimsExtra: 0.85 from above, 1 below and on z faces, 0.94 on x faces
// after its face term), over ambientGround. face: the guide's face code less one, axis x 2 + (normal negative).
static double dmRasterShare(int face) {
	return face == 2 ? .85 : face / 2 == 0 ? .94 : 1.;
}
// ptgi.metal giDimensionAmbient's shape, over the ambient.
static double dmShape(const double d[3]) { return 1.135 - .1125 * d[1] - .3 * d[1] * d[1] - .24 * d[0] * d[0]; }
// ShadeDims.end: the End's ambient (#5A4A9A at 0.17 after the reference exposure 0.86) and key light (#C7B8FF half way to
// white, 0.72) from elevation 55 and azimuth 30 degrees.
static simd_float4 dmEndSky(void) {
	float c[3] = {dmLinear(0x5A / 255.f), dmLinear(0x4A / 255.f), dmLinear(0x9A / 255.f)}, l = dmLuma(c), y = .17f / .86f;
	return (simd_float4){c[0] * y / l, c[1] * y / l, c[2] * y / l, 1};
}
static simd_float4 dmEndKey(void) {
	float c[3] = {dmLinear(0xC7 / 255.f), dmLinear(0xB8 / 255.f), 1}, l = dmLuma(c);
	for (int k = 0; k < 3; k++) c[k] = .6f * c[k] / l + .4f;
	l = dmLuma(c);
	float y = .72f / .86f;
	return (simd_float4){c[0] * y / l, c[1] * y / l, c[2] * y / l, 0};
}
typedef struct { float *raw, *composed; int valid; } DmFrames;
// Resolves a held view `frames` frames from a reset (frame numbers from `first`). raw: the mean raw radiance over the frames.
static DmFrames dmRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p,
                      const GiCell *cells, int n, simd_float4x4 viewProj, int frames, uint32_t first) {
	DmFrames out = {0};
	size_t count = (size_t)s->w * s->h * 4;
	out.raw = calloc(count, sizeof(float));
	for (int f = 0; f < frames; f++) {
		free(shRaster(enc, s, scene, depth, cells, n, p, viewProj));
		p->control.z = first + f;
		p->control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, p) >= 1, "dimensions resolve");
		finish(enc);
		float *raw = pixels(enc, s->raw);
		for (size_t i = 0; i < count; i++) out.raw[i] += raw[i] / frames;
		free(raw);
	}
	for (size_t i = 0; i < count; i += 4) out.valid += out.raw[i + 3] > .5f;
	out.composed = pixels(enc, scene);
	return out;
}
static void dmFree(DmFrames *f) { free(f->raw); free(f->composed); }
static double dmChannelMean(const DmFrames *f, int w, int h, int c) {
	double sum = 0;
	int count = 0;
	for (long i = 0; i < (long)w * h; i++)
		if (f->raw[4 * i + 3] > .5f) sum += f->raw[4 * i + c], count++;
	return count ? sum / count : 0;
}
static void dmPicture(const char *what, const DmFrames *f, int w, int h, double exposure) {
	const char *dir = getenv("GI_DIMENSIONS_PNG");
	if (!dir) return;
	char path[1024];
	snprintf(path, sizeof path, "%s/%s.png", dir, what);
	shPNG(path, f->composed, w, h, exposure);
}
static void dmCavernView(GiPixelParams *p, simd_float4x4 proj, simd_float4x4 *viewProj, int n, float pitch, float yaw) {
	p->grid = (simd_float4){-16, -12, -26, n}; // the eye at grid-local (16, 12, 26)
	simd_float4x4 view = shView(pitch, yaw);
	*viewProj = simd_mul(proj, view);
	p->view = view;
	p->invViewProj = simd_inverse(*viewProj);
	p->prevViewProj = *viewProj;
}
static void dmView(GiPixelParams *p, simd_float4x4 proj, simd_float4x4 *viewProj, int n, const float eye[3], float pitch, float yaw) {
	p->grid = (simd_float4){-eye[0], -eye[1], -eye[2], n};
	simd_float4x4 view = shView(pitch, yaw);
	*viewProj = simd_mul(proj, view);
	p->view = view;
	p->invViewProj = simd_inverse(*viewProj);
	p->prevViewProj = *viewProj;
}
static void dmIslandView(GiPixelParams *p, simd_float4x4 proj, simd_float4x4 *viewProj, int n, bool down) {
	p->grid = down ? (simd_float4){-16, -20, -16, n} : (simd_float4){-16, -15, -31, n};
	simd_float4x4 view = down ? shView(90, 0) : shView(28, 0); // (a positive pitch looks down)
	*viewProj = simd_mul(proj, view);
	p->view = view;
	p->invViewProj = simd_inverse(*viewProj);
	p->prevViewProj = *viewProj;
}
static void dmTunnelView(GiPixelParams *p, simd_float4x4 proj, simd_float4x4 *viewProj, int n) {
	p->grid = (simd_float4){-16, -11, -25, n};
	simd_float4x4 view = shView(4, 0);
	*viewProj = simd_mul(proj, view);
	p->view = view;
	p->invViewProj = simd_inverse(*viewProj);
	p->prevViewProj = *viewProj;
}
// The first opaque cell along o + t d (grid-local) and the face entered; t < 0 when the ray leaves the volume.
static double dmWalk(const GiCell *cells, int n, const double o[3], const double d[3], double normal[3]) {
	int c[3], step[3], axis = 0;
	double tNext[3], tDelta[3], t = 0;
	for (int k = 0; k < 3; k++) {
		c[k] = (int)floor(o[k]);
		step[k] = d[k] > 0 ? 1 : -1;
		double boundary = d[k] > 0 ? c[k] + 1 : c[k];
		tNext[k] = fabs(d[k]) < 1e-12 ? DBL_MAX : (boundary - o[k]) / d[k];
		tDelta[k] = fabs(d[k]) < 1e-12 ? DBL_MAX : 1 / fabs(d[k]);
	}
	for (int i = 0; i < 4 * n; i++) {
		if (c[0] < 0 || c[1] < 0 || c[2] < 0 || c[0] >= n || c[1] >= n || c[2] >= n) return -1;
		if (cells[giIndex(c[0], c[1], c[2], n)].albedo[3] == 1) {
			for (int k = 0; k < 3; k++) normal[k] = 0;
			normal[axis] = -step[axis];
			return t;
		}
		axis = tNext[0] < tNext[1] ? (tNext[0] < tNext[2] ? 0 : 2) : (tNext[1] < tNext[2] ? 1 : 2);
		t = tNext[axis];
		tNext[axis] += tDelta[axis];
		c[axis] += step[axis];
	}
	return -1;
}
static double dmUniform(uint64_t *state) {
	*state = *state * 6364136223846793005ull + 1442695040888963407ull;
	return (double)(*state >> 11) * (1.0 / 9007199254740992.0);
}
static void dmCosine(const double n[3], uint64_t *state, double d[3]) {
	double u = dmUniform(state), v = dmUniform(state), r = sqrt(u), phi = 2 * M_PI * v;
	double a[3] = {fabs(n[0]) > .5 ? 0 : 1, fabs(n[0]) > .5 ? 1 : 0, 0}, t[3], b[3];
	t[0] = a[1] * n[2] - a[2] * n[1];
	t[1] = a[2] * n[0] - a[0] * n[2];
	t[2] = a[0] * n[1] - a[1] * n[0];
	double l = sqrt(t[0] * t[0] + t[1] * t[1] + t[2] * t[2]);
	for (int k = 0; k < 3; k++) t[k] /= l;
	b[0] = n[1] * t[2] - n[2] * t[1];
	b[1] = n[2] * t[0] - n[0] * t[2];
	b[2] = n[0] * t[1] - n[1] * t[0];
	double z = sqrt(fmax(0, 1 - u));
	for (int k = 0; k < 3; k++) d[k] = t[k] * r * cos(phi) + b[k] * r * sin(phi) + n[k] * z;
}
// The Nether model's light at the receiver the screen's centre pixel sees, over its albedo times the ambient, per channel:
// half the open face's share unoccluded plus half the haze, the shaped ambient along each segment times 1 - exp(-t / 16)
// and all of it on a ray that leaves, over a path of `bounces` diffuse bounces in the cavern's albedo (ptgi.metal).
static void dmHazeReference(const GiCell *cells, int n, const GiPixelParams *p, int w, int h, int bounces, double out[3]) {
	float eye[3], q[3];
	shEye(p, eye);
	shUnproject(p, w * .5f, h * .5f, .5f, q);
	double o[3], d[3], len = 0, normal[3];
	for (int k = 0; k < 3; k++) d[k] = q[k] - eye[k], len += d[k] * d[k];
	for (int k = 0; k < 3; k++) d[k] /= sqrt(len), o[k] = eye[k] - p->grid[k];
	double t = dmWalk(cells, n, o, d, normal);
	check(t > 0, "the centre pixel sees the cavern");
	double x[3];
	for (int k = 0; k < 3; k++) x[k] = o[k] + d[k] * t + .003 * normal[k];
	const int paths = 400000;
	uint64_t state = 0x9e3779b97f4a7c15ull;
	for (int c = 0; c < 3; c++) out[c] = 0;
	for (int i = 0; i < paths; i++) {
		double from[3] = {x[0], x[1], x[2]}, nn[3] = {normal[0], normal[1], normal[2]}, weight[3] = {1, 1, 1};
		for (int b = 0; b <= bounces; b++) {
			double dir[3], hitNormal[3];
			dmCosine(nn, &state, dir);
			double s = dmWalk(cells, n, from, dir, hitNormal);
			double glow = (s < 0 ? 1 : 1 - exp(-s / 16)) * dmShape(dir);
			for (int c = 0; c < 3; c++) out[c] += weight[c] * .5 * glow / paths;
			if (s < 0) break;
			for (int k = 0; k < 3; k++) from[k] += dir[k] * s + .002 * hitNormal[k], nn[k] = hitNormal[k];
			for (int c = 0; c < 3; c++) weight[c] *= (_Float16)dmRock[c];
		}
	}
	double open = 1.135 - .075 * normal[1] - .075 * (1 + normal[1] * normal[1]) - .06 * (1 + normal[0] * normal[0]);
	for (int c = 0; c < 3; c++) out[c] += .5 * open;
}
// The fixture's projection widened from a focal length of 4 to 1.2, for the pictures.
static simd_float4x4 dmWide(simd_float4x4 proj) {
	proj.columns[0].x *= 1.2f / 4;
	proj.columns[1].y *= 1.2f / 4;
	return proj;
}
static void dmPrintHash(const char *what, const DmFrames *f, int sw, int sh, int w, int h) {
	printf("DIMENSIONS_HASH %s raw=%016llx composed=%016llx\n", what, (unsigned long long)shHash(f->raw, (size_t)sw * sh * 4),
	       (unsigned long long)shHash(f->composed, (size_t)w * h * 4));
}
// GI_DIMENSIONS_COST=<mode> (with GI_DIMENSIONS_ONLY): the trace stage and GI total of the lit cavern through the compute
// filter, in ABBA blocks: "switch" alternates the Nether ambient off (A) and on (B) in one process; "off" times only the
// switch-off frames (run it from a base build and this one, alternately, to compare the two). Prints medians and quartiles.
static void dmCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                   GiCell *cells, GiParams *gp, bool alternate) {
	int n = gp->info[0];
	simd_float4x4 viewProj;
	const simd_float4 crimson = dmDimsAmbient(0x8A1E2A);
	dmCavern(cells, n, true);
	publish(g, cells, gp);
	dmCavernView(&p, p.projection, &viewProj, n, 6, 8);
	p.settings = (simd_float4){1, 0, 2, 3};
	p.control = (simd_uint4){1, 2, 0, 1};
	p.sun = (simd_float4){0};
	free(shRaster(enc, s, scene, depth, cells, n, &p, viewProj));
	mc_gi_timing_enable(1);
	for (int on = 0; on < 2; on++) {
		p.sky = on && alternate ? crimson : (simd_float4){0};
		p.sky.w = on && alternate ? 2 : 0;
		for (int i = 0; i < 8; i++) {
			p.control.z++;
			p.control.w = i == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "warm-up resolve");
			finish(enc);
		}
	}
	usleep(30000);
	const int blocks = 8, frames = 24;
	float *trace[2], *total[2];
	int count[2] = {0, 0};
	for (int k = 0; k < 2; k++) trace[k] = calloc(blocks * frames, sizeof(float)), total[k] = calloc(blocks * frames, sizeof(float));
	for (int b = 0; b < blocks; b++) {
		int on = alternate && (b % 4 == 1 || b % 4 == 2); // A B B A
		p.sky = on ? crimson : (simd_float4){0};
		p.sky.w = on ? 2 : 0;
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
		}
	}
	mc_gi_timing_enable(0);
	for (int on = 0; on < (alternate ? 2 : 1); on++) {
		float t[3], q[3];
		shQuartiles(trace[on], count[on], t);
		shQuartiles(total[on], count[on], q);
		printf("DIMENSIONS_COST %s trace ms median %.4f (quartiles %.4f %.4f) total median %.4f (quartiles %.4f %.4f) frames %d\n",
		       on ? "on" : "off", t[1], t[0], t[2], q[1], q[0], q[2], count[on]);
	}
	for (int k = 0; k < 2; k++) free(trace[k]), free(total[k]);
}
static void dimensionsTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           GiCell *cells, GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height, sw = s->w, sh = s->h;
	check(n == 32, "the dimensions fixture uses the 32-block scene");
	if (getenv("GI_DIMENSIONS_COST")) {
		dmCost(s, g, enc, scene, depth, p, cells, gp, !strcmp(getenv("GI_DIMENSIONS_COST"), "switch"));
		return;
	}
	simd_float4x4 proj = p.projection, viewProj;
	((float *)testGpu.contents)[44] = 1;
	const simd_float4 crimson = dmDimsAmbient(0x8A1E2A);
	static const struct { const char *name; unsigned palette; } biomes[] = {
		{"nether_wastes", 0x7A2A14}, {"crimson_forest", 0x8A1E2A}, {"warped_forest", 0x1E6E6A}, {"soul_sand_valley", 0x2E7A8A}, {"basalt_deltas", 0x6A6A72}};
	const bool hashOnly = getenv("GI_DIMENSIONS_HASH") != NULL;
	const simd_float4 daySky = {.2f, .25f, .4f, 0}, daySun = {4, 4, 4, 0};
	// The Overworld scenes and the switch-off ones, as a base build traces them (raw, then through the compute filter).
	{
		simd_float4 tunnelSun = simd_normalize((simd_float4){.97f, .24f, 0, 0});
		for (int filter = 0; filter < 2; filter++) {
			p.settings = (simd_float4){1, 0, filter ? 2 : 0, 3};
			p.control = (simd_uint4){1, 2, 0, 1};
			char what[64];
			dmCavern(cells, n, true);
			publish(g, cells, gp);
			dmCavernView(&p, proj, &viewProj, n, 6, 8);
			p.sky = p.sun = (simd_float4){0};
			DmFrames f = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 6, 300);
			snprintf(what, sizeof what, "nether-off-%s", filter ? "filtered" : "raw");
			dmPrintHash(what, &f, sw, sh, w, h);
			dmFree(&f);
			dmIsland(cells, n, true);
			publish(g, cells, gp);
			dmIslandView(&p, proj, &viewProj, n, false);
			p.sky = dmEndSky();
			p.sun = dmEndKey();
			p.lightDir = (simd_float4){cosf(55 * M_PI / 180) * sinf(30 * M_PI / 180), sinf(55 * M_PI / 180), cosf(55 * M_PI / 180) * cosf(30 * M_PI / 180), 0};
			f = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 6, 300);
			snprintf(what, sizeof what, "end-off-%s", filter ? "filtered" : "raw");
			dmPrintHash(what, &f, sw, sh, w, h);
			dmFree(&f);
			for (int mouth = 0; mouth < 2; mouth++) {
				dmTunnel(cells, n, mouth);
				publish(g, cells, gp);
				dmTunnelView(&p, proj, &viewProj, n);
				p.sky = daySky;
				p.sun = daySun;
				p.lightDir = tunnelSun;
				f = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 6, 300);
				snprintf(what, sizeof what, "overworld-%s-%s", mouth ? "mouth" : "sealed", filter ? "filtered" : "raw");
				dmPrintHash(what, &f, sw, sh, w, h);
				dmFree(&f);
			}
		}
		if (hashOnly) return;
	}
	p.settings = (simd_float4){1, 0, 0, 3}; // raw GI, oriented point lights
	p.control = (simd_uint4){1, 2, 0, 1};
	p.lightDir = (simd_float4){0, 1, 0, 0};
	// (a) the Nether-like cavern without placed lights, switch off: the trace gives nothing (the raster's flat ambient stays)
	dmCavern(cells, n, false);
	publish(g, cells, gp);
	dmCavernView(&p, proj, &viewProj, n, 6, 8);
	p.sky = p.sun = (simd_float4){0};
	DmFrames dark = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 4, 400);
	float darkest = 0;
	for (long i = 0; i < (long)sw * sh; i++)
		if (dark.raw[4 * i + 3] > .5f) darkest = fmaxf(darkest, fmaxf(dark.raw[4 * i], fmaxf(dark.raw[4 * i + 1], dark.raw[4 * i + 2])));
	printf("DIMENSIONS nether off, no lights: %d receivers, brightest %.6g (the trace adds no ambient; the raster keeps its own)\n", dark.valid, darkest);
	check(dark.valid > sw * sh / 2, "the cavern fills the view");
	check(darkest == 0, "switch off, a dimension without a sky gets no traced light without placed lights");
	// the shaft's cells say sky: the End's sky model (sky.w 1) through it would add light
	p.sky = crimson;
	p.sky.w = 1;
	DmFrames leak = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 4, 400);
	double leakMean = dmChannelMean(&leak, sw, sh, 0);
	dmFree(&leak);
	// (b) on, open faces of the slab (nothing around them, every ray leaves) against the raster's flat ambient with the switch
	// off: its top in each biome, and its bottom and two sides in the crimson forest. The ratio must be 1 on every face.
	dmIsland(cells, n, false);
	publish(g, cells, gp);
	static const struct { const char *name; float eye[3], pitch, yaw; int face; } faces[] = {
		{"top", {16, 20, 16}, 90, 0, 2}, {"bottom", {16, 3, 16}, -90, 0, 3}, {"z side", {16, 7.5f, 31}, 0, 0, 4}, {"x side", {31, 7.5f, 16}, 0, -90, 0}};
	bool openOk = true;
	for (int k = 0; k < 4 + 4; k++) {
		int f = k < 4 ? k : 0, biome = k < 4 ? 1 : (k - 4 < 1 ? 0 : k - 3);
		simd_float4 ambient = dmDimsAmbient(biomes[biome].palette);
		dmView(&p, proj, &viewProj, n, faces[f].eye, faces[f].pitch, faces[f].yaw);
		p.sky = ambient;
		p.sky.w = 2;
		DmFrames open = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 8, 400);
		check(open.valid > sw * sh / 2, "the face fills the view");
		printf("DIMENSIONS nether open %-6s %-16s ambient %.4f %.4f %.4f on/off", faces[f].name, biomes[biome].name, ambient.x, ambient.y, ambient.z);
		for (int c = 0; c < 3; c++) {
			double ratio = dmChannelMean(&open, sw, sh, c) / ((_Float16)dmStone[c] * ambient[c] * dmRasterShare(faces[f].face));
			printf(" %.4f", ratio);
			openOk &= fabs(ratio - 1) < .005;
		}
		printf("\n");
		dmFree(&open);
	}
	check(openOk, "switch on, an open face receives what the raster's flat ambient gave it, within 0.5%, in every biome");
	// (c) on, the sealed cavern (its shaft's cells say sky) without lights, against a CPU reference of floor and haze at the
	// back wall, every receiver at least at the floor, and no sky through the shaft
	dmCavern(cells, n, false);
	publish(g, cells, gp);
	dmCavernView(&p, proj, &viewProj, n, 0, 0);
	p.sky = crimson;
	p.sky.w = 2;
	DmFrames haze = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 128, 1000);
	double gpu[3] = {0, 0, 0}, ref[3];
	int window = 0;
	for (int y = sh / 2 - 4; y <= sh / 2 + 4; y++)
		for (int x = sw / 2 - 4; x <= sw / 2 + 4; x++) {
			long i = (long)y * sw + x;
			if (haze.raw[4 * i + 3] <= .5f) continue;
			for (int c = 0; c < 3; c++) gpu[c] += haze.raw[4 * i + c];
			window++;
		}
	check(window > 60, "the back wall fills the window");
	dmHazeReference(cells, n, &p, w, h, (int)p.control.y, ref);
	bool hazeOk = true;
	for (int c = 0; c < 3; c++) {
		gpu[c] /= window;
		double albedoL = (double)(_Float16)dmRock[c] * crimson[c], want = albedoL * ref[c];
		printf("DIMENSIONS nether on, sealed cavern back wall channel %d: %.5f reference %.5f (%.2f%%; floor %.5f, open face %.5f)\n", c,
		       gpu[c], want, 100 * (gpu[c] / want - 1), .5 * albedoL, albedoL);
		hazeOk &= fabs(gpu[c] / want - 1) < .02;
	}
	check(hazeOk, "the sealed cavern's floor and haze match their CPU reference within 2%");
	double dimmest = 1e9;
	for (long i = 0; i < (long)sw * sh; i++)
		if (haze.raw[4 * i + 3] > .5f) dimmest = fmin(dimmest, haze.raw[4 * i] / ((_Float16)dmRock[0] * crimson.x * .5 * .85));
	printf("DIMENSIONS nether on: dimmest receiver %.4f x the least floor (a ceiling's); the shaft under the End's sky model would add a mean of %.5f\n",
	       dimmest, leakMean);
	check(dimmest >= .998, "no receiver is darker than the floor (nothing black that vanilla shows lit)");
	check(leakMean > 0, "the shaft's cells do say sky: only the switch's model keeps it out");
	dmFree(&dark);
	dmFree(&haze);
	// (d) with the lights, off and on over the same paths: on less off is the ambient alone (at least the floor everywhere,
	// and on average what the cavern gets without lights), the lights' own light unchanged
	dmCavern(cells, n, true);
	publish(g, cells, gp);
	dmCavernView(&p, proj, &viewProj, n, 6, 8);
	p.sky = (simd_float4){0};
	DmFrames off = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 16, 500);
	p.sky = crimson;
	p.sky.w = 2;
	DmFrames on = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 16, 500);
	dmCavern(cells, n, false);
	publish(g, cells, gp);
	DmFrames alone = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 16, 500);
	double lowest = 1e9, added = 0, ambientOnly = dmChannelMean(&alone, sw, sh, 0);
	int count = 0;
	for (long i = 0; i < (long)sw * sh; i++) {
		if (on.raw[4 * i + 3] <= .5f) continue;
		double d = on.raw[4 * i] - off.raw[4 * i];
		lowest = fmin(lowest, d / ((_Float16)dmRock[0] * crimson.x * .5 * .85));
		added += d;
		count++;
	}
	added /= count;
	printf("DIMENSIONS nether with lights: mean red off %.5f on %.5f, added %.5f against the cavern's ambient alone %.5f (%.2f%%); "
	       "least added %.4f x the floor\n", dmChannelMean(&off, sw, sh, 0), dmChannelMean(&on, sw, sh, 0), added, ambientOnly,
	       100 * (added / ambientOnly - 1), lowest);
	check(lowest >= .998, "the switch adds at least the floor to every receiver and takes nothing from the lights");
	check(fabs(added / ambientOnly - 1) < .02, "what the switch adds is the cavern's ambient (energy)");
	dmFree(&alone);
	if (getenv("GI_DIMENSIONS_PNG")) {
		dmCavern(cells, n, true);
		publish(g, cells, gp);
		dmCavernView(&p, dmWide(proj), &viewProj, n, 10, 0); // a wide view of the cavern for the pictures
		p.projection = dmWide(proj);
		p.settings.z = 2;
		p.sky = (simd_float4){0};
		DmFrames a = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 48, 600);
		// off, the game keeps the raster's flat ambient: every pixel here is rock, so add its albedo times that ambient by face
		float *guides = pixels(enc, s->material);
		for (long i = 0; i < (long)w * h; i++) {
			_Float16 code = (_Float16)guides[4 * i + 3];
			uint16_t bits;
			memcpy(&bits, &code, 2);
			if (bits >> 11 == 0) continue;
			for (int c = 0; c < 3; c++) a.composed[4 * i + c] += dmRock[c] * crimson[c] * dmRasterShare((bits >> 11) - 1);
		}
		free(guides);
		dmPicture("nether-off", &a, w, h, 1.5);
		p.sky = crimson;
		p.sky.w = 2;
		DmFrames b = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 48, 600);
		dmPicture("nether-on", &b, w, h, 1.5);
		// GI_DIMENSIONS_SPECK=1: lists the picture's black pixels with their guide. The one there was (by the shaft, at the
		// top) is a fixture artifact: shRaster takes the entered face as the axis nearest a block boundary, which at an edge
		// can pick +y for a pixel looking up at the ceiling, so composition finds air where it expects the solid block and
		// adds no light. Its trace texel is lit as its neighbours are; the game's raster gives the true face.
		if (getenv("GI_DIMENSIONS_SPECK")) {
			float *zz = shRaster(enc, s, scene, depth, cells, n, &p, viewProj);
			float *mat = pixels(enc, s->material);
			for (int y = 0; y < h; y++)
				for (int x = 0; x < w; x++) {
					long i = (long)y * w + x;
					float l = b.composed[4 * i];
					if (l > .25f * dmRock[0] * crimson.x) continue;
					int tx = x * sw / w, ty = y * sh / h;
					long t = (long)ty * sw + tx;
					uint16_t code;
					_Float16 hv = (_Float16)mat[4 * i + 3];
					memcpy(&code, &hv, 2);
					printf("SPECK pixel %d %d composed %.4f depth %.6f texel %d %d raw %.4f alpha %.3f face %u\n", x, y, l, zz[i], tx, ty,
					       b.raw[4 * t], b.raw[4 * t + 3], code >> 11);
				}
			free(zz);
			free(mat);
		}
		dmFree(&a);
		dmFree(&b);
		p.settings.z = 0;
		p.projection = proj;
	}
	dmFree(&off);
	dmFree(&on);
	// (e) the End-like island, which the switch leaves as it is: the sky on the slab's top (looking straight down) against
	// the End model's analytic 1.0 x sky; the key light's direct part is the raster's, so the top, seeing nothing, gains none
	simd_float4 endSky = dmEndSky(), endKey = dmEndKey();
	simd_float4 keyDir = {cosf(55 * M_PI / 180) * sinf(30 * M_PI / 180), sinf(55 * M_PI / 180), cosf(55 * M_PI / 180) * cosf(30 * M_PI / 180), 0};
	dmIsland(cells, n, false);
	publish(g, cells, gp);
	dmIslandView(&p, proj, &viewProj, n, true);
	p.sky = endSky;
	p.sun = (simd_float4){0};
	p.lightDir = keyDir;
	DmFrames top = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 16, 700);
	p.sun = endKey;
	DmFrames keyed = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 16, 700);
	bool endOk = true;
	for (int c = 0; c < 3; c++) {
		double got = dmChannelMean(&top, sw, sh, c), want = (double)(_Float16)dmStone[c] * endSky[c];
		printf("DIMENSIONS end top channel %d: sky alone %.5f reference %.5f (%.2f%%), with the key light %.5f\n", c, got, want,
		       100 * (got / want - 1), dmChannelMean(&keyed, sw, sh, c));
		endOk &= fabs(got / want - 1) < .01;
	}
	check(top.valid > sw * sh / 2, "the slab fills the view");
	check(endOk, "End: the slab's top holds the End sky's analytic irradiance within 1%");
	check(fabs(dmChannelMean(&keyed, sw, sh, 0) / dmChannelMean(&top, sw, sh, 0) - 1) < .01, "the key light reaches the trace only by bounces");
	dmFree(&top);
	dmFree(&keyed);
	if (getenv("GI_DIMENSIONS_PNG")) {
		dmIsland(cells, n, true);
		publish(g, cells, gp);
		dmIslandView(&p, dmWide(proj), &viewProj, n, false);
		p.projection = dmWide(proj);
		p.settings.z = 2;
		p.sun = endKey; // the switch leaves the End's frames as they are: one picture stands for both
		DmFrames a = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 48, 800);
		dmPicture("end-off-and-on", &a, w, h, 1.5);
		dmFree(&a);
		p.projection = proj;
		p.settings.z = 0;
	}
	// (f) sky light underground in the Overworld: a tunnel through the whole volume under the day's sky and a low sun
	p.sky = daySky;
	p.sun = daySun;
	p.lightDir = simd_normalize((simd_float4){.97f, .24f, 0, 0});
	double sealedMean = 0, mouthMean = 0;
	float brightest = 0;
	for (int mouth = 0; mouth < 2; mouth++) {
		dmTunnel(cells, n, mouth);
		publish(g, cells, gp);
		dmTunnelView(&p, proj, &viewProj, n);
		DmFrames t = dmRun(s, g, enc, scene, depth, &p, cells, n, viewProj, 16, 900);
		double mean = (dmChannelMean(&t, sw, sh, 0) + dmChannelMean(&t, sw, sh, 1) + dmChannelMean(&t, sw, sh, 2)) / 3;
		if (!mouth) {
			for (long i = 0; i < (long)sw * sh; i++)
				if (t.raw[4 * i + 3] > .5f) brightest = fmaxf(brightest, fmaxf(t.raw[4 * i], fmaxf(t.raw[4 * i + 1], t.raw[4 * i + 2])));
			sealedMean = mean;
			check(t.valid > sw * sh / 2, "the tunnel fills the view");
		} else mouthMean = mean;
		dmFree(&t);
	}
	printf("DIMENSIONS overworld tunnel through the whole volume: sealed mean %.6g brightest %.6g (the leak); with a cave mouth "
	       "at its end mean %.6g\n", sealedMean, brightest, mouthMean);
	check(brightest == 0, "no sky or sun reaches a sealed tunnel through rays that leave the volume");
	check(mouthMean > 1e-3, "a cave mouth that sees the sky still lets sky and sun in");
	printf("PASS Nether and End environment, and no sky underground\n");
}
