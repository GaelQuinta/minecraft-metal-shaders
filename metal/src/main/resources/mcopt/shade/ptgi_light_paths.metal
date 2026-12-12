// Copyright 2026 mcopt-shade contributors. Apache-2.0.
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
	materialNormal = giModelNormal(materialNormal, model, cells[index], details);
	float3 normal = model && dot(materialNormal,sun) < 0 ? -materialNormal : materialNormal;
	if (!giSupportsLightVertex(cells[index]) || dot(normal,sun)<=0) return {};
	float3 at=target-sun*donor.distance;
	float3 block=float3(index%side,(index/side)%side,index/(side*side));
	uint conductor=0;
	float3 albedo=giTexturedMaterial(cells[index],materialNormal,at-block,details,texels,GI_HAS_CONDUCTORS ? &conductor : nullptr,model);
	if (!conductor) albedo=giBounceAlbedo(albedo,p);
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
    device const GiActorArgs &actors [[buffer(21)]], device GiSolarSample *samples [[buffer(24)]],
    constant ShadeLook &cloudLook [[buffer(20), function_constant(GI_LOOK_CLOUD_SUN)]],
    texture2d<half> cloudShadow [[texture(27), function_constant(GI_LOOK_CLOUD_SUN)]], uint i [[thread_position_in_grid]]) {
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
	// mcopt.shade.ptgi.test.look.cloudSun: the donor's sunlight dimmed by the clouds' shadow where it lies
	if (GI_LOOK_CLOUD_SUN && samples[i].atFace.w != 0)
		samples[i].incoming.xyz *= giLookCloudSun(samples[i].atFace.xyz, p, &cloudLook, cloudShadow);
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
	// Surface light paths: a slot drawn for a point light stays empty. The slots keep the global flux distribution, so the
	// densities of the surface emitters' subpaths are unchanged, and point lights have none (giStaticProposal).
	if (GI_SURFACE_PATHS && !area) return;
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
	materialNormal = giModelNormal(materialNormal, model, cells[cell], details);
	float3 normal = model && dot(d,materialNormal) > 0 ? -materialNormal : materialNormal;
	float cosine=-dot(d,normal);
	if (!giSupportsLightVertex(cells[cell]) || cosine<=0) return;
	float3 at=source+d*hit.distance, block=float3(cell%side,cell/side%side,cell/(side*side));
	uint conductor=0;
	float3 albedo=giTexturedMaterial(cells[cell],materialNormal,at-block,details,texels,GI_HAS_CONDUCTORS?&conductor:nullptr,model);
	if (!conductor) albedo=giBounceAlbedo(albedo,p);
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
		normal = materialNormal = giModelNormal(materialNormal, model, cells[cell], sampler.details);
		if (dot(normal, -direction) <= 0) {
			if (cells[cell].albedo.w != 3 && !model) break;
			normal = -normal;
		}
		float3 point = surface + direction * hit.distance;
		float3 block = float3(cell % side, cell / side % side, cell / (side * side));
		float3 albedo = giBounceAlbedo(giTexturedMaterial(cells[cell], materialNormal, point - block, sampler.details, sampler.texels, nullptr, model, plantUV), p);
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
