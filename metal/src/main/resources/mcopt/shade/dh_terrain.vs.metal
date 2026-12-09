// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// FT1: vertex stage for Distant Horizons' LOD terrain (pipelines distanthorizons:opaque_terrain / transparent_terrain),
// written for mcopt's shade model; it replaces DH's own stage (ShadeDh registers it). Only DH's data interface is shared
// (vertex attributes and uniform blocks, read from mcopt's translation of its pipeline): the decoding below is ours. DH's
// lightmap lookup is gone: the light levels go to the fragment stage raw (FT2.8: packed with the face and tile in one flat
// word) and the shade model lights the LOD.
//
// Vertex format (DH 3.4, 24 bytes; 3.3's six attributes became five): RGBA16 uint position (in blocks relative to the
// buffer's model offset; signed for models) and meta (low byte: the two light nibbles; second byte: micro-offset sign bits,
// which move LOD faces a hair outward on x / z so neighbouring LOD quads do not leave cracks); the block colour (RGBA8
// unorm); RGBA8 uint material, face index 0..5 (down, up, north, south, west, east) and texture tile (z | w << 8, 0 = none);
// RGBA8 uint offset inside the block in 256ths and flags (bit 0: a model, with its own texture coordinates and signed
// position; bit 1: a flat model, pulled toward the camera so it does not z-fight the block behind it); RGBA8 uint model
// texture coordinates (/ 255) and normal (unused: the face index lights it). DH 3.4 also splits the camera into whole blocks
// (int) and the rest, and the model offset is whole blocks (int): positions stay exact at any distance.
// Prepended: "#define MCOPT_SHADE", the shade prelude and the MCOPT_SLOT_* defines of the pipeline's uniforms.

struct DhShared {      // DH's "vertSharedUniformBlock" (std140: int3 at 32, float3 at 48, the matrix at 64)
	uint whiteWorld;
	float worldYOffset;
	float microOffset;
	float earthRadius;
	float frameMod8;
	float viewWidth;
	float viewHeight;
	int3 cameraBlock;
	float3 cameraFine;
	float4x4 combined;
};

struct DhUnique {      // DH's "vertUniqueUniformBlock"
	int3 modelOffset;
};

struct DhIn {
	uint4 positionMeta [[attribute(0)]];
	float4 color [[attribute(1)]];
	uint4 materialFaceTile [[attribute(2)]];
	uint4 offsetFlags [[attribute(3)]];
	uint4 uvNormal [[attribute(4)]];
};

struct DhOut {
	float4 position [[position]];
	float3 p [[user(locn0)]];          // camera-relative world position (blocks)
	// position in the buffer's block grid (the texture tile's coordinates); for a model (pk bit 27) xy is its own texture
	// coordinate in the tile, 0..1 (one varying for both: FT2.8 kept the vertex outputs few)
	float3 cell [[user(locn1)]];
	half4 color [[user(locn2)]];       // block colour (sRGB)
	// (FT2.8, audit idx 111) one flat word instead of 7 flat components (light, lightmap, face, tile: ~70 % of the LOD
	// fragment time went to the vertex stage, its outputs per vertex on a very dense mesh): bits 0-7 the light nibbles (DH's
	// meta low byte), 8-10 the face, 11-26 the texture tile (0 = none), 27 a model. dh_terrain.fs unpacks it, and reads the
	// game's lightmap itself where the shade model doesn't light
	uint pk [[user(locn3), flat]];
};

vertex DhOut main0(DhIn in [[stage_in]], constant DhShared &u [[buffer(MCOPT_SLOT_vertSharedUniformBlock)]],
                   constant DhUnique &m [[buffer(MCOPT_SLOT_vertUniqueUniformBlock)]], constant ShadeFrame &sf [[buffer(16)]],
                   texture2d<float> lightMap [[texture(MCOPT_SLOT_uLightMap)]], sampler lightMapSmplr [[sampler(MCOPT_SLOT_uLightMap)]]) {
	DhOut o;
	uint flags = in.offsetFlags.w, meta = in.positionMeta.w;
	bool model = (flags & 1u) != 0u;
	float3 cell = float3(in.positionMeta.xyz) + float3(in.offsetFlags.xyz) * (1.0 / 256.0);
	if (model) cell -= select(float3(0.0), float3(65536.0), in.positionMeta.xyz > uint3(32767u)); // signed
	// whole blocks first (ints: exact at any distance), then the camera's fraction
	float3 p = cell + (float3(m.modelOffset - u.cameraBlock) - u.cameraFine);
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
	if ((flags & 2u) != 0u) p *= 1.0 - 0.001; // a flat model, pulled toward the camera (DH's FLAT_MODEL_PULL)
	float4 clip = u.combined * float4(p, 1.0);
	// Metal's y (as mcopt's translation of DH's stage flips it); with SHADE_DH_JITTER (mcopt.shade.dh.jitter) the shade
	// frame's TAA jitter too (ShadeFrame.jitter.xy, NDC, added before the flip; 0 without TAA), so the LODs sit on the same
	// jittered raster as the rest of the world
	o.position = float4(clip.x, -clip.y, clip.z, clip.w);
#ifdef SHADE_DH_JITTER
	o.position.xy += float2(sf.jitter.x, -sf.jitter.y) * clip.w;
#endif
	o.p = p;
	o.cell = model ? float3(float2(in.uvNormal.xy) * (1.0 / 255.0), 0.0) : cell;
	o.color = u.whiteWorld != 0u ? half4(1.0h) : half4(in.color);
	uint tile = in.materialFaceTile.z | (in.materialFaceTile.w << 8);
	o.pk = (model ? 1u << 27 : 0u) | (tile << 11) | ((in.materialFaceTile.y & 7u) << 8) | (meta & 0xFFu);
	return o;
}
