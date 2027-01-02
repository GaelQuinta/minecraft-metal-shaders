// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Appended to the production shader library; no duplicate lighting or tone-map implementation.
static float3 probeLight(uint id, constant ShadeFrame &f, constant ShadeLook &L) {
    half sky = half(id % 16) / half(15), block = half((id / 16) % 4) / half(3), shadow = half((id / 64) % 2);
    uint face = (id / 128) % 3;
    half3 n = face == 0 ? half3(0,1,0) : face == 1 ? half3(1,0,0) : half3(0,0,1);
    return shadeLit2(half3(.65h), n, sky, block, shadow, false, false, f, L);
}
kernel void probe(device float4 *result [[buffer(0)]], constant ShadeFrame &f [[buffer(16)]],
                  constant ShadeLook &L [[buffer(17)]], uint id [[thread_position_in_grid]]) {
    result[id] = float4(probeLight(id, f, L), 1);
}
kernel void displayProbe(device float4 *result [[buffer(0)]], constant ShadeFinalParams &P [[buffer(1)]],
                         constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &L [[buffer(17)]],
                         constant ShadeGpu &g [[buffer(18)]], uint id [[thread_position_in_grid]]) {
    result[id] = float4(shadeFullHdr(probeLight(id,f,L) * g.exposure.x, L, P), 1);
}

#ifdef LIGHTINGCHECK_CURRENT_CAVES
static_assert(__builtin_offsetof(ShadeLook, waterSky) == 1424, "waterSky offset");
static_assert(__builtin_offsetof(ShadeLook, handGlow) == 1440, "hand light offset");
static_assert(__builtin_offsetof(ShadeLook, surfaceFx) == 1456, "surfaceFx offset");
static_assert(__builtin_offsetof(ShadeLook, endFx) == 1472, "endFx offset");
static_assert(sizeof(ShadeLook) == 1488, "ShadeLook size");

// Probe both galaxy centres, the void, and the key light. The sky is evaluated with and without lensing.
kernel void endProbe(device float4 *result [[buffer(0)]], constant ShadeFrame &f [[buffer(16)]],
                     constant ShadeLook &L [[buffer(17)]], texture2d<half> noise [[texture(0)]],
                     texture3d<half> noise3d [[texture(1)]], uint id [[thread_position_in_grid]]) {
    float3 dir = id == 0 ? float3(.927, .375, 0) : id == 1 ? float3(-.966, -.139, .483)
               : id == 2 ? float3(.1, -1, .1) : float3(.6, .8, .1);
    float3 sky = shadeEndSky(normalize(dir), f, L, noise, noise3d, .0004, float2(23.5, 41.5));
    result[id] = float4(sky, L.surfaceFx.z);
}

kernel void specularProbe(device float4 *result [[buffer(0)]], uint id [[thread_position_in_grid]]) {
    float nv = max(0.05, float(id % 16) / 15.0);
    float rough = max(0.0025, float(id / 16) / 23.0);
    result[id] = float4(shadeSpecularVisibility(nv, rough, 0.0), shadeSpecularVisibility(nv, rough, 0.25),
                        shadeSpecularVisibility(nv, rough, 0.75), shadeSpecularVisibility(nv, rough, 1.0));
}
// Compare the full terrain path against the original glow with no noise or range adjustment.
kernel void lavaProbe(device float4 *result [[buffer(0)]], constant ShadeLook &L [[buffer(17)]],
                      uint id [[thread_position_in_grid]]) {
    float3 texel = float3(1.0, 0.45, 0.1) * (float(id + 1) / 384.0);
    float2 pos = float2(id, 3.0);
    float3 base = shadeLavaGlow2(float3(shadeToLinear(half3(texel))), pos, L.clock2.x, shadeLavaChurn(L), shadeLavaCore(L), 0.0) * L.user0.w;
    float3 actual = shadeLavaGlow(texel, pos, 1.0, 0.0, false, L);
    result[id] = float4(abs(actual - base), L.lookEm.w);
}
kernel void caveGlowProbe(device float4 *result [[buffer(0)]], constant ShadeFrame &f [[buffer(16)]],
                          constant ShadeLook &L [[buffer(17)]], uint id [[thread_position_in_grid]]) {
	half block = id == 2 ? 0.0h : id >= 3 ? half(14.0 / 15.0) : half(7.0 / 15.0);
	half weak = shadeCaveWeakBlend(0.0h, id == 1 || id == 3 ? 1.0h : 0.0h, L);
	float3 lit = shadeLit2(half3(.65h), half3(0,1,0), 0.0h, block, 1.0h, false, false, f, L, 1.0, float3(0.0), weak);
	result[id] = float4(lit, shadeCaveAerialScale(id == 0 ? 0.0 : -0.84, L));
}
kernel void caveSourceProbe(device float4 *result [[buffer(0)]], constant ShadeFrame &f [[buffer(16)]],
                            constant ShadeLook &L [[buffer(17)]], texture3d<float> sources [[texture(0)]],
                            uint id [[thread_position_in_grid]]) {
	// A level-14 torch is immediately next to level-7 lichen. Follow both families
	// to the torch's level-7 fringe and verify the lichen seed also retains incoming torch.
	uint2 torch = shadeClSourceLevels(shadeClSpreadSource(uint2(0u), 1u, 14u, false));
	uint2 lichen = shadeClSourceLevels(shadeClSpreadSource(torch, 1u, 7u, true));
	uint2 fringe = lichen;
	for (uint i = 0u; i < 6u; i++)
		fringe = shadeClSourceLevels(shadeClSpreadSource(fringe, 1u, 0u, false));
	uint2 pureWeak = uint2(0u, 7u);
	// IDs 7-10 are the emitter material itself: isolated, near lava, smoothed UV2, and in a torch pool.
	uint2 levels = id == 0u ? fringe : (id == 2u || id == 6u || id == 10u) ? lichen
		: id == 5u ? uint2(1u, 7u) : id == 8u ? uint2(9u, 7u) : pureWeak;
	float blockLevel = id == 12u ? 4.0 : id == 3u || id == 9u || id == 11u ? 5.0
		: id == 4u ? 8.0 : id == 6u || id == 10u ? 13.0 : 7.0;
	float coverage = shadeClWeakCoverage(float2(levels), blockLevel);
	if (id == 1u || id == 3u) {
		// A pure lichen footprint and a 75/25 blend of lichen and torch texels.
		float x = id == 1u ? 1.5 : 1.25;
		coverage = shadeClWeakCoverage(shadeClFineSources(sources, float3(x, 1.0, 1.0), int3(4)), blockLevel);
	}
	if (id == 12u) coverage = shadeClWeakCoverage(float2(0.0), blockLevel);
	half weak = shadeCaveWeakBlend(0.0h, half(coverage), L);
	float3 lit = shadeLit2(half3(.65h), half3(0,1,0), 0.0h, half(blockLevel / 15.0), 1.0h, false, false, f, L,
		1.0, float3(0.0), weak, id >= 7u && id <= 10u);
	result[id] = float4(lit, coverage);
}

kernel void caveAirProbe(device float4 *result [[buffer(0)]], constant ShadeFrame &f [[buffer(16)]],
                         constant ShadeLook &L [[buffer(17)]], uint id [[thread_position_in_grid]]) {
	float dy = id == 0u ? 0.0 : -0.84;
	result[id] = float4(shadeAerialMix(96.0, dy, f, L), shadeCaveHazeDensity(dy, 16.0, L),
		shadeCaveHazeDensity(dy, 96.0, L), shadeAirSky(L));
}
#endif
