// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A white area light in a black wall at x=13 reflects first from a red rectangle
// at z=17, then to a white camera receiver at z=7. R-G removes direct emission.
// Quadrature integrates both finite surfaces independently of the path sampler.
static void areaVertexTest(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                           GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	enum { segments=60, emitterSteps=22 };
	int frames=getenv("GI_VERTEX_FRAMES")?atoi(getenv("GI_VERTEX_FRAMES")):160;
	uint32_t seed=getenv("GI_VERTEX_SEED")?(uint32_t)strtoul(getenv("GI_VERTEX_SEED"),NULL,10):3277u;
	int n=gp->info[0], w=s->w, h=s->h;
	p.sun=p.sky=(simd_float4){0};p.settings=(simd_float4){1,1,1,3};
	for(int variant=0;variant<7;variant++) {
		if (getenv("GI_VERTEX_VARIANT") && atoi(getenv("GI_VERTEX_VARIANT"))!=variant) continue;
		bool mixed=variant==1, glass=variant==2, closed=variant==3, textured=variant>=5, flipped=variant==6;
		int ly=variant==4?14:9,lz=variant==4?13:16;
		memset(cells,0,n*n*n*sizeof(*cells));
		for(int a=0;a<n;a++)for(int b=0;b<n;b++) {
			cells[giIndex(a,b,6,n)].albedo[3]=1;
			GiCell *wall=cells+giIndex(a,b,17,n);wall->albedo[3]=1;
			if(a>=9 && a<12 && b>=8 && b<11)wall->albedo[0]=.8;
			cells[giIndex(13,a,b,n)].albedo[3]=1;
			GiCell *shutter=cells+giIndex(a,b,12,n);
			if(closed)shutter->albedo[3]=1;
			if(glass && a<13) {
				shutter->sky[2]=1;
				shutter->albedo[0]=shutter->albedo[1]=shutter->albedo[2]=1.3;
			}
		}
		GiCell *source=cells+giIndex(13,ly,lz,n);
		source->emission[0]=source->emission[1]=source->emission[2]=3.2;
		if (textured) {
			// One 2x2 luminous patch on a rotated 8x8 face. The last case
			// mirrors V. The reference below integrates its world-space rectangle.
			uint32_t words[146]={0};
			float cumulative=0;
			for (int i=0;i<64;i++) {
				int u=i%8,v=i/8;
				bool lit=u>=1 && u<3 && v>=2 && v<4;
				words[i]=0xffffffffu;
				if (lit) words[64+i/4]|=255u<<(8*(i%4));
				cumulative+=(lit?63.f/256.f:0)+1.f/4096.f;
				memcpy(words+80+i,&cumulative,sizeof(float));
			}
			words[144]=81;
			GiDetail material={.u={0,0,-1,1}, .v={0,flipped ? -1.f : 1.f,0,flipped ? 1.f : 0.f},
			                   .mean={1,1,1,145}, .texture={0,8,8,65}};
			check(mc_gi_details(g,&material,1,words,146),"rotated sparse source atlas");
			source->faces[0][0]=source->faces[0][1]=source->faces[0][2]=1;
			source->faces[0][3]=2;
			source->emission[3]=2;
			source->sky[3]=12.8;
			source->emission[0]=source->emission[1]=source->emission[2]=12.8/96;
		}
		if(mixed) {
			GiCell *point=cells+giIndex(10,9,16,n);
			point->emission[0]=point->emission[1]=point->emission[2]=.6;
		}
		publish(g,cells,gp);
		check(g->current.areaLightCount==1 && g->current.lightCount==1+mixed,"finite emitting surface count");
		simd_double4 *donors=calloc(segments*segments,sizeof(*donors));
		for(int y=0;y<segments;y++)for(int x=0;x<segments;x++) {
			simd_double3 d={9+3.*(x+.5)/segments,8+3.*(y+.5)/segments,17};
			double incoming=0;
			for(int a=0;a<emitterSteps;a++)for(int b=0;b<emitterSteps;b++) {
				double y=(a+.5)/emitterSteps,z=(b+.5)/emitterSteps;
				if (textured) { y=(flipped?.5:.25)+.25*y; z=.625+.25*z; }
				simd_double3 target={13,ly+y,lz+z};
				simd_double3 delta=target-d;
				double d2=simd_length_squared(delta);
				incoming+=delta.x*(-delta.z)/(d2*d2);
			}
			incoming*=(textured ? 12.8/16 : 3.2)*1.5/(emitterSteps*emitterSteps);
			if(mixed) {
				simd_double3 delta=(simd_double3){10.5,9.5,16.5}-d;
				double d2=simd_length_squared(delta);
				incoming+=.6*(-delta.z)/(sqrt(d2)*fmax(d2,.25));
			}
			donors[x+y*segments]=simd_make_double4(d,incoming*.8);
		}
		double *truth=calloc(w*h,sizeof(*truth)),expected=0; int covered=0;
		for(int y=h/3;y<2*h/3;y++)for(int x=w/4;x<3*w/4;x++) {
			int rx=(x+.5)*p.screen.x/w,ry=(y+.5)*p.screen.y/h;
			simd_float4 at=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_double3 r=__builtin_convertvector(at.xyz/at.w-p.grid.xyz,simd_double3);r.z+=.003;
			double sum=0;
			if(!closed)for(int i=0;i<segments*segments;i++) {
				simd_double3 d=donors[i].xyz-r;double d2=simd_length_squared(d);
				double t=glass?exp2(-1.3*sqrt(d2)/d.z):1;
				sum+=donors[i].w*d.z*d.z*t/(M_PI*d2*d2);
			}
			truth[x+y*w]=sum*.8*9./(segments*segments);expected+=truth[x+y*w];covered++;
		}
		expected/=covered;
		double conventionalError=0;
		for(int mode=0;mode<3;mode++) {
			int candidates=mode==0?0:mode==1?1:4;
			double measured=0,error=0,early=0,frameError=0,squaredFrames=0;
			for(int f=0;f<frames;f++) {
				p.control=(simd_uint4){1u|(candidates<<16u),1,seed+f,f==0};
				check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>=2,"area light subpath reconstruction");
				float *raw=pixels(e,s->raw),*den=f<12?pixels(e,s->output):NULL;
				double sum=0;
				for(int y=h/3;y<2*h/3;y++)for(int x=w/4;x<3*w/4;x++) {
					int i=x+y*w;double value=raw[4*i]-raw[4*i+1],diff=value-truth[i];
					measured+=value;sum+=value;error+=diff*diff;
					if(den){diff=den[4*i]-den[4*i+1]-truth[i];early+=diff*diff;}
				}
				squaredFrames+=pow(sum/covered,2); frameError+=pow(sum/covered-expected,2);free(raw);free(den);
			}
			double mean=measured/(frames*covered);
			double standardError=sqrt(fmax(0,squaredFrames/frames-mean*mean)/(frames-1));
			if (mode==0) conventionalError=error;
			if (closed) check(error==0,"a closed shutter blocks every finite-source strategy");
			else if (candidates) {
				check(fabs(mean-expected)<expected*.05+4*standardError,"finite-source transport matches independent quadrature");
				if (!glass && variant<=1) check(error<conventionalError*.15,"source sampling reduces noise near emitters");
			}
			printf("AREA-VERTEX fixture=%d candidates=%d measured=%.8f integral=%.8f raw_mse=%.8g frame_mse=%.8g mean_se=%.8g early_mse=%.8g\n",
			       variant,candidates,measured/(frames*covered),expected,error/(frames*covered),frameError/frames,standardError,early/(12*covered));fflush(stdout);
		}
		free(donors);free(truth);
	}
}
