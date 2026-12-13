// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_FURNITURE_ONLY=1 (check <shaders> 320 compute 2, GI_HEIGHT=200): furniture traced as the boxes of its outline
// (ShadeChunkGi.body, marked sky.w -1 as the scan marks it) under the sun, with the body present and absent.
//
// The view is the fixture's flat raster wall facing +z, its depth moved so the wall lies at grid z = 7.5, inside a layer
// of cells (z = 7) that holds the furniture, in front of a stone wall (z = 6); sky and a sun up and towards the camera light
// it, and nothing else is there.
//   hopper: the wall is a terrain surface on the front face of a narrower box (x 4/16 to 12/16 of each cell, z 7 to 7.5),
//           as a hopper's funnel or an anvil's waist is on its outline: its composed colour equals the one with no body
//           (the raster's: the body's model faces keep their raster light), within 3%; its raster light (0.05) is under
//           the traced light there (0.08), as where an anvil's or a hopper's faces turned light grey under traced light;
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
//           a solid cube), where they kept the raster's light, lit as their other side. Both with the backs
//           traced (mcopt.shade.ptgi.test.bodyFaces 0, the default), and from the traced light of the wall beside them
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
static void checkRail(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                      GiCell *cells, GiParams *night);
static void checkRailReal(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          GiCell *cells, GiParams *night);
static void checkTilted(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                        GiCell *cells, GiParams *gp);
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
	if (getenv("GI_FURNITURE_TILTED")) { // (the tilted faces alone)
		checkTilted(s, g, e, scene, depth, p, cells, gp);
		return;
	}
	FurnitureLight light[FURNITURE_CASES][2];
	// The panels' raster light: the author's light at the lit face, set from the traced light of a wall there (the lit
	// case's solid cube, composed as traced light) as the trace's lower end against his light in a lamp-lit hall (0.8,
	// GI_LOOK_TOTAL_ONLY), the same on both sides of the row as vanilla's flood fill.
	float panelRaster = .5f;
	FurnitureLight gathered[3], always; // the panels with bodyFaces 1, the screen gather (lit, dark, front); the dark one with 2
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
			light[which][body] = furnitureMeasure(s, g, e, scene, depth, q, cells, &caseWorld, which, body, panel ? panelRaster : which == FURNITURE_HOPPER ? .05f : .5f);
			if (which == FURNITURE_PANEL_LIT && !body) panelRaster = (float)(light[which][0].composed / .8);
		}
		if (panel) {
			GiPixelParams t = night;
			t.moverBounds[61].w = 1;
			gathered[which - FURNITURE_PANEL_LIT] = furnitureMeasure(s, g, e, scene, depth, t, cells, &nightWorld, which, true, panelRaster);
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
	printf("FURNITURE panel, backs traced (bodyFaces 0, the default): lit %.4f (%.3f of the raster light), dark %.4f against the room's wall "
	       "%.4f (%.3f of the raster light apart)\n", lit[1].composed, lit[1].composed / panelRaster, dark[1].composed,
	       dark[0].composed, (dark[1].composed - dark[0].composed) / panelRaster);
	FurnitureLight *front = light[FURNITURE_PANEL_FRONT];
	printf("FURNITURE panel front, compartments facing lamps: %.4f traced (%.3f of the raster light), %.4f gathered, bodyFaces 1 "
	       "(%.3f)\n", front[1].composed, front[1].composed / panelRaster, gathered[2].composed, gathered[2].composed / panelRaster);
	printf("FURNITURE panel, backs gathered (bodyFaces 1): lit %.4f (%.3f), dark %.4f (%.3f apart); raster always (bodyFaces 2): "
	       "dark %.4f (%.3f of the raster light)\n", gathered[0].composed, gathered[0].composed / panelRaster, gathered[1].composed,
	       (gathered[1].composed - dark[0].composed) / panelRaster, always.composed, always.composed / panelRaster);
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
		const FurnitureLight *l = k ? &gathered[0] : &lit[1], *d = k ? &gathered[1] : &dark[1];
		check(lit[0].raw > 1e-3 && fabs(l->composed / panelRaster - 1) < .02,
		      k ? "a shelf's back lit by lamps in front of it keeps the raster's light (gathered, bodyFaces 1)"
		        : "a shelf's back lit by lamps in front of it keeps the raster's light");
		check(fabs(d->composed - dark[0].composed) < .02 * panelRaster,
		      k ? "a shelf's back in a closed dark room, lamps only behind the row, is as dark as the room's wall (gathered, bodyFaces 1)"
		        : "a shelf's back in a closed dark room, lamps only behind the row, is as dark as the room's wall");
	}
	check(fabs(always.composed / panelRaster - 1) < .02, "with bodyFaces 2 a shelf's back keeps the raster's light, as before");
	// (the gather takes the light of the wall columns beside it, a block nearer the glowing ceiling than the room's wall in
	// its place: between the two, in the room's faint light rather than nothing)
	check(dark[0].composed > 1e-4 && dark[1].composed > .7 * fmin(dark[0].composed, dark[1].wall) &&
	      dark[1].composed < 1.3 * fmax(dark[0].composed, dark[1].wall),
	      "a shelf's back in the dark room takes the room's faint light, as the walls around it do, not nothing");
	check(fabs(front[1].composed / panelRaster - 1) < .03, "a shelf's compartments facing lamps keep the raster's light");
	free(gathered[0].texels); free(gathered[1].texels); free(gathered[2].texels); free(always.texels);
	checkRail(s, g, e, scene, depth, night, cells, &nightWorld);
	checkRailReal(s, g, e, scene, depth, night, cells, &nightWorld);
	checkTilted(s, g, e, scene, depth, p, cells, gp);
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
	const char *names[4] = {"shelves as solid cubes", "bodies, bodyFaces 2 (raster)", "bodies, bodyFaces 1 (gather)",
	                        "bodies, bodyFaces 0 (traced, default)"};
	const float modes[4] = {0, 2, 1, 0};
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

// The rail (part of GI_FURNITURE_ONLY), as the furniture station in the game: at night, a dark roofed nook (its roof at
// y = 11, glowing faintly) whose far side is a one-high rail at z = 7, y = 7 (on a floor whose top is y = 7): shelves
// (x 4 to 8; their outline boxes, the back plate on the cell's face), stone (x 3, 9, 11 to 16) and a chest (x 10, its box
// inset by 1/16); beyond the rail a trench (y = 6, z 2 to 6) with a lamp under every other rail block, below the rail's top,
// and a far wall (z <= 1) that the nook sees lit over the rail. The raster light is the same everywhere, as vanilla's flood
// fill gives it over the rail. The view is ray cast on the CPU through the same cells and boxes, so the guides hold the
// floor, the rail's backs and what lies over it, each pixel tagged by what it shows. "lit": the rail turned round (the
// shelves' compartments and the chest facing +z), the trench and its lamps on the camera's side, the nook behind it.
// "village" (scene 2): a lamp-lit street at night seen from above, its ground dirt-path tops (a floor slab, an ordinary
// receiver as the scan builds it: ShadeChunkGi.floorSlab) with campfires (another), a house wall along it with a row of
// shelves and chests standing at its foot, fronts to the street, and shelves on the row; the share of the bodies' trace
// texels that are traced (no receiver beside them counts) is the cost of their light, and must stay small.
typedef enum { RAIL_OTHER, RAIL_SHELF, RAIL_CHEST, RAIL_STONE, RAIL_FLOOR, RAIL_BODYSIDE, RAIL_BED, RAIL_KINDS } ShelfRailKind;
static const char *shelfRailNames[RAIL_KINDS] = {"other", "shelf", "chest", "stone", "floor", "other body faces", "bed top"};
static bool shelfRailBody(int kind) { return kind == RAIL_SHELF || kind == RAIL_CHEST || kind == RAIL_BODYSIDE || kind == RAIL_BED; }
// 0 air, 1 cube, 2 lamp, 3 shelf, 4 chest, 5 dirt path, 6 campfire. scene 0 the rail from the nook, 1 turned round, 2 the village.
static int shelfRailCell(int x, int y, int z, int scene, int n) {
	if (x < 0 || y < 0 || z < 0 || x >= n || y >= n || z >= n) return 0;
	if (scene == 3) { // the bedroom: floor top y = 7, walls x <= 3 and z <= 3, ceiling y = 11
		if (y <= 6 || x <= 3 || z <= 3 || y >= 11) return 1;
		if (x == 8 && y == 10 && z == 7) return 2;            // a lantern under the ceiling
		if (y == 7 && x == 6 && (z == 4 || z == 5)) return 7; // a bed against the back wall, head and foot
		if (y == 7 && x == 7 && z == 4) return 4;             // a chest beside it
		if (x == 5 && z == 7 && y <= 10) return 1;            // a pillar, a wall edge beside the bed's foot
		return 0;
	}
	if (scene == 2) {
		if (y <= 5) return 1;
		if (z <= 3) return y <= 12 ? 1 : 0; // the house
		if (z == 4) return y == 6 ? 1 : y == 7 ? (x % 3 == 2 ? 4 : 3) : y == 8 && x % 2 == 0 ? 3 : 0; // on a kerb
		if (y == 6) return z == 14 && x % 6 == 3 ? 6 : 5;
		if (y == 8 && z == 9 && x % 6 == 0) return 2; // lanterns
		return 0;
	}
	bool lit = scene == 1;
	int rz = 7, tz0 = lit ? 8 : 2, tz1 = lit ? 12 : 6, lampZ = lit ? 8 : 6;
	bool nook = lit ? z < rz : z > rz;
	if (y == 7 && z == rz) return x >= 4 && x <= 8 ? 3 : x == 10 ? 4 : 1;
	if (y == 6 && z >= tz0 && z <= tz1) return z == lampZ && x % 2 == 0 ? 2 : 0;
	if (y <= 6) return 1;
	if (!lit && z <= 1 && y <= 14) return 1;
	if (nook && y == 11) return 1;
	if (lit && z <= 1 && y <= 11) return 1; // the nook's back wall
	return 0;
}
// The boxes of a body cell, in the cell (0 to 1).
// Real models (mcopt.shade.ptgi.test.realModels, ShadeGiArchitecture): the shelves and the bed traced as their block
// models' own faces (a baked template, as a slab or a stair is), with no body mark. railBedPlain: the bed's cells a plain
// floor slab of its height (0 to 9/16) in its place, the reference its top must match.
// railShelfPlain: the shelves' plate alone, no ledges, the plain wall their compartments are compared with.
static bool railReal, railBedPlain, railShelfPlain;
static int shelfRailBoxes(int kind, int scene, simd_float3 lo[6], simd_float3 hi[6]) {
	bool lit = scene != 0;
	if (kind == 7 && railBedPlain) { lo[0] = 0; hi[0] = (simd_float3){1, .5625f, 1}; return 1; }
	if (kind == 7) { // a bed's half: the mattress from 3/16 to 9/16 and four legs
		lo[0] = (simd_float3){0, .1875f, 0}; hi[0] = (simd_float3){1, .5625f, 1};
		for (int i = 0; i < 4; i++) {
			float x = i & 1 ? .8125f : 0, z = i & 2 ? .8125f : 0;
			lo[1 + i] = (simd_float3){x, 0, z}; hi[1 + i] = (simd_float3){x + .1875f, .1875f, z + .1875f};
		}
		return 5;
	}
	if (kind == 5 || kind == 6) { lo[0] = 0; hi[0] = (simd_float3){1, kind == 5 ? 15.f / 16 : 7.f / 16, 1}; return 1; }
	if (kind == 4) { lo[0] = (simd_float3){.0625f, 0, .0625f}; hi[0] = (simd_float3){.9375f, .875f, .9375f}; return 1; }
	if (railShelfPlain) {
		lo[0] = (simd_float3){0, 0, lit ? 0 : .8125f}; hi[0] = (simd_float3){1, 1, lit ? .1875f : 1};
		return 1;
	}
	// a shelf facing away from the camera (dark: its back plate at the cell's +z face) or towards it (lit)
	if (!lit) {
		lo[0] = (simd_float3){0, 0, .6875f}; hi[0] = (simd_float3){1, .25f, 1};
		lo[1] = (simd_float3){0, .25f, .8125f}; hi[1] = (simd_float3){1, 1, 1};
		lo[2] = (simd_float3){0, .75f, .6875f}; hi[2] = (simd_float3){1, 1, .8125f};
	} else {
		lo[0] = (simd_float3){0, 0, 0}; hi[0] = (simd_float3){1, .25f, .3125f};
		lo[1] = (simd_float3){0, .25f, 0}; hi[1] = (simd_float3){1, 1, .1875f};
		lo[2] = (simd_float3){0, .75f, .1875f}; hi[2] = (simd_float3){1, 1, .3125f};
	}
	return 3;
}
// A block model's quads from its boxes (in sixteenths): the exposed faces of their union, merged into rectangles, as a
// model's elements give them (the faces two elements share are not drawn). A face on the cell's boundary carries the
// cullface mark. Returns the face count (at most 96, the registry's limit per template).
static int railTemplate(const simd_float3 *lo, const simd_float3 *hi, int b, GiModelFace *out) {
	static bool full[16][16][16];
	memset(full, 0, sizeof full);
	for (int i = 0; i < b; i++)
		for (int x = (int)lroundf(lo[i].x * 16); x < (int)lroundf(hi[i].x * 16); x++)
			for (int y = (int)lroundf(lo[i].y * 16); y < (int)lroundf(hi[i].y * 16); y++)
				for (int z = (int)lroundf(lo[i].z * 16); z < (int)lroundf(hi[i].z * 16); z++) full[x][y][z] = true;
	int n = 0;
	for (int axis = 0; axis < 3; axis++)
		for (int sign = 0; sign < 2; sign++)
			for (int s = 0; s < 16; s++) {
				bool mask[16][16] = {{0}}; // [u][v], u = (axis + 1) % 3, v = (axis + 2) % 3
				int u = (axis + 1) % 3, v = (axis + 2) % 3;
				for (int a = 0; a < 16; a++)
					for (int c = 0; c < 16; c++) {
						int p[3];
						p[axis] = s; p[u] = a; p[v] = c;
						if (!full[p[0]][p[1]][p[2]]) continue;
						int q[3] = {p[0], p[1], p[2]};
						q[axis] += sign ? 1 : -1;
						mask[a][c] = q[axis] < 0 || q[axis] > 15 || !full[q[0]][q[1]][q[2]];
					}
				for (int a = 0; a < 16; a++)
					for (int c = 0; c < 16; c++) {
						if (!mask[a][c]) continue;
						int c1 = c;
						while (c1 + 1 < 16 && mask[a][c1 + 1]) c1++;
						int a1 = a;
						for (bool grow = true; grow && a1 + 1 < 16;) {
							for (int k = c; k <= c1; k++) grow &= mask[a1 + 1][k];
							if (grow) a1++;
						}
						for (int i = a; i <= a1; i++)
							for (int k = c; k <= c1; k++) mask[i][k] = false;
						check(n < 96, "a real model's template fits the registry's 96 faces");
						int plane = sign ? s + 1 : s;
						GiModelFace f = {.flags = (uint16_t)(axis * 2 + sign), .material = 2};
						f.minimum[axis] = f.maximum[axis] = (uint16_t)(plane * 2048);
						f.minimum[u] = (uint16_t)(a * 2048); f.maximum[u] = (uint16_t)((a1 + 1) * 2048);
						f.minimum[v] = (uint16_t)(c * 2048); f.maximum[v] = (uint16_t)((c1 + 1) * 2048);
						if (plane == 0 || plane == 16) f.flags |= 16;
						out[n++] = f;
					}
			}
	return n;
}
// The templates of the rail's scenes: the shelf turned away (0) and towards the camera (1), the bed (2), the plain slab (3),
// the shelf's plate alone turned away (4) and towards the camera (5).
static GiModelFace railFaces[6 * 96];
static int railFirst[6], railCount[6], railTotal;
static void railTemplates(GiState *g) {
	railTotal = 0;
	for (int t = 0; t < 6; t++) {
		simd_float3 lo[6], hi[6];
		railBedPlain = t == 3;
		railShelfPlain = t >= 4;
		int b = shelfRailBoxes(t < 2 || t >= 4 ? 3 : 7, t == 1 || t == 5, lo, hi);
		railFirst[t] = railTotal;
		railCount[t] = railTemplate(lo, hi, b, railFaces + railTotal);
		railTotal += railCount[t];
	}
	railBedPlain = railShelfPlain = false;
	uint32_t texel = 0xffbcbcbcu; // about .5 linear, the cells' albedo
	GiDetail detail = {.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .texture = {0, 1, 1, 0}, .mean = {.5f, .5f, .5f, 0}};
	check(mc_gi_details(g, &detail, 1, &texel, 1), "real models' material");
	check(mc_gi_model_registry(g, railFaces, railTotal), "real models' registry");
}
static double railPutMs; // the CPU time of the last publication's section builds (mc_gi_chunk_put_models)
static void shelfRailPublish(GiState *g, GiCell *cells, const GiParams *params, int scene) {
	bool lit = scene == 1;
	int n = params->info[0];
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				int k = shelfRailCell(x, y, z, scene, n);
				if (k == 1 || k == 2) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
					c->albedo[3] = 1;
					bool roof = scene < 2 && y == 11 && (lit ? z < 7 : z > 7);
					if (k == 2 || roof) {
						float e = k == 2 ? 1 : .01f; // a lamp; the faintly glowing roof
						c->emission[0] = 2.4f * e; c->emission[1] = 1.9f * e; c->emission[2] = 1.2f * e; c->emission[3] = 1;
					}
				} else if (k >= 3) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
					c->albedo[3] = 2;
					int t = railReal && (k == 3 || k == 7) ? (k == 3 ? (scene != 0) + (railShelfPlain ? 4 : 0) : railBedPlain ? 3 : 2) : -1;
					if (t >= 0) { // a real model's template
						c->sky[2] = -(float)(railFirst[t] + 1);
						c->sky[3] = railCount[t];
					} else if (k != 5 && k != 6) c->sky[3] = -1; // (a dirt path and a campfire: ordinary receivers)
				}
			}
	GiCell *section = malloc(4096 * sizeof(*section));
	GiBox *boxes = malloc(4096 * sizeof(*boxes));
	check(section && boxes, "rail section allocation");
	railPutMs = 0;
	for (int z = 0; z < n; z += 16)
		for (int y = 0; y < n; y += 16)
			for (int x = 0; x < n; x += 16) {
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						memcpy(section + giIndex(0, dy, dz, 16), cells + giIndex(x, y + dy, z + dz, n), 16 * sizeof(*section));
				int count = 0;
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						for (int dx = 0; dx < 16; dx++) {
							int k = shelfRailCell(x + dx, y + dy, z + dz, scene, n);
							if (k < 3 || (railReal && (k == 3 || k == 7))) continue;
							simd_float3 lo[6], hi[6];
							int b = shelfRailBoxes(k, scene, lo, hi);
							float cell = dx + 16 * (dy + 16 * dz);
							for (int i = 0; i < b; i++)
								boxes[count++] = (GiBox){{dx + lo[i].x, dy + lo[i].y, dz + lo[i].z, cell}, {dx + hi[i].x, dy + hi[i].y, dz + hi[i].z, 0}};
						}
				double t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
				check(mc_gi_chunk_put_models(g, x / 16, y / 16, z / 16, section, count ? boxes : NULL, count,
				                             railReal ? railFaces : NULL, railReal ? railTotal : 0) > 0, "rail chunk upload");
				railPutMs += (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9 - t0) * 1e3;
			}
	free(boxes);
	free(section);
	check(mc_gi_chunks_submit(g, params) == 1, "build the rail scene");
	int status = 0;
	for (int i = 0; i < 10000 && status == 0; i++) {
		status = mc_gi_poll_publish(g, 1);
		if (!status) usleep(1000);
	}
	check(status == 1, "rail scene publication");
}
// Ray box slab test; returns the entry distance (or -1) and the entry face's normal.
static float shelfRailSlab(simd_float3 o, simd_float3 d, simd_float3 lo, simd_float3 hi, simd_float3 *normal) {
	float t0 = -1e30f, t1 = 1e30f;
	simd_float3 nn = 0;
	for (int a = 0; a < 3; a++) {
		if (fabsf(d[a]) < 1e-9f) { if (o[a] < lo[a] || o[a] > hi[a]) return -1; continue; }
		float ta = (lo[a] - o[a]) / d[a], tb = (hi[a] - o[a]) / d[a];
		simd_float3 na = 0;
		na[a] = d[a] > 0 ? -1 : 1;
		if (ta > tb) { float t = ta; ta = tb; tb = t; }
		if (ta > t0) { t0 = ta; nn = na; }
		t1 = fminf(t1, tb);
	}
	if (t0 > t1 || t1 < 0 || t0 < 0) return -1;
	*normal = nn;
	return t0;
}
typedef struct { float depth; simd_float3 normal, at; int kind; } ShelfRailHit;
// The first surface along the camera ray through a pixel, by stepping cell to cell (camera at the origin, grid at p.grid).
static ShelfRailHit shelfRailCast(GiPixelParams p, int px, int py, int scene, int n) {
	bool lit = scene == 1;
	simd_float4x4 forward = simd_inverse(p.invViewProj);
	simd_float4 h = simd_mul(p.invViewProj, (simd_float4){(px + .5f) / p.screen.x * 2 - 1, (py + .5f) / p.screen.y * 2 - 1, .5f, 1});
	simd_float3 d = simd_normalize(h.xyz / h.w), o = -p.grid.xyz;
	ShelfRailHit out = {0, {0, 0, 1}, -1};
	for (float t = 0; t < 40; t += .02f) { // fine steps: every cell the ray passes is tested
		simd_float3 q = o + d * t;
		int cx = (int)floorf(q.x), cy = (int)floorf(q.y), cz = (int)floorf(q.z);
		int k = shelfRailCell(cx, cy, cz, scene, n);
		if (k == 0) continue;
		simd_float3 base = {cx, cy, cz}, lo[6] = {0}, hi[6] = {1, 1, 1}, nn = 0, best = 0;
		int b = k >= 3 ? shelfRailBoxes(k, scene, lo, hi) : 1;
		if (k < 3) { lo[0] = 0; hi[0] = (simd_float3){1, 1, 1}; }
		float hit = 1e30f;
		for (int i = 0; i < b; i++) {
			float s = shelfRailSlab(o, d, base + lo[i], base + hi[i], &nn);
			if (s >= 0 && s < hit) { hit = s; best = nn; }
		}
		if (hit > 1e29f) continue;
		simd_float3 at = o + d * hit;
		simd_float4 clip = simd_mul(forward, (simd_float4){at.x + p.grid.x, at.y + p.grid.y, at.z + p.grid.z, 1});
		out.depth = clip.z / clip.w;
		out.normal = best;
		out.at = at;
		if (scene == 3)
			out.kind = k == 7 && best.y > .5f ? RAIL_BED : k == 4 || k == 7 ? RAIL_BODYSIDE : k == 1 && best.y > .5f && cy == 6 ? RAIL_FLOOR : RAIL_OTHER;
		else if (scene == 2)
			out.kind = k == 3 || k == 4 ? (best.z > .5f ? (k == 3 ? RAIL_SHELF : RAIL_CHEST) : RAIL_BODYSIDE)
			         : k == 5 && best.y > .5f ? RAIL_FLOOR : RAIL_OTHER;
		else
			out.kind = best.z > .5f ? (k == 3 ? RAIL_SHELF : k == 4 ? RAIL_CHEST : cy == 7 && cz == 7 ? RAIL_STONE : RAIL_OTHER)
			         : k >= 3 ? RAIL_BODYSIDE : best.y > .5f && cy == 6 && (lit ? cz < 7 : cz > 7) ? RAIL_FLOOR : RAIL_OTHER;
		return out;
	}
	return out;
}
// The bed top's light by place: 1/8-block bins over x 6 to 7, z 4 to 6 (composed over the raster's light), and their pixels.
enum { BED_BX = 8, BED_BZ = 16 };
typedef struct { double ratio[RAIL_KINDS]; long pixels[RAIL_KINDS], bodyTexels, traced, tracedKind[RAIL_KINDS];
                 double bed[2][BED_BZ][BED_BX]; long bedCount[2][BED_BZ][BED_BX]; } ShelfRailLight; // [0] the bed top, [1] the floor beside it (x 7 to 8, z 5 to 7)
static simd_float3 *shelfRailWorld; // each pixel's surface point (grid-local), set by shelfRailView
static float shelfRailPitch = 15;   // degrees below the horizon for the pitched scenes (2, 3)
// Uploads the cast view's guides; kinds receives each pixel's tag (-1: nothing).
static void shelfRailView(GiPixel *s, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, int lit, int n, signed char *kinds) {
	int w = (int)scene.width, h = (int)scene.height;
	id<MTLBuffer> m = [e->ctx->device newBufferWithLength:(size_t)w * h * 8 options:MTLResourceStorageModeShared];
	id<MTLBuffer> zb = [e->ctx->device newBufferWithLength:(size_t)w * h * 4 options:MTLResourceStorageModeShared];
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			ShelfRailHit r = shelfRailCast(p, x, y, lit, n);
			kinds[x + y * w] = (signed char)r.kind;
			if (shelfRailWorld) shelfRailWorld[x + y * w] = r.at;
			_Float16 *v = (_Float16 *)m.contents + 4 * (x + y * w);
			v[0] = v[1] = v[2] = .8f;
			int axis = fabsf(r.normal.x) > .5f ? 0 : fabsf(r.normal.y) > .5f ? 1 : 2;
			uint16_t band = (uint16_t)(1 + 2 * axis + (r.normal[axis] < 0 ? 1 : 0));
			uint16_t guide = r.kind < 0 ? 0 : (uint16_t)((band << 11u) | 2047u);
			memcpy(v + 3, &guide, sizeof guide);
			((float *)zb.contents)[x + y * w] = r.kind < 0 ? 1e-6f : r.depth;
		}
	id<MTLTexture> targets[3] = {s->material, s->rasterDepth, depth};
	id<MTLBuffer> sources[3] = {m, zb, zb};
	int bpp[3] = {8, 4, 4};
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	for (int i = 0; i < 3; i++)
		[c copyFromBuffer:sources[i] sourceOffset:0 sourceBytesPerRow:(NSUInteger)w * bpp[i] sourceBytesPerImage:(NSUInteger)w * h * bpp[i]
		       sourceSize:MTLSizeMake(w, h, 1) toTexture:targets[i] destinationSlice:0 destinationLevel:0
		destinationOrigin:MTLOriginMake(0, 0, 0)];
	[c endEncoding];
	finish(e);
	[m release];
	[zb release];
}
static void shelfRailMeasureFrame(Enc *e, id<MTLTexture> scene, const signed char *kinds, float raster, ShelfRailLight *out) {
	int w = (int)scene.width, h = (int)scene.height;
	float *image = pixels(e, scene);
	double sum[RAIL_KINDS] = {0};
	long count[RAIL_KINDS] = {0};
	for (int i = 0; i < w * h; i++) {
		if (kinds[i] < 0) continue;
		float *q = image + 4 * i;
		double v = .2126 * q[0] + .7152 * q[1] + .0722 * q[2];
		sum[kinds[i]] += v;
		count[kinds[i]]++;
		if ((kinds[i] == RAIL_BED || kinds[i] == RAIL_FLOOR) && shelfRailWorld) {
			int set = kinds[i] == RAIL_FLOOR;
			int bx = (int)floorf((shelfRailWorld[i].x - (set ? 7 : 6)) * 8), bz = (int)floorf((shelfRailWorld[i].z - (set ? 5 : 4)) * 8);
			if (bx >= 0 && bx < BED_BX && bz >= 0 && bz < BED_BZ) { out->bed[set][bz][bx] += v / raster; out->bedCount[set][bz][bx]++; }
		}
	}
	for (int k = 0; k < RAIL_KINDS; k++) {
		out->ratio[k] = count[k] ? sum[k] / count[k] / raster : -1;
		out->pixels[k] = count[k];
	}
	free(image);
}
// The settled view from camera (grid-local) cam: each kind's composed light over the raster's, last 8 of 64 frames.
static ShelfRailLight shelfRailMeasure(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                             GiCell *cells, GiParams *world, int lit, simd_float3 cam, float mode, float raster) {
	int n = world->info[0];
	p.grid.xyz = -cam;
	if (lit >= 2) { // the village, the bedroom: pitched down (the village: looking down the street, 15 degrees)
		float a = (lit == 2 ? 15 : shelfRailPitch) * M_PI / 180;
		p.view = (simd_float4x4){.columns = {{1, 0, 0, 0}, {0, cosf(a), sinf(a), 0}, {0, -sinf(a), cosf(a), 0}, {0, 0, 0, 1}}};
		simd_float4x4 vp = simd_mul(p.projection, p.view);
		p.invViewProj = simd_inverse(vp);
		p.prevViewProj = vp;
	}
	p.moverBounds[61].w = mode;
	shelfRailPublish(g, cells, world, lit);
	signed char *kinds = malloc(scene.width * scene.height);
	shelfRailWorld = calloc(scene.width * scene.height, sizeof *shelfRailWorld);
	shelfRailView(s, e, scene, depth, p, lit, n, kinds);
	_Float16 base[4] = {raster, raster, raster, 1};
	fill(e, s->replaced, base, 8);
	finish(e);
	ShelfRailLight out = {0}, frame = {0};
	p.control = (simd_uint4){0, 2, 7700u + (lit ? 50u : 0u), 1};
	for (int f = 0; f < 64; f++) @autoreleasepool {
		fill(e, scene, base, 8);
		p.control.z++;
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) >= 1, "rail resolve");
		p.control.w = 0;
		if (f < 56) { finish(e); continue; }
		shelfRailMeasureFrame(e, scene, kinds, raster, &frame); // (its bed bins add up over the 8 frames)
		for (int k = 0; k < RAIL_KINDS; k++) { out.ratio[k] += frame.ratio[k] / 8; out.pixels[k] = frame.pixels[k]; }
		if (f == 63) { // which of the bodies' trace texels were traced
			float *raw = pixels(e, s->raw);
			for (uint32_t ty = 0; ty < s->h; ty++)
				for (uint32_t tx = 0; tx < s->w; tx++) {
					int rx = (int)((tx + .5f) * scene.width / s->w), ry = (int)((ty + .5f) * scene.height / s->h);
					int kind = kinds[rx + ry * scene.width];
					if (!shelfRailBody(kind)) continue;
					out.bodyTexels++;
					bool traced = raw[4 * (tx + ty * s->w) + 3] > .5f;
					out.traced += traced;
					out.tracedKind[kind] += traced;
				}
			free(raw);
		}
	}
	free(kinds);
	free(shelfRailWorld);
	shelfRailWorld = NULL;
	for (int set = 0; set < 2; set++)
		for (int z = 0; z < BED_BZ; z++)
			for (int x = 0; x < BED_BX; x++) {
				out.bedCount[set][z][x] = frame.bedCount[set][z][x];
				out.bed[set][z][x] = frame.bedCount[set][z][x] ? frame.bed[set][z][x] / frame.bedCount[set][z][x] : -1;
			}
	return out;
}
// The bed top's (or floor's) bins (at least 6 pixels each): the largest difference between two bins side by side over the
// mean, a step where the light should run smoothly (an eighth of a block apart, the light of one lantern changes by a few
// percent at most), and the mean.
static double shelfBedSteps(const ShelfRailLight *l, int set, double *mean) {
	double sum = 0, worst = 0;
	int n = 0;
	for (int z = 0; z < BED_BZ; z++)
		for (int x = 0; x < BED_BX; x++) {
			if (l->bedCount[set][z][x] < 6) continue;
			double v = l->bed[set][z][x];
			sum += v; n++;
			if (x + 1 < BED_BX && l->bedCount[set][z][x + 1] >= 6) worst = fmax(worst, fabs(l->bed[set][z][x + 1] - v));
			if (z + 1 < BED_BZ && l->bedCount[set][z + 1][x] >= 6) worst = fmax(worst, fabs(l->bed[set][z + 1][x] - v));
		}
	*mean = n ? sum / n : 0;
	return n >= 20 ? worst / fmax(*mean, 1e-9) : 1e9;
}
// Between two views: the largest difference of a bed bin both see (at least 6 pixels each) over the mean, and how many bins.
static double shelfBedViews(const ShelfRailLight *a, const ShelfRailLight *b, int set, int *bins) {
	double worst = 0, sum = 0;
	int n = 0;
	for (int z = 0; z < BED_BZ; z++)
		for (int x = 0; x < BED_BX; x++)
			if (a->bedCount[set][z][x] >= 6 && b->bedCount[set][z][x] >= 6) {
				worst = fmax(worst, fabs(a->bed[set][z][x] - b->bed[set][z][x]));
				sum += a->bed[set][z][x] + b->bed[set][z][x];
				n++;
			}
	*bins = n;
	return n ? worst / (sum / (2 * n)) : 1e9;
}
static void shelfRailPrint(const char *what, ShelfRailLight l) {
	printf("FURNITURE rail %-34s", what);
	for (int k = 1; k < RAIL_KINDS; k++)
		if (l.pixels[k]) printf(" %s %.3f", shelfRailNames[k], l.ratio[k]);
	printf("  (composed over the raster's light); bodies' trace texels %ld, traced %ld (%.1f%%: shelf fronts %ld, chest fronts %ld, "
	       "other faces %ld)\n", l.bodyTexels, l.traced, 100. * l.traced / fmax(l.bodyTexels, 1), l.tracedKind[RAIL_SHELF],
	       l.tracedKind[RAIL_CHEST], l.tracedKind[RAIL_BODYSIDE]);
}
static void checkRail(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                      GiCell *cells, GiParams *night) {
	const float raster = 1;
	const simd_float3 camera = {10, 8.5f, 16}, close = {6.5f, 7.5f, 9.2f};
	ShelfRailLight dark[3], lit[2], fills[2];
	for (int mode = 0; mode < 3; mode++) {
		dark[mode] = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, false, camera, mode, raster);
		char what[64];
		snprintf(what, sizeof what, "backs, dark side, bodyFaces %d:", mode);
		shelfRailPrint(what, dark[mode]);
	}
	for (int mode = 0; mode < 2; mode++) {
		lit[mode] = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, true, camera, mode, raster);
		char what[64];
		snprintf(what, sizeof what, "fronts, lit side, bodyFaces %d:", mode);
		shelfRailPrint(what, lit[mode]);
		fills[mode] = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, false, close, mode, raster);
		snprintf(what, sizeof what, "a back filling the view, bodyFaces %d:", mode);
		shelfRailPrint(what, fills[mode]);
	}
	double floor = dark[0].ratio[RAIL_FLOOR];
	check(dark[0].pixels[RAIL_SHELF] > 100 && dark[0].pixels[RAIL_CHEST] > 20 && dark[0].pixels[RAIL_FLOOR] > 100, "the rail's view holds its backs and the floor");
	for (int k = RAIL_SHELF; k <= RAIL_CHEST; k++)
		check(dark[0].ratio[k] < .15 && dark[0].ratio[k] < fmax(2 * floor, .05) && dark[0].ratio[k] > .3 * floor,
		      k == RAIL_SHELF ? "the shelves' backs on the rail are dark, in the nook's faint light as its floor"
		                      : "the chest's back on the rail is dark, in the nook's faint light as its floor");
	check(dark[2].ratio[RAIL_SHELF] > .98, "with bodyFaces 2 the shelves' backs keep the raster's light, as before");
	check(fabs(lit[0].ratio[RAIL_SHELF] - 1) < .03 && fabs(lit[0].ratio[RAIL_CHEST] - 1) < .03,
	      "the rail's fronts, lit from the trench, keep the raster's light");
	check(fills[0].pixels[RAIL_SHELF] > (long)(scene.width * scene.height * 9 / 10) && fills[0].ratio[RAIL_SHELF] < .15 &&
	      fills[0].ratio[RAIL_SHELF] > .3 * floor, "a shelf's back filling the view is dark, in the nook's faint light");
	// The bedroom: a bed against the back wall under a lantern, a chest beside it and a pillar by its foot, seen from above
	// from two places. Its raster light set so that the trace brings about a third of it to the floor (floor's traced light
	// over 0.35), where the share a face keeps follows the support rather than holding the raster's: what is shown on the bed's
	// top is then the support itself. The bed top by place: no step between neighbouring places, and the same from both views.
	shelfRailPitch = 50;
	const simd_float3 poseA = {6.9f, 9.6f, 7.6f}, poseB = {7.3f, 9.9f, 7.9f};
	ShelfRailLight room = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, 3, poseA, 0, raster), bedA[2], bedB[2];
	float roomRaster = (float)fmax(room.ratio[RAIL_FLOOR] * raster / .35, 1e-3);
	double steps[2][2], views[2], bedMean[2][2], floorSteps[2], floorViews, floorMean[2];
	int shared[2], floorShared;
	for (int mode = 0; mode < 2; mode++) {
		shelfRailPitch = 50;
		bedA[mode] = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, 3, poseA, mode, roomRaster);
		shelfRailPitch = 42;
		bedB[mode] = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, 3, poseB, mode, roomRaster);
		steps[mode][0] = shelfBedSteps(&bedA[mode], 0, &bedMean[mode][0]);
		steps[mode][1] = shelfBedSteps(&bedB[mode], 0, &bedMean[mode][1]);
		views[mode] = shelfBedViews(&bedA[mode], &bedB[mode], 0, &shared[mode]);
		if (!mode) { // the floor beside the bed, an ordinary receiver: the noise these measures have
			floorSteps[0] = shelfBedSteps(&bedA[0], 1, &floorMean[0]);
			floorSteps[1] = shelfBedSteps(&bedB[0], 1, &floorMean[1]);
			floorViews = shelfBedViews(&bedA[0], &bedB[0], 1, &floorShared);
			printf("FURNITURE rail bedroom, the floor beside the bed (an ordinary receiver): steps between neighbouring places %.3f and %.3f, "
			       "between the views over %d places %.3f\n", floorSteps[0], floorSteps[1], floorShared, floorViews);
		}
		char what[64];
		snprintf(what, sizeof what, "bedroom, bodyFaces %d:", mode);
		shelfRailPrint(what, bedA[mode]);
		printf("FURNITURE rail bedroom, bodyFaces %d: the bed top %.3f and %.3f of the raster's light from the two views; its largest "
		       "step between neighbouring places %.3f and %.3f of that; between the views, over %d places, the largest difference %.3f\n",
		       mode, bedMean[mode][0], bedMean[mode][1], steps[mode][0], steps[mode][1], shared[mode], views[mode]);
	}
	check(bedA[0].pixels[RAIL_BED] > 2000 && bedB[0].pixels[RAIL_BED] > 2000 && shared[0] >= 40, "both views hold the bed's top");
	// within the noise an ordinary floor beside it has in the same measures: its difference between the views times 1.5 plus
	// 0.03, and its steps times 2 plus 0.03 (where the support lies between a quarter and three quarters, as here, the share
	// kept rises up to twice as fast as the support, and with it the face's own noise; the screen gather's steps were 0.5 to 0.9)
	check(floorShared >= 20 && steps[0][0] < 2 * fmax(floorSteps[0], floorSteps[1]) + .03 &&
	      steps[0][1] < 2 * fmax(floorSteps[0], floorSteps[1]) + .03, "a bed's flat top under one lantern shows no step beyond the floor's noise");
	check(views[0] < 1.5 * floorViews + .03, "a bed's top is lit the same seen from two places, within the floor's noise");
	// The village: the raster's light set from the traced light of the street's dirt-path tops (over 0.8, as for the panels).
	const simd_float3 street = {11, 12, 26};
	ShelfRailLight first = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, 2, street, 0, raster), village[2];
	float villageRaster = (float)fmax(first.ratio[RAIL_FLOOR] * raster / .8, 1e-3);
	for (int mode = 0; mode < 2; mode++) {
		village[mode] = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, 2, street, mode, villageRaster);
		char what[64];
		snprintf(what, sizeof what, "village street, bodyFaces %d:", mode);
		shelfRailPrint(what, village[mode]);
	}
	long viewed = 0;
	for (int k = 0; k < RAIL_KINDS; k++) viewed += village[0].pixels[k];
	printf("FURNITURE rail village street: of %ld pixels, %.1f%% dirt-path tops (traced, as ordinary receivers), %.1f%% bodies' faces\n",
	       viewed, 100. * village[0].pixels[RAIL_FLOOR] / fmax(viewed, 1),
	       100. * (village[0].pixels[RAIL_SHELF] + village[0].pixels[RAIL_CHEST] + village[0].pixels[RAIL_BODYSIDE]) / fmax(viewed, 1));
	check(village[0].pixels[RAIL_SHELF] > 200 && village[0].pixels[RAIL_FLOOR] > 1000 && village[0].bodyTexels > 100,
	      "the village view holds the street and the shelves' fronts");
	check(fabs(village[0].ratio[RAIL_SHELF] - 1) < .03 && fabs(village[0].ratio[RAIL_CHEST] - 1) < .03,
	      "the shelves' and chests' fronts on the lit street keep the raster's light");
	check(village[1].traced < village[1].bodyTexels / 10, "with the gather, under a tenth of the bodies' trace texels on the street are traced");
	// The pan: from x 5 to 15 in 48 frames after 48 still ones; the shelves' backs from frame to frame.
	shelfRailPublish(g, cells, night, false);
	signed char *kinds = malloc(scene.width * scene.height);
	_Float16 base[4] = {raster, raster, raster, 1};
	fill(e, s->replaced, base, 8);
	finish(e);
	GiPixelParams q = p;
	q.moverBounds[61].w = 0;
	q.control = (simd_uint4){0, 2, 7900u, 1};
	const simd_float4x4 proj = p.prevViewProj;
	double last = -1, jump = 0, low = 1e9, high = -1;
	for (int f = 0; f < 96; f++) @autoreleasepool {
		float x = 5 + 10 * fmaxf(0, f - 48) / 47.f, step = f > 48 ? 10 / 47.f : 0;
		q.grid.xyz = -(simd_float3){x, camera.y, camera.z};
		simd_float4x4 back = matrix_identity_float4x4;
		back.columns[3] = (simd_float4){step, 0, 0, 1}; // a point's place relative to the camera a frame ago
		q.prevViewProj = simd_mul(proj, back);
		shelfRailView(s, e, scene, depth, q, false, night->info[0], kinds);
		fill(e, scene, base, 8);
		q.control.z++;
		check(mc_gipixel_resolve(s, g, e, scene, depth, &q) >= 1, "rail pan resolve");
		q.control.w = 0;
		ShelfRailLight l;
		shelfRailMeasureFrame(e, scene, kinds, raster, &l);
		if (f < 40 || l.pixels[RAIL_SHELF] < 200) { last = -1; continue; }
		if (last >= 0) jump = fmax(jump, fabs(l.ratio[RAIL_SHELF] - last));
		last = l.ratio[RAIL_SHELF];
		low = fmin(low, last); high = fmax(high, last);
	}
	free(kinds);
	printf("FURNITURE rail pan: the shelves' backs from %.3f to %.3f of the raster's light, the largest change from one frame to the "
	       "next %.3f\n", low, high, jump);
	check(high >= 0 && jump < .03 && high < .15, "panning across the rail, the shelves' backs stay dark without a pop");
}

// The real models (mcopt.shade.ptgi.test.realModels): the same scenes with the shelves and the bed traced as their block
// models' faces (railTemplate), no body mark, so none of the body rules applies to them; the chest stays a body. Their faces
// are ordinary receivers and must be lit as a plain wall or floor in their place: the bed's top as a floor slab of its
// height in its place (railBedPlain), within the floor's own noise, from both views, with no step beyond the floor's; a
// shelf's back on the dark rail as the stone beside it; its compartments facing the lamps as the stone beside them less
// what its own ledges hide (the lamps sit below the rail's top, so the lower ledge shades the compartment); and the same
// from a second view. Then each scene's sections, build and trace time with the switch off (bodies) and on.
static void railStats(GiState *g, double *faces, int *sections, double *largest) {
	double sum = 0;
	int count = 0;
	*largest = 0;
	for (GiChunk *c = g->chunks; c; c = c->next)
		if (c->faceCount) { sum += c->faceCount; count++; *largest = fmax(*largest, c->faceCount); }
	*faces = count ? sum / count : 0;
	*sections = count;
}
static int railCompare(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }
// Section builds (CPU, median of three publications), the scene's acceleration-structure build (GPU), the resolve's GPU time
// (median over 32 frames after 16, the median of three runs), and the bytes the scene holds.
static void railCost(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p, GiCell *cells,
                     GiParams *world, int which, simd_float3 cam, bool real, const char *name) {
	railReal = real;
	p.grid.xyz = -cam;
	float a = (which == 2 ? 15 : 50) * M_PI / 180;
	p.view = (simd_float4x4){.columns = {{1, 0, 0, 0}, {0, cosf(a), sinf(a), 0}, {0, -sinf(a), cosf(a), 0}, {0, 0, 0, 1}}};
	simd_float4x4 vp = simd_mul(p.projection, p.view);
	p.invViewProj = simd_inverse(vp);
	p.prevViewProj = vp;
	p.moverBounds[61].w = 0;
	double put[3], build[3], trace[3];
	for (int r = 0; r < 3; r++) {
		mc_gi_chunks_trim(g, 0, 0, 0, 0); // (every section built anew)
		shelfRailPublish(g, cells, world, which);
		put[r] = railPutMs;
		build[r] = g->gpuMs;
		signed char *kinds = malloc(scene.width * scene.height);
		shelfRailView(s, e, scene, depth, p, which, world->info[0], kinds);
		free(kinds);
		_Float16 base[4] = {1, 1, 1, 1};
		fill(e, s->replaced, base, 8);
		finish(e);
		p.control = (simd_uint4){0, 2, 9300u + 64u * r, 1};
		double ms[32];
		for (int f = 0; f < 48; f++) @autoreleasepool {
			fill(e, scene, base, 8);
			finish(e);
			p.control.z++;
			check(mc_gipixel_resolve(s, g, e, scene, depth, &p) >= 1, "real models cost resolve");
			p.control.w = 0;
			id<MTLCommandBuffer> cb = e->cmd;
			[cb commit];
			[cb waitUntilCompleted];
			check(cb.status == MTLCommandBufferStatusCompleted, "real models cost frame");
			if (f >= 16) ms[f - 16] = (cb.GPUEndTime - cb.GPUStartTime) * 1e3;
			[cb release];
			e->cmd = nil;
		}
		qsort(ms, 32, sizeof *ms, railCompare);
		trace[r] = (ms[15] + ms[16]) / 2;
	}
	qsort(put, 3, sizeof *put, railCompare);
	qsort(build, 3, sizeof *build, railCompare);
	qsort(trace, 3, sizeof *trace, railCompare);
	double faces, largest;
	int sections;
	railStats(g, &faces, &sections, &largest);
	printf("FURNITURE real models cost, %s, realModels %s: %d sections with faces, %.0f faces per section (largest %.0f); section "
	       "builds %.3f ms CPU, scene build %.3f ms GPU, resolve %.3f ms GPU (runs %.3f to %.3f), %.2f MiB\n", name, real ? "on " : "off",
	       sections, faces, largest, put[1], build[1], trace[1], trace[0], trace[2], g->bytes / 1048576.);
	railReal = false;
}
static void checkRailReal(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          GiCell *cells, GiParams *night) {
	railTemplates(g);
	printf("FURNITURE real models: templates of %d (shelf turned away), %d (shelf facing), %d (bed), %d (floor slab) faces\n",
	       railCount[0], railCount[1], railCount[2], railCount[3]);
	const float raster = 1;
	// The dark rail from the nook, from two places, and a back filling the view: the backs against the stone beside them.
	const simd_float3 camera = {10, 8.5f, 16}, second = {8, 8.2f, 13}, close = {6.5f, 7.5f, 9.2f};
	railReal = true;
	ShelfRailLight dark = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, false, camera, 0, raster);
	shelfRailPrint("real models, backs, dark side:", dark);
	ShelfRailLight dark2 = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, false, second, 0, raster);
	shelfRailPrint("real models, backs, second view:", dark2);
	ShelfRailLight filling = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, false, close, 0, raster);
	shelfRailPrint("real models, a back filling the view:", filling);
	ShelfRailLight lit = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, true, camera, 0, raster);
	shelfRailPrint("real models, fronts, lit side:", lit);
	ShelfRailLight lit2 = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, true, second, 0, raster);
	shelfRailPrint("real models, fronts, second view:", lit2);
	railShelfPlain = true;
	ShelfRailLight plate = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, true, camera, 0, raster);
	shelfRailPrint("the plates alone, no ledges, lit side:", plate);
	ShelfRailLight plate2 = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, true, second, 0, raster);
	shelfRailPrint("the plates alone, second view:", plate2);
	railShelfPlain = false;
	double stone = dark.ratio[RAIL_STONE];
	check(dark.pixels[RAIL_SHELF] > 100 && dark.pixels[RAIL_STONE] > 100 && dark2.pixels[RAIL_SHELF] > 100, "the real-model rail's views hold the backs and the stone");
	check(fabs(dark.ratio[RAIL_SHELF] / stone - 1) < .1 && fabs(dark2.ratio[RAIL_SHELF] / dark2.ratio[RAIL_STONE] - 1) < .1,
	      "a real shelf's back in the dark nook is lit as the nook's stone wall beside it, from both views");
	check(fabs(filling.ratio[RAIL_SHELF] / stone - 1) < .1, "a real shelf's back filling the view is lit as the stone beside it");
	check(fabs(dark2.ratio[RAIL_SHELF] / dark.ratio[RAIL_SHELF] - 1) < .1, "a real shelf's back is lit the same from two views");
	double front = lit.ratio[RAIL_SHELF] / plate.ratio[RAIL_SHELF], front2 = lit2.ratio[RAIL_SHELF] / plate2.ratio[RAIL_SHELF];
	printf("FURNITURE real models: shelf fronts %.3f and %.3f of the raster's light from the two views; the plates alone in their place "
	       "%.3f and %.3f (%.3f and %.3f of the stone beside them): the ledges keep %.3f and %.3f of the plate's light\n",
	       lit.ratio[RAIL_SHELF], lit2.ratio[RAIL_SHELF], plate.ratio[RAIL_SHELF], plate2.ratio[RAIL_SHELF],
	       plate.ratio[RAIL_SHELF] / plate.ratio[RAIL_STONE], plate2.ratio[RAIL_SHELF] / fmax(plate2.ratio[RAIL_STONE], 1e-9), front, front2);
	// (the plate lies 13/16 deep in its cell, an alcove behind the rail's face that sees the lamps below the rail's top at a
	// grazing angle: a third of the stone's light, which is the physics of the place, not of the shelf; the ledges' own
	// fronts, less deep, add a little)
	check(fabs(front - 1) < .15 && fabs(front2 - 1) < .15 && fabs(lit2.ratio[RAIL_SHELF] / lit.ratio[RAIL_SHELF] - 1) < .1,
	      "a real shelf's compartments facing the lamps are lit as a plain plate in their place, the same from two views");
	// The bedroom: the real bed and a floor slab in its place, from the two views of the body check.
	const simd_float3 poseA = {6.9f, 9.6f, 7.6f}, poseB = {7.3f, 9.9f, 7.9f};
	railReal = false;
	shelfRailPitch = 50;
	ShelfRailLight room = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, 3, poseA, 0, raster);
	float roomRaster = (float)fmax(room.ratio[RAIL_FLOOR] * raster / .35, 1e-3);
	railReal = true;
	ShelfRailLight bed[2][2]; // [plain][view]
	double steps[2][2], mean[2][2], floorSteps = 0, floorMean;
	for (int plain = 0; plain < 2; plain++) {
		railBedPlain = plain;
		shelfRailPitch = 50;
		bed[plain][0] = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, 3, poseA, 0, roomRaster);
		shelfRailPitch = 42;
		bed[plain][1] = shelfRailMeasure(s, g, e, scene, depth, p, cells, night, 3, poseB, 0, roomRaster);
		for (int v = 0; v < 2; v++) {
			steps[plain][v] = shelfBedSteps(&bed[plain][v], 0, &mean[plain][v]);
			if (!plain) floorSteps = fmax(floorSteps, shelfBedSteps(&bed[plain][v], 1, &floorMean));
		}
		shelfRailPrint(plain ? "real models, bedroom, slab in its place:" : "real models, bedroom:", bed[plain][0]);
	}
	railBedPlain = false;
	int bins, floorBins, againstBins[2];
	double views = shelfBedViews(&bed[0][0], &bed[0][1], 0, &bins), floorViews = shelfBedViews(&bed[0][0], &bed[0][1], 1, &floorBins);
	double against[2] = {shelfBedViews(&bed[0][0], &bed[1][0], 0, &againstBins[0]), shelfBedViews(&bed[0][1], &bed[1][1], 0, &againstBins[1])};
	printf("FURNITURE real models, bedroom: the bed top %.3f and %.3f of the raster's light from the two views, a slab in its place "
	       "%.3f and %.3f; largest step between neighbouring places %.3f and %.3f (the floor's %.3f); between the views over %d places "
	       "%.3f (the floor's %.3f); against the slab, place by place, %.3f and %.3f\n", mean[0][0], mean[0][1], mean[1][0], mean[1][1],
	       steps[0][0], steps[0][1], floorSteps, bins, views, floorViews, against[0], against[1]);
	check(bed[0][0].pixels[RAIL_BED] > 2000 && bins >= 40 && againstBins[0] >= 40 && againstBins[1] >= 40, "both views hold the real bed's top");
	// The steps and the views' difference against the plain slab's in the same place: the chest beside the bed's head, taller
	// than the bed, shades the last eighth of a block by it from the lantern (a step of 0.3 seen from the second view, the
	// slab's as well), a shadow of the place that the floor beside the bed does not have.
	int slabBins;
	double slabViews = shelfBedViews(&bed[1][0], &bed[1][1], 0, &slabBins);
	printf("FURNITURE real models, bedroom: the slab in the bed's place, steps %.3f and %.3f, between the views %.3f\n", steps[1][0],
	       steps[1][1], slabViews);
	check(steps[0][0] < steps[1][0] + .01 && steps[0][1] < steps[1][1] + .01 && steps[0][0] < 1.5 * floorSteps + .02,
	      "a real bed's top shows no step beyond a plain slab's in its place (and, away from the chest, the floor's)");
	check(views < slabViews + .01 && views < 1.5 * floorViews + .05, "a real bed's top is lit the same from two views, as a plain slab in its place");
	check(against[0] < 1.5 * floorViews + .02 && against[1] < 1.5 * floorViews + .02 && fabs(mean[0][0] / mean[1][0] - 1) < .03 &&
	      fabs(mean[0][1] / mean[1][1] - 1) < .03, "a real bed's top is lit as a floor slab of its height in its place");
	railReal = false;
	// Cost: the village street and the bedroom, switch off (bodies) and on.
	const simd_float3 street = {11, 12, 26};
	for (int real = 0; real < 2; real++) {
		railCost(s, g, e, scene, depth, p, cells, night, 2, street, real, "village street");
		railCost(s, g, e, scene, depth, p, cells, night, 3, poseA, real, "bedroom");
	}
	printf("PASS furniture real models: shelves' backs and fronts and a bed's top lit as plain walls and floors in their place, "
	       "the same from two views\n");
}

// Tilted faces (realModels, ShadeGiArchitecture.TILTED): a row of plates at y = 4, z = 7, each a model face tilted about x
// from (y 4, z 7.7) to (y 5, z 7.3), normal (0, 0.4, 1) (21.8 degrees up), as a record pair; the raster sees them with the
// +z guide it snaps such a face to (under 25.8 degrees). The sky is open above the row's top (skylight 1 from y 5 up, 0
// below), its radiance the tracer's (giSkyRadiance: above the horizon, .35 + .65 times the height of the direction). A plate
// takes the integral of it times the cosine over the half of its hemisphere above the horizon (tiltedSky, by quadrature), so
// the tilted plates' traced light must be that integral's ratio for the two normals (1.53) times the flat ones', within 5%:
// the receiver traces about the face's own normal (giTiltedReceiver). About the guide's +z, as before, it would be 1.
typedef struct { double raw; long texels; } TiltedLight;
static TiltedLight tiltedMeasure(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                                 GiCell *cells, GiParams *gp, bool tilt) {
	int n = gp->info[0];
	GiParams world = *gp;
	world.sun[0] = world.sun[1] = world.sun[2] = 0;
	p.sun = (simd_float4){0, 0, 0, 0};
	p.sky = (simd_float4){.2f, .25f, .4f, 0};
	// the templates: 0 the flat plate (one record), 1 the tilted one (two)
	GiModelFace faces[3] = {
		{.minimum = {0, 0, 16384}, .maximum = {32768, 32768, 16384}, .flags = 5, .material = 2},
		{.minimum = {0, 0, 22938}, .maximum = {32768, 0, 22938}, .flags = 5 | 512, .material = 3},
		{.minimum = {32768, 32768, 9830}, .maximum = {0, 32768, 9830}, .flags = 5 | 1024, .material = 3}};
	uint32_t texel = 0xffbcbcbcu;
	float slope = .4f / 1.16f;
	GiDetail details[2] = {{.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .texture = {0, 1, 1, 0}, .mean = {.5f, .5f, .5f, 0}},
	                       {.u = {1, 0, 0, 0}, .v = {0, 1 / 1.16f, -slope, 0}, .texture = {0, 1, 1, 0}, .mean = {.5f, .5f, .5f, 0}}};
	check(mc_gi_details(g, details, 2, &texel, 1), "tilted plates' materials");
	check(mc_gi_model_registry(g, faces, 3), "tilted plates' registry");
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				c->sky[0] = y >= 5 ? 1 : 0;
				if (z == 7 && y == 4) {
					c->albedo[0] = c->albedo[1] = c->albedo[2] = .5f;
					c->albedo[3] = 2;
					c->sky[0] = 0;
					c->sky[2] = -(float)((tilt ? 1 : 0) + 1);
					c->sky[3] = tilt ? 2 : 1;
				}
			}
	publishModels(g, cells, &world, faces, 3);
	double faceCount, largest;
	int sections;
	railStats(g, &faceCount, &sections, &largest);
	check(sections > 0 && faceCount > 0, "the plates' sections hold their faces");
	// The raster: each pixel's nearest plate (the camera at the origin, the grid at p.grid), its depth, +z guide.
	int w = (int)scene.width, h = (int)scene.height;
	simd_float4x4 forward = simd_inverse(p.invViewProj);
	id<MTLBuffer> m = [e->ctx->device newBufferWithLength:(size_t)w * h * 8 options:MTLResourceStorageModeShared];
	id<MTLBuffer> zb = [e->ctx->device newBufferWithLength:(size_t)w * h * 4 options:MTLResourceStorageModeShared];
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			simd_float4 a = simd_mul(p.invViewProj, (simd_float4){(x + .5f) / w * 2 - 1, (y + .5f) / h * 2 - 1, .5f, 1});
			simd_float3 d = simd_normalize(a.xyz / a.w), o = -p.grid.xyz;
			float best = 1e30f;
			for (int row = 4; row == 4; row++) {
				// the plane z = 7 + c0 - k (y - row): tilted c0 .7, k .4; flat c0 .5, k 0
				float c0 = tilt ? .7f : .5f, k = tilt ? .4f : 0;
				float denom = d.z + k * d.y;
				if (fabsf(denom) < 1e-7f) continue;
				float t = (7 + c0 + k * row - o.z - k * o.y) / denom;
				float yy = o.y + d.y * t, xx = o.x + d.x * t;
				if (t > 0 && t < best && yy >= row && yy < row + 1 && xx >= 0 && xx < n) best = t;
			}
			_Float16 *v = (_Float16 *)m.contents + 4 * (x + y * w);
			v[0] = v[1] = v[2] = .8f;
			uint16_t guide = best < 1e29f ? (uint16_t)((5u << 11u) | 2047u) : 0;
			memcpy(v + 3, &guide, sizeof guide);
			float z = 1e-6f;
			if (best < 1e29f) {
				simd_float3 at = o + d * best;
				simd_float4 clip = simd_mul(forward, (simd_float4){at.x + p.grid.x, at.y + p.grid.y, at.z + p.grid.z, 1});
				z = clip.z / clip.w;
			}
			((float *)zb.contents)[x + y * w] = z;
		}
	id<MTLTexture> targets[3] = {s->material, s->rasterDepth, depth};
	id<MTLBuffer> sources[3] = {m, zb, zb};
	int bpp[3] = {8, 4, 4};
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	for (int i = 0; i < 3; i++)
		[c copyFromBuffer:sources[i] sourceOffset:0 sourceBytesPerRow:(NSUInteger)w * bpp[i] sourceBytesPerImage:(NSUInteger)w * h * bpp[i]
		       sourceSize:MTLSizeMake(w, h, 1) toTexture:targets[i] destinationSlice:0 destinationLevel:0
		destinationOrigin:MTLOriginMake(0, 0, 0)];
	[c endEncoding];
	_Float16 base[4] = {1, 1, 1, 1};
	fill(e, s->replaced, base, 8);
	finish(e);
	[m release];
	[zb release];
	TiltedLight out = {0};
	p.control = (simd_uint4){0, 2, 9700u + (tilt ? 31u : 0u), 1};
	for (int f = 0; f < 64; f++) @autoreleasepool {
		fill(e, scene, base, 8);
		p.control.z++;
		check(mc_gipixel_resolve(s, g, e, scene, depth, &p) >= 1, "tilted plates resolve");
		p.control.w = 0;
		if (f < 56) { finish(e); continue; }
		float *raw = pixels(e, s->raw);
		double sum = 0;
		long count = 0;
		for (uint32_t i = 0; i < s->w * s->h; i++)
			if (raw[4 * i + 3] > .5f) { sum += .2126 * raw[4 * i] + .7152 * raw[4 * i + 1] + .0722 * raw[4 * i + 2]; count++; }
		free(raw);
		out.raw += (count ? sum / count : 0) / 8;
		out.texels = count;
	}
	return out;
}
// The sky's irradiance on normal n: the integral of giSkyRadiance's shape over the upper hemisphere, times the cosine.
static double tiltedSky(simd_double3 n) {
	double sum = 0;
	const int steps = 720;
	for (int i = 0; i < steps / 4; i++) {
		double lat = (i + .5) * (M_PI / 2) / (steps / 4); // elevation above the horizon
		for (int j = 0; j < steps; j++) {
			double lon = (j + .5) * 2 * M_PI / steps;
			simd_double3 d = {cos(lat) * cos(lon), sin(lat), cos(lat) * sin(lon)};
			double c = simd_dot(d, n);
			if (c > 0) sum += (.35 + .65 * d.y) * c * cos(lat);
		}
	}
	return sum;
}
static void checkTilted(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                        GiCell *cells, GiParams *gp) {
	p.grid.xyz = -(simd_float3){8, 4.5f, 16};
	TiltedLight flat = tiltedMeasure(s, g, e, scene, depth, p, cells, gp, false);
	TiltedLight tilted = tiltedMeasure(s, g, e, scene, depth, p, cells, gp, true);
	double expected = tiltedSky(simd_normalize((simd_double3){0, .4, 1})) / tiltedSky((simd_double3){0, 0, 1}), ratio = tilted.raw / fmax(flat.raw, 1e-9);
	printf("FURNITURE tilted faces under a sky open above them: flat plates %.4f (%ld texels), tilted plates %.4f (%ld texels): %.3f "
	       "times, against %.3f for their own normal and 1 for the guide's\n", flat.raw, flat.texels, tilted.raw, tilted.texels, ratio,
	       expected);
	check(flat.texels > 500 && tilted.texels > 500 && flat.raw > 1e-3, "the view holds the plates and the sky lights them");
	check(fabs(ratio / expected - 1) < .05, "a receiver on a face not aligned to an axis is lit about its own normal");
	printf("PASS furniture tilted faces: a receiver on a face not aligned to an axis is lit about its own normal\n");
}
