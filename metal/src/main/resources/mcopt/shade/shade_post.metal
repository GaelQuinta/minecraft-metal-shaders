// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// M2 post passes (compiled once by mcshade.m after shade_look + shade_common + shade_m2; driven by
// mcopt.metal.shade.ShadePost). All full-screen work is fragment passes into compressible render targets (apple-gpu §0.2).
//   shade_fs_vs              full-screen triangle (uv = (pixel + 0.5) / size, GL row order: no flip)
//   shade_end_sky            HDR background when the game skips the End sky pass (dragon fight)
//   shade_bloom_down0        HDR scene -> bloom level 0 (half size): 13-tap downsample with a Karis average (no fireflies)
//   shade_bloom_down         level i -> i + 1: 13-tap downsample (Jimenez 2014, "Next generation post processing in CoD:AW")
//   shade_bloom_up           U_i = w_i L_i + tent(U_i+1): the octave spectrum accumulated from the smallest level up
//   shade_final              bloom (energy-conserving lerp) + fog glow, Purkinje, vignette, vibrance, Shade Filmic, dither -> RGBA8 sRGB
//   shade_bridge_encode      HDR -> RGBA8 display values (what a mod drawing display-referred colours, e.g. Distant Horizons, sees)
//   shade_bridge_decode      RGBA8 -> HDR where that mod changed a pixel (programmable blending reads the HDR value)
//   shade_histogram          compute: log-luminance histogram of bloom level 2 into ShadeGpu
//   shade_exposure           compute (1 thread): metered exposure, bounded around the reference, adapted -> ShadeGpu.exposure
//   shade_milkyway_bake      the Milky Way texture (once); shade_milkyway_bake_<dust>_<hues>: with fine dust and more colours
//                            (mcopt.shade.milkyWayDust, mcopt.shade.milkyWayHues), baked the first time each is asked for
// The bloom composite follows the idea of SE Natural Bloom & Dirty Lens (c) 2019 sonicether, MIT License: a lerp toward
// the blurred image instead of an additive threshold, with octave weights i^s and a fog-weighted extra; the code is ours.

struct ShadeFsOut { float4 position [[position]]; float2 uv; };

vertex ShadeFsOut shade_fs_vs(uint vid [[vertex_id]]) {
	ShadeFsOut o;
	float2 p = float2(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0);
	o.position = float4(p, 0.0, 1.0);
	o.uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5); // Metal texture coordinates of the target pixel (same orientation as the source)
	return o;
}

constexpr sampler shadeLinearClamp(filter::linear, address::clamp_to_edge);

// ShadeRender.pass covers the allocation. Only the live rectangle participates in this frame's jittered raster.
// The post library is built without MCOPT_HDR, so pre-expose exactly as end_sky.fs does in its HDR variant.
fragment float4 shade_end_sky(ShadeFsOut in [[stage_in]], constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &L [[buffer(17)]],
                              constant ShadeGpu &g [[buffer(18)]], constant ShadeResources &sr [[buffer(19)]]) {
	if (any(in.position.xy >= f.screen.xy)) return float4(0.0);
	float2 uv = in.position.xy * f.screen.zw;
	float3 dir = normalize(shadeViewRay(uv * 2.0 - 1.0, f.invViewProj));
	float pixelAngle = 2.0 * atan(1.0 / max(abs(f.proj[1][1]), 1e-3)) * f.screen.w;
	float3 sky = shadeEndSky(dir, f, L, sr.milkyWay, sr.endNoise3d, pixelAngle, in.position.xy);
	return float4(min(max(sky, 0.0) * g.exposure.x, 60000.0), 1.0);
}

// (mcopt.shade.endVoid) The End void's medium at half the world render size (ShadeEndVoid, before the world pass): rgb the
// in-scatter, a the transmittance of the sky behind it. The sky passes then sample it with one bilinear tap; the march is
// low frequency, so half resolution buys 4x fewer stepped pixels.
fragment half4 shade_end_void_volume(ShadeFsOut in [[stage_in]], constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &L [[buffer(17)]],
                                     constant ShadeResources &sr [[buffer(19)]]) {
	if (!shadeDimsLit(f) || f.flags.x != SHADE_DIM_END || L.endFx.z <= 0.0 || L.endFx.y <= 0.0) return half4(0.0h, 0.0h, 0.0h, 1.0h);
	float3 dir = normalize(shadeViewRay(in.uv * 2.0 - 1.0, f.invViewProj));
	float4 v = shadeEndVoidVolume(dir, f, L, sr.milkyWay, sr.endNoise3d, f.screen.xy * in.uv);
	return half4(half3(v.rgb), half(v.a));
}

// (mcopt.shade.endStorm) Separable 7-tap Gaussian blur (binomial 1 6 15 20 15 6 1 / 64), run H then V on the half-res End
// void buffer: the 16-step jittered march needs a denoise before compositing, otherwise its interleaved-gradient offsets
// show as a diagonal pixel grid. The final composite only uses the buffer over sky pixels (d <= 0) and samples it with a
// linear filter, so no depth test is needed here.
fragment half4 shade_end_void_blur(ShadeFsOut in [[stage_in]], texture2d<half> src [[texture(0)]], constant float4 &p [[buffer(0)]]) {
	float2 d = p.xy;
	half4 c = src.sample(shadeLinearClamp, in.uv) * 0.3125h;
	c += (src.sample(shadeLinearClamp, in.uv + d) + src.sample(shadeLinearClamp, in.uv - d)) * 0.234375h;
	c += (src.sample(shadeLinearClamp, in.uv + d * 2.0) + src.sample(shadeLinearClamp, in.uv - d * 2.0)) * 0.09375h;
	c += (src.sample(shadeLinearClamp, in.uv + d * 3.0) + src.sample(shadeLinearClamp, in.uv - d * 3.0)) * 0.015625h;
	return c;
}

// 13 taps: a 4x4 box from 4 bilinear taps in the middle, and 4 overlapping 2x2 boxes at the corners and edges.
static inline half3 shadeDown13(texture2d<half> src, float2 uv, float2 texel, bool karis) {
	half3 a = src.sample(shadeLinearClamp, uv + texel * float2(-2, -2)).rgb;
	half3 b = src.sample(shadeLinearClamp, uv + texel * float2(0, -2)).rgb;
	half3 c = src.sample(shadeLinearClamp, uv + texel * float2(2, -2)).rgb;
	half3 d = src.sample(shadeLinearClamp, uv + texel * float2(-2, 0)).rgb;
	half3 e = src.sample(shadeLinearClamp, uv).rgb;
	half3 f = src.sample(shadeLinearClamp, uv + texel * float2(2, 0)).rgb;
	half3 g = src.sample(shadeLinearClamp, uv + texel * float2(-2, 2)).rgb;
	half3 h = src.sample(shadeLinearClamp, uv + texel * float2(0, 2)).rgb;
	half3 i = src.sample(shadeLinearClamp, uv + texel * float2(2, 2)).rgb;
	half3 j = src.sample(shadeLinearClamp, uv + texel * float2(-1, -1)).rgb;
	half3 k = src.sample(shadeLinearClamp, uv + texel * float2(1, -1)).rgb;
	half3 l = src.sample(shadeLinearClamp, uv + texel * float2(-1, 1)).rgb;
	half3 m = src.sample(shadeLinearClamp, uv + texel * float2(1, 1)).rgb;
	half3 g0 = (j + k + l + m) * 0.25h, g1 = (a + b + d + e) * 0.25h, g2 = (b + c + e + f) * 0.25h, g3 = (d + e + g + h) * 0.25h, g4 = (e + f + h + i) * 0.25h;
	if (!karis) return g0 * 0.5h + (g1 + g2 + g3 + g4) * 0.125h;
	half w0 = 1.0h / (1.0h + shadeLumaH(g0)), w1 = 1.0h / (1.0h + shadeLumaH(g1)), w2 = 1.0h / (1.0h + shadeLumaH(g2)),
	     w3 = 1.0h / (1.0h + shadeLumaH(g3)), w4 = 1.0h / (1.0h + shadeLumaH(g4));
	w0 *= 0.5h; w1 *= 0.125h; w2 *= 0.125h; w3 *= 0.125h; w4 *= 0.125h;
	return (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / (w0 + w1 + w2 + w3 + w4);
}

// The first level reads the full-resolution scene: 4 bilinear taps (a 4x4 texel box), each Karis-weighted 1 / (1 + luma) so
// a few very bright texels (the sun, specular sparkles) can't flicker the whole bloom; the 13-tap filter takes over below.
// p.xy: the part of src's uv range that holds the image (TAAU: the live sub-rect of the internal-resolution HDR world,
// whose stale border must not bleed in; 1, 1 otherwise). Level 0 itself is half the output size.
fragment half4 shade_bloom_down0(ShadeFsOut in [[stage_in]], texture2d<half> src [[texture(0)]], constant float4 &p [[buffer(0)]],
                                  device ShadeGpu &gw [[buffer(18)]]) {
	float2 texel = 1.0 / float2(src.get_width(), src.get_height());
	float2 uv = in.uv * p.xy, lo = texel, hi = p.xy - texel;
	half3 a = min(src.sample(shadeLinearClamp, clamp(uv + texel * float2(-1, -1), lo, hi)).rgb, half3(30000.0h));
	half3 b = min(src.sample(shadeLinearClamp, clamp(uv + texel * float2(1, -1), lo, hi)).rgb, half3(30000.0h));
	half3 c = min(src.sample(shadeLinearClamp, clamp(uv + texel * float2(-1, 1), lo, hi)).rgb, half3(30000.0h));
	half3 d = min(src.sample(shadeLinearClamp, clamp(uv + texel * float2(1, 1), lo, hi)).rgb, half3(30000.0h));
	half wa = 1.0h / (1.0h + shadeLumaH(a)), wb = 1.0h / (1.0h + shadeLumaH(b)), wc = 1.0h / (1.0h + shadeLumaH(c)), wd = 1.0h / (1.0h + shadeLumaH(d));
	// M3.3 (mcopt.shade.xdrSkip): does any pixel come near the XDR knee this frame (p.z: the threshold, 0 = not asked)? One
	// atomic per SIMD group that sees one; ShadeXdr reads ShadeGpu.xdrHot a frame or two later and keeps the XDR path on.
	if (p.z > 0.0) {
		float m = float(max(max(shadeLumaH(a), shadeLumaH(b)), max(shadeLumaH(c), shadeLumaH(d))));
		// (audit idx 44: read before writing, so once one group set the flag the others don't queue a same-word RMW in L2)
		if (simd_any(m > p.z) && simd_is_first()
		    && atomic_load_explicit((device atomic_uint *) &gw.xdrHot, memory_order_relaxed) == 0u)
			atomic_fetch_or_explicit((device atomic_uint *) &gw.xdrHot, 1u, memory_order_relaxed);
	}
	return half4((a * wa + b * wb + c * wc + d * wd) / (wa + wb + wc + wd), 1.0h);
}

fragment half4 shade_bloom_down(ShadeFsOut in [[stage_in]], texture2d<half> src [[texture(0)]]) {
	float2 texel = 1.0 / float2(src.get_width(), src.get_height());
	return half4(shadeDown13(src, in.uv, texel, false), 1.0h);
}

// x: weight of this level, y: weight of the coarser accumulation (1, or 0 for the coarsest level), z this octave's index
// (1 = the first up pass: the outer octaves are the wider ones), w the magic bloom's strength (the Fantasy style's
// chromatic dispersion: 0 = off, and the bloom is then exactly as released)
struct ShadeBloomUp { float4 w; };

// (fantasy) The halo's colour slid toward the magic hue: the outer octaves' glow moves from the highlight's own warm
// colour toward the style's violet (the rim's hue), the core keeps the source's colour. A per-channel GAIN, so it shifts the
// hue and not the exposure, and the luminance is kept: only the hue may move.
static inline float3 shadeBloomMagicTint(float3 c, float t) {
	if (t <= 0.0) return c;
	const float3 magic = float3(0.66, 0.38, 1.30); // violet: less green, more blue
	float3 g = mix(float3(1.0), magic, saturate(t));
	float3 tint = c * g;
	float l0 = max(dot(c, float3(0.2126, 0.7152, 0.0722)), 1e-5);
	float l1 = max(dot(tint, float3(0.2126, 0.7152, 0.0722)), 1e-5);
	return max(tint * (l0 / l1), float3(0.0));
}

fragment half4 shade_bloom_up(ShadeFsOut in [[stage_in]], texture2d<half> level [[texture(0)]], texture2d<half> coarser [[texture(1)]],
                              constant ShadeBloomUp &p [[buffer(0)]]) {
	float magic = p.w.w;   // the magic bloom's strength (0 = off: the other styles' exact image)
	float lv = p.w.z;      // this octave's index (1 = the first up pass)
	half3 l;
	if (magic > 0.0) {
		// (fantasy) The radial direction from the frame's centre: the direction the channels split along, so the fringe reads
		// as a rainbow ring around a highlight rather than a smear.
		float2 rc = in.uv - float2(0.5);
		float rl = length(rc);
		float2 rd = rl > 1e-5 ? rc / rl : float2(0.0);
		// (fantasy) The dispersion: this octave's own contribution read once per channel, each at its own radial offset (red
		// pulled in, blue pushed out), and the offset grows with the octave: the wide halos split more than the tight ones.
		// The channels are misregistered against each other, so a halo fringes into a rainbow.
		float d = magic * lv * 0.0013;
		float3 rgb;
		rgb.r = level.sample(shadeLinearClamp, in.uv - rd * d).r;
		rgb.g = level.sample(shadeLinearClamp, in.uv).g;
		rgb.b = level.sample(shadeLinearClamp, in.uv + rd * d).b;
		l = half3(rgb);
		// (fantasy) and the octave's own hue slides toward the magic violet: the outer glows turn violet, the core keeps its warmth
		l = half3(shadeBloomMagicTint(float3(l), magic * lv * 0.15));
	} else {
		l = level.sample(shadeLinearClamp, in.uv).rgb;
	}
	float2 t = 1.0 / float2(coarser.get_width(), coarser.get_height());
	// (2.0.1 opt) variance-matched 4-tap bilinear tent (sigma^2 = 0.5 texel^2, matching the 3x3 tent with 55% fewer taps);
	// each tap weighted by 0.25h before sum and combined in FP32 capped at 60000 so sun cores never overflow half/RG11B10F (issue #8)
	float2 o = t * 0.70710678;
	half3 u;
	if (magic > 0.0) {
		// (fantasy) The starburst: the four taps along the AXES, not the square's corners: a plus-shaped kernel grows streaks
		// out of a highlight instead of a round blob, and the arms grow with the octave (the widest halo has the longest
		// streaks). The same circumradius as the square's, so the bloom's energy barely moves.
		float arm = 0.70710678 + 0.45 * magic * lv;
		u = coarser.sample(shadeLinearClamp, in.uv + float2(o.x * arm, 0.0)).rgb * 0.25h
		  + coarser.sample(shadeLinearClamp, in.uv - float2(o.x * arm, 0.0)).rgb * 0.25h
		  + coarser.sample(shadeLinearClamp, in.uv + float2(0.0, o.y * arm)).rgb * 0.25h
		  + coarser.sample(shadeLinearClamp, in.uv - float2(0.0, o.y * arm)).rgb * 0.25h;
	} else {
		u = coarser.sample(shadeLinearClamp, in.uv + o).rgb * 0.25h
		  + coarser.sample(shadeLinearClamp, in.uv - o).rgb * 0.25h
		  + coarser.sample(shadeLinearClamp, in.uv + float2(o.x, -o.y)).rgb * 0.25h
		  + coarser.sample(shadeLinearClamp, in.uv + float2(-o.x, o.y)).rgb * 0.25h;
	}
	return half4(half3(min(float3(l) * p.w.x + float3(u) * p.w.y, 60000.0)), 1.0h);
}

// p: x 1 / (sum of the bloom weights), y bloom on (0/1), z frame index, w debug view; q: x weight of bloom level 0, y the
// volumetric light's upsample mode and z its depth tolerance scale (2026-10-09 look development: shadeVlUpsample);
// v: x volumetric light folded in (0/1, ShadePost.setVolumetric), y its max march distance (blocks), zw the live part of the
// VL textures (uv scale);
// r: xy the live render size in depth (TAAU dynamic resolution: the sub-rect of the fixed-size world depth this frame drew;
// output uv maps into it), z sharpen strength (TAAU: scene is the resolved history, sharpened here; 0 off), w bits (an exact
// small float): 1 = Distant Horizons drew this frame (M3: the Nether fog leaves the pixels where depth is empty); 2 (TAAU,
// M2.2; 0 = M2.1) depth and the volumetric light read where this frame's jittered raster shows the pixel's scene point;
// x (M3 XDR, shade_final_xdr): x on, y highlight peak (x SDR white), z knee (exposed scene luminance), w octaves to the peak;
// Full-scene mode uses x = (2, peak, curve b, curve beta), a.w = scene brightness.
// a (godrays v3): x > 0 the volumetric light's air mode (vl.metal: the shadows take the haze's sunlit glow out of the air, so its
// light is negative on surfaces too): the floor of a surface's light it may leave (share; the sky keeps 0.55), y (FT2.7) its edge
// fix bits (audit idx 47: 1 read at the haze edge's keys, 2 the fallbacks' negative part uncapped), zw 0
// l (#170, all 0 = off, as released): x 1 when the lens effects drew this frame (ShadeResources.lensFlare, drawn by
// shade_flare_pass from the lights shade_flare_vis put in ShadeGpu, the strengths already in), y the chromatic aberration's
// offset at the corners (uv; mcopt.shade.chromaticAberration), zw 0
#ifdef SHADE_HAND_DEPTH
// (mcopt.shade.handInScene: ShadePost builds these final passes only while the first-person hand is drawn into the HDR
// scene) h: x the hand pass's depth clear value, y the distance in blocks the haze and the volumetric light see at the hand's
// pixels, which the hand pass's own depth (texture 7) marks
struct ShadeFinalParams { float4 p; float4 q; float4 v; float4 r; float4 x; float4 a; float4 l; float4 h; };
#define SHADE_HAND_PARAM , depth2d<float> handDepth
#define SHADE_HAND_BIND , depth2d<float> handDepth [[texture(7)]]
#define SHADE_HAND_ARG , handDepth
#else
struct ShadeFinalParams { float4 p; float4 q; float4 v; float4 r; float4 x; float4 a; float4 l; };
#define SHADE_HAND_PARAM
#define SHADE_HAND_BIND
#define SHADE_HAND_ARG
#endif

// (#170) The lens effects, three looks on three keys drawn by one pass (shade_flare_pass): the ghosts (mcopt.shade.lensGhosts),
// the sun's (and, dimmer, the moon's) reflections in a row on the line from the light through the screen's centre, as a
// camera's lens elements reflect it; the optical ring (mcopt.shade.lensRing), one large faint ring among them; the sun glare
// (mcopt.shade.sunGlare), the light spreading around the sun as in a photo, in two styles (mcopt.shade.sunGlare.style):
// Natural, broad soft lobes, and Diffraction, a diaphragm's thin rays.
// All are shares of the light's brightness at its disc, measured once a frame by shade_flare_vis (a sun behind a hill, a
// cloud or under water is not bright there, and they fade with it), tinted partly by the light's own colour. Original.
// Composed in linear HDR after the bloom, before the grade and the tonemap (shadeFinalScene).
//
// Each ghost has its own optics, in three families (a photo's ghosts are neither all solid discs nor all soft blurs):
// filled (a soft body, continuous falloff), hollow (an almost clear inside, light gathered at a soft rim) and hybrid (a weak
// body, a slightly stronger rim). Tables:
// A: position on the line (1 = the light, 0 = the centre), radius (screen heights), weight, where a hard-edged disc's soft
//    edge starts (share of the radius);
// B: rim (a soft brighter edge), hexagon (0 round .. 1 a six-bladed aperture, softened), blur (0 the soft-edged disc .. 1 a
//    bell with no edge at all: (1 - d^2)^2), dip (0 an even body .. 1 a clear middle, light rising toward the edge).
// The weights keep the brightness per area close (a small ghost with a large weight is a near-opaque dot that draws the eye
// before the sun does), and the larger a ghost the fainter (the first design's weight for the small ones, 0.8 for the
// medium, 0.6 for the large, the ring 0.4: at the first design's strength the large ghost and the ring led the picture).
// These are twice the weights first tuned: played in game, 200 % of both was the look wanted, so it is now 100 %.
constant float4 SHADE_FLARE_A[6] = {float4(0.45, 0.035, 0.05, 0.3), float4(-0.25, 0.06, 0.04, 0.55), float4(-0.6, 0.025, 0.02, 0.4),
                                    float4(-0.95, 0.12, 0.027, 0.75), float4(-1.35, 0.05, 0.036, 0.5), float4(1.6, 0.15, 0.021, 0.8)};
constant float4 SHADE_FLARE_B[6] = {float4(0.0, 0.0, 0.7, 0.0),   // filled: warm, small, diffuse, near the light
                                    float4(0.25, 0.0, 0.2, 0.55), // hybrid: weak body, soft rim
                                    float4(0.0, 0.0, 0.5, 0.0),   // filled: small, faint
                                    float4(0.5, 0.0, 0.0, 0.92),  // hollow: clear inside, a faint rim
                                    float4(0.2, 1.0, 0.3, 0.35),  // hybrid, hexagonal (the diaphragm's shape)
                                    float4(0.45, 0.0, 0.0, 0.85)};// hollow, large, beyond the light
// each ghost's own colour (the coatings'): kept more than the light's (35 %), so a sunset's flare is warm without the ghosts
// all turning the same orange
constant float3 SHADE_FLARE_TINT[6] = {float3(1.0, 0.78, 0.45), float3(0.5, 0.95, 0.75), float3(1.0, 0.95, 0.45), float3(0.6, 0.85, 1.0),
                                       float3(1.0, 0.6, 0.75), float3(0.75, 0.65, 1.0)};
// a colour of the light's (luminance 1) mixed into a tint, the tint's brightness kept: colour, not energy
static float3 shadeFlareTint(float3 tint, float3 col, float share) {
	float3 tc = tint * mix(float3(1.0), col, share);
	return tc * (shadeLuma(tint) / max(shadeLuma(tc), 1e-3));
}
// The ghosts and the ring of a light at uv s, each times its strength (0 = not evaluated). col: the light's colour, luminance 1
// (shade_flare_vis).
static float3 shadeFlareFrom(float2 uv, float2 s, float aspect, float3 col, float ghosts, float ring) {
	float2 a = float2(aspect, 1.0), c = float2(0.5);
	float3 sum = float3(0.0);
	// all the ghosts lie on the line through the light and the centre: a pixel farther from it than the largest ghost's
	// reach (0.16 x 1.16, its rim and a hexagon's corners) skips them all (most of the screen)
	float2 ld = (s - c) * a, pc = (uv - c) * a;
	float ll = dot(ld, ld);
	float2 perp = ll > 1e-8 ? pc - ld * (dot(pc, ld) / ll) : pc;
	// a light near the centre stacks every ghost on the crosshair: they fade to 18 % there, whole again 0.15 away
	float centre = mix(0.18, 1.0, smoothstep(0.0, 0.15, sqrt(ll)));
	const float cInf = 0.35;
	if (ghosts > 0.0 && dot(perp, perp) < 0.035) {
		for (int k = 0; k < 6; k++) {
			float4 A = SHADE_FLARE_A[k];
			float4 B = SHADE_FLARE_B[k];
			float2 q = (uv - (c + (s - c) * A.x)) * a;
			float r2 = dot(q, q), rr = A.y * A.y;
			if (r2 >= 1.35 * rr) continue;
			float d = sqrt(r2) / A.y;
			if (B.y > 0.0) {
				// a hexagon's distance (its apothem at 0.93 of the radius: about a circle's area), blended in
				float3 h = abs(float3(q.x, dot(q, float2(0.5, 0.8660254)), dot(q, float2(-0.5, 0.8660254))));
				d = mix(d, max(h.x, max(h.y, h.z)) / (0.93 * A.y), 0.85 * B.y);
			}
			float t = saturate(1.0 - d * d);
			float disc = 1.0 - smoothstep(A.w, 1.0, d);
			float e = mix(disc, t * t, B.z) * (1.0 - B.w + B.w * saturate(d * d));
			e += B.x * smoothstep(0.78, 0.94, d) * (1.0 - smoothstep(0.94, 1.06, d));
			sum += shadeFlareTint(SHADE_FLARE_TINT[k], col, cInf) * (A.z * e * centre * ghosts);
		}
	}
	// the ring: 0.3 screen heights around a point beyond the centre, thin, its red and blue a little apart at the edge (the
	// channels mostly overlap, or it is a rainbow)
	if (ring <= 0.0) return sum;
	const float R = 0.3;
	float2 rq = (uv - (c + (s - c) * -0.7)) * a;
	float rd = length(rq);
	if (abs(rd - R) < 0.05) {
		float3 x = (rd - R * float3(1.008, 1.0, 0.992)) / (0.035 * R);
		float3 rr = saturate(1.0 - x * x);
		sum += rr * rr * (0.0072 * centre * ring) * shadeFlareTint(float3(1.0, 0.95, 0.9), col, cInf);
	}
	return sum;
}
// (#170) Diffraction, the sun glare's second style (mcopt.shade.sunGlare.style diffraction): rays from the diaphragm's 8 blades
// (an even count gives as many rays), fixed on the screen
// (the lens doesn't turn with the view), and 8 fainter ones between them, each of its own length, width and strength (hashes
// of its index), only within 0.35 screen heights of the sun (one atan2 per pixel there). Each ray is a core and a glow
// around it, both sharing the ray's distance and angle. Along the ray (u: 0 at the sun, 1 at its end): the core
// (1 - (u/e)^2)^4 is gone at e = 0.8..0.95 of the length (82 % at a fifth, 42 % at two fifths, 10 % at three; flat where it
// ends, no step); the glow (1 - u)^2 (1 + u) runs the whole length (77 / 50 / 26 / 7 %, flat at the tip) and narrows to 3/8
// of its width at the sun, so the end dissolves into soft light instead of thinning to a needle or ending in a blob. Across:
// the core (1 - x^2)^2, never thinner than 0.75 of a texel of the pass (thinner, a line breaks into steps and crawls: it keeps
// that width and dims by what it lost); the glow 1/(1 + x^2)^2 (a lens spike's long soft tail), 4x the core's width, cut to
// nothing halfway to the next ray (one ray per layer is evaluated). The core near the light's white, the glow in its colour
// (warm at sunset, near neutral at noon). Brightest when the sun is partly hidden by blocks (the depth's sky share 0.2..0.8
// around it: leaves, a ridge), as a camera shows a small bright source's star. texel: one texel of the pass (screen heights).
static float3 shadeSunStar(float2 uv, float2 s, float aspect, float3 col, float sky, float texel) {
	float2 q = (uv - s) * float2(aspect, 1.0);
	float r2 = dot(q, q);
	const float RS = 0.35;
	if (r2 >= RS * RS) return float3(0.0);
	float r = sqrt(r2);
	float phi = (atan2(q.y, q.x) + 0.21) * (8.0 / 6.2831853); // 0.21 rad: off the screen's axes
	float star = 0.0, glow = 0.0;
	for (int layer = 0; layer < 2; layer++) {
		float ph = phi + 0.5 * float(layer);
		float idx = floor(ph + 0.5);
		float f = ph - idx;                                     // -0.5..0.5 between two rays
		float h = fract((idx + 3.0 * float(layer)) * 0.6180339 + 0.31); // each ray's own length and strength (golden-ratio steps)
		float len = RS * (layer == 0 ? mix(0.45, 1.0, h) : mix(0.25, 0.5, h));
		float perp = r * abs(f) * (6.2831853 / 8.0);            // distance from the ray's line (screen heights)
		float t = saturate(1.0 - r / len), u = 1.0 - t;
		// the primary rays 0.6, the secondary 0.125 (0.25 of a primary's strength, then half)
		float amp = mix(0.6, 1.0, fract(h * 7.31)) * (layer == 0 ? 0.6 : 0.125);
		float base = (layer == 0 ? 0.0036 : 0.0024) * 1.5 * mix(0.85, 1.15, fract(h * 3.71));
		float wc = base * (0.25 + 0.75 * t);
		float wE = max(wc, 0.75 * texel);
		float a = perp / wE;
		float across = saturate(1.0 - a * a);
		float uc = u / mix(0.8, 0.95, fract(h * 5.13));
		float cf = saturate(1.0 - uc * uc);
		cf *= cf;
		star += across * across * cf * cf * amp * (wc / wE);
		float b = perp / (base * 4.0 * (0.6 + t));
		float side = 1.0 - 4.0 * f * f;
		float g1 = 1.0 / (1.0 + b * b);
		glow += g1 * g1 * side * side * t * t * (1.0 + u) * amp;
	}
	float core = saturate(1.0 - r / 0.025);
	float partial = 1.0 + 0.5 * saturate(4.0 * sky * (1.0 - sky)); // up to 1.5x around half hidden
	float3 rc = mix(float3(1.0), col, saturate(r / 0.08) * 0.4);
	return (rc * (0.54 * star + 0.15 * core * core) + col * (0.108 * glow)) * partial;
}
// (#170) Natural, the sun glare's default style: seven broad positive lobes around a white core, as a photo's glare spreads
// light in a few irregular directions with no single ray to pick out (rounds 8-10 of #170: soft diffraction, a harmonic glow
// and a hybrid were tried and dropped). Each lobe has its own direction (fixed on the screen: the lens's, not the sky's),
// width (the angular profile's full width at half maximum, a von Mises bump exp(k (cos - 1)): positive, smooth, never 0, so
// between two lobes the light only thins and never reads as a dark wedge), strength, reach and radial falloff
// (exp(-(r / R)^q)). A lobe is wider near the sun (by 1 + 0.3 exp(-r / 0.05)) and merges into the core there. An aureole a
// little wider than the disc softens the disc's edge. No radial base under the lobes: over a lit cloud it washed them out.
// The lobes in the sun's colour pushed warmer (colour^1.5, luminance kept: orange at sunset, near neutral at noon; 1.7 and 2
// turned the low sun red and tinted lit clouds beige), the core near white.
// No atan2 and no cosine per lobe: cos(phi - lobe) is the dot product of the pixel's unit direction from the sun with the
// lobe's (kGlareN[i].xy); the lobe's 1 - cos(w / 2) is its series x^2 / 2 (1 - x^2 / 12 (1 - x^2 / 30)) (the half width x
// reaches 0.39 rad at the sun: off by under 1e-6), so kap is the table's ln2 / (x0^2 / 2) over the widening squared times
// 1 + y + y^2 (y the series' correction, under 0.013); the radial falloff (r / R)^q is exp2(q (log2 r - log2 R)) with log2 r
// once per pixel, and the angular and radial factors share one exp. At the sun's centre the direction has no meaning: within
// 0.012 screen heights (inside the disc) each lobe blends to its mean over the angle (kGlareN[i + 7].w, at the centre's
// width), so the glare is round and continuous there. Against the first form (atan2, a cosine per lobe; a numpy port):
// 3e-5 at most outside 0.012, the same energy; in game the two pictures differ by the shot-to-shot noise, and Natural costs
// what Diffraction does (+0.147 against +0.156 ms over off, M1 Max, 2940x1846 at 75 %, lab 531).
constant float4 kGlareN[14] = { // [i]: cos, sin of the direction, strength, log2 of the reach (screen heights); [i + 7]: ln2 / (x0^2 / 2), x0^2, falloff q, angular mean
	float4(0.990268, -0.139173, 1.00, -1.473931), float4(0.798636, 0.601815, 0.55, -1.921390), float4(-0.500000, 0.866025, 0.85, -1.293359),
	float4(-0.965926, 0.258819, 0.60, -1.795859), float4(-0.819152, -0.573576, 0.95, -1.573467), float4(-0.258819, -0.965926, 0.50, -2.058894),
	float4(0.500000, -0.866025, 0.75, -1.380822),
	float4(20.2264, 0.068539, 1.15, 0.11601), float4(56.1844, 0.024674, 1.30, 0.06933), float4(15.7472, 0.088034, 1.00, 0.13172),
	float4(37.6110, 0.036859, 1.25, 0.08483), float4(23.2191, 0.059705, 1.10, 0.10819), float4(71.1084, 0.019496, 1.35, 0.06160),
	float4(17.7771, 0.077982, 1.05, 0.12385) };
static float3 shadeSunGlare(float2 uv, float2 s, float aspect, float3 col, float sky) {
	float2 q = (uv - s) * float2(aspect, 1.0);
	float r2 = dot(q, q);
	if (r2 >= 0.6 * 0.6) return float3(0.0);
	float r = sqrt(r2);
	float2 dn = q / max(r, 1e-6);
	float win = saturate(1.0 - r / 0.6);
	win *= win;
	float widen = 1.0 + 0.3 * exp(-r / 0.05);
	float w2 = widen * widen, iw2 = 1.0 / w2;
	float lr = log2(max(r, 1e-6));
	float t = saturate(r * (1.0 / 0.012));
	float lob = 0.0;
	for (int i = 0; i < 7; i++) {
		float4 A = kGlareN[i], B = kGlareN[i + 7];
		float x2 = min(B.y * w2, 2.4674011); // (w / 2)^2, the width at most pi
		float y = x2 * (1.0 / 12.0) * (1.0 - x2 * (1.0 / 30.0));
		float kap = B.x * iw2 * (1.0 + y + y * y);
		float rad = exp2(B.z * (lr - A.w));
		float a = kap * (dot(dn, A.xy) - 1.0);
		lob += A.z * (t >= 1.0 ? exp(a - rad) : mix(B.w, exp(a), t) * exp(-rad));
	}
	lob *= win;
	float c1 = 1.0 + r2 * (1.0 / (0.025 * 0.025));
	float core = 1.0 / (c1 * sqrt(c1));
	float a1 = 1.0 + r2 * (1.0 / (0.045 * 0.045));
	float aure = 1.0 / (a1 * a1);
	float partial = 1.0 + 0.5 * saturate(4.0 * sky * (1.0 - sky));
	float3 cw = max(col, 1e-3);
	cw *= sqrt(cw); // col^1.5
	cw /= max(shadeLuma(cw), 1e-3);
	float3 cc = mix(float3(1.0), cw, saturate(r / 0.06));
	// 0.18: the lobes' strength with the sky's aureole at half (ShadeFrame SUN_COLOR.w): at 100 % the light around the sun is
	// the sky's as it was, given to the lobes (lab 535: the rings 9-18 degrees off the sun within -5..+3 of 255 of off)
	return (cc * (0.3 * core + 0.25 * aure) + cw * (0.18 * lob)) * partial;
}
// g.sunAtCamera / g.moonAtCamera (shade_flare_vis, this frame): x visibility (the reflections'), y exposed luminance at the
// disc, zw its uv; g.sh[0] / sh[1]: the sun's / moon's colour (luminance 1), g.sh[2].x the sky's share around the sun, y the
// sun glare's own visibility (its style's threshold). The gain puts 100 % of each at the balanced composition. The glare is the
// sun's only (the moon is too faint for one to show). star / ghosts / ring: the three looks' strengths (0 = skipped; uniform
// for the pass); natural: the glare's style (true Natural, false Diffraction).
static float3 shadeLensFlare(constant ShadeGpu &g, float2 uv, float aspect, float texel, float star, float ghosts, float ring, bool natural) {
	const float gain = 0.06;
	float3 sum = float3(0.0);
	bool refl = ghosts > 0.0 || ring > 0.0;
	float2 s = g.sunAtCamera.zw;
	if (refl && g.sunAtCamera.x > 0.0)
		sum += shadeFlareFrom(uv, s, aspect, g.sh[0].rgb, ghosts, ring) * (g.sunAtCamera.x * g.sunAtCamera.y * gain);
	if (star > 0.0 && g.sh[2].y > 0.0) {
		float3 c = g.sh[0].rgb;
		float3 v = natural ? shadeSunGlare(uv, s, aspect, c, g.sh[2].x) : shadeSunStar(uv, s, aspect, c, g.sh[2].x, texel);
		sum += v * (g.sh[2].y * g.sunAtCamera.y * gain * star);
	}
	if (refl && g.moonAtCamera.x > 0.0)
		sum += shadeFlareFrom(uv, g.moonAtCamera.zw, aspect, g.sh[1].rgb, ghosts, ring) * (g.moonAtCamera.x * g.moonAtCamera.y * gain);
	return sum;
}

// (#170) The flare's own pass, at half the output's size per axis (ShadePost, before the final pass, which adds it with one
// bilinear read): its ghosts are soft, and evaluated in the final pass they cost 0.2-0.4 ms at 2940x1846 on an M1 Max (that
// pass's few threads in flight hide little of the extra work), against the 0.03 ms the work itself is. p.a: x the output's
// aspect, y one texel of this pass in screen heights, z the sun glare's strength, w the ghosts'; p.b: x the ring's, y the sun
// glare's style (1 Natural, 0 Diffraction), zw 0.
struct ShadeFlarePassParams { float4 a; float4 b; };
fragment half4 shade_flare_pass(ShadeFsOut in [[stage_in]], constant ShadeFlarePassParams &p [[buffer(0)]], constant ShadeGpu &g [[buffer(18)]]) {
	return half4(half3(min(shadeLensFlare(g, in.uv, p.a.x, p.a.y, p.a.z, p.a.w, p.b.x, p.b.y > 0.5), 60000.0)), 1.0h);
}

// Contrast-limited sharpen of the resolved TAAU history (original; was the TAAU module's output pass, folded in here: one
// full-resolution pass less): an unsharp mask from the 4-neighbour cross, weaker where the local contrast is already high,
// clamped to the neighbourhood's range so it never overshoots into halos. Restores the crispness of pixel-art textures the
// temporal resolve softens. Linear pre-exposed HDR: the contrast measure is relative, so it behaves the same at any level.
// (v12-opt) LEAN: the four neighbours by nearest samples at immediate texel offsets, clamped to the edge by the sampler (the same
// texels as the clamped reads, without their address maths: -0.02..-0.04 ms at 3024x1964, the same image)
template <bool LEAN = false>
static inline half3 shadeSharpen(texture2d<half> img, uint2 px, half3 m, half amount, bool quadShare = false) {
	half3 n, s, e, w;
	if (LEAN) {
		// Unconditional quad exchanges keep control flow uniform across all 4 lanes; interior quads reuse 2 of 4 neighbors (5 -> 3 reads).
		half3 hPeer = quad_shuffle_xor(m, 1);
		half3 vPeer = quad_shuffle_xor(m, 2);
		constexpr sampler pxs(coord::pixel, filter::nearest, address::clamp_to_edge);
		float2 cc = float2(px) + 0.5;
		uint iw = img.get_width(), ih = img.get_height();
		if (quadShare && px.x > 0u && px.y > 0u && (px.x | 1u) < iw && (px.y | 1u) < ih) {
			bool rx = (px.x & 1u) != 0u;
			bool by = (px.y & 1u) != 0u;
			half3 hOuter = img.sample(pxs, cc + float2(rx ? 1.0 : -1.0, 0.0)).rgb;
			half3 vOuter = img.sample(pxs, cc + float2(0.0, by ? 1.0 : -1.0)).rgb;
			w = rx ? hPeer : hOuter;
			e = rx ? hOuter : hPeer;
			s = by ? vPeer : vOuter;
			n = by ? vOuter : vPeer;
		} else {
			n = img.sample(pxs, cc, int2(0, 1)).rgb;
			s = img.sample(pxs, cc, int2(0, -1)).rgb;
			e = img.sample(pxs, cc, int2(1, 0)).rgb;
			w = img.sample(pxs, cc, int2(-1, 0)).rgb;
		}
	} else {
		int2 c = int2(px), last = int2(img.get_width(), img.get_height()) - 1;
		n = img.read(uint2(min(c + int2(0, 1), last))).rgb;
		s = img.read(uint2(max(c - int2(0, 1), int2(0)))).rgb;
		e = img.read(uint2(min(c + int2(1, 0), last))).rgb;
		w = img.read(uint2(max(c - int2(1, 0), int2(0)))).rgb;
	}
	half3 lo = min(m, min(min(n, s), min(e, w)));
	half3 hi = max(m, max(max(n, s), max(e, w)));
	half range = dot(hi - lo, half3(0.2126h, 0.7152h, 0.0722h)) / max(dot(hi, half3(0.2126h, 0.7152h, 0.0722h)), 0.02h);
	half k = amount * 2.0h * (1.0h - smoothstep(0.15h, 0.9h, range));
	return clamp(m + (m - (n + s + e + w) * 0.25h) * k, lo, hi);
}

// Volumetric light folded into the final pass (the VL module's low-resolution result, ShadePost.setVolumetric): vlT holds
// rgb = in-scattered light (radiance before exposure), a = transmittance of its medium; vlD the matching VL history, a =
// the distance each texel marched (blocks, 1e4 = sky). Depth-aware bilinear upsample to the pixel at uv with scene distance
// dist: bilinear x distance similarity; where no low-resolution texel is at this depth (a thin leaf against the sky), the
// closest one, its light scaled by how much air this pixel's ray crosses (no halos around foliage).
// (2026-10-09, look development, live: mode = mcopt.shade.vl.upMode, tolScale = mcopt.shade.vl.upTol) mode 0: as below; 1: where no
// texel is at this depth, the bilinear blend of the four, each scaled by its own air ratio (not the closest one alone: on leaves
// against bright shafts it switched pixel by pixel, the "dots"); 2: plain bilinear (no depth test: halos, no dots); 3: plain
// bilinear scaled by the air ratio of the footprint's mean distance
// (FT2.7, audit idx 47; airNeg: the air mode's light, negative where the shadows take the haze's glow out) in the fallbacks below the
// negative part is scaled by the air ratio uncapped (up to 16): a pixel farther than every texel (a gap between leaves, the far side
// of a silhouette) gets the final pass's full haze glow, so it needs the full shadowed share of it taken out, not the near texels'
// (a bright rim on near leaves toward a low sun). The positive part stays capped at 1 (FT2.2: x4 positive extrapolation made rings)
// (2.0.1h, mcopt.shade.vl.airNegCap = 1 default; >1 restores FT2.7's uncapped negative extrapolation up to airNegCap)
// Extrapolating a near shaded leaf/particle texel's negative air-shadow by up to 16x onto a distant pixel punched pitch-black
// 1-px outlines onto leaves/particles and dark blue-grey blotches inside bright god rays (2.0.1g, Gael 2026-11-25). Capping
// both positive and negative scaling at 1 (saturate(rr)) keeps near-texel attenuation exact while preventing fake dark holes.
static inline half3 shadeVlScaled(half3 rgb, half rr, half airNegCap) {
	return airNegCap > 1.0h ? max(rgb, 0.0h) * saturate(rr) + min(rgb, 0.0h) * min(rr, airNegCap) : rgb * saturate(rr);
}
// Depth-independent part of the upsample. Both layers of a silhouette have the same bilinear footprint.
struct ShadeVlFootprint {
	float2 dim, uv;
	half4 depths;
};

// The near upsample can export its grid to the far one. Keep the usual single-layer evaluation order, including the
// tolerance before the gather: changing it can alter half-precision rounding on Apple GPUs with fast math.
static inline half4 shadeVlUpsample(texture2d<half> vlT, texture2d<half> vlD, float2 uv, float dist, float maxD, float2 uvScale,
                                    float mode, float tolScale, half airNegCap,
                                    thread ShadeVlFootprint *outGrid = nullptr, thread const ShadeVlFootprint *inGrid = nullptr) {
	// the live part of the VL targets (TAAU dynamic resolution: allocated for the largest scale; uvScale = live / allocated)
	float2 dim = inGrid ? inGrid->dim : float2(vlT.get_width(), vlT.get_height());
	uv = inGrid ? inGrid->uv : min(uv * uvScale, uvScale - 0.5 / dim);
	float tolerance = (0.04 * dist + 0.15) * max(tolScale, 0.05);
	float hd = min(dist, 3e4);
	// gather order: (0,1) (1,1) (1,0) (0,0)
	half4 dd = inGrid ? inGrid->depths : vlD.gather(shadeLinearClamp, uv, int2(0), component::w);
	if (outGrid) *outGrid = ShadeVlFootprint{dim, uv, dd};
	if (mode > 1.5 && mode < 3.5) {
		half4 s = vlT.sample(shadeLinearClamp, uv);
		if (mode < 2.5) return s;
		float2 lp3 = uv * dim - 0.5;
		half2 fr3 = half2(lp3 - floor(lp3));
		half4 bw4 = half4((1.0h - fr3.x) * fr3.y, fr3.x * fr3.y, fr3.x * (1.0h - fr3.y), (1.0h - fr3.x) * (1.0h - fr3.y)); // gather order
		float mD = maxD, avgD = dot(float4(bw4), min(float4(dd), mD));
		return half4(s.rgb * half(clamp((min(hd, mD) + 0.5) / (avgD + 0.5), 0.0, 4.0)), s.a);
	}
	if (all(abs(float4(dd) - hd) < 0.5 * tolerance)) return vlT.sample(shadeLinearClamp, uv);
	// (2.0.1 opt) defer bilinear-grid coordinate math past the smooth fast path and cache the 2x2 reads for fallback reuse
	float2 lp = uv * dim - 0.5;
	float2 fl = floor(lp);
	half2 fr = half2(lp - fl);
	int2 base = int2(fl), hi = int2(dim * uvScale) - 1;
	half4 sum = 0.0h, bestC = half4(0.0h, 0.0h, 0.0h, 1.0h);
	half4 sv[4];
	half wsum = 0.0h;
	float best = 6e4, bestD = 1.0;
	for (int j = 0; j <= 1; j++) {
		for (int i = 0; i <= 1; i++) {
			uint2 q = uint2(clamp(base + int2(i, j), int2(0), hi));
			half4 s = vlT.read(q);
			sv[j * 2 + i] = s;
			half sd = j == 0 ? (i == 0 ? dd.w : dd.z) : (i == 0 ? dd.x : dd.y);
			half bw = (i == 0 ? 1.0h - fr.x : fr.x) * (j == 0 ? 1.0h - fr.y : fr.y) + 1e-3h;
			float diff = abs(float(sd) - hd);
			half x = half(min(diff / tolerance, 32.0)); // cubic <= 33792: finite in half, unlike an unbounded depth ratio
			half w = bw / (1.0h + x * x * (1.0h + x));
			sum += s * half(w);
			wsum += w;
			if (diff < best) {
				best = diff;
				bestC = s;
				bestD = sd;
			}
		}
	}
	// (1.2.7 candidate 7, mcopt.shade.vl.upMode 4) A pixel the four don't see (a canopy gap, a leaf's rim: the VL texels are 3x the
	// pixels) used to pick its value by thresholds: the four's weights over 0.02, else the first of four probes at its depth, else the
	// air ratio. Swaying leaves move those depths every frame, so gap pixels jumped between the far air's light and the leaves' (sunlit
	// orange specks flickering in the canopy at sunset, Gael 2026-11-04; and this pass runs after the TAA, nothing smooths it). Here
	// every candidate counts by the same depth weight: the four and eight probes up to 3 texels out, one weighted mean, and the air
	// ratio only fades in where none of them is near this pixel's depth.
	if (mode > 3.5) {
		const int2 ring[8] = {int2(-1, 0), int2(2, 1), int2(0, 2), int2(1, -1), int2(-2, -1), int2(3, 0), int2(1, 3), int2(-1, 2)};
		for (int k = 0; k < 8; k++) {
			uint2 q = uint2(clamp(base + ring[k], int2(0), hi));
			half4 s = vlT.read(q);
			float diff = abs(float(vlD.read(q).a) - hd);
			half x = half(min(diff / tolerance, 32.0));
			half w = 0.35h / (1.0h + x * x * (1.0h + x));
			sum += s * w;
			wsum += w;
		}
		half4 mean = wsum > 1e-4h ? sum / wsum : bestC;
		half4 ratio = 0.0h;
		half bsum = 0.0h;
		float mD = maxD;
		for (int j = 0; j <= 1; j++) {
			for (int i = 0; i <= 1; i++) {
				half4 s = sv[j * 2 + i];
				half sd = j == 0 ? (i == 0 ? dd.w : dd.z) : (i == 0 ? dd.x : dd.y);
				half bw = (i == 0 ? 1.0h - fr.x : fr.x) * (j == 0 ? 1.0h - fr.y : fr.y) + 1e-3h;
				ratio += half4(shadeVlScaled(s.rgb, half((min(hd, mD) + 0.5) / (min(float(sd), mD) + 0.5)), airNegCap), s.a) * bw;
				bsum += bw;
			}
		}
		return mix(ratio / bsum, mean, smoothstep(0.0h, 0.08h, wsum));
	}
	// (2.0.1 anti-flicker) Fast path for normal edges where at least one of the 2x2 VL texels matches this pixel's depth.
	// On thin 1-3 px leaf holes (wsum < 0.15h, <2% of screen), replace the old binary wsum>0.02 and first-hit probe cliffs
	// with smooth cubic depth-weighted probes (faded continuously from wsum=0.15h) and a smooth blend into the air-ratio fallback.
	if (wsum >= 0.15h) return sum / wsum;
	half probeFade = 1.0h - smoothstep(0.06h, 0.15h, wsum);
	if (probeFade > 0.0h) {
		const int2 probes[4] = {int2(-1, 0), int2(2, 1), int2(0, 2), int2(1, -1)};
		for (int k = 0; k < 4; k++) {
			uint2 q = uint2(clamp(base + probes[k], int2(0), hi));
			float diff = abs(float(vlD.read(q).a) - hd);
			half x = half(min(diff / tolerance, 32.0));
			half w = (0.45h * probeFade) / (1.0h + x * x * (1.0h + x));
			if (w > 1e-4h) {
				sum += vlT.read(q) * w;
				wsum += w;
			}
		}
		if (wsum >= 0.15h) return sum / wsum;
	}
	half4 mean = wsum > 1e-4h ? sum / wsum : bestC;
	half blendMean = smoothstep(0.0h, 0.15h, wsum);
	if (mode < 0.5 && hd > bestD + tolerance) return mix(half4(0.0h, 0.0h, 0.0h, 1.0h), mean, blendMean);
	float mD = maxD;
	if (mode > 0.5) { // the four by their bilinear weights, each scaled by its own air ratio
		half4 acc = 0.0h;
		half bsum = 0.0h;
		for (int j = 0; j <= 1; j++) {
			for (int i = 0; i <= 1; i++) {
				half4 s = sv[j * 2 + i];
				half sd = j == 0 ? (i == 0 ? dd.w : dd.z) : (i == 0 ? dd.x : dd.y);
				half bw = (i == 0 ? 1.0h - fr.x : fr.x) * (j == 0 ? 1.0h - fr.y : fr.y) + 1e-3h;
				acc += half4(shadeVlScaled(s.rgb, half((min(hd, mD) + 0.5) / (min(float(sd), mD) + 0.5)), airNegCap), s.a) * bw;
				bsum += bw;
			}
		}
		return mix(acc / bsum, mean, blendMean);
	}
	return mix(half4(shadeVlScaled(bestC.rgb, half((min(hd, mD) + 0.5) / (min(bestD, mD) + 0.5)), airNegCap), bestC.a), mean, blendMean);
}

// Camera-relative world position of the pixel at uv = (pixel + 0.5) / size with reversed-Z depth d. Targets hold GL row
// order (row 0 = the bottom of the view), so the NDC is uv * 2 - 1 with no flip.
static inline float3 shadeWorldFromDepth(float2 uv, float d, constant ShadeFrame &f) {
	float2 ndc = uv * 2.0 - 1.0;
	float4 w = f.invViewProj * float4(ndc, d, 1.0);
	return w.xyz / w.w;
}

// (1.2.9, mcopt.shade.skyHaze, ShadeLook.user4.x) The haze and the mist over the sky too, as far as the loaded terrain reaches along
// the pixel's ray (the border fog's l4 radius; steep rays at most 4 radii, where the layers' depth has long converged), and the
// terrain's own never from farther than that. Before, the sky got none (its LUT has the atmosphere) while terrain got all of its
// distance's: a hill at the render distance, already faded into the sky by the border fog, still took the haze of ~250 blocks on
// top (dimmed, plus a pale blue glow): a pale ghost with a hard outline in front of the clouds, and in the morning's mist far land
// whiter than the sky behind it (Gael 2026-11-23: "a lo lejos el fog hace que las montañas se vean raras"). Now the land at the
// border and the sky behind it get the same haze, so the land fades into it without an outline, and the low sky is hazy when
// the land is (Photon puts its analytic fog in its sky map for the same reason; own code). Only with the border fog (fogMisc.z > 0):
// with Distant Horizons the LODs fill the distance and fog themselves.
static inline float shadeL4(float2 a) { float2 q = a * a; return sqrt(sqrt(dot(q, q))); }
static inline float3 shadeHazeSkyEnd(float3 ray, constant ShadeLook &L) {
	float3 v = normalize(ray);
	return v * (L.fogMisc.z / max(shadeL4(v.xz), 0.25));
}
static inline float3 shadeHazeBorderClamp(float3 p, constant ShadeLook &L) {
	return p * min(1.0, L.fogMisc.z / max(shadeL4(p.xz), 1e-3));
}
// (1.2.9 candidate 3, user4.x = 2, the default) The cheap way to the same end: the sky gets no haze (as in 1.2.8) and the terrain's
// own fades out across the border fog's band, by the share of the terrain the border fog keeps (shadeFogAir2's edge without the
// chunk fade), so the land already faded into the sky carries none. The sky's haze (user4.x = 1) cost +0.23 ms on the perf spin at
// native resolution (run c2-attrib: every sky pixel of the output evaluates the layers and both phase functions).
static inline float shadeHazeBorderKeep(float3 p, constant ShadeLook &L) {
	float Rb = L.fogMisc.z;
	float loR = L.fogMisc.y * Rb;
	// (2.0.1 opt) L4(p.xz) <= L2(p.xz) always, so within the inner radius smoothstep is identically 0 (saves 2 sqrt on ~80% of terrain)
	if (dot(p.xz, p.xz) <= loR * loR) return 1.0;
	return 1.0 - smoothstep(loR, Rb, shadeL4(p.xz));
}

// (2.0.1 opt) Out-of-line cold helpers keep rare edge/sunset-clamp paths out of the main shader's live register set.
static __attribute__((noinline)) float3 shadeAerialSunGlowCold(float3 wp, texture2d<half> skyLut, sampler lutS,
                                                               constant ShadeFrame &f, constant ShadeLook &L) {
	return shadeAerialSunGlow(wp, skyLut, lutS, f, L);
}

static __attribute__((noinline)) void shadeHazeTwoLayerCold(float3 pf, float d, float3 wp, float vlFarD, float vlNearW, float hazeNear,
                                                            bool hazeFade, constant ShadeFrame &f, constant ShadeLook &L,
                                                            thread float3 &T, thread float3 &S, thread float3 &U) {
	float3 Tn = float3(1.0), Sn = float3(0.0), Un = float3(0.0);
	if (d > 0.0 && dot(wp, wp) > hazeNear) {
		Sn = shadeHazeInscatter(wp, f, L, 1.0, Tn, Un);
		if (hazeFade) { float kk = shadeHazeBorderKeep(wp, L); Tn = mix(float3(1.0), Tn, kk); Sn *= kk; Un *= kk; }
	}
	float3 Tf = float3(1.0), Sf = float3(0.0), Uf = float3(0.0);
	if (vlFarD > 0.0 && dot(pf, pf) > hazeNear) {
		Sf = shadeHazeInscatter(pf, f, L, 1.0, Tf, Uf);
		if (hazeFade) { float kk = shadeHazeBorderKeep(pf, L); Tf = mix(float3(1.0), Tf, kk); Sf *= kk; Uf *= kk; }
	}
	T = mix(Tf, Tn, vlNearW);
	S = mix(Sf, Sn, vlNearW);
	U = mix(Uf, Un, vlNearW);
}

static __attribute__((noinline)) half4 shadeVlTwoLayerCold(texture2d<half> vlT, texture2d<half> vlD, float2 uv, float3 pNear, float3 pFar, bool farSky,
                                                           float vlNearW, float maxD, float2 vlScale, float upMode, float tolScale,
                                                           half airNegCap, bool airNegSky) {
	ShadeVlFootprint grid;
	float distNear = length(pNear);
	float distFar = farSky ? 1e4 : length(pFar);
	half4 vNear = shadeVlUpsample(vlT, vlD, uv, distNear, maxD, vlScale, upMode, tolScale, airNegCap, &grid);
	half4 vFar = shadeVlUpsample(vlT, vlD, uv, distFar, maxD, vlScale, upMode, tolScale, (!farSky || airNegSky) ? airNegCap : 1.0h, nullptr, &grid);
	return mix(vFar, vNear, half(vlNearW));
}

#ifdef SHADE_HAZE_EDGE
static __attribute__((noinline)) void shadeHazeEdgeSlow(float2 uv, float2 dsize, uint2 t0, float4 dq, float4 wq, float hazeNear,
                                                        bool skyHaze, bool hazeFade, constant ShadeFrame &f, constant ShadeLook &L,
                                                        thread float3 &Ts, thread float3 &Ss, thread float3 &Us, thread float4 &dkq) {
	uint2 t1 = t0 + 1u;
	float3 vEdge = normalize(shadeViewRay(uv * 2.0 - 1.0, f.invViewProj));
	float ycEdge = f.cameraBlock.y + f.cameraFract.y;
	float nu = dot(vEdge, f.lightDirWorld.xyz);
	float phR = 0.0596831 * (1.0 + nu * nu);
	float phM = 0.8 * shadeHG(nu, SHADE_HAZE_MIE_G) + 0.2 * shadeHG(nu, -0.2);
	float airSun = shadeAirSun(L);
	float3 E = f.sunColor.rgb * (3.14159265 * airSun);
	float3 skyE = f.ambientSky.rgb * (0.9 * shadeAirSky(L));
	float glow = 1.0 + L.fogMisc.w;
	float aM = L.fogM.w;
	float msGain = L.user4.w > 0.0 ? L.user4.w : 1.0;
	float aMScale = aM / (1.0 - 0.5 * aM);
	float nightLand = shadeNightLand(f);
	float3 sR = (E * phR + skyE) * (2.0 * nightLand);
	float3 sM = (E * phM * glow * msGain + skyE) * aMScale;
	float3 sunR = E * (phR * 2.0 * nightLand), sunM = E * (phM * glow * msGain * aMScale);
	float cave = (1.0 - airSun) * L.eye.x * f.ambientBlock.w;
	Ts = 0.0; Ss = 0.0; Us = 0.0;
	for (int k = 0; k < 4; k++) {
		float3 Tk = float3(1.0), Sk = float3(0.0), Uk = float3(0.0);
		uint2 tk = uint2(k & 1 ? t1.x : t0.x, k & 2 ? t1.y : t0.y);
		float3 pk = float3(0.0);
		bool eval = false;
		if (dq[k] > 0.0) {
			pk = shadeWorldFromDepth((float2(tk) + 0.5) / dsize, dq[k], f);
			dkq[k] = length(pk);
			if (skyHaze) pk = shadeHazeBorderClamp(pk, L);
			eval = dot(pk, pk) > hazeNear;
		} else if (skyHaze) {
			pk = shadeHazeSkyEnd(shadeViewRay((float2(tk) + 0.5) / dsize * 2.0 - 1.0, f.invViewProj), L);
			eval = true;
		}
		if (eval) {
			float tLen = length(pk);
			float dy = pk.y / max(tLen, 1e-4);
			float dR = shadeLayerDepth(ycEdge, dy, tLen, L.fogMisc.x, L.fogR.w);
			float dM = shadeLayerDepth(ycEdge, dy, tLen, L.fogM.z, L.fogM.y);
			if (L.dt.z > 0.0) {
				float density = shadeCaveHazeDensity(dy, tLen, L);
				dR *= density;
				dM *= density;
			}
			float3 tauR = L.fogR.rgb * dR;
			float tauM = L.fogM.x * dM;
			float3 tau = tauR + tauM;
			Tk = exp(-tau);
			float3 w = (1.0 - Tk) / max(tau, 1e-6);
			Uk = w * (tauR * sunR + tauM * sunM);
			Sk = w * (tauR * sR + tauM * sM) + (1.0 - Tk) * cave;
			if (hazeFade && dq[k] > 0.0) { float kk = shadeHazeBorderKeep(pk, L); Tk = mix(float3(1.0), Tk, kk); Sk *= kk; Uk *= kk; }
		}
		Ts += Tk * wq[k];
		Ss += Sk * wq[k];
		Us += Uk * wq[k];
	}
}
#endif

// The two layers share one resolved HDR colour. shadeDimsFog is affine in it: mixing the two fogged colours blends
// both transmission and in-scatter, including noise and the border. Alpha carries the usual transmission for fog glow.
// A sky layer (also DH's already-fogged LODs) passes that colour through unchanged.
static inline float4 shadeEndFogLayer(float3 c, float3 p, float d, constant ShadeFrame &f, constant ShadeLook &L, float ex,
                                      texture2d<half> mw, texture3d<half> n3) {
	if (d <= 0.0) return float4(c, 1.0);
	float glowT;
	float3 fog = shadeDimsFog(c, p, true, f, L, ex, true, mw, n3, true, &glowT);
	return float4(fog, glowT);
}

// The air's light between the eye and distance t, from the froxels (vl.metal vl_froxel; the slices' spacing is vlFroxelT's, linear share 0.5)
static inline half4 shadeVlFroxel(texture3d<half> vol, float2 uv, float t, float D) {
	float n = float(vol.get_depth()), w = sqrt(0.25 + 2.0 * saturate(t / D)) - 0.5;
	half4 s = vol.sample(shadeLinearClamp, float3(uv, min(w - 0.5 / n, 1.0 - 1.5 / n))); // (the last slice is the sky's)
	half k = half(saturate(w * n)); // nearer than the first slice's far side: its share
	return half4(s.rgb * k, mix(1.0h, s.a, k));
}

// Everything of the final pass before the display transform: the exposed scene colour (haze, the dimension fogs, camera
// media, VL, bloom, Purkinje, vignette, vibrance). lum: the scene luminance before exposure (debug view 4).
// DIMS (M3): compiled with the Nether/End fog, heat shimmer and camera media; the overworld variant (DIMS false)
// carries none of that code (ShadePost picks the variant per frame), so the overworld's final pass costs what it did in M2.1.
// LEAN (v12-opt, shade_final_lean / shade_final_xdr_lean, and their *_lean4 with upsample mode 4; ShadePost picks them while the settings are the defaults they assume,
// mcopt.shade.finalLean): the volumetric light's edge fix off (a.y 0), its upsample mode 1 (q.y 1) and no debug view, as
// constants: the same image, without the code those settings never run (and the edge fix's per-texel keys it kept live).
// FROXEL (shade_final*_froxel, ShadePost.froxelReady): the volumetric light read from the froxels (mcopt.shade.vl.froxel). None with
// DIMS: no volumetric light there.
template <bool DIMS, bool LEAN = false, bool UP4 = false, bool FROXEL = false>
static float3 shadeFinalScene(ShadeFsOut in, texture2d<half> scene, texture2d<half> bloom, depth2d<float> depth, texture2d<half> bloom0,
                              texture2d<half> vlT, texture2d<half> vlD, texture2d<half> taaDepth SHADE_HAND_PARAM, constant ShadeFinalParams &P, constant ShadeFrame &f,
                              constant ShadeLook &L, constant ShadeGpu &g, constant ShadeResources &sr, thread float &lum,
                              texture2d<half> skyLut, sampler lutS) {
	uint2 px = uint2(in.position.xy);
	float ex = max(g.exposure.x, 1e-6);
	// height haze and mist (E06) from depth, once per pixel (the shaded pipelines skip it in the HDR target): surfaces in the
	// air only (under water / in lava the game's fog owns it), not the sky (the atmosphere has its own) nor Distant Horizons'
	// LODs (not in this depth; DH fogs them). Depth may be smaller than the image (a resolver's output over the internal world).
	float2 dsize = P.r.x > 0.0 ? P.r.xy : float2(depth.get_width(), depth.get_height());
	int rw = int(P.r.w);
	// M2.2 (r.w bit 2, TAAU): depth and the volumetric light are this frame's jittered raster, which shows this output pixel's
	// scene point jitter.xy / 2 (uv) further on; reading them at in.uv moved them against the steady resolved image by up to
	// half a render pixel every frame (god rays wobbling at their edges and at the leaves)
	float2 uv = (rw & 2) != 0 ? clamp(in.uv + 0.5 * f.jitter.xy, 0.0, 1.0) : in.uv;
	// (r.w bit 8, mcopt.shade.vl.stableDepth bits 2 + 4) the volumetric light was marched along the unjittered ray: it is
	// read at the pixel itself (the depth keeps the jittered position above)
	float2 vlUv = (rw & 8) != 0 ? in.uv : uv;
	const bool skyHaze = !LEAN && (L.tier.y & SHADE_FEATURE_HAZE) != 0 && f.flags.x == SHADE_DIM_OVERWORLD && f.fogColor.a < 0.5
		&& L.user4.x > 0.5 && L.user4.x < 1.5 && L.fogMisc.z > 0.0; // (1.2.9, see shadeHazeSkyEnd)
	// (2.0.1c) r.w bit 4 (or compile-time constant in LEAN): temporally resolved 2-layer TAA depth eliminates post-TAAU Halton
	// depth-jitter strobing AND lets LEAN dead-code-eliminate depth.gather + shadeHazeEdgeSlow completely
	const bool endTaaDepth = DIMS && f.flags.x == SHADE_DIM_END && f.flags.y == 0 && (rw & 4) != 0;
	const bool useTaaDepth = LEAN || endTaaDepth || (!DIMS && !skyHaze && (rw & 4) != 0);
	float d = 0.0;
	float vlNearW = 1.0;
	float vlNearD = 0.0;
	float vlFarD = 0.0;
#ifdef SHADE_HAZE_EDGE
	uint2 t0 = uint2(0);
	float2 fw = float2(0.0);
	float4 dq = float4(0.0);
#endif
	if (useTaaDepth) {
		half4 td = taaDepth.read(px);
#ifdef SHADE_HAND_DEPTH
		if (abs(handDepth.read(px) - P.h.x) > 1e-7) td = half4(half(P.h.y), 1.0h, half(P.h.y), half(P.h.y)); // (the hand, as near)
#endif
		float vN = float(td.b), vF = float(td.a);
		float wN = float(td.g) < 0.0 ? -1.0 - float(td.g) : float(td.g); // (-1 - g: a moving plant's mark, taa.metal plantLeave)
		bool nSky = vN > 60000.0;
		bool fSky = vF > 60000.0;
		float pz = f.proj[3][2], p2 = f.proj[2][2];
		vlNearD = nSky ? 0.0 : (pz > 0.0 ? max(pz / max(vN, 0.01) - p2, 1e-6) : 0.0);
		vlFarD = fSky ? 0.0 : (pz > 0.0 ? max(pz / max(vF, 0.01) - p2, 1e-6) : 0.0);
		bool twoL = !nSky && wN > 0.015 && wN < 0.985 && (endTaaDepth || fSky || (vF > 8.0 && vF > vN * 1.20 + 0.5));
		vlNearW = twoL ? wN : 1.0;
		d = twoL ? vlNearD : (wN < 0.5 ? vlFarD : vlNearD);
	} else {
#ifdef SHADE_HAZE_EDGE
		float2 tp = clamp(uv * dsize - 0.5, float2(0.0), dsize - 1.001);
		t0 = uint2(tp);
		fw = tp - float2(t0);
		constexpr sampler gatherClamp(coord::normalized, address::clamp_to_edge, filter::nearest);
		float4 dg = depth.gather(gatherClamp, (float2(t0) + 1.0) / float2(depth.get_width(), depth.get_height()));
		dq = float4(dg.w, dg.z, dg.x, dg.y); // t0, (t1.x, t0.y), (t0.x, t1.y), t1
		d = fw.y >= 0.5 ? (fw.x >= 0.5 ? dq.w : dq.z) : (fw.x >= 0.5 ? dq.y : dq.x);
#else
		uint2 dpx = min(uint2(uv * dsize), uint2(dsize) - 1u);
		d = depth.read(dpx);
#endif
#ifdef SHADE_HAND_DEPTH
		// the hand's pixels at its distance here too (the raster depth holds the world behind it)
		if (abs(handDepth.read(px) - P.h.x) > 1e-7) {
			d = f.proj[3][2] > 0.0 ? max(f.proj[3][2] / max(P.h.y, 0.01) - f.proj[2][2], 1e-6) : 0.0;
#ifdef SHADE_HAZE_EDGE
			dq = float4(d);
#endif
		}
#endif
		vlNearD = d;
	}
	bool dims = DIMS && (L.tier.y & SHADE_FEATURE_DIMS) != 0 && L.dimTint.x > 0.0 && f.flags.x != SHADE_DIM_OVERWORLD;
	uint2 sp = px;
	if (dims && (L.tier.y & SHADE_FEATURE_SHIMMER) != 0 && shadeDimKind(L) == 1 && d > 0.0) {
		// M3 heat shimmer over distant Nether terrain (shade_dims.metal): this pixel shows a slightly displaced one (still
		// sharpened below, like every other pixel: the shimmer must not soften the Nether next to the overworld)
		float dist = length(shadeWorldFromDepth(in.uv, d, f));
		sp = uint2(clamp(int2(px) + int2(round(shadeShimmer(in.uv, dist, f, sr.milkyWay))), int2(0), int2(scene.get_width(), scene.get_height()) - 1));
	}
	half3 c0, cRaw;
	if (LEAN) { // (v12-opt) a nearest sample at the texel's centre: the same texel, no address maths (shadeSharpen<LEAN>)
		constexpr sampler pxc(coord::pixel, filter::nearest, address::clamp_to_edge);
		c0 = scene.sample(pxc, float2(sp) + 0.5).rgb;
	} else {
		c0 = scene.read(sp).rgb;
	}
	cRaw = c0;
	if (P.r.z > 0.0) {
		half amount = half(P.r.z);
		if (d > 0.0 && L.dt.z > 0.0) {
			// Reuse the clamped filter on lit cave texture. Fade out in near-black and on bright surfaces.
			half y = shadeLumaH(c0);
			half lit = saturate((y - 0.015h) * 40.0h) * saturate((0.5h - y) * 4.0h);
			amount = saturate(amount * (1.0h + 0.5h * half(L.dt.z) * lit));
		}
		bool noShift = !(dims && (L.tier.y & SHADE_FEATURE_SHIMMER) != 0 && shadeDimKind(L) == 1);
		c0 = shadeSharpen<LEAN>(scene, sp, c0, amount, noShift);
	}
	if (P.l.y > 0.0) {
		// (#170) chromatic aberration: red read a little farther from the centre, blue a little nearer, by the square of the
		// distance (none in the middle, P.l.y uv at the corners); green stays the pixel itself
		float2 ssz = float2(scene.get_width(), scene.get_height());
		float2 suv = (float2(sp) + 0.5) / ssz, cd = suv - 0.5;
		float2 off = cd * (P.l.y * 2.0 * dot(cd, cd));
		// (the sharpen's own change is kept on the moved channels: none of them loses the output sharpening)
		c0.r += scene.sample(shadeLinearClamp, suv + off).r - cRaw.r;
		c0.b += scene.sample(shadeLinearClamp, suv - off).b - cRaw.b;
	}
	float3 c = float3(c0);
	float3 T = float3(1.0);
	bool hazeOn = (L.tier.y & SHADE_FEATURE_HAZE) != 0 && f.flags.x == SHADE_DIM_OVERWORLD && f.fogColor.a < 0.5;
	// (FT2.9, mcopt.shade.caveAir) the haze from the camera on, not from 2 blocks: the VL's air mode takes the shadowed sun glow out
	// of the whole ray, so within 2 blocks it darkened the pixel and past them the glow came in at once: in a cave (high exposure)
	// a sphere 2 blocks around the player (Gael 2026-10-10). Its sky glow follows the eye's sky light (shadeAirSky)
	float hazeNear = shadeAirSmooth(L) ? 0.0 : 4.0;
	float3 wp = d > 0.0 ? shadeWorldFromDepth(uv, d, f) : float3(0.0);
	// Reconstruct a mixed pixel's far surface once for haze, volumetric light and its aerial shadow clamp.
	float3 pFar = float3(0.0);
	if (useTaaDepth && vlNearW < 0.985 && vlFarD > 0.0 && (hazeOn || dims || P.v.x > 0.5)) pFar = shadeWorldFromDepth(uv, vlFarD, f);
	// (FT2.7, audit idx 47) where the haze below blends the 2x2 depth texels (an edge), their distances and weights: the air mode's
	// VL is then read at the same keys, so what its shadows take out matches the haze glow that was added
	bool hazeEdge = false;
	float4 dkq = float4(1e4), wqq = float4(0.0);
	// (FT2.12) the sunlit part of the haze glow added here (exposed): at most this much is what the VL air mode's shadows take out
	float3 sunGlow = float3(0.0);
	bool hazeFade = hazeOn && L.user4.x > 1.5 && L.fogMisc.z > 0.0; // (1.2.9 candidate 3, see shadeHazeBorderKeep)
#ifdef SHADE_HAZE_EDGE
	if (hazeOn) {
		if (useTaaDepth) {
			if (vlNearW < 0.985) {
				float3 S, U;
				shadeHazeTwoLayerCold(pFar, d, wp, vlFarD, vlNearW, hazeNear, hazeFade, f, L, T, S, U);
				c = c * T + S * ex;
				sunGlow = U * ex;
			} else if (d > 0.0 && dot(wp, wp) > hazeNear) {
				float3 U;
				float3 S = shadeHazeInscatter(wp, f, L, 1.0, T, U);
				if (hazeFade) { float kk = shadeHazeBorderKeep(wp, L); T = mix(float3(1.0), T, kk); S *= kk; U *= kk; }
				c = c * T + S * ex;
				sunGlow = U * ex;
			}
		} else {
			// FT1.3: fallback when TAA depth is unavailable (dims, skyHaze, edgeFix, or TAAU off)
			float dlo = min(min(dq.x, dq.y), min(dq.z, dq.w)), dhi = max(max(dq.x, dq.y), max(dq.z, dq.w));
			float nearCut = f.proj[3][2] > 0.0 ? (f.proj[3][2] * (1.0 / 8.0) - f.proj[2][2]) : 1.0;
			if (dhi > 0.0 && (dlo <= 0.0 || (dlo <= nearCut && dhi > dlo * 1.25))) {
				float4 wq = float4((1.0 - fw.x) * (1.0 - fw.y), fw.x * (1.0 - fw.y), (1.0 - fw.x) * fw.y, fw.x * fw.y);
				float dMinPos = min(min(dq.x > 0.0 ? dq.x : 2.0, dq.y > 0.0 ? dq.y : 2.0),
				                    min(dq.z > 0.0 ? dq.z : 2.0, dq.w > 0.0 ? dq.w : 2.0));
				if (dlo <= 0.0 && !skyHaze && (LEAN || P.a.x <= 0.0 || (int(P.a.y) & 1) == 0) && dhi <= dMinPos * 1.25) {
					float wTerr = 0.0, dTerr = 0.0;
					if (dq.x > 0.0) { wTerr += wq.x; dTerr += dq.x * wq.x; }
					if (dq.y > 0.0) { wTerr += wq.y; dTerr += dq.y * wq.y; }
					if (dq.z > 0.0) { wTerr += wq.z; dTerr += dq.z * wq.z; }
					if (dq.w > 0.0) { wTerr += wq.w; dTerr += dq.w * wq.w; }
					float dRep = wTerr > 1e-4 ? dTerr / wTerr : dhi;
					vlNearW = wTerr;
					vlNearD = dRep;
					vlFarD = 0.0;
					float3 pRep = shadeWorldFromDepth(uv, dRep, f);
					if (dot(pRep, pRep) > hazeNear) {
						float3 Tk, Uk;
						float3 Sk = shadeHazeInscatter(pRep, f, L, 1.0, Tk, Uk);
						if (hazeFade) { float kk = shadeHazeBorderKeep(pRep, L); Tk = mix(float3(1.0), Tk, kk); Sk *= kk; Uk *= kk; }
						T = mix(float3(1.0), Tk, wTerr);
						c = c * T + Sk * (wTerr * ex);
						sunGlow = Uk * (wTerr * ex);
					}
				} else {
					float3 Ts, Ss, Us;
					shadeHazeEdgeSlow(uv, dsize, t0, dq, wq, hazeNear, skyHaze, hazeFade, f, L, Ts, Ss, Us, dkq);
					T = Ts;
					c = c * Ts + Ss * ex;
					sunGlow = Us * ex;
					hazeEdge = true;
					wqq = wq;
					float dSplit = dlo <= 0.0 ? 0.0 : sqrt(dlo * dhi);
					float wN = 0.0, dN = 0.0, wF = 0.0, dF = 0.0;
					if (dq.x > dSplit) { wN += wq.x; dN += dq.x * wq.x; } else { wF += wq.x; dF += dq.x * wq.x; }
					if (dq.y > dSplit) { wN += wq.y; dN += dq.y * wq.y; } else { wF += wq.y; dF += dq.y * wq.y; }
					if (dq.z > dSplit) { wN += wq.z; dN += dq.z * wq.z; } else { wF += wq.z; dF += dq.z * wq.z; }
					if (dq.w > dSplit) { wN += wq.w; dN += dq.w * wq.w; } else { wF += wq.w; dF += dq.w * wq.w; }
					vlNearW = wN;
					vlNearD = wN > 1e-4 ? dN / wN : dhi;
					vlFarD = dlo <= 0.0 ? 0.0 : (wF > 1e-4 ? dF / wF : dlo);
				}
			} else if (d > 0.0 && dot(wp, wp) > hazeNear) {
				float3 U;
				float3 S = shadeHazeInscatter(skyHaze ? shadeHazeBorderClamp(wp, L) : wp, f, L, 1.0, T, U);
				if (hazeFade) { float kk = shadeHazeBorderKeep(wp, L); T = mix(float3(1.0), T, kk); S *= kk; U *= kk; }
				c = c * T + S * ex;
				sunGlow = U * ex;
			} else if (skyHaze && d <= 0.0) {
				float3 U;
				float3 S = shadeHazeInscatter(shadeHazeSkyEnd(shadeViewRay(uv * 2.0 - 1.0, f.invViewProj), L), f, L, 1.0, T, U);
				c = c * T + S * ex;
				sunGlow = U * ex;
			}
		}
	}
#else
	if (d > 0.0 && hazeOn) {
		if (dot(wp, wp) > hazeNear) {
			float3 U;
			float3 S = shadeHazeInscatter(skyHaze ? shadeHazeBorderClamp(wp, L) : wp, f, L, 1.0, T, U);
			if (hazeFade) { float kk = shadeHazeBorderKeep(wp, L); T = mix(float3(1.0), T, kk); S *= kk; U *= kk; }
			c = c * T + S * ex;
			sunGlow = U * ex;
		}
	} else if (skyHaze) {
		float3 U;
		float3 S = shadeHazeInscatter(shadeHazeSkyEnd(shadeViewRay(uv * 2.0 - 1.0, f.invViewProj), L), f, L, 1.0, T, U);
		c = c * T + S * ex;
		sunGlow = U * ex;
	}
#endif
	// (mcopt.shade.endVoid) The End storm volume is finite-distance geometry around the island; compositing it here, after
	// TAA and only over depthless pixels, keeps it moving with the world instead of being anchored to screen direction by
	// the sky's rotation-only reprojection. It sits before the dimension fog (which skips sky pixels anyway).
	if (DIMS && f.flags.x == SHADE_DIM_END && d <= 0.0 && shadeDimsBit(L, SHADE_DIMS_END_VOID)) {
		constexpr sampler endVoidFinal(filter::linear, address::clamp_to_edge);
		half4 ev = sr.endVoid.sample(endVoidFinal, in.uv);
		c = c * float(ev.a) + float3(ev.rgb) * ex;
	}
	// The End sky is already in the HDR scene. Only fog belongs here, after the temporal resolve.
	if (dims && f.flags.y == 0) {
		if (endTaaDepth) {
			float4 fog = shadeEndFogLayer(c, wp, d, f, L, ex, sr.milkyWay, sr.endNoise3d);
			if (vlNearW < 0.985) {
				float4 farFog = shadeEndFogLayer(c, pFar, vlFarD, f, L, ex, sr.milkyWay, sr.endNoise3d);
				fog = mix(farFog, fog, vlNearW);
			}
			c = fog.rgb;
			T = float3(fog.a);
		} else {
			bool dhDrew = (rw & 1) != 0;
			float3 cFar = c; // the LODs' part of an edge pixel
			if ((rw & 16) != 0) {
				// An edge of the Nether's near terrain in front of Distant Horizons' LODs, which have their fog already: the colour is
				// the resolved one, so how much of the pixel is near terrain, the part without fog, comes from the resolved depth too.
				// This frame's jittered depth alone left dark dots there (#205). Off the edges it decides as before: right away over
				// a surface that just came or went (the resolved share takes ~14 frames), and without the read for most of the image.
				// With haze edges on, the Nether already gathered these four depths above (useTaaDepth is false).
#ifndef SHADE_HAZE_EDGE
				constexpr sampler gatherClamp(coord::normalized, address::clamp_to_edge, filter::nearest);
				float2 t0 = floor(clamp(uv * dsize - 0.5, float2(0.0), dsize - 1.001));
				float4 dq = depth.gather(gatherClamp, (t0 + 1.0) / float2(depth.get_width(), depth.get_height()));
#endif
				if (any(dq > 0.0) && any(dq <= 0.0)) {
					half4 td = taaDepth.read(sp); // (sp: the pixel c came from, the heat shimmer moves it)
					float vN = float(td.b), vF = float(td.a);
					bool lodBehind = vF > 60000.0; // (else two layers of terrain, such as ash that just passed)
					if (lodBehind || d <= 0.0) {
						float v = lodBehind || td.g > 0.5h ? vN : vF;
						float pz = f.proj[3][2];
						d = v > 60000.0 || pz <= 0.0 ? 0.0 : max(pz / max(v, 0.01) - f.proj[2][2], 1e-6);
						if (d > 0.0) wp = shadeWorldFromDepth(uv, d, f);
						vlNearD = d;
						if (lodBehind && td.g < 1.0h) {
							vlNearW = float(td.g); // (the bloom below weighs the two layers by it too)
							// The LODs' own colour, from the neighbours past the edge's blend where the resolved depth has nothing near: only
							// the near part gets the fog. Fog over the mix of both is too dark by w (1 - w) (1 - T) (far - near), a thin
							// line on the edge. At most what the pixel holds: a lava LOD beside a dark edge must not light it up.
							int st = 1 + int(float(scene.get_width()) / dsize.x);
							int2 hi = int2(scene.get_width(), scene.get_height()) - 1;
							float4 sum = float4(0.0);
							for (int k = 0; k < 4; k++) {
								int2 o = k < 2 ? int2(k * 2 - 1, 0) : int2(0, k * 2 - 5);
								uint2 q = uint2(clamp(int2(sp) + st * o, int2(0), hi));
								if (taaDepth.read(q).b > 60000.0h) sum += float4(float3(scene.read(q).rgb), 1.0);
							}
							if (sum.a > 0.0) cFar = min(sum.rgb / sum.a, c / max(1.0 - vlNearW, 0.015));
						}
					}
				}
			}
			float3 cNear = max(c - (1.0 - vlNearW) * cFar, 0.0) / max(vlNearW, 0.015);
			float glowT;
			c = mix(cFar, shadeDimsFog(cNear, wp, d > 0.0, f, L, ex, dhDrew, sr.milkyWay, sr.endNoise3d, true, &glowT), vlNearW);
			T = float3(glowT);
		}
	}
	// M3: the camera inside lava or powder snow (E26)
	if (DIMS && (L.tier.y & SHADE_FEATURE_MEDIA) != 0 && (f.flags.y == 2 || f.flags.y == 3)) c = shadeMedia(c, in.uv, d > 0.0 ? length(wp) : 1e4, f, sr.milkyWay);
	// volumetric light (god rays, canopy mist; VL module): its medium is the air near the camera, in front of the haze
	float tv = 1.0;
	bool vlEdge = vlNearW > 0.015 && vlNearW < 0.985;
	bool vlFarSky = vlFarD <= 0.0;
	if (P.v.x > 0.5) {
		float2 vlScale = P.v.z > 0.0 ? P.v.zw : float2(1.0);
		// (FT2.7, audit idx 47; a.y bits, mcopt.shade.vl.edgeFix: 1 the haze edge's keys, 2 the fallback's negative part uncapped on sky too)
		const int edgeFix = LEAN ? 0 : (P.a.x > 0.0 ? int(P.a.y) : 0);
		const float upMode = LEAN ? (UP4 ? 4.0 : 1.0) : P.q.y; // (UP4: the lean pass with upsample mode 4, ShadePost)
		const bool airOn = P.a.x > 0.0;
		const half airNegCap = LEAN ? 1.0h : (airOn ? max(half(abs(P.a.z)), 1.0h) : 1.0h);
		const bool airNegSky = !LEAN && (edgeFix & 2) != 0;
		float3 pNear = wp;
		if (vlEdge && !useTaaDepth) {
			pNear = shadeWorldFromDepth(uv, vlNearD, f);
			if (!vlFarSky) pFar = shadeWorldFromDepth(uv, vlFarD, f);
		}
		half4 v;
		if (FROXEL) {
			// surfaces: the froxels at their own distance, one fetch (two on the edge of a leaf: the TAA depth's two layers); the
			// sky: their last slice and the march's streaks. The volume has no TAA jitter: read at the pixel itself (in.uv)
			if (d <= 0.0 || (vlEdge && vlFarSky)) {
				float2 vdim = float2(vlT.get_width(), vlT.get_height());
				v = sr.vlFroxel.sample(shadeLinearClamp, float3(in.uv, 1.0));
				v.rgb += vlT.sample(shadeLinearClamp, min(vlUv * vlScale, vlScale - 0.5 / vdim)).rgb;
			} else {
				v = shadeVlFroxel(sr.vlFroxel, in.uv, length(vlEdge ? pFar : wp), P.v.y);
			}
			if (vlEdge) v = mix(v, shadeVlFroxel(sr.vlFroxel, in.uv, length(pNear), P.v.y), half(vlNearW));
		} else if (hazeEdge && (edgeFix & 1) != 0) {
			v = 0.0h;
			for (int k = 0; k < 4; k++) {
				if (wqq[k] > 0.0) v += shadeVlUpsample(vlT, vlD, vlUv, dkq[k], P.v.y, vlScale, upMode, P.q.z, (dkq[k] < 9000.0 || airNegSky) ? airNegCap : 1.0h) * half(wqq[k]);
			}
		} else if (vlEdge) {
			v = shadeVlTwoLayerCold(vlT, vlD, vlUv, pNear, pFar, vlFarSky, vlNearW, P.v.y, vlScale, upMode, P.q.z, airNegCap, airNegSky);
		} else {
			v = shadeVlUpsample(vlT, vlD, vlUv, d > 0.0 ? length(wp) : 1e4, P.v.y, vlScale, upMode, P.q.z, (d > 0.0 || airNegSky) ? airNegCap : 1.0h);
		}
		tv = !FROXEL && P.v.x > 1.5 ? 1.0 : float(v.a); // (v.x 2: vlT is the history, a = distance; no medium dims the scene: FT2.8 idx 2)
		// v.rgb < 0 on the sky: the crepuscular shadows (dark rays), floored at 55 % of the pixel
		float3 lit = c * tv;
		float3 add = clamp(float3(v.rgb) * ex, -30000.0, 30000.0);
		// (2026-10-09, q.w > 0) a soft knee on the light it adds: luminance l -> l / sqrt(1 + (l / knee)^2), linear for the
		// shafts (small l), at most the knee where a ray crosses tens of blocks of lit mist (a uniform glow that veiled the
		// view: Gael, "como un lente empanado")
		if (P.q.w > 0.0) {
			float la = shadeLuma(max(add, 0.0)) / P.q.w;
			add *= rsqrt(1.0 + la * la);
		}
		// (FT2.12, a.z > 0: mcopt.shade.vl.airClamp) on a surface the shadows take out at most the sunlit haze glow added to this
		// pixel above, all of it if the air is all in shadow, and never anything of the surface itself. FT2.11 (a.z 0): at most
		// 70 % of the pixel (airFloor 0.3), so where that glow outshone the surface, toward a sun set behind a mountain, 30 % of it
		// stayed: an orange halo through the mountain (Gael 2026-10-11, a snowy canyon at sunset)
		// (the aerial blend's glow around the sun too, which the air mode's shadows now take out as well: shadeAerialSunGlow; looked up
		// only where the light taken out exceeds the haze's glow, the bound's only use: else lit + add is above the bound anyway)
		float3 loSky = lit * 0.55;
		bool hasTerr = d > 0.0 || vlEdge;
		float3 lo = (airOn && hasTerr) ? lit * P.a.x : loSky;
		if (P.a.z > 0.0 && airOn && hasTerr) {
			lo = max(lit - sunGlow * tv, 0.0);
			if (any(add < -sunGlow * tv)) {
				float3 apG;
				if (vlEdge) {
					apG = shadeAerialSunGlowCold(pNear, skyLut, lutS, f, L) * vlNearW;
					if (!vlFarSky) apG += shadeAerialSunGlowCold(pFar, skyLut, lutS, f, L) * (1.0 - vlNearW);
				} else {
					apG = shadeAerialSunGlowCold(wp, skyLut, lutS, f, L);
				}
				lo = max(lo - apG * (ex * tv), 0.0);
			}
		}
		if (vlEdge && vlFarSky) lo = mix(loSky, lo, vlNearW);
		c = max(lit + add, lo);
	}
	float bloomLum = 0.0; // (fantasy) the bloom's radiance here, for the vignette's coupling below
	if (P.p.y > 0.5) {
		float3 b = float3(bloom.sample(shadeLinearClamp, in.uv).rgb + bloom0.sample(shadeLinearClamp, in.uv).rgb * half(P.q.x)) * P.p.x;
		// fog glow: the haze and the canopy mist both soften what is behind them
		float mSky = L.bloom.z * (0.25 + 0.75 * (1.0 - tv));
		float mTerr = L.bloom.z * (1.0 - shadeLuma(T) * tv);
		float m = L.bloom.x + ((vlEdge && vlFarSky) ? mix(mSky, mTerr, vlNearW) : (d > 0.0 ? mTerr : mSky));
		// End transmission already includes the uncovered sky. Add only its extra glow, without weighting the fog twice.
		if (endTaaDepth && vlEdge && vlFarSky) m = L.bloom.x + mTerr + 0.25 * L.bloom.z * tv * (1.0 - vlNearW);
		bloomLum = shadeLuma(max(b, 0.0));
		if (d > 0.0 && L.dt.z > 0.0) {
			// Fade the low-HDR veil over the stone, keeping the halo where the bloom itself is bright.
			m *= mix(1.0, 0.45 + 0.55 * smoothstep(0.08, 0.35, bloomLum), L.dt.z);
		}
		c = mix(c, b, saturate(m));
	}
	// (#170) the lens flare, on top of the bloom (light the lens itself scatters: neither the haze nor the bloom's weights apply)
	if (P.l.x > 0.0) c += float3(sr.lensFlare.sample(shadeLinearClamp, in.uv).rgb) * P.l.x; // drawn by shade_flare_pass
	// (fantasy style, magic) The glowing mist: light that lives in the AIR between the camera and this pixel. It is added
	// here, once per pixel, after the haze has already fogged the surface (the mist's glow is on top of the air the haze drew)
	// and before the grade (which then shapes it like the rest of the image). It reads no surface normal or block face: it
	// cannot land on geometry, which is what went wrong when the mist glow lived in shadeLit2.
	//
	// The blue motes used to be added here too. They are not any more: they are points of light inside the fog, so the fog's
	// own march (fog.metal fogMoteGlow) finds them and scatters their light, and the fog in front of each one dims it. A mote
	// added to the finished pixel could not be occluded by a bank and never reached the bloom.
	//
	// d > 0: there is a surface here and wp is where the ray stops. The sky (d <= 0) gets no mist: the layer sits at the
	// ground and needs a distance, not a direction to infinity. The glow self-gates on its strength, so with the look's 0
	// (another style, or the profile unset) this costs one compare per pixel.
	if (L.fantasyMagic.y > 0.0 && d > 0.0) {
		c += shadeFantasyMistGlow(wp, f, L) * ex;
	}
	// (fantasy style) The scene grade: teal shadows, magenta midtones, gold highlights (shade_look.metal shadeSceneSplit). It
	// runs HERE, on the exposed scene radiance, before the tone curve: the curve then shapes what it graded, so the gold of the
	// highlights rolls off into the shoulder instead of clipping at white. It is NOT in shadeDisplay (that must stay exactly
	// invertible for the Distant Horizons bridge), and NOT in shadeFinalEncode (that is display space, and the bands would then
	// follow the display's own curve instead of the scene's). The bands are on the exposed luminance, so they follow the display:
	// a mid-grey stays in the midtone band whatever the hour's exposure is.
	//
	// It runs AFTER the bloom, so the halo of a light is graded with the image that made it (the glow of a sunlit wall turns
	// gold with the wall, instead of staying the source's own hue next to a gold wall).
	if (L.fantasyPost.x > 0.0) c = shadeSceneSplit(c, L.fantasyPost.x);
	// (2.0.1 opt) Purkinje, vignette, vibrance in FP16 on Apple9 dual-issue ALUs (luma/ex kept FP32 for debug/threshold precision)
	half3 ch = half3(min(max(c, 0.0), 60000.0));
	half lch = shadeLumaH(ch);
	lum = float(lch) / ex;
	if (lum < 0.04 && L.grade1.w > 0.0) { // (FT2.8, audit idx 39: elsewhere a mix by 0, the same pixel)
		half rods = half((1.0 - smoothstep(0.004, 0.04, lum)) * L.grade1.w);
		if (d > 0.0 && L.dt.z > 0.0) rods *= half(1.0 - saturate(2.0 * L.dt.z));
		// Protect warm torch/lava fringes from scotopic blue-desaturation.
		half warm = saturate((ch.r - ch.b * 1.35h) / max(ch.r, 1e-4h));
		rods *= 1.0h - 0.85h * warm;
		ch = mix(ch, half3(lch) * half3(0.72h, 0.88h, 1.3h), rods);
		lch = shadeLumaH(ch);
	}
	// vignette (sparing what is bright); (2.0.1 opt) sub-bit-exact x^2.4 fit avoids pow(log2+exp2) at full output resolution
	half2 rh = half2((in.uv - 0.5) * float2(float(scene.get_width()) / float(scene.get_height()), 1.0));
	half vx = saturate(length(rh) * 1.25h);
	half vr = (vx * vx) * (0.8h * sqrt(vx) + 0.2h);
	// (fantasy) the vignette spares the bloom: a painted frame's border glows, it does not darken. Where the bloom here stands out
	// against the pixel itself (a lantern in a dark corner, a torch at the edge of the view) the vignette is pulled back, so the
	// glow survives to the edge instead of being cut by the falloff; everywhere else it applies as released.
	// Folded into the 2.0.1 FP16 tail: vigScale scales vr before the falloff, so the shape (and vig, which the vibrance below
	// reuses to keep its luma consistent) is unchanged when the style is off.
	half vigScale = 1.0h;
	if (L.fantasyPost.z > 0.0) {
		half bloomRel = saturate(half(bloomLum) / max(lch, 1e-4h) * 0.5h);
		vigScale = 1.0h - half(L.fantasyPost.z) * bloomRel;
	}
	half vig = 1.0h - half(L.user0.y) * vr * vigScale * (1.0h - 0.5h * saturate(lch - 1.0h)); // (1.1) user0.y: the vignette (0.12 as released)
	ch *= vig;
	// vibrance: saturate the less saturated colours more
	half Y = lch * vig;
	half mx = max(max(ch.r, ch.g), ch.b), mn = min(min(ch.r, ch.g), ch.b);
	half chroma = (mx - mn) / max(mx, 1e-4h);
	ch = max(Y + (ch - Y) * (1.0h + half(L.grade0.z) * (1.0h - saturate(chroma * half(1.0 / 0.6)))), 0.0h);
	return float3(ch);
}

// Smooth, monotonic shadow toe: derivative 1 - exp(-y / phi) is nonnegative. The old -3 exponent reversed the darkest
// tones (a brighter texel could become darker), accentuating fine texture in shadows. Beyond 16 phi the lift rounds away.
static inline float3 shadeBlackFloor(float3 y, float phi) {
	if (phi > 0.0 && any(y < 16.0 * phi)) y += phi * exp(-y / max(phi, 1e-6));
	return y;
}

static inline half3 shadeLinearToSrgbFast(half3 y) {
	half3 hi = 1.055h * exp2(log2(max(y, 1e-6h)) * half(1.0 / 2.4)) - 0.055h;
	return select(hi, y * 12.92h, y <= 0.0031308h);
}

// The SDR display value -> what main stores: black floor, sRGB, triangular dither (+-1 LSB), debug view 4.
template <bool LEAN = false>
static inline float3 shadeFinalEncode(float3 y, float4 position, constant ShadeFinalParams &P, constant ShadeLook &L, float lum) {
	// (fantasy) the shadow toe's lift: grade2.w (the black floor phi) scaled up, so the darkest display value sits at a
	// paint-like grey instead of black. Multiplied rather than replaced so the style composes with the user's own setting,
	// and applied here (not in shadeDisplay) because the black floor is already outside the LDR<->HDR round trip.
	// Upstream's FP16 tail: 1.0 + fantasyPost.y stays exact (it is a small float either way).
	y = shadeBlackFloor(y, L.grade2.w * (1.0 + L.fantasyPost.y));
	half3 yh = half3(saturate(y));
	half3 srgb = shadeLinearToSrgbFast(yh);
	// (2.0.1 opt) single-IGN triangular dither (+-1 LSB, identical PDF with 1 IGN hash instead of 2)
	half n = half(shadeNoise(position.xy, int(P.p.z))) * 2.0h - 1.0h;
	half tri = sign(n) * (1.0h - sqrt(max(1.0h - abs(n), 0.0h)));
	srgb += tri * half(L.output.z / 255.0);
	if (!LEAN && P.p.w == 4.0) srgb = half3(half(saturate(log2(max(lum, 1e-6)) / 16.0 + 0.6))); // debug: luminance (log)
	return float3(saturate(srgb));
}

#define SHADE_FINAL_ARGS ShadeFsOut in [[stage_in]], texture2d<half> scene [[texture(0)]], texture2d<half> bloom [[texture(1)]], \
	depth2d<float> depth [[texture(2)]], texture2d<half> bloom0 [[texture(3)]], texture2d<half> vlT [[texture(4)]], \
	texture2d<half> vlD [[texture(5)]], texture2d<half> taaDepth [[texture(6)]] SHADE_HAND_BIND, constant ShadeFinalParams &P [[buffer(0)]], constant ShadeFrame &f [[buffer(16)]], \
	constant ShadeLook &L [[buffer(17)]], constant ShadeGpu &g [[buffer(18)]], constant ShadeResources &sr [[buffer(19)]], \
	texture2d<half> skyLut [[texture(17)]], sampler lutS [[sampler(13)]]

template <bool DIMS, bool LEAN = false, bool UP4 = false, bool FROXEL = false>
static inline float4 shadeFinalSdr(ShadeFsOut in, texture2d<half> scene, texture2d<half> bloom, depth2d<float> depth, texture2d<half> bloom0,
                                   texture2d<half> vlT, texture2d<half> vlD, texture2d<half> taaDepth SHADE_HAND_PARAM, constant ShadeFinalParams &P, constant ShadeFrame &f,
                                   constant ShadeLook &L, constant ShadeGpu &g, constant ShadeResources &sr,
                                   texture2d<half> skyLut, sampler lutS) {
	float lum;
	float3 c = shadeFinalScene<DIMS, LEAN, UP4, FROXEL>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, lum, skyLut, lutS);
	return float4(shadeFinalEncode<LEAN>(shadeDisplayFinal(c, L), in.position, P, L, lum), 1.0);
}

fragment float4 shade_final(SHADE_FINAL_ARGS) { return shadeFinalSdr<false>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment float4 shade_final_froxel(SHADE_FINAL_ARGS) { return shadeFinalSdr<false, false, false, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment float4 shade_final_dims(SHADE_FINAL_ARGS) { return shadeFinalSdr<true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment float4 shade_final_lean(SHADE_FINAL_ARGS) { return shadeFinalSdr<false, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment float4 shade_final_lean4(SHADE_FINAL_ARGS) { return shadeFinalSdr<false, true, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment float4 shade_final_lean_froxel(SHADE_FINAL_ARGS) { return shadeFinalSdr<false, true, false, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }

// M3 XDR (E23; mcxdr.m composes at present): main gets the same SDR image with alpha 0 (what later draws -- hand, GUI --
// cover gets alpha > 0), the second target the highlights' brightness above it, in linear Rec.709 (>= 0): the SDR curve
// is kept up to a knee (white surfaces at noon, the sky: full-screen brightness stays where it is), and above it the luminance
// rises toward the peak over P.x.w octaves (the sun, glints, lava, torches, bloom cores), in the SDR pixel's own hue.
struct ShadeFinalXdrOut { float4 sdr [[color(0)]]; half4 excess [[color(1)]]; };

template <bool DIMS, bool LEAN = false, bool UP4 = false, bool FROXEL = false>
static inline ShadeFinalXdrOut shadeFinalXdr(ShadeFsOut in, texture2d<half> scene, texture2d<half> bloom, depth2d<float> depth,
                                             texture2d<half> bloom0, texture2d<half> vlT, texture2d<half> vlD, texture2d<half> taaDepth SHADE_HAND_PARAM, constant ShadeFinalParams &P,
                                             constant ShadeFrame &f, constant ShadeLook &L, constant ShadeGpu &g, constant ShadeResources &sr,
                                             texture2d<half> skyLut, sampler lutS) {
	float lum;
	float3 c = shadeFinalScene<DIMS, LEAN, UP4, FROXEL>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, lum, skyLut, lutS);
	float3 y = shadeDisplayFinal(c, L);
	// (FT2.8, audit idx 39) only above the knee with a peak over SDR white: elsewhere h, boost and the excess are 0
	float lc = shadeLuma(c), h = 0.0, boost = 0.0;
	float3 excess = float3(0.0);
	if (lc > P.x.z && P.x.y > 1.0) {
		h = saturate(log2(max(lc, 1e-6) / P.x.z) / P.x.w);
		boost = (P.x.y - 1.0) * h * h * (3.0 - 2.0 * h);
		excess = y / max(shadeLuma(y), 0.05) * boost;
	}
	ShadeFinalXdrOut o;
	o.sdr = float4(shadeFinalEncode<LEAN>(y, in.position, P, L, lum), 0.0);
	if (!LEAN && P.p.w == 8.0) o.sdr = float4(saturate(float3(boost / max(P.x.y - 1.0, 1e-3), h, 0.0)), 0.0); // debug: XDR boost, knee
	o.excess = half4(half3(min(max(excess, 0.0), 60000.0)), 1.0h);
	return o;
}

// Full-scene HDR uses a separate display curve; the SDR curve and its inverse stay
// unchanged for screenshots, vanilla passes and the Distant Horizons bridge.
// P.x = (2, peak, curve b, curve beta); P.a.w = scene exposure multiplier.
static inline float3 shadeFullHdrFromGraded(float3 scene, float3 c0, constant ShadeLook &L, constant ShadeFinalParams &P) {
	float3 c = shadeLottes(c0, float4(L.tonemap.xy, P.x.zw));
	float3 y = max(shadeRows(L.gradeOut, c), 0.0);
	y = max(y * L.grade3.rgb + L.grade2.rgb, 0.0);
	y = shadeHueKeep(c0, y, L.lookEm.y, P.x.y, scene); // (grade.hueKeep) scales with peak cap in full-HDR
	y = shadeBlackFloor(y, L.grade2.w);
	// Hue-preserving peak bound after grading; never independently clip colour channels.
	return y / max(1.0, max(max(y.r, y.g), y.b) / P.x.y);
}

static inline float3 shadeFullHdr(float3 scene, constant ShadeLook &L, constant ShadeFinalParams &P) {
	float3 c0 = max(shadeRows(L.gradeIn, max(scene * P.a.w, 0.0)), 0.0);
	return shadeFullHdrFromGraded(scene, c0, L, P);
}

template <bool DIMS, bool LEAN = false, bool UP4 = false, bool FROXEL = false>
static inline ShadeFinalXdrOut shadeFinalHdr(ShadeFsOut in, texture2d<half> scene, texture2d<half> bloom, depth2d<float> depth,
                                             texture2d<half> bloom0, texture2d<half> vlT, texture2d<half> vlD, texture2d<half> taaDepth SHADE_HAND_PARAM,
                                             constant ShadeFinalParams &P, constant ShadeFrame &f, constant ShadeLook &L,
                                             constant ShadeGpu &g, constant ShadeResources &sr,
                                             texture2d<half> skyLut, sampler lutS) {
	float lum;
	float3 c = shadeFinalScene<DIMS, LEAN, UP4, FROXEL>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, lum, skyLut, lutS);
	float3 c0 = max(shadeRows(L.gradeIn, max(c, 0.0)), 0.0); // shared across SDR + full-HDR (saves 2x 3x3 gradeIn)
	float3 ySdr = shadeHueKeep(c0, shadeDisplayCore(c0, L), L.lookEm.y, 1.0, c);
	ShadeFinalXdrOut o;
	// Compatibility image, with alpha reserved for subsequent hand/HUD coverage.
	o.sdr = float4(shadeFinalEncode<LEAN>(ySdr, in.position, P, L, lum), 0.0);
	// Unlike the highlights mode, this is the complete display-linear world image.
	o.excess = half4(half3(shadeFullHdrFromGraded(c, c0 * P.a.w, L, P)), 1.0h);
	return o;
}

fragment ShadeFinalXdrOut shade_final_hdr(SHADE_FINAL_ARGS) { return shadeFinalHdr<false>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_hdr_froxel(SHADE_FINAL_ARGS) { return shadeFinalHdr<false, false, false, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_hdr_dims(SHADE_FINAL_ARGS) { return shadeFinalHdr<true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_hdr_lean(SHADE_FINAL_ARGS) { return shadeFinalHdr<false, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_hdr_lean4(SHADE_FINAL_ARGS) { return shadeFinalHdr<false, true, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_hdr_lean_froxel(SHADE_FINAL_ARGS) { return shadeFinalHdr<false, true, false, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }

fragment ShadeFinalXdrOut shade_final_xdr(SHADE_FINAL_ARGS) { return shadeFinalXdr<false>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_xdr_froxel(SHADE_FINAL_ARGS) { return shadeFinalXdr<false, false, false, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_xdr_dims(SHADE_FINAL_ARGS) { return shadeFinalXdr<true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_xdr_lean(SHADE_FINAL_ARGS) { return shadeFinalXdr<false, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_xdr_lean4(SHADE_FINAL_ARGS) { return shadeFinalXdr<false, true, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }
fragment ShadeFinalXdrOut shade_final_xdr_lean_froxel(SHADE_FINAL_ARGS) { return shadeFinalXdr<false, true, false, true>(in, scene, bloom, depth, bloom0, vlT, vlD, taaDepth SHADE_HAND_ARG, P, f, L, g, sr, skyLut, lutS); }

// ---- bridge for mods that draw display-referred colours over the HDR world (Distant Horizons) ---------------------------
fragment float4 shade_bridge_encode(ShadeFsOut in [[stage_in]], texture2d<half> scene [[texture(0)]], constant ShadeLook &L [[buffer(17)]]) {
	float3 c = float3(scene.read(uint2(in.position.xy)).rgb);
	return float4(shadeLinearToSrgbExact(saturate(shadeDisplay(c, L))), 1.0);
}

// The HDR value stays where the mod left the bridge's value untouched (within 1.5 LSB of what encode wrote); elsewhere the
// mod's colour comes in through the inverse display transform, like any unshaded pipeline's.
fragment float4 shade_bridge_decode(ShadeFsOut in [[stage_in]], float4 hdr [[color(0)]], texture2d<half> ldr [[texture(0)]],
                                    constant ShadeLook &L [[buffer(17)]]) {
	float3 now = float3(ldr.read(uint2(in.position.xy)).rgb);
	float3 was = round(shadeLinearToSrgbExact(saturate(shadeDisplay(hdr.rgb, L))) * 255.0) / 255.0;
	if (all(abs(now - was) < 1.5 / 255.0)) return hdr;
	return float4(shadeLdrToHdr(now, L), hdr.a);
}

// ---- auto-exposure (E20) -------------------------------------------------------------------------------------------------
#define SHADE_HIST_MIN -14.0
#define SHADE_HIST_MAX 8.0

kernel void shade_histogram(texture2d<half> src [[texture(0)]], device ShadeGpu &g [[buffer(18)]], uint2 id [[thread_position_in_grid]],
                            uint lid [[thread_index_in_threadgroup]]) {
	threadgroup atomic_uint bins[64];
	if (lid < 64) atomic_store_explicit(&bins[lid], 0u, memory_order_relaxed);
	threadgroup_barrier(mem_flags::mem_threadgroup);
	uint w = src.get_width(), h = src.get_height();
	// (2.0.1 opt) 2x2 rotating strided grid dispatched at ((w+1)/2, (h+1)/2) + log2 subtraction instead of division per thread
	uint phase = uint(g.scene.w) & 3u;
	uint2 p = id * 2u + uint2(phase & 1u, (phase >> 1u) & 1u);
	if (p.x < w && p.y < h) {
		float logEx = log2(max(g.exposure.x, 1e-6));
		float logLum = log2(max(float(shadeLumaH(src.read(p).rgb)), 1e-7)) - logEx;
		float t = (logLum - SHADE_HIST_MIN) * (1.0 / (SHADE_HIST_MAX - SHADE_HIST_MIN));
		uint bin = uint(clamp(t * 64.0, 0.0, 63.0));
		float2 r = (float2(p) + 0.5) / float2(w, h) - 0.5;
		float weight = exp(-dot(r, r) * (1.0 / 0.3));
		// (FT2.8, audit idx 53: no "hand's corner" de-weight: in GL row order r.y > 0.2 is the TOP right, usually sky, and the hand is
		// drawn after the final pass, never in this image)
		atomic_fetch_add_explicit(&bins[bin], uint(weight * 16.0 + 0.5), memory_order_relaxed);
	}
	threadgroup_barrier(mem_flags::mem_threadgroup);
	if (lid < 64) {
		uint v = atomic_load_explicit(&bins[lid], memory_order_relaxed);
		if (v != 0) atomic_fetch_add_explicit((device atomic_uint *)&g.histogram[lid], v, memory_order_relaxed);
	}
}

// (#170) The lens effects' lights, once a frame before the final pass (one thread; the final pass only reads
// the result: a read of the same point in every pixel stalled each SIMD group on the texture, +0.35 ms at 1440p). For the sun
// and the moon: where the disc is on screen, how much of it is sky (empty depth: leaves or a fence edge in front fade the
// flare instead of switching it, and a lantern, lava or a lit wall drawn where a hidden light sits is bright but not sky), and
// how bright the scene is there (exposed) and its colour. Clouds are not in the depth: their dimming of the disc is what hides
// the light behind them. Blocks that write depth hide it too, glass included (a known limit). The visibility and the colour
// ease toward the new values, in time (not frames): in over ~110 ms, out over ~45 ms, so jitter and swaying leaves don't
// flicker it and a light that disappears goes quickly; the position never lags (the ghosts stay on the light while the camera
// turns). The colour only follows a light bright enough to show it (a hidden one keeps its last).
// p0: xy the live render size of depth, z the sun's luminance for a full flare (the moon's is a quarter), w 1 when depth is
// this frame's jittered raster (TAAU; the scene point of resolved uv s is at s + jitter / 2 there, as in the final pass).
// p1: x the easing's share this frame when rising, y when falling, z 1 = start afresh (first frame, a pause, a teleport).
// The disc is sampled where it is, whatever the render scale and the FOV: 25 taps over the projected disc of angular radius
// discR (1 at the centre, 8 at 0.447 and 16 at 0.825 of the radius: the centres of equal areas; turned 0.2 rad so a block's
// straight edge crosses them one at a time), each the 2x2 depth texels around it, taps outside the frame skipped. Measured
// offline against a dense reference (lab tool of #170, synthetic edges, occluders, openings, swaying leaves; 720..1440 rows,
// FOV 70/90): mean error 0.02..0.05 of the disc's area, against 0.24..0.71 for the first design's 5x5 texels at the centre
// (which saw a sixth to a third of the radius, and changed with the render scale). The brightness is the scene's at the taps,
// see below: the disc's own light wherever it shows, so the sky share is the only thing that counts the cover (a leaf's dark
// texels don't dim it a second time; a cloud in front, which the depth can't see, does).
// thr: the exposed luminance for the whole reflections (x); thrG: the sun glare's own (glareVis, eased in and out the same way:
// Natural's disc is dimmer at a low sun, see ShadePost NATURAL_THRESHOLD).
static float4 shadeFlareLight(texture2d<half> scene, depth2d<float> depth, float3 dir, float thr, float thrG, float4 p0, float4 p1, float4 prev,
                              thread float4 &col, thread float &skyOut, thread float &glareVis, constant ShadeFrame &f,
                              constant ShadeLook &L, float discR) {
	bool reset = p1.z > 0.5;
	float4 clip = f.viewProj * float4(dir, 0.0);
	// behind the camera or below the horizon: off at once, the glare with the reflections (left as it was, it came back at its
	// old strength when the light re-entered the frame while the reflections faded in)
	if (dir.y < -0.05 || clip.w <= 1e-4) {
		glareVis = 0.0;
		return float4(0.0);
	}
	float2 s = (clip.xy / clip.w - f.jitter.xy) * 0.5 + 0.5; // the resolved image's position; GL row order (shade_fs_vs)
	float vis = 0.0, vg = 0.0, y = 0.0;
	if (all(s >= 0.0) && all(s <= 1.0)) {
		float2 dsize = p0.x > 0.0 ? p0.xy : float2(depth.get_width(), depth.get_height());
		float2 ds = (p0.w > 0.5 ? s + 0.5 * f.jitter.xy : s) * dsize;
		constexpr sampler lin(filter::linear, address::clamp_to_edge);
		float sky = 0.0;
		float3 rgb = float3(0.0);
		// the disc's radius in depth texels: a direction discR off dir, projected
		float3 side = normalize(abs(dir.y) < 0.99 ? cross(dir, float3(0.0, 1.0, 0.0)) : cross(dir, float3(1.0, 0.0, 0.0)));
		float4 c2 = f.viewProj * float4(normalize(dir + side * tan(discR)), 0.0);
		float2 s2 = (c2.xy / max(c2.w, 1e-4) - f.jitter.xy) * 0.5 + 0.5;
		float R = max(length((s2 - s) * dsize), 1.0);
		// each tap gathers the 2x2 texels around it (100 depth samples for 25 reads: half the noise under foliage)
		constexpr sampler pt(coord::normalized, filter::nearest, address::clamp_to_edge);
		float2 inv = 1.0 / float2(depth.get_width(), depth.get_height());
		// the sky's disc darkens toward its limb (shade_m2: I = 1 - u (1 - mu) - v (1 - mu)^2), so the brightness is read where it
		// is steady: the taps of the centre and the inner ring that are wholly sky (a tap half on a leaf or a ridge would mix
		// its colour in), divided by the limb's darkening there; the outer ring's only when the disc's edge alone shows. How
		// much of the disc shows is the sky share alone (applied once). Taps outside the frame count for neither: the frame's
		// edge already fades the flare out (Minecraft's own sun texture, user4.y, has no limb)
		bool limb = L.user4.y < 0.5;
		float3 cIn = float3(0.0), cOut = float3(0.0), cAny = float3(0.0);
		float nIn = 0.0, nOut = 0.0, nAny = 0.0, inFrame = 0.0;
		for (int i = 0; i < 25; i++) {
			float rad = i == 0 ? 0.0 : i < 9 ? 0.447 : 0.825;
			float ang = 0.2 + (i < 9 ? float(i - 1) * (6.2831853 / 8.0) : (float(i - 9) + 0.5) * (6.2831853 / 16.0));
			float2 o = R * rad * float2(cos(ang), sin(ang));
			float2 t = ds + o;
			if (any(t < 1.0) || any(t > dsize - 1.0)) continue;
			inFrame += 1.0;
			float4 d4 = depth.gather(pt, t * inv);
			float open = dot(float4(d4 <= 0.0), float4(0.25));
			if (open > 0.0) {
				sky += open;
				float m1 = 1.0 - sqrt(1.0 - rad * rad);
				float3 I = limb ? 1.0 - float3(0.40, 0.55, 0.70) * m1 - float3(0.25, 0.20, 0.12) * (m1 * m1) : float3(1.0);
				float3 c = float3(scene.sample(lin, s + o / dsize, level(0.0)).rgb);
				c /= I;
				if (open > 0.99) {
					if (i < 9) { cIn += c; nIn += 1.0; } else { cOut += c; nOut += 1.0; }
				}
				cAny += c * open;
				nAny += open;
			}
		}
		rgb = nIn > 0.0 ? cIn / nIn : nOut > 0.0 ? cOut / nOut : cAny / max(nAny, 1e-4);
		sky /= max(inFrame, 1.0); // the share of the taps in the frame
		skyOut = reset ? sky : mix(skyOut, sky, sky > skyOut ? p1.x : p1.y); // the star's partial-cover response
		sky = smoothstep(0.3, 0.9, sky);
		y = shadeLuma(rgb);
		float2 e = min(s, 1.0 - s); // fades in from half the threshold to twice it, and out toward the frame's edge
		float seen = sky * smoothstep(0.0, 0.08, min(e.x, e.y));
		vis = seen * smoothstep(0.5 * thr, 2.0 * thr, y);
		vg = seen * smoothstep(0.5 * thrG, 2.0 * thrG, y);
		if (y > 0.5 * min(thr, thrG) && sky > 0.5) {
			float3 cn = clamp(rgb / max(y, 1e-4), 0.0, 3.0);
			col.rgb = reset || col.w < 0.5 ? cn : mix(col.rgb, cn, p1.x);
			col.w = 1.0;
		}
	}
	float pv = reset ? vis : clamp(prev.x, 0.0, 1.0);
	vis = mix(pv, vis, vis > pv ? p1.x : p1.y);
	float pg = reset ? vg : clamp(glareVis, 0.0, 1.0);
	vg = mix(pg, vg, vg > pg ? p1.x : p1.y);
	glareVis = vg < 0.002 ? 0.0 : vg;
	if (col.w < 0.5) col = float4(1.0, 1.0, 1.0, 1.0);
	// every look is scaled by y: with no tap open (the disc wholly covered for a frame, or the light out of the frame) the last
	// lit brightness is kept, so the looks fade out with vis instead of vanishing that frame
	if (y <= 0.0 && !reset) y = prev.y;
	return float4(vis < 0.002 ? 0.0 : vis, min(y, 100.0), s);
}
struct ShadeFlareVisParams { float4 p0; float4 p1; float4 p2; };
// P.p1.w: 1 when the moon is measured (the ghosts or the ring are on: the sun glare is the sun's only). P.p2.x: the sun glare's
// threshold (its style's), yzw 0.
// g.sh[2]: x the sky's share around the sun (eased: the sun glare's partial-cover response), y the sun glare's visibility, zw 0.
kernel void shade_flare_vis(texture2d<half> scene [[texture(0)]], depth2d<float> depth [[texture(1)]],
                            constant ShadeFlareVisParams &P [[buffer(0)]], constant ShadeFrame &f [[buffer(16)]],
                            constant ShadeLook &L [[buffer(17)]], device ShadeGpu &g [[buffer(18)]], uint id [[thread_position_in_grid]]) {
	if (id != 0) return;
	// the Overworld's air only: in powder snow or lava the final pass paints the medium over the scene, and under water the
	// surface's own refraction and fog are the look
	bool on = f.flags.x == SHADE_DIM_OVERWORLD && f.flags.y == 0 && !SHADE_CAMERA_UNDERWATER(f);
	bool reset = P.p1.z > 0.5;
	float4 cs = reset ? float4(0.0) : g.sh[0], cm = reset ? float4(0.0) : g.sh[1];
	float skyS = g.sh[2].x, skyM = 0.0, glareS = reset ? 0.0 : g.sh[2].y, glareM = 0.0;
	float sunR = L.sunGeom.y > 0.0 ? L.sunGeom.y : SHADE_SUN_RADIUS, moonR = L.sunGeom.z > 0.0 ? L.sunGeom.z : SHADE_SUN_RADIUS;
	g.sunAtCamera = on ? shadeFlareLight(scene, depth, f.sunDirWorld.xyz, P.p0.z, P.p2.x, P.p0, P.p1, g.sunAtCamera, cs, skyS, glareS, f, L, sunR)
		: float4(0.0);
	if (!on) glareS = 0.0;
	g.moonAtCamera = on && P.p1.w > 0.5
		? shadeFlareLight(scene, depth, f.moonDirWorld.xyz, 0.25 * P.p0.z, 0.25 * P.p0.z, P.p0, P.p1, g.moonAtCamera, cm, skyM, glareM, f, L, moonR)
		: float4(0.0);
	g.sh[0] = cs;
	g.sh[1] = cm;
	g.sh[2] = float4(skyS, glareS, 0.0, 0.0);
}

kernel void shade_exposure(device ShadeGpu &g [[buffer(18)]], constant ShadeLook &L [[buffer(17)]], uint id [[thread_position_in_grid]]) {
	if (id != 0) return;
	float total = 0.0;
	for (int i = 0; i < 64; i++) total += float(g.histogram[i]);
	float logRef = log2(max(L.exposureRef.x, 1e-6)) + L.grade0.x;
	float target = logRef;
	float mean = g.scene.x;
	if (total > 0.0) {
		// Current meters the 40th..92nd percentiles. Natural includes more bright window detail,
		// still ignoring the brightest 2% (sun/small emissives) and the darkest pockets.
		float upper = L.user3.x > 0.0 ? mix(0.92, 0.98, min(L.user3.x, 1.0)) : 0.92;
		float lo = total * 0.40, hi = total * upper, acc = 0.0, sum = 0.0, wsum = 0.0;
		for (int i = 0; i < 64; i++) {
			float n = float(g.histogram[i]);
			float a = max(lo - acc, 0.0), b = min(hi - acc, n);
			float take = max(b - a, 0.0);
			float l = SHADE_HIST_MIN + (float(i) + 0.5) / 64.0 * (SHADE_HIST_MAX - SHADE_HIST_MIN);
			sum += take * l;
			wsum += take;
			acc += n;
		}
		if (wsum > 0.0) mean = sum / wsum;
		float metered = log2(max(L.exposureRef.z, 1e-4)) - mean;
		float lambda = L.exposureRef.y;
		target = lambda * metered + (1.0 - lambda) * logRef;
		target = clamp(target, logRef - L.exposureCfg.x, logRef + L.exposureCfg.y);
	}
	float now = log2(max(g.exposure.x, 1e-6));
	float next;
	if (L.exposureRef.w > 0.5 || !(now > -30.0 && now < 30.0)) {
		next = target;
	} else {
		float tau = target > now ? L.exposureCfg.z : L.exposureCfg.w;
		next = now + (target - now) * (1.0 - exp(-L.dt.x / max(tau, 1e-3)));
	}
	g.exposure = float4(exp2(next), exp2(target), g.exposure.x, next);
	g.scene.x = mean;
	g.scene.w += 1.0;
	for (int i = 0; i < 64; i++) g.histogram[i] = 0u;
}

// ---- the Milky Way (E04), baked once into an equirectangular texture in galactic longitude/latitude ---------------------
static float shadeValueNoise(float3 x, uint salt) {
	float3 i = floor(x), fr = x - i;
	float3 u = fr * fr * (3.0 - 2.0 * fr);
	int3 c = int3(i);
	float n000 = shadeHash01(shadeHash3(c, salt)), n100 = shadeHash01(shadeHash3(c + int3(1, 0, 0), salt));
	float n010 = shadeHash01(shadeHash3(c + int3(0, 1, 0), salt)), n110 = shadeHash01(shadeHash3(c + int3(1, 1, 0), salt));
	float n001 = shadeHash01(shadeHash3(c + int3(0, 0, 1), salt)), n101 = shadeHash01(shadeHash3(c + int3(1, 0, 1), salt));
	float n011 = shadeHash01(shadeHash3(c + int3(0, 1, 1), salt)), n111 = shadeHash01(shadeHash3(c + int3(1, 1, 1), salt));
	return mix(mix(mix(n000, n100, u.x), mix(n010, n110, u.x), u.y), mix(mix(n001, n101, u.x), mix(n011, n111, u.x), u.y), u.z);
}
static float shadeFbm(float3 x, int octaves, uint salt) {
	float s = 0.0, a = 0.5, n = 0.0;
	for (int i = 0; i < octaves; i++) {
		s += a * shadeValueNoise(x, salt + uint(i) * 101u);
		n += a;
		x = x * 2.03 + 17.1;
		a *= 0.5;
	}
	return s / n;
}

// fil, grain: (Milky Way dust, mcopt.shade.milkyWayDust) the strength of the fine dust below and of its mottling, for the
// texture of twice the size; hues: (mcopt.shade.milkyWayHues) how far the colours go toward the second set below. All 0: the
// texture as released.
static half4 shadeMilkyWayBake(float2 uv, float fil, float grain, float hues) {
	float lon = (uv.x - 0.5) * 6.2831853, lat = (uv.y - 0.5) * 3.1415927;
	float3 dir = float3(cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat));
	float lc = abs(lon);                       // angle to the galactic centre (at lon 0)
	float l = lc * 57.29578;
	// Domain-warped galactic coordinates for organic star clouds and an irregular Great Rift dust lane (0 ms runtime cost: baked once at startup)
	float3 warp = float3(shadeFbm(dir * 3.5, 3, 41u), shadeFbm(dir * 3.5 + 4.2, 3, 53u), shadeFbm(dir * 3.5 + 8.7, 3, 67u)) - 0.5;
	float3 wdir = normalize(dir + warp * 0.22);
	float bWarp = abs(lat * 57.29578 + warp.z * 7.0);
	float starClouds = 0.35 + 0.95 * pow(shadeFbm(wdir * 6.5, 4, 11u), 1.35);
	float fineWisps = 0.70 + 0.60 * shadeFbm(wdir * 18.0, 3, 37u);
	float bandW = 4.2 + 5.0 * pow(cos(lon * 0.5), 2.0);
	float disc = exp(-bWarp / bandW) * starClouds * fineWisps;
	float bulgeShape = exp(-(l * l / 420.0 + bWarp * bWarp / 75.0));
	float bulge = 1.45 * bulgeShape * (0.55 + 0.90 * shadeFbm(wdir * 8.0, 4, 79u));
	float riftLat = lat * 57.29578 + (shadeFbm(dir * 4.5, 3, 23u) - 0.5) * 6.5;
	float rift = exp(-abs(riftLat) / 2.8) * smoothstep(0.32, 0.72, shadeFbm(wdir * 11.0, 4, 29u));
	float darkTendrils = exp(-bWarp / 7.5) * smoothstep(0.56, 0.84, shadeFbm(wdir * 16.0, 3, 97u)) * 0.45;
	float dust = clamp(1.0 - 0.82 * rift - darkTendrils, 0.14, 1.0);
	float clouds = 0.42 * pow(shadeFbm(wdir * 34.0, 3, 61u), 3.2) * exp(-bWarp / 9.5) * dust;
	float v = (disc + bulge) * dust + clouds;
	float streaks = 0.0;
	if (fil > 0.0) {
		// (Milky Way dust) Fine dust over the band, up to 21 degrees from its plane: five layers of dark streaks, each at
		// its own angle to the band (6, 36, -29, 62 and -57 degrees) and living in its own patches, so that the direction
		// changes from place to place and the layers cross where their patches meet; each streak three times as long as
		// it is wide, broken along its length, wider here and narrower there; then two scales of soft mottling. A tenth of
		// the light at most (fil 0.13), around the same mean (0.27: the streaks' own, weighted by the band's light), so the band is
		// as bright as it was. All of it is paid here, once: the sky pass reads the texture as before.
		// Longitude has a seam, so toward the anticentre the same layers are measured from there and blended in.
		float inBand = 1.0 - smoothstep(0.10, 0.36, abs(dir.z));
		float far = smoothstep(1.7, 2.6, lc);
		float lon2 = lon - (lon > 0.0 ? 3.1415927 : -3.1415927);
		float2 bend = (float2(shadeFbm(dir * 8.0 + 1.7, 2, 311u), shadeFbm(dir * 8.0 + 5.9, 2, 331u)) - 0.5) * 0.06;
		for (int i = 0; i < 5; i++) {
			uint s = 131u + uint(i) * 977u;
			float3 off = float3(3.1, 7.7, 1.3) * float(i + 1);
			float ang = (i == 0 ? 0.10 : i == 1 ? 0.62 : i == 2 ? -0.50 : i == 3 ? 1.08 : -1.00);
			float fx = i == 0 ? 9.0 : i == 1 ? 13.0 : i == 2 ? 11.0 : i == 3 ? 16.0 : 15.0;
			float fz = fx * (i == 0 ? 3.4 : i == 1 ? 3.0 : i == 2 ? 3.2 : i == 3 ? 2.6 : 2.8);
			float ca = cos(ang), sa = sin(ang);
			float2 p1 = float2(lon, lat) + bend, p2 = float2(lon2, lat) + bend;
			float3 q1 = float3((p1.x * ca + p1.y * sa) * fx, (p1.y * ca - p1.x * sa) * fz, off.x);
			float3 q2 = float3((p2.x * ca + p2.y * sa) * fx, (p2.y * ca - p2.x * sa) * fz, off.y + 40.0);
			float n = mix(shadeFbm(q1, 4, s + 31u), shadeFbm(q2, 4, s + 31u), far);
			float cut = mix(shadeFbm(q1 * float3(2.3, 0.9, 1.0) + 4.0, 2, s + 71u), shadeFbm(q2 * float3(2.3, 0.9, 1.0) + 4.0, 2, s + 71u), far);
			float width = shadeFbm(dir * 7.0 + off, 2, s + 53u);
			float f = smoothstep(0.47 - 0.10 * width, 0.72, n) * (0.40 + 0.60 * smoothstep(0.34, 0.62, cut));
			float region = smoothstep(0.44, 0.66, shadeFbm(dir * 3.2 + off.zxy * 1.7, 3, s + 97u));
			streaks += (1.0 - streaks) * f * region;
		}
		float fineGrain = shadeFbm(dir * 55.0, 2, 201u) - 0.5;
		float puff = shadeFbm(dir * 13.0 + 6.1, 3, 223u) - 0.5;
		v *= 1.0 + inBand * (grain * (2.0 * fineGrain + 1.6 * puff) - fil * (streaks - 0.27));
	}
	float3 col = mix(float3(1.00, 0.86, 0.68), float3(0.68, 0.80, 1.00), smoothstep(0.0, 65.0, l));
	col = mix(col, float3(0.84, 0.88, 1.00), saturate(bWarp / 14.0) * 0.45);
	if (hues > 0.0) {
		// (Milky Way hues) A little more variety of colour along the band, at the same light: a warm white core, lightly
		// golden; a bluish grey middle; muted blue-violet ends; the dust a touch browner; and a slow drift between warmer
		// and cooler patches. The targets are written as the colours wanted on the screen divided by the tint that
		// shade_m2.metal shadeMilkyWay applies to this texture, and brought to the released colour's luminance.
		const float3 Y = float3(0.2126, 0.7152, 0.0722);
		float3 c2 = mix(float3(0.957, 0.875, 0.847), float3(0.935, 0.788, 0.847), max(smoothstep(55.0, 140.0, l), saturate(bWarp / 18.0) * 0.7));
		c2 = mix(c2, float3(0.88, 0.885, 0.80), bulgeShape);
		c2 *= mix(float3(1.0), float3(1.12, 0.96, 0.78), saturate((1.0 - dust) * 1.2 + fil * 3.0 * streaks));
		c2 *= 1.0 + 0.22 * (shadeFbm(dir * 9.0 + 2.2, 3, 211u) - 0.5) * float3(1.0, 0.0, -1.0);
		c2 *= dot(col, Y) / dot(c2, Y);
		col = mix(col, c2, hues);
	}
	// alpha (M3): a tileable fbm over the texture for the sky effects (shade_dims.metal shadeDimsNoise: aurora, End nebula
	// and beams, Nether fog, media), so they need no texture of their own
	return half4(half3(col * v * 0.036), half(shadeDimsBakeNoise(uv)));
}
fragment half4 shade_milkyway_bake(ShadeFsOut in [[stage_in]]) { return shadeMilkyWayBake(in.uv, 0.0, 0.0, 0.0); }
// (Milky Way dust, Milky Way hues) shade_milkyway_bake_<dust>_<hues>, the settings' values (ShadePost.milkyWay)
fragment half4 shade_milkyway_bake_13_0(ShadeFsOut in [[stage_in]]) { return shadeMilkyWayBake(in.uv, 0.13, 0.06, 0.0); }
fragment half4 shade_milkyway_bake_20_0(ShadeFsOut in [[stage_in]]) { return shadeMilkyWayBake(in.uv, 0.20, 0.08, 0.0); }
fragment half4 shade_milkyway_bake_0_50(ShadeFsOut in [[stage_in]]) { return shadeMilkyWayBake(in.uv, 0.0, 0.0, 0.5); }
fragment half4 shade_milkyway_bake_13_50(ShadeFsOut in [[stage_in]]) { return shadeMilkyWayBake(in.uv, 0.13, 0.06, 0.5); }
fragment half4 shade_milkyway_bake_20_50(ShadeFsOut in [[stage_in]]) { return shadeMilkyWayBake(in.uv, 0.20, 0.08, 0.5); }
fragment half4 shade_milkyway_bake_0_100(ShadeFsOut in [[stage_in]]) { return shadeMilkyWayBake(in.uv, 0.0, 0.0, 1.0); }
fragment half4 shade_milkyway_bake_13_100(ShadeFsOut in [[stage_in]]) { return shadeMilkyWayBake(in.uv, 0.13, 0.06, 1.0); }
fragment half4 shade_milkyway_bake_20_100(ShadeFsOut in [[stage_in]]) { return shadeMilkyWayBake(in.uv, 0.20, 0.08, 1.0); }

// ---- output resolution (2026-10-09, ShadeOutput) -------------------------------------------------------------------------
// The final pass's image at the chosen output size (display-referred RGBA8, the same encoding as the window's target) -> the
// window: Catmull-Rom from 5 bilinear reads (the 9-tap trick with the corner taps dropped, after Matt Pettineo's gist, MIT, as
// taa.metal's history fetch), clamped to the range of the 2x2 texels around (no ringing at hard edges: block outlines, the
// sun's disc), then a contrast-limited sharpen over the 4 neighbouring texels (like shadeSharpen: less where the contrast is
// already high, never past the neighbourhood). P.x: sharpen amount; alpha (XDR: 0, the hand and GUI draw over it) passes through.
fragment float4 shade_upscale(ShadeFsOut in [[stage_in]], texture2d<float> src [[texture(0)]], constant float4 &P [[buffer(0)]]) {
	float2 size = float2(src.get_width(), src.get_height()), inv = 1.0 / size;
	float2 sp = in.uv * size;
	float2 t1 = floor(sp - 0.5) + 0.5;
	float2 fr = sp - t1;
	float2 w0 = fr * (-0.5 + fr * (1.0 - 0.5 * fr));
	float2 w1 = 1.0 + fr * fr * (-2.5 + 1.5 * fr);
	float2 w2 = fr * (0.5 + fr * (2.0 - 1.5 * fr));
	float2 w3 = fr * fr * (-0.5 + 0.5 * fr);
	float2 w12 = w1 + w2;
	float2 t0 = (t1 - 1.0) * inv, t3 = (t1 + 2.0) * inv, t12 = (t1 + w2 / w12) * inv;
	float4 a = src.sample(shadeLinearClamp, float2(t12.x, t0.y)), b = src.sample(shadeLinearClamp, float2(t0.x, t12.y));
	float4 c = src.sample(shadeLinearClamp, t12), d = src.sample(shadeLinearClamp, float2(t3.x, t12.y));
	float4 e = src.sample(shadeLinearClamp, float2(t12.x, t3.y));
	float wa = w12.x * w0.y, wb = w0.x * w12.y, wc = w12.x * w12.y, wd = w3.x * w12.y, we = w12.x * w3.y;
	float3 cr = (a.rgb * wa + b.rgb * wb + c.rgb * wc + d.rgb * wd + e.rgb * we) / (wa + wb + wc + wd + we);
	// the 2x2 texels around this pixel: the range the result may span
	float2 base = t1 * inv;
	float3 q0 = src.sample(shadeLinearClamp, base).rgb, q1 = src.sample(shadeLinearClamp, base + float2(inv.x, 0.0)).rgb;
	float3 q2 = src.sample(shadeLinearClamp, base + float2(0.0, inv.y)).rgb, q3 = src.sample(shadeLinearClamp, base + inv).rgb;
	float3 lo = min(min(q0, q1), min(q2, q3)), hi = max(max(q0, q1), max(q2, q3));
	cr = clamp(cr, lo, hi);
	// contrast-limited sharpen against the 4-neighbour mean one source texel away
	float3 n = src.sample(shadeLinearClamp, in.uv + float2(0.0, inv.y)).rgb, s = src.sample(shadeLinearClamp, in.uv - float2(0.0, inv.y)).rgb;
	float3 ea = src.sample(shadeLinearClamp, in.uv + float2(inv.x, 0.0)).rgb, wv = src.sample(shadeLinearClamp, in.uv - float2(inv.x, 0.0)).rgb;
	float3 nlo = min(lo, min(min(n, s), min(ea, wv))), nhi = max(hi, max(max(n, s), max(ea, wv)));
	float range = dot(nhi - nlo, float3(0.2126, 0.7152, 0.0722)) / max(dot(nhi, float3(0.2126, 0.7152, 0.0722)), 0.02);
	float k = P.x * 2.0 * (1.0 - smoothstep(0.15, 0.9, range));
	float3 o = clamp(cr + (cr - (n + s + ea + wv) * 0.25) * k, nlo, nhi);
	return float4(o, c.a);
}
