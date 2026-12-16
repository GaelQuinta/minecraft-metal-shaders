// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
#include <metal_stdlib>
using namespace metal;

struct AoParams {
	float4x4 inverseVP;
	float4x4 previousVP; // camera-rebased, including last frame's jitter like the depth we actually sampled
	float4 size;         // byte 128: xy live depth dimensions (also read by mc_shade_ao), zw previous (zero on reset)
	float4 sampling;     // rotation in turns of pi, radial jitter, frame seed, quality tier (0 Low, 1 Normal, 2 High)
};

vertex float4 ao_vs(uint id [[vertex_id]]) {
	return float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0.0, 1.0);
}

#ifdef CORTAO_DH
constant float aoFadeStart = 144.0, aoFadeEnd = 224.0;
#else
constant float aoFadeStart = 96.0, aoFadeEnd = 128.0;
#endif

static inline bool ssgiOnly(constant AoParams &a) {
	return (uint(a.sampling.z) & (1u << 21)) != 0u;
}

// Solid draws over the DH composite, regardless of which mesh was closer. Apply that same
// ownership rule at the receiver AND at every tap used to reconstruct the normal.
struct AoDepth {
	depth2d<float> world;
#ifdef CORTAO_DH
	texture2d<float> dh;
#endif
};

static inline float aoZ(AoDepth depth, uint2 q, float base, float scale) {
	float d = depth.world.read(q);
	if (d <= 0.0) {
#ifdef CORTAO_DH
		float z = depth.dh.read(q).r; // vanilla clip w, independent of DH's near/far
		if (z > 0.0) return z;
#endif
		return 1e5;
	}
	return 1.0 / max(base + d * scale, 1e-5);
}

// The eye-relative ray for unit clip w is affine in pixel coordinates, even with view bobbing.
// Keep depth reconstruction in float. Reversed-Z sky is out of range for every horizon search.
struct AoPlane {
	float3 ray, dx, dy, eye;
	float3 reciprocal; // at the receiver (without depth), per x, per y
	float depthScale;
	float z;
	int2 pixel, end;
};

static inline float3 aoDelta(AoDepth depth, thread const AoPlane &p, int2 offset) {
	int2 q = p.pixel + offset;
	float2 step = float2(offset);
	float z = aoZ(depth, uint2(clamp(q, int2(0), p.end)), p.reciprocal.x + dot(p.reciprocal.yz, step), p.depthScale);
	return p.ray * (z - p.z) + (step.x * p.dx + step.y * p.dy) * z;
}

static inline float3 aoDerivative(AoDepth depth, thread const AoPlane &p, int2 axis) {
	float3 a = aoDelta(depth, p, axis), b = -aoDelta(depth, p, -axis);
	return dot(a, a) < dot(b, b) ? a : b;
}

static inline bool aoPlane(uint2 pos, constant AoParams &a, AoDepth depth, thread AoPlane &p) {
	p.end = int2(a.size.xy) - 1;
	int2 origin = int2(pos) * 2;
	// The prepass extends past the live rectangle. Return an empty surface there even after DRS shrinks.
	if (any(origin > p.end)) return false;
	p.pixel = min(origin + 1, p.end);
	float2 scale = 2.0 / a.size.xy;
	float2 ndc = (float2(p.pixel) + 0.5) * scale - 1.0;
	float4 base = a.inverseVP * float4(ndc, 0.0, 1.0);
	p.depthScale = a.inverseVP[2].w;
	p.z = aoZ(depth, uint2(p.pixel), base.w, p.depthScale);
	// A rejected pixel also skips eye reconstruction in cortao_fs (packed surface = 0).
	// Keep emitters within one maximum ray plus the hit tolerance of the last bounce receiver.
	if (p.z > (ssgiOnly(a) ? 80.0 + 6.0 + 0.2 : aoFadeEnd) || abs(p.depthScale) < 1e-8) return false;
	p.eye = a.inverseVP[2].xyz / p.depthScale;
	p.ray = base.xyz - base.w * p.eye;
	p.reciprocal = float3(base.w, a.inverseVP[0].w * scale.x, a.inverseVP[1].w * scale.y);
	p.dx = a.inverseVP[0].xyz * scale.x - p.eye * p.reciprocal.y;
	p.dy = a.inverseVP[1].xyz * scale.y - p.eye * p.reciprocal.z;
	return true;
}

static inline float3 aoNormal(AoDepth depth, thread const AoPlane &p) {
	float3 view = -normalize(p.ray);
	float3 n = cross(aoDerivative(depth, p, int2(1, 0)), aoDerivative(depth, p, int2(0, 1)));
	n *= rsqrt(max(dot(n, n), 1e-24));
	if (dot(n, view) < 0.0) n = -n;

	return n;
}

// Accumulate physical visibility. Artistic strength belongs to the lighting reader, after averaging.
static inline half2 aoHistory(constant AoParams &a, texture2d<half> previous, float3 world, float z, float loss) {
	float visibility = saturate(1.0 - loss * (1.0 - smoothstep(aoFadeStart, aoFadeEnd, z)));
	if (a.size.z > 0.0) {
		float4 clip = a.previousVP * float4(world, 1.0);
		float2 uv = clip.xy / max(clip.w, 1e-5) * 0.5 + 0.5;
		if (clip.w > 0.0 && all(abs(uv - 0.5) <= 0.5)) {
			// A history texel samples the lower-right pixel of its 2x2 footprint, half a pixel past centre.
			constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
			float2 q = clamp(uv * a.size.zw * 0.5 - 0.25, 0.5, ceil(a.size.zw * 0.5) - 0.5);
			half2 h = previous.sample(linear, q).rg;
			if (abs(float(h.y) - clip.w) < 0.03 * clip.w)
				visibility = mix(float(h.x), visibility, a.sampling.w > 1.5 ? 0.12 : 0.15);
		}
	}
	return half2(visibility, z);
}

// Display ungraded visibility directly in the SDR output. No exposure, bloom, TAA or tone curve.
fragment half4 ao_debug(float4 pos [[position]], constant float4 &scale [[buffer(0)]],
		texture2d<half> history [[texture(0)]]) {
	half v = history.read(min(uint2(pos.xy * scale.xy), uint2(scale.zw))).r;
	return half4(v, v, v, 1.0h);
}
