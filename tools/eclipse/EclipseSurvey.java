/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.shade;

import java.io.PrintStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * Eclipse survey: runs the game's own LunarOrbit.compute (the same class the shader pack runs, compiled on a plain JVM with
 * three stubs) over a long stretch of game days under many settings and counts the eclipses of every type.
 *
 * <pre>
 *   tools/eclipse/run.sh                  400,000 days, every scenario, results to tools/eclipse/results/
 *   tools/eclipse/run.sh 100000           another length
 *   tools/eclipse/run.sh 400000 realistic only the scenarios whose name contains "realistic"
 * </pre>
 *
 * How an eclipse is found: for each new moon (elongation 0) and full moon (pi) the survey takes the moment of conjunction or
 * opposition, and if the moon's latitude is small enough to matter scans the hours around it a minute at a time, with the sun
 * angle the game would have (a game day is 24,000 ticks, noon at tick 6,000). The deepest approach decides the type:
 * <ul>
 * <li>solar, from the sun-moon angle d at the closest approach, with the discs' radii rs and rm then: total if rm >= rs and
 * d <= rm - rs; annular if rm < rs and d <= rs - rm; partial for the rest with d < rs + rm. (Hybrid eclipses are a trick of
 * the Earth's curvature; a single observer sees one of the three.)</li>
 * <li>lunar, from the moon's centre distance d from the Earth's shadow's centre: total if d <= umbra - rm; partial if
 * d < umbra + rm; penumbral-only if d < penumbra + rm.</li>
 * </ul>
 * Every count comes twice: "any time" (the geometry alone, wherever the sun or the moon is, even below the horizon) and "seen" (at
 * the closest approach with the sun, or the moon, above the horizon: what a player standing in the world can watch).
 */
public final class EclipseSurvey {
	private EclipseSurvey() {
	}

	static final double TWO_PI = 2 * Math.PI, TILT = Math.toRadians(30);

	/** One set of settings to survey. */
	static final class Scenario {
		final String name;
		final int mode;
		final double eclipses, orbitAngleDeg, sunScale, moonScale, cycleDays;
		final boolean parallax;

		Scenario(String name, int mode, double eclipses, double orbitAngleDeg, double sunScale, double moonScale, double cycleDays, boolean parallax) {
			this.name = name;
			this.mode = mode;
			this.eclipses = eclipses;
			this.orbitAngleDeg = orbitAngleDeg;
			this.sunScale = sunScale;
			this.moonScale = moonScale;
			this.cycleDays = cycleDays;
			this.parallax = parallax;
		}

		LunarOrbit.Params params() {
			// ORBIT: the game's discs (2 and 2.5 degrees radius) times the sizes; REALISTIC: the sizes alone, the radii come from the ephemeris
			double rs = Math.toRadians(2.0) * sunScale, rm = Math.toRadians(2.5) * moonScale;
			return new LunarOrbit.Params(mode, TILT, rs, rm, eclipses, true, cycleDays, orbitAngleDeg, 0, sunScale, moonScale, parallax);
		}
	}

	/** What a scenario found. */
	static final class Result {
		long newMoons, fullMoons;
		// [0] any time, [1] seen
		final long[] solarPartial = new long[2], solarAnnular = new long[2], solarTotal = new long[2];
		final long[] lunarPenumbral = new long[2], lunarPartial = new long[2], lunarTotal = new long[2];
		double longestTotalMin, sumTotalMin;
		long totalWithDuration;
		double maxCover;
		double firstSolarDay = Double.NaN, firstLunarDay = Double.NaN;
	}

	static final int SOLAR_NONE = 0, SOLAR_PARTIAL = 1, SOLAR_ANNULAR = 2, SOLAR_TOTAL = 3;
	static final int LUNAR_NONE = 0, LUNAR_PENUMBRAL = 1, LUNAR_PARTIAL = 2, LUNAR_TOTAL = 3;

	static int solarType(double d, double rs, double rm) {
		if (d >= rs + rm) return SOLAR_NONE;
		if (rm >= rs) return d <= rm - rs ? SOLAR_TOTAL : SOLAR_PARTIAL;
		return d <= rs - rm ? SOLAR_ANNULAR : SOLAR_PARTIAL;
	}

	static int lunarType(double d, double umbra, double penumbra, double rm) {
		if (d >= penumbra + rm) return LUNAR_NONE;
		if (d >= umbra + rm) return LUNAR_PENUMBRAL;
		return d > umbra - rm ? LUNAR_PARTIAL : LUNAR_TOTAL;
	}

	private static double frac(double x) {
		return x - Math.floor(x);
	}

	/** The orbit at game time t (days), the way the game feeds it: the sun's angle (0 = noon) and vanilla's phase index of that day. */
	private static void at(LunarOrbit.Params p, double t, LunarOrbit.State s) {
		double sunAngle = TWO_PI * (frac(t) - 0.25);
		int phase = (int) Math.floorMod((long) Math.floor(t), 8L);
		s.lastAge = Double.NaN;
		LunarOrbit.compute(p, sunAngle, phase, t, s);
	}

	private static double wrap(double x) {
		return x - TWO_PI * Math.rint(x / TWO_PI);
	}

	/** The next time after t0 at which the elongation passes target (0 new, pi full), going up. */
	private static double nextConjunction(LunarOrbit.Params p, double t0, double target, double step, LunarOrbit.State s) {
		double t = t0;
		at(p, t, s);
		double f = wrap(s.elongation - target);
		while (true) {
			double t1 = t + step;
			at(p, t1, s);
			double f1 = wrap(s.elongation - target);
			if (f < 0 && f1 >= 0 && f1 - f < 1.5) {
				double lo = t, hi = t1;
				for (int i = 0; i < 40; i++) {
					double mid = 0.5 * (lo + hi);
					at(p, mid, s);
					if (wrap(s.elongation - target) < 0) lo = mid;
					else hi = mid;
				}
				return 0.5 * (lo + hi);
			}
			t = t1;
			f = f1;
		}
	}

	/** The time in [a, b] where the distance (sun-moon angle, or the moon from the Earth's shadow) is least; with onlyUp, only while the body is up. */
	private static double refine(LunarOrbit.Params p, int kind, double a, double b, boolean onlyUp, LunarOrbit.State s) {
		double g = (Math.sqrt(5) - 1) / 2;
		double c = b - g * (b - a), d = a + g * (b - a);
		double fc = cost(p, kind, c, onlyUp, s), fd = cost(p, kind, d, onlyUp, s);
		for (int i = 0; i < 40; i++) {
			if (fc < fd) {
				b = d;
				d = c;
				fd = fc;
				c = b - g * (b - a);
				fc = cost(p, kind, c, onlyUp, s);
			} else {
				a = c;
				c = d;
				fc = fd;
				d = a + g * (b - a);
				fd = cost(p, kind, d, onlyUp, s);
			}
		}
		return 0.5 * (a + b);
	}

	private static double cost(LunarOrbit.Params p, int kind, double t, boolean onlyUp, LunarOrbit.State s) {
		at(p, t, s);
		boolean up = kind == 0 ? s.sun[1] > 0 : s.dir[1] > 0;
		if (onlyUp && !up) return 10 + (kind == 0 ? -s.sun[1] : -s.dir[1]);
		return kind == 0 ? s.sep : s.shadowDist;
	}

	static Result run(Scenario sc, double days) {
		LunarOrbit.Params p = sc.params();
		LunarOrbit.State s = new LunarOrbit.State();
		Result r = new Result();
		boolean exact = sc.mode == LunarOrbit.MODE_REALISTIC;
		double cycle = exact ? (Math.abs(sc.cycleDays - 29.5) < 0.05 ? LunarEphemeris.SYNODIC : sc.cycleDays) : LunarOrbit.SYNODIC_DAYS;
		double step = cycle / 80;
		double rate = TWO_PI / cycle; // rad/day, the moon's elongation speed
		double dtMin = 1.0 / 1440.0;
		// solar eclipses at the new moons, lunar at the full moons
		for (int kind = 0; kind < 2; kind++) {
			double target = kind == 0 ? 0 : Math.PI;
			double t = 0;
			// the first conjunction after t = 0.75 for the full moon (the world's first midnight is a full moon) is at 0.75 itself
			if (kind == 1) t = 0.75 - 2 * step;
			while (true) {
				double tc = nextConjunction(p, t, target, step, s);
				if (tc > days) break;
				t = tc + 0.6 * cycle;
				if (kind == 0) r.newMoons++;
				else r.fullMoons++;
				at(p, tc, s);
				double lat = Math.abs(s.lat);
				double rsC = s.sunRadius, rmC = s.moonRadius;
				double reach = kind == 0 ? rsC + rmC + (sc.parallax ? 0.0175 : 0) : s.penumbraRad + rmC;
				if (lat > reach + 0.012) continue;
				// REALISTIC draws the discs bigger than the real ones but the eclipse lasts as long as the real one: scan its real length
				double scan = exact ? reach / LunarOrbit.REALISTIC_DISC_SCALE : reach;
				double half = 1.3 * (scan + 0.01) / rate + 0.05;
				// coarse scan (a step of 10 % of the reach), then each minimum (any time, and with the body up) refined to the second
				double dt = Math.max(Math.min(0.1 * (scan + 0.01) / rate, 1.0 / 96), 1.0 / 1440);
				double bestAny = Double.MAX_VALUE, bestSeen = Double.MAX_VALUE, tAny = tc, tSeen = Double.NaN;
				for (double u = tc - half; u <= tc + half; u += dt) {
					at(p, u, s);
					double d = kind == 0 ? s.sep : s.shadowDist;
					boolean up = kind == 0 ? s.sun[1] > 0 : s.dir[1] > 0;
					if (d < bestAny) {
						bestAny = d;
						tAny = u;
					}
					if (up && d < bestSeen) {
						bestSeen = d;
						tSeen = u;
					}
				}
				double rsAny = 0, rmAny = 0, umAny = 0, peAny = 0, rsSeen = 0, rmSeen = 0, umSeen = 0, peSeen = 0;
				tAny = refine(p, kind, tAny - dt, tAny + dt, false, s);
				at(p, tAny, s);
				bestAny = kind == 0 ? s.sep : s.shadowDist;
				rsAny = s.sunRadius;
				rmAny = s.moonRadius;
				umAny = s.umbraRad;
				peAny = s.penumbraRad;
				if (!Double.isNaN(tSeen)) {
					tSeen = refine(p, kind, tSeen - dt, tSeen + dt, true, s);
					at(p, tSeen, s);
					boolean up = kind == 0 ? s.sun[1] > 0 : s.dir[1] > 0;
					bestSeen = up ? (kind == 0 ? s.sep : s.shadowDist) : Double.MAX_VALUE;
					rsSeen = s.sunRadius;
					rmSeen = s.moonRadius;
					umSeen = s.umbraRad;
					peSeen = s.penumbraRad;
				}
				int totalSamples = 0;
				double maxCover = 0;
				if (kind == 0 && bestSeen != Double.MAX_VALUE && solarType(bestSeen, rsSeen, rmSeen) != SOLAR_NONE) {
					// totality's length and the deepest cover: a sample a minute around the closest approach
					for (double u = tSeen - 0.12; u <= tSeen + 0.12; u += dtMin) {
						at(p, u, s);
						boolean up = s.sun[1] > 0;
						if (up && s.sunCover > maxCover) maxCover = s.sunCover;
						if (up && s.moonRadius >= s.sunRadius && s.sep <= s.moonRadius - s.sunRadius) totalSamples++;
					}
				}
				if (kind == 0) {
					int a = solarType(bestAny, rsAny, rmAny), b = bestSeen == Double.MAX_VALUE ? SOLAR_NONE : solarType(bestSeen, rsSeen, rmSeen);
					bump(a, r.solarPartial, r.solarAnnular, r.solarTotal, 0);
					bump(b, r.solarPartial, r.solarAnnular, r.solarTotal, 1);
					if (b != SOLAR_NONE && Double.isNaN(r.firstSolarDay)) r.firstSolarDay = tc;
					if (b == SOLAR_TOTAL) {
						double minutes = totalSamples; // one sample a minute of game time (a minute of the model's day)
						r.sumTotalMin += minutes;
						r.totalWithDuration++;
						if (minutes > r.longestTotalMin) r.longestTotalMin = minutes;
					}
					if (maxCover > r.maxCover) r.maxCover = maxCover;
				} else {
					int a = lunarType(bestAny, umAny, peAny, rmAny), b = bestSeen == Double.MAX_VALUE ? LUNAR_NONE : lunarType(bestSeen, umSeen, peSeen, rmSeen);
					bump(a, r.lunarPenumbral, r.lunarPartial, r.lunarTotal, 0);
					bump(b, r.lunarPenumbral, r.lunarPartial, r.lunarTotal, 1);
					if (b != LUNAR_NONE && Double.isNaN(r.firstLunarDay)) r.firstLunarDay = tc;
				}
			}
		}
		return r;
	}

	private static void bump(int type, long[] one, long[] two, long[] three, int idx) {
		if (type == 1) one[idx]++;
		else if (type == 2) two[idx]++;
		else if (type == 3) three[idx]++;
	}

	static List<Scenario> scenarios() {
		List<Scenario> l = new ArrayList<>();
		int R = LunarOrbit.MODE_REALISTIC, O = LunarOrbit.MODE_ORBIT;
		// REALISTIC: the real Earth-Moon-Sun system
		l.add(new Scenario("realistic: the game's sky (best spot)", R, 1, 0, 1, 1, 29.5, false));
		l.add(new Scenario("realistic: a person on the ground (parallax)", R, 1, 0, 1, 1, 29.5, true));
		for (double m : new double[] {0.5, 0.75, 1.25, 1.5, 2, 3, 4})
			l.add(new Scenario(String.format(Locale.ROOT, "realistic: Moon size %.0f %%", m * 100), R, 1, 0, 1, m, 29.5, false));
		for (double m : new double[] {0.5, 2, 4})
			l.add(new Scenario(String.format(Locale.ROOT, "realistic: Sun size %.0f %%", m * 100), R, 1, 0, m, 1, 29.5, false));
		l.add(new Scenario("realistic: Sun and Moon size 200 %", R, 1, 0, 2, 2, 29.5, false));
		l.add(new Scenario("realistic: Sun and Moon size 400 %", R, 1, 0, 4, 4, 29.5, false));
		l.add(new Scenario("realistic: Sun and Moon size 400 %, on the ground", R, 1, 0, 4, 4, 29.5, true));
		for (double c : new double[] {10, 20, 40, 60})
			l.add(new Scenario(String.format(Locale.ROOT, "realistic: Moon cycle length %.0f d (the real system, its clock scaled)", c), R, 1, 0, 1, 1, c, false));
		l.add(new Scenario("realistic: Eclipses 0 % (never)", R, 0, 0, 1, 1, 29.5, false));
		// ORBIT: the game's own scaled orbit (8-day lunation, discs 2 and 2.5 degrees, 14.6 degree orbit angle)
		for (double e : new double[] {0, 0.25, 0.5, 1, 1.5, 2, 3})
			l.add(new Scenario(String.format(Locale.ROOT, "orbit: Eclipses %.0f %%", e * 100), O, e, 14.6, 1, 1, 8, false));
		for (double a : new double[] {5.145, 8, 10, 20, 30, 45})
			l.add(new Scenario(String.format(Locale.ROOT, "orbit: Moon orbit angle %.3g deg", a), O, 1, a, 1, 1, 8, false));
		for (double m : new double[] {0.8, 1.2, 1.5, 2, 3})
			l.add(new Scenario(String.format(Locale.ROOT, "orbit: Moon size %.0f %%", m * 100), O, 1, 14.6, 1, m, 8, false));
		l.add(new Scenario("orbit: Sun size 50 %", O, 1, 14.6, 0.5, 1, 8, false));
		l.add(new Scenario("orbit: Sun size 200 %", O, 1, 14.6, 2, 1, 8, false));
		return l;
	}

	public static void main(String[] args) throws Exception {
		double days = args.length > 0 ? Double.parseDouble(args[0]) : 400000;
		String only = args.length > 1 ? args[1].toLowerCase(Locale.ROOT) : "";
		String out = args.length > 2 ? args[2] : null;
		List<Scenario> sel = new ArrayList<>();
		for (Scenario s : scenarios()) if (only.isEmpty() || s.name.toLowerCase(Locale.ROOT).contains(only)) sel.add(s);
		PrintStream ps = out == null ? System.out : new PrintStream(out, "UTF-8");
		double years = days / LunarEphemeris.TROPICAL_YEAR;
		ps.printf(Locale.ROOT, "Eclipse survey: %,.0f game days = %.1f years, %s%n", days, years, "run through LunarOrbit.compute (tools/eclipse)");
		ps.println("Counts are 'any time (seen)': any time = the geometry alone; seen = the sun / the moon above the horizon at the closest approach.");
		ps.println();
		ps.println("| settings | new moons | solar partial | solar annular | solar total | full moons | lunar penumbral | lunar partial | lunar total |");
		ps.println("|---|---:|---:|---:|---:|---:|---:|---:|---:|");
		List<Result> results = new ArrayList<>();
		for (Scenario sc : sel) {
			long t0 = System.nanoTime();
			Result r = run(sc, days);
			results.add(r);
			ps.printf(Locale.ROOT, "| %s | %,d | %s | %s | %s | %,d | %s | %s | %s |%n", sc.name, r.newMoons, pair(r.solarPartial), pair(r.solarAnnular), pair(r.solarTotal),
				r.fullMoons, pair(r.lunarPenumbral), pair(r.lunarPartial), pair(r.lunarTotal));
			System.err.printf(Locale.ROOT, "done %-70s %5.1f s%n", sc.name, (System.nanoTime() - t0) / 1e9);
			ps.flush();
		}
		ps.println();
		ps.println("Per year and share of lunations (any time):");
		ps.println();
		ps.println("| settings | solar eclipses / year | of new moons | total / year | lunar eclipses / year | of full moons | total lunar / year | longest totality (min) | mean totality (min) |");
		ps.println("|---|---:|---:|---:|---:|---:|---:|---:|---:|");
		for (int i = 0; i < sel.size(); i++) {
			Scenario sc = sel.get(i);
			Result r = results.get(i);
			long sol = r.solarPartial[0] + r.solarAnnular[0] + r.solarTotal[0], lun = r.lunarPenumbral[0] + r.lunarPartial[0] + r.lunarTotal[0];
			ps.printf(Locale.ROOT, "| %s | %.3f | %.1f %% | %.3f | %.3f | %.1f %% | %.3f | %s | %s |%n", sc.name, sol / years, 100.0 * sol / Math.max(r.newMoons, 1), r.solarTotal[0] / years,
				lun / years, 100.0 * lun / Math.max(r.fullMoons, 1), r.lunarTotal[0] / years,
				r.totalWithDuration == 0 ? "-" : String.format(Locale.ROOT, "%.0f", r.longestTotalMin),
				r.totalWithDuration == 0 ? "-" : String.format(Locale.ROOT, "%.1f", r.sumTotalMin / r.totalWithDuration));
		}
		if (out != null) ps.close();
	}

	private static String pair(long[] a) {
		return String.format(Locale.ROOT, "%,d (%,d)", a[0], a[1]);
	}
}
