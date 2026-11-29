// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A delta sun can reach a diffuse receiver via a perfectly smooth cardinal
// face. Restrict its connection ray to the extents of actual eligible quads.
static NSData *giConductorMaterials(id<MTLBuffer> detailBuffer, id<MTLBuffer> pixelBuffer) {
	const GiDetail *details = detailBuffer.contents;
	const uint32_t *texels = pixelBuffer.contents;
	size_t count = detailBuffer.length / sizeof(GiDetail), words = pixelBuffer.length / sizeof(uint32_t);
	NSMutableData *result = nil;
	for (size_t i = 0; i < count; i++) {
		GiDetail d = details[i];
		if (!(d.mean.w >= 1 && d.mean.w < words))
			continue;
		unsigned start = texels[(size_t)d.mean.w];
		size_t size = (size_t)d.texture.y * d.texture.z;
		if (!start || start - 1 >= words || (size + 1) / 2 > words - (start - 1))
			continue;
		unsigned flags = 0;
		for (size_t j = 0; j < size; j++) {
			unsigned sample = (texels[start - 1 + j / 2] >> (16 * (j & 1))) & 65535;
			if ((sample >> 8) == 0)
				continue;
			flags = 1;
			if ((sample & 255) == 255) {
				flags = 3;
				break;
			}
		}
		if (flags) {
			if (!result)
				result = [NSMutableData dataWithLength:count];
			((uint8_t *)result.mutableBytes)[i] = flags;
		}
	}
	return result;
}
static void giConductorBounds(GiChunk *section, uint64_t revision, simd_int3 offset, NSData *materials,
							  simd_int3 *lower, simd_int3 *upper, unsigned *normals, bool *present) {
	if (section->conductorRevision != revision) {
		section->conductorRevision = revision;
		section->hasConductor = false;
		section->conductorNormals = 0;
		section->conductorMin = (simd_int3){16, 16, 16};
		section->conductorMax = (simd_int3){0};
		const uint8_t *flags = materials.bytes;
		size_t count = materials.length;
		for (unsigned i = 0; i < section->faceCount; i++) {
			unsigned quad = section->faces[i], local = quad & 4095, face = quad >> 12;
			if (face >= 6)
				continue;
			const GiCell *c = giSectionCell(&section->cells, local);
			int id = (int)c->faces[face][3] - 2;
			if (id < 0 || (size_t)id >= count || !flags[id])
				continue;
			section->hasConductor = true;
			if (!(flags[id] & 2))
				continue;
			simd_int3 xyz = {local & 15, (local >> 4) & 15, local >> 8};
			section->conductorMin = simd_min(section->conductorMin, xyz);
			section->conductorMax = simd_max(section->conductorMax, xyz + 1);
			section->conductorNormals |= 1u << face;
			if (i >= section->opaqueFaces)
				section->conductorNormals |= 1u << (face ^ 1u);
		}
	}
	*present |= section->hasConductor;
	if (section->conductorNormals) {
		*lower = simd_min(*lower, offset + section->conductorMin);
		*upper = simd_max(*upper, offset + section->conductorMax);
		*normals |= section->conductorNormals;
	}
}
static unsigned giRelayedSunPoint(simd_int3 p) { return p.x | (p.y << 7) | (p.z << 14); }
