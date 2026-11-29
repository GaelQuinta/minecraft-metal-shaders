// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Successive diffuse form factors on two parallel walls, integrated over the
// actual sunlit strip left by the finite thickness of the window.
static double parallelWallKernel(simd_double3 a, simd_double3 b) {
	simd_double3 v = a-b;
	double d2 = simd_length_squared(v);
	return v.z*v.z / (M_PI*d2*d2);
}
static void checkSecondarySolar(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                                GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	enum { steps=40 };
	Window aperture = {.axis=1,.outward=1,.corner={12,13,10},.width=2,.height=2};
	int n=gp->info[0], w=s->w,h=s->h;
	p.settings=(simd_float4){1,1,1,0};
	p.sun=(simd_float4){2,2,2,6};
	p.sky=(simd_float4){0};
	p.lightDir=(simd_float4){0,.8660254,.5,0};
	double slope=p.lightDir.y/p.lightDir.z;
	double low=fmax(6.,14.-(12.-7.)*slope),high=fmin(13.,13.-(10.-7.)*slope);
	simd_double4 reflected[steps*steps];
	for(int b=0;b<steps;b++)for(int a=0;a<steps;a++) {
		simd_double3 middle={6+9.*(a+.5)/steps,6+7.*(b+.5)/steps,17};
		double sum=0;
		for(int iy=0;iy<steps;iy++)for(int ix=0;ix<steps;ix++) {
			simd_double3 sunlit={12+2.*(ix+.5)/steps,low+(high-low)*(iy+.5)/steps,7};
			sum+=parallelWallKernel(middle,sunlit);
		}
		reflected[a+b*steps]=simd_make_double4(middle,sum*.75*.8*2*p.lightDir.z*2*(high-low)/(steps*steps));
	}
	double *truth=calloc(w*h,sizeof(*truth)), expected=0;
	int covered=0;
	for(int y=h/3;y<2*h/3;y++)for(int x=w/4;x<3*w/4;x++) {
		int px=(x+.5)*p.screen.x/w, py=(y+.5)*p.screen.y/h;
		simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(px+.5f)/p.screen.x*2-1,(py+.5f)/p.screen.y*2-1,z,1});
		simd_double3 receiver=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);
		receiver.z+=.003;
		double sum=0;
		for(int i=0;i<steps*steps;i++)sum+=reflected[i].w*parallelWallKernel(receiver,reflected[i].xyz);
		truth[x+y*w]=.8*63.*sum/(steps*steps);
		expected+=truth[x+y*w];covered++;
	}
	expected/=covered;
	for(int sceneCase=0;sceneCase<4;sceneCase++) {
		bool blue=sceneCase==1, closed=sceneCase==2, black=sceneCase==3;
		windowWorld(cells,n,0,!closed,aperture);
		for(int y=6;y<13;y++)for(int x=6;x<15;x++) {
			GiCell *near=cells+giIndex(x,y,6,n),*far=cells+giIndex(x,y,17,n);
			if(!black)far->albedo[0]=far->albedo[1]=far->albedo[2]=.75;
			if(x>=12 && x<14 && y<8)near->albedo[blue?2:0]=.8;
		}
		publish(g,cells,gp);
		check(closed || g->current.portalCount>0, "deep sunlight has a framed opening");
		double ordinaryMse=0;
		for(int phase=0;phase<3;phase++) {
			if((black||closed) && phase!=1)continue;
			int bounces=phase==2?1:2, frames=black||closed||bounces==1?16:192;
			double target=black||closed||bounces==1?0:expected;
			double sum=0,mse=0,early=0,sum2=0;
			for(int frame=0;frame<frames;frame++) {
				p.control=(simd_uint4){1u|(phase?1u<<21:0u),(uint)bounces,(uint)frame+851u,frame==0};
				check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)>=2,"secondary solar connection");
				float *raw=pixels(enc,s->raw),*filtered=frame<16?pixels(enc,s->output):NULL;
				double each=0;
				for(int y=h/3;y<2*h/3;y++)for(int x=w/4;x<3*w/4;x++) {
					int i=x+y*w, c=blue?2:0;
					double value=raw[4*i+c]-raw[4*i+1], ref=target?truth[i]:0;
					sum+=value;each+=value;mse+=pow(value-ref,2);
					if(filtered)early+=pow(filtered[4*i+c]-filtered[4*i+1]-ref,2);
				}
				sum2+=pow(each/covered,2); free(raw);free(filtered);
			}
			double mean=sum/(frames*covered), err=sqrt(fmax(0,sum2/frames-mean*mean)/(frames-1));
			printf("DEEP-SUN scene=%d phase=%d mean=%.9g integral=%.9g se=%.8g mse=%.8g first16=%.8g\n",sceneCase,phase,mean,target,err,mse/(frames*covered),early/(16*covered));fflush(stdout);
			if (target && phase==0) ordinaryMse=mse;
			if (target && phase==1) check(mse < .15*ordinaryMse, "secondary connection reduces sun-patch variance");
			check(target?fabs(mean-target)<.025*target+5*err:mse==0, "two-bounce sun agrees with geometric integral and controls");
		}
	}
	free(truth);
}
