// Copyright 2026 mcopt-shade contributors. Apache-2.0.
static float3 giRelayBoundsPoint(float packed) {
	uint v = uint(packed);
	return float3(v & 127u, (v >> 7) & 127u, (v >> 14) & 127u);
}
static bool giHitsRelayBounds(float3 origin, float3 d, float3 lo, float3 hi) {
	bool3 parallel = abs(d) < 1e-7;
	if (any(parallel & ((origin < lo) | (origin > hi))))
		return false;
	float3 inverse = 1.0 / select(d, float3(1), parallel);
	float3 a = (lo - origin) * inverse, b = (hi - origin) * inverse;
	float3 enter = select(min(a, b), float3(-INFINITY), parallel);
	float3 exit = select(max(a, b), float3(INFINITY), parallel);
	return min(exit.x, min(exit.y, exit.z)) >= max(0.0, max(enter.x, max(enter.y, enter.z)));
}
// A delta sun and an ideal mirror have zero probability under ordinary diffuse
// continuation. A cardinal mirror has at most three possible connections. Sample
// one surviving direction, test the actual mirror texel and trace the second
// segment to the sun. There is no competing finite-area technique for this path.
template <typename Exterior = GiLocalScene>
static float3 giRelayedSun(float3 origin, float3 n, GiScatter scatter, GiAcceleration scene, device const ushort *faces,
						   GiGrid cells, thread const GiLightSampler &sampler, constant GiPixelParams &p,
						   device const GiGeometry *geometry, thread uint &rng, constant GiAbsorbers &absorbers,
						   intersection_function_table<triangle_data, instancing> alpha, Exterior outer = {}) {
	if (!GI_HAS_CONDUCTORS || p.conductor.x <= 0 || p.conductor.w == 0 || !any(p.sun.rgb > 0) ||
		(scatter.strength >= 1 && scatter.alpha == 0))
		return 0;
	float3 sun = p.lightDir.xyz, lo = giRelayBoundsPoint(p.conductor.y), hi = giRelayBoundsPoint(p.conductor.z),
		   weights = 0;
	uint mask = uint(p.conductor.w);
	for (uint k = 0; k < 3; k++) {
		uint bit = 1u << (2 * k + (sun[k] > 0));
		if ((mask & bit) == 0 || abs(sun[k]) < 1e-5)
			continue;
		float3 d = sun;
		d[k] = -d[k];
		float cosine = dot(n, d);
		if (cosine > 0 && giHitsRelayBounds(origin, d, lo, hi))
			weights[k] = cosine;
	}
	float sum = weights.x + weights.y + weights.z;
	if (sum <= 0)
		return 0;
	float sample = giRandom(rng) * sum;
	uint axis = sample < weights.x ? 0u : (sample < weights.x + weights.y ? 1u : 2u);
	float3 d = sun;
	d[axis] = -d[axis];
	float maxDist = giPathLength(outer, p.grid.w);
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	auto hit = trace.intersect(ray(origin, d, .001, maxDist), scene, alpha);
	if (hit.type == intersection_type::none || (GI_HAS_ACTORS && sampler.actors->info.y && hit.instance_id == sampler.actors->info.x))
		return 0;
	float3 normal;
	uint side = uint(p.grid.w);
	uint model = 0;
	float2 plantUV = 1e10;
	uint cell = giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, side, normal, &model,
						  hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
	float3 materialNormal = normal;
	if (cells[cell].albedo.w == 3 && dot(normal, -d) <= 0)
		normal = -normal;
	if (normal[axis] * sun[axis] <= 0)
		return 0;
	float3 world = origin + d * hit.distance;
	float3 block = float3(cell % side, (cell / side) % side, cell / (side * side));
	uint map = 0;
	float3 f0 = giTexturedMaterial(cells[cell], materialNormal, world - block, sampler.details, sampler.texels, &map,
								   model, plantUV);
	if ((map & 255u) != 255u || (map >> 8) == 0)
		return 0;
	float3 toSky = world + normal * .002;
	trace.accept_any_intersection(true);
	if (trace.intersect(ray(toSky, sun, .001, maxDist), scene, alpha).type != intersection_type::none ||
	    giOuterHit(outer,toSky,sun,side,maxDist).distance > 0)
		return 0;
	float visibility = giExteriorVisibility(toSky, sun, cells, side);
	float3 transmittance = giTransmission(origin, d, hit.distance, cells, side, absorbers) *
						   giTransmission(toSky, sun, maxDist, cells, side, absorbers);
	float unused;
	float3 response =
		scatter.strength > 0 ? giScatterResponse(origin, n, d, GiPortalGuide{}, scatter, unused) : float3(1);
	return response * p.sun.rgb * giLookCloudSun(toSky, p, sampler) * giConductorFresnel(f0, abs(sun[axis])) * transmittance *
		   (sum * visibility * p.conductor.x * float(map >> 8) / 255.0);
}
// A point source reflected in a planar mirror has a virtual image at its
// reflected position. The incident intensity obeys the inverse square of the
// complete path. A projection into the physical mirror and two visibility
// tests enforce its finite footprint and any intervening occluders.
struct GiReflectedPoint {
	float3 position, power;
	float reach, core, inverseProbability;
	bool moving;
};
static GiReflectedPoint giChooseMirrorPoint(float3 origin, thread const GiLightSampler &sampler,
											constant GiPixelParams &p, thread uint &rng) {
	device const uint *table = sampler.mirrorLights;
	uint placed = p.settings.w > .5 ? table[1] : 0;
	uint2 mask = sampler.moving ? shadeDlMask(*sampler.moving, origin + p.grid.xyz) : uint2(0);
	uint low = popcount(mask.x), dynamic = low + popcount(mask.y);
	if (!(placed | dynamic))
		return {};
	float classes = placed && dynamic ? 2.0 : 1.0;
	if (placed && (!dynamic || giRandom(rng) < .5)) {
		uint selected = min(uint(giRandom(rng) * placed), placed - 1);
		GiLight l = sampler.lights[table[table[2] + selected]];
		return {l.position.xyz, l.power.rgb, 0, 0, classes * placed, false};
	}
	uint rank = min(uint(giRandom(rng) * dynamic), dynamic - 1);
	uint word = rank < low ? 0u : 1u, bits = mask[word];
	if (word)
		rank -= low;
	for (uint i = 0; i < rank; i++)
		bits &= bits - 1;
	constant ShadeDynLight &lamp = sampler.moving->lights[32 * word + ctz(bits)];
	if (any(lamp.pos.xyz - p.grid.xyz < 0) || any(lamp.pos.xyz - p.grid.xyz >= p.grid.w))
		return {};
	return {lamp.pos.xyz - p.grid.xyz,
			lamp.color.rgb * p.moving.rgb * sampler.moving->params.y,
			lamp.pos.w,
			lamp.shape.x,
			classes * dynamic,
			true};
}
struct GiMirrorConnection {
	float3 direction, value;
	float distance;
	uint face;
};
static GiMirrorConnection giMirrorCandidate(float3 origin, float3 n, GiScatter scatter, GiReflectedPoint lamp,
											uint plane, uint rect) {
	uint face = plane & 7u, axis = face / 2, u = (axis + 1) % 3, v = (axis + 2) % 3;
	float coord = float(plane >> 3), sign = (face & 1) ? 1.0 : -1.0;
	if ((origin[axis] - coord) * sign <= .001 || (lamp.position[axis] - coord) * sign <= .001)
		return {};
	float3 virtualPos = lamp.position;
	virtualPos[axis] = 2 * coord - virtualPos[axis];
	float3 connection = virtualPos - origin;
	float t = (coord - origin[axis]) / connection[axis];
	float3 target = origin + t * connection;
	uint4 bounds = uint4(rect, rect >> 7, rect >> 14, rect >> 21) & 127u;
	if (target[u] < bounds.x || target[u] >= bounds.z || target[v] < bounds.y || target[v] >= bounds.w)
		return {};
	float dist = length(connection);
	float3 direction = connection / dist;
	float cosine = dot(n, direction);
	if (cosine <= 0)
		return {};
	float gain;
	if (lamp.moving) {
		float remaining = lamp.reach - SHADE_DL_CUT - dist;
		if (remaining <= 0)
			return {};
		float level = saturate((lamp.reach - max(dist, lamp.core)) / 15.0);
		gain = shadeDlCurve(level) * saturate(remaining);
	} else
		gain = 1.0 / max(dist * dist, .25);
	float unused;
	float3 response = giScatterResponse(origin, n, direction, GiPortalGuide{}, scatter, unused);
	return {direction, lamp.power * response * (cosine * gain), t * dist, face};
}
static float3 giRelayedPoint(float3 origin, float3 n, GiScatter scatter, GiAcceleration scene,
							 device const ushort *faces, GiGrid cells, thread const GiLightSampler &sampler,
							 constant GiPixelParams &p, device const GiGeometry *geometry, thread uint &rng,
							 constant GiAbsorbers &absorbers,
							 intersection_function_table<triangle_data, instancing> alpha,
							 thread float *movingReactivity = nullptr) {
	if (!GI_HAS_MIRROR_POINTS || p.conductor.x <= 0 || !sampler.mirrorLights ||
		(scatter.strength >= 1 && scatter.alpha == 0))
		return 0;
	device const uint *table = sampler.mirrorLights;
	uint planes = table[0];
	if (!planes)
		return 0;
	GiReflectedPoint lamp = giChooseMirrorPoint(origin, sampler, p, rng);
	if (lamp.inverseProbability <= 0 || !any(lamp.power > 0))
		return 0;
	uint count = min(planes, 8u);
	float shift = count == planes ? 0.0 : giRandom(rng);
	GiMirrorConnection chosen = {};
	float selected = 0, total = 0;
	for (uint i = 0; i < count; i++) {
		// At most eight rectangles per vertex. Every stored plane has equal
		// inclusion probability even when the plane count exceeds the budget.
		uint which = min(uint((i + shift) * float(planes) / float(count)), planes - 1);
		GiMirrorConnection c = giMirrorCandidate(origin, n, scatter, lamp, table[4 + 2 * which], table[5 + 2 * which]);
		float weight = dot(c.value, float3(.2126, .7152, .0722));
		if (weight <= 0)
			continue;
		total += weight;
		if (selected == 0 || giRandom(rng) * total < weight) {
			chosen = c;
			selected = weight;
		}
	}
	if (selected <= 0)
		return 0;
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	auto hit = trace.intersect(ray(origin, chosen.direction, .001, chosen.distance + .004), scene, alpha);
	if (hit.type == intersection_type::none || abs(hit.distance - chosen.distance) > .002 ||
		(GI_HAS_ACTORS && sampler.actors->info.y && hit.instance_id == sampler.actors->info.x))
		return 0;
	float3 materialNormal;
	uint side = uint(p.grid.w);
	uint model = 0;
	float2 plantUV = 1e10;
	uint cell = giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, side, materialNormal,
						  &model, hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
	float3 normal = materialNormal;
	if (cells[cell].albedo.w == 3 && dot(normal, -chosen.direction) <= 0)
		normal = -normal;
	if (dot(normal, giFaceNormal(chosen.face)) < .99)
		return 0;
	float3 point = origin + chosen.direction * hit.distance;
	float3 block = float3(cell % side, (cell / side) % side, cell / (side * side));
	uint map = 0;
	float3 f0 = giTexturedMaterial(cells[cell], materialNormal, point - block, sampler.details, sampler.texels, &map,
								   model, plantUV);
	if ((map & 255u) != 255u || (map >> 8) == 0)
		return 0;
	float3 start = point + normal * .002, second = lamp.position - start;
	float remaining = length(second);
	if (remaining <= .003)
		return 0;
	float3 visibility = giLightVisibility(start, second / remaining, remaining, min(.75f, lamp.core), scene,
										  *sampler.actors, cells, side, absorbers, alpha, 0u, nullptr);
	visibility *= giTransmission(origin, chosen.direction, hit.distance, cells, side, absorbers);
	float3 result = chosen.value * visibility * giConductorFresnel(f0, abs(dot(chosen.direction, normal))) *
					(lamp.inverseProbability * float(planes) / float(count) * total / selected * p.conductor.x *
					 float(map >> 8) / 255.0);
	if (movingReactivity && lamp.moving)
		*movingReactivity = max(*movingReactivity, saturate(dot(result, float3(.2126, .7152, .0722))));
	return result;
}

// Return the product of BRDF and cosine divided by the selected mixture PDF.
static float3 giSampleScatter(float3 origin, float3 n, GiPortalGuide aperture, GiScatter scatter, float2 uv,
							  thread uint &rng, thread float3 &direction, thread float &pdf) {
	float weight;
	if (!GI_HAS_CONDUCTORS || scatter.strength <= 0) {
		direction = giGuidedDirection(origin, n, uv, aperture, pdf, weight);
		return weight;
	}
	bool specular = scatter.strength >= 1 || giRandom(rng) < scatter.strength;
	if (specular && scatter.alpha == 0) {
		direction = reflect(-scatter.view, n);
		pdf = -1; // A singular event has no competing finite-area density.
		return giConductorFresnel(scatter.albedo, dot(n, scatter.view));
	}
	direction = specular ? giConductorSample(n, scatter.view, scatter.alpha, uv)
						 : giGuidedDirection(origin, n, uv, aperture, pdf, weight);
	float3 response = giScatterResponse(origin, n, direction, aperture, scatter, pdf);
	return pdf > 0 ? response * (max(dot(n, direction), 0.0) / (GI_PI * pdf)) : float3(0);
}
