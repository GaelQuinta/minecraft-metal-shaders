// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GPU time of the GI stages, for the in-game readout (ShadeGiTimings). Included once, by mcgi.m.
//
// The resolve encodes into the frame's shared command buffer, so its stages are timed with stage-boundary
// timestamps attached to their own encoders (the one sampling point Apple GPUs support). Scene builds run in
// command buffers of their own and are timed from those. Off (the default) every site takes its usual path:
// the only cost is one load of mc_gi_timing_on. On, the encoders, their order and their work are the same;
// only their descriptors carry a sample buffer.
#include <os/lock.h>

int mc_gi_timing_on;

#define GI_TIME_RING 4
// Stamped encoders a frame can time. A frame that asks for more (many plant leaves made at once, a frame with every mirror)
// is left out of the readout altogether (giTime.overflows counts them): before, its encoders past the 32nd went unstamped
// and the frame was averaged with its later stages, the trace among them, read as 0.
#define GI_TIME_PAIRS 64

typedef struct {
	id<MTLCounterSampleBuffer> samples;
	id<MTLCommandBuffer> cb; // retained while recording; released once the handler is attached or the slot is dropped
	_Atomic int busy;
	int pairs, method;
	bool overflow; // more encoders asked for a stamp than the slot holds: not averaged
	int denoiser; // pairs stamped before MetalFX's denoiser was encoded, -1 without it
	uint8_t stage[GI_TIME_PAIRS];
} GiTimeFrame;

static struct {
	int support; // -1 unknown, 0 unavailable, 1 stage-boundary timestamps
	id<MTLDevice> device;
	GiTimeFrame ring[GI_TIME_RING];
	int next;
	GiTimeFrame *recording; // the frame being encoded, or NULL (not timed)
	bool opened;            // recording was claimed by the guide clear (mc_gi_time_open): the resolve continues it
	MTLTimestamp cpu0, gpu0;
	double nsPerTick; // 0 until two calibration samples are far enough apart
	os_unfair_lock lock;
	float smooth[GI_TIMING_VALUES];
	uint32_t frames;
	_Atomic uint64_t jobNanos, jobCount;
	uint64_t readJobNanos;
	uint32_t readFrames;
	_Atomic uint32_t overflows; // frames left out of the readout for want of stamps
} giTime = {.support = -1, .lock = OS_UNFAIR_LOCK_INIT};

// A readout turned on again starts from fresh numbers, not from where it was left minutes ago.
void mc_gi_timing_enable(int on) {
	if (on && !mc_gi_timing_on) {
		os_unfair_lock_lock(&giTime.lock);
		giTime.frames = giTime.readFrames = 0;
		giTime.readJobNanos = atomic_load(&giTime.jobNanos);
		os_unfair_lock_unlock(&giTime.lock);
	}
	mc_gi_timing_on = on != 0;
}

static bool giTimeSupported(id<MTLDevice> device) {
	if (giTime.support >= 0 && giTime.device == device) return giTime.support == 1;
	giTime.device = device;
	giTime.support = 0;
	if (![device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) return false;
	id<MTLCounterSet> timestamps = nil;
	for (id<MTLCounterSet> set in device.counterSets)
		if ([set.name isEqualToString:MTLCommonCounterSetTimestamp]) timestamps = set;
	if (!timestamps) return false;
	for (int i = 0; i < GI_TIME_RING; i++) {
		MTLCounterSampleBufferDescriptor *d = [[MTLCounterSampleBufferDescriptor new] autorelease];
		d.counterSet = timestamps;
		d.storageMode = MTLStorageModeShared;
		d.sampleCount = 2 * GI_TIME_PAIRS;
		d.label = @"GI stage timestamps";
		[giTime.ring[i].samples release];
		giTime.ring[i].samples = [device newCounterSampleBufferWithDescriptor:d error:nil];
		if (!giTime.ring[i].samples) return false;
	}
	[device sampleTimestamps:&giTime.cpu0 gpuTimestamp:&giTime.gpu0];
	giTime.support = 1;
	return true;
}

// Start of a resolve: claim a free ring slot. A slot still in flight (or the encoder profiler, which owns the
// sample attachments of mc_profiled_compute) leaves this frame untimed.
void mc_gi_time_begin(id<MTLDevice> device, Enc *enc) {
	if (giTime.recording && giTime.opened) { // (this frame's guide clear claimed the slot)
		giTime.opened = false;
		return;
	}
	giTime.recording = NULL;
	if (!mc_gi_timing_on || (enc && enc->samples) || !giTimeSupported(device)) return;
	MTLTimestamp cpu, gpu;
	[device sampleTimestamps:&cpu gpuTimestamp:&gpu];
	if (cpu - giTime.cpu0 > 20000000ull && gpu > giTime.gpu0)
		giTime.nsPerTick = (double)(cpu - giTime.cpu0) / (double)(gpu - giTime.gpu0);
	GiTimeFrame *f = &giTime.ring[giTime.next];
	if (atomic_load(&f->busy)) return;
	giTime.next = (giTime.next + 1) % GI_TIME_RING;
	f->pairs = 0;
	f->overflow = false;
	f->method = 0;
	f->denoiser = -1;
	[f->cb release];
	f->cb = nil;
	giTime.recording = f;
}

// giPixelBegin: claim the slot before the guide clear, so that the clear is stamped with this frame's resolve. A slot claimed
// so whose resolve never came (a frame not traced) is handed back as a failed frame's.
void mc_gi_time_open(id<MTLDevice> device, Enc *enc) {
	if (giTime.recording) mc_gi_time_end(0);
	giTime.opened = false;
	mc_gi_time_begin(device, enc);
	giTime.opened = giTime.recording != NULL;
}

// The sample indices for one more encoder of a stage, or false (untimed frame, full slot, other command buffer).
static bool giTimePair(id<MTLCommandBuffer> cb, int stage, NSUInteger *start, NSUInteger *end) {
	GiTimeFrame *f = giTime.recording;
	if (!f || (f->cb && f->cb != cb)) return false;
	if (f->pairs >= GI_TIME_PAIRS) {
		f->overflow = true;
		return false;
	}
	if (!f->cb) f->cb = [cb retain]; // (kept until mc_gi_time_end: a slot can outlive its frame, see there)
	f->stage[f->pairs] = (uint8_t)stage;
	*start = 2 * f->pairs;
	*end = 2 * f->pairs + 1;
	f->pairs++;
	return true;
}

MTLComputePassDescriptor *mc_gi_time_compute(id<MTLCommandBuffer> cb, int stage, MTLDispatchType type) {
	NSUInteger a, b;
	if (!giTimePair(cb, stage, &a, &b)) return nil;
	MTLComputePassDescriptor *d = [MTLComputePassDescriptor computePassDescriptor];
	d.dispatchType = type;
	d.sampleBufferAttachments[0].sampleBuffer = giTime.recording->samples;
	d.sampleBufferAttachments[0].startOfEncoderSampleIndex = a;
	d.sampleBufferAttachments[0].endOfEncoderSampleIndex = b;
	return d;
}

MTLAccelerationStructurePassDescriptor *mc_gi_time_structure(id<MTLCommandBuffer> cb, int stage) {
	NSUInteger a, b;
	if (!giTimePair(cb, stage, &a, &b)) return nil;
	MTLAccelerationStructurePassDescriptor *d = [MTLAccelerationStructurePassDescriptor accelerationStructurePassDescriptor];
	d.sampleBufferAttachments[0].sampleBuffer = giTime.recording->samples;
	d.sampleBufferAttachments[0].startOfEncoderSampleIndex = a;
	d.sampleBufferAttachments[0].endOfEncoderSampleIndex = b;
	return d;
}

MTLBlitPassDescriptor *mc_gi_time_blit(id<MTLCommandBuffer> cb, int stage) {
	NSUInteger a, b;
	if (!giTimePair(cb, stage, &a, &b)) return nil;
	MTLBlitPassDescriptor *d = [MTLBlitPassDescriptor blitPassDescriptor];
	d.sampleBufferAttachments[0].sampleBuffer = giTime.recording->samples;
	d.sampleBufferAttachments[0].startOfEncoderSampleIndex = a;
	d.sampleBufferAttachments[0].endOfEncoderSampleIndex = b;
	return d;
}

// A render pass is timed by its fragment stage: the vertex stage of a full-screen triangle may start while
// the compute work it waits on is still running, which would count that work twice.
void mc_gi_time_render(id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *rp, int stage) {
	NSUInteger a, b;
	if (!giTimePair(cb, stage, &a, &b)) return;
	MTLRenderPassSampleBufferAttachmentDescriptor *s = rp.sampleBufferAttachments[0];
	s.sampleBuffer = giTime.recording->samples;
	s.startOfVertexSampleIndex = MTLCounterDontSample;
	s.endOfVertexSampleIndex = MTLCounterDontSample;
	s.startOfFragmentSampleIndex = a;
	s.endOfFragmentSampleIndex = b;
}

static void giTimeResolve(GiTimeFrame *f, double nsPerTick) {
	if (nsPerTick <= 0) return;
	if (f->overflow) {
		atomic_fetch_add(&giTime.overflows, 1);
		return;
	}
	const MTLCounterResultTimestamp *ts = [f->samples resolveCounterRange:NSMakeRange(0, 2 * f->pairs)].bytes;
	if (!ts) return;
	double stage[GI_TIME_STAGES] = {0};
	// traceEnd, composeStart: the end of the last stamped encoder before MetalFX's denoiser and the start of the first after
	// it, by encoding order (mc_gi_time_denoiser): the reflection, glass and refraction stages run after the composition, so
	// the order, not a stage's kind, says which side of the denoiser it is on.
	uint64_t first = UINT64_MAX, last = 0, traceEnd = 0, composeStart = UINT64_MAX, traceStart = UINT64_MAX;
	uint64_t spans[GI_TIME_PAIRS][2];
	int n = 0;
	for (int i = 0; i < f->pairs; i++) {
		uint64_t a = ts[2 * i].timestamp, b = ts[2 * i + 1].timestamp;
		if (a == MTLCounterErrorValue || b == MTLCounterErrorValue || a == 0 || b < a) continue;
		stage[f->stage[i]] += (double)(b - a);
		if (f->stage[i] == GI_TIME_GUIDES) continue; // (before the world pass: outside the span)
		if (f->stage[i] == GI_TIME_TRACE) traceStart = MIN(traceStart, a);
		// (insertion by start, for the union below)
		int at = n++;
		while (at > 0 && spans[at - 1][0] > a) {
			spans[at][0] = spans[at - 1][0];
			spans[at][1] = spans[at - 1][1];
			at--;
		}
		spans[at][0] = a;
		spans[at][1] = b;
		first = MIN(first, a);
		last = MAX(last, b);
		if (f->denoiser < 0) continue;
		if (i < f->denoiser) traceEnd = MAX(traceEnd, b);
		else composeStart = MIN(composeStart, a);
	}
	if (last <= first) return;
	// The span's time no stamped encoder covers, before the trace's first encoder and after its start, and the stages' time
	// that ran at once (TOTAL = the stages' sum - overlap + wait + gaps).
	double covered = 0, idleBefore = 0, idleAfter = 0, sum = 0;
	uint64_t reach = first;
	if (traceStart == UINT64_MAX) traceStart = first;
	for (int i = 0; i < n; i++) {
		sum += (double)(spans[i][1] - spans[i][0]);
		if (spans[i][0] > reach) {
			uint64_t gapEnd = spans[i][0];
			if (gapEnd <= traceStart) idleBefore += (double)(gapEnd - reach);
			else if (reach >= traceStart) idleAfter += (double)(gapEnd - reach);
			else idleBefore += (double)(traceStart - reach), idleAfter += (double)(gapEnd - traceStart);
			reach = gapEnd;
		}
		if (spans[i][1] > reach) {
			covered += (double)(spans[i][1] - reach);
			reach = spans[i][1];
		}
	}
	float v[GI_TIMING_VALUES] = {0};
	float ms = (float)(nsPerTick * 1e-6);
	v[GI_TIMING_OTHER] = (float)stage[GI_TIME_OTHER] * ms;
	v[GI_TIMING_GUIDES] = (float)stage[GI_TIME_GUIDES] * ms;
	v[GI_TIMING_WAIT] = (float)idleBefore * ms;
	v[GI_TIMING_GAPS] = (float)idleAfter * ms;
	v[GI_TIMING_OVERLAP] = (float)(sum - covered) * ms;
	v[GI_TIMING_TOTAL] = (float)(last - first) * ms;
	v[GI_TIMING_TRACE] = (float)stage[GI_TIME_TRACE] * ms;
	v[GI_TIMING_DISTANT] = (float)stage[GI_TIME_DISTANT] * ms;
	// MetalFX encodes its own passes: its time (with the energy switch's two kernels after it) is the gap between the last
	// stamped encoder before it and the first after it (the composition).
	v[GI_TIMING_DENOISE] = f->method == 2 && traceEnd && composeStart != UINT64_MAX && composeStart > traceEnd
		? (float)(composeStart - traceEnd) * ms : (float)stage[GI_TIME_FILTER] * ms;
	v[GI_TIMING_COMPOSE] = (float)stage[GI_TIME_COMPOSE] * ms;
	v[GI_TIMING_REFIT] = (float)(stage[GI_TIME_MODELS] + stage[GI_TIME_PLANTS]) * ms;
	v[GI_TIMING_REFLECT] = (float)stage[GI_TIME_REFLECT] * ms;
	v[GI_TIMING_SHAFTS] = (float)stage[GI_TIME_SHAFTS] * ms;
	v[GI_TIMING_GLASS] = (float)stage[GI_TIME_GLASS] * ms;
	v[GI_TIMING_GLASS_BLEND] = (float)stage[GI_TIME_GLASS_BLEND] * ms;
	v[GI_TIMING_REFRACT] = (float)stage[GI_TIME_REFRACT] * ms;
	v[GI_TIMING_TRANSLUCENT] = (float)stage[GI_TIME_TRANSLUCENT] * ms;
	v[GI_TIMING_CACHE] = (float)stage[GI_TIME_CACHE] * ms;
	os_unfair_lock_lock(&giTime.lock);
	// About a third of a second at 60 fps: steady enough to read, quick enough to follow a settings change.
	float k = giTime.frames ? .05f : 1.f;
	for (int i = 0; i < GI_TIMING_BUILDS; i++) giTime.smooth[i] += k * (v[i] - giTime.smooth[i]);
	for (int i = GI_TIMING_REFLECT; i < GI_TIMING_VALUES; i++) giTime.smooth[i] += k * (v[i] - giTime.smooth[i]);
	giTime.frames++;
	os_unfair_lock_unlock(&giTime.lock);
}

// MetalFX's denoiser is about to be encoded: the encoders stamped so far run before it, those stamped later after it.
void mc_gi_time_denoiser(void) {
	if (giTime.recording) giTime.recording->denoiser = giTime.recording->pairs;
}

// End of a resolve: read the stamps once the frame's command buffer has completed. method: the resolve's
// return value (2 MetalFX, 3 compute filter), 0 if it failed.
void mc_gi_time_end(int method) {
	GiTimeFrame *f = giTime.recording;
	giTime.recording = NULL;
	if (!f) return;
	// A slot whose resolve never came in its own frame (the guide clear was stamped, then path tracing was turned off, or
	// the frame was not traced) reaches here a frame late, from mc_gi_time_open: its buffer is committed by then and
	// takes no more handlers, so the slot is only dropped.
	if (!f->pairs || !f->cb || f->cb.status >= MTLCommandBufferStatusCommitted) {
		[f->cb release];
		f->cb = nil;
		f->pairs = 0;
		return;
	}
	// (a failed resolve may already have encoded stamps: keep the slot until the GPU is done with it)
	f->method = method;
	atomic_store(&f->busy, 1);
	double nsPerTick = giTime.nsPerTick;
	[f->cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
	  if (method && done.status == MTLCommandBufferStatusCompleted) giTimeResolve(f, nsPerTick);
	  atomic_store(&f->busy, 0);
	}];
	[f->cb release];
	f->cb = nil;
}

// Scene builds and refits in command buffers of their own (section builds, publications, distant terrain).
void mc_gi_time_job(id<MTLCommandBuffer> job) {
	if (!mc_gi_timing_on || !job) return;
	[job addCompletedHandler:^(id<MTLCommandBuffer> done) {
	  if (done.status != MTLCommandBufferStatusCompleted || done.GPUEndTime <= done.GPUStartTime) return;
	  atomic_fetch_add(&giTime.jobNanos, (uint64_t)((done.GPUEndTime - done.GPUStartTime) * 1e9));
	  atomic_fetch_add(&giTime.jobCount, 1);
	}];
}

// Smoothed milliseconds by GI_TIMING_*; builds are the GPU time of scene jobs since the previous read, per
// timed frame. Returns the number of frames timed so far, 0 before the first, -1 if this GPU cannot time stages.
int mc_gi_timing_read(float *out, int count) {
	if (giTime.support == 0) return -1;
	if (!out || count < GI_TIMING_VALUES) return 0;
	os_unfair_lock_lock(&giTime.lock);
	memcpy(out, giTime.smooth, sizeof(giTime.smooth));
	uint32_t frames = giTime.frames;
	os_unfair_lock_unlock(&giTime.lock);
	uint64_t jobs = atomic_load(&giTime.jobNanos);
	uint32_t timed = frames - giTime.readFrames;
	out[GI_TIMING_BUILDS] = timed ? (float)((jobs - giTime.readJobNanos) * 1e-6 / timed) : 0;
	out[GI_TIMING_JOBS] = (float)atomic_load(&giTime.jobCount);
	if (timed) {
		giTime.readJobNanos = jobs;
		giTime.readFrames = frames;
	}
	return (int)frames;
}
