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
