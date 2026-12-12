// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

/**
 * The fill of the bar at the bottom of the screen while path tracing prepares (GiWarmUp.progressBar), pure logic: no game
 * class, so tools/shade/giprogress checks it offline. One fraction from 0 to 1 over the phases GiWarmUp.phase tells apart,
 * each weighted by its share of a cold start's wait in the game (12 December 2026, round 5: the tracer's preparation about
 * 4.2 to 5.2 s, the scene (own terrain's gate and its first build) 0.8 to 1.4 s, then the shaders the first traced frames
 * ask for about 2.5 s, of 8.2 to 8.5 s in all). Only the shaders are counted as they build; the tracer and the scene show a
 * small fixed share as soon as they are entered and their whole share once done, rather than an animation that would say
 * more than is known. Full only with traced light on screen (the bar then fades out).
 */
final class GiProgress {
	/** The phases' shares of the bar. */
	static final float TRACER = 0.55f, SCENE = 0.15f, SHADERS = 0.30f;
	/** The share of a phase shown once it is entered when its own progress is not counted. */
	static final float ENTERED = 0.1f;
	/** The most the bar shows before traced light is on screen. */
	static final float MOST = 0.95f;
	/** How long the bar takes to fade out once traced light is on screen. */
	static final long FADE_NS = 500_000_000L;

	private GiProgress() {}

	/**
	 * The fill for the phase path tracing is in: tracerReady, the tracer's preparation done; sceneReady, the scene built and
	 * own terrain's gate passed (which needs the tracer); done of asked, the builds the frames have asked for since the
	 * preparation (mc_gipixel_urgent_status), counted only once the scene is ready, as the status line counts them.
	 */
	static float fraction(boolean tracerReady, boolean sceneReady, int done, int asked) {
		if (!tracerReady) return TRACER * ENTERED;
		if (!sceneReady) return TRACER + SCENE * ENTERED;
		float shaders = asked > 0 ? Math.min(Math.max(done, 0), asked) / (float) asked : 0;
		return Math.min(MOST, TRACER + SCENE + SHADERS * Math.max(ENTERED, shaders));
	}

	/** The fill shown next: never backwards within one preparation (more builds asked for lower done of asked), 0 to 1. */
	static float advance(float shown, float fraction) {
		return Math.max(0, Math.min(1, Math.max(shown, fraction)));
	}

	/** The bar's opacity sinceNs after traced light came on screen: 1 down to 0 over FADE_NS. */
	static float fade(long sinceNs) {
		if (sinceNs <= 0) return 1;
		return sinceNs >= FADE_NS ? 0 : 1 - sinceNs / (float) FADE_NS;
	}
}
