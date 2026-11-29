// Copyright 2026 mcopt-shade contributors. Apache-2.0.
struct GiFullscreen {
	float4 position [[position]];
};
vertex GiFullscreen gi_pixel_vs(uint id [[vertex_id]]) {
	GiFullscreen o;
	o.position = float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
	return o;
}
// Geometry-aware upsampling interpolates irradiance, then applies the full-resolution material.
// Rejecting different planes/normals keeps coloured light from crossing silhouette edges.
static float3 giUnproject(float2 pixel, float depth, constant GiPixelParams &p) {
	float4 h = p.invViewProj * float4(pixel / p.screen.xy * 2 - 1, depth, 1);
	return h.xyz / max(abs(h.w), 1e-8) * sign(h.w);
}
// Self-emission is a full-resolution material property, independent of normal
// shading, AO, bounce strength, light sampling, and neural reconstruction. The
// raster guide carries the unlit/lit albedo ratio; material retains RGB fog and
// wet-film transmission. Normalizing by the face's mean texture preserves its
// detail. Visible brightness has its own calibration; ray hits retain physical
// estimator consistency with the light-directed surface samples.
static float3 giPrimaryEmission(float3 position, float3 normal, float3 material, float unlitRatio,
                                GiGrid cells, constant GiPixelParams &p, thread bool &fluid) {
	float3 local = position - p.grid.xyz;
	int side = int(p.grid.w);
	int3 solid = int3(floor(local - normal * .03)), air = int3(floor(local + normal * .03));
	if (any(solid < 0) || any(solid >= side) || any(air < 0) || any(air >= side))
		return 0;
	device const GiCell &cell = cells[giIndex(uint3(solid), side)];
	fluid = cell.albedo.w == 4;
	if (cell.albedo.w != 1 || cell.emission.w == 2 || !any(cell.emission.rgb > 0))
		return 0;
	float neighbor = cells[giIndex(uint3(air), side)].albedo.w;
	if (neighbor != 0 && neighbor != 2)
		return 0;
	return material * unlitRatio / max(giMaterial(cell, normal), .01) * (cell.emission.rgb * GI_VISIBLE_POWER);
}
constant bool giStoreWaterLight [[function_constant(7)]];
struct GiComposed {
	float4 scene [[color(0)]];
	float4 waterLight [[color(1), function_constant(giStoreWaterLight)]];
};
static GiComposed giComposeResult(float4 scene, float3 transported) {
	GiComposed result;
	result.scene = scene;
	if (giStoreWaterLight) result.waterLight = float4(min(max(transported, 0.0), max(scene.rgb, 0.0)), 0);
	return result;
}
fragment GiComposed gi_pixel_compose(GiFullscreen in [[stage_in]], constant GiPixelParams &p [[buffer(0)]],
                                 constant float *gpu [[buffer(1)]], device const uint *cellStorage [[buffer(2)]],
                                 device const GiFarCell *farCells [[buffer(3)]], constant GiFarParams &far [[buffer(4)]],
                                 float4 baseColor [[color(0)]], texture2d<half, access::read> filtered [[texture(1)]],
                                 texture2d<half, access::read> raw [[texture(2)]],
                                 texture2d<half, access::read> material [[texture(3)]],
                                 texture2d<half, access::read> replaced [[texture(4)]],
                                 texture2d<float, access::read> rasterDepth [[texture(5)]],
                                 depth2d<float, access::read> depth [[texture(6)]],
                                 texture2d<half, access::read> guideNormal [[texture(7)]],
                                 texture2d<float, access::read> guideDepth [[texture(8)]],
                                 texture2d<half, access::read> guideAlbedo [[texture(9)]]) {
	GiGrid cells = giGrid(cellStorage);
	uint2 xy = uint2(in.position.xy);
	float3 color = baseColor.rgb;
	half4 mat = material.read(xy);
	GiGuide guide = giUnpackGuide(mat.a);
	float z = depth.read(xy);
	float3 irradiance = 0, emission = 0;
	float total = 0;
	if (guide.coverage > 0 && z > 0 && abs(rasterDepth.read(xy).x - z) < 1e-7) {
		if (guide.mirror) {
			half4 reflection = replaced.read(xy);
			float weight = guide.coverage * float(reflection.a);
			if (p.settings.y == 2) return giComposeResult(float4(mix(float3(.45,.02,.01),float3(.02,.7,.07),weight), 1), 0);
			if (p.settings.y == 1 || p.settings.y == 3) return giComposeResult(float4(max(float3(reflection.rgb)*weight, 0.0), 1), float3(mat.rgb)*weight);
			return giComposeResult(float4(clamp(color + float3(reflection.rgb)*weight, 0.0, 60000.0), baseColor.a), float3(mat.rgb)*weight);
		}
		float3 position = giUnproject(float2(xy) + .5, z, p);
		if (guide.entity || guide.plant)
			guide.coverage = float(replaced.read(xy).a);
		if (guide.far) {
            float3 at=position-far.origin.xyz, origin=at;
            uint metadata=0;
            guide.coverage *= far.info.x && giFarReceiver(at,guide.normal,far.info.x,farCells,origin,metadata) ? giFarEdgeWeight(metadata) : 0;
        }
		if (p.settings.y == 0 && !guide.plant && !guide.foliage && !guide.entity && !guide.far) {
			bool fluid = false;
			emission = giPrimaryEmission(position, guide.normal, float3(mat.rgb), float(replaced.read(xy).a), cells, p, fluid) * gpu[44];
			// Keep animated primary lava, including on the edge of a traced wall.
			if (fluid) return giComposeResult(baseColor, 0);
		}
		float2 q = (float2(xy) + .5) * p.screen.zw / p.screen.xy - .5, f = fract(q);
		int2 first = int2(floor(q));
		// Thin rails and grates can fall between all four primary taps. Search
		// the next ring only after the ordinary bilinear footprint fails.
		constexpr int2 ring[] = {int2(-1,-1), int2(0,-1), int2(1,-1), int2(2,-1),
			int2(-1,0), int2(2,0), int2(-1,1), int2(2,1),
			int2(-1,2), int2(0,2), int2(1,2), int2(2,2)};
		for (int i = 0; i < 16; i++) {
			if (i == 4 && (total > 1e-6 || guide.entity || guide.far || all(p.screen.xy == p.screen.zw)))
				break;
			int2 c = first + (i < 4 ? int2(i & 1, i >> 1) : ring[i - 4]);
			if (any(c < 0) || any(c >= int2(p.screen.zw)))
				continue;
			uint2 uv = uint2(c);
			float4 sample = float4(raw.read(uv));
			if (sample.a < .5)
				continue;
			half4 normalSample = guideNormal.read(uv);
			if (normalSample.w != (guide.plant	  ? 3.h
								   : guide.far	  ? 2.h
								   : guide.entity ? 1.h
												  : 0.h) ||
				dot(float3(normalSample.xyz), guide.normal) < .95)
				continue;
			float2 src = floor((float2(uv) + .5) * p.screen.xy / p.screen.zw) + .5;
			float3 neighbor = giUnproject(src, guideDepth.read(uv).x, p);
			if (abs(dot(neighbor - position, guide.normal)) > .04)
				continue;
			float weight;
			if (i < 4) {
				weight = ((i & 1) ? f.x : 1 - f.x) * ((i & 2) ? f.y : 1 - f.y);
			} else {
				if (giUnpackGuide(material.read(uint2(src)).a).foliage != guide.foliage)
					continue;
				// Crossing a block boundary also requires a matching visible
				// surface midway. This keeps disconnected coplanar geometry apart.
				float3 inset = p.grid.xyz + guide.normal * .002;
				if (any(floor(position - inset) != floor(neighbor - inset))) {
					uint2 mid = uint2((float2(xy) + .5 + src) * .5);
					GiGuide bridge = giUnpackGuide(material.read(mid).a);
					float midDepth = depth.read(mid);
					if (bridge.coverage <= 0 || bridge.entity || bridge.mirror || bridge.far ||
						bridge.plant != guide.plant || bridge.foliage != guide.foliage ||
						dot(bridge.normal, guide.normal) < .95 || abs(rasterDepth.read(mid).x - midDepth) >= 1e-7 ||
						abs(dot(giUnproject(float2(mid) + .5, midDepth, p) - position, guide.normal)) > .04)
						continue;
				}
				float2 delta = float2(c) - q;
				weight = 1.0 / (1.0 + dot(delta, delta));
			}
			float3 albedo = float3(guideAlbedo.read(uv).rgb);
			float3 value = p.settings.y == 3 ? sample.rgb : float3(filtered.read(uv).rgb);
			irradiance += max(value, 0.0) / max(albedo, .01) * weight;
			total += weight;
		}
	}
	float weight = total > 1e-6 ? guide.coverage : 0;
	float3 light = irradiance / max(total, 1e-6) * float3(mat.rgb) * gpu[44];
	if (p.settings.y == 1 || p.settings.y == 3)
		return giComposeResult(float4(clamp(light * weight, 0.0, 60000.0), 1), light * weight);
	if (p.settings.y == 2)
		return giComposeResult(float4(mix(float3(.45, .02, .01), float3(.02, .7, .07), weight), 1), 0);
	float3 transported = (emission + light) * weight;
	return giComposeResult(float4(clamp(color + transported - float3(replaced.read(xy).rgb) * weight, 0.0, 60000.0), baseColor.a), transported);
}
