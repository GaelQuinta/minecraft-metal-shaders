// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A purple 3x3 rectangle consists of nine point sources, not one area emitter.
// A partial shutter distinguishes each member's actual visibility and color
// when other warm and green points compete for the same single shadow ray.
static void checkPointGroupClassification(void) {
	GiPointGroup groups[GI_POINT_GROUPS]={0};
	GiLight lights[9]={0};
	for (uint32_t i=0;i<9;i++) {
		uint32_t y=10+i%3,z=8+i/3;
		lights[i].position=(simd_float4){12.5f,y+.5f,z+.5f,0};
		lights[i].distribution.z=giIndex(12,y,z,32);
		lights[i].power=(simd_float4){.88f,.546f,1.29f,0};
	}
	check(giFindPointGroups(groups,lights,9,32)==1 && (groups[0].upperCount>>24)==9,
	      "publish a single equal-power 3x3 group in sorted cell order");
	for (uint32_t i=0;i<9;i++) check(groups[0].source[i]==i,"lookup returns every actual source exactly once");
	lights[4].power.y=1.15f;
	check(!giFindPointGroups(groups,lights,9,32),"differently colored central source leaves no intact 2x2 patch");
	lights[4].power=lights[0].power;
	lights[4].position.w=1;
	check(!giFindPointGroups(groups,lights,9,32),"finite emitters retain their ordinary MIS density");
}

static void checkPlacedLightGroups(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                   id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	checkPointGroupClassification();
	const uint32_t n=gp->info[0],w=s->w,h=s->h,frames=36;
	simd_uint3 at[15];
	simd_float3 power[15];
	for (uint32_t i=0;i<9;i++) {
		at[i]=(simd_uint3){9+i%3,8+i/3,11};
		power[i]=(simd_float3){.88,.546,1.29};
	}
	const simd_uint3 rest[]={{4,13,14},{20,11,15},{13,16,17},{21,8,19},{5,6,18},{23,10,21}};
	for (uint32_t i=9;i<15;i++) {
		at[i]=rest[i-9];power[i]=(i&1)?(simd_float3){1.7,.43,.16}:(simd_float3){.25,1.4,.45};
	}
	p.settings=(simd_float4){0,1,0,3};p.sun=p.sky=(simd_float4){0};
	simd_double3 *reference=calloc(w*h,sizeof(*reference));
	for (uint32_t setup=0;setup<8;setup++) {
		const bool singleBin = setup >= 4, isolated = setup == 2 || singleBin;
		const bool shutter = setup == 1 || setup == 6, glass = setup == 3 || setup == 7;
		const bool exactOpen = isolated && !shutter && !glass;
		const simd_float3 absorption = {.8f,.15f,1.6f};
		const unsigned count = setup == 5 ? 4u : isolated ? 9u : 15u;
		// Setup 2 crosses a bin boundary. The other isolated panels fit inside one bin.
		for (uint32_t i=0;i<9;i++) {
			uint32_t width = setup == 5 ? 2u : 3u;
			at[i].x = 9u + i%width;
			at[i].y = (setup == 2 ? 7u : 8u) + i/width;
		}
		memset(reference, 0, w*h*sizeof(*reference));
		memset(cells,0,n*n*n*sizeof(*cells));
		for (uint32_t y=0;y<n;y++) for (uint32_t x=0;x<n;x++) {
			cells[giIndex(x,y,6,n)].albedo[3]=1;
			if (shutter && x<10) cells[giIndex(x,y,9,n)].albedo[3]=1;
			if (glass && x<10) {
				GiCell *pane = cells+giIndex(x,y,9,n);
				pane->sky[2] = 1;
				memcpy(pane->albedo, &absorption, 3*sizeof(float));
			}
		}
		for (uint32_t i=0;i<count;i++) {
			GiCell *c=cells+giIndex(at[i].x,at[i].y,at[i].z,n);
			memcpy(c->emission,&power[i],3*sizeof(float));
		}
		publish(g,cells,gp);
		const uint32_t dim=n/2,slots=6*dim*dim*dim;
		GiScene *snapshot=&g->current;
		uint16_t *indices=NULL, *saved=NULL;
		if (singleBin) {
			check(snapshot->solePointPanel && !snapshot->lightReferences && !snapshot->lightBins,
			      "an isolated one-bin panel needs no spatial selection tables");
		} else {
			indices=(uint16_t *)((GiLightReference *)snapshot->lightReferences.contents+snapshot->lightCount);
			size_t needed=snapshot->lightCount*sizeof(GiLightReference)+slots*sizeof(*indices)+sizeof(GiPointGroup);
			check(snapshot->localPoints && snapshot->lightReferences.length>=needed,"group saved beside ordinary point indices");
			const GiPointGroup *group=(const GiPointGroup *)(indices+slots);
			check((group->upperCount>>24)==9,"all nine physical emitters joined the rectangle");
			saved=malloc(slots*sizeof(*saved));memcpy(saved,indices,slots*sizeof(*saved));
		}
		simd_double3 integrated=0;uint32_t pixelsChecked=0,eligible=0;
		for (uint32_t y=h/4;y<3*h/4;y++) for (uint32_t x=w/4;x<3*w/4;x++) {
			int rx=(x+.5f)*p.screen.x/w,ry=(y+.5f)*p.screen.y/h;
			simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_double3 origin=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);
			origin.z+=.003;
			simd_uint3 region=__builtin_convertvector(origin,simd_uint3)/2;
			if (singleBin || (indices[6*giIndex(region.x,region.y,region.z,dim)+5]&GI_POINT_GROUP_TAG)) eligible++;
			else if (isolated) continue;
			simd_double3 E=0;
			for (uint32_t i=0;i<count;i++) {
				simd_double3 delta=__builtin_convertvector(at[i],simd_double3)+.5-origin;
				double entry=origin.x+(9-origin.z)*delta.x/delta.z,exit=origin.x+(10-origin.z)*delta.x/delta.z;
				if (shutter && fmin(entry,exit)<10) continue;
				double d2=simd_length_squared(delta);
				simd_double3 through = {1,1,1};
				if (glass && fmin(entry,exit)<10) {
					double fraction = fmax(entry,exit)<=10 ? 1 : (10-fmin(entry,exit))/fabs(exit-entry);
					double chord = fraction * sqrt(d2)/delta.z;
					for (unsigned c=0;c<3;c++) through[c]=exp2(-absorption[c]*chord);
				}
				E+=through*.8*__builtin_convertvector(power[i],simd_double3)*(delta.z/(d2*sqrt(d2)));
			}
			reference[x+y*w]=E;integrated+=E;pixelsChecked++;
		}
		check(eligible>0,"primary receivers actually sample the finite point group");
		double rms[2]={0};
		for (uint32_t mode=0;mode<2;mode++) {
			if (singleBin) snapshot->solePointPanel = mode != 0;
			else for (uint32_t i=0;i<slots;i++) indices[i]=(!mode && (saved[i]&GI_POINT_GROUP_TAG))?0:saved[i];
			simd_double3 sum=0;
			double peakRelative = 0;
			for (uint32_t frame=0;frame<frames;frame++) {
				p.control=(simd_uint4){1,2,71531+frame,frame==0};
				check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"real grouped-point visibility resolve");
				float *raw=pixels(enc,s->raw);
				for (uint32_t y=h/4;y<3*h/4;y++) for (uint32_t x=w/4;x<3*w/4;x++) {
					uint32_t k=x+y*w;simd_double3 rgb=simd_make_double3(raw[4*k],raw[4*k+1],raw[4*k+2]);
					if (isolated && reference[k].x == 0) {
						if (shutter) check(simd_reduce_max(rgb) == 0,"fully occluded isolated portal contributes no light");
						continue;
					}
					if (exactOpen) peakRelative=fmax(peakRelative,simd_reduce_max(simd_abs(rgb/reference[k]-1)));
					sum+=rgb;rms[mode]+=simd_length_squared(rgb-reference[k]);
				}
				free(raw);
			}
			simd_double3 ratio=sum/(frames*integrated);
			rms[mode]=sqrt(rms[mode]/(frames*pixelsChecked*3));
			printf("POINT-GROUP emitters=%u shutter=%u glass=%u mode=%u eligible=%u/%u ratio=%.6f,%.6f,%.6f RMS=%.7f\n",count,shutter,glass,mode,eligible,pixelsChecked,ratio.x,ratio.y,ratio.z,rms[mode]);
			check(simd_reduce_max(simd_abs(ratio-1))<.055,"single and grouped proposals agree with all visible RGB source integrals");
			// A fully visible equal-color panel has no remaining visibility variance.
			// Every one-path result must agree with the physical sum at half precision.
			if (exactOpen && mode) {
				printf("OPEN-PANEL samples=%u max per-sample RGB error=%.6f\n",frames*pixelsChecked,peakRelative);
				check(peakRelative<.003,"each open-panel sample equals the sum of all physical point sources");
			}
		}
		if (!shutter && !glass) check(rms[1]<rms[0]*.93,"group reduces raw variance in the unobstructed emitter rectangle");
		free(saved);
	}
	free(reference);
}

// Indirect-only fixture. Every point source is behind the visible receiver.
// A diffuse wall four blocks ahead can illuminate it with one reflection.
// Intersect the independent quadrature segments with the unit-block shutter.
static bool indirectPanelBlocked(simd_double3 from, simd_double3 to) {
	const simd_double3 minimum = {16, 7, 7}, maximum = {17, 11, 8};
	double start = 0, end = 1;
	for (unsigned axis = 0; axis < 3; axis++) {
		double delta = to[axis] - from[axis];
		if (fabs(delta) < 1e-10) {
			if (from[axis] < minimum[axis] || from[axis] > maximum[axis]) return false;
			continue;
		}
		double a = (minimum[axis] - from[axis]) / delta, b = (maximum[axis] - from[axis]) / delta;
		start = fmax(start, fmin(a, b));
		end = fmin(end, fmax(a, b));
	}
	return end > start;
}
static void checkIndirectPanel(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                      id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z, bool shutter) {
	const uint32_t n=gp->info[0], w=s->w, h=s->h;
	memset(cells,0,n*n*n*sizeof(*cells));
	for (unsigned y=5;y<13;y++) for (unsigned x=7;x<14;x++)
		cells[giIndex(x,y,6,n)].albedo[3]=1;
	simd_float3 donorColor={.70,.82,.54};
	for(unsigned y=4;y<15;y++)for(unsigned x=6;x<20;x++) {
		GiCell *cell=cells+giIndex(x,y,11,n);cell->albedo[3]=1;
		memcpy(cell->albedo,&donorColor,3*sizeof(float));
	}
	if (shutter) for (unsigned y=7;y<11;y++) cells[giIndex(16,y,7,n)].albedo[3]=1;
	enum { count=18 };
	simd_float3 positions[count],powers[count];
	for(unsigned i=0;i<count;i++){
		unsigned x=i<9?15+i%3:22+(i-9)%3, y=i<9?7+i/3:4+2*((i-9)/3);
		positions[i]=(simd_float3){x+.5f,y+.5f,6.5f};
		powers[i]=i<9?(simd_float3){.81,.47,1.32}:(i&1?(simd_float3){.52,.93,.28}:(simd_float3){.75,.18,.36});
		memcpy(cells[giIndex(x,y,6,n)].emission,powers+i,3*sizeof(float));
	}
	publish(g,cells,gp);
	check(g->current.localPoints,"scene publishes a sampled point-light panel");
	const unsigned tiles=n/2;
	const uint16_t *indices=(const uint16_t *)((const GiLightReference *)g->current.lightReferences.contents+g->current.lightCount);
	unsigned groupedDonors=0, blockedPanelSegments=0;
	const unsigned steps=64;simd_double3 *donor=calloc(steps*steps,sizeof(*donor));
	for(unsigned y=0;y<steps;y++)for(unsigned x=0;x<steps;x++){
		simd_double3 point={6+(x+.5)*14/steps,4+(y+.5)*11/steps,10.998};
		simd_uint3 tile=__builtin_convertvector(point,simd_uint3)/2;
		groupedDonors+=(indices[6*giIndex(tile.x,tile.y,tile.z,tiles)+4]&GI_POINT_GROUP_TAG)!=0;
		simd_double3 sum=0;
		for(unsigned i=0;i<count;i++){
			simd_double3 delta=__builtin_convertvector(positions[i],simd_double3)-point;
			double dsq=simd_length_squared(delta);
			// Verify the entire segment is clear of the receiver slab. All
			// sources sit beyond its positive-X edge, even at its front plane.
			check(point.x+(7-point.z)*delta.x/delta.z>=14,"donor sees each actual point");
			if (shutter && indirectPanelBlocked(point, point+delta)) {
				blockedPanelSegments += i < 9;
				continue;
			}
			sum+=__builtin_convertvector(powers[i],simd_double3)*(-delta.z/(dsq*sqrt(dsq)));
		}
		donor[x+steps*y]=sum*__builtin_convertvector(donorColor,simd_double3);
	}
	check(groupedDonors>0,"the reflecting wall is close enough to the physical group");
	if (shutter) check(blockedPanelSegments > 0 && blockedPanelSegments < steps*steps*9,
	                  "shutter only partially occludes the emitting panel");
	printf("INDIRECT-PANEL eligible donor quadrature points=%u/%u\n",groupedDonors,steps*steps);
	simd_double3 *reference=calloc(w*h,sizeof(*reference));simd_double3 total=0;unsigned covered=0;
	for(unsigned y=h/4;y<3*h/4;y++)for(unsigned x=w/4;x<3*w/4;x++){
		int rx=(x+.5f)*p.screen.x/w,ry=(y+.5f)*p.screen.y/h;
		simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
		simd_double3 origin=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);origin.z+=.003;
		simd_double3 light=0;
		for(unsigned j=0;j<steps;j++)for(unsigned i=0;i<steps;i++){
			simd_double3 to=(simd_double3){6+(i+.5)*14/steps,4+(j+.5)*11/steps,11}-origin;
			if (shutter && indirectPanelBlocked(origin, origin+to)) continue;
			double dsq=simd_length_squared(to);
			light+=donor[i+steps*j]*(to.z*to.z/(M_PI*dsq*dsq));
		}
		reference[x+y*w]=light*(.8*14*11/(steps*steps));total+=reference[x+y*w];covered++;
	}
	free(donor);
	p.sun=p.sky=(simd_float4){0};p.settings=(simd_float4){1,1,0,3};
	for(int mode=0;mode<=1;mode++){
		p.settings.x=mode;
		simd_double3 observed=0;double err=0;
		unsigned frames=mode==0?4:256;
		for(unsigned frame=0;frame<frames;frame++){
			p.control=(simd_uint4){1,1,42217+frame,frame==0};
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"trace indirect-only panel room");
			float *raw=pixels(enc,s->raw);
			for(unsigned y=h/4;y<3*h/4;y++)for(unsigned x=w/4;x<3*w/4;x++){
				unsigned k=x+y*w;simd_double3 rgb={raw[4*k],raw[4*k+1],raw[4*k+2]};
				observed+=rgb;err+=simd_length_squared(rgb-reference[k]);
			}
			free(raw);
		}
		simd_double3 ratio=observed/(frames*total);double rms=sqrt(err/(frames*covered*3));
		printf("INDIRECT-PANEL shutter=%d mode=%d frames=%u receivers=%u ratio=%.6f/%.6f/%.6f rawRMS=%.7f\n",shutter,mode,frames,covered,ratio.x,ratio.y,ratio.z,rms);fflush(stdout);
		if(mode==0)check(simd_reduce_max(observed)<1e-6,"direct sources cannot illuminate the visible receiver");
		else check(simd_reduce_max(simd_abs(ratio-1))<.035,"indirect RGB agrees with independent two-surface integral");
	}
	free(reference);
}
