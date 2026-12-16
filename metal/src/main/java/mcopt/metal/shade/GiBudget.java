// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.Arrays;

/**
 * Path-traced lighting's quality levels and its frame budget, as pure logic: no game, Metal or property types, so
 * tools/shade/gibudget checks every decision offline. ShadeGiQuality reads the properties and the measurements and applies
 * what this decides, only while mcopt.shade.ptgi.test.presets is on.
 *
 * <p>A level is a value for each knob below: the trace scale, the bounces, the scene width, the distant terrain and the
 * phase 2 test switches. The budget lowers the trace scale first, then drops the costliest optional stage, taking instead the
 * cheapest step that alone meets the target when there is one, and puts them back in the reverse order (the stages, then the
 * scale). It uses the band of the dynamic resolution's hold controller (DynamicResolution: down above 96.5% of the frame
 * budget, up only when the frame with the restored cost is predicted under 86%), on the same measurement, the whole frame's
 * GPU time that controller averages; it acts only on a sustained overrun and never while the world, the GI scene or a pipeline
 * is loading; and it moves only once the world's own resolution can go no lower, so the two never pull against each other. A trace-scale change restarts the lighting history (the scale is part of ShadePixelGi's
 * options word), so the scale moves at most once every SCALE_DWELL frames; the stages it drops keep the diffuse history.
 */
final class GiBudget {
	private GiBudget() {}

	// ---- knobs and levels ----------------------------------------------------------------------------------------------
	/** The knobs a level sets, by index into KNOBS. Literal keys: GiTestKey and ShadeFarGi hold the same strings. */
	static final int SCALE = 0, BOUNCES = 1, RANGE = 2, DISTANT = 3, GLASS_SCALE = 4, PIXEL_SAMPLES = 5, MOVING = 6, CONDUCTORS = 7, POLISHED = 8,
		MODELS = 9, PLANTS = 10, CATCH_UP = 11, BLOCK_MODELS = 12, LIGHT_CACHE = 13, FEATURE0 = 14;
	/** Features, the phase 2 test switches (on or off): KNOBS[FEATURE0 + f]. */
	static final int WATER = 0, GLASS = 1, PLAYER = 2, HIGHLIGHTS = 3, ROUGH = 4, SHAFTS = 5, ENTITIES = 6, PAIRED = 7, MANY = 8, FAR = 9,
		MATERIALS = 10, DIMENSIONS = 11, PLAYER_LIGHT = 12, LOOK_SKY = 13, LOOK_LAMPS = 14, LOOK_CLOUD_SUN = 15, BOUNCE_REUSE = 16, FEATURES = 17;
	static final String[] KNOBS = {"mcopt.shade.ptgi.scale", "mcopt.shade.ptgi.bounces", "mcopt.shade.ptgi.range", "mcopt.shade.ptgi.distantTerrain",
		"mcopt.shade.ptgi.test.reflections.glassScale",
		// what the page's earlier quality row set (rays per pixel, held lights, metal bounces, polished metals, models, plants)
		"mcopt.shade.ptgi.pixelSamples", "mcopt.shade.ptgi.movingLights", "mcopt.shade.ptgi.conductors", "mcopt.shade.ptgi.reflections",
		"mcopt.shade.ptgi.entityGeometry", "mcopt.shade.ptgi.meadow",
		// catch-up rays' budget in percent of the screen (ShadePixelGi.YOUNG_BUDGET), real block models
		// (ShadeGiArchitecture.REAL_MODELS) and the light cache with its bounce part (ShadePixelGi.LIGHT_CACHE)
		"mcopt.shade.ptgi.test.youngPaths.budget", "mcopt.shade.ptgi.test.realModels", "mcopt.shade.ptgi.test.lightCache",
		"mcopt.shade.ptgi.test.reflections", "mcopt.shade.ptgi.test.reflections.glass", "mcopt.shade.ptgi.test.reflections.player",
		"mcopt.shade.ptgi.test.highlights", "mcopt.shade.ptgi.test.roughReflections", "mcopt.shade.ptgi.test.shafts",
		"mcopt.shade.ptgi.test.entityLights", "mcopt.shade.ptgi.test.pairedBounceLights", "mcopt.shade.ptgi.test.manyLights",
		"mcopt.shade.ptgi.test.farRange", "mcopt.shade.ptgi.test.materials", "mcopt.shade.ptgi.test.dimensions",
		"mcopt.shade.ptgi.test.playerInLight", "mcopt.shade.ptgi.test.look.sky", "mcopt.shade.ptgi.test.look.lamps",
		"mcopt.shade.ptgi.test.look.cloudSun", "mcopt.shade.ptgi.test.bounceReuse"};
	/** Short names for F3's budget line, by feature. */
	static final String[] FEATURE_NAMES = {"water", "glass", "player", "highlights", "rough", "shafts", "entities", "paired", "many", "range",
		"materials", "dims", "body", "sky", "lamps", "clouds", "reuse"};
	/** Each feature's default value when nothing sets it (glass, the player and the player's lights are on under the water mirror). */
	static final boolean[] FEATURE_DEFAULTS = {false, true, true, false, false, false, false, false, false, false, false, false, false, false, false, false, false};

	/**
	 * The levels carry the shader preset's own names (mcopt.shade.preset, Shade.TIER: performance, balanced, quality, ultra), one
	 * each: the preset the player chose implies the path-traced level (levelFor), so the traced light follows the author's
	 * quality ladder rather than a parallel one. mcopt.shade.ptgi.test.preset overrides it alone ("auto", the default, follows).
	 */
	static final int OFF = 0, PERFORMANCE = 1, BALANCED = 2, QUALITY = 3, ULTRA = 4;
	static final String[] LEVEL_NAMES = {"off", "performance", "balanced", "quality", "ultra"};
	/**
	 * The value each level gives each knob, in KNOBS order (OFF sets none). Costs measured on an M4 Pro (PTGI_ISOLATION.md, quality
	 * levels): water mirror about 1 ms over open water, glass mirror about 3.4 ms in a glass room and nothing without glass, shafts
	 * 0.4-1 ms, rough reflections about 0.3 ms, entity lights 0.1-0.2 ms, many lights 1.09-1.29 times the trace. Highlights (one
	 * shadow ray per light whose highlight shows) and the player's model in the mirror and in the light are on from balanced
	 * without a measured GPU cost; paired bounce lights and far range are not measured either and wait for quality and ultra.
	 * Traced shafts are in no level: the mod's own volumetric light gives the same beams outdoors and nearly the same indoors,
	 * for none of their visibility volume's cost (a preview switch on its own). The look switches for sky and lamps and the
	 * Nether's ambient are in every level: they make traced light agree with the mod's own look, for next to nothing. The
	 * cloud-dimmed sun is in quality and ultra: since it reads the cloud shadow at every sun-lit vertex it costs about 7 to 8% of
	 * the trace stage while clouds cast a shadow (nothing otherwise), and without it bounce light stays sunlit under a cloud's
	 * shadow while the mod's direct sun dims. Bounce sample reuse is in quality and ultra: neighbouring texels share their first
	 * bounces, for 0.53 to 0.65 of the raw noise at equal time in the fixtures (0.78 in a torch hall) and fewer specks after a reset,
	 * at about 17% more trace (a share of the trace with it on, 0.17 / 1.17); it stands aside under light paths, deep bounces
	 * and the reference image.
	 * Surface light paths are in none: a trial whose cost is unmeasured and which turns on wherever a glowing block is (it
	 * calms a lava lake and leaves a torch-lit hall unchanged). The built-in materials (metals keep their colour, lit furnaces
	 * glow modestly) are in quality and ultra: on top of quality, whose rough reflections already run, they add 0.35 ms of GI
	 * time with a few metal blocks in view and 1.09 ms with an iron floor filling the view (GI_MATERIALS_COST=quality, 864x542
	 * trace grid). Without a stage of their own the budget counts their worst case (ESTIMATE_MS), so when holding a frame rate
	 * it drops them before the water mirror. The glass mirror traces
	 * at half resolution (glassScale 2, a quarter of its rays) below quality.
	 * The settings the page's earlier Low/Medium/High/Ultra row set follow it by the author's names (Low = performance,
	 * Medium = balanced, High = quality): held lights and metal bounces off in performance (cheaper), polished labPBR metals
	 * and traced mob and item models from quality, grass and flowers in ultra (they cost only where a pack's mirror metals,
	 * models or meadows are in view, not measured). Not taken over, so as not to raise a level above its estimate: more than
	 * one ray per pixel (High's 2 and Ultra's 4 would double and quadruple the trace; every level traces 1), and the light path
	 * methods that run at every traced pixel (emitter paths, second-bounce lights, deep bounces, mirrored lamps), whose cost
	 * is not measured (a fixture alternation in the stage-times room showed none, because nothing there takes those paths).
	 *
	 * <p>Set after the playtest of 12 December 2026 (M4 Pro; the frame rates are that playtest's impressions at a 1728x1084
	 * world raster, not measurements): each level adds to the one before. Performance: a third of the raster per axis, one
	 * bounce, no reflections, catch-up rays on 2% of the screen (about 70 fps). Balanced: 40%, water and glass mirrors with the
	 * player in them, highlights, real block models, the light cache (no fault seen with it in that playtest; with its
	 * bounce part it cost less than the trace without it in the game), catch-up rays 5% (about 45 fps, "quite playable"). Quality: 50%, every
	 * reflection with the glass mirror at full detail, every light method of the page (many lights included, 1.09-1.29 times the
	 * trace), catch-up rays 10% (about 30 fps). Ultra: three bounces, the 96 block scene, distant bounce light with the seamless
	 * edge, catch-up rays 20% (about 20 fps).
	 */
	private static final String[][] LEVELS = {
		null,
		// scale bounces range distant glassScale | pixelSamples movingLights conductors reflections entityGeometry meadow
		//   | catch-up rays' budget, block models, light cache
		//   | water glass player highlights rough shafts entities paired many far
		//   | materials dimensions playerInLight look.sky look.lamps look.cloudSun bounceReuse
		{"33", "1", "64", "false", "2", "1", "false", "false", "false", "false", "false",
			"2", "false", "false",
			"false", "false", "false", "false", "false", "false", "false", "false", "false", "false",
			"false", "true", "false", "true", "true", "false", "false"},
		{"40", "2", "64", "false", "2", "1", "true", "true", "false", "false", "false",
			"5", "true", "true",
			"true", "true", "true", "true", "false", "false", "true", "false", "false", "false",
			"false", "true", "true", "true", "true", "false", "false"},
		{"50", "2", "64", "false", "1", "1", "true", "true", "true", "true", "false",
			"10", "true", "true",
			"true", "true", "true", "true", "true", "false", "true", "true", "true", "false",
			"true", "true", "true", "true", "true", "true", "true"},
		{"50", "3", "96", "true", "1", "1", "true", "true", "true", "true", "true",
			"20", "true", "true",
			"true", "true", "true", "true", "true", "false", "true", "true", "true", "true",
			"true", "true", "true", "true", "true", "true", "true"}};

	/** The level's text for a knob, or null (OFF, or an unknown level: the knob is left alone). */
	static String levelValue(int level, int knob) {
		return level > 0 && level < LEVELS.length ? LEVELS[level][knob] : null;
	}

	/** Two knob values the same (case and surrounding space aside); null equals only null. */
	static boolean same(String a, String b) {
		return a == null ? b == null : b != null && a.trim().equalsIgnoreCase(b.trim());
	}

	/**
	 * A knob value the player set that the level does not give: it wins over the level, and the page shows Custom. A value
	 * equal to the level's follows the level (as a mod option left at its preset default does); with OFF every set value is
	 * the player's.
	 */
	static boolean handSet(int knob, String value, int level) {
		return value != null && !same(value, levelValue(level, knob));
	}

	/**
	 * Whose a knob's value is once someone other than the levels set it (ShadeGiQuality.adopt): the player's value, or null
	 * when it follows the level. A value set in the game (a page row, "Reset page", a key) that equals the level's follows the
	 * level from then on, also when the level changes later, as a mod option set back to its preset default does (ShadeOption
	 * removes its saved line). found: the very value that was there when the game started (config/mcopt.properties, a JVM flag);
	 * it stays the player's even when it equals the level's, as the author's saved lines stay through a preset change.
	 */
	static String adopt(int knob, String value, int level, boolean found) {
		return !found && value != null && same(value, levelValue(level, knob)) ? null : value;
	}

	/** Some knob is set by hand (values: the player's, by knob; null where none): the preset row shows Custom. */
	static boolean custom(String[] values, int level) {
		if (level == OFF) return false;
		for (int k = 0; k < values.length; k++) if (handSet(k, values[k], level)) return true;
		return false;
	}

	/** A level's index by its property text ("quality"), OFF for anything else. */
	static int level(String text) {
		if (text != null) for (int i = 0; i < LEVEL_NAMES.length; i++) if (LEVEL_NAMES[i].equals(text)) return i;
		return OFF;
	}

	/**
	 * The level in effect: the override's text if it names a level (or "off"), else ("auto", unset, anything else) the one the
	 * shader preset implies. tier: Shade.TIER, 0 performance .. 3 ultra.
	 */
	static int levelFor(String override, int tier) {
		if (override != null && !override.equals("auto")) {
			for (int i = 0; i < LEVEL_NAMES.length; i++) if (LEVEL_NAMES[i].equals(override)) return i;
		}
		return PERFORMANCE + Math.clamp(tier, 0, 3);
	}

	// ---- Hold frame rate's target ------------------------------------------------------------------------------------------
	/**
	 * The frame rates the page's "Hold at" offers (mcopt.shade.ptgi.test.budgetFps), and the one used while it is unset. The
	 * budget used to aim at the shaders' Target FPS, which is 120 at Performance and Balanced (TaaConfig.Preset), out of reach
	 * with path tracing on (the 25% grid takes about 15 ms in a lit village on an M4 Pro): turned on, it drove the trace grid to
	 * its smallest rung and dropped every optional stage.
	 */
	static final int[] TARGETS = {30, 45, 60};
	static final int TARGET_DEFAULT = 60;

	/**
	 * The frame rate the budget aims at: set is the property as an int (TARGET_DEFAULT when unset); 0 or less still means the
	 * shaders' Target FPS (shadersFps), as the property did before the page had a row for it; never under 20.
	 */
	static int targetFps(int set, int shadersFps) {
		return Math.max(20, set > 0 ? set : shadersFps);
	}

	/** The frame budget in ms for a target frame rate. */
	static float budgetMs(int fps) {
		return 1000f / Math.max(20, fps);
	}

	// ---- trace scale ladder ---------------------------------------------------------------------------------------------
	/** The trace scales the budget steps through, in percent of the world raster per axis (ShadePixelGi.TraceScale). */
	static final int[] LADDER = {100, 50, 40, 33, 25};

	/** The ladder index of a scale in percent (the nearest at or below it). */
	static int ladderIndex(int percent) {
		for (int i = 0; i < LADDER.length; i++) if (percent >= LADDER[i]) return i;
		return LADDER.length - 1;
	}

	/**
	 * The scale in percent after drops trace-scale steps down from percent (percent itself at 0). A scale between two rungs
	 * (38 and 42, which the budget does not step to) goes to the rung below it first.
	 */
	static int ladderScale(int percent, int drops) {
		if (drops <= 0) return percent;
		int from = ladderIndex(percent);
		if (LADDER[from] < percent) from--;
		return LADDER[Math.min(from + drops, LADDER.length - 1)];
	}

	/** The rungs below a scale in percent: the trace-scale steps the budget has left. */
	static int stepsBelow(int percent) {
		int n = 0;
		for (int rung : LADDER) if (rung < percent) n++;
		return n;
	}

	// ---- the budget -------------------------------------------------------------------------------------------------------
	/**
	 * The band: lower while the frame runs over DOWN of the budget, restore a step only when the frame with it back is predicted
	 * under UP (the hold controller's band, DynamicResolution.HOLD_DOWN, HOLD_UP). The gap between the two, about 1.8 ms at 60 fps,
	 * is the hysteresis: a restore whose cost was guessed up to that much too low still does not run over again. A drop aims
	 * the frame at AIM, inside the band: of the steps that alone would get there, the cheapest is taken, so the frame lands just
	 * under the target rather than a large step below it.
	 */
	static final double DOWN = 0.965, UP = 0.86, AIM = 0.93;
	/**
	 * Frames over the band before anything drops (a sustained overrun: 1.5 s at 60 fps, 3 s at 30, longer than a hitch lifts the
	 * frame average), each frame under the band taking OVER_LEAK off the count; frames since the last change before the next
	 * (the averages settle).
	 */
	static final int OVER_FRAMES = 90, SETTLE = 45, OVER_LEAK = 3;
	/** Frames under the band, and since the last change, before anything is put back. */
	static final int UNDER_FRAMES = 120, RESTORE_SETTLE = 120;
	/**
	 * A drop within RECHECK frames of a restore means that restore did not fit: the wait before the next restore doubles, up to
	 * 2^MAX_BACKOFF times UNDER_FRAMES; a restore that holds for RECHECK frames halves it again.
	 */
	static final int RECHECK = 300, MAX_BACKOFF = 3;
	/** Frames between two trace-scale changes either way: each one restarts the lighting history (10 s at 60 fps). */
	static final int SCALE_DWELL = 600;
	/** Smallest saving (ms) worth a change. */
	static final float MIN_SAVING = 0.25f;
	/** An action on the stack: a trace-scale step, or a feature index (0..FEATURES-1). */
	static final int SCALE_STEP = -1;
	/**
	 * A feature's cost (ms) while no measurement separates it: the measured costs above (the materials' worst case, 1.09 ms with reflecting blocks filling the view, so they go early), and for the four that work inside the
	 * trace a share of the trace (paired bounce lights: assumed a tenth; many lights: the middle of 1.09-1.29; the cloud-dimmed
	 * sun: the middle of 7-8% more trace, counted whether or not clouds cast a shadow just then; bounce sample reuse: 17% more).
	 */
	private static final float[] ESTIMATE_MS = {1.0f, 3.4f, 0.1f, 0.2f, 0.3f, 0.7f, 0.15f, 0f, 0f, 0.5f, 1.1f, 0.05f, 0.1f, 0f, 0f, 0f, 0f};
	private static final float[] ESTIMATE_TRACE_SHARE = {0, 0, 0, 0, 0, 0, 0, 0.1f, 0.19f / 1.19f, 0, 0, 0, 0, 0, 0, 0.075f / 1.075f, 0.17f / 1.17f};

	/**
	 * The governor's state; immutable. stack: what it lowered, oldest first (SCALE_STEP or a feature); saved: the frame time (ms)
	 * each was predicted to save when taken, with what went with it. over, under: frames running over and under the band;
	 * sinceChange, sinceScale: frames since the last change and the last scale change; backoff: the restore wait's doubling
	 * (0..MAX_BACKOFF); restored: the last change was a restore.
	 */
	record State(int[] stack, float[] saved, int over, int under, int sinceChange, int sinceScale, int backoff, boolean restored) {
		static final State START = new State(new int[0], new float[0], 0, 0, 1 << 20, 1 << 20, 0, false);

		/** Trace-scale steps taken. */
		int scaleDrops() {
			int n = 0;
			for (int a : stack) if (a == SCALE_STEP) n++;
			return n;
		}

		/** Features dropped, as a bit mask. */
		int dropped() {
			int m = 0;
			for (int a : stack) if (a >= 0) m |= 1 << a;
			return m;
		}

		private State with(int over, int under, int sinceChange, int sinceScale, int backoff) {
			return new State(stack, saved, over, under, sinceChange, sinceScale, backoff, restored);
		}
	}

	/**
	 * One frame's measurement: the whole frame's GPU time (ms, the dynamic resolution's average; 0 = none yet), the trace stage
	 * (ms), each feature's own stage (ms) and which of those are valid timings (timed, a bit per feature). A feature is then in
	 * one of three states: timed with a time above 0 (active: that is its cost); timed at 0 (absent: its pass did not run in the
	 * timed frames, a glass mirror with no glass in the scene, so it costs nothing and dropping it saves nothing); not timed
	 * (active at an unknown cost: only then the estimate, capped by featureMs when that is above 0, the time of a stage it
	 * shares with another). measure() builds it from the stage times as the game reads them.
	 */
	record Measure(float frameMs, float traceMs, float[] featureMs, int timed) {
		/** Every time above 0 is the feature's own; 0 is unknown (the form before absent features were told apart). */
		Measure(float frameMs, float traceMs, float[] featureMs) {
			this(frameMs, traceMs, featureMs, positive(featureMs));
		}

		private static int positive(float[] ms) {
			int m = 0;
			if (ms != null) for (int f = 0; f < Math.min(ms.length, FEATURES); f++) if (ms[f] > 0) m |= 1 << f;
			return m;
		}
	}

	/** mcgitiming.h's smoothing: each timed frame moves a stage's average this share of the way to that frame's time. */
	static final float STAGE_SMOOTH = 0.05f;
	/** How long the stage times stay fresh after their timed frame count last grew (4 reads at ShadeGiTimings' 4 a second). */
	static final long STAGE_FRESH_NANOS = 1_000_000_000L;

	/**
	 * The stage times can tell a pass that did not run: some frame was timed (frames, the native count since the readout turned
	 * on, above 0) and the count grew within STAGE_FRESH_NANOS (sinceGrown). Otherwise the values may be frozen (every frame left
	 * out of the averages), and a stage at 0 says nothing.
	 */
	static boolean fresh(int frames, long sinceGrown) {
		return frames > 0 && sinceGrown >= 0 && sinceGrown < STAGE_FRESH_NANOS;
	}

	/**
	 * A stage whose pass ran in none of the frames timed between two reads (frames of them): its average only faded, each
	 * frame keeping 1 - STAGE_SMOOTH of it (a little slack for the float rounding of the native average). A pass that ran in
	 * any of them adds its share and reads above the fade. Such a stage counts as absent: without this a 3.4 ms pass that
	 * stopped would read above MIN_SAVING for about 50 frames.
	 */
	static boolean faded(float before, float now, int frames) {
		if (!(now > 0)) return true;
		if (frames <= 0 || !(before > 0)) return false;
		return now <= before * Math.pow(1 - STAGE_SMOOTH, frames) * 1.001 + 1e-6;
	}

	/**
	 * The measurement as the game has it (ShadeGiQuality.govern). reflectMs, glassMs, shaftsMs: the reflection stage (the water
	 * mirror and the rough passes together), the glass mirror with its blend, the traced shafts, smoothed over the timed frames;
	 * each 0 where its pass did not run since the last read (ShadeGiTimings.ran); timed: those are fresh (ShadeGiTimings.timed,
	 * fresh: false before the first timed frame, on a GPU without stage timestamps, and while the readout is frozen); on: the features running now by their switches (on, not dropped, the water mirror on for glass and the
	 * player's model); specular: the shaders' specular strength is above 0 (without it no rough pass runs, ShadePixelGi). A
	 * feature that is off is not timed (a dropped glass mirror's stage fades to 0, which says nothing about what it costs back).
	 */
	static Measure measure(float frameMs, float traceMs, float reflectMs, float glassMs, float shaftsMs, boolean timed, int on, boolean specular) {
		float[] ms = new float[FEATURES];
		int valid = 0;
		boolean water = (on & 1 << WATER) != 0;
		// the rough passes run under the rough switch or the built-in materials (ShadePixelGi: roughMetals), only with specular
		boolean rough = specular && (on & (1 << ROUGH | 1 << MATERIALS)) != 0;
		if (!specular) valid |= 1 << ROUGH; // (absent, timed or not)
		if (timed) {
			if ((on & 1 << GLASS) != 0) { ms[GLASS] = glassMs; valid |= 1 << GLASS; }
			if ((on & 1 << SHAFTS) != 0) { ms[SHAFTS] = shaftsMs; valid |= 1 << SHAFTS; }
			if (water && !rough) { ms[WATER] = reflectMs; valid |= 1 << WATER; }
			else if (rough && !water) { ms[ROUGH] = reflectMs; valid |= 1 << ROUGH; }
			else if (water) {
				// both in one stage: each its estimate, capped by the stage; a stage that did not run, both absent
				ms[WATER] = ms[ROUGH] = reflectMs;
				if (!(reflectMs > 0)) valid |= 1 << WATER | 1 << ROUGH;
			}
		}
		return new Measure(frameMs, traceMs, ms, valid);
	}

	/**
	 * What may move: trace-scale steps left below the scale in effect; the pixel share of the next step down (its scale over the
	 * current, squared) and of the current scale against the step above it (squared; 1 with no scale step taken); the features
	 * that are on now and may be dropped (bit mask); whether the world's dynamic resolution can still lower its own (then nothing
	 * drops: the world's resolution goes first); whether the world, the GI scene or a pipeline is still loading (then nothing
	 * moves and the frame counts hold: what loading costs says nothing about the steady frame).
	 */
	record Room(int scaleSteps, float nextScalePixels, float upScalePixels, int droppable, boolean worldCanLower, boolean loading) {}

	/**
	 * A feature's own cost now: its timed stage (0: absent), else an estimate (a share of the trace for those inside it), capped
	 * by the time of a stage it shares when one is given.
	 */
	static float cost(int feature, Measure m) {
		float measured = m.featureMs() != null && feature < m.featureMs().length ? m.featureMs()[feature] : 0f;
		if ((m.timed() & 1 << feature) != 0) return Math.max(0f, measured);
		float estimate = ESTIMATE_MS[feature] + ESTIMATE_TRACE_SHARE[feature] * m.traceMs();
		return measured > 0 ? Math.min(measured, estimate) : estimate;
	}

	/** The switch a feature runs under besides its own (glass and the player's model in the mirror: the water mirror), or -1. */
	static int parent(int feature) {
		return feature == GLASS || feature == PLAYER ? WATER : -1;
	}

	/**
	 * What dropping a feature saves now, by the effective dependencies (on: the features running now, Room.droppable): its own
	 * cost, with that of the features on under its switch (the water mirror takes the glass mirror and the player's model with
	 * it) and of the rough passes the built-in materials run alone; nothing for the rough reflections while the built-in
	 * materials keep their passes running (ShadePixelGi: roughMetals), since that drop changes nothing.
	 */
	static float saving(int feature, Measure m, int on) {
		if (feature == ROUGH && (on & 1 << MATERIALS) != 0) return 0f;
		float c = cost(feature, m);
		for (int g = 0; g < FEATURES; g++) if (parent(g) == feature && (on & 1 << g) != 0) c += cost(g, m);
		if (feature == MATERIALS && (on & 1 << ROUGH) == 0) c += cost(ROUGH, m);
		return c;
	}

	/**
	 * The step a restore would undo: the newest dropped feature, and only when none is left the newest trace-scale step. That is
	 * the reverse of the order things go down in (the trace scale first, then the stages), so a scale step taken late never
	 * holds back a cheap stage dropped before it. -1: nothing lowered.
	 */
	static int restoreIndex(State s) {
		for (int i = s.stack().length - 1; i >= 0; i--) if (s.stack()[i] != SCALE_STEP) return i;
		return s.stack().length - 1;
	}

	/**
	 * What putting stack[i] back is expected to cost now. A scale step: the trace measured now, grown by the pixels of the step
	 * above (the trace follows the pixel count). A feature: the lower of what it was predicted to save when dropped and its cost
	 * now with what comes back with it (the water mirror's glass and player's model, the rough passes the materials
	 * run alone), which follows the trace (a feature dropped in a costly view costs less in a cheap one). A low guess is caught
	 * by the band's gap and, past that, by the backoff.
	 */
	static float restoreCost(State s, int i, Measure m, Room r) {
		int a = s.stack()[i];
		if (a == SCALE_STEP) return r.upScalePixels() > 0 && r.upScalePixels() < 1 ? m.traceMs() * (1f / r.upScalePixels() - 1f) : s.saved()[i];
		// (the features under a dropped switch are not running, so not in droppable: counted as if on)
		int children = 0;
		for (int g = 0; g < FEATURES; g++) if (parent(g) == a) children |= 1 << g;
		return Math.min(s.saved()[i], saving(a, m, r.droppable() | children));
	}

	/**
	 * One frame of the governor: a pure function of the state, the measurement, the frame budget (ms, 1000 / target fps) and the
	 * room to move. Nothing moves while loading. At most one change a frame, and one only after the frame has run over (or, to
	 * restore, under) the band for a while and the averages have settled since the last change. Over: of the steps allowed now
	 * (a trace-scale step if one is left and the last was at least SCALE_DWELL frames ago, and the droppable features) the
	 * cheapest that alone brings the frame to AIM; if none would, the trace-scale step, else the costliest feature; nothing worth
	 * MIN_SAVING: hold. A feature is offered at what dropping it saves (saving: absent ones and drops that change nothing are not
	 * offered). A drop stays down until the restore rule brings it back. Under: restoreIndex's step is undone once the frame plus
	 * its expected cost stays under UP.
	 */
	static State step(State s, Measure m, float budgetMs, Room r) {
		int sinceChange = Math.min(s.sinceChange() + 1, 1 << 20), sinceScale = Math.min(s.sinceScale() + 1, 1 << 20);
		int backoff = s.restored() && sinceChange == RECHECK ? Math.max(0, s.backoff() - 1) : s.backoff();
		if (!(m.frameMs() > 0) || !(budgetMs > 0)) return s.with(0, 0, sinceChange, sinceScale, backoff);
		// loading: the counts hold where they are (a short GI rebuild while walking neither starts nor cancels a change)
		if (r.loading()) return s.with(s.over(), s.under(), sinceChange, sinceScale, backoff);
		int n = s.stack().length;
		int back = restoreIndex(s);
		// a leaky count: noise that puts one frame in ten under the band does not stop a sustained overrun from counting, and a
		// short run over (a hitch lifting the average) drains away again
		int over = m.frameMs() > DOWN * budgetMs ? s.over() + 1 : Math.max(0, s.over() - OVER_LEAK);
		int under = back >= 0 && m.frameMs() + restoreCost(s, back, m, r) <= UP * budgetMs ? s.under() + 1 : 0;
		if (over >= OVER_FRAMES && sinceChange >= SETTLE && !r.worldCanLower()) {
			float need = Math.max(MIN_SAVING, m.frameMs() - (float) (AIM * budgetMs));
			float scaleSaving = r.scaleSteps() > 0 && sinceScale >= SCALE_DWELL ? m.traceMs() * (1f - r.nextScalePixels()) : 0f;
			// the cheapest step that alone gets there
			int pick = NONE;
			float pickSaving = Float.MAX_VALUE;
			if (scaleSaving >= need) { pick = SCALE_STEP; pickSaving = scaleSaving; }
			int offered = r.droppable();
			for (int f = 0; f < FEATURES; f++) {
				if ((offered & 1 << f) == 0) continue;
				float c = saving(f, m, r.droppable());
				if (c >= need && c < pickSaving) { pick = f; pickSaving = c; }
			}
			// none alone: the trace scale, else the costliest feature
			if (pick == NONE && scaleSaving >= MIN_SAVING) { pick = SCALE_STEP; pickSaving = scaleSaving; }
			if (pick == NONE) {
				float bestCost = MIN_SAVING;
				for (int f = 0; f < FEATURES; f++) {
					if ((offered & 1 << f) == 0 || childFirst(f, offered, m, r.droppable())) continue;
					float c = saving(f, m, r.droppable());
					if (c >= bestCost) { pick = f; pickSaving = c; bestCost = c; } // (ties: the later feature, but costs rarely tie)
				}
			}
			if (pick != NONE) {
				// dropped again soon after a restore: that restore did not fit, so wait longer before the next one
				int b = s.restored() && sinceChange < RECHECK ? Math.min(MAX_BACKOFF, backoff + 1) : backoff;
				return push(s, pick, pickSaving, pick == SCALE_STEP ? 0 : sinceScale, b);
			}
			return s.with(over, 0, sinceChange, sinceScale, backoff); // over, and nothing left that would help
		}
		if (under >= UNDER_FRAMES << backoff && sinceChange >= RESTORE_SETTLE && (s.stack()[back] != SCALE_STEP || sinceScale >= SCALE_DWELL)) {
			boolean scale = s.stack()[back] == SCALE_STEP;
			int[] stack = new int[n - 1];
			float[] saved = new float[n - 1];
			for (int i = 0, k = 0; i < n; i++) if (i != back) { stack[k] = s.stack()[i]; saved[k++] = s.saved()[i]; }
			return new State(stack, saved, 0, 0, 0, scale ? 0 : sinceScale, backoff, true);
		}
		return s.with(over, under, sinceChange, sinceScale, backoff);
	}

	private static final int NONE = -2;

	/**
	 * A switch with a feature under it that may itself be dropped for MIN_SAVING: when no single step reaches the aim, the one
	 * under it goes first (the glass mirror before the water mirror), as the features went before their dependencies were
	 * counted.
	 */
	private static boolean childFirst(int feature, int offered, Measure m, int on) {
		for (int g = 0; g < FEATURES; g++)
			if (parent(g) == feature && (offered & 1 << g) != 0 && saving(g, m, on) >= MIN_SAVING) return true;
		return false;
	}

	private static State push(State s, int action, float saving, int sinceScale, int backoff) {
		int n = s.stack().length;
		int[] stack = Arrays.copyOf(s.stack(), n + 1);
		float[] saved = Arrays.copyOf(s.saved(), n + 1);
		stack[n] = action;
		saved[n] = saving;
		return new State(stack, saved, 0, 0, 0, sinceScale, backoff, false);
	}

	/** The state without an action (the player set that knob while it was lowered: their setting wins and stays). */
	static State forget(State s, int action) {
		int n = s.stack().length, k = 0;
		int[] stack = new int[n];
		float[] saved = new float[n];
		for (int i = 0; i < n; i++) {
			if (s.stack()[i] == action) continue;
			stack[k] = s.stack()[i];
			saved[k++] = s.saved()[i];
		}
		return k == n ? s : new State(Arrays.copyOf(stack, k), Arrays.copyOf(saved, k), 0, 0, s.sinceChange(), s.sinceScale(), s.backoff(), s.restored());
	}
}
