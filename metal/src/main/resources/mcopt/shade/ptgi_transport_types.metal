// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Appended to ptgi.metal and ptgi_guides.metal. Trace indirect radiance from visible rasterized surfaces.
struct GiChangedRegion { float4 minimum, maximum; };
struct GiChanges {
	float4 minimum, maximum, emitterMinimum, emitterMaximum;
	GiChangedRegion earlier[3];
	// mcopt.shade.ptgi.test.lampEditReach: the changed lamps one by one (local cell, peak change in source power) and
	// their number in lampInfo.x (0: the box above alone), mcgipixel.m GiFrameChanges.
	float4 lamps[4];
	uint4 lampInfo;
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
// A model face not aligned to an axis (realModels: a lectern's desk, a candle's wick, a potted plant's leaves) carries the
// axis nearest its normal in its face code. Its true normal is the plane of its material's mapping (the u and v gradients
// lie in the face), turned to that axis's side; for an axis-aligned face the plane is the axis and nothing changes. A plant
// (faces[0].w < 0) has its own normal and is left alone. One detail record read per model hit, which shading reads anyway.
static float3 giModelNormal(float3 axisNormal, uint model, device const GiCell &cell, device const GiDetail *details) {
	if (model < 2 || cell.faces[0].w < 0) return axisNormal;
	GiDetail m = details[model - 2];
	float3 c = cross(m.u.xyz, m.v.xyz);
	float l = length(c);
	if (!(l > 1e-8)) return axisNormal;
	c /= l;
	// (the face code is the axis nearest the normal, so a tilted face's normal lies at least 1/sqrt(3) along it; a plane
	// further off is no tilted face's: a mapping shared across faces, as the fixtures' one-texel materials are)
	float facing = dot(c, axisNormal);
	return abs(facing) > .9999 || abs(facing) < .577 ? axisNormal : facing < 0 ? -c : c;
}
struct GiLight {
	float4 position, power, distribution, areaDistribution;
};
struct GiLightBin {float cdf,probability;uint first,count;};
struct GiLightReference {uint index;float cdf;};
// mcopt.shade.ptgi.test.look.reach: the strength (0 off), the power of a level-15 light's brightest channel, the author's cave
// look at its strength (ShadeLook dt.z, 0 off), his cave torch tint and pool curve (shade_m2.metal, GiLampReach), whether bounce
// vertices take the gain too (look.reach.bounces; 0: the visible surface only), the grid side.
struct GiReach { float strength, unit, cave, poolLinear; float3 tint; float poolBase; float bounces; uint side; };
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
	device const ushort *nearPoints, *nearAreas;
	// mcopt.shade.ptgi.test.look.cloudSun (ptgi_look.metal): the author's cloud shadow map and ShadeLook, set only with its
	// function constant (55); nothing reads them otherwise.
	texture2d<half> clouds;
	constant ShadeLook *look;
	// mcopt.shade.ptgi.test.leafLight (ptgi.metal GI_LEAF_LIGHT): the leaves' transmitted share at most, from the author's Leaf
	// light setting; set only with its function constant (67), nothing reads it otherwise.
	float leafTransmit;
	// mcopt.shade.ptgi.test.look.reach (giReachGain, ptgi_emitters.metal): all zero, the switch off, unless the diffuse kernel
	// sets it from the frame (giReachOf).
	GiReach reach;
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
// Estimators under comparison in play, as bits of control.x. See GI_TRY_* in mcgi.h.
constant uint GI_TRY_LIGHT_MEMORY = 1u << 24;
// The native resolve sets this when the preceding frame wrote the light memory read here.
constant uint GI_LIGHT_MEMORY_READY = 1u << 26;
constant uint GI_TRY_BOUNCE_REUSE = 1u << 27, GI_BOUNCE_REUSE_READY = 1u << 28, GI_TRY_FILTER = 1u << 29;
// Comparison only: every still texel keeps the one global steady history limit (GI_STEADY_GLOBAL in mcgi.h).
constant uint GI_STEADY_GLOBAL = 1u << 22;
struct GiPixelParams {
	float4x4 invViewProj, prevViewProj, view, projection;
	float4 grid, lightDir, sun, sky;
	uint4 control;
	float4 screen, settings;
	uint4 movers;
	float4 moverBounds[32 * 3]; // xyz; the w of [0..8] carry mcopt.shade.ptgi.test.look.reach (giReachOf, GiLampReach), of [93..95] look.lampTotal (giLampTotal), of
	                            // [91..92] look.bounceAlbedo (giBounceAlbedo), of [87..90] look.lampPower's cave part (giLampCave),
	                            // of [86] youngPaths' frames after a resize (set natively for the path kernel, mcgiyoung.h),
	                            // of [50] the highlights' cap for the moon (ptgi_highlights.metal)
	float4 moving;
	float4 environment;
	float4 conductor;
};
// mcopt.shade.ptgi.test.look.bounceAlbedo (ShadePixelGi; off while moverBounds[91].w, the ceiling, is 0): the reflectance a
// path takes at a vertex after the visible surface, never the visible surface's own colour (composition takes that from the
// raster). A diffuse reflectance at or below ceiling - width is kept; above, its brightest channel rolls into the ceiling along
// ceiling - width e^((ceiling - width - peak) / width) (C1 at the knee) and all three channels scale with it, so the hue stays.
static float3 giBounceAlbedo(float3 albedo, constant GiPixelParams &p) {
	float ceiling = p.moverBounds[91].w;
	if (!(ceiling > 0)) return albedo;
	float width = clamp(p.moverBounds[92].w, 1e-3, ceiling), knee = ceiling - width;
	float peak = max(albedo.x, max(albedo.y, albedo.z));
	if (!(peak > knee)) return albedo;
	return albedo * ((ceiling - width * exp((knee - peak) / width)) / peak);
}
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
constant bool GI_PREPARED_RECEIVER_SWITCH [[function_constant(14)]];
constant bool GI_PREPARED_RECEIVER = is_function_constant_defined(GI_PREPARED_RECEIVER_SWITCH) && GI_PREPARED_RECEIVER_SWITCH;
constant bool GI_SINGLE_PATH_SWITCH [[function_constant(13)]];
constant bool GI_SINGLE_PATH = is_function_constant_defined(GI_SINGLE_PATH_SWITCH) && GI_SINGLE_PATH_SWITCH;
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
// The trial switches' state (GI_TRY_LIGHT_MEMORY, GI_TRY_BOUNCE_REUSE) is compiled only into the pipelines of a
// frame that has the switch on. Left in while off, it kept registers live through every path at no use.
constant bool GI_LIGHT_MEMORY_SWITCH [[function_constant(2)]];
constant bool GI_HAS_LIGHT_MEMORY = is_function_constant_defined(GI_LIGHT_MEMORY_SWITCH) && GI_LIGHT_MEMORY_SWITCH;
constant bool GI_BOUNCE_REUSE_SWITCH [[function_constant(3)]];
constant bool GI_HAS_BOUNCE_REUSE = is_function_constant_defined(GI_BOUNCE_REUSE_SWITCH) && GI_BOUNCE_REUSE_SWITCH;
// GI_TRY_SECOND_PAIR: the second diffuse vertex samples lights as the first does, with the adjacent and local point
// estimators and the antithetic pair. Compiled in only while the switch is on.
constant bool GI_SECOND_PAIR_SWITCH [[function_constant(48)]];
constant bool GI_HAS_SECOND_PAIR = is_function_constant_defined(GI_SECOND_PAIR_SWITCH) && GI_SECOND_PAIR_SWITCH;
// The window sun's donor point is traced per receiver only without the shared donor cache (sun mode 3: the cache is
// off or its pass failed). Compiled in only then: present in every daylit pipeline it cost about 5% of trace time.
constant bool GI_LIVE_SOLAR_SWITCH [[function_constant(15)]];
constant bool GI_LIVE_SOLAR = is_function_constant_defined(GI_LIVE_SOLAR_SWITCH) && GI_LIVE_SOLAR_SWITCH;
// The entity-light test switch (mcopt.shade.ptgi.test.entityLights, GI_TEST_ENTITY_LIGHTS): moving lights tagged by a
// negative shape.w keep their direct light out of the temporal history (giDirectLights). Compiled in only while it is on.
constant bool GI_ENTITY_LIGHTS_SWITCH [[function_constant(47)]];
constant bool GI_ENTITY_LIGHTS = is_function_constant_defined(GI_ENTITY_LIGHTS_SWITCH) && GI_ENTITY_LIGHTS_SWITCH;
// Many lights (mcopt.shade.ptgi.test.manyLights, GI_TRY_MANY_LIGHTS): direct light resamples several emitter proposals
// for its one visibility ray (giDirectLights). Compiled in only while the switch is on.
constant bool GI_MANY_LIGHTS_SWITCH [[function_constant(53)]];
constant bool GI_MANY_LIGHTS = is_function_constant_defined(GI_MANY_LIGHTS_SWITCH) && GI_MANY_LIGHTS_SWITCH;
// Surface light paths (mcopt.shade.ptgi.test.surfacePaths, GI_TEST_SURFACE_PATHS): light subpaths start only from surface
// emitters (lava, glowstone), so point lights keep next-event estimation alone (gi_light_vertices, giStaticProposal).
// Compiled in only while the switch is on and the scene has a surface emitter.
constant bool GI_SURFACE_PATHS_SWITCH [[function_constant(56)]];
constant bool GI_SURFACE_PATHS = is_function_constant_defined(GI_SURFACE_PATHS_SWITCH) && GI_SURFACE_PATHS_SWITCH;
// Bounce sample reuse (mcopt.shade.ptgi.test.bounceReuse, ptgi_reservoirs.metal): the trace hands the light its first
// bounce found at a diffuse terrain hit to a pass of its own, which lets each texel choose among its own sample and
// those of nearby texels. Compiled in only while the switch is on; off, the path kernel is the same code as without it.
constant bool GI_RESERVOIRS_SWITCH [[function_constant(62)]];
constant bool GI_HAS_RESERVOIRS = is_function_constant_defined(GI_RESERVOIRS_SWITCH) && GI_RESERVOIRS_SWITCH;
// More paths where history is young (mcopt.shade.ptgi.test.youngPaths, mcgiyoung.h): the path kernel reads the length
// of the history each texel is about to extend (the compute filter's last output at the reprojected texel) and traces
// GI_YOUNG_EXTRA more paths where it is under GI_YOUNG_FRAMES (71). With GI_YOUNG_SKIP (72) a texel whose history is
// GI_YOUNG_SETTLED frames or more, in a held view, traces on every other frame only (a checkerboard of 8x8 tiles turning
// each frame: a SIMD group whose lanes skip apart takes as long as one that traces);
// on the other its raw alpha is GI_YOUNG_SKIPPED (a valid texel without a sample this frame), and the compute filter,
// built with the same constant, keeps that texel's history as it was. Both left undefined, nothing of this is compiled.
constant bool GI_YOUNG_PATHS_SWITCH [[function_constant(71)]];
constant bool GI_YOUNG_PATHS = is_function_constant_defined(GI_YOUNG_PATHS_SWITCH) && GI_YOUNG_PATHS_SWITCH;
constant bool GI_YOUNG_SKIP_SWITCH [[function_constant(72)]];
constant bool GI_YOUNG_SKIP = is_function_constant_defined(GI_YOUNG_SKIP_SWITCH) && GI_YOUNG_SKIP_SWITCH;
constant bool GI_YOUNG_SCHEDULE = GI_YOUNG_PATHS || GI_YOUNG_SKIP;
constant uint GI_YOUNG_EXTRA = 1;      // paths added per base path on a young texel
constant float GI_YOUNG_FRAMES = 4.;   // a history shorter than this (frames, before this one) is young
constant float GI_YOUNG_SETTLED = 128.; // a history at least this long may skip every other frame
constant float GI_YOUNG_SKIPPED = .75; // raw alpha of a texel that skipped: valid (>= .5), but below every sample's 1
// The frames a settled 8x8 tile skips with GI_YOUNG_SKIP: one of each pair, the tiles in a checkerboard that turns each frame.
static bool giYoungSkipTurn(uint2 tile, uint frame) { return ((tile.x + tile.y + frame) & 1u) != 0; }
// What counts as a fresh sample in raw alpha: .5 (valid) without the skip, which no sample's alpha (0, or 1 and up) lies
// between, so the threshold changes nothing then.
constant float GI_SAMPLE_FLOOR = GI_YOUNG_SKIP ? .875 : .5;
// Bounced light at a lower rate than direct light (mcopt.shade.ptgi.test.bounceScale, mcgibounce.h; needs bounce sample
// reuse, GI_HAS_RESERVOIRS). The path kernel runs twice. With GI_BOUNCE_SPLIT (79) it is the direct pass over every
// texel: light at the receiver and what its first segment reaches (open sky, an emitter's face, the sun at its first
// hit), and no bounce. With
// GI_BOUNCE_PASS (80) it is the bounce pass over one texel in GI_BOUNCE_CYCLE (2, 4, 9 or 16, moverBounds[80].w) on a
// lattice that turns each frame (giBounceTexel): the light leaving the first hit and everything after it, as a bounce
// sample for gi_bounce_resample, which then gives every texel the bounce of the lattice texels around it on its surface
// (the same reuse, with GI_BOUNCE_SPLIT). Both left undefined, nothing of this is compiled.
constant bool GI_BOUNCE_SPLIT_SWITCH [[function_constant(79)]];
constant bool GI_BOUNCE_SPLIT = is_function_constant_defined(GI_BOUNCE_SPLIT_SWITCH) && GI_BOUNCE_SPLIT_SWITCH;
constant bool GI_BOUNCE_PASS_SWITCH [[function_constant(80)]];
constant bool GI_BOUNCE_PASS = is_function_constant_defined(GI_BOUNCE_PASS_SWITCH) && GI_BOUNCE_PASS_SWITCH;
static uint giBounceCycle(constant GiPixelParams &p) { return max(uint(abs(p.moverBounds[80].w)), 1u); }
// The frame the lattice turns by. With the young paths' skip (moverBounds[80].w below 0) it turns every second frame: a
// settled tile traces one frame of each pair, so each of its texels meets its own turn on one traced frame per cycle of
// traced frames (turning each frame, a texel whose turns all fall on the skipped parity would never trace its bounce).
static uint giBounceFrame(constant GiPixelParams &p, uint frame) { return p.moverBounds[80].w < 0 ? frame >> 1u : frame; }
static uint giBounceSide(uint cycle) { return cycle >= 16u ? 4u : cycle >= 9u ? 3u : 2u; }
// The lattice point of an s x s block that traces bounce this frame: every block position once per cycle, the next one
// far from the last (2x2: the diagonals first; 3x3: steps of 4 along the rows; 4x4: Bayer order).
constant uchar giBounceOrder4[4] = {0, 3, 1, 2};
constant uchar giBounceOrder16[16] = {0, 10, 2, 8, 5, 15, 7, 13, 1, 11, 3, 9, 4, 14, 6, 12};
static int2 giBounceOrigin(uint cycle, uint frame) {
	if (cycle >= 16u) {
		uint j = giBounceOrder16[frame & 15u];
		return int2(j & 3u, j >> 2u);
	}
	if (cycle >= 9u) {
		uint j = (frame % 9u) * 4u % 9u;
		return int2(j % 3u, j / 3u);
	}
	uint j = giBounceOrder4[frame & 3u];
	return int2(j & 1u, j >> 1u);
}
// Whether a texel traces bounce this frame. A cycle of 2 is a checkerboard that alternates.
static bool giBounceOn(int2 at, uint cycle, uint frame) {
	if (cycle < 4u) return ((uint(at.x) + uint(at.y) + frame) & 1u) == 0u;
	int s = int(giBounceSide(cycle));
	int2 o = giBounceOrigin(cycle, frame);
	return all(((at - o) % s + s) % s == 0);
}
// The bounce pass's thread to its texel.
static uint2 giBounceTexel(uint2 lane, uint cycle, uint frame) {
	if (cycle < 4u) return uint2(2u * lane.x + ((lane.y + frame) & 1u), lane.y);
	return lane * giBounceSide(cycle) + uint2(giBounceOrigin(cycle, frame));
}
// The nearest texel that traces bounce this frame.
static int2 giBounceSnap(int2 at, uint cycle, uint frame) {
	if (cycle < 4u) return giBounceOn(at, cycle, frame) ? at : int2(at.x ^ 1, at.y);
	float s = float(giBounceSide(cycle));
	int2 o = giBounceOrigin(cycle, frame);
	return o + int2(floor(float2(at - o) / s + .5)) * int(s);
}
// What a path's first bounce found, for reuse: the hit and its normal in grid-local blocks and the radiance leaving it
// towards the receiver, before the absorption between the two. Only a hit whose radiance does not depend on where it is
// seen from is taken: diffuse terrain, with no estimator at or after it weighted by the receiver's own densities.
struct GiBounceSample {
	float3 position, normal, radiance;
	float daylight; // luminance of the part of radiance that the sky and sun carry
	bool taken;
};
// A unit vector in two 16-bit octahedral coordinates.
static uint giPackDirection(float3 n) {
	float2 oct = n.xy / max(abs(n.x) + abs(n.y) + abs(n.z), 1e-8);
	if (n.z < 0) oct = (1 - abs(oct.yx)) * select(float2(-1), float2(1), oct >= 0);
	uint2 code = uint2(round(saturate(oct * .5 + .5) * 65535.));
	return code.x | (code.y << 16u);
}
static float3 giUnpackDirection(uint packed) {
	float2 oct = float2(packed & 65535u, packed >> 16u) * (2. / 65535.) - 1.;
	float3 n = float3(oct, 1 - abs(oct.x) - abs(oct.y));
	n.xy += select(float2(1), float2(-1), n.xy >= 0) * saturate(-n.z);
	return normalize(n);
}
// A bounce sample's radiance in three half floats, its daylight share in a fourth and its normal: three words.
static uint3 giPackBounce(float3 radiance, float share, float3 normal) {
	ushort4 h = as_type<ushort4>(half4(half3(min(radiance, 60000.)), half(saturate(share))));
	return uint3(uint(h.x) | (uint(h.y) << 16u), uint(h.z) | (uint(h.w) << 16u), giPackDirection(normal));
}
static float4 giBounceRadiance(uint3 packed) {
	return float4(as_type<half4>(ushort4(packed.x & 65535u, packed.x >> 16u, packed.y & 65535u, packed.y >> 16u)));
}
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
