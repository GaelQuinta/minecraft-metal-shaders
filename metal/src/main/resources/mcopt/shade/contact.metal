// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// (mcopt.shade.contactShadows) Screen-space contact shadows: a short march of the opaque depth buffer toward the sun, so the
// small geometry the shadow map cannot resolve (a grass blade, a flower, a fence post, a rail on its bed) shadows the block
// it stands on. The shadow map loses those at its texel size and its depth bias; the depth buffer is at pixel size, and the
// march only has to cover a few blocks, which is where a contact shadow reads.
//
// Half resolution, one render pass over the opaque depth (ShadeContact), and the terrain reads the previous frame's result
// reprojected exactly as it reads the AO history (terrain_own.metal): a pass cannot read the depth buffer it draws after, so
// like the AO history this buffer is one frame old and reprojected.
//
// No ShadeFrame and no ShadeLook here: everything the march needs from the camera is worked out on the CPU per frame
// (ShadeContact) and handed over in ContactParams, as ao.metal does for its own plane. The kernel is compiled on its own,
// like the CORTAO pass, so the world stages' compile time does not grow.
#ifndef MCOPT_SHADE_CONTACT
#define MCOPT_SHADE_CONTACT

#include <metal_stdlib>
using namespace metal;

struct ContactParams {
	float4x4 inverseVP; // 0    the frame whose depth this pass reads (this one: the opaque stage has just finished)
	float4 size;        // 64   xy full-resolution depth size (pixels), zw the live rectangle (0 = no history yet)
	float4 march;       // 80   x steps, y step length (pixels), z depth bias (blocks), w thickness (blocks)
	float4 geometry;    // 96   xy the light's screen direction (unit, texture pixels), z depth recession per pixel of march, w strength
};

vertex float4 contact_vs(uint id [[vertex_id]]) {
	return float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0.0, 1.0);
}

// The view depth (blocks along the view axis) of the depth buffer at a full-resolution pixel: 1 / (the plane's w, affine in
// the pixel, plus the depth's own share). ao.metal's aoPlane has the derivation; here it is evaluated for arbitrary pixels,
// which is what a march needs. Negative: the sky, or no depth yet.
static inline float contactZ(constant ContactParams &p, depth2d<float> depth, int2 px) {
	float d = depth.read(uint2(px));
	if (d <= 0.0) return -1.0; // reversed-Z: sky
	float2 ndc = (float2(px) + 0.5) * (2.0 / p.size.xy) - 1.0;
	float w = p.inverseVP[3].w + ndc.x * p.inverseVP[0].w + ndc.y * p.inverseVP[1].w + d * p.inverseVP[2].w;
	return 1.0 / max(w, 1e-5);
}

// Output: R = visibility (1 = nothing between this pixel and the light, less = a contact shadow), G = the receiver's linear
// view depth in blocks, for the reader's rejection of a reprojected history on different geometry (as ao.metal keeps its
// history's depth in G).
fragment half2 contact_fs(float4 pos [[position]], constant ContactParams &p [[buffer(0)]], depth2d<float> depth [[texture(0)]]) {
	int2 full = int2(p.size.xy) - 1;
	int2 start = int2(pos.xy) * 2; // this half-resolution pixel's first full-resolution pixel, as the AO pass pairs them
	if (any(start > full) || any(start < 0)) return half2(1.0h, 0.0h);
	start = min(start + 1, full);
	float z0 = contactZ(p, depth, start);
	if (z0 <= 0.0) return half2(1.0h, 0.0h); // sky, or the depth buffer is not there yet
	int steps = int(max(p.march.x, 1.0));
	float bias = max(p.march.z, 1e-4) * (1.0 + 0.02 * z0); // the depth buffer's own error grows with distance
	float thickness = max(p.march.w, bias * 2.0);
	float2 q = float2(start) + 0.5;
	float occluded = 0.0;
	for (int i = 1; i <= steps; ++i) {
		q += p.geometry.xy * p.march.y;
		int2 at = int2(clamp(q, float2(0.0), float2(full)));
		float zs = contactZ(p, depth, at);
		if (zs <= 0.0) continue; // sky: nothing to be occluded by
		// The ray's own view depth here (z0 is this pixel's; the light's recession is per pixel of march), and the depth
		// buffer's: in front of the ray by more than the bias and inside the thickness is a caster between the two.
		float zr = z0 + p.geometry.z * p.march.y * float(i);
		float diff = zr - zs;
		if (diff > bias && diff < thickness) {
			// A caster next to the receiver occludes fully, one at the end of the march only softly, so the shadow has no
			// hard rim where the march stops.
			occluded = max(occluded, 1.0 - float(i - 1) / float(steps));
		}
	}
	return half2(half(saturate(1.0 - occluded * saturate(p.geometry.w))), half(z0));
}

#endif
