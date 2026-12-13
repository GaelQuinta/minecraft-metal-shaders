// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// FT1: vertex stage for Distant Horizons' LOD terrain (pipelines distanthorizons:opaque_terrain / transparent_terrain),
// written for mcopt's shade model; it replaces DH's own stage (ShadeDh registers it). Only DH's data interface is shared
// (vertex attributes and uniform blocks, read from mcopt's translation of its pipeline): the decoding below is ours. DH's
// lightmap lookup is gone: the light levels go to the fragment stage raw (FT2.8: packed with the face and tile in one flat
// word) and the shade model lights the LOD.
//
// Vertex format (DH 3.3.x): position in blocks relative to the buffer's model offset (uint3), meta (low byte: the two
// light nibbles; second byte: micro-offset sign bits, which move LOD faces a hair outward on x / z so neighbouring LOD
// quads do not leave cracks), the block colour (RGBA, unorm), face index 0..5 (down, up, north, south, west, east) and the
// texture tile index (0 = none). DH 3.4 packs the same data into the first 16 bytes of a 24-byte vertex, then adds
// sub-block offsets, model flags, texture coordinates and normals. ShadeDh selects one layout at registration.
// Prepended: "#define MCOPT_SHADE", the shade prelude and the MCOPT_SLOT_* defines of the pipeline's uniforms.

struct DhShared {      // DH's "vertSharedUniformBlock"
	uint whiteWorld;
	float worldYOffset;
	float microOffset;
	float earthRadius;
	float frameMod8;
	float viewWidth;
	float viewHeight;
#ifdef SHADE_DH_34
	int3 cameraInt;     // 32, std140
	float3 cameraFrac;  // 48, combined follows at 64
#else
	float3 cameraPos;
#endif
	float4x4 combined;
};

struct DhUnique {      // DH's "vertUniqueUniformBlock"
#ifdef SHADE_DH_34
	int3 modelOffset;
#else
	float3 modelOffset;
#endif
};

#ifdef SHADE_DH_34
static_assert(sizeof(DhShared) == 128, "DH 3.4 shared uniform layout");
#else
static_assert(sizeof(DhShared) == 112, "DH 3.3 shared uniform layout");
#endif

struct DhIn {
#ifdef SHADE_DH_34
	uint4 positionMeta [[attribute(0)]];
	float4 color [[attribute(1)]];
	uint4 materialFaceTile [[attribute(2)]];
	uint4 offsetFlags [[attribute(3)]];
	uint4 uvNormal [[attribute(4)]];
#else
	uint3 position [[attribute(0)]];
	uint meta [[attribute(1)]];
	float4 color [[attribute(2)]];
	uint material [[attribute(3)]];
	uint face [[attribute(4)]];
	uint tile [[attribute(5)]];
#endif
};

struct DhOut {
	float4 position [[position]];
	float3 p [[user(locn0)]];          // camera-relative world position (blocks)
	float2 cell [[user(locn1)]];       // unwrapped face coordinates, or the model UV
	half4 color [[user(locn2)]];       // block colour (sRGB)
	// Flat word shared with dh_terrain.fs: bits 0-7 light, 8-10 face, 11-26 tile, 27 model UV, 28-31 material.
	uint pk [[user(locn3), flat]];
};

vertex DhOut main0(DhIn in [[stage_in]], constant DhShared &u [[buffer(MCOPT_SLOT_vertSharedUniformBlock)]],
                   constant DhUnique &m [[buffer(MCOPT_SLOT_vertUniqueUniformBlock)]], constant ShadeFrame &sf [[buffer(16)]],
                   texture2d<float> lightMap [[texture(MCOPT_SLOT_uLightMap)]], sampler lightMapSmplr [[sampler(MCOPT_SLOT_uLightMap)]]) {
	DhOut o;
#ifdef SHADE_DH_34
	uint flags = in.offsetFlags.w, meta = in.positionMeta.w;
	bool model = (flags & 1u) != 0u;
	uint material = in.materialFaceTile.x, face = in.materialFaceTile.y;
	uint tile = in.materialFaceTile.z | (in.materialFaceTile.w << 8);
	// Signed 16-bit coordinates for models only. Subtract the two whole-block origins before converting to float.
	int3 grid = int3(in.positionMeta.xyz);
	if (model) grid = int3(short3(grid));
	float3 cell = float3(grid) + float3(in.offsetFlags.xyz) * (1.0 / 256.0);
	float3 p = cell + (float3(m.modelOffset - u.cameraInt) - u.cameraFrac);
#else
	uint meta = in.meta, material = in.material, face = in.face, tile = in.tile;
	const bool model = false;
	float3 cell = float3(in.position);
	float3 p = cell + (m.modelOffset - u.cameraPos);
#endif
	// micro offset: bit 0 / 1 = push along +x / -x, bit 4 / 5 = along +z / -z
	uint micro = (meta >> 8) & 0xFFu;
	float dx = (micro & 1u) != 0u ? u.microOffset : 0.0;
	float dz = (micro & 16u) != 0u ? u.microOffset : 0.0;
	p.x += (micro & 2u) != 0u ? -dx : dx;
	p.z += (micro & 32u) != 0u ? -dz : dz;
	// earth curvature (DH's option; off unless |radius| > 1): bend the LOD down along the sphere of that radius
	if (abs(u.earthRadius) > 1.0) {
		float r = u.earthRadius + cell.y + u.worldYOffset;
		float h = length(p.xz);
		float a = h / r;
		p.y += (cos(a) - 1.0) * r;
		if (a > 1e-6) p.xz *= sin(a) / a;
	}
#ifdef SHADE_DH_34
	if ((flags & 2u) != 0u) p *= 0.999; // pull flat models off the supporting surface by 0.1%
#endif
	float4 clip = u.combined * float4(p, 1.0);
	// Metal's y (as mcopt's translation of DH's stage flips it); with SHADE_DH_JITTER (mcopt.shade.dh.jitter) the shade
	// frame's TAA jitter too (ShadeFrame.jitter.xy, NDC, added before the flip; 0 without TAA), so the LODs sit on the same
	// jittered raster as the rest of the world
	o.position = float4(clip.x, -clip.y, clip.z, clip.w);
#ifdef SHADE_DH_JITTER
	o.position.xy += float2(sf.jitter.x, -sf.jitter.y) * clip.w;
#endif
	o.p = p;
	o.cell = face <= 1u ? cell.xz : face <= 3u ? cell.xy : cell.zy;
#ifdef SHADE_DH_34
	if (model) o.cell = float2(in.uvNormal.xy) * (1.0 / 255.0);
#endif
	o.color = u.whiteWorld != 0u ? half4(1.0h) : half4(in.color);
	o.pk = ((material & 15u) << 28) | (uint(model) << 27) | ((tile & 0xFFFFu) << 11) | ((face & 7u) << 8) | (meta & 0xFFu);
	return o;
}
