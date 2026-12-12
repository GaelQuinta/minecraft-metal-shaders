// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The game's pipeline builds off the render thread. Included once, by mcgipixel.m, before giPixelResolve. Never used in
// fixtures and replays (GI_RAY_SYNC: every pipeline compiles when first asked for, as before), so nothing here changes
// what they draw.
//
// The ray pipelines and composition variants are specializations by function constants, one for each combination of
// switches. In the game a worker builds a new one (giRayStart, giComposeRecord) and the render thread never waits for it:
//  - A frame that needs a pipeline still building is not drawn (s->framePending): the resolve returns GI_RESOLVE_WAITING
//    and Java draws that frame without path tracing, as with it off. A drawn frame therefore uses exactly the pipelines a
//    fixture's synchronous build would use for the same switches and scene; no stage runs a variant whose constants
//    disagree with the buffers and control bits it is given, and none is swapped for a lesser one. (Features whose
//    pipeline is optional by design, giRayDeferred, keep drawing as with their switch off until it is ready, as before.)
//  - A change of switches while GI is drawing is held: GI keeps the switches it last drew with (GiSwitches, applied to
//    the whole frame's parameters before anything reads them) until the pipelines the new ones need are built, then
//    draws with the new ones from one frame to the next. Which pipelines those are is predicted from the last drawn
//    frame's records with the changed constants (giHoldPredict); one the prediction missed is found by the first frame
//    that tries the new switches, which is then not drawn, and the hold goes on until that one is built too. A lighting
//    reset Java asks for during the hold (an option changed) is applied on the first frame with the new switches.
//  - A change the scene asks for while GI is drawing (an entity, a window, a lamp, a moving light, water, a polished
//    metal, the distant terrain, the trace grid's ratio) is held the same way (giHoldScene): until the pipelines with
//    it are built, the whole frame is drawn as if it were not there yet, by leaving it out of the frame's inputs (the
//    entity structure, the portal count, the light subpath count, the moving light, the relayed sun, the mirror lights,
//    the distant connection, the prepared receivers, the water-bed light), so constants, bindings and control bits
//    agree; then it enters from one frame to the next, with the lighting history kept (the distant connection resets
//    it, as it always has when it changes). Only a scene bit leaving whose pipeline without it was never built, or one
//    the prediction missed, still costs a frame not drawn.
//  - Prewarming without render-thread work: the pipelines the last tracer drew with are built by the preparation worker
//    of the next (path tracing turned off and on, a world reloaded), and each drawn diffuse and mirror variant has its
//    neighbours for an entity appearing or leaving and a window entering the scene started in the background, and each
//    drawn variant its neighbour for a first moving light (a torch taken in hand, a mob carrying a light, lightning).
// Counted for the diag line (mc_gipixel_waits): frames not drawn while waiting and their longest run, held changes and
// the longest hold.
enum { GI_RESOLVE_WAITING = 4 };
// The scene bits giHoldScene can hold: ray flags the scene decides, and the water-bed light of the composition.
enum { GI_SCENE_WET = 1u << 31 };
static const uint32_t GI_SCENE_RAY_BITS = GI_RAY_ACTORS | GI_RAY_APERTURES | GI_RAY_DISTANT | GI_RAY_LIGHT_PATHS | GI_RAY_SURFACE_PATHS |
                                          GI_RAY_CONDUCTORS | GI_RAY_MIRROR_POINTS | GI_RAY_ENTITY_LIGHTS | GI_RAY_PREPARED_RECEIVER;

static uint32_t giWaitFrames, giHoldChanges;
static double giWaitLongest, giHoldLongest;
// {frames not drawn while a pipeline built, longest such run in ms, switch changes held, longest hold in ms} since the
// last call. Render thread.
void mc_gipixel_waits(double *out) {
	out[0] = giWaitFrames;
	out[1] = giWaitLongest;
	out[2] = giHoldChanges;
	out[3] = giHoldLongest;
	giWaitFrames = giHoldChanges = 0;
	giWaitLongest = giHoldLongest = 0;
}
static double giHoldMs(uint64_t since) {
	return (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - since) * 1e-6;
}

// The last game tracer's records, for the next one's preparation worker.
static os_unfair_lock giRememberedLock = OS_UNFAIR_LOCK_INIT;
static struct { GiRayKernel kernel; GiRayFlags flags; } giRememberedRays[GI_HOLD_RECORDS];
static uint32_t giRememberedComposes[GI_HOLD_COMPOSES];
static int giRememberedRayCount, giRememberedComposeCount;
static void giHoldRemember(GiPixel *s) {
	GiHold *h = s->hold;
	if (!h || !h->drawnCount) return;
	os_unfair_lock_lock(&giRememberedLock);
	giRememberedRayCount = h->drawnCount;
	for (int i = 0; i < h->drawnCount; i++) {
		giRememberedRays[i].kernel = h->drawn[i]->kernel;
		giRememberedRays[i].flags = h->drawn[i]->flags;
	}
	giRememberedComposeCount = h->composeDrawnCount;
	memcpy(giRememberedComposes, h->composeDrawn, sizeof(uint32_t) * h->composeDrawnCount);
	os_unfair_lock_unlock(&giRememberedLock);
}
// On the preparation worker (giPixelBuild), after giRayPrewarm: those records, built side by side.
static void giHoldPrewarm(GiPixel *s) {
	if (giRaySync) return;
	os_unfair_lock_lock(&giRememberedLock);
	int rays = giRememberedRayCount, composes = giRememberedComposeCount;
	struct { GiRayKernel kernel; GiRayFlags flags; } wanted[GI_HOLD_RECORDS];
	uint32_t keys[GI_HOLD_COMPOSES];
	memcpy(wanted, giRememberedRays, sizeof(wanted[0]) * rays);
	memcpy(keys, giRememberedComposes, sizeof(uint32_t) * composes);
	os_unfair_lock_unlock(&giRememberedLock);
	GiRayVariant **records = calloc(GI_HOLD_RECORDS, sizeof(*records));
	if (!records) return;
	for (int i = 0; i < rays; i++) {
		bool known = false;
		for (GiRayVariant *v = s->variants; v && !known; v = v->next) known = v->kernel == wanted[i].kernel && v->flags == wanted[i].flags;
		if (known || !(records[i] = calloc(1, sizeof(GiRayVariant)))) continue;
		records[i]->kernel = wanted[i].kernel;
		records[i]->flags = wanted[i].flags;
	}
	dispatch_apply(rays, DISPATCH_APPLY_AUTO, ^(size_t i) {
		if (records[i]) @autoreleasepool { giRayBuildVariant(s, records[i]); }
	});
	for (int i = 0; i < rays; i++) {
		if (!records[i]) continue;
		atomic_store_explicit(&records[i]->ready, true, memory_order_relaxed); // published with the tracer
		records[i]->next = s->variants;
		s->variants = records[i];
	}
	free(records);
	for (int i = 0; i < composes; i++) {
		bool pending;
		giComposeRecord(s, keys[i], &pending); // (built at once here: giPreparing)
	}
}

static GiSwitches giSwitchesOf(GiPixel *s, const GiPixelParams *p) {
	GiSwitches w;
	memset(&w, 0, sizeof(w));
	w.control = p->control.x;
	w.bounces = p->control.y;
	w.debug = p->settings.y;
	w.lights = p->settings.w;
	w.sun = p->sun.w;
	w.mirrors = p->lightDir.w;
	w.conductor[0] = p->conductor.x;
	w.conductor[1] = p->conductor.y;
	w.materials = s->materialsWanted;
	w.look = s->lookEmittersWanted;
	return w;
}
static bool giSwitchesEqual(const GiSwitches *a, const GiSwitches *b) {
	return a->control == b->control && a->bounces == b->bounces && a->debug == b->debug && a->lights == b->lights &&
	       a->sun == b->sun && a->mirrors == b->mirrors && a->conductor[0] == b->conductor[0] &&
	       a->conductor[1] == b->conductor[1] && a->materials == b->materials && a->look == b->look;
}
static void giSwitchesApply(GiPixel *s, const GiSwitches *w, GiPixelParams *p) {
	p->control.x = w->control;
	p->control.y = w->bounces;
	p->settings.y = w->debug;
	p->settings.w = w->lights;
	p->sun.w = w->sun;
	p->lightDir.w = w->mirrors;
	p->conductor.x = w->conductor[0];
	p->conductor.y = w->conductor[1];
	s->materials = w->materials;
	s->lookEmitters = w->look;
}

static void giHoldWait(GiHold *h, atomic_bool *ready) {
	if (h->waitCount < 2 * GI_HOLD_RECORDS) h->wait[h->waitCount++] = ready;
}
// A ray record the new switches need: the ordinary one waited for, its lean pair (GI_RAY_NO_ABSORBERS, which giRayVariant
// uses only once ready) started beside it.
static void giHoldWaitRay(GiPixel *s, GiHold *h, GiRayKernel kernel, GiRayFlags flags) {
	GiRayVariant *v = giRayStartUrgent(s, kernel, flags & ~GI_RAY_NO_ABSORBERS); // (the player's change waits for it)
	if (v) giHoldWait(h, &v->ready);
	if (flags & GI_RAY_NO_ABSORBERS) giRayStart(s, kernel, flags);
}
static void giHoldWaitCompose(GiPixel *s, GiHold *h, uint32_t key) {
	bool pending;
	giComposeRecord(s, key, &pending);
	for (GiComposeVariant *v = s->composites; v; v = v->next)
		if (v->key == key) giHoldWait(h, &v->ready);
}
// The records the switches `to` need where the last drawn frame, under `from`, used others: each drawn record with the
// constants of the changed switches set as `to` has them (the switch-to-flag mapping of giPixelTrace), and the
// composition and rough reflection pipelines likewise. A switch whose flags depend on more than itself (budget, bounces,
// lights, sun and mirror modes) predicts nothing; its first frame finds what it needs.
static void giHoldPredict(GiPixel *s, GiHold *h, const GiSwitches *from, const GiSwitches *to) {
	uint32_t changed = from->control ^ to->control;
	for (int i = 0; i < h->drawnCount; i++) {
		GiRayKernel kernel = h->drawn[i]->kernel;
		GiRayFlags f = h->drawn[i]->flags;
		if (kernel == GI_ROUGH_KERNEL && !to->materials && !s->roughReflections) continue; // (the rough passes stop)
		if (from->materials != to->materials) f = to->materials ? f | GI_RAY_MATERIALS : f & ~GI_RAY_MATERIALS;
#define GI_HOLD_FLAG(bit, flag, when) \
	if ((changed & (bit)) && (when)) f = (to->control & (bit)) ? f | (flag) : f & ~(flag)
		GI_HOLD_FLAG(GI_TRY_LIGHT_MEMORY, GI_RAY_LIGHT_MEMORY, kernel == GI_DIFFUSE_KERNEL);
		GI_HOLD_FLAG(GI_TRY_BOUNCE_REUSE, GI_RAY_BOUNCE_REUSE, kernel == GI_DIFFUSE_KERNEL && !(f & GI_RAY_REUSE));
		GI_HOLD_FLAG(GI_TEST_ENTITY_LIGHTS, GI_RAY_ENTITY_LIGHTS, kernel == GI_DIFFUSE_KERNEL || kernel == GI_MIRROR_KERNEL);
		GI_HOLD_FLAG(GI_TEST_SURFACE_PATHS, GI_RAY_SURFACE_PATHS, (f & GI_RAY_LIGHT_PATHS) || kernel == GI_LIGHT_KERNEL);
		GI_HOLD_FLAG(GI_TEST_BOUNCE_RESERVOIRS, GI_RAY_RESERVOIRS,
		             kernel == GI_DIFFUSE_KERNEL && !(f & (GI_RAY_REUSE | GI_RAY_LIGHT_PATHS)));
		GI_HOLD_FLAG(GI_TRY_MANY_LIGHTS, GI_RAY_MANY_LIGHTS, kernel == GI_DIFFUSE_KERNEL);
		GI_HOLD_FLAG(GI_TRY_SECOND_PAIR, GI_RAY_SECOND_PAIR, kernel == GI_DIFFUSE_KERNEL);
		GI_HOLD_FLAG(GI_TEST_LEAF_LIGHT, GI_RAY_LEAF_LIGHT, kernel == GI_DIFFUSE_KERNEL || kernel == GI_TRANSLUCENT_KERNEL);
#undef GI_HOLD_FLAG
		f = giRayVariantFlags(kernel, f);
		if (f == h->drawn[i]->flags) continue;
		giHoldWaitRay(s, h, kernel, f);
		if (kernel == GI_DIFFUSE_KERNEL && (f & GI_RAY_RESERVOIRS)) {
			giHoldWaitRay(s, h, GI_RESERVOIR_KERNEL, giRayVariantFlags(GI_RESERVOIR_KERNEL, f));
			giHoldWaitRay(s, h, GI_RESERVOIR_HISTORY_KERNEL, giRayVariantFlags(GI_RESERVOIR_HISTORY_KERNEL, f));
		}
	}
	for (int i = 0; i < h->composeDrawnCount; i++) {
		uint32_t key = h->composeDrawn[i];
		uint32_t next = (key & ~(3u << 3)) | ((uint32_t)to->materials << 3) | ((uint32_t)to->look << 4);
		if ((changed & GI_TEST_HIGHLIGHTS) && (to->control & GI_TEST_HIGHLIGHTS)) giHoldWaitCompose(s, h, next | 4u);
		if (next != key) giHoldWaitCompose(s, h, next);
	}
	// The built-in materials also run the rough passes (mcgirough.h), whose pipelines they specialize.
	if (from->materials != to->materials && (to->materials || s->roughReflections)) {
		uint32_t format = 0;
		for (int i = 0; i < h->composeDrawnCount && !format; i++) format = h->composeDrawn[i] >> 5;
		giRayStartUrgent(s, GI_ROUGH_KERNEL, giRayVariantFlags(GI_ROUGH_KERNEL, GI_RAY_CONDUCTORS | (to->materials ? GI_RAY_MATERIALS : 0)));
		giHoldWaitCompose(s, h, GI_ROUGH_TEMPORAL_KEY);
		giHoldWaitCompose(s, h, GI_ROUGH_SPATIAL_KEY);
		if (format) giHoldWaitCompose(s, h, GI_ROUGH_COMPOSE_KEY | (format << 5) | ((uint32_t)to->materials << 3));
	}
}
static bool giHoldWaitDone(GiHold *h) {
	for (int i = 0; i < h->waitCount; i++)
		if (!atomic_load_explicit(h->wait[i], memory_order_acquire)) return false;
	return true;
}

// Start of a game frame, before anything reads the parameters: the switches this frame draws with.
static void giHoldBegin(GiPixel *s, GiPixelParams *p) {
	s->framePending = false;
	GiHold *h = s->hold ?: (s->hold = calloc(1, sizeof(GiHold)));
	GiSwitches want = giSwitchesOf(s, p);
	if (!h) {
		giSwitchesApply(s, &want, p);
		return;
	}
	h->usedCount = h->composeUsedCount = h->pendingCount = 0;
	h->probing = false;
	GiSwitches use = want;
	if (h->heldValid && !giSwitchesEqual(&want, &h->held)) {
		if (!h->holding || !giSwitchesEqual(&want, &h->target)) {
			if (!h->holding) {
				h->holdStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
				h->heldAny = h->resetSeen = false;
			}
			h->holding = true;
			h->target = want;
			h->waitCount = 0;
			giHoldPredict(s, h, &h->held, &want);
		}
		// A reset Java asked for while GI held (an option changed with the switches) goes with the new switches.
		h->resetSeen |= p->control.w != 0;
		// Everything known to be needed is built: try the new switches (a frame they draw ends the hold).
		if (giHoldWaitDone(h)) {
			h->probing = true;
			if (h->resetSeen) p->control.w = 1;
		} else {
			use = h->held;
			h->heldAny = true;
		}
	} else if (h->holding) {
		h->holding = false; // (changed back before the new switches were drawn)
		h->waitCount = 0;
	}
	giSwitchesApply(s, &use, p);
	h->applied = use;
}
// Neighbours of a drawn diffuse or mirror variant that only the scene changes: the entity structure (GI_RAY_ACTORS)
// appearing or leaving, and for the diffuse kernel a window (GI_RAY_APERTURES). Started once a record, not waited for.
// And of every drawn variant but the light subpaths' (which a moving light leaves alone), the one a first moving light
// needs, with the bits giHoldScene found it would add (h->movingBits), as giHoldPredictScene will ask for it: without it a
// torch taken in hand was drawn only once that pipeline had compiled, seconds later at the quality level.
static int giHoldNeighborsOff; // test aid (GI_ASYNC_SWAP_ONLY): no neighbours, so that a scene change has to be held
static void giHoldNeighbors(GiPixel *s, GiHold *h) {
	for (int i = 0; i < h->drawnCount && !giHoldNeighborsOff; i++) {
		GiRayVariant *v = h->drawn[i];
		if ((h->movingBits & ~v->movingNeighbors) && v->kernel != GI_LIGHT_KERNEL) {
			v->movingNeighbors |= h->movingBits;
			GiRayFlags with = giRayVariantFlags(v->kernel, v->flags | h->movingBits) & ~GI_RAY_NO_ABSORBERS;
			if (with != (v->flags & ~GI_RAY_NO_ABSORBERS)) giRayStart(s, v->kernel, with);
		}
		if (v->neighbors || (v->kernel != GI_DIFFUSE_KERNEL && v->kernel != GI_MIRROR_KERNEL)) continue;
		v->neighbors = true;
		GiRayFlags f = v->flags & ~GI_RAY_NO_ABSORBERS;
		giRayStart(s, v->kernel, giRayVariantFlags(v->kernel, f ^ GI_RAY_ACTORS));
		if (v->kernel == GI_DIFFUSE_KERNEL) giRayStart(s, v->kernel, giRayVariantFlags(v->kernel, f ^ GI_RAY_APERTURES));
		// and each other scene bit it has leaving (a lamp, a metal, the distant terrain, a moving light going away), which
		// cannot be held: there is nothing left to draw it with
		GiRayFlags leaving = f & GI_SCENE_RAY_BITS & ~(GI_RAY_ACTORS | GI_RAY_APERTURES);
		for (GiRayFlags bit = 1; leaving; bit <<= 1)
			if (leaving & bit) {
				leaving &= ~bit;
				giRayStart(s, v->kernel, giRayVariantFlags(v->kernel, f & ~bit));
			}
	}
}
// A drawn frame: its switches are the ones GI holds from now on, its records the ones the next change predicts from.
static void giHoldDrawn(GiPixel *s) {
	GiHold *h = s->hold;
	if (!h) return;
	h->held = h->applied;
	h->heldValid = true;
	if (h->holding && giSwitchesEqual(&h->applied, &h->target)) {
		double ms = giHoldMs(h->holdStart);
		// (a change whose pipelines were all built is drawn at once and not counted)
		giHoldChanges += h->heldAny;
		if (h->heldAny && ms > giHoldLongest) giHoldLongest = ms;
		h->holding = false;
		h->waitCount = 0;
	}
	if (h->waiting) {
		double ms = giHoldMs(h->waitStart);
		if (ms > giWaitLongest) giWaitLongest = ms;
		h->waiting = false;
	}
	h->sceneDrawn = h->sceneApplied;
	if (h->sceneHolding && h->sceneProbing) {
		double ms = giHoldMs(h->sceneStart);
		giHoldChanges += h->sceneHeldAny;
		if (h->sceneHeldAny && ms > giHoldLongest) giHoldLongest = ms;
		h->sceneHolding = false;
		h->sceneWaitCount = 0;
	}
	memcpy(h->drawn, h->used, sizeof(h->used[0]) * h->usedCount);
	h->drawnCount = h->usedCount;
	memcpy(h->composeDrawn, h->composeUsed, sizeof(uint32_t) * h->composeUsedCount);
	h->composeDrawnCount = h->composeUsedCount;
	giHoldNeighbors(s, h);
}
// A frame that needed a pipeline still building: drawn without path tracing (as with it off); the frame after starts the
// lighting history again. A frame that tried new switches makes what it found the hold's wait.
static int giHoldWaiting(GiPixel *s) {
	s->reset = 1;
	mc_gipixel_clear_frame_guides();
	giWaitFrames++;
	GiHold *h = s->hold;
	if (!h) return GI_RESOLVE_WAITING;
	if (!h->waiting) {
		h->waiting = true;
		h->waitStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
	}
	if (h->probing) {
		h->waitCount = 0;
		for (int i = 0; i < h->pendingCount; i++) giHoldWait(h, h->pending[i]);
	}
	if (h->sceneProbing) {
		h->sceneWaitCount = 0;
		for (int i = 0; i < h->pendingCount && h->sceneWaitCount < 2 * GI_HOLD_RECORDS; i++) h->sceneWait[h->sceneWaitCount++] = h->pending[i];
	}
	return GI_RESOLVE_WAITING;
}
// The composition pipelines giPixelCompose will ask for after the trace (the highlights' and the packed taps'), asked
// for now in the game, so that a frame waiting for one is found before the filter runs.
static bool giPixelComposeReady(GiPixel *s, MTLPixelFormat format, bool wet) {
	uint32_t keys[2];
	int count = 0;
	if (s->highlightsDrawn) keys[count++] = giComposeKey(s, format, wet, false, true);
	if (s->prepareCompose && !(s->w == s->renderW && s->h == s->renderH)) keys[count++] = giComposeKey(s, format, wet, true, s->highlightsDrawn);
	bool ready = true;
	for (int i = 0; i < count; i++) {
		bool pending;
		giComposeRecord(s, keys[i], &pending);
		if (pending) giComposePending(s, keys[i]);
		ready = ready && !pending;
	}
	return ready;
}

// The scene bits this frame's inputs ask for, by giPixelTrace's own conditions (and the composition's water-bed light).
// moving: a moving light is in the frame (p->moving.w > 0 with the ring's buffer), or, for giHoldNeighbors, would be.
static uint32_t giSceneBits(GiPixel *s, const GiScene *g, const GiActorFrame *actors, const GiPixelParams *p, bool wet, bool moving) {
	uint32_t bits = 0;
	if (actors->scene) bits |= GI_RAY_ACTORS;
	if (p->sun.w > 0 && g->portalCount && (simd_any(p->sky.xyz > 0) || (p->sun.w > 2.5 && simd_any(p->sun.xyz > 0)))) bits |= GI_RAY_APERTURES;
	if (mc_fargi_scene(s->far) && s->farTrace) bits |= GI_RAY_DISTANT;
	bool surface = (p->control.x & GI_TEST_SURFACE_PATHS) && p->settings.w > 1.5f && g->areaLightCount;
	if ((((p->control.x >> 16u) & 15u) || surface) && p->settings.w > .5f && g->lightCount && (!g->areaLightCount || p->settings.w > 1.5f))
		bits |= GI_RAY_LIGHT_PATHS | (surface ? GI_RAY_SURFACE_PATHS : 0);
	if (p->conductor.x > 0 && g->relayedSun.w) {
		bits |= GI_RAY_CONDUCTORS;
		if (p->conductor.y > 0 && g->mirrorLights && (moving || (p->settings.w > .5f && ((const uint32_t *)g->mirrorLights.contents)[1])))
			bits |= GI_RAY_MIRROR_POINTS;
	}
	if ((p->control.x & GI_TEST_ENTITY_LIGHTS) && moving) bits |= GI_RAY_ENTITY_LIGHTS;
	if (s->prepareReceiver && p->settings.z > 1.5f && simd_all(p->screen.xy > 1.9f * p->screen.zw) && simd_all(p->screen.xy <= 4.f * p->screen.zw))
		bits |= GI_RAY_PREPARED_RECEIVER;
	if (wet) bits |= GI_SCENE_WET;
	return bits;
}
static void giHoldSceneWaitRay(GiPixel *s, GiHold *h, GiRayKernel kernel, GiRayFlags flags) {
	GiRayVariant *v = giRayStartUrgent(s, kernel, flags & ~GI_RAY_NO_ABSORBERS); // (the scene change is held for it)
	if (v && h->sceneWaitCount < 2 * GI_HOLD_RECORDS) h->sceneWait[h->sceneWaitCount++] = &v->ready;
	if (flags & GI_RAY_NO_ABSORBERS) giRayStart(s, kernel, flags);
}
// The records the frame will need with the scene bits `added`: each drawn record with them (each kernel keeps those it
// uses), the kernels they bring (window sun donors and the per-receiver donor variant, light subpaths, the extra source
// connections), and the water-bed composition.
static void giHoldPredictScene(GiPixel *s, GiHold *h, uint32_t added, const GiPixelParams *p) {
	uint32_t rays = added & GI_SCENE_RAY_BITS;
	bool bit21 = p->control.y > 1 && (p->control.x & (1u << 21));
	for (int i = 0; i < h->drawnCount; i++) {
		GiRayKernel kernel = h->drawn[i]->kernel;
		GiRayFlags f = h->drawn[i]->flags;
		// (the light subpaths' kernel is asked for with the diffuse flags it uses only)
		GiRayFlags mine = kernel == GI_LIGHT_KERNEL ? rays & (GI_RAY_ACTORS | GI_RAY_CONDUCTORS | GI_RAY_APERTURES | GI_RAY_SURFACE_PATHS) : rays;
		GiRayFlags g2 = giRayVariantFlags(kernel, f | mine);
		if (g2 != f) giHoldSceneWaitRay(s, h, kernel, g2);
		if (kernel != GI_DIFFUSE_KERNEL) continue;
		if (added & GI_RAY_APERTURES) {
			if (p->sun.w > 3.5f && simd_any(p->sun.xyz > 0)) giHoldSceneWaitRay(s, h, GI_SOLAR_KERNEL, giRayVariantFlags(GI_SOLAR_KERNEL, g2));
			if (p->sun.w > 2.5f && p->sun.w <= 3.5f && simd_any(p->sun.xyz > 0)) giHoldSceneWaitRay(s, h, kernel, g2 | GI_RAY_LIVE_SOLAR);
			if (bit21 && p->sun.w > 3.5f) giHoldSceneWaitRay(s, h, kernel, g2 | GI_RAY_SECONDARY);
		}
		if (added & GI_RAY_LIGHT_PATHS) {
			giHoldSceneWaitRay(s, h, GI_LIGHT_KERNEL, giRayVariantFlags(GI_LIGHT_KERNEL,
			                   g2 & (GI_RAY_ACTORS | GI_RAY_CONDUCTORS | GI_RAY_APERTURES | GI_RAY_NO_ABSORBERS | GI_RAY_SURFACE_PATHS)));
			if (bit21) giHoldSceneWaitRay(s, h, kernel, g2 | GI_RAY_SECONDARY);
		}
	}
	if (added & GI_SCENE_WET)
		for (int i = 0; i < h->composeDrawnCount; i++) {
			uint32_t key = h->composeDrawn[i] | 1u;
			bool pending;
			giComposeRecord(s, key, &pending);
			for (GiComposeVariant *v = s->composites; v; v = v->next)
				if (v->key == key && h->sceneWaitCount < 2 * GI_HOLD_RECORDS) h->sceneWait[h->sceneWaitCount++] = &v->ready;
		}
}
// The game, once the frame's inputs are known: the scene bits to leave out of this frame (none before GI first drew).
static uint32_t giHoldScene(GiPixel *s, const GiScene *g, const GiActorFrame *actors, const GiPixelParams *p, bool wet) {
	GiHold *h = s->hold;
	bool moving = p->moving.w > 0 && mc_dl_frame_buffer();
	uint32_t want = giSceneBits(s, g, actors, p, wet, moving);
	if (!h) return 0;
	h->movingBits = moving ? 0 : giSceneBits(s, g, actors, p, wet, true) & GI_SCENE_RAY_BITS & ~want;
	h->sceneProbing = false;
	h->sceneApplied = want;
	uint32_t added = h->heldValid ? want & ~h->sceneDrawn : 0;
	if (!added) {
		h->sceneHolding = false;
		h->sceneWaitCount = 0;
		return 0;
	}
	if (!h->sceneHolding || added != h->sceneTarget) {
		if (!h->sceneHolding) {
			h->sceneStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
			h->sceneHeldAny = false;
		}
		h->sceneHolding = true;
		h->sceneTarget = added;
		h->sceneWaitCount = 0;
		giHoldPredictScene(s, h, added, p);
	}
	for (int i = 0; i < h->sceneWaitCount; i++)
		if (!atomic_load_explicit(h->sceneWait[i], memory_order_acquire)) {
			h->sceneHeldAny = true;
			h->sceneApplied = want & ~added;
			return added;
		}
	h->sceneProbing = true; // (everything predicted is built: draw with them; a frame that does ends the hold)
	return 0;
}
