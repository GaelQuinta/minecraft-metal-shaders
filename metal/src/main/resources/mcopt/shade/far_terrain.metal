// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// Far3D (docs/LOD3D-PLAN.md 3, 2.4): the fragment stage of the true-3D far terrain, lit by the shade model. Drawn forward
// inside the shade HDR level pass, right after the near opaque terrain, into the same targets. It gets what shade_own_fs
// (terrain_own.metal) gives a plain opaque block, in the same order, minus what it has no data for:
//   the block atlas texture (the quad's sprite tiled once per block; level 0 sampled as the near terrain samples the atlas:
//   RGSS or the anti-aliased nearest tap by the game's UseRgss, the same TAA mip scale; levels >= 1 one trilinear tap at the
//   block's on-screen size), a faint per-block brightness hash (levels >= 1, not water); the sun's / moon's shadow from the cascades where they reach and the sky-light estimate beyond
//   (shadeShadow2 does both), the volumetric clouds' shadow, shadeLit2 (sun / moon N.L, sky and ground ambient by sky light,
//   block light), the lightning flash, the weather's uniform part (wet darkening, snow cover's mean: as dh_terrain.fs), the
//   near terrain's glowing-block light (lava, hot cores) plus a glow for the emissive class where no texture says more,
//   then the same air as the near terrain: shadeFogAir2 + shadeRainbowFog with vanilla's fog amount from ShadeFrame.fogRange
//   (FarFogMixin moves the render-distance fog to the far radius for both, so there is no colour step at the hand-off),
//   shadeFinish2 (exposure, the game's own fog colour).
// Not here: PBR maps, dynamic / coloured lights (far beyond their reach), water (opaque, lit as a block), GI receiver data
// (the capture targets get 0 = "not a receiver").
//
// Assembled by ShadeFar.source(): #define MCOPT_HDR, far/far.metal (FarOut, FarFrame, farNormal, farMaskByte: w3's, only
// read here), ShadeMsl.prelude(), this file. One library. HDR world target only.
// Entries (mcfar.m picks by draw list and by the open encoder's attachments):
//   far_fs         sections the near terrain does not touch and that are not fading: no discard, so the GPU keeps its
//                  hidden-surface removal
//   far_fs_cut     the straddle list: sections the near terrain covers in part (the chunk's mask byte, 0 = far fully shown,
//                  255 = near fully drawn, ramped over the vanilla fade) and sections fading in on a ring flip (FarOut.fade,
//                  1 = fully in). Both dither against a 4x4 Bayer threshold, which the TAA resolves (plan 2.4)
//   far_fs_gi, far_fs_cut_gi   the same while the path-traced GI capture's four colour attachments are open (ShadeOwnOut's
//                  layout: 1 albedo, 2 raster depth, 3 replaced): 0 there = "not a GI receiver"
// Bindings (mcfar.m): fragment buffer(0) FarFrame, buffer(1) the mask (one byte per chunk in uint words), buffer(2) the sprite
// rects (float4 u0, v0, u1, v1 in atlas UV, entry 0 unused), texture(0) the block atlas, sampler(0) the game's atlas sampler
// (the one the own renderer binds); mc_shade_bind_render's buffers 16-19, textures 16-17, samplers 12-13.

struct FarFsGiOut {
	float4 color [[color(0)]];
	half4 albedo [[color(1)]];
	float rasterDepth [[color(2)]];
	half4 replaced [[color(3)]];
};

// FarQuad classes (plan 1.4), pk bits 4-7
#define FAR_CLASS_FOLIAGE 1u
#define FAR_CLASS_WATER 2u
#define FAR_CLASS_EMISSIVE 3u
// FarFrame.n bit 18: the game's UseRgss (the near terrain's atlas sampling)
#define FAR_N_RGSS (1u << 18)

#define FAR_FS_ARGS constant FarFrame &frame [[buffer(0)]], const device float4 *spriteRects [[buffer(2)]], texture2d<float> atlas [[texture(0)]], \
	sampler atlasSampler [[sampler(0)]], constant ShadeFrame &sf [[buffer(16)]], constant ShadeLook &sl [[buffer(17)]], constant ShadeGpu &sg [[buffer(18)]], \
	constant ShadeResources &sr [[buffer(19)]], depth2d_array<float> shadowMap [[texture(16)]], sampler shadowCompare [[sampler(12)]], \
	texture2d<half> skyLut [[texture(17)]], sampler skyLutSmplr [[sampler(13)]]
#define FAR_FS_REST frame, spriteRects, atlas, atlasSampler, sf, sl, sg, sr, shadowMap, shadowCompare, skyLut, skyLutSmplr
#define FAR_FS_PASS dfdx(in.p), dfdy(in.p), FAR_FS_REST
#define FAR_FS_PASS_D dpx, dpy, FAR_FS_REST

// own's anti-aliased nearest sample (terrain_own.metal soSampleNearestG): du, dv are the gradients to sample with
static float4 farSampleNearestG(texture2d<float> source, sampler s, float2 uv, float2 pixelSize, float2 du, float2 dv, float2 texelScreenSize) {
	float2 uvTexelCoords = uv / pixelSize;
	float2 texelCenter = round(uvTexelCoords) - 0.5f;
	float2 texelOffset = uvTexelCoords - texelCenter;
	texelOffset = (texelOffset - 0.5f) * pixelSize / texelScreenSize + 0.5f;
	texelOffset = clamp(texelOffset, 0.0f, 1.0f);
	return source.sample(s, (texelCenter + texelOffset) * pixelSize, gradient2d(du, dv));
}

// the near terrain's RGSS sample (terrain_own.metal soSampleRgss, same gate and taps): keep the two in step
static float4 farSampleRgss(texture2d<float> source, sampler s, float2 uv, float2 pixelSize, float2 du, float2 dv) {
	float2 texelScreenSize = sqrt(du * du + dv * dv);
	float minPixelSize = min(pixelSize.x, pixelSize.y);
	float blend = smoothstep(minPixelSize, minPixelSize * 2.0, max(texelScreenSize.x, texelScreenSize.y));
	float4 color = float4(0.0);
	if (blend < 1.0) color = farSampleNearestG(source, s, uv, pixelSize, du, dv, texelScreenSize);
	if (blend > 0.0) {
		float mipExact = max(0.0, 0.25 * log2(max(dot(du, du), 1e-10) * max(dot(dv, dv), 1e-10)) - log2(minPixelSize));
		float mipLow = floor(mipExact);
		const float2 offsets[4] = {float2(0.125, 0.375), float2(-0.125, -0.375), float2(0.375, -0.125), float2(-0.375, 0.125)};
#ifdef SHADE_RGSS_ONE
		float mipNearest = floor(mipExact + 0.5);
		float4 rgss = float4(0.0);
		for (int i = 0; i < 4; ++i) rgss += source.sample(s, uv + offsets[i] * pixelSize, level(mipNearest));
		rgss *= 0.25;
#else
		float4 low = float4(0.0), high = float4(0.0);
		for (int i = 0; i < 4; ++i) {
			float2 at = uv + offsets[i] * pixelSize;
			low += source.sample(s, at, level(mipLow));
			high += source.sample(s, at, level(mipLow + 1.0));
		}
		float4 rgss = mix(low, high, fract(mipExact)) * 0.25;
#endif
		color = blend >= 1.0 ? rgss : mix(color, rgss, blend);
	}
	return color;
}

// The face's texture coordinate in blocks, unwrapped (one sprite repeat per block): vanilla's default face mapping (u, v from
// the block's corner as the model baker lays a full-cube face out, v down the sides). Taken from the world position, so a
// greedy quad of many blocks tiles exactly as the blocks would and the screen derivatives stay continuous across it.
static inline float2 farFaceUv(float3 w, uint face) {
	switch (face) {
	case 0u: return float2(w.x, -w.z);  // -Y (down)
	case 1u: return float2(w.x, w.z);   // +Y (up)
	case 2u: return float2(-w.x, -w.y); // -Z (north)
	case 3u: return float2(w.x, -w.y);  // +Z (south)
	case 4u: return float2(w.z, -w.y);  // -X (west)
	default: return float2(-w.z, -w.y); // +X (east)
	}
}

// levels >= 1: blocks are a few pixels or less, so one filtered tap at the footprint's mip; the game's atlas sampler may be
// nearest, which aliases there
constexpr sampler farTrilinear(filter::linear, mip_filter::linear, address::clamp_to_edge);

// One trilinear sample of the sprite at the mip of the footprint's longer axis (the hardware's isotropic choice: blurs at
// grazing angles rather than shimmering). uv is kept half a texel of the coarser mip inside the rect so the filter never
// reads the neighbouring sprite.
static float4 farSampleFar(texture2d<float> atlas, float4 rect, float2 uv, float2 pixelSize, float2 du, float2 dv) {
	float footprint = max(length(du), length(dv)) / min(pixelSize.x, pixelSize.y);
	float mip = clamp(log2(max(footprint, 1e-6)), 0.0, float(atlas.get_num_mip_levels() - 1));
	float2 inset = 0.5 * pixelSize * exp2(ceil(mip));
	float2 lo = rect.xy + inset, hi = rect.zw - inset;
	uv = select(clamp(uv, lo, hi), (rect.xy + rect.zw) * 0.5, lo > hi);
	return atlas.sample(farTrilinear, uv, level(mip));
}

// Per-block brightness in [1 - a, 1 + a] from the integer world block, so wide flat areas don't read as one square
static inline float farBlockShade(int3 b, float a) {
	uint h = uint(b.x) * 0x8DA6B343u ^ uint(b.y) * 0xD8163841u ^ uint(b.z) * 0xCB1AB31Fu;
	h ^= h >> 15;
	h *= 0x2C1B3C6Du;
	h ^= h >> 12;
	return 1.0 + a * (float(h & 0xFFFFu) * (2.0 / 65535.0) - 1.0);
}

// 4x4 Bayer threshold in (0, 1) for this pixel: a fragment of coverage c survives where c > threshold
static inline float farBayer(float2 fragXY) {
	uint2 q = uint2(fragXY) & 3u;
	const uint m[16] = {0u, 8u, 2u, 10u, 12u, 4u, 14u, 6u, 3u, 11u, 1u, 9u, 15u, 7u, 13u, 5u};
	return (float(m[q.y * 4u + q.x]) + 0.5) * (1.0 / 16.0);
}

// what the HDR world target stores for this fragment: pre-exposed radiance
// dpx, dpy: the screen derivatives of p, taken by the entry before any discard (the whole 2x2 quad takes part, as shade_own_fs)
static inline __attribute__((always_inline)) float3 farShade(FarOut in, float3 dpx, float3 dpy, constant FarFrame &frame, const device float4 *spriteRects, texture2d<float> atlas,
	sampler atlasSampler, constant ShadeFrame &sf, constant ShadeLook &sl, constant ShadeGpu &sg, constant ShadeResources &sr,
	depth2d_array<float> shadowMap, sampler shadowCompare, texture2d<half> skyLut, sampler skyLutSmplr) {
	float3 p = in.p;
	uint cls = (in.pk >> 4) & 15u, face = in.pk & 7u;
	half3 n = half3(farNormal(in.pk));
	half block = half(in.light.x), sky = half(in.light.y);
	bool foliage = cls == FAR_CLASS_FOLIAGE;
	// the texture: texel x the quad's colour (the biome tint, white untinted), as the near terrain's texel x vertex colour;
	// sprite 0 (no sprite, or no atlas bound: far_vs then hands the flat colour) keeps the flat look x tint colour
	uint farLevel = (in.pk >> 8) & 15u;
	float4 texel = float4(1.0);
	float2 uv = float2(-1.0); // (outside every atlas rect when untextured: the lava test below does not fire)
	if (in.sprite != 0u) {
		float4 rect = spriteRects[in.sprite];
		float2 spriteSize = rect.zw - rect.xy;
		float2 c = farFaceUv(p + frame.camOffset.xyz, face);
		float2 pixelSize = 1.0 / float2(atlas.get_width(), atlas.get_height());
		// TAA render scale (cameraBlock.w, 1 at native): gradients as at native resolution, as shade_own_fs
		float mipScale = sf.cameraBlock.w > 0.0 ? sf.cameraBlock.w : 1.0;
		// (gradients from the unwrapped coordinate: fract's jump at each block edge would pick the coarsest mip there)
		// (farFaceUv is linear: it maps p's derivatives to c's)
		float2 du = farFaceUv(dpx, face) * spriteSize * mipScale, dv = farFaceUv(dpy, face) * spriteSize * mipScale;
		uv = rect.xy + fract(c) * spriteSize;
		if (farLevel != 0u) texel = farSampleFar(atlas, rect, uv, pixelSize, du, dv);
		else texel = (frame.n & FAR_N_RGSS) != 0u ? farSampleRgss(atlas, atlasSampler, uv, pixelSize, du, dv)
			: farSampleNearestG(atlas, atlasSampler, uv, pixelSize, du, dv, sqrt(du * du + dv * dv));
		// a cutout's clear texels (leaves): the far volume is solid, nothing behind them to show. Filled with the sprite's own
		// mean, darkened as the inside of a canopy, instead of whatever colour the clear texels carry [verify by eye]
		if (texel.a < 0.999) {
			float4 mean = atlas.sample(atlasSampler, (rect.xy + rect.zw) * 0.5, level(4.0));
			texel.rgb = mix(mean.rgb * 0.55, texel.rgb, saturate(texel.a)); // (straight alpha in the atlas)
		}
	}
	half3 srgb = half3(texel.rgb) * in.rgb;
	// not level 0 (it matches the near terrain across the dithered hand-off) nor water (a checker on a reflective plane)
	if (farLevel != 0u && cls != FAR_CLASS_WATER) {
		// the block behind the face (a hair inside along the normal); fades out as blocks shrink under ~2 pixels, where the
		// hash would only be noise for the TAA to chase
		float3 w = p + frame.camOffset.xyz - float3(n) * 0.01;
		float px = 1.0 / max(max(length(dpx), length(dpy)), 1e-6);
		float a = 0.045 * saturate(px - 1.0);
		if (a > 0.0) srgb *= half(farBlockShade(frame.camBlock.xyz + int3(floor(w)), a));
	}
	float fogValue = shadeVanillaFog(p, sf.fogRange.xy, sf.fogRange.zw);
	bool dims = sf.flags.x != SHADE_DIM_OVERWORLD;
	// not lit by the shade model (the Nether / End without the dims module): vanilla's look. No lightmap is bound here: its
	// block-light curve b / (4 - 3b) over the dimension's ambient floor, warm, and vanilla's face shade; the game's fog.
	if (sf.flags.x > SHADE_DIM_END || (dims && !shadeDimsLit(sf))) {
		float b = float(block);
		float3 lm = mix(float3(0.12), float3(1.0, 0.86, 0.72), b / (4.0 - 3.0 * b));
		float3 v = float3(srgb) * lm * float(shadeVanillaFace(n, sf.flags.x));
		return (shadeVanillaOut(mix(v, sf.fogColor.rgb, fogValue), sl));
	}
	if (shadeDev(sf, SHADE_DEV_FLAT_LIGHT)) return (shadeVanillaOut(float3(srgb), sl));
	half3 albedo = shadeToLinear(srgb);
	float ex = max(shadeExposure(sf, sg), 1e-6);
	bool netherLit = sf.flags.x == SHADE_DIM_NETHER;
	float3 radiance;
	half shadow = 1.0h;
	if (dims) {
		// Nether / End with the dims module: the dimension's own light, as the near terrain without sky light
		radiance = shadeLit2(albedo, n, half(0.0), block, half(0.0), false, foliage, sf, sl, shadeLook2Near(p, sl), p);
		radiance += shadeLitDimsExtra(albedo, n, half(1.0), false, foliage, p, sf, sl);
	} else {
		// as shade_own_fs: no lookup under closed sky; the cascades where they reach, the sky-light estimate past them
		if (sky > 0.3h) {
			shadow = shadeShadow2(shadowMap, shadowCompare, sf, sl, p, n, foliage, foliage, in.position.xy, sky);
			if (shadow > 0.0h) shadow *= half(shadeCloudShadow(p, sl, sr.cloudShadow));
		}
		// the weather layer's uniform part (as dh_terrain.fs: the far terrain has no puddle / snow noise): wet ground darkens, up
		// faces take the snow cover's mean, so no dry ring stands behind the rain-darkened near terrain
		if (sl.wet.x > 0.0 || sl.wet.z > 0.001) {
			half open = smoothstep(0.90h, 0.995h, sky);
			half up = n.y > 0.5h ? 1.0h : n.y < -0.5h ? 0.0h : 0.55h;
			half2 reach = shadeWxReach(p.y + sf.cameraFract.y + sf.cameraBlock.y, sf);
			half snow = n.y > 0.5h && sl.wet.z > 0.001
				? half(smoothstep(1.0 - float(sl.wet.z) * 1.15, 1.15 - float(sl.wet.z) * 1.15, 0.65) * saturate(float(sl.wet.z) * 40.0)) * open * reach.x : 0.0h;
			half om = half(sl.wet.x) * open * up * (1.0h - snow) * reach.y;
			if (shadeWxVegLight(sf)) om *= 1.0h - 0.67h * shadeWxVegHue(albedo);
			if (om > 0.0h) albedo = pow(max(albedo, half3(1e-4h)), half3(1.0h + 0.65h * om)) * (1.0h - 0.08h * om);
			if (snow > 0.0h) albedo = mix(albedo, half3(0.86h, 0.88h, 0.92h), snow);
		}
		radiance = shadeLit2(albedo, n, sky, block, shadow, false, foliage, sf, sl, shadeLook2Near(p, sl), p);
		// a lightning flash lights the far terrain like the near one
		if (sl.flash.w > 0.0) {
			half gk = shadeSkyCurve(sky);
			radiance += float3(albedo) * float3(0.78, 0.86, 1.0) * (sl.flash.w * (saturate(dot(float3(n), sl.flash.xyz)) * 0.65 + 0.35) * float(gk * gk));
		}
	}
	// Glowing blocks: shade_own_fs's rules on the texel (lava by its sprite, hot warm cores), before the air as there. Where they
	// find nothing (levels >= 1 have only a mean colour; glowstone, sea lanterns, shroomlights), the emissive class glows with its
	// own colour by its emission (the quad's block light, 0-15: magma faint, glowstone full).
	// (the emissive class skips the 0.42 gate: magma's light is 3)
	if ((block > 0.42h || cls == FAR_CLASS_EMISSIVE) && sl.user0.w > 0.0) {
		float3 glow = float3(0.0);
		if (block > 0.92h && (shadeInRect(uv, sl.lavaStill) || shadeInRect(uv, sl.lavaFlow))) {
			// (look pass, mcopt.shade.lava.look) as terrain_own.metal's: its own glow, a trace of the light it gets, no drift this far
			if (shadeEmLook(sl, SHADE_EM_LAVA)) radiance *= 0.15;
			glow = shadeLavaGlow(texel.rgb, float2(0.0), 0.0, netherLit, sl);
		} else if (in.sprite != 0u && block > 0.90h && texel.r > 0.86) {
			half luma = shadeLumaH(half3(texel.rgb));
			float warmCov = smoothstep(0.90, 0.94, float(block)) * smoothstep(0.86, 0.93, texel.r) * smoothstep(0.10, 0.20, texel.r - texel.b)
				* smoothstep(0.58, 0.78, float(luma));
			if (warmCov > 0.0) {
				if (shadeEmLook(sl, SHADE_EM_WARM)) radiance *= 1.0 - 0.65 * warmCov; // as terrain_own.metal's
				glow = shadeWarmGlow(texel.rgb, luma, warmCov, netherLit, sl);
			}
		}
		if (cls == FAR_CLASS_EMISSIVE && glow.r == 0.0 && glow.g == 0.0 && glow.b == 0.0) {
			// (a mean colour: about the warm core's strength at full emission, quadratic below) [verify by eye against near]
			float e = float(block);
			glow = float3(albedo) * (3.0 * e * e * sl.user0.w);
		}
		radiance += glow;
	}
	if (!dims) {
		// the near terrain's air (Nether / End: the final pass fogs, from the depth this stage writes)
		radiance = shadeFogAir2(radiance, p, fogValue, 0.0, skyLut, skyLutSmplr, sf, sl, &sr);
		radiance = shadeRainbowFog(radiance, p, sf, sl);
	}
	float3 rgb = shadeFinish2(radiance, fogValue, sf, sl, ex);
	if (sf.flags.w == 2) rgb = shadeVanillaOut(float3(n) * 0.5 + 0.5, sl); // debug view 2: normals
	if (sf.flags.w == 1) { // debug view 1: cascades / shadow, as shade_own_fs
		float d = length(p);
		float3 tint = sf.flags.z == 0 ? float3(1.0, 0.3, 0.3) : d < sf.cascadeSplits.x ? float3(0.4, 1.0, 0.4) : d < sf.cascadeSplits.y ? float3(0.4, 0.6, 1.0) : float3(1.0);
		rgb = shadeVanillaOut(tint * (0.25 + 0.75 * float(shadow)), sl);
	}
	return (rgb);
}

// The straddle list's dither (plan 2.4): the near terrain's share of this chunk column (mask byte) and the section's own
// fade-in (ring flip, 300 ms) against one Bayer threshold
static inline bool farDithered(FarOut in, constant FarFrame &frame, const device uint *mask) {
	float t = farBayer(in.position.xy);
	if (float(farMaskByte(in.p, in.pk, frame, mask)) * (1.0 / 255.0) > t) return true;
	return float(in.fade) <= t;
}

static inline FarFsGiOut farGi(float3 rgb) {
	FarFsGiOut out;
	out.color = float4(rgb, 1.0);
	out.albedo = 0;
	out.rasterDepth = 0;
	out.replaced = 0;
	return out;
}

fragment float4 far_fs(FarOut in [[stage_in]], FAR_FS_ARGS) {
	return float4(farShade(in, FAR_FS_PASS), 1.0);
}

fragment float4 far_fs_cut(FarOut in [[stage_in]], const device uint *mask [[buffer(1)]], FAR_FS_ARGS) {
	float3 dpx = dfdx(in.p), dpy = dfdy(in.p);
	if (farDithered(in, frame, mask)) discard_fragment();
	return float4(farShade(in, FAR_FS_PASS_D), 1.0);
}

fragment FarFsGiOut far_fs_gi(FarOut in [[stage_in]], FAR_FS_ARGS) {
	return farGi(farShade(in, FAR_FS_PASS));
}

fragment FarFsGiOut far_fs_cut_gi(FarOut in [[stage_in]], const device uint *mask [[buffer(1)]], FAR_FS_ARGS) {
	float3 dpx = dfdx(in.p), dpy = dfdy(in.p);
	if (farDithered(in, frame, mask)) discard_fragment();
	return farGi(farShade(in, FAR_FS_PASS_D));
}
