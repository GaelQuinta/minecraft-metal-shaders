// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A page holds 4 x 4 x 4 receiver voxels. In both the page directory and the
// emitter entries, zero means empty and other values are one-based indices.
// A page with overlapping point sources stores a second plane of 64 indices.
// The high directory bit tags that plane. The low bits address 64-word blocks.
static uint32_t giNearIndex(simd_uint3 p, uint32_t side) {
	return p.x + side * (p.y + side * p.z);
}

// Prefer the source in the receiver voxel, then rank by unoccluded luminance
// at its centre. Actual sub-voxel geometry and visibility are evaluated in Metal.
static bool giPreferNearPoint(const GiLight *candidate, const GiLight *other, simd_uint3 receiver, float flux) {
	if (simd_all(__builtin_convertvector(candidate->position.xyz, simd_uint3) == receiver)) return true;
	if (simd_all(__builtin_convertvector(other->position.xyz, simd_uint3) == receiver)) return false;
	simd_float3 center = __builtin_convertvector(receiver, simd_float3) + .5f;
	float otherD2 = fmaxf(.25f, simd_length_squared(other->position.xyz - center));
	float candidateD2 = fmaxf(.25f, simd_length_squared(candidate->position.xyz - center));
	return flux * otherD2 > simd_dot(other->power.xyz, (simd_float3){.2126f,.7152f,.0722f}) * candidateD2;
}

// A 4³ brick nominates one finite emitter. The shader checks its distance and
// exposed faces at the actual receiving point. This grid adds 8 KiB at width 64.
static void giNominateNearAreas(uint16_t *areas, const GiLight *lights, uint32_t count, uint32_t bricks) {
	const simd_float3 luma = {.2126f, .7152f, .0722f};
	const simd_uint3 one = {1,1,1}, last = {bricks-1,bricks-1,bricks-1};
	uint32_t entries = bricks*bricks*bricks;
	memset(areas, 0, entries*sizeof(*areas));
	simd_float2 *scores = calloc(entries, sizeof(*scores));
	if (!scores) return;
	for (uint32_t i = 0; i < count; i++) {
		const GiLight *lamp = &lights[i];
		if (lamp->position.w <= 0 || lamp->distribution.w <= 0) continue;
		simd_uint3 cell = __builtin_convertvector(lamp->position.xyz, simd_uint3) >> 2;
		simd_uint3 low = simd_max(cell,one)-1, high = simd_min(cell+1,last);
		float flux = simd_dot(lamp->power.xyz,luma);
		for (uint32_t z = low.z; z <= high.z; z++) for (uint32_t y = low.y; y <= high.y; y++)
			for (uint32_t x = low.x; x <= high.x; x++) {
				uint32_t index = giNearIndex((simd_uint3){x,y,z}, bricks);
				simd_float3 center = {4*x+2,4*y+2,4*z+2};
				float value = flux / fmaxf(1,simd_length_squared(lamp->position.xyz-center));
				if (value > scores[index].x) {
					scores[index] = (simd_float2){value,scores[index].x};
					areas[index] = i+1;
				} else {
					scores[index].y = fmaxf(scores[index].y,value);
				}
			}
	}
	// A sheet of equally plausible finite lights already has a good distribution.
	// Concentrate sampling only when one lamp dominates this brick's alternatives.
	for (uint32_t i=0; i<entries; i++)
		if (scores[i].x < 2*scores[i].y) areas[i] = 0;
	free(scores);
}
static id<MTLBuffer> giNearPointMap(id<MTLDevice> device, const GiLight *lights, uint32_t count, uint32_t side, bool includeAreas) {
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
	uint16_t *candidates = pages ? calloc((size_t)128 * pages, sizeof(*candidates)) : NULL;
	if (!candidates && (pages || !includeAreas)) { free(directory); return nil; }
	const simd_float3 luma = {.2126f, .7152f, .0722f};
	for (uint32_t i = 0; i < count; i++) {
		if (grouped[i] || lights[i].position.w != 0) continue;
		simd_uint3 cell = __builtin_convertvector(lights[i].position.xyz, simd_uint3);
		simd_uint3 low = simd_max(cell, one) - 1, high = simd_min(cell + 1, last);
		float power = simd_dot(lights[i].power.xyz, luma);
		for (uint32_t z = low.z; z <= high.z; z++) for (uint32_t y = low.y; y <= high.y; y++)
			for (uint32_t x = low.x; x <= high.x; x++) {
				simd_uint3 receiver = {x, y, z};
				uint16_t *pageId = directory + giNearIndex(receiver >> 2, bricks);
				uint32_t page = (*pageId & 0x7fffu) - 1;
				uint16_t *first = candidates + 128 * page + giNearIndex(receiver & 3u, 4);
				uint16_t *second = first + 64;
				if (!*first || giPreferNearPoint(lights + i, &lights[*first - 1], receiver, power)) {
					*second = *first;
					*first = i + 1;
				} else if (!*second || giPreferNearPoint(lights + i, &lights[*second - 1], receiver, power)) {
					*second = i + 1;
				}
				if (*second) *pageId |= 0x8000u;
			}
	}
	// Allocate an extra 128 bytes only on pages where two light neighbourhoods
	// overlap. At the maximum 96-block scene width, even entirely doubled pages
	// occupy 27,648 blocks, below the 15-bit directory limit.
	uint32_t blocks = pages;
	for (uint32_t i = 0; i < directorySize; i++)
		blocks += (directory[i] >> 15);
	size_t bytes = ((size_t)directorySize * (includeAreas ? 2 : 1) + 64 * blocks) * sizeof(uint16_t);
	id<MTLBuffer> table = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
	if (table) {
		table.label = @"GI nearby point sources";
		uint16_t *out = table.contents;
		if (includeAreas) {
			giNominateNearAreas(out, lights, count, bricks);
			out += directorySize;
		}
		uint32_t offset = 0;
		for (uint32_t i = 0; i < directorySize; i++) {
			uint16_t entry = directory[i];
			if (!entry) { out[i] = 0; continue; }
			uint16_t pairBit = entry & 0x8000u;
			uint32_t page = (entry & 0x7fffu) - 1, planes = pairBit ? 2 : 1;
			out[i] = pairBit | (offset + 1);
			memcpy(out + directorySize + 64 * offset, candidates + 128 * page, 64 * planes * sizeof(*out));
			offset += planes;
		}
	}
	free(candidates);
	free(directory);
	return table;
}
