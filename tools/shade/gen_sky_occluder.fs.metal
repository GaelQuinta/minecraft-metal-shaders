// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0
// (http://www.apache.org/licenses/LICENSE-2.0). Dev tool for mcopt native shading, not part of the mod.
// What SPIRV-Cross makes of 26.4's sky_occluder.fsh (the stage the sky_occluder override keeps), for pipecheck.
#include <metal_stdlib>
using namespace metal;
struct DynamicTransforms { float4x4 ModelViewMat; float4x4 TextureMat; float4 ColorModulator; packed_float3 ModelOffset; };
struct SkyOccluderInfo { float OcclusionStartAngle; float OcclusionEndAngle; };
struct main0_out { float4 fragColor [[color(0)]]; };
struct main0_in { float3 viewDirection [[user(locn0)]]; };
fragment main0_out main0(main0_in in [[stage_in]], constant DynamicTransforms& _17 [[buffer(2)]], constant SkyOccluderInfo& _51 [[buffer(3)]]) {
    main0_out out = {};
    float3 worldDirection = fast::normalize(transpose(float3x3(_17.ModelViewMat[0].xyz, _17.ModelViewMat[1].xyz, _17.ModelViewMat[2].xyz)) * in.viewDirection);
    float fragmentAngle = asin(fast::clamp(worldDirection.y, -1.0, 1.0)) * 57.2957795131;
    out.fragColor = float4(_17.ColorModulator.xyz, smoothstep(_51.OcclusionStartAngle, _51.OcclusionEndAngle, fragmentAngle)); return out; }
