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
	for (uint32_t shutter=0;shutter<2;shutter++) {
		memset(cells,0,n*n*n*sizeof(*cells));
		for (uint32_t y=0;y<n;y++) for (uint32_t x=0;x<n;x++) {
			cells[giIndex(x,y,6,n)].albedo[3]=1;
			if (shutter && x<10) cells[giIndex(x,y,9,n)].albedo[3]=1;
		}
		for (uint32_t i=0;i<15;i++) {
			GiCell *c=cells+giIndex(at[i].x,at[i].y,at[i].z,n);
			memcpy(c->emission,&power[i],3*sizeof(float));
		}
		publish(g,cells,gp);
		const uint32_t dim=n/2,slots=6*dim*dim*dim;
		GiScene *snapshot=&g->current;
		uint16_t *indices=(uint16_t *)((GiLightReference *)snapshot->lightReferences.contents+snapshot->lightCount);
		size_t needed=snapshot->lightCount*sizeof(GiLightReference)+slots*sizeof(*indices)+sizeof(GiPointGroup);
		check(snapshot->localPoints && snapshot->lightReferences.length>=needed,"group saved beside ordinary point indices");
		const GiPointGroup *group=(const GiPointGroup *)(indices+slots);
		check((group->upperCount>>24)==9,"all nine physical emitters joined the rectangle");
		uint16_t *saved=malloc(slots*sizeof(*saved));memcpy(saved,indices,slots*sizeof(*saved));
		simd_double3 integrated=0;uint32_t pixelsChecked=0,eligible=0;
		for (uint32_t y=h/4;y<3*h/4;y++) for (uint32_t x=w/4;x<3*w/4;x++) {
			int rx=(x+.5f)*p.screen.x/w,ry=(y+.5f)*p.screen.y/h;
			simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_double3 origin=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);
			origin.z+=.003;
			simd_uint3 region=__builtin_convertvector(origin,simd_uint3)/2;
			if (indices[6*giIndex(region.x,region.y,region.z,dim)+5]&GI_POINT_GROUP_TAG) eligible++;
			simd_double3 E=0;
			for (uint32_t i=0;i<15;i++) {
				simd_double3 delta=__builtin_convertvector(at[i],simd_double3)+.5-origin;
				double entry=origin.x+(9-origin.z)*delta.x/delta.z,exit=origin.x+(10-origin.z)*delta.x/delta.z;
				if (shutter && fmin(entry,exit)<10) continue;
				double d2=simd_length_squared(delta);
				E+=.8*__builtin_convertvector(power[i],simd_double3)*(delta.z/(d2*sqrt(d2)));
			}
			reference[x+y*w]=E;integrated+=E;pixelsChecked++;
		}
		check(eligible>0,"primary receivers actually sample the finite point group");
		double rms[2]={0};
		for (uint32_t mode=0;mode<2;mode++) {
			for (uint32_t i=0;i<slots;i++) indices[i]=(!mode && (saved[i]&GI_POINT_GROUP_TAG))?0:saved[i];
			simd_double3 sum=0;
			for (uint32_t frame=0;frame<frames;frame++) {
				p.control=(simd_uint4){1,2,71531+frame,frame==0};
				check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"real grouped-point visibility resolve");
				float *raw=pixels(enc,s->raw);
				for (uint32_t y=h/4;y<3*h/4;y++) for (uint32_t x=w/4;x<3*w/4;x++) {
					uint32_t k=x+y*w;simd_double3 rgb=simd_make_double3(raw[4*k],raw[4*k+1],raw[4*k+2]);
					sum+=rgb;rms[mode]+=simd_length_squared(rgb-reference[k]);
				}
				free(raw);
			}
			simd_double3 ratio=sum/(frames*integrated);
			rms[mode]=sqrt(rms[mode]/(frames*pixelsChecked*3));
			printf("POINT-GROUP shutter=%u mode=%u eligible=%u/%u ratio=%.6f,%.6f,%.6f RMS=%.7f\n",shutter,mode,eligible,pixelsChecked,ratio.x,ratio.y,ratio.z,rms[mode]);
			check(simd_reduce_max(simd_abs(ratio-1))<.055,"single and grouped proposals agree with all visible RGB source integrals");
		}
		if (!shutter) check(rms[1]<rms[0]*.93,"group reduces raw variance in the unobstructed emitter rectangle");
		free(saved);
	}
	free(reference);
}
