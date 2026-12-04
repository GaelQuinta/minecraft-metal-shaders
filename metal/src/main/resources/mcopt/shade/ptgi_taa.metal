// Copyright 2026 mcopt-shade contributors. Apache-2.0.
static inline float4 taaMatrixRow(float4x4 m, uint row) {
	return float4(m[0][row], m[1][row], m[2][row], m[3][row]);
}

// giPackGuide (ptgi_guides.metal). Only covered, opaque, axis-aligned terrain participates.
static inline uint taaTerrainFace(half encoded) {
	uint bits = as_type<ushort>(encoded);
	uint face = bits >> 11;
	return (bits & 2047u) && face <= 6u ? face : 0u;
}

// A world coordinate is row·clip / w·clip. On one block face it is constant, so reversed
// depth is an affine function of unjittered NDC. Recover its coefficients from one real sample.
static inline float3 taaFaceDepth(uint face, float depth, float2 uv, constant TaaParams &p) {
	float4 axis = taaMatrixRow(p.invCur, (face - 1) / 2);
	float4 w = taaMatrixRow(p.invCur, 3);
	float4 clip = float4(uv * 2.0 - 1.0, depth, 1.0);
	// Keeping the plane homogeneous avoids two divisions and remains valid for perspective.
	float4 plane = axis * dot(w, clip) - w * dot(axis, clip);
	return -plane.xyw / plane.z;
}

static inline float taaLowerCoverage(float edge, float slope, int2 normal, float2 pixelSize) {
	float normalExtent = dot(pixelSize, float2(normal));
	float tangentExtent = abs(slope) * dot(pixelSize, float2(normal.yx));
	float large = max(normalExtent, tangentExtent), small = min(normalExtent, tangentExtent);
	float distance = abs(edge), tail = max(.5 * (large + small) - distance, 0.0);
	float mass = distance <= .5 * (large - small) ? .5 + distance / large : 1.0 - tail * tail / max(2.0 * large * small, 1e-8);
	return edge >= 0 ? mass : 1.0 - mass;
}

static inline bool taaGiCrease(texture2d<half> color, depth2d<float> depth,
                               texture2d<half, access::read> material, texture2d<float, access::read> opaqueDepth,
                               constant TaaParams &p, int2 base, float2 pin, float4 corners, thread half3 &current) {
	float dx = abs((corners.x + corners.w) - (corners.y + corners.z));
	float dy = abs((corners.x + corners.y) - (corners.z + corners.w));
	int2 normal = dy >= dx ? int2(0, 1) : int2(1, 0);
	int2 tangent = normal.yx;
	int2 a = base - 2 * normal, b = base + 2 * normal;
	if (any(a < 1) || any(b >= int2(p.input.xy) - 1)) return false;

	uint faceA = taaTerrainFace(material.read(uint2(a)).a);
	uint faceB = taaTerrainFace(material.read(uint2(b)).a);
	if (!faceA || !faceB || (faceA - 1) / 2 == (faceB - 1) / 2) return false;
	float zA = depth.read(uint2(a)), zB = depth.read(uint2(b));
	if (zA <= 0 || zB <= 0 || abs(opaqueDepth.read(uint2(a)).r - zA) > 1e-7 ||
	    abs(opaqueDepth.read(uint2(b)).r - zB) > 1e-7) return false;
	float2 invSize = 1.0 / p.input.xy;
	float3 planeA = taaFaceDepth(faceA, zA, (float2(a) + .5 - p.jitter.xy) * invSize, p);
	float3 planeB = taaFaceDepth(faceB, zB, (float2(b) + .5 - p.jitter.xy) * invSize, p);
	float3 delta = planeA - planeB;
	if (taaBad(delta)) return false;
	float2 gradient = delta.xy * 2.0 * invSize;
	float advance = dot(gradient, float2(normal));
	if (abs(advance) < 2e-5 * max(zA, zB)) return false;
	float slope = -dot(gradient, float2(tangent)) / advance;
	if (abs(slope) > .125) return false;
	float2 ndc = 2.0 * (pin - p.jitter.xy) * invSize - 1.0;
	float edge = -dot(delta, float3(ndc, 1.0)) / advance;
	if (abs(edge) > 1.25) return false;

	// Certify both faces against independent interior samples. A nearer primitive, cutout,
	// gap or sloped surface encoded with a snapped normal keeps its regular resolve.
	for (int i = -1; i <= 1; i++) {
		int2 xy = base + i * normal;
		float2 site = float2(xy) + .5;
		bool lower = dot(site - pin, float2(normal)) < edge + slope * dot(site - pin, float2(tangent));
		uint face = taaTerrainFace(material.read(uint2(xy)).a);
		float z = depth.read(uint2(xy));
		float expected = dot(lower ? planeA : planeB, float3(2.0 * (site - p.jitter.xy) * invSize - 1.0, 1.0));
		if (face != (lower ? faceA : faceB) || abs(z - expected) > max(4e-8, 2e-5 * z) ||
		    abs(z - opaqueDepth.read(uint2(xy)).r) > 1e-7) return false;
	}

	// Exact box area on each side of the line. The sum of two uniforms has linear CDF
	// in the centre and a quadratic tail at the corners of a pixel.
	float lowerCoverage = taaLowerCoverage(edge, slope, normal, p.jitter.zw);

	// Restrict each bilinear filter to its own face. The last covered raster centre must
	// agree across both scan lines that the filter uses.
	float axis = dot(pin, float2(normal)), along = dot(pin, float2(tangent));
	float intercept = axis + edge - .5, row = floor(along - .5) + .5;
	float lastA = floor(intercept + slope * (row - along));
	if (lastA != floor(intercept + slope * (row + 1.0 - along))) return false;
	float2 sampleA = pin + float2(normal) * (min(axis, lastA + .5) - axis);
	float2 sampleB = pin + float2(normal) * (max(axis, lastA + 1.5) - axis);
	constexpr sampler linear(filter::linear, address::clamp_to_edge);
	float2 uvScale = 1.0 / float2(color.get_width(), color.get_height());
	half3 left = color.sample(linear, sampleA * uvScale).rgb;
	half3 right = color.sample(linear, sampleB * uvScale).rgb;
	current = taaCompress(clamp(mix(right, left, half(lowerCoverage)), 0.h, 60000.h));
	return true;
}

// Camera-relative location of an opaque raster sample, at its actual position in the unjittered projection.
static inline float3 taaWorldAt(float2 site, float depth, constant TaaParams &p) {
	float4 pos = p.invCur * float4((site - p.jitter.xy) / p.input.xy * 2.0 - 1.0, depth, 1.0);
	return pos.xyz / pos.w;
}

static inline float taaDepthAt(float3 plane, float2 site, constant TaaParams &p) {
	return dot(plane, float3((site - p.jitter.xy) / p.input.xy * 2.0 - 1.0, 1.0));
}

struct TaaFaceRect { float3 low, high; };

// The immutable model registry uses 1/32768-block bounds. A cube, a missing model, a corner,
// or multiple coplanar quads in the filter footprint keep the regular resolve.
static bool taaForegroundRect(device const uint *cells, device const uint *models, float4 grid,
                              constant TaaParams &p, uint face, float3 point, float3 nearPlane, float2 pin,
                              thread TaaFaceRect &rect) {
	uint axis = (face - 1) / 2, u = (axis + 1) % 3, v = (axis + 2) % 3;
	float3 normal = 0;
	normal[axis] = (face & 1) ? 1.0 : -1.0;
	float3 local = point - grid.xyz;
	int3 voxel = int3(floor(local - .003 * normal));
	uint side = uint(grid.w);
	if (any(voxel < 0) || any(voxel >= int(side))) return false;

	// The header and optional index table precede GiCell records (the layout is checked by mcgipixel.m).
	uint index = uint(voxel.x) + side * (uint(voxel.y) + side * uint(voxel.z));
	uint tableSize = cells[0];
	uint material = tableSize ? cells[4 + index] : index;
	device const float4 *cell = reinterpret_cast<device const float4 *>(cells + 4 + tableSize) + 9 * material;
	if (cell[0].w != 2 || cell[1].z >= 0) return false;
	uint first = uint(-cell[1].z - 1), count = uint(cell[1].w);
	if (!count || count > 96 || first >= models[0] || count > models[0] - first) return false;

	float3 origin = grid.xyz + float3(voxel);
	float3 center = taaWorldAt(pin, taaDepthAt(nearPlane, pin, p), p) - origin;
	float3 extent = 0;
	for (uint i = 0; i < 4; i++) {
		float2 corner = pin + 3.0 * float2((i & 1) ? 1 : -1, (i & 2) ? 1 : -1);
		float3 at = taaWorldAt(corner, taaDepthAt(nearPlane, corner, p), p) - origin;
		extent = max(extent, abs(at - center));
	}
	float2 minimum = float2(center[u] - extent[u], center[v] - extent[v]);
	float2 maximum = float2(center[u] + extent[u], center[v] + extent[v]);
	if (any(minimum < .002) || any(maximum > .998)) return false;

	device const ushort *records = reinterpret_cast<device const ushort *>(models + 4) + 8 * first;
	float3 sample = point - origin;
	uint expectedFace = 2 * axis + uint(normal[axis] > 0);
	bool found = false;
	for (uint i = 0; i < count; i++) {
		device const ushort *q = records + 8 * i;
		if ((q[6] & 7u) != expectedFace || q[axis] != q[axis + 3] || abs(float(q[axis]) / 32768.0 - sample[axis]) > .002) continue;
		float3 low = float3(q[0], q[1], q[2]) / 32768.0, high = float3(q[3], q[4], q[5]) / 32768.0;
		if (any(float2(low[u], low[v]) > maximum) || any(float2(high[u], high[v]) < minimum)) continue;
		if ((q[6] & 8u) || found || sample[u] < low[u] - 3e-5 || sample[v] < low[v] - 3e-5 ||
		    sample[u] > high[u] + 3e-5 || sample[v] > high[v] + 3e-5) return false;
		rect.low = low + origin;
		rect.high = high + origin;
		found = true;
	}
	return found;
}

// An authored edge on the near plane is a line in output space. Require exactly one
// rectangle boundary inside the reconstruction footprint and retain the other side's visibility.
static bool taaRectBoundary(TaaFaceRect rect, uint face, float3 plane, constant TaaParams &p, float2 pin,
                            int2 normal, thread float &edge, thread float &slope) {
	uint axis = (face - 1) / 2;
	float2 ndc = (pin - p.jitter.xy) / p.input.xy * 2.0 - 1.0;
	bool found = false;
	for (uint i = 0; i < 4; i++) {
		uint side = (axis + (i < 2 ? 1u : 2u)) % 3;
		float bound = (i & 1) ? rect.high[side] : rect.low[side];
		float4 clip = taaMatrixRow(p.invCur, side) - bound * taaMatrixRow(p.invCur, 3);
		float3 line = clip.xyw + clip.z * plane;
		float2 gradient = line.xy * 2.0 / p.input.xy;
		float across = dot(gradient, float2(normal));
		if (abs(across) < 1e-7) continue;
		float offset = -dot(line, float3(ndc, 1)) / across;
		if (abs(offset) > 1.25) continue;
		float tilt = -dot(gradient, float2(normal.yx)) / across;
		if (found || abs(tilt) > .125) return false;
		found = true;
		edge = offset;
		slope = tilt;
	}
	return found;
}

static inline bool taaVerifiedSite(int2 xy, float3 plane, uint face, constant TaaParams &p, depth2d<float> depth,
                                   texture2d<half, access::read> material, texture2d<float, access::read> opaque) {
	float z = depth.read(uint2(xy));
	return taaTerrainFace(material.read(uint2(xy)).a) == face &&
	       abs(z - taaDepthAt(plane, float2(xy) + .5, p)) <= max(4e-8, 2e-5 * z) &&
	       abs(opaque.read(uint2(xy)).r - z) <= 1e-7;
}

static bool taaModelEdge(texture2d<half> color, depth2d<float> depth, texture2d<half, access::read> material,
                         texture2d<float, access::read> opaque, constant TaaParams &p, int2 base, float2 pin,
                         float4 corners, device const uint *cells, device const uint *models, float4 grid, thread half3 &current) {
	if (grid.w <= 0 || any(base < 3) || any(base >= int2(p.input.xy) - 3)) return false;
	float dx = abs((corners.x + corners.w) - (corners.y + corners.z));
	float dy = abs((corners.x + corners.y) - (corners.z + corners.w));
	int2 normal = dy >= dx ? int2(0, 1) : int2(1, 0);
	float zA = depth.read(uint2(base - 2 * normal)), zB = depth.read(uint2(base + 2 * normal));
	if (abs(zA - zB) < .04 * max(zA, zB)) {
		// All four gathered depths can be background while the wider colour filter still sees the post.
		normal = normal.yx;
		zA = depth.read(uint2(base - 2 * normal));
		zB = depth.read(uint2(base + 2 * normal));
	}
	if (min(zA, zB) <= 0 || abs(zA - zB) < .04 * max(zA, zB)) return false;
	int2 a = base - 2 * normal, b = base + 2 * normal, tangent = normal.yx;
	uint face = taaTerrainFace(material.read(uint2(a)).a);
	if (!face || taaTerrainFace(material.read(uint2(b)).a) != face) return false;

	float3 planeA = taaFaceDepth(face, zA, (float2(a) + .5 - p.jitter.xy) / p.input.xy, p);
	float3 planeB = taaFaceDepth(face, zB, (float2(b) + .5 - p.jitter.xy) / p.input.xy, p);
	if (taaBad(planeA) || taaBad(planeB)) return false;
	float3 nearPlane = zA > zB ? planeA : planeB;
	float2 nearSite = float2(zA > zB ? a : b) + .5;
	float3 point = taaWorldAt(nearSite, max(zA, zB), p);
	TaaFaceRect rect;
	float edge, slope;
	if (!taaForegroundRect(cells, models, grid, p, face, point, nearPlane, pin, rect) ||
	    !taaRectBoundary(rect, face, nearPlane, p, pin, normal, edge, slope)) return false;

	for (int i = -2; i <= 2; i++) {
		int2 xy = base + i * normal;
		float2 offset = float2(xy) + .5 - pin;
		bool lower = dot(offset, float2(normal)) < edge + slope * dot(offset, float2(tangent));
		if (!taaVerifiedSite(xy, lower ? planeA : planeB, face, p, depth, material, opaque)) return false;
	}
	half coverage = half(taaLowerCoverage(edge, slope, normal, p.jitter.zw));
	float axis = dot(pin, float2(normal)), along = dot(pin, float2(tangent));
	float2 uvScale = 1.0 / float2(color.get_width(), color.get_height());
	constexpr sampler linear(filter::linear, address::clamp_to_edge);
	half3 reconstructed = 0;
	for (int j = 0; j < 2; j++) {
		float row = floor(along - .5) + .5 + j;
		float last = floor(axis + edge + slope * (row - along) - .5) + .5;
		float2 left = float2(normal) * min(axis, last) + float2(tangent) * row;
		float2 right = float2(normal) * max(axis, last + 1.0) + float2(tangent) * row;
		// A 1/32768-block registry rounding can move a boundary across a texel centre.
		// Verify every actual bilinear tap before committing a reconstructed colour.
		for (int side = 0; side < 2; side++) {
			float2 sample = side ? right : left;
			float3 plane = side ? planeB : planeA;
			float tap = dot(sample, float2(normal)) - .5;
			int first = int(floor(tap));
			for (int k = 0; k <= int(fract(tap) > .0001); k++) {
				int2 xy = normal * (first + k) + tangent * int(floor(row));
				if (!taaVerifiedSite(xy, plane, face, p, depth, material, opaque)) return false;
			}
		}
		half3 layer = mix(color.sample(linear, right * uvScale).rgb, color.sample(linear, left * uvScale).rgb, coverage);
		reconstructed = j ? mix(reconstructed, layer, half(fract(along - .5))) : layer;
	}
	current = taaCompress(reconstructed);
	return true;
}

