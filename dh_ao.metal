// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// Custom screen-space ambient occlusion for Distant Horizons' LODs (replaces DH's own SSAO, which ShadeDh turns off).
// Prepended to dh_far_fade.fs.metal (ShadeDh.register) when SHADE_DH_AO is defined; nothing here is compiled otherwise.
//
// Why here: the LODs are not in the game's main depth (the final pass can't see them), and the far fade is the one stage
// that sees DH's own depth texture together with DH's clip -> camera-relative world matrix (invMvmProj). So the AO is
// computed from DH's depth in that pass, per LOD pixel, and multiplies the LOD colour before it is composited.
//
// Method: horizon-based (HBAO / GTAO-style), no forward projection needed:
//  - positions are rebuilt from depth with invMvmProj (camera-relative blocks);
//  - the normal comes from the depth's neighbours and is snapped to the nearest axis (LOD geometry is made of axis-aligned
//    boxes, so a snapped normal is exact and has no noise on flat tops / walls); where both sides of a pixel jump in depth
//    (a silhouette, a thin feature) there is no reliable normal and the pixel gets no AO;
//  - DIRS screen directions (rotated per pixel and per frame by interleaved gradient noise; TAAU averages the frames),
//    STEPS taps each; for every tap the elevation of the tap above the tangent plane, weighted by a distance falloff; the
//    highest tap per direction is that direction's horizon, the mean over directions is the occlusion;
//  - the world radius grows with distance (the LODs' cells do), and is clamped in pixels;
//  - fades out with distance (depth precision and aerial haze make it useless far out) and skips LOD water (alpha < 1:
//    DH's depth there is the sea floor).
//
// Tunables (compile-time defines, ShadeDh.register from -Dmcopt.shade.dh.ao.*):
//   SHADE_DH_AO_DIRS, SHADE_DH_AO_STEPS     taps = DIRS * STEPS depth reads per pixel
//   SHADE_DH_AO_RADIUS, SHADE_DH_AO_SCALE   world radius in blocks = RADIUS + SCALE * distance
//   SHADE_DH_AO_MAXPX                       screen radius cap, pixels at 1080 rows (scaled with the target's height)
//   SHADE_DH_AO_STRENGTH, SHADE_DH_AO_POWER 0..1 darkening, and the curve of the result
//   SHADE_DH_AO_BIAS                        elevation (sine) below which a tap doesn't occlude
//   SHADE_DH_AO_FADE_START, _END            blocks: AO full before START, gone past END

#ifdef SHADE_DH_AO

// DH's depth texel at integer coordinates -> camera-relative position (blocks); w = 0 where the texel isn't a surface
static inline float4 dhAoPos(texture2d<float> depth, int2 px, int2 dims, float4x4 inv, uint zeroToOne) {
	px = clamp(px, int2(0), dims - 1);
	float z = depth.read(uint2(px)).x;
	float2 uv = (float2(px) + 0.5) / float2(dims);
	float4 ndc = zeroToOne != 0u ? float4(uv * 2.0 - 1.0, z, 1.0) : float4(float3(uv, z) * 2.0 - 1.0, 1.0);
	float4 e = inv * ndc;
	if (!(e.w > 1e-6)) return float4(0.0);
	float3 p = e.xyz / e.w;
	return float4(p, (isfinite(p.x) && isfinite(p.y) && isfinite(p.z)) ? 1.0 : 0.0);
}

// Interleaved gradient noise (Jimenez): cheap, well distributed over a 2D neighbourhood, a different pattern each frame
static inline float dhAoNoise(float2 px, int frame) {
	return fract(52.9829189 * fract(dot(px + 5.588238 * float(frame & 63), float2(0.06711056, 0.00583715))));
}

// 1 = open, 0 = fully occluded. centre: this pixel's integer coordinates; z: its depth (already read by the caller);
// frame: ShadeFrame.flags2.x; projY: ShadeFrame.proj[1][1] (cot(fov / 2): blocks per pixel at a distance)
static float dhAmbientOcclusion(texture2d<float> depth, int2 centre, float z, float4x4 inv, uint zeroToOne, float startFade, float endFade,
                                int frame, float projY) {
	int2 dims = int2(depth.get_width(), depth.get_height());
	float2 uv0 = (float2(centre) + 0.5) / float2(dims);
	float4 nd = zeroToOne != 0u ? float4(uv0 * 2.0 - 1.0, z, 1.0) : float4(float3(uv0, z) * 2.0 - 1.0, 1.0);
	float4 e0 = inv * nd;
	if (!(e0.w > 1e-6)) return 1.0;
	float3 P = e0.xyz / e0.w;
	float d = length(P);
	// distance fade first: most of the screen's far terrain costs nothing
	float fadeFar = max(startFade, endFade);
	float fade = 1.0 - smoothstep(SHADE_DH_AO_FADE_START, min(SHADE_DH_AO_FADE_END, fadeFar > 0.0 ? fadeFar : SHADE_DH_AO_FADE_END), d);
	if (fade <= 0.001 || !(d > 1e-3)) return 1.0;

	// ---- normal from the neighbours (the smaller step on each axis), snapped to the dominant axis ----
	float4 pL = dhAoPos(depth, centre + int2(-1, 0), dims, inv, zeroToOne), pR = dhAoPos(depth, centre + int2(1, 0), dims, inv, zeroToOne);
	float4 pU = dhAoPos(depth, centre + int2(0, -1), dims, inv, zeroToOne), pD = dhAoPos(depth, centre + int2(0, 1), dims, inv, zeroToOne);
	float dl = pL.w > 0.0 ? abs(length(pL.xyz) - d) : 1e9, dr = pR.w > 0.0 ? abs(length(pR.xyz) - d) : 1e9;
	float du = pU.w > 0.0 ? abs(length(pU.xyz) - d) : 1e9, dv = pD.w > 0.0 ? abs(length(pD.xyz) - d) : 1e9;
	float edge = 0.08 * d + 0.5; // a step larger than this on both sides: a silhouette, no usable normal
	if (min(dl, dr) > edge || min(du, dv) > edge) return 1.0;
	float3 tx = dr < dl ? pR.xyz - P : P - pL.xyz;
	float3 ty = dv < du ? pD.xyz - P : P - pU.xyz;
	float3 n = cross(tx, ty);
	float nl = length(n);
	if (!(nl > 1e-9)) return 1.0;
	n /= nl;
	if (dot(n, P) > 0.0) n = -n; // toward the camera (the origin)
	float3 an = abs(n);
	n = an.x >= an.y && an.x >= an.z ? float3(sign(n.x), 0.0, 0.0) : (an.y >= an.z ? float3(0.0, sign(n.y), 0.0) : float3(0.0, 0.0, sign(n.z)));
	if (dot(n, P) > -0.02 * d) return 1.0; // a face seen edge-on (or from behind: the snap went wrong): leave it alone

	// ---- radius: blocks, then pixels (capped; the world radius shrinks with the cap) ----
	float pxWorld = d * 2.0 / (max(projY, 1e-3) * float(dims.y)); // blocks per pixel at this distance
	float radius = SHADE_DH_AO_RADIUS + SHADE_DH_AO_SCALE * d;
	float rPx = clamp(radius / pxWorld, 2.0, SHADE_DH_AO_MAXPX * float(dims.y) / 1080.0);
	radius = rPx * pxWorld;
	float invR2 = 1.0 / (radius * radius);

	float2 px = float2(centre);
	float n1 = dhAoNoise(px, frame), n2 = dhAoNoise(px.yx + 17.0, frame * 3 + 1);
	float occ = 0.0;
	for (int i = 0; i < SHADE_DH_AO_DIRS; i++) {
		float a = (float(i) + n1) * (6.2831853 / float(SHADE_DH_AO_DIRS));
		float2 dir = float2(cos(a), sin(a));
		float horizon = 0.0;
		for (int j = 0; j < SHADE_DH_AO_STEPS; j++) {
			float t = (float(j) + n2) / float(SHADE_DH_AO_STEPS);
			float r = max(1.5, rPx * t * t); // denser near the pixel, where contact shadows live
			float4 S = dhAoPos(depth, centre + int2(round(dir * r)), dims, inv, zeroToOne);
			if (S.w <= 0.0) continue;
			float3 v = S.xyz - P;
			float d2 = dot(v, v);
			if (d2 >= radius * radius || d2 < 1e-6) continue;
			float h = dot(v, n) * rsqrt(d2) - SHADE_DH_AO_BIAS;
			horizon = max(horizon, h * (1.0 - d2 * invR2));
		}
		occ += horizon;
	}
	occ = saturate(occ / float(SHADE_DH_AO_DIRS) / (1.0 - SHADE_DH_AO_BIAS));
	float ao = 1.0 - saturate(SHADE_DH_AO_STRENGTH * fade) * occ;
	return pow(ao, SHADE_DH_AO_POWER);
}

#endif
