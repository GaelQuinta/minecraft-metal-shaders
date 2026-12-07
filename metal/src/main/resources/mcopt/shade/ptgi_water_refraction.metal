// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The view through still water, refracted: a preview behind mcopt.shade.ptgi.test.refraction (docs/dev/PTGI_ISOLATION.md).
// Its own pipeline (GI_REFRACT_KERNEL in mcgipixel.m), compiled and dispatched only while the switch is on, over the trace
// grid after the mirrors, timed as its own stage. Nothing here runs in, or is compiled into, the diffuse trace kernel.
// It reuses the water mirror's parts (ptgi_water_reflections.metal: giReflectSurface, giReflectTrace, giReflectShade and
// the corner cache's light and resolve passes, whose buffers it clears and fills again after the mirrors) and the one
// refraction rule (giRefract, ptgi_refraction.metal).
//
// From above, a view ray that meets an exposed still-water top bends into the water at the flat surface by Snell's law.
// From below (the eye under water), a view ray that meets the surface from beneath leaves into the air inside Snell's
// window and is reflected whole outside it. The ripples are not here: the water shader keeps the author's ripple shift and
// adds it to this flat refraction, with his colour, absorption and sliders.
//
// Output, RGBA16F, two trace grids stacked (mc_gipixel_water_refraction, fragment texture 36 of the water shader's variant
// with function constant 63). Rows 0 to h-1:
//   a != 0  the surface the view ray met: its height relative to the eye (negative from above, positive from below, never
//           0), which the water fragment compares with its own to accept the texel. Then:
//             rgb >= 0        the bent ray hit terrain the eye does not see there: its radiance, linear, before exposure,
//                             without absorption along the bent ray (the water shader applies the author's over its length)
//             rgb = (-1,0,0)  from below inside the window: the ray left through the top of the traced volume (the sky,
//                             which the water shader draws itself)
//             rgb = (-2,0,0)  it left through a side or the bottom, or hit nothing this pass can shade: the water shader
//                             keeps its own picture
//             rgb = (-3,0,0)  the hit is one the eye sees on screen: the second grid says where
//   a = 0   no water surface on this texel's view ray.
// Rows h to 2h-1, for every texel with a surface: rg the hit's raster position minus this texel's centre, in raster pixels
// (on-screen hits only, else 0), b the bent ray's length in water (blocks; 0 for a ray that left into the air), a the
// traced share, falling from 1 to 0 over the last 3 blocks before the traced volume's side (1 for sky and defer), negated
// for a total internal reflection.
constant float GI_REFRACT_ON_SCREEN = -3;
// The surface seen from below: the eye in still water, the view ray rising to where it leaves the water inside the
// opaque depth (a surface inside a cell, or the top of water with air above). False if the eye is not under water, the
// ray does not rise, or it leaves the water through a side.
static bool giRefractSurfaceBelow(float3 eye, float3 dir, float limit, GiGrid cells, uint side, thread GiReflectSurface &found) {
	if (dir.y <= 0) return false;
	float t = giWaterExit(eye, dir, cells, side);
	if (t <= 0 || t >= limit) return false;
	float3 at = fma(dir, float3(t), eye);
	// It must leave upward: through a surface inside a cell or into the cell above, not through a side.
	int3 cell = int3(floor(at - float3(0, 1e-3, 0)));
	if (any(cell < 0) || any(cell >= int(side))) return false;
	float level = giWaterLevel(cells[giIndex(uint3(cell), side)]);
	if (level <= 0 || abs(at.y - (float(cell.y) + level)) > 2e-3) return false;
	found.position = at;
	found.normal = float3(0, -1, 0);
	found.distance = t;
	return true;
}
// Where a hit the eye also sees lies on the raster: its projection, accepted when the four raster pixels around it show the
// same plane near the same point (giReflectOnScreen's test) with half the bilinear weight.
static bool giRefractOnScreen(float3 hit, float3 normal, float3 eye, constant GiReflectFrame &frame, constant GiPixelParams &p,
                              depth2d<float, access::read> depth, thread float2 &pixel) {
	float3 toEye = eye - hit;
	float range = length(toEye);
	if (dot(normal, toEye) <= .08 * range) return false;
	float4 clip = frame.viewProj * float4(hit, 1);
	if (clip.w <= 1e-6) return false;
	pixel = (clip.xy / clip.w * .5 + .5) * p.screen.xy;
	float2 corner = pixel - .5;
	int2 first = int2(floor(corner));
	float2 f = corner - float2(first);
	float plane = .02 + .002 * range, reach = .1 + 4 * range / max(p.projection[1][1] * p.screen.y, 1e-6);
	float weights = 0;
	for (int i = 0; i < 4; i++) {
		int2 offset = int2(i & 1, i >> 1), at = first + offset;
		float weight = (offset.x ? f.x : 1 - f.x) * (offset.y ? f.y : 1 - f.y);
		if (weight <= 0 || any(at < 0) || any(at >= int2(p.screen.xy))) continue;
		float z = depth.read(uint2(at));
		if (z <= 0) continue;
		float3 seen = giUnproject(float2(at) + .5, z, p) - hit;
		if (abs(dot(seen, normal)) > plane || length(seen) > reach) continue;
		weights += weight;
	}
	return weights >= .5;
}
kernel void gi_water_refract(
    GI_REFLECT_BINDINGS, device atomic_uint *corners [[buffer(17)]], device GiReflectPending *pending [[buffer(18)]],
    device atomic_uint *pendingCount [[buffer(19)]], depth2d<float, access::read> depth [[texture(2)]],
    texture2d<half, access::write> refraction [[texture(0)]], uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.zw))) return;
	uint2 second = uint2(xy.x, xy.y + uint(p.screen.w));
	float2 pixel = (float2(xy) + .5) * p.screen.xy / p.screen.zw;
	uint2 raster = min(uint2(pixel), uint2(p.screen.xy) - 1);
	float4 e = p.invViewProj[2];
	float3 eye = e.xyz / e.w;
	float3 view = normalize(giUnproject(pixel, .5, p) - eye);
	float z = depth.read(raster);
	float limit = z > 0 ? dot(giUnproject(pixel, z, p) - eye, view) : INFINITY;
	uint side = uint(p.grid.w);
	GiGrid cells = giGrid(cellStorage);
	float3 local = eye - p.grid.xyz;
	GiReflectSurface surface;
	bool below = giRefractSurfaceBelow(local, view, limit, cells, side, surface);
	if (!below && !giReflectSurface(local, view, limit, cells, side, absorbers, surface)) {
		refraction.write(half4(0), xy);
		refraction.write(half4(0), second);
		return;
	}
	float height = surface.position.y + p.grid.y - eye.y;
	height = below ? max(height, 1.0 / 1024) : min(height, -1.0 / 1024);
	float water = giMediumIndex(GI_SURFACE_WATER);
	// Above: into the water. Below: out into the air, or reflected whole past the critical angle.
	GiRefraction bent = giRefract(view, surface.normal, below ? water : 1 / water);
	bool inWater = !below || bent.total;
	float3 direction = bent.direction;
	float3 origin = surface.position + .003 * direction; // (along the ray: no sideways shift of where it lands)
	GiReflectRay traced = giReflectTrace(origin, direction, scene, alpha, side);
	float sign = bent.total ? -1 : 1;
	if (traced.kind != 0) {
		refraction.write(half4(traced.kind == 1 ? -1 : -2, 0, 0, half(height)), xy);
		refraction.write(half4(0, 0, 0, half(sign)), second);
		return;
	}
	float3 hit = origin + traced.hit.distance * direction, faceNormal;
	float edge = min(min(hit.x, float(side) - hit.x), min(hit.z, float(side) - hit.z));
	half fade = half(saturate(edge / 3) * sign);
	half path = half(inWater ? traced.hit.distance + .003 : 0);
	uint model = 0;
	float2 plantUV = 1e10;
	giHitCell(traced.hit.primitive_id, traced.hit.geometry_id, geometry[traced.hit.instance_id], faces, side, faceNormal,
	          &model, traced.hit.triangle_barycentric_coord, &plantUV, traced.hit.triangle_front_facing);
	float2 seen;
	if (frame.onScreen && giRefractOnScreen(hit + p.grid.xyz, dot(faceNormal, direction) < 0 ? faceNormal : -faceNormal, eye, frame,
	                                        p, depth, seen)) {
		refraction.write(half4(GI_REFRACT_ON_SCREEN, 0, 0, half(height)), xy);
		refraction.write(half4(half2(seen - pixel), path, fade), second);
		return;
	}
	GiLightSampler sampler{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
	                       nullptr, nullptr, nullptr, nullptr, nullptr};
	float footprint = (surface.distance + traced.hit.distance) * 2 / max(p.projection[1][1] * p.screen.w, 1e-6);
	GiReflectHit at;
	float3 radiance = float3(-2, 0, 0);
	if (giReflectShade(traced, origin, direction, footprint, faces, cells, side, p, geometry, details, texels, sampler, scene, alpha,
	                   absorbers, at, inWater)) {
		radiance = at.radiance;
		uint slot = ~0u;
		if (frame.paths) {
			bool claimed = true;
			for (uint k = 0; k < 4 && claimed; k++) {
				float unused;
				claimed = giReflectClaim(corners, giReflectCorner(at.block, at.face, at.local, k, unused), frame.corners - 1);
			}
			if (claimed) slot = atomic_fetch_add_explicit(pendingCount, 1, memory_order_relaxed);
		}
		// No absorption along the bent ray in water (the water shader's); through the air, glass's as the mirror has it.
		float3 transmission = inWater ? 1 : giTransmission(origin, direction, traced.hit.distance, cells, side, absorbers);
		if (slot < frame.pending)
			pending[slot] = GiReflectPending{float4(at.local, as_type<float>(at.face)), float4(at.albedo * transmission, 0), xy,
			                                 uint2(at.block.x | (at.block.y << 7) | (at.block.z << 14), 0)};
		else
			radiance += at.ambient;
		radiance = clamp(radiance * transmission, 0.0, 60000.0);
	}
	refraction.write(half4(half3(radiance), half(height)), xy);
	refraction.write(half4(0, 0, path, fade), second);
}
// The still water above each column of the traced volume, for the raster's sun under water (terrain_own.metal, constant
// 70): x the topmost water surface's height (grid-local y), y the bottom of the water run under it; -1 for a dry column.
// One thread a column, once per published scene while the refraction switch is on (mc_gipixel_water_columns).
kernel void gi_water_columns(device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
                             texture2d<float, access::write> columns [[texture(0)]], uint2 xz [[thread_position_in_grid]]) {
	uint side = uint(p.grid.w);
	if (any(xz >= side)) return;
	GiGrid cells = giGrid(cellStorage);
	float surface = -1, bottom = -1;
	for (int y = int(side) - 1; y >= 0; y--) {
		float level = giWaterLevel(cells[giIndex(uint3(xz.x, uint(y), xz.y), side)]);
		if (level > 0) {
			if (surface < 0) surface = float(y) + level;
			bottom = float(y);
		} else if (surface >= 0) break;
	}
	columns.write(float4(surface, bottom, 0, 0), xz);
}
