// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Traced light for things without a receiver in the trace grid, a preview behind mcopt.shade.ptgi.test.translucents
// (docs/dev/PTGI_ISOLATION.md, mcgitranslucent.h). Stained glass, ice, slime, honey, the water's surface and particles are
// drawn after composition, so they have no guide and kept the raster's flat sky and block light next to traced walls.
//
// gi_translucent_volume: an ambient cube of the light a diffuse surface would receive, one texel per block over
// GI_TRANSLUCENT_BLOCKS around the camera (mcgitranslucent.h moves it with the camera and the texels with it), six slabs
// stacked along z, the first texel of one more slice holding the volume's corner in grid-local blocks (slab a holds the face looking along axis a: -X +X -Y +Y
// -Z +Z). It holds what composition gives an opaque receiver in place of the raster's ambient, fill and block light: block
// light, sky light and bounce, as the water mirror's corner cache gathers them (one direct-light sample and one diffuse
// path per estimate, seeded by the texel's world position, its face and the estimate's number), never the direct sun,
// which every surface keeps from the raster with its shadow map. rgb is the mean light per unit albedo before exposure, a 1
// where the texel's cell is open and has an estimate, both 0 in a solid cell (the fragment divides by a, so solid cells
// take no part in the trilinear sample). A frame refreshes one face of every texel, the face turning with the frame, into
// a running mean of up to GI_TRANSLUCENT_CAP estimates (count in the second texture); a new volume, a reset or a moved near
// grid estimates all six faces anew. On the frame that publishes a lamp placed, removed or switched (mcgitranslucent.h, from
// the scene's changed emitters), every texel the change can account for a twentieth or more of the light at (the change's
// power over the squared distance, against the texel's mean over its faces; no sight test, a restart only costs noise)
// estimates its six faces anew too, so glass, water and smoke follow a lamp as fast as the walls do. The translucent terrain variant (function constant 66) and the particles' GI variant
// read it through giTranslucentLight (ptgi_guides.metal).
struct GiTranslucentVolume {
	int4 origin; // xyz the volume's corner in grid-local blocks, w 1: estimate every face anew this frame, 2: add an
	             // estimate to every face's running mean (the young prior's warm-up after a new volume, mcgiyoung.h)
	uint4 size;  // x texels per axis, y the frame's number, z the running mean's cap, w changed lamps this frame (5: more)
	float4 edits[4]; // up to four changed lamps: grid-local cell, w the luminance of the change; with more, 0 and 1 a box
	int4 shift;      // xyz the volume's move since the last frame in texels, w bit 0: carry the texels over from the last
	                 // volume, bit 1: estimate each face at the cell's side it faces away from (the young prior's surfaces),
	                 // bit 2: only glass reads it (mcopt.shade.ptgi.test.paneLight without the translucents preview: the
	                 // corner texel's w is 2, giTranslucentFaceLight in ptgi_guides.metal), bit 3: and only near glass
	                 // (no young prior), so texels with no glass within a cell are not estimated, bit 4: but those within bits
	                 // 8-15 half blocks of the camera on every axis are (mcopt.shade.handInScene: the first-person hand reads them)
};
constant float GI_TRANSLUCENT_EDIT_SHARE = .05;
// Whether a lamp change can account for at least GI_TRANSLUCENT_EDIT_SHARE of the light at the texel whose faces hold `held`
// (the mean over its six faces) at centre `origin`.
static bool giTranslucentEdited(constant GiTranslucentVolume &v, float3 origin, float held) {
	if (v.size.w > 4) {
		float3 outside = max(max(v.edits[0].xyz - origin, origin - v.edits[1].xyz), 0.0);
		return length(outside) < 12;
	}
	float reach = 0;
	for (uint i = 0; i < v.size.w; i++) {
		float3 d = origin - (v.edits[i].xyz + .5);
		reach += v.edits[i].w / max(dot(d, d), .25);
	}
	return reach > GI_TRANSLUCENT_EDIT_SHARE * (held + 1e-3);
}
// One estimate of the light reaching a face of normal `normal` at `origin`: one direct-light sample and one diffuse path.
static float3 giTranslucentEstimate(float3 origin, float3 normal, uint seed, uint index, device const ushort *faces, GiGrid cells,
                                    constant GiPixelParams &p, device const GiGeometry *geometry, device const GiDetail *details,
                                    device const uint *texels, thread const GiLightSampler &sampler, GiAcceleration scene,
                                    intersection_function_table<triangle_data, instancing> alpha, constant GiAbsorbers &absorbers) {
	uint rng = giHash(seed ^ giHash(index + 0x51ed27u));
	float3 light = 0;
	if (p.settings.w > .5)
		light += giDirectLights(origin, normal, scene, cells, sampler, p, GiPortalGuide{}, rng, absorbers, alpha);
	float3 d;
	float pdf;
	float3 weight = giSampleScatter(origin, normal, GiPortalGuide{}, GiScatter{}, giPrimarySample(seed, index), rng, d, pdf);
	if (any(weight > 0))
		light += weight * giPixelIncoming(origin, normal, d, scene, faces, cells, sampler, p, geometry, pdf, rng, absorbers, alpha,
		                                  details, texels, GiLocalScene{});
	return giStoredRadiance(max(light, 0.0));
}
// 1 a glass block, 2 a glass pane, 0 anything else (or outside the grid). A stained or tinted block marks its cell (sky.z 1)
// and a stained or waterlogged pane its own (3); clear glass, dry clear panes and the colourless stained glasses leave the
// cell empty, so the glass kinds by block state id (ShadeGiMaterials.glassIds: a count word, then a byte per id, bits 0-1
// block 1 or pane 2) name them, as for the traced glass mirror.
static uint giTranslucentGlass(GiGrid cells, uint side, int3 cell, device const uint *ids) {
	if (any(cell < 0) || any(cell >= int(side))) return 0;
	device const GiCell &c = cells[giIndex(uint3(cell), side)];
	if (c.sky.z == 1) return 1;
	if (c.sky.z == 3) return 2;
	if (c.sky.z != 0 || c.albedo.w != 0 || !(c.sky.y >= 0 && c.sky.y < float(ids[0]))) return 0;
	return reinterpret_cast<device const uchar *>(ids + 1)[uint(c.sky.y)] & 3u;
}
kernel void gi_translucent_volume(
    GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]], device const uint *cellStorage [[buffer(2)]],
    constant GiPixelParams &p [[buffer(3)]], device const GiLight *lights [[buffer(4)]], constant uint4 &lightCounts [[buffer(6)]],
    device const GiGeometry *geometry [[buffer(8)]], intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
    device const GiLightBin *bins [[buffer(12)]], device const GiLightReference *references [[buffer(13)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], constant int4 &worldOrigin [[buffer(15)]],
    constant GiTranslucentVolume &v [[buffer(16)]], device const uint *glassIds [[buffer(18)]], texture2d<half> skyEnvironment [[texture(22)]],
    constant float &leafShare [[buffer(17), function_constant(GI_LEAF_LIGHT)]],
    texture3d<half, access::read_write> light [[texture(0)]], texture3d<half, access::read_write> count [[texture(1)]],
    texture3d<half, access::read> lastLight [[texture(2)]], texture3d<half, access::read> lastCount [[texture(3)]],
    uint3 id [[thread_position_in_grid]]) {
	uint n = v.size.x;
	if (any(id >= uint3(n))) return;
	uint side = uint(p.grid.w);
	int3 cell = v.origin.xyz + int3(id);
	GiGrid cells = giGrid(cellStorage);
	bool open = all(cell >= 0) && all(cell < int(side)) && cells[giIndex(uint3(cell), side)].albedo.w == 0;
	int3 world = worldOrigin.xyz + cell;
	uint place = giHash(uint(world.x) ^ giHash(uint(world.y) ^ giHash(uint(world.z) + 0x2c1b3c6du)));
	GiLightSampler sampler{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
	                       nullptr, nullptr, nullptr, nullptr, nullptr};
	if (GI_LEAF_LIGHT) sampler.leafTransmit = leafShare;
	float3 origin = float3(cell) + .5;
	if (all(id == 0)) light.write(half4(half3(float3(v.origin.xyz)), (v.shift.w & 4) ? 2 : 1), uint3(0, 0, 6 * n));
	// The slices after the corner's: 1 where the cell is a glass block (giGlassBlockFace, ptgi_guides.metal), every frame.
	light.write(half4(giTranslucentGlass(cells, side, cell, glassIds) == 1u ? 1 : 0, 0, 0, 0), uint3(id.x, id.y, 6 * n + 1 + id.z));
	// Bit 3 (glass alone reads the volume, and no young prior): a texel with no glass block or pane within one cell is read
	// by no glass face (a pane's face reads its own cell and the cells beside it, a block's face the cells around the one in
	// front of it), nor one more than ten blocks off the camera on an axis (glass faces read the volume only within
	// GI_PANE_FAR, 8 blocks, giTranslucentFaceLight). It is not estimated: all six faces 0 with a validity and a count of 0,
	// every frame, so it holds nothing stale when it is needed again (then all six faces are estimated at once). The stage
	// then costs in proportion to the glass near the camera.
	// Bit 4: the texels the first-person hand can read, within its reach of the camera, are estimated without the glass test.
	if (v.shift.w & 8) {
		float3 off = abs(origin + p.grid.xyz);
		bool far = !((v.shift.w & 16) && max3(off.x, off.y, off.z) <= .5 * float((v.shift.w >> 8) & 255));
		for (int k = 0; k < 27 && far && max3(off.x, off.y, off.z) <= 10.5; k++)
			far = giTranslucentGlass(cells, side, cell + int3(k % 3, (k / 3) % 3, k / 9) - 1, glassIds) == 0u;
		if (far || !open) {
			for (uint face = 0; face < 6; face++) {
				light.write(half4(0), uint3(id.x, id.y, id.z + face * n));
				count.write(half4(0), uint3(id.x, id.y, id.z + face * n));
			}
			return;
		}
	}
	bool anew = v.origin.w == 1;
	// The volume moved with the camera: this texel's estimates come over from where it lay in the last volume, if it did.
	if (!anew && (v.shift.w & 1)) {
		int3 from = int3(id) + v.shift.xyz;
		anew = any(from < 0) || any(from >= int(n));
		for (uint face = 0; face < 6 && !anew; face++) {
			uint3 at = uint3(id.x, id.y, id.z + face * n), was = uint3(from.x, from.y, from.z + int(face * n));
			light.write(lastLight.read(was), at);
			count.write(lastCount.read(was), at);
		}
		light.fence();
		count.fence();
	}
	if (!anew && open && v.size.w > 0) {
		float held = 0;
		for (uint face = 0; face < 6; face++) held += dot(float3(light.read(uint3(id.x, id.y, id.z + face * n)).rgb), float3(.2126, .7152, .0722));
		anew = giTranslucentEdited(v, origin, held / 6);
	}
	// (bit 3: a texel just come near glass or the camera holds counts of 0, see above; it estimates all six faces at once)
	bool every = anew || v.origin.w == 2 || ((v.shift.w & 8) && count.read(id).r == 0.0h);
	uint first = every ? 0u : (v.size.y + place) % 6u, last = every ? 6u : first + 1u;
	for (uint face = first; face < last; face++) {
		uint3 at = uint3(id.x, id.y, id.z + face * n);
		if (!open) {
			light.write(half4(0), at);
			count.write(half4(0), at);
			continue;
		}
		float3 normal = 0;
		normal[face >> 1] = (face & 1u) ? 1 : -1;
		uint seed = place ^ giHash(face + 0x9e3779b9u);
		// The estimate's number: how often this face was refreshed, which the frame's number gives without reading back.
		uint index = v.origin.w == 2 ? (v.size.y | 0x80000000u) : v.size.y / 6u; // (warm-up frames: one number each)
		// (bit 1: the face's light where a surface facing that way would lie, a hair inside the open cell, for the young prior)
		float3 from = (v.shift.w & 2) ? origin - .49 * normal : origin;
		float3 estimate = giTranslucentEstimate(from, normal, seed, index, faces, cells, p, geometry, details, texels, sampler,
		                                        scene, alpha, absorbers);
		float held = anew ? 0 : float(count.read(at).r);
		float next = min(held + 1, float(max(v.size.z, 1u)));
		float3 mean = held > 0 ? float3(light.read(at).rgb) : estimate;
		mean += (estimate - mean) / next;
		light.write(half4(half3(giStoredRadiance(mean)), 1), at);
		count.write(half4(half(next)), at);
	}
}
