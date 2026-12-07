// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#import "mcfargi.h"
#import <Foundation/Foundation.h>
#include <stdatomic.h>
void mc_gi_time_job(id<MTLCommandBuffer> job); // mcgitiming.h: distant builds count as scene upkeep

struct GiFarState {
	id<MTLDevice> device;
	id<MTLCommandQueue> queue;
	dispatch_queue_t worker;
	atomic_int building;
	GiFarScene active, pending;
	unsigned published;
	NSData *activeCells, *pendingCells; // the submitted columns behind each scene, for the GI test capture
};

typedef struct {
	uint16_t x, z;
	int16_t top, bottom;
	uint8_t face;
	uint16_t width, depth;
} FarQuad;
typedef struct {
	__fp16 x, y, z, pad;
} FarVertex;
_Static_assert(sizeof(GiFarCell) == 68 && sizeof(FarVertex) == 8, "far surface ABI");

typedef struct {
	FarQuad *quads;
	size_t count, capacity;
} FarMesh;

static int farAppend(FarMesh *m, FarQuad q) {
	if (m->count == m->capacity) {
		size_t capacity = MAX(256, m->capacity + m->capacity / 2);
		FarQuad *expanded = realloc(m->quads, capacity * sizeof(*expanded));
		if (!expanded)
			return -1;
		m->capacity = capacity;
		m->quads = expanded;
	}
	int index = (int)m->count++;
	m->quads[index] = q;
	return index;
}
static void farVertices(FarVertex *v, FarQuad q) {
	float x = q.x, z = q.z, y = q.top, x1 = x + q.width, z1 = z + q.depth;
	FarVertex p[4];
	if (q.face == 3) {
		p[0] = (FarVertex){x, y, z};
		p[1] = (FarVertex){x, y, z1};
		p[2] = (FarVertex){x1, y, z1};
		p[3] = (FarVertex){x1, y, z};
	} else if (q.face < 2) {
		x += q.face == 1;
		p[0] = (FarVertex){x, y, z};
		p[1] = (FarVertex){x, q.bottom, z};
		p[2] = (FarVertex){x, q.bottom, z1};
		p[3] = (FarVertex){x, y, z1};
	} else {
		z += q.face == 5;
		p[0] = (FarVertex){x, y, z};
		p[1] = (FarVertex){x1, y, z};
		p[2] = (FarVertex){x1, q.bottom, z};
		p[3] = (FarVertex){x, q.bottom, z};
	}
	v[0] = p[0];
	v[1] = p[1];
	v[2] = p[2];
	v[3] = p[0];
	v[4] = p[2];
	v[5] = p[3];
}
static bool farTops(const int16_t *heights, int width, FarMesh *mesh) {
	int previous[512];
	for (int x = 0; x < width; x++)
		previous[x] = -1;
	for (int z = 0; z < width; z++) {
		const int16_t *row = heights + (size_t)z * width;
		for (int x = 0; x < width;) {
			int top = row[x], end = x + 1;
			if (top == INT16_MIN) {
				x++;
				continue;
			}
			while (end < width && row[end] == top)
				end++;
			int widthX = end - x, id = previous[x];
			if (id >= 0 && mesh->quads[id].top == top && mesh->quads[id].width == widthX &&
				mesh->quads[id].z + mesh->quads[id].depth == z) {
				mesh->quads[id].depth++;
			} else {
				id = farAppend(mesh, (FarQuad){x, z, top, top, 3, widthX, 1});
				if (id < 0)
					return false;
				previous[x] = id;
			}
			x = end;
		}
	}
	return true;
}
static bool farWalls(const int16_t *heights, const int16_t *bottoms, int width, FarMesh *mesh) {
	const int faces[4] = {0, 1, 4, 5};
	for (int k = 0; k < 4; k++) {
		int face = faces[k];
		bool alongZ = face < 2;
		int neighbor = (face & 1) ? 1 : -1;
		for (int line = 0; line < width; line++) {
			int other = line + neighbor;
			if (other < 0 || other >= width)
				continue;
			int prior = -1;
			for (int t = 0; t < width; t++) {
				int x = alongZ ? line : t, z = alongZ ? t : line, i = x + z * width;
				int top = heights[i], next = heights[i + neighbor * (alongZ ? 1 : width)];
				int bottom = MAX(next, bottoms[i]);
				if (next == INT16_MIN || top <= bottom) {
					prior = -1;
					continue;
				}
				if (prior >= 0 && mesh->quads[prior].top == top && mesh->quads[prior].bottom == bottom) {
					if (alongZ)
						mesh->quads[prior].depth++;
					else
						mesh->quads[prior].width++;
				} else {
					prior = farAppend(mesh, (FarQuad){x, z, top, bottom, face, 1, 1});
					if (prior < 0)
						return false;
				}
			}
		}
	}
	return true;
}
// A two-dimensional Manhattan distance is enough for a soft coverage boundary and a
// bounded denoiser rejection region. Both distances fit in the spare nibbles of flags.
static void farDistance(uint8_t *distance, int side) {
	for (int z = 0; z < side; z++)
		for (int x = 0; x < side; x++) {
			int i = x + side * z;
			if (x > 0)
				distance[i] = MIN(distance[i], distance[i - 1] + 1);
			if (z > 0)
				distance[i] = MIN(distance[i], distance[i - side] + 1);
		}
	for (int z = side - 1; z >= 0; z--)
		for (int x = side - 1; x >= 0; x--) {
			int i = x + side * z;
			if (x + 1 < side)
				distance[i] = MIN(distance[i], distance[i + 1] + 1);
			if (z + 1 < side)
				distance[i] = MIN(distance[i], distance[i + side] + 1);
		}
}
static void farMetadata(GiFarCell *cells, int side, int worldX, int worldZ, const GiFarScene *old, uint8_t *edge,
						uint8_t *edits) {
	const GiFarCell *previous = old->data.contents;
	for (int z = 0; z < side; z++)
		for (int x = 0; x < side; x++) {
			int i = x + z * side, u = x + (worldX - old->worldX) / 2, v = z + (worldZ - old->worldZ) / 2;
			GiFarCell *c = cells + i;
			bool known = (c->flags & 15) == 15;
			edge[i] = known ? MIN(15, MIN(MIN(x + 1, z + 1), MIN(side - x, side - z))) : 0;
			bool changed = true;
			if (previous && u >= 0 && u < old->side && v >= 0 && v < old->side) {
				const GiFarCell *prior = previous + u + v * old->side;
				changed = ((prior->flags ^ c->flags) & 0x0f0f) || memcmp(c, prior, offsetof(GiFarCell, flags)) != 0;
			}
			edits[i] = changed ? 0 : 15;
		}
	farDistance(edge, side);
	farDistance(edits, side);
	for (int i = 0; i < side * side; i++)
		cells[i].flags = (cells[i].flags & 0x0f0fu) | ((uint32_t)edge[i] << 4) | ((uint32_t)edits[i] << 12);
}
static GiFarScene farBuild(GiFarState *s, const GiFarCell *cells, int side, int worldX, int worldZ) {
	if (side < 1 || side > 256 || !cells)
		return (GiFarScene){.failed = 1};
	size_t n = (size_t)side * side;
	GiFarScene result = {.worldX = worldX, .worldZ = worldZ, .side = side};
	int width = side * 2;
	size_t columns = (size_t)width * width;
	int16_t *heights = calloc(columns, sizeof(*heights)), *bottoms = calloc(columns, sizeof(*bottoms));
	uint8_t *edge = malloc(n), *edits = malloc(n);
	FarMesh mesh = {};
	id<MTLBuffer> vertices = nil, scratch = nil;
	if (!heights || !bottoms || !edge || !edits)
		goto fail;
	for (int z = 0; z < width; z++)
		for (int x = 0; x < width; x++) {
			const GiFarCell *cell = &cells[x / 2 + (z / 2) * side];
			int sub = (x & 1) + 2 * (z & 1), offset = x + z * width;
			bool present = (cell->flags & (1u << sub)) != 0;
			int bounds = cell->bounds[sub];
			heights[offset] = present ? (int16_t)bounds : INT16_MIN;
			bottoms[offset] = present ? (int16_t)((uint32_t)bounds >> 16) : INT16_MIN;
		}
	if (!farTops(heights, width, &mesh) || !farWalls(heights, bottoms, width, &mesh))
		goto fail;
	result.quadCount = (int)mesh.count;
	if (!result.quadCount)
		goto done;
	vertices = [s->device newBufferWithLength:result.quadCount * 6ull * sizeof(FarVertex)
									  options:MTLResourceStorageModeShared];
	result.data = [s->device newBufferWithLength:n * sizeof(GiFarCell) + result.quadCount * sizeof(uint32_t)
										 options:MTLResourceStorageModeShared];
	if (!vertices || !result.data)
		goto fail;
	memcpy(result.data.contents, cells, n * sizeof(GiFarCell));
	GiFarCell *packed = result.data.contents;
	farMetadata(packed, side, worldX, worldZ, &s->active, edge, edits);
	uint32_t *face = (uint32_t *)((GiFarCell *)result.data.contents + n);
	for (int i = 0; i < result.quadCount; i++) {
		farVertices((FarVertex *)vertices.contents + i * 6, mesh.quads[i]);
		face[i] = mesh.quads[i].face;
	}
	MTLAccelerationStructureTriangleGeometryDescriptor *g =
		[MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
	g.vertexBuffer = vertices;
	g.vertexStride = sizeof(FarVertex);
	g.vertexFormat = MTLAttributeFormatHalf3;
	g.triangleCount = result.quadCount * 2;
	g.opaque = YES;
	MTLPrimitiveAccelerationStructureDescriptor *d = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
	d.geometryDescriptors = @[ g ];
	MTLAccelerationStructureSizes sizes = [s->device accelerationStructureSizesWithDescriptor:d];
	result.scene = [s->device newAccelerationStructureWithSize:sizes.accelerationStructureSize];
	scratch = [s->device newBufferWithLength:MAX(256, sizes.buildScratchBufferSize)
									 options:MTLResourceStorageModePrivate];
	id<MTLCommandBuffer> cb = [s->queue commandBuffer];
	if (!scratch || !result.scene || !cb)
		goto fail;
	cb.label = @"GI exterior surface acceleration build";
	id<MTLAccelerationStructureCommandEncoder> encoder = [cb accelerationStructureCommandEncoder];
	[encoder buildAccelerationStructure:result.scene descriptor:d scratchBuffer:scratch scratchBufferOffset:0];
	[encoder endEncoding];
	mc_gi_time_job(cb);
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.status == MTLCommandBufferStatusError) {
		fprintf(stderr, "[mcopt] Distant GI build: %s\n", cb.error.localizedDescription.UTF8String);
		goto fail;
	}
	result.buildMs = 1000 * (cb.GPUEndTime - cb.GPUStartTime);
	result.bytes = result.scene.size + result.data.length;
	result.buildGpuBytes = vertices.length + scratch.length;
	result.buildHostBytes = n * (sizeof(GiFarCell) + 2) + mesh.capacity * sizeof(FarQuad) +
	                        columns * 2 * sizeof(int16_t);
	result.buildWorkingBytes = result.buildGpuBytes + result.buildHostBytes;
	result.peakGpuBytes = s->active.bytes + result.bytes + result.buildGpuBytes;
	goto done;
fail:
	result.failed = 1;
	[result.scene release];
	result.scene = nil;
done:
	if (!result.scene) {
		[result.data release];
		result.data = nil;
	}
	[vertices release];
	[scratch release];
	free(edge);
	free(edits);
	free(mesh.quads);
	free(heights);
	free(bottoms);
	return result;
}

static void farDrop(GiFarScene *p) {
	[p->scene release];
	[p->data release];
	memset(p, 0, sizeof(*p));
}
GiFarState *mc_fargi_new(Ctx *ctx) {
	if (!ctx || !mcGiDeviceSupported(ctx->device))
		return NULL;
	GiFarState *s = calloc(1, sizeof(*s));
	if (!s)
		return NULL;
	s->device = [ctx->device retain];
	s->queue = [ctx->device newCommandQueue];
	s->worker = dispatch_queue_create("mcopt.ptgi.exterior", DISPATCH_QUEUE_SERIAL);
	if (!s->worker || !s->queue) {
		mc_fargi_free(s);
		return NULL;
	}
	return s;
}
int mc_fargi_submit(GiFarState *s, int x, int z, int side, const GiFarCell *cells) {
	if (!s || !cells || side < 1 || side > 256 || atomic_load(&s->building))
		return 0;
	NSData *snapshot = [[NSData alloc] initWithBytes:cells length:side * side * sizeof(*cells)];
	if (!snapshot)
		return 0;
	atomic_store(&s->building, 1);
	dispatch_async(s->worker, ^{
	  @autoreleasepool {
		  s->pending = farBuild(s, snapshot.bytes, side, x, z);
		  s->pendingCells = [snapshot retain];
		  atomic_store(&s->building, 2);
	  }
	});
	[snapshot release];
	return 1;
}
int mc_fargi_poll(GiFarState *s) {
	if (!s)
		return 0;
	int state = atomic_load(&s->building);
	if (state == 2) {
		if (s->pending.failed) {
			farDrop(&s->pending);
			[s->pendingCells release];
			s->pendingCells = nil;
			atomic_store(&s->building, 0);
			return (s->active.scene ? 2 : 0) | 8;
		}
		farDrop(&s->active);
		s->active = s->pending;
		memset(&s->pending, 0, sizeof(s->pending));
		[s->activeCells release];
		s->activeCells = s->pendingCells;
		s->pendingCells = nil;
		atomic_store(&s->building, 0);
		s->published++;
		return (s->active.scene ? 2 : 0) | 4;
	}
	return (s->active.scene ? 2 : 0) | state;
}
const GiFarScene *mc_fargi_scene(GiFarState *s) { return s && s->active.scene ? &s->active : NULL; }
NSData *mc_fargi_cells(GiFarState *s) { return mc_fargi_scene(s) ? s->activeCells : nil; }
void mc_fargi_stats(GiFarState *s, double *stats) {
	const GiFarScene *scene = mc_fargi_scene(s);
	stats[0] = scene ? scene->quadCount * 2 : 0;
	stats[1] = scene ? scene->bytes : 0;
	stats[2] = scene ? scene->buildMs : 0;
	stats[3] = scene ? scene->buildWorkingBytes : 0;
	stats[4] = scene ? scene->peakGpuBytes : 0;
	stats[5] = scene ? scene->buildHostBytes : 0;
}
void mc_fargi_free(GiFarState *s) {
	if (!s)
		return;
	if (s->worker) {
		dispatch_sync(s->worker, ^{
					  });
		dispatch_release(s->worker);
	}
	farDrop(&s->pending);
	farDrop(&s->active);
	[s->pendingCells release];
	[s->activeCells release];
	[s->queue release];
	[s->device release];
	free(s);
}
