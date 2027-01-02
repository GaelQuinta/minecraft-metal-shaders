// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.Locale;

/**
 * Path-traced lighting's quality levels and frame budget in the game (GiBudget decides). On by default: the level follows the
 * shader preset ("As preset") unless the page picks one. mcopt.shade.ptgi.test.presets=false (the key keeps its test name so
 * saved values still apply) turns it off: then this class reads that one property a frame and does nothing else. It runs only
 * while path tracing does (ShadePixelGi), and puts every knob back as found when path tracing goes off (idle).
 *
 * <p>It works through the same properties a player sets, so every reader (ShadePixelGi, ShadeFarGi, DynLights, F3) stays as
 * it is. For each knob it remembers the player's own value (the property as found, or as the player or a test binding set it
 * later: a String this class did not put there) and writes the level's value only where the player has none, or has the
 * value the level gives (a setting left at what the preset chose, or set back to it in the game, follows the preset, also
 * through later preset changes, as the mod's own options do: GiBudget.adopt); the budget
 * lowers a knob from whatever is in effect, the player's value included, and puts that value back. Its own values are never
 * saved to config/mcopt.properties (they bypass ShadeSettings), and switching the test off puts every knob back as found.
 */
final class ShadeGiQuality {
	/** Quality levels and the budget at all: on unless set false. */
	static final String KEY = "mcopt.shade.ptgi.test.presets";
	/** The path-traced level alone: auto (the default: the one the shader preset implies), performance, balanced, quality, ultra, off. */
	static final String LEVEL = "mcopt.shade.ptgi.test.preset";
	/** The frame budget: lowers the trace scale, then the costliest previews, to hold the target frame rate. */
	static final String BUDGET = "mcopt.shade.ptgi.test.budget";
	/** Its target frame rate (the page's "Hold at": 30, 45, 60); unset: 60; 0: the dynamic resolution's (mcopt.shade.drsFps). */
	static final String BUDGET_FPS = "mcopt.shade.ptgi.test.budgetFps";

	private static final int N = GiBudget.KNOBS.length;
	/** The player's value of each knob (null: none), and the String instance this class last wrote (null: none). */
	private static final String[] player = new String[N], ours = new String[N];
	/**
	 * Each knob's property as the game started with it (config/mcopt.properties, a JVM flag; null: none), by instance. Taken
	 * when this class loads, which ShadeGiOptions makes happen before any row or key can set a knob (loaded).
	 */
	private static final String[] FOUND = new String[N];

	static {
		for (int i = 0; i < N; i++) FOUND[i] = System.getProperty(GiBudget.KNOBS[i]);
	}

	/** Loads this class, so that FOUND holds the values from before the game set any (ShadeGiOptions). */
	static void loaded() {
	}
	private static boolean engaged;
	private static GiBudget.State state = GiBudget.State.START;
	private static String text = "";
	/** The last frame's automatic trace scale (refresh). */
	private static int auto = 50;

	private ShadeGiQuality() {}

	/** True while the budget wants the GI stage times measured every frame (ShadeGiTimings). */
	static boolean budgetOn() {
		return engaged && Live.b(BUDGET, false);
	}

	/**
	 * Once a frame, before ShadePixelGi reads the trace scale. autoPercent: the scale "Auto" picks for this frame's raster, the
	 * budget's starting step when no scale is set.
	 */
	static void frame(int autoPercent) {
		if (!on()) {
			if (engaged) release();
			return;
		}
		engaged = true;
		auto = autoPercent;
		adopt();
		int level = level();
		String[] base = base(level);
		if (Live.b(BUDGET, false)) govern(base, autoPercent);
		else state = GiBudget.State.START;
		apply(level, base, autoPercent);
	}

	/** Path tracing is off (ShadePathGi): every knob as found, so nothing this class wrote outlives it. */
	static void idle() {
		if (engaged) release();
	}

	static boolean on() {
		return Live.b(KEY, true);
	}

	/** The level in effect: the override's, else the shader preset's (OFF with the levels switched off). */
	static int level() {
		return on() ? GiBudget.levelFor(Live.s(LEVEL, "auto"), Shade.TIER) : GiBudget.OFF;
	}

	/** The level's text for a knob (null: OFF), for the page's defaults. */
	static String levelValue(int knob) {
		return GiBudget.levelValue(level(), knob);
	}

	// The budget overlays effective values. Cancel must restore the underlying player choices.
	static void snapshot(java.util.Map<String, String> out) {
		for (int i = 0; i < N; i++) out.put(GiBudget.KNOBS[i], playerValue(i));
	}

	/** The player's own value of a knob now (null: none): the property, unless this class wrote it. */
	private static String playerValue(int i) {
		String now = System.getProperty(GiBudget.KNOBS[i]);
		return ours[i] != null && now == ours[i] ? player[i] : now;
	}

	/** The value the player set for a knob, unless it is what the level gives (null: none, or the level's). */
	static String handSet(int i) {
		String now = playerValue(i);
		return GiBudget.handSet(i, now, level()) ? now : null;
	}

	/** The knob's property is a value this class wrote (the level's, or the budget's lowered one). */
	static boolean written(int i) {
		return ours[i] != null && System.getProperty(GiBudget.KNOBS[i]) == ours[i];
	}

	/** Some knob differs from the level by the player's hand: the page shows Custom. */
	static boolean custom() {
		String[] values = new String[N];
		for (int i = 0; i < N; i++) values[i] = playerValue(i);
		return GiBudget.custom(values, level());
	}

	/** The page's "Back to preset": every knob the player set goes back to the level's value, and its saved line goes. */
	static void backToPreset() {
		for (int i = 0; i < N; i++) {
			if (handSet(i) == null) continue;
			String key = GiBudget.KNOBS[i];
			if (ours[i] == null || System.getProperty(key) != ours[i]) System.clearProperty(key);
			player[i] = null;
			ShadeSettings.changed(key, null);
		}
		refresh();
	}

	/** The level or a knob changed on the page: write the level's values now, so the page rebuilt next shows them. */
	static void refresh() {
		if (!engaged) return;
		adopt();
		int level = level();
		apply(level, base(level), auto);
	}

	/** What is in effect before the budget: the player's value where it differs from the level's, else the level's (null: default). */
	private static String[] base(int level) {
		String[] base = new String[N];
		for (int i = 0; i < N; i++) base[i] = GiBudget.handSet(i, player[i], level) ? player[i] : GiBudget.levelValue(level, i);
		return base;
	}

	private static void apply(int level, String[] base, int autoPercent) {
		int scaleDrops = state.scaleDrops(), dropped = state.dropped();
		for (int i = 0; i < N; i++) {
			String want = base[i];
			if (i == GiBudget.SCALE && scaleDrops > 0) {
				want = Integer.toString(GiBudget.ladderScale(scalePercent(base[i], autoPercent), scaleDrops));
			} else if (i >= GiBudget.FEATURE0 && (dropped & 1 << (i - GiBudget.FEATURE0)) != 0) want = "false";
			write(i, want);
		}
		text = status(level, base, autoPercent);
	}

	/**
	 * A knob whose property is not the String this class wrote was set by the player (or a test binding): theirs from now on,
	 * unless it was set in the game to the level's own value, which follows the level (GiBudget.adopt; FOUND tells the values
	 * the game started with, which stay the player's).
	 */
	private static void adopt() {
		int level = level();
		for (int i = 0; i < N; i++) {
			String now = System.getProperty(GiBudget.KNOBS[i]);
			if (ours[i] == null) {
				if (now != player[i]) player[i] = GiBudget.adopt(i, now, level, now == FOUND[i]);
			} else if (now != ours[i]) {
				player[i] = GiBudget.adopt(i, now, level, now == FOUND[i]);
				ours[i] = null;
				// a knob the budget had lowered and the player has now set: their setting stays
				// (only the knobs the budget lowers: the scale and the features)
				if (i == GiBudget.SCALE) state = GiBudget.forget(state, GiBudget.SCALE_STEP);
				else if (i >= GiBudget.FEATURE0) state = GiBudget.forget(state, i - GiBudget.FEATURE0);
			}
		}
	}

	private static void write(int i, String want) {
		String key = GiBudget.KNOBS[i];
		if (want == null || want.equals(player[i])) {
			// the player's value, or nothing: put back what was found if this class had replaced it
			if (ours[i] != null) restore(i);
			return;
		}
		if (ours[i] != null && ours[i].equals(want)) return;
		String mine = new String(want); // a fresh instance: adopt() tells it from the player's own, even with the same text
		System.setProperty(key, mine);
		ours[i] = mine;
	}

	private static void restore(int i) {
		String key = GiBudget.KNOBS[i];
		if (System.getProperty(key) == ours[i]) {
			if (player[i] == null) System.clearProperty(key);
			else System.setProperty(key, player[i]);
		}
		ours[i] = null;
	}

	/** The test switch went off: every knob as found, the budget forgotten. */
	private static void release() {
		for (int i = 0; i < N; i++) if (ours[i] != null) restore(i);
		state = GiBudget.State.START;
		engaged = false;
		text = "";
	}

	private static int scalePercent(String value, int autoPercent) {
		if (value == null || value.equals("auto")) return autoPercent;
		try {
			return Integer.parseInt(value.trim());
		} catch (NumberFormatException e) {
			return autoPercent;
		}
	}

	private static boolean on(String value, int feature) {
		return value == null ? GiBudget.FEATURE_DEFAULTS[feature] : value.trim().equalsIgnoreCase("true");
	}

	/** Hold frame rate's target in effect (GiBudget.targetFps). */
	static int targetFps() {
		return GiBudget.targetFps(Live.i(BUDGET_FPS, GiBudget.TARGET_DEFAULT), mcopt.metal.shade.taa.TaaConfig.drsFps());
	}

	/** The budget's frame: measurements in, one GiBudget step, the result kept in state. */
	private static void govern(String[] base, int autoPercent) {
		float budget = GiBudget.budgetMs(targetFps());
		float frame = (float) (mcopt.metal.shade.taa.ShadeTaa.ON ? mcopt.metal.shade.taa.ShadeTaa.gpuFrameMs() : 0);
		float[] stages = ShadeGiTimings.stages();
		// running now: on before the budget and not dropped (glass and the player's model only under the water mirror's switch)
		int droppable = 0;
		for (int f = 0; f < GiBudget.FEATURES; f++) if (on(base[GiBudget.FEATURE0 + f], f)) droppable |= 1 << f;
		droppable &= ~state.dropped();
		if ((droppable & 1 << GiBudget.WATER) == 0) droppable &= ~(1 << GiBudget.GLASS | 1 << GiBudget.PLAYER);
		int percent = scalePercent(base[GiBudget.SCALE], autoPercent), drops = state.scaleDrops();
		int at = GiBudget.ladderScale(percent, drops);
		int steps = GiBudget.stepsBelow(at);
		float next = steps > 0 ? (float) GiBudget.ladderScale(percent, drops + 1) / at : 1f;
		float up = drops > 0 ? (float) at / GiBudget.ladderScale(percent, drops - 1) : 1f;
		var room = new GiBudget.Room(steps, next * next, up * up, droppable, worldCanLower(), loading());
		// Fresh stage times tell a pass that ran from one that did not (no glass in the scene): a stage whose pass did not run
		// since the last read goes in as 0, absent. GiBudget.measure splits the reflection stage between the water mirror and
		// the rough passes.
		float reflect = ShadeGiTimings.ran(ShadeGiTimings.REFLECT) ? stages[ShadeGiTimings.REFLECT] : 0f;
		float glass = ShadeGiTimings.ran(ShadeGiTimings.GLASS) || ShadeGiTimings.ran(ShadeGiTimings.GLASS_BLEND)
			? stages[ShadeGiTimings.GLASS] + stages[ShadeGiTimings.GLASS_BLEND] : 0f;
		float shafts = ShadeGiTimings.ran(ShadeGiTimings.SHAFTS) ? stages[ShadeGiTimings.SHAFTS] : 0f;
		var measure = GiBudget.measure(frame, stages[ShadeGiTimings.TRACE], reflect, glass, shafts, ShadeGiTimings.timed(), droppable,
			ShadePbr.strength("specular") > 0);
		var before = state;
		state = GiBudget.step(state, measure, budget, room);
		if (state.stack().length != before.stack().length) note(before, state, measure, budget, reflect, glass);
	}

	/**
	 * One log line for each thing the budget lowers or puts back, with the measurement it acted on: the budget changes what is
	 * drawn, and without the line a log cannot say which step it took or why. Changes are at least SETTLE frames apart.
	 */
	private static void note(GiBudget.State before, GiBudget.State after, GiBudget.Measure m, float budget, float reflect, float glass) {
		boolean lowered = after.stack().length > before.stack().length;
		int i = lowered ? after.stack().length - 1 : GiBudget.restoreIndex(before);
		int action = (lowered ? after : before).stack()[i];
		float ms = (lowered ? after : before).saved()[i];
		StringBuilder down = new StringBuilder();
		for (int a : after.stack()) down.append(down.length() > 0 ? " " : "").append(a == GiBudget.SCALE_STEP ? "rays" : GiBudget.FEATURE_NAMES[a]);
		System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI budget: %s %s (%.2f ms predicted; frame %.2f of %.2f ms, trace %.2f, "
			+ "reflections %.2f, glass %.2f); lowered now: %s", lowered ? "lowered" : "restored",
			action == GiBudget.SCALE_STEP ? "rays" : GiBudget.FEATURE_NAMES[action], ms, m.frameMs(), budget, m.traceMs(), reflect, glass,
			down.length() > 0 ? down : "nothing"));
	}

	/** Sections waiting for the world's mesh compiler above which the world counts as loading (a block edit queues a few). */
	private static final int WORLD_QUEUE = 8;

	/**
	 * The world or path tracing is still loading, so the frame time says nothing about the steady cost: the world's section
	 * compiler has a backlog (joining, a teleport, a long move), the GI scene is still being built or has a backlog of section
	 * builds (ShadeChunkGi.loading), a GI pipeline was waited for or built in the last second (ShadeGiTimings), or the terrain's
	 * own pipelines are still being prewarmed.
	 */
	private static boolean loading() {
		var mc = net.minecraft.client.Minecraft.getInstance();
		if (mc.level == null || mc.levelRenderer == null) return true;
		var sections = mc.levelRenderer.sectionRenderDispatcher();
		if (sections != null && sections.getCompileQueueSize() > WORLD_QUEUE) return true;
		return ShadeChunkGi.loading() || ShadeGiTimings.pipelinesBuilding() || mcopt.metal.shade.terrain.ShadeTerrain.prewarming();
	}

	/** The world's dynamic resolution can still lower its own scale this frame (then it goes first). */
	private static boolean worldCanLower() {
		var taa = mcopt.metal.shade.taa.ShadeTaa.current();
		if (taa == null || ShadeResolution.fixed() || !mcopt.metal.shade.taa.TaaConfig.drs()) return false;
		return taa.scale() > mcopt.metal.shade.taa.TaaConfig.SCALE_MIN + 1e-3f;
	}

	private static String status(int level, String[] base, int autoPercent) {
		StringBuilder s = new StringBuilder(ShadeLang.t("nivel ", "level ")).append(GiBudget.LEVEL_NAMES[level]);
		if (!Live.b(BUDGET, false)) return s.toString();
		s.append(String.format(Locale.ROOT, ShadeLang.t(" · objetivo %d fps", " · budget %d fps"), targetFps()));
		if (state.scaleDrops() > 0) {
			s.append(ShadeLang.t(" · rayos ", " · rays ")).append(GiBudget.ladderScale(scalePercent(base[GiBudget.SCALE], autoPercent), state.scaleDrops()))
				.append('%');
		}
		int dropped = state.dropped();
		if (dropped != 0) {
			s.append(ShadeLang.t(" · sin", " · off"));
			for (int f = 0; f < GiBudget.FEATURES; f++) if ((dropped & 1 << f) != 0) s.append(' ').append(GiBudget.FEATURE_NAMES[f]);
		}
		return s.toString();
	}

	/** F3's quality line ("level quality · budget 60 fps · rays 40% · off glass"), or "" while the levels are off. */
	static String debugPart() {
		return engaged ? text : "";
	}
}
