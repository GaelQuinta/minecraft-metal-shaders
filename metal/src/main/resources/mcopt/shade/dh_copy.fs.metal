// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// FT2: fragment stage for Distant Horizons' copy pipeline (written for mcopt; DH's own stage is replaced, only its resource
// name is shared). DH copies its LOD image between its own targets and, last, into the frame's main colour.
//  - Into its own (RGBA8) targets, and into main when the shade frame does not redirect it: the plain copy.
//  - Into the HDR world target (MCOPT_HDR, prepended by the format adapter: ShadePost redirects DH's last copy there while
//    ShadeDh.directFrame): the composite that replaces the bridge. The LOD colour (display-referred, as dh_terrain.fs wrote it)
//    goes back to pre-exposed radiance through the inverse display transform, over what the target holds (the sky, the
//    clouds), by the coverage dh_far_fade.fs left in alpha; programmable blending, nothing written where no LOD is.
// Prepended: "#define MCOPT_SHADE", the shade prelude and the MCOPT_SLOT_* defines of the pipeline's uniforms.

struct DhCopyIn {
	float2 texCoord [[user(locn0)]];
};

// Packed alpha is a discrete code, also on the intermediate RGBA8 copy. Fetch one
// complete texel so the RGB and its code have the same owner at a silhouette.
static inline float4 dhCopySample(texture2d<float> src, sampler srcSmplr, float2 uv, bool packed) {
	constexpr sampler nearestClamp(filter::nearest, address::clamp_to_edge, coord::normalized);
	return packed ? src.sample(nearestClamp, uv, level(0.0)) : src.sample(srcSmplr, uv);
}

#ifdef MCOPT_HDR
fragment float4 main0(DhCopyIn in [[stage_in]], float4 dst [[color(0)]], texture2d<float> src [[texture(MCOPT_SLOT_uCopyTexture)]],
                      sampler srcSmplr [[sampler(MCOPT_SLOT_uCopyTexture)]], constant ShadeLook &sl [[buffer(17)]]) {
	bool packed = sl.waterShadow.y > 1.5;
	float4 c = dhCopySample(src, srcSmplr, in.texCoord, packed);
	if (c.a <= 0.0) discard_fragment();
	float alpha = dst.a;
	if (packed) {
		// Undo dh_far_fade's packing. Only a fully covered LOD owns the ray.
		// Mode 2: taa.metal uses only -1/16 < alpha < -1/16384 for depth (the ends are clamped).
		// It also marks full coverage for the near water's shore (terrain_own.metal reads alpha < 0).
		float code = rint(c.a * 255.0);
		if (code > 127.5) {
			float k = (code - 128.0) / 127.0;
			alpha = -max(k * k / 16.0, 1.0 / 16384.0);
		}
		c.a = code / 127.0;
	} else if (sl.waterShadow.y > 0.5 && c.a == 1.0 && dst.a <= 1.004 && shadeDh(sl, SHADE_DH_SHORE)) {
		// Mode 1: reserve -1 for full shore coverage without depth. TAA must use its no-depth fallback.
		// Preserve the leaf and plant motion codes and the ground cover's 1.4375 (taa.metal taaGroundCode: above 1.004)
		// where DH's vanilla fade copies alpha 1 over near ground.
		alpha = -1.0;
	}
	return float4(mix(dst.rgb, shadeLdrToHdr(c.rgb, sl), saturate(c.a)), alpha);
}
#else
fragment float4 main0(DhCopyIn in [[stage_in]], texture2d<float> src [[texture(MCOPT_SLOT_uCopyTexture)]],
                      sampler srcSmplr [[sampler(MCOPT_SLOT_uCopyTexture)]], constant ShadeLook &sl [[buffer(17)]]) {
	return dhCopySample(src, srcSmplr, in.texCoord, sl.waterShadow.y > 1.5);
}
#endif
