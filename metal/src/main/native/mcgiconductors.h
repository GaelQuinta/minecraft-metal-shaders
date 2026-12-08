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
			if (!result) {
				result = [NSMutableData dataWithLength:count];
				if (!result) return nil;
			}
			((uint8_t *)result.mutableBytes)[i] = flags;
		}
	}
	return result;
}
static void giMirrorRectInclude(GiMirrorRect *rect, unsigned u0, unsigned v0, unsigned u1, unsigned v1) {
	if (!rect->u1)
		*rect = (GiMirrorRect){u0, v0, u1, v1};
	else {
		rect->u0 = MIN(rect->u0, u0);
		rect->v0 = MIN(rect->v0, v0);
		rect->u1 = MAX(rect->u1, u1);
		rect->v1 = MAX(rect->v1, v1);
	}
}
static void giConductorBounds(GiChunk *section, uint64_t revision, simd_int3 offset, NSData *materials,
							  simd_int3 *lower, simd_int3 *upper, unsigned *normals, bool *present,
							  GiMirrorRect sceneRects[6][97]) {
	if (section->conductorRevision != revision) {
		section->conductorRevision = revision;
		section->hasConductor = false;
		section->conductorNormals = 0;
		if (section->mirrorRects)
			memset(section->mirrorRects, 0, 6 * 17 * sizeof(GiMirrorRect));
		section->conductorMin = (simd_int3){16, 16, 16};
		section->conductorMax = (simd_int3){0};
		const uint8_t *flags = materials.bytes;
		size_t count = materials.length;
		for (unsigned i = 0; i < section->faceCount; i++) {
			unsigned quad = section->faces[i], local = quad & 4095, face = (quad >> 12) & 7;
			if (face >= 6)
				continue;
			const GiCell *c = giSectionCell(&section->cells, local);
			int id = (quad & 0x8000 ? section->modelMaterials[i - section->firstModel] : (int)c->faces[face][3]) - 2;
			if (id < 0 || (size_t)id >= count || !flags[id])
				continue;
			section->hasConductor = true;
			if (!(flags[id] & 2))
				continue;
			simd_int3 xyz = {local & 15, (local >> 4) & 15, local >> 8};
			section->conductorMin = simd_min(section->conductorMin, xyz);
			section->conductorMax = simd_max(section->conductorMax, xyz + 1);
			section->conductorNormals |= 1u << face;
			// These are the exact coordinate planes of full opaque/cutout voxels.
			// Partial collision shapes can have fractional faces and use ordinary transport.
			if (c->albedo[3] == 1 || c->albedo[3] == 3) {
				if (!section->mirrorRects)
					section->mirrorRects = calloc(6 * 17, sizeof(GiMirrorRect));
				if (section->mirrorRects) {
					unsigned axis = face / 2, coord = xyz[axis] + (face & 1), u = xyz[(axis + 1) % 3],
							 v = xyz[(axis + 2) % 3];
					giMirrorRectInclude(section->mirrorRects + face * 17 + coord, u, v, u + 1, v + 1);
					if (i >= section->opaqueFaces)
						giMirrorRectInclude(section->mirrorRects + (face ^ 1) * 17 + coord, u, v, u + 1, v + 1);
				}
			}
			if (i >= section->opaqueFaces)
				section->conductorNormals |= 1u << (face ^ 1u);
		}
	}
	*present |= section->hasConductor;
	if (section->conductorNormals) {
		*lower = simd_min(*lower, offset + section->conductorMin);
		*upper = simd_max(*upper, offset + section->conductorMax);
		*normals |= section->conductorNormals;
		if (section->mirrorRects)
			for (unsigned face = 0; face < 6; face++)
				for (unsigned plane = 0; plane < 17; plane++) {
					GiMirrorRect rect = section->mirrorRects[face * 17 + plane];
					if (!rect.u1)
						continue;
					unsigned axis = face / 2, u = offset[(axis + 1) % 3], v = offset[(axis + 2) % 3];
					giMirrorRectInclude(&sceneRects[face][offset[axis] + plane], u + rect.u0, v + rect.v0, u + rect.u1,
										v + rect.v1);
				}
	}
}
static unsigned giRelayedSunPoint(simd_int3 p) { return p.x | (p.y << 7) | (p.z << 14); }

static id<MTLBuffer> giMirrorLightTable(id<MTLDevice> device, unsigned side, GiMirrorRect rects[6][97],
										const GiLight *lights, unsigned lightCount) {
	unsigned planes = 0, points = 0;
	for (unsigned face = 0; face < 6; face++)
		for (unsigned c = 0; c <= side; c++)
			planes += rects[face][c].u1 != 0;
	if (!planes)
		return nil;
	for (unsigned i = 0; i < lightCount; i++)
		points += lights[i].position.w == 0;
	size_t pointStart = 4 + planes * 2, words = pointStart + points;
	id<MTLBuffer> table = [device newBufferWithLength:words * sizeof(uint32_t) options:MTLResourceStorageModeShared];
	if (!table)
		return nil;
	uint32_t *data = table.contents;
	data[0] = planes;
	data[1] = points;
	data[2] = (uint32_t)pointStart;
	data[3] = 0;
	unsigned next = 4;
	for (unsigned face = 0; face < 6; face++)
		for (unsigned c = 0; c <= side; c++) {
			GiMirrorRect r = rects[face][c];
			if (!r.u1)
				continue;
			data[next++] = face | (c << 3);
			data[next++] = r.u0 | (r.v0 << 7) | (r.u1 << 14) | (r.v1 << 21);
		}
	for (unsigned i = 0; i < lightCount; i++)
		if (lights[i].position.w == 0)
			data[next++] = i;
	table.label = @"GI mirror planes and point sources";
	return table;
}
