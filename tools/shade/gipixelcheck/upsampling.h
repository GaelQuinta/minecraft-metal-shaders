// Copyright 2026 mcopt-shade contributors. Apache-2.0.
static void giWriteTestTexel(Enc *e, id<MTLTexture> image, int x, int y, const void *value, int bytes) {
	id<MTLBuffer> upload=[e->ctx->device newBufferWithLength:256 options:MTLResourceStorageModeShared];
	memcpy(upload.contents,value,bytes);
	id<MTLBlitCommandEncoder> b=[mc_frame_cmd(e) blitCommandEncoder];
	[b copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:256 sourceBytesPerImage:256
	           sourceSize:MTLSizeMake(1,1,1) toTexture:image destinationSlice:0 destinationLevel:0
	    destinationOrigin:MTLOriginMake(x,y,0)];
	[b endEncoding];
	[upload release];
}

// Compare both implementations against identical raw and neural guides on the
// same frame. Diagnostic lighting overwrites every pixel, including uncovered sky.
static void checkPreparedUpsample(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene,
                                  id<MTLTexture> depth, GiPixelParams p) {
	if (s->w == s->renderW && s->h == s->renderH) return;
	id<MTLComputePipelineState> prepare = s->prepareCompose;
	check(prepare && giCompositePipeline(s,scene.pixelFormat,false,true), "prepared upsampling available");
	id<MTLRenderPipelineState> direct = giCompositePipeline(s,scene.pixelFormat,false,false);
	p.screen.z = s->w;
	p.screen.w = s->h;
	for (int mode = 1; mode <= 3; mode += 2) {
		p.settings.y = mode;
		s->prepareCompose = nil;
		giPixelCompose(s,mc_frame_cmd(e),&p,scene,depth,testGpu,direct,s->output,&g->current,false);
		float *reference = pixels(e,scene);
		s->prepareCompose = prepare;
		giPixelCompose(s,mc_frame_cmd(e),&p,scene,depth,testGpu,direct,s->output,&g->current,false);
		float *packed = pixels(e,scene);
		check(!memcmp(reference,packed,scene.width*scene.height*4*sizeof(float)),
		      "identical full-resolution color from packed and direct reconstruction");
		free(reference);
		free(packed);
	}
}
// A thin surface falls between the conventional taps. Its only valid sample is
// in the next ring across a block boundary. Isolate each geometric rejection.
static void checkThinUpsample(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                              GiPixelParams p) {
	int w=(int)scene.width,h=(int)scene.height;
	check(s->w<w && s->h<h,"thin upsampling fixture needs a reduced trace grid");
	p.settings.y=2;
	p.screen=(simd_float4){w,h,s->w,s->h};
	p.invViewProj=matrix_identity_float4x4;
	p.invViewProj.columns[0].x=w*.5f;
	p.invViewProj.columns[1].y=h*.5f;
	p.invViewProj.columns[2].z=10;
	// Give the thin raster and its donor a published partial-block plane.
	const int side = 16, planeZ = 8;
	p.grid = (simd_float4){-8, -8, -8, side};
	GiScene fixture = g->current;
	fixture.cells = [s->device newBufferWithLength:16 + side*side*side*sizeof(GiCell) options:MTLResourceStorageModeShared];
	check(fixture.cells != nil, "allocate thin receiver geometry");
	memset(fixture.cells.contents, 0, fixture.cells.length);
	GiCell *published = (GiCell *)((uint32_t *)fixture.cells.contents + 4);
	for (int by = 0; by < side; by++) for (int bx = 0; bx < side; bx++)
		published[giIndex(bx,by,planeZ,side)].albedo[3] = 2;
	GiCell *receiver = published + giIndex(8,8,planeZ,side);
	int x=w/2,y=h/2;
	int u=(int)floor((x+.5)*s->w/w-.5)+2, v=(int)floor((y+.5)*s->h/h-.5);
	int sx=(int)floor((u+.5)*w/s->w),sy=(int)floor((v+.5)*h/s->h);
	int mx=(x+sx+1)/2,my=(y+sy+1)/2;
	float z=.03f;
	_Float16 zero[4]={0}, material[4]={.8,.8,.8,0}, sample[4]={.5,.5,.5,1};
	uint16_t payload=(5u<<11u)|2047u;
	memcpy(material+3,&payload,2);
	fill(e,s->raw,zero,8);fill(e,s->diffuse,sample,8);fill(e,s->output,sample,8);
	clearDepth(e,depth,z);fill(e,s->rasterDepth,&z,4);
	giWriteTestTexel(e,s->raw,u,v,sample,8);
	for(int kind=0;kind<6;kind++) {
		// A traceable nearby donor remains, but kind 5 has raster-only geometry
		// at the receiving pixel. A full-resolution primary ray would reject it.
		receiver->albedo[3] = kind == 5 ? 0 : 2;
		fill(e,s->material,zero,8);
		giWriteTestTexel(e,s->material,x,y,material,8);
		giWriteTestTexel(e,s->material,sx,sy,material,8);
		if (kind!=1) giWriteTestTexel(e,s->material,mx,my,material,8);
		_Float16 normal[4]={0,0,kind==2?-1:1,kind==4?1:0};
		float sampleDepth=kind==3?z+.01f:z;
		giWriteTestTexel(e,s->normal,u,v,normal,8);
		giWriteTestTexel(e,s->depth,u,v,&sampleDepth,4);
		giPixelCompose(s,mc_frame_cmd(e),&p,scene,depth,testGpu,giCompositePipeline(s,scene.pixelFormat,false,false),
		               s->output,&fixture,false);
		float *frame=pixels(e,scene);
		bool covered=frame[4*(x+w*y)+1]>.4f;
		free(frame);
		check(covered==(kind==0),"reconstruct only the connected, coplanar, matching terrain sample");
	}
    // An interpolated leaf may cross a voxel border, but an opaque wall cannot
    // bridge disconnected pieces of foliage, even at identical depth and normal.
    p.invViewProj.columns[0].x=w*.06f;
    p.invViewProj.columns[1].y=h*.06f;
    p.invViewProj.columns[3].x=.90f;
    _Float16 blade[4]={.8,.8,.8,0};
    uint16_t leafPayload=0x7000u+32u+(16u<<6);
    memcpy(blade+3,&leafPayload,2);
    fill(e,s->replaced,sample,8);
    for(int test=0;test<4;test++){
        fill(e,s->material,zero,8);
        giWriteTestTexel(e,s->material,x,y,blade,8);
        giWriteTestTexel(e,s->material,sx,sy,blade,8);
        if(test!=2) giWriteTestTexel(e,s->material,mx,my,test==1?material:blade,8);
        _Float16 leafNormal[4]={0,0,1,test==3?0:3};
        giWriteTestTexel(e,s->normal,u,v,leafNormal,8);
        giWriteTestTexel(e,s->depth,u,v,&z,4);
        giPixelCompose(s,mc_frame_cmd(e),&p,scene,depth,testGpu,giCompositePipeline(s,scene.pixelFormat,false,false),s->output,&fixture,false);
        float *frame=pixels(e,scene);bool covered=frame[4*(x+w*y)+1]>.4f;free(frame);
        check(covered==(test==0),"reconstruct only continuous foliage with the same receiver class");
    }
    printf("UPSAMPLE thin foliage spans a block border; terrain bridge, gap and terrain history rejected\n");
	printf("UPSAMPLE thin connected terrain recovered, raster-only receiver, gap, reversed normal, parallel offset and entity rejected\n");
	[fixture.cells release];
}

// Alternate only the presence of indirect-light observations, keeping the exact
// primary raster, material, absorbed light and framebuffer contents fixed.
static void checkEmitterCoverage(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene,
                                 id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	int w = (int)scene.width, h = (int)scene.height, n = gp->info[0];
	memset(cells, 0, n*n*n*sizeof(*cells));
	GiCell *lamp = cells + giIndex(10,8,6,n);
	*lamp = (GiCell){.albedo = {.5, .5, .5, 1}, .emission = {1., .75, .5, 0}};
	publish(g, cells, gp);
	p.screen = (simd_float4){w, h, s->w, s->h};
	p.settings.y = 0;
	_Float16 black[4] = {0}, valid[4] = {0,0,0,1}, albedo[4] = {.5,.5,.5,1};
	_Float16 normal[4] = {0,0,1,0}, mat[4] = {.5,.5,.5,0};
	uint16_t payload = (5u << 11u) | 2047u;
	memcpy(mat+3, &payload, sizeof(payload));
	fill(e,s->material,mat,8); fill(e,s->rasterDepth,&z,4); clearDepth(e,depth,z);
	fill(e,s->diffuse,albedo,8); fill(e,s->normal,normal,8); fill(e,s->depth,&z,4); fill(e,s->output,black,8);
	for (int scenario=0; scenario<4; scenario++) {
		// The framebuffer contains independent lighting in addition to the term
		// that PTGI replaces. Its emissive material mask can also be artist-authored.
		_Float16 replaced[4] = {.125,.125,.125,1}, base[4] = {.1875,.1875,.1875,1};
		if (scenario == 1) { replaced[0]=1.25; base[0]=1.3125; }
		if (scenario == 2) replaced[3]=0;
		if (scenario == 3) { lamp->emission[0]=lamp->emission[1]=lamp->emission[2]=0; publish(g,cells,gp); }
		fill(e,s->replaced,replaced,8);
		float observed[2][3];
		for (int seen=0; seen<2; seen++) {
			fill(e,scene,base,8); fill(e,s->raw,seen ? valid : black,8);
			giPixelCompose(s,mc_frame_cmd(e),&p,scene,depth,testGpu,giCompositePipeline(s,scene.pixelFormat,false,false),
			               s->output,&g->current,false);
			float *frame=pixels(e,scene);
			memcpy(observed[seen],frame+4*(w/2+2+w*(h/2)),sizeof(observed[seen])); free(frame);
		}
		printf("EMISSION scenario=%d missing=%.5f,%.5f,%.5f observed=%.5f,%.5f,%.5f\n",scenario,
		       observed[0][0],observed[0][1],observed[0][2],observed[1][0],observed[1][1],observed[1][2]);
		for (int c=0;c<3;c++) {
			float physical = scenario < 2 ? (float[]){1,.75,.5}[c] : 0;
			float expected = base[c] - replaced[c] + physical;
			check(fabs(observed[1][c]-expected)<.001, "observed emitter preserves reflected and emitted terms");
			check(fabs(observed[0][c]-fmaxf(base[c],expected))<.001, "emitter stays visible between diffuse observations");
		}
	}
}
