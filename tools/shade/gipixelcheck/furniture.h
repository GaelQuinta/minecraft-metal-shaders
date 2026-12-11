// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_FURNITURE_ONLY=1 (check <shaders> 320 compute 2, GI_HEIGHT=200): furniture traced as the boxes of its outline
// (ShadeChunkGi.body, marked sky.w -1 as the scan marks it) under the sun, with the body present and absent.
//
// The view is the fixture's flat raster wall facing +z, its depth moved so the wall lies at grid z = 7.5, inside a layer
// of cells (z = 7) that holds the furniture, in front of a stone wall (z = 6); sky and a sun up and towards the camera light
// it, and nothing else is there.
//   hopper: the wall is a terrain surface on the front face of a narrower box (x 4/16 to 12/16 of each cell, z 7 to 7.5),
//           as a hopper's funnel or an anvil's waist is on its outline: its composed colour equals the one with no body
//           (the raster's: the body's model faces keep their raster light), within 3%;
//   bell:   the wall is an entity surface (a block entity's model) inside a taller box (z 7 to 7.75), as a bell hangs
//           inside its frame's box: its composed colour equals the one with no body, within 4%
//           (2.8% darker: from the surface moved forward by more than about .06 block, not from the box);
//   shadow: the wall at z = 7 is a terrain surface (stone behind it) with a layer of bodies a block in front of it
//           (z 8.25 to 8.75): its traced light falls to under a quarter of the light with no bodies, so furniture still
//           stops traced light for everything but its own surface.
//   chain:  the wall at z = 7 lit by a lamp a block in front of it, every other cell, with a chain between the two
//           hanging from the wall (z 7 to 9) as the scan builds it now: no body, so the wall's traced light, texel for
//           texel, is the light without a chain (GI_FURNITURE_CHAIN_BODY=1 builds the chain's 3/16 outline column as a body
//           as the scan did before: a dark plate with a bright centre around each chain, the bracket seen in the game).
//   panel:  at night, with no sky, shelves (a fallback body whose back is a plate 3/16 thick at its cell's face, z 7 13/16
//           to 8) seen from behind at z = 8, in every other column of cells, set in a wall whose columns between them stand
//           a block forward (solid cells at z 7 and 8, faces at z = 9, ordinary receivers beside the shelves on their side);
//           the raster lights both as vanilla's flood-filled block light does, the same on both sides of a block that lets
//           light through. "lit": lamps a block in front of the shelves, every other cell: the shelves' backs compose as
//           the raster's light, within 2%. "dark": the lamps behind the row (z 4) and a closed room in front of it (a solid
//           layer at z 12): the backs compose within 2% of the raster's light of the room's own wall there (the panel cell
//           a solid cube), where they kept the raster's light, lit as their other side. Both with the backs untraced, lit
//           from the traced light of the wall beside them (mcopt.shade.ptgi.test.bodyFaces 0, the default), and traced
//           (bodyFaces 1); and with bodyFaces 2 (the raster's light always) the dark backs keep the raster's light. The
//           dark room's ceiling glows faintly (0.01): the backs take its light as the walls around them do, not nothing.
//           "front": the shelves turned round, their compartments (the plate z 7 to 7 3/16 and its two ledges, to 7 5/16)
//           facing lamps a block away, seen at z = 7 3/16: they compose as the raster's light, within 3%.
//           GI_FURNITURE_COST=1 times the dark scene's frames for each bodyFaces value and with the shelves as cubes.
// Before the bodies were told apart, the hopper's surface took traced light in place of the raster's (about twice as
// bright here) and the bell's every ray ended on its own box (near black).
typedef enum { FURNITURE_HOPPER, FURNITURE_BELL, FURNITURE_SHADOW, FURNITURE_CHAIN, FURNITURE_PANEL_LIT, FURNITURE_PANEL_DARK,
               FURNITURE_PANEL_FRONT, FURNITURE_CASES } FurnitureCase;
static const char *furnitureNames[FURNITURE_CASES] = {"hopper", "bell", "shadow", "chain", "panel lit", "panel dark", "panel front"};
static bool furniturePanel(FurnitureCase which) { return which >= FURNITURE_PANEL_LIT && which <= FURNITURE_PANEL_FRONT; }
// The plane the panel case's view shows the shelves at: their backs at z = 8, or the front's compartments at z = 7 3/16.
static float furniturePanelPlane(FurnitureCase which) { return which == FURNITURE_PANEL_FRONT ? 7 + 3.f / 16 : 8; }
// The chain case's cells: a lamp at z 10 and a chain at z 7-8 in every other cell of x and y.
static bool furnitureChainCell(int x, int y) { return x % 2 == 0 && y % 2 == 0; }
static void furniturePublish(GiState *g, GiCell *cells, const GiParams *params, FurnitureCase which, bool body) {
	int n = params->info[0];
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	int layer = which == FURNITURE_SHADOW ? 8 : 7;
	bool chain = which == FURNITURE_CHAIN, panel = furniturePanel(which);
	// A panel case without its body has the room's own wall there: the panel cell a solid cube.
	bool cube = panel && !body && which != FURNITURE_PANEL_FRONT;
	// (the panels' wall columns, a block forward, are the odd columns of x)
	int lampLayer = which == FURNITURE_PANEL_DARK ? 4 : 10; // (the front case: lamps in front, as lit)
	if (chain) body = body && getenv("GI_FURNITURE_CHAIN_BODY"); // (as the scan builds a chain now: no body, the cell left empty)
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = panel ? 0 : 1; // the panels' night: no sky anywhere
				bool wallColumn = panel && (x & 1);
				if (panel ? (z == layer && (cube || wallColumn)) || (wallColumn && z == layer + 1) || (which == FURNITURE_PANEL_DARK && z == 12)
				          : z == 6) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
					c->albedo[3] = 1;
					c->sky[0] = 0;
					if (which == FURNITURE_PANEL_DARK && z == 12) { // a faintly glowing ceiling: the dark room's faint light
						c->emission[0] = c->emission[1] = c->emission[2] = .01f;
						c->emission[3] = 1;
					}
				}
				if ((chain || panel) && z == lampLayer && furnitureChainCell(x, y)) { // the lamp
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .8f;
					c->albedo[3] = 1;
					c->emission[0] = 2.4f;
					c->emission[1] = 1.9f;
					c->emission[2] = 1.2f;
					c->emission[3] = 1;
					c->sky[0] = 0;
				}
				if (body && (z == layer || (chain && z == 8)) && (!chain || furnitureChainCell(x, y)) && !wallColumn) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = panel ? .5f : .3f;
					c->albedo[3] = 2;
					c->sky[3] = -1; // ShadeChunkGi's mark of a fallback body
				}
			}
	GiCell *section = malloc(4096 * sizeof(*section));
	GiBox *boxes = malloc(1024 * sizeof(*boxes));
	check(section && boxes, "furniture section allocation");
	for (int z = 0; z < n; z += 16)
		for (int y = 0; y < n; y += 16)
			for (int x = 0; x < n; x += 16) {
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						memcpy(section + giIndex(0, dy, dz, 16), cells + giIndex(x, y + dy, z + dz, n), 16 * sizeof(*section));
				int count = 0;
				if (body && z == 0 && chain)
					for (int dz = 7; dz <= 8; dz++)
						for (int dy = 0; dy < 16; dy++)
							for (int dx = 0; dx < 16; dx++) {
								if (!furnitureChainCell(x + dx, y + dy)) continue;
								float cell = dx + 16 * (dy + 16 * dz);
								boxes[count++] = (GiBox){{dx + 6.5f / 16, dy + 6.5f / 16, dz, cell}, {dx + 9.5f / 16, dy + 9.5f / 16, dz + 1, 0}};
							}
				if (body && z == 0 && !chain)
					for (int dy = 0; dy < 16; dy++)
						for (int dx = 0; dx < 16; dx++) {
							if (panel && (dx & 1)) continue; // a wall column
							float cell = dx + 16 * (dy + 16 * layer);
							simd_float4 lo = {dx, dy, layer, cell}, hi = {dx + 1, dy + 1, layer + 1, 0};
							if (which == FURNITURE_HOPPER) { lo.x += .25f; hi.x -= .25f; hi.z = layer + .5f; }
							if (which == FURNITURE_BELL) hi.z = layer + .75f;
							if (which == FURNITURE_SHADOW) { lo.z = layer + .25f; hi.z = layer + .75f; }
							if (panel && which != FURNITURE_PANEL_FRONT) lo.z = layer + 13.f / 16; // a shelf's back plate
							if (which == FURNITURE_PANEL_FRONT) { // its front: the plate and the two ledges of its compartment
								hi.z = layer + 3.f / 16;
								boxes[count++] = (GiBox){lo, hi};
								lo.z = hi.z; hi.z = layer + 5.f / 16; hi.y = dy + 4.f / 16;
								boxes[count++] = (GiBox){lo, hi};
								lo.y = dy + 12.f / 16; hi.y = dy + 1;
							}
							boxes[count++] = (GiBox){lo, hi};
						}
				check(mc_gi_chunk_put_models(g, x / 16, y / 16, z / 16, section, count ? boxes : NULL, count, NULL, 0) > 0,
				      "furniture chunk upload");
			}
	free(boxes);
	free(section);
	check(mc_gi_chunks_submit(g, params) == 1, "build the furniture scene");
	int status = 0;
	for (int i = 0; i < 10000 && status == 0; i++) {
		status = mc_gi_poll_publish(g, 1);
		if (!status) usleep(1000);
	}
	check(status == 1, "furniture scene publication");
}
typedef struct { double composed, raw, wall; float *texels; } FurnitureLight; // texels: the raw luminance per texel, last 8 frames
// A panel case's view, pixel by pixel: 0 a shelf's back (or the solid cube in its place) at z = 8, 1 a wall column's face at
// z = 9, -1 a wall column's side (left out: no coverage).
static int furniturePanelPixel(GiPixelParams p, int x, int y, float z8, float z9) {
	simd_float4 h = simd_mul(p.invViewProj, (simd_float4){(x + .5f) / p.screen.x * 2 - 1, (y + .5f) / p.screen.y * 2 - 1, z9, 1});
	float column = h.x / h.w - p.grid.x;
	if ((int)floorf(column) & 1) return 1;
	h = simd_mul(p.invViewProj, (simd_float4){(x + .5f) / p.screen.x * 2 - 1, (y + .5f) / p.screen.y * 2 - 1, z8, 1});
	column = h.x / h.w - p.grid.x;
	return (int)floorf(column) & 1 ? -1 : 0;
}
// A texture written texel by texel (the panels' raster guides and depth).
static void furnitureUpload(Enc *e, id<MTLTexture> t, int bpp, GiPixelParams p, float z8, float z9,
                            void (*texel)(void *out, int kind, float z8, float z9)) {
	size_t pitch = t.width * bpp;
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:pitch * t.height options:MTLResourceStorageModeShared];
	for (NSUInteger y = 0; y < t.height; y++)
		for (NSUInteger x = 0; x < t.width; x++)
			texel((uint8_t *)b.contents + y * pitch + x * bpp, furniturePanelPixel(p, (int)x, (int)y, z8, z9), z8, z9);
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch * t.height
	       sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0
	destinationOrigin:MTLOriginMake(0, 0, 0)];
	[c endEncoding];
	[b release];
}
static void furniturePanelDepth(void *out, int kind, float z8, float z9) { *(float *)out = kind == 1 ? z9 : z8; }
static void furniturePanelMaterial(void *out, int kind, float z8, float z9) {
	_Float16 *v = out;
	v[0] = v[1] = v[2] = .8f;
	v[3] = 1;
	uint16_t guide = (5u << 11u) | (kind < 0 ? 0u : 2047u); // +Z terrain; a side, no coverage
	memcpy(v + 3, &guide, sizeof guide);
}
// The settled composed luminance over the middle of the view and the mean raw traced luminance of the valid texels, over
// the last 8 of 64 frames.
static FurnitureLight furnitureMeasure(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                       GiCell *cells, GiParams *world, FurnitureCase which, bool body, float raster) {
	const float near = .1f, far = 100,
	            distance = which == FURNITURE_SHADOW || which == FURNITURE_CHAIN ? 9 : furniturePanel(which) ? 16 - furniturePanelPlane(which) : 8.5f;
	float z = (near * far / (far - near)) / distance - near / (far - near);
	_Float16 a[4] = {.8, .8, .8, 1}, base[4] = {raster, raster, raster, 1};
	uint16_t guide = which == FURNITURE_BELL ? 0x8400u + 64u + (64u << 7u) : (5u << 11u) | 2047u; // +Z entity / terrain
	memcpy(a + 3, &guide, sizeof guide);
	furniturePublish(g, cells, world, which, body);
	bool panel = furniturePanel(which);
	const float z9 = (near * far / (far - near)) / 7 - near / (far - near);
	if (panel) {
		furnitureUpload(e, s->material, 8, p, z, z9, furniturePanelMaterial);
		furnitureUpload(e, s->rasterDepth, 4, p, z, z9, furniturePanelDepth);
		furnitureUpload(e, depth, 4, p, z, z9, furniturePanelDepth);
	} else {
		fill(e, s->material, a, 8);
		fill(e, s->rasterDepth, &z, 4);
		clearDepth(e, depth, z);
	}
	fill(e, s->replaced, base, 8);
	finish(e);
	signed char *kinds = NULL;
	if (panel) {
		kinds = malloc(scene.width * scene.height);
		for (int y = 0; y < (int)scene.height; y++)
			for (int x = 0; x < (int)scene.width; x++) kinds[x + y * scene.width] = (signed char)furniturePanelPixel(p, x, y, z, z9);
	}
	FurnitureLight out = {0};
	out.texels = calloc(s->w * s->h, sizeof(float));
	const int frames = 64, w = (int)scene.width, h = (int)scene.height;
	p.control = (simd_uint4){0, 2, 4400u + 97u * which, 1};
	for (int f = 0; f < frames; f++) @autoreleasepool {
		fill(e, scene, base, 8);
		p.control.z++;
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) >= 1, "furniture resolve");
		p.control.w = 0;
		if (f < frames - 8) continue;
		float *raw = pixels(e, s->raw);
		double sum = 0, count = 0;
		for (uint32_t i = 0; i < s->w * s->h; i++)
			if (raw[4 * i + 3] > .5f) {
				double y = .2126 * raw[4 * i] + .7152 * raw[4 * i + 1] + .0722 * raw[4 * i + 2];
				sum += y, count++;
				out.texels[i] += (float)(y / 8);
			} else out.texels[i] = -1;
		out.raw += (count ? sum / count : 0) / 8;
		free(raw);
		float *image = pixels(e, scene);
		double c = 0, total = 0, wall = 0, walls = 0;
		for (int y = h / 3; y < 2 * h / 3; y++)
			for (int x = w / 4; x < 3 * w / 4; x++) {
				float *q = image + 4 * (x + y * w);
				double v = .2126 * q[0] + .7152 * q[1] + .0722 * q[2];
				int kind = kinds ? kinds[x + y * w] : 0;
				if (kind == 0) c += v, total++;
				else if (kind == 1) wall += v, walls++;
			}
		out.composed += c / fmax(total, 1) / 8;
		out.wall += wall / fmax(walls, 1) / 8;
		free(image);
	}
	free(kinds);
	// The other checks use the fixture's wall at z = 7 again.
	const float back = (near * far / (far - near)) / 9 - near / (far - near);
	fill(e, s->rasterDepth, &back, 4);
	clearDepth(e, depth, back);
	finish(e);
	return out;
}
static void checkFurniture(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                           GiCell *cells, GiParams *gp) {
	simd_float3 sun = simd_normalize((simd_float3){.1f, .6f, .8f});
	GiParams world = *gp;
	world.dir[0] = sun.x; world.dir[1] = sun.y; world.dir[2] = sun.z;
	world.sun[0] = world.sun[1] = world.sun[2] = 4; world.sun[3] = 0;
	p.lightDir = (simd_float4){sun.x, sun.y, sun.z, 0};
	p.sun = (simd_float4){4, 4, 4, 0};
	p.sky = (simd_float4){.2f, .25f, .4f, 0};
	p.settings = (simd_float4){1, 0, p.settings.z, 3}; // composed as the game shows it
	FurnitureLight light[FURNITURE_CASES][2];
	// The panels' raster light: the author's light at the lit face, set from the traced light of a wall there (the lit
	// case's solid cube, composed as traced light) as the trace's lower end against his light in a lamp-lit hall (0.8,
	// GI_LOOK_TOTAL_ONLY), the same on both sides of the row as vanilla's flood fill.
	float panelRaster = .5f;
	FurnitureLight traced[3], always; // the panels with bodyFaces 1 (lit, dark, front), the dark one with bodyFaces 2
	GiParams nightWorld = world;
	nightWorld.sun[0] = nightWorld.sun[1] = nightWorld.sun[2] = 0;
	GiPixelParams night = p;
	night.sun = (simd_float4){0, 0, 0, 0};
	night.sky = (simd_float4){0, 0, 0, 0};
	for (int which = 0; which < FURNITURE_CASES; which++) {
		bool panel = furniturePanel(which);
		GiParams caseWorld = panel ? nightWorld : world; // the panels' night: no sun, no sky
		GiPixelParams q = panel ? night : p;
		for (int body = 0; body < 2; body++) {
			light[which][body] = furnitureMeasure(s, g, e, scene, depth, q, cells, &caseWorld, which, body, panel ? panelRaster : .5f);
			if (which == FURNITURE_PANEL_LIT && !body) panelRaster = (float)(light[which][0].composed / .8);
		}
		if (panel) {
			GiPixelParams t = night;
			t.moverBounds[61].w = 1;
			traced[which - FURNITURE_PANEL_LIT] = furnitureMeasure(s, g, e, scene, depth, t, cells, &nightWorld, which, true, panelRaster);
			if (which == FURNITURE_PANEL_DARK) {
				t.moverBounds[61].w = 2;
				always = furnitureMeasure(s, g, e, scene, depth, t, cells, &nightWorld, which, true, panelRaster);
			}
		}
		printf("FURNITURE %s: composed %.4f with the body, %.4f without (ratio %.3f); raw traced %.4f with, %.4f without%s\n",
		       furnitureNames[which], light[which][1].composed, light[which][0].composed,
		       light[which][1].composed / fmax(light[which][0].composed, 1e-9), light[which][1].raw, light[which][0].raw,
		       panel ? " (without: the panel cell a solid cube)" : "");
	}
	FurnitureLight *lit = light[FURNITURE_PANEL_LIT], *dark = light[FURNITURE_PANEL_DARK];
	printf("FURNITURE panel: raster light %.4f on both sides; the walls beside the shelves compose %.4f lit, %.4f dark\n",
	       panelRaster, lit[1].wall, dark[1].wall);
	printf("FURNITURE panel, backs untraced (bodyFaces 0): lit %.4f (%.3f of the raster light), dark %.4f against the room's wall "
	       "%.4f (%.3f of the raster light apart)\n", lit[1].composed, lit[1].composed / panelRaster, dark[1].composed,
	       dark[0].composed, (dark[1].composed - dark[0].composed) / panelRaster);
	FurnitureLight *front = light[FURNITURE_PANEL_FRONT];
	printf("FURNITURE panel front, compartments facing lamps: %.4f untraced (%.3f of the raster light), %.4f traced, bodyFaces 1 "
	       "(%.3f)\n", front[1].composed, front[1].composed / panelRaster, traced[2].composed, traced[2].composed / panelRaster);
	printf("FURNITURE panel, backs traced (bodyFaces 1): lit %.4f (%.3f), dark %.4f (%.3f apart); raster always (bodyFaces 2): "
	       "dark %.4f (%.3f of the raster light)\n", traced[0].composed, traced[0].composed / panelRaster, traced[1].composed,
	       (traced[1].composed - dark[0].composed) / panelRaster, always.composed, always.composed / panelRaster);
	for (int which = FURNITURE_HOPPER; which <= FURNITURE_BELL; which++)
		check(light[which][0].composed > 0 && fabs(light[which][1].composed / light[which][0].composed - 1) < (which == FURNITURE_BELL ? .04 : .03),
		      which == FURNITURE_HOPPER ? "a model face on its outline box keeps the light it has with no body (hopper)"
		                                : "a model inside its outline box keeps the light it has with no body (bell)");
	check(light[FURNITURE_SHADOW][0].raw > 0 && light[FURNITURE_SHADOW][1].raw < .25 * light[FURNITURE_SHADOW][0].raw,
	      "furniture still shades the wall behind it");
	// the chain: texel for texel, the wall's traced light with the chain against the light without it
	int texels = 0, apart = 0;
	double worst = 0, darkest = 1, brightest = 1;
	for (uint32_t i = 0; i < s->w * s->h; i++) {
		float with = light[FURNITURE_CHAIN][1].texels[i], without = light[FURNITURE_CHAIN][0].texels[i];
		if (with < 0 || without <= 1e-4f) continue;
		double ratio = with / without;
		texels++;
		apart += fabs(ratio - 1) > .1;
		worst = fmax(worst, fabs(ratio - 1));
		darkest = fmin(darkest, ratio);
		brightest = fmax(brightest, ratio);
	}
	printf("FURNITURE chain%s: %d wall texels, %d (%.1f%%) more than 10%% from the light without a chain, darkest %.3f, brightest %.3f "
	       "of it\n", getenv("GI_FURNITURE_CHAIN_BODY") ? " (its outline column as a body, as before)" : "", texels, apart,
	       100. * apart / fmax(texels, 1), darkest, brightest);
	check(texels > (int)(s->w * s->h) / 2 && light[FURNITURE_CHAIN][0].raw > 1e-3, "the lamps light the wall");
	check(fabs(light[FURNITURE_CHAIN][1].raw / light[FURNITURE_CHAIN][0].raw - 1) < .03 && apart <= texels / 100,
	      "a hanging chain leaves the wall it hangs from as lit as with no chain (no plate)");
	for (int k = 0; k < 2; k++) {
		const FurnitureLight *l = k ? &traced[0] : &lit[1], *d = k ? &traced[1] : &dark[1];
		check(lit[0].raw > 1e-3 && fabs(l->composed / panelRaster - 1) < .02,
		      k ? "a shelf's back lit by lamps in front of it keeps the raster's light (traced, bodyFaces 1)"
		        : "a shelf's back lit by lamps in front of it keeps the raster's light");
		check(fabs(d->composed - dark[0].composed) < .02 * panelRaster,
		      k ? "a shelf's back in a closed dark room, lamps only behind the row, is as dark as the room's wall (traced, bodyFaces 1)"
		        : "a shelf's back in a closed dark room, lamps only behind the row, is as dark as the room's wall");
	}
	check(fabs(always.composed / panelRaster - 1) < .02, "with bodyFaces 2 a shelf's back keeps the raster's light, as before");
	// (the gather takes the light of the wall columns beside it, a block nearer the glowing ceiling than the room's wall in
	// its place: between the two, in the room's faint light rather than nothing)
	check(dark[0].composed > 1e-4 && dark[1].composed > .7 * fmin(dark[0].composed, dark[1].wall) &&
	      dark[1].composed < 1.3 * fmax(dark[0].composed, dark[1].wall),
	      "a shelf's back in the dark room takes the room's faint light, as the walls around it do, not nothing");
	check(fabs(front[1].composed / panelRaster - 1) < .03, "a shelf's compartments facing lamps keep the raster's light");
	free(traced[0].texels); free(traced[1].texels); free(traced[2].texels); free(always.texels);
	for (int which = 0; which < FURNITURE_CASES; which++)
		for (int body = 0; body < 2; body++) free(light[which][body].texels);
	printf("PASS furniture: its own faces lit as with no body, the wall behind it shaded, no plate around a chain, a shelf's back "
	       "dark where no light reaches it\n");
}

// GI_FURNITURE_COST=1: the panel scenes' frame (resolve: trace, filter and composition) on the GPU, median of 64
// frames after 32, lit and dark, for the shelves as solid cubes (every receiver traced, as ordinary walls) and as fallback bodies with
// mcopt.shade.ptgi.test.bodyFaces 2 (the raster's light: nothing traced on them), 0 (the default: untraced, the gather in
// composition) and 1 (traced). Run it at the game's trace grid: check <shaders> 1728 compute 2 with GI_HEIGHT=1084.
static int furnitureCompare(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }
static void furnitureCost(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          GiCell *cells, GiParams *gp) {
	GiParams world = *gp;
	world.sun[0] = world.sun[1] = world.sun[2] = 0; world.sun[3] = 0;
	p.sun = (simd_float4){0, 0, 0, 0};
	p.sky = (simd_float4){0, 0, 0, 0};
	p.settings = (simd_float4){1, 0, p.settings.z, 3};
	const float near = .1f, far = 100;
	const float z8 = (near * far / (far - near)) / 8 - near / (far - near), z9 = (near * far / (far - near)) / 7 - near / (far - near);
	_Float16 base[4] = {1, 1, 1, 1};
	const char *names[4] = {"shelves as solid cubes", "bodies, bodyFaces 2 (raster)", "bodies, bodyFaces 0 (gather, default)",
	                        "bodies, bodyFaces 1 (traced)"};
	const float modes[4] = {0, 2, 0, 1};
	long shelf = 0, covered = 0;
	for (int y = 0; y < (int)scene.height; y++)
		for (int x = 0; x < (int)scene.width; x++) {
			int kind = furniturePanelPixel(p, x, y, z8, z9);
			shelf += kind == 0;
			covered += kind >= 0;
		}
	printf("FURNITURE cost: %lux%lu, trace grid %ux%u; shelf backs %.1f%% of the view\n", (unsigned long)scene.width,
	       (unsigned long)scene.height, s->w, s->h, 100. * shelf / (double)(scene.width * scene.height));
	for (int c = 0; c < 2; c++)
	for (int v = 0; v < 4; v++) {
		FurnitureCase which = c ? FURNITURE_PANEL_DARK : FURNITURE_PANEL_LIT;
		furniturePublish(g, cells, &world, which, v > 0);
		furnitureUpload(e, s->material, 8, p, z8, z9, furniturePanelMaterial);
		furnitureUpload(e, s->rasterDepth, 4, p, z8, z9, furniturePanelDepth);
		furnitureUpload(e, depth, 4, p, z8, z9, furniturePanelDepth);
		fill(e, s->replaced, base, 8);
		finish(e);
		GiPixelParams q = p;
		q.moverBounds[61].w = modes[v];
		q.control = (simd_uint4){0, 2, 9100u, 1};
		double ms[64];
		for (int f = 0; f < 96; f++) @autoreleasepool {
			fill(e, scene, base, 8);
			finish(e);
			q.control.z++;
			check(mc_gipixel_resolve(s, g, e, scene, depth, &q) >= 1, "furniture cost resolve");
			q.control.w = 0;
			id<MTLCommandBuffer> cb = e->cmd;
			[cb commit];
			[cb waitUntilCompleted];
			check(cb.status == MTLCommandBufferStatusCompleted, "furniture cost frame");
			if (f >= 32) ms[f - 32] = (cb.GPUEndTime - cb.GPUStartTime) * 1e3;
			[cb release];
			e->cmd = nil;
		}
		qsort(ms, 64, sizeof *ms, furnitureCompare);
		printf("FURNITURE cost %s, %-40s %.3f ms (median; quartiles %.3f to %.3f)\n", c ? "dark" : "lit", names[v], (ms[31] + ms[32]) / 2, ms[16], ms[48]);
	}
}
