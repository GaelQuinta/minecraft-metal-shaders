// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// The black hole preview's kernel (run.sh puts shade_m2.metal's hash and black-hole sections in front of it): a camera aimed at
// the End's key light (ShadeDims.END_ELEVATION 55, END_AZIMUTH 30), where the hole sits; a stand-in End sky behind it (the
// palette's zenith / horizon gradient, ShadeDims.putSky's colours roughly linearised, a test star field and band); the real
// shadeBlackHole in between, with its disk scaled as shadeEndSky scales it; a plain tone curve. It shows the lensing and the
// disk, not the game's End sky or exposure.

struct PreviewParams {
	float shadowR;  // rad
	float gain;
	float time;     // s
	float fovY;     // rad
	float exposure;
	float aimOffset; // rad: the camera turned this far off the hole (seam checks)
	uint2 size;
	uint noBackground; // 1: the hole alone, for timing (the test star field costs more than the hole)
};

static float3 previewStars(float3 s, float pixelAngle) {
	const float K = 300.0;
	float3 p = s * K;
	int3 c0 = int3(floor(p));
	float3 sum = float3(0.0);
	for (int i = 0; i < 27; i++) {
		int3 c = c0 + int3(i % 3 - 1, (i / 3) % 3 - 1, i / 9 - 1);
		uint h = shadeHash3(c, 0x51ed27u);
		if (shadeHash01(h) > 0.06) continue;
		float3 star = float3(c) + float3(shadeHash01(h ^ 0x1u), shadeHash01(h ^ 0x2u), shadeHash01(h ^ 0x3u));
		float3 d = normalize(star);
		float ang = length(s - d); // chord ~ angle
		float sigma = 0.9 * pixelAngle;
		float flux = pow(shadeHash01(h ^ 0x4u), 6.0) * 6.0 + 0.15;
		float t = shadeHash01(h ^ 0x5u);
		float3 col = mix(float3(0.75, 0.85, 1.0), float3(1.0, 0.85, 0.7), t);
		sum += col * flux * exp(-0.5 * ang * ang / (sigma * sigma));
	}
	return sum;
}

static float3 previewBand(float3 s) {
	const float ct = 0.4540, st = 0.8910;
	float3 g = float3(s.x, ct * s.y - st * s.z, st * s.y + ct * s.z);
	float n = shadeBhNoise(float2(atan2(g.y, g.x) * 9.0, g.z * 30.0), 1 << 20);
	return float3(0.55, 0.35, 0.95) * exp(-g.z * g.z / 0.02) * (0.25 + 0.35 * n) * 0.12; // a violet nebula band
}

// shadeEndGradient with the palette's 0x07050F zenith and 0x1C1230 horizon (linear, / E_REF)
static float3 previewEndGradient(float y) {
	float h = saturate(1.0 - abs(y));
	float3 sky = mix(float3(0.0024, 0.0018, 0.0058), float3(0.0128, 0.0072, 0.035), h * h * h);
	return sky * (y < 0.0 ? mix(1.0, 0.3, saturate(-y * 1.6)) : 1.0);
}

kernel void bh_preview(texture2d<half, access::write> out [[texture(0)]], constant PreviewParams &p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
	if (gid.x >= p.size.x || gid.y >= p.size.y) return;
	const float3 bh = float3(0.2868, 0.8192, 0.4967); // the End's key light: elevation 55, azimuth 30 (ShadeDims.endDirection)
	float3 up0 = normalize(float3(0.0, 1.0, 0.0) - bh * bh.y);
	float3 right0 = cross(bh, up0);
	float3 fwd = normalize(bh * cos(p.aimOffset) + right0 * sin(p.aimOffset));
	float3 right = normalize(cross(fwd, up0)), up = cross(right, fwd);
	float tanH = tan(0.5 * p.fovY);
	float aspect = float(p.size.x) / float(p.size.y);
	float2 ndc = (float2(gid) + 0.5) / float2(p.size) * 2.0 - 1.0;
	float3 s = normalize(fwd + right * (ndc.x * tanH * aspect) - up * (ndc.y * tanH));
	float pixelAngle = 2.0 * tanH / float(p.size.y);
	float4 hole = shadeBlackHole(s, bh, float3(0.0, 1.0, 0.0), p.shadowR, p.gain, p.time);
	float3 bg = p.noBackground != 0 ? float3(0.02) : previewEndGradient(s.y) + previewStars(s, pixelAngle) * 0.25 + previewBand(s);
	// shadeEndSky: the disk x 1.5 |the beams' colour| (0x9A6AFF, linear / E_REF: |(0.37, 0.17, 1.16)| = 1.23)
	float3 c = bg * hole.a + hole.rgb * (1.5 * 1.23);
	c *= p.exposure;
	c = c / (1.0 + c);
	c = pow(c, float3(1.0 / 2.2));
	out.write(half4(half3(c), 1.0h), gid);
}
