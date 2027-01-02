// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// mcopt native shading: the water and reflections module (shader bible E14, E15 basics, E26 surface). Original code; the
// techniques are public (Schlick 1994, Walter et al. 2007 GGX, Beer-Lambert, McGuire & Mara 2014 screen-space ray
// marching, Tessendorf 2001 deep-water dispersion, caustics as the inverse Jacobian of the refracted light field).
//
// Assembled by ShadeMsl after shade_common.metal (mcopt.metal.shade.water.ShadeWater.prelude puts the SHADE_* defines in
// front) for the translucent terrain fragment; written as a self-contained include so other water renderers (far terrain,
// Distant Horizons' transparent pass) can call the same functions.
//
// UNITS AND SPACES: shade_common.metal's. Positions are camera-relative world (blocks), +y up. Colours are linear radiance
// BEFORE exposure (what shadeLit returns); the caller applies air fog and the output transform (M1: shadeFogAir +
// shadeFinish; M2 HDR: pre-exposure and the post tonemap). Depth is reversed-Z in [0, 1] (1 near, 0 = sky/clear).
//
// INPUTS (bound by mcwater.m on every shaded encoder, fragment stage):
//   texture(18) sceneCopy  the main pass's colour attachment 0, copied at the switch to translucent terrain: the opaque
//                          scene (sky, terrain, entities) without the translucents. M1: tone-mapped sRGB in RGBA8 (read
//                          back to radiance by shadeWaterSceneRadiance); M2 HDR: pre-exposed linear radiance (MCOPT_HDR or
//                          SHADE_HDR).
//   texture(19) depthCopy  the depth attachment at the same moment (Depth32Float, reversed-Z).
//   texture(20) waves      (SHADE_WAVE_BAKE) the baked wave field, RGBA16F SHADE_WAVE_BAKE_SIZE^2 mipmapped (slope xz, height, 0)
//   texture(21) coarse     the SSR march's half-size nearest depth (R32F reversed-Z), made after the copy
//   texture(22) detail     the fine waves (slope xz, height, Laplacian for Pixel only)
//   buffer(23)  ShadeWaterParams (below). state.x == 1 only after this frame's copy: otherwise callers must not read the
//                          copies (they are 1x1 dummies or last frame's).
//   prev                   (M2 HDR, optional) last frame's finished HDR world (ShadeResources.prevScene: everything incl.
//                          clouds, translucents, Distant Horizons, pre-exposed with ShadeGpu.exposure.z). Where the caller
//                          gives it (ShadeWaterIn.prevExposure > 0), SSR hits take their colour from it (reprojected with
//                          prevViewProj) and the sky reflection reads the rendered sky on screen in the reflected direction
//                          (clouds, sun disc, stars, far LODs) instead of only the atmosphere LUT.
#ifndef MCOPT_SHADE_WATER
#define MCOPT_SHADE_WATER

#ifdef MCOPT_GI
// Only a translucent pass with resolved underwater GI has a light texture.
constant bool WATER_GI_SET [[function_constant(43)]];
constant bool waterGiEnabled = is_function_constant_defined(WATER_GI_SET) && WATER_GI_SET;
// Only while the traced water mirror runs (mcopt.shade.ptgi.test.reflections, a preview): its trace-grid texture at
// texture(28) (ptgi_water_reflections.metal has the encoding). Without it this variant is the one above, code for code.
constant bool WATER_REFLECT_SET [[function_constant(44)]];
constant bool waterReflectEnabled = is_function_constant_defined(WATER_REFLECT_SET) && WATER_REFLECT_SET;
// Only while the traced refraction runs (mcopt.shade.ptgi.test.refraction): its trace-grid texture at texture(36)
// (ptgi_water_refraction.metal has the encoding). Without it this variant is the one above, code for code.
constant bool WATER_REFRACT_SET [[function_constant(63)]];
constant bool waterRefractEnabled = is_function_constant_defined(WATER_REFRACT_SET) && WATER_REFRACT_SET;
// mcopt.shade.ptgi.test.caustics: the caustics on the bottom seen through the surface follow the sun's refracted direction
// and keep the light's mean (shadeWaterCausticsGi). Without it the caustics are the author's, code for code.
constant bool WATER_CAUSTICS_SET [[function_constant(65)]];
constant bool waterCausticsEnabled = is_function_constant_defined(WATER_CAUSTICS_SET) && WATER_CAUSTICS_SET;

#endif
// (FT2.6) the live pricing / A/B switches (shade_common.metal SHADE_WDEV_IS): this module's flag defines (SHADE_WDEV_ON among them)
// come after shade_common.metal, so its test there never saw them and every variant ran as the default; defined again here
#if defined(SHADE_LEAN_ABOVE) && defined(SHADE_WDEV_ON)
#undef SHADE_WDEV_IS
#define SHADE_WDEV_IS(f, k) (shadeWdev(f) == (k))
#endif
// (pricing, 2026-11-09: -Dmcopt.shade.leanDev=SHADE_PRICE_OLD with -Dmcopt.shade.water.ssrBoth=true: candidate 7's march and no
// panorama in the dev variant, in one session with the exact march; its coarse depth is at texture(31) then)
#ifdef SHADE_PRICE_OLD
#undef SHADE_SSR_HIER
#undef SHADE_WATER_PANO
#endif
// (pricing, 2026-11-10: -Dmcopt.shade.leanDev=SHADE_PRICE_C8: candidate 8's march in the dev variant, without the small-thing test
// and with its budget of 8; SHADE_PRICE_NOTHIN / SHADE_PRICE_B8: one of the two)
#ifdef SHADE_PRICE_C8
#undef SHADE_SSRH_THIN
#undef SHADE_SSRH_BUDGET
#define SHADE_SSRH_BUDGET 8
#endif
#ifdef SHADE_PRICE_NOTHIN
#undef SHADE_SSRH_THIN
#endif
#ifdef SHADE_PRICE_B8
#undef SHADE_SSRH_BUDGET
#define SHADE_SSRH_BUDGET 8
#endif
// (1.2.9, issue #68: "fps tanks ... even with all shader settings toggled off") SHADE_WOFF_*: the water settings the player turned off
// (ShadeLean.waterOff, ShadeMsl.WOFF_*; only in the variant for the camera above water), their code compiled out. The uniforms skipped
// most of it already, but the water shader is register-bound: code a branch skips is still paid on every water pixel. Each one keeps
// the image the setting's 0 drew: REFL (Reflections 0 %: the Fresnel is 0, nothing mirrored reaches the colour), SSR (Scene
// reflections off), PANO (Side reflections off), SWELL (Swell 0: no swell anywhere), CAUSTICS, FOAM, GLINT (0 %), WSHADOW (Water
// shadow blur 0: the plain shadow lookup), RTR (the reflections' reprojection at 0).
#if defined(SHADE_LEAN_ABOVE) && defined(SHADE_OWN_TRANSLUCENT)
#if defined(SHADE_WOFF_REFL) && defined(SHADE_WATER_RHIST)
#undef SHADE_WOFF_REFL // (the reflection history keeps the mirrored term itself: dev only, kept whole)
#endif
// FAST (Water quality: Fast, ShadeWater.fast; with SSR, PANO, RTR, SWELL, FOAM and WSHADOW): also no glitter, no ripple-aware mirror
// normal, and the sky reflection without the on-screen sky (the atmosphere and the clouds' dome only); the fine ripples (one baked
// sample) and the caustics stay: they are what makes it our water
#ifdef SHADE_WOFF_FAST
#undef SHADE_WATER_GLITTER
#undef SHADE_WATER_MIRROR_AA
#endif
#if defined(SHADE_WOFF_REFL) || defined(SHADE_WOFF_SSR)
#undef SHADE_SSR
#undef SHADE_SSRH_DEBUG
#endif
#if defined(SHADE_WOFF_REFL) || defined(SHADE_WOFF_SSR) || defined(SHADE_WOFF_PANO)
#undef SHADE_WATER_PANO
#endif
#if defined(SHADE_WOFF_REFL) || defined(SHADE_WOFF_RTR)
#undef SHADE_WATER_RTR
#endif
#ifdef SHADE_WOFF_SWELL
#undef SHADE_WATER_SWELL
#endif
#ifdef SHADE_WOFF_CAUSTICS
#undef SHADE_CAUSTICS
#endif
// (foam and glint: their settings scale them through ShadeLook, which the water reads only with the HDR world and last frame's image)
#if defined(SHADE_WOFF_FOAM) && defined(MCOPT_HDR) && defined(SHADE_SSR_PREV)
#undef SHADE_FOAM
#endif
#if !(defined(SHADE_WOFF_GLINT) && defined(MCOPT_HDR) && defined(SHADE_SSR_PREV))
#undef SHADE_WOFF_GLINT
#endif
#else
#undef SHADE_WOFF_REFL
#undef SHADE_WOFF_SSR
#undef SHADE_WOFF_GLINT
#undef SHADE_WOFF_WSHADOW
#undef SHADE_WOFF_FAST
#endif
// (1.2.7 candidate 8) SHADE_COLD: a function called, not inlined. Priced in one session over a lake (notes/2026-11-09 price-11 /
// price-12): it paid for the mirrored hit's colour (about -0.3 ms) and is what keeps the panorama's march out of every water pixel;
// for the hits' haze, the caustics, the shore foam and the rendered sky it cost 0.1 ms each (they stay inline), and for the exact
// march itself 0.1 ms.
#define SHADE_COLD __attribute__((noinline))
#ifndef SHADE_SSR_THICK_K
#define SHADE_SSR_THICK_K 1.0 // (FT2.6, ShadeWater: mcopt.shade.water.ssrThick) the march's thickness in steps' depth extents
#endif
#ifndef SHADE_SSR_BEHIND
#define SHADE_SSR_BEHIND 0 // (FT2.6, ShadeWater: mcopt.shade.water.ssrBehind) a miss takes the first crossing behind something
#endif
#ifndef SHADE_SSR_STEPS
#define SHADE_SSR_STEPS 16
#endif
#ifndef SHADE_SSR_SIDE
// (1.2.7 candidate 7) how far past a side screen edge (NDC) the march goes on against the edge column, and the weight it keeps at the
// end (M2.1: 1.0 and 0.5). Gael (candidate 6): turning, "los reflejos de los extremos de la cámara se recortan raro, como que se
// chupan hacia los lados": the edge column stretched outward over half the screen's mirrored band
#define SHADE_SSR_SIDE 0.25
#endif
#ifndef SHADE_SSR_SIDE_END
#define SHADE_SSR_SIDE_END 0.0
#endif
#ifndef SHADE_SSR_TOP
// (1.2.7, B3b) how far past the top screen edge (NDC) the march goes on against the top row, trusted less and less to none there.
// Half a screen at half weight (candidate 4) stretched the top row down the water in long vertical streaks whenever the view
// tilted down at a lake (Gael, 2026-11-03: "cuando empiezo a voltear hacia abajo ves cómo se hacen líneas de reflejo"): now only a
// short continuation of a hill that leaves the top of the screen, blending into the sky fallback as candidate 3 did
#define SHADE_SSR_TOP 0.15
#endif

// Mirrors mcwater.m's WaterParams (176 bytes, 192 with wake, written by ShadeWater.frame).
struct ShadeWaterParams {
	float4 still;  // atlas uv rectangle (u0, v0, u1, v1) of minecraft:block/water_still (all 0: unknown)
	float4 flow;   // the same for minecraft:block/water_flow
	float4 state;  // x 1 when the copies hold this frame's opaque scene, y water surface height above the eye (under water),
	               // z wetness 0..1, w 1 when texture(20) holds this frame's baked waves
	float4 tune;   // x wave strength (mcopt.shade.waterWaves), y SSR max distance (blocks; (1.1) 0 = screen reflections off), z reflection strength, w caustics 0/1
	// (2026-11-02, water round 1; all read every frame, defaults = the look before it; SHADE_WATER_SWELL / SHADE_WATER_GLITTER code)
	float4 swell;  // x the swell's strength (mcopt.shade.water.swell, 0 = none), y its masking k (.swellMask, 0.45), z the light through
	               // its crests at golden hour (.swellGlow, 0), w its share in the Fresnel (.swellFresnel, 1 = physical, 0 = as without it)
	float4 swell2; // x the open-water map's mean in its outer ring, for the water beyond it (< 0: no map, the swell everywhere at its
	               // strength), y (candidate 7) the mirrored images' calm (.mirrorCalm; 0 = 0.55), z the long waves' calm (mcopt.shade.water.calm,
	               // 0.55), w the ripples' (.ripple, 2.0)
	float4 swell3; // x the swell's share in the mirrored images' direction (.swellRefl, 0.45 = the ripples' share, 1 = all of it),
	               // y the glint's glitter (.glitter, 0 = none), z the glint's base roughness factor (.glintSharp, 1 = candidate 4's), w (candidate
	               // 7) the mirrored image's temporal reprojection's weight (.reflTemporal, 0 = none; SHADE_WATER_RTR)
	float4 rhist;  // (2026-11-06, SHADE_WATER_RHIST) the reflection's own history: x its weight (mcopt.shade.water.reflHistK, 0 = off:
	               // no read, no write), y 1 when texture(29) holds last frame's (mcwater.m), z this frame's tag (+1 / -1, alternating;
	               // the texels last frame wrote carry -z), w the clamp box's scale (.reflHistBox; 0 = the code isn't compiled in)
	float4 mirror; // (2026-11-06, SHADE_WATER_MIRROR_AA) x the ripple-aware mirror normal's strength (mcopt.shade.water.mirrorAAStrength,
	               // 0 = none), y (candidate 8, SHADE_SSR_HIER) the mirrored image's footprint filter (mcopt.shade.water.reflFilter, 1; 0 = one
	               // tap per pixel), z (candidate 8, SHADE_WATER_PANO) the panorama's share off screen (mcopt.shade.water.reflPano, 1; 0 = none;
	               // + 2 past the top of the screen too, mcopt.shade.water.reflTop),
	               // w (1.2.8) the gain of the caustics' bright lines seen from above (mcopt.shade.water.causticGain; 1 = 1.2.7's)
	float4 far;    // (1.2.9, water phase 2) x the far water's distance D (blocks, mcopt.shade.water.far; 0 = off), y its fade band (blocks),
	               // z devSsr (0..7) + 8 x mcopt.shade.water.ssrBelow (shadeSsrBelow's samples per pixel) + 4096 x mcopt.shade.water.mirror
	               // where this frame's mirror map was made (mcwater.m sets it; shadeWaterMirror),
	               // w 1 when the baked swell is this frame's (mcwater.m)
	float4 drift;  // (2026-12-10) a current's drift (ShadeWater.drift): x the shown layer's distance downstream (blocks), y the next layer's further on, z / w their weights (w > 0 only in the fade)
#ifdef SHADE_WATER_WAKE
	float4 wake;   // (SHADE_WATER_WAKE, WaterWake.java) x the player's wake strength (0 = no sim this frame: slot 44 unused), y 1 / the grid's
	               // size in blocks, zw the eye's xz in blocks from the grid's corner (the grid is snapped to whole texels)
#endif
};

// (1.2.9, water phase 2: the far water) Own's far draw (OwnTerrain: the translucent list's farthest run of sections, all wholly
// beyond wp.far.x) specializes the same shade_own_fs with function constant 41 (mcown.m, kind bit 31): what SHADE_WFAR_* cut is
// compiled out of that pipeline (not a branch: the near water's registers don't pay for it, nor the far's for the near's). The near
// draw fades those terms out over the band before D (shadeWaterFarT), so the two meet without a seam. Cuts (ShadeWater.prelude,
// mcopt.shade.water.farCut; SHADE_WFAR_KEEP_* in a leanDev variant keeps one, for in-session prices): SSR the scene reflections,
// SKY the rendered sky in the reflection (the atmosphere and the clouds' dome stay), SHADOW the soft shadow (one tap of its
// cascade), RTR the reflections' reprojection, DETAIL the fine ripples (0 beyond SHADE_WATER_DETAIL_FAR anyway), CAUS the caustics.
constant bool SO_WFAR_SET [[function_constant(41)]];
constant bool SO_WFAR = is_function_constant_defined(SO_WFAR_SET) && SO_WFAR_SET;
#if defined(SHADE_WFAR_SSR) && !defined(SHADE_WFAR_KEEP_SSR)
#define SHADE_FAR_NOSSR SO_WFAR
#else
#define SHADE_FAR_NOSSR false
#endif
#if defined(SHADE_WFAR_SKY) && !defined(SHADE_WFAR_KEEP_SKY)
#define SHADE_FAR_NOSKY SO_WFAR
#else
#define SHADE_FAR_NOSKY false
#endif
#if defined(SHADE_WFAR_SHADOW) && !defined(SHADE_WFAR_KEEP_SHADOW)
#define SHADE_FAR_NOSHADOW SO_WFAR
#else
#define SHADE_FAR_NOSHADOW false
#endif
#if defined(SHADE_WFAR_RTR) && !defined(SHADE_WFAR_KEEP_RTR)
#define SHADE_FAR_NORTR SO_WFAR
#else
#define SHADE_FAR_NORTR false
#endif
#if defined(SHADE_WFAR_DETAIL) && !defined(SHADE_WFAR_KEEP_DETAIL)
#define SHADE_FAR_NODETAIL SO_WFAR
#else
#define SHADE_FAR_NODETAIL false
#endif
#if defined(SHADE_WFAR_CAUS) && !defined(SHADE_WFAR_KEEP_CAUS)
#define SHADE_FAR_NOCAUS SO_WFAR
#else
#define SHADE_FAR_NOCAUS false
#endif
// The near draw's fade toward the far look at camera-relative distance dist: 0 nearer than D - band, 1 from D on (0 when off)
static inline float shadeWaterFarT(constant ShadeWaterParams &wp, float dist) {
	return wp.far.x > 0.0 ? smoothstep(wp.far.x - wp.far.y, wp.far.x, dist) : 0.0;
}
// The far water's shadow (SHADE_FAR_NOSHADOW): shadeShadowSoft's disc at radius 0, one tap (the near draw's soft radius fades to 0
// toward D, so the two meet)
static half shadeWaterShadowFar(depth2d_array<float> map, sampler cmp, constant ShadeFrame &f, float3 p, half3 n) {
	if (f.flags.z == 0 || shadeDev(f, SHADE_DEV_NO_SHADOW)) return half(1.0);
	float3 L = f.lightDirWorld.xyz;
	float nl = dot(float3(n), L);
	if (nl <= 0.0) return half(1.0);
	float tanT = clamp(sqrt(max(1.0 - nl * nl, 0.0)) / max(nl, 0.02), 0.0, 12.0);
	float3 dir = float3(n) * 0.75 + L * (0.5 + 0.75 * tanT);
	float4 c0 = f.shadowViewProj[1] * float4(p + dir * f.cascadeSplits.w, 1.0);
	float m = max(abs(c0.x), abs(c0.y));
	if (c0.z <= 0.0 || c0.z >= 1.0) m = 2.0;
	if (m >= 1.0) return shadeShadow(map, cmp, f, p, n, false);
	float s = map.sample_compare(cmp, shadeShadowUV(c0.xyz), 1u, c0.z);
	return half(mix(s, 1.0, smoothstep(0.85, 1.0, m)));
}

// (2026-11-06) the reflection history's textures (SHADE_WATER_RHIST; mcwater.m binds them, ping-pong): texture(29) last frame's,
// texture(30) this frame's, RGBA16F at the world target's size: rgb the mirrored image (radiance before exposure, before the
// Fresnel, after its temporal filter), a this frame's tag x the mirrored point's distance from the eye (60000: the sky)
#ifdef SHADE_WATER_RHIST
#define SHADE_RH_PARAMS , texture2d<half> rhPrev, texture2d<half, access::write> rhOut
#define SHADE_RH_ARGS , rhPrev, rhOut
#else
#define SHADE_RH_PARAMS
#define SHADE_RH_ARGS
#endif
// (2026-12-25) the mirrored scene's depth map for the surface seen from below (shadeWaterMirror; fragment buffer(21), mcwater.m)
#ifdef SHADE_SSR_HIER
#define SHADE_MIRROR_PARAMS , const device uint *mirrorMap
#define SHADE_MIRROR_ARGS , mirrorMap
#else
#define SHADE_MIRROR_PARAMS
#define SHADE_MIRROR_ARGS
#endif

constexpr sampler shadeWaterLinear(filter::linear, address::clamp_to_edge, coord::normalized);

// 1 still water, 2 flowing water, 0 another translucent sprite, -1 the sprites are unknown (resource reload).
// tol (shadeWaterSpriteTol): how far outside a sprite's rectangle the uv may lie. A water face's uv runs to the rectangle's very
// edge, and where a pixel's centre lies on the face's edge the interpolated uv comes out beyond it by rounding: an exact test
// called that fragment another sprite, and a face under a pixel high has no lane beside it in its 2x2 quad to say otherwise (a
// row of the module's stand-in across a lake seen along an axis, single pixels elsewhere).
static inline int shadeWaterSprite(float2 uv, float2 tol, constant ShadeWaterParams &wp) {
	if (wp.still.z <= 0.0) return -1;
	if (all(uv >= wp.still.xy - tol) && all(uv <= wp.still.zw + tol)) return 1;
	if (all(uv >= wp.flow.xy - tol) && all(uv <= wp.flow.zw + tol)) return 2;
	return 0;
}
// The tolerance for a fragment whose uv changes by du and dv a pixel: 1/16 of a pixel, and 4e-6 (67 ulp at 0.5, 0.004 texels of a
// 1024 atlas) for where the uv hardly changes. Measured on the M1 Max (tools/shade/uvedge.m: a lake of unit faces, the eye 0.06 to
// 48 blocks above it): the uv lands beyond the rectangle by 169 ulp at most where it changes fastest (a grazing view: 2e-5 pixels)
// and by 3 ulp where it hardly changes (the eye just over the water, looking down: 0.11 pixels); either term alone leaves some.
static inline float2 shadeWaterSpriteTol(float2 du, float2 dv) {
	return min((abs(du) + abs(dv)) * (1.0 / 16.0) + 4e-6, 2e-5);
}

// ---- reading the copies --------------------------------------------------------------------------------------------------
// Linear view depth (the clip w, blocks along the view axis) of a reversed-Z depth value. Renderpearl's projection keeps
// clip w = -z_view, so z_ndc = -A + B / w with A = proj[2][2], B = proj[3][2] (column-major: [column][row]).
static inline float shadeLinearW(float z, constant ShadeFrame &f) {
	return f.proj[3][2] / max(z + f.proj[2][2], 1e-7);
}

// The scene's linear view depth (clip w: blocks along the view axis) at pixel px of the rendered rect behind the
// translucents, SHADE_WATER_SKY_W where nothing was drawn (sky). The ONE place the module reads the depth copy: with far
// terrain (Distant Horizons, whose depth has its own projection) this becomes a read of the merged scene-distance image
// (far-terrain-plan section 3.2-2; convert if that image holds radial distance), and SSR, refraction, absorption and foam
// all see the LODs.
#define SHADE_WATER_SKY_W 1e6
static inline float shadeWaterSceneW(depth2d<float> depth, uint2 px, constant ShadeFrame &f) {
	float z = depth.read(px);
	return z > 0.0 ? shadeLinearW(z, f) : SHADE_WATER_SKY_W;
}

// The SSR march's coarse depth (texture(21), made right after the copy by shade_water_hz_fs): per 2x2 block of the depth
// copy the nearest surface (max reversed-Z) in R32F at half size. The march's steps read it (a quarter of the cache
// lines, so the latency-bound march runs faster); the bisection and the thickness test read the full-resolution copy.
// With far terrain this must hold the merged scene distance too (see shadeWaterSceneW).
static inline float shadeWaterCoarseW(texture2d<float> hz, uint2 px, constant ShadeFrame &f) {
	float z = hz.read(px >> 1).r;
	return z > 0.0 ? shadeLinearW(z, f) : SHADE_WATER_SKY_W;
}

// The coarse-depth pass (full-screen triangle into the half-size R32F target, mc_water_capture): the world depth at texture(0).
// (FT2.8, audit idx 61) the 2x2 block in one gather at its shared corner (clamp to edge = the reads' min(p + 1, size - 1))
fragment float shade_water_hz_fs(float4 pos [[position]], depth2d<float> d [[texture(0)]]) {
	constexpr sampler g(coord::normalized, filter::nearest, address::clamp_to_edge);
	float2 p = float2(uint2(pos.xy) * 2u);
	float4 z = d.gather(g, (p + 1.0) / float2(d.get_width(), d.get_height()));
	return max(max(z.x, z.y), max(z.z, z.w));
}

// A display-referred colour (M1's tone-mapped sRGB) back to linear radiance before exposure: undo the sRGB curve, then
// the hue-preserving tone curve on the brightest channel (shadeOutput keeps the channel ratios below its white blend),
// then the exposure. Clipped highlights come back as ~5.6 / exposure.
static inline float3 shadeWaterDisplayRadiance(half3 stored, float exposure) {
	float3 o = float3(shadeToLinear(stored));
	float mo = max(max(o.r, o.g), max(o.b, 1e-5));
	float tm = min(mo, 0.9985);
	float y = (tm + sqrt(tm * tm + 0.024144 * tm)) * (1.0 / 2.012);    // undo the toe: 1.006 y^2 - tm y - 0.006 tm = 0
	float m = -log2(max(1.0 - y, 1e-4)) * (0.69314718 / 1.1);          // undo 1 - e^-1.1x
	return o * (m / mo) / max(exposure, 1e-6);
}

// The scene copy's value back to linear radiance before exposure. M1 (RGBA8 target): the display transform undone. HDR
// target (MCOPT_HDR, the M2 base, or SHADE_HDR): the copy already holds pre-exposed linear radiance, so only the
// exposure the frame was drawn with (ShadeWaterIn.exposure: sf.time.z in M1, ShadeGpu.exposure.x in M2) is divided out.
static inline float3 shadeWaterSceneRadiance(half3 stored, float exposure) {
#if defined(MCOPT_HDR) || defined(SHADE_HDR)
	return float3(stored) / max(exposure, 1e-6);
#else
	return shadeWaterDisplayRadiance(stored, exposure);
#endif
}

// Under dynamic resolution (TAAU) the world draws into the sub-rect (0, 0, render size) of fixed-size targets, and so
// do the copies: NDC maps to that sub-rect, not to the whole texture. SHADE_WATER_SUBRECT (define it with the TAAU merge,
// where ShadeFrame.screen.xy is the live render size) switches to it; otherwise the render size is the copy's size.
// SSR step jitter: still per pixel without TAA (a fixed pattern); with TAA (SHADE_WATER_TAA) it changes every frame and the
// temporal resolve integrates it into a smooth hit/miss edge instead of the per-quad speckle.
#if defined(SHADE_WATER_TAA) && !defined(SHADE_SSR_JITTER_STILL)
#define SHADE_WATER_NOISE_FRAME(f) ((f).flags2.x)
#else
#define SHADE_WATER_NOISE_FRAME(f) 0
#endif

static inline float2 shadeWaterRenderSize(constant ShadeFrame &f, float2 textureSize) {
#ifdef SHADE_WATER_SUBRECT
	return min(f.screen.xy, textureSize);
#else
	return textureSize;
#endif
}

// ---- waves ------------------------------------------------------------------------------------------------------------------
// The surface is a sum of directional waves with sharpened crests, h_i = a_i * e^(sin(theta_i) - 1), travelling with deep-water
// dispersion (omega = sqrt(g k), slowed for a calm, Minecraft-scale look), each one pulling the next ones' sample point
// toward its crests (a little choppiness, no visible tiling). Slopes and the Laplacian (for caustics) are analytic; waves
// shorter than a few pixels' footprint fade out instead of aliasing (no TAA in M1). Directions, wavelengths, amplitudes:
// our own set, roughly along the wind toward +x+z.
#define SHADE_WAVE_COUNT 7
constant float4 SHADE_WAVES[SHADE_WAVE_COUNT] = {
	//   dir x,  dir z, wavelength, amplitude (blocks)
	float4( 0.920,  0.392, 8.70, 0.060),
	float4( 0.616,  0.788, 5.90, 0.040),
	float4( 0.993, -0.118, 3.70, 0.024),
	float4( 0.309,  0.951, 2.45, 0.015),
	float4( 0.809, -0.588, 1.55, 0.009),
	float4(-0.182,  0.983, 1.00, 0.0055),
	float4( 0.707,  0.707, 0.62, 0.0032),
};
constant float SHADE_WAVE_PHASE[SHADE_WAVE_COUNT] = {0.0, 1.7, 4.1, 2.3, 5.2, 0.6, 3.4};

// The water's animation clock in seconds (ShadeFrame.sunPath.w): real time with mcopt.shade.waterClock (M2.1; smooth even
// when the integrated server lags and resets the game time), else the game time.
static inline float shadeWaterTime(constant ShadeFrame &f) { return f.sunPath.w; }
// An angular speed (rad/s) rounded to a whole number of turns per SHADE_WATER_CLOCK_WRAP seconds (the clock's wrap,
// ShadeFrameUpdater): everything driven by the clock is periodic over the wrap, so the wrap is seamless (changes by < 0.1 %).
#define SHADE_WATER_CLOCK_WRAP 4096.0
static inline float shadeWaterOmega(float w) {
	return rint(w * (SHADE_WATER_CLOCK_WRAP / 6.2831853)) * (6.2831853 / SHADE_WATER_CLOCK_WRAP);
}
// (2026-12-10) A current carries its waves downstream: the wave field is read at xz - flowDir x ShadeWaterParams.drift.x
// blocks. ShadeWater.drift works the distance out once a frame on the CPU: the water clock times 1.40625 blocks/s, started
// over every mcopt.shade.water.flowWrap seconds (8; 0 = never, as before: up to 5760 blocks at the clock's 4096 s wrap), the
// next period's start fading in over the last mcopt.shade.water.flowFade of it (0.25), drift.y blocks further along flowDir,
// with the weights drift.z (the layer shown) and drift.w (> 0 only in the fade). flowDir comes from screen derivatives
// (shadeWaterFlowDir), whose rounding differs from one 2x2 quad to the next, and between the two triangles of a face (16-bit
// uvs), by ~1e-3 rad: over kilometres of drift neighbouring quads read the field blocks apart, and after half an hour of play
// a current's ripples, and what they refract and mirror, were noise. Per pixel this costs what the old drift did, plus a second
// read of each wave texture during the fade.
// The lean variant keeps the original continuous single read if a current escaped the scan. A wrapped
// offset without the second read would restart the waves abruptly every eight seconds.
static inline float shadeWaterDrift(constant ShadeFrame &f, constant ShadeWaterParams &wp) {
#ifdef SHADE_LEAN_NOFALLS
	return shadeWaterTime(f) * 1.40625;
#else
	return wp.drift.x;
#endif
}
#ifndef SHADE_LEAN_NOFALLS
// The fade's two reads (slope, height, Laplacian: zero-mean fields, which add in quadrature) mixed by ShadeWater.drift's
// weights, which keep one field's spread.
static inline half4 shadeWaterDriftMix(half4 a, half4 b, constant ShadeWaterParams &wp) {
	return half4(float4(a) * wp.drift.z + float4(b) * wp.drift.w);
}
#endif

// Absolute world xz for camera-relative xz, wrapped every 2048 blocks (float precision; the pattern jumps once per 2048
// blocks travelled, at a wrap of the camera's block position).
static inline float2 shadeWaterXZ(float2 rel, constant ShadeFrame &f) {
	return rel + f.cameraFract.xz + fmod(f.cameraBlock.xz, 2048.0);
}

// The baked waves (SHADE_WAVE_BAKE, mcopt.shade.waterBake): the same wave set with its wave vectors snapped to a lattice
// over a SHADE_WAVE_TILE-block tile (so the field tiles), rendered once per frame into a mipmapped RGBA16F texture
// (slope xz, height, 0) by shade_water_bake_fs and sampled once per pixel with hardware mips + anisotropy instead
// of evaluating 7 waves per pixel (the mips replace the footprint LOD: no shimmer far away).
#define SHADE_WAVE_TILE 64.0
constant int2 SHADE_WAVE_LATTICE[SHADE_WAVE_COUNT] = { // wave vector = 2 pi / tile * lattice (wavelengths 8.40 ... 0.62)
	int2(7, 3), int2(7, 9), int2(17, -2), int2(8, 25), int2(33, -24), int2(-12, 63), int2(73, 73),
};
constant int2 SHADE_WAVE_CREST_LATTICE[3] = { int2(-1, 1), int2(-2, 1), int2(0, 4) }; // the crest modulation, on the lattice too
// The bake can afford more waves than the per-pixel path: 7 more, off the main directions and between the main
// wavelengths, so the long crossing trains don't read as a regular diamond lattice in the glitter road.
#define SHADE_WAVE_EXTRA 7
constant int3 SHADE_WAVE_EXTRA_LATTICE[SHADE_WAVE_EXTRA] = { // lattice x, z, amplitude in 1/10000 blocks
	int3(5, -1, 330), int3(-3, 8, 260), int3(10, -10, 180), int3(4, 13, 150), int3(19, 11, 110), int3(-20, 25, 75), int3(45, 20, 50),
};

// speed: the time scale of the whole set (1 for the long waves; the detail layer runs faster, see
// shade_water_bake_detail_fs), phase: added to every wave's phase. Every angular speed is rounded by shadeWaterOmega
// (seamless clock wrap). Specialize at compile time so only Pixel's detail bake accumulates curvature.
template<bool pixelDetail = false>
static float2 shadeWavesTiled(float2 x, float t, float speed, float phase, thread float &height, bool extras = true,
                              thread float *lapOut = nullptr) {
	float2 g = 0.0;
	float lap = 0.0;
	height = 0.0;
	const float base = 6.2831853 / SHADE_WAVE_TILE;
#ifdef SHADE_WATER_SMOOTH
	// FT1.3 (style photon): bend the crests with a slow phase warp that still tiles (wave vectors on the lattice; as Photon
	// perturbs its waves' phase with noise, our own code): long straight crests crossing each other read as a regular diamond
	// lattice once the surface is calm enough to mirror (sunset_water, wp2)
	float2 warp = float2(sin(dot(float2(2.0, 1.0) * base, x) + t * shadeWaterOmega(0.05 * speed) + phase),
	                     sin(dot(float2(-1.0, 3.0) * base, x) - t * shadeWaterOmega(0.04 * speed) + 1.3 + phase)) * 1.7
	             + float2(sin(dot(float2(5.0, -3.0) * base, x) + t * shadeWaterOmega(0.09 * speed) + 2.1),
	                      sin(dot(float2(4.0, 6.0) * base, x) - t * shadeWaterOmega(0.07 * speed) + 0.4)) * 0.6;
	x += warp;
#endif
	for (int i = 0; i < SHADE_WAVE_COUNT; i++) {
		float2 kv = float2(SHADE_WAVE_LATTICE[i]) * base;
		float k = length(kv);
		float2 dir = kv / k;
		float a = SHADE_WAVES[i].w * (i == 0 ? 0.75 : i == 1 ? 0.8 : 1.0); // the two longest trains share their energy with the extras
		if (i < 3) a *= 0.55 + 0.45 * sin(dot(float2(SHADE_WAVE_CREST_LATTICE[i]) * base, x) + SHADE_WAVE_PHASE[i] * 2.3 + phase + t * shadeWaterOmega(0.13 * speed));
		float omega = shadeWaterOmega(sqrt(9.81 * k) * 0.62 * speed);
		float th = dot(kv, x) + omega * t + SHADE_WAVE_PHASE[i] + phase;
		float c;
		float s = sincos(th, c);
		float e = float(exp2(half(s - 1.0) * 1.442695h));
		g += dir * (a * k * c * e);
		if (pixelDetail) lap += a * k * k * (c * c - s) * e;
		height += a * e;
		x -= dir * (c * e * a * 1.6);
	}
	for (int i = 0; i < (extras ? SHADE_WAVE_EXTRA : 0); i++) {
		int3 l = SHADE_WAVE_EXTRA_LATTICE[i];
		float2 kv = float2(l.xy) * base;
		float k = length(kv);
		float a = float(l.z) * 1e-4;
		float th = dot(kv, x) + shadeWaterOmega(sqrt(9.81 * k) * 0.62 * speed) * t + float(i) * 2.17 + phase;
		float c;
		float s = sincos(th, c);
		float e = float(exp2(half(s - 1.0) * 1.442695h));
		g += kv * (a * c * e);
		if (pixelDetail) lap += a * k * k * (c * c - s) * e;
		height += a * e;
	}
	if (lapOut != nullptr) *lapOut = lap;
	return g;
}

// The bake pass (full-screen triangle into the SHADE_WAVE_BAKE_SIZE^2 wave texture, ShadeWater.bake): ShadeFrame at buffer(16).
#ifndef SHADE_WAVE_BAKE_SIZE
#define SHADE_WAVE_BAKE_SIZE 1024
#endif
fragment half4 shade_water_bake_fs(float4 pos [[position]], constant ShadeFrame &f [[buffer(16)]]) {
	float2 x = pos.xy * (SHADE_WAVE_TILE / float(SHADE_WAVE_BAKE_SIZE));
	float height;
	float2 g = shadeWavesTiled(x, shadeWaterTime(f), 1.0, 0.0, height);
	return half4(half2(g), half(height), 0.0h);
}
// M2.1 (SHADE_WATER_DETAIL): the fine-ripple layer, the same set baked into its own texture (texture(22)) with the time
// running SHADE_WATER_DETAIL_SPEED times faster. It is sampled SHADE_WATER_DETAIL_SCALE times smaller, and deep-water
// ripples that are s times shorter move sqrt(s) times faster (omega = sqrt(g k)): sampled from the long waves' texture they
// crawled in slow motion (read as gel). A phase offset decorrelates it from the long layer. Cheaper than the long layer
// (it is baked every frame too): SHADE_WATER_DETAIL_SIZE^2 (256: 13 texels per block once scaled, more than the 1/16-block
// pixel grid needs) and only the 7 main waves (the extras break up the long trains' lattice far away, where the detail
// has faded out).
#define SHADE_WATER_DETAIL_SPEED 1.82
#ifndef SHADE_WATER_DETAIL_SIZE
#define SHADE_WATER_DETAIL_SIZE 256
#endif
fragment half4 shade_water_bake_detail_fs(float4 pos [[position]], constant ShadeFrame &f [[buffer(16)]]) {
	float2 x = pos.xy * (SHADE_WAVE_TILE / float(SHADE_WATER_DETAIL_SIZE));
	float height;
#ifdef SHADE_WATER_DETAIL_EXTRAS
	const bool extras = true;
#else
	const bool extras = false;
#endif
#if defined(SHADE_WATER_DETAIL) && !defined(SHADE_WATER_SMOOTH)
	float lap;
	float2 g = shadeWavesTiled<true>(x, shadeWaterTime(f), SHADE_WATER_DETAIL_SPEED, 2.4, height, extras, &lap);
	return half4(half2(g), half(height), half(lap));
#else
	float2 g = shadeWavesTiled(x, shadeWaterTime(f), SHADE_WATER_DETAIL_SPEED, 2.4, height, extras);
	return half4(half2(g), half(height), 0.0h);
#endif
}
constexpr sampler shadeWaveSampler(filter::linear, mip_filter::linear, address::repeat, max_anisotropy(4));

// Slope (dh/dx, dh/dz) of the surface at absolute xz; lap = the height's Laplacian, height = h. strength scales the
// amplitudes; footprint: blocks per pixel (wave LOD), 0 for none.
static float2 shadeWaves(float2 x, float t, float strength, float footprint, thread float &lap, thread float &height) {
	float2 g = 0.0;
	lap = 0.0;
	height = 0.0;
	for (int i = 0; i < SHADE_WAVE_COUNT; i++) {
		float4 w = SHADE_WAVES[i];
		float lod = saturate(w.z / max(footprint * 3.0, 1e-4) - 1.0);
		float k = 6.2831853 / w.z;
		float a = w.w * strength * lod;
		if (a * k < 2e-4) continue; // its slope would not show (far away: the strength fades with distance)
		// short-crested: the 3 longest waves' amplitude swells and fades along their crests (crests ~5 wavelengths long,
		// drifting slowly), so they don't interfere into a regular lattice in the distance (the glitter road), where the
		// shorter waves have faded out (LOD) anyway
		if (i < 3) a *= 0.55 + 0.45 * sin(k * 0.21 * dot(float2(-w.y, w.x), x) + SHADE_WAVE_PHASE[i] * 2.3 + t * shadeWaterOmega(0.13));
		float omega = shadeWaterOmega(sqrt(9.81 * k) * 0.62);
		float th = k * dot(w.xy, x) + omega * t + SHADE_WAVE_PHASE[i];
		float c;
		float s = sincos(th, c);
		float e = exp(s - 1.0);
		float dh = a * k * c * e;            // slope along the wave's direction
		g += w.xy * dh;
		lap += a * k * k * (c * c - s) * e;
		height += a * e;
		x -= w.xy * (c * e * a * 1.6);       // pull the next waves toward this one's crests
	}
	return g;
}

// ---- screen-space reflections -----------------------------------------------------------------------------------------------
// March a world-space ray (from p0 along unit r, at most maxDist blocks) in screen space against the depth copy: clip-space
// end points (the far one pulled in front of the camera), the segment clipped to the screen, steps spaced denser near the
// start (contact reflections matter most), then 4 bisection steps on the first crossing behind the depth buffer and a
// thickness test in linear depth, so thin things in front of a far background don't smear into long streaks. A crossing
// that fails the thickness test keeps marching (the ray passed behind something). The march costs no more for a longer
// ray: it is in screen space, so distant shores mirror in open water as cheaply as the trees next to it.
//
// Quad-shared (SHADE_SSR_QUAD, the default): the 4 pixels of a 2x2 quad trace ONE ray (their average origin and
// direction) together, each lane marching its own quarter of the segment with a quarter of the steps; the nearest hit
// among the lanes wins and all four take it (quad shuffles). Half-resolution SSR at a quarter of the cost, without a
// separate pass or target; at Retina density, and under the waves' wobble, the 2x2 blocks don't show. Callers must reach it
// in quad-uniform control flow (the water branch is: one triangle per quad, the sprite test is made quad-uniform).

// The setup shared by both variants: screen-space start s0 and extent ds (NDC xy, depth z), false when there is nothing to
// march (the ray starts behind the camera or leaves the screen at once). screenEnd: the segment ends at a screen edge.
static inline bool shadeSsrSegment(float3 p0, float3 r, float maxDist, constant ShadeFrame &f, thread float3 &s0, thread float3 &ds,
                                   thread bool &screenEnd) {
	float4 c0 = f.viewProj * float4(p0, 1.0);
	float4 dc = f.viewProj * float4(r, 0.0);
	float len = maxDist;
	if (dc.w < 0.0) len = min(len, (c0.w - 0.1) / -dc.w * 0.95);
	if (len <= 0.05 || c0.w <= 0.05) return false;
	float4 c1 = c0 + dc * len;
	s0 = c0.xyz / c0.w;
	float3 s1 = c1.xyz / c1.w;
	float2 d = s1.xy - s0.xy;
#ifdef SHADE_SSR_EDGE
	// M2.1: only the top and bottom edges end the segment. Past a side edge the march goes on against the edge column (the
	// reads are clamped), which stands in for what is just off screen: a shore or a tree line that leaves the screen at the
	// side keeps mirroring out to the screen edge instead of fading into the sky fallback (M2's cut-off reflections).
	// 1.2.7 (audit B3b): the top edge too, a little past it against the top row (SHADE_SSR_TOP): a shore hill or a tree line that
	// rises past the top of the screen mirrored as white sky (the cloud dome) right where the rays reached the top edge
	const float side = 1.0 + SHADE_SSR_SIDE, top = 1.0 + SHADE_SSR_TOP;
#else
	const float side = 1.0, top = 1.0;
#endif
	float tx = d.x > 1e-6 ? (side - s0.x) / d.x : d.x < -1e-6 ? (-side - s0.x) / d.x : 1e6;
	float ty = d.y > 1e-6 ? (top - s0.y) / d.y : d.y < -1e-6 ? (-1.0 - s0.y) / d.y : 1e6;
	float tEnd = min(1.0, min(tx, ty));
	if (tEnd <= 0.0) return false;
	screenEnd = tEnd < 1.0;
	ds = (s1 - s0) * tEnd;
	return true;
}

// Marches chunk `chunk` of `chunks` equal parts of the step sequence (N steps in it; jitter in [0, 1) shifts them) and
// returns the first hit in it: (uv over the rendered rect, fade, segment parameter), or w < 0 for none. All N depth reads
// are issued before any test (independent loads in flight together: the march is latency-bound, an early exit per step
// serialized them), then the first crossing that passes the thickness test is refined by 4 bisection steps.
#ifdef SHADE_SSR_QUAD
#define SHADE_SSR_N (SHADE_SSR_STEPS / 4 > 2 ? SHADE_SSR_STEPS / 4 : 2)
#else
#define SHADE_SSR_N SHADE_SSR_STEPS
#endif
// (only in the variant for the camera above water, like the other 2026-10-08 savings: price6 found the full variant 1.5 ms slower)
#if defined(SHADE_SSR_RAWZ) && !defined(SHADE_SSR_NORAWZ) && defined(SHADE_LEAN_ABOVE) // (NORAWZ: -Dmcopt.shade.leanDev=SHADE_SSR_NORAWZ, in-session A/B)
// 2026-10-08 (mcopt.shade.water.rawz, default on): the same march deciding in reversed-Z depth itself. View depth is
// w = B / (z + A), decreasing in z, so "the ray is still in front of the scene" (w_ray < w_scene) is z_ray > z_scene, sky
// (z 0) included, and the crossing tests need no division per step (nor the steps' parameters kept in an array). Only the
// thickness test of the found crossing works in blocks. Same decisions as the old march, fewer registers in the water shader.
static inline float shadeSsrZ(depth2d<float> depth, float3 s, float2 size) {
	return depth.read(uint2(clamp((s.xy * 0.5 + 0.5) * size, float2(0.0), size - 1.0)));
}
static inline float shadeSsrT(float u) { return u * (0.35 + 0.65 * u); }
static float4 shadeSsrMarch(float3 s0, float3 ds, bool screenEnd, int chunk, int chunks, float jitter, constant ShadeFrame &f,
                            depth2d<float> depth, texture2d<float> hz) {
	float2 size = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
	float A = f.proj[2][2], B = f.proj[3][2];
	const int n = SHADE_SSR_N;
	float inv = 1.0 / float(n * chunks);
	float base = float(chunk * n) - jitter;
	float zs[SHADE_SSR_N + 1];
	for (int i = 1; i <= n; i++) {
		float3 s = s0 + ds * shadeSsrT((base + float(i)) * inv);
		zs[i] = hz.read(uint2(clamp((s.xy * 0.5 + 0.5) * size, float2(0.0), size - 1.0)) >> 1).r;
	}
	// FT2.6 (Gael's FT2.5 lake: white blocks in the mirrored forest): a ray that passed behind the trees' trunks and leaves failed
	// the thickness test there, marched on into the sky above them and found nothing, so the water took the sky (the clouds'
	// dome, bright white) where it should mirror the dark forest. thickK: the thickness allows this many times the step's own
	// depth extent (Photon MIT 26c2906e allows 3 steps' depth); behind: with no hit, the first crossing behind something stands
	// for what the ray met there (marked w + 10, after any real hit of the quad)
	float thickK = SHADE_SSR_THICK_K;
	bool behind = SHADE_SSR_BEHIND != 0;
	if (SHADE_WDEV_IS(f, SHADE_WDEV_SSR_OLD)) { thickK = 1.0; behind = false; }
	if (SHADE_WDEV_IS(f, SHADE_WDEV_SSR_THICK)) { thickK = 3.0; behind = false; }
	if (SHADE_WDEV_IS(f, SHADE_WDEV_SSR_BEHIND)) { thickK = 1.0; behind = true; }
	if (SHADE_WDEV_IS(f, SHADE_WDEV_SSR_BOTH)) { thickK = 3.0; behind = true; }
#ifdef SHADE_SSR_LEAN2
	// (FT2.8, audit idx 58, mcopt.shade.water.ssrLean, default on) only the fallback's crossing is kept through the loop, not a float4 (the loop is
	// the register-bound part of the water shader); its uv and fades are rebuilt after it from the same expressions
	float hiBack = -1.0;
#else
	float4 back = float4(0.0, 0.0, 0.0, -1.0);
#endif
	for (int i = 1; i <= n; i++) {
		float hi = shadeSsrT((base + float(i)) * inv);
		if (s0.z + ds.z * hi > zs[i]) continue; // still in front of what the coarse depth holds there
		float lo = shadeSsrT(max(base + float(i - 1), 0.0) * inv);
		float tPrev = lo;
#ifdef SHADE_SSR_LEAN2
		// (FT2.8, audit idx 57) the 4 bisection steps as 2 rounds of 3 reads issued together (the second step's midpoint is one of
		// two known ones): the same midpoints and decisions, half the dependent reads; the depth at the final hi is reused
		float zHi = -1.0;
		for (int j = 0; j < 2; j++) {
			float m1 = 0.5 * (lo + hi), ma = 0.5 * (lo + m1), mb = 0.5 * (m1 + hi);
			float3 s1 = s0 + ds * m1, sa = s0 + ds * ma, sb = s0 + ds * mb;
			float z1 = shadeSsrZ(depth, s1, size), za = shadeSsrZ(depth, sa, size), zb = shadeSsrZ(depth, sb, size);
			if (s1.z <= z1) {
				hi = m1;
				zHi = z1;
				if (sa.z <= za) { hi = ma; zHi = za; } else lo = ma;
			} else {
				lo = m1;
				if (sb.z <= zb) { hi = mb; zHi = zb; } else lo = mb;
			}
		}
		float3 sh = s0 + ds * hi;
		float2 uv = sh.xy * 0.5 + 0.5;
		float zh = zHi >= 0.0 ? zHi : shadeSsrZ(depth, sh, size);
#else
		for (int j = 0; j < 4; j++) {
			float m = 0.5 * (lo + hi);
			float3 sm = s0 + ds * m;
			if (sm.z <= shadeSsrZ(depth, sm, size)) hi = m; else lo = m;
		}
		float3 sh = s0 + ds * hi;
		float2 uv = sh.xy * 0.5 + 0.5;
		float zh = shadeSsrZ(depth, sh, size);
#endif
		// 1.2.7 (audit B1, Gael's white streaks next to shore grass): the coarse depth is the nearest of a 2x2 block, so the step
		// can find a "crossing" that the full-resolution depth says the ray never reached (still in front of it). The thickness
		// test below has no lower bound and took it at full weight: a false hit on the lake bottom or a far pixel, which won the
		// quad's nearest-hit vote and then failed shadeSsrBelowStart, so the whole quad mirrored the white sky. No crossing here.
		if (sh.z > zh) continue;
		float wh = zh > 0.0 ? B / max(zh + A, 1e-7) : SHADE_WATER_SKY_W;
		float wr = B / max(sh.z + A, 1e-7);
		float wp = B / max(s0.z + ds.z * tPrev + A, 1e-7);
		float thick = 0.3 + 0.02 * wh + abs(wr - wp) * thickK;
		if (wh < SHADE_WATER_SKY_W && wr - wh < thick) {
#ifdef SHADE_SSR_EDGE
			// past a side or (1.2.7, B3b) the top the edge column / row stands in, trusted less the further out; near the bottom
			// edge the hit still fades. 1.2.7 (B3a): with `behind` the crossing just past the thickness comes back at full weight
			// (below), so fading a grazing hit toward the bright sky first only drew a light ring around mirrored silhouettes.
			float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
			float fade = smoothstep(0.0, 0.07, uv.y) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
			fade *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.5) * 4.0), saturate(max(off, offT) * 20.0));
			if (!behind) fade *= 1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick); // grazing passes fade, not pop
			uv.x = clamp(uv.x, 0.5 / size.x, 1.0 - 0.5 / size.x);
			uv.y = min(uv.y, 1.0 - 0.5 / size.y);
			if (!screenEnd) fade *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(s0.z + ds.z + A, 1e-7), 1e-3));
#else
			float2 edge = smoothstep(0.0, 0.07, min(uv, 1.0 - uv));
			float fade = edge.x * edge.y * (1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick)); // grazing passes fade, not pop
			if (!screenEnd) fade *= 1.0 - smoothstep(0.75, 1.0, hi);
#endif
			return float4(uv, fade, hi);
		}
		// the ray passed behind something thin: keep marching
		// (FT2.6.1, audit idx 32/56: only an occluder beyond the reflecting point, with the fades real hits get: past a side, an edge
		// column much nearer than the ray fades out (no sideways smear of a trunk at the screen edge), and the far end fades)
#ifdef SHADE_SSR_LEAN2
		if (behind && hiBack < 0.0 && wh < SHADE_WATER_SKY_W && wh > B / max(s0.z + A, 1e-7)) hiBack = hi;
	}
	if (hiBack < 0.0) return float4(0.0, 0.0, 0.0, -1.0);
	float3 sh = s0 + ds * hiBack;
	float2 uv = sh.xy * 0.5 + 0.5;
	float zh = shadeSsrZ(depth, sh, size);
	float wh = zh > 0.0 ? B / max(zh + A, 1e-7) : SHADE_WATER_SKY_W;
	float wr = B / max(sh.z + A, 1e-7);
	float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
	float bf = smoothstep(0.0, 0.07, uv.y) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
	bf *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.5) * 4.0), saturate(max(off, offT) * 20.0));
	if (!screenEnd) bf *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(s0.z + ds.z + A, 1e-7), 1e-3));
	return float4(clamp(uv.x, 0.5 / size.x, 1.0 - 0.5 / size.x), min(uv.y, 1.0 - 0.5 / size.y), bf, hiBack + 10.0);
#else
		if (behind && back.w < 0.0 && wh < SHADE_WATER_SKY_W && wh > B / max(s0.z + A, 1e-7)) {
			float off = abs(sh.x) - 1.0;
			float bf = smoothstep(0.0, 0.07, min(uv.y, 1.0 - uv.y)) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE));
			bf *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.5) * 4.0), saturate(off * 20.0));
			if (!screenEnd) bf *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(s0.z + ds.z + A, 1e-7), 1e-3));
			back = float4(clamp(uv.x, 0.5 / size.x, 1.0 - 0.5 / size.x), uv.y, bf, hi + 10.0);
		}
	}
	return back;
#endif
}
#else
static float4 shadeSsrMarch(float3 s0, float3 ds, bool screenEnd, int chunk, int chunks, float jitter, constant ShadeFrame &f,
                            depth2d<float> depth, texture2d<float> hz) {
	float2 size = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
	float A = f.proj[2][2], B = f.proj[3][2];
	const int n = SHADE_SSR_N;
	float inv = 1.0 / float(n * chunks);
	float u0 = max(float(chunk * n) - jitter, 0.0) * inv;
	float ts[SHADE_SSR_N + 1], ws[SHADE_SSR_N + 1];
	ts[0] = u0 * (0.35 + 0.65 * u0);
	ws[0] = 0.0;
	for (int i = 1; i <= n; i++) {
		float u = (float(chunk * n + i) - jitter) * inv;
		ts[i] = u * (0.35 + 0.65 * u);
		float3 s = s0 + ds * ts[i];
		ws[i] = shadeWaterCoarseW(hz, uint2(clamp((s.xy * 0.5 + 0.5) * size, float2(0.0), size - 1.0)), f);
	}
	for (int i = 1; i <= n; i++) {
		// NDC depth is affine in 1/w along the screen segment, so the ray's view depth at any step is B / (z + A)
		if (B / max(s0.z + ds.z * ts[i] + A, 1e-7) < ws[i]) continue; // still in front of what the depth copy holds there
		float lo = ts[i - 1], hi = ts[i];
		for (int j = 0; j < 4; j++) {
			float m = 0.5 * (lo + hi);
			float3 sm = s0 + ds * m;
			float wm = shadeWaterSceneW(depth, uint2(clamp((sm.xy * 0.5 + 0.5) * size, float2(0.0), size - 1.0)), f);
			if (B / max(sm.z + A, 1e-7) >= wm) hi = m; else lo = m;
		}
		float3 sh = s0 + ds * hi;
		float2 uv = sh.xy * 0.5 + 0.5;
		float wh = shadeWaterSceneW(depth, uint2(clamp(uv * size, float2(0.0), size - 1.0)), f);
		float wr = B / max(sh.z + A, 1e-7);
		if (wr < wh) continue; // (1.2.7, audit B1: as in the raw-z march, a crossing the full-resolution depth never saw)
		float wp = B / max(s0.z + ds.z * ts[i - 1] + A, 1e-7);
		float thick = 0.3 + 0.02 * wh + abs(wr - wp);
		if (wh < SHADE_WATER_SKY_W && wr - wh < thick) {
#ifdef SHADE_SSR_EDGE
			// no fade at the sides (the edge column continues them) nor (1.2.7, B3b) past the top (the top row); past a side
			// or the top the hit is the edge column / row, trusted less the further off screen the ray went (x0.5 at the
			// segment's end, NDC +-2); the far-end fade goes by distance (M2 faded by screen length: with 512-block rays a shore
			// 100-200 blocks away lost half its reflection)
			float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
			float fade = smoothstep(0.0, 0.07, uv.y) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
			// past a side the steps are long and the thickness test lets almost any crossing through: an edge column much
			// NEARER than the ray (a tree trunk, a shore block at the screen edge) is not what the ray would hit off screen,
			// and would smear sideways into the reflection (and flicker as things enter the edge): faded out
			fade *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.5) * 4.0), saturate(max(off, offT) * 20.0));
			fade *= 1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick); // grazing passes fade, not pop
			uv.x = clamp(uv.x, 0.5 / size.x, 1.0 - 0.5 / size.x);
			uv.y = min(uv.y, 1.0 - 0.5 / size.y);
			if (!screenEnd) fade *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(s0.z + ds.z + A, 1e-7), 1e-3));
#else
			float2 edge = smoothstep(0.0, 0.07, min(uv, 1.0 - uv));
			float fade = edge.x * edge.y * (1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick)); // grazing passes fade, not pop
			if (!screenEnd) fade *= 1.0 - smoothstep(0.75, 1.0, hi);
#endif
			return float4(uv, fade, hi);
		}
		// the ray passed behind something thin: keep marching
	}
	return float4(0.0, 0.0, 0.0, -1.0);
}

#endif

// Quad reductions by xor shuffles (independent of how the hardware numbers the lanes).
static inline float shadeQuadSum(float v) { v += quad_shuffle_xor(v, 1); return v + quad_shuffle_xor(v, 2); }
static inline float3 shadeQuadSum(float3 v) { v += quad_shuffle_xor(v, 1); return v + quad_shuffle_xor(v, 2); }
static inline float shadeQuadMin(float v) { v = min(v, quad_shuffle_xor(v, 1)); return min(v, quad_shuffle_xor(v, 2)); }
static inline float shadeQuadMax(float v) { v = max(v, quad_shuffle_xor(v, 1)); return max(v, quad_shuffle_xor(v, 2)); }
static inline float4 shadeQuadSum(float4 v) { v += quad_shuffle_xor(v, 1); return v + quad_shuffle_xor(v, 2); }
static inline uint shadeQuadOr(uint v) { v |= quad_shuffle_xor(v, 1); return v | quad_shuffle_xor(v, 2); }

#ifdef SHADE_SSR_HIER
// ---- the exact march (1.2.7 candidate 8) --------------------------------------------------------------------------------------
// Gael (candidate 7, 2026-11-09): "en el reflejo de los árboles y en el reflejo de esta casita de la aldea se puede ver como un
// flickering". The march above takes 16-32 steps along a ray that crosses up to the whole screen, shifted by a different jitter
// every frame: whatever stands between two steps (a tree's crown in front of a far forest, a roof in front of the sky) is found in
// one frame and stepped over in the next, so its mirrored image is a per-frame coin toss between it and what is behind it, in 2x2
// blocks, that the TAA can only average while nothing moves. The temporal fixes of candidate 7 filtered that noise; this march
// doesn't make it. Every pixel traces its own ray to the pixel: the ray's screen segment is cut into up to SHADE_SSRH_N0 intervals
// of at most 128 pixels, those into 8 of at most 16, those into 8 of at most 2, and an interval is only opened where the ray's
// depth range over it overlaps the scene's depth range around it, read from a small pyramid of the depth copy (texture(21) in
// this mode: per 16x16 and per 128x128 pixel block the nearest and the farthest depth, shade_water_pyr_fs). Where the ray is in
// front of everything around an interval, or (already behind something) behind everything, nothing in it can be a crossing: the
// reads of one level are issued together, as in the march above. The 2-pixel samples are read from the depth copy itself; a
// crossing between two of them on one surface is placed by their secant (exact for a plane: depth is affine on screen). No
// jitter: the same view gives the same image, and a moving view moves it coherently.
#ifndef SHADE_SSRH_THICK
// What a crossing may be behind the surface it enters and still count as a hit on it (blocks, + 3 % of its distance + the ray's
// own depth step x SHADE_SSR_THICK_K): the depth copy holds one layer, and a crown or a house is not a sheet. The coarse march
// allowed its whole step (tens of blocks); farther behind than this the ray passes behind it and goes on, and where it then finds
// nothing the first such crossing stands in (SHADE_SSR_BEHIND).
#define SHADE_SSRH_THICK 2.0
#endif
// The 16-pixel intervals a ray may open (12 reads of the depth copy each) before it gives up and its pixel mirrors the sky. 8 in
// candidate 8. Gael, 2026-11-10: "detrás del árbol ... aparece como un reflejo solo blanco". Beside anything near the camera (a
// trunk a few blocks away) every interval has to be opened (the blocks around it hold both the trunk and the far shore), so 8 went
// on the first 128 pixels and whatever was mirrored farther along showed as a pale strip of sky along the trunk. Only those rays
// run out (the debug view of 2026-11-10: strips beside near silhouettes), so the budget is what they may cost, not the others: 32.
// (Going on with fewer samples instead, inline or as a call, cost every water pixel 0.1 to 0.6 ms: price-p-c9*, 2026-11-10.)
#ifndef SHADE_SSRH_BUDGET
#define SHADE_SSRH_BUDGET 32
#endif
#define SHADE_SSRH_N0 20      // the 128-pixel intervals at most (rays longer than 2560 pixels get longer ones)

// The pyramid (texture(21) in this mode, RG16F: r the nearest = largest reversed-Z, g the farthest; mcwater.m): for a depth copy
// of W x H, the 16-pixel blocks at (0, 0), ceil(W / 16) by bh = ceil(H / 16) texels, and the 128-pixel blocks at (0, bh). Each
// block's value is taken over the block AND half a block around it, so the one texel a point falls in bounds everything within
// half a block of that point: one read per interval (two 2x2 gathers of plain blocks cost 0.6 ms more over a lake, price-2
// 2026-11-09). Made in three small passes: shade_water_pyr_fs, the plain 8-pixel blocks from the depth copy (RG16F, its own
// texture); shade_water_pyr2_fs, the 16-pixel blocks from those, then the 128-pixel blocks from the 16-pixel ones (so a little
// more than half a block around: +-72 pixels). Halves are rounded to the safe side (nearest up, farthest down: by 2^-10
// and one subnormal step), a block of sky alone stays exactly 0.
// (A third channel, the highest world y per block, to skip blocks wholly below the reflecting water, was tried: on the dumped
// pond and sea frames it saved 5-8 % of the opened intervals for one more read per interval, sim.py 2026-11-09.)
struct ShadeSsrPyrBuild {
	int4 a; // x the block's size in the source's blocks (2: 16 pixels from the 8-pixel blocks; 8: 128 from the 16-pixel ones), yz the
	        // region's origin in the target, w how many of them around it too (1; 4)
	int4 b; // xy the source's valid size: the depth's rendered rect (pixels), or the blocks that cover it
};
fragment float4 shade_water_pyr_fs(float4 pos [[position]], depth2d<float> d [[texture(0)]], constant ShadeSsrPyrBuild &u [[buffer(0)]]) {
	constexpr sampler g(coord::normalized, filter::nearest, address::clamp_to_edge);
	int2 valid = max(u.b.xy, int2(2));
	int2 lo = min(int2(pos.xy) * 8, valid - 1), hi = min(lo + 7, valid - 1);
	float2 inv = 1.0 / float2(d.get_width(), d.get_height());
	float zn = 0.0, zf = 1.0;
	for (int y = lo.y; y <= hi.y; y += 2) {
		int gy = min(y, valid.y - 2);
		for (int x = lo.x; x <= hi.x; x += 2) {
			float4 z = d.gather(g, (float2(float(min(x, valid.x - 2)), float(gy)) + 1.0) * inv);
			zn = max(zn, max(max(z.x, z.y), max(z.z, z.w)));
			zf = min(zf, min(min(z.x, z.y), min(z.z, z.w)));
		}
	}
	return float4(zn > 0.0 ? zn * (1.0 + 1.0 / 1024.0) + 6.0e-8 : 0.0, max(zf * (1.0 - 1.0 / 1024.0) - 6.0e-8, 0.0), 0.0, 0.0);
}
// A full footprint covers 4x4 or 16x16 source texels. Gather each channel at the common corner of
// four texels. Coordinates use the physical texture size, including any unused rows below the live rect.
template <int Side>
static inline float2 shadeWaterPyrInterior(texture2d<float> b, int2 lo) {
	constexpr sampler g(coord::normalized, filter::nearest, address::clamp_to_edge);
	float2 inv = 1.0 / float2(b.get_width(), b.get_height());
	float4 nearZ = float4(0.0), farZ = float4(1.0);
	for (int y = 1; y < Side; y += 2) {
		for (int x = 1; x < Side; x += 2) {
			float2 uv = float2(lo + int2(x, y)) * inv;
			nearZ = max(nearZ, b.gather(g, uv, int2(0), component::x));
			farZ = min(farZ, b.gather(g, uv, int2(0), component::y));
		}
	}
	return float2(max(max(nearZ.x, nearZ.y), max(nearZ.z, nearZ.w)), min(min(farZ.x, farZ.y), min(farZ.z, farZ.w)));
}

fragment float4 shade_water_pyr2_fs(float4 pos [[position]], texture2d<float> b [[texture(0)]], constant ShadeSsrPyrBuild &u [[buffer(0)]]) {
	int2 valid = max(u.b.xy, int2(1));
	int2 t = int2(pos.xy) - u.a.yz;
	int2 lo = t * u.a.x - u.a.w, hi = t * u.a.x + (u.a.x - 1 + u.a.w);
	if (all(lo >= 0) && all(hi < valid)) {
		if (u.a.x == 2 && u.a.w == 1) return float4(shadeWaterPyrInterior<4>(b, lo), 0.0, 0.0);
		if (u.a.x == 8 && u.a.w == 4) return float4(shadeWaterPyrInterior<16>(b, lo), 0.0, 0.0);
	}
	// The edges, including partial DRS tiles, must never sample outside the rendered rect.
	lo = clamp(lo, int2(0), valid - 1);
	hi = clamp(hi, int2(0), valid - 1);
	float2 o = float2(0.0, 1.0);
	for (int y = lo.y; y <= hi.y; y++) {
		for (int x = lo.x; x <= hi.x; x++) {
			float2 v = b.read(uint2(x, y)).xy;
			o = float2(max(o.x, v.x), min(o.y, v.y));
		}
	}
	return float4(o, 0.0, 0.0);
}

// (nearest reversed-Z, farthest) of everything within half a 16- / 128-pixel block of pixel px (inside the rendered rect); row: the
// 128-pixel blocks' first row in the texture
static inline float2 shadeSsrhRange16(texture2d<float> pyr, float2 px) { return pyr.read(uint2(px) >> 4u).xy; }
static inline float2 shadeSsrhRange128(texture2d<float> pyr, float2 px, uint row) { return pyr.read((uint2(px) >> 7u) + uint2(0u, row)).xy; }

// The camera-relative world y of the depth copy's value z at pixel position px of the rendered rect
static inline float shadeSsrhY(float2 px, float z, float2 size, constant ShadeFrame &f) {
	float4 v = float4((floor(clamp(px, float2(0.0), size - 1.0)) + 0.5) / size * 2.0 - 1.0, z, 1.0);
	return dot(float4(f.invViewProj[0].y, f.invViewProj[1].y, f.invViewProj[2].y, f.invViewProj[3].y), v)
		/ dot(float4(f.invViewProj[0].w, f.invViewProj[1].w, f.invViewProj[2].w, f.invViewProj[3].w), v);
}

// (candidate 9, Gael 2026-11-10: "debajo del agua se reflejan estos puntitos blancos ... y se hacen como tiras blancas"; a falling
// leaf over the lake mirrored as a tall dark bar) SHADE_SSRH_THICK gives whatever a ray passes behind the depth of a block: right
// for trunks, crowns and houses, wrong for a particle or a dropped item, which then "catches" every ray that passes up to 2 blocks
// behind its few pixels: a streak along those rays (the coarse march rarely landed a step on one, and its jitter averaged it
// away). Whether the thing at pixel px (linear depth wh) is SMALL: nothing of about its depth 0.45 or 0.8 blocks away on screen in
// 8 directions around it (a particle is up to 0.32 wide; a roof's edge or a post is thin one way only: not small). dir: the
// ray's screen direction; pxB: the pixels a block spans at depth 1. A small thing gets no thickness (a ray hits it only where it really crosses it) and never stands in
// for what a ray passed behind (SHADE_SSR_BEHIND). Asked only at crossings farther behind than a real one can be, within
// SHADE_SSRH_THIN_W blocks of the camera (a particle is under 2 pixels beyond). The quad's march (the default) asks after its
// walk, in shadeSsrhPast: in the walk's loop the test cost every water pixel 0.15 ms inline and more as a call (price-p38,
// price-p-c9b / c9c, 2026-11-10); the per-pixel marches (ultra, ssrOwn=false) ask in theirs.
#define SHADE_SSRH_THIN_W 48.0
static inline bool shadeSsrhSmall(depth2d<float> depth, float2 px, float2 dir, float wh, float pxB, float2 top, float A, float B) {
	float e = pxB / max(wh, 0.05);
	if (e < 6.0) return false; // (a block under 6 pixels there: too far to tell)
	float tol = 0.4 + 0.04 * wh;
	float2 n = float2(-dir.y, dir.x);
	// 8 directions (along the ray, across it, the diagonals) at 0.45 and 0.8 blocks: all of them empty. (3 probes, 2026-11-10 x41:
	// on grass and leaves, which are full of holes, they said "small" in one frame and not in the next while walking: the pond's
	// walking flicker 9.2 -> 10.0, against 9.1 without the test.)
	for (int i = 0; i < 8; i++) {
		float2 dq = (i & 1) != 0 ? (dir + ((i & 2) != 0 ? n : -n)) * 0.7071 : ((i & 2) != 0 ? n : dir);
		if ((i & 4) != 0) dq = -dq;
		float za = depth.read(uint2(clamp(px + dq * (0.45 * e), float2(0.0), top)));
		float zb = depth.read(uint2(clamp(px + dq * (0.8 * e), float2(0.0), top)));
		if ((za > 0.0 && abs(B / max(za + A, 1e-7) - wh) < tol) || (zb > 0.0 && abs(B / max(zb + A, 1e-7) - wh) < tol)) return false;
	}
	return true;
}
// How far behind the depth copy (blocks) a ray can be at the first sample behind it when it really crossed that surface since the
// last sample: its own depth step (stepW) and, on one surface (the last sample's depth wp close to wh), what the surface came nearer
static inline float shadeSsrhThin(float wh, float wp, float stepW) {
	float slope = abs(wp - wh);
	return 0.1 + 0.015 * wh + stepW * 1.5 + (slope < 0.3 + 0.03 * wh ? slope : 0.0);
}

// The hit of the screen segment s0 + ds t, t in 0..1 (shadeSsrSegment): (uv over the rendered rect, fade, t), w < 0 for none.
// yFloor: nothing below this camera-relative height can be hit (a ray that rises from a surface: that surface's height - 0.3;
// -1e30 for none; FT1.2's shadeSsrBelowStart, tested at each crossing).
#ifdef SHADE_SSRH_DEBUG
#define SHADE_SSRH_COUNT(c) (shadeSsrhDebug.c += 1.0)
#else
#define SHADE_SSRH_COUNT(c)
#endif
static float4 shadeSsrTrace(float3 s0, float3 ds, bool screenEnd, float yFloor, constant ShadeFrame &f, depth2d<float> depth, texture2d<float> pyr
#ifdef SHADE_SSRH_DEBUG
                            , thread float3 &shadeSsrhDebug // (mcopt.shade.water.ssrExactDebug) x 16-pixel intervals opened, y 128-pixel ones, z 1 = out of budget
#endif
                            ) {
	float2 tex = float2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float A = f.proj[2][2], B = f.proj[3][2];
	float2 a = (s0.xy * 0.5 + 0.5) * size, d = ds.xy * 0.5 * size; // the ray in pixels: a + d t
	float2 top = size - 1.0;
	int n0 = clamp(int(ceil(length(d) * (1.0 / 128.0))), 1, SHADE_SSRH_N0);
	uint org = uint((int(tex.y) + 15) / 16); // the 128-pixel blocks' first row
	float inv0 = 1.0 / float(n0), inv1 = inv0 * 0.125, inv2 = inv1 * 0.125;
	float wStart = B / max(s0.z + A, 1e-7);
	// (2.0.1 fix) foreground occluders closer to camera than water (tall grass, piers) cannot be hit by a receding ray
	float zFg = ds.z <= 0.0 ? (B / max(wStart - 0.15, 0.05) - A) : 2.0;
	bool front = true; // the ray is in front of the scene where the walk stands
#if SHADE_SSR_BEHIND
	float tBack = -1.0;
#endif
	float2 dirO = d / max(length(d), 1e-6); // the ray on screen, and the pixels a block spans at depth 1 (shadeSsrhSmall)
	float pxB = 0.5 * size.y * abs(f.proj[1][1]);
	int budget = SHADE_SSRH_BUDGET;
	for (int i = 0; i < n0 && budget > 0; i++) {
		float ta = float(i) * inv0;
		float za = s0.z + ds.z * ta, zb = za + ds.z * inv0;
		float2 r0 = shadeSsrhRange128(pyr, clamp(a + d * (ta + 0.5 * inv0), float2(0.0), top), org);
		if (min(za, zb) > r0.x || r0.x <= 0.0) { front = true; continue; } // in front of everything around it
		if (!front && max(za, zb) < r0.y) continue;          // still behind everything around it
		SHADE_SSRH_COUNT(y);
		float2 r1[8];
		for (int j = 0; j < 8; j++) r1[j] = shadeSsrhRange16(pyr, clamp(a + d * (ta + (float(j) + 0.5) * inv1), float2(0.0), top));
		for (int j = 0; j < 8 && budget > 0; j++) {
			float t1 = ta + float(j) * inv1;
			float z1a = s0.z + ds.z * t1, z1b = z1a + ds.z * inv1;
			if (min(z1a, z1b) > r1[j].x || r1[j].x <= 0.0) { front = true; continue; }
			if (!front && max(z1a, z1b) < r1[j].y) continue;
			budget--;
			SHADE_SSRH_COUNT(x);
			float zs[9];
			for (int k = 0; k < 9; k++) zs[k] = depth.read(uint2(clamp(a + d * (t1 + float(k) * inv2), float2(0.0), top)));
			for (int k = 0; k < 9; k++) {
				float t = t1 + float(k) * inv2;
				float zr = s0.z + ds.z * t;
				bool fr = zr > zs[k] || zs[k] > zFg;
				// (never the sky: a ray that outruns the far plane is "behind" depth 0)
				if (front && !fr && zs[k] > 0.0 && shadeSsrhY(a + d * t, zs[k], size, f) >= yFloor) { // the ray went from in front of the scene to behind it since the last sample
					float wh = B / max(zs[k] + A, 1e-7), wr = B / max(zr + A, 1e-7);
					float stepW = abs(wr - B / max(zr - ds.z * inv2 + A, 1e-7));
					float thick = min(float(SHADE_SSRH_THICK), 0.25 * wh + 0.15) + 0.03 * wh + stepW * SHADE_SSR_THICK_K;
					float zp = zs[max(k - 1, 0)];
#if SHADE_SSR_BEHIND
					bool big = true;
#endif
#ifdef SHADE_SSRH_THIN
					float thin = shadeSsrhThin(wh, zp > 0.0 ? B / max(zp + A, 1e-7) : 1e9, stepW);
					if (wr - wh > thin && wh < SHADE_SSRH_THIN_W && shadeSsrhSmall(depth, a + d * t, dirO, wh, pxB, top, A, B)) {
						thick = thin;
#if SHADE_SSR_BEHIND
						big = false;
#endif
					}
#endif
					if (wr - wh < thick) {
						float tH = t;
						if (k > 0 && zp > 0.0 && abs(B / max(zp + A, 1e-7) - wh) < thick) {
							float dA = zr - ds.z * inv2 - zp, dB = zs[k] - zr; // in front by dA at the last sample, behind by dB here
							tH = t - inv2 * dB / max(dA + dB, 1e-12);
						}
						float3 sh = s0 + ds * tH;
						float2 uv = sh.xy * 0.5 + 0.5;
#ifdef SHADE_SSR_EDGE
						float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
						float fade = smoothstep(0.0, 0.07, uv.y) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
						fade *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.72) * 5.0), saturate(max(off, offT) * 20.0));
#if !SHADE_SSR_BEHIND
						fade *= 1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick);
#endif
						uv.x = clamp(uv.x, 0.5 / size.x, 1.0 - 0.5 / size.x);
						uv.y = min(uv.y, 1.0 - 0.5 / size.y);
						if (!screenEnd) fade *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(s0.z + ds.z + A, 1e-7), 1e-3));
#else
						float2 edge = smoothstep(0.0, 0.07, min(uv, 1.0 - uv));
						float fade = edge.x * edge.y * (1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick));
						if (!screenEnd) fade *= 1.0 - smoothstep(0.75, 1.0, tH);
#endif
						return float4(uv, fade, tH);
					}
#if SHADE_SSR_BEHIND
					// it passed behind something: on, and the first such thing beyond the reflecting point stands in if nothing is hit
					if (big && tBack < 0.0 && wh > wStart) tBack = t;
#endif
				}
				front = fr;
			}
		}
	}
#ifdef SHADE_SSRH_DEBUG
	if (budget <= 0) shadeSsrhDebug.z = 1.0;
#endif
#if SHADE_SSR_BEHIND
	if (tBack < 0.0) return float4(0.0, 0.0, 0.0, -1.0);
	float3 sh = s0 + ds * tBack;
	float2 uv = sh.xy * 0.5 + 0.5;
	float zh = depth.read(uint2(clamp(a + d * tBack, float2(0.0), top)));
	float wh = zh > 0.0 ? B / max(zh + A, 1e-7) : SHADE_WATER_SKY_W;
	float wr = B / max(sh.z + A, 1e-7);
	float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
	float bf = smoothstep(0.0, 0.07, uv.y) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
	bf *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.72) * 5.0), saturate(max(off, offT) * 20.0));
	if (!screenEnd) bf *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(s0.z + ds.z + A, 1e-7), 1e-3));
	return float4(clamp(uv.x, 0.5 / size.x, 1.0 - 0.5 / size.x), min(uv.y, 1.0 - 0.5 / size.y), bf, tBack);
#else
	return float4(0.0, 0.0, 0.0, -1.0);
#endif
}

#ifdef SHADE_SSR_QUAD
// The same march by the 4 pixels of a 2x2 quad together (the default: the per-pixel march above cost +1.5 ms over a lake, a
// quarter of that here): they trace ONE ray (the quad's mean), each lane c doing a quarter of every level's reads (the intervals
// and samples with index = c mod 4), sharing what it found as bit masks (1 bit per interval: in front / behind; per sample: behind)
// through quad shuffles; the walk over the masks is the same in the four lanes (so every lane takes every branch around a
// shuffle together). 12 depth samples per 16-pixel interval instead of 9 (3 per lane; 1.5 pixels apart). Returns the shared hit
// (w + 10 for a crossing behind something standing in: it is not on the ray); each pixel then reads it along its own ray
// (shadeSsrT). Must be called by all four lanes with the same ray.
static float4 shadeSsrTraceQuad(float3 s0, float3 ds, bool screenEnd, float yFloor, int c, constant ShadeFrame &f, depth2d<float> depth, texture2d<float> pyr) {
	float2 tex = float2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float A = f.proj[2][2], B = f.proj[3][2];
	float2 a = (s0.xy * 0.5 + 0.5) * size, d = ds.xy * 0.5 * size; // the ray in pixels: a + d t
	float2 top = size - 1.0;
	int n0 = clamp(int(ceil(length(d) * (1.0 / 128.0))), 1, SHADE_SSRH_N0);
	uint org = uint((int(tex.y) + 15) / 16); // the 128-pixel blocks' first row
	float inv0 = 1.0 / float(n0), inv1 = inv0 * 0.125, inv2 = inv1 * (1.0 / 11.0);
	float wStart = B / max(s0.z + A, 1e-7);
	float zFg = ds.z <= 0.0 ? (B / max(wStart - 0.15, 0.05) - A) : 2.0;
	// the 128-pixel intervals: bit i of mF = the ray is in front of everything around interval i (or all of it is too low), of mB =
	// behind everything around it
	uint mF = 0u, mB = 0u;
	for (int i = c; i < n0; i += 4) {
		float ta = float(i) * inv0;
		float za = s0.z + ds.z * ta, zb = za + ds.z * inv0;
		float2 r0 = shadeSsrhRange128(pyr, clamp(a + d * (ta + 0.5 * inv0), float2(0.0), top), org);
		if (min(za, zb) > r0.x || r0.x <= 0.0) mF |= 1u << uint(i);
		else if (max(za, zb) < r0.y) mB |= 1u << uint(i);
	}
	mF = shadeQuadOr(mF);
	mB = shadeQuadOr(mB);
	bool front = true; // the ray is in front of the scene where the walk stands
	bool done = false;
#if SHADE_SSR_BEHIND
	float tBack = -1.0;
#endif
	float3 res = 0.0;
	int budget = SHADE_SSRH_BUDGET;
	for (int i = 0; i < n0 && !done && budget > 0; i++) {
		if (((mF >> uint(i)) & 1u) != 0u) { front = true; continue; }
		if (((mB >> uint(i)) & 1u) != 0u && !front) continue;
		float ta = float(i) * inv0;
		uint f1 = 0u, b1 = 0u; // the same for its eight 16-pixel intervals
		for (int j = c; j < 8; j += 4) {
			float t1 = ta + float(j) * inv1;
			float z1a = s0.z + ds.z * t1, z1b = z1a + ds.z * inv1;
			float2 r1 = shadeSsrhRange16(pyr, clamp(a + d * (t1 + 0.5 * inv1), float2(0.0), top));
			if (min(z1a, z1b) > r1.x || r1.x <= 0.0) f1 |= 1u << uint(j);
			else if (max(z1a, z1b) < r1.y) b1 |= 1u << uint(j);
		}
		uint masks = shadeQuadOr(f1 | (b1 << 8u));
		f1 = masks & 0xffu;
		b1 = masks >> 8u;
		for (int j = 0; j < 8 && !done && budget > 0; j++) {
			if (((f1 >> uint(j)) & 1u) != 0u) { front = true; continue; }
			if (((b1 >> uint(j)) & 1u) != 0u && !front) continue;
			budget--;
#ifdef SHADE_PRICE_NOFINE
			continue;
#endif
			float t1 = ta + float(j) * inv1;
			// 12 samples from its start to its end: bit k = the ray is behind the depth copy at sample k
			float zl[3];
			uint bh = 0u;
			for (int m = 0; m < 3; m++) {
				int k = 4 * m + c;
				float t = t1 + float(k) * inv2;
				zl[m] = depth.read(uint2(clamp(a + d * t, float2(0.0), top)));
				if (zl[m] > 0.0 && zl[m] <= zFg && s0.z + ds.z * t <= zl[m]) bh |= 1u << uint(k); // (never behind sky or foreground occluder)
			}
			uint mb = shadeQuadOr(bh);
			// the samples where it went from in front to behind (before sample 0: where the walk stood)
			uint cross = mb & ~((mb << 1u) | (front ? 0u : 1u)) & 0xfffu;
			while (cross != 0u && !done) {
				int k = int(ctz(cross));
				cross &= cross - 1u;
				float t = t1 + float(k) * inv2;
				float4 ev = float4(0.0); // from the lane that read sample k: uv, fade, 1 a hit / 2 it passed behind something
				if ((k & 3) == c) {
					float zk = zl[k >> 2], zr = s0.z + ds.z * t;
					if (shadeSsrhY(a + d * t, zk, size, f) >= yFloor) {
						float wh = B / max(zk + A, 1e-7), wr = B / max(zr + A, 1e-7);
						float stepW = abs(wr - B / max(zr - ds.z * inv2 + A, 1e-7));
						float thick = min(float(SHADE_SSRH_THICK), 0.25 * wh + 0.15) + 0.03 * wh + stepW * SHADE_SSR_THICK_K;
#if SHADE_SSR_BEHIND
						bool big = true;
#endif
#ifdef SHADE_SSRH_THIN
						float thin = shadeSsrhThin(wh, wh, stepW);
						if (wr - wh > thin && wh < SHADE_SSRH_THIN_W && shadeSsrhSmall(depth, a + d * t, d / max(length(d), 1e-6), wh, 0.5 * size.y * abs(f.proj[1][1]), top, A, B)) {
							thick = thin;
#if SHADE_SSR_BEHIND
							big = false;
#endif
						}
#endif
						if (wr - wh < thick) {
							float tH = t;
							if (k > 0) { // on one surface: where the ray meets it between the two samples (their secant)
								float zp = depth.read(uint2(clamp(a + d * (t - inv2), float2(0.0), top)));
								if (zp > 0.0 && abs(B / max(zp + A, 1e-7) - wh) < thick) {
									float dA = zr - ds.z * inv2 - zp, dB = zk - zr;
									tH = t - inv2 * saturate(dB / max(dA + dB, 1e-12));
								}
							}
							float3 sh = s0 + ds * tH;
							float2 uv = sh.xy * 0.5 + 0.5;
							float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
							float fade = smoothstep(0.0, 0.07, uv.y) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
							fade *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.72) * 5.0), saturate(max(off, offT) * 20.0));
#if !SHADE_SSR_BEHIND
							fade *= 1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick);
#endif
							if (!screenEnd) fade *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(s0.z + ds.z + A, 1e-7), 1e-3));
							ev = float4(clamp(uv.x, 0.5 / size.x, 1.0 - 0.5 / size.x), min(uv.y, 1.0 - 0.5 / size.y), fade, 1.0);
						}
#if SHADE_SSR_BEHIND
						else if (big && wh > wStart) ev.w = 2.0;
#endif
					}
				}
				ev = shadeQuadSum(ev);
				if (ev.w > 0.5 && ev.w < 1.5) {
					res = ev.xyz;
					done = true;
				}
#if SHADE_SSR_BEHIND
				else if (ev.w > 1.5 && tBack < 0.0) tBack = t;
#endif
			}
			front = ((mb >> 11u) & 1u) == 0u;
		}
	}
	if (done) return float4(res, 1.0);
#if SHADE_SSR_BEHIND
	if (tBack < 0.0) return float4(0.0, 0.0, 0.0, -1.0);
	float3 sh = s0 + ds * tBack;
	float2 uv = sh.xy * 0.5 + 0.5;
	float zh = depth.read(uint2(clamp(a + d * tBack, float2(0.0), top)));
	float wh = zh > 0.0 ? B / max(zh + A, 1e-7) : SHADE_WATER_SKY_W;
	float wr = B / max(sh.z + A, 1e-7);
	float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
	float bf = smoothstep(0.0, 0.07, uv.y) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
	bf *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.72) * 5.0), saturate(max(off, offT) * 20.0));
	if (!screenEnd) bf *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(s0.z + ds.z + A, 1e-7), 1e-3));
	return float4(clamp(uv.x, 0.5 / size.x, 1.0 - 0.5 / size.x), min(uv.y, 1.0 - 0.5 / size.y), bf, 11.0);
#else
	return float4(0.0, 0.0, 0.0, -1.0);
#endif
}

#if defined(SHADE_SSRH_OWN) && defined(SHADE_SSRH_THIN)
// After shadeSsrTraceQuadOwn, for the few hits it flagged (far behind what they hit, near the camera) and for stand-ins: where
// that thing is small (shadeSsrhSmall: a particle, a dropped item) the ray only passed behind it, so it goes on along its segment
// from there, coarsely (8 pixels a step, growing 12 % a step, up to 32 steps; a crossing placed by two halvings), to what it
// really meets; a small stand-in is dropped. hit as shadeSsrTraceQuadOwn returns it, and returned so. Called from shadeSsrResolve
// (the one cold call at the end), once per flagged pixel.
static inline float4 shadeSsrhPast(float4 hit, float3 so, float3 dso, bool screenEnd, float yFloor, constant ShadeFrame &f, depth2d<float> depth) {
	float2 tex = float2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float A = f.proj[2][2], B = f.proj[3][2];
	float2 ao = (so.xy * 0.5 + 0.5) * size, dox = dso.xy * 0.5 * size;
	float2 top = size - 1.0;
	float len = length(dox);
	if (len < 1.0) return hit;
	float2 dir = dox / len;
	float pxB = 0.5 * size.y * abs(f.proj[1][1]);
	float z0 = depth.read(uint2(clamp(ao + dox * hit.x, float2(0.0), top)));
	if (z0 <= 0.0) return hit;
	float w0 = B / max(z0 + A, 1e-7);
	if (w0 >= SHADE_SSRH_THIN_W || !shadeSsrhSmall(depth, ao + dox * hit.x, dir, w0, pxB, top, A, B)) return hit;
	if (hit.w > 5.0) return float4(0.0, 0.0, 0.0, -1.0); // (a small thing does not stand in)
	float wStart = B / max(so.z + A, 1e-7);
	float zFg = dso.z <= 0.0 ? (B / max(wStart - 0.15, 0.05) - A) : 2.0;
	bool front = false; // behind the small thing
	float t = hit.x, st = 8.0 / len;
	for (int i = 0; i < 32; i++) {
		float tp = t;
		t += st;
		st *= 1.12;
		if (t >= 1.0) break;
		float zk = depth.read(uint2(clamp(ao + dox * t, float2(0.0), top)));
		bool bk = zk > 0.0 && zk <= zFg && so.z + dso.z * t <= zk;
		if (bk && front) {
			float lo = tp, hi = t;
			for (int m = 0; m < 2; m++) {
				float tm = 0.5 * (lo + hi);
				float zm = depth.read(uint2(clamp(ao + dox * tm, float2(0.0), top)));
				if (zm > 0.0 && zm <= zFg && so.z + dso.z * tm <= zm) { hi = tm; zk = zm; }
				else lo = tm;
			}
			float zr = so.z + dso.z * hi;
			float wh = B / max(zk + A, 1e-7), wr = B / max(zr + A, 1e-7);
			float stepW = abs(wr - B / max(so.z + dso.z * lo + A, 1e-7));
			float thick = min(float(SHADE_SSRH_THICK), 0.25 * wh + 0.15) + 0.03 * wh + stepW * SHADE_SSR_THICK_K;
			if (shadeSsrhY(ao + dox * hi, zk, size, f) >= yFloor && wr - wh < thick
			    && !(wh < SHADE_SSRH_THIN_W && wr - wh > shadeSsrhThin(wh, wh, stepW) && shadeSsrhSmall(depth, ao + dox * hi, dir, wh, pxB, top, A, B))) {
				float3 sh = so + dso * hi;
				float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
				float fade = smoothstep(0.0, 0.07, sh.y * 0.5 + 0.5) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
				fade *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.72) * 5.0), saturate(max(off, offT) * 20.0));
#if !SHADE_SSR_BEHIND
				fade *= 1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick);
#endif
				if (!screenEnd) fade *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(so.z + dso.z + A, 1e-7), 1e-3));
				return float4(hi, fade, 0.0, 1.0);
			}
		}
		front = !bk;
	}
	return float4(0.0, 0.0, 0.0, -1.0);
}
#endif

#ifdef SHADE_SSRH_OWN
// The quad's search, each pixel's own hit (mcopt.shade.water.ssrOwn, the default): which intervals to open is decided together on
// the quad's mean ray as above (the blocks around an interval cover the four rays), but in an opened 16-pixel interval every
// pixel samples the depth copy along ITS OWN ray (so, dso: its own screen segment; 12 samples, 1.5 pixels apart) and finds its
// own crossing: mirrored silhouettes are decided per pixel, not for a 2x2 block at once (with moving ripples the shared hit
// flipped four pixels together: 0.47 % of the still pond's pixels kept flickering against 0.13 % traced per pixel, 2026-11-09),
// and no pixel has to re-aim a shared hit. ownOk: this pixel has a ray. Returns its hit as shadeSsrTrace does (w 11: a crossing
// behind something standing in).
static float4 shadeSsrTraceQuadOwn(float3 s0, float3 ds, float3 so, float3 dso, bool ownOk, bool screenEnd, float yFloor, int c, constant ShadeFrame &f,
                                   depth2d<float> depth, texture2d<float> pyr, bool devL0 = false) {
	float2 tex = float2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float A = f.proj[2][2], B = f.proj[3][2];
	float2 a = (s0.xy * 0.5 + 0.5) * size, d = ds.xy * 0.5 * size;     // the quad's ray in pixels: a + d t
	float2 ao = (so.xy * 0.5 + 0.5) * size, dox = dso.xy * 0.5 * size; // this pixel's
	float2 top = size - 1.0;
	// (2.0.1 fix + opt) conservative quad-wide Z and XY bounds across all 4 lanes: prevents pyramid culling on the mean ray from
	// skipping 16-px / 128-px intervals where an individual rippled lane's ray crosses a tree crown or house roof, while 2-corner
	// L0 bounds and two 4-read batched per-lane L1 passes still reject 100% of empty sky without a float2[8] register spill.
	float z0Lo = shadeQuadMin(ownOk ? so.z : s0.z), z0Hi = shadeQuadMax(ownOk ? so.z : s0.z);
	float dzLo = shadeQuadMin(ownOk ? so.z + dso.z : s0.z + ds.z) - z0Lo;
	float dzHi = shadeQuadMax(ownOk ? so.z + dso.z : s0.z + ds.z) - z0Hi;
	float2 p1Own = ownOk ? (ao + dox) : (a + d);
	float2 p1Lo = float2(shadeQuadMin(p1Own.x), shadeQuadMin(p1Own.y));
	float2 p1Hi = float2(shadeQuadMax(p1Own.x), shadeQuadMax(p1Own.y));
	float2 p1Mid = (p1Lo + p1Hi) * 0.5;
	float spread1 = max(p1Hi.x - p1Lo.x, p1Hi.y - p1Lo.y);
	float maxLen = shadeQuadMax(max(length(d), ownOk ? length(dox) : 0.0));
	int n0 = clamp(int(ceil(maxLen * (1.0 / 128.0))), 1, SHADE_SSRH_N0);
	uint org = uint((int(tex.y) + 15) / 16); // the 128-pixel blocks' first row
	float inv0 = 1.0 / float(n0), inv1 = inv0 * 0.125, inv2 = inv1 * 0.125;
	float wStart = B / max(so.z + A, 1e-7);
	// (2.0.1 fix) foreground occluders strictly closer to the eye than the water (grass blades, wooden piers) cannot be hit by a
	// receding reflected ray: ignoring them prevents dark vertical silhouettes beneath foreground grass and pier edges
	float zFg = dso.z <= 0.0 ? (B / max(wStart - 0.15, 0.05) - A) : 2.0;
	uint mF = 0u, mB = 0u;
	for (int i = c; i < n0; i += 4) {
		float ta = float(i) * inv0, tm = ta + 0.5 * inv0;
		float sp = spread1 * tm;
		if (sp > 256.0) continue; // extreme grazing spread beyond two 128px padded blocks: open conservatively
		float zaLo = z0Lo + dzLo * ta, zbLo = zaLo + dzLo * inv0;
		float zaHi = z0Hi + dzHi * ta, zbHi = zaHi + dzHi * inv0;
		float2 r0;
		if (sp <= 128.0) {
			r0 = shadeSsrhRange128(pyr, clamp(mix(a, p1Mid, tm), float2(0.0), top), org);
		} else {
			float2 r0a = shadeSsrhRange128(pyr, clamp(mix(a, p1Lo, tm), float2(0.0), top), org);
			float2 r0b = shadeSsrhRange128(pyr, clamp(mix(a, p1Hi, tm), float2(0.0), top), org);
			r0 = float2(max(r0a.x, r0b.x), min(r0a.y, r0b.y));
		}
		if (min(zaLo, zbLo) > r0.x || r0.x <= 0.0) mF |= 1u << uint(i);
		else if (max(zaHi, zbHi) < r0.y) mB |= 1u << uint(i);
	}
	mF = shadeQuadOr(mF);
	mB = shadeQuadOr(mB);
#ifdef SHADE_PRICE_NOL1
	return float4(0.0, 0.0, 0.0, -1.0);
#endif
	if (devL0) return float4(0.0, 0.0, 0.0, -1.0); // (1.2.9 pricing, devSsr 2)
	uint all0 = n0 >= 32 ? ~0u : ((1u << uint(n0)) - 1u);
	if (mF == all0) return float4(0.0, 0.0, 0.0, -1.0);
	bool front = true;   // this pixel's ray is in front of the scene where the walk stands
	bool done = !ownOk;  // this pixel has its answer
	bool all = false;    // every pixel of the quad has
#if SHADE_SSR_BEHIND
	float tBack = -1.0;
#endif
	float3 res = 0.0;
	int budget = SHADE_SSRH_BUDGET;
	for (int i = 0; i < n0 && !all && budget > 0; i++) {
		if (((mF >> uint(i)) & 1u) != 0u) { front = true; continue; }
		if (((mB >> uint(i)) & 1u) != 0u && shadeQuadOr(uint(front && !done)) == 0u) continue; // behind everything, and no pixel was in front
		float ta = float(i) * inv0;
		bool perLaneL1 = spread1 * (ta + inv0) > 16.0;
		uint f1 = 0u, b1 = 0u;
		if (!perLaneL1) {
			for (int j = c; j < 8; j += 4) {
				float t1 = ta + float(j) * inv1, tm1 = t1 + 0.5 * inv1;
				float z1aLo = z0Lo + dzLo * t1, z1bLo = z1aLo + dzLo * inv1;
				float z1aHi = z0Hi + dzHi * t1, z1bHi = z1aHi + dzHi * inv1;
				float2 r1 = shadeSsrhRange16(pyr, clamp(mix(a, p1Mid, tm1), float2(0.0), top));
				if (min(z1aLo, z1bLo) > r1.x || r1.x <= 0.0) f1 |= 1u << uint(j);
				else if (max(z1aHi, z1bHi) < r1.y) b1 |= 1u << uint(j);
			}
			uint masks = shadeQuadOr(f1 | (b1 << 8u));
			f1 = masks & 0xffu;
			b1 = masks >> 8u;
			if (f1 == 0xffu) { front = true; continue; }
		} else if (!done) {
			// (2.0.1 opt) spread quad: two 4-read batches (no float2[8] array) keeps live registers low while hiding latency
			float z1a = so.z + dso.z * ta, dz1 = dso.z * inv1;
			float2 q0 = shadeSsrhRange16(pyr, clamp(ao + dox * (ta + 0.5 * inv1), float2(0.0), top));
			float2 q1 = shadeSsrhRange16(pyr, clamp(ao + dox * (ta + 1.5 * inv1), float2(0.0), top));
			float2 q2 = shadeSsrhRange16(pyr, clamp(ao + dox * (ta + 2.5 * inv1), float2(0.0), top));
			float2 q3 = shadeSsrhRange16(pyr, clamp(ao + dox * (ta + 3.5 * inv1), float2(0.0), top));
			float z1b = z1a + dz1;
			if (min(z1a, z1b) > q0.x || q0.x <= 0.0) f1 |= 1u; else if (max(z1a, z1b) < q0.y) b1 |= 1u;
			z1a = z1b; z1b += dz1;
			if (min(z1a, z1b) > q1.x || q1.x <= 0.0) f1 |= 2u; else if (max(z1a, z1b) < q1.y) b1 |= 2u;
			z1a = z1b; z1b += dz1;
			if (min(z1a, z1b) > q2.x || q2.x <= 0.0) f1 |= 4u; else if (max(z1a, z1b) < q2.y) b1 |= 4u;
			z1a = z1b; z1b += dz1;
			if (min(z1a, z1b) > q3.x || q3.x <= 0.0) f1 |= 8u; else if (max(z1a, z1b) < q3.y) b1 |= 8u;
			float2 q4 = shadeSsrhRange16(pyr, clamp(ao + dox * (ta + 4.5 * inv1), float2(0.0), top));
			float2 q5 = shadeSsrhRange16(pyr, clamp(ao + dox * (ta + 5.5 * inv1), float2(0.0), top));
			float2 q6 = shadeSsrhRange16(pyr, clamp(ao + dox * (ta + 6.5 * inv1), float2(0.0), top));
			float2 q7 = shadeSsrhRange16(pyr, clamp(ao + dox * (ta + 7.5 * inv1), float2(0.0), top));
			z1a = z1b; z1b += dz1;
			if (min(z1a, z1b) > q4.x || q4.x <= 0.0) f1 |= 16u; else if (max(z1a, z1b) < q4.y) b1 |= 16u;
			z1a = z1b; z1b += dz1;
			if (min(z1a, z1b) > q5.x || q5.x <= 0.0) f1 |= 32u; else if (max(z1a, z1b) < q5.y) b1 |= 32u;
			z1a = z1b; z1b += dz1;
			if (min(z1a, z1b) > q6.x || q6.x <= 0.0) f1 |= 64u; else if (max(z1a, z1b) < q6.y) b1 |= 64u;
			z1a = z1b; z1b += dz1;
			if (min(z1a, z1b) > q7.x || q7.x <= 0.0) f1 |= 128u; else if (max(z1a, z1b) < q7.y) b1 |= 128u;
		} else {
			f1 = 0xffu;
		}
		if (perLaneL1 && shadeQuadOr(uint(!done && f1 != 0xffu)) == 0u) { front = true; continue; }
		for (int j = 0; j < 8 && !all && budget > 0; j++) {
			bool laneOpen;
			if (!perLaneL1) {
				if (((f1 >> uint(j)) & 1u) != 0u) { front = true; continue; }
				if (((b1 >> uint(j)) & 1u) != 0u && shadeQuadOr(uint(front && !done)) == 0u) continue;
				laneOpen = !done;
			} else {
				bool lF = ((f1 >> uint(j)) & 1u) != 0u;
				bool lB = ((b1 >> uint(j)) & 1u) != 0u;
				if (lF) front = true;
				laneOpen = !done && !lF && (!lB || front);
				if (shadeQuadOr(uint(laneOpen)) == 0u) continue;
			}
			budget--;
#ifdef SHADE_PRICE_NOFINE
			if (false) {
#else
			if (laneOpen) {
#endif
				float t1 = ta + float(j) * inv1;
				// (2.0.1 opt) 8 midpoint samples in two parallel 4-read batches without a float[12] register array: bit k = behind scene
				float dt0 = t1 + 0.5 * inv2;
				float zr0 = so.z + dso.z * dt0, dzr = dso.z * inv2;
				float z0 = depth.read(uint2(clamp(ao + dox * dt0, float2(0.0), top)));
				float z1 = depth.read(uint2(clamp(ao + dox * (dt0 + inv2), float2(0.0), top)));
				float z2 = depth.read(uint2(clamp(ao + dox * (dt0 + 2.0 * inv2), float2(0.0), top)));
				float z3 = depth.read(uint2(clamp(ao + dox * (dt0 + 3.0 * inv2), float2(0.0), top)));
				uint bh = uint(z0 > 0.0 && z0 <= zFg && zr0 <= z0)
				        | (uint(z1 > 0.0 && z1 <= zFg && zr0 + dzr <= z1) << 1u)
				        | (uint(z2 > 0.0 && z2 <= zFg && zr0 + 2.0 * dzr <= z2) << 2u)
				        | (uint(z3 > 0.0 && z3 <= zFg && zr0 + 3.0 * dzr <= z3) << 3u);
				float z4 = depth.read(uint2(clamp(ao + dox * (dt0 + 4.0 * inv2), float2(0.0), top)));
				float z5 = depth.read(uint2(clamp(ao + dox * (dt0 + 5.0 * inv2), float2(0.0), top)));
				float z6 = depth.read(uint2(clamp(ao + dox * (dt0 + 6.0 * inv2), float2(0.0), top)));
				float z7 = depth.read(uint2(clamp(ao + dox * (dt0 + 7.0 * inv2), float2(0.0), top)));
				bh |= (uint(z4 > 0.0 && z4 <= zFg && zr0 + 4.0 * dzr <= z4) << 4u)
				    | (uint(z5 > 0.0 && z5 <= zFg && zr0 + 5.0 * dzr <= z5) << 5u)
				    | (uint(z6 > 0.0 && z6 <= zFg && zr0 + 6.0 * dzr <= z6) << 6u)
				    | (uint(z7 > 0.0 && z7 <= zFg && zr0 + 7.0 * dzr <= z7) << 7u);
				// the samples where it went from in front to behind (before sample 0: where the walk stood): mostly none or one
				uint cross = bh & ~((bh << 1u) | (front ? 0u : 1u)) & 0xffu;
#ifdef SHADE_PRICE_NOCROSS
				cross = 0u;
#endif
				while (cross != 0u) {
					int k = int(ctz(cross));
					cross &= cross - 1u;
					float t = dt0 + float(k) * inv2;
					float zr = so.z + dso.z * t;
					float zk = depth.read(uint2(clamp(ao + dox * t, float2(0.0), top)));
					if (shadeSsrhY(ao + dox * t, zk, size, f) < yFloor) continue;
					float wh = B / max(zk + A, 1e-7), wr = B / max(zr + A, 1e-7);
					float stepW = abs(wr - B / max(zr - dzr + A, 1e-7));
					// Near-camera thickness scales with distance (reaches full SHADE_SSRH_THICK by ~7.4 blocks)
					float thick = min(float(SHADE_SSRH_THICK), 0.25 * wh + 0.15) + 0.03 * wh + stepW * SHADE_SSR_THICK_K;
					if (wr - wh < thick) {
						float zp = k > 0 ? depth.read(uint2(clamp(ao + dox * (t - inv2), float2(0.0), top))) : zk;
						float tH = t;
#ifdef SHADE_SSRH_THIN
						bool sus = wh < SHADE_SSRH_THIN_W && wr - wh > shadeSsrhThin(wh, zp > 0.0 ? B / max(zp + A, 1e-7) : 1e9, stepW);
#else
						bool sus = false;
#endif
						if (!sus && k > 0 && zp > 0.0 && abs(B / max(zp + A, 1e-7) - wh) < thick) { // one surface: the secant
							float dA = zr - dzr - zp, dB = zk - zr;
							tH = t - inv2 * saturate(dB / max(dA + dB, 1e-12));
						}
						float3 sh = so + dso * tH;
						float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
						float fade = smoothstep(0.0, 0.07, sh.y * 0.5 + 0.5) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
						fade *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.72) * 5.0), saturate(max(off, offT) * 20.0));
#if !SHADE_SSR_BEHIND
						fade *= 1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick);
#endif
						if (!screenEnd) fade *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(so.z + dso.z + A, 1e-7), 1e-3));
						res = float3(tH, fade, float(sus));
						done = true;
						break;
					}
#if SHADE_SSR_BEHIND
					if (tBack < 0.0 && wh > wStart) tBack = t;
#endif
				}
				front = ((bh >> 7u) & 1u) == 0u;
			}
			all = shadeQuadOr(uint(!done)) == 0u;
		}
	}
	// x the hit's place on the pixel's segment (so + dso x), y its weight, z 1 = near-camera suspect or stand-in for shadeSsrhPast
	if (done && ownOk) return float4(res, 1.0);
#if SHADE_SSR_BEHIND
	if (tBack < 0.0) return float4(0.0, 0.0, 0.0, -1.0);
	float3 sh = so + dso * tBack;
	float zh = depth.read(uint2(clamp(ao + dox * tBack, float2(0.0), top)));
	float wh = zh > 0.0 ? B / max(zh + A, 1e-7) : SHADE_WATER_SKY_W;
	float wr = B / max(sh.z + A, 1e-7);
	float off = abs(sh.x) - 1.0, offT = sh.y - 1.0;
	float bf = smoothstep(0.0, 0.07, sh.y * 0.5 + 0.5) * mix(1.0, SHADE_SSR_SIDE_END, saturate(off / SHADE_SSR_SIDE) * saturate(off / SHADE_SSR_SIDE)) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
	bf *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.72) * 5.0), saturate(max(off, offT) * 20.0));
	if (!screenEnd) bf *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(so.z + dso.z + A, 1e-7), 1e-3));
	return float4(tBack, bf, float(wh < SHADE_SSRH_THIN_W), 11.0);
#else
	return float4(0.0, 0.0, 0.0, -1.0);
#endif
}
#endif
#endif
#endif

// The colour (radiance before exposure) at uv over the rendered rect of the copies: from last frame's finished HDR world
// when the caller gives one (prevExposure > 0; reprojected through the depth copy's point with prevViewProj, so it holds
// clouds, translucents and post-VL light too), else from this frame's opaque scene copy.
// M2 HDR: last frame's image is taken before the final pass, which adds the height haze and mist from depth (E06). A
// point read from it (camera-relative p, not the sky) gets that haze here, so mirrored clouds and far shores match what
// the eye sees on screen (without it, clouds the haze brightens on screen mirror as dark "mud slicks" at sunset).
// (FT2.7, audit idx 33) only over the leg from the reflecting surface o to the point (from o's height): the final pass hazes the
// water pixel itself from the camera (the water writes depth), so a haze from the camera here counted that leg twice and far
// shores mirrored milkier than the shores themselves.
static inline float3 shadeWaterHazed(float3 c, float3 p, float3 o, constant ShadeFrame &f, constant ShadeLook *L) {
	float3 s = p - o;
	if (L == nullptr || !shadeFeature(*L, SHADE_FEATURE_HAZE) || f.flags.x != SHADE_DIM_OVERWORLD || f.fogColor.a >= 0.5 || dot(s, s) <= 4.0) return c;
	float3 T;
	float3 S = shadeHazeInscatterFrom(s, f.cameraBlock.y + f.cameraFract.y + o.y, f, *L, 1.0, T);
	return c * T + S;
}

// (candidate 8) Last frame's image at uv over the footprint (fx, fy): the steps (uv units) to where the neighbouring pixels' mirrored
// rays hit. A ripple that squeezes the mirrored image makes neighbouring water pixels read points several pixels apart: one tap
// each is a point sample of a minified image, which shimmers as the ripples or the eye move (the reflections' flicker while walking,
// running and jumping, more with every ripple). Where the hits are over 1.5 pixels apart the pixel reads the 4 points a quarter of
// the way to its neighbours (a rotated grid: together the pixels cover the mirrored image without gaps or overlap); a flat mirror
// keeps its one tap and its sharpness.
static inline float3 shadeWaterPrevTaps(texture2d<half> prev, float2 uvp, float2 fx, float2 fy, bool wide,
                                        constant ShadeLook *L = nullptr, constant ShadeResources *R = nullptr) {
	if (!wide) return float3(prev.sample(shadeWaterLinear, uvp).rgb);
	float2 a = 0.375 * fx + 0.125 * fy, b = 0.125 * fx - 0.375 * fy;
	// (2.0.1 fix + opt) depth-aware footprint filter with all 5 prevDepth reads issued in parallel before checks
	if (L != nullptr && R != nullptr && L->ssr.y > 0.5) {
		constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
		float2 p0 = uvp + a, p1 = uvp - a, p2 = uvp + b, p3 = uvp - b;
		float d0 = float(R->prevDepth.sample(nearest, uvp).r);
		float d1 = float(R->prevDepth.sample(nearest, p0).r);
		float d2 = float(R->prevDepth.sample(nearest, p1).r);
		float d3 = float(R->prevDepth.sample(nearest, p2).r);
		float d4 = float(R->prevDepth.sample(nearest, p3).r);
		bool sky0 = d0 > 60000.0;
		float tol = 0.15 * d0 + 1.5;
		bool ok0 = sky0 ? (d1 > 60000.0) : (d1 < 60000.0 && abs(d1 - d0) < tol);
		bool ok1 = sky0 ? (d2 > 60000.0) : (d2 < 60000.0 && abs(d2 - d0) < tol);
		bool ok2 = sky0 ? (d3 > 60000.0) : (d3 < 60000.0 && abs(d3 - d0) < tol);
		bool ok3 = sky0 ? (d4 > 60000.0) : (d4 < 60000.0 && abs(d4 - d0) < tol);
		if (ok0 && ok1 && ok2 && ok3) {
			half3 c = prev.sample(shadeWaterLinear, p0).rgb + prev.sample(shadeWaterLinear, p1).rgb
				+ prev.sample(shadeWaterLinear, p2).rgb + prev.sample(shadeWaterLinear, p3).rgb;
			return float3(c) * 0.25;
		}
		half3 acc = 0.0h;
		half wsum = 0.0h;
		if (ok0) { acc += prev.sample(shadeWaterLinear, p0).rgb; wsum += 1.0h; }
		if (ok1) { acc += prev.sample(shadeWaterLinear, p1).rgb; wsum += 1.0h; }
		if (ok2) { acc += prev.sample(shadeWaterLinear, p2).rgb; wsum += 1.0h; }
		if (ok3) { acc += prev.sample(shadeWaterLinear, p3).rgb; wsum += 1.0h; }
		if (wsum > 0.5h) return float3(acc / wsum);
		return float3(prev.sample(shadeWaterLinear, uvp).rgb);
	}
	half3 c = prev.sample(shadeWaterLinear, uvp + a).rgb + prev.sample(shadeWaterLinear, uvp - a).rgb
		+ prev.sample(shadeWaterLinear, uvp + b).rgb + prev.sample(shadeWaterLinear, uvp - b).rgb;
	return float3(c) * 0.25;
}

// known: the hit's camera-relative point is given (pwKnown: the exact march's hit on its ray), not read back from the depth copy
static inline float3 shadeWaterHitColorCore(float2 uv, float3 o, float exposure, float prevExposure, constant ShadeFrame &f, constant ShadeLook *L, texture2d<half> scene,
                                 depth2d<float> depth, texture2d<half> prev, float2 fx = float2(0.0), float2 fy = float2(0.0), bool wide = false,
                                 bool known = false, float3 pwKnown = float3(0.0), constant ShadeResources *R = nullptr) {
	float2 tex = float2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	if (prevExposure > 0.0) {
		float z = 1.0;
		float3 pw = pwKnown;
		if (!known) {
			z = depth.read(uint2(clamp(uv * size, float2(0.0), size - 1.0)));
			float4 wp = f.invViewProj * float4(uv * 2.0 - 1.0, z, 1.0);
			pw = wp.xyz / wp.w;
		}
		// (FT2.8, audit idx 35) last frame's image is the TAA history: steady, unjittered (as the puddles read it)
		float4 pc = (L != nullptr ? L->prevViewProjNoJitter : f.prevViewProj) * float4(pw, 1.0);
		float2 uvp = pc.xy / pc.w * 0.5 + 0.5;
		// (candidate 7) no vertical blur of the edge column's colour (tried for the side streaks while turning, research-ssr-edges.md):
		// its taps 2 % above and below landed on other surfaces (the shore's sunlit grass) and drew bright green patches on the water at
		// the sides looking down 35 degrees (bisect gbe / gbn, 2026-11-06)
#ifdef SHADE_WATER_EDGE_REFL
		// (candidate 7) last frame's image faded into this frame's copy over 2 % of the height just OUTSIDE its frame (its edge read
		// clamped; Unreal, HDRP and Godot fade by the hit's previous-frame position), not switched at the border: the switch was a seam
		// sweeping across the reflection while turning. Not inside the frame: this frame's copy is the opaque scene BEFORE the water,
		// so an edge-column hit read there showed the pond's sunlit bottom through it (bright green patches at the sides looking
		// down 20-35 degrees, ld7d / gb7d 2026-11-06), where last frame's image shows the water.
		float e = pc.w > 0.0 ? saturate(1.0 + min(min(uvp.x, 1.0 - uvp.x), min(uvp.y, 1.0 - uvp.y)) / 0.02) : 0.0;
		float3 cp = e > 0.0 ? shadeWaterPrevTaps(prev, uvp, fx, fy, wide, L, R) / prevExposure : float3(0.0);
		if (e < 1.0) {
			// FT1.2: where last frame did not see the point (the side the camera turns toward; SSR's edge-column hits past a side)
			// this frame's opaque copy, hazed like the hits read from last frame (both are taken before the final pass's haze).
			// Unhazed, the far shore and the render distance's fog band mirrored darker and clearer there: a hard slanted seam
			// on the water that swept along while turning (recording rf1-base)
			float3 cs = shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, uv * size / tex).rgb, exposure);
			cp = mix(cs, cp, e);
		}
		return z > 0.0 ? shadeWaterHazed(cp, pw, o, f, L) : cp; // (FT2.8, idx 34: the sky on screen gets no haze)
#else
		if (pc.w > 0.0 && all(uvp > 0.0) && all(uvp < 1.0)) {
			float3 cp = shadeWaterPrevTaps(prev, uvp, fx, fy, wide, L, R) / prevExposure;
			return z > 0.0 ? shadeWaterHazed(cp, pw, o, f, L) : cp; // (FT2.8, idx 34: the sky on screen gets no haze)
		}
#endif
	}
	return shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, uv * size / tex).rgb, exposure);
}
// (candidate 7's march and the glossy translucents) the same as a call: only pixels with a hit pay for it
static SHADE_COLD float3 shadeWaterHitColor(float2 uv, float3 o, float exposure, float prevExposure, constant ShadeFrame &f, constant ShadeLook *L, texture2d<half> scene,
                                 depth2d<float> depth, texture2d<half> prev) {
	return shadeWaterHitColorCore(uv, o, exposure, prevExposure, f, L, scene, depth, prev);
}

// The sky in the reflected direction r: the atmosphere LUT, or (prevExposure > 0) the rendered sky where r points on
// screen and nothing was drawn there (depth copy = sky): with M2 that is the sky pass, the sun disc and aureole, stars and
// Milky Way, clouds, rain and Distant Horizons' LODs (which the depth copy doesn't hold), so open water mirrors the
// clouds at sunset and the far mountains. Faded into the LUT toward the screen edges. rs: the direction for the rendered
// sky (callers pass the calmer SSR direction: mirrored clouds stay readable instead of shredding into blotches).
// The rendered sky of shadeWaterSkyRefl where its direction is on screen (uv, weight wgt > 0): sky mixed toward what last frame's
// image shows there.
static inline float3 shadeWaterSkySeen(float3 sky, float2 uv, float wgt, float3 rs, float3 o, float prevExposure, bool volumetricClouds, constant ShadeFrame &f,
                                 constant ShadeLook *L, texture2d<half> lut, sampler lutS, depth2d<float> depth, texture2d<half> prev) {
	if (wgt > 0.0) {
		// what is on screen in that direction counts where it is the sky, a cloud, or terrain at the edge of the
		// render distance (all of which mirror like the sky); anything nearer isn't what the water sees in that
		// direction (a tree on a hill would ghost into the reflection where SSR missed the hill): the LUT there
		float2 size = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
		float z = depth.read(uint2(clamp(uv * size, float2(0.0), size - 1.0)));
		float3 pw = float3(0.0);
		if (z > 0.0) {
			float4 h = f.invViewProj * float4(uv * 2.0 - 1.0, z, 1.0);
			pw = h.xyz / h.w;
			bool cloud = !volumetricClouds && pw.y + f.cameraBlock.y + f.cameraFract.y > 150.0; // vanilla's cloud layer (nothing else stands that high)
			if (!cloud) wgt *= smoothstep(160.0, 320.0, shadeLinearW(z, f));
		}
		if (wgt > 0.0) {
			float4 pc = (L != nullptr ? L->prevViewProjNoJitter : f.prevViewProj) * float4(rs, 0.0); // (FT2.8, idx 35)
			float2 uvp = pc.xy / max(pc.w, 1e-4) * 0.5 + 0.5;
			float3 s = float3(prev.sample(shadeWaterLinear, saturate(uvp)).rgb) / prevExposure;
			if (z > 0.0) {
				s = shadeWaterHazed(s, pw, o, f, L);
			} else if (rs.y > 0.02 && !volumetricClouds) {
				// nothing in the opaque depth copy, but clouds (drawn after it) may be in last frame's image: where it
				// differs from the plain sky in that direction, haze it as far as the cloud layer (on screen the final
				// pass hazes clouds from the main depth; unhazed they mirror as dark slabs)
				float3 plain = shadeSkyLookup(rs, lut, lutS, f) * (L != nullptr ? shadeNightDepth(rs, f, *L) : 1.0);
				float ls = shadeLuma(plain);
				float cloudy = saturate(abs(shadeLuma(s) - ls) / max(ls, 1e-5) * 4.0);
				if (cloudy > 0.0) {
					float tc = min((192.5 - f.cameraBlock.y - f.cameraFract.y) / rs.y, 640.0);
					if (tc > 2.0) s = mix(s, shadeWaterHazed(s, rs * tc, float3(0.0), f, L), cloudy);
				}
			}
			sky = mix(sky, s, wgt);
		}
	}
	return sky;
}

// (SHADE_WATER_STARS: ShadeMsl.WATER_STARS, the water's variant while there are stars and their share is below 100. In every
// variant and skipped by a uniform, this and the far sea's part cost 1.6 ms over a sea by day: docs/dev/WATER.md)
#ifdef SHADE_WATER_STARS
// mcopt.shade.water.starRefl (percent, 100 = as released) and .starReflSoft (ShadeWater.starReflCode), packed in the fraction of
// wp.far.z: the stars' share of the rendered sky mirrored in the water. The star is the sky's own catalogue toward rs
// (shade_m2.metal shadeStarsSeen), so the sky, clouds, the moon, the land and any other bright point are left as they were.
// Only at night, and away from the moon's disc.
// Three steps, each paid only by the pixels the one before lets through. In one inlined function the compiler flattened them
// and every mirrored sky pixel paid the two reads and the catalogue: 0.27 ms on a lake at 4K, against 0.04 ms split like this
// (docs/dev/WATER.md, "Stars in the water"). 1: the caller's compare with shadeStarGate (most of a night sky stops there);
// 2: shadeWaterStarKeep, a point among its neighbours; 3: shadeWaterStarCut, the catalogue.
static __attribute__((noinline)) float3 shadeWaterStarCut(float3 scr, float3 rs, texture2d<half> lut, sampler lutS, constant ShadeFrame &f, constant ShadeLook &L,
                                                          float keep) {
	float4 atmo = shadeSkyLookupRGBA(rs, lut, lutS, f);
	float3 excess = max(scr - atmo.rgb, 0.0);
	float pixelAngle = 2.0 * atan(1.0 / max(abs(f.proj[1][1]), 1e-3)) * f.screen.w;
	float3 star = min(excess, shadeStarsSeen(rs, f, L, atmo.a, pixelAngle, 1.6));
	return scr - star * (1.0 - keep);
}

static __attribute__((noinline)) float3 shadeWaterStarKeep(float3 scr, float2 uvp, float3 rs, texture2d<half> lut, sampler lutS, texture2d<half> prev,
                                                           float prevExposure, constant ShadeFrame &f, constant ShadeLook &L, float keep) {
	keep = mix(1.0, keep, smoothstep(0.10, 0.22, -f.sunDirWorld.w));
	float rm = L.sunGeom.z;
	keep = mix(keep, 1.0, smoothstep(cos(rm * 4.0), cos(rm * 2.0), dot(rs, f.moonDirWorld.xyz)));
	if (keep >= 0.999) return scr;
	// a point: brighter than the mirrored image 4 pixels to each side (a cloud's lit edge, the moon's glow and far land are not)
	float2 px = float2(4.0 / float(prev.get_width()), 0.0);
	float side = max(shadeLuma(float3(prev.sample(shadeWaterLinear, saturate(uvp + px), level(0.0)).rgb)),
	                 shadeLuma(float3(prev.sample(shadeWaterLinear, saturate(uvp - px), level(0.0)).rgb))) / prevExposure;
	if (shadeLuma(scr) <= side * 1.15) return scr;
	return shadeWaterStarCut(scr, rs, lut, lutS, f, L, keep);
}

// (mcopt.shade.water.starReflFixed) A star as the flat water mirrors it: the star in last frame's image toward rflat, the mirror
// direction of the face itself. The ripples' own image of a star is a handful of dots, one per facet, and each dot
// rides its facet across the screen while the camera walks (measured: 8 to 33 pixels a frame at a walk). So what the rippled
// mirror shows of a star is taken out (shadeWaterStarKeep with keep 0) and the star is put back once, where a still lake
// would show it, after the water's two temporal blends: both would carry it along with the surface.
// The caller reads sF, last frame's image toward rflat at uvF, and calls only where it is brighter than shadeStarGate: this
// function called for every water pixel cost 1.56 ms on a lake at 4K, the read and the compare in the caller 0.11 ms.
static __attribute__((noinline)) float3 shadeWaterStarFlat(float3 sF, float2 uvF, float3 rflat, texture2d<half> lut, sampler lutS, depth2d<float> depth,
                                                           texture2d<half> prev, float prevExposure, constant ShadeFrame &f, constant ShadeLook &L, float keep) {
	float rm = L.sunGeom.z;
	keep *= smoothstep(0.10, 0.22, -f.sunDirWorld.w) * (1.0 - smoothstep(cos(rm * 4.0), cos(rm * 2.0), dot(rflat, f.moonDirWorld.xyz)));
	if (keep <= 0.001) return float3(0.0);
	float2 px = float2(4.0 / float(prev.get_width()), 0.0);
	float side = max(shadeLuma(float3(prev.sample(shadeWaterLinear, saturate(uvF + px), level(0.0)).rgb)),
	                 shadeLuma(float3(prev.sample(shadeWaterLinear, saturate(uvF - px), level(0.0)).rgb))) / prevExposure;
	if (shadeLuma(sF) <= side * 1.15) return float3(0.0);
	// the sky itself is there now: not the land, a mob or a block placed since
	float4 c = f.viewProj * float4(rflat, 0.0);
	float2 uv = c.xy / max(c.w, 1e-4) * 0.5 + 0.5;
	if (c.w <= 1e-4 || any(uv <= 0.0) || any(uv >= 1.0)) return float3(0.0);
	float2 size = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
	if (depth.read(uint2(clamp(uv * size, float2(0.0), size - 1.0))) > 0.0) return float3(0.0);
	float2 edge = saturate(min(uv, 1.0 - uv) * 12.0);
	float4 atmo = shadeSkyLookupRGBA(rflat, lut, lutS, f);
	float pixelAngle = 2.0 * atan(1.0 / max(abs(f.proj[1][1]), 1e-3)) * f.screen.w;
	return min(max(sF - atmo.rgb, 0.0), shadeStarsSeen(rflat, f, L, atmo.a, pixelAngle, 1.6)) * (keep * edge.x * edge.y);
}
#endif

static float3 shadeWaterSkyRefl(float3 r, float3 rs, float3 o, float exposure, float prevExposure, constant ShadeFrame &f, constant ShadeLook *L, constant ShadeResources *R,
                                texture2d<half> lut, sampler lutS, depth2d<float> depth, texture2d<half> prev, float seenK = 1.0, bool haveC = false, float4 cIn = float4(0.0),
                                float starKeep = 1.0) {
	bool volumetricClouds = L != nullptr && R != nullptr && L->clouds0.w > 0.5;
	bool foreign = L != nullptr && L->waterSky.y > 0.5; // (issue #216) another mod's sky: last frame's picture of it, none of the shader's
#ifdef SHADE_WATER_EDGE_REFL
	bool domeSides = volumetricClouds && L->clouds1.x > 0.5;
	float3 rd = rs;
#else
	float3 rd = r;
#endif
	// (2.0.1 opt) Screen-space reflected sky first (like DH water): when the on-screen sky covers 100% (wgt >= 0.999,
	// most open ocean pixels), skip shadeSkyLookup, R->aurora, and shadeCloudsDome completely!
	float4 c = haveC ? cIn : (f.viewProj * float4(rs, 0.0));
	float2 uv = c.w > 1e-4 ? c.xy / c.w * 0.5 + 0.5 : float2(-1.0);
	float3 scr = float3(0.0);
	float wgt = 0.0;
	if (prevExposure > 0.0 && c.w > 1e-4 && seenK > 0.0) {
		float2 uvs = uv;
#ifdef SHADE_SSR_EDGE
		wgt = saturate(min(uvs.y, 1.0 - uvs.y) * 12.0) * (1.0 - 0.5 * smoothstep(0.0, 0.5, abs(uvs.x - 0.5) - 0.5));
#ifdef SHADE_WATER_EDGE_REFL
		if (domeSides) wgt = saturate(min(uvs.x, 1.0 - uvs.x) * 8.0) * saturate(min(uvs.y, 1.0 - uvs.y) * 8.0);
#endif
		uvs.x = saturate(uvs.x);
#else
		float2 edge = saturate(min(uvs, 1.0 - uvs) * 12.0);
		wgt = edge.x * edge.y;
#endif
		wgt *= seenK;
		if (wgt > 0.0) {
			float2 size = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
			float z = depth.read(uint2(clamp(uvs * size, float2(0.0), size - 1.0)));
			float3 pw = float3(0.0);
			bool needPw = false;
			if (z > 0.0) {
				if (!volumetricClouds) {
					float4 h = f.invViewProj * float4(uvs * 2.0 - 1.0, z, 1.0);
					pw = h.xyz / h.w;
					if (pw.y + f.cameraBlock.y + f.cameraFract.y <= 150.0) wgt *= smoothstep(160.0, 320.0, shadeLinearW(z, f));
				} else {
					wgt *= smoothstep(160.0, 320.0, shadeLinearW(z, f));
					needPw = wgt > 0.0;
				}
			}
			if (wgt > 0.0) {
				float4 pc = (L != nullptr ? L->prevViewProjNoJitter : f.prevViewProj) * float4(rs, 0.0);
				float2 uvp = pc.xy / max(pc.w, 1e-4) * 0.5 + 0.5;
				scr = float3(prev.sample(shadeWaterLinear, saturate(uvp)).rgb) / prevExposure;
				if (z > 0.0) {
					if (needPw) {
						float4 h = f.invViewProj * float4(uvs * 2.0 - 1.0, z, 1.0);
						pw = h.xyz / h.w;
					}
					scr = shadeWaterHazed(scr, pw, o, f, L);
				}
#ifdef SHADE_WATER_STARS
				else if (starKeep < 1.0 && L != nullptr && f.sunDirWorld.w < -0.10 && shadeLuma(scr) > shadeStarGate(f)) // (night only: keep is 1 by day)
					scr = shadeWaterStarKeep(scr, uvp, rs, lut, lutS, prev, prevExposure, f, *L, starKeep);
#endif
				if (z <= 0.0 && rs.y > 0.02 && !volumetricClouds && !foreign) {
					float3 plain = shadeSkyLookup(rs, lut, lutS, f) * (L != nullptr ? shadeNightDepth(rs, f, *L) : 1.0);
					float ls = shadeLuma(plain);
					float cloudy = saturate(abs(shadeLuma(scr) - ls) / max(ls, 1e-5) * 4.0);
					if (cloudy > 0.0) {
						float tc = min((192.5 - f.cameraBlock.y - f.cameraFract.y) / rs.y, 640.0);
						if (tc > 2.0) scr = mix(scr, shadeWaterHazed(scr, rs * tc, float3(0.0), f, L), cloudy);
					}
				}
			}
		}
	}
	if (wgt >= 0.999) return scr;
	if (foreign) return mix(shadeForeignSky(r, f, *L, exposure), scr, wgt);
	float3 sky = shadeSkyLookup(r, lut, lutS, f) * (L != nullptr ? shadeNightDepth(r, f, *L) : 1.0); // (night depth: as the sky drawn)
#ifdef SHADE_DIMS_AURORA_TEX
	if (L != nullptr && R != nullptr && shadeDimsBit(*L, SHADE_DIMS_AURORA_TEX) && rd.y > 0.02 && c.w > 1e-4) {
		float aEdge = smoothstep(0.0, 0.06, min(min(uv.x, 1.0 - uv.x), min(uv.y, 1.0 - uv.y)));
		if (aEdge > 0.0) sky += float3(R->aurora.sample(shadeWaterLinear, saturate(uv), level(0.0)).rgb) * aEdge;
	}
#endif
	if (volumetricClouds) {
		float4 cd = shadeCloudsDome(rd, *L, R->cloudDome);
		sky = sky * cd.a + cd.rgb;
	}
	return wgt > 0.0 ? mix(sky, scr, wgt) : sky;
}

#ifdef SHADE_WATER_PANO
// ---- the reflections' panorama (1.2.7 candidate 8) ----------------------------------------------------------------------------
// Gael (candidates 6, 7 and 8): "cuando estás volteando o moviéndote, los reflejos a los lados de la pantalla se cortan así raro".
// Screen-space reflections only know what is on screen: a mirrored ray that leaves it through a side finds nothing, so the trees
// and shores mirrored near the screen's sides end in the sky's reflection, along a line that sweeps over the water as the view
// turns. The panorama remembers what the view has shown: the finished image of every frame is laid into a texture by direction
// from the eye (ShadeResources.reflPano, RGBA16F SHADE_PANO_W x SHADE_PANO_H: rgb the pre-exposed colour as last frame's image
// holds it, a its distance from the eye in blocks, 60000 the sky, 0 never seen), kept where the view no longer looks and moved
// with the eye (each texel's point re-aimed from the eye's new place). A mirrored ray whose vanishing point is off screen, and
// that found nothing on screen, is marched through it (shadeWaterPano): what left the screen a moment ago still mirrors.
// u: the azimuth; v: the sine of the elevation from -0.25 to 1, as a signed square root (most rows near the horizon, where the
// shores and trees are).
#define SHADE_PANO_W 2048
#define SHADE_PANO_H 512
static inline float2 shadePanoUv(float3 d) {
	float az = atan2(d.z, d.x) * 0.15915494;
	float sy = d.y >= 0.0 ? sqrt(d.y) : -sqrt(-d.y);
	return float2(az < 0.0 ? az + 1.0 : az, saturate((sy + 0.5) * (1.0 / 1.5)));
}
static inline float3 shadePanoDir(float2 uv) {
	float sy = uv.y * 1.5 - 0.5;
	float y = sy * abs(sy);
	float rh = sqrt(max(1.0 - y * y, 0.0));
	float az = uv.x * 6.2831853;
	return float3(cos(az) * rh, y, sin(az) * rh);
}

// The update (ShadeWaterPano.update, once a frame before the world): texture(0) the panorama as it was, buffer(0) the eye's move.
struct ShadePanoParams {
	float4 move; // xyz the eye of the image laid in now - the eye the panorama stood at, w 1 = start over (nothing kept)
	float4 k;    // x how much of a texel the screen replaces per frame
};
// (2.0.1 fix) reflPano stores exposure-independent linear radiance x 8 (keeps night/cave precision well above half-float subnormals
// without overflowing bright noon skies) and invalidates off-screen texels on parallax discontinuities so eye adaptation or walking
// away from a village/shore never leaves glowing cyan or warped building ghosts over open ocean.
#define SHADE_PANO_SCALE 8.0
fragment half4 shade_water_pano_fs(float4 pos [[position]], texture2d<half> was [[texture(0)]], constant ShadePanoParams &u [[buffer(0)]],
                                   constant ShadeLook &L [[buffer(17)]], constant ShadeGpu &g [[buffer(18)]], constant ShadeResources &sr [[buffer(19)]]) {
	constexpr sampler wrapU(filter::linear, s_address::repeat, t_address::clamp_to_edge);
	constexpr sampler lin(filter::linear, address::clamp_to_edge);
	constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
	float3 dir = shadePanoDir(pos.xy / float2(SHADE_PANO_W, SHADE_PANO_H));
	float4 o = float4(0.0);
	if (u.move.w < 0.5) {
		o = float4(was.read(uint2(pos.xy)));
		// the eye moved: the point this direction shows now (at about the distance it showed) was seen from the old eye along another
		float move2 = dot(u.move.xyz, u.move.xyz);
		if (o.a > 0.5 && o.a < 50000.0 && move2 > 1e-8) {
			float moveLen = sqrt(move2);
			if (moveLen > 0.15 * o.a) {
				o = float4(0.0); // moved past a near object: parallax invalidates the old shell
			} else {
				float3 q = dir * o.a + u.move.xyz;
				float4 w = float4(was.sample(wrapU, shadePanoUv(normalize(q)), level(0.0)));
				if (w.a > 0.5 && w.a < 50000.0 && abs(w.a - o.a) < 0.25 * max(o.a, w.a) + 2.0)
					o = float4(w.rgb, max(w.a - dot(u.move.xyz, dir), 0.6));
				else
					o = float4(0.0); // disoccluded / reprojected onto sky or unseen direction: drop stale ghost
			}
		}
	}
	if (L.ssr.x > 0.5 && L.ssr.y > 0.5) { // last frame's finished image and its depth
		float4 c = L.prevViewProjNoJitter * float4(dir, 0.0);
		if (c.w > 1e-4) {
			float2 uvS = c.xy / c.w * 0.5 + 0.5;
			if (min(min(uvS.x, 1.0 - uvS.x), min(uvS.y, 1.0 - uvS.y)) > 0.004) {
				float pd = float(sr.prevDepth.sample(nearest, uvS).r);
				float dist = pd > 60000.0 ? 60000.0 : max(pd / c.w, 0.6); // (c.w: the view depth of a point 1 block along dir)
				// (2.0.1 opt) 2 bilinear taps at +-1.25 px cover the same 4-px span as 4 taps (bilinear averages pairs in hardware)
				float px = 1.0 / float(sr.prevScene.get_width());
				half3 col = sr.prevScene.sample(lin, uvS + float2(-1.25 * px, 0.0)).rgb + sr.prevScene.sample(lin, uvS + float2(1.25 * px, 0.0)).rgb;
				float exPrev = g.exposure.z > 1e-6 ? g.exposure.z : max(g.exposure.x, 1e-6);
				float3 cnow = min(float3(col) * (0.5 * SHADE_PANO_SCALE / exPrev), float3(60000.0));
				// (a texel that turns from sky to something solid or back starts over)
				float k = o.a > 0.5 && (o.a > 50000.0) == (dist > 50000.0) ? u.k.x : 1.0;
				o = float4(mix(o.rgb, cnow, k), dist);
			}
		}
	}
	return half4(o);
}

// What the mirrored ray p0 + r t (camera-relative, r unit and rising) meets in the panorama beyond t0 blocks (where it left the
// screen: up to there the screen march has the say): rgb its radiance before exposure (hazed over the leg from the surface, as the
// on-screen hits are), a 1, or 0 where it meets nothing the panorama holds (the sky, or directions never seen: the caller's sky
// stays). 6 steps, each twice the last, then two halvings of the step that went behind something; behind it by more than the
// depth a thing may have (2 blocks + 10 % of the distance) the ray passed it and goes on.
static inline float4 shadeWaterPano(float3 p0, float3 r, float t0, float yFloor, constant ShadeFrame &f, constant ShadeLook *L, texture2d<half> pano) {
	constexpr sampler wrapU(filter::linear, s_address::repeat, t_address::clamp_to_edge);
	// (the distances one texel at a time: blended with a neighbour never seen, 0, the sky's 60000 passed through every distance in
	// between and the ray hit nothing there: a thin dotted line over the water along the border of what the view has shown)
	constexpr sampler wrapN(filter::nearest, s_address::repeat, t_address::clamp_to_edge);
	float3 eye = shadeEye(f.invViewProj);
	float3 o = p0 - eye;
	float tp = t0 * 0.6, t = t0;
	for (int i = 0; i < 6; i++) {
		float3 q = o + r * t;
		float dq = length(q);
		float a = float(pano.sample(wrapN, shadePanoUv(q / dq), level(0.0)).a);
		if (a > 0.5 && a < dq) { // behind what was seen there: where between the last step and this one
			float lo = tp, hi = t;
			for (int j = 0; j < 2; j++) {
				float m = 0.5 * (lo + hi);
				float3 qm = o + r * m;
				float dm = length(qm);
				float am = float(pano.sample(wrapN, shadePanoUv(qm / dm), level(0.0)).a);
				if (am > 0.5 && am < dm) hi = m; else lo = m;
			}
			float3 qh = o + r * hi;
			float dh = length(qh);
			float3 dirH = qh / dh;
			float2 uvH = shadePanoUv(dirH);
			half4 c = pano.sample(wrapN, uvH, level(0.0));
			float ca = float(c.a);
			if (ca > 0.5 && ca < 50000.0 && dh - ca < 2.0 + 0.1 * dh && (eye.y + dirH.y * ca) >= yFloor) {
				half4 cl = pano.sample(wrapU, uvH, level(0.0)); // (smooth where the texels around show the same thing)
				float3 rgb = float3(abs(float(cl.a) - ca) < 0.1 * ca + 0.5 ? cl.rgb : c.rgb) * (1.0 / SHADE_PANO_SCALE);
				return float4(shadeWaterHazed(rgb, p0 + r * hi, p0, f, L), 1.0);
			}
		}
		tp = t;
		t *= 2.0;
		if (tp > 600.0) break;
	}
	return float4(0.0);
}
// Whether the march above is worth making for the mirrored ray p0 + r t, and from where: x how far its vanishing point is past a
// SIDE of the screen (0: inside, the screen march saw all of the ray; 1: outside), y the distance at which the ray leaves the
// screen. The sides always; past the TOP only with overTop (mcopt.shade.water.reflTop): looking down at the water beside a shore, the
// bank and its trees are above the screen and their mirror image ended in the sky's along a line that swept over the water as the view
// tilted. (Most rays that leave through the top only meet the sky: 0.3 ms over a lake, price-1 2026-11-09.)
static inline float2 shadeWaterPanoWanted(float3 p0, float3 r, constant ShadeFrame &f, bool haveDc = false, float4 dcIn = float4(0.0), bool overTop = false) {
	float4 dc = haveDc ? dcIn : (f.viewProj * float4(r, 0.0));
	float outside = dc.w <= 1e-4 ? 1.0 : smoothstep(1.0, 1.1, max(abs(dc.x), overTop ? dc.y : 0.0) / dc.w);
	if (outside <= 0.0) return float2(0.0);
	// where x / w = +-1 or y / w = 1 along c0 + dc t: the first one ahead
	float4 c0 = f.viewProj * float4(p0, 1.0);
	float3 den = float3(dc.x - dc.w, dc.x + dc.w, dc.y - dc.w);
	float3 te = float3(c0.w - c0.x, -c0.w - c0.x, c0.w - c0.y) / select(den, float3(1e-6), abs(den) < 1e-6);
	te = select(te, float3(1e6), te <= 0.0);
	return float2(outside, clamp(min(te.x, min(te.y, te.z)), 1.0, 400.0));
}
#endif

#ifdef SHADE_SSR_HIER
// What the exact march's result shows, in ONE call (SHADE_COLD; two call sites, the hit's colour and the panorama's march, cost
// 0.24 ms more over a lake than one, price-13 / price-15): the hit's colour at uv (isHit; weight hitW, fading where the hit is
// past a screen side or near the ray's end) and, where the ray leaves the screen through a side (panoW > 0, from t0 blocks on),
// what the panorama holds there under it. rgb the mirrored radiance, a its weight over the sky's reflection.
static SHADE_COLD float4 shadeSsrResolve(bool isHit, float hitW, float2 uv, float3 o, float3 r, float exposure, float prevExposure, constant ShadeFrame &f,
                                         constant ShadeLook *L, constant ShadeResources *R, texture2d<half> scene, depth2d<float> depth, texture2d<half> prev,
                                         float2 fx, float2 fy, bool wide, bool known, float3 pwKnown, float panoW, float t0,
                                         float4 raw = float4(0.0), float3 so = float3(0.0), float3 dso = float3(0.0), bool rawEnd = false, float yFloor = 0.0) {
	float3 c = 0.0;
	float wgt = 0.0;
#if defined(SHADE_SSR_QUAD) && defined(SHADE_SSRH_OWN) && defined(SHADE_SSRH_THIN)
	// (2.0.1 opt) raw.z is 1 only when the hit or stand-in is within SHADE_SSRH_THIN_W: avoids calling shadeSsrhPast on distant terrain
	if (isHit && raw.z > 0.5) {
		float4 h = shadeSsrhPast(raw, so, dso, rawEnd, yFloor, f, depth);
		if (h.w < 0.0) isHit = false;
		else if (h.x != raw.x) {
			float3 hn = so + dso * h.x;
			float2 sz = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
			uv = float2(clamp(hn.x * 0.5 + 0.5, 0.5 / sz.x, 1.0 - 0.5 / sz.x), min(hn.y * 0.5 + 0.5, 1.0 - 0.5 / sz.y));
			float4 hw = f.invViewProj * float4(hn, 1.0);
			pwKnown = hw.xyz / hw.w;
			known = true;
			hitW = h.y;
			fx = 0.0;
			fy = 0.0;
			wide = false;
		}
	}
#endif
	if (isHit) {
		c = shadeWaterHitColorCore(uv, o, exposure, prevExposure, f, L, scene, depth, prev, fx, fy, wide, known, pwKnown, R);
		wgt = hitW;
	}
#ifdef SHADE_WATER_PANO
	if (panoW > 0.0 && wgt < 0.999 && R != nullptr) {
		float4 pn = shadeWaterPano(o, r, t0, yFloor, f, L, R->reflPano);
		float pw = pn.a * panoW * (1.0 - wgt);
		c = (c * wgt + pn.rgb * pw) / max(wgt + pw, 1e-6);
		wgt += pw;
	}
#endif
	return float4(c, wgt);
}
#endif

#ifdef SHADE_WATER_EDGE_REFL
// FT1.2: a ray that rises from the surface cannot hit anything below where it started. SSR's edge-column hits past a side
// could: below the horizon the edge column holds the bottom under the water (translucent, not in the opaque copy). Read from
// last frame it showed the water drawn over that bottom; where last frame did not see it (turning) the opaque copy showed the
// bare bottom: a light slanted streak along the water's side that swept along while turning (rf1-base / rf4-new).
static inline bool shadeSsrBelowStart(float2 uv, float3 p0, float3 r, constant ShadeFrame &f, depth2d<float> depth) {
	if (r.y <= 0.0) return false;
	float2 size = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
	float z = depth.read(uint2(clamp(uv * size, float2(0.0), size - 1.0)));
	float4 h = f.invViewProj * float4(uv * 2.0 - 1.0, z, 1.0);
	return h.y / h.w < p0.y - 0.3;
}
#endif

// Radiance (before exposure) where the ray hits and a weight: 0 miss, fading to 0 toward the screen edges and the ray's far
// end, so callers blend it over their sky reflection. pixel: the fragment position (quad lane order and jitter).
// The distance from p0 to a hit at uv (blocks along the ray; -1 where the depth copy has nothing there: the sky)
static inline float shadeSsrHitT(float2 uv, float3 p0, constant ShadeFrame &f, depth2d<float> depth) {
	float2 sz = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
	float z = depth.read(uint2(clamp(uv * sz, float2(0.0), sz - 1.0)));
	if (z <= 0.0) return -1.0;
	float4 hp = f.invViewProj * float4(uv * 2.0 - 1.0, z, 1.0);
	return length(hp.xyz / hp.w - p0);
}

// tHit (candidate 7, the reflection's temporal reprojection): the hit's distance along r from p0, -1 without a hit
// footprint (candidate 8, the exact march): the scale of the footprint the hit's colour is read over (wp.mirror.y; 0 = one tap)
static float4 shadeSsrT(float3 p0, float3 r, float2 pixel, float maxDist, float exposure, float prevExposure, constant ShadeFrame &f,
                       constant ShadeLook *L, texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<float> hz,
                       thread float &tHit, float footprint = 1.0, float panoShare = 0.0, constant ShadeResources *R = nullptr, int dev = 0,
                       bool haveDc = false, float4 dcIn = float4(0.0)) {
	tHit = -1.0;
	float2 tex = float2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float3 s0 = 0.0, ds = 0.0;
	bool screenEnd = false;
#ifdef SHADE_SSR_HIER
	// (candidate 8) the exact march (shadeSsrTrace / shadeSsrTraceQuad): to the pixel, without jitter. The quad works together (no
	// lane leaves before its last shuffle): with SHADE_SSR_QUAD it traces one ray, the quad's mean, and each pixel reads that hit
	// along its OWN ray at the shared distance (FT1.3's lanes: mirrored edges and textures per pixel, not in 2x2 blocks; only onto
	// the same surface, 1.2.7 B2); without it every pixel traces its own. Either way each pixel then knows where its two
	// neighbours' rays hit: the footprint its hit's colour is read over (shadeWaterPrevTaps).
	float2 sz = size;
#ifdef SHADE_SSR_QUAD
	float3 p0Own = p0, rOwn = r;
	p0 = shadeQuadSum(p0) * 0.25;
	r = normalize(shadeQuadSum(r));
#endif
	bool seg = shadeSsrSegment(p0, r, maxDist, f, s0, ds, screenEnd);
	// (FT1.2's shadeSsrBelowStart, inside the march: a ray that rises from a surface cannot hit anything below where it started)
	float yFloor = r.y > 0.0 ? p0.y - 0.3 : -1e30;
	float4 hit = float4(0.0, 0.0, 0.0, -1.0);
#ifdef SHADE_SSR_QUAD
	uint2 q = uint2(pixel);
#if defined(SHADE_SSRH_OWN) && !defined(SHADE_PRICE_SHARED)
	// (the quad's search, each pixel's own hit: no re-aiming below)
	float3 so = 0.0, dso = 0.0;
	bool endOwn = false;
	bool ownOk = shadeSsrSegment(p0Own, rOwn, maxDist, f, so, dso, endOwn);
#ifndef SHADE_PRICE_NOMARCH // (pricing, -Dmcopt.shade.leanDev=SHADE_PRICE_...: in-session A/B of the exact march's parts)
	// (1.2.9 pricing, the low 3 bits of ShadeWaterParams.far.z = -Dmcopt.shade.water.devSsr, live: 1 no march, 2 only the 128-pixel level, 3 no resolve
	// or panorama after the march, 4 no panorama)
	if (dev == 1) seg = false;
	if (seg) hit = shadeSsrTraceQuadOwn(s0, ds, so, dso, ownOk, endOwn, yFloor, int(q.x & 1u) + 2 * int(q.y & 1u), f, depth, hz, dev == 2);
#endif
	float4 raw = hit; // (as the march returned it: shadeSsrResolve's shadeSsrhPast)
	// (2.0.1 opt) only unproject hitNdc when onRay is true (avoids wasted invViewProj matmul on every sky miss!)
#if SHADE_SSR_BEHIND
	bool onRay = hit.w >= 0.0 && hit.w < 5.0;
#else
	bool onRay = hit.w >= 0.0;
#endif
	float3 hitP = float3(0.0);
	if (hit.w >= 0.0) {
		float3 hitNdc = so + dso * hit.x;
		if (onRay) {
			float4 hitW = f.invViewProj * float4(hitNdc, 1.0);
			hitP = hitW.xyz / hitW.w;
		}
		hit = float4(clamp(hitNdc.x * 0.5 + 0.5, 0.5 / sz.x, 1.0 - 0.5 / sz.x), min(hitNdc.y * 0.5 + 0.5, 1.0 - 0.5 / sz.y), hit.y, hit.w);
	}
#define SHADE_SSRH_ONRAY 1
	if (false) {
#else
#ifndef SHADE_PRICE_NOMARCH
	if (seg) hit = shadeSsrTraceQuad(s0, ds, screenEnd, yFloor, int(q.x & 1u) + 2 * int(q.y & 1u), f, depth, hz);
#endif
#ifdef SHADE_PRICE_NOLANE
	if (false) {
#else
	if (hit.w >= 0.0 && hit.w < 5.0) { // (not a crossing behind something, which is not on the ray)
#endif
#endif
		float zh = depth.read(uint2(clamp(hit.xy * sz, float2(0.0), sz - 1.0)));
		float4 hp = f.invViewProj * float4(hit.xy * 2.0 - 1.0, zh, 1.0);
		float4 cl = f.viewProj * float4(p0Own + rOwn * max(dot(hp.xyz / hp.w - p0, r), 0.0), 1.0);
		if (cl.w > 1e-4) {
			float2 uvl = cl.xy / cl.w * 0.5 + 0.5;
			if (uvl.y > 0.0 && uvl.y < 1.0) {
				float2 ul = float2(clamp(uvl.x, 0.5 / sz.x, 1.0 - 0.5 / sz.x), uvl.y);
				float zl = depth.read(uint2(clamp(ul * sz, float2(0.0), sz - 1.0)));
				float wh = shadeLinearW(zh, f), wl = shadeLinearW(zl, f);
				if (zl > 0.0 && abs(wl - wh) < max(1.5, 0.08 * wh)) hit.xy = ul;
			}
		}
	}
#elif defined(SHADE_SSRH_DEBUG)
	float3 dbg = 0.0;
	if (seg) hit = shadeSsrTrace(s0, ds, screenEnd, yFloor, f, depth, hz, dbg);
#else
	if (seg) hit = shadeSsrTrace(s0, ds, screenEnd, yFloor, f, depth, hz);
#endif
#ifdef SHADE_PRICE_NOHITSHADE
	hit.w = hit.w * 1e-9 - 1.0; // (the march ran; nothing after it does)
#endif
#ifdef SHADE_SSRH_ONRAY
#if SHADE_SSR_BEHIND
	float mineT = hit.w < 0.0 ? -1.0 : onRay ? length(hitP - p0Own) : shadeSsrHitT(hit.xy, p0, f, depth);
#else
	float mineT = hit.w < 0.0 ? -1.0 : length(hitP - p0Own);
#endif
#else
	float mineT = hit.w >= 0.0 ? shadeSsrHitT(hit.xy, p0, f, depth) : -1.0;
#endif
	float3 own = float3(hit.xy, mineT);
	float3 nx = quad_shuffle_xor(own, 1), ny = quad_shuffle_xor(own, 2);
#if defined(SHADE_SSRH_DEBUG) && !defined(SHADE_SSR_QUAD)
	if (f.flags.w == 10) { tHit = -2.0; return float4(dbg * float3(1.0 / 8.0, 1.0 / 8.0, 1.0), 1.0); }
#endif
	// where the ray leaves the screen through a side with nothing found (or a hit fading out there): the panorama's share
	float2 want = 0.0;
#if defined(SHADE_WATER_PANO) && !defined(SHADE_PRICE_NOPANO)
	if (panoShare > 0.0 && (hit.w < 0.0 || hit.z < 0.999) && R != nullptr && L != nullptr && prevExposure > 0.0) {
#ifdef SHADE_SSR_QUAD
		want = shadeWaterPanoWanted(p0Own, rOwn, f, haveDc, dcIn, panoShare >= 2.0);
#else
		want = shadeWaterPanoWanted(p0, r, f, haveDc, dcIn, panoShare >= 2.0);
#endif
		want.x *= panoShare >= 2.0 ? panoShare - 2.0 : min(panoShare, 1.0);
	}
#endif
	if (dev == 4) want = 0.0;
	if (dev == 3) return 0.0;
	if (hit.w < 0.0 && want.x <= 0.0) return 0.0;
	float2 fx = 0.0, fy = 0.0;
	float span = 0.0;
	if (hit.w >= 0.0) {
#ifndef SHADE_PRICE_NOTHIT
		tHit = mineT;
#endif
		// a neighbour's hit counts where it found the same thing (about the same distance along its ray): across a mirrored
		// silhouette the step between the hits is the gap between two things, not a squeezed image
		float tol = 0.15 * max(mineT, 0.0) + 0.5;
		if (nx.z >= 0.0 && abs(nx.z - mineT) < tol) fx = nx.xy - hit.xy;
		if (ny.z >= 0.0 && abs(ny.z - mineT) < tol) fy = ny.xy - hit.xy;
		fx *= footprint;
		fy *= footprint;
		float2 px = max(abs(fx), abs(fy)) * sz;
		span = max(px.x, px.y);
		if (span > 12.0) { // (a runaway footprint: capped, not dropped)
			fx *= 12.0 / span;
			fy *= 12.0 / span;
		}
	}
#ifdef SHADE_PRICE_NOTAPS
	span = 0.0;
#endif
#ifdef SHADE_SSRH_ONRAY
	return shadeSsrResolve(hit.w >= 0.0, hit.z, hit.xy, p0Own, rOwn, exposure, prevExposure, f, L, R, scene, depth, prev, fx, fy, span > 1.5 && hit.z > 0.15, onRay, hitP, want.x, want.y,
	                       raw, so, dso, endOwn, yFloor);
#undef SHADE_SSRH_ONRAY
#elif defined(SHADE_SSR_QUAD)
	return shadeSsrResolve(hit.w >= 0.0, hit.z, hit.xy, p0Own, rOwn, exposure, prevExposure, f, L, R, scene, depth, prev, fx, fy, span > 1.5, false, float3(0.0), want.x, want.y,
	                       float4(0.0), float3(0.0), float3(0.0), false, yFloor);
#else
	// (yFloor too: left out it was 0 = the eye's height, and the panorama dropped every shore and tree below it on Ultra, whose
	// reflections then ended at the sides of the screen)
	return shadeSsrResolve(hit.w >= 0.0, hit.z, hit.xy, p0, r, exposure, prevExposure, f, L, R, scene, depth, prev, fx, fy, span > 1.5, false, float3(0.0), want.x, want.y,
	                       float4(0.0), float3(0.0), float3(0.0), false, yFloor);
#endif
#elif defined(SHADE_SSR_QUAD)
#ifdef SHADE_SSR_LANE
	float3 p0Own = p0, rOwn = r;
#endif
	p0 = shadeQuadSum(p0) * 0.25;
	r = normalize(shadeQuadSum(r));
	bool ok = shadeSsrSegment(p0, r, maxDist, f, s0, ds, screenEnd); // quad-uniform: same ray in all four lanes
	if (!ok) return 0.0;
	uint2 q = uint2(pixel);
	int chunk = int(q.x & 1u) + 2 * int(q.y & 1u);
	float jitter = shadeNoise(floor(pixel * 0.5), SHADE_WATER_NOISE_FRAME(f));
	float4 hit = shadeSsrMarch(s0, ds, screenEnd, chunk, 4, jitter, f, depth, hz);
	// (FT2.6: a crossing behind something, w >= 10, counts only where no lane of the quad found a real hit)
	float key = hit.w >= 10.0 ? float(chunk) + 4.0 : hit.w >= 0.0 ? float(chunk) : 8.0;
	float best = shadeQuadMin(key);
	if (best > 7.5) return 0.0;
	float3 mine = key == best ? hit.xyz : float3(0.0); // exactly one lane holds the nearest hit
	float3 h = shadeQuadSum(mine);
#ifdef SHADE_WATER_EDGE_REFL
	if (shadeSsrBelowStart(h.xy, p0, r, f, depth)) return 0.0; // quad-uniform (h, p0, r are)
#endif
#ifdef SHADE_SSR_LANE
	// FT1.3: the quad marched one shared ray, and its one hit point drew the mirrored image in 2x2-pixel blocks (jagged shores and
	// trees, mirrored clouds' edges in steps: "reflejos pixeleados"). Each lane reads the hit along its OWN ray at the shared
	// hit's distance instead: one projection per pixel, no extra march (where the distance differs within the quad, e.g. at a
	// mirrored silhouette, the lane lands on what its own ray sees there: a sharper edge)
	if (best < 3.5) { // (FT2.6.1: not for a crossing behind something, which is not on the ray)
		float2 sz = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
		float zh = depth.read(uint2(clamp(h.xy * sz, float2(0.0), sz - 1.0)));
		float4 hp = f.invViewProj * float4(h.xy * 2.0 - 1.0, zh, 1.0);
		float T = dot(hp.xyz / hp.w - p0, r);
		float4 cl = f.viewProj * float4(p0Own + rOwn * max(T, 0.0), 1.0);
		if (cl.w > 1e-4) {
			float2 uvl = cl.xy / cl.w * 0.5 + 0.5;
			// (FT2.8, audit idx 34) not onto the sky: at a mirrored silhouette a lane's own ray point can be sky, which has no depth
			// to haze from (it took the far plane's ~900 blocks of haze: a light dotted rim around mirrored crowns and shores)
			if (uvl.y > 0.0 && uvl.y < 1.0) {
				float2 ul = float2(clamp(uvl.x, 0.5 / sz.x, 1.0 - 0.5 / sz.x), uvl.y);
				// 1.2.7 (audit B2): and only onto the same surface: ripples tilt the lanes' rays apart, and 100-250 blocks out a lane
			// landed on the lake bottom or nearer foliage next to every mirrored silhouette, which read the lake's own bright
			// sky reflection from last frame (wavy white streaks inside mirrored hills)
			float zl = depth.read(uint2(clamp(ul * sz, float2(0.0), sz - 1.0)));
			float wh = shadeLinearW(zh, f), wl = shadeLinearW(zl, f);
			if (zl > 0.0 && abs(wl - wh) < max(1.5, 0.08 * wh)) h.xy = ul;
			}
		}
	}
#endif
	tHit = shadeSsrHitT(h.xy, p0, f, depth);
#ifdef SHADE_PRICE_NOHAZE
	return float4(shadeWaterHitColor(h.xy, p0, exposure, prevExposure, f, nullptr, scene, depth, prev), h.z);
#endif
	return float4(shadeWaterHitColor(h.xy, p0, exposure, prevExposure, f, L, scene, depth, prev), h.z);
#else
	if (!shadeSsrSegment(p0, r, maxDist, f, s0, ds, screenEnd)) return 0.0;
	float4 hit = shadeSsrMarch(s0, ds, screenEnd, 0, 1, shadeNoise(pixel, SHADE_WATER_NOISE_FRAME(f)), f, depth, hz);
	if (hit.w < 0.0) return 0.0;
#ifdef SHADE_WATER_EDGE_REFL
	if (shadeSsrBelowStart(hit.xy, p0, r, f, depth)) return 0.0;
#endif
	tHit = shadeSsrHitT(hit.xy, p0, f, depth);
	return float4(shadeWaterHitColor(hit.xy, p0, exposure, prevExposure, f, L, scene, depth, prev), hit.z);
#endif
}
static inline float4 shadeSsr(float3 p0, float3 r, float2 pixel, float maxDist, float exposure, float prevExposure, constant ShadeFrame &f,
                              constant ShadeLook *L, texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<float> hz) {
	float t;
	return shadeSsrT(p0, r, pixel, maxDist, exposure, prevExposure, f, L, scene, depth, prev, hz, t);
}

// ---- optics -------------------------------------------------------------------------------------------------------------------
// GGX (Trowbridge-Reitz) specular of the sun or moon off a surface with normal n, viewed along v (camera to point),
// light from unit l; alpha = roughness^2. Radiance per unit sunColor (irradiance / pi), Smith-correlated visibility.
static inline float shadeGgxSpec(float3 n, float3 v, float3 l, float alpha) {
	float3 h = normalize(l - v);
	float nh = saturate(dot(n, h)), nl = saturate(dot(n, l)), nv = max(dot(n, -v), 1e-3);
	float a2 = alpha * alpha;
	float dd = nh * nh * (a2 - 1.0) + 1.0;
	float D = a2 / (3.14159265 * dd * dd);
	float gv = nl * sqrt(nv * nv * (1.0 - a2) + a2), gl = nv * sqrt(nl * nl * (1.0 - a2) + a2);
	float vis = 0.5 / max(gv + gl, 1e-5);
	return 3.14159265 * D * vis * nl * shadeWaterFresnel(dot(h, -v));
}

// A 2D value noise in [0, 1] (smooth, cheap: four hashed lattice corners), for the foam's patches.
static inline float shadeWaterHash2(float2 c) {
	uint2 i = uint2(int2(c) + int2(32768));
	uint h = i.x * 0x8da6b343u ^ i.y * 0xd8163841u;
	h = (h ^ (h >> 15)) * 0x2c1b3c6du;
	h ^= h >> 12;
	return float(h & 0xffffu) * (1.0 / 65535.0);
}
static inline float shadeWaterValueNoise(float2 x) {
	float2 i = floor(x), fr = x - i;
	float2 u = fr * fr * (3.0 - 2.0 * fr);
	float a = shadeWaterHash2(i), b = shadeWaterHash2(i + float2(1, 0)), c = shadeWaterHash2(i + float2(0, 1)), d = shadeWaterHash2(i + float2(1, 1));
	return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}
// Camera-relative position of the depth copy's pixel q (over the rendered rect of size `size`).
static inline float3 shadeWaterViewPoint(depth2d<float> depth, uint2 q, float2 size, constant ShadeFrame &f) {
	float z = depth.read(q);
	float4 h = f.invViewProj * float4((float2(q) + 0.5) / size * 2.0 - 1.0, max(z, 1e-7), 1.0);
	return h.xyz / h.w;
}

#ifdef SHADE_WATER_DETAIL
#define SHADE_WATER_DETAIL_SCALE 3.3  // the fine ripples: the baked field this many times smaller
#define SHADE_WATER_DETAIL_AMP 0.30   // their height scale (slopes: x SHADE_WATER_DETAIL_SCALE)
#define SHADE_WATER_LONG 0.6          // the long waves' scale
#define SHADE_WATER_PIXEL 0.7         // how far the near ripples' sample point is pulled to its 1/16-block cell's centre
// The detail sample's rotation R (53 degrees) and its transpose; the detail field's coordinates for absolute xz x.
static inline float2 shadeWaterRot(float2 v) { return float2(0.6 * v.x - 0.8 * v.y, 0.8 * v.x + 0.6 * v.y); }
static inline float2 shadeWaterRotT(float2 v) { return float2(0.6 * v.x + 0.8 * v.y, -0.8 * v.x + 0.6 * v.y); }
// (no drift of its own: its layer, texture(22), is baked SHADE_WATER_DETAIL_SPEED times faster)
#ifndef SHADE_WATER_PATTERN_FAR
#define SHADE_WATER_PATTERN_FAR 0.075 // the pixel pattern ends at this footprint (blocks/pixel), faded from 0.6x of it
#endif
#ifndef SHADE_WATER_DETAIL_FAR
#define SHADE_WATER_DETAIL_FAR 96.0  // no detail sample beyond this (faded out from 0.6x of it; the wave strength is ~0.35 there, the mips
                                     // have averaged most ripples away, and the bay view costs ~0.06 ms less than at 140)
#endif
static inline float2 shadeWaterDetailXZ(float2 x) {
	return shadeWaterRot(x) * SHADE_WATER_DETAIL_SCALE + float2(23.7, 41.3);
}
#endif

// (FT2.11, mcopt.shade.water.falls = ShadeWaterIn.cave.w, Gael 2026-10-11: water "cayendo o en cascada se ve muy lisa por afuera y muy
// cuadrada") Moving water, after Photon (MIT snapshot 26c2906e: flowing water's waves run along the current and are ~2-5x stronger
// than still water's) and Complementary / BSL (their waves are laid on every face of the water, the sides too; technique only):
// All of it only in the translucent terrain's variant drawn while moving water is within ~96 blocks (WaterFlowScan; SHADE_LEAN_NOFALLS
// = none near: FT2.10's code exactly, the water shader being bound by registers), faded out from SHADE_WATER_FALL_RANGE x 2/3 to
// SHADE_WATER_FALL_RANGE blocks (inside the scanned box: the switch of variant never shows).
//  - a current (flowing water's top faces, which already carry their waves downstream) roughens them by 1 + SHADE_WATER_FLOW_ROUGH k
//    (the calm of a lake isn't a stream's). (Drawing them out along the flow into streaks was tried and dropped: +0.11 ms on every
//    water pixel, the water shader being bound by registers; Photon doesn't either: its current only aims and speeds its waves.)
//  - falling water's sides get the wave field too, finer and drawn out downward, sliding down, and white water (shadeWaterFallNormal,
//    shadeWaterFallFoam: by the terrain fragment around shadeWaterSurface).
// k: ShadeWaterIn.cave.w (1 = this look, 0 = FT2.10's).
#define SHADE_WATER_FLOW_ROUGH 1.4
#define SHADE_WATER_FALL_RANGE 96.0
// The look's strength at camera-relative p: k, faded out toward SHADE_WATER_FALL_RANGE.
static inline float shadeWaterMoving(float k, float3 p) {
	return k * (1.0 - smoothstep(SHADE_WATER_FALL_RANGE * (2.0 / 3.0), SHADE_WATER_FALL_RANGE, length(p)));
}

#ifdef SHADE_WATER_SWELL
// ---- the swell (2026-11-02, water round 1: work/notes/2026-11-02/water/DESIGN.md S1) ------------------------------------------
// The long waves above are calmed (FT1.3) and the ripples fade with distance and at grazing views, so the far sea was a perfect
// mirror (~0.05 degrees of tilt 100 blocks out from a shore). The swell is a third layer under them: 4 long waves of 23-41 blocks
// (periods 6-8 s, around the near set's mean direction +x+z), sharpened like ours (a e^(sin - 1): our own profile), on a 512-block
// lattice (periodic over shadeWaterXZ's 2048-block wrap: no jump). s1 and s2 are 21 degrees apart with close wavelengths: they
// beat into sets of bigger waves every ~5-6 crests. RMS slope 0.038 at strength 1. Added AFTER the ripples' grazing flattening:
// a 30-40 block wave bends the mirrored shores, trees and clouds in broad bands instead of shredding them, so it is not calmed
// toward the horizon; instead each train fades where a pixel spans more than 1/8..1/4 of its wavelength along it (crests that
// run along the view survive to the horizon) and what fades comes back as slope variance (a rough, not flat, surface: the
// Fresnel's cosine and the glint's width), as Distant Horizons' water already does (dh_terrain.fs.metal cosV). World-locked
// direction (a real swell comes from far storms; a 512-block pattern turning with the wind would slide). Computed by the terrain
// fragment like the fine ripples (shadeWaterDetailIn; inside shadeWaterNormal such code crashed the Metal compiler), into
// ShadeWaterIn.swell; shadeWaterAbove adds it. Live: ShadeWaterParams.swell (mcopt.shade.water.swell*), 0 = none.
#define SHADE_SWELL_COUNT 4
constant int3 SHADE_SWELL[SHADE_SWELL_COUNT] = { // 512-block lattice x, z (wavelengths 40.9, 33.8, 31.8, 22.8); slope a k in 1/1000
	int3(11, 6, 80), int3(15, 2, 56), int3(8, 14, 48), int3(19, 12, 40),
};
constant float SHADE_SWELL_PHASE[SHADE_SWELL_COUNT] = {0.9, 3.7, 5.3, 2.2};
#define SHADE_SWELL_MEAN 0.46576 // the mean of e^(sin - 1) = I0(1) / e: heights about the still level
#define SHADE_SWELL_VAR 0.1076   // the mean of (cos e^(sin - 1))^2 = I1(2) / 2 e^-2: a train's slope variance per (a k)^2
// x: absolute xz (shadeWaterXZ), t: shadeWaterTime, dxz: the position's screen derivatives (dfdx(p).xz, dfdy(p).xz), amp: the
// strength (> 0). Returns xy the slope (dh/dx, dh/dz) at amp, z the height at strength 1 (blocks about the still level), w the
// faded trains' slope variance at amp.
static SHADE_COLD float4 shadeWaterSwell(float2 x, float t, float4 dxz, float amp) {
	float4 o = 0.0;
	const float base = 6.2831853 / 512.0;
	for (int i = 0; i < SHADE_SWELL_COUNT; i++) {
		int3 l = SHADE_SWELL[i];
		float2 kv = float2(l.xy) * base;
		float k = length(kv); // (constants once unrolled)
		float2 dir = kv / k;
		float s = float(l.z) * 1e-3;
		// the pixel's extent along this train's wave vector, in wavelengths: full below 1/8, gone at 1/4
		float ext = max(abs(dot(dir, dxz.xy)), abs(dot(dir, dxz.zw))) * (k * (1.0 / 6.2831853));
		float lod = 1.0 - smoothstep(0.125, 0.25, ext);
		float th = dot(kv, x) + shadeWaterOmega(sqrt(9.81 * k) * 0.62) * t + SHADE_SWELL_PHASE[i];
		float c;
		float sn = sincos(th, c);
		float e = exp(sn - 1.0);
		float sa = s * amp;
		o.xy += dir * (sa * c * e * lod);
		o.z += (s / k) * (e - SHADE_SWELL_MEAN) * lod;
		o.w += sa * sa * SHADE_SWELL_VAR * (1.0 - lod * lod);
	}
	return o;
}
// (2.0.1 opt) baked 256^2 mipmapped swell pass (512-block tile, 2 blocks/texel -> >11 texels per shortest swell wave):
// rg = unit-amplitude slope (dh/dx, dh/dz), b = height at amp=1, a = |slope|^2 so mip filtering yields exact sub-pixel slope variance!
fragment half4 shade_water_bake_swell_fs(float4 pos [[position]], constant ShadeFrame &f [[buffer(16)]]) {
	float2 x = pos.xy * (512.0 / 256.0);
	float t = shadeWaterTime(f);
	const float base = 6.2831853 / 512.0;
	float2 g = 0.0;
	float h = 0.0;
	for (int i = 0; i < SHADE_SWELL_COUNT; i++) {
		int3 l = SHADE_SWELL[i];
		float2 kv = float2(l.xy) * base;
		float k = length(kv);
		float2 dir = kv / k;
		float s = float(l.z) * 1e-3;
		float th = dot(kv, x) + shadeWaterOmega(sqrt(9.81 * k) * 0.62) * t + SHADE_SWELL_PHASE[i];
		float c;
		float sn = sincos(th, c);
		float e = exp(sn - 1.0);
		g += dir * (s * c * e);
		h += (s / k) * (e - SHADE_SWELL_MEAN);
	}
	return half4(half2(g), half(h), half(dot(g, g)));
}
static inline float4 shadeWaterSwellSample(float2 x, float4 dxz, float amp, texture2d<half> swellTex) {
	half4 b = swellTex.sample(shadeWaveSampler, x * (1.0 / 512.0), gradient2d(dxz.xy * (1.0 / 512.0), dxz.zw * (1.0 / 512.0)));
	float2 g = float2(b.xy);
	float var = max(float(b.w) - dot(g, g), 0.0);
	return float4(g * amp, float(b.z), var * (amp * amp));
}
// The swell's slope s as the eye at unit view direction v (camera to point) sees it: a facet turned away from the eye by more
// than k tan(depression) would mirror below the horizon; in reality it hides behind the crest in front (Smith-like masking), so
// its slope along the view is clamped there (k 0.45 < 1/2: it mirrors just above the horizon, bright). Facets turned toward the
// eye stay: they mirror the higher, bluer sky and their Fresnel drops (the light and dark bands of a real sea at grazing views),
// and no reflected ray dips under the horizon for SSR to chase.
static inline float2 shadeWaterSwellMask(float2 s, float3 v, float k) {
	float2 vh = v.xz * rsqrt(max(dot(v.xz, v.xz), 1e-8));
	float al = dot(s, vh);
	return s + vh * (max(al, -k * (-v.y) * rsqrt(max(1.0 - v.y * v.y, 1e-6))) - al);
}
#ifdef MCOPT_HDR
// (S2) How much of the swell the water at camera-relative p gets: the open-water map near the camera (ShadeResources.waterOpen,
// WaterOpenScan: distance to the shore x the biome's gain; toroidal, 2 blocks per texel, 256 across: the 2048-block wrap of
// shadeWaterXZ is 8 tiles, so they agree), its outer ring's mean (wp.swell2.x) farther than the map reaches (faded over 96-120 blocks,
// which also hides the toroidal seam and a map a few frames behind a flight). 1 without a map (wp.swell2.x < 0).
static inline float shadeWaterOpen(float3 p, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> open) {
	if (wp.swell2.x < 0.0) return 1.0;
	constexpr sampler s(filter::linear, address::repeat, coord::normalized);
	float o = float(open.sample(s, shadeWaterXZ(p.xz, f) * (1.0 / 256.0), level(0.0)).r);
	return mix(o, wp.swell2.x, smoothstep(96.0, 120.0, length(p.xz)));
}
#endif
#endif

// ---- the surface ------------------------------------------------------------------------------------------------------------
#if defined(SHADE_OWN_TRANSLUCENT) && defined(SHADE_DYNLIGHT) && !defined(SHADE_LEAN_NODL)
#define SHADE_WATER_DYNLIGHT
#endif
#if defined(SHADE_WATER_WAKE) && !defined(SHADE_OWN_TRANSLUCENT)
// ---- the player's wake (SHADE_WATER_WAKE, mcopt.shade.water.wake; WaterWake.java) ---------------------------------------------
// A small height field that follows the player: a 2D wave equation on SHADE_WATER_WAKE_SIZE^2 texels over SHADE_WATER_WAKE_EXTENT
// blocks, stepped on the GPU at 60 Hz by shade_water_wake_fs (RGBA16F ping-pong: pressure, velocity, pressure gradient xz) and
// read by the water's fragments, which add its slope and height to the baked waves' (shadeWaterNormal). The grid is snapped to
// whole texels and scrolls with the player (the step reads its previous state shifted by the whole texels the eye moved).
// Technique: a damped 2D wave equation, as in Eclipse's player-reactive water (reference only: this shader is original, and every
// constant was retuned; docs/dev/WAKE.md has the equation term by term and the numbers). The player is a disc of pressure added each
// step while on water, entering or leaving it adds a splash, and a boat's disc is a little bigger.
struct ShadeWakeStep {
	float4 a; // xy: whole texels the grid moved since the last step (prev is read at pixel + this), zw: the disc's centre (texels, new grid)
	float4 b; // x the disc's radius (texels, 0 = none), y its pressure per step, z the time step (0 = only shift), w 1 = prev holds nothing
	float4 c; // x the pressure's damping per step (how long waves last), y the velocity's damping, z the spring, w unused
	float4 d; // a splash at the same centre (entering or leaving the water), this step only: x radius (texels, 0 = none), y pressure (negative = a dent)
};
fragment half4 shade_water_wake_fs(float4 pos [[position]], texture2d<half, access::read> prev [[texture(0)]], constant ShadeWakeStep &s [[buffer(0)]]) {
	int2 n = int2(prev.get_width(), prev.get_height());
	int2 i = int2(pos.xy);
	int2 j = i + int2(s.a.xy);
	bool empty = s.b.w > 0.5;
	// outside the grid (or the previous one): calm water (the edge's fade keeps it from showing)
#define SHADE_WAKE_READ(c) ((empty || any((c) < int2(1)) || any((c) > n - int2(2))) ? float2(0.0) : float2(prev.read(uint2(c)).xy))
	float2 st = SHADE_WAKE_READ(j);
	float pl = SHADE_WAKE_READ(j + int2(-1, 0)).x, pr = SHADE_WAKE_READ(j + int2(1, 0)).x;
	float pd = SHADE_WAKE_READ(j + int2(0, -1)).x, pu = SHADE_WAKE_READ(j + int2(0, 1)).x;
#undef SHADE_WAKE_READ
	float p = st.x, v = st.y;
	float d = s.b.z;
	if (d > 0.0) {
		v += d * (pl + pr + pu + pd - 4.0 * p) * 0.25; // the wave equation (stable below d = 1.4)
		p += d * v;
		v -= s.c.z * d * p;                           // the spring: waves, not sound
		v *= 1.0 - s.c.y * d;                          // velocity damping
		float2 c = float2(i) + 0.5 - 0.5 * float2(n);
		float fade = 1.0 - smoothstep(0.25 * float(n.x), 0.49 * float(n.x), length(c)); // the edge is calm: the grid scrolls over still water
		p *= s.c.x * fade;                             // pressure damping, so nothing builds up forever
		v *= fade;
		float r = s.b.x;
		float dd = length(float2(i) + 0.5 - s.a.zw);
		if (r > 0.0) p += s.b.y * (1.0 - smoothstep(0.7 * r, r, dd));
		if (s.d.x > 0.0) p += s.d.y * (1.0 - smoothstep(0.7 * s.d.x, s.d.x, dd)); // the splash
	}
	return half4(half(p), half(v), half((pr - pl) * 0.5), half((pu - pd) * 0.5));
}
#endif

struct ShadeWaterIn {
	float3 p;        // camera-relative position of the surface fragment
	float3 nFace;    // geometric face normal toward the camera, before any ripples (the reference for refraction)
	float footprint; // blocks per pixel on the surface (wave LOD)
	float2 flowDir;  // world xz direction of the current (flowing water's top faces), 0 for still water
	float2 pixel;    // fragment position (pixels, = memory row order of the copies)
	float depth;     // the fragment's depth (reversed-Z)
	half3 tint;      // vertex colour: biome water colour x vanilla AO
	half sky;        // sky light 0..1
	half shadow;     // sun/moon visibility at the surface (shadow map)
	half4 cave;      // (FT2.10) water the sky doesn't light (shadeWaterAbove): x the torch light's caustics weight, y the ripples' share in its
	                 // reflections, z its surroundings' share in them (the sky's shape in the place's light), w (FT2.11) moving water's look
	                 // (mcopt.shade.water.falls, ShadeLook.bloom.w; 0 = FT2.10): ripples on falling water's sides, rougher streaky currents
	float3 lit;      // light on an upward white surface (shadeLit(1, up, ...)): sun, sky and block light, radiance
#ifdef SHADE_WATER_DYNLIGHT
	constant ShadeDynLights *lights;
	texture3d<half> lightVis;
	uint2 lightMask; // top faces only, evaluated once the same normal as the sun glint is available
	half blockLight;
#endif
	float4 dxz;      // screen derivatives of the position's xz (dfdx(p).xz, dfdy(p).xz): the baked waves' mip/anisotropy
	float exposure;  // the exposure this frame is drawn with (M1: sf.time.z; M2 HDR: ShadeGpu.exposure.x)
	float prevExposure; // M2 HDR: the exposure `prev` was drawn with (ShadeGpu.exposure.z); 0 = no prev (M1, first frame)
	constant ShadeLook *look; // M2 HDR: the art layer (haze for what is read from `prev`); nullptr otherwise
	constant ShadeResources *res; // M3 HDR: ShadeResources (the clouds' reflection dome); nullptr otherwise
	float3 fog;      // the game's fog colour as radiance before exposure (the water seen from below, the TIR fallback)
	float4 detail;   // (SHADE_WATER_DETAIL, top faces) shadeWaterDetailIn: xy fine-ripple slope (world, before the strength),
	                 // z their height, w the pixel pattern; 0 where not computed
#ifdef SHADE_WATER_WAKE
	float3 wake;     // (SHADE_WATER_WAKE, top faces) shadeWaterWakeIn: xy the player's wake slope (world), z its height (blocks); 0 where none
#endif
#ifdef SHADE_WATER_SWELL
	float4 swell;    // (2026-11-02, still water's top faces seen from above) shadeWaterSwell at p; 0 = none
#endif
};

#ifdef SHADE_WATER_WAKE
constexpr sampler shadeWakeSampler(filter::linear, address::clamp_to_edge);
// The wake at a top face: xy its slope (world, dimensionless), z its height in blocks. 0 where the sim isn't running, past its
// edge, and for pixels coarser than ~2 texels (no mips: it would only alias). Slope = height scale x the stored gradient (per
// texel) / the texel's size in blocks. The slope's gain is artistic, not the height's derivative: at the true ratio (0.02 blocks of
// height per unit of pressure) the wake's slopes stay under 0.025 even running (WaterWake: numpy replica of the step), a tenth of
// what the ripples show; at 0.1 a splash starts at ~0.4 and a walk's wake is ~0.08.
#define SHADE_WATER_WAKE_H 0.02      // blocks of height per unit of pressure
#define SHADE_WATER_WAKE_SLOPE 0.1   // slope per unit of pressure gradient (per texel, over the texel's size in blocks)
static inline float3 shadeWaterWakeIn(ShadeWaterIn w, constant ShadeWaterParams &wp, texture2d<half> wake) {
	if (wp.wake.x <= 0.0) return float3(0.0);
	float2 q = (w.p.xz + wp.wake.zw) * wp.wake.y; // 0..1 over the grid
	float2 e = min(q, 1.0 - q);
	float k = wp.wake.x * saturate(min(e.x, e.y) * 12.0) * (1.0 - smoothstep(0.12, 0.35, w.footprint));
	if (k <= 0.0) return float3(0.0);
	half4 s = wake.sample(shadeWakeSampler, q);
	float slope = SHADE_WATER_WAKE_SLOPE * float(SHADE_WATER_WAKE_SIZE) * wp.wake.y * k;
	return float3(float2(s.zw) * slope, float(s.x) * SHADE_WATER_WAKE_H * k);
}
#endif

#ifdef SHADE_WATER_DETAIL
// M2.1's fine ripples on a top face (and, with the camera under water, the surface seen from below): the detail octave's slope (world units, before the wave strength), its height and the
// pixel pattern, for ShadeWaterIn.detail. The long swell alone read as smooth, blobby "clay" (and bent the bottom like
// jelly): calmer long waves plus a sample of the detail layer (the same wave set baked SHADE_WATER_DETAIL_SPEED times faster,
// shade_water_bake_detail_fs), SHADE_WATER_DETAIL_SCALE times smaller and turned 53 degrees, gives fine ripples (with their
// own mips: no shimmer far away; faded out by SHADE_WATER_DETAIL_FAR, where the waves are calm anyway). The slope of h(s R x) is s R^T grad h.
// Near the camera the sample point is pulled toward the centre of its 1/16-block cell (the block texture's pixel grid), so
// the ripples read like the pixel-art water texture, but each cell's value changes smoothly with time (no 10 fps texture
// animation steps); the snap ends before a cell gets smaller than a pixel (it would alias). Pattern: the crest-ness out to
// a footprint of SHADE_WATER_PATTERN_FAR blocks/pixel (0 farther): minus the field's Laplacian, which the shortest waves
// dominate (cell-sized features, not the swell), in standard deviations (sd 0.19). It must end with the cell snap: past
// it the unsnapped Laplacian of the two shortest (regular, plane) waves reads as a diamond lattice on mid-distance water
// (seen from a hill; out to 0.12 it did).
// Called by the terrain fragment before shadeWaterSurface: written inside shadeWaterNormal (inlined into the surface from
// above and from below, SSR, caustics), any version of it made the Metal compiler service crash building the HDR translucent
// pipeline (XPC_ERROR_CONNECTION_INTERRUPTED, macOS 26.6, M4), and as a noinline call it cost ~0.2 ms more in the bay
// view (WATER_M21.md, wp3 vs wp4).
// (no anisotropy: the long-wave sample carries it; the detail matters near the camera, where the footprint is round)
constexpr sampler shadeWaveDetailSampler(filter::linear, mip_filter::linear, address::repeat);
static inline float4 shadeWaterDetailIn(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> waves) {
	const float s = SHADE_WATER_DETAIL_SCALE;
	float far = 1.0 - smoothstep(0.6 * SHADE_WATER_DETAIL_FAR, SHADE_WATER_DETAIL_FAR, length(w.p));
	if (far <= 0.0) return float4(0.0);
	float2 xa = shadeWaterXZ(w.p.xz, f);
	float2 x = xa - w.flowDir * shadeWaterDrift(f, wp); // as shadeWaterNormal: flowing water carries its waves downstream
	float2 cell = (floor(xa * 16.0) + 0.5) * (1.0 / 16.0) - w.flowDir * shadeWaterDrift(f, wp);
#ifdef SHADE_WATER_SMOOTH
	// FT1.3 (style photon): no 1/16-block cells and no crest pattern: each cell tilted the reflection on its own, and mirrored
	// clouds and shores broke into small rectangles (Gael: "reflejos pixeleados")
	float q = 0.0, nearP = 0.0;
#else
	float near = 1.0 - smoothstep(0.03, 0.065, w.footprint);
	float q = near * SHADE_WATER_PIXEL;
	float nearP = 1.0 - smoothstep(0.6 * SHADE_WATER_PATTERN_FAR, SHADE_WATER_PATTERN_FAR, w.footprint);
#endif
	float g = (1.0 - q) * (s / SHADE_WAVE_TILE); // a snapped coordinate changes slower across the pixel
	float2 m = mix(x, cell, q);
	float2 gx = shadeWaterRot(w.dxz.xy) * g, gy = shadeWaterRot(w.dxz.zw) * g;
	half4 d = waves.sample(shadeWaveDetailSampler, shadeWaterDetailXZ(m) * (1.0 / SHADE_WAVE_TILE), gradient2d(gx, gy));
#ifndef SHADE_LEAN_NOFALLS
	if (wp.drift.w > 0.0 && any(w.flowDir != 0.0)) // a current's next drift period fading in (ShadeWater.drift)
		d = shadeWaterDriftMix(d, waves.sample(shadeWaveDetailSampler, shadeWaterDetailXZ(m + w.flowDir * wp.drift.y) * (1.0 / SHADE_WAVE_TILE),
		                                       gradient2d(gx, gy)), wp);
#endif
	return float4(shadeWaterRotT(float2(d.xy)) * (s * far), float(d.z) * far, -float(d.w) * (nearP / 0.19));
}
#endif

#ifdef SHADE_WATER_SMOOTH
// FT1.3 (style photon, after Photon's calm, mirror-like water: technique only, our own code): how much of the wave slopes the
// surface shows at camera-relative p. Calmer in clear weather; patches of calmer and rougher water ~200 blocks across that
// drift slowly (wind gusts, so a still lake isn't one repeated tile); flatter at grazing view angles, where the far surface
// mirrors the sky and shores like a calm lake does (and the waves would only alias into noise).
// x: the long swell's factor; y: the fine ripples' (they make the texture: they break the mirrored images into streaks and
// the sun into sparkles, as on real water, while the calm swell keeps far shores and clouds readable).
// In clear weather the long waves' slopes are wp.swell2.z (mcopt.shade.water.calm, 0.55 x the M2.1 set) and the fine ripples'
// wp.swell2.w (mcopt.shade.water.ripple, 2.0 x the M2.1 detail layer); rain brings them to 1 and 1.3 (2026-11-02: read every frame,
// they were startup defines).
static inline float2 shadeWaterCalm(float3 p, constant ShadeFrame &f, constant ShadeWaterParams &wp) {
	float t = shadeWaterTime(f);
	float2 x = shadeWaterXZ(p.xz, f);
	float patch = shadeWaterValueNoise(x * (1.0 / 190.0) + float2(t * 0.011, t * 0.007));
	float3 v = normalize(p - shadeEye(f.invViewProj));
	float graze = 0.55 + 0.45 * smoothstep(0.0, 0.1, abs(v.y));
	float rain = saturate(wp.state.z);
	return float2(mix(wp.swell2.z, 1.0, rain) * (0.6 + 0.8 * patch), mix(wp.swell2.w, 1.3, rain) * (0.75 + 0.5 * patch)) * graze;
}
#endif

// The wave normal at camera-relative p (+y up), and the height there. detail: the weight of M2.1's fine ripples
// (SHADE_WATER_DETAIL, w.detail; 0 = M2's long waves at full strength).
static float3 shadeWaterNormal(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> waves, thread float &height,
                               thread float &pattern, float detail = 1.0) {
	pattern = 0.0;
	float t = shadeWaterTime(f);
	float2 x = shadeWaterXZ(w.p.xz, f) - w.flowDir * shadeWaterDrift(f, wp); // flowing water carries its waves downstream (ShadeWater.drift)
#ifdef SHADE_LEAN_NOFALLS
	const float mv = 0.0;
#else
	float mv = shadeWaterMoving(float(w.cave.w), w.p); // (FT2.11) a current roughens them (mcopt.shade.water.falls)
#endif
#ifdef SHADE_WATER_SMOOTH
	const float fade = 1.0 / 170.0; // FT1.3: the ripples' texture carries farther (Gael's references: textured to the horizon)
#else
	const float fade = 1.0 / 90.0;
#endif
	float strength = wp.tune.x * (1.0 + 1.6 * wp.state.z) * (1.0 + (0.6 + SHADE_WATER_FLOW_ROUGH * mv) * length(w.flowDir)) * exp(-length(w.p) * fade);
#ifdef SHADE_WAVE_BAKE
	if (wp.state.w > 0.5) { // this frame's bake exists
		float2 gx = w.dxz.xy * (1.0 / SHADE_WAVE_TILE), gy = w.dxz.zw * (1.0 / SHADE_WAVE_TILE);
		half4 b = waves.sample(shadeWaveSampler, x * (1.0 / SHADE_WAVE_TILE), gradient2d(gx, gy));
#ifndef SHADE_LEAN_NOFALLS
		if (wp.drift.w > 0.0 && any(w.flowDir != 0.0)) // a current's next drift period fading in (ShadeWater.drift)
			b = shadeWaterDriftMix(b, waves.sample(shadeWaveSampler, (x + w.flowDir * wp.drift.y) * (1.0 / SHADE_WAVE_TILE), gradient2d(gx, gy)), wp);
#endif
		height = float(b.z) * strength;
		float2 gb = float2(b.xy) * strength;
#ifdef SHADE_WATER_DETAIL
		if (detail > 0.0) { // M2.1's fine ripples (shadeWaterDetailIn, computed by the caller)
			pattern = w.detail.w;
#ifdef SHADE_WATER_SMOOTH
			float2 calm = shadeWaterCalm(w.p, f, wp); // FT1.3: the swell calm, the ripples a little stronger (texture)
			height = (float(b.z) * (SHADE_WATER_LONG * calm.x) + w.detail.z * (SHADE_WATER_DETAIL_AMP * detail * calm.y)) * strength;
			gb = (float2(b.xy) * (SHADE_WATER_LONG * calm.x) + w.detail.xy * (SHADE_WATER_DETAIL_AMP * detail * calm.y)) * strength;
#else
			height = (float(b.z) * SHADE_WATER_LONG + w.detail.z * (SHADE_WATER_DETAIL_AMP * detail)) * strength;
			gb = (float2(b.xy) * SHADE_WATER_LONG + w.detail.xy * (SHADE_WATER_DETAIL_AMP * detail)) * strength;
#endif
		}
#ifdef SHADE_WATER_SMOOTH
		else {
			float c = shadeWaterCalm(w.p, f, wp).x;
			gb *= c;
			height *= c;
		}
#endif
#endif
#ifdef SHADE_WATER_WAKE
		height += w.wake.z; // the player's wake rides on whatever the waves are
		gb += w.wake.xy;
#endif
		return normalize(float3(-gb.x, 1.0, -gb.y));
	}
	// (2.0.1 opt) With SHADE_WAVE_BAKE, ShadeWater keeps the last bake bound so wp.state.w stays 1.0; compiling out the
	// dead 7-wave analytic fallback saves heavy register pressure across every water pixel.
	return float3(0.0, 1.0, 0.0);
#else
	float lap;
	float2 g = shadeWaves(x, t, strength, w.footprint, lap, height);
#ifndef SHADE_LEAN_NOFALLS
	if (wp.drift.w > 0.0 && any(w.flowDir != 0.0)) { // a current's next drift period fading in (ShadeWater.drift)
		float lap2, height2;
		float2 g2 = shadeWaves(x + w.flowDir * wp.drift.y, t, strength, w.footprint, lap2, height2);
		g = g * wp.drift.z + g2 * wp.drift.w;
		height = height * wp.drift.z + height2 * wp.drift.w;
	}
#endif
	return normalize(float3(-g.x, 1.0, -g.y));
#endif
}

#ifndef SHADE_LEAN_NOFALLS
// A cliff or sky behind a falling sheet is not its bed. Fade the thin-sheet model into
// ordinary streams on gentler slopes, and out before WaterFlowScan switches variants.
constant float SHADE_WATER_SHEET_DEPTH = 2.0;

// Add the wave slopes to the current's plane. A flat wave field must give back the face
// itself, even on a ramp viewed almost horizontally.
static inline float3 shadeWaterFlowNormal(float3 wave, float3 face) {
	return normalize(wave + float3(face.x, 0.0, face.z) * (wave.y / face.y));
}

#ifdef SHADE_WAVE_BAKE
// (FT2.11) Falling water's sides (vertical faces of the water; FT2.10 drew them as flat glass): the baked wave field laid on the face,
// SHADE_WATER_FALL_SCALE times finer, drawn out downward by 1 / SHADE_WATER_FALL_STRETCH and sliding down at SHADE_WATER_FALL_SCROLL
// (streaks running down the fall, as the vanilla flow texture runs down in Complementary and BSL, here as waves: Gael wants the realistic
// water everywhere). Strength k (ShadeWaterIn.cave.w, faded with distance and toward grazing views, where Photon fades its waves on
// such faces too: the ripples would only alias there). White water: thin aerated streaks running down the fall faster than
// the ripples (three octaves of value noise, cells 1/7 block wide and ~3 tall). Let unresolved streaks fade
// instead of painting their mean over the whole sheet. The terrain fragment lays them over the result.
#define SHADE_WATER_FALL_SCALE 3.0
#define SHADE_WATER_FALL_STRETCH 0.3
#define SHADE_WATER_FALL_SLOPE 0.9         // the slopes' scale at k = 1 (x the finer field's own: ~8x a calm lake's ripples; t1 at 0.45 hardly showed)
#define SHADE_WATER_FALL_SCROLL (192.0 / SHADE_WATER_CLOCK_WRAP) // tiles per second down (a whole number of tiles per clock wrap: no jump)
#define SHADE_WATER_FALL_FOAM 0.32
#define SHADE_WATER_FOAM_SCROLL (8960.0 / SHADE_WATER_CLOCK_WRAP) // noise cells per second down (2.19; whole cells per wrap: no jump)
// Whether a water face of geometric normal ny (y component) is a falling water's side with this look on (mv = ShadeLook.bloom.w) and
// this frame's bake there.
static inline bool shadeWaterIsFall(float ny, float mv, constant ShadeWaterParams &wp) {
	return mv > 0.0 && abs(ny) < 0.5 && wp.state.w > 0.5;
}
// The face normal of a falling water's side tilted by its ripples (w: the surface as filled in for shadeWaterSurface, nFace still the
// geometric one). (2.0.1 opt) SHADE_COLD keeps waterfall normal/foam registers out of open-ocean water pixels.
static SHADE_COLD float3 shadeWaterFallNormal(ShadeWaterIn w, constant ShadeFrame &f, texture2d<half> waves) {
	float3 nf = w.nFace;
	float3 v = normalize(w.p - shadeEye(f.invViewProj));
	float3 tu = normalize(float3(-nf.z, 0.0, nf.x)); // across the fall (horizontal, in the face)
	float2 xa = shadeWaterXZ(w.p.xz, f);
	float ya = w.p.y + f.cameraFract.y + fmod(f.cameraBlock.y, 2048.0);
	float2 c = float2(dot(xa, tu.xz), ya * SHADE_WATER_FALL_STRETCH) * (SHADE_WATER_FALL_SCALE / SHADE_WAVE_TILE);
	c.y += shadeWaterTime(f) * SHADE_WATER_FALL_SCROLL;
	// the field's texels per pixel across the fall (the finer axis): its mip
	float lod = max(log2(max(w.footprint * (SHADE_WATER_FALL_SCALE * float(SHADE_WAVE_BAKE_SIZE) / SHADE_WAVE_TILE), 1e-4)), 0.0);
	half4 b = waves.sample(shadeWaveSampler, c, level(lod));
	float k = shadeWaterMoving(float(w.cave.w), w.p) * SHADE_WATER_FALL_SLOPE * exp(-length(w.p) * (1.0 / 120.0)) * smoothstep(0.0, 0.3, abs(dot(nf, v)));
	float2 s = float2(b.xy) * (float2(SHADE_WATER_FALL_SCALE, SHADE_WATER_FALL_SCALE * SHADE_WATER_FALL_STRETCH) * k);
	return normalize(nf - s.x * tu - s.y * float3(0.0, 1.0, 0.0));
}
// The white water's share at camera-relative p on a falling water's side of geometric normal nf, footprint blocks per pixel, mv the
// look's strength.
static SHADE_COLD float shadeWaterFallFoam(float3 p, float3 nf, float footprint, float mv, constant ShadeFrame &f) {
	if (footprint >= 0.08) return 0.0;
	float3 tu = normalize(float3(-nf.z, 0.0, nf.x));
	float2 xa = shadeWaterXZ(p.xz, f);
	float ya = p.y + f.cameraFract.y + fmod(f.cameraBlock.y, 2048.0);
	float2 q = float2(dot(xa, tu.xz) * 7.0, ya * 0.35 + shadeWaterTime(f) * SHADE_WATER_FOAM_SCROLL);
	float nz = 0.5 * shadeWaterValueNoise(q) + 0.3 * shadeWaterValueNoise(q * 2.0 + float2(17.3, 5.1)) + 0.2 * shadeWaterValueNoise(q * 4.0 + float2(3.7, 41.9));
	float near = 1.0 - smoothstep(0.03, 0.08, footprint); // cells of 1/7 block: below ~2 pixels across they'd alias
	return SHADE_WATER_FALL_FOAM * near * smoothstep(0.45, 0.8, nz) * min(shadeWaterMoving(mv, p), 1.5) * exp(-length(p) * (1.0 / 120.0));
}
#endif
#endif

// Caustic focusing (1 = none) on a bottom at camera-relative pf, depth dy under the surface: the waves where the sun's rays
// that reach pf crossed the surface, up-sun of it (shade_m2.metal shadeCausticFocus).
static float shadeWaterCaustics(float3 pf, float dy, constant ShadeFrame &f, constant ShadeWaterParams &wp, float3 l, float soft) {
	float2 x = shadeWaterXZ(pf.xz + l.xz / max(l.y, 0.25) * dy, f);
	float kk = min(dy, 5.0) * 0.25 * 3.2 * wp.tune.x * (1.0 + 0.8 * wp.state.z) * soft;
	return shadeCausticFocus(x, shadeWaterTime(f), kk);
}
#ifdef MCOPT_GI
// (mcopt.shade.ptgi.test.caustics) The same caustics with the sun's direction in the water (Snell at the author's index,
// 1.333, as shadeWaterBelow refracts) for the up-sun walk to where its rays crossed the surface, and divided by their mean
// at this kk (shadeCausticMean), so that over a patch of bottom they move light without adding or taking any.
static float shadeWaterCausticsGi(float3 pf, float dy, constant ShadeFrame &f, constant ShadeWaterParams &wp, float3 l, float soft) {
	float3 lw = l.y > 0.0 && l.y < 0.9999 ? -refract(-l, float3(0.0, 1.0, 0.0), 1.0 / 1.333) : l;
	float2 x = shadeWaterXZ(pf.xz + lw.xz / max(lw.y, 0.25) * dy, f);
	float kk = min(dy, 5.0) * 0.25 * 3.2 * wp.tune.x * (1.0 + 0.8 * wp.state.z) * soft;
	return shadeCausticFocus(x, shadeWaterTime(f), kk) / shadeCausticMean(kk);
}
// (mcopt.shade.ptgi.test.refraction) The traced refraction's four trace texels around this fragment whose surface is this
// fragment's (by height relative to the eye) and whose ray is of the kind asked for: bent through the surface, or reflected
// whole (tir). on, lit and sky are the bilinear weights of the texels whose hit is on screen, lit off screen, or the sky;
// offset and light their means; path and fade the means over the on-screen and lit texels.
struct ShadeWaterRefracted {
	float on, lit, sky;
	float2 offset;
	float3 light;
	float path, fade;
};
static ShadeWaterRefracted shadeWaterRefractRead(texture2d<half> t, float2 pixel, float2 size, float heightToEye, bool tir) {
	ShadeWaterRefracted r;
	r.on = r.lit = r.sky = r.path = r.fade = 0.0;
	r.offset = 0.0;
	r.light = 0.0;
	float2 grid = float2(t.get_width(), t.get_height() / 2);
	float2 tp = pixel * grid / size - 0.5;
	uint extra = uint(grid.y);
	float2 b0 = floor(tp), fr = tp - b0;
	float taken = 0.0;
	for (int k = 0; k < 4; k++) {
		int2 o = int2(k & 1, k >> 1);
		uint2 q = uint2(clamp(int2(b0) + o, int2(0), int2(grid) - 1));
		float wk = (o.x ? fr.x : 1.0 - fr.x) * (o.y ? fr.y : 1.0 - fr.y);
		half4 a = t.read(q);
		if (wk <= 0.0 || a.a == 0.0h || abs(float(a.a) - heightToEye) > 0.06) continue;
		half4 e = t.read(q + uint2(0, extra));
		if ((e.a < 0.0h) != tir) continue;
		if (a.r >= 0.0h) {
			r.light += float3(a.rgb) * wk;
			r.lit += wk;
		} else if (a.r < -2.5h) {
			r.offset += float2(e.rg) * wk;
			r.on += wk;
		} else {
			if (a.r > -1.5h) r.sky += wk;
			continue;
		}
		r.path += float(e.b) * wk;
		r.fade += abs(float(e.a)) * wk;
		taken += wk;
	}
	if (r.on > 0.0) r.offset /= r.on;
	if (r.lit > 0.0) r.light /= r.lit;
	if (taken > 0.0) {
		r.path /= taken;
		r.fade /= taken;
	}
	return r;
}
#endif

// The shore foam's patches (shadeWaterAbove): the edge's foam cut into drifting patches, only over a floor that faces up, fading
// with distance.
static inline float shadeWaterFoam(float foam, float height, float2 pxz, float2 uvR, float2 size, float dist, constant ShadeFrame &f, depth2d<float> depth) {
	float2 x = shadeWaterXZ(pxz, f);
	float t = shadeWaterTime(f);
	float nz = 0.65 * shadeWaterValueNoise(x * 1.7 + float2(t * 0.11, t * 0.07)) + 0.35 * shadeWaterValueNoise(x * 4.3 - float2(t * 0.17, -t * 0.13));
	foam *= smoothstep(0.42, 0.72, nz) * saturate(height * 12.0 + 0.3);
	// the floor's facing from the depth copy (two neighbours): walls and steep drops get none
	uint2 q = uint2(min(uvR * size, size - 2.0));
	float3 f0 = shadeWaterViewPoint(depth, q, size, f), fx = shadeWaterViewPoint(depth, q + uint2(1, 0), size, f),
	       fz = shadeWaterViewPoint(depth, q + uint2(0, 1), size, f);
	float3 fn = cross(fx - f0, fz - f0);
	float upness = abs(fn.y) / max(length(fn), 1e-6);
	return foam * smoothstep(0.55, 0.85, upness) * (1.0 - smoothstep(16.0, 28.0, dist));
}

// (candidate 7) how far the mirrored images' normal is pulled toward the face's (the ripples' share in the reflection direction:
// 1 - this): wp.swell2.y (mcopt.shade.water.mirrorCalm), 0.55 before candidate 7 (and where the value is unset)
static inline float shadeWaterMirrorCalm(constant ShadeWaterParams &wp) { return wp.swell2.y > 0.0 ? wp.swell2.y : 0.55; }

#ifdef SHADE_WATER_MIRROR_AA
// (2026-11-06; research-taa-flicker.md fix 5, after Kaplanyan et al. 2016 and Tokuyoshi & Kaplanyan 2019/2021 specular antialiasing:
// technique only, our own code) The shading normal's spread across this 2x2 quad (its differences to the horizontal and vertical
// neighbours): ripples smaller than a pixel turn n a different way in each pixel and from frame to frame (the camera moves the
// samples over them), so they flip the mirrored ray and the glint's facet. Its variance (capped at 0.18) x wp.mirror.x calms the
// mirrored images' normal toward the face's (all the way at the cap) and widens the glint's lobe (alpha^2 + it); ripples a few
// pixels wide differ little between neighbours and keep their tilt. Every lane must call it (quad shuffles).
static inline float shadeWaterRippleVar(float3 n, constant ShadeWaterParams &wp) {
	float3 dx = n - quad_shuffle_xor(n, 1), dy = n - quad_shuffle_xor(n, 2);
	return min(0.5 * (dot(dx, dx) + dot(dy, dy)), 0.18) * wp.mirror.x;
}
static inline float shadeWaterCalmAA(float calm, float kr2) { return min(calm + (1.0 - calm) * kr2 * (1.0 / 0.18), 1.0); }
#define SHADE_MIRROR_CALM(wp, w) shadeWaterCalmAA(shadeWaterMirrorCalm(wp) - 0.4 * float((w).cave.y), rippleVar)
#else
#define SHADE_MIRROR_CALM(wp, w) (shadeWaterMirrorCalm(wp) - 0.4 * float((w).cave.y))
#endif

#ifdef SHADE_WATER_SWELL
// (2026-11-02, water round 1; STUDY.md "what we could do: water" item 2) The normal the mirrored images (SSR, the rendered sky)
// follow: calmer than the shading's for the ripples (n mixed toward the face's by calm: they wobble the images instead of shredding
// them), and the swell's slope sw (as added to n) at its own share (wp.swell3.x, mcopt.shade.water.swellRefl): 0.45 = as the
// ripples' (the swell is part of n); 1 = all of it: a long smooth wave bends whole shores and clouds without breaking them, so the
// far sea shows the sky's light-and-dark bands as Complementary's does (study only). The atmosphere LUT's direction is
// mix(rs, rr, 0.6): it follows 0.4 + 0.6 x share of the swell (0.67 at 0.45, all of it at 1), the ripples as before. The glint keeps
// the shading normal n (the swell whole, the ripples whole: the sun's own glitter road).
static inline float3 shadeWaterMirrorN(float3 n, float3 nFace, float calm, float2 sw, float share) {
	if (all(sw == 0.0)) return normalize(mix(n, nFace, calm));
	float3 nr = normalize(mix(normalize(n * (1.0 / n.y) + float3(sw.x, 0.0, sw.y)), nFace, calm)); // the ripples' part, calmed
	return normalize(nr * (1.0 / nr.y) + float3(-sw.x, 0.0, -sw.y) * share);
}
#endif

// The sky of this frame's opaque HDR copy toward a direction (clip = viewProj x it): rgb its radiance, a how much of it is on screen
// there (faded out at the screen's edges, 0 behind anything that stands in front of the sky).
static inline float4 shadeWaterSeenSky(float4 clip, texture2d<half> scene, depth2d<float> depth, float2 size, float2 tex, float exposure) {
	if (clip.w <= 1e-4) return 0.0;
	float2 uv = clip.xy / clip.w * 0.5 + 0.5;
	float2 edge = min(uv, 1.0 - uv);
	float weight = smoothstep(0.0, 0.06, min(edge.x, edge.y));
	if (weight <= 0.0) return 0.0;
	float2 st = clamp(uv * size, 0.5, size - 0.5) / tex;
	// All four taps must be sky to avoid dragging a bright island edge into the reflection.
	constexpr sampler nearest(coord::normalized, filter::nearest, address::clamp_to_edge);
	if (any(depth.gather(nearest, st) > 0.0)) return 0.0;
	return float4(shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, st, level(0.0)).rgb, exposure), weight);
}

#if !defined(SHADE_LEAN_OW) && !defined(SHADE_LEAN_NETHER)
// The End sky is already in this frame's opaque HDR copy, including during the dragon fight. Sample only
// unobstructed sky in the live render rectangle. Terrain reflections belong to the SSR march.
static inline float3 shadeWaterEndSky(float3 dir, float4 clip, constant ShadeFrame &f, texture2d<half> scene,
                                     depth2d<float> depth, float2 size, float2 tex, float exposure) {
	float4 seen = shadeWaterSeenSky(clip, scene, depth, size, tex, exposure);
	if (seen.a >= 0.999) return seen.rgb;
	// Off screen, soften the rim over the ripples. No stars, curtains or noise lookups per water pixel.
	float3 sky = shadeEndEclipse(shadeEndGradient(dir.y, f), dir, f, 0.009, false);
	return mix(sky, seen.rgb, seen.a);
}
#endif

#ifdef SHADE_WATER_DYNLIGHT
// One pass over the cell, using dynlight.metal's attenuation and visibility. Weight the specular term per source:
// the player's omnidirectional light sits at the eye, so a straight-down view gets water's 2% reflectance instead
// of the boosted glint of a separate light. Keep this loop out of the registers of unlit water pixels.
static SHADE_COLD float3 shadeWaterLights(constant ShadeDynLights &dl, texture3d<half> vis, uint2 mask, float3 p, half block,
                                          float3 n, float3 V, thread float3 &spec) {
	float m = 1.0 - saturate(dot(n, V));
	float m2 = m * m;
	float fres = 0.02 + 0.98 * m2 * m2 * m;
	const float shininess = 160.0;
	const float norm = (shininess + 8.0) * (1.0 / 8.0);
	float3 diffuse = 0.0, glint = 0.0;
	for (uint word = 0u; word < 2u; ++word) {
		uint bits = mask[word];
		while (bits != 0u) {
			constant ShadeDynLight &light = dl.lights[32u * word + ctz(bits)];
			bits &= bits - 1u;
			float3 l;
			float d;
			float3 c = shadeDlOne(dl, light, p, n, false, vis, l, d);
			if (all(c == 0.0)) continue; // outside its reach shadeDlOne leaves l unset
			diffuse += c;
			float3 h = l + V;
			h *= rsqrt(max(dot(h, h), 1e-8));
			float weight = light.shape.y > 0.5 ? fres : 0.25 + 3.0 * fres;
			glint += c * (light.color.w * norm * pow(saturate(dot(n, h)), shininess) * weight);
		}
	}
	float k = dl.params.y * (1.0 - 0.5 * shadeDlCurve(float(block)));
	spec = glint * (k * dl.params.z);
	return diffuse * k;
}
#endif

// Water seen from above (or a side face): reflection (SSR over the sky, sun glint), refraction of the bottom, absorption and
// in-scattering along the path through the water, caustics on the bottom, shoreline foam. Composites what is behind the
// water itself (draw with alpha 1). Radiance before exposure, without air fog between the camera and the surface.
static float3 shadeWaterAbove(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> lut, sampler lutS,
#ifdef MCOPT_GI
                              texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<half> waves, texture2d<float> hz, texture2d<half> waterGi,
                              texture2d<half> waterReflect, texture2d<half> waterRefract SHADE_RH_PARAMS) {
#else
                              texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<half> waves, texture2d<float> hz SHADE_RH_PARAMS) {
#endif
	float3 pe = w.p - shadeEye(f.invViewProj); // from the eye: view bobbing moves it (shade_common.metal)
	float dist = length(pe);
	float3 v = pe / max(dist, 1e-4);
	bool top = w.nFace.y > 0.5;
	float height = 0.0, pattern = 0.0;
#ifdef SHADE_WFAR_ANY
	float farT = shadeWaterFarT(wp, dist); // (1.2.9 far water: the near draw's fade toward the far draw's look)
#endif
	float3 n = w.nFace;
#ifdef SHADE_WATER_SWELL
	float cosV0 = 0.0; // (2026-11-02) the cosine without the swell, where there is one (wp.swell.w)
	float2 sw = 0.0;   // the swell's slope as added to n (masked)
#endif
	if (top) {
		n = shadeWaterNormal(w, f, wp, waves, height, pattern);
#if defined(SHADE_WEATHER) && defined(SHADE_RIPPLES) && !defined(SHADE_LEAN_DRY)
		// M3 weather: raindrop rings on water under open sky (weather_surface.metal), faded out where they would alias
		if (wp.state.z > 0.02 && w.sky > 0.95h) {
			// ShadeWeather.packLine: bit 13 distinguishes an explicit 0% from older frames without the slider.
			uint wx = uint(f.wxLine.w);
			float wxRipples = (wx & 8192u) != 0u ? float((wx >> 6u) & 127u) * 0.01 : 1.0;
			float rf = 1.0 - smoothstep(0.03, 0.06, w.footprint);
			if (wxRipples > 0.005 && rf > 0.0) {
				float2 rs = shadeWxRipples(shadeWxXZ(w.p.xz, f), f.sunPath.w, min(wp.state.z * 1.1, 1.0), w.footprint) * (rf * 1.4 * wxRipples);
				n = normalize(n + float3(-rs.x, 0.0, -rs.y));
			}
		}
#endif
		// grazing angles: normals average out across a pixel and the far water calms into a mirror
		float graze = 1.0 - saturate(-v.y);
		n = normalize(mix(n, float3(0.0, 1.0, 0.0), 0.8 * graze * graze * graze * graze));
#ifdef SHADE_WATER_SWELL
		// (2026-11-02) the swell after that flattening (a 23-41 block wave doesn't average out across a pixel; where it would, the
		// caller's shadeWaterSwell has faded it into roughness), as the eye sees it (masked), its slope added to the ripples'
		if (any(w.swell != 0.0)) {
			cosV0 = max(dot(-v, n), 0.02);
			sw = shadeWaterSwellMask(w.swell.xy, v, wp.swell.y);
			n = normalize(n * (1.0 / n.y) + float3(-sw.x, 0.0, -sw.y));
		}
#endif
#ifndef SHADE_LEAN_NOFALLS
		if (any(w.nFace.xz != 0.0)) n = shadeWaterFlowNormal(n, w.nFace);
#ifdef SHADE_WAVE_BAKE
	} else if (shadeWaterIsFall(w.nFace.y, float(w.cave.w), wp)) {
		n = shadeWaterFallNormal(w, f, waves);
#endif
#endif
	}
#ifndef SHADE_LEAN_NOFALLS
	float flowRange = shadeWaterMoving(1.0, w.p);
	float sheet = (1.0 - smoothstep(0.78, 0.96, abs(w.nFace.y))) * flowRange;
	// Keep the signed reflection for slopes and walls. A downward miss has no sky behind
	// it even on a ramp too shallow to limit absorption. Flat lakes keep their horizon.
	float slope = 1.0 - smoothstep(0.96, 1.0, w.nFace.y);
	float miss = max(sheet, slope * flowRange * (1.0 - smoothstep(0.0, 0.15, reflect(v, n).y)));
	float horizon = mix(0.01, -1.0, miss);
#else
	const float horizon = 0.01;
#endif
#ifdef SHADE_WATER_DYNLIGHT
	float3 dlSpec = 0.0;
	if ((w.lightMask.x | w.lightMask.y) != 0u) {
		w.lit += f.ambientBlock.xyz * shadeWaterLights(*w.lights, w.lightVis, w.lightMask, w.p, w.blockLight, n, -v, dlSpec);
		dlSpec *= f.ambientBlock.xyz;
	}
#endif
	float cosV = max(dot(-v, n), 0.02);
#ifdef SHADE_WATER_SWELL
	if (cosV0 > 0.0) {
		// its share in the Fresnel (wp.swell.w: 1 physical, facets toward the eye mirror less and show the body; 0 the cosine without
		// it), and the trains a pixel averages over make the surface rough there, not flat
		float c = mix(cosV0, cosV, wp.swell.w);
		cosV = sqrt(c * c + w.swell.w * wp.swell.w);
	}
#endif
#ifdef SHADE_WATER_MIRROR_AA
	float rippleVar = shadeWaterRippleVar(n, wp); // (2026-11-06) the ripples a pixel can't resolve (quad-uniform here)
#endif
	float fres = min(shadeWaterFresnel(cosV) * wp.tune.z, 1.0); // (1.2.7, audit B12: the Reflections slider above 100 % made the
	// mix below extrapolate, the water brighter than the sky it mirrors, a white band toward the horizon)
#ifdef MCOPT_GI
	// mcopt.shade.ptgi.test.reflections.strength, a look option (0, physical, by default): with the traced mirror the water
	// reflects at least this share, in percent from bit 5 of giControl.y (ShadePixelGi; bit 4 is rough metals).
	if (waterReflectEnabled && w.look != nullptr) fres = max(fres, min(float(uint(w.look->giControl.y) >> 5u) * 0.01, 1.0));
#endif
#ifdef SHADE_LEAN_ABOVE
#ifdef SHADE_WATER_SWELL
	float3 rr = reflect(v, shadeWaterMirrorN(n, w.nFace, SHADE_MIRROR_CALM(wp, w), sw, wp.swell3.x)); // (2026-11-02: the swell at its own share)
#else
	float3 rr = reflect(v, normalize(mix(n, w.nFace, SHADE_MIRROR_CALM(wp, w))));
#endif
	rr = normalize(float3(rr.x, max(rr.y, horizon), rr.z));
	float4 dcRr = f.viewProj * float4(rr, 0.0); // (2.0.1 opt) shared by shadeWaterPanoWanted and shadeWaterSkyRefl
#endif
#ifdef MCOPT_GI
	// The traced mirror (top faces): the four nearest trace texels whose water surface is this fragment's, by height
	// relative to the eye. Their terrain hits replace the screen-space hit; their sky keeps the sky term below. Near the
	// traced volume's side the hits fade into the screen-space hit (tracedFade, from the texture's second grid). A quad
	// whose four lanes all have it at full share skips the screen-space march.
	float3 traced = 0.0;
	float tracedHit = 0.0, tracedFade = 1.0;
	bool tracedValid = false, tracedQuad = false;
	if (waterReflectEnabled) {
		if (top) {
			float2 grid = float2(waterReflect.get_width(), waterReflect.get_height() / 2);
			float2 size = shadeWaterRenderSize(f, float2(scene.get_width(), scene.get_height()));
			float2 tp = w.pixel * grid / size - 0.5;
			uint extra = uint(grid.y);
#ifdef SHADE_LEAN_ABOVE
			// Ripples: the traced image is a flat mirror's. The ripple turns the mirrored ray to rr, and the point it meets t
			// beyond the surface shows in the flat mirror where the eye sees that point's image below the plane: look up
			// there. t from the nearest texel's share of the way (t / (dist + t)); the shift is at most 3% of the screen.
			uint2 c0 = uint2(clamp(int2(round(tp)), int2(0), int2(grid) - 1));
			half4 c = waterReflect.read(c0);
			float share = float(waterReflect.read(c0 + uint2(0, extra)).g);
			if (c.a < 0.0h && c.r >= 0.0h && abs(float(c.a) - pe.y) <= 0.06 && share > 0.0) {
				float t = min(dist * share / max(1.0 - share, 1e-3), 128.0);
				float3 x = w.p + rr * t;
				x.y = 2.0 * w.p.y - x.y;
				float4 a = f.viewProj * float4(x, 1.0), b = f.viewProj * float4(w.p, 1.0);
				float2 shift = (a.xy / max(a.w, 1e-4) - b.xy / max(b.w, 1e-4)) * 0.5 * size;
				float len = length(shift);
				if (len > 0.01) tp += shift * (min(len, 0.03 * size.y) / len) * grid / size;
			}
#endif
			float2 b0 = floor(tp), fr = tp - b0;
			float hits = 0.0, skies = 0.0, fades = 0.0;
			for (int k = 0; k < 4; k++) {
				int2 o = int2(k & 1, k >> 1);
				uint2 q = uint2(clamp(int2(b0) + o, int2(0), int2(grid) - 1));
				float wk = (o.x ? fr.x : 1.0 - fr.x) * (o.y ? fr.y : 1.0 - fr.y);
				half4 t = waterReflect.read(q);
				if (wk <= 0.0 || t.a >= 0.0h || abs(float(t.a) - pe.y) > 0.06) continue;
				if (t.r >= 0.0h) {
					traced += float3(t.rgb) * wk;
					hits += wk;
					fades += float(waterReflect.read(q + uint2(0, extra)).r) * wk;
				} else if (t.r > -1.5h) skies += wk;
			}
			tracedValid = hits + skies >= 0.5;
			if (tracedValid) {
				tracedHit = hits / (hits + skies);
				tracedFade = (fades + skies) / (hits + skies);
				traced /= max(hits, 1e-6);
			}
		}
		tracedQuad = shadeQuadMin(tracedValid && tracedFade > 0.999 ? 1.0 : 0.0) > 0.5;
	}
#endif
	float tHit = -1.0; // (candidate 7) the SSR hit's distance along the mirrored ray (-1: the sky, or no march)
#if defined(SHADE_SSR) && defined(SHADE_LEAN_ABOVE)
	float4 ssrHit = float4(0.0);
	float ssrW = 0.0;
	float fq = shadeQuadMax(shadeWaterFresnel(cosV));
#ifdef SHADE_WFAR_SSR
	// (1.2.9 far water) the near draw's scene reflections fade out toward D; quads wholly past it don't march
	float farSsr = 1.0 - farT, farQ = shadeQuadMax(farSsr);
#ifdef MCOPT_GI
	if (!tracedQuad && !SHADE_FAR_NOSSR && farQ > 0.0 && fq > 0.022 && wp.tune.y > 0.0 && !SHADE_WDEV_IS(f, SHADE_WDEV_NO_SSR)) {
#else
	if (!SHADE_FAR_NOSSR && farQ > 0.0 && fq > 0.022 && wp.tune.y > 0.0 && !SHADE_WDEV_IS(f, SHADE_WDEV_NO_SSR)) {
#endif
		ssrHit = shadeSsrT(w.p + n * 0.02, rr, w.pixel, wp.tune.y, w.exposure, w.prevExposure, f, w.look, scene, depth, prev, hz, tHit, wp.mirror.y, top ? wp.mirror.z : 0.0, w.res, 0, true, dcRr);
		ssrW = ssrHit.a * smoothstep(0.022, 0.03, fq) * farSsr;
	}
#else
#ifdef MCOPT_GI
	if (!tracedQuad && fq > 0.022 && wp.tune.y > 0.0 && !SHADE_WDEV_IS(f, SHADE_WDEV_NO_SSR)) { // (1.1) tune.y 0: the player turned screen reflections off
#else
	if (fq > 0.022 && wp.tune.y > 0.0 && !SHADE_WDEV_IS(f, SHADE_WDEV_NO_SSR)) { // (1.1) tune.y 0: the player turned screen reflections off
#endif
		ssrHit = shadeSsrT(w.p + n * 0.02, rr, w.pixel, wp.tune.y, w.exposure, w.prevExposure, f, w.look, scene, depth, prev, hz, tHit, wp.mirror.y, top ? wp.mirror.z : 0.0, w.res, int(wp.far.z) & 7, true, dcRr);
		ssrW = ssrHit.a * smoothstep(0.022, 0.03, fq);
	}
#endif
#endif

	// --- what is behind the surface: refraction, absorption, in-scattering, caustics
	float2 tex = float2(scene.get_width(), scene.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float2 uv = w.pixel / size; // over the rendered rect
	float wSurf = shadeLinearW(w.depth, f);
	uint2 px0 = uint2(min(w.pixel, size - 1.0));
	float w0 = shadeWaterSceneW(depth, px0, f);
	float2 uvR = uv;
	float wR = w0;
	// (2.0.1 opt) over deep distant ocean with no opaque floor behind the surface, skip refraction shift + 2nd depth read
	bool refractScene = w0 < SHADE_WATER_SKY_W || dist < 48.0;
#ifndef SHADE_LEAN_NOFALLS
	refractScene = refractScene || sheet > 0.0;
#endif
	if (refractScene) {
		float dw0 = w0 < SHADE_WATER_SKY_W ? w0 - wSurf : 64.0;
#ifndef SHADE_LEAN_NOFALLS
		dw0 = mix(dw0, min(dw0, SHADE_WATER_SHEET_DEPTH), sheet);
#endif
		// only the waves' tilt shifts the bottom (a flat surface doesn't), more for deeper water, in view space
		float3 tilt = (f.view * float4(n - w.nFace, 0.0)).xyz;
#ifdef SHADE_WATER_DETAIL
		float2 shift = tilt.xy * (0.16 * min(max(dw0, 0.0), 4.0)); // M2.1: a small shift (M2's bent underwater blocks like jelly)
#else
		float2 shift = tilt.xy * (0.4 * min(max(dw0, 0.0), 6.0));
#endif
		if (w.look != nullptr) shift *= w.look->user1.w; // (1.1) user1.w: the player's refraction
		uvR = clamp(uv + float2(f.proj[0][0] * shift.x, f.proj[1][1] * shift.y) * (0.5 / max(wSurf, 0.5)), 0.5 / size, 1.0 - 0.5 / size);
		uint2 pxR = uint2(uvR * size);
		wR = all(pxR == px0) ? w0 : shadeWaterSceneW(depth, pxR, f);
		if (wR < wSurf) { // the shifted sample is in front of the water: no refraction there
			uvR = uv;
			wR = w0;
		}
	}
#ifdef MCOPT_GI
	// The traced refraction (constant 63, ptgi_water_refraction.metal): the flat surface's bend, found by a traced ray, on
	// top of the ripple shift above. Where the eye sees the bent ray's hit on screen the lookup moves by the traced offset
	// (faded out over the traced volume's last 3 blocks, to the lookup above), and the path in the water is the bent ray's;
	// an off-screen hit brings its traced light. Without a texel of it (no trace, or deferred) everything here is as above.
	// The player's refraction (user1.w, his Refraction slider) governs it as it does his shift: 0 none, his strength scales it.
	ShadeWaterRefracted bent;
	bent.on = bent.lit = 0.0;
	float bendScale = w.look != nullptr ? max(w.look->user1.w, 0.0) : 1.0;
	if (waterRefractEnabled && top && bendScale > 0.0) {
		bent = shadeWaterRefractRead(waterRefract, w.pixel, size, pe.y, false);
		bent.fade *= min(bendScale, 1.0);
		if (bent.on >= 0.5) {
			float2 uvT = clamp(uvR + bent.offset * (bent.fade * max(bendScale, 1.0)) / size, 0.5 / size, 1.0 - 0.5 / size);
			float wT = shadeWaterSceneW(depth, uint2(uvT * size), f);
			if (wT >= wSurf) {
				uvR = uvT;
				wR = wT;
			} else bent.on = 0.0; // (in front of the water there: the lookup above)
		}
	}
	bool bentLit = bent.lit >= 0.5 && bent.on < 0.5 && bent.fade >= 0.5;
#endif
	bool hasFloor = wR < SHADE_WATER_SKY_W; // something behind the water (else the sky: deep water to the horizon)
	float lView = hasFloor ? max(wR - wSurf, 0.0) * dist / max(wSurf, 1e-3) : 1e4;
	float dy = top ? lView * saturate(-v.y) : lView * 0.5;
#ifdef MCOPT_GI
	float3 bedPoint = w.p + v * lView; // where the caustics fall: along the view, or the bent ray
	if (bent.on >= 0.5 || bentLit) {
		// The bend moves where the bottom appears, not how much water the author's model puts in front of it: the bent hit's
		// depth under the surface (the bent ray by the author's index, shadeWaterBelow's) goes through his own geometry,
		// the view's slant to that depth, so a flat bottom at a given depth keeps his absorption and in-scattering exactly.
		float3 t = refract(v, float3(0.0, 1.0, 0.0), 1.0 / 1.333);
		float depthUnder = bent.path * saturate(-t.y);
		float slant = depthUnder / max(saturate(-v.y), 0.05);
		lView = bentLit ? slant : mix(lView, slant, bent.fade);
		dy = bentLit ? depthUnder : mix(dy, depthUnder, bent.fade);
		hasFloor = true;
		bedPoint = w.p + t * bent.path;
	}
#endif
	half3 sigmaT = shadeWaterExtinction(w.tint, w.look);
	// (2.0.1 opt) compute Beer-Lambert transmittance BEFORE sampling sceneCopy: over deep ocean or horizon water where no
	// floor is visible (or transmittance is extinguished to < 2e-4), skip both sceneCopy.sample and caustics completely!
	half3 tBottom = hasFloor ? exp(-sigmaT * half(min(lView + dy, 512.0))) : half3(0.0h);
	half3 tView = hasFloor ? exp(-sigmaT * half(min(lView, 512.0))) : half3(0.0h);
	bool transmit = hasFloor;
	float bodyShare = 1.0 - fres;
#ifndef SHADE_LEAN_NOFALLS
	if (sheet > 0.0) {
		// Limit just the optical path (including the incident leg), never the real depth for
		// shoreline, caustics or traced hits. The scene copy also contains sky at clear depth.
		half3 through = exp(-sigmaT * half(min(lView, SHADE_WATER_SHEET_DEPTH)));
		tView = mix(tView, through, half(sheet));
		tBottom = mix(tBottom, through, half(sheet));
		transmit = true;
	}
	bodyShare = max(bodyShare, miss);
#endif
#ifdef MCOPT_GI
	float3 bottom = float3(0.0), tracedBottom = 0;
	bool hasTracedLight = waterGiEnabled;
#else
	float3 bottom = float3(0.0);
#endif
#ifdef SHADE_PRICE_NOBOTTOM
	bottom = float3(0.02, 0.05, 0.08);
#else
#ifdef MCOPT_GI
	half3 visible = hasTracedLight ? tView : tBottom;
	if (transmit && max3(visible.r, visible.g, visible.b) * half(bodyShare) > 2e-4h) {
#else
	if (transmit && max3(tBottom.r, tBottom.g, tBottom.b) * half(bodyShare) > 2e-4h) {
#endif
		bottom = shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, uvR * size / tex).rgb, w.exposure);
#ifdef MCOPT_GI
		// The GI paths already integrated attenuation from the source to the riverbed.
		// Apply only the water-to-camera leg to this part of the refracted scene.
		if (hasTracedLight) {
			float2 giSize = float2(waterGi.get_width(), waterGi.get_height());
			tracedBottom = min(bottom, shadeWaterSceneRadiance(waterGi.sample(shadeWaterLinear, uvR * size / giSize).rgb, w.exposure));
			bottom -= tracedBottom;
		}
		if (bentLit) { // an off-screen hit of the bent ray: all of it traced light, which already crossed the water to it
			bottom = 0.0;
			tracedBottom = bent.light;
		}
#endif
#if defined(SHADE_CAUSTICS) && !defined(SHADE_PRICE_NOCAUSTICS)
		if (!SHADE_FAR_NOCAUS && top && wp.tune.w > 0.0 && dy > 0.05 && dy < 18.0) {
			float sv = saturate(float(w.shadow));
			float sunL = f.lightDirWorld.w > 0.5 ? sv * 4.0 / (3.0 * sv + 1.0) * saturate(f.lightDirWorld.y * 4.0) * smoothstep(0.55, 0.9, float(w.sky)) : 0.0;
			float torchL = float(w.cave.x) * (1.0 - sunL);
			float light = sunL + torchL;
			float2 lod = shadeCausticLod(w.footprint); // fine lines alias far away: softened, then faded
			float fade = light * exp(-dy * 0.2) * saturate(dy * 3.0) * lod.y;
			if (fade > 0.02) {
				float3 cl = sunL >= torchL ? f.lightDirWorld.xyz : float3(0.0, 1.0, 0.0);
#ifdef MCOPT_GI
				float g = 0.75 * fade * wp.tune.w;
				if (waterCausticsEnabled) {
					// energy-kept: the focus over its mean, one gain both ways (his bright lines' gain, at most 1, so never negative)
					float c = shadeWaterCausticsGi(bedPoint, dy, f, wp, cl, lod.x);
					bottom *= 1.0 + (c - 1.0) * min(g * max(wp.mirror.w, 0.0), 1.0);
				} else {
					float c = shadeWaterCaustics(bedPoint, dy, f, wp, cl, lod.x), e = c * 0.8 - 1.0;
					bottom *= 1.0 + e * (e > 0.0 ? min(g * wp.mirror.w, 3.0) : min(g, 1.0));
				}
#else
				float c = shadeWaterCaustics(w.p + v * lView, dy, f, wp, cl, lod.x);
				float g = 0.75 * fade * wp.tune.w, e = c * 0.8 - 1.0;
				bottom *= 1.0 + e * (e > 0.0 ? min(g * wp.mirror.w, 3.0) : min(g, 1.0));
#endif
			}
		}
#endif
	}
#endif
	// light scattered toward the eye inside the water: what reaches a mean depth of ~2 blocks, single-scattering albedo
	float3 inScatter = shadeWaterScatter(w.lit, sigmaT);
#ifdef MCOPT_GI
	float3 body = bottom * float3(tBottom) + tracedBottom * float3(tView) + inScatter * float3(1.0h - tView);
#else
	float3 body = bottom * float3(tBottom) + inScatter * float3(1.0h - tView);
#endif
#if defined(SHADE_WATER_DETAIL) && !defined(SHADE_WATER_SMOOTH)
	body *= 1.0 + 0.13 * clamp(pattern, -1.5, 2.5) + 0.35 * smoothstep(0.9, 2.0, pattern);
#endif
#ifdef SHADE_WATER_SWELL
	if (top && wp.swell.z > 0.0 && f.lightDirWorld.w > 0.5 && any(w.swell.xy != 0.0)) {
		float3 l = f.lightDirWorld.xyz;
		float2 vh = v.xz * rsqrt(max(dot(v.xz, v.xz), 1e-8)), lh = l.xz * rsqrt(max(dot(l.xz, l.xz), 1e-8));
		float ahead = saturate(dot(vh, lh));                                          // the sun behind the waves
		float low = smoothstep(0.0, 0.05, l.y) * (1.0 - smoothstep(0.12, 0.45, l.y)); // golden hour only
		float crest = saturate(w.swell.z * 2.5 + 0.5);                                 // 0 trough .. 1 crest
		float face = saturate(dot(w.swell.xy, vh) * 20.0);                             // the face toward the eye
		float g = wp.swell.z * ahead * ahead * ahead * low * crest * crest * face * float(w.shadow);
		// (2026-12-09, a cave's pools under the sea glowed at sunset) and by the sky light, as the sun on the terrain is (shadeLit2's gate):
		// w.shadow alone is not the sun's reach. With no sky light terrain_own.metal does not ask the shadow map and passes 1 (the terrain's
		// gate is 0 there), and the open-water map is the surface's, so a pool 80 blocks under the open sea gets its swell: this glow lit
		// it in the sun's colour at golden hour, moving with the crests. f.ambientSky.w: mcopt.shade.water.swellGlowSky (1; 0 = before)
		float sunSky = float(w.sky);
		g *= mix(1.0, f.flags.z != 0 ? smoothstep(0.3, 0.8, sunSky) : sunSky * sunSky * sunSky * sunSky, f.ambientSky.w);
		if (g > 0.0) body += f.sunColor.rgb * float3(exp(-sigmaT * 1.5h) * (half3(SHADE_WATER_SIGMA_S) / sigmaT)) * (4.0 * g);
	}
#endif

	// --- reflection: the sky (only as open as the sky light says), SSR over it, the sun's glint
	float open = float(shadeSkyCurve(w.sky));
	float3 r = reflect(v, n);
	float3 rs = float3(r.x, abs(r.y), r.z);
#ifndef SHADE_LEAN_ABOVE
#ifdef SHADE_WATER_SWELL
	float3 rr = reflect(v, shadeWaterMirrorN(n, w.nFace, SHADE_MIRROR_CALM(wp, w), sw, wp.swell3.x));
#else
	float3 rr = reflect(v, normalize(mix(n, w.nFace, SHADE_MIRROR_CALM(wp, w))));
#endif
	rr = normalize(float3(rr.x, max(rr.y, horizon), rr.z));
	float4 dcRr = f.viewProj * float4(rr, 0.0);
#endif
	float3 rl = normalize(mix(rs, rr, 0.6));
	// the stars' share kept (mcopt.shade.water.starRefl), and with .starReflSoft spread by the waves: the
	// mirrored sky follows the calm normal rr, but the surface's own normal sends each pixel's reflection |rs - rr| away from it, and a
	// point of light seen through that spread keeps about (footprint / spread)^2 of its peak (0.06 rad: no change on still water)
#ifndef SHADE_WATER_STARS
	const float starKeep = 1.0;
#else
	float starKeep = 1.0;
	float3 starFlat = float3(0.0);
	{
		uint q = uint(round(fract(wp.far.z) * 256.0)); // 0: untouched (ShadeWater.starReflCode)
		bool soft = q >= 101u;
		starKeep = q == 0u ? 1.0 : float(soft ? q - 101u : q) * 0.01;
		if (soft) { float sp = length(rs - rr) / 0.06; starKeep /= 1.0 + sp * sp; }
		// (mcopt.shade.water.starReflFixed, user1.y bit 16) the stars where the face itself mirrors them (shadeWaterStarFlat): none
		// is kept of the rippled mirror's
		// (not in the variants whose sky reflection leaves out the on-screen sky: Fast, the far band, the pricing ones)
#if defined(SHADE_WOFF_FAST) || defined(SHADE_PRICE_NOSKY) || defined(SHADE_WOFF_REFL)
		const bool starScreen = false;
#else
		const bool starScreen = !SHADE_FAR_NOSKY;
#endif
		if (starScreen && q != 0u && top && w.prevExposure > 0.0 && w.look != nullptr && ((int(w.look->user1.y) >> 16) & 1) != 0) {
			float3 rf = reflect(v, w.nFace);
			rf = normalize(float3(rf.x, max(rf.y, horizon), rf.z));
			// the share alone: the waves' spread (.starReflSoft) follows each ripple, so under a camera that walks it would dim
			// every star to its mean and give them back at the first halt. (Asking the catalogue's cells first, to spare nine
			// pixels in ten the read of last frame's image, cost four times the read: 0.41 against 0.11 ms on a lake at 4K.)
			// No read where the mirror returns too little of a star to show: under 1.25 % of it (looking down into the water,
			// where Fresnel leaves 2 %), fading in up to 2.5 %.
			float pctF = float(soft ? q - 101u : q) * 0.01, show = fres * pctF * 80.0 - 1.0;
			if (f.sunDirWorld.w < -0.10 && show > 0.0) {
				float4 pf = w.look->prevViewProjNoJitter * float4(rf, 0.0);
				float2 uvF = pf.xy / max(pf.w, 1e-4) * 0.5 + 0.5;
				if (pf.w > 1e-4 && all(uvF > 0.0) && all(uvF < 1.0)) {
					float3 sF = float3(prev.sample(shadeWaterLinear, uvF, level(0.0)).rgb) / w.prevExposure;
					if (shadeLuma(sF) > shadeStarGate(f))
						starFlat = shadeWaterStarFlat(sF, uvF, rf, lut, lutS, depth, prev, w.prevExposure, f, *w.look, pctF) * (open * saturate(show));
				}
			}
			starKeep = 0.0;
		}
	}
#endif
#if defined(SHADE_SSR) && defined(SHADE_LEAN_ABOVE)
	bool needSkyRefl = ssrW < 0.999;
#else
	bool needSkyRefl = true;
#endif
#ifdef MCOPT_GI
	if (tracedValid) needSkyRefl = tracedHit < 0.999 || tracedFade < 0.999;
#endif
#ifndef SHADE_LEAN_NOFALLS
	// A sheet mirrors the surroundings when SSR hits. On a miss, keep the transmitted
	// scene instead of folding a downward ray into a bright patch of sky.
	if (miss >= 1.0) needSkyRefl = false;
#endif
	float3 refl = 0.0;
#if !defined(SHADE_LEAN_OW) && !defined(SHADE_LEAN_NETHER) && !defined(SHADE_WOFF_REFL)
	if (needSkyRefl && f.flags.x == SHADE_DIM_END) {
		refl = shadeWaterEndSky(rr, dcRr, f, scene, depth, size, tex, w.exposure);
	} else
#endif
	if (needSkyRefl) {
#ifdef SHADE_WOFF_REFL
		refl = 0.0;
#elif defined(SHADE_WOFF_FAST)
		if (open > 0.001) refl = shadeWaterSkyRefl(rl, rr, w.p, w.exposure, 0.0, f, w.look, w.res, lut, lutS, depth, prev, 1.0, true, dcRr, starKeep) * open;
#elif defined(SHADE_PRICE_NOSKY)
		if (open > 0.001) refl = shadeSkyLookup(rl, lut, lutS, f) * open;
#elif defined(SHADE_WFAR_SKY)
		if (open > 0.001) refl = shadeWaterSkyRefl(rl, rr, w.p, w.exposure, SHADE_FAR_NOSKY ? 0.0 : w.prevExposure, f, w.look, w.res, lut, lutS, depth, prev, 1.0 - farT, true, dcRr, starKeep) * open;
#else
		if (open > 0.001) refl = shadeWaterSkyRefl(rl, rr, w.p, w.exposure, w.prevExposure, f, w.look, w.res, lut, lutS, depth, prev, 1.0, true, dcRr, starKeep) * open;
#endif
		// (FT2.10, w.cave.z) where no sky lights the water, what it mirrors beyond SSR (off screen, behind the camera) was black: the
		// waves had nothing to show by, and a strip of water in a cave read as flat dark glass next to a lake's rippled sky (Gael
		// 2026-10-10: "debería de verse así con la textura realista siempre, aunque solo sea una fila"). Its surroundings instead: the
		// clear sky's shape (bright toward the horizon, dimmer above, as walls lit around and a darker ceiling) in the light and colour
		// of the place (the surface's own light, torches), as lit walls of albedo ~0.5. The same ripples then show as on a lake
#ifndef SHADE_WOFF_REFL
		if (w.cave.z > 0.0h) {
#else
		if (false) {
#endif
			float sk = shadeLuma(shadeSkyLookup(float3(rl.x, max(rl.y, 0.0), rl.z), lut, lutS, f));
			float3 env = w.lit * (0.5 * sk / max(shadeLuma(f.ambientSky.rgb), 1e-6));
			refl = mix(refl, env, float(w.cave.z));
		}
	}
#ifndef SHADE_LEAN_NOFALLS
	refl = mix(refl, body, miss);
#endif
#ifdef MCOPT_GI
	float3 skyRefl = refl;
#endif
	float hitWeight = 0.0;
#ifdef SHADE_SSR
#ifdef SHADE_LEAN_ABOVE
	hitWeight = ssrW;
	refl = mix(refl, ssrHit.rgb, hitWeight); // (candidate 8: the panorama's share past the screen's sides is in it, shadeSsrResolve)
#else
	// looking steeply down (within ~45 degrees of straight down) the surface reflects 2% and what it would mirror is mostly
	// behind the camera: no march there, faded in up to ~50 degrees (quad-uniform: SSR's lanes work together)
	float fq = shadeQuadMax(shadeWaterFresnel(cosV));
#ifdef MCOPT_GI
	if (!tracedQuad && fq > 0.022 && wp.tune.y > 0.0 && !SHADE_WDEV_IS(f, SHADE_WDEV_NO_SSR)) { // (1.1) tune.y 0: the player turned screen reflections off
#else
	if (fq > 0.022 && wp.tune.y > 0.0 && !SHADE_WDEV_IS(f, SHADE_WDEV_NO_SSR)) { // (1.1) tune.y 0: the player turned screen reflections off
#endif
		float4 hit = shadeSsrT(w.p + n * 0.02, rr, w.pixel, wp.tune.y, w.exposure, w.prevExposure, f, w.look, scene, depth, prev, hz, tHit, wp.mirror.y);
		hitWeight = hit.a * smoothstep(0.022, 0.03, fq);
		refl = mix(refl, hit.rgb, hitWeight);
	}
#endif
#endif
#ifdef MCOPT_GI
	if (tracedValid) { // traced terrain in place of the screen-space hit; the traced sky share keeps the sky term
		refl = mix(refl, mix(skyRefl, traced, tracedHit), tracedFade); // (near the volume's side, toward the screen-space hit)
		hitWeight = mix(hitWeight, tracedHit, tracedFade);
		if (tracedFade > 0.999) tHit = -1.0; // (the reflection history reprojects it as sky: P1 keeps no hit distance)
	}
#endif
#ifdef SHADE_WATER_RHIST
	// (2026-11-06; work/notes/2026-11-06/research-taa-flicker.md fix 2, after Frostbite's SSSR "reflection depth" reprojection and NRD's
	// virtual motion: techniques only, our own code) The mirrored image's OWN history. Gael still saw the reflections near the camera
	// shimmer walking, running and jumping: the TAA reprojects a water pixel by its surface, but what it mirrors moves on screen as the
	// point behind the mirror (the virtual point, along the view ray at the eye's distance + the hit's), so the TAA clips that history
	// away; and SHADE_WATER_RTR below blends the whole colour by the Fresnel (0.8 F: ~10 % history 20-25 degrees above the surface).
	// Here the reflection term alone (before the Fresnel) keeps a history at the world target's resolution (mcwater.m, ping-pong):
	// read where the virtual point was last frame (the sky: its direction at infinity) in last frame's jittered raster, from texels
	// last frame wrote (their tag) for about the same virtual distance, kept inside this 2x2 quad's range of reflections widened by
	// wp.rhist.w (no ghost of anything it doesn't show now), blended by wp.rhist.x. Then written back for the next frame (top faces in
	// front of the opaque scene only).
	if (wp.rhist.x > 0.0) {
		float3 rlo = float3(shadeQuadMin(refl.r), shadeQuadMin(refl.g), shadeQuadMin(refl.b)); // (every lane: quad-uniform)
		float3 rhi = float3(shadeQuadMax(refl.r), shadeQuadMax(refl.g), shadeQuadMax(refl.b));
		bool hitV = hitWeight > 0.5 && tHit > 0.0;
		float vNow = hitV ? min(dist + tHit, 50000.0) : 60000.0;
		bool front = wSurf <= w0 * 1.0005 + 0.01; // this fragment is in front of the opaque scene (else the depth test drops it)
		if (top && front && wp.rhist.y > 0.5 && w.look != nullptr) {
			float4 pc = w.look->prevViewProjNoJitter * (hitV ? float4(w.p + v * tHit, 1.0) : float4(v, 0.0));
			if (pc.w > 1e-4) {
				// last frame's jittered raster: its pixel centre c + 0.5 showed the unjittered point c + 0.5 - jitter (ShadeFrame.jitter.zw)
				float2 tp = ((pc.xy / pc.w + f.jitter.zw) * 0.5 + 0.5) * size - 0.5;
				float2 b0 = floor(tp), fr = tp - b0;
				float3 acc = 0.0;
				float wsum = 0.0;
				for (int k = 0; k < 4; k++) {
					int2 q = int2(b0) + int2(k & 1, k >> 1);
					if (any(q < 0) || any(float2(q) > size - 1.0)) continue;
					half4 h = rhPrev.read(uint2(q));
					float a = float(h.a) * -wp.rhist.z; // > 0: written last frame
					float wk = ((k & 1) != 0 ? fr.x : 1.0 - fr.x) * ((k >> 1) != 0 ? fr.y : 1.0 - fr.y);
					if (a > 0.0 && abs(a - vNow) < 0.2 * vNow + 1.0) {
						acc += float3(h.rgb) * wk;
						wsum += wk;
					}
				}
				if (wsum > 0.3) {
					float3 pad = ((rhi - rlo) * 0.5 + rhi * 0.05) * wp.rhist.w;
					refl = mix(refl, clamp(acc / wsum, rlo - pad, rhi + pad), wp.rhist.x * saturate(wsum * 2.0 - 0.6));
				}
			}
		}
		if (top && front) rhOut.write(half4(half3(clamp(refl, 0.0, 60000.0)), half(vNow * wp.rhist.z)), uint2(w.pixel));
	}
#endif
	// the sun's (or moon's) glint: rougher with distance (normals average out: long glitter roads) and in rain; it carries
	// its own Fresnel, hidden where SSR found something in front of the sky
	float soft = smoothstep(0.15, 0.85, float(w.shadow));
	// (new moon) by night the glint is the moon's disc mirrored: it follows the disc's brightness (moonDirWorld.w, 0 at the new
	// moon) over the moonlight's (0.35 + 0.65 phase: the light keeps a floor so new-moon nights aren't black). Before, the new
	// moon's 35 % lit a full moon road on the water under a sky with no moon
	float glintMask = soft * open * (1.0 - hitWeight) * shadeGlintDisc(f);
#if !defined(SHADE_LEAN_OW) && !defined(SHADE_LEAN_NETHER)
	if (f.flags.x == SHADE_DIM_END) glintMask = 0.0; // the eclipsed disc has a luminous rim, no sun at its centre
#endif
	float3 glint = float3(0.0);
#if !defined(SHADE_PRICE_NOGLINT) && !defined(SHADE_WOFF_GLINT) && !defined(SHADE_WOFF_REFL)
	// (2.0.1 opt) skip GGX roughness/spec and sparkle ALU when shadowed, occluded by SSR hit, or in a cave (glintMask == 0: exact)
	if (glintMask > 0.0) {
#ifdef SHADE_WATER_GLINT_GRAZE
		// M3 (mcopt.shade.waterGlintGraze): the widening only at grazing views, where a pixel's footprint stretches along the
		// view over many waves (low over the sea: the glitter road as before). Seen from high up the waves are resolved: the
		// widened lobe lit the near water from a low sun as a broad glow, which the terrain's long sunset shadows cut into
		// bright rectangles (Gael's sunset report, 2026-10-07)
		float far = saturate(dist / 110.0) * (1.0 - smoothstep(0.1, 0.4, -v.y));
#else
		float far = saturate(dist / 110.0);
#endif
		// (candidate 5, Gael's Photon references: the sun's road there is a narrow column of separate bright dashes) the base roughness
		// x wp.swell3.z (mcopt.shade.water.glintSharp): the resolved ripples already spread the road; 0.035 drew each facet's sun ~4x the
		// sun disk, a broad smooth ribbon
		float alpha = 0.035 * wp.swell3.z + 0.10 * far + 0.06 * wp.state.z;
#ifdef SHADE_WATER_SWELL
		alpha = sqrt(alpha * alpha + w.swell.w); // (2026-11-02) the swell a pixel averages over widens the glitter road
#endif
#ifdef SHADE_WATER_MIRROR_AA
		alpha = sqrt(alpha * alpha + rippleVar); // (2026-11-06) and so do the ripples a pixel can't resolve
#endif
		float spec = shadeGgxSpec(n, v, f.lightDirWorld.xyz, alpha);
#if defined(SHADE_WATER_GLITTER) && defined(SHADE_WATER_DETAIL)
		// (2026-11-02; STUDY.md "what we could do: water" item 3, after Complementary's sparkle term: technique only, our own code;
		// mcopt.shade.water.glitter, 0 = none) glitter: the glint times a facet contrast ((n_r.l) / (n.l))^4 from a rougher normal n_r:
		// facets tilted toward the sun light up, those tilted away go dark, so near the camera the road breaks into sparkles. n_r is n
		// plus the fine ripples' slope turned 90 degrees, at 1.5x the waves' strength: the same ripple features, but a tilt uncorrelated
		// with n's (a rougher normal made of n's own ripples would light exactly the facets the glint already picks, n ~ h, and only
		// reshape the road). Divided by its mean for that spread (E(1 + d)^4 = 1 + 6 s2 + 3 s2^2; s2 = the extra tilt's variance along
		// the sun, RMS ripple slope 0.077 per axis x 1.5 x the waves' strength, less what the mips average away at this footprint and
		// the ripples' own fade with distance, over (n.l)^2), so the road keeps ~0.8-0.95 of its energy (a Monte Carlo of the formula, sun
		// elevation sine 0.05-0.8; ~6-8 % of the road's pixels over 3x at golden hour). With a grazing sun the extra tilt is capped so
		// that spread stays <= 0.3 (else a few clamped sparkles and a dark road). It fades back to the plain glint by 0.6 blocks per pixel
		// (no sub-pixel sparkles to flicker under TAAU): far away the road stays smooth.
		if (top && wp.swell3.y > 0.0 && spec > 0.0) {
			float near = (1.0 - smoothstep(0.08, 0.6, w.footprint)) * wp.swell3.y;
			if (near > 0.0) {
				float3 l = f.lightDirWorld.xyz;
				float nl = max(dot(n, l), 0.02);
				float k = min(1.5 * wp.tune.x, 7.1 * nl * rsqrt(max(1.0 - nl * nl, 1e-4))); // (the cap: 0.0059 k^2 (1 - nl^2) / nl^2 <= 0.3)
				float3 nr = normalize(n * (1.0 / max(n.y, 0.1)) + float3(w.detail.y * k, 0.0, -w.detail.x * k)); // + the ripples' slope turned 90 degrees
				float r = max(dot(nr, l), 0.0) / nl;
				float dfar = 1.0 - smoothstep(0.6 * SHADE_WATER_DETAIL_FAR, SHADE_WATER_DETAIL_FAR, length(w.p));
				float keep = saturate(log2(1.9 / max(w.footprint, 1e-3)) * (1.0 / 4.3)); // the ripple octaves the mips keep
				float s2 = 0.0059 * k * k * dfar * dfar * keep * saturate(1.0 - nl * nl) / (nl * nl);
				float contrast = (r * r) * (r * r) / (1.0 + 6.0 * s2 + 3.0 * s2 * s2);
				spec *= clamp(1.0 + (contrast - 1.0) * near, 0.0, 16.0);
			}
		}
#endif
		// (moon glint) hidden with the disc behind the clouds where their shadow doesn't reach (shade_clouds.metal shadeGlintClouds)
		float seen = w.look != nullptr && w.res != nullptr ? shadeGlintClouds(f.lightDirWorld.xyz, *w.look, w.res->cloudDome) : 1.0;
		glint = f.sunColor.rgb * min(spec, 60.0) * (glintMask * seen);
	}
#endif

	float3 color = mix(body, refl, fres) + glint * (wp.tune.z * (w.look != nullptr ? w.look->user2.x : 1.0)); // (1.1) user2.x: the glint
	// (fantasy style) the iridescent rim on the water's crests: the same cyan->violet Fresnel edge the terrain has, on the
	// surface's own normal against the eye. It is ADDITIVE, like the terrain's: a light of its own, not a tint of the water.
	// It rides the crests (where the surface turns away from the eye), so it traces the swell's ridges.
	if (w.look != nullptr && w.look->fantasyMagic.x > 0.0) {
		// sceneLight: the water's own radiance here (body + reflection + glint), so the rim is a fraction of what the surface
		// reflects rather than a fixed radiance onto a near-black sea (see shadeFantasyRim).
		float3 rim = shadeFantasyRim(half3(n), pe, w.sky, dist, color, *w.look);
		color += rim * (open * 0.5 + 0.5);
	}
	if (f.flags.w == 5) return float3(hitWeight, fres, 0.0) / max(w.exposure, 1e-3);                               // debug: SSR hits, Fresnel

#if defined(SHADE_SSRH_DEBUG) && defined(SHADE_LEAN_ABOVE)
	if (f.flags.w == 10) return (tHit == -2.0 ? ssrHit.rgb : float3(0.0, 0.0, 0.2)) / max(w.exposure, 1e-3);         // debug: the exact march's work
#endif
	if (f.flags.w == 6) return float3(saturate(lView / 16.0), saturate(dy / 8.0), hasFloor ? 0.0 : 1.0) / max(w.exposure, 1e-3); // debug: path, depth

#if defined(SHADE_WATER_RTR) && !defined(SHADE_PRICE_NORTR)
	if (!SHADE_FAR_NORTR && wp.swell3.w > 0.0 && w.prevExposure > 0.0 && w.look != nullptr && w.res != nullptr && w.look->ssr.y > 0.5) {
#ifdef SHADE_WFAR_RTR
		float kT = wp.swell3.w * fres * (1.0 - farT); // (1.2.9 far water: faded out toward D)
#else
		float kT = wp.swell3.w * fres;
#endif
		bool wantRtr = top && kT >= 0.04;
		if (simd_any(wantRtr)) {
			float3 qlo = float3(shadeQuadMin(color.r), shadeQuadMin(color.g), shadeQuadMin(color.b));
			float3 qhi = float3(shadeQuadMax(color.r), shadeQuadMax(color.g), shadeQuadMax(color.b));
			if (wantRtr) {
				bool far = !(hitWeight > 0.5 && tHit > 0.0);
				float4 pc = w.look->prevViewProjNoJitter * (far ? float4(v, 0.0) : float4(w.p + v * tHit, 1.0));
				float2 uvp = pc.xy / pc.w * 0.5 + 0.5;
				if (pc.w > 0.0 && all(uvp > 0.0) && all(uvp < 1.0)) {
					constexpr sampler nearestClamp(filter::nearest, address::clamp_to_edge, coord::normalized);
					float pd = float(w.res->prevDepth.sample(nearestClamp, uvp).r);
					float vd = wSurf; // (2.0.1 opt) linear view depth already computed at wSurf (saves mat4xvec4)
					if (pd < 60000.0 && abs(pd - vd) < 0.3 * vd + 1.0) {
						float3 hp = float3(prev.sample(shadeWaterLinear, uvp).rgb) / w.prevExposure;
						float3 pad = (qhi - qlo) * 0.25 + qhi * 0.02;
						color = mix(color, clamp(hp, qlo - pad, qhi + pad), kT);
					}
				}
			}
		}
	}
#endif
	// (mcopt.shade.water.starReflFixed) the stars the flat face mirrors, after the two temporal blends above
#ifdef SHADE_WATER_STARS
#ifndef SHADE_LEAN_NOFALLS
	color += starFlat * (fres * (1.0 - miss) * (1.0 - hitWeight));
#else
	color += starFlat * (fres * (1.0 - hitWeight));
#endif
#endif

#if defined(SHADE_FOAM) && !defined(SHADE_PRICE_NOFOAM)
	if (top && hasFloor && dist < 28.0) {
		// where the bottom comes up to the surface: sparse, broken patches that drift with the water (a scrolling two-octave
		// value noise and the wave crests), only over a floor that faces up (a submerged wall is no beach), fading out with
		// distance (no thin bright contour lines along every shore)
		float shore = min(dy, lView * 0.7);
		float edge = 0.10 + 0.16 * saturate(height * 9.0);
		float foam = (1.0 - smoothstep(0.0, edge, shore)) * smoothstep(0.0, 0.03, shore + 0.02);
		if (foam > 0.01) {
			foam = shadeWaterFoam(foam, height, w.p.xz, uvR, size, dist, f, depth);
			color = mix(color, w.lit * 0.5, foam * (w.look != nullptr ? 0.3 * w.look->user1.z : 0.3)); // (1.1) user1.z: foam
		}
	}
#endif
#ifdef SHADE_WATER_DYNLIGHT
	color += dlSpec;
#endif
	return color;
}

#ifdef SHADE_SSR_HIER
// (shadeSsrBelow's reads along a pixel's own ray: ao + dox t on screen, ray.x + ray.y t in depth)
static inline float shadeSsrBelowAt(float t, float2 ao, float2 dox, float2 top, depth2d<float> depth) {
	return depth.read(uint2(clamp(ao + dox * t, float2(0.0), top)));
}
// k halvings of the crossing between t.x (in front) and t.y (behind); z the depths read there, < 0 where none was yet
static inline void shadeSsrBelowHalve(thread float2 &t, thread float2 &z, int k, float2 ray, float zFg, float2 ao, float2 dox, float2 top, depth2d<float> depth) {
	for (int i = 0; i < k; i++) {
		float m = 0.5 * (t.x + t.y), zm = shadeSsrBelowAt(m, ao, dox, top, depth);
		if (zm > 0.0 && zm <= zFg && ray.x + ray.y * m <= zm) { t.y = m; z.y = zm; } else { t.x = m; z.x = zm; }
	}
}
// What a pixel's own ray (so + dso t) meets from the quad's crossing on (best, inv: shadeSsrBelow), and its weight. Where its own ray has
// no crossing there, passed too far behind the thing, or only behind a small one (shadeSsrhSmall: a particle, a dropped item, drawn as a
// streak otherwise), it goes on along the ray, as shadeSsrhPast does: dropped at once, the lanes of one quad alternated along a grazed
// surface, a fine comb over mirrored edges. A call (SHADE_COLD): open water, whose rays meet nothing, does not pay for it.
static SHADE_COLD float4 shadeSsrBelowHit(float best, float inv, float3 so, float3 dso, bool end, float zFg, float exposure, constant ShadeFrame &f,
                                          texture2d<half> scene, depth2d<float> depth) {
	float2 tex = float2(depth.get_width(), depth.get_height()), size = shadeWaterRenderSize(f, tex), top = size - 1.0;
	float A = f.proj[2][2], B = f.proj[3][2];
	float2 ao = (so.xy * 0.5 + 0.5) * size, dox = dso.xy * 0.5 * size, ray = float2(so.z, dso.z);
	float2 ts = float2(max(best - inv, 0.0), best), z = -1.0; // x in front, y behind
	ts *= 0.35 + 0.65 * ts;
	shadeSsrBelowHalve(ts, z, 4, ray, zFg, ao, dox, top, depth);
	if (z.y < 0.0) z.y = shadeSsrBelowAt(ts.y, ao, dox, top, depth);
	bool met = z.y > 0.0 && z.y <= zFg && ray.x + ray.y * ts.y <= z.y;
	float u = best, st = inv;
	for (int i = 0;;) {
		float3 sh = so + dso * ts.y;
		float2 at = clamp(ao + dox * ts.y, float2(0.0), top);
		float wh = B / max(z.y + A, 1e-7), wr = B / max(sh.z + A, 1e-7), thick = min(float(SHADE_SSRH_THICK), 0.25 * wh + 0.15) + 0.03 * wh;
		bool taken = met && wr - wh < thick;
#ifdef SHADE_SSRH_THIN
		if (taken && wh < SHADE_SSRH_THIN_W && wr - wh > 0.1 + 0.015 * wh)
			taken = !shadeSsrhSmall(depth, at, dox / max(length(dox), 1e-6), wh, 0.5 * size.y * abs(f.proj[1][1]), top, A, B);
#endif
		if (!taken) { // on to the next place where the ray goes from in front to behind
			bool front = !met;
			met = false;
			for (; i < 24 && u < 1.0 && !met; i++) {
				u = min(u + st, 1.0);
				st *= 1.12;
				float t = u * (0.35 + 0.65 * u), zt = shadeSsrBelowAt(t, ao, dox, top, depth);
				bool behind = zt > 0.0 && zt <= zFg && ray.x + ray.y * t <= zt;
				met = behind && front;
				front = !behind;
				ts = float2(ts.y, t);
				z = float2(z.y, zt);
			}
			if (!met) return 0.0;
			shadeSsrBelowHalve(ts, z, 3, ray, zFg, ao, dox, top, depth);
			continue;
		}
		// (the exact march's fades: toward the screen's bottom, past its sides and top, far behind what it hit, toward the ray's far end)
		float off = max(abs(sh.x) - 1.0, 0.0), offT = max(sh.y - 1.0, 0.0), side = saturate(off / SHADE_SSR_SIDE);
		float fade = smoothstep(0.0, 0.07, sh.y * 0.5 + 0.5) * mix(1.0, SHADE_SSR_SIDE_END, side * side) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
		fade *= mix(1.0, saturate((wh / max(wr, 1e-3) - 0.72) * 5.0), saturate(max(off, offT) * 20.0));
		fade *= 1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick);
		if (!end) fade *= 1.0 - smoothstep(0.85, 1.0, wr / max(B / max(so.z + dso.z + A, 1e-7), 1e-3));
		// one surface on both sides of the crossing: its place between the two reads, and a filtered colour. Else a silhouette: the texel.
		if (z.x < 0.0) z.x = shadeSsrBelowAt(ts.x, ao, dox, top, depth);
		if (z.x > 0.0 && abs(B / max(z.x + A, 1e-7) - wh) < thick) {
			float dA = ray.x + ray.y * ts.x - z.x, dB = z.y - sh.z;
			at = clamp(ao + dox * mix(ts.y, ts.x, saturate(dB / max(dA + dB, 1e-12))), float2(0.5), size - 0.5);
			return float4(shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, at / tex).rgb, exposure), fade);
		}
		return float4(shadeWaterSceneRadiance(scene.read(uint2(at)).rgb, exposure), fade);
	}
}

// (2026-12-25) The mirrored water below, seen from under the surface: a short search on screen instead of the exact march. In kelp
// nearly every interval of the depth pyramid holds something, so the march spent its whole budget in every pixel (at 3840x2036 on an
// M1 Max a frame of 53 ms, 33 with this). The quad shares the search: 4 n samples of the depth copy along its mean ray, n in each pixel, closer
// together near the surface. Then every pixel looks for the crossing on its own ray (shadeSsrBelowHit).
// Two rules keep it steady and in the right colour: the samples' offset is fixed (one per frame made the hits blink), and at a
// silhouette the colour is the hit's own texel (a filtered read mixes in the water behind).
// Called in quad-uniform control flow, like shadeSsrT.
static float4 shadeSsrBelow(float3 p0, float3 r, float2 pixel, float maxDist, float exposure, int n, constant ShadeFrame &f, texture2d<half> scene,
                            depth2d<float> depth) {
	float2 tex = float2(depth.get_width(), depth.get_height()), size = shadeWaterRenderSize(f, tex), top = size - 1.0;
	float A = f.proj[2][2], B = f.proj[3][2];
	float3 s0 = 0.0, ds = 0.0, so = 0.0, dso = 0.0;
	bool endQ = false, end = false;
	bool seg = shadeSsrSegment(shadeQuadSum(p0) * 0.25, normalize(shadeQuadSum(r)), maxDist, f, s0, ds, endQ);
	bool ok = shadeSsrSegment(p0, r, maxDist, f, so, dso, end);
	uint2 q = uint2(pixel);
	int c = int(q.x & 1u) + 2 * int(q.y & 1u);
	float2 a = (s0.xy * 0.5 + 0.5) * size, d = ds.xy * 0.5 * size;
	n = clamp(int(ceil(length(d) * 0.0625)), 4, max(n, 4)); // (a ray short on screen, toward the horizon: no more than a sample every 4 pixels)
	float jit = shadeNoise(floor(pixel * 0.5), 0), inv = 0.25 / float(n);
	// (nothing nearer than the water's own point stands in for a reflection: zFg)
	float wStart = B / max(s0.z + A, 1e-7), zFg = ds.z <= 0.0 ? (B / max(wStart - 0.15, 0.05) - A) : 2.0;
	float best = 9.0; // the first sample behind something
	for (int m = 0; m < n; m++) {
		float u = (float(4 * m + c) + jit) * inv, t = u * (0.35 + 0.65 * u), tb = max(u - inv, 0.0);
		tb *= 0.35 + 0.65 * tb;
		float z = depth.read(uint2(clamp(a + d * t, float2(0.0), top))), zr = s0.z + ds.z * t;
		float wh = B / max(z + A, 1e-7), wr = B / max(zr + A, 1e-7), stepW = abs(wr - B / max(s0.z + ds.z * tb + A, 1e-7));
		bool hit = seg && z > 0.0 && z <= zFg && zr <= z && wr - wh < min(float(SHADE_SSRH_THICK), 0.25 * wh + 0.15) + 0.03 * wh + stepW;
		best = min(best, hit ? u : 9.0);
	}
	best = shadeQuadMin(best);
	if (best > 1.0 || !ok) return 0.0;
	return shadeSsrBelowHit(best, inv, so, dso, end, zFg, exposure, f, scene, depth);
}
#endif

#ifdef SHADE_SSR_HIER
// ---- the surface seen from below as a plane mirror (mcopt.shade.water.mirror) ------------------------------------------------
// (2026-12-25) From below the surface is one flat plane, and what a plane mirrors needs no search: a thing's image is the thing
// itself, as far above the plane as it lies below. So once a frame (mcwater.m, after the copies) every pixel of the depth copy under
// the plane is projected to where its image falls on screen (shade_water_mirror) and the nearest image's view depth is kept per
// pixel: the mirrored scene's own depth buffer, in a buffer of words (several pixels land in one: atomic min). A water pixel then
// follows its mirrored ray across that map and not its reflected ray across the scene (shadeWaterMirror): flat water reads its own
// pixel, a ripple's tilt moves the ray a few pixels from there, where the search on screen crosses hundreds.
// The search treats what the copy shows as thick (shadeSsrBelowHit's thick: a ray that passes behind a thing within it still meets
// it), and the picture needs that: it is what fills a mirrored flight of steps, whose treads the eye below cannot see, and what
// makes mirrored kelp more than a few threads. The map holds the same: behind each upper edge a wall, the images of the points
// behind that pixel as deep as the thing is thick (shadeMirrorWall).
// What the map cannot hold is what the picture does not show: a reflected ray that leaves the picture through a side or the top
// (the top corners' rays) goes on against the edge's pixels, as the search does (shadeMirrorEdge).
//
// The map (fragment buffer(21)): width x height words of the depth copy's texture, row by row, then ((width + 7) / 8) x
// ((height + 7) / 8) words, the nearest image of each 8 x 8 pixels, then ((width + 127) / 128) x ((height + 127) / 128), the
// nearest of each 128 x 128 (open water, which mirrors nothing, asks those and is done). A word: the image's view depth (clip w) as
// float bits (positive floats order as their bits do), 0xffffffff none. Bit 0 set: filled in by shade_water_mirror_close.
// Then the picture's edges (shadeMirrorEdge), not images but the depth copy's own left column, right column and top row
// (shadeMirrorEdgeAt): for every 16 pixels along it the nearest view depth and, inverted, the furthest (so a minimum too), then
// for every 128 the nearest.
struct ShadeWaterMirrorBuild {
	float4 plane; // x the surface's height (camera-relative y: ShadeWaterParams.state.y), y the farthest mirrored distance (blocks)
};

// The mirror image of the depth copy's pixel px (depth z): xy where it falls (pixels), z its view depth. z < 0: none (the sky, a
// thing above the plane, one further along the mirrored ray than far, an image behind the eye).
static inline float3 shadeMirrorImage(float2 px, float z, float2 size, float h, float far, float3 eye, constant ShadeFrame &f) {
	if (z <= 0.0) return float3(0.0, 0.0, -1.0);
	float4 q = f.invViewProj * float4(px / size * 2.0 - 1.0, z, 1.0);
	float3 x = q.xyz / q.w;
	if (x.y > h - 0.02) return float3(0.0, 0.0, -1.0);
	float3 m = float3(x.x, 2.0 * h - x.y, x.z);
	float4 c = f.viewProj * float4(m, 1.0);
	// (the eye's ray to the image crosses the plane a share k of the way: the rest is the mirrored ray's length)
	float k = (h - eye.y) / max(m.y - eye.y, 1e-4);
	if (c.w <= 0.05 || length(m - eye) * (1.0 - k) > far) return float3(0.0, 0.0, -1.0);
	return float3((c.xy / c.w * 0.5 + 0.5) * size, c.w);
}

static inline void shadeMirrorPut(device atomic_uint *map, float2 t, float w, float2 size, uint2 dim) {
	if (t.x < 0.0 || t.y < 0.0 || t.x >= size.x || t.y >= size.y) return;
	uint2 q = uint2(t);
	uint v = as_type<uint>(w) & ~1u;
	atomic_fetch_min_explicit(&map[q.y * dim.x + q.x], v, memory_order_relaxed);
	atomic_fetch_min_explicit(&map[dim.x * dim.y + (q.y >> 3u) * ((dim.x + 7u) >> 3u) + (q.x >> 3u)], v, memory_order_relaxed);
}

// (the search's thickness of a thing at view depth w: shadeSsrBelowHit's thick)
static inline float shadeMirrorThick(float w) { return min(float(SHADE_SSRH_THICK), 0.25 * w + 0.15) + 0.03 * w; }

// (the map's words of an edge of the picture, 0 left, 1 right, 2 top: a pair for every 16 pixels along it, then one for every 128)
static inline uint shadeMirrorEdgeAt(uint2 dim, uint edge) {
	uint m = max(dim.x, dim.y);
	return dim.x * dim.y + ((dim.x + 7u) >> 3u) * ((dim.y + 7u) >> 3u) + ((dim.x + 127u) >> 7u) * ((dim.y + 127u) >> 7u)
		+ edge * (2u * ((m + 15u) >> 4u) + ((m + 127u) >> 7u));
}
static inline void shadeMirrorEdgePut(device atomic_uint *map, uint2 dim, uint edge, uint v, uint bits) {
	uint at = shadeMirrorEdgeAt(dim, edge), b = at + 2u * (v >> 4u);
	atomic_fetch_min_explicit(&map[b], bits, memory_order_relaxed);
	atomic_fetch_min_explicit(&map[b + 1u], ~bits, memory_order_relaxed);
	atomic_fetch_min_explicit(&map[at + 2u * ((max(dim.x, dim.y) + 15u) >> 4u) + (v >> 7u)], bits, memory_order_relaxed);
}

// A wall: the pixel px (depth z, image a) is the upper edge of a thing, what the copy shows beyond it lies gap further off. The
// images of the points behind the pixel on its own view ray, as deep as the thing is thick or as far as that neighbour, at most
// 192 pixels of them.
static inline void shadeMirrorWall(device atomic_uint *map, float2 px, float z, float3 a, float gap, float2 size, uint2 dim, float h, float far, float3 eye,
                                   constant ShadeFrame &f) {
	float A = f.proj[2][2], B = f.proj[3][2], wn = B / (z + A), s = min(gap, shadeMirrorThick(wn));
	float4 q = f.invViewProj * float4(px / size * 2.0 - 1.0, z, 1.0);
	float y = q.y / q.w;
	if (y > eye.y + 1e-3) s = min(s, wn * ((h - 0.02 - eye.y) / (y - eye.y) - 1.0)); // (not above the plane)
	if (s < 0.02) return;
	float3 b = shadeMirrorImage(px, B / (wn + s) - A, size, h, far, eye, f);
	for (int i = 0; i < 3 && b.z < 0.0; i++) { // (past the mirror's reach: the nearer part)
		s *= 0.5;
		b = shadeMirrorImage(px, B / (wn + s) - A, size, h, far, eye, f);
	}
	if (b.z < 0.0) return;
	float2 dd = b.xy - a.xy;
	int full = int(ceil(max(abs(dd.x), abs(dd.y)))), n = min(full, 192);
	for (int i = 1; i <= n; i++) {
		float t = float(i) / float(full);
		shadeMirrorPut(map, a.xy + dd * t, 1.0 / mix(1.0 / a.z, 1.0 / b.z, t), size, dim);
	}
}

// (the depth copy at pixel v, the edge's pixel past it)
static inline float shadeMirrorDepth(depth2d<float> depth, int2 v, int2 top) { return depth.read(uint2(clamp(v, int2(0), top))); }

// Each pixel of the depth copy to its image's place, with its wall where it is an upper edge. The image lies up the screen line
// toward the point straight above the eye, and a ray mirrored down behind a thing crosses the view ray of its upper edge first:
// only a pixel whose neighbour that way is further off needs a wall (on a slanted line the neighbour on the side it leans to
// counts too). A small thing (a particle, a dropped item: shadeSsrhSmall) gets none, as in the search: it would be a streak.
// An upward face seen at a low angle is mirrored at a steeper one: its image is taller than the face on screen, and single points
// would leave rows of holes. So a pixel also fills the way to the image of the next pixel along the axis the image moved most,
// up to 48 pixels, where the two are no silhouette (one thing, or two that touch: a step's tread one pixel thin and its riser)
// or lie on one flat surface (depth is linear across the screen on a plane: three pixels in a row on one line, on either side).
kernel void shade_water_mirror(depth2d<float> depth [[texture(0)]], constant ShadeFrame &f [[buffer(16)]], constant ShadeWaterMirrorBuild &u [[buffer(0)]],
                               device atomic_uint *map [[buffer(1)]], uint2 q [[thread_position_in_grid]]) {
	uint2 dim = uint2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, float2(dim));
	int2 top = int2(size) - 1, v = int2(q);
	if (v.x > top.x || v.y > top.y) return;
	float A = f.proj[2][2], B = f.proj[3][2];
	float3 eye = shadeEye(f.invViewProj);
	float z = depth.read(q);
	float2 px = float2(q) + 0.5;
	float3 a = shadeMirrorImage(px, z, size, u.plane.x, u.plane.y, eye, f);
	if (a.z < 0.0) return;
	shadeMirrorPut(map, a.xy, a.z, size, dim);
	float w1 = B / (z + A);
	float2 d = a.xy - px;
	bool vertical = abs(d.y) >= abs(d.x);
	int2 up = vertical ? int2(0, d.y > 0.0 ? 1 : -1) : int2(d.x > 0.0 ? 1 : -1, 0);
	float zu = shadeMirrorDepth(depth, v + up, top);
	float gap = (zu > 0.0 ? B / (zu + A) : 1e9) - w1;
	if (min(abs(d.x), abs(d.y)) > 0.35 * max(abs(d.x), abs(d.y))) {
		float zl = shadeMirrorDepth(depth, v + (vertical ? int2(d.x > 0.0 ? 1 : -1, 0) : int2(0, d.y > 0.0 ? 1 : -1)), top);
		gap = max(gap, (zl > 0.0 ? B / (zl + A) : 1e9) - w1);
	}
	if (gap > 0.05 + 0.03 * w1) {
#ifdef SHADE_SSRH_THIN
		if (w1 >= SHADE_SSRH_THIN_W || !shadeSsrhSmall(depth, px, d / max(length(d), 1e-6), w1, 0.5 * size.y * abs(f.proj[1][1]), float2(top), A, B))
#endif
		shadeMirrorWall(map, px, z, a, gap, size, dim, u.plane.x, u.plane.y, eye, f);
	}
	int2 e = vertical ? int2(0, 1) : int2(1, 0), v2 = v + e;
	if (v2.x > top.x || v2.y > top.y) return;
	float z2 = depth.read(uint2(v2));
	float3 b = shadeMirrorImage(float2(v2) + 0.5, z2, size, u.plane.x, u.plane.y, eye, f);
	if (b.z < 0.0) return;
	float2 dd = b.xy - a.xy;
	int n = int(ceil(max(abs(dd.x), abs(dd.y))));
	if (n <= 1 || n > 48) return;
	float w2 = B / (z2 + A);
	if (abs(w2 - w1) > 0.05 + 0.03 * min(w1, w2)) { // (a silhouette, unless both lie on one plane seen at a low angle)
		float zm = shadeMirrorDepth(depth, v - e, top), z3 = shadeMirrorDepth(depth, v2 + e, top);
		float tol = 0.2 * abs(z2 - z) + 2e-4 * z;
		if (abs(zm - 2.0 * z + z2) > tol && abs(z - 2.0 * z2 + z3) > tol) return;
	}
	for (int i = 1; i < n; i++) {
		float t = float(i) / float(n);
		shadeMirrorPut(map, a.xy + dd * t, mix(a.z, b.z, t), size, dim);
	}
}

// One-pixel holes: an empty pixel between two images (left and right, or above and below) takes the nearer. Only what
// shade_water_mirror wrote counts as a neighbour (bit 0 clear), so the result does not depend on the order the pixels are done in.
// And the nearest image of each 128 x 128 pixels, from those of its 8 x 8 cells (one thread of each), and the edges' words.
kernel void shade_water_mirror_close(depth2d<float> depth [[texture(0)]], constant ShadeFrame &f [[buffer(16)]], device atomic_uint *map [[buffer(1)]],
                                     uint2 q [[thread_position_in_grid]]) {
	uint2 dim = uint2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, float2(dim));
	if (q.x >= dim.x || q.y >= dim.y) return;
	uint cw = (dim.x + 7u) >> 3u, coarse = dim.x * dim.y, far = coarse + cw * ((dim.y + 7u) >> 3u) + (q.y >> 7u) * ((dim.x + 127u) >> 7u) + (q.x >> 7u);
	if (((q.x | q.y) & 7u) == 0u) {
		uint c = atomic_load_explicit(&map[coarse + (q.y >> 3u) * cw + (q.x >> 3u)], memory_order_relaxed);
		if (c != 0xffffffffu) atomic_fetch_min_explicit(&map[far], c, memory_order_relaxed);
	}
	int2 lp = int2(size) - 1;
	if (int(q.x) <= lp.x && int(q.y) <= lp.y && (q.x == 0u || int(q.x) == lp.x || int(q.y) == lp.y)) {
		float z = depth.read(q);
		if (z > 0.0) {
			uint bits = as_type<uint>(f.proj[3][2] / (z + f.proj[2][2]));
			if (q.x == 0u) shadeMirrorEdgePut(map, dim, 0u, q.y, bits);
			if (int(q.x) == lp.x) shadeMirrorEdgePut(map, dim, 1u, q.y, bits);
			if (int(q.y) == lp.y) shadeMirrorEdgePut(map, dim, 2u, q.x, bits);
		}
	}
	if (q.x < 1u || q.y < 1u || float(q.x) + 1.0 >= size.x || float(q.y) + 1.0 >= size.y) return;
	uint i = q.y * dim.x + q.x;
	if (atomic_load_explicit(&map[i], memory_order_relaxed) != 0xffffffffu) return;
	uint a = atomic_load_explicit(&map[i - 1u], memory_order_relaxed), b = atomic_load_explicit(&map[i + 1u], memory_order_relaxed);
	uint v = 0xffffffffu;
	if (((a | b) & 1u) == 0u) v = min(a, b);
	else {
		a = atomic_load_explicit(&map[i - dim.x], memory_order_relaxed);
		b = atomic_load_explicit(&map[i + dim.x], memory_order_relaxed);
		if (((a | b) & 1u) == 0u) v = min(a, b);
	}
	if (v == 0xffffffffu) return;
	atomic_store_explicit(&map[i], v | 1u, memory_order_relaxed);
	atomic_fetch_min_explicit(&map[coarse + (q.y >> 3u) * cw + (q.x >> 3u)], v, memory_order_relaxed);
	atomic_fetch_min_explicit(&map[far], v, memory_order_relaxed);
}

// (the map's word at pixel t as a view depth, < 0 none; the nearest image of the 8 x 8 pixels of cell c, 1e30 none; of the 128 x 128)
static inline float shadeMirrorRead(const device uint *map, float2 t, float2 size, uint2 dim) {
	if (t.x < 0.0 || t.y < 0.0 || t.x >= size.x || t.y >= size.y) return -1.0;
	uint v = map[uint(t.y) * dim.x + uint(t.x)];
	return v == 0xffffffffu ? -1.0 : as_type<float>(v);
}
static inline float shadeMirrorNear(const device uint *map, int2 c, uint2 dim) {
	int2 cells = int2((dim + 7u) >> 3u);
	if (c.x < 0 || c.y < 0 || c.x >= cells.x || c.y >= cells.y) return 1e30;
	uint v = map[dim.x * dim.y + uint(c.y * cells.x + c.x)];
	return v == 0xffffffffu ? 1e30 : as_type<float>(v);
}
static inline float shadeMirrorNearFar(const device uint *map, int2 c, uint2 dim) {
	int2 cells = int2((dim + 127u) >> 7u);
	if (c.x < 0 || c.y < 0 || c.x >= cells.x || c.y >= cells.y) return 1e30;
	uint v = map[dim.x * dim.y + ((dim.x + 7u) >> 3u) * ((dim.y + 7u) >> 3u) + uint(c.y * cells.x + c.x)];
	return v == 0xffffffffu ? 1e30 : as_type<float>(v);
}

#ifdef SHADE_SSR_EDGE
// The part of the reflected ray (from p0 along r, maxDist blocks) past the picture's sides or top, where the search goes on against
// the edge's pixels, stretched outward (SHADE_SSR_SIDE, SHADE_SSR_TOP). The map cannot hold that: its sheets are thin, and one
// stretched from a single row of pixels moves by many pixels when the frame's jitter moves that row's depth (tried: 3.3 % of such
// a corner's pixels changed from one frame to the next; the search, which takes whatever lies within a thickness, 0.2 %).
// Past a side there is one column of pixels to meet, the same whatever the ray's x: so the ray is taken a row of it at a time
// (past the top: a column of the top row), with the search's rule, a thing met where the ray's depths across that row reach into
// its thickness. Every row it crosses and none left out (a steep ray crosses most of the column): samples along the ray, and one
// row in three too, gave stripes over a flight of steps, whose rows are met or missed in turn. The map's words of that edge say
// which 128 and which 16 rows hold nothing the ray could meet; it looks into at most 16 of those 16s (kelp along the edge: 33.1
// ms a frame so, 33.8 without that limit, the picture the same to 0.02 % of its pixels; 30.5 with nothing past the edge).
// (The search's own call after the map's is no way either: 1.3-1.8 ms a frame wherever the surface shows, 4K on an M1 Max, the
// second call's live values in the fragment function.) Returns the share of the ray's length to what it met, cs the ray's place
// there (clip xy and w) and own the place on the edge whose colour it takes; < 0 none, or the ray does not leave that way.
// That place: a few pixels of the edge's column are drawn out over hundreds of the reflection's, so where within them the colour
// is read shows. On one surface it is where the ray passes the line between the depths of the two pixels around the crossing
// (the search's "between its two reads"); at a silhouette the met pixel's centre, the next pixel being another thing's.
// Measured at the slope pose (docs/dev/WATER.md), the share of the top right block's pixels that change by more than 8 from one
// frame to the next, still camera: 0.44 % so (the march 0.48, the search 0.22); 0.79 % at the pixel's centre always, where a
// seam two pixels high between two lit faces was also drawn as a thin dark line around every patch of their reflection; 1.42 %
// at the place within the pixel where the ray's depth reaches the pixel's (the pixel's border for a thing met from behind: whole
// patches changed together); 2.29 % with the colour taken over 3 pixels either way on top of that. (Also tried against the thin
// lines, 2026-12-25: the mean of five pixels along the edge dimmed the patches and banded them; their median took kelp's leaves
// with the seam, the right 5 % of the kelp picture 0.99 from the march's against 0.73, and was less steady; the search's other
// rule, a thing met only where the ray goes from in front to behind, needs far more rows in kelp than the 16 x 16, its
// reflections cut short, 2.2 from the march's, and the lines stayed.) (The lines the images move along meet above the eye: these
// are the picture's top corners.)
static float shadeMirrorEdge(float3 p0, float3 r, float maxDist, constant ShadeFrame &f, depth2d<float> depth, const device uint *map, float2 size,
                             thread float4 &cs, thread float2 &own) {
	uint2 dim = uint2(depth.get_width(), depth.get_height());
	float A = f.proj[2][2], B = f.proj[3][2];
	float4 a = f.viewProj * float4(p0, 1.0), b = f.viewProj * float4(p0 + r * maxDist, 1.0);
	if (a.w < 0.05) return -1.0;
	float cut = 1.0;
	if (b.w < 0.05) {
		cut = (a.w - 0.05) / max(a.w - b.w, 1e-6);
		b = mix(a, b, cut);
	}
	// (clip space is linear along the ray) how far inside the right, left, top and bottom edges both ends lie, then inside where the
	// search ends; where the ray crosses them
	const float sx = 1.0 + SHADE_SSR_SIDE, sy = 1.0 + SHADE_SSR_TOP;
	float4 da = float4(a.w - a.x, a.w + a.x, a.w - a.y, a.w + a.y), db = float4(b.w - b.x, b.w + b.x, b.w - b.y, b.w + b.y);
	float4 ea = float4(sx * a.w - a.x, sx * a.w + a.x, sy * a.w - a.y, da.w), eb = float4(sx * b.w - b.x, sx * b.w + b.x, sy * b.w - b.y, db.w);
	float4 ti = select(float4(2.0), da / max(da - db, 1e-9), db < 0.0), to = select(float4(2.0), ea / max(ea - eb, 1e-9), eb < 0.0);
	float t0 = max(min(min(ti.x, ti.y), ti.z), 0.0), t1 = min(min(min(to.x, to.y), min(to.z, to.w)), 1.0);
	if (t0 >= t1) return -1.0;
	float4 c0 = mix(a, b, t0), c1 = mix(a, b, t1);
	float2 n0 = c0.xy / c0.w, dn = c1.xy / c1.w - n0, q0 = (n0 * 0.5 + 0.5) * size, dq = dn * 0.5 * size;
	// (the edge's pixels differ along v: rows past a side, columns past the top; "row" below is either)
	bool sideways = min(ti.x, ti.y) <= ti.z;
	float v0 = sideways ? q0.y : q0.x, dv = sideways ? dq.y : dq.x, len = max(abs(dv), 1e-6);
	int last = int(sideways ? size.y : size.x) - 1, sgn = dv < 0.0 ? -1 : 1, r0 = int(floor(v0));
	uint at = uint(sideways ? (n0.x > 0.0 ? size.x - 1.0 : 0.0) : size.y - 1.0);
	uint words = shadeMirrorEdgeAt(dim, sideways ? (n0.x > 0.0 ? 1u : 0u) : 2u), words128 = words + 2u * ((max(dim.x, dim.y) + 15u) >> 4u);
	// (the ray leaves its k-th row a share (k + 1 - in0) / len of the way: in0, how far into the first it starts)
	float in0 = sgn > 0 ? v0 - float(r0) : float(r0) + 1.0 - v0;
	int rows = min(int(len + in0) + 1, 2048);
	float iw0 = 1.0 / c0.w, diw = 1.0 / c1.w - iw0, wFg = a.w - 0.15; // (nothing nearer than the water's own point)
	float wA = c0.w, uA = 0.0;
	int steps = 16; // (the 16s it may look into)
	for (int k = 0; k < rows && steps > 0;) {
		int row = clamp(r0 + sgn * k, 0, last);
		// (to the end of this row's 128, the way the ray goes: nothing there it could be behind?)
		int k1 = min(k + (sgn > 0 ? 128 - (row & 127) : (row & 127) + 1), rows);
		float uB = min((float(k1) - in0) / len, 1.0), wB = 1.0 / (iw0 + diw * uB);
		uint e = map[words128 + uint(row >> 7)];
		if (e == 0xffffffffu || max(wA, wB) < as_type<float>(e)) {
			wA = wB;
			uA = uB;
			k = k1;
			continue;
		}
		for (; k < k1 && steps > 0; steps--) { // its 16s: nothing the ray could be behind, or all of it more than a thickness in front?
			row = clamp(r0 + sgn * k, 0, last);
			int k2 = min(k + (sgn > 0 ? 16 - (row & 15) : (row & 15) + 1), k1);
			uB = min((float(k2) - in0) / len, 1.0);
			wB = 1.0 / (iw0 + diw * uB);
			e = map[words + 2u * uint(row >> 4)];
			bool open = e == 0xffffffffu || max(wA, wB) < as_type<float>(e);
			if (!open) {
				float far = as_type<float>(~map[words + 2u * uint(row >> 4) + 1u]);
				open = min(wA, wB) - far >= shadeMirrorThick(far);
			}
			if (!open) {
				float wa = wA, ua = uA;
				for (int i = k; i < k2; i++) {
					float ub = min((float(i + 1) - in0) / len, 1.0), wb = 1.0 / (iw0 + diw * ub);
					uint v = uint(clamp(r0 + sgn * i, 0, last));
					float z = depth.read(sideways ? uint2(at, v) : uint2(v, at));
					float wh = B / max(z + A, 1e-7), thick = shadeMirrorThick(wh);
					if (z > 0.0 && wh >= wFg && max(wa, wb) >= wh && min(wa, wb) - wh < thick) {
						// where in the row: its start if the ray is within the thing there, else where it comes to it (1 / w is
						// linear along it)
						float wr = clamp(wa, wh, wh + 0.99 * thick);
						own = (sideways ? float2(float(at), float(v)) : float2(float(v), float(at))) + 0.5;
#ifdef SHADE_SSRH_THIN
						// (a particle, a dropped item: no thickness, as in the search. It would be a patch: every ray behind it met it)
						if (wh >= SHADE_SSRH_THIN_W || wr - wh <= 0.1 + 0.015 * wh
						    || !shadeSsrhSmall(depth, own, dq / max(length(dq), 1e-6), wh, 0.5 * size.y * abs(f.proj[1][1]), size - 1.0, A, B))
#endif
						{
							float u = abs(diw) > 1e-9 ? clamp((1.0 / wr - iw0) / diw, ua, ub) : ua;
							cs = float4((n0 + dn * u) * wr, 0.0, wr);
							// Where along the edge the colour is read: on one surface, where the ray passes the line between the depths of the
							// two pixels around the crossing (at their centres), as the search places a hit between its two reads; else this
							// pixel's centre.
							float sc = 1.0 / (iw0 + diw * saturate((float(i) + 0.5 - in0) / len)) - wh;
							int j = sc >= 0.0 ? i - 1 : i + 1; // (the pixel on the other side of the crossing)
							uint vj = uint(clamp(r0 + sgn * j, 0, last));
							if (j >= 0 && vj != v) {
								float zj = depth.read(sideways ? uint2(at, vj) : uint2(vj, at)), whj = B / max(zj + A, 1e-7);
								float sj = 1.0 / (iw0 + diw * saturate((float(j) + 0.5 - in0) / len)) - whj;
								if (zj > 0.0 && abs(whj - wh) < thick && (sj < 0.0) != (sc < 0.0))
									own += (sideways ? float2(0.0, 1.0) : float2(1.0, 0.0)) * (float(sgn * (j - i)) * sc / (sc - sj));
							}
							// (clip w is linear along the ray: the share of it from c0 to c1)
							return cut * mix(t0, t1, abs(c1.w - c0.w) > 1e-4 ? saturate((wr - c0.w) / (c1.w - c0.w)) : u);
						}
					}
					wa = wb;
					ua = ub;
				}
			}
			wA = wB;
			uA = uB;
			k = k2;
		}
	}
	return -1.0;
}
#endif

// What the surface point p0 (on the map's plane, at height h) mirrors along r, its reflected ray down into the water: the colour
// and its weight, as shadeSsrBelow gives them. The mirrored ray (r with y flipped: up through the plane, into the mirrored scene)
// is followed across the map from p0's own pixel, a pixel at a time, at most 96 steps (longer ones beyond that). It met an image
// where its depth passed the image's within the step, or where it went behind the surface it was in front of a pixel before;
// an image it only passes behind is a thin thing in front of it. A stretch of up to 8 pixels whose cells hold nothing the ray
// could be behind is skipped whole.
static SHADE_COLD float4 shadeWaterMirror(float3 p0, float3 r, float maxDist, float h, float exposure, constant ShadeFrame &f, texture2d<half> scene,
                                          depth2d<float> depth, const device uint *map, int dev) {
	uint2 dim = uint2(depth.get_width(), depth.get_height());
	float2 tex = float2(dim), size = shadeWaterRenderSize(f, tex);
	float A = f.proj[2][2], B = f.proj[3][2];
	float4 c0 = f.viewProj * float4(p0, 1.0), c1 = f.viewProj * float4(p0 + float3(r.x, -r.y, r.z) * maxDist, 1.0);
	if (c0.w < 0.05) return 0.0;
	if (c1.w < 0.05) c1 = mix(c0, c1, (c0.w - 0.05) / max(c0.w - c1.w, 1e-6));
	float2 a = (c0.xy / c0.w * 0.5 + 0.5) * size, d = (c1.xy / c1.w * 0.5 + 0.5) * size - a;
	float len = max(abs(d.x), abs(d.y));
	int n = clamp(int(ceil(len)), 1, 96), per = clamp(int(8.0 * float(n) / max(len, 1.0)), 1, 8);
	// (no further than where it leaves the picture)
	float2 lim = float2(d.x > 0.0 ? size.x - a.x : a.x, d.y > 0.0 ? size.y - a.y : a.y) / max(abs(d), 1e-6);
	int last = min(n, int(ceil(min(min(lim.x, lim.y), 1.0) * float(n))));
	if (dev == 5) last = min(last, 1); // (dev: no walk, to price it)
	float iw0 = 1.0 / c0.w, iw1 = 1.0 / c1.w, inv = 1.0 / float(n), wrPrev = c0.w, wsPrev = -1.0;
	// (a stretch of the walk at most 128 pixels long lies within four of the 128 x 128 cells; the whole walk is one such stretch
	// up to 128 pixels, and its steps are longer than a pixel past 96. Nothing in the four the ray could be behind: not walked)
	int per128 = max(int(128.0 * float(n) / max(len, 1.0)), per);
	bool front = true;
	float3 met = float3(0.0, 0.0, -1.0); // the map's pixel and the image's depth there
	for (int j0 = 0; j0 < last && met.z < 0.0; j0 += per128) {
		int j1 = min(j0 + per128, last);
		int2 fa = int2(floor((a + d * (float(j0) * inv)) * (1.0 / 128.0))), fb = int2(floor((a + d * (float(j1) * inv)) * (1.0 / 128.0)));
		float nearest = min(min(shadeMirrorNearFar(map, fa, dim), shadeMirrorNearFar(map, fb, dim)),
		                    min(shadeMirrorNearFar(map, int2(fb.x, fa.y), dim), shadeMirrorNearFar(map, int2(fa.x, fb.y), dim)));
		float wFar = 1.0 / mix(iw0, iw1, float(j1) * inv);
		if (max(1.0 / mix(iw0, iw1, float(j0) * inv), wFar) < nearest) {
			front = true;
			wsPrev = -2.0; // (not read)
			wrPrev = wFar;
			continue;
		}
		for (int k0 = j0; k0 < j1 && met.z < 0.0; k0 += per) {
			int k1 = min(k0 + per, j1);
			int2 ca = int2(floor((a + d * (float(k0 + 1) * inv)) * 0.125)), cb = int2(floor((a + d * (float(k1) * inv)) * 0.125));
			float near = min(min(shadeMirrorNear(map, ca, dim), shadeMirrorNear(map, cb, dim)),
			                 min(shadeMirrorNear(map, int2(cb.x, ca.y), dim), shadeMirrorNear(map, int2(ca.x, cb.y), dim)));
			float wEnd = 1.0 / mix(iw0, iw1, float(k1) * inv);
			if (wEnd < near) { // in front of all of it to the stretch's end
				front = true;
				wsPrev = -2.0; // (not read)
				wrPrev = wEnd;
				continue;
			}
			if (wsPrev < -1.5) wsPrev = shadeMirrorRead(map, a + d * (float(k0) * inv), size, dim); // (the pixel before, skipped)
			for (int k = k0 + 1; k <= k1; k++) {
				float sg = float(k) * inv;
				float2 t = a + d * sg;
				float wr = 1.0 / mix(iw0, iw1, sg), ws = shadeMirrorRead(map, t, size, dim);
				if (ws > 0.0) {
					bool behind = wr >= ws;
					if (behind && (ws >= min(wrPrev, wr) - 0.02 || (front && wsPrev > 0.0 && abs(ws - wsPrev) < 0.05 + 0.03 * ws))) {
						met = float3(floor(t) + 0.5, ws);
						break;
					}
					front = !behind;
				} else front = true;
				wsPrev = ws;
				wrPrev = wr;
			}
		}
	}
	float4 cs; // the thing's place in the copy (clip xy and w)
	float2 own = 0.0; // (past the picture's edge: the edge's pixel it stands at)
	float reach; // the share of the ray's length to it
	bool past = false;
	if (met.z >= 0.0) { // the image's point, then the thing itself and where the copy shows it
		float4 mq = f.invViewProj * float4(met.xy / size * 2.0 - 1.0, B / met.z - A, 1.0);
		float3 mi = mq.xyz / mq.w;
		cs = f.viewProj * float4(mi.x, 2.0 * h - mi.y, mi.z, 1.0);
		reach = length(mi - p0) / maxDist;
	} else {
#ifdef SHADE_SSR_EDGE
		reach = dev == 6 ? -1.0 : shadeMirrorEdge(p0, r, maxDist, f, depth, map, size, cs, own);
		if (reach < 0.0) return 0.0;
		past = true;
#else
		return 0.0;
#endif
	}
	// (the search's fades: toward the ray's far end, toward the screen's bottom, past its sides and top)
	float2 nd = cs.xy / cs.w, uv = clamp(past ? own : (nd * 0.5 + 0.5) * size, float2(1.0), size - 1.0);
	float off = max(abs(nd.x) - 1.0, 0.0), offT = max(nd.y - 1.0, 0.0), side = saturate(off / SHADE_SSR_SIDE);
	float fade = (1.0 - smoothstep(0.85, 1.0, reach)) * smoothstep(0.0, 0.07, nd.y * 0.5 + 0.5)
		* mix(1.0, SHADE_SSR_SIDE_END, side * side) * (1.0 - smoothstep(0.0, SHADE_SSR_TOP, offT));
	if (dev == 2 && past) return float4(0.0, 4.0, 4.0, fade > 0.0 ? 1.0 : 0.0);
	// one surface under the four texels around it: a filtered colour. A silhouette, or a point behind what the copy shows (a wall):
	// the texel it was made from (the one it falls in, which lies in front of it or at it), not a filtered read, which mixes in
	// the water behind. Should that texel lie behind the point (rounding), the nearest of the four in front. Then the search's
	// fades far behind what it met, and past the picture's edge for a thing much nearer than the ray.
	float2 g = floor(uv - 0.5);
	float4 ws = B / max(depth.gather(shadeWaterLinear, (g + 1.0) / tex) + A, 1e-7); // (x, y + 1), (x + 1, y + 1), (x + 1, y), (x, y)
	float4 back = cs.w - ws; // (how far behind each texel's surface the point lies)
	float tol = 0.05 + 0.03 * cs.w;
	if (all(abs(back) < tol)) return float4(shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, uv / tex).rgb, exposure), fade);
	bool2 o = floor(uv) > g;
	uint2 at = uint2(g) + uint2(o);
	float wt = o.y ? (o.x ? ws.y : ws.x) : (o.x ? ws.z : ws.w);
	if (cs.w - wt < -tol) {
		float4 cost = select(back, 1e3 - back, back < -tol);
		float best = min(min(cost.x, cost.y), min(cost.z, cost.w));
		at = uint2(g) + (best == cost.w ? uint2(0u, 0u) : best == cost.z ? uint2(1u, 0u) : best == cost.y ? uint2(1u, 1u) : uint2(0u, 1u));
		wt = best == cost.w ? ws.w : best == cost.z ? ws.z : best == cost.y ? ws.y : ws.x;
	}
	fade *= (1.0 - smoothstep(0.6, 1.0, (cs.w - wt) / shadeMirrorThick(wt))) * mix(1.0, saturate((wt / max(cs.w, 1e-3) - 0.72) * 5.0), saturate(max(off, offT) * 20.0));
	return float4(shadeWaterSceneRadiance(scene.read(at).rgb, exposure), fade);
}
#endif

// (issue #216) Minecraft's or the resource pack's sun (mcopt.shade.sun=false) toward t, in units of the sun's colour, as
// celestial.fs.metal draws its texture. That texture isn't bound here: its bright body is drawn flat, in its mean colour,
// square along the sun's path or round (PackSun measures it), without the drawing inside it or the faint glow around it.
static float3 shadeWaterKeptSun(float3 t, constant ShadeFrame &f, constant ShadeLook &L) {
	float along = dot(t, L.celestial[0].xyz);
	if (along < 0.5) return float3(0.0);
	uint k = uint(L.sunGeom.x);
	// on the sun's quad: its half side is 30 at a distance of 100 (SkyRenderer), times the player's Sun size
	float2 q = float2(dot(t, L.celestial[1].xyz), dot(t, L.celestial[2].xyz)) / (along * 0.3 * L.user5.y);
	float d = ((k & 256u) != 0u ? length(q) : max(abs(q.x), abs(q.y))) * 255.0 / max(float(k & 255u), 1.0);
	float3 c = float3(uint3(k >> 9, k >> 14, k >> 19) & 31u) / 31.0;
	return c * c * (L.user4.y * (1.0 - 0.9 * f.weather.x) * smoothstep(1.04, 0.96, d));
}

// The surface seen from below (the camera under water): inside Snell's window (48.6 degrees around the normal) the world
// above, refracted (the scene copy, or the sky where the copy has none); outside it total internal reflection mirrors the
// water below (SSR into the underwater scene, else the water's own colour). The vanilla underwater fog then applies
// between the camera and the surface (shadeFinish).
#ifdef MCOPT_GI
static float3 shadeWaterBelow(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> lut, sampler lutS,
                              texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<half> waves, texture2d<float> hz,
                              texture2d<half> waterRefract SHADE_MIRROR_PARAMS) {
#else
static float3 shadeWaterBelow(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> lut, sampler lutS,
                              texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<half> waves, texture2d<float> hz
                              SHADE_MIRROR_PARAMS) {
#endif
	float3 pe = w.p - shadeEye(f.invViewProj); // from the eye: view bobbing moves it (shade_common.metal)
	float dist = length(pe);
	float3 v = pe / max(dist, 1e-4);
	float height;
	float pattern;
	// (M2.1: the fine ripples from below too, a bit calmer: the long swell alone made blobby clay edges at Snell's window)
	float3 up = shadeWaterNormal(w, f, wp, waves, height, pattern, 0.6);
	up = normalize(float3(up.x * 1.8, up.y, up.z * 1.8)); // from below the ripples bend the light more visibly
	float3 n = -up; // toward the camera
	float3 t = refract(v, n, 1.333);
	// (issue #218, mcopt.shade.water.snell) the window opened: the water's index goes from 1.333 to the air's, so the window's rim
	// moves from 48.6 degrees out to the horizon and its Fresnel ramp widens with it, until nothing is totally reflected and the
	// view goes up unbent. 0 = the real window, and the bits it had
	float open = w.look != nullptr ? saturate(w.look->waterSky.x) : 0.0;
	if (open > 0.0) t = refract(v, n, mix(1.333, 1.0, open));
	bool tir = dot(t, t) < 1e-6;
	float fres = tir ? 1.0 : shadeWaterFresnel(dot(t, up));
	float2 tex = float2(scene.get_width(), scene.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float2 uv = w.pixel / size;
#ifdef MCOPT_GI
	// The traced refraction (constant 63, ptgi_water_refraction.metal): the flat surface's window and total reflection
	// found by traced rays, on top of the ripples' tilt here. Inside the window the lookup moves by the traced offset of a
	// hit the eye sees on screen, or takes an off-screen hit's traced light; outside it the reflected water below is the
	// traced hit seen through the water's own colour over its path. Without a texel of the kind, as the author has it.
	// (governed by the player's Refraction slider, user1.w, as from above: 0 none)
	ShadeWaterRefracted window, whole;
	window.on = window.lit = window.sky = whole.on = whole.lit = 0.0;
	float bendScale = w.look != nullptr ? max(w.look->user1.w, 0.0) : 1.0;
	if (waterRefractEnabled && bendScale > 0.0 && open <= 0.0) { // (its rays are traced for the real window)
		window = shadeWaterRefractRead(waterRefract, w.pixel, size, pe.y, false);
		whole = shadeWaterRefractRead(waterRefract, w.pixel, size, pe.y, true);
		window.fade *= bendScale;
		whole.fade *= min(bendScale, 1.0);
	}
#endif
	// the world above through the window: the copy behind the surface, shifted by the waves' tilt
	float3 above = 0.0;
	if (!tir) {
		float3 tilt = (f.view * float4(up - float3(0.0, 1.0, 0.0), 0.0)).xyz;
		float wSurf = shadeLinearW(w.depth, f);
		float2 uvR = clamp(uv + float2(f.proj[0][0] * tilt.x, f.proj[1][1] * tilt.y) * (1.2 / max(wSurf, 0.5)), 0.5 / size, 1.0 - 0.5 / size);
#ifdef MCOPT_GI
		if (window.on >= 0.5) uvR = clamp(uvR + window.offset * window.fade / size, 0.5 / size, 1.0 - 0.5 / size);
		float wR = window.sky >= 0.5 ? SHADE_WATER_SKY_W : shadeWaterSceneW(depth, uint2(uvR * size), f);
		if (window.lit >= 0.5 && window.on < 0.5) {
			above = window.light; // an off-screen hit above the surface: its traced light
		} else if (wR < SHADE_WATER_SKY_W) {
#else
		float wR = shadeWaterSceneW(depth, uint2(uvR * size), f);
		// (2.0.1 opt) check scene depth BEFORE sky/cloud/glare evaluation: avoids wasted LUT + dome + screen cloud samples behind blocks
		if (wR < SHADE_WATER_SKY_W) {
#endif
			above = shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, uvR * size / tex).rgb, w.exposure);
#if !defined(SHADE_LEAN_OW) && !defined(SHADE_LEAN_NETHER)
		} else if (f.flags.x == SHADE_DIM_END) {
			above = shadeWaterEndSky(t, f.viewProj * float4(t, 0.0), f, scene, depth, size, tex, w.exposure);
#endif
		} else if (w.look != nullptr && w.look->waterSky.y > 0.5) {
			// (issue #216) another mod drew the sky: what it drew, from the scene copy (the shader's sky, sun and clouds aren't up there)
			float4 seen = shadeWaterSeenSky(f.viewProj * float4(t, 0.0), scene, depth, size, tex, w.exposure);
			above = seen.a >= 0.999 ? seen.rgb : mix(shadeForeignSky(t, f, *w.look, w.exposure), seen.rgb, seen.a);
		} else {
			float3 sky = shadeSkyLookup(t, lut, lutS, f);
			float ct = dot(t, f.lightDirWorld.xyz);
			float cloudT = 1.0;
			if (w.look != nullptr && w.res != nullptr && w.look->clouds0.w > 0.5) {
				float4 cc = w.look->viewProjNoJitter * float4(t, 0.0);
				float ws = 0.0;
				if (cc.w > 1e-4) {
					float2 cuv = cc.xy / cc.w * 0.5 + 0.5;
					ws = saturate(min(cuv.x, 1.0 - cuv.x) * 10.0) * saturate(min(cuv.y, 1.0 - cuv.y) * 10.0);
				}
				float4 cd = ws >= 0.999 ? shadeCloudsScreen(t, *w.look, w.res->cloudScreen)
				          : ws > 0.0 ? mix(shadeCloudsDome(t, *w.look, w.res->cloudDome), shadeCloudsScreen(t, *w.look, w.res->cloudScreen), ws)
				          : shadeCloudsDome(t, *w.look, w.res->cloudDome);
				sky = sky * cd.a + cd.rgb;
				cloudT = cd.a;
			}
			if (f.lightDirWorld.w > 0.5) {
				float3 disc = float3(exp((ct - 1.0) * 6000.0) * 30.0);
				// (issue #216) while the player keeps Minecraft's / the resource pack's sun (user4.y), that sun and not the sky's disc
				if (w.look != nullptr && w.look->user4.y >= 0.5) disc = shadeWaterKeptSun(t, f, *w.look);
				sky += f.sunColor.rgb * (disc + exp((ct - 1.0) * 400.0) * 0.35) * float(w.shadow) * cloudT;
			}
			above = sky;
		}
		above *= float(shadeSkyCurve(w.sky)) * 0.6 + 0.4;
	}
	// the water below, mirrored
	float3 below = w.fog * (0.65 + 0.5 * saturate(height * 7.0 + 0.3)); // the mirror ripples
#ifdef SHADE_SSR
	if (shadeQuadMax(fres) > 0.05 && wp.tune.y > 0.0) { // quad-uniform (SSR's lanes work together)
		// (2.0.1 opt) calm the TIR reflection normal like above-water SSR (prevents 1.8x amplified ripples from diverging
		// every 2x2 quad and triggering catastrophic L1/fine SSR reads in water_underwater_up!) and cap at underwater fog range
		float3 nTir = normalize(mix(n, float3(0.0, -1.0, 0.0), 0.7));
		float3 rTir = reflect(v, nTir);
#ifdef SHADE_SSR_HIER
		int fz = int(wp.far.z), nb = (fz >> 3) & 511, mk = fz >> 12; // (mcopt.shade.water.ssrBelow: samples per pixel; 0 = the exact march)
		float4 hit;
		// (mcopt.shade.water.mirror) the plane the mirror map was made for: its image, read from the map. Another level, or a
		// current's sloped top: the search. Chosen per quad, the search's lanes work together. One of the two and never one after
		// the other (shadeMirrorEdge). Dev: 2 the search's pixels in magenta, the edge's in cyan; to price the parts: 3 no
		// reflection, 4 the same with the map made, 5 no walk, 6 nothing past the picture's edge.
		if (mk == 3 || mk == 4) hit = float4(0.0);
		else if (mk > 0 && shadeQuadMax(abs(w.p.y - wp.state.y)) < 0.03) hit = shadeWaterMirror(w.p, rTir, min(wp.tune.y, 28.0), wp.state.y, w.exposure, f, scene, depth, mirrorMap, mk);
		else if (mk == 2) hit = float4(4.0, 0.0, 4.0, 1.0);
		else hit = nb > 0 ? shadeSsrBelow(w.p + n * 0.02, rTir, w.pixel, min(wp.tune.y, 28.0), w.exposure, nb, f, scene, depth)
			: shadeSsr(w.p + n * 0.02, rTir, w.pixel, min(wp.tune.y, 28.0), w.exposure, 0.0, f, w.look, scene, depth, prev, hz);
#else
		float4 hit = shadeSsr(w.p + n * 0.02, rTir, w.pixel, min(wp.tune.y, 28.0), w.exposure, 0.0, f, w.look, scene, depth, prev, hz);
#endif
		below = mix(below, hit.rgb, hit.a);
	}
#endif
#ifdef MCOPT_GI
	if (fres > 0.0 && (whole.on >= 0.5 || whole.lit >= 0.5)) {
		// the totally reflected hit: on screen through the copy, off screen its traced light; the water's own colour (the
		// fog colour the mirror term above uses) over its path, at the author's extinction for this water
		float3 seen = whole.on >= 0.5
			? shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, clamp(uv + whole.offset * whole.fade / size, 0.5 / size, 1.0 - 0.5 / size) * size / tex).rgb, w.exposure)
			: whole.light;
		half3 sigmaT = half3(shadeWaterSigmaA(w.tint)) + half3(SHADE_WATER_SIGMA_S);
		float3 through = float3(exp(-sigmaT * half(min(whole.path, 512.0))));
		below = mix(below, mix(below, seen, through), min(whole.on + whole.lit, 1.0) * whole.fade);
	}
#endif
	return mix(above, below, fres);
}

// Entry point for the translucent terrain fragment: picks the side the camera is on.
static float3 shadeWaterSurface(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> lut, sampler lutS,
#ifdef MCOPT_GI
                                texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<half> waves, texture2d<float> hz, texture2d<half> waterGi,
                                texture2d<half> waterReflect, texture2d<half> waterRefract SHADE_RH_PARAMS SHADE_MIRROR_PARAMS) {
#else
                                texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<half> waves, texture2d<float> hz SHADE_RH_PARAMS
                                SHADE_MIRROR_PARAMS) {
#endif
#ifdef MCOPT_GI
	if (SHADE_CAMERA_UNDERWATER(f) && w.nFace.y < -0.5) return shadeWaterBelow(w, f, wp, lut, lutS, scene, depth, prev, waves, hz, waterRefract SHADE_MIRROR_ARGS);
	return shadeWaterAbove(w, f, wp, lut, lutS, scene, depth, prev, waves, hz, waterGi, waterReflect, waterRefract SHADE_RH_ARGS);
#else
	if (SHADE_CAMERA_UNDERWATER(f) && w.nFace.y < -0.5) return shadeWaterBelow(w, f, wp, lut, lutS, scene, depth, prev, waves, hz SHADE_MIRROR_ARGS);
	return shadeWaterAbove(w, f, wp, lut, lutS, scene, depth, prev, waves, hz SHADE_RH_ARGS);
#endif
}

// ---- glossy translucents (bible E15 basics) ------------------------------------------------------------------------------
// Stained glass, ice, slime, honey: smooth dielectric faces (n = 1.5, f0 = 0.04) get a mirror reflection on top of their
// own lit, alpha-blended colour: the sky (as open as the sky light says), SSR where the ray finds something on screen, and
// the sun's highlight. The surface's transmittance (1 - alpha) is kept and the reflected light is added in front of it
// (out alpha = alpha + (1 - alpha) F, colour = what makes src alpha blending give lit alpha (1 - F) + reflection F + glint),
// so clear panes turn mirror-like at grazing angles like real windows. radiance/alpha: the face's lit colour and alpha.
static float4 shadeGlossy(float3 radiance, float alpha, float3 p, float3 n, float2 pixel, half sky, half shadow, float exposure,
                          float prevExposure, constant ShadeFrame &f, constant ShadeLook *L, constant ShadeResources *R, constant ShadeWaterParams &wp,
                          texture2d<half> lut, sampler lutS, texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<float> hz) {
	float3 pe = p - shadeEye(f.invViewProj); // from the eye: view bobbing moves it (shade_common.metal)
	float dist = length(pe);
	float3 v = pe / max(dist, 1e-4);
	float cosV = saturate(dot(-v, n));
	float m = 1.0 - cosV;
	float m2 = m * m;
	float fres = (0.04 + 0.96 * m2 * m2 * m) * wp.tune.z;
	float open = float(shadeSkyCurve(sky));
	float3 r = reflect(v, n);
	float3 refl = shadeWaterSkyRefl(float3(r.x, abs(r.y), r.z), float3(r.x, abs(r.y), r.z), p, exposure, prevExposure, f, L, R, lut, lutS, depth, prev) * open;
	float hitWeight = 0.0;
#ifdef SHADE_SSR
	if (wp.state.x > 0.5 && wp.tune.y > 0.0 && shadeQuadMax(fres) > 0.03) { // quad-uniform (SSR's lanes work together)
		float4 hit = shadeSsr(p + n * 0.02, r, pixel, min(wp.tune.y, 128.0), exposure, prevExposure, f, L, scene, depth, prev, hz);
		hitWeight = hit.a;
		refl = mix(refl, hit.rgb, hit.a);
	}
#endif
	float3 glint = f.sunColor.rgb * min(shadeGgxSpec(n, v, f.lightDirWorld.xyz, 0.03), 40.0) * smoothstep(0.15, 0.85, float(shadow)) * open
		* (1.0 - hitWeight) * (f.lightDirWorld.w > 0.5 ? 1.0 : 0.3 * shadeGlintDisc(f));
	// shadeGgxSpec carries water's Fresnel (f0 0.02): glass reflects about twice as much at normal incidence
	float3 front = radiance * alpha * (1.0 - fres) + refl * fres + glint * 2.0 * wp.tune.z;
	float outA = alpha + (1.0 - alpha) * fres;
	return float4(front / max(outA, 1e-3), outA);
}

// World xz direction in which the atlas v coordinate grows across this face (the flowing water sprite is laid along the
// current), from the screen derivatives of position and uv; 0 where it isn't defined.
static inline float2 shadeWaterFlowDir(float3 dpx, float3 dpy, float2 duvx, float2 duvy) {
	float2 a = dpx.xz, b = dpy.xz;
	float det = a.x * b.y - a.y * b.x;
	if (abs(det) < 1e-12) return 0.0;
	float2 g = float2(duvx.y * b.y - duvy.y * a.y, -duvx.y * b.x + duvy.y * a.x) / det;
	float l = length(g);
	return l > 1e-6 ? g / l : float2(0.0);
}

#endif
