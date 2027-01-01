// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Terrain receivers have six snapped face normals. Pack the face and foliage flag alongside
// 11 bits of edge coverage in a finite, non-subnormal half. Zero is an invalid guide.
static inline half giPackGuide(half3 normal, float coverage, bool foliage) {
	uint axis = normal.x != 0.0h ? 0u : normal.y != 0.0h ? 1u : 2u;
	uint face = axis * 2u + uint(normal[axis] < 0.0h);
	uint band = 1u + face + (foliage ? 6u : 0u);
	uint weight = uint(round(saturate(coverage) * 2047.0));
	return as_type<half>(ushort((band << 11u) | weight));
}

// Non-axis-aligned entity surfaces use both hemispheres of a 7+7-bit octahedral normal.
// The negative, normal half range is disjoint from all terrain guide encodings.
static inline half giPackEntityNormal(float3 n) {
	float2 oct = n.xy / (abs(n.x) + abs(n.y) + abs(n.z));
	if (n.z < 0.0) oct = (1.0 - abs(oct.yx)) * select(float2(-1), float2(1), oct >= 0.0);
	uint2 q = uint2(round(saturate(oct * .5 + .5) * 127.0));
	return as_type<half>(ushort(0x8400u + q.x + (q.y << 7u)));
}

// Polished surfaces reuse otherwise unassigned positive half values. Eight bits of
// range falloff are sufficient for blending at the edge of the traced region.
static inline half giPackMirrorGuide(half3 normal, float coverage) {
	uint axis = normal.x != 0 ? 0u : normal.y != 0 ? 1u : 2u;
	uint face = axis*2 + uint(normal[axis] < 0);
	return as_type<half>(ushort(0x6800u + (face << 8) + uint(round(saturate(coverage) * 255))));
}
// Rough labPBR metals (mcopt.shade.ptgi.test.roughReflections) take the unused range 0x7800-0x7bff: face, a 4-bit
// roughness code and 3 bits of coverage. Every other decoder reads band 15 there and treats the texel as no receiver;
// only the rough-reflection passes (ptgi_rough_reflections.metal) read it. Code 0 is as polished as the mirror pass.
static inline half giPackRoughGuide(half3 normal, float coverage, float rough) {
	uint axis = normal.x != 0 ? 0u : normal.y != 0 ? 1u : 2u;
	uint face = axis*2 + uint(normal[axis] < 0);
	uint code = uint(clamp(round((rough - .075) * (15.0 / .925)), 0.0, 15.0));
	return as_type<half>(ushort(0x7800u + (face << 7) + (code << 3) + uint(round(saturate(coverage) * 7))));
}
static inline half giPackFarGuide(half3 n, float coverage, bool foliage) {
	uint axis = n.x != 0.0h ? 0u : n.y != 0.0h ? 1u : 2u;
	uint band = axis * 2u + uint(n[axis] < 0.0h) + (foliage ? 6u : 0u);
	return as_type<half>(ushort(0xc400u + (band << 10u) + uint(round(saturate(coverage) * 1023.0))));
}

// The live geometric normal of a crossed plant. Range coverage is in replaced.a.
static inline half giPackPlantGuide(float3 n) {
	float2 oct = n.xy / (abs(n.x) + abs(n.y) + abs(n.z));
	if (n.z < 0)
		oct = (1.0 - abs(oct.yx)) * select(float2(-1), float2(1), oct >= 0);
	uint2 q = uint2(round(saturate(.5 + .5 * oct) * float2(63, 31)));
	return as_type<half>(ushort(0x7000u + q.x + (q.y << 6)));
}
// A crossed plant the trace leaves out (Grass and flowers off: no plant guide above), for mcopt.shade.ptgi.test.plantGround:
// the unused range 0x6e00-0x6fff, 9 bits of range coverage. Every other decoder reads band 13 there and treats the texel as
// no receiver (giUnpackGuide, the TAA's and the trace's face bands); only gi_plant_ground and composition read it. The
// raster's block light, 0 to 1, rides in replaced.a.
static inline half giPackPlantGroundGuide(float coverage) {
	return as_type<half>(ushort(0x6e00u + uint(round(saturate(coverage) * 511.0))));
}
static inline bool giPlantGroundGuide(half alpha, thread float &coverage) {
	uint payload = as_type<ushort>(alpha);
	coverage = float(payload & 511u) / 511.0;
	return payload >= 0x6e00u && payload < 0x7000u && coverage > 0;
}
struct GiGuide {
	float3 normal;
	float coverage;
	bool foliage;
	bool entity;
	bool plant;
	bool mirror;
	bool far;
};
static inline GiGuide giUnpackGuide(half alpha) {
	uint payload = as_type<ushort>(alpha);
	uint band = payload >> 11u;
	GiGuide g = {};
	if (payload >= 0x7000u && payload < 0x7800u) {
		uint bits = payload - 0x7000u;
		float2 oct = float2(bits & 63u, bits >> 6) * float2(2.0 / 63, 2.0 / 31) - 1.;
		float3 n = float3(oct, 1 - abs(oct.x) - abs(oct.y));
		float t = saturate(-n.z);
		n.xy += select(float2(t), float2(-t), n.xy >= 0);
		g.normal = normalize(n);
		g.coverage = 1;
		g.plant = true;
		return g;
	}
	if (payload >= 0x8400u && payload <= 0xc3ffu) {
		uint bits = payload - 0x8400u;
		float2 oct = float2(bits & 127u, bits >> 7u) * (2.0 / 127.0) - 1.0;
		float3 n = float3(oct, 1.0 - abs(oct.x) - abs(oct.y));
		float t = saturate(-n.z);
		n.xy += select(float2(t), float2(-t), n.xy >= 0.0);
		g.normal = normalize(n);
		g.coverage = 1;
		g.entity = true;
		return g;
	}
	if (payload >= 0x6800u && payload < 0x6e00u) {
		uint face = (payload - 0x6800u) >> 8;
		g.normal[face >> 1] = face & 1u ? -1.0 : 1.0;
		g.coverage = float(payload & 255u)/255.0;
		g.mirror = true;
		return g;
	}
	if (payload >= 0xc400u && payload < 0xf400u) {
		uint bits = payload - 0xc400u, code = bits >> 10u, face = code % 6u;
		g.normal[face >> 1u] = (face & 1u) != 0u ? -1.0 : 1.0;
		g.foliage = code >= 6u;
		g.coverage = float(bits & 1023u) / 1023.0;
		g.far = true;
		return g;
	}
	if (band < 1u || band > 12u) return g;
	g.foliage = band > 6u;
	uint face = band - (g.foliage ? 7u : 1u);
	g.normal[face >> 1u] = (face & 1u) != 0u ? -1.0 : 1.0;
	g.coverage = float(payload & 2047u) / 2047.0;
	return g;
}
// mcopt.shade.ptgi.test.translucents: the traced light a surface without a receiver (stained glass, ice, slime, honey, the
// water's surface, particles) gets at camera-relative p for normal n, from the light volume of gi_translucent_volume
// (ptgi_translucent.metal): six slabs along z, one texel per block, rgb the light per unit albedo before exposure and a 1
// in open cells, 0 in solid ones; the first texel of the slice after them holds the volume's corner in grid-local blocks.
// grid: the near grid's corner relative to the camera (ShadeLook.giScene). The ambient cube is read as n's
// squared components weigh its faces; each face is sampled trilinearly within its slab and divided by its a, so solid
// cells take no part. Returns rgb that light and a the share of it to take in place of the raster's (0 outside the
// volume, falling to 0 over its last two blocks as the receivers' coverage does at the near scene's side, and where the
// texels around p are mostly solid).
static float4 giTranslucentLight(texture3d<half> volume, float3 grid, float3 p, float3 n) {
	constexpr sampler linear(filter::linear, address::clamp_to_edge);
	float size = float(volume.get_width()), depth = float(volume.get_depth());
	if (size < 1.0) return 0.0;
	float3 corner = grid + float3(volume.read(uint3(0, 0, 6 * volume.get_width())).xyz);
	float3 q = p - corner, edge = min(q, size - q);
	float coverage = smoothstep(1.0, 3.0, min(edge.x, min(edge.y, edge.z)));
	if (coverage <= 0.0) return 0.0;
	float3 t = clamp(q, 0.5, size - 0.5);
	float3 light = 0.0;
	float open = 0.0, total = 0.0;
	for (uint axis = 0; axis < 3; axis++) {
		float w = n[axis] * n[axis];
		if (w < 1e-4) continue;
		uint face = axis * 2u + (n[axis] > 0.0 ? 1u : 0u);
		half4 s = volume.sample(linear, float3(t.xy / size, (t.z + float(face) * size) / depth));
		if (s.a > 0.01h) light += w * float3(s.rgb) / float(s.a);
		open += w * float(s.a);
		total += w;
	}
	if (total <= 0.0) return 0.0;
	return float4(light / total, coverage * saturate(2.0 * open / total));
}
// Whether every translucent surface takes the volume's light (the translucents preview) rather than glass panes alone
// (mcopt.shade.ptgi.test.paneLight without it: the corner texel's w is 2, gi_translucent_volume).
static bool giTranslucentAll(texture3d<half> volume) {
	return volume.get_width() > 0 && volume.read(uint3(0, 0, 6 * volume.get_width())).w < 1.5h;
}
// A glass pane's glass face, frame included: a face on one of the pane's two planes, 7/16 and 9/16 across its block along
// its normal (template_glass_pane_*: the bar from 7 to 9). A glass block, ice, slime, honey, a nether portal (6/16 and
// 10/16) and the pane's thin top, bottom and end faces (on block faces) are not. p - grid is grid-local, so whole blocks.
static bool giPaneFace(float3 local, float3 n) {
	uint axis = abs(n.x) > .9 ? 0u : abs(n.y) > .9 ? 1u : abs(n.z) > .9 ? 2u : 3u;
	if (axis > 2u) return false;
	float f = local[axis] - floor(local[axis]);
	return abs(f - 7.0 / 16.0) < 1.0 / 256.0 || abs(f - 9.0 / 16.0) < 1.0 / 256.0;
}
// The light a translucent face at camera-relative p with normal n takes from the volume: every face under the translucents
// preview, a glass pane's alone under mcopt.shade.ptgi.test.paneLight. A face reads giTranslucentLight half a block in front
// of it, at the centre of the open cell it faces. A pane's face reads it where it lies instead: its own cell is open, and
// that cell's texel, at the bar's middle 1/16 behind the face, holds for each face the light from the side it faces (the
// glass stops no ray), which is the light at the face; half a block out it would be the light of the room in front, a
// quarter brighter than the face's beside a lamp. So each of a pane's sides takes the light of its own side: a pane between
// a lamp-lit room and a dark one is dark on the dark room's side, as the wall beside it is (vanilla's flood fill lights both).
// A pane fades back to the raster's light from GI_PANE_NEAR to GI_PANE_FAR blocks from the camera (on its farthest axis),
// where the volume always covers it fully: it moves only once the camera is more than 4 blocks off its centre (up to 4.99,
// GI_TRANSLUCENT_SLACK), so its own fade over its last three blocks can lie 8 blocks from the camera, and a move of up to
// five blocks would then switch a pane between the raster's light and the traced in one frame.
constant float GI_PANE_NEAR = 5.5, GI_PANE_FAR = 8.0;
// A glass block's face (clear, stained, tinted, another mod's): a face on a block face whose cell behind it the volume marks
// as a glass block (gi_translucent_volume writes the mark into the n slices after its corner's every frame).
static bool giGlassBlockFace(texture3d<half> volume, float3 grid, float3 p, float3 n) {
	uint size = volume.get_width();
	uint axis = abs(n.x) > .9 ? 0u : abs(n.y) > .9 ? 1u : abs(n.z) > .9 ? 2u : 3u;
	if (axis > 2u) return false;
	float3 local = p - grid;
	float f = local[axis] - floor(local[axis]);
	if (f > 1.0 / 256.0 && f < 1.0 - 1.0 / 256.0) return false;
	int3 cell = int3(floor(local - n * 0.25)) - int3(volume.read(uint3(0, 0, 6 * size)).xyz);
	if (any(cell < 0) || any(cell >= int(size))) return false;
	return volume.read(uint3(uint(cell.x), uint(cell.y), 6 * size + 1 + uint(cell.z))).x > 0.5h;
}
// A glass face the volume can light: a pane's or a glass block's.
static bool giGlassFace(texture3d<half> volume, float3 grid, float3 p, float3 n) {
	return volume.get_width() > 0 && (giPaneFace(p - grid, n) || giGlassBlockFace(volume, grid, p, n));
}
// The light a glass face takes (giGlassFace): the raster's sky and fill share (sky: the author's shadeLit2 share without
// block light) as he gives it, and in place of his block light (block: that share, coloured light included) the traced
// light (traced, times the glass's albedo) in the part of the raster's light his block light makes up. Glass is lit through:
// vanilla's sky light reaches both of its sides alike, and by day that is what its frame shows (pale under an open sky);
// the volume sees only a face's own side and holds no direct sun, so the underside of a clear glass roof took only the room
// below's bounce, tinted by the floor and stained walls and near black in the morning. Block light is what passes through
// glass wrongly, a lamp's room lighting a pane's far side, so it alone is replaced: at night, by a lamp, the share is nearly
// all block light and a pane's dark side takes its own side's traced light; by day under the sky it is the author's light.
static float3 giGlassLight(float3 traced, float3 sky, float3 block) {
	const float3 luminance = float3(.2126, .7152, .0722);
	float b = dot(max(block, 0.0), luminance), total = b + dot(max(sky, 0.0), luminance);
	return max(sky, 0.0) + max(traced, 0.0) * (total > 0.0 ? b / total : 1.0);
}
static float4 giTranslucentFaceLight(texture3d<half> volume, float3 grid, float3 p, float3 n) {
	if (volume.get_width() < 1) return 0.0;
	bool pane = giPaneFace(p - grid, n), all = giTranslucentAll(volume);
	bool glass = !pane && !all && giGlassBlockFace(volume, grid, p, n);
	if (!pane && !glass && !all) return 0.0;
	float4 light = giTranslucentLight(volume, grid, pane ? p : p + n * 0.5, n);
	if (pane || glass) light.w *= 1.0 - smoothstep(GI_PANE_NEAR, GI_PANE_FAR, max(abs(p.x), max(abs(p.y), abs(p.z))));
	return light;
}
