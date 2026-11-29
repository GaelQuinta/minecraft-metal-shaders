// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Independent double-precision reference: intersect the ray with every absorbing cube,
// then sum the distance inside each one. Includes negative directions, clipped rays and ties.
static double glassChord(simd_float3 origin, simd_float3 direction, double length, simd_int3 cell) {
	double lo=0,hi=length;
	for (int k=0;k<3;k++) {
		if (fabs(direction[k])<1e-8) {
			if (origin[k]<cell[k] || origin[k]>=cell[k]+1) return 0;
		} else {
			double a=(cell[k]-(double)origin[k])/direction[k], b=(cell[k]+1-(double)origin[k])/direction[k];
			lo=fmax(lo,fmin(a,b)); hi=fmin(hi,fmax(a,b));
		}
	}
	return fmax(0,hi-lo);
}

static void checkTransmission(Enc *enc, NSString *shared, int n) {
	const int count = 2048;
	simd_int3 volumes[] = {{8, 9, 12},   {9, 9, 12},   {16, 16, 16}, {3, 23, 24},
	                       {17, 16, 16}, {18, 16, 16}, {19, 16, 16}};
	const simd_float3 absorption[]={{.1,2.,4.},{.1,2.,4.},{3.,1.,.5},{.2,4.,.9},{.1,.2,.3},{.1,.2,.3},{.1,.2,.3}};
	const int materials=sizeof(volumes)/sizeof(*volumes);
	if (n > 64)
		for (int i = 0; i < materials; i++)
			volumes[i] += 64;
	typedef struct { simd_float4 origin, direction; } Segment;
	id<MTLDevice> dev=enc->ctx->device;
	id<MTLBuffer> cellBuffer = [dev newBufferWithLength:16 + n * n * n * 4 + (materials + 1) * sizeof(GiCell)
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
		cell->sky[2] = 1;
		for(int k=0;k<3;k++)cell->albedo[k]=absorption[i][k];
	}
	GiAbsorbers bounds={0};for(int j=0;j<materials;j++)giRecordAbsorber(&bounds,volumes[j],n);
	Segment *segments=rays.contents;uint32_t seed=19793;
	for(int i=0;i<count;i++){
		simd_float3 pos,dir,center=__builtin_convertvector(volumes[i%materials],simd_float3)+.5f;
		for (int k = 0; k < 3; k++) {
			seed = 1664525u * seed + 1013904223u;
			pos[k] = -3 + (n + 6.) * (seed >> 8) / 16777216.0;
		}
		if(i<48){dir=(simd_float3){0,0,0};dir[i%3]=i%2?-1:1;pos=center-dir*(i%4?4.5f:0.f);
		} else if (i < 64) {
			pos = (simd_float3){16, 16, 16} + (n > 64 ? 64 : 0);
			dir = simd_normalize((simd_float3){(i & 1) ? 1 : -1, (i & 2) ? 1 : -1, (i & 4) ? 1 : -1});
		} else
			dir = simd_normalize(center - pos);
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
	id<MTLFunction> fun=[lib newFunctionWithName:@"check_glass"];
	id<MTLComputePipelineState> pipe=[dev newComputePipelineStateWithFunction:fun error:&err];check(pipe!=nil,"absorption validation pipeline");
	id<MTLComputeCommandEncoder> cmd = [mc_frame_cmd(enc) computeCommandEncoder];
	[cmd setComputePipelineState:pipe];
	[cmd setBytes:&bounds length:sizeof(bounds) atIndex:0];
	[cmd setBuffer:cellBuffer offset:0 atIndex:1];
	[cmd setBuffer:rays offset:0 atIndex:2];
	[cmd setBuffer:out offset:0 atIndex:3];
	[cmd setBytes:&n length:4 atIndex:4];
	[cmd dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];[cmd endEncoding];finish(enc);
	double maxError=0;
	for(int i=0;i<count;i++){
		Segment s=segments[i];simd_double3 density={0,0,0};
		for(int j=0;j<materials;j++){double d=glassChord(s.origin.xyz,s.direction.xyz,s.origin.w,volumes[j]);density+=__builtin_convertvector(absorption[j],simd_double3)*d;}
		for(int k=0;k<3;k++){double expected=exp2(-density[k]);double observed=((simd_float4*)out.contents)[i][k];check(isfinite(observed),"finite segment transmission");maxError=fmax(maxError,fabs(observed-expected));}
	}
	printf("GLASS side=%d %d segments, max absolute analytic transmittance error %.7g\n", n, count, maxError);
	check(maxError < .00008, "glass paths match closed-form transmission");
	[pipe release];[fun release];[lib release];[out release];[rays release];[cellBuffer release];
}
