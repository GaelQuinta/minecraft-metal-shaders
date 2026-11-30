// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Copy the immutable terrain once when a refit slot is created, then update only
// the crossed plant range. All six vertices use their actual opposite corner.
struct GiWindParams {
	int4 section;	 // world-space block origin and first position of the plant range
	uint4 hitWords;	 // base of 32-word UV, normal and per-position motion records
	float4 relative; // camera-relative section origin and number of plant quads
};
kernel void gi_wind_plants(device const float4 *rest [[buffer(0)]], device float4 *posed [[buffer(1)]],
						   constant GiWindParams &p [[buffer(2)]], constant ShadeSway &sw [[buffer(3)]],
						   device ushort *hitWords [[buffer(4)]], device const float4 *previous [[buffer(5)]],
						   uint index [[thread_position_in_grid]]) {
	if (index >= uint(p.relative.w))
		return;
	uint base = uint(p.section.w) + 6 * index;
	float3 center = float3(rest[base + 1].w, rest[base + 2].w, rest[base + 3].w);
	uint packed = uint(rest[base].w), type = packed & 7u;
	float3 q[6];
	for (uint k = 0; k < 6; k++) {
		float3 position = rest[base + k].xyz;
		float fade = 1.0 - smoothstep(24.0, 48.0, length(position + p.relative.xyz));
		float gate = smoothstep(.55, .9, float(packed >> 3) / 15.) * sw.wind.y * fade;
		float3 shift = fade > 0 && sw.info.x >= 1 ? shadeRootedSway(position, 2 * center - position, p.section.xyz,
																	p.relative.xyz, type, gate, fade, sw)
												  : 0;
		q[k] = position + shift;
		float3 motion = q[k] - (p.hitWords.y ? posed[base + k].xyz : previous[base + k].xyz);
		uint delta = p.hitWords.x + 32 * index + 14 + 3 * k;
		for (uint d = 0; d < 3; d++)
			hitWords[delta + d] = as_type<ushort>(half(motion[d]));
		posed[base + k] = float4(q[k], rest[base + k].w);
	}
	for (uint t = 0; t < 2; t++) {
		uint k = t * 3;
		float3 normal = cross(q[k + 1] - q[k], q[k + 2] - q[k]);
		normal /= max(abs(normal.x) + abs(normal.y) + abs(normal.z), 1e-12);
		float2 oct = normal.xy;
		if (normal.z < 0)
			oct = (1 - abs(oct.yx)) * select(float2(-1), float2(1), oct >= 0);
		ushort2 code = ushort2(round(saturate(oct * .5 + .5) * 255));
		hitWords[p.hitWords.x + index * 32 + 12 + t] = code.x | (code.y << 8);
	}
}
