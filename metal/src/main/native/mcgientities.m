// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#import "mcgientities.h"
#include <stdlib.h>
#include <time.h>

enum { ACTOR_DRAWS = 512, ACTOR_BYTES = 6u << 20 };

// The per-frame GPU objects of the entity and player structures (vertices, draw arguments, instance descriptors, the
// structures and their scratch), reused across frames instead of allocated every frame. A ring of slots: a frame takes a
// free slot and gives it back when the command buffer that used it has completed, so nothing the GPU may still read is
// written. A slot's objects grow to what a frame needs (by a quarter more, so a slowly growing count does not reallocate
// every frame) and are kept; with every slot in flight a frame allocates its own, as before. The structures are built
// from scratch every frame either way, with the same descriptors, so they hold the same triangles.
enum { GI_POOL_SLOTS = 3, GI_POOL_BUFFERS = 3, GI_POOL_STRUCTURES = 2 };
typedef struct {
	id<MTLBuffer> buffers[GI_POOL_BUFFERS], scratch[GI_POOL_STRUCTURES];
	id<MTLAccelerationStructure> structures[GI_POOL_STRUCTURES];
	_Atomic int busy;
} GiPoolSlot;
typedef struct {
	GiPoolSlot slot[GI_POOL_SLOTS];
	int next;
} GiPool;
// A free slot, marked busy (giPoolRelease attaches its return to the command buffer), or NULL with all in flight.
static GiPoolSlot *giPoolTake(GiPool *p) {
	for (int i = 0; i < GI_POOL_SLOTS; i++) {
		GiPoolSlot *slot = &p->slot[(p->next + i) % GI_POOL_SLOTS];
		int idle = 0;
		if (atomic_compare_exchange_strong(&slot->busy, &idle, 1)) {
			p->next = (p->next + i + 1) % GI_POOL_SLOTS;
			return slot;
		}
	}
	return NULL;
}
static void giPoolRelease(GiPoolSlot *slot, id<MTLCommandBuffer> cb) {
	if (!slot) return;
	if (!cb) {
		atomic_store(&slot->busy, 0);
		return;
	}
	[cb addCompletedHandler:^(id<MTLCommandBuffer> done) { atomic_store(&slot->busy, 0); }];
}
// A buffer of at least length bytes (+1: the caller releases it): the slot's, grown if needed, or a new one without a slot.
static id<MTLBuffer> giPoolBuffer(id<MTLDevice> device, GiPoolSlot *slot, int index, NSUInteger length, MTLResourceOptions options) {
	if (!slot) return [device newBufferWithLength:length options:options];
	id<MTLBuffer> *b = &slot->buffers[index];
	if (!*b || (*b).length < length) {
		[*b release];
		*b = [device newBufferWithLength:length + length / 4 options:options];
	}
	return [*b retain];
}
static void giPoolFree(GiPool *p) {
	for (int i = 0; i < GI_POOL_SLOTS; i++) {
		GiPoolSlot *slot = &p->slot[i];
		// (a completion handler still to run writes busy: wait for it, which a closing scene does at most once)
		for (int wait = 0; atomic_load(&slot->busy) && wait < 20000; wait++) usleep(100);
		for (int k = 0; k < GI_POOL_BUFFERS; k++) [slot->buffers[k] release];
		for (int k = 0; k < GI_POOL_STRUCTURES; k++) {
			[slot->structures[k] release];
			[slot->scratch[k] release];
		}
		memset(slot, 0, sizeof(*slot));
	}
}
// A 64-bit hash of whole 8-byte words (the player's vertex and draw records are multiples of 8 bytes), for telling an
// unchanged model from a changed one: equal inputs always give equal hashes; a changed model gives another with
// overwhelming likelihood (the actor list's reuse rests on it, at odds of one in 2^64; the player structure's compares
// the inputs themselves).
static uint32_t giFloatBits(float v) {
	uint32_t bits;
	memcpy(&bits, &v, 4);
	return bits;
}
static uint64_t giWordsHash(const void *data, size_t bytes, uint64_t h) {
	const uint64_t *w = data;
	for (size_t i = 0; i < bytes / 8; i++) {
		h = (h ^ w[i]) * 0x100000001b3ull;
		h ^= h >> 29;
	}
	return h;
}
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
	bool measure, bounds;
	GiPool pool;
	// The player's model alone (giPlayerAddToActors into an empty list): its records' hash this frame, and the last frame
	// built from such a list, kept with its pool slot so a frame with the same records over the same terrain scene and
	// camera offset takes the same structures instead of building them again.
	uint32_t playerOnly;
	uint32_t playerFirst, playerDraws; // the player's records this frame (GiActorFrame.playerFirst)
	uint64_t playerHash, cacheHash;
	simd_float4 feet[2]; // giPlayerAddToActors' footprint box (camera-relative; feet[0].w 1 when set), after the draw arguments
	simd_float4 lamps[GI_ACTOR_LAMP_SLOTS * GI_ACTOR_LAMPS]; // giActorsSetLamps, after the footprint box
	uint64_t lampHash, cacheLampHash;
	GiActorFrame cache;
	GiPoolSlot *cacheSlot;
	id<MTLAccelerationStructure> cacheTerrain; // (retained, with its leaves: neither can be freed and replaced at the same
	NSArray *cacheLeaves;                       // address while cached)
	uint64_t cacheSerial;
	simd_float3 cacheGrid;
	float cacheSide;
};
GiActors *giActorsNew(id<MTLDevice> device) {
	GiActors *actors = calloc(1, sizeof(*actors));
	if (actors) actors->device = [device retain];
	return actors;
}
void giActorsMeasure(GiActors *a, bool enabled) {
	if (a) a->measure = enabled;
}
void giActorsWantBounds(GiActors *a, bool enabled) {
	if (a) a->bounds = enabled;
}
// The box around the vertices of every draw but the player's, moved by cameraToGrid; unbounded if a draw's vertices live in
// memory the CPU cannot read. (Read before the frame's copy is encoded: the game wrote them on the CPU for this frame.)
static void giActorsBounds(const GiActors *a, simd_float3 cameraToGrid, GiActorFrame *f) {
	simd_float3 lo = INFINITY, hi = -INFINITY;
	bool any = false;
	for (uint32_t i = 0; i < a->count; i++) {
		if (i - a->playerFirst < a->playerDraws) continue;
		const GiActorInput *d = &a->input[i];
		if (d->buffer.storageMode != MTLStorageModeShared) {
			f->boundsLo = (simd_float4){-1e6f, -1e6f, -1e6f, 1}; // (finite: the shaders compile with fast math)
			f->boundsHi = (simd_float4){1e6f, 1e6f, 1e6f, 0};
			return;
		}
		const uint8_t *v = (const uint8_t *)d->buffer.contents + d->source;
		for (uint32_t k = 0; k < 4 * d->quads; k++, v += d->stride) {
			simd_float3 p;
			memcpy(&p, v, 12);
			lo = simd_min(lo, p);
			hi = simd_max(hi, p);
		}
		any = true;
	}
	lo += cameraToGrid;
	hi += cameraToGrid;
	f->boundsLo = (simd_float4){lo.x, lo.y, lo.z, any ? 1 : 0};
	f->boundsHi = (simd_float4){hi.x, hi.y, hi.z, 0};
}
void giActorsClear(GiActors *a) {
	if (!a) return;
	for (uint32_t i = 0; i < a->count; i++) {
		[a->input[i].buffer release];
		[a->input[i].skin release];
	}
	a->count = a->bytes = a->quads = a->largest = 0;
	a->playerOnly = a->playerFirst = a->playerDraws = 0;
	a->feet[0] = a->feet[1] = (simd_float4){0};
	memset(a->lamps, 0, sizeof(a->lamps));
	a->lampHash = 0;
}
void giActorsSetLamps(GiActors *a, const simd_float4 *lamps) {
	if (!a) return;
	memcpy(a->lamps, lamps, sizeof(a->lamps));
	a->lampHash = giWordsHash(a->lamps, sizeof(a->lamps), 0xcbf29ce484222325ull);
}
static void giActorsDropCache(GiActors *a, id<MTLCommandBuffer> cb) {
	giActorsReleaseFrame(&a->cache);
	giPoolRelease(a->cacheSlot, cb); // (cb: after the last frame that read it, as frames complete in order)
	a->cacheSlot = NULL;
	a->cacheHash = 0;
	[a->cacheTerrain release];
	[a->cacheLeaves release];
	a->cacheTerrain = nil;
	a->cacheLeaves = nil;
}
void giActorsFree(GiActors *a) {
	if (!a) return;
	giActorsClear(a);
	giActorsDropCache(a, nil);
	giPoolFree(&a->pool);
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
// Built from scratch into the slot's structure and scratch (index), grown when this one needs more, or into new ones.
static id<MTLAccelerationStructure> actorBuildStructure(id<MTLDevice> device, id<MTLCommandBuffer> cb,
                                                        MTLAccelerationStructureDescriptor *desc, NSString *label, uint32_t *bytes,
                                                        GiPoolSlot *slot, int index) {
	MTLAccelerationStructureSizes sizes = [device accelerationStructureSizesWithDescriptor:desc];
	NSUInteger scratchBytes = MAX(256, sizes.buildScratchBufferSize);
	id<MTLAccelerationStructure> result;
	id<MTLBuffer> scratch;
	if (slot) {
		if (!slot->structures[index] || slot->structures[index].size < sizes.accelerationStructureSize) {
			[slot->structures[index] release];
			slot->structures[index] = [device newAccelerationStructureWithSize:sizes.accelerationStructureSize + sizes.accelerationStructureSize / 4];
		}
		if (!slot->scratch[index] || slot->scratch[index].length < scratchBytes) {
			[slot->scratch[index] release];
			slot->scratch[index] = [device newBufferWithLength:scratchBytes + scratchBytes / 4 options:MTLResourceStorageModePrivate];
		}
		result = [slot->structures[index] retain];
		scratch = [slot->scratch[index] retain];
	} else {
		result = [device newAccelerationStructureWithSize:sizes.accelerationStructureSize];
		scratch = [device newBufferWithLength:scratchBytes options:MTLResourceStorageModePrivate];
	}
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
static bool giActorsBuildInto(GiActors *a, GiScene *terrain, id<MTLCommandBuffer> cb, simd_float3 cameraToGrid, GiActorFrame *f,
                              GiPoolSlot *slot);
static void giActorsRetainFrame(GiActorFrame *to, const GiActorFrame *from) {
	*to = *from;
	[to->leaf retain];
	[to->scene retain];
	[to->vertices retain];
	[to->arguments retain];
	[to->textures retain];
}
bool giActorsBuild(GiActors *a, GiScene *terrain, id<MTLCommandBuffer> cb, simd_float3 cameraToGrid, GiActorFrame *f) {
	if (!a || !a->count || !terrain || !terrain->scene || !cb) return false;
	// The player's model alone, the same records as last frame, over the same terrain scene and camera offset: the same
	// structures, untouched since (nothing builds into a cached slot).
	// (Not over swaying plants: their posed leaves change every frame.)
	bool alone = a->playerOnly == a->count && !terrain->windSources.count;
	float side = terrain->params.info[0];
	if (alone && a->cache.scene && a->cacheHash == a->playerHash && a->cacheLampHash == a->lampHash && a->cacheTerrain == terrain->scene &&
	    a->cacheLeaves == terrain->leaves && a->cacheSerial == terrain->serial && simd_equal(a->cacheGrid, cameraToGrid) &&
	    a->cacheSide == side) {
		giActorsRetainFrame(f, &a->cache);
		f->buildMicros = 0;
		return true;
	}
	if (a->cacheSlot || a->cache.scene) giActorsDropCache(a, cb);
	GiPoolSlot *slot = giPoolTake(&a->pool);
	bool built = giActorsBuildInto(a, terrain, cb, cameraToGrid, f, slot);
	if (built && alone) {
		giActorsRetainFrame(&a->cache, f);
		a->cacheSlot = slot; // kept busy while cached
		a->cacheHash = a->playerHash;
		a->cacheLampHash = a->lampHash;
		a->cacheTerrain = [terrain->scene retain];
		a->cacheLeaves = [terrain->leaves retain];
		a->cacheSerial = terrain->serial;
		a->cacheGrid = cameraToGrid;
		a->cacheSide = side;
	} else
		giPoolRelease(slot, cb);
	return built;
}
static bool giActorsBuildInto(GiActors *a, GiScene *terrain, id<MTLCommandBuffer> cb, simd_float3 cameraToGrid, GiActorFrame *f,
                              GiPoolSlot *slot) {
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
		f->vertices = giPoolBuffer(a->device, slot, 0, a->bytes, MTLResourceStorageModePrivate);
		// (and after the draws, the player's footprint box: giPlayerAddToActors)
		f->arguments = giPoolBuffer(a->device, slot, 1, 32 + a->count * sizeof(GiActorDraw) + sizeof(a->feet) + sizeof(a->lamps),
		                            MTLResourceStorageModeShared);
		if (!f->vertices || !f->arguments) goto failure;
		simd_uint4 *header = f->arguments.contents;
		*header = (simd_uint4){(uint32_t)terrain->leaves.count, a->count, a->playerFirst, a->playerDraws};
		simd_float4 *grid = (simd_float4 *)(header + 1);
		*grid = (simd_float4){cameraToGrid.x, cameraToGrid.y, cameraToGrid.z, terrain->params.info[0]};
		GiActorDraw *args = (GiActorDraw *)(grid + 1);
		memcpy(args + a->count, a->feet, sizeof(a->feet));
		memcpy((uint8_t *)(args + a->count) + sizeof(a->feet), a->lamps, sizeof(a->lamps));
		NSMutableArray *geometry = [NSMutableArray arrayWithCapacity:a->count];
		NSMutableOrderedSet *textures = [NSMutableOrderedSet orderedSetWithCapacity:a->count];
		id<MTLBlitCommandEncoder> copy = giOtherBlit(cb);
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
		f->leaf = actorBuildStructure(a->device, cb, primitive, @"GI skinned entity triangles", allocation, slot, 0);
		if (!f->leaf) goto failure;
		size_t statics = terrain->leaves.count;
		id<MTLBuffer> descriptors = giPoolBuffer(a->device, slot, 2, (statics + 1) * sizeof(MTLAccelerationStructureInstanceDescriptor),
		                                         MTLResourceStorageModeShared);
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
		f->scene = actorBuildStructure(a->device, cb, desc, @"GI terrain and entity instances", allocation, slot, 1);
		if (allocation) {
			// Include both AS scratch buffers, the descriptor staging and reusable index allocation.
			*allocation += (uint32_t)(f->vertices.allocatedSize + f->arguments.allocatedSize + descriptors.allocatedSize + a->indices.allocatedSize);
			f->buildMicros = (uint32_t)((clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start)/1000);
		}
		[descriptors release];
		if (!f->scene) goto failure;
		f->draws = a->count;
		f->quads = a->quads;
		f->playerFirst = a->playerFirst;
		f->playerDraws = a->playerDraws;
		if (a->bounds) giActorsBounds(a, cameraToGrid, f);
		return true;
	failure:
		giActorsReleaseFrame(f);
		return false;
	}
}

struct GiPlayer {
	id<MTLDevice> device;
	id<MTLBuffer> indices;
	id<MTLTexture> grey; // stands in for a draw whose texture Java could not find (texture 0)
	void *vertices;
	GiPlayerDrawInput draws[GI_PLAYER_DRAWS];
	uint32_t quads, count;
	GiPool pool;
	// The last structure built, kept with its pool slot: a frame whose model (vertices and draws) is the same takes it
	// instead of building it again, with this frame's camera offset in a fresh argument buffer if that moved.
	GiPlayerFrame cache;
	GiPoolSlot *cacheSlot;
	uint64_t cacheHash;
	void *cacheVertices; // the inputs it was built from, compared word by word before a reuse
	GiPlayerDrawInput cacheDraws[GI_PLAYER_DRAWS];
	uint32_t cacheQuads, cacheCount;
	simd_float3 cacheGrid;
	float cacheSide;
};
GiPlayer *giPlayerNew(id<MTLDevice> device) {
	GiPlayer *p = calloc(1, sizeof(*p));
	if (p) p->device = [device retain];
	return p;
}
void giPlayerClear(GiPlayer *p) {
	if (!p) return;
	for (uint32_t i = 0; i < p->count; i++)
		if (p->draws[i].texture) [(id<MTLTexture>)(uintptr_t)p->draws[i].texture release];
	free(p->vertices);
	p->vertices = NULL;
	p->quads = p->count = 0;
}
static void giPlayerDropCache(GiPlayer *p, id<MTLCommandBuffer> cb) {
	giPlayerReleaseFrame(&p->cache);
	giPoolRelease(p->cacheSlot, cb);
	p->cacheSlot = NULL;
	free(p->cacheVertices);
	p->cacheVertices = NULL;
	p->cacheQuads = p->cacheCount = 0;
}
void giPlayerFree(GiPlayer *p) {
	if (!p) return;
	giPlayerClear(p);
	giPlayerDropCache(p, nil);
	giPoolFree(&p->pool);
	[p->indices release];
	[p->grey release];
	[p->device release];
	free(p);
}
uint32_t giPlayerQuads(GiPlayer *p) {
	return p ? p->quads : 0;
}
bool giPlayerBox(GiPlayer *p, simd_float3 *lo, simd_float3 *hi, uint64_t *hash) {
	if (!p || !p->count) return false;
	simd_float3 a = simd_make_float3(INFINITY), b = simd_make_float3(-INFINITY);
	for (uint32_t i = 0; i < p->quads * 4; i++) {
		const float *v = (const float *)((const uint8_t *)p->vertices + (size_t)i * GI_PLAYER_STRIDE);
		simd_float3 at = {v[0], v[1], v[2]};
		a = simd_min(a, at);
		b = simd_max(b, at);
	}
	*lo = a;
	*hi = b;
	*hash = giWordsHash(p->draws, p->count * sizeof(*p->draws), giWordsHash(p->vertices, (size_t)p->quads * 4 * GI_PLAYER_STRIDE, 0xcbf29ce484222325ull));
	return true;
}
int giPlayerSet(GiPlayer *p, const void *vertices, uint32_t quads, const GiPlayerDrawInput *draws, uint32_t count) {
	if (!p) return 0;
	giPlayerClear(p);
	if (!vertices || !draws || !quads || quads > GI_PLAYER_QUADS || !count || count > GI_PLAYER_DRAWS) return 0;
	for (uint32_t i = 0; i < count; i++) {
		const GiPlayerDrawInput *d = &draws[i];
		if (!d->quads || d->firstQuad > quads || d->quads > quads - d->firstQuad || !(d->cutoff >= 0 && d->cutoff <= 1))
			return 0;
	}
	size_t bytes = (size_t)quads * 4 * GI_PLAYER_STRIDE;
	p->vertices = malloc(bytes);
	if (!p->vertices) return 0;
	memcpy(p->vertices, vertices, bytes);
	memcpy(p->draws, draws, count * sizeof(*draws));
	for (uint32_t i = 0; i < count; i++)
		if (p->draws[i].texture) [(id<MTLTexture>)(uintptr_t)p->draws[i].texture retain];
	p->quads = quads;
	p->count = count;
	return 1;
}
static id<MTLTexture> giPlayerGrey(GiPlayer *p) {
	if (!p->grey) {
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
		                                                                              width:1 height:1 mipmapped:NO];
		td.storageMode = MTLStorageModeShared;
		td.usage = MTLTextureUsageShaderRead;
		p->grey = [p->device newTextureWithDescriptor:td];
		const uint8_t mid[4] = {128, 128, 128, 255};
		[p->grey replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:mid bytesPerRow:4];
	}
	return p->grey;
}
static bool giPlayerHeadQuad(const float *quad) {
	for (int k = 0; k < 4; k++) {
		const float *v = quad + k * (GI_PLAYER_STRIDE / 4);
		float y = v[1] + .12f;
		if (v[1] < -.2f || v[0] * v[0] + y * y + v[2] * v[2] > .49f) return false;
	}
	return true;
}
// mcopt.shade.ptgi.test.playerFeet: in first person the game draws no feet, so the ground under them, which the model covers,
// is seen; rays leaving from under the feet pass through the model (gi_entity_cutout). The box: the model's quads within
// GI_FEET_HEIGHT of its lowest point, in x and z widened by GI_FEET_MARGIN, from GI_FEET_BELOW under that point to
// GI_FEET_ABOVE over it (camera-relative).
static const float GI_FEET_HEIGHT = .4f, GI_FEET_MARGIN = .1f, GI_FEET_BELOW = .6f, GI_FEET_ABOVE = .3f;
static bool giPlayerFeet(const uint8_t *quads, uint32_t count, simd_float4 box[2]) {
	const size_t quadBytes = 4 * GI_PLAYER_STRIDE;
	float low = INFINITY;
	for (uint32_t i = 0; i < count * 4; i++) low = fminf(low, ((const float *)(quads + (size_t)i * GI_PLAYER_STRIDE))[1]);
	simd_float2 a = {INFINITY, INFINITY}, b = {-INFINITY, -INFINITY};
	for (uint32_t q = 0; q < count; q++) {
		const float *v = (const float *)(quads + q * quadBytes);
		bool foot = true;
		for (int k = 0; k < 4; k++) foot &= v[k * (GI_PLAYER_STRIDE / 4) + 1] < low + GI_FEET_HEIGHT;
		for (int k = 0; k < 4 && foot; k++) {
			const float *c = v + k * (GI_PLAYER_STRIDE / 4);
			a = simd_min(a, (simd_float2){c[0], c[2]});
			b = simd_max(b, (simd_float2){c[0], c[2]});
		}
	}
	if (!(a.x <= b.x)) return false;
	box[0] = (simd_float4){a.x - GI_FEET_MARGIN, low - GI_FEET_BELOW, a.y - GI_FEET_MARGIN, 1};
	box[1] = (simd_float4){b.x + GI_FEET_MARGIN, low + GI_FEET_ABOVE, b.y + GI_FEET_MARGIN, 0};
	return true;
}
uint32_t giPlayerAddToActors(GiPlayer *p, GiActors *a, bool firstPerson, bool skipTapped, bool feet) {
	if (!p || !a || !p->count) return 0;
	@autoreleasepool {
		id<MTLBuffer> copy = [p->device newBufferWithLength:(NSUInteger)p->quads * 4 * GI_PLAYER_STRIDE
		                                             options:MTLResourceStorageModeShared];
		if (!copy) return 0;
		uint8_t *out = copy.contents;
		const uint8_t *in = p->vertices;
		const size_t quadBytes = 4 * GI_PLAYER_STRIDE;
		uint32_t written = 0, recorded = 0;
		bool alone = a->count == 0;
		uint32_t before = a->count;
		uint64_t hash = 0xcbf29ce484222325ull ^ (firstPerson ? 1 : 0) ^ (skipTapped ? 2 : 0);
		for (uint32_t i = 0; i < p->count; i++) {
			const GiPlayerDrawInput *d = &p->draws[i];
			if (skipTapped && (d->flags & 1u)) continue;
			uint32_t first = written;
			for (uint32_t q = d->firstQuad; q < d->firstQuad + d->quads; q++) {
				if (firstPerson && giPlayerHeadQuad((const float *)(in + q * quadBytes))) continue;
				memcpy(out + written++ * quadBytes, in + q * quadBytes, quadBytes);
			}
			if (written == first) continue;
			id<MTLTexture> skin = d->texture ? (id<MTLTexture>)(uintptr_t)d->texture : giPlayerGrey(p);
			if (skin && giActorsRecord(a, copy, first * quadBytes, written - first, GI_PLAYER_STRIDE, 12, 20, skin, d->cutoff)) {
				recorded += written - first;
				uint64_t record[3] = {(uint64_t)(uintptr_t)skin, ((uint64_t)first << 32) | (written - first), (uint64_t)giFloatBits(d->cutoff)};
				hash = giWordsHash(record, sizeof(record), hash);
			}
		}
		// The list holds the player's model alone: the actor frame may be the last one's if these records are the same.
		a->playerOnly = alone ? a->count : 0;
		a->playerFirst = before;
		a->playerDraws = a->count - before;
		a->playerHash = giWordsHash(out, written * quadBytes, hash);
		if (feet && firstPerson && written && giPlayerFeet(out, written, a->feet)) a->playerHash = giWordsHash(a->feet, sizeof(a->feet), a->playerHash);
		[copy release];
		return recorded;
	}
}
void giPlayerReleaseFrame(GiPlayerFrame *f) {
	[f->structure release];
	[f->vertices release];
	[f->arguments release];
	[f->textures release];
	memset(f, 0, sizeof(*f));
}
static bool giPlayerBuildInto(GiPlayer *p, id<MTLCommandBuffer> cb, simd_float3 cameraToGrid, float side, bool measure,
                              GiPlayerFrame *f, GiPoolSlot *slot);
bool giPlayerBuild(GiPlayer *p, id<MTLCommandBuffer> cb, simd_float3 cameraToGrid, float side, bool measure,
                   GiPlayerFrame *f) {
	if (!p || !p->count || !cb) return false;
	// The same model as the cached structure's (camera-relative vertices and draws, word for word): that structure. Only
	// the argument buffer carries the camera offset; if the offset moved, a copy with the new one.
	size_t vertexBytes = (size_t)p->quads * 4 * GI_PLAYER_STRIDE;
	if (p->cache.structure && p->cacheQuads == p->quads && p->cacheCount == p->count && p->cacheSide == side &&
	    !memcmp(p->cacheDraws, p->draws, p->count * sizeof(*p->draws)) && !memcmp(p->cacheVertices, p->vertices, vertexBytes)) {
		if (!simd_equal(p->cacheGrid, cameraToGrid)) {
			id<MTLBuffer> moved = [p->device newBufferWithBytes:p->cache.arguments.contents length:p->cache.arguments.length
			                                            options:MTLResourceStorageModeShared];
			if (moved) {
				*(simd_float4 *)((simd_uint4 *)moved.contents + 1) = (simd_float4){cameraToGrid.x, cameraToGrid.y, cameraToGrid.z, side};
				[p->cache.arguments release];
				p->cache.arguments = moved;
				p->cacheGrid = cameraToGrid;
			}
		}
		if (simd_equal(p->cacheGrid, cameraToGrid)) {
			*f = p->cache;
			[f->structure retain];
			[f->vertices retain];
			[f->arguments retain];
			[f->textures retain];
			f->buildMicros = 0;
			return true;
		}
	}
	if (p->cache.structure || p->cacheSlot) giPlayerDropCache(p, cb);
	GiPoolSlot *slot = giPoolTake(&p->pool);
	bool built = giPlayerBuildInto(p, cb, cameraToGrid, side, measure, f, slot);
	void *copy = built ? malloc(vertexBytes) : NULL;
	if (copy) {
		memcpy(copy, p->vertices, vertexBytes);
		p->cache = *f;
		[p->cache.structure retain];
		[p->cache.vertices retain];
		[p->cache.arguments retain];
		[p->cache.textures retain];
		p->cacheSlot = slot; // kept busy while cached: nothing builds into it
		p->cacheVertices = copy;
		memcpy(p->cacheDraws, p->draws, p->count * sizeof(*p->draws));
		p->cacheQuads = p->quads;
		p->cacheCount = p->count;
		p->cacheGrid = cameraToGrid;
		p->cacheSide = side;
	} else
		giPoolRelease(slot, cb);
	return built;
}
static bool giPlayerBuildInto(GiPlayer *p, id<MTLCommandBuffer> cb, simd_float3 cameraToGrid, float side, bool measure,
                              GiPlayerFrame *f, GiPoolSlot *slot) {
	@autoreleasepool {
		uint64_t start = measure ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
		uint32_t largest = 0;
		for (uint32_t i = 0; i < p->count; i++) largest = MAX(largest, p->draws[i].quads);
		size_t indexBytes = largest * 6ull * sizeof(uint32_t);
		if (p->indices.length < indexBytes) {
			id<MTLBuffer> indices = [p->device newBufferWithLength:indexBytes options:MTLResourceStorageModeShared];
			if (!indices) return false;
			uint32_t *out = indices.contents;
			const uint32_t corners[] = {0, 1, 2, 2, 3, 0};
			for (uint32_t i = 0; i < largest * 6; i++) out[i] = 4 * (i / 6) + corners[i % 6];
			[p->indices release];
			p->indices = indices;
		}
		// Shared memory written once by the CPU (a slot the GPU is done with): the command buffer keeps both alive until it is.
		NSUInteger vertexBytes = (NSUInteger)p->quads * 4 * GI_PLAYER_STRIDE;
		f->vertices = giPoolBuffer(p->device, slot, 0, vertexBytes, MTLResourceStorageModeShared);
		f->arguments = giPoolBuffer(p->device, slot, 1, 32 + p->count * sizeof(GiActorDraw), MTLResourceStorageModeShared);
		if (!f->vertices || !f->arguments) goto failure;
		memcpy(f->vertices.contents, p->vertices, vertexBytes);
		simd_uint4 *header = f->arguments.contents;
		*header = (simd_uint4){0, p->count, 0, 0};
		*(simd_float4 *)(header + 1) = (simd_float4){cameraToGrid.x, cameraToGrid.y, cameraToGrid.z, side};
		GiActorDraw *args = (GiActorDraw *)((simd_float4 *)(header + 1) + 1);
		NSMutableArray *geometry = [NSMutableArray arrayWithCapacity:p->count];
		NSMutableOrderedSet *textures = [NSMutableOrderedSet orderedSetWithCapacity:p->count];
		for (uint32_t i = 0; i < p->count; i++) {
			const GiPlayerDrawInput *d = &p->draws[i];
			id<MTLTexture> skin = (id<MTLTexture>)(uintptr_t)d->texture;
			if (!skin) {
				skin = giPlayerGrey(p);
				if (!skin) goto failure;
			}
			uint64_t offset = (uint64_t)d->firstQuad * 4 * GI_PLAYER_STRIDE;
			MTLAccelerationStructureTriangleGeometryDescriptor *g = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
			g.vertexBuffer = f->vertices;
			g.vertexBufferOffset = offset;
			g.vertexStride = GI_PLAYER_STRIDE;
			g.vertexFormat = MTLAttributeFormatFloat3;
			g.indexBuffer = p->indices;
			g.indexType = MTLIndexTypeUInt32;
			g.triangleCount = 2 * d->quads;
			g.opaque = NO;
			[geometry addObject:g];
			[textures addObject:skin];
			bool srgb = skin.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB || skin.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;
			args[i] = (GiActorDraw){f->vertices.gpuAddress + offset, skin.gpuResourceID._impl, GI_PLAYER_STRIDE,
			                        12u | (srgb ? 0x80000000u : 0), 20, d->cutoff};
		}
		f->textures = [textures.array copy];
		MTLPrimitiveAccelerationStructureDescriptor *primitive = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
		primitive.geometryDescriptors = geometry;
		primitive.usage = MTLAccelerationStructureUsagePreferFastBuild;
		uint32_t bytes = 0;
		f->structure = actorBuildStructure(p->device, cb, primitive, @"GI player model for reflections", &bytes, slot, 0);
		if (!f->structure) goto failure;
		f->draws = p->count;
		f->quads = p->quads;
		if (measure) {
			f->allocatedBytes = bytes + (uint32_t)(f->vertices.allocatedSize + f->arguments.allocatedSize + p->indices.allocatedSize);
			f->buildMicros = (uint32_t)((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1000);
		}
		return true;
	failure:
		giPlayerReleaseFrame(f);
		return false;
	}
}
