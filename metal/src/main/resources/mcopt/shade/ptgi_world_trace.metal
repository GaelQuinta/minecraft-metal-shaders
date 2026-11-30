// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// BLAS primitive IDs are local to each geometry descriptor. Every pair of
// consecutive triangles belongs to the same axis-aligned voxel or partial-box quad.
static float2 giPlantCorner(uint packed, uint shift) {
	return float2((packed >> shift) & 1u, (packed >> (shift + 1u)) & 1u);
}

static uint giHitCell(uint primitiveID, uint geometryID, GiGeometry instance, device const ushort *faces, uint n,
					  thread float3 &materialNormal, thread uint *modelMaterial = nullptr, float2 bary = 0,
					  thread float2 *plantUV = nullptr, bool front = true) {
	uint index = instance.info[geometryID] + (primitiveID >> 1);
	uint packed = faces[index];
	if (modelMaterial)
		*modelMaterial = packed & 0x8000u ? faces[index + instance.info.z] : 0;
	uint local = packed & 4095u;
	uint3 cell = uint3(local & 15u, (local >> 4) & 15u, local >> 8) + uint3(instance.origin.xyz);
	uint face = (packed >> 12) & 7u;
	if (face < 6) {
		materialNormal = giFaceNormal(face);
	} else {
		uint triangle = primitiveID & 1u;
		device const ushort *attrib = faces + uint(instance.info.w + 32u * index);
		if (!front) {
			// Trace one plane, then use the original reverse triangle's quantized
			// shading normal and UV, including its independently chosen diagonal.
			uint map = attrib[7], shift = triangle * 6;
			float2 square = giPlantCorner(map, shift) * (1. - bary.x - bary.y) +
							giPlantCorner(map, shift + 2) * bary.x + giPlantCorner(map, shift + 4) * bary.y;
			triangle = uint(square.y > square.x);
			float diagonal = min(square.x, square.y), outer = abs(square.x - square.y);
			bary = ((map >> (12 + triangle)) & 1u) ? float2(diagonal, outer) : float2(outer, diagonal);
			uint delta = attrib[6];
			attrib += 32 * delta;
			if (modelMaterial)
				*modelMaterial = faces[index + delta + instance.info.z];
		}
		uint oct = attrib[12 + triangle];
		float2 o = float2(oct & 255u, oct >> 8) * (2. / 255.) - 1.;
		float3 normal = float3(o, 1. - abs(o.x) - abs(o.y));
		normal.xy += select(float2(saturate(-normal.z)), float2(-saturate(-normal.z)), normal.xy >= 0);
		materialNormal = normalize(normal);
		if (plantUV) {
			device const half *first = (device const half *)attrib;
			device const half *uv = first + 6 * triangle;
			*plantUV = float2(first[0], first[1]) * (1. - bary.x - bary.y) + float2(uv[2], uv[3]) * bary.x +
					   float2(uv[4], uv[5]) * bary.y;
		}
	}
	return giIndex(cell, n);
}
// The near scene contains exact Minecraft geometry, including roofs, tunnels and cutouts.
// Only the parts of the ray outside that cube may intersect the approximate exterior mesh.
struct GiLocalScene {};
struct GiOuterScene {
	primitive_acceleration_structure tree;
	device const uint *data;
	uint side, faceOffset;
	float3 localToFar;
};
struct GiOuterContact { float distance; float3 normal; uint albedo, emission; };
static float2 giLocalInterval(float3 origin, float3 direction, uint n, float limit) {
	float2 interval = float2(.001, limit);
	for (uint axis = 0; axis < 3; axis++) {
		float d = direction[axis];
		interval = giClipSlab(interval, origin[axis], abs(d) < 1e-8 ? 0 : 1.0/d, 0, float(n));
	}
	return interval;
}
static float giPathLength(GiLocalScene, float n) { return max(100.0, n*1.75); }
static float giPathLength(GiOuterScene outer, float n) { return max(n*1.75, 4.0*float(outer.side)+512.0); }
static bool giHasOuter(GiLocalScene) { return false; }
static bool giHasOuter(GiOuterScene) { return true; }
static GiOuterContact giOuterHit(GiLocalScene, float3, float3, uint, float) { return {}; }
static GiOuterContact giOuterHit(GiOuterScene outer, float3 origin, float3 direction, uint n, float limit) {
	GiOuterContact contact = {};
	bool inside = all(origin >= 0) && all(origin < float(n));
	float2 interior = inside ? float2(.001, giVolumeExitDistance(origin,direction,n)) :
	                           giLocalInterval(origin,direction,n,1e7);
	if (inside && limit < interior.y-.0005) return contact;
	float3 farOrigin = origin + outer.localToFar;
	intersector<triangle_data> probe;
	probe.assume_geometry_type(geometry_type::triangle);
	// End/start intervals touch the exact cube. At that shared face, choose the
	// representation which owns the block just behind the outward surface normal.
	bool crosses = interior.y > interior.x;
	uint segments = crosses ? 2u : 1u;
	for (uint k = inside && crosses ? 1u : 0u; k < segments; k++) {
		float start = k ? max(.001,interior.y-.0005) : .001;
		float stop = !k && crosses ? min(limit,interior.x+.0005) : limit;
		if (stop <= start+.00001) continue;
		for (uint seam = 0; seam < 2; seam++) {
			auto hit = probe.intersect(ray(farOrigin, direction, start, stop), outer.tree);
			if (hit.type == intersection_type::none) break;
			float3 normal = giFaceNormal(outer.data[outer.faceOffset+(hit.primitive_id>>1)]);
			float3 voxel = origin+direction*hit.distance-normal*.002;
			if (all(voxel >= 0) && all(voxel < float(n))) {
				start = hit.distance+.0005;
				if (start >= stop) break;
				continue;
			}
			float2 xz = (voxel+outer.localToFar).xz;
			uint index = giFarCellIndex(xz,outer.side);
			if (index == 0xffffffffu) break;
			uint sub = giFarSub(xz);
			device const GiFarCell &cell = reinterpret_cast<device const GiFarCell *>(outer.data)[index];
			contact.distance = hit.distance;
			contact.normal = normal;
			contact.albedo = normal.y > .5 ? cell.topColor[sub] : cell.wallColor[sub];
			contact.emission = cell.emission[sub];
			return contact;
		}
	}
	return contact;
}
static float giBoundarySky(GiLocalScene, float3 origin, float3 direction, GiGrid cells, uint side) {
	return giExteriorVisibility(origin,direction,cells,side);
}
static float giBoundarySky(GiOuterScene outer, float3 origin, float3 direction, GiGrid cells, uint side) {
	if (all(origin>=0) && all(origin<float(side))) return giExteriorVisibility(origin,direction,cells,side);
	float2 interval = giLocalInterval(origin,direction,side,giPathLength(outer,float(side)));
	if (interval.y > interval.x)
		return giExteriorVisibility(origin+direction*(interval.x+.001),direction,cells,side);
	return giFarKnownSky(origin+outer.localToFar,direction,outer.side,
	                     reinterpret_cast<device const GiFarCell *>(outer.data)) ? 1.0 : 0.0;
}
