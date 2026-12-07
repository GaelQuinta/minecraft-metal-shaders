// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Independent area quadrature over the illuminated wall. The sun direction must pass
// through both faces of the thick roof opening before this surface can reflect any light.
static void solarPatchTest(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                           GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	enum { segments=96 };
	int n=gp->info[0];
	Window w={.axis=1,.outward=1,.corner={10,13,13},.width=2,.height=2};
	p.sun=(simd_float4){2,1.5,.8,2};
	// GI_SOLAR_LIGHT=r,g,b: another light of the same direction, such as the moon at a phase (Weather.java's moon mode).
	if (getenv("GI_SOLAR_LIGHT")) {
		float l[3]={0};
		check(sscanf(getenv("GI_SOLAR_LIGHT"),"%f,%f,%f",&l[0],&l[1],&l[2])==3 && l[0]>0,"GI_SOLAR_LIGHT=r,g,b");
		p.sun.xyz=(simd_float3){l[0],l[1],l[2]};
		printf("SOLAR light %.6g %.6g %.6g\n",p.sun.x,p.sun.y,p.sun.z);
	}
	p.lightDir=(simd_float4){0,.8660254,-.5,0};
	p.sky=(simd_float4){1e-8,1e-8,1e-8,0};
	p.settings=(simd_float4){1,1,1,0};
	simd_double3 sun=__builtin_convertvector(p.lightDir.xyz,simd_double3);
	for(int variant=getenv("GI_MODEL_SOLAR_ONLY")?4:0;variant<6;variant++) {
		bool closed=variant==2, blocked=variant==3, model=variant>=4;
		w.redDensity=variant==1?2:0;
		windowWorld(cells,n,0,!closed,w);
		for(int y=14;y<n;y++)for(int x=0;x<n;x++) {
			GiCell *c=cells+giIndex(x,y,6,n);memset(c,0,sizeof(*c));c->sky[0]=1;
		}
		for(int x=6;x<=14;x++) {
			for(int zz=7;zz<=11;zz++) { GiCell *c=cells+giIndex(x,11,zz,n);memset(c,0,sizeof(*c));c->albedo[3]=1; }
			for(int y=6;y<=12;y++) {
				GiCell *c=cells+giIndex(x,y,17,n);
				if (model) {
					c->albedo[3]=2; c->sky[2]=-1; c->sky[3]=1;
					cells[giIndex(x,y,18,n)].albedo[3]=1;
				} else { c->albedo[0]=.8;c->albedo[1]=.06;c->albedo[2]=.01; }
			}
		}
		if(blocked) for(int x=6;x<=14;x++)for(int y=6;y<=12;y++) {
			GiCell *c=cells+giIndex(x,y,12,n);memset(c,0,sizeof(*c));c->albedo[3]=1;
		}
		if (model) publishCutoutDonor(g,cells,gp,0,variant==5);
		else publish(g,cells,gp);
		check(closed || g->current.portalCount>0,"sunlit room has a framed opening");
		float *expected=calloc(s->w*s->h,sizeof(float));
		double reference=0;int covered=0,withGuide=0,withSolar=0;
		// Intersect the projections of the outer and inner aperture rectangles
		// on the donor. Integrate this exact interval rather than rasterizing a small
		// footprint into the quadrature grid for the entire wall.
		double dy0=fmax(6.,14.-(13.-17.)*sun.y/sun.z);
		double dy1=fmin(13.,13.-(15.-17.)*sun.y/sun.z);
		for(int y=s->h/3;y<2*s->h/3;y++)for(int x=s->w/4;x<3*s->w/4;x++) {
			int rx=(x+.5)*p.screen.x/s->w,ry=(y+.5)*p.screen.y/s->h;
			simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_double3 start=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);
			start.z+=.003;
			simd_int3 air=__builtin_convertvector(start,simd_int3);
			uint32_t key=g->current.portals?((uint32_t*)g->current.portals.contents)[giIndex(air.x/4,air.y/4,air.z/4,n/4)]:0;
			float sky=cells[giIndex(air.x,air.y,air.z,n)].sky[0];
			withGuide+=key && sky>0 && sky<.999;
			if(g->current.portals && sky<.999)withSolar+=!!((uint32_t*)g->current.portals.contents)[n*n*n/64+giIndex(air.x/4,air.y/4,air.z/4,n/4)];
			double sum=0;
			if(!closed && !blocked)for(int v=0;v<segments;v++)for(int u=0;u<segments;u++) {
				simd_double3 donor={10+(u+.5)*2/segments,dy0+(v+.5)*(dy1-dy0)/segments,17};
				simd_double3 exit=donor+sun*((14-donor.y)/sun.y);
				if(!throughWindow(donor,exit,w) || shelfBlocks(start,donor) || shelfBlocks(donor,exit))continue;
				simd_double3 d=donor-start;double d2=simd_length_squared(d);
				sum+=(model?donorRed(donor):.8)*d.z*d.z/(M_PI*d2*d2);
			}
			double truth=sum*2*(dy1-dy0)/(segments*segments)*.8*p.sun.x*(-sun.z)*exp2(-w.redDensity/sun.y);
			expected[x+y*s->w]=truth;reference+=truth;covered++;
		}
		reference/=covered;
		printf("SOLAR visible_window=%d projected_sun=%d receivers=%d patchY %.6f .. %.6f\n",withGuide,withSolar,covered,dy0,dy1);
		double baseline=0,earlyBaseline=0;
		for(int mode=(closed || blocked)?1:0;mode<5;mode++) {
			p.sun.w=2+mode;
			int frames=closed || blocked?4:model?512:128;
			double mean=0,error=0,early=0,frameError=0;
			// Remembered bounces would also find the patch: the chance-hit baseline is ordinary sampling.
			giTrialsWithheld=mode?0:GI_TRY_BOUNCE_REUSE;
			for(int f=0;f<frames;f++) {
				p.control=(simd_uint4){1,1,77u+f,f==0};
				check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>=2,"sun aperture trace and reconstruction");
				float *raw=pixels(e,s->raw),*smooth=f<16?pixels(e,s->output):NULL;
				double total=0;
				for(int y=s->h/3;y<2*s->h/3;y++)for(int x=s->w/4;x<3*s->w/4;x++) {
					int i=x+y*s->w;double r=raw[4*i];
					total+=r;mean+=r;error+=(r-expected[i])*(r-expected[i]);
					if(smooth)early+=pow(smooth[4*i]-expected[i],2);
				}
				frameError+=pow(total/covered-reference,2);
				free(raw);free(smooth);
			}
			giTrialsWithheld=0;
			mean/=frames*covered;error/=frames*covered;early/=MIN(frames,16)*covered;
			printf("SOLAR variant=%d sampling=%d mean=%.7f truth=%.7f raw_mse=%.9f early_mse=%.9f frame_mse=%.10g\n",variant,mode,mean,reference,error,early,frameError/frames);
			if(closed || blocked)check(mean<1e-6,"occlusion at either leg rejects all solar bounce");
			else {
				// The table is shared across receivers. The independent draws for this
				// mean are whole frames, so estimate its uncertainty from frame means.
				double limit = reference*(mode?.012:.095);
				if (model) {
					double variance = fmax(0,frameError/frames-pow(mean-reference,2));
					limit = .0075*reference+4*sqrt(variance/(frames-1));
				}
				check(fabs(mean-reference)<limit,"sunlit donor agrees with independent projected patch");
				if(!mode){baseline=error;earlyBaseline=early;}
				else {
					// The filtered frames' early error is judged only at the sun's level: under the moon's (GI_SOLAR_LIGHT) the
					// patch is about 1e-4 and the compute filter, whose luminance terms are absolute (log2(1 + 16 L)), blurs it
					// alike with and without the guide, so only the raw error has to fall there.
					check(error<baseline*.1 && (getenv("GI_SOLAR_LIGHT") || early<earlyBaseline*.9),"sample the lit patch without waiting for a chance hit");
					if (getenv("GI_SOLAR_LIGHT")) printf("SOLAR filtered early error against no guide: %.3f\n",early/fmax(earlyBaseline,1e-30));
				}
			}
		}
		free(expected);
	}
}
