// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Independent double-precision reference: intersect the ray with every absorbing cube,
// then sum the distance inside each one. Includes negative directions, clipped rays and ties.
static double mediumChord(simd_float3 origin, simd_float3 direction, double length, simd_float3 low, simd_float3 high) {
	double lo=0,hi=length;
	for (int k=0;k<3;k++) {
		if (fabs(direction[k])<1e-8) {
			if (origin[k]<low[k] || origin[k]>=high[k]) return 0;
		} else {
			double a=(low[k]-(double)origin[k])/direction[k], b=(high[k]-(double)origin[k])/direction[k];
			lo=fmax(lo,fmin(a,b)); hi=fmin(hi,fmax(a,b));
		}
	}
	return fmax(0,hi-lo);
}

// Independent reference for a pane: one square post and four disjoint arms.
static double paneChords(simd_float3 origin, simd_float3 direction, double length, simd_float3 base,
                         uint32_t arms, float height) {
	const float a = 7.f/16, b = 9.f/16;
	const simd_float4 rectangles[] = {{a,a,b,b},{0,a,a,b},{b,a,1,b},{a,0,b,a},{a,b,b,1}};
	double sum = 0;
	for (int i=0; i<5; i++) if (i==0 || (arms & (1u<<(i-1)))) {
		simd_float4 r = rectangles[i];
		sum += mediumChord(origin,direction,length,base+(simd_float3){r.x,0,r.y},base+(simd_float3){r.z,height,r.w});
	}
	return sum;
}

static void checkTransmission(Enc *enc, NSString *shared, int n) {
	enum { count = 4096, baseCount = 8, materials = baseCount + 16 };
	simd_int3 volumes[materials] = {{8, 9, 12},   {9, 9, 12},   {16, 16, 16}, {3, 23, 24},
	                       {17, 16, 16}, {18, 16, 16}, {19, 16, 16}, {20, 16, 16}};
	simd_float3 absorption[materials]={{.1,2.,4.},{.1,2.,4.},{3.,1.,.5},{.2,4.,.9},{.1,.2,.3},{.1,.2,.3},{.1,.2,.3},{.3,.11,.06}};
	float heights[materials] = {1, 1, 1, 1, 2.f/9, 8.f/9, 1, 8.f/9};
	simd_float3 paneWater = {.3,.11,.06};
	for (int mask=0; mask<16; mask++) {
		int j = baseCount+mask;
		volumes[j] = (simd_int3){2 + 3*(mask%4), 5, 2 + 3*(mask/4)};
		absorption[j] = (simd_float3){.11,2.1,4.3};
		heights[j] = mask%4 == 0 ? 0 : mask%4 == 1 ? 2.f/9 : mask%4 == 2 ? 8.f/9 : 1;
	}
	int brickSize = 1 << giAbsorberBrickShift(n);
	simd_int3 tank = n > 64 ? (simd_int3){80,64,64} : (simd_int3){24,0,0};
	simd_float3 tankDensity = {.45,.18,.07};
	if (n > 64)
		for (int i = 0; i < materials; i++)
			volumes[i] += 64;
	typedef struct { simd_float4 origin, direction; } Segment;
	id<MTLDevice> dev=enc->ctx->device;
	id<MTLBuffer> cellBuffer = [dev newBufferWithLength:16 + n * n * n * 4 + (materials + 2) * sizeof(GiCell)
	                                            options:MTLResourceStorageModeShared];
	id<MTLBuffer> rays=[dev newBufferWithLength:count*sizeof(Segment) options:MTLResourceStorageModeShared];
	id<MTLBuffer> out=[dev newBufferWithLength:count*sizeof(simd_float4) options:MTLResourceStorageModeShared];
	uint32_t *header = cellBuffer.contents;
	header[0] = n * n * n;
	GiGrid grid = giGrid(header);
	for(int i=0;i<materials;i++){
		simd_int3 c = volumes[i];
		grid.indices[giIndex(c.x, c.y, c.z, n)] = i + 1;
		GiCell *cell = grid.materials + i + 1;
		cell->sky[2] = i < 4 ? 1 : 2;
		cell->sky[3] = heights[i];
		for(int k=0;k<3;k++)cell->albedo[k]=absorption[i][k];
		if (i == baseCount-1) {
			cell->albedo[3] = 2;
			cell->sky[2] = -1;
			cell->sky[3] = 6;
			cell->emission[3] = -heights[i];
			for (int k=0;k<3;k++) cell->emission[k] = -absorption[i][k];
		}
		if (i >= baseCount) {
			cell->sky[2] = 3;
			cell->sky[3] = i-baseCount;
			for (int k=0;k<3;k++) cell->faces[0][k]=paneWater[k];
			cell->faces[0][3] = heights[i];
		}
	}
	GiAbsorbers bounds={0};
	GiCell *water = grid.materials + materials + 1;
	water->sky[2] = 2; water->sky[3] = 1;
	for (int k = 0; k < 3; k++) water->albedo[k] = tankDensity[k];
	for (int z=0; z<brickSize; z++) for (int y=0; y<brickSize; y++) for (int x=0; x<brickSize; x++) {
		simd_int3 q = tank + (simd_int3){x,y,z};
		grid.indices[giIndex(q.x,q.y,q.z,n)] = materials + 1;
	}
	uint32_t emitters=0, areaEmitters=0;
	id<MTLBuffer> lights=giLightBuffer(dev,grid,n,NULL,0,&emitters,&areaEmitters,&bounds,NULL);
	check(lights && !emitters && !areaEmitters && bounds.maximum.w, "real scene catalogs wet partials as absorbers only");
	[lights release];
	int tile = giIndex(tank.x/brickSize,tank.y/brickSize,tank.z/brickSize,n/brickSize);
	check((bounds.uniform[tile >> 5] & (1u << (tile & 31))) != 0, "uniform water brick detected");
	Segment *segments=rays.contents;uint32_t seed=19793;
	for(int i=0;i<count;i++){
		simd_float3 pos,dir,center=__builtin_convertvector(volumes[i%materials],simd_float3)+.5f;
		if (i % 13 == 7) center = __builtin_convertvector(tank,simd_float3) + .5f * brickSize;
		for (int k = 0; k < 3; k++) {
			seed = 1664525u * seed + 1013904223u;
			pos[k] = -3 + (n + 6.) * (seed >> 8) / 16777216.0;
		}
		if(i<48){dir=(simd_float3){0,0,0};dir[i%3]=i%2?-1:1;pos=center-dir*(i%4?4.5f:0.f);
		} else if (i < 64) {
			pos = (simd_float3){16, 16, 16} + (n > 64 ? 64 : 0);
			dir = simd_normalize((simd_float3){(i & 1) ? 1 : -1, (i & 2) ? 1 : -1, (i & 4) ? 1 : -1});
		} else if (i < 128) {
			// A ray parallel to and exactly on either edge of a pane.
			int pane = baseCount + i%16;
			center = __builtin_convertvector(volumes[pane],simd_float3)+.5f;
			dir = (i & 1) ? (simd_float3){0,0,1} : (simd_float3){1,0,0};
			center[(i & 1) ? 0 : 2] += (i & 2) ? 1.f/16 : -1.f/16;
			pos = center - dir;
		} else {
			for (int k=0;k<3;k++) {
				seed = 1664525u * seed + 1013904223u;
				center[k] += (seed >> 8) / 16777216.f - .5f;
			}
			dir = simd_normalize(center - pos);
		}
		float length = (i % 5 == 0 ? simd_distance(center, pos) * .8f : n * 2.f);
		segments[i]=(Segment){.origin={pos.x,pos.y,pos.z,length},.direction={dir.x,dir.y,dir.z,0}};
	}
	NSString *kernel =
	    @"\nkernel void check_glass(constant GiAbsorbers& a [[buffer(0)]],device const uint* c [[buffer(1)]], device "
	    @"const float4* r [[buffer(2)]],device float4* out [[buffer(3)]],constant uint &side [[buffer(4)]],uint i "
	    @"[[thread_position_in_grid]]){out[i]=float4(giTransmission(r[2*i].xyz,r[2*i+1].xyz,r[2*i].w,giGrid(c),side,"
	    @"a),1);}";
	NSError *err=nil;id<MTLLibrary> lib=[dev newLibraryWithSource:[shared stringByAppendingString:kernel] options:nil error:&err];
	check(lib!=nil,err.localizedDescription.UTF8String);
	// The kernels call one out-of-line copy of the march (giSharedMarch). It must give the same
	// float for every segment as the march inlined (fast 0), not merely agree within the analytic bound.
	NSString *inlinedSource = [[shared stringByAppendingString:kernel]
	    stringByReplacingOccurrencesOfString:@"return giSharedMarch(origin, dir, distance, cells, side, a);"
	                              withString:@"return giMarch(origin, dir, distance, cells, side, a);"];
	check(![inlinedSource isEqualToString:[shared stringByAppendingString:kernel]], "giTransmission calls the shared march");
	id<MTLLibrary> inlinedLib=[dev newLibraryWithSource:inlinedSource options:nil error:&err];
	check(inlinedLib!=nil,err.localizedDescription.UTF8String);
	id<MTLBuffer> outOfLine = [dev newBufferWithLength:count*sizeof(simd_float4) options:MTLResourceStorageModeShared];
	id<MTLFunction> fun=nil;
	for (int fast = 0; fast < 2; fast++) {
		[fun release];
		// giTransmission reads function constant 16 (GI_RAY_NO_ABSORBERS); left undefined, the march stays in.
		fun=[fast ? lib : inlinedLib newFunctionWithName:@"check_glass" constantValues:[[MTLFunctionConstantValues new] autorelease] error:&err];
		check(fun!=nil,err.localizedDescription.UTF8String);
		id<MTLComputePipelineState> pipe=[dev newComputePipelineStateWithFunction:fun error:&err];check(pipe!=nil,"absorption validation pipeline");
		id<MTLComputeCommandEncoder> cmd = [mc_frame_cmd(enc) computeCommandEncoder];
		[cmd setComputePipelineState:pipe];
		[cmd setBytes:&bounds length:sizeof(bounds) atIndex:0];
		[cmd setBuffer:cellBuffer offset:0 atIndex:1];
		[cmd setBuffer:rays offset:0 atIndex:2];
		[cmd setBuffer:fast ? outOfLine : out offset:0 atIndex:3];
		[cmd setBytes:&n length:4 atIndex:4];
		[cmd dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];[cmd endEncoding];finish(enc);
		[pipe release];
	}
	check(!memcmp(out.contents, outOfLine.contents, count*sizeof(simd_float4)), "the shared march returns the inlined march's transmittance");
	[outOfLine release];
	double maxError=0;
	for(int i=0;i<count;i++){
		Segment s=segments[i];simd_double3 density={0,0,0};
		for (int j=0; j<materials; j++) {
			simd_float3 low = __builtin_convertvector(volumes[j],simd_float3);
			double d = mediumChord(s.origin.xyz,s.direction.xyz,s.origin.w,low,low+(simd_float3){1,heights[j],1});
			if (j >= baseCount) {
				unsigned mask = j-baseCount;
				double glass = paneChords(s.origin.xyz,s.direction.xyz,s.origin.w,low,mask,1);
				double wetGlass = paneChords(s.origin.xyz,s.direction.xyz,s.origin.w,low,mask,heights[j]);
				density += __builtin_convertvector(absorption[j],simd_double3)*glass;
				density += __builtin_convertvector(paneWater,simd_double3)*fmax(0,d-wetGlass);
			} else density += __builtin_convertvector(absorption[j],simd_double3)*d;
		}
		simd_float3 low = __builtin_convertvector(tank,simd_float3);
		density += __builtin_convertvector(tankDensity,simd_double3)*mediumChord(s.origin.xyz,s.direction.xyz,s.origin.w,low,low+brickSize);
		for(int k=0;k<3;k++){double expected=exp2(-density[k]);double observed=((simd_float4*)out.contents)[i][k];check(isfinite(observed),"finite segment transmission");maxError=fmax(maxError,fabs(observed-expected));}
	}
	printf("GLASS + WATER + PANES + WATERLOGGED MODELS side=%d %d segments, max absolute analytic transmittance error %.7g\n", n, count, maxError);
	check(maxError < .00008, "glass, connected panes and water match closed-form transmission");
	[fun release];[lib release];[inlinedLib release];[out release];[rays release];[cellBuffer release];
}
