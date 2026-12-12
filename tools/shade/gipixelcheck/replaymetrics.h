// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Statistics of a replay, and of a pair of replays that differ only in GI_TRY switches (flash.h):
//   raw mean     per frame, the mean raw luminance over texels traced on both sides; the paired difference of the
//                two sides with its standard error over frames, for the whole image and the worst of 8x8 tiles
//   stability    of the filtered image, per texel and relative to the local brightness (a 7x7 box of side A's
//                temporal mean): spread over frames, largest single-frame jump, and the share of jumps above GI_JUMP
//   outliers     raw samples brighter than GI_OUTLIER_K times the local raw brightness: count and share of energy
//   identical    frames whose raw image is bit-identical between the sides (same seeds)
//   means        GI_MEANS=1, one side: the filtered image's mean against the raw image's over the same frames and texels
//                (every texel traced in the frame), with the view's travel, for the run and per window of frames
// The first GI_WARMUP frames after the reset are left out of everything but the identical count.
typedef struct {
	NSString *name, *dumpDir;
	NSIndexSet *dumpFrames;
	int frames, sides, w, h, warmup, resized;
	uint32_t mask;
	const char *scene; // "shared" or "rebuilt" (replay.m compareMask)
	_Float16 *rawLuma[2], *outLuma[2];
	uint8_t *valid[2];
	float *travel; // per frame, side 0 (FrameResult.travel)
	int identicalFrames, comparedFrames;
	long long differing;
	double maxDiff;
} Metrics;

static void metricsOpen(Metrics *m, NSString *name, int frames, int sides) {
	memset(m, 0, sizeof(*m));
	m->name = [name retain];
	m->frames = frames;
	m->sides = sides;
	m->warmup = MIN((int)envNumber("GI_WARMUP", 16), frames / 2);
	m->travel = calloc(MAX(frames, 1), sizeof(float));
	if (getenv("GI_DUMP")) {
		m->dumpDir = [[NSString stringWithUTF8String:getenv("GI_DUMP")] retain];
		[NSFileManager.defaultManager createDirectoryAtPath:m->dumpDir withIntermediateDirectories:YES attributes:nil error:NULL];
		NSMutableIndexSet *set = [NSMutableIndexSet indexSet];
		const char *list = getenv("GI_DUMP_FRAMES");
		if (list) for (NSString *s in [[NSString stringWithUTF8String:list] componentsSeparatedByString:@","]) [set addIndex:s.intValue];
		else [set addIndex:frames - 1];
		m->dumpFrames = [set copy];
	}
}
static void metricsClose(Metrics *m) {
	for (int k = 0; k < 2; k++) {
		free(m->rawLuma[k]);
		free(m->outLuma[k]);
		free(m->valid[k]);
	}
	free(m->travel);
	[m->name release];
	[m->dumpDir release];
	[m->dumpFrames release];
	memset(m, 0, sizeof(*m));
}
static double luma(const _Float16 *v) {
	return .2126 * v[0] + .7152 * v[1] + .0722 * v[2];
}

// Exposure maps the mean luminance to 0.18, then Reinhard and the sRGB curve.
static void dumpImage(NSString *path, const void *pixels, int w, int h, int bytes) {
	if (bytes != 8 && bytes != 16) return;
	double sum = 0;
	long n = 0;
	for (long i = 0; i < (long)w * h; i++) {
		double l = bytes == 8 ? luma((const _Float16 *)pixels + 4 * i)
		                      : .2126 * ((const float *)pixels)[4 * i] + .7152 * ((const float *)pixels)[4 * i + 1] + .0722 * ((const float *)pixels)[4 * i + 2];
		if (isfinite(l) && l > 0) { sum += l; n++; }
	}
	double exposure = envNumber("GI_DUMP_EXPOSURE", n && sum > 0 ? .18 / (sum / n) : 1);
	uint8_t *out = malloc((size_t)w * h * 4);
	for (long i = 0; i < (long)w * h; i++)
		for (int c = 0; c < 4; c++) {
			double v = bytes == 8 ? ((const _Float16 *)pixels)[4 * i + c] : ((const float *)pixels)[4 * i + c];
			if (c == 3) { out[4 * i + 3] = 255; continue; }
			v = isfinite(v) ? fmax(v * exposure, 0) : 0;
			v /= 1 + v;
			v = v <= .0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - .055;
			// mcopt keeps framebuffer rows in GL order: flip so the image is upright.
			out[4 * ((long)(h - 1 - i / w) * w + i % w) + c] = (uint8_t)lround(fmin(v, 1) * 255);
		}
	CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef context = CGBitmapContextCreate(out, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
	CGImageRef image = CGBitmapContextCreateImage(context);
	CGImageDestinationRef dest = CGImageDestinationCreateWithURL((CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
	if (dest) {
		CGImageDestinationAddImage(dest, image, NULL);
		CGImageDestinationFinalize(dest);
		CFRelease(dest);
	}
	CGImageRelease(image);
	CGContextRelease(context);
	CGColorSpaceRelease(space);
	free(out);
}

static void metricsFrame(Metrics *m, int f, const FrameResult *r, int sides) {
	if (!m->rawLuma[0]) {
		m->w = r[0].w;
		m->h = r[0].h;
		size_t n = (size_t)m->frames * m->w * m->h;
		for (int k = 0; k < sides; k++) {
			m->rawLuma[k] = calloc(n, sizeof(_Float16));
			m->outLuma[k] = calloc(n, sizeof(_Float16));
			m->valid[k] = calloc(n, 1);
			check(m->rawLuma[k] && m->outLuma[k] && m->valid[k], "metric storage");
		}
	}
	size_t texels = (size_t)m->w * m->h;
	m->travel[f] = r[0].travel;
	for (int k = 0; k < sides; k++) {
		if (r[k].w != m->w || r[k].h != m->h) { m->resized++; continue; }
		const _Float16 *raw = r[k].raw.bytes, *out = r[k].output.bytes;
		for (size_t i = 0; i < texels; i++) {
			m->rawLuma[k][f * texels + i] = (_Float16)luma(raw + 4 * i);
			m->outLuma[k][f * texels + i] = (_Float16)luma(out + 4 * i);
			m->valid[k][f * texels + i] = raw[4 * i + 3] > 0 && isfinite(luma(raw + 4 * i));
		}
		if (m->dumpDir && [m->dumpFrames containsIndex:f]) {
			NSString *base = [m->dumpDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%s-%04d", m->name, sides == 1 ? "run" : k ? "on" : "off", f]];
			dumpImage([base stringByAppendingString:@"-raw.png"], raw, r[k].w, r[k].h, 8);
			dumpImage([base stringByAppendingString:@"-filtered.png"], out, r[k].w, r[k].h, 8);
			dumpImage([base stringByAppendingString:@"-composed.png"], r[k].color.bytes, r[k].colorW, r[k].colorH, r[k].colorBytes);
		}
	}
	if (sides == 2) {
		m->comparedFrames++;
		if ([r[0].raw isEqualToData:r[1].raw]) m->identicalFrames++;
		else if (r[0].raw.length == r[1].raw.length) {
			const _Float16 *a = r[0].raw.bytes, *b = r[1].raw.bytes;
			for (size_t i = 0; i < r[0].raw.length / 2; i++) {
				if ((i & 3) == 3) continue;
				double d = fabs((double)a[i] - (double)b[i]);
				if (d > 0 || isnan(d)) m->differing++;
				if (isfinite(d)) m->maxDiff = fmax(m->maxDiff, d);
			}
		}
	}
}

// Local brightness: a 7x7 box of the temporal mean, never below a thousandth of the image mean.
static double *localReference(Metrics *m, _Float16 *series, const uint8_t *mask) {
	size_t texels = (size_t)m->w * m->h;
	double *mean = calloc(texels, sizeof(double)), *box = calloc(texels, sizeof(double)), total = 0;
	int counted = m->frames - m->warmup;
	for (size_t i = 0; i < texels; i++) {
		for (int f = m->warmup; f < m->frames; f++) mean[i] += series[f * texels + i];
		mean[i] /= counted;
		total += mean[i];
	}
	double floor = fmax(1e-3 * total / texels, 1e-6);
	for (int y = 0; y < m->h; y++)
		for (int x = 0; x < m->w; x++) {
			double s = 0;
			int n = 0;
			for (int dy = -3; dy <= 3; dy++)
				for (int dx = -3; dx <= 3; dx++) {
					int u = x + dx, v = y + dy;
					if (u < 0 || v < 0 || u >= m->w || v >= m->h || !mask[u + v * m->w]) continue;
					s += mean[u + v * m->w];
					n++;
				}
			box[x + y * m->w] = fmax(n ? s / n : 0, floor);
		}
	free(mean);
	return box;
}
typedef struct {
	double spread, maxJump, jumpRate, outliersPerMillion, outlierEnergy;
} SideStats;
static SideStats sideStats(Metrics *m, int k, const uint8_t *mask, const double *ref, const double *rawRef) {
	SideStats s = {0};
	size_t texels = (size_t)m->w * m->h;
	double jumps = 0, big = 0, counted = 0, samples = 0, outliers = 0, excess = 0, energy = 0;
	double threshold = envNumber("GI_JUMP", .25), k10 = envNumber("GI_OUTLIER_K", 10);
	int frames = m->frames - m->warmup;
	for (size_t i = 0; i < texels; i++) {
		if (!mask[i]) continue;
		double sum = 0, square = 0;
		for (int f = m->warmup; f < m->frames; f++) {
			double v = m->outLuma[k][f * texels + i], raw = m->rawLuma[k][f * texels + i];
			sum += v;
			square += v * v;
			if (f > m->warmup) {
				double jump = fabs(v - m->outLuma[k][(f - 1) * texels + i]) / ref[i];
				s.maxJump = fmax(s.maxJump, jump);
				big += jump > threshold;
				jumps++;
			}
			samples++;
			energy += raw;
			if (raw > k10 * rawRef[i]) {
				outliers++;
				excess += raw - k10 * rawRef[i];
			}
		}
		s.spread += sqrt(fmax(square / frames - (sum / frames) * (sum / frames), 0)) / ref[i];
		counted++;
	}
	s.spread /= fmax(counted, 1);
	s.jumpRate = big / fmax(jumps, 1);
	s.outliersPerMillion = 1e6 * outliers / fmax(samples, 1);
	s.outlierEnergy = excess / fmax(energy, 1e-30);
	return s;
}
// Texels traced in every counted frame on every side.
static uint8_t *metricsMask(Metrics *m, int *count) {
	size_t texels = (size_t)m->w * m->h;
	uint8_t *mask = malloc(texels);
	*count = 0;
	for (size_t i = 0; i < texels; i++) {
		mask[i] = 1;
		for (int k = 0; k < m->sides && mask[i]; k++)
			for (int f = m->warmup; f < m->frames && mask[i]; f++) mask[i] = m->valid[k][f * texels + i];
		*count += mask[i];
	}
	return mask;
}
static void metricsSingle(Metrics *m) {
	if (!m->rawLuma[0] || m->resized) {
		printf("REPLAY_STATS capture=%s skipped: the trace grid changed during the run\n", m->name.UTF8String);
		return;
	}
	int count;
	uint8_t *mask = metricsMask(m, &count);
	double *ref = localReference(m, m->outLuma[0], mask), *rawRef = localReference(m, m->rawLuma[0], mask);
	SideStats s = sideStats(m, 0, mask, ref, rawRef);
	size_t texels = (size_t)m->w * m->h;
	double sum = 0, square = 0;
	for (int f = m->warmup; f < m->frames; f++) {
		double mean = 0;
		for (size_t i = 0; i < texels; i++) if (mask[i]) mean += m->rawLuma[0][f * texels + i];
		mean /= fmax(count, 1);
		sum += mean;
		square += mean * mean;
	}
	int n = m->frames - m->warmup;
	printf("REPLAY_STATS capture=%s trace=%dx%d frames=%d warmup=%d texels=%d raw_mean=%.6g frame_sd=%.3g spread=%.4f max_jump=%.3f "
	       "jump_rate=%.5f outliers_per_million=%.1f outlier_energy=%.5f\n", m->name.UTF8String, m->w, m->h, m->frames, m->warmup, count,
	       sum / n, sqrt(fmax(square / n - (sum / n) * (sum / n), 0)), s.spread, s.maxJump, s.jumpRate, s.outliersPerMillion, s.outlierEnergy);
	free(mask);
	free(ref);
	free(rawRef);
	if (!getenv("GI_MEANS")) return;
	// The filtered light against the raw light of the same frames and texels: the whole run first, then each window.
	const int window = MAX((int)envNumber("GI_MEANS_WINDOW", 16), 1);
	for (int from = m->warmup - window; from < m->frames; from += window) {
		const bool whole = from < m->warmup;
		int first = whole ? m->warmup : from, last = whole ? m->frames : MIN(from + window, m->frames);
		double rawSum = 0, outSum = 0, travel = 0;
		long long counted = 0;
		for (int f = first; f < last; f++) {
			travel += m->travel[f] / (last - first);
			for (size_t i = 0; i < texels; i++) {
				if (!m->valid[0][f * texels + i]) continue;
				rawSum += m->rawLuma[0][f * texels + i];
				outSum += m->outLuma[0][f * texels + i];
				counted++;
			}
		}
		printf("REPLAY_MEANS capture=%s %s frames=%d-%d travel=%.2f raw=%.6g filtered=%.6g filtered_against_raw=%+.4f texel_frames=%lld\n", m->name.UTF8String,
		       whole ? "run   " : "window", first, last - 1, travel, rawSum / fmax(counted, 1), outSum / fmax(counted, 1), outSum / fmax(rawSum, 1e-30) - 1, counted);
	}
}

static bool verdict(bool pass, bool ok, const char *what, const char *detail) {
	if (pass) printf("%s %s: %s\n", ok ? "PASS" : "FAIL", what, detail);
	return ok || !pass;
}
static bool metricsCompare(Metrics *m, bool pass, bool identical) {
	const char *name = m->name.UTF8String;
	printf("REPLAY_IDENTICAL capture=%s try=0x%x scene=%s frames=%d/%d differing_channels=%lld max_diff=%.4g\n", name, m->mask,
	       m->scene ? m->scene : "-", m->identicalFrames, m->comparedFrames, m->differing, m->maxDiff);
	char detail[256];
	snprintf(detail, sizeof detail, "%s try=0x%x: %d of %d frames identical for identical seeds", name, m->mask, m->identicalFrames, m->comparedFrames);
	bool ok = verdict(pass && identical, m->identicalFrames == m->comparedFrames, "identical frames", detail);
	if (pass && !identical && m->scene && !strcmp(m->scene, "rebuilt"))
		printf("INFO identical frames not required: %s (each side built its own acceleration structures), judged by the statistics below\n", detail);
	if (!m->rawLuma[0] || m->resized || m->frames - m->warmup < 4) {
		printf("REPLAY_AB capture=%s skipped: too few frames or the trace grid changed\n", name);
		return ok;
	}
	int count;
	uint8_t *mask = metricsMask(m, &count);
	size_t texels = (size_t)m->w * m->h;
	int n = m->frames - m->warmup;
	// Paired differences per frame, whole image and 8x8 tiles.
	enum { T = 8 };
	double sum[2] = {}, d1 = 0, d2 = 0, tileD1[T * T] = {}, tileD2[T * T] = {}, tileA[T * T] = {};
	int tileCount[T * T] = {};
	for (size_t i = 0; i < texels; i++) if (mask[i]) tileCount[(i % m->w) * T / m->w + T * ((i / m->w) * T / m->h)]++;
	for (int f = m->warmup; f < m->frames; f++) {
		double mean[2] = {}, tile[2][T * T] = {};
		for (size_t i = 0; i < texels; i++) {
			if (!mask[i]) continue;
			int t = (i % m->w) * T / m->w + T * ((i / m->w) * T / m->h);
			for (int k = 0; k < 2; k++) {
				double v = m->rawLuma[k][f * texels + i];
				mean[k] += v;
				tile[k][t] += v;
			}
		}
		for (int k = 0; k < 2; k++) sum[k] += mean[k] / fmax(count, 1);
		double d = (mean[1] - mean[0]) / fmax(count, 1);
		d1 += d;
		d2 += d * d;
		for (int t = 0; t < T * T; t++) {
			if (!tileCount[t]) continue;
			double td = (tile[1][t] - tile[0][t]) / tileCount[t];
			tileA[t] += tile[0][t] / tileCount[t];
			tileD1[t] += td;
			tileD2[t] += td * td;
		}
	}
	double meanD = d1 / n, se = sqrt(fmax(d2 / n - meanD * meanD, 0) / (n - 1)), z = se > 0 ? meanD / se : (meanD == 0 ? 0 : INFINITY);
	// Rebuilt scenes differ in a texel or two a frame, the same way in every frame when a ray from a still receiver
	// meets the same coincident pair, so their paired difference can be many standard errors from zero and still be
	// nothing: there a difference within GI_REBUILT_FLOOR of the mean (default 1e-4, ten times that per tile) passes.
	const bool rebuilt = m->scene && !strcmp(m->scene, "rebuilt");
	const double floorShare = rebuilt ? envNumber("GI_REBUILT_FLOOR", 1e-4) : 0;
	const bool meanWithin = fabs(meanD) <= floorShare * fabs(sum[0] / n);
	double worst = 0;
	int tiles = 0, within = 0;
	for (int t = 0; t < T * T; t++) {
		if (tileCount[t] < 16) continue;
		double tm = tileD1[t] / n, ts = sqrt(fmax(tileD2[t] / n - tm * tm, 0) / (n - 1)), tz = ts > 0 ? tm / ts : (tm == 0 ? 0 : INFINITY);
		if (fabs(tm) <= 10 * floorShare * fabs(tileA[t] / n)) {
			within += fabs(tz) > 0;
			tz = 0;
		}
		if (fabs(tz) > fabs(worst)) worst = tz;
		tiles++;
	}
	printf("REPLAY_RAW_MEAN capture=%s try=0x%x frames=%d warmup=%d texels=%d off=%.6g on=%.6g relative=%+.5f se=%.3g z=%+.2f tiles=%d worst_tile_z=%+.2f\n",
	       name, m->mask, m->frames, m->warmup, count, sum[0] / n, sum[1] / n, meanD / fmax(sum[0] / n, 1e-30), se / fmax(sum[0] / n, 1e-30), z, tiles, worst);
	if (getenv("GI_CLASS_MEANS")) {
		// GI_CLASS_MEANS=1: the same paired difference over 32 classes of texels, by the texel's place in a 4x4 block and
		// the parity of its 8x8 tile, which a per-texel bias of a rotating lattice or the young paths' skip falls on (a
		// class whose texels gain what another's lose keeps the whole image's mean).
		enum { C = 32 };
		double cD1[C] = {}, cD2[C] = {}, cA[C] = {};
		int cCount[C] = {};
		for (size_t i = 0; i < texels; i++) {
			int x = (int)(i % m->w), y = (int)(i / m->w);
			if (mask[i]) cCount[(x & 3) + 4 * (y & 3) + 16 * (((x >> 3) + (y >> 3)) & 1)]++;
		}
		for (int f = m->warmup; f < m->frames; f++) {
			double c[2][C] = {};
			for (size_t i = 0; i < texels; i++) {
				if (!mask[i]) continue;
				int x = (int)(i % m->w), y = (int)(i / m->w), k = (x & 3) + 4 * (y & 3) + 16 * (((x >> 3) + (y >> 3)) & 1);
				c[0][k] += m->rawLuma[0][f * texels + i];
				c[1][k] += m->rawLuma[1][f * texels + i];
			}
			for (int k = 0; k < C; k++) {
				if (!cCount[k]) continue;
				double d = (c[1][k] - c[0][k]) / cCount[k];
				cA[k] += c[0][k] / cCount[k];
				cD1[k] += d;
				cD2[k] += d * d;
			}
		}
		double worstZ = 0, worstRelative = 0;
		for (int k = 0; k < C; k++) {
			if (cCount[k] < 16) continue;
			double cm = cD1[k] / n, cs = sqrt(fmax(cD2[k] / n - cm * cm, 0) / (n - 1)), cz = cs > 0 ? cm / cs : 0;
			if (fabs(cz) > fabs(worstZ)) worstZ = cz;
			double relative = cm / fmax(fabs(cA[k] / n), 1e-30);
			if (fabs(relative) > fabs(worstRelative)) worstRelative = relative;
		}
		printf("REPLAY_CLASS_MEANS capture=%s try=0x%x classes=%d worst_z=%+.2f worst_relative=%+.5f\n", name, m->mask, C, worstZ, worstRelative);
	}
	double *ref = localReference(m, m->outLuma[0], mask), *rawRef = localReference(m, m->rawLuma[0], mask);
	SideStats s[2] = {sideStats(m, 0, mask, ref, rawRef), sideStats(m, 1, mask, ref, rawRef)};
	for (int k = 0; k < 2; k++)
		printf("REPLAY_STABILITY capture=%s try=0x%x side=%s spread=%.4f max_jump=%.3f jump_rate=%.5f outliers_per_million=%.1f outlier_energy=%.5f\n",
		       name, m->mask, k ? "on" : "off", s[k].spread, s[k].maxJump, s[k].jumpRate, s[k].outliersPerMillion, s[k].outlierEnergy);
	double maxZ = envNumber("GI_MAX_Z", 4.5), maxTile = envNumber("GI_MAX_TILE_Z", 5), maxSpread = envNumber("GI_MAX_SPREAD", 1.15),
	       maxJumps = envNumber("GI_MAX_JUMPS", 1.5), maxOutliers = envNumber("GI_MAX_OUTLIERS", 1.5);
	if (rebuilt)
		snprintf(detail, sizeof detail, "%s try=0x%x: |z| %.2f <= %.2f or |relative| %.2g <= %.2g", name, m->mask, fabs(z), maxZ,
		         fabs(meanD) / fmax(fabs(sum[0] / n), 1e-30), floorShare);
	else snprintf(detail, sizeof detail, "%s try=0x%x: |z| %.2f <= %.2f", name, m->mask, fabs(z), maxZ);
	ok &= verdict(pass, fabs(z) <= maxZ || meanWithin, "raw mean unchanged", detail);
	if (rebuilt)
		snprintf(detail, sizeof detail, "%s try=0x%x: worst tile |z| %.2f <= %.2f (%d tiles that differ are within %.2g of their mean)", name,
		         m->mask, fabs(worst), maxTile, within, 10 * floorShare);
	else snprintf(detail, sizeof detail, "%s try=0x%x: worst tile |z| %.2f <= %.2f", name, m->mask, fabs(worst), maxTile);
	ok &= verdict(pass, fabs(worst) <= maxTile, "tile means unchanged", detail);
	snprintf(detail, sizeof detail, "%s try=0x%x: spread %.4f <= %.2f x %.4f", name, m->mask, s[1].spread, maxSpread, s[0].spread);
	ok &= verdict(pass, s[1].spread <= maxSpread * s[0].spread + 1e-9, "filtered stability", detail);
	snprintf(detail, sizeof detail, "%s try=0x%x: big-jump rate %.5f <= %.2f x %.5f + 1e-4", name, m->mask, s[1].jumpRate, maxJumps, s[0].jumpRate);
	ok &= verdict(pass, s[1].jumpRate <= maxJumps * s[0].jumpRate + 1e-4, "filtered jumps", detail);
	snprintf(detail, sizeof detail, "%s try=0x%x: outlier energy %.5f <= %.2f x %.5f + 1e-5", name, m->mask, s[1].outlierEnergy, maxOutliers, s[0].outlierEnergy);
	ok &= verdict(pass, s[1].outlierEnergy <= maxOutliers * s[0].outlierEnergy + 1e-5, "raw outliers", detail);
	free(mask);
	free(ref);
	free(rawRef);
	return ok;
}
