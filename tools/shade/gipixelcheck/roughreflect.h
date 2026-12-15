// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_ROUGH_ONLY: blurry reflections on rough labPBR metals and their specular filter (ptgi_rough_reflections.metal,
// mcgirough.h, test switch mcopt.shade.ptgi.test.roughReflections). The scene is a black floor (cells y <= 6, its top the
// plane y = 7) seen by a camera pitched 16 degrees down, every floor pixel a rough-metal guide (white Fresnel colour, a
// dim raster environment), and a lamp box standing on it ahead, emitting 1 with albedo .5, so a hit on it returns exactly
// its emission. Depth, raster depth and guides are drawn on the CPU per pixel. Checks:
//  (a) bias: at three labPBR smoothnesses (raster GGX alpha .104, .252, .664) the guide is packed from the value the
//      terrain shader hands over (rrTerrainCode), and the raw per-frame samples (visible-normal ray and light sample,
//      joined by MIS) over a sparse set of trace texels, averaged over 256 frames, are compared with a CPU GGX reference
//      at the raster highlight's own alpha that integrates D G2 / (4 n.v) over the lamp's visible faces; the means must
//      agree within three standard errors;
//  (b) roughness code 0 reproduces the mirror pass: the mirror fixture's wall (reflections.h) composed with the mirror
//      guide and with a code-0 rough guide agree to 2e-3 on 99.5% of pixels away from the donor's colour seam;
//  (c) off: with the switch off a frame full of rough guides keeps its raster colour, and nothing stays allocated;
//  (d) a held view adds no specks: a small bright lamp (emission 30) over the floor at code 7, the speck meter
//      (speckcount.h) on the filtered trace grid, within the meter's allowance; with the pre-blur and clamp off
//      (mc_gipixel_rough_debug 1) the same view must show more specks, so the meter sees them;
//  (e) a moving camera does not smear the reflection: the camera slides sideways .08 block a frame at code 3; the
//      filtered reflection's luminance centroid may trail or lead the CPU reference's by at most one frame of its
//      motion (after the offset it settled at while still), and a history reprojected by the surface point (debug 2)
//      must be displaced by more, so the check sees a smear; held, before the slide, it settles within a quarter texel of
//      the reference;
//  (f) the census (mcopt.shade.ptgi.test.fixed.roughCensus, GI_FIXED_ROUGH_CENSUS): a run of frames at code 3 in which the
//      metal leaves the view (every guide cleared) for one frame, then five, then two, composes the same frames bit for bit
//      with the census off and on, and with it on the frames without metal run no filter (their census set is empty).
//  (g) light arriving in a dark room (part l, not in the default parts): see rrLit.
//  (h) no bleed between tiles of different roughness (part t, not in the default parts): see rrTileTest.
// GI_ROUGH_PNG=<prefix> writes the composed frames (off; codes 0, 3, 7, 12) as PNGs. GI_ROUGH_COST: stage cost (below).
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
typedef struct {
	int lo[3], hi[3];
	float emission;
} RrBox;
static const RrBox rrLamp = {{9, 7, 2}, {11, 8, 3}, 1}, rrSpark = {{10, 7, 4}, {11, 8, 5}, 30};
static const simd_float4 rrGrid = {-10, -8.5f, -16, 32}; // the camera's start

static void rrScene(GiCell *cells, int n, const RrBox *box, float backWall) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int x = 0; x < n; x++)
			for (int y = 0; y <= 6; y++)
				cells[giIndex(x, y, z, n)].albedo[3] = 1; // black floor
	for (int z = box->lo[2]; z < box->hi[2]; z++)
		for (int y = box->lo[1]; y < box->hi[1]; y++)
			for (int x = box->lo[0]; x < box->hi[0]; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
				c->albedo[3] = 1;
				c->emission[0] = c->emission[1] = c->emission[2] = box->emission;
			}
	if (backWall > 0)
		for (int y = 7; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, 0, n);
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
				c->albedo[3] = 1;
				c->emission[0] = c->emission[1] = c->emission[2] = backWall;
			}
}
static uint16_t rrGuide(int face, int code, int coverage) { return (uint16_t)(0x7800u + (face << 7) + (code << 3) + coverage); }
// A ray from the eye against the floor plane and the box (camera-relative). Returns 0 sky, 1 floor, 2 box.
static int rrCast(const float eye[3], const double d[3], const RrBox *box, simd_float4 grid, double *t) {
	int kind = 0;
	*t = 1e30;
	double floorY = 7 + grid.y;
	if (d[1] < 0) {
		*t = (floorY - eye[1]) / d[1];
		kind = 1;
	}
	double t0 = -1e30, t1 = 1e30;
	for (int k = 0; k < 3; k++) {
		double lo = box->lo[k] + grid[k], hi = box->hi[k] + grid[k];
		if (fabs(d[k]) < 1e-12) {
			if (eye[k] < lo || eye[k] > hi) t1 = -1;
			continue;
		}
		double a = (lo - eye[k]) / d[k], b = (hi - eye[k]) / d[k];
		t0 = fmax(t0, fmin(a, b));
		t1 = fmin(t1, fmax(a, b));
	}
	if (t1 >= t0 && t0 > 0 && t0 < *t) {
		*t = t0;
		kind = 2;
	}
	return kind;
}
static void rrUploadHalf(Enc *enc, id<MTLTexture> t, const _Float16 *values) {
	int pitch = (int)t.width * 8;
	id<MTLBuffer> b = [enc->ctx->device newBufferWithBytes:values length:(NSUInteger)pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch * t.height
	       sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0
	destinationOrigin:MTLOriginMake(0, 0, 0)];
	[c endEncoding];
	[b release];
	finish(enc);
}
// Floor tiles for (h): while codes is set, the floor's roughness code is codes[block x] (-1 no rough guide, RR_TEXTURED a
// textured metal: codes 6 to 8 by sixteenth of a block), and blocks[pixel] receives the floor block x under each pixel
// (-1 off the floor).
enum { RR_TEXTURED = 100 };
static struct {
	const int *codes;
	int *blocks;
} rrTiles;
// Draws the raster view: depth, raster depth, guides and the scene's base colour (the floor shows its raster environment,
// the box its emission, the sky dark blue). Returns the depth for the CPU reference.
static float *rrRaster(Enc *enc, GiPixel *s, id<MTLTexture> scene, id<MTLTexture> depthTexture, const GiPixelParams *p,
                       simd_float4x4 viewProj, const RrBox *box, int code, const float tint[3]) {
	int w = (int)scene.width, h = (int)scene.height;
	float *depth = calloc((size_t)w * h, sizeof(float)), eye[3];
	_Float16 *material = calloc((size_t)w * h * 4, sizeof(_Float16)), *replaced = calloc((size_t)w * h * 4, sizeof(_Float16)),
	         *base = calloc((size_t)w * h * 4, sizeof(_Float16));
	wrEye(p, eye);
	uint16_t guide = rrGuide(2, code, 7);
	const float environment[3] = {.04f, .045f, .05f};
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			float q[3];
			wrUnproject(p, x + .5f, y + .5f, .5f, q);
			double d[3], len = 0, t;
			for (int k = 0; k < 3; k++) len += (d[k] = q[k] - eye[k]) * d[k];
			len = sqrt(len);
			for (int k = 0; k < 3; k++) d[k] /= len;
			int kind = rrCast(eye, d, box, p->grid, &t), i = y * w + x;
			_Float16 *m = material + 4 * i, *r = replaced + 4 * i, *b = base + 4 * i;
			b[3] = 1;
			if (rrTiles.blocks) rrTiles.blocks[i] = -1;
			if (kind == 0) {
				b[0] = .02f, b[1] = .03f, b[2] = .05f;
				continue;
			}
			simd_float4 clip = simd_mul(viewProj, (simd_float4){eye[0] + d[0] * t, eye[1] + d[1] * t, eye[2] + d[2] * t, 1});
			depth[i] = clip.z / clip.w;
			if (kind == 2) {
				for (int c = 0; c < 3; c++) b[c] = box->emission * (float)((float *)testGpu.contents)[44];
				continue;
			}
			uint16_t here = guide;
			if (rrTiles.codes) {
				double fx = eye[0] + d[0] * t - p->grid.x, fz = eye[2] + d[2] * t - p->grid.z;
				int block = (int)fmin(fmax(floor(fx), 0), p->grid.w - 1), tile = rrTiles.codes[block];
				if (tile == RR_TEXTURED) {
					uint32_t u = (uint32_t)(int)floor(fx * 16), v = (uint32_t)(int)floor(fz * 16);
					tile = 6 + (int)(((u * 0x9e3779b1u) ^ (v * 0x85ebca77u)) * 0xc2b2ae3du >> 16) % 3;
				}
				if (rrTiles.blocks) rrTiles.blocks[i] = block;
				if (tile < 0) {
					for (int c = 0; c < 3; c++) b[c] = environment[c] * tint[c];
					continue;
				}
				here = rrGuide(2, tile, 7);
			}
			for (int c = 0; c < 3; c++) {
				m[c] = tint[c];
				r[c] = environment[c] * tint[c];
				b[c] = environment[c] * tint[c];
			}
			memcpy(m + 3, &here, 2);
		}
	wrUpload(enc, depthTexture, depth);
	wrUpload(enc, s->rasterDepth, depth);
	rrUploadHalf(enc, s->material, material);
	rrUploadHalf(enc, s->replaced, replaced);
	rrUploadHalf(enc, scene, base);
	free(material);
	free(replaced);
	free(base);
	return depth;
}
// The kernel's alpha for a roughness code.
static double rrAlpha(int code) {
	float rough = .075f + (float)code * (.925f / 15.0f);
	return code == 0 ? 0 : (double)rough * rough;
}
// The raster highlight's GGX alpha for a labPBR smoothness (terrain_own.metal: perRough = 1 - smoothness, soPbrGgx with
// rough = perRough^2), and the roughness code of the guide the terrain shader writes for it: its GI block hands
// giPackRoughGuide the perceptual roughness, which ptgi_guides.metal quantises.
static double rrRasterAlpha(float smoothness) {
	float perRough = fminf(fmaxf(1 - smoothness, .045f), 1);
	return fmax((double)perRough * perRough, .0025);
}
static int rrTerrainCode(float smoothness) {
	float handed = fminf(fmaxf(1 - smoothness, .045f), 1);
	return (int)fminf(fmaxf(roundf((handed - .075f) * (15.0f / .925f)), 0), 15);
}
// The CPU reference of one texel: the integral over the box's faces that face the point of D G2 / (4 n.v) cos / r^2,
// times the box's emission. n is the floor's +Y; P camera-relative, v toward the eye.
static double rrReference(simd_double3 P, simd_double3 v, double alpha, const RrBox *box, simd_float4 grid, int steps) {
	double a2 = alpha * alpha, nv = v.y, vRoot = sqrt(a2 + (1 - a2) * nv * nv), sum = 0;
	if (nv <= 0) return 0;
	for (int axis = 0; axis < 3; axis++)
		for (int side = 0; side < 2; side++) {
			double sign = side ? 1 : -1, c = (side ? box->hi[axis] : box->lo[axis]) + grid[axis];
			if ((P[axis] - c) * sign <= 0) continue;
			int u = (axis + 1) % 3, w = (axis + 2) % 3;
			double u0 = box->lo[u] + grid[u], u1 = box->hi[u] + grid[u], w0 = box->lo[w] + grid[w], w1 = box->hi[w] + grid[w];
			int su = (int)ceil(steps * (u1 - u0)), sw = (int)ceil(steps * (w1 - w0));
			double du = (u1 - u0) / su, dw = (w1 - w0) / sw;
			for (int i = 0; i < su; i++)
				for (int j = 0; j < sw; j++) {
					simd_double3 Q;
					Q[axis] = c;
					Q[u] = u0 + (i + .5) * du;
					Q[w] = w0 + (j + .5) * dw;
					simd_double3 d = Q - P;
					double r2 = simd_length_squared(d), r = sqrt(r2);
					simd_double3 l = d / r;
					double nl = l.y;
					if (nl <= 0) continue;
					double cosE = (P[axis] - c) * sign / r;
					simd_double3 hv = simd_normalize(v + l);
					double nh = hv.y, k = nh * nh * (a2 - 1) + 1;
					double D = a2 / (M_PI * k * k), lRoot = sqrt(a2 + (1 - a2) * nl * nl);
					double G2 = 2 * nv * nl / (nl * vRoot + nv * lRoot);
					sum += D * G2 / (4 * nv) * cosE / r2 * du * dw;
				}
		}
	return sum * box->emission;
}
// A trace texel's surface point (its centre raster pixel, the kernel's .003 lift) and view vector, or false if the
// kernel keeps no sample there.
static bool rrTexel(const GiPixelParams *packed, const float *depth, int w, int tx, int ty, simd_double3 *P, simd_double3 *v) {
	int rx = (int)fminf((tx + .5f) * packed->screen.x / packed->screen.z, packed->screen.x - 1);
	int ry = (int)fminf((ty + .5f) * packed->screen.y / packed->screen.w, packed->screen.y - 1);
	float z = depth[ry * w + rx];
	if (z <= 0) return false;
	float pos[3], near[3];
	wrUnproject(packed, rx + .5f, ry + .5f, z, pos);
	wrUnproject(packed, rx + .5f, ry + .5f, 1, near);
	simd_double3 position = {pos[0], pos[1], pos[2]}, front = {near[0], near[1], near[2]};
	if (fabs(position.y - (7 + packed->grid.y)) > 1e-3) return false; // the box, not the floor
	*P = position + (simd_double3){0, .003, 0};
	simd_double3 local = *P - (simd_double3){packed->grid.x, packed->grid.y, packed->grid.z};
	if (simd_reduce_min(local) < 0 || simd_reduce_max(local) >= packed->grid.w) return false;
	*v = simd_normalize(front - position);
	return true;
}
static void rrView(GiPixelParams *p, float pitch) {
	simd_float4x4 view = wrPitch(pitch), viewProj = simd_mul(p->projection, view);
	p->view = view;
	p->invViewProj = simd_inverse(viewProj);
	p->prevViewProj = viewProj;
}
static void rrSavePng(const char *path, const float *rgba, int w, int h) {
	uint8_t *out = malloc((size_t)w * h * 4);
	for (long i = 0; i < (long)w * h; i++)
		for (int c = 0; c < 4; c++) {
			if (c == 3) { out[4 * ((long)(h - 1 - i / w) * w + i % w) + 3] = 255; continue; }
			double v = fmax(rgba[4 * i + c] * 2.0, 0);
			v /= 1 + v;
			v = v <= .0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - .055;
			out[4 * ((long)(h - 1 - i / w) * w + i % w) + c] = (uint8_t)lround(fmin(v, 1) * 255);
		}
	CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef context = CGBitmapContextCreate(out, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
	CGImageRef image = CGBitmapContextCreateImage(context);
	CGImageDestinationRef dest = CGImageDestinationCreateWithURL((CFURLRef)[NSURL fileURLWithPath:@(path)], CFSTR("public.png"), 1, NULL);
	check(dest != NULL, "PNG file");
	CGImageDestinationAddImage(dest, image, NULL);
	check(CGImageDestinationFinalize(dest), "PNG written");
	CFRelease(dest);
	CGImageRelease(image);
	CGContextRelease(context);
	CGColorSpaceRelease(space);
	free(out);
	printf("ROUGH png %s\n", path);
}
static GiPixelParams rrPacked(const GiPixel *s, GiPixelParams p) {
	p.screen.z = s->w;
	p.screen.w = s->h;
	return p;
}

// (a) Bias against the CPU GGX reference.
static void rrBias(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp) {
	int w = (int)scene.width;
	const float white[3] = {1, 1, 1};
	rrScene(cells, gp->info[0], &rrLamp, 0);
	publish(g, cells, gp);
	// Smoothnesses whose perceptual roughness falls on a code's centre (codes 4, 7 and 12), so the guide's quantisation
	// adds nothing and the raster's alpha is the one the kernel must sample.
	const float smoothness[3] = {1 - (.075f + 4 * .925f / 15), 1 - (.075f + 7 * .925f / 15), 1 - (.075f + 12 * .925f / 15)};
	const int frames = 256;
	int codes[3];
	for (int c = 0; c < 3; c++) {
		codes[c] = rrTerrainCode(smoothness[c]);
		simd_float4x4 viewProj = simd_mul(p.projection, p.view);
		float *opaque = rrRaster(enc, s, scene, depth, &p, viewProj, &rrLamp, codes[c], white);
		GiPixelParams packed = rrPacked(s, p);
		double alpha = rrRasterAlpha(smoothness[c]);
		check(fabs(rrAlpha(codes[c]) - alpha) < 1e-5 * alpha, "the guide's roughness code decodes to the raster highlight's alpha");
		// Every third texel each way: the reference integral per texel is the CPU's cost.
		int texels = 0, cap = s->w * s->h;
		int *index = malloc(cap * sizeof(int));
		double reference = 0;
		for (int ty = 0; ty < s->h; ty += 3)
			for (int tx = 0; tx < s->w; tx += 3) {
				simd_double3 P, v;
				if (!rrTexel(&packed, opaque, w, tx, ty, &P, &v)) continue;
				reference += rrReference(P, v, alpha, &rrLamp, p.grid, 96);
				index[texels++] = ty * s->w + tx;
			}
		reference /= texels;
		double sum = 0, sum2 = 0;
		for (int f = 0; f < frames; f++) {
			p.control.z = 7000 + 1000 * c + f;
			p.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "rough reflection resolve");
			check(s->rough && s->rough->sampled, "rough reflection samples exist while the switch is on");
			float *raw = pixels(enc, s->rough->sampled);
			uint32_t *keys = NULL;
			if (f == 0) {
				// The kernel keeps a sample exactly where the CPU expects one.
				id<MTLTexture> k = s->rough->keys;
				id<MTLBuffer> b = [enc->ctx->device newBufferWithLength:k.width * k.height * 4 options:MTLResourceStorageModeShared];
				id<MTLBlitCommandEncoder> blit = [mc_frame_cmd(enc) blitCommandEncoder];
				[blit copyFromTexture:k sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
				           sourceSize:MTLSizeMake(k.width, k.height, 1) toBuffer:b destinationOffset:0
				   destinationBytesPerRow:k.width * 4 destinationBytesPerImage:k.width * k.height * 4];
				[blit endEncoding];
				finish(enc);
				keys = b.contents;
				for (int i = 0; i < texels; i++) check(keys[index[i]] != 0, "the kernel samples every floor texel the CPU expects");
				[b release];
			}
			double mean = 0;
			for (int i = 0; i < texels; i++) mean += (raw[4 * index[i]] + raw[4 * index[i] + 1] + raw[4 * index[i] + 2]) / 3;
			mean /= texels;
			sum += mean;
			sum2 += mean * mean;
			free(raw);
		}
		double mean = sum / frames, sd = sqrt(fmax(sum2 / frames - mean * mean, 0) * frames / (frames - 1)),
		       se = sd / sqrt(frames), zscore = (mean - reference) / se;
		// The reference's own error: the same texels at half the steps.
		double coarse = 0;
		for (int i = 0; i < texels; i++) {
			simd_double3 P, v;
			rrTexel(&packed, opaque, w, index[i] % s->w, index[i] / s->w, &P, &v);
			coarse += rrReference(P, v, alpha, &rrLamp, p.grid, 48);
		}
		coarse /= texels;
		printf("ROUGH_BIAS code=%d alpha=%.4f texels=%d frames=%d gpu=%.6f reference=%.6f (half steps %.6f) se=%.6f z=%.2f rel=%.4f\n",
		       codes[c], alpha, texels, frames, mean, reference, coarse, se, zscore, mean / reference - 1);
		// The midpoint rule's error falls with the square of the step: at 96 steps it is about a third of the difference.
		check(fabs(coarse - reference) / 3 < se / 4, "the reference integral is converged well inside the standard error");
		check(fabs(zscore) < 3, "rough reflection samples are unbiased against the CPU GGX reference (|z| < 3)");
		free(index);
		free(opaque);
	}
}

// (b) Code 0 against the mirror pass, (c) off.
static void rrMirror(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *gp) {
	check(mc_gipixel_mirrors(s), "compile native specular pipeline");
	mirrorGuideRestart(s, g, enc, scene, depth, p); // (GI_ALSO=fixed: the guides made again with write first)
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	memset(cells, 0, n * n * n * sizeof(*cells));
	for (int y = 0; y < n; y++)
		for (int x = 0; x < n; x++) {
			cells[giIndex(x, y, 6, n)].albedo[3] = 1;
			GiCell *donor = cells + giIndex(x, y, 22, n);
			donor->albedo[3] = 1;
			donor->albedo[0] = donor->albedo[1] = donor->albedo[2] = .6f;
			donor->emission[x < 10 ? 0 : 2] = 1;
		}
	publish(g, cells, gp);
	float near = .1f, far = 100, z = (near * far / (far - near)) / 9 - near / (far - near);
	clearDepth(enc, depth, z);
	fill(enc, s->rasterDepth, &z, 4);
	// The mirror fixture's camera: looking straight at the wall.
	p.view = matrix_identity_float4x4;
	p.invViewProj = simd_inverse(p.projection);
	p.prevViewProj = p.projection;
	p.settings = (simd_float4){1, 0, 0, 0};
	p.sun = p.sky = (simd_float4){0};
	p.lightDir.w = 1;
	p.control = (simd_uint4){1, 1, 0, 1};
	_Float16 mirror[4] = {1, 1, 1, 0}, rough[4] = {1, 1, 1, 0}, environment[4] = {.25f, .25f, .25f, 0},
	         base[4] = {.25f, .25f, .25f, .75f};
	uint16_t mirrorGuide = 0x6800 + (4u << 8) + 255, roughGuide = rrGuide(4, 0, 7);
	memcpy(mirror + 3, &mirrorGuide, 2);
	memcpy(rough + 3, &roughGuide, 2);
	float *frame[3];
	for (int k = 0; k < 3; k++) {
		mc_gipixel_rough_reflections(s, k == 1);
		fill(enc, s->material, k == 0 ? mirror : rough, 8);
		fill(enc, s->replaced, environment, 8);
		fill(enc, scene, base, 8);
		p.control.z = 500 + k;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "mirror and code-0 resolve");
		frame[k] = pixels(enc, scene);
	}
	// With the built-in materials on (GI_ALSO=materials) the rough passes also serve the materials' reflections
	// (mc_gipixel_materials): they stay allocated with this switch off and free only when both are off.
	if (giAlso("materials")) check(s->rough != NULL, "with the built-in materials on, the rough passes stay allocated");
	else check(s->rough == NULL, "the switch off frees every rough-reflection resource");
	int compared = 0, close = 0, offSame = 0, offKept = 0;
	double worst = 0;
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = 4 * (y * w + x);
			bool seamOk = abs(2 * x + 1 - w) > 8;
			for (int c = 0; c < 4; c++) offSame += frame[2][i + c] == base[c];
			if (!seamOk) continue;
			compared++;
			double diff = 0;
			for (int c = 0; c < 4; c++) diff = fmax(diff, fabs(frame[1][i + c] - frame[0][i + c]) / fmax(1, fabs(frame[0][i + c])));
			worst = fmax(worst, diff);
			close += diff <= 2e-3;
			double kept = 0;
			for (int c = 0; c < 4; c++) kept = fmax(kept, fabs(frame[2][i + c] - frame[1][i + c]) / fmax(1, fabs(frame[1][i + c])));
			offKept += kept <= 2e-3;
			if (diff > 2e-3 && getenv("GI_ROUGH_DEBUG") && compared % 97 == 0)
				printf("MIRRORDIFF x=%d y=%d mirror=(%.4f %.4f %.4f) rough=(%.4f %.4f %.4f)\n", x, y, frame[0][i], frame[0][i+1], frame[0][i+2], frame[1][i], frame[1][i+1], frame[1][i+2]);
		}
	float *left = frame[1] + 4 * ((h / 2) * w + w / 3), *right = frame[1] + 4 * ((h / 2) * w + 2 * w / 3);
	printf("ROUGH_MIRROR code0 left=(%.4f,%.4f,%.4f) right=(%.4f,%.4f,%.4f) within 2e-3: %d of %d, worst %.5f; off unchanged %d of %d\n",
	       left[0], left[1], left[2], right[0], right[1], right[2], close, compared, worst, offSame, 4 * w * h);
	check(left[0] > .9f && left[2] < .001f && right[2] > .9f && right[0] < .001f, "code 0 shows the mirror's donor colours");
	check(close >= .995 * compared, "roughness code 0 reproduces the mirror pass's composed frame");
	if (giAlso("materials")) {
		// The materials honour a pack's rough guide with this switch off (a pack's own maps win): the frame keeps the
		// code-0 reflection.
		printf("ROUGH_MIRROR_MATERIALS switch off with the built-in materials on: %d of %d pixels keep the code-0 reflection\n",
		       offKept, compared);
		check(offKept >= .995 * compared, "with the built-in materials on, rough guides still reflect with this switch off");
	} else check(offSame == 4 * w * h, "switched off, rough guides leave the raster colour unchanged");
	for (int k = 0; k < 3; k++) free(frame[k]);
}

// An edit far from the floor: the block in the volume's far top corner placed or taken away, published with its change
// box. Returns whether the publication carried one.
static bool rrEditFar(GiState *g, GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	GiCell *c = cells + giIndex(n - 1, n - 1, n - 1, n);
	c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
	c->albedo[3] = c->albedo[3] ? 0 : 1;
	publish(g, cells, gp);
	return g->current.changes.minimum.w > 0;
}
// Whether frame f of a held run measured from frame first edits far from the floor: edit > 0 every edit frames from
// first on, edit < 0 once, at first.
static bool rrEditNow(int edit, int f, int first) {
	return f >= first && (edit > 0 ? (f - first) % edit == 0 : edit < 0 && f == first);
}
// (d) Specks in a held view (edit: rrEditNow).
static void rrSpecks(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *gp, int debug, int edit, SpeckTotals *totals) {
	const float white[3] = {1, 1, 1};
	rrScene(cells, gp->info[0], &rrSpark, .05f);
	publish(g, cells, gp);
	float *opaque = rrRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), &rrSpark, 7, white);
	free(opaque);
	mc_gipixel_rough_debug(s, debug);
	SpeckMeter meter;
	speckMeterOpen(&meter, s->w, s->h, 1, SPECK_REFERENCE);
	memset(totals, 0, sizeof(*totals));
	const int measured = 128;
	float *rgba = malloc((size_t)s->w * s->h * 4 * sizeof(float));
	bool boxed = true;
	for (int f = 0; f < SPECK_SETTLE + SPECK_REFERENCE + measured; f++) {
		if (rrEditNow(edit, f, SPECK_SETTLE + SPECK_REFERENCE)) boxed = rrEditFar(g, cells, gp) && boxed;
		p.control.z = 20000 + f;
		p.control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "held rough view");
		if (f < SPECK_SETTLE) continue;
		float *filtered = pixels(enc, s->rough->filtered), *raw = pixels(enc, s->rough->sampled);
		for (int i = 0; i < s->w * s->h; i++) {
			bool any = filtered[4 * i] + filtered[4 * i + 1] + filtered[4 * i + 2] + filtered[4 * i + 3] > 0;
			for (int c = 0; c < 3; c++) rgba[4 * i + c] = filtered[4 * i + c];
			rgba[4 * i + 3] = any ? 1 : 0;
		}
		if (!speckMeterReferenced(&meter)) speckMeterReference(&meter, f, rgba);
		else speckMeterMeasure(&meter, f, rgba, raw, totals);
		free(filtered);
		free(raw);
	}
	speckMeterTotals(&meter, totals);
	speckMeterClose(&meter);
	free(rgba);
	mc_gipixel_rough_debug(s, 0);
	check(boxed, "an edit far from the floor is published with a change box");
	printf("ROUGH_SPECKS %s%s: specks a frame at 25%%/50%%/100%% %.3f/%.3f/%.3f, starts a second %.3f/%.3f/%.3f, largest excess %.2f\n",
	       debug == 1 ? "pre-blur and clamp off" : debug == 16 ? "cap before the light fix" : "full filter",
	       edit > 0 ? ", a far block edited every 4 frames" : edit < 0 ? ", a far block edited once" : "", totals->specks[0], totals->specks[1], totals->specks[2],
	       totals->starts[0], totals->starts[1], totals->starts[2], totals->largest);
}

// (e) The reflection's lag behind a sliding camera, in frames of its own motion.
static double rrCentroid(const float *image, const float *weightMask, int w, int h) {
	double sum = 0, moment = 0;
	for (int y = 0; y < h; y += 2)
		for (int x = 0; x < w; x += 2) {
			int i = y * w + x;
			if (!weightMask[i]) continue;
			double l = image[i];
			sum += l;
			moment += l * x;
		}
	return sum > 0 ? moment / sum : 0;
}
static double rrMotionSettled; // (the last virtual-point run's settled offset, texels)
static double rrMotion(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp, int debug) {
	int w = (int)scene.width;
	const float white[3] = {1, 1, 1};
	enum { still = 48, moving = 24, window = 8 };
	const int code = 3;
	const float step = .08f;
	double alpha = rrAlpha(code);
	rrScene(cells, gp->info[0], &rrLamp, 0);
	publish(g, cells, gp);
	mc_gipixel_rough_debug(s, debug);
	int texels = s->w * s->h;
	float *gpuLuma = calloc(texels, sizeof(float)), *refLuma = calloc(texels, sizeof(float)), *mask = calloc(texels, sizeof(float));
	double offset[still + moving] = {0}, refCentroid[still + moving] = {0};
	simd_float4x4 viewProj = simd_mul(p.projection, p.view);
	for (int f = 0; f < still + moving; f++) {
		bool slide = f >= still;
		// The scene holds still in the world while the camera slides +x: the grid moves -x relative to the eye.
		if (slide) p.grid.x -= step;
		p.prevViewProj = viewProj;
		if (slide) p.prevViewProj.columns[3] += viewProj.columns[0] * step;
		float *opaque = rrRaster(enc, s, scene, depth, &p, viewProj, &rrLamp, code, white);
		p.control.z = 40000 + f;
		p.control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "sliding rough view");
		if (f >= still - window) {
			GiPixelParams packed = rrPacked(s, p);
			float *filtered = pixels(enc, s->rough->filtered);
			for (int ty = 0; ty < s->h; ty += 2)
				for (int tx = 0; tx < s->w; tx += 2) {
					int i = ty * s->w + tx;
					simd_double3 P, v;
					mask[i] = rrTexel(&packed, opaque, w, tx, ty, &P, &v);
					refLuma[i] = mask[i] ? rrReference(P, v, alpha, &rrLamp, p.grid, 32) : 0;
					gpuLuma[i] = mask[i] ? (filtered[4 * i] + filtered[4 * i + 1] + filtered[4 * i + 2]) / 3 : 0;
				}
			free(filtered);
			refCentroid[f] = rrCentroid(refLuma, mask, s->w, s->h);
			offset[f] = rrCentroid(gpuLuma, mask, s->w, s->h) - refCentroid[f];
		}
		free(opaque);
	}
	double settled = 0, lagging = 0;
	for (int f = still - window; f < still; f++) settled += offset[f] / window;
	double speed = (refCentroid[still + moving - 1] - refCentroid[still]) / (moving - 1);
	for (int f = still + moving - window; f < still + moving; f++) lagging += (offset[f] - settled) / window;
	double lag = -lagging / speed; // positive: it trails (sits where the reference was frames earlier); negative: it leads
	if (debug == 0) rrMotionSettled = settled;
	printf("ROUGH_MOTION %s: reflection moves %.3f texels a frame, settled offset %.3f, offset while sliding %.3f, lag %.2f frames\n",
	       debug == 2 ? "surface reprojection" : "virtual-point reprojection", speed, settled, lagging + settled, lag);
	free(gpuLuma);
	free(refLuma);
	free(mask);
	mc_gipixel_rough_debug(s, 0);
	return lag;
}

// (f): the census against no census over frames with and without metal in view.
static void rrCensus(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *gp) {
	const float white[3] = {1, 1, 1};
	static const char pattern[] = "MMMMMMMMMMMMNMMMMNNNNNMMMMMMNNMMMMMM"; // M metal in view, N none
	enum { frames = sizeof(pattern) - 1 };
	rrScene(cells, gp->info[0], &rrLamp, 0);
	publish(g, cells, gp);
	simd_float4x4 viewProj = simd_mul(p.projection, p.view);
	p.prevViewProj = viewProj;
	uint64_t hashes[2][frames];
	int skipped = 0, ran = 0, differ = 0, empty = 0;
	const _Float16 none[4] = {0, 0, 0, 0};
	// (GI_ALSO=fixed: GI_FIXED's other trials on both sides)
	int others = giAlso("fixed") && getenv("GI_FIXED") ? atoi(getenv("GI_FIXED")) & ~2 : 0;
	for (int census = 0; census < 2; census++) {
		mc_gipixel_fixed(s, others | (census ? 2 : 0));
		for (int f = 0; f < frames; f++) {
			float *opaque = rrRaster(enc, s, scene, depth, &p, viewProj, &rrLamp, 3, white);
			free(opaque);
			if (pattern[f] == 'N') fill(enc, s->material, none, 8);
			p.control.z = 41000 + f;
			p.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "census run");
			float *composed = pixels(enc, scene);
			uint64_t h = 1469598103934665603ull;
			const unsigned char *bytes = (const unsigned char *)composed;
			for (size_t i = 0; i < 4 * sizeof(float) * scene.width * scene.height; i++) h = (h ^ bytes[i]) * 1099511628211ull;
			hashes[census][f] = h;
			if (pattern[f] == 'M') {
				float *filtered = pixels(enc, s->rough->filtered);
				int lit = 0;
				for (int i = 0; i < s->w * s->h; i++) lit += filtered[4 * i] > 0;
				empty += lit == 0;
				free(filtered);
			}
			free(composed);
			if (census) {
				const uint32_t *words = (const uint32_t *)s->rough->census.contents;
				uint32_t set = (s->rough->censusSet + 2) % 3; // (this frame's)
				bool filterRan = words[set * GI_ROUGH_CENSUS_WORDS + 8] != 0;
				skipped += pattern[f] == 'N' && !filterRan;
				ran += pattern[f] == 'M' && filterRan;
			}
		}
	}
	mc_gipixel_fixed(s, others);
	int nones = 0;
	for (int f = 0; f < frames; f++) {
		differ += hashes[0][f] != hashes[1][f];
		nones += pattern[f] == 'N';
	}
	printf("ROUGH_CENSUS frames=%d without metal=%d skipped=%d with metal ran=%d of %d, frames differing=%d, metal frames with no "
	       "reflection=%d\n", frames, nones, skipped, ran, frames - nones, differ, empty);
	check(empty == 0, "the census fixture's metal frames show a reflection");
	check(differ == 0, "the rough census composes every frame bit for bit as without it, metal leaving and returning");
	check(skipped == nones && ran == frames - nones, "the rough census runs the filter on exactly the frames with metal in view");
}
// GI_ROUGH_PNG=<prefix>: the composed frames of the lamp over a copper-tinted floor, switch off (the raster's own
// environment term) and on at codes 0, 3, 7 and 12, each after 48 held frames: <prefix>-off.png, <prefix>-code3.png, ...
static void rrPictures(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                       GiCell *cells, GiParams *gp, const char *prefix) {
	const float copper[3] = {.95f, .64f, .54f};
	rrScene(cells, gp->info[0], &rrLamp, 0);
	publish(g, cells, gp);
	const int codes[5] = {-1, 0, 3, 7, 12};
	for (int k = 0; k < 5; k++) {
		mc_gipixel_rough_reflections(s, codes[k] >= 0);
		for (int f = 0; f < 48; f++) {
			// The resolve composes over the scene: give each frame the raster's own colour again.
			free(rrRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), &rrLamp, codes[k] < 0 ? 7 : codes[k], copper));
			p.control.z = 60000 + 100 * k + f;
			p.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "picture resolve");
		}
		if (getenv("GI_ROUGH_DEBUG") && codes[k] >= 0) {
			float *a = pixels(enc, s->rough->sampled), *f = pixels(enc, s->rough->filtered);
			int i = (s->h / 3) * s->w + s->w / 5;
			printf("DEBUG code %d texel sample=(%.4f %.4f %.4f %.4f) filtered=(%.4f %.4f %.4f %.4f)\n", codes[k], a[4*i], a[4*i+1], a[4*i+2], a[4*i+3], f[4*i], f[4*i+1], f[4*i+2], f[4*i+3]);
			free(a); free(f);
		}
		float *last = pixels(enc, scene);
		char path[1024];
		if (codes[k] < 0) snprintf(path, sizeof path, "%s-off.png", prefix);
		else snprintf(path, sizeof path, "%s-code%d.png", prefix, codes[k]);
		rrSavePng(path, last, (int)scene.width, (int)scene.height);
		free(last);
	}
	mc_gipixel_rough_reflections(s, 0);
}

// GI_ROUGH_COST: GPU time of the reflection stage (the rough passes, GI_TIME_REFLECT), of the trace stage and of the whole
// resolve, switch off against on in ABBA blocks over the lamp-lit floor at code 7, each frame read alone from the timing
// readout. Take the GPU timing lock first.
static void rrCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                   GiParams *gp) {
	const float white[3] = {1, 1, 1};
	rrScene(cells, gp->info[0], &rrLamp, 0);
	publish(g, cells, gp);
	free(rrRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), &rrLamp, 7, white));
	mc_gi_timing_enable(1);
	for (int on = 0; on < 2; on++) {
		mc_gipixel_rough_reflections(s, on);
		for (int i = 0; i < 8; i++) {
			p.control.z++;
			p.control.w = i == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "warm-up resolve");
			finish(enc);
		}
	}
	usleep(30000);
	int rough = 0;
	float *info = pixels(enc, s->rough->aux);
	for (int i = 0; i < s->w * s->h; i++) rough += info[4 * i + 2] > 0;
	free(info);
	const int blocks = 8, frames = 24;
	float *reflect = calloc(blocks * frames, sizeof(float)), *total[2], *trace[2];
	for (int k = 0; k < 2; k++) {
		total[k] = calloc(blocks * frames, sizeof(float));
		trace[k] = calloc(blocks * frames, sizeof(float));
	}
	int count[2] = {0}, reflectCount = 0;
	for (int b = 0; b < blocks; b++) {
		int on = b % 4 == 1 || b % 4 == 2; // A B B A
		mc_gipixel_rough_reflections(s, on);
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
			else check(v[GI_TIMING_REFLECT] == 0, "no reflection stage while the switch is off");
		}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_rough_reflections(s, 0);
	float q[3], t0[3], t1[3], g0[3], g1[3];
	wrQuartiles(reflect, reflectCount, q);
	wrQuartiles(trace[0], count[0], t0);
	wrQuartiles(trace[1], count[1], t1);
	wrQuartiles(total[0], count[0], g0);
	wrQuartiles(total[1], count[1], g1);
	printf("ROUGH_COST grid %dx%d (%d texels), %d rough-metal texels (%.1f%%), %d frames per state in ABBA blocks\n", s->w, s->h,
	       s->w * s->h, rough, 100.0 * rough / (s->w * s->h), count[1]);
	printf("ROUGH_COST reflection stage median %.3f ms (quartiles %.3f-%.3f)\n", q[1], q[0], q[2]);
	printf("ROUGH_COST trace stage off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms\n", t0[1], t0[0], t0[2], t1[1], t1[0], t1[2]);
	printf("ROUGH_COST GI total off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms\n", g0[1], g0[0], g0[2], g1[1], g1[0], g1[2]);
	free(reflect);
	for (int k = 0; k < 2; k++) {
		free(total[k]);
		free(trace[k]);
	}
}

// (g) Light that arrives in a dark room. The fixture's own room with the lamp dark, then a change at frame RR_LIT_CHANGE,
// measured by the mean filtered reflection over the rough texels, each run beside a control with the same seeds whose
// history is reset once where the light arrives (p.control.w). Held and under TAA jitter.
enum { RR_LIT_ON, RR_LIT_DIM, RR_LIT_OFF, RR_LIT_LATE, RR_LIT_UNPUBLISHED, RR_LIT_MOVING, RR_LIT_CASES };
enum { RR_LIT_CHANGE = 16, RR_LIT_FRAMES = 64, RR_LIT_SEEDS = 4, RR_LIT_DELAY = 4, RR_LIT_MOVE = 16 };
static const char *const rrLitNames[RR_LIT_CASES] = {"lamp lit by its edit", "lamp lit by its edit in a dim room", "lamp put out", "lamp lit 4 frames after its edit",
                                                     "lamp lit with no publication", "lamp moving a block every 16 frames"};
// The frame whose history the control resets (the light's arrival), or for a moving lamp each move.
static bool rrLitArrives(int scenario, int f) {
	if (scenario == RR_LIT_MOVING) return f >= RR_LIT_CHANGE && (f - RR_LIT_CHANGE) % RR_LIT_MOVE == 0;
	return f == RR_LIT_CHANGE + (scenario == RR_LIT_LATE ? RR_LIT_DELAY : 0);
}
// This frame's view: the fixture's pitched camera, under jitter the Halton offset of a held TAA view (fixture.h).
static simd_float4x4 rrJitter(GiPixelParams *p, simd_float4x4 base, simd_float4x4 view, int f, bool jitter, int w, int h) {
	simd_float4x4 now = jitter ? fixtureJitteredProjection(base, f, 16, w, h) : base,
	              before = jitter ? fixtureJitteredProjection(base, f + 15, 16, w, h) : base, viewProj = simd_mul(now, view);
	p->projection = now;
	p->invViewProj = simd_inverse(viewProj);
	p->prevViewProj = simd_mul(before, view);
	return viewProj;
}
// The mean luminance of the filtered reflection over the rough texels, and optionally the brightest 0.1% of them.
static double rrFilteredMean(GiPixel *s, Enc *enc, double *top) {
	float *filtered = pixels(enc, s->rough->filtered), *info = pixels(enc, s->rough->aux);
	int texels = s->w * s->h, count = 0;
	float *values = malloc(texels * sizeof(float));
	double sum = 0;
	for (int i = 0; i < texels; i++) {
		if (info[4 * i + 2] <= 0) continue;
		float l = .2126f * filtered[4 * i] + .7152f * filtered[4 * i + 1] + .0722f * filtered[4 * i + 2];
		values[count++] = l;
		sum += l;
	}
	if (top) {
		int keep = count / 1000 > 1 ? count / 1000 : 1;
		double topSum = 0;
		for (int k = 0; k < keep; k++) { // (a partial selection: keep is small)
			int best = k;
			for (int i = k + 1; i < count; i++)
				if (values[i] > values[best]) best = i;
			float t = values[k];
			values[k] = values[best];
			values[best] = t;
			topSum += values[k];
		}
		*top = count ? topSum / keep : 0;
	}
	free(values);
	free(filtered);
	free(info);
	return count ? sum / count : 0;
}
static void rrLitRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *gp, int scenario, bool control, bool jitter, int seed, double *series) {
	const float white[3] = {1, 1, 1};
	RrBox lamp = rrLamp;
	lamp.emission = scenario == RR_LIT_ON || scenario == RR_LIT_DIM || scenario == RR_LIT_LATE ? 0 : 1;
	// (the dim room: a back wall whose glow lights the floor's reflection at about 1/100 of the lamp's)
	const float wall = scenario == RR_LIT_DIM ? 4e-6f : 0;
	rrScene(cells, gp->info[0], &lamp, wall);
	publish(g, cells, gp);
	simd_float4x4 base = p.projection, view = p.view;
	const float lights = p.settings.w;
	int w = (int)scene.width, h = (int)scene.height;
	for (int f = 0; f < RR_LIT_FRAMES; f++) {
		bool edit = false;
		if (f == RR_LIT_CHANGE && scenario != RR_LIT_UNPUBLISHED && scenario != RR_LIT_MOVING) {
			lamp.emission = scenario == RR_LIT_OFF ? 0 : 1;
			edit = true;
		}
		if (scenario == RR_LIT_MOVING && rrLitArrives(scenario, f)) {
			lamp.lo[0]++;
			lamp.hi[0]++;
			edit = true;
		}
		if (edit) {
			rrScene(cells, gp->info[0], &lamp, wall);
			publish(g, cells, gp);
		}
		// Block lights off (p.settings.w 0) hold the light back without a publication: the late lamp's light arrives
		// RR_LIT_DELAY frames after its edit, the unpublished one's at the change.
		bool dark = (scenario == RR_LIT_LATE && f < RR_LIT_CHANGE + RR_LIT_DELAY) || (scenario == RR_LIT_UNPUBLISHED && f < RR_LIT_CHANGE);
		p.settings.w = dark ? 0 : lights;
		simd_float4x4 viewProj = rrJitter(&p, base, view, f, jitter, w, h);
		free(rrRaster(enc, s, scene, depth, &p, viewProj, &lamp, 7, white));
		p.control.z = 90000 + 1000 * seed + f;
		p.control.w = f == 0 || (control && rrLitArrives(scenario, f));
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "light arriving in a dark room");
		series[f] = rrFilteredMean(s, enc, NULL);
	}
}
// A held view's specks and steadiness, the cap as now against the cap before the light fix (GiRoughFrame.debug 16, the
// history alone with its raw count): over 96 held frames after 32 to settle, three seeds, each rough texel's excess over
// its own mean of those frames; per frame the mean of the largest 0.1% of excesses (top), its worst frame, and the mean
// frame-to-frame change of the filtered image, all relative to the view's mean level.
typedef struct {
	double top, topWorst, change;
} RrHeld;
static RrHeld rrHeld(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *gp, const RrBox *box, float backWall, int code, int republish, int edit, int debug) {
	const float white[3] = {1, 1, 1};
	enum { settle = 32, measured = 96, seeds = 3 };
	RrHeld r = {0};
	mc_gipixel_rough_debug(s, debug);
	int texels = s->w * s->h;
	float *frames = malloc((size_t)measured * texels * sizeof(float)), *excess = malloc(texels * sizeof(float));
	double *own = malloc(texels * sizeof(double));
	bool *rough = calloc(texels, sizeof(bool));
	for (int seed = 0; seed < seeds; seed++) {
		rrScene(cells, gp->info[0], box, backWall);
		publish(g, cells, gp);
		free(rrRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), box, code, white));
		for (int f = 0; f < settle + measured; f++) {
			if (republish && f > 0 && f % republish == 0) publish(g, cells, gp);
			if (rrEditNow(edit, f, settle)) check(rrEditFar(g, cells, gp), "an edit far from the floor is published with a change box");
			p.control.z = 95000 + 1000 * seed + f;
			p.control.w = f == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "held rough view");
			if (f < settle) continue;
			float *filtered = pixels(enc, s->rough->filtered), *at = frames + (size_t)(f - settle) * texels;
			if (f == settle) {
				float *info = pixels(enc, s->rough->aux);
				for (int i = 0; i < texels; i++) rough[i] = info[4 * i + 2] > 0;
				free(info);
			}
			for (int i = 0; i < texels; i++) at[i] = .2126f * filtered[4 * i] + .7152f * filtered[4 * i + 1] + .0722f * filtered[4 * i + 2];
			free(filtered);
		}
		double level = 0;
		int count = 0;
		for (int i = 0; i < texels; i++) {
			own[i] = 0;
			if (!rough[i]) continue;
			for (int f = 0; f < measured; f++) own[i] += frames[(size_t)f * texels + i] / measured;
			level += own[i];
			count++;
		}
		level = fmax(level / fmax(count, 1), 1e-12);
		for (int f = 0; f < measured; f++) {
			int used = 0;
			double change = 0;
			for (int i = 0; i < texels; i++) {
				if (!rough[i]) continue;
				float v = frames[(size_t)f * texels + i];
				excess[used++] = v - (float)own[i];
				if (f > 0) change += fabs(v - frames[(size_t)(f - 1) * texels + i]);
			}
			int keep = used / 1000 > 1 ? used / 1000 : 1;
			double top = 0;
			for (int k = 0; k < keep; k++) { // (a partial selection: keep is small)
				int best = k;
				for (int i = k + 1; i < used; i++)
					if (excess[i] > excess[best]) best = i;
				float t = excess[k];
				excess[k] = excess[best];
				excess[best] = t;
				top += excess[k];
			}
			top /= keep * level;
			r.top += top / (seeds * measured);
			r.topWorst = fmax(r.topWorst, top);
			if (f > 0) r.change += change / fmax(used, 1) / level / (seeds * (measured - 1));
		}
	}
	free(frames);
	free(excess);
	free(own);
	free(rough);
	mc_gipixel_rough_debug(s, 0);
	return r;
}
static void rrLit(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                  GiParams *gp) {
	double series[2][RR_LIT_FRAMES], sum[2][RR_LIT_FRAMES];
	bool ok = true;
	for (int jitter = 0; jitter < 2; jitter++)
		for (int scenario = 0; scenario < RR_LIT_CASES; scenario++) {
			memset(sum, 0, sizeof sum);
			for (int seed = 0; seed < RR_LIT_SEEDS; seed++)
				for (int control = 0; control < 2; control++) {
					rrLitRun(s, g, enc, scene, depth, p, cells, gp, scenario, control, jitter, seed, series[control]);
					for (int f = 0; f < RR_LIT_FRAMES; f++) sum[control][f] += series[control][f] / RR_LIT_SEEDS;
				}
			const char *view = jitter ? "jittered" : "held";
			if (scenario == RR_LIT_OFF) {
				// What stays of the lit level 16 frames after the lamp went out, against the reset control's.
				double lit = sum[0][RR_LIT_CHANGE - 1], left = sum[0][RR_LIT_CHANGE + 16] / fmax(lit, 1e-12),
				       reset = sum[1][RR_LIT_CHANGE + 16] / fmax(lit, 1e-12);
				printf("ROUGH_LIT %s, %s: lit %.5f, 16 frames after %.4f of it (control %.4f), 4 frames after %.4f\n", rrLitNames[scenario],
				       view, lit, left, reset, sum[0][RR_LIT_CHANGE + 4] / fmax(lit, 1e-12));
				// (the edit keeps 3 frames of history, then the count grows again: about 3 / 19 is left after 16 frames)
				ok = ok && left <= reset + .2;
				continue;
			}
			// The ratio to the control 16 frames after the light arrived (for a moving lamp 15 after each move, averaged),
			// and at the last frame.
			double ratio = 0;
			int samples = 0;
			char line[512] = "";
			for (int f = 0; f < RR_LIT_FRAMES; f++) {
				if (!rrLitArrives(scenario, f)) continue;
				int at = f + (scenario == RR_LIT_MOVING ? RR_LIT_MOVE - 1 : 16);
				if (at >= RR_LIT_FRAMES) continue;
				ratio += sum[0][at] / fmax(sum[1][at], 1e-12);
				samples++;
				size_t used = strlen(line);
				snprintf(line + used, sizeof line - used, " %d:%.3f/%.3f/%.3f", at - f, sum[0][f + 1] / fmax(sum[1][f + 1], 1e-12),
				         sum[0][f + 4] / fmax(sum[1][f + 4], 1e-12), sum[0][at] / fmax(sum[1][at], 1e-12));
			}
			ratio /= samples;
			printf("ROUGH_LIT %s, %s: before %.6f, control %.5f, ratio to it 16 frames after %.3f (1/4/16 frames after:%s), at frame "
			       "%d %.3f\n", rrLitNames[scenario], view, sum[0][RR_LIT_CHANGE - 1], sum[1][RR_LIT_FRAMES - 1], ratio, line, RR_LIT_FRAMES - 1,
			       sum[0][RR_LIT_FRAMES - 1] / fmax(sum[1][RR_LIT_FRAMES - 1], 1e-12));
			ok = ok && ratio >= .9;
		}
	// No new specks and as steady (rrHeld): the small bright lamp of (d) at codes 7 and 12, the fixture's lamp at code 12, and
	// the lamp at code 7 with the same cells published again every 4 frames; then the bright lamp without the pre-blur and
	// clamp (debug 1), so the measure is seen to find specks.
	enum { kinds = 4 };
	RrHeld held[kinds][2], open;
	const char *names[kinds] = {"small bright lamp, code 7", "small bright lamp, code 12", "lamp, code 12",
	                            "lamp, code 7, republished every 4 frames"};
	for (int k = 0; k < kinds; k++)
		for (int old = 0; old < 2; old++)
			held[k][old] = rrHeld(s, g, enc, scene, depth, p, cells, gp, k < 2 ? &rrSpark : &rrLamp, k < 2 ? .05f : 0,
			                      k == 0 || k == 3 ? 7 : 12, k == 3 ? 4 : 0, 0, old ? 16 : 0);
	open = rrHeld(s, g, enc, scene, depth, p, cells, gp, &rrSpark, .05f, 7, 0, 0, 1);
	bool steady = open.top > 1.5 * held[0][0].top;
	for (int k = 0; k < kinds; k++) {
		printf("ROUGH_LIT_HELD %s: largest 0.1%% excess %.4f (cap before the fix %.4f), worst frame %.4f (%.4f), frame-to-frame "
		       "change %.5f (%.5f)\n", names[k], held[k][0].top, held[k][1].top, held[k][0].topWorst, held[k][1].topWorst,
		       held[k][0].change, held[k][1].change);
		steady = steady && held[k][0].top <= 1.05 * held[k][1].top && held[k][0].topWorst <= 1.1 * held[k][1].topWorst &&
		         held[k][0].change <= 1.05 * held[k][1].change;
	}
	printf("ROUGH_LIT_HELD small bright lamp, code 7, pre-blur and clamp off: largest 0.1%% excess %.4f, worst frame %.4f, "
	       "frame-to-frame change %.4f\n", open.top, open.topWorst, open.change);
	// An edit publication far from the floor (a block in the volume's far top corner placed or taken away, with its change
	// box) every 4 frames and once, under the small bright lamp at codes 7 and 12: no more specks than the cap before the
	// fix under the same edits, by the largest 0.1% of excesses and by the speck meter of (d). (Every edit shortens the
	// whole screen's history to GI_ROUGH_EDIT_FRAMES, so the view is noisier than without the edit with either cap; the
	// line without the edit is printed for that.)
	for (int k = 0; k < 2; k++)
		for (int edit = 4; edit >= -1; edit -= 5) {
			RrHeld e[2];
			for (int old = 0; old < 2; old++)
				e[old] = rrHeld(s, g, enc, scene, depth, p, cells, gp, &rrSpark, .05f, k ? 12 : 7, 0, edit, old ? 16 : 0);
			printf("ROUGH_LIT_HELD small bright lamp, code %d, a far block edited %s: largest 0.1%% excess %.4f (cap before the fix "
			       "%.4f, no edit %.4f), worst frame %.4f (%.4f, %.4f), frame-to-frame change %.5f (%.5f, %.5f)\n", k ? 12 : 7,
			       edit > 0 ? "every 4 frames" : "once", e[0].top, e[1].top, held[k][0].top, e[0].topWorst, e[1].topWorst,
			       held[k][0].topWorst, e[0].change, e[1].change, held[k][0].change);
			steady = steady && e[0].top <= 1.05 * e[1].top && e[0].topWorst <= 1.1 * e[1].topWorst && e[0].change <= 1.05 * e[1].change;
		}
	for (int edit = 4; edit >= -1; edit -= 5) {
		SpeckTotals now, before;
		rrSpecks(s, g, enc, scene, depth, p, cells, gp, 0, edit, &now);
		rrSpecks(s, g, enc, scene, depth, p, cells, gp, 16, edit, &before);
		for (int level = 0; level < 2; level++)
			steady = steady && now.specks[level] <= 1.03 * before.specks[level] + .05 && now.starts[level] <= 1.1 * before.starts[level] + .5;
	}
	check(ok, "light arriving in a dark room reaches 90% of a history reset's reflection within 16 frames, and a lamp put out "
	          "leaves at most a fifth of its light 16 frames after");
	check(steady, "the light fix adds no bright texels to a held view, also through edits far from it, and keeps a republished view as steady");
}

// (h) Bleed between materials. A floor of tiles two blocks wide in turn mirror (code 0), polished (code 2) and rough
// (code 12) along x, under a dark room whose back wall glows (emission 1) in its lowest block only, so the mirror tiles
// show it at full strength where the rough ones see a little of it. Each tile's filtered reflection by its distance in
// trace texels from the nearest texel of another tile, row by row, against the same floor with only that tile's kind
// a reflector (the others no rough guide): the difference, over the mirror's own level in that row, is what the
// neighbours fed it. Held (48 frames after 16) and with the camera sliding .08 block a frame sideways.
enum { RR_TILE_ALL, RR_TILE_ROUGH, RR_TILE_POLISHED, RR_TILE_CONFIGS, RR_TILE_NEAR = 5 };
static const int rrTileCodes[3] = {0, 2, 12};
static int rrTileKind(int block) { return block < 0 ? -1 : (block / 2) % 3; }
typedef struct {
	double *sum, *count; // [kind][distance 1..RR_TILE_NEAR][row]
} RrTileStats;
static void rrTileRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                      GiParams *gp, int config, bool strafe, int debug, RrTileStats *stats) {
	const float white[3] = {1, 1, 1};
	static const RrBox hidden = {{0, 0, 0}, {1, 1, 1}, 0}; // (inside the floor: no lamp)
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	rrScene(cells, n, &hidden, 0);
	for (int x = 0; x < n; x++) {
		GiCell *c = cells + giIndex(x, 7, 0, n);
		c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
		c->albedo[3] = 1;
		c->emission[0] = c->emission[1] = c->emission[2] = 1;
	}
	publish(g, cells, gp);
	int *codes = malloc(n * sizeof(int)), *blocks = malloc((size_t)w * h * sizeof(int));
	for (int x = 0; x < n; x++) {
		int kind = rrTileKind(x);
		codes[x] = config == RR_TILE_ALL || (config == RR_TILE_ROUGH && kind == 2) || (config == RR_TILE_POLISHED && kind == 1)
		               ? rrTileCodes[kind] : -1;
	}
	rrTiles.codes = codes;
	rrTiles.blocks = blocks;
	mc_gipixel_rough_debug(s, debug);
	enum { settle = 16, measured = 48 };
	const float step = .08f;
	simd_float4x4 viewProj = simd_mul(p.projection, p.view);
	memset(stats->sum, 0, 3 * RR_TILE_NEAR * s->h * sizeof(double));
	memset(stats->count, 0, 3 * RR_TILE_NEAR * s->h * sizeof(double));
	int *kinds = malloc(s->w * sizeof(int));
	for (int f = 0; f < settle + measured; f++) {
		p.prevViewProj = viewProj;
		if (strafe && f >= settle) {
			p.grid.x -= step;
			p.prevViewProj.columns[3] += viewProj.columns[0] * step;
		}
		free(rrRaster(enc, s, scene, depth, &p, viewProj, &hidden, 0, white));
		p.control.z = 70000 + f;
		p.control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "tiled rough floor");
		if (f < settle) continue;
		GiPixelParams packed = rrPacked(s, p);
		float *filtered = pixels(enc, s->rough->filtered);
		for (int ty = 0; ty < s->h; ty++) {
			int ry = (int)fminf((ty + .5f) * packed.screen.y / packed.screen.w, packed.screen.y - 1);
			for (int tx = 0; tx < s->w; tx++) {
				int rx = (int)fminf((tx + .5f) * packed.screen.x / packed.screen.z, packed.screen.x - 1);
				kinds[tx] = rrTileKind(blocks[ry * w + rx]);
			}
			for (int tx = 0; tx < s->w; tx++) {
				int kind = kinds[tx], distance = RR_TILE_NEAR;
				if (kind < 0) continue;
				for (int k = 1; k < RR_TILE_NEAR && distance == RR_TILE_NEAR; k++)
					if (tx - k < 0 || tx + k >= s->w || kinds[tx - k] != kind || kinds[tx + k] != kind) distance = k;
				int i = ty * s->w + tx, at = (kind * RR_TILE_NEAR + distance - 1) * s->h + ty;
				stats->sum[at] += .2126 * filtered[4 * i] + .7152 * filtered[4 * i + 1] + .0722 * filtered[4 * i + 2];
				stats->count[at]++;
			}
		}
		free(filtered);
	}
	free(kinds);
	mc_gipixel_rough_debug(s, 0);
	rrTiles.codes = NULL;
	rrTiles.blocks = NULL;
	free(codes);
	free(blocks);
}
// What a tile kind's texels at each distance gained from their neighbours, over the mirror's level in their rows.
static void rrTileBleed(const RrTileStats *all, const RrTileStats *alone, const RrTileStats *mirror, int kind, int rows,
                        double *bleed, double *level) {
	double *mirrorRow = calloc(rows, sizeof(double)), top = 0;
	for (int row = 0; row < rows; row++) {
		double sum = 0, count = 0;
		for (int d = 3; d <= RR_TILE_NEAR; d++) {
			sum += mirror->sum[(0 * RR_TILE_NEAR + d - 1) * rows + row];
			count += mirror->count[(0 * RR_TILE_NEAR + d - 1) * rows + row];
		}
		mirrorRow[row] = count > 0 ? sum / count : 0;
		top = fmax(top, mirrorRow[row]);
	}
	*level = top;
	for (int d = 1; d <= RR_TILE_NEAR; d++) {
		double gained = 0, scale = 0;
		for (int row = 0; row < rows; row++) {
			int at = (kind * RR_TILE_NEAR + d - 1) * rows + row;
			if (mirrorRow[row] < .5 * top || all->count[at] == 0 || alone->count[at] == 0) continue;
			gained += all->sum[at] / all->count[at] - alone->sum[at] / alone->count[at];
			scale += mirrorRow[row];
		}
		bleed[d - 1] = scale > 0 ? gained / scale : 0;
	}
	free(mirrorRow);
}
// Temporal noise of a held view (the spread of each rough texel's filtered value over 64 frames after 32, over the mean
// level), the whole floor one textured metal (codes 6 to 8 by sixteenth of a block) or code 7, under the fixture's lamp.
static double rrTileNoise(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          GiCell *cells, GiParams *gp, bool textured, int debug) {
	const float white[3] = {1, 1, 1};
	int n = gp->info[0], texels = s->w * s->h;
	rrScene(cells, n, &rrLamp, 0);
	publish(g, cells, gp);
	int *codes = malloc(n * sizeof(int));
	for (int x = 0; x < n; x++) codes[x] = textured ? RR_TEXTURED : 7;
	rrTiles.codes = codes;
	free(rrRaster(enc, s, scene, depth, &p, simd_mul(p.projection, p.view), &rrLamp, 7, white));
	rrTiles.codes = NULL;
	free(codes);
	mc_gipixel_rough_debug(s, debug);
	enum { settle = 32, measured = 64 };
	double *sum = calloc(texels, sizeof(double)), *sum2 = calloc(texels, sizeof(double));
	bool *rough = calloc(texels, sizeof(bool));
	for (int f = 0; f < settle + measured; f++) {
		p.control.z = 80000 + f;
		p.control.w = f == 0;
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "textured rough floor");
		if (f < settle) continue;
		float *filtered = pixels(enc, s->rough->filtered);
		if (f == settle) {
			float *info = pixels(enc, s->rough->aux);
			for (int i = 0; i < texels; i++) rough[i] = info[4 * i + 2] > 0;
			free(info);
		}
		for (int i = 0; i < texels; i++) {
			double l = .2126 * filtered[4 * i] + .7152 * filtered[4 * i + 1] + .0722 * filtered[4 * i + 2];
			sum[i] += l;
			sum2[i] += l * l;
		}
		free(filtered);
	}
	double level = 0, variance = 0;
	int count = 0;
	for (int i = 0; i < texels; i++) {
		if (!rough[i]) continue;
		double mean = sum[i] / measured;
		level += mean;
		variance += fmax(sum2[i] / measured - mean * mean, 0);
		count++;
	}
	free(sum);
	free(sum2);
	free(rough);
	mc_gipixel_rough_debug(s, 0);
	return count ? sqrt(variance / count) / fmax(level / count, 1e-12) : 0;
}
static void rrTileTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	size_t cellsPer = (size_t)3 * RR_TILE_NEAR * s->h;
	RrTileStats stats[RR_TILE_CONFIGS + 1];
	for (int k = 0; k <= RR_TILE_CONFIGS; k++) {
		stats[k].sum = malloc(cellsPer * sizeof(double));
		stats[k].count = malloc(cellsPer * sizeof(double));
	}
	bool ok = true;
	for (int strafe = 0; strafe < 2; strafe++)
		for (int old = 0; old < 2; old++) {
			// (a floor of one kind has nothing to bleed: run once, with roughness respected)
			for (int config = 0; config < RR_TILE_CONFIGS; config++)
				if (config == RR_TILE_ALL || !old)
					rrTileRun(s, g, enc, scene, depth, p, cells, gp, config, strafe, old ? 32 : 0,
					          &stats[config == RR_TILE_ALL && old ? RR_TILE_CONFIGS : config]);
			const RrTileStats *all = &stats[old ? RR_TILE_CONFIGS : RR_TILE_ALL];
			double rough[RR_TILE_NEAR], polished[RR_TILE_NEAR], level;
			rrTileBleed(all, &stats[RR_TILE_ROUGH], all, 2, s->h, rough, &level);
			rrTileBleed(all, &stats[RR_TILE_POLISHED], all, 1, s->h, polished, &level);
			printf("ROUGH_TILES %s, %s: mirror level %.4f; rough tile gains %.4f %.4f %.4f %.4f %.4f, polished %.4f %.4f %.4f %.4f "
			       "%.4f of it at 1, 2, 3, 4 and 5+ texels from another tile\n", strafe ? "sliding" : "held",
			       old ? "blind to roughness (before the fix)" : "roughness respected", level, rough[0], rough[1], rough[2],
			       rough[3], rough[4], polished[0], polished[1], polished[2], polished[3], polished[4]);
			if (!old)
				for (int d = 0; d < RR_TILE_NEAR; d++) ok = ok && fabs(rough[d]) <= .01 && fabs(polished[d]) <= .01;
		}
	for (int k = 0; k <= RR_TILE_CONFIGS; k++) {
		free(stats[k].sum);
		free(stats[k].count);
	}
	double textured = rrTileNoise(s, g, enc, scene, depth, p, cells, gp, true, 0),
	       texturedBefore = rrTileNoise(s, g, enc, scene, depth, p, cells, gp, true, 32),
	       uniform = rrTileNoise(s, g, enc, scene, depth, p, cells, gp, false, 0);
	printf("ROUGH_TILES textured metal (codes 6 to 8): temporal noise %.4f of its level (blind to roughness %.4f); "
	       "uniform code 7 %.4f\n", textured, texturedBefore, uniform);
	check(ok, "a rough or polished tile gains at most 1% of a neighbouring mirror's light, held and sliding");
	check(textured <= 1.05 * texturedBefore, "a textured metal keeps its samples: its noise rises by at most 5%");
}

static void roughReflectionTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                GiCell *cells, GiParams *gp) {
	setvbuf(stdout, NULL, _IOLBF, 0); // a failed check leaves through _exit
	check(gp->info[0] == 32, "the rough-metal fixture uses the 32-block scene");
	p.grid = rrGrid;
	p.settings = (simd_float4){1, 0, 2, 2}; // block lights as areas, as the game's default
	p.sun = p.sky = (simd_float4){0};
	p.lightDir = (simd_float4){0, 1, 0, 0};
	p.control = (simd_uint4){1, 1, 0, 1};
	rrView(&p, 16);
	if (getenv("GI_ROUGH_COST")) {
		rrCost(s, g, enc, scene, depth, p, cells, gp);
		return;
	}
	if (getenv("GI_ROUGH_PNG")) {
		rrPictures(s, g, enc, scene, depth, p, cells, gp, getenv("GI_ROUGH_PNG"));
		return;
	}
	// GI_ROUGH_PARTS picks parts by letter (default bsmrc): b bias, s specks, m motion, r mirror and off, c census; l light
	// arriving in a dark room, t tiles of different roughness side by side (their own suite steps).
	const char *parts = getenv("GI_ROUGH_PARTS") ? getenv("GI_ROUGH_PARTS") : "bsmrc";
	mc_gipixel_rough_reflections(s, 1);
	if (strchr(parts, 'b')) rrBias(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 's')) {
		SpeckTotals full, open;
		rrSpecks(s, g, enc, scene, depth, p, cells, gp, 0, 0, &full);
		rrSpecks(s, g, enc, scene, depth, p, cells, gp, 1, 0, &open);
		check(full.specks[0] <= speckAllowance[0][0] && full.starts[0] <= speckAllowance[0][1] &&
		      full.specks[1] <= speckAllowance[1][0] && full.starts[1] <= speckAllowance[1][1],
		      "a held view of a rough metal under a small bright lamp adds no more specks than the meter allows");
		check((open.specks[0] > speckAllowance[0][0] && open.specks[0] > full.specks[0]) ||
		      (open.specks[1] > speckAllowance[1][0] && open.specks[1] > full.specks[1]),
		      "without the pre-blur and clamp the same view shows specks, so the meter sees them");
	}
	if (strchr(parts, 'm')) {
		double lag = rrMotion(s, g, enc, scene, depth, p, cells, gp, 0), surfaceLag = rrMotion(s, g, enc, scene, depth, p, cells, gp, 2);
		check(fabs(lag) <= 1, "a sliding camera smears the rough reflection by at most one frame of its motion");
		// The held view before the slide: the reflection settled within a quarter texel of the reference, at any grid
		// ratio (the suite runs this part at 40% and at an odd width at 50% as well).
		check(fabs(rrMotionSettled) <= .25, "a held rough reflection settles where the reference is (a quarter texel)");
		check(fabs(surfaceLag) > fabs(lag) + 1, "a history reprojected by the surface point smears it more, so the check sees a smear");
	}
	if (strchr(parts, 'c')) rrCensus(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'l')) rrLit(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 't')) rrTileTest(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'r')) rrMirror(s, g, enc, scene, depth, p, cells, gp);
	mc_gipixel_rough_reflections(s, 0);
}
