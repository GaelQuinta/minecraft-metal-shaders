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
// Sample actual members of a compact rectangle. Its point sources use
// p_global + p_local in both estimators. Finite emitters have no local mass.
struct GiPointGroup { uint lower, upperCount; ushort source[16]; };
struct GiPointRegion {
	uint lower, upper;
	float density, focused;
	float3 focus;
};
static uint3 giPointCorner(uint packed) { return uint3(packed,packed>>8,packed>>16)&255u; }
static float giGroupDensity(GiPointRegion region, float3 point) {
	float3 tent = saturate(1 - abs(point - .5 - region.focus));
	return region.density + region.focused * tent.x * tent.y * tent.z;
}
// Shift the receiver's projection along its diffuse normal. For a tangent
// normal, cosine / distance² peaks at an offset of plane distance / sqrt(2).
// Mix a bilinear footprint around that focus with a uniform group draw.
static uint giChooseGroupMember(device const GiPointGroup &group, float3 origin, float3 normal,
                                float2 sample, thread GiPointRegion &region) {
	uint3 low = giPointCorner(group.lower), high = giPointCorner(group.upperCount), span = high - low;
	uint count = group.upperCount >> 24;
	uint fixedAxis = span.x == 0 ? 0u : span.y == 0 ? 1u : 2u;
	float3 lower = float3(low) + .5, upper = float3(high) + .5;
	float3 delta = clamp(origin, lower, upper) - origin;
	float mix = min(.5, .5 / (.5 + dot(delta, delta)));
	float3 target = origin + normal * (abs(origin[fixedAxis] - lower[fixedAxis]) * .70710678);
	float3 focus = clamp(target, lower, upper) - .5;
	region = {group.lower, group.upperCount, (1-mix)/count, mix, focus};
	if (sample.x >= mix)
		return min(uint((sample.x-mix) / (1-mix) * count), count-1);

	uint firstAxis = span.x == 0 ? 1u : 0u, secondAxis = span.z == 0 ? 1u : 2u;
	float3 jitter = 0;
	jitter[firstAxis] = sample.x/mix;
	jitter[secondAxis] = sample.y;
	uint3 local = min(uint3(max(focus - float3(low) + jitter, 0.)), span);
	return local.x + (span.x+1) * (local.y + (span.y+1) * local.z);
}
static GiDirectSample giStaticProposal(float3 p, float3 n, thread const GiLightSampler &sampler,
                                       bool area, GiPortalGuide guide, thread uint &rng, GiGrid cells, GiScatter scatter, GiSamplePixel sample, float cameraAreaPdf, bool unpaired = false, bool alternateStratum = false, uint excludedPoint = ~0u, GiPointRegion localGroup = {}) {
	uint count=sampler.counts.x;
	if(!count)return {};
	device const GiLight *lights=sampler.lights;
	float2 choice=sample.active ? giLightPair(sample,1u,count>1 && excludedPoint==~0u && localGroup.density==0) : float2(0);
	if (alternateStratum) choice = fract(choice + .5);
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
		uint index = sampler.references[lo].index;
		if (index == excludedPoint) return {};
		l=lights[index];
		selection=bin.probability*l.areaDistribution.z;
		if (localGroup.density>0 && l.position.w==0) {
			uint3 cell=uint3(l.position.xyz);
			if (all(cell>=giPointCorner(localGroup.lower)) && all(cell<=giPointCorner(localGroup.upper)))
				selection+=giGroupDensity(localGroup,l.position.xyz);
		}
	} else {
		uint hi=count-1;
		while(lo<hi) {
			uint mid=(lo+hi)/2;
			float cdf=area?lights[mid].areaDistribution.x:lights[mid].distribution.x;
			if(cdf<u)lo=mid+1;else hi=mid;
		}
		if (lo == excludedPoint) return {};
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
// At a primary diffuse receiver, split a dominant point from the ordinary
// two-stratum estimate. Its selection probability in this separate integral is one.
static uint giPrimaryPoint(float3 origin, float3 normal, thread const GiLightSampler &sampler,
                           GiSamplePixel sample, thread GiPointRegion &region, thread GiDirectSample &point) {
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
		uint pick=giChooseGroupMember(group,origin,normal,giLightPair(sample,4u),region);
		index=group.source[pick];
	}
	GiLight light = sampler.lights[index];
	float3 delta = light.position.xyz - origin;
	float facing=dot(delta,normal);
	if (facing <= (region.density>0 ? 0.0 : .05)) return ~0u;
	float d2 = dot(delta, delta), distance = sqrt(d2);
	float3 direction = delta / distance;
	float cosine = dot(normal, direction);
	float scale=cosine/max(d2,.25);
	if (region.density>0) {
		if (distance<.004) return ~0u;
		scale/=giGroupDensity(region,light.position.xyz)+giEmitterProbability(origin,normal,light,sampler);
	}
	point = {light.power.rgb * scale, direction, distance, 0, 0u};
	return region.density>0 ? ~0u : index;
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
// The immutable scene table nominates a nearby point. Integrating its visible
// contribution separately removes rare flashes when a small emitter dominates
// a face. Its index also excludes it from the ordinary light distribution.
static uint giAdjacentPoint(float3 origin, float3 normal, uint side, thread const GiLightSampler &sampler,
                            thread GiDirectSample &point) {
	if (!(sampler.counts.w & 2048u)) return ~0u;
	int3 cell = int3(floor(origin));
	if (any(cell < 0) || any(cell >= int(side))) return ~0u;
	uint3 voxel = uint3(cell);
	uint bricks = side / 4;
	uint page = sampler.nearPoints[giIndex(voxel >> 2, bricks)];
	if (!page) return ~0u;
	uint slot = bricks*bricks*bricks + 64*(page-1) + giIndex(voxel & 3u, 4u);
	uint entry = sampler.nearPoints[slot];
	if (!entry) return ~0u;
	GiLight lamp = sampler.lights[entry-1];
	float3 delta = lamp.position.xyz - origin;
	float d2 = dot(delta, delta);
	if (dot(normal, delta) <= 0 || d2 <= .004*.004) return ~0u;
	float distance = sqrt(d2);
	float3 direction = delta / distance;
	point = {lamp.power.rgb * (dot(normal, direction) / max(d2, .25)), direction, distance, 0, 0x8000u};
	return entry-1;
}
static float3 giDirectLights(float3 origin, float3 normal, GiAcceleration scene, GiGrid cells,
                             thread const GiLightSampler &sampler, constant GiPixelParams &p, GiPortalGuide guide, thread uint &rng,
                             constant GiAbsorbers &absorbers, intersection_function_table<triangle_data, instancing> alpha,
                             thread float *reactivity = nullptr, thread uint *actorShadow = nullptr, GiScatter scatter = {}, GiSamplePixel sample = {}, float cameraAreaPdf = 0,
                             thread GiShadowEdit *edit = nullptr, thread float *powerChange = nullptr) {
	const float3 luminance = float3(.2126, .7152, .0722);
	float3 adjacentLight = 0;
	GiDirectSample chosen = {};
	if (p.settings.w > .5) {
		bool area = p.settings.w > 1.5;
		GiDirectSample point = {};
		GiPointRegion group = {};
		uint excluded = ~0u;
		if (sample.active && scatter.strength == 0 && cameraAreaPdf == 0) {
			GiDirectSample adjacent = {};
			excluded = giAdjacentPoint(origin, normal, uint(p.grid.w), sampler, adjacent);
			if (excluded == ~0u)
				excluded = giPrimaryPoint(origin, normal, sampler, sample, group, point);
			else
				adjacentLight = adjacent.value * giLightVisibility(origin, adjacent.direction, adjacent.distance, 0,
					scene, *sampler.actors, cells, uint(p.grid.w), absorbers, alpha, adjacent.shadowBit, actorShadow, edit);
		}
		chosen = giStaticProposal(origin,normal,sampler,area,guide,rng,cells,scatter,sample,cameraAreaPdf,false,false,excluded,group);
		if (sample.active && sampler.counts.x > 1 && excluded == ~0u && group.density == 0) {
			// Each candidate estimates the full RGB incident light with its own MIS weight.
			// Resample their average by luminance so the pair needs one visibility ray.
			GiDirectSample alternate = giStaticProposal(origin,normal,sampler,area,guide,rng,cells,
			                                           scatter,sample,cameraAreaPdf,false,true,excluded);
			float firstWeight = dot(chosen.value,luminance), secondWeight = dot(alternate.value,luminance);
			float sum = firstWeight + secondWeight;
			if (sum > 0) {
				bool chooseSecond = giRandom(rng)*sum < secondWeight || firstWeight == 0;
				if (chooseSecond) chosen = alternate;
				chosen.value *= .5*sum / (chooseSecond ? secondWeight : firstWeight);
			}
		}
		if (any(point.value > 0)) {
			// A single nominee is disjoint from its complement. Group members
			// instead share the balance denominator with the global sample.
			// Both RGB estimates use one luminance-weighted visibility choice.
			float remaining = dot(chosen.value, luminance);
			float pointWeight = dot(point.value, luminance);
			float combined = remaining + pointWeight;
			if (pointWeight > 0 && (remaining == 0 || giRandom(rng) * combined < pointWeight)) {
				chosen = point;
				chosen.value *= combined / pointWeight;
			} else if (remaining > 0) {
				chosen.value *= combined / remaining;
			}
		}
	}
	float selected = dot(chosen.value,luminance), total = selected;
	if (!sampler.moving) {
		if (selected<=0) return adjacentLight;
		return adjacentLight + chosen.value*giLightVisibility(origin,chosen.direction,chosen.distance,chosen.core,scene,*sampler.actors,cells,uint(p.grid.w),absorbers,alpha,selected == total ? chosen.shadowBit : 0u,actorShadow,edit);
	}
	constant ShadeDynLights &moving = *sampler.moving;
	float3 relative = origin + p.grid.xyz;
	uint2 candidates = shadeDlMask(moving,relative);
	// Keep a single visibility sample for the remaining placed and moving sources.
	bool exact = selected<=0 && popcount(candidates.x)+popcount(candidates.y)<=2;
	float3 result = adjacentLight;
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
			if (powerChange) *powerChange = max(*powerChange, moving.powerChange[index] * saturate(weight * 12.0));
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
	return result + chosen.value * (total/selected) *
		giLightVisibility(origin,chosen.direction,chosen.distance,chosen.core,scene,*sampler.actors,cells,uint(p.grid.w),absorbers,alpha,selected == total ? chosen.shadowBit : 0u,actorShadow,edit);
}
