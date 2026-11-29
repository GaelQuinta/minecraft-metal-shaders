// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Full-resolution first specular hit on opt-in polished labPBR conductors. The original
// material guide doubles as the Fresnel factor and the replaced guide holds the raster
// environment. A miss keeps that environment, including the upstream sky and clouds.
static float3 giMirrorEmission(device const GiCell &cell, float3 localHit, float3 normal, float3 material,
                               thread const GiLightSampler &sampler) {
	if (!any(cell.emission.rgb > 0)) return 0;
	if (cell.emission.w == 2) return giAuthoredPower(cell,localHit,normal,sampler) * (GI_PI*GI_SURFACE_POWER);
	if (cell.albedo.w == 4) return cell.emission.rgb * (GI_PI*GI_SURFACE_POWER);
	return material / max(giMaterial(cell,normal), .01) * cell.emission.rgb * GI_VISIBLE_POWER;
}
kernel void gi_pixel_mirror(
    GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]],
    device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    device const GiLight *lights [[buffer(4)]], constant float *gpu [[buffer(5)]], constant uint4 &lightCounts [[buffer(6)]],
    device const GiGeometry *geometry [[buffer(8)]], intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
    device const GiLightBin *bins [[buffer(12)]], device const GiLightReference *references [[buffer(13)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], constant int4 &worldOrigin [[buffer(15)]],
    constant uint *movingStorage [[buffer(19)]], device const uint *mirrorLights [[buffer(23)]],
    device const GiActorArgs &actors [[buffer(21)]], texture2d<half> skyEnvironment [[texture(22)]],
    texture2d<half, access::read_write> material [[texture(0)]], texture2d<float, access::read> rasterDepth [[texture(1)]],
    depth2d<float, access::read> depth [[texture(2)]], texture2d<half, access::read_write> replaced [[texture(3)]],
    uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.xy))) return;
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
	if (dot(direction,guide.normal) <= 0) direction = reflect(incident,guide.normal);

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
		p.moving.w > 0 ? reinterpret_cast<constant ShadeDynLights *>(movingStorage) : nullptr, skyEnvironment, nullptr, &actors, mirrorLights};
	if (!giActorSurface(actors,hit.instance_id,hit.geometry_id,hit.primitive_id,hit.triangle_barycentric_coord,direction,normal,albedo)) {
		float3 faceNormal;
		uint index = giHitCell(hit.primitive_id,hit.geometry_id,geometry[hit.instance_id],faces,n,faceNormal);
		device const GiCell &cell = cells[index];
		if (cell.albedo.w <= 0 || (dot(faceNormal,-direction) <= 0 && cell.albedo.w != 3)) {
			replaced.write(half4(0), xy);
			return;
		}
		normal = dot(faceNormal,-direction) <= 0 ? -faceNormal : faceNormal;
		block = uint3(index % n,(index/n) % n,index/(n*n));
		albedo = giTexturedMaterial(cell,faceNormal,hitPosition-float3(block),details,texels,GI_HAS_CONDUCTORS ? &conductor : nullptr);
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
			radiance += base * response * p.sun.rgb * cosine *
						giExteriorVisibility(sampleOrigin, p.lightDir.xyz, cells, n) *
						giTransmission(sampleOrigin, p.lightDir.xyz, path.max_distance, cells, n, absorbers);
		}
	}
	if (any(base > 0)) {
		// Stable world-space samples stop a static reflection from sparkling when the camera
		// turns or the rolling scene moves by one section. Reflected emissive detail stays sharp.
		uint3 world = uint3(worldOrigin.xyz) + block;
		uint seed = giHash(world.x ^ giHash(world.y) ^ giHash(world.z));
		uint rng = seed;
		// Mirror rays stay locked to world coordinates while the camera moves.
		uint samples = clamp((p.control.x & 15u)*2u+(((p.control.x>>8u)&3u)+1u)/2u,2u,8u);
		float3 diffuse = 0;
		for (uint i=0;i<samples;i++) {
			if(GI_HAS_MIRROR_POINTS)
				diffuse+=giRelayedPoint(sampleOrigin,normal,scatter,scene,faces,cells,sampler,p,geometry,rng,absorbers,alpha)*p.settings.x;
			if (p.settings.w > .5 || sampler.moving)
				diffuse += giDirectLights(sampleOrigin,normal,scene,cells,sampler,p,GiPortalGuide{},rng,absorbers,alpha,nullptr,nullptr,scatter);
			if (GI_HAS_CONDUCTORS && p.conductor.w > 0)
				diffuse += giRelayedSun(sampleOrigin, normal, scatter, scene, faces, cells, sampler, p, geometry, rng,
										absorbers, alpha) *
						   p.settings.x;
			float3 d;
			float pdf;
			float3 weight =
				giSampleScatter(sampleOrigin, normal, GiPortalGuide{}, scatter, giPrimarySample(seed, i), rng, d, pdf);
			if (any(weight > 0))
				diffuse += weight * giPixelIncoming(sampleOrigin, normal, d, scene, faces, cells, sampler, p, geometry, pdf,
													rng, absorbers, alpha, details, texels, GiLocalScene{});
		}
		radiance += base * diffuse / float(samples);
	}
	float3 reflected = radiance * giTransmission(origin,direction,hit.distance,cells,n,absorbers) * float3(receiver.rgb) * gpu[44];
	// The diffuse pass has finished. Preserve the packed mirror guide while making the
	// absolute reflected component available to the following water-refraction pass.
	material.write(half4(half3(clamp(reflected, 0.0, 60000.0)),receiver.a),xy);
	float3 correction = p.settings.y == 0 ? reflected - float3(original.rgb) : reflected;
	replaced.write(half4(half3(clamp(correction,-60000.0,60000.0)),1),xy);
}
