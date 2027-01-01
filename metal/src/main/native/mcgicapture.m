// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI test capture (mcgicapture.h, format in mcgicaptureformat.h). The render thread only retains immutable scene
// buffers and encodes copies into the frame's own command buffer, after everything that wrote the inputs and
// before the resolve reads them. Compression and file writes run on a background queue once the GPU is done.
#import "mcgicapture.h"
#import "mcgicaptureformat.h"
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#include "mcgicells.h"
#pragma clang diagnostic pop
#include <stdatomic.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

extern id<MTLBuffer> mc_shade_gpu_buffer(void);
extern id<MTLBuffer> mc_dl_frame_buffer(void);
extern id<MTLTexture> mc_gi_atmosphere(void);
extern id<MTLTexture> mc_gi_cloud_dome(void);
extern const void *mco_gi_plant_sway(void);
extern id<MTLCommandBuffer> mc_frame_cmd(Enc *e);

volatile int giCaptureArmed;
uint32_t giCaptureNotes[GI_NOTES] = {0, ~0u, ~0u};
GiCaptureTrace giCaptureTrace;

enum { GI_CAP_FAILED = -1, GI_CAP_IDLE, GI_CAP_ARMED, GI_CAP_CAPTURING, GI_CAP_WRITING, GI_CAP_DONE };
// Readback bytes waiting for the writer before the render thread waits, and the number of frames compressed at
// once: about 1.5 GB of shared buffers plus three times a frame's largest texture per worker.
#define GI_CAP_BUDGET (1536ll << 20)
#define GI_CAP_WORKERS 4
#define GI_SWAY_BYTES 240 // OWN_SWAY_BYTES' first 240 in mcown.m (the replay needs no plantMotion step)

typedef struct {
	char directory[1024];
	NSString *notes;
	int frames, options, captured, recorded;
	_Atomic int state, failures;
	_Atomic long long pending, rawBytes, storedBytes;
	dispatch_queue_t io;
	dispatch_group_t group;
	dispatch_semaphore_t workers;
	NSMutableArray *scenes, *materials, *fars, *skins, *rows, *problems;
	uint64_t started, lastHook, finished;
	double hookMs, hookMaxMs, stallMs;
	char message[1100];
} GiCapture;
static GiCapture cap;

static void capProblem(NSString *text, bool fatal) {
	@synchronized(cap.problems) { [cap.problems addObject:text]; }
	if (fatal) atomic_fetch_add(&cap.failures, 1);
	fprintf(stderr, "[mcopt] GI capture: %s\n", text.UTF8String);
}

typedef struct {
	FILE *file;
	uint32_t codec;
	bool ok;
	long long raw, stored;
} GiCapWriter;
static NSString *capPath(NSString *name) {
	return [[NSString stringWithUTF8String:cap.directory] stringByAppendingPathComponent:name];
}
static bool capOpen(GiCapWriter *w, NSString *name, uint32_t kind) {
	w->codec = (cap.options & 3) == 1 ? GI_CODEC_NONE : (cap.options & 3) == 2 ? GI_CODEC_LZFSE : GI_CODEC_LZ4;
	w->file = fopen(capPath(name).fileSystemRepresentation, "wb");
	GiCaptureHeader h = {GI_CAPTURE_MAGIC, GI_CAPTURE_VERSION, kind, 0, {0}};
	giCaptureAbi(h.abi);
	w->ok = w->file && fwrite(&h, sizeof h, 1, w->file) == 1;
	w->stored = sizeof h;
	return w->ok;
}
static void capRecord(GiCapWriter *w, uint32_t tag, const void *bytes, size_t size, uint32_t element) {
	if (!w->ok) return;
	GiCaptureRecord r = {tag, GI_CODEC_NONE, size, size};
	const void *out = bytes;
	uint8_t *shuffled = NULL, *packed = NULL;
	if (w->codec != GI_CODEC_NONE && size >= 64) {
		const uint8_t *source = bytes;
		if (element > 1 && (shuffled = malloc(size))) {
			giCaptureShuffle(shuffled, bytes, size, element, true);
			source = shuffled;
		} else element = 1;
		packed = malloc(size);
		size_t n = packed ? compression_encode_buffer(packed, size, source, size, NULL, giCaptureAlgorithm(w->codec)) : 0;
		if (n > 0 && n < size) {
			r.codec = w->codec | (element > 1 ? element << 8 : 0);
			r.stored = n;
			out = packed;
		}
	}
	w->ok = fwrite(&r, sizeof r, 1, w->file) == 1 && (!r.stored || fwrite(out, r.stored, 1, w->file) == 1);
	w->raw += size;
	w->stored += sizeof r + r.stored;
	free(packed);
	free(shuffled);
}
static void capClose(GiCapWriter *w, NSString *name) {
	if (w->file && fclose(w->file) != 0) w->ok = false;
	atomic_fetch_add(&cap.rawBytes, w->raw);
	atomic_fetch_add(&cap.storedBytes, w->stored);
	if (!w->ok) capProblem([NSString stringWithFormat:@"could not write %@", name], true);
}
// records: {tag, NSData or MTLBuffer, element}
static void capWriteRecords(NSString *name, uint32_t kind, NSArray *records) {
	GiCapWriter w = {0};
	if (capOpen(&w, name, kind))
		for (NSArray *r in records) {
			id o = r[1];
			bool buffer = [o conformsToProtocol:@protocol(MTLBuffer)];
			capRecord(&w, [r[0] unsignedIntValue], buffer ? [(id<MTLBuffer>)o contents] : [(NSData *)o bytes],
			          buffer ? [(id<MTLBuffer>)o length] : [(NSData *)o length], [r[2] unsignedIntValue]);
		}
	capClose(&w, name);
}
static NSArray *capItem(uint32_t tag, id object, uint32_t element) {
	return @[@(tag), object, @(element)];
}

static uint32_t capTexelBytes(MTLPixelFormat f, uint32_t *element, MTLBlitOption *option) {
	*option = MTLBlitOptionNone;
	switch (f) {
		case MTLPixelFormatR8Unorm: *element = 1; return 1;
		case MTLPixelFormatRG8Unorm: *element = 1; return 2;
		case MTLPixelFormatR16Float: *element = 2; return 2;
		case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm:
		case MTLPixelFormatBGRA8Unorm_sRGB: *element = 1; return 4;
		case MTLPixelFormatRG16Float: *element = 2; return 4;
		case MTLPixelFormatR32Float: case MTLPixelFormatR32Uint: case MTLPixelFormatDepth32Float: case MTLPixelFormatRGB10A2Unorm:
		case MTLPixelFormatRG11B10Float: *element = 4; return 4;
		case MTLPixelFormatDepth32Float_Stencil8: *element = 4; *option = MTLBlitOptionDepthFromDepthStencil; return 4;
		case MTLPixelFormatRGBA16Float: *element = 2; return 8;
		case MTLPixelFormatRG32Float: *element = 4; return 8;
		case MTLPixelFormatRGBA32Float: case MTLPixelFormatRGBA32Uint: *element = 4; return 16;
		default: return 0;
	}
}
// Level 0 from the origin into a new shared buffer: a GiCaptureTexture, then tight rows.
static id<MTLBuffer> capTexture(id<MTLBlitCommandEncoder> b, id<MTLTexture> t, NSUInteger w, NSUInteger h, long long *bytes) {
	if (!t) return nil;
	uint32_t element = 1;
	MTLBlitOption option;
	uint32_t bpp = capTexelBytes(t.pixelFormat, &element, &option);
	if (!bpp || t.storageMode == MTLStorageModeMemoryless || t.textureType != MTLTextureType2D || t.sampleCount != 1) {
		capProblem([NSString stringWithFormat:@"%@: texture format %d not captured", t.label, (int)t.pixelFormat], true);
		return nil;
	}
	w = MIN(w, t.width);
	h = MIN(h, t.height);
	size_t size = sizeof(GiCaptureTexture) + w * h * bpp;
	id<MTLBuffer> out = [[t.device newBufferWithLength:size options:MTLResourceStorageModeShared] autorelease];
	if (!out) {
		capProblem(@"out of memory for a texture copy", true);
		return nil;
	}
	*(GiCaptureTexture *)out.contents = (GiCaptureTexture){(uint32_t)t.pixelFormat, (uint32_t)w, (uint32_t)h, bpp,
	                                                       (uint32_t)t.width, (uint32_t)t.height, (uint32_t)option, element};
	[b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
	          toBuffer:out destinationOffset:sizeof(GiCaptureTexture) destinationBytesPerRow:w * bpp
	destinationBytesPerImage:w * h * bpp options:option];
	*bytes += size;
	return out;
}
// head bytes of zeros for the caller to fill, then a GPU copy of the source range.
static id<MTLBuffer> capBuffer(id<MTLBlitCommandEncoder> b, id<MTLBuffer> source, uint64_t offset, uint64_t size, size_t head,
                               long long *bytes) {
	size &= ~3ull; // blits move whole words; every captured buffer is a multiple of four
	id<MTLBuffer> out = [[source.device newBufferWithLength:MAX(4, head + size) options:MTLResourceStorageModeShared] autorelease];
	if (!out) {
		capProblem(@"out of memory for a buffer copy", true);
		return nil;
	}
	if (size) [b copyFromBuffer:source sourceOffset:offset toBuffer:out destinationOffset:head size:size];
	*bytes += head + size;
	return out;
}

static uint32_t capMaterials(GiScene *g) {
	for (NSUInteger i = 0; i < cap.materials.count; i++) {
		NSArray *m = cap.materials[i];
		if (m[0] == g->details && m[1] == g->texels && m[2] == ((id)g->modelRects ?: NSNull.null)) return (uint32_t)i;
	}
	NSArray *entry = @[g->details, g->texels, (id)g->modelRects ?: NSNull.null];
	uint32_t index = (uint32_t)cap.materials.count;
	[cap.materials addObject:entry];
	NSMutableArray *records = [NSMutableArray arrayWithObjects:capItem(GI_TAG('D', 'E', 'T', 'L'), g->details, 4),
	                                                           capItem(GI_TAG('T', 'E', 'X', 'L'), g->texels, 1), nil];
	if (g->modelRects) [records addObject:capItem(GI_TAG('M', 'O', 'D', 'L'), g->modelRects, 2)];
	NSString *name = [NSString stringWithFormat:@"materials-%03u.bin", index];
	dispatch_group_async(cap.group, cap.io, ^{ capWriteRecords(name, GI_CAPTURE_MATERIALS, records); });
	return index;
}

// The scene's own cell buffer is immutable once published and holds every section's cells exactly. Each section is
// stored as the palette the cache keeps, with the boxes from the cache.
static uint32_t capScene(GiState *gi) {
	GiScene *g = &gi->current;
	for (NSUInteger i = 0; i < cap.scenes.count; i++)
		if ([cap.scenes[i] unsignedLongLongValue] == g->serial) return (uint32_t)i;
	uint32_t index = (uint32_t)cap.scenes.count;
	[cap.scenes addObject:@(g->serial)];
	int n = g->params.info[0], side = n / 16, sections = side * side * side, missing = 0;
	NSMutableArray *boxes = [NSMutableArray arrayWithCapacity:sections];
	for (int i = 0; i < sections; i++) {
		const GiBox *b;
		int count = mc_gi_section_boxes(gi, i, &b);
		if (count < 0) missing++;
		[boxes addObject:count > 0 ? [NSData dataWithBytes:b length:count * sizeof(GiBox)] : [NSData data]];
	}
	if (missing)
		capProblem([NSString stringWithFormat:@"scene %u: the boxes of %d sections changed after publication and are left out",
		                                      index, missing], false);
	GiCaptureScene head = {g->serial, capMaterials(g), (uint32_t)n, (uint32_t)sections, (uint32_t)missing, g->changes, gi->emitterEdit};
	GiParams params = g->params;
	id<MTLBuffer> cells = g->cells;
	NSString *name = [NSString stringWithFormat:@"scene-%03u.bin", index];
	dispatch_group_async(cap.group, cap.io, ^{
		GiCapWriter w = {0};
		GiCell *section = malloc(4096 * sizeof(GiCell));
		if (section && capOpen(&w, name, GI_CAPTURE_SCENE)) {
			capRecord(&w, GI_TAG('S', 'C', 'N', 'I'), &head, sizeof head, 4);
			capRecord(&w, GI_TAG('P', 'A', 'R', 'M'), &params, sizeof params, 4);
			GiGrid grid = giGrid(cells.contents);
			for (int k = 0; k < sections; k++) {
				int sx = k % side, sy = k / side % side, sz = k / (side * side);
				for (int z = 0; z < 16; z++)
					for (int y = 0; y < 16; y++)
						for (int x = 0; x < 16; x++)
							section[x + 16 * (y + 16 * z)] = *giGridCell(grid, (uint32_t)(16 * sx + x + n * (16 * sy + y + n * (16 * sz + z))));
				GiSectionCells packed = {0};
				if (!giPackSection(&packed, section)) {
					w.ok = false;
					break;
				}
				NSData *box = boxes[k];
				GiCaptureSection sh = {params.worldOrigin[0] / 16 + sx, params.worldOrigin[1] / 16 + sy, params.worldOrigin[2] / 16 + sz,
				                       packed.count, packed.indices != NULL, (uint32_t)(box.length / sizeof(GiBox))};
				NSMutableData *payload = [NSMutableData dataWithBytes:&sh length:sizeof sh];
				[payload appendBytes:packed.materials length:packed.count * sizeof(GiCell)];
				if (packed.indices) [payload appendBytes:packed.indices length:4096 * sizeof(uint16_t)];
				[payload appendData:box];
				capRecord(&w, GI_TAG('S', 'E', 'C', 'T'), payload.bytes, payload.length, 4);
				free(packed.materials);
				free(packed.indices);
			}
		}
		free(section);
		capClose(&w, name);
	});
	return index;
}

static uint32_t capFar(GiFarState *far) {
	const GiFarScene *scene = mc_fargi_scene(far);
	NSData *cells = mc_fargi_cells(far);
	if (!scene || !cells) return UINT32_MAX;
	for (NSUInteger i = 0; i < cap.fars.count; i++)
		if (cap.fars[i] == cells) return (uint32_t)i;
	uint32_t index = (uint32_t)cap.fars.count;
	[cap.fars addObject:cells];
	GiCaptureFar head = {scene->worldX, scene->worldZ, scene->side, 0};
	NSArray *records = @[capItem(GI_TAG('F', 'A', 'R', 'I'), [NSData dataWithBytes:&head length:sizeof head], 4),
	                     capItem(GI_TAG('F', 'A', 'R', 'C'), cells, 4)];
	NSString *name = [NSString stringWithFormat:@"far-%03u.bin", index];
	dispatch_group_async(cap.group, cap.io, ^{ capWriteRecords(name, GI_CAPTURE_FAR, records); });
	return index;
}

// Bit names of GI_RAY_* (mcgipixel.m), for people reading the manifest; the number is what the replay compares.
// The GI_RAY_* names (mcgipixel.m), all 64 bits; bits without a name print as bitN.
static NSString *capVariantName64(uint64_t flags) {
	static const char *names[38] = {"apertures", "distant", "lightMemory", "bounceReuse", "mirrorHistory", "actors", "conductors", "mirrorHits",
	                                "mirrorPoints", "reuse", "lightPaths", "secondary", "youngSkip", "singlePath", "preparedReceiver", "liveSolar",
	                                "noAbsorbers", "secondPair", "manyLights", "reflectPlayer", "surfacePaths", "materials", "dimensions",
	                                "reservoirs", "lookCloudSun", "refractLight", 0, "reflectActors", "leafLight", "youngPaths", "entityLights", 0,
	                                "lightCache", "lightCacheBounce", "bounceSplit", "bouncePass", "actorShade", "playerFeet"};
	NSMutableArray *parts = [NSMutableArray array];
	for (int i = 0; i < 64; i++)
		if (flags & (1ull << i)) [parts addObject:i < 38 && names[i] ? @(names[i]) : [NSString stringWithFormat:@"bit%d", i]];
	return parts.count ? [parts componentsJoinedByString:@"|"] : @"base";
}
static NSString *capVariantName(uint32_t flags) {
	return flags == ~0u ? @"none" : capVariantName64(flags);
}
// The trace's record of the frame (giCaptureTrace) as the manifest row's "dispatch", "switches" and "state".
static void capTraceRow(NSMutableDictionary *row, const GiCaptureTrace *t) {
	if (!t->ran) return;
	NSMutableDictionary *dispatch = [NSMutableDictionary dictionary];
	const uint64_t flags[4] = {t->diffuse, t->direct, t->bounce, t->reuse};
	NSString *const names[4] = {@"diffuse", @"direct", @"bounce", @"reuse"};
	for (int i = 0; i < 4; i++)
		if (i == 0 || flags[i]) dispatch[names[i]] = @{@"flags": @(flags[i]), @"variant": capVariantName64(flags[i])};
	row[@"dispatch"] = dispatch;
	row[@"switches"] = @{
		@"lightCache": @(t->lightCache),
		@"cacheTune": @[@(t->cacheSpacing), @(t->cacheConfident), @(t->cacheRefresh)],
		@"bounceCycle": @(t->bounceCycle),
		@"youngPaths": @(t->youngPaths),
		@"youngBudget": @(t->youngBudget),
		@"entityShade": @(t->entityShade),
		@"playerFeet": @(t->playerFeet),
	};
	row[@"state"] = @{
		@"cacheLive": @(t->cacheLive),
		@"lattice": @(t->bounce != 0),
		@"bounceTurn": @(t->bounceTurn),
		@"youngSchedule": @(t->youngSchedule),
		@"youngLane": @(t->youngLane),
		@"sceneSerial": @(t->sceneSerial),
	};
}

static void capReset(void) {
	[cap.notes release];
	[cap.scenes release];
	[cap.materials release];
	[cap.fars release];
	[cap.skins release];
	[cap.rows release];
	[cap.problems release];
	if (cap.group) dispatch_release(cap.group);
	dispatch_queue_t io = cap.io;
	dispatch_semaphore_t workers = cap.workers;
	memset(&cap, 0, sizeof cap);
	cap.io = io;
	cap.workers = workers;
}

static void capFinish(void) {
	giCaptureArmed = 0;
	cap.finished = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	atomic_store(&cap.state, GI_CAP_WRITING);
	dispatch_group_notify(cap.group, cap.io, ^{
		@autoreleasepool {
			uint32_t abi[8];
			giCaptureAbi(abi);
			NSMutableArray *abiList = [NSMutableArray array];
			for (int i = 0; i < 8; i++) [abiList addObject:@(abi[i])];
			id game = cap.notes ? [NSJSONSerialization JSONObjectWithData:[cap.notes dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL] : nil;
			double wall = (cap.finished - cap.started) * 1e-9, total = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - cap.started) * 1e-9;
			bool complete = !atomic_load(&cap.failures) && cap.captured == cap.frames && cap.recorded == cap.frames;
			NSDictionary *manifest = @{
				@"format": @"mcopt GI test capture",
				@"version": @(GI_CAPTURE_VERSION),
				@"abi": abiList,
				@"complete": @(complete),
				@"frames": @(cap.captured),
				@"requestedFrames": @(cap.frames),
				@"codec": (cap.options & 3) == 1 ? @"none" : (cap.options & 3) == 2 ? @"lzfse" : @"lz4",
				@"sceneColour": @(!(cap.options & 4)),
				@"scenes": @(cap.scenes.count),
				@"distantScenes": @(cap.fars.count),
				@"game": game ?: (cap.notes ?: (id)NSNull.null),
				@"frame": cap.rows,
				@"bytes": @{@"raw": @(atomic_load(&cap.rawBytes)), @"stored": @(atomic_load(&cap.storedBytes))},
				@"timing": @{@"captureSeconds": @(wall), @"untilWrittenSeconds": @(total), @"hookMeanMs": @(cap.captured ? cap.hookMs / cap.captured : 0),
				             @"hookMaxMs": @(cap.hookMaxMs), @"renderStallMs": @(cap.stallMs)},
				@"problems": cap.problems,
			};
			NSError *error = nil;
			NSData *json = [NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:&error];
			if (!json || ![json writeToFile:capPath(@"manifest.json") atomically:YES])
				capProblem([NSString stringWithFormat:@"could not write manifest.json: %@", error.localizedDescription], true);
			int failures = atomic_load(&cap.failures);
			NSString *name = [NSString stringWithUTF8String:cap.directory].lastPathComponent;
			if (failures) {
				NSString *first;
				@synchronized(cap.problems) { first = cap.problems.firstObject ?: @"unknown"; }
				snprintf(cap.message, sizeof cap.message, "%s: %s", name.UTF8String, first.UTF8String);
			} else
				snprintf(cap.message, sizeof cap.message, "%s", cap.directory);
			fprintf(stderr, "[mcopt] GI capture %s: %d frames, %.1f MB stored (%.1f MB raw), %.2f s capturing, %.2f s until written, render stall %.0f ms\n",
			        failures ? "failed" : "written", cap.captured, atomic_load(&cap.storedBytes) / 1048576.0, atomic_load(&cap.rawBytes) / 1048576.0,
			        wall, total, cap.stallMs);
			atomic_store(&cap.state, failures ? GI_CAP_FAILED : GI_CAP_DONE);
		}
	});
}

int mc_gicap_begin(const char *directory, const char *notes, int frames, int options) {
	if (atomic_load(&cap.state) != GI_CAP_IDLE || !directory || frames < 1 || frames > 100000 || strlen(directory) >= sizeof cap.directory)
		return 0;
	@autoreleasepool {
		NSString *path = [NSString stringWithUTF8String:directory];
		if (![NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL])
			return 0;
	}
	capReset();
	if (!cap.io) {
		cap.io = dispatch_queue_create("mcopt.gi.capture", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_UTILITY, 0));
		cap.workers = dispatch_semaphore_create(GI_CAP_WORKERS);
	}
	snprintf(cap.directory, sizeof cap.directory, "%s", directory);
	cap.notes = notes ? [[NSString alloc] initWithUTF8String:notes] : nil;
	cap.frames = frames;
	cap.options = options;
	cap.group = dispatch_group_create();
	cap.scenes = [NSMutableArray new];
	cap.materials = [NSMutableArray new];
	cap.fars = [NSMutableArray new];
	cap.skins = [NSMutableArray new];
	cap.rows = [NSMutableArray new];
	cap.problems = [NSMutableArray new];
	atomic_store(&cap.state, GI_CAP_ARMED);
	giCaptureArmed = 1;
	return 1;
}

int mc_gicap_poll(char *message, int size) {
	int state = atomic_load(&cap.state);
	uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	// The world stopped resolving before the frame after the last one reported its outcome.
	if (state == GI_CAP_CAPTURING && cap.captured == cap.frames && now - cap.lastHook > 2000000000ull) {
		@autoreleasepool { capFinish(); }
		state = GI_CAP_WRITING;
	}
	if (message && size > 0) {
		if (state == GI_CAP_CAPTURING) snprintf(message, size, "%d/%d", cap.captured, cap.frames);
		else if (state == GI_CAP_DONE || state == GI_CAP_FAILED) snprintf(message, size, "%s", cap.message);
		else message[0] = 0;
	}
	if (state == GI_CAP_DONE || state == GI_CAP_FAILED) {
		@autoreleasepool { capReset(); }
		return state == GI_CAP_DONE ? 4 : -1;
	}
	return state;
}

void mc_gicap_stop(void) {
	int state = atomic_load(&cap.state);
	if (state == GI_CAP_ARMED) {
		giCaptureArmed = 0;
		@autoreleasepool { capReset(); }
	} else if (state == GI_CAP_CAPTURING) {
		capProblem([NSString stringWithFormat:@"stopped after %d of %d frames", cap.captured, cap.frames], false);
		@autoreleasepool { capFinish(); }
	}
}

void mc_gicap_resolve(const GiCaptureInputs *in) {
	int state = atomic_load(&cap.state);
	if (state != GI_CAP_ARMED && state != GI_CAP_CAPTURING) return;
	@autoreleasepool {
		uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		if (state == GI_CAP_ARMED) {
			atomic_store(&cap.state, GI_CAP_CAPTURING);
			cap.started = start;
		}
		// The previous frame has run by now: what it chose and returned.
		if (cap.recorded < cap.captured) {
			NSMutableDictionary *row = cap.rows[cap.recorded++];
			row[@"method"] = @(in->lastMethod);
			row[@"diffuseFlags"] = @(giCaptureNotes[GI_NOTE_DIFFUSE]);
			row[@"diffuseVariant"] = capVariantName(giCaptureNotes[GI_NOTE_DIFFUSE]);
			row[@"mirrorFlags"] = @(giCaptureNotes[GI_NOTE_MIRROR]);
			row[@"mirrorVariant"] = capVariantName(giCaptureNotes[GI_NOTE_MIRROR]);
			capTraceRow(row, &giCaptureTrace);
		}
		giCaptureNotes[GI_NOTE_DIFFUSE] = giCaptureNotes[GI_NOTE_MIRROR] = ~0u;
		memset(&giCaptureTrace, 0, sizeof giCaptureTrace);
		cap.lastHook = start;
		if (cap.captured == cap.frames) {
			capFinish();
			return;
		}
		const GiPixelParams *p = in->params;
		int w = in->renderW, h = in->renderH;
		// Wait for the writer rather than hold more than the budget in readback buffers.
		long long estimate = (long long)w * h * 32;
		while (atomic_load(&cap.pending) > 0 && atomic_load(&cap.pending) + estimate > GI_CAP_BUDGET && !atomic_load(&cap.failures))
			usleep(500);
		uint64_t waited = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
		cap.stallMs += (waited - start) * 1e-6;

		uint32_t frame = cap.captured;
		GiCaptureFrameInfo info = {frame, capScene(in->gi), capFar(in->far), 0, in->allocW, in->allocH, w, h, in->numerator,
		                           in->denominator, (int32_t)giCaptureNotes[GI_NOTE_ALLOCATION], 0, in->traceW, in->traceH, 0, 0};
		if (info.far == UINT32_MAX) info.flags |= GI_FRAME_NO_FAR;
		NSMutableArray *records = [NSMutableArray array];
		[records addObject:capItem(GI_TAG('P', 'R', 'M', 'S'), [NSData dataWithBytes:p length:sizeof *p], 4)];
		const void *sway = mco_gi_plant_sway();
		if (sway) {
			info.flags |= GI_FRAME_SWAY;
			[records addObject:capItem(GI_TAG('S', 'W', 'A', 'Y'), [NSData dataWithBytes:sway length:GI_SWAY_BYTES], 4)];
		}
		id<MTLCommandBuffer> cb = mc_frame_cmd(in->enc);
		id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
		b.label = @"GI test capture";
		long long bytes = 0;
		id<MTLBuffer> gpu = mc_shade_gpu_buffer(), moving = p->moving.w > 0 ? mc_dl_frame_buffer() : nil;
		id o;
		if (gpu && (o = capBuffer(b, gpu, 0, gpu.length, 0, &bytes))) [records addObject:capItem(GI_TAG('S', 'G', 'P', 'U'), o, 4)];
		if (moving && (o = capBuffer(b, moving, 0, moving.length, 0, &bytes))) [records addObject:capItem(GI_TAG('M', 'O', 'V', 'E'), o, 4)];
		if (p->environment.w > 0) {
			id<MTLTexture> lut = mc_gi_atmosphere(), dome = p->environment.z > 0 ? mc_gi_cloud_dome() : nil;
			if (lut && (o = capTexture(b, lut, lut.width, lut.height, &bytes))) [records addObject:capItem(GI_TAG('A', 'T', 'M', 'O'), o, ((GiCaptureTexture *)[o contents])->element)];
			if (dome && (o = capTexture(b, dome, dome.width, dome.height, &bytes))) [records addObject:capItem(GI_TAG('D', 'O', 'M', 'E'), o, ((GiCaptureTexture *)[o contents])->element)];
		}
		if (in->actors) {
			info.flags |= GI_FRAME_ACTORS;
			uint32_t count = giActorsCount(in->actors);
			for (uint32_t i = 0; i < count; i++) {
				id<MTLBuffer> vertices;
				id<MTLTexture> skin;
				uint64_t offset;
				GiCaptureActor actor = {0};
				if (!giActorsInput(in->actors, i, &vertices, &offset, &actor.quads, &actor.stride, &actor.uv, &actor.color, &skin, &actor.alpha))
					continue;
				NSUInteger known = [cap.skins indexOfObjectIdenticalTo:skin];
				if (known == NSNotFound) {
					known = cap.skins.count;
					[cap.skins addObject:skin];
					if ((o = capTexture(b, skin, skin.width, skin.height, &bytes))) [records addObject:capItem(GI_TAG('S', 'K', 'I', 'N'), o, 1)];
				}
				actor.skin = (uint32_t)known;
				if ((o = capBuffer(b, vertices, offset, (uint64_t)actor.quads * 4 * actor.stride, sizeof actor, &bytes))) {
					memcpy([o contents], &actor, sizeof actor);
					[records addObject:capItem(GI_TAG('A', 'C', 'T', 'R'), o, 4)];
					info.actors++;
				}
			}
		}
		info.skins = (int32_t)cap.skins.count;
		const uint32_t tags[] = {GI_TAG('C', 'O', 'L', 'R'), GI_TAG('D', 'P', 'T', 'H'), GI_TAG('M', 'A', 'T', 'L'), GI_TAG('R', 'D', 'P', 'T'), GI_TAG('R', 'E', 'P', 'L')};
		id<MTLTexture> textures[] = {(cap.options & 4) ? nil : in->scene, in->depth, in->material, in->rasterDepth, in->replaced};
		for (int i = 0; i < 5; i++)
			if (textures[i] && (o = capTexture(b, textures[i], w, h, &bytes)))
				[records addObject:capItem(tags[i], o, ((GiCaptureTexture *)[o contents])->element)];
		if (textures[0]) info.flags |= GI_FRAME_COLOR;
		[b endEncoding];
		[records insertObject:capItem(GI_TAG('I', 'N', 'F', 'O'), [NSData dataWithBytes:&info length:sizeof info], 4) atIndex:0];

		[cap.rows addObject:[NSMutableDictionary dictionaryWithDictionary:@{
			@"file": [NSString stringWithFormat:@"frame-%04u.bin", frame],
			@"scene": @(info.scene),
			@"far": info.far == UINT32_MAX ? (id)NSNull.null : @(info.far),
			@"sequence": @(p->control.z),
			@"reset": @(p->control.w),
			@"tries": [NSString stringWithFormat:@"0x%x", p->control.x >> 24],
			@"render": @[@(w), @(h)],
			@"allocation": @[@(in->allocW), @(in->allocH)],
			@"trace": @[@(in->traceW), @(in->traceH)],
			@"scale": [NSString stringWithFormat:@"%d/%d", in->numerator, in->denominator],
			@"allocationFlags": @(info.allocationFlags),
			@"actors": @(info.actors),
			// The camera in scene-local blocks (grid.xyz is the scene origin relative to the camera).
			@"cameraInScene": @[@(-p->grid.x), @(-p->grid.y), @(-p->grid.z)],
		}]];
		cap.captured++;
		atomic_fetch_add(&cap.pending, bytes);
		NSString *name = [NSString stringWithFormat:@"frame-%04u.bin", frame];
		// Entered now, so the manifest waits for a frame whose GPU work has not finished yet.
		dispatch_group_t group = cap.group;
		dispatch_group_enter(group);
		[cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
			bool ok = done.status == MTLCommandBufferStatusCompleted;
			dispatch_async(cap.io, ^{
				dispatch_semaphore_wait(cap.workers, DISPATCH_TIME_FOREVER);
				@autoreleasepool {
					if (ok) capWriteRecords(name, GI_CAPTURE_FRAME, records);
					else capProblem([NSString stringWithFormat:@"%@: the frame's command buffer failed", name], true);
				}
				dispatch_semaphore_signal(cap.workers);
				atomic_fetch_sub(&cap.pending, bytes);
				dispatch_group_leave(group);
			});
		}];
		double ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - waited) * 1e-6;
		cap.hookMs += ms;
		cap.hookMaxMs = MAX(cap.hookMaxMs, ms);
	}
}
