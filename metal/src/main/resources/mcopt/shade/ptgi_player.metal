// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The local player's posed model as reflection rays see it (mcopt.shade.ptgi.test.reflections). A primitive structure of
// its own (giPlayerBuild in mcgientities.m), bound only by reflection passes: GI rays never meet it. Its arguments have the
// GiActorArgs layout, so a hit decodes with giActorTriangle; positions are camera-relative, args.grid.xyz moves them into
// the traced volume.
// The traced water mirror's pipeline with the player structure bound (GI_RAY_REFLECT_PLAYER in mcgipixel.m).
constant bool GI_REFLECT_PLAYER [[function_constant(49)]];
struct GiPlayerHit {
	float distance;
	uint geometry, primitive;
	float2 bary;
	bool hit;
};
// Nearest hit along the ray (origin in traced-volume space) before tMax. Texels below the draw's alpha cutoff are holes,
// as the entity cutout function treats them; candidates are resolved here, so no intersection function table is needed.
static GiPlayerHit giPlayerIntersect(float3 origin, float3 direction, float tMin, float tMax,
                                     primitive_acceleration_structure player, device const GiActorArgs &args) {
	GiPlayerHit result = {};
	if (args.info.y == 0) return result;
	intersection_params params;
	params.assume_geometry_type(geometry_type::triangle);
	params.force_opacity(forced_opacity::non_opaque);
	intersection_query<triangle_data> query(ray(origin - args.grid.xyz, direction, tMin, tMax), player, params);
	while (query.next()) {
		if (query.get_candidate_intersection_type() != intersection_type::triangle) continue;
		device const GiActorDraw &d = giActorDraws(args)[query.get_candidate_geometry_id()];
		GiActorTriangle t = giActorTriangle(d, query.get_candidate_primitive_id(), query.get_candidate_triangle_barycentric_coord());
		if (d.skin.sample(giActorSampler, t.uv, level(0)).a * t.tint.a >= d.cutoff)
			query.commit_triangle_intersection();
	}
	if (query.get_committed_intersection_type() != intersection_type::triangle) return result;
	result.hit = true;
	result.distance = query.get_committed_distance();
	result.geometry = query.get_committed_geometry_id();
	result.primitive = query.get_committed_primitive_id();
	result.bary = query.get_committed_triangle_barycentric_coord();
	return result;
}
// The hit's skin colour (linear, tinted) and a normal facing the ray, as giActorSurface gives for entities.
static void giPlayerSurface(device const GiActorArgs &args, thread const GiPlayerHit &hit, float3 direction,
                            thread float3 &normal, thread float3 &albedo) {
	device const GiActorDraw &d = giActorDraws(args)[hit.geometry];
	GiActorTriangle tri = giActorTriangle(d, hit.primitive, hit.bary);
	normal = normalize(cross(tri.position[1] - tri.position[0], tri.position[2] - tri.position[0]));
	if (dot(normal, -direction) < 0) normal = -normal;
	float3 c = float3(d.skin.sample(giActorSampler, tri.uv, level(0)).rgb);
	if (!(d.uv & 0x80000000u)) c = select(c / 12.92, pow((c + .055) / 1.055, 2.4), c > .04045);
	albedo = saturate(c * tri.tint.rgb);
}
