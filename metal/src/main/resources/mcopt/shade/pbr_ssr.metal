// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// labPBR screen-space reflections for the opaque terrain (SHADE_PBR_SSR), with rough reflections. Not ray traced: a depth march
// in screen space, then a filter at the hit whose size follows the material's roughness and the distance the ray travelled.
//
// WHY LAST FRAME'S IMAGE. The opaque pass has no copy of this frame's scene yet (the water's copy is taken at the first
// translucent draw), so, as the wet ground's puddles and film do (weather_surface.metal shadeWxHistSsr), this reads LAST
// frame's finished world (ShadeResources.prevScene, the TAA history, pre-exposed with ShadeGpu.exposure.z) and marches its
// linear view depth (ShadeResources.prevDepth). The ray (camera-relative, this frame) goes through last frame's unjittered
// clip space (ShadeLook.prevViewProjNoJitter, re-based on this frame's camera), so camera motion is exact for static scenes.
// The module is self-contained (it does not need the weather module to be on); the march follows McGuire & Mara 2014's
// screen-space march, 1/w being affine along the projected segment, like shadeWxHistMarch (kept separate: that one is tuned
// for flat puddles and must keep its look).
//
// Each eligible pixel marches its own mirror ray. Cutout terrain may have discarded neighbouring fragments already.

// ROUGH REFLECTIONS (no extra rays). A rough surface does not mirror one direction but a lobe (GGX); the lobe's footprint at
// the hit is ~ distance x roughness, so the hit is filtered over a disc of that radius in the history image (projected to
// uv at the hit's depth): sharp next to the surface (contact hardening), blurrier the farther the thing mirrored is, mirror-
// sharp for smooth materials (no extra taps at a UV radius of 0.0008 or less). SHADE_PBR_SSR_TAPS taps on a Vogel disc, rotated per pixel
// (interleaved gradient noise, TAA averages it out), Gaussian weights, and (SHADE_PBR_SSR_BILATERAL) weighted by how close
// each tap's history depth is to the hit's, so the blur does not drag the foreground or the sky over the mirrored surface.
// Beyond the roughness cut-off (ShadeLook.pbrSsr.z) the screen contributes nothing and the sky/ambient environment stays
// (a lobe that wide is, for this purpose, the mean light, which is what the environment term already is).
//
// WHERE IT GOES. terrain_own.metal's labPBR block mixes the hit into the environment term of the specular (the sky lookup,
// the cave fill) using saturate(hit.w * strength). F_env, envRoughVis, specular strength and material AO apply
// to the result. A miss keeps the analytic environment.
//
// Inputs from ShadeLook.pbrSsr: x strength (0 = off), y threshold on visible environment specular (the march only runs where a mirror
// shows: 0.05), z roughness cut-off (0.55; labPBR roughness is (1 - smoothness)^2), w blur scale (1 = the lobe's tangent
// ~ roughness). Compile-time (ShadePbr.ssrDefines): SHADE_PBR_SSR, _STEPS, _DIST, _TAPS, _BILATERAL.
// UNITS: as shade_common.metal (camera-relative world, blocks; radiance before exposure; reversed-Z).
#ifndef MCOPT_SHADE_PBR_SSR
#define MCOPT_SHADE_PBR_SSR

#if defined(MCOPT_HDR) && defined(SHADE_PBR) && defined(SHADE_PBR_SSR)

#ifndef SHADE_PBR_SSR_STEPS
#define SHADE_PBR_SSR_STEPS 16
#endif
#ifndef SHADE_PBR_SSR_DIST
#define SHADE_PBR_SSR_DIST 96.0
#endif
#ifndef SHADE_PBR_SSR_TAPS
#define SHADE_PBR_SSR_TAPS 6
#endif

constexpr sampler shadePbrLinear(filter::linear, address::clamp_to_edge, coord::normalized);
constexpr sampler shadePbrNearest(filter::nearest, address::clamp_to_edge, coord::normalized);

// March with nonlinear spacing (dense near the start), the first
// crossing refined by 3 bisection steps and checked for thickness. Returns (uv, fade, 1) or w < 0; hitPoint = the
// camera-relative hit. Same march as shadeWxHistMarch (weather_surface.metal): the history's depth is linear view depth in
// blocks, the ray's is 1 / lerp(1/w0, 1/w1, t), exact along the projected segment. A crossing behind a thin thing, or where the
// history shows sky, keeps marching (the first one behind real geometry stays as a fallback, w 11, so a ray that passed behind
// a trunk does not fall back to the bright sky).
static float4 shadePbrMarch(float3 p, float3 r, float maxDist, float jitter, constant ShadeLook &L,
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
	const int n = SHADE_PBR_SSR_STEPS;
	float inv = 1.0 / float(n);
	float tPrev = 0.0;
	float4 back = float4(0.0, 0.0, 0.0, -1.0);
	float3 backPoint = float3(0.0);
	for (int i = 1; i <= n; i++) {
		float u = (float(i) - jitter) * inv;
		float t = u * (0.3 + 0.7 * u) * tEnd;
		float2 s = s0 + d * t;
		float wr = 1.0 / mix(iw0, iw1, t);
		float ws = float(histDepth.sample(shadePbrNearest, s * 0.5 + 0.5, level(0.0)).r);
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
			float dm = float(histDepth.sample(shadePbrNearest, sm * 0.5 + 0.5, level(0.0)).r);
			if (wm > dm) { hi = m; wHi = dm; } else lo = m;
		}
		float2 sh = s0 + d * hi;
		float2 uv = sh * 0.5 + 0.5;
		float wh = wHi;
		float wrh = 1.0 / mix(iw0, iw1, hi);
		float wpv = 1.0 / mix(iw0, iw1, tPrev);
		float thick = 0.35 + 0.025 * wh + abs(wrh - wpv) * 3.0;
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

struct ShadePbrSsrIn {
	float3 p;     // camera-relative position
	float3 r;     // this pixel's mirror direction (from the material normal)
	float3 nf;    // the face normal, toward the camera
	float2 pixel; // fragment position
	float rough;  // GGX alpha from the terrain BRDF, >= 0.0025
	float gate;   // 0..1: how much this pixel wants the screen's reflection (0: none)
};

// The mirror image of the screen along the pixel's mirror ray: (radiance before exposure, weight); weight 0 = no hit (the
// caller keeps its environment). The caller checks the gate and previous exposure before entering.
static float4 shadePbrSsr(ShadePbrSsrIn s, float prevExposure, constant ShadeFrame &f, constant ShadeLook &L,
                          texture2d<half> hist, texture2d<half> histDepth) {
	float3 hp = float3(0.0);
	float3 po = s.p + s.nf * 0.02; // start just off the surface to avoid a hit on the same face
	float jp = shadeNoise(s.pixel, f.flags2.x);
	float4 h = shadePbrMarch(po, s.r, SHADE_PBR_SSR_DIST, jp, L, histDepth, hp);
	if (h.w < 0.0) return float4(0.0);
	float2 huv = h.xy;
	float fade = h.z;
	float dist = length(hp - po);
	// the lobe's footprint at the hit: its tangent (~ the roughness x the blur scale) x the distance travelled, in blocks, then
	// as uv at the hit's depth (focal terms of the projection: the jitter is in its [2][0..1], not here)
	float wh = max((L.prevViewProjNoJitter * float4(hp, 1.0)).w, 0.5);
	float foot = dist * s.rough * L.pbrSsr.w;
	float2 uvRad = foot * 0.5 * float2(abs(f.proj[0][0]), abs(f.proj[1][1])) / wh;
	float mRad = max(uvRad.x, uvRad.y);
	if (mRad > 0.06) uvRad *= 0.06 / mRad; // at most 6 % of the screen: the taps stay near enough to be cached
	float3 c = float3(hist.sample(shadePbrLinear, huv, level(0.0)).rgb);
#if SHADE_PBR_SSR_TAPS > 0
	if (mRad > 0.0008) { // UV radius, independent of output resolution
		float rot = shadeNoise(s.pixel, f.flags2.x + 17) * 6.2831853;
		float3 acc = c;
		float wsum = 1.0;
		for (int i = 0; i < SHADE_PBR_SSR_TAPS; i++) {
			float fi = float(i) + 0.5;
			float rr = sqrt(fi / float(SHADE_PBR_SSR_TAPS)); // Vogel disc: equal area per tap
			float ang = fi * 2.39996323 + rot;
			float2 tuv = huv + float2(cos(ang), sin(ang)) * rr * uvRad;
			float wt = exp(-1.6 * rr * rr);
#ifdef SHADE_PBR_SSR_BILATERAL
			// taps whose depth differs much from the hit's (the foreground, the sky) count less: the blur stays on the mirrored surface
			float dd = float(histDepth.sample(shadePbrNearest, tuv, level(0.0)).r);
			float kd = abs(dd - wh) / (0.2 * wh + 1.0);
			wt /= 1.0 + kd * kd;
#endif
			acc += float3(hist.sample(shadePbrLinear, tuv, level(0.0)).rgb) * wt;
			wsum += wt;
		}
		c = acc / wsum;
	}
#endif
	c = min(c / prevExposure, float3(256.0)); // (before exposure; no hot pixel or sun disc makes fireflies)
	// prevScene is taken before the final pass adds the haze: add it for the hit's distance (as the puddles', FT2.7)
	if (f.flags.x == SHADE_DIM_OVERWORLD && shadeFeature(L, SHADE_FEATURE_HAZE) && f.fogColor.a < 0.5) {
		float3 T;
		float3 S = shadeHazeInscatterFrom(hp - s.p, f.cameraBlock.y + f.cameraFract.y + s.p.y, f, L, 1.0, T);
		c = c * T + S;
	}
	return float4(c, saturate(fade) * s.gate);
}

#endif // MCOPT_HDR && SHADE_PBR && SHADE_PBR_SSR
#endif // MCOPT_SHADE_PBR_SSR
