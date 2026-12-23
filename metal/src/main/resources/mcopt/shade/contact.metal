// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Contact shadows (mcopt.shade.ao.contact): a short march toward the sun or moon through the AO's half-resolution surfaces,
// for what the shadow map's texels are too coarse for: the feet of grass and flowers, rails, buttons. Concatenated after
// ao.metal and cortao.metal. Next frame's terrain multiplies it into the shadow map's result (shade_m2.metal shadeAoLight).
// No history: a plant's sway is unknown to the reprojection, so an accumulated edge left one copy of itself per frame.
struct ContactParams {
	AoParams a;
	float4 light; // toward the sun or moon
};

constant float ctReach = 0.6, ctThickness = 0.3; // blocks
constant float ctFadeStart = 24.0, ctFadeEnd = 48.0;
// Texels between samples. A gap wider than a leaf seen on edge turns its shadow into a comb with one tooth per sample, so
// close to the camera, where the reach covers hundreds of texels, the reach shortens instead (aocheck.m bladeGate).
#ifndef CONTACT_STEPS
#define CONTACT_STEPS 48
#define CONTACT_GAP 4.0
#endif
constant int ctSteps = CONTACT_STEPS;
constant float ctGap = CONTACT_GAP;

struct ContactRay {
	float3 ray, dx, dy; // the receiver's eye ray for unit depth, and its change per AO texel
	float3 centre, side, move;
	float z, bias;
	int2 xy, end;
};

static inline bool ctBlocked(texture2d<uint> data, thread const ContactRay &r, float s) {
	float w = r.z + r.move.z * s;
	int2 q = r.xy + int2(round(r.move.xy * (s / w)));
	if (all(q == r.xy) || any(q < 0) || any(q > r.end)) return false;
	uint packed = data.read(uint2(q)).r;
	float at = as_type<float>(packed & ~1023u), behind = w - at;
	if (packed == 0 || behind <= 0.0 || behind > ctThickness) return false;
	float2 delta = float2(q - r.xy);
	float3 offset = (r.ray + r.dx * delta.x + r.dy * delta.y) * at - r.centre;
	// The receiver's own plane is no occluder: a pixel's slope away from the ray, plus the 4 degrees a crossed plant's
	// normal loses in its five bits an axis (aocheck.m backlitGate).
	return dot(offset, r.side) >= r.bias + 0.08 * length(offset);
}

static inline float ctLit(constant ContactParams &p, texture2d<uint> data, uint2 xy) {
	constant AoParams &a = p.a;
	uint packed = data.read(xy).r;
	float z = as_type<float>(packed & ~1023u);
	if (packed == 0 || z >= ctFadeEnd) return 1.0;
	float2 scale = 2.0 / a.size.xy;
	float2 ndc = min(2.0 * float2(xy) + 1.5, a.size.xy - 0.5) * scale - 1.0;
	float3 eye = a.inverseVP[2].xyz / a.inverseVP[2].w;
	float4 base = a.inverseVP * float4(ndc, 0, 1);
	ContactRay r;
	r.ray = base.xyz - base.w * eye;
	r.dx = (a.inverseVP[0].xyz - eye * a.inverseVP[0].w) * (2.0 * scale.x);
	r.dy = (a.inverseVP[1].xyz - eye * a.inverseVP[1].w) * (2.0 * scale.y);
	float3 dz = cross(r.dx, r.dy);
	float det = dot(dz, r.ray);
	if (abs(det) < 1e-20) return 1.0;
	float3 l = p.light.xyz, n = coNormal(packed);
	r.move = float3(dot(cross(r.dy, r.ray), l), dot(cross(r.ray, r.dx), l), dot(dz, l)) / det;
	r.centre = r.ray * z;
	r.side = dot(n, l) < 0.0 ? -n : n; // a blade lit from behind: its occluders are on the light's side
	r.z = z;
	r.bias = 0.01 + 1.5 * z * length(r.dy);
	r.xy = int2(xy);
	r.end = int2((uint2(a.size.xy) + 1u) / 2u) - 1;
	float reach = r.move.z < 0.0 ? min(ctReach, (z - 0.05) / -r.move.z) : ctReach;
	if (reach <= 0.0) return 1.0;
	float travel = length(r.move.xy), most = float(ctSteps) * ctGap;
	float texels = travel * reach / (z + r.move.z * reach);
	if (texels > most) {
		reach = most * z / (travel - most * r.move.z);
		texels = most;
	}
#ifdef CONTACT_DENSE
	int count = max(1, int(ceil(texels * 4.0)));
#else
	int count = clamp(int(ceil(texels / ctGap)), 1, ctSteps);
#endif
	float step = reach / float(count);
	for (int i = 0; i < count; ++i) {
		float s = (float(i) + 0.5) * step;
		if (!ctBlocked(data, r, s)) continue;
		// The nearest occluder decides the strength. Bisect to it, or the steps would show as bands.
		float low = max(s - step, 0.0);
		for (int k = 0; k < 4; ++k) {
			float middle = 0.5 * (low + s);
			if (ctBlocked(data, r, middle)) s = middle; else low = middle;
		}
		// Full at the foot, weaker with the occluder's distance: the tip melts into the shadow map's softer edge.
		return 1.0 - (1.0 - smoothstep(0.12, 1.0, s / reach)) * (1.0 - smoothstep(ctFadeStart, ctFadeEnd, z));
	}
	return 1.0;
}

kernel void contact_march(constant ContactParams &p [[buffer(0)]], texture2d<uint> data [[texture(0)]],
		texture2d<half, access::write> lit [[texture(1)]], uint2 xy [[thread_position_in_grid]]) {
	lit.write(half4(half(ctLit(p, data, xy))), xy);
}

// A 3x3 tent over the texels at the receiver's depth, so that a shadow does not run over a blade's outline.
kernel void contact_filter(texture2d<uint> data [[texture(0)]], texture2d<half> lit [[texture(1)]],
		texture2d<half, access::write> result [[texture(2)]], uint2 xy [[thread_position_in_grid]]) {
	uint packed = data.read(xy).r;
	float z = as_type<float>(packed & ~1023u);
	if (packed == 0 || z >= ctFadeEnd) {
		result.write(half4(1.0h), xy);
		return;
	}
	int2 end = int2(lit.get_width(), lit.get_height()) - 1;
	float sum = 0.0, weight = 0.0;
	for (int y = -1; y <= 1; ++y)
		for (int x = -1; x <= 1; ++x) {
			uint2 q = uint2(clamp(int2(xy) + int2(x, y), int2(0), end));
			float w = float((2 - abs(x)) * (2 - abs(y)));
			if (abs(as_type<float>(data.read(q).r & ~1023u) - z) > 0.02 * z) continue;
			sum += w * float(lit.read(q).r);
			weight += w;
		}
	result.write(half4(half(sum / weight)), xy);
}
