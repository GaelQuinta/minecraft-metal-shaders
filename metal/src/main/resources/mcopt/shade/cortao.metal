// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Adapted from CORTAO (https://github.com/theagentd/CORTAO), commit 420b168,
// Copyright (c) 2026 Daniel Isheden. MIT License, see LICENSES/MIT-CORTAO.txt.
// Perspective, occlusion only. Concatenated after ao.metal. The offline comparison also
// instantiates the analytic ray test and smaller masks from this same source.
#ifndef CORTAO_RAYS
#define CORTAO_RAYS 32
#endif
#ifndef CORTAO_NORMAL
#define CORTAO_LOW 4
#define CORTAO_NORMAL 6
#define CORTAO_HIGH 12
#endif

constant float coGolden = 2.39996323;
constant uint coSide = 24, coLayers = 16;
constant float coRadius = 48.0; // in AO texels, also the zero border dispatched by mc_shade_ao

static inline float3 coRay(uint i) {
	float r2 = (float(i) + 0.5) / CORTAO_RAYS;
	float phi = coGolden * float(i);
	return float3(float2(cos(phi), sin(phi)) * sqrt(r2), sqrt(1.0 - r2));
}

static inline uint coIntersect(float3 d, float radius) {
	float threshold = max(0.0, 1.0 - 0.5 * radius * radius);
	uint mask = 0;
	#pragma clang loop unroll(full)
	for (uint i = 0; i < CORTAO_RAYS; ++i)
		if (dot(d, coRay(i)) > threshold) mask |= 1u << i;
	return mask;
}

// One-time bake. Flatten the sphere map layers into rows, so even the 32-bit table
// fits in 36 KiB. Keep a hit for the closest texel of each ray at sub-texel radii.
kernel void cortao_table(texture2d<uint, access::write> table [[texture(0)]], uint2 xy [[thread_position_in_grid]]) {
	uint2 cell = uint2(xy.x, xy.y % coSide);
	float2 e = (float2(cell) + 0.5) * (2.0 / coSide) - 1.0;
	float z = saturate(1.0 - dot(e, e));
	float3 d = float3(2.0 * sqrt(z) * e, 2.0 * z - 1.0);
	float r = (float(xy.y / coSide) + 0.5) * (sqrt(2.0) / coLayers);
	uint mask = coIntersect(d, r);
	for (uint i = 0; i < CORTAO_RAYS; ++i) {
		float3 v = coRay(i);
		float2 uv = v.xy * rsqrt(8.0 + 8.0 * v.z) + 0.5;
		if (all(cell == uint2(uv * coSide))) mask |= 1u << i;
	}
	table.write(uint4(mask), xy);
}

// The normal is in world space here. Octahedral encoding preserves all six exact block
// normals, including -Z. The remaining 13 mantissa bits keep depth errors below one pixel.
static inline float2 coFold(float2 e) {
	return (1.0 - abs(e.yx)) * select(float2(-1), float2(1), e >= 0.0);
}

static inline uint coPack(float3 n, float z) {
	float2 e = n.xy / max(dot(abs(n), float3(1)), 1e-6);
	uint2 q = uint2(round((n.z < 0 ? coFold(e) : e) * 15.0) + 15.0);
	return ((as_type<uint>(z) + 512u) & ~1023u) | q.x | (q.y << 5);
}

static inline float3 coNormal(uint data) {
	float2 e = (float2(uint2(data, data >> 5) & 31u) - 15.0) / 15.0;
	float z = 1.0 - abs(e.x) - abs(e.y);
	return normalize(float3(z < 0 ? coFold(e) : e, z));
}

// A single lane of each 2x2 group writes its representative to the next level.
// Invert this choice at lookup time to locate a sloping surface at the actual sample.
static inline uint2 coChild(uint2 parent, uint seed, uint lod) {
	return (parent.yx ^ (uint2(seed) >> uint2(2 * lod, 2 * lod + 1))) & 1u;
}

kernel void cortao_pre(constant AoParams &a [[buffer(0)]], depth2d<float> world [[texture(0)]],
#ifdef CORTAO_DH
		texture2d<float> dh [[texture(2)]],
#endif
		texture2d<uint, access::write> data [[texture(1)]], uint2 xy [[thread_position_in_grid]]) {
#ifdef CORTAO_DH
	AoDepth depth = {world, dh};
#else
	AoDepth depth = {world};
#endif
	AoPlane p;
	uint value = aoPlane(xy, a, depth, p) ? coPack(aoNormal(depth, p), p.z) : 0u;
	data.write(uint4(value), xy);
	for (uint lod = 1; lod < data.get_num_mip_levels(); ++lod) {
		uint2 parent = xy >> 1;
		if (any((xy & 1u) != coChild(parent, uint(a.sampling.z), lod))
				|| parent.x >= data.get_width(lod) || parent.y >= data.get_height(lod)) break;
		data.write(uint4(value), parent, lod);
		xy = parent;
	}
}

// A rotated basis for the projected sample disk and an independent one for the cosine rays.
static inline float3 coTangent(float3 n, float angle) {
	float3 t = normalize(cross(abs(n.y) < 0.95 ? float3(0,1,0) : float3(1,0,0), n));
	return cos(angle) * t + sin(angle) * cross(n, t);
}

static inline uint coMask(float3 d, float radius, texture2d<uint> table) {
#ifdef CORTAO_ANALYTIC
	return coIntersect(d, radius);
#else
	if (d.z <= -0.99) return 0;
	float2 uv = d.xy * rsqrt(8.0 * (1.0 + d.z)) + 0.5;
	uint2 xy = min(uint2(saturate(uv) * coSide), coSide - 1);
	xy.y += coSide * min(uint(radius * (coLayers * sqrt(0.5))), coLayers - 1);
	return table.read(xy).x;
#endif
}

template<int Count>
static inline float coLoss(constant AoParams &a, texture2d<uint> data, texture2d<uint> table,
		uint2 xy, float3 ray, float3 dx, float3 dy, float z, float3 n
#ifdef SSGI_PASS
		, texture2d<half> scene, float inverseExposure, thread float4 &bounce, thread uint &covered
#endif
		) {
	float noise = fract(52.982 * fract(dot(float2(xy), float2(0.06711, 0.00584))));
	float jitter = fract(7.0 * noise + a.sampling.y);
	float3 view = -normalize(ray);
	float3 t = coTangent(n, 2.0 * M_PI_F * fract(17.0 * noise + a.sampling.x + a.sampling.y));
	float3 b = cross(n, t);
	float pixel = z * length(dy);
	float radius = min(1.75, coRadius * pixel);
	float3 right = coTangent(view, 2.0 * M_PI_F * fract(noise + a.sampling.x));
	float3 up = cross(view, right);
	// All three dual basis vectors share the same signed determinant.
	float3 dz = cross(dx, dy);
	float det = dot(dz, ray);
	if (abs(det) < 1e-20) {
#ifdef SSGI_PASS
		covered = 0u;
#endif
		return 0.0;
	}
	float3x3 project = transpose(float3x3(cross(dy, ray), cross(ray, dx), dz)) * (1.0 / det);
	float3 dr = (project * right) * radius;
	float3 du = (project * up) * radius;
	float3 centre = ray * z + n * (0.35 * pixel);
	float baseMip = log2(radius / pixel) - 4.0;
	uint bits = 0;
	#pragma clang loop unroll(full)
	for (int i = 0; i < Count; ++i) {
		float inner = pow(float(i) / Count, 1.75);
		float outer = pow(float(i + 1) / Count, 1.75);
		float weight = sqrt(outer * outer - inner * inner);
		float angle = coGolden * i;
		float3 offset = (cos(angle) * dr + sin(angle) * du) * mix(inner, outer, jitter);
		float2 step = offset.xy / max(z + offset.z, 0.001);
		step *= min(1.0, coRadius * rsqrt(max(dot(step, step), 1e-6)));
		int2 q = int2(xy) + int2(round(step));
		uint lod = uint(clamp(round(baseMip + log2(outer)), 0.0, float(data.get_num_mip_levels() - 1)));
		uint2 cell = uint2(q) >> lod;
		if (cell.x >= data.get_width(lod) || cell.y >= data.get_height(lod)) continue;
		uint packedData = data.read(cell, lod).r;
		if (packedData == 0) continue;
		for (uint m = lod; m > 0; --m) cell = 2u * cell + coChild(cell, uint(a.sampling.z), m);
		float2 delta = float2(cell) - float2(xy);
		float3 v = (ray + dx * delta.x + dy * delta.y) * as_type<float>(packedData & ~1023u) - centre;
		float r2 = dot(v, v);
		if (r2 >= 1.75 * 1.75 || dot(v, n) <= 0) continue;
		float inv = rsqrt(r2);
		float3 direction = v * inv;
		float3 sn = coNormal(packedData);
		float slope = rsqrt(max(dot(sn, view), 0.25));
		float size = radius * weight * slope * inv;
		// Move a front-facing disk behind the sample. Backface boost is zero.
		if (dot(sn, direction) < 0.5)
			direction = normalize(direction - sn * (size / max(1.0 - 0.5 * size * size, 1e-6)));
		float3 local = float3(dot(t, direction), dot(b, direction), dot(n, direction));
		uint mask = coMask(local, size, table);
#ifdef SSGI_PASS
		// First coverage (Screen Space Indirect Lighting with Visibility Bitmask, 2023).
		// These rays already follow a cosine distribution. Back faces can block but cannot emit.
		uint fresh = mask & ~bits;
		if (fresh && dot(sn, v) < 0.0) {
			uint2 pixelXY = min(2u * cell + 1u, uint2(a.size.xy) - 1u);
			float3 light = float3(scene.read(pixelXY).rgb) * inverseExposure;
			bounce += float4(clamp(light, 0.0, 6.0), 1.0) * (float(popcount(fresh)) / CORTAO_RAYS);
		}
#endif
		bits |= mask;
	}
#ifdef SSGI_PASS
	covered = bits;
#endif
	return float(popcount(bits)) / CORTAO_RAYS;
}

#ifndef SSGI_PASS
fragment half2 cortao_fs(float4 pos [[position]], constant AoParams &a [[buffer(0)]],
		texture2d<uint> data [[texture(0)]], texture2d<half> previous [[texture(1)]], texture2d<uint> table [[texture(2)]]) {
	uint2 xy = uint2(pos.xy);
	uint packedData = data.read(xy).r;
	if (!packedData) return half2(1, 0);
	float z = as_type<float>(packedData & ~1023u);
	float3 n = coNormal(packedData);
	float2 scale = 2.0 / a.size.xy;
	float2 ndc = (min(2.0 * float2(xy) + 1.5, a.size.xy - 0.5)) * scale - 1.0;
	float3 eye = a.inverseVP[2].xyz / a.inverseVP[2].w;
	float4 base = a.inverseVP * float4(ndc, 0, 1);
	float3 ray = base.xyz - base.w * eye;
	float3 dx = (a.inverseVP[0].xyz - eye * a.inverseVP[0].w) * (2.0 * scale.x);
	float3 dy = (a.inverseVP[1].xyz - eye * a.inverseVP[1].w) * (2.0 * scale.y);
	// sampling.w: the quality tier, 0 Low, 1 Normal, 2 High.
	float loss = a.sampling.w > 1.5 ? coLoss<CORTAO_HIGH>(a, data, table, xy, ray, dx, dy, z, n)
		: a.sampling.w > 0.5 ? coLoss<CORTAO_NORMAL>(a, data, table, xy, ray, dx, dy, z, n)
		: coLoss<CORTAO_LOW>(a, data, table, xy, ray, dx, dy, z, n);
	return aoHistory(a, previous, eye + ray * z, z, loss);
}
#endif
