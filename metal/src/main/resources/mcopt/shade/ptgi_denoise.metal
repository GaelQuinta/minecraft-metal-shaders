// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Temporal variance-guided filtering of demodulated diffuse radiance. History remains
// in linear light. Log luminance is used only to estimate the spatial filter's weights.
static float giFilterLogLight(float3 rgb) {
	return log2(1 + 16 * dot(rgb, float3(.2126, .7152, .0722)));
}
static uint giFilterSurface(float4 n, float depth) {
	float2 oct = n.xy / max(abs(n.x) + abs(n.y) + abs(n.z), 1e-8);
	if (n.z < 0) oct = (1 - abs(oct.yx)) * select(float2(-1), float2(1), oct >= 0);
	uint2 code = uint2(round(saturate(oct * .5 + .5) * 127));
	return uint(as_type<ushort>(half(depth))) | (code.x << 16) | (code.y << 23) | ((uint(n.w) + 1) << 30);
}
static bool giFilterAccept(uint history, float4 n, float z) {
	if ((history >> 30) != uint(n.w) + 1) return false;
	float storedZ = float(as_type<half>(ushort(history)));
	if (abs(z - storedZ) > max(1e-6, abs(z) * .012)) return false;
	float2 oct = float2((history >> 16) & 127, (history >> 23) & 127) * (2. / 127.) - 1.;
	float3 old = float3(oct, 1 - abs(oct.x) - abs(oct.y));
	old.xy += select(float2(1), float2(-1), old.xy >= 0) * saturate(-old.z);
	return dot(n.xyz, normalize(old)) > .93;
}
static float3 giFilterPosition(uint2 xy, float z, constant GiPixelParams &p) {
	float2 src = floor((float2(xy) + .5) * p.screen.xy / p.screen.zw) + .5;
	return giUnproject(src, z, p);
}
kernel void gi_filter_temporal(
    constant GiPixelParams &p [[buffer(0)]], constant uint &reset [[buffer(1)]],
    texture2d<half, access::read> raw [[texture(0)]], texture2d<half, access::read> albedo [[texture(1)]],
    texture2d<half, access::read> normals [[texture(2)]], texture2d<float, access::read> depths [[texture(3)]],
    texture2d<half, access::read> motion [[texture(4)]], texture2d<half, access::read> reactive [[texture(5)]],
    texture2d<half, access::read> oldColor [[texture(6)]], texture2d<half, access::read> oldMoments [[texture(7)]],
    texture2d<uint, access::read> oldSurface [[texture(8)]], texture2d<half, access::write> color [[texture(9)]],
    texture2d<half, access::write> moments [[texture(10)]], texture2d<uint, access::write> surface [[texture(11)]],
    uint2 xy [[thread_position_in_grid]]) {
	uint2 size = uint2(p.screen.zw);
	if (any(xy >= size)) return;
	float4 sample = float4(raw.read(xy));
	if (sample.a < .5) {
		color.write(half4(0), xy);
		moments.write(half4(0), xy);
		surface.write(uint4(0), xy);
		return;
	}
	float4 n = float4(normals.read(xy));
	float z = depths.read(xy).x;
	float3 estimate = sample.rgb / max(float3(albedo.read(xy).rgb), .01);
	float logLight = giFilterLogLight(estimate);
	float2 m = float2(logLight, logLight * logLight);
	float count = 1;
	float2 q = float2(xy) + float2(motion.read(xy).xy);
	float reactivity = float(reactive.read(xy).x);
	if (!reset && reactivity < .999 && all(q > -1) && all(q < float2(size))) {
		float3 pos = giFilterPosition(xy, z, p);
		if (n.w == 1 && p.movers.y) pos -= giEntityTranslation(pos, p);
		float4 old = p.prevViewProj * float4(pos, 1);
		float2 f = fract(q);
		int2 first = int2(floor(q));
		float4 previous = 0;
		float2 prevMoments = 0;
		float total = 0;
		for (int i = 0; i < 4; i++) {
			int2 tap = first + int2(i & 1, i >> 1);
			if (any(tap < 0) || any(tap >= int2(size)) || old.w <= 0) continue;
			uint2 uv = uint2(tap);
			if (!giFilterAccept(oldSurface.read(uv).x, n, old.z / old.w)) continue;
			float w = ((i & 1) ? f.x : 1 - f.x) * ((i & 2) ? f.y : 1 - f.y);
			previous += w * float4(oldColor.read(uv));
			prevMoments += w * float2(oldMoments.read(uv).xy);
			total += w;
		}
		if (total > .01) {
			count = min(1 + previous.w, mix(32., 2., reactivity));
			estimate = mix(previous.rgb / total, estimate, 1 / count);
			m = mix(prevMoments / total, m, 1 / count);
		}
	}
	color.write(half4(half3(min(estimate, 60000.)), half(count)), xy);
	moments.write(half4(half2(m), 0, 0), xy);
	surface.write(uint4(giFilterSurface(n, z)), xy);
}
kernel void gi_filter_spatial(
    constant GiPixelParams &p [[buffer(0)]], constant uint &step [[buffer(1)]],
    texture2d<half, access::read> input [[texture(0)]], texture2d<half, access::read> history [[texture(1)]],
    texture2d<half, access::read> moments [[texture(2)]], texture2d<half, access::read> normals [[texture(3)]],
    texture2d<float, access::read> depths [[texture(4)]], texture2d<half, access::read> albedo [[texture(5)]],
    texture2d<half, access::write> result [[texture(6)]], uint2 xy [[thread_position_in_grid]]) {
	uint2 size = uint2(p.screen.zw);
	if (any(xy >= size)) return;
	float4 center = float4(input.read(xy));
	float count = float(history.read(xy).a);
	if (count < .5) {
		result.write(half4(0), xy);
		return;
	}
	// A new surface needs a larger support. Established histories already have
	// enough samples; this final pass only restores their primary material.
	if (step == 4 && count >= 12) {
		result.write(half4(half3(min(center.rgb * float3(albedo.read(xy).rgb), 60000.)), 1), xy);
		return;
	}
	float4 n = float4(normals.read(xy));
	float3 pos = giFilterPosition(xy, depths.read(xy).x, p);
	float2 m = float2(moments.read(xy).xy);
	float variance = max(m.y - m.x * m.x, 0.);
	// At disocclusions a single path cannot estimate variance. Reconstruct spatially
	// until enough temporal observations exist to distinguish noise from a shadow edge.
	float sigma = count < 4 ? 64. : .035 + 3 * sqrt(variance / count);
	float logCenter = giFilterLogLight(center.rgb);
	float3 sum = 4 * center.rgb;
	float weights = 4;
	for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
		if (!(x || y)) continue;
		int2 tap = int2(xy) + int2(x,y) * int(step);
		if (any(tap < 0) || any(tap >= int2(size))) continue;
		uint2 uv = uint2(tap);
		float4 other = float4(input.read(uv));
		float4 normal = float4(normals.read(uv));
		if (other.a < .5 || normal.w != n.w || dot(n.xyz, normal.xyz) < .94) continue;
		float3 neighbor = giFilterPosition(uv, depths.read(uv).x, p);
		float plane = abs(dot(neighbor - pos, n.xyz));
		if (plane >= .06) continue;
		float w = (x && y ? 1. : 2.) * (1 - smoothstep(.015, .06, plane));
		w *= exp2(-abs(giFilterLogLight(other.rgb) - logCenter) / sigma);
		sum += other.rgb * w;
		weights += w;
	}
	float3 radiance = sum / weights;
	if (step == 4) radiance *= float3(albedo.read(xy).rgb);
	result.write(half4(half3(min(radiance, 60000.)), 1), xy);
}
