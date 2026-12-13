// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include "fixture.h"

typedef struct {
	Ctx ctx;
	Enc enc;
	GiState *g;
	GiParams gp;
	GiCell *cells;
	GiDetail detail[6];
} Fixture;
typedef struct {
	simd_float4 origin, direction;
} TestRay;
typedef struct {
	simd_float4 hit, color;
} TestHit;

static void materials(Fixture *f) {
	uint32_t texels[] = {0xffff0000, 0x00000000, 0xff00ff00, 0xff0000ff};
	for (int face = 0; face < 6; face++) {
		int axis = face / 2;
		f->detail[face] = (GiDetail){.mean = {1.f / 3, 1.f / 3, 1.f / 3, 0}, .texture = {0, 2, 2, 0}};
		f->detail[face].u[(axis + 1) % 3] = 1;
		f->detail[face].v[(axis + 2) % 3] = 1;
	}
	check(mc_gi_details(f->g, f->detail, 6, texels, 4), "detail upload");
}
static void leafCell(GiCell *c) {
	memset(c, 0, sizeof(*c));
	c->albedo[3] = 3;
	c->sky[0] = 1;
	for (int face = 0; face < 6; face++) {
		c->faces[face][0] = 1.f / 3;
		c->faces[face][1] = .7f / 3;
		c->faces[face][2] = .5f / 3;
		c->faces[face][3] = face + 2;
	}
}
static NSString *querySource = @R"(

struct TestRay {
	float4 origin, direction;
};
struct TestHit {
	float4 hit, color;
};
kernel void gi_test(instance_acceleration_structure scene [[buffer(0)]], device const ushort *faces [[buffer(1)]],
                    device const uint *storage [[buffer(2)]], device const TestRay *rays [[buffer(3)]],
                    device TestHit *out [[buffer(4)]], device const GiGeometry *geometry [[buffer(8)]],
                    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
                    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
                    constant uint &side [[buffer(15)]], uint id [[thread_position_in_grid]]) {
	GiGrid cells = giGrid(storage);
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	TestRay r = rays[id];
	auto hit = trace.intersect(ray(r.origin.xyz, r.direction.xyz, .001, r.direction.w), scene, alpha);
	out[id].hit = float4(-1);
	out[id].color = 0;
	if (hit.type == intersection_type::none)
		return;
	float3 n;
	uint model = 0; float2 plantUV=1e10;
	uint index = giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, side, n, &model, hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
	float3 cell = float3(index % side, (index / side) % side, index / (side*side));
	out[id].hit = float4(hit.distance, cells[index].albedo.w, float(index), float(hit.geometry_id));
	out[id].color = float4(
	    giTexturedMaterial(cells[index], n, r.origin.xyz + r.direction.xyz * hit.distance - cell, details, texels, nullptr, model, plantUV),
	    dot(n, float3(1, 2, 3)));
}
)";
static TestHit *query(Fixture *f, NSString *dir, TestRay *rays, int count) {
	NSError *error = nil;
	MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
	o.languageVersion = MTLLanguageVersion3_0;
	NSString *source = [fixtureShaders(dir) stringByAppendingString:querySource];
	id<MTLLibrary> lib = [f->ctx.device newLibraryWithSource:source options:o error:&error];
	check(lib != nil, error.localizedDescription.UTF8String);
	id<MTLFunction> fn = [lib newFunctionWithName:@"gi_test"], alpha = [lib newFunctionWithName:@"gi_cutout"];
	MTLComputePipelineDescriptor *pd = [[MTLComputePipelineDescriptor new] autorelease];
	pd.computeFunction = fn;
	MTLLinkedFunctions *lf = [[MTLLinkedFunctions new] autorelease];
	lf.functions = @[ alpha ];
	pd.linkedFunctions = lf;
	id<MTLComputePipelineState> pipe = [f->ctx.device newComputePipelineStateWithDescriptor:pd
	                                                                                options:0
	                                                                             reflection:nil
	                                                                                  error:&error];
	check(pipe != nil, error.localizedDescription.UTF8String);
	MTLIntersectionFunctionTableDescriptor *td = [[MTLIntersectionFunctionTableDescriptor new] autorelease];
	td.functionCount = 1;
	id<MTLIntersectionFunctionTable> table = [pipe newIntersectionFunctionTableWithDescriptor:td];
	GiScene *g = &f->g->current;
	[table setFunction:[pipe functionHandleWithFunction:alpha] atIndex:0];
	[table setBuffer:g->texels offset:0 atIndex:0];
	id<MTLBuffer> rb = [f->ctx.device newBufferWithBytes:rays
	                                              length:count * sizeof(*rays)
	                                             options:MTLResourceStorageModeShared],
	              ob = [f->ctx.device newBufferWithLength:count * sizeof(TestHit)
	                                              options:MTLResourceStorageModeShared];
	id<MTLComputeCommandEncoder> c = [mc_frame_cmd(&f->enc) computeCommandEncoder];
	[c setComputePipelineState:pipe];
	[c setBytes:&f->gp.info[0] length:4 atIndex:15];
	[c setAccelerationStructure:g->scene atBufferIndex:0];
	[c setBuffer:g->faces offset:0 atIndex:1];
	[c setBuffer:g->cells offset:0 atIndex:2];
	[c setBuffer:rb offset:0 atIndex:3];
	[c setBuffer:ob offset:0 atIndex:4];
	[c setBuffer:g->instances offset:0 atIndex:8];
	[c setIntersectionFunctionTable:table atBufferIndex:9];
	[c setBuffer:g->details offset:0 atIndex:10];
	[c setBuffer:g->texels offset:0 atIndex:11];
	[c useResource:g->texels usage:MTLResourceUsageRead];
	for (id<MTLAccelerationStructure> leaf in g->leaves)
		[c useResource:leaf usage:MTLResourceUsageRead];
	[c dispatchThreads:MTLSizeMake(count, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
	[c endEncoding];
	finish(&f->enc);
	TestHit *result = malloc(count * sizeof(TestHit));
	memcpy(result, ob.contents, count * sizeof(TestHit));
	[rb release];
	[ob release];
	[table release];
	[pipe release];
	[fn release];
	[alpha release];
	[lib release];
	return result;
}
static TestRay axisRay(int face, float u, float v) {
	int axis = face / 2;
	float sign = face % 2 ? 1 : -1;
	TestRay r = {.origin = {10.5, 10.5, 10.5, 0}, .direction = {0, 0, 0, 100}};
	r.origin[axis] += 3 * sign;
	r.direction[axis] = -sign;
	r.origin[(axis + 1) % 3] = 10 + u;
	r.origin[(axis + 2) % 3] = 10 + v;
	return r;
}
static void intersections(Fixture *f, NSString *dir) {
	free(f->cells);
	f->cells = calloc(32 * 32 * 32, sizeof(GiCell));
	f->gp.info[0] = 32;
	materials(f);
	leafCell(f->cells + giIndex(10, 10, 10, 32));
	publish(f->g, f->cells, &f->gp);
	TestRay rays[24];
	for (int face = 0; face < 6; face++)
		for (int k = 0; k < 4; k++)
			rays[face * 4 + k] = axisRay(face, (k % 2) ? .75 : .25, k >= 2 ? .75 : .25);
	TestHit *hits = query(f, dir, rays, 24);
	for (int face = 0; face < 6; face++)
		for (int k = 0; k < 4; k++) {
			TestHit h = hits[face * 4 + k];
			if (k == 1)
				check(h.hit.x < 0, "alpha hole passes through both cube faces on all six axes");
			else {
				check(fabs(h.hit.x - 2.5) < 1e-5 && h.hit.y == 3, "opaque leaf texel intersects correct face");
				check(h.color.w == (face % 2 ? 1 : -1) * (face / 2 + 1),
				      "decoded face normal matches CPU ray on both triangles");
				int channel = k == 0 ? 0 : k == 2 ? 1 : 2;
				const float tint[3] = {1.0f, .7f, .5f};
				for (int c = 0; c < 3; c++)
					check(fabs(h.color[c] - (c == channel ? tint[c] : 0)) < 1e-5,
					      "ray-hit texture RGB and tint match independent texel reference");
			}
		}
	free(hits);
	// A two-sided opaque texel must also intersect when starting inside a cutout cube.
	for (int face = 0; face < 6; face++) {
		rays[face] = axisRay(face, .25, .25);
		rays[face].origin[face / 2] = 10.5;
		rays[face].direction[face / 2] *= -1;
	}
	hits = query(f, dir, rays, 6);
	for (int i = 0; i < 6; i++)
		check(fabs(hits[i].hit.x - .5) < 1e-5, "leaf backfaces participate");
	free(hits);
	// A leaf-only section has one geometry (ID 0); this now exercises mixed geometry (ID 1).
	GiCell *wall = f->cells + giIndex(12, 10, 10, 32);
	wall->albedo[3] = 1;
	wall->albedo[0] = .4;
	publish(f->g, f->cells, &f->gp);
	rays[0] = axisRay(0, .75, .25);
	rays[1] = axisRay(0, .25, .25);
	hits = query(f, dir, rays, 2);
	check(hits[0].hit.y == 1 && fabs(hits[0].hit.x - 4.5) < 1e-5, "hole exposes opaque geometry behind it");
	check(hits[1].hit.y == 3 && hits[1].hit.w == 1, "mixed leaf/opaque descriptor offsets");
	free(hits);
	// A long chain of holes must not acquire an arbitrary traversal/retry limit.
	memset(f->cells, 0, 32 * 32 * 32 * sizeof(GiCell));
	for (int x = 2; x < 29; x++)
		leafCell(f->cells + giIndex(x, 10, 10, 32));
	wall = f->cells + giIndex(30, 10, 10, 32);
	wall->albedo[3] = 1;
	publish(f->g, f->cells, &f->gp);
	rays[0] = (TestRay){.origin = {0, 10.75, 10.25, 0}, .direction = {1, 0, 0, 100}};
	hits = query(f, dir, rays, 1);
	check(hits[0].hit.y == 1 && fabs(hits[0].hit.x - 30) < 1e-5,
	      "54 transparent leaf faces cross section boundary without a retry cap");
	free(hits);
	// Texture snapshots survive append/reload while the old scene is still being rendered.
	id<MTLBuffer> old = f->g->current.texels;
	uint32_t opaque[] = {0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff};
	check(mc_gi_details(f->g, f->detail, 6, opaque, 4), "replacement texture upload");
	check(f->g->current.texels == old && f->g->texels != old, "immutable texture snapshot");
	hits = query(f, dir, rays, 1);
	check(hits[0].hit.x == 30, "pending material upload does not mutate visible scene");
	free(hits);
	printf("PASS foliage intersections: all six faces, exact texture/tint, two-sided hits, opaque/cutout offsets, 54 "
	       "transparent faces, section crossing, immutable uploads\n");
}

// High-entropy sections select the same flat representation as the input. Mixed scenes
// combine such sections with exact low-entropy palettes in a single immutable GPU buffer.
static void paletteLayouts(Fixture *f, NSString *dir) {
	const int n = 32;
	const int target = giIndex(16, 10, 8, n);
	const TestRay ray = {.origin = {15.5f, 10.25f, 8.75f, 0}, .direction = {1, 0, 0, 4}};
	for (int mixed = 0; mixed < 2; mixed++) {
		memset(f->cells, 0, n * n * n * sizeof(GiCell));
		for (int z = 0; z < n; z++)
			for (int y = 0; y < n; y++)
				for (int x = 0; x < n; x++) {
					int i = giIndex(x, y, z, n);
					if (!mixed || (x < 16 && y < 16 && z < 16))
						f->cells[i].sky[3] = i + .125f;
				}
		f->cells[target].albedo[3] = 1;
		f->cells[target].albedo[2] = .875f;
		publish(f->g, f->cells, &f->gp);
		GiGrid grid = giGrid(f->g->current.cells.contents);
		check((grid.indices != NULL) == mixed, "adaptive transport layout");
		check(f->g->current.cells.length <= 16 + n * n * n * sizeof(GiCell), "bounded worst-case transport memory");
		for (int i = 0; i < n * n * n; i++)
			check(!memcmp(giGridCell(grid, i), f->cells + i, sizeof(GiCell)),
			      "transport record bytes survive packing");
		TestRay source = ray;
		TestHit *hit = query(f, dir, &source, 1);
		check(hit->hit.z == target && hit->color.z == .875f, "hardware hit uses exact material in either layout");
		free(hit);
	}
	printf("PASS transport records: every byte in dense and mixed sections, bounded high-entropy memory, identical "
	       "GPU hits\n");
}

static void publishSections(Fixture *f) {
	check(mc_gi_chunks_submit(f->g, &f->gp) == 1, "submit updated sections");
	int status = 0;
	for (int i = 0; i < 10000 && status == 0; i++) {
		status = mc_gi_poll_publish(f->g, 1);
		if (!status)
			usleep(1000);
	}
	check(status == 1, "publish updated sections");
}

// Two rays on opposite sides of the triangulation diagonal hit the same material face.
// The cube starts exactly at a section boundary (x=16), and the slab lives in that section.
static void sectionBoundary(Fixture *f, NSString *dir) {
	memset(f->cells, 0, 32 * 32 * 32 * sizeof(GiCell));
	GiCell *cube = f->cells + giIndex(16, 10, 8, 32);
	cube->albedo[3] = 1;
	for (int face = 0; face < 6; face++) {
		cube->faces[face][0] = (face + 1) * .1f;
		cube->faces[face][3] = 1;
	}
	publish(f->g, f->cells, &f->gp);
	TestRay rays[12];
	for (int face = 0; face < 6; face++)
		for (int tri = 0; tri < 2; tri++) {
			int axis = face / 2;
			float sign = face % 2 ? 1 : -1;
			TestRay r = {.origin = {16.5f, 10.5f, 8.5f, 0}, .direction = {0, 0, 0, 4}};
			r.origin[axis] += sign * 1.5f;
			r.direction[axis] = -sign;
			r.origin[(axis + 1) % 3] += tri ? .3f : -.3f;
			r.origin[(axis + 2) % 3] += tri ? -.3f : .3f;
			rays[2 * face + tri] = r;
		}
	TestHit *hits = query(f, dir, rays, 12);
	for (int i = 0; i < 12; i++) {
		int face = i / 2;
		check(hits[i].hit.z == giIndex(16, 10, 8, 32) && fabs(hits[i].hit.x - 1) < 1e-5,
		      "correct section-edge cube hit");
		check(fabs(hits[i].color.x - .1f * (1 + face)) < 1e-5 &&
		          hits[i].color.w == (face % 2 ? 1 : -1) * (face / 2 + 1),
		      "both triangles recover the exact face and normal");
	}
	free(hits);
	GiCell *section = calloc(4096, sizeof(GiCell));
	int partial = giIndex(1, 13, 10, 16);
	section[partial].albedo[3] = 2;
	GiBox box = {.minimum = {1, 13, 10, partial}, .maximum = {2, 13.5, 11, 0}};
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, &box, 1) == 1, "partial section build");
	publishSections(f);
	rays[0] = (TestRay){.origin = {17.25, 14, 10.75, 0}, .direction = {0, -1, 0, 2}};
	rays[1] = (TestRay){.origin = {17.75, 12.5, 10.25, 0}, .direction = {0, 1, 0, 2}};
	hits = query(f, dir, rays, 2);
	for (int i = 0; i < 2; i++)
		check(fabs(hits[i].hit.x - .5f) < 1e-5 && hits[i].hit.y == 2 && hits[i].color.w == (i ? -2 : 2),
		      "slab height and both geometric normals");
	free(hits);
	// Unchanged snapshots preserve all history. Material changes cover the edited cell. A shape box change covers the
	// cells whose boxes changed and the boxes' own extent, when the section was built over the published boxes; built
	// over boxes never published (two rebuilds between publications), it covers the whole section.
	publishSections(f);
	check(f->g->current.changes.minimum.w == 0, "unchanged snapshot preserves history");
	section[giIndex(7, 1, 9, 16)].emission[0] = .25;
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, &box, 1) == 1, "edit one optical cell");
	publishSections(f);
	GiChanges changed = f->g->current.changes;
	check(changed.minimum.w && simd_all(changed.minimum.xyz == (simd_float3){23, 1, 9}) &&
	      simd_all(changed.maximum.xyz == (simd_float3){24, 2, 10}), "precise optical edit bounds");
	box.maximum[1] = 13.75;
	section[giIndex(7, 1, 9, 16)].emission[0] = .5;
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, &box, 1) == 1, "edit mesh and another optical cell");
	publishSections(f);
	changed = f->g->current.changes;
	// The slab's cell (1, 13, 10) and the optical cell (7, 1, 9), section origin x = 16.
	check(changed.minimum.w && simd_all(changed.minimum.xyz == (simd_float3){17, 1, 9}) &&
	      simd_all(changed.maximum.xyz == (simd_float3){24, 14, 11}), "mesh change covers the changed box's cell");
	// A box reaching past its cell (a fence post) counts its whole extent.
	box.maximum[1] = 14.5;
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, &box, 1) == 1, "edit a box past its cell");
	publishSections(f);
	changed = f->g->current.changes;
	check(changed.minimum.w && simd_all(changed.minimum.xyz == (simd_float3){17, 13, 10}) &&
	      simd_all(changed.maximum.xyz == (simd_float3){18, 15, 11}), "mesh change covers the box's extent");
	// Two rebuilds before one publication: the second was built over boxes never published.
	box.maximum[1] = 13.5;
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, &box, 1) == 1, "first of two mesh edits");
	box.maximum[1] = 13.25;
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, &box, 1) == 1, "second of two mesh edits");
	publishSections(f);
	changed = f->g->current.changes;
	check(changed.minimum.w && simd_all(changed.minimum.xyz == (simd_float3){16, 0, 0}) &&
	      simd_all(changed.maximum.xyz == (simd_float3){32, 16, 16}), "mesh change over unpublished boxes invalidates section");
	free(section);
	printf("PASS immutable section revisions: unchanged geometry, single-cell edit, mesh edit bounds and unpublished mesh edits\n");
	printf("PASS packed face metadata: six section-edge normals, both triangles, exact materials, partial-block "
	       "front/back normals\n");
}
// Fallback bodies (ShadeChunkGi.body): a chain's thin post inside its cell is hit on its own faces and missed beside them,
// and a section carrying the most boxes the scan can emit (16 in every cell) builds while one box more is refused.
static void bodies(Fixture *f, NSString *dir) {
	GiCell *section = calloc(4096, sizeof(GiCell));
	int chain = giIndex(4, 4, 4, 16);
	section[chain].albedo[3] = 2;
	GiBox post = {.minimum = {4 + 6.5f / 16, 4, 4 + 6.5f / 16, chain}, .maximum = {4 + 9.5f / 16, 5, 4 + 9.5f / 16, 0}};
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, &post, 1) == 1, "thin body section build");
	publishSections(f);
	TestRay rays[3] = {
		{.origin = {20.5f, 4.5f, 2, 0}, .direction = {0, 0, 1, 4}},
		{.origin = {20.5f, 6, 4.5f, 0}, .direction = {0, -1, 0, 4}},
		{.origin = {20.5f + 3.5f / 16, 4.5f, 2, 0}, .direction = {0, 0, 1, 4}},
	};
	TestHit *hits = query(f, dir, rays, 3);
	check(fabsf(hits[0].hit.x - (2 + 6.5f / 16)) < 1e-5 && hits[0].hit.y == 2 && hits[0].color.w == -3, "thin body's side face");
	check(fabsf(hits[1].hit.x - 1) < 1e-5 && hits[1].hit.y == 2 && hits[1].color.w == 2, "thin body's top face");
	check(hits[2].hit.x < 0, "a ray beside the thin body passes");
	free(hits);
	int most = 4096 * 16;
	GiBox *boxes = calloc(most + 1, sizeof(GiBox));
	for (int cell = 0; cell < 4096; cell++) {
		section[cell].albedo[3] = 2;
		simd_float3 p = {cell % 16, (cell / 16) % 16, cell / 256};
		for (int k = 0; k < 16; k++)
			boxes[cell * 16 + k] = (GiBox){.minimum = {p.x + k / 16.f, p.y, p.z, cell}, .maximum = {p.x + (k + .5f) / 16, p.y + 1, p.z + 1, 0}};
	}
	boxes[most] = boxes[0];
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, boxes, most) == 1, "a section of 16 boxes in every cell builds");
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, boxes, most + 1) == 0, "one box more is refused");
	memset(section, 0, 4096 * sizeof(GiCell));
	check(mc_gi_chunk_put(f->g, 1, 0, 0, section, NULL, 0) == 1, "empty the section again");
	free(boxes);
	free(section);
	printf("PASS fallback bodies: a thin post's faces, the most boxes a section takes\n");
}
static void farScene(Fixture *f, NSString *dir) {
	const int n = 96;
	free(f->cells);
	f->cells = calloc(n * n * n, sizeof(*f->cells));
	check(f->cells != NULL, "extended fixture cells");
	f->gp.info[0] = n;
	GiCell *wall = f->cells + giIndex(89, 48, 48, n);
	wall->albedo[3] = 1;
	wall->albedo[0] = .875;
	for (int i = 0; i < 10; i++) {
		GiCell *lamp = f->cells + giIndex(3 + i * 9, 48, 55, n);
		lamp->emission[0] = .8f;
		if (i == 2) lamp->albedo[3] = 1;
	}
	f->cells[giIndex(90, 91, 92, n)].sky[2] = 1;
	publish(f->g, f->cells, &f->gp);
	// Compare the sparse scene publication byte-for-byte with a complete
	// ordered scan, including surface masks, normalized CDFs and absorbers.
	GiScene *current = &f->g->current;
	GiAbsorbers expectedBounds = {};
	uint32_t expectedLights = 0, expectedArea = 0;
	id<MTLBuffer> full = giLightBuffer(f->ctx.device,giGrid(current->cells.contents),n,current->details.contents,
	                                  current->details.length/sizeof(GiDetail),&expectedLights,&expectedArea,&expectedBounds,NULL);
	GiScene reference = {.lights=full,.params=current->params,.lightCount=expectedLights,.areaLightCount=expectedArea};
	giBuildLightBins(f->ctx.device,&reference,giGrid(current->cells.contents));
	check(full && current->lightCount == expectedLights && current->areaLightCount == expectedArea &&
	      expectedArea == 1 && expectedLights == 10 && !memcmp(full.contents,current->lights.contents,full.length) &&
	      !memcmp(&expectedBounds,&current->absorbers,sizeof(expectedBounds)), "sparse and complete light publication agree");
	[reference.lightBins release];
	[reference.lightReferences release];
	[full release];
	check(f->g->current.binCount > 1, "bounded emitter distributions cover extended coordinates");
	check(f->g->current.absorbers.maximum.x == 91, "extended glass bounds");
	TestRay ray = {.origin = {48, 48.25, 48.75, 0}, .direction = {1, 0, 0, 96}};
	TestHit *hit = query(f, dir, &ray, 1);
	check(fabs(hit->hit.x - 41) < 1e-6 && hit->hit.z == giIndex(89, 48, 48, n) && hit->color.x == .875,
	      "trace beyond 64-block scene perimeter");
	free(hit);
	printf("PASS 96-block volume: 216 sections, distant material at 41 blocks, outer absorbers and emitter bins\n");
}
static void architecture(Fixture *f, NSString *dir) {
	// A physical gap separates two finite rails. An alpha aperture opens through the low rail.
	const int n = 32, x = 10, y = 10, z = 10;
	memset(f->cells, 0, n * n * n * sizeof(GiCell));
	GiCell *section = calloc(4096, sizeof(GiCell));
	check(section != NULL, "architecture section allocation");
	GiCell *cell = section + giIndex(x, y, z, 16);
	cell->albedo[3] = 2;
	cell->sky[2] = -1;
	cell->sky[3] = 2;
	section[giIndex(12, y, z, 16)].albedo[3] = 1;
	GiModelFace rails[] = {
	    {.minimum = {8192, 0, 0}, .maximum = {8192, 12288, 32768}, .flags = 8, .material = 2},
	    {.minimum = {16384, 20480, 0}, .maximum = {16384, 32768, 32768}, .flags = 0, .material = 2}};
	uint32_t texels[] = {0xffff0000, 0x00000000, 0xff00ff00, 0xff0000ff};
	GiDetail texture = {.u = {0, 0, 1, 0}, .v = {0, 1, 0, 0}, .texture = {0, 2, 2, 0}, .mean = {.33, .33, .33, 0}};
	check(mc_gi_details(f->g, &texture, 1, texels, 4), "architecture materials");
	for (int sz = 0; sz < 2; sz++)
		for (int sy = 0; sy < 2; sy++)
			for (int sx = 0; sx < 2; sx++) {
				const GiCell *data = (!sx && !sy && !sz) ? section : f->cells;
				check(mc_gi_chunk_put_models(f->g, sx, sy, sz, data, NULL, 0, rails, 2) > 0, "baked section upload");
			}
	check(mc_gi_chunks_submit(f->g, &f->gp), "architecture TLAS");
	int status = 0;
	for (int i = 0; i < 10000 && !status; i++) {
		status = mc_gi_poll_publish(f->g, 1);
		if (!status)
			usleep(1000);
	}
	check(status == 1, "architecture publication");
	TestRay rays[4];
	const float yz[4][2] = {{.2, .25}, {.2, .75}, {.5, .25}, {.8, .75}};
	for (int i = 0; i < 4; i++)
		rays[i] = (TestRay){.origin = {8, y + yz[i][0], z + yz[i][1], 0}, .direction = {1, 0, 0, 7}};
	TestHit *h = query(f, dir, rays, 4);

	check(h[0].hit.y == 2 && fabs(h[0].hit.x - 2.25) < 1e-5 && fabs(h[0].color.x - 1) < 1e-5 && h[0].color.y == 0,
	      "cutout rail keeps actual depth and unmodified material texel");
	check(h[1].hit.y == 1 && fabs(h[1].hit.x - 4) < 1e-5, "alpha aperture reaches the donor");
	check(h[2].hit.y == 1 && fabs(h[2].hit.x - 4) < 1e-5, "physical opening between rails reaches donor");
	check(h[3].hit.y == 2 && fabs(h[3].hit.x - 2.5) < 1e-5 && fabs(h[3].color.z - 1) < 1e-5 && h[3].color.w == -1,
	      "opaque rail keeps separate planar depth, normal and authored UVs");
	printf(
	    "ARCHITECTURE depths=%.3f,%.3f,%.3f,%.3f opaque rail, alpha aperture, geometric aperture and colored rail\n",
	    h[0].hit.x, h[1].hit.x, h[2].hit.x, h[3].hit.x);
	free(h);
	free(section);
}

// The terrain shader's height weight of a rooted plant's corner (own/terrain.metal ownSway, ptgi_plant_sway.metal; issue #76):
// a full-height cross (|dy| >= 0.95) bends from its foot, a shorter piece of a 3D model by its height over its block's floor.
// opposite: the y of the quad's diagonally opposite corner; k: the foliage class (2 = a single plant).
static float plantWeight(float y, float opposite, int k) {
	float dy = y - opposite, yq = fminf(y, opposite), yhi = fmaxf(y, opposite), base = yq - floorf(yq);
	if (k == 2 && fabsf(base - .25f) < .04f && fabsf(fabsf(dy) - .75f) < .04f)
		return 0;
	float blockFloor = yq - base, floorY = blockFloor + (base >= .78f && yhi > blockFloor + 1.001f ? 1 : 0);
	float h = fabsf(dy) >= .95f ? (dy > 0 ? 1 : 0) : fminf(1, fmaxf(0, y - floorY));
	float hw = k == 3 ? .5f * h : k == 4 ? .5f + .5f * h : h;
	return hw * hw;
}
static simd_float3 plantPush(simd_float3 p, simd_float3 center, float radius, float height) {
	simd_float2 r = p.xz - center.xz;
	float dist = simd_length(r), t = fminf(1, fmaxf(0, (dist - .1f) / (radius - .1f)));
	float f = 1 - t * t * (3 - 2 * t);
	f *= f * (3 - 2 * f);
	simd_float2 a = dist > .001 ? r / dist : (simd_float2){1, 0};
	return p + (simd_float3){a.x * .55f, -.25f, a.y * .55f} * f * height;
}
static bool cpuPlantRay(simd_float3 ro, simd_float3 rd, simd_float3 v0, simd_float3 v1, simd_float3 v2,
						simd_float3 *bary) {
	simd_float3 e1 = v1 - v0, e2 = v2 - v0, h = simd_cross(rd, e2);
	float det = simd_dot(e1, h);
	if (det < .00001f)
		return false;
	float inv = 1 / det;
	simd_float3 s = ro - v0, q = simd_cross(s, e1);
	float u = simd_dot(s, h) * inv, v = simd_dot(rd, q) * inv, d = simd_dot(e2, q) * inv;
	if (u < 0 || v < 0 || u + v > 1 || d < 0)
		return false;
	*bary = (simd_float3){u, v, d};
	return true;
}
// bottom, height: the card's foot (block y 10 + bottom) and its height. A full-height cross offset down like short grass,
// and a 3D model's shorter piece standing in its block (issue #76: the earlier rule held it still).
static void movingMeadow(Fixture *f, NSString *dir, bool mirrored, float bottom, float height) {
	char err[4096] = {0};
	GiPixel *pixel = mc_gipixel_new(&f->ctx, fixtureShaders(dir).UTF8String, err, sizeof(err));
	check(pixel != NULL, err);
	GiScene original = f->g->current;
	enum { N = 2 * 15 * 15 };
	simd_float3 previous[4];
	for (int frame = 0; frame < 9; frame++) {
		simd_float3 camera = {10.f + frame, .5f + 10, 8.f + frame};
		if (frame == 6)
			camera = (simd_float3){40, 10.5, 11};
		simd_float3 pusher = {frame % 2 ? 11.5f : 9.7f, 10, frame % 2 ? 11.5f : 10.f};
		float sway[60] = {0};
		sway[4] = 1;
		sway[5] = 1;
		sway[12] = 1;
		sway[13] = 1;
		sway[14] = 1;
		sway[15] = 1;
		sway[16] = pusher.x - camera.x;
		sway[17] = pusher.y - camera.y;
		sway[18] = pusher.z - camera.z;
		sway[19] = 1.6;
		sway[48] = 2;
		if (frame >= 3 && frame != 4) {
			sway[0] = .57;
			sway[1] = .81;
			sway[3] = .29;
			sway[7] = 1.7;
			sway[9] = .27;
			sway[14] = 0;
		}
		if (frame == 4)
			memset(sway, 0, sizeof(sway));
		GiPixelParams p = {0};
		p.grid = (simd_float4){-camera.x, -camera.y, -camera.z, 32};
		GiScene view = original;
		check(giWindPose(pixel, &view, &p, mc_frame_cmd(&f->enc), sway), "wind GPU refit");
		if (mirrored) {
			check(((GiWindSource *)view.windSources[0])->paired == 1, "certified mirror pair");
			GiWindSlot *slot = pixel->windSlots[0];
			GiWindLeaf *leaf = slot->workingLeaves[0];
			check(leaf->useFold == (frame == 4 || frame == 5 || frame == 8),
				  "fold only affine poses, with a transition frame after localized push");
		}
		f->g->current = view;
		float y0 = 10 + bottom, y1 = y0 + height;
		simd_float3 rest[4] = {{10.2, y0, 10.25}, {11.2, y0, 11.25}, {11.2, y1, 11.25}, {10.2, y1, 10.25}};
		simd_float3 point[4];
		for (int k = 0; k < 4; k++) {
			if (!frame)
				previous[k] = rest[k];
			float w = plantWeight(rest[k].y, rest[(k + 2) & 3].y, 2);
			if (frame < 3) {
				point[k] = plantPush(rest[k], pusher, 1.6, w);
				continue;
			}
			if (frame == 4) {
				point[k] = rest[k];
				continue;
			}
			uint32_t hash = (10u * 73856093u) ^ (10u * 19349663u);
			hash = (hash ^ (hash >> 13)) * 1274126177u;
			float ph = (hash >> 16) * (6.2831853f / 65536.f);
			float front = .5f + .5f * sinf(sway[7] - 10.7f * 6.2831853f / 24.f);
			float wob = sinf(sway[1] + ph) + .4f * sinf(sway[3] + 2 * ph);
			float dist = simd_length(rest[k] - camera);
			float t = fminf(1, fmaxf(0, (dist - 24) / 24));
			float weight = w * sway[9] * (1 - t * t * (3 - 2 * t));
			point[k] = rest[k] + weight * (simd_float3){.3f + .7f * front * front + .3f * wob, 0,
														.3f * sinf(sway[0] + 1.7f * ph)};
		}
		int face[2][6] = {{0, 1, 2, 0, 2, 3}, {1, 3, 2, 1, 0, 3}};
		TestRay rays[N];
		float expected[N], channel[N], shadeNormal[N];
		for (int i = 0; i < N; i++) {
			int sign = i < 225 ? 1 : -1;
			float y = 9.82f + ((i % 15) + .371f) * .074f, z = 10.08f + (((i / 15) % 15) + .217f) * .096f;
			simd_float3 ro = {sign > 0 ? 8 : 13, y, z}, rd = {sign, 0, 0};
			rays[i] = (TestRay){.origin = {ro.x, ro.y, ro.z, 0}, .direction = {rd.x, rd.y, rd.z, 8}};
			expected[i] = -1;
			channel[i] = 0;
			for (int s = 0; s < 2; s++)
				for (int t = 0; t < 2; t++) {
					int *v = &face[s][3 * t];
					simd_float3 b;
					if (!cpuPlantRay(ro, rd, point[v[0]], point[v[1]], point[v[2]], &b))
						continue;
					float u = (rest[v[0]].x - 10.2f) * (1 - b.x - b.y) + (rest[v[1]].x - 10.2f) * b.x +
							  (rest[v[2]].x - 10.2f) * b.y;
					if ((s == 0 && u < .5f) || (s == 1 && u >= .5f)) {
						expected[i] = b.z;
						simd_float3 normal =
							simd_normalize(simd_cross(point[v[1]] - point[v[0]], point[v[2]] - point[v[0]]));
						shadeNormal[i] = simd_dot(normal, (simd_float3){1, 2, 3});
						channel[i] = (s == 0 || mirrored) ? .5f : 1.f;
					}
				}
		}
		GiGeometry meta = ((GiGeometry *)view.instances.contents)[0];
		GiWindSource *source = view.windSources[0];
		NSUInteger word = (meta.info.x + source->firstVertex / 6) * 32 + meta.info.w;
		id<MTLBuffer> flow = [f->ctx.device newBufferWithLength:128 options:MTLResourceStorageModeShared];
		id<MTLBlitCommandEncoder> blit = [mc_frame_cmd(&f->enc) blitCommandEncoder];
		[blit copyFromBuffer:view.faces sourceOffset:word * 2 toBuffer:flow destinationOffset:0 size:128];
		[blit endEncoding];
		TestHit *hit = query(f, dir, rays, N);
		unsigned hits = 0, mismatched = 0;
		float maxDepth = 0, maxRgb = 0, maxMotion = 0, maxNormal = 0;
		for (int s = 0; s < 2; s++)
			for (int k = 0; k < 6; k++)
				for (int axis = 0; axis < 3; axis++) {
					int v = face[s][k];
					float expectedMotion = point[v][axis] - previous[v][axis];
					float got = ((__fp16 *)flow.contents)[s * 32 + 14 + k * 3 + axis];
					maxMotion = fmaxf(maxMotion, fabsf(expectedMotion - got));
				}
		[flow release];
		memcpy(previous, point, sizeof(previous));
		for (int i = 0; i < N; i++) {
			if ((hit[i].hit.x > 0) != (expected[i] > 0))
				mismatched++;
			if (expected[i] <= 0 || hit[i].hit.x <= 0)
				continue;
			hits++;
			maxDepth = fmaxf(maxDepth, fabsf(expected[i] - hit[i].hit.x));
			maxNormal = fmaxf(maxNormal, fabsf(shadeNormal[i] - hit[i].color.w));
			maxRgb = fmaxf(maxRgb, fabsf(((i < 225 || mirrored) ? hit[i].color.x : hit[i].color.z) - channel[i]));
		}
		printf("POSED_PLANTS%s frame %d exact hits %u/%d mismatches %u max distance %.7f max color %.5f max velocity "
			   "%.7f max normal %.5f\n",
			   height < .95f ? " (3D piece)" : "", frame, hits, N, mismatched, maxDepth, maxRgb, maxMotion, maxNormal);
		check(hits > 35 && !mismatched && maxDepth < .00004 && maxRgb < .00001 && maxMotion < .0004 && maxNormal < .05,
			  "posed rays match independent camera, movement, alpha and hit UV");
		free(hit);
		f->g->current = original;
	}
	mc_gipixel_free(pixel);
}
static void meadow(Fixture *f, NSString *dir, bool mirrored, bool piece) {
	// One front/back sprite pair on a single diagonal, offset to an adjacent
	// voxel. Opposite winding uses a different material and asymmetric alpha.
	// piece: the card is a 3D model's piece instead, 0.75 high and standing 0.1 above its block's floor.
	const int x = 10, y = 10, z = 10, n = 32;
	GiCell *section = calloc(4096, sizeof(GiCell));
	memset(f->cells, 0, n * n * n * sizeof(GiCell));
	GiCell *cell = section + giIndex(x, y, z, 16);
	cell->albedo[3] = 2;
	cell->sky[2] = -1;
	cell->sky[3] = 2;
	cell->faces[0][0] = .2;
	cell->faces[0][1] = piece ? .1 : -.15;
	cell->faces[0][2] = .25;
	cell->faces[0][3] = -1;
	cell->faces[1][0] = .5;
	cell->faces[1][1] = .75;
	cell->faces[1][2] = 1;
	cell->faces[1][3] = 2;
	cell->sky[0] = 1;
	uint16_t top = piece ? 24576 : 32768;
	GiModelFace sheet[] = {
		{.minimum = {0, 0, 0}, .maximum = {32768, top, 32768}, .flags = 8 | 6 | 32, .material = 2},
		{.minimum = {0, 0, 0}, .maximum = {32768, top, 32768}, .flags = 8 | 6 | 64, .material = 3}};
	GiDetail details[2] = {{.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .texture = {0, 2, 1, 0}, .mean = {1, 1, 1, 0}},
						   {.u = {1, 0, 0, 0}, .v = {0, 1, 0, 0}, .texture = {2, 2, 1, 0}, .mean = {1, 1, 1, 0}}};
	uint32_t colors[] = {0xffff0000, 0x00000000, 0x00000000, 0xff0000ff};
	if (mirrored) {
		// A solid in the same section forces separate opaque and cutout geometries.
		section[giIndex(2, 2, 2, 16)].albedo[3] = 1;
		sheet[0].flags |= 128;
		sheet[1].flags |= 256;
		cell->faces[2][3] = 1;
		details[1].u = (simd_float4){-1, 0, 0, 1};
		details[1].texture.x = 0;
	}
	check(mc_gi_details(f->g, details, 2, colors, 4), "meadow material map");
	for (int sz = 0; sz < 2; sz++)
		for (int sy = 0; sy < 2; sy++)
			for (int sx = 0; sx < 2; sx++)
				check(mc_gi_chunk_put_models(f->g, sx, sy, sz, (!sx && !sy && !sz) ? section : f->cells, NULL, 0, sheet,
											 2) > 0,
					  "meadow section build");
	check(mc_gi_chunks_submit(f->g, &f->gp), "meadow TLAS");
	int status = 0;
	for (int i = 0; i < 10000 && !status; i++) {
		status = mc_gi_poll_publish(f->g, 1);
		if (!status)
			usleep(1000);
	}
	check(status == 1, "meadow publication");
	TestRay r[4];
	for (int k = 0; k < 4; k++) {
		float u = k & 1 ? .8 : .2;
		int sign = k < 2 ? 1 : -1;
		r[k] = (TestRay){.origin = {x + .2f + u - sign * 2, y + (piece ? .5f : .1f), z + .25f + u, 0}, .direction = {sign, 0, 0, 5}};
	}
	TestHit *h = query(f, dir, r, 4);
	for (int k = 0; k < 4; k++)
		printf("PLANT_RAY %d %.4f %.4f %.4f %.4f\n", k, h[k].hit.x, h[k].color.x, h[k].color.y, h[k].color.z);
	bool red = h[0].hit.y == 2 && fabs(h[0].color.x - .5) < .0001;
	bool blue = h[3].hit.y == 2 && (mirrored ? fabs(h[3].color.x - .5) : fabs(h[3].color.z - 1)) < .0001;
	check(red && blue && h[1].hit.x < 0 && h[2].hit.x < 0,
		  "alpha and material match the camera-facing sides of the planted card");
	check(fabs(h[0].hit.x - 2) < .0001 && fabs(h[3].hit.x - 2) < .0001, "seed-offset plant distance");
	printf("PASS seeded two-sided meadow card: sided alpha, biome RGB, exact distance outside owner voxel\n");
	movingMeadow(f, dir, mirrored, piece ? .1f : -.15f, piece ? .75f : 1);
	free(h);
	free(section);
}
int main(int argc, char **argv) {
	@autoreleasepool {
		check(argc == 2, "shader directory argument");
		Fixture f = {0};
		f.ctx.device = MTLCreateSystemDefaultDevice();
		check(f.ctx.device != nil, "Metal device");
		f.ctx.queue = [f.ctx.device newCommandQueue];
		f.enc.ctx = &f.ctx;
		char error[4096] = {0};
		f.g = mc_gi_new(&f.ctx, error, sizeof(error));
		check(f.g != NULL, error);
		intersections(&f, [NSString stringWithUTF8String:argv[1]]);
		architecture(&f, [NSString stringWithUTF8String:argv[1]]);
		meadow(&f, [NSString stringWithUTF8String:argv[1]], false, false);
		meadow(&f, [NSString stringWithUTF8String:argv[1]], true, false);
		meadow(&f, [NSString stringWithUTF8String:argv[1]], false, true);
		paletteLayouts(&f, [NSString stringWithUTF8String:argv[1]]);
		sectionBoundary(&f, [NSString stringWithUTF8String:argv[1]]);
		bodies(&f, [NSString stringWithUTF8String:argv[1]]);
		farScene(&f, [NSString stringWithUTF8String:argv[1]]);
		mc_gi_free(f.g);
		free(f.cells);
		[f.ctx.queue release];
		[f.ctx.device release];
	}
	return 0;
}
