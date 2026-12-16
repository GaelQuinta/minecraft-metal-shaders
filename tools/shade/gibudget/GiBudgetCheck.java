// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
package mcopt.metal.shade;

import java.util.Locale;
import java.util.Random;

/**
 * Offline checks of path-traced lighting's quality levels and frame budget (GiBudget): each decision as a pure function of
 * the measured stage times, the target and the state, and a closed loop on a model of the frame that must settle without
 * oscillating. Run by tools/shade/gibudget/check.sh.
 */
public class GiBudgetCheck {
	static int checks;

	static void check(boolean ok, String what) {
		if (!ok) throw new AssertionError(what);
		checks++;
	}

	static final int ALL = (1 << GiBudget.FEATURES) - 1;
	static final float BUDGET = 1000f / 60f; // 16.67 ms
	/** Frames from one drop to the next while the frame stays over: the over count starts again at each change. */
	static final int GAP = Math.max(GiBudget.SETTLE, GiBudget.OVER_FRAMES);

	static float[] features(float water, float glass, float shafts) {
		float[] f = new float[GiBudget.FEATURES];
		f[GiBudget.WATER] = water;
		f[GiBudget.GLASS] = glass;
		f[GiBudget.SHAFTS] = shafts;
		return f;
	}

	/** Runs n frames of the same measurement and room; returns the state and counts the changes in changes[0]. */
	static GiBudget.State run(GiBudget.State s, GiBudget.Measure m, GiBudget.Room r, int n, int[] changes) {
		for (int i = 0; i < n; i++) {
			GiBudget.State next = GiBudget.step(s, m, BUDGET, r);
			if (next.stack().length != s.stack().length) changes[0]++;
			s = next;
		}
		return s;
	}

	public static void main(String[] args) {
		if (args.length > 0 && args[0].equals("absent")) { // the absent, unknown and dependent features alone
			absent();
			System.out.println("OK " + checks + " checks: absent features, dependencies, the saving checked" + absentLog);
			return;
		}
		if (args.length > 0 && args[0].equals("replay")) { // the in-game replay alone
			replay();
			System.out.println("OK " + checks + " checks: in-game replay" + replayLog);
			return;
		}
		levels();
		custom();
		decisions();
		absent();
		target();
		closedLoop();
		replay();
		System.out.println("OK " + checks + " checks: levels, custom, preset follow, governor decisions, absent features and dependencies, Hold at targets, closed loop settles without oscillating, in-game replay" + absentLog + replayLog);
	}

	static void levels() {
		check(GiBudget.KNOBS.length == GiBudget.FEATURE0 + GiBudget.FEATURES, "one knob per feature");
		check(GiBudget.FEATURE_NAMES.length == GiBudget.FEATURES && GiBudget.FEATURE_DEFAULTS.length == GiBudget.FEATURES, "feature tables");
		for (int k = 0; k < GiBudget.KNOBS.length; k++) check(GiBudget.levelValue(GiBudget.OFF, k) == null, "off sets nothing: " + GiBudget.KNOBS[k]);
		check(GiBudget.level(null) == GiBudget.OFF && GiBudget.level("junk") == GiBudget.OFF, "unknown level is off");
		// the shader preset implies the level, by the preset's own names (Shade.TIER 0..3: performance, balanced, quality, ultra)
		String[] presets = {"performance", "balanced", "quality", "ultra"};
		for (int tier = 0; tier < 4; tier++) {
			check(GiBudget.LEVEL_NAMES[GiBudget.levelFor("auto", tier)].equals(presets[tier]), "preset " + presets[tier] + " implies its own level");
			check(GiBudget.levelFor(null, tier) == GiBudget.levelFor("auto", tier) && GiBudget.levelFor("junk", tier) == GiBudget.levelFor("auto", tier),
				"unset or unknown override follows the preset");
			check(GiBudget.levelFor("off", tier) == GiBudget.OFF, "override off");
			for (int l = 1; l < GiBudget.LEVEL_NAMES.length; l++) check(GiBudget.levelFor(GiBudget.LEVEL_NAMES[l], tier) == l, "override alone wins over the preset");
		}
		check(GiBudget.LEVEL_NAMES.length == 5, "one level per shader preset, and off");
		for (int l = 1; l < GiBudget.LEVEL_NAMES.length; l++) {
			check(GiBudget.level(GiBudget.LEVEL_NAMES[l]) == l, "level by name " + l);
			int scale = Integer.parseInt(GiBudget.levelValue(l, GiBudget.SCALE));
			check(GiBudget.LADDER[GiBudget.ladderIndex(scale)] == scale, "level scale on the ladder " + scale);
			int bounces = Integer.parseInt(GiBudget.levelValue(l, GiBudget.BOUNCES));
			check(bounces >= 1 && bounces <= 8, "bounces in range");
			String range = GiBudget.levelValue(l, GiBudget.RANGE);
			check(range.equals("32") || range.equals("64") || range.equals("96"), "range is a choice of the page");
			check(GiBudget.levelValue(l, GiBudget.PIXEL_SAMPLES).equals("1"), "one ray per pixel in every level (more multiplies the trace)");
			// the earlier quality row by the author's names: held lights and metal bounces off only in performance, polished
			// metals and models from quality, plants in ultra
			check(GiBudget.levelValue(l, GiBudget.MOVING).equals(l >= GiBudget.BALANCED ? "true" : "false"), "held lights from balanced");
			check(GiBudget.levelValue(l, GiBudget.CONDUCTORS).equals(l >= GiBudget.BALANCED ? "true" : "false"), "metal bounces from balanced");
			check(GiBudget.levelValue(l, GiBudget.POLISHED).equals(l >= GiBudget.QUALITY ? "true" : "false"), "polished metals from quality");
			check(GiBudget.levelValue(l, GiBudget.MODELS).equals(l >= GiBudget.QUALITY ? "true" : "false"), "models from quality");
			check(GiBudget.levelValue(l, GiBudget.PLANTS).equals(l == GiBudget.ULTRA ? "true" : "false"), "plants in ultra");
			for (int k = GiBudget.DISTANT; k < GiBudget.KNOBS.length; k++) {
				if (k == GiBudget.GLASS_SCALE || k == GiBudget.PIXEL_SAMPLES || k == GiBudget.CATCH_UP) continue;
				String v = GiBudget.levelValue(l, k);
				check(v.equals("true") || v.equals("false"), "switch text " + GiBudget.KNOBS[k]);
			}
			String glassScale = GiBudget.levelValue(l, GiBudget.GLASS_SCALE);
			check(glassScale.equals("1") || glassScale.equals("2"), "glass scale 1 or 2");
			check(glassScale.equals(l >= GiBudget.QUALITY ? "1" : "2"), "glass mirror at half resolution below quality");
			// the playtest of 12 December 2026: catch-up rays in every level, on a larger share of the screen level by level;
			// real block models and the glass mirror from balanced; every light method of the page from quality
			check(GiBudget.levelValue(l, GiBudget.CATCH_UP).equals(new String[] {"2", "5", "10", "20"}[l - 1]), "catch-up rays 2, 5, 10, 20%");
			check(GiBudget.levelValue(l, GiBudget.BLOCK_MODELS).equals(l >= GiBudget.BALANCED ? "true" : "false"), "block models from balanced");
			check(GiBudget.levelValue(l, GiBudget.LIGHT_CACHE).equals(l >= GiBudget.BALANCED ? "true" : "false"), "light cache from balanced");
			check(GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.GLASS).equals(l >= GiBudget.BALANCED ? "true" : "false"), "glass mirror from balanced");
			check(GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.MANY).equals(l >= GiBudget.QUALITY ? "true" : "false"), "many lights from quality");
			// traced shafts are in no level (the mod's own volumetric light gives the same beams); the look switches and the
			// Nether's ambient, which bring traced light in line with the mod's look, are in every level
			check(GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.SHAFTS).equals("false"), "no level turns traced shafts on");
			// the cloud-dimmed sun (about 7.5% of the trace while clouds cast a shadow) from quality
			check(GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.LOOK_CLOUD_SUN).equals(l >= GiBudget.QUALITY ? "true" : "false"), "cloud-dimmed sun from quality");
			// bounce sample reuse (about 17% more trace) from quality
			check(GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.BOUNCE_REUSE).equals(l >= GiBudget.QUALITY ? "true" : "false"), "bounce reuse from quality");
			for (int f : new int[] {GiBudget.LOOK_SKY, GiBudget.LOOK_LAMPS, GiBudget.DIMENSIONS})
				check(GiBudget.levelValue(l, GiBudget.FEATURE0 + f).equals("true"), "every level follows the mod's look: " + GiBudget.FEATURE_NAMES[f]);
			check(GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.PLAYER_LIGHT).equals(l >= GiBudget.BALANCED ? "true" : "false"), "player in the light from balanced");
			// the built-in materials add 0.35 ms on top of quality in an ordinary view (1.09 ms at worst): quality and ultra
			check(GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.MATERIALS).equals(l >= GiBudget.QUALITY ? "true" : "false"), "materials from quality");
			// far range brings distant terrain; glass and the player only run under the water mirror
			if (GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.FAR).equals("true"))
				check(GiBudget.levelValue(l, GiBudget.DISTANT).equals("true"), "far range with distant terrain");
			if (GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.GLASS).equals("true"))
				check(GiBudget.levelValue(l, GiBudget.FEATURE0 + GiBudget.WATER).equals("true"), "glass under the water mirror");
		}
		// each level costs no less than the one below it: scale and bounces never fall, no feature turns off going up
		for (int l = 2; l < GiBudget.LEVEL_NAMES.length; l++) {
			check(Integer.parseInt(GiBudget.levelValue(l, GiBudget.SCALE)) >= Integer.parseInt(GiBudget.levelValue(l - 1, GiBudget.SCALE)), "scale rises");
			check(Integer.parseInt(GiBudget.levelValue(l, GiBudget.BOUNCES)) >= Integer.parseInt(GiBudget.levelValue(l - 1, GiBudget.BOUNCES)), "bounces rise");
			for (int k = GiBudget.DISTANT; k < GiBudget.KNOBS.length; k++)
				if (k != GiBudget.GLASS_SCALE && k != GiBudget.PIXEL_SAMPLES && k != GiBudget.CATCH_UP) check(!GiBudget.levelValue(l - 1, k).equals("true") || GiBudget.levelValue(l, k).equals("true"), "features only add: " + GiBudget.KNOBS[k]);
			check(Integer.parseInt(GiBudget.levelValue(l, GiBudget.CATCH_UP)) >= Integer.parseInt(GiBudget.levelValue(l - 1, GiBudget.CATCH_UP)), "catch-up rays rise");
		}
		check(GiBudget.ladderIndex(100) == 0 && GiBudget.ladderIndex(45) == 2 && GiBudget.ladderIndex(10) == GiBudget.LADDER.length - 1, "ladder index");
		// The player's 42% and 37.5% (38) sit between rungs: the first budget step lands on the rung below, the rungs keep theirs.
		check(GiBudget.ladderScale(42, 0) == 42 && GiBudget.ladderScale(42, 1) == 40 && GiBudget.ladderScale(42, 2) == 33
			&& GiBudget.ladderScale(38, 1) == 33 && GiBudget.ladderScale(38, 9) == 25 && GiBudget.ladderScale(50, 1) == 40
			&& GiBudget.stepsBelow(42) == 3 && GiBudget.stepsBelow(50) == 3 && GiBudget.stepsBelow(25) == 0, "scales between the rungs");
	}

	/** The preset row's Custom: a knob the player set to a value the level does not give; a value equal to the level's follows it. */
	static void custom() {
		int n = GiBudget.KNOBS.length;
		String[] none = new String[n];
		for (int l = 0; l < GiBudget.LEVEL_NAMES.length; l++) check(!GiBudget.custom(none, l), "nothing set: not custom, level " + l);
		int water = GiBudget.FEATURE0 + GiBudget.WATER, materials = GiBudget.FEATURE0 + GiBudget.MATERIALS;
		for (int l = GiBudget.PERFORMANCE; l <= GiBudget.ULTRA; l++) {
			// every knob set to the level's own value (any case or spacing): follows the level
			String[] same = new String[n];
			for (int k = 0; k < n; k++) same[k] = " " + GiBudget.levelValue(l, k).toUpperCase() + " ";
			check(!GiBudget.custom(same, l), "values equal to the level's follow it, level " + l);
			for (int k = 0; k < n; k++) check(!GiBudget.handSet(k, same[k], l), "equal value not hand-set " + GiBudget.KNOBS[k]);
			// one knob set otherwise: custom, and that knob alone is hand-set
			String[] one = none.clone();
			one[water] = GiBudget.levelValue(l, water).equals("true") ? "false" : "true";
			check(GiBudget.custom(one, l), "a changed switch makes it custom, level " + l);
			check(GiBudget.handSet(water, one[water], l) && !GiBudget.handSet(materials, one[materials], l), "only the changed knob is hand-set");
			String[] scale = none.clone();
			scale[GiBudget.SCALE] = "100";
			check(GiBudget.custom(scale, l), "a changed trace scale makes it custom");
			scale[GiBudget.SCALE] = "auto";
			check(GiBudget.custom(scale, l), "auto is not a level's scale: custom");
		}
		// with the levels off every set value is the player's, and nothing is custom
		String[] set = none.clone();
		set[water] = "true";
		check(GiBudget.handSet(water, "true", GiBudget.OFF) && !GiBudget.custom(set, GiBudget.OFF), "off: values are the player's, never custom");
		// the same value is custom under one level and follows another (materials: off in balanced, on in quality)
		set = none.clone();
		set[materials] = "true";
		check(GiBudget.custom(set, GiBudget.BALANCED) && !GiBudget.custom(set, GiBudget.QUALITY), "materials on: custom in balanced, not in quality");
		check(GiBudget.same(null, null) && !GiBudget.same(null, "x") && !GiBudget.same("x", null) && GiBudget.same("True", "true "), "same");
		follow();
	}

	/**
	 * A setting put back to the preset's value in the game, or every setting after "Reset page", follows later preset changes
	 * (GiBudget.adopt, as ShadeGiQuality.adopt applies it, then its base and custom): before, such a value was kept as the
	 * player's, so the next preset kept it and the row showed Custom.
	 */
	static void follow() {
		int n = GiBudget.KNOBS.length, reuse = GiBudget.FEATURE0 + GiBudget.BOUNCE_REUSE;
		// shared bounces set back to On at quality (its level's value), then balanced is chosen: off, as balanced gives, and not custom
		String[] player = new String[n];
		player[reuse] = GiBudget.adopt(reuse, new String("true"), GiBudget.QUALITY, false);
		check(player[reuse] == null, "a value set back to the level's follows it");
		check(base(reuse, player[reuse], GiBudget.BALANCED).equals("false") && !GiBudget.custom(player, GiBudget.BALANCED),
			"set back to the preset's value, then another preset: that preset's value, not Custom");
		// "Reset page" writes every knob's level value: each follows, and every other level then gives its own values
		for (int l = GiBudget.PERFORMANCE; l <= GiBudget.ULTRA; l++) {
			String[] reset = new String[n];
			for (int k = 0; k < n; k++) reset[k] = GiBudget.adopt(k, new String(GiBudget.levelValue(l, k)), l, false);
			for (int m = GiBudget.PERFORMANCE; m <= GiBudget.ULTRA; m++) {
				check(!GiBudget.custom(reset, m), "after Reset page at level " + l + ", level " + m + " is not Custom");
				for (int k = 0; k < n; k++) check(base(k, reset[k], m).equals(GiBudget.levelValue(m, k)), "after Reset page every knob follows: " + GiBudget.KNOBS[k]);
			}
		}
		// a value the level does not give stays the player's; one the game started with stays theirs even when equal
		check("false".equals(GiBudget.adopt(reuse, "false", GiBudget.QUALITY, false)), "a value the level does not give is the player's");
		String saved = new String("true");
		check(GiBudget.adopt(reuse, saved, GiBudget.QUALITY, true) == saved && base(reuse, saved, GiBudget.BALANCED).equals("true"),
			"a saved value equal to the level's stays the player's through a preset change, as the author's saved lines do");
		check(GiBudget.adopt(reuse, null, GiBudget.QUALITY, false) == null && "true".equals(GiBudget.adopt(reuse, "true", GiBudget.OFF, false)),
			"unset follows; with the levels off every value is the player's");
	}

	/** ShadeGiQuality.base for one knob: the player's value where it differs from the level's, else the level's. */
	static String base(int knob, String player, int level) {
		return GiBudget.handSet(knob, player, level) ? player : GiBudget.levelValue(level, knob);
	}

	static void decisions() {
		int[] changes = {0};
		GiBudget.Room room = new GiBudget.Room(3, 0.64f, 1f, ALL, false, false);
		// no measurement yet: nothing moves
		GiBudget.State s = run(GiBudget.State.START, new GiBudget.Measure(0, 4, features(1, 3.4f, 0.7f)), room, 1000, changes);
		check(changes[0] == 0, "no measurement, no change");
		// under budget with nothing lowered: nothing moves
		s = run(GiBudget.State.START, new GiBudget.Measure(14f, 4, features(1, 3.4f, 0.7f)), room, 5000, changes);
		check(changes[0] == 0 && s.stack().length == 0, "under budget, no change");
		// between the band's edges (86-96.5%): nothing moves
		s = run(GiBudget.State.START, new GiBudget.Measure(15.5f, 4, features(1, 3.4f, 0.7f)), room, 5000, changes);
		check(changes[0] == 0, "inside the band, no change");

		// over: the trace scale first, after OVER_FRAMES frames
		GiBudget.Measure over = new GiBudget.Measure(20f, 4, features(1, 3.4f, 0.7f));
		s = GiBudget.State.START;
		for (int i = 0; i < GiBudget.OVER_FRAMES - 1; i++) s = GiBudget.step(s, over, BUDGET, room);
		check(s.stack().length == 0, "nothing before OVER_FRAMES");
		s = GiBudget.step(s, over, BUDGET, room);
		check(s.stack().length == 1 && s.stack()[0] == GiBudget.SCALE_STEP, "scale first");
		check(Math.abs(s.saved()[0] - 4 * (1 - 0.64f)) < 1e-4, "scale saving from the trace and the pixel share");
		// still over, the frame falling by what each step saves: with no single step reaching the aim, the costliest feature goes, the
		// glass mirror (measured) before the water mirror it runs under, then the materials (1.1 ms estimated, no stage of their
		// own) before the water mirror (1 ms); not before GAP frames after each change. (The player's model is off here: with it
		// the water mirror would cost the same 1.1 ms as the materials.)
		int noPlayer = ALL & ~(1 << GiBudget.PLAYER);
		s = GiBudget.State.START;
		int[] order = new int[4];
		int got = 0, lastAt = -1;
		boolean gaps = true;
		for (int i = 0; i < 6 * GAP && got < order.length; i++) {
			float frame = 24f;
			for (float v : s.saved()) frame -= v;
			int dropped = s.dropped(), drops = s.scaleDrops();
			int on = noPlayer & ~dropped & ((dropped & 1 << GiBudget.WATER) != 0 ? ~(1 << GiBudget.GLASS) : ALL);
			GiBudget.State next = GiBudget.step(s, new GiBudget.Measure(frame, 4, features(1, 3.4f, 0.7f)), BUDGET,
				new GiBudget.Room(3 - drops, drops == 0 ? 0.64f : 0.68f, 1f, on, false, false));
			if (next.stack().length > s.stack().length) {
				order[got++] = next.stack()[next.stack().length - 1];
				if (lastAt >= 0 && i - lastAt < GAP) gaps = false;
				lastAt = i;
			}
			s = next;
		}
		check(got == 4 && order[0] == GiBudget.SCALE_STEP && order[1] == GiBudget.GLASS && order[2] == GiBudget.MATERIALS && order[3] == GiBudget.WATER,
			"scale, then glass, the materials, water: " + java.util.Arrays.toString(order));
		check(gaps, "settle after each change");
		check(s.scaleDrops() == 1 && s.dropped() == (1 << GiBudget.GLASS | 1 << GiBudget.MATERIALS | 1 << GiBudget.WATER), "state masks");
		check(Math.abs(s.saved()[3] - 1f) < 1e-4, "each drop keeps the saving it was predicted");
		// the restores and forget below start from scale, glass (3.4), water (1.0)
		s = new GiBudget.State(new int[] {GiBudget.SCALE_STEP, GiBudget.GLASS, GiBudget.WATER}, new float[] {1.44f, 3.4f, 1f}, 0, 0, 0, 0, 0, false);
		GiBudget.Room room3 = new GiBudget.Room(2, 0.68f, 1f, ALL & ~(1 << GiBudget.GLASS | 1 << GiBudget.MATERIALS), false, false);
		// a second scale step only after SCALE_DWELL frames since the first
		GiBudget.State t = GiBudget.State.START;
		GiBudget.Room scaleOnly = new GiBudget.Room(3, 0.64f, 1f, 0, false, false);
		int[] at = new int[3];
		int k = 0;
		for (int i = 0; i < 3 * GiBudget.SCALE_DWELL && k < 3; i++) {
			GiBudget.State next = GiBudget.step(t, over, BUDGET, scaleOnly);
			if (next.stack().length > t.stack().length) at[k++] = i;
			t = next;
		}
		check(k >= 2 && at[1] - at[0] >= GiBudget.SCALE_DWELL, "scale steps at least SCALE_DWELL apart");

		// the world's resolution can still go lower: GI waits
		changes[0] = 0;
		run(GiBudget.State.START, over, new GiBudget.Room(3, 0.64f, 1f, ALL, true, false), 5000, changes);
		check(changes[0] == 0, "world resolution first");
		// over, but nothing would save MIN_SAVING (GI cheap, cheap features only): hold
		changes[0] = 0;
		int cheap = 1 << GiBudget.PLAYER | 1 << GiBudget.ENTITIES | 1 << GiBudget.HIGHLIGHTS;
		run(GiBudget.State.START, new GiBudget.Measure(25f, 0.3f, new float[GiBudget.FEATURES]), new GiBudget.Room(0, 1f, 1f, cheap, false, false), 5000, changes);
		check(changes[0] == 0, "nothing worth dropping: hold");
		// estimates for features inside the trace: many lights about 0.16 of a trace with them, paired a tenth
		GiBudget.Measure inside = new GiBudget.Measure(20f, 10f, new float[GiBudget.FEATURES]);
		check(Math.abs(GiBudget.cost(GiBudget.MANY, inside) - 10f * 0.19f / 1.19f) < 1e-3, "many lights estimate");
		check(Math.abs(GiBudget.cost(GiBudget.PAIRED, inside) - 1f) < 1e-3, "paired estimate");
		check(GiBudget.cost(GiBudget.GLASS, inside) == 3.4f, "glass estimate without a measurement");
		check(Math.abs(GiBudget.cost(GiBudget.LOOK_CLOUD_SUN, inside) - 10f * 0.075f / 1.075f) < 1e-3, "cloud-dimmed sun estimate: 7.5% more trace, within the trace measured");
		check(Math.abs(GiBudget.cost(GiBudget.BOUNCE_REUSE, inside) - 10f * 0.17f / 1.17f) < 1e-3, "bounce reuse estimate: 17% more trace");

		// restore: newest first, once the frame plus its saving stays under 86% for UNDER_FRAMES
		// s holds scale, glass (3.4), water (1.0). A frame of 10 ms: 10 + 1.0 <= 14.33 -> water back first.
		GiBudget.Measure light = new GiBudget.Measure(10f, 3f, features(0, 0, 0.7f));
		GiBudget.State r = s;
		int i0 = 0;
		while (r.stack().length == 3 && i0 < 10000) { r = GiBudget.step(r, light, BUDGET, room3); i0++; }
		check(r.stack().length == 2 && r.stack()[1] == GiBudget.GLASS, "water restored first (newest)");
		check(i0 >= GiBudget.UNDER_FRAMES, "not before UNDER_FRAMES");
		// glass next: 10 + 3.4 = 13.4 <= 14.33
		int i1 = 0;
		while (r.stack().length == 2 && i1 < 10000) { r = GiBudget.step(r, light, BUDGET, room3); i1++; }
		check(r.stack().length == 1 && r.stack()[0] == GiBudget.SCALE_STEP, "glass restored next");
		// the scale last, and only SCALE_DWELL after the scale change (that run of frames is long past here)
		int i2 = 0;
		while (r.stack().length == 1 && i2 < 10000) { r = GiBudget.step(r, light, BUDGET, room3); i2++; }
		check(r.stack().length == 0 && r.sinceScale() == 0, "scale restored last, and its dwell restarts");
		// hysteresis: a frame of 13.5 ms with glass (3.4) dropped would be 16.9 > 14.33 if restored: glass stays out
		GiBudget.State g = new GiBudget.State(new int[] {GiBudget.GLASS}, new float[] {3.4f}, 0, 0, 1 << 20, 1 << 20, 0, false);
		changes[0] = 0;
		run(g, new GiBudget.Measure(13.5f, 3, features(0, 0, 0)), room3, 20000, changes);
		check(changes[0] == 0, "no restore that would cross the band");
		// nor one that would land inside the band (12.1 + 3.4 = 15.5 ms, between 86% and 96.5%): noise would then drop it again
		changes[0] = 0;
		run(g, new GiBudget.Measure(12.1f, 3, features(0, 0, 0)), room3, 20000, changes);
		check(changes[0] == 0, "no restore into the band");
		// and a loop on the edge: a frame that is over with glass on and inside the band without it never flips back and forth
		GiBudget.State e = GiBudget.State.START;
		int flips = 0;
		Random noise = new Random(7);
		for (int i = 0; i < 40000; i++) {
			float frame = (e.dropped() == 0 ? 16.5f : 13.1f) * (1f + 0.02f * (float) noise.nextGaussian());
			GiBudget.State n = GiBudget.step(e, new GiBudget.Measure(frame, 3, features(0, 3.4f, 0)), BUDGET, new GiBudget.Room(0, 1f, 1f, 1 << GiBudget.GLASS & ~e.dropped(), false, false));
			if (n.stack().length != e.stack().length) flips++;
			e = n;
		}
		check(flips == 1, "on the edge: one drop, no flip-flop (" + flips + ")");
		// a drop takes the cheapest step that alone gets the frame to AIM: 17 ms needs 1.5 ms; the glass mirror (1.6 measured)
		// does it, the trace-scale step (4 ms) would land far under the target
		GiBudget.State a = run(GiBudget.State.START, new GiBudget.Measure(17f, 11f, features(0, 1.6f, 0)),
			new GiBudget.Room(2, 0.64f, 1f, 1 << GiBudget.GLASS | 1 << GiBudget.MATERIALS, false, false), GAP, changes);
		check(a.stack().length == 1 && a.stack()[0] == GiBudget.GLASS, "cheapest step that gets there: glass, not the scale");
		// restore order: the stages first, the trace scale last, even when a scale step was taken after a stage
		GiBudget.State o = new GiBudget.State(new int[] {GiBudget.SCALE_STEP, GiBudget.WATER, GiBudget.SCALE_STEP}, new float[] {5f, 1f, 3f}, 0, 0, 1 << 20, 1 << 20, 0, false);
		o = run(o, new GiBudget.Measure(12f, 2.5f, features(0, 0, 0)), new GiBudget.Room(1, 0.56f, 0.68f, 0, false, false), GiBudget.UNDER_FRAMES + 10, changes);
		check(o.stack().length == 2 && o.dropped() == 0, "the water mirror comes back before the scale step taken after it");
		// a restore costed by the view it is in: the trace measured now grown by the step's pixels (2.5 ms at 33% -> +1.18 ms at
		// 40%), not the 3 ms it saved where it was taken
		check(Math.abs(GiBudget.restoreCost(o, 1, new GiBudget.Measure(12f, 2.5f, features(0, 0, 0)), new GiBudget.Room(1, 0.56f, 0.68f, 0, false, false)) - 2.5f * (1 / 0.68f - 1)) < 1e-3,
			"scale restore cost from the trace now");
		// loading: nothing moves, and the counts hold
		GiBudget.State l = run(GiBudget.State.START, over, new GiBudget.Room(3, 0.64f, 1f, ALL, false, true), 5000, changes);
		check(l.stack().length == 0 && l.over() == 0, "loading: nothing moves");
		// a backoff: a restore that is dropped again within RECHECK frames doubles the wait before the next restore
		GiBudget.State w = new GiBudget.State(new int[] {GiBudget.GLASS}, new float[] {3.4f}, 0, 0, 0, 1 << 20, 0, true);
		w = run(w, new GiBudget.Measure(20f, 3f, features(0, 3.4f, 0)), new GiBudget.Room(0, 1f, 1f, 1 << GiBudget.WATER, false, false), GAP, changes);
		check(w.stack().length == 2 && w.backoff() == 1, "dropped soon after a restore: backoff 1");
		// forget: the player set a lowered knob
		GiBudget.State f = GiBudget.forget(s, GiBudget.GLASS);
		check(f.stack().length == 2 && f.dropped() == 1 << GiBudget.WATER && f.scaleDrops() == 1, "forget one action");
		check(GiBudget.forget(f, GiBudget.SHAFTS) == f, "forget an action not taken");
	}

	/** The features a level turns on (bit mask). */
	static int levelOn(int level) {
		int on = 0;
		for (int f = 0; f < GiBudget.FEATURES; f++) if (GiBudget.levelValue(level, GiBudget.FEATURE0 + f).equals("true")) on |= 1 << f;
		return on;
	}

	/** One change of a run: the frame it came on (0-based), the action and what it was predicted (or checked) to save. */
	record Change(int frame, int action, float saved, boolean undo) {
		@Override public String toString() {
			return String.format(Locale.ROOT, "%s%s at frame %d (%.3f ms)", undo ? "undo " : "", action == GiBudget.SCALE_STEP ? "scale" : GiBudget.FEATURE_NAMES[action], frame, saved);
		}
	}

	/**
	 * The governor fed as ShadeGiQuality feeds it, the world's resolution at its floor, for n frames: each frame the stage times
	 * (reflection, glass, shafts) go through GiBudget.measure with the features running then (on, less what was dropped, glass
	 * and the player's model only under the water mirror); frame(s) gives the frame time. Scale: the level's trace scale.
	 */
	static java.util.List<Change> govern(int on, int scale, float trace, float reflect, float glass, boolean timed, boolean specular, int n,
		java.util.function.ToDoubleFunction<GiBudget.State> frame) {
		java.util.List<Change> out = new java.util.ArrayList<>();
		GiBudget.State s = GiBudget.State.START;
		for (int i = 0; i < n; i++) {
			int dropped = s.dropped(), drops = s.scaleDrops();
			int running = on & ~dropped & ((on & ~dropped & 1 << GiBudget.WATER) != 0 ? ALL : ~(1 << GiBudget.GLASS | 1 << GiBudget.PLAYER));
			int at = GiBudget.ladderScale(scale, drops), steps = GiBudget.stepsBelow(at);
			float next = steps > 0 ? (float) GiBudget.ladderScale(scale, drops + 1) / at : 1f;
			float up = drops > 0 ? (float) at / GiBudget.ladderScale(scale, drops - 1) : 1f;
			GiBudget.Measure m = GiBudget.measure((float) frame.applyAsDouble(s), trace, reflect, glass, 0f, timed, running, specular);
			GiBudget.State t = GiBudget.step(s, m, BUDGET, new GiBudget.Room(steps, next * next, up * up, running, false, false));
			if (t.stack().length > s.stack().length) out.add(new Change(i, t.stack()[t.stack().length - 1], t.saved()[t.saved().length - 1], false));
			else if (t.stack().length < s.stack().length) out.add(new Change(i, s.stack()[s.stack().length - 1], 0f, true));
			s = t;
		}
		return out;
	}

	static final StringBuilder absentLog = new StringBuilder();
	static int edgeRuns, edgeMost;

	static double sum(float[] v) {
		double t = 0;
		for (float x : v) t += x;
		return t;
	}

	/**
	 * Absent, active and unknown features and the effective dependencies: the three cases of a 60 fps hold with the world's
	 * resolution at its floor and every feature timer reading 0 (the passes did not run: a view with no glass, no water), which
	 * the controller once read as "no measurement" and credited each its estimate, and the rough reflections' drop that changes
	 * nothing while the built-in materials keep their passes running. Then the readout's states (fresh, stale, off, a pass that
	 * stopped), and frames at the band's edge and noisy frames, where no feature may go off and on again.
	 */
	static void absent() {
		int balanced = levelOn(GiBudget.BALANCED), quality = levelOn(GiBudget.QUALITY);
		// Balanced, frame 18.35 ms, trace 7.88 ms: the glass mirror's pass did not run, so dropping it saves nothing; the frame
		// falls only by the ray grid's step. Before: glass at frame 90 for a predicted 3.4 ms, the ray grid only at frame 180.
		// Now: the ray grid (2.517 ms) at 90, which brings the frame under the band.
		var b = govern(balanced, 40, 7.88f, 0f, 0f, true, true, 400, st -> 18.35 - st.scaleDrops() * 2.517);
		absentLog.append("\n  balanced, no glass: ").append(b);
		check(!b.isEmpty() && b.get(0).action() == GiBudget.SCALE_STEP && b.get(0).frame() == GiBudget.OVER_FRAMES - 1,
			"balanced without glass: the ray grid first, at frame " + (GiBudget.OVER_FRAMES - 1) + " (" + b + ")");
		check(!b.isEmpty() && Math.abs(b.get(0).saved() - 7.88f * (1 - (33f / 40) * (33f / 40))) < 1e-3, "balanced: the ray grid's predicted 2.517 ms");
		check(b.size() == 1, "balanced without glass: nothing else (" + b + ")");
		// Quality, frame 16.25 ms (falling by what a step saves), trace 4 ms: the water mirror's switch takes the glass mirror
		// with it. Before: water at frame 90 for a predicted 1.000 ms. Now: the water mirror is offered at what it and the glass
		// mirror and player's model under it save (here 0: neither pass ran), so the built-in materials (1.1 ms, no stage) go.
		var q = govern(quality, 50, 4f, 0f, 0f, true, true, 200, st -> 16.25 - sum(st.saved()));
		absentLog.append("\n  quality, no water, no glass: ").append(q);
		check(!q.isEmpty() && q.get(0).action() == GiBudget.MATERIALS && q.get(0).frame() == GiBudget.OVER_FRAMES - 1,
			"quality: the materials, not the water mirror for 1 ms (" + q + ")");
		// the same with the readout not fresh: the water mirror counted with the glass mirror under it (4.5 ms)
		var qu = govern(quality, 50, 4f, 0f, 0f, false, true, 200, st -> 16.25 - sum(st.saved()));
		absentLog.append("\n  quality, timings unknown: ").append(qu);
		check(!qu.isEmpty() && qu.get(0).action() == GiBudget.MATERIALS, "quality, timings unknown: the materials first (" + qu + ")");
		GiBudget.Measure unknown = GiBudget.measure(16.25f, 4f, 0, 0, 0, false, quality, true);
		check(Math.abs(GiBudget.saving(GiBudget.WATER, unknown, quality) - (1f + 3.4f + 0.1f)) < 1e-4, "the water mirror's drop counts the glass mirror and the player's model");
		check(Math.abs(GiBudget.saving(GiBudget.WATER, unknown, quality & ~(1 << GiBudget.GLASS)) - 1.1f) < 1e-4, "without the glass mirror on, only the water mirror and the player's model");
		// the rough reflections: their switch changes nothing while the built-in materials run the same passes. A view with an
		// iron floor (reflection stage 1.5 ms, the water mirror off by hand), frame 20 ms falling by what each step saved: before,
		// rough at frame 180 for 1.5 ms and nothing saved; now the materials first, and the rough reflections only after them.
		int roughView = quality & ~(1 << GiBudget.WATER | 1 << GiBudget.GLASS | 1 << GiBudget.PLAYER);
		GiBudget.Measure iron = GiBudget.measure(20f, 4f, 1.5f, 0, 0, true, roughView, true);
		check(GiBudget.saving(GiBudget.ROUGH, iron, roughView) == 0f, "rough reflections under the materials: their drop saves nothing");
		check(Math.abs(GiBudget.saving(GiBudget.ROUGH, iron, roughView & ~(1 << GiBudget.MATERIALS)) - 1.5f) < 1e-4, "rough reflections alone: their stage");
		check(Math.abs(GiBudget.saving(GiBudget.MATERIALS, iron, roughView & ~(1 << GiBudget.ROUGH)) - (1.1f + 1.5f)) < 1e-4, "the materials alone take the rough passes with them");
		var r = govern(roughView, 50, 4f, 1.5f, 0f, true, true, 400, st -> {
			// what is really saved: the materials 1.1 ms, the rough passes 1.5 ms once neither runs them; the scale step its 1.44
			int d = st.dropped();
			double f = 20;
			if ((d & 1 << GiBudget.MATERIALS) != 0) f -= 1.1;
			if ((d & 1 << GiBudget.MATERIALS) != 0 && (d & 1 << GiBudget.ROUGH) != 0) f -= 1.5;
			return f - st.scaleDrops() * 4 * (1 - 0.64);
		});
		absentLog.append("\n  quality, iron floor: ").append(r);
		int firstRough = -1, firstMaterials = -1;
		for (int i = 0; i < r.size(); i++) {
			if (r.get(i).action() == GiBudget.ROUGH && firstRough < 0) firstRough = i;
			if (r.get(i).action() == GiBudget.MATERIALS && firstMaterials < 0) firstMaterials = i;
		}
		check(firstMaterials >= 0 && (firstRough < 0 || firstRough > firstMaterials), "iron floor: the rough reflections not before the materials (" + r + ")");
		// the measurement's three states
		GiBudget.Measure none = GiBudget.measure(18f, 8f, 0, 0, 0, true, balanced, true);
		check(GiBudget.cost(GiBudget.GLASS, none) == 0f && GiBudget.cost(GiBudget.WATER, none) == 0f, "fresh at 0: absent, costs nothing");
		check(GiBudget.cost(GiBudget.GLASS, GiBudget.measure(18f, 8f, 0, 2.2f, 0, true, balanced, true)) == 2.2f, "fresh above 0: its time");
		check(GiBudget.cost(GiBudget.GLASS, GiBudget.measure(18f, 8f, 0, 0, 0, false, balanced, true)) == 3.4f, "not fresh: the estimate");
		check(GiBudget.cost(GiBudget.GLASS, GiBudget.measure(18f, 8f, 0, 0, 0, true, balanced & ~(1 << GiBudget.GLASS), true)) == 3.4f,
			"dropped (its stage fading): the estimate, for its restore");
		GiBudget.Measure shared = GiBudget.measure(18f, 4f, 0.6f, 0, 0, true, quality, true);
		check(Math.abs(GiBudget.cost(GiBudget.WATER, shared) - 0.6f) < 1e-6 && Math.abs(GiBudget.cost(GiBudget.ROUGH, shared) - 0.3f) < 1e-6,
			"water and rough in one stage: each its estimate, capped by the stage");
		check(GiBudget.cost(GiBudget.ROUGH, GiBudget.measure(18f, 4f, 0, 0, 0, false, quality, false)) == 0f, "no specular: the rough passes are absent");
		readout();
		// the readout off (a GPU without stage timestamps, the readout broken): every feature at its estimate, as before the fix;
		// the glass mirror goes on its 3.4 ms estimate and, since a drop stays down, stays off until the restore rule brings it back
		var off = govern(balanced, 40, 7.88f, 0f, 0f, false, true, 2000, st -> 18.35 - st.scaleDrops() * 2.517); // (the glass drop saves nothing)
		absentLog.append("\n  balanced, no glass, readout off: ").append(off);
		check(!off.isEmpty() && off.get(0).action() == GiBudget.GLASS && off.get(0).frame() == GiBudget.OVER_FRAMES - 1, "readout off: the estimate, glass first (" + off + ")");
		int glassChanges = 0;
		for (Change c : off) if (c.action() == GiBudget.GLASS) glassChanges++;
		check(glassChanges == 1, "readout off: the glass mirror dropped once and left down (" + off + ")");
		// (0.6 ms over the band's edge is the target itself, so the noisy runs there are the target plus or minus 0.5 ms)
		for (int level = GiBudget.PERFORMANCE; level <= GiBudget.ULTRA; level++)
			for (float trace : new float[] {3f, 6f})
				for (float over : new float[] {0.05f, 0.6f, 1.5f}) {
					edge(level, trace, over, 0f, 11);
					edge(level, trace, over, 0.5f, 12);
				}
		absentLog.append(String.format(Locale.ROOT, "%n  at the band's edge, steady and noisy: %d runs of 120 s, at most %d changes in one, nothing off and on again", edgeRuns, edgeMost));
	}

	/**
	 * The readout's states: fresh only while the timed frame count grows (frozen values say nothing), and a pass that stopped
	 * read as absent at the first read after it stopped, where its average would still be above MIN_SAVING for some 50 frames.
	 */
	static void readout() {
		check(!GiBudget.fresh(0, 0) && GiBudget.fresh(10, 0) && GiBudget.fresh(10, GiBudget.STAGE_FRESH_NANOS - 1)
			&& !GiBudget.fresh(10, GiBudget.STAGE_FRESH_NANOS) && !GiBudget.fresh(-1, 0), "fresh: frames timed and the count grew within a second");
		// a 3.4 ms glass pass averaged as mcgitiming.h averages it, read every 15 frames; it stops at frame 300
		float avg = 0, prev = 0;
		int above = 0, firstAbsent = -1, readFrames = 0;
		for (int i = 0; i < 1200; i++) {
			float v = i < 300 ? 3.4f : 0f;
			avg = i == 0 ? v : avg + GiBudget.STAGE_SMOOTH * (v - avg);
			if (i >= 300 && avg >= GiBudget.MIN_SAVING) above++;
			if ((i + 1) % 15 == 0) {
				boolean faded = GiBudget.faded(prev, avg, i + 1 - readFrames);
				if (i >= 300 && faded && firstAbsent < 0) firstAbsent = i;
				if (i < 300) check(!faded, "running: not faded (frame " + i + ")");
				prev = avg;
				readFrames = i + 1;
			}
		}
		absentLog.append(String.format(Locale.ROOT, "%n  a 3.4 ms pass that stops: its average above %.2f ms for %d frames; read absent %d frames after it stopped",
			GiBudget.MIN_SAVING, above, firstAbsent - 299));
		check(above > 45, "without the fade test a stopped pass would read above MIN_SAVING for a while (" + above + " frames)");
		check(firstAbsent >= 300 && firstAbsent < 300 + 15, "read absent at the first read after it stopped (" + (firstAbsent - 299) + " frames)");
		// a pass still running at a small cost (0.02 ms, glass far off) is not taken for one that stopped
		float small = 0.5f, before = small;
		for (int i = 0; i < 15; i++) small += GiBudget.STAGE_SMOOTH * (0.02f - small);
		check(!GiBudget.faded(before, small, 15), "a pass that runs cheaply is not faded");
		check(GiBudget.faded(0.5f, 0f, 15) && !GiBudget.faded(0f, 0.3f, 15), "0 is faded; a pass that started is not");
	}

	/**
	 * A frame over the band's edge by over ms with everything on, steady or noisy (noise ms either way, uniform), for a level
	 * with every feature at its estimate
	 * except the passes that did not run (glass and water timed at 0) and one whose estimate is too high (the built-in materials
	 * in a view with no metal: they cost nothing). The frame model: the rest, the trace by the pixel share of the ray grid, the
	 * true cost of what runs. No feature may change state more than once within 20 s of frames (at 60 fps), nor the ray grid
	 * step back the way it came within them.
	 */
	static void edge(int level, float trace, float over, float noise, int seed) {
		int on = levelOn(level);
		int scale = Integer.parseInt(GiBudget.levelValue(level, GiBudget.SCALE));
		Random rnd = new Random(seed);
		float[] truth = new float[GiBudget.FEATURES];
		for (int f = 0; f < GiBudget.FEATURES; f++) truth[f] = GiBudget.cost(f, new GiBudget.Measure(0, trace, new float[GiBudget.FEATURES]));
		truth[GiBudget.GLASS] = truth[GiBudget.WATER] = truth[GiBudget.MATERIALS] = 0f;
		// start right at the band's upper edge with everything on
		float sum = 0;
		for (int f = 0; f < GiBudget.FEATURES; f++) if ((on & 1 << f) != 0) sum += truth[f];
		float rest = (float) (GiBudget.DOWN * BUDGET) + over - trace - sum;
		int frames = 60 * 120, window = 60 * 20;
		int[] lastChange = new int[GiBudget.FEATURES + 1];
		java.util.Arrays.fill(lastChange, -1 << 20);
		int quick = 0, changes = 0, lastDir = 0;
		float avg = 0;
		GiBudget.State s = GiBudget.State.START;
		for (int i = 0; i < frames; i++) {
			int dropped = s.dropped(), drops = s.scaleDrops();
			int running = on & ~dropped & ((on & ~dropped & 1 << GiBudget.WATER) != 0 ? ALL : ~(1 << GiBudget.GLASS | 1 << GiBudget.PLAYER));
			int at = GiBudget.ladderScale(scale, drops), steps = GiBudget.stepsBelow(at);
			float pixels = (float) at / scale * at / scale;
			float frame = rest + trace * pixels;
			for (int f = 0; f < GiBudget.FEATURES; f++) if ((running & 1 << f) != 0) frame += truth[f];
			frame += noise * (2 * rnd.nextFloat() - 1);
			avg = i == 0 ? frame : avg + (frame - avg) / 12f;
			float next = steps > 0 ? (float) GiBudget.ladderScale(scale, drops + 1) / at : 1f;
			float up = drops > 0 ? (float) at / GiBudget.ladderScale(scale, drops - 1) : 1f;
			GiBudget.Measure m = GiBudget.measure(avg, trace * pixels, 0f, 0f, 0f, true, running, true);
			GiBudget.State t = GiBudget.step(s, m, BUDGET, new GiBudget.Room(steps, next * next, up * up, running, false, false));
			for (int f = 0; f <= GiBudget.FEATURES; f++) { // (FEATURES: the ray grid's step)
				int was = f < GiBudget.FEATURES ? s.dropped() >> f & 1 : s.scaleDrops(), now = f < GiBudget.FEATURES ? t.dropped() >> f & 1 : t.scaleDrops();
				if (was != now) {
					changes++;
					// (the grid may step down twice, SCALE_DWELL apart: only a step back the other way counts)
					int dir = Integer.signum(now - was);
					if (i - lastChange[f] < window && (f < GiBudget.FEATURES || dir != lastDir)) quick++;
					if (f == GiBudget.FEATURES) lastDir = dir;
					lastChange[f] = i;
				}
			}
			s = t;
		}
		String what = String.format(Locale.ROOT, "%s, trace %.0f ms, %.2f ms over the band's edge, noise %.1f ms", GiBudget.LEVEL_NAMES[level], trace, over, noise);
		edgeRuns++;
		edgeMost = Math.max(edgeMost, changes);
		check(quick == 0, what + ": no feature off and on again within 20 s (" + quick + ")");
		check(changes <= 8, what + ": few changes (" + changes + ")");
	}

	/**
	 * A model of a frame: rest of the frame (non-GI work) plus GI, where GI = base trace scaled by the pixel share of the scale
	 * step, plus each feature's cost while on, with 3% noise. The rest steps up (a heavy scene) and back down. Checks: the
	 * governor ends each phase under the band's upper edge where that is reachable, changes rarely (no oscillation), and puts
	 * everything back once the heavy scene ends.
	 */
	/**
	 * Hold frame rate's own target (the page's "Hold at", mcopt.shade.ptgi.test.budgetFps): 60 while unset, whatever the shaders'
	 * Target FPS (120 at Performance and Balanced); 0 still means the shaders' target. On a frame model of the trace grid alone
	 * (a fixed part and a trace that follows the pixels, as ShadeGiQuality.govern measures it), each target settles on the
	 * highest rung that fits, and a start at 42% or 37.5% (38) steps through 40% and 33%.
	 */
	static void target() {
		check(GiBudget.targetFps(GiBudget.TARGET_DEFAULT, 120) == 60 && GiBudget.targetFps(GiBudget.TARGET_DEFAULT, 60) == 60, "unset: 60, not the shaders' 120");
		for (int t : GiBudget.TARGETS) check(GiBudget.targetFps(t, 120) == t && GiBudget.targetFps(t, 80) == t, "Hold at " + t + " wins over the shaders' target");
		check(GiBudget.targetFps(0, 120) == 120 && GiBudget.targetFps(-1, 80) == 80, "0 (or less) is the shaders' Target FPS, as before");
		check(GiBudget.targetFps(10, 120) == 20 && Math.abs(GiBudget.budgetMs(60) - 1000f / 60f) < 1e-4f && Math.abs(GiBudget.budgetMs(5) - 50f) < 1e-4f, "never under 20 fps");
		boolean listed = false;
		for (int i = 0; i < GiBudget.TARGETS.length; i++) {
			listed |= GiBudget.TARGETS[i] == GiBudget.TARGET_DEFAULT;
			check(i == 0 || GiBudget.TARGETS[i] > GiBudget.TARGETS[i - 1], "targets rise");
		}
		check(listed, "the default is one of the page's targets");
		// a lit village at night, fullscreen on an M4 Pro (in-game: 26.7 ms at 50%, 15.3 ms at 25%): fixed 11.42 ms, trace 15.31 at 50%
		check(settle(50, 11.42f, 15.31f, 30) == 50 && settle(50, 11.42f, 15.31f, 45) == 40 && settle(42, 11.42f, 15.31f, 45) == 40
			&& settle(50, 11.42f, 15.31f, 60) == 25, "village: 30 fps keeps 50%, 45 settles at 40%, 60 at 25%");
		// a lighter scene: 60 fps settles at 40%, where the shaders' 120 (the old target at Balanced) dropped to the bottom rung
		check(settle(50, 8f, 10f, GiBudget.targetFps(GiBudget.TARGET_DEFAULT, 120)) == 40 && settle(50, 8f, 10f, 120) == 25, "default 60 keeps 40%; 120 collapsed to 25%");
		// between the rungs: 42% and 37.5% go to 40% and 33% first
		check(settle(42, 9.5f, 10f, 60) == 40 && settle(38, 10.5f, 10f, 60) == 33 && settle(38, 10.5f, 10f, 30) == 38 && settle(42, 8f, 10f, 60) == 42, "42% and 37.5% step to 40% and 33% (and stay where they fit)");
	}

	/** The trace scale the budget settles on from start percent, for a frame of fixed + trace (at 50%) by pixels, at fps. */
	static int settle(int start, float fixed, float trace50, int fps) {
		float budget = GiBudget.budgetMs(fps);
		GiBudget.State s = GiBudget.State.START;
		float avg = 0;
		for (int i = 0; i < 20000; i++) {
			int drops = s.scaleDrops(), at = GiBudget.ladderScale(start, drops), steps = GiBudget.stepsBelow(at);
			float share = at / 50f, trace = trace50 * share * share;
			avg = i == 0 ? fixed + trace : avg + (fixed + trace - avg) / 12f;
			float next = steps > 0 ? (float) GiBudget.ladderScale(start, drops + 1) / at : 1f;
			float up = drops > 0 ? (float) at / GiBudget.ladderScale(start, drops - 1) : 1f;
			s = GiBudget.step(s, new GiBudget.Measure(avg, trace, new float[GiBudget.FEATURES]), budget, new GiBudget.Room(steps, next * next, up * up, 0, false, false));
		}
		return GiBudget.ladderScale(start, s.scaleDrops());
	}

	static void closedLoop() {
		Random rnd = new Random(1);
		float trace50 = 4f; // trace at 50%, 2 bounces
		float[] featureCost = new float[GiBudget.FEATURES];
		featureCost[GiBudget.WATER] = 1f;
		featureCost[GiBudget.GLASS] = 3.4f;
		featureCost[GiBudget.SHAFTS] = 0.7f;
		featureCost[GiBudget.ROUGH] = 0.3f;
		featureCost[GiBudget.ENTITIES] = 0.15f;
		int on = 1 << GiBudget.WATER | 1 << GiBudget.GLASS | 1 << GiBudget.SHAFTS | 1 << GiBudget.ROUGH | 1 << GiBudget.ENTITIES;
		// GI with everything on is 10.65 ms: 3 + 10.65 fits under 86% of 16.67; 9.5 + 10.65 does not, and needs the scale step
		// and the glass mirror to fit (restoring needs 86%, so a frame that starts inside the band is never "restored" into it)
		float[] restByPhase = {3f, 9.5f, 3f};
		int phaseFrames = 12000;
		GiBudget.State s = GiBudget.State.START;
		int changes = 0;
		float avg = 0;
		for (int phase = 0; phase < 3; phase++) {
			int phaseChanges = 0;
			float lastFrames = 0;
			for (int i = 0; i < phaseFrames; i++) {
				int at = Math.min(1 + s.scaleDrops(), GiBudget.LADDER.length - 1); // starts at 50%
				float share = (float) GiBudget.LADDER[at] / 50f;
				float trace = trace50 * share * share;
				float gi = trace + 1.1f;
				float[] measured = new float[GiBudget.FEATURES];
				int dropped = s.dropped();
				for (int f = 0; f < GiBudget.FEATURES; f++)
					if ((on & ~dropped & 1 << f) != 0) { gi += featureCost[f]; if (f == GiBudget.WATER || f == GiBudget.GLASS || f == GiBudget.SHAFTS) measured[f] = featureCost[f]; }
				float frame = (restByPhase[phase] + gi) * (1f + 0.03f * (float) rnd.nextGaussian());
				avg = i == 0 && phase == 0 ? frame : avg + (frame - avg) / 12f; // the dynamic resolution's 12-frame average
				int steps = GiBudget.LADDER.length - 1 - at;
				float next = steps > 0 ? (float) GiBudget.LADDER[at + 1] / GiBudget.LADDER[at] : 1f;
				float up = at > 1 ? (float) GiBudget.LADDER[at] / GiBudget.LADDER[at - 1] : 1f;
				GiBudget.State n = GiBudget.step(s, new GiBudget.Measure(avg, trace, measured), BUDGET, new GiBudget.Room(steps, next * next, up * up, on & ~dropped, false, false));
				if (n.stack().length != s.stack().length) phaseChanges++;
				s = n;
				if (i >= phaseFrames - 600) lastFrames += (restByPhase[phase] + gi) / 600f;
			}
			changes += phaseChanges;
			check(phaseChanges <= 6, "phase " + phase + ": few changes (" + phaseChanges + ")");
			check(lastFrames <= GiBudget.DOWN * BUDGET, "phase " + phase + ": settles under the band's upper edge (" + lastFrames + " ms)");
			if (phase == 0) check(phaseChanges == 0, "light phase: nothing lowered");
			if (phase == 1) check(s.stack().length > 0, "heavy phase lowers something");
		}
		check(s.stack().length == 0, "light again: everything back (" + s.stack().length + " left)");
		check(changes <= 12, "few changes in all (" + changes + ")");
	}

	/**
	 * A replay of the in-game case that went wrong: the Ultra level held at 60 fps in a lamp-lit hall whose frame is about 29 ms
	 * with nothing lowered. The frame model follows the stage times measured there: a part that does not follow the trace scale
	 * (the rest of the frame, MetalFX's output-size work, compose, refits), a part that does (the trace and what runs at its
	 * size), many lights inside the trace, and each optional stage's own cost. Phases: 12 s of loading (the world, the GI scene
	 * growing 32, 64, 96 blocks and pipelines built on the render thread: hitches to 110 ms and scene builds on the GPU), 60 s
	 * of the hall, a teleport (2 s loading) to a cheap outdoor view for 60 s, another teleport back to the hall for 60 s. The
	 * governor is fed what the game feeds it: the dynamic resolution's 12-frame average with its spike rejection, the trace
	 * stage, and the stages that have a timer. Checks: nothing moves while loading; each hall phase ends at the target with at
	 * most OVERSHOOT of the frame budget to spare; nothing is lowered in the cheap view by the end of it; no change in the last
	 * 20 s of any phase (settled, no oscillation).
	 */
	static final double OVERSHOOT = 0.15;

	static void replay() {
		Random rnd = new Random(26);
		int on = 0;
		for (int f = 0; f < GiBudget.FEATURES; f++)
			if (GiBudget.levelValue(GiBudget.ULTRA, GiBudget.FEATURE0 + f).equals("true")) on |= 1 << f;
		// the hall (frame 29.2 ms at 50% with everything on) and the cheap view (13.3 ms: everything fits under the band again,
		// but only if what a restore costs is judged in this view, not by what the step saved in the hall)
		float[] hall = new float[GiBudget.FEATURES], cheap = new float[GiBudget.FEATURES];
		hall[GiBudget.MATERIALS] = 1.7f; hall[GiBudget.WATER] = 1.1f; hall[GiBudget.PLAYER_LIGHT] = 0.6f; hall[GiBudget.GLASS] = 0.5f;
		hall[GiBudget.ROUGH] = 0.2f; hall[GiBudget.HIGHLIGHTS] = 0.1f; hall[GiBudget.FAR] = 0.1f; hall[GiBudget.ENTITIES] = 0.05f; hall[GiBudget.PAIRED] = 0.05f;
		cheap[GiBudget.MATERIALS] = 0.5f; cheap[GiBudget.WATER] = 0.4f; cheap[GiBudget.PLAYER_LIGHT] = 0.4f; cheap[GiBudget.GLASS] = 0.4f;
		cheap[GiBudget.ROUGH] = 0.1f; cheap[GiBudget.HIGHLIGHTS] = 0.1f; cheap[GiBudget.FAR] = 0.05f;
		// phase: seconds, loading, view (0 hall, 1 cheap)
		double[][] phases = {{12, 1, 0}, {60, 0, 0}, {2, 1, 1}, {60, 0, 1}, {2, 1, 0}, {60, 0, 0}};
		GiBudget.State s = GiBudget.State.START;
		double avg = 0;
		int samples = 0, outliers = 0;
		for (int p = 0; p < phases.length; p++) {
			boolean loading = phases[p][1] != 0, isCheap = phases[p][2] != 0;
			float rest = isCheap ? 5f : 7f, scaled50 = isCheap ? 6f : 17f, trace50 = isCheap ? 5f : 14.5f, many50 = isCheap ? 0.3f : 0.8f;
			float[] cost = isCheap ? cheap : hall;
			double t = 0, settledFrom = phases[p][0] - 20, tailFrom = phases[p][0] - 10, tail = 0;
			int changes = 0, lateChanges = 0, tailFrames = 0;
			while (t < phases[p][0]) {
				int at = Math.min(1 + s.scaleDrops(), GiBudget.LADDER.length - 1); // Ultra traces at 50%
				float share = (float) GiBudget.LADDER[at] / 50f, pixels = share * share;
				int live = on & ~s.dropped();
				// bounce sample reuse, a level feature since these stage times were measured: about 17% more trace while on
				float reuse = (live & 1 << GiBudget.BOUNCE_REUSE) != 0 ? 0.17f * trace50 * pixels : 0;
				float frame = rest + scaled50 * pixels + ((live & 1 << GiBudget.MANY) != 0 ? many50 * pixels : 0) + reuse;
				float[] measured = new float[GiBudget.FEATURES];
				for (int f = 0; f < GiBudget.FEATURES; f++) if ((live & 1 << f) != 0) frame += cost[f];
				if ((live & 1 << GiBudget.GLASS) != 0) measured[GiBudget.GLASS] = cost[GiBudget.GLASS]; // the glass mirror has its own timer
				float steady = frame;
				frame *= 1f + 0.03f * (float) rnd.nextGaussian();
				if (loading) {
					frame += 4f + 10f * rnd.nextFloat(); // scene builds and uploads on the GPU
					if (rnd.nextInt(40) == 0) frame += 40f + 70f * rnd.nextFloat(); // pipelines built on the render thread
				} else if (rnd.nextInt(600) == 0) frame += 35f + 30f * rnd.nextFloat(); // a lone hitch (GC, a screenshot)
				// the dynamic resolution's average: 12 frames, a lone spike over 2.5 times it (and 35 ms) left out
				if (samples >= 4 && frame > Math.max(avg * 2.5, 35)) {
					if (++outliers >= 3) { avg += (frame - avg) / 12; samples++; }
				} else {
					outliers = 0;
					avg = samples == 0 ? frame : avg + (frame - avg) / 12;
					samples++;
				}
				int steps = GiBudget.LADDER.length - 1 - at;
				float next = steps > 0 ? (float) GiBudget.LADDER[at + 1] / GiBudget.LADDER[at] : 1f;
				float up = at > 1 ? (float) GiBudget.LADDER[at] / GiBudget.LADDER[at - 1] : 1f;
				float trace = trace50 * pixels * ((live & 1 << GiBudget.MANY) != 0 ? 1f + many50 / trace50 : 1f) + reuse;
				GiBudget.State n = GiBudget.step(s, new GiBudget.Measure((float) avg, trace, measured), BUDGET,
					new GiBudget.Room(steps, next * next, up * up, live, false, loading));
				if (n.stack().length != s.stack().length) {
					changes++;
					if (t >= settledFrom) lateChanges++;
				}
				s = n;
				if (t >= tailFrom) { tail += steady; tailFrames++; }
				t += frame / 1000.0;
			}
			tail /= Math.max(1, tailFrames);
			String what = "replay phase " + p + (loading ? " (loading)" : isCheap ? " (cheap view)" : " (hall)");
			if (loading) {
				check(changes == 0, what + ": nothing moves while loading (" + changes + " changes)");
				continue;
			}
			check(lateChanges == 0, what + ": settled, no change in its last 20 s (" + lateChanges + ")");
			if (isCheap) {
				check(s.stack().length == 0, what + ": everything put back (" + s.stack().length + " still lowered)");
			} else {
				check(tail <= GiBudget.DOWN * BUDGET, what + ": holds the target (" + String.format("%.2f", tail) + " ms)");
				check(tail >= (1 - OVERSHOOT) * BUDGET, what + ": no overshoot past " + (int) (OVERSHOOT * 100) + "% (" + String.format("%.2f", tail) + " ms)");
			}
			replayLog.append(String.format(Locale.ROOT, "%n  %s: %d changes, last 10 s %.2f ms (%.0f fps), lowered: %s", what, changes, tail, 1000 / tail, lowered(s)));
		}
	}

	static final StringBuilder replayLog = new StringBuilder();

	static String lowered(GiBudget.State s) {
		StringBuilder b = new StringBuilder();
		for (int a : s.stack()) b.append(a == GiBudget.SCALE_STEP ? "scale" : GiBudget.FEATURE_NAMES[a]).append(' ');
		return b.length() == 0 ? "nothing" : b.toString().trim();
	}
}
