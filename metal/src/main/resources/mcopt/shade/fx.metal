/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
// Gameplay screen effects (docs/dev/GAMEPLAY_FX.md): hurt flash, low health, water ripples and droplets, fire heat.
// One full-screen pass in linear pre-exposed HDR, after TAAU / DoF and before bloom. Encoded only while something
// is visible. Self-contained (no shade prelude): it reads the scene and its own parameters, nothing else.
#include <metal_stdlib>
using namespace metal;

struct ShadeFxOut {
	float4 position [[position]];
	float2 uv;
};

struct ShadeFxParams {
	float4 health; // x: hurt flash, y: low health severity, z: heartbeat, w: time (s)
	float4 water;  // x: ripple age (s), y: ripple strength, z: film age (s), w: film strength (after surfacing)
	float4 other;  // x: fire, y: aspect (width / height), z: seed of this splash, w: poison
	float4 size;   // xy: the live sub-rect of the scene texture, z: wither, w: number of drops
	float4 extra;  // x: droplet shine (1 = the drops' specular dot and dark rim, 0 = only the water's bend)
};

vertex ShadeFxOut shade_fx_vs(uint id [[vertex_id]]) {
	float2 p = float2(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0);
	return { float4(p, 0.0, 1.0), float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5) };
}

inline float fxHash(float2 p) {
	return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453);
}

inline float fxNoise(float2 p) {
	float2 i = floor(p);
	float2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	float a = mix(fxHash(i), fxHash(i + float2(1.0, 0.0)), f.x);
	float b = mix(fxHash(i + float2(0.0, 1.0)), fxHash(i + float2(1.0, 1.0)), f.x);
	return mix(a, b, f.y);
}

// The drops come from ShadeDroplets (Java): these limits and FX_REACH must match it.
constant int FX_STREAKS = 16;
constant int FX_BULGES = 32;
constant int FX_DROPS = 96;
constant int FX_GRID_X = 12;
constant int FX_GRID_Y = 8;
constant float FX_REACH = 0.045; // drops further than this from a pixel don't count
constant float FX_BLEND = 0.014; // how wide the neck is where two drops join

struct ShadeFxDrops {
	float4 streaks[FX_STREAKS];              // x, top, head, radius
	float4 bulges[FX_BULGES];                // y, strength, x of its streak, half length
	float4 drops[FX_DROPS];                  // x, y, radius, seed + 64 * outline + stretch / 4
	uint4 cells[FX_GRID_X * FX_GRID_Y];      // which drops reach each screen cell, one bit each
};

inline float fxMeander(float y, float baseX) {
	float phase = baseX * 97.0;
	return 0.004 * sin(y * 23.0 + phase) + 0.003 * sin(y * 51.0 + phase * 1.7);
}

// All the drops near p (aspect-corrected screen space, y down) as one surface: a smooth union of their outlines, so
// drops that touch share one rim with a rounded neck. off: where the water bends the view; rim: its dark edge.
inline float fxDrops(float2 p, float aspect, constant ShadeFxDrops &d, thread float2 &off, thread float &rim,
	thread float &glint) {
	int cx = clamp(int(p.x / aspect * FX_GRID_X), 0, FX_GRID_X - 1);
	int cy = clamp(int(p.y * FX_GRID_Y), 0, FX_GRID_Y - 1);
	uint4 mask = d.cells[cy * FX_GRID_X + cx];
	float total = 0.0, radius = 0.0, outline = 0.0;
	float2 lens = float2(0.0, 0.0);
	for (int word = 0; word < 3; word++) {
		uint bits = mask[word];
		while (bits != 0) {
			float4 drop = d.drops[word * 32 + int(ctz(bits))];
			bits &= bits - 1;
			float seed = fmod(floor(drop.w), 64.0);
			float stretch = fract(drop.w) * 4.0;
			float squash = (0.9 + 0.25 * fract(seed * 0.618034)) * sqrt(stretch);
			float2 q = (p - drop.xy) / (drop.z * float2(1.0 / squash, squash));
			q.x *= 1.0 + 0.14 * (sqrt(q.y * q.y + 0.3) - q.y); // teardrop: narrower towards the top
			float len = length(q);
			if (len > 0.0001) { // a little uneven, so no two look alike
				len *= 1.0 + min(len * len, 1.0) * 0.07 * sin(atan2(q.y, q.x) * 2.0 + seed);
			}
			float dist = (len - 1.0) * drop.z;
			if (dist >= FX_REACH) continue;
			float w = exp(-dist / FX_BLEND) * (1.0 - smoothstep(FX_REACH * 0.6, FX_REACH, dist));
			total += w;
			radius += w * drop.z;
			outline += w * floor(drop.w / 64.0) / 15.0;
			lens += w * q;
		}
	}
	if (total <= 0.0) return 0.0;
	radius /= total;
	outline /= total;
	lens /= total;
	lens /= max(length(lens) / 1.2, 1.0);
	float n = clamp(1.0 - FX_BLEND * log(total) / radius, 0.0, 2.0); // 0 deep inside, 1 on the shared outline
	float cover = 1.0 - smoothstep(0.82, 1.0, n);
	if (cover <= 0.0) return 0.0;
	// water is a small lens: it shows the scene around it, upside down
	off += -lens * radius * (0.6 + 1.3 * n * n) * cover;
	rim = max(rim, smoothstep(0.55, 0.95, n) * cover * outline);
	glint = max(glint, (1.0 - smoothstep(0.0, 0.3, length(lens - float2(-0.35, -0.42)))) * cover);
	return cover;
}

// The wet trails behind running drops. Here and there water gathers into a bulge: the trail widens there, as one shape
// with one edge, and each bulge catches its own highlight. open: 0 where a drop already covers the pixel.
inline float fxStreaks(float2 p, float open, constant ShadeFxDrops &d, thread float2 &off, thread float &rim,
	thread float &glint) {
	float cover = 0.0;
	for (int i = 0; i < FX_STREAKS; i++) {
		float4 s = d.streaks[i]; // unused entries have radius 0
		float above = s.z - p.y;
		if (s.w <= 0.0 || above <= 0.0 || p.y <= s.y) continue;
		float dx = p.x - s.x - fxMeander(p.y, s.x);
		if (abs(dx) >= 1.1 * s.w) continue;
		float bulge = 0.0, dy = 0.0, t = 0.0;
		for (int j = 0; j < FX_BULGES; j++) {
			float4 k = d.bulges[j]; // unused entries have strength 0
			if (k.y <= 0.0 || k.z != s.x || abs(p.y - k.x) >= k.w) continue;
			float u = (p.y - k.x) / k.w;
			float swell = (1.0 - u * u) * (1.0 - u * u) * k.y;
			if (swell > bulge) {
				bulge = swell;
				dy = p.y - k.x;
				t = u;
			}
		}
		float width = s.w * (1.0 + 0.8 * bulge);
		float x = dx / width;
		float wet = (1.0 - smoothstep(0.1, 0.55, above)) * smoothstep(0.0, s.w * 1.6, above) * smoothstep(s.y, s.y + 0.04, p.y);
		float streak = (1.0 - smoothstep(0.25, 0.6, abs(x))) * wet * open;
		off += float2(-dx * 1.6, -dy * 0.35 * bulge) * streak;
		rim = max(rim, streak * 0.45);
		glint = max(glint, streak * smoothstep(0.1, 0.45, -x) * 0.35);
		float spot = 1.0 - smoothstep(0.0, 0.35, length(float2(x / 0.5, t) - float2(-0.35, -0.3)));
		glint = max(glint, spot * smoothstep(0.1, 0.5, bulge) * wet * open);
		cover = max(cover, streak * 0.5);
	}
	return cover;
}

// Thin veins running out from the middle, 0..1; shift gives each condition its own set.
inline float fxVeins(float2 centred, float2 sp, float shift) {
	float angle = atan2(centred.y, centred.x);
	float radius = length(centred);
	// two periodic coordinates around the centre, so there is no seam at +-pi
	float2 around = float2(cos(angle), sin(angle)) * 7.0 + float2(radius * 2.2 + shift, -radius * 1.7);
	float ridge = 1.0 - abs(fxNoise(around + fxNoise(sp * 9.0)) * 2.0 - 1.0);
	return ridge * ridge * ridge * ridge * ridge;
}

fragment float4 shade_fx_fs(ShadeFxOut in [[stage_in]], texture2d<float> scene [[texture(0)]],
	constant ShadeFxParams &p [[buffer(0)]]) {
	// the drops follow the parameters in the same buffer
	constant ShadeFxDrops &drops = *reinterpret_cast<constant ShadeFxDrops *>(&p + 1);
	constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);
	// The world image is stored bottom row first (seen in game): uv is in screen space, y down, and texture reads flip it.
	float2 uv = float2(in.uv.x, 1.0 - in.uv.y);
	float aspect = p.other.y;
	float2 sp = float2(uv.x * aspect, uv.y);
	float2 centred = float2((uv.x - 0.5) * 2.0, (uv.y - 0.5) * 2.0);
	float edge = smoothstep(0.35, 1.3, length(centred)); // 0 around the crosshair, 1 in the corners
	float time = p.health.w;
	float2 off = float2(0.0, 0.0); // in aspect-corrected units
	float lift = 0.0, rim = 0.0, glint = 0.0, soft = 0.0;

	// fire: hot air rising past the camera, strongest at the bottom and the sides, calm at the crosshair
	float fire = p.other.x;
	float fireMask = 0.0;
	if (fire > 0.0) {
		fireMask = fire * clamp(smoothstep(0.3, 1.0, uv.y) + 0.45 * edge, 0.0, 1.0);
		float2 n = sp * float2(9.0, 5.0) + float2(0.0, time * 3.2); // the pattern travels up
		float a = fxNoise(n) - 0.5;
		float b = fxNoise(n * 2.3 + float2(19.0, time * 2.0)) - 0.5;
		off += float2(a + 0.5 * b, 0.4 * b) * 0.02 * fireMask;
	}

	// entering water: one big ring shoots out from the middle, then the view keeps swaying until the water settles
	float age = p.water.x;
	if (p.water.y > 0.0) {
		float power = p.water.y * 0.6; // 100% is deliberately below the full amplitude
		float2 d = sp - float2(0.5 * aspect, 0.5);
		float dist = max(length(d), 0.0001);
		float2 dir = d / dist;
		// the crests are ragged: their radius and strength wander with the direction, and change as they travel
		float2 ring = dir * 3.0 + float2(p.other.z * 19.0, age * 1.6);
		float ragged = dist + (fxNoise(ring) - 0.5) * 0.14 + (fxNoise(ring * 2.6 + dist * 4.0) - 0.5) * 0.07;
		float x = age * 1.75 - ragged; // how far behind the front this pixel is
		float fade = clamp(1.0 - age / 2.2, 0.0, 1.0);
		float train = smoothstep(-0.12, 0.08, x) * exp(-max(x, 0.0) * 0.85); // several waves, the first the tallest
		float wave = sin(x * 23.0) * train * fade * power * (0.6 + 0.8 * fxNoise(ring * 1.7 + 41.0));
		wave *= smoothstep(0.0, 0.1, dist); // no pinch at the very centre
		off += dir * wave * 0.08 + float2(-dir.y, dir.x) * wave * (fxNoise(sp * 7.0 + age * 3.0) - 0.5) * 0.09;
		lift += max(wave, 0.0) * 0.16; // the crests catch a little light
		float calm = clamp(1.0 - age / 2.2, 0.0, 1.0);
		float behind = smoothstep(0.0, 0.3, age * 1.75 - dist); // only where the front has passed
		float2 n = sp * 3.5 + float2(age * 1.3, -age * 1.9);
		off += float2(fxNoise(n) - 0.5, fxNoise(n + 17.0) - 0.5) * 0.04 * calm * calm * behind * power;
	}

	// leaving water: a thin sheet runs off and uncovers the drops
	float drop = 0.0;
	float film = 0.0;
	if (p.water.w > 0.0) {
		float t = p.water.z;
		// a film over nearly the whole view that drains and tears apart within a blink, uncovering the drops
		float u = t / 0.8;
		if (u < 1.0) {
			float2 n = float2(sp.x * 3.2 + p.other.z * 13.0, sp.y * 2.2 - t * t * 3.0);
			float body = fxNoise(n) * 0.7 + fxNoise(n * 2.7) * 0.3 + (uv.y - 0.5) * 0.35; // the top clears first
			float level = mix(-0.25, 1.25, u * sqrt(u)) + (1.0 - min(p.water.w, 1.0)) * 0.3;
			film = smoothstep(level, level + 0.08, body);
			float2 m = n * 1.8 + float2(0.0, -t * 2.0);
			off += float2(fxNoise(m) - 0.5, fxNoise(m + 31.0) - 0.5) * 0.11 * film * (1.0 - 0.5 * u) * min(p.water.w, 1.5);
			float lip = film * (1.0 - film) * 4.0; // the torn edge of the film catches the light
			glint = max(glint, lip * 0.3);
			lift += 0.06 * film;
			soft = film * (1.0 - u);
		}
	}
	// drops left by the water or the rain
	float2 bend = float2(0.0, 0.0);
	float dropRim = 0.0, dropGlint = 0.0;
	if (p.size.w > 0.0) drop = fxDrops(sp, aspect, drops, bend, dropRim, dropGlint);
	drop = max(drop, fxStreaks(sp, 1.0 - drop, drops, bend, dropRim, dropGlint));
	off += bend * (1.0 - film);
	// droplet shine off (mcopt.shade.fx.droplets.shine): the drops keep bending the view, without their
	// specular dot (dropGlint) or their dark edge (dropRim, the applied rim below) -- only the water effect
	if (p.extra.x > 0.5) {
		rim = max(rim, dropRim * (1.0 - film));
		glint = max(glint, dropGlint);
	}

	// Clamp all five bilinear reads to active texel centres. clamp_to_edge alone sees the whole allocation under DRS.
	float2 activeRect = p.size.xy;
	float2 halfTexel = 0.5 / float2(scene.get_width(), scene.get_height());
	float2 activeUvMax = max(halfTexel, activeRect - halfTexel);
	float2 suv = clamp(in.uv + float2(off.x / aspect, -off.y), 0.0, 1.0) * activeRect;
	float3 c = scene.sample(linearClamp, clamp(suv, halfTexel, activeUvMax)).xyz;
	if (drop > 0.0) { // a faint colour fringe inside the drops
		float2 fringe = float2(off.x / aspect, -off.y) * 0.06;
		c.x = scene.sample(linearClamp, clamp(suv + fringe * activeRect, halfTexel, activeUvMax)).x;
		c.z = scene.sample(linearClamp, clamp(suv - fringe * activeRect, halfTexel, activeUvMax)).z;
	}
	if (soft > 0.0) { // seen through the film, the world is a little out of focus
		float2 spread = float2(0.006 / aspect, 0.006);
		float3 around = scene.sample(linearClamp, clamp(suv + spread * activeRect, halfTexel, activeUvMax)).xyz
			+ scene.sample(linearClamp, clamp(suv - spread * activeRect, halfTexel, activeUvMax)).xyz;
		c = mix(c, (c + around) / 3.0, soft);
	}
	c *= 1.0 + lift - 0.3 * rim;
	float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
	c += float3(1.0, 1.0, 1.0) * glint * (0.06 + 0.5 * luma);

	if (fireMask > 0.0) {
		float flicker = 0.75 + 0.5 * fxNoise(float2(time * 7.0, sp.x * 3.0));
		c += float3(0.13, 0.038, 0.004) * fireMask * smoothstep(0.45, 1.05, uv.y) * flicker;
	}

	// low health: the colour drains away (reds stay, so blood-red things stand out) and veins creep in with each beat
	float low = p.health.y;
	if (low > 0.0) {
		luma = dot(c, float3(0.2126, 0.7152, 0.0722));
		float redness = clamp((c.x - max(c.y, c.z)) / max(c.x, 0.0001), 0.0, 1.0);
		float drain = clamp(low * 0.85 * (1.0 - 0.8 * smoothstep(0.35, 0.8, redness)), 0.0, 1.0);
		c = mix(c, float3(luma, luma, luma), drain);
		float radius = length(centred);
		float veins = fxVeins(centred, sp, 0.0);
		float reach = smoothstep(0.82, 1.55, radius + veins * 0.3 + p.health.z * 0.14 * low);
		float3 blood = float3(0.11, 0.004, 0.003) + float3(0.22, 0.01, 0.008) * luma;
		c = mix(c, blood, clamp(reach * low * (0.8 + 0.2 * p.health.z), 0.0, 0.85));
	}

	// poison: a sickly green cast and green veins, both further in the worse it gets
	float poison = p.other.w;
	if (poison > 0.0) {
		luma = dot(c, float3(0.2126, 0.7152, 0.0722));
		c = mix(c, float3(luma * 0.8, luma * 1.12, luma * 0.55), 0.55 * poison);
		float veins = fxVeins(centred, sp, 31.0);
		float reach = smoothstep(1.15 - 0.4 * poison, 1.6, length(centred) + veins * 0.35 + p.health.z * 0.12);
		float3 bile = float3(0.012, 0.055, 0.004) + float3(0.04, 0.19, 0.015) * luma;
		c = mix(c, bile, clamp(reach * (0.45 + 0.45 * poison), 0.0, 0.85));
	}

	// wither: the picture greys and dims, black veins creep in and flakes of ash drift up from the edges
	float wither = p.size.z;
	if (wither > 0.0) {
		luma = dot(c, float3(0.2126, 0.7152, 0.0722));
		c = mix(c, float3(luma, luma, luma), 0.75 * wither) * (1.0 - 0.22 * wither);
		float veins = fxVeins(centred, sp, 67.0);
		float reach = smoothstep(1.15 - 0.45 * wither, 1.55, length(centred) + veins * 0.45 + p.health.z * 0.12);
		float2 n = sp * 38.0 + float2(fxNoise(sp * 6.0 + time * 0.4) * 2.0, time * 2.2);
		float ash = smoothstep(0.72, 0.86, fxNoise(n)) * smoothstep(1.0 - 0.6 * wither, 1.4, length(centred));
		c = mix(c, float3(0.002, 0.0016, 0.002), clamp(max(reach * (0.55 + 0.45 * wither), ash * 0.85), 0.0, 0.94));
	}

	// hurt: a short red wash, mostly at the edges
	float hurt = p.health.x;
	if (hurt > 0.0) {
		float3 red = c * float3(1.1, 0.4, 0.35) + float3(0.14, 0.004, 0.002);
		if (poison > 0.0) red = c * float3(0.55, 1.0, 0.35) + float3(0.012, 0.09, 0.004);
		if (wither > 0.0) red = c * float3(0.22, 0.18, 0.22);
		c = mix(c, red, clamp(hurt * (0.12 + 0.6 * edge), 0.0, 1.0));
	}
	return float4(c, 1.0);
}
