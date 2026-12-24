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
 * (real moon) The Earth-Moon-Sun system as it is, for LunarOrbit's REALISTIC mode: the moon's ecliptic longitude, latitude and
 * distance from the principal terms of the lunar theory (the truncated ELP-2000/82 series as given in Meeus, "Astronomical
 * Algorithms", chapter 47), the sun's longitude and distance (chapter 25), the optical libration (chapter 53). Nothing here is a
 * game constant: the synodic month (29.530589 d), the draconic month (27.212221 d), the anomalistic month (27.554550 d), the
 * orbit's tilt (5.145 degrees, with its real wobble), its eccentricity (the moon's distance 356,400 to 406,700 km and the
 * sun's 0.983 to 1.017 AU), the discs (sun 695,700 km, moon 1,737.4 km) all come out of the series, so eclipses come when and as
 * often as they do in the sky (the eclipse seasons, the saros, the lot).
 * <p>
 * Time: one game day is one mean solar day (24,000 ticks = 24 h of the model). Game time 0.75 days (the first midnight of a
 * world) is {@link #ANCHOR_JD}, a full moon with no eclipse near it, so a new world starts as vanilla's does: a full moon
 * at the first midnight. From there the game's clock is the real calendar (a game day = a real day), so a real eclipse's date
 * is the same date counted in game days. Accuracy: the longitude to about 0.01 degree and the latitude to 0.003 degree
 * (the moon's disc is 0.52): enough for the type of every eclipse; the contact times to a few minutes. Pure math, no game classes.
 */
public final class LunarEphemeris {
	private LunarEphemeris() {
	}

	/** Mean periods in days (the J2000 values). */
	public static final double SYNODIC = 29.530588861, DRACONIC = 27.212220817, ANOMALISTIC = 27.554549878, SIDEREAL = 27.321661547;
	/** The tropical year and the eclipse year (the sun's return to a node), days. */
	public static final double TROPICAL_YEAR = 365.24219, ECLIPSE_YEAR = 346.620075;
	/** The moon's mean orbital inclination to the ecliptic (degrees), its mean eccentricity, and the tilt of its equator to the ecliptic (degrees). */
	public static final double INCLINATION_DEG = 5.145, ECCENTRICITY = 0.0549, EQUATOR_TILT_DEG = 1.54242;
	/** Radii and distances: the moon (IAU), the sun (IAU nominal), the Earth's equator, the astronomical unit, the moon's mean distance (km). */
	public static final double MOON_RADIUS_KM = 1737.4, SUN_RADIUS_KM = 695700.0, EARTH_RADIUS_KM = 6378.137, AU_KM = 149597870.7, MOON_MEAN_KM = 384400.0;
	/** The angular radii at the mean distances (rad): the sun's 0.2666 degrees (mean over the year), the moon's 0.2590. */
	public static final double SUN_MEAN_RADIUS = Math.asin(SUN_RADIUS_KM / AU_KM), MOON_MEAN_RADIUS = Math.asin(MOON_RADIUS_KM / MOON_MEAN_KM);
	/** Julian date of J2000.0 and of game time 0.75 days (a new world's first midnight: the true full moon of 2000-02-19, 4 h 28 m UT after the date's start, 2.4 degrees from the node: no eclipse). */
	public static final double JD_J2000 = 2451545.0;
	public static final double ANCHOR_JD = 2451594.18623;
	/** One game day counts as this many real days of the model: 1 (a game day is a day). */
	public static final double GAME_DAY_DAYS = 1.0;

	/** One instant. Angles in radians, distances in km / AU. */
	public static final class Eph {
		/** Elongation of the moon from the sun (0 new .. pi full, 0..2pi), the moon's ecliptic longitude and latitude, the sun's apparent longitude. */
		public double elong, moonLon, beta, sunLon;
		/** The moon's distance (km), the sun's (AU). */
		public double moonKm, sunAu;
		/** The discs' angular radii (rad). */
		public double moonRadius, sunRadius;
		/** The optical libration (rad): longitude (positive = the moon ahead of its mean place), latitude (positive = north limb tipped toward us). */
		public double libLon, libLat;
		/** The argument of latitude F (rad): where the moon is on its orbit from the ascending node. */
		public double argLat;
	}

	private static final double D2R = Math.PI / 180.0, TWO_PI = 2 * Math.PI;

	// Meeus table 47.A: D, M, M', F, sum l (1e-6 deg), sum r (1e-3 km)
	private static final int[][] LR = {
		{0, 0, 1, 0, 6288774, -20905355}, {2, 0, -1, 0, 1274027, -3699111}, {2, 0, 0, 0, 658314, -2955968},
		{0, 0, 2, 0, 213618, -569925}, {0, 1, 0, 0, -185116, 48888}, {0, 0, 0, 2, -114332, -3149},
		{2, 0, -2, 0, 58793, 246158}, {2, -1, -1, 0, 57066, -152138}, {2, 0, 1, 0, 53322, -170733},
		{2, -1, 0, 0, 45758, -204586}, {0, 1, -1, 0, -40923, -129620}, {1, 0, 0, 0, -34720, 108743},
		{0, 1, 1, 0, -30383, 104755}, {2, 0, 0, -2, 15327, 10321}, {0, 0, 1, 2, -12528, 0},
		{0, 0, 1, -2, 10980, 79661}, {4, 0, -1, 0, 10675, -34782}, {0, 0, 3, 0, 10034, -23210},
		{4, 0, -2, 0, 8548, -21636}, {2, 1, -1, 0, -7888, 24208}, {2, 1, 0, 0, -6766, 30824},
		{1, 0, -1, 0, -5163, -8379}, {1, 1, 0, 0, 4987, -16675}, {2, -1, 1, 0, 4036, -12831},
		{2, 0, 2, 0, 3994, -10445}, {4, 0, 0, 0, 3861, -11650}, {2, 0, -3, 0, 3665, 14403},
		{0, 1, -2, 0, -2689, -7003}, {2, 0, -1, 2, -2602, 0}, {2, -1, -2, 0, 2390, 10056},
		{1, 0, 1, 0, -2348, 6322}, {2, -2, 0, 0, 2236, -9884}, {0, 1, 2, 0, -2120, 5751},
		{0, 2, 0, 0, -2069, 0}, {2, -2, -1, 0, 2048, -4950}, {2, 0, 1, -2, -1773, 4130},
		{2, 0, 0, 2, -1595, 0}, {4, -1, -1, 0, 1215, -3958}, {0, 0, 2, 2, -1110, 0},
		{3, 0, -1, 0, -892, 3258}, {2, 1, 1, 0, -810, 2616}, {4, -1, -2, 0, 759, -1897},
		{0, 2, -1, 0, -713, -2117}, {2, 2, -1, 0, -700, 2354}, {2, 1, -2, 0, 691, 0},
		{2, -1, 0, -2, 596, 0}, {4, 0, 1, 0, 549, -1423}, {0, 0, 4, 0, 537, -1117},
		{4, -1, 0, 0, 520, -1571}, {1, 0, -2, 0, -487, -1739},
	};
	// Meeus table 47.B: D, M, M', F, sum b (1e-6 deg)
	private static final int[][] B = {
		{0, 0, 0, 1, 5128122}, {0, 0, 1, 1, 280602}, {0, 0, 1, -1, 277693}, {2, 0, 0, -1, 173237},
		{2, 0, -1, 1, 55413}, {2, 0, -1, -1, 46271}, {2, 0, 0, 1, 32573}, {0, 0, 2, 1, 17198},
		{2, 0, 1, -1, 9266}, {0, 0, 2, -1, 8822}, {2, -1, 0, -1, 8216}, {2, 0, -2, -1, 4324},
		{2, 0, 1, 1, 4200}, {2, 1, 0, -1, -3359}, {2, -1, -1, 1, 2463}, {2, -1, 0, 1, 2211},
		{2, -1, -1, -1, 2065}, {0, 1, -1, -1, -1870}, {4, 0, -1, -1, 1828}, {0, 1, 0, 1, -1794},
		{0, 0, 0, 3, -1749}, {0, 1, -1, 1, -1565}, {1, 0, 0, 1, -1491}, {0, 1, 1, 1, -1475},
		{0, 1, 1, -1, -1410}, {0, 1, 0, -1, -1344}, {1, 0, 0, -1, -1335}, {0, 0, 3, 1, 1107},
		{4, 0, 0, -1, 1021}, {4, 0, -1, 1, 833}, {0, 0, 1, -3, 777}, {4, 0, -2, 1, 671},
		{2, 0, 0, -3, 607}, {2, 0, 2, -1, 596}, {2, -1, 1, -1, 491}, {2, 0, -2, 1, -451},
		{0, 0, 3, -1, 439}, {2, 0, 2, 1, 422}, {2, 0, -3, -1, 421}, {2, 1, -1, 1, -366},
	};

	private static double poly(double t, double... c) {
		double r = 0, p = 1;
		for (double v : c) {
			r += v * p;
			p *= t;
		}
		return r;
	}

	private static double mod(double x, double m) {
		return x - m * Math.floor(x / m);
	}

	/** The system at Julian date jd (dynamical time; the model has no clock to tell UT from it). */
	public static void at(double jd, Eph o) {
		double t = (jd - JD_J2000) / 36525.0;
		double lp = D2R * poly(t, 218.3164477, 481267.88123421, -0.0015786, 1.0 / 538841, -1.0 / 65194000);
		double d = D2R * poly(t, 297.8501921, 445267.1114034, -0.0018819, 1.0 / 545868, -1.0 / 113065000);
		double m = D2R * poly(t, 357.5291092, 35999.0502909, -0.0001536, 1.0 / 24490000);
		double mp = D2R * poly(t, 134.9633964, 477198.8675055, 0.0087414, 1.0 / 69699, -1.0 / 14712000);
		double f = D2R * poly(t, 93.2720950, 483202.0175233, -0.0036539, -1.0 / 3526000, 1.0 / 863310000);
		double om = D2R * poly(t, 125.0445479, -1934.1362891, 0.0020754, 1.0 / 467441, -1.0 / 60616000);
		double a1 = D2R * (119.75 + 131.849 * t), a2 = D2R * (53.09 + 479264.290 * t), a3 = D2R * (313.45 + 481266.484 * t);
		double e1 = 1 - 0.002516 * t - 0.0000074 * t * t, e2 = e1 * e1;
		double sl = 0, sr = 0, sb = 0;
		for (int[] r : LR) {
			double arg = r[0] * d + r[1] * m + r[2] * mp + r[3] * f;
			int am = Math.abs(r[1]);
			double ec = am == 1 ? e1 : am == 2 ? e2 : 1;
			sl += r[4] * ec * Math.sin(arg);
			sr += r[5] * ec * Math.cos(arg);
		}
		for (int[] r : B) {
			double arg = r[0] * d + r[1] * m + r[2] * mp + r[3] * f;
			int am = Math.abs(r[1]);
			double ec = am == 1 ? e1 : am == 2 ? e2 : 1;
			sb += r[4] * ec * Math.sin(arg);
		}
		sl += 3958 * Math.sin(a1) + 1962 * Math.sin(lp - f) + 318 * Math.sin(a2);
		sb += -2235 * Math.sin(lp) + 382 * Math.sin(a3) + 175 * Math.sin(a1 - f) + 175 * Math.sin(a1 + f)
			+ 127 * Math.sin(lp - mp) - 115 * Math.sin(lp + mp);
		double lon = mod(lp + D2R * sl / 1e6, TWO_PI);
		double beta = D2R * sb / 1e6;
		o.moonKm = 385000.56 + sr / 1000.0;
		o.beta = beta;
		o.moonLon = lon;

		// the sun (Meeus 25): true longitude, distance, minus the aberration (the apparent place)
		double l0 = D2R * poly(t, 280.46646, 36000.76983, 0.0003032);
		double ms = D2R * poly(t, 357.52911, 35999.05029, -0.0001537);
		double ecc = poly(t, 0.016708634, -0.000042037, -0.0000001267);
		double c = D2R * ((1.914602 - 0.004817 * t - 0.000014 * t * t) * Math.sin(ms) + (0.019993 - 0.000101 * t) * Math.sin(2 * ms) + 0.000289 * Math.sin(3 * ms));
		double nu = ms + c;
		o.sunAu = 1.000001018 * (1 - ecc * ecc) / (1 + ecc * Math.cos(nu));
		o.sunLon = mod(l0 + c - D2R * 0.00569 / o.sunAu * 1.0, TWO_PI);
		o.elong = mod(lon - o.sunLon, TWO_PI);
		o.moonRadius = Math.asin(MOON_RADIUS_KM / o.moonKm);
		o.sunRadius = Math.asin(SUN_RADIUS_KM / (o.sunAu * AU_KM));

		// optical libration (Meeus 53): the sub-Earth point's selenographic longitude and latitude
		double w = lon - om, i = D2R * EQUATOR_TILT_DEG;
		double cb = Math.cos(beta), sbeta = Math.sin(beta);
		double a = Math.atan2(Math.sin(w) * cb * Math.cos(i) - sbeta * Math.sin(i), Math.cos(w) * cb);
		double ll = a - f;
		ll = ll - TWO_PI * Math.rint(ll / TWO_PI);
		o.libLon = ll;
		o.libLat = -Math.asin(Math.max(-1, Math.min(1, -Math.sin(w) * cb * Math.sin(i) - sbeta * Math.cos(i))));
		o.argLat = mod(f, TWO_PI);
	}

	/** Julian date of game time gameDays (days) with the model's clock running timeScale times real time (1 = the real calendar). */
	public static double jd(double gameDays, double timeScale) {
		return ANCHOR_JD + (gameDays - 0.75) * GAME_DAY_DAYS * timeScale;
	}
}
