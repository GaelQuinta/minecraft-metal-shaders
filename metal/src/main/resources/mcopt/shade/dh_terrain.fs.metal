// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// FT1: fragment stage for Distant Horizons' LOD terrain, lit by the shade model (written for mcopt; DH's own stage is
// replaced, only its uniform block layout is shared). The LOD gets what Sodium's terrain gets, minus what a LOD has no
// data for: sun / moon N.L and sky / ground ambient by its sky light (shadeLit2), warm block light by its block light, the
// volumetric clouds' shadow, the aerial perspective and haze toward the sky behind (shadeFogAir2, which in this RGBA8
// compile also applies the height haze the final pass gives the world: the final pass skips DH's pixels, not in its
// depth), the game's fog under water / in lava. No terrain shadow lookup (the cascades end long before the LODs start).
//
// Output: DH's own RGBA8 target. The HDR copy (or the bridge) decodes the display transform back
// to pre-exposed radiance. Direct mode can reuse opaque alpha until the far fade writes coverage.
// Prepended: "#define MCOPT_SHADE", the shade prelude and the MCOPT_SLOT_* defines of the pipeline's uniforms.

struct DhFrag {        // DH's "fragUniformBlock"
	float clipDistance;
	float noiseIntensity;
	int noiseSteps;
	int noiseDropoff;
	uint dither;
	uint noiseEnabled;
};

struct DhIn {
	float3 p [[user(locn0)]];
	float2 cell [[user(locn1)]];
	half4 color [[user(locn2)]];
	uint pk [[user(locn3), flat]]; // light, face, tile, model, material (dh_terrain.vs)
};

// face 0..5: down, up, north (-z), south (+z), west (-x), east (+x)
static inline half3 dhNormal(uint face) {
	switch (face) {
		case 0u: return half3(0.0h, -1.0h, 0.0h);
		case 1u: return half3(0.0h, 1.0h, 0.0h);
		case 2u: return half3(0.0h, 0.0h, -1.0h);
		case 3u: return half3(0.0h, 0.0h, 1.0h);
		case 4u: return half3(-1.0h, 0.0h, 0.0h);
		default: return half3(1.0h, 0.0h, 0.0h);
	}
}

// where in its 16x16 texture tile a face point falls (upright on the sides, as the block's own texture is drawn)
static inline float2 dhTileUv(float2 cell, uint face) {
	float2 uv = fract(cell);
	if (face != 1u) uv.y = 1.0 - uv.y;
	if (face == 2u || face == 5u) uv.x = 1.0 - uv.x;
	return uv;
}

// 4x4 ordered threshold (0..15 / 16), for the dithered hand-over to the game's own chunks
static inline float dhBayer(float2 px) {
	uint2 i = uint2(px) & 3u;
	uint b = ((i.x ^ i.y) & 1u) << 3 | (i.y & 1u) << 2 | ((i.x ^ i.y) & 2u) | (i.y & 2u) >> 1;
	return float(b) / 16.0;
}

#ifdef SHADE_DH_TRANSLUCENT
// (1.2.7 candidate 6; water DESIGN.md S6) the near water's swell on the LODs' sea, so the far sea keeps its long bands and there is no
// seam where the chunks end. KEEP IN SYNC with water.metal (SHADE_SWELL / SHADE_SWELL_PHASE / shadeWaterSwell / shadeWaterSwellMask,
// shadeWaterOmega, shadeWaterXZ): the same 4 waves on the same 512-block lattice, the same clock and the same pixel-footprint fade,
// so at the edge of the chunks both draw the same surface. (water.metal is not in this library: a copy, prefixed dh.)
constant int3 DH_SWELL[4] = { int3(11, 6, 80), int3(15, 2, 56), int3(8, 14, 48), int3(19, 12, 40) };
constant float DH_SWELL_PHASE[4] = {0.9, 3.7, 5.3, 2.2};
static inline float dhWaterOmega(float w) { return rint(w * (4096.0 / 6.2831853)) * (6.2831853 / 4096.0); }
// xy the slope at amp, w the faded trains' slope variance at amp (water.metal shadeWaterSwell without the height)
static float4 dhWaterSwell(float2 x, float t, float4 dxz, float amp) {
	float4 o = 0.0;
	const float base = 6.2831853 / 512.0;
	for (int i = 0; i < 4; i++) {
		int3 l = DH_SWELL[i];
		float2 kv = float2(l.xy) * base;
		float k = length(kv);
		float2 dir = kv / k;
		float s = float(l.z) * 1e-3;
		float ext = max(abs(dot(dir, dxz.xy)), abs(dot(dir, dxz.zw))) * (k * (1.0 / 6.2831853));
		float lod = 1.0 - smoothstep(0.125, 0.25, ext);
		float th = dot(kv, x) + dhWaterOmega(sqrt(9.81 * k) * 0.62) * t + DH_SWELL_PHASE[i];
		float c;
		float sn = sincos(th, c);
		float e = exp(sn - 1.0);
		float sa = s * amp;
		o.xy += dir * (sa * c * e * lod);
		o.w += sa * sa * 0.1076 * (1.0 - lod * lod);
	}
	return o;
}
static inline float2 dhWaterSwellMask(float2 s, float3 v, float k) {
	float2 vh = v.xz * rsqrt(max(dot(v.xz, v.xz), 1e-8));
	float al = dot(s, vh);
	return s + vh * (max(al, -k * (-v.y) * rsqrt(max(1.0 - v.y * v.y, 1e-6))) - al);
}

#ifdef SHADE_WATER_STARS // (ShadeDh.STARS: the far sea's variant while there are stars and their share is below 100)
// (mcopt.shade.water.starRefl) water.metal shadeWaterStarKeep for the far sea (that library is not in this one): the stars' share of
// the mirrored screen sky, packed above bit 7 of ShadeLook user1.y (ShadeLook.java). The star is the sky's own catalogue toward
// rf (shade_m2.metal shadeStarsSeen), its spots twice as wide: the far sea's image of a star, softened by the TAA and spread by the
// swell, is wider than the near water's. The moon's disc is already left out of scr here.
// The flat sea's star (mcopt.shade.water.starReflFixed), as water.metal shadeWaterStarFlat: the star in last frame's image toward
// rflat, the mirror direction of a sea with no swell. The swell's own image of a star is a column of dashes, one per wave, that
// changes with every step of the camera; this one is a point that stays where the sky is. The caller reads sF at uvF and
// compares both with shadeStarGate first; here, each must also stand above last frame's image 4 px to either side.
// The one call the stars make in dhWaterReflection: the swell's image cut (cut: scr past the gate) and the flat sea's star
// (flat: sF past the gate), returned in star. One call and not two: a second call site in this stage slowed every far pixel,
// star or not (+0.19 ms over a far sea at 4K, the call taken by one pixel in a thousand; docs/dev/WATER.md).
static __attribute__((noinline)) float3 dhWaterStar(float3 scr, float2 uvp, float3 rf, float keep, bool cut, float3 sF, float2 uvF, float3 rflat,
                                                    float keepFlat, bool flat, texture2d<half> lut, sampler lutS, texture2d<half> prev,
                                                    texture2d<half> prevDepth, float prevExposure, constant ShadeFrame &f, constant ShadeLook &L,
                                                    thread float3 &star) {
	// one body for both, run once or twice: two copies of it made this stage slower for every far pixel
	constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::normalized);
	float night = smoothstep(0.10, 0.22, -f.sunDirWorld.w);
	float pixelAngle = 2.0 * atan(1.0 / max(abs(f.proj[1][1]), 1e-3)) * f.screen.w;
	float2 px = float2(4.0 / float(prev.get_width()), 0.0);
	for (int i = cut ? 0 : 1, n = flat ? 2 : 1; i < n; i++) {
		bool fl = i == 1;
		float3 c = fl ? sF : scr, d = fl ? rflat : rf;
		float2 uv = fl ? uvF : uvp;
		float side = max(shadeLuma(float3(prev.sample(lin, saturate(uv + px), level(0.0)).rgb)),
		                 shadeLuma(float3(prev.sample(lin, saturate(uv - px), level(0.0)).rgb))) / prevExposure;
		if (shadeLuma(c) <= side * 1.15) continue;
		float4 atmo = shadeSkyLookupRGBA(d, lut, lutS, f);
		float3 st = min(max(c - atmo.rgb, 0.0), shadeStarsSeen(d, f, L, atmo.a, pixelAngle, fl ? 1.6 : 2.0));
		if (fl) {
			// the sky was there (or a LOD, which the depth does not hold: darker than the sky at night, nothing above the LUT)
			constexpr sampler nearestClamp(filter::nearest, address::clamp_to_edge, coord::normalized);
			half4 dz = prevDepth.gather(nearestClamp, uvF);
			float far = smoothstep(400.0, 600.0, float(min(min(dz.x, dz.y), min(dz.z, dz.w))));
			float2 edge = saturate(min(uvF, 1.0 - uvF) * 8.0);
			float rm = L.sunGeom.z;
			star = st * (keepFlat * night * far * edge.x * edge.y * (1.0 - smoothstep(cos(rm * 4.0), cos(rm * 2.0), dot(rflat, f.moonDirWorld.xyz))));
		} else {
			scr -= st * (1.0 - mix(1.0, keep, night));
		}
	}
	return scr;
}
#endif

// RGB is the reflected radiance times Fresnel plus glint. Alpha is Fresnel, used to attenuate the body.
static float4 dhWaterReflection(float3 p, float3 v, float d, float4 pdxz, half sky, half shadow, constant ShadeFrame &sf,
	constant ShadeLook &sl, constant ShadeGpu &sg, constant ShadeResources &sr, texture2d<half> skyLut, sampler skyLutSmplr) {
	if (sl.user1.x <= 0.0) return float4(0.0);
	float open = float(shadeSkyCurve(sky));
	if (open <= 0.001) return float4(0.0);
	// Retain only the variance of unresolved swell. A constant slope here darkens grazing reflections.
	float3 ns = float3(0.0, 1.0, 0.0), nr = ns;
	float lost = 0.0;
	if (sl.user2.z > 0.0) {
		float2 x = p.xz + sf.cameraFract.xz + fmod(sf.cameraBlock.xz, 2048.0);
		float amp = sl.user2.z * (1.0 + 0.6 * sf.weather.y);
		float4 sw;
		if (sr.waterSwell.get_width() > 1) {
			constexpr sampler swellSmplr(filter::linear, mip_filter::linear, address::repeat, max_anisotropy(4));
			half4 sb = sr.waterSwell.sample(swellSmplr, x * (1.0 / 512.0), gradient2d(pdxz.xy * (1.0 / 512.0), pdxz.zw * (1.0 / 512.0)));
			float2 sg2 = float2(sb.xy);
			sw = float4(sg2 * amp, float(sb.z), max(float(sb.w) - dot(sg2, sg2), 0.0) * (amp * amp));
		} else {
			sw = dhWaterSwell(x, sf.sunPath.w, pdxz, amp);
		}
		float2 s = dhWaterSwellMask(sw.xy, v, SHADE_DH_SWELL_MASK);
		ns = normalize(float3(-s.x, 1.0, -s.y));
		nr = normalize(float3(-s.x * sl.user2.w, 1.0, -s.y * sl.user2.w));
		lost = sw.w;
	}
	float c = mix(max(-v.y, 0.02), max(dot(-v, ns), 0.02), SHADE_DH_SWELL_FRESNEL);
	float cosV = sqrt(c * c + lost * SHADE_DH_SWELL_FRESNEL);
	float m = 1.0 - saturate(cosV);
	float fr = min((0.0204 + 0.9796 * m * m * m * m * m) * sl.user1.x, 1.0);
	float3 rf = reflect(v, nr);
	rf = normalize(float3(rf.x, max(rf.y, 0.01), rf.z));
	// (FT2.8, audit idx 115) the screen-space part first; the sky LUT and the clouds' dome only where it doesn't cover it all
	float3 scr = float3(0.0);
	float wS = 0.0;
	// (mcopt.shade.water.starRefl / .starReflFixed) the stars' share, and whether they are drawn once, where a flat sea mirrors them
#ifdef SHADE_WATER_STARS
	uint q = (uint(sl.user1.y) >> 8) & 255u;
	bool starFixed = q != 0u && ((int(sl.user1.y) >> 16) & 1) != 0;
	float3 starFlat = float3(0.0), sF = float3(0.0);
	float2 uvS = float2(0.0), uvF = float2(0.0);
	float keepS = 1.0, frF = 0.0;
	bool cutS = false, flatS = false;
#endif
	// w3 (Gael: the far sea's reflections looked low quality, a flat colour): where the flat mirror direction is on
	// screen, the rendered sky there (last frame's HDR image, as the near water's shadeWaterSkyRefl does): the clouds at
	// full resolution, the sunset's colours, the far islands (LODs are not in the depth: they count as sky). Anything the
	// depth holds nearer than ~500 blocks (the game's own chunks) is not what the far sea mirrors: the dome / LUT there.
	// Faded out over the last 1/8 of the screen. Needs TAAU's depth of that image (ShadeLook.ssr.y).
	if (sl.ssr.x > 0.5 && sl.ssr.y > 0.5 && (int(sl.user1.y) & 1) != 0) { // (1.1) user1.y bit 0 clear: the player chose sky-only reflections
		float4 pc = sl.prevViewProjNoJitter * float4(rf, 0.0); // (FT2.8, as audit idx 35: the TAA history is unjittered)
		if (pc.w > 1e-4) {
			// (FT2.8, audit idx 117) the edge fade from where the texel is actually read (last frame's, unclamped), not this
			// frame's position: border pixels smeared in while turning
			float2 uvp0 = pc.xy / pc.w * 0.5 + 0.5;
			float wgt = saturate(min(uvp0.x, 1.0 - uvp0.x) * 8.0) * saturate(min(uvp0.y, 1.0 - uvp0.y) * 8.0);
			float2 uvp = saturate(uvp0);
			constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::normalized);
			// (FT2.8, audit idx 105) the nearest surface of the footprint, not a bilinear mean: at a near hill's silhouette the
			// mean of sky and hill passed as sky and pulled the hill into the far sea's reflection
			constexpr sampler nearestClamp(filter::nearest, address::clamp_to_edge, coord::normalized);
			if (wgt > 0.0) {
				half4 dz = sr.prevDepth.gather(nearestClamp, uvp);
				wgt *= smoothstep(400.0, 600.0, float(min(min(dz.x, dz.y), min(dz.z, dz.w))));
			}
			// (FT2.8, audit idx 104) not the sun's / moon's disc: the glint below already stands for the sun on this wavy sea, and
			// the disc mirrored sharp from last frame's image counted it twice (and popped at the screen-edge fade)
			wgt *= 1.0 - smoothstep(cos(4.0 * sl.sunGeom.y), cos(1.5 * sl.sunGeom.y), dot(rf, sf.sunDirWorld.xyz));
			wgt *= 1.0 - smoothstep(cos(4.0 * sl.sunGeom.z), cos(1.5 * sl.sunGeom.z), dot(rf, sf.moonDirWorld.xyz));
			if (wgt > 0.0) {
				scr = float3(sr.prevScene.sample(lin, uvp).rgb) / max(sg.exposure.z, 1e-6);
#ifdef SHADE_WATER_STARS
				if (q != 0u) {
					bool soft = q >= 101u;
					float keep = float(soft ? q - 101u : q) * 0.01;
					// soft: the swell's tilt of the mirror (and, far out, the slope it no longer resolves) spreads a star
					if (starFixed) keep = 0.0;
					else if (soft) {
						float3 rsS = reflect(v, ns);
						rsS.y = abs(rsS.y);
						float sp2 = (length_squared(rsS - rf) + 4.0 * lost) / (0.06 * 0.06);
						keep /= 1.0 + sp2;
					}
					cutS = keep < 1.0 && sf.sunDirWorld.w < -0.10 && shadeLuma(scr) > shadeStarGate(sf); // (night only)
					keepS = keep;
					uvS = uvp;
				}
#endif
				wS = wgt;
			}
		}
	}
#ifdef SHADE_WATER_STARS
	if (starFixed && sf.sunDirWorld.w < -0.10 && sl.ssr.x > 0.5 && sl.ssr.y > 0.5 && (int(sl.user1.y) & 1) != 0) {
		// the flat sea's own Fresnel: the swell's would make the star wink as each wave passes under it. No read where the
		// mirror returns too little of a star to show (as water.metal)
		float mF = 1.0 - saturate(max(-v.y, 0.02));
		float frS = min((0.0204 + 0.9796 * mF * mF * mF * mF * mF) * sl.user1.x, 1.0);
		float show = frS * (float(q >= 101u ? q - 101u : q) * 0.01) * 80.0 - 1.0;
		if (show > 0.0) {
			float3 rflat = normalize(float3(v.x, max(-v.y, 0.01), v.z));
			float4 pf = sl.prevViewProjNoJitter * float4(rflat, 0.0);
			uvF = pf.xy / max(pf.w, 1e-4) * 0.5 + 0.5;
			if (pf.w > 1e-4 && all(uvF > 0.0) && all(uvF < 1.0)) {
				constexpr sampler linF(filter::linear, address::clamp_to_edge, coord::normalized);
				sF = float3(sr.prevScene.sample(linF, uvF, level(0.0)).rgb) / max(sg.exposure.z, 1e-6);
				// twice the cut's gate: a star's core, not its skirt (see docs/dev/WATER.md for what the skirt cost)
				flatS = shadeLuma(sF) > 2.0 * shadeStarGate(sf);
				frF = frS * open * saturate(show);
			}
		}
	}
	if (cutS || flatS) {
		scr = dhWaterStar(scr, uvS, rf, keepS, cutS, sF, uvF, normalize(float3(v.x, max(-v.y, 0.01), v.z)), float(q >= 101u ? q - 101u : q) * 0.01, flatS,
			skyLut, skyLutSmplr, sr.prevScene, sr.prevDepth, max(sg.exposure.z, 1e-6), sf, sl, starFlat);
		starFlat *= frF;
	}
#endif
	float3 refl = scr;
	if (wS < 1.0) {
		float3 rs = reflect(v, ns);
		rs.y = abs(rs.y);
		float3 r = normalize(mix(rs, rf, 0.6));
		float3 skyR = shadeSkyLookup(r, skyLut, skyLutSmplr, sf) * shadeNightDepth(r, sf, sl); // (night depth: as the sky drawn)
#ifdef SHADE_WATER_EDGE_REFL
		float4 cd = shadeCloudsDome(rf, sl, sr.cloudDome);
#else
		float4 cd = shadeCloudsDome(r, sl, sr.cloudDome);
#endif
		skyR = skyR * cd.a + cd.rgb;
		if (sl.waterSky.y > 0.5) skyR = shadeForeignSky(r, sf, sl, sg.exposure.x); // (issue #216) another mod's sky, as the near water
		refl = mix(skyR, scr, wS);
	}
	refl *= open;
	float3 glint = 0.0;
	float mask = smoothstep(0.15, 0.85, float(shadow)) * open * shadeGlintDisc(sf) * sl.user1.x * sl.user2.x;
	if (mask > 0.0) {
		// shadeWaterAbove passes GGX alpha (roughness squared) to shadeGgxSpec. Square it only once.
		float far = saturate(d / 110.0);
#ifdef SHADE_WATER_GLINT_GRAZE
		far *= 1.0 - smoothstep(0.1, 0.4, -v.y);
#endif
		float alpha = 0.035 * SHADE_DH_GLINT_SHARP + 0.10 * far + 0.06 * sl.wet.w;
		float a2 = alpha * alpha + lost;
		float3 l = sf.lightDirWorld.xyz, h = normalize(l - v);
		float nh = saturate(dot(ns, h)), nl = saturate(dot(ns, l)), nv = max(dot(ns, -v), 1e-3);
		float dd = nh * nh * (a2 - 1.0) + 1.0;
		float vis = 0.5 / max(nl * sqrt(nv * nv * (1.0 - a2) + a2) + nv * sqrt(nl * nl * (1.0 - a2) + a2), 1e-5);
		float mh = 1.0 - saturate(dot(h, -v));
		float spec = a2 / (dd * dd) * vis * nl * (0.0204 + 0.9796 * mh * mh * mh * mh * mh);
		glint = sf.sunColor.rgb * min(spec, 60.0) * (mask * shadeGlintClouds(l, sl, sr.cloudDome));
	}
#ifdef SHADE_WATER_STARS
	return float4(refl * fr + glint + starFlat, fr);
#else
	return float4(refl * fr + glint, fr);
#endif
}
#endif

#ifdef SHADE_DH_BLOCKS
// The class of the block (DhBlocks.java), in the bits of DH's material.
#define SHADE_DH_KIND_PLANT 1u
#define SHADE_DH_KIND_WARM 2u
#define SHADE_DH_KIND_COOL 3u

// Lamps glow as in the chunks (terrain_own.metal): most of the light they get goes, their own takes its place. A far
// face is close to its texture's mean, where the hot texels the chunks look for are gone, so a lamp takes the mean of their glow
// over its texture (glowstone, shroomlight, redstone lamp, ochre froglight; sea lantern): docs/dev/DH.md.
static float3 dhGlow(float3 lit, half3 srgb, uint kind, bool netherLit, constant ShadeLook &L) {
	float3 lin = float3(shadeToLinear(srgb));
	if (kind == SHADE_DH_KIND_COOL) return shadeEmLook(L, SHADE_EM_TINT) ? lit * 0.36 + shadeCoolGlow(lin, 1.25) * L.user0.w : lit;
	return lit * (shadeEmLook(L, SHADE_EM_WARM) ? 0.76 : 1.0) + lin * float3(1.25, 1.25, 0.7) * ((netherLit ? 1.25 : 1.0) * L.user0.w);
}
#endif

// The light of a crossed grass blade standing on an up face, from that face's own light (shadeLit2 with n up, not thin).
// The two differ only in the terms that depend on the normal: the sun's N.L (thin: 0.3 + 0.5 |N.L|), the ambient (the side
// colours in place of the sky's) and, in v2, the warm fill, face factor and thin blades' sheen against the sun. Torch light,
// the minimum and the albedo are the same, so adding just the differences recovers the blade's light up to half-precision
// rounding. A second shadeLit2 call slowed every DH pixel even with the key off (16.8 -> 10.9 ms a frame at a shore
// over DH land, M1 Max, 2560x1440 at 0.8, docs/dev/DH.md).
static float3 dhGrassLight(float3 ground, half3 albedo, half sky, half shadow, constant ShadeFrame &f, constant ShadeLook &L,
#ifdef SHADE_AO
		float look2Near, ShadeAoLight aoLight) {
#else
		float look2Near) {
#endif
	bool v2 = shadeFeature(L, SHADE_FEATURE_LIGHT_V2);
	float3 Ld = f.lightDirWorld.xyz;
	half nlUp = half(Ld.y), nlBlade = half(float(0.707h) * (Ld.x + Ld.z));
	half ndlUp = v2 ? shadeSunShape(nlUp, L.fantasy.x) : saturate(nlUp);
	half gate = f.flags.z != 0 ? smoothstep(half(0.3), half(0.8), sky) : sky * sky * sky * sky;
	half3 sun = half3(f.sunColor.xyz);
	half3 direct = sun * (((half(0.3) + half(0.5) * abs(nlBlade)) - ndlUp) * shadow * gate);
	float2 axis = shadeSkyAxis(f);
	half towardSun = half(float(0.707h) * (axis.x + axis.y)) * half(0.5) + half(0.5);
	half3 side = mix(half3(f.ambientAway.xyz), half3(f.ambientToward.xyz), towardSun);
	half g = shadeSkyCurve(sky);
	half3 ambient = (side - half3(f.ambientSky.xyz)) * g;
	half3 fill = half3(0.0h);
	if (v2) {
		ambient *= half3(L.ambientArt.rgb);
		if (L.fantasy.y > 0.0) ambient = shadeFantasyFill(ambient, L);
		fill = sun * (half(L.ambientArt.w) * shadow * (saturate(nlUp) - saturate(nlBlade)) * g * g * gate) * half3(L.bounce.rgb);
		if (L.user3.x > 0.0) {
			half natural = half(min(L.user3.x, 1.0));
			ambient *= mix(half(1.0), mix(half(0.45), half(0.85), g), natural);
			fill *= mix(half(1.0), mix(half(0.35), half(0.65), g), natural);
			if (L.user3.x > 1.0) {
				half extra = half(L.user3.x - 1.0);
				ambient *= mix(half(1.0), mix(half(0.65), half(0.90), g), extra);
				fill *= mix(half(1.0), mix(half(0.60), half(0.85), g), extra);
			}
		}
	}
	bool under = SHADE_CAMERA_UNDERWATER(f);
	if (under) {
		direct *= half3(0.22h, 0.5h, 0.62h);
		ambient *= half3(0.35h, 0.62h, 0.8h);
		fill *= half3(0.3h, 0.55h, 0.7h);
	}
#ifdef SHADE_AO
	// The ground already includes the attenuated torch. Only the blade's ambient and fill deltas need AO.
	ambient *= aoLight.visibility;
	fill *= aoLight.visibility;
#ifdef SHADE_SSGI
	// Both normals receive the same bounce RGB. Only the unreplaced share of warm fill differs.
	half hit = aoLight.bounceLight.a;
	fill *= 1.0h - min(min(half(L.dimTint.x), 1.0h) * hit, 0.95h);
#endif
#endif
	float3 lit = ground + float3(albedo) * float3(direct + ambient + fill);
	if (v2) {
		// The up face's factor is 1. Thin blades skip the look's extra side darkening.
		lit *= float(half(1.0h) - half(0.06h) * half(0.707h));
		if (L.look2a.x > 0.0 && !under)
			lit += float3(sun) * mix(float3(1.0), saturate(float3(albedo) / max(dot(float3(albedo), float3(0.2126, 0.7152, 0.0722)), 0.02)), L.look2a.z)
				* (L.look2a.x * look2Near * float(shadow * gate));
	}
	return max(lit, float3(0.0));
}

// (#167) The sun's share of the haze a LOD adds. The near terrain gets its haze from the final pass with the sun whole, and
// the VL's air mode then takes back out the glow of the air that lies in shadow (vl.metal: hazeLit against hazeAll along
// the ray; over open land that is the clouds' shadow). The LODs are not in that pass's depth, so they kept the haze with
// the sun whole and stood brighter and bluer than the chunks beside them under a broken sky. Here: the shadowed share of
// the ray's air, from DH_HAZE_TAPS taps of the clouds' shadow map over the part of the ray the map covers, each weighted by
// the air layer's density at its height as the march weights its steps; the air past the map counts as lit, with the
// density at its middle (the map says nothing there, and the terrain's own cloud shadow reads 1 there too). Times the air
// mode's own gain (ShadeLook.handGlow.w, 0 while it is not running: ShadeLook.dhHaze).
// A tap is kept to one fetch and one exp2: the map's edge fade of shadeCloudShadowRay is not needed (the taps stay on the
// map). What was tried and left out, with its numbers in docs/dev/DH.md: the aerial blend's glow around the sun, which the
// air mode shadows too (twice the cost for one view in five); the mist layer's density in the weights and an end at the
// air march's own (neither came closer to the chunks); noinline (three times the cost, key on or off).
#ifndef DH_HAZE_TAPS
#define DH_HAZE_TAPS 3
#endif
static inline float dhHazeSun(float3 p, float d, constant ShadeFrame &f, constant ShadeLook &L, texture2d<half> map) {
	if (L.clouds0.z <= 0.0 || d < 1.0 || shadeCloudDev(L, SHADE_CLOUD_DEV_NO_VL)) return 1.0;
	float3 v = p / d;
	ShadeCloudRay r = shadeCloudRay(v, L);
	// where the ray leaves the map (the camera is at its middle)
	float2 left = select(r.uv0, 1.0 - r.uv0, r.duv > 0.0) / max(abs(r.duv), 1e-7);
	float n = min(d, max(min(left.x, left.y), 0.0));
	// the air layer's density along the ray: exp2(-max(h0 + dh * t, 0))
	float invH = 1.442695 / max(L.fogR.w, 1e-4);
	float h0 = (f.cameraBlock.y + f.cameraFract.y - L.fogMisc.x) * invH, dh = v.y * invH;
	float seg = n / float(DH_HAZE_TAPS);
	float dark = 0.0, all = 0.0;
	for (int i = 0; i < DH_HAZE_TAPS; i++) {
		float t = seg * (float(i) + 0.5);
		float w = exp2(-max(h0 + dh * t, 0.0));
		// (shadeCloudShadowRay's fade for air up in the cloud layer and above it)
		float under = 1.0 - smoothstep(L.clouds0.x - 16.0, L.clouds0.x + 40.0, r.dy * t);
		dark += w * under * (1.0 - float(map.sample(shadeCloudSampler, r.uv0 + r.duv * t, level(0.0)).r));
		all += w;
	}
	float past = (d - n) * exp2(-max(h0 + dh * (0.5 * (d + n)), 0.0));
	return max(1.0 - L.handGlow.w * L.clouds0.z * dark * seg / max(all * seg + past, 1e-9), 0.0);
}

#ifdef SHADE_AO
// The existing depth test and discards select the visible opaque fragment. Store its linear
// depth in the same units as the AO history, without touching DH's colour, alpha or D32.
struct DhResult {
	float4 color [[color(0)]];
	float z [[color(1)]];
};
#define DH_RESULT(c) DhResult{c, viewZ}
#else
#define DhResult float4
#define DH_RESULT(c) c
#endif

fragment DhResult main0(DhIn in [[stage_in]], constant DhFrag &u [[buffer(MCOPT_SLOT_fragUniformBlock)]],
                      texture2d<float> atlas [[texture(MCOPT_SLOT_uBlockAtlas)]], sampler atlasSmplr [[sampler(MCOPT_SLOT_uBlockAtlas)]],
                      constant ShadeFrame &sf [[buffer(16)]], constant ShadeLook &sl [[buffer(17)]], constant ShadeGpu &sg [[buffer(18)]],
                      constant ShadeResources &sr [[buffer(19)]], texture2d<half> skyLut [[texture(17)]], sampler skyLutSmplr [[sampler(13)]],
                      texture2d<float> lightMap [[texture(MCOPT_SLOT_uLightMap)]], sampler lightMapSmplr [[sampler(MCOPT_SLOT_uLightMap)]],
#ifdef SHADE_DH_TRANSLUCENT
                      float4 bed [[color(0)]],
#endif
                      float4 fragCoord [[position]]) {
	uint face = (in.pk >> 8) & 7u, tile = (in.pk >> 11) & 0xFFFFu, l = in.pk & 0xFFu;
#ifdef SHADE_DH_34
	bool model = (in.pk & (1u << 27)) != 0u;
#endif
#ifdef SHADE_DH_SKY_HIGH
	half2 light = half2(half(l & 15u), half(l >> 4)) / 15.0h;
#else
	half2 light = half2(half(l >> 4), half(l & 15u)) / 15.0h; // x block light, y sky light, 0..1
#endif
	float3 p = in.p;
#ifdef SHADE_AO
	float viewZ = (sf.viewProj * float4(p, 1.0)).w;
#endif
	float d = length(p);
	// the tile's mip gradients, before any discard (the whole 2x2 quad takes part), as at native resolution under TAAU
	// (cameraBlock.w: the render scale, mip bias log2(scale), like Sodium's terrain)
	// Use the unwrapped varying for gradients so crossing a block never forces a coarser mip.
	float mipScale = (sf.cameraBlock.w > 0.0 ? sf.cameraBlock.w : 1.0) * 16.0;
	float2 tdx = dfdx(in.cell) * mipScale, tdy = dfdy(in.cell) * mipScale;
#ifdef SHADE_DH_TRANSLUCENT
	float4 pdxz = float4(dfdx(p).xz, dfdy(p).xz); // (candidate 6) the swell's footprint, here where the whole quad runs
#endif
	// the game's chunks own everything nearer than DH's clip distance: a hard cut, or a dithered one over 1-1.5x of it
	// (SHADE_DH_NOCLIP, dev: none, to price the discard: a pipeline that may discard loses the GPU's hidden-surface removal)
#ifndef SHADE_DH_NOCLIP
	if (u.dither != 0u) {
		if (smoothstep(u.clipDistance, u.clipDistance * 1.5, d) <= dhBayer(fragCoord.xy) + 0.001) discard_fragment();
	} else if (u.clipDistance > 0.0 && d < u.clipDistance) {
		discard_fragment();
	}
#endif
	// albedo: the block's colour, with the tile's detail around it (the tile stores the texture relative to its mean,
	// 0.5 = the mean: x2), weighed by the tile's alpha
	half3 srgb = in.color.rgb;
	half opacity = in.color.a;
	if (tile != 0u) {
		float2 cellOrigin = float2(float(tile & 255u), float(tile >> 8)) * 16.0;
		float2 asz = float2(atlas.get_width(), atlas.get_height());
#ifdef SHADE_DH_34
		float2 tuv = model ? clamp(in.cell, 0.0, 0.999) : dhTileUv(in.cell, face);
		// Cut out clear model texels at full resolution, even when the filtered colour comes from a coarser mip.
		if (model && atlas.read(uint2(cellOrigin + tuv * 16.0), 0).a == 0.0) discard_fragment();
#else
		float2 tuv = dhTileUv(in.cell, face);
#endif
		float4 t = atlas.sample(atlasSmplr, (cellOrigin + tuv * 16.0) / asz, gradient2d(tdx / asz, tdy / asz));
		srgb = mix(srgb, saturate(srgb * half3(t.rgb) * 2.0h), half(t.a));
#if defined(SHADE_DH_35) && defined(SHADE_DH_TRANSLUCENT)
		// (DH 3.5) glass has its texture's own opacity: a solid frame around a clear pane. Water keeps DH's, which its body needs.
		if (opacity < 0.998h && (in.pk >> 28) != 12u) opacity = half(t.a);
#endif
	}
	// not lit by the shade model (Nether / End without the dims module's light, the setup fallback's vanilla frames): the
	// game's lightmap, as DH draws it, and the game's fog colour over the environmental range
	if (sf.flags.x > SHADE_DIM_END || (sf.flags.x != SHADE_DIM_OVERWORLD && !shadeDimsLit(sf))) {
		// the game's lightmap at those levels (u = block light, v = sky light, texel centres), as DH draws it
		float3 v = float3(srgb) * lightMap.sample(lightMapSmplr, (float2(light) * 15.0 + 0.5) / 16.0, level(0.0)).rgb;
		float fa = saturate((d - sf.fogRange.x) / max(sf.fogRange.y - sf.fogRange.x, 1.0)) * sf.fogColor.a;
		return DH_RESULT(float4(mix(v, sf.fogColor.rgb, fa), opacity));
	}
	half3 n = dhNormal(face);
	half block = light.x, sky = light.y;
	half3 albedo = shadeToLinear(srgb);
	uint mat = in.pk >> 28; // DH material (dh_terrain.vs)
#ifdef SHADE_DH_BLOCKS
	bool glows = (mat == SHADE_DH_KIND_WARM || mat == SHADE_DH_KIND_COOL) && shadeDh(sl, SHADE_DH_GLOW) && sl.user0.w > 0.0;
	if (shadeDh(sl, SHADE_DH_COVERAGE) && shadeDh(sl, SHADE_DH_FACES))
		return DH_RESULT(mat == 0u ? float4(0.25, 0.25, 0.25, 1.0) : float4(mat == SHADE_DH_KIND_WARM, mat == SHADE_DH_KIND_PLANT || mat == SHADE_DH_KIND_WARM, mat >= SHADE_DH_KIND_COOL, 1.0));
#endif
	if (shadeDh(sl, SHADE_DH_FACES)) return DH_RESULT(float4(0.05, face == 1u ? 0.8 : 0.05, 0.85, 1.0));
	if (shadeDh(sl, SHADE_DH_COVERAGE)) {
#ifdef SHADE_DH_TRANSLUCENT
		return DH_RESULT(float4(0.0, 0.9, 0.9, 1.0));
#else
		return DH_RESULT(float4(0.9, 0.0, 0.9, 1.0));
#endif
	}
	bool overworld = sf.flags.x == SHADE_DIM_OVERWORLD;
	float ex = max(sg.exposure.x, 1e-6);
	float3 radiance;
	half outAlpha = opacity;
	// In direct mode the far fade only asks whether alpha is positive. Between DH's opaque and
	// translucent draws use codes 1..254 for bed heights -64..189, keeping 0 for empty pixels.
	bool useBed = shadeDh(sl, SHADE_DH_ABSORPTION) && sl.waterShadow.y > 0.5 && overworld && sf.flags.y == 0;
	float yWorld = sf.cameraBlock.y + sf.cameraFract.y + p.y;
#ifdef SHADE_DH_TRANSLUCENT
	float3 bedWeight = 0.0;
#else
	if (useBed && in.color.a >= 0.99h) outAlpha = half(clamp(yWorld + 65.0, 1.0, 254.0) / 255.0);
#endif
	if (!overworld) {
		// Nether / End with the dims module: the dimension's own light (shade_dims.metal), as Sodium's terrain without sky light
		radiance = shadeLit2(albedo, n, half(0.0), block, half(0.0), false, false, sf, sl, shadeLook2Near(p, sl), p);
		radiance += shadeLitDimsExtra(albedo, n, half(1.0), false, false, p, sf, sl);
#ifdef SHADE_DH_BLOCKS
		if (glows) radiance = dhGlow(radiance, srgb, mat, sf.flags.x == SHADE_DIM_NETHER, sl);
#endif
	} else {
#ifdef SHADE_DH_TRANSLUCENT
		bool water = face == 1u && (in.pk >> 28) == 12u; // DH material, not alpha: glass and ice also have translucent tops
#else
		const bool water = false;
#endif
		// Match shadeShadow2 beyond the outer cascade, including its disabled and back-facing cases.
		// Near water uses its own shadow path; the sky-light approximation is for terrain.
		half shadow = 1.0h;
		if (sky > 0.3h) {
			if (!water && sf.flags.z != 0 && !shadeDev(sf, SHADE_DEV_NO_SHADOW) && shadeFeature(sl, SHADE_FEATURE_PCSS)
				&& dot(float3(n), sf.lightDirWorld.xyz) > 0.0) shadow = smoothstep(0.75h, 0.95h, sky);
			if (shadow > 0.0h) shadow *= half(shadeCloudShadow(p, sl, sr.cloudShadow));
		}
#ifndef SHADE_DH_TRANSLUCENT
		// (FT2.8, audit idx 103) the weather layer's cheap uniform part (weather_surface.metal shadeWetSurface / shadeWetAlbedo, which
		// the LODs don't include): wet ground darkens and up faces take the snow cover's mean, so no dry, bright ring of LODs stands
		// behind the rain-darkened (or snow-covered) near terrain
		if (sl.wet.x > 0.0 || sl.wet.z > 0.001) {
			half open = smoothstep(0.90h, 0.995h, sky);
			half face = n.y > 0.5h ? 1.0h : n.y < -0.5h ? 0.0h : 0.55h;
			half2 reach = shadeWxReach(p.y + sf.cameraFract.y + sf.cameraBlock.y, sf); // (2026-10-11) snow above the snow line, rain below
			half snow = n.y > 0.5h && sl.wet.z > 0.001
				? half(smoothstep(1.0 - float(sl.wet.z) * 1.15, 1.15 - float(sl.wet.z) * 1.15, 0.65) * saturate(float(sl.wet.z) * 40.0)) * open * reach.x : 0.0h;
			half om = half(sl.wet.x) * open * face * (1.0h - snow) * reach.y;
			if (shadeWxVegLight(sf)) om *= 1.0h - 0.67h * shadeWxVegHue(albedo); // (2026-10-12) like shadeWetAlbedo: no seam at the chunks' edge
			if (om > 0.0h) albedo = pow(max(albedo, half3(1e-4h)), half3(1.0h + 0.65h * om)) * (1.0h - 0.08h * om);
			if (snow > 0.0h) albedo = mix(albedo, half3(0.86h, 0.88h, 0.92h), snow);
		}
#endif
#ifdef SHADE_DH_TRANSLUCENT
		// (1.1) the player's water colour (ShadeSettings; ShadeLook.vl: linear, weight in w): the LODs' water takes its hue and keeps
		// DH's brightness, so the far sea matches the near water's chosen colour
		// (review) the bed codes saturate at y 189: a higher lake keeps the estimate instead of reading as deep water
		bool bedBody = useBed && water && yWorld < 188.0 && !shadeDev(sf, SHADE_DEV_FLAT_LIGHT);
		if (water && sl.vl.w > 0.0) {
			float3 u = sl.vl.rgb;
			float k = shadeLuma(float3(albedo)) / max(shadeLuma(u), 1e-3);
			albedo = half3(mix(float3(albedo), min(u * k, float3(1.0)), sl.vl.w));
		}
#endif
		// Water uses the same white receiver as terrain_own.metal; absorption supplies its colour below.
		half3 receiver = water ? half3(1.0h) : albedo;
#ifdef SHADE_AO
		ShadeAoLight aoLight = shadeAoLight(p, sf, sl, sr, viewZ);
#ifndef SHADE_DH_TRANSLUCENT
		shadow *= aoLight.contact; // the surfaces it marched include the LODs: no step at the chunks' edge
#endif
		radiance = shadeLit2(receiver, n, sky, block, shadow, false, false, sf, sl, shadeLook2Near(p, sl), p,
			0.0h, false, aoLight.visibility, aoLight.blockVisibility
#ifdef SHADE_SSGI
			, aoLight.bounceLight
#endif
			);
#else
		radiance = shadeLit2(receiver, n, sky, block, shadow, false, false, sf, sl, shadeLook2Near(p, sl), water ? float3(0.0) : p);
#endif
#ifndef SHADE_DH_TRANSLUCENT
		// DH folds short grass into the colour of the block under it. Those tops arrive as UNKNOWN (0)
		// alongside bare GRASS (13). Use the crossed plant's light in the middle of each such green cell.
		// The footprint softens the square edges and fades back to the tile mean in the distance.
#ifdef SHADE_DH_BLOCKS
		if (shadeDh(sl, SHADE_DH_GRASS) && face == 1u && mat == SHADE_DH_KIND_PLANT && d < 360.0) {
			const half green = 1.0h; // the block says so: dry grass and flowers too
#else
		if (shadeDh(sl, SHADE_DH_GRASS) && face == 1u && mat == 0u && d < 360.0) {
			half green = smoothstep(0.0h, 0.065h, in.color.g - max(in.color.r, in.color.b));
#endif
			if (green > 0.0h) {
				float2 q = fract(in.cell) - 0.5;
				float cover = (1.16 - smoothstep(0.13, 0.37, dot(q, q))) * (1.0 - smoothstep(190.0, 360.0, d));
#ifdef SHADE_AO
				float3 grass = dhGrassLight(radiance, albedo, sky, shadow, sf, sl, shadeLook2Near(p, sl), aoLight);
#else
				float3 grass = dhGrassLight(radiance, albedo, sky, shadow, sf, sl, shadeLook2Near(p, sl));
#endif
				radiance = mix(radiance, grass * 0.88, saturate(cover * float(green)));
			}
		}
#endif
#ifdef SHADE_DH_BLOCKS
		if (glows) radiance = dhGlow(radiance, srgb, mat, false, sl);
#endif
		// (FT2.7, audit idx 74) a lightning flash lights the LODs like the terrain (shadeWxFlash): no dark seam at the chunks' edge
		if (sl.flash.w > 0.0) {
			half gk = shadeSkyCurve(sky);
			radiance += float3(receiver) * float3(0.78, 0.86, 1.0) * (sl.flash.w * (saturate(dot(float3(n), sl.flash.xyz)) * 0.65 + 0.35) * float(gk * gk));
		}
#ifdef SHADE_DH_TRANSLUCENT
		if (water && !shadeDev(sf, SHADE_DEV_FLAT_LIGHT)) {
			float3 v = p / max(d, 1e-4);
			float3 litWhite = radiance;
			float4 mirror = dhWaterReflection(p, v, d, pdxz, sky, shadow, sf, sl, sg, sr, skyLut, skyLutSmplr);
			if (bedBody) {
				// The bed's height is known (useBed): absorb along the real path down to it instead of the angle and distance
				// estimate below. DH water (12) includes the grey sprite mean: approximate the biome tint before the same
				// absorption, clarity and in-scatter as shadeWaterAbove. No bed under the pixel means deep water.
				float fr = mirror.a;
				half3 sigma = shadeWaterExtinction(saturate(in.color.rgb * 1.45h), &sl);
				// One block of vertical quantization. Give even a step's top half a block of margin
				// to stop single bright bed texels showing through the shallows at the transition.
				float dy = bed.a > 0.0 && bed.a < 1.0 ? max(yWorld - (bed.a * 255.0 - 65.0), 1.5) : 128.0;
				float path = min(dy / max(-v.y, 0.01), 512.0);
				half3 thru = exp(-sigma * half(path));
				bedWeight = (1.0 - fr) * float3(thru * exp(-sigma * half(dy)));
				// The bed already has air fog. Fog only the surface's share, then mix the bed in, in linear light, at the end.
				float3 scatter = shadeWaterScatter(litWhite, sigma);
				radiance = (mirror.rgb + scatter * ((1.0 - fr) * (1.0 - float3(thru)))) / max(1.0 - bedWeight, 1e-3);
				outAlpha = 1.0h;
			} else {
				// Same deep-water limit as shadeWaterAbove. DH provides no bottom depth in this pass.
				// Retain shallow transmission when looking down nearby, then close it smoothly toward the horizon and far LODs.
				float deep = max(1.0 - smoothstep(0.10, 0.40, -v.y), smoothstep(128.0, 384.0, d));
				float3 sigmaA = float3(0.26, 0.07, 0.035) + float3((-0.09h * 2.2h * 0.693147h) * log2(max(in.color.rgb, half3(0.08138h))));
				if (sl.vl.w > 0.0) {
					float3 custom = float3(0.26, 0.07, 0.035) - 0.09 * log(max(sl.vl.rgb, float3(0.004)));
					sigmaA = mix(sigmaA, custom, sl.vl.w);
				}
				float clarity = sl.grade0.w > 0.0 ? sl.grade0.w : 1.0;
				float3 sigmaT = sigmaA / clarity + 0.022;
				float3 body = litWhite * exp(-2.0 * sigmaT) * (0.0176 / sigmaT);
				// Blend in premultiplied space. At the deep limit alpha is 1 and only the body, reflection and glint remain.
				float ba = float(in.color.a);
				float3 through = mix(litWhite * float3(albedo) * ba, body, deep);
				float coverage = mix(mix(ba, 1.0, deep), 1.0, mirror.a);
				radiance = (through * (1.0 - mirror.a) + mirror.rgb) / max(coverage, 1e-3);
				outAlpha = half(coverage);
			}
		}
#endif
		float hazeSun = sl.handGlow.w > 0.0 ? dhHazeSun(p, d, sf, sl, sr.cloudShadow) : 1.0;
		radiance = shadeFogAir2(radiance, p, 0.0, 0.0, skyLut, skyLutSmplr, sf, sl, &sr, false, hazeSun);
#ifndef SHADE_DH_TRANSLUCENT
		radiance = shadeRainbowFog(radiance, p, sf, sl);
#endif
	}
	if (shadeDev(sf, SHADE_DEV_FLAT_LIGHT)) radiance = float3(albedo) * sf.ambientSky.xyz;
	if (sf.flags.w == 2) radiance = (float3(n) * 0.5 + 0.5) / ex * 0.18; // debug view 2: normals
	float3 c = min(max(radiance, 0.0) * ex, 60000.0);
	// (FT2.8, audit idx 101) the Nether's / End's medium on the LODs too (the final pass gives it to the near terrain from the main
	// depth, which holds no LODs): sharp unhazed LOD terrain stood behind a wall of smoke at the render distance
	if (!overworld) c = shadeDimsFog(c, p, true, sf, sl, ex, false, sr.milkyWay, false);
	// the game's own fog (under water, in lava / powder snow, blindness; outside the overworld) over the environmental range
	float a = sf.fogColor.a * saturate((d - sf.fogRange.x) / max(sf.fogRange.y - sf.fogRange.x, 1.0));
	if (a > 0.0) {
		float3 t = sf.flags.y == 1 ? pow(1.0 - a, float3(2.6, 1.25, 1.0)) : float3(1.0 - a);
		c = c * t + shadeLdrToHdr(sf.fogColor.rgb, sl) * (1.0 - t);
	}
#ifdef SHADE_DH_TRANSLUCENT
	if (any(bedWeight > 0.0002)) c = mix(c, shadeLdrToHdr(bed.rgb, sl), bedWeight);
#endif
#ifdef SHADE_DH_BLOCKS
	// DH's target ends at display white. A lamp at night is past it, and its red stopping there while its green goes on made
	// orange yellow: hold the brightest channel just below, the other two in proportion.
	if (glows) {
		float3 top = shadeLdrToHdr(float3(0.98), sl);
		c *= min(1.0, min(top.r, min(top.g, top.b)) / max(max(c.r, max(c.g, c.b)), 1e-4));
	}
#endif
	return DH_RESULT(float4(shadeLinearToSrgbExact(saturate(shadeDisplay(c, sl))), outAlpha));
}
