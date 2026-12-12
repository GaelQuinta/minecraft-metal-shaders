// Copyright 2026 mcopt-shade contributors. Apache-2.0. Dev tool, not part of the mod.
package mcopt.metal.shade;

/**
 * GiProgress (the progress bar's fill) offline: each phase's share, a fill that never moves backwards through a start-up
 * whose frames ask for more builds as they go, never full before traced light, and the fade. Exit 1 on a failure.
 */
public final class GiProgressCheck {
	private static int failures;

	private static void check(boolean ok, String what) {
		System.out.println((ok ? "ok   " : "FAIL ") + what);
		if (!ok) failures++;
	}

	private static boolean near(float a, float b) {
		return Math.abs(a - b) < 1e-5f;
	}

	public static void main(String[] args) {
		check(near(GiProgress.TRACER + GiProgress.SCENE + GiProgress.SHADERS, 1), "the shares add up to 1");
		float tracer = GiProgress.fraction(false, false, 0, 0);
		check(tracer > 0 && tracer < GiProgress.TRACER, "the tracer's phase shows a small fixed share: " + tracer);
		check(near(GiProgress.fraction(false, false, 5, 9), tracer), "builds already counted do not move the tracer's phase");
		float scene = GiProgress.fraction(true, false, 3, 20);
		check(scene > GiProgress.TRACER && scene < GiProgress.TRACER + GiProgress.SCENE, "the scene's phase: past the tracer's share: " + scene);
		float none = GiProgress.fraction(true, true, 0, 0);
		check(none > GiProgress.TRACER + GiProgress.SCENE, "the shaders' phase with no count yet: a small fixed share past the scene: " + none);
		check(GiProgress.fraction(true, true, 31, 31) <= GiProgress.MOST, "never full before traced light (all asked for built)");
		check(GiProgress.fraction(true, true, 40, 31) <= GiProgress.MOST, "done above asked is clamped");
		check(GiProgress.fraction(true, true, -3, 31) >= none, "a negative count reads as none");
		check(GiProgress.fraction(true, true, 12, 31) < GiProgress.fraction(true, true, 20, 31), "more built, more fill");

		// a start-up as the game reports it: the tracer, the scene, then counts whose total grows as frames find more
		int[][] steps = {{0, 0, 0, 0}, {0, 0, 4, 21}, {1, 0, 15, 21}, {1, 1, 18, 21}, {1, 1, 18, 33}, {1, 1, 25, 33}, {1, 1, 33, 33}, {1, 1, 33, 40}, {1, 1, 40, 40}};
		float shown = 0, last = -1;
		boolean monotonic = true, dipped = false;
		for (int[] s : steps) {
			float raw = GiProgress.fraction(s[0] == 1, s[1] == 1, s[2], s[3]);
			if (raw < shown) dipped = true;
			shown = GiProgress.advance(shown, raw);
			if (shown < last) monotonic = false;
			last = shown;
		}
		check(dipped, "the raw fraction does fall when more builds are asked for (what advance is for)");
		check(monotonic, "the fill shown never moves backwards through that start-up");
		check(shown <= GiProgress.MOST, "and ends short of full: " + shown);
		check(near(GiProgress.advance(0.5f, 2), 1) && near(GiProgress.advance(-1, -2), 0), "advance keeps 0 to 1");

		check(near(GiProgress.fade(0), 1) && near(GiProgress.fade(-5), 1), "the fade starts opaque");
		check(near(GiProgress.fade(GiProgress.FADE_NS / 2), 0.5f), "half way through the fade, half opaque");
		check(near(GiProgress.fade(GiProgress.FADE_NS), 0) && near(GiProgress.fade(10 * GiProgress.FADE_NS), 0), "gone after half a second");

		System.out.println(failures == 0 ? "giprogress: all passed" : "giprogress: " + failures + " failed");
		System.exit(failures == 0 ? 0 : 1);
	}
}
