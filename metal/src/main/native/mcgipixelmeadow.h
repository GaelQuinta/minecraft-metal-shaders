// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#import "mcgimeadow.h"

@interface GiWindLeaf : NSObject {
  @public
	MTLPrimitiveAccelerationStructureDescriptor *descriptor, *foldedDescriptor;
	bool useFold, lastFull;
	id<MTLBuffer> vertices, scratch;
	id<MTLAccelerationStructure> tree;
}
@end
@implementation GiWindLeaf
- (void)dealloc {
	[descriptor release];
	[foldedDescriptor release];
	[vertices release];
	[scratch release];
	[tree release];
	[super dealloc];
}
@end

@interface GiWindSlot : NSObject {
  @public
	NSArray *sources;
	NSMutableArray *workingLeaves;
	NSIndexSet *lastUpdated, *eligible;
	id<MTLCommandBuffer> last;
	id<MTLAccelerationStructure> top;
	id<MTLBuffer> topScratch, posedFaces;
	uint64_t bytes;
}
@end
@implementation GiWindSlot
- (void)dealloc {
	[sources release];
	[workingLeaves release];
	[lastUpdated release];
	[eligible release];
	[last release];
	[top release];
	[topScratch release];
	[posedFaces release];
	[super dealloc];
}
@end

extern const void *mco_gi_plant_sway(void);
static MTLPrimitiveAccelerationStructureDescriptor *giWindDescriptor(MTLPrimitiveAccelerationStructureDescriptor *rest,
																	 id<MTLBuffer> vertices) {
	NSMutableArray *geometry = [NSMutableArray array];
	for (MTLAccelerationStructureTriangleGeometryDescriptor *input in rest.geometryDescriptors) {
		MTLAccelerationStructureTriangleGeometryDescriptor *posed = [[input copy] autorelease];
		posed.vertexBuffer = vertices;
		[geometry addObject:posed];
	}
	MTLPrimitiveAccelerationStructureDescriptor *result = [rest copy];
	result.geometryDescriptors = geometry;
	return result;
}

static GiWindLeaf *giWindAllocate(id<MTLDevice> dev, GiWindSource *source, id<MTLCommandBuffer> cb) {
	GiWindLeaf *w = [[GiWindLeaf new] autorelease];
	w->vertices = [dev newBufferWithLength:source->rest.length options:MTLResourceStorageModePrivate];
	if (!w->vertices)
		return nil;
	w->descriptor = giWindDescriptor(source->descriptor, w->vertices);
	if (source->foldedDescriptor)
		w->foldedDescriptor = giWindDescriptor(source->foldedDescriptor, w->vertices);
	MTLAccelerationStructureSizes sz = [dev accelerationStructureSizesWithDescriptor:w->descriptor];
	MTLAccelerationStructureSizes compact =
		w->foldedDescriptor ? [dev accelerationStructureSizesWithDescriptor:w->foldedDescriptor] : sz;
	NSUInteger scratch = MAX(sz.refitScratchBufferSize, compact.refitScratchBufferSize);
	if (source->paired)
		scratch = MAX(scratch, sz.buildScratchBufferSize);
	w->scratch = [dev newBufferWithLength:MAX(256, scratch) options:MTLResourceStorageModePrivate];
	w->tree =
		[dev newAccelerationStructureWithSize:MAX(sz.accelerationStructureSize, compact.accelerationStructureSize)];
	if (!w->scratch || !w->tree)
		return nil;
	id<MTLBlitCommandEncoder> blit = giOtherBlit(cb);
	[blit copyFromBuffer:source->rest sourceOffset:0 toBuffer:w->vertices destinationOffset:0 size:source->rest.length];
	[blit endEncoding];
	return w;
}

// A full-strength gust translates both ends of each horizontal edge equally.
// Distance attenuation or a nearby pusher can twist the quad. Restore both
// original triangle diagonals whenever an affected corner could lie in the bounds.
static bool giWindPairsPlanar(GiWindSource *source, simd_float3 camera, const simd_float4 *wind, bool gust) {
	if (!source->paired)
		return false;
	simd_float3 lo = camera + source->minimum, hi = camera + source->maximum;
	simd_float3 farthest = simd_max(simd_abs(lo), simd_abs(hi));
	if (gust && simd_length_squared(farthest) > 24 * 24)
		return false;
	for (int j = 0; j < (int)wind[3].z && wind[3].w > 0; j++) {
		simd_float4 actor = wind[4 + j];
		simd_float3 gap = simd_max(simd_max(lo - actor.xyz, actor.xyz - hi), 0);
		if (simd_length_squared(gap.xz) < actor.w * actor.w && gap.y < wind[12 + j / 4][j % 4] + .5)
			return false;
	}
	return true;
}

static bool giWindPose(GiPixel *s, GiScene *view, const GiPixelParams *p, id<MTLCommandBuffer> cb, const void *sway) {
	if (!sway || !view->windSources.count)
		return false;
	if (!s->windTried) {
		s->windTried = true;
		id<MTLFunction> kernel = [s->rayLibrary newFunctionWithName:@"gi_wind_plants"];
		if (kernel)
			s->windPipeline = [s->device newComputePipelineStateWithFunction:kernel error:NULL];
		[kernel release];
	}
	if (!s->windPipeline)
		return false;
	if (!s->windSlots)
		s->windSlots = [NSMutableArray new];
	GiWindSlot *slot = nil;
	for (GiWindSlot *candidate in s->windSlots) {
		if (!candidate->last || candidate->last.status >= MTLCommandBufferStatusCompleted) {
			slot = candidate;
			break;
		}
	}
	if (!slot) {
		if (s->windSlots.count >= 3)
			return false;
		slot = [[GiWindSlot new] autorelease];
		[s->windSlots addObject:slot];
	}
	GiWindSlot *prior = s->lastWind;
	if (slot->last.status == MTLCommandBufferStatusError) {
		// A failed first build cannot be the source of an in-place refit.
		[slot->sources release];
		slot->sources = nil;
	}
	if (!prior || prior->last.status == MTLCommandBufferStatusError || prior->sources != view->windSources)
		prior = nil;
	[slot->last release];
	slot->last = [cb retain];
	if (slot->sources != view->windSources) {
		[slot->sources release];
		slot->sources = [view->windSources retain];
		[slot->workingLeaves release];
		slot->workingLeaves = [NSMutableArray new];
		for (NSUInteger i = 0; i < slot->sources.count; i++)
			[slot->workingLeaves addObject:NSNull.null];
		[slot->posedFaces release];
		slot->posedFaces = [s->device newBufferWithLength:view->faces.length options:MTLResourceStorageModePrivate];
		slot->bytes = slot->posedFaces.allocatedSize;
		[slot->top release];
		slot->top = nil;
		[slot->topScratch release];
		slot->topScratch = nil;
	}
	NSMutableArray *leaves = [[view->leaves mutableCopy] autorelease];
	NSMutableIndexSet *updated = [NSMutableIndexSet indexSet];
	NSMutableIndexSet *moving = [NSMutableIndexSet indexSet];
	NSMutableIndexSet *eligible = [NSMutableIndexSet indexSet];
	simd_float3 worldCamera =
		(simd_float3){view->params.worldOrigin[0], view->params.worldOrigin[1], view->params.worldOrigin[2]} -
		p->grid.xyz;
	// Each frame uses its own output structures until the command buffer completes.
	for (NSUInteger i = 0; i < slot->sources.count; i++) {
		GiWindSource *source = slot->sources[i];
		if (source == (id)NSNull.null)
			continue;
		simd_float3 camera = __builtin_convertvector(source->world, simd_float3) - worldCamera;
		simd_float3 edge = simd_max(simd_max(camera, -camera - 16), 0);
		if (simd_length_squared(edge) > 48 * 48)
			continue;
		const simd_float4 *wind = sway;
		bool gust = source->maxSky >= 9 && (wind[2].y > 0 || wind[2].w > 0) && wind[1].y > 0;
		bool active = gust;
		for (int j = 0; !active && j < (int)wind[3].z && wind[3].w > 0; j++) {
			simd_float4 actor = wind[4 + j];
			simd_float3 gap = simd_max(simd_max(camera - actor.xyz, actor.xyz - camera - 16), 0);
			active = simd_length_squared(gap.xz) < (actor.w + 1) * (actor.w + 1) && gap.y < wind[12 + j / 4][j % 4] + 1;
		}
		// A section returning to rest still has one frame of real motion.
		if (active)
			[moving addIndex:i];
		else if (!prior || ![prior->lastUpdated containsIndex:i])
			continue;
		GiWindLeaf *leaf = slot->workingLeaves[i];
		if (leaf == (id)NSNull.null) {
			leaf = giWindAllocate(s->device, source, cb);
			if (!leaf)
				return false;
			slot->workingLeaves[i] = leaf;
			slot->bytes += leaf->vertices.allocatedSize + leaf->scratch.allocatedSize + leaf->tree.allocatedSize;
		}
		bool planar = giWindPairsPlanar(source, camera, wind, gust);
		if (planar)
			[eligible addIndex:i];
		// Motion interpolates the previous vertices with the current barycentric weights.
		// Keep both diagonals for one frame after a nonplanar pose.
		leaf->useFold =
			planar && (!prior || ![prior->lastUpdated containsIndex:i] || [prior->eligible containsIndex:i]);
		if (leaf->useFold)
			s->windPairs += source->paired;
		leaves[i] = leaf->tree;
		s->windQuads += source->quads;
		s->windSections++;
		[updated addIndex:i];
	}
	if (!updated.count) {
		s->lastWind = nil;
		return true;
	}
	if (!slot->posedFaces)
		return false;
	id<MTLBlitCommandEncoder> attributes = giOtherBlit(cb);
	[attributes copyFromBuffer:view->faces
				  sourceOffset:0
					  toBuffer:slot->posedFaces
			 destinationOffset:0
						  size:view->faces.length];
	[attributes endEncoding];
	// (timed with the refits below: the readout's "refits" is the whole plant pose, the sway kernel and the structures)
	MTLComputePassDescriptor *posing = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_PLANTS, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = posing ? [cb computeCommandEncoderWithDescriptor:posing] : [cb computeCommandEncoder];
	[c setComputePipelineState:s->windPipeline];
	static id<MTLBuffer> windSway[8];
	static int windSlot;
	windSlot = (windSlot + 1) % 8;
	if (!windSway[windSlot]) windSway[windSlot] = [c.device newBufferWithLength:74464 options:MTLResourceStorageModeShared];
	memcpy(windSway[windSlot].contents, sway, 74464);
	[c setBuffer:windSway[windSlot] offset:0 atIndex:3];
	[c setBuffer:slot->posedFaces offset:0 atIndex:4];
	[updated enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
	  GiWindSource *source = slot->sources[i];
	  GiWindLeaf *leaf = slot->workingLeaves[i];
	  simd_float3 camera = __builtin_convertvector(source->world, simd_float3) - worldCamera;
	  GiGeometry meta = ((GiGeometry *)view->instances.contents)[i];
	  uint32_t firstWord = (meta.info.x + source->firstVertex / 6) * 32 + meta.info.w;
	  struct {
		  simd_int4 section;
		  simd_uint4 hitWords;
		  simd_float4 relative;
	  } u = {{source->world.x, source->world.y, source->world.z, (int)source->firstVertex},
			 {firstWord, 0, 0, 0},
			 {camera.x, camera.y, camera.z, (float)source->quads}};
	  [c setBuffer:source->rest offset:0 atIndex:0];
	  [c setBuffer:leaf->vertices offset:0 atIndex:1];
	  GiWindLeaf *previous = prior && [prior->lastUpdated containsIndex:i] ? prior->workingLeaves[i] : nil;
	  u.hitWords.y = previous == leaf;
	  [c setBuffer:previous ? previous->vertices : source->rest offset:0 atIndex:5];
	  [c setBytes:&u length:sizeof(u) atIndex:2];
	  [c dispatchThreads:MTLSizeMake(source->quads, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	}];
	[c endEncoding];
	MTLInstanceAccelerationStructureDescriptor *top = [MTLInstanceAccelerationStructureDescriptor descriptor];
	top.instancedAccelerationStructures = leaves;
	top.instanceDescriptorBuffer = view->instanceDescriptors;
	top.instanceCount = leaves.count;
	top.usage = MTLAccelerationStructureUsagePreferFastBuild;
	if (!slot->top) {
		MTLAccelerationStructureSizes sz = [s->device accelerationStructureSizesWithDescriptor:top];
		slot->top = [s->device newAccelerationStructureWithSize:sz.accelerationStructureSize];
		slot->topScratch = [s->device newBufferWithLength:MAX(256, sz.buildScratchBufferSize)
												  options:MTLResourceStorageModePrivate];
	}
	if (!slot->top || !slot->topScratch)
		return false;
	MTLAccelerationStructurePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_structure(cb, GI_TIME_PLANTS) : nil;
	id<MTLAccelerationStructureCommandEncoder> b = timed ? [cb accelerationStructureCommandEncoderWithDescriptor:timed] : [cb accelerationStructureCommandEncoder];
	[updated enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
	  GiWindLeaf *leaf = slot->workingLeaves[i];
	  GiWindSource *source = slot->sources[i];
	  if (source->paired && !leaf->useFold && !leaf->lastFull) {
		  [b buildAccelerationStructure:leaf->tree
							 descriptor:leaf->descriptor
						  scratchBuffer:leaf->scratch
					scratchBufferOffset:0];
	  } else {
		  bool inPlace = source->paired && !leaf->useFold;
		  [b refitAccelerationStructure:inPlace ? leaf->tree : view->leaves[i]
							 descriptor:leaf->useFold ? leaf->foldedDescriptor : leaf->descriptor
							destination:inPlace ? nil : leaf->tree
						  scratchBuffer:leaf->scratch
					scratchBufferOffset:0];
	  }
	  leaf->lastFull = source->paired && !leaf->useFold;
	}];
	[b buildAccelerationStructure:slot->top descriptor:top scratchBuffer:slot->topScratch scratchBufferOffset:0];
	[b endEncoding];
	s->windBytes = 0;
	for (GiWindSlot *q in s->windSlots)
		s->windBytes += q->bytes + q->top.allocatedSize + q->topScratch.allocatedSize;
	[slot->lastUpdated release];
	slot->lastUpdated = [moving copy];
	[slot->eligible release];
	slot->eligible = [eligible copy];
	s->lastWind = moving.count ? slot : nil;
	view->scene = slot->top;
	view->leaves = leaves;
	view->faces = slot->posedFaces;
	return true;
}
