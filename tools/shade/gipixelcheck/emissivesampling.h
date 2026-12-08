// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Two luminous texels in an otherwise dark surface. Numerically integrate only
// their true area, independent of either sampling algorithm or its MIS weights.
static void sparseEmitterTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                              GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	const int n=gp->info[0], w=s->w, h=s->h;
	const int tiles[2]={1+2*8,6+5*8};
	const float intensity[2]={1,.5};
	memset(cells,0,n*n*n*sizeof(*cells));
	for (int y=0; y<n; y++) for (int x=0; x<n; x++) cells[giIndex(x,y,6,n)].albedo[3]=1;
	GiCell *source = cells+giIndex(10,9,10,n);
	source->albedo[3]=1; source->sky[3]=1; source->emission[3]=2;
	source->faces[4][0]=source->faces[4][2]=.5; source->faces[4][3]=2;
	source->emission[0]=1.f/(64*6);source->emission[2]=.5f/(64*6);
	uint32_t data[146]={};
	data[144]=81; // Per-face metadata points at the CDF after the sixteen packed mask words.
	for (int i=0;i<64;i++) data[i]=0xff000000;
	double cumulative=0;
	for (int i=0; i<64; i++) {
		double mass=0;
		for (int c=0; c<2; c++) if (tiles[c]==i) {
			data[i]=c==0?0xffff0000:0xff0000ff;
			uint8_t byte=c==0?255:128;
			data[64+i/4]|=(uint32_t)byte<<(8*(i%4));
			mass=byte/383.;
		}
		cumulative+=(63./64)*mass+1./4096;
		float prefix=i==63 ? 1 : cumulative;
		memcpy(data+80+i,&prefix,4);
	}
	double errors[3]={};
	p.settings=(simd_float4){0,1,0,2};
	p.control=(simd_uint4){1,2,1234,1};p.sky=p.sun=(simd_float4){0};
	for (int mode=0; mode<3;mode++) {
		bool flip=mode==2;
		// 90-degree rotation; the third case also flips the second coordinate.
		GiDetail detail={.u={0,-1,0,1},.v={flip?-1.f:1.f,0,0,flip?1.f:0.f},
		    .mean={.5,0,.5,mode==0?0:145},.texture={0,8,8,65}};
		check(mc_gi_details(g,&detail,1,data,146),"sparse HDR emitter material");
		publish(g,cells,gp);
		double *truth=calloc((size_t)w*h*2,sizeof(double));
		double sum[2]={},ref[2]={};
		int area=0;
		for (int y=h/3; y<2*h/3; y++) for (int x=w/4; x<3*w/4;x++) {
			int rx=(x+.5f)*p.screen.x/w, ry=(y+.5f)*p.screen.y/h;
			simd_float4 hit=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_float3 receiver=hit.xyz/hit.w-p.grid.xyz;receiver.z+=.003;
			for (int c=0;c<2;c++) {
				double value=0;
				for (int j=0;j<8;j++)for(int i=0;i<8;i++) {
					double u=((tiles[c]%8)+(i+.5)/8)/8;
					double v=((tiles[c]/8)+(j+.5)/8)/8;
					simd_float3 to=(simd_float3){10+(flip?1-v:v),10-u,10}-receiver;
					double d2=simd_length_squared(to), power=c==0 ? intensity[c] : 128./255;
					value+=.8*1.5*power*to.z*to.z/(d2*d2*4096);
				}
				truth[2*(x+y*w)+c]=value;ref[c]+=value;
			}
			area++;
		}
		int frames=32;
		for(int frame=0;frame<frames;frame++) {
			p.control.z=1234+frame;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"sparse emitted sample resolve");
			float *rgb=pixels(enc,s->raw);
			for (int y=h/3;y<2*h/3;y++) for (int x=w/4;x<3*w/4;x++) for(int c=0;c<2;c++){
				double value=rgb[4*(x+y*w)+2*c];
				sum[c]+=value;
				double delta=value-truth[2*(x+y*w)+c];
				errors[mode]+=delta*delta;
			}
			free(rgb);
		}
		free(truth);
		for (int c=0;c<2;c++) {
			double actual=sum[c]/(area*frames),expected=ref[c]/area;
			printf("EMISSIVE_TILE mode=%d channel=%d mean=%.8f integral=%.8f\n",mode,2*c,actual,expected);
			check(fabs(actual/expected-1)<(mode==0?.07:.025),"sparse rotated and flipped face energy");
		}
	}
	printf("EMISSIVE_TILE relative one-path mean squared error %.6f\n",errors[1]/errors[0]);
	check(errors[1] < errors[0]*.12, "emission sampling reduces sparse source noise");
}
