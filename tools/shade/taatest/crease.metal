// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
// Compiled after the production taa.metal by run.sh crease.
struct TestScene {
	float4 size, geometry, lower, upper;
	uint mode;
};
struct TestSurface {
	half4 color [[color(0)]];
	half4 guide [[color(1)]];
	float opaque [[color(2)]];
	float depth [[depth(any)]];
};

fragment TestSurface crease_scene(TaaVOut v [[stage_in]], constant TaaParams &p [[buffer(0)]], constant TestScene &s [[buffer(1)]]) {
	float2 raster = v.position.xy - p.jitter.xy, ndc = 2.0 * raster / s.size.xy - 1.0;
	bool modeled = (s.mode & 16u) != 0;
	uint mode = s.mode & 15u;
	float edge = s.geometry.y + s.geometry.x * (raster.x - .5 * s.size.x);
	bool lower = raster.y < edge;
	float z = lower ? .4 - .25 * ndc.y + .35 * (2.0 * edge / s.size.y - 1.0) : .4 + .10 * ndc.y;
	uint face = lower ? 4u : 5u;
	if (modeled) {
		float worldX = .5 + .25 * ndc.x - .25 * s.geometry.x * s.size.y / s.size.x * ndc.y;
		lower = worldX < .505;
		z = lower ? .35 : .65;
		face = 6u;
		if (mode == 3 && abs(worldX - .505) < .008) { face = 3; z = .73; }
	}
	switch (mode) {
		case 1: if (!modeled) face = lower ? 5u : 6u; break; // parallel rectangles with different depth
		case 2: if (!modeled && !lower) z += .03 * (ndc.y - .05); break; // ramp with a snapped terrain normal
		case 3: if (!modeled && abs(raster.y - edge) < .8) { face = 3; z = .45; } break; // nearer narrow rail
		case 4: if (!lower) face = 10; break; // swaying foliage
		case 5: if (!lower) face = 19; break; // entity
		case 6: if (!lower) face = 0; break; // missing guide
	}
	TestSurface out;
	out.color = half4(half3(lower ? s.lower.rgb : s.upper.rgb), 1);
	out.guide = half4(0, 0, 0, as_type<half>(ushort((face << 11u) | 2047u)));
	out.opaque = mode == 7 && !lower ? z - .005 : z; // later water/entity draw covers the opaque guide
	out.depth = z;
	return out;
}

kernel void crease_read(constant TaaParams &p [[buffer(0)]], texture2d<half> color [[texture(0)]],
                        depth2d<float> depth [[texture(1)]], texture2d<half, access::read> guide [[texture(2)]],
                        texture2d<float, access::read> opaque [[texture(3)]], device float4 *samples [[buffer(1)]],
                        device const uint *cells [[buffer(2)]], device const uint *rectangles [[buffer(3)]],
                        constant uint &mode [[buffer(4)]], uint2 xy [[thread_position_in_grid]]) {
	float2 pin = (float2(xy) + .5) * p.jitter.zw + p.jitter.xy;
	int2 base = clamp(int2(floor(pin)), int2(1), int2(p.input.xy) - 2);
	constexpr sampler point(filter::nearest, address::clamp_to_edge);
	float4 corners = depth.gather(point, pin / p.input.xy);
	half3 sentinel = half3(.125h, .25h, .375h), result = sentinel;
	bool valid = mode & 16u ? taaModelEdge(color, depth, guide, opaque, p, base, pin, corners, cells, rectangles, float4(0,0,0,1), result)
	                        : taaGiCrease(color, depth, guide, opaque, p, base, pin, corners, result);
	// A failed late proof must leave the caller's ordinary reconstruction intact.
	if (!valid && any(result != sentinel)) { samples[xy.x + uint(p.output.x) * xy.y] = float4(0,0,0,-1); return; }
	samples[xy.x + uint(p.output.x) * xy.y] = float4(taaExpand(float3(result)), float(valid));
}
