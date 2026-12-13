// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// FT2: fragment stage for Distant Horizons' far fade (written for mcopt; DH's own stage is replaced, only its uniform block
// layout and resource names are shared). The pass sees DH's LOD image and depth, and the frame's main colour, and its
// result is what DH finally copies into main.
//  - While the shade frame composites DH straight into its HDR world target (ShadeLook.waterShadow.y > 0, ShadeDh.directFrame:
//    no bridge, so main does not hold the frame): the LOD colour with its coverage as alpha, the fade toward DH's far edge
//    where a LOD is. dh_copy.fs composites that over the HDR target (ShadePost redirects DH's last copy there).
//  - Otherwise (the bridge put the frame into main; the shade setup's vanilla fallback): DH's composite over main, the LODs
//    faded into it toward their far edge.
// Prepended: "#define MCOPT_SHADE", the shade prelude and the MCOPT_SLOT_* defines of the pipeline's uniforms.

struct DhFadeU {       // DH's far fade "fragUniformBlock"
	float startFade;       // blocks from the camera where the LODs start to fade out
	float endFade;         // and where they are gone
	float4x4 invMvmProj;   // DH's clip -> camera-relative view
	uint depthZeroToOne;   // 1: the depth range is [0, 1] (else [-1, 1])
};

struct DhFadeIn {
	float2 texCoord [[user(locn0)]];
};

fragment float4 main0(DhFadeIn in [[stage_in]], constant DhFadeU &u [[buffer(MCOPT_SLOT_fragUniformBlock)]],
                      texture2d<float> mc [[texture(MCOPT_SLOT_uMcColorTexture)]], sampler mcSmplr [[sampler(MCOPT_SLOT_uMcColorTexture)]],
                      texture2d<float> dh [[texture(MCOPT_SLOT_uDhColorTexture)]], sampler dhSmplr [[sampler(MCOPT_SLOT_uDhColorTexture)]],
                      texture2d<float> dhDepth [[texture(MCOPT_SLOT_uDhDepthTexture)]], sampler dhDepthSmplr [[sampler(MCOPT_SLOT_uDhDepthTexture)]],
                      constant ShadeLook &sl [[buffer(17)]]) {
	constexpr sampler nearestClamp(filter::nearest, address::clamp_to_edge, coord::normalized);
	bool packed = sl.waterShadow.y > 1.5;
	float4 c = packed ? dh.sample(nearestClamp, in.texCoord, level(0.0)) : dh.sample(dhSmplr, in.texCoord);
	// (FT2.8, audit idx 116) no LOD here (most of the screen): the same result as below without DH's depth and the unprojection
	if (c.a <= 0.0) return sl.waterShadow.y > 0.5 ? float4(c.rgb, 0.0) : float4(mc.sample(mcSmplr, in.texCoord).rgb, 1.0);
	float z = packed ? dhDepth.sample(nearestClamp, in.texCoord, level(0.0)).x : dhDepth.sample(dhDepthSmplr, in.texCoord).x;
	float4 ndc = u.depthZeroToOne != 0u ? float4(in.texCoord * 2.0 - 1.0, z, 1.0) : float4(float3(in.texCoord, z) * 2.0 - 1.0, 1.0);
	float4 e = u.invMvmProj * ndc;
	// 127 is full coverage without a distance tag. Test exponent bits because Metal
	// fast math can fold isfinite() to true. Never divide by an invalid homogeneous w.
	const float full = packed ? 127.0 / 255.0 : 1.0;
	if (abs(e.w) < 1e-8 || (as_type<uint>(e.w) & 0x7f800000u) == 0x7f800000u) return float4(c.rgb, full);
	float dist = length(e.xyz / e.w);
	if (!(dist > 0.0) || as_type<uint>(dist) >= 0x7f800000u) return float4(c.rgb, full);
	// how much of the LOD stays: 1 out to the fade's start, 0 past its end, a smooth step between (either order of the two)
	float span = u.startFade - u.endFade;
	float t = abs(span) > 1e-3 ? saturate((dist - u.endFade) / span) : (dist < u.startFade ? 1.0 : 0.0);
	float keep = t * t * (3.0 - 2.0 * t);
	// (DH's alpha is not coverage: its LOD water blends into its image with the usual factors, which leave alpha below 1 over
	// an opaque bottom; like DH's own composite, any LOD there counts in full: the far ocean washed out into the sky otherwise)
	if (packed) {
		// DH's intermediate is RGBA8. Codes 0..127 carry partial coverage, 128..255
		// carry full coverage and sqrt(16 / distance). Use the same radial
		// distance as the fade. DH's homogeneous scale differs from vanilla's.
		float code = keep < 1.0 ? 127.0 * keep : 128.0 + 127.0 * sqrt(16.0 / max(dist, 16.0));
		return float4(c.rgb, code / 255.0);
	}
	if (sl.waterShadow.y > 0.5) return float4(c.rgb, keep);
	float4 m = mc.sample(mcSmplr, in.texCoord);
	return float4(mix(m.rgb, c.a > 0.0 ? c.rgb : m.rgb, keep), 1.0);
}
