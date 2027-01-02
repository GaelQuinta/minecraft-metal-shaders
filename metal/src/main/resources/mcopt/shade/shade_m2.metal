// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// M2 shading functions, loaded after shade_look.metal and shade_common.metal (ShadeMsl.prelude):
//   - output: shadeOut / shadeFinish2 write pre-exposed linear radiance when the pipeline is built for the HDR world target
//     (MCOPT_HDR, defined by the format adapter for those variants), else M1's tone curve into RGBA8;
//   - lighting model v2 (shadeLit2), PCSS-lite shadows (shadeShadow2), height haze + mist + border fog (shadeFogAir2),
//   - the sky: procedural sun disc and aureole, moon with phases, stars and the Milky Way (shadeSkyColor2).
// Everything here is original (techniques: Lottes 2016, Hillaire 2015, Jimenez 2014 IGN, Neckel & Labs limb darkening,
// Lommel-Seeliger, Planck's law; see the bible's E01-E09). The integer hash is Chris Wellons' "lowbias32" (public domain).
#ifndef MCOPT_SHADE_M2
#define MCOPT_SHADE_M2

// ---- small utilities --------------------------------------------------------------------------------------------------
static inline uint shadeHash(uint x) { // lowbias32 (C. Wellons, public domain)
	x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
	return x;
}
static inline float shadeHash01(uint x) { return float(shadeHash(x) >> 8) * (1.0 / 16777216.0); }
static inline uint shadeHash3(int3 c, uint salt) {
	return shadeHash(uint(c.x) * 0x8da6b343u ^ shadeHash(uint(c.y) * 0xd8163841u ^ shadeHash(uint(c.z) * 0xcb1ab31fu ^ salt)));
}
static inline bool shadeFeature(constant ShadeLook &L, int bit) { return (L.tier.y & bit) != 0; }

// Henyey-Greenstein phase (1/sr).
static inline float shadeHG(float mu, float g) {
	float g2 = g * g;
	float x = max(1.0 + g2 - 2.0 * g * mu, 1e-4);
	return 0.0795775 * (1.0 - g2) / (x * sqrt(x)); // x^1.5 without pow's log and exp (2026-10-08: the haze runs it per pixel)
}

// ---- output ---------------------------------------------------------------------------------------------------------------
// The exposure shaded radiance is scaled by: the GPU's auto-exposure in the HDR target (ShadeGpu.exposure.x, last frame's
// result), M1's CPU exposure in the RGBA8 path.
static inline float shadeExposure(constant ShadeFrame &f, constant ShadeGpu &g) {
#ifdef MCOPT_HDR
	return g.exposure.x;
#else
	return f.time.z;
#endif
}

// (issue #216) Another mod's sky (ShadeLook.waterSky.y) where the picture doesn't hold it, for the water: the game's fog colour at
// the horizon to its sky colour above. Radiance before exposure.
static inline float3 shadeForeignSky(float3 dir, constant ShadeFrame &f, constant ShadeLook &L, float exposure) {
	uint k = uint(L.waterSky.z);
	float3 fog = float3(uint3(k, k >> 8, k >> 16) & 255u) * (1.0 / 255.0);
	return shadeLdrToHdr(mix(fog, f.skyColor.rgb, smoothstep(0.0, 0.5, dir.y)), L) / max(exposure, 1e-6);
}

// Shaded radiance (linear, not yet exposed) -> what the target stores: pre-exposed radiance (HDR) or M1's tone-mapped sRGB.
static inline float3 shadeOut(float3 radiance, constant ShadeFrame &f, float ex) {
#ifdef MCOPT_HDR
	return min(max(radiance, 0.0) * ex, 60000.0);
#else
	return shadeOutput(radiance, f);
#endif
}

// A display-referred (sRGB, vanilla-lit) colour -> what the target stores.
static inline float3 shadeVanillaOut(float3 srgb, constant ShadeLook &L) {
#ifdef MCOPT_HDR
	return shadeLdrToHdr(srgb, L);
#else
	return srgb;
#endif
}

#ifdef MCOPT_GI
// Exact multiplicative part of the final environmental fog. The GI resolve
// applies the same RGB transmission to replacement and newly traced radiance.
static inline float3 shadeFogTransmission(float opacity, constant ShadeFrame &f) {
	float transmittance = 1.0 - saturate(opacity);
	return f.flags.y == 1 ? pow(transmittance, float3(2.6, 1.25, 1.0)) : float3(transmittance);
}

#endif
// shadeFinish for both targets: exposure (+ tone curve in RGBA8), then the game's own fog colour where it applies.
static inline float3 shadeFinish2(float3 radiance, float vanillaFog, constant ShadeFrame &f, constant ShadeLook &L, float ex) {
#ifdef MCOPT_HDR
	float3 c = shadeOut(radiance, f, ex);
	float a = vanillaFog * f.fogColor.a;
	if (a <= 0.0) return c;
#ifdef MCOPT_GI
	float3 t = shadeFogTransmission(a, f);
#else
	float3 t = f.flags.y == 1 ? pow(1.0 - a, float3(2.6, 1.25, 1.0)) : float3(1.0 - a);
#endif
	return c * t + shadeLdrToHdr(f.fogColor.rgb, L) * (1.0 - t);
#else
	return shadeFinish(radiance, vanillaFog, f, L.dt.z);
#endif
}

// ---- lighting model v2 (E09 steps 1-7, 11) -------------------------------------------------------------------------------
static inline half shadeCaveSurface(half sky, constant ShadeLook &L) {
	return L.dt.z > 0.0 ? half(L.dt.z) * (1.0h - smoothstep(0.0h, half(5.0 / 15.0), sky)) : 0.0h;
}

// Adjust the common torch colour before the emitter's own tint is applied.
static inline half3 shadeCaveTorchTint(half cave) {
	return mix(half3(1.0h), half3(0.76h, 1.20h, 1.42h), cave);
}

static inline float3 shadeCaveDynamicColor(half sky, constant ShadeFrame &f, constant ShadeLook &L) {
	half cave = shadeCaveSurface(sky, L);
	return cave > 0.0h ? f.ambientBlock.xyz * float3(shadeCaveTorchTint(cave)) : f.ambientBlock.xyz;
}

// (mcopt.shade.endStorm) Inside the End storm the blue plasma key is the chief light: dynamic/entity lights (the elytra
// firework's trail, the End crystals around the pillars, a held torch) are cooled and cut to a quarter, so their warm amber
// base (SHADE_DL_WARM) cannot paint the island orange while the storm is on. endFx.w = 0 outside the storm and in every
// other dimension: the exact old numbers.
static inline float3 shadeStormDynamic(float3 c, constant ShadeLook &L) {
	float storm = saturate(L.endFx.w);
	if (storm <= 0.0) return c;
	float y = max(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0);
	return mix(c, float3(y) * float3(0.70, 0.84, 1.18), storm) * mix(1.0, 0.25, storm);
}

constant half SHADE_LICHEN_LIGHT = half(7.0 / 15.0);

static inline bool shadeInRect(float2 uv, float4 r) {
	return all(r.zw > r.xy) && all(uv >= r.xy - 0.000008) && all(uv <= r.zw + 0.000008);
}

// ---- (look pass) glowing blocks' colour ------------------------------------------------------------------------------------
// ShadeLook.lookEm.x, the glowing blocks' look (packed by ShadeLook.emissiveLook(), live; float-exact, < 2^24):
//   bit 0       mcopt.shade.lava.look      lava glows in its own texture's colours (0: the colour ramp before it)
//   bit 1       mcopt.shade.emissive.look  flames, lanterns, glowstone glow in their own hue (0: one fixed orange)
//   bits 2-11   mcopt.shade.lava.churn     x 100 (0..300): the drift of hot and cool patches across lava
//   bits 12-18  mcopt.shade.lava.core      x 100 (0..100): how far lava's hottest texels go toward a warm white
//   bit 19      mcopt.shade.light.pool     block light's steeper curve (shadeBlockCurve; colorlight.metal gets it as tune.z < 0)
//   bits 20-22  mcopt.shade.light.ember    x 7 (0..7): green albedo's share pulled to its own grey under block light outdoors (shadeEmberAlbedo)
//   bit 23      mcopt.shade.emissive.tint  warm emitters' hottest texels keep their own tint under white (shadeWarmGlow2)
#define SHADE_EM_LAVA 1
#define SHADE_EM_WARM 2
#define SHADE_EM_TINT 8388608
static inline bool shadeEmLook(constant ShadeLook &L, int bit) { return (int(L.lookEm.x) & bit) != 0; }
static inline float shadeLavaChurn(constant ShadeLook &L) { return float((int(L.lookEm.x) >> 2) & 1023) * 0.01; }
static inline float shadeLavaCore(constant ShadeLook &L) { return float((int(L.lookEm.x) >> 12) & 127) * 0.01; }

// A colour's hue kept, its chroma raised (k > 1: toward its strongest channel) or lowered (k < 1: toward white), peak 1.
static inline float3 shadeHueHold(float3 c, float k) {
	float m = max(max(c.r, c.g), max(c.b, 1e-4));
	return pow(saturate(c / m), float3(k));
}

// (mcopt.shade.lava.noise, opt-in) Breaks up lava's tiling: large and small patches of dark crust and hot melt in world space,
// smooth across texels. Value noise on a lattice that wraps with the world coordinates (2048 blocks)
// and with the sky clock (65536 s): every speed below is a whole number of lattice periods per wrap, at any patch scale.
static inline float shadeLavaHash(int2 c, int period) {
	uint2 u = uint2((c % period + period) % period);
	uint h = u.x * 1597334677u ^ u.y * 3812015801u;
	h = (h ^ (h >> 16)) * 2246822519u;
	return float(h >> 8) * (1.0 / 16777216.0);
}
static inline float shadeLavaValue(float2 p, int period) {
	float2 i = floor(p), f = p - i;
	f = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
	int2 c = int2(i);
	return mix(mix(shadeLavaHash(c, period), shadeLavaHash(c + int2(1, 0), period), f.x),
		mix(shadeLavaHash(c + int2(0, 1), period), shadeLavaHash(c + int2(1, 1), period), f.x), f.y);
}
// The change in heat, about -0.55 (crust) .. +0.3 (melt) at strength 1. w: world position (wrapped), side: a vertical face
// (a fall: the pattern runs down it), dist: blocks from the camera. The fine patches fade first, the large ones reach furthest.
// Keep the two octaves of integer hashes out of the common terrain path (noise strength zero).
static __attribute__((noinline)) float shadeLavaNoise(float3 w, bool side, float dist, float t, float strength, float scale) {
	float nearFade = 1.0 - smoothstep(32.0, 72.0, dist), farFade = 1.0 - smoothstep(128.0, 256.0, dist);
	if (strength <= 0.0 || farFade <= 0.0) return 0.0;
	// whole lattice cells per 2048 blocks, so any scale still wraps; the speeds follow, keeping blocks per second the same
	int per = max(int(round(256.0 / max(scale, 0.05))), 1), perFine = per * 4;
	float freq = float(per) / 2048.0, freqFine = float(perFine) / 2048.0;
	float big, fine;
	if (side) {
		float2 q = float2(w.x + w.z, w.y);
		big = shadeLavaValue(q * freq + float2(0.0, t * (float(per) / 2048.0)), per);
		fine = shadeLavaValue(q * freqFine + float2(0.0, t * (float(perFine) / 2048.0)), perFine);
	} else {
		big = shadeLavaValue(w.xz * freq + float2(t, -t) * (float(per) / 32768.0), per);
		fine = shadeLavaValue(w.xz * freqFine + float2(-t, t) * (float(perFine) / 32768.0), perFine);
	}
	float v = mix(big, mix(big, fine, 0.22), nearFade);
	float crust = smoothstep(0.25, 0.95, v), melt = 1.0 - smoothstep(0.05, 0.65, v);
	return strength * farFade * (0.30 * melt - 0.55 * crust);
}

// Lava's own glow from its linear texel: heat from the texel's brightness (the sprite's dark crust cold, its bright veins hot),
// nudged by a slow drift of hot and cool patches across the pool (world xz in blocks, wrapped every 2048 blocks: every frequency
// below is a whole number of cycles per 2048, so the wrap shows no seam; t the sky's slow clock in s, churn its strength). Cold: the
// texture's own orange crust; hot: brighter and a little paler, the hottest toward a warm white (core 0..1). The brightness spans
// about 4.6x from crust to veins (the sprite itself spans ~1.7x): wider and the veins read as polka dots, and a distant
// (minified, averaged) texel would get a different colour than the near pixels' mean.
#define SHADE_LAVA_CYCLE (6.2831853 / 2048.0)
static inline float3 shadeLavaGlow2(float3 lin, float2 wxz, float t, float churn, float core, float noise) {
	float l = dot(lin, float3(0.2126, 0.7152, 0.0722));
	float heat = smoothstep(0.07, 0.60, l);
	if (churn > 0.0) {
		float2 q = wxz * SHADE_LAVA_CYCLE;
		float n = sin(q.x * 112.0 + t * 0.060 + sin(q.y * 87.0 + t * 0.13)) * sin(q.y * 131.0 - t * 0.055 - sin(q.x * 75.0 - t * 0.083));
		heat = saturate(heat + churn * 0.16 * n);
	}
	if (noise != 0.0) heat = saturate(heat + noise);
	// the texture's own hue, a little more orange: its crust is linear 1 : .125-.17 : .01, raised to g/r ~ .15-.2 (lv4 A/B: .2-.25
	// read 30-33 degrees on screen under epic's highlight keep; the target is 15-25), its veins paler still
	float3 hue = shadeHueHold(lin, mix(0.9, 0.7, heat));
	hue = mix(hue, float3(1.0, 0.82, 0.58), 0.55 * core * smoothstep(0.80, 1.0, heat));
	return hue * (0.9 * exp2(2.2 * heat));
}
// (mcopt.shade.lava.min / .max) the brightness of the darkest crust and the hottest melt, as a share of shadeLavaGlow2's own.
// Packed in pbr3.w: min % + 256 x max % + 65536 x (patch scale % / 5).
static inline float shadeLavaRange(float3 lin, float noise, constant ShadeLook &L) {
	int v = int(L.pbr3.w);
	float heat = saturate(smoothstep(0.07, 0.60, dot(lin, float3(0.2126, 0.7152, 0.0722))) + noise);
	// the minimum's scale starts at -100: 100 % is a black floor, below it more of the crust goes black, 200 % is the glow's own
	return max(mix(float(v & 255) - 100.0, float((v >> 8) & 255), heat) * 0.01, 0.0);
}
static inline float shadeLavaScale(constant ShadeLook &L) { return float(int(L.pbr3.w) >> 16) * 0.05; }

// A warm emitter's texel (flame, lantern, glowstone, shroomlight) in its own hue: richer where the texel is darker, toward a warm
// white at its hottest texels. cov: the warm-core mask (0..1), luma: the texel's display luma.
// (mcopt.shade.emissive.tint) A pale cool emitter's texel (sea lantern) in its own hue, chroma raised (k 2) so its aqua reads, and
// its brightness squared so the face keeps the sprite's pattern instead of one flat pale plate (lt3: gains .4-.9 all landed the
// centre at sRGB 225-236, none clipped; the old torch-lit face sat at (241,232,222), cream).
// The sea lantern's sprite (ShadePbr: u0, v0, u1, v1 in ShadeLook.seaLantern): the cool glow is its own, not every pale face
// at block light 15 (rv round 1: snow, quartz, white concrete beside a lantern with smooth lighting off, other level-15 emitters)
static inline bool shadeSeaLanternAt(float2 uv, constant ShadeLook &L) {
	return shadeInRect(uv, L.seaLantern);
}
// (mcopt.shade.fireflies, ShadeFireflies) The firefly bush's glowing texels (its emissive sprite; the game draws it at
// block light 15, torch amber here): their own light in the fireflies' colour instead, over the plant's own light.
// The game dims and lights them with the sprite's animation, one for every bush: all bushes went in step. With
// mcopt.shade.fireflies.blink (a lit share in fireflyLook.y) that animation is held on one frame and each texel of each
// bush has its own cycle here: its length (2.5 to 5 s over the speed in fireflyLook.z; a whole number of cycles an hour,
// as the clock t wraps every hour) and its phase from a hash of the bush's block and of the texel's place in the sprite. The block is floor(world): the
// three glowing texels sit 0.2 blocks or more inside their block, so a swaying plant does not leave it. (A phase linear
// in the world position, the first version, put bushes a diagonal step apart in step: 391 + 635 = 1024 + 2.)
static inline bool shadeFireflyBushAt(float2 uv, constant ShadeLook &L) {
	return L.fireflyBush.z > 0.0 && shadeInRect(uv, L.fireflyBush);
}
// The fireflies' colour, scene-linear.
static inline float3 shadeFireflyColour(constant ShadeLook &L) {
	uint u = uint(L.fireflyLook.x);
	return float3(shadeToLinear(half3(float3(float(u & 255u), float((u >> 8) & 255u), float((u >> 16) & 255u)) * (1.0 / 255.0))));
}
// How lit a glowing texel is now, 0 (dark, between two blinks) to 1; 1 always without the shader's blink.
// world: the fragment's world position, wrapped every 1024 blocks.
static inline float shadeFireflyLit(float2 uv, float3 world, float t, constant ShadeLook &L) {
	uint v = uint(L.fireflyLook.y) >> 8;
	if (v == 0u) return 1.0;
	float duty = float(v) * (1.0 / 510.0);
	int2 cell = int2(floor((uv - L.fireflyBush.xy) / (L.fireflyBush.zw - L.fireflyBush.xy) * 16.0));
	int3 block = int3(fmod(floor(world) + 1024.0, 1024.0));
	int3 key = int3(block.x * 16 + cell.x, block.y * 16 + cell.y, block.z);
	float cycles = max(floor(mix(720.0, 1440.0, shadeHash01(shadeHash3(key, 0x5f1e3a7du))) * L.fireflyLook.z), 1.0);
	float phase = t * (6.2831853 / 3600.0) * cycles + 6.2831853 * shadeHash01(shadeHash3(key, 0x1b873593u));
	// lit while the wave is above 1 - 2 duty (duty 0.25: half the cycle, with the rise and the fall)
	float lo = 1.0 - 2.0 * duty;
	return smoothstep(lo, min(lo + 0.65, 1.0), 0.5 + 0.5 * sin(phase));
}
// A glowing texel's light when lit. lin: its texel, linear.
static inline float3 shadeFireflyGlow(float3 lin, constant ShadeLook &L) {
	return shadeFireflyColour(L) * (dot(lin, float3(0.2126, 0.7152, 0.0722)) * 3.0 * float(uint(L.fireflyLook.y) & 255u) * (1.0 / 255.0));
}
static inline float3 shadeCoolGlow(float3 lin, float cov) {
	float m = max(max(lin.r, lin.g), lin.b);
	return shadeHueHold(lin, 2.0) * (m * m * cov * 0.8);
}
static inline float3 shadeWarmGlow2(float3 lin, float luma, float cov, bool tint) {
	float hot = smoothstep(0.74, 0.95, luma);
	if (tint) {
		// (mcopt.shade.emissive.tint) the hottest texels keep the sprite's own hue, raised in chroma, and a gentler gain: through the
		// display curve's shoulder a pale (1, .86, .62) at 4.8x went flat white over 14 % of a glowstone (lroomclose); the darker
		// texels keep their contrast to them, so the sprite's pattern reads
		// an already coloured hot texel (shroomlight's (254, 221, 159): linear min/max .36) gets half the chroma raise: at k 3 fantasy's
		// grade floored its blue, a flat saturated yellow plate (rv round 1: top 5 % (255, 225, 11)); glowstone's pale ones (.71) keep k 3
		float pale = min(min(lin.r, lin.g), lin.b) / max(max(max(lin.r, lin.g), lin.b), 1e-4);
		float3 hue = shadeHueHold(lin, mix(1.35, 3.0, hot * mix(0.5, 1.0, smoothstep(0.3, 0.7, pale))));
		return hue * (cov * mix(2.6, 3.0, hot));
	}
	// the hottest texels stay a pale warm yellow in their own hue, under white: 7.5x toward (1,.88,.7) clipped glowstone and
	// shroomlight's centres to pure white
	float3 hue = mix(shadeHueHold(lin, mix(1.35, 1.0, hot)), float3(1.0, 0.86, 0.62), 0.25 * hot);
	return hue * (cov * mix(3.0, 4.8, hot));
}

// Lava's glow for both terrains (terrain_own.metal, far_terrain.metal), from the sprite's own texel (display-encoded; not the
// vertex colour, which carries the faces' shading: the sides of a fall would read cold). churnFade: the drift's share here (1 near,
// 0 far). Without mcopt.shade.lava.look, the colour ramp from before it.
static inline float3 shadeLavaGlow(float3 srgb, float2 wxz, float churnFade, float noise, bool netherLit, constant ShadeLook &L) {
	float k = (netherLit ? 1.15 : 1.0) * L.user0.w;
	if (shadeEmLook(L, SHADE_EM_LAVA)) {
		float3 lin = float3(shadeToLinear(half3(srgb)));
		// At zero noise even the dark crust keeps its original glow, independent of the range controls.
		if (L.pbr3.x > 0.0) k *= shadeLavaRange(lin, noise, L);
		return shadeLavaGlow2(lin, wxz, L.clock2.x, shadeLavaChurn(L) * churnFade, shadeLavaCore(L), noise) * k;
	}
	half heat = saturate((shadeLumaH(half3(srgb)) - 0.22h) * 1.85h);
	float h2 = float(heat * heat);
	return mix(float3(1.0, 0.24, 0.015), float3(1.0, 0.80, 0.24), h2) * ((2.2 + 15.0 * h2) * k);
}

// A warm emitter's glow for both terrains: its own hue (mcopt.shade.emissive.look) or the fixed orange ramp from before it.
static inline float3 shadeWarmGlow(float3 srgb, half luma, float cov, bool netherLit, constant ShadeLook &L) {
	if (shadeEmLook(L, SHADE_EM_WARM))
		return shadeWarmGlow2(float3(shadeToLinear(half3(srgb))), float(luma), cov, shadeEmLook(L, SHADE_EM_TINT)) * ((netherLit ? 1.25 : 1.0) * L.user0.w);
	half hotTip = smoothstep(0.76h, 0.94h, luma);
	return mix(float3(1.0, 0.52, 0.10), float3(1.0, 0.92, 0.65), float(hotTip)) * (cov * (netherLit ? 9.5 : 7.5) * L.user0.w);
}

static inline bool shadeCaveLichen(float2 uv, constant ShadeLook &L) {
	float2 lo = float2(L.gradeIn[0].w, L.gradeIn[1].w);
	float2 hi = float2(L.gradeIn[2].w, L.gradeOut[0].w);
	// Allow half a packed UV step at the sprite edges. The atlas pads adjacent sprites.
	return L.dt.z > 0.0 && all(hi > lo) && all(uv >= lo - 0.000008) && all(uv <= hi + 0.000008);
}

static inline half shadeCaveLichenOrdinary(half block) {
	// Smooth UV2 can straddle adjacent levels. Fade in ordinary light above the lichen's own level.
	return smoothstep(SHADE_LICHEN_LIGHT, half(8.0 / 15.0), block);
}

static inline half shadeCaveWeakBlend(half sky, half coverage, constant ShadeLook &L) {
	return coverage * saturate(4.0h * shadeCaveSurface(sky, L));
}

// Approximate vanilla's weak display-light response through the HDR tone curve. This is calibrated
// for weak block light in a dark adapted cave and uses a fixed tint independent of the torch controls.
static inline half3 shadeCaveWeakGlow(half block, constant ShadeLook &L) {
	// Berry vines emit level 14. Above the other weak emitters' range, compress their high end.
	half response = 4.0h - 3.0h * block + 4.0h * max(block - SHADE_LICHEN_LIGHT, 0.0h);
	half strength = half(L.fantasy.w);
	half gain = mix(0.80h, 1.0h, min(strength, 1.0h)) + max(strength - 1.0h, 0.0h);
	half power = gain * 0.38h * block * block / response;
	return power * half3(1.35h, 1.04h, 0.66h);
}

static inline half3 shadeCaveBlockResponse(half3 torch, half block, half cave, half weak, bool lichen, constant ShadeLook &L) {
	if (lichen) {
		// The material contributes level 7 even if meshing averages its baked light below that.
		// Only stronger baked light brings back the ordinary curve on the emitter itself.
		half own = saturate(4.0h * cave) * (1.0h - shadeCaveLichenOrdinary(block));
		if (own > 0.0h) {
			half3 selfLight = shadeCaveWeakGlow(SHADE_LICHEN_LIGHT, L);
			return own == 1.0h ? selfLight : mix(torch, selfLight, own);
		}
	} else if (weak > 0.0h && block > 0.0h) {
		return mix(torch, shadeCaveWeakGlow(block, L), weak);
	}
	return torch;
}

// M1's directional sky light and foliage terms, plus: a slight wrap on the sun term, the art layer's ambient tint, a warm
// fill in shadow (light bounced off the sunlit surroundings), a broader block-light curve (hot core, long tail) that fades a
// little by day, a cool minimum light in caves, and a gentle east/west face separation for readability. Light levels 0..1.
// (1.2.9 candidate 4) How much of the new look's two close-up terms (the foliage sheen and the side faces' darkening) a fragment at
// camera-relative p gets: all of it up to half of look2a.w blocks, none past look2a.w (0 = everywhere, candidate 3). On far
// hillsides the two made every terrace's sunlit top and its grass tufts stand out as bright lines over darkened sides ("el borde
// superior de los bloques a lo lejos se ve como que brilla", Gael 2026-11-23: top/median luminance 1.52 against 1.34 in 1.2.8).
static inline float shadeLook2Near(float3 p, constant ShadeLook &L) {
	return L.look2a.w > 0.0 ? 1.0 - smoothstep(0.5 * L.look2a.w, L.look2a.w, length(p)) : 1.0;
}

// The water surface and DH's translucent terrain compile separately. Keep the optics common to both here.
// Schlick's Fresnel for water (n = 1.333, f0 = 0.0204), cosine on the air side.
static inline float shadeWaterFresnel(float cosT) {
	float m = 1.0 - saturate(cosT);
	float m2 = m * m;
	return 0.0204 + 0.9796 * m2 * m2 * m;
}

// Absorption (1/block) from the biome's water colour (the vertex tint, linear): pure water's red-first absorption plus the
// tint's own darkness per channel (vanilla's default blue gives clear teal shallows and deep blue; swamp water turns green
// and murky; warm oceans stay clear cyan).
static inline float3 shadeWaterSigmaALin(float3 tintLinear) {
	float3 t = max(tintLinear, float3(0.004));
	return float3(0.26, 0.07, 0.035) + 0.09 * -log(t);
}
static inline float3 shadeWaterSigmaA(half3 tint) {
	// (2.0.1 opt) exact algebraic simplification: -log(max(pow(tint, 2.2), 0.004)) == -2.2*ln(2)*log2(max(tint, 0.004^(1/2.2)))
	return float3(0.26, 0.07, 0.035) + float3((-0.09h * 2.2h * 0.693147h) * log2(max(tint, half3(0.08138h))));
}
#define SHADE_WATER_SIGMA_S 0.022 // scattering (1/block), grey: the blue of deep water comes from absorbing red and green

static inline half3 shadeWaterExtinction(half3 tint, constant ShadeLook *look) {
	half3 sigmaA = half3(shadeWaterSigmaA(tint));
	if (look != nullptr) {
		float4 uw = look->vl;
		if (uw.w > 0.0) sigmaA = mix(sigmaA, half3(shadeWaterSigmaALin(uw.rgb)), half(uw.w));
		float clarity = look->grade0.w;
		if (clarity > 0.0) sigmaA /= half(clarity);
	}
	return sigmaA + half3(SHADE_WATER_SIGMA_S);
}

static inline float3 shadeWaterScatter(float3 lit, half3 sigmaT) {
	return lit * float3(exp(-sigmaT * 2.0h) * (half3(SHADE_WATER_SIGMA_S) / sigmaT) * 0.8h);
}

// (fantasy style, Fantasy.java) The diffuse term of a solid surface: max(N.L, 0) with the terminator smoothed by softness 0
// (the other styles' exact numbers) .. 1 (a smoothstep from -0.25 to 0.75 of N.L, so the day/night line of a hill is a
// gradient and the shaded side keeps ~15 % of the light instead of none: never crushed to black).
static inline half shadeSunShape(half nl, float softness) {
	half base = nl > 0.0h ? (nl + half(0.08)) / half(1.08) : half(0.0);
	return softness > 0.0 ? mix(base, half(smoothstep(-0.25, 0.75, float(nl))), half(saturate(softness))) : base;
}

// (fantasy style) The block-light curve F(b) = 0.76 b^9 + 0.24 b^3.2 (hot core, steep falloff) blended toward a broader falloff (reach 0 = F):
// a torch keeps more of its energy far from the light, so a lantern's pool is larger and softer and coloured lights read further.
// (look pass) with mcopt.shade.light.pool (ShadeLook.lookEm.x bit 2^19) the curve is steeper in its tail: 0.4 b^12 + 0.6 b^5
// matches the old curve at levels 12-15 and stays within ~15 % down to level 9 (rooms lit by glowstone and lanterns), but is
// half of it at level 6 and a quarter at level 4, so a torch lights a pool around itself (night meadows and lava-lit walls were
// flooded flat) and a base torched every 4-5 blocks still reads lit (0.75 b^12 + 0.25 b^7 left dark gaps there;
// 0.7 b^12 + 0.3 b^5 and 0.68 b^12 + 0.32 b^4 left rooms near-black). Indoors (overworld, the surface's sky light under ~0.4,
// shadeIndoor) it fades back to the old curve: the steep one took 0.34 EV off a room lit by glowstone and lanterns (lroom, raster,
// exposure already at its bound; the path tracer meters it 1.2 EV brighter still), so rooms and caves keep the old light and
// the open air (and the Nether, sky light 0 there: shadeIndoor is overworld only) gets the pools. colorlight.metal shadeClCurve must stay the same curve.
static inline half shadeIndoor(half sky, constant ShadeFrame &f) {
	return f.flags.x == SHADE_DIM_OVERWORLD ? half(1.0) - smoothstep(half(0.2), half(0.6), sky) : half(0.0);
}
// (look pass, mcopt.shade.light.ember, ShadeLook.lookEm.x bits 20-22) How much of a green albedo's colour block light sees, outdoors
// in the overworld: a torch on grass read lime (lmeadow_night display (133,118,8), hue 53) because the RGB product of an amber light
// (3.8, 1.62, .38: no blue) and a green albedo (red low, green high) keeps the albedo's green and the light's red and nothing else.
// Leaves and grass reflect strongly past ~700 nm (chlorophyll's red edge), where a flame puts most of its light, so under it they
// read brown-olive rather than lime. The weight pulls the albedo toward its own luminance for the block-light term only, by the
// key's strength times how green the albedo is ((g - max(r, b)) / g: grass and leaves ~.6; stone, sand, wood, flowers ~0), faded out
// indoors (shadeIndoor) so rooms and caves keep the light they had. Only plants: the biome tint (vertex colour: grass, leaves, vines,
// ferns) must be green too, so lime concrete, green wool, emerald and the mobs (entities pass no ember) keep their colour (rv round 1).
// terrain_own computes it and passes it to shadeLit2 and to its coloured and held-light terms, so those use the same albedo.
static inline half shadeEmberWeight(half3 albedo, half3 tint, half sky, constant ShadeFrame &f, constant ShadeLook &L) {
	int k = (int(L.lookEm.x) >> 20) & 7;
	if (k == 0 || f.flags.x != SHADE_DIM_OVERWORLD) return half(0.0);
	half green = (albedo.g - max(albedo.r, albedo.b)) / max(albedo.g, half(1e-3));
	half plant = (tint.g - max(tint.r, tint.b)) / max(tint.g, half(1e-3)); // plains grass .23, birch .23, spruce .37; untinted 0
	return half(float(k) / 7.0) * smoothstep(half(0.1), half(0.4), green) * smoothstep(half(0.04), half(0.12), plant)
		* (half(1.0) - shadeIndoor(sky, f));
}
// The albedo the block-light term sees: toward the albedo's own luminance in a warm grey (red over green, little blue: the red edge
// under a flame-weighted light; luminance kept). lt1 run, a plain grey target: grass under a torch 39-42 degrees (HEAD 54), still
// a little yellow. lt4, (1.2, .95, .7): lmeadow_night pool 33.5-36.7 degrees (fantasy 39.8), S .72-.95; lt8, (1.25, .9, .6):
// 32.4-36.0 (fantasy 38.5), while a torch on stone reads 30.0-31.6 (fantasy 33.7): grass stayed 3-5 degrees yellower, one more step.
static inline half3 shadeEmberAlbedo(half3 albedo, half ember) {
	return mix(albedo, shadeLumaH(albedo) * half3(1.35h, 0.85h, 0.5h), ember);
}
static inline half shadeBlockCurve(half block, half indoor, constant ShadeLook &L) {
	float reach = L.fantasy.z;
	half b3 = block * block * block;
	half b9 = b3 * b3 * b3;
	half f;
	f = half(0.76) * b9 + half(0.24) * pow(max(block, half(1e-3)), half(3.2));
	if ((int(L.lookEm.x) & 524288) != 0 && indoor < half(1.0)) {
		half b5 = b3 * block * block;
		f = mix(half(0.4) * b9 * b3 + half(0.6) * b5, f, indoor);
	}
	return reach > 0.0 ? mix(f, half(pow(max(float(block), 1e-3), 2.6)), half(saturate(reach))) : f;
}

static inline half shadeCaveTorchCurve(half block, half base, half cave) {
	// A linear tail at the lowest levels, with the endpoints kept at zero and one.
	half b2 = block * block;
	half pool = b2 * (0.40h + 0.60h * b2 * block) + 0.12h * block * (1.0h - block);
	return mix(base, max(base, pool), cave);
}

// (fantasy style) The sky's fill toward a cool violet-indigo (luminance kept) and a touch stronger, so what the sun doesn't
// reach reads as twilight instead of grey. w = 0 in the other styles.
static inline half3 shadeFantasyFill(half3 ambient, constant ShadeLook &L) {
	if (L.fantasy.y <= 0.0) return ambient;
	// A gentle violet cast, not a purple one: this multiplies the AMBIENT of every surface (terrain and entities alike),
	// and at night the ambient is nearly all the light there is, so the previous 1.25 blue turned the whole world lilac.
	half3 tinted = ambient * half3(0.94h, 0.96h, 1.10h);
	return mix(ambient, tinted, half(L.fantasy.y)) * half(1.0 + 0.05 * L.fantasy.y);
}

// ---- (fantasy style) the magical effects --------------------------------------------------------------------------------
// The iridescent rim: the light that wraps around a silhouette, its hue sliding from cyan at the grazing angle to violet
// as the surface turns toward the eye. It is a Fresnel term on the surface's own normal against the eye's direction, so it
// costs one dot and one pow, and it needs no texture.
//
// The exponent is 8, not the Schlick's 4: with 4 the whole ground plane at a grazing angle lights up (a flat plane seen
// at 5 degrees has N.V = 0.09, and (1 - N.V)^4 = 0.7 there: the far ground would read as one violet sheet). With 8 that
// plane reads 0.03 and only the last few degrees before a silhouette glow: a hill's edge against the sky, a wall's side.
//
// The hue slide is on the FRESNEL itself, not on the angle: f = 1 - (N.V)^8 is 0 facing the eye and 1 at the silhouette.
// The cyan sits at the mid of the band (where the rim is strongest) and the violet at its ends, so the rim's edge reads
// violet against the scene and its heart cyan: the oil-slick look, without the oil.
//
// strength 0 = off (the other styles: 0, and the branch costs one compare).
// sceneLight: what the surface itself is lit by (direct + ambient + torch), before the rim is added. The rim is a fraction of
// it, not a fixed radiance: see the note at its end.
static inline float3 shadeFantasyRim(half3 n, float3 viewDir, half sky, float dist, float3 sceneLight, constant ShadeLook &L) {
	float strength = L.fantasyMagic.x;
	if (strength <= 0.0) return float3(0.0);
	// The rim is a CLOSE-UP effect, and it has to be bounded by distance as well as by angle. A flat ground plane running
	// away from the eye is grazed at a tiny angle however far it goes: at 50 blocks from a 2-block eye it is lit at 2.3
	// degrees, so N.V is 0.04, the Fresnel is 0.72 and the rim landed on the whole far field in a pale wash. That is
	// exactly the band the height haze lives in, so it greyed the fog out and read as a violet sheet over the distance.
	// Fading it out by 48 blocks (inside the border fog's band) keeps it on the silhouettes a player reads up close: a
	// hill's edge, a wall's corner, the leaves against the sky.
	float near = 1.0 - smoothstep(16.0, 48.0, dist);
	if (near <= 0.0) return float3(0.0);
	float3 v = normalize(-viewDir);
	half nv = half(saturate(dot(float3(n), v)));
	// f = (1 - N.V)^8: 0 facing the eye, 1 at the silhouette, and near 0 over a whole plane at a grazing angle
	float f = pow(1.0 - float(nv), 8.0);
	// The rim only exists in the last sliver before the silhouette: a hard cut below 0.55 of the Fresnel keeps it off the
	// broad shallow-angle faces (a wall seen at 10 degrees) where it read as a violet wash instead of an edge.
	float edge = smoothstep(0.55, 1.0, f);
	if (edge <= 0.0) return float3(0.0);
	// the hue slide: cyan in the middle of the band, violet at its edges; pulled most of the way to white, so the rim reads
	// as a pale coloured glint rather than a saturated cyan/violet line
	float3 cyan = float3(0.30, 0.95, 1.00);
	float3 violet = float3(0.75, 0.40, 1.00);
	float3 hue = mix(float3(1.0), mix(cyan, violet, saturate(f * 1.6 - 0.3)), 0.35);
	// The sky's share: what reaches the surface is what can wrap around it (a cave has no sky to wrap). Linear in the sky
	// light, not the display curve's: the curve would leave the rim on the lit surfaces only (shadeSkyCurve(0.5) = 0.2,
	// and its square 0.04: nothing).
	float gate = saturate(float(sky) * 1.2);
	// (2026-11, Gael: "some faces are whitish and the line between blocks is white") THE RIM MUST BE LIT IN PROPORTION TO THE
	// SCENE, because it is ADDITIVE radiance and the grade is not. `sky` above is the surface's sky ACCESS, not how bright the
	// sky is: in the open it is 1 at midnight as much as at noon. So the rim ran at its full strength onto a scene that was
	// nearly black, and any face seen at a grazing angle - a wall looked along, the tops in a row of blocks - had f = (1-N.V)^8
	// near 1 and went white; turning away from it and looking at another read as if the glitch moved. The same face at noon
	// was a pale glint because the scene behind it was bright.
	//
	// It is now scaled by the light the surface actually receives (the direct sun/moon term plus the ambient, already in `lit`
	// before this is added): linear in the light, so the rim keeps its share of the image at any hour instead of its absolute
	// radiance. A rim is a wrapped specular and reads as a FRACTION of what the surface is lit by; a fixed radiance is only
	// right at one exposure. Capped so a torch-lit face's rim stays a glint rather than becoming a lamp.
	float litLuma = shadeLuma(max(sceneLight, 0.0));
	float lightK = saturate(litLuma * 6.0) * saturate(0.25 + 0.75 * gate);
	return hue * (edge * near * gate * lightK * strength * 0.30);
}

// Lagarde & de Rousiers (2014). Use the same visibility the diffuse term accepted from CORTAO.
static inline float shadeSpecularVisibility(float nv, float rough, float visibility) {
	return saturate(pow(nv + visibility, exp2(-16.0 * rough - 1.0)) - 1.0 + visibility);
}

#ifdef SHADE_AO
// Both opaque meshes use exactly the same history, depth rejection and lighting weights.
struct ShadeAoLight {
	half visibility, blockVisibility;
	half contact; // what the contact shadow leaves of the sun or moon
#ifdef SHADE_SSGI
	half4 bounceLight;
#endif
};

static inline ShadeAoLight shadeAoLight(float3 p, constant ShadeFrame &sf, constant ShadeLook &sl, constant ShadeResources &sr, float dhZ = 0.0) {
	// The history is on the previous jittered grid. Use the same lower-right sample centre as the AO pass.
	uint packedScale = uint(sl.bounce.w);
	half visibility = 1.0h, blockVisibility = 1.0h, contact = 1.0h;
#ifdef SHADE_SSGI
	half4 bounceLight = 0.0h;
	bool inRange = dhZ < 80.0 || (sl.dimTint.y > 0.0 && dhZ < 224.0);
#else
	bool inRange = dhZ < 224.0;
#endif
	if (packedScale != 0 && inRange) {
		float4 prev = sf.prevViewProj * float4(p, 1.0);
		float2 uvPrev = prev.xy / max(prev.w, 1e-4) * 0.5 + 0.5;
		float2 size = float2(sr.aoPrev.get_width(), sr.aoPrev.get_height());
		float2 live = round(size * float2(packedScale & 4095u, packedScale >> 12) / 4095.0 * 2.0) * 0.5;
		float2 q = clamp(uvPrev * live - 0.25, 0.5, ceil(live) - 0.5);
		constexpr sampler aoLinear(coord::pixel, filter::linear, address::clamp_to_edge);
		half2 ao = sr.aoPrev.sample(aoLinear, q).rg;
		bool same = all(abs(uvPrev - 0.5) <= 0.5) && abs(float(ao.g) - prev.w) < 0.03 * prev.w;
		// dimTint.z: the block light's share, 0..1, plus twice the contact shadow's strength in percent
		uint touch = uint(sl.dimTint.z) >> 1;
		if (same && touch != 0u) contact = mix(1.0h, sr.contactPrev.sample(aoLinear, q).r, half(touch) * 0.01h);
		if (same
#ifdef SHADE_SSGI
			&& sl.dimTint.y > 0.0 // SSGI alone: the AO pass runs for its masks, its visibility is not applied
#endif
			) {
			// A power curve preserves the gradient into a crease. The signed colour correction
			// and the torch it corrects must share exactly the same block-light attenuation.
			visibility = pow(saturate(ao.r), half(sl.dimTint.y));
			blockVisibility = mix(1.0h, visibility, half(sl.dimTint.z - float(touch << 1)));
		}
#ifdef SHADE_SSGI
		if (dhZ < 80.0) {
			half4 ssgiSample = sr.ssgiPrev.sample(aoLinear, q);
			if (all(abs(uvPrev - 0.5) <= 0.5) && abs(float(ao.g) - prev.w) < min(0.2, 0.025 * prev.w))
				bounceLight = ssgiSample;
		}
#endif
	}
	return {visibility, blockVisibility, contact
#ifdef SHADE_SSGI
		, bounceLight
#endif
	};
}
#endif

static inline half shadeSunGate(half sky, constant ShadeFrame &f) {
	return f.flags.z != 0 ? smoothstep(half(0.3), half(0.8), sky) : sky * sky * sky * sky;
}

// Light scattered back by accumulated snow at grazing angles and through it on the far side of a drift.
static __attribute__((noinline)) float3 shadeSnowGlow(half3 albedo, half3 n, half snow, half shadow, half sky,
                                                     constant ShadeFrame &f, float strength) {
	float nl = dot(float3(n), f.lightDirWorld.xyz);
	float wrap = saturate((nl + 0.35) / 1.35) - saturate(nl);
	float through = saturate(-nl);
	float3 sun = f.sunColor.xyz * float(shadow * shadeSunGate(sky, f));
	float3 cool = float3(0.40, 0.70, 1.00);
	float3 glow = sun * (0.55 * wrap) + sun * (0.45 * through) * mix(float3(1.0), cool, saturate(through * 1.5));
	glow += f.ambientSky.xyz * (0.25 * through * cool * float(shadeSkyCurve(sky)));
	return glow * (float(snow) * strength * float3(albedo));
}

// (fantasy) The rim needs the surface's own world position (the direction to the eye), so shadeLit2 takes it.
//
// p: camera-relative world position of the fragment. A caller with no position (the water's stand-in, the Nether/End) passes
// float3(0.0), and the rim is then skipped by its own guard.
static float3 shadeLit2(half3 albedo, half3 n, half sky, half block, half shadow, bool thin, bool foliage, constant ShadeFrame &f,
#ifdef MCOPT_GI
                        constant ShadeLook &L, float look2Near = 1.0, float3 p = float3(0.0), half weak = 0.0h, bool lichen = false,
                        half ember = 0.0h, thread float3 *replaceDiffuse = nullptr, bool traceBlock = false, thread half *caveFace = nullptr,
                        thread half3 *giAlbedo = nullptr) {
#else
                        constant ShadeLook &L, float look2Near = 1.0, float3 p = float3(0.0), half weak = 0.0h, bool lichen = false
#ifdef SHADE_AO
                        , half visibility = 1.0h, half blockVisibility = 1.0h
#ifdef SHADE_SSGI
                        , half4 bounceLight = half4(0.0h)
#endif
#endif
                        , half ember = 0.0h) {
#endif
	if (!shadeFeature(L, SHADE_FEATURE_LIGHT_V2)) return shadeLit(albedo, n, sky, block, shadow, thin, foliage, f);
	float3 Ld = f.lightDirWorld.xyz;
	half nl = half(dot(float3(n), Ld));
	half ndl = thin ? half(0.3) + half(0.5) * abs(nl)
		: foliage ? half(0.25) + half(0.75) * saturate(nl) + half(0.5 * L.user0.z) * saturate(-nl) // (1.1) user0.z: leaves' light through them
		: shadeSunShape(nl, L.fantasy.x); // (fantasy: a soft terminator; 0 = the same max(N.L, 0) as before)
	half gate = shadeSunGate(sky, f);
	half3 sun = half3(f.sunColor.xyz);
	half3 direct = sun * (ndl * shadow * gate);
	float2 axis = shadeSkyAxis(f);
	half towardSun = half(dot(float2(n.xz), axis)) * half(0.5) + half(0.5);
	half3 side = mix(half3(f.ambientAway.xyz), half3(f.ambientToward.xyz), towardSun);
	half3 ambient = n.y >= half(0.0) ? mix(side, half3(f.ambientSky.xyz), n.y) : mix(side, half3(f.ambientGround.xyz), -n.y);
	half g = shadeSkyCurve(sky);
	ambient *= g * (foliage ? half(1.0 + 0.35 * L.user0.z) : half(1.0)) * half3(L.ambientArt.rgb);
	if (L.fantasy.y > 0.0) ambient = shadeFantasyFill(ambient, L); // (fantasy: a violet-indigo twilight fill in the shade)
	// warm fill where the sun doesn't reach: what the sunlit ground and walls around bounce back
	half3 fill = sun * (half(L.ambientArt.w) * (half(1.0) - shadow * saturate(nl)) * g * g * gate) * half3(L.bounce.rgb);
	// block light: F(b) = 2.2 b^7 + 0.55 b^2.4 (normalized to 1 at b = 1), a little weaker in daylight
	// (2.0.1 opt) outdoor pixels with block == 0 skip pow(block, 2.4) + smoothstep completely (exact in FP16)
	half cave = shadeCaveSurface(sky, L);
	half3 torch = half3(0.0h);
	if (block > half(0.0)) {
		// (fantasy) shadeBlockCurve: with reach 0 it returns exactly the inlined F(b) below, so the other styles are unchanged
		half F = shadeBlockCurve(block, shadeIndoor(sky, f), L);
		half day = half(saturate(f.sunDirWorld.w * 4.0 + 0.2));
		torch = half3(f.ambientBlock.xyz) * F * (half(1.0) - half(0.25) * smoothstep(half(0.5), half(1.0), sky) * day);
		if (cave > 0.0h) {
			torch = half3(f.ambientBlock.xyz) * shadeCaveTorchTint(cave) * shadeCaveTorchCurve(block, F, cave);
		}
	}
	if (cave > 0.0h) torch = shadeCaveBlockResponse(torch, block, cave, weak, lichen, L);
	if (L.endFx.w > 0.0) torch = half3(shadeStormDynamic(float3(torch), L));
	half3 minimum = half(f.ambientBlock.w) * mix(half3(0.94h, 0.98h, 1.08h), half3(1.0h), g); // caves: subtle cool-neutral floor
	if (L.user3.x > 0.0) {
		// Use the surface's skylight, never the camera's: a bright garden seen through a doorway stays bright.
		// Open shade retains sky fill; enclosed surfaces lose more of the artistic ambient and bounce.
		half natural = half(min(L.user3.x, 1.0));
		ambient *= mix(half(1.0), mix(half(0.45), half(0.85), g), natural);
		fill *= mix(half(1.0), mix(half(0.35), half(0.65), g), natural);
		minimum *= mix(half(1.0), half(0.65), natural);
		if (L.user3.x > 1.0) {
			// Above the original Natural look, use another positive attenuation rather than extrapolate
			// the first blend through zero. Torch light and direct sun visibility remain intact.
			half extra = half(L.user3.x - 1.0);
			ambient *= mix(half(1.0), mix(half(0.65), half(0.90), g), extra);
			fill *= mix(half(1.0), mix(half(0.60), half(0.85), g), extra);
			minimum *= mix(half(1.0), half(0.75), extra);
		}
	}
	// A deeper diffuse floor with a small green bias in place of blue.
	if (cave > 0.0h) minimum *= mix(half3(1.0h), half3(0.58h, 0.56h, 0.30h), cave);
	if (SHADE_CAMERA_UNDERWATER(f)) { // the camera is under water: daylight arrives filtered by the water above
		direct *= half3(0.22h, 0.5h, 0.62h);
		ambient *= half3(0.35h, 0.62h, 0.8h);
		fill *= half3(0.3h, 0.55h, 0.7h);
	}
	half face = half(1.0) - half(0.06) * abs(n.x) * (half(1.0) - abs(n.y));
	if (L.look2a.y > 0.0 && !thin) face *= half(1.0 - L.look2a.y * look2Near * (1.0 - abs(float(n.y)))); // (1.2.9 look pass) side faces darker
#ifdef MCOPT_GI
	half giFaceBefore = face;
#endif
	if (!thin && !foliage && sky < 0.45h) {
		// Preserve 3D cardinal face separation in dark caves and unlit overhangs so walls/ceilings never flatten out.
		half darkFace = 1.0h - smoothstep(0.05h, 0.45h, sky);
		half3 an = abs(n);
		half card = (an.x * 0.68h + an.z * 0.82h + an.y * (n.y >= 0.0h ? 1.0h : 0.58h)) / max(an.x + an.y + an.z, 1e-3h);
		face *= mix(1.0h, card, darkFace * 0.85h);
	}
#ifdef MCOPT_GI
	// The GI resolve: this cave and overhang face darkening, which the traced light that replaces block light must follow.
	if (caveFace != nullptr) *caveFace = face / max(giFaceBefore, half(1e-3));
#endif
	if (cave > 0.0h && !thin && !foliage) {
		// Restore some of the cardinal contrast without swallowing the diffuse light on walls.
		half cardinal = shadeVanillaFace(n, SHADE_DIM_OVERWORLD);
		face = mix(face, cardinal * cardinal, 0.55h * cave);
	}
#ifdef MCOPT_GI
	// The GI resolve replaces the baked diffuse terms while retaining sun, held lights and the
	// cave floor. Capturing these here also respects the current Natural lighting and face grading.
	if (block <= half(0.0)) ember = half(0.0);
	half3 torchAlbedo = ember > half(0.0) ? shadeEmberAlbedo(albedo, ember) : albedo;
	if (replaceDiffuse != nullptr)
		*replaceDiffuse = ember > half(0.0) && traceBlock
			? float3(albedo) * float3((ambient + fill) * face) + float3(torchAlbedo) * float3(torch * face)
			: float3(albedo) * float3((ambient + fill + (traceBlock ? torch : half3(0.0h))) * face);
	// (mcopt.shade.light.ember) The path tracer multiplies its traced light (sky and placed light in one) by the receiver's albedo, so
	// the ember albedo enters there by the block light's share of what the trace replaces (lt5: PT meadow pools stayed at 59 degrees)
	if (giAlbedo != nullptr) {
		half3 all = ambient + fill + torch;
		half share = ember > half(0.0) && traceBlock ? shadeLumaH(torch) / max(shadeLumaH(all), half(1e-4)) : half(0.0);
		*giAlbedo = mix(albedo, torchAlbedo, saturate(share));
	}
#else
	if (block <= half(0.0)) ember = half(0.0);
	half3 torchAlbedo = ember > half(0.0) ? shadeEmberAlbedo(albedo, ember) : albedo;
#endif
#ifdef SHADE_AO
	torch *= blockVisibility;
	ambient *= visibility;
	fill *= visibility;
#endif
#ifdef SHADE_SSGI
	// Replace warm fill only for the cosine-weighted directions with known radiance.
	// Bound the diffuse feedback even at double strength. Misses retain their original fill.
	half gain = min(half(L.dimTint.x), 0.95h / max(bounceLight.a, 0.001h));
	fill = fill * (1.0h - min(1.0h, gain) * bounceLight.a) + gain * bounceLight.rgb;
#endif
	float3 lit;
	if (ember > half(0.0)) {
		lit = float3(albedo) * float3((direct + ambient + fill + minimum) * face) + float3(torchAlbedo) * float3(torch * face);
	} else {
		lit = float3(albedo) * float3((direct + ambient + fill + torch + minimum) * face);
	}
	// (1.2.9 look pass, Look2 sheen; ShadeLook.look2a.x, 0 = 1.2.8) plants and leaves against the sun: light scattered forward through
	// the thin blades, in the light's colour partly tinted by the plant's own hue (look2a.z: a yellow-green glow), plants x1, leaves x0.5
	if ((thin || foliage) && L.look2a.x > 0.0 && !SHADE_CAMERA_UNDERWATER(f))
		lit += float3(sun) * mix(float3(1.0), saturate(float3(albedo) / max(dot(float3(albedo), float3(0.2126, 0.7152, 0.0722)), 0.02)) , L.look2a.z)
			* (L.look2a.x * look2Near * float(shadow * gate) * (thin ? 1.0 : 0.5));
	// (fantasy) the iridescent rim. It is ADDITIVE: a rim is a light of its own, not a tint of the surface. It needs the
	// fragment's own position (p), for the direction to the eye. A caller with no position passes float3(0.0), and the rim
	// is then skipped (its direction would be degenerate).
	if (L.fantasyMagic.x > 0.0) {
		float3 pe = p - shadeEye(f.invViewProj); // from the eye: view bobbing moves it
		float pe2 = dot(pe, pe);
		if (pe2 > 1e-4) lit += shadeFantasyRim(n, pe, sky, sqrt(pe2), lit, L);
	}
	return lit;
}

// (1.2.8, issue #61) shadeLit2's sun term alone (the same terms: keep the two in step): what the caustics under water modulate.
static half3 shadeLit2Direct(half3 n, half sky, half shadow, bool thin, bool foliage, constant ShadeFrame &f, constant ShadeLook &L) {
	if (!shadeFeature(L, SHADE_FEATURE_LIGHT_V2)) return half3(0.0h);
	half nl = half(dot(float3(n), f.lightDirWorld.xyz));
	half ndl = thin ? half(0.3) + half(0.5) * abs(nl)
		: foliage ? half(0.25) + half(0.75) * saturate(nl) + half(0.5 * L.user0.z) * saturate(-nl)
		: shadeSunShape(nl, L.fantasy.x); // (fantasy: the same soft terminator as shadeLit2)
	half gate = shadeSunGate(sky, f);
	half3 direct = half3(f.sunColor.xyz) * (ndl * shadow * gate);
	if (SHADE_CAMERA_UNDERWATER(f)) direct *= half3(0.22h, 0.5h, 0.62h);
	return direct * (half(1.0) - half(0.06) * abs(n.x) * (half(1.0) - abs(n.y)));
}

// Caustic focusing (1 = none) at world xz x (wrapped, as water.metal's shadeWaterXZ) under kk = depth x wave strength: the sun's
// rays bent by the waves' curvature bunch together or spread apart; the light per area is the inverse Jacobian of the refraction
// mapping, 1 / |det(I + kk Hessian(h))|, on a set of short waves of its own (well spread directions, each warping the next:
// irregular cells, not a lattice). t: the water clock (ShadeFrame.sunPath.w). Shared by the bottom seen through the surface
// (water.metal shadeWaterCaustics) and, from 1.2.8, the bottom seen from under water (terrain_own.metal).
#define SHADE_CAUSTIC_COUNT 6
// (2.0.1 opt) precomputed caustic wave constants: xy = dir, z = k = 2pi/wl, w = omega (rounded to whole turns/4096s)
constant float4 SHADE_CAUSTIC_K[SHADE_CAUSTIC_COUNT] = {
	float4( 0.940,  0.342, 2.41660973, 2.67833043),
	float4(-0.276,  0.961, 2.99199300, 2.97900703),
	float4( 0.454, -0.891, 3.69599135, 3.31190018),
	float4(-0.866, -0.500, 4.58626664, 3.68928179),
	float4( 0.643,  0.766, 5.66052730, 4.09887836),
	float4(-0.985,  0.174, 7.05975876, 4.57597128),
};
// x = a * k * k, y = a * 14.0, z = phase
constant float3 SHADE_CAUSTIC_A[SHADE_CAUSTIC_COUNT] = {
	float3(0.10512004, 0.2520, 0.0),
	float3(0.13428033, 0.2100, 1.9),
	float3(0.16392423, 0.1680, 3.8),
	float3(0.19982147, 0.1330, 5.7),
	float3(0.24031177, 0.1050, 7.6),
	float3(0.29904116, 0.0840, 9.5),
};

static float shadeCausticFocus(float2 x, float t, float kk) {
	half3 hs = 0.0h; // Hessian: xx, zz, xz
	for (int i = 0; i < SHADE_CAUSTIC_COUNT; i++) {
		float4 w = SHADE_CAUSTIC_K[i];
		float3 a = SHADE_CAUSTIC_A[i];
		float th = w.z * dot(w.xy, x) + w.w * t + a.z;
		float c;
		float s = sincos(th, c);
		half e = exp2(half(s - 1.0) * 1.442695h);
		half q = half(a.x) * half(c * c - s) * e;
		half2 wd = half2(w.xy);
		hs += q * half3(wd.x * wd.x, wd.y * wd.y, wd.x * wd.y);
		x -= w.xy * (c * float(e) * a.y); // strong mutual warping: irregular cells
	}
	float det = (1.0 + kk * float(hs.x)) * (1.0 + kk * float(hs.y)) - kk * kk * float(hs.z) * float(hs.z);
	return min(1.0 / max(abs(det), 0.18), 4.0);
}
#ifdef MCOPT_GI
// (mcopt.shade.ptgi.test.caustics) The mean of shadeCausticFocus over the bottom and the water clock at kk, in steps of
// 0.25 from 0 to 10 (a Monte Carlo of four million points each; the GI_CAUSTICS_ONLY fixture measures it on the GPU):
// the focus over it keeps the light's mean, as focusing only moves light. The 0.8 the caustics multiply by is its value
// near kk 1.9; shallower water averaged darker, deeper brighter.
constant float SHADE_CAUSTIC_MEAN[41] = {
	1.0000, 1.0027, 1.0116, 1.0278, 1.0536, 1.0924, 1.1453, 1.2101, 1.2817, 1.3544, 1.4237, 1.4868, 1.5427, 1.5909,
	1.6281, 1.6535, 1.6671, 1.6710, 1.6668, 1.6553, 1.6374, 1.6140, 1.5858, 1.5547, 1.5224, 1.4903, 1.4588, 1.4280,
	1.3980, 1.3686, 1.3401, 1.3124, 1.2856, 1.2597, 1.2347, 1.2106, 1.1874, 1.1650, 1.1433, 1.1222, 1.1016};
static inline float shadeCausticMean(float kk) {
	float x = clamp(kk * 4.0, 0.0, 40.0);
	int i = min(int(x), 39);
	return mix(SHADE_CAUSTIC_MEAN[i], SHADE_CAUSTIC_MEAN[i + 1], x - float(i));
}
#endif

// (1.2.8, Gael at 1080p: "caustics only show from under water") How the caustics thin out with the pixel's footprint (blocks per
// pixel): their bright lines (~0.15 block) under ~2 pixels would alias, so first the focus softens (x: the scale of kk, broader and
// dimmer cells, as the pattern blurred), and only much further it fades (y). 1.2.7 faded them out at 0.04-0.12 blocks a pixel: at
// 1080p from ~8 blocks, so from above the water they hardly showed.
static inline float2 shadeCausticLod(float footprint) {
	return float2(1.0 - 0.7 * smoothstep(0.04, 0.16, footprint), 1.0 - smoothstep(0.16, 0.32, footprint));
}

// (1.2.8) The head of water.metal's ShadeWaterParams (fragment buffer 23 on every shaded encoder while the water module runs,
// mcwater.m mc_water_bind), for stages built without the water module: state.y the water surface above the eye (camera-relative,
// under water), state.z wetness, tune.x wave strength, tune.w caustics strength.
struct ShadeWaterHead {
	float4 still, flow, state, tune;
};

// ---- PCSS-lite shadows (E08) ---------------------------------------------------------------------------------------------
// Near cascade: blocker search (2 gathers = 8 depths within the sun's angular radius scaled to 16 blocks), penumbra from the
// mean blocker distance, a Vogel disc of hardware 2x2 PCF taps rotated per pixel (interleaved gradient noise), and contact
// sharpening so tiny penumbrae stay crisp. The far cascade keeps M1's 4-tap tent. Same cascade choice, blend band and receiver
// offsets as M1 (shadeShadow); past the far cascade, sky light stands in for the map.
constant float2 SHADE_VOGEL[16] = {
	float2(0.1768, 0.0000), float2(-0.2263, 0.2072), float2(0.0388, -0.3934), float2(0.2990, 0.3399),
	float2(-0.5175, -0.0889), float2(0.4563, -0.3366), float2(-0.1529, 0.5996), float2(-0.3555, -0.5671),
	float2(0.6847, 0.2108), float2(-0.6649, 0.3468), float2(0.2700, -0.7279), float2(0.3346, 0.7428),
	float2(-0.7958, -0.2903), float2(0.8215, -0.3082), float2(-0.3472, 0.8343), float2(-0.2857, -0.9108)};

// 8 taps of a Vogel disc (golden angle, r = sqrt((i + 0.5) / 8)), each a hardware 2x2 PCF
constant float2 SHADE_VOGEL8[8] = {
	float2(0.2500, 0.0000), float2(-0.3201, 0.2931), float2(0.0549, -0.5564), float2(0.4228, 0.4807),
	float2(-0.7319, -0.1257), float2(0.6453, -0.4760), float2(-0.2162, 0.8480), float2(-0.5028, -0.8020)};
#define SHADE_PCSS_TAPS 8

// (eclipse light) Crescent shadows. A gap in the leaves is a pinhole: it throws an image of the sun on the ground, and in a partial
// eclipse that image is the sun's crescent. The taps of the soft shadow are points on the sun's disc, so while the moon covers part
// of it they must sample the uncovered part only: every tap the moon covers moves to the moon's limb (the crescent's inner edge),
// which keeps all 8 taps on the crescent. Dapples under a canopy then come out as crescents, and edges sharpen across the crescent.
// shadeCrescent: xy the moon's centre over the sun's, in sun radii, on the map's axes (uv: x right, y down), z the moon's radius
// over the sun's; z = 0 when there is nothing to do (horizon[5].w: no solar eclipse now, or the option off; no sun light, or the sun fully covered).
static inline float3 shadeCrescent(constant ShadeFrame &f, constant ShadeLook &L) {
	float rs = L.sunGeom.y, rm = L.sunGeom.z;
	if (f.horizon[5].w < 0.5 || f.lightDirWorld.w < 0.5 || L.user5.x > 0.0 || floor(L.celestial[3].z + 0.5) < 1.5 || rs < 1e-5 || rm < 1e-5) return float3(0.0);
	float3 sd = f.sunDirWorld.xyz, md = f.moonDirWorld.xyz;
	float cs = dot(md, sd);
	if (cs <= cos(rs + rm) || acos(clamp(cs, -1.0, 1.0)) <= rm - rs) return float3(0.0);
	float3 d = (md - sd * cs) / rs;
	constant float4x4 &M = f.shadowViewProj[0];
	float3 ax = normalize(float3(M[0][0], M[1][0], M[2][0])), ay = normalize(float3(M[0][1], M[1][1], M[2][1]));
	return float3(dot(d, ax), -dot(d, ay), rm / rs);
}
static inline float2 shadeCrescentTap(float2 u, float3 cr) {
	float2 d = u - cr.xy;
	float len = length(d);
	if (len < cr.z) u = cr.xy + d / max(len, 1e-4) * cr.z;
	float l = length(u);
	return l > 1.0 ? u / l : u;
}
// The crescent's images are a few texels wide at the sun's real size, so the filter is widened to show them (tune by eye).
#define SHADE_CRESCENT_BOOST 3.0
#define SHADE_PCSS_FAR 40.0 // blocks: PCSS within, M1's tent beyond

#ifndef SHADE_OWN_TRANSLUCENT
// At grazing incidence a circular kernel in the map reaches 1 / lightY times farther along
// the ground than across it. Project a ground disc into the map instead: shorten only its
// component along projected world up (texture v runs down). Both gathers and every PCF tap
// use this basis. No change to the centre, reference depth, or bias at a block's foot.
static inline float2x2 shadeGroundPcss(float2x2 disc, float2 clipUp, float lightY) {
	float2 axis = normalize(clipUp * float2(1.0, -1.0));
	float squash = (1.0 - lightY) * (1.0 - smoothstep(0.16, 0.25, lightY));
	float2 along = axis * disc;
	return disc - float2x2(axis * along.x, axis * along.y) * squash;
}
#endif

static half shadeShadow2(depth2d_array<float> map, sampler cmp, constant ShadeFrame &f, constant ShadeLook &L, float3 p, half3 n, bool thin,
	bool foliage, float2 pixel, half sky SHADE_PIXEL_PARAM) {
	if (f.flags.z == 0 || shadeDev(f, SHADE_DEV_NO_SHADOW)) return half(1.0);
#ifdef SHADE_SHADOW_PIXEL
	if (pixelLocked) {
		float outside = shadeFeature(L, SHADE_FEATURE_PCSS) ? float(smoothstep(half(0.75), half(0.95), sky)) : 1.0;
		return shadeShadow(map, cmp, f, p, n, thin, true, outside);
	}
#endif
	if (!shadeFeature(L, SHADE_FEATURE_PCSS)) return shadeShadow(map, cmp, f, p, n, thin);
	float3 Ld = f.lightDirWorld.xyz;
	float nl = thin ? 1.0 : dot(float3(n), Ld);
	if (nl <= 0.0) return half(1.0);
	float tanT = clamp(sqrt(max(1.0 - nl * nl, 0.0)) / max(nl, 0.05), 0.0, 3.0);
	float3 dir = thin ? Ld * 1.5 : float3(n) * 1.15 + Ld * (0.4 + 0.35 * tanT);
	float texelUv = f.shadowParams.x;
	// near cascade
	float4 c = f.shadowViewProj[0] * float4(p + dir * f.cascadeSplits.z, 1.0);
	float m0 = max(abs(c.x), abs(c.y));
	if (c.z <= 0.0 || c.z >= 1.0) m0 = 2.0;
	float nearVis = 1.0;
	float p2 = dot(p, p);
	if (m0 < 1.0 && p2 > SHADE_PCSS_FAR * SHADE_PCSS_FAR) {
		// (2.0.1 opt) reuse already-projected c instead of re-multiplying shadowViewProj[0]
		float2 uv = shadeShadowUV(c.xyz);
		float h = 0.75 * texelUv;
		nearVis = (map.sample_compare(cmp, uv + float2(-h, -h), 0u, c.z) + map.sample_compare(cmp, uv + float2(h, -h), 0u, c.z)
			+ map.sample_compare(cmp, uv + float2(-h, h), 0u, c.z) + map.sample_compare(cmp, uv + float2(h, h), 0u, c.z)) * 0.25;
		if (m0 < 0.85) return half(nearVis);
	} else if (m0 < 1.0) {
		float2 uv = shadeShadowUV(c.xyz);
		float blocksPerTexel = f.cascadeSplits.z;
		float zBlocks = 1.0 / max(length(float3(f.shadowViewProj[0][0][2], f.shadowViewProj[0][1][2], f.shadowViewProj[0][2][2])), 1e-6);
		float tanSun = tan(L.user0.x * 1.6) * (foliage ? 1.5 : 1.0); // (1.1) user0.x: the sun's radius for the penumbra (user.shadowSoftness), not the disc's
		float searchTex = clamp(tanSun * 16.0 / blocksPerTexel, 1.5, 6.0);
		float3 cr = shadeCrescent(f, L); // (eclipse light) crescent taps, z 0 = off
#ifdef SHADE_PCSS_TAA
		float rot = shadeNoise(pixel, f.flags2.x) * 6.2831853;
#else
		float rot = shadeNoise(pixel, 0) * 6.2831853;
#endif
		float csX, csY = sincos(rot, csX);
		float2x2 R = float2x2(csX, csY, -csY, csX);
#ifndef SHADE_OWN_TRANSLUCENT
		if (!thin && !foliage && n.y == 1.0h && Ld.y < 0.25)
			R = shadeGroundPcss(R, f.shadowViewProj[0][1].xy, Ld.y);
#endif
		constexpr sampler pt(filter::nearest, address::clamp_to_edge);
		float2 o = R * float2(0.7, 0.25) * searchTex * texelUv;
		float4 d0 = map.gather(pt, uv + o, 0u);
		float4 d1 = map.gather(pt, uv - o, 0u);
		float4 b0 = select(float4(0.0), float4(1.0), d0 > c.z), b1 = select(float4(0.0), float4(1.0), d1 > c.z);
		float count = dot(b0 + b1, float4(1.0));
		if (count > 0.0) {
			float zb = (dot(d0, b0) + dot(d1, b1)) / count;
			float minTex = min(L.look2b.w / blocksPerTexel, searchTex);
			float wTex = clamp((zb - c.z) * zBlocks * tanSun / blocksPerTexel, max(0.6, minTex), searchTex);
			float k = clamp(2.0 / wTex, 1.0, 3.0);
			// (2.0.1 opt) smooth wTex & k toward M1's tent in the 34..40 block band instead of running a duplicate 4-tap tent + matmul
			if (p2 > (SHADE_PCSS_FAR - 6.0) * (SHADE_PCSS_FAR - 6.0)) {
				float tentT = smoothstep(SHADE_PCSS_FAR - 6.0, SHADE_PCSS_FAR, sqrt(p2));
				wTex = mix(wTex, 0.75, tentT);
				k = mix(k, 1.0, tentT);
			}
			float wt = wTex * texelUv * (cr.z > 0.0 ? SHADE_CRESCENT_BOOST : 1.0);
#define SHADE_TAP(i) ((cr.z > 0.0 ? shadeCrescentTap(R * SHADE_VOGEL8[i], cr) : R * SHADE_VOGEL8[i]) * wt)
			// (2.0.1 opt) deep-shadow early-out: when all 8 blocker depths are occluded, probe 3 spread disc taps first; if all 3 are 0, skip the remaining 5
			float s = map.sample_compare(cmp, uv + SHADE_TAP(0), 0u, c.z)
				+ map.sample_compare(cmp, uv + SHADE_TAP(4), 0u, c.z)
				+ map.sample_compare(cmp, uv + SHADE_TAP(6), 0u, c.z);
			if (count >= 8.0 && s <= 0.0) {
				nearVis = 0.0;
			} else {
				s += map.sample_compare(cmp, uv + SHADE_TAP(1), 0u, c.z)
					+ map.sample_compare(cmp, uv + SHADE_TAP(2), 0u, c.z)
					+ map.sample_compare(cmp, uv + SHADE_TAP(3), 0u, c.z)
					+ map.sample_compare(cmp, uv + SHADE_TAP(5), 0u, c.z)
					+ map.sample_compare(cmp, uv + SHADE_TAP(7), 0u, c.z);
				s *= 1.0 / float(SHADE_PCSS_TAPS);
				nearVis = saturate((s - 0.5) * k + 0.5);
			}
#undef SHADE_TAP
		} else {
			nearVis = map.sample_compare(cmp, uv, 0u, c.z); // nothing nearer the light around: lit, unless right at an edge
		}
		if (m0 < 0.85) return half(nearVis);
	}
	float m1;
	float far = shadeShadowCascade(map, cmp, 1u, f.shadowViewProj[1], p, dir * f.cascadeSplits.w, texelUv, 0.5, m1);
	// past the far cascade: sky light says whether it's open (no pop to fully lit)
	far = mix(far, float(smoothstep(half(0.75), half(0.95), sky)), smoothstep(0.85, 1.0, m1));
	return half(m0 >= 1.0 ? far : mix(nearVis, far, smoothstep(0.85, 1.0, m0)));
}

// ---- height haze, mist and border fog (E06) ------------------------------------------------------------------------------
// Optical depth (in blocks at density 1) of a layer with density exp(-max(y - y0, 0) / H) along a ray from absolute height yc,
// unit direction y component dy, length t: closed form, split where the ray crosses the base (full density below it).
static inline float shadeLayerDepth(float yc, float dy, float t, float y0, float H) {
	float y1 = yc + dy * t;
	float lo = min(yc, y1), hi = max(yc, y1);
	if (hi <= y0) return t;
	float invH2 = -1.44269504 / H;
	float span = hi - lo;
	if (span < 1e-3 * max(t, 1.0)) return t * exp2(max(0.5 * (yc + y1) - y0, 0.0) * invH2);
	float below = max(y0 - lo, 0.0);
	float a = max(lo, y0);
	float above = H * (exp2((a - y0) * invH2) - exp2((hi - y0) * invH2));
	return (below + above) * (t / span);
}

// A descending ray crosses denser air and reads the horizon of the outdoor LUT for its aerial blend.
static inline float shadeCaveDown(float dy, constant ShadeLook &L) {
	return L.dt.z > 0.0 ? L.dt.z * smoothstep(0.15, 0.65, -dy) : 0.0;
}

static inline float shadeCaveHazeDensity(float dy, float distance, constant ShadeLook &L) {
	// Keep local cave fill. The extra cut is for long rays through the low mist and haze.
	return 1.0 - 0.35 * shadeCaveDown(dy, L) * smoothstep(24.0, 96.0, distance);
}

// Reduce outdoor sky blending throughout an enclosed view, with a stronger reduction down a shaft.
static inline float shadeCaveAerialScale(float dy, constant ShadeLook &L) {
	return 1.0 - 0.75 * L.dt.z - 0.25 * shadeCaveDown(dy, L);
}

// The aerial blend's raw share before its threshold (the cloud weights near the border read it too).
static inline float shadeAerialAp(float d, float dy, constant ShadeFrame &f, constant ShadeLook &L) {
	float ap = (1.0 - exp(-d * f.fogSky.z)) * f.fogSky.w * (1.0 - f.fogColor.a);
	if (shadeAirSmooth(L)) ap *= shadeAirSky(L);
	if (L.dt.z > 0.0) ap *= shadeCaveAerialScale(dy, L);
	return ap;
}

static inline float shadeAerialMixOf(float ap, constant ShadeLook &L) {
	return shadeAirSmooth(L) ? ap * 0.6 * smoothstep(0.002, 0.004, ap) : (ap > 0.002 ? ap * 0.6 : 0.0);
}

static inline float shadeAerialMix(float d, float dy, constant ShadeFrame &f, constant ShadeLook &L) {
	return shadeAerialMixOf(shadeAerialAp(d, dy, f, L), L);
}

// Transmittance of the local haze + mist between the camera and camera-relative p (for fog glow and the VL module).
static inline float3 shadeHazeTransmittance(float3 p, constant ShadeFrame &f, constant ShadeLook &L) {
	float t = length(p);
	float dy = p.y / max(t, 1e-4);
	float yc = f.cameraBlock.y + f.cameraFract.y;
	float dR = shadeLayerDepth(yc, dy, t, L.fogMisc.x, L.fogR.w);
	float dM = shadeLayerDepth(yc, dy, t, L.fogM.z, L.fogM.y);
	float3 tau = L.fogR.rgb * dR + L.fogM.x * dM;
	if (L.dt.z > 0.0) tau *= shadeCaveHazeDensity(dy, t, L);
	return exp(-tau);
}

// Light scattered toward the camera by the haze (Rayleigh-like, bluish) and the mist (Mie, forward-scattering) between the
// camera and p, and their transmittance: sun (or moon) through the phase function, sky light isotropically, a cheap multiple
// scattering boost, and the evening glow around sunset. sunVis scales the sun term (the VL module owns the shadowed part).
// (FT2.7) shadeHazeInscatterFrom: the same over a segment p that starts yc (absolute height) instead of at the camera.
// (FT2.12) Ssun: the sun's (or moon's) part of what it returns, the glow the VL air mode's shadows may take back out (shade_post.metal)
// (night horizon) mcopt.shade.nightHorizon: at night the far land fades toward a darker air than the sky behind it (the aerial
// blend and the air layer's Rayleigh in-scatter), so distant hills stand as silhouettes against the horizon, as in a night
// photograph. The border fog is left alone (it hides the world's edge). 1 with the key off, by day and in rain.
static inline float shadeNightLand(constant ShadeFrame &f) {
	return 1.0 - f.horizon[1].w; // (ShadeFrame.java: the darkening, worked out once a frame)
}
static float3 shadeHazeInscatterFrom(float3 p, float yc, constant ShadeFrame &f, constant ShadeLook &L, float sunVis, thread float3 &T,
                                     thread float3 &Ssun) {
	float t = length(p);
	float3 v = p / max(t, 1e-4);
	float dR = shadeLayerDepth(yc, v.y, t, L.fogMisc.x, L.fogR.w);
	float dM = shadeLayerDepth(yc, v.y, t, L.fogM.z, L.fogM.y);
	float3 tauR = L.fogR.rgb * dR;
	float tauM = L.fogM.x * dM;
	if (L.dt.z > 0.0) {
		float density = shadeCaveHazeDensity(v.y, t, L);
		tauR *= density;
		tauM *= density;
	}
	float3 tau = tauR + tauM;
	T = exp(-tau);
	float nu = dot(v, f.lightDirWorld.xyz);
	float phR = 0.0596831 * (1.0 + nu * nu);
#ifndef SHADE_HAZE_MIE_G
#define SHADE_HAZE_MIE_G 0.76
#endif
	// (FT1.3: 0.5 by default, mcopt.shade.hazeMieG: toward a low sun 0.76 washed far terrain out to cream white, Gael)
	float phM = 0.8 * shadeHG(nu, SHADE_HAZE_MIE_G) + 0.2 * shadeHG(nu, -0.2);
	float airSun = shadeAirSun(L);
	float3 E = f.sunColor.rgb * (3.14159265 * sunVis * airSun); // irradiance from the light (sunColor is light / pi); FT2.10: none in caves
	float3 sky = f.ambientSky.rgb * (0.9 * shadeAirSky(L)); // mean sky radiance (ambientSky ~ irradiance / pi); FT2.9: none in caves
	float glow = 1.0 + L.fogMisc.w; // (ShadeLook: strength x exp(-((sun elevation in degrees + 1) / 2.5)^2), once per frame)
	float aM = L.fogM.w;
	float3 sR = (E * phR + sky) * (1.0 / (1.0 - 0.5));
	// (1.2.9, mcopt.shade.mistSun, ShadeLook.user4.w; 1 = before) the mist's sunlit part times a multiple-scattering gain: Photon's
	// air fog sums four octaves of the sun's scattering (1 + 1/2 + 1/4 + 1/8 = 1.875), so its low-sun mist is warm and sun-coloured,
	// where ours was mostly the sky's blue-grey ambient. Adapted from Photon Shaders by Benjamin Stott ("sixthsurge"), MIT License,
	// commit 26c2906e (LICENSES/MIT-Photon.txt): include/fog/air_fog_vl.glsl (the multiple scattering loop's total)
	float msGain = L.user4.w > 0.0 ? L.user4.w : 1.0;
	float3 sM = (E * phM * glow * msGain + sky) * aM / (1.0 - 0.5 * aM);
	float3 w = (1.0 - T) / max(tau, 1e-6);
	Ssun = w * E * (tauR * (phR * 2.0 * shadeNightLand(f)) + tauM * (phM * glow * msGain * aM / (1.0 - 0.5 * aM)));
	// (FT2.10) what the cave air scatters instead: neutral grey at a share of the minimum cave light (L.eye.x, BSL's "minimum light
	// x 0.5" fog colour, Photon's faint dark cave fog), so far walls fade into the cave's darkness, never into a tint
	float cave = (1.0 - airSun) * L.eye.x * f.ambientBlock.w;
	float3 inscatter = w * (tauR * sR * shadeNightLand(f) + tauM * sM) + (1.0 - T) * cave;
	return inscatter;
}
static float3 shadeHazeInscatterFrom(float3 p, float yc, constant ShadeFrame &f, constant ShadeLook &L, float sunVis, thread float3 &T) {
	float3 Ssun;
	return shadeHazeInscatterFrom(p, yc, f, L, sunVis, T, Ssun);
}
static float3 shadeHazeInscatter(float3 p, constant ShadeFrame &f, constant ShadeLook &L, float sunVis, thread float3 &T) {
	return shadeHazeInscatterFrom(p, f.cameraBlock.y + f.cameraFract.y, f, L, sunVis, T);
}
static float3 shadeHazeInscatter(float3 p, constant ShadeFrame &f, constant ShadeLook &L, float sunVis, thread float3 &T, thread float3 &Ssun) {
	return shadeHazeInscatterFrom(p, f.cameraBlock.y + f.cameraFract.y, f, L, sunVis, T, Ssun);
}

// (fantasy style, magic; Fantasy.magic("mistGlow"), ShadeLook.fantasyMagic.y) The glowing mist: the low mist layer carries a
// faint violet light of its own, so the air of a valley at dawn reads as lit rather than grey.
//
// It is a term of its OWN, added once per pixel by the final pass to the air between the camera and the surface
// (shade_post.metal shadeFinalScene). The first version of this effect ran inside shadeHazeInscatterFrom above, which
// every lit surface's own haze calls: there it added its light to the haze of every surface in the world and tinted the
// whole scene blue. Here it can only ever touch the pixel being drawn, and only as light.
//
// Bounded in distance, faded out by 80 blocks: an emissive medium's glow grows with the mist along the ray, so left
// unbounded it would lay a violet sheet over the far field (the same failure the rim had before its distance gate).
// The near band is also where the player stands, which is the effect wanted: mist around the body, not over the horizon.
static inline float3 shadeFantasyMistGlow(float3 p, constant ShadeFrame &f, constant ShadeLook &L) {
	float strength = L.fantasyMagic.y;
	if (strength <= 0.0) return float3(0.0);
	float t = length(p);
	if (t < 1e-3) return float3(0.0);
	float3 v = p / max(t, 1e-4);
	float yc = f.cameraBlock.y + f.cameraFract.y;
	// The mist's optical depth along this ray, in the fog's own closed form (L.fogM: x sigma, y scale height, z base y):
	// the glow exists only where the mist is, so it gathers in the low ground the layer sits on and vanishes above it.
	float dM = shadeLayerDepth(yc, v.y, t, L.fogM.z, L.fogM.y);
	// Saturating in the optical depth: a thin veil glows more per unit than a dense wall right in front of the eye.
	// x12 lifts the layer's (deliberately low) density into a visible band; the strength knob scales the rest.
	float mist = 1.0 - exp(-L.fogM.x * dM * 12.0);
	float near = 1.0 - smoothstep(24.0, 80.0, t);
	// a violet-white, the fantasy shade: it must read as light IN the air, never as a filter over the image
	return float3(0.52, 0.66, 1.05) * (strength * mist * near * 0.15);
}

// (fantasy style, magic; Fantasy.magic("motes")) The blue motes now live in the FOG MARCH (fog.metal fogMoteGlow): they are
// points of light inside the medium, found by the same march that integrates it, so the fog in front of a mote dims it, the
// fog around it scatters its light, and the bloom chain picks up the bright ones with the rest of the scene. The version
// this replaces marched the view ray here, in the final pass, and added the result to the already tone-mapped pixel: it could
// not be occluded by a bank, did not feed the bloom, and kept a hard-coded copy of the fog's weather map, frequency and
// coverage. Nothing of it is left here, and the shader is the smaller for it.

// Air fog for lit surfaces (pre-exposure radiance): M1's aerial blend into the sky behind (sky-view LUT), then the local
// haze and mist, then a chunk-shaped border fog into the sky's horizon (vanilla render distance only: when another mod
// moves vanilla's fog away, e.g. Distant Horizons, fogMisc.z is 0 and M1's vanilla fog distance stays). vanillaFog: M1's
// fog amount (environmental and render distance and the chunk fade-in); chunkFade: 1 - the chunk's fade-in alone.
// M3: R (ShadeResources, may be nullptr): the sky behind includes the volumetric clouds there (distant terrain melts into the
// cloudy sky the sky pass drew, not into a clear one).
static float3 shadeFogAir2(float3 radiance, float3 p, float vanillaFog, float chunkFade, texture2d<half> lut, sampler s,
#ifdef MCOPT_GI
                           constant ShadeFrame &f, constant ShadeLook &L, constant ShadeResources *R = nullptr, bool leanFog = false,
                           thread float *hdrTransmission = nullptr) {
	if (!shadeFeature(L, SHADE_FEATURE_HAZE)) {
		float scale = L.dt.z > 0.0 ? shadeCaveAerialScale(p.y / max(length(p), 1e-4), L) : 1.0;
		return shadeFogAir(radiance, p, vanillaFog, lut, s, f, scale, hdrTransmission);
	}
#else
                           constant ShadeFrame &f, constant ShadeLook &L, constant ShadeResources *R = nullptr, bool leanFog = false) {
	if (!shadeFeature(L, SHADE_FEATURE_HAZE)) {
		float scale = L.dt.z > 0.0 ? shadeCaveAerialScale(p.y / max(length(p), 1e-4), L) : 1.0;
		return shadeFogAir(radiance, p, vanillaFog, lut, s, f, scale);
	}
#endif
	float d = length(p);
	float3 v = p / max(d, 1e-4);
	// (issue #184) The border fog fades the land into the sky the sky pass draws behind it: below the horizon shadeSkyLookup
	// darkens the horizon row with depth. Into the horizon row itself (before 2026-12; mcopt.shade.fogHorizonClamp=true, the
	// SHADE_FEATURE_FOG_HORIZON_CLAMP bit), land seen from above took the brighter horizon: hills at the render distance's
	// edge stood as pale ghosts against the darker sky round them, most of all without Distant Horizons. The aerial blend
	// keeps the horizon row: its colour is the air's own light, the path's length is in apMix. Only the clear sky's share is
	// darkened: clouds composited over it (seen from above them) keep their own light, as the sky pass draws them
	float edgeBelow = shadeFeature(L, SHADE_FEATURE_FOG_HORIZON_CLAMP) ? 1.0 : shadeSkyBelow(v.y);
	bool air = f.fogColor.a < 0.5;
	bool smoothAir = shadeAirSmooth(L);
	float ap = shadeAerialAp(d, v.y, f, L);
	float apMix = shadeAerialMixOf(ap, L);
	if (shadeCloudDev(L, SHADE_CLOUD_DEV_NO_AP)) apMix = 0.0;
#ifdef MCOPT_GI
	if (hdrTransmission != nullptr) *hdrTransmission = 1.0 - apMix;
#endif
	// (2.0.1 opt) SO_LEAN units are guaranteed inside the border-fog start and faded in (edge == 0): compile out L4 norm + all cloud lookups!
	if (leanFog) {
		if (apMix > 0.0) {
			float3 skyBehind = shadeSkyLookup(float3(v.x, max(v.y, 0.0), v.z), lut, s, f);
			radiance = mix(radiance, skyBehind * shadeNightLand(f), apMix);
		}
#ifndef MCOPT_HDR
		if (air && (smoothAir || d > 2.0)) {
			float3 T;
			float3 S = shadeHazeInscatter(p, f, L, 1.0, T);
			radiance = radiance * T + S;
		}
#endif
		return radiance;
	}
	float3 skyBehind = float3(0.0), clearSky = float3(0.0);
	float skyT = 1.0; // how much of clearSky the clouds' composite left in skyBehind
	// the border fog's amount (applied last, below): computed first, the clouds' lookup needs it
	float edge = 0.0;
	if (air) {
		if (L.fogMisc.z > 0.0) { // border fog: l4 norm on xz (square like the loaded chunks), into the horizon sky
			float2 q = p.xz * p.xz;
			float l4 = sqrt(sqrt(dot(q, q)));
			float Rb = L.fogMisc.z;
			edge = max(smoothstep(L.fogMisc.y * Rb, Rb, l4), chunkFade);
		} else {
			edge = vanillaFog;
		}
	}
	bool needSky = apMix > 0.0 || (air && L.fogMisc.z > 0.0 && edge > 0.002);
	if (needSky) {
		float3 vs = float3(v.x, max(v.y, 0.0), v.z);
		clearSky = shadeSkyLookup(vs, lut, s, f);
		skyBehind = clearSky;
		if (R != nullptr && L.clouds0.w > 0.5) {
			float wc = v.y >= 0.0 ? 1.0 : smoothstep(0.0, 24.0, L.clouds0.x);
			if (!shadeCloudDev(L, SHADE_CLOUD_DEV_OLD_FOG)) {
				if (shadeCloudDev(L, SHADE_CLOUD_DEV_EARLY_FOG)) {
					wc *= smoothstep(0.015, 0.035, max(ap * 0.6, edge));
				} else if (edge > 0.002 || L.user4.z <= 1.5) {
					float late = saturate(edge * 3.333333 - 2.333333);
					float lateW;
					if (L.user4.z > 1.5) {
						float3 ld = f.lightDirWorld.xyz;
						lateW = (1.0 - smoothstep(0.26, 0.5, ld.y)) *
							smoothstep(-0.2, 0.5, dot(v.xz, ld.xz) * rsqrt(max(dot(v.xz, v.xz) * dot(ld.xz, ld.xz), 1e-8)));
					} else {
						lateW = L.user4.z > 0.5 ? 0.0 : 1.0;
					}
					float earlyW = L.user4.z > 1.5 ? smoothstep(0.002, 0.03, edge) : smoothstep(0.015, 0.035, max(ap * 0.6, edge));
					wc *= mix(earlyW, late * late, lateW);
				} else {
					wc = 0.0;
				}
			}
			if (shadeCloudDev(L, SHADE_CLOUD_DEV_NO_FOG)) wc = 0.0;
			if (wc > 0.0) {
				// Offset screen samples project copies of sharp clouds onto foreground terrain.
				// Where the dome is unavailable, blend from clear sky at the fog border.
				float sharp = L.user4.z > 2.5 ? smoothstep(0.75, 1.0, edge) : 1.0;
				bool useDome = L.clouds1.x > 0.5 && v.y > 0.03;
				if (sharp > 0.0 || useDome) {
					float4 cl;
					if (sharp == 0.0 && useDome) {
						cl = shadeCloudsDome(v, L, R->cloudDome);
					} else {
						cl = shadeCloudsScreen(v, L, R->cloudScreen);
						if (sharp < 1.0) {
							if (useDome) cl = mix(shadeCloudsDome(v, L, R->cloudDome), cl, sharp);
							else cl = mix(float4(0.0, 0.0, 0.0, 1.0), cl, sharp);
						}
					}
					skyT = mix(1.0, cl.a, wc);
					skyBehind = skyBehind * skyT + cl.rgb * wc;
				}
			}
		}
	}
	if (apMix > 0.0) radiance = mix(radiance, skyBehind * shadeNightLand(f), apMix);
#ifndef MCOPT_HDR
	// (in the HDR target the final pass applies the haze once per pixel, from depth: no cost per overdrawn fragment)
	if (air && (smoothAir || d > 2.0)) {
		float3 T;
		float3 S = shadeHazeInscatter(p, f, L, 1.0, T);
		radiance = radiance * T + S;
	}
#endif
#ifdef MCOPT_GI
	if (air && edge > 0.002) {
		radiance = mix(radiance, needSky ? skyBehind - clearSky * (skyT * (1.0 - edgeBelow)) : shadeSkyLookup(float3(v.x, max(v.y, 0.0), v.z), lut, s, f) * edgeBelow, edge);
		if (hdrTransmission != nullptr) *hdrTransmission *= 1.0 - edge;
	}
#else
	if (air && edge > 0.002) radiance = mix(radiance, needSky ? skyBehind - clearSky * (skyT * (1.0 - edgeBelow)) : shadeSkyLookup(float3(v.x, max(v.y, 0.0), v.z), lut, s, f) * edgeBelow, edge);
#endif
	return radiance;
}

// (FT2.12) The glow around the sun in shadeFogAir2's aerial blend (the land at camera-relative p mixed toward the sky behind it):
// its part above that sky 90 degrees from the sun's azimuth, as it reaches the pixel (pre-exposure radiance; 0 away from the sun).
// That glow is sunlight scattered by the air, like the haze's: the VL air mode takes out its share in the shadows along the ray
// (vl.metal) and the final pass lets it take at most this (shade_post.metal). Before, it reached the land unshadowed: toward a sun
// set behind a mountain the mountain's face glowed orange through it (Gael 2026-10-11, a snowy canyon at sunset). In open sunlit
// air it stays. SHADE_CLOUD_DEV_AP_SUN (mcopt.shade.aerialSun=true): none, FT2.11.
static inline float3 shadeAerialSunGlow(float3 p, texture2d<half> lut, sampler s, constant ShadeFrame &f, constant ShadeLook &L) {
	if (shadeCloudDev(L, SHADE_CLOUD_DEV_AP_SUN) || shadeCloudDev(L, SHADE_CLOUD_DEV_NO_AP) || !shadeFeature(L, SHADE_FEATURE_HAZE)) return float3(0.0);
	float d = length(p);
	float3 v = p / max(d, 1e-4);
	if (dot(v.xz, shadeSkyAxis(f)) <= 0.0) return float3(0.0);
	// (shadeFogAir2's blend weight, the same terms)
	float apMix = shadeAerialMix(d, v.y, f, L);
	if (apMix <= 0.0) return float3(0.0);
	float3 vs = float3(v.x, max(v.y, 0.0), v.z);
	return apMix * shadeNightLand(f) * max(shadeSkyLookup(vs, lut, s, f) - shadeSkyLookup(vs, lut, s, f, 0.7071068), 0.0);
}

// ---- sky (E03, E04) -------------------------------------------------------------------------------------------------------
// Planck's law sampled at 3 wavelengths (610, 550, 465 nm), normalized to luminance 1, then pulled toward white (three
// samples over-saturate): a star's colour from its temperature.
static inline float3 shadeBlackbody(float kelvin) {
	// (2.0.1 opt) precomputed c2*log2(e)/lam and relative 1/lam^5 weights using hardware exp2
	const float3 kLog = float3(34028.05, 37740.20, 44638.94); // 1.4388e-2 * log2(e) / lam
	const float3 wLam = float3(0.594726, 1.000000, 2.313734); // (550/lam)^5
	float3 e = exp2(kLog / kelvin) - 1.0;
	float3 b = wLam / e;
	b /= max(dot(b, float3(0.2126, 0.7152, 0.0722)), 1e-30);
	return mix(float3(1.0), b, 0.55);
}

static inline float shadeStarPulse(uint h, float phase, bool cubic) {
	float i = floor(phase), t = phase - i;
	if (cubic) t = t * t * (3.0 - 2.0 * t);
	return mix(shadeHash01(h ^ uint(i)), shadeHash01(h ^ uint(i + 1.0)), t) - 0.5;
}

// (star twinkle) mcopt.shade.user.starTwinkle from the feature lane's bits 23-29 (ShadeLook.pack: signed steps of 5 % around
// 100 %): 1 = the stars as released, exactly.
static inline float shadeStarTwinkle(constant ShadeLook &L) { return 1.0 + 0.05 * float(int(uint(L.tier.y) << 2) >> 25); }

// One fixed catalogue in star space s. Minecraft already shows faint stars before sunset, so keep their original
// profile at dusk and dawn and blend into the night profile in the same 2x2 search as the moonlight takes over.
// tw: shadeStarTwinkle. Up to 1 it scales the released flicker (a few per cent at 2 to 5 Hz: the temporal filter halves
// it, and nothing of it shows). Above 1 the stars pulse instead, each over a second or two: the fainter ones deeply and
// around a lower brightness, so that half of them are out at any moment and they come and go, the bright ones gently;
// and the brightest few per cent (not just the top one) grow brighter. Their size cannot grow here: a star is only
// sure to be found within 0.7 of a cell, a third of that in angle at a face's corner (the big ones are shadeBigStars).
// Only the one pulse's amplitude and rate and a few constants change: what the loop's body computes is paid by every
// pixel (a second pulse behind a test cost 0.15 ms at 4K with the control up, a colour change with the flicker 0.02 ms,
// the distance on the sphere and a disc 0.04 ms, at any setting: docs/dev/SKYDIMS.md).
static float3 shadeStars(float3 s, float3 dir, constant ShadeFrame &f, float renderScale, float pixelAngle, float night, float tw) {
	float3 a = abs(s);
	float2 uv; uint face;
	if (a.x >= a.y && a.x >= a.z) { uv = s.yz / a.x; face = s.x > 0.0 ? 0u : 1u; }
	else if (a.y >= a.z) { uv = s.xz / a.y; face = s.y > 0.0 ? 2u : 3u; }
	else { uv = s.xy / a.z; face = s.z > 0.0 ? 4u : 5u; }
	const float N = 420.0;
	float2 cell = (uv * 0.5 + 0.5) * N;
	float2 base = floor(cell - 0.5);
	// Area per pixel of a perspective projection varies as cos^3. Divide by the cube face's corresponding
	// factor and work in variance throughout: sigma in render pixels is hypot(0.65 * renderScale, 0.32).
	float cosView = abs((f.viewProj * float4(dir, 0.0)).w);
	float ratio = cosView / max(a.x, max(a.y, a.z));
	float scale = N * f.screen.w / max(abs(f.proj[1][1]), 1e-3);
	float sigmaPx = 0.65 * renderScale;
	float sig2 = (sigmaPx * sigmaPx + 0.32 * 0.32) * scale * scale * ratio * ratio * ratio;
	if (night < 1.0) {
		float early = clamp(0.7 * pixelAngle / (1.5707963 / N), 0.25, 0.8);
		sig2 = mix(early * early, sig2, night);
	}
	sig2 = max(sig2, 1e-8);
	float twMore = max(tw - 1.0, 0.0), twLook = min(twMore, 1.0);
	float maxR2 = 9.0 * sig2;
	float inv2Sig2 = -0.72134752 / sig2; // -0.5 * log2(e) / sig2
	float twHigh = smoothstep(0.0, 0.75, dir.y);
	float twAmp = mix(0.16, 0.04, twHigh) * tw + 0.04 * twMore;
	float twFaint = 0.9 * twMore; // by rank: the stars that show are the brighter 45 %, and the pulse is full from a third on
	float twRate = 1.0 / (1.0 + 0.8 * twLook); // the noise's steps: 2..5 a second as released, 1.1..2.8 from 200 % (a pulse takes two or three)
	float twDim = 0.7 * twLook;
	float twMiddle = 0.2 * twLook; // the ranks between the brightest 3 % and the faint 60 %: a fifth dimmer, so that the bright ones stand apart
	float twHero = 1.35 + 1.5 * twLook, twHalo = 0.025 + 0.1 * twLook, twHeroEnd = 0.014 + 0.05 * twLook;
	uint faceSalt = shadeHash(face * 0xcb1ab31fu ^ 0x5bd1e995u);
	float3 sum = float3(0.0);
	for (int j = 0; j < 4; j++) {
		int2 c = int2(base) + int2(j & 1, j >> 1);
		// (2.0.1 opt) exact AABB cull: star sits inside [c + 0.2, c + 0.8]; skip hash completely if cell box is outside maxR2
		float2 dc = max(abs(cell - (float2(c) + 0.5)) - 0.3, 0.0);
		if (dot(dc, dc) > maxR2) continue;
		uint h = shadeHash(uint(c.x) * 0x8da6b343u ^ shadeHash(uint(c.y) * 0xd8163841u ^ faceSalt));
		if (shadeHash01(h) > 0.07) continue;
		float2 pos = float2(c) + 0.2 + 0.6 * float2(shadeHash01(h ^ 0x68e31da4u), shadeHash01(h ^ 0xb5297a4du));
		float2 dd = cell - pos;
		float r2 = dot(dd, dd);
		if (r2 > maxR2) continue;
		float rank = shadeHash01(h ^ 0x1b56c4e9u);
		float mag = -1.0 + 7.5 * pow(rank, 0.45);
		float flux = exp2(-1.328771 * mag); // 10^(-0.4 m)
		float pick = shadeHash01(h ^ 0x7f4a7c15u);
		float kelvin = pick < 0.55 ? mix(3200.0, 5200.0, pick * (1.0 / 0.55)) : pick < 0.9 ? mix(5200.0, 7500.0, (pick - 0.55) * (1.0 / 0.35))
			: mix(7500.0, 15000.0 + 10000.0 * night, (pick - 0.9) * 10.0);
		float phase = shadeHash01(h ^ 0x2545f491u) * 64.0;
		float3 color = shadeBlackbody(kelvin);
		float early = 1.0;
		if (night < 1.0) {
			early += 0.35 * min(tw, 1.0) * min(1.0 / max(dir.y, 0.05), 4.0) * shadeStarPulse(h, f.time.y * 7.0 + phase, false); // (twilight's flicker: Star twinkle below 100 % scales it too)
			if (night <= 0.0) {
				sum += color * (flux * early * exp2(r2 * inv2Sig2));
				continue;
			}
		}
		// Rank is uniform before the magnitude curve. Lift the middle, reserving 3x and a faint, twice-as-wide
		// halo for the brightest ~1%. Keep both Gaussians inside the existing search radius.
		float hero = night * (1.0 - smoothstep(0.006, twHeroEnd, rank));
		flux *= 1.0 + 0.65 * night * (1.0 - smoothstep(0.45, 0.86, rank)) + twHero * hero;
		flux *= 1.0 - twMiddle * smoothstep(0.004, 0.03, rank) * (1.0 - smoothstep(0.2, 0.4, rank));
		float falloff = r2 * inv2Sig2;
		float spot = exp2(falloff) + twHalo * hero * exp2(0.25 * falloff);
		float rate = (2.0 + 0.2 * float(h & 15u)) * twRate; // 2..5 Hz as released
		float pulse = shadeStarPulse(h, f.time.y * rate + phase, true);
		float fainter = saturate(3.0 * rank);
		float twinkle = max(1.0 - twDim * fainter + 2.0 * (twAmp + twFaint * fainter) * pulse, 0.0);
		sum += color * (flux * mix(early, twinkle, night) * spot);
	}
	return sum;
}

// (star twinkle) The big stars of a raised Star twinkle: about 120 over the whole sky, each a point of light as a lens
// shows it: a core as narrow as the pixels allow (never under 0.054 degrees, three pixels across at 4K), a soft skirt
// around it (0.16 degrees, 6 % of the core's light per pixel) and a wider, fainter one (0.29 degrees, 2 %), faded out by
// 0.7 degrees. Round on the screen wherever they are (on the sphere a spot is an oval at the screen's corners, 1.5 to 1
// at a field of view of 70). The core's peak stays under the display's white, so the star reads as a point with a glow
// and not as a disc: the first version (a disc with a hard edge, its peak 2 to 5 times over white, three in eight with a
// streak level with the screen) read as flat discs, diamonds and "a small Saturn". Measured on 25 of them, the world
// drawn at 1440p and shown at 4K (lab 644): 7.2 x 5.9 px at half height and a peak at level 223 then, 5.0 x 4.8 px
// and 171 now.
// They have a grid of their own, 12 cells to a cube face, because the catalogue's cells are too small for a skirt
// (shadeStars). A star keeps a quarter of a cell from its cell's edges, more than the skirt reaches even at a face's
// corner, so a pixel only ever sees the star of its own cell: one star's arithmetic for each pixel, and no search (the
// first version searched 2x2 cells as the catalogue does and cost 0.49 ms at 4K, all four being paid).
// s: the pixel in star space; ahead: the camera's axis there; look: 0..1 with the setting from 100 % to 200 %.
static float3 shadeBigStars(float3 s, float3 ahead, constant ShadeFrame &f, float pixelAngle, float night, float look) {
	// the face's own frame, x out of the face
	float3 a = abs(s);
	float3 sl, al; uint face;
	if (a.x >= a.y && a.x >= a.z) { sl = s; al = ahead; face = 0u; }
	else if (a.y >= a.z) { sl = s.yxz; al = ahead.yxz; face = 2u; }
	else { sl = s.zxy; al = ahead.zxy; face = 4u; }
	if (sl.x < 0.0) { sl.x = -sl.x; al.x = -al.x; face += 1u; }
	const float N = 12.0;
	float2 c = min(floor((sl.yz / sl.x * 0.5 + 0.5) * N), N - 1.0);
	uint h = shadeHash((uint(c.x) + uint(c.y) * 12u + face * 144u) * 0x8da6b343u ^ 0x3c6ef372u);
	if ((h & 127u) > 17u) return float3(0.0); // 14 cells in a hundred hold a star
	float2 q = (c + 0.25 + float2(float(h >> 24), float((h >> 16) & 255u)) * (0.5 / 255.0)) * (2.0 / N) - 1.0;
	float3 d = sl - float3(1.0, q) * rsqrt(1.0 + dot(q, q));
	// the step from the star on the screen, in the angle of a pixel at the screen's middle: a perspective stretches
	// it by 1 / cos across the line to the middle and by 1 / cos^2 along it
	float invCos = 1.0 / max(dot(sl, al), 0.05);
	float deep = dot(d, al) * invCos;
	float d2 = (dot(d, d) + deep * deep) * invCos * invCos;
	const float reach = 0.0122; // 0.7 degrees
	if (d2 > reach * reach) return float3(0.0);
	// one hash feeds everything: its fields overlap the position's, which nobody can tell
	float size = float((h >> 20) & 255u) * (1.0 / 255.0);
	float core = max(0.00095, pixelAngle);
	const float inner = 0.0028, outer = 0.0050;
	float spot = exp2(d2 * (-0.72134752 / (core * core))) + 0.06 * exp2(d2 * (-0.72134752 / (inner * inner))) + 0.02 * exp2(d2 * (-0.72134752 / (outer * outer)));
	float window = saturate(1.0 - d2 * (1.0 / (reach * reach)));
	float pulse = shadeStarPulse(h, f.time.y * (0.9 + 0.1 * float((h >> 11) & 7u)) + float((h >> 12) & 255u) * 0.25, true);
	float pick = float((h >> 18) & 255u) * (1.0 / 255.0);
	float3 color = mix(float3(1.0, 0.82, 0.62), float3(0.72, 0.84, 1.0), pick); // warm to blue-white, near 4500 K to 12000 K
	return color * ((0.7 + 1.6 * size) * spot * (window * window) * (1.0 + 0.5 * pulse) * (look * night * night));
}

// (shooting stars, meteor showers) The meteors in flight this frame, worked out by ShadeMeteors (its frame() writes this
// buffer: the sky's fragment buffer(20), in the frame's ring slot) and already culled to the view: count.x of them.
struct ShadeMeteor {
	float4 side;  // xyz the unit normal of the path's plane (world), w the streak's width in pixels (negative: a fireball)
	float4 back;  // xyz the unit vector pointing back from the head along the path, w the tail's length
	float4 light; // rgb the light at the head (colour and brightness), w its fade in and out now
	float4 ext;   // rgb the light at the tail's end, w the white core's
};
#define SHADE_METEORS 64 // ShadeMeteors.CAPACITY
struct ShadeMeteorBuf {
	int4 count;
	// a cone around each meteor, four meteors to a float4: the axes' x, y, z and the cosines (the rest of the last four
	// in use: cosines no direction reaches)
	float4 coneX[SHADE_METEORS / 4];
	float4 coneY[SHADE_METEORS / 4];
	float4 coneZ[SHADE_METEORS / 4];
	float4 coneW[SHADE_METEORS / 4];
	ShadeMeteor m[SHADE_METEORS];
};

// One meteor toward dir, a direction inside its cone: a short arc of a great circle, a round cap in front of the head
// and a tail that tapers toward where it came from, its colour running from the head's to the tail's end's, with a
// white core half as wide down its middle; around a fireball's head, a spindle of glow half a degree wide that runs
// a degree back along the tail, and a faint haze.
static inline float3 shadeMeteor(float3 dir, float pixelAngle, constant ShadeMeteor &m) {
	float4 side = m.side, back4 = m.back, light = m.light, ext = m.ext;
	float off = dot(dir, side.xyz);
	float back = dot(dir, back4.xyz);
	float width = abs(side.w) * pixelAngle;
	// a fireball's tail narrows toward its end, to 40 % of its width
	if (side.w < 0.0) width *= 1.0 - 0.6 * saturate(back / back4.w);
	float across = off / width;
	float3 c = float3(0.0);
	if (abs(across) <= 3.5 && back >= -3.5 * width && back < back4.w) {
		float cap = min(back, 0.0) / width;
		float along = saturate(back / back4.w);
		float trail = (1.0 - along) * (1.0 - along);
		float g = across * across + cap * cap;
		c = mix(light.rgb, ext.rgb, along) * (exp2(-0.72134752 * g) * trail) + ext.w * (exp2(-2.88539008 * g) * trail * trail);
	}
	// (a round glow read as a ball on a stick: 0.12 and -5000 drew a hard white one 4 degrees wide, 0.05 and -12000 a
	// soft one a degree wide. As in photographs of fireballs now: a spindle along the path, half a degree wide, a little
	// longer than wide in front of the head and four times as long behind it, so that the head runs into the tail; and
	// a faint round haze around it, which never reaches white)
	if (side.w < 0.0) {
		float along = back > 0.0 ? back * 0.25 : back * 0.6;
		float d = off * off + back * back;
		c += light.rgb * (0.05 * exp2((off * off + along * along) * -48000.0) + 0.006 * exp2(d * -6000.0));
	}
	return c * light.w;
}

// The meteors toward dir (count.x > 0). Four dot products at once reject the pixels away from four meteors: a test per
// meteor cost twice as much from four of them up (a burst, a storm).
static float3 shadeMeteors(float3 dir, float pixelAngle, constant ShadeMeteorBuf &M) {
	float3 sum = float3(0.0);
	int n = min(M.count.x, SHADE_METEORS);
	int g = 0;
	do {
		bool4 hit = M.coneX[g] * dir.x + M.coneY[g] * dir.y + M.coneZ[g] * dir.z >= M.coneW[g];
		if (any(hit)) {
			for (int k = 0; k < 4; k++) if (hit[k]) sum += shadeMeteor(dir, pixelAngle, M.m[g * 4 + k]);
		}
		g++;
	} while (g * 4 < n);
	return sum * smoothstep(0.0, 0.16, dir.y);
}

// (night depth) mcopt.shade.nightDepth: the night sky's picture a tenth darker toward the zenith (a fifth with
// mcopt.shade.nightDepth=20), the horizon as it was; 1 with the key off. shadeSkyRadiance2 draws it, and the water's own
// looks at the plain sky take it too (water.metal shadeWaterSkySeen, shadeWaterSkyRefl), so that the mirror matches the
// sky. The light on the land comes from the sky's table, which is left alone (the terrain's level did not move by 0.02 of
// a display level in the lab, with a full moon and with none).
static inline float shadeNightDepth(float3 dir, constant ShadeFrame &f, constant ShadeLook &L) {
	if ((L.tier.y & SHADE_FEATURE_NIGHT_DEPTH) == 0) return 1.0;
	return 1.0 - ((L.tier.y & SHADE_FEATURE_NIGHT_DEPTH_2) != 0 ? 0.2 : 0.1) * smoothstep(0.05, 0.80, dir.y) * smoothstep(0.10, 0.22, -f.sunDirWorld.w);
}

// The Milky Way, baked into ShadeResources.milkyWay (equirectangular in galactic longitude/latitude; shade_post.metal's
// bake): the band sits 62.9 degrees from the sun path, wheeling with the stars.
static inline float3 shadeMilkyWay(float3 s, texture2d<half> mw, float night) {
	const float ct = 0.4540, st = 0.8910; // cos, sin 62.9 deg
	float3 g = float3(s.x, ct * s.y - st * s.z, st * s.y + ct * s.z);
	float lon = atan2(g.y, g.x), lat = asin(clamp(g.z, -1.0, 1.0));
	constexpr sampler lin(filter::linear, address::repeat);
	float2 uv = float2(lon * 0.1591549 + 0.5, lat * 0.3183099 + 0.5);
	// Crossfade only at twilight: moving the UV over time would sweep the core across the entire sky at dusk.
	float3 early = night < 1.0 ? float3(mw.sample(lin, uv, level(0.0)).rgb) : float3(0.0);
	if (night <= 0.0) return early;
	// +120 degrees along the band puts the core 55 degrees up at midnight, 60 degrees from the moon (30 deg tilt).
	uv.x -= 1.0 / 3.0;
	float4 band = float4(mw.sample(lin, uv, level(0.0)));
	float core = smoothstep(0.78, 1.0, dot(g.xy, float2(-0.5, 0.8660254)));
	float3 tint = mix(float3(0.92, 1.04, 1.18), float3(1.14, 1.04, 0.94), core);
	// The shared bake already contains tileable noise in alpha. Modulate softly so the Great Rift stays organic.
	float lane = 1.0 - smoothstep(0.02, 0.22, abs(g.z));
	float dust = 1.08 + (band.a - 0.5) * (0.20 + 0.35 * lane);
	return mix(early, band.rgb * tint * dust, night);
}

// ---- (black hole) a Schwarzschild black hole (mcopt.shade.blackHole; docs/dev/BLACKHOLE.md) --------------------------------
// Opt-in, in the End: the dead star behind the End's eclipse (its key light, shade_dims.metal shadeEndSky) becomes a black
// hole. Units: the Schwarzschild radius is 1. The eye is at distance D, chosen so the shadow (the critical impact parameter 3
// sqrt(3) / 2) has the angular radius the player picked (ShadeLook.lookEm.z). Near it each view ray is traced through the
// curved space (the null geodesic's x'' = -3/2 h^2 x / r^5, leapfrog, steps in proportion to r, out to r = 25), and it picks up
// a thin accretion disk wherever it crosses the disk's plane: the direct image across the shadow, and the far side's image
// lensed over the top and under the bottom, plus the thin photon rings inside. The disk's light is a thin-disk temperature
// profile, with Doppler beaming (one side brighter) and gravitational redshift. Farther out, the bend has its weak-field closed
// form, so the sky behind (the End's stars, nebula and beams) is lensed into the Einstein ring without a trace.

// Value noise on a lattice that wraps every `period` cells in x (the disk's angle).
static inline float shadeBhNoise(float2 p, int period) {
	float2 i = floor(p), u = fract(p);
	u = u * u * (3.0 - 2.0 * u);
	int x0 = int(i.x) % period;
	x0 += x0 < 0 ? period : 0;
	int x1 = (x0 + 1) % period, y0 = int(i.y), y1 = y0 + 1;
	float a = shadeHash01(shadeHash3(int3(x0, y0, 23), 0x2545f491u)), b = shadeHash01(shadeHash3(int3(x1, y0, 23), 0x2545f491u));
	float c = shadeHash01(shadeHash3(int3(x0, y1, 23), 0x2545f491u)), d = shadeHash01(shadeHash3(int3(x1, y1, 23), 0x2545f491u));
	return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// The disk where a ray crosses its plane at xc, travelling along rayDir: rgb its light (radiance, pre-exposure, already times
// its opacity), a its opacity. n the disk's normal, e1/e2 its plane; t the sky's clock (s); gain the player's brightness.
static float4 shadeBhDisk(float3 xc, float3 rayDir, float3 n, float3 e1, float3 e2, float t, float gain) {
	const float RIN = 3.0, ROUT = 11.0; // the innermost stable orbit, and the outer edge
	float r = length(xc);
	if (r < RIN * 0.97 || r > ROUT) return float4(0.0);
	// thin-disk temperature, softened at the inner edge so it stays bright there (about 1 at its peak)
	float x = RIN / r;
	float temp = 1.55 * pow(x, 0.75) * pow(max(1.0 - 0.92 * sqrt(x), 0.0), 0.25);
	// orbital speed (fraction of c) and its Doppler factor toward the eye, times the gravitational redshift
	float beta = min(sqrt(0.5 / (r - 1.0)), 0.7);
	float3 vhat = normalize(cross(n, xc));
	float g = sqrt(1.0 - beta * beta) / (1.0 - beta * dot(vhat, -rayDir)) * sqrt(1.0 - 1.0 / r);
	float te = temp * g;
	// black-body-like ramp: deep red, orange, warm white, blue-white
	float3 col = te < 0.6 ? mix(float3(1.0, 0.18, 0.02), float3(1.0, 0.47, 0.10), saturate((te - 0.25) / 0.35))
		: te < 1.0 ? mix(float3(1.0, 0.47, 0.10), float3(1.0, 0.80, 0.50), (te - 0.6) / 0.4)
		: mix(float3(1.0, 0.80, 0.50), float3(0.92, 0.95, 1.04), saturate((te - 1.0) / 0.6));
	// streaks that orbit, faster inside (differential rotation)
	float phi = atan2(dot(xc, e2), dot(xc, e1)) * 0.1591549 + t * beta / r * 0.1;
	float lr = log(r);
	float streak = 0.6 * shadeBhNoise(float2(phi * 14.0, lr * 34.0), 14) + 0.4 * shadeBhNoise(float2(phi * 28.0, lr * 71.0), 28);
	float density = 0.45 + 0.9 * streak;
	float alpha = saturate(density * 1.15) * smoothstep(RIN * 0.97, RIN * 1.1, r) * (1.0 - smoothstep(ROUT * 0.65, ROUT, r));
	float lum = pow(temp, 2.5) * mix(1.0, g * g * g, 0.7) * 2.2 * gain;
	return float4(col * (lum * density * alpha), alpha);
}

// The weak-field bend (rad) of a ray with impact parameter b over the share of its path still to come: 2/b + (15 pi / 16)/b^2 +
// (16 / 3)/b^3 for the whole path (Schwarzschild radius 1). Along this geodesic equation the share left from a point where the
// ray makes cos c with the outward radius is (1 - c (3 - c^2) / 2) / 2 (not Newtonian gravity's (1 - c) / 2): integrate
// 3/2 b^3 / r^5 along the line. Against an exact trace it is within 1' from b = 14 on, 2' at 12.5.
static inline float shadeBhWeak(float b, float share) {
	return share * (2.0 + (2.9452 + 5.3333 / b) / b) / b;
}

// s: a unit view direction, changed to the direction the bent ray leaves for (what the sky behind is looked up along). bh: the
// unit direction to the hole; upRef: the direction the disk's normal leans toward (not along bh). Returns rgb the disk's light
// along the ray, a the share of what lies behind that still reaches the eye (0 inside the shadow). shadowR: the shadow's
// angular radius (rad); gain: the disk's brightness; t: the sky's clock (s).
static float4 shadeBlackHole(thread float3 &s, float3 bh, float3 upRef, float shadowR, float gain, float t) {
	float D = 2.598076 / tan(shadowR);
	float c = dot(s, bh);
	float b = D * sqrt(max(1.0 - c * c, 0.0)); // the ray's impact parameter
	const float BMAX = 12.5; // past the disk (it fades out by r = 11)
	if (c <= 0.0 || b > BMAX) {
		// weak field, from the eye to infinity (the eye sees the hole at cos c from the ray: its share is 1 - the share left behind
		// it). Faded out far from the hole: the whole sky's stars would otherwise shift by a little, which only costs.
		float a = shadeBhWeak(b, 0.5 + 0.25 * c * (3.0 - c * c)) * smoothstep(0.35, 0.6, c);
		if (a > 1e-5) {
			float3 axis = normalize(cross(s, bh));
			s = s * cos(a) + cross(axis, s) * sin(a); // toward the hole
		}
		return float4(0.0, 0.0, 0.0, 1.0);
	}
	// the disk's frame: its normal near upRef's direction on the sky, turned 14 degrees about the line of sight and tipped 4
	// away from the eye (nearly edge-on: the far side's image arches over the shadow, the near side crosses in front of it)
	float3 up = normalize(upRef - bh * dot(upRef, bh));
	float3 side = cross(bh, up);
	float3 n = normalize((up * 0.9703 + side * 0.2419) * 0.9976 + bh * 0.0698);
	float3 e1 = normalize(cross(n, bh)), e2 = cross(n, e1);
	float3 x = -bh * D, v = s;
	float h2 = length_squared(cross(x, v));
	float4 acc = float4(0.0, 0.0, 0.0, 1.0);
	float dPrev = dot(x, n);
	bool escaped = false;
	for (int i = 0; i < 240; i++) {
		float r2 = dot(x, x), r = sqrt(r2);
		if (r < 1.02) break; // through the horizon
		float dt = clamp(0.1 * r, 0.015, 2.5);
		v += x * (-1.5 * h2 / (r2 * r2 * r) * 0.5 * dt);
		float3 xn = x + v * dt;
		float rn2 = dot(xn, xn), rn = sqrt(rn2);
		v += xn * (-1.5 * h2 / (rn2 * rn2 * rn) * 0.5 * dt);
		float dN = dot(xn, n);
		if ((dPrev < 0.0) != (dN < 0.0)) {
			float4 e = shadeBhDisk(mix(x, xn, dPrev / (dPrev - dN)), normalize(v), n, e1, e2, t, gain);
			acc.rgb += acc.a * e.rgb;
			acc.a *= 1.0 - e.a;
			if (acc.a < 0.01) break;
		}
		x = xn;
		dPrev = dN;
		if (rn > 25.0 && dot(x, v) > 0.0) {
			// on its way out (the eye is at D >= 33, so this is after the closest approach): the rest of the bend in closed form
			// instead of ~25 more steps. The seam with the weak field outside BMAX stays under 2' (< 1 px at 1440p).
			float3 vh = normalize(v), xh = x / rn;
			float cp = dot(xh, vh);
			float3 perp = vh * cp - xh; // toward the hole, square to the ray
			float lp = length(perp);
			if (lp > 1e-5) {
				float tail = shadeBhWeak(rn * lp, 0.5 - 0.25 * cp * (3.0 - cp * cp));
				v = vh * cos(tail) + perp * (sin(tail) / lp);
			}
			escaped = true;
			break;
		}
	}
	if (escaped) s = normalize(v);
	else acc.a = 0.0; // captured, or circling the photon sphere past the step budget: dark
	return acc;
}
// ---- end black hole ----------------------------------------------------------------------------------------------------

// ---- the moon's surface (lunar orbit) -------------------------------------------------------------------------------------
// The disc is a sphere shaded from a height field and an albedo map, both procedural and original: the nearside's large
// features (the maria, the bright ray craters, the dark-floored ones) stand where the real ones do (selenographic longitude
// east and latitude north, degrees; sizes in degrees of arc: the public catalogue's positions, not an image), with hashed
// craters at two scales and noise for the highlands' roughness between them. The picture's orientation is the real
// one: lunar north toward the sky's north pole, so the face turns with the moon's path through the night, and the libration
// (the face's nod and turn, ShadeLook celestial[3].xy) shows a little of the limb. The light is the sun's true direction on the
// disc (the phase and its side), Lommel-Seeliger on the height field's normal (flat at full moon, relief along the terminator).
constant float4 kLunarMaria[24] = {
	float4(-15.6, 32.8, 17.0, 15.0), float4(17.5, 28.0, 10.5, 10.5),
	float4(30.7, 8.5, 15.0, 9.5), float4(51.3, -7.8, 11.0, 11.0),
	float4(59.1, 17.0, 10.0, 6.5), float4(34.6, -15.2, 5.5, 5.5),
	float4(-16.6, -21.3, 12.0, 8.5), float4(-38.6, -24.4, 6.5, 6.0),
	float4(-23.1, -10.0, 6.0, 5.0), float4(-30.9, 7.5, 9.0, 7.5),
	float4(3.6, 13.3, 4.5, 4.5), float4(-57.4, 18.4, 22.0, 18.0),
	float4(-52.0, -2.0, 14.0, 12.0), float4(1.4, 56.0, 24.0, 3.8),
	float4(30.0, 38.0, 6.5, 4.5), float4(-8.3, 12.5, 5.5, 5.0),
	float4(1.7, 0.4, 3.5, 3.5), float4(-50.0, 54.0, 7.0, 4.5),
	float4(87.0, -1.3, 3.8, 3.2), float4(86.0, 13.0, 3.5, 3.2),
	float4(-93.0, -19.0, 6.5, 6.5), float4(82.0, 57.0, 4.5, 3.0),
	float4(65.0, 3.0, 3.5, 3.0), float4(27.0, 45.5, 4.2, 3.2)
};
constant float2 kLunarMariaTone[24] = {
	float2(1.0, 0.0), float2(0.95, 0.5), float2(0.95, 0.9), float2(0.8, 0.3),
	float2(0.95, 0.2), float2(0.8, 0.1), float2(0.75, 0.0), float2(0.9, 0.0),
	float2(0.8, 0.0), float2(0.85, 0.0), float2(0.8, 0.0), float2(0.85, 0.0),
	float2(0.75, 0.0), float2(0.55, 0.0), float2(0.6, 0.0), float2(0.8, 0.0),
	float2(0.7, 0.0), float2(0.55, 0.0), float2(0.9, 0.0), float2(0.8, 0.0),
	float2(0.8, 0.0), float2(0.7, 0.0), float2(0.6, 0.2), float2(0.5, 0.0)
};

constant float4 kLunarCraterPos[22] = {
	float4(-0.14385, -0.68582, 0.71341, 0.02618), float4(-0.33885, 0.16677, 0.92594, 0.02618),
	float4(-0.60952, 0.1409, 0.78015, 0.01571), float4(-0.6751, 0.40195, 0.61861, 0.01571),
	float4(0.70152, 0.27731, 0.65648, 0.01571), float4(-0.1897, 0.25038, 0.94938, 0.01745),
	float4(-0.10038, 0.78369, 0.61298, 0.02967), float4(-0.06059, 0.49546, 0.86652, 0.02793),
	float4(-0.92531, -0.09063, 0.36823, 0.04887), float4(-0.9611, -0.05756, 0.27015, 0.03491),
	float4(-0.12883, -0.85536, 0.50175, 0.06458), float4(-0.03273, -0.15988, 0.98659, 0.04189),
	float4(-0.0543, -0.23175, 0.97126, 0.02793), float4(-0.0315, -0.31233, 0.94945, 0.02443),
	float4(0.86325, -0.15471, 0.48048, 0.03142), float4(0.7861, -0.42736, 0.44656, 0.04887),
	float4(0.19035, 0.76828, 0.61115, 0.03142), float4(0.4232, 0.52844, 0.73597, 0.02967),
	float4(0.43586, -0.19766, 0.87804, 0.03316), float4(-0.0698, -0.77162, 0.63224, 0.04712),
	float4(-0.5874, -0.69966, 0.40673, 0.05236), float4(-0.61431, -0.30071, 0.72952, 0.02793)
};
constant float kLunarCraterFlags[22] = {
	21.0, 5.0, 1.0, 33.0, 1.0, 1.0,
	2.0, 2.0, 2.0, 2.0, 0.0, 2.0,
	4.0, 4.0, 4.0, 4.0, 0.0, 2.0,
	4.0, 0.0, 2.0, 2.0
};

static inline float lunarSq(float x) { return x * x; }
static inline float lunarSS(float e0, float e1, float x) { float t = saturate((x - e0) / (e1 - e0)); return t * t * (3.0 - 2.0 * t); }

static float lunarNoise(float3 x) {
	float3 i = floor(x), fr = x - i;
	fr = fr * fr * (3.0 - 2.0 * fr);
	float n = 0.0;
	for (int k = 0; k < 8; k++) {
		int ox = k & 1, oy = (k >> 1) & 1, oz = k >> 2;
		float w = (ox ? fr.x : 1.0 - fr.x) * (oy ? fr.y : 1.0 - fr.y) * (oz ? fr.z : 1.0 - fr.z);
		n += w * shadeHash01(shadeHash3(int3(i) + int3(ox, oy, oz), 0x51ed270bu));
	}
	return n;
}

// ---- the real map (optional): two atlases, albedo and normals, equirectangular (longitude east to the right, north up), baked by
// tools/moon from NASA's LRO data and uploaded by ShadeMoonMap. Each atlas is S x S: the S x S/2 map on top and
// its mip chain stacked below (level l is S/2^l wide, starting at row S - S/2^l), so the shader can pick its own level.
static float4 lunarAtlasLevel(texture2d<half> t, float2 uv, float l, float S) {
	constexpr sampler sm(filter::linear, address::clamp_to_edge);
	float sc = exp2(l);
	float W = S / sc, H = S * 0.5 / sc;
	float u = clamp(uv.x, 0.5 / W, 1.0 - 0.5 / W), v = clamp(uv.y, 0.5 / H, 1.0 - 0.5 / H);
	return float4(t.sample(sm, float2(u / sc, ((S - S / sc) + v * H) / S))); // level l is S/2^l wide, at the atlas' left
}

static float4 lunarAtlas(texture2d<half> t, float2 uv, float lod, float S) {
	float l0 = floor(lod);
	return mix(lunarAtlasLevel(t, uv, l0, S), lunarAtlasLevel(t, uv, l0 + 1.0, S), lod - l0);
}

static float3 lunarDecode(float3 c) { // sRGB-encoded map value to linear
	return float3(pow(max(c.x, 0.0), 2.2), pow(max(c.y, 0.0), 2.2), pow(max(c.z, 0.0), 2.2));
}

static float lunarFbm(float3 p, float fade) {
	return 0.55 * lunarNoise(p) + 0.30 * lunarNoise(p * 2.07 + 3.1) + 0.15 * fade * lunarNoise(p * 4.3 + 7.7);
}

// the inverse of lunarRot: a moon-fixed vector back into the view's frame
static float3 lunarRotInv(float3 v, float2 cs, float2 sn) {
	float3 a = float3(v.x, cs.y * v.y + sn.y * v.z, -sn.y * v.y + cs.y * v.z);
	return float3(cs.x * a.x - sn.x * a.z, a.y, sn.x * a.x + cs.x * a.z);
}

// the libration: the moon-fixed frame is the view's turned by the longitude (about up) and the latitude (about right)
static float3 lunarRot(float3 v, float2 cs, float2 sn) {
	float3 a = float3(cs.x * v.x + sn.x * v.z, v.y, -sn.x * v.x + cs.x * v.z);
	return float3(a.x, cs.y * a.y - sn.y * a.z, sn.y * a.y + cs.y * a.z);
}

// hashed craters on a (longitude, latitude) grid, cell the cell's size (rad): their height only (a bowl and a rim)
static float lunarGrid(float2 ll, float cell, uint salt, float cover, thread float &alb) {
	float cl = max(cos(ll.y), 0.25);
	float2 g = float2(ll.x * cl, ll.y) / cell;
	int2 b = int2(floor(g - 0.5));
	float h = 0.0;
	for (int j = 0; j < 4; j++) {
		int2 c = b + int2(j & 1, j >> 1);
		uint hh = shadeHash3(int3(c, 11), salt);
		if (shadeHash01(hh ^ 0x2c1b3c6du) > cover) continue;
		float2 ctr = float2(c) + 0.5 + 0.35 * (float2(shadeHash01(hh), shadeHash01(hh ^ 0x85ebca6bu)) - 0.5);
		float r = 0.10 + 0.34 * lunarSq(lunarSq(shadeHash01(hh ^ 0xc2b2ae35u)));
		float2 dv = g - ctr;
		float d = sqrt(dv.x * dv.x + dv.y * dv.y) / r;
		float s = r * cell * 0.07;
		h += d < 1.0 ? s * 0.5 * -(1.0 - d * d) : 0.0;
		h += s * 0.30 * exp(-lunarSq((d - 1.0) / 0.22));
		// young craters throw bright ejecta (they show at full moon, when relief is flat); old floors are a little darker
		float fresh = shadeHash01(hh ^ 0x68e31da4u);
		if (fresh > 0.72) alb += (d < 1.0 ? 0.30 : 0.30 * exp(-(d - 1.0) * 1.6)) * (fresh - 0.72) * 3.0;
		else if (d < 0.9) alb -= 0.06;
	}
	return h;
}

// the named craters and the grids' height at the unit vector p (moon-fixed: x east, y north, z toward the Earth); with
// wantAlbedo also what the ray craters brighten and the dark floors darken
static float lunarHeight(float3 p, float px, bool wantAlbedo, thread float &albMul, thread float &flood) {
	float h = 0.0;
	for (int i = 0; i < 22; i++) {
		float4 c = kLunarCraterPos[i];
		int fl = int(kLunarCraterFlags[i]);
		float cd = dot(p, float3(c.x, c.y, c.z)), r = c.w;
		float reach = (wantAlbedo && (fl & 1)) ? ((fl & 16) ? 30.0 : 7.0) : 3.0;
		if (cd < cos(min(r * reach, 1.5))) continue;
		float d = acos(min(cd, 1.0)) / r;
		if (d < 3.0) {
			float bowl = d < 1.0 ? -(1.0 - d * d) : 0.0;
			float rim = exp(-lunarSq((d - 1.0) / 0.16));
			float ej = d > 1.0 ? exp(-(d - 1.0) * 2.2) : 0.0;
			float peak = (fl & 4) ? exp(-lunarSq(d / 0.16)) : 0.0;
			float amp = (fl & 2) ? 0.18 : 0.5;
			h += 0.14 * r * (amp * bowl + 0.35 * rim + 0.08 * ej + 0.45 * peak);
		}
		if (wantAlbedo) {
			if (fl & 2) flood = max(flood, lunarSS(1.0, 0.8, d));
			if (fl & 1) {
				float lng = (fl & 16) ? 14.0 : 5.0;
				float gain = (fl & 32) ? 1.6 : ((fl & 16) ? 0.7 : 0.9);
				float3 ctr = float3(c.x, c.y, c.z);
				float3 nc = normalize(float3(0.0, 1.0, 0.0) - ctr * ctr.y);
				float3 t = p - ctr * cd;
				float ang = atan2(dot(t, cross(nc, ctr)), dot(t, nc));
				float s1 = lunarNoise(float3(cos(ang) * 2.4, sin(ang) * 2.4, float(i) * 1.7));
				float s2 = lunarNoise(float3(cos(ang) * 6.0, sin(ang) * 6.0, float(i) * 3.1));
				float s3 = lunarNoise(float3(cos(ang) * 13.0, sin(ang) * 13.0, float(i) * 5.3));
				float streak = saturate((s1 * 0.55 + s2 * 0.4 + s3 * 0.25 - 0.5) * 1.5);
				float fall = exp(-max(d - 1.0, 0.0) / lng);
				float halo = exp(-max(d - 1.0, 0.0) * 0.9) * 0.55;
				float ray = d < 1.0 ? 1.0 : max(halo, fall * (0.25 + 1.1 * streak));
				albMul *= 1.0 + gain * 0.55 * ray;
			}
		}
	}
	float lon = atan2(p.x, p.z), lat = asin(clamp(p.y, -1.0, 1.0));
	float2 ll = float2(lon, lat);
	float ga = 0.0;
	h += lunarGrid(ll, 0.14, 0x1b873593u, 0.55, ga) * lunarSS(0.08, 0.03, px);
	float gb = 0.0;
	h += lunarGrid(ll, 0.052, 0x7f4a7c15u, 0.6, gb) * lunarSS(0.035, 0.012, px);
	if (wantAlbedo) albMul *= max(1.0 + ga + gb * lunarSS(0.035, 0.012, px), 0.6);
	h += 0.0012 * (lunarNoise(p * 15.0) - 0.5) * lunarSS(0.06, 0.02, px);
	return h;
}

static void lunarMare(float3 p, thread float &mare, thread float &blue) {
	float2 ll = float2(atan2(p.x, p.z), asin(clamp(p.y, -1.0, 1.0))) * 57.29578;
	float2 warp = float2(lunarNoise(p * 5.0), lunarNoise(p * 5.0 + 7.3)) - 0.5;
	ll += warp * 7.0;
	float edge = lunarNoise(p * 9.0 + 2.2);
	mare = 0.0;
	blue = 0.0;
	for (int i = 0; i < 24; i++) {
		float4 m = kLunarMaria[i];
		float2 tone = kLunarMariaTone[i];
		float2 d = float2((ll.x - m.x) * cos(m.y * 0.0174533), ll.y - m.y) / float2(m.z, m.w);
		float k = tone.x * lunarSS(1.0, 0.5, sqrt(d.x * d.x + d.y * d.y) + 0.22 * (edge - 0.5));
		mare = 1.0 - (1.0 - mare) * (1.0 - k);
		blue = max(blue, k * tone.y);
	}
}

// celestial[3].z = mode + roll (ShadeLook): mode 0 vanilla's moon, 1 the orbit's ROTATION mode (vanilla's phase, the face rolled), 2 the
// true phase and the Earth's shadow, 3 the same on the real orbit (REALISTIC: see kRealDiscScale); the roll is +-0.4 of a half turn on top of it.
static inline float shadeMoonMode(float z) { return floor(z + 0.5); }
// (mode 3) The REALISTIC discs are drawn this many times the real ones (LunarOrbit.REALISTIC_DISC_SCALE = ShadeLook.SUN_DISC / the sun's
// mean radius), so the Earth's shadow stands this many times farther from the moon than it really does: the bigger moon meets the
// bigger shadow on the same dates and by the same share as the real ones. The moon itself is where the orbit puts it.
constant float kRealDiscScale = 7.5060;
static inline float shadeMoonRoll(float z) { return (z - floor(z + 0.5)) * 7.853982; }
// the moon's up, rolled by the user's rotation about the line of sight
static float3 shadeMoonUp(float3 md, float3 north, float z) {
	float3 up = normalize(north - md * dot(north, md));
	float roll = shadeMoonRoll(z);
	return up * cos(roll) + cross(md, up) * sin(roll);
}

// The moon's disc radiance (pre-atmosphere). q: the view direction's offset from the moon's centre in the moon's tangent frame
// (x right, y up), in disc radii; md: unit direction to the moon; up: the tangent frame's up (the sky's north projected);
// sd: unit direction to the sun; lun: (libration longitude, libration latitude, mode, relief) (ShadeLook celestial[3]); rm: the
// disc's angular radius (rad); px: radians of the moon's arc per pixel; phase: vanilla's phase angle (0 full .. pi new), used
// with mode 0 only (mode 1: the real sun direction and the Earth's shadow). mmAlb / mmNrm / mapSize: the real map's atlases and
// their size (celestial[1].w; 0 = no map, the procedural surface above). The eclipse's shadow is drawn here; a blood moon is
// shadeMoonDiscColour's.
static float3 shadeMoonDisc(float2 q, float3 md, float3 up, float3 sd, float4 lun, float rm, float px, float phase,
                            texture2d<half> mmAlb, texture2d<half> mmNrm, float mapSize) {
	float r2 = q.x * q.x + q.y * q.y;
	float mu = sqrt(max(1.0 - r2, 0.0));
	float3 nGeo = float3(q.x, q.y, mu); // x right, y up, z toward the viewer
	bool lunar = shadeMoonMode(lun.z) > 1.5;
	float3 right = cross(md, up);
	float3 ls;
	float kLit;
	float3 eclip = float3(1.0);
	if (lunar) {
		ls = float3(dot(sd, right), dot(sd, up), -dot(sd, md));
		kLit = 0.5 * (1.0 - dot(sd, md));
		// the Earth's shadow: centred on the antisolar point, its umbra and penumbra in moon radii as the real ones
		float2 aT = float2(dot(-sd, right), dot(-sd, up));
		if (shadeMoonMode(lun.z) > 2.5) aT = dot(-sd, md) > 0.0 ? aT * kRealDiscScale : float2(4.0); // (mode 3) only on the antisolar side
		float2 dv = float2(q.x * rm - aT.x, q.y * rm - aT.y);
		float dist = sqrt(dv.x * dv.x + dv.y * dv.y);
		float ru = 2.7 * rm, rp = 4.9 * rm;
		float pen = lunarSS(rp, ru, dist);
		float white = 1.0 - 0.55 * pen * pen;
		float u = lunarSS(ru * 1.06, ru * 0.94, dist);
		float red = 0.012 + 0.07 * exp(-max(ru - dist, 0.0) / (0.28 * ru));
		eclip = mix(float3(white), float3(1.0, 0.33, 0.12) * (red / 0.457), u);
	} else {
		ls = float3(sin(phase), 0.0, cos(phase));
		kLit = 0.5 * (1.0 + cos(phase));
	}
	// the moon-fixed frame and the surface point
	float2 cs = float2(cos(lun.x), cos(lun.y)), sn = float2(sin(lun.x), sin(lun.y));
	float3 p0 = lunarRot(nGeo, cs, sn);
	float pxe = px / max(mu, 0.2); // detail fades toward the limb, where the surface is foreshortened
	float3 alb, nP;
	if (mapSize > 0.5) {
		// the real surface: albedo and slope from the baked LRO maps, at the mip level the pixel's footprint wants
		float lon = atan2(p0.x, p0.z), lat = asin(clamp(p0.y, -1.0, 1.0));
		float2 uv = float2(lon * 0.15915494 + 0.5, 0.5 - lat * 0.31830989);
		float lod = clamp(log2(max(pxe * mapSize * 0.15915494, 1.0)), 0.0, log2(mapSize) - 3.0);
		float4 ca = lunarAtlas(mmAlb, uv, lod, mapSize), cn = lunarAtlas(mmNrm, uv, lod, mapSize);
		alb = lunarDecode(float3(ca.x, ca.y, ca.z)) * 0.24; // the bake puts the mean at half scale: the moon's mean albedo is ~0.12
		float2 sl = float2(cn.x, cn.y) * 2.0 - 1.0;
		float nz = sqrt(max(1.0 - (sl.x * sl.x + sl.y * sl.y), 0.0));
		float3 east = float3(cos(lon), 0.0, -sin(lon));
		float3 north = float3(-sin(lat) * sin(lon), cos(lat), -sin(lat) * cos(lon));
		float3 nv = lunarRotInv(normalize(east * sl.x + north * sl.y + p0 * nz), cs, sn);
		nP = normalize(nGeo + lun.w * (nv - nGeo));
	} else {
		float mare, blue;
		lunarMare(p0, mare, blue);
		float albMul = 1.0, flood = 0.0;
		float eps = clamp(pxe * 0.9, 0.006, 0.05);
		float h0 = lunarHeight(p0, pxe, true, albMul, flood);
		// the height field's slope in the view frame: two steps along the disc's tangents
		float3 t1 = normalize(cross(float3(0.0, 1.0, 0.0), nGeo));
		float3 t2 = cross(nGeo, t1);
		float3 pa = lunarRot(normalize(nGeo + eps * t1), cs, sn), pb = lunarRot(normalize(nGeo + eps * t2), cs, sn);
		float dummyA = 1.0, dummyF = 0.0;
		float h1 = lunarHeight(pa, pxe, false, dummyA, dummyF), h2 = lunarHeight(pb, pxe, false, dummyA, dummyF);
		float3 grad = ((h1 - h0) / eps) * t1 + ((h2 - h0) / eps) * t2;
		nP = normalize(nGeo - lun.w * 1.0 * grad);
		// albedo: highlands, maria (bluer where the titanium is), the dark floors, the bright rays, a mottling between
		float3 hi = float3(0.178, 0.170, 0.158);
		float3 lo = mix(float3(0.082, 0.082, 0.084), float3(0.074, 0.080, 0.091), blue);
		alb = mix(hi, lo, mare);
		alb *= 1.0 + 0.45 * (lunarFbm(p0 * 5.0, lunarSS(0.06, 0.02, pxe)) - 0.5);
		// the maria are not flat: lighter and darker lava flows inside them, and a faint colour drift across the face
		alb *= mix(1.0, 0.80 + 0.40 * lunarNoise(p0 * 7.0 + 4.1), mare);
		alb *= mix(float3(1.02, 0.99, 0.95), float3(0.97, 0.995, 1.03), lunarNoise(p0 * 2.3 + 9.0));
		alb *= mix(1.0, 0.62, flood) * albMul;
	}
	float mu0g = dot(nGeo, ls), mu0p = max(dot(nP, ls), 0.0);
	// (the real moon brightens sharply near full: the opposition surge)
	float lit = mu0p / (mu0p + max(nP.z, 0.08)) * lunarSS(-0.07, 0.03, mu0g) * (1.0 + 0.35 * lunarSS(0.92, 1.0, ls.z));
	float3 earth = 0.012 * (1.0 - kLit) * float3(0.8, 0.95, 1.2);
	float limb = lunarSS(1.0, 1.0 - max(0.03, px), sqrt(r2));
	return alb * (lit * 3.2 * eclip + earth) * limb;
}

// (corona) The total eclipse's corona: lobes and gaps of low-frequency noise, soft cirrus-like fibres along the radius, bent and
// tangled by warping the angle (slowly: the family curves; quickly: each strand hooks), a bright inner haze that follows the
// lobes, and the hydrogen-alpha prominences and limb at the edge. Everything is value noise periodic in the angle round the sun
// (cells round the circle, v in cell units along the radius), so there is no texture and no seam. shadeCorona is line by line
// tools/moon/corona_preview.py's corona_new (to look at it without the game: keep them in step; the prominences are only here).
// kCoronaSeed picks the corona's shape.
constant uint kCoronaSeed = 7u;

static inline float coronaH(uint ix, uint iy, uint seed) {
	uint h = (ix * 374761393u) ^ (iy * 668265263u) ^ (seed * 2246822519u);
	h = (h ^ (h >> 13)) * 1274126177u;
	h = h ^ (h >> 16);
	return float(h & 0xffffffu) * (1.0 / 16777215.0);
}

static float coronaN(float th, float v, int cells, uint seed) {
	float u = (th * 0.15915494 + 0.5) * float(cells);
	float iu = floor(u), fu = u - iu;
	float iv = floor(v), fv = v - iv;
	fu = fu * fu * fu * (fu * (fu * 6.0 - 15.0) + 10.0);
	fv = fv * fv * fv * (fv * (fv * 6.0 - 15.0) + 10.0);
	int i0 = ((int(iu) % cells) + cells) % cells, i1 = (i0 + 1) % cells;
	uint y0 = uint(max(int(iv), 0)), y1 = y0 + 1u;
	float a = coronaH(uint(i0), y0, seed), b = coronaH(uint(i1), y0, seed);
	float c = coronaH(uint(i0), y1, seed), d = coronaH(uint(i1), y1, seed);
	return mix(mix(a, b, fu), mix(c, d, fu), fv);
}

// The corona's radiance (the old one's units: ~0.75 at rho 1.25). rho: sun radii from its centre; th: the angle round it;
// fine 0..1: how much of the two finest strand layers to keep (the pixel footprint fades them: a strand under a pixel aliases);
// s: per-eclipse seed (ShadeFrame.horizon[4].w; fallback kCoronaSeed).
static float shadeCorona(float rho, float th, float fine, uint s) {
	float r = max(rho, 0.95);
	float k = max(r - 1.0, 0.0);
	float kw = 1.0 - exp(-1.6 * k);                                   // the bending saturates: far out the fibres stay radial overall
	// lobes and the gaps between them (variation 0.9: the gaps keep a tenth of the lobes' level), leaning with the radius
	float thl = th + 0.50 * kw * (coronaN(th, r * 0.7, 3, s + 1u) - 0.5);
	float lobe = 0.62 * coronaN(thl, r * 0.22, 5, s + 2u) + 0.38 * coronaN(thl, r * 0.30 + 4.0, 8, s + 3u);
	lobe = smoothstep(0.34, 0.68, lobe);
	float lobeRaw = lobe;
	float env = pow(0.035 + 0.965 * lobe, 1.0 + 1.4 * kw);
	env = 0.1 + 0.9 * env;
	lobe = 0.5 + 0.9 * (lobe - 0.5);
	// the radial falloff; the long arms (the lobes' far reach) die out sooner and are dimmer (0.6)
	float tail = 0.035 * (0.3 + 1.4 * lobe) * exp(-k / ((0.7 + 0.6 * lobe) * 0.62));
	tail *= exp(-1.1 * lobe * max(k - 0.7, 0.0));
	float base = 1.55 * exp(-pow(k / (0.5 * (0.8 + 0.5 * lobe)), 2.4)) + tail;
	base *= 1.0 - 0.4 * smoothstep(0.30, 1.0, k) * (0.35 + 0.65 * lobe);
	// cirrus intortus: the angle warped before the fibres are read
	float w1 = coronaN(th, r * 1.5, 9, s + 4u) - 0.5;
	float w2 = coronaN(th, r * 2.6, 27, s + 5u) - 0.5;
	float w3 = coronaN(th, r * 4.4, 71, s + 6u) - 0.5;
	float twist = sin(r * 4.6 + 9.0 * coronaN(th, r * 0.5, 5, s + 7u));
	float thf = th + (0.085 * w1 + 0.040 * twist * w2 + 0.008 * w3) * kw * 2.0 * (0.4 + 0.6 * smoothstep(0.3, 1.0, k)) / (1.0 + 2.2 * max(k - 0.7, 0.0));
	float f1 = coronaN(thf, r * 0.75, 46, s + 8u);
	float f2 = coronaN(thf + 0.25 * w2 * kw, r * 1.25 + 3.3, 182, s + 9u);
	float fib = 0.40 * smoothstep(0.22, 0.86, f1) + 0.30 * smoothstep(0.25, 0.85, f2);
	if (fine > 0.001) {
		float f3 = coronaN(thf, r * 1.05 + 7.1, 495, s + 10u);
		float f4 = coronaN(thf, r * 0.85 + 13.7, 700, s + 12u);    // the hair: very thin, very many
		fib += fine * (0.20 * smoothstep(0.31, 0.76, f3) + 0.10 * smoothstep(0.33, 0.78, f4));
	}
	float mottle = 0.62 + 0.76 * coronaN(thf, r * 0.55 + 11.0, 17, s + 11u);   // the milky mottling between the strands
	float fibre = (0.30 + 1.3 * fib) * mottle;
	fibre = 1.0 + (fibre - 1.0) * smoothstep(0.0, 0.30, k) * (1.0 - 0.45 * smoothstep(1.0, 2.2, k));
	float outc = base * env * fibre / 0.595;
	// the inner haze: bright, hugging the moon, thick under the lobes and thin in the gaps, softly mottled
	float hz = 0.60 + 0.40 * coronaN(thf, r * 0.40 + 20.0, 12, s + 13u);
	float var = smoothstep(0.10, 0.90, 0.72 * lobeRaw + 0.28 * coronaN(thf, r * 0.30 + 31.0, 7, s + 14u));
	float hmod = 0.2 + 0.8 * (1.75 * pow(var, 1.25) + 0.04);
	float inner = 2.0 * exp(-pow(k / 0.40, 1.2)) + 0.12 * exp(-k / 0.55);
	return outc + inner * hz * hmod * (0.80 + 0.20 * min(fibre, 1.6));
}

// The hydrogen-alpha prominences and the limb's thin glow, crisp-edged, red: three loops and surges and knots from hashed
// numbers, and two belts hugging the limb. An RGB radiance that outshines the corona behind it. Only where the moon is no
// bigger than the sun (otherwise its disc hides them).
static float3 shadeCoronaProm(float rho, float th, uint s) {
	uint sp = 91u ^ (s * 2654435761u);
	float k = rho - 1.0;
	float above = k >= -0.002 ? 1.0 : 0.0;
	const float3 crimson = float3(1.0, 0.0035, 0.006), hot = float3(1.0, 0.03, 0.02);
	float3 acc = float3(0.0);
	for (int i = 0; i < 7; i++) {
		uint ui = uint(i);
		float a0 = (coronaH(ui, 0u, sp) * 2.0 - 1.0) * 3.14159265;
		float amp = 7.0 + 4.0 * coronaH(ui, 1u, sp);
		float p0 = coronaH(ui, 2u, sp), p1 = coronaH(ui, 3u, sp);
		float d = th - a0;
		d -= 6.2831853 * floor((d + 3.14159265) / 6.2831853);
		float m, core;
		if (i < 2) {                                                  // a loop: filled, ragged outline, brighter toward the rim
			float sw = 0.05 + 0.08 * p0, h = 0.03 + 0.035 * p1;
			float E = length(float2(d / sw, k / h));
			float jag = 0.16 * (coronaN(th, max(k, 0.0) * 60.0 + 3.0, 140, s + 20u + ui) - 0.5);
			m = (1.0 - smoothstep(-0.02, 0.02, E - 1.0 + jag)) * (0.45 + 0.55 * smoothstep(-0.10, 0.10, E - 0.60));
			m *= 1.0 - 0.35 * saturate(k / h);
			core = pow(saturate(1.0 - abs(E - 0.85) / 0.25), 1.5);
		} else if (i < 4) {                                           // a surge: a narrow plume tapering with height
			float sw = 0.012 + 0.018 * p0, h = 0.05 + 0.07 * p1;
			float half_ = sw * clamp(1.0 - 0.75 * k / h, 0.05, 1.0);
			float wh = max(0.025 * h, 0.002);
			m = (1.0 - smoothstep(-0.0075, 0.0075, abs(d) - half_)) * (1.0 - smoothstep(-wh, wh, k - h));
			m *= 1.0 - 0.55 * saturate(k / h);
			core = pow(saturate(1.0 - abs(d) / max(half_, 1e-4)), 1.5);
		} else {                                                      // a knot, detached above the limb
			float rk = 0.016 + 0.018 * p0, k0 = 0.03 + 0.08 * p1;
			float E = length(float2(d, k - k0)) / rk;
			m = 1.0 - smoothstep(-0.05, 0.05, E - 1.0);
			core = pow(saturate(1.0 - E), 1.5);
			amp *= 0.8;
		}
		acc += amp * m * above * mix(crimson, hot, core);
	}
	for (int b = 0; b < 2; b++) {                                     // belts: the limb's glow in patches
		uint ub = uint(b);
		float a0 = (coronaH(ub, 4u, sp) * 2.0 - 1.0) * 3.14159265;
		float wid = 0.18 + 0.27 * coronaH(ub, 5u, sp);
		float d = th - a0;
		d -= 6.2831853 * floor((d + 3.14159265) / 6.2831853);
		float thick = 0.006 + 0.030 * pow(coronaN(th, 1.0, 90, s + 50u + ub), 1.6);
		float m = (1.0 - smoothstep(-0.012, 0.012, abs(d) - wid)) * (1.0 - smoothstep(-0.0025, 0.0025, k - thick));
		float core = pow(saturate(1.0 - k / max(thick, 1e-4)), 1.2);
		acc += 7.0 * m * above * mix(crimson, hot, core);
	}
	// the thin warm rim of the chromosphere, patchy
	float ring = (1.0 - smoothstep(0.003, 0.007, k)) * above * (0.35 + 0.65 * coronaN(th, 3.0, 9, s + 40u)) * 2.4;
	return acc + float3(1.0, 0.42, 0.22) * (0.7 * ring);
}


// (lunar orbit) The share of the sun's disc (radius rs) a disc of radius rm covers with their centres d apart (radians): the
// two circles' lens over the sun's area. LunarOrbit.discOverlap is the same formula (it sets the light this eclipse leaves).
static float shadeDiscOverlap(float rs, float rm, float d) {
	if (d >= rs + rm) return 0.0;
	if (d <= fabs(rm - rs)) return rm >= rs ? 1.0 : (rm * rm) / (rs * rs);
	float a = acos(clamp((d * d + rs * rs - rm * rm) / (2.0 * d * rs), -1.0, 1.0));
	float b = acos(clamp((d * d + rm * rm - rs * rs) / (2.0 * d * rm), -1.0, 1.0));
	float area = rs * rs * a + rm * rm * b - 0.5 * sqrt(max((-d + rs + rm) * (d + rs - rm) * (d - rs + rm) * (d + rs + rm), 0.0));
	return saturate(area / (3.14159265 * rs * rs));
}

// The air between the eye and the moon: it reddens and dims a low moon (a few airmasses at 10 degrees, 18 at the horizon).
static float3 shadeMoonAir(float3 md) {
	float y = max(md.y, 0.0);
	float X = min(1.0 / (y + 0.025 * exp(-11.0 * y)), 18.0);
	return float3(0.97, 0.975, 0.985) * exp(-(X - 1.0) * float3(0.032, 0.062, 0.130));
}

// Keep the sky and the catalogue used to identify reflected stars in sync.
static inline float3 shadeStarField(float3 st, float3 dir, constant ShadeFrame &f, constant ShadeLook &L, float renderScale, float pixelAngle, float night) {
	float twinkle = shadeStarTwinkle(L);
	float3 stars = shadeStars(st, dir, f, renderScale, pixelAngle, night, twinkle);
	if (twinkle > 1.0) {
		// the view's axis in the stars' frame: the big stars are drawn round on the screen
		float3 ahead = normalize(float3(f.viewProj[0][3], f.viewProj[1][3], f.viewProj[2][3]));
		ahead = float3(dot(L.celestial[0].xyz, ahead), dot(L.celestial[1].xyz, ahead), dot(L.celestial[2].xyz, ahead));
		stars += shadeBigStars(st, ahead, f, pixelAngle, night, min(twinkle - 1.0, 1.0));
	}
	return stars;
}

static inline float shadeStarExtinction(float3 dir, constant ShadeLook &L, float atmoA, float glare, float night) {
	float ext = atmoA * (1.0 - glare);
	// (night horizon) the stars dim toward the horizon as through clear air, exp(-k airmass), instead of fading out with
	// the sky table's transmittance (none left 8-10 degrees up)
	if ((L.tier.y & SHADE_FEATURE_NIGHT_HORIZON) != 0) ext = max(ext, exp(-0.045 * min(1.0 / max(dir.y, 0.035), 28.0)) * (1.0 - glare));
	if (night < 1.0) ext = mix(exp(-0.12 * min(1.0 / max(dir.y, 0.05), 12.0)), ext, night);
	return ext;
}

// (blood moon) Smooth noise over the moon's face, 0..1 (hashed cells, blended)
static inline float shadeBloodNoise(float2 p) {
	float2 i = floor(p), u = p - i;
	u = u * u * (3.0 - 2.0 * u);
	float a = shadeHash01(shadeHash3(int3(int2(i), 11), 0x9e3779b9u)), b = shadeHash01(shadeHash3(int3(int2(i) + int2(1, 0), 11), 0x9e3779b9u));
	float c = shadeHash01(shadeHash3(int3(int2(i) + int2(0, 1), 11), 0x9e3779b9u)), d = shadeHash01(shadeHash3(int3(int2(i) + int2(1, 1), 11), 0x9e3779b9u));
	return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// (blood moon) The eclipsed moon's disc, before its brightness (shadeMoonDiscColour). q as shadeMoonDisc's. The moon is in
// the Earth's shadow, deeper on one side than the other: a copper limb where the shadow's edge is near, a deep red face, a
// dark limb opposite. The maria are shadeMoonDisc's (lunarMare, turned by the same libration, lun = celestial[3]), so the
// face stays the same one as it turns, darker against the highlands than in full light (the shadow's light is flat: the
// face is all there is to see), over a little uneven ground; no craters, which at this light are lost.
static float3 shadeBloodDisc(float2 q, float4 lun) {
	float r2 = dot(q, q);
	float mu = sqrt(max(1.0 - r2, 0.0));
	float3 nrm = float3(q, mu);
	float3 p = lunarRot(nrm, float2(cos(lun.x), cos(lun.y)), float2(sin(lun.x), sin(lun.y)));
	float2 sp = float2(atan2(p.x, p.z), asin(clamp(p.y, -1.0, 1.0)));
	float maria, titanium;
	lunarMare(p, maria, titanium);
	float ground = 0.5 * shadeBloodNoise(sp * 4.0 + 7.0) + 0.3 * shadeBloodNoise(sp * 9.0 + 3.0) + 0.2 * shadeBloodNoise(sp * 19.0);
	float albedo = mix(1.0, 0.38, saturate(maria)) * (0.78 + 0.44 * ground);
	// 0 the limb deep in the shadow .. 1 the limb at its edge: a direction of the sky's, whatever the roll of the face
	float roll = shadeMoonRoll(lun.z), cr = cos(roll), sr = sin(roll);
	float g = saturate(0.5 + 0.5 * dot(q, float2(-0.35 * cr + 0.937 * sr, -0.35 * sr - 0.937 * cr)));
	float3 col = mix(float3(0.16, 0.010, 0.008), float3(0.66, 0.040, 0.018), smoothstep(0.0, 0.6, g));
	col = mix(col, float3(1.0, 0.15, 0.03), smoothstep(0.5, 1.0, g) * smoothstep(0.5, 1.0, g));
	return col * (albedo * (0.7 + 0.3 * mu) * smoothstep(1.0, 0.97, sqrt(r2)));
}

// (blood moon) The disc's colour: shadeMoonDisc's, the blood moon's disc as far as it has turned (celestial[2].w,
// ShadeBloodMoon.turned: not a lunar eclipse's red, whose shadow shadeMoonDisc draws)
static inline float3 shadeMoonDiscColour(float3 disc, float2 q, constant ShadeLook &L) {
	float s = L.celestial[2].w;
	if (s <= 0.0) return disc;
	return mix(disc, shadeBloodDisc(q, L.celestial[3]) * 0.6, s); // (0.6: 2.2 times the plain highlands' 0.272)
}

// Same mapping and below-horizon fade as shadeSkyLookup (uMin = 0). The sky also needs the view transmittance
// in alpha, so keep all four channels of the one atmosphere sample.
static inline float4 shadeSkyLookupRGBA(float3 dir, texture2d<half> lut, sampler s, constant ShadeFrame &f) {
	float hl2 = dot(dir.xz, dir.xz);
	float c = hl2 > 1e-8 ? dot(dir.xz, shadeSkyAxis(f)) * rsqrt(hl2) : 1.0;
	float2 uv = sqrt(saturate(float2(0.5 - 0.5 * c, dir.y)));
	uv = (uv * float2(SHADE_LUT_W - 1, SHADE_LUT_H - 1) + 0.5) / float2(SHADE_LUT_W, SHADE_LUT_H);
	float4 sky = float4(lut.sample(s, uv, level(0.0)));
	if (dir.y < 0.0) sky.rgb *= mix(1.0, 0.55, saturate(-dir.y * 3.0));
	return sky;
}

// The overworld sky's radiance toward unit dir (pre-exposure): the atmosphere (sky-view LUT), a procedural sun disc with
// per-channel limb darkening and its Mie aureole, the moon, stars and the Milky Way at night. pixelAngle: radians per pixel.
// M: the night's meteors in flight.
static float3 shadeSkyRadiance2(float3 dir, texture2d<half> lut, sampler s, constant ShadeFrame &f, constant ShadeLook &L,
                                texture2d<half> milkyWay, texture2d<half> moonAlb, texture2d<half> moonNrm, float pixelAngle, constant ShadeMeteorBuf &M) {
	if (shadeDev(f, SHADE_DEV_FLAT_SKY)) return float3(0.3, 0.5, 0.8);
	float4 atmosphere = shadeSkyLookupRGBA(dir, lut, s, f);
	float3 sky = atmosphere.rgb;
	sky *= shadeNightDepth(dir, f, L); // (night depth)
	float rain = f.weather.x;
	float above = smoothstep(-0.03, 0.01, dir.y);
	// sun: disc + aureole
	float3 sd = f.sunDirWorld.xyz;
	float cosA = dot(dir, sd);
	float sunUp = smoothstep(-0.12, 0.0, sd.y);
	bool ownMoon = L.user5.x <= 0.0;
	float3 md = f.moonDirWorld.xyz;
	float rm = L.sunGeom.z; // the sky's disc, or the kept texture's (PackMoon)
	float cm = dot(dir, md);
	// (lunar orbit) the moon on its own orbit (celestial[3].z): it can stand in front of the sun. sunCover: the share of the
	// sun's disc it covers (the frame's light already carries what is left: ShadeFrame.sunVisible); moonSil: this pixel is
	// the moon's dark disc, in front of the sun's
	bool lunarOn = ownMoon && shadeMoonMode(L.celestial[3].z) > 1.5;
	float sunCover = 0.0, sunVis = 1.0, moonSil = 0.0;
	if (lunarOn) {
		float msCos = dot(md, sd);
		if (msCos > cos(L.sunGeom.y + rm)) {
			sunCover = shadeDiscOverlap(L.sunGeom.y, rm, acos(clamp(msCos, -1.0, 1.0)));
			sunVis = pow(max(1.0 - sunCover, 0.0), 1.15);
		}
		if (cm > cos(rm * 1.15)) {
			float w = 1.5 * pixelAngle;
			moonSil = smoothstep(-0.02, 0.02, md.y) * (1.0 - smoothstep(rm - w, rm + w, acos(clamp(cm, -1.0, 1.0))));
		}
	}
	if (sunUp > 0.0 && f.sunColor.w >= 0.0) {
		float3 sunLight = f.lightDirWorld.w > 0.5 ? f.sunColor.rgb : float3(0.0);
		// (#170) f.sunColor.w: this aureole's scale, 1 unless the sun glare's Natural style draws (ShadeFrame.skyAureole: down to
		// half at 100 %, the light given to the glare's lobes); where the glare can't (the camera in water, lava or powder snow:
		// shade_flare_vis) the sky keeps it whole
		float aureoleK = f.flags.y == 0 && !SHADE_CAMERA_UNDERWATER(f) ? f.sunColor.w : 1.0;
		float aureole = (shadeHG(cosA, 0.85) - shadeHG(cosA, 0.6)) * 0.35 * f.atmosphere.z * (1.0 - 0.7 * rain) * aureoleK;
		sky += sunLight * max(aureole, 0.0) * above;
		float rs = L.sunGeom.y;
		// (2.0.1 opt) skip acos on 99.8% of sky pixels outside the sun disc neighborhood
		if (cosA > 0.985 && L.user4.y < 0.5) {
			float ang = acos(clamp(cosA, -1.0, 1.0));
			float rho = ang / rs;
			if (rho < 1.3) { // (1.2.9, issue #67) user4.y 1: Minecraft's sun draws instead (celestial.vs.metal), the aureole stays
				float w = 1.5 * pixelAngle / rs;
				float mu = sqrt(saturate(1.0 - rho * rho));
				float3 u = float3(0.40, 0.55, 0.70), v = float3(0.25, 0.20, 0.12);
				float3 I = 1.0 - u * (1.0 - mu) - v * (1.0 - mu) * (1.0 - mu);
				float edge = smoothstep(1.0 + w, 1.0 - w, rho);
				// (bigger discs) the disc is twice as wide as it was (ShadeLook.SUN_DISC): a quarter of the radiance keeps its light,
				// and with it the bloom around it, as they were
				// (lunar orbit) the light carries the eclipse's share, the disc's own radiance doesn't: what the moon leaves of it
				// (a crescent) stays as bright as the whole disc was; the moon's dark disc in front hides the rest
				sky += (sunLight / max(sunVis, 0.02)) * (40.0 * (1.0 - 0.9 * rain)) * I * edge * above * (1.0 - moonSil);
			}
		}
		// (lunar orbit) totality: advanced procedural corona merged from the corona branch, seeded per eclipse (horizon[4].w).
		if (lunarOn && sunCover > 0.9 && cosA > cos(7.0 * rs)) {
			float rho = acos(clamp(cosA, -1.0, 1.0)) / rs;
			if (rho > 0.9) {
				uint coronaSeed = f.horizon[4].w > 0.5 ? uint(f.horizon[4].w + 0.5) : kCoronaSeed;
				float3 t = dir - sd * cosA;
				float ang = atan2(dot(t, L.celestial[1].xyz), dot(t, L.celestial[2].xyz));
				float fine = saturate(1.0 - 2.0 * pixelAngle / max(rs, 1e-5));
				// Tint the corona with the sun's un-eclipsed atmospheric transmittance relative to peak elevation (silver at noon -> orange at sunset).
				float r0 = SHADE_R_GROUND + SHADE_ALTITUDE;
				float cR = shadeColumn(r0, max(sd.y, 0.0), SHADE_H_R), cM = shadeColumn(r0, max(sd.y, 0.0), SHADE_H_M);
				float cR0 = shadeColumn(r0, 0.866, SHADE_H_R), cM0 = shadeColumn(r0, 0.866, SHADE_H_M);
				float3 sunRel = exp(-(SHADE_BETA_R + SHADE_BETA_O) * max(cR - cR0, 0.0) - SHADE_BETA_M_EXT * f.atmosphere.z * max(cM - cM0, 0.0));
				sunRel /= max(max(sunRel.r, max(sunRel.g, sunRel.b)), 1e-4);
				float3 cor = mix(float3(1.0, 0.96, 0.92), float3(0.86, 0.93, 1.0), 0.35 * smoothstep(1.2, 2.6, rho)) * sunRel * shadeCorona(rho, ang, fine, coronaSeed);
				float3 pr = shadeCoronaProm(rho, ang, coronaSeed);
				float gain = smoothstep(0.9, 1.0, sunCover) * (1.0 - moonSil) * above * (1.0 - 0.9 * rain);
				sky += (cor + pr) * gain;
			}
		}
	}
	// (moon halo) the moon's aureole: the glow the sun has above, from the moonlight (the frame's light by night, which
	// already fades in rain and at dusk). It follows the disc's brightness, not the light's (shadeGlintDisc: the new moon
	// keeps 35 % of the light and shows no disc, so no halo either). L.user5.w = user.moonHalo
	if (L.user5.w > 0.0 && f.lightDirWorld.w < 0.5) {
		float cosM = dot(dir, f.moonDirWorld.xyz);
		// (0.2, against the sun's 0.35: the moon's disc is dim next to its light, and a stronger glow washed its edge out)
		float aureole = (shadeHG(cosM, 0.85) - shadeHG(cosM, 0.6)) * 0.2 * f.atmosphere.z * (1.0 - 0.7 * rain);
		sky += f.sunColor.rgb * (max(aureole, 0.0) * L.user5.w * shadeGlintDisc(f)) * above;
	}
	// (pack moon) the stars and the Milky Way are the sky's own with SHADE_FEATURE_STARS (mcopt.shade.stars), the moon with
	// user5.x == 0 (mcopt.shade.moon): a kept moon texture (celestial.fs.metal) keeps the sky's stars, hidden behind its disc
	// (lunar orbit) during solar eclipse totality, bring stars and the Milky Way out as the sky darkens into night
	float eclipseNight = lunarOn ? smoothstep(0.98, 1.0, sunCover) : 0.0;
	bool shaderSky = shadeFeature(L, SHADE_FEATURE_STARS) && (L.night.x > 0.0 || L.night.y > 0.0);
	float brightness = shaderSky ? max(f.weather.w, 0.5 * eclipseNight * eclipseNight) * (1.0 - rain) : 0.0;
	bool atMoon = cm > 0.9 && cm > cos(rm * 1.2);
	if (dir.y > -0.03 && (brightness > 0.0 || (ownMoon && atMoon))) {
		// (FT2.8, audit idx 79) what lies BEHIND the moon (stars, Milky Way) kept apart: the disc hides it, not the air in front
		float3 behind = float3(0.0);
		if (brightness > 0.0) {
			float night = max(smoothstep(0.10, 0.22, -f.sunDirWorld.w), eclipseNight);
			float3 st = float3(dot(L.celestial[0].xyz, dir), dot(L.celestial[1].xyz, dir), dot(L.celestial[2].xyz, dir));
			if (L.night.x > 0.0) {
				behind = shadeStarField(st, dir, f, L, L.renderScale.x, pixelAngle, night);
				if (M.count.x > 0) behind += shadeMeteors(dir, pixelAngle, M);
				behind *= 0.9 * L.night.x;
			}
			if (L.night.y > 0.0) behind += shadeMilkyWay(st, milkyWay, night) * L.night.y;
			// Lunar glare fades with the phase. Keep the existing weather fade and twilight extinction.
			float glare = 0.85 * f.moonDirWorld.w * smoothstep(0.94, 0.999, cm);
			float ext = shadeStarExtinction(dir, L, atmosphere.a, glare, night);
			behind *= brightness * ((1.0 - rain) * above) * ext;
		}
		float cover = 0.0;
		float3 moonLight = float3(0.0);
		// moon
		if (atMoon) {
			float moonUp = smoothstep(-0.02, 0.02, md.y);
			if (ownMoon) {
				// the moon's north is the sky's: the path's north pole projected on the disc (the face turns through the night)
				float3 up = shadeMoonUp(md, -L.celestial[2].xyz, L.celestial[3].z);
				float3 right = cross(md, up);
				float2 q = float2(dot(dir, right), dot(dir, up)) / sin(rm);
				if (dot(q, q) < 1.0) {
					float3 moon = shadeMoonDiscColour(shadeMoonDisc(q, md, up, sd, L.celestial[3], rm, max(pixelAngle / rm, 0.004), L.night.w,
						moonAlb, moonNrm, L.celestial[1].w), q, L) * shadeMoonAir(md);
					// (the whole sky x 0.2 inside the disc darkened the twilight air in front of it: a dark disc above the antisolar
					// horizon at dusk, on the unlit part of the moon)
					cover = moonUp * (1.0 - smoothstep(0.9, 1.0, length(q)));
					moonLight = moon * 0.9 * (1.0 - 0.85 * rain) * L.celestial[0].w; // celestial[0].w: the daytime moon's gain
				}
			} else {
				// (pack moon) the kept texture's disc hides what lies behind it too; its light is the texture's (celestial.fs.metal)
				cover = moonUp * (1.0 - smoothstep(0.9, 1.0, acos(clamp(cm, -1.0, 1.0)) / rm));
			}
		}
		sky += behind * (1.0 - cover) + moonLight * cover;
	}
	return sky;
}

// (mcopt.shade.water.starRefl) The mirrored sky's luma (pre-exposure) above which a pixel may hold a star: 1.3 times the plain
// sky's brightest this frame, straight up or on the horizon. ShadeFrame.pack takes it from the nine colours it packs and puts it
// in horizon[7].w: found here from the uniforms, by every mirrored sky pixel, it cost 0.04 ms a frame on a lake at 4K.
// 0 where nothing packed it (an offline tool's own frame): every pixel is looked at then. One value for the whole sky: a faint
// star over a zenith darker than the brightest horizon by more than its own excess is not looked at and keeps its full share.
static inline float shadeStarGate(constant ShadeFrame &f) {
	return f.horizon[7].w;
}

// (mcopt.shade.water.starRefl) The stars as shadeSkyRadiance2 draws them toward dir (pre-exposure), without the Milky Way and
// the moon's disc, for the water that mirrors them: the catalogue itself, so only stars are found (not a lit point on far land,
// a spark or a cloud's edge in the mirrored image). atmoA: the sky LUT's alpha toward dir; widen: the spots' width times this
// (the mirrored image is last frame's, softened by the TAA).
static float3 shadeStarsSeen(float3 dir, constant ShadeFrame &f, constant ShadeLook &L, float atmoA, float pixelAngle, float widen) {
	float rain = f.weather.x;
	float brightness = f.weather.w * (1.0 - rain);
	if (!shadeFeature(L, SHADE_FEATURE_STARS) || L.night.x <= 0.0 || brightness <= 0.0 || dir.y <= -0.03) return float3(0.0);
	float night = smoothstep(0.10, 0.22, -f.sunDirWorld.w);
	float3 st = float3(dot(L.celestial[0].xyz, dir), dot(L.celestial[1].xyz, dir), dot(L.celestial[2].xyz, dir));
	float3 stars = shadeStarField(st, dir, f, L, L.renderScale.x * widen, pixelAngle, night) * (0.9 * L.night.x);
	float glare = 0.85 * f.moonDirWorld.w * smoothstep(0.94, 0.999, dot(dir, f.moonDirWorld.xyz));
	float ext = shadeStarExtinction(dir, L, atmoA, glare, night);
	return stars * (brightness * (1.0 - rain) * smoothstep(-0.03, 0.01, dir.y) * ext);
}

// (rainbow) The rainbow after rain (ShadeLook.user6.x: how much shows, weather.Rainbow): rgb the light the shower's drops send
// to the eye along dir, a the share of what lies behind them that they take. The primary bow sits 42 degrees from the point
// opposite the sun, red outside; the secondary at 52, fainter, its colours the other way round. Both a little wider than the
// real ones (3.2 and 4.4 degrees for about 2 and 3.5): at a game's field of view the real width is a few pixels. Lit by the
// sun's light at the ground, so the bow reddens toward sunset as the real one does. Inside the primary the drops send a pale
// veil of the same light (fading toward the middle, rosy under the violet): the sky in the bow is lighter than the sky around
// it. The drops are a curtain of rain as well: grey with the sky's light, it takes a share of what lies behind it, most low
// over the horizon opposite the sun (the eye looks through the most rain there; the horizon's own haze stands in front of
// it), less higher up and to the sides: the dark ground a bow stands out against. Rain hangs under the clouds, between the
// eye and them, so the sky draws all of this over its clouds (sky.fs.metal). The rings' light reaches distant terrain
// through its air fog (rainbowLand). Where the clouds' base is nearer than the shower's near edge the
// eye reaches no drop under them, and the bow fades toward its top with the eye close under the clouds (user6.w,
// the base's height over the eye in shower distances). The sun it stands opposite of is user6.yz, not the frame's: a
// Minecraft day lasts twenty minutes, its sun moves 0.3 degrees a second, and a bow that followed it rose or sank by 18
// degrees a minute, so it keeps the place it formed at (weather.Rainbow). (As it first was, added last over the land too, it
// showed in patches against the near clouds and seemed to ride toward the player with them; behind every cloud, as it was
// next, a clouded sky hid it; behind the near clouds only, they still covered its top.) Own code and constants. The legacy
// colours are three bands (red, with a little of it again at the violet end, green and blue) across the bow's width t
// (0 inside, 1 outside), faded out at both edges, the outer one sharper.
#define SHADE_RAINBOW_GAIN 0.15 // the bow's radiance over the sun's light at the ground, at full strength and 100 % (0.20 was
                                 // too strong next to the sky in game: 75 % of it read as the natural bow)
#define SHADE_RAINBOW_SECOND 0.2 // the secondary bow's light over the primary's
#define SHADE_RAINBOW_VEIL 0.12 // the pale veil inside the primary over the bow's own light
#define SHADE_RAINBOW_CURTAIN 0.6 // the share of the light behind it the rain's curtain would take at the horizon opposite the sun, at
                                  // 100 % (0.46 at most, 9 degrees up; 0.8 with the gain at 0.20)
#define SHADE_RAINBOW_DARKEST 0.9 // the most of it, however high the player's amount: past 100 % the curtain darkens with the bow's light
                                  // (the light alone, as it was, hardly showed past 100 %: the tone curve takes most of it back)
#define SHADE_RAINBOW_GREY 0.15 // the curtain's own light over the sky's light on the ground (ShadeFrame.ambientSky), half its colour
#define SHADE_RAINBOW_FAR 3.0 // the shower's far edge over its near one: with the clouds' base beyond it the eye reaches all of its drops
static inline float shadeBowBand(float x) {
	float k = saturate(1.0 - x * x);
	return k * k;
}
static inline float3 shadeBowColour(float t) {
	float3 c = float3(shadeBowBand((t - 0.80) / 0.36) + 0.18 * shadeBowBand((t - 0.06) / 0.26), shadeBowBand((t - 0.52) / 0.30),
		1.15 * shadeBowBand((t - 0.24) / 0.30));
	return c * (smoothstep(0.0, 0.12, t) * smoothstep(1.0, 0.93, t));
}
static inline float4 shadeBowProfile(float t, constant ShadeLook &L) {
	if ((int(L.rainbow.x) & 1) == 0) return float4(shadeBowColour(t), 0.0);
	// Overlap the channel responses across the band, like a spectrum blurred by a spread of drop sizes. The weaker
	// red response at the inner end gives violet as it overlaps blue.
	float r = shadeBowBand((t - 0.88) / 0.47), v = shadeBowBand((t - 0.08) / 0.29);
	float g = shadeBowBand((t - 0.55) / 0.45), b = shadeBowBand((t - 0.24) / 0.40);
	float fade = smoothstep(0.0, 0.18, t) * (1.0 - smoothstep(0.89, 1.0, t));
	// The red crest gets a narrow lift and less green overlap. Keep more of the blue trim through its outer fade,
	// where pink reappeared as the trim fell away. Both the lift and trim ease back into the original overlap toward yellow.
	float crest = shadeBowBand((t - 0.92) / 0.20);
	float3 colour = float3(1.12 * r + 0.43 * v + 0.16 * crest, (0.91 * g + 0.045 * r) * (1.0 - 0.90 * crest), 0.96 * b);
	float mask = r * fade, keep = 1.0 - mask;
	keep *= keep;
	return float4(colour * fade, mix(0.90 * mask, 1.0 - keep * keep, crest));
}
static inline float shadeRainbowCos(float3 dir, constant ShadeFrame &f, constant ShadeLook &L) {
	// the cosine of the angle from the point opposite the bow's sun (user6.yz along the sun's path, tilted as the frame's)
	return -dot(dir, float3(L.user6.y, L.user6.z * f.sunPath.y, L.user6.z * f.sunPath.x));
}
static inline float4 shadeRainbowRings(float a, constant ShadeLook &L) {
	float t1 = (a - 39.6) / 3.2, t2 = (54.6 - a) / 4.4;
	if (t1 > 0.0 && t1 < 1.0) return shadeBowProfile(t1, L);
	if (t2 > 0.0 && t2 < 1.0) {
		int loss = (int(L.rainbow.x) >> 1) & 511;
		if (loss == 511) return float4(0.0);
		return shadeBowProfile(t2, L) * (SHADE_RAINBOW_SECOND * (1.0 - float(loss) / 511.0));
	}
	return float4(0.0);
}
static inline float shadeRainbowFeet(constant ShadeLook &L) {
	return float((int(L.rainbow.x) >> 10) & 127) * 0.01;
}
// Meet the existing curtain at nine degrees. Carry a trace through the horizon for views down from a hill.
static inline float shadeRainbowHeight(float dy) {
	return smoothstep(-0.03, 0.16, dy);
}
// Direct sunlight on the visible part of the shower. Project the ray once, as for the light shafts.
// Sample the middle of each third, stopping at the cloud ceiling or the first opaque surface.
static inline float shadeRainbowSun(float3 dir, float showerEnd, constant ShadeLook &L, constant ShadeResources *R) {
	int shadows = int(L.rainbow.x) >> 17;
	if (shadows == 0 || L.clouds0.z <= 0.001 || R == nullptr) return 1.0;
	float near = L.rainbow.z;
	float step = near * (min(showerEnd, SHADE_RAINBOW_FAR) - 1.0) / 3.0;
	ShadeCloudRay ray = shadeCloudRay(dir, L);
	float sun = shadeCloudShadowRay(ray, near + 0.5 * step, L, R->cloudShadow)
		+ shadeCloudShadowRay(ray, near + 1.5 * step, L, R->cloudShadow)
		+ shadeCloudShadowRay(ray, near + 2.5 * step, L, R->cloudShadow);
	return mix(1.0, sun / 3.0, float(shadows) * 0.01);
}
static __attribute__((noinline)) float4 shadeRainbow(float3 dir, float3 sky, constant ShadeFrame &f, constant ShadeLook &L,
		constant ShadeResources &R) {
	float c = shadeRainbowCos(dir, f, L);
	if (dir.y <= -0.2 || f.lightDirWorld.w < 0.5 || c < 0.17) return float4(0.0); // by day only
	// the drops the eye reaches under the clouds: fewer where the clouds' base is nearer than the shower; and down to the land
	// that hides the bow's feet (from a hill the sky shows below the horizon)
	float showerEnd = L.user6.w / max(dir.y, 1e-3);
	float reach = smoothstep(-0.2, -0.03, dir.y) * smoothstep(1.0, SHADE_RAINBOW_FAR, showerEnd);
	// the curtain: within 55 degrees of the point opposite the sun (none past 80), thinner with the height, and rising out of
	// the horizon's haze (whole from 9 degrees up: the far land fades into that haze, and stood out white against a curtain
	// that reached down to it)
	float dark = min(SHADE_RAINBOW_CURTAIN * L.user6.x, SHADE_RAINBOW_DARKEST) * smoothstep(0.17, 0.574, c) * (0.5 / (0.5 + max(dir.y, 0.0)))
		* smoothstep(0.02, 0.16, dir.y) * reach;
	float3 light = mix(f.ambientSky.rgb, float3(shadeLuma(f.ambientSky.rgb)), 0.5) * (SHADE_RAINBOW_GREY * dark);
	// the bow: 55 .. 39 degrees, .. 15.6 with the veil inside
	if (c < 0.574 || c > 0.963) return float4(light, dark);
	float feet = shadeRainbowFeet(L);
	if (feet > 0.0) reach *= mix(1.0, shadeRainbowHeight(dir.y), feet);
	float a = acos(c) * 57.29578;
	float4 rings = shadeRainbowRings(a, L);
	// The grey curtain remains under a cloud. Only the rings, their colour correction and the inner veil need sun.
	if (reach <= 0.0 || (a >= 42.8 && !any(rings.rgb > 0.0))) return float4(light, dark);
	reach *= shadeRainbowSun(dir, showerEnd, L, &R);
	float3 bow = rings.rgb;
	float veil = saturate(1.0 - (39.6 - a) / 24.0);
	if ((int(L.rainbow.x) & 1) != 0) {
		bow += SHADE_RAINBOW_VEIL * veil * veil * (1.0 - smoothstep(39.0, 41.1, a));
		// Red light over a blue sky reads pink. At the red lobe only, trim the blue above green in the light behind
		// the curtain. With a grey or warm background there is no blue excess to take away.
		light.b -= max(0.0, sky.b - sky.g) * (1.0 - dark) * saturate(rings.w * L.user6.x * reach);
	} else {
		// the legacy veil's rosy edge under the violet, 5 degrees wide (the supernumerary bows, too fine to tell apart)
		float edge = saturate(1.0 - (39.6 - a) / 5.0);
		bow += SHADE_RAINBOW_VEIL * (veil * veil + float3(2.0, 1.44, 2.0) * (edge * edge)) * (1.0 - smoothstep(39.6, 42.2, a));
	}
	return float4(light + f.sunColor.rgb * bow * (SHADE_RAINBOW_GAIN * L.user6.x * reach), dark);
}

// (rainbowLand) The rings' light from the part of the shower in front of a distant surface. The cloud ceiling and the
// surface both stop the ray through the drops. Added to the terrain's air fog before exposure and foreground clouds, with
// none of the broad sky curtain or inner veil. Even with a shower starting at the eye, the first 96 blocks stay clear.
static __attribute__((noinline)) float3 shadeRainInscatter(float3 p, constant ShadeFrame &f, constant ShadeLook &L) {
	if (f.flags.x != SHADE_DIM_OVERWORLD || f.flags.y != 0 || f.fogColor.a >= 0.5 || f.lightDirWorld.w < 0.5
		|| (L.clouds0.w > 0.5 && L.clouds0.x <= 0.0) || shadeAirSun(L) <= 0.0) return float3(0.0);
	float near = L.rainbow.z;
	float3 ray = p - shadeEye(f.invViewProj); // the same eye as the sky's, including view bobbing
	float d2 = dot(ray, ray), start = max(96.0, near);
	if (d2 <= start * start) return float3(0.0);
	float invDist = rsqrt(d2);
	float3 dir = ray * invDist;
	if (dir.y <= -0.2) return float3(0.0);
	float c = shadeRainbowCos(dir, f, L);
	// Cosines of 54.6..50.2 and 42.8..39.6 degrees, rounded out so the shared ring profile owns the edges.
	if (c < 0.57928 || c > 0.77052 || (c > 0.64012 && c < 0.73372)) return float3(0.0);
	float d = d2 * invDist;
	float showerEnd = min(d / max(near, 1e-3), L.user6.w / max(dir.y, 1e-3));
	float reach = smoothstep(1.0, SHADE_RAINBOW_FAR, showerEnd) * smoothstep(-0.2, -0.03, dir.y) * smoothstep(96.0, 192.0, d);
	// The feet over land fade with the height alone, the same curve as the sky's. Kept this small on purpose: this function
	// runs on every land pixel inside the bow, and with the aerial perspective and the cloud shadow taps compiled in, the
	// land's bow cost 3.9 ms more a frame even with both keys at 0 (registers, not work; shore pose, M1 Max, 2560x1440 at
	// 0.8). Noinline helpers for them were worse (+1.5 ms on all terrain). So the cloud shadows dim the sky's bow only.
	float feet = shadeRainbowFeet(L);
	if (feet > 0.0) reach *= mix(1.0, shadeRainbowHeight(dir.y), feet);
	if (reach <= 0.0) return float3(0.0);
	float3 bow = shadeRainbowRings(acos(c) * 57.29578, L).rgb;
	if (!any(bow > 0.0)) return float3(0.0);

	return f.sunColor.rgb * bow * (0.55 * SHADE_RAINBOW_GAIN * L.user6.x * L.rainbow.y * reach * shadeAirSun(L));
}
static inline float3 shadeRainbowFog(float3 radiance, float3 p, constant ShadeFrame &f, constant ShadeLook &L) {
	if (L.rainbow.y <= 0.0 || L.user6.x <= 0.0) return radiance;
	return radiance + shadeRainInscatter(p, f, L);
}

#endif
