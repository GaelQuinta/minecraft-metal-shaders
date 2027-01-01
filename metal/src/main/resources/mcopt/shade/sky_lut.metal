// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// The sky-view LUT pass (mcshade.m, mc_shade_lut_render): once per frame, before the sky draws, the atmosphere's radiance for
// every texel's direction (shade_common.metal: shadeLutDirection, shadeSkyRadiance) into a SHADE_LUT_W x SHADE_LUT_H
// RGBA16Float target (with the art layer's golden-hour gain, ShadeLook at buffer(17)). 10k pixels of the 8-sample scattering integral instead of 6 million: ~0.01 ms instead of ~3 ms at
// 3024x1964. Loaded after shade_common.metal.

struct ShadeLutOut { float4 position [[position]]; };

vertex ShadeLutOut shade_lut_vs(uint vid [[vertex_id]]) {
	ShadeLutOut out;
	out.position = float4(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0, 0.0, 1.0);
	return out;
}

// (night horizon) mcopt.shade.nightHorizon: the low night sky toward a clear night's blue (a night photograph's horizon) in
// place of the table's lilac grey, at the same luminance, in the lowest ~16 degrees. Baked into this table, so the sky, the
// water's reflections, the border fog and the far clouds all fade into the same colour (applied to the sky's picture alone it
// left the reflections and the border fog lilac: a pale ghost round far terrain). Moonlight turns it a deeper blue, with a
// tenth of the moon's share greyed (both nothing at the new moon). Not in rain; fades in with the night.
static inline float3 shadeNightGlow(float3 sky, float3 dir, constant ShadeFrame &f) {
	float k = smoothstep(0.10, 0.22, -f.sunDirWorld.w) * (1.0 - f.weather.x);
	if (k <= 0.0) return sky;
	float low = 1.0 - smoothstep(0.0, 0.28, abs(dir.y));
	float moon = f.moonDirWorld.w * smoothstep(-0.05, 0.25, f.moonDirWorld.y); // the moon's phase and height
	float3 base = mix(float3(0.10, 0.85, 1.0), float3(0.10, 0.42, 1.0), 0.60 + 0.42 * moon); // teal, bluer by moonlight
	base /= shadeLuma(base);
	float3 o = mix(sky, shadeLuma(sky) * base, k * low);
	return mix(o, float3(shadeLuma(o)), 0.10 * moon * low * k);
}

fragment half4 shade_lut_fs(ShadeLutOut in [[stage_in]], constant ShadeFrame &f [[buffer(16)]], constant ShadeLook &L [[buffer(17)]]) {
	float2 uv = (in.position.xy - 0.5) / float2(SHADE_LUT_W - 1, SHADE_LUT_H - 1);
	float3 transmittance;
	float3 dir = shadeLutDirection(uv, f);
	bool art = L.skyGoldH.w > 0.5; // M3 sunset art (mcopt.shade.sunsetArt)
	float3 sky = shadeSkyRadiance(art ? shadeSunsetStretch(dir, f.sunDirWorld.xyz, f.sunDirWorld.w, f.weather.x) : dir, f, transmittance, art, false);
	// M2 art layer: the golden hour's warm horizon and rose upper sky (ShadeLook.skyGold*), strongest toward the sun; baked
	// into the LUT so the sky, its reflections and the fog into the sky behind terrain all agree
	float2 hz = dir.xz, sz = f.sunDirWorld.xz;
	float toward = dot(hz, hz) > 1e-8 && dot(sz, sz) > 1e-8 ? dot(normalize(hz), normalize(sz)) * 0.5 + 0.5 : 0.5;
	float3 gain = mix(L.skyGoldH.rgb, L.skyGoldZ.rgb, smoothstep(0.02, 0.55, abs(dir.y)));
	gain = mix(float3(1.0), max(gain, 0.0), art ? 0.15 + 0.85 * toward * toward : 0.55 + 0.45 * toward); // art: little gold away from the sun
	sky *= gain;
	sky *= L.look2b.rgb; // (1.2.9 look pass, Look2 sky: a deeper blue by day, a blue-violet blue hour; 1 = 1.2.8)
	// M3: the evening sky's hue toward rose (upper sky, a little mauve) and peach (lower), at the same luminance: the warm
	// pink-gold evening of the studied packs, our sun, rays and blue top kept (ShadeLook.skyGoldZ.w, 0 by day)
	float rose = L.skyGoldZ.w;
	if (rose > 0.0 && dir.y > 0.03) {
		float up = smoothstep(0.08, 0.6, dir.y);
		float3 tint = mix(float3(1.6, 1.0, 0.6), float3(1.6, 0.88, 0.86), up); // gold-peach low, warm rose high (was mauve: read lilac-grey)
		tint /= dot(tint, float3(0.2126, 0.7152, 0.0722));
		float l = dot(sky, float3(0.2126, 0.7152, 0.0722));
		// the gold horizon band stays as it is (smoothstep from 0.03): only the sky above it turns
		float w = rose * (0.55 + 0.45 * toward) * (1.0 - 0.3 * smoothstep(0.55, 1.0, dir.y)) * smoothstep(0.03, 0.2, dir.y);
		sky = mix(sky, l * tint, w);
	}
	// Deepen the high sky as moonlight takes over, leaving the horizon and its fog match alone.
	float night = smoothstep(0.10, 0.22, -f.sunDirWorld.w);
	sky *= 1.0 - 0.22 * night * smoothstep(0.08, 1.0, dir.y);
	if ((L.tier.y & SHADE_FEATURE_NIGHT_HORIZON) != 0) sky = shadeNightGlow(sky, dir, f);
	// (fantasy style) The pastel sky (Fantasy.pct("pastelSky"), ShadeLook.fantasyPost.w). A sky's two dials are how bright it is
	// and how much colour it carries, and pastel is the one corner every other control here moves away from: the gold, rose and
	// blue-hour terms all push CHROMA, so a high, soft storybook sky had no way to be asked for.
	//
	// Two steps. First the chroma is pulled out at constant luminance, so at a full pull the hue is kept and only its distance
	// from neutral shrinks, toward a faint violet-white rather than a flat grey. Then the high sky is lifted by up to 18%,
	// weighted toward what is already bright: a pastel sky is also a HIGH one, and that small brightening is the half of it that
	// no amount of desaturation buys. The lift is the only thing here that moves exposure, and it only reaches the top of the
	// dome, so what the sky lights the world with is otherwise left alone.
	//
	// It runs AFTER the rose and the blue-hour gain, so a pastel evening is still a pink evening: the warm hues survive, thin. It
	// is baked into the LUT, not applied to the finished frame, so the water's reflections, the fog fading into the sky behind
	// terrain and the clouds' sky light all agree with the sky above them (no seam at the horizon).
	float pastel = L.fantasyPost.w;
	if (pastel > 0.0) {
		float3 lw = float3(0.2126, 0.7152, 0.0722);
		float l = dot(sky, lw);
		// the tint the colour is pulled toward: very slightly cool and violet, never a neutral grey. Normalised by its own
		// luma, so at a full pull the sky keeps exactly the brightness it had and only its chroma has moved.
		float3 pale = float3(0.94, 0.96, 1.10);
		pale *= l / max(dot(pale, lw), 1e-4);
		float k = saturate(pastel);
		sky = mix(sky, pale, k);
		// and the high sky lifted, most where the sky is already bright: a soft, open vault
		sky *= 1.0 + k * 0.18 * smoothstep(0.3, 1.0, saturate(l / max(l + 1.0, 1e-3)));
	}
	// Apply also to the art tint added above, so reducing the atmospheric chroma can't be undone by the rose overlay.
	// Alpha carries the scattering integral's view transmittance for stars and the Milky Way.
	return half4(half3(min(shadeAwaySunset(sky, dir, f), 60000.0)), half(shadeLuma(transmittance)));
}
