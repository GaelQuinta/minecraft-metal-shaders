// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI test capture: everything mc_gipixel_resolve consumes over a run of real frames, written to a directory so
// tools/shade/gipixelcheck/replay.m can re-run the same resolve offline (format: mcgicaptureformat.h).
// Off until mc_gicap_begin arms it; idle, the resolve pays one load of giCaptureArmed and a few stores of notes.
#pragma once
#import "mcgi.h"
#import "mcfargi.h"
#import "mcgientities.h"

extern volatile int giCaptureArmed; // 1 while a capture runs
// Written by the resolve every frame, read by the capture after it: how the grid was allocated, and the
// ray-pipeline variants (GI_RAY_* in mcgipixel.m) the frame actually used, ~0 when it used none.
enum { GI_NOTE_ALLOCATION, GI_NOTE_DIFFUSE, GI_NOTE_MIRROR, GI_NOTES };
extern uint32_t giCaptureNotes[GI_NOTES];

typedef struct {
	GiState *gi;
	Enc *enc;
	id<MTLTexture> scene, depth, material, rasterDepth, replaced;
	const GiPixelParams *params; // as the caller sent them, before the resolve fills in its own fields
	GiActors *actors;
	GiFarState *far;
	int allocW, allocH, renderW, renderH, numerator, denominator, traceW, traceH;
	int lastMethod; // what the previous resolve returned
} GiCaptureInputs;
void mc_gicap_resolve(const GiCaptureInputs *in);

// options: bits 0-1 codec (0 LZ4, 1 stored, 2 LZFSE), bit 2 leaves out scene colour (only the composite reads it).
// Returns 1 when armed, 0 when a capture is already running or the directory cannot be created.
int mc_gicap_begin(const char *directory, const char *notes, int frames, int options);
// 0 idle, 1 waiting for a traced frame, 2 capturing, 3 writing, 4 finished, -1 failed. Finished and failed are
// reported once, with the capture's directory or the reason in message, then the state returns to idle.
int mc_gicap_poll(char *message, int cap);
// Leaving the world: a running capture is written with the frames it has.
void mc_gicap_stop(void);

// mcgi.m: the boxes of a published section, -1 when its cached copy has since changed.
int mc_gi_section_boxes(GiState *s, int section, const GiBox **boxes);
