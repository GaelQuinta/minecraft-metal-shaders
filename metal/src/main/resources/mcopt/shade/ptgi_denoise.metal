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
	// Positive reverse-Z depth leaves its half sign bit available as a validity
	// bit. The class occupies two independent bits, including crossed plants (3).
	return (uint(as_type<ushort>(half(depth))) & 0x7fffu) | 0x8000u | (code.x << 16) | (code.y << 23) |
		   (uint(n.w) << 30);
}
static bool giFilterAccept(uint history, float4 n, float z) {
	if (!(history & 0x8000u) || (history >> 30) != uint(n.w))
		return false;
	float storedZ = float(as_type<half>(ushort(history & 0x7fffu)));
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
    constant GiPixelParams &p [[buffer(0)]], constant uint &reset [[buffer(1)]], constant float2 &jitterMotion [[buffer(2)]],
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
	float4 material = float4(albedo.read(xy));
	float3 estimate = giIncidentLight(sample.rgb, material.rgb);
	float3 historyColor = 0;
	float historySecond = 0;
	float luminance = dot(estimate, float3(.2126, .7152, .0722));
	float second = luminance * luminance;
	float count = 1;
	float3 position = giFilterPosition(xy, z, p);
	float2 velocity = float2(motion.read(xy).xy);
	float2 displacement = abs(velocity - jitterMotion);
	float travel = max(displacement.x, displacement.y);
	// Successive jittered samples of a stationary texel belong to the same
	// footprint. Repeated bilinear reprojection would diffuse its lighting edges.
	float stationary = 1 - smoothstep(.025, .25, travel);
	// Velocity is stored in RG16F. At this tolerance a full 80-frame
	// history can move less than 0.02 trace texels.
	bool singleTap = travel < 1. / 4096.;
	float2 q = singleTap ? float2(xy) : float2(xy) + velocity - stationary * jitterMotion;
	float reactivity = float(reactive.read(xy).x);
	if (!reset && reactivity < .999 && all(q > -1) && all(q < float2(size))) {
		float3 pos = position;
		if (n.w == 1 && p.movers.y) pos -= giEntityTranslation(pos, p);
		float4 old = p.prevViewProj * float4(pos, 1);
		float2 f = fract(q);
		int2 first = int2(floor(q));
		float4 previous = 0;
		float previousSecond = 0;
		float total = 0;
		for (int i = 0; i < (singleTap ? 1 : 4); i++) {
			int2 tap = first + int2(i & 1, i >> 1);
			if (any(tap < 0) || any(tap >= int2(size)) || old.w <= 0) continue;
			uint2 uv = uint2(tap);
			if (!giFilterAccept(oldSurface.read(uv).x, n, old.z / old.w)) continue;
			float w = ((i & 1) ? f.x : 1 - f.x) * ((i & 2) ? f.y : 1 - f.y);
			previous += w * float4(oldColor.read(uv));
			previousSecond += w * ((exp2(float(oldMoments.read(uv).x)) - 1) / 256);
			total += w;
		}
		if (total > .01) {
			// Let stationary receivers integrate longer. A source fading nearby needs
			// fresh rays sooner than an equally bright source moving with the camera.
			float historyLimit = mix(80., 32., smoothstep(.03, .5, travel));
			float powerChange = saturate(1 - material.a);
			float powerLimit = 1. / clamp(2. * sqrt(powerChange), 1. / 80., 1.);
			count = min(1 + previous.w, min(mix(historyLimit, 2., reactivity), powerLimit));
			historyColor = previous.rgb / total;
			historySecond = previousSecond / total;
		}
	}
	// During the first eight samples, seed the estimate and its variance with
	// fresh rays from the same physical surface. Albedo stays at raster resolution.
	if (count <= 8.) {
		float3 sum = 4 * estimate;
		float sumSecond = 4 * second;
		float weight = 4;
		for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
			if (!(x || y)) continue;
			int2 tap = int2(xy) + int2(x, y);
			if (any(tap < 0) || any(tap >= int2(size))) continue;
			uint2 uv = uint2(tap);
			float4 neighbor = float4(raw.read(uv));
			float4 normal = float4(normals.read(uv));
			if (neighbor.a < .5 || normal.w != n.w || dot(n.xyz, normal.xyz) < .94) continue;
			float3 delta = giFilterPosition(uv, depths.read(uv).x, p) - position;
			float plane = max(abs(dot(delta, normal.xyz)), abs(dot(delta, n.xyz)));
			float w = (x && y ? 1. : 2.) * (1 - smoothstep(.015, .06, plane));
			float3 irradiance = giIncidentLight(neighbor.rgb, float3(albedo.read(uv).rgb));
			float luma = dot(irradiance, float3(.2126, .7152, .0722));
			sum += w * irradiance;
			sumSecond += w * luma * luma;
			weight += w;
		}
		estimate = sum / weight;
		second = sumSecond / weight;
	}
	estimate = mix(historyColor, estimate, 1 / count);
	second = mix(historySecond, second, 1 / count);
	color.write(half4(half3(min(estimate, 60000.)), half(count)), xy);
	// The linear second moment measures intermittent bright paths. Its logarithmic
	// storage fits the full half-float radiance range without squaring into infinity.
	float mean = dot(estimate, float3(.2126, .7152, .0722));
	float error = sqrt(max(second - mean*mean, 0.) / max(1., count-1));
	float sigma = count < 4 ? 64. : .035 + 8. * log2(1 + 16*error/(1 + 16*mean));
	moments.write(half4(half(log2(1 + 256*second)), half(sigma), 0, 0), xy);
	surface.write(uint4(giFilterSurface(n, z), as_type<uint>(dot(n.xyz, position)), 0, 0), xy);
}
// Terrain and model surfaces have different geometric tests. Specialize the traversal
// so a block face can reject its neighbor from the packed guide before fetching color.
template <bool Terrain>
static float3 giFilterGather(
    uint2 xy, uint2 size, uint step, uint2 packed, float4 n, float3 pos, float sigma, float4 center,
    constant GiPixelParams &p, texture2d<half, access::read> input, texture2d<uint, access::read> guides,
    texture2d<half, access::read> moments, texture2d<half, access::read> normals, texture2d<float, access::read> depths) {
	float logCenter = giFilterLogLight(center.rgb);
	float3 centerChroma = center.rgb / (.0625 + max3(center.r, center.g, center.b));
	float3 radiance = center.rgb;
	for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
		if (!(x || y)) continue;
		int2 tap = int2(xy) + int2(x,y) * int(step);
		if (any(tap < 0) || any(tap >= int2(size))) continue;
		uint2 uv = uint2(tap);
		float4 other = 0;
		float plane;
		if (Terrain) {
			uint2 g = guides.read(uv).xy;
			// The temporal pass sets this bit together with a valid color. Each spatial pass preserves validity.
			if (!(g.x & 0x8000u) || (g.x >> 16) != (packed.x >> 16)) continue;
			plane = abs(as_type<float>(g.y) - as_type<float>(packed.y));
		} else {
			other = float4(input.read(uv));
			if (other.a < .5) continue;
			float4 normal = float4(normals.read(uv));
			if (normal.w != n.w || dot(n.xyz, normal.xyz) < .94) continue;
			float3 delta = giFilterPosition(uv, depths.read(uv).x, p) - pos;
			plane = max(abs(dot(delta, n.xyz)), abs(dot(delta, normal.xyz)));
		}
		if (plane >= .06) continue;
		if (Terrain) other = float4(input.read(uv));
		float w = (x && y ? 1. : 2.) * (1 - smoothstep(.015, .06, plane));
		// Use the same conductance in both directions. A dark pixel with no
		// observed bright paths must still receive energy from its bright neighbor.
		float otherSigma = step == 1 ? float(moments.read(uv).y) : other.a - 1;
		// Differently colored lights can have the same luminance. The offset
		// suppresses hue differences in dark, noisy irradiance estimates.
		float3 chroma = other.rgb / (.0625 + max3(other.r, other.g, other.b));
		float3 difference = abs(chroma - centerChroma);
		float edge = max(abs(giFilterLogLight(other.rgb) - logCenter), 2. * max3(difference.r, difference.g, difference.b));
		w *= exp2(-edge / max(sigma, otherSigma));
		radiance += (other.rgb - center.rgb) * (w / 16);
	}
	return radiance;
}
kernel void gi_filter_spatial(
    constant GiPixelParams &p [[buffer(0)]], constant uint &step [[buffer(1)]],
    texture2d<half, access::read> input [[texture(0)]], texture2d<uint, access::read> guides [[texture(1)]],
    texture2d<half, access::read> moments [[texture(2)]], texture2d<half, access::read> normals [[texture(3)]],
    texture2d<float, access::read> depths [[texture(4)]], texture2d<half, access::read> albedo [[texture(5)]],
    texture2d<half, access::write> result [[texture(6)]], uint2 xy [[thread_position_in_grid]]) {
	uint2 size = uint2(p.screen.zw);
	if (any(xy >= size)) return;
	float4 center = float4(input.read(xy));
	if (center.a < .5) {
		result.write(half4(0), xy);
		return;
	}
	uint2 packed = guides.read(xy).xy;
	// Near and distant block faces have axis-aligned normals. Their plane
	// separation is the difference of their cached world-space coordinates.
	bool terrain = (packed.x & (1u << 30)) == 0;
	float4 n = 0;
	float3 pos = 0;
	if (!terrain) {
		n = float4(normals.read(xy));
		pos = giFilterPosition(xy, depths.read(xy).x, p);
	}
	float sigma = step == 1 ? float(moments.read(xy).y) : center.a - 1;
	float3 radiance = terrain
	    ? giFilterGather<true>(xy, size, step, packed, n, pos, sigma, center, p, input, guides, moments, normals, depths)
	    : giFilterGather<false>(xy, size, step, packed, n, pos, sigma, center, p, input, guides, moments, normals, depths);
	if (step == 4) radiance *= float3(albedo.read(xy).rgb);
	result.write(half4(half3(clamp(radiance, 0., 60000.)), step == 4 ? 1 : half(1 + sigma)), xy);
}
