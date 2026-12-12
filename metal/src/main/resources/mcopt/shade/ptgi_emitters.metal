// Copyright 2026 mcopt-shade contributors. Apache-2.0.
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
// Reserve a quarter of the ordinary source distribution for a nearby exposed
// finite emitter. Direct samples and BSDF hits evaluate the same mixture.
constant float GI_NEAR_AREA_FRACTION = .25;
// Proposals resampled at the receiver for one visibility ray under the many-light switch (GI_MANY_LIGHTS), the floor
// added to each lit proposal's weight as a share of their mean weight, and the weight: unshadowed luminance.
constant uint GI_MANY_CANDIDATES = 8;
constant float GI_MANY_FLOOR = .25;
static float giManyWeight(float3 value) { return max(dot(value, float3(.2126, .7152, .0722)), 0.); }
static uint giNearbyArea(float3 origin, float3 normal, thread const GiLightSampler &sampler) {
	if (!sampler.nearAreas) return 0;
	uint side = (sampler.counts.z << (sampler.counts.w & 255u)) / 4u;
	int3 cell = int3(floor(origin));
	if (any(cell < 0) || any(cell >= int(side*4))) return 0;
	uint entry = sampler.nearAreas[giIndex(uint3(cell) >> 2, side)];
	if (!entry) return 0;
	GiLight light = sampler.lights[entry-1];
	float3 toLight = light.position.xyz-origin;
	if (dot(toLight,toLight) >= 12.25 || dot(toLight,normal) <= .02) return 0;
	return giVisibleFaces(light,origin) ? entry : 0;
}
static float giAreaSelection(float base, uint source, uint local) {
	return local ? (1-GI_NEAR_AREA_FRACTION)*base + (local == source+1 ? GI_NEAR_AREA_FRACTION : 0.) : base;
}
static float3 giFaceNormal(uint face) {
	float3 n = 0;
	n[face / 2] = (face & 1u) ? 1.0 : -1.0;
	return n;
}
// mcopt.shade.ptgi.test.look.reach (GiLampReach.java, docs/dev/PTGI_ISOLATION.md): placed light reaches as far as the
// author's block light. His light at a surface is a curve of the light level, which falls by one per block from the lamp:
// F((level - d) / 15) with shadeDlCurve, the curve his terrain and dynamic lights share and the trace's held lights already
// use; the trace's is the physical (level / 15)^2 over d^2 times the receiver's cosine. Every estimator that brings a placed
// light's emission to a receiver (light samples, BSDF hits, the point, group and adjacent estimators, at every bounce)
// multiplies it by the same gain, a function of the receiver and the light alone, so the MIS weights stay those of one
// integrand and shadows and colour follow. By default only the visible surface takes it (its light samples and the BSDF
// hits of its paths' first segment; giPixelIncoming): his curve is all the light his surfaces get, and the trace's bounce
// comes on top of it, already more than his curve far from a lamp in a closed room; look.reach.bounces gives every vertex the
// gain, so bounced light grows with it too. The gain is his curve over the trace's unoccluded light on a face turned
// toward the light, with the receiver's cosine counted down to GI_REACH_GRAZE (floors far from a lamp see it at a grazing
// angle, his light has no cosine), never below 1 (light the trace sends further than he does stays) and at most GI_REACH_CAP,
// both limits rounded over GI_REACH_KNEE and GI_REACH_CAP_KNEE (giReachRatio). The gained light is then the larger of the
// trace's and his, rounded: it falls with the distance wherever both do, for every level and strength, with no kink. Near a
// lamp the trace's hot core is above his curve, so the gain there is exactly 1. The level comes from the light's power: (level / 15)^2 = its brightest
// channel over a level-15 light's (reach.unit), exact for the placed-light rule (GiLampLight.plain); emission-map surfaces (codes 2 and 3) are left alone. With the author's cave
// look on, a receiver in a cave (his shadeCaveSurface: the cave look's strength, faded out by sky light 0 to 5) takes his cave
// torch tint and pool curve (shadeCaveTorchTint, shadeCaveTorchCurve), read from shade_m2.metal by GiLampReach, from the lamp
// on. The strength blends the gain from 1; at 0 nothing is evaluated and the frames are those without the switch.
constant float GI_REACH_CAP = 12, GI_REACH_GRAZE = .15, GI_REACH_KNEE = .25, GI_REACH_CAP_KNEE = 4;
// The gain from the ratio R of his light to the trace's: min(R, cap), then max(1, that), each corner replaced by a parabola
// tangent to both sides (C1). Both pieces are increasing and never above R times their slope's complement, so the trace's light
// times the gain (a rounded max(trace, min(his, cap x trace))) falls wherever the trace's and his do (no ring round a lamp).
static float giReachRatio(float ratio) {
	float x = ratio - GI_REACH_CAP + GI_REACH_CAP_KNEE;
	if (x > 0) ratio = x >= 2 * GI_REACH_CAP_KNEE ? GI_REACH_CAP : ratio - x * x / (4 * GI_REACH_CAP_KNEE);
	x = ratio - 1 + GI_REACH_KNEE;
	if (x <= 0) return 1;
	return x >= 2 * GI_REACH_KNEE ? ratio : 1 + x * x / (4 * GI_REACH_KNEE);
}
static GiReach giReachOf(constant GiPixelParams &p) {
	// GiLampReach.put: the w of the first nine mover bounds, which the movers' writer and readers leave alone (xyz only)
	float4 a = float4(p.moverBounds[0].w, p.moverBounds[1].w, p.moverBounds[2].w, p.moverBounds[3].w);
	float4 b = float4(p.moverBounds[4].w, p.moverBounds[5].w, p.moverBounds[6].w, p.moverBounds[7].w);
	if (!(a.x > 0) || !(a.y > 0)) return {};
	return {saturate(a.x), a.y, saturate(a.z), a.w, b.xyz, b.w, p.moverBounds[8].w, uint(p.grid.w)};
}
// The author's cave factor at a receiver, from the sky light of the air cell in front of it (1 outside the volume).
static float giReachCave(float3 receiver, float3 normal, thread const GiReach &r, GiGrid cells) {
	if (r.cave <= 0) return 0;
	int3 air = int3(floor(receiver + .5 * normal));
	float sky = any(air < 0) || any(air >= int(r.side)) ? 1. : cells[giIndex(uint3(air), r.side)].sky.x;
	return r.cave * (1 - smoothstep(0., 5. / 15., sky));
}
static float3 giReachTint(float cave, thread const GiReach &r) { return mix(float3(1), r.tint, cave); }
static float3 giReachGain(float3 receiver, float3 normal, GiLight l, thread const GiReach &r, GiGrid cells) {
	// An emission-map surface (a pack's map or a built-in mask, codes 2 and 3) has no light level: unchanged.
	if (uint(l.power.w) & 65536u) return 1;
	float3 toReceiver = receiver - l.position.xyz;
	float d2 = dot(toReceiver, toReceiver), d = sqrt(d2);
	float q = saturate(max(l.power.r, max(l.power.g, l.power.b)) / r.unit);
	if (q <= 0 || d < 1e-4) return 1;
	float b = saturate((15 * sqrt(q) - d) / 15);
	float base = shadeDlCurve(b), cave = giReachCave(receiver, normal, r, cells);
	float pool = b * b * (r.poolBase + (1 - r.poolBase) * b * b * b) + r.poolLinear * b * (1 - b);
	float target = mix(base, max(base, pool), cave);
	float3 u = toReceiver / d;
	float facing = 1;
	if (l.position.w > 0 && l.distribution.w > 0) {
		// a finite emitter: its exposed faces' area projected toward the receiver, at the surface gain
		uint mask = uint(l.distribution.w);
		float area = 0;
		for (uint face = 0; face < 6; face++)
			if (mask & (1u << face)) area += max(((face & 1u) ? 1. : -1.) * u[face / 2], 0.) * giFaceArea(l, face);
		facing = GI_SURFACE_POWER * area;
	}
	float traced = q * facing * max(-dot(normal, u), GI_REACH_GRAZE) / max(d2, .25);
	float scalar = giReachRatio(target / max(traced, 1e-20));
	return mix(float3(1), giReachTint(cave, r) * scalar, r.strength);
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
	// A built-in emission mask (mcopt.shade.ptgi.test.materials, code 3): the mask places the block's own light (its
	// uniform emission, in the mod's colour) on its glowing texels; sky.w is one over the glowing faces' mean mask, so
	// each glowing face emits on average what the uniform block's face did.
	if (GI_MATERIALS && cell.emission.w == 3) return intensity * cell.sky.w * cell.emission.rgb;
	return intensity * cell.sky.w * giTexturedMaterial(cell, normal, local, sampler.details, sampler.texels);
}
static float3 giEmitterPower(GiLight light, float3 position, float3 normal, GiGrid cells, thread const GiLightSampler &sampler) {
	if ((uint(light.power.w) & 65536u) == 0) return light.power.rgb;
	return giAuthoredPower(cells[uint(light.distribution.z)],position-floor(light.position.xyz),normal,sampler);
}
// Each traced texel remembers three stationary emitters and how often their shadow rays
// arrived. At the first surface they are nominated apart from the ordinary emitter sample,
// which excludes them. Every candidate then competes for the one visibility ray in
// proportion to its contribution times its remembered visibility, so a bright emitter
// behind a wall stops taking the ray from a dim one in view. The weights come from earlier
// frames and stay positive, which leaves the expected light unchanged.
//
// Without the memory the ordinary sample is stratified over epochs of 32 paths: each
// stratum is drawn once, so what is yet to be drawn depends on what was. The slots are
// filled and emptied by those draws. An emitter admitted when its stratum came up would
// then be counted there and again in its slot, about one percent too bright in a room of
// five lamps. Where the memory steers the sample, every choice is therefore drawn
// independently of the past.
//
// Stratification is worth more than the memory wherever most of the light arrives: each
// lamp gets its exact share every 32 paths, which the filter turns into a still image, and
// independent draws flicker along every shadow edge instead. So the memory only steers a
// texel while less than a quarter of its unshadowed light is arriving. That is decided when
// an epoch begins, from what earlier epochs learned, and holds until it ends. Otherwise
// the sample is the ordinary one, path for path, and the memory only watches it.
struct GiLightMemory {
	uint light[4]; // emitter index or ~0u; the fourth is this frame's guest from a neighbour
	float seen[4]; // running share of that emitter's shadow rays that arrived
	float rank[4]; // contribution worth holding apart, measured at this receiver
	uint fresh[4]; // counts down from 7 with each shadow ray lost since one arrived; 0 is believed hidden
	float others;  // the arrived share for all emitters outside the slots
	float lit;     // the share of this texel's unshadowed light that arrives
	uint turn;     // 1 + parity of the epoch for which engaged was decided; 0 with no history
	bool engaged;  // the memory steers this epoch's samples
	uint young;    // samples since this texel had no history, up to 7: fewer are too few to decide on
	uint3 held;    // 1 + index of each emitter nominated at this vertex; BSDF hits use the same split
	bool recall;
};
// A hidden emitter keeps a small share so that it is found again without a scene edit.
// The ordinary sample keeps an eighth of the rays while anything is remembered: lights
// outside the slots can then lose at most that factor against plain sampling.
constant float GI_MEMORY_RATE = .25, GI_MEMORY_FLOOR = 1./4096., GI_MEMORY_OTHERS_FLOOR = 1./1024., GI_MEMORY_ORDINARY = 1./7.;
// A lamp whose rays arrive in some frames and not in others sits on a shadow edge. Its share
// is then a real fraction, learned slowly so that it holds still. One ray per sample is best
// spent in proportion to light times the square root of that fraction: in proportion to the
// fraction itself, a lamp seen one frame in ten would be scaled up tenfold when it arrives.
constant float GI_MEMORY_STEADY = 1./16., GI_MEMORY_ENGAGE = .25;
constant float GI_MEMORY_OWNED = 3e38;
// The memory is often wrong at a shadow edge, where projection jitter shows a lamp in some
// frames only. A lamp believed hidden and then picked is scaled by the inverse of its share,
// so no share may fall below this fraction of what ordinary sampling gives it: the memory
// then moves at most three quarters of the rays, and no sample exceeds four ordinary ones.
constant float GI_MEMORY_TRUST = 3;
static GiLightMemory giNoLightMemory(bool recall) {
	return {{~0u, ~0u, ~0u, ~0u}, {0, 0, 0, 0}, {-1, -1, -1, -1}, {0, 0, 0, 0}, 1, 1, 0, false, 0, uint3(0), recall};
}
static uint giLightAtCell(uint cell, thread const GiLightSampler &sampler) {
	uint lo = 0, hi = sampler.counts.x;
	while (lo < hi) {
		uint mid = (lo + hi) / 2;
		if (uint(sampler.lights[mid].distribution.z) < cell) lo = mid + 1; else hi = mid;
	}
	return lo < sampler.counts.x && uint(sampler.lights[lo].distribution.z) == cell ? lo : ~0u;
}
// A slot names its emitter by cell, which survives a rebuilt emitter list, with eight
// logarithmic bits of visibility. The fourth word holds the others' share in six bits,
// each slot's three-bit count of freshness, the lit share in six, and the epoch's decision.
static float giMemoryShare(uint code, uint top, float floor) { return exp2((float(code) - float(top)) * (log2(floor) / -float(top - 1u))); }
static uint giMemoryCode(float share, uint top, float floor) {
	return uint(clamp(float(top) + .5 + log2(max(share, floor)) * (-float(top - 1u) / log2(floor)), 1., float(top)));
}
// The share of a candidate's rays that the memory expects to arrive, as its weight uses it.
static float giMemoryWeight(float seen, uint fresh) { return fresh ? sqrt(seen) : seen; }
static GiLightMemory giRecallLights(uint4 stored, thread const GiLightSampler &sampler) {
	GiLightMemory m = giNoLightMemory(true);
	for (uint k = 0; k < 3; k++) {
		uint cell = stored[k] & 0xffffffu;
		if (!cell) continue;
		m.light[k] = giLightAtCell(cell - 1, sampler);
		m.seen[k] = giMemoryShare(stored[k] >> 24, 255u, GI_MEMORY_FLOOR);
		m.fresh[k] = (stored.a >> (6u + 3u * k)) & 7u;
	}
	if (stored.a & 63u) {
		m.others = giMemoryShare(stored.a & 63u, 63u, GI_MEMORY_OTHERS_FLOOR);
		m.lit = giMemoryShare(max((stored.a >> 15u) & 63u, 1u), 63u, GI_MEMORY_OTHERS_FLOOR);
		m.turn = (stored.a >> 21u) & 3u;
		m.engaged = (stored.a >> 23u) & 1u;
		m.young = (stored.a >> 24u) & 7u;
	}
	return m;
}
static uint4 giStoreLights(GiLightMemory m, thread const GiLightSampler &sampler) {
	uint4 stored = 0;
	stored.a = giMemoryCode(m.others, 63u, GI_MEMORY_OTHERS_FLOOR) | (giMemoryCode(m.lit, 63u, GI_MEMORY_OTHERS_FLOOR) << 15u) |
	           (m.turn << 21u) | (uint(m.engaged) << 23u) | (min(m.young, 7u) << 24u);
	for (uint k = 0; k < 3; k++)
		if (m.light[k] != ~0u) {
			stored[k] = (uint(sampler.lights[m.light[k]].distribution.z) + 1) | (giMemoryCode(m.seen[k], 255u, GI_MEMORY_FLOOR) << 24);
			stored.a |= min(m.fresh[k], 7u) << (6u + 3u * k);
		}
	return stored;
}
// One nearby texel a frame offers an emitter it holds, at half its standing there. A first
// sighting crosses a surface in a few frames, and the guest stays only if it outranks a slot.
static void giBorrowLight(thread GiLightMemory &m, GiLightMemory near, uint first) {
	m.others = max(m.others, .5 * near.others);
	for (uint i = 0; i < 3; i++) {
		uint k = (first + i) % 3u, light = near.light[k];
		if (light == ~0u || light == m.light[0] || light == m.light[1] || light == m.light[2]) continue;
		m.light[3] = light;
		m.seen[3] = max(.5 * near.seen[k], GI_MEMORY_FLOOR);
		m.fresh[3] = near.fresh[k];
		return;
	}
}
// The emitter takes the weakest slot it clearly outranks. Returns that slot, or 3.
static uint giAdmitLight(thread GiLightMemory &m, uint light, float seen, float rank, uint fresh) {
	uint slot = 0;
	for (uint k=1; k<3; k++)
		if (m.light[slot] != ~0u && (m.light[k] == ~0u || m.rank[k] < m.rank[slot])) slot = k;
	if (m.light[slot] != ~0u && rank <= 1.5*m.rank[slot]) return 3;
	m.light[slot] = light;
	m.seen[slot] = seen;
	m.rank[slot] = rank;
	m.fresh[slot] = fresh;
	return slot;
}
// The discrete probability with which the ordinary sample proposes this emitter.
static float giOrdinaryChance(float3 p, float3 n, GiLight l, uint index, thread const GiLightSampler &sampler, bool area, uint localArea) {
	float base = sampler.counts.y ? giEmitterProbability(p,n,l,sampler) : area ? l.areaDistribution.y : l.distribution.y;
	return giAreaSelection(base,index,localArea);
}
// A binary search by cell index avoids a per-hit loop over all emitters.
static float3 giHitEmission(uint cell, float3 origin, float3 receiverNormal, float3 direction, float distance, float3 normal, float bsdfPdf,
                            thread const GiLightSampler &sampler, GiGrid cells, float previousCameraAreaPdf, uint localArea, uint3 held = uint3(0)) {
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
	float base = giEmitterProbability(origin,receiverNormal,l,sampler);
	// A remembered emitter is nominated outright at the previous vertex.
	float selection = any(held == lo+1) ? 1. : giAreaSelection(base,lo,localArea);
	float pdf = giAreaPdf(l,origin,direction,distance,normal,selection);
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
	if (sampler.reach.strength > 0) power *= giReachGain(origin, receiverNormal, l, sampler.reach, cells);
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
	uint sourceIndex;
	float strength; // luminance this emitter sends here unoccluded: the value times its selection probability
	float chance;   // that selection probability
};
// A nominated rectangle contains at most sixteen equal-RGB, cell-centred point
// lights. Integrate the unobstructed cosine falloff and sample a real member
// in proportion to its contribution. Only visibility and transmission remain
// stochastic. The ordinary emitter sample excludes the whole rectangle.
struct GiPointGroup { uint lower, upperCount; ushort source[16]; };
struct GiPointRegion { uint lower, upperCount; };
static uint3 giPointCorner(uint packed) { return uint3(packed,packed>>8,packed>>16)&255u; }
static float4 giPanelRow(float4 radial2, float4 facing, float row, float rowNormal, uint width) {
	float4 d2 = radial2 + row * row;
	float4 flux = max(facing + row * rowNormal, 0.) * rsqrt(max(d2, .000016)) / max(d2, .25);
	return select(float4(0), flux, (uint4(0, 1, 2, 3) < width) & (d2 > .000016));
}
static GiDirectSample giGroupLight(uint3 lower, uint3 upper, device const ushort *indices, device const GiLight *lights,
                                   float3 origin, float3 normal, float sample) {
	uint3 span = upper - lower;
	// The publisher walks two increasing axes, with the first contiguous in source[].
	uint columnAxis = span.x == 0 ? 1u : 0u;
	uint rowAxis = span.z == 0 ? 1u : 2u;
	uint fixedAxis = 3u - columnAxis - rowAxis;
	uint width = span[columnAxis] + 1u, height = span[rowAxis] + 1u;
	float3 delta = float3(lower) + .5 - origin;
	float4 column = delta[columnAxis] + float4(0, 1, 2, 3);
	float4 radial2 = column * column + delta[fixedAxis] * delta[fixedAxis];
	float4 facing = column * normal[columnAxis] + delta[fixedAxis] * normal[fixedAxis];
	float4 rows = 0;
	for (uint i = 0; i < height; i++)
		rows[i] = dot(giPanelRow(radial2, facing, delta[rowAxis] + i, normal[rowAxis], width), float4(1));
	float total = dot(rows, float4(1));
	if (total <= 0) return {};
	float target = sample * total;
	uint y = 0;
	while (y + 1 < height && target >= rows[y]) {
		target -= rows[y++];
	}
	float4 weights = giPanelRow(radial2, facing, delta[rowAxis] + y, normal[rowAxis], width);
	uint x = 0;
	while (x + 1 < width && target >= weights[x]) {
		target -= weights[x++];
	}
	uint member = y * width + x, index = indices ? indices[member] : member;
	GiLight light = lights[index];
	float3 d = light.position.xyz - origin;
	float distance = length(d);
	return {light.power.rgb * total, d / distance, distance, 0, 0u, index};
}
static GiDirectSample giStaticProposal(float3 p, float3 n, thread const GiLightSampler &sampler,
                                       bool area, GiPortalGuide guide, thread uint &rng, GiGrid cells, GiScatter scatter,
                                       GiSamplePixel sample, float cameraAreaPdf, bool unpaired = false,
                                       bool alternateStratum = false, uint excludedPoint = ~0u,
                                       GiPointRegion localGroup = {}, float2 sourceChoice = -1, uint excludedSecond = ~0u, uint localArea = 0,
                                       uint3 held = uint3(0), uint nominated = ~0u, float2 rotation = 0) {
	uint count=sampler.counts.x;
	if (!count || (localGroup.upperCount >> 24) == count) return {};
	device const GiLight *lights=sampler.lights;
	float2 choice = sample.active ? giLightPair(sample, 1u, count > 1 && excludedPoint == ~0u && !localGroup.upperCount) : sourceChoice;
	if (alternateStratum && choice.x >= 0) choice = fract(choice + .5);
	if (GI_MANY_LIGHTS && choice.x >= 0) choice = fract(choice + rotation);
	float u = choice.x >= 0 ? choice.x : giRandom(rng);
	uint lo=0;
	GiLight l;
	uint sourceIndex;
	float selection;
	bool nearby = localArea && u < GI_NEAR_AREA_FRACTION;
	if (localArea && !nearby) u = (u-GI_NEAR_AREA_FRACTION)/(1-GI_NEAR_AREA_FRACTION);
	if (nominated != ~0u) {
		sourceIndex = nominated;
		l = lights[sourceIndex];
		selection = 1;
	} else if (nearby) {
		sourceIndex = localArea-1;
		l = lights[sourceIndex];
		selection = giEmitterProbability(p,n,l,sampler);
	} else if (sampler.counts.y) {
		device const GiLightBin *bins=giReceiverBins(p,n,sampler);
		uint hi=sampler.counts.y-1;
		while(lo<hi){uint mid=(lo+hi)/2;if(bins[mid].cdf<u)lo=mid+1;else hi=mid;}
		GiLightBin bin=bins[lo];
		u = choice.y >= 0 ? choice.y : giRandom(rng);
		lo=bin.first;hi=lo+bin.count-1;
		while(lo<hi){uint mid=(lo+hi)/2;if(sampler.references[mid].cdf<u)lo=mid+1;else hi=mid;}
		uint index = sampler.references[lo].index;
		sourceIndex = index;
		if (index == excludedPoint || index == excludedSecond) return {};
		l=lights[index];
		selection=bin.probability*l.areaDistribution.z;
		if (localGroup.upperCount && l.position.w==0) {
			uint3 cell=uint3(l.position.xyz);
			if (all(cell>=giPointCorner(localGroup.lower)) && all(cell<=giPointCorner(localGroup.upperCount)))
				return {};
		}
	} else {
		uint hi=count-1;
		while(lo<hi) {
			uint mid=(lo+hi)/2;
			float cdf=area?lights[mid].areaDistribution.x:lights[mid].distribution.x;
			if(cdf<u)lo=mid+1;else hi=mid;
		}
		sourceIndex = lo;
		if (lo == excludedPoint || lo == excludedSecond) return {};
		l=lights[lo];
		selection=area?l.areaDistribution.y:l.distribution.y;
	}
	if (nominated == ~0u) {
		if (any(held == sourceIndex+1)) return {};
		selection = giAreaSelection(selection,sourceIndex,localArea);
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
	// Under surface light paths no light subpath starts at a point light, so its next-event sample keeps the whole weight.
	if (GI_HAS_LIGHT_PATHS && !GI_SURFACE_PATHS && !surface && l.position.w==0 && cameraAreaPdf>0) {
		float lightAreaPdf=l.areaDistribution.y*cosine/(4*GI_PI*d2);
		scale*=giMis(selection*cameraAreaPdf,lightAreaPdf);
	}
	float3 value = response*emitted*scale;
	if (sampler.reach.strength > 0) value *= giReachGain(p, n, l, sampler.reach, cells);
	return {value,direction,dist,0,count==1 && !surface ? 0x8000u : 0u, sourceIndex, dot(value,float3(.2126,.7152,.0722))*selection, selection};
}
// The receiver table nominates a point or a coplanar group. Its contribution
// is a separate integral, excluded from ordinary emitter sampling at this vertex.
static uint giLocalPoint(float3 origin, float3 normal, thread const GiLightSampler &sampler,
                         GiSamplePixel sample, thread uint &rng, thread GiPointRegion &region, thread GiDirectSample &point) {
	if (!(sampler.counts.w & 1024u) || !sampler.counts.y) return ~0u;
	uint side = (sampler.counts.z << (sampler.counts.w & 255u)) / 2;
	uint3 cell = min(uint3(max(origin, 0.)) / 2u, uint3(side-1));
	float3 n = abs(normal);
	uint axis = n.x > n.y ? 0u : 1u;
	if (n.z > n[axis]) axis = 2u;
	device const ushort *indices = reinterpret_cast<device const ushort *>(sampler.references + sampler.counts.x);
	uint entry = indices[6*giIndex(cell, side) + 2*axis + uint(normal[axis] > 0)];
	if (!entry) return ~0u;
	uint index=entry-1;
	if (entry & 0x8000u) {
		device const GiPointGroup *groups=reinterpret_cast<device const GiPointGroup *>(indices+6u*side*side*side);
		device const GiPointGroup &group=groups[entry&0x7fffu];
		region = {group.lower, group.upperCount};
		point = giGroupLight(giPointCorner(group.lower), giPointCorner(group.upperCount), group.source, sampler.lights,
		                     origin, normal, sample.active ? giLightPair(sample,4u).x : giRandom(rng));
		return ~0u;
	}
	GiLight light = sampler.lights[index];
	float3 delta = light.position.xyz - origin;
	float facing=dot(delta,normal);
	if (facing <= .05) return ~0u;
	float d2 = dot(delta, delta), distance = sqrt(d2);
	float3 direction = delta / distance;
	float cosine = dot(normal, direction);
	float scale=cosine/max(d2,.25);

	point = {light.power.rgb * scale, direction, distance, 0, 0u, index};
	return index;
}
struct GiShadowEdit {
	constant GiChanges *bounds;
	bool crosses;
};
static bool giCrossesEdit(float3 origin, float3 direction, float distance, constant GiChanges &bounds) {
	float2 interval = float2(.001,distance);
	for (uint axis=0; axis<3; axis++) {
		float d = direction[axis];
		interval = giClipSlab(interval,origin[axis],abs(d)<1e-8 ? 0 : 1./d,bounds.minimum[axis],bounds.maximum[axis]);
	}
	return interval.y > interval.x;
}
// After the visibility ray: a remembered emitter updates its own share and the ordinary
// sample the share of everything else. An emitter that arrived may take a slot. So may
// a hidden one that takes half the ordinary proposals or more: holding it apart is what
// lets the remaining emitters be proposed at all. While the memory only watches, the
// ordinary sample may have drawn an emitter that a slot holds.
static void giLearnLight(thread GiLightMemory &m, bool engaged, uint picked, GiDirectSample traced, float3 arrived, float expected) {
	float visible = saturate(max(arrived.r,max(arrived.g,arrived.b)));
	uint slot = 3;
	if (engaged) {
		m.lit = mix(m.lit,expected,.5);
		if (picked >= 3) slot = picked-3;
	} else if (picked == 1) {
		// An ordinary sample arrives as often as the unshadowed light does.
		m.lit = mix(m.lit,visible,.125);
		for (uint i=0; i<3; i++)
			if (m.light[i] == traced.sourceIndex) slot = i;
	}
	if (slot < 3) {
		uint k = slot;
		// Quick while the lamp is believed hidden or has just been found, steady once it comes and goes.
		bool known = m.fresh[k] > 0;
		m.fresh[k] = visible > 0 ? 7u : max(m.fresh[k],1u)-1u;
		m.seen[k] = max(mix(m.seen[k],visible,known && m.fresh[k] ? GI_MEMORY_STEADY : GI_MEMORY_RATE),GI_MEMORY_FLOOR);
		return;
	}
	if (picked != 1) return;
	m.others = max(mix(m.others,visible,GI_MEMORY_RATE),GI_MEMORY_OTHERS_FLOOR);
	float gain = traced.strength*max(visible,traced.chance >= .5 ? 1. : 0.);
	if (gain <= 0 || any(uint3(m.light[0],m.light[1],m.light[2]) == traced.sourceIndex)) return;
	giAdmitLight(m,traced.sourceIndex,visible > 0 ? .5+.5*visible : .125,gain,visible > 0 ? 7u : 0u);
}
// mcopt.shade.ptgi.test.entityShade (GI_RAY_ACTOR_SHADE in mcgipixel.m, on by default): a shadow ray without a signature
// bit of its own (marker 0: an area or surface light's, the lamps one places) that an entity blocks marks the receiver with
// GI_ACTOR_TOUCHED, which gi_pixel_trace keeps over a few frames to shorten the history where such a shadow arrives or leaves.
// Only the diffuse trace is built with it.
constant bool GI_ACTOR_SHADE_SET [[function_constant(140)]];
constant bool GI_ACTOR_SHADE = is_function_constant_defined(GI_ACTOR_SHADE_SET) && GI_ACTOR_SHADE_SET;
constant uint GI_ACTOR_TOUCHED = 1u << 16;
static float3 giLightVisibility(float3 origin, float3 direction, float distance, float core, GiAcceleration scene,
                                 device const GiActorArgs &actors, GiGrid cells, uint side, constant GiAbsorbers &absorbers,
                                 intersection_function_table<triangle_data, instancing> alpha, uint marker, thread uint *actorShadow,
                                 thread GiShadowEdit *edit = nullptr) {
	// A negative core marks the player's own held light (giOwnLightCore): the player's own model, the actor draws
	// info.z .. info.z + info.w - 1 that playerInLight records, is the body carrying the light and never shadows it, at any
	// distance; terrain and every other entity still do.
	bool own = core < 0;
	core = abs(core);
	GiIntersector shadow;
	shadow.assume_geometry_type(geometry_type::triangle);
	// On a publication frame the nearest blocker says how much of the segment the edit could change.
	shadow.accept_any_intersection(!edit && (!GI_HAS_ACTORS || actors.info.y == 0 || (core == 0 && marker == 0)));
	float end = max(.001, distance - .003);
	auto hit = shadow.intersect(ray(origin, direction, .001, end), scene, alpha);
	// The segment matters on either side of a change: a newly closed shutter shadows it (its nearest blocker then lies
	// in the changed cells), while removing that shutter reveals the light. The part beyond a nearer blocker does not.
	if (edit && !edit->crosses)
		edit->crosses = giCrossesEdit(origin,direction,hit.type != intersection_type::none ? hit.distance + .01 : distance,*edit->bounds);
	if (hit.type != intersection_type::none) {
		if (!GI_HAS_ACTORS || !actors.info.y || hit.instance_id != actors.info.x) return 0;
		bool holder = own && hit.geometry_id - actors.info.z < actors.info.w;
		if (!holder && hit.distance < distance - core) {
			if (actorShadow) *actorShadow |= GI_ACTOR_SHADE && marker == 0 ? GI_ACTOR_TOUCHED : marker;
			return 0;
		}
		// The frame's delta-light centre may lie inside its own torch, held object
		// or luminous body. Treat geometry inside the source core, and the holder's
		// own model, as part of this finite emitter. Terrain still shadows right up
		// to the source's centre.
		if (shadow.intersect(ray(origin, direction, max(.001, hit.distance - .001), end), scene, 1u, alpha).type != intersection_type::none) return 0;
	}
	return giTransmission(origin, direction, distance, cells, side, absorbers);
}
// A moving light's source core for giLightVisibility: geometry within 0.75 block of it is part of the source. The player's
// own light (shape.y 1: DynLights puts what the player holds at the eye, as the raster lights it) passes the core negated,
// so the player's model never shadows it: in first person the traced model hangs its arms at its sides (the game draws the
// first-person arm and item elsewhere), and in third person the light sits in the head, so the arms below it, the held
// item and the body would cast shadows a carried torch never casts (forward across the floor, or out to either side).
static float giMovingCore(float4 shape) {
	float core = min(.75, shape.x);
	return shape.y > .5 ? -max(core, 1e-3) : core;
}
// Each point proposal carries its actual RGB and shadow segment. When two nearby
// lamps compete within one receiver voxel, their sum shares one visibility ray.
static GiDirectSample giAdjacentSample(float3 origin, float3 normal, GiLight light, uint index) {
	float3 delta = light.position.xyz - origin;
	float distance2 = dot(delta, delta), facing = dot(normal, delta);
	if (facing <= 0 || distance2 <= .004*.004) return {};
	float distance = sqrt(distance2);
	float3 value = light.power.rgb * (facing / (distance * max(distance2,.25)));
	return {value, delta / distance, distance, 0, 0x8000u, index};
}
static uint giAdjacentPoint(float3 origin, float3 normal, uint side, thread const GiLightSampler &sampler,
                            GiSamplePixel sample, thread uint &rng, thread uint &second, thread GiDirectSample &point) {
	if (!(sampler.counts.w & 2048u)) return ~0u;
	int3 cell = int3(floor(origin));
	if (any(cell < 0) || any(cell >= int(side))) return ~0u;
	uint bricks = side / 4;
	uint page = sampler.nearPoints[giIndex(uint3(cell) >> 2, bricks)];
	if (!page) return ~0u;
	uint slot = bricks*bricks*bricks + 64*((page & 0x7fffu)-1) + giIndex(uint3(cell) & 3u,4u);
	uint first = sampler.nearPoints[slot];
	if (!first) return ~0u;
	point = giAdjacentSample(origin,normal,sampler.lights[first-1],first-1);
	if (!any(point.value > 0)) return ~0u;
	if (!(page & 0x8000u)) return first-1;
	uint other = sampler.nearPoints[slot+64];
	if (!other) return first-1;
	GiDirectSample alternate = giAdjacentSample(origin,normal,sampler.lights[other-1],other-1);
	if (!any(alternate.value > 0)) return first-1;
	const float3 luma = float3(.2126,.7152,.0722);
	float w = dot(point.value,luma), otherWeight = dot(alternate.value,luma);
	float total = w + otherWeight;
	float choice = giRandom(rng);
	if (sample.active) {
		choice = giPrimaryVisibilityChoice(sample,choice,0x293f1f63u);
		// Neighbouring voxels can rank the same two lights in reverse.
		if (first > other) choice = 1-choice;
	}
	if (choice*total < otherWeight) {
		point = alternate;
		point.value *= total / otherWeight;
	} else {
		point.value *= total / w;
	}
	point.shadowBit = 0;
	second = other-1;
	return first-1;
}
static float3 giDirectLights(float3 origin, float3 normal, GiAcceleration scene, GiGrid cells,
                             thread const GiLightSampler &sampler, constant GiPixelParams &p, GiPortalGuide guide, thread uint &rng,
                             constant GiAbsorbers &absorbers, intersection_function_table<triangle_data, instancing> alpha,
                             thread float *reactivity = nullptr, thread uint *actorShadow = nullptr, GiScatter scatter = {}, GiSamplePixel sample = {}, float cameraAreaPdf = 0,
                             thread GiShadowEdit *edit = nullptr, thread float *powerChange = nullptr, bool pairIndirect = false, thread float3 *directHand = nullptr, uint localArea = 0,
                             thread GiLightMemory *memory = nullptr) {
	const float3 luminance = float3(.2126, .7152, .0722);
	float3 adjacentLight = 0;
	GiDirectSample chosen = {};
	// Which static candidate holds the visibility ray: 1 the ordinary sample, 2 the local point, 3+ a remembered emitter.
	uint picked = 1;
	bool recall = false, engaged = false;
	float expected = 1;
	if (memory) memory->held = 0;
	if (p.settings.w > .5) {
		bool area = p.settings.w > 1.5;
		GiDirectSample point = {};
		GiPointRegion group = {};
		uint excluded = ~0u, excludedSecond = ~0u;
		if ((sampler.counts.w & 4096u) && scatter.strength == 0 && cameraAreaPdf == 0) {
			// All stationary emitters belong to this panel. Integrate its open light at
			// either diffuse vertex, then trace a real member for visibility or glass.
			uint count = sampler.counts.x;
			float pick = sample.active ? giLightPair(sample, 4u).x : giRandom(rng);
			point = giGroupLight(uint3(sampler.lights[0].position.xyz), uint3(sampler.lights[count-1].position.xyz),
			                     nullptr, sampler.lights, origin, normal, pick);
			group.upperCount = count << 24;
			if (sampler.reach.strength > 0 && any(point.value > 0))
				point.value *= giReachGain(origin, normal, sampler.lights[point.sourceIndex], sampler.reach, cells);
		} else if ((sample.active || pairIndirect) && scatter.strength == 0 && (cameraAreaPdf == 0 || GI_SURFACE_PATHS)) {
			// A vertex that light subpaths can reach (cameraAreaPdf > 0) keeps the ordinary single proposal, whose weights
			// those subpaths' densities match. Under surface light paths no subpath starts at a point light, so the point
			// estimators and the pair, whose area proposals keep their own weights, stay (GI_SURFACE_PATHS).
			excluded = giAdjacentPoint(origin, normal, uint(p.grid.w), sampler, sample, rng, excludedSecond, point);
			bool adjacent = excluded != ~0u;
			if (!adjacent) excluded = giLocalPoint(origin, normal, sampler, sample, rng, group, point);
			// look.reach: the member, point or adjacent lamp this estimate traces (chosen without the gain, which only
			// reweights it)
			if (sampler.reach.strength > 0 && any(point.value > 0))
				point.value *= giReachGain(origin, normal, sampler.lights[point.sourceIndex], sampler.reach, cells);
			if (sample.active && (adjacent || group.upperCount) && any(point.value > 0)) {
				adjacentLight = point.value * giLightVisibility(origin, point.direction, point.distance, 0,
					scene, *sampler.actors, cells, uint(p.grid.w), absorbers, alpha, point.shadowBit, actorShadow, edit);
				point = {};
			}
		}
		// At the first diffuse bounce, a local estimate and its ordinary complement
		// compete for one visibility ray. Otherwise use the two antithetic proposals.
		bool pairSuffix = pairIndirect && sampler.counts.x > 1 && scatter.strength == 0 && (cameraAreaPdf == 0 || GI_SURFACE_PATHS) &&
		                  excluded == ~0u && !group.upperCount;
		float2 suffixChoice = -1;
		if (pairSuffix) {
			// The same two uniform coordinates identify the bin and its member.
			// The second proposal rotates both by half a turn. Each has the
			// original source distribution, including for finite emissive faces.
			suffixChoice.x = giRandom(rng);
			suffixChoice.y = giRandom(rng);
		}
		recall = memory && memory->recall && sample.active && scatter.strength == 0 && cameraAreaPdf == 0 &&
		         sampler.counts.x > 1 && !(sampler.counts.w & 4096u);
		if (recall) {
			uint turn = 1u + ((sample.index >> 5u) & 1u);
			if (memory->turn != turn) {
				// A texel without history is steered until it has enough samples to decide on.
				memory->engaged = !memory->turn || memory->young < 7u || memory->lit < GI_MEMORY_ENGAGE;
				memory->turn = turn;
			}
			memory->young = min(memory->young+1u,7u);
			engaged = memory->engaged;
			memory->held = uint3(0);
			expected = memory->others;
		}
		GiDirectSample remembered[4] = {};
		float3 standing = 0, reach = 0;
		uint3 held = 0;
		uint uncovered = 0;
		// The ordinary sample of this vertex: stratified with its epoch, or independent where the memory steers.
		GiSamplePixel ordinarySample = sample;
		if (engaged) {
			ordinarySample.active = false;
			for (uint k=0; k<4; k++) {
				uint index = memory->light[k];
				memory->rank[k] = -1;
				if (index == ~0u) continue;
				GiLight l = sampler.lights[index];
				// The adjacent, local and nearby-area estimators already own their emitters.
				bool owned = index == excluded || index == excludedSecond || index+1 == localArea;
				if (!owned && group.upperCount && l.position.w == 0) {
					uint3 cell = uint3(l.position.xyz);
					owned = all(cell >= giPointCorner(group.lower)) && all(cell <= giPointCorner(group.upperCount));
				}
				if (owned) { memory->rank[k] = GI_MEMORY_OWNED; continue; }
				remembered[k] = giStaticProposal(origin,normal,sampler,area,guide,rng,cells,scatter,sample,cameraAreaPdf,
				                                 false,false,~0u,{},-1,~0u,0,uint3(0),index);
				// With nothing to send here it stays nominated, as this sample stood for it,
				// and gives its slot to the first emitter that has.
				if (remembered[k].strength <= 0) { memory->rank[k] = 0; continue; }
				bool dominant = giOrdinaryChance(origin,normal,l,index,sampler,area,localArea) >= .5;
				memory->rank[k] = remembered[k].strength*(dominant ? 1. : memory->seen[k]);
			}
			if (memory->light[3] != ~0u && memory->rank[3] > 0 && memory->rank[3] != GI_MEMORY_OWNED) {
				uint slot = giAdmitLight(*memory,memory->light[3],memory->seen[3],memory->rank[3],memory->fresh[3]);
				if (slot < 3) remembered[slot] = remembered[3];
			}
			memory->light[3] = ~0u;
			for (uint k=0; k<3; k++) {
				if (memory->light[k] == ~0u || memory->rank[k] == GI_MEMORY_OWNED) continue;
				held[k] = memory->light[k]+1;
				reach[k] = remembered[k].strength;
				standing[k] = reach[k]*giMemoryWeight(memory->seen[k],memory->fresh[k]);
				// A scene edit on the way can uncover it. Applied after this frame's choice.
				if (edit && giCrossesEdit(origin,remembered[k].direction,remembered[k].distance,*edit->bounds)) uncovered |= 1u << k;
			}
			memory->held = held;
		}
		chosen = giStaticProposal(origin, normal, sampler, area, guide, rng, cells, scatter, ordinarySample, cameraAreaPdf,
		                          false, false, excluded, group, suffixChoice, excludedSecond, localArea, held);
		bool paired = pairSuffix || (sample.active && sampler.counts.x > 1 && excluded == ~0u && !group.upperCount);
		if (GI_MANY_LIGHTS && paired && ordinarySample.active && sampler.counts.x > 2) {
			// Many lights, at the receiver: the pair below becomes GI_MANY_CANDIDATES proposals on a rank-1 lattice of
			// rotations of the same two coordinates (the pair's (.5,.5) sibling among them), so every bin holding an
			// eighth of the receiver's light is proposed on every path. Each proposal alone has the ordinary
			// distribution, so choosing one in proportion to any positive weight and scaling it by the mean weight over
			// its own keeps the expected light (resampled importance sampling). The weight is the proposal's unshadowed
			// luminance plus a floor of GI_MANY_FLOOR times their mean: the weight cannot see a wall, and without the
			// floor a dim lamp in view of a bright one behind a wall is chosen so rarely, and scaled so far, that it
			// flickers. (At the first bounce eight proposals cost more trace time than they save noise.)
			uint candidates = min(sampler.counts.x, GI_MANY_CANDIDATES);
			float weights[GI_MANY_CANDIDATES];
			uint sources[GI_MANY_CANDIDATES];
			weights[0] = giManyWeight(chosen.value);
			sources[0] = chosen.sourceIndex;
			float open = weights[0];
			uint lit = weights[0] > 0;
			for (uint k = 1; k < GI_MANY_CANDIDATES; k++) {
				weights[k] = 0;
				sources[k] = 0;
				if (k >= candidates) continue;
				float2 rotation = float2(float(k), float((3u*k) % candidates))/float(candidates);
				GiDirectSample proposal = giStaticProposal(origin,normal,sampler,area,guide,rng,cells,scatter,ordinarySample,cameraAreaPdf,
				                                          false,false,excluded,{},suffixChoice,~0u,localArea,held,~0u,rotation);
				weights[k] = giManyWeight(proposal.value);
				sources[k] = proposal.sourceIndex;
				open += weights[k];
				lit += weights[k] > 0;
			}
			if (open > 0) {
				float least = GI_MANY_FLOOR*open/float(lit), total = 0;
				for (uint k = 0; k < GI_MANY_CANDIDATES; k++)
					if (weights[k] > 0) { weights[k] += least; total += weights[k]; }
				// The choice stays stratified with the epoch, as the pair's is, and each emitter keeps its interval of it
				// in emitter order, whichever rotation brought it: otherwise a lamp's interval moves from path to path and
				// the stratification turns into flicker.
				float target = giPrimaryVisibilityChoice(sample, giRandom(rng), 0x55a351bbu)*total, topEnd = -1;
				uint pick = ~0u, top = 0;
				for (uint j = 0; j < GI_MANY_CANDIDATES; j++) {
					if (weights[j] <= 0) continue;
					float before = 0;
					for (uint i = 0; i < GI_MANY_CANDIDATES; i++)
						if (sources[i] < sources[j] || (sources[i] == sources[j] && i < j)) before += weights[i];
					float end = before+weights[j];
					if (target >= before && target < end) pick = j;
					if (end > topEnd) { topEnd = end; top = j; }
				}
				// Rounding can leave the target past the last interval, which then takes it.
				if (pick == ~0u) pick = top;
				// Proposals at the receiver draw no random numbers, so the one chosen is traced again rather than kept.
				if (pick) {
					float2 rotation = float2(float(pick), float((3u*pick) % candidates))/float(candidates);
					chosen = giStaticProposal(origin,normal,sampler,area,guide,rng,cells,scatter,ordinarySample,cameraAreaPdf,
					                          false,false,excluded,{},suffixChoice,~0u,localArea,held,~0u,rotation);
				}
				chosen.value *= total/(float(candidates)*weights[pick]);
			}
		} else if (paired) {
			// Each candidate estimates the full RGB incident light with its own MIS weight.
			// Resample their average by luminance so the pair needs one visibility ray.
			GiDirectSample alternate = giStaticProposal(origin,normal,sampler,area,guide,rng,cells,
			                                           scatter,ordinarySample,cameraAreaPdf,false,true,excluded,{},suffixChoice,~0u,localArea,held);
			float firstWeight = dot(chosen.value,luminance), secondWeight = dot(alternate.value,luminance);
			float sum = firstWeight + secondWeight;
			if (sum > 0) {
				float decision = giRandom(rng);
				if (ordinarySample.active) {
					// The antithetic samples can exchange places each frame. Tie the
					// stratum to the emitter identity so the same source keeps its interval.
					decision = giPrimaryVisibilityChoice(sample, decision, 0x55a351bbu);
					if (chosen.sourceIndex > alternate.sourceIndex) decision = 1 - decision;
				}
				bool chooseSecond = decision*sum < secondWeight || firstWeight == 0;
				if (chooseSecond) chosen = alternate;
				chosen.value *= .5*sum / (chooseSecond ? secondWeight : firstWeight);
			}
		}
		if (recall && edit && any(chosen.value > 0) && giCrossesEdit(origin,chosen.direction,chosen.distance,*edit->bounds))
			uncovered |= 16u;
		if (any(standing > 0)) {
			// The candidates cover disjoint emitters, so one of them may carry the whole
			// estimate at any positive probability.
			float ordinary = dot(chosen.value,luminance), nominated = dot(point.value,luminance);
			// Unshadowed light of all candidates, and how much of it the memory expects to arrive.
			float open = ordinary+nominated+reach.x+reach.y+reach.z;
			expected = (ordinary*memory->others+nominated+reach.x*memory->seen[0]+reach.y*memory->seen[1]+reach.z*memory->seen[2])/open;
			float others = sqrt(memory->others);
			float believed = ordinary*others+nominated+standing.x+standing.y+standing.z;
			float least = believed/(open*GI_MEMORY_TRUST);
			standing = max(standing,reach*least);
			float kept = standing.x+standing.y+standing.z;
			if (ordinary > 0) ordinary = max(ordinary*max(others,least),kept*GI_MEMORY_ORDINARY);
			float weights[5] = {ordinary, nominated, standing.x, standing.y, standing.z};
			float all = weights[0]+weights[1]+kept;
			// The weights follow earlier choices, so this one must not be stratified with them.
			float target = giRandom(rng)*all;
			uint pick = 0;
			for (uint i=0; i<5; i++) {
				if (weights[i] <= 0) continue;
				pick = i;
				if (target < weights[i]) break;
				target -= weights[i];
			}
			if (pick == 1) chosen = point;
			else if (pick > 1) chosen = remembered[pick-2];
			chosen.value *= all/weights[pick];
			picked = pick+1;
		} else if (any(point.value > 0)) {
			// The nominated point or panel is disjoint from its complement. Both estimates
			// share one luminance-weighted visibility sample.
			float remaining = dot(chosen.value, luminance);
			float pointWeight = dot(point.value, luminance);
			float combined = remaining + pointWeight;
			float choice = 0;
			if (remaining > 0) {
				choice = giRandom(rng);
				if (sample.active && !engaged) choice = giPrimaryVisibilityChoice(sample, choice, 0x9da02b9du);
			}
			if (pointWeight > 0 && choice * combined < pointWeight) {
				chosen = point;
				chosen.value *= combined / pointWeight;
				picked = 2;
			} else if (remaining > 0) {
				chosen.value *= combined / remaining;
			}
		}
		if (uncovered & 16u) memory->others = 1;
		for (uint k=0; k<3; k++)
			if (uncovered & (1u << k)) { memory->seen[k] = max(memory->seen[k],.5); memory->fresh[k] = 7u; }
	}
	float selected = dot(chosen.value,luminance), total = selected;
	if (!sampler.moving) {
		if (selected<=0) return adjacentLight;
		float3 arrived = giLightVisibility(origin,chosen.direction,chosen.distance,chosen.core,scene,*sampler.actors,cells,uint(p.grid.w),absorbers,alpha,selected == total ? chosen.shadowBit : 0u,actorShadow,edit);
		if (recall) giLearnLight(*memory,engaged,picked,chosen,arrived,expected);
		return adjacentLight + chosen.value*arrived;
	}
	constant ShadeDynLights &moving = *sampler.moving;
	float3 relative = origin + p.grid.xyz;
	uint2 candidates = shadeDlMask(moving,relative);
	uint movingCount = popcount(candidates.x) + popcount(candidates.y);
	bool exact = selected<=0 && movingCount<=2;
	float3 result = adjacentLight;
	// look.reach with the author's cave look: his raster tints held and entity lights in caves too (shadeCaveDynamicColor);
	// their curve is already his
	bool caveTinted = sampler.reach.strength > 0 && sampler.reach.cave > 0;
	float3 caveTint = caveTinted ? mix(float3(1), giReachTint(giReachCave(origin, normal, sampler.reach, cells), sampler.reach), sampler.reach.strength) : 1;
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
			if (caveTinted) value *= caveTint;
			float weight = dot(value, float3(.2126, .7152, .0722));
			if (weight <= 0) continue;
			float lampReactivity = lamp.shape.w, lampPower = moving.powerChange[index];
			// GI_ENTITY_LIGHTS: shape.w below zero tags an entity light whose direct light the compute filter keeps out of
			// its history, as it does the camera light's (p.moving.w 2: the separate channel exists this frame). -1 - r: a
			// mobile source, r its reactivity, which its bounced light still needs. Below -3: a brief event (lightning, an
			// explosion, a firework burst), which reaches only first surfaces and leaves the history alone. Without the
			// separate channel (MetalFX) both are ordinary lights, an event with full reactivity.
			bool separate = false;
			if (GI_ENTITY_LIGHTS && lampReactivity < 0) {
				bool event = lampReactivity < -3;
				separate = p.moving.w > 1.5;
				if (separate && event && !directHand) {
					if (!reactivity) continue; // a bounce vertex
					separate = false;          // a plant: no separate channel there
				}
				lampReactivity = event ? (separate ? 0. : 1.) : -lampReactivity - 1;
				lampPower = event ? (separate ? 0. : 1.) : lampPower;
			}
			if (reactivity) *reactivity = max(*reactivity, lampReactivity * saturate(weight * 12.0));
			if (powerChange) *powerChange = max(*powerChange, lampPower * saturate(weight * 12.0));
			// The compute filter restores the camera light after accumulation, so it
			// must keep the same owner when another mobile source enters the cell.
			bool cameraLight = lamp.shape.y > .5;
			separate = separate && directHand;
			if (exact || separate || (cameraLight && (directHand || (sample.active && movingCount == 1)))) {
				float3 radiance = value * giLightVisibility(origin, direction, distance, giMovingCore(lamp.shape), scene, *sampler.actors, cells, uint(p.grid.w), absorbers, alpha, 1u << (index % 15u), actorShadow,edit);
				result += radiance;
				if (directHand && (cameraLight || separate)) *directHand += radiance;
			} else {
				total += weight;
				if (selected<=0 || giRandom(rng)*total < weight) {
					selected = weight;
					chosen = {value,direction,distance,giMovingCore(lamp.shape),1u << (index % 15u)};
					picked = 0;
				}
			}
		}
	}
	if (exact || selected<=0) return result;
	float3 arrived = giLightVisibility(origin,chosen.direction,chosen.distance,chosen.core,scene,*sampler.actors,cells,uint(p.grid.w),absorbers,alpha,selected == total ? chosen.shadowBit : 0u,actorShadow,edit);
	if (recall) giLearnLight(*memory,engaged,picked,chosen,arrived,expected);
	return result + chosen.value * (total/selected) * arrived;
}
