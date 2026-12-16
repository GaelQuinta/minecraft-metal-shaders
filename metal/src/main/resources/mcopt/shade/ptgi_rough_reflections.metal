// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Blurry reflections on rough labPBR metals, a preview behind mcopt.shade.ptgi.test.roughReflections
// (docs/dev/PTGI_ISOLATION.md), with the specular channel of the compute filter that they need. Every function here is
// specialized with function constant 51 (GI_ROUGH_KERNEL and giRoughPipelines in mcgirough.h) only while the switch is
// on; unspecialized it returns at once, and nothing of it reaches the diffuse trace, the mirror or the diffuse filter.
//
// The terrain shader marks a rough metal with giPackRoughGuide (ptgi_guides.metal) and, as for the mirror, puts the
// Fresnel colour times occlusion and strength in material.rgb, its own environment term in replaced.rgb and the
// normal-mapped shading normal in replaced.a. After the diffuse composition, over the trace grid:
//   gi_rough_trace     one ray per texel at its centre raster pixel, drawn from the visible GGX normals (giConductorSample)
//                      and weighted G2/G1, plus one light sample through the same lobe, the two joined by multiple
//                      importance sampling; the hit is otherwise lit as the mirror pass lights one without history (the
//                      sun, one direct-light sample and one diffuse path). A miss keeps its weight apart: composition gives
//                      that share the raster environment, as the mirror keeps it for a missed ray.
//   gi_rough_temporal  a short spatial pre-blur of the new samples (it keeps their energy and spreads a lone bright path),
//                      a clamp against the history's spread, and a history reprojected through the reflected hit's
//                      virtual point (the surface point pushed along the view ray by the hit distance), moving to the
//                      surface point as the roughness grows. Histories are matched by plane and face, and samples
//                      and histories weighted by how like their roughness is (giRoughLike).
//   gi_rough_spatial   a same-plane Gaussian as wide as the lobe's footprint on screen (capped), narrower as the history
//                      grows.
// Then gi_rough_compose, a full-screen fragment pass, upsamples over same-plane texels and replaces the raster
// environment term: colour += (R F exposure + miss env - env) coverage.
//
// With the built-in materials (mcopt.shade.ptgi.test.materials, function constant 58 on the trace and the composition)
// a terrain receiver without a pack's rough guide but with a built-in surface class that reflects (giRoughBuiltin) is
// traced the same way, with the class's roughness and no normal map. It has no raster environment or sun highlight, so
// the trace adds the sky a missed ray reaches and the sun through the lobe, and the composition lays the reflection over
// the raster colour by the class's Fresnel F: colour (1 - lum F coverage) + R F exposure coverage.
constant bool GI_ROUGH_SET [[function_constant(51)]];
constant bool GI_ROUGH = is_function_constant_defined(GI_ROUGH_SET) && GI_ROUGH_SET;

// Shared with mcgirough.h.
struct GiRoughFrame {
	uint valid;  // the previous history belongs to this volume, size and lighting
	uint debug;  // test aid: 1 no pre-blur and clamp, 2 reproject by the surface point, 4 no history or spatial filter,
	             // 8 no spatial filter, 16 the clamp from the history alone, 32 the pre-blur, the history's taps and the
	             // spatial filter's mirror rule blind to roughness (gi_rough_temporal, gi_rough_spatial)
	uint editCap; // a publication that edits the scene: the history kept is at most this many frames long (0: no cap)
	uint census;  // mcopt.shade.ptgi.test.fixed.roughCensus (mcgirough.h): bit 0 on, bits 1-2 this frame's set of the
	              // census buffer, bit 3 the last frame's set is valid (its pass was a census one too)
};
// The census buffer (mcgirough.h, GI_ROUGH_CENSUS_SET): three sets of twelve words, one per frame in turn: the filter's
// threadgroups (x, y, z, -), the composite's draw (vertices, instances, 0, 0), whether the passes ran (word 8). The trace
// fills its frame's set when any texel is a reflector and clears the next frame's; all zero, nothing after it runs.
constant uint GI_ROUGH_CENSUS_WORDS = 12;
static void giRoughCensusMark(device atomic_uint *census, uint bits, constant GiPixelParams &p) {
	device atomic_uint *set = census + GI_ROUGH_CENSUS_WORDS * ((bits >> 1) & 3u);
	// (most groups find the set filled already: a read, not six stores to the one line from every group)
	if (atomic_load_explicit(&set[8], memory_order_relaxed) != 0) return;
	uint2 groups = (uint2(p.screen.zw) + 7u) / 8u;
	atomic_store_explicit(&set[0], groups.x, memory_order_relaxed);
	atomic_store_explicit(&set[1], groups.y, memory_order_relaxed);
	atomic_store_explicit(&set[2], 1u, memory_order_relaxed);
	atomic_store_explicit(&set[4], 3u, memory_order_relaxed);
	atomic_store_explicit(&set[5], 1u, memory_order_relaxed);
	atomic_store_explicit(&set[8], 1u, memory_order_relaxed);
}
struct GiRoughGuide {
	float3 normal;
	float coverage, alpha;
	uint face;
	bool valid;
};
static GiRoughGuide giUnpackRoughGuide(half encoded) {
	uint payload = as_type<ushort>(encoded);
	GiRoughGuide g = {};
	if (payload < 0x7800u || payload >= 0x7c00u) return g;
	uint bits = payload - 0x7800u, face = bits >> 7, code = (bits >> 3) & 15u;
	if (face > 5u || (bits & 7u) == 0u) return g;
	g.normal[face >> 1] = (face & 1u) != 0u ? -1.0 : 1.0;
	g.face = face;
	g.coverage = float(bits & 7u) / 7.0;
	// The code is the perceptual roughness; the raster highlight's GGX width is its square (terrain_own.metal: soPbrGgx
	// with perRough * perRough). Code 0 is a mirror.
	float rough = .075 + float(code) * (.925 / 15.0);
	g.alpha = code == 0u ? 0.0 : rough * rough;
	g.valid = true;
	return g;
}
// mcopt.shade.ptgi.test.materials (function constant 58): a terrain receiver with an ordinary diffuse guide whose block
// has a built-in surface class that reflects (giSurfaceReflects) is a rough reflector too, with the class's roughness.
// The guide comes from the diffuse guide's face and coverage; surface returns the class's F0 and roughness, and
// faceAlbedo the block face's mean albedo (for a metal's texture detail). A pack's rough guide, where the terrain wrote
// one, is read first and wins; a block the pack gives a specular map has no class (ShadeGiSurfaces).
// The largest share of a built-in surface's raster colour its reflection replaces at normal incidence (gi_rough_compose).
constant float GI_ROUGH_BUILTIN_CAP = 1.0 / 3.0;
static GiRoughGuide giRoughBuiltin(half encoded, float3 position, constant GiPixelParams &p, GiGrid cells,
                                   thread float4 &surface, thread float3 &faceAlbedo) {
	GiRoughGuide g = {};
	surface = 0;
	if (!GI_MATERIALS) return g;
	GiGuide diffuse = giUnpackGuide(encoded);
	if (diffuse.coverage <= 0 || diffuse.mirror || diffuse.entity || diffuse.plant || diffuse.far || diffuse.foliage) return g;
	int side = int(p.grid.w);
	int3 solid = int3(floor(position - p.grid.xyz - diffuse.normal * .03));
	if (any(solid < 0) || any(solid >= side)) return g;
	device const GiCell &cell = cells[giIndex(uint3(solid), uint(side))];
	if ((cell.albedo.w != 1 && cell.albedo.w != 2) || giFallbackBody(cell)) return g;
	uint surfaceClass = giSurfaceClass(cell.sky.y);
	if (!giSurfaceReflects(surfaceClass)) return g;
	surface = giSurfaceDefaults(surfaceClass);
	faceAlbedo = giMaterial(cell, diffuse.normal);
	uint axis = diffuse.normal.x != 0 ? 0u : diffuse.normal.y != 0 ? 1u : 2u;
	g.normal = diffuse.normal;
	g.face = axis * 2 + uint(diffuse.normal[axis] < 0);
	g.coverage = diffuse.coverage;
	g.alpha = surface.w * surface.w;
	g.valid = true;
	return g;
}
// The plane a receiver lies in, as the mirror's history names it: world axis coordinate in eighths, and the face.
static uint giRoughKey(float3 position, GiRoughGuide guide, constant GiPixelParams &p, int4 worldOrigin) {
	uint axis = guide.face >> 1;
	float local = position[axis] - p.grid[axis];
	uint plane = uint(worldOrigin[axis]) * 8u + uint(int(round(local * 8)));
	return giHash(plane ^ giHash(guide.face + 0x51u)) | 1u;
}
// The weight of a visible-normal sample: G2(l, v) / G1(v), height-correlated Smith as giConductorResponse uses.
static float giRoughWeight(float3 n, float3 v, float3 l, float alpha) {
	if (alpha <= 0) return 1;
	float nv = dot(n, v), nl = dot(n, l);
	if (min(nv, nl) <= 0) return 0;
	float a2 = alpha * alpha, vRoot = giGgxRoot(nv, a2), lRoot = giGgxRoot(nl, a2);
	return nl * (nv + vRoot) / (nl * vRoot + nv * lRoot);
}
static uint2 giRoughRaster(uint2 xy, constant GiPixelParams &p) {
	return min(uint2((float2(xy) + .5) * p.screen.xy / p.screen.zw), uint2(p.screen.xy) - 1);
}
// The inverse: a raster position (pixels, centre at .5) in trace texels, so that every texel's own pixel centre maps to
// the texel exactly, at any grid ratio: along each axis linear between the pixels two neighbouring texels sample. (A
// single linear map, exact for whole-number ratios, was off by a fifth of a texel on every other texel at 40% and by up
// to half a texel where the raster is a pixel short of twice the grid, as at an odd width at 50%; a held view's history,
// reprojected through it every frame, drifted by up to 3 texels.)
static float giRoughSampled(float i, float size, float grid) { return floor((i + .5) * size / grid); }
static float giRoughInverse(float x, float size, float grid) {
	float i = ceil((floor(x) + 1) * grid / size - .5) - 1; // the last texel that samples at or before x
	if (giRoughSampled(i + 1, size, grid) <= x) i += 1; // (rounding)
	else if (giRoughSampled(i, size, grid) > x) i -= 1;
	float at = giRoughSampled(i, size, grid);
	return i + (x - at) / max(giRoughSampled(i + 1, size, grid) - at, 1.0);
}
static float2 giRoughTexel(float2 pixel, constant GiPixelParams &p) {
	return float2(giRoughInverse(pixel.x - .5, p.screen.x, p.screen.z), giRoughInverse(pixel.y - .5, p.screen.y, p.screen.w));
}
static float giRoughLuminance(float3 c) { return dot(c, float3(.2126, .7152, .0722)); }
// How far above its history's clamp the new samples around a texel must be for its history to start anew
// (gi_rough_temporal): the light under it has risen. At 2 a held view under a small bright lamp gained specks.
constant float GI_ROUGH_RISE = 4;
// How much a sample or history of GGX alpha b may stand in for one of alpha a (gi_rough_temporal, gi_rough_spatial): none
// between a mirror (alpha 0, traced along its one ray) and a rough metal, else a Gaussian in perceptual roughness (the
// square root of alpha) GI_ROUGH_LIKE wide. Neighbouring codes (.062 apart) keep .91, codes 2 and 12 nothing.
constant float GI_ROUGH_LIKE = .2;
static float giRoughLike(float a, float b) {
	if ((a > 0) != (b > 0)) return 0;
	float apart = (sqrt(a) - sqrt(b)) / GI_ROUGH_LIKE;
	return exp(-apart * apart);
}
// The history's plane key carries the texel's roughness in bits 1 to 5 (the square root of alpha in 31 steps), so the
// next frame's reprojection can weigh it; plane keys are compared without them (giRoughPlane).
static uint giRoughHistoryKey(uint key, float alpha) {
	return (key & ~0x3eu) | uint(round(saturate(sqrt(alpha)) * 31)) << 1;
}
static float giRoughHistoryAlpha(uint key) {
	float rough = float((key >> 1) & 31u) / 31;
	return rough * rough;
}
static bool giRoughPlane(uint a, uint b) { return ((a ^ b) & ~0x3eu) == 0; }

kernel void gi_rough_trace(
    GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]],
    device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    device const GiLight *lights [[buffer(4)]], constant uint4 &lightCounts [[buffer(6)]],
    device const GiGeometry *geometry [[buffer(8)]],
    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
    device const GiLightBin *bins [[buffer(12)]], device const GiLightReference *references [[buffer(13)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], constant int4 &worldOrigin [[buffer(15)]],
    texture2d<half> skyEnvironment [[texture(22)]], texture2d<half, access::read> material [[texture(0)]],
    texture2d<float, access::read> rasterDepth [[texture(1)]], depth2d<float, access::read> depth [[texture(2)]],
    texture2d<half, access::read> replaced [[texture(3)]], texture2d<half, access::write> sampled [[texture(4)]],
    texture2d<half, access::write> aux [[texture(5)]], texture2d<uint, access::write> keys [[texture(6)]],
    constant GiCacheArgs &cache [[buffer(25), function_constant(GI_CACHE_READ)]],
    constant GiRoughFrame &frame [[buffer(16)]], device atomic_uint *census [[buffer(17)]],
    uint2 xy [[thread_position_in_grid]]) {
	if (!GI_ROUGH || any(xy >= uint2(p.screen.zw))) return;
	// (the census: the next frame's set starts empty; nothing reads it before then)
	if ((frame.census & 1u) != 0 && all(xy == 0))
		for (uint i = 0; i < GI_ROUGH_CENSUS_WORDS; i++)
			atomic_store_explicit(&census[GI_ROUGH_CENSUS_WORDS * ((((frame.census >> 1) & 3u) + 1u) % 3u) + i], 0u, memory_order_relaxed);
	uint2 raster = giRoughRaster(xy, p);
	half encoded = material.read(raster).a;
	GiRoughGuide guide = giUnpackRoughGuide(encoded);
	float z = depth.read(raster);
	float2 pixel = float2(raster) + .5;
	float3 position = giUnproject(pixel, z, p);
	GiGrid cells = giGrid(cellStorage);
	// A built-in surface (mcopt.shade.ptgi.test.materials): F0 and roughness, w > 0 for one.
	float4 builtin = 0;
	float3 faceAlbedo;
	if (GI_MATERIALS && !guide.valid && z > 0) guide = giRoughBuiltin(encoded, position, p, cells, builtin, faceAlbedo);
	bool own = GI_MATERIALS && builtin.w > 0;
	float3 origin = position - p.grid.xyz + .003 * guide.normal;
	uint n = uint(p.grid.w);
	bool empty = !guide.valid || z <= 0 || abs(rasterDepth.read(raster).x - z) >= 1e-7 || any(origin < 0) ||
	            any(origin >= float(n));
	// The census: one reflector texel anywhere lets the filter and the composite run this frame.
	if ((frame.census & 1u) != 0 && simd_any(!empty) && simd_is_first()) giRoughCensusMark(census, frame.census, p);
	if (empty) {
		sampled.write(half4(0), xy);
		aux.write(half4(0), xy);
		keys.write(uint4(0), xy);
		return;
	}
	// (A built-in surface has no normal map, and its replaced.a is the emission ratio, not a shading normal.)
	half shading = own ? half(0) : replaced.read(raster).a;
	float3 normal = shading == 0 ? guide.normal : giUnpackGuide(shading).normal;
	float3 incident = normalize(position - giUnproject(pixel, 1.0, p));
	float3 direction;
	float weight = 1, bsdfPdf = -1;
	uint rng = giHash(xy.x ^ giHash(xy.y ^ giHash(p.control.z * 0x9e3779b9u + 0x51u)));
	if (guide.alpha > 0) {
		if (dot(-incident, normal) <= 1e-4) normal = guide.normal;
		float2 u = float2(giRandom(rng), giRandom(rng));
		direction = giConductorSample(normal, -incident, guide.alpha, u);
		// A direction below the block face carries nothing: drawing again would bias the reflected power.
		weight = dot(direction, guide.normal) > 0 ? giRoughWeight(normal, -incident, direction, guide.alpha) : 0;
		giConductorResponse(normal, -incident, direction, float3(1), guide.alpha, bsdfPdf);
	} else {
		// As polished as the mirror pass, and with its rule for a shading normal that reflects into the block.
		direction = reflect(incident, normal);
		if (dot(direction, guide.normal) <= 0) direction = reflect(incident, guide.normal);
	}
	float4 result = 0;
	float distance = 0, hitFlag = 0;
	GiLightSampler sampler{lights, bins, references, lightCounts, details, texels, nullptr, skyEnvironment,
	                       nullptr, nullptr, nullptr, nullptr, nullptr};
	// Rough metal samples the scene's lights as well, through its own GGX lobe (white F0: the Fresnel colour is in the
	// guide), with the visible-normal ray's emission weighted against it (giHitEmission). That estimate is in the tracer's
	// units, where an emitter lights at pi times its surface power; the mirror shows the visible glow, emission times
	// GI_VISIBLE_POWER, so it is scaled to that. A mirror (code 0) sees its emitters only along its ray, as the mirror
	// pass does.
	const float visible = GI_VISIBLE_POWER / (GI_PI * GI_SURFACE_POWER);
	if (guide.alpha > 0 && p.settings.w > .5)
		result.rgb = visible * max(giDirectLights(origin, normal, scene, cells, sampler, p, GiPortalGuide{}, rng, absorbers, alpha,
		                                          nullptr, nullptr, GiScatter{float3(1), -incident, 1, guide.alpha}),
		                           0.0);
	// A built-in surface has no raster sun highlight (a pack's metal keeps the raster's): the sun through the same lobe
	// (white F0, as above), widened by the sun's size and shadowed by one ray, as the highlights draw it.
	if (own && any(p.sun.rgb > 0) && dot(normal, p.lightDir.xyz) > 0 && dot(guide.normal, p.lightDir.xyz) > 0) {
		GiIntersector shadow;
		shadow.assume_geometry_type(geometry_type::triangle);
		shadow.accept_any_intersection(true);
		float reach = max(100.0, p.grid.w * 1.75);
		if (shadow.intersect(ray(origin, p.lightDir.xyz, .001, reach), scene, alpha).type == intersection_type::none) {
			float3 lobe = giHighlightResponse(normal, -incident, p.lightDir.xyz, float4(1, 1, 1, builtin.w),
			                                  .5 * GI_HIGHLIGHT_SUN_RADIUS);
			// By night the moon's lobe stops at the raster's cap for the moon, as the highlights' does (ptgi_highlights.metal)
			float moonCap = p.moverBounds[50].w - 1;
			if (moonCap >= 0) lobe *= min(1.0, moonCap / max(max(lobe.r, max(lobe.g, lobe.b)) * dot(normal, p.lightDir.xyz), 1e-20));
			result.rgb += lobe *
			              p.sun.rgb * dot(normal, p.lightDir.xyz) * giExteriorVisibility(origin, p.lightDir.xyz, cells, n) *
			              giTransmission(origin, p.lightDir.xyz, reach, cells, n, absorbers);
		}
	}
	if (weight > 0) {
		GiIntersector trace;
		trace.assume_geometry_type(geometry_type::triangle);
		ray path(origin, direction, .001, max(100.0, p.grid.w * 1.75));
		auto hit = trace.intersect(path, scene, alpha);
		bool lit = false;
		float3 radiance = 0;
		if (hit.type != intersection_type::none) {
			float3 hitPosition = origin + hit.distance * direction, faceNormal;
			uint model = 0;
			float2 plantUV = 1e10;
			uint index = giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, n, faceNormal, &model,
			                       hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
			device const GiCell &cell = cells[index];
			if (cell.albedo.w > 0 && (dot(faceNormal, -direction) > 0 || cell.albedo.w == 3 || model)) {
				lit = true;
				float3 surface = dot(faceNormal, -direction) <= 0 ? -faceNormal : faceNormal;
				uint3 block = uint3(index % n, (index / n) % n, index / (n * n));
				float3 local = hitPosition - float3(block);
				float3 albedo = giTexturedMaterial(cell, faceNormal, local, details, texels, nullptr, model, plantUV);
				if (guide.alpha <= 0)
					radiance = giMirrorEmission(cell, local, faceNormal, albedo, sampler);
				else if (p.settings.w > 1.5 && (cell.albedo.w == 1 || cell.albedo.w == 4) && any(cell.emission.rgb > 0))
					radiance = visible * giHitEmission(index, origin, normal, direction, hit.distance, surface, bsdfPdf, sampler,
					                                   cells, 0, 0);
				float3 sampleOrigin = hitPosition + .003 * surface;
				float cosine = max(0.0, dot(surface, p.lightDir.xyz));
				if (cosine > 0 && any(p.sun.rgb > 0)) {
					GiIntersector shadow;
					shadow.assume_geometry_type(geometry_type::triangle);
					shadow.accept_any_intersection(true);
					if (shadow.intersect(ray(sampleOrigin, p.lightDir.xyz, .001, path.max_distance), scene, alpha).type ==
					    intersection_type::none)
						radiance += albedo * p.sun.rgb * cosine *
						            giExteriorVisibility(sampleOrigin, p.lightDir.xyz, cells, n) *
						            giTransmission(sampleOrigin, p.lightDir.xyz, path.max_distance, cells, n, absorbers);
				}
				// The light cache (ptgi_cache.metal, function constant 76): where the four nodes around the hit are settled, their
				// light in place of the hit's own sample and path; else those, offered to the node nearest the hit.
				float3 cached;
				if (any(albedo > 0) && GI_CACHE_READ && giCacheGather(cache, hitPosition, surface, cached))
					radiance += albedo * cached;
				else if (any(albedo > 0)) {
					float3 diffuse = 0, lamp = 0;
					if (p.settings.w > .5) {
						lamp = giDirectLights(sampleOrigin, surface, scene, cells, sampler, p, GiPortalGuide{}, rng, absorbers, alpha);
						diffuse += lamp;
					}
					float3 d;
					float pdf, daylight = 0;
					float3 w = giSampleScatter(sampleOrigin, surface, GiPortalGuide{}, GiScatter{},
					                           float2(giRandom(rng), giRandom(rng)), rng, d, pdf);
					if (any(w > 0))
						diffuse += w * giPixelIncoming(sampleOrigin, surface, d, scene, faces, cells, sampler, p, geometry,
						                               pdf, rng, absorbers, alpha, details, texels, GiLocalScene{}, GiPortalGuide{}, false,
						                               nullptr, nullptr, 0, uint3(0), nullptr, GI_CACHE_READ ? &daylight : nullptr);
					radiance += albedo * max(diffuse, 0.0);
					if (GI_CACHE_READ) giCacheOffer(cache, hitPosition, surface, lamp, diffuse - lamp, daylight * dot(w, GI_CACHE_LUMINANCE));
				}
				radiance *= giTransmission(origin, direction, hit.distance, cells, n, absorbers);
				distance = hit.distance;
				hitFlag = 1;
			}
		}
		if (lit)
			result.rgb += radiance * weight;
		else if (own) {
			// A built-in surface has no raster environment term to keep: a missed ray takes the sky the diffuse paths see
			// where it leaves the volume (the glass mirror's rule for a ray out through a side).
			float3 up = normalize(float3(direction.x, max(direction.y, .02), direction.z));
			result.rgb += weight * giEnvironmentLight(p.sky.rgb, up, p.environment.w > 0, skyEnvironment, p.sky.w > .5) *
			              giExteriorVisibility(origin, direction, cells, n) *
			              giTransmission(origin, direction, path.max_distance, cells, n, absorbers);
		} else
			result.a = weight;
	}
	result.rgb = max(giStoredRadiance(result.rgb), 0.0); // a non-finite sample stores no light (a bit test, which fast math keeps)
	sampled.write(half4(result), xy);
	aux.write(half4(min(distance, 60000.0), hitFlag, guide.alpha, min(length(position), 60000.0)), xy);
	keys.write(uint4(giRoughKey(position, guide, p, worldOrigin)), xy);
}

// The previous history at a camera-relative point, bilinear over texels of the same plane, each weighted by how like its
// roughness is (giRoughLike; blind: not).
static bool giRoughPrevious(float3 point, uint key, float alpha, bool blind, constant GiPixelParams &p,
                            texture2d<half, access::read> previous,
                            texture2d<float, access::read> previousMoments, texture2d<uint, access::read> previousKeys,
                            thread float4 &color, thread float4 &moments) {
	float4 clip = p.prevViewProj * float4(point, 1);
	if (clip.w <= 0) return false;
	float2 uv = clip.xy / clip.w * .5 + .5;
	if (any(uv < 0) || any(uv >= 1)) return false;
	float2 texel = giRoughTexel(uv * p.screen.xy, p);
	int2 start = int2(floor(texel));
	float2 f = texel - float2(start);
	float4 sum = 0, sumMoments = 0;
	float weights = 0;
	for (int i = 0; i < 4; i++) {
		int2 offset = int2(i & 1, i >> 1), at = start + offset;
		float w = (offset.x ? f.x : 1 - f.x) * (offset.y ? f.y : 1 - f.y);
		if (w <= 0 || any(at < 0) || any(at >= int2(p.screen.zw))) continue;
		uint kept = previousKeys.read(uint2(at)).r;
		if (!giRoughPlane(kept, key)) continue;
		if (!blind) w *= giRoughLike(alpha, giRoughHistoryAlpha(kept));
		if (w <= 0) continue;
		float4 c = float4(previous.read(uint2(at))), m = previousMoments.read(uint2(at));
		if (!all(isfinite(c)) || m.x < 1) continue;
		sum += c * w;
		sumMoments += m * w;
		weights += w;
	}
	if (weights < .05) return false;
	color = sum / weights;
	moments = sumMoments / weights;
	return true;
}
kernel void gi_rough_temporal(
    constant GiPixelParams &p [[buffer(3)]], constant GiRoughFrame &frame [[buffer(16)]],
    depth2d<float, access::read> depth [[texture(2)]], texture2d<half, access::read> sampled [[texture(4)]],
    texture2d<half, access::read> aux [[texture(5)]], texture2d<uint, access::read> keys [[texture(6)]],
    texture2d<half, access::read> previous [[texture(7)]], texture2d<float, access::read> previousMoments [[texture(8)]],
    texture2d<uint, access::read> previousKeys [[texture(9)]], texture2d<half, access::write> history [[texture(10)]],
    texture2d<float, access::write> moments [[texture(11)]], texture2d<uint, access::write> historyKeys [[texture(12)]],
    device const uint *census [[buffer(17)]], uint2 xy [[thread_position_in_grid]]) {
	int2 extent = int2(p.screen.zw);
	if (!GI_ROUGH || any(int2(xy) >= extent)) return;
	uint key = keys.read(xy).r;
	if (!key) {
		history.write(half4(0), xy);
		moments.write(float4(0), xy);
		historyKeys.write(uint4(0), xy);
		return;
	}
	float alpha = float(aux.read(xy).z);
	// The pre-blur: the new samples of the same plane within a radius that grows with roughness, so a lone bright path
	// is shared out at a fraction of its height instead of entering the history whole. Each neighbour is weighted by how
	// like its roughness is (giRoughLike), as the history's taps are: a mirror tile beside a rough one fed its light into
	// the rough one's history, while a textured metal's neighbouring codes keep most of their weight. The hit distance is
	// averaged over the 3x3 for the reprojection, weighed the same. (Test aid, GiRoughFrame.debug 32: all of it blind to roughness, as
	// before.)
	bool raw = (frame.debug & 1u) != 0, blind = (frame.debug & 32u) != 0;
	int radius = raw ? 0 : alpha < .02 ? 0 : alpha < .12 ? 1 : 2;
	float4 current = 0;
	float taps = 0, distance = 0, hits = 0, farDistance = 0, farHits = 0;
	// The new samples' luminance in the 3x3 of the same plane and of a like roughness (weight above one half), before the
	// pre-blur, for the clamp's neighbour level below.
	float around[9];
	int arounds = 0;
	for (int dy = -2; dy <= 2; dy++)
		for (int dx = -2; dx <= 2; dx++) {
			int2 at = int2(xy) + int2(dx, dy);
			if (any(at < 0) || any(at >= extent) || keys.read(uint2(at)).r != key) continue;
			half4 a = aux.read(uint2(at));
			float like = blind ? 1.0 : giRoughLike(alpha, float(a.z));
			bool inner = abs(dx) <= 1 && abs(dy) <= 1, blurred = abs(dx) <= radius && abs(dy) <= radius;
			if (blurred || (inner && like > .5)) { // (the samples only where a tap or the median takes them)
				float4 here = float4(sampled.read(uint2(at)));
				if (blurred) {
					float w = (dx == 0 && dy == 0) ? 1.0 : exp(-.5 * float(dx * dx + dy * dy) / max(float(radius * radius), 1.0)) * like;
					current += here * w;
					taps += w;
				}
				if (inner && like > .5) around[arounds++] = giRoughLuminance(here.rgb);
			}
			// (the hit distance weighed the same: a mirror neighbour's would move a rough texel's virtual point)
			if (a.y > 0) {
				distance += inner ? float(a.x) * like : 0.0;
				hits += inner ? like : 0.0;
				farDistance += float(a.x) * like;
				farHits += like;
			}
		}
	current /= taps;
	uint2 raster = giRoughRaster(xy, p);
	float2 pixel = float2(raster) + .5;
	float3 position = giUnproject(pixel, depth.read(raster), p);
	float3 incident = normalize(position - giUnproject(pixel, 1.0, p));
	// The reflected hit's virtual point, behind the surface along the view ray: where a flat mirror shows the hit. A
	// rough lobe moves more with its surface, so the point is drawn toward the surface as alpha grows to .6.
	float follow = (frame.debug & 2u) != 0 ? 0.0 : 1.0 - saturate((alpha - .1) / .5);
	// Where no ray of the 3x3 found a surface (light sampling may still have lit it), the 5x5's, else the distance the
	// history kept at this surface point.
	float4 before = 0, beforeMoments = 0;
	// (the census: a last frame whose passes did not run left no history; today's would hold no reflector, kept by none)
	bool kept = frame.valid && (frame.debug & 4u) == 0 &&
	            ((frame.census & 8u) == 0 || census[GI_ROUGH_CENSUS_WORDS * ((((frame.census >> 1) & 3u) + 2u) % 3u) + 8u] != 0);
	bool atSurface = kept && giRoughPrevious(position, key, alpha, blind, p, previous, previousMoments, previousKeys, before,
	                                         beforeMoments);
	float reach = hits > 0      ? distance / hits
	              : farHits > 0 ? farDistance / farHits
	              : atSurface && beforeMoments.w > 0 ? beforeMoments.w : 1000.0;
	reach *= follow;
	bool found = atSurface && reach <= 0;
	if (kept && reach > 0) {
		float4 c, m;
		found = giRoughPrevious(position + incident * reach, key, alpha, blind, p, previous, previousMoments, previousKeys, c, m);
		if (found) {
			before = c;
			beforeMoments = m;
		} else
			found = atSurface;
	}
	float level = giRoughLuminance(current.rgb);
	// A path far above what this texel has seen is cut to the history's mean plus three spreads, or twice the mean, or
	// twice the median of the new samples around it (the 3x3 of the plane before the pre-blur), whichever is highest. A
	// history of exact black has no spread, so on its own it cut every later sample to black and taught the history black
	// again (a lamp lit in a dark room never showed): one bright path among dark neighbours is still cut, a neighbourhood
	// lit now passes. Where the median is GI_ROUGH_RISE times the history's cap or more, the light has risen under the
	// history (a lamp lit, with or without a publication, or its light reaching the samples frames after the edit): the
	// history starts anew, as a reset would start it, from the clamped samples. Whether to cut at all is decided by the
	// history's own count, not the one an edit leaves: frame.editCap holds for the whole screen on any edit, and deciding
	// with it let every path through on each edit publication, anywhere in the volume. (Test aid, GiRoughFrame.debug 16:
	// the cap from the history alone, as before.)
	bool historyAlone = (frame.debug & 16u) != 0;
	float prior = frame.editCap > 0 ? min(beforeMoments.x, float(frame.editCap)) : beforeMoments.x;
	if (found && !raw) {
		float spread = sqrt(max(beforeMoments.z - beforeMoments.y * beforeMoments.y, 0.0));
		float cap = max(beforeMoments.y + 3 * spread, 2 * beforeMoments.y);
		if (!historyAlone) {
			for (int i = 1; i < arounds; i++) // (insertion sort of at most nine)
				for (int j = i; j > 0 && around[j - 1] > around[j]; j--) {
					float t = around[j];
					around[j] = around[j - 1];
					around[j - 1] = t;
				}
			float median = around[(arounds - 1) / 2];
			if (median >= GI_ROUGH_RISE * cap && median > 0) {
				prior = 0;
				cap = 2 * median;
			}
		}
		if (beforeMoments.x >= 4 && level > cap) {
			current.rgb *= cap / level;
			level = cap;
		}
	}
	// A mirror keeps few frames (its reflection follows the eye and its samples agree); rough metal 8 to 32.
	float limit = alpha > 0 ? clamp(8 + 80 * alpha, 8.0, 32.0) : 4.0;
	float count = found ? min(prior + 1, limit) : 1;
	float blend = 1 / count;
	float4 color = found ? mix(before, current, blend) : current;
	float2 m = found ? mix(beforeMoments.yz, float2(level, level * level), blend) : float2(level, level * level);
	// The hit distance for the spatial filter's footprint, smoothed like the colour.
	float span = hits > 0 ? distance / hits : (found ? beforeMoments.w : 0.0);
	history.write(half4(clamp(color, 0.0, 60000.0)), xy);
	moments.write(float4(count, m, found && beforeMoments.w > 0 ? mix(beforeMoments.w, span, blend) : span), xy);
	historyKeys.write(uint4(giRoughHistoryKey(key, alpha)), xy);
}
kernel void gi_rough_spatial(
    constant GiPixelParams &p [[buffer(3)]], constant GiRoughFrame &frame [[buffer(16)]],
    texture2d<half, access::read> aux [[texture(5)]], texture2d<half, access::read> history [[texture(10)]],
    texture2d<float, access::read> moments [[texture(11)]], texture2d<uint, access::read> historyKeys [[texture(12)]],
    texture2d<half, access::write> filtered [[texture(13)]], uint2 xy [[thread_position_in_grid]]) {
	int2 extent = int2(p.screen.zw);
	if (!GI_ROUGH || any(int2(xy) >= extent)) return;
	uint key = historyKeys.read(xy).r;
	if (!key) {
		filtered.write(half4(0), xy);
		return;
	}
	half4 info = aux.read(xy);
	float4 m = moments.read(xy);
	float alpha = float(info.z), count = m.x;
	// The lobe's footprint on screen in texels: about alpha times the hit distance across, seen from the eye's distance
	// (one texel spans 2 / (projection y scale x grid height) of it). Capped, and narrowed as the history grows.
	float texel = 2 / max(p.projection[1][1] * p.screen.w, 1e-6);
	float footprint = alpha * max(m.w, 1.0) / max(float(info.w) * texel, 1e-6);
	bool blind = (frame.debug & 32u) != 0;
	float sigma = (frame.debug & 12u) != 0 ? 0.0 : min(.5 * footprint, 2.5) * min(1.0, 2.0 * rsqrt(max(count, 1.0)));
	if (sigma < .35) {
		filtered.write(history.read(xy), xy);
		return;
	}
	int radius = int(ceil(2 * sigma));
	float4 sum = 0;
	float weights = 0;
	for (int dy = -radius; dy <= radius; dy++)
		for (int dx = -radius; dx <= radius; dx++) {
			int2 at = int2(xy) + int2(dx, dy);
			if (any(at < 0) || any(at >= extent) || !giRoughPlane(historyKeys.read(uint2(at)).r, key)) continue;
			float other = float(aux.read(uint2(at)).z);
			// (a mirror and a rough metal never mix: below alpha .06 this weight alone kept half of a mirror's light)
			float w = exp(-.5 * float(dx * dx + dy * dy) / (sigma * sigma)) * exp(-16 * abs(other - alpha)) *
			          (blind || (other > 0) == (alpha > 0) ? 1.0 : 0.0);
			sum += float4(history.read(uint2(at))) * w;
			weights += w;
		}
	filtered.write(half4(sum / weights), xy);
}
fragment float4 gi_rough_compose(GiFullscreen in [[stage_in]], constant GiPixelParams &p [[buffer(0)]],
                                 constant float *gpu [[buffer(1)]], constant int4 &worldOrigin [[buffer(2)]],
                                 float4 baseColor [[color(0)]], texture2d<half, access::read> filtered [[texture(1)]],
                                 texture2d<uint, access::read> keys [[texture(2)]],
                                 texture2d<half, access::read> material [[texture(3)]],
                                 texture2d<half, access::read> replaced [[texture(4)]],
                                 texture2d<float, access::read> rasterDepth [[texture(5)]],
                                 depth2d<float, access::read> depth [[texture(6)]],
                                 device const uint *cellStorage [[buffer(3)]]) {
	uint2 xy = uint2(in.position.xy);
	half4 mat = material.read(xy);
	GiRoughGuide guide = giUnpackRoughGuide(mat.a);
	float z = depth.read(xy);
	float3 position = giUnproject(float2(xy) + .5, z, p);
	float4 builtin = 0;
	float3 faceAlbedo = 0;
	if (GI_MATERIALS && !guide.valid && z > 0)
		guide = giRoughBuiltin(mat.a, position, p, giGrid(cellStorage), builtin, faceAlbedo);
	bool own = GI_MATERIALS && builtin.w > 0;
	if (!GI_ROUGH || !guide.valid || z <= 0 || abs(rasterDepth.read(xy).x - z) >= 1e-7) discard_fragment();
	uint key = giRoughKey(position, guide, p, worldOrigin);
	float2 q = giRoughTexel(float2(xy) + .5, p);
	int2 first = int2(floor(q));
	float2 f = q - float2(first);
	float4 sum = 0;
	float weights = 0;
	for (int i = 0; i < 4; i++) {
		int2 offset = int2(i & 1, i >> 1), at = clamp(first + offset, int2(0), int2(p.screen.zw) - 1);
		float w = (offset.x ? f.x : 1 - f.x) * (offset.y ? f.y : 1 - f.y);
		if (w <= 0 || keys.read(uint2(at)).r != key) continue;
		sum += float4(filtered.read(uint2(at))) * w;
		weights += w;
	}
	// A receiver no texel of its plane covers keeps the raster's own reflection.
	if (weights < .05) discard_fragment();
	sum /= weights;
	float weight = guide.coverage;
	if (own) {
		// A built-in surface: Schlick's Fresnel of the class's F0 at this pixel's view, its grazing rise held down by the
		// roughness (F0 + (max(1 - roughness, F0) - F0)(1 - n.v)^5). A metal's F0 follows the texture's detail (the texel
		// against its face's mean albedo, within a factor of 1.5). The traced sky is in the samples already (no raster
		// environment term exists here).
		float3 f0 = builtin.rgb;
		bool metal = giSurfaceMetal(builtin);
		float3 albedo = float3(mat.rgb);
		if (metal) f0 = min(f0 * clamp(giRoughLuminance(albedo) / max(giRoughLuminance(faceAlbedo), .01), .5, 1.5), 1.0);
		// A rough dielectric (above .25: the polished stones, quartz) is treated as the raster treats a labPBR one in
		// its environment term (terrain_own.metal): the view's cosine floored at .05, and the reflected light blurred toward
		// the ambient sky (p.sky, his ambientSky) by saturate(1.4 roughness), both as far as the pixel is open to the sky
		// (the sky light of the air cell in front of it: 0 under a roof and in the Nether, where the traced reflection is
		// left as traced), here only ever dimmed toward it. Glossy classes and metals keep the plain view and the traced
		// reflection. (blurRate 0 keeps the traced reflection whole.)
		const float blurRate = 1.4;
		bool rough = !metal && builtin.w > .25;
		float facing = saturate(dot(guide.normal, normalize(-position)));
		if (rough) {
			facing = max(facing, .05);
			int side = int(p.grid.w);
			int3 air = int3(floor(position - p.grid.xyz + guide.normal * .5));
			float open = any(air < 0) || any(air >= side) ? 0.0 : saturate(giGrid(cellStorage)[giIndex(uint3(air), uint(side))].sky.x);
			float seen = giRoughLuminance(sum.rgb), ambient = giRoughLuminance(max(p.sky.rgb, 0.0)) * open;
			sum.rgb *= mix(1.0, min(1.0, ambient / max(seen, 1e-6)), saturate(blurRate * builtin.w) * open);
		}
		float3 F = f0 + (max(float3(1 - builtin.w), f0) - f0) * pow(1 - facing, 5.0);
		// The block stays the mod's block with a reflection on it: the reflection replaces a share k of the raster's
		// colour, its Fresnel reflectance but at most GI_ROUGH_BUILTIN_CAP at normal incidence (rising to all of it at
		// grazing), and a metal's reflection is filtered by the block's own colour, its raster albedo (the table's F0
		// sets only how much): gold reflecting a white floor shows gold-tinted white, and the block keeps its hue and
		// saturation however bright its surroundings (colour = albedo x (lit (1 - k) + reflected k)). A dielectric's
		// few percent are under the cap, and its reflection is untinted, as before.
		float cap = GI_ROUGH_BUILTIN_CAP + (1 - GI_ROUGH_BUILTIN_CAP) * pow(1 - facing, 5.0);
		// A dielectric's share fades with roughness as the raster's environment reflection does (terrain_own.metal's
		// envRoughVis): polished basalt and tuff keep under a third of it, the glossy classes all; a metal keeps it all.
		// (For a dielectric the cap never binds: F stays under 1 - roughness at grazing, so k is the raster's own
		// F_env x envRoughVis.)
		float k = min(giRoughLuminance(F), cap) * (metal ? 1.0 : 1.0 - smoothstep(.25, .72, builtin.w));
		float3 tint = metal ? albedo : F / max(giRoughLuminance(F), 1e-6);
		float3 reflected = sum.rgb * tint * k * gpu[44];
		if (p.settings.y == 2) return float4(mix(float3(.45, .02, .01), float3(.02, .2, .7), weight), 1);
		if (p.settings.y == 1 || p.settings.y == 3) return float4(max(reflected * weight, 0.0), 1);
		return float4(clamp(baseColor.rgb * (1 - k * weight) + reflected * weight, 0.0, 60000.0), baseColor.a);
	}
	float3 environment = float3(replaced.read(xy).rgb);
	float3 reflected = sum.rgb * float3(mat.rgb) * gpu[44] + sum.a * environment;
	if (p.settings.y == 2) return float4(mix(float3(.45, .02, .01), float3(.02, .2, .7), weight), 1);
	if (p.settings.y == 1 || p.settings.y == 3) return float4(max(reflected * weight, 0.0), 1);
	return float4(clamp(baseColor.rgb + (reflected - environment) * weight, 0.0, 60000.0), baseColor.a);
}
