// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// replay <shaders> <capture> grid: the composed frame at the render size against converged references of the same held
// frame, for comparing trace grids and denoisers (GI_GRID, GI_FILTER, GI_METALFX_UPSCALE and GI_FAKE_PAN apply as in
// every replay). GI_GRID_REFERENCE=<file>[,<file>...] names composed PFMs written by the reference mode for that frame
// (its -composed.pfm; a reference at GI_GRID=1/1 has one converged path sum per render pixel, so no upsampling is in it).
// The captured frame GI_GRID_FRAME (default the last) is held as the reference mode holds it: its camera, guides, draws,
// sky and jitter, no motion after the first frame (GI_FAKE_PAN tells the reprojection the camera turns), a new sequence
// every frame. GI_GRID_SETTLE frames run first (default 64), then GI_GRID_MEASURE are measured (default 32).
// The pixels judged are those of the render region whose colour the reference's composition changed (the traced ones).
// With L the luminance, k the reference's mean L over them and T(x) = x / (x + k), per measured frame:
//   error     rms of T(L) - T(L_ref), in percent of the display range (a Reinhard curve at the scene's own level)
//   edge      the same over the edge pixels: geo, within a pixel of a change of surface orientation (the material guide's
//             band) or a depth step of over 2%; light, within a pixel of where the reference's light (its composed colour
//             less the captured scene colour plus the raster's replaced light, over the material's luminance) changes by
//             more than a factor 2 between pixels two apart, on its 3x3 box mean (shadow edges, contact darkening, lamp
//             pools; the box keeps the reference's own noise out)
//   bias      the summed L over the reference's (all pixels; dark: the half the reference lights least)
//   flicker   the mean |L_t - L_t-1| over the mean L_ref
//   specks    per million judged pixels with L > 2 L_ref + k / 10 (L_ref on its 3x3 box mean)
// and on the mean of the measured frames, sharp: the summed light gradient over the edge pixels (differences two pixels
// apart, both images on their 3x3 box mean) against the reference's
// (below 1 blurred; above 1 sharper or noisier) and mean_error: error of that mean (what is left with the noise averaged).
// GI_GRID_LOOP=1, for a capture of a held camera (cycle): the capture plays in its jitter loop as in the game instead,
// so the trace samples move under the view by the projection's jitter, and only the frames at the held frame's jitter
// phase are measured (flicker then compares frames a period apart).
// GI_GRID_PNG=<prefix> writes the last frame's render region and the reference, tone-mapped like GI_DUMP.

static float *gridReadPfm(const char *path, int *w, int *h) {
	FILE *f = fopen(path, "rb");
	check(f != NULL, "GI_GRID_REFERENCE: a PFM written by the reference mode");
	char kind[3] = {0};
	float scale = 0;
	check(fscanf(f, "%2s %d %d %f", kind, w, h, &scale) == 4 && !strcmp(kind, "PF") && *w > 0 && *h > 0, "reference PFM header");
	fgetc(f);
	size_t n = (size_t)*w * *h * 3;
	float *v = malloc(n * sizeof(float));
	check(fread(v, sizeof(float), n, f) == n, "reference PFM data");
	fclose(f);
	return v;
}
static inline double gridLum(double r, double g, double b) { return .2126 * r + .7152 * g + .0722 * b; }
// A captured texture region as float RGBA (or one float for depth) at render size, rows as captured.
static float *gridRecord(CaptureFile frame, uint32_t tag, int rw, int rh, int channels) {
	NSData *d = frameRecord(frame, tag);
	if (!d) return NULL;
	GiCaptureTexture h;
	memcpy(&h, d.bytes, sizeof h);
	float *out = calloc((size_t)rw * rh * channels, sizeof(float));
	const uint8_t *px = (const uint8_t *)d.bytes + sizeof h;
	for (int y = 0; y < rh && y < (int)h.height; y++)
		for (int x = 0; x < rw && x < (int)h.width; x++) {
			const uint8_t *t = px + ((size_t)y * h.width + x) * h.bytesPerTexel;
			float *o = out + ((size_t)y * rw + x) * channels;
			if (channels == 1) {
				float z;
				memcpy(&z, t, 4);
				o[0] = z;
			} else if (h.bytesPerTexel == 8) {
				for (int k = 0; k < 4; k++) o[k] = (float)((const _Float16 *)t)[k];
			} else if (h.bytesPerTexel == 16) memcpy(o, t, 16);
		}
	return out;
}
// The guide's orientation band (ptgi_guides.metal: terrain faces by axis, coarse buckets for plants and entities).
static uint32_t gridBand(float alpha) {
	_Float16 a = (_Float16)alpha;
	uint16_t bits;
	memcpy(&bits, &a, 2);
	return bits >> 11;
}
// One-pixel dilation of a mask.
static void gridDilate(uint8_t *m, int w, int h) {
	uint8_t *o = calloc((size_t)w * h, 1);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			uint8_t v = 0;
			for (int dy = -1; dy <= 1 && !v; dy++)
				for (int dx = -1; dx <= 1 && !v; dx++) {
					int X = x + dx, Y = y + dy;
					if (X >= 0 && Y >= 0 && X < w && Y < h) v = m[(size_t)Y * w + X];
				}
			o[(size_t)y * w + x] = v;
		}
	memcpy(m, o, (size_t)w * h);
	free(o);
}
// A 3x3 box mean over the judged pixels (others keep 0), so the reference's own noise does not make edges or specks.
static float *gridBlur(const float *v, const uint8_t *judged, int w, int h) {
	float *o = calloc((size_t)w * h, sizeof(float));
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			size_t i = (size_t)y * w + x;
			if (!judged[i]) continue;
			double s = 0;
			int m = 0;
			for (int dy = -1; dy <= 1; dy++)
				for (int dx = -1; dx <= 1; dx++) {
					int X = x + dx, Y = y + dy;
					if (X < 0 || Y < 0 || X >= w || Y >= h || !judged[(size_t)Y * w + X]) continue;
					s += v[(size_t)Y * w + X];
					m++;
				}
			o[i] = (float)(s / m);
		}
	return o;
}
// The light gradient over the edge pixels: differences two pixels apart, on the box mean.
static double gridSharp(const float *light, const uint8_t *edge, const uint8_t *judged, int w, int h) {
	double s = 0;
	for (int y = 0; y + 2 < h; y++)
		for (int x = 0; x + 2 < w; x++) {
			size_t i = (size_t)y * w + x;
			if (!edge[i] || !judged[i + 2] || !judged[i + 2 * (size_t)w]) continue;
			s += fabs(light[i + 2] - light[i]) + fabs(light[i + 2 * (size_t)w] - light[i]);
		}
	return s;
}
// The light of a composed colour c at a pixel: c less the scene colour plus the replaced light, over the material.
static inline double gridLight(const float *c, const float *base, const float *repl, const float *mat) {
	double l = gridLum(c[0] - base[0] + repl[0], c[1] - base[1] + repl[1], c[2] - base[2] + repl[2]);
	return fmax(l, 0) / fmax(gridLum(mat[0], mat[1], mat[2]), .02);
}
typedef struct {
	double error, edge, geo, light, bias, dark, flicker, specks;
	int frames;
} GridSums;
static int modeGrid(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	const int hold = (int)envNumber("GI_GRID_FRAME", c.frames - 1);
	const int settle = (int)envNumber("GI_GRID_SETTLE", 64), measure = (int)envNumber("GI_GRID_MEASURE", 32);
	check(hold >= 0 && hold < c.frames && measure >= 2, "GI_GRID_FRAME within the capture, GI_GRID_MEASURE >= 2");
	check(getenv("GI_GRID_REFERENCE") != NULL, "grid needs GI_GRID_REFERENCE=<composed PFM>[,...]");
	NSArray<NSString *> *refPaths = [[NSString stringWithUTF8String:getenv("GI_GRID_REFERENCE")] componentsSeparatedByString:@","];
	int nref = (int)refPaths.count;
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	RunSpec spec = {0, tries, seedOverride(), false};
	spec.resetFirst = true;
	spec.hold = hold + 1;
	Cycle cy = {0};
	int phase = 0;
	if (envNumber("GI_GRID_LOOP", 0) > 0) {
		cy = captureCycle(&c);
		cyclePrint(dir.lastPathComponent.UTF8String, &cy);
		check(cy.held && hold < cy.loop, "GI_GRID_LOOP needs a held camera and GI_GRID_FRAME within its loop");
		spec.hold = 0;
		spec.loop = cy.loop;
		spec.across = &cy.across;
		phase = cy.period;
	}
	RunCheck rc = {0};
	Side side;
	sideOpen(r, &side, NULL, nil);
	int rw = 0, rh = 0;
	float **ref = calloc(nref, sizeof(float *));
	for (int k = 0; k < nref; k++) {
		int w, h;
		ref[k] = gridReadPfm(refPaths[k].UTF8String, &w, &h);
		check(k == 0 || (w == rw && h == rh), "references of one size");
		rw = w, rh = h;
	}
	size_t n = (size_t)rw * rh;
	CaptureFile frame = captureFrame(&c, &r->ctx, hold);
	float *base = gridRecord(frame, GI_TAG('C', 'O', 'L', 'R'), rw, rh, 4), *mat = gridRecord(frame, GI_TAG('M', 'A', 'T', 'L'), rw, rh, 4);
	float *repl = gridRecord(frame, GI_TAG('R', 'E', 'P', 'L'), rw, rh, 4), *depth = gridRecord(frame, GI_TAG('D', 'P', 'T', 'H'), rw, rh, 1);
	check(base && mat && repl && depth, "the held frame has scene colour, material, replaced light and depth");
	// Per reference: the judged pixels, k, the darker half, the edge masks and the reference light and luminance.
	uint8_t **judged = calloc(nref, sizeof(uint8_t *)), **dark = calloc(nref, sizeof(uint8_t *)), **geo = calloc(nref, sizeof(uint8_t *)),
	        **lightEdge = calloc(nref, sizeof(uint8_t *));
	double *level = calloc(nref, sizeof(double)), *refSharp = calloc(nref, sizeof(double));
	float **refL = calloc(nref, sizeof(float *)), **refLight = calloc(nref, sizeof(float *));
	float **refSmoothL = calloc(nref, sizeof(float *));
	size_t *count = calloc(nref, sizeof(size_t)), *edgeCount = calloc(nref, sizeof(size_t));
	for (int k = 0; k < nref; k++) {
		judged[k] = calloc(n, 1), dark[k] = calloc(n, 1), geo[k] = calloc(n, 1), lightEdge[k] = calloc(n, 1);
		refL[k] = calloc(n, sizeof(float)), refLight[k] = calloc(n, sizeof(float));
		double sum = 0;
		for (size_t i = 0; i < n; i++) {
			const float *R = ref[k] + 3 * i, *B = base + 4 * i;
			refL[k][i] = (float)gridLum(R[0], R[1], R[2]);
			judged[k][i] = (R[0] != B[0] || R[1] != B[1] || R[2] != B[2]) && isfinite(refL[k][i]);
			if (!judged[k][i]) continue;
			count[k]++;
			sum += refL[k][i];
			refLight[k][i] = (float)gridLight(R, B, repl + 4 * i, mat + 4 * i);
		}
		check(count[k] > 0, "the reference lights some pixels");
		level[k] = sum / count[k];
		float *sorted = malloc(count[k] * sizeof(float));
		size_t m = 0;
		for (size_t i = 0; i < n; i++)
			if (judged[k][i]) sorted[m++] = refL[k][i];
		qsort(sorted, m, sizeof(float), floatCompare);
		float median = sorted[m / 2];
		free(sorted);
		double lightMean = 0;
		for (size_t i = 0; i < n; i++) {
			dark[k][i] = judged[k][i] && refL[k][i] < median;
			lightMean += judged[k][i] ? refLight[k][i] / count[k] : 0;
		}
		float *smooth = gridBlur(refLight[k], judged[k], rw, rh);
		free(refLight[k]);
		refLight[k] = smooth;
		refSmoothL[k] = gridBlur(refL[k], judged[k], rw, rh);
		for (int y = 0; y < rh; y++)
			for (int x = 0; x < rw; x++) {
				size_t i = (size_t)y * rw + x;
				if (!judged[k][i]) continue;
				const int off[4][2] = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}};
				for (int q = 0; q < 4; q++) {
					int X = x + off[q][0], Y = y + off[q][1];
					if (X < 0 || Y < 0 || X >= rw || Y >= rh) continue;
					size_t j = (size_t)Y * rw + X;
					float a = depth[i], b = depth[j];
					if (gridBand(mat[4 * i + 3]) != gridBand(mat[4 * j + 3]) || fabsf(a - b) > .02f * fmaxf(fabsf(a), fabsf(b))) geo[k][i] = 1;
					int X2 = x + 2 * off[q][0], Y2 = y + 2 * off[q][1];
					if (X2 < 0 || Y2 < 0 || X2 >= rw || Y2 >= rh) continue;
					size_t j2 = (size_t)Y2 * rw + X2;
					double e = .05 * lightMean;
					if (judged[k][j2] && fabs(log((refLight[k][i] + e) / (refLight[k][j2] + e))) > log(2.)) lightEdge[k][i] = 1;
				}
			}
		gridDilate(geo[k], rw, rh);
		gridDilate(lightEdge[k], rw, rh);
		for (size_t i = 0; i < n; i++) {
			geo[k][i] &= judged[k][i];
			lightEdge[k][i] &= judged[k][i];
			edgeCount[k] += geo[k][i] | lightEdge[k][i];
		}
		uint8_t *edge = calloc(n, 1);
		for (size_t i = 0; i < n; i++) edge[i] = geo[k][i] | lightEdge[k][i];
		refSharp[k] = gridSharp(refLight[k], edge, judged[k], rw, rh);
		free(edge);
	}
	GridSums *sums = calloc(nref, sizeof(GridSums));
	float *previous = NULL, *meanColor = calloc(n * 3, sizeof(float));
	int method = 0, traceW = 0, traceH = 0;
	FrameResult last = {0};
	for (int f = 0, measured = 0; measured < measure; f++) @autoreleasepool {
		FrameResult result = sideFrame(r, &side, &c, f, &spec, &rc);
		method = result.method, traceW = result.w, traceH = result.h;
		if (f < settle || (phase && f % phase != hold % phase)) {
			frameRelease(&result);
			continue;
		}
		float *L = malloc(n * sizeof(float)), *rgb = malloc(n * 3 * sizeof(float));
		for (int y = 0; y < rh; y++)
			for (int x = 0; x < rw; x++) {
				size_t i = (size_t)y * rw + x, s = ((size_t)y * result.colorW + x) * 4;
				for (int ch = 0; ch < 3; ch++)
					rgb[3 * i + ch] = result.colorBytes == 8 ? (float)((const _Float16 *)result.color.bytes)[s + ch] : ((const float *)result.color.bytes)[s + ch];
				L[i] = (float)gridLum(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2]);
				for (int ch = 0; ch < 3; ch++) meanColor[3 * i + ch] += rgb[3 * i + ch] / measure;
			}
		for (int k = 0; k < nref; k++) {
			double kk = level[k], e2 = 0, edge2 = 0, geo2 = 0, light2 = 0, sumL = 0, sumR = 0, darkL = 0, darkR = 0, change = 0, specks = 0;
			size_t ne = 0, ng = 0, nl = 0;
			for (size_t i = 0; i < n; i++) {
				if (!judged[k][i]) continue;
				double a = isfinite(L[i]) ? L[i] : 0, b = refL[k][i];
				double d = a / (a + kk) - b / (b + kk), d2 = d * d;
				e2 += d2;
				if (geo[k][i] | lightEdge[k][i]) edge2 += d2, ne++;
				if (geo[k][i]) geo2 += d2, ng++;
				if (lightEdge[k][i]) light2 += d2, nl++;
				sumL += a, sumR += b;
				if (dark[k][i]) darkL += a, darkR += b;
				if (previous) change += fabs(a - previous[i]);
				specks += a > 2 * refSmoothL[k][i] + .1 * kk;
			}
			GridSums *g = &sums[k];
			g->error += sqrt(e2 / count[k]);
			g->edge += ne ? sqrt(edge2 / ne) : 0;
			g->geo += ng ? sqrt(geo2 / ng) : 0;
			g->light += nl ? sqrt(light2 / nl) : 0;
			g->bias += sumL / sumR;
			g->dark += darkR > 0 ? darkL / darkR : 0;
			g->specks += specks * 1e6 / count[k];
			if (previous) g->flicker += change / sumR;
			g->frames++;
		}
		free(previous);
		previous = L;
		if (++measured == measure) last = result, result = (FrameResult){0};
		else frameRelease(&result);
		free(rgb);
	}
	const char *png = getenv("GI_GRID_PNG");
	if (png && last.color) {
		uint8_t *region = malloc(n * last.colorBytes);
		for (int y = 0; y < rh; y++)
			memcpy(region + (size_t)y * rw * last.colorBytes, (const uint8_t *)last.color.bytes + (size_t)y * last.colorW * last.colorBytes,
			       (size_t)rw * last.colorBytes);
		dumpImage([NSString stringWithFormat:@"%s-composed.png", png], region, rw, rh, last.colorBytes);
		free(region);
		float *r4 = calloc(n * 4, sizeof(float));
		for (size_t i = 0; i < n; i++) memcpy(r4 + 4 * i, ref[0] + 3 * i, 12), r4[4 * i + 3] = 1;
		dumpImage([NSString stringWithFormat:@"%s-reference.png", png], r4, rw, rh, 16);
		free(r4);
	}
	frameRelease(&last);
	const char *grid = getenv("GI_GRID"), *filter = getenv("GI_FILTER"), *upscale = getenv("GI_METALFX_UPSCALE"), *pan = getenv("GI_FAKE_PAN");
	for (int k = 0; k < nref; k++) {
		// On the mean of the measured frames: its error and its light's gradient over the edge pixels.
		double e2 = 0, sharp = 0, kk = level[k];
		float *meanLight = calloc(n, sizeof(float));
		for (size_t i = 0; i < n; i++) {
			if (!judged[k][i]) continue;
			const float *m = meanColor + 3 * i;
			double a = gridLum(m[0], m[1], m[2]), b = refL[k][i], d = a / (a + kk) - b / (b + kk);
			e2 += d * d;
			meanLight[i] = (float)gridLight(m, base + 4 * i, repl + 4 * i, mat + 4 * i);
		}
		float *smooth = gridBlur(meanLight, judged[k], rw, rh);
		uint8_t *edge = calloc(n, 1);
		for (size_t i = 0; i < n; i++) edge[i] = geo[k][i] | lightEdge[k][i];
		sharp = gridSharp(smooth, edge, judged[k], rw, rh);
		if (png && k == 0) {
			// the edge pixels: red geometry, green light
			float *m4 = calloc(n * 4, sizeof(float));
			for (size_t i = 0; i < n; i++) m4[4 * i] = geo[k][i], m4[4 * i + 1] = lightEdge[k][i], m4[4 * i + 2] = .2f * judged[k][i], m4[4 * i + 3] = 1;
			dumpImage([NSString stringWithFormat:@"%s-edges.png", png], m4, rw, rh, 16);
			free(m4);
		}
		free(edge);
		free(smooth);
		free(meanLight);
		GridSums *g = &sums[k];
		double fr = fmax(g->frames, 1);
		printf("GRID capture=%s frame=%d reference=%s grid=%s filter=%s upscale=%s energy=%s bounce=%s loop=%d pan=%s trace=%dx%d render=%dx%d method=%d frames=%d "
		       "error=%.3f edge=%.3f geo=%.3f light=%.3f mean_error=%.3f bias=%.4f dark=%.4f flicker=%.4f specks=%.0f sharp=%.3f "
		       "pixels=%zu edge_pixels=%zu\n",
		       dir.lastPathComponent.UTF8String, hold, refPaths[k].lastPathComponent.UTF8String, grid ?: "captured", filter ?: "compute",
		       upscale ?: "0", getenv("GI_METALFX_ENERGY") ?: "1", getenv("GI_BOUNCE_SCALE") ?: "100", phase > 0, pan ?: "0", traceW, traceH, rw, rh, method, g->frames, 100 * g->error / fr, 100 * g->edge / fr, 100 * g->geo / fr,
		       100 * g->light / fr, 100 * sqrt(e2 / count[k]), g->bias / fr, g->dark / fr, g->flicker / fmax(fr - 1, 1), g->specks / fr,
		       refSharp[k] > 0 ? sharp / refSharp[k] : 0, count[k], edgeCount[k]);
		free(judged[k]), free(dark[k]), free(geo[k]), free(lightEdge[k]), free(refL[k]), free(refLight[k]), free(refSmoothL[k]), free(ref[k]);
	}
	fflush(stdout);
	free(previous), free(meanColor), free(base), free(mat), free(repl), free(depth);
	free(judged), free(dark), free(geo), free(lightEdge), free(refL), free(refLight), free(refSmoothL), free(ref), free(level), free(refSharp), free(count),
	    free(edgeCount), free(sums);
	sideClose(&side);
	captureClose(&c);
	return 0;
}
