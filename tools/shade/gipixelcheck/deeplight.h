// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A neutral near receiver and red patch share the same geometric plane. The
// visible receiver can get red light only via the white wall across from it.
// Numerically integrate lamp -> red -> white -> receiver, independently of MIS.
static void checkSecondaryLightConnection(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                                          GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	enum { outer=36, inner=42 };
	int n=gp->info[0],w=s->w,h=s->h;
	p.settings=(simd_float4){1,1,1,3};p.sun=p.sky=(simd_float4){0};
	simd_double3 point={14.5,9.5,7.5};
	simd_double4 *white=calloc(outer*outer,sizeof(*white));
	for(int y=0;y<outer;y++)for(int x=0;x<outer;x++) {
		simd_double3 a={7+9.*(x+.5)/outer,6+8.*(y+.5)/outer,15};
		double sum=0;
		for(int iy=0;iy<inner;iy++)for(int ix=0;ix<inner;ix++) {
			simd_double3 b={13+3.*(ix+.5)/inner,8+3.*(iy+.5)/inner,7};
			simd_double3 toLamp=point-b,between=a-b;
			double d2=simd_length_squared(toLamp),d1=simd_length_squared(between);
			double red=.8*2.4*toLamp.z/(sqrt(d2)*fmax(d2,.25));
			sum+=red*between.z*between.z/(M_PI*d1*d1);
		}
		white[x+y*outer]=simd_make_double4(a,.75*9.*sum/(inner*inner));
	}
	double *truth=calloc(w*h,sizeof(*truth));
	int covered=0;double expected=0;
	for(int y=h/3;y<2*h/3;y++)for(int x=w/4;x<3*w/4;x++) {
		int rx=(x+.5)*p.screen.x/w,ry=(y+.5)*p.screen.y/h;
		simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
		simd_double3 r=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);r.z+=.003;
		double sum=0;
		for(int i=0;i<outer*outer;i++) {
			simd_double3 d=white[i].xyz-r;double d2=simd_length_squared(d);
			sum+=white[i].w*d.z*d.z/(M_PI*d2*d2);
		}
		truth[x+y*w]=.8*72.*sum/(outer*outer);
		expected+=truth[x+y*w];covered++;
	}
	expected/=covered;free(white);
	for(int variant=0;variant<4;variant++) {
		bool blue=variant==1,blocked=variant==2,removed=variant==3;
		memset(cells,0,(size_t)n*n*n*sizeof(*cells));
		for(int y=0;y<n;y++)for(int x=0;x<n;x++) {
			GiCell *near=cells+giIndex(x,y,6,n),*far=cells+giIndex(x,y,15,n);
			near->albedo[3]=far->albedo[3]=1;
			if(x>=13&&x<16&&y>=8&&y<11)near->albedo[blue?2:0]=.8;
			if(!blocked&&x>=7&&x<16&&y>=6&&y<14)far->albedo[0]=far->albedo[1]=far->albedo[2]=.75;
		}
		if(!removed) {
			GiCell *lamp=cells+giIndex(14,9,7,n);
			lamp->emission[0]=lamp->emission[1]=lamp->emission[2]=2.4;
		}
		publish(g,cells,gp);
		int candidates[]={0,1,1,4,1},modes[]={0,0,1,1,1};
		int phases=blocked||removed?1:5;
		double primaryOnlyMse=0;
		for(int k=0;k<phases;k++) {
			int mode=phases==1?1:modes[k],count=phases==1?1:candidates[k],bounces=k==4?1:2;
			int frames=phases==1||bounces==1?20:320;
			double reference=phases==1||bounces==1?0:expected;
			double sum=0,mse=0,sumFrame2=0,denError=0;
			for(int f=0;f<frames;f++) {
				p.control=(simd_uint4){1u|(uint)count<<16|(uint)mode<<21,(uint)bounces,(uint)(f+17291),f==0};
				check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>=2,"secondary emitter vertex trace");
				float *raw=pixels(e,s->raw),*den=f<16?pixels(e,s->output):NULL;
				double atFrame=0;
				for(int y=h/3;y<2*h/3;y++)for(int x=w/4;x<3*w/4;x++) {
					int pixel=x+y*w;double gold=reference?truth[pixel]:0;
					double value=raw[4*pixel+(blue?2:0)]-raw[4*pixel+1];
					sum+=value;atFrame+=value;mse+=pow(value-gold,2);
					if(den)denError+=pow(den[4*pixel+(blue?2:0)]-den[4*pixel+1]-gold,2);
				}
				sumFrame2+=pow(atFrame/covered,2);free(raw);free(den);
			}
			double mean=sum/(frames*covered),se=sqrt(fmax(0,sumFrame2/frames-mean*mean)/(frames-1));
			printf("DEEP-EMITTER scene=%d count=%d mode=%d bounces=%d mean=%.9g integral=%.9g se=%.8g raw_mse=%.8g first16_mse=%.8g\n",
			       variant,count,mode,bounces,mean,reference,se,mse/(frames*covered),denError/(16*covered));fflush(stdout);
			if(reference && k==1)primaryOnlyMse=mse;
			if(reference && k==2)check(mse < .12*primaryOnlyMse,"secondary emitter connection reduces folded transport variance");
			if(!reference)check(mse==0,"shutter, removed light and one-bounce limit reject the folded path");
			else check(fabs(mean-reference)<reference*.06+4*se,"three-surface transport follows independent quadrature");
		}
	}
	free(truth);
}
