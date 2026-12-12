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
//      must be displaced by more, so the check sees a smear;
//  (f) the census (mcopt.shade.ptgi.test.fixed.roughCensus, GI_FIXED_ROUGH_CENSUS): a run of frames at code 3 in which the
//      metal leaves the view (every guide cleared) for one frame, then five, then two, composes the same frames bit for bit
//      with the census off and on, and with it on the frames without metal run no filter (their census set is empty).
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
			for (int c = 0; c < 3; c++) {
				m[c] = tint[c];
				r[c] = environment[c] * tint[c];
				b[c] = environment[c] * tint[c];
			}
			memcpy(m + 3, &guide, 2);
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

// (d) Specks in a held view.
static void rrSpecks(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *gp, int debug, SpeckTotals *totals) {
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
	for (int f = 0; f < SPECK_SETTLE + SPECK_REFERENCE + measured; f++) {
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
	printf("ROUGH_SPECKS %s: specks a frame at 25%%/50%%/100%% %.3f/%.3f/%.3f, starts a second %.3f/%.3f/%.3f, largest excess %.2f\n",
	       debug ? "pre-blur and clamp off" : "full filter", totals->specks[0], totals->specks[1], totals->specks[2],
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
	// GI_ROUGH_PARTS picks parts by letter (default all): b bias, s specks, m motion, r mirror and off, c census.
	const char *parts = getenv("GI_ROUGH_PARTS") ? getenv("GI_ROUGH_PARTS") : "bsmrc";
	mc_gipixel_rough_reflections(s, 1);
	if (strchr(parts, 'b')) rrBias(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 's')) {
		SpeckTotals full, open;
		rrSpecks(s, g, enc, scene, depth, p, cells, gp, 0, &full);
		rrSpecks(s, g, enc, scene, depth, p, cells, gp, 1, &open);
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
		check(fabs(surfaceLag) > fabs(lag) + 1, "a history reprojected by the surface point smears it more, so the check sees a smear");
	}
	if (strchr(parts, 'c')) rrCensus(s, g, enc, scene, depth, p, cells, gp);
	if (strchr(parts, 'r')) rrMirror(s, g, enc, scene, depth, p, cells, gp);
	mc_gipixel_rough_reflections(s, 0);
}
