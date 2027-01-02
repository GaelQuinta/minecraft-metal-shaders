// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// M3 (bible E17): entities, block entities (chests, signs, item frames, banners), dropped items, armour, moving blocks and
// particles lit by OUR lighting model in the HDR world target, instead of vanilla's two fixed "cardinal" lights times the
// lightmap. mcopt.metal.shade.ShadeEntity patches the game's own SPIR-V-Cross stages for the HDR variants of those pipelines
// (their RGBA8 pipelines, used by the GUI and the first-person hand, stay vanilla):
//   vertex:   + camera-relative world position, world normal (0 when the vertex format has none), the raw vertex colour (no
//               cardinal light) and the lightmap coordinates / 240 (x block, y sky) as extra outputs (locn 12-15);
//   fragment: after the game's own colour (alpha, cutout discard and dissolve stay the game's), the colour is replaced by
//               shadeEntityShade(): albedo = texture x raw colour x ColorModulator with the hurt / creeper overlay, lit by
//               shadeLit2 (sun or moon N.L with the shadow map, directional sky light, warm fill, block light curve, cave
//               minimum), + the dynamic lights (m3-lights' irradiance volume), fogged like terrain (shadeFogAir2) and exposed (shadeFinish2).
// Outside the overworld the game's colour is kept (as terrain does), converted to scene-linear, unless the dims module lights
// the Nether / End per pixel (shadeLitDims, like their terrain).
#ifndef MCOPT_SHADE_ENTITY
#define MCOPT_SHADE_ENTITY

#if defined(MCOPT_HAND_SCENE) && !defined(MCOPT_HAND)
#define MCOPT_HAND
#endif

#define SHADE_ENT_ENTITY 0    // mobs, players, block entities, armour, items: real vertex normals
#define SHADE_ENT_BLOCK 1     // moving / falling blocks (no normal attribute: flat normal from the position's derivatives)
#define SHADE_ENT_PARTICLE 2  // particles (camera-facing quads: lit as thin two-sided surfaces)
#define SHADE_ENT_HAND 3      // the first-person hand and held items (MCOPT_HAND: after the final pass, into RGBA8)

// M3 dynamic lights (m3-lights, dynlight.metal; SHADE_DYNLIGHT is defined by its prelude when the module is on): the
// module's light list and irradiance volume, appended to the patched entry point by ShadeEntity.fragmentPatch (buffer 24,
// textures 23-25: free in these stages) and passed through to shadeEntityShade.
#ifdef SHADE_DYNLIGHT
#define SHADE_ENT_DL_PARAMS , constant ShadeDynLights &dl, texture3d<half> dlIrr, texture3d<half> dlDir
#define SHADE_ENT_DL_ARGS , mcoptDL, mcoptDLIrr, mcoptDLDir
#else
#define SHADE_ENT_DL_PARAMS
#define SHADE_ENT_DL_ARGS
#endif

#if defined(SHADE_COLOR_LIGHT) && !defined(MCOPT_HAND)
#define SHADE_ENT_CL_PARAMS , constant ShadeColorLights &cl, texture3d<float> clFine, texture3d<float> clOre
#define SHADE_ENT_CL_ARGS , mcoptCL, mcoptCLFine, mcoptCLOre
#else
#define SHADE_ENT_CL_PARAMS
#define SHADE_ENT_CL_ARGS
#endif

// labPBR (_n, _s) and OptiFine-style emissive (_e) maps of the texture in Sampler0 (ShadeEntityPbr binds them per draw).
// cfg is one RGBA8 texel: normal, specular and emission strength / 2; a = flags / 255 (1 normals, 2 specular, 4 emissive,
// 8 flip the normals' Y).
#ifdef SHADE_ENT_PBR
#define SHADE_ENT_PBR_PARAMS , texture2d<float> pbrN, texture2d<float> pbrS, texture2d<float> pbrE, texture2d<float> pbrCfg
#define SHADE_ENT_PBR_ARGS , mcoptPbrN, mcoptPbrS, mcoptPbrE, mcoptPbrCfg
constexpr sampler shadeEntPbrSampler(filter::nearest, mip_filter::linear, address::clamp_to_edge);

static inline float shadeEntGgx(float3 n, float3 v, float3 l, float alpha) { // v points from the eye to the surface
	float3 h = normalize(l - v);
	float nh = saturate(dot(n, h)), nl = saturate(dot(n, l)), nv = max(dot(n, -v), 1e-3);
	float a2 = alpha * alpha, dd = nh * nh * (a2 - 1.0) + 1.0;
	float gv = nl * sqrt(nv * nv * (1.0 - a2) + a2), gl = nv * sqrt(nl * nl * (1.0 - a2) + a2);
	return a2 / (dd * dd) * (0.5 / max(gv + gl, 1e-5)) * nl;
}
#else
#define SHADE_ENT_PBR_PARAMS
#define SHADE_ENT_PBR_ARGS
#endif

// The hand's model-view matrix: its vertex positions and normals are not necessarily in view space, this takes them there.
#if defined(MCOPT_HAND) && defined(SHADE_ENT_PBR)
#define SHADE_ENT_HAND_PARAMS , float4x4 handMV
#else
#define SHADE_ENT_HAND_PARAMS
#endif

// MCOPT_HAND: the hand draws after the final pass into the display-referred main target: shade in HDR, then the same display
// transform as the world (Shade Filmic + grade, shadeDisplay) and the sRGB encoding; no fog (bible E17).
// MCOPT_HAND_SCENE (mcopt.shade.handInScene): the hand draws into the HDR scene after TAA, before bloom and the
// tone map, and keeps its radiance pre-exposed like the world's.
static inline float4 shadeEntityOut(float3 preExposed, float alpha, constant ShadeLook &L) {
#if defined(MCOPT_HAND) && !defined(MCOPT_HAND_SCENE)
	return float4(shadeLinearToSrgbExact(saturate(shadeDisplayFinal(preExposed, L))), alpha);
#else
	return float4(preExposed, alpha);
#endif
}

#ifdef MCOPT_HAND
// (mcopt.shade.handGlow, live; ShadeHandGlow.on) A lamp held in the first-person hand glows as the placed block does. The hand's
// light coordinates are the player's, not the lamp's own level, so ShadeLook.handGlow.x / y carry what the item on the screen's
// right / left side gives off (ShadeHandGlow: its light level, the kind of its light; 0 = nothing, always 0 while off). With
// that level in place of the texel's block light, the same tests and gains as the placed block's (terrain_own.metal): which
// texels glow, the share of their own light they keep, their glow's colour and strength. The lava bucket's lava and the sea
// lantern are found by colour here (the terrain keys them by their atlas sprites; an item draws from its own sprite).
// texel: the item's colour as drawn (display-encoded); p: the stage's position, camera-relative and world-aligned.
static inline float3 shadeHandGlow(float3 radiance, float3 texel, float3 p, constant ShadeLook &L, constant ShadeFrame &f) {
	// 26.3's renderItemInHand turns the pose by the inverse view rotation and the model-view by the view rotation, so the
	// side of the screen is the view-space x, not p.x (that is the world's x: the side then followed the way the player
	// faced). Bits 9 and up of handGlow.x are the hand in the scene's (ShadePixelGi), not the item's.
	int code = int((f.view * float4(p, 0.0)).x >= 0.0 ? L.handGlow.x : L.handGlow.y) & 511;
	if (code == 0 || L.user0.w <= 0.0) return radiance;
	float blockLight = float(code & 15) * (1.0 / 15.0);
	if (blockLight <= 0.42) return radiance;
	float3 glow = float3(0.0);
	float keep = 1.0;
	if ((code & 128) != 0) {
		// the lava bucket: its orange texels, not the iron's grey
		float cov = smoothstep(0.25, 0.40, texel.r - texel.b) * smoothstep(0.55, 0.70, texel.r);
		if (cov > 0.0) {
			if (shadeEmLook(L, SHADE_EM_LAVA)) keep = mix(1.0, 0.15, cov);
			glow = shadeLavaGlow(texel, float2(0.0), 0.0, 0.0, false, L) * cov;
		}
	} else if (blockLight > 0.90 && texel.r > 0.86) {
		half luma = shadeLumaH(half3(texel));
		float warmCov = smoothstep(0.90, 0.94, blockLight)
			* smoothstep(0.86, 0.93, texel.r)
			* smoothstep(0.10, 0.20, texel.r - texel.b)
			* smoothstep(0.58, 0.78, float(luma));
		if (warmCov > 0.0) {
			if (shadeEmLook(L, SHADE_EM_WARM)) keep = 1.0 - 0.65 * warmCov;
			glow = shadeWarmGlow(texel, luma, warmCov, false, L);
		}
	}
	if (all(glow == 0.0) && blockLight > 0.96 && shadeEmLook(L, SHADE_EM_TINT) && (code & 256) != 0
		&& texel.b >= texel.r - 0.02 && texel.g > 0.55) {
		float cov = smoothstep(0.96, 0.99, blockLight) * smoothstep(0.55, 0.70, texel.g);
		keep = 1.0 - 0.85 * cov;
		glow = shadeCoolGlow(float3(shadeToLinear(half3(texel))), cov) * L.user0.w;
	}
#ifdef SHADE_COLOR_LIGHT
	// the coloured flames (soul, copper, redstone), as the terrain's colour-light branches, the light's colour from the item
	if (all(glow == 0.0)) {
		if (blockLight > 0.58 && (code & 16) != 0 && texel.b > 0.72 && texel.b > texel.r + 0.12 && texel.g > texel.r) {
			half cHot = smoothstep(0.60h, 0.92h, shadeLumaH(half3(texel)));
			float cov = smoothstep(0.72, 0.88, texel.b) * smoothstep(0.12, 0.24, texel.b - texel.r);
			glow = mix(float3(0.10, 0.85, 1.0), float3(0.75, 0.98, 1.0), float(cHot)) * (cov * 8.5 * L.user0.w);
		} else if (blockLight > 0.82 && (code & 32) != 0 && texel.g > 0.76 && texel.g > texel.r + 0.12) {
			half gHot = smoothstep(0.65h, 0.92h, shadeLumaH(half3(texel)));
			float cov = smoothstep(0.76, 0.90, texel.g) * smoothstep(0.12, 0.24, texel.g - texel.r);
			glow = mix(float3(0.18, 1.0, 0.45), float3(0.75, 1.0, 0.85), float(gHot)) * (cov * 6.5 * L.user0.w);
		} else if ((code & 64) != 0 && texel.r > 0.78 && texel.r > texel.g + 0.28) {
			half rHot = smoothstep(0.50h, 0.85h, shadeLumaH(half3(texel)));
			float cov = smoothstep(0.78, 0.92, texel.r) * smoothstep(0.28, 0.44, texel.r - texel.g);
			glow = mix(float3(1.0, 0.12, 0.05), float3(1.0, 0.55, 0.40), float(rHot)) * (cov * 5.5 * L.user0.w);
		}
	}
#endif
	return radiance * keep + glow;
}
#endif

// vanilla: the game's final colour (display-referred sRGB, fogged), only its alpha is kept (and its colour outside the
// overworld); albedoSrgb: texture x raw vertex colour x ColorModulator (display-encoded, as vanilla multiplies it); overlay:
// vanilla's overlay texel (rgb, a = 1 - overlay strength; (0,0,0,1) for none); uvSize: the texture coordinates (xy) and the
// texture's size in texels (zw; the glow squid's look, shade_selflit.metal); p: camera-relative world position; nv: world
// normal (0: derive one); light: lightmap coordinates / 240 (x block, y sky); fog: x/y environmental start/end, z/w render
// distance start/end (the Fog uniform).
#ifdef MCOPT_GI_ENTITY
struct ShadeEntityGi { half4 material; float depth; half4 replaced; };
#endif
#ifdef MCOPT_GI
// The particles' GI variant (ShadeEntity, capture formats): the light volume of mcopt.shade.ptgi.test.translucents at
// fragment texture 38, read only while giControl.y carries a half above its bits (ShadePixelGi, after the resolve that
// filled it); otherwise the particle is lit exactly as without it.
#if defined(MCOPT_GI_PARTICLE) || defined(MCOPT_HAND_GI)
#define SHADE_ENT_GI_PARAMS , texture3d<half> giVolume
#else
#define SHADE_ENT_GI_PARAMS
#endif
#endif
// Vanilla already includes combined glint. Add it back only when replacing the game's shading.
static inline bool shadeEntityVanilla(constant ShadeFrame &f) {
#ifdef MCOPT_HAND
	return f.flags.x != SHADE_DIM_OVERWORLD || shadeDev(f, SHADE_DEV_FLAT_LIGHT);
#else
	return (f.flags.x != SHADE_DIM_OVERWORLD && !shadeDimsLit(f)) || shadeDev(f, SHADE_DEV_FLAT_LIGHT);
#endif
}

#ifndef MCOPT_HAND
// Use the available light at the silhouette. In caves, shadow alone can be 1 because the shadow map was skipped.
static __attribute__((noinline)) float3 shadeEntityRim(float3 n, float3 p, float3 sceneLight, half shadow, half sky,
                                                      constant ShadeFrame &f, float strength) {
	float3 toEye = shadeEye(f.invViewProj) - p;
	float grazing = 1.0 - saturate(dot(n, toEye) * rsqrt(max(dot(toEye, toEye), 1e-8)));
	float fres = grazing * grazing * grazing * grazing;
	half gate = f.flags.x == SHADE_DIM_END ? 1.0h : shadeSunGate(sky, f);
	float3 light = f.sunColor.xyz * float(shadow * gate) + f.ambientSky.xyz * (0.35 * float(shadeSkyCurve(sky)));
	float share = saturate(shadeLuma(max(sceneLight, 0.0)) * 6.0);
	return light * (fres * share * strength * 0.6);
}
#endif

static float4 shadeEntityShade(float4 vanilla, float4 albedoSrgb, float4 uvSize, float4 overlay, float3 p, float3 nv, float2 light, bool front, float4 frag,
                               int kind, float4 fog, texture2d<half> lut, sampler lutS, depth2d_array<float> shadowMap, sampler cmp,
                               constant ShadeFrame &f, constant ShadeLook &L, constant ShadeGpu &g, constant ShadeResources &R
                               SHADE_ENT_DL_PARAMS SHADE_ENT_CL_PARAMS SHADE_ENT_PBR_PARAMS SHADE_ENT_HAND_PARAMS
#ifdef MCOPT_GI
                               SHADE_ENT_GI_PARAMS
#ifdef MCOPT_GI_ENTITY
                               , thread ShadeEntityGi &gi
#endif
#endif
                               ) {
	// flat normal for formats without one (before any early return: the whole 2x2 quad takes part)
	float3 dpx = dfdx(p), dpy = dfdy(p);
#ifdef SHADE_ENT_PBR
	float2 du = dfdx(uvSize.xy), dv = dfdy(uvSize.xy);
#endif
#ifdef MCOPT_HAND_SCENE
	if (shadeEntityVanilla(f)) return float4(shadeVanillaOut(vanilla.rgb, L), vanilla.a);
	const bool dimsLit = false;
#elif defined(MCOPT_HAND)
	if (shadeEntityVanilla(f)) return vanilla;
	const bool dimsLit = false;
#else
	// Nether / End: the game's colour, unless the dims module (M3 skydims) lights the terrain there per pixel: then entities
	// and particles take the same light (shadeLitDims) and the final pass fogs them (else they read as dark, unfogged specks
	// over the dimension's lit haze)
	bool dimsLit = f.flags.x != SHADE_DIM_OVERWORLD && shadeDimsLit(f);
	if (shadeEntityVanilla(f)) return float4(shadeVanillaOut(vanilla.rgb, L), vanilla.a);
#endif
	float3 n;
	bool thin = kind == SHADE_ENT_PARTICLE;
	if ((kind == SHADE_ENT_ENTITY || kind == SHADE_ENT_HAND) && dot(nv, nv) > 0.01) {
		n = normalize(nv);
		if (!front) n = -n; // two-sided parts (no-cull pipelines) seen from behind
	} else {
		float3 nf = cross(dpx, dpy);
		n = nf * rsqrt(max(dot(nf, nf), 1e-30));
		if (dot(n, p) > 0.0) n = -n; // toward the camera
	}
	half3 c = half3(saturate(mix(overlay.rgb, albedoSrgb.rgb, overlay.a)));
	half3 albedo = shadeToLinear(c);
	int debug = f.flags.w;
#ifdef SHADE_ENT_PBR
	float4 cfg = pbrCfg.read(uint2(0));
	uint maps = debug == 0 ? uint(cfg.a * 255.0 + 0.5) : 0u;
	float3 mapN = n, emissive = float3(0.0);
	float4 mapS = float4(0.0);
	float mapAo = 1.0;
	if ((maps & 1u) != 0 && cfg.r > 0.0) {
		float4 nm = pbrN.sample(shadeEntPbrSampler, uvSize.xy, gradient2d(du, dv));
		float2 xy = nm.rg * 2.0 - 1.0;
		if (all(abs(nm.rg - 128.0 / 255.0) < 0.001)) xy = float2(0.0);
		if ((maps & 8u) != 0) xy.y = -xy.y;
		xy *= cfg.r * 2.0;
		float3 nn = normalize(float3(xy, sqrt(max(1.0 - dot(xy, xy), 0.001))));
		float det = du.x * dv.y - du.y * dv.x;
		float3 T = (dpx * dv.y - dpy * du.y) * sign(det), B = (dpy * du.x - dpx * dv.x) * sign(det);
		T -= n * dot(T, n);
		B -= n * dot(B, n);
		if (dot(T, T) > 1e-20 && dot(B, B) > 1e-20) mapN = normalize(normalize(T) * nn.x + normalize(B) * nn.y + n * nn.z);
		mapAo = mix(1.0, nm.b, saturate(cfg.r * 2.0));
	}
	if ((maps & 2u) != 0) mapS = pbrS.sample(shadeEntPbrSampler, uvSize.xy, gradient2d(du, dv));
	if ((maps & 4u) != 0) {
		float4 e = pbrE.sample(shadeEntPbrSampler, uvSize.xy, level(0.0));
		emissive = float3(shadeToLinear(half3(e.rgb))) * e.a;
	}
#endif
	if (debug == 3) albedo = half3(0.45h);
	half block = half(saturate(light.x)), sky = half(saturate(light.y));
	// Self-lit mobs, the glow squid and the glow particles (shade_selflit.metal; marked by ShadeSelfLitMixin and
	// ShadeGlowParticleMixin in the lightmap coordinates' low nibbles): lit by the world's light where they stand, and their
	// own light added below in their own colours, instead of the block light their renderer asks for, which is the amber of
	// torches here.
	float3 selfGlow = float3(0.0);
	float selfAlpha = 1.0, selfLit = 1.0, selfLevel = 0.0;
	bool selfWet = false; // a glow squid in water
	half selfSky = 0.0h;  // its sky light (whether the water above it is open to the sky)
	int selfKind = 0;
	bool selfMote = false;
	if (kind == SHADE_ENT_ENTITY || kind == SHADE_ENT_PARTICLE) {
		ShadeSelf self = shadeSelfRead(light, L);
		selfKind = self.kind;
		selfMote = self.mote;
		if (self.mote) {
			block = self.block;
			sky = self.sky;
#ifndef MCOPT_HAND
			// M3.3 (mcopt.shade.dims.motes): the Nether's dark suspended particles (warped spores, ash) lifted to a luminance floor
			if (kind == SHADE_ENT_PARTICLE && dimsLit && shadeDimKind(L) == 1 && shadeDimsBit(L, SHADE_DIMS_MOTES)) albedo = shadeDimsMote(albedo);
#endif
		} else if (self.kind != 0) {
			block = self.block;
			sky = self.sky;
			// (a particle faces the camera: no face shading)
			half form = kind == SHADE_ENT_PARTICLE ? half(1.0) : mix(half(1.0), shadeVanillaFace(half3(n), f.flags.x), half(0.7));
#ifdef SHADE_GLOW_SQUID
			if (self.kind == 2 && kind == SHADE_ENT_ENTITY && debug == 0) {
				ShadeSquid squid = shadeSquidLook(albedoSrgb.rgb, uvSize, n, p, float(form), self, f, L);
				albedo = mix(shadeToLinear(half3(saturate(overlay.rgb))), squid.albedo, half(saturate(overlay.a)));
				selfAlpha = squid.alpha;
				selfLit = squid.lit;
				selfLevel = squid.level;
				selfGlow = squid.glow;
				selfWet = self.wet;
				selfSky = self.sky;
			} else
#endif
			{
				selfGlow = shadeSelfGlow(albedo, self, form, f, L);
			}
		}
	}
	float ex = shadeExposure(f, g);
	// full-bright particles (flames, lava drips, sparks, enchanting glyphs: the game gives them lightmap 15/15) glow; not the
	// marked glow particles, whose coordinates reach 15/15 too (their own light is added below, in their own colours)
	if (kind == SHADE_ENT_PARTICLE && selfKind == 0 && !selfMote && light.x > 0.99 && light.y > 0.99) {
		float3 rad = albedo.b > albedo.r * 1.35h
			? float3(albedo) * 7.5
			: float3(albedo) * float3(f.ambientBlock.xyz) * 3.8 + float3(albedo) * 0.9;
		return shadeEntityOut(shadeFinish2(rad, 0.0, f, L, ex), vanilla.a, L);
	}
	half3 hn = half3(n);
	half shadow;
#ifdef MCOPT_GI_ENTITY
	float weight = 0;
	float3 replaced = 0;
	float transmission = 1;
#ifdef SHADE_ENT_PBR
	half3 giScale = half3(1.0h); // what the maps take from the albedo the traced light multiplies
#endif
	if (L.giControl.x > .5 && L.giControl.z > .5 && (f.flags.x == SHADE_DIM_OVERWORLD || dimsLit)
			&& debug == 0 && shadeFeature(L, SHADE_FEATURE_LIGHT_V2)) {
		float3 local = p - L.giScene.xyz, edge = min(local, L.giScene.w - local);
		weight = smoothstep(1.0, 3.0, min3(edge.x, edge.y, edge.z));
	}
#endif
	float3 radiance;
#ifndef MCOPT_HAND
	// Entity casters are a frame old. Move the receiver 0.1 block toward the sun or the End's key light to avoid self-shadow.
	float3 ps = p + f.lightDirWorld.xyz * 0.1;
#else
	float3 ps = p;
#endif
	if (dimsLit) { // the Nether (no shadows) / the End (its key light's shadow map)
		shadow = f.flags.x == SHADE_DIM_END ? shadeShadow(shadowMap, cmp, f, ps, hn, thin) : half(1.0);
#ifdef SHADE_ENT_PBR
		hn = half3(mapN);
#endif
#ifdef MCOPT_GI
		radiance = shadeLitDims(albedo, hn, block, shadow, thin, false, p, f, L
#ifdef MCOPT_GI_ENTITY
			, weight > 0 ? &replaced : nullptr, weight > 0 && L.giControl.w > .5
#endif
		);
#else
		radiance = shadeLitDims(albedo, hn, block, shadow, thin, false, p, f, L);
#endif
	} else {
		shadow = sky <= 0.3h ? half(1.0) : shadeShadow(shadowMap, cmp, f, ps, hn, thin);
#ifdef SHADE_ENT_PBR
		hn = half3(mapN);
#endif
#ifndef MCOPT_HAND
		// M3 clouds: the volumetric clouds' shadow on mobs like on the terrain (1 when the clouds are off; not the hand: hand-space p)
		if (sky > 0.3h && shadow > 0.0h) shadow *= half(shadeCloudShadow(p, L, R.cloudShadow));
#endif
#ifdef MCOPT_GI
#ifdef MCOPT_GI_PARTICLE
		// The traced light where the particle stands, for its facing (giTranslucentLight, ptgi_guides.metal), in place of the
		// raster's sky, fill and block light, as composition does for a receiver; the sun and moving lights stay the raster's.
		float3 particleReplaced = 0;
		float4 particleTraced = 0;
		float particleMark = fract(L.giControl.y); // .5 the volume; test aids: .25 the light coordinates, .75 the raster's light
		if (particleMark > .4 && particleMark < .6 && L.giControl.z > .5 && debug == 0 && !SHADE_CAMERA_UNDERWATER(f) &&
		    shadeFeature(L, SHADE_FEATURE_LIGHT_V2)) {
			particleTraced = giTranslucentLight(giVolume, L.giScene.xyz, p, n);
		}
#endif
#ifdef MCOPT_HAND_GI
		// (mcopt.shade.handInScene with path tracing) The traced light where the hand is, for its facing, from the light volume
		// over the near scene (giTranslucentLight, as the particles take it) in place of the raster's sky, fill and block light;
		// the sun stays the raster's with its shadow map. Read only while handGlow.x carries bit 512 (ShadePixelGi: this frame's
		// volume exists and is bound at texture 38). p and n are camera-relative and world-aligned.
		float3 handReplaced = 0;
		float4 handTraced = 0;
		if ((int(L.handGlow.x) & 512) != 0 && L.giControl.z > .5 && debug == 0 && !SHADE_CAMERA_UNDERWATER(f) && shadeFeature(L, SHADE_FEATURE_LIGHT_V2))
			handTraced = giTranslucentLight(giVolume, L.giScene.xyz, p, n);
		// The volume holds no moving light (its estimates sample placed lamps, sky and bounce only), so a held lamp's light,
		// which reaches the hand as its block light (DynLightEntityRendererMixin raises the player's light to it), stays the
		// raster's: handGlow.x bits 10 to 13 carry the level the player's held lamps give where it stands (ShadePixelGi, with
		// bit 512; 0 when nothing held glows). While a lamp is held and the volume is read, the hand's block light is that
		// level alone and is not replaced: the held lamp's light from the raster, every placed lamp's from the volume on top.
		// (Not "where that level is the hand's block light": beside placed lamps brighter than a soul lantern the hand's
		// block light is theirs, it was replaced, and the lamp in the hand went dark again.)
		int handLevel = (int(L.handGlow.x) >> 10) & 15;
		bool handHeld = handLevel > 0 && handTraced.w > 0.0;
		radiance = shadeLit2(albedo, hn, sky, handHeld ? half(float(handLevel) / 15.0) : block, shadow, thin, false, f, L, 1.0, float3(0.0), 0.0h, false, 0.0h,
			handTraced.w > 0.0 ? &handReplaced : nullptr, L.giControl.w > .5 && !handHeld);
		if (handTraced.w > 0.0) radiance = max(radiance + handTraced.w * (float3(albedo) * handTraced.rgb - handReplaced), 0.0);
#elif defined(MCOPT_HAND)
		radiance = shadeLit2(albedo, hn, sky, block, shadow, thin, false, f, L
#ifdef MCOPT_GI_ENTITY
			, 1.0, float3(0.0), 0.0h, false, 0.0h, weight > 0.0 ? &replaced : nullptr, L.giControl.w > .5
#endif
		);
#else
		half weak = 0.0h;
#ifdef SHADE_COLOR_LIGHT
		if (L.dt.z > 0.0 && block > 0.0h && sky < half(5.0 / 15.0)) {
			float3 local = p + f.cameraFract.xyz;
			float3 base = floor(local);
			float coverage = shadeClWeakAt(cl, clFine, int3(f.cameraBlock.xyz) + int3(base), local - base, float(block), float(sky));
			weak = shadeCaveWeakBlend(sky, half(coverage), L);
		}
#endif
		radiance = shadeLit2(albedo, hn, sky, block, shadow, thin, false, f, L, 1.0, p, weak, false
#ifdef MCOPT_GI_ENTITY
			, 0.0h, weight > 0.0 ? &replaced : nullptr, L.giControl.w > .5
#endif
#ifdef MCOPT_GI_PARTICLE
			, 0.0h, particleTraced.w > 0.0 ? &particleReplaced : nullptr, L.giControl.w > .5
#endif
		);
#endif
#ifdef MCOPT_GI_PARTICLE
		if (particleTraced.w > 0.0) radiance = max(radiance + particleTraced.w * (float3(albedo) * particleTraced.rgb - particleReplaced), 0.0);
		// (mcopt.shade.ptgi.test.translucents.particleDebug, a test aid: what the particle's raster light is made of)
		if (particleMark > .2 && particleMark < .3) return shadeEntityOut(float3(float(block), float(sky), 0.0), vanilla.a, L);
		if (particleMark > .7) return shadeEntityOut(radiance / max(float3(albedo), 0.02) * ex, vanilla.a, L);
#endif
#else
#ifdef MCOPT_HAND
		radiance = shadeLit2(albedo, hn, sky, block, shadow, thin, false, f, L);
#else
		half weak = 0.0h;
#ifdef SHADE_COLOR_LIGHT
		if (L.dt.z > 0.0 && block > 0.0h && sky < half(5.0 / 15.0)) {
			float3 local = p + f.cameraFract.xyz;
			float3 base = floor(local);
			float coverage = shadeClWeakAt(cl, clFine, int3(f.cameraBlock.xyz) + int3(base), local - base, float(block), float(sky));
			weak = shadeCaveWeakBlend(sky, half(coverage), L);
		}
#endif
		radiance = shadeLit2(albedo, hn, sky, block, shadow, thin, false, f, L, 1.0, p, weak);
#endif
#endif
		// (FT2.7, audit idx 74) a lightning flash lights mobs, players and chests like the terrain (weather_surface.metal shadeWxFlash):
		// they stood dark on the flashing ground. Not the hand's normal (hand space): a fixed 0.65 there
		if (L.flash.w > 0.0) {
			half gk = shadeSkyCurve(sky);
#ifdef MCOPT_HAND
			float ndl = 0.65;
#else
			float ndl = saturate(dot(n, L.flash.xyz)) * 0.65 + 0.35;
#endif
			radiance += float3(albedo) * float3(0.78, 0.86, 1.0) * (L.flash.w * ndl * float(gk * gk));
		}
	}
	// (the glow squid's clear body, below) the world's light on it: taken before the dynamic lights, the glow squid's own among them
#ifdef SHADE_GLOW_SQUID
	bool selfClear = min(selfAlpha, selfLit) < 1.0;
	float selfWorld = selfClear ? max(shadeLuma(radiance), 0.0) : 0.0;
#endif
	int dynKind = kind == SHADE_ENT_PARTICLE ? SHADE_DYN_PARTICLE : kind == SHADE_ENT_HAND ? SHADE_DYN_HAND : SHADE_DYN_ENTITY;
	radiance += shadeDynamicLights(shadeDynIn(p, n, float3(albedo), frag.xy, sky, block, dynKind), f, L, &R);
#ifdef SHADE_DYNLIGHT
	// the dynamic lights as the terrain takes them (irradiance volume, per pixel). Not the hand: its p is hand space, and
	// m3-lights' DynLightEntityRendererMixin already raised the local player's packed light (block light here) to the
	// dynamic level at the player.
#ifdef MCOPT_GI
	if (kind != SHADE_ENT_HAND) {
		float3 moving = float3(albedo) * shadeCaveDynamicColor(sky, f, L) * shadeDynamicLightsVol(dl, dlIrr, dlDir, p, n, thin, block);
		radiance += moving;
#ifdef MCOPT_GI_ENTITY
		if (weight > 0.0 && (uint(L.giControl.y) & 4u) != 0) replaced += moving;
#endif
	}
#else
	if (kind != SHADE_ENT_HAND) radiance += float3(albedo) * shadeCaveDynamicColor(sky, f, L)
		* shadeDynamicLightsVol(dl, dlIrr, dlDir, p, n, thin, block);
#endif
#endif
#if defined(SHADE_COLOR_LIGHT) && !defined(MCOPT_HAND)
	if (cl.ore.w > 0.0 && debug == 0)
		radiance += float3(albedo) * shadeOreLightAt(cl, clOre, int3(f.cameraBlock.xyz), f.cameraFract.xyz, p, sky);
#endif
#ifdef SHADE_ENT_PBR
	if (maps != 0) {
		radiance *= mapAo;
#ifdef MCOPT_GI_ENTITY
		replaced *= mapAo;
		giScale = half3(half(mapAo));
#endif
		// labPBR 1.3, as the terrain reads it (terrain_own.metal shadeOwnOther): r smoothness, g F0 (230+ a metal), a emission
		bool metal = mapS.g * 255.0 > 229.5;
		float3 F0 = metal ? float3(albedo) : float3(mapS.g);
		float strength = cfg.g * 2.0;
		if (strength > 0.0 && max3(F0.r, F0.g, F0.b) > 0.0) {
			float perRough = clamp(1.0 - mapS.r, 0.045, 1.0);
			float rough = max(perRough * perRough, 0.0025);
			float3 N = mapN, gN = n;
#ifdef MCOPT_HAND
			float3 V = normalize(p);
#else
			float3 V = normalize(p - shadeEye(f.invViewProj));
#endif
			if (dot(N, -V) < 0.05) N = normalize(mix(N, gN, saturate((0.05 - dot(N, -V)) * 4.0)));
			float nv = max(dot(N, -V), 0.05);
			float3 F_env = F0 + (max(float3(1.0 - perRough), F0) - F0) * pow(1.0 - nv, 5.0);
			float envRoughVis = metal ? 1.0 : (1.0 - smoothstep(0.25, 0.72, perRough));
			float3 refl = reflect(V, N);
			float rn = dot(refl, gN);
			if (rn < 0.02) refl = normalize(refl + gN * (0.02 - rn));
			float3 world = refl;
#ifdef MCOPT_HAND
			// hand space -> view space (handMV) -> world (the camera's axes), for the direction, the face normal and the position
			float4 c0 = f.invViewProj * float4(0.0, 0.0, 0.5, 1.0), cx = f.invViewProj * float4(1.0, 0.0, 0.5, 1.0),
				cy = f.invViewProj * float4(0.0, 1.0, 0.5, 1.0);
			float3 w0 = c0.xyz / c0.w, right = normalize(cx.xyz / cx.w - w0), up = normalize(cy.xyz / cy.w - w0);
			float3 fwd = normalize(w0 - shadeEye(f.invViewProj));
			float3x3 toWorld = float3x3(right, up, -fwd);
			float3x3 handRot = float3x3(handMV[0].xyz, handMV[1].xyz, handMV[2].xyz);
			world = normalize(toWorld * (handRot * refl));
#endif
			float open = float(shadeSkyCurve(sky));
			float3 env = mix(shadeSkyLookup(float3(world.x, max(world.y, 0.0), world.z), lut, lutS, f),
				f.ambientSky.rgb * L.ambientArt.rgb, saturate(perRough * 1.4));
			if (dimsLit) env = mix(f.ambientGround.rgb, f.ambientSky.rgb, saturate(world.y * 0.5 + 0.5));
			else {
				if (world.y > 0.005 && open > 0.001) { // the clouds, on screen or not
					float4 dc = shadeCloudsDome(world, L, R.cloudDome);
					env = mix(env, env * dc.a + dc.rgb, (1.0 - smoothstep(0.12, 0.55, perRough)) * saturate(open));
				}
				env = mix(f.ambientGround.rgb * L.ambientArt.rgb, env, smoothstep(-0.15, 0.15, world.y)) * open;
			}
			env += radiance / max(float3(albedo), 0.02) * ((1.0 - open) * 0.5); // caves: metals stay lit
#ifdef SHADE_PBR_SSR
			if (L.pbrSsr.x > 0.0 && L.ssr.x > 0.5 && L.ssr.y > 0.5 && g.exposure.z > 0.0 && envRoughVis > 0.0) {
				float visibility = max3(F_env.r, F_env.g, F_env.b) * envRoughVis * min(strength, 1.0);
				float gate = (1.0 - smoothstep(L.pbrSsr.z * 0.6, L.pbrSsr.z, rough)) * smoothstep(L.pbrSsr.y, L.pbrSsr.y * 1.8, visibility);
				if (gate > 0.0) {
#ifdef MCOPT_HAND
					// the march is in the camera-relative world; the hand is not in last frame's image, so it cannot hit itself
					float3 wp = shadeEye(f.invViewProj) + toWorld * (handMV * float4(p, 1.0)).xyz;
					ShadePbrSsrIn si = {wp, world, normalize(toWorld * (handRot * gN)), frag.xy, rough, gate};
#else
					ShadePbrSsrIn si = {p, refl, gN, frag.xy, rough, gate};
#endif
					float4 hit = shadePbrSsr(si, g.exposure.z, f, L, R.prevScene, R.prevDepth);
					env = mix(env, hit.rgb, saturate(hit.w * L.pbrSsr.x));
				}
			}
#endif
			float3 direct = float3(0.0), F_dir = F0;
#ifndef MCOPT_HAND
			if (!dimsLit) {
				float3 Ldir = f.lightDirWorld.xyz, H = normalize(Ldir - V);
				F_dir = F0 + (1.0 - F0) * pow(1.0 - saturate(dot(Ldir, H)), 5.0);
				direct = f.sunColor.rgb * min(shadeEntGgx(N, V, Ldir, rough), 60.0) * float(shadow)
					* float(smoothstep(0.3h, 0.8h, sky)) * (1.0 - L.wet.w);
			}
#endif
			float k = min(strength, 1.0);
			float3 share = metal ? float3(1.0 - k) : (1.0 - k * F_env * envRoughVis);
			radiance = radiance * share + (env * F_env * envRoughVis * mapAo + direct * F_dir) * strength;
#ifdef MCOPT_GI_ENTITY
			replaced *= share;
			giScale *= half3(share);
#endif
		}
	}
#endif
#ifdef SHADE_GLOW_SQUID
	float selfOwn = 0.0; // how much of what one sees of the glow squid's clear body is its own light, not the world's
	if (selfClear) {
		// The glow squid's clear body has two opacities: one where its own light is what one sees of it, in the dark, and
		// one where the world's light is (half way where that light on it is half its glow's level). A blended mob is drawn
		// before the water, which then fails the depth test behind it (the game's own order, as with a slime): through a
		// clear squid in daylight one sees the lake's bed with no water on it.
		// In the dark that does not show, and its arms' roots inside its body are what one wants to see.
		selfOwn = selfLevel / max(selfLevel + 2.0 * selfWorld, 1e-4);
		selfAlpha = mix(selfLit, selfAlpha, selfOwn);
		selfGlow *= 1.0 / max(selfAlpha, 0.05); // (blended over what is behind: the glow is not thinned with the body)
	}
#endif
#ifdef SHADE_ENT_PBR
	// An emissive pack texel owns its glow, even at zero gain. Use the held-lamp or mob fallback elsewhere.
	float3 packGlow = max(float3(albedo) * mapS.a, emissive);
	if (any(packGlow > 0.0)) {
		radiance += packGlow * (shadeLuma(f.ambientBlock.xyz) * 4.0 * (cfg.b * 2.0));
	} else
#endif
	{
		radiance += selfGlow;
#ifdef MCOPT_HAND
		if (debug == 0) radiance = shadeHandGlow(radiance, saturate(albedoSrgb.rgb), p, L, f);
#endif
	}
#ifdef MCOPT_HAND
	float vanillaFog = 0.0; // the hand gets no fog
#else
	// Apply before aerial fog so the rim fades with the entity. Particles are camera-facing quads.
	if (L.surfaceFx.z > 0.0 && kind != SHADE_ENT_PARTICLE)
		radiance += shadeEntityRim(n, p, radiance, shadow, sky, f, L.surfaceFx.z);
	float vanillaFog = shadeVanillaFog(p, fog.xy, fog.zw);
#ifdef MCOPT_GI
	if (!dimsLit) radiance = shadeFogAir2(radiance, p, vanillaFog, 0.0, lut, lutS, f, L, &R
#ifdef MCOPT_GI_ENTITY
		, false, weight > 0.0 ? &transmission : nullptr
#endif
	); // (with the clouds' aerial view) Nether/End: the final pass fogs
#else
	if (!dimsLit) radiance = shadeFogAir2(radiance, p, vanillaFog, 0.0, lut, lutS, f, L, &R); // (with the clouds' aerial view) Nether/End: the final pass fogs
#endif
#endif
	#ifdef MCOPT_GI_ENTITY
	if (weight > 0.0 && dot(n, n) > .5) {
		float3 viewTransmission = transmission * shadeFogTransmission(vanillaFog * f.fogColor.a, f);
#ifdef SHADE_ENT_PBR
		albedo *= giScale;
#endif
		gi.material = half4(half3(float3(albedo) * viewTransmission), giPackEntityNormal(n));
		gi.depth = frag.z;
		gi.replaced = half4(half3(clamp(replaced * (ex * viewTransmission), -60000.0, 60000.0)), half(weight));
	}
#endif
	float3 rgb = shadeFinish2(radiance, vanillaFog, f, L, ex);
#if !defined(MCOPT_HAND) && defined(SHADE_GLOW_SQUID)
	// What stands behind the glow squid's clear body (shade_selflit.metal): the blur, painted on the body; or, with the blur off,
	// what the blending finds there, except where the view goes up to the water's surface from below (the surface is drawn
	// after the squid and fails the depth test behind it: the sky itself showed): there, the water at the end of sight
	// (the game's fog colour, as on far terrain). (Not for a body that hides all but a fiftieth of it: the blur's taps
	// would be paid for nothing one can see.) The blur only where the world's light is what one sees of the body: where
	// its own light is (a glow squid in a dark cave, where it lives), the blending shows what is behind it. There the blur
	// painted the dark around it on its body, hid its insides, and seen from above the water left grain on its arms. The
	// surface's rule only where the squid has sky light: under a cave's roof the view up ends on rock, which the blending
	// shows right, and painting the water there made a squid above the eye solid (with its opacity at 10 %, 90 % of it
	// painted) and one at eye level clear: half a block of the eye's height switched it (mcopt.shade.glowSquid.openSky,
	// ambientAway.w).
	if (selfAlpha < 0.98) {
		bool inWater = selfWet && SHADE_CAMERA_UNDERWATER(f); // eye and squid: blending is right, but for the surface above
		float up = smoothstep(-0.02, 0.06, normalize(p).y);
		float open = shadeLane3(f.ambientAway.w).x > 0.5 ? smoothstep(0.0, 2.0 / 15.0, float(selfSky)) : 1.0;
		float painted = inWater ? up * open : 0.0; // how much of what shows through is painted on the body
		float3 behind = float3(0.0);
#ifdef MCOPT_HDR
		float frost = shadeSquidBlur(f, L) ? (1.0 - selfOwn) * (inWater ? shadeLane3(f.ambientToward.w).z : 1.0) : 0.0;
		if (frost > 0.004) { // the blur's share of it
			painted = max(frost, painted);
			behind = shadeSquidAround(p, frag.xy, R.prevScene, f, L) * (ex / (g.exposure.z > 1e-6 ? g.exposure.z : max(ex, 1e-6)));
		} else
#endif
		if (painted > 0.0) behind = shadeFinish2(float3(0.0), 1.0, f, L, ex); // (in the dark too, where the view goes up: no taps)
		painted *= 1.0 - selfAlpha;
		rgb = (rgb * selfAlpha + behind * painted) / (selfAlpha + painted);
		selfAlpha += painted;
	}
#endif
	if (debug == 2) rgb = shadeVanillaOut(n * 0.5 + 0.5, L);
	if (debug == 1) rgb = shadeVanillaOut(float3(0.25 + 0.75 * float(shadow)), L);
	return shadeEntityOut(rgb, vanilla.a * selfAlpha, L);
}

#endif
