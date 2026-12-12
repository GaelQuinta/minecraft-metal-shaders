// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Bounce sample reuse, a test switch off by default (mcopt.shade.ptgi.test.bounceReuse; GI_HAS_RESERVOIRS in the path
// kernel). Most of the noise of bounced light is the direction of the first bounce: a cosine-sampled ray rarely lands on
// the one patch that lights the room. The path kernel therefore hands over what its first bounce found at a diffuse
// terrain hit (GiBounceSample: the hit, its normal, the radiance leaving it) instead of adding it, and a pass of this
// file, which runs between the trace and the filter, lets each texel choose between its own sample and those that
// nearby texels of the same surface found, in proportion to the light each would bring here, and adds the chosen one's
// light (resampled importance sampling over reconnected paths: Ouyang et al. 2021, "ReSTIR GI"; Lin et al. 2022 for the
// combination).
//
// The expected light is that of the path's own estimate. A sample is a point y on a surface with its radiance; a texel
// could have drawn y itself only if y lies in front of it, faces it and nothing stands between (its domain). A sample
// taken from one domain is weighted by that domain's share among the domains that could have drawn it, which is a
// partition of one. Whether this receiver sees a borrowed sample is one shadow ray, which its light needs anyway;
// whether a lender's receiver sees this texel's own sample is one more, cast only when that sample is the one chosen.
// The choice itself uses the shares without the shadow rays, and the chosen sample's weight is then corrected to the
// exact one, so the choice only moves variance.
//
// Two passes, chosen by native code (mcgireservoirs.h):
// - gi_bounce_resample, the default: this frame's samples alone. GiReservoirFrame.limits.w nearby texels each offer
//   the sample their path found this frame, each paired with this texel's own (pairwise weights, Bitterli 2022, with
//   the lender's side counted GI_RESERVOIR_TRUST times); one shadow ray a texel. Nothing is kept between frames, so
//   nothing can go stale: a changed scene is followed exactly as without the switch, and the frames stay as
//   independent as the paths are, which the temporal filter's long history relies on.
// - gi_bounce_reservoirs, for measurement (limits.x the largest count kept): each texel also keeps one sample, the area
//   it stands for and a count of the samples behind it, and chooses among this frame's, its own of last frame and one
//   neighbour's of last frame; up to two shadow rays a texel. Raw frames are far calmer, but they share samples for as
//   many frames as the count allows, and the filter, whose history already averages hundreds of frames, loses more to
//   that than it gains. What is kept can go stale: native code starts every reservoir anew when an emitter or the sun
//   and sky change, on a history reset and when the traced volume jumps, and the pass drops those whose receiver or
//   sample lies within GI_RESERVOIR_EDIT blocks of a geometry edit on the frame that publishes it, as the light and
//   bounce memories do. A sample its receiver no longer sees adds nothing and leaves the reservoir without one, its
//   count kept: dropping the count as well would favour the frames that found light.
struct GiReservoirFrame {
	float4 shift;             // last frame's grid origin minus this one's, in blocks; w: 1 when last frame's reservoirs may be read
	float4 editLow, editHigh; // the cells a publication changed this frame; editLow.w > 0 on that frame
	uint4 limits;             // largest count kept, lenders' radius in texels, frame number, lenders
};
constant float GI_RESERVOIR_NEAR = .03, GI_RESERVOIR_EDIT = 12.;
constant uint GI_RESERVOIR_LENDERS = 8;
// Within a pair the lender's sample counts this many times the texel's own. At 1 the texel's own sample keeps half of
// the weight, which leaves the raw frame noisier but keeps more of the path sequence's spread over frames; with as many
// as there are lenders every sample weighs alike, the calmest raw frame. Measured on the filtered image a few frames
// after a reset, 2 was the best of 1, 2, 3 and the number of lenders indoors, and within 3% of the best outdoors.
constant float GI_RESERVOIR_TRUST = 2.;
struct GiReservoir {
	float3 point, normal, radiance; // the sample: grid-local hit, its normal, the radiance leaving it
	float share;                    // daylight share of that radiance
	float area;                     // the surface area the sample stands for; zero: no sample
	float count;                    // samples behind it; zero: no reservoir
	float3 receiver, facing;        // the path origin and normal of the texel that kept it
};
// The geometry term between a receiver and a sample point, zero where one does not face the other.
static float giReservoirGeometry(float3 receiver, float3 facing, float3 point, float3 normal) {
	float3 d = point - receiver;
	float d2 = max(dot(d, d), 1e-8);
	return max(dot(facing, d), 0.) * max(-dot(normal, d), 0.) / (d2 * d2);
}
// This frame's sample of a texel, with the receiver the path kernel traced it from.
static GiReservoir giFoundReservoir(int2 at, int2 size, constant GiPixelParams &p, texture2d<half, access::read> normals,
                                    texture2d<float, access::read> depths, texture2d<float, access::read> foundPoints,
                                    texture2d<uint, access::read> foundLights) {
	GiReservoir r = {};
	if (any(at < 0) || any(at >= size)) return r;
	uint4 found = foundLights.read(uint2(at));
	if (!found.w) return r;
	float4 guide = float4(normals.read(uint2(at)));
	r.facing = guide.xyz;
	r.receiver = giUnproject(giObservedRaster(uint2(at), guide.w, p), depths.read(uint2(at)).x, p) - p.grid.xyz + r.facing * .003;
	r.count = 1;
	float4 point = foundPoints.read(uint2(at));
	if (point.w > 0) {
		float4 light = giBounceRadiance(found.xyz);
		r.point = point.xyz;
		r.normal = giUnpackDirection(found.z);
		r.radiance = light.rgb;
		r.share = light.a;
		// From the solid angle the path's sample stands for to the area: d^2 over the cosine at the hit.
		float3 d = point.xyz - r.receiver;
		float facing = -dot(r.normal, d);
		r.area = facing > 0 ? point.w * dot(d, d) * length(d) / facing : 0.;
	}
	return r;
}
static GiReservoir giReadReservoir(int2 at, int2 size, constant GiReservoirFrame &q, uint side,
                                   texture2d<float, access::read> points, texture2d<uint, access::read> lights,
                                   texture2d<uint, access::read> receivers) {
	GiReservoir r = {};
	if (any(at < 0) || any(at >= size)) return r;
	uint4 light = lights.read(uint2(at));
	if (!light.w) return r;
	uint4 from = receivers.read(uint2(at));
	float4 point = points.read(uint2(at));
	r.receiver = as_type<float3>(from.xyz) + q.shift.xyz;
	r.facing = giUnpackDirection(from.w);
	r.count = float(light.w);
	r.point = point.xyz + q.shift.xyz;
	float4 radiance = giBounceRadiance(light.xyz);
	r.radiance = radiance.rgb;
	r.share = radiance.a;
	r.normal = giUnpackDirection(light.z);
	// A sample that left the traced volume with a move of its origin has no surface to be seen on.
	r.area = all(r.point >= 0.) && all(r.point < float(side)) ? point.w : 0.;
	// A geometry edit can change the light at any sample near it and what any receiver near it sees.
	if (q.editLow.w > 0) {
		float3 toReceiver = max(max(q.editLow.xyz - r.receiver, r.receiver - q.editHigh.xyz), 0.);
		float3 toPoint = max(max(q.editLow.xyz - r.point, r.point - q.editHigh.xyz), 0.);
		if (length(toReceiver) < GI_RESERVOIR_EDIT || (r.area > 0 && length(toPoint) < GI_RESERVOIR_EDIT)) r = GiReservoir{};
	}
	return r;
}
// Another texel lends to this receiver only from the same surface: which texels lend depends on the surfaces alone,
// never on what they found.
static bool giReservoirSurface(GiReservoir r, float3 origin, float3 normal, float reach) {
	float3 d = r.receiver - origin;
	return r.count > 0 && dot(r.facing, normal) > .9 && abs(dot(d, normal)) < .05 && dot(d, d) < reach * reach;
}
static bool giReservoirSees(float3 from, float3 to, float3 toNormal, GiAcceleration scene,
                            intersection_function_table<triangle_data, instancing> alpha) {
	GiIntersector shadow;
	shadow.assume_geometry_type(geometry_type::triangle);
	shadow.accept_any_intersection(true);
	float3 d = to + toNormal * .002 - from;
	float span = length(d);
	if (span < .004) return true;
	return shadow.intersect(ray(from, d / span, .001, span - .002), scene, alpha).type == intersection_type::none;
}
static bool giReservoirFinite(float value) {
	return (as_type<uint>(value) & 0x7f800000u) != 0x7f800000u;
}
// A trace texel's footprint on its surface at this distance, in blocks.
static float giReservoirTexel(float3 origin, constant GiPixelParams &p) {
	return length(origin + p.grid.xyz) * 2. / (abs(p.projection[1][1]) * p.screen.w);
}
// The traced light plus the chosen sample's: carried is the sum of the weights it stands for, at its exact share.
// bounce, when given: the added light per unit albedo (rgb) and its daylight luminance (w), for the light cache.
static half4 giResampledLight(half4 base, float3 point, float3 leaving, float share, float carried, float3 origin, float3 reflectance,
                              constant GiPixelParams &p, device const uint *cellStorage, constant GiAbsorbers &absorbers,
                              thread float4 *bounce = nullptr) {
	const float3 luminance = float3(.2126, .7152, .0722);
	float3 added = 0;
	if (carried > 0) {
		float3 d = point - origin;
		float span = length(d);
		float3 through = giTransmission(origin, d / span, span, giGrid(cellStorage), uint(p.grid.w), absorbers);
		// Lambert's cosine over pi, the geometry term and the area the sample stands for: all but pi are in carried, over
		// the sample's own luminance.
		added = leaving * through * (carried / (GI_PI * dot(leaving, luminance)));
	}
	// The path kernel's light is already times the filter's albedo; its alpha is 1 + the share that is not daylight.
	float3 light = float3(base.rgb), extra = added * reflectance;
	bool3 finite = (as_type<uint3>(extra) & 0x7f800000u) != 0x7f800000u;
	extra = select(float3(0), extra, finite);
	if (bounce) {
		float3 kept = select(float3(0), added, finite && (as_type<uint3>(added) & 0x7f800000u) != 0x7f800000u);
		*bounce = float4(kept, dot(kept, luminance) * share);
	}
	float before = dot(light, luminance), more = dot(extra, luminance);
	float daylight = before * saturate(2. - float(base.a)) + more * share;
	float lampShare = before + more > 0 ? saturate(1. - daylight / (before + more)) : 0.;
	return half4(half3(min(light + extra, 60000.)), p.settings.z > 1.5 ? half(1. + lampShare) : base.a);
}
kernel void gi_bounce_resample(
    GiAcceleration scene [[buffer(0)]], device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]], constant GiAbsorbers &absorbers [[buffer(14)]],
    constant GiReservoirFrame &q [[buffer(15)]],
    texture2d<half, access::read> traced [[texture(0)]], texture2d<half, access::read> albedo [[texture(1)]],
    texture2d<half, access::read> normals [[texture(2)]], texture2d<float, access::read> depths [[texture(3)]],
    texture2d<float, access::read> foundPoints [[texture(5)]], texture2d<uint, access::read> foundLights [[texture(6)]],
    texture2d<half, access::write> radiance [[texture(13)]],
    texture2d<half, access::read> residual [[texture(14), function_constant(GI_BOUNCE_SPLIT)]],
    constant GiCacheArgs &cache [[buffer(25), function_constant(GI_CACHE_DEPOSIT)]],
    texture2d<uint, access::read> cacheRecord [[texture(15), function_constant(GI_CACHE_DEPOSIT)]],
    uint2 xy [[thread_position_in_grid]]) {
	int2 size = int2(p.screen.zw);
	if (any(int2(xy) >= size)) return;
	half4 base = traced.read(xy);
	GiReservoir mine = giFoundReservoir(int2(xy), size, p, normals, depths, foundPoints, foundLights);
	// (GI_BOUNCE_SPLIT: also a texel the young paths' skip left out this frame, GI_YOUNG_SKIPPED, which takes no sample;
	// its lattice texel's bounce sample still lends)
	if (mine.count <= 0 || (GI_BOUNCE_SPLIT && abs(float(base.a) - GI_YOUNG_SKIPPED) < .0625)) {
		// No receiver here, or one the path kernel kept to itself: its light is complete.
		radiance.write(base, xy);
		return;
	}
	const float3 luminance = float3(.2126, .7152, .0722);
	// GI_BOUNCE_SPLIT (mcopt.shade.ptgi.test.bounceScale): only the texels of this frame's bounce lattice traced a bounce
	// (ownBounce; the others' foundLights.w is 2) and only they lend. Every texel keeps the pairwise weights as before, its
	// own domain one of each pair, whether or not it traced this frame: a texel's own technique is sampled on one frame of
	// the cycle, so its own sample, when it has one, is taken times the cycle (Russian roulette over the cycle), and the
	// lenders' samples keep their bounded share (a sample near this receiver and far from the lender's, whose geometry
	// term here is huge, gets little of it). A lattice texel also adds the bounce light its path could not hand over as a
	// sample (the bounce pass's residual, already times the cycle).
	uint cycle = GI_BOUNCE_SPLIT ? giBounceCycle(p) : 1u;
	bool ownBounce = !GI_BOUNCE_SPLIT || foundLights.read(xy).w == 1u;
	float4 residualLight = 0; // (GI_CACHE_DEPOSIT: what the residual adds, per unit albedo, and its daylight luminance)
	if (GI_BOUNCE_SPLIT && ownBounce) {
		float4 more = float4(residual.read(xy));
		if (GI_CACHE_DEPOSIT) {
			float3 per = more.rgb / max(float3(albedo.read(xy).rgb), 1e-4);
			residualLight = float4(per, dot(per, luminance) * more.a);
		}
		float before = dot(float3(base.rgb), luminance), add = dot(more.rgb, luminance);
		float daylight = before * saturate(2. - float(base.a)) + add * more.a;
		float lampShare = before + add > 0 ? saturate(1. - daylight / (before + add)) : 0.;
		base = half4(half3(min(float3(base.rgb) + more.rgb, 60000.)), p.settings.z > 1.5 ? half(1. + lampShare) : base.a);
	}
	float3 origin = mine.receiver, normal = mine.facing;
	uint rng = giHash(xy.x + xy.y * uint(size.x) ^ giHash(q.limits.z + 0x2545f491u) * 0x9e3779b9u);
	// Each lender is paired with this texel: of the pair's two samples, each is weighted by its own domain's geometry
	// term over the sum of the two, and the pairs are averaged. Lenders are taken one at a time and nothing of them is
	// kept but the borrowed sample chosen so far and the pair chosen so far for the test of this texel's own sample, so
	// that little is alive across the one shadow ray (a ray kernel saves what is alive at each cast).
	uint lenders = 0, wanted = min(q.limits.w, GI_RESERVOIR_LENDERS);
	float radius = float(max(q.limits.y, 1u));
	float reach = (radius + 2.) * giReservoirTexel(origin, p) * 4. + .02;
	float here = mine.area > 0 ? giReservoirGeometry(origin, normal, mine.point, mine.normal) : 0.;
	const float trust = GI_RESERVOIR_TRUST;
	float pairs = 0;                // the sum over lenders of this texel's part of the pair, at its own sample
	float gains = 0;                // the sum over lenders of the rest of the pair: what that part gains if they cannot see it
	float3 pairReceiver = 0;        // one lender's receiver, drawn in proportion to that gain
	float borrowed = 0, borrowedShare = 0; // the lenders' weights (before the division by their number); the chosen one
	float3 borrowedPoint = 0, borrowedNormal = 0, borrowedLeaving = 0;
	// (GI_BOUNCE_SPLIT: the first four are the nearest lattice texels around this one, so that a texel by an edge or on a
	// narrow strip finds those of its surface; the rest are drawn as before and moved to the nearest lattice texel)
	int side = GI_BOUNCE_SPLIT ? int(giBounceSide(cycle)) : 0, ring = cycle < 4u ? 1 : ownBounce ? side : (side + 1) / 2;
	for (uint i = 0; i < wanted; i++) {
		float angle = 6.2831853 * giRandom(rng), away = radius * sqrt(giRandom(rng));
		int2 offset = int2(round(away * float2(cos(angle), sin(angle))));
		if (GI_BOUNCE_SPLIT && i < 4u) {
			// along the axes from a lattice texel of an s x s lattice and from any other of a checkerboard; diagonally else
			int sign = i & 1u ? ring : -ring;
			offset = (cycle < 4u) != ownBounce ? (i < 2u ? int2(sign, 0) : int2(0, sign)) : int2(sign, i < 2u ? -ring : ring);
		}
		if (all(offset == 0)) continue;
		int2 at = int2(xy) + offset;
		if (GI_BOUNCE_SPLIT) {
			at = giBounceSnap(at, cycle, giBounceFrame(p, q.limits.z));
			if (all(at == int2(xy))) continue;
		}
		GiReservoir near = giFoundReservoir(at, size, p, normals, depths, foundPoints, foundLights);
		if (!giReservoirSurface(near, origin, normal, reach)) continue;
		lenders++;
		float pick = giRandom(rng), pickPair = giRandom(rng);
		if (here > 0) {
			float theirs = giReservoirGeometry(near.receiver, near.facing, mine.point, mine.normal);
			float part = here / (here + trust * theirs), gain = 1. - part;
			pairs += part;
			gains += gain;
			if (gain > 0 && pickPair * gains < gain) pairReceiver = near.receiver;
		}
		if (!(near.area > 0)) continue;
		float own = giReservoirGeometry(near.receiver, near.facing, near.point, near.normal);
		float mineThere = giReservoirGeometry(origin, normal, near.point, near.normal);
		if (!(own > 0) || !(mineThere > 0)) continue;
		float weight = trust * own / (trust * own + mineThere) * dot(near.radiance, luminance) * mineThere * near.area;
		if (!(weight > 0) || !giReservoirFinite(weight)) continue;
		borrowed += weight;
		if (pick * borrowed < weight) {
			borrowedPoint = near.point;
			borrowedNormal = near.normal;
			borrowedLeaving = near.radiance;
			borrowedShare = near.share;
		}
	}
	float kept = 0;
	if (here > 0) {
		kept = (lenders ? pairs / float(lenders) : 1.) * float(cycle) * dot(mine.radiance, luminance) * here * mine.area;
		if (!(kept > 0) || !giReservoirFinite(kept)) kept = 0;
	}
	if (lenders) borrowed /= float(lenders);
	if (!giReservoirFinite(borrowed)) borrowed = 0;
	// The chosen sample and the sum of the weights it carries, corrected to its exact share by one shadow ray: from is
	// the end the ray starts at, blocked what the sum is multiplied by if something stands between.
	float sum = kept + borrowed, carried = 0, blocked = 1, share = 0;
	float3 point = 0, pointNormal = 0, leaving = 0, from = origin;
	bool cast = false;
	if (sum > 0) {
		carried = sum;
		if (giRandom(rng) * sum < borrowed) {
			// A borrowed sample: its lender saw it, so its share stands if this receiver sees it too, and it brings
			// nothing if not.
			point = borrowedPoint; pointNormal = borrowedNormal; leaving = borrowedLeaving; share = borrowedShare;
			blocked = 0;
			cast = true;
		} else {
			// This texel's own sample. Its share assumed every lender could have drawn it; a lender that cannot see it
			// gives it the rest of their pair. One lender is tested, drawn in proportion to that rest, and if it cannot
			// see the sample the share is taken as if none could, a whole one (pairs plus gains is the number of lenders):
			// on average the exact share, and never more than one, however small this texel's part of one pair is. (Drawn
			// in proportion to the part instead and given that pair's whole rest, as first written, a lender that faced
			// the sample far better than this texel multiplied it by the ratio, rarely but without bound.)
			point = mine.point; pointNormal = mine.normal; leaving = mine.radiance; share = mine.share;
			if (lenders && gains > 0) {
				from = pairReceiver;
				blocked = (pairs + gains) / pairs;
				cast = true;
			}
		}
	}
	if (cast && !giReservoirSees(from, point, pointNormal, scene, alpha)) carried *= blocked;
	float4 bounce = 0;
	radiance.write(giResampledLight(base, point, leaving, share, carried, origin, float3(albedo.read(xy).rgb), p, cellStorage, absorbers,
	                                GI_CACHE_DEPOSIT ? &bounce : nullptr), xy);
	if (GI_CACHE_DEPOSIT) {
		// The light cache (ptgi_cache.metal): the bounce this receiver took, and the bounce pass's residual, join the deposit
		// the path kernel made for it this frame, per path as that deposit's sums are.
		uint2 record = cacheRecord.read(xy).xy;
		float4 more = (bounce + residualLight) * float(record.y);
		if (all(isfinite(more))) giCacheDepositMore(cache, record.x, max(more.rgb, 0.0), max(more.w, 0.0));
	}
}
// The same with reservoirs kept between frames: for measurement.
kernel void gi_bounce_reservoirs(
    GiAcceleration scene [[buffer(0)]], device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]], constant GiAbsorbers &absorbers [[buffer(14)]],
    constant GiReservoirFrame &q [[buffer(15)]],
    texture2d<half, access::read> traced [[texture(0)]], texture2d<half, access::read> albedo [[texture(1)]],
    texture2d<half, access::read> normals [[texture(2)]], texture2d<float, access::read> depths [[texture(3)]],
    texture2d<half, access::read> motion [[texture(4)]],
    texture2d<float, access::read> foundPoints [[texture(5)]], texture2d<uint, access::read> foundLights [[texture(6)]],
    texture2d<float, access::read> oldPoints [[texture(7)]], texture2d<uint, access::read> oldLights [[texture(8)]],
    texture2d<uint, access::read> oldReceivers [[texture(9)]],
    texture2d<float, access::write> points [[texture(10)]], texture2d<uint, access::write> lights [[texture(11)]],
    texture2d<uint, access::write> receivers [[texture(12)]], texture2d<half, access::write> radiance [[texture(13)]],
    uint2 xy [[thread_position_in_grid]]) {
	int2 size = int2(p.screen.zw);
	if (any(int2(xy) >= size)) return;
	half4 base = traced.read(xy);
	GiReservoir mine = giFoundReservoir(int2(xy), size, p, normals, depths, foundPoints, foundLights);
	if (mine.count <= 0) {
		// No receiver here, or one the path kernel kept to itself: its light is complete and it keeps no reservoir.
		radiance.write(base, xy);
		points.write(float4(0), xy);
		lights.write(uint4(0), xy);
		receivers.write(uint4(0), xy);
		return;
	}
	const float3 luminance = float3(.2126, .7152, .0722);
	uint side = uint(p.grid.w);
	float3 origin = mine.receiver, normal = mine.facing;
	uint rng = giHash(xy.x + xy.y * uint(size.x) ^ giHash(q.limits.z + 0x2545f491u) * 0x9e3779b9u);
	float texel = giReservoirTexel(origin, p);
	// Three domains: this frame's path (0), the texel's own reservoir of last frame (1), a neighbour's (2).
	GiReservoir r[3] = {};
	r[0] = mine;
	if (q.shift.w > 0) {
		// The filter reads its history where the motion vector points; a rejected history points off the grid.
		float2 velocity = float2(motion.read(xy).xy);
		int2 from = int2(floor(float2(xy) + .5 + velocity));
		GiReservoir own = giReadReservoir(from, size, q, side, oldPoints, oldLights, oldReceivers);
		if (giReservoirSurface(own, origin, normal, 2. * texel + .02)) r[1] = own;
		if (q.limits.w) {
			// One nearby texel of the same plane, from a shrinking disc until one qualifies.
			float radius = float(q.limits.y);
			for (uint attempt = 0; attempt < 3 && r[2].count <= 0; attempt++, radius *= .5) {
				float angle = 6.2831853 * giRandom(rng), away = radius * sqrt(giRandom(rng));
				int2 offset = int2(round(away * float2(cos(angle), sin(angle))));
				if (all(offset == 0)) continue;
				GiReservoir near = giReadReservoir(from + offset, size, q, side, oldPoints, oldLights, oldReceivers);
				if (giReservoirSurface(near, origin, normal, (radius + 2.) * texel * 4. + .02)) r[2] = near;
			}
		}
	}
	// Choose one sample in proportion to its light here times the area it stands for, weighted between the domains by
	// their counts and geometry terms (no shadow rays yet).
	float sum = 0, chosenShare = 0;
	uint chosen = 3;
	for (uint i = 0; i < 3; i++) {
		if (!(r[i].area > 0) || r[i].count <= 0) continue;
		float here = giReservoirGeometry(origin, normal, r[i].point, r[i].normal);
		float total = 0, own = 0;
		for (uint j = 0; j < 3; j++) {
			if (r[j].count <= 0) continue;
			float g = r[j].count * giReservoirGeometry(r[j].receiver, r[j].facing, r[i].point, r[i].normal);
			total += g;
			if (j == i) own = g;
		}
		// A sample its own domain could not have drawn cannot be weighted; none should exist.
		if (!(own > 0) || !(here > 0)) continue;
		float share = own / total;
		float weight = share * dot(r[i].radiance, luminance) * here * r[i].area;
		if (!(weight > 0) || !giReservoirFinite(weight)) continue;
		sum += weight;
		if (giRandom(rng) * sum < weight) { chosen = i; chosenShare = share; }
	}
	GiReservoir y = {}, kept = {};
	float carried = 0;
	kept.count = min(r[0].count + r[1].count + r[2].count, float(max(q.limits.x, 1u)));
	// Its own sample was traced from here. Any other needs the shadow ray.
	if (chosen < 3 && (chosen == 0 || giReservoirSees(origin, r[chosen].point, r[chosen].normal, scene, alpha))) {
		y = r[chosen];
		// The exact share: only the domains whose receiver sees the sample could have drawn it.
		float total = 0, own = 0;
		for (uint j = 0; j < 3; j++) {
			if (r[j].count <= 0) continue;
			float g = r[j].count * giReservoirGeometry(r[j].receiver, r[j].facing, y.point, y.normal);
			if (j == chosen) own = g;
			else if (g > 0 && j != 0) {
				// (j == 0 is this receiver, which sees it.) Last frame's receiver of this texel stands where this one does.
				bool same = j == 1 && distance(r[1].receiver, origin) < GI_RESERVOIR_NEAR;
				if (!same && !giReservoirSees(r[j].receiver, y.point, y.normal, scene, alpha)) g = 0;
			}
			total += g;
		}
		carried = sum * (own / total) / chosenShare;
		kept.point = y.point;
		kept.normal = y.normal;
		kept.radiance = y.radiance;
		kept.share = y.share;
		kept.area = carried / (dot(y.radiance, luminance) * giReservoirGeometry(origin, normal, y.point, y.normal));
	}
	radiance.write(giResampledLight(base, y.point, y.radiance, y.share, carried, origin, float3(albedo.read(xy).rgb), p, cellStorage, absorbers), xy);
	bool sample = kept.area > 0 && giReservoirFinite(kept.area);
	points.write(float4(kept.point, sample ? kept.area : 0.), xy);
	uint3 packed = sample ? giPackBounce(kept.radiance, kept.share, kept.normal) : uint3(0);
	lights.write(uint4(packed, uint(kept.count)), xy);
	receivers.write(uint4(as_type<uint3>(origin), giPackDirection(normal)), xy);
}
