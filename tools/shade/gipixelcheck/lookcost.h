// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include "../look_size.h"
// GPU time of the clouds' shadow on the traced sun (mcopt.shade.ptgi.test.look.cloudSun, GI_LOOK_CLOUD_SUN_COST): the trace
// stage and the GI total with the switch off and on, in ABBA blocks, on open sunlit ground and in a sunroom (a closed room lit
// through a roof opening), under a cloud shadow map of a broken deck. Run it alone on an idle GPU (the timing queue).
static int lcCompare(const void *a, const void *b) {
	float x = *(const float *)a, y = *(const float *)b;
	return x < y ? -1 : x > y;
}
static void lcQuartiles(float *v, int n, float out[3]) {
	qsort(v, n, sizeof(float), lcCompare);
	for (int i = 0; i < 3; i++) out[i] = n ? v[MIN(n - 1, (n * (i + 1)) / 4)] : 0;
}
// The distant trace under the clouds (GI_LOOK_CLOUD_SUN_ONLY, after lookCloudSunTest): farrange.h's sunlit corridor without
// lamps and without sky, so the distant receivers beyond the near scene's -Z face are lit by the sun's bounces alone. Under a
// uniform deck of .25 their traced light (the raw texels whose pixels show the corridor's floor 5 to 10 blocks past the face,
// where the distant trace has taken over) must fall to a quarter; with a map of ones it must equal the switch off's bit for bit.
static void lookCloudSunFar(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p) {
	float aspect = p.screen.x / p.screen.y, nearPlane = .1f, farPlane = 1000;
	simd_float4x4 proj = {.columns = {{2.4f / aspect, 0, 0, 0}, {0, 2.4f, 0, 0}, {0, 0, nearPlane / (farPlane - nearPlane), -1},
	                                  {0, 0, nearPlane * farPlane / (farPlane - nearPlane), 0}}};
	simd_float4x4 view = wrPitch(20);
	p.projection = proj; p.view = view;
	p.invViewProj = simd_inverse(simd_mul(proj, view));
	p.prevViewProj = simd_mul(proj, view);
	p.settings = (simd_float4){1, 0, 0, 2};
	p.environment = (simd_float4){0};
	simd_float3 l = simd_normalize((simd_float3){.45f, .8f, -.2f});
	p.lightDir = (simd_float4){l.x, l.y, l.z, 0};
	p.sun = (simd_float4){3, 2.88f, 2.7f, 0};
	p.sky = (simd_float4){0};
	GiParams gp = {.dir = {l.x, l.y, l.z, 0}, .sun = {p.sun.x, p.sun.y, p.sun.z, 0}, .sky = {0, 0, 0, 0}};
	GiFarState *far = mc_fargi_new(enc->ctx);
	check(far != NULL, "distant corridor state");
	frFar(far, false);
	check(mc_gipixel_set_far(s, far), "attach the distant corridor");
	const int o64[3] = {0, 0, 0};
	frPublish(g, &gp, 64, o64, false);
	frGrid(&p, 64, o64);
	FrRaster r = frRaster(&p, 64, o64, false, false);
	frUpload(enc, s, depth, &r);
	static float look[SHADE_LOOK_FLOATS];
	memset(look, 0, sizeof look);
	float *vp = look + 192/4;
	// the author's extent (1024 blocks): the distant paths reach far from the camera
	vp[0] = 1/1024.f; vp[9] = 1/1024.f; vp[12] = .5f; vp[13] = .5f; vp[15] = 1;
	float *clouds0 = look + 528/4;
	clouds0[0] = 100; clouds0[1] = 140; clouds0[2] = 1;
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:64 height:64 mipmapped:NO];
	td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
	testCloudShadow = [enc->ctx->device newTextureWithDescriptor:td];
	static _Float16 map[64*64];
	const int w = (int)s->raw.width, h = (int)s->raw.height;
	// the raw red of the distant floor texels, summed over frames on fixed seeds; *all: the whole raw frames, for identity
	double (^run)(int, float **) = ^double(int on, float **all) {
		double sum = 0;
		GiPixelParams q = p;
		for (int f = 0; f < 6; f++) {
			mc_gipixel_cloud_sun(s, on ? look : NULL, on ? (int)sizeof look : 0);
			filterUpload(enc, scene, r.base, 8);
			q.control = (simd_uint4){1, 2, 1500u + f, 1};
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &q) >= 1, "distant trace under the clouds");
			float *raw = pixels(enc, s->raw);
			for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
				int px = MIN((int)((x + .5f) * r.w / w), r.w - 1), py = MIN((int)((y + .5f) * r.h / h), r.h - 1);
				int bin = r.px[px + py * r.w].bin;
				if (bin >= 0 && bin < 6) sum += raw[4 * (x + y * w)];
			}
			if (all && f == 5) *all = raw; else free(raw);
		}
		mc_gipixel_cloud_sun(s, NULL, 0);
		return sum;
	};
	for (int i = 0; i < 64*64; i++) map[i] = .25f;
	[testCloudShadow replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:map bytesPerRow:64*2];
	double off = run(0, NULL), on = run(1, NULL);
	printf("LOOK_CLOUD_SUN distant trace: corridor floor 5-10 blocks past the face, raw red off %.5f on %.5f ratio %.4f (deck .25)\n", off, on, on / off);
	check(off > 0 && fabs(on / off - .25) < .003, "the distant trace's sunlit ground under a deck of .25 receives a quarter of the sun");
	for (int i = 0; i < 64*64; i++) map[i] = 1;
	[testCloudShadow replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:map bytesPerRow:64*2];
	float *a = NULL, *b = NULL;
	run(0, &a); run(1, &b);
	bool same = memcmp(a, b, (size_t)w * h * 4 * sizeof(float)) == 0;
	printf("LOOK_CLOUD_SUN distant trace, map of ones: frames equal to the switch off: %s\n", same ? "yes" : "no");
	check(same, "with no cloud shadow the switch changes no distant-traced frame");
	free(a); free(b);
	frRasterFree(&r);
	[testCloudShadow release]; testCloudShadow = nil;
	mc_gipixel_set_far(s, NULL);
	mc_fargi_free(far);
}
// The sun relayed by a polished conductor (GI_LOOK_CLOUD_SUN_ONLY; giRelayedSun): relay.h's room, where a directional sun reaches
// the wall in view only off an offscreen copper-coloured metal plate through an opening. Under a uniform deck of .25 that relayed
// sun must fall to a quarter (the shadow taken at the mirror point, where the relayed ray leaves for the sky). Run first: the
// relay's room needs a fresh GI state (after the distant corridor the relay finds nothing).
static void lookCloudSunMirror(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                               GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	Window w = {.axis = 2, .outward = -1, .corner = {8, 11, 6}, .width = 4, .height = 2};
	windowWorld(cells, n, 0, true, w);
	for (int x = 8; x < 12; x++) for (int y = 11; y < 13; y++) {
		GiCell *air = cells + giIndex(x, y, 6, n);
		memset(air, 0, sizeof(*air));
		air->sky[0] = 1;
	}
	GiDetail detail = {.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .mean = {1, 1, 1, 2}, .texture = {0, 1, 1, 0}};
	uint32_t words[] = {0xffffffff, 0, 4, 0xffff};
	check(mc_gi_details(g, &detail, 1, words, 4), "conductor material header");
	for (int x = 6; x < 15; x++) for (int y = 6; y < 13; y++) {
		GiCell *c = cells + giIndex(x, y, 17, n);
		c->faces[4][0] = .76f; c->faces[4][1] = .26f; c->faces[4][2] = .08f; c->faces[4][3] = 2;
	}
	publish(g, cells, gp);
	p.control = (simd_uint4){8, 1, 37, 1};
	p.settings = (simd_float4){1, 1, 0, 0};
	p.conductor.x = 1;
	p.lightDir.xyz = simd_normalize((simd_float3){0, .145f, -1});
	p.sky = (simd_float4){0};
	p.sun = (simd_float4){1.3f, .9f, .5f, 0};
	static float look[SHADE_LOOK_FLOATS];
	memset(look, 0, sizeof look);
	float *vp = look + 192/4;
	vp[0] = 1/1024.f; vp[9] = 1/1024.f; vp[12] = .5f; vp[13] = .5f; vp[15] = 1;
	float *clouds0 = look + 528/4;
	clouds0[0] = 100; clouds0[1] = 140; clouds0[2] = 1;
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:64 height:64 mipmapped:NO];
	td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
	testCloudShadow = [enc->ctx->device newTextureWithDescriptor:td];
	static _Float16 map[64*64];
	for (int i = 0; i < 64*64; i++) map[i] = .25f;
	[testCloudShadow replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:map bytesPerRow:64*2];
	double sum[2] = {0};
	for (int on = 0; on < 2; on++) {
		mc_gipixel_cloud_sun(s, on ? look : NULL, on ? (int)sizeof look : 0);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) > 0, "relayed sun under the clouds");
		float *raw = pixels(enc, s->raw);
		for (int y = s->h / 3; y < s->h * 2 / 3; y++) for (int x = s->w / 4; x < s->w * 3 / 4; x++) sum[on] += raw[4 * (x + y * s->w)];
		free(raw);
	}
	mc_gipixel_cloud_sun(s, NULL, 0);
	printf("LOOK_CLOUD_SUN sun relayed by a polished metal plate: wall red off %.5f on %.5f ratio %.4f (deck .25)\n", sum[0], sum[1], sum[1] / sum[0]);
	check(sum[0] > 0 && fabs(sum[1] / sum[0] - .25) < .003, "the sun a polished conductor relays under a deck of .25 arrives at a quarter");
	[testCloudShadow release]; testCloudShadow = nil;
}
static void lookCloudSunCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	static float look[SHADE_LOOK_FLOATS];
	memset(look, 0, sizeof look);
	float *vp = look + 192/4;
	vp[0] = 1/64.f; vp[9] = 1/64.f; vp[12] = .5f; vp[13] = .5f; vp[15] = 1;
	float *clouds0 = look + 528/4;
	clouds0[0] = 100; clouds0[1] = 140; clouds0[2] = 1;
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:64 height:64 mipmapped:NO];
	td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
	testCloudShadow = [enc->ctx->device newTextureWithDescriptor:td];
	static _Float16 map[64*64];
	for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) map[y*64+x] = ((x / 8 + y / 8) & 1) ? 1.f : .3f;
	[testCloudShadow replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:map bytesPerRow:64*2];
	p.sky = (simd_float4){.2f,.28f,.4f,0}; p.sun = (simd_float4){3,3,3,0}; p.lightDir = (simd_float4){.3f,.9f,.3f,0};
	p.settings = (simd_float4){1,0,0,2}; p.environment = (simd_float4){0};
	const char *scenes[2] = {"open ground", "sunroom"};
	for (int sc = 0; sc < 2; sc++) {
		if (sc == 0) {
			memset(cells, 0, n*n*n*sizeof(*cells));
			for (int z = 0; z < n; z++) for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				if (y <= 1 || z == 6) { c->albedo[0] = .3f; c->albedo[1] = .45f; c->albedo[2] = .2f; c->albedo[3] = 1; }
			}
		} else {
			Window roof = {.axis = 1, .outward = 1, .corner = {10, 13, 9}, .width = 4, .height = 4};
			windowWorld(cells, n, 0, true, roof);
		}
		publish(g, cells, gp);
		mc_gi_timing_enable(1);
		for (int on = 0; on < 2; on++) {
			mc_gipixel_cloud_sun(s, on ? look : NULL, on ? (int)sizeof look : 0);
			for (int i = 0; i < 8; i++) { p.control = (simd_uint4){1,2,12000u + i,i == 0}; mc_gipixel_resolve(s,g,enc,scene,depth,&p); finish(enc); }
		}
		const int blocks = 8, frames = 24;
		float *trace[2], *total[2];
		int count[2] = {0};
		for (int k = 0; k < 2; k++) { trace[k] = calloc(blocks * frames, sizeof(float)); total[k] = calloc(blocks * frames, sizeof(float)); }
		uint32_t frame = 13000;
		for (int b = 0; b < blocks; b++) {
			int on = b % 4 == 1 || b % 4 == 2; // A B B A
			for (int i = 0; i < frames; i++) {
				mc_gipixel_cloud_sun(s, on ? look : NULL, on ? (int)sizeof look : 0);
				mc_gi_timing_enable(0);
				mc_gi_timing_enable(1);
				p.control = (simd_uint4){1,2,frame++,0};
				check(mc_gipixel_resolve(s,g,enc,scene,depth,&p) >= 1, "cloud sun cost frame");
				finish(enc);
				float v[GI_TIMING_VALUES];
				check(readTimes(v) > 0, "a timed frame reports its stage times");
				if (i < 2) continue;
				trace[on][count[on]] = v[GI_TIMING_TRACE];
				total[on][count[on]++] = v[GI_TIMING_TOTAL];
			}
		}
		mc_gi_timing_enable(0);
		mc_gipixel_cloud_sun(s, NULL, 0);
		float t0[3], t1[3], g0[3], g1[3];
		lcQuartiles(trace[0], count[0], t0); lcQuartiles(trace[1], count[1], t1);
		lcQuartiles(total[0], count[0], g0); lcQuartiles(total[1], count[1], g1);
		printf("LOOK_CLOUD_SUN_COST %-11s trace off %.3f (%.3f-%.3f) on %.3f (%.3f-%.3f) ms, %+.1f%%; GI total off %.3f on %.3f ms; %d frames a state\n",
		       scenes[sc], t0[1], t0[0], t0[2], t1[1], t1[0], t1[2], 100 * (t1[1] / t0[1] - 1), g0[1], g1[1], count[1]);
		for (int k = 0; k < 2; k++) { free(trace[k]); free(total[k]); }
	}
	[testCloudShadow release]; testCloudShadow = nil;
}
