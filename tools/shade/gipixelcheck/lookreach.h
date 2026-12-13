// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Placed light that reaches as far as the mod's own block light (mcopt.shade.ptgi.test.look.reach, GI_LOOK_REACH_ONLY;
// giReachGain in ptgi_emitters.metal, GiLampReach.java). The camera looks at the wall z = 6 (receiver at the view's middle:
// 10, 8.5, 7, facing +z). One lamp at a time is placed at a series of distances, in three shapes:
//   facing: a point lamp in front of the wall, the wall turned to it (the walls of a room);
//   grazing: a point lamp beside the wall half a block out, the wall seen edge-on (a floor round a torch on it);
//   glowstone: an emitting cube in front of the wall (a finite emitter: light samples and BSDF hits with MIS).
// Nothing else is in the scene but the wall, so the raw light at the receiver is the lamp's direct light. Each is traced
// with the switch at 0, 0.5 and 1 and set against the author's curve at the same distance, his F((level - d) / 15)
// (shadeDlCurve) times the torch colour, the light his terrain gives a face there. Checks:
//   - at every distance the light at 1 over the light at 0 is the gain this file computes on the CPU, line for line the
//     shader's at the middle texel (3%: the 4x4 texels read span a twelfth of a block): every estimator multiplies the
//     emission by the same gain;
//   - facing: at 1 the light is within 0.8 to 1.25 of his from 4 blocks to where his curve falls below the trace's own
//     (8.5 for a lantern, 7.5 for a torch; glowstone within 0.8 to 1.3, a cube's real light being a little above the
//     projected-area estimate), where at 0 a lantern's falls to under 0.6;
//   - grazing: at 1 at least three times the light at 0 from 3 to 8 blocks and never above 1.25 of his;
//   - where the trace's light is well above his curve (near a lamp: the gain exactly 1) the frames at 1 are those at 0 bit
//     for bit, and at strength 0 the frames are those without the nine floats (a strength of 0 with the rest set);
//   - a lamp on open ground (a floor round a torch or lantern): the floor's light read every half block from 0.5 to 10
//     blocks never rises with the distance at 0, 0.5 and 1 (no ring), nor does the CPU copy's for any level and strength;
//   - his cave look at full strength (every air cell without sky light): a torch facing the wall at 1 within 0.8 to 1.25
//     of his cave light, channel by channel (his tint and pool curve, GI_LOOK_REACH_CAVE from LookReach), 1.5 to 11.5 blocks.
// An emission-map surface (code 2) a few blocks off the wall: its frames at 1 are those at 0 bit for bit.
// Then a room 10 blocks long (walls .5, two bounces) with one lantern at its near end moved toward the far wall, at 0, 0.5
// and 1, the visible surface alone taking the gain and (look.reach.bounces) every vertex, against his curve: the light grows
// with the strength, and more with the bounces; and with three lanterns at 1 with the bounces, the many-light and
// paired-bounce estimators against plain sampling (four standard errors and 0.5%): the gain must not bias the resampling. GI_LOOK_REACH_HASH=1 instead prints a
// hash of the frames at strength 0, to compare against the shaders before the switch existed (run.sh does).
static const float lookReachDefaultCave[5] = {.76f, 1.20f, 1.42f, .40f, .12f}; // only if GI_LOOK_REACH_CAVE is unset
static float lookReachCurve(float b) {
	b = fmaxf(b, 1e-3f);
	float b3 = b * b * b, b9 = b3 * b3 * b3;
	return .76f * b9 + .24f * powf(b, 3.2f);
}
// giReachRatio: min(R, 12) rounded over 4 either side, then max(1, that) rounded over .25 either side
static float lookReachRatio(float ratio) {
	float x = ratio - 12 + 4;
	if (x > 0) ratio = x >= 8 ? 12 : ratio - x * x / 16;
	x = ratio - 1 + .25f;
	if (x <= 0) return 1;
	return x >= .5f ? ratio : 1 + x * x;
}
// giReachGain on the CPU for one channel's scalar (tint applied by the caller): receiver r with normal nrm, lamp centre c,
// q = (level / 15)^2, surface: an exposed cube (all six faces).
static float lookReachScalar(const float r[3], const float nrm[3], const float c[3], float q, bool surface, float strength,
                             float cave, float base, float linear, float *his) {
	float u[3] = {r[0] - c[0], r[1] - c[1], r[2] - c[2]};
	float d2 = u[0]*u[0] + u[1]*u[1] + u[2]*u[2], d = sqrtf(d2);
	for (int k = 0; k < 3; k++) u[k] /= d;
	float b = fminf(fmaxf((15 * sqrtf(q) - d) / 15, 0), 1);
	float F = lookReachCurve(b), pool = b*b*(base + (1 - base)*b*b*b) + linear*b*(1 - b);
	float target = F + cave * (fmaxf(F, pool) - F);
	*his = target;
	float facing = surface ? 1.5f * (fabsf(u[0]) + fabsf(u[1]) + fabsf(u[2])) : 1;
	float cosine = -(nrm[0]*u[0] + nrm[1]*u[1] + nrm[2]*u[2]);
	float traced = q * facing * fmaxf(cosine, .15f) / fmaxf(d2, .25f);
	float scalar = lookReachRatio(target / fmaxf(traced, 1e-20f));
	return 1 + strength * (scalar - 1);
}
static void lookReachParams(GiPixelParams *p, float strength, float unit, float cave, const float c[5], bool bounces) {
	float v[9] = {strength, unit, cave, c[4], c[0], c[1], c[2], c[3], bounces ? 1 : 0};
	for (int k = 0; k < 9; k++) p->moverBounds[k].w = v[k];
}
// Mean raw light (RGB) over the middle 4x4 texels, and an FNV hash of the whole raw frame into *hash.
static void lookReachRead(Enc *enc, GiPixel *s, double out[3], uint64_t *hash) {
	float *v = pixels(enc, s->raw);
	int w = s->w, h = s->h;
	out[0] = out[1] = out[2] = 0;
	for (int y = h/2 - 2; y < h/2 + 2; y++) for (int x = w/2 - 2; x < w/2 + 2; x++)
		for (int c = 0; c < 3; c++) out[c] += v[4*(x + y*w) + c] / 16.0;
	if (hash) {
		const unsigned char *bytes = (const unsigned char *)v;
		for (size_t i = 0; i < (size_t)w * h * 16; i++) *hash = (*hash ^ bytes[i]) * 1099511628211ull;
	}
	free(v);
}
static void lookReachTrace(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           unsigned frames, unsigned seed, double out[3], uint64_t *hash) {
	double sum[3] = {0};
	p.control = (simd_uint4){p.control.x, p.control.y, seed, 1};
	for (unsigned f = 0; f < frames; f++) {
		@autoreleasepool {
			p.control.z++;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "look reach resolve");
			double m[3];
			lookReachRead(enc, s, m, hash);
			for (int c = 0; c < 3; c++) sum[c] += m[c] / frames;
		}
	}
	for (int c = 0; c < 3; c++) out[c] = sum[c];
}
// The open scene: the wall z = 6 alone, the air with the given sky light (1: outdoors, 0: a cave).
static void lookReachOpen(GiCell *cells, int n, float sky) {
	memset(cells, 0, (size_t)n*n*n*sizeof(*cells));
	for (int z = 0; z < n; z++) for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
		GiCell *c = cells + giIndex(x, y, z, n);
		c->sky[0] = sky;
		if (z == 6) { c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f; c->albedo[3] = 1; }
	}
}
static void lookReachLamp(GiCell *cells, int n, int x, int y, int z, float q, bool solid) {
	GiCell *c = cells + giIndex(x, y, z, n);
	if (solid) { c->albedo[0] = c->albedo[1] = c->albedo[2] = .6f; c->albedo[3] = 1; }
	c->emission[0] = c->emission[1] = c->emission[2] = q; c->emission[3] = 1;
}
static void lookReachTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          GiCell *cells, GiParams *gp) {
	const int n = gp->info[0];
	const bool hashOnly = getenv("GI_LOOK_REACH_HASH") != NULL;
	float cave[5];
	memcpy(cave, lookReachDefaultCave, sizeof cave);
	if (getenv("GI_LOOK_REACH_CAVE"))
		check(sscanf(getenv("GI_LOOK_REACH_CAVE"), "%f %f %f %f %f", cave, cave+1, cave+2, cave+3, cave+4) == 5,
		      "GI_LOOK_REACH_CAVE holds the tint's three channels, the pool's base and its linear term");
	GiParams dark = *gp;
	for (int k = 0; k < 4; k++) dark.sun[k] = dark.sky[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.environment = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 0, 3};
	const float receiver[3] = {10, 8.5f, 7}, normal[3] = {0, 0, 1};
	const float strengths[3] = {0, .5f, 1};
	uint64_t hash = 1469598103934665603ull;
	// ---- direct light in the open: facing, grazing and glowstone, and the cave ----
	struct { const char *name; float q; bool solid, grazing, cave; int first, last; float lo, hi, from, to; } shapes[] = {
		{"facing lantern", 1, false, false, false, 0, 12, .8f, 1.25f, 4, 8.5f},
		{"facing torch", 14*14/225.f, false, false, false, 0, 12, .8f, 1.25f, 4, 7.5f},
		{"grazing torch", 14*14/225.f, false, true, false, 1, 12, 0, 1.25f, 3, 8},
		{"facing glowstone", 1, true, false, false, 1, 12, .8f, 1.3f, 3.5f, 8},
		{"cave facing torch", 14*14/225.f, false, false, true, 0, 12, .8f, 1.25f, 1.5f, 11.5f},
	};
	for (unsigned shape = 0; shape < sizeof shapes / sizeof shapes[0]; shape++) {
		const bool caveShape = shapes[shape].cave;
		if (hashOnly && caveShape) continue;
		double worstGain = 0, minToday = 1e9;
		for (int k = shapes[shape].first; k <= shapes[shape].last; k++) {
			lookReachOpen(cells, n, caveShape ? 0 : 1);
			int lx = shapes[shape].grazing ? 10 + k : 10, lz = shapes[shape].grazing ? 7 : 7 + k;
			lookReachLamp(cells, n, lx, 8, lz, shapes[shape].q, shapes[shape].solid);
			publish(g, cells, &dark);
			const float centre[3] = {lx + .5f, 8.5f, lz + .5f};
			double light[3][3];
			for (int i = 0; i < 3; i++) {
				lookReachParams(&p, strengths[i], 1, caveShape ? 1 : 0, cave, false);
				p.control.x = 4; p.control.y = 1;
				lookReachTrace(s, g, enc, scene, depth, p, 4, 51000 + 100 * k, light[i], i == 0 ? &hash : NULL);
				if (hashOnly) break;
			}
			if (hashOnly) {
				// the same frames with the nine floats all zero must hash alike (a strength of 0 with the rest set, above)
				lookReachParams(&p, 0, 0, 0, (const float[5]){0}, false);
				double zero[3]; uint64_t other = 1469598103934665603ull, mine = 1469598103934665603ull;
				lookReachTrace(s, g, enc, scene, depth, p, 4, 51000 + 100 * k, zero, &other);
				lookReachParams(&p, 0, 1, caveShape ? 1 : 0, cave, true);
				lookReachTrace(s, g, enc, scene, depth, p, 4, 51000 + 100 * k, zero, &mine);
				check(mine == other, "at strength 0 the nine floats change no frame");
				continue;
			}
			float his;
			float d = sqrtf((receiver[0]-centre[0])*(receiver[0]-centre[0]) + (receiver[1]-centre[1])*(receiver[1]-centre[1]) +
			                (receiver[2]-centre[2])*(receiver[2]-centre[2]));
			float gain1 = lookReachScalar(receiver, normal, centre, shapes[shape].q, shapes[shape].solid, 1, caveShape, cave[3], cave[4], &his);
			for (int c = 0; c < 3; c++) {
				if (!caveShape && c > 0) break; // white lamps: one channel tells
				float tint = caveShape ? cave[c] : 1;
				// raw = the material's .8 times the incident light; his = torch colour (1) x curve x tint
				double expected = .8 * his * tint;
				double r0 = light[0][c] / expected, rh = light[1][c] / expected, r1 = light[2][c] / expected;
				double want1 = tint * gain1, wantHalf = 1 + .5 * (tint * gain1 - 1);
				double got1 = light[2][c] / light[0][c], gotHalf = light[1][c] / light[0][c];
				printf("LOOK_REACH %-18s d=%5.2f ch=%d his=%.5f  traced/his s0=%6.3f s0.5=%6.3f s1=%6.3f  gain s1 %.3f (cpu %.3f) s0.5 %.3f (cpu %.3f)\n",
				       shapes[shape].name, d, c, his * tint, r0, rh, r1, got1, want1, gotHalf, wantHalf);
				worstGain = fmax(worstGain, fmax(fabs(got1 / want1 - 1), fabs(gotHalf / wantHalf - 1)));
				if (d >= shapes[shape].from && d <= shapes[shape].to) {
					check(r1 >= shapes[shape].lo && r1 <= shapes[shape].hi, "with the switch at 1 the lamp's light stays within the band round the author's");
					minToday = fmin(minToday, r0);
					if (shapes[shape].grazing) check(r1 >= 3 * r0, "on a floor seen at a grazing angle the switch at 1 gives three times today's light or more");
				}
				bool unchanged = !caveShape && gain1 == 1; // and so across the texels read (a tenth of a block either way); the cave tints
				for (int e = 0; e < 4 && unchanged; e++) {
					float shifted[3] = {receiver[0] + (e == 0 ? .1f : e == 1 ? -.1f : 0), receiver[1] + (e == 2 ? .1f : e == 3 ? -.1f : 0), receiver[2]}, unused;
					unchanged = lookReachScalar(shifted, normal, centre, shapes[shape].q, shapes[shape].solid, 1, caveShape, cave[3], cave[4], &unused) == 1;
				}
				if (unchanged) check(light[2][c] == light[0][c], "where the trace's light is above his curve (near a lamp) the switch changes nothing");
			}
		}
		if (hashOnly) continue;
		printf("LOOK_REACH %-18s largest gain difference against the CPU %.4f, least of today's ratio in the band %.3f\n",
		       shapes[shape].name, worstGain, minToday);
		check(worstGain < .03, "every estimator multiplies the lamp's light by the same gain (CPU mirror of giReachGain)");
		if (shape == 0) check(minToday < .6, "today a lantern's facing wall falls under 0.6 of the author's light between 4 and 8.5 blocks");
	}
	// ---- a lamp on open ground: the floor's light falls with the distance at every strength (no ring) ----
	// The CPU copy first, for every level, strength, lamp height and a facing or grazing floor, 0.1 to 20 blocks: the gained
	// direct light (the trace's times the gain) never rises with the distance.
	if (!hashOnly) {
		int rising = 0;
		const float heights[5] = {.1f, .3f, .5f, 1, 2}, nrm[3] = {0, 0, 1};
		for (int level = 1; level <= 15; level++) for (int si = 0; si <= 10; si++) for (int hi = 0; hi < 5; hi++)
			for (int facingFloor = 0; facingFloor < 2; facingFloor++) {
				float q = level * level / 225.f, last = INFINITY, his;
				for (int i = 2; i <= 400; i++) {
					float d = .05f * i, h = heights[hi];
					const float r[3] = {0, 0, 0};
					const float c[3] = {facingFloor ? 0 : d, 0, facingFloor ? d : h};
					float r2 = c[0]*c[0] + c[2]*c[2], cosine = c[2] / sqrtf(r2);
					float light = q * cosine / fmaxf(r2, .25f) * lookReachScalar(r, nrm, c, q, false, si / 10.f, 0, cave[3], cave[4], &his);
					if (light > last * (1 + 1e-5f)) { rising++; break; }
					last = light;
				}
			}
		printf("LOOK_REACH floor CPU copy: %d of %d level, strength, height and floor cases rise with the distance\n", rising, 15 * 11 * 5 * 2);
		check(rising == 0, "the CPU copy of the gained light never rises with the distance from a lamp");
	}
	// Then on the GPU: a torch and a lantern half a block in front of the wall (a floor round a lamp standing on it), the
	// floor's light read every half block from 0.5 to 10 blocks along the wall at the frame's middle row (the depth plane is
	// z = 7, the frame 9 w / 4 h blocks across either side of x = 10): the lamp at x = 9 for 0.5 to 4 blocks, at x = 3 beyond.
	// At strengths 0, 0.5 and 1 the light must not rise with the distance (2%: the direct light of one point lamp is nearly
	// noiseless). Before the gain was rounded it faded in from 2 to 4 blocks over a light falling as 1 / d^3: a ring.
	if (!hashOnly) {
		const float halfWidth = 9 * p.screen.x / (4 * p.screen.y);
		const struct { const char *name; float q; } lamps[2] = {{"torch", 14*14/225.f}, {"lantern", 1}};
		for (int lamp = 0; lamp < 2; lamp++) {
			double floorLight[3][20], at[20];
			for (int placement = 0; placement < 2; placement++) {
				const int lx = placement ? 3 : 9;
				const float cx = lx + .5f;
				lookReachOpen(cells, n, 1);
				lookReachLamp(cells, n, lx, 8, 7, lamps[lamp].q, false);
				publish(g, cells, &dark);
				for (int i = 0; i < 3; i++) {
					lookReachParams(&p, strengths[i], 1, 0, cave, false);
					double sum[20] = {0};
					const unsigned frames = 16;
					p.control = (simd_uint4){4, 1, 81000 + 1000 * lamp + 100 * placement, 1};
					for (unsigned f = 0; f < frames; f++) {
						@autoreleasepool {
							p.control.z++;
							check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "look reach floor resolve");
							float *v = pixels(enc, s->raw);
							for (int k = 0; k < 20; k++) {
								float d = .5f * (k + 1);
								if ((placement == 0) != (d <= 4)) continue;
								int x = (int)lroundf(((cx + d - 10) / halfWidth + 1) / 2 * s->w - .5f);
								at[k] = 10 + ((x + .5f) / s->w * 2 - 1) * halfWidth - cx;
								for (int y = s->h/2 - 2; y < s->h/2 + 2; y++) sum[k] += v[4*(x + y*s->w)] / (4.0 * frames);
							}
							free(v);
						}
					}
					for (int k = 0; k < 20; k++) if ((placement == 0) == (.5f * (k + 1) <= 4)) floorLight[i][k] = sum[k];
				}
			}
			for (int k = 0; k < 20; k++) {
				float his = lookReachCurve(fminf(fmaxf((15 * sqrtf(lamps[lamp].q) - sqrtf((float)(at[k]*at[k]) + .25f)) / 15, 0), 1));
				printf("LOOK_REACH floor %-7s d=%5.2f s0=%.5f s0.5=%.5f s1=%.5f  his=%.5f\n", lamps[lamp].name, at[k],
				       floorLight[0][k], floorLight[1][k], floorLight[2][k], .8 * his);
			}
			for (int i = 0; i < 3; i++) {
				double worst = 0;
				for (int k = 0; k + 1 < 20; k++) worst = fmax(worst, floorLight[i][k + 1] / floorLight[i][k] - 1);
				printf("LOOK_REACH floor %-7s strength %.1f largest rise from one half block to the next %+.3f\n", lamps[lamp].name, strengths[i], worst);
				check(worst <= .02, "on open ground the floor's light round a lamp never rises with the distance (no ring)");
			}
		}
	}
	// ---- an emission-map surface (code 2: a pack's map or a built-in mask) has no light level: the switch
	// leaves its light alone, however bright (its power saturates the level estimate) ----
	if (!hashOnly) {
		GiDetail detail = {.u = {1,0,0,0}, .v = {0,1,0,0}, .mean = {.5,.5,.5,0}, .texture = {0,4,4,17}};
		uint32_t texels[20];
		for (int i = 0; i < 16; i++) texels[i] = 0xffffffffu;
		for (int i = 16; i < 20; i++) texels[i] = 0x4040ffffu;
		check(mc_gi_details(g, &detail, 1, texels, 20), "look reach emission-map texture");
		for (int k = 3; k <= 7; k += 2) {
			lookReachOpen(cells, n, 1);
			GiCell *c = cells + giIndex(10, 8, 7 + k, n);
			c->albedo[0] = c->albedo[1] = c->albedo[2] = .6f; c->albedo[3] = 1; c->sky[3] = 1;
			c->emission[0] = c->emission[1] = c->emission[2] = 4; c->emission[3] = 2;
			c->faces[4][0] = c->faces[4][1] = c->faces[4][2] = .5f; c->faces[4][3] = 2;
			publish(g, cells, &dark);
			double light[2][3];
			for (int i = 0; i < 2; i++) {
				lookReachParams(&p, i ? 1 : 0, 1, 0, cave, false);
				p.control.x = 4; p.control.y = 1;
				lookReachTrace(s, g, enc, scene, depth, p, 4, 56000 + 100 * k, light[i], NULL);
			}
			printf("LOOK_REACH emission map d=%d light s0=%.6f s1=%.6f\n", k, light[0][0], light[1][0]);
			check(light[0][0] > 0 && light[1][0] == light[0][0], "an emission-map surface's light is unchanged by the reach strength");
		}
	}
	// ---- the room: 10 blocks long (z 7..16), 7 wide (x 7..13), 4 high (y 7..10), shell .5, dark ----
	memset(cells, 0, (size_t)n*n*n*sizeof(*cells));
	for (int z = 6; z <= 17; z++) for (int y = 6; y <= 11; y++) for (int x = 6; x <= 14; x++) {
		GiCell *c = cells + giIndex(x, y, z, n);
		bool shell = z == 6 || z == 17 || y == 6 || y == 11 || x == 6 || x == 14;
		if (shell) { c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f; c->albedo[3] = 1; }
	}
	GiCell *room = malloc((size_t)n*n*n*sizeof(*cells));
	memcpy(room, cells, (size_t)n*n*n*sizeof(*cells));
	for (int k = 9; k >= 1; k -= 2) {
		memcpy(cells, room, (size_t)n*n*n*sizeof(*cells));
		lookReachLamp(cells, n, 10, 7, 7 + k, 1, false);
		publish(g, cells, &dark);
		const float centre[3] = {10.5f, 7.5f, 7.5f + k};
		float his;
		(void)lookReachScalar(receiver, normal, centre, 1, false, 1, 0, cave[3], cave[4], &his);
		float d = sqrtf(.25f + 1 + (k + .5f)*(k + .5f));
		double light[5][3];
		for (int i = 0; i < 5; i++) {
			lookReachParams(&p, strengths[i < 3 ? i : i - 2], 1, 0, cave, i >= 3);
			p.control.x = 4; p.control.y = 2;
			lookReachTrace(s, g, enc, scene, depth, p, hashOnly ? 4 : 48, 61000 + 100 * k, light[i], i == 0 ? &hash : NULL);
			if (hashOnly) break;
		}
		if (hashOnly) continue;
		double expected = .8 * his;
		printf("LOOK_REACH room lantern d=%5.2f his=%.5f traced/his s0=%6.3f s0.5=%6.3f s1=%6.3f  with bounces s0.5=%6.3f s1=%6.3f\n", d, his,
		       light[0][0] / expected, light[1][0] / expected, light[2][0] / expected, light[3][0] / expected, light[4][0] / expected);
		check(light[2][0] >= light[1][0] * .98 && light[1][0] >= light[0][0] * .98, "in the room the light grows with the strength");
		check(light[4][0] >= light[2][0] * .98 && light[3][0] >= light[1][0] * .98, "with the bounces taking the gain the room's light grows more");
	}
	if (hashOnly) {
		free(room);
		printf("LOOK_REACH_HASH %016llx\n", (unsigned long long)hash);
		return;
	}
	// ---- three lanterns at 1: many lights and paired bounce lights against plain sampling ----
	memcpy(cells, room, (size_t)n*n*n*sizeof(*cells));
	lookReachLamp(cells, n, 8, 7, 16, 1, false);
	lookReachLamp(cells, n, 12, 9, 12, 1, false);
	lookReachLamp(cells, n, 9, 10, 9, 1, false);
	publish(g, cells, &dark);
	lookReachParams(&p, 1, 1, 0, cave, true);
	const uint32_t trials[3] = {0, GI_TRY_MANY_LIGHTS, GI_TRY_SECOND_PAIR};
	const char *names[3] = {"plain", "many lights", "paired bounce"};
	double mean[3], error[3];
	const unsigned frames = 160;
	giTrialsWithheld = GI_TRY_MANY_LIGHTS | GI_TRY_SECOND_PAIR;
	for (int t = 0; t < 3; t++) {
		double sum = 0, square = 0;
		p.control = (simd_uint4){1 | trials[t], 2, 71000, 1};
		for (unsigned f = 0; f < frames; f++) {
			@autoreleasepool {
				p.control.z++;
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "look reach estimators");
				p.control.w = 0;
				float *v = pixels(enc, s->raw);
				double region = 0;
				int counted = 0;
				for (int y = s->h/3; y < 2*s->h/3; y++) for (int x = s->w/3; x < 2*s->w/3; x++, counted++) region += v[4*(x + y*s->w) + 1];
				free(v);
				region /= counted;
				sum += region, square += region * region;
			}
		}
		mean[t] = sum / frames;
		error[t] = sqrt(fmax(square / frames - mean[t] * mean[t], 0) / (frames - 1));
	}
	giTrialsWithheld = 0;
	for (int t = 1; t < 3; t++) {
		double difference = mean[t] / mean[0] - 1, noise = sqrt(error[0]*error[0] + error[t]*error[t]) / mean[0];
		printf("LOOK_REACH estimators %-13s plain=%.6f this=%.6f difference=%+.4f standard_error=%.4f\n", names[t], mean[0], mean[t], difference, noise);
		check(fabs(difference) < 4 * noise + .005, "with the switch at 1 the many-light and paired-bounce estimators keep plain sampling's light");
	}
	free(room);
	printf("LOOK_REACH frames at strength 0 hash %016llx\n", (unsigned long long)hash);
}
