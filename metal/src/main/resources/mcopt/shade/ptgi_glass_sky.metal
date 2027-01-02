// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The author's sky in the traced glass mirror (mcopt.shade.ptgi.test.reflections.glassSky, under the glass mirror's switches;
// docs/dev/PTGI_ISOLATION.md). Not part of the ray library (ptgi_pipeline.txt): GiGlassSky.java compiles it after the water
// module's own pass library (ShadeWater.librarySource: the shade prelude, shade_post.metal and water.metal with the water's
// defines), so it calls his sky reflection (shadeWaterSkyRefl: the sky LUT, his clouds, the aurora and, with screen
// reflections from last frame, the rendered sky with its sun disc) and the sun's glint of his glossy glass (shadeGlossy's
// terms), as they are, with the inputs his translucent pass gives them (the shade globals, bound by mc_shade_bind_render).
//
// One full-screen pass over the glass mirror's own texture (the trace grid, or the half grid before gi_glass_upsample),
// right after gi_glass_reflect. While frame.glassSky is set, a texel whose mirrored ray left the traced volume holds the
// transmission along that ray in rgb and minus the face's distance in a; this pass writes his sky in the mirrored direction
// times that transmission, plus his glint over the glass's Fresnel, and the distance back. The blend (gi_glass_blend) and
// stained glass (soGlassTraced) then weigh it with the Fresnel and least reflectance they give a traced hit, so the sky
// shows exactly where a traced hit would have shown. Texels whose ray hit something are not touched (discarded), so the sun
// never shows past terrain, and a pane under a roof shows the roof. The draw is indirect: no vertices unless gi_glass_reflect
// found a missed ray this frame.
struct GiGlassSkyParams {
	float4x4 invViewProj; // GiPixelParams.invViewProj: clip -> camera-relative world, as gi_glass_reflect unprojects
	float4 screen;        // xy the world raster's size, zw the glass texture's (as the kernel's GiPixelParams.screen)
	float4 steady;        // xy what giReflectSteady takes off a raster pixel (TAA's jitter, in pixels)
};
struct GiGlassSkyVertex {
	float4 position [[position]];
};
vertex GiGlassSkyVertex gi_glass_sky_vs(uint id [[vertex_id]]) {
	GiGlassSkyVertex o;
	o.position = float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
	return o;
}
fragment float4 gi_glass_sky_fs(GiGlassSkyVertex in [[stage_in]], float4 texel [[color(0)]],
                                constant GiGlassSkyParams &p [[buffer(0)]], texture2d<uint, access::read> info [[texture(0)]],
                                depth2d<float> depth [[texture(1)]], constant ShadeFrame &f [[buffer(16)]],
                                constant ShadeLook &L [[buffer(17)]], constant ShadeGpu &g [[buffer(18)]],
                                constant ShadeResources &R [[buffer(19)]], texture2d<half> lut [[texture(17)]],
                                sampler lutS [[sampler(13)]]) {
	if (texel.a >= 0.0) discard_fragment();
	uint2 xy = uint2(in.position.xy);
	uint face = (info.read(xy).r & 7u) - 1u;
	float3 n = 0.0;
	n[face >> 1] = (face & 1u) ? 1.0 : -1.0;
	// the texel's view ray as gi_glass_reflect takes it: its centre in world raster pixels, without the jitter
	float2 pixel = (float2(xy) + 0.5) * p.screen.xy / p.screen.zw - p.steady.xy;
	float4 e = p.invViewProj[2];
	float3 eye = e.xyz / e.w;
	float4 h = p.invViewProj * float4(pixel / p.screen.xy * 2.0 - 1.0, 0.5, 1.0);
	float3 v = normalize(h.xyz / max(abs(h.w), 1e-8) * sign(h.w) - eye);
	float distance = -texel.a;
	float3 r = reflect(v, n), rs = float3(r.x, abs(r.y), r.z);
	// shadeGlossy's sky and glint, as terrain_own.metal calls it for stained glass; the traced miss stands in for the sky
	// light's openness and the sun's shadow (the mirrored ray reached the sky), and the blend applies the Fresnel
	float prevExposure = 0.0;
#if defined(MCOPT_HDR) && defined(SHADE_SSR_PREV)
	prevExposure = L.ssr.x > 0.5 ? g.exposure.z : 0.0;
#endif
	float3 sky = shadeWaterSkyRefl(rs, rs, eye + v * distance, g.exposure.x, prevExposure, f, &L, &R, lut, lutS, depth, R.prevScene);
	float m = 1.0 - saturate(dot(-v, n)), m2 = m * m;
	float fresnel = 0.04 + 0.96 * m2 * m2 * m;
	float3 glint = f.sunColor.rgb * min(shadeGgxSpec(n, v, f.lightDirWorld.xyz, 0.03), 40.0)
		* (f.lightDirWorld.w > 0.5 ? 1.0 : 0.3 * shadeGlintDisc(f)) * 2.0;
	return float4(clamp((sky + glint / fresnel) * texel.rgb, 0.0, 60000.0), distance);
}
