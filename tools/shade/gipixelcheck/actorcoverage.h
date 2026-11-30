// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Exercise the same primary, temporal, spatial and composite passes used in the game.
static void checkActorCoverage(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                               id<MTLTexture> depth, GiPixelParams p, float terrainZ) {
	const int width=(int)scene.width, height=(int)scene.height;
	const int x=s->w/2, y=s->h/2, ray=y*s->w+x;
	int cx=(int)((x+.5)*width/s->w), cy=(int)((y+.5)*height/s->h);
	int adjacent=(int)((x-.5)*width/s->w);
	bool half=width==2*s->w && height==2*s->h;
	check(!half || ((x+y)&1), "half-grid test targets actor checkerboard");
	float actorZ=1.08f*terrainZ;
	const uint16_t actorTop=0xc3c0, rotated=0x8440, terrain=(5u<<11u)|2047u;
	_Float16 surface[4]={.5,.2,.13,0}, ground[4]={.8,.8,.8,0};
	memcpy(ground+3,&terrain,2); memcpy(surface+3,&actorTop,2);
	p.movers=(simd_uint4){0,1,0,1};
	p.settings.y=2;
	// A thin foreground top occupies one raster row in the footprint. One other
	// ray sees it, while three neighbours still support the displaced terrain.
	fill(enc,s->material,ground,8);
	float *depths=calloc(width*height,sizeof(float));
	for (int i=0;i<width*height;i++) depths[i]=terrainZ;
	int ax=cx, ay=width==s->w ? cy : cy-1;
	depths[ay*width+ax]=actorZ;
	depths[cy*width+adjacent]=actorZ;
	filterUpload(enc,s->rasterDepth,depths,4);
	filterUpload(enc,depth,depths,4);
	free(depths);
	giWriteTestTexel(enc,s->material,ax,ay,surface,8);
	giWriteTestTexel(enc,s->material,adjacent,cy,surface,8);
	check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==3,"sparse actor trace uses compute");
	float *guide=pixels(enc,s->normal), *composed=pixels(enc,scene);
	bool native=width==s->w;
	float code=guide[4*ray+3];
	check(code==(half ? 11 : native ? 1 : 0),"only half resolution relocates the foreground actor");
	if (half || native) {
		check(guide[4*ray+1]>.99,"relocated primary retained the actor normal");
		check(composed[4*(ay*width+ax)+1]>.65,"composition accepted the actor owner");
	}
	free(guide); free(composed);
	printf("ACTOR coverage %dx%d of %dx%d, stored owner %.0f\n",s->w,s->h,width,height,code);
	if (!half) return;

	// One narrow actor stripe at a stationary screen location. On alternate
	// jitters the uncorrected projection reads the neighbouring actor signature.
	simd_float4x4 proj=p.projection, previous=proj;
	_Float16 neighbor[4]={.1,.7,.2,0};
	memcpy(neighbor+3,&rotated,2);
	uint16_t poses[]={actorTop,actorTop,actorTop,rotated,actorTop,actorTop,actorTop,terrain,actorTop};
	for (int frame=0;frame<9;frame++) {
		fill(enc,s->material,neighbor,8);
		memcpy(surface+3,poses+frame,2);
		surface[0]=(frame==5 || frame==6) ? .02 : .50; // At frame 6 only depth changes.
		for (int j=cy-1;j<=cy;j++) for(int i=cx-1;i<=cx;i++)
			giWriteTestTexel(enc,s->material,i,j,surface,8);
		float z=frame==6 ? 1.25f*terrainZ : terrainZ;
		clearDepth(enc,depth,z); fill(enc,s->rasterDepth,&z,4);
		simd_float4x4 projection=proj;
		projection.columns[2].x=(frame%2 ? .85f : -.85f)/width;
		p.projection=projection; p.invViewProj=simd_inverse(projection); p.prevViewProj=previous;
		p.control.w=frame==0; p.control.z=frame+1;
		check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==3,"jittered actor resolve");
		float mx=motionX(enc,s);
		bool rejected=mx>=s->w;
		if (rejected!=(frame==0 || frame>=3)) fprintf(stderr,"actor frame %d, measured motion %.4f\n",frame,mx);
		check(rejected==(frame==0 || frame>=3),"retain a steady actor; reject rotation, material, depth or appearance changes");
		previous=projection;
	}

	// Non-zero root or camera translation must still reproject across ray texels.
	fill(enc,s->material,surface,8);
	p.projection=proj; p.prevViewProj=proj; p.invViewProj=simd_inverse(proj);
	for (int i=0;i<2;i++) {p.control.z++; mc_gipixel_resolve(s,g,enc,scene,depth,&p); finish(enc);}
	p.movers.x=1; p.moverBounds[0]=(simd_float4){-100,-100,-100,0};
	p.moverBounds[1]=(simd_float4){100,100,100,0};p.moverBounds[2]=(simd_float4){.25,0,0,0};
	p.control.z++; mc_gipixel_resolve(s,g,enc,scene,depth,&p); float objectMotion=motionX(enc,s);
	p.movers.x=0;
	simd_float4x4 translation=matrix_identity_float4x4; translation.columns[3].x=.25;
	p.prevViewProj=simd_mul(proj,translation);
	p.control.z++; mc_gipixel_resolve(s,g,enc,scene,depth,&p); float cameraMotion=motionX(enc,s);
	check(objectMotion<-.1 && fabsf(objectMotion+cameraMotion)<.02,"camera and actor translations use opposite reprojection");
}
