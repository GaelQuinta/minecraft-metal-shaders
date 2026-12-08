// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Refraction where a ray changes medium (roadmap item 14), behind mcopt.shade.ptgi.test.refraction
// (docs/dev/PTGI_ISOLATION.md). One rule for every traced ray that crosses a boundary between media: Snell's law with
// the media's indices, the Fresnel split, and total internal reflection past the critical angle. Nothing here runs
// unless a pipeline built for the switch calls it: the view kernel (ptgi_water_refraction.metal) and, under function
// constant 64, the diffuse trace's sun at vertices under water.
//
// The indices come from the built-in surface table's F0 (ptgi_surface_defaults.metal), so there is one source:
// F0 = ((n - 1) / (n + 1))^2, so n = (1 + sqrt F0) / (1 - sqrt F0): water .02 gives 1.330, ice .018 1.310, glass .04 1.5.
constant uint GI_SURFACE_WATER = 1, GI_SURFACE_ICE = 2, GI_SURFACE_GLASS = 5;
static float giMediumIndex(uint surface) {
	float r = sqrt(giSurfaceDefaults(surface).x);
	return (1 + r) / (1 - r);
}
// Function constant 64 (ray flag 25, GI_RAY_REFRACT_LIGHT): the diffuse trace bends the sun at path vertices under still
// water (giPixelIncoming). Undefined in every other pipeline, where that code is not compiled.
constant bool GI_REFRACT_LIGHT_SET [[function_constant(64)]];
constant bool GI_REFRACT_LIGHT = is_function_constant_defined(GI_REFRACT_LIGHT_SET) && GI_REFRACT_LIGHT_SET;

struct GiRefraction {
	float3 direction;  // the ray beyond the boundary, or the reflected ray on total internal reflection
	float transmitted; // the share of the light that crosses (1 - F); 0 on total internal reflection
	bool total;
};
// A unit ray d meets a boundary whose unit normal faces it (dot(d, normal) < 0); eta is the index on d's side over the
// index beyond. Fresnel is Schlick's with the pair's F0, ((eta - 1) / (eta + 1))^2, taken at the angle on the less dense
// side, so the share that crosses is the same either way along one path (the exact Fresnel equations are symmetric so);
// it is the water and glass mirrors' Schlick (glass: n 1.5, F0 .04) at the same angle.
static GiRefraction giRefract(float3 d, float3 normal, float eta) {
	float cosI = min(-dot(d, normal), 1.0);
	float sin2T = eta * eta * max(1 - cosI * cosI, 0.0);
	GiRefraction r;
	if (sin2T >= 1) {
		r.direction = d + 2 * cosI * normal;
		r.transmitted = 0;
		r.total = true;
		return r;
	}
	float cosT = sqrt(1 - sin2T);
	r.direction = normalize(eta * d + (eta * cosI - cosT) * normal);
	float f0 = (eta - 1) / (eta + 1);
	f0 *= f0;
	float m = 1 - (eta > 1 ? cosT : cosI), m2 = m * m;
	r.transmitted = 1 - (f0 + (1 - f0) * m2 * m2 * m);
	r.total = false;
	return r;
}
// A flat slab of index n and thickness h (a glass block, a pane) that a ray d enters through a face of unit normal
// normal (facing d): the ray leaves parallel to d, from the entry point plus this offset (Snell twice, no total
// reflection since the faces are parallel). A ray across a single boundary (water with air above) keeps its bent
// direction instead: giRefract.
static float3 giSlabExit(float3 d, float3 normal, float n, float h) {
	GiRefraction inside = giRefract(d, normal, 1 / n);
	return inside.direction * (h / max(-dot(inside.direction, normal), 1e-4));
}
// The sun (direction l toward it, l.y > 0) seen from under a flat water surface of index n: the direction toward it
// inside the water, and the factor on its irradiance across a plane facing that direction: the share that crosses times
// the beam's narrowing, cos(incidence) / cos(refraction), so a level bed under the surface receives (1 - F) of what it
// would in air, as the light through the surface's area is conserved.
struct GiRefractedSun {
	float3 direction;
	float factor;
};
static GiRefractedSun giRefractedSun(float3 l, float n) {
	GiRefraction down = giRefract(-l, float3(0, 1, 0), 1 / n);
	GiRefractedSun sun;
	sun.direction = -down.direction;
	sun.factor = down.transmitted * l.y / max(sun.direction.y, 1e-4);
	return sun;
}
// Still water's liquid in a cell: its surface height above the cell's floor (1 for water with more above it), 0 for none.
// Still water keeps its height in sky.w, a waterlogged partial a negative one in emission.w (giReflectSurface's encoding).
static float giWaterLevel(device const GiCell &c) {
	return c.sky.z == 2 ? c.sky.w : c.sky.z == 0 && c.emission.w < 0 ? -c.emission.w : 0;
}
// From a point under still water, the distance along dir (upward) to where it leaves the water: through a surface inside
// a cell, through the top of water with air above, or through a side. 0 when the point is not under water (or dir does
// not rise); the walk stops at the volume's side.
static float giWaterExit(float3 origin, float3 dir, GiGrid cells, uint side) {
	if (dir.y <= 0) return 0;
	int3 cell = int3(floor(origin));
	if (any(cell < 0) || any(cell >= int(side))) return 0;
	float level = giWaterLevel(cells[giIndex(uint3(cell), side)]);
	if (level <= 0 || origin.y >= float(cell.y) + level) return 0;
	float3 inverse = select(float3(INFINITY), 1 / dir, abs(dir) > 1e-8);
	float t = 0;
	for (uint i = 0; i < 2 * side; i++) {
		float3 boundary = float3(select(cell, cell + 1, dir > 0));
		float3 exits = select(float3(INFINITY), (boundary - origin) * inverse, abs(dir) > 1e-8);
		float next = min(exits.x, min(exits.y, exits.z));
		if (level < 1) {
			float surface = (float(cell.y) + level - origin.y) * inverse.y;
			if (surface <= next) return max(surface, 1e-4);
		}
		t = next;
		cell += select(int3(0), select(int3(-1), int3(1), dir > 0), exits <= t);
		if (any(cell < 0) || any(cell >= int(side))) return t;
		level = giWaterLevel(cells[giIndex(uint3(cell), side)]);
		if (level <= 0) return t; // into air (or a block): left the water there
		if (fma(dir.y, t, origin.y) >= float(cell.y) + level) return t; // (entered sideways above that cell's surface)
	}
	return t;
}
// The distance to where a rising ray from a point under still water leaves it through the water's top (a surface inside a
// cell, or the top of water with air above); 0 when it is not under water or leaves through a side or into a block, where
// no flat surface bends it.
static float giWaterSurfaceExit(float3 origin, float3 dir, GiGrid cells, uint side) {
	float t = giWaterExit(origin, dir, cells, side);
	if (t <= 0) return 0;
	float3 at = fma(dir, float3(t), origin);
	int3 cell = int3(floor(at - float3(0, 1e-3, 0)));
	if (any(cell < 0) || any(cell >= int(side))) return 0;
	float level = giWaterLevel(cells[giIndex(uint3(cell), side)]);
	if (level <= 0 || abs(at.y - (float(cell.y) + level)) > 2e-3) return 0;
	int3 above = int3(floor(at + float3(0, 1e-3, 0)));
	if (all(above >= 0) && all(above < int(side)) && cells[giIndex(uint3(above), side)].albedo.w == 1) return 0; // (a block lid)
	return t;
}
