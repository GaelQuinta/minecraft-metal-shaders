// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_DOOR_EDITS=1 (check <shaders> 320 compute 2, GI_HEIGHT=200): a door turning in a doorway between a lit room and a darker one.
//
// A door, trapdoor or fence gate changes only its own cell's shape boxes, yet a shape change used to mark its whole 16-block
// section as edited, and every receiver within 12 blocks of that then kept no history for 16 frames (gi_pixel_trace's
// reactivity), so the settled light on the walls around a door restarted each time it turned. Now only the cells whose
// boxes changed are the edit, and the compute filter shortens the history (GI_EDIT_HISTORY) only of receivers that see them.
//
// The view is the fixture's wall at z = 7. A divider at x = 5 parts a small room with a torch (x 3-4) from the room in view
// (x 6-17, one dim torch), joined by a doorway at x = 5, z = 10, two cells high, holding a thin door panel: closed across
// the doorway, open along its side. A pillar at x = 9, z = 8 hides part of the wall from the doorway. The door is published
// as shape boxes, as ShadeChunkGi does. Over the same seeds as runs started in each door state:
//   hidden: receivers within 12 blocks of the door that see no part of it (a dense line test on the CPU) keep their history
//           age through the edit (at least 90% of a run without it);
//   changed: the receivers whose settled light differs by over 25% between the two states reach 90% of the change, as a
//           group, within GI_DOOR_FRAMES (24) frames of the publication: before the edit's mark expires. A history of 6
//           frames reaches 90% of a step after 13 frames; measured over 6 seeds it is 16 to 19 frames with any test switch
//           (GI_TRY 0, 1, 8, 105), as the mark fades from frame 16 on;
//   settled: the mean over the wall after settling equals a run that started open, within 1.5%.
// GI_DOOR_HASH=1 prints a hash of the frames of each seed. It prints the frames to 90% and the error right after the edit (relative RMS against the settled open image over the
// first 24 frames, at receivers that see the door but whose light barely changes) beside a run without the edit.
static void doorRoomScene(GiCell *cells, uint32_t n) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (uint32_t z = 0; z < n; z++)
		for (uint32_t y = 0; y < n; y++)
			for (uint32_t x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				bool doorway = x == 5 && z == 10 && (y == 5 || y == 6);
				bool solid = y <= 4 || y >= 12 || z <= 6 || z >= 14 || x <= 2 || x >= 18 || (x == 5 && !doorway) ||
				             (x == 9 && z == 8 && y >= 5 && y <= 11);
				if (solid) {
					for (int k = 0; k < 3; k++) c->albedo[k] = .6f;
					c->albedo[3] = 1;
				} else if (doorway) {
					c->albedo[0] = .6f; c->albedo[1] = .45f; c->albedo[2] = .3f;
					c->albedo[3] = 2; // a shaped cell: its geometry comes from the boxes
				}
			}
	GiCell *lit = cells + giIndex(3, 6, 12, n), *dim = cells + giIndex(16, 10, 13, n);
	lit->emission[0] = 6.27f; lit->emission[1] = 3.75f; lit->emission[2] = 1.5f;
	dim->emission[0] = .42f; dim->emission[1] = .25f; dim->emission[2] = .1f;
}
static bool doorSolid(const GiCell *cells, uint32_t n, simd_float3 q) {
	if (q.x < 0 || q.y < 0 || q.z < 0 || q.x >= n || q.y >= n || q.z >= n) return false;
	return cells[giIndex((uint32_t)q.x, (uint32_t)q.y, (uint32_t)q.z, n)].albedo[3] == 1;
}
// Whether any of 27 points spread through the doorway's cells is in plain sight of the receiver.
static bool doorSeen(const GiCell *cells, uint32_t n, simd_float3 from) {
	const simd_float3 low = {5, 5, 10}, size = {1, 2, 1};
	for (int k = 0; k < 27; k++) {
		simd_float3 f = {.1f + .4f * (k % 3), .1f + .4f * ((k / 3) % 3), .1f + .4f * (k / 9)};
		simd_float3 to = low + f * size, d = to - from;
		float length = simd_length(d);
		bool blocked = false;
		for (float t = 0; t < length && !blocked; t += .02f) blocked = doorSolid(cells, n, from + d * (t / length));
		if (!blocked) return true;
	}
	return false;
}
// Publishes the cells with the door's two cells as shape boxes (section-local, minimum.w their cell in the section).
static void doorPublish(GiState *g, const GiCell *cells, const GiParams *params, bool open) {
	int n = params->info[0];
	GiCell *section = malloc(4096 * sizeof(*section));
	check(section != NULL, "door section allocation");
	for (int z = 0; z < n; z += 16)
		for (int y = 0; y < n; y += 16)
			for (int x = 0; x < n; x += 16) {
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						memcpy(section + giIndex(0, dy, dz, 16), cells + giIndex(x, y + dy, z + dz, n), 16 * sizeof(*section));
				GiBox boxes[2];
				int count = 0;
				if (x == 0 && y == 0 && z == 0)
					for (int k = 0; k < 2; k++) {
						float cy = 5 + k, cell = 5 + 16 * (cy + 16 * 10);
						boxes[count++] = open ? (GiBox){{5, cy, 10, cell}, {6, cy + 1, 10.1875f, 0}}
						                      : (GiBox){{5, cy, 10, cell}, {5.1875f, cy + 1, 11, 0}};
					}
				check(mc_gi_chunk_put_models(g, x / 16, y / 16, z / 16, section, count ? boxes : NULL, count, NULL, 0) > 0, "door chunk upload");
			}
	free(section);
	check(mc_gi_chunks_submit(g, params) == 1, "build the door scene");
	int status = 0;
	for (int i = 0; i < 10000 && status == 0; i++) {
		status = mc_gi_poll_publish(g, 1);
		if (!status) usleep(1000);
	}
	check(status == 1, "door scene publication");
}
enum { DOOR_SETTLE = 160, DOOR_AFTER = 192 };
// One run: settles in `open`, turns the door at DOOR_SETTLE when `turn`, and keeps each frame's filtered luminance and history age.
static void doorRun(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, simd_float4x4 base,
                    GiCell *cells, GiParams *world, uint32_t seed, bool open, bool turn, float *luma, float *age) {
	const uint32_t texels = s->w * s->h;
	doorPublish(g, cells, world, open);
	p.control = (simd_uint4){0, 2, seed, 1};
	for (int f = 0; f < DOOR_SETTLE + DOOR_AFTER; f++) @autoreleasepool {
		if (turn && f == DOOR_SETTLE) doorPublish(g, cells, world, !open);
		p.control.z++;
		fixtureJitter(&p, base, (unsigned)f, 32, s->renderW, s->renderH);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "door resolve");
		p.control.w = 0;
		if (f < DOOR_SETTLE - 32) continue;
		float *filtered = pixels(enc, s->output), *history = pixels(enc, s->filter.color[s->filter.read]);
		size_t row = (size_t)(f - (DOOR_SETTLE - 32)) * texels;
		for (uint32_t i = 0; i < texels; i++) {
			luma[row + i] = filtered[4 * i + 3] > 0 ? steadyLuma(filtered + 4 * i) : 0;
			age[row + i] = history[4 * i + 3];
		}
		free(filtered);
		free(history);
	}
}
static void doorEdits(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                      GiParams *gp) {
	const uint32_t side = gp->info[0], texels = s->w * s->h;
	const int seeds = getenv("GI_DOOR_SEEDS") ? atoi(getenv("GI_DOOR_SEEDS")) : 4;
	const int limit = getenv("GI_DOOR_FRAMES") ? atoi(getenv("GI_DOOR_FRAMES")) : 24;
	check(seeds >= 1 && seeds <= 8, "door seeds");
	giTrialsWithheld = 0;
	const simd_float4x4 base = p.projection;
	GiParams world = *gp;
	for (unsigned k = 0; k < 4; k++) world.sun[k] = 0;
	p.sun = p.sky = (simd_float4){0};
	p.settings = (simd_float4){1, 1, 2, 3};
	doorRoomScene(cells, side);
	// Each traced texel's receiver on the wall, as check.m's flat depth puts it.
	const float near = .1f, far = 100, z = (near * far / (far - near)) / 9 - near / (far - near);
	uint8_t *hidden = calloc(texels, 1);
	unsigned hiddenCount = 0;
	for (uint32_t i = 0; i < texels; i++) {
		int x = i % s->w, y = i / s->w;
		float rx = (int)((x + .5f) * p.screen.x / s->w), ry = (int)((y + .5f) * p.screen.y / s->h);
		simd_float4 h = simd_mul(p.invViewProj, (simd_float4){(rx + .5f) / p.screen.x * 2 - 1, (ry + .5f) / p.screen.y * 2 - 1, z, 1});
		simd_float3 receiver = h.xyz / h.w - p.grid.xyz;
		receiver.z += .02f;
		simd_float3 nearest = simd_clamp(receiver, (simd_float3){5, 5, 10}, (simd_float3){6, 7, 11});
		hidden[i] = simd_distance(receiver, nearest) < 11 && !doorSeen(cells, side, receiver);
		hiddenCount += hidden[i];
	}
	const int rows = 32 + DOOR_AFTER;
	float *luma[3], *age[3]; // 0 started open, 1 started closed (no turn), 2 started closed and opened at DOOR_SETTLE
	for (int k = 0; k < 3; k++) {
		luma[k] = calloc((size_t)rows * texels, sizeof(float));
		age[k] = calloc((size_t)rows * texels, sizeof(float));
	}
	double *ref[2] = {calloc(texels, sizeof(double)), calloc(texels, sizeof(double))};
	double *progress = calloc(DOOR_AFTER, sizeof(double)), hiddenAge[2] = {0}, error[2] = {0}, settled[2] = {0};
	uint8_t *changed = calloc(texels, 1), *steadySeen = calloc(texels, 1);
	unsigned changedCount = 0, seenCount = 0;
	for (int seed = 0; seed < seeds; seed++) {
		uint32_t first = 740000u + 7919u * (uint32_t)seed;
		doorRun(s, g, enc, scene, depth, p, base, cells, &world, first, true, false, luma[0], age[0]);
		doorRun(s, g, enc, scene, depth, p, base, cells, &world, first, false, false, luma[1], age[1]);
		doorRun(s, g, enc, scene, depth, p, base, cells, &world, first, false, true, luma[2], age[2]);
		// GI_DOOR_HASH=1: one hash of every kept frame's filtered luminance and history age, for comparisons between builds.
		if (getenv("GI_DOOR_HASH")) {
			uint64_t h = 0xcbf29ce484222325ull;
			for (int k = 0; k < 3; k++)
				for (int m = 0; m < 2; m++) {
					const uint8_t *bytes = (const uint8_t *)(m ? age[k] : luma[k]);
					for (size_t i = 0; i < (size_t)rows * texels * sizeof(float); i++) h = (h ^ bytes[i]) * 0x100000001b3ull;
				}
			printf("DOOR_HASH seed=%d %016llx\n", seed, (unsigned long long)h);
		}
		// Settled levels: the last 128 frames of the runs that never turned.
		for (int k = 0; k < 2; k++) {
			memset(ref[k], 0, texels * sizeof(double));
			for (int r = rows - 128; r < rows; r++)
				for (uint32_t i = 0; i < texels; i++) ref[k][i] += luma[k][(size_t)r * texels + i] / 128.;
		}
		if (seed == 0) {
			for (uint32_t i = 0; i < texels; i++) {
				double a = ref[0][i], b = ref[1][i];
				changed[i] = !hidden[i] && a > 0 && fabs(a - b) > .25 * fmax(a, b);
				steadySeen[i] = !hidden[i] && !changed[i] && a > 0 && fabs(a - b) < .05 * fmax(a, b);
				changedCount += changed[i];
				seenCount += steadySeen[i];
			}
		}
		double openMean = 0, closedMean = 0;
		for (uint32_t i = 0; i < texels; i++)
			if (changed[i]) openMean += ref[0][i], closedMean += ref[1][i];
		for (int f = 0; f < DOOR_AFTER; f++) {
			double m = 0;
			for (uint32_t i = 0; i < texels; i++)
				if (changed[i]) m += luma[2][(size_t)(32 + f) * texels + i];
			progress[f] += (m - closedMean) / (openMean - closedMean) / seeds;
		}
		// Hidden receivers' history age over the edit's 24 frames, with the turn and without it.
		for (int k = 1; k < 3; k++) {
			double a = 0, c = 0;
			for (int f = 0; f < 24; f++)
				for (uint32_t i = 0; i < texels; i++)
					if (hidden[i]) a += age[k][(size_t)(32 + f) * texels + i], c++;
			hiddenAge[2 - k] += a / fmax(c, 1) / seeds; // 0 with the turn, 1 without
		}
		// The error right after the edit at receivers whose light barely changes, and in the open run at the same frames.
		int runs[2] = {0, 2};
		for (int k = 0; k < 2; k++) {
			double e = 0, c = 0;
			for (int f = 1; f <= 24; f++)
				for (uint32_t i = 0; i < texels; i++) {
					if (!steadySeen[i]) continue;
					double d = luma[runs[k]][(size_t)(32 + f) * texels + i] - ref[0][i];
					e += d * d / fmax(ref[0][i] * ref[0][i], 1e-12), c++;
				}
			error[k] += sqrt(e / fmax(c, 1)) / seeds;
		}
		// The mean over the wall after settling: the opened run's last 64 frames against the run started open.
		for (int k = 0; k < 2; k++) {
			double m = 0;
			for (int r = rows - 64; r < rows; r++)
				for (uint32_t i = 0; i < texels; i++) m += luma[runs[k]][(size_t)r * texels + i];
			settled[k] += m / seeds;
		}
	}
	int reach = -1;
	for (int f = 0; f + 3 < DOOR_AFTER && reach < 0; f++)
		if (progress[f] >= .9 && progress[f + 1] >= .9 && progress[f + 2] >= .9 && progress[f + 3] >= .9) reach = f + 1;
	bool kept = hiddenCount > texels / 50 && hiddenAge[0] >= .9 * hiddenAge[1];
	bool prompt = changedCount > texels / 50 && reach > 0 && reach <= limit;
	bool same = fabs(settled[1] / settled[0] - 1) <= .015;
	printf("DOOR hidden from the door (%u texels): mean history age %.1f over the edit, without it %.1f | %s\n", hiddenCount, hiddenAge[0],
	       hiddenAge[1], kept ? "ok" : "FAIL");
	printf("DOOR changed light (%u texels): 90%% of the change after %d frames (limit %d; 1, 4, 8, 16 frames: %.2f %.2f %.2f %.2f) | %s\n",
	       changedCount, reach, limit, progress[0], progress[3], progress[7], progress[15], prompt ? "ok" : "FAIL");
	printf("DOOR seen, light unchanged (%u texels): relative error over the first 24 frames %.4f, without the edit %.4f\n", seenCount,
	       error[1], error[0]);
	printf("DOOR settled mean %.6g, started open %.6g | %s\n", settled[1], settled[0], same ? "ok" : "FAIL");
	for (int k = 0; k < 3; k++) free(luma[k]), free(age[k]);
	free(ref[0]); free(ref[1]); free(progress); free(changed); free(steadySeen); free(hidden);
	bool ok = kept && prompt && same;
	printf("%s door edits\n", ok ? "PASS" : "FAIL");
	check(ok, "a door keeps the history of receivers that cannot see it and its new light arrives promptly");
}
