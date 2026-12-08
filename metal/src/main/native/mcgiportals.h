// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#pragma once
#include "mcgicells.h"

// Small, framed air openings connect a darker volume to an exterior with high Minecraft
// skylight. These approximate portals only shape the sampling PDF; Metal rays still
// determine all radiance and visibility.
enum {
	GI_PORTAL_SOLID = 16,
	GI_PORTAL_OTHER = 17,
	GI_PORTAL_MAX_SPAN = 4,
	GI_PORTAL_RADIUS = 16,
	GI_PORTAL_LIMIT = 256
};

// A lower-left aperture corner must border a solid on both tangential axes. At a
// section edge the neighbor may arrive in a different upload; defer that check to publication.
static unsigned giApertureCorner(const GiCell *cells, int local) {
	bool x = (local & 15) == 0 || cells[local - 1].albedo[3] == 1;
	bool y = ((local >> 4) & 15) == 0 || cells[local - 16].albedo[3] == 1;
	bool z = (local >> 8) == 0 || cells[local - 256].albedo[3] == 1;
	return (y && z) | ((z && x) << 1) | ((x && y) << 2);
}
static uint8_t giPortalVoxel(GiGrid grid, int index) {
	const GiCell *c = giGridCell(grid, index);
	if (c->albedo[3] != 0)
		return c->albedo[3] == 1 ? GI_PORTAL_SOLID : GI_PORTAL_OTHER;
	return (uint8_t)fminf(15, fmaxf(0, c->sky[0] * 15 + .5f));
}
static int giApertureSpan(GiGrid grid, int first, int stride, int remaining) {
	for (int extent = 1; extent <= GI_PORTAL_MAX_SPAN && extent < remaining; extent++) {
		uint8_t v = giPortalVoxel(grid, first + extent * stride);
		if (v == GI_PORTAL_SOLID)
			return extent;
		if (v > 15)
			return 0;
	}
	return 0;
}
static int giApertureDirection(GiGrid grid, int first, int normal, int du, int dv, int w, int h) {
	int sky[2] = {0, 0};
	for (int v = -1; v <= h; v++)
		for (int u = -1; u <= w; u++) {
			int i = first + du * u + dv * v;
			bool inside = u >= 0 && u < w && v >= 0 && v < h;
			if (inside && giPortalVoxel(grid, i) > 15)
				return 0;
			// All four in-plane sides must be structural. Avoid classifying canopy holes or a lone ledge.
			if (!inside && ((u >= 0 && u < w) || (v >= 0 && v < h)) && giPortalVoxel(grid, i) != GI_PORTAL_SOLID)
				return 0;
			uint8_t low = giPortalVoxel(grid, i - normal), high = giPortalVoxel(grid, i + normal);
			if (low <= 15)
				sky[0] += low;
			if (high <= 15)
				sky[1] += high;
		}
	int area = (w + 2) * (h + 2);
	if (MAX(sky[0], sky[1]) < area * 12 || abs(sky[1] - sky[0]) < MAX(2, area / 3))
		return 0;
	return sky[1] > sky[0] ? 1 : -1;
}
// Only a direction proposal is culled here. Intersections still determine radiance.
static bool giApertureLine(GiGrid grid, int n, simd_float3 mouth, simd_float3 receiver) {
	simd_int3 cell = __builtin_convertvector(receiver, simd_int3);
	const GiCell *r = giGridCell(grid, cell.x + n * (cell.y + n * cell.z));
	if (r->albedo[3] != 0 || r->sky[0] <= 0 || r->sky[0] >= .999f)
		return false;
	simd_float3 d = mouth - receiver;
	int steps = (int)ceilf(2.f * simd_reduce_max(simd_abs(d)));
	if (steps <= 1)
		return true;
	for (int i = 1; i < steps; i++) {
		simd_int3 v = __builtin_convertvector(receiver + (float)i / (float)steps * d, simd_int3);
		if (giGridCell(grid, v.x + n * (v.y + n * v.z))->albedo[3] == 1)
			return false;
	}
	return true;
}
static bool giApertureReachable(GiGrid grid, int n, simd_float3 mouth, simd_float3 tile) {
	if (giApertureLine(grid, n, mouth, tile))
		return true;
	for (int corner = 0; corner < 8; corner++) {
		simd_float3 delta = {(corner & 1) ? 1.5f : -1.5f, (corner & 2) ? 1.5f : -1.5f, (corner & 4) ? 1.5f : -1.5f};
		if (giApertureLine(grid, n, mouth, tile + delta))
			return true;
	}
	return false;
}
static void giAssignAperture(uint32_t *table, float *scores, int n, GiGrid grid, simd_int3 p, int axis, int sign,
                             int w, int h, uint32_t id) {
	int side = n / 4, u = (axis + 1) % 3, v = (axis + 2) % 3;
	simd_float3 center = __builtin_convertvector(p, simd_float3);
	center[axis] += sign > 0;
	center[u] += .5f * w;
	center[v] += .5f * h;
	simd_float3 mouth = center;
	mouth[axis] -= sign * 1.01f;
	// Bits 0..20 hold a 7-bit XYZ corner, followed by axis, orientation, width-1 and height-1.
	uint32_t key = (uint32_t)p.x | ((uint32_t)p.y << 7) | ((uint32_t)p.z << 14) | ((uint32_t)axis << 21) |
	               ((uint32_t)(sign > 0) << 23) | ((uint32_t)(w - 1) << 24) | ((uint32_t)(h - 1) << 26) | (1u << 31);
	table[2 * side * side * side + id] = key;
	simd_int3 lo = simd_clamp(__builtin_convertvector((center - GI_PORTAL_RADIUS) / 4.f, simd_int3), 0, side - 1);
	simd_int3 hi = simd_clamp(__builtin_convertvector((center + GI_PORTAL_RADIUS) / 4.f, simd_int3), 0, side - 1);
	for (int z = lo.z; z <= hi.z; z++)
		for (int y = lo.y; y <= hi.y; y++)
			for (int x = lo.x; x <= hi.x; x++) {
				simd_float3 delta = center - ((simd_float3){x, y, z} * 4 + 2);
				float depth = delta[axis] * sign;
				float d2 = simd_length_squared(delta);
				// A tile straddling the aperture plane can contain interior receivers.
				// The shader checks the true side and normal for each receiver.
				if (depth <= -2 || d2 > GI_PORTAL_RADIUS * GI_PORTAL_RADIUS)
					continue;
				// Squared projected solid angle gives the same ordering while avoiding a square root.
				float extent = w * h * fmaxf(.5f, depth), distance = 1.f + d2;
				float score = extent * extent / (distance * distance * distance);
				int tile = x + side * (y + side * z);
				// A receiver behind a shelf can see the sunlit floor without
				// seeing the window itself. Keep an independent suggestion for it.
				int solar = tile + side*side*side;
				if (score > scores[solar]) { scores[solar] = score; table[solar] = id + 1; }
				if (score > scores[tile] && giApertureReachable(grid, n, mouth, (simd_float3){x, y, z} * 4 + 2)) {
					scores[tile] = score;
					table[tile] = key;
				}
			}
}
typedef struct {
	simd_int3 corner;
	int axis, sign, width, height;
} GiAperture;
static uint32_t *giFindPortals(const GiParams *params, GiGrid grid, GiChunk **sections, int count,
                               uint32_t *portalCount) {
	int n = params->info[0], tileCount = n * n * n / 64;
	uint32_t found = 0;
	*portalCount = 0;
	bool exterior = false, interior = false;
	for (int k = 0; k < count; k++) {
		exterior |= sections[k]->hasSky;
		interior |= sections[k]->hasDimAir;
	}
	if (!exterior || !interior)
		return NULL;
	// Delay table allocation and scoring until the scene has a useful number of openings.
	GiAperture openings[GI_PORTAL_LIMIT];
	int stride[3] = {1, n, n * n};
	for (int k = 0; k < count; k++) {
		const GiChunk *section = sections[k];
		simd_int3 base = {section->x * 16 - params->worldOrigin[0], section->y * 16 - params->worldOrigin[1],
		                  section->z * 16 - params->worldOrigin[2]};
		for (int t = 0; t < section->cornerCount; t++) {
			unsigned packed = section->portalCorners[t], local = packed & 4095, axes = packed >> 12;
			simd_int3 p = base + (simd_int3){local & 15, (local >> 4) & 15, local >> 8};
			if (simd_any(p < 1) || simd_any(p >= n - 1))
				continue;
			int i = p.x + n * (p.y + n * p.z);
			for (int axis = 0; axis < 3; axis++) {
				if (!(axes & (1u << axis)))
					continue;
				int u = (axis + 1) % 3, v = (axis + 2) % 3, du = stride[u], dv = stride[v], normal = stride[axis];
				if (giPortalVoxel(grid, i - du) != GI_PORTAL_SOLID ||
				    giPortalVoxel(grid, i - dv) != GI_PORTAL_SOLID || giPortalVoxel(grid, i - normal) > 15 ||
				    giPortalVoxel(grid, i + normal) > 15)
					continue;
				int w = giApertureSpan(grid, i, du, n - p[u]), h = giApertureSpan(grid, i, dv, n - p[v]);
				if (!w || !h)
					continue;
				int sign = giApertureDirection(grid, i, normal, du, dv, w, h);
				if (!sign)
					continue;
				// A perforated sheet can contain thousands of tiny holes. A single-rectangle
				// proposal is unsuitable in this case; keep cosine sampling and bound worker time.
				if (found == GI_PORTAL_LIMIT)
					return NULL;
				openings[found++] = (GiAperture){p, axis, sign, w, h};
			}
		}
	}
	if (!found)
		return NULL;
	float *scores = calloc(2*tileCount, sizeof(*scores));
	uint32_t *table = calloc(2*tileCount + found, sizeof(*table));
	if (!scores || !table) {
		free(scores);
		free(table);
		return NULL;
	}
	for (uint32_t i = 0; i < found; i++) {
		GiAperture a = openings[i];
		giAssignAperture(table, scores, n, grid, a.corner, a.axis, a.sign, a.width, a.height, i);
	}
	free(scores);
	*portalCount = found;
	return table;
}
static void giBuildPortals(id<MTLDevice> d, GiScene *scene, GiGrid grid, GiChunk **sections, int sectionCount) {
	int n = scene->params.info[0];
	uint32_t count;
	uint32_t *table = giFindPortals(&scene->params, grid, sections, sectionCount, &count);
	if (!table)
		return;
	scene->portals = [d newBufferWithBytes:table
	                                length:(2 * (n * n * n / 64) + count) * sizeof(*table)
	                               options:MTLResourceStorageModeShared];
	if (scene->portals)
		scene->portalCount = count;
	free(table);
}
