// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A vertical white card in the void sees the upper and lower halves of the
// End sky. Its calibrated angular radiance is integrated analytically here.
static void endSkyTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                       GiPixelParams p, GiCell *cells, GiParams *gp) {
	int side=gp->info[0];
	memset(cells,0,(size_t)side*side*side*sizeof(*cells));
	for(int y=0;y<side;y++) for(int x=0;x<side;x++) cells[giIndex(x,y,6,side)].albedo[3]=1;
	p.sky=(simd_float4){1,.5,.25,1};
	p.sun=(simd_float4){0};
	p.settings=(simd_float4){1,1,0,0};
	// For a horizontal normal and cosine-weighted sampling, E[y*I(y>0)] = 2/(3pi).
	double upper=.4+.3375*2/(3*M_PI),lower=.8-upper;
	for(int mask=0;mask<4;mask++) {
		for(int i=0;i<side*side*side;i++) cells[i].sky[0]=-(1+mask);
		publish(g,cells,gp);
		double rgb[3]={};
		int frames=8;
		for(int f=0;f<frames;f++) {
			p.control=(simd_uint4){8,1,73+f,1};
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"End island resolve");
			for(int c=0;c<3;c++) rgb[c]+=readMean(enc,s->raw,c,0)/frames;
		}
		double expected=.8*((mask&1?upper:0)+(mask&2?lower:0));
		printf("END exterior=%d RGB %.6f %.6f %.6f reference red %.6f\n",mask,rgb[0],rgb[1],rgb[2],expected);
		for(int c=0;c<3;c++)
			check(fabs(rgb[c]-expected/(1<<c))<.0015,"upper and lower End radiance and sealed chamber");
	}
}
