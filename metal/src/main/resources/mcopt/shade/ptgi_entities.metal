// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Tier-2 argument buffer ABI. The vertex pointer addresses an immutable copy of the
// actual pose-transformed game draw. Every geometry in the BLAS corresponds to one skin.
constant bool GI_HAS_ACTORS [[function_constant(5)]];
struct GiActorDraw {
	device const uchar *vertices;
	texture2d<half> skin;
	uint stride, uv;
	int color;
	float cutoff;
};
struct GiActorArgs {
	uint4 info;
	float4 grid; // camera position in local scene space, side length
};
static device const GiActorDraw *giActorDraws(device const GiActorArgs &args) {
	return reinterpret_cast<device const GiActorDraw *>(&args + 1);
}
struct GiActorTriangle {
	float3 position[3];
	float2 uv;
	float4 tint;
};
static GiActorTriangle giActorTriangle(device const GiActorDraw &draw, uint primitive, float2 bary) {
	GiActorTriangle t = {};
	uint3 tri = (primitive & 1u) ? uint3(2, 3, 0) : uint3(0, 1, 2);
	tri += (primitive >> 1u) * 4u;
	float3 weights = float3(1 - bary.x - bary.y, bary.x, bary.y);
	for (uint i = 0; i < 3; i++) {
		device const uchar *v = draw.vertices + tri[i] * draw.stride;
		t.position[i] = float3(*reinterpret_cast<device const packed_float3 *>(v));
		t.uv += float2(*reinterpret_cast<device const packed_float2 *>(v + (draw.uv & 65535u))) * weights[i];
		if (draw.color >= 0)
			t.tint += float4(*reinterpret_cast<device const uchar4 *>(v + draw.color)) * (weights[i] / 255.0);
	}
	if (draw.color < 0) t.tint = 1;
	return t;
}
static constexpr sampler giActorSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
// mcopt.shade.ptgi.test.playerFeet (GI_RAY_PLAYER_FEET in mcgipixel.m): in first person the game draws no feet, so one sees
// the ground they cover. A ray leaving from inside the box under them (camera-relative, after the draw arguments; written by
// giPlayerAddToActors, its first w 1 when set) passes through the player's model, so that ground takes sky, bounce and lamp
// light as if the model were not over it. Other rays, and every other entity, as before.
constant bool GI_PLAYER_FEET_SET [[function_constant(141)]];
constant bool GI_PLAYER_FEET = is_function_constant_defined(GI_PLAYER_FEET_SET) && GI_PLAYER_FEET_SET;
[[intersection(triangle, triangle_data, instancing)]]
bool gi_entity_cutout(float2 bary [[barycentric_coord]], uint primitive [[primitive_id]], uint geometry [[geometry_id]],
                      float distance [[distance]], float3 direction [[direction]], device const GiActorArgs &args [[buffer(1)]]) {
	device const GiActorDraw &d = giActorDraws(args)[geometry];
	GiActorTriangle t = giActorTriangle(d, primitive, bary);
	float3 local = args.grid.xyz + t.position[0] * (1-bary.x-bary.y) + t.position[1] * bary.x + t.position[2] * bary.y;
	if (GI_PLAYER_FEET && geometry - args.info.z < args.info.w) {
		// (where the ray left from, camera-relative: back from the hit along the ray)
		device const float4 *feet = reinterpret_cast<device const float4 *>(giActorDraws(args) + args.info.y);
		float3 at = local - distance * direction - args.grid.xyz;
		if (feet[0].w > 0 && all(at >= feet[0].xyz) && all(at <= feet[1].xyz)) return false;
	}
	// Visible batches can contain models beyond the local voxel volume. Reject those
	// exact intersections before they can sample unrelated local lighting or terrain.
	if (any(local < 0) || any(local >= args.grid.w)) return false;
	return d.skin.sample(giActorSampler, t.uv, level(0)).a * t.tint.a >= d.cutoff;
}
static bool giActorSurface(device const GiActorArgs &args, uint instance, uint geometry, uint primitive, float2 bary,
                           float3 direction, thread float3 &normal, thread float3 &albedo) {
	if (!GI_HAS_ACTORS || args.info.y == 0 || instance != args.info.x) return false;
	device const GiActorDraw &d = giActorDraws(args)[geometry];
	GiActorTriangle tri = giActorTriangle(d, primitive, bary);
	normal = normalize(cross(tri.position[1] - tri.position[0], tri.position[2] - tri.position[0]));
	if (dot(normal, -direction) < 0) normal = -normal;
	float3 c = float3(d.skin.sample(giActorSampler, tri.uv, level(0)).rgb);
	if (!(d.uv & 0x80000000u)) c = select(c / 12.92, pow((c + .055) / 1.055, 2.4), c > .04045);
	albedo = saturate(c * tri.tint.rgb);
	return true;
}
