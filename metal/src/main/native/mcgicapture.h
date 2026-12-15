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
// Written by the trace beside the notes (mcgipixel.m giCaptureTraceNote), read by the capture after the frame: the full
// flags (GI_RAY_*, all 64 bits, without GI_RAY_NO_ABSORBERS, a timing detail) of each trace dispatch that ran, 0 for one
// that did not, and the switches and state a replay needs to build and run the same pipelines. ran is 0 on a frame that
// traced nothing. The manifest's "dispatch", "switches" and "state" (mcgicapture.m).
typedef struct {
	uint64_t diffuse;       // the path kernel's pipeline (with the bounce split, the base the two passes are built from)
	uint64_t direct, bounce; // the bounce split's direct and bounce passes (mcgibounce.h)
	uint64_t reuse;         // the bounce sample reuse pass (mcgireservoirs.h)
	uint64_t sceneSerial;   // the scene publication traced (GiScene.serial)
	uint64_t youngSchedule; // the GI_RAY_YOUNG_* bits the trace ran with
	uint32_t ran;
	uint32_t lightCache;    // the switch: bit 0 the cache, bit 1 its bounce part (mc_gipixel_light_cache)
	uint32_t cacheLive;     // the cache's table was live this frame
	int32_t cacheSpacing;   // the bounce part's tune in effect: lattice in quarter blocks, samples it needs, refresh
	float cacheConfident;
	uint32_t cacheRefresh;
	uint32_t bounceCycle;   // mc_gipixel_bounce_scale's cycle (0 off)
	float bounceTurn;       // the lattice's turn sent to the kernel (moverBounds[80].w; 0 without the split)
	uint32_t youngPaths;    // mc_gipixel_young_paths
	float youngBudget;      // mc_gipixel_young_budget
	float youngLane;        // moverBounds[86].w: 1 the quiet frames after a resize, minus the budget's chance, 0 neither
	uint32_t entityShade, playerFeet; // mc_gipixel_entity_shade, mc_gipixel_player_feet
} GiCaptureTrace;
extern GiCaptureTrace giCaptureTrace;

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
