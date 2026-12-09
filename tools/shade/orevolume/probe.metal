// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
// Appended to colorlight.metal by the Glowing ores volume check (Scenario.java, orevolume.m): the shading's own numbers and
// its own function, so the check copies neither.
struct OreProbeCamera { int4 block; float4 fract; };

// How far from the eye the shading can read the volume (across, up).
kernel void ore_probe_ends(uint tid [[thread_position_in_grid]], device float *ends [[buffer(0)]]) {
	ends[0] = SHADE_CL_ORE_END_XZ;
	ends[1] = SHADE_CL_ORE_END_Y;
}

// The ore light at each of `at` (relative to the eye), under no sky light.
kernel void ore_probe_light(uint tid [[thread_position_in_grid]], constant ShadeColorLights &H [[buffer(0)]],
                            constant OreProbeCamera &camera [[buffer(1)]], device const float4 *at [[buffer(2)]],
                            device float4 *light [[buffer(3)]], texture3d<float> volume [[texture(0)]]) {
	light[tid] = float4(shadeOreLightAt(H, volume, camera.block.xyz, camera.fract.xyz, at[tid].xyz, half(0.0)), 1.0);
}
