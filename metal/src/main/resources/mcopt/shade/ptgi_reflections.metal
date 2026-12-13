// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Full-resolution first specular hit on opt-in polished labPBR conductors. The original
// material guide doubles as the Fresnel factor and the replaced guide holds the raster
// environment. A miss keeps that environment, including the upstream sky and clouds.
static float3 giMirrorEmission(device const GiCell &cell, float3 localHit, float3 normal, float3 material,
                               thread const GiLightSampler &sampler) {
	if (!any(cell.emission.rgb > 0)) return 0;
	if (cell.emission.w == 2) return giAuthoredPower(cell,localHit,normal,sampler) * (GI_PI*GI_SURFACE_POWER);
	// A built-in emission mask (mcopt.shade.ptgi.test.materials): its glowing texels, in the uniform glow's visible units.
	if (GI_MATERIALS && cell.emission.w == 3) return giAuthoredPower(cell,localHit,normal,sampler) * GI_VISIBLE_POWER;
	if (cell.albedo.w == 4) return cell.emission.rgb * (GI_PI*GI_SURFACE_POWER);
	return material / max(giMaterial(cell,normal), .01) * cell.emission.rgb * GI_VISIBLE_POWER;
}
constant bool GI_REFLECTED_HISTORY [[function_constant(4)]];
// Identify the first reflected physical surface, its mirror plane and any modeled light visibility.
static uint giMirrorSurface(uint3 world, float3 normal, float3 mirrorNormal, int3 worldOrigin, float3 mirrorLocal,
                            bool actor, float3 localHit, uint draw, uint primitive, uint shadingGuide) {
	uint axis = abs(mirrorNormal.x) > .5 ? 0 : abs(mirrorNormal.y) > .5 ? 1 : 2;
	uint plane = uint(worldOrigin[axis]) * 8u + uint(int(round(mirrorLocal[axis] * 8)));
	uint3 q = uint3(round((normal * .5 + .5) * 63));
	uint3 surface = world;
	if (!actor) {
		// Surface colour and emission are evaluated separately at each visible hit.
		// Adjacent diffuse faces can share irradiance only at matching plane depth.
		uint orientation = abs(normal.x) > .5 ? 0 : abs(normal.y) > .5 ? 1 : 2;
		surface >>= 2u;
		surface[orientation] = uint(worldOrigin[orientation]) * 32u + uint(int(round(localHit[orientation] * 32)));
	}
	uint seed = giHash(surface.x ^ giHash(surface.y ^ giHash(surface.z))) ^ giHash(plane ^ (axis << 28u)) ^
	            giHash(q.x | (q.y << 6u) | (q.z << 12u));
	if (actor) {
		uint3 fine = uint3(floor(fract(localHit) * 8));
		seed ^= giHash(draw ^ giHash(primitive) ^ (fine.x | (fine.y << 3u) | (fine.z << 6u)) ^ 0x5d8c4d09u);
	}
	return seed ^ giHash(shadingGuide);
}
// Only physically matching samples in the requested frame may contribute to the interpolation.
static float4 giReadMirrorIrradiance(uint key, float2 texel, uint2 dimensions, uint epoch,
                                     texture2d<half, access::read> colors, texture2d<uint, access::read> keys) {
	int2 start = int2(floor(texel));
	float2 fraction = fract(texel);
	float4 sum = 0;
	float weights = 0;
	for (int i = 0; i < 4; i++) {
		int2 offset = int2(i & 1, i >> 1), at = start + offset;
		float weight = (offset.x ? fraction.x : 1 - fraction.x) * (offset.y ? fraction.y : 1 - fraction.y);
		if (weight == 0 || any(at < 0) || any(at >= int2(dimensions)) || keys.read(uint2(at)).r != (key ^ epoch))
			continue;
		float4 sample = float4(colors.read(uint2(at)));
		if (!all(isfinite(sample)) || sample.a < 1)
			continue;
		sum += sample * weight;
		weights += weight;
	}
	return weights >= .05 ? sum / weights : float4(0);
}
struct GiMirrorDispatch {
	uint2 extent;
	uint epoch, stride, valid, fill;
	uint editCap; // after a publication that edits the scene, the most frames of history kept (0: no cap)
	uint unused;
};
kernel void gi_pixel_mirror(
    GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]],
    device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    device const GiLight *lights [[buffer(4)]], constant float *gpu [[buffer(5)]],
    constant uint4 &lightCounts [[buffer(6)]], device const GiGeometry *geometry [[buffer(8)]],
    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
    device const GiLightBin *bins [[buffer(12)]], device const GiLightReference *references [[buffer(13)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], constant int4 &worldOrigin [[buffer(15)]],
    constant uint *movingStorage [[buffer(19)]], device const uint *mirrorLights [[buffer(23)]],
    device const GiActorArgs &actors [[buffer(21)]],
    texture2d<half> skyEnvironment [[texture(22)]], texture2d<half, access::read_write> material [[texture(0)]],
    texture2d<float, access::read> rasterDepth [[texture(1)]], depth2d<float, access::read> depth [[texture(2)]],
    texture2d<half, access::read_write> replaced [[texture(3)]],
    constant GiMirrorDispatch &history [[buffer(22), function_constant(GI_REFLECTED_HISTORY)]],
    texture2d<half, access::read> previousIrradiance [[texture(23), function_constant(GI_REFLECTED_HISTORY)]],
    texture2d<uint, access::read> previousKeys [[texture(24), function_constant(GI_REFLECTED_HISTORY)]],
    texture2d<half, access::write> nextIrradiance [[texture(25), function_constant(GI_REFLECTED_HISTORY)]],
    texture2d<uint, access::write> nextKeys [[texture(26), function_constant(GI_REFLECTED_HISTORY)]],
    constant ShadeLook &cloudLook [[buffer(20), function_constant(GI_LOOK_CLOUD_SUN)]],
    texture2d<half> cloudShadow [[texture(27), function_constant(GI_LOOK_CLOUD_SUN)]],
    constant GiCacheArgs &cache [[buffer(26), function_constant(GI_CACHE_READ)]],
    uint2 index [[thread_position_in_grid]]) {
	bool fill = GI_REFLECTED_HISTORY && history.fill;
	uint stride = GI_REFLECTED_HISTORY ? history.stride : 1u;
	uint2 xy = GI_REFLECTED_HISTORY && !fill ? stride * index : index;
	if (any(xy >= uint2(p.screen.xy)) || (fill && all((xy & (stride - 1u)) == uint2(0))))
		return;
	half4 receiver = material.read(xy);
	GiGuide guide = giUnpackGuide(receiver.a);
	if (!guide.mirror) return;
	half4 original = replaced.read(xy);
	// A hit still needs the raster environment. Write this read/write texel once per path.
	float z = depth.read(xy);
	if (z <= 0 || abs(rasterDepth.read(xy).x - z) >= 1e-7) {
		replaced.write(half4(0), xy);
		return;
	}
	float2 pixel = float2(xy) + .5;
	float3 position = giUnproject(pixel, z, p);
	float3 origin = position - p.grid.xyz + .003*guide.normal;
	uint n = uint(p.grid.w);
	if (any(origin < 0) || any(origin >= float(n))) {
		replaced.write(half4(0), xy);
		return;
	}
	float3 shadingNormal = original.a == 0 ? guide.normal : giUnpackGuide(original.a).normal;
	float3 incident = normalize(position - giUnproject(pixel, 1.0, p));
	float3 direction = reflect(incident, shadingNormal);
	uint shadingGuide = as_type<ushort>(original.a);
	if (dot(direction, guide.normal) <= 0) {
		shadingNormal = guide.normal;
		shadingGuide = 0;
		direction = reflect(incident, shadingNormal);
	}

	GiGrid cells = giGrid(cellStorage);
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	ray path(origin,direction,.001,max(100.0,p.grid.w*1.75));
	auto hit = trace.intersect(path,scene,alpha);
	if (hit.type == intersection_type::none) {
		replaced.write(half4(0), xy);
		return;
	}
	float3 hitPosition = origin + hit.distance*direction;
	float3 normal, albedo, radiance = 0;
	uint conductor=0;
	uint3 block = uint3(clamp(int3(floor(hitPosition)),int3(0),int3(n-1)));
	GiLightSampler sampler{lights,bins,references,lightCounts,details,texels,
		p.moving.w > 0 ? reinterpret_cast<constant ShadeDynLights *>(movingStorage) : nullptr, skyEnvironment, nullptr, &actors, mirrorLights,nullptr,nullptr};
	if (GI_LOOK_CLOUD_SUN) { sampler.clouds = cloudShadow; sampler.look = &cloudLook; }
	bool actor = giActorSurface(actors, hit.instance_id, hit.geometry_id, hit.primitive_id,
	                            hit.triangle_barycentric_coord, direction, normal, albedo);
	if (!actor) {
		float3 faceNormal;
		uint model = 0;
		float2 plantUV = 1e10;
		uint index = giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, n, faceNormal,
							   &model, hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
		device const GiCell &cell = cells[index];
		if (cell.albedo.w <= 0 || (dot(faceNormal, -direction) <= 0 && cell.albedo.w != 3 && !model)) {
			replaced.write(half4(0), xy);
			return;
		}
		normal = dot(faceNormal,-direction) <= 0 ? -faceNormal : faceNormal;
		block = uint3(index % n,(index/n) % n,index/(n*n));
		albedo = giTexturedMaterial(cell, faceNormal, hitPosition - float3(block), details, texels,
									GI_HAS_CONDUCTORS ? &conductor : nullptr, model, plantUV);
		radiance = giMirrorEmission(cell,hitPosition-float3(block),faceNormal,albedo,sampler);
	}
	GiScatter scatter=giMaterialScatter(albedo,-direction,conductor,p.conductor.x);
	float3 base=scatter.strength>0 ? float3(1) : albedo;
	float3 sampleOrigin = hitPosition + .003*normal;
	float cosine = max(0.0,dot(normal,p.lightDir.xyz));
	if (cosine > 0 && any(p.sun.rgb > 0)) {
		GiIntersector shadow;
		shadow.assume_geometry_type(geometry_type::triangle);
		shadow.accept_any_intersection(true);
		if (shadow.intersect(ray(sampleOrigin, p.lightDir.xyz, .001, path.max_distance), scene, alpha).type ==
			intersection_type::none) {
			float unused;
			float3 response = giScatterResponse(sampleOrigin, normal, p.lightDir.xyz, GiPortalGuide{}, scatter, unused);
			radiance += base * response * p.sun.rgb * giLookCloudSun(sampleOrigin, p, sampler) * cosine *
						giExteriorVisibility(sampleOrigin, p.lightDir.xyz, cells, n) *
						giTransmission(sampleOrigin, p.lightDir.xyz, path.max_distance, cells, n, absorbers);
		}
	}
	if (any(base > 0)) {
		// Glossy secondary conductor transport depends on view direction. Its current
		// radiance cannot share the diffuse history as the reflected eye moves.
		bool reconstructHit = GI_REFLECTED_HISTORY && scatter.strength == 0;
		uint3 world = uint3(worldOrigin.xyz) + block;
		uint seed = giHash(world.x ^ giHash(world.y) ^ giHash(world.z));
		// A cold or unfiltered reflection uses fixed world-space samples. History can
		// combine independent observations from neighboring rays on the same surface.
		bool progressive = reconstructHit && !fill;
		if (progressive)
			seed = giHash(seed ^ giHash(xy.x ^ giHash(xy.y)));
		uint rng = progressive ? giHash(seed ^ giHash(p.control.z)) : seed;
		uint samples = clamp((p.control.x & 15u)*2u+(((p.control.x>>8u)&3u)+1u)/2u,2u,8u);
		float3 diffuse = 0;
		uint actorShadow = 0;
		float reactivity = 0;
		uint surface = 0, key = 0;
		float4 local = 0;
		bool movingHere = false;
		if (reconstructHit) {
			surface = giMirrorSurface(world, normal, guide.normal, worldOrigin.xyz, position - p.grid.xyz, actor,
			                          hitPosition, hit.geometry_id, hit.primitive_id, shadingGuide);
			key = giHash(surface) | 1u;
			movingHere =
			    fill && sampler.moving && any(shadeDlMask(*sampler.moving, sampleOrigin + p.grid.xyz) != uint2(0));
			if (fill && !movingHere) {
				// The sparse pass has already traced and integrated the current anchor
				// points. Interpolate only over the same surface in the same frame.
				local = giReadMirrorIrradiance(key, float2(xy) / float(stride), history.extent, history.epoch,
				                               previousIrradiance, previousKeys);
			}
		}
		// The light cache (ptgi_cache.metal, function constant 76): a diffuse terrain hit takes its settled light per unit albedo
		// in place of its own paths, unless moving lights are in the frame (the cache leaves them out); the history keeps it.
		float3 cached;
		bool fromCache = GI_CACHE_READ && local.a < 1 && !actor && scatter.strength == 0 && !sampler.moving &&
		                 giCacheGather(cache, hitPosition, normal, cached);
		if (local.a >= 1)
			diffuse = local.rgb;
		else {
			if (reconstructHit)
				samples = clamp((p.control.x & 15u) + (((p.control.x >> 8u) & 3u) >= 2u ? 1u : 0u), 1u, 8u);
			uint sampleBase = progressive ? p.control.z * samples : 0;
			// (the cache's light takes the samples' place; the history below keeps it as it would keep them)
			for (uint i = 0; i < (fromCache ? 0u : samples); i++) {
				if (GI_HAS_MIRROR_POINTS)
                    diffuse += giRelayedPoint(sampleOrigin, normal, scatter, scene, faces, cells, sampler, p,
                                              geometry, rng, absorbers, alpha) * p.settings.x;
				if (p.settings.w > .5 || sampler.moving)
					diffuse += giDirectLights(sampleOrigin, normal, scene, cells, sampler, p, GiPortalGuide{}, rng,
					                          absorbers, alpha, reconstructHit ? &reactivity : nullptr,
					                          reconstructHit ? &actorShadow : nullptr, scatter);
				if (GI_HAS_CONDUCTORS && p.conductor.w > 0)
					diffuse += giRelayedSun(sampleOrigin, normal, scatter, scene, faces, cells, sampler, p, geometry,
					                        rng, absorbers, alpha) *
					           p.settings.x;
				float3 d;
				float pdf;
				float3 weight = giSampleScatter(sampleOrigin, normal, GiPortalGuide{}, scatter,
				                                giPrimarySample(seed, sampleBase + i), rng, d, pdf);
				if (any(weight > 0))
					diffuse += weight * giPixelIncoming(sampleOrigin, normal, d, scene, faces, cells, sampler, p, geometry,
					                                    pdf, rng, absorbers, alpha, details, texels, GiLocalScene{});
			}
			diffuse = fromCache ? cached : diffuse / float(samples);

			if (reconstructHit) {
				if (actorShadow)
					key = giHash(surface ^ actorShadow) | 1u;
				if (movingHere) {
					// Locally moving lights require this pixel's current occlusion signature.
					// The anchor can contribute once both rays agree on that signature.
					local = giReadMirrorIrradiance(key, float2(xy) / float(stride), history.extent, history.epoch,
					                               previousIrradiance, previousKeys);
				} else if (!fill) {
					float3 virtualHit = hitPosition + p.grid.xyz;
					virtualHit -= 2 * dot(virtualHit - position, shadingNormal) * shadingNormal;
					float4 previous = p.prevViewProj * float4(virtualHit, 1);
					if (history.valid && previous.w > 0) {
						float2 uv = previous.xy / previous.w * .5 + .5;
						if (all(uv >= 0) && all(uv < 1)) {
							float2 texel = (uv * p.screen.xy - .5) / float(stride);
							local = giReadMirrorIrradiance(key, texel, history.extent, history.epoch - 2u,
							                               previousIrradiance, previousKeys);
						}
					}
				}
				float limit = actor ? 6 : 32;
				if (dot(guide.normal, shadingNormal) < .995)
					limit = min(limit, 4.0);
				float prior = !fill && history.editCap > 0 ? min(local.a, float(history.editCap)) : local.a;
				float count = clamp(prior + 1, 1.0, mix(limit, 1.0, saturate(reactivity)));
				diffuse = mix(local.rgb, diffuse, 1.0 / count);
				if (!fill) {
					nextIrradiance.write(half4(half3(min(diffuse, 60000.0)), half(count)), xy / stride);
					nextKeys.write(uint4(key ^ history.epoch), xy / stride);
				}
			}
		}
		radiance += base * diffuse;
	}
	float3 reflected = radiance * giTransmission(origin,direction,hit.distance,cells,n,absorbers) * float3(receiver.rgb) * gpu[44];
	// The diffuse pass has finished. Preserve the packed mirror guide while making the
	// absolute reflected component available to the following water-refraction pass.
	material.write(half4(half3(clamp(reflected, 0.0, 60000.0)),receiver.a),xy);
	float3 correction = p.settings.y == 0 ? reflected - float3(original.rgb) : reflected;
	replaced.write(half4(half3(clamp(correction,-60000.0,60000.0)),1),xy);
}
