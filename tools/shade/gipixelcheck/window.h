// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Independent area quadrature for the true aperture at the outer roof plane. A point on that
// plane contributes only if its ray also crosses the inner plane through the opening.
typedef struct {
	int axis, outward;
	simd_double3 corner;
	double width, height, redDensity;
} Window;
static bool throughWindow(simd_double3 start, simd_double3 target, Window w) {
	int u = (w.axis + 1) % 3, v = (w.axis + 2) % 3;
	simd_double3 d = target - start;
	for (int i = 0; i < 2; i++) {
		double t = (w.corner[w.axis] + i - start[w.axis]) / d[w.axis];
		simd_double3 q = start + d * t - w.corner;
		if (t < 0 || t > 1.000001 || q[u] < 0 || q[u] >= w.width || q[v] < 0 || q[v] >= w.height)
			return false;
	}
	return true;
}
static double expectedWindow(simd_float3 receiver, Window w, bool emitter) {
	const int samples = 48;
	double sum = 0;
	int u = (w.axis + 1) % 3, v = (w.axis + 2) % 3;
	simd_double3 start = __builtin_convertvector(receiver, simd_double3);
	if (emitter) {
		for (int face = 0; face < 6; face++)
			for (int a = 0; a < samples; a++)
				for (int b = 0; b < samples; b++) {
					int axis = face / 2, sign = (face % 2) ? 1 : -1;
					simd_double3 target = {10.5, 15.5, 10.5};
					target[axis] += .5 * sign;
					target[(axis + 1) % 3] += (a + .5) / samples - .5;
					target[(axis + 2) % 3] += (b + .5) / samples - .5;
					simd_double3 d = target - start;
					double d2 = simd_length_squared(d);
					if (d.z <= 0 || -sign * d[axis] <= 0 || !throughWindow(start, target, w))
						continue;
					sum += d.z * (-sign * d[axis]) / (d2 * d2);
				}
		return .8 * 1.5 * 2.4 * sum / (samples * samples);
	}
	for (int a = 0; a < samples; a++)
		for (int b = 0; b < samples; b++) {
			simd_double3 target = w.corner;
			target[w.axis] += w.outward > 0;
			target[u] += w.width * (a + .5) / samples;
			target[v] += w.height * (b + .5) / samples;
			simd_double3 d = target - start;
			if (d.y <= 0 || !throughWindow(start, target, w))
				continue;
			double d2 = simd_length_squared(d), dy = d.y / sqrt(d2);
			double sky = (.35 + .65 * dy) * 60.0 / 47.0;
			// A full stained pane spans one block along the aperture normal.
			sky *= exp2(-w.redDensity * sqrt(d2) / fabs(d[w.axis]));
			sum += sky * fmax(d.z, 0) * fabs(d[w.axis]) / (d2 * d2);
		}
	return .8 * w.width * w.height * sum / (M_PI * samples * samples);
}
static void windowWorld(GiCell *cells, int n, int dx, bool open, Window w) {
	memset(cells, 0, n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				if (z == 6) {
					c->albedo[3] = 1;
					c->sky[0] = 0;
				}
				int xx = x - dx;
				if (xx < 5 || xx > 15 || y < 5 || y > 13 || z < 6 || z > 17)
					continue;
				simd_int3 point = {xx, y, z};
				int u = (w.axis + 1) % 3, v = (w.axis + 2) % 3;
				int lu = point[u] - (int)w.corner[u], lv = point[v] - (int)w.corner[v];
				int front = (int)w.corner[w.axis];
				bool opening = open && point[w.axis] == front && lu >= 0 && lu < w.width && lv >= 0 && lv < w.height;
				if ((xx == 5 || xx == 15 || y == 5 || z == 6 || z == 17 || y == 13) && !opening) {
					c->albedo[3] = 1;
					c->sky[0] = 0;
				} else {
					int d = MAX(MAX(-lu, lu - (int)w.width + 1), 0) + MAX(MAX(-lv, lv - (int)w.height + 1), 0);
					if (w.axis != 1)
						d += MAX(0, (front - point[w.axis]) * w.outward);
					c->sky[0] = open ? MAX(0, 15 - d) / 15.f : 0;
					if (opening && w.redDensity > 0) {
						c->sky[2] = 1;
						c->albedo[0] = w.redDensity;
					}
				}
			}
}
static void checkWindowCase(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                            GiPixelParams p, GiCell *cells, GiParams *gp, float z, Window w, bool emitter) {
	int n = gp->info[0];
	windowWorld(cells, n, 0, true, w);
	if (emitter) {
		GiCell *light = cells + giIndex(10, 15, 10, n);
		light->albedo[3] = 1;
		light->emission[0] = 2.4;
		for (int i = 0; i < 16; i++)
			cells[giIndex(18 + i % 8, 2, 3 + i / 8, n)].emission[0] = .15;
	}
	publish(g, cells, gp);
	uint32_t portals = g->current.portalCount;
	printf("WINDOW axis=%d emitter=%d enabled=%u table=%lu bytes\n", w.axis, emitter, portals,
	       (unsigned long)g->current.portals.length);
	check(portals > 0, "framed exterior opening");
	if (emitter)
		check(g->current.binCount > 1, "portal and spatial emitter selection share the correct PDF");
	p.sun = (simd_float4){0,0,0,1};
	p.sky = (simd_float4){1, 1, 1, 0};
	p.settings = (simd_float4){1, 1, 1, emitter ? 2 : 0};
	p.control = (simd_uint4){emitter ? 4 : 1, 2, 0, 1};
	if (emitter)
		p.sky = (simd_float4){1e-8, 0, 0, 0};
	float *expected = calloc(s->w * s->h, sizeof(float));
	int valid = 0;
	for (int y = s->h / 3; y < s->h * 2 / 3; y++)
		for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
			int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
			simd_float4 h = simd_mul(
			    p.invViewProj, (simd_float4){(rx + .5f) / p.screen.x * 2 - 1, (ry + .5f) / p.screen.y * 2 - 1, z, 1});
			simd_float3 q = h.xyz / h.w - p.grid.xyz;
			q.z += .003f;
			expected[x + y * s->w] = expectedWindow(q, w, emitter);
			valid++;
		}
	double mse[2] = {0}, early[2] = {0}, means[2] = {0}, reference = 0;
	int count = s->w * s->h;
	// Keep the number of measured receiver paths at least as large as the default
	// 320-pixel run. In a small image an unguided ray rarely finds a narrow opening.
	int frames = w.redDensity > 0 ? 256 : 64;
	frames = (frames * MAX(valid, 2800) + valid - 1) / MAX(valid, 1);
	for (int i = 0; i < count; i++)
		reference += expected[i];
	for (int mode = 0; mode < 2; mode++) {
		g->current.portalCount = mode ? portals : 0;
		for (int frame = 0; frame < frames; frame++) {
			p.control.z = frame;
			p.control.w = frame == 0;
			check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 2, "window neural resolve");
			float *raw = pixels(e, s->raw), *filtered = pixels(e, s->output);
			double noise = 0, denoised = 0, rawMean = 0, filteredMean = 0;
			for (int y = s->h / 3; y < s->h * 2 / 3; y++)
				for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
					int i = x + y * s->w;
					noise += pow(raw[4 * i] - expected[i], 2);
					denoised += pow(filtered[4 * i] - expected[i], 2);
					rawMean += raw[4 * i];
					filteredMean += filtered[4 * i];
				}
			mse[mode] += noise;
			means[mode] += rawMean;
			if (frame < 16)
				early[mode] += denoised;
			if (frame == 0 || frame == 3 || frame == 7 || frame == 15 || frame == 31 || frame == 63)
				printf("WINDOW sample=%s frame=%d rawmean=%.8f denoisedmean=%.8f reference=%.8f raw_mse=%.9f "
				       "denoised_mse=%.9f\n",
				       mode ? "portal" : "cosine", frame, rawMean / valid, filteredMean / valid, reference / valid,
				       noise / valid, denoised / valid);
			free(raw);
			free(filtered);
		}
		printf("WINDOW %s rawmean=%.8f reference=%.8f raw_mse=%.9f first16_neural_mse=%.9f\n",
		       mode ? "portal" : "cosine", means[mode] / (frames * valid), reference / valid, mse[mode] / (frames * valid),
		       early[mode] / (16 * valid));
	}
	check(fabs(means[0] / (frames * reference) - 1) < .05 && fabs(means[1] / (frames * reference) - 1) < .05,
	      "both proposals converge to aperture area quadrature");
	if (!emitter)
		check(mse[1] < mse[0] * .45 && early[1] < early[0] * .8,
		      "portal improves noise and early denoised convergence");
	windowWorld(cells, n, 0, false, w);
	publish(g, cells, gp);
	check(!g->current.portalCount, "closed aperture removes the guide");
	p.control.w = 1;
	check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 2, "closed room");
	check(readMean(e, s->raw, 0, 0) == 0, "closed room dark");
	windowWorld(cells, n, 12, true, w);
	publish(g, cells, gp);
	check(g->current.portalCount > 0, "nearby portal for outdoor counterexample");
	p.control.z = 11;
	check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 2, "outdoors with neighboring portal");
	float *outside = pixels(e, s->raw);
	g->current.portalCount = 0;
	check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 2, "unchanged outdoor reference");
	float *baseline = pixels(e, s->raw);
	int dif = 0;
	for (int y = s->h / 3; y < s->h * 2 / 3; y++)
		for (int x = s->w / 4; x < s->w * 3 / 4; x++)
			if (memcmp(outside + 4 * (x + y * s->w), baseline + 4 * (x + y * s->w), 4 * sizeof(float)))
				dif++;
	check(!dif, "open outdoor paths retain exact baseline samples");
	free(outside);
	free(baseline);
	free(expected);
	printf("PASS small-aperture PTGI: raw energy and variance, MetalFX convergence, closed room and exact outdoor "
	       "control\n");
}

static void checkWindow(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                        GiCell *cells, GiParams *gp, float z) {
	Window roof = {.axis = 1, .outward = 1, .corner = {10, 13, 9}, .width = 2, .height = 2};
	// The corner exists in one section and its opposite boundary in the next.
	windowWorld(cells, gp->info[0], 5, true, roof);
	publish(g, cells, gp);
	check(g->current.portalCount == 1, "aperture crossing a section boundary detected exactly once");
	Window side = {.axis = 2, .outward = 1, .corner = {8, 10, 17}, .width = 3, .height = 2};
	checkWindowCase(s, g, e, scene, depth, p, cells, gp, z, roof, false);
	checkWindowCase(s, g, e, scene, depth, p, cells, gp, z, side, false);
	Window left = {.axis = 0, .outward = -1, .corner = {5, 10, 9}, .width = 3, .height = 2, .redDensity = .6};
	checkWindowCase(s, g, e, scene, depth, p, cells, gp, z, left, false);
	checkWindowCase(s, g, e, scene, depth, p, cells, gp, z, roof, true);
}
