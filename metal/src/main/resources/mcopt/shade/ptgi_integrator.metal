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
                              thread float *daylight = nullptr, thread GiBounceSample *bounceSample = nullptr,
                              constant GiCacheArgs *bounceCache = nullptr, bool bounceRefresh = false, uint segments = 0) {
	// segments (mcopt.shade.ptgi.test.bounceScale, GI_BOUNCE_SPLIT): 0 the whole path; 1 its first segment alone, what the
	// receiver sees directly along it (open sky, an emitter's face, the Nether's haze), and the sun at its first hit; 2
	// everything after that, the rest of the light leaving the first hit on. 1 and 2 add up to 0 in expectation. The sun at
	// the first hit is weighed against the receiver's window sun (giSolarPatchPdf), so a bounce sample that other receivers
	// take cannot hold it: it stays with the receiver's own path, which keeps its window.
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
	// look.reach (giReachGain): by default the visible surface alone takes the gain, not the vertices its bounce comes from
	if (sampler.reach.strength > 0 && !(sampler.reach.bounces > 0)) pathLights.reach = {};
	// look.cloudSun: the author's cloud shadow data in registers for the path (giCloudSunAt, ptgi_look.metal)
	GiCloudSun clouds = {};
	if (GI_LOOK_CLOUD_SUN && sampler.look != nullptr) clouds = giCloudSunLoad(*sampler.look);
	// GI_HAS_RESERVOIRS: once the first hit is taken as a bounce sample, result and throughput start again there, so
	// that the path's end holds the radiance leaving the hit; what the path found before it is kept aside.
	bool sampleTaken = false;
	float3 keptResult = 0;
	float keptDaylight = 0;
	bool leftWater = false; // GI_REFRACT_LIGHT: the path rose out of water and carries n^2 until it goes back in
	// GI_CACHE_BOUNCE (the light cache's bounce part, ptgi_cache.metal): the first-bounce vertex that traced on, what the path
	// had found and carried there, to add what its continuation finds to the vertex's node; whether an entity met it since.
	bool bounceDeposit = false, bounceActor = false;
	float3 bounceAt = 0, bounceNormal = 0, bounceResult = 0, bounceThroughput = 0;
	float bounceDaylight = 0;
	for (uint bounce = 0; bounce <= bounces; bounce++) {
		// GI_REFRACT_LIGHT: a segment that rises out of still water bends where it leaves (giRefract): through the surface
		// with the share that crosses, else (and always past the critical angle) reflected back down, chosen by that share,
		// so the path keeps its expected light. Radiance in water is n^2 times the air's it came from (L / n^2 is kept along
		// a ray), so the path through the surface carries n^2: a level bed under open sky then receives the sky's light times
		// its mean transmission (about .93), as the light through the surface's area is conserved. A segment that meets
		// something before the surface is traced as before.
		if (GI_REFRACT_LIGHT && direction.y > 0 && !tail.training) {
			float rise = giWaterSurfaceExit(origin, direction, cells, n);
			if (rise > 0 && shadow.intersect(ray(origin, direction, .001, rise), scene, alpha).type == intersection_type::none) {
				throughput *= giTransmission(origin, direction, rise, cells, n, absorbers);
				float3 crossing = origin + direction * rise;
				float water = giMediumIndex(GI_SURFACE_WATER);
				GiRefraction out = giRefract(direction, float3(0, -1, 0), water);
				bool reflected = out.total || giRandom(rng) >= out.transmitted;
				if (!reflected) {
					throughput *= water * water;
					leftWater = true;
				}
				direction = reflected ? float3(direction.x, -direction.y, direction.z) : out.direction;
				origin = crossing + float3(0, reflected ? -.002 : .002, 0);
			}
		}
		ray path(origin, direction, .001, giPathLength(outer, p.grid.w));
		// A terminal hit returns light only from a surface emitter. With none in the
		// scene (native code then lowers the light mode), the sky is the only source and
		// an any-hit query decides it. A zero boundary skylight (closed caves) makes even
		// that ray unnecessary.
		// The Nether's haze (GI_DIMENSIONS) needs the segment's length: no shortcut there.
		if (bounce == bounces && (!GI_HAS_REUSE || tail.training) && !giHasOuter(outer) && p.settings.w < 1.5 && !(GI_DIMENSIONS && p.sky.w > 1.5)) {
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
		if (GI_DIMENSIONS && p.sky.w > 1.5 && !tail.training && (bounce > 0 || segments != 2)) {
			float haze = hit.type == intersection_type::none ? 1. : 1. - exp(-hit.distance / GI_DIMENSION_HAZE);
			float3 glow = throughput * giDimensionAmbient(p.sky.rgb, direction) * ((1. - GI_DIMENSION_FLOOR) * haze) * (bounce > 0 ? p.settings.x : 1.0);
			result += glow;
			if (daylight) *daylight += dot(glow, float3(.2126, .7152, .0722));
		}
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
			if (p.settings.w > .5 && (bounce > 0 || segments != 2))
				result += throughput * giFarRgb(contact.emission)*(4.0*GI_PI*GI_SURFACE_POWER) * (bounce ? p.settings.x : 1.0);
			if (bounce == bounces || segments == 1) break;
			throughput *= giBounceAlbedo(giFarRgb(contact.albedo), p);
			if (!any(throughput > 0)) break;
			origin += direction*contact.distance + normal*.003;
			float cosine = max(dot(normal,p.lightDir.xyz),0.0);
			if (!tail.training && cosine > 0 && any(p.sun.rgb > 0) &&
			    shadow.intersect(ray(origin,p.lightDir.xyz,.001,path.max_distance),scene,alpha).type == intersection_type::none &&
			    giOuterHit(outer,origin,p.lightDir.xyz,n,path.max_distance).distance == 0) {
				float3 sun = throughput * p.sun.rgb * (GI_LOOK_CLOUD_SUN ? giCloudSunAt(clouds, origin + p.grid.xyz, sampler.clouds) : 1.0) * cosine * giBoundarySky(outer,origin,p.lightDir.xyz,cells,n)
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
			if (!tail.training && (bounce > 0 || segments != 2) && (direction.y > 0 || p.sky.w > .5) && any(p.sky.rgb>0) && !(GI_DIMENSIONS && p.sky.w > 1.5)) {
				float3 sky = throughput * giEnvironmentLight(p.sky.rgb, direction, p.environment.w > 0, sampler.environment, p.sky.w > .5) * giBoundarySky(outer,origin,direction,cells,n) * (bounce > 0 ? p.settings.x : 1.0);
				result += sky;
				if (daylight) *daylight += dot(sky, float3(.2126, .7152, .0722));
			}
			break;
		}
		float3 hitPosition = origin + direction * hit.distance;
		if (GI_REFRACT_LIGHT && leftWater) {
			// back into the water along a straight segment (one that enters through a surface is not bent): the radiance
			// there is the air's, so the n^2 the path took on leaving goes again
			float3 before = hitPosition - direction * .01;
			int3 at = int3(floor(before));
			if (all(at >= 0) && all(at < int(n))) {
				float level = giWaterLevel(cells[giIndex(uint3(at), n)]);
				if (level > 0 && before.y < float(at.y) + level) {
					float water = giMediumIndex(GI_SURFACE_WATER);
					throughput /= water * water;
					leftWater = false;
				}
			}
		}
		if (firstHit && bounce == 0) *firstHit = float4(hitPosition, 1);
		float3 normal, albedo;
		uint conductor=0;
		bool solarDonor=false, diffuseLightDonor=false, sheet=true, leaf=false, leafInside=false;
		uint reuseKey=0;
		bool cacheTerrain = false; // (GI_CACHE_BOUNCE: a block's surface, not an entity's)
		if (!giActorSurface(*sampler.actors, hit.instance_id, hit.geometry_id, hit.primitive_id,
		                    hit.triangle_barycentric_coord, direction, normal, albedo)) {
			cacheTerrain = true;
			float3 materialNormal;
			uint model = 0;
			float2 plantUV = 1e10;
			uint cellIndex =
				giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, n, materialNormal,
						  &model, hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
			normal = materialNormal = giModelNormal(materialNormal, model, cells[cellIndex], details);
			solarDonor = GI_HAS_APERTURES && giSupportsLightVertex(cells[cellIndex]);
			diffuseLightDonor = lightConnection && giSupportsLightVertex(cells[cellIndex]);
			if (dot(normal, -direction) <= 0) {
				if (cells[cellIndex].albedo.w == 3 || model)
					normal = -normal;
				else break;
			}
			if (!(tail.training && bounce==p.control.y+1) && (bounce > 0 || segments != 2) && p.settings.w > 1.5 && (cells[cellIndex].albedo.w == 1 || cells[cellIndex].albedo.w == 4) && any(cells[cellIndex].emission.rgb > 0)) {
				if (terminalHit) throughput *= giTransmission(origin,direction,limit,cells,n,absorbers);
				result += throughput * giHitEmission(cellIndex, origin, receiverNormal, direction, hit.distance, normal, bsdfPdf, bounce == 0 ? sampler : pathLights, cells,previousCameraAreaPdf,bounce==0 ? primaryArea : 0u,bounce==0 ? primaryHeld : uint3(0)) *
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
			if (!conductor) albedo = giBounceAlbedo(albedo, p); // look.bounceAlbedo: the vertices after the visible surface
			if (model && cells[cellIndex].faces[0].w < 0 && giRandom(rng) < .5)
				normal = -normal;
			sheet = model && cells[cellIndex].faces[0].w < 0;
			leaf = GI_LEAF_LIGHT && !model && cells[cellIndex].albedo.w == 3;
			// (a leaf face met from inside its block, after a path passed into it: the block's far side is the face itself)
			leafInside = leaf && dot(materialNormal, -direction) <= 0;
			if (GI_HAS_REUSE && !tail.training && bounce == bounces && cells[cellIndex].albedo.w == 1 &&
				!any(cells[cellIndex].emission.rgb > 0) && !conductor && !model)
				reuseKey = giReuseKey(cellIndex,normal,hitPosition-block);
		}
		if (GI_CACHE_BOUNCE && bounce > 0 && !cacheTerrain) bounceActor = true;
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
		if (GI_LEAF_LIGHT && leaf) {
			// Light through leaves (ptgi.metal): the vertex takes either the leaf's near side, reflecting its colour, or the
			// light at the block's far face passed through it, each weighed by the chance it was taken. Everything below (the
			// sun, the lights, the next direction) then belongs to the side taken.
			float3 ratio = giLeafTransmitRatio(albedo, sampler.leafTransmit);
			float pass = giLeafPassShare(ratio);
			if (giRandom(rng) < pass) {
				origin = hitPosition - normal * (leafInside ? .002 : 1.002);
				normal = -normal;
				throughput *= ratio / pass;
			} else
				throughput /= 1 - pass;
		}
		GiScatter scatter=giMaterialScatter(albedo,-direction,conductor,p.conductor.x);
		// An actor's surface, a two-sided sheet and a metal are left to the path: their light moves or depends on the view.
		if (GI_HAS_RESERVOIRS && bounceSample && bounce == 0 && !sheet && !(GI_LEAF_LIGHT && leaf) && scatter.strength <= 0 && !startTraining &&
		    dot(normal, -direction) > 1e-3) {
			sampleTaken = true;
			keptResult = result;
			result = 0;
			// The absorption up to the hit is the receiver's: the reuse pass marches it again for whoever takes the sample.
			throughput = 1;
			if (daylight) { keptDaylight = *daylight; *daylight = 0; }
			bounceSample->position = hitPosition;
			bounceSample->normal = normal;
		}
		if (!startTraining && (!GI_HAS_CONDUCTORS || scatter.strength<=0)) throughput*=albedo;
		float energy = max(throughput.x, max(throughput.y, throughput.z));
		if (energy <= 0)
			break;
		GiPortalGuide aperture = {};
		if (!tail.training && segments != 1 && GI_HAS_APERTURES && p.sun.w > 1.5 && any(p.sky.rgb > 0)) {
			int3 air = int3(floor(origin));
			if (all(air >= 0) && all(air < int(n)))
				aperture = giPortalGuide(origin, normal, air, n, cells, sampler.portals);
		}
		// GI_REFRACT_LIGHT (mcopt.shade.ptgi.test.refraction): under still water the sun arrives along its refracted
		// direction (giRefractedSun, ptgi_refraction.metal) and is tested in two legs, to the surface and from there
		// through the air, so shadows under water fall where refraction puts them. Elsewhere, and without the
		// constant, the straight sun as before.
		float3 sunDirection = p.lightDir.xyz, sunOrigin = origin;
		float sunFactor = 1, sunWater = 0;
		if (GI_REFRACT_LIGHT && !tail.training && p.lightDir.y > 0 && any(p.sun.rgb > 0)) {
			GiRefractedSun refracted = giRefractedSun(p.lightDir.xyz, giMediumIndex(GI_SURFACE_WATER));
			sunWater = giWaterSurfaceExit(origin, refracted.direction, cells, n);
			if (sunWater > 0) {
				sunDirection = refracted.direction;
				sunFactor = refracted.factor;
				sunOrigin = origin + refracted.direction * sunWater;
			}
		}
		float cosine = max(dot(normal, GI_REFRACT_LIGHT ? sunDirection : p.lightDir.xyz), 0.0);
		float sunlight = !tail.training && (bounce > 0 || segments != 2) && cosine > 0 && any(p.sun.rgb > 0)
			? giExteriorVisibility(GI_REFRACT_LIGHT ? sunOrigin : origin, p.lightDir.xyz, cells, n) : 0;
		if (GI_REFRACT_LIGHT && sunWater > 0 && sunlight > 0 &&
		    shadow.intersect(ray(origin, sunDirection, .001, sunWater), scene, alpha).type != intersection_type::none)
			sunlight = 0;
		if (sunlight > 0 && shadow.intersect(ray(GI_REFRACT_LIGHT ? sunOrigin : origin, p.lightDir.xyz, .001, path.max_distance), scene, alpha).type ==
				intersection_type::none && giOuterHit(outer,GI_REFRACT_LIGHT ? sunOrigin : origin,p.lightDir.xyz,n,path.max_distance).distance == 0) {
			float solarPdf = (GI_HAS_SECONDARY || bounce == 0) && solarDonor && scatter.strength == 0 ?
			    giSolarPatchPdf(sunWindow,hitPosition,normal,direction,hit.distance,p.lightDir.xyz) : 0;
			float weight = solarPdf > 0 ? giMis(bsdfPdf,solarPdf) : 1;
			float sunPdf;
			float3 response = giScatterResponse(origin, normal, GI_REFRACT_LIGHT ? sunDirection : p.lightDir.xyz, GiPortalGuide{}, scatter, sunPdf);
			float3 sun = throughput * response *
					  giTransmission(GI_REFRACT_LIGHT ? sunOrigin : origin, p.lightDir.xyz, path.max_distance, cells, n, absorbers) * p.sun.rgb * (GI_LOOK_CLOUD_SUN ? giCloudSunAt(clouds, origin + p.grid.xyz, sampler.clouds) : 1.0) *
					  weight * cosine * sunlight * p.settings.x;
			if (GI_REFRACT_LIGHT && sunWater > 0) sun *= sunFactor * giTransmission(origin, sunDirection, sunWater, cells, n, absorbers);
			result += sun;
			if (daylight) *daylight += dot(sun, float3(.2126, .7152, .0722));
		}
		if (segments == 1) break; // (the first hit's sun was the last of the first segment's light)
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
			                                     nullptr, nullptr, scatter, {}, cameraAreaPdf, nullptr, nullptr,
			                                     bounce == 0 || (GI_HAS_SECOND_PAIR && bounce == 1)) * p.settings.x;
		}
		// All strategies now share the camera prefix through this vertex.
		// Connecting its next diffuse hit to a source and sampling a cached
		// source vertex are the same two reciprocal estimators as at the eye.
		lightConnection = GI_HAS_LIGHT_PATHS && secondaryEmitters && bounce == 0 &&
		                  bounce+1 < bounces && scatter.strength == 0;
		if (lightConnection)
			result += throughput * p.settings.x * giConnectLightVertices(origin,normal,aperture,*secondaryEmitters,
			          (p.control.x & (1u<<20)) != 0,sampler,(p.control.x>>16u)&15u,scene,cells,n,absorbers,rng,alpha);
		// The light cache's bounce part (function constant 77): at the first-bounce vertex, after its own sun and light samples,
		// a settled node's light stands in for the rest of the path, all of which the bounce strength scales; one vertex in
		// bounceRefresh (whole 8x8 tiles of texels at a time, chosen by the kernel, as SIMD groups trace together), and any whose
		// node is young, traces on and adds what it finds. Not on an entity, a sheet, leaves passing
		// light, a metal, with light subpaths connected here, or after a segment of half a block or less (a corner's contact
		// shadow stays traced). With the bounce part on, the vertices past the first bounce leave moving lights out, as the cache
		// does (they light the visible surface and the first bounce only), so that what a vertex finds is the node's light.
		if (GI_CACHE_BOUNCE && bounceCache && bounce == 0 && bounces >= 2 && cacheTerrain && !sheet && !(GI_LEAF_LIGHT && leaf) &&
		    scatter.strength <= 0 && !lightConnection && !tail.training && !startTraining && hit.distance > .5) {
			float3 cached;
			float share;
			bool read = !bounceRefresh && giCacheBounceRead(*bounceCache, hitPosition, normal, cached, share);
			if (bounceCache->stats) atomic_fetch_add_explicit(&bounceCache->stats[read ? 0 : bounceRefresh ? 2 : 1], 1, memory_order_relaxed);
			if (read) {
				float3 add = throughput * cached * p.settings.x;
				result += add;
				if (daylight) *daylight += dot(add, float3(.2126, .7152, .0722)) * share;
				break;
			}
			bounceDeposit = p.settings.x > 0;
			bounceAt = hitPosition;
			bounceNormal = normal;
			bounceResult = result;
			bounceThroughput = throughput;
			bounceDaylight = daylight ? *daylight : 0;
		}
		if (GI_CACHE_BOUNCE && bounceCache && bounce == 0) pathLights.moving = nullptr;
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
	if (GI_CACHE_BOUNCE && bounceDeposit && !bounceActor && all(bounceThroughput > 1e-12)) {
		// (what the continuation found, per unit albedo at the vertex and without the bounce strength; not from a vertex that
		// passes nothing in some channel, whose light there it cannot tell)
		float3 found = (result - bounceResult) / (bounceThroughput * p.settings.x);
		float lit = dot(bounceThroughput, float3(.2126, .7152, .0722));
		float foundDaylight = daylight && lit > 1e-12 ? (*daylight - bounceDaylight) / (lit * p.settings.x) : 0;
		giCacheBounceDeposit(*bounceCache, bounceAt, bounceNormal, found, foundDaylight);
	}
	if (GI_HAS_RESERVOIRS && sampleTaken) {
		bounceSample->radiance = result;
		bounceSample->taken = true;
		result = keptResult;
		if (daylight) { bounceSample->daylight = *daylight; *daylight = keptDaylight; }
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
