// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Catmull-Rom history sampling (taaCatmullRom) after Matt Pettineo (MJP), "Bicubic texture filtering with the Catmull-Rom
// spline in 9 / 5 taps" (https://gist.github.com/TheRealMJP/c83b8c0f46b63f3a88a5986f4fa982b1), MIT License; the 5-tap
// variant (corners dropped and renormalised) follows Jimenez, "Filmic SMAA", SIGGRAPH 2016. Everything else here is
// original, built from public techniques: Karis 2014 (YCoCg neighbourhood rectification, luma-weighted resolve), Salvi 2016
// (variance clipping), Yang et al. 2020 (confidence-weighted temporal upsampling).
//
// mcopt native shading: temporal anti-aliasing and upscaling (TAAU, shader bible E18), compiled natively by mctaa.m.
//
// taau_fs runs once per OUTPUT pixel (native resolution) as a fragment pass into two compressible targets:
//   color(0) RGBA16Float: the resolved colour (rgb, in the input's encoding) and the pixel's history age in frames (a);
//   color(1) R16Float:    linear view depth (clip w, blocks) of the nearest input sample, for next frame's disocclusion test.
// Both are ping-ponged by mctaa.m: next frame reads them as `hist` / `histDepth`.
// taa_output_fs then copies the resolve into the game's main target with a contrast-limited sharpen.
//
// Conventions (same as every mcopt target): rows are in GL order (texture row 0 = bottom of the picture), so a pixel
// centre (x + 0.5, row + 0.5) of a W x H target is NDC ((x + 0.5) / W * 2 - 1, (row + 0.5) / H * 2 - 1) and Metal
// texture coordinates need no flip. Depth is reversed Z in [0, 1] (0 = far plane / sky).
//
// The INPUT is the jittered world render: a viewport sub-rect (0, 0, input.xy) of textures that may be larger (dynamic
// resolution renders into fixed-size targets). The scene is drawn shifted by `jitter.xy` input pixels (the projection's
// sub-pixel offset, Halton 2,3), so the input pixel centred at c + 0.5 shows the unjittered scene point c + 0.5 - jitter,
// and output pixel centre q maps to unjittered input position q * ratio.
#include <metal_stdlib>
using namespace metal;

struct TaaParams {
	float4x4 invCur;  //   0  this frame's unjittered clip -> camera-relative world
	float4x4 prevVP;  //  64  camera-relative world (this frame's camera) -> last frame's unjittered clip
	float4 ground;    // 128  x ground-cover flicker hold (0 outside calm frames), y its full strength below this motion (output
	                  //      px a frame), z zero from this motion, w reserved
	float4 input;     // 144  xy active input size (px), z flicker hold (0 off), w its sensitivity
	float4 output;    // 160  xy output size (px), zw 1 / output size
	float4 jitter;    // 176  xy this frame's jitter (input px), zw input px per output px (input.xy / output.xy)
	float4 blend;     // 192  x minimum blend weight of the current frame, y clip box size (sigmas), z history age cap, w 1 = no history
	float4 misc;      // 208  x history rescale (exposure now / then; M2 reads ShadeGpu.exposure at buffer(1) instead), y where the clip boost starts (box units, <= 1: 1), z particle mask: 0 off, else 0.85 + share kept on pixels covered in both frames, w debug view (taau_debug_fs)
	float4 sharpen;   // 224  x strength (0 off), y current-frame weight floor in motion (full at 0.5 px/frame), z anti-flicker (0 off), w motion floor only off-centre (0 off)
	float4x4 reproj;  // 240  (FT2.8, audit idx 64) prevVP x invCur: this frame's unjittered clip -> last frame's, times h.w
	// (1.2.7 candidate 7) swaying leaves: the leaves' wobble phases this frame and last (ShadeFoliage, own/terrain.metal ownSway),
	// and xyz the camera's absolute position modulo 1024 (the wobble's wrap), w 1 = follow them (mcopt.shade.taa.leafMotion)
	float4 leafNow;   // 304
	float4 leafPrev;  // 320
	float4 leafCam;   // 336  (w: 1 with the leaves' sway, 0 without, + 16 with mcopt.shade.taa.waterStars: taaLeafW, taaWaterStars)
	float4 still;     // 352  the still cycle (TaaConfig.stillCycle), for still pixels: x the share of a clip held back each frame (0: off),
	                  //      y the age one with two depth layers is kept at, z their minimum weight of the current frame (blend.x: off),
	                  //      w DH stability (0..1)
	float4 edge;      // 368  still pixels with two depth layers (a leaf against the sky, a skyline; issue #137): x the share of
	                  //      a clip held back (TaaConfig.edgeSoft, 0: as before), y the age a change far outside the box costs
	                  //      that hold and the lock (TaaConfig.edgeBreak, 0: off), z the lock: the share held back on a two-layer pixel
	                  //      that moves less than w output px per frame (swaying leaves; TaaConfig.lock, 0: off), w TaaConfig.lockPx
	float4 calm;      // 384  a camera that drifts (TaaConfig.calmPx): x 1 = this frame's move is small enough, y the output px per
	                  //      frame at which a pixel stops counting as calm, z the still camera's wider clip box (sigmas added), w bit 1 TaaConfig.layerKeep, bit 2 TaaConfig.plantSway
};

// leafCam.w carries two things: the leaves' sway (1 + leafMinPx when on, at most 5) and, as + 16, the
// mirrored stars' rule (mcopt.shade.taa.waterStars)
static inline float taaLeafW(float w) { return w >= 8.0 ? w - 16.0 : w; }
static inline bool taaWaterStars(float w) { return w >= 8.0; }

// (1.2.7 candidate 7) The leaves' and vines' wobble at absolute (mod 1024) position a for phases ph, times amplitude A: own/terrain.metal
// ownSway's leaves branch, KEEP IN SYNC. The terrain's cutout pass writes 2 + A into the scene's alpha where a waving leaf is drawn.
static inline float3 taaLeafSway(float3 a, float4 ph, float A) {
	const float K = 6.2831853 / 32.0;
	float3 d;
	d.x = sin(ph.x + dot(a, K * float3(3, 2, 5))) + 0.5 * sin(ph.y + dot(a, K * float3(-7, 4, 3)));
	d.y = 0.5 * sin(ph.z + dot(a, K * float3(5, -3, 2)));
	d.z = sin(ph.y + dot(a, K * float3(-2, 5, 4))) + 0.5 * sin(ph.w + dot(a, K * float3(6, 3, -5)));
	return d * A;
}

// M3 per-object motion (bible E18 step 4, original, cheap): the entities that moved since last frame (ShadeMotion, at most
// TAA_MOVERS), as camera-relative world boxes at this frame's render position plus their render-position change this frame.
// A pixel whose reconstructed surface lies in a box is reprojected from (world - delta) instead of world: no render target,
// no change to the world passes; only translation (limb swing and turning stay with the rectification).
#define TAA_MOVERS 32
struct TaaMovers {
	uint4 count;                 // x movers
	float4 box[TAA_MOVERS * 3];  // per mover: min.xyz, max.xyz, delta.xyz (blocks, now - last frame)
};

static inline float3 taaMoverDelta(float3 world, constant TaaMovers &mv) {
	uint n = min(mv.count.x, uint(TAA_MOVERS));
	for (uint i = 0; i < n; i++) {
		float3 lo = mv.box[i * 3].xyz, hi = mv.box[i * 3 + 1].xyz;
		if (all(world >= lo) && all(world <= hi)) return mv.box[i * 3 + 2].xyz;
	}
	return float3(0.0);
}

// Whether world (camera-relative) lay in a mover's box last frame: the mover has since moved off it.
static inline bool taaMoverLeft(float3 world, constant TaaMovers &mv) {
	uint n = min(mv.count.x, uint(TAA_MOVERS));
	for (uint i = 0; i < n; i++) {
		float3 d = mv.box[i * 3 + 2].xyz;
		if (all(world >= mv.box[i * 3].xyz - d) && all(world <= mv.box[i * 3 + 1].xyz - d)) return true;
	}
	return false;
}

// (1.1.1) Inf or NaN, by the bit pattern: under fast math (mctaa.m) the compiler may fold isfinite() to true, and a bad
// pixel kept in the history spreads into a growing black or white block.
static inline bool taaBad(half4 v) { return any((as_type<ushort4>(v) & ushort4(0x7c00)) == ushort4(0x7c00)); }
static inline bool taaBad(float3 v) { return any((as_type<uint3>(v) & uint3(0x7f800000)) == uint3(0x7f800000)); }

struct TaaVOut { float4 position [[position]]; };

// One triangle covering the target.
vertex TaaVOut taa_vs(uint id [[vertex_id]]) {
	float2 p = float2((id << 1) & 2, id & 2);
	TaaVOut o;
	o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
	return o;
}

// ---- colour space ---------------------------------------------------------------------------------------------------
// TAA_HDR (function constant 0, set by mctaa.m): the input is linear HDR (M2's pre-exposed scene), so samples blend in a
// range-compressed space (c / (1 + luma), Karis 2014) where one very bright sample can't dominate a neighbourhood and
// flicker; reversible. Off (M1's tonemapped RGBA8 input), colours are already bounded and blend as they are.
constant bool TAA_HDR [[function_constant(0)]];
constant bool taaHdr = is_function_constant_defined(TAA_HDR) && TAA_HDR;
// (FT2.8, audit idx 63) function constant 1 false: the resolve without the M3 movers code (mctaa.m binds it on frames with no
// mover: -0.025 ms at Retina 0.8, taatest perf TAAHDR=1); unset: with it
constant bool TAA_MOVERS_ON [[function_constant(1)]];
constant bool taaMoversOn = !is_function_constant_defined(TAA_MOVERS_ON) || TAA_MOVERS_ON;
// The no-holds variant also eliminates both R8 gathers and the mover-box test for a vacated edge.
// Keep the defaults for debug, GI and offline callers which only specialize constants 0..2.
constant bool TAA_HOLDS [[function_constant(3)]];
constant bool taaHolds = !is_function_constant_defined(TAA_HOLDS) || TAA_HOLDS;
#ifdef MCOPT_GI
// A stationary PTGI upscale may reconstruct the actual coverage of two certified terrain planes.
constant bool TAA_GI_CREASES [[function_constant(2)]];
constant bool taaGiCreases = is_function_constant_defined(TAA_GI_CREASES) && TAA_GI_CREASES;
#endif
static inline half3 taaCompress(half3 c) {
	return taaHdr ? c / (1.0h + dot(c, half3(0.2126h, 0.7152h, 0.0722h))) : c;
}
static inline float3 taaExpand(float3 c) {
	return taaHdr ? c / max(1.0 - dot(c, float3(0.2126, 0.7152, 0.0722)), 1e-4) : c;
}

// ---- history fetch: Catmull-Rom in 5 bilinear taps (MJP, MIT; see the header) ------------------------------------------
// Positions in float (they span the whole output), weights and colours in half (this pass is bound by ALU and latency, not
// bandwidth: tools/shade/taatest perf). centreA: the alpha of the centre tap, i.e. the bilinear history age, so the age
// needs no fetch of its own.
// (FT2.8, audit idx 69) Each tap rescaled and range-compressed before the weights (with TAA_HDR; Karis 2014), so the result is
// in the resolve's compressed space: on linear HDR the spline's negative outer lobes rang 1-2 px outside the sun disc and water
// glints (more than ~15x their surroundings) whenever the camera moved, below 0 per channel (dark or hue-shifted rings, fed
// back at 0.8-0.9). Only with -Dmcopt.shade.taaCompressTaps=true (else TAA_LINEAR_HISTORY, the default: FT2.7's linear filter, then compress;
// the motion shots showed no ring to remove).
// (+0.035 ms at Retina 0.8, taatest perf TAAHDR=1; a live switch between the two cost +0.1 ms: two inlined filters)
// (1.2.4, GitHub issue #8) the linear filter's taps at most 16384: the spline sums in half, and around a sun pre-exposed near
// half's 65504 (the exposure still high from a dark view) its centre weights (up to ~1.2) overflowed to Inf, then NaN, and the
// resolve stored the pixel black (max(NaN, 0) = 0) until the exposure came down: black dots in the sun, plain in XDR. 16384 is
// far past what the display shows (the tone curve and the XDR peak top out ~100 pre-exposed)
static inline half3 taaTap(half3 c, float rescale, bool comp) {
	if (!comp) return min(c, half3(16384.0h));
	float3 x = float3(c) * rescale;
	return half3(x / (1.0 + dot(x, float3(0.2126, 0.7152, 0.0722))));
}
static inline half3 taaCatmullRom(texture2d<half> tex, sampler s, float2 uv, float2 size, float2 invSize, thread half &centreA,
                                  float rescale = 1.0, bool comp = false) {
	float2 pos = uv * size;
	float2 t1 = floor(pos - 0.5) + 0.5;     // centre of the texel at grid index 1
	half2 f = half2(pos - t1);
	half2 w0 = f * (-0.5h + f * (1.0h - 0.5h * f));
	half2 w1 = 1.0h + f * f * (-2.5h + 1.5h * f);
	half2 w2 = f * (0.5h + f * (2.0h - 1.5h * f));
	half2 w3 = f * f * (-0.5h + 0.5h * f);
	half2 w12 = w1 + w2;
	float2 t0 = (t1 - 1.0) * invSize, t3 = (t1 + 2.0) * invSize, t12 = (t1 + float2(w2 / w12)) * invSize;
	half4 cc = tex.sample(s, t12);
	centreA = cc.a;
	half3 c = taaTap(tex.sample(s, float2(t12.x, t0.y)).rgb, rescale, comp) * (w12.x * w0.y)
		+ taaTap(tex.sample(s, float2(t0.x, t12.y)).rgb, rescale, comp) * (w0.x * w12.y)
		+ taaTap(cc.rgb, rescale, comp) * (w12.x * w12.y)
		+ taaTap(tex.sample(s, float2(t3.x, t12.y)).rgb, rescale, comp) * (w3.x * w12.y)
		+ taaTap(tex.sample(s, float2(t12.x, t3.y)).rgb, rescale, comp) * (w12.x * w3.y);
	// (2.0.1 opt) exact identity since w0 + w12 + w3 == 1: wsum = w12.x + w12.y - w12.x * w12.y
	half wsum = w12.x + w12.y - w12.x * w12.y;
	return max(c / wsum, 0.0h); // the spline's negative lobes can ring below 0 at hard edges
}

#ifdef MCOPT_GI
// (experimental path-traced GI) crease and model-edge reconstruction for a stationary upscale: its code is ptgi_taa.metal,
// put here in the GI variant of this file only (ShadeTaa)
#include "ptgi_taa.metal"
#endif
// (mcopt.shade.taa.plantMotion) a waving plant's step on the screen since last frame, NDC x and y, from the scene alpha
// (terrain_own.metal soPlantAlpha: 1024 + 25 qx + qy with qx, qy 0..24, i.e. 1024..1648, square-root steps up to 0.02; the
// bound is the last code itself)
static inline bool taaPlantCode(half a) { return a >= 1023.5h && a <= 1648.0h; }
// shade_own_fs writes 1.4375 (exact in RGBA16F); the range also takes a blend that pulled it towards 1 (translucent terrain
// writes its own alpha today, so that case does not occur). No other code lies in (1, 1.4375].
static inline bool taaGroundCode(half a) { return a > 1.004h && a <= 1.4375h; }
static inline float2 taaPlantStep(half a) {
	float code = float(a) - 1024.0;
	float2 q = (float2(floor(code / 25.0), fmod(code, 25.0)) - 12.0) / 12.0;
	return sign(q) * q * q * 0.02;
}

static inline bool taaSameLayer(float a, float b) {
	bool sa = a > 60000.0, sb = b > 60000.0;
	if (sa || sb) return sa == sb;
	return abs(a - b) <= 0.15 * min(a, b) + 0.5;
}

struct TaaOut {
	half4 color [[color(0)]];
	// (2.0.1c) RGBA16Float: r = nearest view depth (blocks, 65000 = sky; unchanged for disocclusion & water SSR),
	// g = temporally resolved near-layer coverage [0,1], b = near-layer view depth, a = far-layer view depth
	half4 depth [[color(1)]];
};

// One gather covers the four nearest contributors to the reconstruction. Keep all four in the live
// sub-rect: a larger scale last frame can leave particles in the unused border.
static inline half taaCoverage(texture2d<half> mask, float2 pixel, float2 size) {
	constexpr sampler point(filter::nearest, address::clamp_to_edge);
	float2 pos = clamp(pixel, float2(0.5), size - 1.0);
	half4 a = mask.gather(point, pos / float2(mask.get_width(), mask.get_height()));
	return max(max(a.x, a.y), max(a.z, a.w));
}

// The resolve of output pixel centre q; debug (mcopt.shade.taaDebug views) gets the colour to show instead, so the
// history itself is never polluted by a debug view.
static inline TaaOut taauResolve(float2 q, constant TaaParams &p, constant float4 &exposure, constant TaaMovers &movers, texture2d<half> cur,
                                 texture2d<half> prevReactive, float4 prevRaster,
#ifdef MCOPT_GI
                                 depth2d<float> curDepth, texture2d<half> hist, texture2d<half> histDepth, texture2d<half> reactive,
                                 texture2d<half, access::read> material, texture2d<float, access::read> opaqueDepth,
                                 device const uint *cells, device const uint *models, constant float4 &grid, thread half3 &debug)
#else
                                 depth2d<float> curDepth, texture2d<half> hist, texture2d<half> histDepth, texture2d<half> reactive, thread half3 &debug)
#endif
{
	// history rescale (exposure now / when the history was made): M2 binds ShadeGpu.exposure here (x now, z last frame's),
	// M1 and the headless test (misc.x, -, 1, -)
	half rescale = exposure.x > 0.0 && exposure.z > 0.0 ? half(clamp(exposure.x / exposure.z, 0.25, 4.0)) : 1.0h;
	constexpr sampler linear(filter::linear, address::clamp_to_edge);
	float2 pin = q * p.jitter.zw + p.jitter.xy;        // that scene point in the jittered input raster (pixel units)
	int2 last = int2(p.input.xy) - 1;
	int2 base = clamp(int2(floor(pin)), int2(1), last - 1); // the 3x3 stays inside the live sub-rect (the rest is stale)

	constexpr sampler point(filter::nearest, address::clamp_to_edge);
	float4 z4 = curDepth.gather(point, pin / float2(curDepth.get_width(), curDepth.get_height()));
	float zmax = max(max(z4.x, z4.y), max(z4.z, z4.w));

	// The 3x3 input neighbourhood: a reconstruction of this frame's colour at q (separable Gaussian fit of Blackman-Harris)
	half2 off = half2(float2(base) + 0.5 - pin);        // offset of the base texel's centre from pin, in (-1, 0] (wider at the edges)
	half3 ox = half3(off.x - 1.0h, off.x, off.x + 1.0h), oy = half3(off.y - 1.0h, off.y, off.y + 1.0h);
	half3 wx = exp2(-3.30377h * ox * ox), wy = exp2(-3.30377h * oy * oy);
	half3 sum = 0.0h, m1 = 0.0h, m2 = 0.0h;
	half3 anchor = 0.h;
	// Only leaf disocclusion needs a count. For plants and ground, checking the
	// nearest tap suffices: a matching tap was itself counted by the old read gate.
	// Match the depth gather's corner and tie order (x, y, z, w). The old base + pick
	// is always in the clamped 3x3, even at the live border. Select its alpha as we go.
	bool right = z4.x != zmax && (z4.y == zmax || z4.z == zmax);
	bool bottom = z4.x == zmax || z4.y == zmax;
	int pickX = int(off.x <= 0.0h) + int(right);
	int pickY = int(off.y <= 0.0h) + int(bottom);
	half la = 0.0h;
	ushort leafCount = 0;
#ifdef TAA_DH_SKY
	half centreAlpha = 0.0h;
	half maxAlpha = -1.0h;
#endif
	constexpr sampler texel(coord::pixel, filter::nearest, address::clamp_to_edge);
	float2 centre = float2(base) + 0.5;
	for (int dy = 0; dy < 3; dy++) {
		half3 row = 0.0h;
		half3 alphas;
		for (int dx = 0; dx < 3; dx++) { // immediate texel offsets: no address maths per tap
			// (1.2.4, issue #8) an Inf from a shader's own maths would compress to NaN: at most 60000 (NaN: 0, outweighed by its neighbours)
			half4 s = cur.sample(texel, centre, int2(dx - 1, dy - 1));
#ifdef TAA_DH_SKY
			maxAlpha = max(maxAlpha, s.a);
			if (dx == 1 && dy == 1) centreAlpha = s.a;
#endif
			alphas[dx] = s.a;
			leafCount += ushort(s.a > 1.5h && (!taaHolds || s.a < 8.0h));
			half3 c = taaCompress(clamp(s.rgb, 0.0h, 60000.0h));
			row += c * wx[dx];
			// Center both moments on the first tap. Otherwise FP16 cancellation in one
			// nearly flat channel can collapse the clip box for all three as jitter changes.
			if (dx == 0 && dy == 0) anchor = c;
			half3 offset = c - anchor;
			m1 += offset;
			m2 += offset * offset;
		}
		if (taaHolds && dy == pickY) la = pickX == 0 ? alphas.x : pickX == 1 ? alphas.y : alphas.z;
		sum += row * wy[dy];
	}
	if (taaLeafW(p.leafCam.w) <= 0.5) leafCount = 0u;
	if (zmax <= 0.0) la = 0.0h;
	half wsum = (wx.x + wx.y + wx.z) * (wy.x + wy.y + wy.z);
	half wnear = max3(wx.x, wx.y, wx.z) * max3(wy.x, wy.y, wy.z);
	half3 current = sum / wsum;
	half3 mean = m1 * (1.0h / 9.0h);
	half3 sigma = sqrt(max(m2 * (1.0h / 9.0h) - mean * mean, 0.0h));
	mean += anchor;

	// Camera motion from depth: this pixel's (nearest) surface in last frame's clip space
	float2 ndc = q * p.output.zw * 2.0 - 1.0;
	float4 v4 = float4(ndc, zmax, 1.0);
	float4 invWRow = float4(p.invCur[0].w, p.invCur[1].w, p.invCur[2].w, p.invCur[3].w);
#ifdef TAA_DH_SKY
	// dh_copy mode 1 reserves -1 for shore coverage only. Mode 2 carries
	// negative reciprocal distance between two clamped endpoints. Use the
	// ray length to recover reciprocal view depth and solve for clip z
	// so reproj includes both frames' view bob, even at the edge of the screen.
	// Native geometry wins the gather. Leave zmax and the two-layer depth
	// alone: post effects still expect the sky sentinel behind the near world.
	bool lod = zmax <= 0.0 && centreAlpha < -1.0h / 16384.0h && centreAlpha > -1.0h / 16.0h;
	if (lod) {
		float invDepth = length((p.invCur * v4).xyz) * float(-centreAlpha);
		v4.z += (invDepth - dot(invWRow, v4)) / invWRow.z;
	}
#else
	constexpr bool lod = false;
#endif
	float iw = 1.0 / dot(invWRow, v4);
	float viewDepth = iw;
	float3 moved = float3(0.0);
	// Without plant and ground codes only a pixel near a leaf needs the winning tap.
	if (!taaHolds && leafCount > 0u && zmax > 0.0)
		la = cur.read(uint2(base + int2(pickX, pickY) - 1)).a;
	bool leafMoved = la > 1.5h && la < 8.0h && taaLeafW(p.leafCam.w) > 0.5;
	// the leaf's sway since last frame (world blocks), and (mcopt.shade.taa.leafMinPx, leafCam.w = 1 + it) a leaf that moves less than
	// that many output px is resolved as still: the moving resolve made still autumn canopies sparkle under /tick freeze
	float3 leafDelta = float3(0.0);
	if (leafMoved) {
		float A = float(la) - 2.0;
		float3 a = (p.invCur * v4).xyz * iw + p.leafCam.xyz;
		leafDelta = taaLeafSway(a, p.leafNow, A) - taaLeafSway(a, p.leafPrev, A);
		float leafMinPx = taaLeafW(p.leafCam.w) - 1.0;
		if (leafMinPx > 0.0) {
			float4 pr = (p.reproj * v4) * iw, pl = pr - p.prevVP * float4(leafDelta, 0.0);
			float px = pr.w > 1e-4 && pl.w > 1e-4 ? length((pl.xy / pl.w - pr.xy / pr.w) * 0.5 * p.output.xy) : 1e3;
			if (px < leafMinPx) leafMoved = false;
		}
	}
	// plantSway selects the moving resolve for a moving blade even on a still camera.
	// Only plantMotion adds its step to the reprojection.
	// calm.w (an integer, TaaConfig): bit 0 layerKeep, 1 plantSway, 2 plantMotion, 3 unused, bits 4-9 plantHold, 10-15 plantMinPx
	// in 0.05 px, 16-21 plantNear in blocks, 22-23 plantLeave
	int plantBits = taaHolds ? int(p.calm.w) : 0;
	// (particle mask) a particle over the plant here this frame: its blended alpha is no plant's step (a translucent one over a
	// still blade made a false code), so the pixel is resolved as the particle's, not reprojected by a step
	half coverageNow = taaHolds && p.misc.z > 0.0 ? taaCoverage(reactive, pin, p.input.xy) : 0.0h;
	bool plantFlag = taaPlantCode(la) && (plantBits & 2) != 0 && coverageNow == 0.0h;
	half plantLeave = (plantBits & 2) != 0 ? half((plantBits >> 22) & 3) : 0.0h;
	float2 plantNdc = float2(0.0);
	bool plantPx = false;
	half plantCap = 1024.0h;
	// A resting blade (12,12) still owns the pixel for plantLeave. Its step is exactly zero.
	if (plantFlag && la != 1336.0h) {
		plantNdc = taaPlantStep(la);
		float stepPx = length(plantNdc * 0.5 * p.output.xy);
		float plantMinPx = float((plantBits >> 10) & 63) * 0.05;
		float plantNear = float((plantBits >> 16) & 63);
		// Keep the still resolve for distant, sub-pixel movement. Nearby plants follow even small steps.
		plantPx = stepPx > plantMinPx || (iw < plantNear && stepPx > 0.01);
		float plantHold = float((plantBits >> 4) & 63);
		if (plantPx && plantHold > 0.0) plantCap = half(clamp(plantHold / max(stepPx, 1e-3), 1.0, 1024.0));
	}
	// (2.0.1c) camStill covers both blend.w == -1 (0 movers) and -2 (movers present, e.g. villagers/mobs): outside mover
	// boxes, static pixels still use 1-read exact identity reprojection and avoid Halton-jittered depth disocclusion strobing
	bool camStill = p.blend.w < -0.5 && p.misc.w < 0.5;
	bool hasMovers = taaMoversOn && movers.count.x > 0u && zmax > 0.0;
	if (camStill && !leafMoved && hasMovers) {
		moved = taaMoverDelta((p.invCur * v4).xyz * iw, movers);
	}
	bool stillPx = camStill && !leafMoved && !plantPx && all(moved == float3(0.0));
	float4 prev;
	float2 uvPrev, prevNdc = ndc;
	if (stillPx) {
		prev = float4(ndc * iw, 0.0, iw);
		uvPrev = q * p.output.zw;
	} else {
		prev = (p.reproj * v4) * iw;
		if (hasMovers) {
			if (!camStill || leafMoved) moved = taaMoverDelta((p.invCur * v4).xyz * iw, movers);
			prev -= p.prevVP * float4(moved, 0.0);
		}
		// (plantMotion) a moving plant: from where its sway had it last frame
		if (plantPx && (plantBits & 4) != 0) prev.xy -= plantNdc * prev.w;
		if (leafMoved) prev -= p.prevVP * float4(leafDelta, 0.0);
		prevNdc = prev.xy / prev.w;
		uvPrev = prevNdc * 0.5 + 0.5;
	}

	float motionPx = stillPx ? 0.0 : length(uvPrev * p.output.xy - q);
	// (calm) A camera that drifts by a fraction of a pixel a frame (crouching or standing up eases the eye height for most of a
	// second; the last frames of a stop) is resolved like a still one, the history still reprojected: the still cycle's soft
	// clip and running average and the wider box, faded out by the pixel's own motion. In the moving resolve such a drift made
	// thin far detail (grass tips) blink every jitter cycle, 30 times as often as at rest (lab, 2026-12-15). 1 on still pixels.
	half calm = stillPx ? 1.0h : (taaHolds && p.calm.x > 0.0 && !leafMoved && !plantPx && all(moved == float3(0.0))
		? half(saturate(1.0 - motionPx / max(p.calm.y, 1e-3))) : 0.0h);
	TaaOut o;
	bool skyNow = zmax <= 0.0;
	float vdNear = skyNow ? 65000.0 : clamp(viewDepth, 0.01, 60000.0);
	float zmin = min(min(z4.x, z4.y), min(z4.z, z4.w));
	bool valid = p.blend.w < 0.5 && prev.w > 0.0 && all(uvPrev > 0.0) && all(uvPrev < 1.0);
	// A falling leaf can have the depth of the grass behind it. Reject its colour where it was as
	// well as where it is, even if it crossed several pixels or vanished between frames.
	half coverage = 0.0h, coverageBoth = 0.0h;
	if (taaHolds && p.misc.z > 0.0) {
		coverage = coverageNow;
		if (valid && prevRaster.x > 0.0) {
			half then = taaCoverage(prevReactive, uvPrev * prevRaster.xy + prevRaster.zw, prevRaster.xy);
			coverage = max(coverage, then);
			coverageBoth = min(coverageNow, then);
		}
	}
	half age = 0.0h;
	half3 history = current;
	half disocclusion = 0.0h;
	// (issue #137, edge.x > 0) the stored age of a still pixel, which keeps growing on a two-layer edge, and whether one
	// layer just replaced another (uncovered ground, a block placed): that restarts it
	half persist = 0.0h;
	bool freshLayer = false;
	// (plantLeave) the history here was a moving plant: its history depth's g (near-layer coverage, 0..1) is stored as -1 - g
	bool leftPlant = false;
	// (issue #137, the lock below) this pixel still shows one of the two surfaces its history was made of, and nothing came or went
	bool lockLayers = false;
	// the history's near layer (view depth; 0: none read)
	float histNear = 0.0;
#ifdef MCOPT_GI
	bool sameStationaryDepth = false;
#endif
	o.depth = half4(half(vdNear), 1.0h, half(vdNear), half(vdNear));
	if (valid) {
		uint2 hp = stillPx ? uint2(q) : uint2(min(uvPrev * p.output.xy, p.output.xy - 1.0));
		half4 pd = histDepth.read(hp);
		histNear = float(pd.b);
		// (plantLeave) the mark rides in g's sign: read with this nearest read, never filtered (a filtered colour alpha averaged
		// a plant's and its neighbour's ages to nothing)
		if (pd.g < 0.0h) {
			pd.g = -1.0h - pd.g;
			leftPlant = !plantFlag && plantLeave > 0.0h;
		}
#ifdef MCOPT_GI
		sameStationaryDepth = taaGiCreases && stillPx && !skyNow && abs(float(pd.r) - vdNear) < .015 + .008 * vdNear;
#endif
		// (2.0.1c anti-flicker) on stillPx (still camera, outside mover boxes, non-swaying surface), depth jumps across
		// static silhouettes come from Halton(2,3) jitter flipping zmax (especially on RG11B10F balanced/performance where
		// leafCount is unavailable); color variance clipping handles real block edits cleanly, so keep disocclusion = 0.
		float stored = float(pd.r);
		bool skyThen = stored > 60000.0;
		// Still and calm pixels keep the layer history across jitter flips, as do moving plants
		// on a still or drifting camera. Skip the rejection tests whose result they would clear.
		if (!stillPx && calm == 0.0h && !(plantPx && (camStill || p.calm.x > 0.0))) {
			float tolerance = 0.03 * prev.w + 0.1;
			disocclusion = skyNow || skyThen ? half(skyNow != skyThen) : half(saturate((abs(stored - prev.w) - tolerance) / tolerance));
			// In motion (panning, walking), when z4 straddles a silhouette with low relative parallax (<1.5 output px, e.g.
			// rotation or distant hills/horizon/leaves) and stored matches the far layer zmin, Halton jitter flipped zmax
			// across the edge rather than exposing a true disocclusion — keep history (still variance-clamped!).
			if (disocclusion > 0.0h && ((zmin <= 0.0 && zmax > 0.0) || (zmin > 0.0 && zmax > zmin * 1.15))) {
				float4 vFar = float4(ndc, zmin, 1.0);
				float iwFar = 1.0 / dot(invWRow, vFar);
				float4 prevFar = (p.reproj * vFar) * iwFar;
				float2 uvPrevFar = prevFar.xy / max(prevFar.w, 1e-4) * 0.5 + 0.5;
				float2 parallax = (uvPrevFar - uvPrev) * p.output.xy;
				if (dot(parallax, parallax) < 2.25) {
					bool farMatch = (zmin <= 0.0) ? skyThen : (!skyThen && abs(stored - prevFar.w) < 0.05 * prevFar.w + 0.15);
					if (farMatch) disocclusion = 0.0h;
				}
			}
			// Swaying alpha-cutout leaves (RGBA16F): preserve enclosed canopy-hole history under sway
			if (disocclusion > 0.0h && skyNow != skyThen && leafCount > 0u) {
				if (camStill) {
					if (leafCount >= 3u) {
						disocclusion = 0.0h;
					} else if (skyNow || zmin <= 0.0) {
						disocclusion = 0.0h;
					}
				} else if (leafCount >= 3u) {
					disocclusion = min(disocclusion, 0.15h);
				}
			}
			// (calm.w, TaaConfig.layerKeep) the depth found is one of the history's two layers (#137): the jitter picked a grass
			// blade or the ground behind it, which the single stored depth calls a disocclusion. Sideways walk through grass, far
			// grass band: 99 -> 73 blinks a frame (lab, 2026-12-15)
			if (disocclusion > 0.0h && !skyNow && !skyThen && (plantBits & 1) != 0
				// (not only a two-layer history (pTwo): a flower or blade half a block before the ground keeps its layers closer than
				// that, and requiring it brought back the shimmer after walking, in game 2026-12-16)
				&& (taaSameLayer(prev.w, float(pd.b)) || taaSameLayer(prev.w, float(pd.a)))) disocclusion = 0.0h;
		}
		// Only the original rejection and silhouette exceptions may reuse geometry. Similar
		// projected colours on different terraces or leaves do not imply a second depth layer.
		// A mob that moved off this pixel (knocked back, walking) while the camera stands still: the pixel is outside this frame's
		// boxes, so it took the still path above, which skips the depth test, and over the sky or Distant Horizons' land (zmax 0)
		// no mover test ran at all; the LOD holds then kept the mob's history there for a second (seen in game 2026-12-20: a
		// creeper's head over DH land). Where the history's near layer lay in a mover's box last frame and this pixel no longer
		// shows that surface, the history is dropped as on any disocclusion. (p.invCur * v4).xyz is the ray's point at view depth 1
		// whatever v4.z, so it holds for a sky pixel too.
		if (disocclusion < 1.0h && taaMoversOn && movers.count.x > 0u && histNear > 0.0 && histNear < 60000.0
			&& !taaSameLayer(vdNear, histNear) && taaMoverLeft((p.invCur * v4).xyz * histNear, movers))
			disocclusion = 1.0h;
		bool reuseDepth = disocclusion < 0.5h;
		if (disocclusion > 0.0h && all(moved == float3(0.0))) {
			// Jitter can pick a different leaf through a cutout even when both depths
			// are terrain. For subpixel sway on a fixed camera keep the reprojected
			// history and let the colour box reject changes. Keep normal rejection for
			// moving entities, larger motion and newly exposed non-leaf surfaces.
			if (camStill && leafMoved && !skyThen && motionPx < 1.0) disocclusion = 0.0h;
			// At distance, jitter can switch between terraces even when all four taps
			// land on the same one. Compare the two depths' parallax along this ray:
			// rotation cancels, leaving the previous projection's translation times
			// the difference of reciprocal depths. Above 0.4 px keep normal rejection.
			if (!camStill && !skyNow && !skyThen && min(stored, prev.w) > 96.0) {
				float4 t = p.prevVP[3];
				float2 parallax = (t.xy - prevNdc * t.w) * (1.0 / stored - 1.0 / prev.w) * (0.5 * p.output.xy);
				disocclusion *= half(smoothstep(0.12, 0.4, length(parallax)));
			}
		}
		// (2.0.1c) Temporally resolved 2-layer depth computed here so all depth temporaries die BEFORE Catmull-Rom (no register spill!)
		bool isEdgeNow = !skyNow && (zmin <= 0.0 || zmax > zmin * 1.25);
		float pN = float(pd.b), pF = float(pd.a);
		bool pTwo = pF > pN * 1.22 + 0.5;
		bool sameNear = taaSameLayer(vdNear, pN);
		if (isEdgeNow || pTwo || (reuseDepth && !sameNear)) {
			// With neither edge, only a new layer can get here. Only lock
			// candidates need the comparison against the old far surface.
			freshLayer = !pTwo && !isEdgeNow && !skyNow && !skyThen;
			if (pTwo && !stillPx && !plantPx && !leftPlant && taaHolds && p.edge.z > 0.0 && disocclusion < 0.25h)
				lockLayers = sameNear || taaSameLayer(vdNear, pF);
			float cN = vdNear, cF = vdNear, cCen = vdNear;
			half curW = 1.0h;
			if (isEdgeNow) {
				cF = zmin <= 0.0 ? 65000.0 : clamp(1.0 / dot(invWRow, float4(ndc, zmin, 1.0)), 0.01, 60000.0);
				float2 fg = fract(pin - 0.5);
				float zCen = fg.y >= 0.5 ? (fg.x >= 0.5 ? z4.y : z4.x) : (fg.x >= 0.5 ? z4.z : z4.w);
				float zSplit = zmin <= 0.0 ? 0.0 : sqrt(zmin * zmax);
				bool cenIsNear = zCen > zSplit;
				curW = cenIsNear ? 1.0h : 0.0h;
				cCen = cenIsNear ? cN : cF;
			}
			float outN = cN, outF = cF;
			half outW = curW;
			if (reuseDepth) {
				half pW = pd.g;
				// (2.0.1h) When a falling leaf particle or fast-moving occluder leaves a still pixel so all 4 depth corners
				// agree on one layer (!isEdgeNow), decay the stale 2-layer depth coverage 3.5x faster (~10 frames vs 48)
				// so particles don't leave lingering dark god-ray ghosts behind them; static edges stay at 0.07h.
				half covA = stillPx ? (isEdgeNow ? 0.07h : 0.25h) : 0.30h;
				if (pTwo) {
					bool mN = taaSameLayer(cCen, pN);
					bool mF = !mN && taaSameLayer(cCen, pF);
					if (mN || mF) {
						outW = mix(pW, mN ? 1.0h : 0.0h, covA);
						outN = mN ? mix(pN, cCen, 0.25) : pN;
						outF = mF ? (pF > 60000.0 ? 65000.0 : mix(pF, cCen, 0.25)) : pF;
						if (isEdgeNow) {
							if (taaSameLayer(cN, outN)) outN = mix(outN, cN, 0.25);
							if (taaSameLayer(cF, outF)) outF = cF > 60000.0 ? 65000.0 : mix(outF, cF, 0.25);
						}
					}
				} else if (isEdgeNow) {
					if (sameNear) {
						outN = mix(pN, cN, 0.25); outF = cF; outW = mix(1.0h, curW, covA);
					} else if (taaSameLayer(pN, cF)) {
						outN = cN; outF = cF > 60000.0 ? 65000.0 : mix(pN, cF, 0.25); outW = mix(0.0h, curW, covA);
					}
				} else {
					if (cN < pN) { outN = cN; outF = pN; outW = covA; }
					else { outN = pN; outF = cN; outW = 1.0h - covA; }
				}
			}
			// (2.0.1h) Collapse single-layer coverage across ALL branches (incl. isEdgeNow when pN matched cF with curW=0,
			// and disoccluded edges): without this, outW=0 with outN=near/outF=far made shade_post treat 100%-far edge pixels
			// as near on alternating frames, causing 60 Hz black outlines and dark blotches behind god rays.
			if (outW > 0.985h) { outF = outN; outW = 1.0h; }
			else if (outW < 0.015h) { outN = outF; outW = 1.0h; }
			o.depth = half4(half(vdNear), outW, half(outN), half(outF));
		}
		// (particle mask) where a particle was last frame and is gone now, the depth history restarts from this frame's depth:
		// blended out over ~10 frames, a falling leaf's layer stayed behind it and the god rays, which march to that depth
		// (vl.stableDepth) and composite by it (shade_post), drew dark streaks along its path. Where it is now, the ordinary
		// two-layer update stays: it is what keeps the jittered rim of a hovering leaf from flickering in the haze. Keeping
		// the old layers there instead gave the leaf the depth of what is behind it and a light halo (all seen in game,
		// 2026-12-15).
		if (coverage > 0.0h && coverageNow == 0.0h) o.depth = half4(half(vdNear), 1.0h, half(vdNear), half(vdNear));
		// (2.0.1 opt) skip 5-tap Catmull-Rom on full disocclusion, use exact 1-read on still pixels, and use 1 bilinear tap
		// on flat low-variance gradients (sky, smooth clouds, calm ocean) where bilinear and Catmull-Rom are mathematically equal
		if (disocclusion < 1.0h || p.misc.w >= 0.5) {
			if (stillPx) {
				half4 hc0 = hist.read(hp);
				// (still cycle) Where the depth just resolved has two layers, an edge or a surface that came or went in the last
				// frames (a mob that walked on, a block broken), the pixel goes back to still.y, the age of a moving one: it
				// settles at that pace and gets the whole clip (soft, below), as before.
				persist = hc0.a;
				age = min(persist, o.depth.z != o.depth.w && p.still.x > 0.0 ? half(p.still.y) : half(p.blend.z));
#ifndef TAA_LINEAR_HISTORY
				history = taaTap(hc0.rgb, float(rescale), taaHdr);
#else
				history = taaCompress(min(min(hc0.rgb, half3(16384.0h)) * rescale, half3(60000.0h)));
#endif
			} else if (max3(sigma.x, sigma.y, sigma.z) < max(0.003h, max3(mean.x, mean.y, mean.z) * 0.01h)) {
				half4 hc0 = hist.sample(linear, uvPrev);
				age = hc0.a;
#ifndef TAA_LINEAR_HISTORY
				history = taaTap(hc0.rgb, float(rescale), taaHdr);
#else
				history = taaCompress(min(min(hc0.rgb, half3(16384.0h)) * rescale, half3(60000.0h)));
#endif
			} else {
#ifndef TAA_LINEAR_HISTORY
				history = taaCatmullRom(hist, linear, uvPrev, p.output.xy, p.output.zw, age, float(rescale), taaHdr);
#else
				history = taaCompress(min(taaCatmullRom(hist, linear, uvPrev, p.output.xy, p.output.zw, age) * rescale, half3(60000.0h)));
#endif
			}
		}
	}
	bool starPx = false;
	// (mcopt.shade.taa.waterStars: leafCam.w + 16, set at night only) A star mirrored by water sits at infinity: while
	// the camera walks it stays where the sky is on the screen, not where the surface is. The history reprojected with the
	// surface gave the star's pixel last frame's dark water, and gave the star to the pixel its surface moved to: mirrored stars
	// dimmed and drew a trail. Where this frame's 3x3 holds a point of light on a water top, the history is also read where a
	// point at infinity was (as for the sky) and the one nearer this frame's centre sample is kept.
	// The water is known by its height: a source's top lies 8/9 up its block (the scene's alpha has no code left for it, and
	// RG11B10F has no alpha). The height is that of the nearest depth sample on its own ray: this pixel's ray with a neighbour's
	// depth is off by more than a block at a grazing angle.
	if (taaWaterStars(p.leafCam.w) && valid && !stillPx && (!skyNow || lod)) {
		const half3 LW = half3(0.25h, 0.5h, 0.25h);
		// a point in this frame's 3x3, or a history brighter than all of it: the copy of a star the surface carried along
		half lm = dot(mean, LW), ls = dot(sigma, LW);
		bool point = ls > 0.25h * lm + 0.002h;
		if (point || dot(history, LW) > lm + 1.5h * ls + 0.002h) {
			bool waterTop;
#ifdef TAA_DH_SKY
			if (lod) {
				// The far sea has no depth, only its distance in 7 bits (dh_copy.fs.metal: 1/distance = (code/127)^2 / 16, steps
				// of 2/code: 8 % at 400 blocks). It is known by where that distance puts it: at the sea's level, 63, within
				// what a step and a half of the code moves it (0.5 block from 6 blocks above the sea, 4 from 50). A lake
				// above the sea is not known this way: its stars smear while the camera walks, as all did.
				float4 vl = float4(ndc, zmax, 1.0);
				vl.z += (length((p.invCur * vl).xyz) * float(-centreAlpha) - dot(invWRow, vl)) / invWRow.z;
				float4 top = p.invCur * vl;
				float h = -top.y / top.w;
				waterTop = h > 0.0 && abs(p.leafCam.y - h - 63.0) < h * (1.5 / (127.0 * sqrt(16.0 * float(-centreAlpha)))) + 0.35;
			} else
#endif
			{
				float2 tap = floor(pin - 0.5) + 0.5 + (z4.x == zmax ? float2(0.0, 1.0) : z4.y == zmax ? float2(1.0) : z4.z == zmax ? float2(1.0, 0.0) : float2(0.0));
				float4 top = p.invCur * float4((tap - p.jitter.xy) / p.jitter.zw * p.output.zw * 2.0 - 1.0, zmax, 1.0);
				waterTop = abs(fract(top.y / top.w + p.leafCam.y) - 8.0 / 9.0) < 0.006;
			}
			if (waterTop) {
				// a direction (world w = 0), not the far plane: the game's projection is finite, and its far plane moves with the camera
				float4 ray = float4(ndc, 0.0, 1.0);
				ray.z = -dot(invWRow, ray) / invWRow.z;
				float4 ps = p.prevVP * float4((p.invCur * ray).xyz, 0.0);
				float2 uvS = ps.xy / max(ps.w, 1e-6) * 0.5 + 0.5;
				if (ps.w > 1e-6 && all(uvS > 0.0) && all(uvS < 1.0)) {
#ifndef TAA_LINEAR_HISTORY
					half3 hS = taaTap(hist.sample(linear, uvS).rgb, float(rescale), taaHdr);
#else
					half3 hS = taaCompress(min(min(hist.sample(linear, uvS).rgb, half3(16384.0h)) * rescale, half3(60000.0h)));
#endif
					// a point here: the brighter of the two is the one that has it (a star stays with the sky, a glint of the moon
					// with its ripple), the one at infinity only when brighter by a quarter (a torch's or the moon's glint on the
					// ripple keeps its own history: its age is reset below); no point here: the darker one, without the copy
					bool sky = point ? dot(hS, LW) > dot(history, LW) * 1.25h + 0.001h : dot(hS, LW) < dot(history, LW);
					if (sky) history = hS;
					// kept as a star, it is stored young: next frame the surface carries this pixel's history one step on, to a
					// pixel with no star, and a young history gives way to that pixel's own frame at once (no row of copies)
					starPx = point && sky;
				}
			}
		}
	}
	// (mcopt.shade.taa.plantLeave) a pixel a moving plant just left: its history is the blade, and so is its age, which the plant's
	// own reprojection lets grow long. The holds below (still cycle, edge, lock, flicker hold) kept that copy over the sky in the
	// clip's place: blades left translucent ghosts of themselves where they had been (in game, 2026-12-15, mid waving). Its age
	// drops to plantLeave and the holds are off, as on the blade's edge in the plant2 trial, whose short history left no trail.
	// (not a plant still here that just slowed below plantMinPx: its own history is right)
	if (leftPlant) {
		age = min(age, plantLeave);
		persist = min(persist, age);
	}
	// Rectify: the history may only take colours this frame's neighbourhood could produce (variance box). It is clipped
	// toward the mean along the line between them, which (unlike a per-channel clamp) keeps the history's hue; outside = how
	// far outside the box it was, in box units. A still camera allows a wider box (p.blend.y is set wider by the CPU), which
	// keeps thin detail stable.
	// Small lit tops of LOD steps can disappear for a jitter phase. Give
	// their reprojected history room to survive the alternating samples.
	half3 extent = (lod ? 2.0h : half(p.blend.y + (stillPx || !taaHolds ? 0.0 : p.calm.z * float(calm)))) * sigma + 0.002h;
	half3 v = history - mean;
#ifdef TAA_DH_SKY
	// Viewed edge-on, a sunlit block top can slip between samples for a
	// frame. The neighbourhood then contains only dark sides, collapsing
	// the box. Allow a small residual in compressed colour on established
	// DH interiors. Keep the ordinary response at sky and native edges,
	// after a cut and in fast turns (2 to 6 output pixels per frame).
	half lodAge = saturate((age - 3.0h) * 0.2h);
	half lodHold = 0.0h;
	// Jitter continues at rest. Closing the box at the first still frame
	// would erase thin highlights each time the input raster misses them.
	if (lod && maxAlpha < 0.0h && coverage == 0.0h) {
		lodHold = half(p.still.w * saturate((6.0 - motionPx) * 0.25)) * lodAge;
		// A missed highlight shows up in history even when sigma is zero.
		// Leave low-contrast shade and large colour changes alone.
		half delta = max3(abs(v.x), abs(v.y), abs(v.z));
		half contrast = max(delta, max3(sigma.x, sigma.y, sigma.z));
		lodHold *= smoothstep(0.002h, 0.012h, contrast) * saturate(2.0h - 8.0h * delta);
		extent += 0.018h * lodHold;
	}
#endif
	half3 a = abs(v) / extent;
	half outside = max3(a.x, a.y, a.z);
#ifdef MCOPT_GI
	half creaseResponse = 0.h;
	bool creaseFound = false;
	if (taaGiCreases && stillPx && !skyNow && age >= 2.h &&
	    (outside > 1.h || max3(sigma.x, sigma.y, sigma.z) > max(.035h, .28h * max3(mean.x, mean.y, mean.z))) &&
	    coverage == 0.0h &&
	    ((sameStationaryDepth && taaGiCrease(cur, curDepth, material, opaqueDepth, p, base, pin, z4, current)) ||
	     taaModelEdge(cur, curDepth, material, opaqueDepth, p, base, pin, z4, cells, models, grid, current))) {
		half3 error = abs(history - current) / max(extent, half3(.004h));
		half distance = max3(error.x, error.y, error.z);
		// An arriving blocker or a changed texture can differ strongly from the current
		// pixel even while it falls within the wide colour range of the two adjoining faces.
		half3 radianceError = abs(history - current) / (.025h + .25h * abs(current));
		creaseResponse = .65h * smoothstep(1.25h, 3.h, max3(radianceError.x, radianceError.y, radianceError.z));
		creaseFound = true;
		if (distance < outside) {
			outside = distance;
			mean = current;
			v = history - current;
		}
	}
#endif
	// (still cycle, TaaConfig.stillCycle) A still pixel takes only a share of the clip each frame. One frame's nine samples cover
	// scale^2 of the output pixels they span: where the picture has detail finer than an input pixel (far terraces, leaves), some
	// jitter phases draw nine samples that all miss it, the box closes on them, and a history that was right was thrown away at
	// once and built up again: such pixels blinked once per jitter cycle. Held back (still.x = 1 - sqrt(8 / phases), about
	// 1 - scale, 0 at native), a rejection has to last a few frames, which a real change does and one phase's miss does not. The
	// clip boost below is held back alike: it pulls toward the same nine samples. Only for a pixel with a long history of one
	// surface: the share grows with the age, from still.y (where two depth layers keep it, above) to the age cap.
	half soft = half(p.still.x) * calm * saturate((age - half(p.still.y)) / max(half(p.blend.z - p.still.y), 1.0h));
	// (issue #137) A still edge between two depth layers sees the near and the far layer in turn as the jitter moves: some
	// phases' nine samples miss one of them, the box closes on the other and the edge's history was clipped whole, then built
	// up again: the canopy's lower edge and leaves against the sky sparkled. Hold back a share of that clip too.
	// Only for an edge that has stood for a while: ground just uncovered by something passing in front also has two layers
	// for a few frames, and holding its clip back would leave a trail.
	// A history far outside the box (past where the clip boost starts, misc.y) costs the hold edge.y frames of its age
	// (mcopt.shade.taa.edgeBreak, 0: off), and the age grows back one frame at a time. One jitter phase that misses a layer
	// costs a little and is paid back; swaying grass (no motion vectors) or a leaf moving at the depth of what is behind it is
	// far outside frame after frame, so the hold is gone within a few frames and the clip takes the old colour away (with 0 or
	// 1 both left a visible trail in game; particles are covered by the particle mask instead). The lock below does the same.
	// Never below still.y: the age is also the running average's length, and a young one let the raw frame through (5x the
	// canopy's sparkle, measured).
	bool changeNow = p.edge.y > 0.0 && outside > half(max(p.misc.y, 1.0));
	// A mob that stood still is a two-layer edge too (a skeleton's ribs, a spider's legs): when it moves off, the near layer
	// its history was made of is gone for good, not missed by one jitter phase, and the hold below kept a ghost of it where it
	// had stood for a second (seen in game 2026-12-19: a skeleton knocked back). Where that near surface lay in a mover's box
	// last frame, no edge hold and no lock: the clip is taken at once and the age starts again from still.y.
	bool edgeCand = taaHolds && p.edge.x > 0.0 && stillPx && o.depth.z != o.depth.w && !leftPlant;
	bool lockCand = lockLayers && o.depth.z != o.depth.w;
	bool moverLeft = (edgeCand || lockCand) && hasMovers && histNear > 0.0 && histNear < 60000.0
		&& taaMoverLeft((p.invCur * v4).xyz * iw * (histNear / iw), movers);
	bool edgeHere = edgeCand && !moverLeft;
	half persistE = edgeHere && changeNow ? max(persist - half(p.edge.y), half(p.still.y)) : persist;
	if (edgeHere)
		soft = max(soft, half(p.edge.x) * saturate((persistE - half(p.still.y)) / max(half(p.blend.z - p.still.y), 1.0h)));
	// (issue #137, edge.z > 0, mcopt.shade.taa.lock) The lock, after FSR 2's thin-feature locks (AMD GDC 2022; idea only, our own
	// code), for what the still cycle and the edge above can't reach: a pixel that is not still. A swaying leaf is reprojected
	// with its sway, so it never counts as still, and a gap in a canopy showing the sky sees leaf and sky in turn as the jitter
	// moves, as on a still edge: its history was clipped whole each frame and the floor below took the current frame, and the
	// canopy sparkled whenever the wind blew. A two-layer pixel with a long history (the age survives reprojection and is cut by a
	// real disocclusion) that moves less than edge.w output pixels this frame is locked: it holds back a share of the clip and
	// skips the motion floor. More motion fades the lock out (walking, turning: what moves that much shows no sparkle, and a
	// held history there would smear). Ground just uncovered has a young age and is not locked; something passing in front at
	// another depth is neither of the history's two surfaces (lockLayers), and one at the same depth pays edge.y as above.
	half lock = 0.0h;
	bool lockHere = lockCand && !moverLeft;
	half ageL = lockHere && changeNow ? max(age - half(p.edge.y), min(age, half(p.still.y))) : age;
	if (lockHere) {
		lock = half(p.edge.z) * saturate((ageL - half(p.still.y)) / max(half(p.blend.z - p.still.y), 1.0h))
		     * half(saturate(1.0 - motionPx / max(p.edge.w, 0.05)));
		soft = max(soft, lock);
	}
#ifdef TAA_DH_SKY
	// Only ease small corrections on established LOD history. A large
	// colour change (new silhouette, tile or lighting) still clips at once.
	if (lod) soft = max(soft, 0.6h * lodAge * saturate(3.0h - outside));
#endif
#ifdef MCOPT_GI
	// A crease found above is a change of the surface under the pixel, not one jitter phase's miss: its clip is taken at once.
	if (creaseFound) soft = 0.0h;
#endif
	// No still-cycle softening, edge hold or motion lock on either footprint (#137).
	if (coverage > 0.0h || leftPlant) soft = lock = 0.0h;
	half3 clipped = outside > 1.0h ? mean + v * mix(1.0h / outside, 1.0h, soft) : history;
#ifdef MCOPT_GI
	if (taaGiCreases) clipped = mix(clipped, current, creaseResponse);
#endif
	age *= 1.0h - disocclusion;
	// Blend weight of this frame: running average over the pixel's age, never below the minimum (responsiveness), scaled by
	// the confidence that an input sample actually landed near this output pixel (upscaling: output pixels between input
	// samples rely on the history), raised where the history had to be clipped hard (something changed: anti-ghosting)
	// and where the reactive mask says the input is not reprojectable (particles, animated translucents).
	half weight = max(1.0h / (age + 1.0h), taaHolds ? mix(half(p.blend.x), half(p.still.z), calm) : half(stillPx ? p.still.z : p.blend.x));
	// Distant terraces alternate lit tops and dark sides over a jitter cycle even when
	// the history fits the box. A settled LOD can keep averaging through a
	// strafe now that its translation is known. Keep the normal motion floor,
	// clip boost and reactive mask. Native terrain still needs a still camera.
	if ((stillPx && !skyNow && p.still.x > 0.0) || lod) {
		half farWeight = half(saturate((viewDepth - 64.0) / 64.0)) * saturate((age - 4.0h) * 0.25h);
		weight = mix(weight, min(weight, max(0.04h, 0.5h * weight)), farWeight);
	}
	half alpha = age < 0.5h ? 1.0h : weight * mix(0.35h, 1.0h, wnear);
	// (1.2.7 candidate 7) anti-flicker (Karis 2014, slide 43, as Blender EEVEE does it): a history near the edge of the box (or past
	// it) is where a pixel flips between being clipped and not, frame after frame: lean on the (clipped) history there instead of
	// the current frame. 1 at the box's centre, 0 at its edge, below 0 outside. Applied to the running average and the motion floor;
	// the clip boost below still lets a real change through. Gael 2026-11-06: water reflections and sunlit leaves shimmering.
	half kf = 1.0h;
	if (p.sharpen.z > 0.0) {
		const half3 L = half3(0.25h, 0.5h, 0.25h);
		half eL = max(dot(extent, L), 0.002h);
		half d = (eL - abs(dot(history - mean, L))) / eL;
		kf = mix(1.0h, saturate(4.0h * d + 0.1h), half(p.sharpen.z));
	}
	half hold = 1.0h;
	// (candidate 7) flicker hold (Photon MIT 26c2906e c4_taa_exposure get_flicker_reduction, adapted; Photon Shaders by Benjamin
	// Stott ("sixthsurge"), MIT License): an unclipped history well inside a wide box (a noisy, flickering neighbourhood: rippled
	// reflections, leaves) is kept rather than replaced; only the running average, not the motion floor or the clip boost.
	// The local hold stays whole through a sub-pixel drift (a crouch's eye easing, the last frames of a stop: the calm factor
	// fell to half at a quarter pixel and the petals blinked for seconds) and fades out by ground.z px a frame, where a held
	// history would smear. Leave the global setting intact.
	float strength = p.input.z;
	if (taaHolds && p.ground.x > 0.0 && taaGroundCode(la) && coverage == 0.0h) {
		float g = stillPx ? 1.0 : saturate((p.ground.z - motionPx) / max(p.ground.z - p.ground.y, 1e-3));
		strength = max(strength, p.ground.x * g);
	}
	if (strength > 0.0 && outside <= 1.0h && !plantPx && !leftPlant) {
		half3 dc = max(extent - abs(history - mean), 0.0h);
		hold = 1.0h - half(strength) * saturate(length(dc) * half(p.input.w));
	}
	alpha *= kf * hold;
	// (candidate 7) misc.y: where the boost starts. From 1 (the box's edge) it fired on every pixel that oscillates around the edge,
	// i.e. on the flicker itself; from 3 only on a real change (anti-ghosting).
	alpha = max(alpha, saturate((outside - half(max(p.misc.y, 1.0))) * 0.25h) * 0.5h * (1.0h - soft));
	// Motion: every frame in motion resamples the history at a new sub-pixel offset. Catmull-Rom at a half-pixel offset
	// passes a 2.5 px period at 0.45, and fed back with a weight of 0.07 that leaves 0.12 of it: pixel-art detail melts
	// while strafing even though the reprojection is exact (taaDebug 4). A floor on the current frame's weight as soon as
	// the pixel moves (full at 0.5 px/frame) keeps it (0.2: 0.31 of a 2.5 px period, 0.9 of a 3 px one), trading a little
	// stability in motion, where shimmer is far less visible than smear.
	half floorW = 0.0h;
	if (!stillPx) {
		floorW = half(saturate(motionPx * 2.0));
		if (taaHolds) floorW = floorW * (1.0h - lock) * (1.0h - calm);
		if (p.sharpen.w > 0.0) {
			float2 px = 1.0 - abs(2.0 * fract(uvPrev * p.output.xy) - 1.0);
			floorW *= half(mix(1.0, 1.0 - sqrt(px.x * px.y), p.sharpen.w));
		}
	}
#ifdef TAA_DH_SKY
	// A step crossing the pixel on the next bob would otherwise bring
	// the entire bright stripe back at the normal motion floor.
	floorW *= 1.0h - 0.76h * lodHold;
#endif
	alpha = max(alpha, half(p.sharpen.y) * floorW * kf);
#ifdef TAA_DH_SKY
	// #82 fallback for rays without DH depth (bridge, RG11B10F, far fade).
	// The estimated shift would throw away correctly aligned LOD history.
	if (skyNow && !lod && !stillPx && valid) {
		float3 dirNow = normalize((p.invCur * v4).xyz);
		float4 pr = p.prevVP * float4(dirNow * TAA_DH_SKY, 1.0);
		if (pr.w > 1e-4) {
			float2 shift = (pr.xy / pr.w * 0.5 + 0.5 - uvPrev) * p.output.xy;
			alpha = max(alpha, half(saturate(length(shift))));
		}
	}
#endif
	// The particle's own colour replaces the history (0.85) where it arrives or leaves. Where it covers the pixel in both frames
	// (a slow or hovering leaf), misc.z - 0.85 (mcopt.shade.taa.particleStill) of that is taken back: the full current frame
	// showed the leaf's jittered rim raw and it flickered in the haze.
	if (coverage > 0.0h) alpha = max(alpha, 0.85h * max(coverage - half(saturate(p.misc.z - 0.85)) * coverageBoth, 0.0h));
	half3 resolved = mix(clipped, current, saturate(alpha));
	float3 rgb = taaExpand(float3(resolved));
	half newAge = min(age + 1.0h, half(p.blend.z));
	if (taaHolds && p.edge.x > 0.0 && stillPx) newAge = freshLayer ? 1.0h : min(max(persist, age) + 1.0h, half(p.blend.z));
	if (edgeHere && changeNow) newAge = min(newAge, persistE);
	if (lockHere && changeNow) newAge = min(newAge, ageL);
	if (moverLeft) newAge = min(newAge, half(p.still.y));
	if (plantPx) newAge = min(newAge, floor(plantCap));
	if (leftPlant) newAge = min(newAge, plantLeave + 1.0h);
	if (coverage > 0.0h) newAge = min(newAge, half(p.still.y)); // both holds must build up again on the uncovered ground (never older)
	if (starPx) newAge = 0.0h;
	o.color = half4(half3(max(rgb, 0.0)), newAge);
	// (plantLeave) a moving plant marks its history depth (g as -1 - g; dof, vl and the final pass undo it):
	// the pixel it leaves next frame knows its history was the blade
	if (plantPx && plantLeave > 0.0h) o.depth.g = -1.0h - o.depth.g;
	// (FT2.8, audit idx 72) the fallback in the history's own (linear) encoding, not the range-compressed current
	// (1.1.1) tested by bits (fast math may drop isfinite), and black if the current frame is bad too (clamp may pass a NaN)
	// (1.2.4, issue #8) rgb tested too: max(NaN, 0) is 0 where NaN is kept (Precise math, IEEE), which stored a black pixel
	if (taaBad(o.color) || taaBad(rgb)) {
		o.color = half4(half3(clamp(taaExpand(float3(current)), 0.0, 60000.0)), 1.0h);
		if (taaBad(o.color)) o.color = half4(0.0h, 0.0h, 0.0h, 1.0h);
	}
	int view = int(p.misc.w);
	if (view == 5) debug = half3(saturate(abs(moved) * 4.0));                                                         // M3 movers: per-object motion
	else if (view == 1) debug = half3(mix(float3(1.0, 0.1, 0.0), float3(0.1, 1.0, 0.2), saturate(float(newAge) / p.blend.z)));   // history age
	else if (view == 2) debug = half3(saturate(float(outside) - 1.0), float(disocclusion), valid ? 0.0 : 1.0);           // rejection
	else if (view == 3) debug = half3(taaExpand(float3(current)));                                                       // no history
	else if (view == 4) debug = half3(taaExpand(float3(mix(history, current, 0.5h))));                                   // reprojection check: unclipped history over current (doubled edges = misaligned)
	else debug = o.color.rgb;
	return o;
}

fragment TaaOut taau_fs(TaaVOut in [[stage_in]], constant TaaParams &p [[buffer(0)]], constant float4 &exposure [[buffer(1)]],
                        texture2d<half> prevReactive [[texture(7)]], constant float4 &prevRaster [[buffer(6)]],
                        constant TaaMovers &movers [[buffer(2)]],
                        texture2d<half> cur [[texture(0)]], depth2d<float> curDepth [[texture(1)]],
                        texture2d<half> hist [[texture(2)]], texture2d<half> histDepth [[texture(3)]],
#ifdef MCOPT_GI
                        texture2d<half> reactive [[texture(4)]],
                        texture2d<half, access::read> material [[texture(5), function_constant(taaGiCreases)]],
                        texture2d<float, access::read> opaqueDepth [[texture(6), function_constant(taaGiCreases)]],
                        device const uint *cells [[buffer(3), function_constant(taaGiCreases)]],
                        device const uint *models [[buffer(4), function_constant(taaGiCreases)]],
                        constant float4 &grid [[buffer(5), function_constant(taaGiCreases)]])
#else
                        texture2d<half> reactive [[texture(4)]])
#endif
{
	half3 debug;
#ifdef MCOPT_GI
	return taauResolve(in.position.xy, p, exposure, movers, cur, prevReactive, prevRaster, curDepth, hist, histDepth, reactive, material, opaqueDepth, cells, models, grid, debug);
#else
	return taauResolve(in.position.xy, p, exposure, movers, cur, prevReactive, prevRaster, curDepth, hist, histDepth, reactive, debug);
#endif
}

// mcopt.shade.taaDebug: the same resolve, plus the debug view straight into the destination (no output pass).
struct TaaDebugOut {
	half4 color [[color(0)]];
	half4 depth [[color(1)]];
	half4 view [[color(2)]];
};

fragment TaaDebugOut taau_debug_fs(TaaVOut in [[stage_in]], constant TaaParams &p [[buffer(0)]], constant float4 &exposure [[buffer(1)]],
                                   texture2d<half> prevReactive [[texture(7)]], constant float4 &prevRaster [[buffer(6)]],
                                   constant TaaMovers &movers [[buffer(2)]],
                                   texture2d<half> cur [[texture(0)]], depth2d<float> curDepth [[texture(1)]],
                                   texture2d<half> hist [[texture(2)]], texture2d<half> histDepth [[texture(3)]],
#ifdef MCOPT_GI
                                   texture2d<half> reactive [[texture(4)]],
                        texture2d<half, access::read> material [[texture(5), function_constant(taaGiCreases)]],
                        texture2d<float, access::read> opaqueDepth [[texture(6), function_constant(taaGiCreases)]],
                        device const uint *cells [[buffer(3), function_constant(taaGiCreases)]],
                        device const uint *models [[buffer(4), function_constant(taaGiCreases)]],
                        constant float4 &grid [[buffer(5), function_constant(taaGiCreases)]])
#else
                                   texture2d<half> reactive [[texture(4)]])
#endif
{
	half3 debug;
#ifdef MCOPT_GI
	TaaOut r = taauResolve(in.position.xy, p, exposure, movers, cur, prevReactive, prevRaster, curDepth, hist, histDepth, reactive, material, opaqueDepth, cells, models, grid, debug);
#else
	TaaOut r = taauResolve(in.position.xy, p, exposure, movers, cur, prevReactive, prevRaster, curDepth, hist, histDepth, reactive, debug);
#endif
	TaaDebugOut o;
	o.color = r.color;
	o.depth = r.depth;
	o.view = half4(debug, 1.0h);
	return o;
}

// The resolved image -> the game's main target, with a contrast-limited sharpen (original): an unsharp mask from the
// 4-neighbour cross, weaker where the local contrast is already high, and clamped to the neighbourhood's range so it never
// overshoots into halos. Restores the crispness of pixel-art textures the temporal resolve softens.
fragment half4 taa_output_fs(TaaVOut in [[stage_in]], constant TaaParams &p [[buffer(0)]], texture2d<half> resolved [[texture(0)]])
{
	int2 c = int2(in.position.xy);
	int2 last = int2(p.output.xy) - 1;
	half3 m = resolved.read(uint2(c)).rgb;
	half amount = half(p.sharpen.x);
	if (amount <= 0.0h) return half4(m, 1.0h);
	half3 n = resolved.read(uint2(clamp(c + int2(0, 1), int2(0), last))).rgb;
	half3 s = resolved.read(uint2(clamp(c - int2(0, 1), int2(0), last))).rgb;
	half3 e = resolved.read(uint2(clamp(c + int2(1, 0), int2(0), last))).rgb;
	half3 w = resolved.read(uint2(clamp(c - int2(1, 0), int2(0), last))).rgb;
	half3 lo = min(m, min(min(n, s), min(e, w)));
	half3 hi = max(m, max(max(n, s), max(e, w)));
	half range = dot(hi - lo, half3(0.2126h, 0.7152h, 0.0722h)) / max(dot(hi, half3(0.2126h, 0.7152h, 0.0722h)), 0.05h);
	half k = amount * 2.0h * (1.0h - smoothstep(0.15h, 0.9h, range));
	half3 o = clamp(m + (m - (n + s + e + w) * 0.25h) * k, lo, hi);
	return half4(o, 1.0h);
}
