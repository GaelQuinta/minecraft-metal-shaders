// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Experimental bounded diffuse path-traced GI. Jobs run asynchronously on the device queue, at most one in flight.
#import "mcgi.h"
#include "mcgicells.h"
#include <stdio.h>
static void giChunksFree(GiState *s);
static void giChunksPoll(GiState *s);
static void giChunksCollect(GiState *s);
static void giSceneRelease(GiScene *s) {
	[s->scene release];
	[s->faces release];
	[s->cells release];
	[s->lights release];
	[s->lightBins release];
	[s->lightReferences release];
	[s->portals release];
	[s->mirrorLights release];
	[s->instances release];
	[s->instanceDescriptors release];
	[s->leaves release];
	[s->details release];
	[s->texels release];
	memset(s, 0, sizeof(*s));
}
static void giRecordAbsorber(GiAbsorbers *a, simd_int3 p, int n) {
	if (!a->minimum.w) {
		a->minimum = (simd_int4){p.x,p.y,p.z,1};
		a->maximum.xyz = p+1;
	} else {
		a->minimum.xyz = simd_min(a->minimum.xyz,p);
		a->maximum.xyz = simd_max(a->maximum.xyz,p+1);
	}
	int shift = giAbsorberBrickShift(n), bricks = n >> shift;
	int k = (p.x >> shift) + bricks * ((p.y >> shift) + bricks * (p.z >> shift));
	a->bricks[k>>5] |= 1u << (k & 31);
}
// A whole brick of equal optical density may be integrated as one segment. Compare
// only the transport coefficients; light levels and block-state IDs may vary within it.
static bool giFullMedium(const GiCell *cell) {
	return cell->sky[2] == 1 || (cell->sky[2] == 2 && cell->sky[3] >= 1);
}
static void giUniformAbsorbers(GiAbsorbers *a, GiGrid grid, int n) {
	if (!a->minimum.w) return;
	int width = 1 << giAbsorberBrickShift(n), side = n / width;
	for (int k = 0; k < side * side * side; k++) {
		uint32_t mask = 1u << (k & 31);
		if (!(a->bricks[k >> 5] & mask)) continue;
		int base = width * ((k % side) + n * ((k / side % side) + n * (k / (side * side))));
		const GiCell *first = giGridCell(grid, base);
		bool uniform = giFullMedium(first);
		for (int z = 0; uniform && z < width; z++)
			for (int y = 0; uniform && y < width; y++)
				for (int x = 0; x < width; x++) {
					const GiCell *c = giGridCell(grid, base + x + n * (y + n * z));
					if (!giFullMedium(c) ||
					    memcmp(c->albedo, first->albedo, 3 * sizeof(float))) {
						uniform = false;
						break;
					}
				}
		if (uniform) a->uniform[k >> 5] |= mask;
	}
}
// Fluids occupy the lower part of their cell. A flat top follows each block's
// fluid level; identical neighbors share no geometry or emitting area.
static float giSolidHeight(const GiCell *cell) {
	float kind = cell->albedo[3];
	if (kind == 4) return cell->sky[3];
	return (kind == 1 || kind == -1) ? 1.f : 0.f;
}
static float giExposedArea(float height, float neighbor, int axis, int sign) {
	if (axis == 1) return (sign > 0 ? height < 1 || neighbor == 0 : neighbor < 1) ? 1.f : 0.f;
	return fmaxf(0, height - neighbor);
}
// Sorted by cell for MIS lookup. Surface-light sampling weights cubes by exposed
// area and treats the remaining emitters as point sources.
static id<MTLBuffer> giLightBuffer(id<MTLDevice> device, GiGrid grid, int n, const GiDetail *details, size_t detailCount, uint32_t *count,
                                   uint32_t *areaCount, GiAbsorbers *absorbers) {
	int total = n * n * n;
	size_t capacity = 8;
	GiLight *lights = calloc(capacity, sizeof(*lights));
	if (!lights)
		return nil;
	float sum = 0, areaSum = 0;
	*count = 0;
	*areaCount = 0;
	for (int i = 0; i < total; i++) {
		const GiCell *c = giGridCell(grid, i);
		if (c->sky[2] > 0) {
			giRecordAbsorber(absorbers,(simd_int3){i%n,i/n%n,i/(n*n)},n);
			if (c->sky[2] == 2 || (c->sky[2] == 3 && c->faces[0][3] > 0)) absorbers->maximum.w = 1;
		}
		float weight = c->emission[0] * .2126f + c->emission[1] * .7152f + c->emission[2] * .0722f;
		if (weight <= 0)
			continue;
		int x = i % n, y = (i / n) % n, z = i / (n * n);
		float height = giSolidHeight(c), exposedArea = 0;
		bool authored = c->emission[3] == 2;
		uint32_t mask = 0, sideBases = 0;
		if (height > 0) {
			for (int axis = 0; axis < 3; axis++)
				for (int sign = -1; sign <= 1; sign += 2) {
					int q[3] = {x, y, z};
					q[axis] += sign;
					if (q[axis] >= 0 && q[axis] < n) {
						float neighbor = giSolidHeight(giGridCell(grid, q[0] + n * (q[1] + n * q[2])));
						float area = giExposedArea(height, neighbor, axis, sign);
						if (area > 0) {
							uint32_t face = axis * 2 + (sign > 0);
							if (authored) {
								int id = (int)c->faces[face][3] - 2;
								if (id < 0 || (size_t)id >= detailCount || !details[id].texture.w) continue;
							}
							mask |= 1u << face;
							exposedArea += area;
							if (axis != 1 && neighbor > 0) {
								// Four nibble-sized side offsets in units of 1/9 block.
								uint32_t slot = axis == 0 ? face : face - 2;
								sideBases |= (uint32_t)lroundf(neighbor * 9) << (slot * 4);
							}
						}
					}
				}
			if (!mask)
				continue;
		}
		// Keep the light-selection PDF proportional to calibrated emitted flux.
		// Surface gain 1.5 matches GI_SURFACE_POWER in ptgi_pixel.metal; point sources retain their calibrated power.
		if (height > 0)
			(*areaCount)++;
		float areaWeight = weight * (height > 0 ? 1.5f * exposedArea : 4);
		sum += weight;
		areaSum += areaWeight;
		if (*count == capacity) {
			capacity *= 2;
			void *larger = realloc(lights, capacity * sizeof(*lights));
			if (!larger) {
				free(lights);
				return nil;
			}
			lights = larger;
		}
		lights[(*count)++] = (GiLight){.position = {x + .5f, y + (height > 0 ? height * .5f : .5f), z + .5f, height},
		                               .power = {c->emission[0], c->emission[1], c->emission[2], (float)(sideBases | (authored ? 1u<<16 : 0))},
		                               .distribution = {sum, weight, i, mask},
		                               .areaDistribution = {areaSum, areaWeight, 0, 0}};
	}
	giUniformAbsorbers(absorbers, grid, n);
	for (int i = 0; i < *count; i++) {
		lights[i].distribution.x /= sum;
		lights[i].distribution.y /= sum;
		lights[i].areaDistribution.x /= areaSum;
		lights[i].areaDistribution.y /= areaSum;
	}
	if (*count) {
		lights[*count - 1].distribution.x = 1;
		lights[*count - 1].areaDistribution.x = 1;
	}
	id<MTLBuffer> buffer = [device newBufferWithBytes:lights
	                                           length:MAX(1, *count) * sizeof(*lights)
	                                          options:MTLResourceStorageModeShared];
	free(lights);
	return buffer;
}

// Build this table off the render thread. Each receiver tile has a distribution over occupied emitter bins.
// Tiles span 8 blocks at widths up to 64 and 16 blocks at width 96. The worst case is 512 × 512 bins (4 MiB).
typedef struct {
	double flux, prefix;
	simd_double3 fluxPosition;
	uint32_t count, column, first, cursor;
} GiEmitterBin;
static uint32_t giEmitterTile(const GiLight *light, uint32_t tiles, uint32_t shift) {
	simd_uint3 pos =
	    simd_make_uint3((uint32_t)light->position.x, (uint32_t)light->position.y, (uint32_t)light->position.z) >>
	    shift;
	return pos.x + tiles * (pos.y + tiles * pos.z);
}
static void giBuildLightBins(id<MTLDevice> device, GiScene *scene) {
	if (scene->lightCount < 8) return;
	uint32_t shift = giLightTileShift(scene->params.info[0]), tileSize = 1u << shift;
	uint32_t tiles = scene->params.info[0] >> shift;
	uint32_t volume = tiles * tiles * tiles, columns = 0;
	GiEmitterBin bins[512] = {0};
	GiLight *lights = scene->lights.contents;
	for (uint32_t i=0;i<scene->lightCount;i++) {
		GiEmitterBin *bin = &bins[giEmitterTile(lights + i, tiles, shift)];
		uint32_t previous=bin->count++;
		if (!previous) bin->column=columns++;
		double flux=lights[i].areaDistribution.y;
		bin->flux+=flux;
		bin->fluxPosition+=simd_make_double3(lights[i].position.x,lights[i].position.y,lights[i].position.z)*flux;
	}
	if (columns < 2) return;
	id<MTLBuffer> selections=[device newBufferWithLength:volume*columns*sizeof(GiLightBin) options:MTLResourceStorageModeShared];
	id<MTLBuffer> members=[device newBufferWithLength:scene->lightCount*sizeof(GiLightReference) options:MTLResourceStorageModeShared];
	if (!selections||!members) { [selections release]; [members release]; return; } // The global flux distribution is always valid.
	GiLightReference *refs=members.contents;
	uint32_t first=0;
	uint32_t occupied[512];
	for(uint32_t i=0;i<volume;i++){
		if(!bins[i].count)continue;
		bins[i].first=first;
		first+=bins[i].count;
		occupied[bins[i].column]=i;
	}
	for (uint32_t i=0;i<scene->lightCount;i++) {
		GiEmitterBin *bin = &bins[giEmitterTile(lights + i, tiles, shift)];
		double conditional=lights[i].areaDistribution.y/bin->flux;
		lights[i].areaDistribution.z=conditional;
		lights[i].areaDistribution.w=bin->column;
		bin->prefix+=conditional;
		uint32_t destination=bin->first+bin->cursor++;
		refs[destination]=(GiLightReference){i,bin->cursor==bin->count?1.0:bin->prefix};
	}
	for (uint32_t col=0;col<columns;col++){
		GiEmitterBin *bin=&bins[occupied[col]];
		bin->fluxPosition/=bin->flux;
	}
	for(uint32_t t=0;t<volume;t++){
		simd_double3 center =
		    tileSize * (simd_make_double3(t % tiles, (t / tiles) % tiles, t / (tiles * tiles)) + .5);
		GiLightBin *row=(GiLightBin*)selections.contents+t*columns;
		double total=0;
		for(uint32_t col=0;col<columns;col++){
			GiEmitterBin *bin=&bins[occupied[col]];
			simd_double3 delta=center-bin->fluxPosition;
			double weight = bin->flux / (.25 * tileSize * tileSize + simd_dot(delta, delta));
			row[col]=(GiLightBin){0,(float)weight,bin->first,bin->count};
			total+=weight;
		}
		double cdf=0;
		for(uint32_t col=0;col<columns;col++){
			// A small global proposal keeps even distant, very bright visible paths well represented.
			double probability=.95 * row[col].probability/total + .05*bins[occupied[col]].flux;
			row[col].probability=probability;
			cdf+=probability;
			row[col].cdf=col+1==columns?1.0:cdf;
		}
	}
	scene->binCount=columns;
	scene->lightBins=selections;
	scene->lightReferences=members;
}
GiState *mc_gi_new(Ctx *ctx, char *err, int cap) {
	if (!ctx->device.supportsRaytracing || ![ctx->device supportsFamily:MTLGPUFamilyApple9]) {
		snprintf(err, cap, "Experimental GI requires hardware ray tracing (Apple M3 or newer)");
		return NULL;
	}
	GiState *s = calloc(1, sizeof(*s));
	if (!s) {
		snprintf(err, cap, "Cannot allocate GI scene state");
		return NULL;
	}
	s->ctx = ctx;
	atomic_init(&s->preparing, 0);
	s->prepareQueue = dispatch_queue_create("mcopt.gi.scene-prepare", DISPATCH_QUEUE_SERIAL);
	return s;
}
// Compare immutable CPU snapshots only at publication, never against a half-finished scan.
static GiChanges giSceneChanges(const GiScene *old, const GiScene *next) {
	GiChanges changes = {0};
	int n = next->params.info[0];
	if (!old->cells || old->params.info[0] != n ||
	    memcmp(old->params.worldOrigin, next->params.worldOrigin, sizeof(old->params.worldOrigin)))
		return changes;
	GiGrid a = giGrid(old->cells.contents), b = giGrid(next->cells.contents);
	changes.minimum = (simd_float4){n, n, n, 0};
	for (int i = 0; i < n * n * n; i++)
		if (memcmp(giGridCell(a, i), giGridCell(b, i), sizeof(GiCell))) {
			simd_float3 cell = {i % n, (i / n) % n, i / (n * n)};
			changes.minimum.xyz = simd_min(changes.minimum.xyz, cell);
			changes.maximum.xyz = simd_max(changes.maximum.xyz, cell + 1);
			changes.minimum.w = 1;
		}
	return changes;
}
// 0 busy, 1 published, 2 idle/discarded, -1 failed. Never blocks the render thread.
// An obsolete job must not replace the native scene behind the caller's retained origin/atlas.
int mc_gi_poll_publish(GiState *s, int accept) {
	if (atomic_load(&s->preparing) == 1)
		return 0;
	giChunksCollect(s);
	giChunksPoll(s);
	if (s->failed)
		return -1;
	if (!s->job)
		return 2;
	if (s->job.status == MTLCommandBufferStatusError) {
		fprintf(stderr, "[mcopt] GI GPU failure: %s\n", s->job.error.description.UTF8String);
		s->failed = 1;
		return -1;
	}
	if (s->job.status != MTLCommandBufferStatusCompleted)
		return 0;
	s->gpuMs = (s->job.GPUEndTime - s->job.GPUStartTime) * 1000;
	if (!accept) {
		giSceneRelease(&s->pending);
		[s->job release];
		s->job = nil;
		return 2;
	}
	s->pending.serial = ++s->serial;
	giSceneRelease(&s->current);
	s->current = s->pending;
	memset(&s->pending, 0, sizeof(s->pending));
	[s->job release];
	s->job = nil;
	return 1;
}
static int giIndex(int x, int y, int z, int n) {
	return x + n * (y + n * z);
}
void mc_gi_free(GiState *s) {
	if (!s)
		return;
	if (s->prepareQueue) {
		dispatch_sync(s->prepareQueue, ^{
		              });
		giChunksCollect(s);
		dispatch_release(s->prepareQueue);
	}
	giChunksFree(s);
	giSceneRelease(&s->current);
	giSceneRelease(&s->pending);
	[s->job release];
	[s->details release];
	[s->texels release];
	[s->conductorMaterials release];
	free(s);
}

// Java uses append-only IDs, including across resource reloads. Never overwrite buffers
// referenced by submitted scenes or alpha tests. Old snapshots retain their own buffers.
int mc_gi_details(GiState *s, const GiDetail *details, int count, const uint32_t *texels, int pixels) {
	if (count < 0 || count > 16384 || pixels < 0 || pixels > 4194304)
		return 0;
	GiDetail empty = {0};
	uint32_t white = 0xffffffff;
	id<MTLBuffer> d = [s->ctx->device newBufferWithBytes:count ? details : &empty
	                                              length:MAX(1, count) * sizeof(GiDetail)
	                                             options:MTLResourceStorageModeShared];
	id<MTLBuffer> t = [s->ctx->device newBufferWithBytes:pixels ? texels : &white
	                                              length:MAX(1, pixels) * 4
	                                             options:MTLResourceStorageModeShared];
	if (!d || !t) {
		[d release];
		[t release];
		return 0;
	}
	[s->details release];
	[s->texels release];
	s->details = d;
	s->texels = t;
	[s->conductorMaterials release];
	s->conductorMaterials = nil;
	s->conductorMaterialsReady = false;
	s->materialRevision++;
	return 1;
}

// Section geometry is immutable once submitted. The scene retains its own leaf references,
// so replacing/evicting cached sections never changes geometry used by an in-flight frame.
typedef struct { uint8_t u0, v0, u1, v1; } GiMirrorRect;
typedef struct GiChunk {
	atomic_int refs;
	int x, y, z, boxCount;
	uint32_t opaqueFaces, faceCount;
	GiSectionCells cells;
	GiBox *boxes;
	uint16_t *faces, *portalCorners;
	uint16_t cornerCount;
	bool hasSky, hasDimAir;
	id<MTLAccelerationStructure> scene;
	id<MTLCommandBuffer> job;
	// Written only by the serial scene assembly worker. Geometry and atlas
	// references remain immutable while submitted ray traces are in flight.
	uint64_t conductorRevision;
	simd_int3 conductorMin, conductorMax;
	unsigned conductorNormals;
	bool hasConductor;
	GiMirrorRect *mirrorRects; // 17 integer planes per signed face orientation in this section
	struct GiChunk *next;
} GiChunk;
#include "mcgiportals.h"
static void giChunkFree(GiChunk *c) {
	if (!c || atomic_fetch_sub(&c->refs, 1) != 1)
		return;
	free(c->cells.materials);
	free(c->cells.indices);
	free(c->boxes);
	free(c->faces);
	free(c->portalCorners);
	free(c->mirrorRects);
	[c->scene release];
	[c->job release];
	free(c);
}
static void giChunksFree(GiState *s) {
	GiChunk *c = s->chunks;
	while (c) {
		GiChunk *next = c->next;
		giChunkFree(c);
		c = next;
	}
	s->chunks = NULL;
}
void mc_gi_chunks_clear(GiState *s) {
	giChunksFree(s);
}
static GiChunk *giChunkFind(GiState *s, int x, int y, int z) {
	for (GiChunk *c = s->chunks; c; c = c->next)
		if (c->x == x && c->y == y && c->z == z)
			return c;
	return NULL;
}
void mc_gi_chunks_trim(GiState *s, int x, int y, int z, int side) {
	GiChunk **p = &s->chunks;
	while (*p) {
		GiChunk *c = *p;
		if (c->x < x || c->x >= x + side || c->y < y || c->y >= y + side || c->z < z || c->z >= z + side) {
			*p = c->next;
			giChunkFree(c);
		} else
			p = &c->next;
	}
}
typedef struct {
	simd_float4 *data;
	uint16_t *faces;
	size_t count, capacity;
} GiVertices;
static BOOL giFace(GiVertices *v, simd_float3 min, simd_float3 max, int axis, int sign, int cell) {
	if (v->count + 6 > v->capacity) {
		size_t cap = MAX(1024, v->capacity * 2);
		void *next = realloc(v->data, cap * sizeof(*v->data));
		if (!next)
			return NO;
		v->data = next;
		void *faces = realloc(v->faces, ((cap + 5) / 6) * sizeof(*v->faces));
		if (!faces)
			return NO;
		v->faces = faces;
		v->capacity = cap;
	}
	// Both triangles represent the same axis-aligned block face. Preserve its exact material normal.
	v->faces[v->count / 6] = (uint16_t)(cell | ((2 * axis + (sign > 0)) << 12));
	int u = (axis + 1) % 3, w = (axis + 2) % 3;
	simd_float4 q[4];
	for (int k = 0; k < 4; k++) {
		q[k] = (simd_float4){min.x, min.y, min.z, cell};
		q[k][axis] = sign > 0 ? max[axis] : min[axis];
		q[k][u] = (k == 1 || k == 2) ? max[u] : min[u];
		q[k][w] = k >= 2 ? max[w] : min[w];
	}
	int forward[6] = {0, 1, 2, 0, 2, 3}, backward[6] = {0, 2, 1, 0, 3, 2};
	for (int k = 0; k < 6; k++)
		v->data[v->count++] = q[sign > 0 ? forward[k] : backward[k]];
	return YES;
}
// Returns 1 changed, 2 identical, 0 allocation/build failure. GPU work is queued, never waited on.
int mc_gi_chunk_put(GiState *s, int x, int y, int z, const GiCell *cells, const GiBox *boxes, int boxCount) {
	if (s->failed || boxCount < 0 || boxCount > 4096 * 16)
		return 0;
	GiChunk *old = giChunkFind(s, x, y, z);
	if (old && old->boxCount == boxCount && giSameSection(&old->cells, cells) &&
	    (!boxCount || !memcmp(old->boxes, boxes, boxCount * sizeof(*boxes)))) {
		s->chunkReuses++;
		return 2;
	}
	@autoreleasepool {
		GiChunk *c = calloc(1, sizeof(*c));
		if (!c)
			return 0;
		atomic_init(&c->refs, 1);
		c->x = x;
		c->y = y;
		c->z = z;
		c->boxCount = boxCount;
		c->boxes = boxCount ? malloc(boxCount * sizeof(*boxes)) : NULL;
		if ((boxCount && !c->boxes) || !giPackSection(&c->cells, cells)) {
			giChunkFree(c);
			return 0;
		}
		if (boxCount)
			memcpy(c->boxes, boxes, boxCount * sizeof(*boxes));
		uint16_t corners[4096];
		for (uint32_t id = 0; id < c->cells.count; id++) {
			const GiCell *m = c->cells.materials + id;
			if (m->albedo[3] != 0)
				continue;
			c->hasSky |= m->sky[0] >= 13.5f / 15;
			c->hasDimAir |= m->sky[0] >= .5f / 15 && m->sky[0] < 13.5f / 15;
		}
		GiVertices v = {0};
		BOOL ok = YES;
		for (int i = 0; i < 4096 && ok; i++) {
			if (cells[i].albedo[3] == 0 && cells[i].sky[0] >= 7.5f / 15) {
				unsigned mask = giApertureCorner(cells, i);
				if (mask)
					corners[c->cornerCount++] = (uint16_t)(i | (mask << 12));
			}
			float height = giSolidHeight(&cells[i]);
			if (height <= 0) continue;
			int p[3] = {i % 16, (i / 16) % 16, i / 256};
			simd_float3 min = {p[0], p[1], p[2]}, max = min + (simd_float3){1, height, 1};
			for (int axis = 0; axis < 3 && ok; axis++)
				for (int sign = -1; sign <= 1; sign += 2) {
					int nb[3] = {p[0], p[1], p[2]};
					nb[axis] += sign;
					float neighbor = 0;
					if (nb[axis] >= 0 && nb[axis] < 16)
						neighbor = giSolidHeight(&cells[giIndex(nb[0], nb[1], nb[2], 16)]);
					if (giExposedArea(height, neighbor, axis, sign) <= 0) continue;
					simd_float3 faceMin = min;
					if (axis != 1) faceMin.y += neighbor;
					ok = giFace(&v, faceMin, max, axis, sign, i);
					if (!ok)
						break;
				}
		}
		for (int i = 0; i < boxCount && ok; i++) {
			int cell = (int)boxes[i].minimum.w;
			if (cell < 0 || cell >= 4096) {
				ok = NO;
				break;
			}
			for (int axis = 0; axis < 3 && ok; axis++)
				for (int sign = -1; sign <= 1; sign += 2) {
					ok = giFace(&v, boxes[i].minimum.xyz, boxes[i].maximum.xyz, axis, sign, cell);
					if (!ok)
						break;
				}
		}
		c->opaqueFaces = (uint32_t)(v.count / 6);
		// Leaves are a separate non-opaque geometry. Solid triangles retain the hardware
		// fast path; only cutout triangles invoke an intersection function.
		for (int i = 0; i < 4096 && ok; i++)
			if (cells[i].albedo[3] == 3) {
				int p[3] = {i % 16, (i / 16) % 16, i / 256};
				simd_float3 min = {p[0], p[1], p[2]}, max = min + 1;
				for (int axis = 0; axis < 3 && ok; axis++)
					for (int sign = -1; sign <= 1; sign += 2) {
						int nb[3] = {p[0], p[1], p[2]};
						nb[axis] += sign;
						if (nb[axis] >= 0 && nb[axis] < 16) {
							float a = cells[giIndex(nb[0], nb[1], nb[2], 16)].albedo[3];
							if (a == 1 || a == -1)
								continue;
						}
						ok = giFace(&v, min, max, axis, sign, i);
						if (!ok)
							break;
					}
			}
		if (c->cornerCount) {
			c->portalCorners = malloc(c->cornerCount * sizeof(*corners));
			if (c->portalCorners)
				memcpy(c->portalCorners, corners, c->cornerCount * sizeof(*corners));
			else
				c->cornerCount = 0;
		}
		c->faces = v.faces;
		c->faceCount = (uint32_t)(v.count / 6);
		if (!ok) {
			free(v.data);
			giChunkFree(c);
			return 0;
		}
		if (v.count) {
			id<MTLDevice> d = s->ctx->device;
			id<MTLBuffer> vertices = [[d newBufferWithBytes:v.data
			                                         length:v.count * sizeof(*v.data)
			                                        options:MTLResourceStorageModeShared] autorelease];
			if (!vertices) {
				free(v.data);
				giChunkFree(c);
				return 0;
			}
			MTLAccelerationStructureTriangleGeometryDescriptor *g =
			    [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
			g.vertexBuffer = vertices;
			g.vertexStride = 16;
			g.vertexFormat = MTLAttributeFormatFloat3;
			g.triangleCount = c->opaqueFaces * 2;
			g.opaque = YES;
			NSMutableArray *geometries = [NSMutableArray array];
			if (g.triangleCount)
				[geometries addObject:g];
			id<MTLBuffer> cutout = nil;
			size_t cutCount = (v.count - (c->opaqueFaces * 6)) / 3;
			if (cutCount) {
				cutout = [d newBufferWithLength:cutCount * sizeof(GiCutout) options:MTLResourceStorageModeShared];
				if (!cutout) {
					free(v.data);
					giChunkFree(c);
					return 0;
				}
				GiCutout *data = cutout.contents;
				const GiDetail *detail = s->details.contents;
				for (size_t t = 0; t < cutCount; t++) {
					simd_float4 *a = v.data + (c->opaqueFaces * 6) + t * 3;
					int cell = a[0].w;
					simd_float3 normal = simd_cross(a[1].xyz - a[0].xyz, a[2].xyz - a[0].xyz);
					int axis = fabsf(normal.x) > .5   ? 0
					           : fabsf(normal.y) > .5 ? 1
					                                  : 2,
					    face = axis * 2 + (normal[axis] > 0);
					int id = (int)cells[cell].faces[face][3] - 2;
					if (id < 0 || id >= s->details.length / sizeof(GiDetail)) {
						[cutout release];
						free(v.data);
						giChunkFree(c);
						return 0;
					}
					GiDetail m = detail[id];
					data[t].offset = m.texture.x;
					data[t].width = m.texture.y;
					data[t].height = m.texture.z;
					for (int k = 0; k < 3; k++) {
						simd_float4 p = {a[k].x - cell % 16, a[k].y - (cell / 16) % 16, a[k].z - cell / 256, 1};
						data[t].uv[k] = (simd_float2){simd_dot(m.u, p), simd_dot(m.v, p)};
					}
				}
				MTLAccelerationStructureTriangleGeometryDescriptor *a =
				    [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
				a.vertexBuffer = vertices;
				a.vertexBufferOffset = c->opaqueFaces * 6 * 16;
				a.vertexStride = 16;
				a.vertexFormat = MTLAttributeFormatFloat3;
				a.triangleCount = cutCount;
				a.opaque = NO;
				a.primitiveDataBuffer = cutout;
				a.primitiveDataElementSize = sizeof(GiCutout);
				a.primitiveDataStride = sizeof(GiCutout);
				[geometries addObject:a];
			}
			MTLPrimitiveAccelerationStructureDescriptor *desc =
			    [MTLPrimitiveAccelerationStructureDescriptor descriptor];
			desc.geometryDescriptors = geometries;
			MTLAccelerationStructureSizes sizes = [d accelerationStructureSizesWithDescriptor:desc];
			c->scene = [d newAccelerationStructureWithSize:sizes.accelerationStructureSize];
			id<MTLBuffer> scratch = [d newBufferWithLength:MAX(256, sizes.buildScratchBufferSize)
			                                       options:MTLResourceStorageModePrivate];
			c->job = [[s->ctx->queue commandBuffer] retain];
			if (!vertices || !c->scene || !scratch || !c->job) {
				[cutout release];
				[scratch release];
				free(v.data);
				giChunkFree(c);
				return 0;
			}
			c->job.label = @"GI changed section build";
			id<MTLAccelerationStructureCommandEncoder> b = [c->job accelerationStructureCommandEncoder];
			[b buildAccelerationStructure:c->scene descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
			[b endEncoding];
			[c->job commit];
			[cutout release];
			[scratch release];
		}
		free(v.data);
		GiChunk **link = &s->chunks;
		while (*link && *link != old)
			link = &(*link)->next;
		c->next = old ? old->next : NULL;
		*link = c;
		giChunkFree(old);
		s->chunkBuilds++;
		return 1;
	}
}
// Assemble only metadata and immutable shading buffers. Unchanged section acceleration
// structures are reused, including after the camera crosses a section boundary.
#include "mcgiconductors.h"
static int giChunksAssemble(GiState *s, const GiParams *params, GiChunk **selected, int count) {
	@autoreleasepool {
		int n = params->info[0], total = n * n * n;
		size_t faceCount = 0, materialCount = 0;
		NSMutableArray *leaves = [NSMutableArray array];
		for (int i = 0; i < count; i++) {
			materialCount += selected[i]->cells.count;
			if (selected[i]->scene) {
				[leaves addObject:selected[i]->scene];
				faceCount += selected[i]->faceCount;
			}
		}
		id<MTLDevice> d = s->ctx->device;
		GiScene next = {0};
		next.params = *params;
		next.leaves = [leaves copy];
		next.details = [s->details retain];
		if (!s->conductorMaterialsReady) {
			s->conductorMaterials = [giConductorMaterials(s->details, s->texels) retain];
			s->conductorMaterialsReady = true;
		}
		NSData *relayMaterials = s->conductorMaterials;
		bool hasConductor = false;
		GiMirrorRect mirrorRects[6][97]={0};
		simd_int3 relayLow = {127, 127, 127}, relayHigh = {0};
		unsigned relayNormals = 0;
		next.texels = [s->texels retain];
		next.faces = [d newBufferWithLength:MAX(1, faceCount) * sizeof(uint16_t)
		                            options:MTLResourceStorageModeShared];
		size_t denseBytes = total * sizeof(GiCell);
		size_t paletteBytes = total * sizeof(uint32_t) + materialCount * sizeof(GiCell);
		BOOL usePalette = paletteBytes < denseBytes;
		next.cells = [d newBufferWithLength:16 + MIN(denseBytes, paletteBytes) options:MTLResourceStorageModeShared];
		next.instances = [d newBufferWithLength:MAX(1, leaves.count) * sizeof(GiGeometry)
		                                options:MTLResourceStorageModeShared];
		id<MTLBuffer> descriptors =
		    [d newBufferWithLength:MAX(1, leaves.count) * sizeof(MTLAccelerationStructureInstanceDescriptor)
		                   options:MTLResourceStorageModeShared];
		if (!next.faces || !next.cells || !next.instances || !descriptors) {
			giSceneRelease(&next);
			[descriptors release];
			return 0;
		}
		uint32_t *cellHeader = next.cells.contents;
		cellHeader[0] = usePalette ? total : 0;
		GiGrid grid = giGrid(cellHeader);
		uint32_t materialOffset = 0;
		GiGeometry *meta = next.instances.contents;
		MTLAccelerationStructureInstanceDescriptor *inst = descriptors.contents;
		int index = 0;
		size_t offset = 0;
		for (int k = 0; k < count; k++) {
			GiChunk *c = selected[k];
			int x = c->x * 16 - params->worldOrigin[0], y = c->y * 16 - params->worldOrigin[1],
			    z = c->z * 16 - params->worldOrigin[2];
			if (usePalette)
				memcpy(grid.materials + materialOffset, c->cells.materials, c->cells.count * sizeof(GiCell));
			for (int dz = 0; dz < 16; dz++)
				for (int dy = 0; dy < 16; dy++) {
					int world = giIndex(x, y + dy, z + dz, n);
					int local = giIndex(0, dy, dz, 16);
					if (usePalette) {
						for (int dx = 0; dx < 16; dx++)
							grid.indices[world + dx] =
							    materialOffset + (c->cells.indices ? c->cells.indices[local + dx] : local + dx);
					} else if (!c->cells.indices) {
						memcpy(grid.materials + world, c->cells.materials + local, 16 * sizeof(GiCell));
					} else {
						for (int dx = 0; dx < 16; dx++)
							grid.materials[world + dx] = *giSectionCell(&c->cells, local + dx);
					}
				}
			materialOffset += c->cells.count;
			if (!c->scene)
				continue;
			if (relayMaterials)
				giConductorBounds(c, s->materialRevision, (simd_int3){x, y, z}, relayMaterials, &relayLow, &relayHigh,
								  &relayNormals, &hasConductor, mirrorRects);
			memcpy((uint16_t *)next.faces.contents + offset, c->faces, c->faceCount * sizeof(uint16_t));
			meta[index] = (GiGeometry){.info = {(uint32_t)offset, (uint32_t)offset + c->opaqueFaces, 0, 0},
			                           .origin = {x, y, z, 0}};
			inst[index] = (MTLAccelerationStructureInstanceDescriptor){0};
			inst[index].transformationMatrix.columns[0].x = 1;
			inst[index].transformationMatrix.columns[1].y = 1;
			inst[index].transformationMatrix.columns[2].z = 1;
			inst[index].transformationMatrix.columns[3].x = x;
			inst[index].transformationMatrix.columns[3].y = y;
			inst[index].transformationMatrix.columns[3].z = z;
			inst[index].mask = 0xff;
			inst[index].accelerationStructureIndex = index;
			inst[index].options = 0; // Respect opaque/cutout geometry flags.
			index++;
			offset += c->faceCount;
		}
		if (relayNormals)
			next.relayedSun = (simd_uint4){giRelayedSunPoint(relayLow), giRelayedSunPoint(relayHigh), relayNormals, 0};
		next.relayedSun.w = hasConductor;
		// Empty regions still have a valid (zero-instance) top-level scene.
		MTLInstanceAccelerationStructureDescriptor *desc = [MTLInstanceAccelerationStructureDescriptor descriptor];
		desc.instancedAccelerationStructures = leaves;
		desc.instanceDescriptorBuffer = descriptors;
		desc.instanceCount = leaves.count;
		MTLAccelerationStructureSizes sizes = [d accelerationStructureSizesWithDescriptor:desc];
		next.instanceDescriptors = [descriptors retain];
		next.scene = [d newAccelerationStructureWithSize:sizes.accelerationStructureSize];
		id<MTLBuffer> scratch = [d newBufferWithLength:MAX(256, sizes.buildScratchBufferSize)
		                                       options:MTLResourceStorageModePrivate];
		next.lights = giLightBuffer(d, grid, n, next.details.contents, next.details.length/sizeof(GiDetail), &next.lightCount, &next.areaLightCount, &next.absorbers);
		if (relayNormals) next.mirrorLights=giMirrorLightTable(d,n,mirrorRects,next.lights.contents,next.lightCount);
		id<MTLCommandBuffer> job = [[s->ctx->queue commandBuffer] retain];
		if (!next.scene || !scratch || !next.lights || !job) {
			giSceneRelease(&next);
			[descriptors release];
			[scratch release];
			[job release];
			return 0;
		}
		giBuildLightBins(d,&next);
		giBuildPortals(d, &next, grid, selected, count);
		job.label = @"GI publish cached sections";
		id<MTLAccelerationStructureCommandEncoder> b = [job accelerationStructureCommandEncoder];
		[b buildAccelerationStructure:next.scene descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
		[b endEncoding];
		s->pending = next;
		s->job = job;
		s->triangles = faceCount * 2;
		s->bytes = next.details.length + next.texels.length + next.cells.length + next.faces.length +
		           next.lights.length + next.lightBins.length + next.lightReferences.length + next.portals.length + next.mirrorLights.length +
		           next.instances.length + next.scene.size + scratch.length;
		for (int i = 0; i < count; i++) {
			GiChunk *c = selected[i];
			s->bytes += c->cells.count * sizeof(GiCell) + (c->cells.indices ? 4096 * sizeof(uint16_t) : 0) +
			            c->boxCount * sizeof(GiBox) + (c->faceCount + c->cornerCount) * sizeof(uint16_t) +
			            c->scene.size;
		}
		s->bytes += s->current.cells.length + s->current.faces.length + s->current.lights.length +
		            s->current.lightBins.length + s->current.lightReferences.length + s->current.portals.length + s->current.mirrorLights.length +
		            s->current.instances.length + s->current.scene.size;
		[job commit];
		[descriptors release];
		[scratch release];
		return 1;
	}
}
// Capture immutable references in bounded time, then prepare large shading buffers off-thread.
int mc_gi_chunks_submit(GiState *s, const GiParams *params) {
	if (s->failed || s->job || atomic_load(&s->preparing))
		return 0;
	int n = params->info[0];
	if ((n != 32 && n != 64 && n != 96) || params->worldOrigin[0] % 16 || params->worldOrigin[1] % 16 ||
	    params->worldOrigin[2] % 16)
		return 0;
	int sections = n / 16;
	GiChunk **selected = calloc(sections * sections * sections, sizeof(*selected));
	if (!selected)
		return 0;
	int count = 0;
	for (int z = 0; z < n / 16; z++)
		for (int y = 0; y < n / 16; y++)
			for (int x = 0; x < n / 16; x++) {
				GiChunk *c = giChunkFind(s, params->worldOrigin[0] / 16 + x, params->worldOrigin[1] / 16 + y,
				                         params->worldOrigin[2] / 16 + z);
				if (!c) {
					free(selected);
					return 0;
				}
				selected[count++] = c;
			}
	for (int i = 0; i < count; i++)
		atomic_fetch_add(&selected[i]->refs, 1);
	GiState *work = calloc(1, sizeof(*work));
	if (!work) {
		for (int i = 0; i < count; i++)
			giChunkFree(selected[i]);
		free(selected);
		return 0;
	}
	if (!s->details && !mc_gi_details(s, NULL, 0, NULL, 0)) {
		for (int i = 0; i < count; i++)
			giChunkFree(selected[i]);
		free(selected);
		free(work);
		return 0;
	}
	work->ctx = s->ctx;
	work->details = [s->details retain];
	work->texels = [s->texels retain];
	work->conductorMaterials = [s->conductorMaterials retain];
	work->conductorMaterialsReady = s->conductorMaterialsReady;
	work->materialRevision = s->materialRevision;
	GiParams copy = *params;
	GiScene previous = {.cells = [s->current.cells retain], .params = s->current.params};
	double oldBytes = s->current.cells.length + s->current.faces.length + s->current.lights.length +
	                  s->current.lightBins.length + s->current.lightReferences.length + s->current.portals.length + s->current.mirrorLights.length +
	                  s->current.instances.length + s->current.scene.size;
	atomic_store(&s->preparing, 1);
	dispatch_async(s->prepareQueue, ^{
	  @autoreleasepool {
		  double start = CFAbsoluteTimeGetCurrent();
		  if (!giChunksAssemble(work, &copy, selected, count))
			  work->failed = 1;
		  else
			  work->pending.changes = giSceneChanges(&previous, &work->pending);
		  work->bytes += oldBytes;
		  work->prepareMs = (CFAbsoluteTimeGetCurrent() - start) * 1000;
		  [previous.cells release];
		  for (int i = 0; i < count; i++)
			  giChunkFree(selected[i]);
		  free(selected);
		  s->prepared = work;
		  atomic_store(&s->preparing, 2);
	  }
	});
	return 1;
}
static void giChunksCollect(GiState *s) {
	if (atomic_load(&s->preparing) != 2)
		return;
	GiState *work = s->prepared;
	s->prepared = NULL;
	s->pending = work->pending;
	s->job = work->job;
	s->failed |= work->failed;
	s->gpuMs = work->gpuMs;
	s->bytes = work->bytes;
	s->triangles = work->triangles;
	s->prepareMs = work->prepareMs;
	if (s->details == work->details && !s->conductorMaterialsReady) {
		s->conductorMaterials = [work->conductorMaterials retain];
		s->conductorMaterialsReady = work->conductorMaterialsReady;
	}
	[work->conductorMaterials release];
	[work->details release];
	[work->texels release];
	free(work);
	atomic_store(&s->preparing, 0);
}
void mc_gi_chunks_stats(GiState *s, double *out) {
	int count = 0;
	for (GiChunk *c = s->chunks; c; c = c->next)
		count++;
	out[0] = count;
	out[1] = s->chunkBuilds;
	out[2] = s->chunkReuses;
	out[3] = s->gpuMs;
	out[4] = s->triangles;
	out[5] = s->bytes;
	out[6] = s->prepareMs;
}

static void giChunksPoll(GiState *s) {
	for (GiChunk *c = s->chunks; c; c = c->next)
		if (c->job) {
			if (c->job.status == MTLCommandBufferStatusError) {
				fprintf(stderr, "[mcopt] GI section GPU failure: %s\n", c->job.error.description.UTF8String);
				s->failed = 1;
			}
			if (c->job.status == MTLCommandBufferStatusCompleted) {
				[c->job release];
				c->job = nil;
			}
		}
}
