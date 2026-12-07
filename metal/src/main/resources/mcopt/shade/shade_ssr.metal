// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// mcopt native shading: reflections of the scene from last frame's image (the TAA history), shared by the puddles
// (weather_surface.metal shadeWxHistSsr) and the glossy labPBR blocks (terrain_own.metal: metals, polished stone, glass-like
// materials; ShadeLook.pbr2.w, mcopt.shade.pbr.ssr). Original code; the technique is public (McGuire & Mara 2014
// screen-space marching). Part of ShadeMsl.prelude(), after shade_m2.metal (its haze) and shade_common.metal (its noise).
//
// The opaque pass has no copy of this frame yet, so these reflect LAST frame's finished world (ShadeResources.prevScene: the
// TAA history, pre-exposed with ShadeGpu.exposure.z) and march its depth (prevDepth: the linear view depth TAA keeps for the
// same pixels). The ray (camera-relative, this frame) goes through last frame's unjittered clip space
// (ShadeLook.prevViewProjNoJitter, re-based on this frame's camera); 1/w is affine along the projected segment, so the ray's
// depth at each step is exact. prevScene is taken before the final pass adds the haze: callers add it for the hit's distance.
// UNITS: as shade_common.metal (camera-relative world, blocks; radiance before exposure; reversed-Z).
#ifndef MCOPT_SHADE_SSR
#define MCOPT_SHADE_SSR

constexpr sampler shadeSsrLinear(filter::linear, address::clamp_to_edge, coord::normalized);
constexpr sampler shadeSsrNearest(filter::nearest, address::clamp_to_edge, coord::normalized);

// One chunk (of `chunks` equal parts) of the march: n steps with a nonlinear spacing (dense near the start), the first crossing
// refined by 3 bisection steps and checked for thickness. Returns (uv, fade, 1) or w < 0; hitPoint = the camera-relative hit.
// (M3.3: N = the steps per lane as a template parameter, so SHADE_WX_B_STEPS' shorter march is a second unrolled copy)
// (realistic: moved here unchanged from weather_surface.metal, where it was shadeWxHistMarch, so the glossy blocks can use it)
template <int N>
static float4 shadeSsrMarch(float3 p, float3 r, float maxDist, int chunk, int chunks, float jitter, constant ShadeLook &L,
                               texture2d<half> histDepth, thread float3 &hitPoint) {
	float4 c0 = L.prevViewProjNoJitter * float4(p, 1.0);
	float4 dc = L.prevViewProjNoJitter * float4(r, 0.0);
	float len = maxDist;
	if (dc.w < 0.0) len = min(len, (c0.w - 0.2) / -dc.w * 0.9);
	if (len <= 0.2 || c0.w <= 0.1) return float4(0.0, 0.0, 0.0, -1.0);
	float4 c1 = c0 + dc * len;
	float2 s0 = c0.xy / c0.w, s1 = c1.xy / c1.w;
	float iw0 = 1.0 / c0.w, iw1 = 1.0 / c1.w;
	float2 d = s1 - s0;
	float tx = d.x > 1e-6 ? (1.0 - s0.x) / d.x : d.x < -1e-6 ? (-1.0 - s0.x) / d.x : 1e6;
	float ty = d.y > 1e-6 ? (1.0 - s0.y) / d.y : d.y < -1e-6 ? (-1.0 - s0.y) / d.y : 1e6;
	float tEnd = min(1.0, min(tx, ty));
	if (tEnd <= 0.0) return float4(0.0, 0.0, 0.0, -1.0);
	bool screenEnd = tEnd < 1.0;
	const int n = N;
	float inv = 1.0 / float(n * chunks);
	float u0 = max(float(chunk * n) - jitter, 0.0) * inv;
	float tPrev = u0 * (0.3 + 0.7 * u0) * tEnd;
	// (FT2.7, audit idx 75/88, as the water's FT2.6/2.6.1 fix) the first crossing behind real geometry beyond the start point (a
	// trunk, leaves), kept as a fallback (w 11) with the hit's fades: a ray that passed behind them fell back to the bright sky
	float4 back = float4(0.0, 0.0, 0.0, -1.0);
	float3 backPoint = float3(0.0);
	for (int i = 1; i <= n; i++) {
		float u = (float(chunk * n + i) - jitter) * inv;
		float t = u * (0.3 + 0.7 * u) * tEnd;
		float2 s = s0 + d * t;
		float wr = 1.0 / mix(iw0, iw1, t);
		float ws = float(histDepth.sample(shadeSsrNearest, s * 0.5 + 0.5, level(0.0)).r);
		if (wr <= ws + 0.05 + 0.004 * ws) {
			tPrev = t;
			continue;
		}
		// behind something: refine between the last step in front and this one
		float lo = tPrev, hi = t, wHi = ws;
		for (int j = 0; j < 3; j++) {
			float m = 0.5 * (lo + hi);
			float2 sm = s0 + d * m;
			float wm = 1.0 / mix(iw0, iw1, m);
			float dm = float(histDepth.sample(shadeSsrNearest, sm * 0.5 + 0.5, level(0.0)).r);
			if (wm > dm) { hi = m; wHi = dm; } else lo = m;
		}
		float2 sh = s0 + d * hi;
		float2 uv = sh * 0.5 + 0.5;
		float wh = wHi;
		float wrh = 1.0 / mix(iw0, iw1, hi);
		float wp = 1.0 / mix(iw0, iw1, tPrev);
		float thick = 0.35 + 0.025 * wh + abs(wrh - wp) * 3.0; // (FT2.7: x3 step extents, as the water since FT2.6, Photon MIT)
		if (wh > 30000.0 || wrh - wh > thick) { // passed behind a thin thing, or the sky: keep marching
			if (back.w < 0.0 && wh < 30000.0 && wh > c0.w) {
				float2 eb = smoothstep(0.0, 0.06, min(uv, 1.0 - uv));
				float bf = eb.x * eb.y;
				if (!screenEnd) bf *= 1.0 - smoothstep(0.75, 1.0, hi / tEnd);
				back = float4(uv, bf, 11.0);
				backPoint = p + r * (len * hi * iw1 / mix(iw0, iw1, hi));
			}
			tPrev = t;
			continue;
		}
		float2 edge = smoothstep(0.0, 0.06, min(uv, 1.0 - uv));
		float fade = edge.x * edge.y * (1.0 - smoothstep(0.6, 1.0, (wrh - wh) / thick));
		if (!screenEnd) fade *= 1.0 - smoothstep(0.75, 1.0, hi / tEnd);
		// screen parameter -> ray parameter: lambda = t / w1 / lerp(1 / w0, 1 / w1, t)
		hitPoint = p + r * (len * hi * iw1 / mix(iw0, iw1, hi));
		return float4(uv, fade, 1.0);
	}
	if (back.w > 0.0) hitPoint = backPoint;
	return back;
}

// Steps of the glossy blocks' march (one ray per pixel: the labPBR branch is not quad-uniform, so no quad-shared ray).
#ifndef SHADE_SSR_GLOSSY_STEPS
#define SHADE_SSR_GLOSSY_STEPS 12
#endif

// (realistic) The scene reflected by a glossy labPBR surface at camera-relative p in direction r (unit, away from the
// surface): last frame's image along the ray, with the haze between the surface and the hit. rough: the material's linear
// roughness (labPBR: (1 - smoothness)^2); the ray is spread by it per pixel and frame (the TAA averages the spread into a
// blurred reflection) and the hit's weight fades out by rough 0.35, where a sharp mirror image would read wrong. Returns
// (radiance before exposure, weight 0..1); weight 0 = no hit (callers keep their sky and cloud reflection).
static float4 shadeSsrGlossy(float3 p, float3 n, float3 r, float rough, float2 pixel, float maxDist, float prevExposure,
                             constant ShadeFrame &f, constant ShadeLook &L, texture2d<half> hist, texture2d<half> histDepth) {
	float fadeRough = 1.0 - smoothstep(0.15, 0.35, rough);
	if (fadeRough <= 0.0 || prevExposure <= 0.0) return float4(0.0);
	if (rough > 0.02) {
		// a direction within ~rough of the mirror's, from two decorrelated noise values of this pixel and frame
		float u1 = shadeNoise(pixel, f.flags2.x), u2 = shadeNoise(pixel + float2(17.0, 59.0), f.flags2.x + 7);
		float a = u1 * 6.2831853, s = rough * 0.6 * sqrt(u2);
		float3 t = normalize(abs(r.y) < 0.99 ? cross(r, float3(0.0, 1.0, 0.0)) : cross(r, float3(1.0, 0.0, 0.0)));
		float3 b = cross(r, t);
		float3 rj = normalize(r + (t * cos(a) + b * sin(a)) * s);
		if (dot(rj, n) > 0.02) r = rj; // never below the surface
	}
	float3 hp = float3(0.0);
	float4 h = shadeSsrMarch<SHADE_SSR_GLOSSY_STEPS>(p, r, maxDist, 0, 1, shadeNoise(pixel, f.flags2.x), L, histDepth, hp);
	if (h.w < 0.0) return float4(0.0);
	float3 c = float3(hist.sample(shadeSsrLinear, h.xy, level(0.0)).rgb) / prevExposure;
	if (shadeFeature(L, SHADE_FEATURE_HAZE) && f.fogColor.a < 0.5) {
		float3 T;
		float3 S = shadeHazeInscatterFrom(hp - p, f.cameraBlock.y + f.cameraFract.y + p.y, f, L, 1.0, T);
		c = c * T + S;
	}
	return float4(c, h.z * fadeRough);
}

#endif
