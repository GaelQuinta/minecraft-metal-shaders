// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
// The GPU half of the Glowing ores volume check (run.sh): does what Scenario.java, the Java half, writes on its standard input.
// Scenario plays ColorLights' part around the mod's own OreVolume; this half floods each frame's update with the real
// shade_cl_ore of colorlight.metal, bound as mcdynlight.m binds it, and
//   - compares the volume, wherever the shading can read it, with a flood of the whole box (C records);
//   - holds it against the first flood's rule, which Scenario runs itself on the same blocks (X records): the look to keep;
//   - asks the shading itself, shadeOreLightAt through probe.metal, where its light is whole and where it ends, and checks
//     that it returns each lit cell's own value at that cell's place (P records);
//   - times updates on the GPU (T records: medians of 31 on a volume of their own).
// Nothing of the volume is copied here: its size and steps come with each update, the kernel and the shading are compiled from
// the text Scenario sends, the shading's reach is read from the shader (ore_probe_ends). H alone is a copy: ShadeColorLights'
// 96 bytes, of which the flood reads the fine window and the shading the strength.
// A pass: every line starts with OK (or GPU, a timing) and the last one is "orevolume: ALL OK".
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int fineMin[4], fineDim[4], coarseMin[4], coarseDim[4]; float tune[4], ore[4]; } H;
typedef struct { int block[4]; float fract[4]; } Camera;

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLComputePipelineState> orePso, endsPso, lightPso;
static id<MTLBuffer> ids, upd;
static id<MTLTexture> inc, ref, own, staging, uniform;
static H header;
static int win[3], last[8], size[3], steps, failed, silent, silentBad;
static float endXZ, endY;

static int get(void) {
	int v;
	if (fread(&v, 4, 1, stdin) != 1) { printf("FAIL the scenario ended in the middle of a record\n"); exit(1); }
	return v;
}
static char *text(void) {
	int n = get();
	char *s = malloc((size_t) n + 1);
	if (n && fread(s, 1, (size_t) n, stdin) != (size_t) n) { printf("FAIL the scenario ended in the middle of a text\n"); exit(1); }
	s[n] = 0;
	return s;
}
static void say(int ok, const char *what) {
	printf("%s %s\n", ok ? "OK  " : "FAIL", what);
	if (!ok) failed++;
}
static int mod(int a, int m) { return ((a % m) + m) % m; }

static id<MTLComputePipelineState> pipeline(NSString *source, NSString *name) {
	NSError *e = nil;
	MTLCompileOptions *o = [MTLCompileOptions new];
	o.languageVersion = MTLLanguageVersion3_0;
	id<MTLLibrary> lib = [dev newLibraryWithSource:source options:o error:&e];
	if (!lib) { printf("FAIL compiling %s: %s\n", name.UTF8String, e.localizedDescription.UTF8String); exit(1); }
	id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&e];
	if (!p) { printf("FAIL %s: %s\n", name.UTF8String, e.localizedDescription.UTF8String); exit(1); }
	return p;
}
static id<MTLTexture> volume(MTLStorageMode mode) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor new];
	td.textureType = MTLTextureType3D;
	td.pixelFormat = MTLPixelFormatRGBA8Unorm;
	td.width = (NSUInteger) size[0];
	td.height = (NSUInteger) size[1];
	td.depth = (NSUInteger) size[2];
	td.storageMode = mode;
	td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	return [dev newTextureWithDescriptor:td];
}

// Floods an update's n regions into t, as mc_cl_frame does: the update's ints sit in a buffer at an offset that is a multiple of
// 4 only (in the game they follow the frame's slot entries). Returns the GPU's milliseconds.
static double flood(id<MTLTexture> t, const int *u, int n) {
	memcpy((char *) upd.contents + 4, u, (size_t) (8 + 6 * n) * 4);
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:orePso];
	[c setBytes:&header length:sizeof header atIndex:0];
	[c setBuffer:ids offset:0 atIndex:2];
	[c setBuffer:upd offset:4 atIndex:3];
	[c setTexture:t atIndex:0];
	for (uint32_t i = 0; i < (uint32_t) n; i++) {
		const int *r = u + 8 + 6 * i;
		for (uint32_t s = 0; s <= (uint32_t) u[6]; s++) {
			uint32_t a[2] = {s, i};
			[c setBytes:a length:8 atIndex:1];
			[c dispatchThreads:MTLSizeMake(s == 0 ? r[3] : (r[3] + 1) / 2, r[4], r[5]) threadsPerThreadgroup:MTLSizeMake(8, 8, 4)];
		}
	}
	[c endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	return (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
}
static void whole(id<MTLTexture> t) {
	int u[14];
	memcpy(u, last, sizeof last);
	memcpy(u + 8, last, 12);
	memcpy(u + 11, size, 12);
	flood(t, u, 1);
}
static uint8_t *readback(id<MTLTexture> t) {
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
	[b copyFromTexture:t toTexture:staging];
	[b endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	uint8_t *p = malloc((size_t) size[0] * size[1] * size[2] * 4);
	[staging getBytes:p bytesPerRow:size[0] * 4 bytesPerImage:size[0] * size[1] * 4 fromRegion:MTLRegionMake3D(0, 0, 0, size[0], size[1], size[2]) mipmapLevel:0 slice:0];
	return p;
}
static size_t texel(int x, int y, int z) {
	return (((size_t) mod(z, size[2]) * size[1] + mod(y, size[1])) * size[0] + mod(x, size[0])) * 4;
}
// How near to the eye a sample that reads cell d (counted from the eye's block) can be, along one axis: the linear filter reads
// a cell from up to 1.5 cells off its low corner, and the eye is anywhere in its block.
static double nearest(int d) { return fmax(0.0, abs(d) - 1.5); }

// The volume against a flood of the whole box, over the cells the shading can read from camera block cam.
static void compare(const char *label, const int *cam) {
	whole(ref);
	uint8_t *a = readback(inc), *b = readback(ref);
	long diff = 0, lit = 0, cells = 0;
	int worst = 0;
	for (int z = last[2]; z < last[2] + size[2]; z++) for (int y = last[1]; y < last[1] + size[1]; y++) for (int x = last[0]; x < last[0] + size[0]; x++) {
		if (hypot(nearest(x - cam[0]), nearest(z - cam[2])) >= endXZ || nearest(y - cam[1]) >= endY) continue;
		cells++;
		size_t i = texel(x, y, z);
		for (int k = 0; k < 4; k++) { // (alpha too: the nearest ore's count and kind, which the next update reads)
			int e = abs(a[i + k] - b[i + k]);
			if (k < 3 && b[i + k]) lit++;
			if (!e) continue;
			if (diff++ < 3) printf("     at %d,%d,%d (%d,%d,%d from the camera's block), channel %d: %d, the whole flood has %d\n", x, y, z, x - cam[0], y - cam[1], z - cam[2], k, a[i + k], b[i + k]);
			if (e > worst) worst = e;
		}
	}
	free(a);
	free(b);
	if (!label[0]) {
		silent++;
		if (diff) silentBad++;
		if (!diff) return;
	}
	char line[512];
	if (diff) snprintf(line, sizeof line, "%s: %ld channel values differ from the whole flood (worst %d/255)", label[0] ? label : "a compare of the flight", diff, worst);
	else snprintf(line, sizeof line, "%s: as the whole flood (%ld cells the shading reads, %ld lit values)", label, cells, lit);
	say(!diff, line);
}

// The volume against the first flood's rule (Scenario.reference: its light and a flag a cell of the box), over the cells the
// shading can read: the same light, within a level of 8 bits, where ores of one kind light a cell and nothing that dims
// light stands in their way; elsewhere up to the cut less, and nowhere more.
static void reference(const char *label, const int *box, const int *cam, int cut, const uint8_t *want) {
	if (memcmp(box, last, 12)) { say(0, "a reference for another box than the volume's"); return; }
	uint8_t *a = readback(inc);
	long one = 0, oneBad = 0, mixed = 0, mixedLess = 0, mixedBad = 0, dark = 0, shown = 0;
	int worstOne = 0, worstMixed = 0;
	const uint8_t *w = want;
	for (int z = last[2]; z < last[2] + size[2]; z++) for (int y = last[1]; y < last[1] + size[1]; y++) for (int x = last[0]; x < last[0] + size[0]; x++, w += 4) {
		if (hypot(nearest(x - cam[0]), nearest(z - cam[2])) >= endXZ || nearest(y - cam[1]) >= endY) continue;
		size_t i = texel(x, y, z);
		if (!(w[0] | w[1] | w[2])) {
			if (a[i] | a[i + 1] | a[i + 2]) {
				dark++;
				if (shown++ < 3) printf("     at %d,%d,%d: %d,%d,%d where the first flood's rule has no light\n", x, y, z, a[i], a[i + 1], a[i + 2]);
			}
			continue;
		}
		int bad = 0, less = 0;
		for (int k = 0; k < 3; k++) {
			int e = (int) w[k] - (int) a[i + k];
			if (w[3]) {
				if (abs(e) > worstOne) worstOne = abs(e);
				if (abs(e) > 1) bad = 1;
			} else {
				if (e > worstMixed) worstMixed = e;
				if (e > 1) less = 1;
				if (e > cut + 1 || e < -1) bad = 1;
			}
		}
		if (w[3]) { one++; oneBad += bad; } else { mixed++; mixedLess += less; mixedBad += bad; }
		if (bad && shown++ < 3) printf("     at %d,%d,%d (%s): %d,%d,%d, the first flood's rule has %d,%d,%d\n", x, y, z, w[3] ? "one kind of ore" : "several kinds, or dimmed", a[i], a[i + 1], a[i + 2], w[0], w[1], w[2]);
	}
	free(a);
	char line[768];
	snprintf(line, sizeof line, "%s, against the first flood's rule (%d steps, no cut): %ld cells lit by one kind of ore hold the same light (worst %d/255, %ld wrong); of %ld lit by several kinds or through what dims light, %ld are dimmer, by %d/255 at most (the cut is %d; %ld wrong); %ld lit where it is dark",
		label, steps - 1, one, worstOne, oneBad, mixed, mixedLess, worstMixed, cut, mixedBad, dark);
	say(one > 1000 && !oneBad && !mixedBad && !dark, line);
}

static float *lights(id<MTLTexture> t, const Camera *camera, const float *at, long n) {
	id<MTLBuffer> in = [dev newBufferWithBytes:at length:(NSUInteger) n * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> out = [dev newBufferWithLength:(NSUInteger) n * 16 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:lightPso];
	[c setBytes:&header length:sizeof header atIndex:0];
	[c setBytes:camera length:sizeof *camera atIndex:1];
	[c setBuffer:in offset:0 atIndex:2];
	[c setBuffer:out offset:0 atIndex:3];
	[c setTexture:t atIndex:0];
	[c dispatchThreads:MTLSizeMake((NSUInteger) n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[c endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	float *r = malloc((size_t) n * 16);
	memcpy(r, out.contents, (size_t) n * 16);
	return r;
}

// The shading from an eye at cam + fract: where its light is whole and where it ends (on a volume of ones), then each lit cell
// of the checked volume read back at its own place.
static void probe(const int *cam, const float *fract, const char *label) {
	Camera camera = {{cam[0], cam[1], cam[2], 0}, {fract[0], fract[1], fract[2], 0}};
	enum { DIRS = 6, PER = 8 };
	const float dir[DIRS][3] = {{1, 0, 0}, {-1, 0, 0}, {0, 0, 1}, {0.6f, 0, -0.8f}, {0, 1, 0}, {0, -1, 0}};
	int n = (int) ((fmax(endXZ, endY) + 4) * PER);
	float *at = calloc((size_t) DIRS * n * 4, 4);
	for (int d = 0; d < DIRS; d++) for (int i = 0; i < n; i++) for (int k = 0; k < 3; k++) at[(d * n + i) * 4 + k] = dir[d][k] * i / PER;
	float *l = lights(uniform, &camera, at, (long) DIRS * n);
	float gain = l[0], wholeTo[DIRS], goneAt[DIRS];
	int ok = gain > 0;
	for (int d = 0; d < DIRS; d++) {
		wholeTo[d] = goneAt[d] = -1;
		for (int i = 0; i < n; i++) {
			float v = l[(d * n + i) * 4] / gain;
			if (wholeTo[d] < 0 && v < 0.99999f) wholeTo[d] = (float) (i - 1) / PER;
			if (goneAt[d] < 0 && v <= 0) goneAt[d] = (float) i / PER;
			if (goneAt[d] >= 0 && v > 0) ok = 0; // (light again past its end)
		}
		// (within a sample's step: along the slanted direction the distance is a float's rounding off its mark)
		float end = d < 4 ? endXZ : endY, slack = 1.0f / PER + 0.001f;
		int axis = d < 4 ? 0 : 4;
		if (goneAt[d] < 0 || goneAt[d] > end + slack || fabsf(wholeTo[d] - wholeTo[axis]) > slack || fabsf(goneAt[d] - goneAt[axis]) > slack) ok = 0;
	}
	char line[512];
	snprintf(line, sizeof line, "%s: whole to %.1f blocks from the eye across and gone at %.1f (the volume is right to %.1f), up and down %.1f and %.1f (%.1f), the same in every direction",
		label, wholeTo[0], goneAt[0], endXZ, wholeTo[4], goneAt[4], endY);
	say(ok, line);
	free(at);
	free(l);

	uint8_t *v = readback(inc);
	long cells = (long) size[0] * size[1] * size[2], count = 0, bad = 0;
	at = malloc((size_t) cells * 16);
	size_t *where = malloc((size_t) cells * sizeof(size_t));
	for (int z = last[2]; z < last[2] + size[2]; z++) for (int y = last[1]; y < last[1] + size[1]; y++) for (int x = last[0]; x < last[0] + size[0]; x++) {
		size_t i = texel(x, y, z);
		if (!(v[i] | v[i + 1] | v[i + 2])) continue;
		float p[3] = {x + 0.5f - cam[0] - fract[0], y + 0.5f - cam[1] - fract[1], z + 0.5f - cam[2] - fract[2]};
		if (hypotf(p[0], p[2]) > wholeTo[0] - 1 || fabsf(p[1]) > wholeTo[4] - 1) continue;
		memcpy(at + count * 4, p, 12);
		at[count * 4 + 3] = 0;
		where[count++] = i;
	}
	l = lights(inc, &camera, at, count);
	float worst = 0;
	for (long i = 0; i < count; i++) for (int k = 0; k < 3; k++) {
		float e = fabsf(l[i * 4 + k] / gain * 255.0f - v[where[i] + k]);
		if (e > worst) worst = e;
		if (e > 1.5f) bad++;
	}
	snprintf(line, sizeof line, "%s: %ld lit cells where the light is whole, each read back at its own place (worst error %.2f/255, %ld wrong)", label, count, worst, bad);
	say(count > 1000 && !bad, line);
	free(at);
	free(where);
	free(l);
	free(v);
}

static double median(double *v, int n) {
	for (int i = 0; i < n; i++) for (int j = i + 1; j < n; j++) if (v[j] < v[i]) { double x = v[i]; v[i] = v[j]; v[j] = x; }
	return v[n / 2];
}

int main(void) {
	@autoreleasepool {
		dev = MTLCreateSystemDefaultDevice();
		queue = [dev newCommandQueue];
		upd = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
		header.ore[3] = 1;
		for (;;) {
			int op = getchar();
			if (op == EOF) { say(0, "the scenario ended early"); break; }
			if (op == 'Q') break;
			if (op == 'K') {
				char *s = text();
				orePso = pipeline([NSString stringWithUTF8String:s], @"shade_cl_ore");
				free(s);
			} else if (op == 'S') {
				char *s = text();
				endsPso = pipeline([NSString stringWithUTF8String:s], @"ore_probe_ends");
				lightPso = pipeline([NSString stringWithUTF8String:s], @"ore_probe_light");
				free(s);
				id<MTLBuffer> ends = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
				id<MTLCommandBuffer> cb = [queue commandBuffer];
				id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
				[c setComputePipelineState:endsPso];
				[c setBuffer:ends offset:0 atIndex:0];
				[c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
				[c endEncoding];
				[cb commit];
				[cb waitUntilCompleted];
				endXZ = ((float *) ends.contents)[0];
				endY = ((float *) ends.contents)[1];
			} else if (op == 'W') {
				for (int i = 0; i < 3; i++) header.fineDim[i] = win[i] = get();
				ids = [dev newBufferWithLength:(NSUInteger) win[0] * win[1] * win[2] * 4096 options:MTLResourceStorageModeShared];
			} else if (op == 'Z') {
				memset((char *) ids.contents + (size_t) get() * 4096, 0, 4096);
			} else if (op == 'I') {
				int slot = get();
				if (fread((char *) ids.contents + (size_t) slot * 4096, 1, 4096, stdin) != 4096) { say(0, "the scenario ended in a section"); break; }
			} else if (op == 'U' || op == 'T') {
				int u[8 + 6 * 64];
				for (int i = 0; i < 3; i++) header.fineMin[i] = get();
				int n = get();
				if (n < 0 || n > 64) { say(0, "an update of more than 64 regions"); break; }
				for (int i = 0; i < 8 + 6 * n; i++) u[i] = get();
				memcpy(last, u, sizeof last);
				if (!inc) {
					memcpy(size, u + 3, 12);
					steps = u[6];
					inc = volume(MTLStorageModePrivate);
					ref = volume(MTLStorageModePrivate);
					own = volume(MTLStorageModePrivate);
					staging = volume(MTLStorageModeShared);
					uniform = volume(MTLStorageModeShared);
					size_t bytes = (size_t) size[0] * size[1] * size[2] * 4;
					uint8_t *ones = malloc(bytes);
					memset(ones, 255, bytes);
					[uniform replaceRegion:MTLRegionMake3D(0, 0, 0, size[0], size[1], size[2]) mipmapLevel:0 slice:0 withBytes:ones bytesPerRow:size[0] * 4 bytesPerImage:size[0] * size[1] * 4];
					free(ones);
				}
				if (memcmp(size, u + 3, 12) || steps != u[6]) { say(0, "the volume's size or steps changed between updates"); break; }
				if (op == 'U') {
					if (n) flood(inc, u, n);
				} else {
					char *label = text();
					double t[31];
					long cells = 0;
					for (int i = 0; i < n; i++) cells += (long) u[8 + 6 * i + 3] * u[8 + 6 * i + 4] * u[8 + 6 * i + 5];
					for (int i = 0; i < 4; i++) flood(own, u, n);
					for (int i = 0; i < 31; i++) t[i] = flood(own, u, n);
					double m = median(t, 31);
					printf("GPU  %-36s %.3f ms (%d region%s, %ld cells; median of 31, least %.3f)\n", label, m, n, n == 1 ? "" : "s", cells, t[0]);
					free(label);
				}
			} else if (op == 'C') {
				int cam[3];
				for (int i = 0; i < 3; i++) cam[i] = get();
				char *label = text();
				compare(label, cam);
				free(label);
			} else if (op == 'X') {
				int box[3], cam[3];
				for (int i = 0; i < 3; i++) box[i] = get();
				for (int i = 0; i < 3; i++) cam[i] = get();
				int cut = get();
				if (!inc) { say(0, "a reference before any update"); break; }
				size_t bytes = (size_t) size[0] * size[1] * size[2] * 4;
				uint8_t *want = malloc(bytes);
				if (fread(want, 1, bytes, stdin) != bytes) { say(0, "the scenario ended in a reference"); break; }
				char *label = text();
				reference(label, box, cam, cut, want);
				free(label);
				free(want);
			} else if (op == 'R') {
				char *label = text(), line[512];
				snprintf(line, sizeof line, "%s: compared %d times with the whole flood, %d differed", label, silent, silentBad);
				say(silent > 0 && !silentBad, line);
				silent = silentBad = 0;
				free(label);
			} else if (op == 'P') {
				int cam[3];
				float fract[3];
				for (int i = 0; i < 3; i++) cam[i] = get();
				for (int i = 0; i < 3; i++) { int b = get(); memcpy(&fract[i], &b, 4); }
				char *label = text();
				probe(cam, fract, label);
				free(label);
			} else if (op == 'M') {
				int ok = get();
				char *s = text();
				say(ok, s);
				free(s);
			} else {
				say(0, "an unknown record");
				break;
			}
		}
		if (failed) printf("orevolume: %d FAILED\n", failed);
		else printf("orevolume: ALL OK\n");
	}
	return failed ? 1 : 0;
}
