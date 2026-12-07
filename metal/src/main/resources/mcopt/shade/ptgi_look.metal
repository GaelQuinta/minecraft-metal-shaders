// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// mcopt.shade.ptgi.test.look.cloudSun (mcgilook.h): the traced sun at a path vertex dimmed by the clouds' shadow there, by
// the raster's own function (shade_clouds.metal shadeCloudShadow) on the author's data: his cloud shadow map and the frame's
// ShadeLook (cloudShadowVP, clouds0), bound to the diffuse and mirror kernels only while the switch is on (function constant
// 55). Undefined, the factor is the constant 1 and the pipelines are the ones built before the switch existed.
constant bool GI_LOOK_CLOUD_SUN_SWITCH [[function_constant(55)]];
constant bool GI_LOOK_CLOUD_SUN = is_function_constant_defined(GI_LOOK_CLOUD_SUN_SWITCH) && GI_LOOK_CLOUD_SUN_SWITCH;
// local: a point in the traced grid's coordinates (p.grid.xyz is the grid's origin relative to the camera).
static inline float giLookCloudSun(float3 local, constant GiPixelParams &p, constant ShadeLook *look, texture2d<half> clouds) {
	if (!GI_LOOK_CLOUD_SUN || look == nullptr) return 1.0;
	return shadeCloudShadow(local + p.grid.xyz, *look, clouds);
}
static inline float giLookCloudSun(float3 local, constant GiPixelParams &p, thread const GiLightSampler &s) {
	return giLookCloudSun(local, p, s.look, s.clouds);
}
// For the path loop: the same value as shadeCloudShadow with the ShadeLook fields it reads loaded once per path into
// registers. GiCloudSun holds the x and y of cloudShadowVP's columns and clouds0's base and strength; giCloudSunAt mirrors
// shadeCloudShadow (shade_clouds.metal) line for line on them, with his sampler and his map. The pixel fixture's
// GI_LOOK_CLOUD_SUN_ONLY compares the two over a grid of positions and heights, so a change to his function shows there.
struct GiCloudSun {
	float2 c0, c1, c2, c3; // cloudShadowVP's columns, x and y
	float base, strength;  // clouds0.x, clouds0.z
};
static inline GiCloudSun giCloudSunLoad(constant ShadeLook &L) {
	return {L.cloudShadowVP[0].xy, L.cloudShadowVP[1].xy, L.cloudShadowVP[2].xy, L.cloudShadowVP[3].xy, L.clouds0.x, L.clouds0.z};
}
static inline float giCloudSunAt(thread const GiCloudSun &c, float3 p, texture2d<half> map) {
	if (c.strength <= 0.0) return 1.0;
	float2 uv = (float4x4(float4(c.c0, 0.0, 0.0), float4(c.c1, 0.0, 0.0), float4(c.c2, 0.0, 0.0), float4(c.c3, 0.0, 1.0)) * float4(p, 1.0)).xy;
	float2 e = abs(uv - 0.5);
	float edge = saturate((0.5 - max(e.x, e.y)) * 12.0);
	float above = 1.0 - smoothstep(c.base - 16.0, c.base + 40.0, p.y);
	float w = c.strength * edge * above;
	if (w <= 0.0) return 1.0;
	float t = float(map.sample(shadeCloudSampler, uv, level(0.0)).r);
	return mix(1.0, t, w);
}
