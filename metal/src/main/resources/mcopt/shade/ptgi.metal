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
// A ray that escapes our finite volume still has world terrain beyond its endpoint.
// Use the game's skylight at that boundary as an exterior visibility estimate. A
// dark interior receiver can see a real opening along the ray, and dark terrain
// outside the traced region can attenuate an otherwise unblocked environment ray.
static float giVolumeExitDistance(float3 origin,float3 direction,uint side) {
	float3 toBoundary=select(origin,float(side)-origin,direction>=0.0);
	float3 distances=max(toBoundary,0.0)/max(abs(direction),1e-7);
	return min(distances.x,min(distances.y,distances.z));
}
static float giExteriorVisibility(float3 origin,float3 direction,device const GiCell *cells,uint side) {
	float exitDistance=giVolumeExitDistance(origin,direction,side);
	float3 exitPoint=origin+direction*max(exitDistance-.002,0.0);
	uint3 cell=uint3(clamp(int3(floor(exitPoint)),int3(0),int3(side-1)));
	return saturate(cells[giIndex(cell,side)].sky.x);
}
