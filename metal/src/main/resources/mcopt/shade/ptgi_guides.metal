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

struct GiGuide {
	float3 normal;
	float coverage;
	bool foliage;
};
static inline GiGuide giUnpackGuide(half alpha) {
	uint payload = as_type<ushort>(alpha);
	uint band = payload >> 11u;
	GiGuide g = {};
	if (band < 1u || band > 12u) return g;
	g.foliage = band > 6u;
	uint face = band - (g.foliage ? 7u : 1u);
	g.normal[face >> 1u] = (face & 1u) != 0u ? -1.0 : 1.0;
	g.coverage = float(payload & 2047u) / 2047.0;
	return g;
}
