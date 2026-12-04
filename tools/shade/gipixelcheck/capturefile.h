// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Reads the files of a GI test capture (metal/src/main/native/mcgicaptureformat.h). Any mismatch of magic, version
// or structure sizes stops the replay: a capture is replayed exactly or not at all.
#import "../../../metal/src/main/native/mcgicaptureformat.h"

// One file's records in order: tag and decoded payload.
typedef struct {
	NSArray<NSNumber *> *tags;
	NSArray<NSData *> *payloads;
} CaptureFile;

static void captureFail(NSString *path, NSString *why) {
	check(0, [NSString stringWithFormat:@"%@: %@", path.lastPathComponent, why].UTF8String);
}
static CaptureFile captureRead(NSString *path, uint32_t kind) {
	NSError *error = nil;
	NSData *file = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:&error];
	if (!file) captureFail(path, error.localizedDescription ?: @"missing");
	const uint8_t *at = file.bytes, *end = at + file.length;
	GiCaptureHeader h;
	if (file.length < sizeof h) captureFail(path, @"truncated header");
	memcpy(&h, at, sizeof h);
	at += sizeof h;
	if (h.magic != GI_CAPTURE_MAGIC) captureFail(path, @"not a GI capture file");
	if (h.version != GI_CAPTURE_VERSION)
		captureFail(path, [NSString stringWithFormat:@"capture format version %u, this replay reads version %u: capture again with "
		                                             @"the current mod, or replay with the tool from the commit that wrote it",
		                                             h.version, GI_CAPTURE_VERSION]);
	uint32_t abi[8];
	giCaptureAbi(abi);
	if (memcmp(abi, h.abi, sizeof abi)) captureFail(path, @"structure sizes differ from this build (GiCell, GiPixelParams, ...)");
	if (h.kind != kind) captureFail(path, @"unexpected file kind");
	NSMutableArray *tags = [NSMutableArray array], *payloads = [NSMutableArray array];
	while (at < end) {
		GiCaptureRecord r;
		if ((size_t)(end - at) < sizeof r) captureFail(path, @"truncated record");
		memcpy(&r, at, sizeof r);
		at += sizeof r;
		if ((uint64_t)(end - at) < r.stored) captureFail(path, @"truncated payload");
		NSMutableData *payload = [NSMutableData dataWithLength:r.size];
		uint32_t element = r.codec >> 8 & 255;
		if ((r.codec & 255) == GI_CODEC_NONE) {
			if (r.stored != r.size) captureFail(path, @"stored record size mismatch");
			memcpy(payload.mutableBytes, at, r.size);
		} else {
			uint8_t *decoded = element > 1 ? malloc(r.size) : payload.mutableBytes;
			size_t n = compression_decode_buffer(decoded, r.size, at, r.stored, NULL, giCaptureAlgorithm(r.codec));
			if (n != r.size) captureFail(path, @"corrupt compressed record");
			if (element > 1) {
				giCaptureShuffle(payload.mutableBytes, decoded, r.size, element, false);
				free(decoded);
			}
		}
		at += r.stored;
		[tags addObject:@(r.tag)];
		[payloads addObject:payload];
	}
	return (CaptureFile){tags, payloads};
}
static NSData *captureRecord(CaptureFile f, uint32_t tag) {
	for (NSUInteger i = 0; i < f.tags.count; i++)
		if (f.tags[i].unsignedIntValue == tag) return f.payloads[i];
	return nil;
}
