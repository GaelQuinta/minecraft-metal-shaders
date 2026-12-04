// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Files of a GI test capture: written by mcgicapture.m, read by tools/shade/gipixelcheck/replay.m.
//
// A capture is a directory. Every .bin file is a GiCaptureHeader followed by records, each a GiCaptureRecord and
// its payload. Payloads are byte-shuffled by channel size and compressed when that helps (codec below), so a
// texture keeps its native format bit for bit. manifest.json describes the capture for people and holds what the
// game reported after each frame (the ray-pipeline variant, the filter that ran).
//   materials-NNN.bin  DETL GiDetail[]  TEXL packed texels  MODL model registry buffer (16-byte header, GiModelFace[])
//   scene-NNN.bin      SCNI GiCaptureScene  PARM GiParams  SECT per section: GiCaptureSection, cells, indices, boxes
//   far-NNN.bin        FARI {x, z, side}  FARC GiFarCell[side * side]
//   frame-NNNN.bin     INFO GiCaptureFrameInfo  PRMS GiPixelParams as sent  SWAY the plant-sway frame  SGPU ShadeGpu
//                      MOVE moving lights  ATMO/DOME sky textures  SKIN each entity skin the first time it is drawn
//                      (level 0, numbered in order of appearance)  ACTR per entity draw: GiCaptureActor, vertices
//                      COLR/DPTH scene colour and depth  MATL/RDPT/REPL the receiver guides
// Textures are GiCaptureTexture and tight rows. Frame textures hold the active render region only: the resolve
// reads nothing outside it, and the guides outside it are cleared every frame.
#pragma once
#import "mcgi.h"
#import "mcfargi.h"
#include <compression.h>
#include <string.h>

#define GI_CAPTURE_MAGIC 0x50414347u // "GCAP"
// Bump on any change to these structures, to a structure copied verbatim, or to what a record means.
#define GI_CAPTURE_VERSION 1u
#define GI_TAG(a, b, c, d) ((uint32_t)(a) | (uint32_t)(b) << 8 | (uint32_t)(c) << 16 | (uint32_t)(d) << 24)
enum { GI_CAPTURE_MATERIALS = 1, GI_CAPTURE_SCENE, GI_CAPTURE_FAR, GI_CAPTURE_FRAME };
// Codec: low byte 0 stored, 1 LZ4, 2 LZFSE; the second byte is the shuffle element in bytes (0 or 1: none).
enum { GI_CODEC_NONE, GI_CODEC_LZ4, GI_CODEC_LZFSE };

typedef struct {
	uint32_t magic, version, kind, reserved;
	uint32_t abi[8]; // sizes of the structures stored verbatim: see giCaptureAbi
} GiCaptureHeader;
typedef struct {
	uint32_t tag, codec;
	uint64_t size, stored; // payload bytes before and after compression
} GiCaptureRecord;
// One texture region from the origin, rows tight. fullWidth/fullHeight give the texture it came from.
typedef struct {
	uint32_t format, width, height, bytesPerTexel, fullWidth, fullHeight, blitOptions, element;
} GiCaptureTexture;
typedef struct {
	uint64_t serial;
	uint32_t materials, side, sections, missingBoxes; // missingBoxes: sections whose boxes were replaced since publication
	GiChanges changes;
	GiEmitterEdit emitterEdit;
} GiCaptureScene;
typedef struct {
	int32_t x, y, z;         // section coordinates (world blocks / 16)
	uint32_t count, indexed; // palette materials, and whether 4096 uint16 indices follow them
	uint32_t boxes;
} GiCaptureSection;
typedef struct {
	int32_t x, z, side, reserved;
} GiCaptureFar;
enum {
	GI_FRAME_SWAY = 1u << 0,   // the plant-sway frame was live
	GI_FRAME_ACTORS = 1u << 1, // entity geometry was enabled (mc_gipixel_actor_begin), with or without draws
	GI_FRAME_COLOR = 1u << 2,  // scene colour was stored
	GI_FRAME_NO_FAR = 1u << 3  // no distant terrain scene was bound
};
typedef struct {
	uint32_t frame, scene, far, flags;              // scene/far: file numbers
	int32_t allocW, allocH, renderW, renderH;       // mc_gipixel_begin_scaled as called this frame
	int32_t numerator, denominator, allocationFlags, actors;
	int32_t traceW, traceH, skins, reserved;        // the ray grid in effect; skins: entity skin count so far
} GiCaptureFrameInfo;
typedef struct {
	uint32_t quads, stride, uv, skin; // skin: its SKIN record, counted from the first frame
	int32_t color;
	float alpha;
	uint32_t reserved[2];
} GiCaptureActor;
_Static_assert(sizeof(GiCaptureTexture) == 32 && sizeof(GiCaptureFrameInfo) == 64 && sizeof(GiCaptureActor) == 32,
               "GI capture ABI");

// GiModelFace is private to mcgi.m: 16 bytes there.
static inline void giCaptureAbi(uint32_t abi[8]) {
	const uint32_t sizes[8] = {sizeof(GiCell), sizeof(GiPixelParams), sizeof(GiDetail), 16, sizeof(GiBox), sizeof(GiFarCell),
	                           sizeof(GiParams), sizeof(GiCaptureScene) + sizeof(GiCaptureFrameInfo)};
	memcpy(abi, sizes, sizeof(sizes));
}
static inline compression_algorithm giCaptureAlgorithm(uint32_t codec) {
	return (codec & 255) == GI_CODEC_LZFSE ? COMPRESSION_LZFSE : COMPRESSION_LZ4;
}
// Group byte k of every element together: sign/exponent bytes of floats compress far better on their own.
static inline void giCaptureShuffle(uint8_t *out, const uint8_t *in, size_t size, uint32_t element, bool forward) {
	size_t n = size / element;
	for (size_t i = 0; i < n; i++)
		for (uint32_t b = 0; b < element; b++) {
			if (forward) out[b * n + i] = in[i * element + b];
			else out[i * element + b] = in[b * n + i];
		}
	memcpy(out + n * element, in + n * element, size - n * element);
}
