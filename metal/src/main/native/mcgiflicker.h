// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI flicker meter, off by default (mcopt.shade.ptgi.flickerMeter). After the filter, one
// small compute pass (ptgi_flicker.metal) compares the filtered and the raw GI image with
// their previous frames and a per-texel running mean kept here, and sums the result into
// a fresh buffer per frame. A completion handler adds each frame to totals that
// mc_gipixel_flicker returns and clears. Nothing the renderer reads is written.
#include <os/lock.h>
#include <stdatomic.h>

enum {
	GI_FLICKER_VALID, GI_FLICKER_ENERGY, GI_FLICKER_COMPARED, GI_FLICKER_UP25, GI_FLICKER_UP50, GI_FLICKER_UP100,
	GI_FLICKER_DOWN25, GI_FLICKER_DOWN50, GI_FLICKER_DOWN100, GI_FLICKER_UP_ENERGY, GI_FLICKER_DOWN_ENERGY,
	GI_FLICKER_MAX_JUMP, GI_FLICKER_OUT8, GI_FLICKER_OUT32, GI_FLICKER_OUT8_ENERGY, GI_FLICKER_OUT32_ENERGY, GI_FLICKER_IMAGE
};
// mc_gipixel_flicker output: GI_FLICKER_IMAGE values for the filtered image, then for the
// raw image, then the number of measured frames. Counts and energies are interval sums,
// GI_FLICKER_MAX_JUMP is the interval's largest jump.
#define GI_FLICKER_VALUES (2 * GI_FLICKER_IMAGE + 1)
// Running mean weight, and the floor of the reference level as a share of the frame mean.
static const float GI_FLICKER_RATE = 1.f / 16, GI_FLICKER_FLOOR = .05f;

typedef struct {
	float floorLevel, reference, rate;
	uint32_t reset, outliers, base;
	simd_uint2 size;
} GiFlickerParams;

struct GiFlicker {
	id<MTLComputePipelineState> pipeline;
	id<MTLTexture> history[2][2]; // [image][ping-pong]: previous luminance (or -1), running mean
	int read, ready;
	float reference;
	os_unfair_lock lock;
	atomic_int refs; // the owner and each frame still in flight
	atomic_bool live;
	double totals[GI_FLICKER_VALUES];
	double mean[2]; // last completed frame's mean luminance per image, for the floor
};

static void giFlickerRelease(GiFlicker *f) {
	if (atomic_fetch_sub(&f->refs, 1) == 1) free(f);
}
static void giFlickerFree(GiPixel *s) {
	GiFlicker *f = s->flicker;
	if (!f) return;
	atomic_store(&f->live, false);
	[f->pipeline release];
	for (int i = 0; i < 2; i++)
		for (int k = 0; k < 2; k++) [f->history[i][k] release];
	s->flicker = NULL;
	giFlickerRelease(f);
}
// on = 0 frees everything. reference > 0 replaces the running mean (fixture only).
void mc_gipixel_flicker_configure(GiPixel *s, int on, float reference) {
	if (!s) return;
	if (!on) { giFlickerFree(s); return; }
	if (!s->flicker) {
		s->flicker = calloc(1, sizeof(GiFlicker));
		if (!s->flicker) return;
		s->flicker->lock = OS_UNFAIR_LOCK_INIT;
		atomic_init(&s->flicker->refs, 1);
		atomic_init(&s->flicker->live, true);
	}
	s->flicker->reference = reference;
}
int mc_gipixel_flicker(GiPixel *s, double *out, int count) {
	if (!s || !s->flicker || !out) return 0;
	GiFlicker *f = s->flicker;
	count = MIN(count, GI_FLICKER_VALUES);
	os_unfair_lock_lock(&f->lock);
	memcpy(out, f->totals, count * sizeof(double));
	memset(f->totals, 0, sizeof f->totals);
	os_unfair_lock_unlock(&f->lock);
	return count;
}
static void giFlickerMeasure(GiPixel *s, id<MTLCommandBuffer> cb, id<MTLTexture> filtered, bool reset) {
	GiFlicker *f = s->flicker;
	if (!f) return;
	if (!f->pipeline) {
		NSError *error = nil;
		id<MTLFunction> fn = [[s->rayLibrary newFunctionWithName:@"gi_flicker_meter"] autorelease];
		f->pipeline = fn ? [s->device newComputePipelineStateWithFunction:fn error:&error] : nil;
		if (!f->pipeline) return;
	}
	id<MTLTexture> images[2] = {filtered, s->raw};
	for (int i = 0; i < 2; i++)
		for (int k = 0; k < 2; k++)
			if (!f->history[i][k] || f->history[i][k].width != images[i].width || f->history[i][k].height != images[i].height) {
				[f->history[i][k] release];
				f->history[i][k] = giPixelTexture(s, MTLPixelFormatRG32Float, images[i].width, images[i].height,
				                                  MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"GI flicker meter history");
				if (!f->history[i][k]) return;
				f->ready = 0;
			}
	id<MTLBuffer> counters = [s->device newBufferWithLength:2 * GI_FLICKER_IMAGE * sizeof(uint32_t) options:MTLResourceStorageModeShared];
	if (!counters) return;
	memset(counters.contents, 0, counters.length);
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	c.label = @"GI flicker meter";
	[c setComputePipelineState:f->pipeline];
	[c setBuffer:counters offset:0 atIndex:1];
	double mean[2];
	os_unfair_lock_lock(&f->lock);
	mean[0] = f->mean[0]; mean[1] = f->mean[1];
	os_unfair_lock_unlock(&f->lock);
	for (int i = 0; i < 2; i++) {
		GiFlickerParams m = {.floorLevel = fmaxf(1e-6f, GI_FLICKER_FLOOR * (float)mean[i]), .reference = f->reference, .rate = GI_FLICKER_RATE,
		                     .reset = reset || !f->ready, .outliers = i == 1 && filtered != s->raw, .base = i * GI_FLICKER_IMAGE,
		                     .size = {(uint32_t)images[i].width, (uint32_t)images[i].height}};
		[c setBytes:&m length:sizeof m atIndex:0];
		id<MTLTexture> t[] = {images[i], f->history[i][f->read], f->history[i][f->read ^ 1], filtered};
		[c setTextures:t withRange:NSMakeRange(0, 4)];
		[c dispatchThreads:MTLSizeMake(m.size.x, m.size.y, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	}
	[c endEncoding];
	f->read ^= 1;
	f->ready = 1;
	GiFlicker *meter = f;
	atomic_fetch_add(&meter->refs, 1);
	[cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
		// The meter may have been switched off meanwhile; its totals went with it.
		if (atomic_load(&meter->live) && done.status == MTLCommandBufferStatusCompleted) {
			const uint32_t *u = counters.contents;
			const float *v = counters.contents;
			os_unfair_lock_lock(&meter->lock);
			for (int i = 0; i < 2; i++) {
				double *t = meter->totals + i * GI_FLICKER_IMAGE;
				for (int k = 0; k < GI_FLICKER_IMAGE; k++) {
					int at = i * GI_FLICKER_IMAGE + k;
					bool real = k == GI_FLICKER_ENERGY || k == GI_FLICKER_UP_ENERGY || k == GI_FLICKER_DOWN_ENERGY ||
					            k == GI_FLICKER_OUT8_ENERGY || k == GI_FLICKER_OUT32_ENERGY || k == GI_FLICKER_MAX_JUMP;
					double x = real ? v[at] : u[at];
					t[k] = k == GI_FLICKER_MAX_JUMP ? fmax(t[k], x) : t[k] + x;
				}
				if (u[i * GI_FLICKER_IMAGE + GI_FLICKER_VALID])
					meter->mean[i] = v[i * GI_FLICKER_IMAGE + GI_FLICKER_ENERGY] / u[i * GI_FLICKER_IMAGE + GI_FLICKER_VALID];
			}
			meter->totals[2 * GI_FLICKER_IMAGE]++;
			os_unfair_lock_unlock(&meter->lock);
		}
		[counters release];
		giFlickerRelease(meter);
	}];
}
