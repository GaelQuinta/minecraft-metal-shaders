/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
// Issue #80: Cinematic Depth of Field / Bokeh in linear pre-exposed HDR space (after TAAU/motion blur, before bloom/tonemap).
// Architecture (inspired by Jimenez CoD / Unreal Diaphragm DoF):
//   Pass 0: Smooth center-weighted diopter autofocus (1x1x1 compute -> ShadeGpu.dofFocus)
//   Pass 1: Half-res prefilter + physically calibrated 50mm thin-lens signed CoC
//   Pass 2: (Optional, nearBlur ON) Quarter-res near-field CoC dilation
//   Pass 3: Half-res Golden-Angle Vogel spiral bokeh gather with spatial IGN + optical highlight energy weighting
//   Pass 4: Half-res 3x3 tent fill pass (turns 16/24/42 Vogel taps into silky, ring-free, grain-free cinema bokeh)
//   Pass 5: Full-res CoC-aware composite with smooth sub-pixel transition & sharp-pixel early-out
// Strictly 0 GPU passes and 0 VRAM when mcopt.shade.dof <= 0.

struct ShadeDofOut {
	float4 position [[position]];
	float2 uv;
};

vertex ShadeDofOut shade_dof_vs(uint id [[vertex_id]]) {
	float2 p = float2(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0);
	return { float4(p, 0.0, 1.0), float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5) };
}

constexpr sampler dofLinear(filter::linear, address::clamp_to_edge);
constexpr sampler dofPoint(filter::nearest, address::clamp_to_edge);

struct ShadeDofParams {
	float4 config; // x: apertureScale (diopter -> signed CoC), y: maxRadiusHalf (half-res texels), z: nearBlur (1/0), w: focusSpeed
	float4 size;   // x: sceneScaleU, y: sceneScaleV, z: depthScaleU, w: depthScaleV
	float4 extra;  // x: invOutW, y: invOutH, z: invHalfW, w: invHalfH
};

inline float dofViewDepthTaa(texture2d<half> taaDepth, float2 uv) {
	half4 td = taaDepth.sample(dofPoint, clamp(uv, 0.0, 1.0));
	// (g: the near layer's coverage; a moving plant's history stores it as -1 - g, taa.metal plantLeave)
	float g = float(td.g) < 0.0 ? -1.0 - float(td.g) : float(td.g);
	float v = g < 0.5 ? float(td.a) : float(td.b);
	return (isnan(v) || isinf(v) || v <= 0.0) ? 65000.0 : v;
}

inline float dofViewDepthRaw(depth2d<float> depth, float2 uv, float2 depthScale, constant ShadeFrame &f) {
	float2 suv = clamp(uv, 0.0, 1.0);
	float z = depth.sample(dofPoint, suv * depthScale);
	if (z <= 1e-7) return 65000.0;
	float2 ndc = float2(suv.x * 2.0 - 1.0, 1.0 - suv.y * 2.0);
	float w = (f.invViewProj * float4(ndc, z, 1.0)).w;
	float v = 1.0 / max(abs(w), 1e-8);
	return (isnan(v) || isinf(v)) ? 65000.0 : clamp(v, 0.05, 60000.0);
}

inline float dofDiopter(float viewDepth) {
	return viewDepth >= 60000.0 ? 0.0 : 1.0 / clamp(viewDepth, 0.25, 1000.0);
}

// Physically calibrated thin-lens CoC (50mm f/3.5 cinema lens at 100%, f/1.8 at 200%).
// Distant landscapes stay grand & crisp (hyperfocal); mid-ground subjects get gentle background separation;
// close-ups get lush creamy bokeh. Near-field blur is proximity-gated (< 7 blocks) so water/ground never smears.
inline half dofSignedCoc(float viewDepth, float focusD, constant ShadeDofParams &p) {
	float sampleD = dofDiopter(viewDepth);
	float deltaD = focusD - sampleD; // > 0 background, < 0 foreground
	float deadZone = max(0.008, focusD * 0.12);
	float mag = max(abs(deltaD) - deadZone, 0.0);
	float coc;
	if (deltaD >= 0.0) {
		coc = mag * p.config.x;
	} else if (p.config.z > 0.5) {
		// Gentle near-field ramp: only genuinely close foreground objects (< 7 blocks) frame the shot softly.
		float nearGate = smoothstep(7.0, 1.8, viewDepth);
		coc = -mag * p.config.x * 0.48 * nearGate;
	} else {
		coc = 0.0;
	}
	return half(clamp(coc, -1.0, 1.0));
}

// Temporally static Interleaved Gradient Noise (Jimenez 2014): 0 shimmer on still cameras, breaks up ring patterns completely.
inline float dofIgn(float2 pos) {
	return fract(52.9829189 * fract(dot(pos, float2(0.06711056, 0.00583715))));
}

inline void dofUpdateFocus(float d[13], constant ShadeDofParams &p, constant ShadeLook &L, device ShadeGpu &gpu) {
	// Insertion sort 13 diopter probes and trim 2 nearest + 2 farthest outliers so stray grass blades/leaves don't snap focus.
	for (int i = 1; i < 13; i++) {
		float key = d[i];
		int j = i - 1;
		while (j >= 0 && d[j] > key) {
			d[j + 1] = d[j];
			j--;
		}
		d[j + 1] = key;
	}
	float sum = 0.0;
	for (int i = 2; i <= 10; i++) sum += d[i];
	float targetD = (sum / 9.0) * 0.6 + d[6] * 0.4;
	float prevD = gpu.dofFocus.x;
	bool snap = L.exposureRef.w > 0.5 || gpu.dofFocus.w < 0.5 || isnan(prevD) || isinf(prevD);
	float focusD;
	if (snap) {
		focusD = targetD;
	} else {
		float dt = clamp(L.dt.x, 0.001, 0.1);
		float tau = 0.22 / max(p.config.w, 0.1);
		float k = 1.0 - exp(-dt / tau);
		focusD = prevD + (targetD - prevD) * k;
	}
	focusD = clamp(focusD, 0.0, 4.0);
	gpu.dofFocus = float4(focusD, targetD, 1.0 / max(focusD, 1e-4), 1.0);
}

constant float2 DOF_FOCUS_OFFSETS[13] = {
	float2( 0.000,  0.000),
	float2( 0.008,  0.000), float2(-0.008,  0.000), float2( 0.000,  0.008), float2( 0.000, -0.008),
	float2( 0.020,  0.000), float2(-0.020,  0.000), float2( 0.000,  0.020), float2( 0.000, -0.020),
	float2( 0.014,  0.014), float2(-0.014,  0.014), float2( 0.014, -0.014), float2(-0.014, -0.014)
};

kernel void shade_dof_focus_taa(texture2d<half> taaDepth [[texture(0)]], constant ShadeDofParams &p [[buffer(0)]],
                                constant ShadeLook &L [[buffer(17)]],
                                device ShadeGpu &gpu [[buffer(18)]], uint2 gid [[thread_position_in_grid]]) {
	if (gid.x != 0u || gid.y != 0u) return;
	float aspect = p.extra.x / max(p.extra.y, 1e-6);
	float d[13];
	for (int i = 0; i < 13; i++) {
		float2 uv = float2(0.5) + float2(DOF_FOCUS_OFFSETS[i].x * aspect, DOF_FOCUS_OFFSETS[i].y);
		d[i] = dofDiopter(dofViewDepthTaa(taaDepth, uv));
	}
	dofUpdateFocus(d, p, L, gpu);
}

kernel void shade_dof_focus_raw(depth2d<float> depth [[texture(0)]], constant ShadeDofParams &p [[buffer(0)]],
                                constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &L [[buffer(17)]],
                                device ShadeGpu &gpu [[buffer(18)]], uint2 gid [[thread_position_in_grid]]) {
	if (gid.x != 0u || gid.y != 0u) return;
	float aspect = p.extra.x / max(p.extra.y, 1e-6);
	float d[13];
	for (int i = 0; i < 13; i++) {
		float2 uv = float2(0.5) + float2(DOF_FOCUS_OFFSETS[i].x * aspect, DOF_FOCUS_OFFSETS[i].y);
		d[i] = dofDiopter(dofViewDepthRaw(depth, uv, p.size.zw, f));
	}
	dofUpdateFocus(d, p, L, gpu);
}

inline half4 dofPrefilterCombine(half3 c0, half3 c1, half3 c2, half3 c3, half k0, half k1, half k2, half k3) {
	// Preserve bright HDR highlights (torches, lanterns, lava, sun glints) up to 128 so they form glowing round bokeh orbs.
	c0 = min(max(c0, 0.0h), 128.0h);
	c1 = min(max(c1, 0.0h), 128.0h);
	c2 = min(max(c2, 0.0h), 128.0h);
	c3 = min(max(c3, 0.0h), 128.0h);
	half minK = min(min(k0, k1), min(k2, k3));
	half avgK = (k0 + k1 + k2 + k3) * 0.25h;
	half coc = minK < -0.02h ? minK : avgK;
	half w0 = abs(k0) + 0.015h;
	half w1 = abs(k1) + 0.015h;
	half w2 = abs(k2) + 0.015h;
	half w3 = abs(k3) + 0.015h;
	half3 rgb = (c0 * w0 + c1 * w1 + c2 * w2 + c3 * w3) / (w0 + w1 + w2 + w3);
	return half4(rgb, coc);
}

fragment half4 shade_dof_prefilter_taa(ShadeDofOut in [[stage_in]], texture2d<half> scene [[texture(0)]],
                                       texture2d<half> taaDepth [[texture(1)]], constant ShadeDofParams &p [[buffer(0)]],
                                       constant ShadeGpu &gpu [[buffer(18)]]) {
	float focusD = gpu.dofFocus.x;
	float2 d = float2(p.extra.x, p.extra.y) * 0.5;
	float2 uv0 = in.uv + float2(-d.x, -d.y);
	float2 uv1 = in.uv + float2( d.x, -d.y);
	float2 uv2 = in.uv + float2(-d.x,  d.y);
	float2 uv3 = in.uv + float2( d.x,  d.y);
	half3 c0 = scene.sample(dofLinear, clamp(uv0, 0.0, 1.0) * p.size.xy).rgb;
	half3 c1 = scene.sample(dofLinear, clamp(uv1, 0.0, 1.0) * p.size.xy).rgb;
	half3 c2 = scene.sample(dofLinear, clamp(uv2, 0.0, 1.0) * p.size.xy).rgb;
	half3 c3 = scene.sample(dofLinear, clamp(uv3, 0.0, 1.0) * p.size.xy).rgb;
	half k0 = dofSignedCoc(dofViewDepthTaa(taaDepth, uv0), focusD, p);
	half k1 = dofSignedCoc(dofViewDepthTaa(taaDepth, uv1), focusD, p);
	half k2 = dofSignedCoc(dofViewDepthTaa(taaDepth, uv2), focusD, p);
	half k3 = dofSignedCoc(dofViewDepthTaa(taaDepth, uv3), focusD, p);
	return dofPrefilterCombine(c0, c1, c2, c3, k0, k1, k2, k3);
}

fragment half4 shade_dof_prefilter_raw(ShadeDofOut in [[stage_in]], texture2d<half> scene [[texture(0)]],
                                       depth2d<float> depth [[texture(1)]], constant ShadeDofParams &p [[buffer(0)]],
                                       constant ShadeFrame &f [[buffer(16)]], constant ShadeGpu &gpu [[buffer(18)]]) {
	float focusD = gpu.dofFocus.x;
	float2 d = float2(p.extra.x, p.extra.y) * 0.5;
	float2 uv0 = in.uv + float2(-d.x, -d.y);
	float2 uv1 = in.uv + float2( d.x, -d.y);
	float2 uv2 = in.uv + float2(-d.x,  d.y);
	float2 uv3 = in.uv + float2( d.x,  d.y);
	half3 c0 = scene.sample(dofLinear, clamp(uv0, 0.0, 1.0) * p.size.xy).rgb;
	half3 c1 = scene.sample(dofLinear, clamp(uv1, 0.0, 1.0) * p.size.xy).rgb;
	half3 c2 = scene.sample(dofLinear, clamp(uv2, 0.0, 1.0) * p.size.xy).rgb;
	half3 c3 = scene.sample(dofLinear, clamp(uv3, 0.0, 1.0) * p.size.xy).rgb;
	half k0 = dofSignedCoc(dofViewDepthRaw(depth, uv0, p.size.zw, f), focusD, p);
	half k1 = dofSignedCoc(dofViewDepthRaw(depth, uv1, p.size.zw, f), focusD, p);
	half k2 = dofSignedCoc(dofViewDepthRaw(depth, uv2, p.size.zw, f), focusD, p);
	half k3 = dofSignedCoc(dofViewDepthRaw(depth, uv3, p.size.zw, f), focusD, p);
	return dofPrefilterCombine(c0, c1, c2, c3, k0, k1, k2, k3);
}

// Quarter-res near-field CoC dilation (only dispatched when nearBlur == true).
fragment half4 shade_dof_near_dilate(ShadeDofOut in [[stage_in]], texture2d<half> prefilter [[texture(0)]],
                                     constant ShadeDofParams &p [[buffer(0)]]) {
	float2 stepUv = float2(p.extra.z, p.extra.w) * max(p.config.y * 0.42, 1.0);
	half minCoc = 0.0h;
	for (int y = -2; y <= 2; y++) {
		for (int x = -2; x <= 2; x++) {
			float2 off = float2(float(x), float(y)) * stepUv;
			half c = prefilter.sample(dofLinear, clamp(in.uv + off, 0.0, 1.0)).a;
			minCoc = min(minCoc, c);
		}
	}
	return half4(minCoc, 0.0h, 0.0h, 1.0h);
}

// Golden-angle Vogel spiral bokeh gather with spatial IGN rotation + optical bokeh highlight energy weighting.
template<int N>
inline half4 dofBokehGather(float2 uv, float2 fragPos, texture2d<half> prefilter, texture2d<half> nearDilate,
                            constant ShadeDofParams &p) {
	constexpr float GOLDEN_ANGLE = 2.39996323;
	half4 center = prefilter.sample(dofLinear, uv);
	half cCoc = center.a;
	bool nearOn = p.config.z > 0.5;
	half nearCoc = nearOn ? nearDilate.sample(dofLinear, uv).r : 0.0h;

	float2 texel = float2(p.extra.z, p.extra.w);
	float maxR = p.config.y;
	float baseAngle = dofIgn(fragPos) * 6.2831853;
	float invN = 1.0 / float(N);

	// Background gather: depth-gated + optical highlight weighting so out-of-focus lights form crisp glowing discs.
	half3 bgRgb = center.rgb;
	half bgBlend = smoothstep(0.02h, 0.16h, max(cCoc, 0.0h));
	if (cCoc > 0.015h) {
		float bgR = float(cCoc) * maxR;
		float cLuma = dot(float3(center.rgb), float3(0.2126, 0.7152, 0.0722));
		half cHi = 1.0h + half(clamp((cLuma - 0.75) * 0.45, 0.0, 2.5)) * smoothstep(0.10h, 0.45h, cCoc);
		half3 bgSum = center.rgb * cHi;
		half bgW = cHi;
		for (int i = 0; i < N; i++) {
			float r = sqrt((float(i) + 0.5) * invN);
			float a = float(i) * GOLDEN_ANGLE + baseAngle;
			float2 off = float2(cos(a), sin(a)) * (r * bgR);
			float2 tapUv = clamp(uv + off * texel, 0.0, 1.0);
			half4 s = prefilter.sample(dofLinear, tapUv);
			// Scatter-as-gather depth gate: accept background texels whose own blur disc reaches this pixel;
			// strictly reject sharp foreground silhouettes so no dark halo leaks onto bright blurred sky.
			half depthGate = smoothstep(0.012h, 0.075h, s.a) * smoothstep(cCoc * 0.55h - 0.04h, cCoc * 0.95h + 0.02h, s.a);
			float luma = dot(float3(s.rgb), float3(0.2126, 0.7152, 0.0722));
			half hiBoost = 1.0h + half(clamp((luma - 0.75) * 0.45, 0.0, 2.5)) * smoothstep(0.10h, 0.45h, s.a);
			half w = depthGate * hiBoost;
			bgSum += s.rgb * w;
			bgW += w;
		}
		bgRgb = bgSum / bgW;
	}

	if (!nearOn || nearCoc > -0.015h) {
		return half4(bgRgb, 0.0h);
	}

	// Foreground gather (only when nearBlur == true and a close foreground object overlaps this tile).
	float fgMag = float(abs(nearCoc));
	float fgR = fgMag * maxR;
	half3 fgSum = 0.0h;
	half fgW = 0.0h;
	if (cCoc < -0.012h) {
		half cw = smoothstep(-0.008h, -0.055h, cCoc);
		fgSum += center.rgb * cw;
		fgW += cw;
	}
	for (int i = 0; i < N; i++) {
		float r = sqrt((float(i) + 0.5) * invN);
		float a = float(i) * GOLDEN_ANGLE + baseAngle;
		float2 off = float2(cos(a), sin(a)) * (r * fgR);
		float2 tapUv = clamp(uv + off * texel, 0.0, 1.0);
		half4 s = prefilter.sample(dofLinear, tapUv);
		if (s.a < -0.010h) {
			half reach = abs(s.a) / max(half(fgMag), 1e-3h);
			half w = smoothstep(-0.008h, -0.05h, s.a) * smoothstep(half(r) - 0.14h, half(r) + 0.08h, reach);
			fgSum += s.rgb * w;
			fgW += w;
		}
	}
	if (fgW <= 1e-4h) {
		return half4(bgRgb, 0.0h);
	}
	half3 fgRgb = fgSum / fgW;
	half fgAlpha = clamp(fgW / (half(N + 1) * 0.45h), 0.0h, 1.0h);
	if (cCoc < -0.04h) fgAlpha = max(fgAlpha, smoothstep(-0.02h, -0.16h, cCoc));
	half3 outRgb = mix(fgRgb, mix(bgRgb, fgRgb, fgAlpha), bgBlend);
	return half4(outRgb, fgAlpha);
}

fragment half4 shade_dof_bokeh_fast(ShadeDofOut in [[stage_in]], texture2d<half> prefilter [[texture(0)]],
                                    texture2d<half> nearDilate [[texture(1)]], constant ShadeDofParams &p [[buffer(0)]]) {
	return dofBokehGather<16>(in.uv, in.position.xy, prefilter, nearDilate, p);
}

fragment half4 shade_dof_bokeh_balanced(ShadeDofOut in [[stage_in]], texture2d<half> prefilter [[texture(0)]],
                                        texture2d<half> nearDilate [[texture(1)]], constant ShadeDofParams &p [[buffer(0)]]) {
	return dofBokehGather<24>(in.uv, in.position.xy, prefilter, nearDilate, p);
}

fragment half4 shade_dof_bokeh_high(ShadeDofOut in [[stage_in]], texture2d<half> prefilter [[texture(0)]],
                                    texture2d<half> nearDilate [[texture(1)]], constant ShadeDofParams &p [[buffer(0)]]) {
	return dofBokehGather<42>(in.uv, in.position.xy, prefilter, nearDilate, p);
}

// Pass 4: Jimenez-style 3x3 tent post-filter (4 bilinear fetches at +-0.5 half-res texels) that blends neighboring
// IGN-rotated Vogel discs into silky, grain-free, ring-free cinema bokeh circles.
fragment half4 shade_dof_fill(ShadeDofOut in [[stage_in]], texture2d<half> bokeh [[texture(0)]],
                              constant ShadeDofParams &p [[buffer(0)]]) {
	float2 d = float2(p.extra.z, p.extra.w) * 0.5;
	half4 s0 = bokeh.sample(dofLinear, clamp(in.uv + float2(-d.x, -d.y), 0.0, 1.0));
	half4 s1 = bokeh.sample(dofLinear, clamp(in.uv + float2( d.x, -d.y), 0.0, 1.0));
	half4 s2 = bokeh.sample(dofLinear, clamp(in.uv + float2(-d.x,  d.y), 0.0, 1.0));
	half4 s3 = bokeh.sample(dofLinear, clamp(in.uv + float2( d.x,  d.y), 0.0, 1.0));
	return (s0 + s1 + s2 + s3) * 0.25h;
}

inline half4 dofCompositeSample(float2 uv, half3 sharp, half fullCoc, texture2d<half> bokeh, texture2d<half> nearDilate,
                                constant ShadeDofParams &p) {
	bool nearOn = p.config.z > 0.5;
	half nearCoc = nearOn ? nearDilate.sample(dofLinear, uv).r : 0.0h;
	// CoC in full-res pixels (maxRadiusHalf * 2.0): silky invisible transition from 0.4 px to 2.8 px.
	half fullCocPx = max(fullCoc, 0.0h) * half(p.config.y * 2.0);
	if (fullCocPx <= 0.35h && nearCoc >= -0.015h) {
		return half4(sharp, 1.0h);
	}
	half4 b = bokeh.sample(dofLinear, clamp(uv, 0.0, 1.0));
	half bgBlend = smoothstep(0.4h, 2.8h, fullCocPx);
	half blend = max(bgBlend, nearOn ? b.a : 0.0h);
	half3 out = mix(sharp, b.rgb, blend);
	if (any(isnan(out)) || any(isinf(out))) out = sharp;
	return half4(max(out, 0.0h), 1.0h);
}

fragment half4 shade_dof_composite_taa(ShadeDofOut in [[stage_in]], texture2d<half> scene [[texture(0)]],
                                       texture2d<half> bokeh [[texture(1)]], texture2d<half> taaDepth [[texture(2)]],
                                       texture2d<half> nearDilate [[texture(3)]], constant ShadeDofParams &p [[buffer(0)]],
                                       constant ShadeGpu &gpu [[buffer(18)]]) {
	half3 sharp = scene.sample(dofLinear, clamp(in.uv, 0.0, 1.0) * p.size.xy).rgb;
	half fullCoc = dofSignedCoc(dofViewDepthTaa(taaDepth, in.uv), gpu.dofFocus.x, p);
	return dofCompositeSample(in.uv, sharp, fullCoc, bokeh, nearDilate, p);
}

fragment half4 shade_dof_composite_raw(ShadeDofOut in [[stage_in]], texture2d<half> scene [[texture(0)]],
                                       texture2d<half> bokeh [[texture(1)]], depth2d<float> depth [[texture(2)]],
                                       texture2d<half> nearDilate [[texture(3)]], constant ShadeDofParams &p [[buffer(0)]],
                                       constant ShadeFrame &f [[buffer(16)]], constant ShadeGpu &gpu [[buffer(18)]]) {
	half3 sharp = scene.sample(dofLinear, clamp(in.uv, 0.0, 1.0) * p.size.xy).rgb;
	half fullCoc = dofSignedCoc(dofViewDepthRaw(depth, in.uv, p.size.zw, f), gpu.dofFocus.x, p);
	return dofCompositeSample(in.uv, sharp, fullCoc, bokeh, nearDilate, p);
}

// Optional player-hand blur (ONLY compiled/run when keepHandSharp == false).
fragment half4 shade_dof_copy_fs(ShadeDofOut in [[stage_in]], texture2d<half> src [[texture(0)]]) {
	return src.sample(dofPoint, in.uv);
}

fragment half4 shade_dof_hand_fs(ShadeDofOut in [[stage_in]], texture2d<half> src [[texture(0)]],
                                 depth2d<float> handDepth [[texture(1)]], constant ShadeDofParams &p [[buffer(0)]]) {
	constexpr float GOLDEN_ANGLE = 2.39996323;
	half4 center = src.sample(dofPoint, in.uv);
	float z = handDepth.sample(dofPoint, in.uv);
	float radius = p.config.y;
	float2 texel = float2(p.extra.x, p.extra.y);
	bool nearHand = z > 1e-7;
	if (!nearHand) {
		const float2 probe[4] = { float2(1, 0), float2(-1, 0), float2(0, 1), float2(0, -1) };
		for (int i = 0; i < 4 && !nearHand; i++) {
			if (handDepth.sample(dofPoint, clamp(in.uv + probe[i] * radius * texel, 0.0, 1.0)) > 1e-7) nearHand = true;
		}
		if (!nearHand) return center;
	}
	float baseAngle = dofIgn(in.position.xy) * 6.2831853;
	half3 handSum = 0.0h;
	half handW = 0.0h;
	if (z > 1e-7) {
		handSum += center.rgb;
		handW += 1.0h;
	}
	for (int i = 0; i < 16; i++) {
		float r = sqrt((float(i) + 0.5) / 16.0);
		float a = float(i) * GOLDEN_ANGLE + baseAngle;
		float2 tapUv = clamp(in.uv + float2(cos(a), sin(a)) * (r * radius) * texel, 0.0, 1.0);
		if (handDepth.sample(dofPoint, tapUv) > 1e-7) {
			handSum += src.sample(dofLinear, tapUv).rgb;
			handW += 1.0h;
		}
	}
	if (handW <= 0.0h) return center;
	half3 handRgb = handSum / handW;
	half alpha = clamp(handW / 17.0h, 0.0h, 1.0h);
	if (z > 1e-7) alpha = max(alpha, 0.85h);
	return half4(mix(center.rgb, handRgb, alpha), center.a);
}
