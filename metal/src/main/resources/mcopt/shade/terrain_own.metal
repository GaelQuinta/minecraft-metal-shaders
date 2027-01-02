// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Native shading's terrain fragment stage on mcopt 0.3's own near-terrain renderer (v12 port, P2/P3): the texel lit per pixel
// in the overworld (sun or moon light with the shadow map, directional sky light by sky level, warm block light, vanilla's
// baked AO kept in the vertex colour, wet surfaces / puddles / snow, dynamic lights, glowing blocks, coloured shadows, the
// lightning's flash, height haze and fog into the sky); the Nether and the End lit by the dims module or, without it,
// vanilla's lightmapped colour; then exposure (pre-exposed radiance into the HDR world target with MCOPT_HDR, M1's tone curve
// into RGBA8 without). The translucent variant (SHADE_OWN_TRANSLUCENT) adds the water module (SHADE_WATER: waves, reflections,
// refraction, absorption, caustics, foam, falls, the surface from below), M1's water stand-in and the glossy translucents.
// Debug views (mcopt.shade.debug): 1 shadow / cascades, 2 normals, 3 lighting only, 7 water, 8 weather.
//
// Up to 1.1 this shading lived in sodium_terrain.fs.metal, inside Sodium's (PolyForm Shield) shader; only mcopt-shade's own
// lines came over, rewritten against own's vertex data. The texture sampling (soSampleNearestG, soSampleRgss) is adapted from
// mcopt's own/terrain.metal (Apache-2.0, Noah Dunnagan), with the TAA mip scale and the RGSS gate added.
//
// Built as a library of its own per variant (ShadeTerrain, ShadeMsl.ownFragmentSource): "#define MCOPT_HDR" for the HDR world
// target, the lean defines (ShadeLean: SHADE_LEAN_*), [SHADE_OWN_TRANSLUCENT,] ShadeMsl.prelude(), the weather module, [the
// water module,] then this file. mcown.m draws own_vs (own/terrain.metal, built with MCOPT_SHADE) with shade_own_fs as the
// fragment stage of solid, cutout and translucent draws, specialized with the same function constants as own's stages: the
// stage_in below names VOut's members as own_vs writes them (the colour as float4 or half4 by F_HALF, the chunk's visibility
// only outside F_LEAN), so the two link. Slots: own's game uniforms at buffers 28-30, its atlas at texture 26 / sampler 14
// and its lightmap at texture 27 / sampler 15 (mcown.m with a shade library); the shade globals where every shaded pipeline
// has them (shade_common.metal).
//
// What own's vertices carry and what was rebuilt from them (Sodium gave these directly):
//   - the face normal: from the camera-relative position's screen derivatives (shadePos), as before: exact for planar quads;
//   - block and sky light: own's light bytes (vanilla's UV2, 0-240) as shadeLight, the same scale as Sodium's;
//   - the vertex colour: biome tint x vanilla's AO (and the "up" face's shade: ShadeFaceShadeMixin flattens the rest), without
//     the lightmap (own_vs leaves it out under MCOPT_SHADE); outside the overworld without the dims module the lightmap is
//     sampled here, per pixel, from the interpolated light (Sodium's path multiplied it per vertex);
//   - the chunk's fade-in: vanilla's chunk visibility (own's chunkVisibility; 1 in F_LEAN units, which are faded in);
//   - no block id: water and glow lichen by their atlas sprites, foliage = the cutout pass and not slanted.

#include <metal_stdlib>
using namespace metal;

// own's draw-kind function constants (mcown.m ownStage sets them for both stages alike)
constant bool SO_CUTOUT [[function_constant(0)]];
constant float SO_CUTOUT_LIMIT [[function_constant(5)]];  // vanilla's ALPHA_CUTOUT: 0.5 cutout, 0.1 translucent
constant bool SO_HALF_SET [[function_constant(9)]];
constant bool SO_LEAN_SET [[function_constant(10)]];
constant bool SO_POSONLY_SET [[function_constant(14)]];
constant bool SO_HALF = is_function_constant_defined(SO_HALF_SET) && SO_HALF_SET;
constant bool SO_LEAN = is_function_constant_defined(SO_LEAN_SET) && SO_LEAN_SET;
constant bool SO_VARY = !(is_function_constant_defined(SO_POSONLY_SET) && SO_POSONLY_SET);
constant bool SO_RICH = !SO_LEAN && SO_VARY;
constant bool SO_FLOATCOLOR = !SO_HALF && SO_VARY;
constant bool SO_HALFCOLOR = SO_HALF && SO_VARY;
// the cutout pass (leaves, vines, plants): cutout at vanilla's 0.5
constant bool SO_CUTOUT_PASS = SO_CUTOUT && SO_CUTOUT_LIMIT > 0.25;
#ifdef MCOPT_GI
constant bool SO_CEQ_SET [[function_constant(28)]];
constant bool SO_CEQ = is_function_constant_defined(SO_CEQ_SET) && SO_CEQ_SET;
#else
constant bool SO_CEQ = false;
#endif
// Solid and cutout share the same vertex function for depth ties. Only the cutout fragment needs this varying.
constant bool SO_PLANT_STEP = SO_VARY && SO_CUTOUT_PASS;

#ifdef MCOPT_GI
// Four color targets only in the path-tracing capture pass. Other variants specialize to
// their original single target and don't evaluate any receiver data.
constant bool SO_GI_SET [[function_constant(42)]];
constant bool SO_GI = is_function_constant_defined(SO_GI_SET) && SO_GI_SET;
// mcopt.shade.ptgi.test.farRange: near and distant receivers meet at the near scene's face with no raster band between them
// (ptgi_far_band.metal blends their light). Only in the capture variants built while the switch is on.
constant bool SO_FAR_RANGE_SET [[function_constant(54)]];
constant bool SO_FAR_RANGE = is_function_constant_defined(SO_FAR_RANGE_SET) && SO_FAR_RANGE_SET;
struct ShadeOwnOut {
	float4 color [[color(0)]];
	half4 albedo [[color(1), function_constant(SO_GI)]];
	float rasterDepth [[color(2), function_constant(SO_GI)]];
	half4 replaced [[color(3), function_constant(SO_GI)]];
};
static inline ShadeOwnOut soColor(float4 color) {
	ShadeOwnOut out;
	out.color = color;
	out.albedo = 0;
	out.rasterDepth = 0;
	out.replaced = 0;
	return out;
}
// Only while the traced glass mirror runs (mcopt.shade.ptgi.test.reflections.glass, a preview): its trace-grid textures at
// texture(34) and texture(35) (ptgi_glass_reflections.metal has the encoding), read by stained glass (soGlassTraced).
// Without it this variant is the one above, code for code.
constant bool GLASS_REFLECT_SET [[function_constant(50)]];
constant bool glassReflectEnabled = is_function_constant_defined(GLASS_REFLECT_SET) && GLASS_REFLECT_SET;
// Only while the refraction preview traces water (mcopt.shade.ptgi.test.refraction): the still water above each column of
// the traced volume at texture(37), its world corner at buffer(25) (gi_water_columns in ptgi_refraction.metal). A receiver
// under still water takes the sun's shadow where the refracted sun puts it: the author's shadow map, read at the point
// whose straight sun ray crosses the surface where this point's refracted one does (his softness and strength kept, his
// level too; only where the shadow falls moves), and his caustics from below walk the refracted sun. Opaque layers only.
// Without it this variant is the one above, code for code.
constant bool SO_REFRACT_SUN_SET [[function_constant(70)]];
constant bool SO_REFRACT_SUN = is_function_constant_defined(SO_REFRACT_SUN_SET) && SO_REFRACT_SUN_SET;
// The depth of camera-relative p under the still water above its column (0 when it is not under still water); n moves the
// point off its face into the column it faces.
static float soUnderwater(float3 p, half3 n, texture2d<float> columns, float4 origin, constant ShadeFrame &sf) {
	float3 local = (sf.cameraBlock.xyz - origin.xyz) + sf.cameraFract.xyz + p + float3(n) * 0.01;
	int2 c = int2(floor(local.xz));
	if (any(c < 0) || any(c >= int(origin.w))) return 0.0;
	float2 column = columns.read(uint2(c)).xy;
	if (column.x < 0.0 || local.y > column.x || local.y < column.y - 0.02) return 0.0;
	return column.x - local.y;
}
// The sun's direction in still water (Snell at the author's index, as shadeWaterBelow).
static inline float3 soRefractedSun(float3 l) {
	return l.y > 0.0 && l.y < 0.9999 ? -refract(-l, float3(0.0, 1.0, 0.0), 1.0 / 1.333) : l;
}
// Only while traced light reaches translucent surfaces (mcopt.shade.ptgi.test.translucents, a preview): the light volume of
// ptgi_translucent.metal at texture(38), which replaces the sky, fill and block light of glass, ice, slime, honey and the
// water's surface (giTranslucentLight in ptgi_guides.metal). Without it this variant is the one above, code for code.
constant bool TRANSLUCENT_GI_SET [[function_constant(66)]];
constant bool translucentGiEnabled = is_function_constant_defined(TRANSLUCENT_GI_SET) && TRANSLUCENT_GI_SET;

#if defined(MCOPT_HDR) && !defined(SHADE_OWN_TRANSLUCENT)
#define SO_GI_RECEIVER
struct SoGiReceiver {
	float3 albedo;
	float3 replaced;
	float emissionRatio;
	half mirrorNormal;
	half rough; // a rough metal's perceptual roughness (mcopt.shade.ptgi.test.roughReflections), 0 for the mirror
	bool mirror;
	bool far;
};
#endif

#endif
// own/terrain.metal's VOut, the members this stage reads (names and types as own_vs writes them)
// (TAA, mcopt.shade.taa.plantMotion) a waving plant's step on the screen since last frame (NDC x, y) as the scene's alpha: 25
// levels an axis (-12..12), square-root steps up to 0.02 (about 14 px at 1440p; finer for slow ones), as an integer from 1024 to
// 1648 (exact in RGBA16F; leaves are 2 + amplitude, ground cover 1.4375); a still blade is 1336. The top code is kept below 1706 so
// that what blends over a plant later never reads as one: the block outline (0.4 + 0.6 x alpha) lands at 989 at most (with 31
// levels, codes up to 2014, fast blades under the outline still decoded to a false step), and a translucent particle pulls it down
// the same way. taa.metal taaPlantStep reads it back.
static inline float soPlantAlpha(half2 s) {
	float2 q = clamp(round(sign(float2(s)) * sqrt(min(abs(float2(s)) / 0.02, 1.0)) * 12.0), -12.0, 12.0) + 12.0;
	return 1024.0 + q.x * 25.0 + q.y;
}

struct ShadeOwnIn {
	float4 fragCoord [[position]];
	float4 vertexColor [[function_constant(SO_FLOATCOLOR)]];
	half4 vertexColorH [[function_constant(SO_HALFCOLOR)]];
	float2 texCoord0 [[function_constant(SO_VARY)]];
	float chunkVisibility [[function_constant(SO_RICH)]];
	float3 shadePos [[function_constant(SO_VARY)]];   // camera-relative world position
	half2 shadeLight [[function_constant(SO_VARY)]];  // block, sky light 0..1
	half2 plantStep [[function_constant(SO_PLANT_STEP)]];   // (TAA) a waving plant's step in NDC, or (1,0) on still ground cover
#if defined(SHADE_WATER) && !defined(SHADE_LEAN_NOFALLS)
	half3 flowNormal [[flat]]; // ownVertex: both triangles share the quad's plane
#endif
#ifdef SHADE_POM
	float4 shadeRect [[flat]] [[function_constant(SO_VARY)]]; // (POM) the quad's atlas rectangle, min xy max zw (0: unknown)
#endif
#ifdef SHADE_COLOR_LIGHT
	half4 shadeColor [[function_constant(SO_VARY)]];  // (1.2.8) the coloured block light's addition (own/terrain.metal own_vs); a: the weak share, or -1 on a coloured emitter
#endif
};

// vanilla's std140 uniform blocks as own binds them (own/terrain.metal Globals, Terrain, Fog)
struct SoGlobals {
	packed_int3 CameraBlockPos;
	float GlintAlpha;
	packed_float3 CameraOffset;
	float GameTime;
	float2 ScreenSize;
	int MenuBlurRadius;
	int UseRgss;
};
struct SoTerrain {
	float4x4 ModelViewMat;
	int2 TextureSize;
};
struct SoFog {
	packed_float4 FogColor;
	float FogEnvironmentalStart, FogEnvironmentalEnd, FogRenderDistanceStart, FogRenderDistanceEnd, FogSkyEnd, FogCloudsEnd;
};

// own's anti-aliased nearest sample (own/terrain.metal sampleNearestG): du, dv are the gradients to sample with
static float4 soSampleNearestG(texture2d<float> source, sampler s, float2 uv, float2 pixelSize, float2 du, float2 dv, float2 texelScreenSize) {
	float2 uvTexelCoords = uv / pixelSize;
	float2 texelCenter = round(uvTexelCoords) - 0.5f;
	float2 texelOffset = uvTexelCoords - texelCenter;
	texelOffset = (texelOffset - 0.5f) * pixelSize / texelScreenSize + 0.5f;
	texelOffset = clamp(texelOffset, 0.0f, 1.0f);
	return source.sample(s, (texelCenter + texelOffset) * pixelSize, gradient2d(du, dv));
}

// own's RGSS sample (own/terrain.metal sampleRGSS) with the gradients given (the TAA mip scale is in them) and the
// mcopt-shade FT2.8 gate (audit idx 82): the nearest tap only where it still counts (blend < 1), the 8 RGSS taps only where
// they do (blend > 0: none wherever a texel covers a pixel or more, most of the near view at Retina). The same image.
static float4 soSampleRgss(texture2d<float> source, sampler s, float2 uv, float2 pixelSize, float2 du, float2 dv) {
	float2 texelScreenSize = sqrt(du * du + dv * dv);
	float minPixelSize = min(pixelSize.x, pixelSize.y);
	float blend = smoothstep(minPixelSize, minPixelSize * 2.0, max(texelScreenSize.x, texelScreenSize.y));
	float4 color = float4(0.0);
	if (blend < 1.0) color = soSampleNearestG(source, s, uv, pixelSize, du, dv, texelScreenSize);
	if (blend > 0.0) {
		// (2.0.1 opt) algebraic identity: log2(sqrt(length(du)*length(dv))/minPixelSize) = 0.25*log2(dot(du,du)*dot(dv,dv)) - log2(minPixelSize)
		float mipExact = max(0.0, 0.25 * log2(max(dot(du, du), 1e-10) * max(dot(dv, dv), 1e-10)) - log2(minPixelSize));
		float mipLow = floor(mipExact);
		const float2 offsets[4] = {float2(0.125, 0.375), float2(-0.125, -0.375), float2(0.375, -0.125), float2(-0.375, 0.125)};
#ifdef SHADE_RGSS_ONE
		// (v12, ShadeMsl: on unless -Dmcopt.shade.rgssOne=false) 4 taps at the nearest whole mip instead of 8 across two: as 1.1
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

// M3.1 lean variants (ShadeLean, the defines in front): code this frame cannot use is compiled out (SHADE_LEAN_OW: overworld,
// no Nether/End paths; SHADE_LEAN_DRY: no rain, wetness or snow cover; SHADE_LEAN_NODL: no dynamic light in range;
// SHADE_LEAN_NETHER: the Nether's; SHADE_LEAN_ABOVE / _NOFALLS: the water seen from above / without moving water near).
#ifdef SHADE_LEAN_NODL
#undef SHADE_DYNLIGHT
#endif

static inline float soPbrGgx(float3 n, float3 v, float3 l, float alpha) {
	float3 h = normalize(l - v);
	float nh = saturate(dot(n, h)), nl = saturate(dot(n, l)), nv = max(dot(n, -v), 1e-3);
	float a2 = alpha * alpha;
	float dd = nh * nh * (a2 - 1.0) + 1.0;
	float D = a2 / (3.14159265 * dd * dd);
	float gv = nl * sqrt(nv * nv * (1.0 - a2) + a2), gl = nv * sqrt(nl * nl * (1.0 - a2) + a2);
	return 3.14159265 * D * (0.5 / max(gv + gl, 1e-5)) * nl;
}

// (realistic, ShadeLook.pbr2.x) The labPBR 1.3 hard-coded metals, green 230-237: iron, gold, aluminium, chrome, copper, lead,
// platinum, silver. Their refractive index n and extinction coefficient k per channel, as the labPBR Material Standard lists
// them (a public format specification; the values are published optical constants).
constant float3 SO_METAL_N[8] = {float3(2.9114, 2.9497, 2.5845), float3(0.18299, 0.42108, 1.3734), float3(1.3456, 0.96521, 0.61722),
	float3(3.1071, 3.1812, 2.3230), float3(0.27105, 0.67693, 1.3164), float3(1.9100, 1.8300, 1.4400), float3(2.3757, 2.0847, 1.8453),
	float3(0.15943, 0.14512, 0.13547)};
constant float3 SO_METAL_K[8] = {float3(3.0893, 2.9318, 2.7670), float3(3.4242, 2.3459, 1.7704), float3(7.4746, 6.3995, 5.3031),
	float3(3.3314, 3.3291, 3.1350), float3(3.6092, 2.6248, 2.2921), float3(3.5100, 3.4000, 3.1800), float3(4.2655, 3.7153, 3.1365),
	float3(3.9291, 3.1900, 2.3808)};

// The Fresnel reflectance of a conductor (n, k) seen from air at cos(theta) = c, unpolarised: the mean of the s and p
// reflectances in their usual closed form. At c = 1 it is ((n - 1)^2 + k^2) / ((n + 1)^2 + k^2); toward grazing it rises to 1
// with the metal's own hue shift (gold's edge goes paler), which Schlick on an albedo F0 can't give.
static inline float3 soConductorFresnel(float c, float3 n, float3 k) {
	float c2 = c * c;
	float3 nk2 = n * n + k * k;
	float3 nc2 = 2.0 * n * c;
	float3 rs = (nk2 - nc2 + c2) / (nk2 + nc2 + c2);
	float3 rp = (nk2 * c2 - nc2 + 1.0) / (nk2 * c2 + nc2 + 1.0);
	return saturate(0.5 * (rs + rp));
}

// labPBR 1.3's specular blue channel, both parts linear: 0-64 porosity (0..1), 65-255 subsurface scattering (0..1). Returns
// (porosity, sss). Exceptions to the standard, for what packs actually ship: blue 0 counts as "not given" (fully porous: the
// darkening as without a pack), because many packs leave it at 0 on every block (Optimum Realism R4.2: sand, stone and
// snow are all 0); the metals (green >= 230) count as impermeable whatever the blue; a scattering material counts as fully
// porous. A sprite without a specular map reads 64 (ShadePbr.empty): fully porous, no scattering.
static inline float2 soPorositySss(float b, float g) {
	float v = b * 255.0;
	if (g * 255.0 > 229.5) return float2(0.0, v < 64.5 ? 0.0 : saturate((v - 65.0) / 190.0));
	return v < 0.5 ? float2(1.0, 0.0) : v < 64.5 ? float2(saturate(v / 64.0), 0.0) : float2(1.0, saturate((v - 65.0) / 190.0));
}

// (realistic, ShadeLook.pbr2.z) Subsurface scattering of the sun or moon on a labPBR material (snow, wax, quartz, skin...): light
// that entered the lit side diffuses under the surface and leaves past the terminator, so the shading wraps further round
// with a deeper, more saturated colour. This is what shadeLit2's plain N.L leaves out: the wrapped term less N.L. Leaves and
// plants keep shadeLit2's own foliage terms.
static inline float3 soPbrSss(half3 albedo, half3 n, half sky, half shadow, float sss, constant ShadeFrame &f) {
	float nl = dot(float3(n), f.lightDirWorld.xyz);
	float w = 0.6 * min(sss, 1.5);
	float wrap = saturate((nl + w) / (1.0 + w)) - saturate(nl);
	if (wrap <= 0.0) return float3(0.0);
	float gate = f.flags.z != 0 ? smoothstep(0.3, 0.8, float(sky)) : pow(float(sky), 4.0);
	float3 a = float3(albedo);
	float3 tint = a * sqrt(saturate(a / max(dot(a, float3(0.2126, 0.7152, 0.0722)), 0.02)));
	return f.sunColor.xyz * tint * (wrap * float(shadow) * gate);
}


#if defined(MCOPT_HDR) && !defined(SHADE_OWN_TRANSLUCENT)
#define SO_GEM_LIFT 12.0 // stops of light the luckiest grain gains with the sparkle sensitivity at 100 %
// luck: 0..1, fixed for a grain. It is the grain's share of the sparkle sensitivity (soOreEffects).
static float soGemPulse(float2 grainCoord, float grainFootprint, float3 p, float3 n,
	constant ShadeFrame &sf, float phaseOffset, thread float &luck) {
	uint2 grain = uint2(grainCoord);
	// Stagger the pulses using a stable per-grain offset.
	int3 blockPos = int3(sf.cameraBlock.xyz) + int3(floor(p + sf.cameraFract.xyz - n * 0.01));
	uint hash = uint(blockPos.x) * 73856093u ^ uint(blockPos.y) * 19349663u ^ uint(blockPos.z) * 83492791u
		^ (grain.x + 16u * grain.y) * 2654435761u;
	hash ^= hash >> 16u;
	hash *= 2246822519u;
	hash ^= hash >> 13u;
	if ((hash & 3u) != 0u) return 0.0;
	float grainPhase = float((hash >> 8u) & 255u) / 256.0;
	float viewOffset = dot(normalize(-p + n * 1e-4), float3(0.71, 0.19, 0.52)) * 1.25;
	float phase = abs(fract(grainPhase + phaseOffset + viewOffset) - 0.5);
	float pulse = 1.0 - smoothstep(0.025, 0.14, phase);
	if (pulse <= 0.0) return 0.0;
	luck = float((hash >> 16u) & 255u) * (1.0 / 255.0);
	// Three edge planes form an equilateral facet. The grain hash chooses a fixed quarter turn.
	float2 facet = fract(grainCoord) - 0.5;
	facet = (hash & 4u) != 0u ? facet.yx : facet;
	facet.x = (hash & 8u) != 0u ? -facet.x : facet.x;
	float edge = max(-facet.x, 0.5 * facet.x + 0.8660254 * abs(facet.y));
	float spot = 1.0 - smoothstep(0.13, 0.19, edge);
	return pulse * mix(spot, 1.0, smoothstep(0.24, 0.75, grainFootprint));
}

// Inlined on purpose: as a noinline call, entering and leaving it cost an ore pixel more than everything it does, and the
// terrain fragment was slower with both ore effects off as well (docs/dev/SPARKLES.md).
// Returns the sparkle, the vein glow and the lift of the light a sparkling facet returns (1 with the sensitivity at 0).
static inline __attribute__((always_inline)) float3 soOreEffects(float2 atlasPixel, uint2 cell, uint cellSize, uint4 entry,
	float2 du, float2 dv, float2 atlasSize, float3 p, float distanceSq, bool lit, float3 n,
	constant ShadeFrame &sf, constant ShadeLook &sl, texture2d<float> masks) {
	float footprint = max(length(du * atlasSize), length(dv * atlasSize));
	if (footprint >= 16.0) return float3(0.0, 0.0, 1.0);

	float2 maskPixel = atlasPixel - float2(cell * cellSize) + float2(entry.yz);
	float2 origin = float2(0.0, float(uint(atlasSize.y) / cellSize + (entry.x - 1u) * 16u));
	float2 maskTexel = clamp(maskPixel, 0.5, float(entry.w) - 0.5);
	float2 maskSize = float2(masks.get_width(), masks.get_height());
	constexpr sampler maskSampler(filter::linear, address::clamp_to_edge);
	float2 mg = masks.sample(maskSampler, (origin + maskTexel) / maskSize, level(0.0)).rg;

	float sparkle = 0.0, lift = 1.0;
	if (sl.gradeOutInv[0].w > 0.0 && lit && mg.r >= 0.12) {
		float range = sl.gradeOutInv[2].w;
		float rangeSq = range * range;
		if (distanceSq < rangeSq) {
			float grainScale = 16.0 / float(entry.w);
			float grainFootprint = footprint * grainScale;
			float footprintFade = 1.0 - smoothstep(0.8, 2.0, grainFootprint);
			if (footprintFade > 0.0) {
				float luck = 0.0;
				float pulse = soGemPulse(maskPixel * grainScale, grainFootprint, p, n, sf, sl.gradeInInv[0].w, luck);
				if (pulse > 0.0) {
					// The bilinear tap above only says that a gem is near: it carries a gem texel's weight half a texel
					// into the rock beside it, half a grain with 16x textures, and the rock's own grains showed slivers of
					// their facets. The weight is read as the block's texture is (soSampleNearestG's rule): the nearest
					// texel, its edge one screen pixel wide, and the bilinear tap again once a texel is under a pixel.
					float2 at = maskTexel - 0.5;
					float2 lower = floor(at);
					float2 texelsPerPixel = clamp(sqrt(du * du + dv * dv) * atlasSize, 1e-4, 1.0);
					float2 across = saturate((at - lower - 0.5) / texelsPerPixel + 0.5);
					float gem = masks.sample(maskSampler, (origin + lower + 0.5 + across) / maskSize, level(0.0)).r;
					float weight = gem * sl.gradeOutInv[0].w * footprintFade * (1.0 - smoothstep(0.5 * rangeSq, rangeSq, distanceSq));
					sparkle = 3.0 * pulse * weight;
					// (sensitivity) A facet that faces a light squarely returns it from far away, most need it close:
					// each grain lifts its light by up to SO_GEM_LIFT stops, its luck's share of them.
					lift = exp2(SO_GEM_LIFT * sl.gradeInInv[1].w * luck);
				}
			}
		}
	}

	float oreGlow = 0.0;
	if (sl.gradeOutInv[1].w > 0.0 && mg.g > 0.02) {
		float glowFade = (1.0 - smoothstep(6.0, 15.0, footprint)) * (1.0 - smoothstep(48.0 * 48.0, 64.0 * 64.0, distanceSq));
		oreGlow = mg.g * sl.gradeOutInv[1].w * glowFade;
	}
	return float3(sparkle, oreGlow, lift);
}
#endif

// (1.2.9, issue #68) What the translucent stage draws for glass, ice, slime, honey (and M1's water stand-in): not inlined in the
// translucent stage with the water module (SO_OTHER_ATTR), so its code doesn't weigh on every water pixel (priced 0.6-0.9 ms over the
// sea on an M4, notes/2026-11-23); the opaque stages keep it inline, as before. dims / netherLit as the caller found them.
#if defined(SHADE_OWN_TRANSLUCENT) && defined(SHADE_WATER) && (defined(SHADE_WP_COLD) || defined(SHADE_OWN_COLD_OTHER))
#define SO_OTHER_ATTR __attribute__((noinline))
#else
#define SO_OTHER_ATTR __attribute__((always_inline))
#endif
#ifdef SHADE_SHADOW_PIXEL
#define SO_SHADOW_POS shadowPos
#else
#define SO_SHADOW_POS p
#endif
static SO_OTHER_ATTR float3 shadeOwnOther(thread float &alpha, bool water, float3 p, half3 n, half3 materialN, float4 materialS, float materialAo, bool pbr,
	float4 texel, half3 albedo, half3 tint, float3 oreFx, half skyLight, half blockLight, half shadow SHADE_PIXEL_PARAM, bool thin, bool foliage, bool dimsIn, bool netherLitIn,
	float3 dpx, float3 dpy, float2 uv, int debug, float ex, float2 fragXY, half4 shadeColor, texture2d<float> atlas, sampler atlasSampler,
	constant ShadeFrame &sf, constant ShadeLook &sl, constant ShadeGpu &sg, texture2d<half> skyLut, sampler skyLutSmplr
#ifdef SHADE_DYNLIGHT
	, constant ShadeDynLights &dl, texture3d<half> dlIrr, texture3d<half> dlDir
#endif
#ifdef MCOPT_HDR
	, constant ShadeResources &sr
#endif
#if defined(SHADE_UW_CAUSTICS) && !defined(SHADE_OWN_TRANSLUCENT)
	, constant ShadeWaterHead &wph
#endif
#ifdef SHADE_WATER
	, texture2d<half> sceneCopy, depth2d<float> depthCopy, constant ShadeWaterParams &wp, texture2d<float> waterCoarse
#endif
#ifdef SO_GI_RECEIVER
	, thread SoGiReceiver *gi
#endif
#if defined(MCOPT_GI) && defined(SHADE_OWN_TRANSLUCENT)
	, float4 traced // the light volume's light here per unit albedo, and how much of it replaces the raster's (translucentGiEnabled)
#endif
	) {
#ifdef SHADE_LEAN_OW
	const bool dims = false, netherLit = false;
#elif defined(SHADE_LEAN_NETHER)
	const bool dims = dimsIn, netherLit = true;
#else
	bool dims = dimsIn, netherLit = netherLitIn;
#endif
	float3 radiance = 0.0;
	if (water) {
#ifdef SHADE_OWN_TRANSLUCENT
		half weak = shadeCaveWeakBlend(skyLight, shadeColor.a, sl);
		float3 lit = shadeLit2(half3(1.0h), n, skyLight, blockLight, shadow, false, false, sf, sl, 1.0, float3(0.0), weak);
#ifdef SHADE_COLOR_LIGHT
		float3 colored = sf.ambientBlock.xyz * float3(shadeColor.rgb);
		if (weak > 0.0h) colored *= float(1.0h - weak);
		lit = max(lit + colored, 0.0); // a tint never takes away more than the light there is
#endif
#ifdef SHADE_DYNLIGHT
		lit += sf.ambientBlock.xyz * shadeDynamicLightsVol(dl, dlIrr, dlDir, p, float3(n), false, blockLight);
#endif
		float4 w = shadeWater(lit, tint, shadeLumaH(half3(texel.rgb)), alpha, p, skyLight, shadow, skyLut, skyLutSmplr, sf);
		radiance = w.rgb;
		alpha = w.a;
#endif
	} else {
#if defined(SHADE_WEATHER) && !defined(SHADE_LEAN_DRY)
		// M3 weather (weather_surface.metal): rain-soaked, darker albedo, puddles on open top faces, snow cover
#ifdef MCOPT_HDR
		ShadeWet wet = shadeWetSurface(p, n, skyLight, thin, foliage, max(length(dpx), length(dpy)), sf, sl, sr.weatherNoise, sl.ssr.z > 0.5, shadeWxVegHue(albedo));
#else
		ShadeWet wet = shadeWetSurface(p, n, skyLight, thin, foliage, max(length(dpx), length(dpy)), sf, sl, skyLut, false, shadeWxVegHue(albedo));
#endif
#ifdef SHADE_WET_ALL
		// M3.3 wet ground: the film gathers in the texture's darker texels (a height proxy: the texel against its sprite's mean,
		// the atlas' coarsest mip; far away the texture's own mip evens it out) instead of lying on the block like varnish
		if (wet.film > 0.0h && wet.omega > 0.05h && sl.waterAbs.z > 0.0)
			wet.tex = shadeWetTexHeight(half3(texel.rgb), half3(atlas.sample(atlasSampler, uv, level(4.0)).rgb), sl);
#endif
#ifdef SHADE_SNOW_GRAIN
		// (2026-10-11) the snow cover keeps a trace of the block's texture (the texel against its sprite's mean): snow lying on
		// the block instead of a flat white sheet
		if (wet.snow > 0.0h)
			wet.grain = half(clamp(float(shadeLumaH(half3(texel.rgb))) / max(float(shadeLumaH(half3(atlas.sample(atlasSampler, uv, level(4.0)).rgb))), 0.02) - 1.0, -0.5, 0.5));
#endif
#if defined(MCOPT_HDR) && defined(SHADE_PBR)
		// (realistic) labPBR porosity: impermeable materials (metal, polished stone) don't soak up the rain and darken
		if (pbr && sl.pbr2.y > 0.0 && wet.omega > 0.0h) wet.por = half(mix(1.0, soPorositySss(materialS.b, materialS.g).x, min(sl.pbr2.y, 1.0)));
#endif
		half3 wetAlbedo = debug == 3 ? albedo : shadeWetAlbedo(albedo, wet);
#else
		half3 wetAlbedo = albedo;
#endif
#ifdef SHADE_DH_DIAG
		// Return the lighting input in the same slot as radiance, before lighting can change it.
		if (shadeDh(sl, SHADE_DH_ALBEDO)) return float3(wetAlbedo);
#endif
		// Nether/End (dims module): shadeLit2 without sky light and sun, plus the dimension's own light (shadeLitDimsExtra)
		bool lichen = SO_CUTOUT_PASS && shadeCaveLichen(uv, sl) && shadeCaveSurface(skyLight, sl) > 0.0h;
		half weak = lichen ? 0.0h : saturate(shadeCaveWeakBlend(skyLight, shadeColor.a, sl)); // (a is -1 on a coloured emitter: 0)
		// (mcopt.shade.light.ember) a plant's albedo under flame light outdoors (shade_m2.metal shadeEmberWeight), gated on
		// blockLight > 0 so sunlit daylight grass/leaves pay zero cost (held flame light evaluates its own ember below only when active).
		half ember = 0.0h;
		half3 emberAlbedo = wetAlbedo;
		if (!dims && blockLight > 0.0h) {
			ember = shadeEmberWeight(wetAlbedo, tint, skyLight, sf, sl);
#ifdef SHADE_COLOR_LIGHT
			// a light of a colour of its own (red taken away: soul, cyan, by its share of the white term, the same curve) keeps the plant's
			if (ember > 0.0h)
				ember *= 1.0h - smoothstep(0.08h, 0.3h, -shadeColor.r / max(shadeBlockCurve(blockLight, shadeIndoor(skyLight, sf), sl), 1e-3h));
#endif
			if (ember > 0.0h) emberAlbedo = shadeEmberAlbedo(wetAlbedo, ember);
		}
#ifdef MCOPT_GI
#ifdef SHADE_OWN_TRANSLUCENT
		// What the light volume replaces, as composition replaces it for an opaque receiver: sky, fill and (when placed light
		// is traced) block light, coloured light included. The sun, the cave floor and moving lights stay the raster's.
		float3 translucentReplaced = 0;
		bool translucentTraced = translucentGiEnabled && traced.w > 0.0;
		// (glass: traced.w carries 2 above its weight, and only the raster's block light share is replaced, giGlassLight)
		bool translucentGlass = traced.w > 1.5;
		float translucentWeight = translucentGlass ? traced.w - 2.0 : traced.w;
		float3 translucentSky = 0;
#endif
#ifdef SO_GI_RECEIVER
		half giCaveFace = 1.0h; // shadeLit2's darkening of cave and overhang faces, which the traced light takes too
		half3 giAlbedo = wetAlbedo; // the albedo the traced light sees (shadeLit2: the ember share under traced block light)
#endif
		radiance = shadeLit2(wetAlbedo, materialN, dims ? half(0.0) : skyLight, blockLight, dims ? half(0.0) : shadow, thin, foliage, sf, sl,
			shadeLook2Near(p, sl), p, weak, lichen, ember
#ifdef SO_GI_RECEIVER
			, gi != nullptr ? &gi->replaced : nullptr, gi != nullptr && !gi->far && sl.giControl.w > 0.5, &giCaveFace, &giAlbedo
#endif
#ifdef SHADE_OWN_TRANSLUCENT
			, translucentTraced ? &translucentReplaced : nullptr, sl.giControl.w > 0.5
#endif
			);
#ifdef SHADE_OWN_TRANSLUCENT
		if (translucentTraced && translucentGlass)
			shadeLit2(wetAlbedo, materialN, dims ? half(0.0) : skyLight, blockLight, dims ? half(0.0) : shadow, thin, foliage, sf, sl,
				shadeLook2Near(p, sl), p, weak, lichen, ember, &translucentSky, false);
#endif
#ifdef SO_GI_RECEIVER
		if (gi != nullptr) {
			gi->albedo = float3(giAlbedo) * float(giCaveFace);
			// Undo baked face shading for the source block's own glow. Transmission is applied below.
			gi->emissionRatio = float(shadeLumaH(shadeToLinear(half3(texel.rgb))))
				/ max(float(shadeLumaH(wetAlbedo)) * float(giCaveFace), 1e-4) * sl.user0.w;
		}
#endif
		if (dims) radiance += shadeLitDimsExtra(wetAlbedo, materialN, shadow, thin, foliage, p, sf, sl
#ifdef SO_GI_RECEIVER
			, gi != nullptr && !gi->far && (sf.flags.x == SHADE_DIM_END || sl.giControl.w > 0.5) ? &gi->replaced : nullptr
#endif
			);
#if defined(MCOPT_HDR) && defined(SHADE_PBR)
		if (pbr && sl.pbr2.z > 0.0 && !dims && !thin && !foliage && shadow > 0.0h) {
			float sss = soPorositySss(materialS.b, materialS.g).y * sl.pbr2.z;
			if (sss > 0.0) radiance += soPbrSss(wetAlbedo, materialN, skyLight, shadow, sss, sf);
		}
#endif
#else
#ifdef SHADE_AO
		ShadeAoLight aoLight = shadeAoLight(p, sf, sl, sr);
		shadow *= aoLight.contact;
#endif
		radiance = shadeLit2(wetAlbedo, materialN, dims ? half(0.0) : skyLight, blockLight, dims ? half(0.0) : shadow, thin, foliage, sf, sl,
			shadeLook2Near(p, sl), p, weak, lichen
#ifdef SHADE_AO
			, aoLight.visibility, aoLight.blockVisibility
#ifdef SHADE_SSGI
			, aoLight.bounceLight
#endif
#endif
			, ember);
		if (dims) radiance += shadeLitDimsExtra(wetAlbedo, materialN, shadow, thin, foliage, p, sf, sl);
#if defined(MCOPT_HDR) && defined(SHADE_PBR)
		if (pbr && sl.pbr2.z > 0.0 && !dims && !thin && !foliage && shadow > 0.0h) {
			float sss = soPorositySss(materialS.b, materialS.g).y * sl.pbr2.z;
			if (sss > 0.0) radiance += soPbrSss(wetAlbedo, materialN, skyLight, shadow, sss, sf);
		}
#endif
#endif
#if defined(SHADE_WEATHER) && !defined(SHADE_LEAN_DRY)
		if (sl.surfaceFx.y > 0.0 && wet.snow > 0.0h && !dims)
			radiance += shadeSnowGlow(wetAlbedo, materialN, wet.snow, shadow, skyLight, sf, sl.surfaceFx.y);
#endif
#ifdef SHADE_COLOR_LIGHT
		// (1.2.8) placed lights of a colour of their own light in it (colorlight.metal, per vertex)
		float3 colored = float3(blockLight > 0.0h ? emberAlbedo : wetAlbedo) * sf.ambientBlock.xyz * float3(shadeColor.rgb);
#ifdef SHADE_AO
		colored *= float(aoLight.blockVisibility);
#endif
		if (lichen) colored *= float(shadeCaveLichenOrdinary(blockLight));
		else if (weak > 0.0h) colored *= float(1.0h - weak);
		radiance = max(radiance + colored, 0.0);
#ifdef MCOPT_GI
#ifdef SO_GI_RECEIVER
		if (gi != nullptr && !gi->far && sl.giControl.w > 0.5) gi->replaced += colored;
#endif
#ifdef SHADE_OWN_TRANSLUCENT
		if (translucentTraced && sl.giControl.w > 0.5) translucentReplaced += colored;
#endif
#endif
#endif
#if defined(SHADE_UW_CAUSTICS) && !defined(SHADE_OWN_TRANSLUCENT) && !defined(SHADE_LEAN_ABOVE)
		// (1.2.8, issue #61; 2.0.1, issue #68) underwater caustics belong on solid floors/walls (!thin), not stacked double-sided kelp/seagrass fronds
		if (!thin && SHADE_CAMERA_UNDERWATER(sf) && !dims && wph.tune.w > 0.0) {
			float dy = wph.state.y - p.y; // depth under the surface above the eye
			if (dy > 0.05 && dy < 18.0) {
				float2 lod = shadeCausticLod(max(length(dpx), length(dpy))); // fine lines alias far away: softened, then faded
				float fade = exp(-dy * 0.2) * saturate(dy * 3.0) * lod.y;
				half3 direct = shadeLit2Direct(materialN, skyLight, shadow, thin, foliage, sf, sl);
				if (fade > 0.02 && max3(direct.r, direct.g, direct.b) > 1e-4h) {
#ifdef MCOPT_GI
					float3 l = SO_REFRACT_SUN ? soRefractedSun(sf.lightDirWorld.xyz) : sf.lightDirWorld.xyz; // (the refraction preview)
#else
					float3 l = sf.lightDirWorld.xyz;
#endif
					float2 x = p.xz + l.xz / max(l.y, 0.25) * dy + sf.cameraFract.xz + fmod(sf.cameraBlock.xz, 2048.0);
					float kk = min(dy, 5.0) * 0.25 * 3.2 * wph.tune.x * (1.0 + 0.8 * wph.state.z) * lod.x;
					float c = shadeCausticFocus(x, sf.sunPath.w, kk);
					radiance += float3(wetAlbedo) * float3(direct) * ((c * 0.8 - 1.0) * min(0.75 * fade * wph.tune.w, 1.0));
				}
			}
		}
#endif
#ifdef SHADE_DYNLIGHT
		float3 dynamicLight = shadeCaveDynamicColor(skyLight, sf, sl)
			* shadeDynamicLightsVol(dl, dlIrr, dlDir, p, float3(materialN), thin, blockLight);
		if (any(dynamicLight > 0.0)) {
			// a held flame on a plant as a placed one (ember); a held light of its own colour (soul torch: little red over blue) keeps the plant's
			half3 heldAlbedo = wetAlbedo;
			if (!dims) {
				half heldWarm = smoothstep(0.3h, 0.6h, half((dynamicLight.r - dynamicLight.b) / max(dynamicLight.r, 1e-4)));
				if (heldWarm > 0.0h) {
					half3 heldEmberAlbedo = blockLight > 0.0h ? emberAlbedo : shadeEmberAlbedo(wetAlbedo, shadeEmberWeight(wetAlbedo, tint, skyLight, sf, sl));
					heldAlbedo = mix(wetAlbedo, heldEmberAlbedo, heldWarm);
				}
			}
			float3 moving = float3(heldAlbedo) * dynamicLight;
			radiance += moving;
#if defined(MCOPT_GI) && defined(SO_GI_RECEIVER)
			// (not on an untraced plant: its held light stays the raster's)
			if (gi != nullptr && !gi->far && (uint(sl.giControl.y) & 4u) != 0 && (!thin || (uint(sl.giControl.y) & 8u) != 0)) gi->replaced += moving;
#endif
		}
#endif
#if defined(MCOPT_GI) && defined(SHADE_OWN_TRANSLUCENT)
		if (translucentTraced) {
			// (test aid, mcopt.shade.ptgi.test.translucents.particleDebug, a quarter or three quarters above giControl.y's bits:
			// the light coordinates, block red and sky green, or the raster's light per unit albedo, in place of the glass)
			float translucentMark = fract(sl.giControl.y);
			if (translucentMark > .2 && translucentMark < .3) return float3(float(blockLight), float(skyLight), 0.0) / max(ex, 1e-6);
			if (translucentMark > .7) return radiance / max(float3(wetAlbedo), 0.02);
			float3 tracedLit = float3(wetAlbedo) * traced.rgb;
			if (translucentGlass) tracedLit = giGlassLight(tracedLit, translucentSky, translucentReplaced - translucentSky);
			radiance = max(radiance + translucentWeight * (tracedLit - translucentReplaced), 0.0);
		}
#endif
		// On neutral opaque vertices the baked RGB darkening is the AO signal. Strengthen it
		// in caves and at night (plus extra under Cave look) before specular and emission,
		// leaving colored biome tints and translucent alpha alone.
		if (!SO_CUTOUT && !thin && (skyLight < 0.55h || (!dims && sf.sunDirWorld.y < -0.03))
			&& tint.r < 0.995h && abs(tint.r - tint.g) < 0.01h && abs(tint.g - tint.b) < 0.01h) {
			half ao = tint.r;
			half nightF = dims ? 0.0h : half(1.0 - smoothstep(-0.17, -0.03, sf.sunDirWorld.y));
			half baseAoW = max(1.0h - smoothstep(0.10h, 0.55h, skyLight), nightF * 0.65h) * 0.70h;
			half caveAoW = shadeCaveSurface(skyLight, sl);
			half aoW = max(baseAoW, caveAoW);
			if (aoW > 0.001h) {
				half extraAo = mix(ao * (0.5h + 0.5h * ao), ao, smoothstep(0.80h, 1.0h, blockLight) * 0.45h * (1.0h - caveAoW));
				float aoScale = float(mix(1.0h, extraAo, aoW));
				radiance *= aoScale;
#ifdef SO_GI_RECEIVER
				if (gi != nullptr) {
					gi->albedo *= aoScale;
					gi->replaced *= aoScale;
				}
#endif
			}
		}
#if defined(MCOPT_HDR) && defined(SHADE_PBR)
		if (pbr) {
			float3 materialLit = radiance;
			radiance *= materialAo;
#ifdef SO_GI_RECEIVER
			if (gi != nullptr) {
				gi->albedo *= materialAo;
				gi->replaced *= materialAo;
			}
#endif
			// G is linear F0 below 230, otherwise an albedo-coloured conductor.
			// (realistic, pbr2.x) 230-237 are labPBR's hard-coded metals: their own n, k, with the texture's detail only.
			uint gid = uint(materialS.g * 255.0 + 0.5);
			bool metal = gid >= 230u;
			float hard = metal && gid <= 237u ? saturate(sl.pbr2.x) : 0.0;
			float3 F0 = metal ? float3(albedo) : float3(materialS.g);
			if (sl.user3.z > 0.0 && max3(F0.r,F0.g,F0.b) > 0.0) {
				// (issue #102) labPBR 1.3: perceptual roughness = 1 - smoothness, GGX alpha = perRough^2 (no double-squaring).
				float perRough = clamp(1.0 - materialS.r, 0.045, 1.0);
				float rough = max(perRough * perRough, 0.0025);
				float3 N = float3(materialN), V = normalize(p - shadeEye(sf.invViewProj));
				float3 gN = float3(n);
				if ((thin || foliage) && dot(N, -V) < 0.0) N = -N; // double-sided foliage / thin quads only
				else if (dot(N, -V) < 0.05) N = normalize(mix(N, gN, saturate((0.05 - dot(N, -V)) * 4.0)));
				float nv = max(dot(N, -V), 0.05);
				// Roughness-aware Fresnel for IBL (Lagarde 2011) prevents chrome edges on matte wood/stone/foliage.
				float3 F_env = F0 + (max(float3(1.0 - perRough), F0) - F0) * pow(1.0 - nv, 5.0);
				if (hard > 0.0) {
					// The metal's colour comes from its n, k; the texture gives only its detail (scratches, seams, wear): the
					// texel's luminance against its sprite's mean (the atlas' coarsest mip, as the wet film's height proxy).
					// Packs paint the metal's own colour into the albedo (Optimum Realism: gold 231,162,0), so a full multiply
					// coloured gold twice (orange) and darkened iron to a third (2026-12-07, in-game A/B): off by default.
					float lm = dot(float3(shadeToLinear(half3(atlas.sample(atlasSampler, uv, level(4.0)).rgb))), float3(0.2126, 0.7152, 0.0722));
					float detail = clamp(dot(float3(albedo), float3(0.2126, 0.7152, 0.0722)) / max(lm, 0.02), 0.0, 2.0);
					F_env = mix(F_env, soConductorFresnel(nv, SO_METAL_N[gid - 230u], SO_METAL_K[gid - 230u]) * detail, hard);
				}
				float envRoughVis = metal ? 1.0 : (1.0 - smoothstep(0.25, 0.72, perRough));
				float3 R = reflect(V, N);
				float rn = dot(R, gN);
				if (rn < 0.02) R = normalize(R + gN * (0.02 - rn));
				// (realistic, 2026-12-07 opt) the sky LUT is read only where it counts: past perceptual roughness 1/1.4 the
				// ambient colour replaces it entirely (exactly the same result; most of a pack's blocks are that rough)
				float skyMix = saturate(perRough * 1.4);
				float3 env = skyMix < 1.0 ? mix(shadeSkyLookup(float3(R.x, max(R.y, 0.0), R.z), skyLut, skyLutSmplr, sf),
				    sf.ambientSky.rgb * sl.ambientArt.rgb, skyMix) : sf.ambientSky.rgb * sl.ambientArt.rgb;
				float open = float(shadeSkyCurve(skyLight));
				// Off-screen cloud reflections on glossy PBR surfaces (roughness-attenuated, cave-safe via open).
				float cloudW = (1.0 - smoothstep(0.12, 0.55, perRough)) * saturate(open);
				if (!dims && R.y > 0.005 && open > 0.001 && cloudW > 0.0) {
					float4 dc = shadeCloudsDome(R, sl, sr.cloudDome);
					env = mix(env, env * dc.a + dc.rgb, cloudW);
				}
				// Nether/End have their own ambient environment, even with zero vanilla skylight.
				if (dims) env = mix(sf.ambientGround.rgb, sf.ambientSky.rgb, saturate(R.y * 0.5 + 0.5));
				else env = mix(sf.ambientGround.rgb * sl.ambientArt.rgb, env, smoothstep(-0.15, 0.15, R.y)) * open;
				// Approximate the local reflected fill from the lighting already evaluated above (torches, held lights,
				// cave minimum). A conductor in a lit cave must not become black just because it sees no sky.
				env += materialLit / max(float3(wetAlbedo), 0.02) * ((1.0 - open) * 0.5);
#ifdef SHADE_AO
				// Occlude only the environment. Screen hits replace it below and direct highlights keep their own shadows.
				if (sl.surfaceFx.x > 0.0 && aoLight.visibility < 1.0h)
					env *= shadeSpecularVisibility(nv, rough, float(aoLight.visibility));
#endif
#ifdef SHADE_PBR_SSR
				// Use the same reflection ray, Fresnel and matte suppression as the environment (#102).
				if (sl.pbrSsr.x > 0.0 && sl.ssr.x > 0.5 && sl.ssr.y > 0.5 && sg.exposure.z > 0.0 && envRoughVis > 0.0 && !thin && !foliage) {
					float gloss = 1.0 - smoothstep(sl.pbrSsr.z * 0.6, sl.pbrSsr.z, rough);
					// (realistic gate, 2026-12-07) not on plants and leaves: crossed blades show no mirror image, and packs make
					// them glossy (Optimum Realism: short grass smoothness 0.49): 4.8 ms at native on an M4 Pro before the gate;
					// and what the material's own AO hides needs no march
					float visibility = max3(F_env.r, F_env.g, F_env.b) * envRoughVis * min(sl.user3.z, 1.0) * materialAo;
					float gate = gloss * smoothstep(sl.pbrSsr.y, sl.pbrSsr.y * 1.8, visibility);
					if (gate > 0.0) {
						ShadePbrSsrIn si = {p, R, gN, fragXY, rough, gate};
						float4 hit = shadePbrSsr(si, sg.exposure.z, sf, sl, sr.prevScene, sr.prevDepth);
						env = mix(env, hit.rgb, saturate(hit.w * sl.pbrSsr.x));
					}
				}
#endif
				float3 Ldir = sf.lightDirWorld.xyz;
				float3 H = normalize(Ldir - V);
				float lh = saturate(dot(Ldir, H));
				float3 F_dir = F0 + (1.0 - F0) * pow(1.0 - lh, 5.0);
				float3 direct = dims ? float3(0.0) : sf.sunColor.rgb * min(soPbrGgx(N, V, Ldir, rough), 60.0)
				    * float(shadow) * float(smoothstep(0.3h, 0.8h, skyLight)) * (1.0 - sl.wet.w);
				float pbrK = min(sl.user3.z, 1.0);
				float3 diffuseShare = metal ? float3(1.0 - pbrK) : (1.0 - pbrK * F_env * envRoughVis);
				radiance = radiance * diffuseShare + (env * F_env * envRoughVis * materialAo + direct * F_dir) * sl.user3.z;
#if defined(MCOPT_GI) && defined(SO_GI_RECEIVER)
				if (gi != nullptr) {
					if (!thin && !gi->far && (uint(sl.giControl.y) & 1u) != 0 && metal && rough <= .075 &&
						sl.user3.z >= 1.0) {
						// Replace only the environment term. The direct sun highlight, weather, and
						// the pack's own emissive texels stay in the upstream scene colour.
						gi->mirror = true;
						gi->mirrorNormal = dot(float3(n), N) > .99999 ? half(0) : giPackEntityNormal(N);
						gi->albedo = F_env * (materialAo * sl.user3.z);
						gi->replaced = env * gi->albedo;
					} else if (!thin && !gi->far && (uint(sl.giControl.y) & 16u) != 0 && metal && sl.user3.z >= 1.0) {
						// mcopt.shade.ptgi.test.roughReflections: the same replacement for a rough metal, whose
						// guide also carries the roughness (ptgi_rough_reflections.metal): the perceptual one, which the
						// guide quantises evenly and the pass squares back into the highlight's alpha (rough here).
						gi->mirror = true;
						gi->rough = half(perRough);
						gi->mirrorNormal = dot(float3(n), N) > .99999 ? half(0) : giPackEntityNormal(N);
						gi->albedo = F_env * (materialAo * sl.user3.z);
						gi->replaced = env * gi->albedo;
					} else {
						gi->albedo *= diffuseShare;
						gi->replaced *= diffuseShare;
					}
				}
#endif
			}
			float emission = materialS.a; // CPU decoded labPBR A=255 to zero before filtering
			radiance += float3(albedo)*sf.ambientBlock.xyz*(emission*4.0*sl.user3.w);
#ifdef SO_GI_RECEIVER
			// An authored labPBR emission map already supplies this texel's visible glow.
			if (gi != nullptr && emission * sl.user3.w > 0.0) gi->emissionRatio = 0.0;
#endif
		}
#endif
#if defined(MCOPT_HDR) && !defined(SHADE_OWN_TRANSLUCENT)
		if (oreFx.x > 0.0) {
			float3 incident = float3(0.0);
			if (blockLight > 0.0h)
				incident += sf.ambientBlock.xyz * float(shadeBlockCurve(blockLight, shadeIndoor(skyLight, sf), sl));
			if (!dims && skyLight > 0.0h && shadow > 0.0h)
				incident += 0.35 * float3(shadeLit2Direct(n, skyLight, shadow, false, false, sf, sl));
#ifdef SHADE_DYNLIGHT
			float3 carried = dynamicLight;
			if (sl.gradeInInv[1].w > 0.0 && dl.info.x > 0u && dl.lights[0].shape.y > 0.5) {
				// (sensitivity) The light in the player's hand, as a facet returns it. Its diffuse light follows the game's
				// light levels and is gone 12 blocks out. A glint is the flame's own image: it thins out with the square of
				// the distance, from what the light gives at its core, and the sparkle range is what ends it.
				constant ShadeDynLight &hand = dl.lights[0];
				float3 toHand = hand.pos.xyz - p;
				float core = hand.shape.x;
				float glint = shadeDlCurve(saturate((hand.pos.w - core) * (1.0 / 15.0))) * core * core / max(dot(toHand, toHand), core * core);
				carried = max(carried, shadeCaveDynamicColor(skyLight, sf, sl) * hand.color.rgb
					* (glint * dl.params.y * saturate(8.0 * sl.gradeInInv[1].w)));
			}
			incident += carried;
#endif
			incident *= oreFx.z;
			float visibility = smoothstep(0.008, 0.035, max3(incident.r, incident.g, incident.b));
			float3 hue = sqrt(float3(albedo) / max(0.02, float(max3(albedo.r, albedo.g, albedo.b))));
			radiance += min(incident, float3(0.55)) * mix(float3(1.0), hue, 0.25) * (oreFx.x * visibility);
		}
		if (oreFx.y > 0.0) {
			// Per-grain mineral emission: boost vein chroma while preserving resource-pack colours (e.g. copper orange + teal).
			float3 a = float3(albedo);
			float peak = max(max3(a.r, a.g, a.b), 0.02);
			float3 vivid = pow(saturate(a / peak), 1.35) * peak;
			float3 mineralCol = mix(a, vivid, 0.65);
			float daylight = mix(1.0, 0.35, smoothstep(0.22, 0.88, float(skyLight)));
			radiance += mineralCol * (oreFx.y * 2.6 * daylight);
		}
#endif
		// Emissive light sources: incandescent blackbody lava, hot-core warm flames/lamps, and vibrant colored torches/lanterns.
		float lightKeep = 1.0; // (look pass) the share of the light it gets an emitter keeps (lava.look, emissive.look)
		// (mcopt.shade.fireflies) the firefly bush's glowing texels. Their quads carry the plant's own light here, not the
		// light emission of 15 the game lit them with, torch amber (OwnQuads.put, ShadeFireflies.ownLight): a texel is lit as
		// the leaf under it is (opaque there, in the same plane), toned down to a leaf's, with its glow over that. So it
		// fades in and out over the leaf, beside a torch and by day as in the dark, and between two blinks it is not drawn.
		bool firefly = SO_CUTOUT_PASS && shadeFireflyBushAt(uv, sl);
		if (firefly) {
			float lit = shadeFireflyLit(uv, p + sf.cameraFract.xyz + fmod(sf.cameraBlock.xyz, 1024.0), sf.time.y, sl);
			float3 own = shadeFireflyGlow(float3(shadeToLinear(half3(texel.rgb))), sl) * (lit * sl.user0.w);
			// A resting point over the pre-pass stays leaf-coloured. Other passes already discarded it.
			// What the light the plant gets leaves on the texel, as much as on a leaf's (the glowing texels are near white,
			// linear 0.9, the leaf's under them 0.04 to 0.1), in the firefly's hue: under the bush's own block light, or a
			// torch's, the pale texel came up amber for a moment before its glow covered it.
			lightKeep = 0.06;
			float3 hue = shadeFireflyColour(sl);
			radiance = hue * (dot(radiance, float3(0.2126, 0.7152, 0.0722)) * lightKeep / max(dot(hue, float3(0.2126, 0.7152, 0.0722)), 0.05)) + own;
#ifdef SO_GI_RECEIVER
			if (gi != nullptr) {
				gi->albedo *= lightKeep;
				gi->replaced *= lightKeep;
			}
#endif
		}
		if (blockLight > 0.42h && sl.user0.w > 0.0 && !firefly) {
			float3 glow = float3(0.0);
			if (blockLight > 0.92h && !SO_CUTOUT_PASS && (shadeInRect(uv, sl.lavaStill) || shadeInRect(uv, sl.lavaFlow))) {
				if (shadeEmLook(sl, SHADE_EM_LAVA)) {
					// (look pass, mcopt.shade.lava.look) lava's glow is its own: all the light it gets (its own block light 15,
					// torch-coloured, and sun, sky and the rest alike) would only wash the crust toward a flat orange-brown, so only
					// a trace of it stays
					float keep = 0.15;
					radiance *= keep;
					lightKeep = keep;
#ifdef SO_GI_RECEIVER
					// and the GI composition leaves it alone: no albedo = not a receiver, the raster colour stays (what
					// ptgi_compose's `fluid` path does for lava; with the albedo x0.15 the composition, where that test missed
					// a cell, would replace the glow by a traced emission scaled down with it)
					if (gi != nullptr) {
						gi->albedo = 0.0;
						gi->replaced = 0.0;
					}
#endif
				}
				// the drift fades out before Distant Horizons' terrain takes over (none there)
				float2 wxz = p.xz + sf.cameraFract.xz + fmod(sf.cameraBlock.xz, 2048.0);
				float noise = 0.0;
				if (sl.pbr3.x > 0.0) {
					// half a texel's worth inside the block, so a face on a block boundary snaps to one side
					float3 w = float3(wxz.x, p.y + sf.cameraFract.y + fmod(sf.cameraBlock.y, 2048.0), wxz.y) - float3(n) * 0.02;
					noise = shadeLavaNoise(w, abs(float(n.y)) < 0.5, length(p), sl.clock2.x, sl.pbr3.x, shadeLavaScale(sl));
				}
				glow = shadeLavaGlow(texel.rgb, wxz, 1.0 - smoothstep(48.0, 96.0, length(p)), noise, netherLit, sl);
			} else if (blockLight > 0.90h && texel.r > 0.86) {
				half luma = shadeLumaH(half3(texel.rgb));
				float warmCov = smoothstep(0.90, 0.94, float(blockLight))
					* smoothstep(0.86, 0.93, texel.r)
					* smoothstep(0.10, 0.20, texel.r - texel.b)
					* smoothstep(0.58, 0.78, float(luma));
				if (warmCov > 0.0) {
					if (shadeEmLook(sl, SHADE_EM_WARM)) {
						// (look pass) as lava: the glowing texels' own light on themselves (block light 15) pushed them to white
						float keep = 1.0 - 0.65 * warmCov;
						radiance *= keep;
						lightKeep = keep;
#ifdef SO_GI_RECEIVER
						// only what the composition takes away: the albedo also scales the traced emission that replaces the glow
						if (gi != nullptr) gi->replaced *= keep;
#endif
					}
					glow = shadeWarmGlow(texel.rgb, luma, warmCov, netherLit, sl);
				}
			}
			if (glow.r == 0.0 && glow.g == 0.0 && glow.b == 0.0 && blockLight > 0.96h && shadeEmLook(sl, SHADE_EM_TINT)
				&& !SO_CUTOUT_PASS && texel.b >= texel.r - 0.02 && texel.g > 0.55
				&& shadeSeaLanternAt(uv, sl)) {
				// (look pass, mcopt.shade.emissive.tint) the sea lantern (its sprite): its torch-coloured light on itself flattened its face to one cream white (lroom (241,232,222), no pattern). Most of
				// that light goes and the texel's own colour glows instead, so the face keeps its pale aqua and its pattern
				float cov = smoothstep(0.96, 0.99, float(blockLight)) * smoothstep(0.55, 0.70, texel.g);
				float keep = 1.0 - 0.85 * cov;
				radiance *= keep;
				lightKeep = keep;
#ifdef SO_GI_RECEIVER
				if (gi != nullptr) gi->replaced *= keep;
#endif
				glow = shadeCoolGlow(float3(shadeToLinear(half3(texel.rgb))), cov) * sl.user0.w;
			}
#ifdef SHADE_COLOR_LIGHT
			if (glow.r == 0.0 && glow.g == 0.0 && glow.b == 0.0) {
				// a < 0: a quad of an emitter these two are for (own_vs), not a diamond block or ice one shines on (issue #179)
				if (shadeColor.a < -0.5h) {
					if (blockLight > 0.58h && shadeColor.b > shadeColor.r + 0.15h && texel.b > 0.72 && texel.b > texel.r + 0.12
						&& texel.g > texel.r) { // cyan soul flames only: a nether portal's purple texels (r > g) glowed cyan-white
						half cHot = smoothstep(0.60h, 0.92h, shadeLumaH(half3(texel.rgb)));
						float cov = smoothstep(0.72, 0.88, texel.b) * smoothstep(0.12, 0.24, texel.b - texel.r);
						glow = mix(float3(0.10, 0.85, 1.0), float3(0.75, 0.98, 1.0), float(cHot)) * (cov * 8.5 * sl.user0.w);
					} else if (blockLight > 0.82h && shadeColor.g > shadeColor.r + 0.15h && texel.g > 0.76 && texel.g > texel.r + 0.12) {
						half gHot = smoothstep(0.65h, 0.92h, shadeLumaH(half3(texel.rgb)));
						float cov = smoothstep(0.76, 0.90, texel.g) * smoothstep(0.12, 0.24, texel.g - texel.r);
						glow = mix(float3(0.18, 1.0, 0.45), float3(0.75, 1.0, 0.85), float(gHot)) * (cov * 6.5 * sl.user0.w);
					}
				} else if (SO_CUTOUT_PASS && blockLight > 0.42h && shadeColor.r > shadeColor.g + 0.15h && texel.r > 0.78 && texel.r > texel.g + 0.28) {
					half rHot = smoothstep(0.50h, 0.85h, shadeLumaH(half3(texel.rgb)));
					float cov = smoothstep(0.78, 0.92, texel.r) * smoothstep(0.28, 0.44, texel.r - texel.g);
					glow = mix(float3(1.0, 0.12, 0.05), float3(1.0, 0.55, 0.40), float(rHot)) * (cov * 5.5 * sl.user0.w);
				}
			}
#endif
			if (glow.r > 0.0 || glow.g > 0.0 || glow.b > 0.0) {
				radiance += glow;
#if defined(MCOPT_GI) && defined(SO_GI_RECEIVER)
				// Covered opaque emitters get their actual block emission in the resolve. Put the
				// heuristic in the replacement term so a missed ray keeps its original color.
				if (gi != nullptr && !thin && !foliage && !gi->mirror && !gi->far)
					gi->replaced += glow;
#endif
			}
		}
#ifdef SHADE_WEATHER
#if defined(SHADE_COLOR_SHADOW) && defined(MCOPT_HDR)
		// light that came through stained glass, ice or water takes their colour (the shadow pass's tint map, near cascade)
		if (!dims && shadow > 0.0h && skyLight > 0.3h && sl.ssr.w > 0.5 && !shadeDev(sf, SHADE_DEV_WX_NO_TINT))
			// (scaled as the sun it recolours was: at full strength under lava.look it took all the red out of lava's glow where
			// the sun came through water, the lwater_noon dark-green cells)
			radiance += lightKeep * shadeShadowTintDelta(wetAlbedo, n, skyLight, shadow, shadeShadowTint(p, n, sf, sl, sr.shadowTint SHADE_PIXEL_ARG), thin, foliage, sf);
#endif
#if defined(SHADE_LIGHTNING) && !defined(SHADE_LEAN_DRY)
		if (!dims) radiance += shadeWxFlash(wetAlbedo, n, skyLight, sl); // ShadeLook.flash is the End flash in the End
#endif
#ifndef SHADE_LEAN_DRY
		{
			ShadeWetLight wl;
			wl.p = p;
			wl.n = n;
			wl.sky = skyLight;
			wl.shadow = shadow;
			wl.pixel = fragXY;
#ifdef MCOPT_HDR
			wl.prevExposure = sl.ssr.x > 0.5 ? sg.exposure.z : 0.0;
			wl.histOk = sl.ssr.x > 0.5 && sl.ssr.y > 0.5;
#ifdef MCOPT_GI
#ifdef SO_GI_RECEIVER
			float3 transmission;
#endif
			radiance = shadeWetShade(radiance, wetAlbedo, wet, wl, sf, sl, skyLut, skyLutSmplr, sr.prevScene, sr.prevDepth, sr.cloudDome
#ifdef SO_GI_RECEIVER
				, gi != nullptr ? &transmission : nullptr
#endif
				);
#ifdef SO_GI_RECEIVER
			if (gi != nullptr) {
				gi->albedo *= transmission;
				gi->replaced *= transmission;
			}
#endif
#else
			radiance = shadeWetShade(radiance, wetAlbedo, wet, wl, sf, sl, skyLut, skyLutSmplr, sr.prevScene, sr.prevDepth, sr.cloudDome);
#endif
#else
			wl.prevExposure = 0.0;
			wl.histOk = false;
			radiance = shadeWetShade(radiance, wetAlbedo, wet, wl, sf, sl, skyLut, skyLutSmplr, skyLut, skyLut, skyLut);
#endif
		}
		if (debug == 8) radiance = float3(float(wet.omega), float(wet.puddle), float(wet.snow)) * 0.25 / max(ex, 1e-3);
#endif
#endif
#if defined(SHADE_WATER) && defined(SHADE_GLOSSY)
		// the water module's glossy translucents (stained glass, ice, slime, honey): mirror reflection over the lit colour
#ifdef MCOPT_GI
		if (!thin && !shadeDev(sf, SHADE_DEV_NO_WATER) && !glassReflectEnabled) { // (with the traced glass mirror: shade_own_fs)
#else
		if (!thin && !shadeDev(sf, SHADE_DEV_NO_WATER)) {
#endif
#ifdef MCOPT_HDR
#ifdef SHADE_SSR_PREV
			float prevEx = sl.ssr.x > 0.5 ? sg.exposure.z : 0.0;
#else
			float prevEx = 0.0;
#endif
			float4 gl = shadeGlossy(radiance, alpha, p, float3(n), fragXY, skyLight, shadow, ex, prevEx, sf, &sl, &sr, wp, skyLut,
			                        skyLutSmplr, sceneCopy, depthCopy, sr.prevScene, waterCoarse);
#else
			float4 gl = shadeGlossy(radiance, alpha, p, float3(n), fragXY, skyLight, shadow, ex, 0.0, sf, nullptr, nullptr, wp, skyLut,
			                        skyLutSmplr, sceneCopy, depthCopy, sceneCopy, waterCoarse);
#endif
			radiance = gl.rgb;
			alpha = gl.a;
		}
#endif
	}
	return radiance;
}

#if defined(MCOPT_GI) && defined(SHADE_WATER)
// The traced glass mirror over a stained glass fragment (glassReflectEnabled): the four nearest trace texels whose face is
// this fragment's (the same face, stained, on the same plane) give the mirrored radiance, which goes over the lit glass
// with Schlick's Fresnel for n = 1.5 as shadeGlossy mixes its own (no sun glint: the traced sky has no sun disc). Returns
// the bilinear weight of the texels that agree, 0 for a face turned away from the eye; radiance and alpha change only where
// it is above 0. least: the look option's least reflectance (mcopt.shade.ptgi.test.reflections.strength, giControl.y >> 5
// in percent, as water reads it; 0 physical).
static float soGlassTraced(thread float3 &radiance, thread float &alpha, float3 p, half3 n, float2 pixel, constant ShadeFrame &f,
                          texture2d<half> scene, texture2d<half> glass, texture2d<uint> info, float least) {
	float3 pe = p - shadeEye(f.invViewProj);
	float dist = length(pe);
	float3 v = pe / max(dist, 1e-4), nf = float3(n);
	if (dot(nf, v) >= 0.0) return 0.0;
	uint axis = abs(nf.x) > 0.5 ? 0u : abs(nf.y) > 0.5 ? 1u : 2u;
	uint code = (axis * 2u + (nf[axis] > 0.0 ? 1u : 0u) + 1u) | 8u;
	float2 grid = float2(glass.get_width(), glass.get_height());
	float2 tp = pixel * grid / shadeWaterRenderSize(f, float2(scene.get_width(), scene.get_height())) - 0.5;
	float2 b0 = floor(tp), fr = tp - b0;
	float3 sum = 0.0;
	float weights = 0.0;
	for (int k = 0; k < 4; k++) {
		int2 o = int2(k & 1, k >> 1);
		uint2 q = uint2(clamp(int2(b0) + o, int2(0), int2(grid) - 1));
		float wk = (o.x ? fr.x : 1.0 - fr.x) * (o.y ? fr.y : 1.0 - fr.y);
		if (wk <= 0.0 || info.read(q).r != code) continue;
		half4 t = glass.read(q);
		// the texel's face on this fragment's plane: its distance along (nearly) this view ray, compared across the plane
		if (abs(v[axis] * float(t.a) - pe[axis]) > 0.1 + 0.004 * dist) continue;
		sum += float3(t.rgb) * wk;
		weights += wk;
	}
	if (weights <= 0.0) return 0.0;
	float m = 1.0 - saturate(dot(-v, nf)), m2 = m * m;
	float fres = max(0.04 + 0.96 * m2 * m2 * m, least);
	float3 front = radiance * alpha * (1.0 - fres) + sum / weights * fres;
	float outA = alpha + (1.0 - alpha) * fres;
	radiance = front / max(outA, 1e-3);
	alpha = outA;
	return weights;
}
// How much of the traced mirror a fragment shows for the weight soGlassTraced agreed on: all of it from a quarter up (the
// agreeing texels' mean is the mirror a fraction of a texel away, on the same face), fading to the Glossy glass path
// below. A fragment used to switch to that path below one half, so along every edge of a traced region (a face's or the
// glass's edge, the corner of two walls, a hit the mirror could not light) a strip half a trace texel wide showed the
// author's screen-space and sky reflection, brighter and without the tint of glass the mirrored ray crosses: a halo.
static float soGlassShare(float weights) {
	return saturate(weights * 4.0);
}
// The fragment's colour and alpha (the Glossy glass path's, or the lit glass's) and the traced mirror's, mixed by share
// as the translucent blend would mix them (premultiplied).
static void soGlassMix(thread float3 &radiance, thread float &alpha, float3 traced, float tracedAlpha, float share) {
	float outA = mix(alpha, tracedAlpha, share);
	radiance = mix(radiance * alpha, traced * tracedAlpha, share) / max(outA, 1e-3);
	alpha = outA;
}
#endif
#if defined(SHADE_OWN_TRANSLUCENT) && defined(SHADE_WATER) && (defined(SHADE_WP_COLD) || defined(SHADE_OWN_COLD_OTHER))
static __attribute__((noinline)) float3 shadeOwnOtherFull(thread float &alpha, thread half &shadowOut, bool water, float3 p, half3 n, float4 vertexColor,
	half skyLight, half blockLight, half shadowSky SHADE_PIXEL_PARAM, bool thin, bool foliage, bool dims, bool endLit, bool netherLit,
	float3 dpx, float3 dpy, float2 uv, float2 pixelSize, float2 du, float2 dv, float2 pbrDu, float2 pbrDv, int useRgss, int debug, float ex, float2 fragXY, half4 shadeColor,
	texture2d<float> atlas, sampler atlasSampler, depth2d_array<float> shadowMap, sampler shadowCompare,
	constant ShadeFrame &sf, constant ShadeLook &sl, constant ShadeGpu &sg, texture2d<half> skyLut, sampler skyLutSmplr
#ifdef SHADE_DYNLIGHT
	, constant ShadeDynLights &dl, texture3d<half> dlIrr, texture3d<half> dlDir
#endif
#ifdef MCOPT_HDR
	, constant ShadeResources &sr
#endif
#ifdef MCOPT_GI
	, texture2d<half> sceneCopy, depth2d<float> depthCopy, constant ShadeWaterParams &wp, texture2d<float> waterCoarse, float4 traced) {
#else
	, texture2d<half> sceneCopy, depth2d<float> depthCopy, constant ShadeWaterParams &wp, texture2d<float> waterCoarse) {
#endif
	float4 texel = useRgss == 1 ? soSampleRgss(atlas, atlasSampler, uv, pixelSize, du, dv)
	                            : soSampleNearestG(atlas, atlasSampler, uv, pixelSize, du, dv, sqrt(du * du + dv * dv));
	float4 color = texel * vertexColor;
	if (SO_CUTOUT && color.a < SO_CUTOUT_LIMIT) discard_fragment();
	alpha = color.a;
	half3 albedo = debug == 3 ? half3(0.45h) : shadeToLinear(half3(texel.rgb) * half3(vertexColor.rgb));
#ifdef SHADE_SHADOW_PIXEL
	float3 shadowPos = pixelLocked ? shadeShadowCenter(p, n, sf) : p;
#endif
	half shadow = (skyLight <= 0.3h && !endLit) || netherLit ? half(1.0)
		: shadeShadow2(shadowMap, shadowCompare, sf, sl, SO_SHADOW_POS, n, thin || foliage, foliage, fragXY, shadowSky SHADE_PIXEL_ARG);
#ifdef MCOPT_HDR
	if (!dims && skyLight > 0.3h && shadow > 0.0h) shadow *= half(shadeCloudShadow(p, sl, sr.cloudShadow));
#endif
	shadowOut = shadow;
	half3 materialN = n;
	float4 materialS = float4(0.0);
	float materialAo = 1.0;
#if defined(MCOPT_HDR) && defined(SHADE_PBR)
	bool pbr = any(abs(sl.user3.yzw) > 0.0) && !water;
	if (pbr) {
		if (abs(sl.user3.y) > 0.0) {
			float4 nm = (useRgss == 1 && sl.pbr2.w < 0.5) ? soSampleRgss(sr.pbrNormal, atlasSampler, uv, pixelSize, du, dv)
			    : soSampleNearestG(sr.pbrNormal, atlasSampler, uv, pixelSize, du, dv, sqrt(du * du + dv * dv));
			float2 xy = nm.rg * 2.0 - 1.0;
			if (all(abs(nm.rg - 128.0 / 255.0) < 0.001)) xy = float2(0.0);
			if (sl.user3.y < 0.0) xy.y = -xy.y;
			xy *= abs(sl.user3.y);
			float3 nn = normalize(float3(xy, sqrt(max(1.0 - dot(xy, xy), 0.001))));
			float det = pbrDu.x * pbrDv.y - pbrDu.y * pbrDv.x;
			float3 T = (dpx * pbrDv.y - dpy * pbrDu.y) * sign(det);
			float3 B = (dpy * pbrDu.x - dpx * pbrDv.x) * sign(det);
			T -= float3(n) * dot(T, float3(n)); B -= float3(n) * dot(B, float3(n));
			if (dot(T, T) > 1e-20 && dot(B, B) > 1e-20)
				materialN = half3(normalize(normalize(T) * nn.x + normalize(B) * nn.y + float3(n) * nn.z));
			materialAo = mix(1.0, nm.b, min(abs(sl.user3.y), 1.0));
		}
		if (sl.user3.z > 0.0 || sl.user3.w > 0.0 || sl.pbr2.y > 0.0 || sl.pbr2.z > 0.0)
			materialS = (useRgss == 1 && sl.pbr2.w < 0.5) ? soSampleRgss(sr.pbrSpecular, atlasSampler, uv, pixelSize, du, dv)
			    : soSampleNearestG(sr.pbrSpecular, atlasSampler, uv, pixelSize, du, dv, sqrt(du * du + dv * dv));
	}
#else
	const bool pbr = false;
#endif
	return shadeOwnOther(alpha, water, p, n, materialN, materialS, materialAo, pbr, texel, albedo, half3(vertexColor.rgb), float3(0.0, 0.0, 1.0),
		skyLight, blockLight, shadow SHADE_PIXEL_ARG, thin, foliage, dims, netherLit, dpx, dpy, uv, debug, ex, fragXY, shadeColor,
		atlas, atlasSampler, sf, sl, sg, skyLut, skyLutSmplr
#ifdef SHADE_DYNLIGHT
		, dl, dlIrr, dlDir
#endif
#ifdef MCOPT_HDR
		, sr
#endif
#ifdef MCOPT_GI
		, sceneCopy, depthCopy, wp, waterCoarse, traced);
#else
		, sceneCopy, depthCopy, wp, waterCoarse);
#endif
}
#endif

#if defined(MCOPT_HDR) && defined(SHADE_PBR) && !defined(SHADE_OWN_TRANSLUCENT)
// ---- (realistic) Parallax occlusion mapping with the labPBR height: the normal map's alpha, 1 at the surface, 0 the deepest,
// sl.pom.x blocks down. Our own code; the technique is the usual one (a linear search along the view ray through the height
// field, then one secant step: Tatarchuk 2006). No depth is written: silhouettes and the shadow map stay the geometry's, and
// the opaque pass keeps the GPU's hidden-surface removal (docs/research/apple-gpu.md: a depth write turns it off). The world
// to atlas map comes from the screen derivatives (dp/du, dp/dv: the Jacobian labPBR's TBN uses), so it follows the natural
// terrain's slopes and any uv rotation. A whole sprite (a square quad rectangle) tiles as block textures do; a part of one (a
// slab's side) is clamped to its rectangle instead.

struct SoPom {
	float2 uv;      // where the view ray meets the height field (atlas uv, inside the rectangle)
	float shadow;   // the height field's own shadow toward the light there (1 = lit)
};

static float2 soPomPlace(float2 c, float4 rect, bool tile) {
	float2 size = rect.zw - rect.xy;
	return tile ? rect.xy + fract((c - rect.xy) / size) * size : clamp(c, rect.xy, rect.zw - 1e-6);
}

// The atlas shift of a world displacement w along the surface, through T = dp/du and B = dp/dv (least squares: a skewed map,
// a slope's quad, inverts too).
static float2 soPomSolve(float3 w, float3 T, float3 B) {
	float a = dot(T, T), b = dot(T, B), c = dot(B, B);
	float det = a * c - b * b;
	if (abs(det) < 1e-30) return float2(0.0);
	float2 r = float2(dot(w, T), dot(w, B));
	return float2(c * r.x - b * r.y, a * r.y - b * r.x) / det;
}

// p: camera-relative position (the eye at 0); gn: the face's unit normal toward the eye; gx, gy: the atlas gradients the colour
// is sampled with (the march reads the same mip); L: the light's direction (toward it); pom: ShadeLook.pom.
static SoPom soPom(texture2d<float> hmap, sampler s, float2 uv, float4 rect, float2 gx, float2 gy, float3 p, float3 gn,
	float3 T, float3 B, float3 L, float4 pom) {
	SoPom r;
	r.uv = uv;
	r.shadow = 1.0;
	float2 size = rect.zw - rect.xy;
	bool tile = abs(size.x - size.y) < 1e-6;
	float depth = pom.x * saturate((pom.z - length(p)) / (0.25 * pom.z)); // (faded out over the last quarter of the distance)
	float3 d = normalize(p);
	float dn = -dot(d, gn);
	if (depth <= 0.0 || dn <= 0.0) return r;
	float s0 = hmap.sample(s, soPomPlace(uv, rect, tile), gradient2d(gx, gy)).a;
	if (s0 >= 0.999) return r; // at the surface already (a flat sprite costs this one tap)
	// the atlas shift from the surface (h = 1) to the deepest point (h = 0) along the view ray (at most 10 blocks along per
	// block down: a grazing view stays within the march's steps)
	float2 down = soPomSolve((d + gn * dn) / max(dn, 0.1), T, B) * depth;
	int steps = int(mix(pom.y, max(pom.y * 0.25, 4.0), dn)); // (fewer looking straight on: the shift is short)
	float step = 1.0 / float(steps);
	float lPrev = 1.0, sPrev = s0, l = 1.0, sCur = s0;
	for (int i = 1; i <= steps; i++) {
		l = 1.0 - float(i) * step;
		sCur = hmap.sample(s, soPomPlace(uv + down * (1.0 - l), rect, tile), gradient2d(gx, gy)).a;
		if (sCur >= l) break;
		lPrev = l;
		sPrev = sCur;
	}
	// one secant step between the last layer above the field (sPrev < lPrev) and the first at or below it
	float a = sPrev - lPrev, b = sCur - l;
	l = mix(lPrev, l, saturate(a / min(a - b, -1e-6)));
	float2 hit = uv + down * (1.0 - l);
	r.uv = soPomPlace(hit, rect, tile);
	// the field's own shadow: from the hit up toward the light, does the ray pass under the field anywhere?
	float ln = dot(L, gn);
	if (pom.w > 0.0 && ln > 0.05 && l < 0.999) {
		float2 up = soPomSolve(L - gn * ln, T, B) * (depth / ln); // per unit of height risen
		float occ = 0.0;
		for (int j = 1; j <= 8; j++) {
			float hj = l + (1.0 - l) * float(j) * 0.125;
			occ = max(occ, hmap.sample(s, soPomPlace(hit + up * (hj - l), rect, tile), gradient2d(gx, gy)).a - hj);
		}
		r.shadow = 1.0 - pom.w * saturate(occ * 10.0); // (fully dark a tenth of the depth under the field)
	}
	return r;
}
#endif

#if defined(SHADE_OWN_TRANSLUCENT) && defined(SHADE_WATER)
// (issue #109, mcopt.shade.water.prepass) The water's depth before the translucent layer's colour. shade_own_fs draws its water
// with alpha 1 (it composites what is behind it from the scene copy), so of the water layers on a pixel (a waterfall's near
// face, its far side's inner face, every fall behind it) only the nearest shows; but the layer is drawn far to near, and each
// of them was shaded in full, the reflection's march included, and then overwritten. This stage writes no colour (mcown.m
// OWN_K_WPRE): it keeps the fragments shade_own_fs draws as that water and drops the rest, so the water's depth is in place
// before the colour draws, where the hidden layers (and anything else behind the nearest water) then fail the depth test
// unshaded. The same fragments win as before. Keep its conditions in step with shade_own_fs: a fragment kept here that
// shade_own_fs blends or drops would hide what is behind it.
fragment void shade_own_wpre_fs(ShadeOwnIn in [[stage_in]], constant ShadeFrame &sf [[buffer(16)]], constant ShadeWaterParams &wp [[buffer(23)]]) {
	float2 uv = in.texCoord0;
	// (as shade_own_fs finds it: the sprite from the texture coordinates, the quad's four pixels together)
	int waterSprite = int(shadeQuadMax(float(shadeWaterSprite(uv, shadeWaterSpriteTol(dfdx(uv), dfdy(uv)), wp))));
	bool waterFull = waterSprite > 0 && wp.state.x > 0.5 && !shadeDev(sf, SHADE_DEV_NO_WATER);
	// (not where shade_own_fs leaves with vanilla's blended colour: outside the overworld without the dimension's lighting, and
	// with the flat-light switch)
#ifdef SHADE_LEAN_OW
	const bool dims = false;
#elif defined(SHADE_LEAN_NETHER)
	const bool dims = true;
#else
	bool dims = sf.flags.x != SHADE_DIM_OVERWORLD;
#endif
	if (!waterFull || (dims && !shadeDimsLit(sf)) || shadeDev(sf, SHADE_DEV_FLAT_LIGHT)) discard_fragment();
}
#endif

#if defined(MCOPT_GI) && !defined(SHADE_OWN_TRANSLUCENT)
// (path tracing's cutout pre-pass) The cutout's depth before its colour, while path tracing's capture pass runs (OwnFrag's
// cutoutPre, mcown.m OWN_K_CPRE). An alpha-tested draw is shaded in order, fragment by fragment, with no hidden surface removal,
// and under the capture pass's four targets that overdraw is costly (OwnFrag.cutoutPre has the numbers). This stage writes no
// colour: it keeps the fragments shade_own_fs's alpha test
// keeps and drops the rest. The colour draw after it (OWN_K_CEQ: depth EQUAL, both with the same one-unit depth bias) then shades
// only the layers at the depth kept here, one fragment a pixel but where layers share a plane (a firefly bush or an open
// eyeblossom and its glow). It keeps its alpha test for those: depth EQUAL alone lets the clear texels of one layer cover the
// other. Keep this stage's test in step with shade_own_fs's (its texture coordinates, its sampling and its vertex colour's alpha).
fragment void shade_own_cpre_fs(ShadeOwnIn in [[stage_in]], constant SoGlobals &g [[buffer(28)]], constant SoTerrain &t [[buffer(29)]],
	texture2d<float> atlas [[texture(26)]], sampler atlasSampler [[sampler(14)]], constant ShadeFrame &sf [[buffer(16)]]) {
	float2 uv = in.texCoord0;
	float2 pixelSize = 1.0 / float2(t.TextureSize);
	float2 du = dfdx(uv);
	float2 dv = dfdy(uv);
	float4 vertexColor = SO_HALF ? float4(in.vertexColorH) : in.vertexColor;
	// (shade_own_fs: a non-foliage cutout's mark and a waving plant's sway amplitude ride above 1 in the alpha)
	if (SO_CUTOUT_PASS && vertexColor.a > 3.0) vertexColor.a = 1.0;
	else if (vertexColor.a > 1.0005) vertexColor.a = 1.0;
	float mipScale = sf.cameraBlock.w > 0.0 ? sf.cameraBlock.w : 1.0;
	du *= mipScale;
	dv *= mipScale;
	float4 texel = g.UseRgss == 1 ? soSampleRgss(atlas, atlasSampler, uv, pixelSize, du, dv)
	                              : soSampleNearestG(atlas, atlasSampler, uv, pixelSize, du, dv, sqrt(du * du + dv * dv));
	float4 color = texel * vertexColor;
	if (SO_CUTOUT && color.a < SO_CUTOUT_LIMIT) discard_fragment();
}
#endif

#ifdef MCOPT_GI
fragment ShadeOwnOut shade_own_fs(ShadeOwnIn in [[stage_in]], constant SoGlobals &g [[buffer(28)]], constant SoTerrain &t [[buffer(29)]],
#else
fragment float4 shade_own_fs(ShadeOwnIn in [[stage_in]], constant SoGlobals &g [[buffer(28)]], constant SoTerrain &t [[buffer(29)]],
#endif
	constant SoFog &fog [[buffer(30)]], texture2d<float> atlas [[texture(26)]], sampler atlasSampler [[sampler(14)]],
	texture2d<float> lightmap [[texture(27)]], sampler lightSampler [[sampler(15)]],
	constant ShadeFrame &sf [[buffer(16)]], constant ShadeLook &sl [[buffer(17)]], constant ShadeGpu &sg [[buffer(18)]],
	depth2d_array<float> shadowMap [[texture(16)]], sampler shadowCompare [[sampler(12)]],
	texture2d<half> skyLut [[texture(17)]], sampler skyLutSmplr [[sampler(13)]]
#ifdef SHADE_DYNLIGHT
	, constant ShadeDynLights &dl [[buffer(24)]], texture3d<half> dlVis [[texture(23)]], texture3d<half> dlIrr [[texture(24)]]
	, texture3d<half> dlDir [[texture(25)]]
#endif
#ifdef MCOPT_GI
	, texture2d<float> waterColumns [[texture(37), function_constant(SO_REFRACT_SUN)]], constant float4 &columnsOrigin [[buffer(25), function_constant(SO_REFRACT_SUN)]]
#endif
#if defined(SHADE_DL_OCC) && !defined(SHADE_OWN_TRANSLUCENT)
	, device const uint *dlOcc [[buffer(22)]] // (realistic) the block occupancy, for the soft edges (shade_edges.metal)
#endif
#ifdef SHADE_WATER
#ifdef MCOPT_GI
	, texture2d<half> sceneCopy [[texture(18)]], depth2d<float> depthCopy [[texture(19)]], texture2d<half> waterGi [[texture(32), function_constant(waterGiEnabled)]], texture2d<half> waterReflect [[texture(28), function_constant(waterReflectEnabled)]], constant ShadeWaterParams &wp [[buffer(23)]]
	, texture2d<half> glassReflect [[texture(34), function_constant(glassReflectEnabled)]], texture2d<uint> glassInfo [[texture(35), function_constant(glassReflectEnabled)]]
	, texture2d<half> waterRefract [[texture(36), function_constant(waterRefractEnabled)]]
#else
	, texture2d<half> sceneCopy [[texture(18)]], depth2d<float> depthCopy [[texture(19)]], constant ShadeWaterParams &wp [[buffer(23)]]
#endif
#ifdef SHADE_PRICE_OLD
	, texture2d<half> waterWaves [[texture(20)]], texture2d<float> waterCoarse [[texture(31)]], texture2d<half> waterDetail [[texture(22)]]
#else
	, texture2d<half> waterWaves [[texture(20)]], texture2d<float> waterCoarse [[texture(21)]], texture2d<half> waterDetail [[texture(22)]]
#endif
#ifdef SHADE_WATER_WAKE
	, texture2d<half> waterWake [[texture(44)]] // (WaterWake.java) the player's wake: a dummy until a sim runs
#endif
#ifdef SHADE_WATER_RHIST
	// (2026-11-06) the reflection's own history (water.metal SHADE_RH_PARAMS; mcwater.m): last frame's, and this frame's to write
	, texture2d<half> rhPrev [[texture(29)]], texture2d<half, access::write> rhOut [[texture(30)]]
#endif
#ifdef SHADE_SSR_HIER
	// (2026-12-25) the mirrored scene's depth map for the surface seen from below (water.metal SHADE_MIRROR_PARAMS; mcwater.m)
	, const device uint *mirrorMap [[buffer(21)]]
#endif
#endif
#ifdef MCOPT_HDR
	, constant ShadeResources &sr [[buffer(19)]]
#if defined(SHADE_COLOR_LIGHT) && !defined(SHADE_OWN_TRANSLUCENT)
	, constant ShadeColorLights &cl [[buffer(15)]], texture3d<float> oreVolume [[texture(39)]]
#endif
#endif
#if defined(SHADE_UW_CAUSTICS) && !defined(SHADE_OWN_TRANSLUCENT)
	, constant ShadeWaterHead &wph [[buffer(23)]]
#endif
#if defined(MCOPT_GI) && defined(SHADE_OWN_TRANSLUCENT)
	, texture3d<half> translucentGi [[texture(38), function_constant(translucentGiEnabled)]]
#endif
	) {
#if defined(SHADE_WATER) && defined(SHADE_WATER_RHIST)
	// (2026-11-06) the reflection history's write is a side effect: the GPU must then run this function even for fragments the depth
	// test will drop (the water of a lake behind a hill). Those behind the opaque scene (this frame's depth copy) leave at once,
	// whole quads only (the water's SSR works across the quad); their output is dropped by the depth test anyway.
#ifdef MCOPT_GI
	if (wp.state.x > 0.5 && shadeQuadMax(in.fragCoord.z - depthCopy.read(uint2(in.fragCoord.xy))) < 0.0) return soColor(float4(0.0));
#else
	if (wp.state.x > 0.5 && shadeQuadMax(in.fragCoord.z - depthCopy.read(uint2(in.fragCoord.xy))) < 0.0) return float4(0.0);
#endif
#endif
	float2 uv = in.texCoord0;
	float2 pixelSize = 1.0 / float2(t.TextureSize);
	float2 du = dfdx(uv);
	float2 pbrDu = du;
	float2 dv = dfdy(uv);
	float2 pbrDv = dv;
	float3 p = in.shadePos;
	half blockLight = in.shadeLight.x, skyLight = in.shadeLight.y;
	half fade = SO_RICH ? half(in.chunkVisibility) : half(1.0); // the chunk's fade-in (1: faded in)
	float4 vertexColor = SO_HALF ? float4(in.vertexColorH) : in.vertexColor;
	// (1.2.7 candidate 7) a waving leaf's or vine's sway amplitude, carried above 1 in the colour's alpha by own_vs: back to 1 here
	// (the cutout test and the albedo see the real colour), and out through this pass's alpha as 2 + it for the TAA (taa.metal)
	float swayA = 0.0;
	bool nonFoliageCutout = false, plantSway = false;
	if (vertexColor.a > 4.5) {
		// a waving plant (own_vs): out with its step on the screen since last frame for the TAA (taa.metal taaPlantStep), which
		// follows the blade from there (mcopt.shade.taa.plantMotion)
		vertexColor.a = 1.0;
		plantSway = SO_CUTOUT_PASS;
	} else if (SO_CUTOUT_PASS && vertexColor.a > 3.0) {
		vertexColor.a = 1.0;
		nonFoliageCutout = true;
	} else if (vertexColor.a > 1.0005) {
		swayA = (vertexColor.a - 1.0) * 0.5;
		vertexColor.a = 1.0;
	}
	float3 dpx = dfdx(p), dpy = dfdy(p);
	float3 nf = cross(dpx, dpy); // before any discard: the whole 2x2 quad takes part
#ifdef SHADE_DH_DIAG
	if (shadeDh(sl, SHADE_DH_UNDER) && dot(p, p) > 96.0 * 96.0) discard_fragment();
#endif
#ifdef SHADE_WATER
	float waterFootprint = max(length(dpx), length(dpy));
#endif
	// TAA render scale (cameraBlock.w, 1 at native): gradients as at native resolution, i.e. mip bias log2(scale), so textures
	// keep their native sharpness; the jitter and the temporal resolve take care of the extra texture aliasing
	float mipScale = sf.cameraBlock.w > 0.0 ? sf.cameraBlock.w : 1.0;
	du *= mipScale;
	dv *= mipScale;
#ifdef SHADE_WATER
	// (2.0.1 opt) skip block atlas sampling for ALL full-water quads (including underwater!), not just LEAN_ABOVE
	int waterSprite = int(shadeQuadMax(float(shadeWaterSprite(uv, shadeWaterSpriteTol(pbrDu, pbrDv), wp))));
	bool waterFull = waterSprite > 0 && wp.state.x > 0.5 && !shadeDev(sf, SHADE_DEV_NO_WATER);
	bool skipTex = waterFull;
#ifdef SHADE_WATER_SEAMS
	// (OwnWaterMerge: a lake's flat faces come merged into rectangles) A seam, its colour's alpha below 0 (own_vs' mark; it draws
	// the seam a fraction of a pixel wide over an edge where the corner of one quad lies on the side of another): the same water in
	// the same plane as the faces beside it, where the module draws them. Its stand-in blends, a second layer would show: none there.
	if (vertexColor.a < -0.5) {
		if (!waterFull) {
			discard_fragment();
#ifdef MCOPT_GI
			return soColor(float4(0.0));
#else
			return float4(0.0);
#endif
		}
		vertexColor.a = 1.0;
	}
	// the stand-in's texture: a rectangle carries the still sprite once over all its blocks, so by the block from the position
	// (vanilla's mapping of a still face: u along x, v along z)
	if (!waterFull && waterSprite == 1) {
		float2 spriteSize = wp.still.zw - wp.still.xy;
		uv = wp.still.xy + fract(p.xz + sf.cameraFract.xz) * spriteSize;
		du = float2(dpx.x, dpx.z) * spriteSize * mipScale;
		dv = float2(dpy.x, dpy.z) * spriteSize * mipScale;
	}
#endif
#else
	const bool skipTex = false;
#endif
#if defined(SHADE_OWN_TRANSLUCENT) && defined(SHADE_WATER) && (defined(SHADE_WP_COLD) || defined(SHADE_OWN_COLD_OTHER))
	// (2.0.1 opt) Defer atlas sampling + albedo + PBR + non-water PCSS into noinline shadeOwnOther so the hot water
	// fragment shader stays lean and free of RGSS / PCSS / labPBR register bloat!
	float4 texel = float4(1.0);
	float4 color = vertexColor;
#else
#if defined(MCOPT_HDR) && defined(SHADE_PBR) && defined(SHADE_POM) && !defined(SHADE_OWN_TRANSLUCENT)
	// (realistic) parallax occlusion mapping (soPom): every atlas read below (colour, labPBR maps, wetness) takes the shifted uv;
	// Keep cutouts on their original UVs, including the GI depth-equal pass. The pre-pass and the firefly discard
	// both use the undisplaced atlas coverage. Only in
	// the SHADE_POM variant (ShadeMsl.PBR_POM, while POM is on): the code alone cost every opaque pixel registers
	float pomShadow = 1.0;
	if (!SO_CUTOUT_PASS && sl.pom.x > 0.0 && !skipTex && all(in.shadeRect.zw > in.shadeRect.xy)) {
		float3 gn = nf * rsqrt(max(dot(nf, nf), 1e-30));
		if (dot(gn, p) > 0.0) gn = -gn;
		float3 ga = abs(gn);
		bool slanted = max3(ga.x, ga.y, ga.z) < 0.9;
		float det = pbrDu.x * pbrDv.y - pbrDu.y * pbrDv.x;
		if (!slanted && abs(det) > 1e-20) {
			float3 T = (dpx * pbrDv.y - dpy * pbrDu.y) / det, B = (dpy * pbrDu.x - dpx * pbrDv.x) / det;
			SoPom pm = soPom(sr.pbrNormal, atlasSampler, uv, in.shadeRect, du, dv, p, gn, T, B, sf.lightDirWorld.xyz, sl.pom);
			uv = pm.uv;
			pomShadow = pm.shadow;
		}
	}
#endif
	float4 texel = float4(1.0);
	if (!skipTex) {
		if (g.UseRgss == 1) {
			texel = soSampleRgss(atlas, atlasSampler, uv, pixelSize, du, dv);
		} else {
			texel = soSampleNearestG(atlas, atlasSampler, uv, pixelSize, du, dv, sqrt(du * du + dv * dv));
		}
	}
	float4 color = texel * vertexColor;
	// (mcopt.shade.fireflies) A firefly's texel with nothing to show is cut away here, beside the alpha test, and the leaf under it
	// shows. Not in shadeOwnOther after the lighting: this GPU settles a pixel's depth at the last discard a shader may take, so a
	// late one had every leaf and blade hidden behind another lit in full, +2.5 ms in a forest, with the key off too.
	// The equal-depth colour pass must keep the pre-pass's coverage. It still shades the bush below.
	if (SO_CUTOUT_PASS && !SO_CEQ && shadeFireflyBushAt(uv, sl)) {
		float lit = shadeFireflyLit(uv, p + sf.cameraFract.xyz + fmod(sf.cameraBlock.xyz, 1024.0), sf.time.y, sl);
		float3 own = shadeFireflyGlow(float3(shadeToLinear(half3(texel.rgb))), sl) * (lit * sl.user0.w);
		if (own.r + own.g + own.b <= 0.0) discard_fragment();
	}
#ifdef SHADE_OWN_NONCE
	if (in.fragCoord.x < -float(SHADE_OWN_NONCE)) discard_fragment(); // (dev: -Dmcopt.shade.terrain.nonce, a cold Metal cache)
#endif
	if (SO_CUTOUT && color.a < SO_CUTOUT_LIMIT) discard_fragment();
#endif
	float2 envFog = float2(fog.FogEnvironmentalStart, fog.FogEnvironmentalEnd), renderFog = float2(fog.FogRenderDistanceStart, fog.FogRenderDistanceEnd);
	float4 fogColor = float4(fog.FogColor);
	// (FT2.8, audit idx 60) vanilla's fog amount where it is used (the Nether/End's unlit path, then after the shading): not live
	// through the water's SSR march
#define SHADE_FOG_VALUE (max(shadeVanillaFog(p, envFog, renderFog), 1.0 - float(fade)))
	// The face normal from the position's screen derivatives: a 2x2 pixel quad always shades one triangle, so this is that
	// triangle's plane (flat, exact). Its sign is arbitrary: turned toward the camera, which also lights both sides of
	// two-sided cutouts. Axis-aligned faces (nearly all of them) are snapped to their axis.
	nf *= rsqrt(max(dot(nf, nf), 1e-30));
	if (dot(nf, p) > 0.0) nf = -nf;
	half3 n = half3(nf);
	half3 a = abs(n);
	half amax = max(max(a.x, a.y), a.z);
	bool thin = amax < 0.9h; // crossed plants and other slanted cutouts
	if (!thin) n = half3(a.x == amax ? sign(n.x) : 0.0h, a.x != amax && a.y == amax ? sign(n.y) : 0.0h, a.x != amax && a.y != amax ? sign(n.z) : 0.0h);
#if defined(SHADE_WATER) && !defined(SHADE_LEAN_NOFALLS)
	// The 0.9 axis snap can turn just one triangle of a stream flat. Use the unsnapped
	// quad normal for the whole current, including the shadow, wave and Fresnel decisions.
	if (waterFull && waterSprite == 2 && any(in.flowNormal != half3(0.0h))) {
		n = in.flowNormal;
		thin = false; // keep the same translucent-light receiver on both triangles too
	}
#endif
	// outside the overworld: vanilla's lightmapped colour, unless the dims module (M3, shade_dims.metal) lights it below
#ifdef SHADE_LEAN_OW
	const bool dims = false;
#elif defined(SHADE_LEAN_NETHER)
	const bool dims = true; // M3.3: the Nether's lean variant (ShadeLean): no sun, shadow map, clouds or overworld fog code
#else
	bool dims = sf.flags.x != SHADE_DIM_OVERWORLD;
#endif
	if (dims && !shadeDimsLit(sf)) {
#if defined(SHADE_OWN_TRANSLUCENT) && defined(SHADE_WATER) && (defined(SHADE_WP_COLD) || defined(SHADE_OWN_COLD_OTHER))
		if (!skipTex) {
			texel = g.UseRgss == 1 ? soSampleRgss(atlas, atlasSampler, uv, pixelSize, du, dv)
			                       : soSampleNearestG(atlas, atlasSampler, uv, pixelSize, du, dv, sqrt(du * du + dv * dv));
			color = texel * vertexColor;
			if (SO_CUTOUT && color.a < SO_CUTOUT_LIMIT) discard_fragment();
		}
#endif
		// vanilla's lightmap (own's vertices leave it out under shading: sampled here from the interpolated light) and its
		// directional face shade (ShadeFaceShadeMixin flattened it in the vertices)
		float2 lightUv = clamp(float2(in.shadeLight) * (240.0 / 256.0) + 0.5 / 16.0, float2(0.5 / 16.0), float2(15.5 / 16.0));
		color.rgb *= lightmap.sample(lightSampler, lightUv, level(0.0)).rgb * float(shadeVanillaFace(n, sf.flags.x));
#ifdef SHADE_DYNLIGHT
		{
			// vanilla's colour carries its lightmap (block light curve b / (4 - 3b), the dimension's ambient floor): a carried
			// light raises it toward the level reaching it (display-referred: sqrt of the response, warm like the lightmap)
			float3 dyn = shadeDynamicLightsVol(dl, dlIrr, dlDir, p, float3(n), thin, half(0.0));
			if (dyn.x + dyn.y + dyn.z > 1e-4) {
				float b = float(blockLight), have = max(b / (4.0 - 3.0 * b), 0.12);
				float3 want = sqrt(dyn) * float3(1.0, 0.86, 0.72);
				color.rgb *= min(max(want / have, 1.0), 12.0);
			}
		}
#endif
		float fogValue = SHADE_FOG_VALUE;
#ifdef MCOPT_GI
		return soColor(float4(shadeVanillaOut(mix(color.rgb, fogColor.rgb, float3(fogValue * fogColor.a)), sl), color.a));
#else
		return float4(shadeVanillaOut(mix(color.rgb, fogColor.rgb, float3(fogValue * fogColor.a)), sl), color.a);
#endif
	}
#ifdef MCOPT_GI
	if (shadeDev(sf, SHADE_DEV_FLAT_LIGHT)) return soColor(float4(shadeVanillaOut(color.rgb, sl), color.a));
#else
	if (shadeDev(sf, SHADE_DEV_FLAT_LIGHT)) return float4(shadeVanillaOut(color.rgb, sl), color.a);
#endif
	float ex = shadeExposure(sf, sg);
	int debug = sf.flags.w;
	bool foliage = SO_CUTOUT_PASS && !thin && !nonFoliageCutout; // cutout leaves/vines/plants (excludes grass_block_side_overlay, ladders, etc.)
#ifndef SHADE_WATER
	bool waterFull = false;
#endif
#ifdef SHADE_LEAN_OW
	const bool endLit = false, netherLit = false;
#elif defined(SHADE_LEAN_NETHER)
	const bool endLit = false, netherLit = true;
#else
	bool endLit = sf.flags.x == SHADE_DIM_END, netherLit = sf.flags.x == SHADE_DIM_NETHER;
#endif
#ifdef SHADE_SHADOW_PIXEL
	// Check the geometric normal before lighting's broad 0.9 axis snap can admit slopes.
	// Keep foliage filtered throughout a sway. Rooted plants can tilt without a leaf's swayA mark.
	bool pixelLocked = sf.horizon[0].w > 0.0 && !thin && !foliage
		&& all(n == round(n)) && all(abs(nf - float3(n)) < 0.002);
	float3 shadowPos = pixelLocked ? shadeShadowCenter(p, n, sf) : p;
#endif
	half shadowSky = endLit ? half(1.0) : skyLight;
	float alpha = color.a;
#ifdef SHADE_OWN_TRANSLUCENT
	half3 tint = half3(vertexColor.rgb);
	bool water = n.y > 0.5h && max3(tint.r, tint.g, tint.b) - min3(tint.r, tint.g, tint.b) > 0.08h && !SHADE_CAMERA_UNDERWATER(sf)
		&& !shadeDev(sf, SHADE_DEV_NO_WATER);
#ifdef SHADE_WATER
	if (waterSprite == 0) water = false;
#endif
#else
	bool water = false;
#endif
	// (2026-12-09, the sun's road on water under a roof) the sky light at or below which the shadow map is not asked and the sun is taken
	// to reach. 0.3 for the terrain, whose sun is weighted by a gate that is 0 there (shadeLit2). The water's glint is weighted by the
	// sky's curve instead (water.metal: 8 % at sky light 4, 2 % at 1), and the sun's disc mirrored is bright enough for 2 % of it to
	// read as white: 11 to 14 blocks in under a roof, looking down, the road was drawn on the water with the sun behind the roof.
	// The water asks the map wherever it has any sky light; with none nothing changes (the glint is 0 there, and so is the lookup's
	// cost in a cave). sf.ambientGround.w: mcopt.shade.water.lowSkyShadow (1; 0 = before)
	half shadowSkyMin = waterFull && sf.ambientGround.w > 0.5 ? half(0.0) : half(0.3);
#if defined(SHADE_OWN_TRANSLUCENT) && defined(SHADE_WATER) && (defined(SHADE_WP_COLD) || defined(SHADE_OWN_COLD_OTHER))
	half shadow = half(1.0);
	if (waterFull) {
#ifndef SHADE_PRICE_NOWSHADOW
		shadow = (skyLight <= shadowSkyMin && !endLit) || netherLit ? half(1.0)
#ifdef SHADE_SHADOW_PIXEL
			: pixelLocked ? shadeShadow(shadowMap, shadowCompare, sf, shadowPos, n, false, true)
#endif
#ifdef SHADE_WOFF_WSHADOW
			: shadeShadow(shadowMap, shadowCompare, sf, p, n, false);
#elif defined(SHADE_WFAR_SHADOW)
			: (n.y > 0.5h && sl.waterShadow.x > 0.0 ? (SHADE_FAR_NOSHADOW ? shadeWaterShadowFar(shadowMap, shadowCompare, sf, p, n)
				: shadeShadowSoft(shadowMap, shadowCompare, sf, p, n, sl.waterShadow.x * (1.0 - shadeWaterFarT(wp, length(p))), in.fragCoord.xy, sl.waterShadow.z))
			                                        : shadeShadow(shadowMap, shadowCompare, sf, p, n, false));
#else
			: (n.y > 0.5h && sl.waterShadow.x > 0.0 ? shadeShadowSoft(shadowMap, shadowCompare, sf, p, n, sl.waterShadow.x, in.fragCoord.xy, sl.waterShadow.z)
			                                        : shadeShadow(shadowMap, shadowCompare, sf, p, n, false));
#endif
#endif
#ifdef MCOPT_HDR
		if (!dims && skyLight > shadowSkyMin && shadow > 0.0h) shadow *= half(shadeCloudShadow(p, sl, sr.cloudShadow));
#endif
	}
#else
	half3 albedo = shadeToLinear(half3(texel.rgb) * half3(vertexColor.rgb));
	if (debug == 3) albedo = half3(0.45h);
#ifdef SHADE_PRICE_NOWSHADOW
	half shadow = (skyLight <= 0.3h && !endLit) || netherLit || waterFull ? half(1.0)
#else
	half shadow = (skyLight <= shadowSkyMin && !endLit) || netherLit ? half(1.0)
#endif
#ifdef SHADE_SHADOW_PIXEL
		// Bypass both the rotating water disc and the far-water linear tap.
		: waterFull && pixelLocked ? shadeShadow(shadowMap, shadowCompare, sf, shadowPos, n, false, true)
#endif
		// M3.4 (mcopt.shade.waterShadowSoft, ShadeLook.waterShadow.x, read every frame): up-facing water gets a soft-edged shadow
#ifdef SHADE_WOFF_WSHADOW
		: waterFull ? shadeShadow(shadowMap, shadowCompare, sf, p, n, false) // (1.2.9: Water shadow blur 0, the soft one compiled out)
#elif defined(SHADE_WFAR_SHADOW)
		// (1.2.9 far water) the far draw: one tap; the near draw's soft radius fades to 0 toward D
		: waterFull ? (n.y > 0.5h && sl.waterShadow.x > 0.0 ? (SHADE_FAR_NOSHADOW ? shadeWaterShadowFar(shadowMap, shadowCompare, sf, p, n)
			: shadeShadowSoft(shadowMap, shadowCompare, sf, p, n, sl.waterShadow.x * (1.0 - shadeWaterFarT(wp, length(p))), in.fragCoord.xy, sl.waterShadow.z))
		                                                    : shadeShadow(shadowMap, shadowCompare, sf, p, n, false))
#else
		: waterFull ? (n.y > 0.5h && sl.waterShadow.x > 0.0 ? shadeShadowSoft(shadowMap, shadowCompare, sf, p, n, sl.waterShadow.x, in.fragCoord.xy, sl.waterShadow.z)
		                                                    : shadeShadow(shadowMap, shadowCompare, sf, p, n, false))
#endif
		: shadeShadow2(shadowMap, shadowCompare, sf, sl, SO_SHADOW_POS, n, thin || foliage, foliage, in.fragCoord.xy, shadowSky SHADE_PIXEL_ARG);
#ifdef MCOPT_HDR
	// M3: the volumetric clouds' shadows (shade_clouds.metal; 1 when they are off); overworld only (only where the sun or moon
	// still reaches: a pixel already in terrain shadow needs no cloud-map fetch)
	if (!dims && skyLight > shadowSkyMin && shadow > 0.0h) shadow *= half(shadeCloudShadow(p, sl, sr.cloudShadow));
#endif
#ifdef MCOPT_GI
	// (the refraction preview) under still water, the author's shadow where the refracted sun puts it (SO_REFRACT_SUN above)
	float underwater = 0.0;
	if (SO_REFRACT_SUN && !dims && skyLight > 0.3h && !netherLit && sf.lightDirWorld.y > 0.0) {
		underwater = soUnderwater(p, n, waterColumns, columnsOrigin, sf);
		if (underwater > 0.0) {
			float3 l = sf.lightDirWorld.xyz, lw = soRefractedSun(l);
			// (pixel lock) the receiver is snapped first and shifted after: the shift is the same across a flat floor, so
			// each floor texel keeps one lookup and the cells stay on its texels as the sun moves
			float3 pSun = SO_SHADOW_POS + lw * (underwater / max(lw.y, 1e-3)) - l * (underwater / max(l.y, 1e-3));
			shadow = shadeShadow2(shadowMap, shadowCompare, sf, sl, pSun, n, thin || foliage, foliage, in.fragCoord.xy, shadowSky SHADE_PIXEL_ARG);
#ifdef MCOPT_HDR
			if (shadow > 0.0h) shadow *= half(shadeCloudShadow(pSun, sl, sr.cloudShadow));
#endif
		}
	}
#endif
#if defined(MCOPT_HDR) && defined(SHADE_PBR) && defined(SHADE_POM) && !defined(SHADE_OWN_TRANSLUCENT)
	shadow *= half(pomShadow); // (the height field's own shadow)
#endif
	// labPBR: derivatives are captured before discard; shadows continue to use the geometric normal.
	half3 materialN = n;
	float4 materialS = float4(0.0);
	float materialAo = 1.0;
#if defined(MCOPT_HDR) && defined(SHADE_PBR)
	bool pbr = any(abs(sl.user3.yzw) > 0.0) && !waterFull && !water;
	if (pbr) {
		if (abs(sl.user3.y) > 0.0) {
			float4 nm = (g.UseRgss == 1 && sl.pbr2.w < 0.5) ? soSampleRgss(sr.pbrNormal, atlasSampler, uv, pixelSize, du, dv)
			    : soSampleNearestG(sr.pbrNormal, atlasSampler, uv, pixelSize, du, dv, sqrt(du*du+dv*dv));
			float2 xy = nm.rg * 2.0 - 1.0;
			// Make the canonical flat 128,128 exactly neutral.
			if (all(abs(nm.rg - 128.0/255.0) < 0.001)) xy = float2(0.0);
			if (sl.user3.y < 0.0) xy.y = -xy.y;
			xy *= abs(sl.user3.y);
			float3 nn = normalize(float3(xy, sqrt(max(1.0-dot(xy,xy), 0.001))));
			float det = pbrDu.x*pbrDv.y - pbrDu.y*pbrDv.x;
			float3 T = (dpx*pbrDv.y - dpy*pbrDu.y) * sign(det);
			float3 B = (dpy*pbrDu.x - dpx*pbrDv.x) * sign(det);
			T -= float3(n)*dot(T,float3(n)); B -= float3(n)*dot(B,float3(n));
			if (dot(T,T)>1e-20 && dot(B,B)>1e-20)
				materialN = half3(normalize(normalize(T)*nn.x + normalize(B)*nn.y + float3(n)*nn.z));
			materialAo = mix(1.0, nm.b, min(abs(sl.user3.y),1.0));
		}
		if (sl.user3.z > 0.0 || sl.user3.w > 0.0 || sl.pbr2.y > 0.0 || sl.pbr2.z > 0.0)
			materialS = (g.UseRgss == 1 && sl.pbr2.w < 0.5) ? soSampleRgss(sr.pbrSpecular, atlasSampler, uv, pixelSize, du, dv)
			    : soSampleNearestG(sr.pbrSpecular, atlasSampler, uv, pixelSize, du, dv, sqrt(du*du+dv*dv));
	}
#endif
#if defined(SHADE_DL_OCC) && !defined(SHADE_OWN_TRANSLUCENT)
	// (realistic, mcopt.shade.edges) soft block edges: the shading normal turns round the outside edges of full blocks
	if (sl.occOrigin.w != 0 && !thin && !foliage && !water
#ifdef SHADE_WATER
	    && !waterFull
#endif
	    ) materialN = shadeEdgeNormal(p, n, materialN, dpx, dpy, dlOcc, sf, sl);
#endif
#endif
#if defined(MCOPT_GI) && defined(SHADE_OWN_TRANSLUCENT)
	// mcopt.shade.ptgi.test.translucents: the traced light a translucent surface receives here, from the light volume half a
	// block in front of it (the centre of the open cell it faces), for the face's own direction. The volume holds its own
	// corner in the near scene (sl.giScene: the scene's corner relative to the camera). With mcopt.shade.ptgi.test.paneLight
	// alone, a glass pane's faces only (giTranslucentFaceLight).
	float4 traced = 0.0;
	if (translucentGiEnabled && !dims && !SHADE_CAMERA_UNDERWATER(sf) && debug == 0 && !thin && sl.giControl.z > 0.5 &&
	    shadeFeature(sl, SHADE_FEATURE_LIGHT_V2)) {
		traced = giTranslucentFaceLight(translucentGi, sl.giScene.xyz, p, float3(n));
		if (traced.w > 0.0 && giGlassFace(translucentGi, sl.giScene.xyz, p, float3(n))) traced.w += 2.0;
	}
#endif
#ifdef SO_GI_RECEIVER
	SoGiReceiver guide = {};
	float weight = 0.0;
	// (crossed plants: traced with giControl.y bit 3, else a guide of their own for mcopt.shade.ptgi.test.plantGround)
	if (SO_GI && sl.giControl.z > 0.5 && (!dims || netherLit || endLit) &&
		(!thin || SO_CUTOUT_PASS) && debug == 0 &&
		shadeFeature(sl, SHADE_FEATURE_LIGHT_V2)) {
		float3 local = p - sl.giScene.xyz;
		float3 edge = min(local, sl.giScene.w - local);
		float inside = min3(edge.x, edge.y, edge.z);
        weight = smoothstep(1.0, 3.0, inside);
		if (SO_FAR_RANGE) {
			// Where the distant trace can take over, the near receiver keeps full coverage up to the face and the
			// distant one starts there; elsewhere (caves, under water, no distant terrain) the near ramp stays.
			bool distant = !thin && (uint(sl.giControl.y) & 2u) != 0u && !SHADE_CAMERA_UNDERWATER(sf) && !dims &&
				float(skyLight) > .3 && n.y >= 0.0h;
			guide.far = distant && inside < 0;
			if (distant) weight = 1.0;
		} else
		if (!thin && (uint(sl.giControl.y) & 2u) != 0u && !SHADE_CAMERA_UNDERWATER(sf) && !dims && inside < 0 &&
			float(skyLight) > .3 && n.y >= 0.0h) {
			guide.far = true;
            weight = smoothstep(0.0, 3.0, -inside);
		}
	}
#endif
	float3 radiance;
#ifdef SHADE_WATER
	if (waterFull) {
		half3 up = half3(0.0h, 1.0h, 0.0h);
		ShadeWaterIn wi;
		wi.p = p;
		wi.nFace = float3(n);
		wi.footprint = waterFootprint;
		// (2.0.1 opt) only compute shadeWaterFlowDir on flowing top faces (saves 2x2 determinant + length + div on every still water pixel)
		wi.flowDir = waterSprite == 2 && n.y > 0.5h ? shadeWaterFlowDir(dpx, dpy, pbrDu, pbrDv) : float2(0.0);
		wi.pixel = in.fragCoord.xy;
		wi.depth = in.fragCoord.z;
		wi.tint = tint;
		wi.sky = skyLight;
		wi.shadow = shadow;
		{
			float b = float(blockLight), s = saturate(float(skyLight) * 2.0), c = 1.0 - s * s;
			wi.cave = half4(half(smoothstep(0.3, 0.8, b) * sl.waterShadow.w), half(c * sl.eye.z), half(saturate(c * sl.eye.y)), half(sl.bloom.w));
		}
#if !defined(SHADE_LEAN_OW) && !defined(SHADE_LEAN_NETHER)
		if (endLit) {
			// The End has no vanilla skylight. Its sky is visible to the water, while shadeLit2 only supplies
			// the block light and minimum here. The shadowed key and ambient are added separately below.
			wi.sky = 1.0h;
			wi.cave.yz = half2(0.0h);
			skyLight = 0.0h;
		}
#endif
		wi.dxz = float4(dpx.xz, dpy.xz);
		wi.detail = float4(0.0);
#ifdef SHADE_WATER_WAKE
		wi.wake = float3(0.0);
		if (n.y > 0.5h && wp.state.w > 0.5) wi.wake = shadeWaterWakeIn(wi, wp, waterWake);
#endif
#ifdef SHADE_WATER_DETAIL
#ifndef SHADE_PRICE_NODETAIL
		if (!SHADE_FAR_NODETAIL && !SHADE_WDEV_IS(sf, SHADE_WDEV_NO_DETAIL) && (n.y > 0.5h || (n.y < -0.5h && SHADE_CAMERA_UNDERWATER(sf))) && wp.state.w > 0.5) wi.detail = shadeWaterDetailIn(wi, sf, wp, waterDetail);
#endif
#endif
#ifdef SHADE_WATER_SWELL
		wi.swell = float4(0.0);
		float swellOpen = 0.0;
		if (n.y > 0.5h && waterSprite == 1 && wp.swell.x > 0.0 && !SHADE_CAMERA_UNDERWATER(sf)) {
#ifdef MCOPT_HDR
			swellOpen = shadeWaterOpen(p, sf, wp, sr.waterOpen);
#else
			swellOpen = 1.0;
#endif
			float amp = wp.swell.x * (1.0 + 0.8 * wp.state.z) * (1.0 + 0.6 * sf.weather.y) * swellOpen;
#ifndef SHADE_PRICE_NOSWELL
			if (amp > 0.0) {
#if defined(MCOPT_HDR) && defined(SHADE_WATER_SWELL_BAKED)
				// (2.0.1 opt) baked swell only: strips dead SHADE_COLD shadeWaterSwell call from waterFull
				if (wp.far.w > 0.5) wi.swell = shadeWaterSwellSample(shadeWaterXZ(p.xz, sf), wi.dxz, amp, sr.waterSwell);
#elif defined(MCOPT_HDR)
				wi.swell = wp.far.w > 0.5 ? shadeWaterSwellSample(shadeWaterXZ(p.xz, sf), wi.dxz, amp, sr.waterSwell)
				                          : shadeWaterSwell(shadeWaterXZ(p.xz, sf), shadeWaterTime(sf), wi.dxz, amp);
#else
				wi.swell = shadeWaterSwell(shadeWaterXZ(p.xz, sf), shadeWaterTime(sf), wi.dxz, amp);
#endif
			}
#endif
		}
#endif
		// (2.0.1 opt) shadeWaterBelow never reads wi.lit: skip shadeLit2 + dynlights when looking up from underwater!
		// The water's shadeLit2 is inlined at this call alone. shadeLit2 has several callers in this shader, so the compiler
		// keeps it as one out-of-line function, and entering and leaving that call cost a water pixel more than the lighting
		// itself (as soOreEffects found). Inlined: a lake 30.2 ms instead of 34.3, a sea view 34.2 instead of 38.6 (M1 Max,
		// 3840x2036 at TAAU 0.8, noon, frame interval, in-run A/B with -Dmcopt.shade.leanDev=SHADE_PRICE_LITCALL, which
		// restores the call). The picture is the same within frame noise. The statement attribute leaves the other callers
		// as they were.
#ifdef SHADE_PRICE_LITCALL
#define SHADE_WATER_LIT_INLINE
#else
#define SHADE_WATER_LIT_INLINE [[clang::always_inline]]
#endif
		// Water applies its own rippled shadeFantasyRim inside water.metal, so omit p here to avoid double-applying it.
		bool underBelow = SHADE_CAMERA_UNDERWATER(sf) && n.y < -0.5h;
#ifdef SHADE_COLOR_LIGHT
		half weak = shadeCaveWeakBlend(skyLight, in.shadeColor.a, sl);
#else
		const half weak = 0.0h;
#endif
#if defined(MCOPT_GI) && defined(SHADE_OWN_TRANSLUCENT)
		// mcopt.shade.ptgi.test.translucents: the water's lit colour takes the volume's light above the surface in place of
		// the raster's sky, fill and block light, as a white receiver facing up would.
		float3 waterReplaced = 0.0;
		float4 waterTraced = 0.0;
		if (translucentGiEnabled && !underBelow && traced.w > 0.0 && giTranslucentAll(translucentGi)) {
			waterTraced = giTranslucentLight(translucentGi, sl.giScene.xyz, p + float3(0.0, 0.5, 0.0), float3(0.0, 1.0, 0.0));
		}
		SHADE_WATER_LIT_INLINE wi.lit = underBelow ? float3(0.0) : shadeLit2(half3(1.0h), up, skyLight, blockLight, shadow, false, false, sf, sl, 1.0, float3(0.0), weak, false, 0.0h,
		                                              waterTraced.w > 0.0 ? &waterReplaced : nullptr, sl.giControl.w > 0.5);
#else
		SHADE_WATER_LIT_INLINE wi.lit = underBelow ? float3(0.0) : shadeLit2(half3(1.0h), up, skyLight, blockLight, shadow, false, false, sf, sl, 1.0, float3(0.0), weak);
#endif
#if !defined(SHADE_LEAN_OW) && !defined(SHADE_LEAN_NETHER)
		if (endLit && !underBelow) wi.lit += shadeLitDimsExtra(half3(1.0h), up, shadow, false, false, p, sf, sl);
#endif
#ifdef SHADE_COLOR_LIGHT
		if (!underBelow) {
			float3 colored = sf.ambientBlock.xyz * float3(in.shadeColor.rgb);
			if (weak > 0.0h) colored *= float(1.0h - weak);
			wi.lit = max(wi.lit + colored, 0.0);
#if defined(MCOPT_GI) && defined(SHADE_OWN_TRANSLUCENT)
			if (waterTraced.w > 0.0 && sl.giControl.w > 0.5) waterReplaced += colored;
#endif
		}
#endif
#if defined(MCOPT_GI) && defined(SHADE_OWN_TRANSLUCENT)
		if (waterTraced.w > 0.0) wi.lit = max(wi.lit + waterTraced.w * (waterTraced.rgb - waterReplaced), 0.0);
#endif
#ifdef SHADE_WATER_DYNLIGHT
		// Top faces share shadeWaterAbove's finished wave normal, including rain and swell.
		wi.lights = &dl;
		wi.lightVis = dlVis;
		wi.blockLight = blockLight;
		wi.lightMask = n.y > 0.5h ? shadeDlMask(dl, p) : uint2(0u);
		if (!underBelow && n.y <= 0.5h && dl.info.x > 0u)
			wi.lit += sf.ambientBlock.xyz * shadeDynamicLightsVol(dl, dlIrr, dlDir, p, float3(n), false, blockLight);
#endif
		wi.exposure = ex;
#ifdef MCOPT_HDR
#ifdef SHADE_SSR_PREV
		// last frame's finished HDR world (ShadeLook.ssr.x: it was written): SSR colour, rendered sky in the reflections
		wi.prevExposure = sl.ssr.x > 0.5 ? sg.exposure.z : 0.0;
		wi.look = &sl;
#else
		wi.prevExposure = 0.0;
		wi.look = nullptr;
#endif
		wi.res = &sr;
		wi.fog = SHADE_CAMERA_UNDERWATER(sf) ? shadeLdrToHdr(sf.fogColor.rgb, sl) / max(ex, 1e-6) : float3(0.0); // only read from below
		texture2d<half> prevScene = sr.prevScene;
#else
		wi.prevExposure = 0.0;
		wi.look = nullptr;
		wi.res = nullptr;
		wi.fog = SHADE_CAMERA_UNDERWATER(sf) ? shadeWaterDisplayRadiance(half3(sf.fogColor.rgb), ex) : float3(0.0);
		texture2d<half> prevScene = sceneCopy;
#endif
#ifdef MCOPT_GI
		radiance = shadeWaterSurface(wi, sf, wp, skyLut, skyLutSmplr, sceneCopy, depthCopy, prevScene, waterWaves, waterCoarse, waterGi, waterReflect, waterRefract SHADE_RH_ARGS SHADE_MIRROR_ARGS);
#else
		radiance = shadeWaterSurface(wi, sf, wp, skyLut, skyLutSmplr, sceneCopy, depthCopy, prevScene, waterWaves, waterCoarse SHADE_RH_ARGS SHADE_MIRROR_ARGS);
#endif
#if defined(SHADE_WAVE_BAKE) && !defined(SHADE_LEAN_NOFALLS)
		// (FT2.11) and its white water over the result, lit like the shore's foam (wi.lit is live to the water's end anyway)
		if (shadeWaterIsFall(float(n.y), sl.bloom.w, wp)) radiance = mix(radiance, wi.lit * 0.55, shadeWaterFallFoam(p, float3(n), waterFootprint, sl.bloom.w, sf));
#endif
		alpha = 1.0; // the water composited what is behind it from the scene copy
		if (debug == 7) radiance = float3(saturate(wi.footprint * 4.0), float(waterSprite == 2), saturate(length(p) / 128.0)) / max(ex, 1e-3);
#ifdef SHADE_WATER_SWELL
		// (2026-11-02, mcopt.shade.debug=9) the swell: r its open-water share, g its resolved slope (0.1 = 1), b the faded trains' roughness
		if (debug == 9) radiance = float3(swellOpen, saturate(length(wi.swell.xy) * 10.0), saturate(sqrt(wi.swell.w) * 20.0)) / max(ex, 1e-3);
#endif
	} else
#endif
#if defined(SHADE_OWN_TRANSLUCENT) && (defined(SHADE_PRICE_NONW) || defined(SHADE_PRICE_NOM1))
	// (1.2.9 pricing, -Dmcopt.shade.leanDev=SHADE_PRICE_NONW / _NOM1: what the translucent stage's code for glass and ice (NONW) or
	// M1's water stand-in (NOM1) costs the water's pixels; the image of those blocks is wrong in that variant)
	if (true) {
		radiance = float3(albedo) * 0.5;
#ifndef SHADE_PRICE_NOM1
		if (water) radiance = shadeWater(float3(1.0), tint, shadeLumaH(half3(texel.rgb)), alpha, p, skyLight, shadow, skyLut, skyLutSmplr, sf).rgb;
#endif
#ifndef SHADE_PRICE_NONW
		if (!water) radiance = shadeLit2(albedo, materialN, skyLight, blockLight, shadow, thin, foliage, sf, sl, shadeLook2Near(p, sl), p);
#endif
	} else
#endif
#if defined(SHADE_OWN_TRANSLUCENT) && defined(SHADE_WATER) && (defined(SHADE_WP_COLD) || defined(SHADE_OWN_COLD_OTHER))
	{
	radiance = shadeOwnOtherFull(alpha, shadow, water, p, n, vertexColor, skyLight, blockLight, shadowSky SHADE_PIXEL_ARG, thin, foliage, dims, endLit, netherLit,
		dpx, dpy, uv, pixelSize, du, dv, pbrDu, pbrDv, g.UseRgss, debug, ex, in.fragCoord.xy,
#ifdef SHADE_COLOR_LIGHT
		in.shadeColor,
#else
		half4(0.0h),
#endif
		atlas, atlasSampler, shadowMap, shadowCompare, sf, sl, sg, skyLut, skyLutSmplr
#ifdef SHADE_DYNLIGHT
		, dl, dlIrr, dlDir
#endif
#ifdef MCOPT_HDR
		, sr
#endif
#ifdef MCOPT_GI
		, sceneCopy, depthCopy, wp, waterCoarse, traced);
#else
		, sceneCopy, depthCopy, wp, waterCoarse);
#endif
	}
#else
	{
	float3 oreFx = float3(0.0, 0.0, 1.0);
#if defined(MCOPT_HDR) && !defined(SHADE_OWN_TRANSLUCENT)
	float oreDistSq = dot(p, p);
	if (!SO_CUTOUT && !thin && debug == 0 && (sl.gradeOutInv[0].w > 0.0 || sl.gradeOutInv[1].w > 0.0)) {
		float maxRangeSq = sl.gradeOutInv[1].w > 0.0 ? 64.0 * 64.0 : sl.gradeOutInv[2].w * sl.gradeOutInv[2].w;
		if (oreDistSq < maxRangeSq) {
			uint maskW = sr.oreMask.get_width();
			if (maskW > 1u) {
				float2 atlasSize = float2(t.TextureSize);
				float invCell = float(maskW) / atlasSize.x;
				uint2 cell = uint2(clamp(uv, 0.0, 0.999999) * (atlasSize * invCell));
				float4 rawEntry = sr.oreMask.read(cell);
				if (rawEntry.x > 0.0) {
					uint cellSize = max(uint(round(atlasSize.x / float(maskW))), 1u);
					float2 atlasPixel = clamp(uv * atlasSize, 0.0, atlasSize - 1e-3);
					uint4 entry = uint4(round(rawEntry * 255.0));
					bool lit = blockLight > 0.0h || (!dims && skyLight > 0.0h && shadow > 0.0h);
#ifdef SHADE_DYNLIGHT
					lit |= dl.info.x > 0u;
#endif
					oreFx = soOreEffects(atlasPixel, cell, cellSize, entry, pbrDu, pbrDv, atlasSize, p, oreDistSq, lit, float3(n), sf, sl, sr.oreMask);
				}
			}
		}
	}
#endif
	radiance = shadeOwnOther(alpha, water, p, n, materialN, materialS, materialAo,
#if defined(MCOPT_HDR) && defined(SHADE_PBR)
		pbr,
#else
		false,
#endif
		texel, albedo, half3(vertexColor.rgb),
		oreFx, skyLight, blockLight, shadow SHADE_PIXEL_ARG, thin, foliage, dims, netherLit, dpx, dpy, uv, debug, ex, in.fragCoord.xy,
#ifdef SHADE_COLOR_LIGHT
		in.shadeColor,
#else
		half4(0.0h),
#endif
		atlas, atlasSampler, sf, sl, sg, skyLut, skyLutSmplr
#ifdef SHADE_DYNLIGHT
		, dl, dlIrr, dlDir
#endif
#ifdef MCOPT_HDR
		, sr
#endif
#if defined(SHADE_UW_CAUSTICS) && !defined(SHADE_OWN_TRANSLUCENT)
		, wph
#endif
#ifdef SHADE_WATER
		, sceneCopy, depthCopy, wp, waterCoarse
#endif
#ifdef SO_GI_RECEIVER
		, weight > 0.0 ? &guide : nullptr
#endif
#if defined(MCOPT_GI) && defined(SHADE_OWN_TRANSLUCENT)
		, traced
#endif
		);
#ifdef SHADE_DH_DIAG
	if (shadeDh(sl, SHADE_DH_ALBEDO | SHADE_DH_SKY | SHADE_DH_RANGE)) {
		// Match the sRGB that DH's RGBA8 copy decodes into the HDR target. Preserve leaf motion tags.
		float3 probe = shadeDh(sl, SHADE_DH_ALBEDO) ? shadeLinearToSrgbExact(radiance) : shadeDhProbe(sl, skyLight, p);
		float4 result = float4(shadeVanillaOut(probe, sl), swayA > 0.0 ? 2.0 + swayA : alpha);
#ifdef MCOPT_GI
		return soColor(result);
#else
		return result;
#endif
	}
#endif
#if defined(MCOPT_HDR) && defined(SHADE_COLOR_LIGHT) && !defined(SHADE_OWN_TRANSLUCENT)
	if (!water && debug == 0 && cl.ore.w > 0.0 && oreDistSq < SHADE_CL_ORE_FAR_SQ) {
		// Sample just off the receiving face into the adjacent open voxel so walls never leak behind solid stone. (The distance
		// test only spares the far terrain the call: the light's own fade, a cylinder around the eye, is what ends it.)
		radiance += float3(albedo) * shadeOreLightAt(cl, oreVolume, int3(sf.cameraBlock.xyz), sf.cameraFract.xyz, p + float3(n) * 0.45, skyLight);
	}
#endif
	}
#endif
#if defined(MCOPT_GI) && defined(SHADE_WATER) && defined(MCOPT_HDR)
	// The traced glass mirror over stained glass (the reflections preview), whether or not Glossy glass is on. Where it
	// covers the fragment it takes the place of the Glossy glass path, which shadeOwnOther skips in this variant; elsewhere
	// (ice, slime, honey, or glass the trace missed) that path runs here as it would have there, and along a traced region's
	// edge the two are mixed by soGlassShare.
	if (glassReflectEnabled && !waterFull && !water && !thin) {
		float3 traced = radiance;
		float tracedAlpha = alpha;
		float share = soGlassShare(soGlassTraced(traced, tracedAlpha, p, n, in.fragCoord.xy, sf, sceneCopy, glassReflect, glassInfo,
		                                         min(float(uint(sl.giControl.y) >> 5u) * 0.01, 1.0)));
#ifdef SHADE_GLOSSY
		if (share < 1.0 && !shadeDev(sf, SHADE_DEV_NO_WATER)) {
#ifdef SHADE_SSR_PREV
			float prevEx = sl.ssr.x > 0.5 ? sg.exposure.z : 0.0;
#else
			float prevEx = 0.0;
#endif
			float4 gl = shadeGlossy(radiance, alpha, p, float3(n), in.fragCoord.xy, skyLight, shadow, ex, prevEx, sf, &sl, &sr, wp,
			                        skyLut, skyLutSmplr, sceneCopy, depthCopy, sr.prevScene, waterCoarse);
			radiance = gl.rgb;
			alpha = gl.a;
		}
#endif
		if (share > 0.0) soGlassMix(radiance, alpha, traced, tracedAlpha, share);
	}
#endif
#ifdef SO_GI_RECEIVER
	float airTransmission = 1.0;
#endif
	float fogValue = (SO_LEAN && sf.fogColor.a <= 0.0 && sl.fogMisc.z <= 0.0) ? 0.0 : SHADE_FOG_VALUE;
#undef SHADE_FOG_VALUE
#ifndef SHADE_DH_DIAG
	const bool beforeFog = false;
#else
	bool beforeFog = shadeDh(sl, SHADE_DH_LIT);
	if (beforeFog) fogValue = 0.0; // shadeFinish2 and the GI transmission
	if (shadeDh(sl, SHADE_DH_FOG)) {
		radiance = 0.0; // measure in-scatter over black, including height haze in shadeFinalScene
#ifdef SO_GI_RECEIVER
		weight = 0.0; // no traced light added back over black
#endif
	}
#endif
#ifdef SHADE_PRICE_NOWFOG
	if (!beforeFog && !dims && !waterFull) {
#else
	if (!beforeFog && !dims && !(waterFull && SHADE_WDEV_IS(sf, SHADE_WDEV_NO_FOG))) { // Nether/End: the final pass fogs
#endif
#ifdef MCOPT_HDR
#ifdef MCOPT_GI
		radiance = shadeFogAir2(radiance, p, fogValue, 1.0 - float(fade), skyLut, skyLutSmplr, sf, sl, &sr, SO_LEAN
#ifdef SO_GI_RECEIVER
			, weight > 0.0 ? &airTransmission : nullptr
#endif
			);
#else
		radiance = shadeFogAir2(radiance, p, fogValue, 1.0 - float(fade), skyLut, skyLutSmplr, sf, sl, &sr, SO_LEAN);
#endif
#else
		radiance = shadeFogAir2(radiance, p, fogValue, 1.0 - float(fade), skyLut, skyLutSmplr, sf, sl, nullptr, SO_LEAN);
#endif
#ifndef SHADE_OWN_TRANSLUCENT
		radiance = shadeRainbowFog(radiance, p, sf, sl);
#endif
	}
	// At the last chunk the ray through shallow water can leave the mesh before it reaches
	// the bed. Use DH's complete surface there. Remove its height haze since this fragment
	// writes world depth and the final pass will apply it again.
#if defined(SHADE_WATER) && defined(SHADE_OWN_TRANSLUCENT) && defined(MCOPT_HDR)
	if (shadeDh(sl, SHADE_DH_SHORE) && waterFull && !dims && n.y > 0.5h && sf.flags.y == 0 && sl.waterShadow.y > 0.5 && debug == 0) {
		uint2 px = uint2(in.fragCoord.xy);
		if (depthCopy.read(px) == 0.0) {
			half4 lod = sceneCopy.read(px);
			if (lod.a < 0.0h) {
				float3 far = float3(lod.rgb) / max(ex, 1e-6);
				if (shadeFeature(sl, SHADE_FEATURE_HAZE) && sf.fogColor.a < 0.5) {
					float3 T;
					float3 S = shadeHazeInscatter(p, sf, sl, 1.0, T);
					far = max(far - S, 0.0) / max(T, 0.01);
				}
				// DH's own water lies on this same surface and is taken whole. A surface behind it is the bed or an underwater
				// wall: it shows through as much water as a bed of the near mesh would (shadeWaterAbove's path), or it stood
				// dry and sharp in the water's place. In mode 2 the alpha is -1 / distance, never nearer than 16 blocks. The
				// slack is half a step of that code and the two meshes' surface heights. Mode 1 has no distance.
				float3 keep = float3(1.0);
				if (sl.waterShadow.y > 1.5) {
					float d = length(p), down = abs(p.y) / max(d, 1e-3);
					float slack = d * sqrt(d) / 508.0 + 0.15 / max(down, 0.15 / max(d, 0.15));
					float path = max(-1.0 / min(float(lod.a), -1e-5) - max(d, 16.0) - slack, 0.0);
					keep = float3(exp(-shadeWaterExtinction(tint, &sl) * half(min(path * (1.0 + down), 512.0))));
				}
				radiance = mix(radiance, far, keep);
			}
		}
	}
#endif
	float3 rgb = shadeFinish2(radiance, fogValue, sf, sl, ex);
	if (shadeDh(sl, SHADE_DH_COVERAGE) && waterFull) rgb = shadeVanillaOut(float3(0.0, 0.95, 0.0), sl);
	if (shadeDh(sl, SHADE_DH_FACES)) rgb = shadeVanillaOut(float3(thin ? 0.95 : 0.2, n.y > 0.5h || thin ? 0.8 : 0.05, 0.05), sl);
	if (debug == 2) rgb = shadeVanillaOut(float3(n) * 0.5 + 0.5, sl);
	if (debug == 1) {
		float d = length(p);
		float3 tint1 = sf.flags.z == 0 ? float3(1.0, 0.3, 0.3) : d < sf.cascadeSplits.x ? float3(0.4, 1.0, 0.4) : d < sf.cascadeSplits.y ? float3(0.4, 0.6, 1.0) : float3(1.0);
		rgb = shadeVanillaOut(tint1 * (0.25 + 0.75 * float(shadow)), sl);
	}
	// Only the winning cutout writes the tag. A waving plant owns both components of plantStep, even at extreme motion.
	float sceneAlpha = swayA > 0.0 ? 2.0 + swayA : alpha;
	if (SO_PLANT_STEP && swayA <= 0.0) {
		if (plantSway) sceneAlpha = soPlantAlpha(in.plantStep);
		else if (in.plantStep.x > 0.5h) sceneAlpha = 1.4375;
	}
#ifdef MCOPT_GI
	ShadeOwnOut out = soColor(float4(rgb, sceneAlpha));
#ifdef SO_GI_RECEIVER
	if (SO_GI && weight > 0.0 && any(guide.albedo > 0.0)) {
		float3 transmission = airTransmission * shadeFogTransmission(fogValue * sf.fogColor.a, sf);
		bool tracedPlant = (uint(sl.giControl.y) & 8u) != 0;
		half geometry = thin		? (tracedPlant ? giPackPlantGuide(float3(n)) : giPackPlantGroundGuide(weight))
						: guide.far ? giPackFarGuide(n, weight, foliage)
									: giPackGuide(n, weight, foliage);
		out.albedo = half4(half3(guide.albedo * transmission), guide.mirror ? (guide.rough > 0.0h ? giPackRoughGuide(n, weight, float(guide.rough))
		                                                                                   : giPackMirrorGuide(n, weight))
		                                                                    : geometry);
		// Material normal maps affect direct lighting. The traced surface needs its geometric
		// normal to locate the solid/air boundary of the actual block.
		out.rasterDepth = in.fragCoord.z;
		out.replaced = half4(half3(clamp(guide.replaced * (ex * transmission), -60000.0, 60000.0)),
							 guide.mirror ? guide.mirrorNormal
							 : thin		  ? (tracedPlant ? half(weight) : blockLight)
										  : half(min(guide.emissionRatio, 60000.0)));
	}
#endif
	return out;
#else
	return float4(rgb, sceneAlpha);
#endif
}
