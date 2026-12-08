// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The sky, sun and light direction the GI resolve is given, frame by frame, through a dusk, a dawn or a storm, computed by
// the mod's own ShadeSky (compiled beside this file with ShadeGiSky, no game classes). check's GI_WEATHER=<table> replays a table through
// the native filter (weather.h). Prints the table on stdout, one frame a line:
//   frame sunY sky.r sky.g sky.b sun.r sun.g sun.b dir.x dir.y dir.z rain thunder
// after a header line "# <kind> fps=<f> phase=<p> frames=<n>". Checks of the inputs themselves go to stderr; a failure
// exits 1.
//
//   java Weather dusk <fps> <phase> [rain [thunder]]   the sun from 0.12 above the horizon to 0.30 below (the moon fully
//                                     in), a moon phase 0-7, under a held rain and thunder level (default 0)
//   java Weather dawn <fps> <phase> [rain [thunder]]   the same backwards in sun height, time running forward (the moon
//                                     sets, the sun rises)
//   java Weather rain <fps> <day|night> <phase>   time held; rain 0 -> 1, then thunder 0 -> 1, then both back to 0
//   java Weather moon <phase>         only the moon's light and the sky at midnight, as r,g,b,R,G,B (no table)
//   java Weather sweep <phase> [rain] [blend|off]   a whole day in steps of 0.005 in sun height, time held per row; the
//                                     steps in every output of ShadeSky and in the traced fill go to stderr (exit 1 with
//                                     blend if the light or the traced fill steps, or a visible output changes)
//
// As the game: the day turns 2 pi in 24000 ticks at 20 ticks a second (SunClock smooths the game's angle to every frame),
// the moon is opposite the sun, both on the path tilted by mcopt.shade.sunTilt (30 degrees). Rain and thunder move 0.01 a
// tick, interpolated per frame (Level.getRainLevel(partial)). The light direction is the shadow pass's: quantised to 0.1
// degree, halved near the horizon (ShadowPass.sunStep), switched to the moon with the light (ShadowPass.chooseLight),
// held at 2 degrees above the horizon. The atmosphere is recomputed only when its inputs move 1e-4 (ShadeSky's cache), as
// in the game. Left out: ShadeLook's grading of the light (a smooth multiplier, and user.moonLight at night).
import mcopt.metal.shade.ShadeGiSky;
import mcopt.metal.shade.ShadeSky;

public final class Weather {
	static final float[] MOON_BRIGHTNESS = {1f, 0.75f, 0.5f, 0.25f, 0f, 0.25f, 0.5f, 0.75f}; // ShadeFrameUpdater
	static final double TILT = Math.toRadians(30), MIN_ELEVATION = Math.sin(Math.toRadians(2.0)), STEP = Math.toRadians(0.1);
	static int failures;

	static double[] celestial(double a) {
		double y = Math.cos(a);
		return new double[] {-Math.sin(a), y * Math.cos(TILT), y * Math.sin(TILT)};
	}

	// ShadowPass.sunStep and quantize.
	static double quantize(double angle) {
		double s = Math.max(Math.abs(celestial(angle)[1]), MIN_ELEVATION), allowed = 0.01 * s * s, step = STEP;
		for (int n = 0; n < 8 && step > allowed; n++) step /= 2;
		return Math.round(angle / step) * step;
	}

	// ShadowPass.chooseLight: the light's direction, the moon once the sun is 0.06 below the horizon.
	static double[] lightDir(double sunAngle) {
		boolean moon = Math.cos(sunAngle) * Math.cos(TILT) < -0.06;
		double[] d = celestial(quantize(moon ? sunAngle + Math.PI : sunAngle));
		if (d[1] < MIN_ELEVATION) {
			double h = Math.sqrt(1 - MIN_ELEVATION * MIN_ELEVATION), n = Math.hypot(d[0], d[2]);
			d[0] = d[0] / n * h; d[2] = d[2] / n * h; d[1] = MIN_ELEVATION;
		}
		return d;
	}

	static float luma(float[] c) { return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2]; }

	static void check(boolean ok, String what) {
		System.err.println((ok ? "ok   " : "FAIL ") + what);
		if (!ok) failures++;
	}

	record Frame(float sunY, float[] sky, float[] sun, double[] dir, boolean sunLight, float rain, float thunder) {}

	// traced: the sky column is the fill the trace takes under the preview mcopt.shade.ptgi.test.skyBlend (ShadeGiSky), not the
	// atmosphere's own; everything else is ShadeSky's as it is.
	static boolean traced;
	static Frame frame(ShadeSky.Result r, double sunAngle, int phase, float rain, float thunder) {
		double[] s = celestial(sunAngle), m = celestial(sunAngle + Math.PI);
		ShadeSky.Sky sky = new ShadeSky.Sky((float) s[0], (float) s[1], (float) s[2], (float) m[0], (float) m[1], (float) m[2], MOON_BRIGHTNESS[phase], rain,
			thunder);
		ShadeSky.compute(sky, r);
		float[] fill = r.ambientSky.clone();
		if (traced) ShadeGiSky.fill(sky, r.ambientSky, fill);
		return new Frame((float) s[1], fill, r.light.clone(), lightDir(sunAngle), r.sunLight, rain, thunder);
	}

	// The sun angle at which its height is y, in the evening half of the day (angle in 0..pi, y falling).
	static double evening(double y) { return Math.acos(y / Math.cos(TILT)); }

	// A whole day in steps of at most 0.005 in sun height: every output of ShadeSky.compute the frame uses (the light, the
	// sky's fill on up, down and side faces, the zenith, the horizon table the terrain fogs into, the scene brightness the
	// exposure adapts to), as luminance. A step is a change between neighbouring rows of more than 2% of the larger value
	// that is also more than twice the change on either side of it (a discontinuity, not a steep ramp). Steps go to stderr;
	// the table to stdout as for the other modes (time held, no weather unless rain is given), with the row's sun height
	// in the second column. The last field, "traced fill", is the sky column: with blend the fill the trace takes under the
	// preview (ShadeGiSky), without it the atmosphere's. With blend a step in the light or the traced fill fails, as does any
	// visible output (the others) differing from a sweep without the blend; the visible outputs' own steps are recorded.
	static final String[] FIELDS = {"light", "sky fill", "ground fill", "fill toward sun", "fill away", "zenith", "horizon", "scene", "traced fill"};
	static final int TRACED = 8;
	static int visibleChanged;
	static int sweepSteps;
	// Per field, the three channels (the scene brightness repeated): a step in one channel is a change of colour.
	static float[][] fields(ShadeSky.Result r) {
		float[] h = new float[3];
		for (float[] c : r.horizon) for (int k = 0; k < 3; k++) h[k] += c[k] / r.horizon.length;
		return new float[][] {r.light.clone(), r.ambientSky.clone(), r.ambientGround.clone(), r.ambientToward.clone(), r.ambientAway.clone(), r.zenith.clone(), h,
			{r.sceneLuma, r.sceneLuma, r.sceneLuma}, null};
	}
	// The largest relative change of a channel between two rows.
	static float change(float[] a, float[] b) {
		float worst = 0;
		for (int k = 0; k < 3; k++) {
			float peak = Math.max(Math.abs(a[k]), Math.abs(b[k]));
			if (peak > 1e-9f) worst = Math.max(worst, Math.abs(b[k] - a[k]) / peak);
		}
		return worst;
	}
	static void sweep(int phase, float rain, boolean blend) {
		double step = 0.005 / Math.cos(TILT) * 0.999;
		int n = (int) Math.ceil(2 * Math.PI / step);
		ShadeSky.Result r = new ShadeSky.Result(), plain = new ShadeSky.Result();
		float[][][] v = new float[n][][];
		Frame[] rows = new Frame[n];
		float awayDeviation = 0, nearDeviation = 0;
		for (int i = 0; i < n; i++) {
			traced = false;
			Frame author = frame(plain, i * step, phase, rain, 0);
			float[][] visible = fields(plain);
			traced = blend;
			rows[i] = frame(r, i * step, phase, rain, 0);
			v[i] = fields(r);
			v[i][TRACED] = rows[i].sky();
			for (int k = 0; k < TRACED; k++) if (!java.util.Arrays.equals(visible[k], v[i][k])) visibleChanged++;
			float dev = change(author.sky(), rows[i].sky());
			if (Math.abs(rows[i].sunY() - ShadeGiSky.CUT) >= ShadeGiSky.HALF) awayDeviation = Math.max(awayDeviation, dev);
			else nearDeviation = Math.max(nearDeviation, dev);
		}
		traced = false;
		StringBuilder steepest = new StringBuilder();
		for (int k = 0; k < FIELDS.length; k++) {
			float[] d = new float[n];
			for (int i = 0; i < n; i++) d[i] = change(v[(i + n - 1) % n][k], v[i][k]);
			// The steepest row from sun height -0.30 to -0.10, around where the sun's scattering ends (the dusk above it is steep
			// but smooth: about 20% a row just below the horizon).
			float most = 0;
			for (int i = 0; i < n; i++) if (rows[i].sunY() > -0.30f && rows[i].sunY() < -0.10f) most = Math.max(most, d[i]);
			steepest.append(String.format(java.util.Locale.ROOT, " %s %.1f%%", FIELDS[k], 100 * most));
			for (int i = 0; i < n; i++) {
				float before = d[(i + n - 1) % n], after = d[(i + 1) % n];
				if (d[i] > 0.02f && d[i] > 2 * Math.max(before, after)) {
					if (!blend || k == 0 || k == TRACED) sweepSteps++;
					float a = luma(v[(i + n - 1) % n][k]), b = luma(v[i][k]);
					System.err.printf(java.util.Locale.ROOT, "STEP phase=%d rain=%.2f %-15s sun height %+.4f -> %+.4f: luminance %.4g -> %.4g, largest channel %.1f%%, neighbours %.2f%% %.2f%%%n",
						phase, rain, FIELDS[k], rows[(i + n - 1) % n].sunY(), rows[i].sunY(), a, b, 100 * d[i], 100 * before, 100 * after);
				}
			}
		}
		System.err.printf("SWEEP phase=%d rain=%.2f blend=%b: %d rows, %d step(s)%s; visible outputs differing from no blend %d; traced fill against the "
			+ "atmosphere's, largest channel: %.2f%% within %.3f of the cut, %.2f%% elsewhere; steepest row from sun height -0.30 to -0.10:%s%n", phase, rain, blend,
			n, sweepSteps, blend ? " in the traced values" : "", visibleChanged, 100 * nearDeviation, ShadeGiSky.HALF, 100 * awayDeviation, steepest);
		System.out.printf("# %s fps=0 phase=%d frames=%d%n", blend ? "sweep-blend" : "sweep", phase, n);
		for (int i = 0; i < n; i++) {
			Frame f = rows[i];
			System.out.printf(java.util.Locale.ROOT, "%d %.6f %.8g %.8g %.8g %.8g %.8g %.8g %.8f %.8f %.8f %.4f %.4f%n", i, f.sunY, f.sky[0], f.sky[1],
				f.sky[2], f.sun[0], f.sun[1], f.sun[2], f.dir[0], f.dir[1], f.dir[2], f.rain, f.thunder);
		}
	}

	public static void main(String[] args) {
		String kind = args[0];
		// -DskyBlend=true: the tables carry the fill the trace takes under the preview mcopt.shade.ptgi.test.skyBlend
		// (ShadeGiSky); sweep takes it as an argument instead.
		traced = Boolean.getBoolean("skyBlend");
		if (kind.equals("moon")) {
			// The moon's light and the sky at midnight, clear, as r,g,b,R,G,B for check's GI_SOLAR_LIGHT (which reads the
			// first three) and GI_SPECK_MOON.
			Frame f = frame(new ShadeSky.Result(), Math.PI, Integer.parseInt(args[1]), 0, 0);
			System.out.printf(java.util.Locale.ROOT, "%.8g,%.8g,%.8g,%.8g,%.8g,%.8g%n", f.sun[0], f.sun[1], f.sun[2], f.sky[0], f.sky[1], f.sky[2]);
			return;
		}
		if (kind.equals("sweep")) {
			boolean blend = args.length > 3 && args[3].equals("blend");
			sweep(Integer.parseInt(args[1]), args.length > 2 ? Float.parseFloat(args[2]) : 0, blend);
			// With the blend a step fails; without it the steps are only recorded.
			System.exit(blend && (sweepSteps > 0 || visibleChanged > 0) ? 1 : 0);
		}
		double fps = Double.parseDouble(args[1]);
		double perFrame = 2 * Math.PI / 24000 * 20 / fps, weatherStep = 0.01 * 20 / fps;
		ShadeSky.Result r = new ShadeSky.Result();
		java.util.List<Frame> frames = new java.util.ArrayList<>();
		int phase;
		if (kind.equals("dusk") || kind.equals("dawn")) {
			phase = Integer.parseInt(args[2]);
			float rain = args.length > 3 ? Float.parseFloat(args[3]) : 0, thunder = args.length > 4 ? Float.parseFloat(args[4]) : 0;
			// Dusk: the sun sets from y = 0.12 to y = -0.30. Dawn: the sun at y = -0.30 rises to 0.12, the morning side.
			double from = kind.equals("dusk") ? evening(0.12) : 2 * Math.PI - evening(-0.30), to = kind.equals("dusk") ? evening(-0.30) : 2 * Math.PI - evening(0.12);
			for (double a = from; a <= to; a += perFrame) frames.add(frame(r, a, phase, rain, thunder));
		} else if (kind.equals("rain")) {
			boolean day = args[2].equals("day");
			phase = Integer.parseInt(args[3]);
			// Mid-morning sun (as the day captures), or the moon at midnight; time held.
			double a = day ? 2 * Math.PI - evening(0.6) : Math.PI;
			float rain = 0, thunder = 0;
			int hold = (int) Math.round(fps * 2);
			for (int i = 0; i < hold; i++) frames.add(frame(r, a, phase, 0, 0));
			while (rain < 1) frames.add(frame(r, a, phase, rain = (float) Math.min(1, rain + weatherStep), 0));
			for (int i = 0; i < hold; i++) frames.add(frame(r, a, phase, 1, 0));
			while (thunder < 1) frames.add(frame(r, a, phase, 1, thunder = (float) Math.min(1, thunder + weatherStep)));
			for (int i = 0; i < hold; i++) frames.add(frame(r, a, phase, 1, 1));
			while (thunder > 0) frames.add(frame(r, a, phase, 1, thunder = (float) Math.max(0, thunder - weatherStep)));
			while (rain > 0) frames.add(frame(r, a, phase, rain = (float) Math.max(0, rain - weatherStep), 0));
			for (int i = 0; i < hold; i++) frames.add(frame(r, a, phase, 0, 0));
		} else throw new IllegalArgumentException("dusk, dawn or rain");

		// The inputs' own checks. One light at a time is ShadeSky's construction (one Result.light); what can go wrong is
		// a step: the direction swapping while light still shines, or the light not falling then rising monotonically.
		// Whether a step restarts the GI history is decided by the native rule itself, in weather.h; the largest steps per
		// channel (above 1e-4) are printed here for reference.
		float worstStep = 0, worstSky = 0, peakMoon = 0;
		int dark = 0, swaps = 0, rises = 0, falls = 0, worstAt = -1;
		boolean litSwap = false, sawMoon = false;
		for (int i = 1; i < frames.size(); i++) {
			Frame a = frames.get(i - 1), b = frames.get(i);
			float la = luma(a.sun), lb = luma(b.sun);
			for (int k = 0; k < 3; k++) {
				float peak = Math.max(a.sun[k], b.sun[k]), d = Math.abs(a.sun[k] - b.sun[k]);
				if (d > 1e-4f && d / peak > worstStep) { worstStep = d / peak; worstAt = i; }
				float sp = Math.max(a.sky[k], b.sky[k]), sd = Math.abs(a.sky[k] - b.sky[k]);
				if (sd > 1e-4f) worstSky = Math.max(worstSky, sd / sp);
			}
			if (a.sunLight != b.sunLight) { swaps++; litSwap |= la > 1e-6f || lb > 1e-6f; }
			if (lb == 0 && !kind.equals("rain")) dark++;
			if (lb > la * (1 + 1e-6f)) rises++;
			if (lb < la * (1 - 1e-6f)) falls++;
			if (!b.sunLight) { sawMoon = true; peakMoon = Math.max(peakMoon, lb); }
		}
		System.err.printf("WEATHER %s fps=%.0f phase=%d frames=%d: largest light step %.2f%% a frame (frame %d), largest sky step %.2f%%, "
			+ "%d frames without directional light, %d sun/moon swap(s), light rises on %d frames and falls on %d%n", kind, fps, phase,
			frames.size(), 100 * worstStep, worstAt, 100 * worstSky, dark, swaps, rises, falls);
		if (!kind.equals("rain")) {
			check(swaps == 1 && !litSwap, "the light swaps between sun and moon once, while neither shines (below 1e-6, a forty-thousandth of a full moon)");
			// Dusk: the sun falls to zero, then the moon rises; dawn: the moon falls, then the sun rises. A rise before the dark
			// interval or a fall after it would be a second light or a step.
			boolean monotone = true;
			boolean seenZero = false;
			for (int i = 1; i < frames.size(); i++) {
				float la = luma(frames.get(i - 1).sun), lb = luma(frames.get(i).sun);
				if (!seenZero ? lb > la * (1 + 1e-6f) : lb < la * (1 - 1e-6f)) monotone = false;
				if (lb == 0) seenZero = true;
			}
			check(monotone, "the directional light only falls before the dark interval and only rises after it (" + kind + ")");
			// Brightness by phase: the moon fully in, against the full moon's formula.
			if (sawMoon) {
				double expected = 0.35 + 0.65 * MOON_BRIGHTNESS[phase];
				ShadeSky.Result full = new ShadeSky.Result();
				double end = kind.equals("dusk") ? evening(-0.30) : 2 * Math.PI - evening(-0.30);
				float fullMoon = luma(frame(full, end, 0, 0, 0).sun), here = luma(frame(full, end, phase, 0, 0).sun);
				System.err.printf("WEATHER moon phase %d at sun height -0.30: %.6g, full moon %.6g, ratio %.4f (expected %.4f)%n", phase, here,
					fullMoon, here / fullMoon, expected);
				check(Math.abs(here / fullMoon - expected) < 1e-4, "the moon's light scales with its phase as 0.35 + 0.65 brightness");
			}
		}
		System.out.printf("# %s fps=%.0f phase=%d frames=%d%n", kind, fps, phase, frames.size());
		for (int i = 0; i < frames.size(); i++) {
			Frame f = frames.get(i);
			System.out.printf(java.util.Locale.ROOT, "%d %.6f %.8g %.8g %.8g %.8g %.8g %.8g %.8f %.8f %.8f %.4f %.4f%n", i, f.sunY, f.sky[0], f.sky[1],
				f.sky[2], f.sun[0], f.sun[1], f.sun[2], f.dir[0], f.dir[1], f.dir[2], f.rain, f.thunder);
		}
		System.exit(failures > 0 ? 1 : 0);
	}
}
