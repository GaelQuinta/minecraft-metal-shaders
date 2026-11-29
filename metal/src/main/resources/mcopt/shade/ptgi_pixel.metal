// Copyright 2026 mcopt-shade contributors. Apache-2.0.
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
    device const uint *mirrorLights [[buffer(23)]], device const ushort *nearPoints [[buffer(28)]],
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
	float3 filteringAlbedo = giDenoisingAlbedo(float3(mat.rgb), p.settings);
    float3 light = 0;
	float movingReactivity = 0;
	float sourcePowerChange = 0;
	GiShadowEdit shadowEdit{&changes,false};
	if (valid) {
		GiLightSampler sampler{lights,lightBins,lightReferences,lightCounts,details,texels,
			p.moving.w > 0 ? reinterpret_cast<constant ShadeDynLights *>(movingStorage) : nullptr, skyEnvironment, portals, &actors, mirrorLights,
            GI_HAS_REUSE ? reuse : nullptr, GI_HAS_REUSE ? training : nullptr};
		sampler.nearPoints = nearPoints;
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
				                        changes.maximum.w > 0 ? &shadowEdit : nullptr, p.settings.z > 1.5 ? &sourcePowerChange : nullptr);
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
		light *= filteringAlbedo / float(samples);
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
	// Compute uses the spare albedo alpha to distinguish fading light from a moving light.
	diffuse.write(half4(half3(valid ? filteringAlbedo : float3(1)), half(1 - sourcePowerChange)), xy);
	normal.write(half4(half3(valid ? n : float3(0, 1, 0)), guide.plant ? 3 : guide.entity ? 1 : 0), xy);
	guideDepth.write(float4(z), xy);
	mask.write(half4(valid ? 0 : 1), xy);
	// The validity mask disables denoising; this separate mask only reduces temporal reuse.
	float distance = length(max(max(changes.minimum.xyz - local, local - changes.maximum.xyz), 0.0));
	float edited = max(movingReactivity, changes.minimum.w * (1.0 - smoothstep(4.0, 12.0, distance)));
	for (uint i = 0; i < 3 && changes.earlier[i].minimum.w > 0; i++) {
		constant GiChangedRegion &region = changes.earlier[i];
		float oldDistance = length(max(max(region.minimum.xyz-local, local-region.maximum.xyz), 0.0));
		edited = max(edited, region.minimum.w * (1.0 - smoothstep(4.0, 12.0, oldDistance)));
	}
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
