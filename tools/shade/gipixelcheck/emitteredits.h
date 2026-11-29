// Copyright 2026 mcopt-shade contributors. Apache-2.0.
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
	double expected = 0;
	int count = 0;
	for (int y=s->h/3; y<2*s->h/3; y++) for (int x=s->w/4; x<3*s->w/4; x++) {
		int rx=(x+.5)*p.screen.x/s->w, ry=(y+.5)*p.screen.y/s->h;
		simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
		simd_double3 receiver=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);
		receiver.z += .003;
		simd_double3 d=(simd_double3){10.5,9.5,27.5}-receiver;
		expected += .8*3*d.z/pow(simd_length_squared(d),1.5);
		count++;
	}
	expected /= count;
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
			if (!f && (state == 1 || state == 2 || state == 4))
				check(velocity >= s->w,"distant significant emitter edit rejects stale history");
			if (state == 3 || state == 5 || f)
				check(velocity < 1,"weak, unrelated and subsequent frames preserve history");
		}
	}
}
