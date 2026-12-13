// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Traced glass mirror, part of the reflections preview (mcopt.shade.ptgi.test.reflections, sub-switch
// mcopt.shade.ptgi.test.reflections.glass; docs/dev/PTGI_ISOLATION.md). Its own pipeline (GI_GLASS_KERNEL in mcgipixel.m)
// over the trace grid after composition, beside the water mirror's, compiled and dispatched only while both switches are
// on. It reuses the water mirror's ray and light (giReflectTrace, giReflectOnScreen, giReflectShade, and the corner cache
// with its gi_water_reflect_light and gi_water_reflect_resolve passes) and leaves the water mirror's functions and
// texture as they are.
//
// Glass is a medium, not geometry, in the ray scene, and clear glass is not a medium either (zero density), so the cells
// carry no mark for it, and neither does stained glass whose texture leaves no colour to absorb (white, light grey and
// grey: writeGlass skips a zero density). Every cell keeps its block state id in sky.y, though, so a table from Java
// (ShadeGiMaterials.glassIds) gives every glass block state of the game its kind: a byte per state id, bits 0-1 block 1
// or pane 2, bit 2 stained or tinted, bits 4-7 a pane state's arms. Cells that do carry a mark (sky.z 1 a stained or
// tinted block, 3 a stained or waterlogged pane with its arms in sky.w) are read from it first. Nothing in the cells
// changes for this.
//
// Glass bricks. gi_glass_bricks marks, once per published scene, the absorber-sized bricks (4³, 8³ in a 96-block scene)
// that hold any glass, and counts the glass cells in word 0. The march skips unmarked bricks, and the native code skips
// the whole pass while a scene's count reads 0.
//
// Output, at the trace grid:
//   glass (RGBA16F)  rgb the radiance the face mirrors, linear and before exposure and Fresnel (sky included: the GI
//                    environment where the mirrored ray leaves the traced volume, or with reflections.glassSky the
//                    author's sky, written over it by ptgi_glass_sky.metal before anything reads it); a the distance from the eye to the face
//                    along the texel's view ray; all 0 where info is 0
//   info (R8Uint)    0 no glass face on the view ray in front of the opaque scene (or a mirrored hit this pass cannot
//                    light); else bits 0-2 the face + 1 (1..6 for -X,+X,-Y,+Y,-Z,+Z, the face toward the eye) and bit 3 set
//                    for stained or tinted glass, which the translucent pass draws and reflects itself
// gi_glass_blend then mixes the clear faces into the composed frame with Schlick's Fresnel for n = 1.5.
// The glass kinds by block state id: word 0 the number of ids the table covers, then a byte per id (above).
typedef device const uint *GiGlassIds;
struct GiGlassSurface {
	float3 position; // grid-local
	float distance;  // from the eye along the view ray
	uint face;       // 0..5: -X,+X,-Y,+Y,-Z,+Z, facing the eye
	bool stained;
};
static float3 giGlassNormal(uint face) {
	float3 n = 0;
	n[face >> 1] = (face & 1) ? 1 : -1;
	return n;
}
// 0 no glass, 1 a full block, 2 a pane (arms set).
static uint giGlassCell(device const GiCell &c, GiGlassIds ids, thread uint &arms, thread bool &stained) {
	stained = false;
	if (c.sky.z == 1) {
		stained = true;
		return 1;
	}
	if (c.sky.z == 3) {
		arms = uint(c.sky.w) & 15u;
		stained = any(c.albedo.rgb > 0); // a waterlogged clear pane has zero density
		return 2;
	}
	if (c.sky.z != 0 || c.albedo.w != 0 || !(c.sky.y >= 0 && c.sky.y < float(ids[0]))) return 0;
	uint kind = reinterpret_cast<device const uchar *>(ids + 1)[uint(c.sky.y)];
	arms = kind >> 4;
	stained = (kind & 4u) != 0;
	return kind & 3u;
}
// One thread a cell: marks the bricks that hold glass and counts glass cells in word 0 (bricks from word 1).
kernel void gi_glass_bricks(device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
                            GiGlassIds ids [[buffer(21)]], device atomic_uint *bricks [[buffer(22)]],
                            uint i [[thread_position_in_grid]]) {
	uint side = uint(p.grid.w);
	if (i >= side * side * side) return;
	uint arms;
	bool stained;
	if (!giGlassCell(giGrid(cellStorage)[i], ids, arms, stained)) return;
	uint shift = side > 64 ? 3u : 2u;
	uint3 cell = uint3(i % side, (i / side) % side, i / (side * side));
	uint brick = giIndex(cell >> shift, side >> shift);
	atomic_fetch_add_explicit(&bricks[0], 1, memory_order_relaxed);
	atomic_fetch_or_explicit(&bricks[1 + (brick >> 5)], 1u << (brick & 31u), memory_order_relaxed);
}
// Entry distance of the ray into an axis-aligned box (INFINITY: none) and the axis of the entered face.
static float giGlassBoxEntry(float3 o, float3 inverse, float3 lo, float3 hi, thread uint &axis) {
	if (any(inverse == 0 && (o < lo || o >= hi))) return INFINITY;
	float3 a = (lo - o) * inverse, b = (hi - o) * inverse;
	float3 near = select(min(a, b), float3(-INFINITY), inverse == 0), far = select(max(a, b), float3(INFINITY), inverse == 0);
	float entry = max(near.x, max(near.y, near.z)), exit = min(far.x, min(far.y, far.z));
	axis = near.x >= max(near.y, near.z) ? 0u : near.y >= near.z ? 1u : 2u;
	return entry < exit ? entry : INFINITY;
}
// The first glass face the view ray enters in front of the opaque scene: a full block's face crossed from a cell that
// is not glass, or a pane bar's face (the 2/16 bars of giPaneOpticalDepth). Faces where glass meets glass are inside.
// Bricks without glass are crossed in one step; inside a marked brick the walk goes cell by cell.
static bool giGlassSurface(float3 eye, float3 dir, float limit, GiGrid cells, uint side, GiGlassIds ids,
                           device const uint *bricks, thread GiGlassSurface &found) {
	float start = 0, stop = limit;
	float3 inverse;
	for (uint axis = 0; axis < 3; axis++) {
		if (abs(dir[axis]) < 1e-8) {
			if (eye[axis] < 0 || eye[axis] >= float(side)) return false;
			inverse[axis] = 0;
		} else {
			inverse[axis] = 1 / dir[axis];
			float t0 = -eye[axis] * inverse[axis], t1 = (float(side) - eye[axis]) * inverse[axis];
			start = max(start, min(t0, t1));
			stop = min(stop, max(t0, t1));
		}
	}
	if (start >= stop) return false;
	int3 cell = clamp(int3(floor(fma(dir, float3(start), eye))), int3(0), int3(side - 1));
	uint shift = side > 64 ? 3u : 2u;
	int brickSize = 1 << shift;
	uint previous = 0;
	int entered = -1; // the axis crossed into this cell (none for the first)
	for (uint i = 0; i < 3 * side + 3; i++) {
		uint brick = giIndex(uint3(cell) >> shift, side >> shift);
		bool marked = (bricks[1 + (brick >> 5)] & (1u << (brick & 31u))) != 0;
		int3 low = marked ? cell : (cell & ~(brickSize - 1)), high = low + (marked ? 1 : brickSize);
		float3 boundary = float3(select(low, high, dir > 0));
		float3 exits = select(float3(INFINITY), (boundary - eye) * inverse, inverse != 0);
		float next = max(start, min(stop, min(exits.x, min(exits.y, exits.z))));
		uint kind = 0;
		if (marked) {
			device const GiCell &c = cells[giIndex(uint3(cell), side)];
			if (c.albedo.w == 1) return false; // an opaque block: what lies behind it is not seen
			uint arms = 0;
			bool stained;
			kind = giGlassCell(c, ids, arms, stained);
			float t = INFINITY;
			uint face = 0;
			if (kind == 1 && previous == 0 && entered >= 0) {
				t = start;
				face = uint(entered) * 2 + (dir[entered] < 0);
			} else if (kind == 2) {
				float2 center = float2(cell.xz) + 7.0 / 16.0, end = center + 2.0 / 16.0;
				float y0 = float(cell.y), y1 = y0 + 1;
				uint ax, az;
				float tx = giGlassBoxEntry(eye, inverse, float3((arms & 1u) ? float(cell.x) : center.x, y0, center.y),
				                           float3((arms & 2u) ? float(cell.x + 1) : end.x, y1, end.y), ax);
				float tz = giGlassBoxEntry(eye, inverse, float3(center.x, y0, (arms & 4u) ? float(cell.z) : center.y),
				                           float3(end.x, y1, (arms & 8u) ? float(cell.z + 1) : end.y), az);
				uint axis = tx <= tz ? ax : az;
				float entry = min(tx, tz);
				// An entry on the boundary from a glass neighbour continues that neighbour's glass.
				if (entry >= start - 1e-4 && entry <= next && !(previous != 0 && entry <= start + 1e-4)) {
					t = max(entry, start);
					face = axis * 2 + (dir[axis] < 0);
				}
			}
			if (t < INFINITY) {
				if (t >= limit - (.02 + .001 * t)) return false; // the face is the opaque scene's own (a frame texel)
				found.position = fma(dir, float3(t), eye);
				found.distance = t;
				found.face = face;
				found.stained = stained;
				return true;
			}
		}
		previous = kind;
		if (next >= stop) break;
		int axis = exits.x <= min(exits.y, exits.z) ? 0 : exits.y <= exits.z ? 1 : 2;
		// The next cell: past the boundary on the axes that leave, and on the others where the ray is, but never outside the
		// brick or cell just crossed (a ray through an edge or corner would otherwise step back and forth on rounding).
		cell = clamp(int3(floor(fma(dir, float3(next), eye))), low, high - 1);
		cell = select(cell, select(low - 1, high, dir > 0), exits <= next);
		entered = axis;
		if (any(cell < 0) || any(cell >= int(side))) break;
		start = next;
	}
	return false;
}
// The sky the mirrored ray reaches where it leaves the traced volume: the GI environment, the sky the diffuse paths see.
// A ray out through a side has no terrain beyond the near grid here: it takes the sky just above the horizon.
static float3 giGlassSky(float3 direction, constant GiPixelParams &p, texture2d<half> skyEnvironment) {
	float3 d = normalize(float3(direction.x, max(direction.y, .02), direction.z));
	return giEnvironmentLight(p.sky.rgb, d, p.environment.w > 0, skyEnvironment);
}
// An off-screen hit is lit as the water mirror lights its own: emission and sun here, block and indirect light from the
// corner cache (the hit claims its face's four corners and is listed; gi_water_reflect_resolve adds the light later).
kernel void gi_glass_reflect(
    GI_REFLECT_BINDINGS, device atomic_uint *corners [[buffer(17)]], device GiReflectPending *pending [[buffer(18)]],
    device atomic_uint *pendingCount [[buffer(19)]], GiGlassIds ids [[buffer(21)]],
    device const uint *bricks [[buffer(22)]], depth2d<float, access::read> depth [[texture(2)]],
    texture2d<half, access::read> composed [[texture(1)]],
    texture2d<half, access::write> glass [[texture(0)]], texture2d<uint, access::write> info [[texture(3)]],
    primitive_acceleration_structure player [[buffer(23), function_constant(GI_REFLECT_PLAYER)]],
    device const GiActorArgs &playerArgs [[buffer(24), function_constant(GI_REFLECT_PLAYER)]],
    primitive_acceleration_structure actors [[buffer(27), function_constant(GI_REFLECT_ACTORS)]],
    device const GiActorArgs &actorArgs [[buffer(28), function_constant(GI_REFLECT_ACTORS)]],
    constant float4 *actorBounds [[buffer(29), function_constant(GI_REFLECT_ACTORS)]],
    device atomic_uint *skyDraw [[buffer(30)]],
    texture2d<float, access::write> hits [[texture(6), function_constant(GI_MIRROR_HITS)]], GiGlassBlend glassBlend [[buffer(26)]],
    constant GiCacheArgs &cache [[buffer(25), function_constant(GI_CACHE_READ)]],
    uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.zw))) return;
	if (GI_MIRROR_HITS) hits.write(float4(0), xy); // (a hit below writes over it)
	// The texel's view ray and opaque depth as gi_water_reflect takes them, the ray without the jitter (giReflectSteady).
	float2 pixel = (float2(xy) + .5 + frame.sample) * p.screen.xy / p.screen.zw, steady = giReflectSteady(pixel, p);
	uint2 raster = min(uint2(pixel), uint2(p.screen.xy) - 1);
	float4 e = p.invViewProj[2];
	float3 eye = e.xyz / e.w;
	float3 view = normalize(giUnproject(steady, .5, p) - eye);
	float z = depth.read(raster);
	float limit = z > 0 ? dot(giUnproject(steady, z, p) - eye, view) : INFINITY;
	uint side = uint(p.grid.w);
	GiGrid cells = giGrid(cellStorage);
	GiGlassSurface surface;
	if (!bricks[0] || !giGlassSurface(eye - p.grid.xyz, view, limit, cells, side, ids, bricks, surface)) {
		glass.write(half4(0), xy);
		info.write(uint4(0), xy);
		return;
	}
	float3 normal = giGlassNormal(surface.face);
	float3 direction = reflect(view, normal);
	float3 origin = surface.position + .003 * normal;
	GiReflectRay traced = giReflectTrace(origin, direction, scene, alpha, side);
	float reach = traced.kind == 0 ? traced.hit.distance : float(side) * 1.75;
	// An entity nearer than the terrain, as in the water mirror (giReflectActorHit).
	GiPlayerHit mob = {};
	if (GI_REFLECT_ACTORS) mob = giReflectActorHit(origin, direction, reach, actors, actorArgs, actorBounds);
	// The player's own model, as in the water mirror (giReflectPlayer): nearer than the terrain hit, it is the reflection.
	GiReflectHit bodyHit;
	float bodyDistance;
	GiLightSampler bodyLights{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
	                          nullptr, nullptr, nullptr, nullptr, nullptr};
	uint bodySlot;
	if (GI_REFLECT_PLAYER && giReflectPlayer(origin, direction, mob.hit ? min(reach, mob.distance + GI_REFLECT_PLAYER_FIRST) : reach,
	                                         player, playerArgs, cells, side, p, scene, alpha, absorbers, bodyLights,
	                                         (frame.player & 2u) ? 4u : 0u, !(frame.player & 1u), corners, pendingCount, frame,
	                                         bodyHit, bodyDistance, bodySlot)) {
		float3 body = giReflectPlayerQueue(bodyHit, giMirrorThrough(origin, direction, bodyDistance, cells, side, absorbers, glassBlend), xy,
		                                   bodySlot, pending, frame);
		if (frame.player & 1u) body = float3(1, 0, 1) * (2 / (max(.0204, float((frame.player >> 8) & 255u) * .01) * max(gpu[44], 1e-6))); // the placement check
		glass.write(half4(half3(clamp(body, 0.0, 60000.0)), half(min(surface.distance, 60000.0))), xy);
		info.write(uint4((surface.face + 1) | (surface.stained ? 8u : 0u)), xy);
		if (GI_MIRROR_HITS) hits.write(float4(origin + bodyDistance * direction, GI_MIRROR_MODEL), xy);
		return;
	}
	if (GI_REFLECT_ACTORS && mob.hit) {
		float3 seen = giReflectActor(mob, actorArgs, origin, direction, eye, xy, cells, side, p, scene, alpha, absorbers, bodyLights,
		                             corners, pendingCount, pending, frame, gpu, depth, composed, glassBlend);
		glass.write(half4(half3(clamp(seen, 0.0, 60000.0)), half(min(surface.distance, 60000.0))), xy);
		info.write(uint4((surface.face + 1) | (surface.stained ? 8u : 0u)), xy);
		if (GI_MIRROR_HITS) hits.write(float4(origin + mob.distance * direction, GI_MIRROR_MODEL), xy);
		return;
	}
	float3 radiance = 0;
	bool lit = true;
	uint slot = ~0u;
	bool fromCache = false; // (the light cache lit the hit)
	GiReflectHit at;
	float3 transmission = 1;
	float4 identity = 0;
	if (traced.kind == 0) {
		float3 hit = origin + traced.hit.distance * direction, faceNormal;
		uint model = 0;
		float2 plantUV = 1e10;
		uint hitCell = giHitCell(traced.hit.primitive_id, traced.hit.geometry_id, geometry[traced.hit.instance_id], faces, side,
		                         faceNormal, &model, traced.hit.triangle_barycentric_coord, &plantUV, traced.hit.triangle_front_facing);
		float3 shaded;
		lit = frame.onScreen && giReflectOnScreen(hit + p.grid.xyz, dot(faceNormal, direction) < 0 ? faceNormal : -faceNormal,
		                                          eye, frame, p, gpu, depth, composed, shaded);
		transmission = giMirrorThrough(origin, direction, traced.hit.distance, cells, side, absorbers, glassBlend);
		if (!lit) {
			GiLightSampler sampler{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
			                       nullptr, nullptr, nullptr, nullptr, nullptr};
			float footprint = (surface.distance + traced.hit.distance) * 2 / max(p.projection[1][1] * p.screen.w, 1e-6);
			lit = giReflectShade(traced, origin, direction, footprint, faces, cells, side, p, geometry, details, texels,
			                     sampler, scene, alpha, absorbers, at);
			if (lit) {
				shaded = at.radiance;
				// The light cache, as in the water mirror (gi_water_reflect).
				float3 cached;
				fromCache = GI_CACHE_READ && giCacheGather(cache, float3(at.block) + at.local, at.normal, cached);
				if (fromCache)
					shaded += at.albedo * cached;
				else if (frame.paths) {
					bool claimed = true;
					for (uint k = 0; k < 4 && claimed; k++) {
						float unused;
						claimed = giReflectClaim(corners, giReflectCorner(at.block, at.face, at.local, k, unused), frame.corners - 1);
					}
					if (claimed) slot = atomic_fetch_add_explicit(pendingCount, 1, memory_order_relaxed);
				}
				if (slot >= frame.pending && !fromCache) shaded += at.ambient; // P1's sky term where the corner cache is off or full
			}
		}
		if (lit) radiance = shaded * transmission;
		identity = float4(hit, giMirrorHitFace(dot(faceNormal, direction) < 0 ? faceNormal : -faceNormal, cells[hitCell]));
	} else {
		float3 toBoundary = select(origin, float(side) - origin, direction >= 0.0);
		float3 exits = max(toBoundary, 0.0) / max(abs(direction), 1e-7);
		float exit = min(exits.x, min(exits.y, exits.z));
		float3 through = giMirrorThrough(origin, direction, exit, cells, side, absorbers, glassBlend);
		if (frame.glassSky) {
			// the author's sky follows (ptgi_glass_sky.metal): the transmission, the distance negative to mark the texel,
			// and the sky pass's indirect draw given its triangle
			glass.write(half4(half3(through), -half(min(surface.distance, 60000.0))), xy);
			info.write(uint4((surface.face + 1) | (surface.stained ? 8u : 0u)), xy);
			atomic_store_explicit(&skyDraw[0], 3u, memory_order_relaxed);
			atomic_store_explicit(&skyDraw[1], 1u, memory_order_relaxed);
			return;
		}
		radiance = giGlassSky(direction, p, skyEnvironment) * through;
	}
	if (!lit) {
		glass.write(half4(0), xy);
		info.write(uint4(0), xy);
		return;
	}
	if (slot < frame.pending)
		pending[slot] = GiReflectPending{float4(at.local, as_type<float>(at.face)), float4(at.albedo * transmission, 0), xy,
		                                 uint2(at.block.x | (at.block.y << 7) | (at.block.z << 14), 0)};
	glass.write(half4(half3(clamp(radiance, 0.0, 60000.0)), half(min(surface.distance, 60000.0))), xy);
	info.write(uint4((surface.face + 1) | (surface.stained ? 8u : 0u)), xy);
	if (GI_MIRROR_HITS && traced.kind == 0) hits.write(identity, xy);
}
// Half grid (mcopt.shade.ptgi.test.reflections.glassScale=2): gi_glass_reflect runs over a grid of half the trace grid's
// width and height (its own GiPixelParams with screen.zw halved, its own textures and corner-cache entries), and this pass
// brings it to the trace grid. Each trace texel finds its own glass face, from the half texels around it where they agree
// and the cells confirm it (giGlassFromNeighbours), else by walking its own view ray through the cells, so which texels are
// glass, their face, stained bit and distance are the full grid's: no reflection reaches a texel that shows the frame,
// a wall or what lies before the glass. Only the mirrored radiance comes from the half grid, bilinear over the four nearest
// half texels whose face is this texel's and lies on its plane (so it does not cross from a block face to a pane bar, or
// between parallel faces); with none of those, the nearest half texel of the same face code in the 3x3 around, else no
// reflection. The reflected image is a half-grid image, softened rather than stepped where it changes. With the mirrors'
// history (function constant 120, the pass's second pipeline) it also writes an estimate of each texel's hit for the history
// at the trace grid: this texel's face point along its own mirrored ray, as far as the heaviest half texel's hit was from its
// face point, and that hit's face (without the emitting mark: the light here mixes the half texels around it).
// The trace texel's glass face from the four half texels around it, without the cell march: when all four found a face
// with the same code on the same plane (block faces lie on whole blocks, pane bar faces on sixteenths), this texel's ray
// meets that plane where the march would put it, and the cells there confirm it: for a block face, glass of that kind in
// the cell behind the face and no glass in front of it; for a pane, the bar entry the march itself computes in that cell,
// not on the cell's boundary. The opaque depth rules as in the march (a frame texel has no glass). Anything else (the
// half texels disagree, a block edge, a hole in the wall) returns false and the caller walks the cells.
static bool giGlassFromNeighbours(float3 eye, float3 dir, float limit, GiGrid cells, uint side, GiGlassIds ids,
                                  constant GiPixelParams &p, texture2d<half, access::read> coarse,
                                  texture2d<uint, access::read> coarseInfo, uint2 xy, thread GiGlassSurface &found) {
	int2 grid = int2(coarse.get_width(), coarse.get_height());
	float2 tp = (float2(xy) + .5) * .5 - .5;
	int2 first = int2(floor(tp));
	float4 c = p.invViewProj[2];
	float3 camera = c.xyz / c.w;
	uint code = 0;
	float plane = 0;
	for (int i = 0; i < 4; i++) {
		int2 q = clamp(first + int2(i & 1, i >> 1), int2(0), grid - 1);
		uint other = coarseInfo.read(uint2(q)).r;
		if (other == 0 || (i && other != code)) return false;
		code = other;
		uint axis = ((code & 7u) - 1) >> 1;
		float3 ray = normalize(giUnproject(giReflectSteady((float2(q) + .5) * p.screen.xy / float2(grid), p), .5, p) - camera);
		float at = round((eye[axis] + ray[axis] * float(coarse.read(uint2(q)).a)) * 16) / 16;
		if (i && at != plane) return false;
		plane = at;
	}
	uint face = (code & 7u) - 1, axis = face >> 1;
	bool stained = (code & 8u) != 0;
	if (abs(dir[axis]) < 1e-8) return false;
	float3 normal = giGlassNormal(face);
	float t = (plane - eye[axis]) * (1 / dir[axis]);
	if (!(t > 0)) return false;
	float3 hit = fma(dir, float3(t), eye);
	int3 behind = int3(floor(hit - .001 * normal)), before = int3(floor(hit + .001 * normal));
	if (any(behind < 0) || any(behind >= int(side)) || any(before < 0) || any(before >= int(side))) return false;
	uint arms = 0;
	bool kindStained;
	uint kind = giGlassCell(cells[giIndex(uint3(behind), side)], ids, arms, kindStained);
	if (kind == 0 || kindStained != stained) return false;
	// on another axis's cell boundary (a block edge) the march may enter by another face: let it decide
	if (any(abs(hit - round(hit)) < 1e-4 && abs(normal) < .5)) return false;
	if (kind == 1) {
		uint unusedArms;
		bool unusedStained;
		if (fract(plane) != 0 || giGlassCell(cells[giIndex(uint3(before), side)], ids, unusedArms, unusedStained) != 0 ||
		    cells[giIndex(uint3(before), side)].albedo.w == 1)
			return false;
	} else {
		float3 inverse = select(float3(0), 1 / dir, abs(dir) >= 1e-8);
		int3 cell = behind;
		float2 center = float2(cell.xz) + 7.0 / 16.0, end = center + 2.0 / 16.0;
		float y0 = float(cell.y), y1 = y0 + 1;
		uint ax, az;
		float tx = giGlassBoxEntry(eye, inverse, float3((arms & 1u) ? float(cell.x) : center.x, y0, center.y),
		                           float3((arms & 2u) ? float(cell.x + 1) : end.x, y1, end.y), ax);
		float tz = giGlassBoxEntry(eye, inverse, float3(center.x, y0, (arms & 4u) ? float(cell.z) : center.y),
		                           float3(end.x, y1, (arms & 8u) ? float(cell.z + 1) : end.y), az);
		uint entered = tx <= tz ? ax : az;
		float entry = min(tx, tz);
		float3 point = fma(dir, float3(entry), eye);
		// the march's own entry, on this face, inside the cell and not on its boundary (where a glass neighbour may continue it)
		if (!(entry < INFINITY) || entered != axis || (dir[axis] < 0) != (face & 1u) ||
		    any(abs(point - round(point)) < 1e-4 && abs(normal) < .5))
			return false;
		t = entry;
	}
	if (t >= limit - (.02 + .001 * t)) return false; // (the march returns no glass there either; let it say so)
	found.position = fma(dir, float3(t), eye);
	found.distance = t;
	found.face = face;
	found.stained = stained;
	return true;
}
// Whether a mirrored ray from origin (grid-local) leaves the traced volume without meeting a solid block (a cell walk, no
// models or entities): the upsample's test of where a texel's mirror ends, at an edge between the sky and what it hits.
static bool giGlassMirrorOpen(float3 origin, float3 dir, GiGrid cells, uint side) {
	int3 cell = int3(floor(origin)), step = int3(sign(dir));
	float3 inverse = 1 / select(dir, float3(1e-12), abs(dir) < 1e-12);
	float3 next = (float3(cell) + select(float3(0), float3(1), dir > 0) - origin) * inverse, delta = abs(inverse);
	for (uint i = 0; i < 3 * side + 3; i++) {
		if (any(cell < 0) || any(cell >= int(side))) return true;
		if (cells[giIndex(uint3(cell), side)].albedo.w == 1) return false;
		uint axis = next.x < next.y ? (next.x < next.z ? 0 : 2) : (next.y < next.z ? 1 : 2);
		next[axis] += delta[axis];
		cell[axis] += step[axis];
	}
	return true;
}
kernel void gi_glass_upsample(device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
                              GiGlassIds ids [[buffer(21)]], device const uint *bricks [[buffer(22)]],
                              depth2d<float, access::read> depth [[texture(2)]],
                              texture2d<half, access::read> coarse [[texture(4)]], texture2d<uint, access::read> coarseInfo [[texture(5)]],
                              texture2d<half, access::write> glass [[texture(0)]], texture2d<uint, access::write> info [[texture(3)]],
                              texture2d<float, access::read> hits [[texture(6), function_constant(GI_MIRROR_HITS)]],
                              texture2d<float, access::write> hitsOut [[texture(7), function_constant(GI_MIRROR_HITS)]],
                              uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.zw))) return;
	float2 pixel = (float2(xy) + .5) * p.screen.xy / p.screen.zw, steady = giReflectSteady(pixel, p);
	uint2 raster = min(uint2(pixel), uint2(p.screen.xy) - 1);
	float4 e = p.invViewProj[2];
	float3 eye = e.xyz / e.w;
	float3 view = normalize(giUnproject(steady, .5, p) - eye);
	float z = depth.read(raster);
	float limit = z > 0 ? dot(giUnproject(steady, z, p) - eye, view) : INFINITY;
	uint side = uint(p.grid.w);
	GiGlassSurface surface;
	GiGrid cells = giGrid(cellStorage);
	if (!bricks[0] || (!giGlassFromNeighbours(eye - p.grid.xyz, view, limit, cells, side, ids, p, coarse, coarseInfo, xy, surface) &&
	                   !giGlassSurface(eye - p.grid.xyz, view, limit, cells, side, ids, bricks, surface))) {
		if (GI_MIRROR_HITS) hitsOut.write(float4(0), xy);
		glass.write(half4(0), xy);
		info.write(uint4(0), xy);
		return;
	}
	uint code = (surface.face + 1) | (surface.stained ? 8u : 0u), axis = surface.face >> 1;
	float plane = surface.position[axis];
	int2 grid = int2(coarse.get_width(), coarse.get_height());
	float2 tp = (float2(xy) + .5) * .5 - .5;
	int2 first = int2(floor(tp));
	float2 f = tp - float2(first);
	float3 sum = 0;
	float weights = 0;
	float heaviest = 0;
	float4 estimate = 0; // (with the history) this texel's hit, from the heaviest half texel's mirrored length
	// The half texels that see this texel's face on its plane, then, where their light differs by half or more (an edge
	// of what the mirror shows: a wall against the sky and its glint), only those whose mirrored ray ends as this texel's
	// own does, the open sky or a block (giGlassMirrorOpen): the edge then follows the trace grid, not the half grid's steps.
	float4 taps[4];
	float3 rays[4];
	int2 cells4[4];
	float tapWeight[4];
	int count = 0;
	float3 low = INFINITY, high = 0;
	for (int i = 0; i < 4; i++) {
		int2 offset = int2(i & 1, i >> 1), q = clamp(first + offset, int2(0), grid - 1);
		float weight = (offset.x ? f.x : 1 - f.x) * (offset.y ? f.y : 1 - f.y);
		if (weight <= 0 || coarseInfo.read(uint2(q)).r != code) continue;
		half4 t = coarse.read(uint2(q));
		// the half texel's face point, on its own view ray, against this texel's plane
		float2 at = giReflectSteady((float2(q) + .5) * p.screen.xy / float2(grid), p);
		float3 ray = normalize(giUnproject(at, .5, p) - eye);
		float distance = float(t.a);
		if (abs(eye[axis] - p.grid[axis] + ray[axis] * distance - plane) > .02 + .002 * distance) continue;
		taps[count] = float4(t);
		rays[count] = ray;
		cells4[count] = q;
		tapWeight[count] = weight;
		low = min(low, float3(t.rgb));
		high = max(high, float3(t.rgb));
		count++;
	}
	uint keep = 15u;
	// (with the history's half-grid hits, a half texel's ray ended in the open where it has no hit: only an edge between
	// those and hits needs the walk, and only this texel's own)
	uint opens = 0;
	if (GI_MIRROR_HITS)
		for (int i = 0; i < count; i++) opens |= hits.read(uint2(cells4[i])).w < 1 ? 1u << i : 0u;
	bool edge = GI_MIRROR_HITS ? count > 1 && opens != 0 && opens != (1u << count) - 1 : count > 1 && any(high > 1.5 * low + 1e-3);
	if (edge) {
		float3 normal = giGlassNormal(surface.face);
		bool open = giGlassMirrorOpen(surface.position + .003 * normal, reflect(view, normal), cells, side);
		uint same = 0;
		for (int i = 0; i < count; i++) {
			float3 point = eye - p.grid.xyz + rays[i] * taps[i].a + .003 * normal;
			bool tapOpen = GI_MIRROR_HITS ? (opens >> i) & 1u : giGlassMirrorOpen(point, reflect(rays[i], normal), cells, side);
			if (tapOpen == open) same |= 1u << i;
		}
		if (same) keep = same;
		else {
			// none of the four ends as this texel's ray does: the nearest half texel in the 3x3 around that does
			int2 centre = clamp(int2(round(tp)), int2(0), grid - 1);
			float best = INFINITY;
			for (int dy = -1; dy <= 1; dy++)
				for (int dx = -1; dx <= 1; dx++) {
					int2 q = clamp(centre + int2(dx, dy), int2(0), grid - 1);
					float d = length(float2(q) - tp);
					if (d >= best || coarseInfo.read(uint2(q)).r != code) continue;
					half4 t = coarse.read(uint2(q));
					float3 ray = normalize(giUnproject(giReflectSteady((float2(q) + .5) * p.screen.xy / float2(grid), p), .5, p) - eye);
					if (abs(eye[axis] - p.grid[axis] + ray[axis] * float(t.a) - plane) > .02 + .002 * float(t.a)) continue;
					float3 point = eye - p.grid.xyz + ray * float(t.a) + .003 * normal;
					bool tapOpen = GI_MIRROR_HITS ? hits.read(uint2(q)).w < 1 : giGlassMirrorOpen(point, reflect(ray, normal), cells, side);
					if (tapOpen != open) continue;
					best = d;
					taps[0] = float4(t);
					rays[0] = ray;
					cells4[0] = q;
					tapWeight[0] = 1;
				}
			if (best < INFINITY) {
				count = 1;
				keep = 1u;
			}
		}
	}
	for (int i = 0; i < count; i++) {
		if (!(keep & (1u << i))) continue;
		float weight = tapWeight[i];
		sum += taps[i].rgb * weight;
		weights += weight;
		if (GI_MIRROR_HITS && weight > heaviest) {
			heaviest = weight;
			float4 other = hits.read(uint2(cells4[i]));
			if (other.w >= 1) {
				float reflected = length(other.xyz - (eye - p.grid.xyz + rays[i] * taps[i].a));
				estimate = float4(surface.position + reflect(view, giGlassNormal(surface.face)) * reflected,
				                  other.w < GI_MIRROR_MODEL ? fmod(other.w - 1, 6.0) + 1 : other.w);
			} else
				estimate = 0;
		}
	}
	if (GI_MIRROR_HITS) hitsOut.write(estimate, xy);
	if (weights <= 0) {
		int2 centre = clamp(int2(round(tp)), int2(0), grid - 1);
		float best = INFINITY;
		for (int dy = -1; dy <= 1; dy++)
			for (int dx = -1; dx <= 1; dx++) {
				int2 q = clamp(centre + int2(dx, dy), int2(0), grid - 1);
				float d = length(float2(q) - tp);
				if (d >= best || coarseInfo.read(uint2(q)).r != code) continue;
				best = d;
				sum = float3(coarse.read(uint2(q)).rgb);
				weights = 1;
			}
	}
	if (weights <= 0) {
		glass.write(half4(0), xy);
		info.write(uint4(0), xy);
		return;
	}
	glass.write(half4(half3(sum / weights), half(min(surface.distance, 60000.0))), xy);
	info.write(uint4(code), xy);
}
// The glass mirror's history (giMirrorHistory in ptgi_water_reflections.metal), over the trace grid: at the full grid
// after the corner cache's resolve and before the author's sky is drawn over the texels marked for it (ptgi_glass_sky.metal),
// at the half grid after gi_glass_upsample, whose estimate of each texel's hit it reads. The player's model and entities
// keep none, nor do texels showing the sky (a function of the direction alone, the GI's or the author's).
kernel void gi_glass_history(constant GiPixelParams &p [[buffer(3)]], constant GiMirrorHistoryFrame &h [[buffer(16)]],
                             texture2d<half, access::read> glass [[texture(0)]], texture2d<uint, access::read> info [[texture(3)]],
                             texture2d<float, access::read> hits [[texture(6)]], texture2d<float, access::read> hitsBefore [[texture(7)]],
                             texture2d<half, access::read> before [[texture(8)]], texture2d<half, access::write> after [[texture(9)]],
                             uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.zw))) return;
	uint code = info.read(xy).r;
	float4 hit = hits.read(xy);
	half4 current = glass.read(xy);
	if (code == 0 || current.a <= 0 || hit.w < 1 || hit.w >= GI_MIRROR_MODEL) {
		after.write(half4(0), xy);
		return;
	}
	float2 pixel = (float2(xy) + .5) * p.screen.xy / p.screen.zw;
	float4 e = p.invViewProj[2];
	float3 eye = e.xyz / e.w;
	float3 view = normalize(giUnproject(giReflectSteady(pixel, p), .5, p) - eye);
	float3 low, high;
	giMirrorRange(glass, hits, xy, hit.w, low, high);
	float4 kept = giMirrorHistory(p, h, xy, float3(current.rgb), eye, view, float(current.a), giGlassNormal((code & 7u) - 1), hit,
	                              low, high, hitsBefore, before);
	after.write(half4(kept), xy);
}
// The glass mirror's corner light, sized by what was claimed. The water mirror's light pass launches a thread for every
// path of every slot of the table (262,144 at 8 paths) and most return at once; here gi_glass_corner_list lists the claimed
// slots, gi_glass_corner_sizes turns their count (and the listed texels') into indirect dispatch sizes, and
// gi_glass_reflect_light traces each listed corner's paths into the same place of the same buffer with the same seeds as
// gi_water_reflect_light, so the light, and the resolve after it, are the same bit for bit.
// listed: word 0 the claimed slots, words 1-3 the light pass's threadgroups (of 64), words 4-6 the resolve's.
kernel void gi_glass_corner_list(constant GiReflectFrame &frame [[buffer(16)]], device const uint *corners [[buffer(17)]],
                                 device atomic_uint *listed [[buffer(25)]], device uint *list [[buffer(26)]],
                                 uint slot [[thread_position_in_grid]]) {
	if (slot >= frame.corners || !corners[slot]) return;
	list[atomic_fetch_add_explicit(&listed[0], 1, memory_order_relaxed)] = slot;
}
kernel void gi_glass_corner_sizes(constant GiReflectFrame &frame [[buffer(16)]], device const uint *pendingCount [[buffer(19)]],
                                  device uint *listed [[buffer(25)]], uint id [[thread_position_in_grid]]) {
	if (id) return;
	listed[1] = (listed[0] * max(frame.paths, 1u) + 63) / 64;
	listed[2] = listed[3] = 1;
	listed[4] = (min(pendingCount[0], frame.pending) + 63) / 64;
	listed[5] = listed[6] = 1;
}
kernel void gi_glass_reflect_light(GI_REFLECT_BINDINGS, device const uint *corners [[buffer(17)]],
                                   device float4 *cornerPaths [[buffer(20)]], device const uint *listed [[buffer(25)]],
                                   device const uint *list [[buffer(26)]], uint id [[thread_position_in_grid]]) {
	uint paths = max(frame.paths, 1u), index = id / paths;
	if (index >= listed[0]) return;
	uint slot = list[index], path = id - index * paths;
	GiLightSampler sampler{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
	                       nullptr, nullptr, nullptr, nullptr, nullptr};
	float3 light = giReflectCornerPath(corners[slot], path, faces, giGrid(cellStorage), uint(p.grid.w), p, geometry, details,
	                                   texels, sampler, scene, alpha, absorbers, worldOrigin);
	cornerPaths[slot * paths + path] = float4(light, 1);
}
// Schlick's approximation for glass (n = 1.5, F0 = .04), as shadeGlossy.
static float giGlassFresnel(float cosine) {
	float m = 1 - saturate(cosine), m2 = m * m;
	return .04 + .96 * m2 * m2 * m;
}
// mcopt.shade.ptgi.test.refraction (function constant 69, the blend's second pipeline, built only while that switch is on
// with the glass mirror): what is seen through full glass blocks shifts as a slab shifts it (giSlabExit's rule, n from the
// surface table). The view ray enters the face, bends, crosses the run of full glass blocks behind it and leaves parallel
// to how it came, displaced sideways; panes (2/16 thick: a shift under a twentieth of a block) are left alone.
constant bool GI_GLASS_REFRACT_SET [[function_constant(69)]];
constant bool GI_GLASS_REFRACT = is_function_constant_defined(GI_GLASS_REFRACT_SET) && GI_GLASS_REFRACT_SET;
// The sideways displacement (perpendicular to view) of the eye's ray (grid-local eye) that enters the full glass block at
// the face about approximate along it (whose normal faces the eye) and leaves the run of full blocks behind it; 0 for a pane or no glass.
static float3 giGlassSlabShift(float3 eye, float approximate, float3 view, float3 normal, GiGrid cells, uint side, GiGlassIds ids) {
	// (the face's distance is a half float: the entry from the block face's own plane, a whole block coordinate)
	uint axis = normal.x != 0 ? 0 : normal.y != 0 ? 1 : 2;
	float plane = round(eye[axis] + view[axis] * approximate);
	if (abs(view[axis]) < 1e-6) return 0;
	float3 entry = eye + view * ((plane - eye[axis]) / view[axis]);
	float3 t = giRefract(view, normal, 1 / giMediumIndex(GI_SURFACE_GLASS)).direction;
	float3 o = entry + t * 1e-3;
	int3 cell = int3(floor(o));
	float3 inverse = select(float3(INFINITY), 1 / t, abs(t) > 1e-8);
	float travelled = 0;
	for (uint i = 0; i < 16; i++) {
		if (any(cell < 0) || any(cell >= int(side))) break;
		uint arms = 0;
		bool stained;
		if (giGlassCell(cells[giIndex(uint3(cell), side)], ids, arms, stained) != 1) break;
		float3 boundary = float3(select(cell, cell + 1, t > 0));
		float3 exits = select(float3(INFINITY), (boundary - o) * inverse, abs(t) > 1e-8);
		travelled = min(exits.x, min(exits.y, exits.z));
		cell += select(int3(0), select(int3(-1), int3(1), t > 0), exits <= travelled);
	}
	if (travelled <= 0) return 0;
	float3 d = t * (travelled + 1e-3);
	return d - view * dot(d, view);
}
// Clear glass is cutout geometry of the opaque pass: its see-through pixels hold the scene behind it, so no translucent
// fragment ever runs for it. After composition this pass mixes the mirrored radiance into those pixels with Fresnel,
// scene (1 - F) + F reflection. The trace texels around the pixel count when their face is clear glass in front of what
// the pixel itself shows (frame texels and anything before the glass keep the frame); at least half the bilinear weight
// must agree, the face is the heaviest tap's, and F follows the pixel's own view ray. least: the look option's least
// reflectance in percent (mcopt.shade.ptgi.test.reflections.strength, as for water; 0 the physical Fresnel).
fragment float4 gi_glass_blend(GiFullscreen in [[stage_in]], constant GiPixelParams &p [[buffer(0)]],
                               constant float *gpu [[buffer(1)]], constant uint &least [[buffer(2)]], float4 base [[color(0)]],
                               texture2d<half, access::read> glass [[texture(0)]],
                               texture2d<uint, access::read> info [[texture(1)]],
                               depth2d<float, access::read> depth [[texture(2)]],
                               texture2d<half> behindCopy [[texture(3), function_constant(GI_GLASS_REFRACT)]],
                               device const uint *cellStorage [[buffer(3), function_constant(GI_GLASS_REFRACT)]],
                               GiGlassIds ids [[buffer(4), function_constant(GI_GLASS_REFRACT)]],
                               constant float4x4 &viewProj [[buffer(5), function_constant(GI_GLASS_REFRACT)]]) {
	uint2 xy = uint2(in.position.xy);
	float2 pixel = float2(xy) + .5;
	float4 e = p.invViewProj[2];
	float3 eye = e.xyz / e.w;
	float3 view = normalize(giUnproject(pixel, .5, p) - eye);
	float z = depth.read(xy);
	float opaque = z > 0 ? dot(giUnproject(pixel, z, p) - eye, view) : INFINITY;
	float2 grid = p.screen.zw;
	float2 tp = pixel * grid / p.screen.xy - .5;
	int2 first = int2(floor(tp));
	float2 f = tp - float2(first);
	float3 sum = 0;
	float weights = 0, heaviest = 0, faceDistance = 0;
	uint face = 0;
	for (int i = 0; i < 4; i++) {
		int2 offset = int2(i & 1, i >> 1);
		uint2 q = uint2(clamp(first + offset, int2(0), int2(grid) - 1));
		float weight = (offset.x ? f.x : 1 - f.x) * (offset.y ? f.y : 1 - f.y);
		uint code = info.read(q).r;
		if (weight <= 0 || code == 0 || (code & 8u)) continue;
		half4 t = glass.read(q);
		float distance = float(t.a);
		if (distance >= opaque - (.02 + .002 * distance)) continue;
		sum += float3(t.rgb) * weight;
		weights += weight;
		if (weight > heaviest) {
			heaviest = weight;
			face = (code & 7u) - 1;
			faceDistance = distance;
		}
	}
	if (weights < .5) discard_fragment();
	float fresnel = max(giGlassFresnel(abs(dot(view, giGlassNormal(face)))), min(float(least) * .01, 1.0));
	float3 reflection = sum / weights * gpu[44];
	float3 behind = base.rgb;
	if (GI_GLASS_REFRACT && opaque < INFINITY) {
		// The parallel ray, eye + shift along view: the point behind where the straight one met the scene, moved by the
		// shift, then once more along that ray at the raster depth where it lands; the copy of the frame read there, if what
		// it shows lies behind the glass.
		float3 shift = giGlassSlabShift(eye - p.grid.xyz, faceDistance, view, giGlassNormal(face), giGrid(cellStorage), uint(p.grid.w), ids);
		if (any(shift != 0)) {
			float3 x = eye + view * opaque + shift;
			float2 q = 0;
			bool seen = false;
			for (int k = 0; k < 2; k++) {
				float4 clip = viewProj * float4(x, 1);
				if (clip.w <= 1e-6) break;
				q = (clip.xy / clip.w * .5 + .5) * p.screen.xy;
				if (any(q < .5) || any(q > p.screen.xy - .5)) break;
				float zq = depth.read(uint2(q));
				if (zq <= 0) break;
				float along = dot(giUnproject(q, zq, p) - eye - shift, view);
				seen = along > faceDistance + .05;
				x = eye + shift + view * along;
			}
			if (seen) behind = float3(behindCopy.sample(sampler(filter::linear), q / float2(behindCopy.get_width(), behindCopy.get_height())).rgb);
		}
	}
	return float4(clamp(mix(behind, reflection, fresnel), 0.0, 60000.0), base.a);
}
