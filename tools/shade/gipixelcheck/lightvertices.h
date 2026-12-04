// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A neutral point source lights a small red rectangle on the facing wall. The
// direct component is gray, so R-G isolates only the light-diffuse-diffuse path.
static void pointBounceTest(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                            GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	enum { subdivisions=96, frames=120 };
	int n=gp->info[0], w=s->w, h=s->h;
	p.sun=p.sky=(simd_float4){0};
	p.settings=(simd_float4){1,1,1,3};
	for(int variant=getenv("GI_MODEL_VERTICES_ONLY")?5:0;variant<7;variant++) {
		memset(cells,0,n*n*n*sizeof(*cells));
		bool closed=variant==3,glass=variant==2, bright=variant==4;
		bool model=variant>=5;
		int gap=variant==1?4:1;
		double power=bright?7:2.4;
		// The full backstop makes the small red patch visible only from the front.
		for(int y=0;y<n;y++)for(int x=0;x<n;x++) {
			cells[giIndex(x,y,6,n)].albedo[3]=1;
			GiCell *wall=cells+giIndex(x,y,17,n);
			cells[giIndex(x,y,model?18:17,n)].albedo[3]=1;
			if(x>=9 && x<12 && y>=8 && y<11) {
				if(model) {
					wall->albedo[3]=2;wall->sky[2]=-1;wall->sky[3]=1;
				} else wall->albedo[0]=.8;
			}
			if(closed) cells[giIndex(x,y,12,n)].albedo[3]=1;
			if(glass) {
				GiCell *medium=cells+giIndex(x,y,13,n);
				medium->sky[2]=1; medium->albedo[0]=1.5;
			}
		}
		int lampZ=17-gap;
		GiCell *lamp=cells+giIndex(10,9,lampZ,n);
		lamp->emission[0]=lamp->emission[1]=lamp->emission[2]=power;
		if (model) {
			// A quarter-block inset and a cutout texel distinguish this surface from the cube face.
			// Reverse its winding on the second trial to exercise the back of a two-sided model.
			publishCutoutDonor(g,cells,gp,8192,variant==6);
		} else publish(g,cells,gp);
		check(g->current.lightCount==1,"one point emitter");
		double *truth=calloc(w*h,sizeof(*truth)),*direct=calloc(w*h,sizeof(*direct));
		double expected=0; int pixelsIn=0;
		for(int y=h/3;y<2*h/3;y++)for(int x=w/4;x<3*w/4;x++) {
			int rx=(x+.5)*p.screen.x/w,ry=(y+.5)*p.screen.y/h;
			simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_double3 receiver=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);
			receiver.z+=.003;
			simd_double3 light={10.5,9.5,lampZ+.5};
			simd_double3 dl=light-receiver; double d2=simd_length_squared(dl);
			direct[x+y*w]=closed?0:.8*power*dl.z/pow(d2,1.5)*(glass?exp2(-1.5*sqrt(d2)/dl.z):1.);
			double sum=0;
			if(!closed)for(int v=0;v<subdivisions;v++)for(int u=0;u<subdivisions;u++) {
				simd_double3 donor={9+3.*(u+.5)/subdivisions,8+3.*(v+.5)/subdivisions,model?17.25:17.};
				simd_double3 a=donor-receiver,b=light-donor;
				double a2=simd_length_squared(a), b2=simd_length_squared(b);
				// Both normals face along the receiver-to-donor axis.
				double factor=a.z*a.z/(M_PI*a2*a2);
				if(glass) factor*=exp2(-1.5*sqrt(a2)/a.z);
				double reflectance=model?donorRed(donor):.8;
				sum+=reflectance*factor*(-b.z/sqrt(b2))/fmax(b2,.25);
			}
			truth[x+y*w]=sum*9./(subdivisions*subdivisions)*.8*power;
			expected+=truth[x+y*w];pixelsIn++;
		}
		expected/=pixelsIn;
		double conventionalError=0;
		for(int mode=0;mode<3;mode++) {
			uint candidates=mode==0?0:mode==1?1:4;
			double measured=0,mse=0,spatial=0,early=0;
			for(int f=0;f<frames;f++) {
				p.control=(simd_uint4){1u|(candidates<<16u),1,409u+f,f==0};
				check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>=2,"light-launched paths render");
				float *raw=pixels(e,s->raw), *den=f<12?pixels(e,s->output):NULL;
				double frameSum=0;
				for(int y=h/3;y<2*h/3;y++)for(int x=w/4;x<3*w/4;x++) {
					int i=x+y*w;
					// In filtered glass the direct red channel also attenuates.
					double value=glass?raw[4*i]-direct[i]:raw[4*i]-raw[4*i+1];
					double err=value-truth[i];
					measured+=value;mse+=err*err;frameSum+=value;
					if(den) {double de=(glass?den[4*i]-direct[i]:den[4*i]-den[4*i+1])-truth[i];early+=de*de;}
				}
				spatial+=pow(frameSum/pixelsIn-expected,2);
				free(raw);free(den);
			}
			double all=frames*pixelsIn;
			if (mode==0) conventionalError=mse;
			if (closed) check(mse==0,"a closed shutter blocks every point-source strategy");
			else if (candidates) {
				double mean=measured/all;
				double variance=fmax(0,spatial/frames-pow(mean-expected,2));
				check(fabs(mean-expected)<.05*expected+4*sqrt(variance/(frames-1)),"point-source transport matches independent quadrature");
				if (gap==1 && !glass) check(mse<conventionalError*.10,"source sampling reduces noise near the point source");
			}
			printf("LIGHT-VERTEX fixture=%d candidates=%u measured=%.8f integral=%.8f raw_mse=%.8g frame_mse=%.8g early_mse=%.8g\n",
			       variant,candidates,measured/all,expected,mse/all,spatial/frames,early/(12*pixelsIn));fflush(stdout);
		}
		free(truth); free(direct);
	}
}
