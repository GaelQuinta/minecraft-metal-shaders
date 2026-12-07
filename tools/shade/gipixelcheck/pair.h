// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_PAIR_ONLY: refraction, caustics, traced light on translucents and light through leaves on together (test switches
// mcopt.shade.ptgi.test.refraction, .caustics, .translucents and .leafLight, with the water and glass mirrors), which no
// feature's own check runs at once: they share the resolve, the water mirror's corner cache (the refracted view clears and
// reuses it), the diffuse kernel's specializations (64 the bent sun, 67 the leaves) and the translucent volume's kernel.
// The pool of refraction.h with its overhang, a column of clear glass blocks standing in the water, a row of leaves over
// part of the pool and a torch beside it, the sun at an angle and the sky. Checks: every frame exports the refracted view
// and the caustics and offers the light volume; the composed frame, the raw trace, the refracted view and the volume hold
// no non-finite value; the refracted view has no lone bright texel (specks; the one-path raw trace's are printed); a held
// jittered view gives the same composed frame, raw trace and refracted view per phase in a second loop from a reset, bit for
// bit, and the light volume (seeded by its own frame count) the same mean within 5%.
static void prScene(GiCell *cells, int n) {
	rfScene(cells, n, true, 1);
	// a column of clear glass blocks standing on the bed, through the water and above it
	for (int y = 6; y <= 10; y++)
		for (int x = 15; x < 17; x++)
			for (int z = 18; z < 20; z++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				memset(c, 0, sizeof(*c));
				c->sky[0] = 1;
				c->sky[1] = GL_BLOCK_ID;
			}
	// a row of leaves over part of the pool, as translucent.h's canopy (cell type 3, an opaque white texel a face)
	const float leaf[3] = {.3f, .7f, .2f};
	for (int z = 8; z < 24; z++)
		for (int x = 18; x < 24; x++) {
			GiCell *c = cells + giIndex(x, 14, z, n);
			memset(c, 0, sizeof(*c));
			c->sky[0] = 1;
			c->albedo[3] = 3;
			for (int k = 0; k < 3; k++) c->albedo[k] = leaf[k];
			for (int face = 0; face < 6; face++) {
				for (int k = 0; k < 3; k++) c->faces[face][k] = leaf[k];
				c->faces[face][3] = face + 2;
			}
		}
	// a torch on the bank, so the volume holds block light as well as the sky
	GiCell *t = cells + giIndex(1, 9, 16, n);
	memset(t, 0, sizeof(*t));
	t->sky[0] = 1;
	t->emission[0] = 2;
	t->emission[1] = 1.6f;
	t->emission[2] = 1.1f;
	t->emission[3] = 1;
}
// Lone bright texels in an rgba grid of w x h (alpha ignored; skip: values below it are not judged, as the refracted view's
// negative codes): a texel brighter than four times its brightest judged neighbour plus .05, with at least four of them.
static int prLone(const float *v, int w, int h, float skip) {
	int lone = 0;
	for (int y = 1; y < h - 1; y++)
		for (int x = 1; x < w - 1; x++) {
			const float *c = v + 4 * (y * w + x);
			if (c[0] < skip) continue;
			float centre = c[0] + c[1] + c[2], most = 0;
			int around = 0;
			for (int dy = -1; dy <= 1; dy++)
				for (int dx = -1; dx <= 1; dx++) {
					const float *u = v + 4 * ((y + dy) * w + x + dx);
					if ((dx || dy) && u[0] >= skip) {
						most = fmaxf(most, u[0] + u[1] + u[2]);
						around++;
					}
				}
			lone += around >= 4 && centre > 4 * most + .05f;
		}
	return lone;
}
static int prNonFinite(const float *v, size_t count) {
	int bad = 0;
	for (size_t i = 0; i < count; i++) bad += !isfinite(v[i]);
	return bad;
}
static void pairTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *gp) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the pair fixture uses the 32-block scene");
	simd_float4x4 proj = p.projection;
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings = (simd_float4){1, 0, 0, 0}; // raw: each frame stands alone
	p.control = (simd_uint4){1, 2, 0, 1};
	p.control.x |= GI_TEST_TRANSLUCENTS | GI_TEST_LEAF_LIGHT;
	p.lightDir = (simd_float4){0, .6f, .8f, 0};
	p.sun = (simd_float4){2, 1.8f, 1.6f, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	glIds();
	trLeafDetails(g);
	prScene(cells, n);
	publish(g, cells, gp);
	simd_float4x4 viewProj;
	float *opaque;
	rfPrepare(enc, s, &p, depth, cells, n, proj, 30, &viewProj, &opaque);
	free(opaque);
	WrPixel *ids = calloc((size_t)w * h, sizeof(WrPixel));
	free(wrRaster(enc, s, scene, depth, cells, n, &p, viewProj, false, 1, false, ids));
	free(ids);
	_Float16 none[4] = {0, 0, 0, 1};
	fill(enc, s->replaced, none, 8);
	mc_gipixel_reflections(s, 1);
	mc_gipixel_glass_reflections(s, 1);
	mc_gipixel_refraction(s, 1);
	mc_gipixel_caustics(s, 1);
	mc_gipixel_leaf_transmit(s, .5f);
	_Float16 base[4] = {.5, .5, .5, 1};
	const unsigned phases = 8;
	uint64_t first[8][4];
	double volumeMean[2] = {0, 0};
	int sameParts[4] = {0}, same = 0, nonfinite = 0, lone = 0, rawLone = 0, exported = 0;
	double rawSum = 0;
	simd_float4x4 view = p.view;
	for (unsigned f = 0; f < 2 * phases; f++) {
		simd_float4x4 now = fixtureJitteredProjection(proj, f, phases, w, h);
		p.invViewProj = simd_inverse(simd_mul(now, view));
		p.prevViewProj = simd_mul(fixtureJitteredProjection(proj, f + phases - 1, phases, w, h), view);
		p.control.z = 9000 + f % phases;
		p.control.w = f % phases == 0; // (each loop from a reset: the volume and the histories start alike)
		fill(enc, scene, base, 8);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) >= 1, "resolve with all four previews on");
		finish(enc);
		id<MTLTexture> bent = mc_gipixel_water_refraction();
		bool all = bent != nil && mc_gipixel_water_caustics() && s->translucentLight != nil && mc_gipixel_translucent_ready(s) == 1;
		exported += all;
		if (!all) continue;
		float *image = pixels(enc, scene), *raw = pixels(enc, s->raw), *t = pixels(enc, bent), *vol = trVolume(enc, s->translucentLight);
		size_t volCount = (size_t)n * n * (6 * n + 1) * 4;
		nonfinite += prNonFinite(image, (size_t)w * h * 4) + prNonFinite(raw, (size_t)s->w * s->h * 4) +
		             prNonFinite(t, (size_t)s->w * s->h * 8) + prNonFinite(vol, volCount);
		if (f == 0) {
			lone = prLone(t, s->w, s->h, 0);
			rawLone = prLone(raw, s->w, s->h, -1e30f); // (one path a texel: printed, not judged)
			for (int i = 0; i < s->w * s->h; i++) rawSum += raw[4 * i] + raw[4 * i + 1] + raw[4 * i + 2];
		}
		uint64_t hsh[4] = {rfHash(image, (size_t)w * h * 4), rfHash(raw, (size_t)s->w * s->h * 4), rfHash(t, (size_t)s->w * s->h * 8),
		                   trHash(vol, volCount * sizeof(float))};
		if (f < phases) memcpy(first[f], hsh, sizeof hsh);
		else {
			int all = 1;
			for (int k = 0; k < 3; k++) {
				sameParts[k] += first[f - phases][k] == hsh[k];
				all &= first[f - phases][k] == hsh[k];
			}
			same += all;
		}
		if (f % phases == phases - 1) { // the volume's mean at the end of each loop
			double sum = 0;
			long count = 0;
			for (size_t i = 0; i + 3 < (size_t)n * n * 6 * n * 4; i += 4)
				if (vol[i + 3] > 0) sum += vol[i] + vol[i + 1] + vol[i + 2], count++;
			volumeMean[f / phases] = count ? sum / count : 0;
		}
		free(image);
		free(raw);
		free(t);
		free(vol);
	}
	mc_gipixel_caustics(s, 0);
	mc_gipixel_refraction(s, 0);
	mc_gipixel_glass_reflections(s, 0);
	mc_gipixel_reflections(s, 0);
	printf("PAIR all four previews on: %d of %u frames export the refracted view, the caustics and the light volume; raw mean %.5f; "
	       "%d non-finite values, %d lone bright texels in the refracted view (%d in the one-path raw trace); held jittered view %d of %u "
	       "phases identical in the second loop\n",
	       exported, 2 * phases, rawSum / (s->w * s->h), nonfinite, lone, rawLone, same, phases);
	printf("PAIR identical phases by part: composed %d, raw %d, refracted view %d, volume %d\n", sameParts[0], sameParts[1], sameParts[2], sameParts[3]);
	check(exported == (int)(2 * phases), "every frame exports the refracted view and the caustics and offers the light volume");
	check(rawSum > 0, "the scene is lit");
	check(nonfinite == 0, "no non-finite value in the composed frame, the raw trace, the refracted view or the volume");
	check(lone == 0, "no lone bright texels in the refracted view");
	printf("PAIR light volume's mean after each loop %.5f and %.5f\n", volumeMean[0], volumeMean[1]);
	check(same == (int)phases, "a held view gives the same composed frame, raw trace and refracted view per jitter phase");
	// (the volume's paths are seeded by its own frame count, not the frame's number, so a lit scene with sky and bounce is not
	// bit-repeatable there; its mean must be)
	check(volumeMean[0] > 0 && fabs(volumeMean[1] - volumeMean[0]) < .05 * volumeMean[0], "the light volume's mean repeats within 5%");
	printf("PASS refraction, caustics, translucents and light through leaves together: exported, finite, no specks, held view repeats\n");
}
