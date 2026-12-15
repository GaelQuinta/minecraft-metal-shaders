// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Replays a GI test capture (metal/src/main/native/mcgicapture.m) through the real native resolve: the scene is
// rebuilt from its published inputs, and every frame runs mc_gipixel_resolve with the captured parameters, raster
// guides, entity draws, moving lights and sky, under the compute filter or whatever the game ran.
//
//   replay <shaders> <capture> [run]          replay once; method, ray-pipeline variant and grid against the game's
//   replay <shaders> <capture> compare        A/B: the GI_TRY=<mask> switches off against on with equal seeds, both
//                                             sides on one published scene (GI_REBUILT=1: each builds its own)
//   replay <shaders> <capture> check          equal runs on one published scene must give equal frames; equal runs
//                                             that each build the scene are judged by the thresholds below; then
//                                             compare for each mask in GI_CHECK_TRY (default "1")
//   replay <shaders> <capture> cycle          whether the camera is held, and its jitter period (exit 2 when not held)
//   replay <shaders> <capture> usable         whether the folder holds a finished capture this replay reads (exit 3,
//                                             with a SKIP line, when not)
//   replay <shaders> <capture> specks         specks.h's speck count on the captured held view, replayed in a loop of
//                                             whole jitter periods for as long as the runs need: GI_SPECK_TRY,
//                                             GI_SPECK_SEEDS, GI_SPECK_FRAMES as in specks.h; GI_SEED moves the first
//                                             sequence (default 1000000). Exits 1 on a failure, 2 when not held
//   replay <shaders> <capture> trend          one long run of the held view (looped as specks does) under a switch
//                                             schedule, history kept across switch changes as in the game; prints per
//                                             window the filtered specks against a fresh all-off run's settled levels and
//                                             the raw outliers as the game's flicker meter counts them. GI_TREND="m:n ..."
//                                             runs mask m for n frames per segment (default "0:3840"); "mr:n" resets the
//                                             history at the segment's start. GI_TREND_WINDOW (64 frames), GI_SEED
//                                             (2000000); GI_TREND_MAP=<prefix> writes per-texel counts of the first and
//                                             last windows as PGM images, and the history's daylight share at the end;
//                                             GI_TREND_FOLLOW=1 judges each window against the one before, so a texel
//                                             that brightens with a rising sky is not a speck
//   replay <shaders> <capture> steady         the steady history limits: trend runs under a held sky, a rising one
//                                             (GI_STEADY_SKY, default ramp:0.002) with the per-texel and the global
//                                             limit, and a rise stepped once a tick (GI_STEADY_STEP, tick:0.002); see
//                                             modeSteady for the three assertions. Exits 1 on a failure, 2 when not held
//   replay <shaders> <capture> cacheerror     the light cache's bounce part on the captured last frame held, against a
//                                             converged reference: error, noise and the filtered frame's change (modeCacheError)
//   replay <shaders> <capture> stages         the in-game stage times (mcgitiming.h) of every frame, read alone; prints
//                                             median and quartiles per stage after GI_WARMUP (GI_STAGE_PRINT=1 per frame)
//   replay <shaders> <capture> switchtime     stage times of several switch states in one process, taking turns in
//                                             short blocks (GI_SWITCH_STATES, modeSwitchTime): for a switch's cost; a
//                                             state <mask>/energy has the MetalFX energy correction on, the others off
//   replay <shaders> <capture> asbuild        the first scene's section structures built with fastIntersection off and
//                                             on in turn: build GPU time, one section's rebuild, size, compacted size,
//                                             instances and triangles (modeAsBuild; GI_ASBUILD_ROUNDS)
//   replay <shaders> <capture> energychroma   the MetalFX energy switch changes brightness only (GI_FILTER=game;
//                                             modeEnergyChroma, GI_CHROMA_MAX)
//   replay <shaders> <capture> reference      a converged picture of one captured frame (replayreference.h): the frame
//                                             held at full trace resolution under the reference image, PNGs and PFMs
//                                             at 16, 64, 256, ... frames. GI_REFERENCE_FRAME (default the last),
//                                             GI_REFERENCE_SAMPLES (frames, default 1024), GI_REFERENCE_OUT (directory)
//   replay <shaders> <capture> grid           the composed frame of one held captured frame at the render size against
//                                             converged references of it (replaygrid.h, GI_GRID_REFERENCE): error, error
//                                             at edges, brightness, flicker, specks and sharpness, for comparing trace
//                                             grids (GI_GRID) and denoisers (GI_FILTER, GI_METALFX_UPSCALE)
//   replay <shaders> roundtrip [capture...]   synthetic scenes captured through the game's capture path and replayed
//                                             bit for bit; each capture named is replayed against its scene made anew;
//                                             and a held capture of two jitter periods looped against one of four
//   replay <shaders> write <scene> <dir>      writes a synthetic capture (models, actors, held, switches): the committed round trip
//
// A capture's own switches (its manifest's "switches": light cache, bounce split, young paths and budget, entity shadow,
// player's feet, cache tune) are applied each frame unless the environment names the switch; GI_CAPTURED_SWITCHES=0
// applies none (replaySwitches).
// GI_FILTER=compute  the temporal Metal compute filter (default); raw for none; game for the game's own choice, MetalFX
//                     included, which is also the only setting that compares the filter and variant with the game's;
//                     metalfx for Apple's denoiser on any capture (macOS 26 or later; the compute filter where it has none)
// GI_METALFX_UPSCALE=<1|2>  with GI_FILTER=metalfx, the scaler runs from the trace grid to the render size and composition
//                     reads its output (mc_gipixel_metalfx_upscale: 1 feeds the light without its albedo, 2 with it);
//                     GI_METALFX_JITTER=<x>,<y> gives it that jitter in trace texels instead of the grid's mean offset
// GI_TRY=<mask>       run: ORs mask<<24 into control.x as check.m does. compare: side B has the bits, side A has none
// GI_CLASS_MEANS=1   compare: also the paired raw difference over 32 texel classes (place in a 4x4 block, 8x8 tile parity),
//                     the worst class's z and relative change: a lattice's per-texel bias that keeps the image's mean
// GI_BOUNCES=<n>      at most n diffuse bounces instead of the captured setting (GI_SPP sets whole paths per texel)
// GI_SEED=<n>         frame f uses sequence n+f instead of the captured one, for repeated statistics
// GI_FRAMES=<n>       truncate, or extend by repeating the last frame's camera, guides, draws and lights
// GI_SKY=hold        keep the first frame's sky, sun and light direction (a looped capture of a changing sky otherwise
//                     jumps back at each wrap, which restarts the history); ramp:<r> scales that sky by (1+r)^f;
//                     tick:<r> by (1+r)^(3 floor(f/3)), a step every third frame as the game's sky moves once a tick;
//                     step:<r>:<p> by (1+r)^(p floor(f/p)), a step every p frames (p may be fractional);
//                     jump:<k>:<n> by k from frame n on, a single jump
// GI_SUN=hold        keep the first frame's sun and light direction (after GI_SKY); turn:<a> turns that direction by
//                     a radian a frame, toward -x in the plane through it and the x axis, as the day capture's sun moves;
//                     step:<a>:<p> by a p floor(f/p), in steps every p frames as the game's shadow-map direction does;
//                     jump:<a>:<n> by a from frame n on; off: no sun or moon at all; scale:<k>: the captured sun (or
//                     moon) times k, its direction as captured
// GI_STEADY_RATE=frame  the global steady limit from each frame's change alone (GI_STEADY_PER_FRAME), as before it was
//                     averaged; average clears the bit whatever was captured
// GI_HIGHLIGHTS=1     set the specular highlight test switch (GI_TEST_HIGHLIGHTS); 0 clears it
// GI_ROUGH=1          set the rough reflections test switch (mc_gipixel_rough_reflections)
// GI_MATERIALS=1      set the built-in materials test switch (mc_gipixel_materials): built-in surfaces reflect
// GI_HIGHLIGHT_CLASS=<n>  give every opaque block surface class n (ptgi_surface_defaults.metal; 6 is polished stone), as
//                     captures from before the table carry none
// GI_FIXED_B=<bits>  compare: side B's GI_FIXED (on the shared scene: bit for bit with GI_REQUIRE_IDENTICAL=1)
// GI_FIXED=<bits>    the mcopt.shade.ptgi.test.fixed.* trials (mc_gipixel_fixed; 1 guideWrite, 2 roughCensus, 4 roughFold), read each frame; 1 by
//                     default, as in the game (guideWrite on); 0 the guides with shader write as before
// GI_REFERENCE=1      every mode runs with the reference image on (mcopt.shade.ptgi.test.reference), e.g. stages for its cost
// GI_METALFX_ENERGY=0 the MetalFX energy correction off (mcopt.shade.ptgi.test.metalfxEnergy, on by default as in the
//                     game; with GI_FILTER=game or metalfx, the settings that run MetalFX)
// GI_HASH=1           print a hash of every frame's raw radiance (colour only), filtered image and composed frame, for
//                     bit-for-bit comparisons between builds
// GI_MEANS=1          run: after the statistics, the filtered image's mean against the raw image's over the same frames
//                     and texels (every texel traced in the frame), for the run after GI_WARMUP and per window of
//                     GI_MEANS_WINDOW frames (16), each with the view's travel: the median over the traced texels of the
//                     larger motion component, in trace texels a frame, projection jitter included. Whether the filter
//                     keeps the mean of the light while the camera moves (fasttrace's GI_PAN_MEANS on a real scene)
// GI_STEADY_PRINT=1   print every frame's global steady history limit (giSteadyHistoryLimit) with its sky and sun;
//                     2 also the filter's history length after the frame over texels with a history (mean, median, 10th
//                     and 90th percentile)
// GI_STEADY=global   every still texel keeps the one global steady history limit (GI_STEADY_GLOBAL), as before the
//                     per-texel limit; texel clears the bit whatever was captured
// GI_HELD_WITHIN=<b> a camera that moves by at most b blocks counts as held (cycle, specks, trend, noise, noiseref)
// GI_WARMUP=<n>     frames left out of the statistics after the reset that starts every replay (default 16)
// GI_METER=1         the game's flicker meter (mcopt.shade.ptgi.flickerMeter) on every side: one METER line per side at the
//                     end, its figures over the frames after GI_WARMUP in the game's form (filtered image, then raw)
// GI_DUMP=<dir>       tone-mapped PNGs of the raw, filtered and composed images; GI_DUMP_FRAMES=0,95 (default: last)
// GI_SHAFTS=1         the light-shaft preview on: the traced visibility volume (stages: its own stage)
// GI_PASS=1           compare applies the thresholds and exits 1 on a failure; GI_STRICT=1 fails on any difference
//                     from what the game reported (variant, filter, grid)
// Thresholds: GI_MAX_Z (4.5, raw mean), GI_MAX_TILE_Z (5), GI_MAX_SPREAD (1.15, filtered spread B/A), GI_MAX_JUMPS
// (1.5, big-jump rate B/A), GI_MAX_OUTLIERS (1.5, raw outlier energy B/A), GI_REQUIRE_IDENTICAL (0).
// The scene store's replay-only measuring aids (mcgi.h GiState.testInset, testCompact, testMerge): never in the game.
#define GI_TEST_STRUCTURES 1
#include "fixture.h"
#include "capturefile.h"
#include "speckcount.h"
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

static double envNumber(const char *name, double fallback) {
	const char *v = getenv(name);
	return v && *v ? atof(v) : fallback;
}

typedef struct {
	NSData *raw, *output, *color;
	int w, h, colorW, colorH, colorBytes, method;
	uint32_t diffuse, mirror;
	uint64_t dispatch[4]; // the trace's dispatches in all 64 bits (giCaptureTrace): diffuse, direct, bounce, reuse
	float travel; // GI_MEANS: the median over the traced texels of the larger motion component, in trace texels
} FrameResult;
static void frameRelease(FrameResult *r) {
	[r->raw release];
	[r->output release];
	[r->color release];
	memset(r, 0, sizeof(*r));
}
static uint32_t texelBytes(MTLPixelFormat f) {
	uint32_t element;
	MTLBlitOption option;
	return capTexelBytes(f, &element, &option);
}
// Encodes a copy of the whole texture into the open frame; the bytes are valid after finish().
static id<MTLBuffer> encodeRead(Enc *e, id<MTLTexture> t) {
	uint32_t bpp = texelBytes(t.pixelFormat);
	MTLBlitOption option = t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone;
	id<MTLBuffer> b = [e->ctx->device newBufferWithLength:MAX(4, t.width * t.height * bpp) options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
	          toBuffer:b destinationOffset:0 destinationBytesPerRow:t.width * bpp destinationBytesPerImage:t.width * t.height * bpp options:option];
	[c endEncoding];
	return b;
}
static NSData *bufferData(id<MTLBuffer> b) {
	NSData *d = [[NSData alloc] initWithBytes:b.contents length:b.length];
	[b release];
	return d;
}
static int floatCompare(const void *a, const void *b) {
	float x = *(const float *)a, y = *(const float *)b;
	return x < y ? -1 : x > y;
}
// The images every frame is judged by, read after the resolve in the same command buffer.
static FrameResult frameResult(Enc *e, GiPixel *s, id<MTLTexture> color, int method) {
	id<MTLBuffer> raw = encodeRead(e, s->raw), output = encodeRead(e, method > 1 ? s->output : s->raw), composed = encodeRead(e, color);
	id<MTLBuffer> motion = getenv("GI_MEANS") ? encodeRead(e, s->motion) : nil;
	finish(e);
	FrameResult r = {bufferData(raw), bufferData(output), bufferData(composed), s->w, s->h, (int)color.width, (int)color.height,
	                 (int)texelBytes(color.pixelFormat), method, giCaptureNotes[GI_NOTE_DIFFUSE], giCaptureNotes[GI_NOTE_MIRROR],
	                 {giCaptureTrace.diffuse, giCaptureTrace.direct, giCaptureTrace.bounce, giCaptureTrace.reuse}};
	if (motion) {
		const _Float16 *v = motion.contents, *light = r.raw.bytes;
		float *travel = malloc((size_t)s->w * s->h * sizeof(float));
		int n = 0;
		for (int i = 0; i < s->w * s->h; i++)
			if (light[4 * i + 3] > 0) travel[n++] = fmaxf(fabsf((float)v[2 * i]), fabsf((float)v[2 * i + 1]));
		qsort(travel, n, sizeof(float), floatCompare);
		r.travel = n ? travel[n / 2] : 0;
		free(travel);
		[motion release];
	}
	return r;
}
// Blits a captured region into t from its origin; the rest of t is left as it is.
static void uploadRegion(Enc *e, id<MTLTexture> t, NSData *payload, const char *what) {
	GiCaptureTexture h;
	memcpy(&h, payload.bytes, sizeof h);
	check(h.format == t.pixelFormat && h.width <= t.width && h.height <= t.height, what);
	size_t bytes = (size_t)h.width * h.height * h.bytesPerTexel;
	check(payload.length == sizeof h + bytes, what);
	id<MTLBuffer> b = [e->ctx->device newBufferWithBytes:(const uint8_t *)payload.bytes + sizeof h length:MAX(4, bytes)
	                                             options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
	[c copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:h.width * h.bytesPerTexel sourceBytesPerImage:bytes
	       sourceSize:MTLSizeMake(h.width, h.height, 1) toTexture:t destinationSlice:0 destinationLevel:0
	destinationOrigin:MTLOriginMake(0, 0, 0) options:h.blitOptions];
	[c endEncoding];
	[b release];
}
static id<MTLTexture> clearedTexture(Enc *e, MTLPixelFormat format, NSUInteger w, NSUInteger h) {
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
	d.storageMode = MTLStorageModePrivate;
	d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	id<MTLTexture> t = [e->ctx->device newTextureWithDescriptor:d];
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	bool depth = format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth32Float_Stencil8;
	if (depth) {
		rp.depthAttachment.texture = t;
		rp.depthAttachment.loadAction = MTLLoadActionClear;
		rp.depthAttachment.storeAction = MTLStoreActionStore;
		rp.depthAttachment.clearDepth = 0;
		if (format == MTLPixelFormatDepth32Float_Stencil8) {
			rp.stencilAttachment.texture = t;
			rp.stencilAttachment.loadAction = MTLLoadActionClear;
			rp.stencilAttachment.storeAction = MTLStoreActionStore;
		}
	} else {
		rp.colorAttachments[0].texture = t;
		rp.colorAttachments[0].loadAction = MTLLoadActionClear;
		rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
	}
	[[mc_frame_cmd(e) renderCommandEncoderWithDescriptor:rp] endEncoding];
	return t;
}
static id<MTLTexture> sharedTexture(Ctx *ctx, NSData *payload) {
	GiCaptureTexture h;
	memcpy(&h, payload.bytes, sizeof h);
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:h.format width:h.width height:h.height mipmapped:NO];
	d.storageMode = MTLStorageModeShared;
	d.usage = MTLTextureUsageShaderRead;
	id<MTLTexture> t = [ctx->device newTextureWithDescriptor:d];
	check(t != nil, "recreate a captured texture");
	[t replaceRegion:MTLRegionMake2D(0, 0, h.width, h.height) mipmapLevel:0 withBytes:(const uint8_t *)payload.bytes + sizeof h
	     bytesPerRow:h.width * h.bytesPerTexel];
	return t;
}

// GI_REPLAY_DROP=<tag> leaves one kind of input out, to show that the round trip notices: a frame record (MOVE,
// ACTR, DOME, ...), SCNE (later publications), BOXS (section boxes) or FARS (distant terrain).
static bool dropped(uint32_t tag) {
	const char *d = getenv("GI_REPLAY_DROP");
	return d && strlen(d) == 4 && GI_TAG(d[0], d[1], d[2], d[3]) == tag;
}
static NSData *frameRecord(CaptureFile f, uint32_t tag) {
	return dropped(tag) ? nil : captureRecord(f, tag);
}
typedef struct {
	NSString *dir;
	NSDictionary *manifest;
	NSArray *rows;
	int frames, framesRead;
	NSMutableArray *skins;
	NSMutableDictionary *materials; // index -> @[details, texels, models or NSNull]
	CaptureFile frame;              // the frame file last read
	int frameIndex;
} Capture;

static NSString *capturePath(Capture *c, NSString *name) {
	return [c->dir stringByAppendingPathComponent:name];
}
static void captureOpen(Capture *c, NSString *dir) {
	memset(c, 0, sizeof(*c));
	c->dir = [dir retain];
	NSData *json = [NSData dataWithContentsOfFile:capturePath(c, @"manifest.json")];
	if (!json) captureFail(capturePath(c, @"manifest.json"), @"missing: the capture did not finish");
	c->manifest = [[NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] retain];
	if (![c->manifest isKindOfClass:NSDictionary.class]) captureFail(capturePath(c, @"manifest.json"), @"unreadable");
	if ([c->manifest[@"version"] unsignedIntValue] != GI_CAPTURE_VERSION)
		captureFail(capturePath(c, @"manifest.json"), [NSString stringWithFormat:@"capture format version %@, this replay reads %u",
		                                                                      c->manifest[@"version"], GI_CAPTURE_VERSION]);
	c->rows = [c->manifest[@"frame"] retain];
	c->frames = (int)c->rows.count;
	check(c->frames > 0, "capture has frames");
	if (![c->manifest[@"complete"] boolValue])
		fprintf(stderr, "WARNING %s is incomplete: %s\n", dir.lastPathComponent.UTF8String, [c->manifest[@"problems"] description].UTF8String);
	c->skins = [NSMutableArray new];
	c->materials = [NSMutableDictionary new];
	c->frameIndex = -1;
}
static void captureClose(Capture *c) {
	[c->dir release];
	[c->manifest release];
	[c->rows release];
	[c->skins release];
	[c->materials release];
	memset(c, 0, sizeof(*c));
}
// Frame files are read in order once per frame for all sides. Skins are numbered by their first appearance.
static CaptureFile captureFrame(Capture *c, Ctx *ctx, int f) {
	if (f == c->frameIndex) return c->frame;
	[c->frame.tags release];
	[c->frame.payloads release];
	c->frame = captureRead(capturePath(c, [NSString stringWithFormat:@"frame-%04d.bin", f]), GI_CAPTURE_FRAME);
	[c->frame.tags retain];
	[c->frame.payloads retain];
	c->frameIndex = f;
	if (f >= c->framesRead) {
		for (NSUInteger i = 0; i < c->frame.tags.count; i++)
			if (c->frame.tags[i].unsignedIntValue == GI_TAG('S', 'K', 'I', 'N')) [c->skins addObject:[sharedTexture(ctx, c->frame.payloads[i]) autorelease]];
		c->framesRead = f + 1;
	}
	return c->frame;
}

// GI_STEADY_PRINT=2: the compute filter's history lengths after a frame, over texels that have one and over the daylit
// ones among them (a daylight share of at least 0.8, where the filter keeps the global limit itself), with the mean
// luminance of their history.
static int steadyCountOrder(const void *a, const void *b) { float x = *(const float *)a, y = *(const float *)b; return (x > y) - (x < y); }
static void steadyCountLine(const char *name, float *counts, size_t n, double light) {
	double sum = 0;
	for (size_t i = 0; i < n; i++) sum += counts[i];
	qsort(counts, n, sizeof(float), steadyCountOrder);
	if (n) printf(" %s=%zu mean=%.1f p10=%.1f median=%.1f p90=%.1f light=%.6g", name, n, sum / n, counts[n / 10], counts[n / 2], counts[n * 9 / 10],
	              light / n);
}
static void steadyHistoryPrint(Enc *e, GiPixel *s, int f) {
	id<MTLTexture> t = s->filter.color[s->filter.read], m = s->filter.moments[s->filter.read];
	id<MTLBuffer> b = encodeRead(e, t), mb = encodeRead(e, m);
	finish(e);
	const _Float16 *h = b.contents, *mo = mb.contents;
	size_t texels = t.width * t.height, n = 0, lit = 0;
	float *counts = malloc(texels * sizeof(float)), *daylit = malloc(texels * sizeof(float));
	double light = 0, dayLight = 0;
	for (size_t i = 0; i < texels; i++) {
		float count = (float)h[4 * i + 3];
		if (count <= 0) continue;
		counts[n++] = count;
		float mean = .2126f * (float)h[4 * i] + .7152f * (float)h[4 * i + 1] + .0722f * (float)h[4 * i + 2];
		light += mean;
		if ((float)mo[4 * i + 3] + 1e-6f >= .8f * (mean + 1e-6f)) daylit[lit++] = count, dayLight += mean;
	}
	printf("HISTORY frame=%d", f);
	steadyCountLine("texels", counts, n, light);
	steadyCountLine("daylit", daylit, lit, dayLight);
	printf("\n");
	free(counts);
	free(daylit);
	[b release];
	[mb release];
}
// GI_REFLECT_DUMP=<dir> (with GI_REFLECTIONS=1): the traced water mirror of one frame (GI_REFLECT_DUMP_FRAME, default the
// last) as mirror.png at the trace grid (hits in their radiance, sky codes blue, defer codes magenta, texels without water
// black) and that frame's composed image as composed.png; prints the count of each code.
static void dumpImage(NSString *path, const void *pixels, int w, int h, int bytes);
static void reflectionDump(const char *dir, id<MTLBuffer> b, int w, int h, const FrameResult *frame) {
	NSString *folder = [NSString stringWithUTF8String:dir];
	[NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL];
	const _Float16 *v = b.contents;
	float *out = calloc((size_t)w * h * 4, sizeof(float));
	long kinds[4] = {0};
	double sum = 0;
	for (long i = 0; i < (long)w * h; i++) {
		float r = v[4 * i], a = v[4 * i + 3];
		int kind = a >= 0 ? 3 : r == -1 ? 1 : r == -2 ? 2 : 0;
		kinds[kind]++;
		if (kind == 0) sum += .2126 * r + .7152 * v[4 * i + 1] + .0722 * v[4 * i + 2];
	}
	float mean = kinds[0] && sum > 0 ? (float)(sum / kinds[0]) : 1;
	for (long i = 0; i < (long)w * h; i++) {
		float r = v[4 * i], a = v[4 * i + 3], *o = out + 4 * i;
		if (a >= 0) continue;
		if (r == -1) o[0] = .3f * mean, o[1] = .6f * mean, o[2] = 2 * mean;
		else if (r == -2) o[0] = 2 * mean, o[2] = 2 * mean;
		else o[0] = r, o[1] = v[4 * i + 1], o[2] = v[4 * i + 2];
	}
	dumpImage([folder stringByAppendingPathComponent:@"mirror.png"], out, w, h, 16);
	[[NSData dataWithBytesNoCopy:(void *)v length:(NSUInteger)w * h * 8 freeWhenDone:NO]
	    writeToFile:[folder stringByAppendingPathComponent:@"mirror.rgba16f"] atomically:NO];
	dumpImage([folder stringByAppendingPathComponent:@"composed.png"], frame->color.bytes, frame->colorW, frame->colorH, frame->colorBytes);
	printf("REFLECT_DUMP %s grid=%dx%d hit=%ld sky=%ld defer=%ld none=%ld hit_mean=%.4g\n", dir, w, h, kinds[0], kinds[1], kinds[2],
	       kinds[3], mean);
	free(out);
}
typedef struct Side {
	GiState *g;
	GiPixel *s;
	GiFarState *far;
	int scene, materials, far_, frames;
	int heldScene, heldFar; // GI_SCENE=hold: the first frame's publications
	id<MTLTexture> color, depth;
	uint32_t sequence; // the last captured sequence, for extended frames
	bool skyHeld;      // GI_SKY: the first frame's sky, sun and light direction, kept for the side's life
	simd_float4 sky, sun, lightDir;
	bool sunHeld;      // GI_SUN: the first frame's sun and light direction
	simd_float4 heldSun, heldDir;
	// Another side whose published scene (and distant terrain) this one traces instead of building its own, so that two
	// replays see the same acceleration structures: a structure built twice from the same triangles is not the same
	// bit for bit, and which of two coincident triangles a ray reports can differ between the builds (README, check).
	struct Side *leader;
	// GI_METER=1: the game's flicker meter on this side, summed over the frames after GI_WARMUP
	double meter[GI_FLICKER_VALUES];
	bool sideB; // replaySides' second side (GI_FIXED_B)
	bool ownCache; // the mode sets the light cache's switch itself: the capture's is not applied (replaySwitches)
	bool takesB;   // the second side of compare and shadertime: GI_X_B overrides the captured switch (replaySwitches)
} Side;
typedef struct {
	Ctx ctx;
	Enc enc;
	NSString *source;
	NSString *sourceB; // GI_SHADERS_B: the shaders of compare's side B on the shared scene; nil: side A's
} Replay;

static void replayOpen(Replay *r, const char *shaders) {
	memset(r, 0, sizeof(*r));
	r->ctx.device = MTLCreateSystemDefaultDevice();
	check(r->ctx.device != nil, "device");
	r->ctx.queue = [r->ctx.device newCommandQueue];
	r->enc.ctx = &r->ctx;
	r->source = [fixtureShaders([NSString stringWithUTF8String:shaders]) retain];
	if (getenv("GI_SHADERS_B")) r->sourceB = [fixtureShaders([NSString stringWithUTF8String:getenv("GI_SHADERS_B")]) retain];
}
// A fresh scene store and tracer: every replay starts from the reset the game's capture never had. With a leader the
// side traces the leader's scene store, which the leader publishes and frees; the leader runs each frame first.
static void sideOpen(Replay *r, Side *d, Side *leader, NSString *source) {
	memset(d, 0, sizeof(*d));
	char err[8192] = {0};
	d->leader = leader;
	d->g = leader ? leader->g : mc_gi_new(&r->ctx, err, sizeof err);
	check(d->g != NULL, err);
	d->s = mc_gipixel_new(&r->ctx, (source ?: r->source).UTF8String, err, sizeof err);
	check(d->s != NULL, err);
	if (getenv("GI_REFLECTIONS")) mc_gipixel_reflections(d->s, 1);
	if (getenv("GI_MATERIALS")) mc_gipixel_materials(d->s, 1); // mcopt.shade.ptgi.test.materials
	if (getenv("GI_ROUGH")) mc_gipixel_rough_reflections(d->s, 1); // mcopt.shade.ptgi.test.roughReflections
	// The game's other switches, for timing a capture as a level runs it: GI_YOUNG_PATHS=<0..3> (youngPaths),
	// GI_YOUNG_CLAMP=<strength> (youngClamp, on at 1 in the game), GI_GLASS=<scale> (the glass mirror at that scale),
	// GI_REFLECT_ACTORS=1 (mobs in the mirrors).
	if (getenv("GI_YOUNG_PATHS")) mc_gipixel_young_paths(d->s, atoi(getenv("GI_YOUNG_PATHS")));
	if (getenv("GI_YOUNG_BUDGET")) mc_gipixel_young_budget(d->s, (float)atof(getenv("GI_YOUNG_BUDGET")) / 100); // youngPaths.budget, percent
	if (getenv("GI_YOUNG_CLAMP")) mc_gipixel_young_clamp(d->s, (float)atof(getenv("GI_YOUNG_CLAMP")));
	if (getenv("GI_YOUNG_TILES")) mc_gipixel_young_tiles(d->s, atoi(getenv("GI_YOUNG_TILES")));
	if (getenv("GI_GLASS")) {
		mc_gipixel_glass_reflections(d->s, 1);
		mc_gipixel_glass_scale(d->s, atoi(getenv("GI_GLASS")));
	}
	if (getenv("GI_REFLECT_ACTORS")) mc_gipixel_reflection_actors(d->s, 1);
	// GI_LIGHT_CACHE=1 (mcopt.shade.ptgi.test.lightCache) or 3 (with .lightCache.bounce): the world-space light cache.
	if (getenv("GI_LIGHT_CACHE")) mc_gipixel_light_cache(d->s, atoi(getenv("GI_LIGHT_CACHE")), 1);
	// GI_BOUNCE_SCALE=<percent> (mcopt.shade.ptgi.test.bounceScale): bounced light on that share of the texels (50, 25, 11, 6).
	if (getenv("GI_BOUNCE_SCALE")) mc_gipixel_bounce_scale(d->s, atoi(getenv("GI_BOUNCE_SCALE")));
	// GI_FAST_INTERSECTION=1 (mcopt.shade.ptgi.test.fastIntersection): section structures prefer intersection speed.
	if (getenv("GI_FAST_INTERSECTION") && !leader) mc_gi_fast_intersection(d->g, atoi(getenv("GI_FAST_INTERSECTION")));
	// Measuring aids of the scene store (GI_TEST_STRUCTURES): GI_INSET=<n> adds every cube face again cut into n x n, set
	// just inside its block (more triangles, the same hits); GI_COMPACT=1 compacts every section structure; GI_MERGE=1
	// counts what a greedy merge of unit cube faces would leave (asbuild prints it).
	if (!leader) {
		d->g->testInset = (int)envNumber("GI_INSET", 0);
		d->g->testCompact = envNumber("GI_COMPACT", 0) > 0;
		d->g->testMerge = envNumber("GI_MERGE", 0) > 0;
	}
	// GI_LIGHT_CACHE_TUNE=spacing,confident,refresh: the bounce part's lattice (quarter blocks), samples and refresh (both sides)
	if (getenv("GI_LIGHT_CACHE_TUNE")) {
		int spacing = 0, refresh = 0;
		float confident = 0;
		sscanf(getenv("GI_LIGHT_CACHE_TUNE"), "%d,%f,%d", &spacing, &confident, &refresh);
		mc_gipixel_light_cache_tune(spacing, confident, refresh);
	}
	// GI_BOUNCE_LENDERS=<n>, GI_BOUNCE_RADIUS=<texels>: bounce sample reuse (GI_CONTROL=1024) with another number of
	// lending texels or another reach than the shipped 8 and 24, for measuring.
	if (getenv("GI_BOUNCE_LENDERS") || getenv("GI_BOUNCE_RADIUS"))
		mc_gipixel_reservoir_limits(d->s, -1, getenv("GI_BOUNCE_RADIUS") ? atoi(getenv("GI_BOUNCE_RADIUS")) : -1,
		                            getenv("GI_BOUNCE_LENDERS") ? atoi(getenv("GI_BOUNCE_LENDERS")) : -1);
	// GI_REFLECT_LIGHT=<paths>,<onScreen>: how the mirror lights its hits (mc_gipixel_reflection_light); 0,0 as P1 did.
	const char *light = getenv("GI_REFLECT_LIGHT");
	if (light) mc_gipixel_reflection_light(d->s, atoi(light), strchr(light, ',') ? atoi(strchr(light, ',') + 1) : 1);
	// GI_REFERENCE=1: every mode runs with the reference image on (mcgireference.h), as the game's test switch does.
	if (envNumber("GI_REFERENCE", 0) > 0) mc_gipixel_reference(d->s, 1);
	if (getenv("GI_METER")) mc_gipixel_flicker_configure(d->s, 1, 0);
	if (getenv("GI_METALFX_UPSCALE")) mc_gipixel_metalfx_upscale(d->s, atoi(getenv("GI_METALFX_UPSCALE")));
	if (getenv("GI_METALFX_JITTER")) {
		float x = 0, y = 0;
		check(sscanf(getenv("GI_METALFX_JITTER"), "%f,%f", &x, &y) == 2, "GI_METALFX_JITTER: <x>,<y>");
		mc_gipixel_metalfx_jitter(d->s, 1, x, y);
	}
	d->scene = d->materials = d->far_ = -1;
	d->heldScene = d->heldFar = -1;
}
static void meterPrint(const Side *d);
static void sideClose(Side *d) {
	if (getenv("GI_METER")) meterPrint(d);
	mc_gipixel_free(d->s);
	if (!d->leader) {
		mc_gi_free(d->g);
		mc_fargi_free(d->far);
	}
	[d->color release];
	[d->depth release];
	memset(d, 0, sizeof(*d));
}

static void sideMaterials(Side *d, Capture *c, uint32_t index) {
	NSArray *m = c->materials[@(index)];
	if (!m) {
		CaptureFile f = captureRead(capturePath(c, [NSString stringWithFormat:@"materials-%03u.bin", index]), GI_CAPTURE_MATERIALS);
		NSData *details = captureRecord(f, GI_TAG('D', 'E', 'T', 'L')), *texels = captureRecord(f, GI_TAG('T', 'E', 'X', 'L')),
		       *models = captureRecord(f, GI_TAG('M', 'O', 'D', 'L'));
		check(details && texels, "materials file holds details and texels");
		m = @[details, texels, (id)models ?: NSNull.null];
		c->materials[@(index)] = m;
	}
	NSData *details = m[0], *texels = m[1];
	check(mc_gi_details(d->g, details.bytes, (int)(details.length / sizeof(GiDetail)), texels.bytes, (int)(texels.length / 4)),
	      "replayed material upload");
	NSData *models = m[2] == NSNull.null ? nil : m[2];
	check(mc_gi_model_registry(d->g, models ? (const GiModelFace *)((const uint8_t *)models.bytes + 16) : NULL,
	                           models ? *(const uint32_t *)models.bytes : 0), "replayed model registry");
	d->materials = index;
}
// The same calls ShadeChunkGi makes: materials, every section of the scene, then one submission.
static void sidePublish(Side *d, Capture *c, uint32_t index) {
	CaptureFile f = captureRead(capturePath(c, [NSString stringWithFormat:@"scene-%03u.bin", index]), GI_CAPTURE_SCENE);
	GiCaptureScene head;
	GiParams params;
	NSData *headData = captureRecord(f, GI_TAG('S', 'C', 'N', 'I')), *paramData = captureRecord(f, GI_TAG('P', 'A', 'R', 'M'));
	check(headData.length == sizeof head && paramData.length == sizeof params, "scene header");
	memcpy(&head, headData.bytes, sizeof head);
	memcpy(&params, paramData.bytes, sizeof params);
	if ((int)head.materials != d->materials) sideMaterials(d, c, head.materials);
	NSArray *m = c->materials[@(head.materials)];
	NSData *models = m[2] == NSNull.null ? nil : m[2];
	const GiModelFace *faces = models ? (const GiModelFace *)((const uint8_t *)models.bytes + 16) : NULL;
	int faceCount = models ? *(const uint32_t *)models.bytes : 0;
	GiCell *cells = malloc(4096 * sizeof(GiCell));
	uint32_t sections = 0;
	double uploadMs = 0;
	for (NSUInteger i = 0; i < f.tags.count; i++) {
		if (f.tags[i].unsignedIntValue != GI_TAG('S', 'E', 'C', 'T')) continue;
		const uint8_t *p = f.payloads[i].bytes;
		GiCaptureSection sh;
		memcpy(&sh, p, sizeof sh);
		const GiCell *materials = (const GiCell *)(p + sizeof sh);
		const uint16_t *indices = sh.indexed ? (const uint16_t *)(materials + sh.count) : NULL;
		const GiBox *boxes = (const GiBox *)((const uint8_t *)(materials + sh.count) + (indices ? 4096 * sizeof(uint16_t) : 0));
		check(sizeof sh + sh.count * sizeof(GiCell) + (indices ? 8192 : 0) + sh.boxes * sizeof(GiBox) == f.payloads[i].length, "section size");
		for (int k = 0; k < 4096; k++) cells[k] = materials[indices ? indices[k] : k];
		// Captures from before the built-in surface table carry no classes: give every opaque block one, to see and time
		// the highlights on a real scene (polished everything, the worst case).
		if (getenv("GI_HIGHLIGHT_CLASS"))
			for (int k = 0; k < 4096; k++)
				if ((cells[k].albedo[3] == 1 || cells[k].albedo[3] == 2) && cells[k].sky[1] >= 0 && cells[k].sky[1] < 131072)
					cells[k].sky[1] = floorf(cells[k].sky[1]) + atoi(getenv("GI_HIGHLIGHT_CLASS")) / 128.f;
		// GI_DENSIFY_LAMPS=<one in n>: a denser night scene for timing, every air cell standing on a solid block's top that a
		// hash picks one time in n becomes a lamp with the emission of the first lamp the scene holds (a lantern on the
		// ground, a point light without a body); GI_SCENE_STATS=1 counts the scene's cells by kind.
		static GiCell lampSample;
		static bool lampFound;
		static long stats[8];
		for (int k = 0; k < 4096 && !lampFound; k++)
			if (cells[k].albedo[3] == 0 && (cells[k].emission[0] + cells[k].emission[1] + cells[k].emission[2]) > 0) lampSample = cells[k], lampFound = true;
		if (getenv("GI_DENSIFY_LAMPS") && lampFound) {
			uint32_t every = (uint32_t)atoi(getenv("GI_DENSIFY_LAMPS"));
			for (int k = 256; k < 4096 && every; k++) {
				uint32_t h = (uint32_t)(k + 4096 * (sh.x * 73856093u ^ sh.y * 19349663u ^ sh.z * 83492791u));
				h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15; h *= 0x846ca68bu; h ^= h >> 16;
				if (cells[k].albedo[3] == 0 && cells[k].emission[3] == 0 && cells[k - 256].albedo[3] == 1 && cells[k].sky[2] == 0 && h % every == 0) {
					float sky0 = cells[k].sky[0];
					cells[k] = lampSample;
					cells[k].sky[0] = sky0;
				}
			}
		}
		if (getenv("GI_SCENE_STATS"))
			for (int k = 0; k < 4096; k++) {
				const GiCell *q = cells + k;
				bool lit = q->emission[0] + q->emission[1] + q->emission[2] > 0;
				stats[0] += q->albedo[3] == 1; stats[1] += q->albedo[3] == 3; stats[2] += q->albedo[3] == 0 && lit;
				stats[3] += q->albedo[3] != 0 && lit; stats[4] += q->sky[2] != 0; stats[5] += q->albedo[3] == 4 || q->albedo[3] == 2;
				if (k == 4095) printf("SCENE_STATS after section %d,%d,%d: solid %ld leaves %ld point-lamps %ld glowing-blocks %ld media %ld other(2,4) %ld\n",
				                      sh.x, sh.y, sh.z, stats[0], stats[1], stats[2], stats[3], stats[4], stats[5]);
			}
		uint32_t boxCount = dropped(GI_TAG('B', 'O', 'X', 'S')) ? 0 : sh.boxes;
		uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		check(mc_gi_chunk_put_models(d->g, sh.x, sh.y, sh.z, cells, boxCount ? boxes : NULL, boxCount, faces, faceCount) > 0,
		      "replayed section upload");
		uploadMs += (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6;
		sections++;
	}
	free(cells);
	check(sections == head.sections, "every section of the scene");
	check(mc_gi_chunks_submit(d->g, &params) == 1, "replayed scene submission");
	int status = 0;
	for (int i = 0; i < 20000 && status == 0; i++) {
		status = mc_gi_poll_publish(d->g, 1);
		if (!status) usleep(500);
	}
	check(status == 1, "replayed scene publication");
	if (getenv("GI_PORTAL_PRINT")) {
		// GI_PORTAL_PRINT=1: each opening's lower corner in the traced volume, normal axis and outward sign, and size.
		printf("scene %u: %u openings shape sampling; %u section uploads %.2f ms; sections built %llu, unchanged %llu, same geometry %llu\n", index,
		       d->g->current.portalCount, sections, uploadMs, (unsigned long long)d->g->chunkBuilds, (unsigned long long)d->g->chunkReuses,
		       (unsigned long long)d->g->chunkGeometryReuses);
		uint32_t side = params.info[0], tiles = side * side * side / 64;
		uint64_t hash = 0xcbf29ce484222325ull;
		for (NSUInteger b = 0; b < d->g->current.portals.length; b++) hash = (hash ^ ((const uint8_t *)d->g->current.portals.contents)[b]) * 0x100000001b3ull;
		printf("  table %lu bytes, hash %016llx\n", (unsigned long)d->g->current.portals.length, (unsigned long long)hash);
		const uint32_t *keys = d->g->current.portalCount ? (const uint32_t *)d->g->current.portals.contents + 2 * tiles : NULL;
		for (uint32_t k = 0; k < d->g->current.portalCount; k++)
			printf("  opening %u: corner %u %u %u axis %c %c, %ux%u\n", k, keys[k] & 127, keys[k] >> 7 & 127, keys[k] >> 14 & 127,
			       "xyz"[keys[k] >> 21 & 3], keys[k] >> 23 & 1 ? '+' : '-', (keys[k] >> 24 & 3) + 1, (keys[k] >> 26 & 3) + 1);
	}
	d->scene = index;
}
static void sideFar(Replay *r, Side *d, Capture *c, uint32_t index) {
	CaptureFile f = captureRead(capturePath(c, [NSString stringWithFormat:@"far-%03u.bin", index]), GI_CAPTURE_FAR);
	NSData *info = captureRecord(f, GI_TAG('F', 'A', 'R', 'I')), *cells = captureRecord(f, GI_TAG('F', 'A', 'R', 'C'));
	GiCaptureFar h;
	check(info.length == sizeof h, "distant scene header");
	memcpy(&h, info.bytes, sizeof h);
	check(cells.length == (size_t)h.side * h.side * sizeof(GiFarCell), "distant columns");
	if (!d->far) d->far = mc_fargi_new(&r->ctx);
	check(d->far && mc_fargi_submit(d->far, h.x, h.z, h.side, cells.bytes), "replayed distant terrain submission");
	int state = 0;
	for (int i = 0; i < 20000 && !(state & 12); i++) {
		state = mc_fargi_poll(d->far);
		if (!(state & 12)) usleep(500);
	}
	check(state & 4, "replayed distant terrain publication");
	d->far_ = index;
}

typedef struct {
	uint32_t tryClear, trySet; // control.x bits removed and added
	long long seed;            // < 0: the captured sequence
	bool strict;
	// loop > 0: frame f replays captured frame f mod loop (a held camera, loop a multiple of its jitter period). The
	// first frame of each later pass takes what the resolve carries from the frame before (reprojection, reset, motion
	// flags and entity deltas) from across, the parameters of captured frame "period", whose predecessor has the
	// jitter of the loop's last frame; NULL keeps captured frame 0's own.
	int loop;
	const GiPixelParams *across;
	bool resetFirst; // frame 0 resets the history whatever was captured
	bool resetNow;   // this frame resets the history (trend mode's "r" segments, as the game's history reset)
	int hold;        // > 0: every frame replays captured frame hold - 1, the camera held after the first (reference mode)
} RunSpec;
typedef struct {
	int frames, methodsMatched, variantsMatched, gridsMatched, compared, forced; // forced: frames not run with the game's filter
	int dispatchCompared, dispatchMatched; // frames whose capture keeps every dispatch's 64-bit flags, and those equal
	int unready, unreadyKinds[5]; // frames replayed without a feature the game's pipelines were not ready for: cache, split, shade, feet, young
} RunCheck;

// The trace's dispatches a capture row keeps (mcgicapture.m "dispatch"): false for a capture written before it kept them.
static bool captureDispatch(NSDictionary *row, uint64_t out[4]) {
	NSDictionary *d = [row isKindOfClass:NSDictionary.class] ? row[@"dispatch"] : nil;
	memset(out, 0, 4 * sizeof *out);
	if (![d isKindOfClass:NSDictionary.class]) return false;
	NSString *const names[4] = {@"diffuse", @"direct", @"bounce", @"reuse"};
	for (int i = 0; i < 4; i++) out[i] = [d[names[i]][@"flags"] unsignedLongLongValue];
	return true;
}
// The switches the game traced each captured frame with (mcgicapture.m "switches"), applied to the side before its resolve,
// so that the replay builds and runs the estimator the capture was taken with: the light cache and its bounce part, the
// bounce split's cycle, the young paths and their budget, the entity shadow and the player's feet, the cache's tune.
// The environment still wins, side by side: side A (and every side of a mode without a side B) keeps GI_X when it is set;
// side B (Side.takesB: compare's and shadertime's) takes GI_X_B when set, else GI_X when set, else the captured value, for
// GI_LIGHT_CACHE, GI_BOUNCE_SCALE, GI_YOUNG_PATHS and GI_YOUNG_BUDGET; GI_LIGHT_CACHE_TUNE (both sides). A mode that sets
// the light cache itself keeps it (Side.ownCache). GI_CAPTURED_SWITCHES=0 applies none, as replays did before. A capture
// written before the manifest kept them (no "switches") replays as before.
//
// What ran, not only what was asked: in the game a feature whose pipelines are still building is traced without (the light
// cache and its bounce part, the entity shadow, the player's feet, the bounce split, the young paths' schedule), while its
// switch says on. Where a frame's recorded dispatch lacks such a feature that its recorded switch asks for, the replay
// traces that frame without it too (giTestUnready in mcgipixel.m, the deferred lookups answered as still building), and
// counts the frames where that held a lookup back (RunCheck.unready, printed by printChecks; replayUnreadyCount).
static bool replayIgnoresSwitches; // the round trip's control replay
static bool replayIgnoresUnready;  // the round trip's control replay of frames that ran before their pipelines were ready
static void applyLightCache(GiPixel *s, const char *v) { mc_gipixel_light_cache(s, atoi(v), 1); }
static void applyBounceScale(GiPixel *s, const char *v) { mc_gipixel_bounce_scale(s, atoi(v)); }
static void applyYoungPaths(GiPixel *s, const char *v) { mc_gipixel_young_paths(s, atoi(v)); }
static void applyYoungBudget(GiPixel *s, const char *v) { mc_gipixel_young_budget(s, (float)atof(v) / 100); }
// true: the side keeps its own value from the environment (set at its opening, or here for side B's _B form).
static bool sideOverride(const Side *d, const char *name, void (*apply)(GiPixel *, const char *)) {
	char b[64];
	snprintf(b, sizeof b, "%s_B", name);
	if (d->takesB && getenv(b)) {
		apply(d->s, getenv(b));
		return true;
	}
	return getenv(name) != NULL;
}
static void replaySwitches(Side *d, NSDictionary *row) {
	memset(giTestUnready, 0, sizeof giTestUnready);
	giTestUnreadyHeld = 0;
	NSDictionary *w = [row isKindOfClass:NSDictionary.class] ? row[@"switches"] : nil;
	if (![w isKindOfClass:NSDictionary.class] || replayIgnoresSwitches || envNumber("GI_CAPTURED_SWITCHES", 1) == 0) return;
	bool ownCache = d->ownCache || sideOverride(d, "GI_LIGHT_CACHE", applyLightCache);
	bool ownSplit = sideOverride(d, "GI_BOUNCE_SCALE", applyBounceScale);
	bool ownYoung = sideOverride(d, "GI_YOUNG_PATHS", applyYoungPaths);
	int cache = [w[@"lightCache"] intValue], young = [w[@"youngPaths"] intValue];
	uint32_t cycle = [w[@"bounceCycle"] unsignedIntValue];
	bool shade = [w[@"entityShade"] intValue] != 0, feet = [w[@"playerFeet"] intValue] != 0;
	if (!ownCache) mc_gipixel_light_cache(d->s, cache, 1);
	if (!ownSplit) d->s->bounceCycle = cycle;
	if (!ownYoung) mc_gipixel_young_paths(d->s, young);
	if (!sideOverride(d, "GI_YOUNG_BUDGET", applyYoungBudget)) mc_gipixel_young_budget(d->s, [w[@"youngBudget"] floatValue]);
	mc_gipixel_entity_shade(d->s, shade);
	mc_gipixel_player_feet(d->s, feet);
	NSArray *tune = w[@"cacheTune"];
	if (!getenv("GI_LIGHT_CACHE_TUNE") && [tune isKindOfClass:NSArray.class] && tune.count == 3)
		mc_gipixel_light_cache_tune([tune[0] intValue], [tune[1] floatValue], [tune[2] intValue]);
	// The features the frame asked for and traced without.
	uint64_t ran[4];
	if (!captureDispatch(row, ran) || replayIgnoresUnready) return;
	uint64_t traced = ran[0] | ran[1] | ran[2];
	NSDictionary *state = row[@"state"];
	GiRayFlags held = 0;
	if (!ownCache && (cache & 1) && !(traced & GI_RAY_LIGHT_CACHE)) held |= GI_RAY_LIGHT_CACHE | GI_RAY_LIGHT_CACHE_BOUNCE;
	if (!ownCache && (cache & 3) == 3 && (traced & GI_RAY_LIGHT_CACHE) && !(traced & GI_RAY_LIGHT_CACHE_BOUNCE)) held |= GI_RAY_LIGHT_CACHE_BOUNCE;
	if (!ownSplit && cycle > 1 && !ran[1] && !ran[2]) held |= GI_RAY_BOUNCE_SPLIT | GI_RAY_BOUNCE_PASS;
	if (shade && !(traced & GI_RAY_ACTOR_SHADE)) held |= GI_RAY_ACTOR_SHADE;
	if (feet && !(traced & GI_RAY_PLAYER_FEET)) held |= GI_RAY_PLAYER_FEET;
	if (!ownYoung && young && [state isKindOfClass:NSDictionary.class] && [state[@"youngSchedule"] unsignedLongLongValue] == 0)
		held |= GI_RAY_YOUNG_PATHS | GI_RAY_YOUNG_SKIP;
	giTestUnready[0] = held;
	// The reuse pass: its own pipeline with the light cache may still have been building when the path kernel's was ready.
	if (ran[3] && !ownCache && (cache & 1) && (traced & GI_RAY_LIGHT_CACHE) && !(ran[3] & GI_RAY_LIGHT_CACHE)) giTestUnready[1] = GI_RAY_LIGHT_CACHE;
	// (a feature whose conditions did not hold, such as the entity shadow without entities, is not asked for in the replay
	// either: holding it back changes nothing, and the frame is counted only where a lookup was refused, replayUnreadyCount)
}
// After the resolve: whether holding back a feature changed what the frame looked up, counted by kind.
static void replayUnreadyCount(RunCheck *rc) {
	GiRayFlags held = giTestUnreadyHeld;
	memset(giTestUnready, 0, sizeof giTestUnready); // (this frame's alone)
	giTestUnreadyHeld = 0;
	if (!held) return;
	const GiRayFlags kinds[5] = {GI_RAY_LIGHT_CACHE | GI_RAY_LIGHT_CACHE_BOUNCE, GI_RAY_BOUNCE_SPLIT | GI_RAY_BOUNCE_PASS, GI_RAY_ACTOR_SHADE,
	                             GI_RAY_PLAYER_FEET, GI_RAY_YOUNG_PATHS | GI_RAY_YOUNG_SKIP};
	rc->unready++;
	for (int i = 0; i < 5; i++) rc->unreadyKinds[i] += (held & kinds[i]) != 0;
}

static uint8_t replaySway[240];
// One frame on one side: the inputs exactly as captured, then the resolve. extended frames repeat the last one;
// with spec->loop, frames past the loop start it again (wrapped).
static bool replayEnergySet; // energychroma, switchtime and specks set the MetalFX energy switch per side and state
static FrameResult sideFrame(Replay *r, Side *d, Capture *c, int f, const RunSpec *spec, RunCheck *rc) {
	bool cyclic = spec->loop > 0, wrapped = cyclic && f >= spec->loop;
	bool held = spec->hold > 0;
	bool extended = held ? f > 0 : !cyclic && f >= c->frames;
	int source = held ? spec->hold - 1 : cyclic ? f % spec->loop : extended ? c->frames - 1 : f;
	CaptureFile frame = captureFrame(c, &r->ctx, source);
	GiCaptureFrameInfo info;
	GiPixelParams p;
	NSData *infoData = frameRecord(frame, GI_TAG('I', 'N', 'F', 'O')), *paramData = frameRecord(frame, GI_TAG('P', 'R', 'M', 'S'));
	check(infoData.length == sizeof info && paramData.length == sizeof p, "frame header");
	memcpy(&info, infoData.bytes, sizeof info);
	memcpy(&p, paramData.bytes, sizeof p);
	// GI_SKY=hold: a capture taken while the sky changes (dawn, dusk) jumps back at every loop wrap, which the resolve
	// takes for a lighting change and restarts the history. Hold the first frame's sky, sun and light direction
	// instead; ramp:<r> also scales the held sky by (1+r)^f, a smooth dawn without the jumps.
	const char *sky = getenv("GI_SKY");
	if (sky && (!strcmp(sky, "hold") || !strncmp(sky, "ramp:", 5) || !strncmp(sky, "tick:", 5))) {
		if (!d->skyHeld) d->sky = p.sky, d->sun = p.sun, d->lightDir = p.lightDir, d->skyHeld = true;
		// tick: the game's sky moves once a tick, every third frame at 60 frames a second, by three frames' worth.
		float steps = sky[0] == 'r' ? (float)f : sky[0] == 't' ? (float)(3 * (f / 3)) : 0;
		p.sky.xyz = d->sky.xyz * powf(1 + (float)(sky[0] == 'h' ? 0 : atof(sky + 5)), steps);
		p.sun.xyz = d->sun.xyz;
		p.lightDir.xyz = d->lightDir.xyz;
	} else if (sky && (!strncmp(sky, "step:", 5) || !strncmp(sky, "jump:", 5))) {
		if (!d->skyHeld) d->sky = p.sky, d->sun = p.sun, d->lightDir = p.lightDir, d->skyHeld = true;
		const char *second = strchr(sky + 5, ':');
		check(second != NULL, "GI_SKY: step:<rate>:<period> or jump:<factor>:<frame>");
		double a = atof(sky + 5), b = atof(second + 1);
		check(sky[0] == 'j' || b > 0, "GI_SKY step period");
		p.sky.xyz = d->sky.xyz * (float)(sky[0] == 's' ? pow(1 + a, b * floor(f / b)) : f >= b ? a : 1);
		p.sun.xyz = d->sun.xyz;
		p.lightDir.xyz = d->lightDir.xyz;
	} else check(!sky, "GI_SKY: hold, ramp:<rate per frame>, tick:<rate per frame>, step:<rate>:<period> or jump:<factor>:<frame>");
	const char *sun = getenv("GI_SUN");
	if (sun && (!strcmp(sun, "off") || !strncmp(sun, "scale:", 6))) {
		// off: no sun or moon (a night capture without its moon); scale:<k> the captured light times k (0.35 a new moon's
		// share of a full one's), its direction kept.
		p.sun.xyz *= sun[0] == 'o' ? 0.f : (float)atof(sun + 6);
	} else if (sun) {
		if (!d->sunHeld) d->heldSun = p.sun, d->heldDir = p.lightDir, d->sunHeld = true;
		double angle = 0;
		if (!strncmp(sun, "turn:", 5)) angle = atof(sun + 5) * f;
		else if (!strncmp(sun, "step:", 5) || !strncmp(sun, "jump:", 5)) {
			const char *second = strchr(sun + 5, ':');
			check(second != NULL, "GI_SUN: step:<radians>:<period> or jump:<radians>:<frame>");
			double a = atof(sun + 5), b = atof(second + 1);
			check(sun[0] == 'j' || b > 0, "GI_SUN step period");
			angle = sun[0] == 's' ? a * b * floor(f / b) : f >= b ? a : 0;
		} else check(!strcmp(sun, "hold"), "GI_SUN: hold, turn:<radians per frame>, step:<radians per frame>:<period> or jump:<radians>:<frame>");
		// Rotate in the plane of the held direction and the x axis, toward -x.
		simd_double3 d0 = simd_normalize(simd_make_double3(d->heldDir.x, d->heldDir.y, d->heldDir.z));
		simd_double3 toward = simd_make_double3(-1, 0, 0) - d0 * simd_dot(d0, simd_make_double3(-1, 0, 0));
		toward = simd_length(toward) > 1e-9 ? simd_normalize(toward) : simd_make_double3(0, 0, 1);
		simd_double3 turned = d0 * cos(angle) + toward * sin(angle);
		p.sun.xyz = d->heldSun.xyz;
		p.lightDir.xyz = simd_make_float3((float)turned.x, (float)turned.y, (float)turned.z) * simd_length(d->heldDir.xyz);
	}
	const char *sceneMode = getenv("GI_SCENE");
	check(!sceneMode || !strcmp(sceneMode, "hold") || !strcmp(sceneMode, "follow"), "GI_SCENE: hold or follow");
	if (sceneMode && sceneMode[0] == 'h') {
		if (d->heldScene < 0) d->heldScene = (int)info.scene, d->heldFar = (int)info.far;
		info.scene = (uint32_t)d->heldScene, info.far = (uint32_t)d->heldFar;
	}
	if (d->leader) {
		// The leader has run this frame and published what it needs.
		d->scene = d->leader->scene, d->materials = d->leader->materials, d->far_ = d->leader->far_, d->far = d->leader->far;
		check(d->scene == (int)info.scene || dropped(GI_TAG('S', 'C', 'N', 'E')), "a shared scene follows its leader");
	}
	if ((int)info.scene != d->scene && (d->scene < 0 || !dropped(GI_TAG('S', 'C', 'N', 'E')))) sidePublish(d, c, info.scene);
	if ((info.flags & GI_FRAME_NO_FAR) || dropped(GI_TAG('F', 'A', 'R', 'S'))) mc_gipixel_set_far(d->s, NULL);
	else {
		if ((int)info.far != d->far_) sideFar(r, d, c, info.far);
		mc_gipixel_set_far(d->s, d->far);
	}
	Enc *e = &r->enc;
	// GI_FILTER: compute (default) and raw replace the game's denoiser choice, which allocates differently; game keeps it.
	const char *filter = getenv("GI_FILTER") ? getenv("GI_FILTER") : "compute";
	int allocation = info.allocationFlags;
	float denoise = p.settings.z;
	if (!strcmp(filter, "compute") || !strcmp(filter, "raw")) {
		allocation |= 2;
		denoise = !strcmp(filter, "raw") ? 0 : 2;
	} else if (!strcmp(filter, "metalfx")) {
		allocation &= ~2;
		denoise = 1;
	} else check(!strcmp(filter, "game"), "GI_FILTER: compute, raw, metalfx or game");
	// GI_GRID=<numerator>/<denominator>: trace at another fraction of the captured render size (the game's 480x300 at a
	// 960x600 render is 1/2); the guides stay at render size, as in the game.
	const char *grid = getenv("GI_GRID");
	if (grid) {
		int num = 0, den = 0;
		check(sscanf(grid, "%d/%d", &num, &den) == 2 && num > 0 && den >= num, "GI_GRID: <numerator>/<denominator>, at most 1");
		info.numerator = (uint32_t)num, info.denominator = (uint32_t)den;
		info.traceW = (uint32_t)(((int64_t)info.renderW * num + den - 1) / den);
		info.traceH = (uint32_t)(((int64_t)info.renderH * num + den - 1) / den);
		info.allocationFlags &= ~1u;
	}
	bool forced = allocation != info.allocationFlags || denoise != p.settings.z || grid;
	info.allocationFlags = allocation;
	p.settings.z = denoise;
	// A first frame on a dynamic grid that the game had kept from an earlier, larger viewport: allocate that grid first.
	if (d->frames == 0 && (info.allocationFlags & 1)) {
		int expectW = (int)(((int64_t)info.renderW * info.numerator + info.denominator - 1) / info.denominator);
		int expectH = (int)(((int64_t)info.renderH * info.numerator + info.denominator - 1) / info.denominator);
		if (expectW != info.traceW || expectH != info.traceH) {
			int rw = MIN(info.allocW, (int)(((int64_t)info.traceW * info.denominator) / info.numerator));
			int rh = MIN(info.allocH, (int)(((int64_t)info.traceH * info.denominator) / info.numerator));
			mc_gipixel_begin_scaled(d->s, e, info.allocW, info.allocH, rw, rh, info.numerator, info.denominator, info.allocationFlags & ~1);
		}
	}
	// (mcopt.shade.ptgi.test.fixed.*, read each frame: GI_B_ENV can set it for shadertime's side B, GI_FIXED_B for compare's)
	mc_gipixel_fixed(d->s, (int)envNumber(d->sideB && getenv("GI_FIXED_B") ? "GI_FIXED_B" : "GI_FIXED", 1));
	check(mc_gipixel_begin_scaled(d->s, e, info.allocW, info.allocH, info.renderW, info.renderH, info.numerator, info.denominator,
	                              info.allocationFlags) != 0, "replayed guide allocation");
	if (d->s->w != info.traceW || d->s->h != info.traceH) {
		fprintf(stderr, "frame %d: trace grid %dx%d, the game's was %dx%d\n", f, d->s->w, d->s->h, info.traceW, info.traceH);
		check(!spec->strict, "replayed trace grid");
	} else rc->gridsMatched++;
	NSData *t;
	if ((t = frameRecord(frame, GI_TAG('M', 'A', 'T', 'L')))) uploadRegion(e, d->s->material, t, "material guide");
	if ((t = frameRecord(frame, GI_TAG('R', 'D', 'P', 'T')))) uploadRegion(e, d->s->rasterDepth, t, "raster depth guide");
	if ((t = frameRecord(frame, GI_TAG('R', 'E', 'P', 'L')))) uploadRegion(e, d->s->replaced, t, "replaced lighting guide");
	NSData *colorData = frameRecord(frame, GI_TAG('C', 'O', 'L', 'R')), *depthData = frameRecord(frame, GI_TAG('D', 'P', 'T', 'H'));
	check(depthData != nil, "frame holds the world depth");
	GiCaptureTexture ch = {MTLPixelFormatRGBA16Float, 0, 0, 8, (uint32_t)info.allocW, (uint32_t)info.allocH}, dh;
	if (colorData) memcpy(&ch, colorData.bytes, sizeof ch);
	memcpy(&dh, depthData.bytes, sizeof dh);
	if (!d->color || d->color.pixelFormat != ch.format || d->color.width != ch.fullWidth || d->color.height != ch.fullHeight || !colorData) {
		[d->color release];
		d->color = clearedTexture(e, ch.format, ch.fullWidth, ch.fullHeight); // composition accumulates into stale colour
	}
	if (!d->depth || d->depth.pixelFormat != dh.format || d->depth.width != dh.fullWidth || d->depth.height != dh.fullHeight) {
		[d->depth release];
		d->depth = clearedTexture(e, dh.format, dh.fullWidth, dh.fullHeight);
	}
	if (colorData) uploadRegion(e, d->color, colorData, "scene colour");
	uploadRegion(e, d->depth, depthData, "world depth");

	NSData *gpu = frameRecord(frame, GI_TAG('S', 'G', 'P', 'U')), *moving = frameRecord(frame, GI_TAG('M', 'O', 'V', 'E'));
	[testGpu release];
	testGpu = gpu ? [r->ctx.device newBufferWithBytes:gpu.bytes length:gpu.length options:MTLResourceStorageModeShared] : nil;
	[testMoving release];
	testMoving = moving ? [r->ctx.device newBufferWithBytes:moving.bytes length:moving.length options:MTLResourceStorageModeShared] : nil;
	NSData *atmosphere = frameRecord(frame, GI_TAG('A', 'T', 'M', 'O')), *dome = frameRecord(frame, GI_TAG('D', 'O', 'M', 'E'));
	[testAtmosphere release];
	[testCloudDome release];
	testAtmosphere = atmosphere ? sharedTexture(&r->ctx, atmosphere) : nil;
	testCloudDome = dome ? sharedTexture(&r->ctx, dome) : nil;
	NSData *sway = frameRecord(frame, GI_TAG('S', 'W', 'A', 'Y'));
	if (sway) memcpy(replaySway, sway.bytes, MIN(sway.length, sizeof replaySway));
	testPlantSway = sway ? replaySway : NULL;
	if (info.flags & GI_FRAME_ACTORS) {
		mc_gipixel_actor_begin(d->s, 1);
		for (NSUInteger i = 0; i < frame.tags.count; i++) {
			if (frame.tags[i].unsignedIntValue != GI_TAG('A', 'C', 'T', 'R') || dropped(GI_TAG('A', 'C', 'T', 'R'))) continue;
			NSData *a = frame.payloads[i];
			GiCaptureActor h;
			memcpy(&h, a.bytes, sizeof h);
			check(h.skin < c->skins.count && a.length == sizeof h + (size_t)h.quads * 4 * h.stride, "entity draw");
			id<MTLBuffer> vertices = [r->ctx.device newBufferWithBytes:(const uint8_t *)a.bytes + sizeof h length:a.length - sizeof h
			                                                   options:MTLResourceStorageModeShared];
			check(mc_gipixel_actor_record(d->s, vertices, 0, h.quads, h.stride, h.uv, h.color, c->skins[h.skin], h.alpha),
			      "replayed entity draw");
			[vertices release];
		}
	} else mc_gipixel_actor_begin(d->s, 0);

	if (!extended) d->sequence = p.control.z;
	else {
		// The camera holds still: no reset, the previous view is this one, entities do not move.
		p.control.w = 0;
		p.prevViewProj = simd_inverse(p.invViewProj);
		for (int i = 0; i < 32; i++) p.moverBounds[3 * i + 2] = (simd_float4){0};
		p.control.z = d->sequence + (held ? f : f - source);
	}
	if (wrapped) {
		if (source == 0 && spec->across) {
			const GiPixelParams *a = spec->across;
			p.prevViewProj = a->prevViewProj;
			p.control.w = a->control.w;
			p.movers.y = a->movers.y;
			p.movers.z = a->movers.z;
			for (int i = 0; i < 32; i++) p.moverBounds[3 * i + 2] = a->moverBounds[3 * i + 2];
		}
		p.control.z += (uint32_t)(f - source); // the sequence runs on as if the capture had
	}
	// GI_FAKE_PAN=<degrees per frame>: the reprojection is told the camera turned about its own position by that yaw since
	// the last frame (the guides stay as captured), so the trace and the filter work as under a pan: no texel is held,
	// history follows the turn and a band at the edge and behind depth steps is new. For timing a held capture in motion.
	if (getenv("GI_FAKE_PAN") && f > 0) {
		float a = (float)(atof(getenv("GI_FAKE_PAN")) * M_PI / 180);
		simd_float4x4 turn = {.columns = {{cosf(a), 0, -sinf(a), 0}, {0, 1, 0, 0}, {sinf(a), 0, cosf(a), 0}, {0, 0, 0, 1}}};
		p.prevViewProj = simd_mul(p.prevViewProj, turn);
	}
	if ((spec->resetFirst && f == 0) || spec->resetNow) p.control.w = 1;
	if (spec->seed >= 0) p.control.z = (uint32_t)(spec->seed + f);
	p.control.x = (p.control.x & ~spec->tryClear) | spec->trySet;
	// GI_SPP=<n>: n whole paths per traced texel (1..8), no fractional quarters.
	if (getenv("GI_SPP")) {
		int spp = atoi(getenv("GI_SPP"));
		check(spp >= 1 && spp <= 8, "GI_SPP: 1 to 8");
		p.control.x = (p.control.x & ~0x30Fu) | (uint32_t)spp;
	}
	// GI_CONTROL=<mask>: bits ORed into control.x below the GI_TRY byte (for trials on a free control bit).
	if (getenv("GI_CONTROL")) p.control.x |= (uint32_t)strtoul(getenv("GI_CONTROL"), NULL, 0) & 0xffffffu;
	// GI_BOUNCES=<n>: at most n diffuse bounces (1..8) instead of the captured setting.
	if (getenv("GI_BOUNCES")) {
		int bounces = atoi(getenv("GI_BOUNCES"));
		check(bounces >= 1 && bounces <= 8, "GI_BOUNCES: 1 to 8");
		p.control.y = (uint32_t)bounces;
	}
	const char *steady = getenv("GI_STEADY");
	if (steady) {
		check(!strcmp(steady, "global") || !strcmp(steady, "texel"), "GI_STEADY: global or texel");
		p.control.x = steady[0] == 'g' ? p.control.x | GI_STEADY_GLOBAL : p.control.x & ~GI_STEADY_GLOBAL;
	}
	const char *rate = getenv("GI_STEADY_RATE");
	if (rate) {
		check(!strcmp(rate, "frame") || !strcmp(rate, "average"), "GI_STEADY_RATE: frame or average");
		p.control.x = rate[0] == 'f' ? p.control.x | GI_STEADY_PER_FRAME : p.control.x & ~GI_STEADY_PER_FRAME;
	}
	// The specular highlight test switch, set or cleared whatever was captured.
	const char *highlights = getenv("GI_HIGHLIGHTS");
	if (highlights) p.control.x = atoi(highlights) ? p.control.x | GI_TEST_HIGHLIGHTS : p.control.x & ~GI_TEST_HIGHLIGHTS;
	giCaptureNotes[GI_NOTE_DIFFUSE] = giCaptureNotes[GI_NOTE_MIRROR] = ~0u;
	memset(&giCaptureTrace, 0, sizeof giCaptureTrace);
	replaySwitches(d, source < (int)c->rows.count ? c->rows[source] : nil);
	if (getenv("GI_STEADY_PRINT"))
		printf("STEADY frame=%d global_limit=%.1f sky=%.5g sun=%.5g sun_direction=%.5f,%.5f,%.5f\n", f, giSteadyHistoryLimit(d->s, &p),
		       simd_reduce_max(p.sky.xyz), simd_reduce_max(p.sun.xyz), p.lightDir.x, p.lightDir.y, p.lightDir.z);
	// GI_SHAFTS: the light-shaft preview's volume (mcopt.shade.ptgi.test.shafts), so stages times it on a real scene.
	if (getenv("GI_SHAFTS")) mc_gipixel_shafts(d->s, 1, 1);
	// The MetalFX energy correction (mcopt.shade.ptgi.test.metalfxEnergy), on as in the game unless GI_METALFX_ENERGY=0; the
	// modes that compare it set it per side themselves (replayEnergySet).
	if (!replayEnergySet) mc_gipixel_metalfx_energy(d->s, getenv("GI_METALFX_ENERGY") ? atoi(getenv("GI_METALFX_ENERGY")) : 1);
	int method = mc_gipixel_resolve(d->s, d->g, e, d->color, d->depth, &p);
	replayUnreadyCount(rc);
	check(method > 0, "replayed resolve");
	const char *reflectDump = getenv("GI_REFLECT_DUMP");
	id<MTLTexture> mirror = reflectDump && f == (int)envNumber("GI_REFLECT_DUMP_FRAME", c->frames - 1) ? mc_gipixel_water_reflection() : nil;
	id<MTLBuffer> mirrorRead = mirror ? encodeRead(e, mirror) : nil;
	FrameResult result = frameResult(e, d->s, d->color, method);
	if (getenv("GI_METER")) {
		// The frame's counters arrive by its completion handler.
		double v[GI_FLICKER_VALUES] = {0};
		for (int tries = 0; tries < 4000; tries++) {
			check(mc_gipixel_flicker(d->s, v, GI_FLICKER_VALUES) == GI_FLICKER_VALUES, "flicker meter readback");
			if (v[GI_FLICKER_VALUES - 1] > 0) break;
			usleep(250);
		}
		if (f >= (int)envNumber("GI_WARMUP", 16))
			for (int i = 0; i < GI_FLICKER_VALUES; i++)
				d->meter[i] = i % GI_FLICKER_IMAGE == GI_FLICKER_MAX_JUMP && i < 2 * GI_FLICKER_IMAGE ? fmax(d->meter[i], v[i]) : d->meter[i] + v[i];
	}
	if (mirrorRead) reflectionDump(reflectDump, mirrorRead, (int)mirror.width, (int)mirror.height / 2, &result); // (the mirror; its second grid below)
	if (getenv("GI_SHAFTS") && getenv("GI_SHAFTS_PRINT") && d->s->shaftVolume) {
		// The share of the volume the light reaches, and where the volume sits.
		id<MTLTexture> t = d->s->shaftVolume;
		size_t n = t.width;
		id<MTLBuffer> b = [e->ctx->device newBufferWithLength:n * n * n options:MTLResourceStorageModeShared];
		id<MTLBlitCommandEncoder> c = [mc_frame_cmd(e) blitCommandEncoder];
		[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(n, n, n)
		          toBuffer:b destinationOffset:0 destinationBytesPerRow:n destinationBytesPerImage:n * n];
		[c endEncoding];
		finish(e);
		const uint8_t *v = b.contents;
		double lit = 0;
		for (size_t i = 0; i < n * n * n; i++) lit += v[i] / 255.0;
		printf("SHAFTS frame=%d volume %zu^3 lit share %.4f corner %.1f,%.1f,%.1f light=%.3f,%.3f,%.3f\n", f, n, lit / (double)(n * n * n),
		       d->s->shaftCorner.x, d->s->shaftCorner.y, d->s->shaftCorner.z, p.lightDir.x, p.lightDir.y, p.lightDir.z);
		[b release];
	}
	if (getenv("GI_STEADY_PRINT") && atoi(getenv("GI_STEADY_PRINT")) >= 2 && method == 3) steadyHistoryPrint(e, d->s, f);
	if (getenv("GI_HASH")) {
		// Raw radiance without its alpha (validity and the daylight share), the filtered image and the composed frame.
		uint64_t hashes[3] = {1469598103934665603ull, 1469598103934665603ull, 1469598103934665603ull};
		const uint8_t *raw = result.raw.bytes;
		for (NSUInteger i = 0; i < result.raw.length; i++)
			if ((i & 7) < 6) hashes[0] = (hashes[0] ^ raw[i]) * 1099511628211ull;
		NSData *images[2] = {result.output, result.color};
		for (int k = 0; k < 2; k++) {
			const uint8_t *b = images[k].bytes;
			for (NSUInteger i = 0; i < images[k].length; i++) hashes[k + 1] = (hashes[k + 1] ^ b[i]) * 1099511628211ull;
		}
		printf("HASH frame=%d raw_rgb=%016llx filtered=%016llx composed=%016llx\n", f, hashes[0], hashes[1], hashes[2]);
	}
	if (forced) rc->forced++;
	else if (!extended && !wrapped && f < (int)c->rows.count && c->rows[f][@"method"]) {
		NSDictionary *row = c->rows[f];
		rc->compared++;
		bool sameMethod = [row[@"method"] intValue] == method;
		bool sameVariant = [row[@"diffuseFlags"] unsignedIntValue] == result.diffuse && [row[@"mirrorFlags"] unsignedIntValue] == result.mirror;
		// A capture that keeps every dispatch in all 64 bits (its "dispatch") is compared on all of them.
		uint64_t game[4];
		bool dispatches = captureDispatch(row, game);
		bool sameDispatch = !dispatches || !memcmp(game, result.dispatch, sizeof game);
		rc->methodsMatched += sameMethod;
		rc->variantsMatched += sameVariant && sameDispatch;
		rc->dispatchCompared += dispatches;
		rc->dispatchMatched += dispatches && sameDispatch;
		if (!sameMethod || !sameVariant) {
			fprintf(stderr, "frame %d: method %d variant 0x%x/0x%x, the game's was %d 0x%x/0x%x\n", f, method, result.diffuse, result.mirror,
			        [row[@"method"] intValue], [row[@"diffuseFlags"] unsignedIntValue], [row[@"mirrorFlags"] unsignedIntValue]);
			check(!spec->strict, "replayed frame runs the game's filter and ray-pipeline variant");
		}
		if (!sameDispatch) {
			fprintf(stderr, "frame %d: dispatches 0x%llx/0x%llx/0x%llx/0x%llx (diffuse/direct/bounce/reuse), the game's were 0x%llx/0x%llx/0x%llx/0x%llx\n",
			        f, result.dispatch[0], result.dispatch[1], result.dispatch[2], result.dispatch[3], game[0], game[1], game[2], game[3]);
			check(!spec->strict, "replayed frame runs the game's trace dispatches in all 64 flag bits");
		}
	}
	d->frames++;
	rc->frames++;
	return result;
}

// GI_METER: one line in the form of the game's (ShadePixelGi.flickerImage), filtered image then raw.
static void meterPrint(const Side *d) {
	printf("METER frames=%.0f", d->meter[GI_FLICKER_VALUES - 1]);
	for (int k = 0; k < 2; k++) {
		const double *v = d->meter + k * GI_FLICKER_IMAGE;
		double valid = fmax(v[GI_FLICKER_VALID], 1), energy = fmax(v[GI_FLICKER_ENERGY], 1e-30), compared = fmax(v[GI_FLICKER_COMPARED], 1);
		printf(" | %s mean=%.5g up25=%.4g up50=%.4g up100=%.4g down25=%.4g down100=%.4g upE=%.4g downE=%.4g max=%.3g", k ? "raw" : "filtered",
		       v[GI_FLICKER_ENERGY] / valid, v[GI_FLICKER_UP25] / compared, v[GI_FLICKER_UP50] / compared, v[GI_FLICKER_UP100] / compared,
		       v[GI_FLICKER_DOWN25] / compared, v[GI_FLICKER_DOWN100] / compared, v[GI_FLICKER_UP_ENERGY] / energy, v[GI_FLICKER_DOWN_ENERGY] / energy,
		       v[GI_FLICKER_MAX_JUMP]);
		if (k) printf(" out8=%.4g out32=%.4g", v[GI_FLICKER_OUT8] / valid, v[GI_FLICKER_OUT32] / valid);
	}
	printf("\n");
}
static int frameCount(Capture *c) {
	int n = (int)envNumber("GI_FRAMES", c->frames);
	return n > 0 ? n : c->frames;
}
static long long seedOverride(void) {
	return getenv("GI_SEED") ? atoll(getenv("GI_SEED")) : -1;
}

static void printChecks(const char *name, const RunCheck *rc) {
	char unready[160] = "";
	if (rc->unready)
		snprintf(unready, sizeof unready, " traced_without_unready=%d (cache %d, split %d, shade %d, feet %d, young %d: as the game, its pipelines building)",
		         rc->unready, rc->unreadyKinds[0], rc->unreadyKinds[1], rc->unreadyKinds[2], rc->unreadyKinds[3], rc->unreadyKinds[4]);
	printf("REPLAY_GAME capture=%s frames=%d filter_matched=%d/%d variant_matched=%d/%d dispatch_matched=%d/%d grid_matched=%d/%d%s%s\n", name,
	       rc->frames, rc->methodsMatched, rc->compared, rc->variantsMatched, rc->compared, rc->dispatchMatched, rc->dispatchCompared,
	       rc->gridsMatched, rc->frames, unready,
	       rc->forced ? " (GI_FILTER replaced the game's denoiser: GI_FILTER=game compares filter and variant)" : "");
}

// A held camera, replayed as long as wanted. The game jitters the world projection by a Halton (2, 3) offset in m20
// and m21 (ShadeTaa.jitter, ShadePixelGi.unjitteredEqual) over clamp(8/scale², 8, 32) frames, so a capture of a held
// camera repeats with that period: frame f + P has frame f's projection, and captured frame f mod L, L the largest
// multiple of P in the capture, is what the game would have sent at frame f. The one captured transition a loop lacks
// is from frame L - 1 back to 0; frame P has the same jitter as frame 0 and its predecessor that of frame L - 1, so
// the first frame of each later pass carries what frame P carried (RunSpec.across).
typedef struct {
	bool held;
	int period, loop, frames;
	GiPixelParams across, first; // captured frames P and 0
	int previousCompared, previousMatched; // frames f >= 1 whose reprojection equals frame f + P's
	char why[160];
	char differing[400]; // records that differ one period apart, or "none"
} Cycle;
static uint64_t cycleHash(NSData *d, uint64_t h) {
	const uint8_t *p = d.bytes;
	size_t n = d.length, i = 0;
	for (; i + 8 <= n; i += 8) {
		uint64_t v;
		memcpy(&v, p + i, 8);
		h = (h ^ v) * 0x100000001b3ull;
		h ^= h >> 29;
	}
	for (; i < n; i++) h = (h ^ p[i]) * 0x100000001b3ull;
	return (h ^ n) * 0x9e3779b97f4a7c15ull;
}
static bool sameMatrix(simd_float4x4 a, simd_float4x4 b) {
	return !memcmp(&a, &b, sizeof a);
}
// Projections equal but for the jitter in column 2's x and y (m20, m21).
static bool sameUnjittered(simd_float4x4 a, simd_float4x4 b) {
	a.columns[2].x = b.columns[2].x;
	a.columns[2].y = b.columns[2].y;
	return sameMatrix(a, b);
}
static Cycle captureCycle(Capture *c) {
	Cycle cy = {.frames = c->frames};
	const int n = c->frames;
	GiPixelParams *p = calloc(n, sizeof *p);
	GiCaptureFrameInfo *info = calloc(n, sizeof *info);
	// Per frame: tag -> hash of its records (in order), for the records other than INFO and PRMS.
	NSMutableArray<NSDictionary *> *hashes = [NSMutableArray array];
	for (int f = 0; f < n; f++) @autoreleasepool {
		CaptureFile file = captureRead(capturePath(c, [NSString stringWithFormat:@"frame-%04d.bin", f]), GI_CAPTURE_FRAME);
		NSData *i = captureRecord(file, GI_TAG('I', 'N', 'F', 'O')), *q = captureRecord(file, GI_TAG('P', 'R', 'M', 'S'));
		check(i.length == sizeof *info && q.length == sizeof *p, "frame header");
		memcpy(info + f, i.bytes, sizeof *info);
		memcpy(p + f, q.bytes, sizeof *p);
		NSMutableDictionary *h = [NSMutableDictionary dictionary];
		for (NSUInteger k = 0; k < file.tags.count; k++) {
			uint32_t tag = file.tags[k].unsignedIntValue;
			if (tag == GI_TAG('I', 'N', 'F', 'O') || tag == GI_TAG('P', 'R', 'M', 'S')) continue;
			h[@(tag)] = @(cycleHash(file.payloads[k], [h[@(tag)] unsignedLongLongValue] ^ 0xcbf29ce484222325ull));
		}
		[hashes addObject:h];
	}
	// GI_HELD_WITHIN=<blocks>: a camera that moves by at most that much (a standing player's eye settles by a few
	// millimetres now and then) counts as held; the frames still replay as captured, the small steps included.
	const float within = (float)envNumber("GI_HELD_WITHIN", 0);
	for (int f = 1; f < n && !cy.why[0]; f++) {
		bool moved = within > 0 ? p[f].grid.w != p[0].grid.w || simd_reduce_max(simd_abs(p[f].grid.xyz - p[0].grid.xyz)) > within
		                        : memcmp(&p[f].grid, &p[0].grid, sizeof p[0].grid) != 0;
		if (!sameMatrix(p[f].view, p[0].view)) snprintf(cy.why, sizeof cy.why, "the view turned at frame %d", f);
		else if (!sameUnjittered(p[f].projection, p[0].projection)) snprintf(cy.why, sizeof cy.why, "the projection changed at frame %d", f);
		else if (moved) snprintf(cy.why, sizeof cy.why, "the camera moved at frame %d", f);
		// GI_SCENE=hold or follow: random ticks (grass spreading, crops) republish a real scene every few frames; hold
		// keeps the first publication through the replay, follow replays them and jumps back at each wrap.
		else if ((info[f].scene != info[0].scene || info[f].far != info[0].far) && !getenv("GI_SCENE"))
			snprintf(cy.why, sizeof cy.why, "the scene was published again at frame %d", f);
		else if (info[f].renderW != info[0].renderW || info[f].renderH != info[0].renderH || info[f].traceW != info[0].traceW ||
		         info[f].traceH != info[0].traceH || info[f].allocW != info[0].allocW || info[f].allocH != info[0].allocH)
			snprintf(cy.why, sizeof cy.why, "the render or trace size changed at frame %d", f);
	}
	if (!cy.why[0]) {
		for (int period = 1; period <= n / 2 && !cy.period; period++) {
			bool repeats = true;
			for (int f = 0; f + period < n && repeats; f++) repeats = sameMatrix(p[f + period].projection, p[f].projection);
			if (repeats) cy.period = period;
		}
		if (!cy.period) snprintf(cy.why, sizeof cy.why, "no jitter period of at most %d frames (two periods must be captured)", n / 2);
	}
	if (!cy.why[0]) {
		const int P = cy.period;
		cy.held = true;
		cy.loop = n / P * P;
		cy.across = p[P];
		cy.first = p[0];
		for (int f = 1; f + P < n; f++) {
			cy.previousCompared++;
			cy.previousMatched += sameMatrix(p[f + P].prevViewProj, p[f].prevViewProj);
		}
		// Everything else a frame holds should repeat too when nothing moved: report what does not.
		NSMutableDictionary<NSNumber *, NSNumber *> *differ = [NSMutableDictionary dictionary];
		for (int f = 0; f + P < n; f++) {
			NSMutableSet *tags = [NSMutableSet setWithArray:hashes[f].allKeys];
			[tags addObjectsFromArray:hashes[f + P].allKeys];
			for (NSNumber *tag in tags)
				if (![hashes[f][tag] isEqual:hashes[f + P][tag]]) differ[tag] = @(differ[tag].intValue + 1);
			if (f >= 1) {
				GiPixelParams a = p[f], b = p[f + P];
				a.control.z = b.control.z = 0; // the sequence counts on
				if (memcmp(&a, &b, sizeof a)) differ[@(GI_TAG('P', 'R', 'M', 'S'))] = @(differ[@(GI_TAG('P', 'R', 'M', 'S'))].intValue + 1);
			}
		}
		size_t at = 0;
		for (NSNumber *tag in [differ.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
			if (at + 1 >= sizeof cy.differing) break;
			uint32_t t = tag.unsignedIntValue;
			int of = t == GI_TAG('P', 'R', 'M', 'S') ? n - P - 1 : n - P;
			at += snprintf(cy.differing + at, sizeof cy.differing - at, "%s%c%c%c%c %d/%d", at ? ", " : "",
			               t & 255, t >> 8 & 255, t >> 16 & 255, t >> 24, differ[tag].intValue, of);
		}
		if (!at) snprintf(cy.differing, sizeof cy.differing, "none");
	}
	free(p);
	free(info);
	return cy;
}
static void cyclePrint(const char *name, const Cycle *cy) {
	if (!cy->held) {
		printf("CYCLE %s not held: %s\n", name, cy->why);
		return;
	}
	printf("CYCLE %s held: jitter period %d frames, replayed in a loop of %d of %d captured frames; reprojection repeats in %d/%d "
	       "frames; records that differ one period apart: %s\n",
	       name, cy->period, cy->loop, cy->frames, cy->previousMatched, cy->previousCompared, cy->differing);
}

#include "replaymetrics.h"
#include "replaysynthetic.h"

// Runs the sides frame by frame, side 0 first, and hands each pair to the metrics. shared: side 1 traces side 0's
// published scene instead of building its own.
static void replaySides(Replay *r, Capture *c, int sides, const RunSpec *specs, int frames, Metrics *m, RunCheck *checks, bool shared) {
	Side side[2];
	for (int k = 0; k < sides; k++) sideOpen(r, &side[k], k && shared ? &side[0] : NULL, k ? r->sourceB : nil);
	if (sides > 1) side[1].sideB = side[1].takesB = true;
	// GI_YOUNG_TILES_B=<0|1>: side B's mcopt.shade.ptgi.test.youngTiles (compare: the frames must be identical either way)
	if (sides > 1 && getenv("GI_YOUNG_TILES_B")) mc_gipixel_young_tiles(side[1].s, atoi(getenv("GI_YOUNG_TILES_B")));
	// GI_BOUNCE_SCALE_B=<percent>: side B's mcopt.shade.ptgi.test.bounceScale
	if (sides > 1 && getenv("GI_BOUNCE_SCALE_B")) mc_gipixel_bounce_scale(side[1].s, atoi(getenv("GI_BOUNCE_SCALE_B")));
	// GI_LIGHT_CACHE_B=<0, 1 or 3>: side B's light cache (GI_LIGHT_CACHE sets both)
	if (sides > 1 && getenv("GI_LIGHT_CACHE_B")) mc_gipixel_light_cache(side[1].s, atoi(getenv("GI_LIGHT_CACHE_B")), 1);
	for (int f = 0; f < frames; f++) {
		@autoreleasepool {
			FrameResult result[2] = {};
			for (int k = 0; k < sides; k++) result[k] = sideFrame(r, &side[k], c, f, &specs[k], &checks[k]);
			metricsFrame(m, f, result, sides);
			for (int k = 0; k < sides; k++) frameRelease(&result[k]);
		}
	}
	for (int k = 0; k < sides; k++) sideClose(&side[k]);
}

// energychroma (GI_FILTER=game): the MetalFX energy switch must change brightness only. Two sides on one published scene
// with equal seeds, so their raw light is the same bit for bit: side 0 without the switch, side 1 with it. Per block of
// 8x8 trace texels with light (a quarter of a correction tile, so a tile's edge cannot hide), the chromaticity (r, b
// shares of R+G+B) of the corrected image against the uncorrected one: the largest shift over the run, the 99.9th
// percentile, and the same over the blocks within 64 texels of the grid's sides (where a moving view brings in new
// surfaces). Also the per-block gain (corrected over uncorrected luminance) range. GI_CHROMA_MAX (0.01)
// fails the run when any block's shift is above it.
static int energyChromaCompare(const void *a, const void *b) {
	float x = *(const float *)a, y = *(const float *)b;
	return x < y ? -1 : x > y;
}
static int modeEnergyChroma(Replay *r, NSString *dir) {
	check(getenv("GI_FILTER") && !strcmp(getenv("GI_FILTER"), "game"), "energychroma needs GI_FILTER=game (MetalFX)");
	check(!getenv("GI_METALFX_ENERGY"), "energychroma sets the switch per side itself");
	Capture c;
	captureOpen(&c, dir);
	const int frames = frameCount(&c), warm = (int)envNumber("GI_WARMUP", 16), block = 8;
	const double limit = envNumber("GI_CHROMA_MAX", .01);
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	RunSpec spec[2] = {{0, tries, seedOverride(), false}, {0, tries, seedOverride(), false}};
	RunCheck rc[2] = {{0}, {0}};
	Side side[2];
	sideOpen(r, &side[0], NULL, nil);
	sideOpen(r, &side[1], &side[0], nil);
	replayEnergySet = true;
	mc_gipixel_metalfx_energy(side[0].s, 0);
	mc_gipixel_metalfx_energy(side[1].s, 1);
	size_t capacity = 1 << 20, count = 0, edgeCount = 0;
	float *shifts = malloc(capacity * sizeof(float)), *edgeShifts = malloc(capacity * sizeof(float));
	double worst = 0, edgeWorst = 0, gainLow = 1e9, gainHigh = 0, sameRaw = 0, frameCount = 0;
	int worstFrame = -1, worstX = 0, worstY = 0;
	for (int f = 0; f < frames; f++) @autoreleasepool {
		FrameResult result[2];
		for (int k = 0; k < 2; k++) result[k] = sideFrame(r, &side[k], &c, f, &spec[k], &rc[k]);
		if (f == 0 && result[0].method != 2 && result[1].method != 2) {
			// A capture taken with the compute filter keeps it under GI_FILTER=game: there is no MetalFX frame to compare.
			printf("SKIP energychroma %s: captured with the compute filter, not MetalFX\n", dir.lastPathComponent.UTF8String);
			for (int k = 0; k < 2; k++) frameRelease(&result[k]);
			sideClose(&side[1]);
			sideClose(&side[0]);
			free(shifts);
			free(edgeShifts);
			captureClose(&c);
			return 0;
		}
		check(result[0].method == 2 && result[1].method == 2, "both sides run MetalFX");
		sameRaw += [result[0].raw isEqualToData:result[1].raw];
		frameCount++;
		if (f >= warm) {
			const int w = result[0].w, h = result[0].h, bw = (w + block - 1) / block, bh = (h + block - 1) / block;
			const _Float16 *a = result[0].output.bytes, *b = result[1].output.bytes, *raw = result[0].raw.bytes;
			// New surfaces come into view at the grid's sides: the blocks within 64 texels of any side count as the edge.
			for (int by = 0; by < bh; by++)
				for (int bx = 0; bx < bw; bx++) {
					double sa[3] = {0}, sb[3] = {0};
					int lit = 0;
					for (int y = by * block; y < MIN(h, (by + 1) * block); y++)
						for (int x = bx * block; x < MIN(w, (bx + 1) * block); x++) {
							size_t i = (size_t)y * w + x;
							if (raw[4 * i + 3] < .5f) continue;
							for (int ch = 0; ch < 3; ch++) sa[ch] += fmax(0, a[4 * i + ch]), sb[ch] += fmax(0, b[4 * i + ch]);
							lit++;
						}
					double ta = sa[0] + sa[1] + sa[2], tb = sb[0] + sb[1] + sb[2];
					if (lit < block * block / 2 || ta < 1e-4 * lit || tb <= 0) continue;
					double shift = fmax(fabs(sa[0] / ta - sb[0] / tb), fabs(sa[2] / ta - sb[2] / tb));
					double gain = (.2126 * sb[0] + .7152 * sb[1] + .0722 * sb[2]) / fmax(1e-30, .2126 * sa[0] + .7152 * sa[1] + .0722 * sa[2]);
					gainLow = fmin(gainLow, gain), gainHigh = fmax(gainHigh, gain);
					bool edge = bx * block < 64 || (bx + 1) * block > w - 64 || by * block < 64 || (by + 1) * block > h - 64;
					if (count < capacity) shifts[count++] = (float)shift;
					if (edge && edgeCount < capacity) edgeShifts[edgeCount++] = (float)shift;
					if (shift > worst) worst = shift, worstFrame = f, worstX = bx * block, worstY = by * block;
					if (edge) edgeWorst = fmax(edgeWorst, shift);
				}
		}
		for (int k = 0; k < 2; k++) frameRelease(&result[k]);
	}
	sideClose(&side[1]);
	sideClose(&side[0]);
	qsort(shifts, count, sizeof(float), energyChromaCompare);
	qsort(edgeShifts, edgeCount, sizeof(float), energyChromaCompare);
	printf("ENERGY_CHROMA capture=%s frames=%d-%d raw_identical=%.0f/%.0f blocks=%zu shift_max=%.5f (frame %d at %d,%d) p999=%.5f p99=%.5f"
	       " edge_blocks=%zu edge_max=%.5f edge_p999=%.5f gain=%.3f-%.3f\n", dir.lastPathComponent.UTF8String, warm, frames - 1, sameRaw, frameCount,
	       count, worst, worstFrame, worstX, worstY, count ? shifts[(size_t)(count * .999)] : 0, count ? shifts[(size_t)(count * .99)] : 0, edgeCount,
	       edgeWorst, edgeCount ? edgeShifts[(size_t)(edgeCount * .999)] : 0, gainLow, gainHigh);
	free(shifts);
	free(edgeShifts);
	captureClose(&c);
	check(sameRaw == frameCount, "both sides trace the same raw light");
	bool ok = worst <= limit;
	printf("%s the MetalFX energy switch changes chroma by at most %.4f per 8x8 block (bound %.4f)\n", ok ? "PASS" : "FAIL", worst, limit);
	return ok ? 0 : 1;
}
static int modeRun(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	RunSpec spec = {0, tries, seedOverride(), getenv("GI_STRICT") != NULL};
	RunCheck rc = {0};
	int frames = frameCount(&c);
	Metrics m;
	metricsOpen(&m, dir.lastPathComponent, frames, 1);
	replaySides(r, &c, 1, &spec, frames, &m, &rc, false);
	printChecks(dir.lastPathComponent.UTF8String, &rc);
	metricsSingle(&m);
	metricsClose(&m);
	captureClose(&c);
	return 0;
}
// The in-game timing readout (mcgitiming.h) for every replayed frame, each read alone: per frame the GI total, trace,
// distant, denoise, compose and scene builds (GPU time of section and publication jobs since the frame before), then the median and quartiles of each over the frames after GI_WARMUP. GI_FRAMES
// extends a held capture. The images are those of run (the stamps change no work).
static int stageCompare(const void *a, const void *b) {
	float x = *(const float *)a, y = *(const float *)b;
	return x < y ? -1 : x > y;
}
static int doubleCompare(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return (x > y) - (x < y);
}
// Puts the sections of a capture's scene again into a side's store, each with one cell's colour nudged (so the store takes
// it as changed) and the geometry reuse off (so it builds anew), and returns the median GPU time of one section's build,
// taken from the sections holding the most triangles (asbuild's single-section rebuild).
static double asRebuildOne(Side *d, Capture *c, int largest) {
	CaptureFile f = captureRead(capturePath(c, @"scene-000.bin"), GI_CAPTURE_SCENE);
	GiCell *cells = malloc(4096 * sizeof(GiCell));
	enum { MAX = 512 };
	double ms[MAX];
	int n = 0;
	giSectionGeometryReuse = false;
	for (NSUInteger i = 0; i < f.tags.count && n < MAX; i++) {
		if (f.tags[i].unsignedIntValue != GI_TAG('S', 'E', 'C', 'T')) continue;
		const uint8_t *p = f.payloads[i].bytes;
		GiCaptureSection sh;
		memcpy(&sh, p, sizeof sh);
		GiChunk *old = giChunkFind(d->g, sh.x, sh.y, sh.z);
		if (!old || !old->scene || old->modelMaterials || old->builtOpaque + old->builtCutout < (uint32_t)largest) continue; // (models: left out)
		const GiCell *materials = (const GiCell *)(p + sizeof sh);
		const uint16_t *indices = sh.indexed ? (const uint16_t *)(materials + sh.count) : NULL;
		const GiBox *boxes = (const GiBox *)((const uint8_t *)(materials + sh.count) + (indices ? 4096 * sizeof(uint16_t) : 0));
		for (int k = 0; k < 4096; k++) cells[k] = materials[indices ? indices[k] : k];
		cells[0].albedo[0] += 1e-3f;
		check(mc_gi_chunk_put_models(d->g, sh.x, sh.y, sh.z, cells, sh.boxes ? boxes : NULL, sh.boxes, NULL, 0) == 1, "section rebuilt");
		GiChunk *now = giChunkFind(d->g, sh.x, sh.y, sh.z);
		if (!now || !now->job) continue;
		[now->job waitUntilCompleted];
		ms[n++] = (now->job.GPUEndTime - now->job.GPUStartTime) * 1e3;
	}
	giSectionGeometryReuse = true;
	free(cells);
	if (!n) return 0;
	qsort(ms, n, sizeof(double), doubleCompare);
	return ms[n / 2];
}
// asbuild: the section acceleration structures of the capture's first scene, built on a fresh scene store with
// mcopt.shade.ptgi.test.fastIntersection off and on in turn (GI_ASBUILD_ROUNDS rounds, 5, in the order 0 1 1 0 ...). Per
// state, medians over the rounds: the sections' summed GPU build time (the readout's job time less the publication's),
// their summed size, the size compaction would leave (as Metal reports it; nothing is compacted), and one section's
// rebuild as an edit makes it (the sections of at least GI_ASBUILD_LARGEST triangles, 2000). Also the scene as the tracer
// sees it: instances, opaque and cut-out triangles, and the instance structure's size.
static int modeAsBuild(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	const int rounds = (int)envNumber("GI_ASBUILD_ROUNDS", 5), largest = (int)envNumber("GI_ASBUILD_LARGEST", 2000);
	enum { MAX_ROUNDS = 64 };
	double ms[2][MAX_ROUNDS], bytes[2][MAX_ROUNDS], compact[2][MAX_ROUNDS], one[2][MAX_ROUNDS], top[2] = {0};
	long sections[2] = {0}, plants[2] = {0}, opaque[2] = {0}, cutout[2] = {0}, hidden[2] = {0};
	check(rounds > 0 && rounds <= MAX_ROUNDS, "GI_ASBUILD_ROUNDS: 1 to 64");
	for (int k = 0; k < 2 * rounds; k++) @autoreleasepool {
		int state = (k & 1) ^ ((k >> 1) & 1);
		Side side;
		sideOpen(r, &side, NULL, nil);
		check(mc_gi_fast_intersection(side.g, state) || !state, "PreferFastIntersection needs macOS 26");
		mc_gi_timing_enable(1);
		uint64_t jobsBefore = atomic_load(&giTime.jobNanos);
		sidePublish(&side, &c, 0);
		usleep(50000); // (the jobs' completed handlers)
		double total = (atomic_load(&giTime.jobNanos) - jobsBefore) * 1e-6 - side.g->gpuMs, size = 0;
		mc_gi_timing_enable(0);
		long count = 0, refit = 0, opaqueTriangles = 0, cutoutTriangles = 0;
		NSMutableArray *structures = [NSMutableArray array];
		for (GiChunk *chunk = side.g->chunks; chunk; chunk = chunk->next) {
			if (!chunk->scene) continue;
			size += chunk->scene.size;
			refit += chunk->wind != NULL;
			opaqueTriangles += chunk->builtOpaque;
			cutoutTriangles += chunk->builtCutout;
			count++;
			[structures addObject:chunk->scene];
		}
		id<MTLBuffer> sizes = [r->ctx.device newBufferWithLength:MAX(4, 4 * structures.count) options:MTLResourceStorageModeShared];
		id<MTLCommandBuffer> cb = [r->ctx.queue commandBuffer];
		id<MTLAccelerationStructureCommandEncoder> e = [cb accelerationStructureCommandEncoder];
		for (NSUInteger i = 0; i < structures.count; i++)
			[e writeCompactedAccelerationStructureSize:structures[i] toBuffer:sizes offset:4 * i];
		[e endEncoding];
		[cb commit];
		[cb waitUntilCompleted];
		double small = 0;
		for (NSUInteger i = 0; i < structures.count; i++) small += ((const uint32_t *)sizes.contents)[i];
		[sizes release];
		int n = k / 2;
		ms[state][n] = total, bytes[state][n] = size, compact[state][n] = small;
		sections[state] = count, plants[state] = refit, opaque[state] = opaqueTriangles, cutout[state] = cutoutTriangles;
		top[state] = side.g->current.scene.size;
		hidden[state] = (long)side.g->testInsetTriangles;
		if (side.g->testMerge && k == 0)
			printf("AS_MERGE capture=%s opaque faces %llu, unit cube faces %llu; greedy rectangles by shape %llu, by shape and material %llu:"
			       " opaque triangles %llu -> %llu (shape) or %llu (material)\n", dir.lastPathComponent.UTF8String,
			       (unsigned long long)side.g->testFaces, (unsigned long long)side.g->testMergeable, (unsigned long long)side.g->testRectsShape,
			       (unsigned long long)side.g->testRectsMaterial, 2ull * side.g->testFaces,
			       2ull * (side.g->testFaces - side.g->testMergeable + side.g->testRectsShape),
			       2ull * (side.g->testFaces - side.g->testMergeable + side.g->testRectsMaterial));
		one[state][n] = asRebuildOne(&side, &c, largest);
		sideClose(&side);
	}
	for (int state = 0; state < 2; state++) {
		qsort(ms[state], rounds, sizeof(double), doubleCompare);
		qsort(bytes[state], rounds, sizeof(double), doubleCompare);
		qsort(compact[state], rounds, sizeof(double), doubleCompare);
		qsort(one[state], rounds, sizeof(double), doubleCompare);
		printf("AS_BUILD capture=%s fastIntersection=%d inset=%d compact=%d rounds=%d: instances %ld (refitted %ld) triangles opaque %ld cut-out %ld hidden %ld;"
		       " sections' build GPU ms %.3f [%.3f %.3f], %.4f a section; one section of %d+ triangles rebuilt %.4f ms [%.4f %.4f];"
		       " sections MB %.2f, compacted %.2f (%.0f%%); instance structure MB %.3f\n", dir.lastPathComponent.UTF8String, state, (int)envNumber("GI_INSET", 0),
		       (int)envNumber("GI_COMPACT", 0), rounds, sections[state], plants[state], opaque[state], cutout[state], hidden[state], ms[state][rounds / 2], ms[state][0], ms[state][rounds - 1],
		       ms[state][rounds / 2] / MAX(1, sections[state]), largest, one[state][rounds / 2], one[state][0], one[state][rounds - 1],
		       bytes[state][rounds / 2] / 1048576.0, compact[state][rounds / 2] / 1048576.0,
		       100.0 * compact[state][rounds / 2] / MAX(1.0, bytes[state][rounds / 2]), top[state] / 1048576.0);
	}
	return 0;
}
// switchtime: the stage times of several switch states in ONE process, the states taking turns in short blocks of
// frames, so that whatever the GPU's speed is at the moment (its clock follows its load, and a replay leaves it idle
// between frames: a state with more work per frame can be clocked faster in every stage) is shared by all of them.
// GI_SWITCH_STATES="<mask>[:<lenders>] ..." names the states (default "0 1024": off against bounce sample reuse).
// A mask is read as the fixture's noise masks are: its low byte is the GI_TRY byte (1 light memory, 2 many lights,
// 8 bounce memory, 32 filter trial, 128 paired bounce lights), higher bits are control bits as they stand (1024
// bounce sample reuse, 16384 surface light paths); the bits are added to the captured control word, and GI_TRY and
// GI_CONTROL still apply to every state. :<lenders> is bounce sample reuse's lender count for that state; /energy sets the
// MetalFX energy switch and /materials the built-in materials (mc_gipixel_materials) for that state.
// Blocks of GI_SWITCH_BLOCK frames (4), the first of each left out, in the order
// s0 s1 .. sn sn .. s1 s0, GI_SWITCH_ROUNDS times (24), after GI_WARMUP frames; frames past the capture's end repeat
// its last. Prints each state's medians and quartiles per stage and its ratio to the first state's. The compose stage
// does the same work in every state: its ratio says how far the states were timed alike.
static int modeSwitchTime(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	enum { STATES = 8, TOTAL = 0, TRACE, DENOISE, COMPOSE, COLUMNS };
	const char *names[COLUMNS] = {"GI", "trace", "denoise", "compose"};
	long control[STATES];
	int lenders[STATES], energy[STATES], materials[STATES], states = 0;
	char *list = strdup(getenv("GI_SWITCH_STATES") ? getenv("GI_SWITCH_STATES") : "0 1024"), *state = NULL;
	for (char *word = strtok_r(list, " ,", &state); word && states < STATES; word = strtok_r(NULL, " ,", &state)) {
		control[states] = strtol(word, NULL, 0);
		energy[states] = strstr(word, "/energy") != NULL; // the MetalFX energy switch, under GI_FILTER=game
		materials[states] = strstr(word, "/materials") != NULL;
		lenders[states++] = strchr(word, ':') ? atoi(strchr(word, ':') + 1) : -1;
	}
	check(states >= 2, "GI_SWITCH_STATES: two states or more, each <mask>, <mask>:<lenders> or <mask>/energy");
	const int block = (int)envNumber("GI_SWITCH_BLOCK", 4), rounds = (int)envNumber("GI_SWITCH_ROUNDS", 24), warm = (int)envNumber("GI_WARMUP", 32);
	const int perState = rounds * 2 * (block - 1);
	float *v = calloc((size_t)states * COLUMNS * perState, sizeof(float));
	int counts[STATES] = {0};
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	RunSpec spec = {0, tries, seedOverride(), false};
	RunCheck rc = {0};
	Side side;
	sideOpen(r, &side, NULL, nil);
	int f = 0;
	for (int k = -1; k < rounds * 2 * states; k++) {
		// k = -1: the warm-up, in the first state.
		int place = k < 0 ? 0 : k % (2 * states), s = place < states ? place : 2 * states - 1 - place;
		spec.trySet = tries | ((uint32_t)control[s] & 255u) << 24 | ((uint32_t)control[s] & 0x00ffff00u);
		if (lenders[s] >= 0) mc_gipixel_reservoir_limits(side.s, -1, -1, lenders[s]);
		replayEnergySet = true;
		mc_gipixel_metalfx_energy(side.s, energy[s]);
		mc_gipixel_materials(side.s, materials[s]);
		for (int i = 0; i < (k < 0 ? warm : block); i++, f++) @autoreleasepool {
			mc_gi_timing_enable(0);
			mc_gi_timing_enable(1);
			FrameResult result = sideFrame(r, &side, &c, f, &spec, &rc);
			frameRelease(&result);
			float t[GI_TIMING_VALUES] = {0};
			int got = 0;
			for (int wait = 0; wait < 2000 && (got = mc_gi_timing_read(t, GI_TIMING_VALUES)) == 0; wait++) usleep(100);
			if (f == 0) usleep(30000); // the clock calibration needs 20 ms between two samples
			if (k < 0 || i == 0 || got <= 0 || t[GI_TIMING_TOTAL] <= 0 || counts[s] >= perState) continue;
			float row[COLUMNS] = {t[GI_TIMING_TOTAL], t[GI_TIMING_TRACE], t[GI_TIMING_DENOISE], t[GI_TIMING_COMPOSE]};
			for (int col = 0; col < COLUMNS; col++) v[((size_t)s * COLUMNS + col) * perState + counts[s]] = row[col];
			counts[s]++;
		}
	}
	mc_gi_timing_enable(0);
	sideClose(&side);
	double first[COLUMNS] = {0};
	for (int s = 0; s < states; s++) {
		printf("SWITCH_TIME capture=%s mask=%ld%s lenders=%d frames=%d (ms, median [p25 p75], ratio to the first state):", dir.lastPathComponent.UTF8String,
		       control[s], energy[s] ? "/energy" : materials[s] ? "/materials" : "", lenders[s], counts[s]);
		for (int col = 0; col < COLUMNS && counts[s]; col++) {
			float *values = v + ((size_t)s * COLUMNS + col) * perState;
			qsort(values, counts[s], sizeof(float), stageCompare);
			double median = values[counts[s] / 2];
			if (!s) first[col] = median;
			printf(" %s %.3f [%.3f %.3f] x%.3f", names[col], median, values[counts[s] / 4], values[3 * counts[s] / 4], first[col] > 0 ? median / first[col] : 0);
		}
		printf("\n");
	}
	free(v);
	free(list);
	return 0;
}
// shadertime: the stage times of two sides taking turns frame by frame in ONE process (each with its own scene, the order
// AB, BA alternating), side A on the shaders given, side B on GI_SHADERS_B (default A's), and B's control word with
// GI_CONTROL_B's bits added and GI_CLEAR_B's removed, so a shader change or a control bit can be timed against its base
// on a real capture. GI_YOUNG_PATHS_B sets B's young paths. Prints each side's medians and quartiles per stage after
// GI_WARMUP (32) and B over A.
// GI_B_ENV="NAME=value,NAME=value": environment set for side B's frames only (GI_BOUNCES, GI_SPP, GI_HIGHLIGHTS and
// the other settings sideFrame reads each frame), put back after each.
static void shaderTimeEnv(int side) {
	static char saved[16][2][128];
	static int count = -1;
	const char *list = getenv("GI_B_ENV");
	if (!list || side == 0) return;
	if (side == 1) {
		char copy[1024];
		snprintf(copy, sizeof copy, "%s", list);
		count = 0;
		char *state = NULL;
		for (char *word = strtok_r(copy, ",", &state); word && count < 16; word = strtok_r(NULL, ",", &state)) {
			char *eq = strchr(word, '=');
			if (!eq) continue;
			*eq = 0;
			snprintf(saved[count][0], 128, "%s", word);
			const char *before = getenv(word);
			snprintf(saved[count][1], 128, "%s", before ? before : "\x01");
			if (eq[1]) setenv(word, eq + 1, 1);
			else unsetenv(word);
			count++;
		}
	} else if (count >= 0) {
		for (int i = 0; i < count; i++) {
			if (!strcmp(saved[i][1], "\x01")) unsetenv(saved[i][0]);
			else setenv(saved[i][0], saved[i][1], 1);
		}
		count = -1;
	}
}
// The two sides of shadertime, each with its own scene, B with its own switches.
static void shaderTimeOpen(Replay *r, Side sides[2]) {
	sideOpen(r, &sides[0], NULL, nil);
	sideOpen(r, &sides[1], NULL, r->sourceB);
	sides[1].takesB = true;
	if (getenv("GI_YOUNG_PATHS_B")) mc_gipixel_young_paths(sides[1].s, atoi(getenv("GI_YOUNG_PATHS_B")));
	if (getenv("GI_YOUNG_BUDGET_B")) mc_gipixel_young_budget(sides[1].s, (float)atof(getenv("GI_YOUNG_BUDGET_B")) / 100);
	if (getenv("GI_BOUNCE_LENDERS_B")) mc_gipixel_reservoir_limits(sides[1].s, -1, -1, atoi(getenv("GI_BOUNCE_LENDERS_B")));
	if (getenv("GI_YOUNG_CLAMP_B")) mc_gipixel_young_clamp(sides[1].s, (float)atof(getenv("GI_YOUNG_CLAMP_B")));
	if (getenv("GI_YOUNG_TILES_B")) mc_gipixel_young_tiles(sides[1].s, atoi(getenv("GI_YOUNG_TILES_B")));
	if (getenv("GI_REFLECT_ACTORS_B")) mc_gipixel_reflection_actors(sides[1].s, atoi(getenv("GI_REFLECT_ACTORS_B")));
	if (getenv("GI_LIGHT_CACHE_B")) mc_gipixel_light_cache(sides[1].s, atoi(getenv("GI_LIGHT_CACHE_B")), 1);
	if (getenv("GI_BOUNCE_SCALE_B")) mc_gipixel_bounce_scale(sides[1].s, atoi(getenv("GI_BOUNCE_SCALE_B")));
	if (getenv("GI_FAST_INTERSECTION_B")) mc_gi_fast_intersection(sides[1].g, atoi(getenv("GI_FAST_INTERSECTION_B")));
	if (getenv("GI_INSET_B")) sides[1].g->testInset = atoi(getenv("GI_INSET_B"));
	if (getenv("GI_COMPACT_B")) sides[1].g->testCompact = atoi(getenv("GI_COMPACT_B")) > 0;
}
// GI_LIGHT_CACHE_STATS=1: shadertime's counting run, after its timing run. The light cache's counters are atomics in the
// path kernel, which cost time, so the timing run has them off; this run repeats the frames on fresh sides with each side
// counting into its own buffer (bound before each of its frames), the counts reset after GI_WARMUP, and then reads what
// each side's cache holds, a bounce part counted as settled from the threshold that side's cache ran with
// (GI_LIGHT_CACHE_TUNE's samples, or GI_CACHE_BOUNCE_CONFIDENT). A side whose cache was off must count nothing.
static void shaderTimeCount(Replay *r, Capture *c, NSString *dir, const RunSpec specs[2], int frames, int warm) {
	Side sides[2];
	RunCheck rc[2] = {{0}};
	shaderTimeOpen(r, sides);
	id<MTLBuffer> stats[2];
	for (int s = 0; s < 2; s++) {
		stats[s] = [sides[s].s->device newBufferWithLength:16 options:MTLResourceStorageModeShared];
		memset(stats[s].contents, 0, 16);
	}
	bool cacheRan[2] = {false, false};
	for (int f = 0; f < frames; f++) @autoreleasepool {
		if (f == warm)
			for (int s = 0; s < 2; s++) memset(stats[s].contents, 0, 16); // (every earlier frame has finished: sideFrame waits)
		for (int k = 0; k < 2; k++) {
			int s = (f & 1) ? 1 - k : k;
			mc_gipixel_light_cache_stats(stats[s]);
			shaderTimeEnv(s);
			FrameResult result = sideFrame(r, &sides[s], c, f, &specs[s], &rc[s]);
			shaderTimeEnv(-1);
			frameRelease(&result);
			if (f >= warm) cacheRan[s] |= sides[s].s->cache && sides[s].s->cache->live;
		}
	}
	mc_gipixel_light_cache_stats(nil);
	for (int s = 0; s < 2; s++) {
		const uint32_t *st = stats[s].contents;
		GiLightCache *k = sides[s].s->cache;
		long live = 0, settled = 0, bounce = 0, slots = 0;
		float confident = k ? k->args.bounceConfident : GI_CACHE_BOUNCE_CONFIDENT;
		if (k && k->keys) {
			id<MTLDevice> device = sides[s].s->device;
			id<MTLCommandQueue> queue = [device newCommandQueue];
			id<MTLBuffer> keys = [device newBufferWithLength:k->keys.length options:MTLResourceStorageModeShared];
			id<MTLBuffer> nodes = [device newBufferWithLength:k->nodes.length options:MTLResourceStorageModeShared];
			id<MTLCommandBuffer> cb = [queue commandBuffer];
			id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
			[blit copyFromBuffer:k->keys sourceOffset:0 toBuffer:keys destinationOffset:0 size:k->keys.length];
			[blit copyFromBuffer:k->nodes sourceOffset:0 toBuffer:nodes destinationOffset:0 size:k->nodes.length];
			[blit endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			const uint32_t *key = keys.contents;
			const float *node = nodes.contents;
			slots = (long)k->buckets * 8;
			for (long i = 0; i < slots; i++) {
				if (!key[i]) continue;
				live++;
				if (node[16 * i + 13] > 0) bounce++;
				if (node[16 * i + 13] >= confident) settled++;
			}
			[keys release];
			[nodes release];
			[queue release];
		}
		double all = fmax((double)st[0] + st[1] + st[2], 1);
		printf("LIGHT_CACHE_STATS capture=%s side=%c counting run, frames %d to %d (its own counters): %ld of %ld slots live, %ld with a bounce "
		       "part, %ld of them settled (>= %g samples); first-bounce vertices that could read: %.1f%% read, %.1f%% traced on (node young or "
		       "missing), %.1f%% refreshed (%u %u %u)\n", dir.lastPathComponent.UTF8String, 'A' + s, warm, frames - 1, live, slots, bounce, settled,
		       confident, 100.0 * st[0] / all, 100.0 * st[1] / all, 100.0 * st[2] / all, st[0], st[1], st[2]);
		check(cacheRan[s] || (st[0] == 0 && st[1] == 0 && st[2] == 0), "a side whose light cache was off counts no first-bounce vertex");
		[stats[s] release];
	}
	sideClose(&sides[1]);
	sideClose(&sides[0]);
}
static int modeShaderTime(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	enum { TOTAL, TRACE, DENOISE, COMPOSE, REFLECT, GLASS, REFIT, CACHE, UNTIMED, OTHER, TRANSLUCENT, WAIT, GAPS, OVERLAP, GUIDES, COLUMNS };
	const char *names[COLUMNS] = {"GI", "trace", "denoise", "compose", "reflect", "glass", "refit", "cache", "untimed", "other", "translucent",
	                              "wait", "gaps", "overlap", "guides"};
	const int frames = frameCount(&c), warm = (int)envNumber("GI_WARMUP", 32);
	float *v = calloc((size_t)2 * COLUMNS * frames, sizeof(float));
	int counts[2] = {0};
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	uint32_t setB = getenv("GI_CONTROL_B") ? (uint32_t)strtoul(getenv("GI_CONTROL_B"), NULL, 0) : 0;
	uint32_t clearB = getenv("GI_CLEAR_B") ? (uint32_t)strtoul(getenv("GI_CLEAR_B"), NULL, 0) : 0;
	RunSpec specs[2] = {{0, tries, seedOverride(), false}, {clearB, (tries | setB) & ~clearB, seedOverride(), false}};
	RunCheck rc[2] = {{0}};
	Side sides[2];
	shaderTimeOpen(r, sides);
	// The timing run: the light cache's counters (atomics in the path kernel) are off.
	mc_gipixel_light_cache_stats(nil);
	for (int f = 0; f < frames; f++) @autoreleasepool {
		for (int k = 0; k < 2; k++) {
			int s = (f & 1) ? 1 - k : k;
			mc_gi_timing_enable(0);
			mc_gi_timing_enable(1);
			shaderTimeEnv(s);
			FrameResult result = sideFrame(r, &sides[s], &c, f, &specs[s], &rc[s]);
			shaderTimeEnv(-1);
			frameRelease(&result);
			float t[GI_TIMING_VALUES] = {0};
			int got = 0;
			for (int wait = 0; wait < 2000 && (got = mc_gi_timing_read(t, GI_TIMING_VALUES)) == 0; wait++) usleep(100);
			if (f == 0) usleep(30000); // the clock calibration needs 20 ms between two samples
			if (got <= 0 || f < warm || t[GI_TIMING_TOTAL] <= 0) continue;
			float named = t[GI_TIMING_TRACE] + t[GI_TIMING_DISTANT] + t[GI_TIMING_DENOISE] + t[GI_TIMING_COMPOSE] + t[GI_TIMING_REFIT] +
			              t[GI_TIMING_REFLECT] + t[GI_TIMING_SHAFTS] + t[GI_TIMING_GLASS] + t[GI_TIMING_GLASS_BLEND] + t[GI_TIMING_REFRACT] +
			              t[GI_TIMING_TRANSLUCENT] + t[GI_TIMING_CACHE] + t[GI_TIMING_OTHER];
			float row[COLUMNS] = {t[GI_TIMING_TOTAL], t[GI_TIMING_TRACE], t[GI_TIMING_DENOISE], t[GI_TIMING_COMPOSE], t[GI_TIMING_REFLECT],
			                      t[GI_TIMING_GLASS] + t[GI_TIMING_GLASS_BLEND], t[GI_TIMING_REFIT], t[GI_TIMING_CACHE], t[GI_TIMING_TOTAL] - named,
			                      t[GI_TIMING_OTHER], t[GI_TIMING_TRANSLUCENT], t[GI_TIMING_WAIT], t[GI_TIMING_GAPS], t[GI_TIMING_OVERLAP],
			                      t[GI_TIMING_GUIDES]};
			for (int col = 0; col < COLUMNS; col++) v[((size_t)s * COLUMNS + col) * frames + counts[s]] = row[col];
			counts[s]++;
		}
	}
	mc_gi_timing_enable(0);
	double first[COLUMNS] = {0};
	for (int s = 0; s < 2; s++) {
		printf("SHADER_TIME capture=%s side=%c frames=%d (ms, median [p25 p75], B over A):", dir.lastPathComponent.UTF8String, 'A' + s, counts[s]);
		for (int col = 0; col < COLUMNS && counts[s]; col++) {
			float *values = v + ((size_t)s * COLUMNS + col) * frames;
			qsort(values, counts[s], sizeof(float), stageCompare);
			double median = values[counts[s] / 2];
			if (!s) first[col] = median;
			printf(" %s %.3f [%.3f %.3f]", names[col], median, values[counts[s] / 4], values[3 * counts[s] / 4]);
			if (s) printf(" x%.3f", first[col] > 0 ? median / first[col] : 0);
		}
		printf("\n");
	}
	sideClose(&sides[1]);
	sideClose(&sides[0]);
	// GI_LIGHT_CACHE_STATS=1: a counting run of the same frames after it (shaderTimeCount).
	if (getenv("GI_LIGHT_CACHE_STATS")) shaderTimeCount(r, &c, dir, specs, frames, warm);
	free(v);
	captureClose(&c);
	return 0;
}
// cacheerror: the light cache's bounce part (mcopt.shade.ptgi.test.lightCache.bounce) on a real scene, the captured last
// frame held: a converged two-bounce reference of the traced image with the cache off (GI_CACHE_REFERENCE frames, default
// 1024), then today's path and the cache's (warmed for 300 frames first), 64 frames each from a history reset: the error of
// the 64-frame mean against the reference (rms over its mean, and the aggregate), a single frame's noise, and the filtered
// frame's change from frame to frame (frames 16 on). Raw texels and composed pixels in luminance.
static double cacheLuminance(const _Float16 *v) { return .2126 * v[0] + .7152 * v[1] + .0722 * v[2]; }
static int modeCacheError(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	RunSpec spec = {0, tries, 1000000, false};
	spec.hold = c.frames;
	RunCheck rc = {0};
	Side side;
	sideOpen(r, &side, NULL, nil);
	side.ownCache = true; // (it turns the light cache on and off itself)
	int frames = (int)envNumber("GI_CACHE_REFERENCE", 1024), f = 0;
	double *ref = NULL;
	int texels = 0;
	for (int i = 0; i < frames; i++) @autoreleasepool {
		spec.resetNow = i == 0;
		FrameResult result = sideFrame(r, &side, &c, f++, &spec, &rc);
		texels = result.w * result.h;
		if (!ref) ref = calloc(texels, sizeof(double));
		const _Float16 *v = result.raw.bytes;
		for (int k = 0; k < texels; k++) ref[k] += v[4 * k + 3] > 0 ? cacheLuminance(v + 4 * k) : 0;
		frameRelease(&result);
	}
	double refSum = 0;
	for (int k = 0; k < texels; k++) refSum += ref[k] /= frames;
	double refMean = refSum / texels;
	double stats[2][5];
	id<MTLBuffer> counts = [side.s->device newBufferWithLength:16 options:MTLResourceStorageModeShared];
	memset(counts.contents, 0, 16);
	mc_gipixel_light_cache_stats(counts);
	for (int on = 0; on < 2; on++) {
		mc_gipixel_light_cache(side.s, on ? 3 : 0, 1);
		for (int i = 0; on && i < 300; i++) @autoreleasepool {
			spec.resetNow = i == 0;
			FrameResult result = sideFrame(r, &side, &c, f++, &spec, &rc);
			frameRelease(&result);
		}
		double *mean = calloc(texels, sizeof(double)), noise2 = 0, change2 = 0, composedSum = 0;
		long changes = 0;
		NSData *before = nil;
		for (int i = 0; i < 64; i++) @autoreleasepool {
			spec.resetNow = i == 0;
			FrameResult result = sideFrame(r, &side, &c, f++, &spec, &rc);
			const _Float16 *v = result.raw.bytes;
			for (int k = 0; k < texels; k++) {
				double l = v[4 * k + 3] > 0 ? cacheLuminance(v + 4 * k) : 0;
				mean[k] += l;
				noise2 += (l - ref[k]) * (l - ref[k]);
			}
			if (before && i >= 16 && result.colorBytes == 8) {
				const _Float16 *a = before.bytes, *b = result.color.bytes;
				for (int k = 0; k < result.colorW * result.colorH; k++) {
					double x = cacheLuminance(a + 4 * k), y = cacheLuminance(b + 4 * k);
					change2 += (y - x) * (y - x);
					composedSum += y;
					changes++;
				}
			}
			[before release];
			before = [result.color retain];
			frameRelease(&result);
		}
		[before release];
		double bias2 = 0, sum = 0;
		for (int k = 0; k < texels; k++) {
			double m = mean[k] / 64;
			bias2 += (m - ref[k]) * (m - ref[k]);
			sum += m;
		}
		// the same over 8x8 blocks of texels (their means): the error's pattern with most of the texels' own noise gone
		double block2 = 0, blockRef = 0;
		int blocks = 0, w = side.s->w, h = side.s->h;
		for (int by = 0; by + 8 <= h; by += 8)
			for (int bx = 0; bx + 8 <= w; bx += 8) {
				double a = 0, b = 0;
				for (int y = by; y < by + 8; y++)
					for (int x = bx; x < bx + 8; x++) a += mean[y * w + x] / 64, b += ref[y * w + x];
				block2 += (a - b) * (a - b) / 4096;
				blockRef += b / 64;
				blocks++;
			}
		stats[on][4] = blocks ? sqrt(block2 / blocks) / (blockRef / blocks) : 0;
		free(mean);
		stats[on][0] = sqrt(bias2 / texels) / refMean;
		stats[on][1] = sum / refSum - 1;
		stats[on][2] = sqrt(noise2 / (64.0 * texels)) / refMean;
		stats[on][3] = changes ? sqrt(change2 / changes) / (composedSum / changes) : 0;
	}
	mc_gipixel_light_cache(side.s, 0, 1);
	const uint32_t *n = counts.contents;
	double eligible = fmax((double)n[0] + n[1] + n[2], 1);
	printf("CACHE_ERROR first-bounce vertices that could read: %.1f%% read, %.1f%% traced on, %.1f%% refreshed\n", 100.0 * n[0] / eligible,
	       100.0 * n[1] / eligible, 100.0 * n[2] / eligible);
	mc_gipixel_light_cache_stats(nil);
	[counts release];
	printf("CACHE_ERROR capture=%s: against the %d-frame reference, today's path and the cache's bounce part: error of the 64-frame "
	       "mean rms %.4f and %.4f (aggregate %+.2f%% and %+.2f%%); noise of a frame rms %.4f and %.4f; the filtered frame's change "
	       "held %.4f and %.4f; error over 8x8 blocks rms %.4f and %.4f\n", dir.lastPathComponent.UTF8String, frames, stats[0][0], stats[1][0],
	       100 * stats[0][1], 100 * stats[1][1], stats[0][2], stats[1][2], stats[0][3], stats[1][3], stats[0][4], stats[1][4]);
	free(ref);
	sideClose(&side);
	captureClose(&c);
	return 0;
}
// cachesettle: is the light cache's bounce part (GI_LIGHT_CACHE_STATE, default 3) as bright as the path it stands in
// for, once settled and while it fills? The captured last frame held: a converged reference with the cache off
// (GI_CACHE_REFERENCE frames, 1024) and one at a single bounce (GI_SETTLE_ONE, 256) that splits the texels by the share
// of their light that comes past the first bounce, the part the cache can change (deep: GI_SETTLE_DEEP, 0.3, or more).
// Then GI_SETTLE_RUNS (4) pairs of runs of GI_SETTLE_FRAMES (600) frames from a history reset, the cache off and then on
// from an empty table (as after path tracing is switched back on in the game: the tracer and its table are made anew),
// on equal sequences. Prints the settled ratio on/off and each side against the reference (frames GI_SETTLE_FROM, 300,
// on), raw and filtered, with standard errors from 30-frame batches, then the ratio's course from the reset in windows of
// 8 frames and the first frame from which every window stays within 1% of the settled ratio (time to settle).
enum { SETTLE_ALL, SETTLE_DEEP, SETTLE_SHALLOW, SETTLE_CLASSES };
static int modeCacheSettle(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	RunSpec spec = {0, tries, 1000000, false};
	spec.hold = c.frames;
	RunCheck rc = {0};
	Side side;
	sideOpen(r, &side, NULL, nil);
	side.ownCache = true; // (it turns the light cache on and off itself)
	int state = (int)envNumber("GI_LIGHT_CACHE_STATE", 3);
	mc_gipixel_light_cache(side.s, 0, 1);
	int refFrames = (int)envNumber("GI_CACHE_REFERENCE", 1024), oneFrames = (int)envNumber("GI_SETTLE_ONE", 256), f = 0, texels = 0;
	double *ref = NULL, *one = NULL, *half = NULL; // (half: the reference's first half, which alone sorts the texels)
	char *bounces = getenv("GI_BOUNCES") ? strdup(getenv("GI_BOUNCES")) : NULL;
	for (int pass = 0; pass < 2; pass++) {
		int frames = pass ? oneFrames : refFrames;
		if (pass) setenv("GI_BOUNCES", "1", 1);
		for (int i = 0; i < frames; i++) @autoreleasepool {
			spec.resetNow = i == 0;
			FrameResult result = sideFrame(r, &side, &c, f++, &spec, &rc);
			texels = result.w * result.h;
			if (!ref) ref = calloc(texels, sizeof(double)), one = calloc(texels, sizeof(double)), half = calloc(texels, sizeof(double));
			const _Float16 *v = result.raw.bytes;
			double *to = pass ? one : i < frames / 2 ? half : ref;
			for (int k = 0; k < texels; k++) to[k] += v[4 * k + 3] > 0 ? cacheLuminance(v + 4 * k) / (pass ? frames : frames - frames / 2) : 0;
			frameRelease(&result);
		}
	}
	if (bounces) setenv("GI_BOUNCES", bounces, 1);
	else unsetenv("GI_BOUNCES");
	free(bounces);
	double deepShare = envNumber("GI_SETTLE_DEEP", .3);
	uint8_t *cls = calloc(texels, 1);
	double refSum[SETTLE_CLASSES] = {0}, count[SETTLE_CLASSES] = {0};
	for (int k = 0; k < texels; k++) {
		if (ref[k] <= 0) {
			cls[k] = 255;
			continue;
		}
		cls[k] = half[k] > 0 && 1 - one[k] / half[k] >= deepShare ? SETTLE_DEEP : SETTLE_SHALLOW;
		refSum[SETTLE_ALL] += ref[k], count[SETTLE_ALL]++;
		refSum[cls[k]] += ref[k], count[cls[k]]++;
	}
	const char *names[SETTLE_CLASSES] = {"all", "deep", "shallow"}, *quantities[3] = {"raw", "filtered", "composed"};
	printf("CACHE_SETTLE capture=%s texels=%d: deep (>= %.0f%% of the reference past the first bounce) %.1f%% of texels, %.1f%% of the light\n",
	       dir.lastPathComponent.UTF8String, texels, 100 * deepShare, 100 * count[SETTLE_DEEP] / fmax(count[SETTLE_ALL], 1),
	       100 * refSum[SETTLE_DEEP] / fmax(refSum[SETTLE_ALL], 1e-30));
	int runs = (int)envNumber("GI_SETTLE_RUNS", 4), frames = (int)envNumber("GI_SETTLE_FRAMES", 600);
	int from = (int)envNumber("GI_SETTLE_FROM", frames / 2);
	// sums[((run * 2 + on) * frames + i) * SETTLE_CLASSES * 3 + class * 2 + filtered]
	double *sums = calloc((size_t)runs * 2 * frames * SETTLE_CLASSES * 3, sizeof(double));
#define SETTLE_AT(run, on, i, k, filtered) sums[((size_t)((run) * 2 + (on)) * frames + (i)) * SETTLE_CLASSES * 3 + (k) * 3 + (filtered)]
	// The game's look: the composed frame GI_SETTLE_SHOT frames after the reset (185: 5 s at 37 frames a second), run 0 off
	// and on and run 1 off (another sequence: the noise floor), as rms per pixel over the mean.
	int shot = (int)envNumber("GI_SETTLE_SHOT", 185);
	NSData *shots[3] = {nil, nil, nil};
	id<MTLBuffer> stats = [side.s->device newBufferWithLength:16 options:MTLResourceStorageModeShared];
	memset(stats.contents, 0, 16);
	mc_gipixel_light_cache_stats(stats);
	for (int run = 0; run < runs; run++)
		for (int on = 0; on < 2; on++) {
			// (a frame with the cache off frees its table, so each run with it starts from an empty one)
			mc_gipixel_light_cache(side.s, 0, 1);
			spec.seed = 9000000;
			@autoreleasepool {
				FrameResult result = sideFrame(r, &side, &c, run * 2 + on, &spec, &rc);
				frameRelease(&result);
			}
			mc_gipixel_light_cache(side.s, on ? state : 0, 1);
			spec.seed = 2000000 + (long long)run * 100000;
			for (int i = 0; i < frames; i++) @autoreleasepool {
				spec.resetNow = i == 0;
				FrameResult result = sideFrame(r, &side, &c, i, &spec, &rc);
				const _Float16 *v = result.raw.bytes, *o = result.output.bytes;
				for (int k = 0; k < texels; k++) {
					if (cls[k] == 255) continue;
					double raw = v[4 * k + 3] > 0 ? cacheLuminance(v + 4 * k) : 0, filtered = cacheLuminance(o + 4 * k);
					SETTLE_AT(run, on, i, SETTLE_ALL, 0) += raw;
					SETTLE_AT(run, on, i, SETTLE_ALL, 1) += filtered;
					SETTLE_AT(run, on, i, cls[k], 0) += raw;
					SETTLE_AT(run, on, i, cls[k], 1) += filtered;
				}
				if (i == shot && run < 2 && !(run == 1 && on) && result.colorBytes == 8) shots[run == 1 ? 2 : on] = [result.color retain];
				// (the composed frame, whole: the mirrors and rough reflections that read the cache's first stage are in it)
				if (result.colorBytes == 8) {
					const _Float16 *col = result.color.bytes;
					for (int k = 0; k < result.colorW * result.colorH; k++) SETTLE_AT(run, on, i, SETTLE_ALL, 2) += cacheLuminance(col + 4 * k);
				}
				frameRelease(&result);
			}
		}
	mc_gipixel_light_cache(side.s, 0, 1);
	const uint32_t *n = stats.contents;
	double eligible = fmax((double)n[0] + n[1] + n[2], 1);
	printf("CACHE_SETTLE first-bounce vertices that could read: %.1f%% read, %.1f%% traced on, %.1f%% refreshed\n", 100.0 * n[0] / eligible,
	       100.0 * n[1] / eligible, 100.0 * n[2] / eligible);
	mc_gipixel_light_cache_stats(nil);
	[stats release];
	if (shots[0] && shots[1] && shots[2]) {
		const _Float16 *a = shots[0].bytes, *b = shots[1].bytes, *o = shots[2].bytes;
		size_t pixels = shots[0].length / 8;
		double mean = 0, on2 = 0, other2 = 0;
		for (size_t k = 0; k < pixels; k++) {
			double x = cacheLuminance(a + 4 * k), y = cacheLuminance(b + 4 * k), z = cacheLuminance(o + 4 * k);
			mean += x / pixels;
			on2 += (y - x) * (y - x) / pixels;
			other2 += (z - x) * (z - x) / pixels;
		}
		printf("CACHE_SETTLE shot frame %d composed, rms per pixel over the mean against run 0 off: run 0 on %.4f, run 1 off (another sequence) %.4f\n",
		       shot, sqrt(on2) / fmax(mean, 1e-30), sqrt(other2) / fmax(mean, 1e-30));
	}
	for (int k = 0; k < 3; k++) [shots[k] release];
	// The settled ratios with standard errors from batches of 30 frames (the delta method on the batch sums).
	for (int k = 0; k < SETTLE_CLASSES; k++)
		for (int filtered = 0; filtered < 3; filtered++) {
			if (filtered == 2 && k != SETTLE_ALL) continue;
			enum { BATCH = 30 };
			double on = 0, off = 0, b[2][1024];
			int batches = 0;
			for (int run = 0; run < runs; run++)
				for (int i0 = from; i0 + BATCH <= frames && batches < 1024; i0 += BATCH, batches++) {
					b[0][batches] = b[1][batches] = 0;
					for (int i = i0; i < i0 + BATCH; i++) b[0][batches] += SETTLE_AT(run, 0, i, k, filtered), b[1][batches] += SETTLE_AT(run, 1, i, k, filtered);
					off += b[0][batches], on += b[1][batches];
				}
			double ratio = on / fmax(off, 1e-30), meanOff = off / fmax(batches, 1), d2 = 0, e2[2] = {0}, refBatch = refSum[k] * BATCH;
			for (int j = 0; j < batches; j++) {
				double d = b[1][j] - ratio * b[0][j];
				d2 += d * d;
				for (int s = 0; s < 2; s++) e2[s] += (b[s][j] - off / batches * (s ? ratio : 1)) * (b[s][j] - off / batches * (s ? ratio : 1));
			}
			double se = batches > 1 ? sqrt(d2 / (batches - 1) / batches) / fmax(meanOff, 1e-30) : 0;
			double seRef[2];
			for (int s = 0; s < 2; s++) seRef[s] = batches > 1 ? sqrt(e2[s] / (batches - 1) / batches) / fmax(refBatch, 1e-30) : 0;
			printf("CACHE_SETTLE settled %-7s %-8s frames %d-%d x%d runs: on/off %.4f +- %.4f (z %+.2f); off/reference %.4f +- %.4f; on/reference %.4f +- %.4f\n",
			       names[k], quantities[filtered], from, frames - 1, runs, ratio, se, se > 0 ? (ratio - 1) / se : 0, off / batches / refBatch,
			       seRef[0], on / batches / refBatch, seRef[1]);
			// Each run alone: the cache's error lasts its window (128 frames), so batches within a run are not independent and
			// the spread of the runs' own ratios is the honest measure (standard error over runs, a t with runs - 1 degrees).
			double runRatio[64], sum = 0, sum2 = 0;
			int used = 0;
			printf("CACHE_SETTLE runs    %-7s %-8s on/off by run:", names[k], quantities[filtered]);
			for (int run = 0; run < runs && run < 64; run++) {
				double a = 0, c0 = 0;
				for (int i = from; i < frames; i++) a += SETTLE_AT(run, 1, i, k, filtered), c0 += SETTLE_AT(run, 0, i, k, filtered);
				runRatio[used] = a / fmax(c0, 1e-30);
				sum += runRatio[used], sum2 += runRatio[used] * runRatio[used];
				printf(" %.4f", runRatio[used++]);
			}
			double mean = used ? sum / used : 0, sd = used > 1 ? sqrt(fmax(sum2 - used * mean * mean, 0) / (used - 1)) : 0;
			printf("; mean %.4f, standard error over runs %.4f\n", mean, used > 1 ? sd / sqrt(used) : 0);
		}
	// The course from the reset: windows of 8 frames, all runs together.
	for (int k = 0; k < SETTLE_CLASSES; k++)
		for (int filtered = 0; filtered < 3; filtered++) {
			if (filtered == 2 && k != SETTLE_ALL) continue;
			enum { WINDOW = 8 };
			double settledOn = 0, settledOff = 0;
			for (int run = 0; run < runs; run++)
				for (int i = from; i < frames; i++) settledOn += SETTLE_AT(run, 1, i, k, filtered), settledOff += SETTLE_AT(run, 0, i, k, filtered);
			double settled = settledOn / fmax(settledOff, 1e-30);
			int windows = frames / WINDOW, settleAt = 0;
			double lowest = INFINITY, highest = 0;
			printf("CACHE_SETTLE course %-7s %-8s on/off by 8 frames:", names[k], quantities[filtered]);
			for (int w = 0; w < windows; w++) {
				double a = 0, b = 0;
				for (int run = 0; run < runs; run++)
					for (int i = w * WINDOW; i < (w + 1) * WINDOW; i++) a += SETTLE_AT(run, 1, i, k, filtered), b += SETTLE_AT(run, 0, i, k, filtered);
				double ratio = a / fmax(b, 1e-30);
				if (fabs(ratio - settled) > .01) settleAt = (w + 1) * WINDOW;
				if (w * WINDOW < from) lowest = fmin(lowest, ratio), highest = fmax(highest, ratio);
				if (w < 16 || w % 4 == 0) printf(" %d:%.3f", w * WINDOW, ratio);
			}
			printf("\nCACHE_SETTLE time %-7s %-8s settled %.4f, every window within 1%% of it from frame %d; before frame %d the window ratio ran %.3f to %.3f\n",
			       names[k], quantities[filtered], settled, settleAt, from, lowest, highest);
		}
#undef SETTLE_AT
	free(sums);
	free(cls);
	free(ref);
	free(one);
	free(half);
	sideClose(&side);
	captureClose(&c);
	return 0;
}
static int modeStages(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	RunSpec spec = {0, tries, seedOverride(), false};
	RunCheck rc = {0};
	const int frames = frameCount(&c), warm = (int)envNumber("GI_WARMUP", 16);
	enum { TOTAL, TRACE, DISTANT, DENOISE, COMPOSE, BUILDS, REFLECT, SHAFTS, COLUMNS };
	const char *names[COLUMNS] = {"GI", "trace", "distant", "denoise", "compose", "builds", "reflect", "shafts"};
	float *v = calloc((size_t)frames * COLUMNS, sizeof(float));
	int n = 0, maxStamps = 0;
	Side side;
	sideOpen(r, &side, NULL, nil);
	mc_gi_timing_enable(1);
	for (int f = 0; f < frames; f++) @autoreleasepool {
		// (off and on again: each frame's times replace the smoothed ones, so each frame is read alone)
		mc_gi_timing_enable(0);
		mc_gi_timing_enable(1);
		FrameResult result = sideFrame(r, &side, &c, f, &spec, &rc);
		frameRelease(&result);
		// (the stamps this frame's slot took: the most a frame of this capture and these switches asks for)
		maxStamps = MAX(maxStamps, giTime.ring[(giTime.next + GI_TIME_RING - 1) % GI_TIME_RING].pairs);
		float t[GI_TIMING_VALUES] = {0};
		int got = 0;
		for (int tries = 0; tries < 2000 && (got = mc_gi_timing_read(t, GI_TIMING_VALUES)) == 0; tries++) usleep(100);
		if (f == 0) usleep(30000); // the clock calibration needs 20 ms between two samples
		if (got <= 0 || f < warm || t[GI_TIMING_TOTAL] <= 0) continue;
		float row[COLUMNS] = {t[GI_TIMING_TOTAL], t[GI_TIMING_TRACE], t[GI_TIMING_DISTANT], t[GI_TIMING_DENOISE], t[GI_TIMING_COMPOSE], t[GI_TIMING_BUILDS],
		                     t[GI_TIMING_REFLECT], t[GI_TIMING_SHAFTS]};
		if (getenv("GI_STAGE_PRINT"))
			printf("STAGES frame=%d GI %.3f trace %.3f distant %.3f denoise %.3f compose %.3f builds %.3f reflect %.3f\n", f, row[0], row[1], row[2],
			       row[3], row[4], row[5], row[6]);
		for (int k = 0; k < COLUMNS; k++) v[(size_t)k * frames + n] = row[k];
		n++;
	}
	mc_gi_timing_enable(0);
	sideClose(&side);
	printf("STAGE_MEDIANS capture=%s frames=%d (ms, median [p25 p75] mean):", dir.lastPathComponent.UTF8String, n);
	for (int k = 0; k < COLUMNS && n; k++) {
		float *col = v + (size_t)k * frames;
		double mean = 0;
		for (int i = 0; i < n; i++) mean += col[i] / n;
		qsort(col, n, sizeof(float), stageCompare);
		printf(" %s %.3f [%.3f %.3f] mean %.3f", names[k], col[n / 2], col[n / 4], col[3 * n / 4], mean);
	}
	printf("\n");
	printf("STAGE_STAMPS most stamped encoders in a frame %d of %d; frames left out for want of stamps %u\n", maxStamps, GI_TIME_PAIRS,
	       atomic_load(&giTime.overflows));
	free(v);
	captureClose(&c);
	return n ? 0 : 1;
}
// Side A without the mask's switches, side B with them, on equal seeds. shared: both trace one published scene, so
// their frames can be compared bit for bit; otherwise each builds its own, as two processes or two builds of the
// replay do.
static bool compareMask(Replay *r, Capture *c, NSString *name, uint32_t mask, bool pass, bool identical, bool shared) {
	RunSpec specs[2] = {{mask << 24, 0, seedOverride(), false}, {0, mask << 24, seedOverride(), false}};
	RunCheck rc[2] = {};
	int frames = frameCount(c);
	Metrics m;
	metricsOpen(&m, name, frames, 2);
	m.mask = mask;
	m.scene = shared ? "shared" : "rebuilt";
	replaySides(r, c, 2, specs, frames, &m, rc, shared);
	printChecks(name.UTF8String, &rc[0]);
	printChecks([name stringByAppendingString:@" (side B)"].UTF8String, &rc[1]);
	bool ok = metricsCompare(&m, pass, identical);
	metricsClose(&m);
	return ok;
}
static int modeCompare(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	uint32_t mask = getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0;
	check(mask != 0 || r->sourceB || getenv("GI_YOUNG_TILES_B") || getenv("GI_BOUNCE_SCALE_B") || getenv("GI_LIGHT_CACHE_B") || getenv("GI_FIXED_B"),
	      "compare needs GI_TRY=<mask>, GI_SHADERS_B=<shaders>, GI_YOUNG_TILES_B, GI_BOUNCE_SCALE_B, GI_LIGHT_CACHE_B or GI_FIXED_B");
	if (r->sourceB) printf("COMPARE side B runs the shaders in %s\n", getenv("GI_SHADERS_B"));
	bool ok = compareMask(r, &c, dir.lastPathComponent, mask, getenv("GI_PASS") != NULL, envNumber("GI_REQUIRE_IDENTICAL", 0) != 0,
	                      !getenv("GI_REBUILT"));
	captureClose(&c);
	return ok ? 0 : 1;
}
// The regression check run.sh applies to every real capture. Two runs on one published scene with equal seeds must
// give identical frames: the resolve repeats itself bit for bit. Two runs that each build the scene need not: the GPU
// builds a scene's acceleration structures differently each time from the same triangles, and real scenes hold
// coincident triangles facing each other (the touching faces of two leaf blocks, or of two modelled blocks such as
// stairs), between which the structure's traversal order picks. Rays that meet such a pair report the other triangle
// in some builds, a texel or two a frame. That pair is judged as a switch is, by its seed-paired statistics, and the
// count of identical frames is printed beside them. Each GI_CHECK_TRY mask is then compared with none on one shared
// scene (bit for bit as well with GI_REQUIRE_IDENTICAL=1).
static int modeCheck(Replay *r, NSString *dir) {
	check(!r->sourceB, "GI_SHADERS_B is for compare");
	Capture c;
	captureOpen(&c, dir);
	NSString *name = dir.lastPathComponent;
	bool ok = compareMask(r, &c, name, 0, true, true, true);
	ok &= compareMask(r, &c, name, 0, true, false, false);
	const char *list = getenv("GI_CHECK_TRY") ? getenv("GI_CHECK_TRY") : "1";
	for (NSString *word in [[NSString stringWithUTF8String:list] componentsSeparatedByString:@" "]) {
		uint32_t mask = (uint32_t)word.intValue & 255;
		if (!mask) continue;
		bool identical = envNumber("GI_REQUIRE_IDENTICAL", 0) != 0;
		ok &= compareMask(r, &c, name, mask, true, identical, true);
	}
	captureClose(&c);
	printf("%s replay check %s\n", ok ? "PASS" : "FAIL", name.UTF8String);
	return ok ? 0 : 1;
}

// Whether a folder holds a capture this replay can read, without decoding it: a manifest of this format version that
// says the capture completed, and every frame, scene, material and distant-terrain file it names, each with this
// build's header. Prints why not and exits 3 when not, so run.sh can pass over captures that did not finish.
static bool usableFile(NSString *dir, NSString *file, uint32_t kind, char *why, size_t size) {
	FILE *o = fopen([dir stringByAppendingPathComponent:file].fileSystemRepresentation, "rb");
	GiCaptureHeader h;
	bool read = o && fread(&h, sizeof h, 1, o) == 1;
	if (o) fclose(o);
	uint32_t abi[8];
	giCaptureAbi(abi);
	const char *problem = !o ? "missing" : !read ? "truncated" : h.magic != GI_CAPTURE_MAGIC ? "not a GI capture file"
	                    : h.version != GI_CAPTURE_VERSION ? "another format version" : memcmp(abi, h.abi, sizeof abi) ? "other structure sizes"
	                    : h.kind != kind ? "unexpected file kind" : NULL;
	if (problem) snprintf(why, size, "%s: %s", file.UTF8String, problem);
	return !problem;
}
static int modeUsable(NSString *dir) {
	char why[512] = {0};
	NSData *json = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"manifest.json"]];
	NSDictionary *m = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] : nil;
	NSArray *rows = [m isKindOfClass:NSDictionary.class] ? m[@"frame"] : nil;
	if (!json)
		snprintf(why, sizeof why, "%s", [NSFileManager.defaultManager fileExistsAtPath:[dir stringByAppendingPathComponent:@"frame-0000.bin"]]
		                                    ? "frames but no manifest.json: the capture did not finish"
		                                    : "no manifest.json: not a GI capture");
	else if (![m isKindOfClass:NSDictionary.class] || ![rows isKindOfClass:NSArray.class]) snprintf(why, sizeof why, "manifest.json is unreadable");
	else if ([m[@"version"] unsignedIntValue] != GI_CAPTURE_VERSION)
		snprintf(why, sizeof why, "capture format version %u, this replay reads %u", [m[@"version"] unsignedIntValue], GI_CAPTURE_VERSION);
	else if (![m[@"complete"] boolValue]) snprintf(why, sizeof why, "incomplete: %s", [m[@"problems"] description].UTF8String);
	else if (!rows.count) snprintf(why, sizeof why, "no frames");
	NSMutableIndexSet *scenes = [NSMutableIndexSet indexSet], *fars = [NSMutableIndexSet indexSet];
	for (int f = 0; !why[0] && f < (int)rows.count; f++) {
		NSString *file = [NSString stringWithFormat:@"frame-%04d.bin", f];
		if (!usableFile(dir, file, GI_CAPTURE_FRAME, why, sizeof why)) break;
		if (![rows[f] isKindOfClass:NSDictionary.class]) snprintf(why, sizeof why, "manifest row %d is unreadable", f);
		else {
			if ([rows[f][@"scene"] isKindOfClass:NSNumber.class]) [scenes addIndex:[rows[f][@"scene"] unsignedIntValue]];
			if ([rows[f][@"far"] isKindOfClass:NSNumber.class]) [fars addIndex:[rows[f][@"far"] unsignedIntValue]];
		}
	}
	for (NSUInteger i = scenes.firstIndex; !why[0] && i != NSNotFound; i = [scenes indexGreaterThanIndex:i])
		usableFile(dir, [NSString stringWithFormat:@"scene-%03lu.bin", (unsigned long)i], GI_CAPTURE_SCENE, why, sizeof why);
	for (NSUInteger i = fars.firstIndex; !why[0] && i != NSNotFound; i = [fars indexGreaterThanIndex:i])
		usableFile(dir, [NSString stringWithFormat:@"far-%03lu.bin", (unsigned long)i], GI_CAPTURE_FAR, why, sizeof why);
	if (!why[0]) usableFile(dir, @"materials-000.bin", GI_CAPTURE_MATERIALS, why, sizeof why);
	if (why[0]) {
		printf("SKIP capture %s: %s\n", dir.lastPathComponent.UTF8String, why);
		return 3;
	}
	NSDictionary *first = rows[0];
	printf("CAPTURE %s usable: %lu frames, %lu scenes, trace %s x %s, %.2f GB stored\n", dir.lastPathComponent.UTF8String, (unsigned long)rows.count,
	       (unsigned long)scenes.count, [[first[@"trace"] firstObject] description].UTF8String, [[first[@"trace"] lastObject] description].UTF8String,
	       [m[@"bytes"][@"stored"] doubleValue] / 1e9);
	return 0;
}

// Whether the capture holds the camera still, and its jitter period: exits 0 when it does, 2 when not.
static int modeCycle(NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	Cycle cy = captureCycle(&c);
	cyclePrint(dir.lastPathComponent.UTF8String, &cy);
	captureClose(&c);
	return cy.held ? 0 : 2;
}
static float *halfImage(NSData *d, size_t texels) {
	check(d.length == texels * 4 * sizeof(_Float16), "a trace-grid image, rows tight");
	const _Float16 *h = d.bytes;
	float *v = malloc(texels * 4 * sizeof(float));
	for (size_t i = 0; i < texels * 4; i++) v[i] = h[i];
	return v;
}
// specks.h on a real scene: the captured held view replayed in its jitter loop, each GI_SPECK_TRY switch against
// none over GI_SPECK_SEEDS paired seeds. Each texel is judged against its own settled level at the same jitter phase,
// over a reference window of at least eight periods; the same runs are also reported against one level for all phases,
// as specks.h judges, which counts the jitter's own pattern at edges. Exits 1 when a switch adds visible specks by
// the per-phase count, 2 when the camera is not held.
static int modeSpecks(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	const char *name = dir.lastPathComponent.UTF8String;
	Cycle cy = captureCycle(&c);
	cyclePrint(name, &cy);
	if (!cy.held) {
		printf("SPECKS %s skipped: %s; specks need a held view\n", name, cy.why);
		captureClose(&c);
		return 2;
	}
	const int seeds = getenv("GI_SPECK_SEEDS") ? atoi(getenv("GI_SPECK_SEEDS")) : 4;
	const int frames = getenv("GI_SPECK_FRAMES") ? atoi(getenv("GI_SPECK_FRAMES")) : 384;
	check(seeds >= 2 && seeds <= 16 && frames >= 32 && frames <= 1 << 20, "speck run sizes");
	uint32_t tries[9];
	const int configs = speckTries(tries);
	const int P = cy.period;
	const int window = (MAX(SPECK_REFERENCE, 8 * P) + P - 1) / P * P;
	// Seeds: run k uses sequences first + k * runFrames onward, so no two seeds share a sequence within a run; the
	// switches of one seed share them, which pairs the comparison.
	const int runFrames = SPECK_SETTLE + window + frames;
	const long long first = getenv("GI_SEED") ? atoll(getenv("GI_SEED")) : 1000000;
	SpeckTotals (*t)[16] = calloc((size_t)configs, sizeof *t), (*all)[16] = calloc((size_t)configs, sizeof *all);
	Side d;
	sideOpen(r, &d, NULL, nil);
	uint32_t w = 0, h = 0;
	for (int seed = 0; seed < seeds; seed++)
		for (int k = 0; k < configs; k++) {
			// All switches cleared, whatever the game had on, then this configuration's.
			RunSpec spec = {255u << 24, (tries[k] & 255u) << 24 | (tries[k] & 0x00ffff00u), first + (long long)seed * runFrames, false, cy.loop, &cy.across, true};
			replayEnergySet = true;
			mc_gipixel_metalfx_energy(d.s, tries[k] == SPECK_ENERGY); // GI_SPECK_TRY's word energy
			RunCheck rc = {0};
			SpeckMeter phased, single; // per jitter phase (the verdict), and one level for all phases
			bool open = false;
			for (int f = 0; f < runFrames; f++) @autoreleasepool {
				FrameResult result = sideFrame(r, &d, &c, f, &spec, &rc);
				check(result.method > 1, "specks judge the filtered image: GI_FILTER=compute or game");
				if (f >= SPECK_SETTLE) {
					if (!w) {
						w = (uint32_t)result.w, h = (uint32_t)result.h;
						const double seconds = speckSeconds(frames, w, h);
						printf("SPECKS %s grid=%ux%u seeds=%d frames=%d reference=%d (%d periods of %d): each run watches %.1f s of play at "
						       "480x300, %.0f s for each switch\n",
						       name, w, h, seeds, frames, window, window / P, P, seconds, seconds * seeds);
						fflush(stdout);
					}
					check((uint32_t)result.w == w && (uint32_t)result.h == h, "the trace grid holds through the speck runs");
					if (!open) {
						speckMeterOpen(&phased, w, h, (uint32_t)P, window);
						speckMeterOpen(&single, w, h, 1, window);
						open = true;
					}
					float *filtered = halfImage(result.output, (size_t)w * h);
					if (!speckMeterReferenced(&phased)) {
						speckMeterReference(&phased, f, filtered);
						speckMeterReference(&single, f, filtered);
					} else {
						float *raw = halfImage(result.raw, (size_t)w * h);
						speckMeterMeasure(&phased, f, filtered, raw, &t[k][seed]);
						speckMeterMeasure(&single, f, filtered, raw, &all[k][seed]);
						free(raw);
					}
					free(filtered);
				}
				frameRelease(&result);
			}
			speckMeterTotals(&phased, &t[k][seed]);
			speckMeterTotals(&single, &all[k][seed]);
			speckMeterClose(&phased);
			speckMeterClose(&single);
		}
	sideClose(&d);
	int failures = 0, compared = 0;
	double worst = 0, ignored = 0, unit[2];
	speckUnits(w, h, frames, unit);
	printf("SPECKS %s against one settled level for all jitter phases, as specks.h (not the verdict):\n", name);
	for (int k = 0; k < configs; k++) speckLine(name, k, tries[k], all, seeds, unit, &ignored);
	printf("SPECKS %s against the settled level at the same jitter phase (the verdict):\n", name);
	for (int k = 0; k < configs; k++) {
		bool failed = speckLine(name, k, tries[k], t, seeds, unit, &worst);
		if (k) {
			failures += failed;
			compared++;
		}
	}
	free(t);
	free(all);
	captureClose(&c);
	printf("%s specks %s: %d of %d comparisons add visible specks, largest added rate %.3g starts/s\n", failures ? "FAIL" : "PASS", name,
	       failures, compared, worst);
	return failures ? 1 : 0;
}

// A long held run under a switch schedule, for state a switch leaves behind once it is cleared. The settled levels
// come from a separate fresh run with every switch clear (other sequences), so a scheduled run is judged against the
// picture the baseline settles to. Per window: specks on screen and starts a second at +50% (480x300, 60 fps, as
// speckcount.h scales them), the share of traced texels whose raw luminance is above 32 and 8 times the filtered one
// (the game meter's out32 and out8), and the mean filtered luminance.
static void trendMap(const char *prefix, const char *what, const uint32_t *counts, uint32_t w, uint32_t h) {
	uint32_t top = 1;
	for (uint32_t i = 0; i < w * h; i++) top = MAX(top, counts[i]);
	char path[1024];
	snprintf(path, sizeof path, "%s-%s.pgm", prefix, what);
	FILE *o = fopen(path, "wb");
	check(o != NULL, "trend map file");
	fprintf(o, "P5\n%u %u\n255\n", w, h);
	for (uint32_t i = 0; i < w * h; i++) fputc((int)(255.0 * sqrt((double)counts[i] / top)), o);
	fclose(o);
	printf("TREND map %s (sqrt scale, top %u)\n", path, top);
}
// What a trend run hands back (steady mode): per window (up to maxWindows of them) the specks on screen at +50% and the
// up50 rate, the specks at +50% among the texels of a region alone, and the compute filter's mean history length over
// the region's texels and over all texels with a history (sampled every eighth frame). region: when NULL and
// makeRegion is set, the run marks the texels whose settled history's daylight share is below lampShare at the end of
// the fresh run that gives the settled levels, and keeps that mask for the runs after it.
typedef struct {
	int maxWindows;
	double windows[8], meter[8], regionWindows[8], regionHistory[8], history[8];
	uint8_t *region;
	bool makeRegion;
	float lampShare;
	uint32_t regionTexels, texels;
	double shares[4]; // texels by the settled history's daylight share: below lampShare, to .5, to .8, the rest
} TrendOut;
// The compute filter's history on the w x h trace grid: each texel's daylight share (moments w over the history's
// luminance, 0 to 1, -1 where the texel has no history) and, when length is not NULL, its history length (0: none).
static float *historyShares(Replay *r, GiPixel *s, uint32_t w, uint32_t h, float *length) {
	id<MTLTexture> t = s->filter.color[s->filter.read];
	check(t.width >= w && t.height >= h, "history covers the trace grid");
	id<MTLBuffer> color = encodeRead(&r->enc, t), moments = length ? nil : encodeRead(&r->enc, s->filter.moments[s->filter.read]);
	finish(&r->enc);
	const _Float16 *c = color.contents, *mo = moments.contents;
	float *share = length ? NULL : malloc((size_t)w * h * sizeof(float));
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++) {
			size_t i = (size_t)y * t.width + x, o = (size_t)y * w + x;
			float count = c[4 * i + 3];
			if (length) {
				length[o] = fmaxf(count, 0);
				continue;
			}
			float mean = .2126f * c[4 * i] + .7152f * c[4 * i + 1] + .0722f * c[4 * i + 2];
			share[o] = count > 0 ? fminf(fmaxf(((float)mo[4 * i + 3] + 1e-6f) / (mean + 1e-6f), 0), 1) : -1;
		}
	[color release];
	[moments release];
	return share;
}
static int trendRun(Replay *r, NSString *dir, TrendOut *out) {
	Capture c;
	captureOpen(&c, dir);
	const char *name = dir.lastPathComponent.UTF8String;
	Cycle cy = captureCycle(&c);
	cyclePrint(name, &cy);
	if (!cy.held) {
		captureClose(&c);
		return 2;
	}
	const int P = cy.period;
	int window = (int)envNumber("GI_TREND_WINDOW", 64);
	window = MAX(P, window / P * P);
	uint32_t masks[64], lengths[64];
	bool resets[64];
	int segments = 0, total = 0;
	char list[1024];
	snprintf(list, sizeof list, "%s", getenv("GI_TREND") ? getenv("GI_TREND") : "0:3840");
	for (char *word = strtok(list, " ,"); word && segments < 64; word = strtok(NULL, " ,")) {
		char *colon = strchr(word, ':');
		check(colon != NULL, "GI_TREND segments are mask:frames or maskr:frames");
		masks[segments] = (uint32_t)atoi(word) & 255u;
		char *mark = strchr(word, 'r');
		resets[segments] = mark && mark < colon;
		lengths[segments] = (uint32_t)atoi(colon + 1);
		total += (int)lengths[segments++];
	}
	check(total > 0, "GI_TREND frames");
	const long long first = getenv("GI_SEED") ? atoll(getenv("GI_SEED")) : 2000000;
	const int reference = (MAX(SPECK_REFERENCE, 8 * P) + P - 1) / P * P;
	Side d;
	sideOpen(r, &d, NULL, nil);
	SpeckMeter m;
	bool open = false;
	uint32_t w = 0, h = 0;
	// The settled levels: a fresh run, every switch clear, on sequences the scheduled run does not use.
	{
		RunSpec spec = {255u << 24, 0, first + total + 1000, false, cy.loop, &cy.across, true};
		RunCheck rc = {0};
		for (int f = 0; f < SPECK_SETTLE + reference; f++) @autoreleasepool {
			FrameResult result = sideFrame(r, &d, &c, f, &spec, &rc);
			check(result.method > 1, "trend judges the filtered image: GI_FILTER=compute or game");
			if (f >= SPECK_SETTLE) {
				if (!open) {
					w = (uint32_t)result.w, h = (uint32_t)result.h;
					speckMeterOpen(&m, w, h, (uint32_t)P, reference);
					open = true;
				}
				float *filtered = halfImage(result.output, (size_t)w * h);
				speckMeterReference(&m, f, filtered);
				free(filtered);
			}
			frameRelease(&result);
		}
		if (out && out->makeRegion && !out->region) {
			check(d.s->filter.scratch != nil, "steady judges the compute filter's history: GI_FILTER=compute");
			float *share = historyShares(r, d.s, w, h, NULL);
			out->region = calloc(w * h, 1);
			out->regionTexels = 0;
			memset(out->shares, 0, sizeof out->shares);
			for (uint32_t i = 0; i < w * h; i++) {
				if (share[i] < 0) continue;
				int bin = share[i] < out->lampShare ? 0 : share[i] < .5f ? 1 : share[i] < .8f ? 2 : 3;
				out->shares[bin]++;
				out->region[i] = bin == 0;
				out->regionTexels += bin == 0;
			}
			out->texels = w * h;
			free(share);
		}
	}
	printf("TREND %s grid=%ux%u window=%d frames (%.2f s at 60 fps) schedule \"%s\" seed %lld\n", name, w, h, window, window / 60.,
	       getenv("GI_TREND") ? getenv("GI_TREND") : "0:3840", first);
	printf("TREND %6s %5s %4s %9s %9s %10s %10s %9s %10s %10s\n", "frame", "mask", "seg", "specks50", "starts50", "out32", "out8", "mean", "up25",
	       "up50");
	const uint32_t texels = w * h;
	// GI_TREND_FOLLOW=1: each window after the first is judged against the previous window's own settled levels, so a
	// texel that brightens with a rising sky is not counted as a speck; only its fluctuation is.
	float *follow = getenv("GI_TREND_FOLLOW") ? calloc((size_t)texels * P, sizeof(float)) : NULL;
	uint32_t *mapOut = calloc(texels, 4), *mapAbove = calloc(texels, 4), *firstOut = calloc(texels, 4), *firstAbove = calloc(texels, 4);
	SpeckTotals t = {0};
	double valid = 0, out8 = 0, out32 = 0, compared = 0, up25 = 0, up50 = 0, frameMean = 0;
	// Specks of the region alone (TrendOut): texels above at +50% inside it, this frame and the one before.
	uint8_t *regionAbove = out && out->region ? calloc(texels, 1) : NULL, *regionBefore = regionAbove ? calloc(texels, 1) : NULL;
	uint8_t *regionSeen = regionAbove ? malloc(texels) : NULL;
	uint32_t *regionStack = regionAbove ? malloc(texels * sizeof(uint32_t)) : NULL;
	double regionSpecks = 0, regionStarts = 0, regionHistory = 0, regionSampled = 0, history = 0, sampled = 0;
	float *historyLength = out ? malloc(texels * sizeof(float)) : NULL;
	// The game's flicker meter on the filtered image (ptgi_flicker.metal): a texel's rise from the frame before, against
	// its running mean floored at a share of the last frame's mean. A sky that rises a fraction of a percent a frame
	// is no jump, so these count flicker alone where the specks above also count real brightening.
	float *before = malloc(texels * sizeof(float)), *running = calloc(texels, sizeof(float));
	for (uint32_t i = 0; i < texels; i++) before[i] = -1;
	int segment = 0, inSegment = 0, windowFrames = 0, windowIndex = 0;
	for (int f = 0; f < total; f++) @autoreleasepool {
		while (inSegment >= (int)lengths[segment]) {
			segment++;
			inSegment = 0;
		}
		// Frame 0 starts from a reset, as every replay; later "r" segments reset as the game's history reset does.
		RunSpec spec = {255u << 24, masks[segment] << 24, first, false, cy.loop, &cy.across, true, resets[segment] && inSegment == 0 && f > 0};
		RunCheck rc = {0};
		FrameResult result = sideFrame(r, &d, &c, f, &spec, &rc);
		check((uint32_t)result.w == w && (uint32_t)result.h == h, "the trace grid holds through the trend run");
		float *filtered = halfImage(result.output, texels), *raw = halfImage(result.raw, texels);
		speckMeterMeasure(&m, f, filtered, raw, &t);
		if (historyLength && f % 8 == 7 && d.s->filter.scratch) {
			historyShares(r, d.s, w, h, historyLength);
			for (uint32_t i = 0; i < texels; i++) {
				if (historyLength[i] <= 0) continue;
				history += historyLength[i], sampled++;
				if (out->region && out->region[i]) regionHistory += historyLength[i], regionSampled++;
			}
		}
		if (regionAbove) {
			// speckMeterMeasure has swapped this frame's texels above into before.
			for (uint32_t i = 0; i < texels; i++) regionAbove[i] = m.before[1][i] && out->region[i];
			speckCount(regionAbove, regionBefore, w, h, regionStack, regionSeen, &regionSpecks, &regionStarts);
			uint8_t *swap = regionBefore;
			regionBefore = regionAbove;
			regionAbove = swap;
		}
		if (follow) {
			float *phase = follow + (size_t)(f % P) * texels;
			for (uint32_t i = 0; i < texels; i++) phase[i] += speckLuma(filtered + 4 * i) * P / window;
		}
		const float floorLevel = fmaxf(1e-6f, GI_FLICKER_FLOOR * (float)m.level);
		const bool last = f >= total - window, early = f < window;
		{
			const float meterFloor = GI_FLICKER_FLOOR * (float)frameMean;
			double sum = 0, count = 0;
			for (uint32_t i = 0; i < texels; i++) {
				bool ok = filtered[4 * i + 3] > 0;
				float L = ok ? speckLuma(filtered + 4 * i) : 0;
				if (ok && before[i] >= 0) {
					float jump = (L - before[i]) / fmaxf(fmaxf(running[i], meterFloor), 1e-20f);
					compared++;
					up25 += jump > .25f;
					up50 += jump > .5f;
				}
				running[i] = ok ? (before[i] >= 0 ? running[i] + (L - running[i]) * GI_FLICKER_RATE : L) : 0;
				before[i] = ok ? L : -1;
				sum += L;
				count += ok;
			}
			frameMean = sum / fmax(count, 1);
		}
		for (uint32_t i = 0; i < texels; i++) {
			if (filtered[4 * i + 3] <= 0) continue;
			float L = speckLuma(raw + 4 * i), scale = fmaxf(speckLuma(filtered + 4 * i), floorLevel);
			valid++;
			out8 += L > 8 * scale;
			bool o32 = L > 32 * scale;
			out32 += o32;
			// speckMeterMeasure has swapped this frame's texels above into before.
			if (last) mapOut[i] += o32, mapAbove[i] += m.before[1][i];
			if (early) firstOut[i] += o32, firstAbove[i] += m.before[1][i];
		}
		if (getenv("GI_TREND_MAP") && f == total - 1 && d.s->filter.scratch) {
			// The compute filter's daylight share of each texel's history (moments w over the history's luminance).
			id<MTLBuffer> color = encodeRead(&r->enc, d.s->filter.color[d.s->filter.read]);
			id<MTLBuffer> moments = encodeRead(&r->enc, d.s->filter.moments[d.s->filter.read]);
			finish(&r->enc);
			const _Float16 *c = color.contents, *mo = moments.contents;
			uint8_t *gray = malloc(texels);
			for (uint32_t i = 0; i < texels; i++) {
				float mean = .2126f * c[4 * i] + .7152f * c[4 * i + 1] + .0722f * c[4 * i + 2];
				gray[i] = (uint8_t)lroundf(255 * fminf(fmaxf(((float)mo[4 * i + 3] + 1e-6f) / (mean + 1e-6f), 0), 1));
			}
			char path[1024];
			snprintf(path, sizeof path, "%s-last-share.pgm", getenv("GI_TREND_MAP"));
			FILE *o = fopen(path, "wb");
			check(o != NULL, "trend map file");
			fprintf(o, "P5\n%u %u\n255\n", w, h);
			fwrite(gray, 1, texels, o);
			fclose(o);
			printf("TREND map %s (daylight share of the history, 255 = all)\n", path);
			free(gray);
			[color release];
			[moments release];
		}
		free(filtered);
		free(raw);
		frameRelease(&result);
		inSegment++;
		if (++windowFrames == window || f == total - 1) {
			const double scale = 480. * 300 / texels;
			if (out && windowIndex < out->maxWindows && windowIndex < 8) {
				out->windows[windowIndex] = t.specks[1] * scale / windowFrames;
				out->meter[windowIndex] = up50 / fmax(compared, 1);
				out->regionWindows[windowIndex] = regionSpecks * scale / windowFrames;
				out->regionHistory[windowIndex] = regionHistory / fmax(regionSampled, 1);
				out->history[windowIndex] = history / fmax(sampled, 1);
			}
			regionSpecks = regionStarts = regionHistory = regionSampled = history = sampled = 0;
			printf("TREND %6d %5u %4d %9.3f %9.3f %10.4g %10.4g %9.5f %10.4g %10.4g\n", f + 1, masks[segment], segment,
			       t.specks[1] * scale / windowFrames, t.starts[1] * scale * 60 / MAX(windowFrames - (windowIndex ? 0 : 1), 1),
			       out32 / fmax(valid, 1), out8 / fmax(valid, 1), t.mean / ((double)windowFrames * texels), up25 / fmax(compared, 1),
			       up50 / fmax(compared, 1));
			fflush(stdout);
			if (follow && windowFrames == window) {
				// The next window is judged against this one's levels, per jitter phase, under the same floor.
				for (size_t i = 0; i < (size_t)texels * P; i++) m.reference[i] = fmaxf(follow[i], fmaxf(1e-6f, GI_FLICKER_FLOOR * (float)m.level));
				memset(follow, 0, (size_t)texels * P * sizeof(float));
			}
			memset(&t, 0, sizeof t);
			valid = out8 = out32 = compared = up25 = up50 = 0;
			windowFrames = 0;
			windowIndex++;
		}
	}
	if (getenv("GI_TREND_MAP")) {
		trendMap(getenv("GI_TREND_MAP"), "first-out32", firstOut, w, h);
		trendMap(getenv("GI_TREND_MAP"), "first-above50", firstAbove, w, h);
		trendMap(getenv("GI_TREND_MAP"), "last-out32", mapOut, w, h);
		trendMap(getenv("GI_TREND_MAP"), "last-above50", mapAbove, w, h);
	}
	free(follow);
	free(before);
	free(running);
	free(historyLength);
	free(regionAbove);
	free(regionBefore);
	free(regionSeen);
	free(regionStack);
	free(mapOut);
	free(mapAbove);
	free(firstOut);
	free(firstAbove);
	speckMeterClose(&m);
	sideClose(&d);
	captureClose(&c);
	return 0;
}
static int modeTrend(Replay *r, NSString *dir) { return trendRun(r, dir, NULL); }
// The steady history limits on a held capture, from four trend runs (every switch clear, equal seeds) of 768 frames,
// judged over frames 257-768 (the first window settles; by frame 768 a sky rising 0.2% a frame has risen 4.6 times, a
// whole dawn) by the specks on screen at +50% against each run's own settled levels and by the compute filter's mean
// history length (sampled every eighth frame):
//   held     a held sky
//   rising   GI_STEADY_SKY (default ramp:0.002, a dawn as fast as an indoor capture's)
//   global   the same rise under the one global limit (GI_STEADY=global), the rule before the per-texel limit
//   stepped  GI_STEADY_STEP (default tick:0.002), the same rise in the game's steps of a tick
// A texel lit by the sky must shorten its history to follow it, so a rising sky adds specks wherever the limit is right
// (two captures of a lit porch read 2.1 and 2.6 times the held sky's over all texels). The assertions are therefore:
//   lamps  texels lit by lamps (daylight share of the held run's settled history below GI_STEADY_LAMP, default 0.1)
//          keep under the rising sky at least twice the history the global limit leaves them: the per-texel limit
//          is in force. Judged when they are at least GI_STEADY_LAMP_MIN (default 1%) of the traced texels.
//   rule   the rising sky's specks stay within 1.1 times the global limit's plus specks.h's allowance: the per-texel
//          limit is nowhere worse than the rule it replaced.
//   steps  under the stepped rise the texels keep at least 0.9 times the mean history of the smooth rise, and their
//          specks stay within 1.25 times plus the allowance: the limit follows the average rate of a sky that moves
//          once a tick, not the 8 to 10 frames each step alone would give.
// The lamp-lit texels' specks are printed for each run as well. GI_STEADY and GI_STEADY_RATE apply to the held, rising
// and stepped runs (GI_STEADY=global shows what "lamps" catches, GI_STEADY_RATE=frame what "steps" catches); the
// global run always sets GI_STEADY=global.
static int modeSteady(Replay *r, NSString *dir) {
	const char *name = dir.lastPathComponent.UTF8String;
	const char *rising = getenv("GI_STEADY_SKY") ? getenv("GI_STEADY_SKY") : "ramp:0.002";
	const char *stepped = getenv("GI_STEADY_STEP") ? getenv("GI_STEADY_STEP") : "tick:0.002";
	char userSteady[32] = {0};
	if (getenv("GI_STEADY")) snprintf(userSteady, sizeof userSteady, "%s", getenv("GI_STEADY"));
	setenv("GI_TREND", "0:768", 1);
	setenv("GI_TREND_WINDOW", "256", 1);
	enum { HELD, RISING, GLOBAL, STEPPED, RUNS };
	const char *skies[RUNS] = {"hold", rising, rising, stepped}, *labels[RUNS] = {"held", "rising", "global", "stepped"};
	TrendOut out[RUNS] = {{0}};
	int status = 0;
	for (int k = 0; k < RUNS && !status; k++) {
		out[k].maxWindows = 3;
		out[k].makeRegion = k == HELD;
		out[k].lampShare = (float)envNumber("GI_STEADY_LAMP", .1);
		out[k].region = out[HELD].region;
		setenv("GI_SKY", skies[k], 1);
		if (k == GLOBAL) setenv("GI_STEADY", "global", 1);
		else if (userSteady[0]) setenv("GI_STEADY", userSteady, 1);
		else unsetenv("GI_STEADY");
		status = trendRun(r, dir, &out[k]);
	}
	unsetenv("GI_SKY");
	if (userSteady[0]) setenv("GI_STEADY", userSteady, 1);
	else unsetenv("GI_STEADY");
	if (status) {
		free(out[HELD].region);
		return status;
	}
	double specks[RUNS], lamp[RUNS], lampHistory[RUNS], history[RUNS], up50[RUNS];
	for (int k = 0; k < RUNS; k++) {
		specks[k] = (out[k].windows[1] + out[k].windows[2]) / 2;
		lamp[k] = (out[k].regionWindows[1] + out[k].regionWindows[2]) / 2;
		lampHistory[k] = (out[k].regionHistory[1] + out[k].regionHistory[2]) / 2;
		history[k] = (out[k].history[1] + out[k].history[2]) / 2;
		up50[k] = (out[k].meter[1] + out[k].meter[2]) / 2;
	}
	const double allowance = speckAllowance[1][0];
	double traced = 0;
	for (int b = 0; b < 4; b++) traced += out[HELD].shares[b];
	traced = fmax(traced, 1);
	printf("STEADY %s settled daylight share: below %.2g %.1f%%, to 0.5 %.1f%%, to 0.8 %.1f%%, above %.1f%% of %.0f traced texels\n", name,
	       out[HELD].lampShare, 100 * out[HELD].shares[0] / traced, 100 * out[HELD].shares[1] / traced, 100 * out[HELD].shares[2] / traced,
	       100 * out[HELD].shares[3] / traced, traced);
	printf("STEADY %s frames 257-768 (rising %s, stepped %s%s%s):\n", name, rising, stepped, userSteady[0] ? ", GI_STEADY=" : "", userSteady);
	printf("STEADY %8s %10s %10s %12s %12s %8s\n", "run", "specks50", "lamp50", "history", "lampHistory", "up50");
	for (int k = 0; k < RUNS; k++)
		printf("STEADY %8s %10.2f %10.3f %12.1f %12.1f %8.4f\n", labels[k], specks[k], lamp[k], history[k], lampHistory[k], up50[k]);
	int failures = 0, judged = 2;
	if (out[HELD].shares[0] >= envNumber("GI_STEADY_LAMP_MIN", .01) * traced) {
		bool ok = lampHistory[RISING] >= 2 * lampHistory[GLOBAL];
		failures += !ok;
		judged++;
		printf("%s steady lamps %s: lamp-lit texels keep a history of %.1f frames under the rising sky >= 2 x %.1f under the global limit "
		       "(held sky %.1f); their specks %.3f, %.3f under the global limit, %.3f under a held sky\n",
		       ok ? "PASS" : "FAIL", name, lampHistory[RISING], lampHistory[GLOBAL], lampHistory[HELD], lamp[RISING], lamp[GLOBAL], lamp[HELD]);
	} else
		printf("SKIP steady lamps %s: lamp-lit texels are %.2f%% of the traced ones, fewer than GI_STEADY_LAMP_MIN\n", name,
		       100 * out[HELD].shares[0] / traced);
	bool rule = specks[RISING] <= 1.1 * specks[GLOBAL] + allowance;
	failures += !rule;
	printf("%s steady rule %s: specks under the rising sky %.2f <= 1.1 x %.2f under the global limit + %.3g (held sky %.2f: %.2f times)\n",
	       rule ? "PASS" : "FAIL", name, specks[RISING], specks[GLOBAL], allowance, specks[HELD], specks[RISING] / fmax(specks[HELD], 1e-9));
	bool steps = history[STEPPED] >= .9 * history[RISING] && specks[STEPPED] <= 1.25 * specks[RISING] + allowance;
	failures += !steps;
	printf("%s steady steps %s: under the stepped rise a history of %.1f frames >= 0.9 x %.1f under the smooth one, and specks %.2f <= "
	       "1.25 x %.2f + %.3g\n", steps ? "PASS" : "FAIL", name, history[STEPPED], history[RISING], specks[STEPPED], specks[RISING], allowance);
	free(out[HELD].region);
	printf("%s steady %s: %d of %d assertions fail\n", failures ? "FAIL" : "PASS", name, failures, judged);
	return failures ? 1 : 0;
}

#include "replaynoise.h"
#include "replayreference.h"
#include "replaygrid.h"

int main(int argc, char **argv) {
	@autoreleasepool {
		check(argc > 2, "replay <shaders> <capture> [run|compare|check|cycle|usable|specks|trend|steady|noise|stages|reference|noiseref <file>] | roundtrip [captures...] | write <scene> <dir>");
		Replay r;
		replayOpen(&r, argv[1]);
		const char *mode = argv[2];
		if (!strcmp(mode, "roundtrip")) return modeRoundTrip(&r, argc - 3, argv + 3);
		if (!strcmp(mode, "write")) {
			check(argc > 4, "write <scene> <dir>");
			return modeWrite(&r, argv[3], argv[4]);
		}
		NSString *dir = [NSString stringWithUTF8String:argv[2]];
		const char *what = argc > 3 ? argv[3] : "run";
		if (!strcmp(what, "compare")) return modeCompare(&r, dir);
		if (!strcmp(what, "check")) return modeCheck(&r, dir);
		if (!strcmp(what, "cycle")) return modeCycle(dir);
		if (!strcmp(what, "usable")) return modeUsable(dir);
		if (!strcmp(what, "specks")) return modeSpecks(&r, dir);
		if (!strcmp(what, "trend")) return modeTrend(&r, dir);
		if (!strcmp(what, "steady")) return modeSteady(&r, dir);
		if (!strcmp(what, "noise")) return modeNoise(&r, dir);
		if (!strcmp(what, "noiseref")) {
			check(argc > 4, "noiseref <file>");
			return modeNoiseReference(&r, dir, argv[4]);
		}
		if (!strcmp(what, "stages")) return modeStages(&r, dir);
		if (!strcmp(what, "switchtime")) return modeSwitchTime(&r, dir);
		if (!strcmp(what, "shadertime")) return modeShaderTime(&r, dir);
		if (!strcmp(what, "asbuild")) return modeAsBuild(&r, dir);
		if (!strcmp(what, "cacheerror")) return modeCacheError(&r, dir);
		if (!strcmp(what, "cachesettle")) return modeCacheSettle(&r, dir);
		if (!strcmp(what, "energychroma")) return modeEnergyChroma(&r, dir);
		if (!strcmp(what, "reference")) return modeReference(&r, dir);
		if (!strcmp(what, "grid")) return modeGrid(&r, dir);
		check(!strcmp(what, "run"), "mode: run, compare, check, cycle, usable, specks, trend, steady, noise, stages, reference, grid or noiseref");
		return modeRun(&r, dir);
	}
}
