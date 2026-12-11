// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The world-space light cache, stage 1 (mcopt.shade.ptgi.test.lightCache; native side mcgicache.h; docs/dev/PTGI_ISOLATION.md).
// Off, nothing here is compiled into any pipeline the frame uses, nothing is allocated and nothing is bound.
//
// What it is. The light arriving at block surfaces, per unit albedo, kept across frames and across scene publications in
// a table keyed by world position. A node is a point of a quarter-block lattice laid on an axis-aligned face plane: its
// face direction, the plane's position along its normal in sixteenths of a block (full blocks on whole numbers, slabs and
// model boxes on sixteenths) and its two coordinates in the plane in quarter blocks, all wrapped to a 128-block window
// (giCacheKey). The grid is at most 96 blocks wide, so a node inside the grid has one world position; the resolve frees
// nodes that leave the grid, and the native side empties the table when the grid jumps further than the window allows.
// Neighbouring faces of a plane share the nodes on their common edges, so the light is continuous across a wall without
// filtering; the two sides of a full block are a block apart, so nothing leaks through it.
//
// What a node holds (GiCacheNode): running sums, each with the count of samples behind it, of three parts:
//   lamp    the direct light of placed lights and glowing blocks by next-event estimation at the node (RGB);
//   onward  everything else one diffuse bounce brings (sky, bounced sun and lamp light, emitters the continuation hits with
//           their MIS share), with the luminance of its daylight share beside it twice: as found, and divided by the
//           frame's daylight level (sky plus sun luminance), so that a reader can follow a changing sky at once;
//   sun     the shadowed cosine to the sun or moon times the transmission on the way, without the sun's colour (one
//           number, with its own count: only the feed casts that ray). No stage-1 reader takes it; the path end will.
// lamp + onward is what the mirrors' corner cache gathers at a corner (one direct-light sample and one diffuse path), and
// what the diffuse trace finds at its visible surface before it multiplies by the albedo, so both feed the same mean.
// The parts are kept apart so that a reader that samples its lights itself takes onward alone (the continuation's MIS
// share of a lamp is in onward, and next-event estimation with its weight adds the rest), and a reader that does not takes
// both.
//
// How it is fed (no extra rays in the trace): the diffuse trace adds each visible surface's estimate, its paths' light
// before the albedo, to the node nearest its receiver (function constant 75, giCacheDeposit), lanes of a SIMD group that
// fall on the same node adding theirs first. Readers list the nodes they read; gi_cache_feed, at the end of the frame,
// gives each listed node a few paths of its own while it is young and one now and then once it is settled, from points
// jittered within the node's square. The resolve (gi_cache_resolve, at the start of the frame) keeps each node a running
// mean over a window of frames, never fewer than a least number of samples (mcgicache.h), starts nodes anew beside a
// geometry edit and within reach of a changed lamp, cuts the samples of those within 32 blocks of an edit and of those
// unseen for two seconds (a reader then waits for new ones), and frees nodes that left the grid or were not seen for ten.
//
// How it is read (stage 1): a mirror's off-screen hit (water, glass, polished metal, the rough reflections) takes lamp +
// onward, interpolated bilinearly between the four nodes around it, times its albedo, in place of the paths it would
// trace, when all four hold at least `confident` samples (function constant 76, giCacheGather); otherwise it lights the
// hit as before and its claim makes the nodes exist for the feed.
constant bool GI_CACHE_DEPOSIT_SET [[function_constant(75)]];
constant bool GI_CACHE_DEPOSIT = is_function_constant_defined(GI_CACHE_DEPOSIT_SET) && GI_CACHE_DEPOSIT_SET;
constant bool GI_CACHE_READ_SET [[function_constant(76)]];
constant bool GI_CACHE_READ = is_function_constant_defined(GI_CACHE_READ_SET) && GI_CACHE_READ_SET;
struct GiCacheNode {
	// Twice the cache frame of its last deposit or read, plus one once a reader listed it for this frame's feed (atomic max,
	// so a deposit after the listing keeps the mark).
	atomic_uint touched;
	atomic_float lamp[3], onward[3];
	atomic_float daylight, daylightLevel; // the onward sum's daylight luminance as found, and divided by the frame's level
	atomic_float count;                   // samples behind lamp, onward and the daylight sums
	atomic_float sun, sunCount;           // the sun's visibility sum and its samples
};
// The frame's cache (GiCacheArgs in mcgicache.h): device addresses and numbers, bound with setBytes at one buffer slot.
struct GiCacheArgs {
	device atomic_uint *keys;      // a key per slot, 0 empty; slots in buckets of 8
	device GiCacheNode *nodes;     // the sums per slot
	device atomic_uint *list;      // [0] the count, then the slots readers listed this frame (the feed's work)
	device GiCacheNode *reference; // the fixture's reference sums (GI_CACHE_REFERENCE), else the nodes
	int4 origin;                   // the grid's world corner, w its side
	uint buckets, frame, capacity, flags; // buckets (a power of two); the cache's frame; the list's entries; GI_CACHE_* below
	float level;                   // this frame's daylight level: luminance of the sky plus the sun
	float confident;               // the samples each node needs before a reader takes its light
	uint youngPaths, settledShare; // the feed: paths a young node takes a frame; a settled node one in settledShare frames
	float thin;                    // from this many samples a node takes one frame's deposits in four
	float filled;                  // the feed gives a node all youngPaths until it holds this many samples
	uint unused[2];
};
constant uint GI_CACHE_NO_DEPOSITS = 1u; // the frame's light includes moving lights (a held torch): the trace adds nothing
constant uint GI_CACHE_REFERENCE = 2u;   // the feed adds every listed node's paths to the reference sums (fixtures)
constant float3 GI_CACHE_LUMINANCE = float3(.2126, .7152, .0722);
// Where a point of an axis-aligned surface lies on the lattice: its face (0..5: -X +X -Y +Y -Z +Z, the way the normal
// points), the plane along that axis in sixteenths (grid-local), and its in-plane coordinates in quarter blocks.
struct GiCachePlace {
	uint face, axis, a0, a1;
	int plane;
	float u, v;
};
static bool giCachePlace(float3 local, float3 normal, thread GiCachePlace &out) {
	float3 m = abs(normal);
	uint axis = m.x >= m.y && m.x >= m.z ? 0 : m.y >= m.z ? 1 : 2;
	if (m[axis] < .999) return false;
	float q = local[axis] * 16, r = round(q);
	if (abs(q - r) > .45) return false;
	out.axis = axis;
	out.a0 = axis == 0 ? 1 : 0;
	out.a1 = axis == 2 ? 1 : 2;
	out.face = 2 * axis + (normal[axis] > 0 ? 1u : 0u);
	out.plane = int(r);
	out.u = local[out.a0] * 4;
	out.v = local[out.a1] * 4;
	return true;
}
// The key of the lattice node at quarter coordinates (u, v) of place's plane: face + 1 in bits 29-31 (so never 0), the
// plane's world position in sixteenths in bits 18-28, the in-plane world positions in quarters in 9 bits each.
static uint giCacheKey(constant GiCacheArgs &c, thread const GiCachePlace &at, int u, int v) {
	int plane = c.origin[at.axis] * 16 + at.plane, uu = c.origin[at.a0] * 4 + u, vv = c.origin[at.a1] * 4 + v;
	return ((at.face + 1u) << 29) | ((uint(plane) & 2047u) << 18) | ((uint(uu) & 511u) << 9) | (uint(vv) & 511u);
}
// A key's node, grid-local, and its normal; false when it lies outside the grid (it left, or the key is from elsewhere).
static bool giCacheNodeAt(constant GiCacheArgs &c, uint key, thread float3 &position, thread float3 &normal) {
	uint face = (key >> 29) - 1u;
	if (face > 5u) return false;
	uint axis = face >> 1, a0 = axis == 0 ? 1 : 0, a1 = axis == 2 ? 1 : 2;
	int side = c.origin.w;
	int plane = int(((key >> 18) - uint(c.origin[axis] * 16)) & 2047u);
	int u = int(((key >> 9) - uint(c.origin[a0] * 4)) & 511u), v = int((key - uint(c.origin[a1] * 4)) & 511u);
	if (plane > side * 16 || u > side * 4 || v > side * 4) return false;
	position[axis] = float(plane) / 16;
	position[a0] = float(u) / 4;
	position[a1] = float(v) / 4;
	normal = 0;
	normal[axis] = (face & 1u) ? 1 : -1;
	return true;
}
// The slot of slot index i (0..15) of the two buckets a key may live in.
static uint giCacheSlot(constant GiCacheArgs &c, uint bucket, uint i) {
	return (((bucket + (i >> 3)) & (c.buckets - 1)) << 3) | (i & 7u);
}
static uint giCacheFind(constant GiCacheArgs &c, uint key) {
	uint bucket = giHash(key) & (c.buckets - 1);
	for (uint i = 0; i < 16; i++) {
		uint slot = giCacheSlot(c, bucket, i);
		if (atomic_load_explicit(&c.keys[slot], memory_order_relaxed) == key) return slot;
	}
	return ~0u;
}
// The slot holding key, claimed (by a 32-bit compare-and-swap on the first empty slot) if it is not there yet; ~0u when
// both buckets are full. Every thread takes empty slots in the same order, so two claims of one key meet on one slot.
static uint giCacheClaim(constant GiCacheArgs &c, uint key) {
	uint found = giCacheFind(c, key);
	if (found != ~0u) return found;
	uint bucket = giHash(key) & (c.buckets - 1);
	for (uint i = 0; i < 16;) {
		uint slot = giCacheSlot(c, bucket, i), expected = 0;
		if (atomic_compare_exchange_weak_explicit(&c.keys[slot], &expected, key, memory_order_relaxed, memory_order_relaxed) ||
		    expected == key)
			return slot;
		if (expected == 0) continue; // a spurious failure (the weak exchange may fail on an empty slot): try it again
		i++;
	}
	return ~0u;
}
static void giCacheAdd(device GiCacheNode &n, float3 lamp, float3 onward, float daylight, float level, float count) {
	for (uint k = 0; k < 3; k++) {
		atomic_fetch_add_explicit(&n.lamp[k], lamp[k], memory_order_relaxed);
		atomic_fetch_add_explicit(&n.onward[k], onward[k], memory_order_relaxed);
	}
	atomic_fetch_add_explicit(&n.daylight, daylight, memory_order_relaxed);
	atomic_fetch_add_explicit(&n.daylightLevel, daylight / max(level, 1e-4), memory_order_relaxed);
	atomic_fetch_add_explicit(&n.count, count, memory_order_relaxed);
}
// The diffuse trace's deposit (function constant 75): sums over `count` paths at a visible surface whose node is key (0:
// this lane adds nothing). Lanes of the SIMD group with the same key add theirs together and one of them writes; a node
// with `thin` samples or more takes the deposits of one frame in four (which does not depend on the light, so the mean
// keeps its expectation).
static void giCacheDeposit(constant GiCacheArgs &c, uint key, float3 lamp, float3 onward, float daylight, float count) {
	bool pending = key != 0;
	while (pending) {
		uint leader = simd_broadcast_first(key);
		if (key == leader) {
			float3 l = simd_sum(lamp), o = simd_sum(onward);
			float d = simd_sum(daylight), n = simd_sum(count);
			if (simd_is_first()) {
				uint slot = giCacheClaim(c, key);
				if (slot != ~0u) {
					device GiCacheNode &node = c.nodes[slot];
					atomic_fetch_max_explicit(&node.touched, 2 * c.frame, memory_order_relaxed);
					bool thinned = atomic_load_explicit(&node.count, memory_order_relaxed) >= c.thin &&
					               (giHash(key ^ giHash(c.frame + 0x2545f491u)) & 3u) != 0;
					if (!thinned) giCacheAdd(node, l, o, d, c.level, n);
				}
			}
			pending = false;
		}
	}
}
// A node's mean light per unit albedo (lamp + onward, its daylight share moved to this frame's level) and its samples.
static float3 giCacheMean(constant GiCacheArgs &c, device GiCacheNode &n, thread float &count) {
	count = atomic_load_explicit(&n.count, memory_order_relaxed);
	if (count <= 0) return 0;
	float3 lamp, onward;
	for (uint k = 0; k < 3; k++) {
		lamp[k] = atomic_load_explicit(&n.lamp[k], memory_order_relaxed);
		onward[k] = atomic_load_explicit(&n.onward[k], memory_order_relaxed);
	}
	float daylight = atomic_load_explicit(&n.daylight, memory_order_relaxed);
	float level = atomic_load_explicit(&n.daylightLevel, memory_order_relaxed) * max(c.level, 1e-4);
	float luminance = dot(onward, GI_CACHE_LUMINANCE);
	if (luminance > 0 && daylight > 0) onward *= max(1 + (level - daylight) / luminance, 0.0);
	return max(lamp + onward, 0.0) / count;
}
// List a node for this frame's feed (once a frame) and mark it seen.
static void giCacheList(constant GiCacheArgs &c, uint slot) {
	if (atomic_fetch_max_explicit(&c.nodes[slot].touched, 2 * c.frame + 1, memory_order_relaxed) >= 2 * c.frame + 1) return;
	uint at = atomic_fetch_add_explicit(&c.list[0], 1, memory_order_relaxed);
	if (at < c.capacity) atomic_store_explicit(&c.list[1 + at], slot, memory_order_relaxed);
}
// A reader's light at a surface point (grid-local) with an axis-aligned normal: lamp + onward per unit albedo, bilinear
// between the four nodes around it. Each of the four is claimed and listed for the feed whatever comes of the read; the
// result is true only when every node with a weight holds `confident` samples.
static bool giCacheGather(constant GiCacheArgs &c, float3 local, float3 normal, thread float3 &light) {
	light = 0;
	GiCachePlace at;
	if (!giCachePlace(local, normal, at)) return false;
	float fu = floor(at.u), fv = floor(at.v);
	float2 t = float2(at.u - fu, at.v - fv);
	int iu = int(fu), iv = int(fv);
	bool confident = true;
	for (uint k = 0; k < 4; k++) {
		uint du = k & 1u, dv = k >> 1;
		float weight = (du ? t.x : 1 - t.x) * (dv ? t.y : 1 - t.y);
		uint slot = giCacheClaim(c, giCacheKey(c, at, iu + int(du), iv + int(dv)));
		if (slot == ~0u) {
			confident = confident && weight <= 1e-4;
			continue;
		}
		giCacheList(c, slot);
		if (weight <= 1e-4) continue;
		float count;
		float3 mean = giCacheMean(c, c.nodes[slot], count);
		confident = confident && count >= c.confident;
		light += weight * mean;
	}
	return confident;
}
// A reader that lit its hit itself (a confident read failed) adds its own estimate to the node nearest the hit, when that
// estimate was drawn at random this frame (the rough reflections' hits): lamp + onward, with its daylight luminance.
static void giCacheOffer(constant GiCacheArgs &c, float3 local, float3 normal, float3 lamp, float3 onward, float daylight) {
	GiCachePlace at;
	if (!giCachePlace(local, normal, at) || !all(isfinite(lamp + onward))) return;
	uint slot = giCacheClaim(c, giCacheKey(c, at, int(round(at.u)), int(round(at.v))));
	if (slot == ~0u) return;
	atomic_fetch_max_explicit(&c.nodes[slot].touched, 2 * c.frame, memory_order_relaxed);
	giCacheAdd(c.nodes[slot], max(lamp, 0.0), max(onward, 0.0), max(daylight, 0.0), c.level, 1);
}

// The resolve (GiCacheResolve in mcgicache.h), at the start of the frame before the trace: one thread a slot.
struct GiCacheResolve {
	float4 restartLow, restartHigh; // w > 0: the publication's changed cells: nodes within restartReach start anew; w 2 (a
	                                // box over 32 blocks): their samples are cut to editLeast instead
	float4 relaxLow[4], relaxHigh[4]; // w > 0: geometry edits of the last frames: nodes within relaxReach take the edit window
	float4 lamps[4];  // changed lamps of this frame's publication: grid-local cell, w the luminance of the change
	uint lampCount;   // 1-4 those; 5 more, lamps[0] and lamps[1] their box (nodes within 12 blocks start anew); 0 none
	float window;     // frames a settled node averages
	float least;      // samples it keeps at least, however few a frame brings
	float most;       // samples it keeps at most
	float editWindow, editLeast; // the same within reach of a recent geometry edit
	uint maxAge;      // frames a node is kept unseen
	uint clear;       // 1: every slot emptied
	float restartReach; // blocks from the changed cells within which nodes start anew
	uint unseen;        // frames without a deposit or a read after which a node keeps at most `faded` samples ...
	float faded;        // ... so that a reader takes it again only once new samples outweigh what it held
	float relaxReach;   // blocks from a recent geometry edit within which nodes average over the edit window
};
// Whether a lamp change can account for at least 5% of a node's held light (the translucent light volume's rule).
static bool giCacheLampEdited(constant GiCacheResolve &r, float3 at, float held) {
	if (r.lampCount > 4) return length(max(max(r.lamps[0].xyz - at, at - r.lamps[1].xyz), 0.0)) < 12;
	float reach = 0;
	for (uint i = 0; i < r.lampCount; i++) {
		float3 d = at - (r.lamps[i].xyz + .5);
		reach += r.lamps[i].w / max(dot(d, d), .25);
	}
	return reach > .05 * (held + 1e-3);
}
static void giCacheEmpty(device GiCacheNode &n) {
	for (uint k = 0; k < 3; k++) {
		atomic_store_explicit(&n.lamp[k], 0, memory_order_relaxed);
		atomic_store_explicit(&n.onward[k], 0, memory_order_relaxed);
	}
	atomic_store_explicit(&n.daylight, 0, memory_order_relaxed);
	atomic_store_explicit(&n.daylightLevel, 0, memory_order_relaxed);
	atomic_store_explicit(&n.count, 0, memory_order_relaxed);
	atomic_store_explicit(&n.sun, 0, memory_order_relaxed);
	atomic_store_explicit(&n.sunCount, 0, memory_order_relaxed);
}
kernel void gi_cache_resolve(constant GiCacheArgs &c [[buffer(25)]], constant GiCacheResolve &r [[buffer(0)]],
                             uint slot [[thread_position_in_grid]]) {
	if (slot == 0) atomic_store_explicit(&c.list[0], 0, memory_order_relaxed); // (this frame's readers list anew)
	if (slot >= c.buckets * 8) return;
	uint key = atomic_load_explicit(&c.keys[slot], memory_order_relaxed);
	if (!key) return;
	device GiCacheNode &n = c.nodes[slot];
	float3 at, normal;
	uint seen = atomic_load_explicit(&n.touched, memory_order_relaxed) >> 1;
	if (r.clear || !giCacheNodeAt(c, key, at, normal) || c.frame - seen > r.maxAge) {
		giCacheEmpty(n);
		atomic_store_explicit(&n.touched, 0, memory_order_relaxed);
		atomic_store_explicit(&c.keys[slot], 0, memory_order_relaxed);
		return;
	}
	float count = atomic_load_explicit(&n.count, memory_order_relaxed);
	// A geometry edit: the nodes on and beside the changed cells start anew (of a box over 32 blocks across, from edits far
	// apart, they keep a few samples instead); a wall placed or broken changes the light well beyond them (the shadow it
	// casts, the bounce it gives), so every node within relaxReach keeps only a few samples on the publication frame and
	// averages over the short edit window for a while.
	float fromEdit = r.restartLow.w > 0 ? length(max(max(r.restartLow.xyz - at, at - r.restartHigh.xyz), 0.0)) : INFINITY;
	// (on the publication frame the nodes within relaxReach keep a few samples, so this frame's deposits outweigh the old light)
	bool edited = fromEdit < r.relaxReach;
	if (fromEdit < r.restartReach && r.restartLow.w < 1.5) {
		giCacheEmpty(n);
		return;
	}
	if (r.lampCount > 0 && count > 0) {
		float unused;
		float held = dot(giCacheMean(c, n, unused), GI_CACHE_LUMINANCE);
		if (giCacheLampEdited(r, at, held)) {
			giCacheEmpty(n);
			return;
		}
	}
	bool near = false;
	for (uint i = 0; i < 4; i++)
		near = near || (r.relaxLow[i].w > 0 && length(max(max(r.relaxLow[i].xyz - at, at - r.relaxHigh[i].xyz), 0.0)) < r.relaxReach);
	float window = near ? r.editWindow : r.window, least = near ? r.editLeast : r.least;
	// Unseen for a while, or near a far-flung edit: what it holds may be stale, so it keeps only a few samples and a reader
	// waits for new ones (the feed traces a young node's paths at once).
	float most = edited ? r.editLeast : c.frame - seen > r.unseen ? r.faded : r.most;
	if (count > most) least = min(least, most);
	// The running mean: what a frame brings counts 1/window of the whole once the node has `least` samples; never more
	// than `most` samples (a node in full view takes hundreds a frame).
	if (count > least) {
		float keep = min(max(least, count * (1 - 1 / window)), most) / count;
		for (uint k = 0; k < 3; k++) {
			atomic_store_explicit(&n.lamp[k], atomic_load_explicit(&n.lamp[k], memory_order_relaxed) * keep, memory_order_relaxed);
			atomic_store_explicit(&n.onward[k], atomic_load_explicit(&n.onward[k], memory_order_relaxed) * keep, memory_order_relaxed);
		}
		atomic_store_explicit(&n.daylight, atomic_load_explicit(&n.daylight, memory_order_relaxed) * keep, memory_order_relaxed);
		atomic_store_explicit(&n.daylightLevel, atomic_load_explicit(&n.daylightLevel, memory_order_relaxed) * keep, memory_order_relaxed);
		atomic_store_explicit(&n.count, count * keep, memory_order_relaxed);
	}
	float sunCount = atomic_load_explicit(&n.sunCount, memory_order_relaxed);
	if (sunCount > least) {
		float keep = min(max(least, sunCount * (1 - 1 / window)), most) / sunCount;
		atomic_store_explicit(&n.sun, atomic_load_explicit(&n.sun, memory_order_relaxed) * keep, memory_order_relaxed);
		atomic_store_explicit(&n.sunCount, sunCount * keep, memory_order_relaxed);
	}
}
// The feed's indirect dispatch: threadgroups of 64 for the listed nodes' paths (youngPaths threads a node).
kernel void gi_cache_sizes(constant GiCacheArgs &c [[buffer(25)]], device uint *sizes [[buffer(0)]]) {
	uint listed = min(atomic_load_explicit(&c.list[0], memory_order_relaxed), c.capacity);
	sizes[0] = (listed * max(c.youngPaths, 1u) + 63) / 64;
	sizes[1] = 1;
	sizes[2] = 1;
}
// One estimate of a node's light from a point of its square (a quarter block wide, jittered; a point whose air cell is a
// full block is drawn again, up to four times, else the node itself): one direct-light sample (lamp), one diffuse path
// (onward, with its daylight luminance) and one sun shadow ray (sun). Moving lights are left out, as everywhere the cache
// is fed. rng is the estimate's own.
struct GiCacheEstimate {
	float3 lamp, onward;
	float daylight, sun;
};
static GiCacheEstimate giCacheEstimate(float3 node, float3 normal, thread uint &rng, device const ushort *faces, GiGrid cells,
                                       uint side, constant GiPixelParams &p, device const GiGeometry *geometry,
                                       device const GiDetail *details, device const uint *texels,
                                       thread const GiLightSampler &sampler, GiAcceleration scene,
                                       intersection_function_table<triangle_data, instancing> alpha, constant GiAbsorbers &absorbers) {
	uint axis = abs(normal.x) > .5 ? 0 : abs(normal.y) > .5 ? 1 : 2, a0 = axis == 0 ? 1 : 0, a1 = axis == 2 ? 1 : 2;
	float3 origin = node + .003 * normal;
	for (uint tries = 0; tries < 4; tries++) {
		float3 jittered = origin;
		jittered[a0] += (giRandom(rng) - .5) * .25;
		jittered[a1] += (giRandom(rng) - .5) * .25;
		int3 air = int3(floor(jittered + .01 * normal));
		if (any(air < 0) || any(air >= int(side)) || cells[giIndex(uint3(air), side)].albedo.w == 1) continue;
		origin = jittered;
		break;
	}
	GiCacheEstimate e = {};
	if (p.settings.w > .5)
		e.lamp = giDirectLights(origin, normal, scene, cells, sampler, p, GiPortalGuide{}, rng, absorbers, alpha);
	float3 d;
	float pdf;
	float3 weight = giSampleScatter(origin, normal, GiPortalGuide{}, GiScatter{}, float2(giRandom(rng), giRandom(rng)), rng, d, pdf);
	if (any(weight > 0)) {
		float daylight = 0;
		e.onward = weight * giPixelIncoming(origin, normal, d, scene, faces, cells, sampler, p, geometry, pdf, rng, absorbers, alpha,
		                                    details, texels, GiLocalScene{}, GiPortalGuide{}, false, nullptr, nullptr, 0, uint3(0),
		                                    nullptr, &daylight);
		e.daylight = daylight * dot(weight, GI_CACHE_LUMINANCE);
	}
	float cosine = dot(normal, p.lightDir.xyz);
	if (cosine > 0) {
		GiIntersector shadow;
		shadow.assume_geometry_type(geometry_type::triangle);
		shadow.accept_any_intersection(true);
		float range = float(side) * 1.75;
		if (shadow.intersect(ray(origin, p.lightDir.xyz, .001, range), scene, alpha).type == intersection_type::none)
			e.sun = cosine * giExteriorVisibility(origin, p.lightDir.xyz, cells, side) *
			        dot(giTransmission(origin, p.lightDir.xyz, range, cells, side, absorbers), GI_CACHE_LUMINANCE);
	}
	e.lamp = max(e.lamp, 0.0);
	e.onward = max(e.onward, 0.0);
	if (!all(isfinite(e.lamp + e.onward)) || !isfinite(e.daylight + e.sun)) e = GiCacheEstimate{};
	return e;
}
// The feed (after the frame's last reader): youngPaths threads a listed node. A young node (fewer than `filled` samples)
// takes all of them; a settled one the first, in one frame of settledShare (by its key and the frame). With
// GI_CACHE_REFERENCE every listed node takes all of them into the reference sums, drawn from a sequence of their own.
kernel void gi_cache_feed(
    GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]], device const uint *cellStorage [[buffer(2)]],
    constant GiPixelParams &p [[buffer(3)]], device const GiLight *lights [[buffer(4)]], constant uint4 &lightCounts [[buffer(6)]],
    device const GiGeometry *geometry [[buffer(8)]], intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
    device const GiLightBin *bins [[buffer(12)]], device const GiLightReference *references [[buffer(13)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], constant GiCacheArgs &c [[buffer(25)]],
    texture2d<half> skyEnvironment [[texture(22)]], uint id [[thread_position_in_grid]]) {
	uint per = max(c.youngPaths, 1u), entry = id / per, path = id - entry * per;
	if (entry >= min(atomic_load_explicit(&c.list[0], memory_order_relaxed), c.capacity)) return;
	uint slot = atomic_load_explicit(&c.list[1 + entry], memory_order_relaxed);
	uint key = atomic_load_explicit(&c.keys[slot], memory_order_relaxed);
	float3 node, normal;
	if (!key || !giCacheNodeAt(c, key, node, normal)) return;
	bool reference = (c.flags & GI_CACHE_REFERENCE) != 0;
	device GiCacheNode &target = reference ? c.reference[slot] : c.nodes[slot];
	uint rng = giHash(key ^ giHash(c.frame * 16u + path + (reference ? 0x6a09e667u : 0x3c6ef372u)));
	if (!reference && atomic_load_explicit(&c.nodes[slot].count, memory_order_relaxed) >= c.filled &&
	    (path != 0 || giHash(key ^ giHash(c.frame + 0x9b05688cu)) % max(c.settledShare, 1u) != 0))
		return;
	GiLightSampler sampler{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
	                       nullptr, nullptr, nullptr, nullptr, nullptr};
	uint side = uint(p.grid.w);
	GiCacheEstimate e = giCacheEstimate(node, normal, rng, faces, giGrid(cellStorage), side, p, geometry, details, texels, sampler,
	                                    scene, alpha, absorbers);
	if (!reference) atomic_fetch_max_explicit(&c.nodes[slot].touched, 2 * c.frame, memory_order_relaxed);
	giCacheAdd(target, e.lamp, e.onward, e.daylight, c.level, 1);
	atomic_fetch_add_explicit(&target.sun, e.sun, memory_order_relaxed);
	atomic_fetch_add_explicit(&target.sunCount, 1, memory_order_relaxed);
}
