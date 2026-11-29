// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#import "mcgimeadow.h"

@interface GiWindLeaf : NSObject {
  @public
	MTLPrimitiveAccelerationStructureDescriptor *descriptor;
	id<MTLBuffer> vertices, scratch;
	id<MTLAccelerationStructure> tree;
}
@end
@implementation GiWindLeaf
- (void)dealloc {
	[descriptor release];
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
	NSIndexSet *lastUpdated;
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
	[last release];
	[top release];
	[topScratch release];
	[posedFaces release];
	[super dealloc];
}
@end

extern const void *mco_gi_plant_sway(void);
static GiWindLeaf *giWindAllocate(id<MTLDevice> dev, GiWindSource *source, id<MTLCommandBuffer> cb) {
	GiWindLeaf *w = [[GiWindLeaf new] autorelease];
	w->vertices = [dev newBufferWithLength:source->rest.length options:MTLResourceStorageModePrivate];
	if (!w->vertices)
		return nil;
	NSMutableArray *geometry = [NSMutableArray array];
	for (MTLAccelerationStructureTriangleGeometryDescriptor *rest in source->descriptor.geometryDescriptors) {
		MTLAccelerationStructureTriangleGeometryDescriptor *posed = [[rest copy] autorelease];
		posed.vertexBuffer = w->vertices;
		[geometry addObject:posed];
	}
	w->descriptor = [source->descriptor copy];
	w->descriptor.geometryDescriptors = geometry;
	MTLAccelerationStructureSizes sz = [dev accelerationStructureSizesWithDescriptor:w->descriptor];
	w->scratch = [dev newBufferWithLength:MAX(256, sz.refitScratchBufferSize) options:MTLResourceStorageModePrivate];
	w->tree = [dev newAccelerationStructureWithSize:sz.accelerationStructureSize];
	if (!w->scratch || !w->tree)
		return nil;
	id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
	[blit copyFromBuffer:source->rest sourceOffset:0 toBuffer:w->vertices destinationOffset:0 size:source->rest.length];
	[blit endEncoding];
	return w;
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
	if (!prior || prior->sources != view->windSources)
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
		bool active = source->maxSky >= 9 && (wind[2].y > 0 || wind[2].w > 0) && wind[1].y > 0;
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
	id<MTLBlitCommandEncoder> attributes = [cb blitCommandEncoder];
	[attributes copyFromBuffer:view->faces
				  sourceOffset:0
					  toBuffer:slot->posedFaces
			 destinationOffset:0
						  size:view->faces.length];
	[attributes endEncoding];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:s->windPipeline];
	[c setBytes:sway length:240 atIndex:3];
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
	id<MTLAccelerationStructureCommandEncoder> b = [cb accelerationStructureCommandEncoder];
	[updated enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
	  GiWindLeaf *leaf = slot->workingLeaves[i];
	  [b refitAccelerationStructure:view->leaves[i]
						 descriptor:leaf->descriptor
						destination:leaf->tree
					  scratchBuffer:leaf->scratch
				scratchBufferOffset:0];
	}];
	[b buildAccelerationStructure:slot->top descriptor:top scratchBuffer:slot->topScratch scratchBufferOffset:0];
	[b endEncoding];
	s->windBytes = 0;
	for (GiWindSlot *q in s->windSlots)
		s->windBytes += q->bytes + q->top.allocatedSize + q->topScratch.allocatedSize;
	[slot->lastUpdated release];
	slot->lastUpdated = [moving copy];
	s->lastWind = moving.count ? slot : nil;
	view->scene = slot->top;
	view->leaves = leaves;
	view->faces = slot->posedFaces;
	return true;
}
