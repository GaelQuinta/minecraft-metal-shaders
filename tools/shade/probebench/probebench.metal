// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
// Probe lighting bench (issue #200; probebench.m runs it, run.sh says what it answers). Nothing here is part of the mod.
// A probe is a point of the world that gathers the light arriving from all around it. pb_trace sends one ray of one probe
// through a bitmap of the blocks (one bit a block, the layout of mcopt.metal.shade.light.Occupancy: a window of 128^3
// blocks in 8^3 sections of 128 words) with a 3D DDA (Amanatides & Woo 1987), and gives the light it finds: the sky's where
// it leaves the blocks, else the sun's on the face it hits, times that block's colour. pb_gather folds a probe's rays into
// an ambient cube (the light arriving from each of the six axis directions), which is what a surface would read.
#include <metal_stdlib>
using namespace metal;

#define PB_WINDOW 128

struct PbParams {
	float4 origin; // xyz the place of probe (0, 0, 0) in the window (blocks), w the probes' spacing (blocks)
	uint4 grid;    // xyz probes along each axis, w rays a probe
	float4 sun;    // xyz toward the sun, w how far a ray goes (blocks)
	uint4 mode;    // x 0 the walk alone, 1 and the hit block's colour, 2 and a second walk toward the sun; y the frame
	               // (turns the rays); z 1 = the probes' places come from `places`, not from the grid; w how many then
};

// A probe ray's answer: rgb the light, a the cells it walked (both walks).
struct PbRay {
	half4 light;
};

static inline bool pbSolid(device const uint *occ, int3 b) {
	uint slot = ((uint(b.y >> 4) & 7u) << 6) | ((uint(b.z >> 4) & 7u) << 3) | (uint(b.x >> 4) & 7u);
	uint idx = (uint(b.y & 15) << 8) | (uint(b.z & 15) << 4) | uint(b.x & 15);
	return ((occ[(slot << 7) | (idx >> 5)] >> (idx & 31u)) & 1u) != 0u;
}
static inline bool pbInside(int3 b) {
	return all(b >= 0) && all(b < PB_WINDOW);
}

struct PbHit {
	int3 cell;    // the solid block
	float3 n;     // the face's normal
	float t;      // the distance walked; < 0: no block within reach or the window
	int steps;
};

// From `from` along `dir` (unit) for at most `reach` blocks. The cell the ray starts in does not stop it.
static inline PbHit pbWalk(device const uint *occ, float3 from, float3 dir, float reach) {
	PbHit h;
	h.t = -1.0;
	h.n = float3(0.0);
	int3 cell = int3(floor(from));
	h.cell = cell;
	int3 stp = int3(sign(dir));
	float3 inv = 1.0 / max(abs(dir), 1e-6);
	float3 next = select(float3(cell) + 1.0 - from, from - float3(cell), dir < 0.0);
	float3 tMax = select(next * inv, float3(1e30), stp == 0);
	float3 tDelta = select(inv, float3(1e30), stp == 0);
	int i = 0;
	for (; i < 3 * PB_WINDOW; i++) {
		float t;
		float3 n = float3(0.0);
		if (tMax.x < tMax.y && tMax.x < tMax.z) {
			t = tMax.x;
			cell.x += stp.x;
			tMax.x += tDelta.x;
			n.x = -float(stp.x);
		} else if (tMax.y < tMax.z) {
			t = tMax.y;
			cell.y += stp.y;
			tMax.y += tDelta.y;
			n.y = -float(stp.y);
		} else {
			t = tMax.z;
			cell.z += stp.z;
			tMax.z += tDelta.z;
			n.z = -float(stp.z);
		}
		if (t > reach || !pbInside(cell)) break;
		if (pbSolid(occ, cell)) {
			h.cell = cell;
			h.n = n;
			h.t = t;
			i++;
			break;
		}
	}
	h.steps = i;
	return h;
}

// Ray r of n, spread evenly over the sphere (a Fibonacci spiral), turned a little more each frame.
static inline float3 pbDirection(uint r, uint n, uint frame) {
	float z = 1.0 - (2.0 * float(r) + 1.0) / float(n);
	float s = sqrt(max(1.0 - z * z, 0.0));
	float a = 2.39996323 * float(r) + 1.618034 * float(frame);
	return float3(s * cos(a), z, s * sin(a));
}

static inline float3 pbPlace(uint probe, constant PbParams &P, device const float4 *places) {
	if (P.mode.z != 0u) return places[probe].xyz;
	uint3 g = uint3(probe % P.grid.x, (probe / P.grid.x) % P.grid.y, probe / (P.grid.x * P.grid.y));
	return P.origin.xyz + float3(g) * P.origin.w;
}

// A block's colour, 5:6:5 bits, at y << 14 | z << 7 | x.
static inline float3 pbColour(device const ushort *colour, int3 b) {
	uint c = uint(colour[(uint(b.y) << 14) | (uint(b.z) << 7) | uint(b.x)]);
	return float3(float(c >> 11), float((c >> 5) & 63u), float(c & 31u)) * float3(1.0 / 31.0, 1.0 / 63.0, 1.0 / 31.0);
}

kernel void pb_trace(uint tid [[thread_position_in_grid]], constant PbParams &P [[buffer(0)]], device const uint *occ [[buffer(1)]],
                     device const ushort *colour [[buffer(2)]], device const float4 *places [[buffer(3)]],
                     device PbRay *rays [[buffer(4)]]) {
	uint n = P.grid.w;
	uint probe = tid / n;
	uint count = P.mode.z != 0u ? P.mode.w : P.grid.x * P.grid.y * P.grid.z;
	if (probe >= count) return;
	float3 from = pbPlace(probe, P, places);
	int3 home = int3(floor(from));
	// a probe inside a block, or out of the window, sees nothing and costs nothing
	if (!pbInside(home) || pbSolid(occ, home)) {
		rays[tid].light = half4(0.0h, 0.0h, 0.0h, -1.0h);
		return;
	}
	float3 dir = pbDirection(tid % n, n, P.mode.y);
	PbHit h = pbWalk(occ, from, dir, P.sun.w);
	float3 light;
	int steps = h.steps;
	if (h.t < 0.0) {
		light = float3(1.0); // the sky, or whatever lies past the reach: taken as lit
	} else {
		float3 albedo = P.mode.x >= 1u ? pbColour(colour, h.cell) : float3(0.5);
		float lit = max(dot(h.n, P.sun.xyz), 0.0);
		if (P.mode.x >= 2u && lit > 0.0) {
			PbHit s = pbWalk(occ, from + dir * h.t + h.n * 0.01, P.sun.xyz, float(PB_WINDOW));
			steps += s.steps;
			if (s.t >= 0.0) lit = 0.0;
		}
		light = albedo * (3.0 * lit); // the sun three times the sky
	}
	rays[tid].light = half4(half3(light), half(steps));
}

// The six sides of probe `tid`: +x -x +y -y +z -z, each the mean of its rays' light weighted by how far they point that way.
kernel void pb_gather(uint tid [[thread_position_in_grid]], constant PbParams &P [[buffer(0)]], device const PbRay *rays [[buffer(4)]],
                      device float4 *cube [[buffer(5)]]) {
	uint n = P.grid.w;
	uint count = P.mode.z != 0u ? P.mode.w : P.grid.x * P.grid.y * P.grid.z;
	if (tid >= count) return;
	float3 pos = float3(0.0), neg = float3(0.0), posR[3], negR[3];
	for (int a = 0; a < 3; a++) {
		posR[a] = float3(0.0);
		negR[a] = float3(0.0);
	}
	bool live = rays[tid * n].light.a >= 0.0h;
	if (live) {
		for (uint r = 0u; r < n; r++) {
			float3 d = pbDirection(r, n, P.mode.y);
			float3 l = float3(rays[tid * n + r].light.rgb);
			for (int a = 0; a < 3; a++) {
				float w = d[a];
				if (w > 0.0) {
					posR[a] += l * w;
					pos[a] += w;
				} else {
					negR[a] -= l * w;
					neg[a] -= w;
				}
			}
		}
	}
	for (int a = 0; a < 3; a++) {
		cube[tid * 6u + uint(2 * a)] = float4(posR[a] / max(pos[a], 1e-6), live ? 1.0 : 0.0);
		cube[tid * 6u + uint(2 * a + 1)] = float4(negR[a] / max(neg[a], 1e-6), live ? 1.0 : 0.0);
	}
}
