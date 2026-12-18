// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include "fixture.h"

// GI_TRY=<mask> runs every resolve with the estimators compared in play, added together:
// 1 remembers visible lights, 8 reuses bounced light, 32 tries the filter changes; 41 sets them
// all. 2 (short rays) and 64 (the fast trace, now always on) were dropped: they change nothing.
static uint32_t giTrialsWithheld; // a check that compares a switch with its absence sets it itself
static uint32_t giTrials(void) {
	static int trials = -1;
	if (trials < 0) trials = getenv("GI_TRY") ? atoi(getenv("GI_TRY")) & 255 : 0;
	return (uint32_t)trials << 24;
}
// GI_ALSO=<words>: combinations of phase 2's switches. Every resolve also runs with the named switches on, as the game
// would set them: highlights, entities (control bits 12 and 13), shafts (the traced visibility volume), far (far range),
// rough, reflections, glass (with reflections), reference, detail (the compute filter's detail kernels, control bit 15), young (the young-history clamp at GI_YOUNG_STRENGTH, 1 by default), lightcache (the world-space light cache; GI_LIGHT_CACHE=3 with its bounce part), bouncescale (bounced light on GI_BOUNCE_SCALE percent of the texels, 25 by default). A check that toggles one of them itself compares it against
// itself, so combine a check only with switches it does not own. Every composed frame must be finite (COMBO lines). The
// shafts only fill the volume the mod's volumetric light reads later in the frame (no VL here): the GI frame is unchanged.
static float *pixels(Enc *e, id<MTLTexture> t);
static long giComboFrames, giComboNonFinite;
static bool giAlso(const char *word) {
	const char *list = getenv("GI_ALSO");
	if (!list) return false;
	size_t n = strlen(word);
	for (const char *c = strstr(list, word); c; c = strstr(c + 1, word))
		if ((c == list || c[-1] == ',' || c[-1] == ' ') && (c[n] == 0 || c[n] == ',' || c[n] == ' ')) return true;
	return false;
}
static void giComboReport(void) {
	printf("COMBO GI_ALSO=%s frames=%ld non_finite_texels=%ld\n", getenv("GI_ALSO"), giComboFrames, giComboNonFinite);
	if (giComboNonFinite) printf("FAIL a combination of switches gives non-finite frames\n");
	fflush(stdout);
	if (giComboNonFinite) _exit(1);
}
static int resolveWithTrials(GiPixel *s, GiState *gi, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                             const GiPixelParams *p) {
	GiPixelParams copy = *p;
	copy.control.x |= giTrials() & ~giTrialsWithheld;
	if (!getenv("GI_ALSO")) return mc_gipixel_resolve(s, gi, enc, scene, depth, &copy);
	if (!giComboFrames) atexit(giComboReport);
	if (giAlso("highlights")) copy.control.x |= GI_TEST_HIGHLIGHTS;
	if (giAlso("entities")) copy.control.x |= GI_TEST_ENTITY_LIGHTS;
	if (giAlso("detail")) copy.control.x |= GI_TEST_DETAIL;
	if (giAlso("lightedits")) copy.control.x |= GI_TEST_LIGHT_EDITS;
	if (giAlso("shafts")) mc_gipixel_shafts(s, 1, 1);
	if (giAlso("far")) mc_gipixel_far_range(s, 1);
	if (giAlso("rough")) mc_gipixel_rough_reflections(s, 1);
	if (giAlso("reflections") || giAlso("glass")) mc_gipixel_reflections(s, 1);
	if (giAlso("glass")) mc_gipixel_glass_reflections(s, 1);
	if (giAlso("reference")) mc_gipixel_reference(s, 1);
	// (the materials' native side only: the material cells a game build writes come from Java)
	if (giAlso("materials")) mc_gipixel_materials(s, 1);
	if (giAlso("lookemitters")) mc_gipixel_look_emitters(s, 1);
	if (giAlso("bouncereuse")) copy.control.x |= GI_TEST_BOUNCE_RESERVOIRS;
	// (3: with its bounce part. Each history reset counts as another level, which empties the table: the checks publish
	// unrelated scenes one after the other with no edit announced, which the game never does, and a node of an earlier
	// scene on the same plane would otherwise keep its light, the longer the fewer paths feed it.)
	static int comboWorld = 1;
	if (giAlso("lightcache")) mc_gipixel_light_cache(s, getenv("GI_LIGHT_CACHE") ? atoi(getenv("GI_LIGHT_CACHE")) : 1, comboWorld += copy.control.w != 0);
	if (giAlso("bouncescale")) mc_gipixel_bounce_scale(s, getenv("GI_BOUNCE_SCALE") ? atoi(getenv("GI_BOUNCE_SCALE")) : 25);
	if (giAlso("young")) mc_gipixel_young_clamp(s, getenv("GI_YOUNG_STRENGTH") ? (float)atof(getenv("GI_YOUNG_STRENGTH")) : 1);
	int result = mc_gipixel_resolve(s, gi, enc, scene, depth, &copy);
	if (scene.pixelFormat == MTLPixelFormatRGBA16Float) {
		float *v = pixels(enc, scene);
		for (size_t i = 0; i < 4 * scene.width * scene.height; i++) giComboNonFinite += !isfinite(v[i]);
		free(v);
		(void)mc_frame_cmd(enc); // (the read committed the frame: the caller's finish commits an empty one)
	}
	giComboFrames++;
	return result;
}
#define mc_gipixel_resolve resolveWithTrials

static void fill(Enc *e, id<MTLTexture> t, const void *values, int bytes) {
	int pitch = (int)((t.width * bytes + 255) & ~255);
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	for (int y = 0; y < t.height; y++)
		for (int x = 0; x < t.width; x++)
			memcpy((char *)b.contents + y * pitch + x * bytes, values, bytes);
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromBuffer:b
	           sourceOffset:0
	      sourceBytesPerRow:pitch
	    sourceBytesPerImage:pitch * t.height
	             sourceSize:MTLSizeMake(t.width, t.height, 1)
	              toTexture:t
	       destinationSlice:0
	       destinationLevel:0
	      destinationOrigin:MTLOriginMake(0, 0, 0)];
	[c endEncoding];
	[b release];
}
static double readMean(Enc *e, id<MTLTexture> t, int channel, int lowBand) {
	int pitch = (int)((t.width * 8 + 255) & ~255);
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromTexture:t
	                 sourceSlice:0
	                 sourceLevel:0
	                sourceOrigin:MTLOriginMake(0, 0, 0)
	                  sourceSize:MTLSizeMake(t.width, t.height, 1)
	                    toBuffer:b
	           destinationOffset:0
	      destinationBytesPerRow:pitch
	    destinationBytesPerImage:pitch * t.height];
	[c endEncoding];
	finish(e);
	double sum = 0;
	int count = 0;
	for (int y = t.height / 3; y < (lowBand ? t.height / 2 : t.height * 2 / 3); y++)
		for (int x = t.width / 4; x < t.width * 3 / 4; x++) {
			float v = ((_Float16 *)((char *)b.contents + y * pitch))[4 * x + channel];
			check(isfinite(v), "finite output");
			sum += v;
			count++;
		}
	[b release];
	return sum / count;
}
static float *pixels(Enc *e, id<MTLTexture> t) {
	int pitch = (int)((t.width * 8 + 255) & ~255);
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromTexture:t
	                 sourceSlice:0
	                 sourceLevel:0
	                sourceOrigin:MTLOriginMake(0, 0, 0)
	                  sourceSize:MTLSizeMake(t.width, t.height, 1)
	                    toBuffer:b
	           destinationOffset:0
	      destinationBytesPerRow:pitch
	    destinationBytesPerImage:pitch * t.height];
	[c endEncoding];
	finish(e);
	float *v = calloc(t.width * t.height * 4, sizeof(float));
	for (int y = 0; y < t.height; y++)
		for (int x = 0; x < t.width * 4; x++) {
			float q = ((_Float16 *)((char *)b.contents + y * pitch))[x];
			check(isfinite(q), "finite image");
			v[(y * t.width * 4) + x] = q;
		}
	[b release];
	return v;
}
// The fallback filter shares the output and scratch images. Its writes must
// never change the all-diffuse material guides consumed by the neural scaler.
static void checkConstantDenoiserGuides(Enc *enc, GiPixel *s) {
	if (!s->denoiser) {
		check(!s->specular && !s->roughness, "compute-only path releases unused MetalFX guides");
		return;
	}
	id<MTLTexture> textures[] = {s->specular, s->roughness};
	for (int i = 0; i < 2; i++) {
		id<MTLTexture> texture = textures[i];
		NSUInteger bytes = i == 0 ? 8 : 1;
		NSUInteger pitch = (texture.width * bytes + 255) & ~255ul;
		id<MTLBuffer> copy = [s->device newBufferWithLength:pitch * texture.height options:MTLResourceStorageModeShared];
		id<MTLBlitCommandEncoder> blit = [mc_frame_cmd(enc) blitCommandEncoder];
		[blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
		           sourceSize:MTLSizeMake(texture.width, texture.height, 1) toBuffer:copy destinationOffset:0
		   destinationBytesPerRow:pitch destinationBytesPerImage:pitch * texture.height];
		[blit endEncoding];
		finish(enc);
		for (NSUInteger y = 0; y < texture.height; y++) {
			const uint8_t *row = (const uint8_t *)copy.contents + y * pitch;
			for (NSUInteger x = 0; x < texture.width * bytes; x++)
				check(row[x] == (i == 0 ? 0 : 255), "all diffuse guide pixels retain their initialized value");
		}
		[copy release];
	}
}
static float motionX(Enc *enc, GiPixel *s) {
	id<MTLBuffer> mb = [enc->ctx->device newBufferWithLength:256 options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> blit = [mc_frame_cmd(enc) blitCommandEncoder];
	[blit copyFromTexture:s->motion
	                 sourceSlice:0
	                 sourceLevel:0
	                sourceOrigin:MTLOriginMake(s->w / 2, s->h / 2, 0)
	                  sourceSize:MTLSizeMake(1, 1, 1)
	                    toBuffer:mb
	           destinationOffset:0
	      destinationBytesPerRow:256
	    destinationBytesPerImage:256];
	[blit endEncoding];
	finish(enc);
	float x = ((_Float16 *)mb.contents)[0];
	[mb release];
	return x;
}
static void clearDepth(Enc *e, id<MTLTexture> depth, double z) {
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.depthAttachment.texture = depth;
	rp.depthAttachment.loadAction = MTLLoadActionClear;
	rp.depthAttachment.clearDepth = z;
	rp.depthAttachment.storeAction = MTLStoreActionStore;
	[[mc_frame_cmd(e) renderCommandEncoderWithDescriptor:rp] endEncoding];
}
static void savePpm(const char *file, float *rgb, int w, int h) {
	FILE *f = fopen(file, "wb");
	check(f != NULL, "image file");
	fprintf(f, "P6\n%d %d\n255\n", w, h);
	for (int y = h - 1; y >= 0; y--)
		for (int x = 0; x < w; x++)
			for (int c = 0; c < 3; c++) {
				float v = fmaxf(rgb[(y * w + x) * 4 + c], 0);
				unsigned char b = roundf(powf(v / (1 + v), 1 / 2.2f) * 255);
				fwrite(&b, 1, 1, f);
			}
	fclose(f);
}
static void doorway(GiCell *cells, int n, BOOL open) {
	memset(cells, 0, n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = 1;
				BOOL frame = z == 11 && (x < 7 || x > 13 || y <= 6 || y > 10 || !open);
				BOOL shell = z <= 11 && (x == 5 || x == 15 || z == 6 || y >= 12 || frame);
				if (y <= 6 || shell)
					c->albedo[3] = 1;
				if (y == 6 && z > 11) {
					c->albedo[0] = .9;
					c->albedo[1] = .015;
					c->albedo[2] = .01;
				}
			}
}
// Numerical reference for a single visible emitter. The other 128 equal-power point
// sources are physically behind the wall but remain eligible for sampling.
static double expectedEmitter(simd_float3 receiver, float height) {
	simd_float3 center = {10.5f, 9.5f, 10.5f};
	if (height == 0) {
		simd_float3 delta = center - receiver;
		double d2 = simd_length_squared(delta);
		return .8 * 2.4 * fmax(delta.z, 0) / (d2 * sqrt(d2));
	}
	center.y = 9 + .5f * height;
	simd_float3 extent = {1, height, 1};
	double sum = 0;
	const int steps = 12;
	for (int axis = 0; axis < 3; axis++)
		for (int sign = -1; sign <= 1; sign += 2) {
			simd_float3 faceCenter = center;
			faceCenter[axis] += .5f * sign * extent[axis];
			if ((receiver[axis] - faceCenter[axis]) * sign <= 0)
				continue;
			for (int v = 0; v < steps; v++)
				for (int u = 0; u < steps; u++) {
					simd_float3 q = faceCenter;
					q[(axis + 1) % 3] += ((u + .5f) / steps - .5f) * extent[(axis + 1) % 3];
					q[(axis + 2) % 3] += ((v + .5f) / steps - .5f) * extent[(axis + 2) % 3];
					simd_float3 delta = q - receiver;
					double d2 = simd_length_squared(delta);
					sum += (axis == 1 ? 1 : height) * fmax(delta.z, 0) * fmax(-delta[axis] * sign, 0) / (d2 * d2);
				}
		}
	return .8 * 2.4 * 1.5 * sum / (steps * steps);
}
static void directionalRows(void) {
	enum { side=16, tiles=2, shift=3 };
	GiCell *cells=calloc(side*side*side,sizeof(*cells));
	cells[giIndex(8,8,8,side)].albedo[3]=1;
	uint8_t *occupancy=NULL;
	GiReceiverPatch *patches=giReceiverPatches((GiGrid){NULL,cells},side,shift,tiles,&occupancy);
	check(patches!=NULL,"allocate receiver surface rows");
	for (int face=0;face<6;face++) {
		int axis=face/2, sign=(face&1)?1:-1;
		simd_int3 air={8,8,8};
		air[axis]+=sign;
		int tile=giIndex(air.x>>shift,air.y>>shift,air.z>>shift,tiles);
		GiReceiverPatch *patch=patches+6*tile+face;
		check(patch->count==1,"oriented receiver is indexed by its air-side tile");
		simd_double3 at=__builtin_convertvector(patch->sum,simd_double3);
		GiEmitterBin bins[2]={0};
		uint32_t occupied[2]={0,1};
		for(int i=0;i<2;i++) {
			simd_double3 light=at; light[axis]+=(i?1:-1)*sign*8;
			bins[i]=(GiEmitterBin){.flux=.5,.fluxPosition=light,.minimum=light,.maximum=light,.count=1};
		}
		GiLightBin row[2];
		giFillBinRow(row,bins,occupied,2,8,at,face,patch,NULL,0);
		check(row[1].probability>.95 && row[0].probability>=.025 && fabs(row[0].probability+row[1].probability-1)<1e-5 &&
		      row[0].cdf==row[0].probability && row[1].cdf==1,"hemisphere row favors visible side and preserves support");
	}
	simd_double3 start={4.5,8.5,8.5}, end={12.5,8.5,8.5};
	check(giBinVisibility(start,end-start,occupancy,side)>0 &&
	      giBinVisibility(start,end-start,occupancy,side)<.5,"opaque wall reduces sampling weight while preserving support");
	occupancy[giIndex(8,8,8,side)]=2;
	check(giBinVisibility(start,end-start,occupancy,side)==1,"unknown cells do not screen an emitter");
	free(occupancy); free(patches); free(cells);
}
static void manyLights(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                       GiCell *cells, GiParams *gp, float z, float height) {
	int n = gp->info[0];
	memset(cells, 0, n * n * n * sizeof(*cells));
	for (int y = 0; y < n; y++)
		for (int x = 0; x < n; x++)
			cells[giIndex(x, y, 6, n)].albedo[3] = 1;
	for (int y = 21; y < 29; y++)
		for (int x = 21; x < 29; x++)
			for (int dz = 0; dz < 2; dz++)
				cells[giIndex(x, y, 2 + dz, n)].emission[0] = 2.4f;
	GiCell *nearLight = cells + giIndex(10, 9, 10, n);
	nearLight->emission[0] = 2.4f;
	nearLight->albedo[3] = height == 0 ? 0 : height < 1 ? 4 : 1;
	nearLight->sky[3] = height < 1 ? height : 0;
	publish(g, cells, gp);
	uint32_t binCount = g->current.binCount;
	check(binCount > 1 && g->current.lightCount == 129 && g->current.directionalBins, "many-light oriented spatial table");
	directionalRows();
	p.sun = p.sky = (simd_float4){0};
	p.control = (simd_uint4){1, 1, 0, 1};
	p.settings = (simd_float4){0, 1, 0, 2};
	float *expected = calloc(s->w * s->h, sizeof(float));
	for (int y = s->h / 3; y < s->h * 2 / 3; y++)
		for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
			int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
			simd_float4 h = simd_mul(
			    p.invViewProj, (simd_float4){(rx + .5f) / p.screen.x * 2 - 1, (ry + .5f) / p.screen.y * 2 - 1, z, 1});
			simd_float3 q = h.xyz / h.w - p.grid.xyz;
			q.z += .003f;
			expected[x + y * s->w] = expectedEmitter(q, height);
		}
	double error[3] = {0};
	for (int spatial = 0; spatial <= 2; spatial++) {
		p.settings.w=spatial==2?3:2;
		g->current.binCount = spatial ? binCount : 0;
		double measured = 0, reference = 0;
		uint32_t count = 0;
		for (int frame = 0; frame < 64; frame++) {
			p.control.z = frame + 1024;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "many-light trace");
			float *sample = pixels(enc, s->raw);
			for (int y = s->h / 3; y < s->h * 2 / 3; y++)
				for (int x = s->w / 4; x < s->w * 3 / 4; x++) {
					int i = x + y * s->w;
					double value = sample[4 * i], delta = value - expected[i];
					measured += value;
					reference += expected[i];
					error[spatial] += delta * delta;
					count++;
				}
			free(sample);
		}
		error[spatial] /= count;
		printf("LIGHTS kind=%s proposal=%s mean=%.8f reference=%.8f mse=%.8f\n", height == 0 ? "point" : height < 1 ? "shallow" : "area",
		       spatial==2 ? "oriented" : spatial ? "spatial" : "global", measured / count, reference / count, error[spatial]);
		check(fabs(measured / reference - 1) < .06, "selection preserves analytic emitted energy within 6 percent");
	}
	free(expected);
	check(error[1] < error[0] * .75, "spatial selection reduces the one-sample error by at least 25 percent");
	check(error[2] < error[1] * .5, "hemisphere selection reduces samples spent behind the receiver");
	if (height == 0) {
		id<MTLBuffer> original = [g->current.lightBins retain];
		cells[giIndex(8,8,6,n)].albedo[0] = .3;
		publish(g,cells,gp);
		check(g->current.lightBins == original,"color-only edit reuses the entire immutable light table");
		cells[giIndex(8,8,7,n)].albedo[3] = 1;
		publish(g,cells,gp);
		check(g->current.lightBins != original,"solid edit rebuilds receiver and occlusion weights");
		[original release];
		id<MTLBuffer> rebuilt = [g->current.lightBins retain];
		nearLight->emission[1] = .4;
		publish(g,cells,gp);
		check(g->current.lightBins != rebuilt,"light power edit rebuilds the selection table");
		[rebuilt release];
	}
}
// A vertical receiver sees an open sky hemisphere in front of a black absorbing
// wall. Exchanging just the interior and boundary skylight levels isolates the
// bounded-volume miss rule from visibility inside the captured geometry.
static void skylightBoundary(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                             GiPixelParams p, GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	memset(cells, 0, n * n * n * sizeof(*cells));
	for (int y = 0; y < n; y++)
		for (int x = 0; x < n; x++)
			cells[giIndex(x, y, 6, n)].albedo[3] = 1;
	p.settings = (simd_float4){1, 1, 0, 0};
	p.control = (simd_uint4){8, 1, 1234, 1};
	p.sun = (simd_float4){0};
	p.sky = (simd_float4){1, 1, 1, 0};
	double mean[2] = {0};
	for (int open = 0; open <= 1; open++) {
		for (int z = 0; z < n; z++)
			for (int y = 0; y < n; y++)
				for (int x = 0; x < n; x++) {
					bool boundary = x == 0 || y == 0 || z == 0 || x == n - 1 || y == n - 1 || z == n - 1;
					cells[giIndex(x, y, z, n)].sky[0] = boundary ? open : 1 - open;
				}
		publish(g, cells, gp);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "bounded skylight resolve");
		mean[open] = readMean(enc, s->raw, 0, 0);
	}
	printf("SKY_BOUNDARY exterior_dark=%.8f exterior_sky=%.8f\n", mean[0], mean[1]);
	check(mean[0] < 1e-6 && mean[1] > .1,
	      "escaped rays sample the exterior at the boundary instead of the interior light grid");
}
// Integrate a patterned, single-sided rectangular source on the back wall.
// The left half emits red; the blue right half is quarter strength. The other five faces
// use an identical base material but have no emission mask.
static void authoredLight(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                          GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	int n = gp->info[0];
	memset(cells, 0, n*n*n*sizeof(*cells));
	for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) cells[giIndex(x,y,6,n)].albedo[3] = 1;
	GiDetail detail = {.u = {1,0,0,0}, .v = {0,1,0,0}, .mean = {.5,0,.5,0}, .texture = {0,4,4,17}};
	uint32_t texels[20];
	for (int y = 0; y < 4; y++) {
		for (int x = 0; x < 4; x++) texels[4*y+x] = x < 2 ? 0xffff0000u : 0xff0000ffu;
		texels[16+y] = 0x4040ffffu;
	}
	check(mc_gi_details(g, &detail, 1, texels, 20), "authored emitter textures");
	GiCell *source = &cells[giIndex(10,9,10,n)];
	source->albedo[3] = 1;
	source->sky[3] = 1;
	source->emission[3] = 2;
	source->emission[0] = .5/6;
	source->emission[2] = (64.f/255)*.5/6;
	source->faces[4][0] = source->faces[4][2] = .5;
	source->faces[4][3] = 2;
	publish(g, cells, gp);
	check(g->current.lightCount == 1 && ((GiLight*)g->current.lights.contents)[0].distribution.w == 16,
	      "only the authored face enters the light distribution");
	p.settings = (simd_float4){0, 1, 0, 2};
	p.control = (simd_uint4){8, 2, 123, 1};
	p.sky = p.sun = (simd_float4){0};
	double reference[2] = {}, measured[2] = {};
	int pixelsRead = 0, frames = 12, samples = 32;
	for (int y = s->h/3; y < 2*s->h/3; y++) for (int x = s->w/4; x < 3*s->w/4; x++) {
		int rx = (x+.5f)*p.screen.x/s->w, ry = (y+.5f)*p.screen.y/s->h;
		simd_float4 h = simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
		simd_float3 receiver = h.xyz/h.w - p.grid.xyz;
		receiver.z += .003;
		for (int v = 0; v < samples; v++) for (int u = 0; u < samples; u++) {
			simd_float3 toLight = (simd_float3){10+(u+.5f)/samples,9+(v+.5f)/samples,10} - receiver;
			double d2 = simd_length_squared(toLight);
			int channel = u < samples/2 ? 0 : 1;
			double power = channel == 0 ? 1 : 64./255;
			reference[channel] += .8*1.5*power*toLight.z*toLight.z/(d2*d2*samples*samples);
		}
		pixelsRead++;
	}
	for (int frame = 0; frame < frames; frame++) {
		p.control.z++;
		check(mc_gipixel_resolve(s,g,enc,scene,depth,&p) == 1,"authored lamp resolve");
		float *rgb = pixels(enc,s->raw);
		for (int y = s->h/3; y < 2*s->h/3; y++) for (int x = s->w/4; x < 3*s->w/4; x++) {
			measured[0] += rgb[4*(x+y*s->w)];
			measured[1] += rgb[4*(x+y*s->w)+2];
		}
		free(rgb);
	}
	for (int ch=0; ch<2; ch++) {
		double value = measured[ch]/(pixelsRead*frames), truth = reference[ch]/pixelsRead;
		printf("AUTHORED %s measured=%.8f reference=%.8f\n",ch == 0 ? "red" : "blue",value,truth);
		check(fabs(value/truth - 1) < .02,"sampled and hit emissive texels preserve reference energy");
	}
	memcpy(source->faces[5],source->faces[4],sizeof(source->faces[4]));
	memset(source->faces[4],0,sizeof(source->faces[4]));
	publish(g,cells,gp);
	check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"back-facing authored emission");
	check(readMean(enc,s->raw,0,0) < 1e-6,"the unpainted reverse face emits no light");
}
// A stepped pool over a solid bed. Buried emitters must contribute no sampling
// probability, and the high cell's side starts at the adjacent liquid level.
static void fluidFaces(GiState *g, GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	memset(cells, 0, n*n*n*sizeof(*cells));
	for (int x = 9; x <= 12; x++) for (int z = 9; z <= 11; z++)
		for (int y = 5; y <= 8; y++) cells[giIndex(x,y,z,n)].albedo[3] = 1;
	for (int x = 10; x <= 11; x++) {
		for (int y = 6; y <= 9; y++) {
			GiCell *c = cells + giIndex(x,y,10,n);
			c->albedo[3] = 4;
			c->sky[3] = y < 9 ? 1 : x == 10 ? 2.f/9.f : 8.f/9.f;
			c->emission[0] = 2.4f;
		}
	}
	publish(g, cells, gp);
	check(g->current.lightCount == 2 && g->current.areaLightCount == 2, "only exposed liquid cells emit");
	GiLight *light = g->current.lights.contents;
	check((int)light[0].distribution.w == (1|8|16|32), "low liquid side abutting taller liquid is hidden");
	check((int)light[1].distribution.w == (1|2|8|16|32) && ((int)light[1].power.w & 15) == 2,
	      "tall liquid side starts at the neighboring fluid height");
	// Lower surface area 1 + 3*(2/9). Taller 1 + 3*(8/9) + (8-2)/9.
	float low = 1 + 3*2.f/9.f, high = 1 + 3*8.f/9.f + 6.f/9.f;
	check(fabs(light[0].areaDistribution.y - low/(low + high)) < 1e-6, "liquid selection tracks exposed area");
}
// GI_ALSO=fixed (guideWrite): as in the game, a frame that asks for the polished mirrors while the guides lack shader write
// draws without them, and the next begin makes the guides again with it (the documented one-frame restart). Cases that
// resolve mirror frames with no begin in between run that frame and begin first. (The raster depth the earlier cases left
// is copied into the new guide, as the world pass would draw it again.)
static void mirrorGuideRestart(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p) {
	if (!giAlso("fixed") || s->guideWrite) return;
	p.lightDir.w = 1;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) > 0, "a frame asking for the polished mirrors");
	finish(enc);
	id<MTLTexture> rasterDepth = [s->rasterDepth retain];
	check(mc_gipixel_begin_scaled(s, enc, s->allocW, s->allocH, s->renderW, s->renderH, s->scaleNumerator,
	                              s->scaleDenominator, s->skipMetalFX ? 2 : 0) != 0 && s->guideWrite,
	      "the next begin makes the guides again with shader write for the mirrors");
	id<MTLBlitCommandEncoder> copy = [mc_frame_cmd(enc) blitCommandEncoder];
	[copy copyFromTexture:rasterDepth toTexture:s->rasterDepth];
	[copy endEncoding];
	finish(enc);
	[rasterDepth release];
}
#include "filter.h"
#include "transmission.h"
#include "nearby_area.h"
#include "reflections.h"
#include "moving.h"
#include "emitteredits.h"
#include "water.h"
#include "environment.h"
#include "window.h"
#include "look.h"
#include "glasstint.h"
#include "lookreach.h"
#include "bounce.h"
#include "modeldonor.h"
#include "solar.h"
#include "lightvertices.h"
#include "areavertices.h"
#include "deeplight.h"
#include "deepsolar.h"
#include "emissivesampling.h"
#include "placed_light_colors.h"
#include "placed_light_groups.h"
#include "fractional.h"
#include "connected.h"
#include "end.h"
#include "relay.h"
#include "mirrorpoint.h"
#include "reuse.h"
#include "flash.h"
#include "pairedbounce.h"
#include "flicker.h"
#include "porch.h"
#include "specks.h"
#include "steady.h"
#include "weather.h"
#include "skysteps.h"
#include "hiddenedits.h"
#include "dooredits.h"
#include "lightedits.h"
#include "lampreach.h"
#include "energylamp.h"
#include "fence.h"
#include "furniture.h"
#include "robustness.h"
// Drop the caller's source and context while the compiler is working. Repeated
// clipped world lifetimes must leave the published renderer as the sole owner.
static intptr_t waitForPreparation(McGiPreparation *job, char *err, int cap) {
	double deadline = NSProcessInfo.processInfo.systemUptime + 120;
	intptr_t result;
	while ((result = mc_gipixel_take(job,err,cap)) == 0) {
		check(NSProcessInfo.processInfo.systemUptime < deadline,"background shader compilation completed");
		usleep(1000);
	}
	return result;
}

#include "upsampling.h"
#include "actorcoverage.h"
#include "railplacement.h"
#include "reusekeys.h"
#include "stagetimes.h"
#include "waterreflect.h"
#include "highlights.h"
#include "reference.h"
#include "shafts.h"
#include "translucent.h"
#include "foliagesway.h"
#include "panelight.h"
#include "entitylights.h"
#include "farrange.h"
#include "roughreflect.h"
#include "materials.h"
#include "asyncswap.h"
#include "glassreflect.h"
#include "refraction.h"
#ifndef GI_REFRACTION_BASE
#include "pair.h"
#endif
#include "player.h"
#include "playerwalk.h"
#ifdef GI_MIRROR_MOBS_BASE
// (to run GI_MIRROR_MOBS_ONLY against sources from before the mobs switch: it did not exist, so setting it does nothing)
static void mc_gipixel_reflection_actors(GiPixel *s, int on) { (void)s; (void)on; }
#endif
#ifndef GI_GLASS_BASE
#include "mirrormobs.h"
#endif
#include "dimensions.h"
#include "detail.h"
#include "young.h"
#include "looktotal.h"
#include "youngcompare.h"
#include "lookcost.h"
#include "lightcache.h"
#include "plantground.h"
// min() alone stores a NaN path sample at the 60000 ceiling, where the temporal history
// would hold it. A non-finite channel must contribute no light; finite ones keep the clamp.
static void checkStoredRadiance(Ctx *ctx, NSString *source) {
	NSString *kernel = @"\nkernel void testStoredRadiance(device const float *in [[buffer(0)]], device float4 *out [[buffer(1)]],\n"
		"                               uint i [[thread_position_in_grid]]) {\n"
		"  float a = in[2*i], b = in[2*i+1];\n"
		"  out[i] = float4(giStoredRadiance(float3(a / b, a, 70000.0 * b)), 0);\n}\n";
	MTLCompileOptions *options = [[MTLCompileOptions new] autorelease];
	options.languageVersion = MTLLanguageVersion3_0; // as giPixelBuild: the default math mode
	NSError *error = nil;
	id<MTLLibrary> library = [[ctx->device newLibraryWithSource:[source stringByAppendingString:kernel] options:options error:&error] autorelease];
	check(library != nil, error.localizedDescription.UTF8String);
	id<MTLComputePipelineState> pipeline = [[ctx->device newComputePipelineStateWithFunction:
		[[library newFunctionWithName:@"testStoredRadiance"] autorelease] error:&error] autorelease];
	check(pipeline != nil, error.localizedDescription.UTF8String);
	const float in[6] = {0, 0, 1, 0, 3, 2}; // 0/0 is NaN, 1/0 is infinite, 3/2 is finite
	id<MTLBuffer> input = [[ctx->device newBufferWithBytes:in length:sizeof(in) options:MTLResourceStorageModeShared] autorelease];
	id<MTLBuffer> output = [[ctx->device newBufferWithLength:3*sizeof(simd_float4) options:MTLResourceStorageModeShared] autorelease];
	id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:pipeline];
	[c setBuffer:input offset:0 atIndex:0];
	[c setBuffer:output offset:0 atIndex:1];
	[c dispatchThreads:MTLSizeMake(3,1,1) threadsPerThreadgroup:MTLSizeMake(3,1,1)];
	[c endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	const simd_float4 *r = output.contents;
	printf("STORED_RADIANCE nan=(%g %g %g) infinite=(%g %g %g) finite=(%g %g %g)\n",
	       r[0].x,r[0].y,r[0].z, r[1].x,r[1].y,r[1].z, r[2].x,r[2].y,r[2].z);
	check(r[0].x == 0 && r[0].y == 0 && r[0].z == 0, "a NaN channel stores no light");
	check(r[1].x == 0 && r[1].y == 1 && r[1].z == 0, "an infinite channel stores no light beside a finite one");
	check(r[2].x == 1.5f && r[2].y == 3 && r[2].z == 60000, "finite light keeps its value and ceiling");
}
static void checkPreparation(Ctx *ctx, NSString *source) {
	char err[4096] = {};
	for (int i=0; i<6; i++) {
		McGiPreparation *unused = mc_gipixel_prepare(ctx,source.UTF8String);
		check(unused!=nil,"start disposable shader preparation");
		mc_gipixel_end_prepare(unused);
	}
	// Give this ticket only a temporary context and heap-backed C string.
	Ctx temporary = {0};
	temporary.device = [ctx->device retain];
	char *text = strdup(source.UTF8String);
	double start = NSProcessInfo.processInfo.systemUptime;
	McGiPreparation *job = mc_gipixel_prepare(&temporary,text);
	double submitted = NSProcessInfo.processInfo.systemUptime;
	free(text);
	[temporary.device release];
	temporary.device = nil;
	intptr_t address = waitForPreparation(job,err,sizeof(err));
	check(address>0,err);
	mc_gipixel_end_prepare(job);
	GiPixel *s = (GiPixel *)address;
	check(s->device==ctx->device && giRayVariant(s,GI_DIFFUSE_KERNEL,0)!=NULL,"compiled state owns the correct device");
	printf("PREPARATION submit_ms=%.3f ready_ms=%.3f\n",1000*(submitted-start),1000*(NSProcessInfo.processInfo.systemUptime-start));
	// The one-path budget is the default, with or without prepared receivers (Metal
	// compute at a 2x-4x grid) and sun apertures. The first traced frame must find
	// each of those pipelines and the compute filter already built by the worker, also
	// without the absorption march for a scene with no glass or water (GI_RAY_NO_ABSORBERS).
	const uint32_t first[] = {GI_RAY_SINGLE_PATH, GI_RAY_SINGLE_PATH | GI_RAY_PREPARED_RECEIVER};
	for (unsigned i = 0; i < 8; i++) {
		uint32_t flags = first[i >> 1 & 1] | (i & 1 ? GI_RAY_APERTURES : 0) | (i & 4 ? GI_RAY_NO_ABSORBERS : 0);
		bool cached = false;
		for (GiRayVariant *v = s->variants; v; v = v->next)
			cached |= v->kernel == GI_DIFFUSE_KERNEL && v->flags == flags && v->ray.pipeline &&
			          (!(flags & GI_RAY_NO_ABSORBERS) || atomic_load(&v->ready));
		double before = NSProcessInfo.processInfo.systemUptime;
		GiRayPipeline *ray = giRayVariant(s,GI_DIFFUSE_KERNEL,flags);
		printf("FIRST_FRAME_VARIANT flags=0x%x prepared=%d request_ms=%.3f\n",flags,cached,
		       1000*(NSProcessInfo.processInfo.systemUptime-before));
		check(ray && ray->flags == flags,"default one-path variant specializes");
		check(cached,"default one-path variants are built before the first traced frame");
	}
	check(s->filter.attempted && s->filter.temporal && s->filter.spatial,"compute filter kernels are built before the first traced frame");
	mc_gipixel_free(s);
	job = mc_gipixel_prepare(ctx,"invalid shader source for failure propagation");
	check(waitForPreparation(job,err,sizeof(err))==-1 && strstr(err,"shader"),"compiler failure reaches the render thread");
	mc_gipixel_end_prepare(job);
}

// The game's deferred ray pipelines (GI_RAY_SYNC off): a preview's kernel, polished mirrors and the paired-bounce and
// many-light specializations are compiled by a worker; until then the frame draws as with the switch off (no kernel; the
// diffuse pipeline without the constant, whose control bits no shader reads), and the render thread compiles nothing.
static void checkDeferredCompiles(GiPixel *s) {
	giRaySync = 0;
	double stalls[3];
	mc_gipixel_stalls(stalls);
	bool pending = false;
	check(!giRayDeferred(s, GI_WATER_KERNEL, 0, &pending) && pending, "water mirror kernel deferred: none and pending at first");
	check(!mc_gipixel_mirrors(s), "polished mirrors off until their pipeline is ready");
	const uint32_t base = GI_RAY_SINGLE_PATH;
	const uint32_t extra[] = {GI_RAY_SECOND_PAIR, GI_RAY_MANY_LIGHTS, GI_RAY_SECOND_PAIR | GI_RAY_MANY_LIGHTS};
	for (int i = 0; i < 3; i++) {
		GiRayPipeline *ray = giRayVariant(s, GI_DIFFUSE_KERNEL, base | extra[i]);
		check(ray && ray->flags == base, "while compiling, the diffuse trace is the switch-off pipeline");
	}
	for (GiRayKernel k = GI_SHAFT_KERNEL; k <= GI_GLASS_LIGHT_KERNEL; k++) giRayDeferred(s, k, k == GI_ROUGH_KERNEL ? GI_RAY_CONDUCTORS : 0, NULL);
	giRayDeferred(s, GI_HIGHLIGHT_KERNEL, 0, NULL);
	mc_gipixel_stalls(stalls);
	check(stalls[0] == 0, "nothing compiled or waited for on the render thread");
	dispatch_group_wait(s->building, DISPATCH_TIME_FOREVER);
	check(giRayDeferred(s, GI_WATER_KERNEL, 0, &pending) && !pending, "water mirror kernel ready once built");
	check(mc_gipixel_mirrors(s), "polished mirrors on once built");
	for (int i = 0; i < 3; i++) {
		GiRayPipeline *ray = giRayVariant(s, GI_DIFFUSE_KERNEL, base | extra[i]);
		check(ray && ray->flags == (base | extra[i]), "once built, the diffuse trace has the switch's constants");
	}
	for (GiRayKernel k = GI_SHAFT_KERNEL; k <= GI_GLASS_LIGHT_KERNEL; k++)
		check(giRayDeferred(s, k, k == GI_ROUGH_KERNEL ? GI_RAY_CONDUCTORS : 0, NULL) != NULL, "every preview kernel builds off the render thread");
	check(giRayDeferred(s, GI_HIGHLIGHT_KERNEL, 0, NULL) != NULL, "highlight kernel builds off the render thread");
	mc_gipixel_stalls(stalls);
	check(stalls[0] == 0, "still nothing compiled on the render thread");
	// A required variant nobody prepared is no longer compiled on the render thread either (mcgihold.h): none while a worker
	// builds it, with the frame marked as waiting, and no stall counted.
	s->framePending = false;
	double before = NSProcessInfo.processInfo.systemUptime;
	check(giRayVariant(s, GI_DIFFUSE_KERNEL, GI_RAY_CONDUCTORS | GI_RAY_APERTURES) == NULL && s->framePending,
	      "a required variant still building: none, and the frame waits");
	double requestMs = 1000 * (NSProcessInfo.processInfo.systemUptime - before);
	mc_gipixel_stalls(stalls);
	check(stalls[0] == 0, "a required variant is not compiled on the render thread");
	dispatch_group_wait(s->building, DISPATCH_TIME_FOREVER);
	s->framePending = false;
	GiRayPipeline *built = giRayVariant(s, GI_DIFFUSE_KERNEL, GI_RAY_CONDUCTORS | GI_RAY_APERTURES);
	check(built && built->flags == (GI_RAY_CONDUCTORS | GI_RAY_APERTURES) && !s->framePending, "the required variant once built");
	// The fixtures' synchronous compile is still counted as a stall.
	giRaySync = 1;
	check(giRayVariant(s, GI_DIFFUSE_KERNEL, GI_RAY_CONDUCTORS) != NULL, "synchronous variant");
	mc_gipixel_stalls(stalls);
	check(stalls[0] == 1 && stalls[2] > 0, "a render-thread compile is counted");
	printf("DEFERRED ok: preview kernels, polished mirrors, estimator switches and required variants compile off the render thread "
	       "(request %.2f ms); one synchronous compile %.0f ms\n", requestMs, stalls[2]);
}

int main(int argc, char **argv) {
	@autoreleasepool {
		Ctx ctx = {0};
		ctx.device = MTLCreateSystemDefaultDevice();
		check(ctx.device != nil, "device");
		ctx.queue = [ctx.device newCommandQueue];
		printf("Device %s\n", ctx.device.name.UTF8String);
		fflush(stdout);
		check(argc > 1, "shader directory argument");
		NSString *dir = [NSString stringWithUTF8String:argv[1]];
		char err[8192] = {0};
		GiState *g = mc_gi_new(&ctx, err, sizeof err);
		check(g != NULL, err);
		NSString *source = fixtureShaders(dir);
#ifndef GI_REFRACTION_BASE
		if (getenv("GI_CAUSTICS_ONLY")) {
			causticsTest(ctx.device, dir);
			mc_gi_free(g); [ctx.queue release]; [ctx.device release];
			return 0;
		}
#endif
		if (getenv("GI_PREPARE_ONLY")) {
			checkPreparation(&ctx,source);
			checkStoredRadiance(&ctx,source);
			mc_gi_free(g); [ctx.queue release]; [ctx.device release];
			return 0;
		}
		GiPixel *s = mc_gipixel_new(&ctx, source.UTF8String, err, sizeof err);
		check(s != NULL, err);
		// GI_ALSO=fixed: mcopt.shade.ptgi.test.fixed.* as the game sets it (GI_FIXED=<bits>, default 1: guideWrite), from the
		// first allocation on (set once: the census case, roughreflect.h, turns its own bit on and off).
		if (giAlso("fixed")) mc_gipixel_fixed(s, getenv("GI_FIXED") ? atoi(getenv("GI_FIXED")) : 1);
		// GI_ALSO=entityshade: mcopt.shade.ptgi.test.entityShade on, as the game sets it with "Fast player shadows" on (off by
		// default there, and so here without it; GI_PLAYER_MOTION_ONLY and GI_PLAYER_WALK_ONLY set their own)
		if (giAlso("entityshade")) mc_gipixel_entity_shade(s, 1);
		// GI_ALSO=playerfeet: mcopt.shade.ptgi.test.playerFeet as the game sets it (on by default there; GI_PLAYER_SUN_FEET sets its own)
		if (giAlso("playerfeet")) mc_gipixel_player_feet(s, 1);
#ifndef GI_MIRROR_MOTION_BASE
		// GI_MIRROR_HISTORY=<frames>: the mirrors' history as the game sets it (mcopt.shade.ptgi.test.reflections.history: 8), for
		// the cost harnesses and the cases that do not set it themselves; unset, none (the mirrors as before).
		if (getenv("GI_MIRROR_HISTORY")) mc_gipixel_mirror_history(s, atoi(getenv("GI_MIRROR_HISTORY")));
#endif
		if (getenv("GI_VARIANTS_ONLY")) {
			for (unsigned bits=0;bits<32;bits++) {
				uint32_t flags=(bits&1 ? GI_RAY_APERTURES : 0) | (bits&2 ? GI_RAY_DISTANT : 0)
				              | (bits&4 ? GI_RAY_ACTORS : 0) | (bits&8 ? GI_RAY_CONDUCTORS : 0) | (bits&16 ? GI_RAY_MIRROR_POINTS : 0);
				GiRayPipeline *diffuse=giRayVariant(s,GI_DIFFUSE_KERNEL,flags);
				GiRayPipeline *mirror=giRayVariant(s,GI_MIRROR_KERNEL,flags);
				GiRayPipeline *filteredMirror = giRayVariant(s, GI_MIRROR_KERNEL, flags | GI_RAY_MIRROR_HISTORY);
				check(diffuse && mirror && filteredMirror && mirror != filteredMirror,
				      "all GI feature combinations specialize");
				check(diffuse==giRayVariant(s,GI_DIFFUSE_KERNEL,flags) &&
				      mirror==giRayVariant(s,GI_MIRROR_KERNEL,flags & ~(GI_RAY_APERTURES|GI_RAY_DISTANT)),
				      "diffuse and mirror pipeline caches reuse the correct variant");
				printf("VARIANT apertures=%u distant=%u actors=%u conductors=%u mirrorPoints=%u compiled\n",bits&1,(bits>>1)&1,(bits>>2)&1,(bits>>3)&1,(bits>>4)&1);
			}
			mc_gipixel_free(s);mc_gi_free(g);[ctx.queue release];[ctx.device release];
			return 0;
		}
		if (getenv("GI_ASYNC_ONLY")) {
			checkDeferredCompiles(s);
			mc_gipixel_free(s);mc_gi_free(g);[ctx.queue release];[ctx.device release];
			return 0;
		}
		int n = 32;
		GiCell *cells = calloc(n * n * n, sizeof(*cells));
		for (int z = 0; z < n; z++)
			for (int y = 0; y < n; y++)
				for (int x = 0; x < n; x++) {
					GiCell *c = &cells[giIndex(x, y, z, n)];
					c->sky[0] = 1;
					if (y <= 6 || x == 5 || x == 15 || z == 6) {
						c->albedo[0] = .8;
						c->albedo[1] = c->albedo[2] = y <= 6 ? .02 : .8;
						c->albedo[3] = 1;
					}
				}
		GiParams gp = {.dir = {0, 1, 0, 0}, .sun = {4, 4, 4, 0}, .sky = {.2, .25, .4, 0}, .info = {32, 0, 0, 0}};
		publish(g, cells, &gp);
		if (!getenv("GI_TIMING_ONLY") || getenv("GI_RECREATE_ONLY")) {
			// Resource reload replaces the scene owner while the lighting pipeline survives.
			GiState *reloaded = mc_gi_new(&ctx,err,sizeof(err));
			check(reloaded != NULL, "create replacement scene store");
			publish(reloaded,cells,&gp);
			check(reloaded->current.serial > g->current.serial, "a fresh scene cannot reuse the old cache revision");
			printf("RECREATE first=%llu replacement=%llu\n",g->current.serial,reloaded->current.serial);
			mc_gi_free(reloaded);
			if (getenv("GI_RECREATE_ONLY")) {
				free(cells); mc_gipixel_free(s); mc_gi_free(g); [ctx.queue release]; [ctx.device release];
				return 0;
			}
		}
		testGpu = [ctx.device newBufferWithLength:512 options:MTLResourceStorageModeShared];
		((float *)testGpu.contents)[44] = 1;
		Enc enc = {0};
		enc.ctx = &ctx;
		if (!getenv("GI_TIMING_ONLY") && !getenv("GI_PORTAL_ONLY") && !getenv("GI_CONDUCTOR_ONLY")) {
			fractionalPathCounts(&ctx,source);
			checkTransmission(&enc, source, 32);
			checkTransmission(&enc, source, 96);
		}
		int w = argc > 2 ? atoi(argv[2]) : 320, h = getenv("GI_HEIGHT") ? atoi(getenv("GI_HEIGHT")) : w * 2 / 3;
		int neural = argc >= 4 && !strcmp(argv[3], "raw") ? 0 : argc >= 4 && !strcmp(argv[3], "compute") ? 2 : 1;
		const char *divisor = argc > 4 ? argv[4] : "2";
		bool twoFifths = !strcmp(divisor, "2.5"), fraction = strchr(divisor, '/') != NULL;
		int numerator = twoFifths ? 2 : 1, denominator = twoFifths ? 5 : atoi(divisor);
		// n/d: the trace grid as that share of each axis (5/12 and 3/8 are the 42% and 37.5% steps)
		if (fraction) check(sscanf(divisor, "%d/%d", &numerator, &denominator) == 2 && numerator >= 1 && denominator >= numerator,
		                    "trace share n/d with n <= d");
		check(fraction || twoFifths || (*divisor && !divisor[1] && denominator >= 1 && denominator <= 4),
		      "trace divisor must be 1, 2, 2.5, 3, 4 or a share n/d");
		uint64_t extent = mc_gipixel_begin_scaled(s, &enc, w, h, w, h, numerator, denominator, 0);
		check(extent != 0, "GI guides created");
		int begin = s->denoiser ? 2 : 1;
		printf("begin=%d %dx%d, trace grid %dx%d\n", begin, w, h, s->w, s->h);
		fflush(stdout);
		check(s->w == (int)(((int64_t)w * numerator + denominator - 1) / denominator) &&
		      s->h == (int)(((int64_t)h * numerator + denominator - 1) / denominator) &&
		      (extent >> 32) == (uint32_t)s->w && (uint32_t)extent == (uint32_t)s->h,
		      "reported trace grid covers the full viewport");
		int filteredMethod = (begin == 2 && neural != 2) ? 2 : 3;
		float near = .1, far = 100;
		simd_float4x4 proj = {.columns = {{4.0f * h / w, 0, 0, 0},
		                                  {0, 4, 0, 0},
		                                  {0, 0, near / (far - near), -1},
		                                  {0, 0, near * far / (far - near), 0}}};
		float z = (near * far / (far - near)) / 9 - near / (far - near);
		GiPixelParams p = {.invViewProj = simd_inverse(proj),
		                   .prevViewProj = proj,
		                   .view = matrix_identity_float4x4,
		                   .projection = proj,
		                   .grid = {-10, -8.5, -16, 32},
		                   .lightDir = {0, 1, 0, 0},
		                   .sun = {4, 4, 4, 0},
		                   .sky = {.2, .25, .4, 0},
		                   .control = {1, 2, 0, 1},
		                   .screen = {w, h, 0, 0},
		                   .settings = {1, 1, 1, 0}};
		p.settings.z = neural;
		id<MTLTexture> scene = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h,
		                                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, @"test scene");
		id<MTLTexture> depth = giPixelTexture(s, MTLPixelFormatDepth32Float, w, h,
		                                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, @"test depth");
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.depthAttachment.texture = depth;
		rp.depthAttachment.loadAction = MTLLoadActionClear;
		rp.depthAttachment.clearDepth = z;
		rp.depthAttachment.storeAction = MTLStoreActionStore;
		[[mc_frame_cmd(&enc) renderCommandEncoderWithDescriptor:rp] endEncoding];
		_Float16 a[4] = {.8, .8, .8, 1}, base[4] = {.5, .5, .5, 1};
		uint16_t encoded = (5u << 11u) | 2047u; // +Z, full coverage
		memcpy(a + 3, &encoded, sizeof encoded);
		fill(&enc, s->material, a, 8);
		fill(&enc, s->rasterDepth, &z, 4);
		fill(&enc, s->replaced, base, 8);
		fill(&enc, scene, base, 8);
		finish(&enc);
		if (getenv("GI_ASYNC_SWAP_ONLY")) {
			asyncSwapTest(&ctx, source, g, &enc, scene, depth, p, a, base, z);
			return 0;
		}
		if (getenv("GI_STAGE_TIMES")) {
			stageTimes(s, g, &enc, scene, depth, p, neural ? filteredMethod : 1, a, base, z);
			skippedResolveTiming(s, g, &enc, scene, depth, p, neural ? filteredMethod : 1, w, h, numerator, denominator, a, base, z);
			return 0;
		}
		if (getenv("GI_REFERENCE_ONLY")) {
			referenceChecks(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_DETAIL_COST")) {
			detailCost(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_DETAIL_ONLY")) {
			detailCheck(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_YOUNG_COST")) {
			youngCost(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_YOUNG_ONLY")) {
			if (getenv("GI_YOUNG_COMPARE") && getenv("GI_YC_COST")) youngCompareCost(s, g, &enc, scene, depth, p, cells, &gp);
			else if (getenv("GI_YOUNG_COMPARE") && getenv("GI_YC_GROW")) youngGrow(s, g, &enc, scene, depth, p, cells, &gp);
			else if (getenv("GI_YOUNG_COMPARE")) youngCompare(s, g, &enc, scene, depth, p, cells, &gp);
			else youngCheck(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PLAYER_ONLY")) {
			checkPlayerStructure(&ctx, source);
			checkPlayerFrame(s, g, &enc, scene, depth, p, a, base, z);
			return 0;
		}
		if (getenv("GI_ACTOR_COVERAGE_ONLY")) {
			checkActorCoverage(s,g,&enc,scene,depth,p,z);
			return 0;
		}
		if (getenv("GI_MEMORY_MEAN_ONLY")) {
			lightMemoryMean(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_BOUNCE_TIMING_ONLY")) {
			bounceTiming(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PAIRED_BOUNCE_ONLY")) {
			pairedBounceCheck(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_SPECKS")) {
			speckComparison(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_HIDDEN_EDITS")) {
			hiddenEdits(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_DOOR_EDITS")) {
			doorEdits(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_ENERGY_LAMP_ONLY")) {
			energyLamp(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_LIGHT_EDITS")) {
			lightEdits(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_LAMP_REACH_ONLY")) {
			lampReach(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_SHAFTS_ONLY")) {
			if (getenv("GI_SHAFTS_COST")) shaftsCost(s, g, &enc, scene, depth, p, cells, &gp);
			else shaftsTest(s, g, &enc, scene, depth, p, cells, &gp, argv[1]);
			return 0;
		}
		if (getenv("GI_TRANSLUCENT_ONLY")) {
			if (getenv("GI_TRANSLUCENT_COST")) translucentCost(s, g, &enc, scene, depth, p, cells, &gp);
			else translucentTest(s, g, &enc, scene, depth, p, cells, &gp, argv[1]);
			return 0;
		}
		if (getenv("GI_FOLIAGE_SWAY_ONLY")) {
			foliageSwayTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PANE_LIGHT_ONLY")) {
			if (getenv("GI_PANE_LIGHT_COST")) paneLightCost(s, g, &enc, scene, depth, p, cells, &gp);
			else paneLightTest(s, g, &enc, scene, depth, p, cells, &gp, argv[1]);
			return 0;
		}
		if (getenv("GI_LOOK_CLOUD_SUN_ONLY")) {
			if (getenv("GI_LOOK_CLOUD_SUN_COST")) lookCloudSunCost(s, g, &enc, scene, depth, p, cells, &gp);
			else { lookCloudSunMirror(s, g, &enc, scene, depth, p, cells, &gp); lookCloudSunTest(dir, s, g, &enc, scene, depth, p, cells, &gp); lookCloudSunFar(s, g, &enc, scene, depth, p); }
			return 0;
		}
		if (getenv("GI_LOOK_EMITTERS_ONLY")) {
			lookEmittersTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_LOOK_GLASS_TINT_ONLY")) {
			lookGlassTintTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_LOOK_SKY_ONLY")) {
			lookSkyTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_LOOK_TOTAL_ONLY")) {
			lookTotalTest(s, g, &enc, scene, depth, p, cells, &gp, argv[1]);
			return 0;
		}
		if (getenv("GI_LOOK_REACH_ONLY")) {
			lookReachTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_FENCE_ONLY")) {
			checkFenceWindow(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_FURNITURE_COST")) {
			furnitureCost(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_FURNITURE_ONLY")) {
			checkFurniture(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_SKYSTEPS_ONLY")) {
			skySteps(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_WEATHER")) {
			weatherCheck(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_STEADY_SKY")) {
			steadySky(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_FLICKER_PORCH")) {
			porchComparison(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_FLICKER_ONLY")) {
			flickerValidation(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_FLASH_ONLY")) {
			flashStatistics(s, g, &enc, scene, depth, p, cells, &gp, z);
			return 0;
		}
		if (getenv("GI_ROBUST_ONLY")) {
			robustnessStatistics(s, g, &enc, scene, depth, p, &gp);
			return 0;
		}
		if (getenv("GI_ENTITY_LIGHTS") || getenv("GI_ENTITY_COST")) {
			entityLights(s, g, &enc, scene, depth, p, &gp, getenv("GI_ENTITY_COST") != NULL);
			return 0;
		}
		if (getenv("GI_ROBUST_COST")) {
			robustnessCost(s, g, &enc, scene, depth, p);
			return 0;
		}
		if (getenv("GI_STEADY_LIGHT_ONLY")) {
			steadyLightResponse(s, g, &enc, p, z);
			return 0;
		}
		if (getenv("GI_TEXTURE_ONLY")) {
			checkPrimaryTexture(s, g, &enc, p, scene, depth);
			return 0;
		}
		if (getenv("GI_FRAME_EDGE_ONLY")) {
			checkProjectionBoundary(s, g, &enc, scene, depth, p, 0);
			GiFarState *outer = mc_fargi_new(&ctx);
			connectionWorld(outer,false,false,68,false);
			check(mc_gipixel_set_far(s,outer), "attach the surrounding heightfield");
			// The camera faces straight down at an opaque, flat distant roof.
			p.view = (simd_float4x4){.columns={{1,0,0,0},{0,0,1,0},{0,-1,0,0},{0,0,0,1}}};
			p.grid.y = -9;
			uint16_t top = 0xc400u + (2u << 10) + 1023u;
			memcpy(a+3,&top,sizeof(top)); fill(&enc,s->material,a,8);
			checkProjectionBoundary(s, g, &enc, scene, depth, p, 2);
			mc_gipixel_set_far(s,NULL); mc_fargi_free(outer);
			return 0;
		}
		if (getenv("GI_ALTERNATE_MODEL_ONLY")) {
			alternateRailHistory(s,g,&enc,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_RAIL_SEAMS")) checkRailSeams(&ctx,source);
		if (getenv("GI_RAILS_ONLY")) {
			checkRailPlacement(s,g,&enc,scene,depth,p,cells,&gp);
			return 0;
		}
		if (getenv("GI_REUSE_EDITS")) {
			reuseKeyCases(&ctx,source);
			reuseEdits(s,g,&enc,scene,depth,p,cells,&gp);return 0;
		}
		if (getenv("GI_REUSE_COST")) {
			reuseCost(s,g,&enc,scene,depth,p,cells,&gp);return 0;
		}
		if (getenv("GI_REUSE_ONLY")) {
			reuseCorridor(s,g,&enc,scene,depth,p,cells,&gp);return 0;
		}
		if (getenv("GI_SELF_EMISSION_ONLY")) {
			check(mc_gipixel_resolve(s,g,&enc,scene,depth,&p)>=1,"create composition pipeline");
			finish(&enc);
			checkEmitterCoverage(s,g,&enc,scene,depth,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_UPSAMPLE_ONLY")) {
			check(mc_gipixel_resolve(s,g,&enc,scene,depth,&p)>=2,"create composition pipeline");
			finish(&enc);
			checkPreparedUpsample(s,g,&enc,scene,depth,p);
			checkThinUpsample(s,g,&enc,scene,depth,p);
			return 0;
		}
		if (getenv("GI_FILTER_ALLOCATION_ONLY")) {
			int flags[] = {0, 2, 2, 0, 2}, modes[] = {2, 2, 2, 1, 0};
			id<MTLTexture> raster = s->material;
			for (int i = 0; i < 5; i++) {
				@autoreleasepool {
					check(mc_gipixel_begin_scaled(s, &enc, w, h, w, h, numerator, denominator, flags[i]) != 0, "live filter allocation");
					check(s->material == raster, "switching filters preserves full-resolution raster attachments");
					check(!flags[i] || (!s->denoiser && !s->specular && !s->roughness), "no neural scaler or fixed textures in compute mode");
					fill(&enc,s->material,a,8);fill(&enc,s->rasterDepth,&z,4);
					p.settings.z = modes[i];
					p.control.w = 0;
					p.control.z++;
					int method = mc_gipixel_resolve(s,g,&enc,scene,depth,&p);
					check(method == (modes[i] == 0 ? 1 : modes[i] == 2 || !s->denoiser ? 3 : 2), "selected denoiser executed");
					check(s->lastReset == (i != 2), "filter changes reset history, unchanged allocations retain it");
					finish(&enc);
				}
				printf("FILTER-ALLOC phase=%d neural=%d method=%d guides_bytes=%lu device_bytes=%lu\n",i,
				       s->denoiser != nil,s->denoisedLast,s->specular.allocatedSize+s->roughness.allocatedSize,s->device.currentAllocatedSize);
			}
			return 0;
		}
		if (getenv("GI_POINT_GROUPS_ONLY")) {
			checkPlacedLightGroups(s,g,&enc,scene,depth,p,cells,&gp,z);
			checkIndirectPanel(s,g,&enc,scene,depth,p,cells,&gp,z,false);
			checkIndirectPanel(s,g,&enc,scene,depth,p,cells,&gp,z,true);
			return 0;
		}
		if (getenv("GI_FIXED_GUIDES_ONLY")) {
			checkConstantDenoiserGuides(&enc, s);
			int modes[] = {2, 2, 1, 2, 1};
			for (int i = 0; i < 5; i++) {
				p.settings.z = modes[i];
				p.control.z++;
				check(mc_gipixel_resolve(s,g,&enc,scene,depth,&p)>=2, "switch denoisers");
				checkConstantDenoiserGuides(&enc,s);
			}
			check(mc_gipixel_begin(s,&enc,w/2+4,h/2+8,w/2+4,h/2+8,1,0)>0, "resize constant denoiser guides");
			checkConstantDenoiserGuides(&enc,s);
			printf("PASS immutable denoiser material guides after switching methods and resizing\n");
			return 0;
		}
		if (getenv("GI_ENVIRONMENT_ONLY")) {
			directionalSkyTest(s,g,&enc,scene,depth,p,cells,&gp);
			return 0;
		}
		if (getenv("GI_DIMENSIONS_ONLY") || getenv("GI_DIMENSIONS_HASH")) {
			dimensionsTest(s,g,&enc,scene,depth,p,cells,&gp);
			return 0;
		}
		if (getenv("GI_END_ONLY")) {
			endSkyTest(s,g,&enc,scene,depth,p,cells,&gp);
			return 0;
		}
		if (getenv("GI_CONNECTED_ONLY")) {
			connectionTest(s,g,&enc,scene,depth,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_MOVING_ONLY")) {
			movingLightsTest(s, g, &enc, scene, depth, p, cells, &gp, z);
			return 0;
		}
		if (getenv("GI_DARK_REFLECTANCE_ONLY")) {
			checkDarkReflectance(s,g,&enc,scene,depth,p,cells,&gp,z,neural);
			return 0;
		}
		if (getenv("GI_CUT_ONLY")) {
			turnedWallHistory(s,g,&enc,scene,depth,p); return 0;
		}
		if (getenv("GI_FILTER_ONLY")) {
			filterEdges(s,&enc,p,z);
			return 0;
		}
		if (getenv("GI_PLACED_COLORS_ONLY")) {
			checkPlacedLightColors(s,g,&enc,scene,depth,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_ORIENTED_ONLY")) {
			manyLights(s,g,&enc,scene,depth,p,cells,&gp,z,0);
			manyLights(s,g,&enc,scene,depth,p,cells,&gp,z,1);
			manyLights(s,g,&enc,scene,depth,p,cells,&gp,z,3.f/9.f);
			checkNearbyArea(s,g,&enc,scene,depth,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_SEPARATED_EDITS")) {
			checkSeparatedEdits(s,g,&enc,scene,depth,p,cells,&gp);
			checkDistantShadowEdits(s,g,&enc,scene,depth,p,cells,&gp,z);
			checkDistantEmitterEdits(s,g,&enc,scene,depth,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_REMOTE_SHADOW_EDIT")) {
			checkDistantShadowEdits(s,g,&enc,scene,depth,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_REMOTE_LIGHT_EDIT")) {
			checkDistantEmitterEdits(s,g,&enc,scene,depth,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_DEEP_SOLAR_ONLY")) { checkSecondarySolar(s,g,&enc,scene,depth,p,cells,&gp,z); return 0; }
		if (getenv("GI_DEEP_LIGHT_ONLY")) { checkSecondaryLightConnection(s,g,&enc,scene,depth,p,cells,&gp,z); return 0; }
		if (getenv("GI_AREA_VERTICES_ONLY")) { areaVertexTest(s,g,&enc,scene,depth,p,cells,&gp,z); return 0; }
		if (getenv("GI_POINT_VERTICES_ONLY") || getenv("GI_MODEL_VERTICES_ONLY")) { pointBounceTest(s,g,&enc,scene,depth,p,cells,&gp,z); return 0; }
		if (getenv("GI_SOLAR_ONLY") || getenv("GI_MODEL_SOLAR_ONLY")) {
			solarPatchTest(s,g,&enc,scene,depth,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_WATER_REFLECT_COST")) {
			waterReflectionCost(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_FAR_COST")) {
			farRangeCost(s, g, &enc, scene, depth, p);
			return 0;
		}
		if (getenv("GI_FAR_RANGE")) {
			farRangeTest(s, g, &enc, scene, depth, p);
			return 0;
		}
		if (getenv("GI_EDGE_FADE")) {
			edgeFadeTest(s, g, &enc, scene, depth, p);
			return 0;
		}
		if (getenv("GI_MATERIALS_ONLY") || getenv("GI_MATERIALS_PNG") || getenv("GI_MATERIALS_COST")) {
			materialsTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_ROUGH_ONLY") || getenv("GI_ROUGH_COST") || getenv("GI_ROUGH_PNG")) {
			roughReflectionTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_GLASS_HASH")) {
			glassHashes(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
#ifndef GI_GLASS_BASE
		if (getenv("GI_GLASS_SCALE_COST")) {
			glassScaleCost(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_GLASS_LIST_ONLY")) {
			glassListCase(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_GLASS_MOTION_ONLY") || getenv("GI_WATER_MOTION_ONLY")) {
			glassMotion(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_GLASS_REFLECT_COST")) {
			glassReflectionCost(s, g, &enc, scene, depth, p, cells, &gp, dir);
			return 0;
		}
		if (getenv("GI_GLASS_PICTURES")) {
			glassPictures(s, g, &enc, scene, depth, p, cells, &gp, getenv("GI_GLASS_PICTURES"));
			return 0;
		}
		if (getenv("GI_GLASS_REFLECT_ONLY")) {
			glassReflectionTest(s, g, &enc, scene, depth, p, cells, &gp, dir);
			return 0;
		}
#endif
		if (getenv("GI_PLAYER_POOL_COST")) {
			checkPlayerPoolCost(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PLAYER_FIGURE_ONLY")) {
			checkPlayerFigure(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PLAYER_LOOK_ONLY")) {
			checkPlayerLook(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
#ifndef GI_GLASS_BASE
		if (getenv("GI_PLAYER_GLASS_ONLY")) {
			checkPlayerGlass(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PLAYER_MATCH_ONLY")) {
			checkPlayerMatch(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
#endif
		if (getenv("GI_PLAYER_REUSE_ONLY")) {
			checkPlayerReuse(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PLAYER_LIT_ONLY")) {
			checkPlayerLit(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
#ifndef GI_GLASS_BASE
		if (getenv("GI_MIRROR_MOBS_ONLY")) {
			checkMirrorMobs(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_MIRROR_MOBS_COST")) {
			mirrorMobsCost(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
#endif
		if (getenv("GI_PLAYER_LIGHT_COST")) {
			checkPlayerLightCost(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PLAYER_SUN_ONLY")) {
			checkPlayerSun(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PLAYER_WALK_ONLY")) {
			checkPlayerWalk(s, g, &enc, scene, depth, p, cells, &gp, source);
			return 0;
		}
		if (getenv("GI_PLAYER_MOTION_ONLY")) {
			checkPlayerMotion(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PLAYER_LIGHT_ONLY")) {
			checkPlayerLight(s, g, &enc, scene, depth, p, cells, &gp, z);
			return 0;
		}
		if (getenv("GI_PLAYER_POOL_ONLY")) {
			checkPlayerPool(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PLANT_GROUND_ONLY") || getenv("GI_PLANT_GROUND_HASH") || getenv("GI_PLANT_GROUND_COST")) {
			plantGroundTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_LIGHT_CACHE_ONLY") || getenv("GI_LIGHT_CACHE_HASH")) {
			lcShaderDir = dir;
			lightCacheTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_WATER_REFLECT_ONLY")) {
			waterReflectionTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_REFRACTION_HASH")) {
			refractionHash(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
#ifndef GI_REFRACTION_BASE
		if (getenv("GI_REFRACTION_ONLY")) {
			refractionTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PAIR_ONLY")) {
			pairTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_REFRACTION_COST")) {
			refractionCost(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
#endif
		if (getenv("GI_MIRROR_HISTORY_ONLY")) {
			mirrorHistoryTest(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_BAFFLE_ONLY")) {
			checkBouncedWindow(s, g, &enc, scene, depth, p, cells, &gp, z);
			return 0;
		}
		if (getenv("GI_MIRROR_POINT_ONLY") || getenv("GI_MIRROR_POINT_COST")) {
			checkMirrorPoint(s,g,&enc,scene,depth,p,cells,&gp,z);
			return 0;
		}
		if (getenv("GI_CONDUCTOR_ONLY")) {
			checkSpecularRelay(s, g, &enc, scene, depth, p, cells, &gp, z);
			checkMirrorPoint(s, g, &enc, scene, depth, p, cells, &gp, z);
			checkMirrorChain(s, g, &enc, scene, depth, p, cells, &gp);
			return 0;
		}
		if (getenv("GI_PORTAL_ONLY")) {
			checkWindow(s, g, &enc, scene, depth, p, cells, &gp, z);
			return 0;
		}
		if (getenv("GI_HIGHLIGHTS_ONLY")) {
			highlightTest(s, g, &enc, scene, depth, p, cells, &gp, dir, source);
			return 0;
		}
		BOOL timings = getenv("GI_TIMING_ONLY") != NULL;
		if (timings)
			p.settings.y = 0;
		for (int i = 0; i < (timings ? 80 : 44); i++) {
			p.control.z = i;
			p.control.w = i == 0;
			check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == (neural ? filteredMethod : 1), "neural resolve");
			id<MTLCommandBuffer> cb = [enc.cmd retain];
			finish(&enc);
			if (i >= (timings ? 32 : 28))
				printf("FRAME %d %.3f ms\n", i, (cb.GPUEndTime - cb.GPUStartTime) * 1000);
			[cb release];
		}
		if (timings)
			return 0;
		if (neural) checkPreparedUpsample(s,g,&enc,scene,depth,p);
		float *noisy = pixels(&enc, s->raw), *filtered = pixels(&enc, neural ? s->output : s->raw);
		double red = readMean(&enc, neural ? s->output : s->raw, 0, 1),
		       green = readMean(&enc, neural ? s->output : s->raw, 1, 1);
		printf("DENOISED red %f green %f\n", red, green);
		check(red > green * 1.5, "red floor bounce remains in denoised wall");
		p.settings.x = 0;
		p.control.w = 1;
		p.control.x = 8;
		for (int i = 0; i < 16; i++) {
			p.control.z++;
			check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == (neural ? filteredMethod : 1), "zero bounce");
			p.control.w = 0;
			finish(&enc);
		}
		double zero = readMean(&enc, neural ? s->output : s->raw, 0, 1);
		printf("ZERO strength red %f\n", zero);
		check(zero < red * .6, "strength changes bounce, not sky");
		// Compare against an independently accumulated 64-sample reference, in a fixed receiver region.
		p.settings.x = 1;
		p.settings.z = 0;
		p.settings.y = 1;
		p.control.x = 8;
		int count = s->w * s->h * 4;
		float *reference = calloc(count, sizeof(float));
		for (int i = 0; i < 8; i++) {
			p.control.z = 100 + i;
			check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == 1, "reference resolve");
			finish(&enc);
			float *frame = pixels(&enc, s->raw);
			for (int j = 0; j < count; j++)
				reference[j] += frame[j] / 8;
			free(frame);
		}
		double rawError = 0, filteredError = 0;
		int samples = 0;
		for (int y = s->h / 3; y < s->h * 2 / 3; y++)
			for (int x = s->w / 4; x < s->w * 3 / 4; x++)
				for (int c = 0; c < 3; c++) {
					int i = (y * s->w + x) * 4 + c;
					rawError += pow(noisy[i] - reference[i], 2);
					filteredError += pow(filtered[i] - reference[i], 2);
					samples++;
				}
		printf("QUALITY raw_mse=%.6f denoised_mse=%.6f reduction=%.2fx\n", rawError / samples,
		       filteredError / samples, rawError / fmax(filteredError, 1e-10));
		if (neural)
			check(filteredError < rawError * .6, "neural denoising reduces error without losing colour bounce");
		if (getenv("GI_IMAGE_PREFIX")) {
			char file[2048];
			snprintf(file, sizeof file, "%s-raw.ppm", getenv("GI_IMAGE_PREFIX"));
			savePpm(file, noisy, s->w, s->h);
			snprintf(file, sizeof file, "%s-denoised.ppm", getenv("GI_IMAGE_PREFIX"));
			savePpm(file, filtered, s->w, s->h);
			snprintf(file, sizeof file, "%s-reference.ppm", getenv("GI_IMAGE_PREFIX"));
			savePpm(file, reference, s->w, s->h);
		}
		free(noisy);
		free(filtered);
		free(reference);
		// Depth disagreement: a later entity covers the terrain. Its base colour must be untouched.
		p.settings.y = 0;
		clearDepth(&enc, depth, z + .001);
		fill(&enc, scene, base, 8);
		check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == 1, "occluder resolve");
		finish(&enc);
		check(fabs(readMean(&enc, scene, 0, 0) - .5) < .001, "later opaque occluder keeps its colour");
		clearDepth(&enc, depth, z);
		p.settings.y = 1;
		// Known camera translation gives a known backwards motion vector in the GI raster grid.
		p.grid.x -= .25;
		simd_float4x4 translation = matrix_identity_float4x4;
		translation.columns[3].x = .25;
		p.prevViewProj = simd_mul(proj, translation);
		p.control.w = 0;
		check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == 1, "camera motion resolve");
		finish(&enc);
		float expected = proj.columns[0].x * .25 / 18 * s->w;
		check(fabsf(motionX(&enc, s) - expected) < .02, "backwards camera motion has correct sign and input-pixel scale");

		// Fill a single plane with an entity receiver. +Z octahedral normal quantizes to (64, 64).
		uint16_t entity = 0x8400u + 64u + (64u << 7u);
		memcpy(a+3, &entity, sizeof entity);
		fill(&enc, s->material, a, 8);
		p.prevViewProj = proj;
		p.movers = (simd_uint4){0,1,0,1};
		for (int i=0; i<2; i++) {
			check(mc_gipixel_resolve(s,g,&enc,scene,depth,&p) == 1, "entity appears on terrain");
			finish(&enc);
			check(i==0 ? motionX(&enc,s)>=s->w : fabs(motionX(&enc,s))<.01,
			      "reject stale terrain; reuse stable entity history");
		}
		p.movers.x=1;
		p.moverBounds[0]=(simd_float4){-100,-100,-100,0};
		p.moverBounds[1]=(simd_float4){100,100,100,0};
		p.moverBounds[2]=(simd_float4){.25,0,0,0};
		check(mc_gipixel_resolve(s,g,&enc,scene,depth,&p) == 1, "translated entity");
		finish(&enc);
		check(fabsf(motionX(&enc,s)+expected)<.02, "object translation reprojects to its previous location");
		p.movers.y=0;
		check(mc_gipixel_resolve(s,g,&enc,scene,depth,&p) == 1, "entity tracker unavailable");
		finish(&enc);
		check(motionX(&enc,s)>=s->w, "missing motion data rejects entity history");
		memcpy(a+3, &encoded, sizeof encoded);
		fill(&enc, s->material, a, 8);
		p.movers=(simd_uint4){0,0,0,1};
		check(mc_gipixel_resolve(s,g,&enc,scene,depth,&p) == 1, "entity leaves");
		finish(&enc);
		check(motionX(&enc,s)>=s->w, "newly revealed terrain rejects entity history");
		printf("ENTITY reprojection %.3f pixels, appearance/tracker loss/disocclusion rejected\n",expected);

		p.grid.x += .25;
		p.prevViewProj = proj;
		// With external lighting disabled, no light should be invented.
		p.sun = p.sky = (simd_float4){0, 0, 0, 0};
		p.control.w = 1;
		p.settings.w = 1;
		check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == 1, "unlit resolve");
		finish(&enc);
		check(readMean(&enc, s->raw, 0, 0) < 1e-6, "zero-light scene is black");
		// Nearby point proxy for a placed torch. Both direct light and a red floor bounce are visible.
		GiCell *torch = &cells[giIndex(10, 9, 9, n)];
		torch->emission[0] = 2.4;
		torch->emission[1] = 1.2;
		torch->emission[2] = .48;
		publish(g, cells, &gp);
		check(g->current.lightCount == 1, "local emitter distribution");
		p.settings.x = 0;
		check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == 1, "direct torch");
		finish(&enc);
		double direct = readMean(&enc, s->raw, 0, 0);
		p.settings.x = 1;
		check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == 1, "bounced torch");
		finish(&enc);
		double bounced = readMean(&enc, s->raw, 0, 0);
		printf("TORCH direct=%.5f with_bounce=%.5f\n", direct, bounced);
		check(direct > .02 && bounced > direct * 1.02, "torch lights surfaces and adds diffuse bounce");
		// The ray from the hidden source to the wall crosses one block of red glass.
		// The source and geometry are identical; absorption acts on the segment even though no glass draws into the
		// guides.
		p.settings.x = 0;
		for (int yy = 0; yy < n; yy++)
			for (int xx = 0; xx < n; xx++) {
				GiCell *c = cells + giIndex(xx, yy, 8, n);
				if (c->albedo[3] != 0)
					continue;
				c->sky[2] = 1;
				c->albedo[0] = .05;
				c->albedo[1] = 2;
				c->albedo[2] = 3;
			}
		publish(g, cells, &gp);
		check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == 1, "torch through colored glass");
		finish(&enc);
		double filteredRed = readMean(&enc, s->raw, 0, 0), filteredGreen = readMean(&enc, s->raw, 1, 0);
		printf("GLASS torch red=%.5f green=%.5f open_red=%.5f\n", filteredRed, filteredGreen, direct);
		check(filteredRed > direct * .7 && filteredRed < direct && filteredGreen < filteredRed * .15,
		      "colored transmission on a light visibility ray");
		checkWaterComposite(s, g, &enc, scene, depth, p, cells, &gp);
		for (int yy = 0; yy < n; yy++)
			for (int xx = 0; xx < n; xx++)
				cells[giIndex(xx, yy, 8, n)].sky[2] = 0;
		p.settings.x = 1;
		// An abrupt exposure change must remain finite in the half-float HDR scene target.
		((float *)testGpu.contents)[44] = 100000;
		check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == 1, "high exposure resolve");
		finish(&enc);
		float *exposed = pixels(&enc, scene);
		free(exposed);
		((float *)testGpu.contents)[44] = 1;
		// An opaque dividing wall blocks both direct and indirect paths to the torch.
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = &cells[giIndex(x, y, 8, n)];
				c->albedo[0] = c->albedo[1] = c->albedo[2] = .8;
				c->albedo[3] = 1;
			}
		publish(g, cells, &gp);
		check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) == 1, "blocked torch resolve");
		finish(&enc);
		check(readMean(&enc, s->raw, 0, 0) < 1e-5, "no torch light leaks through solid wall");
		// The raster inputs show only the white wall. A black shelter encloses it, except for a
		// doorway facing a sunlit red floor outside. Closing the doorway removes every such path.
		p.settings = (simd_float4){1, 1, 1, 2};
		p.sun = (simd_float4){4, 4, 4, 0};
		p.sky = (simd_float4){0};
		p.control.x = 1;
		p.control.y = 2;
		doorway(cells, n, YES);
		publish(g, cells, &gp);
		p.control.w = 1;
		for (int i = 0; i < 48; i++) {
			p.control.z++;
			check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) >= 2, "open doorway");
			p.control.w = 0;
			finish(&enc);
		}
		double openRed = readMean(&enc, s->output, 0, 0), openGreen = readMean(&enc, s->output, 1, 0);
		check(openRed > .01 && openRed > openGreen * 10, "offscreen floor lights the wall through the opening");
		doorway(cells, n, NO);
		publish(g, cells, &gp);
		for (int i = 0; i < 48; i++) {
			p.control.z++;
			check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) >= 2, "closed doorway");
			finish(&enc);
			if (i == 0)
				printf("CLOSED_TRACE frame=%d output=%.7f raw=%.7f activeReactivity=%d\n", i,
				       readMean(&enc, s->output, 0, 0), readMean(&enc, s->raw, 0, 0), s->editFrames);
		}
		double closedRaw = readMean(&enc, s->raw, 0, 0), closedDenoised = readMean(&enc, s->output, 0, 0);
		printf("DOORWAY open_red=%.8f open_green=%.8f closed_raw_red=%.8f closed_denoised_red=%.8f\n", openRed,
		       openGreen, closedRaw, closedDenoised);
		check(closedRaw < 1e-6 && closedDenoised < .02 * openRed,
		      "closed door blocks transport and temporal history converges");
		// Terrain alpha now carries the upstream foliage motion signal through the normal composite.
		p.settings.y = 0;
		_Float16 foliage[4] = {.5, .5, .5, 2.375};
		fill(&enc, scene, foliage, 8);
		check(mc_gipixel_resolve(s, g, &enc, scene, depth, &p) >= 2, "foliage composite");
		finish(&enc);
		check(fabs(readMean(&enc, scene, 3, 0) - 2.375) < .0001, "preserve upstream foliage alpha");
		checkPlacedLightColors(s,g,&enc,scene,depth,p,cells,&gp,z);
		checkPlacedLightGroups(s,g,&enc,scene,depth,p,cells,&gp,z);
		checkIndirectPanel(s,g,&enc,scene,depth,p,cells,&gp,z,false);
		checkIndirectPanel(s,g,&enc,scene,depth,p,cells,&gp,z,true);
		manyLights(s, g, &enc, scene, depth, p, cells, &gp, z, 0);
		manyLights(s, g, &enc, scene, depth, p, cells, &gp, z, 1);
		manyLights(s, g, &enc, scene, depth, p, cells, &gp, z, 3.f/9.f);
		checkNearbyArea(s,g,&enc,scene,depth,p,cells,&gp,z);
		fluidFaces(g, cells, &gp);
		authoredLight(s, g, &enc, scene, depth, p, cells, &gp, z);
		sparseEmitterTest(s, g, &enc, scene, depth, p, cells, &gp, z);
		connectionTest(s,g,&enc,scene,depth,p,cells,&gp,z);
		skylightBoundary(s, g, &enc, scene, depth, p, cells, &gp);
		directionalSkyTest(s, g, &enc, scene, depth, p, cells, &gp);
		endSkyTest(s,g,&enc,scene,depth,p,cells,&gp);
		checkSpecularRelay(s, g, &enc, scene, depth, p, cells, &gp, z);
		checkMirrorPoint(s, g, &enc, scene, depth, p, cells, &gp, z);
		checkWindow(s, g, &enc, scene, depth, p, cells, &gp, z);
		checkBouncedWindow(s, g, &enc, scene, depth, p, cells, &gp, z);
		solarPatchTest(s,g,&enc,scene,depth,p,cells,&gp,z);
		movingLightsTest(s, g, &enc, scene, depth, p, cells, &gp, z);
		// The mirror cases resolve frames with no begin in between (GI_ALSO=fixed: see mirrorGuideRestart).
		mirrorGuideRestart(s, g, &enc, scene, depth, p);
		mirrorTest(s, g, &enc, scene, depth, p, cells, &gp);
		mirrorHistoryTest(s, g, &enc, scene, depth, p, cells, &gp);
		checkMirrorChain(s, g, &enc, scene, depth, p, cells, &gp);
		filterEdges(s,&enc,p,z);
		checkConstantDenoiserGuides(&enc,s);
		// A resource resize starts with empty guides and cannot reuse the previous room's history.
		if (s->w<w && s->h<h) checkThinUpsample(s,g,&enc,scene,depth,p);
		checkEmitterCoverage(s,g,&enc,scene,depth,p,cells,&gp,z);
		checkDarkReflectance(s,g,&enc,scene,depth,p,cells,&gp,z,neural);
		check(mc_gipixel_begin(s, &enc, w + 2, h + 2, w + 2, h + 2, 2, 0) > 0, "resize targets");
		finish(&enc);
		check(s->reset && s->w == (w + 3) / 2, "resize resets denoising history");
		checkConstantDenoiserGuides(&enc,s);
		int allocatedW = w + 2, allocatedH = h + 2;
		id initialScaler = s->denoiser;
		check(mc_gipixel_begin(s, &enc, allocatedW, allocatedH, w * 9 / 10, h * 9 / 10, 2, 1) == begin,
		      "small DRS change");
		finish(&enc);
		check(s->denoiser == initialScaler && s->renderW == w * 9 / 10 && s->renderH == h * 9 / 10,
		      "small DRS change preserves MetalFX history and tracks viewport");
		check(mc_gipixel_begin(s, &enc, allocatedW, allocatedH, w / 2, h / 2, 2, 1) == begin, "large DRS change");
		finish(&enc);
		check(s->reset && s->w == (w / 2 + 1) / 2, "large DRS change reallocates the guide grid");
		check(mc_gipixel_begin(s, &enc, allocatedW, allocatedH, w / 2 + 6, h / 2, 2, 0) == begin, "fixed resolution");
		finish(&enc);
		check(s->w == (w / 2 + 7) / 2, "fixed resolution follows exact target size");
		// Both changes below fit the normal DRS hysteresis. A deliberate tier change
		// must allocate its exact grid, even when the two sizes happen to be nearby.
		uint64_t forty = mc_gipixel_begin_scaled(s, &enc, 197, 137, 197, 137, 2, 5, 3);
		finish(&enc);
		check((forty >> 32) == 79 && (uint32_t)forty == 55, "40% rounds odd axes up");
		id<MTLTexture> fortyRaw = s->raw;
		s->reset = 0;
		check(mc_gipixel_begin_scaled(s, &enc, 197, 137, 184, 127, 2, 5, 3) == forty &&
		      s->raw == fortyRaw && !s->reset && s->renderW == 184 && s->renderH == 127,
		      "40% retains its grid and history during small DRS changes");
		finish(&enc);
		// A brief or interrupted decrease keeps the compute history. Sustained pressure
		// under Auto must eventually honor the requested number of rays.
		for (int i=0; i<8; i++)
			check(mc_gipixel_begin_scaled(s,&enc,197,137,170,118,2,5,3) == forty, "short DRS drop keeps GI history");
		check(mc_gipixel_begin_scaled(s,&enc,197,137,197,137,2,5,3) == forty, "viewport recovery clears delayed resize");
		for (int i=0; i<11; i++)
			check(mc_gipixel_begin_scaled(s,&enc,197,137,170,118,2,5,3) == forty, "interrupted DRS pressure starts a new count");
		uint64_t reduced = mc_gipixel_begin_scaled(s,&enc,197,137,170,118,2,5,3);
		check((reduced >> 32) == 68 && (uint32_t)reduced == 48 && s->reset, "sustained compute DRS drop reduces traced pixels");
		finish(&enc);
		s->reset = 0;
		check(mc_gipixel_begin_scaled(s,&enc,197,137,181,125,2,5,3) == reduced && !s->reset,
		      "small DRS recovery preserves the new compute history");
		finish(&enc);
		uint64_t third = mc_gipixel_begin_scaled(s, &enc, 197, 137, 197, 137, 1, 3, 3);
		finish(&enc);
		check((third >> 32) == 66 && (uint32_t)third == 46 && s->reset, "33% after 40% clears history");
		// The 42% (5/12) and 37.5% (3/8) steps: exact grids rounded up, and a live switch between steps restarts the history.
		s->reset = 0;
		uint64_t fiveTwelfths = mc_gipixel_begin_scaled(s, &enc, 197, 137, 197, 137, 5, 12, 3);
		finish(&enc);
		check((fiveTwelfths >> 32) == 83 && (uint32_t)fiveTwelfths == 58 && s->reset, "42% after 33% rounds up and clears history");
		s->reset = 0;
		uint64_t threeEighths = mc_gipixel_begin_scaled(s, &enc, 197, 137, 197, 137, 3, 8, 3);
		finish(&enc);
		check((threeEighths >> 32) == 74 && (uint32_t)threeEighths == 52 && s->reset, "37.5% after 42% rounds up and clears history");
		s->reset = 0;
		check(mc_gipixel_begin_scaled(s, &enc, 197, 137, 190, 133, 3, 8, 3) == threeEighths && !s->reset,
		      "37.5% retains its grid and history during small DRS changes");
		finish(&enc);
		uint64_t lowGrid = mc_gipixel_begin_scaled(s,&enc,257,161,145,91,1,2,3);
		finish(&enc);
		for (int i=0; i<119; i++) {
			check(mc_gipixel_begin_scaled(s,&enc,257,161,185,117,1,2,3) == lowGrid, "brief DRS recovery retains ray history");
			finish(&enc);
		}
		uint64_t recoveredGrid = mc_gipixel_begin_scaled(s,&enc,257,161,185,117,1,2,3);
		check((recoveredGrid >> 32) == 77 && (uint32_t)recoveredGrid == 48 && s->reset, "persistent DRS recovery increases the ray budget in small steps");
		finish(&enc);
		s->reset = 0;
		for (int i=0; i<24; i++) {
			check(mc_gipixel_begin_scaled(s,&enc,257,161,145,91,1,2,3) == recoveredGrid && !s->reset,
			      "a return to the previous DRS budget preserves the newly grown grid");
			finish(&enc);
		}
		printf("PASS hardware PTGI: bounce, denoising, foreground rejection, motion vectors, torch visibility, "
		       "offscreen doorway, foliage alpha, resizing and DRS\n");

		mc_gipixel_free(s);
		mc_gi_free(g);
		free(cells);
		[scene release];
		[depth release];
		[testGpu release];
		[ctx.queue release];
	}
	return 0;
}
