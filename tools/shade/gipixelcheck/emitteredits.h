// Copyright 2026 mcopt-shade contributors. Apache-2.0.
static double distantPointIrradiance(GiPixel *s, GiPixelParams p, float z, double density) {
	double sum=0;
	int count=0;
	for (int y=s->h/3; y<2*s->h/3; y++) for (int x=s->w/4; x<3*s->w/4; x++) {
		int rx=(x+.5)*p.screen.x/s->w, ry=(y+.5)*p.screen.y/s->h;
		simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
		simd_double3 receiver=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);
		receiver.z+=.003;
		simd_double3 d=(simd_double3){10.5,9.5,27.5}-receiver;
		double distance=simd_length(d);
		double transmission=exp2(-density*distance/d.z);
		sum+=.8*3*transmission*d.z/(distance*distance*distance);
		count++;
	}
	return sum/count;
}

// A receiver at z=7 faces a point at z=27.5. Both remain in a stationary
// scene; light edits must reach this receiver beyond the geometry edit radius.
static void checkDistantEmitterEdits(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                                     GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	int n = gp->info[0];
	memset(cells, 0, n*n*n*sizeof(*cells));
	for (int y=0; y<n; y++) for (int x=0; x<n; x++)
		cells[giIndex(x,y,6,n)].albedo[3] = 1;
	p.sun = p.sky = (simd_float4){0};
	p.settings.w = 3;
	GiCell *lamp = cells+giIndex(10,9,27,n);
	double expected = distantPointIrradiance(s,p,z,0);
	for (int state=0; state<6; state++) {
		bool off = state == 1, blue = state >= 4;
		lamp->emission[0] = off || blue ? 0 : 3;
		lamp->emission[2] = blue ? 3 : 0;
		// The weak source is behind the receiver. Its change is below the
		// exposed signal threshold. The last edit changes only remote terrain.
		if (state == 3) cells[giIndex(30,28,1,n)].emission[0] = .00005;
		if (state == 5) cells[giIndex(29,28,1,n)].albedo[3] = 1;
		publish(g,cells,gp);
		for (int f=0; f<40; f++) {
			p.control = (simd_uint4){1,1,125u+state*40u+f,!state && !f};
			check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>=2,"render distant emitter edit");
			if (f && f != 7 && f != 39) { finish(e); continue; }
			double raw=readMean(e,s->raw,blue?2:0,0), out=readMean(e,s->output,blue?2:0,0);
			double red = blue ? readMean(e,s->output,0,0) : out;
			float velocity = motionX(e,s);
			printf("DISTANT-EDIT state=%d frame=%d raw=%.8f resolved=%.8f red=%.8f expected=%.8f motion=%.2f\n",
			       state,f,raw,out,red,expected,velocity);
			check(off ? raw < 1e-8 : fabs(raw/expected-1)<.015,"analytic inverse-square received light");
			check(off ? out < .10*expected : fabs(out/expected-1)<.22,"reconstruct changed power on publication");
			if (blue) check(red < .12*expected,"discard old color when equal-power lamp changes hue");
			// With the light edits switch the filter drops the history itself; the two checks above then stand for it.
			if (!f && (state == 1 || state == 2 || state == 4))
				check(velocity >= s->w || (giAlso("lightedits") && p.settings.z > 1.5),"distant significant emitter edit rejects stale history");
			if (state == 3 || state == 5 || f)
				check(velocity < 1,"weak, unrelated and subsequent frames preserve history");
		}
	}
}

// The emitter stays put. A remote shutter crosses its direct visibility ray.
static void checkDistantShadowEdits(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                                    GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	int n=gp->info[0];
	memset(cells,0,n*n*n*sizeof(*cells));
	for (int y=0;y<n;y++) for (int x=0;x<n;x++) cells[giIndex(x,y,6,n)].albedo[3]=1;
	cells[giIndex(10,9,27,n)].emission[0]=3;
	p.sun=p.sky=(simd_float4){0};
	p.settings.w=3;
	for (int state=0;state<5;state++) {
		// Open, opaque, colored glass, open, and an unrelated opaque panel.
		for (int y=4;y<=14;y++) for (int x=5;x<=27;x++) {
			GiCell *c=cells+giIndex(x,y,22,n);
			memset(c,0,sizeof(*c));
			if ((state==1 && x<=15) || (state==4 && x>=18)) c->albedo[3]=1;
			if (state==2 && x<=15) { c->albedo[0]=3; c->sky[2]=1; }
		}
		publish(g,cells,gp);
		check(g->current.lightCount==1 && (!state || g->emitterEdit.minimum.w==0), "shutter retains the same source");
		double expected = state == 1 ? 0 : distantPointIrradiance(s,p,z,state == 2 ? 3 : 0);
		for (int f=0;f<40;f++) {
			p.control=(simd_uint4){1,1,125u+state*40u+f,!state&&!f};
			check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>=2,"render distant shutter");
			if (f && f!=7 && f!=39) { finish(e); continue; }
			double raw=readMean(e,s->raw,0,0),out=readMean(e,s->output,0,0);
			float velocity=motionX(e,s);
			printf("DISTANT-SHADOW state=%d frame=%d raw=%.8f resolved=%.8f expected=%.8f motion=%.2f\n",
			       state,f,raw,out,expected,velocity);
			check(fabs(raw-expected)<.00002,"point light through a finite distant slab");
			if (!f && state) {
				check(fabs(out-expected)<.00055,"distant shutter resolves on publication");
				check(state<4 ? velocity>=s->w : velocity<1,"only crossing shadow rays reject history");
			}
		}
	}
}

// Two different walls outside the center receiver lie on opposite sides of it.
// Neither changes its point light. Their enclosing AABB would intersect that receiver
// or its shadow ray. Then move a real shutter and change the distant source itself.
static void checkSeparatedEdits(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth,
                                GiPixelParams p, GiCell *cells, GiParams *gp) {
	int n=gp->info[0];
	memset(cells,0,(size_t)n*n*n*sizeof(*cells));
	for(int y=0;y<n;y++) for(int x=0;x<n;x++) cells[giIndex(x,y,6,n)].albedo[3]=1;
	p.grid.x=-16; p.sun=p.sky=(simd_float4){0}; p.settings.w=3;
	GiCell *light=&cells[giIndex(16,9,27,n)]; light->emission[0]=3;
	for(int state=0;state<12;state++) {
		if(state>=1 && state<=4) {
			int x=(state==1 || state==3) ? 0 : 31, z=state<=2 ? 7 : 22;
			for(int y=6;y<=12;y++) cells[giIndex(x,y,z,n)].albedo[3]=1;
		} else if(state==5 || state==6) {
			for(int y=4;y<14;y++) for(int x=13;x<20;x++) cells[giIndex(x,y,22,n)].albedo[3]=state==5;
		} else if(state==7 || state==8) light->emission[0]=state==7 ? 0 : 3;
		else if(state==9) cells[giIndex(20,8,8,n)].albedo[3]=1;
		else if(state==10) cells[giIndex(0,8,30,n)].albedo[3]=1;
		publish(g,cells,gp);
		if(state==11) {
			for(int f=0;f<24;f++) {
				p.control=(simd_uint4){1,1,200u+f,0};
				check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>=2,"settle local change");finish(e);
			}
		}
		p.control=(simd_uint4){1,1,100u+state,state==0};
		check(mc_gipixel_resolve(s,g,e,scene,depth,&p)>=2,"trace separated edits");
		int w=s->w/2,h=s->h/3,pitch=(w*4+255)&~255,off=pitch*h;
		id<MTLBuffer> data=[e->ctx->device newBufferWithLength:2*off options:MTLResourceStorageModeShared];
		id<MTLBlitCommandEncoder> b=[mc_frame_cmd(e) blitCommandEncoder];
		MTLOrigin origin=MTLOriginMake((s->w-w)/2,(s->h-h)/2,0); MTLSize size=MTLSizeMake(w,h,1);
		[b copyFromTexture:s->motion sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
		           toBuffer:data destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:off];
		[b copyFromTexture:s->reactive sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
		           toBuffer:data destinationOffset:off destinationBytesPerRow:pitch destinationBytesPerImage:off];
		[b endEncoding];finish(e);
		int hard=0,soft=0;
		for(int y=0;y<h;y++) for(int x=0;x<w;x++) {
			uint8_t *row=(uint8_t *)data.contents+y*pitch;
			hard+=fabs((float)((_Float16 *)row)[2*x])>=s->w;
			soft+=row[off+x]>0;
		}
		[data release];
		double raw=readMean(e,s->raw,0,0);
		// The compute filter answers a geometry edit itself (gi_filter_temporal): instead of the trace's disocclusion
		// radius and soft reactivity, receivers that see the changed cells keep a history of at most GI_EDIT_HISTORY (6).
		bool filtered=p.settings.z>1.5;
		double age=0;
		if(filtered) {
			float *history=pixels(e,s->filter.color[s->filter.read]);
			for(int y=0;y<h;y++) for(int x=0;x<w;x++) age+=history[4*((x+(s->w-w)/2)+(y+(s->h-h)/2)*s->w)+3];
			age/=w*h;
			free(history);
		}
		printf("SEPARATED-EDITS state=%d samples=%d hard=%d soft=%d raw=%.8f%s",state,w*h,hard,soft,raw,filtered ? "" : "\n");
		if(filtered) printf(" history=%.1f\n",age);
		fflush(stdout);
		if(state>=1 && state<=4) check(!hard && !soft,"unrelated publications preserve central history and weight");
		// With the light edits switch (GI_ALSO=lightedits) the filter answers a source edit: no motion reject, no history.
		if(state>=5 && state<=8) check(hard==w*h || (filtered && state>=7 && age<1.5),"genuine shadow or source edit rejects old radiance");
		if(state==9) check(filtered ? !hard && !soft && age<=6.5 : hard>0 && soft==w*h,"near changed surface rejects stale history");
		if(state==10) check(filtered ? !hard && !soft && age<=6.5 : !hard && soft==w*h,"previously changed surface retains its own soft reactivity");
		if(state==11) check(!hard && !soft && (!filtered || age>12),"soft reactivity expires after 24 frames");
		check((state==5 || state==7) ? raw<1e-8 : raw>.0001,"actual light tracks shutter/source only");
	}
}
