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
// GI_NOISE_SETTLE frames (default SPECK_SETTLE) run before the measurement, so a held view can reach its longest history
// first. GI_NOISE_RECT=x0,y0,x1,y1 judges only that rectangle of the trace grid (end exclusive; the composed frame takes
// the same rectangle scaled to the render size), for one surface such as a lamp-lit wall seen close up. The filtered
// image is also judged by each texel's history length at the last frame (NOISE history lines), and GI_NOISE_REF=<file>
// (written by the noiseref mode below) adds each texel's many-sample mean: the bias of the filtered mean against it,
// over the judged texels and per history bin, and the error of each frame against it (rms over the judged texels and
// frames of both runs' difference from the reference, over its mean level: noise and bias together).
// GI_NOISE_TRACE_ONLY=1 leaves the composed frame out (much faster at the game's grids).
// GI_NOISE_RAW=1 judges the raw traced image (before the filter) on the trace grid instead of the filtered one: one
// frame's sampling noise. The texels lit by lamps (a settled history whose daylight share is below GI_NOISE_LAMP,
// default 0.1, as steady's lamp texels) are judged again on their own (NOISE lamplit line).
//
// replay <shaders> <capture> noiseref <file>: the many-sample reference of a held view. The loop runs GI_REF_FRAMES
// frames (default 1024, whole jitter periods) after GI_NOISE_SETTLE, every test switch cleared and GI_TRY set, and
// writes each trace texel's mean raw luminance and per-frame variance (header: w, h, frames as uint32; then w*h floats of
// mean, w*h of variance). Run it with GI_FILTER=raw and GI_SPP=8 for a reference, or GI_SPP=1 to measure one path's
// variance; GI_NOISE_RECT prints that rectangle's mean and relative per-frame spread.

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
// One frame of both runs. lastLow: when not NULL, this frame's low-passed e. ga, gb: when not NULL, a texel is judged where
// these are positive instead of a and b (the raw image is often zero where the filtered one is lit).
static void noiseMeasure(NoiseImage *n, const float *a, const float *b, float sigma, float *lastLow, const float *ga, const float *gb) {
	const size_t texels = (size_t)n->w * n->h;
	float *e = malloc(texels * sizeof(float)), *low = malloc(texels * sizeof(float));
	uint8_t *mask = malloc(texels);
	for (size_t i = 0; i < texels; i++) {
		mask[i] = (ga ? ga[i] > 0 && gb[i] > 0 : a[i] > 0 && b[i] > 0) && (!n->keep || n->keep[i]);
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
// GI_NOISE_RECT on a w x h grid whose trace grid is tw x th: a mask of the rectangle, or NULL for all.
static uint8_t *noiseRect(uint32_t w, uint32_t h, uint32_t tw, uint32_t th) {
	const char *v = getenv("GI_NOISE_RECT");
	if (!v || !*v) return NULL;
	int x0, y0, x1, y1;
	check(sscanf(v, "%d,%d,%d,%d", &x0, &y0, &x1, &y1) == 4 && x0 < x1 && y0 < y1, "GI_NOISE_RECT=x0,y0,x1,y1");
	uint8_t *m = calloc((size_t)w * h, 1);
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++) {
			double tx = (x + .5) * tw / w, ty = (y + .5) * th / h;
			m[(size_t)y * w + x] = tx >= x0 && tx < x1 && ty >= y0 && ty < y1;
		}
	return m;
}
typedef struct {
	uint32_t w, h, frames;
	float *mean, *variance;
} NoiseReference;
static bool noiseReferenceLoad(NoiseReference *ref, uint32_t w, uint32_t h) {
	memset(ref, 0, sizeof *ref);
	const char *path = getenv("GI_NOISE_REF");
	if (!path || !*path) return false;
	NSData *d = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
	check(d.length >= 12, "GI_NOISE_REF: a file written by the noiseref mode");
	memcpy(ref, d.bytes, 12);
	check(ref->w == w && ref->h == h && d.length == 12 + (size_t)w * h * 8, "GI_NOISE_REF: same trace grid");
	ref->mean = malloc((size_t)w * h * 4), ref->variance = malloc((size_t)w * h * 4);
	memcpy(ref->mean, (const uint8_t *)d.bytes + 12, (size_t)w * h * 4);
	memcpy(ref->variance, (const uint8_t *)d.bytes + 12 + (size_t)w * h * 4, (size_t)w * h * 4);
	return true;
}
// The filtered image's noise and bias by history length (the last frame's), over the judged texels.
static void noiseHistory(const char *name, const NoiseImage *n, int frames, const float *length, const NoiseReference *ref) {
	static const float edges[] = {0, 8, 32, 80, 160, 300, 1e9};
	const double level = noiseLevel(n, frames);
	for (int b = 0; b < 6; b++) {
		double e2 = 0, mean = 0, refMean = 0, count = 0;
		for (size_t i = 0; i < (size_t)n->w * n->h; i++) {
			double m = n->sum[i] / (2. * frames);
			if (m <= 0 || (n->keep && !n->keep[i]) || length[i] < edges[b] || length[i] >= edges[b + 1]) continue;
			e2 += n->err2[i] / frames, mean += m, count++;
			if (ref) refMean += ref->mean[i];
		}
		if (count < 1) continue;
		printf("NOISE history %s %3.0f-%-4.0f texels %7.0f share %.3f temporal %.4f level %.5g", name, edges[b], fmin(edges[b + 1], 9999), count,
		       count / fmax(n->count / frames, 1), sqrt(e2 / count) / fmax(mean / count, .05 * level), mean / count);
		if (ref) printf(" bias %+.4f", mean / fmax(refMean, 1e-12) - 1);
		printf("\n");
	}
}
static int modeNoiseReference(Replay *r, NSString *dir, const char *path) {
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
	const int frames = ((int)envNumber("GI_REF_FRAMES", 1024) + P - 1) / P * P;
	const int settle = (int)envNumber("GI_NOISE_SETTLE", SPECK_SETTLE);
	const uint32_t mask = (uint32_t)envNumber("GI_TRY", 0) & 255u;
	const long long first = getenv("GI_SEED") ? atoll(getenv("GI_SEED")) : 5000000;
	Side d;
	sideOpen(r, &d, NULL, nil);
	RunSpec spec = {255u << 24, mask << 24, first, false, cy.loop, &cy.across, true};
	RunCheck rc = {0};
	double *sum = NULL, *sum2 = NULL;
	uint32_t w = 0, h = 0;
	for (int f = 0; f < settle + frames; f++) @autoreleasepool {
		FrameResult result = sideFrame(r, &d, &c, f, &spec, &rc);
		if (!sum) {
			w = (uint32_t)result.w, h = (uint32_t)result.h;
			sum = calloc((size_t)w * h, sizeof(double)), sum2 = calloc((size_t)w * h, sizeof(double));
		}
		if (f >= settle) {
			float *L = noiseTight(result.raw.bytes, 8, w, w, h, NULL);
			for (size_t i = 0; i < (size_t)w * h; i++) sum[i] += L[i], sum2[i] += (double)L[i] * L[i];
			free(L);
		}
		frameRelease(&result);
	}
	NSMutableData *out = [NSMutableData dataWithLength:12 + (size_t)w * h * 8];
	uint32_t header[3] = {w, h, (uint32_t)frames};
	memcpy(out.mutableBytes, header, 12);
	float *mean = (float *)((uint8_t *)out.mutableBytes + 12), *variance = mean + (size_t)w * h;
	uint8_t *rect = noiseRect(w, h, w, h);
	double rm = 0, rv = 0, rn = 0;
	for (size_t i = 0; i < (size_t)w * h; i++) {
		mean[i] = (float)(sum[i] / frames);
		variance[i] = (float)fmax(sum2[i] / frames - (double)mean[i] * mean[i], 0);
		if (mean[i] > 0 && (!rect || rect[i])) rm += mean[i], rv += variance[i], rn++;
	}
	check([out writeToFile:[NSString stringWithUTF8String:path] atomically:YES], "reference file written");
	printf("REFERENCE %s grid=%ux%u frames=%d spp=%s try=%u rect=%s: mean %.5g relative spread %.4f texels %.0f\n", name, w, h, frames,
	       getenv("GI_SPP") ? getenv("GI_SPP") : "game", mask, getenv("GI_NOISE_RECT") ? getenv("GI_NOISE_RECT") : "all", rm / fmax(rn, 1),
	       sqrt(rv / fmax(rn, 1)) / fmax(rm / fmax(rn, 1), 1e-12), rn);
	free(rect), free(sum), free(sum2);
	sideClose(&d);
	captureClose(&c);
	return 0;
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
	const int settle = (int)envNumber("GI_NOISE_SETTLE", SPECK_SETTLE);
	const int length = settle + frames;
	RunSpec spec[2];
	for (int k = 0; k < 2; k++)
		spec[k] = (RunSpec){255u << 24, mask << 24, first + (long long)k * (length + 1000), false, cy.loop, &cy.across, true};
	RunCheck rc[2];
	memset(rc, 0, sizeof rc);
	float *lastLow[2] = {NULL, NULL}, *lastRGB[2] = {NULL, NULL};
	const bool raw = envNumber("GI_NOISE_RAW", 0) > 0, traceOnly = envNumber("GI_NOISE_TRACE_ONLY", 0) > 0;
	NoiseReference ref = {0};
	bool hasRef = false;
	double *refErr2 = NULL; // per trace texel: both runs' squared difference from the reference, summed over frames
	for (int f = 0; f < length; f++) @autoreleasepool {
		FrameResult result[2];
		for (int k = 0; k < 2; k++) {
			result[k] = sideFrame(r, &d[k], &c, f, &spec[k], &rc[k]);
			check(result[k].method > 1, "noise judges the filtered image: GI_FILTER=compute or game");
		}
		if (!open) {
			noiseOpen(&img[0], (uint32_t)result[0].w, (uint32_t)result[0].h,
			          noiseRect((uint32_t)result[0].w, (uint32_t)result[0].h, (uint32_t)result[0].w, (uint32_t)result[0].h));
			check(cw <= (uint32_t)result[0].colorW && ch <= (uint32_t)result[0].colorH, "scene colour region inside the composed frame");
			uint8_t *rect = noiseRect(cw, ch, (uint32_t)result[0].w, (uint32_t)result[0].h);
			if (rect)
				for (size_t i = 0; i < (size_t)cw * ch; i++) keep[i] &= rect[i];
			free(rect);
			noiseOpen(&img[1], cw, ch, keep);
			hasRef = noiseReferenceLoad(&ref, img[0].w, img[0].h);
			if (hasRef) refErr2 = calloc((size_t)img[0].w * img[0].h, sizeof(double));
			open = true;
		}
		if (f >= settle) {
			const int phase = (f - settle) % P;
			const bool keepFrame = png && phase == 0 && f + P >= length;
			for (int k = 0; k < (traceOnly ? 1 : 2); k++) {
				float *rgb[2] = {NULL, NULL}, *L[2];
				for (int side = 0; side < 2; side++) {
					const FrameResult *q = &result[side];
					L[side] = k ? noiseTight(q->color.bytes, q->colorBytes, (uint32_t)q->colorW, cw, ch, phase ? NULL : &rgb[side])
					            : noiseTight((raw ? q->raw : q->output).bytes, 8, (uint32_t)q->w, img[0].w, img[0].h, phase ? NULL : &rgb[side]);
				}
				if (!k && refErr2)
					for (size_t i = 0; i < (size_t)img[0].w * img[0].h; i++)
						for (int side = 0; side < 2; side++) {
							double e = L[side][i] - ref.mean[i];
							refErr2[i] += e * e;
						}
				const size_t texels = (size_t)img[k].w * img[k].h;
				if (!phase) {
					for (size_t i = 0; i < texels * 4; i++) img[k].rgb[i] += rgb[0][i] + rgb[1][i];
					img[k].rgbFrames += 2;
				}
				if (keepFrame && !lastLow[k]) lastLow[k] = malloc(texels * sizeof(float));
				float *gate[2] = {NULL, NULL};
				if (!k && raw)
					for (int side = 0; side < 2; side++)
						gate[side] = noiseTight(result[side].output.bytes, 8, (uint32_t)result[side].w, img[0].w, img[0].h, NULL);
				noiseMeasure(&img[k], L[0], L[1], sigma, keepFrame ? lastLow[k] : NULL, gate[0], gate[1]);
				free(gate[0]), free(gate[1]);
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
	float *history = malloc((size_t)img[0].w * img[0].h * sizeof(float));
	historyShares(r, d[0].s, img[0].w, img[0].h, history);
	noiseHistory(name, &img[0], frames, history, hasRef ? &ref : NULL);
	// The lamp-lit texels alone, and every judged texel's error against the reference.
	float *shares = historyShares(r, d[0].s, img[0].w, img[0].h, NULL);
	const double lampShare = envNumber("GI_NOISE_LAMP", .1);
	for (int part = 0; part < 2; part++) {
		double e2 = 0, level = 0, refLevel = 0, err = 0, count = 0;
		for (size_t i = 0; i < (size_t)img[0].w * img[0].h; i++) {
			const double m = img[0].sum[i] / (2. * frames);
			if (m <= 0 || img[0].err2[i] <= 0 || (img[0].keep && !img[0].keep[i])) continue;
			if (part && !(shares[i] >= 0 && shares[i] < lampShare)) continue;
			e2 += img[0].err2[i] / frames, level += m, count++;
			if (refErr2) err += refErr2[i] / (2. * frames), refLevel += ref.mean[i];
		}
		if (count < 1) continue;
		printf("NOISE %s %s %s texels %.0f share %.3f temporal %.4f level %.5g", name, part ? "lamplit" : "alltexels", raw ? "raw" : "filtered",
		       count, count / fmax(img[0].count / frames, 1), sqrt(e2 / count) / (level / count), level / count);
		if (refErr2) printf(" error %.4f (against the reference's level %.5g)", sqrt(err / count) / fmax(refLevel / count, 1e-12), refLevel / count);
		printf("\n");
	}
	free(shares);
	free(refErr2);
	if (hasRef) {
		double m = 0, rm = 0, d2 = 0, r2 = 0, n = 0;
		for (size_t i = 0; i < (size_t)img[0].w * img[0].h; i++) {
			if (img[0].sum[i] <= 0 || (img[0].keep && !img[0].keep[i])) continue;
			const double mi = img[0].sum[i] / (2. * frames);
			m += mi, rm += ref.mean[i], n++;
			d2 += (mi - ref.mean[i]) * (mi - ref.mean[i]), r2 += ref.variance[i] / ref.frames;
		}
		// detail: the rms over texels of the filtered mean's difference from the reference, which a filter that blurs light
		// detail raises; the reference's own sampling noise (ref_noise) is part of it.
		printf("NOISE %s bias filtered mean %.5g reference %.5g (%d frames): %+.4f detail %.4f ref_noise %.4f\n", name, m, rm, ref.frames,
		       m / fmax(rm, 1e-12) - 1, sqrt(d2 / fmax(n, 1)) / fmax(rm / fmax(n, 1), 1e-12), sqrt(r2 / fmax(n, 1)) / fmax(rm / fmax(n, 1), 1e-12));
		free(ref.mean), free(ref.variance);
	}
	free(history);
	const char *what[2] = {raw ? "raw" : "filtered", "composed"};
	for (int k = 0; k < (traceOnly ? 1 : 2); k++) {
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
