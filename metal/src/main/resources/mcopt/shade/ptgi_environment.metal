// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Map the upper hemisphere bijectively onto a square. The inner path loop needs
// only a reciprocal and one filtered fetch. The atmosphere and clouds keep their
// native projections and are resampled once for the whole frame.
static float2 giEnvironmentUv(float3 d) {
	float2 h = d.xz / max(abs(d.x) + d.y + abs(d.z), 1e-8);
	return .5 + .5 * float2(h.x + h.y, h.x - h.y);
}
static float4 giEnvironmentDirection(float2 uv) {
	float2 h = float2(uv.x + uv.y - 1, uv.x - uv.y);
	float3 v = float3(h.x, 1 - abs(h.x) - abs(h.y), h.y);
	float inv = rsqrt(dot(v, v));
	return float4(v * inv, inv * inv * inv);
}
static float3 giEnvironmentLight(float3 sky, float3 d, bool directional, texture2d<half> environment, bool end = false) {
	// Isotropic plus first and second angular moments. Its cosine convolution on
	// up, horizontal and down faces gives the End's 1.0 / 0.8 / 0.55 irradiance.
	if (end) return sky*(.825 + .3375*d.y - .1*d.y*d.y);
	if (!directional) return giSkyRadiance(sky, d.y);
	constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
	return float3(environment.sample(linearSampler, giEnvironmentUv(d), level(0)).rgb);
}
// Normalize the clear LUT so an unobstructed, upward-facing diffuse receiver
// retains the renderer's calibrated sky irradiance. Clouds then scatter and
// extinguish that light by direction. A small opening sees its own sky color.
kernel void gi_prepare_environment(texture2d<half> atmosphere [[texture(0)]], texture2d<half> cloudDome [[texture(1)]],
                                   texture2d<half,access::write> environment [[texture(2)]],
                                   constant float4 &target [[buffer(0)]], constant float4 &settings [[buffer(1)]],
                                   uint lane [[thread_index_in_threadgroup]]) {
	threadgroup half3 sampleColor[1024];
	threadgroup float4 reduction[128];
	constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
	constexpr sampler domeSampler(filter::linear, s_address::repeat, t_address::clamp_to_edge);
	float2 axis = dot(settings.xy,settings.xy) > 1e-6 ? normalize(settings.xy) : float2(1,0);
	float2 lutSize = float2(atmosphere.get_width(), atmosphere.get_height());
	float4 sum = 0;
	for (uint i=lane; i<1024; i+=128) {
		uint2 xy = uint2(i & 31u, i >> 5);
		float2 uv = (float2(xy) + .5) / 32.0;
		float2 h = float2(uv.x+uv.y-1, uv.x-uv.y);
		float3 v = float3(h.x, 1-abs(h.x)-abs(h.y), h.y);
		float inv = rsqrt(dot(v,v));
		float3 d = v * inv;
		float cosPhi = dot(d.xz,d.xz)>1e-8 ? dot(normalize(d.xz),axis) : 1.0;
		float2 projection = sqrt(saturate(float2(.5-.5*cosPhi,d.y)));
		float3 clear = float3(atmosphere.sample(linearSampler,(projection*(lutSize-1)+.5)/lutSize,level(0)).rgb);
		// Solid angle per octahedral texel is proportional to |v|^{-3}.
		float w = d.y * inv * inv * inv;
		sum += float4(clear*w,w);
		float3 color = clear;
		if (settings.z > 0) {
			// Each diffuse environment texel covers many rays of the 256 × 128 cloud dome.
			// Integrate the cloud contribution over solid angle and retain the calibrated
			// clear-atmosphere response when these samples contain transparent sky.
			float4 cloudIntegral = 0;
			float area = 0;
			for (uint k = 0; k < 9; k++) {
				float2 offset = (float2(k % 3u, k / 3u) - 1.) / (3. * 32.);
				float4 ray = giEnvironmentDirection(uv + offset);
				float2 domeUv = float2(atan2(ray.z, ray.x) * .159154943, sqrt(saturate(ray.y)));
				float4 clouds = float4(cloudDome.sample(domeSampler, domeUv, level(0)));
				cloudIntegral += ray.w * mix(float4(0., 0., 0., 1.), clouds, smoothstep(0., .02, ray.y));
				area += ray.w;
			}
			float4 clouds = cloudIntegral / area;
			color = clouds.rgb + clouds.a * clear;
		}
		sampleColor[i] = half3(min(color,60000.0));
	}
	reduction[lane] = sum;
	threadgroup_barrier(mem_flags::mem_threadgroup);
	for (uint stride=64; stride>0; stride>>=1) {
		if (lane<stride) reduction[lane] += reduction[lane+stride];
		threadgroup_barrier(mem_flags::mem_threadgroup);
	}
	float3 mean = reduction[0].rgb / max(reduction[0].w,1e-8);
	float3 gain = target.rgb / max(mean,1e-6);
	for (uint i=lane; i<1024; i+=128) {
		float3 light = select(target.rgb, float3(sampleColor[i])*gain, mean>1e-6);
		environment.write(half4(half3(clamp(light,0.0,60000.0)),1),uint2(i&31u,i>>5));
	}
}
