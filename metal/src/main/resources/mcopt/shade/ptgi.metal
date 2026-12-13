// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;
using namespace raytracing;
struct GiCell {
	float4 albedo;
	float4 sky;
	float4 faces[6];
	float4 emission;
}; // albedo.w: 1 solid, 0 air, -1 unknown
// The immutable scene buffer starts with a 16-byte header, an optional lookup, then aligned exact materials.
struct GiGrid {
	device const uint *indices;
	device const GiCell *materials;
	device const GiCell &operator[](uint i) const thread {
		return materials[indices ? indices[i] : i];
	}
};
static GiGrid giGrid(device const uint *storage) {
	uint count = storage[0];
	device const uint *data = storage + 4;
	return {count ? data : nullptr, reinterpret_cast<device const GiCell *>(data + count)};
}
// Traced light as the half-float images store it. min() returns its finite operand
// for a NaN, so an invalid channel would be stored at the ceiling and then held in the
// temporal history. Test the exponent bits, which fast math cannot fold away, and let
// a non-finite channel contribute no light.
static float3 giStoredRadiance(float3 light) {
	bool3 finite = (as_type<uint3>(light) & 0x7f800000u) != 0x7f800000u;
	return select(float3(0), min(light, 60000.0), finite);
}
// A traced channel stores reflected radiance. Recover incoming diffuse
// light with the real linear reflectance, down to the normal half-float
// range of the textures used to store the guides and samples.
static float3 giIncidentLight(float3 reflected, float3 albedo) {
	return reflected / max(albedo, 1./16384.);
}
// The denoiser can exchange incident light across neighboring texture
// colors. Keep a positive internal reflectance so even a black sample
// records that light. Composition restores the actual raster reflectance.
static float3 giDenoisingAlbedo(float3 albedo, float4 settings) {
	if (settings.z <= .5 || settings.y == 3) return albedo;
	return max(albedo, settings.z < 1.5 ? .125 : 1. / 64.);
}
static float3 giMaterial(device const GiCell &c, float3 normal) {
	uint axis = abs(normal.x) > .5 ? 0 : abs(normal.y) > .5 ? 1 : 2;
	float4 face = c.faces[axis * 2 + (normal[axis] > 0 ? 1 : 0)];
	return clamp(face.w > 0 ? face.rgb : c.albedo.rgb, 0.0, 1.0);
}
// sky is the upward-facing diffuse irradiance / pi, not zenith radiance.
// Normalize the horizon-to-zenith shape: 2 * integral_0^1 (.35 + .65*y)*y dy = 47/60.
static float3 giSkyRadiance(float3 sky, float y) {
	return y > 0 ? sky * ((.35 + .65 * y) * (60.0 / 47.0)) : float3(0);
}
static uint giHash(uint v) {
	v ^= v >> 16;
	v *= 0x7feb352du;
	v ^= v >> 15;
	v *= 0x846ca68bu;
	return v ^ (v >> 16);
}
static float giRandom(thread uint &v) {
	v = giHash(v);
	return float(v >> 8) * (1.0 / 16777216.0);
}
static uint giIndex(uint3 p, uint n) {
	return p.x + n * (p.y + n * p.z);
}
// A fallback body (ShadeChunkGi.body: a chest's, bell's, anvil's or hopper's outline boxes) is marked by sky.w -1 on a
// shape cell (type 2 without baked faces, sky.z 0). Its boxes stop traced light but are not the block's visible model,
// which the raster draws: its faces keep their raster light where the traced light beside them supports it (giBodyFaces), and a
// receiver whose surface lies inside the boxes (a bell inside its frame's box, the floor under it) starts its rays outside
// them (giLeaveBody).
static bool giFallbackBody(device const GiCell &c) {
	return c.albedo.w == 2 && c.sky.z == 0 && c.sky.w < 0;
}
// A ray that escapes our finite volume still has world terrain beyond its endpoint.
// Use the game's skylight at that boundary as an exterior visibility estimate. A
// dark interior receiver can see a real opening along the ray, and dark terrain
// outside the traced region can attenuate an otherwise unblocked environment ray.
static float giVolumeExitDistance(float3 origin,float3 direction,uint side) {
	float3 toBoundary=select(origin,float(side)-origin,direction>=0.0);
	float3 distances=max(toBoundary,0.0)/max(abs(direction),1e-7);
	return min(distances.x,min(distances.y,distances.z));
}
static float giExteriorVisibility(float3 origin, float3 direction, GiGrid cells, uint side) {
	float exitDistance=giVolumeExitDistance(origin,direction,side);
	float3 exitPoint=origin+direction*max(exitDistance-.002,0.0);
	uint3 cell=uint3(clamp(int3(floor(exitPoint)),int3(0),int3(side-1)));
	float encoded = cells[giIndex(cell,side)].sky.x;
	if (encoded < 0) {
		uint open = uint(-encoded)-1u;
		return (open & (direction.y >= 0 ? 1u : 2u)) ? 1.0 : 0.0;
	}
	return saturate(encoded);
}

// Integrate colored absorption only to the nearest opaque hit (or the light).
// dist is in blocks, dir is unit length. Empty bricks skip 4³ cells, or 8³ in a 96-block scene.
struct GiAbsorbers {
	int4 minimum, maximum;
	uint bricks[128], uniformBricks[128];
};
// Keep ray intervals half open on parallel faces, as in the voxel traversal.
static float2 giClipSlab(float2 interval, float origin, float inverse, float lower, float upper) {
	if (inverse == 0) return (origin < lower || origin >= upper) ? float2(0) : interval;
	float a = (lower-origin)*inverse, b = (upper-origin)*inverse;
	return float2(max(interval.x,min(a,b)), min(interval.y,max(a,b)));
}
static float giIntervalLength(float2 interval) { return max(0.0,interval.y-interval.x); }
static float giPaneDistance(float2 range, float2 xArm, float2 zArm) {
	float2 x = float2(max(range.x,xArm.x),min(range.y,xArm.y));
	float2 z = float2(max(range.x,zArm.x),min(range.y,zArm.y));
	return giIntervalLength(x) + giIntervalLength(z) - max(0.0,min(x.y,z.y)-max(x.x,z.x));
}
// The two 2/16-wide bars share one center post. Clip in XZ because traversal
// has already clipped the segment in Y. Waterlogged cells remove their glass
// chord from the portion below the fluid surface.
static float3 giPaneOpticalDepth(device const GiCell &cell, float3 origin, float3 inverse, int3 voxel, float2 range) {
	uint arms = uint(cell.sky.w);
	float2 center = float2(voxel.xz) + 7.0/16.0, end = center + 2.0/16.0;
	float2 x = giClipSlab(range,origin.z,inverse.z,center.y,end.y);
	x = giClipSlab(x,origin.x,inverse.x,(arms & 1u) ? float(voxel.x) : center.x,(arms & 2u) ? float(voxel.x+1) : end.x);
	float2 z = giClipSlab(range,origin.x,inverse.x,center.x,end.x);
	z = giClipSlab(z,origin.z,inverse.z,(arms & 4u) ? float(voxel.z) : center.y,(arms & 8u) ? float(voxel.z+1) : end.y);
	float glass = giPaneDistance(range,x,z);
	float3 density = cell.albedo.rgb * glass;
	float4 water = cell.faces[0];
	if (water.w > 0) {
		float2 wet = giClipSlab(range,origin.y,inverse.y,float(voxel.y),float(voxel.y)+water.w);
		density += water.xyz * max(0.0,giIntervalLength(wet)-giPaneDistance(wet,x,z));
	}
	return density;
}
static float3 giMarch(float3 origin, float3 dir, float distance, GiGrid cells, uint side, constant GiAbsorbers &a) {
	float start=0, stop=distance;
	float3 inverse;
	for (uint axis=0; axis<3; axis++) {
		if (abs(dir[axis]) < 1e-8) {
			if (origin[axis] < a.minimum[axis] || origin[axis] >= a.maximum[axis]) return 1;
			inverse[axis]=0;
		} else {
			inverse[axis]=1/dir[axis];
			float t0=(float(a.minimum[axis])-origin[axis])*inverse[axis];
			float t1=(float(a.maximum[axis])-origin[axis])*inverse[axis];
			start=max(start,min(t0,t1)); stop=min(stop,max(t0,t1));
		}
	}
	if (start>=stop) return 1;
	int3 cell=clamp(int3(floor(fma(dir,float3(start),origin))),a.minimum.xyz,a.maximum.xyz-1);
	uint shift = side > 64 ? 3u : 2u;
	int brickSize = 1 << shift;
	float3 density=0;
	for (uint i=0; i<3*side+3; i++) {
		uint brick = giIndex(uint3(cell) >> shift, side >> shift);
		uint bit = 1u << (brick & 31u);
		bool populated = (a.bricks[brick >> 5] & bit) != 0;
		bool individual = populated && (a.uniformBricks[brick >> 5] & bit) == 0;
		int3 low = individual ? cell : (cell & ~(brickSize - 1)), high = low + (individual ? 1 : brickSize);
		int3 boundary=select(low,high,dir>0);
		float3 exits=select(float3(INFINITY),(float3(boundary)-origin)*inverse,inverse!=0);
		float next=min(stop,min(exits.x,min(exits.y,exits.z)));
		if (populated) {
			device const GiCell &c=cells[giIndex(uint3(cell),side)];
			if (c.sky.z == 3) {
				density += giPaneOpticalDepth(c,origin,inverse,cell,float2(start,next));
			} else if (c.sky.z > 0) {
				float lo = start, hi = next;
				if (c.sky.z > 1 && c.sky.w < 1) {
					// A liquid occupies the part below its local surface. Clip both ray signs;
					// a horizontal segment exactly along the top belongs to the air cell.
					float surface = float(cell.y) + c.sky.w;
					if (inverse.y == 0) {
						if (origin.y >= surface) hi = lo;
					} else {
						float crossing = (surface - origin.y) * inverse.y;
						if (dir.y > 0) hi = min(hi, crossing);
						else lo = max(lo, crossing);
					}
				}
				density += c.albedo.rgb * max(0.0, hi-lo);
			} else if (c.emission.w < 0) {
				// Opaque intersection bounds the segment, so only the water-filled void is integrated.
				float2 wet = giClipSlab(float2(start,next),origin.y,inverse.y,float(cell.y),float(cell.y)-c.emission.w);
				density -= c.emission.rgb * giIntervalLength(wet);
			}
		}
		if (next>=stop) break;
		// Use the exact index of each crossed plane; no epsilon can skip thin grazing segments.
		cell=int3(floor(fma(dir,float3(next),origin)));
		cell=select(cell,select(low-1,high,dir>0),exits<=next);
		if (any(cell<a.minimum.xyz) || any(cell>=a.maximum.xyz)) break;
		start=next;
	}
	return exp2(-density);
}
// Every caller shares one copy of the march instead of inlining it at each of its dozen call
// sites. The arithmetic is the same; the path kernels keep fewer registers and less code live
// through every bounce (2-5% of trace time in real captures; fasttrace checks the frames against
// the inlined march).
__attribute__((noinline)) static float3 giSharedMarch(float3 origin, float3 dir, float distance, GiGrid cells, uint side,
                                                      constant GiAbsorbers &a) {
	return giMarch(origin, dir, distance, cells, side, a);
}
// A scene with no glass or water (GiAbsorbers.minimum.w 0) traces, once it is built, a pipeline
// without the march (GI_RAY_NO_ABSORBERS in mcgipixel.m): present but never run, it cost 6-11% of
// trace time in such scenes. Either pipeline returns 1 there.
constant bool GI_NO_ABSORBERS_SWITCH [[function_constant(16)]];
constant bool GI_NO_ABSORBERS = is_function_constant_defined(GI_NO_ABSORBERS_SWITCH) && GI_NO_ABSORBERS_SWITCH;
// The Nether under mcopt.shade.ptgi.test.dimensions (sky.w 2, GI_RAY_DIMENSIONS in mcgipixel.m): sky.rgb is ShadeDims'
// ambient (ambientGround), which the raster then leaves to the trace, and no ray looks for a sky or sun. Every receiver
// gets GI_DIMENSION_FLOOR of it unoccluded, so nothing is black; the rest comes from a glowing haze: a segment of length t
// adds (1 - GI_DIMENSION_FLOOR) x (1 - exp(-t / haze)) of it, all of it on a ray that leaves the scene. Open caverns get
// the whole ambient, tight tunnels about the floor. Undefined (false) elsewhere.
constant bool GI_DIMENSIONS_SWITCH [[function_constant(59)]];
constant bool GI_DIMENSIONS = is_function_constant_defined(GI_DIMENSIONS_SWITCH) && GI_DIMENSIONS_SWITCH;
constant float GI_DIMENSION_FLOOR = .5, GI_DIMENSION_HAZE = 16.;
// The ambient's radiance arriving along d, shaped so that an open face receives exactly what shadeLitDimsExtra gives it:
// 0.85 from above (ambientSky), 1 from below (ambientGround) and on z faces, 0.94 on x faces (its face term). With
// f(d) = a + b d.y + c d.y^2 + e d.x^2 and a cosine lobe about n (E[d] = 2n/3, E[d d^T] = (I + n n^T)/4) those four give
// a = 1.135, b = -.1125, c = -.3, e = -.24 (positive everywhere).
static float3 giDimensionAmbient(float3 ambient, float3 d) {
	return ambient * (1.135 - .1125 * d.y - .3 * d.y * d.y - .24 * d.x * d.x);
}
// Its cosine-weighted mean over the hemisphere about n: what an unoccluded face receives.
static float3 giDimensionOpen(float3 ambient, float3 n) {
	return ambient * (1.135 - .075 * n.y - .075 * (1 + n.y * n.y) - .06 * (1 + n.x * n.x));
}
// Light through leaves, mcopt.shade.ptgi.test.leafLight (GI_RAY_LEAF_LIGHT, ray flag 28 in mcgipixel.m): a leaf block
// (cell type 3) reflects its own colour as before and also passes light on through itself, tinted by the same colour
// (diffuse transmission): what arrives at the block's far face leaves its near face. The transmitted share is the
// author's back light on leaves (shadeLit2's foliage term: half the front's times his Leaf light setting, 0 to 3), per channel
// at most what the reflected share leaves of the light: transmitted plus reflected never pass one. Undefined (false) elsewhere.
constant bool GI_LEAF_LIGHT_SWITCH [[function_constant(67)]];
constant bool GI_LEAF_LIGHT = is_function_constant_defined(GI_LEAF_LIGHT_SWITCH) && GI_LEAF_LIGHT_SWITCH;
// Transmitted over reflected light for a leaf of colour (reflectance) albedo: share (the author's back light, .5 times his Leaf
// light setting: mc_gipixel_leaf_transmit), or what 1 - albedo allows.
static float3 giLeafTransmitRatio(float3 albedo, float share) {
	return clamp((1 - albedo) / max(albedo, 1e-4), 0.0, max(share, 0.0));
}
// How often a leaf vertex takes the transmitted side: in proportion to its share of the light it passes on.
static float giLeafPassShare(float3 ratio) {
	float t = (ratio.x + ratio.y + ratio.z) * (1. / 3.);
	return t / (1 + t);
}
static float3 giTransmission(float3 origin, float3 dir, float distance, GiGrid cells, uint side,
                             constant GiAbsorbers &a) {
	if (GI_NO_ABSORBERS || !a.minimum.w) return 1;
	return giSharedMarch(origin, dir, distance, cells, side, a);
}
