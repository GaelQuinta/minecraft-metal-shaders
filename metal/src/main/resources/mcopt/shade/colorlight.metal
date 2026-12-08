// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// (1.2.8, issue #61, Gael 2026-11-14) Coloured block light: placed lights whose colour is far from a torch's light their
// surroundings in it, near and far: soul fire blue, redstone torches red, copper torches and lanterns green, nether portals,
// crying obsidian and amethyst purple, the green and the pink froglight, sea lanterns and conduits cyan. Vanilla's block light
// is one number per block, without a colour; this keeps a colour for it in a volume around the camera.
//
// The technique is the one the voxel shader packs use (Photon's light propagation volume, Complementary's coloured lighting:
// a volume of blocks around the player, light spread from block to block each frame, faded out at the volume's edge), here
// with vanilla's own rule instead of their averaging, per colour channel: a block's level is the brightest of its six
// neighbours' less one (more through blocks that dim light, none through opaque ones), or its own emission. Levels are kept
// per channel in log2 units (a light's colour is its channels' offsets below its brightest one), so a light keeps its exact
// colour all the way out, two lights mix where they meet, and the brightest channel is vanilla's level, which the shading
// compares with the surface's own block light (mcopt.metal.shade.light.ColorLights has the CPU side).
//
// Two cascades, each a toroidal 3D texture (RGBA8: a channel's level as (level + 16) x 8, 0 = no light; a cell's texel is its world
// coordinates modulo the texture's size, so the windows follow the camera without moving data): fine, a cell per block over 16 x 8 x
// 16 sections around the camera (256 x 128 x 256 blocks); coarse, a cell per 4^3 blocks over 12 x 4 x 12 coarse sections of 64 blocks
// (768 x 256 x 768), for what is past the fine one up to the render distance. Fine alpha keeps two unboosted source levels.
// The shading reads each with one hardware-filtered
// sample. Only the 16^3-cell slots near a coloured light are spread (ColorLights: the rest hold no colour). An opaque cell holds the
// light on its faces (its brightest open neighbour's, less one) but passes none on, so the filtering next to a wall keeps the light.
#ifndef MCOPT_SHADE_COLORLIGHT
#define MCOPT_SHADE_COLORLIGHT
#include <metal_stdlib>
using namespace metal;

// Byte layout = ColorLights.header (96 bytes).
struct ShadeColorLights {
	int4 fineMin;    // xyz the fine window's first section (world section coordinates), w active channel bits
	int4 fineDim;    // xyz sections per axis, w bit 0 RGB, bit 1 weak emission
	int4 coarseMin;  // xyz the coarse window's first coarse section (64-block units), w the coarse slots' first cell (fine slots x 4096)
	int4 coarseDim;  // xyz coarse sections per axis, w bit 0 RGB
	float4 tune;     // x strength (mcopt.shade.coloredLights.strength; 0 = off), y glow (.glow), z the edge band (blocks), w Cave look active
	float4 ore;      // xyz local 64^3 ore-bounce volume origin in blocks, w active bounce strength (0 = off or no ores in box)
};

#define SHADE_CL_WEAK_ID 144u
#define SHADE_CL_BERRY_ID 208u
#define SHADE_CL_ORE_ID 224u
#define SHADE_CL_ORE_LIT_REDSTONE 233u
#define SHADE_CL_ORE_SIZE 64
#define SHADE_CL_SKIP_RGB (1u << 30)
#define SHADE_CL_SKIP_GLOW (1u << 29)
#define SHADE_CL_NO_GLOW_SEED (1u << 28)
#define SHADE_CL_SLOT_MASK ((1u << 28) - 1u)
#define SHADE_CL_BIAS 16.0
#define SHADE_CL_DARK_BELOW ((SHADE_CL_BIAS - 3.0) * 8.0) // a cell whose brightest channel is under level -3 holds no light

// Per class (ColorLights.CLASSES): xyz the channels' offsets below the brightest (log2 of the light's colour relative to a torch's,
// over its brightest channel), w the least level it spreads at (a redstone torch is level 7 in vanilla: in this shading's block
// light curve that lit almost nothing, so its red would never show; amethyst 5 likewise).
constant float4 SHADE_CL_CLASS[8] = {
	float4( 0.000,  0.000,  0.000,  0.0), // 0 torch-coloured (everything else that emits light)
	float4(-6.506, -2.488,  0.000, 13.0), // 1 soul fire (0.11, 0.76, 1.00; boosted from lv 10 -> 13 for vibrant cyan glow)
	float4( 0.000, -1.829, -0.737, 11.0), // 2 redstone (1.00, 0.12, 0.06)
	float4(-2.602, -0.536,  0.000,  0.0), // 3 copper (0.56, 1.00, 0.34)
	float4(-3.878, -3.343,  0.000,  9.0), // 4 purple: nether portal, crying obsidian, amethyst (0.68, 0.42, 1.00)
	float4(-3.135, -1.003,  0.000,  0.0), // 5 verdant froglight (0.535, 1.00, 0.470)
	float4(-3.163, -2.651,  0.000,  0.0), // 6 pearlescent froglight (1.00, 0.608, 0.896)
	float4(-3.986, -2.342,  0.000,  0.0), // 7 sea lantern, conduit (0.631, 0.841, 1.00)
};
// A torch-relative colour's luminance (the torch colour ShadeFrame.blockLight 3.8, 1.62, 0.38 times Rec. 709, normalised): 1 for a
// torch, so a coloured light is as bright as a torch of its level, only its colour differs.
constant float3 SHADE_CL_LUMW = float3(0.4052, 0.5811, 0.0137);


static inline int3 shadeClMod(int3 a, int3 m) {
	int3 r = a % m;
	return select(r, r + m, r < 0);
}

// The slot of world section (or coarse section) s in the window (min mn, size dm), -1 outside it.
static inline int shadeClSlot(int3 s, int4 mn, int4 dm) {
	int3 r = s - mn.xyz;
	if (any(r < 0) || any(r >= dm.xyz)) return -1;
	int3 m = shadeClMod(s, dm.xyz);
	return (m.y * dm.z + m.z) * dm.x + m.x;
}

static inline uint shadeClCell(int3 v) { // within its section: the palette's order (y, z, x)
	int3 l = v & 15;
	return uint((l.y * 16 + l.z) * 16 + l.x);
}

// Keep the maximum of each source family and spread both, even through cells where one is brighter.
static inline uint2 shadeClSourceLevels(uint alpha) {
	return uint2(alpha & 15u, alpha >> 4); // ordinary, weak
}

static inline uint shadeClSpreadSource(uint2 incoming, uint damp, uint emission, bool weak) {
	uint2 spread = max(incoming, uint2(damp)) - damp;
	uint2 levels = max(spread, weak ? uint2(0u, emission) : uint2(emission, 0u));
	return levels.x | (levels.y << 4);
}

static inline float shadeClWeakCoverage(float2 levels, float blockLevel) {
	// UV2 carries the full falloff for weak levels, even when the duplicate flood misses a tap.
	// Above level 7, only a confirmed stronger weak source (glow berries) extends that range.
	float ceiling = max(7.0f, levels.y) + 0.5f * saturate(levels.y - 7.0f);
	float weak = 1.0f - smoothstep(ceiling, ceiling + 1.0f, blockLevel);
	// Fade out weak treatment as ordinary light approaches the baked level. Allow half a
	// level for differences between vanilla's vertex light and the volume's interpolation.
	return weak * (1.0f - smoothstep(0.0f, max(0.5f, blockLevel - 0.5f), levels.x));
}

#ifdef SHADE_CL_KERNELS
static inline uint shadeClOrdinaryId(uint id) {
	if (id < SHADE_CL_ORE_ID) return id;
	return id == SHADE_CL_ORE_LIT_REDSTONE ? 57u : 15u;
}

// Linear RGB bounce colors for glowing ores (coal omitted; iron, quartz and ancient debris kept subtle).
constant float3 SHADE_CL_ORE_COLOR[10] = {
	float3(0.20, 0.84, 1.00), // 224 diamond
	float3(0.14, 1.00, 0.30), // 225 emerald
	float3(0.16, 0.38, 1.00), // 226 lapis
	float3(0.95, 0.14, 0.08), // 227 redstone (unlit)
	float3(1.00, 0.72, 0.14), // 228 gold / nether gold
	float3(1.00, 0.44, 0.18), // 229 copper
	float3(0.46, 0.38, 0.30), // 230 iron (subtle warm metallic)
	float3(0.55, 0.50, 0.42), // 231 nether quartz
	float3(0.42, 0.24, 0.14), // 232 ancient debris
	float3(1.00, 0.16, 0.09)  // 233 redstone (lit)
};

// Local 64^3 pure-GPU flood fill for opt-in glowing ores; runs only when ores exist in the box and the origin/sections changed.
kernel void shade_cl_ore(uint3 t [[thread_position_in_grid]], constant ShadeColorLights &H [[buffer(0)]],
                         constant uint &step [[buffer(1)]], device const uchar *ids [[buffer(2)]],
                         texture3d<float, access::read> previous [[texture(0)]], texture3d<float, access::write> next [[texture(1)]]) {
	int3 world = int3(H.ore.xyz) + int3(t);
	int slot = shadeClSlot(world >> 4, H.fineMin, H.fineDim);
	uint id = slot >= 0 ? ids[uint(slot) * 4096u + shadeClCell(world)] : 15u;
	float3 light = float3(0.0);
	if (id >= SHADE_CL_ORE_ID && id <= SHADE_CL_ORE_LIT_REDSTONE) {
		light = SHADE_CL_ORE_COLOR[id - SHADE_CL_ORE_ID];
	} else if (step != 0u && id != 15u) {
		const int3 dirs[6] = {int3(1, 0, 0), int3(-1, 0, 0), int3(0, 1, 0), int3(0, -1, 0), int3(0, 0, 1), int3(0, 0, -1)};
		for (int i = 0; i < 6; i++) {
			int3 n = int3(t) + dirs[i];
			if (all(n >= 0) && all(n < SHADE_CL_ORE_SIZE))
				light = max(light, previous.read(uint3(n)).rgb);
		}
		float damp = id >= 1u && id <= 14u ? float(id) : 1.0;
		light *= 0.56 / damp;
	}
	next.write(float4(light, 0.0), t);
}

// One step of the spread for the cells of the listed slots (threadgroups of 8^3: eight a slot). list: per entry the slot, bit 31
// set for a coarse one. A cell reads its six neighbours as they are now (other threads may have written theirs this step: either
// value is a valid one, and the spread only converges faster), across slots, nothing from outside the window or from an opaque cell.
kernel void shade_cl_flood(uint3 tg3 [[threadgroup_position_in_grid]], uint3 tid [[thread_position_in_threadgroup]],
                           constant ShadeColorLights &H [[buffer(0)]], device const uchar *ids [[buffer(2)]], device const uint *list [[buffer(3)]],
                           texture3d<float, access::read_write> fineTex [[texture(0)]], texture3d<float, access::read_write> coarseTex [[texture(1)]]) {
	uint tg = tg3.x, entry = list[tg >> 3], brick = tg & 7u;
	bool coarse = (entry >> 31) != 0u;
	int slot = int(entry & SHADE_CL_SLOT_MASK);
	int4 mn = coarse ? H.coarseMin : H.fineMin, dm = coarse ? H.coarseDim : H.fineDim;
	uint base = coarse ? uint(H.coarseMin.w) : 0u;
	int3 size = dm.xyz * 16;
	int3 sc = int3(slot % dm.x, slot / (dm.x * dm.z), (slot / dm.x) % dm.z);
	int3 ws = mn.xyz + shadeClMod(sc - mn.xyz, dm.xyz); // the world section this slot holds
	int3 l = int3(brick & 1u, (brick >> 1) & 1u, brick >> 2) * 8 + int3(tid);
	int3 v = ws * 16 + l;
	uint id = shadeClOrdinaryId(ids[base + uint(slot) * 4096u + shadeClCell(v)]);
	bool rgb = (entry & SHADE_CL_SKIP_RGB) == 0u;
	bool glow = (entry & SHADE_CL_SKIP_GLOW) == 0u;
	uint3 m = uint3(0u);
	uint2 source = uint2(0u);
	const int3 dirs[6] = {int3(1, 0, 0), int3(-1, 0, 0), int3(0, 1, 0), int3(0, -1, 0), int3(0, 0, 1), int3(0, 0, -1)};
	uint own = base + uint(slot) * 4096u;
	int3 tex0 = sc * 16;
	for (int k = 0; k < 6; k++) {
		int3 nl = l + dirs[k];
		uint3 t;
		uint nid;
		if (all(nl >= 0) && all(nl < 16)) { // the same slot (most neighbours): no division
			nid = ids[own + uint((nl.y * 16 + nl.z) * 16 + nl.x)];
			t = uint3(tex0 + nl);
		} else {
			int3 nv = v + dirs[k];
			int ns = shadeClSlot(nv >> 4, mn, dm);
			if (ns < 0) continue;
			nid = ids[base + uint(ns) * 4096u + shadeClCell(nv)];
			t = uint3(shadeClMod(nv, size));
		}
		if (shadeClOrdinaryId(nid) == 15u) continue;
		float4 c = coarse ? coarseTex.read(t) : fineTex.read(t);
		if (rgb) m = max(m, uint3(rint(c.rgb * 255.0)));
		if (glow) source = max(source, shadeClSourceLevels(uint(rint(c.a * 255.0))));
	}
	uint damp = (id >= 1u && id <= 14u ? id : 1u) * (coarse ? 4u : 1u);
	bool glowSource = id >= SHADE_CL_WEAK_ID;
	bool berry = id >= SHADE_CL_BERRY_ID;
	uint emission = glowSource && !berry ? (id - SHADE_CL_WEAK_ID) & 7u : id & 15u;
	uint3 t = uint3(sc * 16 + l);
	float4 o = float4(0.0);
	if (!rgb || (!coarse && !glow && (H.fineMin.w & 2) != 0)) o = coarse ? coarseTex.read(t) : fineTex.read(t);
	if (rgb) {
		uint step = damp * 8u;
		uint3 r = select(m - step, uint3(0u), m < step);
		if (id >= 16u) {
			uint cls = berry ? 0u : glowSource ? (id - SHADE_CL_WEAK_ID) >> 3 : (id - 16u) >> 4;
			float4 c = SHADE_CL_CLASS[min(cls, 7u)];
			float lv = max(float(emission), c.w);
			r = max(r, uint3(clamp((lv + SHADE_CL_BIAS + c.xyz) * 8.0, 0.0, 255.0)));
		}
		if (float(max(r.x, max(r.y, r.z))) < SHADE_CL_DARK_BELOW) r = uint3(0u);
		o.rgb = float3(r) * (1.0 / 255.0);
	}
	if (glow) {
		uint seed = id >= 16u && (entry & SHADE_CL_NO_GLOW_SEED) == 0u ? emission : 0u;
		o.a = float(shadeClSpreadSource(source, damp, seed, glowSource)) * (1.0 / 255.0);
	}
	if (coarse) coarseTex.write(o, t);
	else fineTex.write(o, t);
}

// The listed slots emptied (a slot that now holds another world section, or no longer near a coloured light).
kernel void shade_cl_clear(uint3 tg3 [[threadgroup_position_in_grid]], uint3 tid [[thread_position_in_threadgroup]],
                           constant ShadeColorLights &H [[buffer(0)]], device const uint *list [[buffer(3)]],
                           texture3d<float, access::read_write> fineTex [[texture(0)]], texture3d<float, access::read_write> coarseTex [[texture(1)]]) {
	uint tg = tg3.x, entry = list[tg >> 3], brick = tg & 7u;
	bool coarse = (entry >> 31) != 0u;
	int slot = int(entry & SHADE_CL_SLOT_MASK);
	int4 dm = coarse ? H.coarseDim : H.fineDim;
	int3 sc = int3(slot % dm.x, slot / (dm.x * dm.z), (slot / dm.x) % dm.z);
	uint3 t = uint3(sc * 16 + int3(brick & 1u, (brick >> 1) & 1u, brick >> 2) * 8 + int3(tid));
	float4 value = float4(0.0);
	if ((entry & (SHADE_CL_SKIP_RGB | SHADE_CL_SKIP_GLOW)) != 0u) {
		float4 prev = coarse ? coarseTex.read(t) : fineTex.read(t);
		if ((entry & SHADE_CL_SKIP_RGB) != 0u) value.rgb = prev.rgb;
		if ((entry & SHADE_CL_SKIP_GLOW) != 0u) value.a = prev.a;
	}
	if (coarse) coarseTex.write(value, t);
	else fineTex.write(value, t);
}
#else

static inline float3 shadeOreLightAt(constant ShadeColorLights &H, texture3d<float> oreVol, int3 cameraBlock, float3 local, half sky) {
	if (H.ore.w <= 0.0) return float3(0.0);
	float size = float(SHADE_CL_ORE_SIZE);
	float3 c = float3(cameraBlock - int3(H.ore.xyz)) + local;
	float3 edge = min(c, size - c);
	float border = min(edge.x, min(edge.y, edge.z));
	if (border <= 0.0) return float3(0.0);
	constexpr sampler oreSampler(filter::linear, address::clamp_to_edge, coord::normalized);
	float daylight = mix(1.0, 0.28, smoothstep(0.20, 0.85, float(sky)));
	return oreVol.sample(oreSampler, c / size).rgb * (0.24 * H.ore.w * daylight * smoothstep(0.0, 5.0, border));
}

// Decode the two source levels before interpolating, so ordinary evidence fades with its footprint.
static float2 shadeClFineSources(texture3d<float> tex, float3 c, int3 sz) {
	float3 grid = c - 0.5;
	int3 low = int3(floor(grid));
	float3 frac = grid - float3(low);
	float2 levels = float2(0.0);
	for (uint i = 0u; i < 8u; i++) {
		int3 offset = int3(i & 1u, (i >> 1) & 1u, i >> 2);
		float3 w = select(1.0 - frac, frac, offset != 0);
		float weight = w.x * w.y * w.z;
		if (weight <= 0.0) continue;
		uint3 t = uint3((low + offset) & (sz - 1));
		uint2 local = shadeClSourceLevels(uint(rint(tex.read(t).a * 255.0)));
		levels += weight * float2(local);
	}
	return levels;
}

// One hardware-filtered RGB sample; xyz are in 2^(level - 15), or zero for no light.
static float4 shadeClSample(constant ShadeColorLights &H, texture3d<float> tex, int3 qi, float3 qf, bool coarse, float blockLevel) {
	int4 dm = coarse ? H.coarseDim : H.fineDim;
	int3 sz = dm.xyz * 16;
	// (2.0.1 opt) fine dims (16, 8, 16) * 16 = (256, 128, 256) are powers of two: bitwise mask avoids 3 integer divisions per vertex
	float3 c = coarse ? float3(shadeClMod(qi >> 2, sz)) + (float3(qi & 3) + qf) * 0.25 : float3(qi & (sz - 1)) + qf;
	constexpr sampler s(filter::linear, address::repeat, coord::normalized);
	float4 sample = tex.sample(s, c / float3(sz));
	float3 lv = sample.rgb * (255.0 / 8.0) - SHADE_CL_BIAS;
	float3 rgb = (dm.w & 1) == 0 || max(lv.x, max(lv.y, lv.z)) < -2.5 ? float3(0.0) : exp2(lv - 15.0);
	float coverage = 0.0;
	if (blockLevel > 0.0) {
		float2 sources = (dm.w & 2) != 0 && sample.a > 0.0 ? shadeClFineSources(tex, c, sz) : float2(0.0);
		coverage = shadeClWeakCoverage(sources, blockLevel);
	}
	return float4(rgb, coverage);
}

// How far point qi (blocks) is inside a window (blocks per section unit u), in blocks: < 0 outside.
static inline float shadeClInside(int3 qi, int4 mn, int4 dm, int u) {
	int3 lo = qi - mn.xyz * u, hi = (mn.xyz + dm.xyz) * u - 1 - qi;
	return float(min(min(min(lo.x, lo.z), min(hi.x, hi.z)), min(lo.y, hi.y)));
}

// Weak-source attribution for receivers that need the block-light response without the RGB volume.
static float shadeClWeakAt(constant ShadeColorLights &H, texture3d<float> fineTex, int3 qi, float3 qf,
                          float block, float sky) {
	if (H.tune.w <= 0.0 || block < 0.02 || sky >= 5.0 / 15.0) return 0.0;
	float level = block * 15.0;
	float fallback = shadeClWeakCoverage(float2(0.0), level);
	if ((H.fineDim.w & 2) == 0) return fallback;
	float weight = saturate(shadeClInside(qi, H.fineMin, H.fineDim, 16) / max(H.tune.z, 1.0));
	if (weight <= 0.0) return fallback;
	return mix(fallback, shadeClSample(H, fineTex, qi, qf, false, level).a, weight);
}

// What the coloured light adds to a surface's block-light term, in the units shadeLit2's torch term uses (times albedo x
// ShadeFrame.ambientBlock), at point qi + qf (blocks, qi integer: own terrain's vertex stage evaluates it at each vertex, as vanilla
// lights its vertices; shade_own_fs adds it per pixel), block its vanilla block light 0..1. Where the light reaching it is a torch's,
// nothing; where it is a coloured light's, the torch term turned into that colour at the same brightness, and for the lights that
// spread brighter than vanilla (SHADE_CL_CLASS w) the extra light in their colour. Away from such lights, or where vanilla's light
// is clearly brighter than the volume's (a light it doesn't know yet), nothing. Alpha is the weak share.
static float4 shadeColorLightAt(constant ShadeColorLights &H, texture3d<float> fineTex, texture3d<float> coarseTex, int3 qi, float3 qf,
                                float block, float sky) {
	float bl = block * 15.0;
	float weakLevel = H.tune.w > 0.0 && sky < 5.0 / 15.0 ? bl : 0.0;
	float fallback = weakLevel > 0.0 ? shadeClWeakCoverage(float2(0.0), weakLevel) : 0.0;
	if (H.fineMin.w == 0 || (H.tune.x <= 0.0 && (H.fineMin.w & 2) == 0) || block < 0.02)
		return float4(0.0, 0.0, 0.0, fallback);
	float band = max(H.tune.z, 1.0);
	float wFine = saturate(shadeClInside(qi, H.fineMin, H.fineDim, 16) / band);
	float3 L = float3(0.0);
	float weak = fallback;
	if (wFine > 0.0 && H.fineDim.w != 0) {
		float4 fine = shadeClSample(H, fineTex, qi, qf, false, weakLevel);
		L = fine.rgb * wFine;
		weak = mix(fallback, fine.a, wFine);
	}
	if (wFine < 1.0 && H.coarseDim.w != 0) {
		float wCoarse = saturate(shadeClInside(qi, H.coarseMin, H.coarseDim, 64) / (2.0 * band));
		if (wCoarse > 0.0) L += shadeClSample(H, coarseTex, qi, qf, true, 0.0).rgb * (wCoarse * (1.0 - wFine));
	}
	float lmax = max(L.x, max(L.y, L.z));
	if (lmax <= 1e-6 || H.tune.x <= 0.0) return float4(0.0, 0.0, 0.0, weak);
	float level = 15.0 + log2(lmax);
	float3 hue = L / lmax;
	float3 tint = hue / max(dot(hue, SHADE_CL_LUMW), 1e-3);
	// how surely the surface's own block light is these lights': full while their level is within one of it, none once vanilla's is
	// three brighter (a torch the volume doesn't hold yet: a section not read, past the window)
	float w = saturate(1.0 - (bl - level - 1.0) * 0.5) * H.tune.x;
	float b3 = block * block * block;
	float b9 = b3 * b3 * b3;
	float F = 0.76 * b9 + 0.24 * pow(max(block, 1e-3), 3.2);
	float3 add = F * w * (tint - 1.0);
	if (level > bl + 0.25 && H.tune.y > 0.0) {
		// the boosted lights' own light past vanilla's (only a coloured one: a torch-coloured light has no saturation)
		float c = saturate(level / 15.0), c3 = c * c * c;
		float c9 = c3 * c3 * c3;
		float Fc = 0.76 * c9 + 0.24 * pow(max(c, 1e-3), 3.2);
		float sat = saturate((1.0 - min(hue.x, min(hue.y, hue.z))) * 2.0);
		add += max(Fc - F, 0.0) * sat * H.tune.y * H.tune.x * tint;
	}
	return float4(add, weak);
}
#endif
#endif
