// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// Minecraft 26.4, DH 3.4.1: shade the far plane directly in Main's RGBA16Float attachment.
// The generated vertex stage places the quad at Minecraft's far depth for the hardware depth test.
// DH's texture may use a different direction and clip range. Its std140 block describes both.

struct DhComposite {
	float4x4 inverse;
	float fadeStart;
	float fadeEnd;
	uint fade;
	uint reverseZ;
	uint zeroToOne;
	uint coverageAlpha;
};
static_assert(sizeof(DhComposite) == 96, "DH compositeFragUniformBlock std140 size");

struct DhCompositeIn {
	float2 uv [[user(locn0)]];
};

// A zero distance means no trustworthy reprojection. Check exponent bits under Metal fast math.
static inline float dhRadialDistance(float2 uv, float z, constant DhComposite &u) {
	float4 h = u.inverse * float4(uv * 2.0 - 1.0, u.zeroToOne ? z : 2.0 * z - 1.0, 1.0);
	if (abs(h.w) < 1e-8 || (as_type<uint>(h.w) & 0x7f800000u) == 0x7f800000u) return 0.0;
	float d = length(h.xyz / h.w);
	return as_type<uint>(d) < 0x7f800000u ? d : 0.0;
}

fragment float4 main0(DhCompositeIn in [[stage_in]], float4 dst [[color(0)]],
	constant DhComposite &u [[buffer(MCOPT_SLOT_compositeFragUniformBlock)]],
	constant ShadeLook &sl [[buffer(17)]],
	texture2d<float> color [[texture(MCOPT_SLOT_uDhColorTexture)]],
	depth2d<float> depth [[texture(MCOPT_SLOT_uDhDepthTexture)]]) {
	// Keep the colour and depth of the same texel at silhouettes. Do not filter a clear value into a surface.
	constexpr sampler point(coord::normalized, address::clamp_to_edge, filter::nearest);
	float z = depth.sample(point, in.uv, level(0.0));
	bool sky = z == (u.reverseZ ? 0.0 : 1.0);
	if (sky && !u.coverageAlpha) discard_fragment();

	// The generated shader normally owns DH TAA. If it switched on after the CPU chose the pipeline,
	// honour its coverage but never label the history as a fully covered surface.
	bool tag = sl.waterShadow.y == 2.0 && !u.coverageAlpha;
	float d = !sky && (tag || u.fade) ? dhRadialDistance(in.uv, z, u) : 0.0;
	float keep = 1.0;
	if (u.fade && d > 0.0) {
		float span = u.fadeEnd - u.fadeStart;
		keep = abs(span) > 1e-3 ? 1.0 - smoothstep(0.0, 1.0, (d - u.fadeStart) / span) : float(d < u.fadeStart);
		if (keep <= 0.0) discard_fragment();
	}
	float4 c = color.sample(point, in.uv, level(0.0));
	if (u.coverageAlpha) {
		if (c.a <= 0.5 / 255.0) discard_fragment();
		keep *= c.a;
	}
	float alpha = dst.a;
	if (tag && keep == 1.0 && d > 0.0) alpha = -clamp(1.0 / d, 1.0 / 16384.0, 1.0 / 16.0);
	// Mode 1 marks full shore coverage without TAA depth. Keep leaf motion and plant codes above 1.004.
	else if (sl.waterShadow.y == 1.0 && !sky && !u.coverageAlpha && keep == 1.0 && dst.a <= 1.004 && shadeDh(sl, SHADE_DH_SHORE))
		alpha = -1.0;
	return float4(mix(dst.rgb, shadeLdrToHdr(c.rgb, sl), keep), alpha);
}
