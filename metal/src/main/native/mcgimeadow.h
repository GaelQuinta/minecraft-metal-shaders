// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>

// Retained by each immutable scene snapshot containing this section.
@interface GiWindSource : NSObject {
  @public
	id<MTLBuffer> rest;
	NSMutableData *hitAttributes;
	MTLPrimitiveAccelerationStructureDescriptor *descriptor;
	simd_int3 world;
	uint32_t firstVertex, quads, maxSky;
	uint64_t retainedBytes;
}
@end
