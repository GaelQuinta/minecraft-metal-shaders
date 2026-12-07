// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Light shafts with traced visibility, a preview behind mcopt.shade.ptgi.test.shafts (docs/dev/PTGI_ISOLATION.md).
//
// The mod's own volumetric light (vl.metal, ShadeVl) draws the shafts and the lit air: its medium, density, colour, phase,
// range and strength, its sliders, its temporal pass and its blend in the final pass. What it cannot see is visibility
// finer or farther than the sun's shadow map: fence rails, leaves, small openings. This kernel supplies exactly that, a
// volume of the sun's (or moon's) visibility traced through the near scene, which vl_march reads in place of its shadow
// map inside the volume (its MCOPT_GI block, vlTracedShadow). So there is one medium and one in-scattering: the author's.
//
// gi_shaft_volume: one texel per half block over the central GI_SHAFT_VOLUME_BLOCKS of the near grid (all of it when the
// grid is smaller), R8: 1 the light reaches the texel's centre, 0 it does not, between for glass and water on the way or
// a partly open boundary beyond the grid. Each texel is one any-hit shadow ray through the acceleration structure and its
// cutout table, times the near grid's boundary skylight beyond it and the absorption of glass and water, as the diffuse
// trace lights a surface. No random numbers: a held view gives the same volume every frame. A frame refreshes one eighth
// of the slices (z % 8), all of them when the volume is new or the near grid has moved.
struct GiShaftVolume {
	int4 origin;   // xyz the volume's corner in grid-local blocks, w the slice phase (-1: all slices)
	uint4 size;    // xyz texels, w texels per block
};
kernel void gi_shaft_volume(
    GiAcceleration scene [[buffer(0)]], device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]], constant GiAbsorbers &absorbers [[buffer(14)]],
    constant GiShaftVolume &v [[buffer(15)]], texture3d<half, access::write> visibility [[texture(0)]],
    uint3 id [[thread_position_in_grid]]) {
	uint3 texel = v.origin.w < 0 ? id : uint3(id.x, id.y, id.z * 8u + uint(v.origin.w));
	if (any(texel >= v.size.xyz)) return;
	uint side = uint(p.grid.w);
	float3 point = float3(v.origin.xyz) + (float3(texel) + .5) / float(v.size.w);
	float3 light = p.lightDir.xyz;
	float seen = 0;
	if (light.y > -1 && any(light != 0)) {
		GiGrid cells = giGrid(cellStorage);
		GiIntersector shadow;
		shadow.assume_geometry_type(geometry_type::triangle);
		shadow.accept_any_intersection(true);
		float range = float(side) * 1.75;
		if (shadow.intersect(ray(point, light, .001, range), scene, alpha).type == intersection_type::none) {
			float exterior = giExteriorVisibility(point, light, cells, side);
			if (exterior > 0) {
				float3 through = giTransmission(point, light, range, cells, side, absorbers);
				seen = exterior * dot(through, float3(.2126, .7152, .0722));
			}
		}
	}
	visibility.write(half4(half(saturate(seen))), texel);
}
