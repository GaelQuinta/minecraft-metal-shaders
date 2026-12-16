// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Concatenated after ao.metal and cortao.metal with SSGI_PASS. Store scene-linear irradiance / pi.
// The colour comes from the very same opaque sample as the stochastic mip's depth and normal.
struct SsgiResult {
	half2 ao [[color(0)]];
	half4 light [[color(1)]];
};

// Trace one of the cosine rays left open by the short-range mask. At a depth crossing,
// intersect the sampled plane and check that the refined hit is visible at that pixel.
// A fixed screen thickness would miss the far wall seen at a grazing angle.
template<int Steps>
static inline float4 ssgiTrace(texture2d<uint> data, texture2d<half> scene, float inv, int2 xy, int2 end,
		float3 ray, float3 dx, float3 dy, float z, float3 dir, float3 proj, float radius) {
	float pixel = z * length(dy);
	for (int i = 1; i <= Steps; ++i) {
		float distance = radius * (float(i * i) / (Steps * Steps));
		float depth = z + proj.z * distance;
		if (depth <= 0.001) break;
		int2 q = xy + int2(round(proj.xy * (distance / depth)));
		if (any(q < 0) || any(q > end)) break;
		uint packed = data.read(uint2(q)).x;
		float sampleZ = as_type<float>(packed & ~1023u);
		if (!packed || sampleZ > depth) continue;
		float3 sn = coNormal(packed);
		float cosine = -dot(dir, sn);
		if (cosine <= 0.01) continue;
		float2 delta = float2(q - xy);
		float3 v = ray * (sampleZ - z) + (dx * delta.x + dy * delta.y) * sampleZ;
		float hit = -dot(v, sn) / cosine;
		if (hit <= 0.75 * pixel || hit > radius) continue;
		float hitZ = z + proj.z * hit;
		int2 cell = xy + int2(round(proj.xy * (hit / max(hitZ, 0.001))));
		if (hitZ <= 0.0 || any(cell < 0) || any(cell > end)) break;
		uint actual = data.read(uint2(cell)).x;
		float at = as_type<float>(actual & ~1023u);
		if (!actual || dot(sn, coNormal(actual)) < 0.9) break;
		float tolerance = min(0.2, 1.5 * pixel / max(0.05, abs(dot(sn, ray + dir * (hit / z)))));
		if (abs(at - hitZ) > tolerance) break;
		uint2 px = min(2u * uint2(cell) + 1u, uint2(scene.get_width() - 1u, scene.get_height() - 1u));
		float3 rgb = float3(scene.read(px).rgb) * inv;
		return float4(clamp(rgb, 0.0, 6.0), 1.0);
	}
	return 0;
}

template<int Rays, int Steps>
static inline float4 ssgiWide(constant AoParams &a, texture2d<uint> data, texture2d<half> scene, float inv,
		uint2 xy, float3 ray, float3 dx, float3 dy, float z, float3 n, float radius, uint covered) {
	float noise = fract(52.982 * fract(dot(float2(xy), float2(0.06711, 0.00584))));
	float3 t = coTangent(n, 2.0 * M_PI_F * fract(17.0 * noise + a.sampling.x + a.sampling.y));
	float3 b = cross(n, t);
	float3 dz = cross(dx, dy);
	float det = dot(dz, ray);
	if (abs(det) < 1e-20) return 0.0;
	float3x3 project = transpose(float3x3(cross(dy, ray), cross(ray, dx), dz)) * (1.0 / det);
	float4 sum = 0;
	int2 end = int2(a.size.xy) / 2 - 1;
	float jitter = fract(noise * 13.0 + a.sampling.y);
	for (int i = 0; i < Rays; ++i) {
		uint k = min(uint((i + jitter) * (float(CORTAO_RAYS) / Rays)), CORTAO_RAYS - 1u);
		if (covered & (1u << k)) continue;
		float3 local = coRay(k);
		float3 dir = local.x * t + local.y * b + local.z * n;
		sum += ssgiTrace<Steps>(data, scene, inv, int2(xy), end, ray, dx, dy, z, dir, project * dir, radius);
	}
	return sum / float(Rays);
}

static inline half4 ssgiHistory(constant AoParams &a, texture2d<half> previous, texture2d<half> depth, float3 world, float z, float4 light) {
	light *= 1.0 - smoothstep(48.0, 80.0, z);
	if (a.size.z > 0.0) {
		float4 clip = a.previousVP * float4(world, 1.0);
		float2 uv = clip.xy / max(clip.w, 1e-5) * 0.5 + 0.5;
		if (clip.w > 0.0 && all(abs(uv - 0.5) <= 0.5)) {
			constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
			float2 q = clamp(uv * a.size.zw * 0.5 - 0.25, 0.5, ceil(a.size.zw * 0.5) - 0.5);
			half4 h = previous.sample(linear, q);
			if (abs(float(depth.sample(linear, q).g) - clip.w) < min(0.2, 0.025 * clip.w))
				light = mix(float4(h), light, 0.055);
		}
	}
	return half4(light);
}

fragment SsgiResult ssgi_fs(float4 pos [[position]], constant AoParams &a [[buffer(0)]],
		texture2d<uint> data [[texture(0)]], texture2d<half> previous [[texture(1)]], texture2d<uint> table [[texture(2)]],
		texture2d<half> scene [[texture(3)]], texture2d<half> oldLight [[texture(4)]],
		constant float4 *gpu [[buffer(18)]]) {
	uint2 xy = uint2(pos.xy);
	uint packedData = data.read(xy).r;
	if (!packedData) return {half2(1, 0), half4(0)};
	float z = as_type<float>(packedData & ~1023u);
	if (z >= 80.0 && ssgiOnly(a)) return {half2(1, 0), half4(0)};
	float3 n = coNormal(packedData);
	float2 scale = 2.0 / a.size.xy;
	float2 ndc = min(2.0 * float2(xy) + 1.5, a.size.xy - 0.5) * scale - 1.0;
	float3 eye = a.inverseVP[2].xyz / a.inverseVP[2].w;
	float4 base = a.inverseVP * float4(ndc, 0, 1);
	float3 ray = base.xyz - base.w * eye;
	float3 dx = (a.inverseVP[0].xyz - eye * a.inverseVP[0].w) * (2.0 * scale.x);
	float3 dy = (a.inverseVP[1].xyz - eye * a.inverseVP[1].w) * (2.0 * scale.y);
	float inv = 1.0 / max(gpu[11].x, 1e-5); // ShadeGpu.exposure.x, byte 176
	float4 light = 0.0;
	uint covered = 0u;
	float loss = a.sampling.w > 1.5 ? coLoss<CORTAO_HIGH>(a, data, table, xy, ray, dx, dy, z, n, scene, inv, light, covered)
		: a.sampling.w > 0.5 ? coLoss<CORTAO_NORMAL>(a, data, table, xy, ray, dx, dy, z, n, scene, inv, light, covered)
		: coLoss<CORTAO_LOW>(a, data, table, xy, ray, dx, dy, z, n, scene, inv, light, covered);
	// The low 12 seed bits still drive the stochastic mip choice.
	uint config = uint(a.sampling.z) >> 12;
	float radius = float(config & 255u) / 16.0;
	if (radius > 0.0 && z < 80.0) {
		light += (config & 256u) != 0u
			? ssgiWide<2, 5>(a, data, scene, inv, xy, ray, dx, dy, z, n, radius, covered)
			: ssgiWide<1, 3>(a, data, scene, inv, xy, ray, dx, dy, z, n, radius, covered);
		// The sparse estimate of uncovered directions can fluctuate. Bound the combined weight.
		light /= max(1.0, light.w);
	}
	float3 world = eye + ray * z;
	return {aoHistory(a, previous, world, z, loss), ssgiHistory(a, oldLight, previous, world, z, light)};
}

// Filter only the reader's copy. Feeding this back into history would diffuse light across edges.
fragment half4 ssgi_filter(float4 pos [[position]], constant AoParams &a [[buffer(0)]],
		texture2d<half> src [[texture(0)]], texture2d<half> ao [[texture(1)]]) {
	int2 q = int2(pos.xy);
	half4 h = src.read(uint2(q));
	half z = ao.read(uint2(q)).g;
	if (!(z > 0.0h)) return h;
	int2 end = min((int2(a.size.xy) - 1) / 2, int2(src.get_width(), src.get_height()) - 1);
	float4 sum = 0;
	float weights = 0;
	float inv = max(5.0, 32.0 / float(z));
	for (int y = -2; y <= 2; ++y) for (int x = -2; x <= 2; ++x) {
		if (abs(x) + abs(y) > 2) continue;
		uint2 cell = uint2(clamp(q + int2(x, y), int2(0), end));
		half4 tap = src.read(cell);
		float w = saturate(1.0 - abs(float(z - ao.read(cell).g)) * inv);
		sum += float4(tap) * w;
		weights += w;
	}
	return half4(sum / max(weights, 1e-6));
}
