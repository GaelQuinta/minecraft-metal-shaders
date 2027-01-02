// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Mobs that give their own light (mcopt.shade.selfLit) and the glow squid's look (mcopt.shade.glowSquid); the Java side is
// mcopt.metal.shade.ShadeSelfLit.
//
// The game has no emission for mobs: a renderer that wants its mob at full brightness (allay, vex, blaze, magma cube, wither,
// glow squid) hands the lightmap block light 15 wherever the mob stands, and shadeLit2 reads block light as the light of
// torches, an amber ten times redder than blue: the blue allay came out green, the pale vex yellow, the teal squid lime.
// ShadeSelfLitMixin marks those mobs in the lightmap coordinates' low nibbles (the game's own values are multiples of 16):
//   block coordinate = 16 x the renderer's level + the world's block light where the mob stands,
//   sky coordinate   = 16 x the sky light + a tag: 1 a self-lit mob, 2..7 a glow squid out of the water in one of six
//                      phases, 8..13 the same squid in water, 14 a Nether ambient mote (warped spore, ash; ShadeSelfLit.TAG_MOTE).
// shadeEntityShade then lights the mob with the world's light like any other, and adds its own as emission: in the mob's own
// colours (the light a white lamp of the torch's luminance would give), or, for the glow squid, the look below.
#ifndef MCOPT_SHADE_SELFLIT
#define MCOPT_SHADE_SELFLIT

#define SHADE_SELF_MOTE_TAG 14

struct ShadeSelf {
	int kind;    // 0 not marked, 1 a self-lit mob, 2 a glow squid with its look
	half block;  // the world's block light where the mob stands, 0..1 (shadeLit2's block)
	half sky;    // its sky light, 0..1
	half own;    // its own light, 0..1: the renderer's level through the game's brightness curve
	float phase; // a glow squid: where this one is in the animation's cycles, 0..1
	bool wet;    // a glow squid: it is in water
	bool mote;   // a Nether ambient mote (warped spore, ash) for shadeDimsMote
};

// Three bytes packed in one float lane (ShadeSelfLit.pack3), each back to 0..1. The lane holds a whole number below 2^24,
// exact in a float, so it converts as it is: from 2^23 up (a third byte of 128 or more) v + 0.5 is a tie, and rounding it
// to even took an odd number one up (a first byte of 255, a setting at its maximum, came back 0).
static inline float3 shadeLane3(float v) {
	uint u = uint(v);
	return float3(float(u & 255u), float((u >> 8) & 255u), float((u >> 16) & 255u)) * (1.0 / 255.0);
}

static inline ShadeSelf shadeSelfNone() {
	ShadeSelf s;
	s.kind = 0;
	s.block = 0.0h;
	s.sky = 0.0h;
	s.own = 0.0h;
	s.phase = 0.0;
	s.wet = false;
	s.mote = false;
	return s;
}

// light: the lightmap coordinates / 240 (an entity's or a particle's vertices all carry the same pair, so its interpolation
// is exact). Only the sky coordinate's low nibble says that there is a mark: the game's own block coordinate is not always a
// multiple of 16 (a particle's smooth emission), its sky coordinate is, outside block models' smooth lighting (moving
// blocks: not read here).
static inline ShadeSelf shadeSelfRead(float2 light, constant ShadeLook &L) {
	ShadeSelf s = shadeSelfNone();
	float2 lm = floor(light * 240.0 + 0.5), hi = floor(lm * (1.0 / 16.0)), lo = lm - hi * 16.0;
	int tag = int(lo.y);
	if (tag == 0) return s;
	s.sky = half(saturate(hi.y * (1.0 / 15.0)));
	if (tag == SHADE_SELF_MOTE_TAG) {
		s.block = half(saturate(light.x));
		s.mote = true;
		return s;
	}
#ifdef SHADE_GLOW_SQUID
	s.kind = tag >= 2 && L.gradeOut[1].w > 0.0 ? 2 : 1;
#else
	s.kind = 1; // (no glow squid tags without its look: ShadeSelfLit.SQUID_ON)
#endif
	s.block = half(lo.x * (1.0 / 15.0));
	// the game's lightmap brightness of a level: b / (4 - 3 b). No own light when the renderer's level is the world's
	// (a squid relighting where a torch is brighter than it)
	float b = saturate(hi.x * (1.0 / 15.0));
	s.own = hi.x > lo.x ? half(b / (4.0 - 3.0 * b)) : 0.0h;
#ifdef SHADE_GLOW_SQUID
	if (tag >= 2) {
		int k = tag - 2;
		if (k >= 6) {
			k -= 6;
			s.wet = true;
		}
		s.phase = float(k) * (1.0 / 6.0);
		// its lights are on: its renderer's level is 15 then, whatever the world's (and no lower while they are out, after
		// a hit, unless the world's own block light there is 15)
		if (hi.x >= 15.0) s.own = 1.0h;
	}
#endif
	return s;
}

#ifdef SHADE_GLOW_SQUID // (mcopt.shade.glowSquid, at startup: ShadeSelfLit.defines)
// ---- the glow squid's clear body, and what stands behind it---------------------------------------------------------------
// A blended mob is drawn before the water, which then takes it for what lies behind its surface. Through a clear body the
// lake's bed got the water of the short way to the squid only, and came out as if dry (a sunlit brown window in the blue);
// seen from the water, the surface above was not drawn behind the body at all, and the sky itself showed, crisp. So what
// shows through a body is, by default, not what the blending finds behind it but the blur (mcopt.shade.glowSquid.blur, the
// third byte of ShadeFrame.ambientToward.w): what surrounds the fragment in last frame's finished picture
// (ShadeResources.prevScene), water and all, as through frosted glass. The body is then drawn solid with that picture in
// its clear parts, and no pass takes it for a window. Only where blending is right (eye and squid both in the water, the
// view not going up to the surface) the rest of the setting, 1 - blur, shows what really is behind. All this where the
// world's light is what one sees of the body: where its own light is (a glow squid in the dark: no lit bed to come out
// dry, and its insides to see) the blending shows what is behind it, and the taps are not paid (shade_entity.metal).
// With the blur off (0; or no finished frame to read: the first frame, the LDR path) the body is clear only where blending
// is right and solid elsewhere.
static inline bool shadeSquidBlur(constant ShadeFrame &f, constant ShadeLook &L) {
#ifdef MCOPT_HDR
	return shadeLane3(f.ambientToward.w).z > 0.0 && L.ssr.x > 0.5;
#else
	return false;
#endif
}

static inline bool shadeSquidClear(ShadeSelf self, constant ShadeFrame &f, constant ShadeLook &L) {
	return (f.flags2.y != 0) == self.wet || shadeSquidBlur(f, L);
}

// What surrounds the fragment at camera-relative p in last frame's finished picture (pre-exposed as that frame was): the
// mean of eight taps in a ring, 0.55 to 1 of SHADE_SQUID_AROUND blocks away, wider than the body is, so that most of them
// miss it; the pixel's noise turns the ring, and the TAA smooths its grain. The mean is weighted against the bright taps,
// 1 / (1 + luminance)^2: with the plain mean, a lamp, lava or a glow squid beside the body reached one or two taps of
// some pixels and none of others, a grain the TAA left standing (a clear squid in a dark cave beside another glow squid),
// and lit the body with what stands beside it, not behind. A tap on the body itself brings last frame's body, blur
// included: it only makes the body a little denser. (No depth test of the taps: what stands in front of the squid nearby
// gets into the blur too.)
#define SHADE_SQUID_AROUND 0.7
static float3 shadeSquidAround(float3 p, float2 pixel, texture2d<half> prev, constant ShadeFrame &f, constant ShadeLook &L) {
	constexpr sampler lin(filter::linear, address::clamp_to_edge);
	float4 pc = L.prevViewProjNoJitter * float4(p, 1.0);
	float2 uv = pc.w > 1e-3 ? pc.xy / pc.w * 0.5 + 0.5 : pixel * f.screen.zw;
	float2 r = (SHADE_SQUID_AROUND * 0.5) * abs(float2(f.proj[0][0], f.proj[1][1])) / max(pc.w, 1.0);
	float turn = 6.2831853 * shadeNoise(pixel, L.ssr.y > 0.5 ? f.flags2.x : 0); // (a still pattern without the TAA to smooth it)
	float4 sum = float4(0.0);
	for (int i = 0; i < 8; i++) {
		float a = turn + float(i) * 2.39996323, d = sqrt(0.3 + 0.0875 * (float(i) + 0.5));
		float3 c = min(float3(prev.sample(lin, saturate(uv + float2(cos(a), sin(a)) * (d * r))).rgb), float3(4.0));
		float w = 1.0 / (1.0 + shadeLuma(c));
		sum += float4(c, 1.0) * (w * w);
	}
	return sum.rgb / sum.a;
}

#endif

// A self-lit mob's own light: its colours under a white light of the torch's luminance (gain 1), with part of the game's
// face shading (form: 1 = none) so that the mob keeps its shape.
static inline float3 shadeSelfGlow(half3 albedo, ShadeSelf self, half form, constant ShadeFrame &f, constant ShadeLook &L) {
	float gain = shadeLane3(L.gradeInInv[2].w).y * 4.0;
	return float3(albedo) * (shadeLuma(float3(f.ambientBlock.xyz)) * gain * float(self.own * form));
}

#ifdef SHADE_GLOW_SQUID
// ---- the glow squid ----------------------------------------------------------------------------------------------------
// A clear body with an iridescent film (a soft blue, with patches of magenta and of green that drift over it and shift with
// the view), which glows faintly in those colours, and the texture's own light points (its mint spots, eyes, mouth ring and
// tentacle tips) as lights that come and go: each on its own slow cycle, a band of light running down the body now and
// then, and single texels glinting. After a hit the lights go out, as the game's did, and come back.
struct ShadeSquid {
	half3 albedo; // the body's colour under the world's light (scene-linear)
	float3 glow;  // its own light (radiance: before the fog and the exposure)
	float alpha;  // how much of what is behind the texel it hides where its own light is what one sees of it, in the dark
	float lit;    // the same under the world's light (both 1 when the body is drawn solid)
	float level;  // the luminance of its body's glow, steady (no breath, no band): what the world's light is weighed against
};

// Smooth value noise, one octave (0..1).
static inline float shadeSquidNoise(float2 x) {
	float2 i = floor(x), u = x - i;
	u = u * u * (3.0 - 2.0 * u);
	const uint dx = 0x8da6b343u, dy = 0xd8163841u;
	uint ix = uint(int(i.x)) * dx, iy = uint(int(i.y)) * dy;
	float a = shadeHash01(ix ^ iy), b = shadeHash01((ix + dx) ^ iy), c = shadeHash01(ix ^ (iy + dy)), d = shadeHash01((ix + dx) ^ (iy + dy));
	return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// tex: the texel (display-encoded: the game's texture x colour, before the hurt overlay); uvSize: its texture coordinates
// (xy) and the texture's size in texels (zw); n: world normal; p: camera-relative world position; form: the face shading of
// shadeSelfGlow.
static ShadeSquid shadeSquidLook(float3 tex, float4 uvSize, float3 n, float3 p, float form, ShadeSelf self, constant ShadeFrame &f,
                                 constant ShadeLook &L) {
	ShadeSquid q;
	float3 la = shadeLane3(L.gradeOut[1].w), lb = shadeLane3(L.gradeOut[2].w), lc = shadeLane3(L.gradeInInv[2].w);
	float3 ld = shadeLane3(f.ambientToward.w);
	float bodyGlow = la.x * 2.0, pointGlow = la.y * 4.0, opacity = la.z, irid = lb.x, pulse = lb.y, wave = lb.z, rim = lc.z;
	// (the opacity in light: solid through a water surface, and in a frame packed without the lane)
	float magenta = lc.x, green = ld.x, litOpacity = ld.y > 0.0 && shadeSquidClear(self, f, L) ? ld.y : 1.0;
	float t = L.rainbow.w, own = float(self.own);
	float3 lin = float3(shadeToLinear(half3(saturate(tex))));
	float lum = shadeLuma(lin);
	float points = smoothstep(0.42, 0.70, lum);     // the texture's light points (mint 0.8, the body's teal 0.29)
	float edge = 1.0 - smoothstep(0.09, 0.22, lum); // its dark outlines (0.07 .. 0.12)
	// The texel's centre in the model's texels (64 x 32, the baby's 32 x 32): the look keeps the texture's grain, and its
	// patterns their size on the body when a resource pack's texture is finer (Faithful 64x: 256 x 128).
	float2 cell = (floor(uvSize.xy * uvSize.zw) + 0.5) * ((uvSize.z > uvSize.w * 1.5 ? 64.0 : 32.0) / max(uvSize.z, 1.0));
	float graze = 1.0 - saturate(abs(dot(n, normalize(p))));
	graze *= graze;

	// the film's colour: an azure blue, with patches of magenta and of green about five texels wide, drifting over the
	// body. The view shifts them a little (magenta toward the grazing edges, green face on) and one slowly gains on the
	// other. Small patches and these thresholds keep every squid mostly blue at any time: magenta takes 14 % of the
	// body on average and a third at most, green 10 % and a quarter (simulated over the six phases, 400 s and three
	// view angles; with patches of eight texels, or a stronger pull of the view, a squid was at times mostly magenta:
	// lilac all over, not blue). Each colour has its own amount (0.5 = those shares; 1 = 40 % on average, 59 % at
	// most): it moves the colour's threshold, and below a fifth of 0.5 it fades the colour out, to none at 0.
	float2 at = cell * (1.0 / 5.0) + self.phase * 13.0;
	float sway = 0.04 * sin(6.2831853 * (t * 0.03 + self.phase));
	float wm = smoothstep(0.64, 0.86, shadeSquidNoise(at + float2(t * 0.040, -t * 0.027)) + 0.12 * graze + sway + (magenta - 0.5) * 0.5);
	float wg = smoothstep(0.62, 0.84, shadeSquidNoise(at * 1.13 + float2(17.3 - t * 0.031, 5.1 + t * 0.022)) + 0.15 * (0.35 - graze) - sway
		+ (green - 0.5) * 0.5);
	wm *= 0.75 * min(magenta * 10.0, 1.0);
	wg *= 0.75 * min(green * 10.0, 1.0) * (1.0 - wm);
	float3 film = float3(0.10, 0.40, 0.95) * (1.0 - wm - wg) + float3(0.58, 0.16, 0.90) * wm + float3(0.06, 0.78, 0.55) * wg;
	// under the world's light: the film's colours, a little paler, with the texture's light and dark in them (by day a
	// clear blue squid; paler than that, the body went grey)
	q.albedo = half3(mix(lin, mix(film, float3(1.0), 0.15) * min(lum * 3.0, 1.0), irid));
	film = mix(lin * (0.25 / max(lum, 0.02)), film, irid); // (iridescence 0: the texture's own hue, at the film's level)

	// the body's glow: breathing, brighter on its outlines and where the view grazes it
	float breath = 1.0 - pulse * 0.35 * (0.5 - 0.5 * cos(6.2831853 * (t * 0.19 + self.phase)));
	float band = sin(6.2831853 * (cell.y * (1.0 / 26.0) - t * 0.16 + self.phase));
	band = wave * pow(max(band, 0.0), 8.0); // a band of light running down the texture's rows: along the body, down the tentacles
	float tone = 0.45 + 0.55 * min(lum * (1.0 / 0.287), 1.6);
	float3 glow = film * (bodyGlow * form * (breath * (tone + rim * (1.2 * edge + 1.5 * graze)) + 1.6 * band));

	// the light points: each on its own slow cycle (neighbouring texels together: a point is 2 x 2 of them)
	if (points > 0.0 && pointGlow > 0.0) {
		float tw = shadeSquidNoise(cell * (1.0 / 5.0) + 31.7) * 2.0 + self.phase;
		float k1 = 0.5 + 0.5 * sin(6.2831853 * (t * 0.21 + tw)), k2 = 0.5 + 0.5 * sin(6.2831853 * (t * 0.083 - tw * 1.7));
		float twinkle = mix(1.0, 0.12 + 2.2 * k1 * k1 * (0.4 + 0.6 * k2), pulse);
		glow += mix(float3(0.55, 0.88, 1.0), film * 2.0, 0.35) * (pointGlow * points * twinkle * (1.0 + 1.5 * band));
	}

	// glints: one of the model's texels in six, each flashing for about half a second every five to nine (a round dot
	// where the texture is finer than the model's texels)
	float2 spot = floor(cell);
	uint id = shadeHash(uint(spot.x) * 0x8da6b343u ^ shadeHash(uint(spot.y) * 0xd8163841u ^ 0x51u));
	float g1 = float(id & 0xFFFFu) * (1.0 / 65536.0), g2 = float(id >> 16) * (1.0 / 65536.0);
	if (g2 < 0.16) {
		float flash = pow(max(sin(6.2831853 * (t * (0.11 + 0.625 * g2) + g1)), 0.0), 30.0);
		flash *= 1.0 - smoothstep(0.2, 0.5, length(cell - spot - 0.5));
		glow += mix(float3(0.9, 0.95, 1.0), film * 2.0, 0.5) * (pointGlow * 0.45 * pulse * flash);
	}
	q.glow = glow * own;
	q.level = 0.35 * bodyGlow * own;
	// the body is clear between its light points and its outlines, less so where the view grazes it
	float dense = max(max(points, 0.7 * edge), 0.6 * graze);
	q.alpha = opacity >= 0.995 ? 1.0 : saturate(opacity + (1.0 - opacity) * dense);
	q.lit = litOpacity >= 0.995 ? 1.0 : saturate(litOpacity + (1.0 - litOpacity) * dense);
	return q;
}
#endif

#endif
