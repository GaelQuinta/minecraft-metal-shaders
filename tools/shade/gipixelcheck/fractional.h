// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Check all 29 exposed budgets over many independent 16x16 regions. Each pixel
// advances through the primary sample sequence exactly once across frame boundaries.
static void fractionalPathCounts(Ctx *ctx,NSString *source) {
	NSString *test=[source stringByAppendingString:
		@"\nkernel void count_paths(device uint2 *out [[buffer(0)]],constant uint &quarter [[buffer(1)]],"
		 "uint3 id [[thread_position_in_grid]]) {"
		 "GiPathBudget b=giPathBudget(id.xy*8u,id.z,(quarter/4u)|((quarter%4u)<<8u));"
		 "out[id.x+16u*(id.y+16u*id.z)]=uint2(b.count,b.first); }"];
	NSError *error=nil;
	MTLCompileOptions *options=[MTLCompileOptions new];options.languageVersion=MTLLanguageVersion3_0;
	id<MTLLibrary> lib=[ctx->device newLibraryWithSource:test options:options error:&error];
	check(lib!=nil,error.localizedDescription.UTF8String);
	id<MTLFunction> fn=[lib newFunctionWithName:@"count_paths"];
	id<MTLComputePipelineState> pipeline=[ctx->device newComputePipelineStateWithFunction:fn error:&error];
	check(pipeline!=nil,error.localizedDescription.UTF8String);
	enum { width=16, frames=32, stride=width*width };
	id<MTLBuffer> out=[ctx->device newBufferWithLength:stride*frames*sizeof(simd_uint2) options:MTLResourceStorageModeShared];
	for(unsigned q=4;q<=32;q++) {
		id<MTLCommandBuffer> cb=[ctx->queue commandBuffer];
		id<MTLComputeCommandEncoder> c=[cb computeCommandEncoder];
		[c setComputePipelineState:pipeline];[c setBuffer:out offset:0 atIndex:0];[c setBytes:&q length:4 atIndex:1];
		[c dispatchThreads:MTLSizeMake(width,width,frames) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
		[c endEncoding];[cb commit];[cb waitUntilCompleted];
		check(cb.status==MTLCommandBufferStatusCompleted,cb.error.description.UTF8String);
		simd_uint2 *pairs=out.contents;
		for(int f=0;f<frames;f++) for(int y=0;y<width;y++) for(int x=0;x<width;x++) {
			int i=x+y*width+f*stride;simd_uint2 b=pairs[i];
			check(b.x==q/4 || b.x==(q+3)/4,"fractional budget per tile");
			check(b.y==(f ? pairs[i-stride].x+pairs[i-stride].y : 0),"contiguous path sequence");
			if (!(x&1) && !(y&1))
				check(b.x+pairs[i+1].x+pairs[i+width].x+pairs[i+width+1].x==q,"exact spatial ray budget");
			if ((f&3)==3)
				check(b.x+b.y==(unsigned)(f+1)*q/4,"exact temporal ray budget");
		}
	}
	puts("FRACTIONAL all 29 budgets preserve frame work and contiguous per-pixel sample sequences");
	[out release];[pipeline release];[fn release];[lib release];[options release];
}
