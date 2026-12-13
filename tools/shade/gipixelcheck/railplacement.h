// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Two disconnected model quads share a plane and a Minecraft block. Supply
// the light from a red and a blue baffled source at the actual traced positions
// so the test isolates geometry reconstruction from path-sampling noise.
static simd_float4x4 railView(float pitch, float yaw) {
	float cx = cosf(pitch), sx = sinf(pitch), cy = cosf(yaw), sy = sinf(yaw);
	simd_float4x4 turn = {.columns={{cy,0,-sy,0},{0,1,0,0},{sy,0,cy,0},{0,0,0,1}}};
	simd_float4x4 tilt = {.columns={{1,0,0,0},{0,cx,sx,0},{0,-sx,cx,0},{0,0,0,1}}};
	return simd_mul(tilt, turn);
}
static void railModels(GiState *g, GiCell *cells, GiParams *gp, int first, bool closeGap) {
	int n = gp->info[0];
	memset(cells, 0, (size_t)n*n*n*sizeof(*cells));
	for (int z=0; z<n; z++) for (int y=0; y<n; y++) for (int x=0; x<n; x++) {
		GiCell *c = cells + giIndex(x,y,z,n);
		for (int j=0; j<3; j++) c->albedo[j]=.7;
		if (z==11 || z==15) c->albedo[3]=1;
		if (x==16 && z==13) { c->albedo[3]=2; c->sky[2]=-(float)(first+1); c->sky[3]=2; }
	}
	uint32_t white=0xffffffffu;
	GiDetail detail={.u={0,0,1,0},.v={0,1,0,0},.texture={0,1,1,0},.mean={1,1,1,0}};
	check(mc_gi_details(g,&detail,1,&white,1),"opaque rail model material");
	GiModelFace rails[] = {
		{.minimum={0,0,21299}, .maximum={0,32768,29164}, .flags=0,.material=2},
		{.minimum={0,0,8520}, .maximum={0,32768,16056}, .flags=0,.material=2}
	};
	if (closeGap) {rails[0].minimum[2]=17039;rails[0].maximum[2]=24904;}
	int count=first+2;
	GiModelFace *table=calloc(count,sizeof(*table));
	memcpy(table+first,rails,sizeof(rails));
	check(!g->modelRects && !mc_gi_model_registry(g,NULL,2),"missing optional registry cannot be read");
	check(mc_gi_model_registry(g,table,count) && g->modelRects.length == 16 + count*sizeof(*table),"one packed rectangle table per registry");
	check(!mc_gi_model_registry(g,table,65537),"a registry larger than the asset limit cannot replace the published table");
	publishModels(g,cells,gp,table,count);
	check(g->current.modelRects == g->modelRects,"the completed scene retains its immutable registry");
	check(mc_gi_model_registry(g,NULL,0) && !g->modelRects,"clear the registry on resource reload");
	const uint32_t *snapshot=g->current.modelRects.contents;
	check(snapshot && snapshot[0] == count && !memcmp((GiModelFace *)(snapshot+4)+first,rails,sizeof(rails)),"the previous scene retains the exact old rectangles");
	free(table);
}
// -0 carries both a partial receiver and a full extinction. Verify both bits
// through the texture path after history has accumulated on a real rail.
static void railLightOff(GiPixel *s, Enc *e, GiPixelParams p, const float *albedo, _Float16 *raw, int center, GiScene *scene) {
	int n=s->w*s->h;
	_Float16 *guide=malloc(n*4*sizeof(*guide));
	for (int i=0; i<n*4; i++) guide[i]=albedo[i];
	for (int f=0; f<4; f++) check(denoiseFixtureFrame(s,mc_frame_cmd(e),&p,0,scene),"accumulate rail history");
	float *history=pixels(e,s->filter.color[s->filter.read]);
	check(history[4*center+3]>=3,"a held partial face accumulates evidence before its light turns off");
	free(history);
	for (int i=0; i<n; i++) if (signbit(albedo[4*i+3]) || albedo[4*i+3]>1) {
		uint16_t negativeZero=0x8000u;
		memcpy(guide+4*i+3,&negativeZero,2);
		raw[4*i]=raw[4*i+1]=raw[4*i+2]=0;
	}
	filterUpload(e,s->diffuse,guide,8);filterUpload(e,s->raw,raw,8);
	check(denoiseFixtureFrame(s,mc_frame_cmd(e),&p,0,scene),"extinguish the sampled rail light");
	history=pixels(e,s->filter.color[s->filter.read]);
	check(history[4*center+3]==1 && history[4*center]==0 && history[4*center+2]==0,"full source extinction drops rail radiance and history immediately");
	free(history);free(guide);
	id<MTLBuffer> observed=[s->device newBufferWithLength:256 options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> b=[mc_frame_cmd(e) blitCommandEncoder];
	[b copyFromTexture:s->filter.surface[s->filter.read] sourceSlice:0 sourceLevel:0
	    sourceOrigin:MTLOriginMake(center%s->w,center/s->w,0) sourceSize:MTLSizeMake(1,1,1)
	    toBuffer:observed destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256];
	[b endEncoding];finish(e);
	check((((uint32_t *)observed.contents)[1]>>28)==0xeu,"negative zero preserves the partial surface identity");
	[observed release];
}
// Two disjoint baked faces alternate at one trace texel under subpixel jitter.
// They see different light, and neither may borrow the other's color.
static void alternateRailHistory(GiPixel *s, GiState *g, Enc *e, GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	railModels(g, cells, gp, 0, false);
	const _Float16 normal[4] = {0, 0, 1, 0}, still[2] = {0, 0};
	const uint8_t clear = 0, edited = 255;
	fill(e, s->normal, normal, 8);
	fill(e, s->motion, still, 4);
	fill(e, s->depth, &z, 4);
	fill(e, s->reactive, &clear, 1);
	p.screen = (simd_float4){s->renderW, s->renderH, s->w, s->h};
	p.prevViewProj = simd_inverse(p.invViewProj);
	p.settings.z = 2;
	int center = 4 * (s->w/2 + s->w * (s->h/2));
	float minAge = 1000, error = 0, leak = 0, resetAge = 0;
	// Observe each face for long enough to exercise the ninth sample-count bit.
	enum { edit = 600, move = 603, cut = 606, gap = 609, publication = 615 };
	for (int frame = 0; frame < publication + 2; frame++) {
		int face = frame & 1, channel = face ? 2 : 0;
		float expected = face ? .25f : .5f;
		_Float16 albedo[4] = {1, 1, 1, 0}, raw[4] = {0, 0, 0, 1};
		uint16_t code = 0xbc01 + face;
		memcpy(albedo + 3, &code, 2);
		raw[channel] = frame % 4 < 2 ? 0 : 2*expected;
		if (frame == edit) fill(e, s->reactive, &edited, 1);
		if (frame == edit + 1) fill(e, s->reactive, &clear, 1);
		if (frame == move) p.grid.x += .01;
		if (frame == publication) g->current.serial++;
		p.control.z = frame + (frame >= gap ? 10 : 0);
		fill(e, s->diffuse, albedo, 8);
		fill(e, s->raw, raw, 8);
		check(denoiseFixtureFrame(s, mc_frame_cmd(e), &p, frame == 0 || frame == cut, &g->current), "trace two independently lit model faces");
		if (frame >= edit - 6) {
			float *v = pixels(e, s->filter.color[s->filter.read]);
			if (frame < edit) {
				minAge = fminf(minAge, v[center+3]);
				error = fmaxf(error, fabsf(v[center+channel] - expected));
				leak = fmaxf(leak, v[center+2-channel]);
			} else if (frame <= edit+1 || frame == move || frame == move+1 || frame == cut || frame == cut+1 ||
			           frame == gap || frame == gap+1 || frame >= publication) {
				resetAge = fmaxf(resetAge, v[center+3]);
			}
			free(v);
		} else if (!(frame % 12)) finish(e);
	}
	printf("ALTERNATE-MODEL minimum_age=%.1f color_error=%.6f cross_face=%.6f reset_age=%.1f\n", minAge, error, leak, resetAge);
	check(minAge >= 295 && error < .016 && leak == 0, "each alternating face accumulates only its own incident light");
	check(resetAge == 1, "source edits, motion, cuts, missed frames and scene publication invalidate displaced model observations");
}
static void checkRailPlacement(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                              GiPixelParams p, GiCell *cells, GiParams *gp) {
	const int w=scene.width, h=scene.height, n=w*h, rw=s->w, rh=s->h;
	const simd_float3 light[]={{.125,.125,.125},{.75,0,0},{0,0,.75},{.75,.25,.0625}};
	uint8_t *surface=malloc(n);
	float *zbuf=malloc(n*sizeof(*zbuf));
	_Float16 *material=malloc(n*4*sizeof(*material)), *exact=calloc(rw*rh*4,sizeof(*exact));
	size_t pitch=(rw*sizeof(float)+255)&~(size_t)255;
	id<MTLBuffer> sampledDepth=[e->ctx->device newBufferWithLength:pitch*rh options:MTLResourceStorageModeShared];
	int first=getenv("GI_RAIL_FIRST") ? atoi(getenv("GI_RAIL_FIRST")) : 0;
	bool closeGap=getenv("GI_RAIL_CLOSE")!=NULL;
	check(first>=0 && first<=65534,"fixture registry range");
	railModels(g,cells,gp,first,closeGap);
	p.settings.y=1;
	p.screen=(simd_float4){w,h,rw,rh};
	p.projection.columns[0].x=1.16f;p.projection.columns[1].y=1.74f;
	const int phases[]={9,14,22,23};
	bool enabled=p.settings.z>1.5 && w>1.9*rw;
	bool compute=p.settings.z>1.5;
	int moved=0, tested=0, covered=0;
	float wrong=0,detailError=0;
	for (unsigned k=0; k<sizeof(phases)/sizeof(phases[0]); k++) {
		float sway=sinf(phases[k]*(2*M_PI/64));
		simd_float3 cam={.08f*sway,.01f*sway,.08f*sway};
		p.view=railView((15+4*sway)*M_PI/180,(5+6*sway)*M_PI/180);
		p.grid.xyz=(simd_float3){-15.6f,-8.5f,-16.95f}-cam;
		simd_float4x4 vp=simd_mul(p.projection,p.view);
		p.invViewProj=simd_inverse(vp);p.prevViewProj=vp;p.control.w=1;p.control.z=113+phases[k];
		for (int y=0; y<h; y++) for (int x=0; x<w; x++) {
			int i=y*w+x;
			simd_float3 ray=simd_mul(simd_transpose(p.view),(simd_float4){
				((x+.5f)*2/w-1)/p.projection.columns[0].x,((y+.5f)*2/h-1)/p.projection.columns[1].y,-1,0}).xyz;
			float t=(-4.95f-cam.z)/ray.z;
			float side=(.4f-cam.x)/ray.x;
			simd_float3 at=cam+side*ray;
			int id=0;
			if (side>0 && side<t && fabsf(at.y)<1.85f) {
				if (at.z>(closeGap ? -3.43f : -3.30f) && at.z<(closeGap ? -3.19f : -3.06f)) id=1;
				if (at.z> -3.69f && at.z< -3.46f) id=2;
				if (id) t=side;
			}
			float front=(-.95f-cam.z)/ray.z;
			simd_float3 cover=cam+front*ray;
			if (fabsf(cover.y-.15f-.1f*sway)<.025f && fabsf(cover.x-.12f)<.22f) { id=3; t=front; }
			surface[i]=id;
			zbuf[i]=p.projection.columns[3].z/t-p.projection.columns[2].z;
			material[4*i]=material[4*i+1]=material[4*i+2]=((x^y)&1) ? .25 : .75;
			uint16_t guide=((id==1 || id==2 ? 2u : 5u)<<11)|2047u;
			memcpy(material+4*i+3,&guide,sizeof(guide));
		}
		filterUpload(e,s->material,material,8);filterUpload(e,s->rasterDepth,zbuf,4);filterUpload(e,depth,zbuf,4);
		check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>0,"trace the partial rail model");
		id<MTLBlitCommandEncoder> blit=[mc_frame_cmd(e) blitCommandEncoder];
		[blit copyFromTexture:s->depth sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
		    sourceSize:MTLSizeMake(rw,rh,1) toBuffer:sampledDepth destinationOffset:0
		    destinationBytesPerRow:pitch destinationBytesPerImage:pitch*rh];
		[blit endEncoding];
		int firstRail=-1;
		float *raw=pixels(e,s->raw), *normal=pixels(e,s->normal), *albedo=pixels(e,s->diffuse);
		for (int v=0; v<rh; v++) for (int u=0; u<rw; u++) {
			int i=u+v*rw,x=floorf((u+.5f)*w/rw),y=floorf((v+.5f)*h/rh);
			float validity=raw[4*i+3];
			check(validity == 1,"each fixture ray has a valid opaque primary hit");
			// The five-by-five offset is encoded exactly in half precision.
			int offset = normal[4*i+3] < 0 ? (int)-normal[4*i+3] : 0;
			if (offset) {
				check(enabled && !((u+v)&1),"only the active checkerboard half may move");
				x+=(offset-1)%5-2;y+=(offset-1)/5-2;moved++;
			}
			float observed=((float *)((char *)sampledDepth.contents+v*pitch))[u];
			// A texel centre that falls exactly on a raster pixel's edge (5/12 of this width puts every fifth one there; 40% of
			// 1728 has them too) may round to either pixel on the GPU: every kernel takes it by the same expression, so take
			// the side the trace took.
			float fx=(u+.5f)*w/rw, fy=(v+.5f)*h/rh;
			if (fabsf(observed-zbuf[x+w*y])>=1e-7) {
				if (fx==floorf(fx) && x>0 && fabsf(observed-zbuf[x-1+w*y])<1e-7) x--;
				else if (fy==floorf(fy) && y>0 && fabsf(observed-zbuf[x+w*(y-1)])<1e-7) y--;
			}
			check(((int)floorf((x+.5f)*rw/w)==u || (fx==floorf(fx) && (int)floorf((x+1.5f)*rw/w)==u)) &&
			      ((int)floorf((y+.5f)*rh/h)==v || (fy==floorf(fy) && (int)floorf((y+1.5f)*rh/h)==v)),"a relocated ray stays in its footprint");
			int raster=x+w*y,id=surface[raster];
			check(fabsf(observed-zbuf[raster])<1e-7,"actual trace depth agrees with the encoded location");
			bool rail=id==1 || id==2;
			check((signbit(albedo[4*i+3]) || albedo[4*i+3]>1)==(compute && rail),"only compute partial receivers carry signed power");
			if (rail && compute && w!=rw) {
				int face=first+id-1;
				check(face<16383 ? albedo[4*i+3]<-1 : albedo[4*i+3]>1,"stable rails encode a global ID or an exact local ordinal");
			}
			if (rail && firstRail<0) firstRail=i;
			check(normal[4*i]==(rail?-1:0) && normal[4*i+2]==(rail?0:1),"true sampled normal agrees with the registered location");
			for (int c=0; c<3; c++) {
				check(fabsf(albedo[4*i+c]-material[4*raster+c])<.001f,"actual raster texture value agrees with the encoded location");
				exact[4*i+c]=light[id][c]*albedo[4*i+c];
			}
			exact[4*i+3]=validity;
		}
		free(raw);free(normal);
		if (compute) {
			filterUpload(e,s->raw,exact,8);
			check(denoiseFixtureFrame(s,mc_frame_cmd(e),&p,1,&g->current),"reconstruct the true two-source incident lighting");
		} else filterUpload(e,s->output,exact,8);
		giPixelCompose(s,mc_frame_cmd(e),&p,scene,depth,testGpu,giCompositePipeline(s,scene.pixelFormat,false,false),s->output,&g->current,false);
		float *out=pixels(e,scene);
		for (int i=0; i<n; i++) {
			int id=surface[i];
			if (id==1 || id==2) {
				tested++;int channel=id==1?0:2;
				wrong=fmaxf(wrong,out[4*i+2-channel]);
				if (out[4*i+channel]>.01f) {
					covered++;
					detailError=fmaxf(detailError,fabsf(out[4*i+channel]-.75f*material[4*i+channel]));
				}
			}
		}
		free(out);
		if (compute && k==0) {
			check(firstRail>=0,"at least one rail is traced");
			railLightOff(s,e,p,albedo,exact,firstRail,&g->current);
			p.control.w=0;p.settings.z=0;
			check(mc_gipixel_resolve(s,g,e,scene,depth,&p)==1 && s->lastReset,"switching to raw drops compute history");
			float *unsignedPower=pixels(e,s->diffuse);
			for (int i=0; i<rw*rh; i++) check(!signbit(unsignedPower[4*i+3]) && unsignedPower[4*i+3]<=1,"raw mode writes ordinary unsigned guides");
			free(unsignedPower);
			p.settings.z=2;
			check(mc_gipixel_resolve(s,g,e,scene,depth,&p)==3 && s->lastReset,"returning to compute creates fresh history");
		}
		free(albedo);
	}
	printf("PLACEMENT grid=%dx%d moved=%d correctCoverage=%.4f wrongRail=%.5f textureError=%.5f\n",rw,rh,moved,(double)covered/tested,wrong,detailError);
	check(enabled==(moved>0),"only reduced compute rays relocate within their footprint");
	if (compute) check(wrong<.002f && detailError<.002f && covered>tested*.40,"reject the disconnected differently lit rail and retain its full-resolution texture");
	if (enabled) {
		// Simulate a raster edit preceding publication of its ray geometry.
		// Every original full-cube observation remains available on this frame.
		for (int row = 0; row < gp->info[0]; row++)
			cells[giIndex(16,row,13,gp->info[0])] = (GiCell){0};
		publish(g,cells,gp);
		check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>0,"trace during partial model publication");
		float *frame = pixels(e,s->raw);
		int missing = 0;
		for (int v = 0; v < rh; v++) for (int u = 0; u < rw; u++) {
			int x = (2*u + 1)*w/(2*rw), y = (2*v + 1)*h/(2*rh);
			int id = surface[x + w*y];
			bool rail = id == 1 || id == 2;
			if (rail) missing++;
			check((frame[4*(u+v*rw)+3] > .5) == !rail,
			      "missing partial geometry preserves the original full-cube ray");
		}
		check(missing>0,"fixture contains unpublished model samples");
		free(frame);
	}
	[sampledDepth release];
	free(surface);free(zbuf);free(material);free(exact);
}

// Rotate a beam through both in-plane axes for each face normal. The probe
// invokes the production rectangle test on a real Metal grid and registry.
static void checkRailSeams(Ctx *ctx, NSString *shaders) {
	const unsigned count=12, variants=9, side=4;
	id<MTLBuffer> table=[ctx->device newBufferWithLength:16+count*sizeof(GiModelFace) options:MTLResourceStorageModeShared];
	((uint32_t *)table.contents)[0]=count;
	GiModelFace *faces=(GiModelFace *)((uint32_t *)table.contents+4);
	for (int i=0; i<count; i++) {
		int direction=i/2, axis=direction/2, longAxis=(axis+1+(i&1))%3, shortAxis=3-axis-longAxis;
		faces[i]=(GiModelFace){.flags=direction,.material=2};
		faces[i].minimum[axis]=faces[i].maximum[axis]=16384;
		faces[i].maximum[longAxis]=32768;
		faces[i].minimum[shortAxis]=8192;faces[i].maximum[shortAxis]=24576;
	}
	id<MTLBuffer> storage=[ctx->device newBufferWithLength:16+side*side*side*sizeof(GiCell) options:MTLResourceStorageModeShared];
	memset(storage.contents,0,storage.length);
	GiCell *cells=(GiCell *)((uint32_t *)storage.contents+4);
	for (unsigned z=0;z<side;z++) for (unsigned y=0;y<side;y++) for (unsigned x=0;x<side;x++) {
		GiCell *cell=cells+giIndex(x,y,z,side);cell->albedo[3]=2;
		cell->sky[2]=x && y && z ? -1 : -2;cell->sky[3]=count;
	}
	NSString *probe=@R"(
	kernel void rail_seams(device const uint *storage [[buffer(0)]], device const uint *registry [[buffer(1)]],
	                       device uint *result [[buffer(2)]], uint i [[thread_position_in_grid]]) {
		uint f=i/9, test=i%9, dir=f/2, axis=dir/2, seam=(axis+1+(f&1))%3, across=3-axis-seam;
		float3 n=0; n[axis]=(dir&1)?1.:-1.;
		int3 target=int3(1);float3 center=float3(target)+.5, donor=center;
		if (test==1) donor[seam]+=1.;
		if (test==2) donor[across]+=1.;
		if (test==3) { donor[seam]+=1.;donor[across]+=1.; }
		if (test==4) donor[axis]+=1.;
		if (test==5) donor[across]+=.40;
		if (test==6) donor[seam]-=1.; // The neighbor selected a different model.
		if (test==7) donor[seam]+=2.;
		if (test==8) donor[axis]+=.03;
		uint face=giBakedFace(center,center,target,n,f,1,registry);
		result[i]=face!=~0u && giConnectedBakedDonor(donor,target,n,face,0,12,giGrid(storage),4,registry);
	})";
	NSError *error=nil; MTLCompileOptions *options=[[MTLCompileOptions new] autorelease];
	options.languageVersion=MTLLanguageVersion3_0;
	id<MTLLibrary> library=[ctx->device newLibraryWithSource:[shaders stringByAppendingString:probe] options:options error:&error];
	check(library!=nil,error.localizedDescription.UTF8String);
	id<MTLFunction> function=[library newFunctionWithName:@"rail_seams"];
	id<MTLComputePipelineState> pipeline=[ctx->device newComputePipelineStateWithFunction:function error:&error];
	check(pipeline!=nil,error.localizedDescription.UTF8String);
	id<MTLBuffer> result=[ctx->device newBufferWithLength:count*variants*4 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> cb=[ctx->queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cb computeCommandEncoder];
	[enc setComputePipelineState:pipeline];[enc setBuffer:storage offset:0 atIndex:0];
	[enc setBuffer:table offset:0 atIndex:1];[enc setBuffer:result offset:0 atIndex:2];
	[enc dispatchThreads:MTLSizeMake(count*variants,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
	[enc endEncoding];[cb commit];[cb waitUntilCompleted];
	check(cb.status==MTLCommandBufferStatusCompleted,"native rotated beam seam probe");
	for (int i=0; i<count*variants; i++) check(((uint32_t *)result.contents)[i]==(i%variants<2),"only the same rectangle and its proved continuation can supply light");
	printf("PLACEMENT rotatedBeamCases=%u\n",count*variants);
	[result release];[pipeline release];[function release];[library release];[storage release];[table release];
}
