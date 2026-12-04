// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#import "mcgientities.h"
#include <stdlib.h>
#include <time.h>

enum { ACTOR_DRAWS = 512, ACTOR_BYTES = 6u << 20 };
typedef struct {
	id<MTLBuffer> buffer;
	id<MTLTexture> skin;
	uint64_t source;
	uint32_t offset, quads, stride, uv;
	int32_t color;
	float alpha;
} GiActorInput;
typedef struct {
	uint64_t vertices, skin;
	uint32_t stride, uv;
	int32_t color;
	float alpha;
} GiActorDraw;
_Static_assert(sizeof(GiActorDraw) == 32, "MSL entity draw arguments");
struct GiActors {
	id<MTLDevice> device;
	id<MTLBuffer> indices;
	GiActorInput input[ACTOR_DRAWS];
	uint32_t count, bytes, quads, largest;
	bool measure;
};
GiActors *giActorsNew(id<MTLDevice> device) {
	GiActors *actors = calloc(1, sizeof(*actors));
	if (actors) actors->device = [device retain];
	return actors;
}
void giActorsMeasure(GiActors *a, bool enabled) {
	if (a) a->measure = enabled;
}
void giActorsClear(GiActors *a) {
	if (!a) return;
	for (uint32_t i = 0; i < a->count; i++) {
		[a->input[i].buffer release];
		[a->input[i].skin release];
	}
	a->count = a->bytes = a->quads = a->largest = 0;
}
void giActorsFree(GiActors *a) {
	if (!a) return;
	giActorsClear(a);
	[a->indices release];
	[a->device release];
	free(a);
}
int giActorsRecord(GiActors *a, id<MTLBuffer> vertices, uint64_t offset, uint32_t quads, uint32_t stride, uint32_t uv,
                   int color, id<MTLTexture> skin, float alpha) {
	if (!a || !vertices || !skin || !quads || stride < 12 || stride > 65535 || (stride & 3) || (offset & 3) ||
	    uv > stride - 8 || (uv & 3) || color < -1 || (color >= 0 && (color & 3)) || color > (int)stride - 4 ||
	    a->count == ACTOR_DRAWS)
		return 0;
	uint64_t bytes = (uint64_t)quads * 4 * stride;
	uint32_t dst = (a->bytes + 15u) & ~15u;
	if (bytes > ACTOR_BYTES - dst || offset > vertices.length || bytes > vertices.length - offset) return 0;
	a->input[a->count++] =
	    (GiActorInput){[vertices retain], [skin retain], offset, dst, quads, stride, uv, color, alpha};
	a->bytes = dst + (uint32_t)bytes;
	a->quads += quads;
	a->largest = MAX(a->largest, quads);
	return 1;
}
uint32_t giActorsCount(GiActors *a) {
	return a ? a->count : 0;
}
bool giActorsInput(GiActors *a, uint32_t i, id<MTLBuffer> *vertices, uint64_t *offset, uint32_t *quads, uint32_t *stride,
                   uint32_t *uv, int32_t *color, id<MTLTexture> *skin, float *alpha) {
	if (!a || i >= a->count) return false;
	const GiActorInput *d = &a->input[i];
	*vertices = d->buffer;
	*offset = d->source;
	*quads = d->quads;
	*stride = d->stride;
	*uv = d->uv;
	*color = d->color;
	*skin = d->skin;
	*alpha = d->alpha;
	return true;
}
void giActorsReleaseFrame(GiActorFrame *f) {
	[f->leaf release];
	[f->scene release];
	[f->vertices release];
	[f->arguments release];
	[f->textures release];
	memset(f, 0, sizeof(*f));
}
static id<MTLAccelerationStructure> actorBuildStructure(id<MTLDevice> device, id<MTLCommandBuffer> cb,
                                                        MTLAccelerationStructureDescriptor *desc, NSString *label, uint32_t *bytes) {
	MTLAccelerationStructureSizes sizes = [device accelerationStructureSizesWithDescriptor:desc];
	id<MTLAccelerationStructure> result = [device newAccelerationStructureWithSize:sizes.accelerationStructureSize];
	id<MTLBuffer> scratch = [device newBufferWithLength:MAX(256, sizes.buildScratchBufferSize)
	                                            options:MTLResourceStorageModePrivate];
	if (result && scratch) {
		result.label = label;
		if (bytes) *bytes += (uint32_t)(result.allocatedSize + scratch.allocatedSize);
		MTLAccelerationStructurePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_structure(cb, GI_TIME_MODELS) : nil;
		id<MTLAccelerationStructureCommandEncoder> encoder = timed ? [cb accelerationStructureCommandEncoderWithDescriptor:timed] : [cb accelerationStructureCommandEncoder];
		[encoder buildAccelerationStructure:result descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
		[encoder endEncoding];
	} else {
		[result release];
		result = nil;
	}
	[scratch release];
	return result;
}
bool giActorsBuild(GiActors *a, GiScene *terrain, id<MTLCommandBuffer> cb, simd_float3 cameraToGrid, GiActorFrame *f) {
	if (!a || !a->count || !terrain || !terrain->scene || !cb) return false;
	@autoreleasepool {
		uint64_t start = a->measure ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
		uint32_t *allocation = a->measure ? &f->allocatedBytes : NULL;
		size_t indexBytes = a->largest * 6ull * sizeof(uint32_t);
		if (a->indices.length < indexBytes) {
			id<MTLBuffer> indices = [a->device newBufferWithLength:indexBytes options:MTLResourceStorageModeShared];
			if (!indices) return false;
			uint32_t *out = indices.contents;
			const uint32_t corners[] = {0, 1, 2, 2, 3, 0};
			for (uint32_t i = 0; i < a->largest * 6; i++) out[i] = 4 * (i / 6) + corners[i % 6];
			[a->indices release];
			a->indices = indices;
		}
		f->vertices = [a->device newBufferWithLength:a->bytes options:MTLResourceStorageModePrivate];
		f->arguments = [a->device newBufferWithLength:32 + a->count * sizeof(GiActorDraw)
		                                      options:MTLResourceStorageModeShared];
		if (!f->vertices || !f->arguments) goto failure;
		simd_uint4 *header = f->arguments.contents;
		*header = (simd_uint4){(uint32_t)terrain->leaves.count, a->count, 0, 0};
		simd_float4 *grid = (simd_float4 *)(header + 1);
		*grid = (simd_float4){cameraToGrid.x, cameraToGrid.y, cameraToGrid.z, terrain->params.info[0]};
		GiActorDraw *args = (GiActorDraw *)(grid + 1);
		NSMutableArray *geometry = [NSMutableArray arrayWithCapacity:a->count];
		NSMutableOrderedSet *textures = [NSMutableOrderedSet orderedSetWithCapacity:a->count];
		id<MTLBlitCommandEncoder> copy = [cb blitCommandEncoder];
		copy.label = @"GI snapshot of posed entity quads";
		for (uint32_t i = 0; i < a->count; i++) {
			GiActorInput *d = &a->input[i];
			[copy copyFromBuffer:d->buffer
			         sourceOffset:d->source
			             toBuffer:f->vertices
			    destinationOffset:d->offset
			                 size:d->quads * 4ull * d->stride];
			MTLAccelerationStructureTriangleGeometryDescriptor *g =
			    [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
			g.vertexBuffer = f->vertices;
			g.vertexBufferOffset = d->offset;
			g.vertexStride = d->stride;
			g.vertexFormat = MTLAttributeFormatFloat3;
			g.indexBuffer = a->indices;
			g.indexType = MTLIndexTypeUInt32;
			g.triangleCount = 2 * d->quads;
			g.opaque = NO;
			[geometry addObject:g];
			[textures addObject:d->skin];
			bool srgb = d->skin.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB ||
			            d->skin.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;
			args[i] = (GiActorDraw){f->vertices.gpuAddress + d->offset,
			                        d->skin.gpuResourceID._impl,
			                        d->stride,
			                        d->uv | (srgb ? 0x80000000u : 0),
			                        d->color,
			                        d->alpha};
		}
		[copy endEncoding];
		f->textures = [textures.array copy];
		MTLPrimitiveAccelerationStructureDescriptor *primitive =
		    [MTLPrimitiveAccelerationStructureDescriptor descriptor];
		primitive.geometryDescriptors = geometry;
		primitive.usage = MTLAccelerationStructureUsagePreferFastBuild;
		f->leaf = actorBuildStructure(a->device, cb, primitive, @"GI skinned entity triangles", allocation);
		if (!f->leaf) goto failure;
		size_t statics = terrain->leaves.count;
		id<MTLBuffer> descriptors =
		    [a->device newBufferWithLength:(statics + 1) * sizeof(MTLAccelerationStructureInstanceDescriptor)
		                           options:MTLResourceStorageModeShared];
		if (!descriptors) goto failure;
		MTLAccelerationStructureInstanceDescriptor *instances = descriptors.contents;
		if (statics) memcpy(instances, terrain->instanceDescriptors.contents, statics * sizeof(*instances));
		MTLAccelerationStructureInstanceDescriptor actor = {0};
		actor.transformationMatrix.columns[0].x = actor.transformationMatrix.columns[1].y =
		    actor.transformationMatrix.columns[2].z = 1;
		actor.transformationMatrix.columns[3].x = cameraToGrid.x;
		actor.transformationMatrix.columns[3].y = cameraToGrid.y;
		actor.transformationMatrix.columns[3].z = cameraToGrid.z;
		actor.accelerationStructureIndex = (uint32_t)statics;
		actor.mask = 2;
		actor.intersectionFunctionTableOffset = 1;
		instances[statics] = actor;
		MTLInstanceAccelerationStructureDescriptor *desc = [MTLInstanceAccelerationStructureDescriptor descriptor];
		desc.instancedAccelerationStructures = [terrain->leaves arrayByAddingObject:f->leaf];
		desc.instanceDescriptorBuffer = descriptors;
		desc.instanceCount = statics + 1;
		desc.usage = MTLAccelerationStructureUsagePreferFastBuild;
		f->scene = actorBuildStructure(a->device, cb, desc, @"GI terrain and entity instances", allocation);
		if (allocation) {
			// Include both AS scratch buffers, the descriptor staging and reusable index allocation.
			*allocation += (uint32_t)(f->vertices.allocatedSize + f->arguments.allocatedSize + descriptors.allocatedSize + a->indices.allocatedSize);
			f->buildMicros = (uint32_t)((clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start)/1000);
		}
		[descriptors release];
		if (!f->scene) goto failure;
		f->draws = a->count;
		f->quads = a->quads;
		return true;
	failure:
		giActorsReleaseFrame(f);
		return false;
	}
}
