// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The world-space light cache (mcopt.shade.ptgi.test.lightCache and .lightCache.bounce; native side mcgicache.h, its passes
// ptgi_cache_passes.metal; docs/dev/PTGI_ISOLATION.md).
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
// What a node holds (GiCacheNode): running sums, each with the count of samples behind it, of these parts:
//   lamp    the direct light of placed lights and glowing blocks by next-event estimation at the node (RGB);
//   onward  everything else one diffuse bounce brings (sky, bounced sun and lamp light, emitters the continuation hits with
//           their MIS share), with the luminance of its daylight share beside it twice: as found, and divided by the
//           frame's daylight level (sky plus sun luminance), so that a reader can follow a changing sky at once;
//   bounce  what the diffuse trace's continuation from a first-bounce vertex brings there, per unit albedo and without the
//           bounce strength (the sun and lights at the later vertices, the sky and emitters they reach), with its daylight
//           luminance twice as above: fed only by the trace's own first-bounce vertices (giCacheBounceDeposit), so it is the
//           very estimator it stands in for.
// lamp + onward is what the mirrors' corner cache gathers at a corner (one direct-light sample and one diffuse path), and
// what the diffuse trace finds at its visible surface before it multiplies by the albedo, so both feed the same mean.
// The parts are kept apart so that a reader that samples its lights itself takes onward alone (the continuation's MIS
// share of a lamp is in onward, and next-event estimation with its weight adds the rest), and a reader that does not takes
// both.
//
// How it is fed (no extra rays in the trace): the diffuse trace adds each visible surface's estimate, its paths' light
// before the albedo, to the node nearest its receiver (function constant 75, giCacheDeposit), lanes of a SIMD group that
// fall on the same node adding theirs first. With bounce sample reuse the path kernel's light lacks the first bounce: the
// reuse pass adds what it gives each receiver to that same deposit (GI_CACHE_RECORDS, giCacheDepositMore; until 11
// December 2026 it was missing, and the mirrors' and rough reflections' reads lacked the bounced light). Readers list the nodes they read; gi_cache_feed, at the end of the frame,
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
//
// How it is read (stage 2, .lightCache.bounce, function constant 77): the diffuse trace's first-bounce vertex keeps its own
// sun and light samples and takes the bounce part of its nearest node in place of tracing on from there, where that node is
// settled and the segment to it is longer than half a block (contact shadow in corners stays traced); one such vertex in
// GI_CACHE_BOUNCE_REFRESH (native) traces on all the same and adds what it finds, which keeps the node current; any other
// vertex traces as before and adds what it finds. The bounce part depends on the bounces and nothing else of the frame's
// settings, so the image keeps its expectation: only the noise of the later bounces goes.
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
	atomic_float bounce[3];               // the bounce part (without the bounce strength) ...
	atomic_float bounceCount;             // ... its samples ...
	atomic_float bounceDaylight, bounceDaylightLevel; // ... and its daylight luminance as found and divided by the level
};
// The frame's cache (GiCacheArgs in mcgicache.h): device addresses and numbers, bound with setBytes at one buffer slot.
struct GiCacheArgs {
	device atomic_uint *keys;      // a key per slot, 0 empty; slots in buckets of 8
	device GiCacheNode *nodes;     // the sums per slot
	device atomic_uint *list;      // [0] the count, then the slots readers listed this frame (the feed's work)
	device GiCacheNode *reference; // the fixture's reference sums (GI_CACHE_REFERENCE), else the nodes
	device atomic_uint *stats;     // a test aid (null in the game): first-bounce vertices that read, traced on, refreshed
	int4 origin;                   // the grid's world corner, w its side
	uint buckets, frame, capacity, flags; // buckets (a power of two); the cache's frame; the list's entries; GI_CACHE_* below
	float level;                   // this frame's daylight level: luminance of the sky plus the sun
	float confident;               // the samples each node needs before a reader takes its light
	uint youngPaths, settledShare; // the feed: paths a young node takes a frame; a settled node one in settledShare frames
	float thin;                    // from this many samples a node takes one frame's deposits in four
	float filled;                  // the feed gives a node all youngPaths until it holds this many samples
	float bounceConfident;         // the bounce part's samples a first-bounce vertex needs before it takes them
	uint bounceRefresh;            // one first-bounce vertex in this many traces on and adds what it finds all the same
	int bounceSpacing;             // the bounce part's lattice, in quarter blocks (its nodes are the quarter nodes on it)
	uint unused[3];
};
constant bool GI_CACHE_BOUNCE_SET [[function_constant(77)]];
constant bool GI_CACHE_BOUNCE = is_function_constant_defined(GI_CACHE_BOUNCE_SET) && GI_CACHE_BOUNCE_SET;
// With bounce sample reuse the path kernel's light lacks the first bounce, which the reuse pass gives each receiver: the
// path kernel records per texel the key its deposit went to (0: none) and its paths, and the reuse pass adds the rest
// there (giCacheDepositMore).
constant bool GI_CACHE_RECORDS = GI_CACHE_DEPOSIT && GI_HAS_RESERVOIRS;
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
// Returns whether this lane's sums went in (not thinned out, the table not full), so that what the bounce sample reuse
// gives the receiver later in the frame can follow them (giCacheDepositMore).
static bool giCacheDeposit(constant GiCacheArgs &c, uint key, float3 lamp, float3 onward, float daylight, float count) {
	bool pending = key != 0, added = false;
	while (pending) {
		uint leader = simd_broadcast_first(key);
		if (key == leader) {
			float3 l = simd_sum(lamp), o = simd_sum(onward);
			float d = simd_sum(daylight), n = simd_sum(count);
			bool went = false;
			if (simd_is_first()) {
				uint slot = giCacheClaim(c, key);
				if (slot != ~0u) {
					device GiCacheNode &node = c.nodes[slot];
					atomic_fetch_max_explicit(&node.touched, 2 * c.frame, memory_order_relaxed);
					bool thinned = atomic_load_explicit(&node.count, memory_order_relaxed) >= c.thin &&
					               (giHash(key ^ giHash(c.frame + 0x2545f491u)) & 3u) != 0;
					if (!thinned) giCacheAdd(node, l, o, d, c.level, n);
					went = !thinned;
				}
			}
			added = simd_broadcast_first(went ? 1u : 0u) != 0;
			pending = false;
		}
	}
	return added;
}
// The rest of a receiver's light that its deposit above could not hold, added later in the frame to the same node without
// samples of its own: with bounce sample reuse (GI_HAS_RESERVOIRS) the path kernel's light lacks the first bounce, which
// the reuse pass gives the receiver (and with bounceScale also the bounce pass's residual). Only for a key whose deposit
// went in this frame (the path kernel's record), so the node's mean is the whole light's.
static void giCacheDepositMore(constant GiCacheArgs &c, uint key, float3 onward, float daylight) {
	bool pending = key != 0;
	while (pending) {
		uint leader = simd_broadcast_first(key);
		if (key == leader) {
			float3 o = simd_sum(onward);
			float d = simd_sum(daylight);
			if (simd_is_first()) {
				uint slot = giCacheFind(c, key);
				if (slot != ~0u) giCacheAdd(c.nodes[slot], 0, o, d, c.level, 0);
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
// The light of the one node nearest a point (lamp + onward per unit albedo, as giCacheGather's), and its samples (count, 0
// without any), the node claimed and listed for the feed as giCacheGather's are. For a reader whose points lie on the lattice
// (the plants' ground, gi_plant_ground: a cell's centre on a block top and the nodes a quarter block from it), where
// giCacheGather would claim three more nodes that take no weight.
static float3 giCacheNodeLight(constant GiCacheArgs &c, float3 local, float3 normal, thread float &count) {
	count = 0;
	GiCachePlace at;
	if (!giCachePlace(local, normal, at)) return 0;
	uint slot = giCacheClaim(c, giCacheKey(c, at, int(round(at.u)), int(round(at.v))));
	if (slot == ~0u) return 0;
	giCacheList(c, slot);
	return giCacheMean(c, c.nodes[slot], count);
}

// Whether an 8x8 tile's first-bounce vertices trace on and refresh their nodes this frame (GI_CACHE_BOUNCE): once in each
// `refresh` frames, at a phase hashed per tile that turns back by one each `refresh` frames. A fixed phase with an even
// period (16) put all of a tile's turns on one parity, and the young paths' skip (giYoungSkipTurn) leaves a settled tile one
// frame of each pair, so about half of the settled tiles never refreshed while the others did every 16 frames; and the bounce
// pass's lattice, turning with the frame, met a tile's turns always at the same offset (cycles 2, 4 and 16). Turning the
// phase alternates the parity and walks the offsets: once every 16 frames as before, and on a settled tile once in 32 traced
// frames on average, at most 34 apart (tools/shade/gipixelcheck lightcache.h, part m).
static bool giCacheRefreshDue(uint2 tile, uint frame, uint refresh) {
	uint r = max(refresh, 1u);
	return (giHash(tile.x | (tile.y << 16)) + frame + (r - 1u) * (frame / r)) % r == 0;
}
// The bounce part at a first-bounce vertex (grid-local, its normal facing the arriving ray): the nearest node's mean per
// unit albedo with its daylight moved to this frame's level, when it holds bounceConfident samples. A vertex whose node
// is not there yet, or young, gets false and traces on (and adds what it finds, giCacheBounceDeposit).
// The nearest node of the bounce part's coarser lattice (every bounceSpacing-th quarter node, in world coordinates).
static uint giCacheBounceKey(constant GiCacheArgs &c, thread const GiCachePlace &at) {
	int step = max(c.bounceSpacing, 1);
	float s = float(step);
	int u = int(round((at.u + float(c.origin[at.a0] * 4)) / s)) * step - c.origin[at.a0] * 4;
	int v = int(round((at.v + float(c.origin[at.a1] * 4)) / s)) * step - c.origin[at.a1] * 4;
	return giCacheKey(c, at, u, v);
}
static bool giCacheBounceRead(constant GiCacheArgs &c, float3 local, float3 normal, thread float3 &light, thread float &daylight) {
	GiCachePlace at;
	if (!giCachePlace(local, normal, at)) return false;
	uint slot = giCacheFind(c, giCacheBounceKey(c, at));
	if (slot == ~0u) return false;
	device GiCacheNode &n = c.nodes[slot];
	float count = atomic_load_explicit(&n.bounceCount, memory_order_relaxed);
	if (count < c.bounceConfident || count <= 0) return false;
	for (uint k = 0; k < 3; k++) light[k] = atomic_load_explicit(&n.bounce[k], memory_order_relaxed);
	float found = atomic_load_explicit(&n.bounceDaylight, memory_order_relaxed);
	float now = atomic_load_explicit(&n.bounceDaylightLevel, memory_order_relaxed) * max(c.level, 1e-4);
	float luminance = dot(light, GI_CACHE_LUMINANCE);
	// The daylight part (found, in the sums' luminance) moves to this frame's level (now) and the rest stays. The share
	// handed back is that of the light returned: the daylight it holds after the move over its luminance after the move.
	// A node with no daylight as found moves nothing and hands back none; a dark node, or one whose move leaves nothing,
	// hands back no light and no share. (The move scales the whole colour by one factor: where the daylight and the lamp
	// light differ in colour, the lamp light's hue shifts with the level. Left as it is.)
	bool moved = luminance > 0 && found > 0;
	float scale = moved ? max(1 + (now - found) / luminance, 0.0) : 1;
	light = max(light * scale, 0.0) / count;
	float held = moved ? now : found, after = luminance * scale;
	daylight = after > 0 && held > 0 ? saturate(held / after) : 0;
	// (seen: the resolve keeps it; a cheap test first, as many paths a frame read one node)
	if ((atomic_load_explicit(&n.touched, memory_order_relaxed) >> 1) != c.frame)
		atomic_fetch_max_explicit(&n.touched, 2 * c.frame, memory_order_relaxed);
	return true;
}
// A first-bounce vertex that traced on adds what its continuation found (per unit albedo, without the bounce strength) and
// that light's daylight luminance to its nearest node.
static void giCacheBounceDeposit(constant GiCacheArgs &c, float3 local, float3 normal, float3 light, float daylight) {
	GiCachePlace at;
	if (!giCachePlace(local, normal, at) || !all(isfinite(light)) || !isfinite(daylight)) return;
	uint slot = giCacheClaim(c, giCacheBounceKey(c, at));
	if (slot == ~0u) return;
	device GiCacheNode &n = c.nodes[slot];
	atomic_fetch_max_explicit(&n.touched, 2 * c.frame, memory_order_relaxed);
	light = max(light, 0.0);
	daylight = max(daylight, 0.0);
	for (uint k = 0; k < 3; k++) atomic_fetch_add_explicit(&n.bounce[k], light[k], memory_order_relaxed);
	atomic_fetch_add_explicit(&n.bounceCount, 1, memory_order_relaxed);
	atomic_fetch_add_explicit(&n.bounceDaylight, daylight, memory_order_relaxed);
	atomic_fetch_add_explicit(&n.bounceDaylightLevel, daylight / max(c.level, 1e-4), memory_order_relaxed);
}
