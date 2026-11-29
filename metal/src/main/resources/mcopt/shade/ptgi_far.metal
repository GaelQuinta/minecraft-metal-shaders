// Copyright 2026 mcopt-shade contributors. Apache-2.0.
static bool giFarKnownSky(float3 origin, float3 direction, uint side, device const GiFarCell *cells) {
    if (direction.y <= 0) return false;
    // A ray crossing an absent chunk below the nearby horizon cannot establish visibility.
    for (int k = 1; k <= 3; k++) {
        float dist = 12.0 * float(k*k);
        if (direction.y * dist > 32.0) break;
        uint i = giFarCellIndex((origin + direction * dist).xz, side);
        if (i == 0xffffffffu || !(cells[i].flags & 15u)) return false;
    }
    return true;
}
static float3 giFarIncoming(float3 origin, float3 direction, primitive_acceleration_structure scene,
                            device const uint *data, constant GiFarParams &far, constant GiPixelParams &p, thread uint &rng, bool traceDirectEmission, texture2d<half> environment) {
    intersector<triangle_data> trace, shadow;
    trace.assume_geometry_type(geometry_type::triangle);
    shadow.assume_geometry_type(geometry_type::triangle);
    shadow.accept_any_intersection(true);
    device const GiFarCell *cells = reinterpret_cast<device const GiFarCell *>(data);
    uint side = far.info.x, bounces = clamp(p.control.y, 1u, 4u);
    float3 light = 0, throughput = 1;
    float range = 2.9 * float(side);
    for (uint bounce = 0; bounce <= bounces; bounce++) {
        auto hit = trace.intersect(ray(origin, direction, .002, range), scene);
        if (hit.type == intersection_type::none) {
            if (giFarKnownSky(origin, direction, side, cells))
                light += throughput * giEnvironmentLight(p.sky.rgb, direction, p.environment.w > 0, environment) * (bounce ? p.settings.x : 1.0);
            break;
        }
        float3 n = giFaceNormal(data[far.info.y + (hit.primitive_id >> 1)]);
        if (dot(n, -direction) <= 0) break;
        float3 at = origin + direction * hit.distance;
        float2 surface=(at-n*.01).xz;
        uint index=giFarCellIndex(surface,side), sub=giFarSub(surface);
        if (index == 0xffffffffu) break;
        device const GiFarCell &c = cells[index];
        // The exterior raster receiver retains its placed-block direct lighting and visible glow.
        if (p.settings.w > .5 && (bounce > 0 || traceDirectEmission))
            light += throughput * giFarRgb(c.emission[sub]) * 4.0 * (bounce ? p.settings.x : 1.0);
        if (bounce == bounces) break;
        throughput *= giFarRgb(n.y > .5 ? c.topColor[sub] : c.wallColor[sub]);
        origin = at + n * .005;
        float cosine = max(dot(n, p.lightDir.xyz), 0.0);
        if (cosine > 0 && any(p.sun.rgb > 0) && giFarKnownSky(origin, p.lightDir.xyz, side, cells) &&
            shadow.intersect(ray(origin, p.lightDir.xyz, .002, range), scene).type == intersection_type::none)
            light += throughput * p.sun.rgb * cosine * p.settings.x;
        direction = giCosine(n, rng);
    }
    return light;
}
kernel void gi_far_trace(primitive_acceleration_structure scene [[buffer(16)]], device const uint *data [[buffer(17)]],
                         constant GiFarParams &far [[buffer(18)]], constant GiPixelParams &p [[buffer(3)]],
                         texture2d<half> environment [[texture(22)]], texture2d<half, access::read> material [[texture(0)]], texture2d<float, access::read> rasterDepth [[texture(1)]],
                         depth2d<float, access::read> depth [[texture(2)]], texture2d<half, access::write> radiance [[texture(3)]],
                         texture2d<half, access::write> diffuse [[texture(4)]], texture2d<half, access::write> normal [[texture(5)]],
                         texture2d<half, access::write> motion [[texture(8)]], texture2d<half, access::write> mask [[texture(10)]],
                         texture2d<half, access::write> reactive [[texture(12)]], uint2 xy [[thread_position_in_grid]]) {
    if (any(xy >= uint2(p.screen.zw))) return;
    uint2 raster = min(uint2((float2(xy) + .5) * p.screen.xy / p.screen.zw), uint2(p.screen.xy) - 1);
    half4 mat = material.read(raster);
    GiGuide guide = giUnpackGuide(mat.a);
    if (!guide.far || guide.coverage <= 0) return;
    float z = depth.read(raster);
    if (z <= 0 || abs(z - rasterDepth.read(raster).x) >= 1e-7) return;
    float2 uv = (float2(raster) + .5) / p.screen.xy;
    float3 position = giUnproject(float2(raster) + .5, z, p);
    float3 at = position - far.origin.xyz, n = guide.normal, origin = at;
    uint metadata=0;
    if (!giFarReceiver(at, n, far.info.x, reinterpret_cast<device const GiFarCell *>(data), origin, metadata) || giFarEdgeWeight(metadata)==0) return;
    GiPathBudget budget = giPathBudget(xy,p.control.z,p.control.x);
    uint pixel = xy.x + xy.y * uint(p.screen.z), samples = budget.count;
    uint rng = giHash(pixel ^ giHash(p.control.z + 1) * 0x9e3779b9u);
    float3 light = 0;
    for (uint i = 0; i < samples; i++) {
        float3 direction = giCosineSample(n, giPrimarySample(pixel, budget.first + i));
        light += giFarIncoming(origin, direction, scene, data, far, p, rng, false, environment);
    }
    light *= float3(mat.rgb) / float(samples);
    float4 previous = p.prevViewProj * float4(position, 1);
    float2 velocity = previous.w > 0 ? ((previous.xy / previous.w) * .5 + .5 - uv) * p.screen.zw : float2(0);
    float reactiveWeight=0;
    if (far.info.z != 0)
        reactiveWeight=far.info.z==2 ? 1 : 1-smoothstep(1.0,12.0,float((metadata>>12u)&15u));
    if (p.control.w || reactiveWeight==1) velocity = p.screen.zw * 2.0;
    radiance.write(half4(half3(min(light, 60000.0)), 1), xy);
    diffuse.write(half4(mat.rgb, 1), xy);
    normal.write(half4(half3(n), 2), xy);
    motion.write(half4(half2(velocity), 0, 0), xy);
    mask.write(half4(0), xy);
    reactive.write(half4(half(reactiveWeight)), xy);
}
