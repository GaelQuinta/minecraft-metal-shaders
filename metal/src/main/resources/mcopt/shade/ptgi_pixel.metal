// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Appended to ptgi.metal and ptgi_guides.metal. Trace indirect radiance from visible rasterized surfaces.
struct GiChanges {
	float4 minimum, maximum, emitterMinimum, emitterMaximum;
};
struct GiGeometry {
	uint4 info;
	float4 origin;
};
using GiAcceleration = instance_acceleration_structure;
using GiIntersector = intersector<triangle_data, instancing>;
struct GiDetail {
	float4 u, v, mean;
	uint4 texture;
};
struct GiCutout {
	float2 uv[3];
	uint offset;
	ushort width, height;
};
static uint giTexel(float2 uv, uint offset, uint width, uint height, device const uint *texels) {
	uint2 pixel = min(uint2(clamp(uv, 0.0, 1.0) * float2(width, height)), uint2(width, height) - 1);
	return texels[offset + pixel.x + pixel.y * width];
}
[[intersection(triangle, triangle_data, instancing)]]
bool gi_cutout(float2 bary [[barycentric_coord]], bool front [[front_facing]],
			   device const GiCutout *data [[primitive_data]], device const uint *texels [[buffer(0)]]) {
	GiCutout q = *data;
	if ((q.offset & 0x80000000u) != 0 && !front)
		return false;
	bool mirrorBack = !front && (q.offset & 0x40000000u);
	q.offset &= 0x3fffffffu;
	float2 uv = q.uv[0] * (1 - bary.x - bary.y) + q.uv[1] * bary.x + q.uv[2] * bary.y;
	if (mirrorBack)
		uv.x = 1 - uv.x;
	return (giTexel(uv, q.offset, q.width, q.height, texels) >> 24) >= 128;
}
static float3 giTexturedMaterial(device const GiCell &cell, float3 normal, float3 local, device const GiDetail *details,
								 device const uint *texels, thread uint *conductor = nullptr, uint modelMaterial = 0,
								 float2 plantUV = float2(1e10)) {
	uint axis = abs(normal.x) > .5 ? 0 : abs(normal.y) > .5 ? 1 : 2;
	float4 face = cell.faces[axis * 2 + (normal[axis] > 0 ? 1 : 0)];
	uint material = modelMaterial ? modelMaterial : uint(face.w);
	if (material < 2)
		return giMaterial(cell, normal);
	GiDetail m = details[material - 2];
	bool plant = modelMaterial && cell.faces[0].w < 0;
	float4 p = float4(plant ? local - cell.faces[0].rgb : local, 1);
	float2 uv = plant && plantUV.x < 32768 ? plantUV : float2(dot(m.u, p), dot(m.v, p));
	uint2 xy = min(uint2(saturate(uv) * float2(m.texture.yz)), m.texture.yz - 1);
	uint i = xy.x + xy.y * m.texture.y;
	uint packed = texels[m.texture.x + i];
	if (!plant && conductor && m.mean.w >= 1) {
		uint offset = texels[uint(m.mean.w)]; // second header word, offset is 1-based
		if (offset)
			*conductor = (texels[offset - 1 + i / 2] >> (16 * (i & 1))) & 65535;
	}
	float3 srgb = float3((packed >> 16) & 255u, (packed >> 8) & 255u, packed & 255u) / 255.0;
	float3 linear = select(srgb / 12.92, pow((srgb + .055) / 1.055, float3(2.4)), srgb > .04045);
	// Face RGB already includes the biome tint. Divide out only the untinted average.
	if (plant)
		return linear * cell.faces[1].rgb;
	return modelMaterial ? linear : clamp(linear * face.rgb / max(m.mean.rgb, .000001), 0.0, 1.0);
}
struct GiLight {
	float4 position, power, distribution, areaDistribution;
};
struct GiLightBin {float cdf,probability;uint first,count;};
struct GiLightReference {uint index;float cdf;};
struct GiLightSampler {
	device const GiLight *lights;
	device const GiLightBin *bins;
	device const GiLightReference *references;
	uint4 counts; // emitters, occupied bins, tiles per axis, tile side shift
	device const GiDetail *details;
	device const uint *texels;
	constant ShadeDynLights *moving;
	texture2d<half> environment;
	device const uint *portals;
	device const GiActorArgs *actors;
	device const uint *mirrorLights;
	device const GiReuseEntry *reuse;
	device GiReuseSample *training;
	uint refresh;
};
static device const GiLightBin *giReceiverBins(float3 p, float3 normal, thread const GiLightSampler &sampler) {
	uint side=sampler.counts.z, flags=sampler.counts.w;
	uint3 tile=min(uint3(max(p,0.))>>(flags&255u),uint3(side-1));
	uint row=giIndex(tile,side);
	device const GiLightBin *table=sampler.bins;
	if (flags & 256u) {
		device const ushort *rows=reinterpret_cast<device const ushort *>(table);
		if (flags & 512u) {
			float3 a=abs(normal);
			uint axis=a.x>a.y?0:1;
			if (a.z>a[axis]) axis=2;
			if (a[axis]>.98) row=rows[6*row+axis*2+uint(normal[axis]>0)];
		}
		table=reinterpret_cast<device const GiLightBin *>(rows+6*side*side*side);
	}
	return table+row*sampler.counts.y;
}
// A light must have the same discrete probability when reached by a BSDF ray as
// when chosen by next-event estimation from the previous vertex.
static float giEmitterProbability(float3 p,float3 receiverNormal,GiLight l,thread const GiLightSampler &sampler) {
	if (!sampler.counts.y) return l.areaDistribution.y;
	return giReceiverBins(p,receiverNormal,sampler)[uint(l.areaDistribution.w)].probability*l.areaDistribution.z;
}
struct GiPixelParams {
	float4x4 invViewProj, prevViewProj, view, projection;
	float4 grid, lightDir, sun, sky;
	uint4 control;
	float4 screen, settings;
	uint4 movers;
	float4 moverBounds[32 * 3];
	float4 moving;
	float4 environment;
	float4 conductor;
};
static float3 giCosineSample(float3 n, float2 sample) {
	float u = sample.x, a = 6.2831853 * sample.y;
	float3 t = normalize(cross(abs(n.y) < .9 ? float3(0, 1, 0) : float3(1, 0, 0), n));
	return t * (sqrt(u) * cos(a)) + cross(n, t) * (sqrt(u) * sin(a)) + n * sqrt(1 - u);
}
static float3 giCosine(float3 n, thread uint &rng) {
	float u = giRandom(rng), v = giRandom(rng);
	return giCosineSample(n, float2(u, v));
}
// Each pixel visits every cell of a 4x4 sample domain once per 16 paths. Independently
// jittered, pixel-scrambled strata reduce temporal clumping without changing the PDF.
static float2 giPrimarySample(uint pixel, uint index) {
	// A separate stream from emitter selection / later bounces avoids correlated path dimensions.
	uint rng = giHash(pixel ^ giHash(index + 1) * 0x9e3779b9u ^ 0x68bc21ebu);
	// Visit all four quadrants in every four paths, before filling their finer strata.
	uint cell = ((index & 1u) << 1) | ((index & 4u) >> 2) | ((index & 2u) << 2) | ((index & 8u) >> 1);
	cell ^= giHash(pixel ^ giHash(index >> 4)) & 15u;
	float u = giRandom(rng), v = giRandom(rng);
	return (float2(cell & 3u, cell >> 2) + float2(u, v)) * .25;
}
// Fractional budgets add one path to whole 8x8 tracing tiles. Every 16x16 area
// receives the selected fraction each frame, and each tile receives its share
// in every four frames. Each pixel advances through the original sequence once.
struct GiPathBudget { uint count, first; };
static GiPathBudget giPathBudget(uint2 xy, uint frame, uint packed) {
	uint base = clamp(packed & 15u, 1u, 8u);
	uint quarters = (packed >> 8u) & 3u;
	if (!quarters || base == 8u) return {base,frame*base};
	uint2 tile = xy >> 3u, group = tile >> 1u;
	uint perm = giHash(group.x ^ giHash(group.y) ^ giHash(frame >> 2u));
	uint rank = (tile.x & 1u) + 2u*(tile.y & 1u);
	if (perm & 4u) rank ^= rank >> 1u;
	if (perm & 8u) rank = ((rank & 1u) << 1u) | (rank >> 1u);
	uint phase = (rank ^ perm) & 3u;
	uint previous = (frame & 3u)*quarters + phase;
	return {base+(((previous&3u)+quarters)>>2u),frame*base+(frame>>2u)*quarters+(previous>>2u)};
}
// Specializing empty scenes removes the proposal, weights and rectangle state from each path.
constant bool GI_HAS_APERTURES [[function_constant(0)]];
constant bool GI_REMOTE_SWITCH [[function_constant(1)]];
constant bool GI_HAS_REMOTE = is_function_constant_defined(GI_REMOTE_SWITCH) && GI_REMOTE_SWITCH;
constant bool GI_REUSE_SWITCH [[function_constant(9)]];
constant bool GI_HAS_REUSE = is_function_constant_defined(GI_REUSE_SWITCH) && GI_REUSE_SWITCH;
constant bool GI_HAS_CONDUCTORS [[function_constant(6)]];
constant bool GI_HAS_MIRROR_POINTS [[function_constant(8)]];
constant bool GI_LIGHT_PATHS_SWITCH [[function_constant(10)]];
constant bool GI_HAS_LIGHT_PATHS = is_function_constant_defined(GI_LIGHT_PATHS_SWITCH) && GI_LIGHT_PATHS_SWITCH;
constant bool GI_SECONDARY_SWITCH [[function_constant(11)]];
constant bool GI_HAS_SECONDARY = is_function_constant_defined(GI_SECONDARY_SWITCH) && GI_SECONDARY_SWITCH;
constant float GI_PI = 3.14159265358979323846;
// Moderate the placed-light boost while keeping inverse-square falloff and visibility.
// Keep the native light-selection distribution in sync.
constant float GI_SURFACE_POWER = 1.5;
// Visible source glow is an artistic presentation control, separate from transport
// radiance. Using pi * surface power here washed out textures and drove excess bloom.
// The existing Glowing blocks slider still multiplies this through the raster guide.
constant float GI_VISIBLE_POWER = 1.0;
// A rectangular opening guides a fraction of primary diffuse rays. The remaining
// cosine proposal keeps full hemispherical support. Both direct-light MIS and
// diffuse hits see the same mixture density in units of inverse solid angle.
struct GiPortalGuide {
	float3 center;
	float2 span;
	uint axis, index;
	float mix;
};
static GiPortalGuide giDecodePortal(uint key) {
	GiPortalGuide guide = {};
	uint axis = (key >> 21) & 3u, u = (axis + 1) % 3, v = (axis + 2) % 3;
	guide.axis = axis;
	guide.span = float2((key >> 24) & 3u, (key >> 26) & 3u) + 1;
	guide.center = float3(key & 127u, (key >> 7) & 127u, (key >> 14) & 127u);
	guide.center[axis] += bool(key & (1u << 23));
	guide.center[u] += .5 * guide.span.x;
	guide.center[v] += .5 * guide.span.y;
	return guide;
}
static GiPortalGuide giPortalGuide(float3 p, float3 normal, int3 air, uint side, GiGrid cells,
                                   device const uint *portals, bool solar = false) {
	uint tiles = side*side*side/64u;
	uint entry = portals[giIndex(uint3(air) >> 2, side >> 2) + (solar ? tiles : 0u)];
	if (!entry) return {};
	float sky = cells[giIndex(uint3(air), side)].sky.x;
	if ((!solar && sky <= 0) || sky >= .999) return {};
	uint key = solar ? portals[2u*tiles+entry-1u] : entry;
	GiPortalGuide guide = giDecodePortal(key);
	float3 delta = guide.center - p;
	if (delta[guide.axis] * ((key & (1u << 23)) ? 1.0 : -1.0) < .25) return {};
	guide.index = solar ? entry-1u : 0;
	guide.mix = dot(delta,normal) > 0 ? .5 : 0;
	return guide;
}
// The sun must enter through this opening from the same side as the exterior.
static GiPortalGuide giSolarWindow(float3 origin, float3 normal, int3 air, uint side, GiGrid cells,
                                   device const uint *portals, float3 sun) {
	GiPortalGuide window = giPortalGuide(origin, normal, air, side, cells, portals, true);
	if ((window.center[window.axis] - origin[window.axis]) * sun[window.axis] <= .001)
		window.span.x = 0;
	return window;
}
static float giContinuationPdf(float3 p, float3 n, float3 d, GiPortalGuide guide) {
	float cosine = max(dot(n, d), 0.0) / GI_PI;
	if (!GI_HAS_APERTURES || guide.mix <= 0)
		return cosine;
	uint axis = guide.axis, u = (axis + 1) % 3, v = (axis + 2) % 3;
	// Intersect the proposed direction with the rectangle to evaluate its area-to-solid-angle Jacobian.
	float pdf = 0;
	if (abs(d[axis]) > 1e-7) {
		float t = (guide.center[axis] - p[axis]) / d[axis];
		float3 delta = p + t * d - guide.center;
		if (t > 0 && abs(delta[u]) <= .5 * guide.span.x && abs(delta[v]) <= .5 * guide.span.y)
			pdf = t * t / (guide.span.x * guide.span.y * abs(d[axis]));
	}
	return mix(cosine, pdf, guide.mix);
}
struct GiScatter {
	float3 albedo, view;
	float strength, alpha; // alpha==0 is a delta reflection
};
static GiScatter giMaterialScatter(float3 albedo, float3 view, uint conductor, float strength) {
	GiScatter scatter = {};
	if (!GI_HAS_CONDUCTORS || !conductor || strength <= 0)
		return scatter;
	uint coverage = conductor >> 8, smoothness = conductor & 255u;
	scatter.albedo = albedo;
	scatter.view = view;
	scatter.strength = strength * (coverage == 255u ? 1.0 : float(coverage) / 255.0);
	// Keep the singular lobe exact under Metal fast reciprocal math.
	float perceptual = float(255u - smoothness) / 255.0;
	scatter.alpha = smoothness == 255u ? 0 : max(.004, perceptual * perceptual);
	return scatter;
}
// At ordinary diffuse vertices the caller has already multiplied albedo into throughput.
static float3 giScatterResponse(float3 p, float3 n, float3 wi, GiPortalGuide guide, GiScatter scatter,
								thread float &pdf) {
	pdf = giContinuationPdf(p, n, wi, guide);
	if (!GI_HAS_CONDUCTORS || scatter.strength <= 0)
		return 1;
	float specPdf = 0;
	float3 spec = scatter.alpha > 0 ? giConductorResponse(n, scatter.view, wi, scatter.albedo, scatter.alpha, specPdf)
									: float3(0);
	pdf = mix(pdf, specPdf, scatter.strength);
	return mix(scatter.albedo, spec, scatter.strength);
}
static float3 giGuidedDirection(float3 p, float3 normal, float2 sample, GiPortalGuide guide, thread float &pdf,
                                thread float &weight) {
	if (!GI_HAS_APERTURES || guide.mix <= 0) {
		float3 d = giCosineSample(normal, sample);
		pdf = max(dot(normal, d), 0.0) / GI_PI;
		weight = 1;
		return d;
	}
	float3 d;
	if (sample.x < guide.mix) {
		uint u = (guide.axis + 1) % 3, v = (guide.axis + 2) % 3;
		float3 target = guide.center;
		target[u] += (sample.x / guide.mix - .5) * guide.span.x;
		target[v] += (sample.y - .5) * guide.span.y;
		d = normalize(target - p);
	} else {
		sample.x = (sample.x - guide.mix) / (1 - guide.mix);
		d = giCosineSample(normal, sample);
	}
	pdf = giContinuationPdf(p, normal, d, guide);
	weight = max(dot(normal, d), 0.0) / (GI_PI * max(pdf, 1e-20));
	return d;
}
static float giMis(float a, float b) {
	float m = max(a, b);
	if (m <= 0)
		return 0;
	a /= m;
	b /= m;
	return a * a / (a * a + b * b);
}
// Compare three path constructions in a common measure.
static float giMis3(float a,float b,float c) {
	if (!GI_HAS_LIGHT_PATHS) return giMis(a,b);
	float m=max(a,max(b,c));
	if (m<=0) return 0;
	float3 pdf=float3(a,b,c)/m;
	return pdf.x*pdf.x/dot(pdf,pdf);
}
// Side offsets share the otherwise unused power.w. Minecraft fluid levels are ninths
// of a block. The same clipped rectangle drives both explicit and BSDF-hit PDFs.
static float giSideBase(GiLight l, uint face) {
	uint slot = face < 2 ? face : face - 2;
	return float((uint(l.power.w) >> (slot * 4)) & 15u) / 9.0;
}
static float giFaceArea(GiLight l, uint face) {
	return face / 2 == 1 ? 1.0 : l.position.w - giSideBase(l, face);
}
static uint giVisibleFaces(GiLight l, float3 p) {
	uint mask = uint(l.distribution.w), visible = 0;
	for (uint face = 0; face < 6; face++)
		if (mask & (1u << face)) {
			uint axis = face / 2;
			float sign = (face & 1u) ? 1.0 : -1.0;
			if ((p[axis] - l.position[axis]) * sign > .5 * (axis == 1 ? l.position.w : 1.0))
				visible |= 1u << face;
		}
	return visible;
}
static float3 giFaceNormal(uint face) {
	float3 n = 0;
	n[face / 2] = (face & 1u) ? 1.0 : -1.0;
	return n;
}
// Packed tables store the cumulative probability of an 8x8 partition in sprite
// space. Per-face metadata supplies the CDF only for full, isometric sprite mappings.
static uint giFaceDistribution(GiLight l, uint face, GiGrid cells, thread const GiLightSampler &sampler,
                               thread GiDetail &m) {
	if (!(uint(l.power.w) & 65536u)) return 0;
	float id = cells[uint(l.distribution.z)].faces[face].w;
	if (id < 2) return 0;
	m = sampler.details[uint(id)-2];
	uint header = uint(m.mean.w);
	return header ? sampler.texels[header-1] : 0;
}
static float giTileDensity(uint id, device const float *cdf) {
	return 64.0*(cdf[id]-(id>0 ? cdf[id-1] : 0.0));
}
static float2 giEmitterPoint(float2 random, uint axis, GiDetail m, device const float *cdf, thread float &density) {
	uint low = 0, high = 63;
	while (low < high) {
		uint mid = (low+high)/2;
		if (cdf[mid] <= random.x) low = mid+1; else high = mid;
	}
	float before = low ? cdf[low-1] : 0;
	density = 64.0*(cdf[low]-before);
	float2 jitter = float2(min((random.x-before)*64.0/density,0.99999994),random.y);
	float2 uv = (float2(low & 7u, low >> 3u)+jitter)/8.0-.5;
	uint a = (axis+1)%3, b = (axis+2)%3;
	return float2(dot(uv,float2(m.u[a],m.v[a])),dot(uv,float2(m.u[b],m.v[b])));
}
// Sample the same exposed face parameterization for direct and light-launched paths.
static float3 giEmitterPosition(GiLight l, uint face, float2 sample, GiGrid cells, thread const GiLightSampler &sampler,
                                thread float &pointDensity) {
	uint axis=face/2u, u=(axis+1u)%3u, v=(axis+2u)%3u;
	float3 normal=giFaceNormal(face), extent=float3(1,l.position.w,1), pos=l.position.xyz;
	pos[axis]+=normal[axis]*extent[axis]*.5;
	if (axis!=1) { pos.y+=.5*giSideBase(l,face); extent.y=giFaceArea(l,face); }
	GiDetail m;
	uint table=giFaceDistribution(l,face,cells,sampler,m);
	float2 point=table ? giEmitterPoint(sample,axis,m,reinterpret_cast<device const float *>(sampler.texels)+table-1,pointDensity)
	                   : sample-.5;
	pos[u]+=point.x*extent[u]; pos[v]+=point.y*extent[v];
	return pos;
}
static float giLaunchedAreaPdf(GiLight l,uint face,float pointDensity) {
	return l.areaDistribution.y*pointDensity/(float(popcount(uint(l.distribution.w)))*giFaceArea(l,face));
}
// Conditional face selection skips back-facing/covered faces. The same PDF is used
// when a cosine-sampled path hits an emitter, including on its terminal segment.
static float giAreaPdf(GiLight l, float3 p, float3 direction, float distance, float3 normal,float selection) {
	uint visible = giVisibleFaces(l, p), axis = abs(normal.x) > .5 ? 0 : abs(normal.y) > .5 ? 1 : 2;
	uint face = axis * 2 + (normal[axis] > 0 ? 1u : 0u);
	float cosine = dot(normal, -direction);
	if (!(visible & (1u << face)) || cosine <= 0)
		return 0;
	return selection * distance * distance / (float(popcount(visible)) * giFaceArea(l, face) * cosine);
}
// Evaluate the pack's emission mask at the actual sampled surface position for
// both estimators. Explicit samples and BSDF hits must see the same emitted radiance.
static float3 giAuthoredPower(device const GiCell &cell, float3 local, float3 normal, thread const GiLightSampler &sampler) {
	uint axis = abs(normal.x) > .5 ? 0 : abs(normal.y) > .5 ? 1 : 2;
	float id = cell.faces[axis*2 + uint(normal[axis] > 0)].w;
	if (id < 2) return 0;
	GiDetail m = sampler.details[uint(id)-2];
	if (!m.texture.w) return 0;
	float4 p = float4(local, 1);
	float2 uv = saturate(float2(dot(m.u, p), dot(m.v, p)));
	uint2 size = m.texture.yz, texel = min(uint2(uv*float2(size)), size-1);
	uint index = texel.x + size.x*texel.y;
	uint mask = sampler.texels[m.texture.w-1 + index/4];
	float intensity = float((mask >> (8*(index%4))) & 255u)/255.0;
	return intensity * cell.sky.w * giTexturedMaterial(cell, normal, local, sampler.details, sampler.texels);
}
static float3 giEmitterPower(GiLight light, float3 position, float3 normal, GiGrid cells, thread const GiLightSampler &sampler) {
	if ((uint(light.power.w) & 65536u) == 0) return light.power.rgb;
	return giAuthoredPower(cells[uint(light.distribution.z)],position-floor(light.position.xyz),normal,sampler);
}
// A binary search by cell index avoids a per-hit loop over all emitters.
static float3 giHitEmission(uint cell, float3 origin, float3 receiverNormal, float3 direction, float distance, float3 normal, float bsdfPdf,
                            thread const GiLightSampler &sampler, GiGrid cells, float previousCameraAreaPdf) {
	device const GiLight *lights=sampler.lights;
	uint count=sampler.counts.x;
	uint lo = 0, hi = count;
	while (lo < hi) {
		uint mid = (lo + hi) / 2;
		if (uint(lights[mid].distribution.z) < cell)
			lo = mid + 1;
		else
			hi = mid;
	}
	if (lo >= count || uint(lights[lo].distribution.z) != cell || lights[lo].distribution.w == 0)
		return 0;
	GiLight l = lights[lo];
	float3 hit = origin + distance*direction;
	float pdf = giAreaPdf(l, origin, direction, distance, normal,giEmitterProbability(origin,receiverNormal,l,sampler));
	if (pdf <= 0)
		return 0;
	uint axis = abs(normal.x)>.5 ? 0 : abs(normal.y)>.5 ? 1 : 2;
	GiDetail m;
	uint hitFace=axis*2+uint(normal[axis]>0);
	float pointDensity=1;
	uint table = giFaceDistribution(l,hitFace,cells,sampler,m);
	if (table) {
		float4 local = float4(hit-floor(l.position.xyz),1);
		uint2 tile = min(uint2(saturate(float2(dot(m.u,local),dot(m.v,local)))*8.0),uint2(7));
		pointDensity=giTileDensity(tile.x+tile.y*8u,reinterpret_cast<device const float *>(sampler.texels)+table-1);
		pdf*=pointDensity;
	}
	float3 power = giEmitterPower(l, hit, normal, cells, sampler);
#if defined(GI_AREA_NEE_ONLY)
	return 0; // Independent test estimator: direct-light samples carry all emission.
#elif defined(GI_AREA_BSDF_ONLY)
	return power * (GI_PI * GI_SURFACE_POWER);
#else
	float launched=GI_HAS_LIGHT_PATHS && previousCameraAreaPdf>0 ? giLaunchedAreaPdf(l,hitFace,pointDensity)*max(dot(receiverNormal,direction),0.)/(GI_PI*previousCameraAreaPdf) : 0;
	return power * (GI_PI * GI_SURFACE_POWER * (bsdfPdf < 0 ? 1.0 : giMis3(bsdfPdf,pdf,launched)));
#endif
}
// Unoccluded contribution of one sampled source. Area/point selection and MIS
// weights are included before choosing which candidate receives a visibility ray.
// Competing area density carried by a camera subpath reaching a diffuse surface.
// A zero value means the light-launched strategy does not cover this vertex.
struct GiLightVertex { float4 surface, outgoing; float2 eyeDensities; float2 padding; };
struct GiLightVertexPool {
	GiLightVertex vertices[1024];
	uint bounds[3][17];
	uint order[3][1024];
};
static_assert(sizeof(GiLightVertexPool) == 61648, "light vertex pool ABI");
// Build one compact projection along each coordinate axis. A cardinal receiver
// can only receive energy from vertices on its side of the plane. Keep its own
// slice to include coplanar boundaries and use all valid vertices for other normals.
kernel void gi_sort_light_vertices(device GiLightVertexPool &pool [[buffer(25)]],
                                   constant GiPixelParams &p [[buffer(3)]],
                                   uint lane [[thread_index_in_threadgroup]],
                                   uint3 group [[threadgroup_position_in_grid]]) {
	uint axis=group.x;
	threadgroup atomic_uint cursor[16];
	if (lane<16) atomic_store_explicit(&cursor[lane],0u,memory_order_relaxed);
	threadgroup_barrier(mem_flags::mem_threadgroup);
	uint bins[8];
	for (uint k=0;k<8;k++) {
		uint id=lane+128*k;
		GiLightVertex v=pool.vertices[id];
		uint bin=clamp(int(floor(v.surface[axis]*16./p.grid.w)),0,15);
		bins[k]=v.outgoing.w>0 && any(v.outgoing.rgb>0) ? bin : 16;
		if (bins[k]<16) atomic_fetch_add_explicit(&cursor[bin],1u,memory_order_relaxed);
	}
	threadgroup_barrier(mem_flags::mem_threadgroup);
	if (!lane) {
		uint prefix=0;
		for(uint i=0;i<16;i++) {
			pool.bounds[axis][i]=prefix;
			uint count=atomic_load_explicit(&cursor[i],memory_order_relaxed);
			atomic_store_explicit(&cursor[i],prefix,memory_order_relaxed);
			prefix+=count;
		}
		pool.bounds[axis][16]=prefix;
	}
	threadgroup_barrier(mem_flags::mem_threadgroup);
	for (uint k=0;k<8;k++) if (bins[k]<16) {
		uint rank=atomic_fetch_add_explicit(&cursor[bins[k]],1u,memory_order_relaxed);
		pool.order[axis][rank]=lane+128*k;
	}
}
struct GiDirectSample {
	float3 value, direction;
	float distance, core;
	uint shadowBit; // deterministic single-source visibility; area and reservoir samples leave this zero
};
static GiDirectSample giStaticProposal(float3 p, float3 n, thread const GiLightSampler &sampler,
                                       bool area, GiPortalGuide guide, thread uint &rng, GiGrid cells, GiScatter scatter, GiSamplePixel sample, float cameraAreaPdf, bool unpaired = false) {
	uint count=sampler.counts.x;
	if(!count)return {};
	device const GiLight *lights=sampler.lights;
	float2 choice=sample.active ? giLightPair(sample,1u) : float2(0);
	float u=sample.active?choice.x:giRandom(rng);
	uint lo=0;
	GiLight l;
	float selection;
	if (sampler.counts.y) {
		device const GiLightBin *bins=giReceiverBins(p,n,sampler);
		uint hi=sampler.counts.y-1;
		while(lo<hi){uint mid=(lo+hi)/2;if(bins[mid].cdf<u)lo=mid+1;else hi=mid;}
		GiLightBin bin=bins[lo];
		u=sample.active?choice.y:giRandom(rng);
		lo=bin.first;hi=lo+bin.count-1;
		while(lo<hi){uint mid=(lo+hi)/2;if(sampler.references[mid].cdf<u)lo=mid+1;else hi=mid;}
		l=lights[sampler.references[lo].index];
		selection=bin.probability*l.areaDistribution.z;
	} else {
		uint hi=count-1;
		while(lo<hi) {
			uint mid=(lo+hi)/2;
			float cdf=area?lights[mid].areaDistribution.x:lights[mid].distribution.x;
			if(cdf<u)lo=mid+1;else hi=mid;
		}
		l=lights[lo];
		selection=area?l.areaDistribution.y:l.distribution.y;
	}
	float3 pos = l.position.xyz, normal = 0;
	uint visible = 0, selectedFace=0;
	float faceArea = 1, pointDensity = 1;
	bool surface = area && l.distribution.w > 0;
	if (surface) {
#ifdef GI_AREA_BSDF_ONLY
		return {};
#endif
		visible = giVisibleFaces(l, p);
		uint faces = popcount(visible);
		if (faces == 0)
			return {};
		float pick=sample.active?giLightPair(sample,2u).x:giRandom(rng);
		uint choice = min(uint(pick * faces), faces - 1), face = 0;
		for (uint i = 0; i < 6; i++)
			if (visible & (1u << i)) {
				if (choice == 0) {
					face = i;
					break;
				}
				choice--;
			}
		selectedFace=face;
		normal=giFaceNormal(face); faceArea=giFaceArea(l,face);
		float2 uv=sample.active ? giLightPair(sample,3u) : float2(giRandom(rng),giRandom(rng));
		pos=giEmitterPosition(l,face,uv,cells,sampler,pointDensity);
	} else if (l.position.w > 0) {
		float3 d = p - pos;
		uint axis = abs(d.x) > abs(d.y) ? 0 : 1;
		axis = abs(d[axis]) > abs(d.z) ? axis : 2;
		pos[axis] += copysign((axis == 1 ? l.position.w : 1.0) * .5 + .001, d[axis]);
	}
	float3 d = pos - p;
	float d2 = dot(d, d), dist = sqrt(d2);
	if (dist < .004)
		return {};
	float3 direction = d / dist;
	float cosine = max(dot(n, direction), 0.0);
	if (cosine <= 0)
		return {};
	float pdf = 0, weight = 1, continuationPdf;
	float3 response=giScatterResponse(p,n,direction,guide,scatter,continuationPdf);
	if (surface) {
		float cosLight = dot(normal, -direction);
		if (cosLight <= 0)
			return {};
		pdf = selection * pointDensity * d2 / (float(popcount(visible)) * faceArea * cosLight);
#ifndef GI_AREA_NEE_ONLY
		float launched=GI_HAS_LIGHT_PATHS && cameraAreaPdf>0 ? giLaunchedAreaPdf(l,selectedFace,pointDensity)*cosine/(GI_PI*cameraAreaPdf) : 0;
		if (!unpaired) weight = giMis3(pdf,continuationPdf,launched);
#endif
	}
	float3 emitted = surface ? giEmitterPower(l,pos,normal,cells,sampler) : l.power.rgb;
	float scale = surface ? GI_SURFACE_POWER*cosine*weight/max(pdf,1e-20) : cosine/(max(d2,.25)*max(selection,1e-12));
	if (GI_HAS_LIGHT_PATHS && !surface && l.position.w==0 && cameraAreaPdf>0) {
		float lightAreaPdf=l.areaDistribution.y*cosine/(4*GI_PI*d2);
		scale*=giMis(selection*cameraAreaPdf,lightAreaPdf);
	}
	return {response*emitted*scale,direction,dist,0,count==1 && !surface ? 0x8000u : 0u};
}
struct GiShadowEdit {
	constant GiChanges *bounds;
	bool crosses;
};
static float3 giLightVisibility(float3 origin, float3 direction, float distance, float core, GiAcceleration scene,
                                 device const GiActorArgs &actors, GiGrid cells, uint side, constant GiAbsorbers &absorbers,
                                 intersection_function_table<triangle_data, instancing> alpha, uint marker, thread uint *actorShadow,
                                 thread GiShadowEdit *edit = nullptr) {
	// The segment matters on either side of a change: a newly closed
	// shutter shadows it, while removing that shutter reveals the light.
	if (edit && !edit->crosses) {
		float2 interval = float2(.001,distance);
		for (uint axis=0; axis<3; axis++) {
			float d = direction[axis];
			interval = giClipSlab(interval,origin[axis],abs(d)<1e-8 ? 0 : 1./d,
			                      edit->bounds->minimum[axis],edit->bounds->maximum[axis]);
		}
		edit->crosses = interval.y > interval.x;
	}
	GiIntersector shadow;
	shadow.assume_geometry_type(geometry_type::triangle);
	shadow.accept_any_intersection(!GI_HAS_ACTORS || actors.info.y == 0 || (core == 0 && marker == 0));
	float end = max(.001, distance - .003);
	auto hit = shadow.intersect(ray(origin, direction, .001, end), scene, alpha);
	if (hit.type != intersection_type::none) {
		if (!GI_HAS_ACTORS || !actors.info.y || hit.instance_id != actors.info.x) return 0;
		if (hit.distance < distance - core) {
			if (actorShadow) *actorShadow |= marker;
			return 0;
		}
		// The frame's delta-light centre may lie inside its own torch, held object
		// or luminous body. Treat geometry inside the source core as part of this
		// finite emitter. Terrain still shadows right up to the source's centre.
		if (shadow.intersect(ray(origin, direction, max(.001, hit.distance - .001), end), scene, 1u, alpha).type != intersection_type::none) return 0;
	}
	return giTransmission(origin, direction, distance, cells, side, absorbers);
}
static float3 giDirectLights(float3 origin, float3 normal, GiAcceleration scene, GiGrid cells,
                             thread const GiLightSampler &sampler, constant GiPixelParams &p, GiPortalGuide guide, thread uint &rng,
                             constant GiAbsorbers &absorbers, intersection_function_table<triangle_data, instancing> alpha,
                             thread float *reactivity = nullptr, thread uint *actorShadow = nullptr, GiScatter scatter = {}, GiSamplePixel sample = {}, float cameraAreaPdf = 0,
                             thread GiShadowEdit *edit = nullptr) {
	GiDirectSample chosen = {};
	if (p.settings.w > .5)
		chosen = giStaticProposal(origin,normal,sampler,p.settings.w>1.5,guide,rng,cells,scatter,sample,cameraAreaPdf);
	float selected = dot(chosen.value,float3(.2126,.7152,.0722)), total = selected;
	if (!sampler.moving) {
		if (selected<=0) return 0;
		return chosen.value*giLightVisibility(origin,chosen.direction,chosen.distance,chosen.core,scene,*sampler.actors,cells,uint(p.grid.w),absorbers,alpha,selected == total ? chosen.shadowBit : 0u,actorShadow,edit);
	}
	constant ShadeDynLights &moving = *sampler.moving;
	float3 relative = origin + p.grid.xyz;
	uint2 candidates = shadeDlMask(moving,relative);
	// Up to two moving lights can be integrated exactly if there is no competing
	// placed-light sample. Otherwise a luminance-weighted reservoir combines the
	// placed-light estimate with every contributing dynamic light. Its reciprocal
	// selection probability preserves both the static MIS estimator and point lights.
	bool exact = selected<=0 && popcount(candidates.x)+popcount(candidates.y)<=2;
	float3 result = 0;
	for (uint word = 0; word < 2; word++) {
		uint mask = candidates[word];
		while (mask) {
			uint index = 32 * word + ctz(mask);
			mask &= mask - 1;
			constant ShadeDynLight &lamp = moving.lights[index];
			float3 localLamp = lamp.pos.xyz - p.grid.xyz;
			if (any(localLamp < 0) || any(localLamp >= p.grid.w)) continue;
			float3 offset = lamp.pos.xyz - relative;
			float d2 = dot(offset, offset), reach = lamp.pos.w, cutoff = max(reach - SHADE_DL_CUT, 0.0);
			if (d2 >= cutoff * cutoff || d2 < 1e-8) continue;
			float distance = sqrt(d2);
			float3 direction = offset / distance;
			float cosine = max(dot(normal, direction), 0.0);
			float level = saturate((reach - max(distance, lamp.shape.x)) / 15.0);
			float unused;
			float3 response=giScatterResponse(origin,normal,direction,guide,scatter,unused);
			float3 value = response * lamp.color.rgb * p.moving.rgb * (moving.params.y * shadeDlCurve(level) * cosine * saturate(cutoff - distance));
			float weight = dot(value, float3(.2126, .7152, .0722));
			if (weight <= 0) continue;
			if (reactivity) *reactivity = max(*reactivity, lamp.shape.w * saturate(weight * 12.0));
			if (exact) {
				result += value * giLightVisibility(origin, direction, distance, min(.75, lamp.shape.x), scene, *sampler.actors, cells, uint(p.grid.w), absorbers, alpha, 1u << (index % 15u), actorShadow,edit);
			} else {
				total += weight;
				if (selected<=0 || giRandom(rng)*total < weight) {
					selected = weight;
					chosen = {value,direction,distance,min(.75,lamp.shape.x),1u << (index % 15u)};
				}
			}
		}
	}
	if (exact || selected<=0) return result;
	return chosen.value * (total/selected) *
		giLightVisibility(origin,chosen.direction,chosen.distance,chosen.core,scene,*sampler.actors,cells,uint(p.grid.w),absorbers,alpha,selected == total ? chosen.shadowBit : 0u,actorShadow,edit);
}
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
static float3 giRelayBoundsPoint(float packed) {
	uint v = uint(packed);
	return float3(v & 127u, (v >> 7) & 127u, (v >> 14) & 127u);
}
static bool giHitsRelayBounds(float3 origin, float3 d, float3 lo, float3 hi) {
	bool3 parallel = abs(d) < 1e-7;
	if (any(parallel & ((origin < lo) | (origin > hi))))
		return false;
	float3 inverse = 1.0 / select(d, float3(1), parallel);
	float3 a = (lo - origin) * inverse, b = (hi - origin) * inverse;
	float3 enter = select(min(a, b), float3(-INFINITY), parallel);
	float3 exit = select(max(a, b), float3(INFINITY), parallel);
	return min(exit.x, min(exit.y, exit.z)) >= max(0.0, max(enter.x, max(enter.y, enter.z)));
}
// A delta sun and an ideal mirror have zero probability under ordinary diffuse
// continuation. A cardinal mirror has at most three possible connections. Sample
// one surviving direction, test the actual mirror texel and trace the second
// segment to the sun. There is no competing finite-area technique for this path.
template <typename Exterior = GiLocalScene>
static float3 giRelayedSun(float3 origin, float3 n, GiScatter scatter, GiAcceleration scene, device const ushort *faces,
						   GiGrid cells, thread const GiLightSampler &sampler, constant GiPixelParams &p,
						   device const GiGeometry *geometry, thread uint &rng, constant GiAbsorbers &absorbers,
						   intersection_function_table<triangle_data, instancing> alpha, Exterior outer = {}) {
	if (!GI_HAS_CONDUCTORS || p.conductor.x <= 0 || p.conductor.w == 0 || !any(p.sun.rgb > 0) ||
		(scatter.strength >= 1 && scatter.alpha == 0))
		return 0;
	float3 sun = p.lightDir.xyz, lo = giRelayBoundsPoint(p.conductor.y), hi = giRelayBoundsPoint(p.conductor.z),
		   weights = 0;
	uint mask = uint(p.conductor.w);
	for (uint k = 0; k < 3; k++) {
		uint bit = 1u << (2 * k + (sun[k] > 0));
		if ((mask & bit) == 0 || abs(sun[k]) < 1e-5)
			continue;
		float3 d = sun;
		d[k] = -d[k];
		float cosine = dot(n, d);
		if (cosine > 0 && giHitsRelayBounds(origin, d, lo, hi))
			weights[k] = cosine;
	}
	float sum = weights.x + weights.y + weights.z;
	if (sum <= 0)
		return 0;
	float sample = giRandom(rng) * sum;
	uint axis = sample < weights.x ? 0u : (sample < weights.x + weights.y ? 1u : 2u);
	float3 d = sun;
	d[axis] = -d[axis];
	float maxDist = giPathLength(outer, p.grid.w);
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	auto hit = trace.intersect(ray(origin, d, .001, maxDist), scene, alpha);
	if (hit.type == intersection_type::none || (GI_HAS_ACTORS && sampler.actors->info.y && hit.instance_id == sampler.actors->info.x))
		return 0;
	float3 normal;
	uint side = uint(p.grid.w);
	uint model = 0;
	float2 plantUV = 1e10;
	uint cell = giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, side, normal, &model,
						  hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
	float3 materialNormal = normal;
	if (cells[cell].albedo.w == 3 && dot(normal, -d) <= 0)
		normal = -normal;
	if (normal[axis] * sun[axis] <= 0)
		return 0;
	float3 world = origin + d * hit.distance;
	float3 block = float3(cell % side, (cell / side) % side, cell / (side * side));
	uint map = 0;
	float3 f0 = giTexturedMaterial(cells[cell], materialNormal, world - block, sampler.details, sampler.texels, &map,
								   model, plantUV);
	if ((map & 255u) != 255u || (map >> 8) == 0)
		return 0;
	float3 toSky = world + normal * .002;
	trace.accept_any_intersection(true);
	if (trace.intersect(ray(toSky, sun, .001, maxDist), scene, alpha).type != intersection_type::none ||
	    giOuterHit(outer,toSky,sun,side,maxDist).distance > 0)
		return 0;
	float visibility = giExteriorVisibility(toSky, sun, cells, side);
	float3 transmittance = giTransmission(origin, d, hit.distance, cells, side, absorbers) *
						   giTransmission(toSky, sun, maxDist, cells, side, absorbers);
	float unused;
	float3 response =
		scatter.strength > 0 ? giScatterResponse(origin, n, d, GiPortalGuide{}, scatter, unused) : float3(1);
	return response * p.sun.rgb * giConductorFresnel(f0, abs(sun[axis])) * transmittance *
		   (sum * visibility * p.conductor.x * float(map >> 8) / 255.0);
}
// A point source reflected in a planar mirror has a virtual image at its
// reflected position. The incident intensity obeys the inverse square of the
// complete path. A projection into the physical mirror and two visibility
// tests enforce its finite footprint and any intervening occluders.
struct GiReflectedPoint {
	float3 position, power;
	float reach, core, inverseProbability;
	bool moving;
};
static GiReflectedPoint giChooseMirrorPoint(float3 origin, thread const GiLightSampler &sampler,
											constant GiPixelParams &p, thread uint &rng) {
	device const uint *table = sampler.mirrorLights;
	uint placed = p.settings.w > .5 ? table[1] : 0;
	uint2 mask = sampler.moving ? shadeDlMask(*sampler.moving, origin + p.grid.xyz) : uint2(0);
	uint low = popcount(mask.x), dynamic = low + popcount(mask.y);
	if (!(placed | dynamic))
		return {};
	float classes = placed && dynamic ? 2.0 : 1.0;
	if (placed && (!dynamic || giRandom(rng) < .5)) {
		uint selected = min(uint(giRandom(rng) * placed), placed - 1);
		GiLight l = sampler.lights[table[table[2] + selected]];
		return {l.position.xyz, l.power.rgb, 0, 0, classes * placed, false};
	}
	uint rank = min(uint(giRandom(rng) * dynamic), dynamic - 1);
	uint word = rank < low ? 0u : 1u, bits = mask[word];
	if (word)
		rank -= low;
	for (uint i = 0; i < rank; i++)
		bits &= bits - 1;
	constant ShadeDynLight &lamp = sampler.moving->lights[32 * word + ctz(bits)];
	if (any(lamp.pos.xyz - p.grid.xyz < 0) || any(lamp.pos.xyz - p.grid.xyz >= p.grid.w))
		return {};
	return {lamp.pos.xyz - p.grid.xyz,
			lamp.color.rgb * p.moving.rgb * sampler.moving->params.y,
			lamp.pos.w,
			lamp.shape.x,
			classes * dynamic,
			true};
}
struct GiMirrorConnection {
	float3 direction, value;
	float distance;
	uint face;
};
static GiMirrorConnection giMirrorCandidate(float3 origin, float3 n, GiScatter scatter, GiReflectedPoint lamp,
											uint plane, uint rect) {
	uint face = plane & 7u, axis = face / 2, u = (axis + 1) % 3, v = (axis + 2) % 3;
	float coord = float(plane >> 3), sign = (face & 1) ? 1.0 : -1.0;
	if ((origin[axis] - coord) * sign <= .001 || (lamp.position[axis] - coord) * sign <= .001)
		return {};
	float3 virtualPos = lamp.position;
	virtualPos[axis] = 2 * coord - virtualPos[axis];
	float3 connection = virtualPos - origin;
	float t = (coord - origin[axis]) / connection[axis];
	float3 target = origin + t * connection;
	uint4 bounds = uint4(rect, rect >> 7, rect >> 14, rect >> 21) & 127u;
	if (target[u] < bounds.x || target[u] >= bounds.z || target[v] < bounds.y || target[v] >= bounds.w)
		return {};
	float dist = length(connection);
	float3 direction = connection / dist;
	float cosine = dot(n, direction);
	if (cosine <= 0)
		return {};
	float gain;
	if (lamp.moving) {
		float remaining = lamp.reach - SHADE_DL_CUT - dist;
		if (remaining <= 0)
			return {};
		float level = saturate((lamp.reach - max(dist, lamp.core)) / 15.0);
		gain = shadeDlCurve(level) * saturate(remaining);
	} else
		gain = 1.0 / max(dist * dist, .25);
	float unused;
	float3 response = giScatterResponse(origin, n, direction, GiPortalGuide{}, scatter, unused);
	return {direction, lamp.power * response * (cosine * gain), t * dist, face};
}
static float3 giRelayedPoint(float3 origin, float3 n, GiScatter scatter, GiAcceleration scene,
							 device const ushort *faces, GiGrid cells, thread const GiLightSampler &sampler,
							 constant GiPixelParams &p, device const GiGeometry *geometry, thread uint &rng,
							 constant GiAbsorbers &absorbers,
							 intersection_function_table<triangle_data, instancing> alpha,
							 thread float *movingReactivity = nullptr) {
	if (!GI_HAS_MIRROR_POINTS || p.conductor.x <= 0 || !sampler.mirrorLights ||
		(scatter.strength >= 1 && scatter.alpha == 0))
		return 0;
	device const uint *table = sampler.mirrorLights;
	uint planes = table[0];
	if (!planes)
		return 0;
	GiReflectedPoint lamp = giChooseMirrorPoint(origin, sampler, p, rng);
	if (lamp.inverseProbability <= 0 || !any(lamp.power > 0))
		return 0;
	uint count = min(planes, 8u);
	float shift = count == planes ? 0.0 : giRandom(rng);
	GiMirrorConnection chosen = {};
	float selected = 0, total = 0;
	for (uint i = 0; i < count; i++) {
		// At most eight rectangles per vertex. Every stored plane has equal
		// inclusion probability even when the plane count exceeds the budget.
		uint which = min(uint((i + shift) * float(planes) / float(count)), planes - 1);
		GiMirrorConnection c = giMirrorCandidate(origin, n, scatter, lamp, table[4 + 2 * which], table[5 + 2 * which]);
		float weight = dot(c.value, float3(.2126, .7152, .0722));
		if (weight <= 0)
			continue;
		total += weight;
		if (selected == 0 || giRandom(rng) * total < weight) {
			chosen = c;
			selected = weight;
		}
	}
	if (selected <= 0)
		return 0;
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	auto hit = trace.intersect(ray(origin, chosen.direction, .001, chosen.distance + .004), scene, alpha);
	if (hit.type == intersection_type::none || abs(hit.distance - chosen.distance) > .002 ||
		(GI_HAS_ACTORS && sampler.actors->info.y && hit.instance_id == sampler.actors->info.x))
		return 0;
	float3 materialNormal;
	uint side = uint(p.grid.w);
	uint model = 0;
	float2 plantUV = 1e10;
	uint cell = giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, side, materialNormal,
						  &model, hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
	float3 normal = materialNormal;
	if (cells[cell].albedo.w == 3 && dot(normal, -chosen.direction) <= 0)
		normal = -normal;
	if (dot(normal, giFaceNormal(chosen.face)) < .99)
		return 0;
	float3 point = origin + chosen.direction * hit.distance;
	float3 block = float3(cell % side, (cell / side) % side, cell / (side * side));
	uint map = 0;
	float3 f0 = giTexturedMaterial(cells[cell], materialNormal, point - block, sampler.details, sampler.texels, &map,
								   model, plantUV);
	if ((map & 255u) != 255u || (map >> 8) == 0)
		return 0;
	float3 start = point + normal * .002, second = lamp.position - start;
	float remaining = length(second);
	if (remaining <= .003)
		return 0;
	float3 visibility = giLightVisibility(start, second / remaining, remaining, min(.75f, lamp.core), scene,
										  *sampler.actors, cells, side, absorbers, alpha, 0u, nullptr);
	visibility *= giTransmission(origin, chosen.direction, hit.distance, cells, side, absorbers);
	float3 result = chosen.value * visibility * giConductorFresnel(f0, abs(dot(chosen.direction, normal))) *
					(lamp.inverseProbability * float(planes) / float(count) * total / selected * p.conductor.x *
					 float(map >> 8) / 255.0);
	if (movingReactivity && lamp.moving)
		*movingReactivity = max(*movingReactivity, saturate(dot(result, float3(.2126, .7152, .0722))));
	return result;
}

// Return the product of BRDF and cosine divided by the selected mixture PDF.
static float3 giSampleScatter(float3 origin, float3 n, GiPortalGuide aperture, GiScatter scatter, float2 uv,
							  thread uint &rng, thread float3 &direction, thread float &pdf) {
	float weight;
	if (!GI_HAS_CONDUCTORS || scatter.strength <= 0) {
		direction = giGuidedDirection(origin, n, uv, aperture, pdf, weight);
		return weight;
	}
	bool specular = scatter.strength >= 1 || giRandom(rng) < scatter.strength;
	if (specular && scatter.alpha == 0) {
		direction = reflect(-scatter.view, n);
		pdf = -1; // A singular event has no competing finite-area density.
		return giConductorFresnel(scatter.albedo, dot(n, scatter.view));
	}
	direction = specular ? giConductorSample(n, scatter.view, scatter.alpha, uv)
						 : giGuidedDirection(origin, n, uv, aperture, pdf, weight);
	float3 response = giScatterResponse(origin, n, direction, aperture, scatter, pdf);
	return pdf > 0 ? response * (max(dot(n, direction), 0.0) / (GI_PI * pdf)) : float3(0);
}
// Opaque blocks and baked cardinal faces have a signed, diffuse surface.
static bool giSupportsLightVertex(device const GiCell &cell) {
	return cell.albedo.w == 1 || (cell.albedo.w == 2 && cell.faces[0].w >= 0);
}
// A point chosen uniformly on a window projects along the sun direction onto a
// lit diffuse surface. Convert the window's projected area to receiver solid angle.
// The BSDF estimator evaluates this same density only after its sun ray proves visibility.
static float giSolarPatchPdf(GiPortalGuide window, float3 hit, float3 normal, float3 toHit, float distance, float3 sun) {
	if (!GI_HAS_APERTURES || window.span.x == 0) return 0;
	uint axis = window.axis, u = (axis+1)%3, v = (axis+2)%3;
	float t = (window.center[axis] - hit[axis]) / sun[axis];
	float3 at = hit + t*sun - window.center;
	float sourceCos = dot(normal,sun), viewCos = dot(normal,-toHit);
	if (t <= .001 || abs(at[u]) > .5*window.span.x || abs(at[v]) > .5*window.span.y || sourceCos <= 0 || viewCos <= 0) return 0;
	return sourceCos*distance*distance / (window.span.x*window.span.y*abs(sun[axis])*viewCos);
}
// Uniform strata are shared across receivers, with fresh jitter every world frame.
// The donor ray and its sun visibility depend only on the opening and the scene.
struct GiSolarSample {
	float4 atFace, incoming;
};
static GiSolarSample giCachedSolar(GiPortalGuide window, device const GiSolarSample *samples, float mode, thread uint &rng) {
	uint count = 1u << (2u * (uint(mode) - 1u));
	uint sample = min(uint(giRandom(rng) * count), count - 1u);
	return samples[window.index * count + sample];
}
template <typename Exterior>
static GiSolarSample giSolarDonor(GiPortalGuide window, float2 uv, GiAcceleration scene, device const ushort *faces,
                                  GiGrid cells, device const GiDetail *details, device const uint *texels,
                                  device const GiActorArgs &actors, constant GiPixelParams &p,
                                  device const GiGeometry *geometry, constant GiAbsorbers &absorbers,
                                  intersection_function_table<triangle_data, instancing> alpha, Exterior outer) {
	uint axis=window.axis, side=uint(p.grid.w);
	float3 sun=p.lightDir.xyz, target=window.center;
	target[(axis+1)%3] += (uv.x-.5)*window.span.x;
	target[(axis+2)%3] += (uv.y-.5)*window.span.y;
	float limit=giPathLength(outer,p.grid.w);
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	auto donor=trace.intersect(ray(target,-sun,.001,limit),scene,alpha);
	if (donor.type==intersection_type::none || (GI_HAS_ACTORS && actors.info.y && donor.instance_id==actors.info.x)) return {};
	float3 materialNormal;
	uint model = 0;
	uint index=giHitCell(donor.primitive_id,donor.geometry_id,geometry[donor.instance_id],faces,side,materialNormal,&model);
	float3 normal = model && dot(materialNormal,sun) < 0 ? -materialNormal : materialNormal;
	if (!giSupportsLightVertex(cells[index]) || dot(normal,sun)<=0) return {};
	float3 at=target-sun*donor.distance;
	float3 block=float3(index%side,(index/side)%side,index/(side*side));
	uint conductor=0;
	float3 albedo=giTexturedMaterial(cells[index],materialNormal,at-block,details,texels,GI_HAS_CONDUCTORS ? &conductor : nullptr,model);
	if ((GI_HAS_CONDUCTORS && p.conductor.x>0 && (conductor>>8)!=0) || !any(albedo>0)) return {};
	trace.accept_any_intersection(true);
	if (trace.intersect(ray(target,sun,.001,limit),scene,alpha).type!=intersection_type::none ||
	    giOuterHit(outer,target,sun,side,limit).distance>0) return {};
	float3 donorOrigin=at+normal*.002;
	float exterior=giExteriorVisibility(donorOrigin,sun,cells,side);
	float3 transmission=giTransmission(donorOrigin,sun,limit,cells,side,absorbers);
	uint faceAxis=abs(normal.x)>.5 ? 0 : abs(normal.y)>.5 ? 1 : 2;
	uint face=2*faceAxis+uint(normal[faceAxis]>0);
	return {float4(at,face+1u),float4(albedo*p.sun.rgb*transmission*(exterior*dot(normal,sun)),0)};
}
static float3 giConnectSolar(GiSolarSample sample, float3 receiver, float3 receiverNormal, GiPortalGuide window,
                             GiPortalGuide continuation, GiAcceleration scene, GiGrid cells, constant GiPixelParams &p,
                             constant GiAbsorbers &absorbers, intersection_function_table<triangle_data, instancing> alpha) {
	if (sample.atFace.w==0) return 0;
	float3 delta=sample.atFace.xyz-receiver;
	float distance=length(delta);
	if (distance<.01) return 0;
	float3 direction=delta/distance, normal=giFaceNormal(uint(sample.atFace.w)-1u);
	float cosine=dot(direction,receiverNormal);
	float pdf=giSolarPatchPdf(window,sample.atFace.xyz,normal,direction,distance,p.lightDir.xyz);
	if (cosine<=0 || pdf<=0) return 0;
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	trace.accept_any_intersection(true);
	if (trace.intersect(ray(receiver,direction,.001,distance-.003),scene,alpha).type!=intersection_type::none) return 0;
	float weight=giMis(pdf,giContinuationPdf(receiver,receiverNormal,direction,continuation));
	return sample.incoming.xyz*giTransmission(receiver,direction,distance,cells,uint(p.grid.w),absorbers)*(cosine*weight/(GI_PI*pdf));
}
kernel void gi_solar_donors(
    GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]],
    device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    device const GiGeometry *geometry [[buffer(8)]], intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], device const uint *portals [[buffer(15)]],
    primitive_acceleration_structure outerTree [[buffer(16), function_constant(GI_HAS_REMOTE)]],
    device const uint *outerData [[buffer(17), function_constant(GI_HAS_REMOTE)]],
    constant GiFarParams &outerParams [[buffer(18), function_constant(GI_HAS_REMOTE)]],
    device const GiActorArgs &actors [[buffer(21)]], device GiSolarSample *samples [[buffer(24)]], uint i [[thread_position_in_grid]]) {
	uint bits=clamp(uint(p.sun.w)-1u,3u,5u), sideLength=1u<<bits;
	uint side=uint(p.grid.w), key=portals[2u*(side*side*side/64u)+(i>>(2u*bits))];
	GiPortalGuide window=giDecodePortal(key);
	if (p.lightDir[window.axis] * ((key & (1u<<23)) ? 1.0 : -1.0) <= 0) { samples[i] = {}; return; }
	uint rng=giHash(i ^ giHash(p.control.z+1));
	float2 jitter=float2(giRandom(rng),giRandom(rng));
	float2 uv=(float2(i & (sideLength-1u),(i >> bits) & (sideLength-1u))+jitter)/float(sideLength);
	GiGrid cells=giGrid(cellStorage);
	if (GI_HAS_REMOTE) {
		GiOuterScene outer{outerTree,outerData,outerParams.info.x,outerParams.info.y,p.grid.xyz-outerParams.origin.xyz};
		samples[i]=giSolarDonor(window,uv,scene,faces,cells,details,texels,actors,p,geometry,absorbers,alpha,outer);
	} else {
		samples[i]=giSolarDonor(window,uv,scene,faces,cells,details,texels,actors,p,geometry,absorbers,alpha,GiLocalScene{});
	}
}
// Launch from the global flux distribution. Points emit into a uniform sphere.
// An exposed area emitter samples its texture and a cosine hemisphere. Convert
// the sampled direction to density per unit area on its first diffuse surface.
kernel void gi_light_vertices(
    GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]],
    device const uint *storage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    device const GiLight *lights [[buffer(4)]], constant uint4 &counts [[buffer(6)]],
    device const GiLightBin *bins [[buffer(12)]], device const GiLightReference *references [[buffer(13)]],
    device const uint *portals [[buffer(15)]], texture2d<half> skyEnvironment [[texture(22)]],
    device const GiGeometry *geometry [[buffer(8)]], intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], device const GiActorArgs &actors [[buffer(21)]],
    device GiLightVertex *vertices [[buffer(25)]], uint i [[thread_position_in_grid]]) {
	vertices[i]={};
	uint frame=giHash(p.control.z+1u), rng=giHash(frame ^ i);
	float pick=(float(i)+giRandom(rng))*(1./1024.);
	uint lo=0, hi=counts.x-1;
	while (lo<hi) { uint mid=(lo+hi)/2u; if (lights[mid].areaDistribution.x<pick) lo=mid+1u; else hi=mid; }
	GiLight light=lights[lo];
	GiGrid cells=giGrid(storage);
	GiLightSampler sampler{lights,bins,references,counts,details,texels,nullptr,skyEnvironment,portals,&actors,nullptr};
	bool area=light.position.w>0;
	float3 source=light.position.xyz, emitted=light.power.rgb, d;
	float sourcePdf=light.areaDistribution.y, cosLight=1, pointDensity=1;
	uint face=0;
	if (area) {
		uint mask=uint(light.distribution.w), facesExposed=popcount(mask);
		if (!facesExposed) return;
		uint rank=min(uint(giRandom(rng)*facesExposed),facesExposed-1u);
		while (rank--) mask&=mask-1u;
		face=ctz(mask);
		source=giEmitterPosition(light,face,float2(giRandom(rng),giRandom(rng)),cells,sampler,pointDensity);
		float3 sourceNormal=giFaceNormal(face);
		emitted=giEmitterPower(light,source,sourceNormal,cells,sampler);
		if (!any(emitted>0)) return;
		d=giCosine(sourceNormal,rng);
		cosLight=dot(sourceNormal,d);
		sourcePdf=giLaunchedAreaPdf(light,face,pointDensity);
	} else {
		float z=2*giRandom(rng)-1, angle=2*GI_PI*giRandom(rng), r=sqrt(max(0.,1-z*z));
		d=float3(r*cos(angle),z,r*sin(angle));
	}
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	auto hit=trace.intersect(ray(source,d,.001,p.grid.w*1.75),scene,alpha);
	if (hit.type==intersection_type::none || (GI_HAS_ACTORS && actors.info.y && hit.instance_id==actors.info.x)) return;
	float3 materialNormal;
	uint side=uint(p.grid.w), model=0;
	uint cell=giHitCell(hit.primitive_id,hit.geometry_id,geometry[hit.instance_id],faces,side,materialNormal,&model);
	float3 normal = model && dot(d,materialNormal) > 0 ? -materialNormal : materialNormal;
	float cosine=-dot(d,normal);
	if (!giSupportsLightVertex(cells[cell]) || cosine<=0) return;
	float3 at=source+d*hit.distance, block=float3(cell%side,cell/side%side,cell/(side*side));
	uint conductor=0;
	float3 albedo=giTexturedMaterial(cells[cell],materialNormal,at-block,details,texels,GI_HAS_CONDUCTORS?&conductor:nullptr,model);
	if (!any(albedo>0) || (p.conductor.x>0 && (conductor>>8)!=0)) return;
	float d2=hit.distance*hit.distance;
	float pdf=sourcePdf*(area ? cosLight/GI_PI : 1./(4*GI_PI))*cosine/d2;
	float3 transmission=giTransmission(source,d,hit.distance,cells,side,absorbers);
	uint axis=abs(normal.x)>.5?0:abs(normal.y)>.5?1:2;
	uint encoded=2u*axis+uint(normal[axis]>0);
	float3 origin=at+normal*.002;
	float selection=giEmitterProbability(origin,normal,light,sampler);
	float2 alternatives=float2(selection,0);
	if (area) {
		uint visible=giVisibleFaces(light,origin);
		alternatives.x=(visible&(1u<<face)) ? selection*pointDensity/(float(popcount(visible))*giFaceArea(light,face)) : 0;
		GiPortalGuide portal={};
		int3 air=int3(floor(origin));
		if (GI_HAS_APERTURES && p.sun.w>1.5 && any(p.sky.rgb>0) && all(air>=0) && all(air<int(side)))
			portal=giPortalGuide(origin,normal,air,side,cells,portals);
		alternatives.y=giContinuationPdf(origin,normal,-d,portal)*cosLight/d2;
	}
	float factor=area ? GI_SURFACE_POWER*cosine*cosLight/d2 : cosine/max(d2,.25);
	vertices[i]={float4(at,float(encoded)),float4(albedo*emitted*transmission*factor,pdf),alternatives,float2(0)};
}
static float3 giConnectLightVertices(float3 origin, float3 n, GiPortalGuide aperture, device const GiLightVertexPool &pool, bool sorted,
                                     thread const GiLightSampler &sampler, uint count, GiAcceleration scene, GiGrid cells,
                                     uint side, constant GiAbsorbers &absorbers, thread uint &rng,
                                     intersection_function_table<triangle_data, instancing> alpha) {
	// Every excluded entry contributes exactly zero. Conditional sampling of M
	// eligible vertices requires a factor M/1024 for the original light-path law.
	GiDirectSample chosen={}; float total=0, selected=0;
	uint axis=abs(n.y)>abs(n.x)?1u:0u;
	if(abs(n.z)>abs(n[axis])) axis=2;
	uint first=0, end=1024;
	if (sorted) {
		uint slice=uint(clamp(int(floor(origin[axis]*16./float(side))),0,15));
		end=pool.bounds[axis][16];
		if (abs(n[axis])==1 && n[(axis+1)%3]==0 && n[(axis+2)%3]==0) {
			if (n[axis]>0) first=pool.bounds[axis][slice];
			else end=pool.bounds[axis][slice+1];
		}
	}
	if (end<=first) return 0;
	uint possible=end-first;
	for (uint i=0;i<count;i++) {
		uint j=first+min(uint(giRandom(rng)*possible),possible-1);
		GiLightVertex v=pool.vertices[sorted ? pool.order[axis][j] : j];
		if (v.outgoing.w<=0) continue;
		float3 offset=v.surface.xyz-origin;
		float d2=dot(offset,offset);
		if (d2<.0001) continue;
		float distance=sqrt(d2);
		float3 d=offset/distance;
		uint encoded=uint(v.surface.w);
		float3 bn=giFaceNormal(encoded&7u);
		float cR=dot(d,n), cB=-dot(d,bn);
		if (cR<=0 || cB<=0) continue;
		float2 eyePdf=giContinuationPdf(origin,n,d,aperture)*cB/d2*v.eyeDensities;
		float weight=giMis3(v.outgoing.w,eyePdf.x,eyePdf.y);
		float3 value=v.outgoing.rgb*(weight*cR*cB/(GI_PI*d2*v.outgoing.w));
		float power=dot(value,float3(.2126,.7152,.0722));
		if (power<=0) continue;
		total+=power;
		if (selected<=0 || giRandom(rng)*total<power) {
			chosen={value,d,distance,0,0}; selected=power;
		}
	}
	if (selected<=0) return 0;
	return chosen.value*(total*float(possible)/(1024.*selected*count))*giLightVisibility(origin,chosen.direction,chosen.distance,0,scene,
	                      *sampler.actors,cells,side,absorbers,alpha,0,nullptr);
}
// A shorter cached continuation ends a longer training path after the connecting
// ray and its surface material have been evaluated. Each entry holds only static
// indirect irradiance for its own remaining path length.
struct GiDiffuseSuffixStep {
    float3 weight, direct;
    uint slot;
};

static float3 giPlacedDirect(float3 surface, float3 normal, GiAcceleration scene, GiGrid cells,
                             thread const GiLightSampler &sampler, constant GiPixelParams &p, thread uint &rng,
                             constant GiAbsorbers &absorbers, intersection_function_table<triangle_data, instancing> alpha) {
    GiDirectSample sample = giStaticProposal(surface, normal, sampler, p.settings.w > 1.5, GiPortalGuide{},
                                             rng, cells, GiScatter{}, GiSamplePixel{}, 0, true);
    if (!any(sample.value > 0)) return 0;
    return sample.value * p.settings.x * giLightVisibility(surface, sample.direction, sample.distance, sample.core,
                                                           scene, *sampler.actors, cells, uint(p.grid.w), absorbers, alpha, 0u, nullptr);
}

static float3 giDiffuseSuffix(float3 surface, float3 normal, uint surfaceKey, uint depth, GiAcceleration scene, GiGrid cells,
                              device const ushort *faces, device const GiGeometry *geometry, thread const GiLightSampler &sampler,
                              constant GiPixelParams &p, thread uint &rng, constant GiAbsorbers &absorbers,
                              intersection_function_table<triangle_data, instancing> alpha) {
    if (!depth) return 0;
    uint side = uint(p.grid.w), frame = p.control.z;
    uint key = giSuffixKey(surfaceKey, depth, surface, cells, side);
    uint slot = giReuseSlot(sampler.reuse, key, frame);
    GiReuseEntry entry = sampler.reuse[slot];
    bool known = entry.key == key && entry.count >= 2;
    uint stride = known ? 16u : 8u;
    float3 history = known ? float3(entry.r, entry.g, entry.b) : float3(0);
    // Start with independent updates to learn newly visible surfaces. Once 16
    // observations have accumulated, neighboring lanes refresh together while
    // the current pixel continues displaying independent previous-frame history.
    uint refresh = known && entry.count >= 16 ? sampler.refresh : giHash(rng ^ 0x48b7e8adu);
    if ((refresh & (stride - 1)) != 0) return history;

    GiIntersector trace;
    trace.assume_geometry_type(geometry_type::triangle);
    GiDiffuseSuffixStep steps[7];
    uint count = 0;
    float3 indirect = 0;
    while (depth && count < 7) {
        if (count && key) {
            slot = giReuseSlot(sampler.reuse, key, frame);
            entry = sampler.reuse[slot];
            if (entry.key == key && entry.count >= 2 && giRandom(rng) > .125) {
                indirect = float3(entry.r, entry.g, entry.b);
                break;
            }
        }
        uint i = count++;
        steps[i] = {};
        steps[i].slot = key && giReuseClaim(sampler.training[slot], key) ? slot : 0xffffffffu;
        float3 direction = giCosine(normal, rng);
        auto hit = trace.intersect(ray(surface, direction, .001, side * 1.75), scene, alpha);
        if (hit.type == intersection_type::none) break;
        float3 materialNormal;
        uint model = 0;
        float2 plantUV = 1e10;
        uint cell = giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, side, materialNormal,
                              &model, hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
        normal = materialNormal;
        if (dot(normal, -direction) <= 0) {
            if (cells[cell].albedo.w != 3 && !model) break;
            normal = -normal;
        }
        float3 point = surface + direction * hit.distance;
        float3 block = float3(cell % side, cell / side % side, cell / (side * side));
        float3 albedo = giTexturedMaterial(cells[cell], materialNormal, point - block, sampler.details, sampler.texels, nullptr, model, plantUV);
        if (model && cells[cell].faces[0].w < 0 && giRandom(rng) < .5)
            normal = -normal;
        steps[i].weight = giTransmission(surface, direction, hit.distance, cells, side, absorbers) * albedo;
        if (!any(steps[i].weight > 0)) break;
        surface = point + normal * .002;
        // A fresh shadowed emitter sample accounts for direct light. Adding
        // emission from the subsequent cosine ray would count it a second time.
        steps[i].direct = giPlacedDirect(surface, normal, scene, cells, sampler, p, rng, absorbers, alpha);
        --depth;
        bool cacheable = depth && cells[cell].albedo.w == 1 && !model && !any(cells[cell].emission.rgb > 0);
        key = cacheable ? giSuffixKey(giReuseKey(cell, normal, point - block), depth, surface, cells, side) : 0;
    }
    for (int i = int(count) - 1; i >= 0; --i) {
        GiDiffuseSuffixStep step = steps[i];
        indirect = step.weight * (step.direct + indirect);
        if (step.slot != 0xffffffffu) giReuseRecord(sampler.training[step.slot], indirect);
    }
    // Known surfaces show the independently learned value during refresh. Until
    // then only trained paths contribute, with inverse-probability compensation.
    return known ? history : indirect * float(stride);
}

template <typename Exterior>
static float3 giPixelIncoming(float3 origin, float3 receiverNormal, float3 direction, GiAcceleration scene, device const ushort *faces,
                              GiGrid cells, thread const GiLightSampler &sampler, constant GiPixelParams &p,
                              device const GiGeometry *geometry, float bsdfPdf, thread uint &rng,
                              constant GiAbsorbers &absorbers,
                              intersection_function_table<triangle_data, instancing> alpha,
                              device const GiDetail *details, device const uint *texels, Exterior outer, GiPortalGuide sunWindow = {}, bool lightConnection = false,
                              device const GiLightVertexPool *secondaryEmitters = nullptr, device const GiSolarSample *secondarySun = nullptr) {
	GiIntersector trace;
	trace.assume_geometry_type(geometry_type::triangle);
	GiIntersector shadow;
	shadow.assume_geometry_type(geometry_type::triangle);
	shadow.accept_any_intersection(true);
	float3 throughput = 1, result = 0;
	float previousCameraAreaPdf=0;
	uint n = uint(p.grid.w), bounces = clamp(p.control.y, 1u, 8u);
	GiReusePath tail = {};
	GiLightSampler pathLights = sampler;
	for (uint bounce = 0; bounce <= bounces; bounce++) {
		ray path(origin, direction, .001, giPathLength(outer, p.grid.w));
		if (bounce == bounces && (!GI_HAS_REUSE || tail.training) && p.settings.w < 1.5 && !giHasOuter(outer)) {
			if (!tail.training && (direction.y > 0 || p.sky.w > .5) && any(p.sky.rgb>0) &&
			    shadow.intersect(path, scene, alpha).type == intersection_type::none)
				result += throughput * giTransmission(origin,direction,path.max_distance,cells,n,absorbers) * giEnvironmentLight(p.sky.rgb, direction, p.environment.w > 0, sampler.environment, p.sky.w > .5) * giBoundarySky(outer,origin,direction,cells,n) * p.settings.x;
			break;
		}
		auto hit = trace.intersect(path, scene, alpha);
		float limit = hit.type == intersection_type::none ? path.max_distance : hit.distance;
		GiOuterContact contact = giOuterHit(outer,origin,direction,n,limit);
		throughput *= giTransmission(origin,direction,contact.distance > 0 ? contact.distance : limit,cells,n,absorbers);
		if (contact.distance > 0) {
			if (tail.training) break;
			float3 normal = contact.normal;
			if (dot(normal,-direction) <= 0) break;
			if (p.settings.w > .5)
				result += throughput * giFarRgb(contact.emission)*(4.0*GI_PI*GI_SURFACE_POWER) * (bounce ? p.settings.x : 1.0);
			if (bounce == bounces) break;
			throughput *= giFarRgb(contact.albedo);
			if (!any(throughput > 0)) break;
			origin += direction*contact.distance + normal*.003;
			float cosine = max(dot(normal,p.lightDir.xyz),0.0);
			if (!tail.training && cosine > 0 && any(p.sun.rgb > 0) &&
			    shadow.intersect(ray(origin,p.lightDir.xyz,.001,path.max_distance),scene,alpha).type == intersection_type::none &&
			    giOuterHit(outer,origin,p.lightDir.xyz,n,path.max_distance).distance == 0)
				result += throughput * p.sun.rgb * cosine * giBoundarySky(outer,origin,p.lightDir.xyz,cells,n)
				          * giTransmission(origin,p.lightDir.xyz,path.max_distance,cells,n,absorbers) * p.settings.x;
			receiverNormal = normal;
			previousCameraAreaPdf=0;
			lightConnection=false;
			if (GI_HAS_SECONDARY) sunWindow = {};
			direction = giCosine(normal,rng);
			// At an exterior vertex continuation is the sole estimator for a near emitter.
			bsdfPdf = -1;
			continue;
		}
		if (hit.type == intersection_type::none) {
			if (!tail.training && (direction.y > 0 || p.sky.w > .5) && any(p.sky.rgb>0))
				result += throughput * giEnvironmentLight(p.sky.rgb, direction, p.environment.w > 0, sampler.environment, p.sky.w > .5) * giBoundarySky(outer,origin,direction,cells,n) * (bounce > 0 ? p.settings.x : 1.0);
			break;
		}
		float3 hitPosition = origin + direction * hit.distance;
		float3 normal, albedo;
		uint conductor=0;
		bool solarDonor=false, diffuseLightDonor=false;
		uint reuseKey=0;
		if (!giActorSurface(*sampler.actors, hit.instance_id, hit.geometry_id, hit.primitive_id,
		                    hit.triangle_barycentric_coord, direction, normal, albedo)) {
			float3 materialNormal;
			uint model = 0;
			float2 plantUV = 1e10;
			uint cellIndex =
				giHitCell(hit.primitive_id, hit.geometry_id, geometry[hit.instance_id], faces, n, materialNormal,
						  &model, hit.triangle_barycentric_coord, &plantUV, hit.triangle_front_facing);
			normal = materialNormal;
			solarDonor = GI_HAS_APERTURES && giSupportsLightVertex(cells[cellIndex]);
			diffuseLightDonor = lightConnection && giSupportsLightVertex(cells[cellIndex]);
			if (dot(normal, -direction) <= 0) {
				if (cells[cellIndex].albedo.w == 3 || model)
					normal = -normal;
				else break;
			}
			if (!(tail.training && bounce==p.control.y+1) && p.settings.w > 1.5 && (cells[cellIndex].albedo.w == 1 || cells[cellIndex].albedo.w == 4) && any(cells[cellIndex].emission.rgb > 0))
				result += throughput * giHitEmission(cellIndex, origin, receiverNormal, direction, hit.distance, normal, bsdfPdf, sampler, cells,previousCameraAreaPdf) *
				          (bounce > 0 ? p.settings.x : 1.0);
			float3 block = float3(cellIndex % n, (cellIndex / n) % n, cellIndex / (n * n));
			albedo = giTexturedMaterial(cells[cellIndex], materialNormal, hitPosition - block, details, texels,
										GI_HAS_CONDUCTORS ? &conductor : nullptr, model, plantUV);
			if (model && cells[cellIndex].faces[0].w < 0 && giRandom(rng) < .5)
				normal = -normal;
			if (GI_HAS_REUSE && !tail.training && bounce == bounces && cells[cellIndex].albedo.w == 1 &&
				!any(cells[cellIndex].emission.rgb > 0) && !conductor && !model)
				reuseKey = giReuseKey(cellIndex,normal,hitPosition-block);
		}
		bool startTraining = false;
		if (GI_HAS_REUSE && reuseKey) {
			float3 surface = hitPosition + normal * .002;
			float3 weight = throughput * albedo;
			result += weight * giPlacedDirect(surface, normal, scene, cells, sampler, p, rng, absorbers, alpha);
			if (!GI_HAS_CONDUCTORS) {
				result += weight * giDiffuseSuffix(surface, normal, reuseKey, 7u - min(bounce, 7u), scene, cells, faces,
				                                  geometry, sampler, p, rng, absorbers, alpha);
				break;
			}
			// Specular events carry direction-dependent outgoing radiance. Retain the
			// complete directional training path when authored conductors participate.
			startTraining = giReuseContinuation(sampler.reuse,sampler.training,reuseKey,p.control.z,rng,
											   throughput*albedo,result,tail);
			if (startTraining) {
				throughput = 1;
				pathLights.moving = nullptr;
				bounces = 8;
			}
		}
		if (bounce == bounces) break;
		origin = hitPosition + normal * .002;
		GiScatter scatter=giMaterialScatter(albedo,-direction,conductor,p.conductor.x);
		if (!startTraining && (!GI_HAS_CONDUCTORS || scatter.strength<=0)) throughput*=albedo;
		float energy = max(throughput.x, max(throughput.y, throughput.z));
		if (energy <= 0)
			break;
		GiPortalGuide aperture = {};
		if (!tail.training && GI_HAS_APERTURES && p.sun.w > 1.5 && any(p.sky.rgb > 0)) {
			int3 air = int3(floor(origin));
			if (all(air >= 0) && all(air < int(n)))
				aperture = giPortalGuide(origin, normal, air, n, cells, sampler.portals);
		}
		float cosine = max(dot(normal, p.lightDir.xyz), 0.0);
		if (!tail.training && cosine > 0 && any(p.sun.rgb > 0) &&
			shadow.intersect(ray(origin, p.lightDir.xyz, .001, path.max_distance), scene, alpha).type ==
				intersection_type::none && giOuterHit(outer,origin,p.lightDir.xyz,n,path.max_distance).distance == 0) {
			float solarPdf = (GI_HAS_SECONDARY || bounce == 0) && solarDonor && scatter.strength == 0 ?
			    giSolarPatchPdf(sunWindow,hitPosition,normal,direction,hit.distance,p.lightDir.xyz) : 0;
			float weight = solarPdf > 0 ? giMis(bsdfPdf,solarPdf) : 1;
			float sunPdf;
			float3 response = giScatterResponse(origin, normal, p.lightDir.xyz, GiPortalGuide{}, scatter, sunPdf);
			result += throughput * response *
					  giTransmission(origin, p.lightDir.xyz, path.max_distance, cells, n, absorbers) * p.sun.rgb *
					  weight * cosine * giExteriorVisibility(origin, p.lightDir.xyz, cells, n) * p.settings.x;
		}
		// Store the window of the competing light path for the next camera hit.
		// The two techniques share the camera prefix and its diffuse throughput.
		if (GI_HAS_SECONDARY) sunWindow = {};
		if (GI_HAS_SECONDARY && GI_HAS_APERTURES && !tail.training && secondarySun && bounce == 0 && bounce + 1 < bounces && scatter.strength == 0) {
			int3 air = int3(floor(origin));
			if (all(air >= 0) && all(air < int(n)))
				sunWindow = giSolarWindow(origin,normal,air,n,cells,sampler.portals,p.lightDir.xyz);
			if (sunWindow.span.x > 0) {
				GiSolarSample donor = giCachedSolar(sunWindow,secondarySun,p.sun.w,rng);
				result += throughput * p.settings.x * giConnectSolar(donor,origin,normal,sunWindow,aperture,scene,cells,p,absorbers,alpha);
			}
		}
		if (!tail.training && GI_HAS_CONDUCTORS && p.conductor.w > 0 && bounce + 1 < bounces)
			result += throughput *
					  giRelayedSun(origin, normal, scatter, scene, faces, cells, sampler, p, geometry, rng, absorbers,
								   alpha, outer) *
					  p.settings.x;
		if (GI_HAS_MIRROR_POINTS && bounce+1<bounces)
			result+=throughput*giRelayedPoint(origin,normal,scatter,scene,faces,cells,pathLights,p,geometry,rng,absorbers,alpha)*p.settings.x;
		if (!startTraining && (p.settings.w > .5 || sampler.moving)) {
			float cameraAreaPdf=diffuseLightDonor && scatter.strength==0 ? bsdfPdf*max(-dot(normal,direction),0.0)/(hit.distance*hit.distance) : 0;
			previousCameraAreaPdf=cameraAreaPdf;
			result += throughput * giDirectLights(origin,normal,scene,cells,pathLights,p,aperture,rng,absorbers,alpha,nullptr,nullptr,scatter,GiSamplePixel{},cameraAreaPdf) * p.settings.x;
		}
		// All strategies now share the camera prefix through this vertex.
		// Connecting its next diffuse hit to a source and sampling a cached
		// source vertex are the same two reciprocal estimators as at the eye.
		lightConnection = GI_HAS_LIGHT_PATHS && secondaryEmitters && bounce == 0 &&
		                  bounce+1 < bounces && scatter.strength == 0;
		if (lightConnection)
			result += throughput * p.settings.x * giConnectLightVertices(origin,normal,aperture,*secondaryEmitters,
			          (p.control.x & (1u<<20)) != 0,sampler,(p.control.x>>16u)&15u,scene,cells,n,absorbers,rng,alpha);
		if (bounce >= 2 && bounce + 1 < bounces) {
			float survive = clamp(energy, .05, .95);
			if (giRandom(rng) >= survive)
				break;
			throughput /= survive;
		}
		receiverNormal = normal;
		float u = giRandom(rng), v = giRandom(rng);
		float3 weight = giSampleScatter(origin, normal, aperture, scatter, float2(u, v), rng, direction, bsdfPdf);
		throughput *= weight;
		if (!any(weight > 0))
			break;
	}
	if (GI_HAS_REUSE && tail.training) {
		if (tail.writable) giReuseRecord(sampler.training[tail.slot],result);
		return tail.prefix + tail.weight*result;
	}
	return result;
}
static float3 giEntityTranslation(float3 position, constant GiPixelParams &p) {
	for (uint i = 0; i < min(p.movers.x, 32u); i++) {
		if (all(position >= p.moverBounds[3*i].xyz) && all(position <= p.moverBounds[3*i + 1].xyz))
			return p.moverBounds[3*i + 2].xyz;
	}
	return 0;
}
// The previous visible surface must agree before camera/object reprojection can reuse its radiance.
// Keep a coarse normal and material identity, plus half-precision reversed depth. Zero marks terrain.
static uint giEntitySignature(half4 material, float depth) {
	uint oct = uint(as_type<ushort>(material.a)) - 0x8400u;
	uint2 uv = uint2(oct & 127u, oct >> 7u) >> 4u;
	uint3 rgb = uint3(round(sqrt(saturate(float3(material.rgb))) * 7.0));
	return 0x80000000u | (uv.x << 28u) | (uv.y << 25u) | (rgb.x << 22u) | (rgb.y << 19u) | (rgb.z << 16u)
		| uint(as_type<ushort>(half(depth)));
}
static float3 giUnproject(float2 pixel, float depth, constant GiPixelParams &p);
kernel void gi_pixel_trace(
    GiAcceleration scene [[buffer(0)]], device const ushort *faces [[buffer(1)]],
    device const uint *cellStorage [[buffer(2)]], constant GiPixelParams &p [[buffer(3)]],
    device const GiLight *lights [[buffer(4)]], constant float *gpu [[buffer(5)]],
    constant uint4 &lightCounts [[buffer(6)]], constant GiChanges &changes [[buffer(7)]],
    device const GiGeometry *geometry [[buffer(8)]],
    intersection_function_table<triangle_data, instancing> alpha [[buffer(9)]],
    device const GiDetail *details [[buffer(10)]], device const uint *texels [[buffer(11)]],
    device const GiLightBin *lightBins [[buffer(12)]], device const GiLightReference *lightReferences [[buffer(13)]],
    constant GiAbsorbers &absorbers [[buffer(14)]], device const uint *portals [[buffer(15)]], constant uint *movingStorage [[buffer(19)]],
    primitive_acceleration_structure outerTree [[buffer(16), function_constant(GI_HAS_REMOTE)]],
    device const uint *outerData [[buffer(17), function_constant(GI_HAS_REMOTE)]],
    constant GiFarParams &outerParams [[buffer(18), function_constant(GI_HAS_REMOTE)]],
    device const uint *mirrorLights [[buffer(23)]],
    device const GiReuseEntry *reuse [[buffer(26), function_constant(GI_HAS_REUSE)]],
    device GiReuseSample *training [[buffer(27), function_constant(GI_HAS_REUSE)]],
    device const GiActorArgs &actors [[buffer(21)]], device const GiSolarSample *solarSamples [[buffer(24)]],
    device const GiLightVertexPool &lightVertices [[buffer(25)]], texture2d<half> skyEnvironment [[texture(22)]],
    texture2d<half, access::read> material [[texture(0)]],
    texture2d<float, access::read> rasterDepth [[texture(1)]], depth2d<float, access::read> depth [[texture(2)]],
    texture2d<half, access::write> radiance [[texture(3)]], texture2d<half, access::write> diffuse [[texture(4)]],
    texture2d<half, access::write> normal [[texture(5)]], texture2d<half, access::write> motion [[texture(8)]],
    texture2d<float, access::write> guideDepth [[texture(9)]], texture2d<half, access::write> mask [[texture(10)]],
    texture2d<half, access::write> exposure [[texture(11)]], texture2d<half, access::write> reactive [[texture(12)]],
    texture2d<uint, access::read> previousEntity [[texture(13)]],
    texture2d<uint, access::write> currentEntity [[texture(14)]], uint2 xy [[thread_position_in_grid]]) {
	GiGrid cells = giGrid(cellStorage);
	if (any(xy >= uint2(p.screen.zw)))
		return;
	uint2 raster = min(uint2((float2(xy) + .5) * p.screen.xy / p.screen.zw), uint2(p.screen.xy) - 1);
	float2 uv = (float2(raster) + .5) / p.screen.xy;
	float z = depth.read(raster);
	half4 mat = material.read(raster);
	GiGuide guide = giUnpackGuide(mat.a);
	float4 h = p.invViewProj * float4(uv * 2 - 1, z, 1);
	float3 position = h.xyz / max(abs(h.w), 1e-8) * sign(h.w);
	float3 local = position - p.grid.xyz, n = guide.normal;
	int3 solid = int3(floor(local - n * .03)), air = int3(floor(local + n * .03));
	int side = int(p.grid.w);
	bool valid = !guide.mirror && !guide.far && guide.coverage > 0 && z > 0 && abs(z - rasterDepth.read(raster).x) < 1e-7 && all(solid >= 0) &&
	             all(solid < side) && all(air >= 0) && all(air < side);
	float3 bladeMotion = 0;
	if (valid && guide.plant) {
		// Identify the same alpha-tested triangle that produced the primary raster
		// sample. Offset/sway can carry it into a neighboring voxel.
		float3 front = giUnproject(float2(raster) + .5, 1., p);
		float3 incident = normalize(position - front);
		GiIntersector probe;
		probe.assume_geometry_type(geometry_type::triangle);
		auto chosen = probe.intersect(ray(local - .025 * incident, incident, .001, .034), scene, alpha);
		valid = chosen.type == intersection_type::triangle && abs(chosen.distance - .025) < .006 &&
				!(GI_HAS_ACTORS && actors.info.y && chosen.instance_id == actors.info.x);
		if (valid) {
			GiGeometry owner = geometry[chosen.instance_id];
			uint index = owner.info[chosen.geometry_id] + (chosen.primitive_id >> 1);
			valid = ((faces[index] >> 12) & 7u) >= 6u;
			if (valid) {
				device const half *delta = (device const half *)(faces + uint(owner.info.w + 32 * index) + 14 +
																 9 * (chosen.primitive_id & 1u));
				float2 bary = chosen.triangle_barycentric_coord;
				bladeMotion = float3(delta[0], delta[1], delta[2]) * (1 - bary.x - bary.y) +
							  float3(delta[3], delta[4], delta[5]) * bary.x +
							  float3(delta[6], delta[7], delta[8]) * bary.y;
			}
		}
	}
	if (valid && !guide.entity && !guide.plant && cells[giIndex(uint3(solid), side)].albedo.w == 0 &&
		(cells[giIndex(uint3(air), side)].albedo.w == 3 ||
		 (cells[giIndex(uint3(air), side)].albedo.w == 2 && cells[giIndex(uint3(air), side)].sky.z < 0))) {
		int3 swap = solid;
		solid = air;
		air = swap;
	}
	if (valid && guide.foliage) {
		// Terrain's cutout draw also contains door windows, trapdoors and iron bars.
		// Require an actual captured model or a leaf at this rasterized surface.
		device const GiCell &cutout = cells[giIndex(uint3(solid), side)];
		valid = cutout.albedo.w == 3 || (cutout.albedo.w == 2 && cutout.sky.z < 0);
	}
	if (valid && !guide.entity && !guide.plant)
		valid = cells[giIndex(uint3(solid), side)].albedo.w > 0 && cells[giIndex(uint3(solid), side)].albedo.w < 4 &&
		        (cells[giIndex(uint3(air), side)].albedo.w == 0 || cells[giIndex(uint3(air), side)].albedo.w == 2 ||
		         cells[giIndex(uint3(air), side)].albedo.w == 3);
	float3 translation = guide.plant								? bladeMotion
						 : valid && guide.entity && p.movers.y != 0 ? giEntityTranslation(position, p)
																	: float3(0);
	float4 old = p.prevViewProj * float4(position - translation, 1);
	float2 prev = old.xy / max(abs(old.w), 1e-8) * sign(old.w) * .5 + .5;
	bool entityReject = false, hasPrevious = false;
	uint signature = valid && guide.entity ? giEntitySignature(mat, z) : 0;
	uint last = 0, actorShadow = 0;
	if ((p.movers.w & 1u) != 0) {
		entityReject = guide.entity && (!valid || p.movers.y == 0 || p.movers.z == 0 || old.w <= 0 || any(prev < 0) || any(prev >= 1));
		if (p.movers.z != 0 && old.w > 0 && all(prev >= 0) && all(prev < 1)) {
			hasPrevious = true;
			last = previousEntity.read(min(uint2(prev * p.screen.zw), uint2(p.screen.zw) - 1)).r;
			entityReject |= (last >> 16u) != (signature >> 16u);
			if (guide.entity) {
				float expected = old.z / old.w, sampled = float(as_type<half>(ushort(last & 65535u)));
				entityReject |= abs(sampled - expected) > max(1e-5, abs(expected) * .015);
			}
		}
	}
	float2 velocity = (prev - uv) * p.screen.zw;
	if (p.control.w != 0 || old.w <= 0 || !valid || any(abs(velocity) > p.screen.xy))
		velocity = 0;
	float3 light = 0;
	float movingReactivity = 0;
	GiShadowEdit shadowEdit{&changes,false};
	if (valid) {
		GiLightSampler sampler{lights,lightBins,lightReferences,lightCounts,details,texels,
			p.moving.w > 0 ? reinterpret_cast<constant ShadeDynLights *>(movingStorage) : nullptr, skyEnvironment, portals, &actors, mirrorLights,
            GI_HAS_REUSE ? reuse : nullptr, GI_HAS_REUSE ? training : nullptr};
		uint rng = giHash(xy.x + xy.y * uint(p.screen.x) ^ giHash(p.control.z + 1) * 0x9e3779b9u);
		GiPathBudget budget = giPathBudget(xy,p.control.z,p.control.x);
		uint samples = budget.count;
		float3 rasterNormal = n;
		float3 origin = local + n * .003;
		GiPortalGuide aperture = {};
		if (GI_HAS_APERTURES && !guide.plant && p.sun.w > 0 && (any(p.sky.rgb > 0) || p.sun.w > 2.5))
			aperture = giPortalGuide(origin, n, air, side, cells, portals);
		GiPortalGuide sunWindow = {};
		if (GI_HAS_APERTURES && !guide.plant && p.sun.w > 2.5 && any(p.sun.rgb > 0)) {
			sunWindow = giSolarWindow(origin,n,air,side,cells,portals,p.lightDir.xyz);
		}
		uint refresh = GI_HAS_REUSE ? giReuseRefresh(xy, p.control.z) : 0;
		for (uint i = 0; i < samples; i++) {
			uint sampleKey = xy.x + xy.y * uint(p.screen.z), sequence = budget.first + i;
			if (guide.plant) {
				// Alternate the two lobes of a diffuse sheet. Each hemisphere gets
				// a complete low-discrepancy angular sequence across successive frames.
				bool back = ((sequence ^ giHash(sampleKey)) & 1u) != 0;
				n = back ? -rasterNormal : rasterNormal;
				origin = local + n * .003;
				if (back)
					sampleKey ^= 0x17e58d5fu;
				sequence >>= 1;
			}
			if (GI_HAS_REUSE) sampler.refresh = refresh + 7u*i;
			if (GI_HAS_CONDUCTORS && p.conductor.w > 0) {
				if (GI_HAS_REMOTE) {
					GiOuterScene outer{outerTree,outerData,outerParams.info.x,outerParams.info.y,p.grid.xyz-outerParams.origin.xyz};
					light += giRelayedSun(origin,n,GiScatter{},scene,faces,cells,sampler,p,geometry,rng,absorbers,alpha,outer)*p.settings.x;
				} else {
					light += giRelayedSun(origin,n,GiScatter{},scene,faces,cells,sampler,p,geometry,rng,absorbers,alpha)*p.settings.x;
				}
			}
			if (GI_HAS_APERTURES && sunWindow.span.x > 0) {
				GiSolarSample donor;
				if (p.sun.w > 3.5) {
					donor = giCachedSolar(sunWindow,solarSamples,p.sun.w,rng);
				} else {
					float2 uv=float2(giRandom(rng),giRandom(rng));
					if (GI_HAS_REMOTE) {
						GiOuterScene outer{outerTree,outerData,outerParams.info.x,outerParams.info.y,p.grid.xyz-outerParams.origin.xyz};
						donor=giSolarDonor(sunWindow,uv,scene,faces,cells,details,texels,actors,p,geometry,absorbers,alpha,outer);
					} else {
						donor=giSolarDonor(sunWindow,uv,scene,faces,cells,details,texels,actors,p,geometry,absorbers,alpha,GiLocalScene{});
					}
				}
				light += giConnectSolar(donor,origin,n,sunWindow,aperture,scene,cells,p,absorbers,alpha)*p.settings.x;
			}
			if (GI_HAS_MIRROR_POINTS)
				light+=giRelayedPoint(origin,n,GiScatter{},scene,faces,cells,sampler,p,geometry,rng,absorbers,alpha,&movingReactivity)*p.settings.x;
			uint connections = GI_HAS_LIGHT_PATHS ? (p.control.x >> 16u) & 15u : 0u;
			device const GiSolarSample *secondarySun = GI_HAS_SECONDARY && GI_HAS_APERTURES && p.sun.w > 3.5 && any(p.sun.rgb > 0) ? solarSamples : nullptr;
			device const GiLightVertexPool *secondaryEmitters = GI_HAS_SECONDARY && connections ? &lightVertices : nullptr;
			if (connections)
				light += p.settings.x*giConnectLightVertices(origin,n,aperture,lightVertices,(p.control.x&(1u<<20))!=0,sampler,connections,scene,cells,side,absorbers,rng,alpha);
			if (p.settings.w > .5 || sampler.moving)
				light += giDirectLights(origin,n,scene,cells,sampler,p,aperture,rng,absorbers,alpha,&movingReactivity,&actorShadow,GiScatter{},GiSamplePixel{xy,budget.first+i,true},0,
				                        changes.maximum.w > 0 ? &shadowEdit : nullptr);
			float pdf, weight;
			float3 direction =
				giGuidedDirection(origin, n, giScreenSample(xy, sampleKey, sequence), aperture, pdf, weight);
			if (weight > 0) {
				if (GI_HAS_REMOTE) {
					GiOuterScene outer{outerTree,outerData,outerParams.info.x,outerParams.info.y,p.grid.xyz-outerParams.origin.xyz};
					light += weight * giPixelIncoming(origin,n,direction,scene,faces,cells,sampler,p,geometry,pdf,
					                                  rng,absorbers,alpha,details,texels,outer,sunWindow,connections > 0,secondaryEmitters,secondarySun);
				} else {
					light += weight * giPixelIncoming(origin,n,direction,scene,faces,cells,sampler,p,geometry,pdf,
					                                  rng,absorbers,alpha,details,texels,GiLocalScene{},sunWindow,connections > 0,secondaryEmitters,secondarySun);
				}
			}
		}
		light *= float3(mat.rgb) / float(samples);
		n = rasterNormal;
	}
	if ((p.movers.w & 1u) != 0) {
		// Terrain uses the otherwise-unused low history bits. Reject an appearing
		// or departing cast shadow at its reprojected receiver, including offscreen motion.
		if (!guide.entity) {
			signature = actorShadow;
			if (valid && hasPrevious && !(last >> 16u) && (last & 65535u) != actorShadow) entityReject = true;
		}
		currentEntity.write(uint4(signature), xy);
	}
	// Keep linear HDR through reconstruction. Tone mapping, eye adaptation and the HUD happen later.
	radiance.write(half4(half3(min(light, 60000.0)), valid ? 1 : 0), xy);
	diffuse.write(half4(half3(valid ? float3(mat.rgb) : float3(1)), 1), xy);
	normal.write(half4(half3(valid ? n : float3(0, 1, 0)), guide.plant ? 3 : guide.entity ? 1 : 0), xy);
	guideDepth.write(float4(z), xy);
	mask.write(half4(valid ? 0 : 1), xy);
	// The validity mask disables denoising; this separate mask only reduces temporal reuse.
	float distance = length(max(max(changes.minimum.xyz - local, local - changes.maximum.xyz), 0.0));
	float edited = max(movingReactivity, changes.minimum.w * (1.0 - smoothstep(4.0, 12.0, distance)));
	// Invalidate history at changed nearby receivers on the publication frame. The
	// geometry may be stationary while the surface that illuminated it has disappeared.
	// Root translation is known; independently animated limbs still need conservative temporal reuse.
	if (guide.plant)
		edited = max(edited, saturate(length(bladeMotion) * 5));
	if (guide.entity) edited = max(edited, any(abs(translation) > 1e-5) ? .6 : .25);
	// A change to a bright distant lamp can dominate a dark receiver without a
	// nearby geometry edit. Its inverse-square bound scales with the source
	// change and is tested only on the frame that publishes the edited scene.
	bool emitterReject = false;
	if (valid && changes.emitterMinimum.w > 0 && p.settings.w > .5) {
		float3 delta = max(max(changes.emitterMinimum.xyz-local,local-changes.emitterMaximum.xyz),0.);
		float potential = changes.emitterMinimum.w / max(dot(delta,delta),.25);
		float visible = max(.001 / max(gpu[44],.001), .10 * max(light.r,max(light.g,light.b)));
		emitterReject = potential >= visible;
	}
	if (emitterReject || entityReject || shadowEdit.crosses) edited = 1;
	if (valid && (entityReject || emitterReject || shadowEdit.crosses || (changes.maximum.w > 0 && distance < 6.0)))
		velocity = p.screen.zw * 2.0;
	motion.write(half4(half2(velocity), 0, 0), xy);
	reactive.write(half4(valid ? edited : 1.0), xy);
	if (all(xy == 0))
		exposure.write(half4(half(clamp(gpu[44], .0001, 60000.0))), uint2(0));
}
struct GiFullscreen {
	float4 position [[position]];
};
vertex GiFullscreen gi_pixel_vs(uint id [[vertex_id]]) {
	GiFullscreen o;
	o.position = float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
	return o;
}
// Geometry-aware upsampling interpolates irradiance, then applies the full-resolution material.
// Rejecting different planes/normals keeps coloured light from crossing silhouette edges.
static float3 giUnproject(float2 pixel, float depth, constant GiPixelParams &p) {
	float4 h = p.invViewProj * float4(pixel / p.screen.xy * 2 - 1, depth, 1);
	return h.xyz / max(abs(h.w), 1e-8) * sign(h.w);
}
// Self-emission is a full-resolution material property, independent of normal
// shading, AO, bounce strength, light sampling, and neural reconstruction. The
// raster guide carries the unlit/lit albedo ratio; material retains RGB fog and
// wet-film transmission. Normalizing by the face's mean texture preserves its
// detail. Visible brightness has its own calibration; ray hits retain physical
// estimator consistency with the light-directed surface samples.
static float3 giPrimaryEmission(float3 position, float3 normal, float3 material, float unlitRatio,
                                GiGrid cells, constant GiPixelParams &p, thread bool &fluid) {
	float3 local = position - p.grid.xyz;
	int side = int(p.grid.w);
	int3 solid = int3(floor(local - normal * .03)), air = int3(floor(local + normal * .03));
	if (any(solid < 0) || any(solid >= side) || any(air < 0) || any(air >= side))
		return 0;
	device const GiCell &cell = cells[giIndex(uint3(solid), side)];
	fluid = cell.albedo.w == 4;
	if (cell.albedo.w != 1 || cell.emission.w == 2 || !any(cell.emission.rgb > 0))
		return 0;
	float neighbor = cells[giIndex(uint3(air), side)].albedo.w;
	if (neighbor != 0 && neighbor != 2)
		return 0;
	return material * unlitRatio / max(giMaterial(cell, normal), .01) * (cell.emission.rgb * GI_VISIBLE_POWER);
}
constant bool giStoreWaterLight [[function_constant(7)]];
struct GiComposed {
	float4 scene [[color(0)]];
	float4 waterLight [[color(1), function_constant(giStoreWaterLight)]];
};
static GiComposed giComposeResult(float4 scene, float3 transported) {
	GiComposed result;
	result.scene = scene;
	if (giStoreWaterLight) result.waterLight = float4(min(max(transported, 0.0), max(scene.rgb, 0.0)), 0);
	return result;
}
fragment GiComposed gi_pixel_compose(GiFullscreen in [[stage_in]], constant GiPixelParams &p [[buffer(0)]],
                                 constant float *gpu [[buffer(1)]], device const uint *cellStorage [[buffer(2)]],
                                 device const GiFarCell *farCells [[buffer(3)]], constant GiFarParams &far [[buffer(4)]],
                                 float4 baseColor [[color(0)]], texture2d<half, access::read> filtered [[texture(1)]],
                                 texture2d<half, access::read> raw [[texture(2)]],
                                 texture2d<half, access::read> material [[texture(3)]],
                                 texture2d<half, access::read> replaced [[texture(4)]],
                                 texture2d<float, access::read> rasterDepth [[texture(5)]],
                                 depth2d<float, access::read> depth [[texture(6)]],
                                 texture2d<half, access::read> guideNormal [[texture(7)]],
                                 texture2d<float, access::read> guideDepth [[texture(8)]],
                                 texture2d<half, access::read> guideAlbedo [[texture(9)]]) {
	GiGrid cells = giGrid(cellStorage);
	uint2 xy = uint2(in.position.xy);
	float3 color = baseColor.rgb;
	half4 mat = material.read(xy);
	GiGuide guide = giUnpackGuide(mat.a);
	float z = depth.read(xy);
	float3 irradiance = 0, emission = 0;
	float total = 0;
	if (guide.coverage > 0 && z > 0 && abs(rasterDepth.read(xy).x - z) < 1e-7) {
		if (guide.mirror) {
			half4 reflection = replaced.read(xy);
			float weight = guide.coverage * float(reflection.a);
			if (p.settings.y == 2) return giComposeResult(float4(mix(float3(.45,.02,.01),float3(.02,.7,.07),weight), 1), 0);
			if (p.settings.y == 1 || p.settings.y == 3) return giComposeResult(float4(max(float3(reflection.rgb)*weight, 0.0), 1), float3(mat.rgb)*weight);
			return giComposeResult(float4(clamp(color + float3(reflection.rgb)*weight, 0.0, 60000.0), baseColor.a), float3(mat.rgb)*weight);
		}
		float3 position = giUnproject(float2(xy) + .5, z, p);
		if (guide.entity || guide.plant)
			guide.coverage = float(replaced.read(xy).a);
		if (guide.far) {
            float3 at=position-far.origin.xyz, origin=at;
            uint metadata=0;
            guide.coverage *= far.info.x && giFarReceiver(at,guide.normal,far.info.x,farCells,origin,metadata) ? giFarEdgeWeight(metadata) : 0;
        }
		if (p.settings.y == 0 && !guide.plant && !guide.foliage && !guide.entity && !guide.far) {
			bool fluid = false;
			emission = giPrimaryEmission(position, guide.normal, float3(mat.rgb), float(replaced.read(xy).a), cells, p, fluid) * gpu[44];
			// Keep animated primary lava, including on the edge of a traced wall.
			if (fluid) return giComposeResult(baseColor, 0);
		}
		float2 q = (float2(xy) + .5) * p.screen.zw / p.screen.xy - .5, f = fract(q);
		int2 first = int2(floor(q));
		// Thin rails and grates can fall between all four primary taps. Search
		// the next ring only after the ordinary bilinear footprint fails.
		constexpr int2 ring[] = {int2(-1,-1), int2(0,-1), int2(1,-1), int2(2,-1),
			int2(-1,0), int2(2,0), int2(-1,1), int2(2,1),
			int2(-1,2), int2(0,2), int2(1,2), int2(2,2)};
		for (int i = 0; i < 16; i++) {
			if (i == 4 && (total > 1e-6 || guide.entity || guide.far || all(p.screen.xy == p.screen.zw)))
				break;
			int2 c = first + (i < 4 ? int2(i & 1, i >> 1) : ring[i - 4]);
			if (any(c < 0) || any(c >= int2(p.screen.zw)))
				continue;
			uint2 uv = uint2(c);
			float4 sample = float4(raw.read(uv));
			if (sample.a < .5)
				continue;
			half4 normalSample = guideNormal.read(uv);
			if (normalSample.w != (guide.plant	  ? 3.h
								   : guide.far	  ? 2.h
								   : guide.entity ? 1.h
												  : 0.h) ||
				dot(float3(normalSample.xyz), guide.normal) < .95)
				continue;
			float2 src = floor((float2(uv) + .5) * p.screen.xy / p.screen.zw) + .5;
			float3 neighbor = giUnproject(src, guideDepth.read(uv).x, p);
			if (abs(dot(neighbor - position, guide.normal)) > .04)
				continue;
			float weight;
			if (i < 4) {
				weight = ((i & 1) ? f.x : 1 - f.x) * ((i & 2) ? f.y : 1 - f.y);
			} else {
				if (giUnpackGuide(material.read(uint2(src)).a).foliage != guide.foliage)
					continue;
				// Crossing a block boundary also requires a matching visible
				// surface midway. This keeps disconnected coplanar geometry apart.
				float3 inset = p.grid.xyz + guide.normal * .002;
				if (any(floor(position - inset) != floor(neighbor - inset))) {
					uint2 mid = uint2((float2(xy) + .5 + src) * .5);
					GiGuide bridge = giUnpackGuide(material.read(mid).a);
					float midDepth = depth.read(mid);
					if (bridge.coverage <= 0 || bridge.entity || bridge.mirror || bridge.far ||
						bridge.plant != guide.plant || bridge.foliage != guide.foliage ||
						dot(bridge.normal, guide.normal) < .95 || abs(rasterDepth.read(mid).x - midDepth) >= 1e-7 ||
						abs(dot(giUnproject(float2(mid) + .5, midDepth, p) - position, guide.normal)) > .04)
						continue;
				}
				float2 delta = float2(c) - q;
				weight = 1.0 / (1.0 + dot(delta, delta));
			}
			float3 albedo = float3(guideAlbedo.read(uv).rgb);
			float3 value = p.settings.y == 3 ? sample.rgb : float3(filtered.read(uv).rgb);
			irradiance += max(value, 0.0) / max(albedo, .01) * weight;
			total += weight;
		}
	}
	float weight = total > 1e-6 ? guide.coverage : 0;
	float3 light = irradiance / max(total, 1e-6) * float3(mat.rgb) * gpu[44];
	if (p.settings.y == 1 || p.settings.y == 3)
		return giComposeResult(float4(clamp(light * weight, 0.0, 60000.0), 1), light * weight);
	if (p.settings.y == 2)
		return giComposeResult(float4(mix(float3(.45, .02, .01), float3(.02, .7, .07), weight), 1), 0);
	float3 transported = (emission + light) * weight;
	return giComposeResult(float4(clamp(color + transported - float3(replaced.read(xy).rgb) * weight, 0.0, 60000.0), baseColor.a), transported);
}
