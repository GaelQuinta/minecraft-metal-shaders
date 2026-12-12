// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Traced flat-water mirror, a preview behind mcopt.shade.ptgi.test.reflections (docs/dev/PTGI_ISOLATION.md). Its own
// pipeline (GI_WATER_KERNEL in mcgipixel.m), compiled and dispatched only while the switch is on, over the trace grid
// after composition. Nothing here runs in, or is compiled into, the diffuse trace kernel.
//
// Three parts, so later work can extend one each: giReflectSurface finds the first reflective surface on a texel's view
// ray (still-water tops now), giReflectTrace traces the mirrored ray and classifies its end, giReflectShade lights a hit.
// No per-frame random numbers anywhere: a held view gives the same output frame after frame (the GI estimate at an
// off-screen hit draws its paths from seeds fixed to world block corners).
//
// Light at the hit (P4). The pass runs after composition, so a hit the eye also sees takes the composed frame's own
// radiance there (giReflectOnScreen: raster sun, traced GI, block light and emission exactly as on screen, and the same
// colour the screen-space reflection reads). Elsewhere giReflectShade lights it with the diffuse trace's model:
// emission and sun with one shadow ray per texel, and block and indirect light from a corner cache:
//
// The corner cache. Block and indirect light vary slowly, and the off-screen hits of one frame lie on few block faces
// (a lake view: 30,000 texels on under 1,000 faces). So that light is gathered once per face corner (a world block
// vertex and the face's direction) instead of once per texel, and each texel interpolates its face's four corners.
// Neighbouring faces of one plane share corners, so the light is continuous across them: no tone per block. Three
// dispatches in one encoder: gi_water_reflect writes the texel's own light and, for an off-screen hit, claims its four
// corners in a hash table and lists the texel; gi_water_reflect_light traces the paths of every claimed corner, one
// thread a path; gi_water_reflect_resolve adds each listed texel's interpolated corner light. A corner's light depends
// only on its key (its paths are seeded by the corner's world position and direction), so the frame does not depend on
// which thread claimed which slot. A texel whose corners do not fit keeps P1's sky term.
//
// Output, RGBA16F, two trace grids stacked (mc_gipixel_water_reflection, bound to the water shader at fragment texture 28).
// Rows 0 to h-1, the mirror:
//   a < 0  the view ray meets an exposed still-water top in front of the opaque scene. a is that surface's height
//          relative to the eye (camera-relative surface y minus the eye's y), which the water fragment compares with its
//          own to accept the texel. Then:
//            rgb >= 0        the mirrored ray hit terrain: its radiance, linear, before exposure and before the Fresnel
//                            (the units of the water shader's refl)
//            rgb = (-1,0,0)  the mirrored ray left through the top of the traced volume: the sky, which the water
//                            shader keeps drawing itself
//            rgb = (-2,0,0)  it left through a side or the bottom, or hit something this pass cannot shade: defer to
//                            the screen-space reflection
//   a = 0  no water surface on this texel's view ray (rgb 0).
// Rows h to 2h-1, for a terrain hit only (else 0): r the traced share against the screen-space reflection, which falls
// from 1 to 0 over the last 3 blocks before the traced volume's side (beyond it rays defer); g the hit's share of the
// way from the eye, t / (eye distance + t) for a mirrored ray of length t, which the water shader needs to shift its
// lookup by the ripples (the image of a point t beyond the surface moves with the ripple's slope times t).
constant float GI_REFLECT_SKY = -1, GI_REFLECT_DEFER = -2;
// Per frame, from mcgipixel.m (GiWaterReflectFrame there).
struct GiReflectFrame {
	float4x4 viewProj; // the jittered camera-relative view-projection the composed frame was drawn with
	// paths: direct-light and diffuse paths per corner of the cache; 0 keeps P1's sky term instead. onScreen: hits the eye
	// sees read the composed frame. The game uses 8 and 1; the fixture sets 0 and 0 to compare against P1. corners: the
	// hash table's slots (a power of two), pending: the most texels listed for the resolve.
	uint paths, onScreen, corners, pending;
	// The player's model (ShadePlayerGeometry): bit 0 draws its hits flat magenta at full strength (a placement check),
	// bit 1 lights them with block light as well (where the corner cache does not), bits 8-15 the strength look in percent.
	uint player;
	// The glass mirror only: 1 while the author's sky pass follows it this frame (ptgi_glass_sky.metal), so a mirrored ray
	// that leaves the traced volume leaves its transmission and a negative distance for that pass instead of the GI sky.
	uint glassSky;
	// A test aid (mc_gipixel_glass_sample; 0 in the game): the water and glass mirrors' rays leave from this point of their
	// texel (-.5 to .5 each way from the centre), so a fixture can average many per texel into an antialiased reference.
	float2 sample;
};
// A listed off-screen hit: its position in the hit block and its face (0..5: -X +X -Y +Y -Z +Z) in hit.w, the factor its
// corner light is multiplied by (albedo times the transmission along the mirrored ray), the texel, and the block (7 bits
// an axis in block.x).
struct GiReflectPending {
	float4 hit;
	float4 weight;
	uint2 texel;
	uint2 block;
};
// Corner k (0..3) of a face of a block: its vertex and the bilinear weight of a point at local (block-relative) position.
static uint giReflectCorner(uint3 block, uint face, float3 local, uint k, thread float &weight) {
	uint axis = face >> 1, a0 = axis == 0 ? 1 : 0, a1 = axis == 2 ? 1 : 2;
	uint3 v = block;
	v[axis] += face & 1u;
	uint du = k & 1u, dv = k >> 1;
	v[a0] += du;
	v[a1] += dv;
	float u = saturate(local[a0]), w = saturate(local[a1]);
	weight = (du ? u : 1 - u) * (dv ? w : 1 - w);
	return 1u + (v.x | (v.y << 7) | (v.z << 14) | (face << 21)); // vertices 0..127 per axis: grids up to 96
}
// The slot holding key, or ~0u when it is not there. Linear probing over 32 slots from the key's hash.
constant uint GI_REFLECT_PROBES = 32;
static uint giReflectFind(device const uint *keys, uint key, uint mask) {
	uint slot = giHash(key) & mask;
	for (uint i = 0; i < GI_REFLECT_PROBES; i++, slot = (slot + 1) & mask) {
		uint held = keys[slot];
		if (held == key) return slot;
		if (!held) return ~0u;
	}
	return ~0u;
}
static bool giReflectClaim(device atomic_uint *keys, uint key, uint mask) {
	uint slot = giHash(key) & mask;
	for (uint i = 0; i < GI_REFLECT_PROBES;) {
		uint expected = 0;
		if (atomic_compare_exchange_weak_explicit(&keys[slot], &expected, key, memory_order_relaxed, memory_order_relaxed) ||
		    expected == key)
			return true;
		if (expected == 0) continue; // a spurious failure (the weak exchange may fail on an empty slot): try it again
		i++;
		slot = (slot + 1) & mask;
	}
	return false;
}
struct GiReflectSurface {
	float3 position; // grid-local
	float3 normal;
	float distance; // from the eye along the view ray
};
// A ray that enters water below its surface, at distance entry, coming from blocks whose cells hold no liquid of their own:
// waterlogged plants (seagrass, kelp), whose cells keep only the plant although the raster draws water over them. The ray
// crossed their water surface before it entered: through the top of full water (water above it) at the height of the
// still water beside the plants (or 7/8) one block up, through a side at the height of the water entered.
static bool giReflectPlantTop(float3 eye, float3 dir, float inverseY, float entry, int3 entered, float height, GiGrid cells,
                              uint side, thread GiReflectSurface &found) {
	float3 at = fma(dir, float3(entry), eye);
	int layer = entered.y;
	if (dir.y < 0 && abs(at.y - float(entered.y + 1)) < 1e-3) {
		layer = entered.y + 1;
		height = .875;
	}
	if (height >= 1 || layer >= int(side)) return false;
	float t = (float(layer) + height - eye.y) * inverseY;
	float3 crossing = fma(dir, float3(t), eye);
	int3 plant = int3(int(floor(crossing.x)), layer, int(floor(crossing.z)));
	if (t < 0 || t > entry + 1e-4 || any(plant < 0) || any(plant >= int(side))) return false;
	device const GiCell &c = cells[giIndex(uint3(plant), side)];
	if (c.sky.z > 0 || c.emission.w < 0 || c.albedo.w == 1) return false;
	if (layer != entered.y) {
		// The plants' surface: the still water beside the plant the ray came down through.
		for (uint k = 0; k < 4; k++) {
			int3 beside = plant + int3(k == 0 ? -1 : k == 1 ? 1 : 0, 0, k == 2 ? -1 : k == 3 ? 1 : 0);
			if (all(beside >= 0) && all(beside < int(side))) {
				device const GiCell &w = cells[giIndex(uint3(beside), side)];
				if (w.sky.z == 2 && w.sky.w < 1 && w.sky.w != height) {
					t = (float(layer) + w.sky.w - eye.y) * inverseY;
					crossing = fma(dir, float3(t), eye);
					break;
				}
			}
		}
		if (t < 0 || t > entry + 1e-4) return false;
	}
	found.position = crossing;
	found.normal = float3(0, 1, 0);
	found.distance = t;
	return true;
}
// The view ray crosses an exposed liquid top inside the opaque depth. Uniform absorber bricks are full media (water
// with water above, or glass) and hold no exposed top; a ray that enters water any other way sees no mirror.
static bool giReflectSurface(float3 eye, float3 dir, float limit, GiGrid cells, uint side, constant GiAbsorbers &a,
                             thread GiReflectSurface &found) {
	if (!a.maximum.w || dir.y >= 0) return false;
	float start = 0, stop = limit;
	float3 inverse;
	for (uint axis = 0; axis < 3; axis++) {
		if (abs(dir[axis]) < 1e-8) {
			if (eye[axis] < a.minimum[axis] || eye[axis] >= a.maximum[axis]) return false;
			inverse[axis] = 0;
		} else {
			inverse[axis] = 1 / dir[axis];
			float t0 = (float(a.minimum[axis]) - eye[axis]) * inverse[axis];
			float t1 = (float(a.maximum[axis]) - eye[axis]) * inverse[axis];
			start = max(start, min(t0, t1));
			stop = min(stop, max(t0, t1));
		}
	}
	if (start >= stop) return false;
	int3 cell = clamp(int3(floor(fma(dir, float3(start), eye))), a.minimum.xyz, a.maximum.xyz - 1);
	uint shift = side > 64 ? 3u : 2u;
	int brickSize = 1 << shift;
	for (uint i = 0; i < 3 * side + 3; i++) {
		uint brick = giIndex(uint3(cell) >> shift, side >> shift);
		uint bit = 1u << (brick & 31u);
		bool populated = (a.bricks[brick >> 5] & bit) != 0;
		bool individual = populated && (a.uniformBricks[brick >> 5] & bit) == 0;
		int3 low = individual ? cell : (cell & ~(brickSize - 1)), high = low + (individual ? 1 : brickSize);
		int3 boundary = select(low, high, dir > 0);
		float3 exits = select(float3(INFINITY), (float3(boundary) - eye) * inverse, inverse != 0);
		float next = min(stop, min(exits.x, min(exits.y, exits.z)));
		if (populated) {
			device const GiCell &c = cells[giIndex(uint3(cell), side)];
			if (!individual) {
				if (c.sky.z == 2) // under a full-water brick, unless a waterlogged plant tops it
					return giReflectPlantTop(eye, dir, inverse.y, start, cell, 1, cells, side, found);
			} else {
				// Still water stores its fluid height in sky.w, a waterlogged partial a negative one in emission.w and a
				// waterlogged pane its liquid in faces[0].
				float height = c.sky.z == 2 ? c.sky.w
				             : c.sky.z == 3 ? max(c.faces[0].w, 0.0)
				             : c.sky.z == 0 && c.emission.w < 0 ? -c.emission.w : 0;
				if (height > 0) {
					float surface = float(cell.y) + height;
					if (height < 1) {
						float t = (surface - eye.y) * inverse.y;
						if (t >= start && t <= next) {
							found.position = fma(dir, float3(t), eye);
							found.normal = float3(0, 1, 0);
							found.distance = t;
							return true;
						}
					}
					if (fma(dir.y, .5 * (start + next), eye.y) < surface) // inside the liquid, unless a waterlogged plant tops it
						return giReflectPlantTop(eye, dir, inverse.y, start, cell, height, cells, side, found);
				}
			}
		}
		if (next >= stop) break;
		cell = int3(floor(fma(dir, float3(next), eye)));
		cell = select(cell, select(low - 1, high, dir > 0), exits <= next);
		if (any(cell < a.minimum.xyz) || any(cell >= a.maximum.xyz)) break;
		start = next;
	}
	return false;
}
// What a mirrored ray sees through stained glass, as the author draws that glass (mc_gipixel_glass_blend, ShadeGiMaterials
// .glassBlend; bound at buffer 26 in both mirror kernels): word 0 the number of block state ids covered, then a word per id,
// bits 0-23 the linear RGB factor a ray keeps where it enters a run of that glass (x 255) and bit 24 set for glass. His
// translucent pass blends each glass face over what lies behind it by its texture's alpha, src x a + dst x (1 - a), and
// only the face a ray enters is drawn (the far face of a box faces away, faces between blocks of one glass are culled), so
// per entered pane bar or run of blocks the scene behind keeps the texture's mean of (1 - a) + a x colour. The absorption the
// diffuse paths use for light through glass (the cells' density, from a saturated reading of the same texture) made the
// mirror's view through blue glass almost pure blue (sky at .015, .039, 1.0) where his drawn glass keeps 36% of the scene
// untinted.
typedef device const uint *GiGlassBlend;
static bool giGlassBlendFactor(GiGlassBlend blend, float id, thread float3 &factor) {
	if (!(id >= 0 && id < float(blend[0]))) return false;
	uint word = blend[1 + uint(id)];
	if (!(word >> 24)) return false;
	factor = float3(word & 255u, (word >> 8) & 255u, (word >> 16) & 255u) / 255.0;
	return true;
}
// giMarch (ptgi.metal) for a mirrored ray: water and other media absorb as there, and a stained glass block or pane bar the
// ray enters multiplies by its glass's factor (above) once per run instead of absorbing along the path; glass the table
// does not cover absorbs as before. With no table (word 0 zero) the absorption alone, as giTransmission.
static float3 giMirrorThrough(float3 origin, float3 dir, float distance, GiGrid cells, uint side, constant GiAbsorbers &a,
                              GiGlassBlend blend) {
	if (!blend[0] || !a.minimum.w) return giTransmission(origin, dir, distance, cells, side, a);
	float start=0, stop=distance;
	float3 inverse;
	for (uint axis=0; axis<3; axis++) {
		if (abs(dir[axis]) < 1e-8) {
			if (origin[axis] < a.minimum[axis] || origin[axis] >= a.maximum[axis]) return 1;
			inverse[axis]=0;
		} else {
			inverse[axis]=1/dir[axis];
			float t0=(float(a.minimum[axis])-origin[axis])*inverse[axis];
			float t1=(float(a.maximum[axis])-origin[axis])*inverse[axis];
			start=max(start,min(t0,t1)); stop=min(stop,max(t0,t1));
		}
	}
	if (start>=stop) return 1;
	int3 cell=clamp(int3(floor(fma(dir,float3(start),origin))),a.minimum.xyz,a.maximum.xyz-1);
	uint shift = side > 64 ? 3u : 2u;
	int brickSize = 1 << shift;
	float3 density=0, kept=1;
	float run = -1; // the glass state id the ray is inside (-1 none)
	for (uint i=0; i<3*side+3; i++) {
		uint brick = giIndex(uint3(cell) >> shift, side >> shift);
		uint bit = 1u << (brick & 31u);
		bool populated = (a.bricks[brick >> 5] & bit) != 0;
		bool individual = populated && (a.uniformBricks[brick >> 5] & bit) == 0;
		int3 low = individual ? cell : (cell & ~(brickSize - 1)), high = low + (individual ? 1 : brickSize);
		int3 boundary=select(low,high,dir>0);
		float3 exits=select(float3(INFINITY),(float3(boundary)-origin)*inverse,inverse!=0);
		float next=min(stop,min(exits.x,min(exits.y,exits.z)));
		float inside = -1;
		if (populated) {
			device const GiCell &c=cells[giIndex(uint3(cell),side)];
			float3 factor;
			bool glass = (c.sky.z == 1 || c.sky.z == 3) && giGlassBlendFactor(blend, c.sky.y, factor);
			if (c.sky.z == 3) {
				float3 depth = giPaneOpticalDepth(c,origin,inverse,cell,float2(start,next));
				if (glass) {
					// the bar's chord, as giPaneOpticalDepth clips it: its absorption gives way to the factor (a waterlogged
					// pane's liquid around it still absorbs)
					uint arms = uint(c.sky.w);
					float2 range = float2(start,next), center = float2(cell.xz) + 7.0/16.0, end = center + 2.0/16.0;
					float2 x = giClipSlab(range,origin.z,inverse.z,center.y,end.y);
					x = giClipSlab(x,origin.x,inverse.x,(arms & 1u) ? float(cell.x) : center.x,(arms & 2u) ? float(cell.x+1) : end.x);
					float2 z = giClipSlab(range,origin.x,inverse.x,center.x,end.x);
					z = giClipSlab(z,origin.z,inverse.z,(arms & 4u) ? float(cell.z) : center.y,(arms & 8u) ? float(cell.z+1) : end.y);
					float chord = giPaneDistance(range,x,z);
					density += depth - c.albedo.rgb * chord;
					if (chord > 0) {
						inside = c.sky.y;
						if (run != inside) kept *= factor;
					}
				} else
					density += depth;
			} else if (c.sky.z == 1 && glass) {
				inside = c.sky.y;
				if (run != inside) kept *= factor;
			} else if (c.sky.z > 0) {
				float lo = start, hi = next;
				if (c.sky.z > 1 && c.sky.w < 1) {
					float surface = float(cell.y) + c.sky.w;
					if (inverse.y == 0) {
						if (origin.y >= surface) hi = lo;
					} else {
						float crossing = (surface - origin.y) * inverse.y;
						if (dir.y > 0) hi = min(hi, crossing);
						else lo = max(lo, crossing);
					}
				}
				density += c.albedo.rgb * max(0.0, hi-lo);
			} else if (c.emission.w < 0) {
				float2 wet = giClipSlab(float2(start,next),origin.y,inverse.y,float(cell.y),float(cell.y)-c.emission.w);
				density -= c.emission.rgb * giIntervalLength(wet);
			}
		}
		run = inside;
		if (next>=stop) break;
		cell=int3(floor(fma(dir,float3(next),origin)));
		cell=select(cell,select(low-1,high,dir>0),exits<=next);
		if (any(cell<a.minimum.xyz) || any(cell>=a.maximum.xyz)) break;
		start=next;
	}
	return exp2(-density) * kept;
}
// How a mirrored ray ended: kind 0 hit, 1 sky (left through the volume's top), 2 defer (left through a side or the
// bottom: no terrain beyond the near grid here).
struct GiReflectRay {
	uint kind;
	intersection_result<triangle_data, instancing> hit;
};
static GiReflectRay giReflectTrace(float3 origin, float3 direction, GiAcceleration scene,
                                   intersection_function_table<triangle_data, instancing> alpha, uint side) {
	float3 toBoundary = select(origin, float(side) - origin, direction >= 0.0);
	float3 exits = max(toBoundary, 0.0) / max(abs(direction), 1e-7);
	float exit = min(exits.x, min(exits.y, exits.z));
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	GiReflectRay result;
	result.hit = trace.intersect(ray(origin, direction, .001, min(exit + .01, float(side) * 1.75)), scene, alpha);
	if (result.hit.type != intersection_type::none)
		result.kind = 0;
	else
		result.kind = direction.y > 0 && exits.y <= min(exits.x, exits.z) ? 1 : 2;
	return result;
}
// A hit's own light: emission and sun with one shadow ray (radiance), and P1's sky term (ambient): the sky's light by
// the skylight of the air beside the hit. Textured cube faces fade to their average once the ray's footprint passes
// about one texel (the scene has no mip levels). Also returns what the corner cache needs: albedo, block and face.
struct GiReflectHit {
	float3 radiance, ambient, albedo, local;
	float3 normal; // facing the mirrored ray (the light cache's place for the hit, ptgi_cache.metal)
	uint3 block;
	uint face;
};
static bool giReflectShade(thread const GiReflectRay &traced, float3 origin, float3 direction, float footprint,
                           device const ushort *faces, GiGrid cells, uint side, constant GiPixelParams &p,
                           device const GiGeometry *geometry, device const GiDetail *details, device const uint *texels,
                           thread const GiLightSampler &sampler, GiAcceleration scene,
                           intersection_function_table<triangle_data, instancing> alpha, constant GiAbsorbers &absorbers,
                           thread GiReflectHit &out, bool refractSun = false) {
	auto hit = traced.hit;
	float3 hitPosition = origin + hit.distance * direction, faceNormal;
	uint model = 0;
	float2 plantUV = 1e10;
	uint index = giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, side, faceNormal, &model,
	                       hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
	device const GiCell &cell = cells[index];
	if (cell.albedo.w <= 0 || (dot(faceNormal, -direction) <= 0 && cell.albedo.w != 3 && !model)) return false;
	float3 normal = dot(faceNormal, -direction) <= 0 ? -faceNormal : faceNormal;
	uint3 block = uint3(index % side, (index / side) % side, index / (side * side));
	float3 local = hitPosition - float3(block);
	float3 albedo = giTexturedMaterial(cell, faceNormal, local, details, texels, nullptr, model, plantUV);
	float fade = saturate(footprint * 16 - 1);
	if (fade > 0) albedo = mix(albedo, giMaterial(cell, faceNormal), fade);
	float3 radiance = giMirrorEmission(cell, local, faceNormal, albedo, sampler);
	float3 sampleOrigin = hitPosition + .003 * normal;
	// The refracted view (ptgi_water_refraction.metal) passes refractSun: under still water the sun arrives refracted,
	// tested to the surface and from there through the air, as in the diffuse trace with GI_REFRACT_LIGHT.
	float3 sunDirection = p.lightDir.xyz, sunOrigin = sampleOrigin;
	float sunFactor = 1, sunWater = 0;
	if (refractSun && p.lightDir.y > 0) {
		GiRefractedSun refracted = giRefractedSun(p.lightDir.xyz, giMediumIndex(GI_SURFACE_WATER));
		sunWater = giWaterSurfaceExit(sampleOrigin, refracted.direction, cells, side);
		if (sunWater > 0) {
			sunDirection = refracted.direction;
			sunFactor = refracted.factor;
			sunOrigin = sampleOrigin + refracted.direction * sunWater;
		}
	}
	float cosine = max(0.0, dot(normal, sunDirection));
	if (cosine > 0 && any(p.sun.rgb > 0)) {
		GiIntersector shadow;
		shadow.assume_geometry_type(geometry_type::triangle);
		shadow.accept_any_intersection(true);
		float range = float(side) * 1.75;
		bool under = sunWater > 0 && shadow.intersect(ray(sampleOrigin, sunDirection, .001, sunWater), scene, alpha).type != intersection_type::none;
		if (!under && shadow.intersect(ray(sunOrigin, p.lightDir.xyz, .001, range), scene, alpha).type == intersection_type::none)
			radiance += albedo * p.sun.rgb * cosine * giExteriorVisibility(sunOrigin, p.lightDir.xyz, cells, side) *
			            giTransmission(sunOrigin, p.lightDir.xyz, range, cells, side, absorbers) *
			            (sunWater > 0 ? sunFactor * giTransmission(sampleOrigin, sunDirection, sunWater, cells, side, absorbers) : 1.0);
	}
	// p.sky is upward diffuse irradiance / pi: an open upward face reflects albedo * sky, a wall half of it.
	float3 ambient = 0;
	if (any(p.sky.rgb > 0)) {
		uint3 air = uint3(clamp(int3(block) + int3(round(normal)), int3(0), int3(side - 1)));
		float open = cells[giIndex(air, side)].sky.x;
		open = open < 0 ? float((uint(-open) - 1u) & 1u) : saturate(open);
		ambient = albedo * p.sky.rgb * (open * (.5 + .5 * normal.y));
	}
	// The face the corner cache files the hit under: the axis the normal leans along most (models and plants included).
	float3 n = abs(normal);
	uint axis = n.x >= n.y && n.x >= n.z ? 0 : n.y >= n.z ? 1 : 2;
	out.radiance = radiance;
	out.ambient = ambient;
	out.albedo = albedo;
	out.local = local;
	out.normal = normal;
	out.block = block;
	out.face = 2 * axis + (normal[axis] > 0);
	return true;
}
// Block light and indirect light at a corner of the cache, one path of it, as the diffuse trace gathers them at a
// primary surface: one direct-light sample and one diffuse path (sky, bounced sun and emitters along it). The seed
// belongs to the corner's world vertex and direction, so the estimate holds still with the view and the grid's scroll.
static float3 giReflectCornerPath(uint key, uint path, device const ushort *faces, GiGrid cells, uint side,
                                  constant GiPixelParams &p, device const GiGeometry *geometry, device const GiDetail *details,
                                  device const uint *texels, thread const GiLightSampler &sampler, GiAcceleration scene,
                                  intersection_function_table<triangle_data, instancing> alpha, constant GiAbsorbers &absorbers,
                                  int4 worldOrigin) {
	uint bits = key - 1u, face = bits >> 21;
	uint3 corner = uint3(bits & 127u, (bits >> 7) & 127u, (bits >> 14) & 127u);
	float3 normal = 0;
	normal[face >> 1] = (face & 1u) ? 1 : -1;
	float3 sampleOrigin = float3(corner) + .02 * normal;
	// A corner where the face meets a wall would start paths on that wall's plane: move it a little toward the open blocks
	// in front of the face (decided by the cells alone, so the corner's light still depends only on its key).
	uint axis = face >> 1, a0 = axis == 0 ? 1 : 0, a1 = axis == 2 ? 1 : 2;
	float2 open = 0;
	uint solid = 0;
	for (uint k = 0; k < 4; k++) {
		int3 c = int3(corner);
		c[axis] += (face & 1u) ? 0 : -1;
		c[a0] -= 1 - int(k & 1u);
		c[a1] -= 1 - int(k >> 1);
		bool blocked = any(c < 0) || any(c >= int(side)) || cells[giIndex(uint3(c), side)].albedo.w == 1;
		solid += blocked;
		if (!blocked) open += float2((k & 1u) ? 1 : -1, (k >> 1) ? 1 : -1);
	}
	if (solid > 0 && solid < 4 && any(open != 0)) {
		float2 away = .05 * normalize(open);
		sampleOrigin[a0] += away.x;
		sampleOrigin[a1] += away.y;
	}
	int3 world = worldOrigin.xyz + int3(corner);
	uint seed = giHash(uint(world.x) ^ giHash(uint(world.y) ^ giHash(uint(world.z)))) ^ giHash(face + 0x2c1b3c6du);
	uint rng = giHash(seed ^ giHash(path + 0x51ed27u));
	float3 diffuse = 0;
	if (p.settings.w > .5)
		diffuse += giDirectLights(sampleOrigin, normal, scene, cells, sampler, p, GiPortalGuide{}, rng, absorbers, alpha);
	float3 d;
	float pdf;
	float3 weight = giSampleScatter(sampleOrigin, normal, GiPortalGuide{}, GiScatter{}, giPrimarySample(seed, path), rng, d, pdf);
	if (any(weight > 0))
		diffuse += weight * giPixelIncoming(sampleOrigin, normal, d, scene, faces, cells, sampler, p, geometry, pdf, rng,
		                                    absorbers, alpha, details, texels, GiLocalScene{});
	return max(diffuse, 0.0);
}
// The player's own model (ShadePlayerGeometry, ptgi_player.metal), bound only while a player structure exists
// (GI_REFLECT_PLAYER): its nearest hit before limit, the terrain hit's distance, lit as giReflectShade lights a terrain
// hit. out.radiance is the skin's colour times the sun through one shadow ray; out.ambient P1's sky term (the skylight of
// the cell the hit stands in); block, face and local place the hit in the corner cache as a terrain face would be placed
// (giReflectPlayerQueue), so block light, sky light and bounce come from the same corner paths as for terrain. The face
// is the normal's main axis and the block the one behind the hit, so a face on a block boundary uses the very corners of
// a terrain face there. With the corner cache (frame.paths) and queue, the face's four corners are claimed here and slot
// receives the texel's place in the list (~0u when the cache is off or full). With lights > 0 and no place in the list,
// that many direct-light samples are added instead, seeded by the triangle; a listed hit takes its light from the corners
// and draws none. distance receives the hit's distance along the mirrored ray.
// giReflectModelLight lights and files a model's hit so (the player's, and an entity's in giReflectActor), at position with
// its normal facing the ray and its albedo; seed seeds the direct-light samples.
static void giReflectModelLight(float3 position, float3 normal, float3 albedo, uint seed, GiGrid cells, uint side,
                                constant GiPixelParams &p, GiAcceleration scene,
                                intersection_function_table<triangle_data, instancing> alpha, constant GiAbsorbers &absorbers,
                                thread const GiLightSampler &sampler, uint lights, bool queue, device atomic_uint *corners,
                                device atomic_uint *pendingCount, constant GiReflectFrame &frame, thread GiReflectHit &out,
                                thread uint &slot) {
	float3 sampleOrigin = position + .003 * normal;
	float3 magnitude = abs(normal);
	uint axis = magnitude.x >= max(magnitude.y, magnitude.z) ? 0 : magnitude.y >= magnitude.z ? 1 : 2;
	float3 major = 0;
	major[axis] = normal[axis] > 0 ? 1 : -1;
	out.face = 2 * axis + (normal[axis] > 0 ? 1u : 0u);
	out.block = uint3(clamp(int3(floor(position - .01 * major)), int3(0), int3(side - 1)));
	out.local = position - float3(out.block);
	out.albedo = albedo;
	out.normal = normal;
	out.ambient = 0;
	slot = ~0u;
	if (queue && frame.paths) {
		bool claimed = true;
		for (uint k = 0; k < 4 && claimed; k++) {
			float unused;
			claimed = giReflectClaim(corners, giReflectCorner(out.block, out.face, out.local, k, unused), frame.corners - 1);
		}
		if (claimed) slot = atomic_fetch_add_explicit(pendingCount, 1, memory_order_relaxed);
	}
	float3 radiance = 0;
	float cosine = max(0.0, dot(normal, p.lightDir.xyz));
	if (cosine > 0 && any(p.sun.rgb > 0)) {
		GiIntersector shadow;
		shadow.assume_geometry_type(geometry_type::triangle);
		shadow.accept_any_intersection(true);
		float range = float(side) * 1.75;
		if (shadow.intersect(ray(sampleOrigin, p.lightDir.xyz, .001, range), scene, alpha).type == intersection_type::none)
			radiance += albedo * p.sun.rgb * cosine * giExteriorVisibility(sampleOrigin, p.lightDir.xyz, cells, side) *
			            giTransmission(sampleOrigin, p.lightDir.xyz, range, cells, side, absorbers);
	}
	if (any(p.sky.rgb > 0)) {
		uint3 air = uint3(clamp(int3(floor(sampleOrigin)), int3(0), int3(side - 1)));
		float open = cells[giIndex(air, side)].sky.x;
		open = open < 0 ? float((uint(-open) - 1u) & 1u) : saturate(open);
		out.ambient = albedo * p.sky.rgb * (open * (.5 + .5 * normal.y));
	}
	if (lights && p.settings.w > .5 && slot >= frame.pending) {
		uint rng = seed;
		float3 direct = 0;
		for (uint i = 0; i < lights; i++)
			direct += giDirectLights(sampleOrigin, normal, scene, cells, sampler, p, GiPortalGuide{}, rng, absorbers, alpha);
		out.ambient += albedo * max(direct, 0.0) / float(lights); // (only where the corner cache does not light the hit)
	}
	out.radiance = radiance;
}
static bool giReflectPlayer(float3 origin, float3 direction, float limit, primitive_acceleration_structure player,
                            device const GiActorArgs &args, GiGrid cells, uint side, constant GiPixelParams &p,
                            GiAcceleration scene, intersection_function_table<triangle_data, instancing> alpha,
                            constant GiAbsorbers &absorbers, thread const GiLightSampler &sampler, uint lights, bool queue,
                            device atomic_uint *corners, device atomic_uint *pendingCount, constant GiReflectFrame &frame,
                            thread GiReflectHit &out, thread float &distance, thread uint &slot) {
	GiPlayerHit hit = giPlayerIntersect(origin, direction, .001, limit, player, args);
	if (!hit.hit) return false;
	float3 normal, albedo;
	giPlayerSurface(args, hit, direction, normal, albedo);
	distance = hit.distance;
	giReflectModelLight(origin + hit.distance * direction, normal, albedo,
	                    giHash(hit.geometry * 0x9e3779b9u ^ giHash(hit.primitive + 0x51ed27u)), cells, side, p, scene, alpha,
	                    absorbers, sampler, lights, queue, corners, pendingCount, frame, out, slot);
	return true;
}
// The player hit's light as a terrain hit gets it: listed in slot (giReflectPlayer claimed its corners), the resolve pass
// adds the corners' block light, sky light and bounce, times the skin; without the cache, or when it is full, P1's sky
// term (and the direct-light samples). Returns the radiance to write now, times transmission.
static float3 giReflectPlayerQueue(thread const GiReflectHit &at, float3 transmission, uint2 xy, uint slot,
                                   device GiReflectPending *pending, constant GiReflectFrame &frame) {
	if (slot < frame.pending) {
		pending[slot] = GiReflectPending{float4(at.local, as_type<float>(at.face)), float4(at.albedo * transmission, 0), xy,
		                                 uint2(at.block.x | (at.block.y << 7) | (at.block.z << 14), 0)};
		return at.radiance * transmission;
	}
	return (at.radiance + at.ambient) * transmission;
}
// A raster position moved by TAA's sub-pixel jitter (ShadeTaa.jitter shifts the projection's NDC by -projection[2].xy), so
// that giUnproject with the jittered matrices gives the ray through the unjittered position: a held camera traces the same
// mirror on the same texel centres every frame, where the jittered rays moved its reflections by a fraction of a texel (up
// to 4 world pixels at glassScale 2) from frame to frame, with no history to average them. Both mirrors (water and glass)
// take their view rays through it; the on-screen lookup of a hit (frame.viewProj) and the blend with the raster pixel keep
// the jittered matrices.
static float2 giReflectSteady(float2 pixel, constant GiPixelParams &p) {
	return pixel - float2(p.projection[2][0], p.projection[2][1]) * .5 * p.screen.xy;
}
// The planar mirrors' history (mcopt.shade.ptgi.test.reflections.history; giMirrorHistoryEncode in mcgipixel.m). A
// smooth mirror's ray is deterministic, so a held view shows the same mirror every frame, but in motion every texel
// samples a slightly different point of the reflected scene, and a reflection traced at the trace grid (or half of it)
// shows its textures, edges and the corner cache's light pattern crawling from frame to frame. Each texel averages its own
// frames along the reflected point's true path instead: the hit seen through the mirror (its virtual point, the view ray
// continued by the mirrored ray's length) is projected with last frame's unjittered camera, and last frame's history is
// read there from the texels whose hit was the same face within two texel footprints of this one, so a moving mob, a
// changed block or the edge of what the mirror shows starts the texel again rather than smearing it. A held camera
// reprojects every texel onto itself and keeps its value. Function constant 120 (ray flag 7, GI_RAY_MIRROR_HITS) has the
// water and glass kernels write what each texel's mirrored ray hit: xyz the point (grid-local), w 1 + its face (0..5:
// -X +X -Y +Y -Z +Z, toward the ray), 6 more for a block that emits light, for terrain (so a lamp's bright texels and the
// wall beside them never take each other's history, and do not widen each other's range), GI_MIRROR_MODEL for the player's
// model or an entity, which keep no history (they move), 0 for none. Unset, nothing of it is compiled.
constant bool GI_MIRROR_HITS_SET [[function_constant(120)]];
constant bool GI_MIRROR_HITS = is_function_constant_defined(GI_MIRROR_HITS_SET) && GI_MIRROR_HITS_SET;
constant float GI_MIRROR_MODEL = 16;
// A terrain hit's identity (above): the main axis of its normal toward the mirrored ray, as the corner cache files it, and
// whether its block emits.
static float giMirrorHitFace(float3 normal, device const GiCell &cell) {
	float3 n = abs(normal);
	uint axis = n.x >= n.y && n.x >= n.z ? 0 : n.y >= n.z ? 1 : 2;
	return float(1 + 2 * axis + (normal[axis] > 0 ? 1u : 0u) + (any(cell.emission.rgb > 0) ? 6u : 0u));
}
// Per frame, from mcgipixel.m (GiMirrorHistoryFrame there).
struct GiMirrorHistoryFrame {
	float4x4 previous; // last frame's unjittered view-projection, of this frame's camera-relative positions
	float4 shift;      // xyz: added to last frame's grid-local hit points to place them in this frame's grid; w: 1 history valid
	float4 editLow, editHigh; // xyz: the box a publication edited this frame (grid-local, widened), w 1 when there is one
	uint limit;        // the most frames a texel averages
	uint editCap;      // after an edit publication, the most frames of history kept (0: no cap)
	uint unused[2];
};
// A terrain texel's light averaged with its history: current this frame's, eye and view its unjittered view ray (camera-
// relative), surface the distance to the mirror along it, normal the mirror's, hit the texel's hit (above), low and high
// the range of this frame's light over the texels around it that hit the same face (the history is held inside it, so a
// bright edge that the resampling spreads does not bleed past where this frame puts it). Returns the light to show and, in
// a, the frames it now averages (1: started again).
static float4 giMirrorHistory(constant GiPixelParams &p, constant GiMirrorHistoryFrame &h, uint2 xy, float3 current, float3 eye,
                              float3 view, float surface, float3 normal, float4 hit, float3 low, float3 high,
                              texture2d<float, access::read> hitsBefore, texture2d<half, access::read> before) {
	int2 grid = int2(p.screen.zw);
	float path = surface + length(hit.xyz - (eye - p.grid.xyz + view * surface));
	float3 mirrored = reflect(view, normal);
	uint axis = ((uint(hit.w) - 1) % 6) >> 1;
	// Neighbouring texels' hits lie about a footprint apart across the ray, more along a face seen at a slant.
	float footprint = path * 2 / max(p.projection[1][1] * p.screen.w, 1e-6);
	float tolerance = .02 + 2 * footprint / max(abs(mirrored[axis]), .25);
	bool edited = h.editLow.w > 0 && all(hit.xyz >= h.editLow.xyz) && all(hit.xyz <= h.editHigh.xyz);
	float3 sum = 0;
	float weights = 0, counts = 0;
	float4 clip = h.previous * float4(eye + view * path, 1);
	if (h.shift.w > 0 && !edited && clip.w > 1e-6) {
		float2 tp = (clip.xy / clip.w * .5 + .5) * float2(grid) - .5;
		int2 first = int2(floor(tp));
		float2 f = tp - float2(first);
		for (int i = 0; i < 4; i++) {
			int2 offset = int2(i & 1, i >> 1), q = first + offset;
			float weight = (offset.x ? f.x : 1 - f.x) * (offset.y ? f.y : 1 - f.y);
			if (weight <= 0 || any(q < 0) || any(q >= grid)) continue;
			float4 other = hitsBefore.read(uint2(q));
			half4 kept = before.read(uint2(q));
			float3 at = other.xyz + h.shift.xyz;
			if (other.w != hit.w || kept.a < 1 || abs(at[axis] - hit[axis]) > .5 * tolerance || length(at - hit.xyz) > tolerance) continue;
			sum += float3(kept.rgb) * weight;
			counts += float(kept.a) * weight;
			weights += weight;
		}
		// Catmull-Rom over the 4x4 around the point where all sixteen texels saw this surface: a history resampled bilinearly
		// frame after frame blurs (in the fixture's motion, worse than the antialiased reference); the bilinear read where any
		// of them did not.
		if (weights >= .999) {
			float2 w0 = f * (-.5 + f * (1 - .5 * f)), w1 = 1 + f * f * (-2.5 + 1.5 * f), w2 = f * (.5 + f * (2 - 1.5 * f)),
			       w3 = f * f * (-.5 + .5 * f);
			float wx[4] = {w0.x, w1.x, w2.x, w3.x}, wy[4] = {w0.y, w1.y, w2.y, w3.y};
			float3 cubic = 0;
			bool all = true;
			for (int j = 0; j < 16 && all; j++) {
				int2 q = first + int2(j & 3, j >> 2) - 1;
				if (any(q < 0) || any(q >= grid)) {
					all = false;
					break;
				}
				float4 other = hitsBefore.read(uint2(q));
				half4 kept = before.read(uint2(q));
				float3 at = other.xyz + h.shift.xyz;
				all = other.w == hit.w && kept.a >= 1 && abs(at[axis] - hit[axis]) <= .5 * tolerance && length(at - hit.xyz) <= 2 * tolerance;
				cubic += float3(kept.rgb) * (wx[j & 3] * wy[j >> 2]);
			}
			if (all) sum = max(cubic, 0.0) * weights;
		}
	}
	float count = 1;
	float3 color = current;
	if (weights >= .5) {
		float prior = counts / weights;
		if (h.editCap > 0) prior = min(prior, float(h.editCap));
		count = min(prior + 1, float(max(h.limit, 1u)));
		float3 kept = sum / weights;
		kept = clamp(kept, low, high);
		color = mix(kept, color, 1 / count);
	}
	return float4(clamp(color, 0.0, 60000.0), count);
}
// The range of this frame's light over the 3x3 texels around xy whose hit is the same face (identity w) as this one's.
static void giMirrorRange(texture2d<half, access::read> light, texture2d<float, access::read> hits, uint2 xy, float identity,
                          thread float3 &low, thread float3 &high) {
	int2 grid = int2(hits.get_width(), hits.get_height());
	low = INFINITY;
	high = -INFINITY;
	for (int dy = -1; dy <= 1; dy++)
		for (int dx = -1; dx <= 1; dx++) {
			int2 q = int2(xy) + int2(dx, dy);
			if (any(q < 0) || any(q >= grid) || hits.read(uint2(q)).w != identity) continue;
			float3 c = float3(light.read(uint2(q)).rgb);
			low = min(low, c);
			high = max(high, c);
		}
}
// Both mirrors' history, second pass: the averaged light into the mirror's texture where the first pass kept some (a >= 1),
// its a (the glass face distance, the water height) as it was.
kernel void gi_mirror_history_apply(texture2d<half, access::read_write> target [[texture(0)]],
                                    texture2d<half, access::read> kept [[texture(9)]], uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(kept.get_width(), kept.get_height()))) return;
	half4 k = kept.read(xy);
	if (k.a < 1) return;
	target.write(half4(k.rgb, target.read(xy).a), xy);
}
// A hit the eye sees as well: the composed frame's radiance there (before exposure), read from the four raster pixels
// around its projection that show the same plane near the same point. Needs half the bilinear weight; false sends the
// hit to giReflectShade. hit is camera-relative, normal faces the mirrored ray.
static bool giReflectOnScreen(float3 hit, float3 normal, float3 eye, constant GiReflectFrame &frame, constant GiPixelParams &p,
                              constant float *gpu, depth2d<float, access::read> depth,
                              texture2d<half, access::read> composed, thread float3 &radiance) {
	float3 toEye = eye - hit;
	float range = length(toEye);
	// Seen nearly edge-on the pixel mixes in what lies beside the face.
	if (dot(normal, toEye) <= .08 * range) return false;
	float4 clip = frame.viewProj * float4(hit, 1);
	if (clip.w <= 1e-6) return false;
	float2 pixel = (clip.xy / clip.w * .5 + .5) * p.screen.xy - .5;
	int2 first = int2(floor(pixel));
	float2 f = pixel - float2(first);
	// The plane must agree to a little more than half-float depth over the distance; the point to about two pixels.
	float plane = .02 + .002 * range, reach = .1 + 4 * range / max(p.projection[1][1] * p.screen.y, 1e-6);
	float3 sum = 0;
	float weights = 0;
	for (int i = 0; i < 4; i++) {
		int2 offset = int2(i & 1, i >> 1), at = first + offset;
		float weight = (offset.x ? f.x : 1 - f.x) * (offset.y ? f.y : 1 - f.y);
		if (weight <= 0 || any(at < 0) || any(at >= int2(p.screen.xy))) continue;
		float z = depth.read(uint2(at));
		if (z <= 0) continue;
		float3 seen = giUnproject(float2(at) + .5, z, p) - hit;
		if (abs(dot(seen, normal)) > plane || length(seen) > reach) continue;
		float3 color = float3(composed.read(uint2(at)).rgb);
		if (!all(isfinite(color))) continue;
		sum += color * weight;
		weights += weight;
	}
	if (weights < .5) return false;
	radiance = sum / (weights * max(gpu[44], 1e-6));
	return true;
}
// The entities GI traces (mcopt.shade.ptgi.test.reflections.mobs: "Mobs and items", ShadeEntityGeometry), bound while the
// switch is on and the frame recorded some besides the player's own model (GI_RAY_REFLECT_ACTORS in mcgipixel.m): the leaf
// of their skinned triangles alone at 27 (camera-relative, as the player's structure), its GiActorArgs at 28 and the box
// around them at 29. Off, the mirrors compile without any of this.
constant bool GI_REFLECT_ACTORS [[function_constant(73)]];
// The nearest entity hit before limit, as giPlayerIntersect finds the player's, leaving out the player's own draws (the
// arguments' info.z and info.w: the first and the count, recorded there under playerInLight), which the player structure
// shows, and points outside the traced volume, as the entity cutout function does. bounds (at 29): the box around those
// entities' vertices in the traced volume (giActorsBounds in mcgientities.m); a ray that misses it starts no query, so
// mobs away from the water cost the mirror a box test per texel.
static GiPlayerHit giReflectActorHit(float3 origin, float3 direction, float limit, primitive_acceleration_structure actors,
                                     device const GiActorArgs &args, constant float4 *bounds) {
	GiPlayerHit result = {};
	if (args.info.y == 0) return result;
	float3 inverse = 1 / select(direction, float3(1e-12), abs(direction) < 1e-12);
	float3 a = (bounds[0].xyz - .01 - origin) * inverse, b = (bounds[1].xyz + .01 - origin) * inverse;
	float3 near = min(a, b), far = max(a, b);
	if (max(max(near.x, near.y), max(near.z, 0.0)) > min(min(far.x, far.y), min(far.z, limit))) return result;
	intersection_params params;
	params.assume_geometry_type(geometry_type::triangle);
	params.force_opacity(forced_opacity::non_opaque);
	intersection_query<triangle_data> query(ray(origin - args.grid.xyz, direction, .001, limit), actors, params);
	while (query.next()) {
		if (query.get_candidate_intersection_type() != intersection_type::triangle) continue;
		uint geometry = query.get_candidate_geometry_id();
		if (geometry - args.info.z < args.info.w) continue; // (the player's own draws)
		float2 bary = query.get_candidate_triangle_barycentric_coord();
		device const GiActorDraw &d = giActorDraws(args)[geometry];
		GiActorTriangle t = giActorTriangle(d, query.get_candidate_primitive_id(), bary);
		float3 local = args.grid.xyz + t.position[0] * (1 - bary.x - bary.y) + t.position[1] * bary.x + t.position[2] * bary.y;
		if (any(local < 0) || any(local >= args.grid.w)) continue;
		if (d.skin.sample(giActorSampler, t.uv, level(0)).a * t.tint.a >= d.cutoff) query.commit_triangle_intersection();
	}
	if (query.get_committed_intersection_type() != intersection_type::triangle) return result;
	result.hit = true;
	result.distance = query.get_committed_distance();
	result.geometry = query.get_committed_geometry_id();
	result.primitive = query.get_committed_primitive_id();
	result.bary = query.get_committed_triangle_barycentric_coord();
	return result;
}
// The player's model wins over an entity hit up to this much nearer: the parts of the player the entity tap records itself
// in third person (armour, held items) lie in both structures at the same place, and are the player's.
constant float GI_REFLECT_PLAYER_FIRST = .02;
// An entity hit's light: the composed frame's where the eye sees the same point (giReflectOnScreen), else as the player's
// model is lit, sun through a shadow ray and the corner cache's light filed under the face behind the hit (block light
// and indirect light as terrain there gets them; P1's sky term where the cache is off or full). The skin's texel at the
// hit, linear and tinted (giPlayerSurface: the GiActorArgs layout is the same). Returns the radiance times transmission.
static float3 giReflectActor(thread const GiPlayerHit &hit, device const GiActorArgs &args, float3 origin, float3 direction,
                             float3 eye, uint2 xy, GiGrid cells, uint side, constant GiPixelParams &p, GiAcceleration scene,
                             intersection_function_table<triangle_data, instancing> alpha, constant GiAbsorbers &absorbers,
                             thread const GiLightSampler &sampler, device atomic_uint *corners, device atomic_uint *pendingCount,
                             device GiReflectPending *pending, constant GiReflectFrame &frame, constant float *gpu,
                             depth2d<float, access::read> depth, texture2d<half, access::read> composed, GiGlassBlend blend) {
	float3 normal, albedo;
	giPlayerSurface(args, hit, direction, normal, albedo);
	float3 position = origin + hit.distance * direction, transmission = giMirrorThrough(origin, direction, hit.distance, cells,
	                                                                                     side, absorbers, blend);
	float3 shaded;
	if (frame.onScreen && giReflectOnScreen(position + p.grid.xyz, normal, eye, frame, p, gpu, depth, composed, shaded))
		return shaded * transmission;
	GiReflectHit at;
	uint slot;
	giReflectModelLight(position, normal, albedo, 0, cells, side, p, scene, alpha, absorbers, sampler, 0, true, corners,
	                    pendingCount, frame, at, slot);
	return giReflectPlayerQueue(at, transmission, xy, slot, pending, frame);
}
#define GI_REFLECT_BINDINGS \
	GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]], \
    device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]], \
    device const GiLight *lights [[buffer(4)]], constant uint4 &lightCounts [[buffer(6)]], \
    device const GiGeometry *geometry [[buffer(8)]], \
    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]], \
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]], \
    device const GiLightBin *bins [[buffer(12)]], device const GiLightReference *references [[buffer(13)]], \
    constant GiAbsorbers &absorbers [[buffer(14)]], constant float *gpu [[buffer(5)]], \
    constant int4 &worldOrigin [[buffer(15)]], constant GiReflectFrame &frame [[buffer(16)]], \
    texture2d<half> skyEnvironment [[texture(22)]]
kernel void gi_water_reflect(
    GI_REFLECT_BINDINGS, device atomic_uint *corners [[buffer(17)]], device GiReflectPending *pending [[buffer(18)]],
    device atomic_uint *pendingCount [[buffer(19)]], depth2d<float, access::read> depth [[texture(2)]],
    texture2d<half, access::read> composed [[texture(1)]],
    primitive_acceleration_structure player [[buffer(23), function_constant(GI_REFLECT_PLAYER)]],
    device const GiActorArgs &playerArgs [[buffer(24), function_constant(GI_REFLECT_PLAYER)]],
    primitive_acceleration_structure actors [[buffer(27), function_constant(GI_REFLECT_ACTORS)]],
    device const GiActorArgs &actorArgs [[buffer(28), function_constant(GI_REFLECT_ACTORS)]],
    constant float4 *actorBounds [[buffer(29), function_constant(GI_REFLECT_ACTORS)]],
    texture2d<half, access::write> reflection [[texture(0)]],
    texture2d<float, access::write> hits [[texture(6), function_constant(GI_MIRROR_HITS)]], GiGlassBlend glassBlend [[buffer(26)]],
    constant GiCacheArgs &cache [[buffer(25), function_constant(GI_CACHE_READ)]],
    uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.zw))) return;
	if (GI_MIRROR_HITS) hits.write(float4(0), xy); // (a hit below writes over it)
	// The texel's centre in world-raster pixels, unprojected without TAA's jitter (giReflectSteady): the water's ripples
	// are the water shader's, which shifts its lookup of this texture by them, so a held camera traces the same mirror.
	float2 pixel = (float2(xy) + .5 + frame.sample) * p.screen.xy / p.screen.zw, steady = giReflectSteady(pixel, p);
	uint2 raster = min(uint2(pixel), uint2(p.screen.xy) - 1);
	float4 e = p.invViewProj[2];
	float3 eye = e.xyz / e.w; // camera-relative, as the water shader's shadeEye
	float3 view = normalize(giUnproject(steady, .5, p) - eye);
	float z = depth.read(raster);
	float limit = z > 0 ? dot(giUnproject(steady, z, p) - eye, view) : INFINITY;
	uint side = uint(p.grid.w);
	GiGrid cells = giGrid(cellStorage);
	GiReflectSurface surface;
	if (!giReflectSurface(eye - p.grid.xyz, view, limit, cells, side, absorbers, surface)) {
		reflection.write(half4(0), xy);
		reflection.write(half4(0), uint2(xy.x, xy.y + uint(p.screen.w)));
		return;
	}
	float height = surface.position.y + p.grid.y - eye.y;
	float3 direction = reflect(view, surface.normal);
	float3 origin = surface.position + .003 * surface.normal;
	GiReflectRay traced = giReflectTrace(origin, direction, scene, alpha, side);
	float reach = traced.kind == 0 ? traced.hit.distance : float(side) * 1.75;
	// An entity nearer than the terrain (giReflectActorHit); the player's model then only up to just behind it.
	GiPlayerHit mob = {};
	if (GI_REFLECT_ACTORS) mob = giReflectActorHit(origin, direction, reach, actors, actorArgs, actorBounds);
	GiReflectHit bodyHit;
	float bodyDistance;
	GiLightSampler bodyLights{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
	                          nullptr, nullptr, nullptr, nullptr, nullptr};
	uint bodySlot;
	if (GI_REFLECT_PLAYER && giReflectPlayer(origin, direction, mob.hit ? min(reach, mob.distance + GI_REFLECT_PLAYER_FIRST) : reach,
	                                         player, playerArgs, cells, side, p, scene, alpha, absorbers, bodyLights,
	                                         (frame.player & 2u) ? 4u : 0u, !(frame.player & 1u), corners, pendingCount, frame,
	                                         bodyHit, bodyDistance, bodySlot)) {
		float3 body = giReflectPlayerQueue(bodyHit, giMirrorThrough(origin, direction, bodyDistance, cells, side, absorbers, glassBlend), xy,
		                                   bodySlot, pending, frame);
		// Placement check: bright enough to show at the water's least reflectance (2%, or the strength look's) at any
		// exposure, and no brighter, so the exposure does not swing with it.
		if (frame.player & 1u) body = float3(1, 0, 1) * (2 / (max(.0204, float((frame.player >> 8) & 255u) * .01) * max(gpu[44], 1e-6)));
		reflection.write(half4(half3(clamp(body, 0.0, 60000.0)), half(min(height, -1.0 / 1024))), xy);
		// The second grid as for a terrain hit: the traced share near the volume's side and the share of the way from the eye.
		float3 at = origin + bodyDistance * direction;
		float edge = min(min(at.x, float(side) - at.x), min(at.z, float(side) - at.z));
		reflection.write(half4(half(saturate(edge / 3)), half(bodyDistance / (surface.distance + bodyDistance)), 0, 0),
		                 uint2(xy.x, xy.y + uint(p.screen.w)));
		if (GI_MIRROR_HITS) hits.write(float4(at, GI_MIRROR_MODEL), xy);
		return;
	}
	if (GI_REFLECT_ACTORS && mob.hit) {
		float3 seen = giReflectActor(mob, actorArgs, origin, direction, eye, xy, cells, side, p, scene, alpha, absorbers, bodyLights,
		                             corners, pendingCount, pending, frame, gpu, depth, composed, glassBlend);
		reflection.write(half4(half3(clamp(seen, 0.0, 60000.0)), half(min(height, -1.0 / 1024))), xy);
		// The second grid as for a terrain hit, as for the player's model.
		float3 at = origin + mob.distance * direction;
		float edge = min(min(at.x, float(side) - at.x), min(at.z, float(side) - at.z));
		reflection.write(half4(half(saturate(edge / 3)), half(mob.distance / (surface.distance + mob.distance)), 0, 0),
		                 uint2(xy.x, xy.y + uint(p.screen.w)));
		if (GI_MIRROR_HITS) hits.write(float4(at, GI_MIRROR_MODEL), xy);
		return;
	}
	float3 radiance = float3(traced.kind == 1 ? GI_REFLECT_SKY : GI_REFLECT_DEFER, 0, 0);
	half4 extra = 0;
	if (traced.kind == 0) {
		float3 hit = origin + traced.hit.distance * direction, faceNormal;
		float edge = min(min(hit.x, float(side) - hit.x), min(hit.z, float(side) - hit.z));
		extra = half4(half(saturate(edge / 3)), half(traced.hit.distance / (surface.distance + traced.hit.distance)), 0, 0);
		uint model = 0;
		float2 plantUV = 1e10;
		uint hitCell = giHitCell(traced.hit.primitive_id, traced.hit.geometry_id, geometry[traced.hit.instance_id], faces, side,
		                         faceNormal, &model, traced.hit.triangle_barycentric_coord, &plantUV, traced.hit.triangle_front_facing);
		float3 shaded;
		bool lit = frame.onScreen && giReflectOnScreen(hit + p.grid.xyz, dot(faceNormal, direction) < 0 ? faceNormal : -faceNormal, eye, frame,
		                             p, gpu, depth, composed, shaded);
		if (!lit) {
			GiLightSampler sampler{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
			                       nullptr, nullptr, nullptr, nullptr, nullptr};
			// One trace texel's cone: its width in blocks where the mirrored ray ends.
			float footprint = (surface.distance + traced.hit.distance) * 2 / max(p.projection[1][1] * p.screen.w, 1e-6);
			GiReflectHit at;
			lit = giReflectShade(traced, origin, direction, footprint, faces, cells, side, p, geometry, details, texels,
			                     sampler, scene, alpha, absorbers, at);
			if (lit) {
				shaded = at.radiance;
				uint slot = ~0u;
				// The light cache (ptgi_cache.metal, function constant 76): where the four nodes around the hit are settled, their
				// light in place of the corner cache's paths (and of P1's sky term); else as before, the nodes listed for the feed.
				float3 cached;
				bool fromCache = GI_CACHE_READ && giCacheGather(cache, float3(at.block) + at.local, at.normal, cached);
				if (fromCache)
					shaded += at.albedo * cached;
				else if (frame.paths) {
					// Claim the four corners, then list the texel: the resolve adds their light.
					bool claimed = true;
					for (uint k = 0; k < 4 && claimed; k++) {
						float unused;
						claimed = giReflectClaim(corners, giReflectCorner(at.block, at.face, at.local, k, unused), frame.corners - 1);
					}
					if (claimed) slot = atomic_fetch_add_explicit(pendingCount, 1, memory_order_relaxed);
				}
				float3 transmission = giMirrorThrough(origin, direction, traced.hit.distance, cells, side, absorbers, glassBlend);
				if (slot < frame.pending)
					pending[slot] = GiReflectPending{float4(at.local, as_type<float>(at.face)), float4(at.albedo * transmission, 0), xy,
					                                 uint2(at.block.x | (at.block.y << 7) | (at.block.z << 14), 0)};
				else if (!fromCache)
					shaded += at.ambient; // P1's sky term where the corner cache is off or full
				shaded *= transmission;
			}
		} else
			shaded *= giMirrorThrough(origin, direction, traced.hit.distance, cells, side, absorbers, glassBlend);
		if (lit) radiance = clamp(shaded, 0.0, 60000.0);
		if (GI_MIRROR_HITS && lit) hits.write(float4(hit, giMirrorHitFace(dot(faceNormal, direction) < 0 ? faceNormal : -faceNormal, cells[hitCell])), xy);
	}
	reflection.write(half4(half3(radiance), half(min(height, -1.0 / 1024))), xy);
	reflection.write(radiance.r >= 0 ? extra : half4(0), uint2(xy.x, xy.y + uint(p.screen.w)));
}
// One thread a path of a claimed corner: frame.paths threads per slot of the table.
kernel void gi_water_reflect_light(GI_REFLECT_BINDINGS, device const uint *corners [[buffer(17)]],
                                   device float4 *cornerPaths [[buffer(20)]], uint id [[thread_position_in_grid]]) {
	uint paths = max(frame.paths, 1u), slot = id / paths;
	if (slot >= frame.corners) return;
	uint key = corners[slot];
	if (!key) return;
	GiLightSampler sampler{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
	                       nullptr, nullptr, nullptr, nullptr, nullptr};
	float3 light = giReflectCornerPath(key, id - slot * paths, faces, giGrid(cellStorage), uint(p.grid.w), p, geometry, details,
	                                   texels, sampler, scene, alpha, absorbers, worldOrigin);
	cornerPaths[id] = float4(light, 1);
}
// Each listed texel adds its four corners' light, averaged over their paths in a fixed order, bilinearly.
kernel void gi_water_reflect_resolve(constant GiReflectFrame &frame [[buffer(16)]], device const uint *corners [[buffer(17)]],
                                     device const GiReflectPending *pending [[buffer(18)]],
                                     device const uint *pendingCount [[buffer(19)]], device const float4 *cornerPaths [[buffer(20)]],
                                     texture2d<half, access::read_write> reflection [[texture(0)]],
                                     uint id [[thread_position_in_grid]]) {
	if (id >= min(pendingCount[0], frame.pending)) return;
	GiReflectPending entry = pending[id];
	uint face = as_type<uint>(entry.hit.w), packed = entry.block.x;
	uint3 block = uint3(packed & 127u, (packed >> 7) & 127u, (packed >> 14) & 127u);
	float3 light = 0;
	for (uint k = 0; k < 4; k++) {
		float weight;
		uint slot = giReflectFind(corners, giReflectCorner(block, face, entry.hit.xyz, k, weight), frame.corners - 1);
		if (slot == ~0u || weight <= 0) continue;
		float3 sum = 0;
		for (uint i = 0; i < frame.paths; i++) sum += cornerPaths[slot * frame.paths + i].rgb;
		light += weight * sum;
	}
	light /= float(frame.paths);
	half4 old = reflection.read(entry.texel);
	float3 radiance = clamp(float3(old.rgb) + entry.weight.rgb * light, 0.0, 60000.0);
	reflection.write(half4(half3(radiance), old.a), entry.texel);
}
// The water mirror's history (giMirrorHistory above), after the corner cache's resolve: terrain hits only (the sky and
// deferred texels keep their marks, the player's model and entities their own light). The mirror's plane is the still
// water's top at the texel's height (a), so the view ray meets it at a / view.y.
kernel void gi_water_history(constant GiPixelParams &p [[buffer(3)]], constant GiMirrorHistoryFrame &h [[buffer(16)]],
                             texture2d<half, access::read> reflection [[texture(0)]],
                             texture2d<float, access::read> hits [[texture(6)]], texture2d<float, access::read> hitsBefore [[texture(7)]],
                             texture2d<half, access::read> before [[texture(8)]], texture2d<half, access::write> after [[texture(9)]],
                             uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= uint2(p.screen.zw))) return;
	half4 current = reflection.read(xy);
	float4 hit = hits.read(xy);
	float2 pixel = (float2(xy) + .5) * p.screen.xy / p.screen.zw;
	float4 e = p.invViewProj[2];
	float3 eye = e.xyz / e.w;
	float3 view = normalize(giUnproject(giReflectSteady(pixel, p), .5, p) - eye);
	if (current.a >= 0 || current.r < 0 || hit.w < 1 || hit.w >= GI_MIRROR_MODEL || view.y >= 0) {
		after.write(half4(0), xy);
		return;
	}
	float3 low, high;
	giMirrorRange(reflection, hits, xy, hit.w, low, high);
	float4 kept = giMirrorHistory(p, h, xy, float3(current.rgb), eye, view, float(current.a) / view.y, float3(0, 1, 0), hit, low,
	                              high, hitsBefore, before);
	after.write(half4(kept), xy);
}
