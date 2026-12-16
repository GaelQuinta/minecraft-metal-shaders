// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Offline alternative. Build conservative view-depth intervals for 4x4 tiles of the packed surface.
// CORTAO's higher mips are stochastic, so they cannot be used to skip empty ray segments.
kernel void march_bounds(texture2d<uint> data [[texture(0)]], texture2d<float, access::write> bounds [[texture(1)]],
		uint2 q [[thread_position_in_grid]]) {
	float lo = 1e5, hi = 0;
	for (uint i = 0; i < 16; ++i) {
		float z = as_type<float>(data.read(4 * q + uint2(i % 4, i / 4)).x & ~1023u);
		if (z > 0) lo = min(z, lo);
		hi = max(z, hi);
	}
	bounds.write(float4(lo, hi, 0, 0), q);
}

fragment SsgiResult march_fs(float4 pos [[position]], constant AoParams &a [[buffer(0)]],
		texture2d<uint> data [[texture(0)]], texture2d<half> previous [[texture(1)]], texture2d<float> bounds [[texture(2)]],
		texture2d<half> scene [[texture(3)]], texture2d<half> oldLight [[texture(4)]],
		constant float4 *gpu [[buffer(18)]]) {
	uint2 xy = uint2(pos.xy);
	uint packedData = data.read(xy).r;
	if (!packedData) return {half2(1, 0), half4(0)};
	float z = as_type<float>(packedData & ~1023u);
	float3 n = coNormal(packedData);
	float2 scale = 2.0 / a.size.xy;
	float2 ndc = (2.0 * float2(xy) + 1.5) * scale - 1.0;
	float3 eye = a.inverseVP[2].xyz / a.inverseVP[2].w;
	float4 base = a.inverseVP * float4(ndc, 0, 1);
	float3 ray = base.xyz - base.w * eye;
	float3 dx = (a.inverseVP[0].xyz - eye * a.inverseVP[0].w) * (2.0 * scale.x);
	float3 dy = (a.inverseVP[1].xyz - eye * a.inverseVP[1].w) * (2.0 * scale.y);
	float3x3 project = transpose(float3x3(cross(dy, ray), cross(ray, dx), cross(dx, dy))) * (1.0 / dot(cross(dx,dy),ray));
	float noise = fract(52.982 * fract(dot(float2(xy), float2(0.06711, 0.00584))));
	float3 t = coTangent(n, 2.0 * M_PI_F * fract(noise + a.sampling.x));
	float3 b = cross(n, t);
	float3 light = 0;
	int count = 2 + 2 * int(a.sampling.w);
	float hits = 0;
	for (int i = 0; i < count; ++i) {
		float r2 = (i + fract(7.0 * noise + a.sampling.y)) / count;
		float phi = coGolden * i;
		float3 d = sqrt(1.0 - r2) * n + sqrt(r2) * (t * cos(phi) + b * sin(phi));
		float3 dir = project * d;
		float3 bias = project * n * (0.6 * z * length(dy));
		for (int j = 1; j <= 8; ++j) {
			float distance = (1.75 / 64.0) * float(j * j);
			float3 step = dir * distance + bias;
			float depth = z + step.z;
			if (depth <= 0) break;
			int2 q = int2(xy) + int2(round(step.xy / depth));
			if (any(q < 0) || any(q >= int2(a.size.xy) / 2)) break;
			float2 tile = bounds.read(uint2(q) >> 2).xy;
			float thickness = min(0.46, 0.08 + distance * 0.28);
			if (depth < tile.x || depth > tile.y + thickness) continue;
			uint sampleData = data.read(uint2(q)).x;
			float dz = depth - as_type<float>(sampleData & ~1023u);
			if (!sampleData || dz < 0 || dz > thickness) continue;
			if (dot(coNormal(sampleData), d) < -0.01) {
				light += clamp(float3(scene.read(2u * uint2(q) + 1u).rgb) / gpu[11].x, 0.0, 6.0);
				hits++;
			}
			break;
		}
	}
	return {half2(1.0 - hits / count, z), ssgiHistory(a, oldLight, previous, eye + ray * z, z, float4(light, hits) / count)};
}
