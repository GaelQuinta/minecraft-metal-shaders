// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A page holds 4 x 4 x 4 receiver voxels. In both the page directory and the
// emitter entries, zero means empty and other values are one-based indices.
static uint32_t giNearIndex(simd_uint3 p, uint32_t side) {
	return p.x + side * (p.y + side * p.z);
}

static id<MTLBuffer> giNearPointMap(id<MTLDevice> device, const GiLight *lights, uint32_t count, uint32_t side) {
	if (!count || count > 4096 || side < 4 || side > 96 || side % 4) return nil;
	uint8_t grouped[4096] = {0};
	GiPointGroup groups[GI_POINT_GROUPS] = {0};
	uint32_t groupCount = giFindPointGroups(groups, lights, count, side);
	for (uint32_t g = 0; g < groupCount; g++) {
		uint32_t members = groups[g].upperCount >> 24;
		for (uint32_t j = 0; j < members; j++) grouped[groups[g].source[j]] = 1;
	}

	const simd_uint3 one = {1, 1, 1}, last = {side-1, side-1, side-1};
	uint32_t bricks = side / 4, directorySize = bricks * bricks * bricks, pages = 0;
	uint16_t *directory = calloc(directorySize, sizeof(*directory));
	if (!directory) return nil;
	for (uint32_t i = 0; i < count; i++) {
		if (grouped[i] || lights[i].position.w != 0) continue;
		simd_uint3 cell = __builtin_convertvector(lights[i].position.xyz, simd_uint3);
		simd_uint3 low = (simd_max(cell, one) - 1) >> 2;
		simd_uint3 high = simd_min(cell + 1, last) >> 2;
		for (uint32_t z = low.z; z <= high.z; z++) for (uint32_t y = low.y; y <= high.y; y++)
			for (uint32_t x = low.x; x <= high.x; x++) {
				uint32_t slot = giNearIndex((simd_uint3){x, y, z}, bricks);
				if (!directory[slot]) directory[slot] = ++pages;
			}
	}
	size_t bytes = ((size_t)directorySize + 64 * pages) * sizeof(uint16_t);
	id<MTLBuffer> table = pages ? [device newBufferWithLength:bytes options:MTLResourceStorageModeShared] : nil;
	if (!table) {
		free(directory);
		return nil;
	}
	table.label = @"GI nearby point sources";
	uint16_t *pageIds = table.contents, *entries = pageIds + directorySize;
	memcpy(pageIds, directory, directorySize * sizeof(*directory));
	free(directory);
	memset(entries, 0, 64 * pages * sizeof(*entries));

	const simd_float3 luma = {.2126f, .7152f, .0722f};
	for (uint32_t i = 0; i < count; i++) {
		if (grouped[i] || lights[i].position.w != 0) continue;
		simd_uint3 cell = __builtin_convertvector(lights[i].position.xyz, simd_uint3);
		simd_uint3 low = simd_max(cell, one) - 1, high = simd_min(cell + 1, last);
		float power = simd_dot(lights[i].power.xyz, luma);
		for (uint32_t z = low.z; z <= high.z; z++) for (uint32_t y = low.y; y <= high.y; y++)
			for (uint32_t x = low.x; x <= high.x; x++) {
				simd_uint3 receiver = {x, y, z};
				uint32_t page = pageIds[giNearIndex(receiver >> 2, bricks)] - 1;
				uint16_t *entry = entries + 64 * page + giNearIndex(receiver & 3u, 4);
				// Prefer the emitter in the receiver voxel. For other candidates,
				// compare unoccluded luminance at its centre. The GPU tests visibility.
				if (*entry && simd_any(receiver != cell)) {
					const GiLight *previous = &lights[*entry - 1];
					if (simd_all(__builtin_convertvector(previous->position.xyz, simd_uint3) == receiver))
						continue;
					simd_float3 center = __builtin_convertvector(receiver, simd_float3) + .5f;
					float previousD2 = fmaxf(.25f, simd_length_squared(previous->position.xyz - center));
					float candidateD2 = fmaxf(.25f, simd_length_squared(lights[i].position.xyz - center));
					if (power * previousD2 <= simd_dot(previous->power.xyz, luma) * candidateD2) continue;
				}
				*entry = (uint16_t)(i + 1);
			}
	}
	return table;
}
