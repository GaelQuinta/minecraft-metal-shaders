// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A near wall can see a distant offscreen panel beyond z=32. A black curtain
// in either acceleration structure must block the transport. A separate near
// emitter can reach the receiver after reflection from the outer panel.
static uint32_t connectionColor(float r,float g,float b) {
	return (uint32_t)lroundf(255*sqrtf(r)) | ((uint32_t)lroundf(255*sqrtf(g))<<8) | ((uint32_t)lroundf(255*sqrtf(b))<<16);
}
static float connectionChannel(uint32_t color) {
	float red=(color&255)/255.f;
	return red*red;
}
static void connectionWorld(GiFarState *outer, bool distantCurtain, bool reflect, int panelZ, bool sunScreen) {
	enum { side=64 };
	GiFarCell *cells=calloc(side*side,sizeof(*cells));
	for (int gz=0;gz<side;gz++) for (int gx=0;gx<side;gx++) {
		GiFarCell *cell=cells+gx+gz*side;
		cell->flags=0xff0f;
		for (int sub=0;sub<4;sub++) {
			int x=2*gx+(sub&1)-32, z=2*gz+(sub>>1)-32;
			bool panel=z==panelZ && x>=-4 && x<28;
			bool curtain=distantCurtain && z==33 && x>=-18 && x<46;
			// The roof/wall inside the exact cube is intentionally spurious.
			bool approximate=z==20 && x>=0 && x<32;
			bool sunBlocker=sunScreen && x==34;
			int h=panel?32:sunBlocker?150:curtain?45:approximate?29:0;
			cell->bounds[sub]=h;
			cell->wallColor[sub]=panel && reflect ? connectionColor(.72,.5,.2) : 0;
			cell->emission[sub]=panel && !reflect ? connectionColor(.24,.025,.005) : 0;
		}
	}
	check(mc_fargi_submit(outer,-32,-32,side,cells),"publish distant donor");
	free(cells);
	int ready=0;
	for(int i=0;i<10000 && !ready;i++) { ready=mc_fargi_poll(outer)&4; if (!ready) usleep(1000); }
	check(ready && mc_fargi_scene(outer),"distant donor ready");
}
// Geometric view factor between facing parallel diffuse surfaces, per unit area.
static double parallelForm(simd_double3 a,simd_double3 b) {
	simd_double3 q=b-a;
	double d2=simd_length_squared(q);
	return q.z*q.z/(M_PI*d2*d2);
}
// The glass occupies z=[21,22) inside the exact 32-block cube.
static double connectionGlass(simd_double3 from, simd_double3 to) {
	simd_double3 dir=to-from;
	double lo=0,hi=1;
	for(int i=0;i<3;i++) {
		double a=i==2?21:0,b=i==2?22:32;
		if(fabs(dir[i])<1e-12) { if(from[i]<a || from[i]>=b)return 1; continue; }
		double entry=(a-from[i])/dir[i],exit=(b-from[i])/dir[i];
		lo=fmax(lo,fmin(entry,exit));hi=fmin(hi,fmax(entry,exit));
	}
	return exp2(-.75*fmax(hi-lo,0.)*simd_length(dir));
}
static double connectionIntegral(GiPixel *s,GiPixelParams p,float z,bool reflected,int panelZ,bool glass,bool solar) {
	enum { steps=48 };
	double incoming[steps*steps];
	for(int v=0;v<steps;v++) for(int u=0;u<steps;u++) {
		simd_double3 donor={-4+(u+.5)*32/steps,(v+.5)*32/steps,panelZ};
		double energy=connectionChannel(connectionColor(.24,0,0))*4*M_PI*1.5;
		if (reflected) {
			double sum=0;
			for(int j=0;j<steps;j++) for(int i=0;i<steps;i++) {
				simd_double3 source={(i+.5)*32/steps,(j+.5)*32/steps,7};
				sum+=parallelForm(donor,source)*(glass?connectionGlass(donor,source):1);
			}
			energy=sum*1024/(steps*steps)*M_PI*1.5*connectionChannel(connectionColor(.72,0,0));
		}
		if (solar) energy=p.sun.x*(-p.lightDir.z)*connectionChannel(connectionColor(.72,0,0));
		incoming[u+v*steps]=energy;
	}
	double total=0; int count=0;
	for(int y=s->h/3;y<2*s->h/3;y+=4) for(int x=s->w/4;x<3*s->w/4;x+=4) {
		int rx=(x+.5)*p.screen.x/s->w,ry=(y+.5)*p.screen.y/s->h;
		simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
		simd_float3 local=q.xyz/q.w-p.grid.xyz;
		simd_double3 receiver={local.x,local.y,local.z+.003};
		double sum=0;
		for(int v=0;v<steps;v++) for(int u=0;u<steps;u++) {
			simd_double3 donor={-4+(u+.5)*32/steps,(v+.5)*32/steps,panelZ};
			sum+=parallelForm(receiver,donor)*incoming[u+v*steps]*(glass?connectionGlass(receiver,donor):1);
		}
		total+=sum*.8*1024/(steps*steps);count++;
	}
	return total/count;
}
static void connectionTest(GiPixel *s,GiState *g,Enc *enc,id<MTLTexture> scene,id<MTLTexture> depth,
                           GiPixelParams p,GiCell *cells,GiParams *gp,float z) {
	GiFarState *far=mc_fargi_new(enc->ctx);
	check(far!=NULL,"exterior world");
	int n=gp->info[0];
	p.sky=p.sun=(simd_float4){0};
	p.settings=(simd_float4){1,1,0,2};p.control=(simd_uint4){8,1,0,1};
	for (int variant=0;variant<10;variant++) {
		bool solar=variant==8 || variant==9;
		bool glass=variant==7;
		bool reflected=variant==4 || variant==5 || glass;
		p.sun.x=solar?3:0;
		p.lightDir.xyz=simd_normalize((simd_float3){.65,.74,-.16});
		bool nearCurtain=variant==2 || variant==5;
		int panelZ=variant==6?32:38;
		memset(cells,0,(size_t)n*n*n*sizeof(*cells));
		for(int y=0;y<n;y++) for(int x=0;x<n;x++) {
			GiCell *wall=cells+giIndex(x,y,6,n);wall->albedo[3]=1;
			wall->emission[0]=reflected?1:0;
			if(nearCurtain) cells[giIndex(x,y,21,n)].albedo[3]=1;
			if(glass) {
				GiCell *filter=cells+giIndex(x,y,21,n);
				filter->albedo[0]=.75;filter->albedo[3]=2; filter->sky[2]=1;filter->sky[3]=1;
			}
		}
		if (solar) for (int i=0;i<n*n*n;i++) cells[i].sky[0]=1;
		publish(g,cells,gp);
		connectionWorld(far,variant==3,reflected || solar,panelZ,variant==9);
		check(mc_gipixel_set_far(s,variant?far:NULL)==(variant!=0),"live distant switch");
		double mean=0;
		int frames=reflected?96:32;
		for(int f=0;f<frames;f++) {
			p.control.z=161+f;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"connected pixel resolve");
			mean+=readMean(enc,s->raw,0,0)/frames;
		}
		bool lit=variant==1 || variant==4 || variant==6 || variant==7 || variant==8;
		double expected=lit?connectionIntegral(s,p,z,reflected,panelZ,glass,solar):0;
		printf("CONNECTED variant=%d red=%.7f integral=%.7f\n",variant,mean,expected);
		check(lit?fabs(mean/expected-1)<.035:mean<.00001,"near and distant path agrees with geometric reference");
	}
	mc_gipixel_set_far(s,NULL);
	mc_fargi_free(far);
}
