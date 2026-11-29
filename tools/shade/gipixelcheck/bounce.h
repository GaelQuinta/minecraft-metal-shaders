// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A black shelf covers the aperture from the visible receiver plane. Only a red
// donor opposite the receiver can reflect daylight around the shelf.
typedef struct {
	simd_double3 position;
	double outgoing;
} Donor;
static bool shelfBlocks(simd_double3 a, simd_double3 b) {
	simd_double3 low = {6, 11, 7}, high = {15, 12, 12}, d = b - a;
	double near = 0, far = 1;
	for (int j = 0; j < 3; j++) {
		if (fabs(d[j]) < 1e-9) {
			if (a[j] <= low[j] || a[j] >= high[j])
				return false;
			continue;
		}
		double t0 = (low[j] - a[j]) / d[j], t1 = (high[j] - a[j]) / d[j];
		near = fmax(near, fmin(t0, t1));
		far = fmin(far, fmax(t0, t1));
	}
	return near + 1e-8 < far;
}
static Donor *donorIntegrals(Window roof, int segments) {
	int rays = 32;
	Donor *donors = calloc(segments * segments, sizeof(*donors));
	for (int k = 0; k < segments * segments; k++) {
		simd_double3 vertex = {6 + 9. * ((k % segments) + .5) / segments, 6 + 7. * ((k / segments) + .5) / segments,
		                       16.998};
		double sum = 0;
		for (int v = 0; v < rays; v++)
			for (int u = 0; u < rays; u++) {
				simd_double3 light = roof.corner;
				light.y += 1;
				light.x += roof.height * (v + .5) / rays;
				light.z += roof.width * (u + .5) / rays;
				simd_double3 d = light - vertex;
				if (d.y <= 0 || !throughWindow(vertex, light, roof) || shelfBlocks(vertex, light))
					continue;
				double d2 = simd_length_squared(d), sky = (.35 + .65 * d.y / sqrt(d2)) * 60. / 47.;
				sum += sky * (-d.z) * d.y / (d2 * d2);
			}
		donors[k] = (Donor){vertex, .8 * roof.width * roof.height * sum / (M_PI * rays * rays)};
	}
	return donors;
}
static double reflectedWindow(simd_double3 receiver, const Donor *donors, int segments) {
	double aggregate = 0;
	for (int k = 0; k < segments * segments; k++) {
		const Donor d = donors[k];
		if (d.outgoing <= 0 || shelfBlocks(receiver, d.position))
			continue;
		simd_double3 to = d.position - receiver;
		double d2 = simd_length_squared(to);
		aggregate += d.outgoing * to.z * to.z / (d2 * d2);
	}
	return .8 * 9 * 7 * aggregate / (M_PI * segments * segments);
}
static void checkBouncedWindow(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                               GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	Window roof = {.axis = 1, .outward = 1, .corner = {10, 13, 13}, .width = 2, .height = 2};
	int n = gp->info[0];
	windowWorld(cells, n, 0, true, roof);
	// The regular outdoor control extends the visible backstop to the top of the volume.
	// Clear that test-only wall above this finite roof so escaped donor rays reach real sky.
	for (int y = 14; y < n; y++)
		for (int x = 0; x < n; x++) {
			GiCell *c = cells + giIndex(x, y, 6, n);
			memset(c, 0, sizeof(*c));
			c->sky[0] = 1;
		}
	for (int x = 6; x <= 14; x++)
		for (int z = 7; z <= 11; z++) {
			GiCell *b = cells + giIndex(x, 11, z, n);
			memset(b, 0, sizeof(*b));
			b->albedo[3] = 1;
		}
	for (int x = 6; x <= 14; x++)
		for (int y = 6; y <= 12; y++) {
			GiCell *d = cells + giIndex(x, y, 17, n);
			d->albedo[0] = .8;
			d->albedo[1] = .06;
			d->albedo[2] = .01;
		}
	publish(g, cells, gp);
	check(g->current.portalCount > 0, "baffled skylight present");
	int segments = 64;
	Donor *donors = donorIntegrals(roof, segments);
	int count = s->w * s->h, covered = 0;
	float *expected = calloc(count, sizeof(*expected));
	double reference = 0;
	for (int y = s->h / 3; y < s->h * 2 / 3; y++)
		for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
			int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
			simd_float4 h = simd_mul(
			    p.invViewProj, (simd_float4){(rx + .5f) / p.screen.x * 2 - 1, (ry + .5f) / p.screen.y * 2 - 1, z, 1});
			simd_float3 q = h.xyz / h.w - p.grid.xyz;
			q.z += .003f;
			expected[x + y * s->w] = reflectedWindow(__builtin_convertvector(q, simd_double3), donors, segments);
			reference += expected[x + y * s->w];
			covered++;
		}
	free(donors);
	p.sun = (simd_float4){0};
	p.sky = (simd_float4){1, 1, 1, 0};
	p.settings = (simd_float4){1, 1, 1, 0};
	p.control = (simd_uint4){1, 2, 0, 1};
	double baselineMse = 0, baselineEarly = 0;
	for (int mode = 0; mode < 3; mode++) {
		p.sun.w = mode;
		double sum = 0, mse = 0, early = 0, green = 0;
		int frames = 256;
		for (int j = 0; j < frames; j++) {
			p.control.z = j;
			p.control.w = j == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 2, "baffled resolve");
			float *raw = pixels(enc, s->raw), *filtered = j < 16 ? pixels(enc, s->output) : NULL;
			for (int y = s->h / 3; y < s->h * 2 / 3; y++)
				for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
					int i = x + y * s->w;
					double r = raw[4 * i];
					sum += r;
					green += raw[4 * i + 1];
					mse += pow(r - expected[i], 2);
					if (filtered)
						early += pow(filtered[4 * i] - expected[i], 2);
				}
			free(raw);
			free(filtered);
		}
		if (mode == 0) {
			baselineMse = mse;
			baselineEarly = early;
		}
		if (mode == 2) {
			check(fabs(sum / (reference * frames) - 1) < .04, "bounced energy matches two-surface quadrature");
			check(fabs(sum / green - .8 / .06) < .05, "offscreen donor tint survives the second bounce");
			check(mse < .2 * baselineMse && early < .5 * baselineEarly,
			      "guided indirect daylight lowers raw and early neural error");
		}
		printf("BAFFLE mode=%d raw_mean=%.8f physical_reference=%.8f raw_mse=%.9f first16_neural_mse=%.11f "
		       "red_green_ratio=%.5f\n",
		       mode, sum / (covered * frames), reference / covered, mse / (covered * frames), early / (covered * 16),
		       sum / green);
		fflush(stdout);
	}
	free(expected);
}
