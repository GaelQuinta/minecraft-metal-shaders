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
//   replay <shaders> <capture> stages         the in-game stage times (mcgitiming.h) of every frame, read alone; prints
//                                             median and quartiles per stage after GI_WARMUP (GI_STAGE_PRINT=1 per frame)
//   replay <shaders> roundtrip [capture...]   synthetic scenes captured through the game's capture path and replayed
//                                             bit for bit; each capture named is replayed against its scene made anew;
//                                             and a held capture of two jitter periods looped against one of four
//   replay <shaders> write <scene> <dir>      writes a synthetic capture (models, actors, held): the committed round trip
//
// GI_FILTER=compute  the temporal Metal compute filter (default); raw for none; game for the game's own choice, MetalFX
//                     included, which is also the only setting that compares the filter and variant with the game's
// GI_TRY=<mask>       run: ORs mask<<24 into control.x as check.m does. compare: side B has the bits, side A has none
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
//                     jump:<a>:<n> by a from frame n on
// GI_STEADY_RATE=frame  the global steady limit from each frame's change alone (GI_STEADY_PER_FRAME), as before it was
//                     averaged; average clears the bit whatever was captured
// GI_HASH=1           print a hash of every frame's raw radiance (colour only), filtered image and composed frame, for
//                     bit-for-bit comparisons between builds
// GI_STEADY_PRINT=1   print every frame's global steady history limit (giSteadyHistoryLimit) with its sky and sun;
//                     2 also the filter's history length after the frame over texels with a history (mean, median, 10th
//                     and 90th percentile)
// GI_STEADY=global   every still texel keeps the one global steady history limit (GI_STEADY_GLOBAL), as before the
//                     per-texel limit; texel clears the bit whatever was captured
// GI_WARMUP=<n>     frames left out of the statistics after the reset that starts every replay (default 16)
// GI_DUMP=<dir>       tone-mapped PNGs of the raw, filtered and composed images; GI_DUMP_FRAMES=0,95 (default: last)
// GI_PASS=1           compare applies the thresholds and exits 1 on a failure; GI_STRICT=1 fails on any difference
//                     from what the game reported (variant, filter, grid)
// Thresholds: GI_MAX_Z (4.5, raw mean), GI_MAX_TILE_Z (5), GI_MAX_SPREAD (1.15, filtered spread B/A), GI_MAX_JUMPS
// (1.5, big-jump rate B/A), GI_MAX_OUTLIERS (1.5, raw outlier energy B/A), GI_REQUIRE_IDENTICAL (0).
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
// The images every frame is judged by, read after the resolve in the same command buffer.
static FrameResult frameResult(Enc *e, GiPixel *s, id<MTLTexture> color, int method) {
	id<MTLBuffer> raw = encodeRead(e, s->raw), output = encodeRead(e, method > 1 ? s->output : s->raw), composed = encodeRead(e, color);
	finish(e);
	return (FrameResult){bufferData(raw), bufferData(output), bufferData(composed), s->w, s->h, (int)color.width, (int)color.height,
	                     (int)texelBytes(color.pixelFormat), method, giCaptureNotes[GI_NOTE_DIFFUSE], giCaptureNotes[GI_NOTE_MIRROR]};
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
	d->scene = d->materials = d->far_ = -1;
	d->heldScene = d->heldFar = -1;
}
static void sideClose(Side *d) {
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
} RunSpec;
typedef struct {
	int frames, methodsMatched, variantsMatched, gridsMatched, compared, forced; // forced: frames not run with the game's filter
} RunCheck;

static uint8_t replaySway[240];
// One frame on one side: the inputs exactly as captured, then the resolve. extended frames repeat the last one;
// with spec->loop, frames past the loop start it again (wrapped).
static FrameResult sideFrame(Replay *r, Side *d, Capture *c, int f, const RunSpec *spec, RunCheck *rc) {
	bool cyclic = spec->loop > 0, wrapped = cyclic && f >= spec->loop;
	bool extended = !cyclic && f >= c->frames;
	int source = cyclic ? f % spec->loop : extended ? c->frames - 1 : f;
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
	if (sun) {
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
	} else check(!strcmp(filter, "game"), "GI_FILTER: compute, raw or game");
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
		p.control.z = d->sequence + (f - source);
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
	if ((spec->resetFirst && f == 0) || spec->resetNow) p.control.w = 1;
	if (spec->seed >= 0) p.control.z = (uint32_t)(spec->seed + f);
	p.control.x = (p.control.x & ~spec->tryClear) | spec->trySet;
	// GI_SPP=<n>: n whole paths per traced texel (1..8), no fractional quarters.
	if (getenv("GI_SPP")) {
		int spp = atoi(getenv("GI_SPP"));
		check(spp >= 1 && spp <= 8, "GI_SPP: 1 to 8");
		p.control.x = (p.control.x & ~0x30Fu) | (uint32_t)spp;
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
	giCaptureNotes[GI_NOTE_DIFFUSE] = giCaptureNotes[GI_NOTE_MIRROR] = ~0u;
	if (getenv("GI_STEADY_PRINT"))
		printf("STEADY frame=%d global_limit=%.1f sky=%.5g sun=%.5g sun_direction=%.5f,%.5f,%.5f\n", f, giSteadyHistoryLimit(d->s, &p),
		       simd_reduce_max(p.sky.xyz), simd_reduce_max(p.sun.xyz), p.lightDir.x, p.lightDir.y, p.lightDir.z);
	int method = mc_gipixel_resolve(d->s, d->g, e, d->color, d->depth, &p);
	check(method > 0, "replayed resolve");
	FrameResult result = frameResult(e, d->s, d->color, method);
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
		rc->methodsMatched += sameMethod;
		rc->variantsMatched += sameVariant;
		if (!sameMethod || !sameVariant) {
			fprintf(stderr, "frame %d: method %d variant 0x%x/0x%x, the game's was %d 0x%x/0x%x\n", f, method, result.diffuse, result.mirror,
			        [row[@"method"] intValue], [row[@"diffuseFlags"] unsignedIntValue], [row[@"mirrorFlags"] unsignedIntValue]);
			check(!spec->strict, "replayed frame runs the game's filter and ray-pipeline variant");
		}
	}
	d->frames++;
	rc->frames++;
	return result;
}

static int frameCount(Capture *c) {
	int n = (int)envNumber("GI_FRAMES", c->frames);
	return n > 0 ? n : c->frames;
}
static long long seedOverride(void) {
	return getenv("GI_SEED") ? atoll(getenv("GI_SEED")) : -1;
}

static void printChecks(const char *name, const RunCheck *rc) {
	printf("REPLAY_GAME capture=%s frames=%d filter_matched=%d/%d variant_matched=%d/%d grid_matched=%d/%d%s\n", name, rc->frames,
	       rc->methodsMatched, rc->compared, rc->variantsMatched, rc->compared, rc->gridsMatched, rc->frames,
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
	for (int f = 1; f < n && !cy.why[0]; f++) {
		if (!sameMatrix(p[f].view, p[0].view)) snprintf(cy.why, sizeof cy.why, "the view turned at frame %d", f);
		else if (!sameUnjittered(p[f].projection, p[0].projection)) snprintf(cy.why, sizeof cy.why, "the projection changed at frame %d", f);
		else if (memcmp(&p[f].grid, &p[0].grid, sizeof p[0].grid)) snprintf(cy.why, sizeof cy.why, "the camera moved at frame %d", f);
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
static int modeStages(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	uint32_t tries = (getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0) << 24;
	RunSpec spec = {0, tries, seedOverride(), false};
	RunCheck rc = {0};
	const int frames = frameCount(&c), warm = (int)envNumber("GI_WARMUP", 16);
	enum { TOTAL, TRACE, DISTANT, DENOISE, COMPOSE, BUILDS, COLUMNS };
	const char *names[COLUMNS] = {"GI", "trace", "distant", "denoise", "compose", "builds"};
	float *v = calloc((size_t)frames * COLUMNS, sizeof(float));
	int n = 0;
	Side side;
	sideOpen(r, &side, NULL, nil);
	mc_gi_timing_enable(1);
	for (int f = 0; f < frames; f++) @autoreleasepool {
		// (off and on again: each frame's times replace the smoothed ones, so each frame is read alone)
		mc_gi_timing_enable(0);
		mc_gi_timing_enable(1);
		FrameResult result = sideFrame(r, &side, &c, f, &spec, &rc);
		frameRelease(&result);
		float t[GI_TIMING_VALUES] = {0};
		int got = 0;
		for (int tries = 0; tries < 2000 && (got = mc_gi_timing_read(t, GI_TIMING_VALUES)) == 0; tries++) usleep(100);
		if (f == 0) usleep(30000); // the clock calibration needs 20 ms between two samples
		if (got <= 0 || f < warm || t[GI_TIMING_TOTAL] <= 0) continue;
		float row[COLUMNS] = {t[GI_TIMING_TOTAL], t[GI_TIMING_TRACE], t[GI_TIMING_DISTANT], t[GI_TIMING_DENOISE], t[GI_TIMING_COMPOSE], t[GI_TIMING_BUILDS]};
		if (getenv("GI_STAGE_PRINT"))
			printf("STAGES frame=%d GI %.3f trace %.3f distant %.3f denoise %.3f compose %.3f builds %.3f\n", f, row[0], row[1], row[2], row[3], row[4], row[5]);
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
	bool ok = metricsCompare(&m, pass, identical);
	metricsClose(&m);
	return ok;
}
static int modeCompare(Replay *r, NSString *dir) {
	Capture c;
	captureOpen(&c, dir);
	uint32_t mask = getenv("GI_TRY") ? (uint32_t)atoi(getenv("GI_TRY")) & 255 : 0;
	check(mask != 0 || r->sourceB, "compare needs GI_TRY=<mask> or GI_SHADERS_B=<shaders>");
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
			RunSpec spec = {255u << 24, tries[k] << 24, first + (long long)seed * runFrames, false, cy.loop, &cy.across, true};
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
// rising one, GI_STEADY_SKY (default ramp:0.002, a dawn as fast as the indoor capture's), over frames 257-768 (the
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

int main(int argc, char **argv) {
	@autoreleasepool {
		check(argc > 2, "replay <shaders> <capture> [run|compare|check|cycle|usable|specks|trend|steady|noise] | roundtrip [captures...] | write <scene> <dir>");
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
		if (!strcmp(what, "stages")) return modeStages(&r, dir);
		check(!strcmp(what, "run"), "mode: run, compare, check, cycle, usable, specks, trend, steady, noise or stages");
		return modeRun(&r, dir);
	}
}
