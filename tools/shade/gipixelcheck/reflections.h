// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Rasterization sees only a flat mirror facing +Z. All coloured geometry is behind the eye.
static void mirrorTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                       GiPixelParams p, GiCell *cells, GiParams *gp) {
	check(mc_gipixel_mirrors(s), "compile native specular pipeline");
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	memset(cells,0,n*n*n*sizeof(*cells));
	for (int y=0; y<n; y++) for (int x=0; x<n; x++) {
		cells[giIndex(x,y,6,n)].albedo[3] = 1;
		GiCell *donor = cells + giIndex(x,y,22,n);
		donor->albedo[3] = 1;
		donor->albedo[0] = donor->albedo[1] = donor->albedo[2] = .6;
		donor->emission[x<10 ? 0 : 2] = 1;
	}
	p.settings = (simd_float4){1,0,0,0};
	p.sun = p.sky = (simd_float4){0};
	p.lightDir.w = 1;
	p.control.x = p.control.y = p.control.w = 1;
	_Float16 mirror[4] = {1,1,1,0}, environment[4] = {.25,.25,.25,0}, base[4] = {.25,.25,.25,.75};
	uint16_t encoding = 0x6800 + (4u << 8) + 255; // +Z mirror with full local coverage
	memcpy(mirror+3,&encoding,2);
	for (int mode=0;mode<3;mode++) {
		fill(enc,s->material,mirror,8);
		for (int y=0;y<n;y++) for (int x=0;x<n;x++) {
			if (mode==1 && x<10) cells[giIndex(x,y,18,n)].albedo[3] = 1;
			if (mode==2) {
				memset(cells+giIndex(x,y,18,n),0,sizeof(GiCell));
				memset(cells+giIndex(x,y,22,n),0,sizeof(GiCell));
			}
		}
		publish(g,cells,gp);
		fill(enc,scene,base,8);
		fill(enc,s->replaced,environment,8);
		check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"full-resolution mirror resolve");
		float *rgb = pixels(enc,scene);
		float *left = rgb+4*((h/2)*w+w/3), *right = rgb+4*((h/2)*w+2*w/3);
		printf("MIRROR mode=%d left=(%.5f,%.5f,%.5f) right=(%.5f,%.5f,%.5f)\n",
		       mode,left[0],left[1],left[2],right[0],right[1],right[2]);
		if (mode==0) check(left[0]>.9 && left[2]<.001 && right[2]>.9 && right[0]<.001,"offscreen mirror donor orientation");
		if (mode==1) check(left[0]<.001 && right[2]>.9,"opaque offscreen surface occludes only the red reflection");
		if (mode==2) check(left[0]==.25 && right[2]==.25,"escaped mirror rays retain original sky environment");
		check(left[3] == .75 && right[3] == .75,"specular resolve preserves raster alpha");
		free(rgb);
	}
}

// Reprojection is across the mirror's plane, onto the previous virtual hit. Verify that
// stable diffuse samples survive a camera translation and a new publication of the same cells (frame 5, as the game
// republishes a held view), that an edit elsewhere keeps at most 3 frames of them (frame 9, on the side the edit does not
// reach), while changed geometry and a screen-space gap discard the old estimate. Sharp emission always comes from this frame.
static void mirrorHistoryTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                              GiPixelParams p, GiCell *cells, GiParams *gp) {
	int side = gp->info[0], width = (int)scene.width, height = (int)scene.height;
	memset(cells, 0, side * side * side * sizeof(*cells));
	for (int y = 0; y < side; y++)
		for (int x = 0; x < side; x++) {
			cells[giIndex(x, y, 6, side)].albedo[3] = 1;
			GiCell *donor = cells + giIndex(x, y, 22, side);
			for (int c = 0; c < 3; c++)
				donor->albedo[c] = .6f;
			donor->albedo[3] = 1;
			donor->emission[x < 10 ? 0 : 2] = 1;
		}
	publish(g, cells, gp);
	p.settings = (simd_float4){1, 0, 2, 0}; // force the portable compute filter
	p.grid = (simd_float4){-10, -8.5, -16, side};
	p.control = (simd_uint4){1, 1, 0, 1};
	p.sun = p.sky = (simd_float4){0};
	p.lightDir = (simd_float4){0, 1, 0, 2};
	_Float16 surface[4] = {1, 1, 1, 0}, empty[4] = {0}, original[4] = {.25, .25, .25, .75};
	uint16_t tag = 0x6800 + (4u << 8u) + 255u;
	memcpy(surface + 3, &tag, sizeof tag);
	for (int frame = 0; frame < 21; frame++) {
		p.control.z = frame;
		p.control.w = frame == 0;
		if (frame == 8) {
			p.grid.x -= .025f;
			p.prevViewProj = p.projection;
			p.prevViewProj.columns[3] += p.projection.columns[0] * .025f;
		} else
			p.prevViewProj = p.projection;
		if (frame == 5) publish(g, cells, gp); // the same cells again
		if (frame == 9) {
			for (int y = 0; y < side; y++)
				for (int x = 0; x < 10; x++) {
					GiCell *wall = cells + giIndex(x, y, 18, side);
					wall->albedo[3] = 1;
				}
			publish(g, cells, gp);
		}
		if (frame == 19)
			p.control.x = 1u | (2u << 8u); // 1.5 rays requests the finer lighting grid
		if (frame == 20)
			p.lightDir.w = 1;
		_Float16 replaced[4] = {0};
		if (frame >= 12 && frame < 19) {
			// A spatially flat +X tilt in the authored normal map gives an oblique virtual plane.
			uint16_t tilted = 0x8400u + 74u + (64u << 7u);
			memcpy(replaced + 3, &tilted, sizeof tilted);
		}
		fill(enc, s->material, frame == 10 ? empty : surface, 8);
		fill(enc, s->replaced, replaced, 8);
		fill(enc, scene, original, 8);
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) > 0, "mirror diffuse history resolve");
		float *radiance = pixels(enc, scene);
		if (frame != 10 && (frame < 12 || frame >= 19)) {
			float *left = radiance + 4 * ((height / 2) * width + width / 3),
			      *right = radiance + 4 * ((height / 2) * width + 2 * width / 3);
			check((frame < 9 ? left[0] > 1 : left[0] == .25f) && right[2] > 1 && right[3] == .75f,
			      "sharp current emission and shutter remain at full resolution");
		}
		free(radiance);
		if (frame == 20) {
			check(!s->mirrorIrradiance[0] && !s->mirrorKeys[0], "disabled reflection filter frees its history");
		} else if (frame == 0 || frame == 8 || frame == 9 || frame == 11 || frame == 12 || frame == 18 ||
		           frame == 19) {
			unsigned stride = s->scaleNumerator == s->scaleDenominator || frame == 19 ? 2u : 4u;
			check(s->mirrorIrradiance[s->mirrorRead].width == (s->allocW + stride - 1) / stride,
			      "lighting resolution follows the diffuse sample budget");
			float *prior = pixels(enc, s->mirrorIrradiance[s->mirrorRead]);
			int w = (int)s->mirrorIrradiance[0].width, h = (int)s->mirrorIrradiance[0].height;
			float count = prior[4 * ((h / 2) * w + 2 * w / 3) + 3];
			free(prior);
			printf("REFLECTED_DIFFUSE frame=%d age=%.3f\n", frame, count);
			check(frame == 8                  ? count >= 7
			      : frame == 18 || frame == 9 ? (count >= 3 && count <= 4)
			                                  : count == 1,
			      "preserve translated physical hits and republished cells, cap an edit's, invalidate missing guides");
		}
	}
}
