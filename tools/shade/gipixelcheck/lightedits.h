// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_LIGHT_EDITS=1 (check <shaders> 320 compute 2, GI_HEIGHT=200): lamps removed, placed and switched by a clock, with
// mcopt.shade.ptgi.test.lightEdits off and on (GI_TEST_LIGHT_EDITS).
//
// A lamp that goes, comes or switches changes no shape. The trace restarts a receiver on the frame that publishes it
// when an inverse-square bound of the change passes a tenth of that frame's one noisy sample, whatever stands between,
// and the lamp's cell counts as an edit that holds receivers within a few blocks at a short history. Farther off, where
// the lamp gave a tenth or a twentieth of the light, the history keeps that light for seconds. With the switch the
// compute filter answers instead: by the share of a receiver's settled light the change can account for, and only
// where the receiver sees the lamp (gi_filter_temporal's giLightEditHistory).
//
// The scene is dooredits.h's two rooms without the door: the view is the wall at z = 7 of the room x 6-17, a divider at
// x = 5 with a doorway parts it from a small room, and a pillar stands at x = 9, z = 8. Three lamps: one in the small
// room (seen from the wall only through the doorway), a steady one in the room in view, and a dimmer one at its far end
// that the cases switch. Over the same seeds as runs that stay in each state:
//   hidden   the small room's lamp goes: its light reaches the wall in view only round the doorway, off the small
//            room's walls, and changes some receivers by 5% to 25%. They must follow no later than without the
//            switch (each group's mean progress over frames 4 to 16 at most .05 behind): a lamp switched once keeps
//            the trace's restart. The history of receivers walled off from the lamp is printed (walled off: no sight
//            of the lamp's cell, nor of any point up to 5 blocks in front of the receiver that sees it; dense line
//            tests on the CPU), as is that of receivers whose light stays within 1%;
//   removed, placed   the switched lamp goes or comes: the receivers whose settled light differs by over 25% between
//            the two states reach 90% of the change, as a group, within GI_LIGHT_FRAMES (8) frames, and those whose
//            light differs by 5% to 25% within GI_LIGHT_PARTLY (30); the mean after settling equals the run that
//            started in the new state within 1.5%;
//   clock    the switched lamp toggles every GI_LIGHT_PERIOD (12) frames: the history age kept, against a run without
//            the clock, by receivers the lamp gives over 25% of their light, 5% to 25%, under 5%, and by those
//            walled off from it; and the flicker of those under 5%. Then the small room's lamp on the same clock:
//            the first toggle restarts the receivers walled off from it as any lamp switched once does, and none
//            after it may: at the end they have at least 90% of the history grown since (a clock withholds the
//            trace's restart);
//   held     with no edit the frames are the same bit for bit with the switch off and on.
// Each figure is printed for the switch off beside it. GI_LIGHT_SEEDS (3).
enum { LIGHT_SETTLE = 160, LIGHT_AFTER = 192, LIGHT_ROWS = 32 + LIGHT_AFTER, LIGHT_LAMPS = 3 };
static const struct { int cell[3]; float power; } lightLamps[LIGHT_LAMPS] = {{{3, 6, 12}, 1}, {{16, 8, 11}, .15f}, {{7, 10, 12}, 1}};
// lamps: bit 0 the small room's, bit 1 the switched one, bit 2 the steady one.
static void lightRoomScene(GiCell *cells, uint32_t n, unsigned lamps) {
	doorRoomScene(cells, n);
	for (uint32_t y = 5; y <= 6; y++) memset(cells + giIndex(5, y, 10, n), 0, sizeof(*cells));
	memset(cells[giIndex(3, 6, 12, n)].emission, 0, sizeof(cells->emission));
	memset(cells[giIndex(16, 10, 13, n)].emission, 0, sizeof(cells->emission));
	for (int k = 0; k < LIGHT_LAMPS; k++) {
		if (!(lamps >> k & 1)) continue;
		GiCell *c = cells + giIndex((uint32_t)lightLamps[k].cell[0], (uint32_t)lightLamps[k].cell[1], (uint32_t)lightLamps[k].cell[2], n);
		c->emission[0] = 6.27f * lightLamps[k].power; c->emission[1] = 3.75f * lightLamps[k].power; c->emission[2] = 1.5f * lightLamps[k].power;
	}
}
// Whether any of 27 points spread through the lamp's cell is in plain sight of the receiver.
static bool lightSeen(const GiCell *cells, uint32_t n, simd_float3 from, int lamp) {
	const simd_float3 low = {lightLamps[lamp].cell[0], lightLamps[lamp].cell[1], lightLamps[lamp].cell[2]};
	for (int k = 0; k < 27; k++) {
		simd_float3 to = low + (simd_float3){.1f + .4f * (k % 3), .1f + .4f * ((k / 3) % 3), .1f + .4f * (k / 9)}, d = to - from;
		float length = simd_length(d);
		bool blocked = false;
		for (float t = 0; t < length && !blocked; t += .02f) blocked = doorSolid(cells, n, from + d * (t / length));
		if (!blocked) return true;
	}
	return false;
}
// Whether the lamp's light reaches the receiver directly or off a surface in front of it: the receiver sees the lamp's
// cell, or sees a point up to 5 blocks out (along the wall's normal or tilted 45 degrees to any side) that sees it.
// A receiver that fails this is walled off from the lamp.
static bool lightReached(const GiCell *cells, uint32_t n, simd_float3 from, int lamp) {
	if (lightSeen(cells, n, from, lamp)) return true;
	const simd_float3 low = {lightLamps[lamp].cell[0], lightLamps[lamp].cell[1], lightLamps[lamp].cell[2]};
	for (int dy = -1; dy <= 1; dy++)
		for (int dx = -1; dx <= 1; dx++) {
			simd_float3 direction = simd_normalize((simd_float3){dx, dy, 1});
			for (float t = .05f; t <= 5; t += .05f) {
				simd_float3 at = from + direction * t;
				if (doorSolid(cells, n, at)) break;
				if (fmodf(t + .001f, .5f) > .01f) continue;
				for (int k = 0; k < 8; k++) {
					simd_float3 to = low + (simd_float3){.2f + .6f * (k & 1), .2f + .6f * (k >> 1 & 1), .2f + .6f * (k >> 2)}, d = to - at;
					float length = simd_length(d);
					bool blocked = false;
					for (float u = 0; u < length && !blocked; u += .05f) blocked = doorSolid(cells, n, at + d * (u / length));
					if (!blocked) return true;
				}
			}
		}
	return false;
}
// One run: settles with the lamps of `before`; from LIGHT_SETTLE on it shows `after`, or with a period alternates between
// `after` and `before` every `period` frames. Keeps each frame's filtered luminance and history age from 32 frames
// before the first edit.
static void lightRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, simd_float4x4 base,
                     GiCell *cells, GiParams *world, uint32_t seed, uint32_t control, unsigned before, unsigned after, int period,
                     float *luma, float *age) {
	const uint32_t texels = s->w * s->h, n = world->info[0];
	unsigned state = before;
	lightRoomScene(cells, n, state);
	publish(g, cells, world);
	p.control = (simd_uint4){control, 2, seed, 1};
	for (int f = 0; f < LIGHT_SETTLE + LIGHT_AFTER; f++) @autoreleasepool {
		unsigned want = f < LIGHT_SETTLE ? before : period && ((f - LIGHT_SETTLE) / period) % 2 ? before : after;
		if (want != state) {
			state = want;
			lightRoomScene(cells, n, state);
			publish(g, cells, world);
		}
		p.control.z++;
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "light edit resolve");
		p.control.w = 0;
		if (f < LIGHT_SETTLE - 32) {
			finish(enc);
			continue;
		}
		float *filtered = pixels(enc, s->output), *history = pixels(enc, s->filter.color[s->filter.read]);
		size_t row = (size_t)(f - (LIGHT_SETTLE - 32)) * texels;
		for (uint32_t i = 0; i < texels; i++) {
			luma[row + i] = filtered[4 * i + 3] > 0 ? steadyLuma(filtered + 4 * i) : 0;
			age[row + i] = history[4 * i + 3];
		}
		free(filtered);
		free(history);
	}
}
// The mean of a run's rows [first, last) per texel.
static void lightMean(const float *rows, uint32_t texels, int first, int last, double *out) {
	memset(out, 0, texels * sizeof(double));
	for (int r = first; r < last; r++)
		for (uint32_t i = 0; i < texels; i++) out[i] += rows[(size_t)r * texels + i] / (last - first);
}
static int lightReach(const double *progress) {
	for (int f = 0; f + 3 < LIGHT_AFTER; f++)
		if (progress[f] >= .9 && progress[f + 1] >= .9 && progress[f + 2] >= .9 && progress[f + 3] >= .9) return f + 1;
	return -1;
}
static void lightEdits(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                       GiParams *gp) {
	const uint32_t side = gp->info[0], texels = s->w * s->h;
	const int seeds = getenv("GI_LIGHT_SEEDS") ? atoi(getenv("GI_LIGHT_SEEDS")) : 3;
	const int limit = getenv("GI_LIGHT_FRAMES") ? atoi(getenv("GI_LIGHT_FRAMES")) : 8;
	const int partlyLimit = getenv("GI_LIGHT_PARTLY") ? atoi(getenv("GI_LIGHT_PARTLY")) : 30;
	const int period = getenv("GI_LIGHT_PERIOD") ? atoi(getenv("GI_LIGHT_PERIOD")) : 12;
	check(seeds >= 1 && seeds <= 8 && period >= 1, "light edit seeds and period");
	giTrialsWithheld = 0;
	const simd_float4x4 base = p.projection;
	GiParams world = *gp;
	for (unsigned k = 0; k < 4; k++) world.sun[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 2, 3};
	// Each traced texel's receiver on the wall, as check.m's flat depth puts it, and which lamps reach it.
	lightRoomScene(cells, side, 7);
	const float near = .1f, far = 100, z = (near * far / (far - near)) / 9 - near / (far - near);
	uint8_t *seen = calloc(texels, 1);
	for (uint32_t i = 0; i < texels; i++) {
		int x = i % s->w, y = i / s->w;
		float rx = (int)((x + .5f) * p.screen.x / s->w), ry = (int)((y + .5f) * p.screen.y / s->h);
		simd_float4 h = simd_mul(p.invViewProj, (simd_float4){(rx + .5f) / p.screen.x * 2 - 1, (ry + .5f) / p.screen.y * 2 - 1, z, 1});
		simd_float3 receiver = h.xyz / h.w - p.grid.xyz;
		receiver.z += .02f;
		for (int k = 0; k < LIGHT_LAMPS; k++) seen[i] |= lightReached(cells, side, receiver, k) << k;
	}
	const size_t kept = (size_t)LIGHT_ROWS * texels;
	float *luma = calloc(kept, sizeof(float)), *age = calloc(kept, sizeof(float));
	float *heldLuma = calloc(kept, sizeof(float)), *heldAge = calloc(kept, sizeof(float));
	// Steady runs in the three states the cases move between: all lamps, without the switched one, without the small room's.
	static const unsigned states[3] = {7, 5, 6};
	double *ref[3], *steadyAge[3], *steadyFirst[3], *steadyFlicker = calloc(texels, sizeof(double));
	for (int k = 0; k < 3; k++)
		ref[k] = calloc(texels, sizeof(double)), steadyAge[k] = calloc(texels, sizeof(double)), steadyFirst[k] = calloc(texels, sizeof(double));
	// before, after: indices into states.
	static const struct { const char *name; int before, after, lamp; } cases[3] = {
	    {"hidden", 0, 2, 0}, {"removed", 0, 1, 1}, {"placed", 1, 0, 1}};
	enum { CLASSES = 4 }; // by the lamp's part in the settled light: over 25%, 5% to 25%, under 5%; and the walled off
	static const char *classNames[CLASSES] = {"over 25%", "5-25%", "under 5%", "walled off"};
	double progress[3][2][2][LIGHT_AFTER] = {{{{0}}}}, hiddenAge[3][2] = {{0}}, hiddenSteady[3] = {0}, settled[3][2] = {{0}}, settledRef[3] = {0};
	double error[3][2][5] = {{{0}}}, firstAge[3][2][2] = {{{0}}}, sameAge[3][2] = {{0}}, sameSteady[3] = {0};
	unsigned sameCount[3] = {0};
	static const int errorFrames[5] = {1, 4, 8, 16, 32};
	double clockAge[2][CLASSES] = {{0}}, clockSteady[CLASSES] = {0}, clockFlicker[2] = {0}, clockFlickerSteady = 0;
	double wallAge[2] = {0};
	const double wallSteady = LIGHT_AFTER - 32; // the history a receiver restarted by the first toggle has by then, at least
	unsigned groupCount[3][3] = {{0}}, classCount[CLASSES] = {0}, wallCount = 0;
	bool identical = true;
	for (int seed = 0; seed < seeds; seed++) {
		uint32_t first = 760000u + 7919u * (uint32_t)seed;
		for (int k = 0; k < 3; k++) {
			lightRun(s, g, enc, scene, depth, p, base, cells, &world, first, GI_TEST_LIGHT_EDITS, states[k], states[k], 0, luma, age);
			lightMean(luma, texels, LIGHT_ROWS - 128, LIGHT_ROWS, ref[k]);
			lightMean(age, texels, 32, LIGHT_ROWS, steadyAge[k]);
			lightMean(age, texels, 32, 56, steadyFirst[k]);
			if (k) continue;
			// Held: the same run without the switch is the same bit for bit.
			lightRun(s, g, enc, scene, depth, p, base, cells, &world, first, 0, states[0], states[0], 0, heldLuma, heldAge);
			identical = identical && !memcmp(luma, heldLuma, kept * sizeof(float)) && !memcmp(age, heldAge, kept * sizeof(float));
			// The flicker of a texel that nothing changes: the spread of its frames about their mean, over the mean.
			for (uint32_t i = 0; i < texels; i++) {
				double m = 0, v = 0;
				for (int r = 32; r < LIGHT_ROWS; r++) m += luma[(size_t)r * texels + i] / LIGHT_AFTER;
				for (int r = 32; r < LIGHT_ROWS; r++) v += pow(luma[(size_t)r * texels + i] - m, 2) / LIGHT_AFTER;
				steadyFlicker[i] = m > 0 ? sqrt(v) / m : 0;
			}
		}
		for (int c = 0; c < 3; c++) {
			const double *a = ref[cases[c].before], *b = ref[cases[c].after];
			double level = 0;
			for (uint32_t i = 0; i < texels; i++) level += b[i] / texels;
			for (int on = 0; on < 2; on++) {
				lightRun(s, g, enc, scene, depth, p, base, cells, &world, first, on ? GI_TEST_LIGHT_EDITS : 0, states[cases[c].before],
				         states[cases[c].after], 0, luma, age);
				// Groups by how much the settled light differs: 0 over 25%, 1 between 5% and 25%.
				for (int group = 0; group < 2; group++) {
					double from = 0, to = 0, history = 0;
					unsigned count = 0;
					for (uint32_t i = 0; i < texels; i++) {
						double change = fabs(a[i] - b[i]) / fmax(fmax(a[i], b[i]), 1e-12);
						if (a[i] <= 0 || (group ? change <= .05 || change > .25 : change <= .25)) continue;
						from += a[i], to += b[i], history += age[(size_t)32 * texels + i], count++;
					}
					firstAge[c][on][group] += history / fmax(count, 1) / seeds;
					if (!seed && !on) groupCount[c][group] = count;
					for (int f = 0; f < LIGHT_AFTER && count; f++) {
						double m = 0;
						for (uint32_t i = 0; i < texels; i++) {
							double change = fabs(a[i] - b[i]) / fmax(fmax(a[i], b[i]), 1e-12);
							if (a[i] <= 0 || (group ? change <= .05 || change > .25 : change <= .25)) continue;
							m += luma[(size_t)(32 + f) * texels + i];
						}
						progress[c][on][group][f] += (m - from) / (to - from) / seeds;
					}
				}
				// Receivers walled off from the lamp: their history age over the 24 frames from the edit.
				double sum = 0, steady = 0, count = 0;
				for (uint32_t i = 0; i < texels; i++) {
					if (seen[i] >> cases[c].lamp & 1 || a[i] <= 0) continue;
					for (int f = 0; f < 24; f++) sum += age[(size_t)(32 + f) * texels + i];
					steady += 24 * steadyFirst[cases[c].before][i], count += 24;
				}
				hiddenAge[c][on] += sum / fmax(count, 1) / seeds;
				if (!on) hiddenSteady[c] += steady / fmax(count, 1) / seeds, groupCount[c][2] = (unsigned)(count / 24);
				// Receivers whose settled light the edit leaves within 1%, wherever they are: the same age.
				sum = steady = count = 0;
				for (uint32_t i = 0; i < texels; i++) {
					if (a[i] <= 0 || fabs(a[i] - b[i]) > .01 * fmax(a[i], b[i])) continue;
					for (int f = 0; f < 24; f++) sum += age[(size_t)(32 + f) * texels + i];
					steady += 24 * steadyFirst[cases[c].before][i], count += 24;
				}
				sameAge[c][on] += sum / fmax(count, 1) / seeds;
				if (!on) sameSteady[c] += steady / fmax(count, 1) / seeds, sameCount[c] = (unsigned)(count / 24);
				// Single frames against the settled new state, over all receivers, in units of its mean level.
				for (int k = 0; k < 5; k++) {
					double e = 0;
					for (uint32_t i = 0; i < texels; i++) e += pow(luma[(size_t)(31 + errorFrames[k]) * texels + i] - b[i], 2) / texels;
					error[c][on][k] += sqrt(e) / level / seeds;
				}
				double m = 0;
				for (int r = LIGHT_ROWS - 64; r < LIGHT_ROWS; r++)
					for (uint32_t i = 0; i < texels; i++) m += luma[(size_t)r * texels + i];
				settled[c][on] += m / seeds;
			}
			for (uint32_t i = 0; i < texels; i++) settledRef[c] += 64 * b[i] / seeds;
		}
		// The clock: the switched lamp toggles every `period` frames. Classes by its part in the light with all lamps.
		const double *all = ref[0], *without = ref[1];
		for (int on = 0; on < 2; on++) {
			lightRun(s, g, enc, scene, depth, p, base, cells, &world, first, on ? GI_TEST_LIGHT_EDITS : 0, states[0], states[1], period, luma, age);
			double sum[CLASSES] = {0}, steady[CLASSES] = {0}, count[CLASSES] = {0}, flicker = 0, flickerSteady = 0;
			for (uint32_t i = 0; i < texels; i++) {
				if (all[i] <= 0) continue;
				double part = fabs(all[i] - without[i]) / all[i];
				int kind = !(seen[i] >> 1 & 1) ? 3 : part > .25 ? 0 : part > .05 ? 1 : 2;
				double m = 0, v = 0;
				for (int r = 56; r < LIGHT_ROWS; r++) sum[kind] += age[(size_t)r * texels + i], m += luma[(size_t)r * texels + i] / (LIGHT_ROWS - 56);
				for (int r = 56; r < LIGHT_ROWS; r++) v += pow(luma[(size_t)r * texels + i] - m, 2) / (LIGHT_ROWS - 56);
				steady[kind] += (LIGHT_ROWS - 56) * steadyAge[0][i], count[kind] += LIGHT_ROWS - 56;
				if (kind == 2) flicker += m > 0 ? sqrt(v) / m : 0, flickerSteady += steadyFlicker[i];
			}
			for (int k = 0; k < CLASSES; k++) {
				clockAge[on][k] += sum[k] / fmax(count[k], 1) / seeds;
				if (!on) clockSteady[k] += steady[k] / fmax(count[k], 1) / seeds, classCount[k] = (unsigned)(count[k] / (LIGHT_ROWS - 56));
			}
			clockFlicker[on] += flicker / fmax(classCount[2], 1) / seeds;
			if (!on) clockFlickerSteady += flickerSteady / fmax(classCount[2], 1) / seeds;
			// The small room's lamp on the same clock: the receivers walled off from it, over the run's last 32 frames.
			// The first toggle is a lamp switched once and restarts them with the trace; the later ones must not.
			lightRun(s, g, enc, scene, depth, p, base, cells, &world, first, on ? GI_TEST_LIGHT_EDITS : 0, states[0], states[2], period, luma, age);
			double walled = 0, walls = 0;
			for (uint32_t i = 0; i < texels; i++) {
				if (seen[i] & 1 || all[i] <= 0) continue;
				for (int r = LIGHT_ROWS - 32; r < LIGHT_ROWS; r++) walled += age[(size_t)r * texels + i];
				walls += 32;
			}
			wallAge[on] += walled / fmax(walls, 1) / seeds;
			if (!on) wallCount = (unsigned)(walls / 32);
		}
	}
	bool ok = identical;
	printf("LIGHT held: with no edit the frames with the switch are %s | %s\n", identical ? "the same bit for bit" : "different", identical ? "ok" : "FAIL");
	for (int c = 0; c < 3; c++) {
		int reach[2][2];
		for (int on = 0; on < 2; on++)
			for (int group = 0; group < 2; group++) reach[on][group] = lightReach(progress[c][on][group]);
		for (int on = 0; on < 2; on++) {
			printf("LIGHT %-7s %-3s 90%% of the change after %d frames where the light differs by over 25%% (%u texels; 1, 4, 8, 16 frames: %.2f %.2f %.2f %.2f; history on"
			       " the first %.1f), after %d where by 5-25%% (%u; %.2f %.2f %.2f %.2f; %.1f) | error at 1, 4, 8, 16, 32 frames %.3f %.3f %.3f %.3f %.3f | walled off (%u) age %.1f,"
			       " without the edit %.1f | settled %.4f\n",
			       cases[c].name, on ? "on" : "off", reach[on][0], groupCount[c][0], progress[c][on][0][0], progress[c][on][0][3], progress[c][on][0][7],
			       progress[c][on][0][15], firstAge[c][on][0], reach[on][1], groupCount[c][1], progress[c][on][1][0], progress[c][on][1][3],
			       progress[c][on][1][7], progress[c][on][1][15], firstAge[c][on][1], error[c][on][0], error[c][on][1], error[c][on][2], error[c][on][3], error[c][on][4], groupCount[c][2],
			       hiddenAge[c][on], hiddenSteady[c], settled[c][on] / settledRef[c]);
		}
		printf("LIGHT %-7s light within 1%% of before (%u texels): history age %.1f with the switch, %.1f without, %.1f with no edit\n", cases[c].name,
		       sameCount[c], sameAge[c][1], sameAge[c][0], sameSteady[c]);
		// Never slower than without the switch: each group's mean progress over frames 4 to 16.
		bool never = true;
		for (int group = 0; group < 2; group++) {
			double with = 0, without = 0;
			for (int f = 3; f < 16; f++) with += progress[c][1][group][f] / 13, without += progress[c][0][group][f] / 13;
			bool fine = groupCount[c][group] < texels / 100 || with >= fmin(without, 1) - .05;
			printf("LIGHT %-7s %s: mean progress over frames 4 to 16 %.2f with the switch, %.2f without | %s\n", cases[c].name,
			       group ? "5-25%" : "over 25%", with, without, fine ? "ok" : "FAIL slower than without the switch");
			never = never && fine;
		}
		ok = ok && never;
		bool keeps = true;
		bool prompt = groupCount[c][0] < texels / 100 || (reach[1][0] > 0 && reach[1][0] <= limit);
		// The hidden lamp's light reaches the wall in view only off the doorway's surroundings: that follows slowly.
		bool follows = !c || groupCount[c][1] < texels / 100 || (reach[1][1] > 0 && reach[1][1] <= partlyLimit);
		bool same = fabs(settled[c][1] / settledRef[c] - 1) <= .015;
		bool enough = c ? groupCount[c][0] >= texels / 100 && groupCount[c][1] >= texels / 100 : groupCount[c][2] >= texels / 50;
		printf("LIGHT %-7s never slower than without the switch %s, over 25%% within %d frames %s, 5-25%% within %d %s, settled mean %s%s\n", cases[c].name,
		       never ? "ok" : "FAIL", limit, prompt ? "ok" : "FAIL", partlyLimit, !c ? "not asked" : follows ? "ok" : "FAIL", same ? "ok" : "FAIL",
		       enough ? "" : " | FAIL too few receivers in a group");
		ok = ok && keeps && prompt && follows && same && enough;
	}
	for (int on = 0; on < 2; on++) {
		printf("LIGHT clock   %-3s every %d frames, history age kept (of a run without the clock):", on ? "on" : "off", period);
		for (int k = 0; k < CLASSES; k++) printf(" %s (%u) %.1f of %.1f%s", classNames[k], classCount[k], clockAge[on][k], clockSteady[k], k < CLASSES - 1 ? "," : "");
		printf(" | flicker under 5%%: %.4f, without the clock %.4f\n", clockFlicker[on], clockFlickerSteady);
	}
	// The light memory trial (GI_TRY 1, control bit 24) needs every edit in the trace, so a clock's restart is not withheld
	// under it (PTGI_ISOLATION.md): the walled-off receivers then restart with the switch as without it.
	bool memory = ((giTrials() & ~giTrialsWithheld) & (1u << 24)) != 0;
	bool clock = wallCount >= texels / 50 &&
	             (memory ? fabs(wallAge[1] - wallAge[0]) <= .1 * fmax(wallAge[0], 1) : wallAge[1] >= .9 * wallSteady);
	printf("LIGHT clock   the small room's lamp every %d frames: walled off (%u) have a history of %.1f frames at the end with the switch (of the %.0f"
	       " since the first toggle), %.1f without%s | %s\n", period, wallCount, wallAge[1], wallSteady, wallAge[0],
	       memory ? " (light memory trial on: the trace keeps the clock's restart, as without the switch)" : "", clock ? "ok" : "FAIL");
	ok = ok && clock;
	free(luma); free(age); free(heldLuma); free(heldAge); free(seen); free(steadyFlicker);
	for (int k = 0; k < 3; k++) free(ref[k]), free(steadyAge[k]), free(steadyFirst[k]);
	printf("%s light edits\n", ok ? "PASS" : "FAIL");
	check(ok, "a lamp's light arrives and leaves promptly, and receivers walled off from it keep their history");
}
