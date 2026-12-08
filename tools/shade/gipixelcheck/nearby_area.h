// Copyright 2026 mcopt-shade contributors. Apache-2.0.
static void checkAreaNominations(void) {
	GiLight lamps[2] = {0};
	lamps[0].position = (simd_float4){5.5,5.5,5.5,1};
	lamps[1].position = (simd_float4){6.5,5.5,5.5,1};
	lamps[0].power = lamps[1].power = (simd_float4){1,1,1,0};
	lamps[0].distribution.w = lamps[1].distribution.w = 63;
	uint16_t areas[64];
	uint32_t brick = giNearIndex((simd_uint3){1,1,1},4);
	giNominateNearAreas(areas,lamps,2,4);
	check(areas[brick]==0,"comparable neighbouring area lamps retain the original selection");
	lamps[1].power *= 3;
	giNominateNearAreas(areas,lamps,2,4);
	check(areas[brick]==2,"a dominant nearby area source is nominated");
	lamps[1].distribution.w = 0;
	giNominateNearAreas(areas,lamps,2,4);
	check(areas[brick]==1,"covered finite faces are excluded from nominations");
}

// A finite cube and a blue point share the source distribution. The published
// local target changes when the cube is removed. Independently integrate every
// exposed emitting face, including colored attenuation or a partial shutter.
static void checkNearbyArea(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                           id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	checkAreaNominations();
	const uint32_t side=gp->info[0], width=s->w,height=s->h;
	const simd_float3 density={.2f,1.f,3.f}, low={10,8,8}, high={11,9,9};
	p.sun=p.sky=(simd_float4){0};p.settings=(simd_float4){0,1,0,3};p.control=(simd_uint4){1,2,84094,1};
	for (unsigned state=0;state<5;state++) {
		memset(cells,0,(size_t)side*side*side*sizeof(*cells));
		for (uint32_t y=0;y<side;y++)for(uint32_t x=0;x<side;x++)cells[giIndex(x,y,6,side)].albedo[3]=1;
		simd_float3 cubeCenter=state==3?(simd_float3){11.5,8.5,9.5}:(simd_float3){9.5,8.5,9.5};
		simd_uint3 cube=__builtin_convertvector(cubeCenter,simd_uint3);
		simd_float3 radiance=state==4?(simd_float3){}:(simd_float3){1.2f,.4f,.15f};
		GiCell *far=cells+giIndex(10,8,12,side),*lamp=cells+giIndex(cube.x,cube.y,cube.z,side);
		lamp->albedo[3]=state==4?0:1;
		for(unsigned k=0;k<3;k++)lamp->emission[k]=radiance[k];
		far->emission[2]=2;
		GiCell *shutter=cells+giIndex(10,8,8,side);
		if(state==1) {shutter->sky[2]=2;shutter->sky[3]=1;for(unsigned k=0;k<3;k++)shutter->albedo[k]=density[k];}
		if(state==2)shutter->albedo[3]=1;
		publish(g,cells,gp);
		check((g->current.areaLightCount>0)==(state!=4),"finite lamp publication follows movement and removal");
		simd_double3 expected=0, observed=0;
		uint8_t *mask=calloc((size_t)width*height,sizeof(*mask));
		unsigned eligible=0;
		for(unsigned y=0;y<height;y++)for(unsigned x=0;x<width;x++) {
			unsigned rx=(x+.5f)*p.screen.x/width,ry=(y+.5f)*p.screen.y/height;
			simd_float4 h=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_float3 at=h.xyz/h.w-p.grid.xyz;
			if(at.x<10||at.x>=11||at.y<8||at.y>=9)continue;
			at.z+=.003;
			mask[x+y*width]=1; eligible++;
			simd_float3 delta=(simd_float3){10.5,8.5,12.5}-at;double d=simd_length(delta);
			double chord=mediumChord(at,delta/d,d,low,high);
			if(state!=2||chord<.001)expected.z+=1.6*delta.z/(d*d*d)*(state==1?exp2(-density.z*chord):1.);
			if(state==4)continue;
			enum{S=32};
			for(unsigned axis=0;axis<3;axis++)for(int sign=-1;sign<=1;sign+=2){
				simd_float3 face=cubeCenter;face[axis]+=.5*sign;
				if((at[axis]-face[axis])*sign<=0)continue;
				for(unsigned o=0;o<S;o++)for(unsigned j=0;j<S;j++){
					simd_float3 q=face;q[(axis+1)%3]+=(o+.5f)/S-.5f;q[(axis+2)%3]+=(j+.5f)/S-.5f;
					delta=q-at;double d2=simd_length_squared(delta),dist=sqrt(d2);
					chord=mediumChord(at,delta/dist,dist,low,high);
					if(state==2&&chord>.001)continue;
					double f=.8*1.5*delta.z*fmax(-sign*delta[axis],0)/(d2*d2*S*S);
					for(unsigned k=0;k<3;k++)expected[k]+=radiance[k]*f*(state==1?exp2(-density[k]*chord):1.);
				}
			}
		}
		const unsigned frames=512;
		for(unsigned f=0;f<frames;f++){
			p.control.z++;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"render direct finite-source mixture");
			float *sample=pixels(enc,s->raw);
			for (unsigned i=0;i<width*height;i++) if(mask[i]) {
				for (unsigned k=0;k<3;k++) observed[k]+=sample[4*i+k]/frames;
			}
			free(sample);
		}
		free(mask);
		double err=simd_reduce_max(simd_abs(observed-expected)/simd_max(expected,(simd_double3){.001,.001,.001}));
		printf("NEAR_AREA_EDIT state=%u count=%d max_rgb_error=%.6f observed=%.4f/%.4f/%.4f expected=%.4f/%.4f/%.4f\n",
		    state,eligible,err,observed.x,observed.y,observed.z,expected.x,expected.y,expected.z);
		check(eligible>0&&err<.035,"local source probabilities preserve transmitted, occluded and edited RGB energy");
	}
}
