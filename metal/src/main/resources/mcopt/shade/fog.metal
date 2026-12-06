// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Cloudlike fog (mcopt.metal.shade.fog, resources/mcopt/shade/fog.metal). The medium's density is the CUMULUS DENSITY
// FUNCTION ITSELF (clouds.metal cloudDensity), moved from the sky's cloud slab down to a band over the valleys: the same
// weather-map cells with their `core` falloff, the same egg-shaped vertical profile (flattened with the cloud type), the same
// billow and detail erosion weighted by how thin the medium is there, the same edge sharpening with height. The light is the
// cloud module's scattering model. That is deliberate: two rounds of a hand-rolled density that merely resembled clouds both
// read as haze, because the cloud look is not "noise in the air" - it is this specific construction.
//
// The one thing that had to change is the weather map's FREQUENCY. It is 8 blocks per texel with cells ~250 blocks wide, so
// across a fog band it is nearly constant (that is why an earlier version discarded it). Sampled at 8x its frequency its cells
// are ~31 blocks: fog-sized, and still coherent from cell to cell, which is what gives a valley a few distinct banks instead
// of uniform noise. fogParams.noise.x carries that multiplier.
//
// Why this is a pass of its own rather than more code in the VL air march (vl.metal): that march runs at
// max(VlConfig.SCALE, 540 / height) because it is designed for shafts hundreds of blocks away, and its medium is shared with
// those shafts. Fog the player stands in wants its own resolution, its own history and its own density knob.
//
// Pipeline (native/mc_fog.m), mirroring VL's:
//   march   (fog res, RGBA16F: rgb in-scatter before exposure, a = transmittance)
//     -> temporal (fog res, history ping-pong; reprojected through depth, clamped to the neighbourhood)
//     -> composite (full res, onto the HDR world target in place: scene * T + S)
//
// scene * T + S is exactly what the VL fold applies later to the same target, so the two compose in either order and the
// final pass grades one already-fogged scene. That is why this module needs no slot in ShadePost.setVolumetric.
//
// Bindings: 0 FogParams, 0 the depth (march/temporal), 1 the cloud weather map, 1 the history (temporal), 2 the cloud 3D noise;
// 16 ShadeFrame, 17 ShadeLook. Everything is gated on FogParams.shape.w: at 0 the native side encodes no pass at all.

// ---- noise tiles ----------------------------------------------------------------------------------------------------------
// The cloud module's tiling constants, restated here: clouds.metal is NOT part of ShadeMsl.prelude() (only shade_clouds.metal
// is, which is what other shaders read of the clouds), so its macros are not in scope. These must stay equal to
// CLOUD_NOISE_SCALE / CLOUD_DETAIL_SCALE in clouds.metal or the fog's shapes stop matching the cloud above it.
#define FOG_NOISE_SCALE (1.0 / 120.0) // 120-block tile, 1.875 blocks per texel of the 64^3 noise
#define FOG_DETAIL_SCALE (1.0 / 30.0) // the detail tile (clouds.metal CLOUD_DETAIL_SCALE is 1/60; the fog's reads finer)
#define FOG_WEATHER_TILE 4096.0       // clouds.metal CLOUD_WEATHER_TILE: one weather-map tile, blocks

// repeat: the tiles wrap; the noise texture is seamless by construction (cloud_bake_noise bakes a periodic field).
// mip_filter must be LINEAR and the samples must NOT pin level(0): the weather map is 8 blocks per texel and the detail noise
// 0.47, so at the fog's 2-block texels both are being MINIFIED (more than one noise texel per fog texel). Sampling mip 0 under
// minification aliases, and the alias pattern crawls as the camera moves - that is the "gritty, shimmering" look, and it reads
// as the bank borders moving on their own. Letting the hardware pick the level from the derivatives fixes both.
constexpr sampler fogRep(filter::linear, mip_filter::linear, address::repeat);
constexpr sampler fogClamp(filter::linear, address::clamp_to_edge);

// ---- parameters -----------------------------------------------------------------------------------------------------------
// Packed by mcopt.metal.shade.fog.FogParams; change both together.
struct FogParams {
	float4 size;      //   0 xy the fog targets' live size (px), zw the full-resolution live size (px)
	float4 shape;     //  16 x sigma_s at density 1 (1/block), y the march's end (blocks), z step count, w strength (0 = no passes)
	float4 base;      //  32 x the band's floor y (absolute: the medium is base.x .. base.x + base.y everywhere), y its thickness,
	                  //     z the march's start from the eye, w the edges' exponent
	float4 noise;     //  48 x the weather map's frequency multiplier, y the billows', z the billows' erosion depth, w the regional coverage
	float4 light;     //  64 rgb the sun's (or moon's) light, w the sky's ambient share of amb (0 = sunlit only)
	float4 ambBottom; //  80 rgb the sky's ambient colour, w the ground's share of it (below the medium)
	float4 phase;     //  96 x the forward lobe's g, y the silver-lining's weight, z the backward lobe's weight, w the cloud type (0 = flat deck .. 1 = towering)
	float4 scatter;   // 112 x the octaves' amplitude base, y the per-octave narrowing, z the extinction's octave scaling, w the daylight the air needs (0 = ignore light)
	float4 sunDir;    // 128 xyz the light's direction, w the pre-exposure scale the in-scatter is added at
	float4 temporal;  // 144 x the history's weight, y the drop flag (1 = ignore the history), z the valleys' test radius (blocks), w the march's jitter
	float4 view;      // 160 x the detail noise's frequency, y the motes' strength (0 = off), z the detail's erosion depth, w the clock (the banks' drift)
};

// ---- density -------------------------------------------------------------------------------------------------------------
// The cumulus density at absolute world position pAbs, 0 where the air is clear. The caller multiplies by sigma_s.
//
// This is clouds.metal's cloudDensity with the sky slab replaced by a band (floor at p.base.x, lid p.base.y high) and the
// cloud's own height fraction taken from the band: everything that makes a cloud look like a cloud is kept verbatim -
//   * the weather map's cells: `cov` (regional coverage) and `cell`, combined into `core`, which is 0 at a cloud's footprint
//     edge and 1 in its middle. This is the term an earlier hand-rolled version was missing, and its absence is exactly why
//     that version read as a uniform wash: noise cannot make an edge, a footprint can;
//   * the vertical profile: a FLAT base (the `smoothstep(0, 0.04, h)` toe) and a footprint that shrinks with height,
//     `d = core - x*x`, x = h / topH. `topH` growing with the cloud type is the difference between a flat fog bank and a
//     towering cumulus, so the fog sets it low: flat banks, and the tallest cores are the wisps that stand up out of them;
//   * the billow and detail erosion, each weighted by `thin` - how thin the medium already is at that point. That weighting is
//     what makes the TOP of the medium fray into wisps while the body stays solid: thin is large near the top edge, so the
//     erosion bites there and only there.
// The weather map is sampled at p.noise.x times its frequency: see the module header (its ~250-block cells at 8x are ~31
// blocks, a few banks per valley).
//
// detail: whether to pay for the fine layer, and how far it reaches (near the camera, where its 30-block tile resolves).
// The band has an ALTITUDE OF ITS OWN: p.base.x (absolute y) to p.base.x + p.base.y. It used to be anchored to the surface
// under each pixel ("groundY .. groundY + lid"), which made the medium a 22-block collar stacked on top of whatever each pixel
// happened to hit: a hillside above the eye got no fog in front of it at all (the `pAbs.y < groundY` test was true for every
// sample of a ray aimed upward), a valley below the eye got a full bank, and the amount of fog on screen therefore changed as
// the player climbed. Every surface carried its own private layer at its own altitude. A layer at a fixed world height has none
// of that: it is the same medium everywhere, you can fly through it, and looking up at the sky sees the same air as looking
// down at a lake. mcopt.shade.fog.base lifts or drops it, .lid is its thickness.
// light: the daylight reaching the air at this point, 0 in a cave and 1 under open sky (ShadeLook.clock2.y at the eye, carried
// in scatter.w's companion lane). A bank needs sky above it, so a cave - whose ground is under a roof - gets none.
static float fogDensity(float3 pAbs, float light, constant FogParams &p, texture2d<half> weather, texture3d<half> noise,
	bool detail, float weatherLod) {
	float h = (pAbs.y - p.base.x) / max(p.base.y, 1.0);
	if (h <= 0.0 || h >= 1.0) return 0.0;
	// The daylight gate: a valley in the open holds a bank, a cave does not. scatter.w is the share of the sky's light the air
	// needs for full density (0 disables the test entirely, one compare). Scale the final density (not h, which would shift
	// samples toward the floor).
	float lightK = p.scatter.w > 0.0 ? saturate(light / p.scatter.w) : 1.0;
	if (lightK <= 0.0) return 0.0;
	// the weather map at the fog's own cell size, drifting with the clock so the banks move
	// Use explicit LOD inside the divergent raymarch loop so screen-space derivatives never corrupt across early exits.
	float2 xz = pAbs.xz + float2(p.view.w * 0.35, p.view.w * 0.12);
	half4 w = weather.sample(fogRep, xz * (p.noise.x / FOG_WEATHER_TILE), level(weatherLod));
	// coverage by region (the map's r), the cells (g) say where the banks stand
	float cov = saturate(p.noise.w + (float(w.r) - 0.5) * 0.55);
	float cell = float(w.g);
	float core = saturate((cell - (1.0 - cov)) / max(cov, 0.08));
	if (core <= 0.0) return 0.0;
	// the vertical profile: a flat base, the footprint shrinking toward the top. p.phase.w is the cloud type (0 = a flat
	// deck, 1 = towering): the fog's default sits low so the banks are flat and only their cores rise.
	float topH = mix(0.30, 1.0, p.phase.w) * (0.45 + 0.55 * core);
	float x = h / max(topH, 0.05);
	float d = core - x * x * mix(0.95, 0.6, p.phase.w);
	// the flat base: a hard toe so a bank has a floor rather than fading out into the air below it
	d *= smoothstep(0.0, 0.06, h);
	if (d <= 0.0) return 0.0;
	// billows: Worley distance squared eats into the shape between the cells, more where the medium is thin. The weighting is
	// the wisp term: as d approaches 0 near the top edge, thin -> 1 and the erosion carves the crown into separate tongues.
	float3 n3 = float3(xz.x, pAbs.y, xz.y);
	half4 n = noise.sample(fogRep, n3 * (FOG_NOISE_SCALE * p.noise.y), level(0.0));
	float wd = 1.0 - (float(n.g) * 0.75 + float(n.r) * 0.25);
	float thin = saturate(1.0 - d);
	thin = thin * (2.0 - thin);
	d -= p.noise.z * 0.55 * wd * wd * thin;
	if (detail && d > 0.0) {
		half4 m = noise.sample(fogRep, n3 * (FOG_DETAIL_SCALE * p.view.x), level(0.0));
		float wd2 = 1.0 - (float(m.g) * 0.6 + float(m.b) * 0.4);
		// strongest on the sides and the lower half, thin on the crowns (as the clouds do), so the wisps are torn horizontally
		float fade = 0.6 + 0.2 * smoothstep(0.85, 1.0, 1.0 - h) - 0.35 * smoothstep(0.05, 0.5, h);
		d -= 0.55 * p.view.z * wd2 * wd2 * thin * fade;
	}
	if (d <= 0.0) return 0.0;
	// inner texture: the billow noise mottles the body too, so a bank's interior is uneven light, not a solid block
	d *= 0.6 + 0.8 * float(n.r);
	d = saturate(d);
	// the edges sharpen with height: crisp cauliflower crowns, softer, ragged bases
	return (1.0 - pow(1.0 - d, mix(3.0, 7.0, h) * p.base.w)) * lightK;
}

// ---- lighting -------------------------------------------------------------------------------------------------------------
// The cloud module's scatter model (clouds.metal cloudSampleLight): four octaves of a forward lobe with each octave's own
// optical depth, the powder term (bright edges, dark cores), and the sky's diffuse fill from above and below. This is what
// makes the medium look like a cloud instead of a coloured sheet.
//
// tauL: optical depth from the sample toward the light. d: the sample's density (0..1). h: the height in the band (0 floor,
// 1 top). mu: dot(view, light). st: d * sigma_s.
static float3 fogSampleLight(float tauL, float d, float h, float mu, float st, constant FogParams &p) {
	float g = p.phase.x, b1 = p.scatter.y;
	// a forward lobe, a narrow silver lining and a backward lobe, narrowed per octave (as cloudPhase does)
	float k = 1.0;
	float ph0 = 0.7 * shadeHG(mu, g) + p.phase.y * shadeHG(mu, 0.97) + p.phase.z * shadeHG(mu, -0.25);
	k = b1;
	float ph1 = 0.7 * shadeHG(mu, g * k) + p.phase.y * shadeHG(mu, 0.97) + p.phase.z * shadeHG(mu, -0.25 * k);
	k = b1 * b1;
	float ph2 = 0.7 * shadeHG(mu, g * k) + p.phase.y * shadeHG(mu, 0.97) + p.phase.z * shadeHG(mu, -0.25 * k);
	k = b1 * b1 * b1;
	float ph3 = 0.7 * shadeHG(mu, g * k) + p.phase.y * shadeHG(mu, 0.97) + p.phase.z * shadeHG(mu, -0.25 * k);
	// the octaves: each sees a shallower part of the beam's optical depth (multiple scattering reaching deeper)
	float a1 = p.scatter.x, s1 = p.scatter.z;
	float a2 = a1 * a1, s2 = s1 * s1;
	float ms = exp(-tauL) * ph0
		+ a1 * exp(-s1 * tauL) * ph1
		+ a2 * exp(-s2 * tauL) * ph2
		+ (a2 * a1) * exp(-(s2 * s1) * tauL) * ph3;
	// powder: at the view's own facing the edges glow and the cores darken (fixed 0.45 weight, independent of cloud type p.phase.w)
	float powder = 1.0 - 0.45 * exp(-st * 28.0);
	ms *= mix(powder, 1.0, saturate(mu * 1.5));
	// The sky's fill: the light of the whole sky (not the sun's colour) from above, attenuated by how much medium stands over
	// the sample, plus a share of it bounced up off the ground from below (clouds.ambTop / ambBottom). This is what keeps the
	// medium's shadowed side blue-grey instead of black.
	float over = 1.0 - h;
	float3 amb = p.ambBottom.rgb * p.light.w * (exp(-d * over * 8.0) * (0.55 + 0.45 * h) + p.ambBottom.w * exp(-d * h * 4.0));
	return p.light.rgb * ms + amb;
}

// ---- motes ----------------------------------------------------------------------------------------------------------------
// (fantasy style, magic; Fantasy.magic("motes"), FogParams.view.y) Small blue points of light hanging in the fog, drifting
// slowly. They are EMISSIVE POINTS IN THE MEDIUM, so they are found and lit by the march itself rather than added to the
// finished image: each step tests the cell around its own position, and a mote found there contributes its light scattered by
// the air around it, attenuated by the fog between it and the eye (T) and accumulated over the step (dt).
//
// That is the whole difference from the final pass's version of this effect (shade_m2.metal shadeFantasyMotes), and it is what
// the fog needs: a mote behind a bank's thick part is dimmed by it, a mote in the near air is not, the medium's own density
// decides how much of the mote's light reaches the pixel, and the final pass's bloom then picks the bright ones up like any
// other emissive in the scene - none of which an addition to the tone-mapped pixel could do.
//
// The cells are WORLD-FIXED (absolute coordinates): hashing the camera-relative position would make the whole field follow the
// player. The halo has a fixed radius in blocks, so its brightness does not change with the step count; the steps of a ray
// inside the band are ~2 blocks and the cells 2.6, so each mote is seen by about one step (the prevCell test below keeps a mote
// that straddles two steps from counting twice).
#define FOG_MOTE_CELL 2.6      // blocks per cell
#define FOG_MOTE_OCCUPANCY 0.05 // of the cells hold a mote: a scatter, not a soup
#define FOG_MOTE_HALO 1.15     // the glow's radius, blocks (exp(-d^2 / HALO^2))
#define FOG_MOTE_DRIFT 0.35    // how far a mote may wander from its rest position, as a share of its cell
// (fantasy) the motes' hue: a cold blue-white. The style's identity, like the rim's cyan->violet, so it is not a setting;
// only the strength is (view.y).
static inline float3 fogMoteColor() { return float3(0.35, 0.62, 1.35); }

// The motes' emitted radiance at absolute world position pAbs, for a step whose density (times the valley gain) is dens. 0
// where the cell holds no mote or the step is too far from it.
static float3 fogMoteGlow(float3 pAbs, float dens, constant FogParams &p) {
	float3 c = floor(pAbs / FOG_MOTE_CELL);
	uint h = shadeHash3(int3(c), 0x7f4a7c15u);
	if (shadeHash01(h) > FOG_MOTE_OCCUPANCY) return float3(0.0);
	// The mote's rest position inside the middle 70 % of its cell plus a slow orbit of its own (each axis on its own period and
	// phase, so the field drifts as separate points instead of sliding as one block). Base 0.15..0.85 plus drift 0.35 stays in
	// the cell for every hash and every time.
	float3 m = c * FOG_MOTE_CELL
		+ (float3(0.15) + float3(shadeHash01(h ^ 0x68e31da4u), shadeHash01(h ^ 0xb5297a4du), shadeHash01(h ^ 0x85ebca6bu)) * 0.7) * FOG_MOTE_CELL
		+ float3(sin(p.view.w * 0.31 + shadeHash01(h ^ 0x2545f491u) * 37.0),
		         sin(p.view.w * 0.23 + shadeHash01(h ^ 0x1b56c4e9u) * 41.0),
		         cos(p.view.w * 0.27 + shadeHash01(h ^ 0x7f4a7c15u) * 29.0)) * (FOG_MOTE_DRIFT * FOG_MOTE_CELL);
	float3 dv = m - pAbs;
	float d2 = dot(dv, dv);
	float halo = exp(-d2 * (1.0 / (FOG_MOTE_HALO * FOG_MOTE_HALO)));
	if (halo < 1e-3) return float3(0.0);
	// a slow independent twinkle (each mote on its own period and phase)
	float tw = 0.55 + 0.45 * sin(p.view.w * (1.3 + shadeHash01(h ^ 0x9e3779b9u) * 1.1) + shadeHash01(h ^ 0xc2b2ae35u) * 37.0);
	// The mote's light is scattered by the medium AROUND it: no fog, no glow (the air a mote hangs in is what makes it visible,
	// the same way the banks are), and a thin veil glows less than a thick one.
	return fogMoteColor() * (p.view.y * halo * tw * saturate(dens) * 0.42);
}

// ---- passes ---------------------------------------------------------------------------------------------------------------
struct FogOut { float4 position [[position]]; };

vertex FogOut fog_vs(uint vid [[vertex_id]]) {
	FogOut o;
	o.position = float4(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0, 0.0, 1.0);
	return o;
}

struct FogMarchOut {
	half4 light [[color(0)]]; // rgb in-scatter (before exposure), a = the medium's transmittance
};

// The march: from the eye to this pixel's own surface distance, in steps that grow with distance so the near field where the
// player stands gets the samples. A pixel's depth caps the march, so fog behind a wall is never drawn and none of it lands on
// a wall's face.
fragment FogMarchOut fog_march(FogOut in [[stage_in]], constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &L [[buffer(17)]],
                              constant FogParams &p [[buffer(0)]], depth2d<float> depth [[texture(0)]],
                              texture2d<half> weather [[texture(1)]], texture3d<half> noise [[texture(2)]]) {
	// the full-resolution pixel this fog texel stands for (the same one the composite's upsample assumes), as vl_march does
	float2 scale = p.size.zw / max(p.size.xy, float2(1.0));
	uint2 fpx = uint2(min(floor(in.position.xy * scale), p.size.zw - 1.0));
	float2 ndc = (float2(fpx) + 0.5) / p.size.zw * 2.0 - 1.0;
	float3 dir = normalize(shadeViewRay(ndc, f.invViewProj));
	float3 eye = shadeEye(f.invViewProj);
	float3 eyeAbs = f.cameraBlock.xyz + f.cameraFract.xyz + eye;
	// this pixel's own distance (reversed-Z: sky is depth <= 0.0, matching vl.metal vlDistance)
	float dv = depth.read(fpx);
	float surf = 1e4;
	if (dv > 0.0) {
		float4 hp = f.invViewProj * float4(ndc, dv, 1.0);
		surf = min(length(hp.xyz / hp.w), 1e4);
	}
	float tEnd = min(surf, p.shape.y);
	// The march starts `base.z` blocks out rather than at the lens. This is a SKIP, not a fade: two blocks into a medium this
	// dense (sigma 0.13 at density 1) is a few percent of the optical depth, and starting at 0 would let a near-field artefact
	// or a stale history texel sit right on the lens.
	float t0 = p.base.z;
	FogMarchOut o;
	if (tEnd <= t0 || p.shape.w <= 0.0) {
		o.light = half4(0.0h, 0.0h, 0.0h, 1.0h);
		return o;
	}
	// --- where the ray meets the medium -------------------------------------------------------------------------------------
	// The medium exists only between the floor and the lid, so the march is restricted to the part of the ray inside that slab.
	// Before this it ran the WHOLE render distance in 24 quadratically-spaced steps, and that was the flicker: looking down
	// from above, the last step was 8-42 blocks long (the step ratio reached 14x), so ONE sample's presence could swing the
	// final step's transmittance from 0.35 to 1.0 - the "rapidly changing amount of light passing through" - and the samples
	// moved up to 20 blocks per frame between jitter phases, hopping across the ~31-block banks - the borders that seemed to
	// teleport. Clipping to the slab makes the interval short exactly when it should be (a ray from above crosses ~31 blocks of
	// band at 45 degrees, not 512), so the samples are dense where the medium is and there is no long tail of huge steps.
	//
	// --- the hollows' gain --------------------------------------------------------------------------------------------------
	// The band's ALTITUDE is the caller's (p.base.x, the same for every pixel), so pooling in low ground now happens by
	// CONSTRUCTION: valleys sit below the band and fill, ridges above it poke through and the depth clip stops the march at them.
	// What still comes from the depth buffer is one bounded GAIN: how far this pixel's ground sits below its surroundings (up to
	// 2x), which keeps a hollow's air thicker than a slope's. It can only modulate thickness, never the band's presence, which is
	// why it is safe for it to be per-pixel. It used to MOVE the band (groundY .. groundY + lid), and that is what made the fog
	// read as a property of the player's altitude: a hillside above the eye got `pAbs.y < groundY` on every sample of a ray aimed
	// at it and so no fog at all, while the valley below got a full bank, and the sky used a third anchor at sea level.
	// Four taps in a cross once per fog texel, cheap.
	float2 uv0 = (float2(fpx) + 0.5) / p.size.zw;
	float2 liveToDepth = p.size.zw / max(float2(depth.get_width(), depth.get_height()), float2(1.0));
	float groundY = eyeAbs.y + dir.y * tEnd; // where this ray stops (the surface, or the march's end for the sky)
	float valley = 1.0;
	if (surf < 1e3) {
		float2 r = float2(p.temporal.z) / max(p.size.zw, float2(1.0)); // screen-space probe cross in live UV
		float nearSum = 0.0;
		int n1 = 0;
		for (int k = 0; k < 4; k++) {
			float2 su = clamp(uv0 + float2(k == 0 || k == 2 ? -r.x : r.x, k < 2 ? -r.y : r.y), 0.0, 1.0);
			float sd = depth.sample(fogClamp, su * liveToDepth);
			if (sd <= 0.0) continue;
			float4 sp = f.invViewProj * float4(su * 2.0 - 1.0, sd, 1.0);
			nearSum += f.cameraBlock.y + f.cameraFract.y + sp.y / sp.w;
			n1++;
		}
		if (n1 > 0) {
			float surround = nearSum / float(n1);
			// hollows gather it: this ground below its surroundings by up to 24 blocks is up to 2x as thick
			valley = 1.0 + saturate((surround - groundY) / 24.0);
		}
	}
	// --- where the ray meets the band ----------------------------------------------------------------------------------------
	// One slab for the whole world: the same air looking up at the sky and down at a lake, so there is no seam at the horizon and
	// nothing here depends on the camera's altitude beyond the ordinary integral along the ray.
	float eyeY = eyeAbs.y;
	float yLo = p.base.x, yHi = p.base.x + p.base.y;
	float dy = dir.y;
	float ta = t0, tb = tEnd;
	if (abs(dy) < 1e-6) {
		if (eyeY < yLo || eyeY > yHi) tb = ta;
	} else {
		float t1 = (yLo - eyeY) / dy, t2 = (yHi - eyeY) / dy;
		ta = max(min(t1, t2), t0);
		tb = min(max(t1, t2), tEnd);
	}
	if (tb <= ta) {
		o.light = half4(0.0h, 0.0h, 0.0h, 1.0h);
		return o;
	}
	// The daylight the air at this ray gets: the sky light at the eye, 0 in a cave and 1 under open sky (ShadeLook clock2.y).
	// A cave's ground is under a roof, so its band sits in the dark and fogDensity fades it out; a valley in the open keeps it.
	float daylight = L.clock2.z > 0.5 ? L.clock2.y : 1.0;

	// --- the stepping --------------------------------------------------------------------------------------------------------
	// UNIFORM, not quadratic: with the slab clip the interval is already short, and a uniform step keeps the per-step optical
	// depth even, which is what keeps the transmittance from lurching. The count follows the span at no more than ~2 blocks a
	// step (so a short crossing is cheap) and never exceeds the budget in shape.z.
	float span = tb - ta;
	int maxN = int(max(p.shape.z, 2.0));
	int n = clamp(int(ceil(span / 2.0)), 8, maxN);
	float dt = span / float(n);
	// The jitter is PER PIXEL AND PER FRAME. It used to be one value for the whole frame, so every pixel's samples shifted
	// together and the temporal pass had a coherent image to chase - the banks swam. Interleaved gradient noise decorrelates
	// neighbouring pixels, so the offset reads as noise the history can average away instead of as motion. It must ALSO advance
	// every frame (p.temporal.w, the caller's golden-ratio phase): IGN alone is static per pixel, so a fixed phase would give
	// every frame the same sample positions and the history would have nothing to converge toward.
	float jit = fract(52.9829189 * fract(0.06711056 * float(fpx.x) + 0.00583715 * float(fpx.y)) + p.temporal.w);
	float mu = dot(dir, p.sunDir.xyz);
	float sigma = p.shape.x;
	float3 S = float3(0.0);
	float T = 1.0;
	// (fantasy) the motes: the cell the previous step was in, so a mote straddling two steps' halos counts once. The test only
	// runs when the player turned the effect on (view.y), one compare and no hash otherwise.
	int3 prevCell = int3(0x7fffffff);
	for (int i = 0; i < n; i++) {
		float t = ta + dt * (float(i) + jit);
		float3 pRel = dir * t;
		float3 pAbs = eyeAbs + pRel;
		// the fine layer only near the camera: its 30-block tile cannot be resolved by the far steps, and would alias to grain
		bool detail = t <= 60.0;
		float wLod = clamp(log2(max(t * 0.03, 1.0)), 0.0, 2.5);
		float dens = fogDensity(pAbs, daylight, p, weather, noise, detail, wLod) * valley;
		if (dens <= 0.0) continue;
		float st = dens * sigma;
		float stepT = exp(-st * dt);
		float h = saturate((pAbs.y - p.base.x) / max(p.base.y, 1.0));
		// the optical depth toward the light: two coarse taps up the beam (the billow field alone, the detail is too fine to matter)
		float tauL = 0.0;
		for (int k = 1; k <= 2; k++) {
			float3 q = pAbs + p.sunDir.xyz * (float(k) * 12.0);
			tauL += fogDensity(q, daylight, p, weather, noise, false, wLod) * sigma * 12.0;
		}
		float3 lit = fogSampleLight(tauL, dens, h, mu, st, p);
		// the segment's contribution: what it scatters, weighted by how much of it reaches the eye
		S += lit * (T * (1.0 - stepT));
		// (fantasy) a mote in this segment: its light is scattered by the air around the sample and reaches the eye through
		// the same T as the medium's own (so a bank in front of it dims it and the near air does not). One hash per step.
		if (p.view.y > 0.0) {
			int3 cell = int3(floor(pAbs / FOG_MOTE_CELL));
			if (!all(cell == prevCell)) {
				prevCell = cell;
				S += fogMoteGlow(pAbs, dens, p) * (T * dt);
			}
		}
		T *= stepT;
		if (T < 0.01) break;
	}
	o.light = half4(half3(min(S, 60000.0)), half(T));
	return o;
}

struct FogTemporalOut { half4 light [[color(0)]]; };

// Reprojection by the camera's motion through each pixel's own scene point (reconstructed from depth, so moving geometry
// reprojects correctly), clamped to this pixel's neighbourhood so a turn or a wall appearing cannot smear across it.
fragment FogTemporalOut fog_temporal(FogOut in [[stage_in]], constant ShadeFrame &f [[buffer(16)]], constant FogParams &p [[buffer(0)]],
                                     texture2d<half> raw [[texture(0)]], texture2d<half> hist [[texture(1)]],
                                     depth2d<float> depth [[texture(2)]]) {
	float2 scale = p.size.zw / max(p.size.xy, float2(1.0));
	uint2 fpx = uint2(min(floor(in.position.xy * scale), p.size.zw - 1.0));
	half4 now = raw.read(uint2(in.position.xy));
	FogTemporalOut o;
	if (p.temporal.y > 0.5 || p.temporal.x <= 0.0) {
		o.light = now;
		return o;
	}
	float2 ndc = (float2(fpx) + 0.5) / p.size.zw * 2.0 - 1.0;
	float dv = depth.read(fpx);
	// this pixel's scene point, camera-relative, this frame (reversed-Z: sky is dv <= 0.0)
	float3 wp;
	if (dv <= 0.0) {
		wp = normalize(shadeViewRay(ndc, f.invViewProj)) * p.shape.y; // the sky: reproject at the march's own end
	} else {
		float4 h = f.invViewProj * float4(ndc, dv, 1.0);
		wp = h.xyz / h.w;
	}
	float4 pc = f.prevViewProj * float4(wp, 1.0);
	float2 puv = pc.xy / max(pc.w, 1e-6) * 0.5 + 0.5;
	half4 h = now;
	if (pc.w > 1e-4 && all(puv >= 0.0) && all(puv <= 1.0)) {
		h = hist.sample(fogClamp, puv);
		// Clamp to this pixel's neighbourhood: the 4 neighbours plus this pixel, in a cross (the fog's shapes are large and
		// smooth, so a cross is enough and it is 4 reads instead of 8).
		//
		// The pad is deliberately WIDE (0.35 of the spread). The first version used 0.1, reasoning that fog is smooth so the
		// history should follow tightly. That was backwards for this medium: the density varies over ~2-block features while a
		// fog texel covers ~2 blocks, so the neighbourhood's spread is already most of the signal, and a tight clamp turns the
		// history into a copy of today's noisy march - the temporal pass stops averaging and the per-frame jitter shows through
		// as grit. It is also what made a bank's border appear to jump: a border arriving inside the tight bounds was clipped
		// to almost nothing, then the *next* frame it was inside and jumped the rest of the way. A wide pad lets the history
		// carry the border across instead of snapping it.
		uint2 px = uint2(in.position.xy);
		uint2 mx = uint2(max(p.size.xy - 1.0, float2(1.0)));
		uint2 a = uint2(min(px.x + 1u, mx.x), px.y), b = uint2(px.x > 0u ? px.x - 1u : 0u, px.y);
		uint2 c = uint2(px.x, min(px.y + 1u, mx.y)), e = uint2(px.x, px.y > 0u ? px.y - 1u : 0u);
		half4 l0 = raw.read(a), l1 = raw.read(b), l2 = raw.read(c), l3 = raw.read(e);
		half4 lo = min(min(min(l0, l1), min(l2, l3)), now), hi = max(max(max(l0, l1), max(l2, l3)), now);
		half4 pad = (hi - lo) * 0.35h + 1e-3h;
		h = clamp(h, lo - pad, hi + pad);
	}
	o.light = mix(now, h, half(p.temporal.x));
	return o;
}

// In place over the HDR world target: scene * T + S, the same operation the VL fold applies later to the same target.
fragment half4 fog_composite(FogOut in [[stage_in]], half4 dst [[color(0)]], constant ShadeFrame &f [[buffer(16)]],
                             constant ShadeGpu &g [[buffer(18)]], constant FogParams &p [[buffer(0)]],
                             texture2d<half> fog [[texture(0)]]) {
	float2 uv = (in.position.xy) / p.size.zw;
	half4 c = fog.sample(fogClamp, uv);
	half ex = half(g.exposure.x > 0.0 ? g.exposure.x : p.sunDir.w);
	return half4(dst.rgb * c.a + c.rgb * ex, dst.a);
}
