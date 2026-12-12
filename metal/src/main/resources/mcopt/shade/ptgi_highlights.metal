// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Specular highlights from the sun, nearby placed lights and moving lights (the torch in the hand) on smooth opaque blocks
// (mcopt.shade.ptgi.test.highlights, GI_TEST_HIGHLIGHTS; docs/dev/PTGI_HIGHLIGHTS.md). Only blocks
// with a built-in surface class (ptgi_surface_defaults.metal) get one; a block whose sprites have a
// labPBR specular map has none, so the raster's own GGX sun highlight is never doubled. The value
// is deterministic for a pixel's jittered receiver, without history: a held view repeats per
// jitter phase and the game's TAA resolves it like any raster shading, and a moving camera sees the
// current view's highlight. Compose adds it (function constant 46). Never compiled into the trace.
constant uint GI_HIGHLIGHT_TILE_SHIFT = 3;  // 8-block tiles of the traced volume
constant uint GI_HIGHLIGHT_SLOTS = 8;       // placed lights a tile keeps, brightest first
constant float GI_HIGHLIGHT_REACH = 24;     // farthest light a tile keeps, in blocks from the tile
constant float GI_HIGHLIGHT_POINT_RADIUS = .125; // a torch or lantern flame as a sphere, in blocks
constant float GI_HIGHLIGHT_SUN_RADIUS = .02;    // the sun's angular radius in radians (drawn larger than the real one)
// A light's unshadowed highlight below this after exposure is not worth its shadow ray. It fades in
// over the next floor's worth, so the cut leaves no contour on a dark, highly exposed floor.
constant float GI_HIGHLIGHT_FLOOR = 1. / 4096.;

static uint giHighlightTiles(uint side) { return (side + (1u << GI_HIGHLIGHT_TILE_SHIFT) - 1u) >> GI_HIGHLIGHT_TILE_SHIFT; }
static float giHighlightFade(float shown) { return saturate(shown / GI_HIGHLIGHT_FLOOR - 1.0); }

// Pi times the GGX BRDF (giConductorResponse: height-correlated Smith, Schlick Fresnel) for a light of
// angular radius `spread` * 2: the lobe is widened by half the source's angular size (Karis 2013), so
// that its peak stays below F times the source's own radiance however smooth the surface.
static float3 giHighlightResponse(float3 n, float3 v, float3 l, float4 surface, float spread) {
	float unused;
	return giConductorResponse(n, v, l, surface.rgb, min(surface.w * surface.w + spread, 1.0), unused);
}
// A placed light's radiant intensity towards a receiver, in the renderer's units (intensity * cos / d^2
// is the irradiance there, as giAdjacentSample has it), and the radius of a sphere of the same projected
// area. An exposed block emitter radiates GI_SURFACE_POWER * power per unit area from each visible face.
static float3 giHighlightIntensity(GiLight l, float3 receiver, float3 toReceiver, thread float &radius) {
	if (l.position.w > 0 && l.distribution.w > 0) {
		uint visible = giVisibleFaces(l, receiver);
		float projected = 0;
		for (uint face = 0; face < 6; face++)
			if (visible & (1u << face)) projected += giFaceArea(l, face) * max(dot(giFaceNormal(face), toReceiver), 0.0);
		radius = sqrt(max(projected, 1e-4) / M_PI_F);
		return l.power.rgb * (GI_SURFACE_POWER * projected);
	}
	radius = GI_HIGHLIGHT_POINT_RADIUS;
	return l.power.rgb;
}
// Where a ray from outside first meets a block emitter's box, so its shadow ray stops at the surface.
static float giHighlightReach(GiLight l, float3 origin, float3 direction, float distance) {
	if (l.position.w <= 0) return distance;
	float3 extent = float3(.5, .5 * l.position.w, .5), inverse = 1.0 / direction;
	float3 a = (l.position.xyz - extent - origin) * inverse, b = (l.position.xyz + extent - origin) * inverse;
	float3 near = min(a, b);
	float enter = max(near.x, max(near.y, near.z));
	return enter > .01 ? min(enter, distance) : distance;
}

// Each 8-block tile of the volume keeps the placed lights that can light it most, by flux over the
// squared distance to the tile, up to GI_HIGHLIGHT_REACH. One-based indices, zero ends a list.
kernel void gi_highlight_lights(constant GiPixelParams &p [[buffer(3)]], device const GiLight *lights [[buffer(4)]],
                                constant uint4 &lightCounts [[buffer(6)]], device ushort *slots [[buffer(20)]],
                                uint3 tile [[thread_position_in_grid]]) {
	uint side = uint(p.grid.w), tiles = giHighlightTiles(side);
	if (any(tile >= tiles)) return;
	float3 low = float3(tile << GI_HIGHLIGHT_TILE_SHIFT), high = min(low + float(1u << GI_HIGHLIGHT_TILE_SHIFT), float(side));
	float score[GI_HIGHLIGHT_SLOTS];
	ushort index[GI_HIGHLIGHT_SLOTS];
	for (uint k = 0; k < GI_HIGHLIGHT_SLOTS; k++) {
		score[k] = 0;
		index[k] = 0;
	}
	uint count = min(lightCounts.x, 65535u);
	for (uint i = 0; i < count; i++) {
		GiLight l = lights[i];
		float3 gap = max(max(low - l.position.xyz, l.position.xyz - high), 0.0);
		float d2 = dot(gap, gap);
		if (d2 > GI_HIGHLIGHT_REACH * GI_HIGHLIGHT_REACH) continue;
		float value = dot(l.power.rgb, float3(.2126, .7152, .0722)) * (l.position.w > 0 && l.distribution.w > 0 ? 3.0 : 1.0) / max(d2, 1.0);
		if (!(value > score[GI_HIGHLIGHT_SLOTS - 1])) continue;
		uint k = GI_HIGHLIGHT_SLOTS - 1;
		for (; k > 0 && value > score[k - 1]; k--) {
			score[k] = score[k - 1];
			index[k] = index[k - 1];
		}
		score[k] = value;
		index[k] = ushort(i + 1);
	}
	uint first = (tile.x + tiles * (tile.y + tiles * tile.z)) * GI_HIGHLIGHT_SLOTS;
	for (uint k = 0; k < GI_HIGHLIGHT_SLOTS; k++) slots[first + k] = index[k];
}

kernel void gi_pixel_highlights(
    GiAcceleration scene [[buffer(0)]], device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    device const GiLight *lights [[buffer(4)]], constant float *gpu [[buffer(5)]],
    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], device const ushort *slots [[buffer(20)]],
    device const GiActorArgs &actors [[buffer(21)]], constant uint *movingStorage [[buffer(19)]],
    texture2d<half, access::read> material [[texture(0)]], texture2d<float, access::read> rasterDepth [[texture(1)]],
    depth2d<float, access::read> depth [[texture(2)]], texture2d<half, access::write> highlights [[texture(27)]],
    uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.xy))) return;
	float3 total = 0;
	GiGuide guide = giUnpackGuide(material.read(xy).a);
	float z = depth.read(xy);
	int side = int(p.grid.w);
	if (guide.coverage > 0 && !guide.mirror && !guide.entity && !guide.plant && !guide.far && !guide.foliage && z > 0 &&
	    abs(rasterDepth.read(xy).x - z) < 1e-7) {
		float3 position = giUnproject(float2(xy) + .5, z, p);
		float3 local = position - p.grid.xyz, n = guide.normal;
		int3 solid = int3(floor(local - n * .03));
		GiGrid cells = giGrid(cellStorage);
		uint surface = 0;
		if (all(solid >= 0) && all(solid < side)) {
			device const GiCell &cell = cells[giIndex(uint3(solid), uint(side))];
			if ((cell.albedo.w == 1 || cell.albedo.w == 2) && !giFallbackBody(cell)) surface = giSurfaceClass(cell.sky.y);
			// With the built-in materials on, the rough reflections give these classes their sun and lamps, in their lobe.
			if (GI_MATERIALS && giSurfaceReflects(surface)) surface = 0;
		}
		if (surface) {
			float4 defaults = giSurfaceDefaults(surface);
			float3 v = normalize(-position), origin = local + n * .003;
			// Visible after exposure and the edge fade of the traced volume, as composition will show it.
			float visible = max(gpu[44], 0.0) * guide.coverage;
			const float3 luma = float3(.2126, .7152, .0722);
			float nl = dot(n, p.lightDir.xyz);
			if (nl > 0 && any(p.sun.rgb > 0)) {
				float3 sun = giHighlightResponse(n, v, p.lightDir.xyz, defaults, .5 * GI_HIGHLIGHT_SUN_RADIUS) * p.sun.rgb * nl;
				// By night (moverBounds[50].w: 1 + the cap, 0 by day) the moon's highlight stops at the raster's cap for the
				// moon, in times the moonlight (ShadePixelGi: mcopt.shade.wetMoon times the disc's share at this phase): the
				// moon's disc is dim next to its light, so the sun's disc size would give a mirror image many times too bright.
				float moonCap = p.moverBounds[50].w - 1;
				if (moonCap >= 0) {
					float3 lobe = select(sun / p.sun.rgb, 0.0, p.sun.rgb <= 0);
					sun *= min(1.0, moonCap / max(max(lobe.r, max(lobe.g, lobe.b)), 1e-20));
				}
				float fade = giHighlightFade(dot(sun, luma) * visible);
				if (fade > 0)
					total += sun * fade * giExteriorVisibility(origin, p.lightDir.xyz, cells, uint(side)) *
					         giLightVisibility(origin, p.lightDir.xyz, max(100.0, p.grid.w * 1.75), 0, scene, actors, cells,
					                           uint(side), absorbers, alpha, 0, nullptr);
			}
			uint tiles = giHighlightTiles(uint(side));
			uint3 tile = uint3(clamp(int3(floor(origin)), int3(0), int3(side - 1))) >> GI_HIGHLIGHT_TILE_SHIFT;
			uint first = (tile.x + tiles * (tile.y + tiles * tile.z)) * GI_HIGHLIGHT_SLOTS;
			// Traced block lights off (settings.w 0): no placed-light highlights either.
			for (uint k = 0; k < (p.settings.w > .5 ? GI_HIGHLIGHT_SLOTS : 0u); k++) {
				uint index = slots[first + k];
				if (!index) break;
				GiLight l = lights[index - 1];
				float3 delta = l.position.xyz - origin;
				float d2 = dot(delta, delta);
				if (d2 < 1e-4) continue;
				float distance = sqrt(d2);
				float3 direction = delta / distance;
				float facing = dot(n, direction);
				if (facing <= 0) continue;
				float radius;
				float3 intensity = giHighlightIntensity(l, origin, -direction, radius);
				float3 light = giHighlightResponse(n, v, direction, defaults, radius / (2 * distance)) * intensity *
				               (facing / max(d2, .25));
				float fade = giHighlightFade(dot(light, luma) * visible);
				if (!(fade > 0)) continue;
				total += light * fade * giLightVisibility(origin, direction, giHighlightReach(l, origin, direction, distance), 0, scene,
				                                   actors, cells, uint(side), absorbers, alpha, 0, nullptr);
			}
			// The moving-light ring (the torch in the hand, tagged entity lights; buffer 19, which the trace encoder binds
			// for gi_pixel_trace and leaves bound, and p.moving.w is 0 without one): each light as the trace lights a
			// receiver from it (giSampleDirect: the raster's held-light curve shadeDlCurve over its reach, its colour times
			// p.moving and the ring's strength, faded out over the last block before its cut), with the GGX lobe in place
			// of the diffuse response, widened by a flame's size, and its own shadow ray as the trace casts it.
			if (p.moving.w > 0) {
				constant ShadeDynLights &moving = *reinterpret_cast<constant ShadeDynLights *>(movingStorage);
				float3 relative = origin + p.grid.xyz;
				uint2 candidates = shadeDlMask(moving, relative);
				for (uint word = 0; word < 2; word++)
					for (uint mask = candidates[word]; mask; mask &= mask - 1) {
						uint index = 32 * word + ctz(mask);
						constant ShadeDynLight &lamp = moving.lights[index];
						float3 localLamp = lamp.pos.xyz - p.grid.xyz;
						if (any(localLamp < 0) || any(localLamp >= p.grid.w)) continue;
						float3 offset = lamp.pos.xyz - relative;
						float d2 = dot(offset, offset), reach = lamp.pos.w, cutoff = max(reach - SHADE_DL_CUT, 0.0);
						if (d2 >= cutoff * cutoff || d2 < 1e-8) continue;
						float distance = sqrt(d2);
						float3 direction = offset / distance;
						float facing = dot(n, direction);
						if (facing <= 0) continue;
						float level = saturate((reach - max(distance, lamp.shape.x)) / 15.0);
						float3 light = giHighlightResponse(n, v, direction, defaults, GI_HIGHLIGHT_POINT_RADIUS / (2 * distance)) *
						               lamp.color.rgb * p.moving.rgb *
						               (moving.params.y * shadeDlCurve(level) * facing * saturate(cutoff - distance));
						float fade = giHighlightFade(dot(light, luma) * visible);
						if (!(fade > 0)) continue;
						total += light * fade * giLightVisibility(origin, direction, distance, giMovingCore(lamp.shape), scene, actors,
						                                          cells, uint(side), absorbers, alpha, 0, nullptr);
					}
			}
			total *= guide.coverage;
		}
	}
	highlights.write(half4(half3(clamp(total, 0.0, 60000.0)), 0), xy);
}
