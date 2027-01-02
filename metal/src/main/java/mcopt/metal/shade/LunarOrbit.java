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

/**
 * (lunar orbit) The moon on its own orbit instead of vanilla's "always opposite the sun". Vanilla's moon sits exactly opposite
 * the sun and only its sprite changes, one phase a day: it is up all night, never by day, and can never meet the sun's disc.
 * Here the moon's elongation from the sun grows through the cycle (one lunation = the game's 8 phase days, so the vanilla
 * phase index still names the same phase at midnight), so a crescent follows the sun down, a first quarter shows in the
 * afternoon and sets at midnight, a full moon rises at dusk, and a new moon crosses the day sky unseen.
 *
 * The moon's direction is the sun path's great circle turned back by the elongation and lifted off it by an orbital latitude
 * (inclination x sin of the argument of latitude), so its path is a little off the sun's. Where it crosses the sun's path at a new
 * moon the moon covers the sun (solar eclipse); at a full moon it can enter the antisolar shadow (lunar eclipse). Both
 * come from the same geometry the shader draws, so what the ground is lit by is what the sky shows.
 * Also here: the phase (the lit share is (1 - cos elongation) / 2, from the true sun-moon angle), the moon's apparent size
 * through its elliptical orbit, and the optical libration (the face nods and turns a few degrees through the month).
 *
 * Three modes (mcopt.shade.user.lunarMode): ROTATION keeps vanilla's phases and its place opposite the sun and only tilts the
 * moon's path (the orbit angle) and rolls its face (no eclipses); ORBIT puts the moon on its orbit with vanilla's own 8-day cycle,
 * its phase index still the game's (slime spawning and local difficulty read the game's phase, so that stays true to it at
 * midnight); REALISTIC is the real Earth-Moon-Sun system (LunarEphemeris): the real orbit with all its perturbations, the real
 * 5.145 degree inclination, the real synodic (29.530589 d), draconic and anomalistic months, free of the game's phase. Its discs
 * keep the real ratio and distance variation (sun 0.2666 degrees, moon 0.259, at their means) but are drawn at the game's sun size
 * (REALISTIC_DISC_SCALE times those), and the geometry of an eclipse is widened by the same factor (widen, the shadow's distance in
 * evaluate), so each one comes on its real date, as deep and as long as the real one. One game day is one real day, so eclipses come in
 * the real seasons and the real saros. The Moon cycle length option scales that clock (29.5, its default, is the real month).
 *
 * Time comes from the sun's angle (smoothed by SunClock) and vanilla's phase index (ROTATION, ORBIT) or the game time
 * (REALISTIC); the slow clocks (the orbit's node and its ellipse) come from the world's game time, so eclipse seasons come
 * back in the same order after a restart. Pure math apart
 * from enabled() and update(): the offline checks run it in a plain JVM. The numbers (periods in lunations, the eclipse
 * limits) are the real ones; in ROTATION and ORBIT the discs and the orbit's tilt are scaled with the game's bigger discs (see INC_BASE).
 */
public final class LunarOrbit {
	private LunarOrbit() {
	}

	private static final double TWO_PI = 2 * Math.PI;
	/** One lunation in game days in the modes tied to the game's phase: vanilla's 8 phases, one a day. */
	static final double SYNODIC_DAYS = 8.0;
	public static final int MODE_ROTATION = 1, MODE_ORBIT = 2, MODE_REALISTIC = 3;
	/** Draconic month (node to node) and anomalistic month (perigee to perigee) over the synodic one, the real ratios. */
	static final double DRACONIC_RATIO = 27.2122 / 29.5306, ANOMALISTIC_RATIO = 27.5546 / 29.5306;
	/** The orbit's ellipse: the moon runs ahead and behind its mean place by up to this (equation of the centre, 6.29 degrees). */
	static final double CENTRE_EQ = Math.toRadians(6.289);
	/** Apparent size through the orbit: +- 6.5 % (356,500 to 406,700 km). */
	static final double SIZE_VAR = 0.065;
	/**
	 * Orbital inclination at 100 % Eclipses (the Moon orbit angle option's default). The real 5.145 degrees against discs 8 times
	 * wider than the real ones (the game's 2 and 2.5 degree radii) would eclipse nearly every month; scaled with the discs it keeps
	 * the real odds: a partial solar eclipse at about one new moon in five, a lunar one in two to three.
	 */
	public static final double INC_BASE_DEG = 14.6;
	/** The Earth's shadow at the moon in moon radii (real: umbra 2.7, penumbra 4.9). */
	static final double UMBRA = 2.7, PENUMBRA = 4.9;
	/** Optical libration: longitude (from the orbit's speed) and latitude (the axis' tilt), degrees. */
	static final double LIB_LON = Math.toRadians(7.9), LIB_LAT = Math.toRadians(6.7);
	/** Start of the slow clocks (radians): the first nights of a new world have no eclipse. */
	static final double NODE0 = 1.2, ANOM0 = 0.3;

	/** Everything a frame needs, written by compute. Angles in radians. */
	public static final class State {
		/** The moon's direction (world, unit), its hour angle on the sun's path circle and its latitude off it. */
		public final double[] dir = {0, -1, 0};
		public double hourAngle, lat;
		/** Days since the new moon (0..8), elongation from the sun, the lit share (0..1), the phase angle (0 full .. pi new). */
		public double age, elongation, lit, phaseAngle;
		public double libLon, libLat;
		/** The mode (MODE_*), whether the phase is the true one (ORBIT, REALISTIC) or vanilla's (ROTATION), the face's roll (rad). */
		public int mode;
		public boolean realPhase;
		public double roll;
		/** Time of day (0 = sunrise), the lunation's length in game days, the game time of the last compute, its settings. */
		public double tau, cycle = SYNODIC_DAYS, gameDays;
		Params params;
		/** The share of the moon's disc in the Earth's umbra: the red of a lunar eclipse (ShadeFrame.moonRed; ShadeBloodMoon tints the moonlight with it). */
		public double moonRed;
		/** Per-eclipse procedural corona & prominence seed (1..65535, float-exact). */
		public int coronaSeed = 7;
		/** The moon's disc radius now (rad) and its scale over the plain disc (the orbit's distance). */
		public double moonRadius, sizeScale = 1;
		/** The share of the sun's disc the moon covers, and the share of its light that reaches the ground (limb darkening). */
		public double sunCover, sunVisible = 1;
		/** The moon's light left after the Earth's shadow, averaged over its disc (1 = none lost), and the shadow's centre distance. */
		public double moonLit = 1, shadowDist = Math.PI;
		/** The sun's direction (world, unit), the same circle's point at the sun's angle. */
		public final double[] sun = {0, 1, 0};
		/** (real moon) The mode is REALISTIC: the real ephemeris drives it (its distances and radii below are the real ones, the discs REALISTIC_DISC_SCALE times them). */
		public boolean exact;
		/** The sun's disc radius now (rad), the true sun-moon angle the cover is taken from (rad), the Earth's umbra and penumbra at the moon (rad). */
		public double sunRadius, sep, umbraRad, penumbraRad;
		/** The moon's and the sun's distance (km, AU) in REALISTIC; the moon's direction as seen from the Earth's centre. */
		public double moonKm, sunAu;
		public final double[] geo = {0, -1, 0};
		final LunarEphemeris.Eph eph = new LunarEphemeris.Eph();
		/** (best spot) a second instant, for the moon's motion past the sun. */
		final LunarEphemeris.Eph ephNext = new LunarEphemeris.Eph();
		double lastAge = Double.NaN;
		boolean valid;

		/** The orbit drives the moon this frame. */
		public boolean valid() {
			return this.valid;
		}
	}

	/** What compute needs from the settings. */
	public record Params(int mode, double tiltRad, double sunRadius, double moonRadius, double eclipses, boolean sizeVariation,
			double cycleDays, double orbitAngleDeg, double rollRad, double sunScale, double moonScale, boolean parallax) {
		/** The game-scaled orbit (ROTATION, ORBIT): the radii are given; REALISTIC takes the real ones (drawn REALISTIC_DISC_SCALE times as big) times sunScale and moonScale. */
		public Params(int mode, double tiltRad, double sunRadius, double moonRadius, double eclipses, boolean sizeVariation,
				double cycleDays, double orbitAngleDeg, double rollRad) {
			this(mode, tiltRad, sunRadius, moonRadius, eclipses, sizeVariation, cycleDays, orbitAngleDeg, rollRad, 1.0, 1.0, false);
		}
	}

	// Shared scale so REALISTIC mode preserves the real moon-to-sun angular size ratio (mean moon 0.2590° vs sun 0.2666°). The discs
	// are drawn this many times the real ones (the game's sun size), so the geometry of an eclipse has to be this many times wider
	// too, or the orbit's real 5.1 degrees would make every new and full moon one: see widen and the shadow's distance in evaluate.
	// (shade_m2.metal shadeMoonDisc holds the same number as kRealDiscScale.)
	static final double REALISTIC_DISC_SCALE = ShadeLook.SUN_DISC / LunarEphemeris.SUN_MEAN_RADIUS;
	private static final State CURRENT = new State();
	/** (REALISTIC) solar eclipses are seen from the best place on Earth instead of its centre (see bestSpot). */
	static volatile boolean bestSpot = true;
	// Forced solar eclipse demo (in-game /eclipse command): sweeps from first contact (C1) through totality to fourth contact (C4)
	// over demoDurationNs real-time nanoseconds total.
	private static volatile boolean demoActive;
	private static volatile long demoStartNs;
	private static volatile long demoDurationNs = 30_000_000_000L;
	private static volatile int demoCoronaSeed = 7;
	private static int demoCount;
	private static volatile double lastSunY = 1.0;

	/** Mixes a 64-bit value into a float-exact positive seed (1..65535) for procedural solar coronas. */
	static int coronaSeedHash(long x) {
		long h = x * 0x9E3779B97F4A7C15L;
		h = (h ^ (h >>> 30)) * 0xBF58476D1CE4E5B9L;
		h = (h ^ (h >>> 27)) * 0x94D049BB133111EBL;
		h ^= (h >>> 31);
		return 1 + (int) (h & 0xFFFFL);
	}

	/** The state of the last update (valid() false before the first, or while the lunar orbit is off). */
	public static State current() {
		return CURRENT;
	}

	/** Whether the lunar orbit drives the moon this frame (set by update; the shadows and the look read it). */
	public static boolean active() {
		return CURRENT.valid;
	}

	/** The mode the settings ask for (MODE_*). */
	static int wantedMode() {
		String m = Live.s(ShadeLook.U + "lunarMode", "orbit");
		return m.equals("rotation") ? MODE_ROTATION : m.equals("realistic") ? MODE_REALISTIC : MODE_ORBIT;
	}

	/**
	 * The orbit is wanted: its key (opt-in, off by default), the sky's own moon (a kept texture can't be moved, shown in a phase or
	 * eclipsed) and, outside ROTATION, moon phases on (off = always a full moon opposite the sun, which has no orbit to follow).
	 */
	public static boolean enabled() {
		return Live.b("mcopt.shade.lunar", false) && ShadeLook.ownMoon() && (wantedMode() == MODE_ROTATION || Live.b(ShadeLook.U + "moonPhases", true));
	}

	/** The real ephemeris drives the sky now (REALISTIC): the discs' radii are CURRENT.sunRadius / moonRadius, not the game's. */
	public static boolean exactActive() {
		return CURRENT.valid && CURRENT.exact;
	}

	/** fullMoonTonight's answer on the real orbit, kept for its night (the midnight's number) and month length. */
	private static long fullNight = Long.MIN_VALUE;
	private static double fullCycle;
	private static boolean fullAnswer;
	private static final LunarEphemeris.Eph FULL_EPH = new LunarEphemeris.Eph();

	/**
	 * (blood moon) Whether tonight's moon is the full one. gamePhase: the game's phase index, which says so for vanilla's moon and for the
	 * modes in step with it. The real orbit has its own: the night the full moon falls in, from half a day before its midnight to half a
	 * day after, so one night a month and the same answer all night (asked of the time at hand, the moon's uneven speed changed it at
	 * some evenings). A night runs from noon to noon: after midnight, tonight's is the one behind.
	 */
	static boolean fullMoonTonight(int gamePhase) {
		State s = CURRENT;
		if (!s.valid || s.mode != MODE_REALISTIC) return Math.floorMod(gamePhase, 8) == 0;
		long night = Math.round(s.gameDays + (s.tau < 0.25 ? -0.25 : 0.75) - s.tau - 0.75);
		if (night != fullNight || s.cycle != fullCycle) {
			double before = pastFull(night + 0.25, s.cycle), after = pastFull(night + 1.25, s.cycle);
			fullAnswer = before < 0 && after >= 0 && after - before < Math.PI + 1e-9;
			fullNight = night;
			fullCycle = s.cycle;
		}
		return fullAnswer;
	}

	/** (REALISTIC) How far the moon is past full at a game time (rad, -pi..pi). */
	private static double pastFull(double gameDays, double cycle) {
		LunarEphemeris.at(LunarEphemeris.jd(gameDays, LunarEphemeris.SYNODIC / cycle), FULL_EPH);
		double e = FULL_EPH.elong - Math.PI;
		return e - TWO_PI * Math.rint(e / TWO_PI);
	}

	/** The moon's disc radius scale for the sky (1 while the orbit is off). */
	public static float sizeScale() {
		return CURRENT.valid ? (float) CURRENT.sizeScale : 1f;
	}

	/** Starts a forced total solar eclipse lasting {@code durationSeconds} real-time seconds from C1 to C4. Returns its corona seed. */
	public static int startSolarEclipseDemo(double durationSeconds) {
		double secs = Math.max(5.0, Math.min(300.0, durationSeconds));
		demoDurationNs = Math.round(secs * 1_000_000_000.0);
		demoStartNs = System.nanoTime();
		demoCoronaSeed = coronaSeedHash(demoStartNs ^ (++demoCount * 0x9E3779B9L));
		demoActive = true;
		return demoCoronaSeed;
	}

	/** Cancels the forced solar eclipse demo immediately. */
	public static void stopSolarEclipseDemo() {
		demoActive = false;
	}

	/** Whether a forced solar eclipse demo is currently running. */
	public static boolean solarEclipseDemoActive() {
		return demoActive && (System.nanoTime() - demoStartNs) < demoDurationNs;
	}

	/** Whether the sun was above the horizon on the last overworld frame (used by the /eclipse command). */
	public static boolean lastSunUp() {
		return lastSunY > 0.0;
	}

	/** Called every frame in the overworld: the orbit for this sun angle, phase index and game time (ticks, with the partial tick). */
	public static State update(double sunAngle, int phaseIndex, double gameTicks) {
		double tiltRad = Math.toRadians(ShadeSky.SUN_TILT);
		lastSunY = Math.cos(sunAngle) * Math.cos(tiltRad);
		if (demoActive) {
			long elapsedNs = System.nanoTime() - demoStartNs;
			if (elapsedNs >= demoDurationNs) {
				demoActive = false;
			} else {
				Params p = new Params(MODE_ORBIT, tiltRad, ShadeLook.sunDisc(), ShadeLook.moonDisc(),
					1f, true, SYNODIC_DAYS, INC_BASE_DEG, Math.toRadians(Live.f(ShadeLook.U + "moonRotation", 0f, -180f, 180f)));
				double progress = Math.max(0.0, Math.min(1.0, (double) elapsedNs / (double) demoDurationNs));
				evaluateSolarEclipseDemo(p, sunAngle, gameTicks / 24000.0, progress, CURRENT);
				return CURRENT;
			}
		}
		if (!enabled()) {
			CURRENT.valid = false;
			CURRENT.lastAge = Double.NaN;
			return CURRENT;
		}
		Params p = new Params(wantedMode(), tiltRad, ShadeLook.sunDisc(), ShadeLook.moonDisc(),
			Live.f(ShadeLook.U + "eclipses", 1f, 0f, 3f), true, Live.f(ShadeLook.U + "lunarCycle", 29.5f, 2f, 60f),
			Live.f(ShadeLook.U + "moonOrbitAngle", (float) INC_BASE_DEG, 0f, 45f), Math.toRadians(Live.f(ShadeLook.U + "moonRotation", 0f, -180f, 180f)),
			Live.f(ShadeLook.U + "sunSize", 1f, 0.25f, 4f), ShadeLook.moonScale(), false);
		bestSpot = Live.b(ShadeLook.U + "eclipseBestSpot", true);
		// parallax false: the shader takes both the sun's cover and the Earth's shadow from the one moon direction, so the sky shows the
		// moon as seen from the Earth's centre (the geocentric eclipses); the survey tool runs the observer on the ground with parallax true
		compute(p, sunAngle, phaseIndex, gameTicks / 24000.0, CURRENT);
		return CURRENT;
	}

	private static void evaluateSolarEclipseDemo(Params p, double sunAngle, double gameDays, double progress, State s) {
		double rs = p.sunRadius();
		boolean realistic = wantedMode() == MODE_REALISTIC;
		// In realistic mode match a real perigee total eclipse (~1.04x sun radius) and ease lightly near totality so it stays watchable.
		double rm = realistic ? rs * 1.04 : Math.max(p.moonRadius(), rs * 1.25);
		double span = rs + rm;
		double u = progress * 2.0 - 1.0;
		double offset = (realistic ? (0.2 * u + 0.8 * u * u * u) : u) * span;
		s.params = p;
		s.mode = MODE_ORBIT;
		s.realPhase = true;
		s.exact = true; // pass the exact rs/rm radii through SUN_GEOM.yz
		s.cycle = SYNODIC_DAYS;
		s.gameDays = gameDays;
		s.tau = frac(sunAngle / TWO_PI + 0.25);
		s.age = 0;
		s.elongation = Math.abs(offset);
		s.roll = p.rollRad();
		s.libLon = 0;
		s.libLat = 0;
		s.lat = 0;
		s.hourAngle = sunAngle + offset;
		direction(s.hourAngle, 0, p.tiltRad(), s.dir);
		direction(sunAngle, 0, p.tiltRad(), s.sun);
		System.arraycopy(s.dir, 0, s.geo, 0, 3);
		s.sunRadius = rs;
		s.moonRadius = rm;
		s.sizeScale = rm / Math.max(p.moonRadius(), 1e-6);
		s.umbraRad = UMBRA * rm;
		s.penumbraRad = PENUMBRA * rm;
		double theta = angle(s.dir, s.sun);
		s.sep = theta;
		s.lit = (1 - Math.cos(theta)) / 2;
		s.phaseAngle = Math.PI - theta;
		s.shadowDist = Math.PI - theta;
		s.sunCover = discOverlap(rs, rm, theta);
		s.sunVisible = Math.pow(1 - s.sunCover, 1.15);
		s.moonLit = 1.0;
		s.moonRed = 0.0;
		s.coronaSeed = demoCoronaSeed;
		s.valid = true;
	}

	/** Leaves the orbit (another dimension, a world without a moon): the legacy moon takes over. */
	public static void off() {
		CURRENT.valid = false;
		CURRENT.lastAge = Double.NaN;
	}

	/** The sun path's direction (tilted by tilt) for an hour angle a and a latitude off the circle: the shared celestial() plus the pole. */
	public static void direction(double a, double lat, double tiltRad, double[] out) {
		double c = Math.cos(tiltRad), s = Math.sin(tiltRad);
		double ex = -Math.sin(a), ey = Math.cos(a) * c, ez = Math.cos(a) * s; // ShadeSky.celestial
		double cl = Math.cos(lat), sl = Math.sin(lat);
		// the path's north: (0, sin t, -cos t), the way the moon texture's north points too
		double x = ex * cl, y = ey * cl + sl * s, z = ez * cl - sl * c;
		double n = Math.sqrt(x * x + y * y + z * z);
		out[0] = x / n;
		out[1] = y / n;
		out[2] = z / n;
	}

	/** The orbit at one instant. sunAngle: the sun's angle (rad, 0 noon); gameDays: absolute time in days, for the slow clocks. */
	public static void compute(Params p, double sunAngle, int phaseIndex, double gameDays, State s) {
		// time of day, 0 at tick 0 (sunrise); vanilla's phase changes there, so at midnight the age is the phase's whole day
		double tau = frac(sunAngle / TWO_PI + 0.25);
		double age, cycle;
		if (p.mode() == MODE_REALISTIC) {
			// free of the game's phase: the real month (29.5 = the real 29.530589 d), or the real system's clock scaled to the length asked
			// for; full at the first midnight like a new world's vanilla moon (LunarEphemeris.ANCHOR_JD). evaluate sets the age from the ephemeris
			cycle = Math.abs(p.cycleDays() - 29.5) < 0.05 ? LunarEphemeris.SYNODIC : Math.max(p.cycleDays(), 2.0);
			age = mod(gameDays - 0.75 + cycle / 2, cycle);
			s.lastAge = Double.NaN;
		} else {
			cycle = SYNODIC_DAYS;
			double c = mod(Math.floorMod(phaseIndex - 4, 8) + (tau - 0.75), SYNODIC_DAYS);
			age = c;
			if (!Double.isNaN(s.lastAge) && (tau < 0.01 || tau > 0.99)) {
				// the index and the (smoothed) angle may cross the day boundary a frame apart: keep the neighbour that doesn't jump
				double bd = Math.abs(wrap(c - s.lastAge));
				for (int d = -1; d <= 1; d += 2) {
					double alt = mod(c + d, SYNODIC_DAYS), ad = Math.abs(wrap(alt - s.lastAge));
					if (ad < bd) {
						age = alt;
						bd = ad;
					}
				}
			}
			s.lastAge = age;
		}
		s.tau = tau;
		evaluate(p, sunAngle, age, cycle, gameDays, s);
	}

	/** Tonight's midnight under the same orbit (the night exposure's reference: where the moon will be at its midnight, how lit). */
	public static void midnight(State now, State out) {
		double dt = 0.75 - now.tau;
		out.tau = 0.75;
		evaluate(now.params, Math.PI, mod(now.age + dt, now.cycle), now.cycle, now.gameDays + dt, out);
	}

	private static void evaluate(Params p, double sunAngle, double age, double cycle, double gameDays, State s) {
		s.params = p;
		s.mode = p.mode();
		s.realPhase = p.mode() != MODE_ROTATION;
		s.cycle = cycle;
		s.gameDays = gameDays;
		s.roll = p.rollRad();
		s.age = age;
		boolean exact = p.mode() == MODE_REALISTIC;
		s.exact = exact;
		double freq = p.eclipses(), e, rs, rm;
		if (exact) {
			// the real Earth-Moon-Sun system: the moon's elongation, latitude, distance and libration, the sun's distance, from the
			// ephemeris at the real date this game time stands for; the discs have the real ratio and distances at the game's size (times Sun size / Moon size)
			LunarEphemeris.Eph x = s.eph;
			LunarEphemeris.at(LunarEphemeris.jd(gameDays, LunarEphemeris.SYNODIC / cycle), x);
			e = x.elong;
			s.age = e / TWO_PI * cycle;
			s.elongation = e;
			s.libLon = x.libLon;
			s.libLat = x.libLat;
			s.moonKm = x.moonKm;
			s.sunAu = x.sunAu;
			s.sizeScale = x.moonRadius / LunarEphemeris.MOON_MEAN_RADIUS;
			rs = x.sunRadius * p.sunScale() * REALISTIC_DISC_SCALE;
			rm = x.moonRadius * p.moonScale() * REALISTIC_DISC_SCALE;
			// 0 = never an eclipse: the moon at its greatest latitude at every new and full moon, which is the real 5.145 degrees unless
			// Sun size / Moon size make the discs so large that even that would still meet (the amplitude then reaches 2 % past contact)
			double clear = 1.02 * Math.max(rs + rm, (PENUMBRA + 1) * rm) / REALISTIC_DISC_SCALE;
			s.lat = freq <= 0 ? Math.max(Math.toRadians(LunarEphemeris.INCLINATION_DEG), clear) * Math.sin(Math.PI / 2 + 2 * e) : x.beta;
		} else {
			double anomaly = ANOM0 + TWO_PI * gameDays / (cycle * ANOMALISTIC_RATIO);
			e = p.mode() == MODE_ROTATION ? Math.PI : TWO_PI * age / cycle + CENTRE_EQ * Math.sin(anomaly);
			s.elongation = e;
			double base = Math.toRadians(p.orbitAngleDeg());
			double inc, node = NODE0 + TWO_PI * gameDays / (cycle * DRACONIC_RATIO);
			if (p.mode() == MODE_ROTATION) {
				inc = base;
			} else if (freq <= 0) {
				// no eclipses: the node is tied to the elongation so the moon is at its highest latitude at every new and full moon
				inc = base;
				node = Math.PI / 2 + 2 * e;
			} else {
				inc = Math.min(base / freq, Math.toRadians(60));
			}
			s.lat = inc * Math.sin(node);
			s.libLon = LIB_LON * Math.sin(anomaly);
			s.libLat = LIB_LAT * Math.sin(node);
			s.sizeScale = p.sizeVariation() && p.mode() != MODE_ROTATION ? 1 + SIZE_VAR * Math.cos(anomaly) : 1;
			rs = p.sunRadius();
			rm = p.moonRadius() * s.sizeScale;
		}
		s.hourAngle = sunAngle - e;
		direction(s.hourAngle, s.lat, p.tiltRad(), s.dir);
		direction(sunAngle, 0, p.tiltRad(), s.sun);
		System.arraycopy(s.dir, 0, s.geo, 0, 3);
		if (exact && bestSpot && !p.parallax() && freq > 0) {
			bestSpot(s, LunarEphemeris.SYNODIC / cycle, gameDays, sunAngle, p.tiltRad());
		}
		if (exact && p.parallax()) {
			// the observer on the ground, not at the Earth's centre: the moon is seen lower by up to its horizontal parallax (0.95 degrees)
			double k = LunarEphemeris.EARTH_RADIUS_KM / s.moonKm, x = s.dir[0], y = s.dir[1] - k, z = s.dir[2], n = Math.sqrt(x * x + y * y + z * z);
			s.dir[0] = x / n;
			s.dir[1] = y / n;
			s.dir[2] = z / n;
		}
		if (exact) {
			// the discs are drawn REALISTIC_DISC_SCALE times the real ones: where the moon is within their contact angle of the sun it is drawn
			// that many times farther from it, so they cover each other as the real ones do, on the same dates, by the same share, for as
			// long (a new moon is dark and by day: the move, up to a few degrees, isn't seen); farther out it returns to its true place
			double from = angle(s.dir, s.sun), to = widen(from, (rs + rm) / REALISTIC_DISC_SCALE, REALISTIC_DISC_SCALE);
			if (to != from && from > 1e-7) {
				turnFromSun(s.sun, s.dir, from, to);
				// the path's frame again (what the shadow map follows): hour angle on the branch it was on, latitude
				double c = Math.cos(p.tiltRad()), sn = Math.sin(p.tiltRad());
				double a = Math.atan2(-s.dir[0], s.dir[1] * c + s.dir[2] * sn) - s.hourAngle;
				s.hourAngle += a - TWO_PI * Math.rint(a / TWO_PI);
				s.lat = Math.asin(clamp(s.dir[1] * sn - s.dir[2] * c));
			}
		}
		s.moonRadius = rm;
		s.sunRadius = rs;
		s.umbraRad = UMBRA * rm;
		s.penumbraRad = PENUMBRA * rm;
		double theta = angle(s.dir, s.sun); // the sun-moon angle the observer sees
		double thetaGeo = angle(s.geo, s.sun); // and from the Earth's centre: the phase and the Earth's shadow are the centre's
		s.sep = theta;
		s.lit = (1 - Math.cos(thetaGeo)) / 2;
		s.phaseAngle = Math.PI - thetaGeo;
		// the moon's centre from the Earth's shadow's; in REALISTIC the moon stays where it is and the shadow is drawn that much farther from
		// it (shade_m2.metal shadeMoonDisc does the same, mode 3), the bigger disc meeting the bigger shadow as the real ones do
		double phi = Math.PI - thetaGeo;
		if (exact) phi = Math.min(phi * REALISTIC_DISC_SCALE, Math.PI);
		s.shadowDist = phi;
		if (p.mode() == MODE_ROTATION) {
			// vanilla's phases and no eclipses: the moon never meets the sun's disc or the Earth's shadow here
			s.sunCover = 0;
			s.sunVisible = 1;
			s.moonLit = 1;
			s.moonRed = 0;
		} else {
			s.sunCover = discOverlap(rs, rm, theta);
			s.sunVisible = Math.pow(1 - s.sunCover, 1.15);
			double[] sh = {1.0, 0.0};
			if (phi <= PENUMBRA * rm + rm) discShadow(phi, rm, sh);
			s.moonLit = sh[0];
			s.moonRed = sh[1];
		}
		// One deterministic seed per lunation (bucket boundary at full moon, so it stays fixed across a whole solar eclipse).
		s.coronaSeed = coronaSeedHash((long) Math.floor((gameDays + cycle * 0.5) / cycle));
		s.valid = true;
	}

	/**
	 * (REALISTIC, best spot) Near a new moon, moves the moon across its path toward the sun by the distance it would miss the sun's
	 * centre by as seen from the Earth's centre, at most by the parallax: what someone standing at the best place on Earth sees.
	 * A central eclipse (total or annular somewhere) then passes through the sun's middle; one that is only partial on Earth stays
	 * partial. The motion along the path, so the date and the time of the middle, is unchanged. s.geo (phase, the Earth's shadow)
	 * is not touched. The full shift holds within 4 degrees of the new moon and is gone beyond 10.
	 */
	private static void bestSpot(State s, double timeScale, double gameDays, double sunAngle, double tilt) {
		LunarEphemeris.Eph now = s.eph, next = s.ephNext;
		double x = now.elong - TWO_PI * Math.rint(now.elong / TWO_PI), y = now.beta;
		double far = Math.toRadians(10), near = Math.toRadians(4);
		if (Math.abs(x) >= far) return;
		double step = 1.0 / 24; // days of the model
		LunarEphemeris.at(LunarEphemeris.jd(gameDays, timeScale) + step, next);
		double dx = next.elong - now.elong, dy = next.beta - now.beta;
		dx -= TWO_PI * Math.rint(dx / TWO_PI);
		double along = (x * dx + y * dy) / (dx * dx + dy * dy);
		double mx = x - along * dx, my = y - along * dy, miss = Math.hypot(mx, my);
		if (miss < 1e-12) return;
		// the moon's parallax less the sun's; 0.9972: the Earth's radius where a grazing axis meets it (it is flattened)
		double parallax = 0.9972 * (Math.asin(LunarEphemeris.EARTH_RADIUS_KM / now.moonKm)
			- Math.asin(LunarEphemeris.EARTH_RADIUS_KM / (now.sunAu * LunarEphemeris.AU_KM)));
		double u = clamp01((far - Math.abs(x)) / (far - near));
		double share = Math.min(miss, parallax) / miss * u * u * (3 - 2 * u);
		double nx = x - mx * share, ny = y - my * share;
		s.hourAngle = sunAngle - nx;
		s.lat = ny;
		direction(s.hourAngle, s.lat, tilt, s.dir);
	}

	/**
	 * (REALISTIC) The angle from the sun the moon is drawn at for its true one: k times it up to contact (the angle at which the real discs
	 * touch), then a straight line to the true angle at twice k times contact (the slope drops to about a half and stays positive, so
	 * the order of the positions never changes), the true angle beyond.
	 */
	static double widen(double theta, double contact, double k) {
		double far = Math.min(2 * k * contact, Math.PI);
		if (theta <= contact) return k * theta;
		if (theta >= far) return theta;
		return k * contact + (theta - contact) * (far - k * contact) / (far - contact);
	}

	/** Turns unit vector v, which stands from rad from the unit vector sun, about sun to stand to rad from it (same side). */
	static void turnFromSun(double[] sun, double[] v, double from, double to) {
		double d = v[0] * sun[0] + v[1] * sun[1] + v[2] * sun[2];
		double ux = v[0] - sun[0] * d, uy = v[1] - sun[1] * d, uz = v[2] - sun[2] * d, n = Math.sqrt(ux * ux + uy * uy + uz * uz);
		double c = Math.cos(to), sn = Math.sin(to) / n;
		v[0] = sun[0] * c + ux * sn;
		v[1] = sun[1] * c + uy * sn;
		v[2] = sun[2] * c + uz * sn;
	}

	/** The angle between two unit vectors (rad), from the cross product so it keeps its precision near 0 and pi. */
	static double angle(double[] a, double[] b) {
		double dot = a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
		double cx = a[1] * b[2] - a[2] * b[1], cy = a[2] * b[0] - a[0] * b[2], cz = a[0] * b[1] - a[1] * b[0];
		return Math.atan2(Math.sqrt(cx * cx + cy * cy + cz * cz), dot);
	}

	/** The share of the first disc (radius rs) covered by the second (rm) with their centres d apart (all radians). */
	public static double discOverlap(double rs, double rm, double d) {
		if (d >= rs + rm) return 0;
		if (d <= Math.abs(rm - rs)) return rm >= rs ? 1 : rm * rm / (rs * rs);
		double a = Math.acos(clamp((d * d + rs * rs - rm * rm) / (2 * d * rs)));
		double b = Math.acos(clamp((d * d + rm * rm - rs * rs) / (2 * d * rm)));
		double area = rs * rs * a + rm * rm * b - 0.5 * Math.sqrt(Math.max((-d + rs + rm) * (d + rs - rm) * (d - rs + rm) * (d + rs + rm), 0));
		return clamp01(area / (Math.PI * rs * rs));
	}

	/**
	 * The light on a point of the moon at distance d from the Earth's shadow's centre, as a share of the unshadowed light: the
	 * penumbra darkens toward the umbra, the umbra keeps a little refracted light, most at its rim (the shader mirrors this in
	 * shadeMoonDisc: the same numbers, tinted copper there).
	 */
	public static double shadowLight(double d, double umbra, double penumbra) {
		double pen = smoothstep(penumbra, umbra, d);
		double white = 1 - 0.55 * pen * pen;
		double u = smoothstep(umbra * 1.06, umbra * 0.94, d);
		double red = 0.012 + 0.07 * Math.exp(-Math.max(umbra - d, 0) / (0.28 * umbra));
		return white + (red - white) * u;
	}

	/** shadowLight averaged over the moon's disc (rings of samples) with the disc's centre phi from the shadow's centre; out: {light, umbra share}. */
	static void discShadow(double phi, double rm, double[] out) {
		double umbra = UMBRA * rm, penumbra = PENUMBRA * rm;
		double sum = shadowLight(phi, umbra, penumbra), red = smoothstep(umbra * 1.06, umbra * 0.94, phi), wsum = 1.0;
		int[] n = {6, 12, 18};
		for (int r = 0; r < 3; r++) {
			double rad = (r + 1) / 3.0 * rm * 0.97, w = (2 * r + 1);
			for (int k = 0; k < n[r]; k++) {
				double t = TWO_PI * (k + 0.5 * r) / n[r];
				double dx = phi - rad * Math.cos(t), dy = rad * Math.sin(t), d = Math.sqrt(dx * dx + dy * dy);
				sum += w / n[r] * shadowLight(d, umbra, penumbra);
				red += w / n[r] * smoothstep(umbra * 1.06, umbra * 0.94, d);
				wsum += w / n[r];
			}
		}
		out[0] = sum / wsum;
		out[1] = red / wsum;
	}

	private static double smoothstep(double e0, double e1, double x) {
		double t = clamp01((x - e0) / (e1 - e0));
		return t * t * (3 - 2 * t);
	}

	private static double clamp(double x) {
		return Math.max(-1, Math.min(1, x));
	}

	private static double clamp01(double x) {
		return Math.max(0, Math.min(1, x));
	}

	private static double frac(double x) {
		return x - Math.floor(x);
	}

	private static double mod(double x, double m) {
		return x - m * Math.floor(x / m);
	}

	private static double wrap(double x) {
		return x - SYNODIC_DAYS * Math.rint(x / SYNODIC_DAYS);
	}
}
