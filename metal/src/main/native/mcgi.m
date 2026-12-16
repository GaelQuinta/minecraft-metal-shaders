// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Experimental bounded diffuse path-traced GI. Jobs run asynchronously on the device queue, at most one in flight.
#import "mcgi.h"
#import "mcfargi.h"
#include "mcgicells.h"
#import "mcgimeadow.h"
@implementation GiWindSource
- (void)dealloc {
	[rest release];
	[hitAttributes release];
	[descriptor release];
	[foldedDescriptor release];
	[super dealloc];
}
@end
#include <stdio.h>
#include "mcgitiming.h"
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
	[s->nearPoints release];
	[s->portals release];
	[s->mirrorLights release];
	[s->modelRects release];
	[s->instances release];
	[s->instanceDescriptors release];
	[s->leaves release];
	[s->windSources release];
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
// Full light publication remains sorted by cell, including across section
// boundaries. Each mask identifies the optically active X sections in one
// row of 16-block-wide sections.
static bool giOpticalMaterial(const GiCell *cell) {
	return cell->sky[2] > 0 || (cell->albedo[3] == 2 && cell->emission[3] < 0) ||
	       cell->emission[0] > 0 || cell->emission[1] > 0 || cell->emission[2] > 0;
}
// Sorted by cell for MIS lookup. Surface-light sampling weights cubes by exposed
// area and treats the remaining emitters as point sources.
static id<MTLBuffer> giLightBuffer(id<MTLDevice> device, GiGrid grid, int n, const GiDetail *details, size_t detailCount, uint32_t *count,
                                   uint32_t *areaCount, GiAbsorbers *absorbers, const uint8_t *sectionRows) {
	int total = n * n * n;
	size_t capacity = 8;
	GiLight *lights = calloc(capacity, sizeof(*lights));
	if (!lights)
		return nil;
	float sum = 0, areaSum = 0;
	*count = 0;
	*areaCount = 0;
	for (int i = 0; i < total; i++) {
		if (sectionRows && (i & 15) == 0) {
			int side = n/16, x = i%n/16, row = i/n%n/16 + side*(i/(n*n)/16);
			unsigned active = sectionRows[row] >> x;
			if (!(active & 1u)) {
				int skip = active ? __builtin_ctz(active) : side-x;
				i += 16*skip-1;
				continue;
			}
		}
		const GiCell *c = giGridCell(grid, i);
		bool waterlogged = c->albedo[3] == 2 && c->emission[3] < 0;
		if (c->sky[2] > 0 || waterlogged) {
			giRecordAbsorber(absorbers,(simd_int3){i%n,i/n%n,i/(n*n)},n);
			if (waterlogged || c->sky[2] == 2 || (c->sky[2] == 3 && c->faces[0][3] > 0)) absorbers->maximum.w = 1;
		}
		float weight = c->emission[0] * .2126f + c->emission[1] * .7152f + c->emission[2] * .0722f;
		if (weight <= 0)
			continue;
		int x = i % n, y = (i / n) % n, z = i / (n * n);
		float height = giSolidHeight(c), exposedArea = 0;
		// A pack's emission map (2) or a built-in emission mask (3, mcopt.shade.ptgi.test.materials): per-texel emitters.
		bool authored = c->emission[3] == 2 || c->emission[3] == 3;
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
		// Surface gain 1.5 matches GI_SURFACE_POWER in ptgi_transport_types.metal; point sources retain their calibrated power.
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

#include "mcgilightbins.h"
#include "mcginearpoints.h"
// Rebuilding the section store during a resource-pack reload can preserve the
// pixel renderer. Published identities remain unique across both scene owners.
static atomic_uint_fast64_t giPublicationSerial;

// The options page and the switch ask before any scene exists (ShadePathGi.unavailable): the same test, on the device the
// game renders with (mcmetal.m takes the system default too).
int mc_gi_device_supported(void) {
	id<MTLDevice> device = MTLCreateSystemDefaultDevice();
	int supported = mcGiDeviceSupported(device) ? 1 : 0;
	[device release];
	return supported;
}

GiState *mc_gi_new(Ctx *ctx, char *err, int cap) {
	if (!mcGiDeviceSupported(ctx->device)) {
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
// The source buffers are ordered by local cell index. Selection probabilities
// can change for every emitter when one is removed, without changing their light.
static GiEmitterEdit giChangedEmitters(const GiScene *old, const GiScene *next, GiLightEdits *each) {
	GiEmitterEdit edit = {};
	each->count = 0;
	const GiLight *before = old->lights.contents, *after = next->lights.contents;
	GiGrid oldGrid = giGrid(old->cells.contents), newGrid = giGrid(next->cells.contents);
	int n = next->params.info[0];
	edit.minimum.xyz = (simd_float3){n,n,n};
	uint32_t i = 0, j = 0;
	while (i < old->lightCount || j < next->lightCount) {
		uint32_t oldCell = i < old->lightCount ? (uint32_t)before[i].distribution.z : UINT32_MAX;
		uint32_t newCell = j < next->lightCount ? (uint32_t)after[j].distribution.z : UINT32_MAX;
		uint32_t cell = MIN(oldCell, newCell);
		const GiLight *a = oldCell == cell ? &before[i++] : NULL;
		const GiLight *b = newCell == cell ? &after[j++] : NULL;
		simd_float3 oldPower = a ? a->power.xyz : (simd_float3){0,0,0};
		simd_float3 newPower = b ? b->power.xyz : (simd_float3){0,0,0};
		simd_float3 delta = simd_abs(newPower-oldPower);
		bool surface = (a && a->position.w > 0) || (b && b->position.w > 0);
		if (a && b && surface) {
			bool faceChanged = a->distribution.w != b->distribution.w || a->power.w != b->power.w ||
			                   a->position.w != b->position.w;
			if (!faceChanged && ((uint32_t)b->power.w & (1u << 16)))
				faceChanged = memcmp(giGridCell(oldGrid,cell)->faces,giGridCell(newGrid,cell)->faces,
				                     sizeof(((GiCell *)0)->faces)) != 0;
			if (faceChanged) delta = simd_max(oldPower,newPower);
		}
		// A face source uses a gain of 1.5. No more than three unit faces
		// project towards one receiver, including partial-height lava.
		float power = simd_reduce_max(delta) * (surface ? 4.5f : 1.0f);
		if (power <= 0) continue;
		simd_float3 position = {cell % n,(cell/n) % n,cell/(n*n)};
		edit.minimum.xyz = simd_min(edit.minimum.xyz,position);
		edit.maximum.xyz = simd_max(edit.maximum.xyz,position+1);
		edit.minimum.w += power;
		if (each->count < 4) {
			each->at[each->count] = (simd_float4){position.x, position.y, position.z,
			                                      simd_dot(delta, (simd_float3){.2126f, .7152f, .0722f}) * (surface ? 4.5f : 1.0f)};
			each->peak[each->count] = power;
		}
		each->count = MIN(each->count + 1, 5);
	}
	return edit;
}

static void giDirtyBounds(GiChanges *changes, simd_float3 low, simd_float3 high) {
	changes->minimum.xyz = simd_min(changes->minimum.xyz,low);
	changes->maximum.xyz = simd_max(changes->maximum.xyz,high);
	changes->minimum.w = 1;
}

// An edit shortens the history of receivers within 12 blocks for 24 frames (under the compute filter only those that
// see the changed cells, gi_filter_temporal). Two kinds of cell change cannot
// move the light that much: a new block state id alone (sky[1]; an observer or repeater ticking, a crop growing) and,
// on an opaque full block that keeps its shape, opacity and emission, a reflectance change below this much on every
// face (an observer's face swapping its lit texture changes it by about .015). Such a face is at most one of the
// surfaces a receiver's light bounces off, so its light moves by less than the 4% the steady history limit already
// lets daylight lag. A redstone clock hidden in a wall republishes the scene every few ticks and otherwise keeps
// every receiver near it at a two-frame history.
static const float GI_REFLECTANCE_EDIT_FLOOR = .04f;
static bool giCellLightChanged(const GiCell *a, const GiCell *b) {
	GiCell x = *a, y = *b;
	x.sky[1] = y.sky[1] = 0;
	if (!memcmp(&x, &y, sizeof(GiCell))) return false;
	if (x.sky[2] != 0 || y.sky[2] != 0 || x.albedo[3] != y.albedo[3] || x.sky[0] != y.sky[0] || x.sky[3] != y.sky[3] ||
	    memcmp(x.emission, y.emission, sizeof(x.emission)))
		return true;
	float change = 0;
	for (int c = 0; c < 3; c++) {
		change = fmaxf(change, fabsf(x.albedo[c] - y.albedo[c]));
		for (int face = 0; face < 6; face++) change = fmaxf(change, fabsf(x.faces[face][c] - y.faces[face][c]));
	}
	return change >= GI_REFLECTANCE_EDIT_FLOOR;
}
static void giCompareCells(GiGrid before, GiGrid after, int n, int first, int count, GiChanges *changes) {
	for (int i=first; i<first+count; i++) {
		if (!giCellLightChanged(giGridCell(before,i),giGridCell(after,i))) continue;
		simd_float3 cell = {i%n,(i/n)%n,i/(n*n)};
		giDirtyBounds(changes,cell,cell+1);
	}
}

// Revisions belong to immutable section snapshots. An edit normally changes
// one or two of the 216 sections in a 96-block scene.
static GiChanges giSceneChanges(const GiScene *old, const GiScene *next,
                                const GiSectionRevisions *oldSections, const GiSectionRevisions *newSections) {
	GiChanges changes = {0};
	int n = next->params.info[0];
	if (!old->cells || old->params.info[0] != n ||
	    memcmp(old->params.worldOrigin, next->params.worldOrigin, sizeof(old->params.worldOrigin)))
		return changes;
	GiGrid before = giGrid(old->cells.contents), after = giGrid(next->cells.contents);
	changes.minimum = (simd_float4){n, n, n, 0};
	int side=n/16, total=side*side*side, dirtyCount=0;
	simd_int3 dirty[6*6*6];
	for (int section=0; section<total; section++) {
		if (oldSections->cells[section] == newSections->cells[section]) continue;
		simd_int3 origin = 16 * (simd_int3){section%side,(section/side)%side,section/(side*side)};
		simd_float3 lo=__builtin_convertvector(origin,simd_float3);
		if (oldSections->boxes[section] != newSections->boxes[section]) {
			// The shape can change even when all voxel material records match. Built over the published boxes, the
			// section knows which cells' boxes changed; otherwise the whole section counts.
			const int8_t *diff = newSections->boxDiff[section];
			if (newSections->boxBases[section] != oldSections->boxes[section]) {
				giDirtyBounds(&changes,lo,lo+16);
				continue;
			}
			if (diff[0] <= diff[3])
				giDirtyBounds(&changes,lo+(simd_float3){diff[0],diff[1],diff[2]},lo+(simd_float3){diff[3],diff[4],diff[5]});
		}
		dirty[dirtyCount++]=origin;
	}
	// Bulk changes favor a single contiguous sweep over strided section rows.
	if (dirtyCount*4 >= total) {
		giCompareCells(before,after,n,0,n*n*n,&changes);
	} else for (int i=0; i<dirtyCount; i++) {
		simd_int3 origin=dirty[i];
		for (int z=origin.z; z<origin.z+16; z++)
			for (int y=origin.y; y<origin.y+16; y++)
				giCompareCells(before,after,n,origin.x+n*(y+n*z),16,&changes);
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
	s->serial = atomic_fetch_add_explicit(&giPublicationSerial, 1, memory_order_relaxed) + 1;
	s->pending.serial = s->serial;
	giSceneRelease(&s->current);
	s->current = s->pending;
	s->currentSections = s->pendingSections;
	s->emitterEdit = s->pendingEmitterEdit;
	s->lightEdits = s->pendingLightEdits;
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
	[s->modelRects release];
	[s->details release];
	[s->texels release];
	[s->conductorMaterials release];
	free(s);
}
int mc_gi_fast_intersection(GiState *s, int on) {
	if (@available(macOS 26.0, *)) {
		if (s) s->fastIntersection = on != 0;
		return 1;
	}
	return 0;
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
	uint32_t opaqueFaces, faceCount, firstModel, firstPlant;
	GiWindSource *wind;
	uint16_t *modelMaterials;
	GiSectionCells cells;
	GiBox *boxes;
	uint16_t *faces, *portalCorners;
	uint16_t cornerCount;
	bool hasSky, hasDimAir, hasOptics;
	id<MTLAccelerationStructure> scene;
	id<MTLCommandBuffer> job;
	// What scene was built from: triangle counts and two hashes of every vertex position and cutout record. An edit that
	// changes only materials (an observer clock's lit face, redstone power) rebuilds the section with the same geometry,
	// which then keeps this acceleration structure instead of building an identical one.
	uint32_t builtOpaque, builtCutout;
	uint64_t builtHash[2];
	// Written only by the serial scene assembly worker. Geometry and atlas
	// references remain immutable while submitted ray traces are in flight.
	uint64_t conductorRevision;
	simd_int3 conductorMin, conductorMax;
	unsigned conductorNormals;
	bool hasConductor;
	GiMirrorRect *mirrorRects; // 17 integer planes per signed face orientation in this section
	struct GiChunk *next;
	uint64_t revision, boxRevision;
	// The box revision this one was built over and the section cells whose boxes differ from it (low and high corner,
	// section-local, high exclusive; empty when low > high). GI_BOX_BASE_UNKNOWN: no earlier section to compare.
	uint64_t boxBase;
	int8_t boxDiff[6];
} GiChunk;
#include "mcgiportals.h"
static void giChunkFree(GiChunk *c) {
	if (!c || atomic_fetch_sub(&c->refs, 1) != 1)
		return;
	free(c->cells.materials);
	free(c->cells.indices);
	free(c->boxes);
	free(c->faces);
	free(c->modelMaterials);
	free(c->portalCorners);
	free(c->mirrorRects);
	[c->wind release];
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
// Baked model rectangles, quantized in units of 1/32768 block. Transparent quads
// and non-rectangular models retain their normal renderer treatment.
typedef struct {
	uint16_t minimum[3], maximum[3], flags, material;
} GiModelFace;
// A quad not aligned to an axis (ShadeGiArchitecture.TILTED, realModels): two records, the first flagged GI_TILTED with
// its corners 0 and 1 in minimum and maximum, the next flagged GI_TILTED_NEXT with corners 2 and 3; direction bits the axis
// nearest its normal. Its true normal is its material's plane (giModelNormal, ptgi_world_trace.metal).
enum { GI_TILTED = 512, GI_TILTED_NEXT = 1024 };
_Static_assert(sizeof(GiModelFace) == 16, "GI baked face ABI");
// Only callers with one scene-wide model index space opt into face continuity.
// The async build and previously published scenes retain their immutable copy.
int mc_gi_model_registry(GiState *s, const GiModelFace *faces, int count) {
	if (!s || count < 0 || count > 65536 || (count && !faces)) return 0;
	id<MTLBuffer> table = nil;
	if (count) {
		NSUInteger bytes = (NSUInteger)count * sizeof(*faces);
		table = [s->ctx->device newBufferWithLength:16 + bytes options:MTLResourceStorageModeShared];
		if (!table) return 0;
		uint32_t *header = table.contents;
		header[0] = (uint32_t)count;
		memcpy(header + 4, faces, bytes);
	}
	[s->modelRects release];
	s->modelRects = table;
	return 1;
}
static uint16_t giWindNormal(simd_float3 n) {
	n /= fabsf(n.x) + fabsf(n.y) + fabsf(n.z);
	simd_float2 o = n.xy;
	if (n.z < 0)
		o = (simd_float2){(1 - fabsf(n.y)) * copysignf(1, n.x), (1 - fabsf(n.x)) * copysignf(1, n.y)};
	return (uint16_t)lroundf((.5f + .5f * o.x) * 255) | (uint16_t)(lroundf((.5f + .5f * o.y) * 255) << 8);
}
typedef enum { GiModelBlock, GiModelPlant, GiModelPlantBack } GiModelPass;
enum { GiUnpairedFace = 0, GiPairedFront = 1, GiPairedBack = 2 };

// Describe each corner of the front triangle in the reverse quad's square.
// 0 is the shared origin, 3 the opposite end of its diagonal, and 1/2 the
// other corners. The reverse triangles can use a different diagonal or order.
static bool giReverseCorners(const simd_float4 *front, const simd_float4 *back, uint16_t *map) {
	bool firstDiagonal = simd_all(back[1].xyz == back[4].xyz) || simd_all(back[1].xyz == back[5].xyz);
	simd_float3 diagonal = back[firstDiagonal ? 1 : 2].xyz;
	bool secondDiagonal = simd_all(back[4].xyz == diagonal);
	simd_float3 corners[4] = {back[0].xyz, back[firstDiagonal ? 2 : 1].xyz, back[secondDiagonal ? 5 : 4].xyz, diagonal};
	uint16_t result = ((uint16_t)firstDiagonal << 12) | ((uint16_t)secondDiagonal << 13);
	for (int k = 0; k < 6; k++) {
		int i = 0;
		while (i < 4 && !simd_all(front[k].xyz == corners[i]))
			i++;
		if (i == 4)
			return false;
		result |= i << (2 * k);
	}
	*map = result;
	return true;
}

static bool giLinkReverseFaces(const GiVertices *v, GiChunk *chunk, uint32_t firstReverse) {
	uint16_t *attributes = chunk->wind->hitAttributes.mutableBytes;
	uint32_t back = firstReverse;
	for (uint32_t face = chunk->firstPlant; face < firstReverse; face++) {
		if ((int)v->data[face * 6 + 4].w != GiPairedFront)
			continue;
		uint16_t cell = v->faces[face] & 4095;
		// Both ranges are emitted in ascending cell order, with at most 16 quads per model.
		while (back < chunk->faceCount && (v->faces[back] & 4095) < cell)
			back++;
		bool found = false;
		for (uint32_t j = back; j < chunk->faceCount && (v->faces[j] & 4095) == cell; j++) {
			uint16_t corners;
			if (v->faces[face] != v->faces[j] || j - face > UINT16_MAX ||
				!giReverseCorners(v->data + face * 6, v->data + j * 6, &corners))
				continue;
			// Triangle 1 repeats triangle 0's first UV. Reuse its two words for the original back shading record.
			uint16_t *words = attributes + 32 * (face - chunk->firstPlant);
			words[6] = j - face;
			words[7] = corners;
			found = true;
			break;
		}
		if (!found)
			return false;
	}
	return true;
}

static bool giModelQuads(GiVertices *v, const GiCell *cells, const uint16_t *ids, unsigned idCount,
						 const GiModelFace *models, int modelCount, int detailCount, bool cutout, GiModelPass pass) {
	for (unsigned i = 0; i < idCount; i++) {
		int cell = ids[i], first = -(int)cells[cell].sky[2] - 1, count = (int)cells[cell].sky[3];
		if (!models || first < 0 || count < 1 || count > 96 || first > modelCount - count)
			return false;
		int p[3] = {cell & 15, (cell >> 4) & 15, cell >> 8};
		for (int j = 0; j < count; j++) {
			const GiModelFace *face = models + first + j;
			if (((face->flags & 8) != 0) != cutout || (face->flags & GI_TILTED_NEXT))
				continue;
			if (face->flags & GI_TILTED) {
				if (pass != GiModelBlock)
					continue;
				if (j + 1 >= count || !(face[1].flags & GI_TILTED_NEXT) || face->material < 2 ||
				    face->material - 2 >= detailCount)
					return false;
				if (!giFace(v, (simd_float3){0, 0, 0}, (simd_float3){1, 1, 1}, 0, 1, cell))
					return false;
				const uint16_t *corner[4] = {face->minimum, face->maximum, face[1].minimum, face[1].maximum};
				simd_float4 q[4];
				for (int k = 0; k < 4; k++)
					q[k] = (simd_float4){p[0] + corner[k][0] * (1.f / 32768), p[1] + corner[k][1] * (1.f / 32768),
					                     p[2] + corner[k][2] * (1.f / 32768), 0};
				const int order[6] = {0, 1, 2, 0, 2, 3};
				for (int k = 0; k < 6; k++)
					v->data[v->count - 6 + k] = q[order[k]];
				v->faces[v->count / 6 - 1] = (uint16_t)(cell | ((face->flags & 7) << 12) | 0x8000);
				for (int k = 1; k <= 6; k++)
					v->data[v->count - k].w = face->material;
				continue;
			}
			unsigned direction = face->flags & 7;
			bool plant = direction >= 6;
			int pair = plant && cells[cell].faces[2][3] == 1 ? (face->flags >> 7) & 3 : GiUnpairedFace;
			GiModelPass kind = !plant ? GiModelBlock : pair == GiPairedBack ? GiModelPlantBack : GiModelPlant;
			if (kind != pass)
				continue;
			if ((plant && cells[cell].faces[0][3] != -1) || face->material < 2 || face->material - 2 >= detailCount)
				return false;
			int axis = direction / 2, sign = (direction & 1) ? 1 : -1;
			if (!plant && (face->flags & 16) && face->minimum[axis] == (sign > 0 ? 32768 : 0)) {
				int nb = p[axis] + sign;
				if (nb >= 0 && nb < 16 && cells[cell + sign * (1 << (4 * axis))].albedo[3] == 1)
					continue;
			}
			simd_float3 lo, hi;
			for (int a = 0; a < 3; a++) {
				lo[a] = p[a] + face->minimum[a] * (1.f / 32768);
				hi[a] = p[a] + face->maximum[a] * (1.f / 32768);
			}
			if (plant) {
				// Two actual diagonal planes supply the four double-sided faces. Retain the
				// baked winding and UV for asymmetric sprites on opposite sides.
				simd_float3 offset = {cells[cell].faces[0][0], cells[cell].faces[0][1], cells[cell].faces[0][2]};
				lo += offset;
				hi += offset;
				if (!giFace(v, lo, hi, 0, 1, cell))
					return false;
				bool rising = direction == 6;
				simd_float4 q[4] = {{lo.x, lo.y, rising ? lo.z : hi.z, 0},
									{hi.x, lo.y, rising ? hi.z : lo.z, 0},
									{hi.x, hi.y, rising ? hi.z : lo.z, 0},
									{lo.x, hi.y, rising ? lo.z : hi.z, 0}};
				// (p1-p0) × (p2-p0) points toward negative X for a rising XZ slope.
				bool reverse = ((face->flags & 32) != 0) != rising;
				const int forward[] = {0, 1, 2, 0, 2, 3}, backward[] = {0, 2, 1, 0, 3, 2};
				int diagonal = (face->flags & 64) ? 1 : 0;
				for (int k = 0; k < 6; k++)
					v->data[v->count - 6 + k] = q[(diagonal + (reverse ? backward[k] : forward[k])) & 3];
				v->faces[v->count / 6 - 1] = (uint16_t)(cell | (direction << 12));
			} else if (!giFace(v, lo, hi, axis, sign, cell))
				return false;
			v->faces[v->count / 6 - 1] |= 0x8000;
			// w is scratch metadata. The BLAS reads only the XYZ vertex components.
			for (int k = 1; k <= 6; k++)
				v->data[v->count - k].w = face->material | (pair << 16);
		}
	}
	return true;
}
// A section rebuilt with the geometry it had keeps its acceleration structure. Off only in the fixture that proves a
// rebuild gives the same frames (GI_HIDDEN_EDITS).
static bool giSectionGeometryReuse = true;
// Two independent 64-bit hashes over the vertex positions (not the w lane, which no acceleration structure reads) and
// the cutout records a section's acceleration structure is built from.
static void giGeometryHash(const simd_float4 *vertices, size_t count, const void *cutout, size_t cutoutBytes, uint64_t out[2]) {
	uint64_t a = 0xcbf29ce484222325ull, b = 0x9e3779b97f4a7c15ull ^ count;
	for (size_t i = 0; i < count; i++) {
		uint32_t w[3];
		memcpy(w, &vertices[i], sizeof w);
		for (int k = 0; k < 3; k++) {
			a = (a ^ w[k]) * 0x100000001b3ull;
			b = (b ^ w[k]) * 0xff51afd7ed558ccdull;
			b ^= b >> 33;
		}
	}
	const uint8_t *c = cutout;
	for (size_t i = 0; i < cutoutBytes; i++) {
		a = (a ^ c[i]) * 0x100000001b3ull;
		b = (b ^ c[i]) * 0xc4ceb9fe1a85ec53ull;
		b ^= b >> 29;
	}
	out[0] = a;
	out[1] = b ^ cutoutBytes;
}
// Shape boxes carry their cell's index in the section in minimum.w. A door, trapdoor, fence gate or slab changes only its
// own cell's boxes, so the region a shape edit can touch is those cells and the boxes in them, not the whole section.
static void giBoxDiff(const GiBox *a, int na, const GiBox *b, int nb, int8_t out[6]) {
	static const int8_t whole[6] = {0, 0, 0, 16, 16, 16};
	uint64_t *hash = calloc(2 * 4096, sizeof(*hash));
	if (!hash) { memcpy(out, whole, 6); return; }
	const GiBox *lists[2] = {a, b};
	int counts[2] = {na, nb};
	for (int k = 0; k < 2; k++)
		for (int i = 0; i < counts[k]; i++) {
			int cell = (int)lists[k][i].minimum.w;
			if (cell < 0 || cell >= 4096) { free(hash); memcpy(out, whole, 6); return; }
			const uint8_t *bytes = (const uint8_t *)&lists[k][i];
			uint64_t h = hash[k * 4096 + cell] ^ 0xcbf29ce484222325ull;
			for (size_t j = 0; j < sizeof(GiBox); j++) h = (h ^ bytes[j]) * 0x100000001b3ull;
			hash[k * 4096 + cell] = h;
		}
	simd_float3 low = 16, high = 0;
	for (int k = 0; k < 2; k++)
		for (int i = 0; i < counts[k]; i++) {
			int cell = (int)lists[k][i].minimum.w;
			if (hash[cell] == hash[4096 + cell]) continue;
			simd_float3 at = {cell & 15, (cell >> 4) & 15, cell >> 8};
			low = simd_min(low, simd_min(at, __tg_floor(lists[k][i].minimum.xyz)));
			high = simd_max(high, simd_max(at + 1, __tg_ceil(lists[k][i].maximum.xyz)));
		}
	free(hash);
	low = simd_clamp(low, -1, 17);
	high = simd_clamp(high, -1, 17);
	for (int i = 0; i < 3; i++) out[i] = (int8_t)low[i], out[3 + i] = (int8_t)high[i];
}
static const uint64_t GI_BOX_BASE_UNKNOWN = ~0ull;
#ifdef GI_TEST_STRUCTURES
// Replay-only (GiState.testInset): every unit or box face's two triangles (model quads left out), cut into n x n and set
// 0.002 inside the block along the face's outward axis, as a buffer of float4 vertices; *count gets the triangles.
static id<MTLBuffer> giTestInset(id<MTLDevice> d, const GiVertices *v, const GiChunk *c, int n, NSUInteger *count) {
	NSMutableData *out = [NSMutableData data];
	for (uint32_t f = 0; f < c->opaqueFaces; f++) {
		uint16_t packed = c->faces[f];
		int dir = (packed >> 12) & 7;
		if ((packed & 0x8000) || dir > 5) continue;
		simd_float3 shift = 0;
		shift[dir / 2] = (dir & 1) ? -.002f : .002f;
		for (int t = 0; t < 2; t++) {
			simd_float3 a = v->data[6 * f + 3 * t].xyz + shift, b = v->data[6 * f + 3 * t + 1].xyz + shift, e = v->data[6 * f + 3 * t + 2].xyz + shift;
			for (int i = 0; i < n; i++)
				for (int j = 0; i + j < n; j++) {
					simd_float3 p = a + (b - a) * ((float)i / n) + (e - a) * ((float)j / n), u = (b - a) / n, w = (e - a) / n;
					simd_float4 tri[6] = {{p.x, p.y, p.z, 0}, {(p + u).x, (p + u).y, (p + u).z, 0}, {(p + w).x, (p + w).y, (p + w).z, 0},
					                      {(p + u).x, (p + u).y, (p + u).z, 0}, {(p + u + w).x, (p + u + w).y, (p + u + w).z, 0},
					                      {(p + w).x, (p + w).y, (p + w).z, 0}};
					[out appendBytes:tri length:(i + j < n - 1 ? 6 : 3) * sizeof(simd_float4)];
				}
		}
	}
	*count = out.length / (3 * sizeof(simd_float4));
	return *count ? [d newBufferWithBytes:out.bytes length:out.length options:MTLResourceStorageModeShared] : nil;
}
// Replay-only (GiState.testMerge): unit cube faces on integer planes, grouped by direction and plane, merged greedily into
// rectangles on the section's 16 x 16 grid, once by shape alone and once keeping each face's material apart.
static void giTestMerge(GiState *s, const GiVertices *v, const GiChunk *c, const GiCell *cells) {
	static int grid[6][17][16][16];
	memset(grid, 0, sizeof grid);
	for (uint32_t f = 0; f < c->opaqueFaces; f++) {
		uint16_t packed = c->faces[f];
		int dir = (packed >> 12) & 7, axis = dir / 2;
		s->testFaces++;
		if ((packed & 0x8000) || dir > 5) continue;
		simd_float3 lo = v->data[6 * f].xyz, hi = lo;
		for (int k = 1; k < 6; k++) lo = simd_min(lo, v->data[6 * f + k].xyz), hi = simd_max(hi, v->data[6 * f + k].xyz);
		int u = (axis + 1) % 3, w = (axis + 2) % 3;
		if (lo[axis] != hi[axis] || lo[axis] != floorf(lo[axis]) || hi[u] - lo[u] != 1 || hi[w] - lo[w] != 1 || lo[u] != floorf(lo[u]) ||
		    lo[w] != floorf(lo[w]) || lo[axis] < 0 || lo[axis] > 16 || lo[u] < 0 || lo[u] > 15 || lo[w] < 0 || lo[w] > 15)
			continue;
		s->testMergeable++;
		grid[dir][(int)lo[axis]][(int)lo[u]][(int)lo[w]] = 1 + (int)cells[packed & 4095].faces[dir][3];
	}
	for (int pass = 0; pass < 2; pass++)
		for (int dir = 0; dir < 6; dir++)
			for (int plane = 0; plane <= 16; plane++) {
				int g[16][16], rects = 0;
				for (int a = 0; a < 16; a++)
					for (int b = 0; b < 16; b++) g[a][b] = grid[dir][plane][a][b] ? (pass ? grid[dir][plane][a][b] : 1) : 0;
				for (int a = 0; a < 16; a++)
					for (int b = 0; b < 16; b++) {
						int value = g[a][b];
						if (!value) continue;
						int width = 1, height = 1;
						while (b + width < 16 && g[a][b + width] == value) width++;
						for (bool grow = true; grow && a + height < 16; ) {
							for (int x = 0; x < width; x++) grow &= g[a + height][b + x] == value;
							if (grow) height++;
						}
						for (int y = 0; y < height; y++)
							for (int x = 0; x < width; x++) g[a + y][b + x] = 0;
						rects++;
					}
				if (pass) s->testRectsMaterial += rects;
				else s->testRectsShape += rects;
			}
}
#endif
int mc_gi_chunk_put_models(GiState *s, int x, int y, int z, const GiCell *cells, const GiBox *boxes, int boxCount,
                           const GiModelFace *models, int modelCount) {
	if (s->failed || boxCount < 0 || boxCount > 4096 * 16 || modelCount < 0 || modelCount > 65536)
		return 0;
	GiChunk *old = giChunkFind(s, x, y, z);
	bool sameBoxes = old && old->boxCount == boxCount && (!boxCount || !memcmp(old->boxes,boxes,boxCount*sizeof(*boxes)));
	if (sameBoxes && giSameSection(&old->cells, cells)) {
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
		c->boxBase = GI_BOX_BASE_UNKNOWN;
		if (old && !sameBoxes) {
			c->boxBase = old->boxRevision;
			giBoxDiff(old->boxes, old->boxCount, boxes, boxCount, c->boxDiff);
		}
		uint16_t corners[4096], modeled[4096];
		unsigned modeledCount = 0;
		for (uint32_t id = 0; id < c->cells.count; id++) {
			const GiCell *m = c->cells.materials + id;
			c->hasOptics |= giOpticalMaterial(m);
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
			if (cells[i].albedo[3] == 2 && cells[i].sky[2] < 0)
				modeled[modeledCount++] = (uint16_t)i;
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
		int detailCount = (int)(s->details.length / sizeof(GiDetail));
		if (ok)
			ok = giModelQuads(&v, cells, modeled, modeledCount, models, modelCount, detailCount, false, GiModelBlock);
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
		if (ok)
			ok = giModelQuads(&v, cells, modeled, modeledCount, models, modelCount, detailCount, true, GiModelBlock);
		c->firstPlant = (uint32_t)(v.count / 6);
		if (ok)
			ok = giModelQuads(&v, cells, modeled, modeledCount, models, modelCount, detailCount, true, GiModelPlant);
		uint32_t firstReverse = (uint32_t)(v.count / 6);
		if (ok && c->firstPlant < firstReverse)
			ok =
				giModelQuads(&v, cells, modeled, modeledCount, models, modelCount, detailCount, true, GiModelPlantBack);
		if (c->cornerCount) {
			c->portalCorners = malloc(c->cornerCount * sizeof(*corners));
			if (c->portalCorners)
				memcpy(c->portalCorners, corners, c->cornerCount * sizeof(*corners));
			else
				c->cornerCount = 0;
		}
		c->faces = v.faces;
		c->faceCount = (uint32_t)(v.count / 6);
		c->firstModel = c->faceCount;
		if (modeledCount && ok)
			for (uint32_t f = 0; f < c->faceCount; f++) {
				if (!(c->faces[f] & 0x8000))
					continue;
				if (!c->modelMaterials) {
					c->firstModel = f;
					c->modelMaterials = calloc(c->faceCount - f, sizeof(uint16_t));
					if (!c->modelMaterials) {
						ok = NO;
						break;
					}
				}
				c->modelMaterials[f - c->firstModel] = (uint16_t)(uint32_t)v.data[f * 6].w;
			}
		if (!ok) {
			free(v.data);
			giChunkFree(c);
			return 0;
		}
		if (v.count) {
			id<MTLDevice> d = s->ctx->device;
			for (uint32_t f = c->firstPlant; f < c->faceCount; f++) {
				simd_float4 *q = v.data + 6 * f;
				const GiCell *cell = cells + (c->faces[f] & 4095);
				simd_float3 lo = q[0].xyz, hi = lo;
				for (int k = 1; k < 6; k++) {
					lo = simd_min(lo, q[k].xyz);
					hi = simd_max(hi, q[k].xyz);
				}
				simd_float3 mid = (lo + hi) * .5f;
				q[4].w = (uint32_t)q[0].w >> 16;
				q[0].w = (uint32_t)lroundf(cell->sky[0] * 15) * 8u + (uint32_t)cell->faces[1][3];
				q[1].w = mid.x;
				q[2].w = mid.y;
				q[3].w = mid.z;
			}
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
					uint32_t index = c->opaqueFaces + (uint32_t)t / 2;
					uint16_t packed = c->faces[index];
					int cell = packed & 4095, face = (packed >> 12) & 7;
					int id = (packed & 0x8000 ? c->modelMaterials[index - c->firstModel]
					                          : (int)cells[cell].faces[face][3]) -
					         2;
					if (id < 0 || id >= s->details.length / sizeof(GiDetail)) {
						[cutout release];
						free(v.data);
						giChunkFree(c);
						return 0;
					}
					GiDetail m = detail[id];
					data[t].offset = m.texture.x | (face >= 6 ? 0x80000000u : 0);
					data[t].width = m.texture.y;
					data[t].height = m.texture.z;
					for (int k = 0; k < 3; k++) {
						simd_float4 p = {a[k].x - cell % 16, a[k].y - (cell / 16) % 16, a[k].z - cell / 256, 1};
						if (face >= 6)
							for (int d = 0; d < 3; d++)
								p[d] -= cells[cell].faces[0][d];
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
#ifdef GI_TEST_STRUCTURES
			id<MTLBuffer> testInset = nil;
			if (s->testInset > 0 && c->firstPlant >= c->faceCount) {
				NSUInteger extra = 0;
				testInset = giTestInset(d, &v, c, s->testInset, &extra);
				if (testInset) {
					MTLAccelerationStructureTriangleGeometryDescriptor *hidden = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
					hidden.vertexBuffer = testInset;
					hidden.vertexStride = 16;
					hidden.vertexFormat = MTLAttributeFormatFloat3;
					hidden.triangleCount = extra;
					s->testInsetTriangles += extra;
					hidden.opaque = YES;
					[geometries addObject:hidden];
					[testInset autorelease];
				}
			}
			if (s->testMerge) giTestMerge(s, &v, c, cells);
#endif
			MTLPrimitiveAccelerationStructureDescriptor *desc =
			    [MTLPrimitiveAccelerationStructureDescriptor descriptor];
			desc.geometryDescriptors = geometries;
			// A test switch (mc_gi_fast_intersection): a section without swaying plants, never refitted, prefers intersection
			// speed. Unset, the usage is the default it always was.
			if (s->fastIntersection && c->firstPlant >= c->faceCount)
				if (@available(macOS 26.0, *)) desc.usage = MTLAccelerationStructureUsagePreferFastIntersection;
			if (c->firstPlant < c->faceCount) {
				desc.usage = MTLAccelerationStructureUsageRefit;
				uint32_t quads = c->faceCount - c->firstPlant;
				c->wind = [GiWindSource new];
				if (c->wind)
					c->wind->hitAttributes = [[NSMutableData alloc] initWithLength:quads * 32 * sizeof(uint16_t)];
				if (!c->wind || !c->wind->hitAttributes) {
					[cutout release];
					free(v.data);
					giChunkFree(c);
					return 0;
				}
				c->wind->world = (simd_int3){16 * x, 16 * y, 16 * z};
				c->wind->rest = [vertices retain];
				c->wind->descriptor = [desc retain];
				c->wind->firstVertex = 6 * c->firstPlant;
				c->wind->quads = quads;
				c->wind->retainedBytes = vertices.allocatedSize + cutout.allocatedSize + c->wind->hitAttributes.length;
				uint16_t *words = c->wind->hitAttributes.mutableBytes;
				const GiCutout *alpha = cutout.contents;
				for (uint32_t q = 0; q < c->wind->quads; q++) {
					size_t face = c->firstPlant + q;
					c->wind->maxSky = MAX(c->wind->maxSky, (uint32_t)v.data[6 * face].w >> 3);
					for (uint32_t t = 0; t < 2; t++) {
						const GiCutout *cut = alpha + 2 * (face - c->opaqueFaces) + t;
						const simd_float4 *vs = v.data + 6 * face + 3 * t;
						for (uint32_t k = 0; k < 3; k++) {
							_Float16 uv[2] = {cut->uv[k].x, cut->uv[k].y};
							memcpy(words + 32 * q + 6 * t + 2 * k, uv, sizeof(uv));
						}
						words[32 * q + 12 + t] = giWindNormal(simd_cross(vs[1].xyz - vs[0].xyz, vs[2].xyz - vs[0].xyz));
					}
				}
			}
			if (c->wind && firstReverse < c->faceCount && giLinkReverseFaces(&v, c, firstReverse)) {
				GiWindSource *w = c->wind;
				w->minimum = (simd_float3){INFINITY, INFINITY, INFINITY};
				w->maximum = -w->minimum;
				for (uint32_t face = c->firstPlant; face < firstReverse; face++) {
					if ((int)v.data[face * 6 + 4].w != GiPairedFront)
						continue;
					for (int k = 0; k < 6; k++) {
						w->minimum = simd_min(w->minimum, v.data[face * 6 + k].xyz);
						w->maximum = simd_max(w->maximum, v.data[face * 6 + k].xyz);
					}
				}
				NSUInteger remaining = (firstReverse - c->opaqueFaces) * 2;
				id<MTLBuffer> foldedAlpha = [d newBufferWithBytes:cutout.contents
														   length:remaining * sizeof(GiCutout)
														  options:MTLResourceStorageModeShared];
				if (foldedAlpha) {
					GiCutout *cut = foldedAlpha.contents;
					for (uint32_t f = c->firstPlant; f < firstReverse; f++)
						if ((int)v.data[f * 6 + 4].w == GiPairedFront) {
							uint32_t t = (f - c->opaqueFaces) * 2;
							cut[t].offset = (cut[t].offset & 0x7fffffffu) | 0x40000000u;
							cut[t + 1].offset = (cut[t + 1].offset & 0x7fffffffu) | 0x40000000u;
						}
					NSMutableArray *compact = [[geometries mutableCopy] autorelease];
					MTLAccelerationStructureTriangleGeometryDescriptor *alpha = [[compact.lastObject copy] autorelease];
					alpha.triangleCount = remaining;
					alpha.primitiveDataBuffer = foldedAlpha;
					compact[compact.count - 1] = alpha;
					w->foldedDescriptor = [desc copy];
					w->foldedDescriptor.geometryDescriptors = compact;
					desc = w->foldedDescriptor;
					w->paired = c->faceCount - firstReverse;
					w->retainedBytes += foldedAlpha.allocatedSize;
					[foldedAlpha release];
				}
			}
			c->builtOpaque = c->opaqueFaces * 2;
			c->builtCutout = (uint32_t)cutCount;
			giGeometryHash(v.data, v.count, cutout ? cutout.contents : NULL, cutCount * sizeof(GiCutout), c->builtHash);
			if (giSectionGeometryReuse && !c->wind && old && old->scene && !old->wind && old->builtOpaque == c->builtOpaque && old->builtCutout == c->builtCutout &&
			    old->builtHash[0] == c->builtHash[0] && old->builtHash[1] == c->builtHash[1]) {
				// The same triangles in the same order: the old structure is the one a build would give. Its build may
				// still be running; publication waits for it as before, through the same queue.
				c->scene = [old->scene retain];
				c->job = [old->job retain];
				s->chunkGeometryReuses++;
				[cutout release];
				free(v.data);
				goto linked;
			}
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
			mc_gi_time_job(c->job);
			[c->job commit];
#ifdef GI_TEST_STRUCTURES
			if (s->testCompact) {
				[c->job waitUntilCompleted];
				id<MTLBuffer> size = [d newBufferWithLength:4 options:MTLResourceStorageModeShared];
				id<MTLCommandBuffer> ask = [s->ctx->queue commandBuffer];
				id<MTLAccelerationStructureCommandEncoder> e = [ask accelerationStructureCommandEncoder];
				[e writeCompactedAccelerationStructureSize:c->scene toBuffer:size offset:0];
				[e endEncoding];
				[ask commit];
				[ask waitUntilCompleted];
				id<MTLAccelerationStructure> small = [d newAccelerationStructureWithSize:*(const uint32_t *)size.contents];
				id<MTLCommandBuffer> copy = [s->ctx->queue commandBuffer];
				e = [copy accelerationStructureCommandEncoder];
				[e copyAndCompactAccelerationStructure:c->scene toAccelerationStructure:small];
				[e endEncoding];
				[copy commit];
				[copy waitUntilCompleted];
				[size release];
				[c->scene release];
				c->scene = small;
				[c->job release];
				c->job = [copy retain];
			}
#endif
			[cutout release];
			[scratch release];
		}
		free(v.data);
	linked:;
		GiChunk **link = &s->chunks;
		while (*link && *link != old)
			link = &(*link)->next;
		c->revision = ++s->chunkBuilds;
		c->boxRevision = sameBoxes ? old->boxRevision : boxCount ? c->revision : 0;
		c->next = old ? old->next : NULL;
		*link = c;
		giChunkFree(old);
		return 1;
	}
}
int mc_gi_chunk_put(GiState *s, int x, int y, int z, const GiCell *cells, const GiBox *boxes, int boxCount) {
	return mc_gi_chunk_put_models(s, x, y, z, cells, boxes, boxCount, NULL, 0);
}

// Assemble only metadata and immutable shading buffers. Unchanged section acceleration
// structures are reused, including after the camera crosses a section boundary.
#include "mcgiconductors.h"
static int giChunksAssemble(GiState *s, const GiParams *params, GiChunk **selected, int count,
                            const GiScene *previous, const GiSectionRevisions *previousSections) {
	@autoreleasepool {
		int n = params->info[0], total = n * n * n;
		size_t faceCount = 0, modelWords = 0, materialCount = 0;
		uint8_t opticalRows[6*6] = {};
		int opticalCount = 0, sectionSide = n/16;
		NSMutableArray *leaves = [NSMutableArray array], *wind = nil;
		for (int i = 0; i < count; i++) {
			if (selected[i]->hasOptics) {
				opticalRows[i/sectionSide] |= 1u << (i%sectionSide);
				opticalCount++;
			}
			s->pendingSections.cells[i] = selected[i]->revision;
			s->pendingSections.boxes[i] = selected[i]->boxRevision;
			s->pendingSections.boxBases[i] = selected[i]->boxBase;
			memcpy(s->pendingSections.boxDiff[i], selected[i]->boxDiff, 6);
			materialCount += selected[i]->cells.count;
			if (selected[i]->scene) {
				if (selected[i]->wind && !wind) {
					wind = [NSMutableArray arrayWithCapacity:count];
					for (unsigned j = 0; j < leaves.count; j++)
						[wind addObject:NSNull.null];
				}
				[leaves addObject:selected[i]->scene];
				if (wind)
					[wind addObject:selected[i]->wind ?: (id)NSNull.null];
				faceCount += selected[i]->faceCount;
				if (selected[i]->wind)
					modelWords += 32 * selected[i]->wind->quads;
				modelWords += selected[i]->faceCount - selected[i]->firstModel;
			}
		}
		id<MTLDevice> d = s->ctx->device;
		GiScene next = {0};
		next.params = *params;
		next.leaves = [leaves copy];
		next.windSources = [wind copy];
		next.details = [s->details retain];
		next.modelRects = [s->modelRects retain];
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
		next.faces = [d newBufferWithLength:MAX(1, faceCount + modelWords) * sizeof(uint16_t)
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
			uint32_t appended = c->faceCount - c->firstModel;
			if (appended)
				memcpy((uint16_t *)next.faces.contents + offset + c->faceCount, c->modelMaterials,
				       appended * sizeof(uint16_t));
			meta[index] = (GiGeometry){.info = {(uint32_t)offset, (uint32_t)offset + c->opaqueFaces, appended, 0},
			                           .origin = {x, y, z, 0}};
			size_t attributes = c->wind ? 32 * c->wind->quads : 0;
			if (attributes) {
				size_t first = offset + c->faceCount + appended;
				memcpy((uint16_t *)next.faces.contents + first, c->wind->hitAttributes.bytes,
					   attributes * sizeof(uint16_t));
				// The shader adds 32 times its global face index to this offset modulo 2^32.
				meta[index].info.w = (uint32_t)(first - 32 * (offset + c->firstPlant));
			}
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
			offset += c->faceCount + appended + attributes;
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
		next.lights = giLightBuffer(d, grid, n, next.details.contents, next.details.length/sizeof(GiDetail), &next.lightCount, &next.areaLightCount, &next.absorbers,
		                            opticalCount == count ? NULL : opticalRows);
		id<MTLCommandBuffer> job = [[s->ctx->queue commandBuffer] retain];
		if (!next.scene || !scratch || !next.lights || !job) {
			giSceneRelease(&next);
			[descriptors release];
			[scratch release];
			[job release];
			return 0;
		}
		if (relayNormals)
			next.mirrorLights = giMirrorLightTable(d, n, mirrorRects, next.lights.contents, next.lightCount);
		if (!giReuseLightBins(previous,&next,grid,previousSections,&s->pendingSections)) {
			giBuildLightBins(d,&next,grid);
			next.nearPoints = giNearPointMap(d,next.lights.contents,next.lightCount,n, next.areaLightCount && next.lightCount > 1);
		} else {
			next.nearPoints = [previous->nearPoints retain];
		}
		giBuildPortals(d, &next, grid, selected, count);
		job.label = @"GI publish cached sections";
		id<MTLAccelerationStructureCommandEncoder> b = [job accelerationStructureCommandEncoder];
		[b buildAccelerationStructure:next.scene descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
		[b endEncoding];
		s->pending = next;
		s->job = job;
		s->triangles = faceCount * 2;
		for (int i = 0; i < count; i++)
			if (selected[i]->wind)
				s->triangles -= 2 * selected[i]->wind->paired;
		s->bytes = next.modelRects.length + next.details.length + next.texels.length + next.cells.length + next.faces.length +
		           next.lights.length + next.lightBins.length + next.lightReferences.length + next.nearPoints.length + next.portals.length + next.mirrorLights.length +
		           next.instances.length + next.scene.size + scratch.length;
		for (int i = 0; i < count; i++) {
			GiChunk *c = selected[i];
			s->bytes += (c->wind ? c->wind->retainedBytes : 0) + c->cells.count * sizeof(GiCell) +
						(c->cells.indices ? 4096 * sizeof(uint16_t) : 0) + c->boxCount * sizeof(GiBox) +
						(c->faceCount + c->cornerCount + c->faceCount - c->firstModel) * sizeof(uint16_t) +
						c->scene.size;
		}
		s->bytes += s->current.cells.length + s->current.faces.length + s->current.lights.length +
		            s->current.lightBins.length + s->current.lightReferences.length + s->current.nearPoints.length + s->current.portals.length + s->current.mirrorLights.length +
		            s->current.instances.length + s->current.scene.size;
		mc_gi_time_job(job);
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
	work->modelRects = [s->modelRects retain];
	work->texels = [s->texels retain];
	work->conductorMaterials = [s->conductorMaterials retain];
	work->conductorMaterialsReady = s->conductorMaterialsReady;
	work->materialRevision = s->materialRevision;
	GiParams copy = *params;
	GiSectionRevisions previousSections = s->currentSections;
	GiScene previous = {.cells = [s->current.cells retain], .params = s->current.params,
	                    .lights = [s->current.lights retain], .lightCount = s->current.lightCount,
	                    .lightBins = [s->current.lightBins retain], .lightReferences = [s->current.lightReferences retain],
	                    .binCount = s->current.binCount, .directionalBins = s->current.directionalBins,
	                    .localPoints = s->current.localPoints, .nearPoints = [s->current.nearPoints retain]};
	double oldBytes = s->current.cells.length + s->current.faces.length + s->current.lights.length +
	                  s->current.lightBins.length + s->current.lightReferences.length + s->current.nearPoints.length + s->current.portals.length + s->current.mirrorLights.length +
	                  s->current.instances.length + s->current.scene.size;
	atomic_store(&s->preparing, 1);
	dispatch_async(s->prepareQueue, ^{
	  @autoreleasepool {
		  double start = CFAbsoluteTimeGetCurrent();
		  if (!giChunksAssemble(work, &copy, selected, count,&previous,&previousSections))
			  work->failed = 1;
		  else {
			  work->pending.changes = giSceneChanges(&previous, &work->pending, &previousSections, &work->pendingSections);
			  if (work->pending.changes.minimum.w)
				  work->pendingEmitterEdit = giChangedEmitters(&previous, &work->pending, &work->pendingLightEdits);
		  }
		  work->bytes += oldBytes;
		  if (previous.lightBins && work->pending.lightBins == previous.lightBins)
			  work->bytes -= previous.lights.length + previous.lightBins.length + previous.lightReferences.length + previous.nearPoints.length;
		  work->prepareMs = (CFAbsoluteTimeGetCurrent() - start) * 1000;
		  [previous.cells release];
		  [previous.lights release];
		  [previous.lightBins release];
		  [previous.lightReferences release];
		  [previous.nearPoints release];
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
	s->pendingSections = work->pendingSections;
	s->pendingEmitterEdit = work->pendingEmitterEdit;
	s->pendingLightEdits = work->pendingLightEdits;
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
	[work->modelRects release];
	[work->texels release];
	free(work);
	atomic_store(&s->preparing, 0);
}
// The GI test capture (mcgicapture.m) rebuilds a published scene from its cells and boxes. The cells are in the
// scene itself; the boxes only in the cached section, which is valid while its box revision is the published one.
// Returns the box count, or -1 when that section's boxes have since been replaced.
int mc_gi_section_boxes(GiState *s, int section, const GiBox **boxes) {
	*boxes = NULL;
	int side = s->current.params.info[0] / 16;
	if (side < 1 || section < 0 || section >= side * side * side) return -1;
	if (!s->currentSections.boxes[section]) return 0;
	GiChunk *c = giChunkFind(s, s->current.params.worldOrigin[0] / 16 + section % side,
	                         s->current.params.worldOrigin[1] / 16 + section / side % side,
	                         s->current.params.worldOrigin[2] / 16 + section / (side * side));
	if (!c || c->boxRevision != s->currentSections.boxes[section]) return -1;
	*boxes = c->boxes;
	return c->boxCount;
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
