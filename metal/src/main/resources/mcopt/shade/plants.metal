// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// 3D short and tall grass (ShadePlants.java, ShadePlantMesh.java, mcgrass.m). Instanced plant meshes in place of the
// vanilla cross models. Lighting, shadows and fog follow grass.metal; wind and pushers come from ShadeSway.
//
// Bindings:
//   buffer(0)   PlantParams
//   buffer(1)   PlantSway       ShadeFoliage's struct
//   buffer(2)   PlantInstance*  vertex
//   buffer(3)   PlantVertex*    vertex; the fragment stage reads the texture words at buffer(3)
//   buffer(16..19), texture(16..17), sampler(12..13)  as in grass.metal

struct PlantParams {
	float4 shape;  // x height, y wind, z push, w deform texture (1) or stiff pieces (0)
	float4 look;   // x dryness, y biome tint, z backlight, w flags (1 shadows, 2 pixel art)
	float4 dist;   // x far, y fade start, z brightness, w time (s)
};

struct PlantSway {
	float4 phase;
	float4 wind;      // x, z direction, y strength, w gust phase
	float4 amp;
	float4 info;      // z pushers in use, w push strength
	float4 push[32];
	float4 pushH[8];
	float4 leafPhase;
	float4 trample;  // x style (0 off, 1 springy, 2 trampled), y recover seconds, zw the camera in map cells
	uint2 map[9216]; // 96 x 96 cells of half a block
};

// The trample map (TrampleMap.java): what walked near c (camera-relative). xy the sideways lean, z how far it presses down.
static inline float3 swayTrample(constant PlantSway &sw, float3 c) {
	if (sw.trample.x < 0.5 || max(abs(c.x), abs(c.z)) > 23.0) return float3(0.0);
	float2 g = c.xz * 2.0 + sw.trample.zw - 0.5;
	int2 i0 = int2(floor(g));
	float2 t = g - floor(g);
	float3 sum = float3(0.0);
	for (int k = 0; k < 4; k++) {
		int2 o = int2(k & 1, k >> 1);
		int2 cell = ((i0 + o) % 96 + 96) % 96;
		uint2 v = sw.map[cell.y * 96 + cell.x];
		float amp = float(v.y >> 24) / 255.0;
		if (amp <= 0.0) continue;
		float age = as_type<float>(v.x);
		float w;
		if (sw.trample.x > 1.5) w = 1.0 - smoothstep(0.3, 1.0, age / sw.trample.y);
		else w = age < 1.4 ? exp(-3.0 * age) * cos(age * 13.82) * (1.0 - age / 1.4) : 0.0;
		float2 lean = float2(float(int(v.y << 24) >> 24), float(int(v.y << 16) >> 24)) / 127.0;
		float ry = c.y - float(int(v.y << 8) >> 24) * 0.25;
		float vfade = smoothstep(-1.1, -0.4, ry) * (1.0 - smoothstep(1.0, 1.5, ry));
		float bil = (o.x == 1 ? t.x : 1.0 - t.x) * (o.y == 1 ? t.y : 1.0 - t.y);
		sum += float3(lean, 1.0) * (amp * w * vfade * bil);
	}
	return sum;
}


struct PlantInstance {
	int x, y, z;   // block corner relative to cameraBlock
	uint packed;   // RGB biome grass colour, sky light, block light
};

struct PlantVertex {
	packed_float3 pos;
	float u;
	packed_float3 piv;   // the plant piece's foot
	float v;             // 0 root .. 1 tip
	packed_float3 own;   // where this ribbon joins
	float flex;
	uint tint;           // rgb / 1.25
	uint layer;          // layer | detail << 8
};

struct PlantOut {
	float4 position [[position]];
	float3 worldPos [[user(locn0)]];
	float2 uv [[user(locn1)]];
	half3 tint [[user(locn2)]];
	half3 biome [[user(locn3)]];
	half3 normal [[user(locn4)]];
	half2 light [[user(locn5)]];
	uint layer [[user(locn6), flat]];
	half3 colored [[user(locn8)]]; // the coloured light volume here (placed lights with a colour of their own)
};

// rigid turn of p about o, tipping "up" toward the horizontal direction l by length(l) radians
static inline float3 plantTip(float3 p, float3 o, float2 l) {
	float a = length(l);
	if (a < 0.0001) return p;
	float3 d = float3(l.x, 0.0, l.y) / a;
	float3 k = cross(float3(0.0, 1.0, 0.0), d);
	float3 v = p - o;
	return o + v * cos(a) + cross(k, v) * sin(a) + k * dot(k, v) * (1.0 - cos(a));
}

static inline PlantOut plantBody(uint vid, uint iid,
                          constant PlantParams &pp,
                          constant PlantSway &sw,
                          device const PlantInstance *inst,
                          device const PlantVertex *verts,
                          constant ShadeFrame &sf) {
	PlantVertex vert = verts[vid];
	PlantInstance it = inst[iid];
	int relY = (it.y << 16) >> 16;
	uint sides = uint(it.y >> 16) & 15u; // neighbouring grass: -X, +X, -Z, +Z
	int3 wBlock = int3(it.x, relY, it.z) + int3(sf.cameraBlock.xyz);
	float3 origin = float3(it.x, relY, it.z) - sf.cameraFract.xyz;
	uint seed = shadeHash(uint(wBlock.x & 1023) * 73856093u ^ uint(wBlock.y & 255) * 19349663u ^ uint(wBlock.z & 1023) * 83492791u);
	float yaw = float(seed >> 8) * (6.2831853 / 16777216.0);
	float cs = cos(yaw), sn = sin(yaw);
	float dist = length(origin.xz + 0.5);
	float grow = (1.0 - smoothstep(pp.dist.y, pp.dist.x, dist)) * pp.shape.x * (0.9 + 0.2 * float(seed & 255u) / 255.0);
	float3 pos = float3(vert.pos), piv = float3(vert.piv), own = float3(vert.own);
	pos.xz = float2(cs * pos.x - sn * pos.z, sn * pos.x + cs * pos.z);
	piv.xz = float2(cs * piv.x - sn * piv.z, sn * piv.x + cs * piv.z);
	own.xz = float2(cs * own.x - sn * own.z, sn * own.x + cs * own.z);
	float3 shape = pos; // before spreading, so the lighting normal stays the plant's own
	// Move each piece's foot out toward the sides that also grow grass, keeping its shape
	float2 spread = float2((sides & (piv.x < 0.0 ? 1u : 2u)) != 0u ? piv.x : 0.0,
	                       (sides & (piv.z < 0.0 ? 4u : 8u)) != 0u ? piv.z : 0.0) * 0.9;
	pos.xz += spread;
	piv.xz += spread;
	own.xz += spread;
	pos.y *= grow;
	piv.y *= grow;
	own.y *= grow;
	float3 root = origin + float3(0.5, 0.0, 0.5);
	float3 p = root + pos, P = root + piv, Q = root + own;
	// world-wrapped coordinates so wind ripples run across blocks and do not move with the camera
	float2 wxz = float2(wBlock.xz & 1023) + 0.5;
	float2 pw = wxz + pos.xz, Pw = wxz + piv.xz;

	float sky01 = float((it.packed >> 24) & 15u) / 15.0;
	float wind = smoothstep(0.45, 0.90, sky01) * sw.wind.y * pp.shape.y;
	float2 dir = sw.wind.xz;
	float time = pp.dist.w;
	int nPush = int(sw.info.z);
	float pushStrength = sw.info.w * pp.shape.z;
	bool stiff = pp.shape.w < 0.5;

	float2 lean = float2(0.0);
	float squash = 0.0;
	float2 shove = float2(0.0);
	float height = stiff ? 0.5 : saturate(pos.y);
	if (pushStrength > 0.0) {
		for (int i = 0; i < nPush; i++) {
			float4 e = sw.push[i];
			float eh = sw.pushH[i >> 2][i & 3];
			float code = floor(eh / 64.0);
			eh -= code * 64.0;
			float3 r = (stiff ? P : float3(p.x, root.y, p.z)) - e.xyz;
			float vfade = smoothstep(-1.1, -0.4, r.y) * (1.0 - smoothstep(eh, eh + 0.5, r.y));
			if (vfade <= 0.0) continue;
			float d = length(r.xz);
			float f = (1.0 - code / 512.0) * (1.0 - smoothstep(0.15, max(0.3, e.w), d)) * pushStrength * vfade;
			float2 away = (d > 0.001 ? r.xz / d : dir) * smoothstep(0.0, 0.45, d);
			lean += away * f * 1.1;
			shove += away * f * 0.35 * height;
			squash = max(squash, f);
		}
		float3 tm = swayTrample(sw, stiff ? P : float3(p.x, root.y, p.z)) * (pushStrength * (1.0 - saturate(squash / max(pushStrength, 1e-3))));
		lean += tm.xy * 1.1;
		shove += tm.xy * 0.35 * height;
		squash = max(squash, tm.z);
	}

	if (stiff) {
		// every blade and stem swings on its own foot as a stiff piece, so its texture keeps its shape
		float ph = Pw.x * 7.3 + Pw.y * 11.1;
		float g = 0.6 + 0.4 * sin(sw.wind.w - dot(dir, Pw) * (6.2831853 / 24.0));
		if (distance(p, Q) > 0.001 && distance(Q, P) > 0.001) // stems themselves don't flutter, their pieces do
			p = plantTip(p, Q, float2(sin(time * 3.7 + Pw.x * 13.0 + own.y * 9.0), cos(time * 3.1 + Pw.y * 17.0)) * (0.07 * wind));
		float2 l = dir * ((0.55 + 0.45 * sin(sw.phase.y + ph)) * g * wind * 0.22)
			+ float2(-dir.y, dir.x) * (0.2 * sin(sw.phase.z + ph * 1.7) * wind * 0.22) + lean;
		float m = length(l);
		if (m > 1.3) l *= 1.3 / m;
		p = plantTip(p, P, l);
	} else {
		float gust = 0.6 + 0.4 * sin(sw.wind.w - dot(dir, pw) * (6.2831853 / 24.0));
		float s = (0.55 + 0.45 * sin(sw.phase.y - pw.x * 2.0 + pw.y * 1.4)) * gust * wind * vert.flex;
		p.xz += dir * (s * 0.22);
		p.xz += float2(-dir.y, dir.x) * (sin(sw.phase.z + pw.y * 4.0 + pos.y * 3.0) * 0.025 * vert.flex * wind);
		p.y -= s * s * 0.07;
		p.xz += shove;
		p.y = root.y + (p.y - root.y) * (1.0 - 0.6 * saturate(squash));
	}
	// keep foliage from sinking into the ground when bent
	p.y = max(p.y, root.y - 0.02);

	float4 clip = sf.viewProj * float4(p, 1.0);
	PlantOut o;
	o.position = float4(clip.x, -clip.y, clip.z, clip.w);
	o.worldPos = p;
	o.uv = float2(vert.u, vert.v);
	o.tint = half3(float3(float(vert.tint & 255u), float((vert.tint >> 8) & 255u), float((vert.tint >> 16) & 255u)) * (1.25 / 255.0));
	float3 biome = float3(float(it.packed & 255u), float((it.packed >> 8) & 255u), float((it.packed >> 16) & 255u)) / 255.0;
	o.biome = half3(mix(float3(1.0), biome / float3(0.569, 0.741, 0.349), pp.look.y));
	o.normal = half3(normalize(float3(shape.x * 0.7, 1.0, shape.z * 0.7)));
	o.light = half2(half(sky01), half(float((it.packed >> 28) & 15u) / 15.0));
	o.layer = vert.layer;
	return o;
}

vertex PlantOut plants_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                          constant PlantParams &pp [[buffer(0)]],
                          constant PlantSway &sw [[buffer(1)]],
                          device const PlantInstance *inst [[buffer(2)]],
                          device const PlantVertex *verts [[buffer(3)]],
                          constant ShadeFrame &sf [[buffer(16)]]
#ifdef SHADE_COLOR_LIGHT
	, texture3d<float> clFine [[texture(33)]], texture3d<float> clCoarse [[texture(34)]], constant ShadeColorLights &clh [[buffer(15)]]
#endif
) {
	PlantOut o = plantBody(vid, iid, pp, sw, inst, verts, sf);
	o.colored = half3(0.0h);
#ifdef SHADE_COLOR_LIGHT
	// as own/terrain.metal samples it, just above the ground so the lookup is in air
	if (o.light.x + o.light.y > 0.0h && o.light.y >= 0.02h) {
		float3 w = o.worldPos + float3(0.0, 0.1, 0.0) + sf.cameraFract.xyz;
		float3 fw = floor(w);
		o.colored = half3(clamp(shadeColorLightAt(clh, clFine, clCoarse, int3(fw) + int3(sf.cameraBlock.xyz), w - fw,
			float(o.light.y), float(o.light.x)), -16.0, 16.0).rgb);
	}
#endif
	return o;
}

// premultiplied RGBA of one texel
static inline float4 plantTexel(device const uint *tex, uint at, int2 size, int2 c) {
	c = clamp(c, int2(0), size - 1);
	uint t = tex[at + uint(c.y * size.x + c.x)];
	return float4(float(t & 255u), float((t >> 8) & 255u), float((t >> 16) & 255u), float(t >> 24)) / 255.0;
}

// Block-sized pixels (32x, 16x): the piece is cut into texels of that size and each takes the average of nine points of
// the smooth texture, so a strand thinner than the texel still shows instead of falling between sample points
static inline float4 plantBlockTexel(device const uint *tex, uint layer, float2 uv) {
	uint head = ((layer >> 8) & 255u) * 3u;
	int2 size = int2(int(tex[head + 1u]), int(tex[head + 2u]));
	uint at = tex[head] + (layer & 255u) * uint(size.x * size.y);
	float2 count = max(float2(float((layer >> 16) & 255u), float(layer >> 24)), float2(1.0));
	float2 cell = min(floor(saturate(float2(uv.x, 1.0 - uv.y)) * count), count - 1.0);
	float4 sum = float4(0.0);
	for (int y = 0; y < 3; y++) {
		for (int x = 0; x < 3; x++) {
			float2 at01 = (cell + (float2(x, y) + 0.5) / 3.0) / count;
			sum += plantTexel(tex, at, size, int2(at01 * float2(size)));
		}
	}
	// premultiplied colour: the caller divides by alpha. A quarter covered is enough to keep the texel
	float a = sum.a / 9.0;
	return a < 0.22 ? float4(0.0) : float4(sum.rgb / max(sum.a, 1e-4), 1.0);
}

// Rain darkening, the same curve the grass block underneath gets (weather_surface.metal shadeWetSurface + shadeWetAlbedo for
// an open top face), plus a little extra: standing blades otherwise read brighter than the soaked ground around them.
static inline half3 plantWet(half3 albedo, float3 p, half sky, constant ShadeFrame &sf, constant ShadeLook &sl) {
	half open = smoothstep(0.90h, 0.995h, sky);
	float yAbs = p.y + sf.cameraFract.y + sf.cameraBlock.y;
	half rain = half(sl.wet.x) * open * shadeWxReach(yAbs, sf).y;
	if (rain <= 0.0h) return albedo;
	half om = rain * (shadeWxVegLight(sf) ? 0.33h : 1.0h);
	half ex = 1.0h + 0.65h * om;
	if (sl.water.x > 0.5) ex *= 1.0h + half(sl.waterAbs.x) * om;
	return pow(max(albedo, half3(1e-4h)), half3(ex)) * (1.0h - 0.08h * om);
}

// Water left on the blades: a thin sky reflection and a sun glint, stronger toward the tip. Driven by the same wetness as the
// ground (it stays for a while after the rain stops). Kept small so grazing views do not turn grey.
static inline float3 plantSheen(float3 p, float3 n, float tip, half sky, half shadow, constant ShadeFrame &sf, constant ShadeLook &sl,
                               texture2d<half> lut, sampler s) {
	float yAbs = p.y + sf.cameraFract.y + sf.cameraBlock.y;
	float wet = float(sl.wet.x) * float(smoothstep(0.90h, 0.995h, sky)) * float(shadeWxReach(yAbs, sf).y);
	if (wet <= 0.004) return float3(0.0);
	float3 v = normalize(p - shadeEye(sf.invViewProj));
	if (dot(n, v) > 0.0) n = -n;
	if (n.y < 0.0) n = -n;
	float fresnel = min(0.02 + 0.98 * pow(1.0 - saturate(abs(dot(n, v))), 5.0), 0.1);
	float3 r = reflect(v, n);
	r.y = max(r.y, 0.05);
	float3 sheen = shadeSkyLookup(normalize(r), lut, s, sf) * fresnel;
	float3 h = normalize(sf.lightDirWorld.xyz - v);
	sheen += sf.sunColor.rgb * (pow(saturate(dot(n, h)), 48.0) * float(shadow) * 0.2);
	return sheen * (wet * (0.35 + 0.65 * tip));
}

fragment float4 plants_fs(PlantOut in [[stage_in]],
                          constant PlantParams &pp [[buffer(0)]],
                          constant PlantSway &sw [[buffer(1)]],
                          device const uint *tex [[buffer(3)]],
                          constant ShadeFrame &sf [[buffer(16)]],
                          constant ShadeLook &sl [[buffer(17)]],
                          constant ShadeGpu &sg [[buffer(18)]],
                          constant ShadeResources &sr [[buffer(19)]],
                          depth2d_array<float> shadowMap [[texture(16)]],
                          sampler shadowCompare [[sampler(12)]],
                          texture2d<half> skyLut [[texture(17)]],
                          sampler skySampler [[sampler(13)]]
#ifdef SHADE_DYNLIGHT
	, constant ShadeDynLights &dl [[buffer(24)]], texture3d<half> dlIrr [[texture(24)]], texture3d<half> dlDir [[texture(25)]]
#endif
) {
	uint flags = uint(pp.look.w + 0.5);
	bool pixel = (flags & 2u) != 0u;
	uint head = ((pixel ? 3u : 0u) + ((in.layer >> 8) & 255u)) * 3u;
	int2 size = int2(int(tex[head + 1u]), int(tex[head + 2u]));
	uint at = tex[head] + (in.layer & 255u) * uint(size.x * size.y);
	float2 c = float2(in.uv.x, 1.0 - in.uv.y) * float2(size);
	float4 t;
	if ((flags & 4u) != 0u) {
		t = plantBlockTexel(tex, in.layer, in.uv);
	} else if (pixel) {
		t = plantTexel(tex, at, size, int2(c));
	} else {
		float2 b = c - 0.5;
		int2 i = int2(floor(b));
		float2 f = b - floor(b);
		t = mix(mix(plantTexel(tex, at, size, i), plantTexel(tex, at, size, i + int2(1, 0)), f.x),
		        mix(plantTexel(tex, at, size, i + int2(0, 1)), plantTexel(tex, at, size, i + int2(1, 1)), f.x), f.y);
	}
	if (t.a < 0.4) discard_fragment();

	float3 srgb = t.rgb / t.a * float3(in.tint) * float3(in.biome);
	float dry = pp.look.x;
	srgb = mix(srgb, dot(srgb, float3(0.3, 0.6, 0.1)) * float3(1.5, 1.2, 0.55), dry);
	half3 albedo = shadeToLinear(half3(saturate(srgb))) * half(0.85 * pp.dist.z);

	float3 p = in.worldPos;
	half3 n = normalize(in.normal);
	half skyLight = in.light.x;
	half blockLight = in.light.y;
	albedo = plantWet(albedo, p, skyLight, sf, sl);
	// The same soft shadow lookup the game's foliage and the grass blades use
	half shadow = (flags & 1u) != 0u && skyLight > 0.05h
		? shadeShadow2(shadowMap, shadowCompare, sf, sl, p + sf.lightDirWorld.xyz * 1.0, half3(0.0h, 1.0h, 0.0h), true, true, in.position.xy, skyLight)
		: half(1.0h);
#ifdef MCOPT_HDR
	if (skyLight > 0.3h && shadow > 0.0h) shadow *= half(shadeCloudShadow(p, sl, sr.cloudShadow));
#endif
	// Pale seed heads and plumes glowed in shade next to the darker leaves: tone them down there
	if ((in.layer & 255u) != 0u) albedo *= mix(0.75h, 1.0h, shadow);
	// No extra plant sheen or sun-facing glow, matching the grass blades
	half ember = shadeEmberWeight(albedo, albedo, skyLight, sf, sl);
	half3 emberAlbedo = ember > 0.0h ? shadeEmberAlbedo(albedo, ember) : albedo;
	// a light with its own colour (it takes red away: soul fire) keeps the plant's
	half flame = blockLight > 0.0h ? 1.0h - smoothstep(0.08h, 0.3h, -in.colored.r / max(shadeBlockCurve(blockLight, shadeIndoor(skyLight, sf), sl), 1e-3h)) : 0.0h;
	float3 radiance = shadeLit2(albedo, n, skyLight, blockLight, shadow, true, false, sf, sl, 0.0, p, 0.0h, false, ember * flame);
#ifdef SHADE_COLOR_LIGHT
	radiance = max(radiance + float3(blockLight > 0.0h ? mix(albedo, emberAlbedo, flame) : albedo) * sf.ambientBlock.xyz * float3(in.colored), 0.0);
#endif
	// grass gets no ambient occlusion, so in open shade it would glow next to the ground around it
	radiance *= mix(1.0, 0.8, (1.0 - float(shadow)) * float(shadeSkyCurve(skyLight)));
	radiance += plantSheen(p, float3(n), in.uv.y, skyLight, shadow, sf, sl, skyLut, skySampler);
#ifdef SHADE_DYNLIGHT
	// held items and other moving lights, from the same light volume the terrain reads. A held flame warms the green as a
	// placed one does; a held light of its own colour (soul torch) keeps it
	float3 moving = shadeCaveDynamicColor(skyLight, sf, sl)
		* shadeDynamicLightsVol(dl, dlIrr, dlDir, p, float3(0.0, 1.0, 0.0), true, blockLight);
	if (any(moving > 0.0)) {
		half warm = smoothstep(0.3h, 0.6h, half((moving.r - moving.b) / max(moving.r, 1e-4)));
		radiance += float3(mix(albedo, emberAlbedo, warm)) * moving;
	}
#endif
	float fogValue = shadeVanillaFog(p, sf.fogRange.xy, sf.fogRange.zw);
	radiance = shadeFogAir2(radiance, p, fogValue, 0.0, skyLut, skySampler, sf, sl); // the terrain's weather-aware fog
	float3 rgb = shadeFinish2(radiance, fogValue, sf, sl, shadeExposure(sf, sg));
	return float4(rgb, 1.0);
}

// ---- Casting into the near shadow map (mcgrass.m mc_flora_cast). The vertices are last frame's, so they are moved by the
// camera's movement since. ----
struct FloraCascade { float4x4 viewProj; float depthBias; float pad0; float pad1; float pad2; };

static inline float4 floraCastPos(float3 p, constant FloraCascade &cascade, float3 shift) {
	float4 c = cascade.viewProj * float4(p + shift, 1.0);
	c.z -= cascade.depthBias; // reversed Z: lower is farther from the light
	return c;
}

struct PlantCastOut { float4 position [[position]]; float2 uv; uint layer [[flat]]; };

vertex PlantCastOut plants_cast_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                                   constant PlantParams &pp [[buffer(0)]],
                                   constant PlantSway &sw [[buffer(1)]],
                                   device const PlantInstance *inst [[buffer(2)]],
                                   device const PlantVertex *verts [[buffer(3)]],
                                   constant ShadeFrame &sf [[buffer(16)]],
                                   constant FloraCascade &cascade [[buffer(4)]],
                                   constant float4 &shift [[buffer(5)]]) {
	PlantOut g = plantBody(vid, iid, pp, sw, inst, verts, sf);
	PlantCastOut o;
	o.position = floraCastPos(g.worldPos, cascade, shift.xyz);
	o.uv = g.uv;
	o.layer = g.layer;
	return o;
}

// The texture's cut-out shape, dithered so the thin parts cast lighter shadows
fragment void plants_cast_fs(PlantCastOut in [[stage_in]],
                             constant PlantParams &pp [[buffer(0)]],
                             device const uint *tex [[buffer(3)]]) {
	// Same rule as the game's other foliage: what is solid blocks the light fully (cut out by its texture). Only parts that
	// really let light through fill fewer shadow texels: seed heads, feathers, the fluffy plumes, and a little at leaf tips
	uint kind = in.layer & 255u; // 0 leaf/stem, 1 seed, 2 feather, 3 plume, 4 cattail
	float density = kind == 3u ? 0.35 : kind == 2u ? 0.5 : kind == 1u ? 0.6 : kind == 4u ? 1.0
		: mix(1.0, 0.8, smoothstep(0.6, 1.0, in.uv.y));
	const float bayer[16] = { 0.0, 8.0, 2.0, 10.0, 12.0, 4.0, 14.0, 6.0, 3.0, 11.0, 1.0, 9.0, 15.0, 7.0, 13.0, 5.0 };
	uint2 px = uint2(in.position.xy) & 3u;
	if ((bayer[px.y * 4u + px.x] + 0.5) / 16.0 > density) discard_fragment();
	bool pixel = (uint(pp.look.w + 0.5) & 2u) != 0u;
	uint head = ((pixel ? 3u : 0u) + ((in.layer >> 8) & 255u)) * 3u;
	int2 size = int2(int(tex[head + 1u]), int(tex[head + 2u]));
	uint at = tex[head] + (in.layer & 255u) * uint(size.x * size.y);
	float2 c = float2(in.uv.x, 1.0 - in.uv.y) * float2(size);
	bool blocky = (uint(pp.look.w + 0.5) & 4u) != 0u;
	float alpha = blocky ? plantBlockTexel(tex, in.layer, in.uv).a : plantTexel(tex, at, size, int2(c)).a;
	if (alpha < 0.4) discard_fragment();
}
