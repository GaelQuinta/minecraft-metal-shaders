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
package mcopt.metal.shade.clouds;

/**
 * The daily weather of the sky (bible E05, original): every Minecraft day gets its own humidity, warmth and wind from a
 * hash of the day number (and mcopt.shade.clouds.seed), so some days are clear with a few small fair-weather cumulus,
 * others crowded with tall ones, with streaky cirrus or without, calm or windy. The day's values hold from morning to
 * evening and change overnight (smoothly, between dusk and the next sunrise). Rain and thunder take over on top: the sky
 * closes into one continuous deck (coverage above 1), bases darken, storms tower. Cosmetic and per client. Pure maths, no game types.
 * (2026-12, merged from the branch) With mcopt.shade.clouds.dailyWeather on (opt-in; off by default), twenty varied profiles
 * mapped onto this mod's cumulus, altocumulus, cirrus and high sheet) set the day's amounts and densities instead;
 * the humidity-based weather above remains with the key off. Clear days, coherent weather and rain still apply on top.
 * The profiles are dealt from a weighted shuffled bag (dailyMode 3, the default: common skies come more often, the heavy ones
 * rarely, none twice in a row, and with the gradual changes no jump from a clear sky to a storm) and each day nudges its
 * profile's values a little (dailyVariety; a layer's coverage and density together), so no two days repeat and no cycle
 * shows. The curled cirrus and the high sheet are opt-in too.
 */
public final class CloudWeather {
	/**
	 * (overcast) The coverage rain and thunder take the sky to. Above 1 the cells merge into one continuous deck; the thinnest
	 * regions (the regional offset at its lowest, -0.275) close from 1.4, so 1.6 leaves a margin.
	 */
	static final float RAIN_COVER = 1.6f;
	/** Smoothed values for this frame. */
	public float coverage = 0.45f, type = 0.5f, cirrus = 0.4f, storm, windSpeed = 4f;
	/** (2026-11) The day's altocumulus amount (0..1; CloudParams x the player's mcopt.shade.clouds.alto). */
	public float alto;
	/** (2026-12) Daily profile density multipliers (1 = the mod's normal extinction). */
	public float cumulusDensity = 1f, altoDensity = 1f;
	/**
	 * (2026-12, the realistic-er look) The curled cirrus' coverage and density and the high sheet's, in the profile's own units
	 * (coverage 0..2, density 0..1.5). {@link #cirrus} stays the cirrus fibratus' amount for the previous look.
	 */
	public float cirrusCoverage = 0.07f, cirrusDensity = 0.1f, astrCoverage, astrDensity = 0.3f;
	/**
	 * (storm sky) How far the sky is in its rain (0..1): the rain or the thunder itself and, with the coherent weather, the
	 * minutes of gathering before it (up to 0.62) and of breaking up after it (up to 0.68). The storm looks follow it.
	 */
	float wetLook;
	/** Unit wind direction (xz). */
	public float windX = 1f, windZ = 0f;
	private boolean started;
	/** (1.2.7, issue #24) The wind blows the clouds east to west, as vanilla's (mcopt.shade.clouds.windDir=vanilla, the default; weather = a direction per day). */
	static final boolean VANILLA_DIRECTION = !"weather".equalsIgnoreCase(System.getProperty("mcopt.shade.clouds.windDir", "vanilla").trim());
	/** (1.1) The player's coverage offset and type last frame (a change takes the new coverage and type at once). */
	private float lastUserCoverage, lastUserType = -1f;
	/** (clear skies) The player's clear-day share last frame (a change shows at once, as the coverage setting). */
	private float lastClearDays = -1f;
	/** (2026-12) Daily-weather controls last frame: snap immediately when changed in settings (including under /tick freeze). */
	private boolean lastDaily;
	private int lastDailyMode = -1, lastDailyPreset = -1, lastDailyOffset;
	private final float[] weightBuf = new float[20], dayABuf = new float[10], dayBBuf = new float[10];
	/** (clear skies) clearSky's answer this frame. */
	private final float[] clearOut = new float[2];
	/** (coherent weather) The temperate biomes' humidity on ShadeVl.biomeHumidity's scale: no bias on the coverage. */
	public static final float TEMPERATE = 0.6f;
	/**
	 * (coherent weather) What the game knows about the weather around the player, set before update (ShadeClouds); the defaults
	 * leave the daily weather alone. rainSoon: 0..1, how near the next rain is, where the client can know it (the single-player
	 * world's rain timer over its last minutes). biomeHumidity: the camera's biome, 0 arid .. 1 jungle.
	 */
	public float rainSoon, biomeHumidity = TEMPERATE;
	/** (coherent weather) The biome's humidity as the sky follows it (BIOME_SECONDS), and the rain's memory once it stops (AFTER_SECONDS). */
	private float biome = TEMPERATE, after;
	/**
	 * (coherent weather) How much of the biome's humidity (around TEMPERATE) goes into the coverage; over how long the sky
	 * follows a new biome (a border is crossed in a step, a sky changes with the region); how long the rain's clouds take to
	 * break up after the last drop; and the coverage they gather to before the rain and break up from after it (under 1: only
	 * the rain itself merges the cells into the deck).
	 */
	static final float BIOME_GAIN = 0.5f, BIOME_SECONDS = 45f, AFTER_SECONDS = 150f, GATHER_COVER = 0.95f;

	/**
	 * (2026-12, daily profiles; merged from the branch) Per day: cumulus coverage/density, large-cumulus c/d, altocumulus c/d
	 * (the puffs), cirrus c/d, and the high sheet c/d (coverage 0..2, density 0..1.5). The two cumulus-family layers
	 * are merged into this mod's single cumulus system; its l2 and l3 map to the altocumulus and the curled cirrus.
	 */
	private static final float[][] DAILY = {
		{0.00f,0.00f,0.00f,0.00f,0.00f,0.00f,0.01f,0.02f,0.00f,0.00f},
		{0.32f,0.22f,0.06f,0.08f,0.04f,0.05f,0.08f,0.06f,0.00f,0.00f},
		{0.08f,0.12f,0.72f,0.78f,0.06f,0.05f,0.10f,0.06f,0.00f,0.00f},
		{0.18f,0.14f,0.10f,0.10f,1.15f,0.58f,0.20f,0.12f,0.03f,0.03f},
		{0.04f,0.03f,0.05f,0.04f,0.12f,0.07f,1.30f,0.36f,0.08f,0.05f},
		{0.10f,0.08f,0.06f,0.05f,0.10f,0.08f,0.35f,0.12f,1.35f,0.68f},
		{0.58f,0.42f,0.18f,0.16f,0.28f,0.18f,0.12f,0.08f,0.18f,0.12f},
		{0.86f,0.62f,0.24f,0.22f,0.12f,0.10f,0.06f,0.04f,0.04f,0.03f},
		{0.14f,0.10f,1.05f,0.92f,0.35f,0.24f,0.18f,0.10f,0.16f,0.10f},
		{0.48f,0.32f,0.38f,0.30f,0.92f,0.50f,0.28f,0.15f,0.42f,0.30f},
		{0.78f,0.68f,0.88f,0.72f,0.70f,0.52f,0.18f,0.10f,1.30f,0.82f},
		{1.28f,1.18f,1.72f,1.42f,0.48f,0.34f,0.10f,0.06f,0.28f,0.18f},
		{0.06f,0.05f,0.12f,0.10f,0.22f,0.14f,0.72f,0.22f,0.55f,0.34f},
		{0.38f,0.26f,0.02f,0.02f,0.70f,0.44f,0.42f,0.18f,0.12f,0.08f},
		{0.02f,0.02f,0.42f,0.34f,0.04f,0.03f,0.06f,0.04f,0.00f,0.00f},
		{0.68f,0.48f,0.58f,0.46f,0.18f,0.12f,0.95f,0.28f,0.68f,0.46f},
		{0.24f,0.18f,0.30f,0.25f,1.32f,0.72f,0.32f,0.14f,0.76f,0.50f},
		{1.12f,0.98f,1.34f,1.12f,0.86f,0.66f,0.16f,0.09f,1.48f,1.05f},
		{0.12f,0.08f,0.82f,0.88f,0.05f,0.04f,0.28f,0.11f,0.20f,0.14f},
		{0.52f,0.36f,0.14f,0.12f,0.46f,0.30f,1.05f,0.31f,0.92f,0.62f},
	};

	/** Day values: humidity, warmth, wind, cirrus, wind angle (radians), altocumulus (2026-11), clear-day roll (clear skies). */
	static float[] day(long day, long seed) {
		long h = mix(day * 0x9E3779B97F4A7C15L + seed * 0xD1B54A32D192ED03L + 0x2545F4914F6CDD1DL);
		float humidity = unit(h);
		float warmth = unit(h = mix(h));
		float wind = unit(h = mix(h));
		float cirrus = unit(h = mix(h));
		float angle = unit(mix(h)) * 6.2831853f;
		float alto = unit(mix(mix(h))); // (2026-11, after the others: they stay as they were)
		float clear = unit(mix(mix(mix(h)))); // (clear skies, after the others too)
		return new float[] {humidity, warmth, wind, cirrus, angle, alto, clear};
	}

	/**
	 * (variety) How often each profile comes, relative to the average (1 = as often as every twentieth day): common fair-weather
	 * days 2.0, plain ones 1.2, the more particular skies (a field of altocumulus, a cirrus day, a thin sheet) 0.8, the clear
	 * sky and the heavy overcast and towering ones 0.5, the full storm 0.3. Live per profile (mcopt.shade.clouds.day<N>.weight,
	 * 0..4; 0 = never); mcopt.shade.clouds.dailyRarity blends them toward all-equal (0 = every profile as often as any other).
	 */
	private static final float[] WEIGHT = {
		0.5f, 2.0f, 1.2f, 0.8f, 0.8f, 0.8f, 2.0f, 2.0f, 0.8f, 1.2f,
		0.5f, 0.5f, 0.8f, 1.2f, 1.2f, 1.2f, 0.8f, 0.3f, 0.8f, 0.8f,
	};
	private static final String[] WEIGHT_KEYS = new String[20];
	private static final String[][] DAY_KEYS = new String[20][10];
	/** (variety) How much sky each profile closes, 0 (clear) .. 1 (the heaviest): the gradual changes compare days by it. */
	private static final float[] LOAD = new float[20];
	/** (variety) The largest step in LOAD between two days that the gradual changes leave alone (a clear sky next to a storm is 1). */
	static final float MAX_STEP = 0.45f;
	static {
		String[] names = {"cumulusCoverage", "cumulusDensity", "largeCumulusCoverage", "largeCumulusDensity",
			"altocumulusCoverage", "altocumulusDensity", "cirrusCoverage", "cirrusDensity", "altostratusCoverage", "altostratusDensity"};
		float top = 1e-6f;
		for (int i = 0; i < 20; i++) {
			WEIGHT_KEYS[i] = "mcopt.shade.clouds.day" + i + ".weight";
			for (int j = 0; j < 10; j++) DAY_KEYS[i][j] = "mcopt.shade.clouds.day" + i + "." + names[j];
			float[] r = DAILY[i];
			float cumulus = 1f - (1f - Math.min(r[0], 1f)) * (1f - Math.min(r[2], 1f));
			float density = (r[0] * r[1] + r[2] * r[3]) / Math.max(r[0] + r[2], 0.001f);
			LOAD[i] = cumulus * (0.5f + 0.5f * Math.min(density / 0.6f, 1.2f)) + 0.35f * Math.min(r[4], 1f)
				+ 0.45f * Math.min(r[8], 1.4f) * (0.5f + r[9]);
			top = Math.max(top, LOAD[i]);
		}
		for (int i = 0; i < 20; i++) LOAD[i] /= top;
	}

	/** (variety) A profile's default frequency (the settings screen shows it). */
	public static float defaultWeight(int profile) {
		return WEIGHT[Math.floorMod(profile, 20)];
	}

	/**
	 * (variety) The twenty profiles' weights now: each live value blended toward 1 by the rarity setting, so at 0 they are all
	 * equal (the plain shuffled bag). Never all zero.
	 */
	static float[] weights() {
		return weights(new float[20]);
	}

	private static float[] weights(float[] w) {
		float rarity = CloudConfig.dailyRarity();
		float sum = 0f;
		for (int i = 0; i < 20; i++) {
			w[i] = lerp(1f, mcopt.metal.shade.Live.f(WEIGHT_KEYS[i], WEIGHT[i], 0f, 4f), rarity);
			sum += w[i];
		}
		if (sum < 1e-4f) java.util.Arrays.fill(w, 1f);
		return w;
	}

	/** (variety) A hash's signed roll, -1..1, for a day, a seed and a tag (the values below each take their own). */
	private static float roll(long day, long seed, int tag) {
		return 2f * unit(mix(day * 0x9E3779B97F4A7C15L + seed * 0xD1B54A32D192ED03L + tag * 0xA24BAED4963EE407L + 0x5851F42D4C957F2DL)) - 1f;
	}

	/**
	 * (2026-12) The twenty profile values of a day, each overridable live (mcopt.shade.clouds.dayN.<n>), then (variety) nudged
	 * by the day itself: each value by up to +-dailyVariety of itself, from three rolls of the day number. One is the whole day's
	 * (a day leans a little heavier or lighter in every layer), one is the layer's (its coverage and its density move the same
	 * way, so more cloud is also thicker cloud) and one is the value's own; dailyLink is the share the first two take.
	 */
	private static float[] profile(int preset, long day, long seed, float[] values) {
		int p = Math.floorMod(preset, DAILY.length);
		float[] base = DAILY[p];
		String[] keys = DAY_KEYS[p];
		float variety = CloudConfig.dailyVariety(), link = CloudConfig.dailyLink();
		float whole = variety > 0f ? roll(day, seed, 31) : 0f, layer = 0f;
		for (int i = 0; i < values.length; i++) {
			float hi = (i & 1) == 0 ? 2f : 1.5f;
			float v = mcopt.metal.shade.Live.f(keys[i], base[i], 0f, hi);
			if (variety > 0f) {
				if ((i & 1) == 0) layer = roll(day, seed, 21 + (i >> 1)); // (a layer's coverage and its density share the roll)
				float shared = 0.4f * whole + 0.6f * layer;
				// keyed by the day number, not the preset: the same preset on another day differs. A fraction of the value, so a
				// zero stays zero; a day's values are the same whichever frame asks, so the blend into the next day is continuous
				v *= 1f + variety * ((1f - link) * roll(day, seed, i + 1) + link * shared);
			}
			values[i] = Math.max(0f, Math.min(hi, v));
		}
		return values;
	}

	/**
	 * (variety) What it costs for profile b to follow profile a: the same profile twice is ruled out (100), and with the
	 * gradual changes a change of sky above MAX_STEP costs 1, and more the further it goes.
	 */
	private static float cost(int a, int b, boolean gradual) {
		if (a == b) return 100f;
		float gap = Math.abs(LOAD[a] - LOAD[b]);
		return gradual && gap > MAX_STEP ? 1f + 10f * (gap - MAX_STEP) : 0f;
	}

	/**
	 * (variety) One round's cards, in a random order: twenty cards drawn from the profiles by their weights (systematic
	 * resampling: a profile of weight w gets 20 w / sum cards, rounded up or down by the round's own roll, so a common one
	 * comes about twice, a rare one in about every second round, and with all weights equal each comes exactly once), then
	 * shuffled (Fisher-Yates on a hash of the round and the seed).
	 */
	private static void draw(long round, long seed, float[] weight, int[] cards) {
		double total = 0.0;
		for (float w : weight) total += w;
		long h = mix(round * 0x9E3779B97F4A7C15L + seed * 0xD1B54A32D192ED03L + 0x14057B7EF767814FL);
		double offset = (h >>> 11) / (double) (1L << 53), edge = 0.0;
		int n = 0, top = 0;
		for (int i = 0; i < 20; i++) {
			if (weight[i] > weight[top]) top = i;
			double from = Math.ceil(edge - offset);
			edge += 20.0 * weight[i] / total;
			double to = Math.ceil(edge - offset);
			for (long c = (long) Math.max(from, 0.0); c < (long) to && n < 20; c++) cards[n++] = i;
		}
		while (n < 20) cards[n++] = top; // (rounding at the edge: the commonest takes the last card)
		for (int i = 19; i > 0; i--) {
			h = mix(h);
			int j = (int) ((h >>> 33) % (i + 1));
			int t = cards[i];
			cards[i] = cards[j];
			cards[j] = t;
		}
	}

	/** (variety) The cost of a whole round's order (see cost), with its first card after the one the round before ended on. */
	private static float cost(int[] c, int last, boolean gradual) {
		float total = cost(last, c[0], gradual);
		for (int i = 0; i < 19; i++) total += cost(c[i], c[i + 1], gradual);
		return total;
	}

	/**
	 * (variety) The profile the shuffled bag deals to a day. The round's shuffled cards are put in a better order by swapping:
	 * each step makes the one swap that lowers the cost of the order most (none twice in a row; with the gradual changes, as
	 * few abrupt changes of sky as the cards allow), until no swap helps. The last card never moves, and the first is judged
	 * against the previous round's last card as drawn, so a day needs its round and the one before and no more, and the
	 * answer is the same whichever day is asked first.
	 */
	static int dealt(long day, long seed, float[] weight, boolean gradual) {
		long round = Math.floorDiv(day, 20L);
		int slot = (int) Math.floorMod(day, 20L);
		// (two rounds are kept: a frame asks for today's and tomorrow's, which are one round but for the last day of each)
		int key = java.util.Arrays.hashCode(weight);
		Deck a = deckA, b = deckB;
		if (a != null && a.matches(round, seed, gradual, key)) return a.cards[slot];
		if (b != null && b.matches(round, seed, gradual, key)) return b.cards[slot];
		int[] cards = order(round, seed, weight, gradual);
		deckB = a;
		deckA = new Deck(round, seed, gradual, key, cards);
		return cards[slot];
	}

	/** (variety) A round's order, kept for the frames that follow (see dealt). */
	private record Deck(long round, long seed, boolean gradual, int weights, int[] cards) {
		boolean matches(long r, long s, boolean g, int w) {
			return this.round == r && this.seed == s && this.gradual == g && this.weights == w;
		}
	}

	private static volatile Deck deckA, deckB;

	private static int[] order(long round, long seed, float[] weight, boolean gradual) {
		int[] c = new int[20], before = new int[20];
		draw(round, seed, weight, c);
		draw(round - 1, seed, weight, before);
		int last = before[19];
		float now = cost(c, last, gradual);
		for (int step = 0; step < 40 && now > 0f; step++) {
			float best = now;
			int bi = -1, bj = -1;
			for (int i = 0; i < 19; i++) {
				for (int j = i + 1; j < 19; j++) {
					if (c[i] == c[j]) continue;
					int t = c[i]; c[i] = c[j]; c[j] = t;
					float x = cost(c, last, gradual);
					c[j] = c[i]; c[i] = t;
					if (x < best - 1e-4f) { best = x; bi = i; bj = j; }
				}
			}
			if (bi < 0) break;
			int t = c[bi]; c[bi] = c[bj]; c[bj] = t;
			now = best;
		}
		return c;
	}

	/** (2026-12) Which profile a day takes: the shuffled bag, the sequence (offset), a weighted deterministic random pick, or the fixed one. */
	private static int profileIndex(long day, long seed, float[] weight) {
		int mode = CloudConfig.dailyMode();
		if (mode == 1) {
			float sum = 0f;
			int last = 0;
			for (int i = 0; i < 20; i++) {
				sum += weight[i];
				if (weight[i] > 0f) last = i;
			}
			float t = unit(mix((day + CloudConfig.dailyOffset()) * 0x9E3779B97F4A7C15L + seed)) * sum;
			for (int i = 0; i < 20; i++) if ((t -= weight[i]) < 0f) return i;
			return last;
		}
		if (mode == 2) return CloudConfig.dailyPreset();
		if (mode == 3) return dealt(day + CloudConfig.dailyOffset(), seed, weight, CloudConfig.dailyGradual());
		return (int) Math.floorMod(day + CloudConfig.dailyOffset(), 20L);
	}

	/**
	 * (clear skies) Whether day (the world's day number: 0 = from the sunrise of day 0) is a clear one, for the player's share of
	 * clear days (CloudConfig.clearDays): its own roll among the day values, so a day keeps its answer. Its night is clear too
	 * (it turns over the next morning, CLEAR_FROM..CLEAR_TO), and the aurora is likelier on it (dims.AuroraNights).
	 */
	public static boolean clearDay(long day, long seed, float share) {
		if (day == 0L && share < 1f) return false; // Keep day 0 (new worlds) showing full clouds unless forced to 100% clear.
		return day(day, seed)[6] < share;
	}

	/** (clear skies) A clear day's coverage: a light scatter of small fair-weather cumulus (clearCover). */
	static final float CLEAR_COVER_MIN = 0.10f, CLEAR_COVER_MAX = 0.22f;
	/**
	 * (clear skies) The clear sky's turnover around a sunrise (06:00), in days: from 05:00 (the aurora fades from about 05:10 to
	 * 05:45, still in the night's sky: the clouds are only about a tenth of the way by then) to 09:00, so the new day's clouds
	 * build, or the night's burn off, through the morning.
	 */
	static final double CLEAR_FROM = -1.0 / 24.0, CLEAR_TO = 3.0 / 24.0;
	/** (clear skies) The day values' blend at midnight (update's w at u 0.75, 00:00): the night's humidity (nightHumidity). */
	static final float MIDNIGHT = smoothstep(0.55f, 1.0f, 0.75f);

	/**
	 * (clear skies) A clear day's cap on the daily weather's coverage, by its roll: from CLEAR_COVER_MIN to CLEAR_COVER_MAX,
	 * so clear days differ too without looking completely empty. NaN on a day that isn't clear.
	 */
	static float clearCover(long day, long seed, float share) {
		if (day == 0L && share < 1f) return Float.NaN;
		float r = day(day, seed)[6];
		return r < share ? CLEAR_COVER_MIN + (CLEAR_COVER_MAX - CLEAR_COVER_MIN) * (r / share) : Float.NaN;
	}

	/**
	 * (clear skies) The clear sky at days (the world's clock in days, 0 = sunrise of day 0) over the daily weather's coverage
	 * cov: out[0] how clear (1 on a clear day and its night, 0 on the others), out[1] the coverage (a clear day's cap on cov).
	 * Both turn over the next morning, CLEAR_FROM..CLEAR_TO, unlike the other day values (from 19:00 to sunrise).
	 */
	static void clearSky(double days, long seed, float share, float cov, float[] out) {
		long sunrise = Math.round(days); // the nearest one (the turnover stays well inside half a day of it)
		double t = days - sunrise;
		long before = (long) Math.floor(days), after = before;
		float turn = 0f;
		if (t > CLEAR_FROM && t < CLEAR_TO) {
			before = sunrise - 1;
			after = sunrise;
			turn = smoothstep((float) CLEAR_FROM, (float) CLEAR_TO, (float) t);
		}
		float capB = clearCover(before, seed, share), capA = clearCover(after, seed, share);
		out[0] = lerp(Float.isNaN(capB) ? 0f : 1f, Float.isNaN(capA) ? 0f : 1f, turn);
		out[1] = lerp(Float.isNaN(capB) ? cov : Math.min(cov, capB), Float.isNaN(capA) ? cov : Math.min(cov, capA), turn);
	}

	/**
	 * The daily weather's coverage from its humidity and warmth, 0.10..0.72: fair-weather days stay open, humid ones crowd, warm
	 * dry ones open up a little more. (2026-12) That last dip ramps in around warmth 0.7 and humidity 0.35, 0.05 on each side,
	 * instead of a hard cut: the night's blend of two days crossed the cut, and on about one night in five the coverage dropped
	 * by 0.12 within a few seconds and came back a little later.
	 */
	static float baseCover(float humidity, float warmth) {
		return 0.22f + 0.5f * humidity - 0.12f * smoothstep(0.65f, 0.75f, warmth) * (1f - smoothstep(0.3f, 0.4f, humidity));
	}

	/**
	 * (coherent weather) The daily weather's coverage where and when the player is. The clouds build through the day to
	 * mid-afternoon (14:00) and thin out through the night (least at 02:00), by 10 % on a cool day to 25 % on a warm one
	 * (convection); dry biomes open the sky and humid ones crowd it (BIOME_GAIN around the temperate 0.6: -0.25 over a desert,
	 * +0.18 over a jungle). u: the day's fraction from sunrise. 0.02..0.9: under 1, where only rain merges the cells.
	 */
	public static float coherentCover(float cov, float warmth, float u, float biome) {
		float day = 1f + (0.10f + 0.15f * warmth) * (float) Math.sin(6.2831853f * (u - 0.08f));
		return Math.max(0.02f, Math.min(cov * day + BIOME_GAIN * (biome - TEMPERATE), 0.9f));
	}

	/**
	 * (clear skies) The daily weather's humidity at midnight of night day (between day and day + 1), 0..1: how cloudy that night
	 * is, before the clear days and rain. Symmetric about 0.5 (a blend of two uniform days). For dims.AuroraNights.
	 */
	public static float nightHumidity(long day, long seed) {
		return lerp(day(day, seed)[0], day(day + 1, seed)[0], MIDNIGHT);
	}

	/**
	 * days: the world's clock in days (ticks / 24000; 0 = sunrise of day 0), rain/thunder 0..1, dt seconds since the last
	 * frame, snap: jump to the target (first frame, teleports, a dimension change).
	 */
	public void update(double days, float rain, float thunder, float dt, boolean snap, long seed) {
		long k = (long) Math.floor(days);
		float u = (float) (days - Math.floor(days));
		// the day's weather holds until evening (u 0.55 = 19:00), then turns into the next day's by sunrise
		float w = smoothstep(0.55f, 1.0f, u);
		float[] a = day(k, seed), b = day(k + 1, seed);
		float humidity = lerp(a[0], b[0], w), warmth = lerp(a[1], b[1], w), wind = lerp(a[2], b[2], w), cir = lerp(a[3], b[3], w);
		float ax = (float) Math.cos(a[4]), az = (float) Math.sin(a[4]), bx = (float) Math.cos(b[4]), bz = (float) Math.sin(b[4]);
		float dx = lerp(ax, bx, w), dz = lerp(az, bz, w), dl = (float) Math.sqrt(dx * dx + dz * dz);
		if (dl < 1e-3f) { dx = 1f; dz = 0f; dl = 1f; }
		// 1.2.7 (issue #24, graemeg): the clouds drift east to west as vanilla's always do (players steer by them); the day's
		// random direction only with -Dmcopt.shade.clouds.windDir=weather. +x here moves the sampled field toward -x (as the blocky
		// style's vanilla drift); the tops' shear and the cloud shadows follow the same vector
		if (VANILLA_DIRECTION) { dx = 1f; dz = 0f; dl = 1f; }
		// fair-weather days stay open; humid ones crowd; warm humid windy days tower
		float cov = baseCover(humidity, warmth);
		float typ = clamp01(0.15f + 0.75f * humidity * warmth + 0.35f * wind - 0.1f);
		float cirrusAmount = clamp01(cir * 1.3f - 0.25f) * (1f - 0.5f * humidity) + 0.1f;
		// (2026-11) the altocumulus: none on about one day in six, a full field on about one in six, some in between; less on humid
		// days (the cumulus crowd the sky), none in rain (the overcast hides it)
		float altoAmount = smoothstep(0.15f, 0.85f, lerp(a[5], b[5], w)) * (1f - 0.4f * humidity);
		// (2026-12) the curled cirrus and the high sheet with the previous weather: they follow its humidity and its cirrus amount
		float cumulusDensityTarget = 1f, altoDensityTarget = 1f;
		float cirrusCoverageTarget = 0.03f + 0.3f * cirrusAmount, cirrusDensityTarget = 0.1f;
		float astrCoverageTarget = 0.1f + 0.9f * humidity * humidity, astrDensityTarget = 0.3f;
		// (2026-12, daily profiles; merged from the branch) twenty graduated presets, mapped onto this mod's layers
		boolean daily = CloudConfig.dailyWeather();
		int dailyMode = daily ? CloudConfig.dailyMode() : -1;
		int dailyPreset = daily && dailyMode == 2 ? CloudConfig.dailyPreset() : -1;
		int dailyOffset = daily ? CloudConfig.dailyOffset() : 0;
		if (daily) {
			float[] weight = weights(this.weightBuf);
			float[] da = profile(profileIndex(k, seed, weight), k, seed, this.dayABuf);
			float[] db = profile(profileIndex(k + 1, seed, weight), k + 1, seed, this.dayBBuf);
			// the two cumulus-family layers become one field: their union controls coverage, the large-cumulus share the type
			float c0 = da[0], c1 = da[2], n0 = db[0], n1 = db[2];
			float ca = 1f - (1f - Math.min(c0, 1f)) * (1f - Math.min(c1, 1f));
			float cb = 1f - (1f - Math.min(n0, 1f)) * (1f - Math.min(n1, 1f));
			cov = lerp(ca * 0.62f, cb * 0.62f, w);
			float shareA = c1 / Math.max(c0 + c1, 0.001f), shareB = n1 / Math.max(n0 + n1, 0.001f);
			typ = lerp(0.18f + 0.72f * shareA, 0.18f + 0.72f * shareB, w);
			float densA = c0 + c1 > 1e-4f ? (c0 * da[1] + c1 * da[3]) / (c0 + c1) : 0.5f;
			float densB = n0 + n1 > 1e-4f ? (n0 * db[1] + n1 * db[3]) / (n0 + n1) : 0.5f;
			cumulusDensityTarget = lerp(densA, densB, w) / 0.5f;
			altoAmount = lerp(da[4] * 0.9f, db[4] * 0.9f, w);
			float aDensA = da[4] > 1e-4f ? da[5] : 0.5f;
			float aDensB = db[4] > 1e-4f ? db[5] : 0.5f;
			altoDensityTarget = lerp(aDensA, aDensB, w) / 0.5f;
			cirrusCoverageTarget = lerp(da[6], db[6], w);
			cirrusDensityTarget = lerp(da[7], db[7], w);
			astrCoverageTarget = lerp(da[8], db[8], w);
			astrDensityTarget = lerp(da[9], db[9], w);
			wind = 0.35f + 0.65f * wind;
		}
		// (coherent weather) where and when the player is: the biome (the sky follows a new one over BIOME_SECONDS) and the hour
		boolean coherent = CloudConfig.coherent();
		if (!this.started || snap || !coherent) this.biome = coherent ? this.biomeHumidity : TEMPERATE;
		else this.biome += (this.biomeHumidity - this.biome) * (1f - (float) Math.exp(-Math.max(dt, 0f) / BIOME_SECONDS));
		if (coherent) cov = coherentCover(cov, warmth, u, this.biome);
		float speed = 2.5f + 7.5f * wind * wind;
		// (1.1) the player's cloud settings (live): coverage offset on the day's (0.10..0.72 without it, so the clamp leaves the
		// default exact) and the day's type forced, both before the rain and thunder below, which still close in and tower
		float userCoverage = CloudConfig.userCoverage(), userType = CloudConfig.userType();
		cov = clamp01(cov + userCoverage);
		if (userType >= 0f) typ = clamp01(userType);
		float clearShare = CloudConfig.clearDays();
		boolean userChanged = userCoverage != this.lastUserCoverage || userType != this.lastUserType || clearShare != this.lastClearDays
			|| daily != this.lastDaily || dailyMode != this.lastDailyMode || dailyPreset != this.lastDailyPreset || dailyOffset != this.lastDailyOffset;
		this.lastUserCoverage = userCoverage;
		this.lastUserType = userType;
		this.lastClearDays = clearShare;
		this.lastDaily = daily;
		this.lastDailyMode = dailyMode;
		this.lastDailyPreset = dailyPreset;
		this.lastDailyOffset = dailyOffset;
		// (clear skies) a clear day (the player's share of days, by the day's own roll): none or a few small, flat fair-weather
		// cumulus (clearCover), no altocumulus, thinner cirrus. Skipped when Daily weather is on (Profile 0 is already the clear sky,
		// and Fixed profile must not be overridden by clearDays).
		if (!daily) {
			clearSky(days, seed, clearShare, cov, this.clearOut);
			float clear = this.clearOut[0];
			cov = this.clearOut[1];
			if (userType < 0f) typ = lerp(typ, Math.min(typ, 0.3f), clear); // (a shape the player forced stays)
			altoAmount *= 1f - clear;
			cirrusAmount *= 1f - 0.6f * clear;
			cirrusCoverageTarget *= 1f - 0.6f * clear;
			astrCoverageTarget *= 1f - clear;
		}
		// (overcast) rain: the sky closes into one continuous deck (coverage above 1), darker; thunder: towering storm clouds
		// (coherent weather) the rain announces itself (single player: its timer's last minutes) and leaves slowly (its memory
		// fades over AFTER_SECONDS): the clouds gather to a nearly closed sky before the first drop and break up from one after
		// the last, instead of the deck coming out of the day's sky, and going back into it, in a few seconds. On a clear day too
		this.after = !this.started || snap || !coherent ? rain : Math.max(rain, this.after - Math.max(dt, 0f) / AFTER_SECONDS);
		float soon = coherent ? smoothstep(0f, 1f, this.rainSoon) : 0f, gather = coherent ? Math.max(soon, smoothstep(0f, 1f, this.after)) : 0f;
		float wetLook = Math.max(rain, thunder);
		if (coherent) {
			wetLook = Math.max(wetLook, 0.62f * smoothstep(0.25f, 0.92f, this.rainSoon));
			wetLook = Math.max(wetLook, 0.68f * smoothstep(0.13f, 0.90f, this.after));
		}
		// (rainSoon drops to 0 as the first drops fall, before the rain's own level has risen: followed over 9 s up, 16 s
		// down, the look crosses that handoff without a step)
		this.wetLook = !this.started || snap ? wetLook : follow(this.wetLook, wetLook, dt, 9f, 16f);
		cov = lerp(cov, Math.max(cov, GATHER_COVER), gather);
		cirrusAmount = lerp(cirrusAmount, Math.max(cirrusAmount, 0.8f), soon); // the high veil comes first
		cov = cov + (RAIN_COVER - cov) * rain;
		typ = lerp(typ, 0.9f, thunder);
		typ = lerp(typ, Math.max(typ, 0.55f), Math.max(rain, gather));
		float stormy = Math.max(Math.max(rain * 0.75f, thunder), 0.4f * soon); // (coherent weather) the bases darken before the rain
		speed *= 1f + 0.8f * Math.max(rain, 0.5f * soon) + 0.6f * thunder; // ... and the wind picks up
		if (CloudConfig.COVERAGE >= 0f) cov = clamp01(CloudConfig.COVERAGE);
		if (CloudConfig.TYPE >= 0f) typ = clamp01(CloudConfig.TYPE);
		speed *= CloudConfig.wind(); // (1.1: live)
		cirrusAmount *= 1f - 0.7f * rain;
		altoAmount *= 1f - rain;
		// (2026-12) rain and thunder close the high sheet in, restore cumulus density on clear/thin daily profiles so storm decks
		// stay solid, and thin the curled cirrus out as before
		cumulusDensityTarget = lerp(cumulusDensityTarget, Math.max(cumulusDensityTarget, 1f), Math.max(rain, Math.max(thunder, gather)));
		cirrusCoverageTarget *= 1f - 0.7f * rain;
		astrCoverageTarget += CloudConfig.rainCoverage() * rain + CloudConfig.thunderCoverage() * thunder;
		astrDensityTarget = lerp(astrDensityTarget, Math.max(astrDensityTarget, 0.6f), Math.max(rain, thunder));
		float transition = daily ? CloudConfig.dailyTransition() : 4f;
		if (!this.started || snap) {
			this.started = true;
			this.coverage = cov;
			this.type = typ;
			this.cirrus = cirrusAmount;
			this.alto = altoAmount;
			this.cumulusDensity = cumulusDensityTarget;
			this.altoDensity = altoDensityTarget;
			this.cirrusCoverage = cirrusCoverageTarget;
			this.cirrusDensity = cirrusDensityTarget;
			this.astrCoverage = astrCoverageTarget;
			this.astrDensity = astrDensityTarget;
			this.storm = stormy;
			this.windSpeed = speed;
			this.windX = dx / dl;
			this.windZ = dz / dl;
			return;
		}
		// rain thickens the clouds over a few seconds (the game's rain level itself ramps over ~5 s; with the daily profiles,
		// over mcopt.shade.clouds.dailyTransition)
		float f = 1f - (float) Math.exp(-Math.max(dt, 0f) / transition);
		this.coverage += (cov - this.coverage) * f;
		this.type += (typ - this.type) * f;
		// (1.1: a change in the settings screen shows at once, not over the weather's ~4 s; the history blends it in in ~1 s)
		if (userChanged) {
			this.coverage = cov;
			this.type = typ;
			this.cirrus = cirrusAmount;
			this.alto = altoAmount;
			this.cumulusDensity = cumulusDensityTarget;
			this.altoDensity = altoDensityTarget;
			this.cirrusCoverage = cirrusCoverageTarget;
			this.cirrusDensity = cirrusDensityTarget;
			this.astrCoverage = astrCoverageTarget;
			this.astrDensity = astrDensityTarget;
		} else {
			this.cirrus += (cirrusAmount - this.cirrus) * f;
			this.alto += (altoAmount - this.alto) * f;
			this.cumulusDensity += (cumulusDensityTarget - this.cumulusDensity) * f;
			this.altoDensity += (altoDensityTarget - this.altoDensity) * f;
			this.cirrusCoverage += (cirrusCoverageTarget - this.cirrusCoverage) * f;
			this.cirrusDensity += (cirrusDensityTarget - this.cirrusDensity) * f;
			this.astrCoverage += (astrCoverageTarget - this.astrCoverage) * f;
			this.astrDensity += (astrDensityTarget - this.astrDensity) * f;
		}
		this.storm += (stormy - this.storm) * f;
		this.windSpeed += (speed - this.windSpeed) * f;
		float nx = this.windX + (dx / dl - this.windX) * f, nz = this.windZ + (dz / dl - this.windZ) * f;
		float nl = (float) Math.sqrt(nx * nx + nz * nz);
		if (nl > 1e-3f) {
			this.windX = nx / nl;
			this.windZ = nz / nl;
		}
	}

	/** current toward target, with a time constant of grow seconds on the way up and decay on the way down. */
	private static float follow(float current, float target, float dt, float grow, float decay) {
		return lerp(current, target, 1f - (float) Math.exp(-Math.max(dt, 0f) / (target > current ? grow : decay)));
	}

	private static long mix(long z) { // SplitMix64 finalizer (public domain)
		z = (z ^ (z >>> 30)) * 0xBF58476D1CE4E5B9L;
		z = (z ^ (z >>> 27)) * 0x94D049BB133111EBL;
		return z ^ (z >>> 31);
	}

	private static float unit(long h) {
		return (h >>> 40) / (float) (1L << 24);
	}

	static float lerp(float a, float b, float t) {
		return a + (b - a) * t;
	}

	static float clamp01(float v) {
		return Math.max(0f, Math.min(1f, v));
	}

	static float smoothstep(float e0, float e1, float x) {
		float t = clamp01((x - e0) / (e1 - e0));
		return t * t * (3f - 2f * t);
	}

	public String describe() {
		return String.format(java.util.Locale.ROOT, "coverage %.2f type %.2f cirrus %.2f (%.3f x %.2f) sheet %.2f x %.2f storm %.2f wind %.1f b/s (%.2f, %.2f)",
			this.coverage, this.type, this.cirrus, this.cirrusCoverage, this.cirrusDensity, this.astrCoverage, this.astrDensity, this.storm, this.windSpeed,
			this.windX, this.windZ);
	}
}
