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
// sub-block offsets, model flags, texture coordinates and normals. DH 3.5 has no vertex attributes: one 32-byte record per
// face in a texture, and the corners of the block models in a table (SHADE_DH_35, below; DH documents both in its API's
// EDhApiTerrainVertexFormat). SHADE_DH_34 stays defined with it: the uniform blocks and the model faces are the same.
// ShadeDh selects one layout at registration.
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

#ifndef SHADE_DH_35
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
#endif

struct DhOut {
	float4 position [[position]];
	float3 p [[user(locn0)]];          // camera-relative world position (blocks)
	float2 cell [[user(locn1)]];       // unwrapped face coordinates, or the model UV
	half4 color [[user(locn2)]];       // block colour (sRGB)
	// Flat word shared with dh_terrain.fs: bits 0-7 light, 8-10 face, 11-26 tile, 27 model UV, 28-31 material.
	uint pk [[user(locn3), flat]];
};

#ifdef SHADE_DH_35
// One corner of a face, decoded from its record.
struct DhCorner {
	int3 grid;       // whole blocks from the buffer's origin
	float3 offset;   // blocks, added to grid
	float2 uv;       // model UV (uvFace only)
	half4 color;
	uint light, face, tile, material;
	int2 push;       // sign of the micro offset along x, z
	bool uvFace, flatNear;
};

static inline int dhSigned(uint word, uint shift, uint bits) { return extract_bits(as_type<int>(word), shift, bits); }

// Which end of the face's two axes each of its four vertices takes, one bit per vertex, by face (down, up, north, south,
// west, east): DH's index buffer turns them into two triangles facing outward.
constant uint DH_CORNER_U[6] = {0x3u, 0xCu, 0xCu, 0x3u, 0x6u, 0x6u};
constant uint DH_CORNER_V[6] = {0x6u, 0x6u, 0x6u, 0x6u, 0xCu, 0x3u};

static DhCorner dhCorner(uint vid, device const uint4 *records, texture_buffer<uint> models) {
	uint corner = vid & 3u, face = vid >> 2; // four vertices a face
	uint4 ab = records[face * 2u], ce = records[face * 2u + 1u];
	uint2 a = ab.xy, b = ab.zw, c = ce.xy, e = ce.zw;
	// a: x | y << 16, z | tile << 16. b: size (or model index), top colour. c: bottom colour (or model offset), how far the
	// fluid's surface is lowered at each corner. e: block id | material << 24, light | face and flags << 8 | detail << 16
	DhCorner o;
	uint flags = e.y >> 8;
	o.face = min(flags & 7u, 5u);
	o.light = e.y & 0xFFu;
	o.tile = a.y >> 16;
	o.material = e.x >> 24;
#ifdef SHADE_DH_BLOCKS
	o.material = o.material == 12u ? 12u : e.x & 15u; // DhBlocks' class; of DH's materials only water is read
#endif
	int3 origin = int3(a.x & 0xFFFFu, a.x >> 16, a.y & 0xFFFFu);
	if ((flags & 8u) != 0u) { // a face of a block model: its corners come from the table, in 256ths of a block
		uint4 m = models.read(b.x * 4u + corner);
		int3 q = int3(dhSigned(m.x, 0u, 16u), dhSigned(m.x, 16u, 16u), dhSigned(m.y, 0u, 16u))
			+ int3(dhSigned(c.x, 0u, 10u), dhSigned(c.x, 10u, 10u), dhSigned(c.x, 20u, 10u)); // a plant's random offset
		if (c.y != 0u) { // waterlogged: nothing of the model stands out of the lowered water
			float4 drop = float4((uint4(c.y) >> uint4(0u, 8u, 16u, 24u)) & 0xFFu); // -x -z, +x -z, -x +z, +x +z
			float2 t = float2(q.xz) * (1.0 / 256.0);
			float2 row = mix(drop.xz, drop.yw, t.x);
			q.y = min(q.y, int(floor(256.5 - mix(row.x, row.y, t.y))));
		}
		o.grid = origin;
		o.offset = float3(q) * (1.0 / 256.0);
		o.uv = float2((m.y >> 16) & 0xFFu, m.y >> 24) * (1.0 / 255.0);
		o.color = unpack_unorm4x8_to_half(b.y);
		o.push = int2(0);
		o.uvFace = true;
		o.flatNear = (flags & 32u) != 0u;
		return o;
	}
	// a face of a column: a rectangle, its horizontal units the LOD's columns (2^detail blocks) and its vertical ones blocks
	int2 end = int2((DH_CORNER_U[o.face] >> corner) & 1u, (DH_CORNER_V[o.face] >> corner) & 1u);
	int2 span = end * int2(b.x & 0xFFFFu, b.x >> 16), side = end * 2 - 1;
	int3 along;
	if (o.face >= 4u) {
		along = int3(0, span.y, span.x);
		o.push = int2(0, side.x);
	} else if (o.face <= 1u) {
		along = int3(span.x, 0, span.y);
		o.push = side;
	} else {
		along = int3(span, 0);
		o.push = int2(side.x, 0);
	}
	int column = 1 << min((e.y >> 16) & 0xFFu, 30u);
	o.grid = (origin + along) * int3(column, 1, column);
	o.offset = float3(0.0, float((c.y >> (8u * corner)) & 0xFFu) * (-1.0 / 256.0), 0.0);
	o.color = unpack_unorm4x8_to_half(end.y == 0 ? c.x : b.y);
	o.uvFace = (flags & 16u) != 0u; // the texture once over the whole face instead of once per block
	o.uv = float2((end.x == 1) != (o.face == 2u || o.face == 5u) ? 1.0 : 0.0, o.face > 1u && end.y == 1 ? 0.0 : 1.0);
	o.flatNear = false;
	return o;
}
#endif

#ifdef SHADE_DH_35
vertex DhOut main0(uint vid [[vertex_id]], device const uint4 *records [[buffer(MCOPT_SLOT_uQuadRecords)]],
                   texture_buffer<uint> models [[texture(MCOPT_SLOT_uModelQuadTable)]], constant DhShared &u [[buffer(MCOPT_SLOT_vertSharedUniformBlock)]],
#else
vertex DhOut main0(DhIn in [[stage_in]], constant DhShared &u [[buffer(MCOPT_SLOT_vertSharedUniformBlock)]],
#endif
                   constant DhUnique &m [[buffer(MCOPT_SLOT_vertUniqueUniformBlock)]], constant ShadeFrame &sf [[buffer(16)]],
                   texture2d<float> lightMap [[texture(MCOPT_SLOT_uLightMap)]], sampler lightMapSmplr [[sampler(MCOPT_SLOT_uLightMap)]]) {
	DhOut o;
#ifdef SHADE_DH_35
	DhCorner in = dhCorner(vid, records, models);
	uint meta = in.light, material = in.material, face = in.face, tile = in.tile;
	bool model = in.uvFace, flatNear = in.flatNear;
	float3 cell = float3(in.grid) + in.offset;
	// Whole blocks first, as integers: far from the world's origin a float loses the block.
	float3 p = float3(in.grid + (m.modelOffset - u.cameraInt)) + (in.offset - u.cameraFrac);
	p.xz += float2(in.push) * u.microOffset;
#elif defined(SHADE_DH_34)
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
#ifndef SHADE_DH_35
	// micro offset: bit 0 / 1 = push along +x / -x, bit 4 / 5 = along +z / -z
	uint micro = (meta >> 8) & 0xFFu;
	float dx = (micro & 1u) != 0u ? u.microOffset : 0.0;
	float dz = (micro & 16u) != 0u ? u.microOffset : 0.0;
	p.x += (micro & 2u) != 0u ? -dx : dx;
	p.z += (micro & 32u) != 0u ? -dz : dz;
#endif
	// earth curvature (DH's option; off unless |radius| > 1): bend the LOD down along the sphere of that radius
	if (abs(u.earthRadius) > 1.0) {
		float r = u.earthRadius + cell.y + u.worldYOffset;
		float h = length(p.xz);
		float a = h / r;
		p.y += (cos(a) - 1.0) * r;
		if (a > 1e-6) p.xz *= sin(a) / a;
	}
#ifdef SHADE_DH_34
#ifndef SHADE_DH_35
	bool flatNear = (flags & 2u) != 0u;
#endif
	if (flatNear) p *= 0.999; // pull flat models off the supporting surface by 0.1%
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
#ifdef SHADE_DH_35
	if (model) o.cell = in.uv;
#elif defined(SHADE_DH_34)
	if (model) o.cell = float2(in.uvNormal.xy) * (1.0 / 255.0);
#endif
	o.color = u.whiteWorld != 0u ? half4(1.0h) : half4(in.color);
	o.pk = ((material & 15u) << 28) | (uint(model) << 27) | ((tile & 0xFFFFu) << 11) | ((face & 7u) << 8) | (meta & 0xFFu);
	return o;
}
