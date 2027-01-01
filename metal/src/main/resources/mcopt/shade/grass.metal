// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// 3D generated grass blades prototype (roadmap item #14, ShadeGrass.java / mcgrass.m).
// Draws procedural tapered, curved blades exclusively on exposed grass block tops (never on foliage blocks).
// Uses three distance LOD tiers with deterministic blade placement so higher-LOD blades shrink seamlessly into the
// ground as blocks approach each tier boundary. Wind, gusts and player/mob push match ownSway (terrain.metal).
//
// Bindings:
//   buffer(0)   GrassParams              per-draw settings & LOD counts (CPU)
//   buffer(1)   ShadeSway                foliage sway/push struct and trample map (docs/dev/GRASS.md)
//   buffer(2)   device const GrassBlock* camera-relative grass block records (16 bytes each)
//   buffer(16)  ShadeFrame               shade global
//   buffer(17)  ShadeLook                shade global
//   buffer(18)  ShadeGpu                 shade global
//   buffer(19)  ShadeResources           shade global (cloudShadow transmittance map)
//   texture(16) depth2d_array<float>     sun/moon shadow map
//   sampler(12) comparison sampler       shadow PCF sampler
//   texture(17) texture2d<half>          sky-view LUT
//   sampler(13) linear clamp sampler     LUT sampler

struct GrassBlock {
	int x, y, z;   // block min corner relative to cameraBlock; y bits 24..27 adj count (0..32), 28..31 cardinal edge mask (-X,+X,-Z,+Z)
	uint packed;   // bits 0..7 R, 8..15 G, 16..23 B (sRGB biome grass colour), 24..27 sky light, 28..31 block light
};

struct GrassParams {
	float4 shape;       // x height (blocks), y width (blocks), z bend/arch, w clump variation
	float4 dist;        // x renderDist, y lod1Dist, z lod2Dist, w fadeStartDist
	float4 look;        // x rootAo, y tipTint, z brightness, w flags (bit 0: shadows, bit 1: debugLod, bit 2: nonTapered)
	float4 lod;         // x bladesInDraw, y vertsPerBlade, z drawLod (0/1/2), w segments (1..8)
	float4 lodDensity;  // x lod0Blades, y lod1Blades, z lod2Blades, w pushRadiusScale
	float4 motion;      // x windMult, y pushMult, z transWidth, w widthBoost (1.0 / 1.38 / 1.85)
	uint4  range;       // x blockStart, y blockCount, z adjScale (float bits), w taper (float bits)
};

struct GrassSway {
	float4 phase;       // wobble time phases (radians)
	float4 wind;        // x, z unit wind direction, y weather-boosted strength, w gust phase
	float4 amp;         // unused here (grass uses motion.x)
	float4 info;        // xy class map (unused), z pushers in use (0..32), w push strength (0..1)
	float4 push[32];     // camera-relative feet centre xyz, w reach radius (blocks)
	float4 pushH[8];    // entity heights (blocks), four per vector
	float4 leafPhase;   // unused here
	float4 trample;  // x style (0 off, 1 springy, 2 trampled), y recover seconds, zw the camera in map cells
	uint2 map[9216]; // 96 x 96 cells of half a block
};

// The trample map (TrampleMap.java): what walked near c (camera-relative). xy the sideways lean, z how far it presses down.
static inline float3 swayTrample(constant GrassSway &sw, float3 c) {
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


struct GrassOut {
	float4 position [[position]];
	float3 worldPos [[user(locn0)]];     // camera-relative position (blocks)
	half3  albedo [[user(locn1)]];       // linear base grass albedo
	half3  normal [[user(locn2)]];       // tilted world-space blade normal
	half2  light [[user(locn3)]];        // x skyLight (0..1), y blockLight (0..1)
	half2  meta [[user(locn4)]];         // x height frac t (0 root .. 1 tip), y blade shade/debug
	float4 ground [[user(locn6)]];       // xyz the blade's root on the block top, w the block's vanilla corner AO there
	half2  occl [[user(locn5)]];         // fake self-occlusion: x how far out of the clump (0 buried .. 1 open), y neighbour shadow
	half3 colored [[user(locn8)]]; // the coloured light volume here (placed lights with a colour of their own)
};

static inline float grassHash01(uint x) {
	return float(shadeHash(x) >> 8) * (1.0 / 16777216.0);
}

static inline GrassOut grassDegenerate() {
	GrassOut o;
	o.position = float4(0.0, 0.0, -2.0, 1.0);
	o.worldPos = float3(0.0);
	o.albedo = half3(0.0h);
	o.normal = half3(0.0h, 1.0h, 0.0h);
	o.light = half2(0.0h);
	o.meta = half2(0.0h);
	o.occl = half2(1.0h);
	o.ground = float4(0.0, 0.0, 0.0, 1.0);
	return o;
}

static inline GrassOut grassBlade(uint vid, uint iid, constant GrassParams &gp, constant GrassSway &sw,
                                  device const GrassBlock *blocks, constant ShadeFrame &sf, bool ground) {
	uint bladesInDraw = max(1u, uint(gp.lod.x + 0.5));
	uint vertsPerBlade = max(3u, uint(gp.lod.y + 0.5));
	uint segments = clamp(uint(gp.lod.w + 0.5), 1u, 8u);
	uint bladeIdx = vid / vertsPerBlade;
	uint vIdx = vid - bladeIdx * vertsPerBlade;
	if (bladeIdx >= bladesInDraw) return grassDegenerate();

	GrassBlock blk = blocks[gp.range.x + iid];
	// Unpack adjacent grass count (0..32) and cardinal same-Y edge mask (-X,+X,-Z,+Z) from upper byte of blk.y
	uint yMeta = as_type<uint>(blk.y) >> 24;
	uint adj = yMeta & 15u;
	uint edgeMask = (yMeta >> 4) & 15u;
	int relY = (blk.y << 18) >> 18;
	uint aoBits = ((as_type<uint>(blk.y) >> 14) & 3u) | (((as_type<uint>(blk.y) >> 18) & 63u) << 2);
	uint plantNear = (as_type<uint>(blk.y) >> 16) & 3u; // short/tall grass: 1 beside this block, 2 on it
	// Exact world block coords relative to cameraBlock, converted to camera-relative float space
	float3 camBlock = sf.cameraBlock.xyz;
	float3 camFract = sf.cameraFract.xyz;
	int3 wBlock = int3(blk.x, relY, blk.z) + int3(camBlock);

	// Distance from camera to block top centre
	float3 blockOrigin = float3(blk.x, relY, blk.z) - camFract;
	float3 blockCenter = blockOrigin + float3(0.5, 1.0, 0.5);
	float blockDist = length(blockCenter.xz);

	float renderDist = gp.dist.x;
	if (blockDist > renderDist + 1.0) return grassDegenerate();

	// Per-blade deterministic hashes keyed to wrapped world block position + blade index
	// Keeping blade index stable across LOD tiers prevents popping when blocks change bucket.
	uint bx = uint(wBlock.x & 1023);
	uint by = uint(wBlock.y & 255);
	uint bz = uint(wBlock.z & 1023);
	uint blockSeed = shadeHash(bx * 73856093u ^ by * 19349663u ^ bz * 83492791u);
	uint s0 = shadeHash(blockSeed ^ (bladeIdx * 0x9E3779B9u + 0x7F4A7C15u));
	uint s1 = shadeHash(s0 ^ 0x85EBCA6Bu);
	uint s2 = shadeHash(s1 ^ 0xC2B2AE35u);

	float rx = grassHash01(s0);
	float rz = grassHash01(s1);
	float rYaw = grassHash01(s2);
	float rH = grassHash01(s0 ^ 0x27D4EB2Fu);
	float rLean = grassHash01(s1 ^ 0x165667B1u);
	float rCol = grassHash01(s2 ^ 0xD3A2646Cu);
	float rTwist = grassHash01(s0 ^ 0x517CC1B7u) - 0.5;

	// Tuck blades inside real exposed edges, but fill completely (and knit slightly across seams) where connected to grass
	float xLo = (edgeMask & 1u) != 0u ? -0.04 : 0.05;
	float xHi = (edgeMask & 2u) != 0u ?  1.04 : 0.95;
	float zLo = (edgeMask & 4u) != 0u ? -0.04 : 0.05;
	float zHi = (edgeMask & 8u) != 0u ?  1.04 : 0.95;

	// Group blades softly into 4 organic mini-tufts. The tuft pull keeps blades away from the borders, so it only applies
	// toward exposed sides: on the half facing a grass neighbour the blade keeps its raw position and can land anywhere
	uint tuftId = bladeIdx & 3u;
	uint ts0 = shadeHash(blockSeed ^ (tuftId * 0x45D9F3Bu + 0x119DE1F3u));
	float2 tuftCenter = float2(grassHash01(ts0), grassHash01(ts0 ^ 0x94D049BBu));
	float2 rXZ = float2(rx, rz);
	bool2 grassSide = bool2((edgeMask & (rx < 0.5 ? 1u : 2u)) != 0u, (edgeMask & (rz < 0.5 ? 4u : 8u)) != 0u);
	float2 uXZ = select(mix(tuftCenter, rXZ, 0.72), rXZ, grassSide);
	float2 localXZ = float2(mix(xLo, xHi, uXZ.x), mix(zLo, zHi, uXZ.y));

	// Compute smooth LOD scale so blades shrink smoothly to zero before their tier drops them
	float lod1Dist = gp.dist.y;
	float lod2Dist = gp.dist.z;
	float fadeStart = gp.dist.w;
	float transW = max(1.0, gp.motion.z);
	uint lod1Blades = max(1u, uint(gp.lodDensity.y + 0.5));
	uint lod2Blades = max(1u, uint(gp.lodDensity.z + 0.5));

	float fade = 1.0 - smoothstep(fadeStart, renderDist, blockDist);
	if (bladeIdx >= lod1Blades) {
		fade *= 1.0 - smoothstep(max(0.0, lod1Dist - transW), lod1Dist, blockDist);
	} else if (bladeIdx >= lod2Blades) {
		fade *= 1.0 - smoothstep(max(0.0, lod2Dist - transW), lod2Dist, blockDist);
	}
	if (fade <= 0.01) return grassDegenerate();

	// Meadow adjacency height scaling: isolated grass blocks stay short/trimmed, surrounded meadow blocks grow taller
	float adj01 = clamp(float(adj) * (1.0 / 8.0), 0.0, 1.0);
	float adjBoost = as_type<float>(gp.range.z);
	float edgeFactor = mix(1.0, mix(0.38, 1.18, adj01 * adj01 * 0.35 + adj01 * 0.65), min(adjBoost, 1.0));
	if (adjBoost > 1.0) edgeFactor *= mix(1.0, mix(0.65, 1.35, adj01), min(adjBoost - 1.0, 1.0));

	// Clump patch noise (low-frequency world XZ variation for natural taller/shorter meadows)
	float2 worldXZ = float2(wBlock.xz & 1023) + float2(rx, rz);
	float clump = 0.5 + 0.5 * sin(worldXZ.x * 0.37 + cos(worldXZ.y * 0.29) * 1.3)
		* cos(worldXZ.y * 0.31 - sin(worldXZ.x * 0.23) * 1.1);
	float varAmt = gp.shape.w;
	float hClump = mix(1.0, 0.55 + 0.90 * clump, min(varAmt, 1.5));
	float bladeH = gp.shape.x * (0.62 + 0.72 * rH) * hClump * edgeFactor * fade;
	bladeH *= plantNear == 2u ? 1.45 : (plantNear == 1u ? 1.22 : 1.0);
	if (bladeH <= 0.008) return grassDegenerate();
	float bladeW = gp.shape.y * gp.motion.w * (0.80 + 0.40 * rH) * mix(1.0, mix(0.84, 1.08, adj01), min(adjBoost, 1.0)) * mix(0.6, 1.0, fade);

	// Slight edge padding & slight root sink so blades stay grounded on slopes and grazing angles
	float3 rootPos = blockOrigin + float3(localXZ.x, 0.986, localXZ.y);

	uint flags = uint(gp.look.w + 0.5);
	bool nonTapered = (flags & 4u) != 0u;
	// Blob shadow: one very soft oval per blade on the block top. A circle at noon, stretching away from the sun as it
	// gets low
	if (ground) {
		float contactFade = 1.0 - smoothstep(lod1Dist * 0.6, lod1Dist, blockDist);
		if (contactFade <= 0.01) return grassDegenerate();
		const float2 corners[6] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0),
		                            float2(-1.0, -1.0), float2(1.0, 1.0), float2(-1.0, 1.0) };
		float2 q = corners[vIdx % 6u];
		float3 L = sf.lightDirWorld.xyz;
		float flatLen = length(L.xz);
		float2 away = flatLen > 1e-4 ? -L.xz / flatLen : float2(1.0, 0.0);
		float2 across = float2(-away.y, away.x);
		float stretch = clamp(1.0 / max(L.y, 0.34), 1.0, 2.9);
		float radius = max(bladeW * 4.0, 0.14);
		float2 mid = rootPos.xz + away * (radius * (stretch - 1.0) * 0.8);
		float2 at = mid + away * (q.x * radius * stretch) + across * (q.y * radius);
		// Never leave the block on an exposed side, or the shadow would hang in the air over a drop
		float2 lo = float2((edgeMask & 1u) != 0u ? -0.6 : 0.0, (edgeMask & 4u) != 0u ? -0.6 : 0.0);
		float2 hi = float2((edgeMask & 2u) != 0u ?  1.6 : 1.0, (edgeMask & 8u) != 0u ?  1.6 : 1.0);
		at = clamp(at, blockOrigin.xz + lo, blockOrigin.xz + hi);
		float3 g = float3(at.x, blockOrigin.y + 1.002, at.y);
		GrassOut c = grassDegenerate();
		float4 clipPos = sf.viewProj * float4(g, 1.0);
		c.position = float4(clipPos.x, -clipPos.y, clipPos.z, clipPos.w);
		c.worldPos = g;
		c.light = half2(half(float((blk.packed >> 24) & 15u) / 15.0), 0.0h);
		// Many ovals overlap, so each one's darkness follows how many there are and how big: a meadow ends up equally
		// shaded at any blade density or sun height
		float coverage = gp.lod.x * 3.14159 * radius * radius * stretch / 3.0;
		float each = min(0.20, 0.26 / max(coverage, 0.1));
		c.meta = half2(half(contactFade * each), 0.0h);
		// from the clamped point, so trimming at an edge cuts the oval instead of squashing it
		c.occl = half2(half(dot(at - mid, away) / (radius * stretch)), half(dot(at - mid, across) / radius));
		return c;
	}
	float taperAmt = as_type<float>(gp.range.w);

	// Build blade strip from triangle list vertex index:
	//   tapered:     last segment collapses to a sharp tip triangle (3 * (2*segments - 1) verts)
	//   non-tapered: every segment is a full quad ribbon (6 * segments verts)
	uint tri = vIdx / 3u;
	uint corner = vIdx - tri * 3u;
	uint lastQuadTri = nonTapered ? (2u * segments) : (2u * segments - 1u);
	float side = 0.0;
	float t = 0.0;
	if (tri < lastQuadTri) {
		uint seg = tri >> 1;
		float t0 = float(seg) / float(segments);
		float t1 = float(seg + 1u) / float(segments);
		if ((tri & 1u) == 0u) {
			side = corner == 0u ? -0.5 : 0.5;
			t = corner == 2u ? t1 : t0;
		} else {
			side = corner == 1u ? 0.5 : -0.5;
			t = corner == 0u ? t0 : t1;
		}
	} else {
		float t0 = float(segments - 1u) / float(segments);
		side = corner == 0u ? -0.5 : (corner == 1u ? 0.5 : 0.0);
		t = corner == 2u ? 1.0 : t0;
	}

	// Blade width profile:
	//   tapered:     graceful swell near lower third, narrowing cleanly according to taperAmt to a fine point
	//   non-tapered: crisp rectangular blade (taperAmt gently narrows the tip when raised above 0)
	float wProfile;
	if (nonTapered) {
		float topNarrow = clamp((taperAmt - 1.0) * 0.45, 0.0, 0.55);
		wProfile = mix(1.0, 1.0 - topNarrow * t, t);
	} else {
		float falloff = mix(0.45, 1.45, clamp(taperAmt * 0.5, 0.0, 1.0));
		wProfile = pow(max(0.0, 1.0 - t), falloff) * (1.0 + 0.24 * sin(t * 3.14159265));
	}

	float yaw = rYaw * 6.2831853;
	// Subtle axial twist along the blade so light catches facets organically
	float twist = rTwist * 0.45 * t;
	float2 fwd = float2(-sin(yaw + twist), cos(yaw + twist));
	float2 right = float2(fwd.y, -fwd.x);

	float bend = gp.shape.z;
	// Natural arching curve: stands nearly upright at root, curls gently forward & down near tip
	float curve = t * t * (0.65 + 0.35 * t);
	float arch = bend * (0.14 + 0.34 * rLean) * curve * bladeH;
	float3 p = rootPos;
	p.xz += right * (side * bladeW * wProfile) + fwd * arch;
	p.y += t * bladeH - arch * (0.30 * bend + 0.08 * t);

	// Light unpack (0..15 -> 0..1)
	float sky01 = float((blk.packed >> 24) & 15u) / 15.0;
	float block01 = float((blk.packed >> 28) & 15u) / 15.0;

	// Wind sway + gust fronts + entity push (matches ownSway in own/terrain.metal)
	float w = t * t;
	float3 d = float3(0.0);
	float windMult = gp.motion.x;
	float windGate = smoothstep(0.45, 0.90, sky01) * sw.wind.y * windMult;
	if (windGate > 0.0 && w > 0.0) {
		// Continuous world-space phase so wind ripples roll across block boundaries instead of pulsing in 1x1 squares
		float ph = (sin(worldXZ.x * 0.53 + worldXZ.y * 0.41) + cos(worldXZ.x * 0.29 - worldXZ.y * 0.61) * 0.5) * 1.4 + rYaw * 0.9;
		float2 dir = sw.wind.xz;
		float2 wSide = float2(-dir.y, dir.x);
		float front = 0.5 + 0.5 * sin(sw.wind.w - dot(dir, worldXZ) * (6.2831853 / 24.0));
		float wob = sin(sw.phase.y + ph) + 0.4 * sin(sw.phase.w + 2.0 * ph);
		float amp = 0.20 * windGate * (0.55 + 0.55 * bladeH);
		d.xz = (dir * (0.3 + 0.7 * front * front + 0.3 * wob) + wSide * 0.3 * sin(sw.phase.x + 1.7 * ph)) * (amp * w);
	}

	float liveAmt = 0.0; // how hard something standing here pushes: the map gives way to it
	int nPush = int(sw.info.z);
	float pushStrength = sw.info.w * gp.motion.y;
	if (nPush > 0 && pushStrength > 0.0 && w > 0.0) {
		float pushRadScale = gp.lodDensity.w;
		float pushFade = 1.0 - smoothstep(24.0, 48.0, blockDist);
		for (int i = 0; i < nPush; i++) {
			float4 e = sw.push[i];
			float eh = sw.pushH[i >> 2][i & 3];
			float code = floor(eh / 64.0); // a footprint's strength (ShadeFoliage.trail); 0 for live entities
			eh -= code * 64.0;
			float3 r = rootPos - e.xyz;
			float vfade = smoothstep(-1.1, -0.4, r.y) * (1.0 - smoothstep(eh, eh + 0.5, r.y));
			if (vfade <= 0.0) continue;
			float dist = length(r.xz);
			float reach = max(0.3, e.w * pushRadScale);
			float f = 1.0 - smoothstep(0.1, reach, dist);
			if (f <= 0.0) continue;
			f *= f * (3.0 - 2.0 * f);
			f *= (1.0 - code / 512.0) * vfade;
			liveAmt = max(liveAmt, f);
			float2 away = (dist > 0.001 ? r.xz / dist : sw.wind.xz) * smoothstep(0.0, 0.45, dist);
			d.xz += away * (f * 0.55 * pushStrength * w * pushFade);
			d.y -= f * 0.25 * pushStrength * w * pushFade;
		}
	}
	if (pushStrength > 0.0 && w > 0.0) {
		float3 tm = swayTrample(sw, rootPos) * ((1.0 - saturate(liveAmt)) * pushStrength * w * (1.0 - smoothstep(24.0, 48.0, blockDist)));
		d.xz += tm.xy * 0.55;
		d.y -= tm.z * 0.25;
	}
	// Preserve approximate blade length when bent sideways by strong wind/player push
	float swayLen2 = dot(d.xz, d.xz);
	d.y -= min(swayLen2 * 0.35 / max(bladeH, 0.1), t * bladeH * 0.55);
	p += d;

	// Biome grass tint -> linear RGB scaled to match vanilla grass_block_top grayscale texture reflectance (~0.42 linear)
	half3 biomeSrgb = half3(float(blk.packed & 255u), float((blk.packed >> 8) & 255u), float((blk.packed >> 16) & 255u)) * (1.0h / 255.0h);
	half3 baseLin = shadeToLinear(biomeSrgb) * 0.37h * half(gp.look.z); // 0.37: close to the grass block's own top
	float colVar = (rCol - 0.5) * 0.22 * varAmt + (clump - 0.5) * 0.18 * varAmt;
	baseLin *= half(max(0.45, 1.0 + colVar));
	// Very subtle hue drift: each blade leans a little yellow or blue-green, plus broad drier and fresher patches
	float hue = (grassHash01(s2 ^ 0x6C8E9CF5u) - 0.5) + (grassHash01(s2 ^ 0x1B873593u) - 0.5) * 0.3 + (clump - 0.5) * 0.7;
	baseLin *= half3(1.0 + 0.13 * hue, 1.0 + 0.02 * hue, 1.0 - 0.16 * hue);
	// Root darkening (contact AO right on the grass block) + subtle warm sunlit tips
	float rootShade = mix(1.0 - gp.look.x * 0.25, 1.0, pow(t, 0.72));
	half3 tipTint = mix(half3(1.0h), half3(1.18h, 1.16h, 0.72h), half(clamp(t * t * gp.look.y * 0.48, 0.0, 0.85)));
	half3 col = baseLin * half(rootShade) * tipTint;

	// Tilt blade normal gently from up toward face normal so sun/sky catches individual blades
	float3 nTilt = normalize(float3(fwd.x * (0.28 + 0.35 * t), 1.0, fwd.y * (0.28 + 0.35 * t)));

	float4 clip = sf.viewProj * float4(p, 1.0);
	GrassOut o;
	o.position = float4(clip.x, -clip.y, clip.z, clip.w); // Metal row order, reversed Z
	o.worldPos = p;
	o.albedo = col;
	o.normal = half3(nTilt);
	o.light = half2(half(sky01), half(block01));
	o.meta = half2(half(t), half(gp.lod.z));
	// The block's smooth-lighting AO, blended between its four corners at the root
	float2 at = saturate(rootPos.xz - blockOrigin.xz);
	float4 aoCorner = 1.0 - 0.2 * float4(float(aoBits & 3u), float((aoBits >> 2) & 3u), float((aoBits >> 4) & 3u), float((aoBits >> 6) & 3u));
	o.ground = float4(rootPos, mix(mix(aoCorner.x, aoCorner.y, at.x), mix(aoCorner.z, aoCorner.w, at.x), at.y));
	// Cheap fake self-occlusion: low points and short blades sit deeper in the clump, and about a third of the
	// blades are dimmed as if a neighbour stood between them and the sun
	float open = saturate(t * (0.62 + 0.72 * rH) * 0.95);
	float neighbourShade = grassHash01(s2 ^ 0x2545F491u) < 0.35 ? 0.96 : 1.0;
	o.occl = half2(half(open), half(neighbourShade));
	return o;
}

vertex GrassOut grass_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                         constant GrassParams &gp [[buffer(0)]],
                         constant GrassSway &sw [[buffer(1)]],
                         device const GrassBlock *blocks [[buffer(2)]],
                         constant ShadeFrame &sf [[buffer(16)]]
#ifdef SHADE_COLOR_LIGHT
	, texture3d<float> clFine [[texture(33)]], texture3d<float> clCoarse [[texture(34)]], constant ShadeColorLights &clh [[buffer(15)]]
#endif
) {
	GrassOut o = grassBlade(vid, iid, gp, sw, blocks, sf, false);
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

vertex GrassOut grass_ground_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                                constant GrassParams &gp [[buffer(0)]],
                                constant GrassSway &sw [[buffer(1)]],
                                device const GrassBlock *blocks [[buffer(2)]],
                                constant ShadeFrame &sf [[buffer(16)]]) {
	if ((uint(gp.look.w + 0.5) & 1u) == 0u) return grassDegenerate();
	return grassBlade(vid, iid, gp, sw, blocks, sf, true);
}

// Multiplied onto the block top already in the target. Darkest at the middle, no visible rim.
fragment float4 grass_ground_fs(GrassOut in [[stage_in]],
                                constant ShadeFrame &sf [[buffer(16)]],
                                constant ShadeLook &sl [[buffer(17)]],
                                constant ShadeResources &sr [[buffer(19)]],
                                depth2d_array<float> shadowMap [[texture(16)]],
                                sampler shadowCompare [[sampler(12)]]) {
	float2 uv = float2(in.occl);
	float edge = saturate(1.0 - dot(uv, uv));
	float strength = float(in.meta.x) * edge * edge;
	if (strength < 0.003) discard_fragment();
	// A block that is already shaded (terrain, trees, plants, clouds) gets little extra darkening
	if (in.light.x > 0.05h) {
		half lit = shadeShadow(shadowMap, shadowCompare, sf, in.worldPos, half3(0.0h, 1.0h, 0.0h), false);
#ifdef MCOPT_HDR
		if (in.light.x > 0.3h && lit > 0.0h) lit *= half(shadeCloudShadow(in.worldPos, sl, sr.cloudShadow));
#endif
		strength *= mix(0.4, 1.0, float(lit));
	}
	strength *= mix(0.5, 1.0, float(in.light.x));
	return float4(float3(1.0 - strength), 1.0);
}

// Rain darkening, the same curve the grass block underneath gets (weather_surface.metal shadeWetSurface + shadeWetAlbedo for
// an open top face), plus a little extra: standing blades otherwise read brighter than the soaked ground around them.
static inline half3 grassWet(half3 albedo, float3 p, half sky, constant ShadeFrame &sf, constant ShadeLook &sl) {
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
static inline float3 grassSheen(float3 p, float3 n, float tip, half sky, half shadow, constant ShadeFrame &sf, constant ShadeLook &sl,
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

fragment float4 grass_fs(GrassOut in [[stage_in]],
                         bool frontFacing [[front_facing]],
                         constant GrassParams &gp [[buffer(0)]],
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
	float3 p = in.worldPos;
	half3 n = normalize(in.normal);
	if (!frontFacing) n.xz = -n.xz;
	// Blend slightly more upward near root so blades match the grass block top lighting smoothly
	n = normalize(mix(half3(0.0h, 1.0h, 0.0h), n, in.meta.x * 0.75h + 0.25h));

	half skyLight = in.light.x;
	half blockLight = in.light.y;
	half3 albedo = in.albedo;

	uint flags = uint(gp.look.w + 0.5);
	bool useShadows = (flags & 1u) != 0u;
	bool debugLod = (flags & 2u) != 0u;

	if (debugLod) {
		int tier = int(in.meta.y + 0.5);
		albedo = tier == 0 ? half3(0.10h, 0.85h, 0.15h) : (tier == 1 ? half3(0.95h, 0.85h, 0.10h) : half3(0.95h, 0.15h, 0.10h));
		albedo *= half(0.45 + 0.55 * float(in.meta.x));
	}

	// The same soft (PCSS) shadow lookup the real foliage uses, so blades are shaded like the plants around them
	half shadow = useShadows && skyLight > 0.05h
		? shadeShadow2(shadowMap, shadowCompare, sf, sl, p, half3(0.0h, 1.0h, 0.0h), true, true, in.position.xy, skyLight)
		: half(1.0h);
#ifdef MCOPT_HDR
	// Receive volumetric cloud shadows (matches terrain_own.metal shadeCloudShadow)
	if (skyLight > 0.3h && shadow > 0.0h) shadow *= half(shadeCloudShadow(p, sl, sr.cloudShadow));
#endif

	// Fake shadows and AO (not physical): direct light fades toward the bottom of the clump, and AO darkens the colour
	half open = in.occl.x;
	shadow *= mix(0.93h, 1.0h, open) * mix(in.occl.y, 1.0h, open * open);
	if (!debugLod) albedo *= mix(0.97h, 1.0h, open);

	// The same darkening as the block underneath: its corner AO (the block's colour is darkened before going linear)
	half blockAo = half(in.ground.w);
	if (!debugLod) albedo *= shadeToLinear(half3(blockAo)).x;

	if (!debugLod) albedo = grassWet(albedo, p, skyLight, sf, sl);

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
#ifdef SHADE_AO // ShadeResources only has aoPrev with this, and ShadeMsl.grass() does not define it
	// Screen-space AO at the root, from last frame's history as terrain_own.metal reads it
	uint packedScale = uint(sl.bounce.w);
	if (packedScale != 0 && sl.dimTint.y > 0.0) {
		float4 prev = sf.prevViewProj * float4(in.ground.xyz, 1.0);
		float2 uvPrev = prev.xy / max(prev.w, 1e-4) * 0.5 + 0.5;
		float2 size = float2(sr.aoPrev.get_width(), sr.aoPrev.get_height());
		float2 live = round(size * float2(packedScale & 4095u, packedScale >> 12) / 4095.0 * 2.0) * 0.5;
		constexpr sampler aoLinear(coord::pixel, filter::linear, address::clamp_to_edge);
		half2 ao = sr.aoPrev.sample(aoLinear, clamp(uvPrev * live - 0.25, 0.5, ceil(live) - 0.5)).rg;
		// looser depth test than the terrain's: the history may hold a blade in front of the root
		if (all(abs(uvPrev - 0.5) <= 0.5) && abs(float(ao.g) - prev.w) < max(0.5, 0.03 * prev.w)) {
			float visibility = float(pow(saturate(ao.r), half(sl.dimTint.y)));
			radiance *= mix(visibility, 1.0, 0.5 * float(shadow)); // less in direct sun
		}
	}
#endif
	// and the extra strength terrain_own.metal gives the corner AO at night
	float night = 1.0 - smoothstep(-0.17, -0.03, sf.sunDirWorld.y);
	float aoW = max(1.0 - smoothstep(0.10, 0.55, float(skyLight)), night * 0.65) * 0.70;
	radiance *= mix(1.0, float(blockAo * (0.5h + 0.5h * blockAo)), blockAo < 0.995h ? aoW : 0.0);

	if (!debugLod) radiance += grassSheen(p, float3(n), float(in.meta.x), skyLight, shadow, sf, sl, skyLut, skySampler);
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
	float ex = shadeExposure(sf, sg);
	float3 rgb = shadeFinish2(radiance, fogValue, sf, sl, ex);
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

struct GrassCastOut { float4 position [[position]]; float along; };

vertex GrassCastOut grass_cast_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                                  constant GrassParams &gp [[buffer(0)]],
                                  constant GrassSway &sw [[buffer(1)]],
                                  device const GrassBlock *blocks [[buffer(2)]],
                                  constant ShadeFrame &sf [[buffer(16)]],
                                  constant FloraCascade &cascade [[buffer(4)]],
                                  constant float4 &shift [[buffer(5)]]) {
	GrassOut g = grassBlade(vid, iid, gp, sw, blocks, sf, false);
	GrassCastOut o;
	o.position = floraCastPos(g.worldPos, cascade, shift.xyz); // a degenerate blade stays one point
	o.along = float(g.meta.x); // 0 at the root, 1 at the tip
	return o;
}

// A thin blade lets some light through: most texels at the root, fewer toward the tip. The receivers' filter averages the
// pattern into a soft shadow, densest where the blades meet the ground
fragment void grass_cast_fs(GrassCastOut in [[stage_in]]) {
	float density = mix(0.45, 0.2, smoothstep(0.2, 1.0, in.along));
	const float bayer[16] = { 0.0, 8.0, 2.0, 10.0, 12.0, 4.0, 14.0, 6.0, 3.0, 11.0, 1.0, 9.0, 15.0, 7.0, 13.0, 5.0 };
	uint2 px = uint2(in.position.xy) & 3u;
	if ((bayer[px.y * 4u + px.x] + 0.5) / 16.0 > density) discard_fragment();
}
