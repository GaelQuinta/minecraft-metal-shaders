// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// replay <shaders> <capture> noise: how noisy a held view looks, on the filtered image (trace grid) and on the composed
// frame (render size, before the game's TAA). Two runs of the held loop on independent sequences (GI_NOISE_FRAMES after
// SPECK_SETTLE, default 512) see the same sky, scene and jitter frame by frame, so half their difference, e = (a - b) /
// sqrt 2, is one run's sampling noise, with no bias and no reference noise in it:
//   temporal  rms of e over the mean level: the grain and flicker a held eye sees;
//   texel p50/p90  the per-texel rms of e over the texel's own mean level (floored at 5% of the image mean);
//   blotch    e low-passed by a Gaussian of GI_NOISE_SIGMA texels (default 2): soft patches a few texels across that the
//             spatial filter leaves; grain is the rest.
// Composed texels whose captured scene colour differs one jitter period apart (animated textures such as a lantern's
// flame, swaying plants, entities, the view through a window) are left out: that is not path-tracing noise.
// Both runs clear every test switch and set GI_TRY; GI_SKY, GI_SCENE, GI_STEADY, GI_SPP and GI_GRID apply as in every
// replay. GI_NOISE_PNG=<prefix> writes run a's last phase-0 frame, the mean of both runs' phase-0 frames, that frame's
// blotch map (red brighter, blue darker, full colour at +-GI_NOISE_RANGE of the texel's mean, default 0.25) and the
// per-texel temporal error (white at 50%).

// Luminance (and colour) of the top-left w x h of an RGBA image with rows of stride texels, half or float.
static float *noiseTight(const void *pixels, int bytes, uint32_t stride, uint32_t w, uint32_t h, float **rgb) {
	float *L = malloc((size_t)w * h * sizeof(float));
	if (rgb) *rgb = malloc((size_t)w * h * 4 * sizeof(float));
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++) {
			size_t s = ((size_t)y * stride + x) * 4, i = (size_t)y * w + x;
			float c[4];
			for (int k = 0; k < 4; k++) c[k] = bytes == 8 ? (float)((const _Float16 *)pixels)[s + k] : ((const float *)pixels)[s + k];
			for (int k = 0; k < 4; k++) c[k] = isfinite(c[k]) ? c[k] : 0;
			L[i] = .2126f * c[0] + .7152f * c[1] + .0722f * c[2];
			if (rgb) memcpy(*rgb + 4 * i, c, sizeof c);
		}
	return L;
}
// Separable Gaussian of a masked image, normalised by the blurred mask: errors do not leak across left-out texels.
static void noiseBlur(const float *in, const uint8_t *mask, float *out, uint32_t w, uint32_t h, float sigma) {
	int radius = MIN((int)ceilf(3 * sigma), 31);
	float kernel[64];
	for (int k = -radius; k <= radius; k++) kernel[k + radius] = expf(-.5f * k * k / (sigma * sigma));
	float *tv = malloc((size_t)w * h * sizeof(float)), *tm = malloc((size_t)w * h * sizeof(float));
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++) {
			float a = 0, m = 0;
			for (int k = -radius; k <= radius; k++) {
				int xx = (int)x + k;
				if (xx < 0 || xx >= (int)w || !mask[(size_t)y * w + xx]) continue;
				a += kernel[k + radius] * in[(size_t)y * w + xx];
				m += kernel[k + radius];
			}
			tv[(size_t)y * w + x] = a, tm[(size_t)y * w + x] = m;
		}
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++) {
			float a = 0, m = 0;
			for (int k = -radius; k <= radius; k++) {
				int yy = (int)y + k;
				if (yy < 0 || yy >= (int)h) continue;
				a += kernel[k + radius] * tv[(size_t)yy * w + x];
				m += kernel[k + radius] * tm[(size_t)yy * w + x];
			}
			out[(size_t)y * w + x] = m > 1e-6f && mask[(size_t)y * w + x] ? a / m : 0;
		}
	free(tv), free(tm);
}
// A colour c in [0,1] that dumpImage at exposure 1 (Reinhard, sRGB) writes unchanged.
static float noiseEncode(float c) {
	c = fminf(fmaxf(c, 0), .996f);
	float lin = c <= .04045f ? c / 12.92f : powf((c + .055f) / 1.055f, 2.4f);
	return lin / (1 - lin);
}
// Texels of the composed region whose captured scene colour is the same one jitter period apart through the loop.
static uint8_t *noiseStaticInput(Capture *c, Replay *r, const Cycle *cy, uint32_t *w, uint32_t *h) {
	uint8_t *keep = NULL;
	float *a = NULL;
	for (int f = 0; f + cy->period < cy->loop; f++) {
		for (int k = 0; k < 2; k++) {
			NSData *colour = captureRecord(captureFrame(c, &r->ctx, f + k * cy->period), GI_TAG('C', 'O', 'L', 'R'));
			check(colour != nil, "noise needs the scene colour (mcopt.gi.capture.sceneColour)");
			GiCaptureTexture t;
			memcpy(&t, colour.bytes, sizeof t);
			check(t.bytesPerTexel == 8 || t.bytesPerTexel == 16, "scene colour in half or float RGBA");
			if (!keep) {
				*w = t.width, *h = t.height;
				keep = malloc((size_t)t.width * t.height);
				memset(keep, 1, (size_t)t.width * t.height);
			}
			float *L = noiseTight((const uint8_t *)colour.bytes + sizeof t, (int)t.bytesPerTexel, t.width, *w, *h, NULL);
			if (!k) {
				free(a);
				a = L;
				continue;
			}
			for (size_t i = 0; i < (size_t)*w * *h; i++)
				if (fabsf(L[i] - a[i]) > .02f * fmaxf(fmaxf(L[i], a[i]), 1e-4f)) keep[i] = 0;
			free(L);
		}
	}
	free(a);
	return keep;
}
typedef struct {
	uint32_t w, h;
	double *sum, *err2; // per texel: luminance of both runs, e squared
	float *rgb;         // phase-0 colour of both runs, summed
	uint8_t *keep;      // texels judged (NULL: all)
	int rgbFrames;
	double e2, low2, count;
} NoiseImage;
static void noiseOpen(NoiseImage *n, uint32_t w, uint32_t h, uint8_t *keep) {
	memset(n, 0, sizeof *n);
	n->w = w, n->h = h, n->keep = keep;
	n->sum = calloc((size_t)w * h, sizeof(double));
	n->err2 = calloc((size_t)w * h, sizeof(double));
	n->rgb = calloc((size_t)w * h * 4, sizeof(float));
}
static void noiseClose(NoiseImage *n) {
	free(n->sum), free(n->err2), free(n->rgb), free(n->keep);
}
// One frame of both runs. lastLow: when not NULL, this frame's low-passed e.
static void noiseMeasure(NoiseImage *n, const float *a, const float *b, float sigma, float *lastLow) {
	const size_t texels = (size_t)n->w * n->h;
	float *e = malloc(texels * sizeof(float)), *low = malloc(texels * sizeof(float));
	uint8_t *mask = malloc(texels);
	for (size_t i = 0; i < texels; i++) {
		mask[i] = a[i] > 0 && b[i] > 0 && (!n->keep || n->keep[i]);
		e[i] = mask[i] ? (a[i] - b[i]) * (float)M_SQRT1_2 : 0;
		n->sum[i] += a[i] + b[i];
	}
	noiseBlur(e, mask, low, n->w, n->h, sigma);
	for (size_t i = 0; i < texels; i++) {
		if (!mask[i]) continue;
		n->err2[i] += (double)e[i] * e[i];
		n->e2 += (double)e[i] * e[i];
		n->low2 += (double)low[i] * low[i];
		n->count++;
	}
	if (lastLow) memcpy(lastLow, low, texels * sizeof(float));
	free(e), free(low), free(mask);
}
typedef struct {
	double temporal, blotch, grain, p50, p90, level, judged;
} NoiseResult;
static int noiseCompare(const void *a, const void *b) {
	float x = *(const float *)a, y = *(const float *)b;
	return x < y ? -1 : x > y;
}
static double noiseLevel(const NoiseImage *n, int frames) {
	double level = 0, valid = 0;
	for (size_t i = 0; i < (size_t)n->w * n->h; i++) {
		double m = n->sum[i] / (2. * frames);
		if (m > 0 && (!n->keep || n->keep[i])) level += m, valid++;
	}
	return level / fmax(valid, 1);
}
static NoiseResult noiseSummary(const NoiseImage *n, int frames) {
	const size_t texels = (size_t)n->w * n->h;
	const double level = noiseLevel(n, frames);
	float *rel = malloc(texels * sizeof(float));
	size_t r = 0;
	for (size_t i = 0; i < texels; i++) {
		double m = n->sum[i] / (2. * frames);
		if (m <= 0 || n->err2[i] <= 0) continue;
		rel[r++] = (float)(sqrt(n->err2[i] / frames) / fmax(m, .05 * level));
	}
	qsort(rel, r, sizeof(float), noiseCompare);
	NoiseResult out = {sqrt(n->e2 / fmax(n->count, 1)) / level, sqrt(n->low2 / fmax(n->count, 1)) / level,
	                   sqrt(fmax(n->e2 - n->low2, 0) / fmax(n->count, 1)) / level, r ? rel[r / 2] : 0, r ? rel[r * 9 / 10] : 0, level,
	                   n->count / frames / texels};
	free(rel);
	return out;
}
static void noisePNGs(const char *prefix, const char *what, const NoiseImage *n, const float *frameRGB, const float *low, double range,
                      int frames) {
	const size_t texels = (size_t)n->w * n->h;
	float *ref = malloc(texels * 4 * sizeof(float)), *map = malloc(texels * 4 * sizeof(float));
	for (size_t i = 0; i < texels * 4; i++) ref[i] = n->rgb[i] / (float)MAX(n->rgbFrames, 1);
	const double level = noiseLevel(n, frames);
	char value[64], path[1024];
	snprintf(value, sizeof value, "%g", .18 / fmax(level, 1e-9));
	setenv("GI_DUMP_EXPOSURE", value, 1);
	snprintf(path, sizeof path, "%s-%s-frame.png", prefix, what);
	dumpImage([NSString stringWithUTF8String:path], frameRGB, (int)n->w, (int)n->h, 16);
	snprintf(path, sizeof path, "%s-%s-mean.png", prefix, what);
	dumpImage([NSString stringWithUTF8String:path], ref, (int)n->w, (int)n->h, 16);
	setenv("GI_DUMP_EXPOSURE", "1", 1);
	for (size_t i = 0; i < texels; i++) {
		double m = n->sum[i] / (2. * frames);
		bool judged = m > 0 && (!n->keep || n->keep[i]);
		double rel = judged ? low[i] / fmax(m, .05 * level) / range : 0;
		float a = (float)fmin(fabs(rel), 1), grey = judged ? .5f * (1 - a) : .15f;
		map[4 * i] = noiseEncode(rel > 0 ? grey + a : grey);
		map[4 * i + 1] = noiseEncode(judged ? grey : 0);
		map[4 * i + 2] = noiseEncode(rel < 0 ? grey + a : grey);
		map[4 * i + 3] = 1;
	}
	snprintf(path, sizeof path, "%s-%s-blotch.png", prefix, what);
	dumpImage([NSString stringWithUTF8String:path], map, (int)n->w, (int)n->h, 16);
	for (size_t i = 0; i < texels; i++) {
		double m = n->sum[i] / (2. * frames);
		bool judged = m > 0 && (!n->keep || n->keep[i]);
		float v = judged ? (float)fmin(sqrt(n->err2[i] / frames) / fmax(m, .05 * level) / .5, 1) : 0;
		map[4 * i] = noiseEncode(judged ? v : .3f), map[4 * i + 1] = noiseEncode(judged ? v : 0), map[4 * i + 2] = noiseEncode(judged ? v : 0);
	}
	snprintf(path, sizeof path, "%s-%s-temporal.png", prefix, what);
	dumpImage([NSString stringWithUTF8String:path], map, (int)n->w, (int)n->h, 16);
	free(ref), free(map);
	printf("NOISE images %s-%s-{frame,mean,blotch,temporal}.png\n", prefix, what);
}
static int modeNoise(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	const char *name = dir.lastPathComponent.UTF8String;
	Cycle cy = captureCycle(&c);
	cyclePrint(name, &cy);
	if (!cy.held) {
		captureClose(&c);
		return 2;
	}
	const int P = cy.period;
	const int frames = ((int)envNumber("GI_NOISE_FRAMES", 512) + P - 1) / P * P;
	const float sigma = (float)envNumber("GI_NOISE_SIGMA", 2);
	const uint32_t mask = (uint32_t)envNumber("GI_TRY", 0) & 255u;
	const long long first = getenv("GI_SEED") ? atoll(getenv("GI_SEED")) : 3000000;
	const char *png = getenv("GI_NOISE_PNG");
	uint32_t cw = 0, ch = 0;
	uint8_t *keep = noiseStaticInput(&c, r, &cy, &cw, &ch);
	Side d[2];
	sideOpen(r, &d[0], NULL, nil);
	sideOpen(r, &d[1], NULL, nil);
	NoiseImage img[2]; // filtered (trace grid), composed (render size)
	bool open = false;
	const int length = SPECK_SETTLE + frames;
	RunSpec spec[2];
	for (int k = 0; k < 2; k++)
		spec[k] = (RunSpec){255u << 24, mask << 24, first + (long long)k * (length + 1000), false, cy.loop, &cy.across, true};
	RunCheck rc[2];
	memset(rc, 0, sizeof rc);
	float *lastLow[2] = {NULL, NULL}, *lastRGB[2] = {NULL, NULL};
	for (int f = 0; f < length; f++) @autoreleasepool {
		FrameResult result[2];
		for (int k = 0; k < 2; k++) {
			result[k] = sideFrame(r, &d[k], &c, f, &spec[k], &rc[k]);
			check(result[k].method > 1, "noise judges the filtered image: GI_FILTER=compute or game");
		}
		if (!open) {
			noiseOpen(&img[0], (uint32_t)result[0].w, (uint32_t)result[0].h, NULL);
			check(cw <= (uint32_t)result[0].colorW && ch <= (uint32_t)result[0].colorH, "scene colour region inside the composed frame");
			noiseOpen(&img[1], cw, ch, keep);
			open = true;
		}
		if (f >= SPECK_SETTLE) {
			const int phase = (f - SPECK_SETTLE) % P;
			const bool keepFrame = png && phase == 0 && f + P >= length;
			for (int k = 0; k < 2; k++) {
				float *rgb[2] = {NULL, NULL}, *L[2];
				for (int side = 0; side < 2; side++) {
					const FrameResult *q = &result[side];
					L[side] = k ? noiseTight(q->color.bytes, q->colorBytes, (uint32_t)q->colorW, cw, ch, phase ? NULL : &rgb[side])
					            : noiseTight(q->output.bytes, 8, (uint32_t)q->w, img[0].w, img[0].h, phase ? NULL : &rgb[side]);
				}
				const size_t texels = (size_t)img[k].w * img[k].h;
				if (!phase) {
					for (size_t i = 0; i < texels * 4; i++) img[k].rgb[i] += rgb[0][i] + rgb[1][i];
					img[k].rgbFrames += 2;
				}
				if (keepFrame && !lastLow[k]) lastLow[k] = malloc(texels * sizeof(float));
				noiseMeasure(&img[k], L[0], L[1], sigma, keepFrame ? lastLow[k] : NULL);
				if (keepFrame) {
					free(lastRGB[k]);
					lastRGB[k] = rgb[0];
					rgb[0] = NULL;
				}
				free(rgb[0]), free(rgb[1]), free(L[0]), free(L[1]);
			}
		}
		frameRelease(&result[0]);
		frameRelease(&result[1]);
	}
	const char *what[2] = {"filtered", "composed"};
	for (int k = 0; k < 2; k++) {
		NoiseResult s = noiseSummary(&img[k], frames);
		printf("NOISE %s %-8s try=%u spp=%s sky=%s scene=%s steady=%s grid=%ux%u frames=%d sigma=%.1f: temporal %.4f blotch %.4f grain %.4f "
		       "texel p50 %.4f p90 %.4f level %.5g judged %.3f\n",
		       name, what[k], mask, getenv("GI_SPP") ? getenv("GI_SPP") : "game", getenv("GI_SKY") ? getenv("GI_SKY") : "captured",
		       getenv("GI_SCENE") ? getenv("GI_SCENE") : "held", getenv("GI_STEADY") ? getenv("GI_STEADY") : "texel", img[0].w, img[0].h, frames,
		       sigma, s.temporal, s.blotch, s.grain, s.p50, s.p90, s.level, s.judged);
		if (png && lastLow[k]) noisePNGs(png, what[k], &img[k], lastRGB[k], lastLow[k], envNumber("GI_NOISE_RANGE", .25), frames);
		free(lastLow[k]);
		free(lastRGB[k]);
	}
	fflush(stdout);
	noiseClose(&img[0]);
	noiseClose(&img[1]);
	sideClose(&d[0]);
	sideClose(&d[1]);
	captureClose(&c);
	return 0;
}
