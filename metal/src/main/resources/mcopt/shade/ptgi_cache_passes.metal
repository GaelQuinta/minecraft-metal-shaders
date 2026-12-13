// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The light cache's passes (ptgi_cache.metal holds its design, types and the readers' and the trace's helpers; mcgicache.h):
// the resolve before the trace, the feed after the last reader. After the integrator, whose paths the feed traces.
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
	float bounceLeast;  // the bounce part's least samples
	uint sweepFirst, sweepCount; // the refresh sweep: slots [first, first + count) (wrapping) are listed for one path each
	uint unused;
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
	for (uint k = 0; k < 3; k++) atomic_store_explicit(&n.bounce[k], 0, memory_order_relaxed);
	atomic_store_explicit(&n.bounceCount, 0, memory_order_relaxed);
	atomic_store_explicit(&n.bounceDaylight, 0, memory_order_relaxed);
	atomic_store_explicit(&n.bounceDaylightLevel, 0, memory_order_relaxed);
}
kernel void gi_cache_resolve(constant GiCacheArgs &c [[buffer(25)]], constant GiCacheResolve &r [[buffer(0)]],
                             uint slot [[thread_position_in_grid]]) {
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
	// The bounce part: the same running mean over its own samples (only first-bounce vertices bring them).
	float bounceCount = atomic_load_explicit(&n.bounceCount, memory_order_relaxed);
	float bounceLeast = near ? r.editLeast : r.bounceLeast;
	if (bounceCount > most) bounceLeast = min(bounceLeast, most);
	if (bounceCount > bounceLeast) {
		float keep = min(max(bounceLeast, bounceCount * (1 - 1 / window)), most) / bounceCount;
		for (uint k = 0; k < 3; k++)
			atomic_store_explicit(&n.bounce[k], atomic_load_explicit(&n.bounce[k], memory_order_relaxed) * keep, memory_order_relaxed);
		atomic_store_explicit(&n.bounceDaylight, atomic_load_explicit(&n.bounceDaylight, memory_order_relaxed) * keep, memory_order_relaxed);
		atomic_store_explicit(&n.bounceDaylightLevel, atomic_load_explicit(&n.bounceDaylightLevel, memory_order_relaxed) * keep, memory_order_relaxed);
		atomic_store_explicit(&n.bounceCount, bounceCount * keep, memory_order_relaxed);
	}
	// The refresh sweep: a range of slots moving through the table each frame gets one path of the feed, so that a node no
	// reader lists (out of sight, behind the camera) follows what nobody announces too. Marked (the top bit) so that the
	// feed does not count it as seen.
	if (r.sweepCount && ((slot - r.sweepFirst) & (c.buckets * 8 - 1)) < r.sweepCount && atomic_load_explicit(&n.count, memory_order_relaxed) > 0) {
		uint at = atomic_fetch_add_explicit(&c.list[0], 1, memory_order_relaxed);
		if (at < c.capacity) atomic_store_explicit(&c.list[1 + at], slot | 0x80000000u, memory_order_relaxed);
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
// (onward, with its daylight luminance). Moving lights are left out, as everywhere the cache
// is fed. rng is the estimate's own.
struct GiCacheEstimate {
	float3 lamp, onward;
	float daylight;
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
	e.lamp = max(e.lamp, 0.0);
	e.onward = max(e.onward, 0.0);
	if (!all(isfinite(e.lamp + e.onward)) || !isfinite(e.daylight)) e = GiCacheEstimate{};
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
	bool swept = (slot & 0x80000000u) != 0; // (the refresh sweep's: one path, and not counted as seen)
	slot &= 0x7fffffffu;
	if (swept && path != 0) return;
	uint key = atomic_load_explicit(&c.keys[slot], memory_order_relaxed);
	float3 node, normal;
	if (!key || !giCacheNodeAt(c, key, node, normal)) return;
	bool reference = (c.flags & GI_CACHE_REFERENCE) != 0;
	device GiCacheNode &target = reference ? c.reference[slot] : c.nodes[slot];
	uint rng = giHash(key ^ giHash(c.frame * 16u + path + (reference ? 0x6a09e667u : 0x3c6ef372u)));
	if (!reference && !swept && atomic_load_explicit(&c.nodes[slot].count, memory_order_relaxed) >= c.filled &&
	    (path != 0 || giHash(key ^ giHash(c.frame + 0x9b05688cu)) % max(c.settledShare, 1u) != 0))
		return;
	GiLightSampler sampler{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
	                       nullptr, nullptr, nullptr, nullptr, nullptr};
	uint side = uint(p.grid.w);
	GiCacheEstimate e = giCacheEstimate(node, normal, rng, faces, giGrid(cellStorage), side, p, geometry, details, texels, sampler,
	                                    scene, alpha, absorbers);
	if (!reference && !swept) atomic_fetch_max_explicit(&c.nodes[slot].touched, 2 * c.frame, memory_order_relaxed);
	giCacheAdd(target, e.lamp, e.onward, e.daylight, c.level, 1);
}
