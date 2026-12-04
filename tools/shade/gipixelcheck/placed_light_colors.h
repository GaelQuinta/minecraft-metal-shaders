// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Twelve unequal point lights illuminate a neutral wall. A second wall hides seven
// sources. Analytic per-channel irradiance tests the RGB resampling and visibility PDFs.
static void checkLocalPointSelection(void) {
	enum { side = 8, entries = 6 * side * side * side };
	uint16_t indices[entries];
	GiLight sources[4] = {0};
	for (unsigned i = 0; i < 4; i++) {
		sources[i].position = (simd_float4){9, 7, 7, 0};
		sources[i].power = (simd_float4){1, 1, 1, 0};
	}
	unsigned face = 6 * (3 + side*(3 + side*3));
	check(giNominateLocalPoints(indices, sources, 1, side), "isolated bright point is eligible");
	check(indices[face+1] == 1 && indices[face] == 0, "point selection respects receiver facing");
	check(!giNominateLocalPoints(indices, sources, 4, side) && indices[face+1] == 0,
	      "four equally bright points retain ordinary stratified sampling");
	// Place a full voxel plane between every possible receiver in this
	// two-block cell and a torch. An opening, unknown cell, or surface
	// touching the receiver/source must preserve the ordinary visibility ray.
	uint8_t occupancy[16*16*16]={0};
	sources[0].position=(simd_float4){12.5,7.5,7.5,0};
	sources[0].power=(simd_float4){2,2,2,0};
	uint32_t barrier=10;
	for (unsigned y=6; y<=7; y++) for (unsigned z=6; z<=7; z++)
		occupancy[giIndex(barrier,y,z,16)] = 1;
	simd_uint3 receiver={3,3,3}, lamp={12,7,7};
	check(giPointBehindWall(occupancy,16,receiver,lamp),"opaque plane separates every receiver from nominated light");
	giNominateLocalPoints(indices,sources,1,side);
	check(indices[face+1] == 1,"bright neighbor is nominated before occupancy");
	giDropBlockedLocalPoints(indices,sources,side,occupancy);
	check(indices[face+1] == 0,"occluded nomination falls back to the original stratified PDF");
	occupancy[giIndex(barrier,6,6,16)] = 2;
	check(!giPointBehindWall(occupancy,16,receiver,lamp),"unknown or partial footprint keeps exact visibility");
	occupancy[giIndex(barrier,6,6,16)] = 0;
	giNominateLocalPoints(indices,sources,1,side);
	giDropBlockedLocalPoints(indices,sources,side,occupancy);
	check(indices[face+1] == 1,"opening preserves the neighboring point proposal");
	check(!giPointBehindWall(occupancy,16,receiver,(simd_uint3){8,7,7}),"ignore source and receiver voxels");
	sources[0].position.w = 1;
	check(!giNominateLocalPoints(indices, sources, 1, side), "finite source keeps its area sampling density");
}


// A red point in the air voxel touching a neutral face competes with a blue point farther
// away. The red channel has a deterministic reference at every receiver even at one spp.
static void checkAdjacentPoint(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                               id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	const unsigned side = gp->info[0];
	const int width = s->w, height = s->h;
	p.settings = (simd_float4){0, 1, 0, 3};
	p.sky = p.sun = (simd_float4){0};
	p.control = (simd_uint4){1, 2, 1244, 1};
	memset(cells, 0, side*side*side*sizeof(*cells));
	for (unsigned y = 0; y < side; y++) for (unsigned x = 0; x < side; x++)
		cells[giIndex(x, y, 6, side)].albedo[3] = 1;
	cells[giIndex(10, 8, 7, side)].emission[0] = 1;
	publish(g, cells, gp);
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "single adjacent red light");
	float *red = pixels(enc, s->raw);
	cells[giIndex(11, 9, 13, side)].emission[2] = 4;
	for (int phase = 0; phase < 3; phase++) {
		if (phase == 1) {
			// Enough offscreen emitters to enable the directional-bin lookup.
			for (int x = 3; x < 27; x += 3) cells[giIndex(x, 5, 4, side)].emission[1] = 1;
		}
		if (phase == 2) {
			for (unsigned y = 0; y < side; y++) for (unsigned x = 0; x < side; x++)
				cells[giIndex(x, y, 10, side)].albedo[3] = 1;
		}
		publish(g, cells, gp);
		check((g->current.binCount != 0) == (phase != 0), "exercise both emitter distributions");
		double maxRedError = 0, blue = 0, expectedBlue = 0;
		unsigned count = 0;
		for (int frame = 0; frame < 64; frame++) {
			p.control.z++;
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "trace adjacent and distant lights");
			float *mixed = pixels(enc, s->raw);
			for (int y = 0; y < height; y++) for (int x = 0; x < width; x++) {
				int rx = (x+.5f)*p.screen.x/width, ry = (y+.5f)*p.screen.y/height;
				simd_float4 h = simd_mul(p.invViewProj, (simd_float4){(rx+.5f)/p.screen.x*2-1, (ry+.5f)/p.screen.y*2-1, z, 1});
				simd_float3 receiver = h.xyz/h.w-p.grid.xyz;
				if (receiver.x < 10 || receiver.x >= 11 || receiver.y < 8 || receiver.y >= 10) continue;
				receiver.z += .003f;
				size_t i = 4*(y*width+x);
				maxRedError = fmax(maxRedError, fabs(mixed[i]-red[i]));
				blue += mixed[i+2];
				simd_float3 delta = (simd_float3){11.5f, 9.5f, 13.5f} - receiver;
				double d = simd_length(delta);
				if (phase != 2) expectedBlue += .8 * 4 * delta.z / (d*d*d);
				count++;
			}
			free(mixed);
		}
		check(count > 0, "test camera covers the illuminated face");
		printf("ADJACENT_POINT bins=%u shutter=%d samples=%u red_max_error=%.7f blue=%.7f expected_blue=%.7f\n",
		       g->current.binCount, phase == 2, count, maxRedError, blue/count, expectedBlue/count);
		check(maxRedError < .001 && fabs(blue-expectedBlue) < .0001*count + .035*expectedBlue,
		      "steady nearby light and correct visible or occluded distant energy");
	}
	cells[giIndex(10, 8, 7, side)].emission[0] = 0;
	publish(g, cells, gp);
	p.control.z++;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "trace edited light table");
	check(readMean(enc, s->raw, 0, 0) == 0, "removing the adjacent emitter clears its red light");
	free(red);
}

// Two point lights straddle an exposed voxel. A receiver can be substantially
// closer to either source than the coarse voxel centre. The open, equal-color
// pair is deterministic. Distinct spectra and partial shadows must retain the
// independent sum of both RGB contributions after material and source edits.
static void checkOverlappingPoints(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                   id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	const unsigned side = gp->info[0], width = s->w, height = s->h;
	p.settings = (simd_float4){0,1,0,3};
	p.sky = p.sun = (simd_float4){0};
	p.control = (simd_uint4){1,2,4000,1};
	const simd_float3 positions[] = {{9.5,8.5,8.5},{11.5,8.5,8.5}};
	const simd_float3 absorption = {.2f,2.f,4.f};
	for (unsigned state=0; state<5; state++) {
		memset(cells,0,(size_t)side*side*side*sizeof(*cells));
		for (unsigned y=0; y<side; y++) for (unsigned x=0; x<side; x++)
			cells[giIndex(x,y,6,side)].albedo[3]=1;
		GiCell *screen = cells+giIndex(10,8,8,side);
		if (state==2) {
			screen->sky[2]=2; screen->sky[3]=1;
			for (unsigned k=0; k<3; k++) screen->albedo[k]=absorption[k];
		} else if (state==3) screen->albedo[3]=1;
		simd_float3 power[] = {{1,1,1},{1,1,1}};
		if (state) { power[0]=(simd_float3){.2f,1.f,.3f}; power[1]=(simd_float3){1.f,.1f,.7f}; }
		if (state==4) power[1]=0;
		for (unsigned j=0; j<2; j++) {
			simd_uint3 xyz = __builtin_convertvector(positions[j],simd_uint3);
			GiCell *lamp = cells+giIndex(xyz.x,xyz.y,xyz.z,side);
			for (unsigned k=0; k<3; k++) lamp->emission[k]=power[j][k];
		}
		publish(g,cells,gp);
		simd_double3 actual=0, reference=0;
		double worst=0;
		unsigned samples=0;
		for (unsigned f=0; f<64; f++) {
			p.control.z++;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"trace overlapping point sources");
			float *image=pixels(enc,s->raw);
			for (unsigned y=0; y<height; y++) for (unsigned x=0; x<width; x++) {
				unsigned rx=(x+.5f)*p.screen.x/width, ry=(y+.5f)*p.screen.y/height;
				simd_float4 h=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
				simd_float3 at=h.xyz/h.w-p.grid.xyz;
				if (at.x<10 || at.x>=11 || at.y<8 || at.y>=9) continue;
				at.z+=.003f;
				simd_double3 expected=0;
				for (unsigned j=0; j<2; j++) {
					simd_float3 delta=positions[j]-at;
					double distance=simd_length(delta);
					simd_float3 direction=delta/distance;
					double chord=mediumChord(at,direction,distance,(simd_float3){10,8,8},(simd_float3){11,9,9});
					if (state==3 && chord>.001) continue;
					for (unsigned k=0; k<3; k++)
						expected[k]+=.8*power[j][k]*direction.z/(distance*distance)*(state==2 ? exp2(-absorption[k]*chord) : 1.);
				}
				for (unsigned k=0; k<3; k++) {
					double observed=image[4*(x+y*width)+k];
					actual[k]+=observed;
					worst=fmax(worst,fabs(observed-expected[k]));
				}
				reference+=expected;
				samples++;
			}
			free(image);
		}
		check(samples>0,"camera covers the receiver between both lamps");
		double error=simd_reduce_max(simd_abs(actual-reference)/simd_max(reference,(simd_double3){.001,.001,.001}));
		printf("OVERLAPPING_POINTS state=%u samples=%u energy_error=%.6f max_sample_error=%.6f\n",state,samples,error,worst);
		check(error<.025,"two points retain their measured RGB flux through the edited scene");
		if (state==0 || state==4) check(worst<.002,"open equal-color pair or remaining single source is steady");
	}
}

// Jitter a fixed receiving wall by two millimetres across the boundary between
// two light-table voxels. The table's brighter slot swaps at the boundary even
// though each lamp's true contribution changes by less than one percent.
static void checkAdjacentOrder(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                               id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	const int side=gp->info[0], width=s->w, height=s->h;
	memset(cells,0,(size_t)side*side*side*sizeof(*cells));
	for (int y=0; y<side; y++) for (int x=0; x<side; x++) cells[giIndex(x,y,6,side)].albedo[3]=1;
	cells[giIndex(9,8,8,side)].emission[0]=1;
	cells[giIndex(10,8,8,side)].emission[2]=.2126f/.0722f;
	publish(g,cells,gp);
	p.settings=(simd_float4){0,1,0,3}; p.sky=p.sun=(simd_float4){0}; p.control=(simd_uint4){1,2,187223,1};
	int column=width/2;
	int rx=(column+.5f)*p.screen.x/width;
	simd_float4 center=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,0,z,1});
	float boundaryOrigin=center.x/center.w-10.f;
	double *errors=calloc(height,sizeof(*errors)); double square=0; unsigned groups=0;
	for (unsigned f=0; f<64; f++) {
		p.grid.x=boundaryOrigin+((f&1) ? .001f : -.001f);
		p.control.z++;
		check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"trace sub-voxel camera jitter");
		float *image=pixels(enc,s->raw);
		for (int y=0; y<height; y++) {
			int ry=(y+.5f)*p.screen.y/height;
			simd_float4 h=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_float3 at=h.xyz/h.w-p.grid.xyz;
			if (at.y<8 || at.y>=9) continue;
			at.z+=.003f;
			simd_float3 d=(simd_float3){9.5f,8.5f,8.5f}-at;
			double length=simd_length(d);
			double red=.8*d.z/(length*length*length);
			errors[y]+=image[4*(y*width+column)]/red-1;
			if ((f&3)==3) { square+=errors[y]*errors[y]/16; errors[y]=0; groups++; }
		}
		free(image);
	}
	free(errors);
	double rms=sqrt(square/groups);
	printf("ADJACENT_ORDER groups=%u shifted_four_frame_rms=%.6f\n",groups,rms);
	check(groups>0 && rms<.18,"rank changes retain emitter identity in short path windows");
}

// Equal-luminance red and blue sources occupy opposite halves of the source CDF.
static void checkColoredLightOrder(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                   id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	const int side = gp->info[0], w = s->w, h = s->h;
	memset(cells, 0, side * side * side * sizeof(*cells));
	for (int y = 0; y < side; y++) for (int x = 0; x < side; x++) {
		cells[giIndex(x, y, 6, side)].albedo[3] = 1;
		cells[giIndex(8, y, x, side)].albedo[3] = 1; // shutter between the red source and receiver
	}
	cells[giIndex(6, 8, 12, side)].emission[0] = 1;
	cells[giIndex(13, 8, 12, side)].emission[2] = .2126f / .0722f;
	publish(g, cells, gp);
	check(g->current.lightCount == 2 && !g->current.binCount, "two equally probable point emitters");
	p.settings = (simd_float4){0, 1, 0, 3};
	p.sky = p.sun = p.moving = (simd_float4){0};
	uint8_t *blue = calloc(w*h, sizeof(*blue));
	for (uint32_t path = 0; path < 32; path++) {
		p.control = (simd_uint4){1, 2, 32768 + path, path == 0};
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "one visibility sample for both emitters");
		float *raw = pixels(enc, s->raw);
		for (int y = h/4; y < 3*h/4; y++) for (int x = 7*w/16; x < 9*w/16; x++) {
			int k = x + y*w;
			check(raw[4*k] == 0, "red emitter stays behind its shutter");
			blue[k] += raw[4*k+2] > 0;
		}
		free(raw);
	}
	double maxDiscrepancy = 0, deficit = 0;
	for (int y = h/4; y < 3*h/4; y++) for (int x = 7*w/16; x < 9*w/16; x++) {
		int rx = (x+.5f)*p.screen.x/w, ry = (y+.5f)*p.screen.y/h;
		simd_float4 q = simd_mul(p.invViewProj, (simd_float4){(rx+.5f)*2/p.screen.x-1, (ry+.5f)*2/p.screen.y-1, z, 1});
		simd_double3 receiver = __builtin_convertvector(q.xyz/q.w - p.grid.xyz, simd_double3);
		receiver.z += .003;
		simd_double3 a = (simd_double3){6.5, 8.5, 12.5} - receiver;
		simd_double3 b = (simd_double3){13.5, 8.5, 12.5} - receiver;
		double redWeight = a.z / pow(simd_length(a), 3), blueWeight = b.z / pow(simd_length(b), 3);
		double expected = 32 * blueWeight / (redWeight + blueWeight);
		maxDiscrepancy = fmax(maxDiscrepancy, fabs(blue[x+y*w] - expected));
		deficit += blue[x+y*w] - expected;
	}
	printf("PLACED_COLOR_STRATA worst_path_count_error=%.5f\n", maxDiscrepancy);
	// A memory of which emitter arrived gives the unobscured one more than its share instead.
	if (giTrials() & GI_TRY_LIGHT_MEMORY) check(deficit > 0, "a remembered unobscured emitter gets more than its weighted share");
	else check(maxDiscrepancy < 1.01, "an unobscured emitter gets its weighted share within one path in every 32");
	free(blue);
}

static void checkPlacedLightColors(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                   id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	checkLocalPointSelection();
	checkColoredLightOrder(s, g, enc, scene, depth, p, cells, gp, z);
	checkAdjacentPoint(s,g,enc,scene,depth,p,cells,gp,z);
	checkOverlappingPoints(s,g,enc,scene,depth,p,cells,gp,z);
	checkAdjacentOrder(s,g,enc,scene,depth,p,cells,gp,z);
	const simd_int3 positions[] = {{11,9,10},{7,10,11},{14,7,12},{12,12,11},{5,6,18},{19,11,16},
	                               {13,16,17},{22,8,10},{12,12,22},{16,19,14},{4,17,15},{25,15,24}};
	const simd_float3 power[] = {{2.2,.9,.28},{.35,.65,1.4},{2,.65,.25},{.5,.3,1.6},{.4,1.6,.6},{1.9,.6,.3},
	                             {.3,1.1,1.7},{1.8,.7,.2},{1,.4,.25},{1.3,.5,.2},{.8,.55,.3},{1,.35,.25}};
	const unsigned n=gp->info[0], count=sizeof(positions)/sizeof(positions[0]), frames=48;
	const int w=s->w, h=s->h;
	for (unsigned closed=0; closed<=1; closed++) {
		memset(cells,0,(size_t)n*n*n*sizeof(*cells));
		for (unsigned y=0; y<n; y++) for (unsigned x=0; x<n; x++) {
			cells[giIndex(x,y,6,n)].albedo[3]=1;
			if (closed) cells[giIndex(x,y,13,n)].albedo[3]=1;
		}
		for (unsigned j=0; j<count; j++) {
			simd_int3 at=positions[j];
			GiCell *lamp=cells+giIndex(at.x,at.y,at.z,n);
			for (unsigned k=0; k<3; k++) lamp->emission[k]=power[j][k];
		}
		publish(g,cells,gp);
		check(g->current.lightCount==count && g->current.localPoints,"all colored points and the receiver lookup published");
		simd_double3 reference=0, measured=0;
		for (int y=h/4; y<3*h/4; y++) for (int x=w/4; x<3*w/4; x++) {
			int rx=(x+.5f)*p.screen.x/w, ry=(y+.5f)*p.screen.y/h;
			simd_float4 q=simd_mul(p.invViewProj,(simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_double3 at=__builtin_convertvector(q.xyz/q.w-p.grid.xyz,simd_double3);
			at.z+=.003;
			for (unsigned j=0; j<count; j++) {
				if (closed && positions[j].z>13) continue;
				simd_double3 delta=__builtin_convertvector(positions[j],simd_double3)+.5-at;
				double d2=simd_length_squared(delta);
				reference+=__builtin_convertvector(power[j],simd_double3)*(.8*delta.z/(d2*sqrt(d2)));
			}
		}
		p.settings=(simd_float4){0,1,0,3};
		p.sky=p.sun=(simd_float4){0};
		for (unsigned f=0; f<frames; f++) {
			p.control=(simd_uint4){1,2,4321+f,f==0};
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"trace direct colored light");
			float *raw=pixels(enc,s->raw);
			for (int y=h/4; y<3*h/4; y++) for (int x=w/4; x<3*w/4; x++)
				for (unsigned k=0; k<3; k++) measured[k]+=raw[4*(x+y*w)+k];
			free(raw);
		}
		simd_double3 ratio=measured/(frames*reference);
		printf("PLACED_LIGHT_RGB shutter=%u ratio=%.5f,%.5f,%.5f\n",closed,ratio.x,ratio.y,ratio.z);
		check(simd_reduce_max(simd_abs(ratio-1))<.035,"sampled RGB matches analytic visible energy");
	}
}
