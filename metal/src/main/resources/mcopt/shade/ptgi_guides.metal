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
