// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// mcopt native shading, the Realistic style: soft block edges (mcopt.shade.edges). A real block's outside edges are never
// knife-sharp: they are worn round and catch the light. Minecraft's cubes are, and their silhouettes stay so (this only
// shades), but the shading of a rounded edge is what the eye reads: a band along every OUTSIDE edge of a full block whose
// normal turns from the face's toward the neighbouring face's, so the sun and the specular slide round the corner. Original
// code; the technique (a fillet's normal on a flat face) is generic.
//
// Which edges are outside ones comes from the dynamic lights' block occupancy (mcopt.metal.shade.light.Occupancy: one bit
// per full opaque cube, isSolidRender, in a toroidal window of 8^3 sections around the camera), bound to the shaded terrain
// fragment at buffer(22) by mc_dl_bind; ShadeLook.occOrigin is the window's min block corner (w 1 = valid). An edge of the
// face of full block B toward the in-plane neighbour B + e is an outside edge when B + e is not a full cube (air, plants, a
// slab...): the face turns down there. Inside edges (a wall rising from the floor) are left alone: vanilla's ambient
// occlusion already shades those. Part of the shaded own-terrain library when the dynamic lights module is on (its
// occupancy is the input); opaque stages only.
// UNITS: as shade_common.metal (camera-relative world, blocks).
#ifndef MCOPT_SHADE_EDGES
#define MCOPT_SHADE_EDGES

// The occupancy bit of absolute block b (dynlight_vis.metal dlSolid's layout); false outside the window.
static inline bool shadeEdgeSolid(device const uint *occ, int3 b, int3 lo) {
	int3 r = b - lo;
	if (any(r < int3(0)) || any(r >= int3(128))) return false;
	uint slot = ((uint(b.y >> 4) & 7u) << 6) | ((uint(b.z >> 4) & 7u) << 3) | (uint(b.x >> 4) & 7u);
	uint idx = (uint(b.y & 15) << 8) | (uint(b.z & 15) << 4) | uint(b.x & 15);
	return (occ[(slot << 7) | (idx >> 5)] >> (idx & 31u)) & 1u;
}

// The tilt of a fillet of width w at distance d from the edge, as tan of the normal's angle: a circular arc that starts flat
// at d = w and reaches 45 degrees (tan 1) at the edge, where the neighbouring face's own band takes over (the two meet at the
// same normal). As tangents, two edges add up to a rounded corner: n + u + v at the corner itself, a sphere's normal there.
static inline float shadeEdgeTilt(float d, float w) {
	if (d >= w) return 0.0;
	float s = 0.70710678 * (1.0 - d / w); // sin of the angle on the arc
	return s * rsqrt(1.0 - s * s);
}

// The shading normal of a full block's face near its outside edges. p: camera-relative position; n: the face's normal
// (axis-aligned); nMat: the shading normal so far (labPBR's, or n), turned with the edge; dpx/dpy: p's screen derivatives
// (the band fades out where it is under ~2 pixels wide). Returns nMat where there is no outside edge, the window does not
// cover the block or the style's strength (ShadeLook.pbr3.y) is 0.
// occOrigin.w is zero with soft edges off. Keep the occupancy lookups behind that uniform branch in shade_own_fs.
static __attribute__((noinline)) half3 shadeEdgeNormal(float3 p, half3 n, half3 nMat, float3 dpx, float3 dpy, device const uint *occ,
                             constant ShadeFrame &f, constant ShadeLook &L) {
	float k = L.pbr3.y;
	if (k <= 0.0 || L.occOrigin.w == 0) return nMat;
	float3 nf = float3(n);
	float3 an = abs(nf);
	if (max3(an.x, an.y, an.z) < 0.999) return nMat; // not an axis-aligned face (plants, models)
	float w = L.pbr3.z;
	float dist = length(p);
	float foot = max(length(dpx), length(dpy));
	float fade = k * (1.0 - smoothstep(0.35, 0.7, foot / w)) * (1.0 - smoothstep(32.0, 48.0, dist));
	if (fade <= 0.0) return nMat;
	// absolute position, split as the game splits it (block + fraction) so it stays exact far from the origin
	float3 frac = f.cameraFract.xyz + p;
	int3 cb = int3(f.cameraBlock.xyz);
	float3 fl = floor(frac - nf * 0.5);
	int3 B = cb + int3(fl); // the block whose face this is
	float3 lf = frac - fl;   // 0..1 inside B (the face's own axis at 0 or 1)
	// only faces on the block's boundary (a slab's top inside a full block's cell is not one) of a full cube
	float along = dot(lf, an);
	if (abs(along - 0.5) < 0.49) return nMat;
	int3 lo = L.occOrigin.xyz;
	if (!shadeEdgeSolid(occ, B, lo)) return nMat;
	// the two in-plane axes
	float3 u = an.x > 0.5 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
	float3 v = an.z > 0.5 ? float3(0.0, 1.0, 0.0) : float3(0.0, 0.0, 1.0);
	float fu = dot(lf, u), fv = dot(lf, v);
	int3 iu = int3(u), iv = int3(v);
	float3 tilt = float3(0.0);
	if (fu < w && !shadeEdgeSolid(occ, B - iu, lo)) tilt -= u * shadeEdgeTilt(fu, w);
	if (1.0 - fu < w && !shadeEdgeSolid(occ, B + iu, lo)) tilt += u * shadeEdgeTilt(1.0 - fu, w);
	if (fv < w && !shadeEdgeSolid(occ, B - iv, lo)) tilt -= v * shadeEdgeTilt(fv, w);
	if (1.0 - fv < w && !shadeEdgeSolid(occ, B + iv, lo)) tilt += v * shadeEdgeTilt(1.0 - fv, w);
	if (all(tilt == 0.0)) return nMat;
	// the face's normal turned by the tilt (tangents: n + tilt); the material's normal follows the same turn (a small-angle
	// approximation of the rotation: the bands turn by 45 degrees at most, 55 at a corner)
	float3 nEdge = normalize(nf + tilt * fade);
	return half3(normalize(float3(nMat) + (nEdge - nf)));
}

#endif
