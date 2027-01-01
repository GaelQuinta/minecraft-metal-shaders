// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Appended to the translucent terrain stage: shadeWaterBelow over a flat surface 3 blocks over the eye, with inputs that tell
// its parts apart (check.m): the sky LUT red, the scene copy green, the water's own colour (what total reflection shows) blue.
struct BelowV { float4 pos [[position]]; };
struct BelowO { float4 colour [[color(0)]]; float4 info [[color(1)]]; };
vertex BelowV below_vs(uint id [[vertex_id]]) {
	return { float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0.0, 1.0) };
}
fragment BelowO below_probe(BelowV in [[stage_in]], constant ShadeFrame &f [[buffer(0)]], constant ShadeLook &l [[buffer(1)]],
		constant ShadeWaterParams &wp [[buffer(2)]], const device uint *mirrorMap [[buffer(3)]], texture2d<half> lut [[texture(0)]],
		texture2d<half> scene [[texture(1)]], depth2d<float> depth [[texture(2)]], texture2d<half> waves [[texture(3)]], texture2d<float> hz [[texture(4)]]) {
	constexpr sampler s(filter::linear, address::clamp_to_edge);
	float2 size = shadeWaterRenderSize(f, float2(scene.get_width(), scene.get_height()));
	float4 far = f.invViewProj * float4(in.pos.xy / size * 2.0 - 1.0, 0.5, 1.0);
	float3 d = normalize(far.xyz / far.w);
	BelowO o;
	o.colour = 0.0;
	o.info = float4(d, 0.0);
	if (d.y < 0.01) return o;
	ShadeWaterIn w = {};
	w.p = d * (3.0 / d.y);
	w.nFace = float3(0.0, -1.0, 0.0);
	w.footprint = 0.01;
	w.pixel = in.pos.xy;
	float4 c = f.viewProj * float4(w.p, 1.0);
	w.depth = c.z / c.w;
	w.tint = half3(0.25h, 0.46h, 0.89h);
	w.sky = 1.0h;
	w.shadow = 1.0h;
	w.exposure = 1.0;
	w.look = &l;
	w.fog = float3(0.0, 0.0, 1.0);
	o.colour = float4(shadeWaterBelow(w, f, wp, lut, s, scene, depth, scene, waves, hz SHADE_MIRROR_ARGS), 1.0);
	o.info.w = 1.0;
	return o;
}
// The sky the water mirrors from above (shadeWaterSkyRefl): on screen where the pixel looks, off screen behind the camera.
fragment BelowO refl_probe(BelowV in [[stage_in]], constant ShadeFrame &f [[buffer(0)]], constant ShadeLook &l [[buffer(1)]], texture2d<half> lut [[texture(0)]],
		texture2d<half> scene [[texture(1)]], depth2d<float> depth [[texture(2)]]) {
	constexpr sampler s(filter::linear, address::clamp_to_edge);
	float4 far = f.invViewProj * float4(in.pos.xy / float2(scene.get_width(), scene.get_height()) * 2.0 - 1.0, 0.5, 1.0);
	float3 d = normalize(far.xyz / far.w);
	BelowO o;
	o.info = float4(d, 1.0);
	d.y = max(abs(d.y), 0.03);
#ifdef BELOW_EXPOSURE
	o.colour = float4(shadeWaterSkyRefl(d, d, float3(0.0), 1.0, 1.0, f, &l, nullptr, lut, s, depth, scene), 1.0);
	o.info.xyz = shadeWaterSkyRefl(float3(-d.x, d.y, -d.z), float3(-d.x, d.y, -d.z), float3(0.0), 1.0, 1.0, f, &l, nullptr, lut, s, depth, scene);
#else
	o.colour = float4(shadeWaterSkyRefl(d, d, float3(0.0), 1.0, f, &l, nullptr, lut, s, depth, scene), 1.0);
	o.info.xyz = shadeWaterSkyRefl(float3(-d.x, d.y, -d.z), float3(-d.x, d.y, -d.z), float3(0.0), 1.0, f, &l, nullptr, lut, s, depth, scene);
#endif
	return o;
}
