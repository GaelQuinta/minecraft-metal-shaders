// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// mcopt.shade.ptgi.test.farRange: the handover from the near scene to the distant terrain.
// Under that switch the raster guides cover the near receivers up to the near cube's face and the distant ones from it on
// (terrain_own.metal, function constant 54), so no band of raster lighting is left between the two traces. This kernel then
// turns the remaining step between them into a ramp: on the near side, within band.x blocks of the face, a near receiver's
// daylight moves from its own trace to the distant trace's answer for the same surface, all the way at the face, where the
// distant receivers take over. The light of emitters the near trace connected to (the share above 1 in its alpha, under the
// compute filter) is kept as it is. It runs after gi_far_trace in the same encoder, over the trace grid, and only while the
// switch is on: off, it is neither compiled into a pipeline nor encoded.
struct GiFarBand { float4 band; }; // x: width in blocks
kernel void gi_far_band(primitive_acceleration_structure scene [[buffer(16)]], device const uint *data [[buffer(17)]],
                        constant GiFarParams &far [[buffer(18)]], constant GiPixelParams &p [[buffer(3)]],
                        constant GiFarBand &band [[buffer(19)]], texture2d<half> environment [[texture(22)]],
                        texture2d<half, access::read> material [[texture(0)]], texture2d<float, access::read> rasterDepth [[texture(1)]],
                        depth2d<float, access::read> depth [[texture(2)]], texture2d<half, access::read_write> radiance [[texture(3)]],
                        texture2d<half, access::read> normal [[texture(5)]], uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.zw))) return;
	half4 near = radiance.read(xy);
	half4 stored = normal.read(xy);
	// Terrain texels only: class 0, or a receiver the near trace moved within its footprint (negative codes).
	if (near.a < .5h || stored.w > 0) return;
	uint2 raster = min(uint2((float2(xy) + .5) * p.screen.xy / p.screen.zw), uint2(p.screen.xy) - 1);
	if (stored.w < 0) {
		int code = int(-stored.w) - 1;
		raster = uint2(clamp(int2(raster) + int2(code % 5, code / 5) - 2, int2(0), int2(p.screen.xy) - 1));
	}
	GiGuide guide = giUnpackGuide(material.read(raster).a);
	if (guide.far || guide.mirror || guide.entity || guide.plant || guide.coverage <= 0) return;
	float z = depth.read(raster);
	if (z <= 0 || abs(z - rasterDepth.read(raster).x) >= 1e-7) return;
	float3 position = giUnproject(float2(raster) + .5, z, p), local = position - p.grid.xyz;
	float3 edge = min(local, p.grid.w - local);
	float inside = min(edge.x, min(edge.y, edge.z));
	if (inside >= band.band.x) return;
	float3 at = position - far.origin.xyz, n = guide.normal, origin = at;
	uint metadata = 0;
	if (!giFarReceiver(at, n, far.info.x, reinterpret_cast<device const GiFarCell *>(data), origin, metadata)) return;
	GiPathBudget budget = giPathBudget(xy, p.control.z, p.control.x);
	uint pixel = xy.x + xy.y * uint(p.screen.z), samples = budget.count;
	uint rng = giHash(pixel ^ giHash(p.control.z + 0x51ed27u) * 0x9e3779b9u);
	float3 light = 0;
	for (uint i = 0; i < samples; i++) {
		float3 direction = giCosineSample(n, giScreenSample(xy, pixel ^ 0x2545f491u, budget.first + i));
		light += giFarIncoming(origin, direction, scene, data, far, p, rng, false, environment, nullptr, nullptr, environment); // p.settings.w = 0: daylight only
	}
	light *= giDenoisingAlbedo(float3(material.read(raster).rgb), p.settings) / float(samples);
	// The near texel's own split: alpha 1 + the share of its light that is not daylight (compute filter), else 1.
	float share = saturate(float(near.a) - 1.), t = 1. - saturate(inside / band.band.x);
	float3 own = float3(near.rgb);
	radiance.write(half4(half3(giStoredRadiance(own * share + mix(own * (1. - share), light, t))), near.a), xy);
}
