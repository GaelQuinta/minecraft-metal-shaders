// Copyright 2026 mcopt-shade contributors. Apache-2.0.
static float3 giEntityTranslation(float3 position, constant GiPixelParams &p) {
	for (uint i = 0; i < min(p.movers.x, 32u); i++) {
		if (all(position >= p.moverBounds[3*i].xyz) && all(position <= p.moverBounds[3*i + 1].xyz))
			return p.moverBounds[3*i + 2].xyz;
	}
	return 0;
}
// The previous visible surface must agree before camera/object reprojection can reuse its radiance.
// Keep a coarse normal and material identity, plus half-precision reversed depth. Zero marks terrain.
// mcopt.shade.ptgi.test.entityShade (GI_RAY_ACTOR_SHADE in mcgipixel.m, the option "Fast player shadows", off by default;
// function constant 140, the diffuse trace only, and only with traced entities and their history). A placed light's samples carry no signature bit (they land
// on a different light or point each frame), so a moving body's shadow from it used to come in at the history's rate. The
// signal here does not wait for a sample: for each body that moved since last frame (the game's movers, the entities whose
// place changed, from moverBounds; the player's model in the trace, moverBounds[64..76].w, set natively while it moved) the
// native side lists the GI_ACTOR_LAMPS placed lights near it that light the most (giActorShadeMovers, after the footprint
// box in the actor arguments). Where the segments from a receiver to one of them meet the body's box now in a different
// number than last frame, that lamp's shadow of it arrived, left or moved: the receiver's history is shortened by the share
// of its light that changed (giActorShadowsMoved), and starts anew (reactivity 1, seeded from its surface's fresh rays) only
// where that share is large. A still scene has no mover, so nothing changes there; a game mover that only animates in place
// does not change place, so it is no mover either (the player's model is one whenever its vertices change, its box then
// changing with its limbs).
constant bool GI_ACTOR_SHADE_SET [[function_constant(140)]];
constant bool GI_ACTOR_SHADE = is_function_constant_defined(GI_ACTOR_SHADE_SET) && GI_ACTOR_SHADE_SET;
constant float GI_ACTOR_REACH = 16;
constant uint GI_ACTOR_LAMPS = 4, GI_ACTOR_LAMP_SLOTS = 33;
// How much a moved body changed a receiver's light (see giActorReactivity): GI_ACTOR_LEFT, and the longest history it
// keeps, the settled limit's top (gi_filter_temporal), GI_ACTOR_LONGEST.
constant float GI_ACTOR_LEFT = .1, GI_ACTOR_LONGEST = 320;
static bool giLampSight(float3 from, float3 to, int3 target, GiGrid cells, int side);
static bool giSegmentMeetsBox(float3 from, float3 to, float3 lo, float3 hi) {
	float3 d = to - from, inverse = 1 / select(d, float3(1e-9), abs(d) < 1e-9);
	float3 t0 = (lo - from) * inverse, t1 = (hi - from) * inverse;
	float enter = max3(min(t0.x, t1.x), min(t0.y, t1.y), min(t0.z, t1.z)), leave = min3(max(t0.x, t1.x), max(t0.y, t1.y), max(t0.z, t1.z));
	return leave >= max(enter, 0.0) && enter <= 1;
}
// Mover slot m's box this frame and last: the game's movers first (moverBounds, the step since last frame in the third
// lane), then the player's model in the trace in the last slot (moverBounds[64..76].w, set natively while it moved). False
// for a slot that holds no mover or whose boxes are beyond GI_ACTOR_REACH of camera-relative point at.
static bool giActorSlot(constant GiPixelParams &p, uint m, float3 at, thread float3 &lo, thread float3 &hi, thread float3 &lastLo,
                        thread float3 &lastHi) {
	if (m < min(p.movers.x, 32u)) {
		lo = p.moverBounds[3*m].xyz, hi = p.moverBounds[3*m + 1].xyz;
		lastLo = lo - p.moverBounds[3*m + 2].xyz, lastHi = hi - p.moverBounds[3*m + 2].xyz;
	} else if (m == GI_ACTOR_LAMP_SLOTS - 1 && p.moverBounds[76].w > 0) {
		lo = float3(p.moverBounds[70].w, p.moverBounds[71].w, p.moverBounds[72].w);
		hi = float3(p.moverBounds[73].w, p.moverBounds[74].w, p.moverBounds[75].w);
		lastLo = float3(p.moverBounds[64].w, p.moverBounds[65].w, p.moverBounds[66].w);
		lastHi = float3(p.moverBounds[67].w, p.moverBounds[68].w, p.moverBounds[69].w);
	} else return false;
	return all(at >= min(lo, lastLo) - GI_ACTOR_REACH) && all(at <= max(hi, lastHi) + GI_ACTOR_REACH);
}
// A placed lamp is a block or a model within one: its centre and the middles of its six faces, so that a penumbra that moved
// counts as well. The bits of the spots whose segment from at meets the box; a lamp's change at a receiver is the change
// in their number.
static uint giActorSpots(float3 at, float3 lamp, float3 lo, float3 hi) {
	const float3 spots[7] = {float3(0), float3(.45, 0, 0), float3(-.45, 0, 0), float3(0, .45, 0), float3(0, -.45, 0), float3(0, 0, .45), float3(0, 0, -.45)};
	uint bits = 0;
	for (uint j = 0; j < 7; j++) bits |= giSegmentMeetsBox(at, lamp + spots[j], lo, hi) ? 1u << j : 0u;
	return bits;
}
// How much a moved body changed a receiver's light, as a share of that light, turned into a reactivity (giActorShadowsMoved).
// A share s keeps a history of about GI_ACTOR_LEFT / s frames, so that what the history still holds from before is about
// GI_ACTOR_LEFT of the light, and one over GI_ACTOR_LEFT starts anew; a share that keeps GI_ACTOR_LONGEST or more changes
// nothing. The filter's history under a reactivity r is mix(80, 2, r) frames with the camera still (gi_filter_temporal),
// so r is set for that up to 79 frames; from 79 to GI_ACTOR_LONGEST its settled limit runs from 80 to the steady limit
// over r 1/78 to 0 (giSettledLimit, ptgi_denoise.metal), so the history's length follows the share without a step. (A
// hard threshold at a share of 1% cut it from 80, or up to 320 on a still block face, to 10 frames.)
static float giActorReactivity(float share) {
	float frames = GI_ACTOR_LEFT / max(share, 1e-9);
	return frames <= 79. ? saturate((80. - frames) / 78.) : saturate((GI_ACTOR_LONGEST - frames) / ((GI_ACTOR_LONGEST - 79.) * 78.));
}
// For camera-relative point at (normal n) and the bodies that moved: the light their listed lamps gain or lose there (each
// lamp's facing power over its squared distance times the change in the share of its spots a body hides), over the larger
// of the light those lamps leave open to it now and this frame's light over its albedo (irradiance, light before albedo in
// max channel). Only lamps the receiver sees count, in both (giLampSight: a lamp behind a wall changes nothing here and
// lights nothing here), and a lamp that more than one body lists counts once, its spots hidden by any of them.
static float giActorShadowsMoved(float3 at, float3 n, float irradiance, constant GiPixelParams &p, device const GiActorArgs &actors,
                                 GiGrid cells, int side) {
	device const float4 *lamps = reinterpret_cast<device const float4 *>(giActorDraws(actors) + actors.info.y) + 2;
	float3 lo, hi, lastLo, lastHi;
	// (first whether any listed lamp's spots changed here at all: most receivers stop here, with no walk through the cells)
	bool moved = false;
	for (uint m = 0; m < GI_ACTOR_LAMP_SLOTS && !moved; m++) {
		if (!giActorSlot(p, m, at, lo, hi, lastLo, lastHi)) continue;
		for (uint k = 0; k < GI_ACTOR_LAMPS && !moved; k++) {
			float4 lamp = lamps[m * GI_ACTOR_LAMPS + k];
			if (lamp.w <= 0) break;
			moved = dot(n, lamp.xyz - at) > 0 && popcount(giActorSpots(at, lamp.xyz, lo, hi)) != popcount(giActorSpots(at, lamp.xyz, lastLo, lastHi));
		}
	}
	if (!moved) return 0;
	float changed = 0, open = 0;
	for (uint m = 0; m < GI_ACTOR_LAMP_SLOTS; m++) {
		if (!giActorSlot(p, m, at, lo, hi, lastLo, lastHi)) continue;
		for (uint k = 0; k < GI_ACTOR_LAMPS; k++) {
			float4 lamp = lamps[m * GI_ACTOR_LAMPS + k];
			if (lamp.w <= 0) break;
			float3 toward = lamp.xyz - at;
			float distance2 = dot(toward, toward), facing = dot(n, toward) * rsqrt(max(distance2, 1e-6));
			if (facing <= 0) continue;
			// (counted at the first slot near here that lists it)
			bool counted = false;
			for (uint e = 0; e < m && !counted; e++) {
				float3 a, b, c, d;
				if (!giActorSlot(p, e, at, a, b, c, d)) continue;
				for (uint q = 0; q < GI_ACTOR_LAMPS && !counted; q++) {
					float4 other = lamps[e * GI_ACTOR_LAMPS + q];
					if (other.w <= 0) break;
					counted = all(other.xyz == lamp.xyz);
				}
			}
			if (counted || !giLampSight(at - p.grid.xyz + .02 * n, lamp.xyz - p.grid.xyz, int3(floor(lamp.xyz - p.grid.xyz)), cells, side))
				continue;
			// this lamp's spots that some body hides now, and the change in the number each body that lists it hides
			uint hidden = giActorSpots(at, lamp.xyz, lo, hi);
			int turned = abs(int(popcount(hidden)) - int(popcount(giActorSpots(at, lamp.xyz, lastLo, lastHi))));
			for (uint e = m + 1; e < GI_ACTOR_LAMP_SLOTS; e++) {
				float3 a, b, c, d;
				if (!giActorSlot(p, e, at, a, b, c, d)) continue;
				for (uint q = 0; q < GI_ACTOR_LAMPS; q++) {
					float4 other = lamps[e * GI_ACTOR_LAMPS + q];
					if (other.w <= 0) break;
					if (any(other.xyz != lamp.xyz)) continue;
					uint now = giActorSpots(at, lamp.xyz, a, b);
					hidden |= now;
					turned += abs(int(popcount(now)) - int(popcount(giActorSpots(at, lamp.xyz, c, d))));
				}
			}
			float power = lamp.w * facing / max(distance2, .25);
			open += power * float(7 - popcount(hidden)) / 7;
			changed += power * float(turned) / 7;
		}
	}
	return giActorReactivity(changed / max(max(open, irradiance), 1e-6));
}
static uint giEntitySignature(half4 material, float depth) {
	uint oct = uint(as_type<ushort>(material.a)) - 0x8400u;
	uint2 uv = uint2(oct & 127u, oct >> 7u) >> 4u;
	uint3 rgb = uint3(round(sqrt(saturate(float3(material.rgb))) * 7.0));
	return 0x80000000u | (uv.x << 28u) | (uv.y << 25u) | (rgb.x << 22u) | (rgb.y << 19u) | (rgb.z << 16u)
		| uint(as_type<ushort>(half(depth)));
}
static float3 giUnproject(float2 pixel, float depth, constant GiPixelParams &p);

// At the two lowest ray densities any grazing opaque face may be sampled.
// At 40% and 50%, reserve this relocation for a published partial block model.
static bool giAdaptiveFootprint(constant GiPixelParams &p) {
	return p.settings.z > 1.5 && all(p.screen.xy > 2.8 * p.screen.zw) && all(p.screen.xy <= 4. * p.screen.zw);
}
// Near terrain normally has class zero. Negative values record an exact integer
// offset within the four-pixel footprint. Other surface classes keep their codes.
static int2 giRasterOffset(float surfaceClass) {
	if (surfaceClass >= 0. && surfaceClass < 4.) return int2(0);
	uint code = surfaceClass >= 4. ? uint(surfaceClass) - 4u : uint(-surfaceClass) - 1u;
	return int2(code % 5u, code / 5u) - 2;
}
static float giReceiverClass(float encoded) {
	return encoded >= 4. ? 1. : max(encoded, 0.);
}
static float2 giObservedRaster(uint2 tap, float surfaceClass, constant GiPixelParams &p) {
	return floor((float2(tap) + .5) * p.screen.xy / p.screen.zw) + float2(giRasterOffset(surfaceClass)) + .5;
}
static uint giOpaqueFaceBand(half encoded) {
	uint bits = as_type<ushort>(encoded), band = bits >> 11u;
	return (band <= 6u && (bits & 2047u)) ? band : 0u;
}
static uint2 giChooseGrazingRaster(uint2 center, uint2 xy, texture2d<half> material,
                                   texture2d<float, access::read> rasterDepth, depth2d<float, access::read> depth,
                                   constant GiPixelParams &p) {
	if (p.settings.z <= 1.5 || any(p.screen.xy <= 1.9 * p.screen.zw) ||
	    any(p.screen.xy > 4. * p.screen.zw) || ((xy.x + xy.y) & 1u)) return center;
	uint centerBand = giOpaqueFaceBand(material.read(center).a);
	if (!centerBand) return center;
	float3 incidence = abs(normalize(giUnproject(float2(center) + .5, 1., p)));
	uint grazingBands = (incidence.x < .25 ? 6u : 0u) | (incidence.y < .25 ? 24u : 0u) | (incidence.z < .25 ? 96u : 0u);
	if (!grazingBands || (grazingBands & (1u << centerBand))) return center;
	float2 scale = p.screen.xy / p.screen.zw;
	uint2 begin = uint2(max(ceil(float2(xy) * scale - .5), 0.));
	uint2 end = min(uint2(ceil(float2(xy + 1u) * scale - .5)), uint2(p.screen.xy));
	// Each gather reads four exact face codes. Bit order follows the raster
	// traversal so equally close candidates keep the same tie breaker.
	constexpr sampler nearby(filter::nearest, address::clamp_to_edge);
	float2 texel = 1. / float2(material.get_width(), material.get_height());
	uint candidates = 0;
	uint span = all(p.screen.xy <= 2. * p.screen.zw) ? 2u : 4u;
	for (uint y = 0; y < span; y += 2) for (uint x = 0; x < span; x += 2) {
		float2 at = (float2(begin + uint2(x, y)) + 1.) * texel;
		ushort4 bits = as_type<ushort4>(material.gather(nearby, at, int2(0), component::w));
		bool4 fits = ((uint4(1u) << uint4(bits >> 11u)) & grazingBands) != 0u && (bits & 2047u) != 0u;
		uint group = uint(fits.w) | (uint(fits.z) << 1u) | (uint(fits.x) << 4u) | (uint(fits.y) << 5u);
		candidates |= group << (4u * y + x);
	}
	uint2 chosen = center;
	int nearest = 10;
	while (candidates) {
		uint index = ctz(candidates);
		candidates &= candidates - 1u;
		uint2 pixel = begin + uint2(index & 3u, index >> 2u);
		if (any(pixel >= end)) continue;
		int2 delta = int2(pixel) - int2(center);
		int distanceSquared = delta.x*delta.x + delta.y*delta.y;
		if (distanceSquared >= nearest) continue;
		float z = rasterDepth.read(pixel).x;
		if (z <= 0 || abs(depth.read(pixel) - z) >= 1e-7) continue;
		if (distanceSquared == 1) return pixel;
		chosen = pixel;
		nearest = distanceSquared;
	}
	return chosen;
}

// A baked model can own art on the other side of a voxel boundary. Both the
// adaptive selection and the actual path origin use the same pair of cells.
// mcopt.shade.ptgi.test.bodyFaces (moverBounds[61].w, ShadePixelGi): 0 (default) a fallback body's faces are traced like
// any receiver, from their body's cell face (giBodyFront), and compose by their own traced light (giFallbackSupport): a
// property of the place, the same from every view; 1 they compose from the traced light of the receivers beside them on
// screen, traced themselves only where there are none (giBodyNeighbour: cheaper, but the share steps where a tap crosses a
// silhouette on screen, and the steps move with the camera); 2 they keep the raster's light whatever the trace finds.
static int giBodyFaces(constant GiPixelParams &p) {
	float m = p.moverBounds[61].w;
	return m > 1.5 ? 2 : m > .5 ? 1 : 0;
}
// mcopt.shade.ptgi.test.lampEditReach: how near a changed lamp a receiver restarts on the bound alone (the geometry edits'
// reach, ptgi_denoise.metal), and whether a receiver sees a lamp's cell: a walk through the cells (3D DDA, as giEditSight)
// that full opaque blocks stop, the lamp's own cell excepted (a lit furnace or a redstone lamp is one). Cells outside
// the scene count as open.
constant float GI_LAMP_EDIT_NEAR = 12.;
static bool giLampSight(float3 from, float3 to, int3 target, GiGrid cells, int side) {
	float3 d = to - from;
	int3 cell = int3(floor(from)), step = int3(sign(d));
	float3 inverse = 1. / max(abs(d), float3(1e-6));
	float3 next = select(from - floor(from), floor(from) + 1. - from, d > 0) * inverse;
	for (int k = 0; k < 3 * side; k++) {
		if (all(cell == target)) return true;
		if (k > 0 && all(cell >= 0) && all(cell < side) && cells[giIndex(uint3(cell), uint(side))].albedo.w == 1) return false;
		float t = min(next.x, min(next.y, next.z));
		if (t >= 1.) return true;
		if (next.x == t) { cell.x += step.x; next.x += inverse.x; }
		else if (next.y == t) { cell.y += step.y; next.y += inverse.y; }
		else { cell.z += step.z; next.z += inverse.z; }
	}
	return true;
}
static bool giTerrainReceiver(GiGrid cells, int side, bool foliage, thread int3 &solid, thread int3 &air, bool bodies = false) {
	device const GiCell &back = cells[giIndex(uint3(solid), side)];
	device const GiCell &front = cells[giIndex(uint3(air), side)];
	float backType = back.albedo.w, frontType = front.albedo.w;
	bool frontModel = frontType == 3 || (frontType == 2 && front.sky.z < 0);
	if (backType == 0 && frontModel) {
		int3 oldSolid = solid;
		solid = air;
		air = oldSolid;
		return true;
	}
	if (foliage && !(backType == 3 || (backType == 2 && back.sky.z < 0))) return false;
	// A fallback body's boxes are not its model's faces: those are receivers only with bodies (giBodyFaces, gi_pixel_trace:
	// not every one is traced) and compose from the traced light beside them (gi_pixel_compose).
	return backType > 0 && backType < 4 && (frontType == 0 || frontType == 2 || frontType == 3) && (bodies || !giFallbackBody(back));
}
// The author's terrain shader waves leaves (own/terrain.metal ownSway: up to .075 of a block across at the default
// strength, more in storms), and the traced leaf is the still cube. A face drawn inside the cube traced from inside it, its
// own face stopping the sun and the sky (the leaf went dark as it swayed), and one drawn over .03 in front of it was no
// receiver. A foliage receiver takes the face at rest: along its normal, the nearest block face of a leaf cell. The other
// coordinates stay (the face slides over itself), and so does a face within 1/512 of the plane (one that does not wave).
static float3 giFoliageRest(float3 local, float3 n, GiGrid cells, int side) {
	uint axis = n.x != 0 ? 0u : n.y != 0 ? 1u : 2u;
	float plane = round(local[axis]);
	if (abs(local[axis] - plane) < 1. / 512.) return local;
	float3 rest = local;
	rest[axis] = plane;
	int3 solid = int3(floor(rest - n * .03));
	if (any(solid < 0) || any(solid >= side) || cells[giIndex(uint3(solid), side)].albedo.w != 3) return local;
	return rest;
}
// The waving also slides a leaf's face along its plane (.075 of a block along x and z, .025 along y at the default
// strength, 2.7 times that in a thunderstorm), so a strip of the drawn face lies over the next cell (open, a plank, a log),
// where the receiver test finds no leaf cell. Only there (gi_pixel_trace and gi_pixel_compose call this once that test has
// failed for a foliage texel) the face is taken as the leaf cell it slid out of: across the nearer cell edge along the
// plane, then the other, then the corner, when the drawn point lies within GI_FOLIAGE_REACH of that edge (the waving's
// .075 times a thunderstorm's 2.7; a third of it along y, as the waving), and the point moves onto the plane and 1/256
// inside that cell's edge, so the strip is lit as the leaf's own edge. A leaf whose face there is no receiver (a block in
// front of it) is passed over; with none, the point is returned unchanged. The lanes are picked with masks, not by a
// component index known only at run time. A face the scene leaves out (a vine that realModels does not bake) drawn within
// the reach of a leaf face on its plane takes the leaf's light there too: the cells cannot tell it from a leaf.
constant float GI_FOLIAGE_REACH = .21;
static float3 giFoliageSlid(float3 local, float3 n, GiGrid cells, int side) {
	bool3 along = abs(n) < .5;
	float3 rest = select(round(local), local, along), f = local - floor(local);
	float3 reach = float3(GI_FOLIAGE_REACH, GI_FOLIAGE_REACH / 3., GI_FOLIAGE_REACH);
	int3 d = select(int3(0), select(int3(0), int3(-1), f < reach) + select(int3(0), int3(1), f > 1. - reach), along);
	if (all(d == 0)) return local;
	// the nearer edge first (x before y before z on a tie), then the other, then the corner
	float3 edge = select(float3(2), select(1. - f, f, d < 0), d != 0);
	float nearest = min(edge.x, min(edge.y, edge.z));
	bool3 pick = edge == nearest;
	pick.y = pick.y && !pick.x;
	pick.z = pick.z && !pick.x && !pick.y;
	int3 first = select(int3(0), d, pick), second = d - first;
	int3 solid = int3(floor(rest - n * .03));
	for (int k = 0; k < 3; k++) {
		int3 step = k == 0 ? first : k == 1 ? second : d;
		if (k > 0 && all(second == 0)) break;
		int3 leaf = solid + step, front = leaf + int3(n);
		if (any(min(leaf, front) < 0) || any(max(leaf, front) >= side) || cells[giIndex(uint3(leaf), side)].albedo.w != 3 ||
		    !giTerrainReceiver(cells, side, true, leaf, front, true)) continue;
		return select(rest, clamp(rest, float3(leaf) + 1. / 256., float3(leaf + 1) - 1. / 256.), along);
	}
	return local;
}

// With bodyFaces 1 a fallback body's face is lit from the traced light of the ordinary receivers beside it on screen: the trace
// grid's texels at GI_BODY_TAPS places around it, eight directions at 0.5, then 1, then 1.75 blocks (composition stops at the third that counts) (giBodyFootprint: blocks per
// trace texel at the face). A texel counts (giBodyNeighbour) where the raster there is an ordinary terrain receiver (not a
// fallback body's face, a glowing block's, an entity, a plant or foliage) whose open cell is the cell the face looks into across its body's
// cell face (for a face recessed inside the cell, a shelf's compartment, the cell in front of the body, not the recess) or
// one next to that one, in front of that cell face, or beside the body facing the same way with a full block behind it (the
// wall a shelf stands against): light that reaches it reaches the face's side of the body, and nothing seen past the body
// (beyond a rail, over its top) counts. gi_pixel_trace traces the face itself where none counts, from
// its body's cell face (giBodyFront); composition reads them.
constant int GI_BODY_TAPS = 24;
constant float2 giBodyRing[8] = {float2(1, 0), float2(.7071, .7071), float2(0, 1), float2(-.7071, .7071), float2(-1, 0),
                                 float2(-.7071, -.7071), float2(0, -1), float2(.7071, -.7071)};
static float giBodyFootprint(float2 pixel, float z, float3 position, constant GiPixelParams &p) {
	return length(giUnproject(pixel + float2(1, 0), z, p) - position) * p.screen.x / p.screen.z;
}
static int2 giBodyTap(int i, float2 q, float footprint) {
	float reach = i < 8 ? .5 : i < 16 ? 1. : 1.75;
	return int2(floor(q + giBodyRing[i & 7] * clamp(reach / max(footprint, 1e-4), 1.0, 96.0)));
}
template <typename Material>
static bool giBodyNeighbour(int2 c, float3 position, float3 n, Material material, texture2d<float, access::read> rasterDepth,
                            constant GiPixelParams &p, GiGrid cells, thread uint2 &at) {
	if (any(c < 0) || any(c >= int2(p.screen.zw))) return false;
	at = min(uint2((float2(c) + .5) * p.screen.xy / p.screen.zw), uint2(p.screen.xy) - 1);
	GiGuide g = giUnpackGuide(material.read(at).a);
	if (g.coverage <= 0 || g.entity || g.plant || g.far || g.mirror || g.foliage) return false;
	float depth = rasterDepth.read(at).x;
	if (!(depth > 0)) return false;
	float3 there = giUnproject(float2(at) + .5, depth, p);
	int side = int(p.grid.w);
	float3 local = position - p.grid.xyz, near = there - p.grid.xyz;
	int3 solid = int3(floor(near - g.normal * .03)), air = int3(floor(near + g.normal * .03));
	if (any(min(solid, air) < 0) || any(max(solid, air) >= side) || !giTerrainReceiver(cells, side, false, solid, air)) return false;
	// (not a glowing block's face: its own glow is no measure of the light arriving)
	if (any(cells[giIndex(uint3(solid), side)].emission.rgb > 0)) return false;
	int3 body = int3(floor(local - n * .03)), open = body + int3(n);
	if (any(abs(air - open) > 1)) return false;
	float ahead = dot(float3(air - body), n);
	if (ahead >= 1) return true;
	// Beside the body in its own layer: a surface facing the same way whose open cell is closed behind (a wall the shelf
	// stands against), so its light comes from the face's side alone; not the top of a rail, open to both sides.
	if (ahead < 0 || dot(g.normal, n) < .99) return false;
	int3 behind = air - int3(n);
	return all(behind >= 0) && all(behind < side) && cells[giIndex(uint3(behind), side)].albedo.w == 1;
}
// Where a fallback body's face is traced itself: its rays start on its body's cell face, in front of the recess it may lie in
// (a shelf's compartment, shaded by its own ledges, would otherwise judge the light on the body's side by less than reaches
// it), as the receivers beside it that composition reads would.
static float3 giBodyFront(float3 local, float3 n) {
	int3 body = int3(floor(local - n * .03));
	float3 face = float3(body) + max(n, 0.0);
	return local + n * (max(dot(face - local, n), 0.0) + .003);
}

// Immutable registry of baked rectangle bounds in units of 1/32768 block.
// A shared voxel alone does not connect two rail or stair faces.
static uint giBakedFace(float3 receiver, float3 donor, int3 voxel, float3 normal,
                            uint first, uint count, device const uint *registry) {
	if (count == 0 || count > 96 || first >= registry[0] || count > registry[0] - first) return ~0u;
	if (any(int3(floor(donor - .003 * normal)) != voxel)) return ~0u;
	float3 a = receiver - float3(voxel), b = donor - float3(voxel);
	uint axis = normal.x != 0 ? 0 : normal.y != 0 ? 1 : 2;
	uint face = 2 * axis + uint(normal[axis] > 0);
	uint u = (axis + 1) % 3, v = (axis + 2) % 3;
	float3 lo = min(a,b), hi = max(a,b);
	device const ushort *records = reinterpret_cast<device const ushort *>(registry + 4) + 8 * first;
	for (uint i = 0; i < count; i++) {
		device const ushort *quad = records + 8 * i;
		// Exclude cutouts, diagonal plant geometry and the two records of a tilted quad (giTiltedReceiver).
		if ((quad[6] & 15u) != face || (quad[6] & 0x600u) || quad[axis] != quad[axis+3]) continue;
		float plane = float(quad[axis]) / 32768.;
		if (max(abs(lo[axis] - plane), abs(hi[axis] - plane)) > .002) continue;
		constexpr float epsilon = 1. / 32768.;
		if (lo[u] >= float(quad[u]) / 32768. - epsilon && hi[u] <= float(quad[u+3]) / 32768. + epsilon &&
		    lo[v] >= float(quad[v]) / 32768. - epsilon && hi[v] <= float(quad[v+3]) / 32768. + epsilon) return first+i;
	}
	return ~0u;
}

// realModels: a receiver on a model face tilted less than the raster snaps (a lectern's desk, 22.5 degrees): its guide
// carries the axis nearest the face's normal (the author's terrain shader snaps it, and stays as it is). The face's own
// corners in the registry (a TILTED record pair, ShadeGiArchitecture) give its true normal, so the receiver traces about
// that, from its own plane; its cells stay the ones found along the axis. Anything else keeps the guide's normal.
static float3 giTiltedReceiver(float3 local, int3 voxel, float3 normal, device const GiCell &cell, device const uint *registry) {
	if (cell.albedo.w != 2 || cell.sky.z >= 0 || cell.faces[0].w < 0) return normal;
	uint first = uint(-cell.sky.z - 1), count = uint(cell.sky.w);
	if (count < 2 || count > 96 || first >= registry[0] || count > registry[0] - first) return normal;
	float3 a = local - float3(voxel);
	device const ushort *records = reinterpret_cast<device const ushort *>(registry + 4) + 8 * first;
	for (uint i = 0; i + 1 < count; i++) {
		device const ushort *q = records + 8 * i;
		if (!(q[6] & 0x200u)) continue;
		float3 c0 = float3(q[0], q[1], q[2]) / 32768., c1 = float3(q[3], q[4], q[5]) / 32768., c3 = float3(q[11], q[12], q[13]) / 32768.;
		float3 e1 = c1 - c0, e3 = c3 - c0, n = cross(e1, e3);
		if (!(length(n) > 1e-8)) continue;
		n = normalize(n);
		float facing = dot(n, normal);
		if (abs(facing) < .5 || abs(dot(a - c0, n)) > .004) continue;
		float s = dot(a - c0, e1) / dot(e1, e1), t = dot(a - c0, e3) / dot(e3, e3);
		if (s < -.01 || s > 1.01 || t < -.01 || t > 1.01) continue;
		return facing < 0 ? -n : n;
	}
	return normal;
}

// A projection-only subpixel shift can move the last raster sample just
// beyond the previous viewport while it still observes the same ray texel.
static bool giStationaryViewportEdge(float2 previous, float2 velocity, float2 jitter, constant GiPixelParams &p) {
	return p.settings.z > 1.5 && all(abs(velocity - jitter) < 1. / 256.) &&
           all(previous >= -1. / p.screen.xy) && all(previous < 1. + 1. / p.screen.xy);
}
// The centers of a half-resolution ray grid can miss a grazing foreground actor for
// an entire jitter phase. Use the opposite checkerboard parity to the terrain selector.
static uint2 giChooseActorRaster(uint2 center, uint2 xy, texture2d<half> material,
                                 texture2d<float, access::read> rasterDepth, depth2d<float, access::read> depth,
                                 constant GiPixelParams &p) {
	if (p.settings.z <= 1.5 || (p.movers.w & 1u) == 0u || ((xy.x + xy.y) & 1u) == 0u ||
	    any(p.screen.xy < 1.9 * p.screen.zw) || any(p.screen.xy > 2. * p.screen.zw) ||
	    any(xy == 0u) || any(xy+1u >= uint2(p.screen.zw))) return center;
	float2 scale = p.screen.xy / p.screen.zw;
	uint2 begin = uint2(max(ceil(float2(xy)*scale-.5), 0.));
	uint2 end = min(uint2(ceil(float2(xy+1u)*scale-.5)), uint2(p.screen.xy));
	constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
	float2 uv = (float2(begin) + 1.) / float2(material.get_width(), material.get_height());
	ushort4 packed = as_type<ushort4>(material.gather(nearest, uv, int2(0), component::w)).wzxy;
	bool4 actors = (packed >= 0x8400u) & (packed < 0xc400u);
	if (!any(actors)) return center;
	uint band = giOpaqueFaceBand(material.read(center).a);
	if (!band) return center;
	float oldZ = rasterDepth.read(center).x;
	if (oldZ <= 0 || abs(depth.read(center) - oldZ) >= 1e-7) return center;
	float3 oldPosition = giUnproject(float2(center)+.5, oldZ, p);
	uint axis = (band-1u) >> 1u;
	uint2 best = center;
	int bestDistance = 3;
	constexpr int2 cross[] = {int2(-1,0),int2(1,0),int2(0,-1),int2(0,1)};
	for (uint i = 0; i < 4; i++) {
		if (!actors[i]) continue;
		uint2 at = begin + uint2(i&1u,i>>1u);
		if (any(at >= end)) continue;
		int2 step = int2(at)-int2(center);
		int distanceSquared = step.x*step.x + step.y*step.y;
		if (distanceSquared >= bestDistance) continue;
		float z = rasterDepth.read(at).x;
		if (z <= oldZ || abs(depth.read(at)-z) >= 1e-7) continue;
		float3 pos = giUnproject(float2(at)+.5, z, p);
		float3 n = giUnpackGuide(as_type<half>(packed[i])).normal;
		if (abs(dot(n,pos)) >= .25*length(pos)) continue;
		uint otherTerrain = 0;
		uint actorSupport = 0;
		for (uint k=0; k<4; k++) {
			uint2 nearRay = uint2(int2(xy)+cross[k]);
			uint2 pixel = uint2((float2(nearRay)+.5)*scale);
			half key = material.read(pixel).a;
			GiGuide near = giUnpackGuide(key);
			bool sameTerrain = giOpaqueFaceBand(key) == band;
			bool sameActorFacing = near.entity && dot(n,near.normal) >= .95;
			if (!(sameTerrain || sameActorFacing)) continue;
			float nz = rasterDepth.read(pixel).x;
			if (nz <= 0 || abs(depth.read(pixel)-nz) >= 1e-7) continue;
			float3 neighbor = giUnproject(float2(pixel)+.5,nz,p);
			if (sameActorFacing && abs(dot(neighbor-pos,n)) <= .04 && ++actorSupport >= 2u) break;
			if (sameTerrain && abs(neighbor[axis]-oldPosition[axis]) <= .04) otherTerrain++;
		}
		if (actorSupport < 2u && otherTerrain >= 2u) { best = at; bestDistance = distanceSquared; }
	}
	return best;
}
static uint2 giReceiverRaster(uint2 centerRaster, uint2 xy, texture2d<half> material,
                              texture2d<float, access::read> rasterDepth, depth2d<float, access::read> depth,
                              constant GiPixelParams &p, GiGrid cells) {
	uint2 raster = giChooseGrazingRaster(centerRaster, xy, material, rasterDepth, depth, p);
	if (any(raster != centerRaster)) {
		// The raster can appear before its ray geometry has finished publishing.
		// Keep the original observation when a candidate lies in such a cell.
		uint band = giOpaqueFaceBand(material.read(raster).a) - 1u;
		float3 face = 0.;
		face[band >> 1u] = (band & 1u) ? -1. : 1.;
		float3 local = giUnproject(float2(raster) + .5, rasterDepth.read(raster).x, p) - p.grid.xyz;
		int3 back = int3(floor(local - face * .03)), front = int3(floor(local + face * .03));
		int side = int(p.grid.w);
		if (any(min(back, front) < 0) || any(max(back, front) >= side) || !giTerrainReceiver(cells, side, false, back, front)) {
			raster = centerRaster;
		} else if (!giAdaptiveFootprint(p)) {
			device const GiCell &cell = cells[giIndex(uint3(back), side)];
			if (cell.albedo.w != 2. || cell.sky.z >= 0.) raster = centerRaster;
		}
	}
	return all(raster == centerRaster) ? giChooseActorRaster(centerRaster, xy, material, rasterDepth, depth, p) : raster;
}

// Preparing the observed texel in a short compute pass keeps the geometric
// search out of the hardware path kernel. Reuse its depth target until tracing.
kernel void gi_prepare_receiver(device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
                                texture2d<half> material [[texture(0)]], texture2d<float, access::read> rasterDepth [[texture(1)]],
                                depth2d<float, access::read> depth [[texture(2)]], texture2d<float, access::write> selection [[texture(9)]],
                                uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.zw))) return;
	uint2 center = min(uint2((float2(xy) + .5) * p.screen.xy / p.screen.zw), uint2(p.screen.xy) - 1);
	int2 delta = int2(giReceiverRaster(center, xy, material, rasterDepth, depth, p, giGrid(cellStorage))) - int2(center);
	selection.write(float4(any(delta != 0) ? -(1 + (delta.x + 2) + 5 * (delta.y + 2)) : 0), xy);
}

// A receiver inside a fallback body's boxes (giFallbackBody: a bell inside its frame's box, the floor under it) would have
// every ray stopped by them from within. Its rays start where a probe along the normal leaves the boxes of the cell the
// origin is in, as they did before the bodies were traced; a receiver on a box's outside (a chest's lid) is not moved.
// One cell read per receiver, and one short probe for the receivers in such a cell.
static float3 giLeaveBody(float3 origin, float3 n, int side, GiGrid cells, GiAcceleration scene,
                          intersection_function_table<triangle_data, instancing> alpha, device const GiGeometry *geometry,
                          device const ushort *faces, device const GiActorArgs &actors) {
	int3 home = int3(floor(origin));
	if (any(home < 0) || any(home >= side)) return origin;
	uint cell = giIndex(uint3(home), side);
	if (!giFallbackBody(cells[cell])) return origin;
	// Twice: the exit of one box can be the entry of the next box of the same outline.
	for (int i = 0; i < 2; i++) {
		GiIntersector probe;
		probe.assume_geometry_type(geometry_type::triangle);
		auto hit = probe.intersect(ray(origin, n, .001, 1.75), scene, alpha);
		if (hit.type != intersection_type::triangle || (GI_HAS_ACTORS && actors.info.y && hit.instance_id == actors.info.x)) break;
		float3 faceNormal;
		if (giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, uint(side), faceNormal) != cell ||
		    dot(faceNormal, n) <= 0) break;
		origin += n * (hit.distance + .003);
	}
	return origin;
}

// mcopt.shade.ptgi.test.youngPaths.budget: this frame's young texels (youngTally bit 128) and valid ones (bit 64), summed
// into counts[0] and counts[1] for the next frames' share of added paths (mcgiyoung.h).
kernel void gi_young_count(texture2d<uint, access::read> tally [[texture(0)]], device atomic_uint *counts [[buffer(0)]],
                           uint2 xy [[thread_position_in_grid]]) {
	uint v = all(xy < uint2(tally.get_width(), tally.get_height())) ? tally.read(xy).x : 0u;
	uint young = simd_sum(uint((v & 128u) != 0)), valid = simd_sum(uint((v & 64u) != 0));
	if (simd_is_first()) {
		atomic_fetch_add_explicit(counts, young, memory_order_relaxed);
		atomic_fetch_add_explicit(counts + 1, valid, memory_order_relaxed);
	}
}
kernel void gi_pixel_trace(
    GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]],
    device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    device const GiLight *lights [[buffer(4)]], constant float *gpu [[buffer(5)]],
    constant uint4 &lightCounts [[buffer(6)]], constant GiChanges &changes [[buffer(7)]],
    device const GiGeometry *geometry [[buffer(8)]],
    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
    device const GiLightBin *lightBins [[buffer(12)]], device const GiLightReference *lightReferences [[buffer(13)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], device const uint *portals [[buffer(15)]], constant uint *movingStorage [[buffer(19)]],
    primitive_acceleration_structure outerTree [[buffer(16), function_constant(GI_HAS_REMOTE)]],
    device const uint *outerData [[buffer(17), function_constant(GI_HAS_REMOTE)]],
    constant GiFarParams &outerParams [[buffer(18), function_constant(GI_HAS_REMOTE)]],
    device const uint *modelRects [[buffer(30)]], device const uint *mirrorLights [[buffer(23)]], device const ushort *nearPoints [[buffer(28)]],
    device const GiReuseEntry *reuse [[buffer(26), function_constant(GI_HAS_REUSE)]],
    device GiReuseSample *training [[buffer(27), function_constant(GI_HAS_REUSE)]],
    constant float2 &rasterJitter [[buffer(29)]], device const GiActorArgs &actors [[buffer(21)]], device const GiSolarSample *solarSamples [[buffer(24)]],
    device const GiLightVertexPool &lightVertices [[buffer(25)]], texture2d<half> skyEnvironment [[texture(22)]],
    texture2d<half> material [[texture(0)]],
    texture2d<float, access::read> rasterDepth [[texture(1)]], depth2d<float, access::read> depth [[texture(2)]],
    texture2d<half, access::write> radiance [[texture(3)]], texture2d<half, access::write> diffuse [[texture(4)]],
    texture2d<half, access::write> normal [[texture(5)]],
    texture2d<half, access::write> handDirect [[texture(6)]],
    texture2d<half, access::write> motion [[texture(8)]],
    texture2d<float, access::read_write> guideDepth [[texture(9)]], texture2d<half, access::write> mask [[texture(10)]],
    texture2d<half, access::write> exposure [[texture(11)]], texture2d<half, access::write> reactive [[texture(12)]],
    texture2d<uint, access::read> previousEntity [[texture(13)]],
    texture2d<uint, access::write> currentEntity [[texture(14)]],
    texture2d<uint, access::read> lightMemoryBefore [[texture(15)]], texture2d<uint, access::write> lightMemoryAfter [[texture(16)]],
    texture2d<uint, access::read> bounceMemoryBefore [[texture(17)]], texture2d<uint, access::write> bounceMemoryAfter [[texture(18)]],
    texture2d<float, access::write> bouncePoint [[texture(19), function_constant(GI_HAS_RESERVOIRS)]],
    texture2d<uint, access::write> bounceLight [[texture(20), function_constant(GI_HAS_RESERVOIRS)]],
    constant ShadeLook &cloudLook [[buffer(20), function_constant(GI_LOOK_CLOUD_SUN)]],
    texture2d<half> cloudShadow [[texture(27), function_constant(GI_LOOK_CLOUD_SUN)]],
    constant float &leafShare [[buffer(22), function_constant(GI_LEAF_LIGHT)]],
    texture2d<half, access::read> youngHistory [[texture(23), function_constant(GI_YOUNG_SCHEDULE)]],
    texture2d<uint, access::write> youngTally [[texture(24), function_constant(GI_YOUNG_SCHEDULE)]],
    constant GiCacheArgs &cache [[buffer(26), function_constant(GI_CACHE_DEPOSIT)]],
    texture2d<uint, access::write> cacheRecord [[texture(25), function_constant(GI_CACHE_RECORDS)]],
    uint2 lane [[thread_position_in_grid]]) {
	// GI_BOUNCE_PASS (mcopt.shade.ptgi.test.bounceScale): a thread per texel of this frame's bounce lattice; it writes that
	// texel's bounce sample and the bounce light that could not be one (into radiance, times the cycle), nothing else.
	const uint bounceCycle = GI_BOUNCE_SPLIT || GI_BOUNCE_PASS ? giBounceCycle(p) : 1u;
	const uint bounceFrame = GI_BOUNCE_SPLIT || GI_BOUNCE_PASS ? giBounceFrame(p, p.control.z) : 0u;
	const uint2 xy = GI_BOUNCE_PASS ? giBounceTexel(lane, bounceCycle, bounceFrame) : lane;
	GiGrid cells = giGrid(cellStorage);
	if (any(xy >= uint2(p.screen.zw)))
		return;
	uint2 centerRaster = min(uint2((float2(xy) + .5) * p.screen.xy / p.screen.zw), uint2(p.screen.xy) - 1);
	uint2 raster = GI_PREPARED_RECEIVER ? uint2(int2(centerRaster) + giRasterOffset(guideDepth.read(xy).x))
	                                  : giReceiverRaster(centerRaster, xy, material, rasterDepth, depth, p, cells);
	float2 uv = (float2(raster) + .5) / p.screen.xy;
	float z = depth.read(raster);
	half4 mat = material.read(raster);
	GiGuide guide = giUnpackGuide(mat.a);
	float4 h = p.invViewProj * float4(uv * 2 - 1, z, 1);
	float3 position = h.xyz / max(abs(h.w), 1e-8) * sign(h.w);
	float3 local = position - p.grid.xyz, n = guide.normal;
	int side = int(p.grid.w);
	// (a waving leaf: its light from the face at rest, local; position stays the drawn point, which the motion vector, the
	// entity history and the filter's guides follow, as the raster's depth does)
	bool swayed = false;
	if (guide.foliage && !guide.far && !guide.mirror) {
		float3 rest = giFoliageRest(local, n, cells, side);
		swayed = any(rest != local);
		local = rest;
	}
	int3 solid = int3(floor(local - n * .03)), air = int3(floor(local + n * .03));
	bool valid = !guide.mirror && !guide.far && guide.coverage > 0 && z > 0 && abs(z - rasterDepth.read(raster).x) < 1e-7 && all(solid >= 0) &&
	             all(solid < side) && all(air >= 0) && all(air < side);
	float3 bladeMotion = 0;
	if (valid && guide.plant) {
		// Identify the same alpha-tested triangle that produced the primary raster
		// sample. Offset/sway can carry it into a neighboring voxel.
		float3 front = giUnproject(float2(raster) + .5, 1., p);
		float3 incident = normalize(position - front);
		GiIntersector probe;
		probe.assume_geometry_type(geometry_type::triangle);
		auto chosen = probe.intersect(ray(local - .025 * incident, incident, .001, .034), scene, alpha);
		valid = chosen.type == intersection_type::triangle && abs(chosen.distance - .025) < .006 &&
				!(GI_HAS_ACTORS && actors.info.y && chosen.instance_id == actors.info.x);
		if (valid) {
			GiGeometry owner = geometry[chosen.instance_id];
			uint index = owner.info[chosen.geometry_id] + (chosen.primitive_id >> 1);
			uint code = (faces[index] >> 12) & 7u;
			// realModels: a model face slanted beyond the raster's snapping (a potted plant's leaves, a hanging sign's chains,
			// giTiltedReceiver) has a plant's guide too: its own geometric normal, and no sway.
			bool tiltedModel = code < 6u && (faces[index] & 0x8000u) != 0;
			valid = code >= 6u || tiltedModel;
			if (valid && !tiltedModel) {
				device const half *delta = (device const half *)(faces + uint(owner.info.w + 32 * index) + 14 +
																 9 * (chosen.primitive_id & 1u));
				float2 bary = chosen.triangle_barycentric_coord;
				bladeMotion = float3(delta[0], delta[1], delta[2]) * (1 - bary.x - bary.y) +
							  float3(delta[3], delta[4], delta[5]) * bary.x +
							  float3(delta[6], delta[7], delta[8]) * bary.y;
			}
		}
	}
	if (valid && !guide.entity && !guide.plant) {
		valid = giTerrainReceiver(cells, side, guide.foliage, solid, air, giBodyFaces(p) != 2);
		// (a leaf face slid past its cube's edge: the leaf it slid out of, giFoliageSlid)
		if (!valid && guide.foliage) {
			float3 slid = giFoliageSlid(local, n, cells, side);
			if (any(slid != local)) {
				int3 back = int3(floor(slid - n * .03)), front = int3(floor(slid + n * .03));
				if (all(min(back, front) >= 0) && all(max(back, front) < side) &&
				    giTerrainReceiver(cells, side, true, back, front, giBodyFaces(p) != 2)) {
					local = slid;
					swayed = true;
					solid = back;
					air = front;
					valid = true;
				}
			}
		}
	}
	if (valid && !guide.entity && !guide.plant)
		n = giTiltedReceiver(local, solid, n, cells[giIndex(uint3(solid), side)], modelRects);
	// A fallback body's face is traced with bodyFaces 0, and with 1 only where no receiver beside it gives composition its
	// light (giBodyNeighbour).
	bool bodyFace = valid && !guide.entity && !guide.plant && giFallbackBody(cells[giIndex(uint3(solid), side)]);
	if (bodyFace && giBodyFaces(p) == 1) {
		float2 q = float2(xy) + .5;
		float footprint = giBodyFootprint(float2(raster) + .5, z, position, p);
		for (int i = 0; i < GI_BODY_TAPS && valid; i++) {
			uint2 at;
			valid = !giBodyNeighbour(giBodyTap(i, q, footprint), position, n, material, rasterDepth, p, cells, at);
		}
	}
	float3 translation = guide.plant								? bladeMotion
						 : valid && guide.entity && p.movers.y != 0 ? giEntityTranslation(position, p)
																	: float3(0);
	float4 old = p.prevViewProj * float4(position - translation, 1);
	float2 prev = old.xy / max(abs(old.w), 1e-8) * sign(old.w) * .5 + .5;
	bool previousVisible = old.w > 0 && all(prev >= 0) && all(prev < 1);
	float2 velocity = (prev - uv) * p.screen.zw;
	// The last raster-pixel center can fall just outside the preceding view
	// when projection jitter reverses. Only an otherwise stationary receiver
	// may keep its edge texel, and the filter still checks the actual surface.
	bool jitterEdge = !previousVisible && valid && old.w > 0 && !guide.entity && !guide.plant && !guide.foliage &&
	                  giStationaryViewportEdge(prev, velocity, rasterJitter, p);
	bool usablePrevious = previousVisible || jitterEdge;
	bool entityReject = false, hasPrevious = false;
	float actorEdge = 0;
	uint signature = valid && guide.entity ? giEntitySignature(mat, z) : 0;
	uint last = 0, actorShadow = 0;
	if ((p.movers.w & 1u) != 0) {
		entityReject = guide.entity && (!valid || p.movers.y == 0 || p.movers.z == 0 || !previousVisible);
		if (p.movers.z != 0 && usablePrevious) {
			hasPrevious = true;
			uint2 historyRay = min(uint2(saturate(prev) * p.screen.zw), uint2(p.screen.zw) - 1);
			// Under projection jitter the compute denoiser reads the identical ray texel.
			// An off-center grazing actor can project onto the next cell even though this
			// surface is stationary. Validate the actual source of the lighting history.
			if (guide.entity && p.settings.z > 1.5 && ((xy.x + xy.y) & 1u) &&
			    all(p.screen.xy >= 1.9 * p.screen.zw) && all(p.screen.xy <= 2. * p.screen.zw) &&
			    abs(dot(position,n)) < .25 * length(position) && all(translation == 0.) &&
			    all(abs(float2(half2(velocity))-rasterJitter) < 1./4096.)) historyRay = xy;
			last = previousEntity.read(historyRay).r;
			entityReject |= (last >> 16u) != (signature >> 16u);
			if (guide.entity) {
				float expected = old.z / old.w, sampled = float(as_type<half>(ushort(last & 65535u)));
				entityReject |= abs(sampled - expected) > max(1e-5, abs(expected) * .015);
			}
		}
	}
	if (p.control.w != 0 || !usablePrevious || !valid)
		velocity = 0;
	float3 filteringAlbedo = giDenoisingAlbedo(float3(mat.rgb), p.settings);
	const bool separateHand = p.moving.w > 1.5;
	float3 light = 0, hand = 0;
	float daylight = 0; // luminance of the part of light that the sky and sun carry
	// The share of the traced light that is not daylight, stored beside it for the filter.
	float lampShare = 0;
	float movingReactivity = 0;
	float sourcePowerChange = 0;
	GiShadowEdit shadowEdit{&changes,false};
	uint4 rememberedLights = 0, rememberedBounces = 0, samplingBounces = 0;
	// GI_HAS_RESERVOIRS: this frame's bounce sample for the reuse pass (gi_bounce_resample): the hit and the solid angle it
	// stands for, then its light and normal; the fourth word is 1 where the texel takes part.
	float4 foundPoint = 0;
	uint4 foundLight = 0;
	// A two-sided sheet alternates its receiving side, so it keeps the path's own estimate.
	bool reservoirs = GI_HAS_RESERVOIRS && valid && !guide.plant;
	// GI_YOUNG_SCHEDULE: the length of the history this texel is about to extend, the compute filter's count at the
	// reprojected texel (0: none, a reset or a texel the last frame did not see), and what the texel traced. A raster
	// jitter of 1e6 is the native side's word that the filter starts its history anew this frame.
	float youngBefore = 0;
	if (GI_YOUNG_SCHEDULE && valid && p.control.w == 0 && rasterJitter.x < 1e5 && usablePrevious && !entityReject)
		youngBefore = float(youngHistory.read(min(uint2(saturate(prev) * p.screen.zw), uint2(p.screen.zw) - 1)).a);
	bool youngSkipped = false;
	uint youngTraced = 0;
	float3 cacheLamp = 0; // GI_CACHE_DEPOSIT: the next-event share of light, for the light cache's lamp part
	// GI_CACHE_BOUNCE: this 8x8 tile's first-bounce vertices trace on this frame and refresh their nodes (one tile in
	// bounceRefresh a frame, turning with the frame)
	// (GI_BOUNCE_PASS: by the tile of its packed threads, whose SIMD groups trace together, not the lattice texels' own)
	const uint2 refreshTile = (GI_BOUNCE_PASS ? lane : xy) >> 3;
	bool cacheRefresh = GI_CACHE_DEPOSIT && GI_CACHE_BOUNCE &&
	                    (giHash(refreshTile.x | (refreshTile.y << 16)) + p.control.z) % max(cache.bounceRefresh, 1u) == 0;
	uint2 cacheKept = 0; // GI_CACHE_RECORDS: the key this receiver's deposit went to and its paths, for the reuse pass
	if (valid) {
		GiLightSampler sampler{lights,lightBins,lightReferences,lightCounts,details,texels,
			p.moving.w > 0 ? reinterpret_cast<constant ShadeDynLights *>(movingStorage) : nullptr, skyEnvironment, portals, &actors, mirrorLights,
            GI_HAS_REUSE ? reuse : nullptr, GI_HAS_REUSE ? training : nullptr};
		sampler.nearPoints = nearPoints;
		if (GI_LOOK_CLOUD_SUN) { sampler.clouds = cloudShadow; sampler.look = &cloudLook; }
		if (GI_LEAF_LIGHT) sampler.leafTransmit = leafShare;
		sampler.reach = giReachOf(p); // mcopt.shade.ptgi.test.look.reach (ptgi_emitters.metal), all zero while off
		if (lightCounts.w & 8192u) {
			uint bricks = side / 4;
			sampler.nearPoints += bricks*bricks*bricks;
			// Connected light vertices keep their original reciprocal densities.
			if (p.settings.w > 2.5 && (!GI_HAS_LIGHT_PATHS || ((p.control.x >> 16u) & 15u) == 0))
				sampler.nearAreas = nearPoints;
		}
		uint rng = giHash(xy.x + xy.y * uint(p.screen.x) ^ giHash(p.control.z + 1) * 0x9e3779b9u);
		// (the bounce pass: random numbers apart from the direct pass's, and its own sequence, a step each time the texel
		// traces bounce, so that a texel's bounce directions keep the sequence's spread)
		if (GI_BOUNCE_PASS) rng = giHash(rng ^ 0x6a09e667u);
		const uint sequenceFrame = GI_BOUNCE_PASS ? (bounceFrame / bounceCycle) * (bounceFrame != p.control.z ? 2u : 1u) +
		                                            (bounceFrame != p.control.z ? p.control.z & 1u : 0u) : p.control.z;
		GiPathBudget budget = GI_SINGLE_PATH ? GiPathBudget{1u, sequenceFrame} : giPathBudget(xy,sequenceFrame,p.control.x);
		uint samples = budget.count;
		// GI_YOUNG_PATHS: more paths on a young history, on indices of their own (pathIndex); GI_YOUNG_SKIP: none on
		// every other frame of a settled one in a held view, unless the frame publishes an edit or the held light is traced
		// apart (its direct light, which composition adds each frame, would be missing on the frames skipped).
		// (moverBounds[86].w 1: the frames after a dynamic-resolution resize, already over budget, add none; mcgiyoung.h)
		// (moverBounds[86].w below 0: mcopt.shade.ptgi.test.youngPaths.budget, each young texel takes its added paths with that
		// chance, a hashed ticket per 8x8 tile (texels a SIMD group traces together, so a group either takes the added paths or
		// does not) that changes every frame; the added paths are plain samples, so fewer of them bias nothing)
		if (GI_YOUNG_PATHS && youngBefore < GI_YOUNG_FRAMES && p.moverBounds[86].w <= 0 &&
		    (p.moverBounds[86].w == 0 || float(giHash((xy.x >> 3) * 73856093u ^ (xy.y >> 3) * 19349663u ^ p.control.z * 83492791u) >> 8) * (1. / 16777216.) <
		                                     -p.moverBounds[86].w))
			samples += GI_YOUNG_EXTRA * budget.count;
		// (GI_BOUNCE_PASS: never; a settled texel's bounce sample lends to its neighbours on the frames it skips, and its own
		// turn on the lattice, which turns every second frame then, falls on one of its traced frames)
		if (GI_YOUNG_SKIP && !GI_BOUNCE_PASS && youngBefore >= GI_YOUNG_SETTLED && !guide.entity && !guide.plant && !separateHand && changes.maximum.w <= 0 &&
		    changes.minimum.w <= 0 && changes.emitterMinimum.w <= 0 && all(abs(velocity - rasterJitter) < 1. / 64.) &&
		    (((xy.x >> 3) + (xy.y >> 3) + p.control.z) & 1u) != 0) { // (whole 8x8 tiles, as SIMD groups trace together)
			youngSkipped = true;
			samples = 0;
			reservoirs = false;
		}
		youngTraced = samples;
		float3 rasterNormal = n;
		float3 origin = bodyFace ? giBodyFront(local, n) : giLeaveBody(local + n * .003, n, side, cells, scene, alpha, geometry, faces, actors);
		// The reuse pass would test its neighbours' samples from the surface, inside the boxes: such a receiver keeps its own.
		// (so does a waving leaf off its rest plane: the reuse pass takes the receiver from the drawn depth)
		if (any(origin != local + n * .003) || swayed) reservoirs = false;
		GiPortalGuide aperture = {};
		if (GI_HAS_APERTURES && !guide.plant && p.sun.w > 0 && (any(p.sky.rgb > 0) || p.sun.w > 2.5))
			aperture = giPortalGuide(origin, n, air, side, cells, portals);
		GiPortalGuide sunWindow = {};
		if (GI_HAS_APERTURES && !guide.plant && p.sun.w > 2.5 && any(p.sun.rgb > 0)) {
			sunWindow = giSolarWindow(origin,n,air,side,cells,portals,p.lightDir.xyz);
			// The window sun weighs a bounce that lands in the sunlit patch by this receiver's own window, so a sample taken
			// there would not serve another receiver: with bounce samples reused, the bounces find the patch alone, and
			// where there is one they are not aimed at the openings either, which would take half of them off the patch
			// (the daylit fixture rooms: a third less noise with the aim, half without it).
			// GI_BOUNCE_SPLIT (the direct pass): the sun at the path's first hit is the direct pass's (giPixelIncoming's
			// segments), so no bounce sample holds it and this receiver keeps its window.
			if (GI_HAS_RESERVOIRS && reservoirs && !GI_BOUNCE_SPLIT) {
				if (sunWindow.span.x > 0) aperture = {};
				sunWindow = {};
			}
		}
		// (GI_BOUNCE_PASS: a receiver that keeps its whole path, below, is the direct pass's; segments: giPixelIncoming)
		if (GI_BOUNCE_PASS && !reservoirs) samples = 0;
		const uint segments = GI_BOUNCE_PASS ? 2u : GI_BOUNCE_SPLIT && reservoirs ? 1u : 0u;
		uint primaryArea = guide.plant || GI_BOUNCE_PASS ? 0u : giNearbyArea(origin,n,sampler);
		uint refresh = GI_HAS_REUSE ? giReuseRefresh(xy, p.control.z) : 0;
		// A two-sided sheet alternates its receiving side, and light paths share emitter densities.
		bool remember = !GI_BOUNCE_PASS && GI_HAS_LIGHT_MEMORY && (p.control.x & GI_TRY_LIGHT_MEMORY) && p.settings.w > .5 && !guide.plant && side < 256 &&
		                !(GI_HAS_LIGHT_PATHS && ((p.control.x >> 16u) & 15u));
		GiLightMemory memory = giNoLightMemory(remember);
		// On the frame that publishes a geometry edit, receivers near it start both memories anew: a door that opened
		// may reveal a lamp the light memory had written off, or a bright bounce the bounce memory never proposes.
		bool memoryEdited = (remember || (GI_HAS_BOUNCE_REUSE && (p.control.x & GI_TRY_BOUNCE_REUSE))) && changes.maximum.w > 0 &&
		                    length(max(max(changes.minimum.xyz - local, local - changes.maximum.xyz), 0.)) < 12.;
		if (remember && (p.control.x & GI_LIGHT_MEMORY_READY) && usablePrevious && !memoryEdited) {
			int2 last = int2(p.screen.zw) - 1;
			int2 from = min(int2(saturate(prev) * p.screen.zw), last);
			memory = giRecallLights(lightMemoryBefore.read(uint2(from)), sampler);
			uint pick = giHash(rng ^ 0x3b9f1d27u);
			int2 near = clamp(from + int2(pick % 7u, (pick / 7u) % 7u) - 3, int2(0), last);
			giBorrowLight(memory, giRecallLights(lightMemoryBefore.read(uint2(near)), sampler), pick >> 8u);
			// A changed emitter may be one that the ordinary sample had written off.
			if (changes.emitterMinimum.w > 0) memory.others = 1;
		}
		// A two-sided sheet alternates its receiving side, so it keeps the ordinary sequence and no memory.
		// Each texel keeps its sampling memory at even x and its learning memory at odd x.
		bool reuseBounces = GI_HAS_BOUNCE_REUSE && (p.control.x & GI_TRY_BOUNCE_REUSE) && !guide.plant && !GI_HAS_REUSE;
		GiBounceMemory bounces = giNoBounceMemory(), learned = bounces;
		if (reuseBounces && (p.control.x & GI_BOUNCE_REUSE_READY) && usablePrevious && !memoryEdited) {
			int2 last = int2(p.screen.zw) - 1;
			int2 from = min(int2(saturate(prev) * p.screen.zw), last);
			uint turn = giBounceEpochStart(p.control.z) ? 1u : 0u;
			uint pick = giHash(rng ^ 0x5be0cd19u);
			int2 near = clamp(from + int2(pick % 7u, (pick / 7u) % 7u) - 3, int2(0), last);
			bounces = giRecallBounce(bounceMemoryBefore.read(uint2(2 * from.x + turn, from.y)), side);
			giBorrowBounce(bounces, giRecallBounce(bounceMemoryBefore.read(uint2(2 * near.x + turn, near.y)), side));
			// A guest kept by the learning memory spreads a first sighting across the surface.
			learned = bounces;
			if (!turn) {
				learned = giRecallBounce(bounceMemoryBefore.read(uint2(2 * from.x + 1, from.y)), side);
				giBorrowBounce(learned, giRecallBounce(bounceMemoryBefore.read(uint2(2 * near.x + 1, near.y)), side));
			}
		}
		GiBounceMixture bounceMixture = reuseBounces ? giBounceMixture(bounces, origin, n) : GiBounceMixture{};
		if (reuseBounces) samplingBounces = giStoreBounce(bounces, side);
		// One of this frame's bounce samples is kept, drawn in proportion to the light it carries to this receiver.
		GiBounceSample kept = {};
		float keptCosine = 0, foundSum = 0;
		uint keep = giHash(rng ^ 0x1f83d9abu);
		// Light through leaves (GI_LEAF_LIGHT, ptgi.metal): a leaf receiver's sample is taken on its near side or, passed
		// through the block, at its far face facing away, each weighed by the chance it was taken (the leaf's own colour
		// reflected in front, ratio times it behind). The far side has no window to aim at.
		GiPortalGuide leafAperture = aperture, leafSunWindow = sunWindow;
		float3 leafRatio = GI_LEAF_LIGHT && guide.foliage ? giLeafTransmitRatio(giMaterial(cells[giIndex(uint3(solid), side)], rasterNormal), leafShare) : 0;
		for (uint i = 0; i < samples; i++) {
			float3 leafWeight = 1, leafLight = light, leafHand = hand;
			float leafDaylight = daylight;
			if (GI_LEAF_LIGHT && guide.foliage) {
				float pass = giLeafPassShare(leafRatio);
				bool back = giRandom(rng) < pass;
				n = back ? -rasterNormal : rasterNormal;
				origin = back ? local - rasterNormal * 1.003 : local + rasterNormal * .003;
				aperture = back ? GiPortalGuide{} : leafAperture;
				sunWindow = back ? GiPortalGuide{} : leafSunWindow;
				leafWeight = back ? leafRatio / pass : float3(1 / (1 - pass));
			}
			// (GI_YOUNG_PATHS: a young texel's added paths take indices far from the frames' own, which the next frames use)
			uint pathIndex = GI_YOUNG_PATHS && i >= budget.count ? 0x40000000u + p.control.z * 8u + (i - budget.count) : budget.first + i;
			uint sampleKey = xy.x + xy.y * uint(p.screen.z), sequence = pathIndex;
			if (guide.plant) {
				// Alternate the two lobes of a diffuse sheet. Each hemisphere gets
				// a complete low-discrepancy angular sequence across successive frames.
				bool back = ((sequence ^ giHash(sampleKey)) & 1u) != 0;
				n = back ? -rasterNormal : rasterNormal;
				origin = local + n * .003;
				if (back)
					sampleKey ^= 0x17e58d5fu;
				sequence >>= 1;
			}
			if (GI_HAS_REUSE) sampler.refresh = refresh + 7u*i;
			if (!GI_BOUNCE_PASS && GI_HAS_CONDUCTORS && p.conductor.w > 0) {
				if (GI_HAS_REMOTE) {
					GiOuterScene outer{outerTree,outerData,outerParams.info.x,outerParams.info.y,p.grid.xyz-outerParams.origin.xyz};
					float3 sun = giRelayedSun(origin,n,GiScatter{},scene,faces,cells,sampler,p,geometry,rng,absorbers,alpha,outer)*p.settings.x;
					light += sun;
					daylight += dot(sun, float3(.2126, .7152, .0722));
				} else {
					float3 sun = giRelayedSun(origin,n,GiScatter{},scene,faces,cells,sampler,p,geometry,rng,absorbers,alpha)*p.settings.x;
					light += sun;
					daylight += dot(sun, float3(.2126, .7152, .0722));
				}
			}
			if (!GI_BOUNCE_PASS && GI_HAS_APERTURES && sunWindow.span.x > 0) {
				GiSolarSample donor;
				if (!GI_LIVE_SOLAR || p.sun.w > 3.5) {
					donor = giCachedSolar(sunWindow,solarSamples,p.sun.w,rng);
				} else {
					float2 uv=float2(giRandom(rng),giRandom(rng));
					if (GI_HAS_REMOTE) {
						GiOuterScene outer{outerTree,outerData,outerParams.info.x,outerParams.info.y,p.grid.xyz-outerParams.origin.xyz};
						donor=giSolarDonor(sunWindow,uv,scene,faces,cells,details,texels,actors,p,geometry,absorbers,alpha,outer);
					} else {
						donor=giSolarDonor(sunWindow,uv,scene,faces,cells,details,texels,actors,p,geometry,absorbers,alpha,GiLocalScene{});
					}
					if (GI_LOOK_CLOUD_SUN && donor.atFace.w != 0) donor.incoming.xyz *= giLookCloudSun(donor.atFace.xyz, p, sampler);
				}
				float3 sun = giConnectSolar(donor,origin,n,sunWindow,aperture,scene,cells,p,absorbers,alpha)*p.settings.x;
				light += sun;
				daylight += dot(sun, float3(.2126, .7152, .0722));
			}
			if (!GI_BOUNCE_PASS && GI_HAS_MIRROR_POINTS)
				light+=giRelayedPoint(origin,n,GiScatter{},scene,faces,cells,sampler,p,geometry,rng,absorbers,alpha,&movingReactivity)*p.settings.x;
			uint connections = GI_HAS_LIGHT_PATHS ? (p.control.x >> 16u) & 15u : 0u;
			device const GiSolarSample *secondarySun = GI_HAS_SECONDARY && GI_HAS_APERTURES && p.sun.w > 3.5 && any(p.sun.rgb > 0) ? solarSamples : nullptr;
			device const GiLightVertexPool *secondaryEmitters = GI_HAS_SECONDARY && connections ? &lightVertices : nullptr;
			if (!GI_BOUNCE_PASS && connections)
				light += p.settings.x*giConnectLightVertices(origin,n,aperture,lightVertices,(p.control.x&(1u<<20))!=0,sampler,connections,scene,cells,side,absorbers,rng,alpha);
			if (!GI_BOUNCE_PASS && (p.settings.w > .5 || sampler.moving)) {
				float3 direct = giDirectLights(origin,n,scene,cells,sampler,p,aperture,rng,absorbers,alpha,&movingReactivity,&actorShadow,GiScatter{},GiSamplePixel{xy,pathIndex,true},0,
				                               changes.maximum.w > 0 ? &shadowEdit : nullptr, p.settings.z > 1.5 ? &sourcePowerChange : nullptr,
				                               false, separateHand && !guide.plant ? &hand : nullptr, primaryArea, remember ? &memory : nullptr);
				light += direct;
				if (GI_CACHE_DEPOSIT) cacheLamp += direct;
			}
			float pdf, weight;
			uint lobe = 4;
			float4 hit = 0;
			float3 direction = reuseBounces
				? giBounceDirection(bounceMixture, origin, n, giBounceSample(xy, sampleKey, sequence, p.control.z), aperture, pdf, weight, lobe)
				: giGuidedDirection(origin, n, giScreenSample(xy, sampleKey, sequence), aperture, pdf, weight);
			if (weight > 0) {
				float3 incoming;
				float incomingDaylight = 0;
				GiBounceSample found = {};
				if (GI_HAS_REMOTE) {
					GiOuterScene outer{outerTree,outerData,outerParams.info.x,outerParams.info.y,p.grid.xyz-outerParams.origin.xyz};
					incoming = giPixelIncoming(origin,n,direction,scene,faces,cells,sampler,p,geometry,pdf,
					                           rng,absorbers,alpha,details,texels,outer,sunWindow,connections > 0,secondaryEmitters,secondarySun,primaryArea,memory.held,
					                           reuseBounces ? &hit : nullptr, &incomingDaylight, reservoirs && segments != 1 ? &found : nullptr,
					                           GI_CACHE_DEPOSIT && GI_CACHE_BOUNCE ? &cache : nullptr, cacheRefresh, segments);
				} else {
					incoming = giPixelIncoming(origin,n,direction,scene,faces,cells,sampler,p,geometry,pdf,
					                           rng,absorbers,alpha,details,texels,GiLocalScene{},sunWindow,connections > 0,secondaryEmitters,secondarySun,primaryArea,memory.held,
					                           reuseBounces ? &hit : nullptr, &incomingDaylight, reservoirs && segments != 1 ? &found : nullptr,
					                           GI_CACHE_DEPOSIT && GI_CACHE_BOUNCE ? &cache : nullptr, cacheRefresh, segments);
				}
				light += weight * incoming;
				daylight += weight * incomingDaylight;
				if (reservoirs && found.taken) {
					// The sample stands for cosine over density of solid angle, which is pi times the path's weight.
					float share = GI_PI * weight * dot(found.radiance, float3(.2126, .7152, .0722));
					bool finite = (as_type<uint>(share) & 0x7f800000u) != 0x7f800000u;
					if (finite && share > 0) {
						foundSum += share;
						if (giRandom(keep) * foundSum < share) {
							kept = found;
							keptCosine = max(dot(n, direction), 0.);
						}
					}
				}
				if (reuseBounces) {
					float luma = dot(incoming, float3(.2126, .7152, .0722));
					giLearnBounce(learned, hit, luma * max(dot(n, direction), 0.), luma * weight, lobe < 4 ? float4(bounces.point[lobe], 1) : float4(0));
				}
			} else if (reuseBounces) {
				giLearnBounce(learned, float4(0), 0, 0, lobe < 4 ? float4(bounces.point[lobe], 1) : float4(0));
			}
			if (GI_LEAF_LIGHT && guide.foliage) {
				light = leafLight + (light - leafLight) * leafWeight;
				hand = leafHand + (hand - leafHand) * leafWeight;
				daylight = leafDaylight + (daylight - leafDaylight) * dot(leafWeight, float3(.2126, .7152, .0722));
			}
		}
		if (remember) rememberedLights = giStoreLights(memory, sampler);
		if (reuseBounces) rememberedBounces = giStoreBounce(learned, side);
		// (GI_BOUNCE_PASS: its light reaches the receiver through the reuse pass, which adds it to the direct pass's deposit)
		if (GI_CACHE_DEPOSIT && !GI_BOUNCE_PASS) {
			// The light cache (ptgi_cache.metal): this receiver's paths, before its albedo, go to the lattice node nearest it, the
			// next-event share as lamp light and the rest as onward light. Not from a sheet, an entity or leaves passing light
			// (their receiving side changes), a texel that traced nothing, one whose sampled light an entity shadowed, under
			// look.reach (the visible surface's own gain) or in a frame with moving lights. A full block's face lies on its
			// solid cell's side, which the depth's rounding cannot move.
			uint key = 0;
			bool deposit = !guide.plant && !guide.entity && !(GI_LEAF_LIGHT && guide.foliage) && samples > 0 && actorShadow == 0 &&
			               sampler.reach.strength <= 0 && !(cache.flags & GI_CACHE_NO_DEPOSITS) && all(isfinite(light)) && all(light >= 0);
			float3 at = local;
			uint axis = abs(rasterNormal.x) > .5 ? 0 : abs(rasterNormal.y) > .5 ? 1 : 2;
			if (deposit && cells[giIndex(uint3(solid), side)].albedo.w == 1) at[axis] = float(solid[axis] + (rasterNormal[axis] > 0 ? 1 : 0));
			GiCachePlace place;
			if (deposit && giCachePlace(at, rasterNormal, place)) key = giCacheKey(cache, place, int(round(place.u)), int(round(place.v)));
			if (giCacheDeposit(cache, key, max(cacheLamp, 0.0), max(light - cacheLamp, 0.0), daylight, float(samples)) && reservoirs)
				cacheKept = uint2(key, samples);
		}
		const float3 luminance = float3(.2126, .7152, .0722);
		if (!GI_BOUNCE_PASS && GI_DIMENSIONS && p.sky.w > 1.5) {
			// The ambient floor: steady environmental light, so it counts with the daylight share.
			float3 ambient = giDimensionOpen(p.sky.rgb, rasterNormal) * (GI_DIMENSION_FLOOR * float(samples));
			light += ambient;
			daylight += dot(ambient, luminance);
		}
		if (reservoirs) {
			// (GI_BOUNCE_SPLIT: 2, a receiver whose bounce the lattice's samples give it)
			foundLight.w = GI_BOUNCE_SPLIT ? 2 : 1;
			float keptLight = dot(kept.radiance, luminance), keptTarget = keptLight * keptCosine;
			if (foundSum > 0 && keptTarget > 0) {
				// What the kept sample stands for, as solid angle at this receiver: the others' shares over its own target.
				foundPoint = float4(kept.position, foundSum / (float(samples) * keptTarget));
				foundLight.xyz = giPackBounce(kept.radiance, kept.daylight / keptLight, kept.normal);
			}
		}
		float total = dot(light, luminance);
		if (total > 0) lampShare = saturate(1. - daylight / total);
		float paths = float(GI_YOUNG_SKIP ? max(samples, 1u) : samples); // (a skipped texel traced none: its light is 0)
		light *= filteringAlbedo / paths;
		if (separateHand) hand *= filteringAlbedo / paths;
		n = rasterNormal;
	}
	if (GI_BOUNCE_PASS) {
		// The bounce light that could not be a sample (a first hit on an entity, a sheet, leaves passing light or a metal)
		// counts on this texel alone, so it stands for the cycle's other frames as well; alpha its daylight share.
		// The sample is written on every lattice texel, empty where the receiver keeps its whole path: the direct pass
		// leaves the lattice's texels to this pass.
		if (reservoirs) radiance.write(half4(half3(giStoredRadiance(light * float(bounceCycle))), half(1. - lampShare)), xy);
		bouncePoint.write(foundPoint, xy);
		bounceLight.write(foundLight, xy);
		return;
	}
	if ((p.movers.w & 1u) != 0) {
		// Terrain uses the otherwise-unused low history bits. Reject an appearing
		// or departing cast shadow at its reprojected receiver, including offscreen motion.
		if (!guide.entity) {
			signature = actorShadow;
			if (valid && hasPrevious && !(last >> 16u) && (last & 65535u) != actorShadow) entityReject = true;
			if (GI_ACTOR_SHADE && valid && hasPrevious) {
				float3 own = light / max(filteringAlbedo, float3(.02));
				actorEdge = giActorShadowsMoved(local + p.grid.xyz, n, max3(own.x, own.y, own.z), p, actors, cells, side);
			}
		}
		currentEntity.write(uint4(signature), xy);
	}
	// Keep linear HDR through reconstruction. Tone mapping, eye adaptation and the HUD happen later.
	// Alpha: zero marks an invalid texel; otherwise 1 + the share of the light that is not daylight. The compute
	// filter (settings.z 2) scales its steady history limit by the daylight share. MetalFX keeps the plain 1.
	// GI_YOUNG_SKIP: a texel that skipped this frame is valid without a sample (GI_YOUNG_SKIPPED).
	float stored = GI_YOUNG_SKIP && youngSkipped ? GI_YOUNG_SKIPPED : 1 + (p.settings.z > 1.5 ? lampShare : 0);
	radiance.write(half4(half3(giStoredRadiance(light)), valid ? stored : 0), xy);
	if (GI_HAS_LIGHT_MEMORY && (p.control.x & GI_TRY_LIGHT_MEMORY)) lightMemoryAfter.write(rememberedLights, xy);
	if (GI_HAS_BOUNCE_REUSE && (p.control.x & GI_TRY_BOUNCE_REUSE)) {
		bounceMemoryAfter.write(samplingBounces, uint2(2 * xy.x, xy.y));
		bounceMemoryAfter.write(rememberedBounces, uint2(2 * xy.x + 1, xy.y));
	}
	if (GI_CACHE_RECORDS) cacheRecord.write(uint4(cacheKept, 0, 0), xy);
	// (GI_BOUNCE_SPLIT: a lattice texel's sample is the bounce pass's, also where this pass skipped the texel)
	if (GI_HAS_RESERVOIRS && !(GI_BOUNCE_SPLIT && giBounceOn(int2(xy), bounceCycle, bounceFrame))) {
		bouncePoint.write(foundPoint, xy);
		bounceLight.write(foundLight, xy);
	}
	if (separateHand) handDirect.write(half4(half3(giStoredRadiance(hand)), 1), xy);
	// Compute uses the spare albedo alpha to distinguish fading light from a moving light.
	bool partialReceiver = p.settings.z > 1.5 && valid && !guide.entity && !guide.plant &&
	                     abs(dot(position,n)) < .25 * length(position) && cells[giIndex(uint3(solid),side)].albedo.w != 1.;
	ushort powerBits = as_type<ushort>(half(1. - sourcePowerChange)) | (partialReceiver ? 0x8000u : 0u);
	// At stable power the unused range below -1 stores the global quad ID.
	// Large registries use the range above +1 for an exact local ordinal.
	// A changed source keeps its full signed power, including negative zero.
	if (partialReceiver && any(p.screen.xy != p.screen.zw) && sourcePowerChange == 0 && !guide.foliage) {
		device const GiCell &cell = cells[giIndex(uint3(solid), side)];
		if (cell.albedo.w == 2 && cell.sky.z < 0) {
			uint face = giBakedFace(local, local, solid, n, uint(-cell.sky.z-1), uint(cell.sky.w), modelRects);
			if (face < 0x3fffu) powerBits = ushort(0xbc01u + face);
			else if (face != ~0u) powerBits = ushort(0x3c01u + face - uint(-cell.sky.z-1));
		}
	}
	diffuse.write(half4(half3(valid ? filteringAlbedo : float3(1)), as_type<half>(powerBits)), xy);
	half surfaceClass = guide.plant ? 3 : guide.entity ? 1 : 0;
	int2 offset = int2(raster) - int2(centerRaster);
	if (valid && any(offset != 0)) {
		int code = (offset.x + 2) + 5 * (offset.y + 2);
		surfaceClass = guide.entity ? half(4 + code) : -half(1 + code);
	}
	normal.write(half4(half3(valid ? n : float3(0, 1, 0)), surfaceClass), xy);
	guideDepth.write(float4(z), xy);
	mask.write(half4(valid ? 0 : 1), xy);
	// The validity mask disables denoising; this separate mask only reduces temporal reuse.
	float distance = length(max(max(changes.minimum.xyz - local, local - changes.maximum.xyz), 0.0));
	float edited = max(movingReactivity, changes.minimum.w * (1.0 - smoothstep(4.0, 12.0, distance)));
	for (uint i = 0; i < 3 && changes.earlier[i].minimum.w > 0; i++) {
		constant GiChangedRegion &region = changes.earlier[i];
		float oldDistance = length(max(max(region.minimum.xyz-local, local-region.maximum.xyz), 0.0));
		edited = max(edited, region.minimum.w * (1.0 - smoothstep(4.0, 12.0, oldDistance)));
	}
	// Invalidate history at changed nearby receivers on the publication frame. The
	// geometry may be stationary while the surface that illuminated it has disappeared.
	// Root translation is known; independently animated limbs still need conservative temporal reuse.
	if (guide.plant)
		edited = max(edited, saturate(length(bladeMotion) * 5));
	if (guide.entity) edited = max(edited, any(abs(translation) > 1e-5) ? .6 : .25);
	edited = max(edited, actorEdge); // (GI_ACTOR_SHADE)
	// A change to a bright distant lamp can dominate a dark receiver without a
	// nearby geometry edit. Its inverse-square bound scales with the source
	// change and is tested only on the frame that publishes the edited scene.
	// (mcopt.shade.ptgi.test.lampEditReach, on by default: beyond GI_LAMP_EDIT_NEAR blocks of the changed lamps a receiver
	// restarts only for a lamp whose own change passes the bound and that it can see, giLampSight. The bound alone, with
	// no sight and the summed change of every lamp at the box's distance, restarted most of a night view at 96 blocks for
	// a lamp toggled 40 blocks away behind walls: the dimmer the view, the lower the threshold. Within the near distance,
	// where light from the lamp reaches round a doorway or off the next wall, nothing changes.)
	bool emitterReject = false;
	if (valid && changes.emitterMinimum.w > 0 && p.settings.w > .5) {
		float3 delta = max(max(changes.emitterMinimum.xyz-local,local-changes.emitterMaximum.xyz),0.);
		float potential = changes.emitterMinimum.w / max(dot(delta,delta),.25);
		float visible = max(.001 / max(gpu[44],.001), .10 * max(light.r,max(light.g,light.b)));
		emitterReject = potential >= visible;
		if (emitterReject && changes.lampInfo.x > 0 && length(delta) > GI_LAMP_EDIT_NEAR) {
			emitterReject = false;
			for (uint i = 0; i < min(changes.lampInfo.x, 4u) && !emitterReject; i++) {
				float4 lamp = changes.lamps[i];
				float3 away = max(max(lamp.xyz - local, local - (lamp.xyz + 1.)), 0.);
				if (lamp.w / max(dot(away, away), .25) < visible) continue;
				emitterReject = giLampSight(local + .02 * n, lamp.xyz + .5, int3(lamp.xyz), cells, side);
			}
		}
	}
	// An offscreen receiver has no prior observation. A zero motion vector at a
	// camera cut would instead point to a different patch of the same wall.
	bool rejectHistory = !usablePrevious || emitterReject || entityReject || shadowEdit.crosses;
	if (rejectHistory) edited = 1;
	if (valid && (rejectHistory || distance < changes.maximum.w))
		velocity = p.screen.zw * 2.0;
	motion.write(half4(half2(velocity), 0, 0), xy);
	reactive.write(half4(valid ? edited : 1.0), xy);
	if (all(xy == 0))
		exposure.write(half4(half(clamp(gpu[44], .0001, 60000.0))), uint2(0));
	// What the schedule did here, for the fixtures: the paths traced, 64 a valid texel, 128 a young one (bits 0-5, 6, 7).
	if (GI_YOUNG_SCHEDULE)
		youngTally.write(uint4(min(youngTraced, 63u) | (valid ? 64u : 0u) | (valid && youngBefore < GI_YOUNG_FRAMES ? 128u : 0u)), xy);
}
