// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;
using namespace raytracing;
struct GiCell {
	float4 albedo;
	float4 sky;
	float4 faces[6];
	float4 emission;
}; // albedo.w: 1 solid, 0 air, -1 unknown
static float3 giMaterial(device const GiCell &c, float3 normal) {
	uint axis = abs(normal.x) > .5 ? 0 : abs(normal.y) > .5 ? 1 : 2;
	float4 face = c.faces[axis * 2 + (normal[axis] > 0 ? 1 : 0)];
	return clamp(face.w > 0 ? face.rgb : c.albedo.rgb, 0.0, 1.0);
}
// sky is the upward-facing diffuse irradiance / pi, not zenith radiance.
// Normalize the horizon-to-zenith shape: 2 * integral_0^1 (.35 + .65*y)*y dy = 47/60.
static float3 giSkyRadiance(float3 sky, float y) {
	return y > 0 ? sky * ((.35 + .65 * y) * (60.0 / 47.0)) : float3(0);
}
static uint giHash(uint v) {
	v ^= v >> 16;
	v *= 0x7feb352du;
	v ^= v >> 15;
	v *= 0x846ca68bu;
	return v ^ (v >> 16);
}
static float giRandom(thread uint &v) {
	v = giHash(v);
	return float(v >> 8) * (1.0 / 16777216.0);
}
static uint giIndex(uint3 p, uint n) {
	return p.x + n * (p.y + n * p.z);
}
static float giSkyGate(float3 p, device const GiCell *cells, uint n) {
	int3 c = int3(floor(p));
	if (any(c < 0) || any(c >= int(n)))
		return 0;
	return cells[giIndex(uint3(c), n)].sky.x;
}
