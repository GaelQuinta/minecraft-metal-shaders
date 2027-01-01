/* Copyright 2026 mcopt-shade contributors.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy at https://www.apache.org/licenses/LICENSE-2.0
 * Unless required by applicable law or agreed to in writing, software distributed
 * under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
 * CONDITIONS OF ANY KIND, either express or implied. See the License for details.
 */
// mcopt.shade.handInScene (ShadePost): the first-person hand drawn into the HDR scene after TAA, before bloom and the
// tone map. Built only while the key is on.
//   shade_hand_copy   this frame's finished HDR image (the TAA history, which the next frame reads) into a target of its own
//                     for the hand to draw into
//   shade_hand_depth  the TAA depth the final pass fogs by (rgba: near depth, near weight, near depth, far depth in blocks),
//                     with the hand's pixels (its pass's depth above the clear value) set to a single layer at HAND_DEPTH
//                     blocks: the haze, the fog glow and the volumetric light then see the hand where it is, not the world
//                     behind it
struct ShadeHandOut { float4 position [[position]]; float2 uv; };
vertex ShadeHandOut shade_hand_vs(uint id [[vertex_id]]) {
    float2 p = float2(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0);
    return {float4(p, 0.0, 1.0), float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5)};
}
fragment half4 shade_hand_copy(ShadeHandOut in [[stage_in]], texture2d<half> scene [[texture(0)]]) {
    return scene.read(uint2(in.position.xy));
}
struct ShadeHandDepthParams { float4 p; }; // x the hand pass's depth clear value, y the hand's depth (blocks)
fragment half4 shade_hand_depth(ShadeHandOut in [[stage_in]], texture2d<half> taaDepth [[texture(0)]],
    depth2d<float> hand [[texture(1)]], constant ShadeHandDepthParams &P [[buffer(0)]]) {
    uint2 px = uint2(in.position.xy);
    float z = hand.read(min(px, uint2(hand.get_width(), hand.get_height()) - 1u));
    if (abs(z - P.p.x) > 1e-7) {
        half d = half(P.p.y);
        return half4(d, 1.0h, d, d);
    }
    return taaDepth.read(px);
}
