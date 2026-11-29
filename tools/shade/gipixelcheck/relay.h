// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A ceiling-high plane at z=17 sees an opening in the receiver's own wall.
// Primary cosine samples see the opening only after an offscreen reflection.
// The virtual image places the outer plane at 2*17-6=28 and inner plane at 27.
static simd_double3 relayReference(simd_double3 receiver) {
	const int k = 40;
	simd_double3 total = {0};
	simd_double3 f0 = {.76, .26, .08};
	for (int x = 0; x < k; x++)
		for (int y = 0; y < k; y++) {
			simd_double3 target = {8. + 4. * (x + .5) / k, 11. + 2. * (y + .5) / k, 28.};
			simd_double3 d = target - receiver;
			simd_double3 inner = receiver + (27. - receiver.z) / d.z * d;
			simd_double3 reflected = receiver + (17. - receiver.z) / d.z * d;
			if (inner.x < 8 || inner.x >= 12 || inner.y < 11 || inner.y >= 13 || reflected.x < 6 || reflected.x >= 15 ||
				reflected.y < 6 || reflected.y >= 13)
				continue;
			double d2 = simd_length_squared(d);
			d /= sqrt(d2);
			if (d.y <= 0)
				continue;
			simd_double3 fresnel = f0 + (1. - f0) * pow(1. - d.z, 5.);
			double radiance = (.35 + .65 * d.y) * 60. / 47.;
			total += fresnel * (.8 * 8. * radiance * d.z * d.z / (M_PI * d2 * k * k));
		}
	return total;
}
// Integrate the independently visible sunlit area on the rough plate. A unit
// diffuse receiver sees the plate through its area-to-solid-angle Jacobian.
static simd_double3 roughSunReference(simd_double3 receiver, simd_double3 sun, simd_double3 solarRadiance,
									  double roughness) {
	const int nx = 96, ny = 80;
	const simd_double3 fresnel0 = {.76, .26, .08};
	simd_double3 result = {0};
	const double nl = -sun.z, alpha2 = roughness * roughness;
	for (int y = 0; y < ny; y++)
		for (int x = 0; x < nx; x++) {
			simd_double3 mirror = {6. + 9. * (x + .5) / nx, 6. + 7. * (y + .5) / ny, 17.};
			simd_double3 inner = mirror + sun * ((7. - mirror.z) / sun.z),
						 outer = mirror + sun * ((6. - mirror.z) / sun.z);
			if (inner.x < 8 || inner.x >= 12 || outer.x < 8 || outer.x >= 12 || inner.y < 11 || inner.y >= 13 ||
				outer.y < 11 || outer.y >= 13)
				continue;
			simd_double3 toMirror = mirror - receiver;
			double dist2 = simd_length_squared(toMirror);
			simd_double3 wi = toMirror / sqrt(dist2), v = -wi, h = simd_normalize(v + sun);
			double nv = -v.z, nh = -h.z, vh = simd_dot(v, h);
			double denom = 1. - nh * nh * (1. - alpha2);
			double distribution = alpha2 / (M_PI * denom * denom);
			double lambdaV = .5 * (sqrt(1. + alpha2 * (1. - nv * nv) / (nv * nv)) - 1.);
			double lambdaL = .5 * (sqrt(1. + alpha2 * (1. - nl * nl) / (nl * nl)) - 1.);
			double geometry = 1. / (1. + lambdaV + lambdaL);
			simd_double3 brdf =
				(fresnel0 + (1. - fresnel0) * pow(1. - vh, 5.)) * (distribution * geometry / (4. * nv * nl));
			result += .8 * solarRadiance * nl * brdf * (wi.z * nv / dist2) * (63. / (nx * ny));
		}
	return result;
}
static void checkSpecularRelay(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
							   GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	int n = gp->info[0];
	Window w = {.axis = 2, .outward = -1, .corner = {8, 11, 6}, .width = 4, .height = 2};
	windowWorld(cells, n, 0, true, w);
	for (int x = 8; x < 12; x++)
		for (int y = 11; y < 13; y++) {
			GiCell *air = cells + giIndex(x, y, 6, n);
			memset(air, 0, sizeof(*air));
			air->sky[0] = 1;
		}
	// White texel allows each face's average RGB to carry the known F0.
	GiDetail detail = {.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .mean = {1, 1, 1, 2}, .texture = {0, 1, 1, 0}};
	uint32_t words[] = {0xffffffff, 0, 4, 0xffff};
	check(mc_gi_details(g, &detail, 1, words, 4), "conductor material header");
	for (int x = 6; x < 15; x++)
		for (int y = 6; y < 13; y++) {
			GiCell *c = cells + giIndex(x, y, 17, n);
			c->faces[4][0] = .76;
			c->faces[4][1] = .26;
			c->faces[4][2] = .08;
			c->faces[4][3] = 2;
		}
	p.sun = (simd_float4){0};
	p.sky = (simd_float4){1, 1, 1, 0};
	p.control = (simd_uint4){8, 1, 0, 1};
	p.settings = (simd_float4){1, 1, 0, 0};
	p.conductor.x = 1;
	simd_double3 reference = {0};
	int count = 0;
	for (int y = s->h / 3; y < s->h * 2 / 3; y++)
		for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
			int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
			simd_float4 h = simd_mul(
				p.invViewProj, (simd_float4){(rx + .5f) / p.screen.x * 2 - 1, (ry + .5f) / p.screen.y * 2 - 1, z, 1});
			simd_float3 receiver = h.xyz / h.w - p.grid.xyz;
			receiver.z += .003f;
			reference += relayReference(__builtin_convertvector(receiver, simd_double3));
			count++;
		}
	reference /= count;
	for (int mode = getenv("GI_RELAY_SOLAR_ONLY") ? 1 : 0; mode < 2; mode++) {
		if (mode)
			for (int x = 8; x < 12; x++)
				for (int y = 11; y < 13; y++) {
					GiCell *c = cells + giIndex(x, y, 6, n);
					c->albedo[3] = 1;
					c->sky[0] = 0;
				}
		publish(g, cells, gp);
		simd_double3 sum = {0};
		int frames = mode ? 2 : 96;
		for (int j = 0; j < frames; j++) {
			p.control.z = j;
			p.control.w = j == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) > 0, "world-space specular relay");
			float *raw = pixels(enc, s->raw);
			for (int y = s->h / 3; y < s->h * 2 / 3; y++)
				for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
					float *v = raw + 4 * (x + y * s->w);
					sum += (simd_double3){v[0], v[1], v[2]};
				}
			free(raw);
		}
		sum /= count * frames;
		printf("CONDUCTOR RELAY shutter=%d rgb=%.8f,%.8f,%.8f virtual_image=%.8f,%.8f,%.8f\n", mode, sum.x, sum.y,
			   sum.z, reference.x, reference.y, reference.z);
		fflush(stdout);
		if (mode)
			check(simd_reduce_max(sum) < 1e-6, "shutter blocks specular relay");
		else
			check(reference.x > .0003 && simd_reduce_max(simd_abs(sum / reference - 1)) < .07,
				  "offscreen mirror energy matches virtual aperture including Fresnel tint");
	}
	// Verify a directional sun, which ordinary cosine paths cannot find after a delta mirror.
	p.lightDir.xyz = simd_normalize((simd_float3){0, .145f, -1});
	p.sky = (simd_float4){0};
	p.sun = (simd_float4){1.3, .9, .5, 0};
	simd_double3 solar = {0};
	simd_double3 d = __builtin_convertvector(p.lightDir.xyz, simd_double3);
	d.z = -d.z;
	for (int y = s->h / 3; y < s->h * 2 / 3; y++)
		for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
			int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
			simd_float4 h = simd_mul(
				p.invViewProj, (simd_float4){(rx + .5f) / p.screen.x * 2 - 1, (ry + .5f) / p.screen.y * 2 - 1, z, 1});
			simd_double3 q = __builtin_convertvector(h.xyz / h.w - p.grid.xyz, simd_double3);
			q.z += .003;
			simd_double3 a = q + d * ((27 - q.z) / d.z), b = q + d * ((28 - q.z) / d.z);
			if (a.x >= 8 && a.x < 12 && a.y >= 11 && a.y < 13 && b.x >= 8 && b.x < 12 && b.y >= 11 && b.y < 13) {
				simd_double3 f0 = {.76, .26, .08};
				solar +=
					.8 * d.z * __builtin_convertvector(p.sun.xyz, simd_double3) * (f0 + (1. - f0) * pow(1. - d.z, 5.));
			}
		}
	solar /= count;
	for (int shutter = 1; shutter >= 0; shutter--) {
		if (!shutter)
			for (int x = 8; x < 12; x++)
				for (int y = 11; y < 13; y++) {
					GiCell *c = cells + giIndex(x, y, 6, n);
					c->albedo[3] = 0;
					c->sky[0] = 1;
				}
		publish(g, cells, gp);
		p.control.z = 37;
		p.control.w = 1;
		check(g->current.relayedSun.z == 16, "only the minus-Z polished face can relay the directional source");
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) > 0, "directional mirror relay");
		float *raw = pixels(enc, s->raw);
		simd_double3 sum = {0};
		float peak = 0;
		unsigned lit = 0;
		for (int y = s->h / 3; y < s->h * 2 / 3; y++)
			for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
				float *v = raw + 4 * (x + y * s->w);
				sum += (simd_double3){v[0], v[1], v[2]};
				peak = fmax(peak, v[0]);
				lit += v[0] > .0001;
			}
		free(raw);
		sum /= count;
		printf("SOLAR PIXELS lit=%u count=%d peak=%.6f\n", lit, count, peak);
		printf("MIRROR SUN shutter=%d rgb=%.7f,%.7f,%.7f analytic=%.7f,%.7f,%.7f\n", shutter, sum.x, sum.y, sum.z,
			   solar.x, solar.y, solar.z);
		if (shutter)
			check(simd_reduce_max(sum) < 1e-6, "obstructed delta sun reflection is dark");
		else
			check(solar.x > .01 && simd_reduce_max(simd_abs(sum / solar - 1)) < .035,
				  "relayed directional sun includes receiver cosine and colored Fresnel");
	}

	if (getenv("GI_RELAY_SOLAR_ONLY"))
		return;
	for (int rough = 0; rough < 2; rough++) {
		unsigned smooth = rough ? 51 : 153; // physical alpha .64 and .16, respectively
		words[3] = 0xff00 | smooth;
		check(mc_gi_details(g, &detail, 1, words, 4), "rough conductor material upload");
		publish(g, cells, gp);
		check(g->current.relayedSun.z == 0, "rough conductors do not generate delta-sun connections");
		simd_double3 expected = {0}, measured = {0};
		for (int y = s->h / 3; y < s->h * 2 / 3; y++)
			for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
				int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
				simd_float4 h = simd_mul(p.invViewProj, (simd_float4){(rx + .5f) / p.screen.x * 2 - 1,
																	  (ry + .5f) / p.screen.y * 2 - 1, z, 1});
				simd_double3 q = __builtin_convertvector(h.xyz / h.w - p.grid.xyz, simd_double3);
				q.z += .003;
				expected +=
					roughSunReference(q, __builtin_convertvector(p.lightDir.xyz, simd_double3),
									  __builtin_convertvector(p.sun.xyz, simd_double3), pow(1. - smooth / 255., 2.));
			}
		expected /= count;
		const unsigned frames = 96;
		for (unsigned j = 0; j < frames; j++) {
			p.control.z = j;
			p.control.w = j == 0;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) > 0, "rough conductor direct sun");
			float *raw = pixels(enc, s->raw);
			for (int y = s->h / 3; y < s->h * 2 / 3; y++)
				for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
					float *v = raw + 4 * (x + y * s->w);
					measured += (simd_double3){v[0], v[1], v[2]};
				}
			free(raw);
		}
		measured /= frames * count;
		printf("ROUGH MIRROR SUN alpha=%.2f rgb=%.7f,%.7f,%.7f independent_quadrature=%.7f,%.7f,%.7f\n",
			   pow(1. - smooth / 255., 2.), measured.x, measured.y, measured.z, expected.x, expected.y, expected.z);
		check(simd_reduce_min(expected) > .0001 && simd_reduce_max(simd_abs(measured / expected - 1.)) < .055,
			  "offscreen rough GGX energy matches independent room quadrature");
	}
}

// A primary raster mirror sees a second ideal metal behind the eye. That metal
// reflects an area emitter on the front plane. Its delta sample has unit MIS weight.
static void checkMirrorChain(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
							 GiPixelParams p, GiCell *cells, GiParams *gp) {
	check(mc_gipixel_mirrors(s), "primary mirror kernel");
	int n = gp->info[0];
	memset(cells, 0, n * n * n * sizeof(*cells));
	GiDetail desc = {.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .mean = {1, 1, 1, 2}, .texture = {0, 1, 1, 0}};
	uint32_t words[] = {0xffffffff, 0, 4, 0xffff};
	check(mc_gi_details(g, &desc, 1, words, 4), "mirror chain material");
	for (int x = 0; x < n; x++)
		for (int y = 0; y < n; y++) {
			GiCell *mirror = cells + giIndex(x, y, 22, n), *front = cells + giIndex(x, y, 6, n);
			mirror->albedo[3] = front->albedo[3] = 1;
			mirror->faces[4][0] = .76;
			mirror->faces[4][1] = .26;
			mirror->faces[4][2] = .08;
			mirror->faces[4][3] = 2;
			if (x >= 5 && x < 16 && y >= 4 && y < 14) {
				front->emission[0] = 1.2;
				front->emission[1] = .7;
				front->emission[2] = .4;
			}
		}
	p.sun = p.sky = (simd_float4){0};
	p.lightDir.w = 1;
	p.conductor.x = 1;
	p.settings = (simd_float4){1, 0, 0, 2};
	p.control = (simd_uint4){1, 1, 0, 1};
	_Float16 guide[4] = {1, 1, 1, 0}, base[4] = {.25, .25, .25, .75}, env[4] = {.25, .25, .25, 0};
	uint16_t encoding = 0x6800 + (4u << 8) + 255;
	memcpy(guide + 3, &encoding, 2);
	for (unsigned shutter = 0; shutter < 2; shutter++) {
		if (shutter)
			for (int x = 0; x < n; x++)
				for (int y = 0; y < n; y++)
					cells[giIndex(x, y, 18, n)].albedo[3] = 1;
		publish(g, cells, gp);
		fill(enc, s->material, guide, 8);
		fill(enc, s->replaced, env, 8);
		fill(enc, scene, base, 8);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "primary and secondary mirror chain");
		float *image = pixels(enc, scene);
		float *center = image + 4 * ((scene.height / 2) * scene.width + scene.width / 2);
		simd_double3 got = {center[0], center[1], center[2]},
					 expected = (simd_double3){.76 * 1.2, .26 * .7, .08 * .4} * M_PI * 1.5;
		printf("TWO MIRRORS shutter=%u rgb=%.6f,%.6f,%.6f expected=%.6f,%.6f,%.6f\n", shutter, got.x, got.y, got.z,
			   expected.x, expected.y, expected.z);
		if (shutter)
			check(simd_reduce_max(got) < .0001, "black shutter blocks a two-mirror path");
		else
			check(simd_reduce_max(simd_abs(got / expected - 1.)) < .01,
				  "two mirrors preserve delta emitter-hit weight and tint");
		free(image);
	}
}
