// Copyright 2026 mcopt-shade contributors. Apache-2.0.
template <typename Exterior>
static float3 giPixelIncoming(float3 origin, float3 receiverNormal, float3 direction, GiAcceleration scene, device const ushort *faces,
                              GiGrid cells, thread const GiLightSampler &sampler, constant GiPixelParams &p,
                              device const GiGeometry *geometry, float bsdfPdf, thread uint &rng,
                              constant GiAbsorbers &absorbers,
                              intersection_function_table<triangle_data, instancing> alpha,
                              device const GiDetail *details, device const uint *texels, Exterior outer, GiPortalGuide sunWindow = {}, bool lightConnection = false,
                              device const GiLightVertexPool *secondaryEmitters = nullptr, device const GiSolarSample *secondarySun = nullptr, uint primaryArea = 0,
                              uint3 primaryHeld = uint3(0), thread float4 *firstHit = nullptr,
                              thread float *daylight = nullptr) {
	// daylight receives the luminance of the part of the result that the sky and sun carry: open sky reached directly,
	// past the distant terrain or through an opening, the sun at every vertex, and the sun relayed by window patches and
	// mirrors.
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	GiIntersector shadow;
	shadow.assume_geometry_type(geometry_type::triangle);
	shadow.accept_any_intersection(true);
	float3 throughput = 1, result = 0;
	float previousCameraAreaPdf=0;
	uint n = uint(p.grid.w), bounces = clamp(p.control.y, 1u, 8u);
	GiReusePath tail = {};
	GiLightSampler pathLights = sampler;
	for (uint bounce = 0; bounce <= bounces; bounce++) {
		ray path(origin, direction, .001, giPathLength(outer, p.grid.w));
		// A terminal hit returns light only from a surface emitter. With none in the
		// scene (native code then lowers the light mode), the sky is the only source and
		// an any-hit query decides it. A zero boundary skylight (closed caves) makes even
		// that ray unnecessary.
		if (bounce == bounces && (!GI_HAS_REUSE || tail.training) && !giHasOuter(outer) && p.settings.w < 1.5) {
			if (!tail.training && (direction.y > 0 || p.sky.w > .5) && any(p.sky.rgb>0)) {
				float exterior = giBoundarySky(outer,origin,direction,cells,n);
				if (exterior > 0 && shadow.intersect(path, scene, alpha).type == intersection_type::none) {
					float3 sky = throughput * giTransmission(origin,direction,path.max_distance,cells,n,absorbers) * giEnvironmentLight(p.sky.rgb, direction, p.environment.w > 0, sampler.environment, p.sky.w > .5) * exterior * p.settings.x;
					result += sky;
					if (daylight) *daylight += dot(sky, float3(.2126, .7152, .0722));
				}
			}
			break;
		}
		auto hit = trace.intersect(path, scene, alpha);
		float limit = hit.type == intersection_type::none ? path.max_distance : hit.distance;
		GiOuterContact contact = giOuterHit(outer,origin,direction,n,limit);
		// A terminal, non-emissive hit contributes no radiance. Defer its optical
		// depth calculation until we know it reached an emitting surface.
		bool terminalHit = !GI_HAS_REUSE && bounce == bounces && contact.distance <= 0 && hit.type != intersection_type::none;
		if (!terminalHit)
			throughput *= giTransmission(origin,direction,contact.distance > 0 ? contact.distance : limit,cells,n,absorbers);
		if (contact.distance > 0) {
			if (tail.training) break;
			float3 normal = contact.normal;
			if (dot(normal,-direction) <= 0) break;
			if (p.settings.w > .5)
				result += throughput * giFarRgb(contact.emission)*(4.0*GI_PI*GI_SURFACE_POWER) * (bounce ? p.settings.x : 1.0);
			if (bounce == bounces) break;
			throughput *= giFarRgb(contact.albedo);
			if (!any(throughput > 0)) break;
			origin += direction*contact.distance + normal*.003;
			float cosine = max(dot(normal,p.lightDir.xyz),0.0);
			if (!tail.training && cosine > 0 && any(p.sun.rgb > 0) &&
			    shadow.intersect(ray(origin,p.lightDir.xyz,.001,path.max_distance),scene,alpha).type == intersection_type::none &&
			    giOuterHit(outer,origin,p.lightDir.xyz,n,path.max_distance).distance == 0) {
				float3 sun = throughput * p.sun.rgb * cosine * giBoundarySky(outer,origin,p.lightDir.xyz,cells,n)
				             * giTransmission(origin,p.lightDir.xyz,path.max_distance,cells,n,absorbers) * p.settings.x;
				result += sun;
				if (daylight) *daylight += dot(sun, float3(.2126, .7152, .0722));
			}
			receiverNormal = normal;
			previousCameraAreaPdf=0;
			lightConnection=false;
			if (GI_HAS_SECONDARY) sunWindow = {};
			direction = giCosine(normal,rng);
			// At an exterior vertex continuation is the sole estimator for a near emitter.
			bsdfPdf = -1;
			continue;
		}
		if (hit.type == intersection_type::none) {
			if (!tail.training && (direction.y > 0 || p.sky.w > .5) && any(p.sky.rgb>0)) {
				float3 sky = throughput * giEnvironmentLight(p.sky.rgb, direction, p.environment.w > 0, sampler.environment, p.sky.w > .5) * giBoundarySky(outer,origin,direction,cells,n) * (bounce > 0 ? p.settings.x : 1.0);
				result += sky;
				if (daylight) *daylight += dot(sky, float3(.2126, .7152, .0722));
			}
			break;
		}
		float3 hitPosition = origin + direction * hit.distance;
		if (firstHit && bounce == 0) *firstHit = float4(hitPosition, 1);
		float3 normal, albedo;
		uint conductor=0;
		bool solarDonor=false, diffuseLightDonor=false;
		uint reuseKey=0;
		if (!giActorSurface(*sampler.actors, hit.instance_id, hit.geometry_id, hit.primitive_id,
		                    hit.triangle_barycentric_coord, direction, normal, albedo)) {
			float3 materialNormal;
			uint model = 0;
			float2 plantUV = 1e10;
			uint cellIndex =
				giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, n, materialNormal,
						  &model, hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
			normal = materialNormal;
			solarDonor = GI_HAS_APERTURES && giSupportsLightVertex(cells[cellIndex]);
			diffuseLightDonor = lightConnection && giSupportsLightVertex(cells[cellIndex]);
			if (dot(normal, -direction) <= 0) {
				if (cells[cellIndex].albedo.w == 3 || model)
					normal = -normal;
				else break;
			}
			if (!(tail.training && bounce==p.control.y+1) && p.settings.w > 1.5 && (cells[cellIndex].albedo.w == 1 || cells[cellIndex].albedo.w == 4) && any(cells[cellIndex].emission.rgb > 0)) {
				if (terminalHit) throughput *= giTransmission(origin,direction,limit,cells,n,absorbers);
				result += throughput * giHitEmission(cellIndex, origin, receiverNormal, direction, hit.distance, normal, bsdfPdf, sampler, cells,previousCameraAreaPdf,bounce==0 ? primaryArea : 0u,bounce==0 ? primaryHeld : uint3(0)) *
				          (bounce > 0 ? p.settings.x : 1.0);
			}
			if (terminalHit) {
				// Preserve the path sequence when this terminal hit is a two-sided plant.
				if (model && cells[cellIndex].faces[0].w < 0) giRandom(rng);
				break;
			}
			float3 block = float3(cellIndex % n, (cellIndex / n) % n, cellIndex / (n * n));
			albedo = giTexturedMaterial(cells[cellIndex], materialNormal, hitPosition - block, details, texels,
										GI_HAS_CONDUCTORS ? &conductor : nullptr, model, plantUV);
			if (model && cells[cellIndex].faces[0].w < 0 && giRandom(rng) < .5)
				normal = -normal;
			if (GI_HAS_REUSE && !tail.training && bounce == bounces && cells[cellIndex].albedo.w == 1 &&
				!any(cells[cellIndex].emission.rgb > 0) && !conductor && !model)
				reuseKey = giReuseKey(cellIndex,normal,hitPosition-block);
		}
		bool startTraining = false;
		if (GI_HAS_REUSE && reuseKey) {
			float3 surface = hitPosition + normal * .002;
			float3 weight = throughput * albedo;
			result += weight * giPlacedDirect(surface, normal, scene, cells, sampler, p, rng, absorbers, alpha);
			if (!GI_HAS_CONDUCTORS) {
				result += weight * giDiffuseSuffix(surface, normal, reuseKey, 7u - min(bounce, 7u), scene, cells, faces,
				                                  geometry, sampler, p, rng, absorbers, alpha);
				break;
			}
			// Specular events carry direction-dependent outgoing radiance. Retain the
			// complete directional training path when authored conductors participate.
			startTraining = giReuseContinuation(sampler.reuse,sampler.training,reuseKey,p.control.z,rng,
											   throughput*albedo,result,tail);
			if (startTraining) {
				throughput = 1;
				pathLights.moving = nullptr;
				bounces = 8;
			}
		}
		if (bounce == bounces) break;
		origin = hitPosition + normal * .002;
		GiScatter scatter=giMaterialScatter(albedo,-direction,conductor,p.conductor.x);
		if (!startTraining && (!GI_HAS_CONDUCTORS || scatter.strength<=0)) throughput*=albedo;
		float energy = max(throughput.x, max(throughput.y, throughput.z));
		if (energy <= 0)
			break;
		GiPortalGuide aperture = {};
		if (!tail.training && GI_HAS_APERTURES && p.sun.w > 1.5 && any(p.sky.rgb > 0)) {
			int3 air = int3(floor(origin));
			if (all(air >= 0) && all(air < int(n)))
				aperture = giPortalGuide(origin, normal, air, n, cells, sampler.portals);
		}
		float cosine = max(dot(normal, p.lightDir.xyz), 0.0);
		float sunlight = !tail.training && cosine > 0 && any(p.sun.rgb > 0)
			? giExteriorVisibility(origin, p.lightDir.xyz, cells, n) : 0;
		if (sunlight > 0 && shadow.intersect(ray(origin, p.lightDir.xyz, .001, path.max_distance), scene, alpha).type ==
				intersection_type::none && giOuterHit(outer,origin,p.lightDir.xyz,n,path.max_distance).distance == 0) {
			float solarPdf = (GI_HAS_SECONDARY || bounce == 0) && solarDonor && scatter.strength == 0 ?
			    giSolarPatchPdf(sunWindow,hitPosition,normal,direction,hit.distance,p.lightDir.xyz) : 0;
			float weight = solarPdf > 0 ? giMis(bsdfPdf,solarPdf) : 1;
			float sunPdf;
			float3 response = giScatterResponse(origin, normal, p.lightDir.xyz, GiPortalGuide{}, scatter, sunPdf);
			float3 sun = throughput * response *
					  giTransmission(origin, p.lightDir.xyz, path.max_distance, cells, n, absorbers) * p.sun.rgb *
					  weight * cosine * sunlight * p.settings.x;
			result += sun;
			if (daylight) *daylight += dot(sun, float3(.2126, .7152, .0722));
		}
		// Store the window of the competing light path for the next camera hit.
		// The two techniques share the camera prefix and its diffuse throughput.
		if (GI_HAS_SECONDARY) sunWindow = {};
		if (GI_HAS_SECONDARY && GI_HAS_APERTURES && !tail.training && secondarySun && bounce == 0 && bounce + 1 < bounces && scatter.strength == 0) {
			int3 air = int3(floor(origin));
			if (all(air >= 0) && all(air < int(n)))
				sunWindow = giSolarWindow(origin,normal,air,n,cells,sampler.portals,p.lightDir.xyz);
			if (sunWindow.span.x > 0) {
				GiSolarSample donor = giCachedSolar(sunWindow,secondarySun,p.sun.w,rng);
				float3 sun = throughput * p.settings.x * giConnectSolar(donor,origin,normal,sunWindow,aperture,scene,cells,p,absorbers,alpha);
				result += sun;
				if (daylight) *daylight += dot(sun, float3(.2126, .7152, .0722));
			}
		}
		if (!tail.training && GI_HAS_CONDUCTORS && p.conductor.w > 0 && bounce + 1 < bounces) {
			float3 sun = throughput *
					  giRelayedSun(origin, normal, scatter, scene, faces, cells, sampler, p, geometry, rng, absorbers,
								   alpha, outer) *
					  p.settings.x;
			result += sun;
			if (daylight) *daylight += dot(sun, float3(.2126, .7152, .0722));
		}
		if (GI_HAS_MIRROR_POINTS && bounce+1<bounces)
			result+=throughput*giRelayedPoint(origin,normal,scatter,scene,faces,cells,pathLights,p,geometry,rng,absorbers,alpha)*p.settings.x;
		if (!startTraining && (p.settings.w > .5 || sampler.moving)) {
			float cameraAreaPdf=diffuseLightDonor && scatter.strength==0 ? bsdfPdf*max(-dot(normal,direction),0.0)/(hit.distance*hit.distance) : 0;
			previousCameraAreaPdf=cameraAreaPdf;
			result += throughput * giDirectLights(origin, normal, scene, cells, pathLights, p, aperture, rng, absorbers, alpha,
			                                     nullptr, nullptr, scatter, {}, cameraAreaPdf, nullptr, nullptr, bounce == 0) * p.settings.x;
		}
		// All strategies now share the camera prefix through this vertex.
		// Connecting its next diffuse hit to a source and sampling a cached
		// source vertex are the same two reciprocal estimators as at the eye.
		lightConnection = GI_HAS_LIGHT_PATHS && secondaryEmitters && bounce == 0 &&
		                  bounce+1 < bounces && scatter.strength == 0;
		if (lightConnection)
			result += throughput * p.settings.x * giConnectLightVertices(origin,normal,aperture,*secondaryEmitters,
			          (p.control.x & (1u<<20)) != 0,sampler,(p.control.x>>16u)&15u,scene,cells,n,absorbers,rng,alpha);
		if (bounce >= 2 && bounce + 1 < bounces) {
			float survive = clamp(energy, .05, .95);
			if (giRandom(rng) >= survive)
				break;
			throughput /= survive;
		}
		receiverNormal = normal;
		float u = giRandom(rng), v = giRandom(rng);
		float3 weight = giSampleScatter(origin, normal, aperture, scatter, float2(u, v), rng, direction, bsdfPdf);
		throughput *= weight;
		if (!any(weight > 0))
			break;
	}
	if (GI_HAS_REUSE && tail.training) {
		if (tail.writable) giReuseRecord(sampler.training[tail.slot],result);
		result = tail.prefix + tail.weight*result;
	}
	// A reused suffix holds every source in one cached value. Count all of it as daylight, so the texel keeps the
	// global steady limit as before.
	if (GI_HAS_REUSE && daylight) *daylight = dot(result, float3(.2126, .7152, .0722));
	return result;
}
