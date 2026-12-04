// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Complete surface keys prevent hash collisions from mixing light across walls.
// One dispatch reads only previous-frame irradiance and accumulates independent
// continuation samples. A following dispatch merges the completed observations.
struct GiReuseEntry {
	uint key, count, frame;
	float r, g, b;
};

struct GiReuseSample {
	atomic_uint key, count;
	atomic_float r, g, b;
};

static uint giReuseSlot(device const GiReuseEntry *table, uint key, uint frame) {
	const uint bucketMask = 16383;
	uint hash = giHash(key);
	uint base = (hash & bucketMask) * 4;
	uint rotation = (hash >> 14) & 3;
	uint oldest = 0, chosen = base + rotation;
	for (uint i = 0; i < 4; ++i) {
		uint slot = base + ((i + rotation) & 3);
		uint stored = table[slot].key;
		if (stored == key) return slot;
		uint age = stored ? frame - table[slot].frame : 0xffffffffu;
		if (age > oldest) {
			oldest = age;
			chosen = slot;
		}
	}
	return chosen;
}

// All threads that claim the same key may contribute. An unrelated key in this
// frame simply falls back to its freshly traced observation.
static bool giReuseClaim(device GiReuseSample &sample, uint key) {
	uint empty = 0;
	return atomic_compare_exchange_weak_explicit(&sample.key, &empty, key, memory_order_relaxed,
												 memory_order_relaxed) ||
		   empty == key;
}

static void giReuseRecord(device GiReuseSample &sample, float3 value) {
	if (any(!isfinite(value)) || any(value < 0)) return;
	atomic_fetch_add_explicit(&sample.r, value.r, memory_order_relaxed);
	atomic_fetch_add_explicit(&sample.g, value.g, memory_order_relaxed);
	atomic_fetch_add_explicit(&sample.b, value.b, memory_order_relaxed);
	atomic_fetch_add_explicit(&sample.count, 1u, memory_order_relaxed);
}

struct GiReusePath {
	float3 prefix, weight;
	uint slot;
	bool training, writable;
};

static uint giReuseKey(uint cell, float3 normal, float3 positionInBlock) {
	uint axis = abs(normal.x) > .5 ? 0u : abs(normal.y) > .5 ? 1u : 2u;
	uint face = 2u * axis + uint(normal[axis] > 0);
	float2 uv = float2(positionInBlock[(axis + 1) % 3], positionInBlock[(axis + 2) % 3]);
	uint2 patch = uint2(clamp(4 * uv, 0.0, 3.0));
	// 20 cell bits cover the 96³ volume. Zero marks an empty hash slot.
	return 1u + cell + (face << 20) + (patch.x << 23) + (patch.y << 26);
}

// The previous-frame estimate contains only indirectly scattered light. In clear
// air, four patches per face suffice. A model, leaf or absorbing medium in the
// adjoining cell retains all sixteen independent surface patches.
static uint giSuffixKey(uint key, uint depth, float3 surface, GiGrid cells, uint side) {
    int3 adjacent = int3(floor(surface));
    if (all(adjacent >= 0) && all(adjacent < int(side))) {
        device const GiCell &cell = cells[giIndex(uint3(adjacent), side)];
        if (cell.albedo.w == 0 && cell.sky.z == 0) key &= ~((1u << 23) | (1u << 26));
    }
    return key | (depth << 28);
}

// Keep refresh rays coherent within each 8x8 trace threadgroup. One of every
// 4x4 groups trains on each frame, and each group trains once per 16 frames.
// An independent rotation for each larger region breaks a repeating screen grid.
static uint giReuseRefresh(uint2 pixel, uint frame) {
    uint2 group = pixel >> 3u;
    uint rank = (group.x & 3u) | ((group.y & 3u) << 2u);
    uint rotation = giHash((group.x >> 2u) ^ ((group.y >> 2u) * 0x27d4eb2du));
    return rank + rotation + 5u*frame;
}

static bool giReuseContinuation(device const GiReuseEntry *table, device GiReuseSample *samples, uint key, uint frame,
								uint seed, float3 surfaceWeight, thread float3 &radiance, thread GiReusePath &tail) {
	uint slot = giReuseSlot(table, key, frame);
	GiReuseEntry record = table[slot];
	bool known = record.key == key && record.count >= 4;
	uint stride = known ? 16u : 8u;
	if ((giHash(seed ^ 0x48b7e8adu) & (stride - 1u)) != 0) {
		if (known) radiance += surfaceWeight * float3(record.r, record.g, record.b);
		return false;
	}
	// A cold or colliding cell still retains the same expected radiance. The rare
	// fresh path carries the inverse probability until independent history exists.
	tail = {radiance, surfaceWeight * (known ? 1.0 : float(stride)), slot, true, giReuseClaim(samples[slot], key)};
	radiance = 0;
	return true;
}

kernel void gi_reuse_merge(device GiReuseEntry *table [[buffer(0)]], device GiReuseSample *samples [[buffer(1)]],
						   constant uint &frame [[buffer(2)]], uint i [[thread_position_in_grid]]) {
	device GiReuseSample &sample = samples[i];
	uint key = atomic_load_explicit(&sample.key, memory_order_relaxed);
	if (!key) return;
	uint count = atomic_load_explicit(&sample.count, memory_order_relaxed);
	if (count) {
		float3 value = float3(atomic_load_explicit(&sample.r, memory_order_relaxed),
							  atomic_load_explicit(&sample.g, memory_order_relaxed),
							  atomic_load_explicit(&sample.b, memory_order_relaxed)) /
					   float(count);
		GiReuseEntry old = table[i];
		uint history = old.key == key ? old.count : 0u;
		float weight = float(count) / float(history + count);
		float3 mean = history ? mix(float3(old.r, old.g, old.b), value, weight) : value;
		table[i] = {key, min(history + count, 512u), frame, mean.r, mean.g, mean.b};
	}
	atomic_store_explicit(&sample.r, 0.f, memory_order_relaxed);
	atomic_store_explicit(&sample.g, 0.f, memory_order_relaxed);
	atomic_store_explicit(&sample.b, 0.f, memory_order_relaxed);
	atomic_store_explicit(&sample.count, 0u, memory_order_relaxed);
	atomic_store_explicit(&sample.key, 0u, memory_order_relaxed);
}
