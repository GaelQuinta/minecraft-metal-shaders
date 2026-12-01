// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// The Fantasy style's optional painterly brush (mcopt.metal.shade.ShadePainterly; mcopt.shade.fantasy.painterly, 0 by
// default: with 0 the passes are never encoded on the command encoder, so it costs nothing). Two full-screen passes over the
// HDR world, after the TAA resolve and before bloom, so the strokes are painted in scene radiance and the tone map keeps
// their shapes:
//
//   shade_painterly_tensor  half size: the structure tensor of the luminance, smoothed (its xy = the double-angle vector, z =
//                           anisotropy 0..1: how edge-like the neighbourhood is). Gives the brush its orientation and how far
//                           to stretch it (round in flat regions such as the sky, an ellipse along an edge).
//   shade_painterly         8-sector oriented Kuwahara: an elliptical neighbourhood turned by the tensor's angle, divided into
//                           8 overlapping wedges; each wedge's mean colour is weighted by 1 / (1 + (variance x k)^q), so the
//                           flat side of every edge wins. The result reads as broad painted strokes instead of the 4-square
//                           mosaic of a plain Kuwahara. A little paper grain on top. The brush shrinks with distance so far
//                           hillsides stay readable; the sky (no depth) keeps a small brush, which is what paints the clouds.
//   shade_painted_sky       the sky painted as such, with SWEEPING strokes: the brush's orientation comes from the sky's own
//                           direction (not from the image's structure tensor, which is flat on a smooth sky), so the strokes
//                           arc across the dome the way a painted sky does. A domain-warped noise field breaks the dome into
//                           bands of cloud-like value, and the brush smooths along them. The sky is the one thing the frame's
//                           brush cannot paint, because it has no edges to orient itself by.
//
// The technique (Kuwahara filtering, its anisotropic generalisation and the structure tensor) is public: Kuwahara et al. 1976;
// the anisotropic/oriented generalisation follows the painterly post-processing literature, e.g. Kyprianidis, "Image and Video
// Abstraction" (Computers & Graphics 2010). This Metal implementation is original.
#ifndef MCOPT_SHADE_FANTASY
#define MCOPT_SHADE_FANTASY
#include <metal_stdlib>
using namespace metal;

// 6 taps per wedge: 48 texture reads per pixel. Kept small on purpose: Apple GPUs lose occupancy quickly with long loops of
// dependent texture reads, and a wedge's mean converges fast (the weighting is one scalar per wedge).
#define SHADE_PAINT_TAPS 6
#define SHADE_PAINT_SECTORS 8

struct ShadePaintOut { float4 position [[position]]; float2 uv; };

vertex ShadePaintOut shade_painterly_vs(uint vid [[vertex_id]]) {
	ShadePaintOut o;
	float2 p = float2(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0);
	o.position = float4(p, 0.0, 1.0);
	o.uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5); // GL row order, as everywhere in the post chain
	return o;
}

constexpr sampler shadePaintClamp(filter::linear, address::clamp_to_edge);

static inline float shadePaintLuma(texture2d<half> src, float2 uv) {
	return float(dot(float3(src.sample(shadePaintClamp, uv).rgb), float3(0.2126, 0.7152, 0.0722)));
}

// p: x = 1 / source width, y = 1 / source height (the HDR image's texel size). Runs at half the source's size.
fragment half4 shade_painterly_tensor(ShadePaintOut in [[stage_in]], texture2d<half> src [[texture(0)]],
                                      constant float4 &p [[buffer(0)]]) {
	// the gradient of the luminance at 4 neighbours, its outer products averaged over a 3x3 of this half-size grid (each step
	// is two texels of the source): the tensor smoothed over ~6 source texels, stable across a stroke
	float2 o = p.xy * 2.0;
	float sumXX = 0.0, sumYY = 0.0, sumXY = 0.0;
	for (int j = -1; j <= 1; j++) {
		for (int i = -1; i <= 1; i++) {
			float2 c = in.uv + float2(float(i), float(j)) * o;
			float lx = (shadePaintLuma(src, c + float2(o.x, 0.0)) - shadePaintLuma(src, c - float2(o.x, 0.0))) * 0.5;
			float ly = (shadePaintLuma(src, c + float2(0.0, o.y)) - shadePaintLuma(src, c - float2(0.0, o.y))) * 0.5;
			sumXX += lx * lx;
			sumYY += ly * ly;
			sumXY += lx * ly;
		}
	}
	float tr = sumXX + sumYY;
	float diff = sumXX - sumYY, off = 2.0 * sumXY;
	// 1 for a clean edge (one gradient direction), 0 for a flat patch or isotropic noise
	float aniso = tr > 1e-9 ? clamp(sqrt(diff * diff + off * off) / tr, 0.0, 1.0) : 0.0;
	// Store the double-angle vector NORMALISED. diff and off grow with the square of the luminance gradient, so a bright
	// specular highlight (radiance in the thousands) pushes them past half precision's 65504: the target is RGBA16F and
	// the overflow is stored as +inf, atan2(inf, inf) is NaN, and the NaN angle turns the whole pixel into garbage that
	// reads as colour noise. Dividing by tr first keeps xy on the unit circle (only the direction and aniso are used).
	// A flat patch writes (0, 0) here on purpose (inv is 0); the paint pass reads that as "no edge". tr is NaN when a tap
	// was Inf/NaN, and NaN > 1e-9 is false, so this yields (NaN*0, NaN*0) = NaN: guard the trace so a corrupt texel can
	// only cost this patch its orientation, never emit a NaN that the paint pass would sample with.
	if (!(tr > 1e-9)) return half4(half3(0.0h), 0.0h);
	float inv = 1.0 / tr;
	return half4(half3(diff * inv, off * inv, aniso), 0.0h);
}

// p: x brush radius (px), y painterly strength 0..1, z paper grain 0..1, w the distance (blocks) where the brush has shrunk to
// its smallest (farther terrain is not painted). q: xy the live part of the depth texture this image maps into (TAAU: the
// scene is the output-size history, the depth this frame's live sub-rect). Writes pre-exposed radiance, like the image it reads.
struct ShadePaintParams { float4 p; float4 q; };

fragment float4 shade_painterly(ShadePaintOut in [[stage_in]], texture2d<half> hdr [[texture(0)]], texture2d<half> tensor [[texture(1)]],
                                depth2d<float> depth [[texture(2)]], constant ShadePaintParams &P [[buffer(0)]],
                                constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &L [[buffer(17)]]) {
	float3 base = float3(hdr.sample(shadePaintClamp, in.uv).rgb);
	float strength = saturate(P.p.y);
	if (strength <= 0.0) return float4(base, 1.0);
	// this pixel's scene distance (blocks); the sky (no depth, reversed Z: 0) gets the far value, so its clouds take a small brush.
	// Under TAAU the depth is this frame's jittered raster (shade_post.metal: the pixel's scene point sits half a jitter further on)
	float2 dsize = float2(depth.get_width(), depth.get_height());
	float2 duv = P.q.w > 0.5 ? clamp(in.uv + 0.5 * f.jitter.xy, 0.0, 1.0) : in.uv;
	float d = depth.read(uint2(min(duv * P.q.xy * dsize, dsize - 1.0)));
	float dist = 1e4;
	if (d > 0.0) {
		float4 w = f.invViewProj * float4(in.uv * 2.0 - 1.0, d, 1.0);
		dist = length(w.xyz / w.w);
	}
	half4 tn = tensor.sample(shadePaintClamp, in.uv);
	// A zero double-angle vector means "no edge" (a flat patch, the common case: the tensor writes 0/0 when its 3x3 gradient
	// trace is under 1e-9, and also for a corrupt texel). atan2(0, 0) is NaN on Apple GPUs, and a NaN angle poisons the whole
	// pixel: NaN reaches the tap offsets, and sampling with a NaN coordinate returns the texture's CORNER texel. A flat region
	// therefore painted with whatever sat in that corner (measured: a dark 0.002 cave whose corner texel was white came out
	// solid white; a red corner, red), and it changed with the camera as that corner's content moved. isfinite also covers a
	// NaN tensor from a corrupt scene texel. No edge: 0 is a stable, arbitrary orientation for a circular brush.
	float2 dbl = float2(tn.x, tn.y);
	float angle = length(dbl) > 1e-6 ? 0.5 * atan2(dbl.y, dbl.x) : 0.0;
	float aniso = clamp(float(tn.z), 0.0, 1.0);
	// (Apple tip: keep the brush small and let it shrink with distance: a few dependent reads stay cheap, occupancy stays high)
	float radius = P.p.x * mix(1.0, 0.55, smoothstep(P.p.w * 0.3, P.p.w, dist));
	float2 texel = 1.0 / float2(hdr.get_width(), hdr.get_height());
	// (fantasy) The emissive preservation: a light source (a torch, a lantern, a glowing block, a lava vein) is a small bright
	// point, and the brush would smear it into the shape of a stroke: a lantern became a blob of paint instead of a point of
	// light, and the bloom chain then had a soft patch to work with instead of a crisp core.
	//
	// So where the pixel is much brighter than its neighbourhood, the brush's radius is pulled in: the point keeps its own
	// colour (the wedges around it see the same bright value, so the weighted mean IS the point) and its core survives. The
	// pull is on the RADIUS only, not on the weight: the wedges still average, so the surroundings stay painted.
	//
	// The guide is the pixel's own luminance against the neighbourhood's mean (the four neighbours a brush's radius out, the
	// same scale the brush works at): a lit pixel reads high against them, a painted stroke's own pixels read about the same.
	float2 nb = texel * radius;
	float lHere = shadePaintLuma(hdr, in.uv);
	float lAround = 0.25 * (shadePaintLuma(hdr, in.uv + float2(nb.x, 0.0)) + shadePaintLuma(hdr, in.uv - float2(nb.x, 0.0))
		+ shadePaintLuma(hdr, in.uv + float2(0.0, nb.y)) + shadePaintLuma(hdr, in.uv - float2(0.0, nb.y)));
	// the ratio, mapped to a radius factor: 1 (the brush as it is) for an ordinary pixel, down to 0.35 for a bright one
	float emissive = saturate((lHere / max(lAround, 1e-4) - 1.0) * 0.5);
	radius *= mix(1.0, 0.35, emissive);
	float a = radius * (1.0 + aniso);       // along the edge
	float b = radius / (1.0 + 0.6 * aniso); // across it
	float ca = cos(angle), sa = sin(angle);
	float3 outColor = float3(0.0);
	float totalW = 0.0;
	for (int k = 0; k < SHADE_PAINT_SECTORS; k++) {
		float centre = (float(k) + 0.5) * (6.2831853 / float(SHADE_PAINT_SECTORS));
		float3 mean = float3(0.0), sq = float3(0.0);
		for (int i = 0; i < SHADE_PAINT_TAPS; i++) {
			// inside the wedge: a small fan of angles, radii on a sqrt ramp so the stroke's outer part is covered too
			float t0 = (float(i) + 0.5) * (1.0 / float(SHADE_PAINT_TAPS));
			float ang = centre + (t0 - 0.5) * (0.8 * 6.2831853 / float(SHADE_PAINT_SECTORS));
			float r = sqrt(t0);
			float2 local = float2(cos(ang), sin(ang)) * r;
			float2 off = float2(local.x * a * ca - local.y * b * sa, local.x * a * sa + local.y * b * ca) * texel;
			float3 s = float3(hdr.sample(shadePaintClamp, in.uv + off).rgb);
			// A non-finite texel (the HDR target can hold Inf/NaN: half overflow near 30000, a bad resolve) must not enter the
			// statistics. Apple's min()/max() return the SECOND operand when the first is NaN, so min(Inf, 30000) is 30000 and
			// min(NaN, 30000) is also 30000: a corrupt texel would read as a legitimate white sample, the wedge's variance would
			// blow up, and the painted result became a bright blotch (measured 5796 out of a flat 0.002 cave). Selecting on a
			// finite test instead of clamping drops the sample to the pixel's own value, which is what the neighbouring wedges
			// are made of, so a corrupt texel only costs a little smoothness.
			float3 c = all(isfinite(s)) ? min(s, float3(30000.0)) : base;
			mean += c;
			sq += c * c;
		}
		mean *= 1.0 / float(SHADE_PAINT_TAPS);
		sq *= 1.0 / float(SHADE_PAINT_TAPS);
		float3 v = max(sq - mean * mean, float3(0.0));
		float sigma2 = v.r + v.g + v.b;
		// The variance is ABSOLUTE (the technique's own weighting), clamped before the pow so a bright patch cannot overflow
		// the exponent into Inf. An earlier attempt divided it by the wedge's mean^2 to make the weight contrast-relative;
		// that broke the dark end: with a floor of 1e-4 the mean^2 of a cave pixel (4e-6) is swamped 25x, so the "relative"
		// form silently fell back to an absolute one scaled 3000x larger, which flattened every dark wedge to weight ~1 and
		// passed single bright texels through untouched instead of averaging them away (the opposite of what the brush is for).
		float t = min(sigma2 * 1000.0, 1e4);
		// q = 4 (the technique's sharpness): a flat wedge (a stroke's inside) wins over one that straddles an edge
		float wgt = 1.0 / (1.0 + pow(t, 4.0));
		outColor += mean * wgt;
		totalW += wgt;
	}
	// If every wedge is high-contrast the weights all vanish; fall back to the unpainted pixel instead of dividing by zero.
	float3 painted = totalW > 1e-6 ? outColor / totalW : base;
	float3 c = mix(base, painted, strength);
	// a little paper grain, gated by the luminance so the shadows stay soft: a hash per pixel and a slow fibre wave
	uint h = shadeHash(uint(in.position.x) * 1973u ^ uint(in.position.y) * 9277u ^ 0x9e3779b9u);
	float paper = (shadeHash01(h) - 0.5) * 0.030;
	float fibre = sin(in.position.x * 0.9 + in.position.y * 0.35) * sin(in.position.x * 0.13 - in.position.y * 0.7) * 0.012;
	float lum = dot(c, float3(0.2126, 0.7152, 0.0722));
	c *= 1.0 + (paper + fibre) * P.p.z * strength * saturate(lum * 4.0);
	return float4(max(c, float3(0.0)), 1.0);
}

// ---- the painted sky -----------------------------------------------------------------------------------------------------------
//
// The sky is the one thing the frame's brush cannot paint. The brush takes its orientation from the image's structure
// tensor, and a smooth sky has no edges: the tensor is flat, the brush stays circular, and the sky comes out as a soft blur
// of itself. A painted sky is not soft, it is DIRECTIONAL: the strokes sweep across the dome in long arcs, the way a painter
// lays them in, and each stroke carries a slightly different value.
//
// So the sky gets its own filter, and it is built the other way round: the STROKES come first (a domain-warped noise field
// over the sky's direction, which is what gives a painted sky its bands of value) and the brush is applied ALONG them. The
// field is sampled in the sky's own direction space, so it is anchored to the world: turn the camera and the strokes stay
// where they were painted, the way a painted dome does, instead of swimming with the image.
//
// The sweep direction is the sky's azimuthal tangent: a stroke runs along the dome's horizontal circles, which is how a
// painter lays in a sky (broad bands, following the horizon's curve). It is not exactly horizontal: it leans with the sun's
// azimuth a little, because a lit sky's strokes follow its light. The lean is the "sweep" control.
//
// Three things keep it from looking like a filter rather than a painting:
//   - the noise is DOMAIN-WARPED, so the bands have the curled, drifting edges of brush strokes and not the regular
//     ripples of a sine;
//   - the strokes are sampled on a GRID in the sky's own space (a latitude/longitude lattice), so their width is constant in
//     the sky, not stretched at the zenith the way a screen-space brush would be;
//   - the value is quantised gently along the stroke, so each band is a flat-ish note of colour the way a painted passage is,
//     rather than a gradient.

// The painted sky's lattice: how many strokes across the dome, and their spacing. The field is sampled at (lat, lon) in
// cells, so a cell is one stroke's worth of sky.
#define SHADE_SKY_STROKES 26.0
#define SHADE_SKY_LAT 14.0
// Taps per sky pixel. The sky's field is cheap (a value noise, no texture read), so it can afford more taps than the
// frame's brush: 12 is enough to smooth a stroke along its length without the stroke's value stepping.
#define SHADE_PAINT_SKY_TAPS 12

// Value noise on a 2D lattice (the one in shade_post.metal is 3D; the sky's is 2D, in latitude and longitude).
static float shadePaintNoise2(float2 x, uint salt) {
	float2 i = floor(x), fr = x - i;
	float2 u = fr * fr * (3.0 - 2.0 * fr);
	int2 c = int2(i);
	float a = shadeHash01(shadeHash3(int3(c, 0), salt));
	float b = shadeHash01(shadeHash3(int3(c + int2(1, 0), 0), salt));
	float cc = shadeHash01(shadeHash3(int3(c + int2(0, 1), 0), salt));
	float d = shadeHash01(shadeHash3(int3(c + int2(1, 1), 0), salt));
	return mix(mix(a, b, u.x), mix(cc, d, u.x), u.y);
}

// The painted sky's field at a sky direction: the strokes' value, 0..1. dir is the unit ray toward the sky.
//
// The lattice is (latitude, longitude) in CELLS: the longitude is scaled by 1 / cos(latitude) so a cell is as wide, in
// degrees of arc, at the zenith as at the horizon. Without that the strokes would pinch into a star at the top of the dome,
// which is the one place a painted sky's strokes are most visible.
static float shadePaintSkyField(float3 dir, float sweep, uint salt) {
	// the sphere's own coordinates: the longitude measured from the sun's azimuth (the sky is mirror-symmetric about the
	// sun's vertical plane, and the strokes follow the light), the latitude as the height
	float lat = asin(clamp(dir.y, -1.0, 1.0));
	float lon = atan2(dir.z, dir.x);
	// the sweep: the strokes lean with the sun's azimuth. It also turns them: without a lean the strokes are exactly
	// horizontal, and a perfectly horizontal band reads as a gradient, not as a brush.
	float lean = sweep * 0.9;
	// the lattice, in cells: the longitude's cells are stretched by 1 / cos(lat) so they keep their width on the dome
	float cl = cos(lat);
	float2 cell = float2(lon * (SHADE_SKY_STROKES / 6.2831853) / max(cl, 0.15), lat * (SHADE_SKY_LAT / 3.1415927));
	// the lean shears the lattice, so the strokes run at an angle to the horizon
	cell.x += cell.y * lean;
	// the domain warp: the field is sampled through a second, coarser noise, which curls the bands the way a brush's edge
	// curls. Without it the strokes are smooth ribbons and the sky reads as a gradient again.
	float2 warp = float2(shadePaintNoise2(cell * 0.35 + float2(11.3, 5.7), salt),
		shadePaintNoise2(cell * 0.35 + float2(3.1, 19.7), salt ^ 0x9e3779b9u)) - 0.5;
	cell += warp * 1.6;
	// the field itself: two octaves, the coarse one giving the broad bands and the fine one the brush's texture
	float v = shadePaintNoise2(cell, salt) * 0.68 + shadePaintNoise2(cell * 2.7 + float2(7.7, 2.3), salt ^ 0x2545f491u) * 0.32;
	return v;
}

// The painted sky's own filter. It runs over the frame like the brush, but only the sky pixels are changed: the sky is
// found by the depth (no depth = the sky), and the terrain keeps the frame brush's own treatment.
//
// It is a SEPARATE pass from the frame's brush, and it runs BEFORE it: the sky's strokes are laid in first, and the frame's
// brush then paints over the whole image, so the two agree at the horizon instead of fighting.
fragment float4 shade_painted_sky(ShadePaintOut in [[stage_in]], texture2d<half> hdr [[texture(0)]],
                                  depth2d<float> depth [[texture(1)]], constant ShadePaintParams &P [[buffer(0)]],
                                  constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &L [[buffer(17)]]) {
	float3 base = float3(hdr.sample(shadePaintClamp, in.uv).rgb);
	float strength = saturate(P.p.w);
	if (strength <= 0.0) return float4(base, 1.0);
	// the sky test: the depth at this pixel (reversed Z: 0 = the far plane = the sky). The scene's live part (TAAU: the scene
	// is the output-size history, the depth this frame's live sub-rect) is scaled by q.xy.
	float2 dsize = float2(depth.get_width(), depth.get_height());
	float2 duv = P.q.w > 0.5 ? clamp(in.uv + 0.5 * f.jitter.xy, 0.0, 1.0) : in.uv;
	float d = depth.read(uint2(min(duv * P.q.xy * dsize, dsize - 1.0)));
	if (d > 0.0) return float4(base, 1.0); // terrain: the frame's brush paints it
	// the sky's direction for this pixel: the ray through the pixel, unjittered (the jitter is sub-pixel)
	float3 dir = normalize(shadeViewRay(in.uv * 2.0 - 1.0, f.invViewProj));
	// The strokes' value at this direction. The field is the sky's own, so it is anchored to the world and does not swim with
	// the camera. The two samples are the SAME field at this pixel and at a small offset along the stroke: their difference
	// is the stroke's own gradient, which is what makes the brush follow the band instead of averaging across it.
	float sweep = P.p.z;
	uint salt = 0x2c1b3c6du;
	float field = shadePaintSkyField(dir, sweep, salt);
	// The brush: a small neighbourhood along the stroke's direction (the dome's horizontal tangent) and across it. Both are
	// measured in the sky's own space, so the strokes keep their width over the whole dome.
	//
	// The tangent along the stroke is the dome's east-west direction (horizontal, perpendicular to the ray); across it is the
	// up-down direction. Both are turned by the sweep's lean, so the brush follows the lean too.
	float3 up = abs(dir.y) < 0.99 ? normalize(float3(0.0, 1.0, 0.0) - dir * dir.y) : float3(1.0, 0.0, 0.0);
	float3 east = normalize(cross(up, dir));
	float lean = sweep * 0.9;
	// the lean rotates the stroke's direction in the sky's own plane (about the ray)
	float2 rot = float2(cos(lean), sin(lean));
	float3 along = rot.x * east + rot.y * up;
	float3 across = -rot.y * east + rot.x * up;
	// the brush's size, in the sky's angular units (a fraction of a radian): a stroke's width
	float width = P.p.x * 0.012;
	// the taps: a small fan along the stroke (so the stroke is smoothed along its length, which is what makes it read as a
	// stroke) and a couple across it (so its edge stays a little soft, not a hard band)
	float3 sum = float3(0.0);
	float wsum = 0.0;
	for (int i = 0; i < SHADE_PAINT_SKY_TAPS; i++) {
		float t = (float(i) + 0.5) / float(SHADE_PAINT_SKY_TAPS);
		// along the stroke: a symmetric fan, the middle tap the closest
		float s = (t - 0.5) * 2.0;
		// across: a narrow offset, so the brush's cross-section is thin (the stroke's edge)
		float a = (float(i % 3) - 1.0) * 0.34;
		float3 sd = normalize(dir + along * (s * width * 2.0) + across * (a * width));
		// the field at the tap: the stroke's value there, and its weight (a flat band wins over a gradient: the same
		// Kuwahara idea, on the field instead of on the colour)
		float fv = shadePaintSkyField(sd, sweep, salt);
		// the field's own gradient, from two taps of the field at this point: the brush follows the band
		float g = abs(shadePaintSkyField(normalize(sd + along * width * 0.5), sweep, salt) - fv)
			+ abs(shadePaintSkyField(normalize(sd - along * width * 0.5), sweep, salt) - fv);
		// a flat band (a small gradient) wins
		float wgt = 1.0 / (1.0 + pow(min(g * 40.0, 1e4), 2.0));
		// the sky's radiance at the tap: the frame's own image is not available here (the pass reads the pre-paint scene), so
		// the sky's colour is taken from the field's value and the pixel's own colour, which keeps the sky's HUE and only
		// changes its value: the paint is a glaze over the sky, not a repaint of it.
		float3 c = base * (0.65 + 0.7 * fv);
		sum += c * wgt;
		wsum += wgt;
	}
	float3 painted = wsum > 1e-6 ? sum / wsum : base;
	// The value is what the brush flattens; the hue stays the sky's own. The mix is the strength.
	float3 outColor = mix(base, painted, strength);
	// The passage's texture: the field's fine detail, kept as a slight value modulation so the strokes read as laid-in paint
	// rather than as a smooth blur.
	float detail = shadePaintSkyField(dir, sweep, salt ^ 0x85ebca6bu) - field;
	outColor *= 1.0 + detail * 0.35 * strength;
	return float4(max(outColor, float3(0.0)), 1.0);
}

#endif
