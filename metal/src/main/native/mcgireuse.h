// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#pragma once
#import "mcgi.h"

// Four-way set association gives 65,536 surface records. The six-word
// previous-frame table and five-word GPU accumulation consume 2.75 MiB.
enum { GI_REUSE_RECORDS = 65536, GI_REUSE_ENTRY_BYTES = 24, GI_REUSE_SAMPLE_BYTES = 20 };

typedef struct {
	id<MTLBuffer> table, samples;
	id<MTLComputePipelineState> merge;
	uint64_t serial;
	simd_uint4 options;
	bool ready, failed;
} GiDiffuseReuse;

static void giReuseDiscard(GiDiffuseReuse *cache) {
	[cache->table release];
	[cache->samples release];
	cache->table = nil;
	cache->samples = nil;
	cache->ready = false;
}

static void giReuseRelease(GiDiffuseReuse *cache) {
	giReuseDiscard(cache);
	[cache->merge release];
	cache->merge = nil;
}

// An immutable scene revision covers geometry, materials and stationary emitters.
// Re-entering after a posed caster or exterior traversal also invalidates training.
static bool giReusePrepare(GiDiffuseReuse *cache, id<MTLDevice> device, id<MTLLibrary> library,
						   id<MTLCommandBuffer> command, GiScene *scene, const GiPixelParams *params, bool staticScene,
						   bool *newEpoch) {
	*newEpoch = false;
	if (params->conductor.z <= 0) {
		if (cache->table || cache->samples) giReuseDiscard(cache);
		cache->failed = false;
		return false;
	}
	if (!staticScene || params->control.y >= 8 || params->settings.w < .5f || !scene->lightCount || cache->failed) {
		cache->ready = false;
		return false;
	}
	if (!cache->table) {
		if (!cache->merge) {
			id<MTLFunction> function = [library newFunctionWithName:@"gi_reuse_merge"];
			if (function) cache->merge = [device newComputePipelineStateWithFunction:function error:NULL];
			[function release];
		}
		cache->table = [device newBufferWithLength:GI_REUSE_RECORDS * GI_REUSE_ENTRY_BYTES
										   options:MTLResourceStorageModeShared];
		cache->samples = [device newBufferWithLength:GI_REUSE_RECORDS * GI_REUSE_SAMPLE_BYTES
											 options:MTLResourceStorageModeShared];
		if (!cache->table || !cache->samples || !cache->merge) {
			giReuseDiscard(cache);
			cache->failed = true;
			return false;
		}
		cache->table.label = @"GI indirect irradiance on opaque terrain";
		cache->samples.label = @"GI static diffuse continuation samples";
	}
	uint32_t settings[2];
	float values[2] = {params->settings.x, params->conductor.x};
	memcpy(settings, values, sizeof(settings));
	simd_uint4 options = {params->control.y, settings[0], settings[1],
						  (params->conductor.y > 0 ? 1u : 0u) | ((uint32_t)params->settings.w << 1u)};
	if (!cache->ready || cache->serial != scene->serial || !simd_equal(cache->options, options)) {
		id<MTLBlitCommandEncoder> clear = [command blitCommandEncoder];
		[clear fillBuffer:cache->table range:NSMakeRange(0, cache->table.length) value:0];
		[clear fillBuffer:cache->samples range:NSMakeRange(0, cache->samples.length) value:0];
		[clear endEncoding];
		*newEpoch = true;
		cache->options = options;
		cache->serial = scene->serial;
	}
	cache->ready = true;
	return true;
}

static void giReuseMerge(GiDiffuseReuse *cache, id<MTLCommandBuffer> command, uint32_t frame) {
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(command, GI_TIME_TRACE, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> merge = timed ? [command computeCommandEncoderWithDescriptor:timed] : [command computeCommandEncoder];
	merge.label = @"GI merge diffuse continuation samples";
	[merge setComputePipelineState:cache->merge];
	[merge setBuffer:cache->table offset:0 atIndex:0];
	[merge setBuffer:cache->samples offset:0 atIndex:1];
	[merge setBytes:&frame length:sizeof(frame) atIndex:2];
	[merge dispatchThreads:MTLSizeMake(GI_REUSE_RECORDS, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[merge endEncoding];
}
