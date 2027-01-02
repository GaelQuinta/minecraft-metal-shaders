// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include "../look_size.h"
// The traced sky's level with the look switch mcopt.shade.ptgi.test.look.sky (GI_LOOK_SKY_ONLY): ShadePixelGi then passes the
// atmosphere's ambientSky times the art layer's ambient tint (ShadeLook.AMBIENT_ART), the sky light the raster's shadeLit2
// gives an upward face and the trace replaces. The values below are ShadeSky's and ShadeLook's at the default settings
// (sun tilt 30 degrees, Look2 on, epic look), printed by the audit that compared the two: without the switch the traced
// sky was 1.84 times the raster's at noon and 1.21 times at dusk, and bluer. The sky-view LUT's shape is kept: a white
// vertical wall under an open sky must receive half the passed level, so its light matches the raster's tinted level and
// keeps the ratio between the two settings, channel by channel.
static void lookSkyTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                        GiPixelParams p, GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	memset(cells, 0, n*n*n*sizeof(*cells));
	for (int z = 0; z < n; z++) for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
		GiCell *c = cells + giIndex(x, y, z, n);
		c->sky[0] = 1;
		if (z == 6) c->albedo[3] = 1;
	}
	publish(g, cells, gp);
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:128 height:80 mipmapped:NO];
	td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
	testAtmosphere = [enc->ctx->device newTextureWithDescriptor:td];
	_Float16 *values = malloc(128*80*8);
	for (int i = 0; i < 128*80*4; i++) values[i] = 1;
	[testAtmosphere replaceRegion:MTLRegionMake2D(0,0,128,80) mipmapLevel:0 withBytes:values bytesPerRow:128*8];
	free(values);
	// ambientSky, and ambientSky x AMBIENT_ART: noon (sun 60 degrees) and dusk (-3 degrees)
	const simd_float4 skies[4] = {{.526f,1.044f,2.073f,0}, {.289f,.574f,1.051f,0}, {.051f,.034f,.035f,0}, {.043f,.027f,.037f,0}};
	const char *names[4] = {"noon off", "noon look.sky", "dusk off", "dusk look.sky"};
	double got[4][3];
	p.sun = (simd_float4){0}; p.settings = (simd_float4){0,1,0,0};
	p.control = (simd_uint4){8,1,4100,1};
	for (int k = 0; k < 4; k++) {
		p.sky = skies[k];
		p.environment = (simd_float4){0,1,0,1};
		for (int c = 0; c < 3; c++) got[k][c] = 0;
		for (int f = 0; f < 8; f++) {
			p.control.z++;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p) == 1, "look sky paths");
			for (int c = 0; c < 3; c++) got[k][c] += readMean(enc,s->raw,c,0)/8;
		}
		for (int c = 0; c < 3; c++) {
			double expected = .8*p.sky[c]*.5;
			printf("LOOK_SKY %s channel=%d receiver=%.6f expected=%.6f\n", names[k], c, got[k][c], expected);
			check(fabs(got[k][c]-expected) < .0005+expected*.025, "traced open sky gives the passed sky level (the raster's, with the switch)");
		}
	}
	for (int k = 0; k < 4; k += 2) for (int c = 0; c < 3; c++) {
		double ratio = got[k+1][c]/got[k][c], tint = skies[k+1][c]/skies[k][c];
		printf("LOOK_SKY_RATIO %s channel=%d traced=%.4f tint=%.4f\n", names[k+1], c, ratio, tint);
		check(fabs(ratio/tint-1) < .03, "the switch scales the traced sky by the art layer's tint, channel by channel");
	}
	[testAtmosphere release]; testAtmosphere = nil;
}

// Clouds dim the traced sun at each path vertex (mcopt.shade.ptgi.test.look.cloudSun, GI_LOOK_CLOUD_SUN_ONLY; mcgilook.h,
// ptgi_look.metal, function constant 55). The sun straight overhead lights a grey floor in front of the wall in view; there is no
// sky, so the wall receives only that floor's bounce. The author's cloud shadow map (shadeCloudShadow on this frame's ShadeLook)
// has a sharp edge through the camera: transmittance .25 on one side of it, 1 on the other. The wall's columns on each side,
// away from the edge, must take the map's value as their ratio to the switch off on the same seeds; a map of all ones, and
// clouds without shadow strength, must give the switch off's frames bit for bit.
static void lookCloudSunTest(NSString *dir, GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                             GiPixelParams p, GiCell *cells, GiParams *gp) {
	(void)dir;
	int n = gp->info[0];
	memset(cells, 0, n*n*n*sizeof(*cells));
	for (int z = 0; z < n; z++) for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
		GiCell *c = cells + giIndex(x, y, z, n);
		c->sky[0] = 1;
		if (z == 6) c->albedo[3] = 1;
		if (y == 1 && z != 6) { c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f; c->albedo[3] = 1; }
	}
	publish(g, cells, gp);
	// ShadeLook (ShadeLook.SIZE bytes in every variant): cloudShadowVP (192) maps camera-relative xz onto the map, 64 blocks
	// across; clouds0 (528) base 100 blocks up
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
	{
		// Our register-loaded equivalent (giCloudSunAt, the path loop's) against his shadeCloudShadow: 64 x 64 positions across
		// and beyond the map (its edge fade) at 8 heights across the height fade, an oblique projection (the light's slant moves
		// the coordinate with height), a patterned map, shadow strength 1 and 0. Bit for bit.
		for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) map[y*64+x] = (_Float16)(.1f + .8f * (float)((x * 7 + y * 13) % 17) / 16.f);
		[testCloudShadow replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:map bytesPerRow:64*2];
		static float slant[SHADE_LOOK_FLOATS];
		memcpy(slant, look, sizeof slant);
		slant[192/4 + 4] = -.35f/64; slant[192/4 + 5] = .2f/64; // column 1 (the y coefficients): the light's slant
		NSString *probe = @"\nkernel void cloud_equivalence(constant ShadeLook &L [[buffer(0)]], texture2d<half> map [[texture(0)]],"
			"device float2 *out [[buffer(1)]], uint i [[thread_position_in_grid]]) {"
			"float3 q = float3((float(i % 64u) - 31.5) * 1.3, (float(i / 4096u) - 2.0) * 24.0, (float((i / 64u) % 64u) - 31.5) * 1.3);"
			"GiCloudSun c = giCloudSunLoad(L); out[i] = float2(shadeCloudShadow(q, L, map), giCloudSunAt(c, q, map)); }\n";
		NSError *err = nil;
		id<MTLLibrary> lib = [enc->ctx->device newLibraryWithSource:[fixtureShaders(dir) stringByAppendingString:probe] options:nil error:&err];
		check(lib != nil, err.localizedDescription.UTF8String);
		id<MTLFunction> fn = [lib newFunctionWithName:@"cloud_equivalence" constantValues:[[MTLFunctionConstantValues new] autorelease] error:&err];
		id<MTLComputePipelineState> k = fn ? [enc->ctx->device newComputePipelineStateWithFunction:fn error:&err] : nil;
		check(k != nil, "cloud equivalence probe");
		id<MTLBuffer> out = [enc->ctx->device newBufferWithLength:64*64*8*8 options:MTLResourceStorageModeShared];
		int mismatched = 0, total = 0, faded = 0;
		double worst = 0;
		for (int strength = 0; strength < 2; strength++) {
			slant[528/4 + 2] = strength;
			id<MTLComputeCommandEncoder> e = [mc_frame_cmd(enc) computeCommandEncoder];
			[e setComputePipelineState:k];
			[e setBytes:slant length:sizeof slant atIndex:0];
			[e setTexture:testCloudShadow atIndex:0];
			[e setBuffer:out offset:0 atIndex:1];
			[e dispatchThreads:MTLSizeMake(64*64*8, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			[e endEncoding];
			finish(enc);
			const float *v = out.contents;
			for (int i = 0; i < 64*64*8; i++) {
				total++;
				mismatched += memcmp(&v[2*i], &v[2*i+1], sizeof(float)) != 0;
				worst = fmax(worst, fabs(v[2*i] - v[2*i+1]));
				faded += v[2*i] != 1 && v[2*i] > v[2*i] * 0; // positions his function shadows at all
			}
		}
		printf("LOOK_CLOUD_SUN equivalence with shadeCloudShadow: %d of %d values differ bit-wise, largest difference %.2g (%d shadowed)\n",
			mismatched, total, worst, faded);
		check(faded > 1000 && mismatched == 0, "the path loop's cloud shadow equals the author's shadeCloudShadow bit for bit");
		[out release]; [fn release]; [lib release]; [k release];
	}
	p.sky = (simd_float4){0}; p.sun = (simd_float4){3,3,3,0}; p.lightDir = (simd_float4){0,1,0,0};
	p.settings = (simd_float4){1,1,0,0}; p.environment = (simd_float4){0};
	__block uint32_t bounces = 2;
	const int w = (int)s->raw.width, h = (int)s->raw.height;
	enum { frames = 8 };
	// per-column sums of the raw red over the view's middle rows, frames on fixed seeds
	double *(^run)(int) = ^double *(int on) {
		double *col = calloc(w, sizeof(double));
		GiPixelParams q = p;
		q.control = (simd_uint4){8,bounces,9000,1};
		for (int f = 0; f < frames; f++) {
			mc_gipixel_cloud_sun(s, on ? look : NULL, on ? (int)sizeof look : 0);
			q.control.z++;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&q) == 1, "cloud sun paths");
			float *raw = pixels(enc, s->raw);
			for (int y = h/3; y < 2*h/3; y++) for (int x = 0; x < w; x++) col[x] += raw[4*(x + y*w)];
			free(raw);
		}
		mc_gipixel_cloud_sun(s, NULL, 0);
		return col;
	};
	// a uniform deck of .25: every wall column at exactly a quarter (one bounce and two)
	for (int i = 0; i < 64*64; i++) map[i] = .25f;
	[testCloudShadow replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:map bytesPerRow:64*2];
	double *off = run(0), *on = run(1), worst = 0, total = 0;
	for (int x = 0; x < w; x++) if (off[x] > 1e-6) { worst = fmax(worst, fabs(on[x]/off[x] - .25)); total += off[x]; }
	printf("LOOK_CLOUD_SUN deck .25: largest departure of a wall column's ratio from .25: %.2g\n", worst);
	check(total > 0 && worst < 1e-3, "under a uniform deck the floor's bounce scales by the map's value");
	free(off); free(on);
	// a sharp edge through the camera, .25 on one side and 1 on the other, one bounce: the wall must receive what it receives
	// with the switch off from a floor whose albedo is a quarter on the shadowed side (the sun reaches the floor alone)
	bounces = 1;
	for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) map[y*64+x] = x < 32 ? .25f : 1.f;
	[testCloudShadow replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:map bytesPerRow:64*2];
	double *edge = run(1);
	for (int z = 0; z < n; z++) for (int x = 0; x < n; x++) {
		GiCell *c = cells + giIndex(x, 1, z, n);
		float camera = x + .5f + p.grid.x;
		if (z != 6 && camera < 0) c->albedo[0] = c->albedo[1] = c->albedo[2] = .125f;
	}
	publish(g, cells, gp);
	double *dark = run(0);
	double side[2][2] = {{0}};
	for (int x = 0; x < w; x++) {
		int k = x < w/4 ? 0 : x >= 3*w/4 ? 1 : -1;
		if (k < 0) continue;
		side[k][0] += dark[x]; side[k][1] += edge[x];
	}
	printf("LOOK_CLOUD_SUN edge, one bounce: wall columns, switch with the map / switch off with the floor darkened where the map is .25: left quarter %.4f, right quarter %.4f\n",
		side[0][1]/side[0][0], side[1][1]/side[1][0]);
	printf("LOOK_CLOUD_SUN edge columns (switch / darkened floor):");
	for (int x = 0; x < w; x += w/16) printf(" %.3f", edge[x]/fmax(dark[x], 1e-9));
	printf("\n");
	check(fabs(side[0][1]/side[0][0] - 1) < .03 && fabs(side[1][1]/side[1][0] - 1) < .03,
		"the wall's bounce follows the cloud shadow's edge, as a floor darkened by the map's value");
	free(edge); free(dark);
	for (int z = 0; z < n; z++) for (int x = 0; x < n; x++) {
		GiCell *c = cells + giIndex(x, 1, z, n);
		if (z != 6) c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
	}
	publish(g, cells, gp);
	bounces = 2;
	// all ones, and no shadow strength: the switch off's frames bit for bit
	for (int i = 0; i < 64*64; i++) map[i] = 1;
	[testCloudShadow replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:map bytesPerRow:64*2];
	for (int c = 0; c < 2; c++) {
		clouds0[2] = c ? 0 : 1;
		GiPixelParams q = p;
		q.control = (simd_uint4){8,2,9100,1};
		bool same = true;
		for (int f = 0; f < 4; f++) {
			q.control.z++;
			mc_gipixel_cloud_sun(s, NULL, 0);
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&q) == 1, "clear reference");
			float *a = pixels(enc, s->raw);
			mc_gipixel_cloud_sun(s, look, (int)sizeof look);
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&q) == 1, "clear with the switch");
			float *b2 = pixels(enc, s->raw);
			same = same && memcmp(a, b2, (size_t)w * h * 4 * sizeof(float)) == 0;
			free(a); free(b2);
		}
		mc_gipixel_cloud_sun(s, NULL, 0);
		printf("LOOK_CLOUD_SUN %s: frames equal to the switch off: %s\n", c ? "no shadow strength" : "map of ones", same ? "yes" : "no");
		check(same, "with no cloud shadow the switch changes no traced frame");
	}
	// A room lit through a roof window (solar.h's room: the sun falls through the opening onto a red wall that lights the wall in
	// view), no sky, under a uniform deck of .25: the window sun must arrive at a quarter, without the window guide (the sun at the
	// path's vertices), with each receiver tracing its own sunlit donor (window sun mode 3) and from the shared donor cache (6).
	Window win = {.axis = 1, .outward = 1, .corner = {10, 13, 13}, .width = 2, .height = 2};
	windowWorld(cells, n, 0, true, win);
	for (int y = 14; y < n; y++) for (int x = 0; x < n; x++) { GiCell *c = cells + giIndex(x, y, 6, n); memset(c, 0, sizeof(*c)); c->sky[0] = 1; }
	for (int x = 6; x <= 14; x++) for (int y = 6; y <= 12; y++) {
		GiCell *c = cells + giIndex(x, y, 17, n);
		c->albedo[0] = .8f; c->albedo[1] = .06f; c->albedo[2] = .01f;
	}
	publish(g, cells, gp);
	for (int i = 0; i < 64*64; i++) map[i] = .25f;
	[testCloudShadow replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:map bytesPerRow:64*2];
	clouds0[2] = 1;
	const float modes[3] = {0, 3, 6};
	const char *modeNames[3] = {"no window guide", "live donors (mode 3)", "donor cache (mode 6)"};
	for (int m = 0; m < 3; m++) {
		GiPixelParams q = p;
		q.sky = (simd_float4){1e-8f, 1e-8f, 1e-8f, 0};
		q.sun = (simd_float4){2, 1.5f, .8f, modes[m]};
		q.lightDir = (simd_float4){0, .8660254f, -.5f, 0};
		q.settings = (simd_float4){1, 1, 1, 0};
		double sum[2] = {0};
		for (int on = 0; on < 2; on++) {
			for (int f = 0; f < 8; f++) {
				mc_gipixel_cloud_sun(s, on ? look : NULL, on ? (int)sizeof look : 0);
				q.control = (simd_uint4){1u | (1u << 21), 2, 9300u + f, f == 0};
				check(mc_gipixel_resolve(s, g, enc, scene, depth, &q) >= 1, "window sun paths");
				sum[on] += readMean(enc, s->raw, 0, 0);
			}
		}
		mc_gipixel_cloud_sun(s, NULL, 0);
		printf("LOOK_CLOUD_SUN window room, %s: wall red off %.6f on %.6f ratio %.4f (deck .25)\n", modeNames[m], sum[0] / 8, sum[1] / 8, sum[1] / sum[0]);
		check(sum[0] > 1e-5 && fabs(sum[1] / sum[0] - .25) < .003, "a room lit through a window under a deck of .25 receives a quarter of the window sun");
	}
	[testCloudShadow release]; testCloudShadow = nil;
}

// Emitting cubes keep the raster's face colour (mcopt.shade.ptgi.test.look.emitters, GI_LOOK_EMITTERS_ONLY; gi_pixel_compose,
// function constant 61), as primary lava does: a wall of glowing cubes in view under one composition, its pixels must come out
// as the raster wrote them, bit for bit, with the switch, and differ without it (the traced emission replaces the raster's
// glow there); a wall that does not emit composes the same with the switch on and off.
static void lookEmittersTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                             GiPixelParams p, GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	const int w = (int)scene.width, h = (int)scene.height;
	_Float16 *raster = malloc((size_t)w * h * 8);
	for (int i = 0; i < w * h; i++) {
		raster[4*i] = .9f + .1f * (i % 7); raster[4*i+1] = .35f; raster[4*i+2] = .12f; raster[4*i+3] = 1;
	}
	p.sky = (simd_float4){.2f,.25f,.3f,0}; p.sun = (simd_float4){0};
	p.settings = (simd_float4){1,0,0,2}; p.environment = (simd_float4){0};
	double changed[2][2] = {{0}};
	for (int emits = 0; emits < 2; emits++) {
		memset(cells, 0, n*n*n*sizeof(*cells));
		for (int z = 0; z < n; z++) for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
			GiCell *c = cells + giIndex(x, y, z, n);
			c->sky[0] = 1;
			if (z == 6) {
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .6f; c->albedo[3] = 1;
				if (emits) { c->emission[0] = 2.4f; c->emission[1] = 1.54f; c->emission[2] = .79f; c->emission[3] = 1; }
			}
		}
		publish(g, cells, gp);
		float *out[2];
		for (int on = 0; on < 2; on++) {
			mc_gipixel_look_emitters(s, on);
			filterUpload(enc, scene, raster, 8);
			p.control = (simd_uint4){1,1,7300,1};
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p) >= 1, "look emitters composition");
			out[on] = pixels(enc, scene);
		}
		mc_gipixel_look_emitters(s, 0);
		int kept = 0, total = 0, same = 0;
		for (int y = h/3; y < 2*h/3; y++) for (int x = w/4; x < 3*w/4; x++) {
			int i = x + y*w;
			total++;
			bool k = true, eq = true;
			for (int c = 0; c < 3; c++) {
				k = k && out[1][4*i+c] == (float)raster[4*i+c];
				eq = eq && out[1][4*i+c] == out[0][4*i+c];
			}
			kept += k; same += eq;
		}
		changed[emits][0] = (double)kept / total; changed[emits][1] = (double)same / total;
		printf("LOOK_EMITTERS wall %s: switch on keeps the raster colour on %.1f%% of the view's middle, equals the switch off on %.1f%%\n",
			emits ? "emitting" : "not emitting", 100 * changed[emits][0], 100 * changed[emits][1]);
		free(out[0]); free(out[1]);
	}
	free(raster);
	check(changed[1][0] > .99, "an emitting cube's face keeps the raster's colour with the switch");
	check(changed[1][1] < .5, "without the switch the traced emission replaces the raster's glow there");
	check(changed[0][1] == 1, "a face that does not emit composes the same with the switch on and off");
}
