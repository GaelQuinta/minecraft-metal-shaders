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
	 * (clear skies) Whether day (the world's day number: 0 = from the sunrise of day 0) is a clear one, for the player's share of
	 * clear days (CloudConfig.clearDays): its own roll among the day values, so a day keeps its answer. Its night is clear too
	 * (it turns over the next morning, CLEAR_FROM..CLEAR_TO), and the aurora is likelier on it (dims.AuroraNights).
	 */
	public static boolean clearDay(long day, long seed, float share) {
		return day(day, seed)[6] < share;
	}

	/** (clear skies) A clear day's coverage: spotless at the low end, a few small cumulus at the high one (clearCover). */
	static final float CLEAR_COVER_MIN = 0.02f, CLEAR_COVER_MAX = 0.12f;
	/**
	 * (clear skies) The clear sky's turnover around a sunrise (06:00), in days: from 05:00 (the aurora fades from about 05:10 to
	 * 05:45, still in the night's sky: the clouds are only about a tenth of the way by then) to 09:00, so the new day's clouds
	 * build, or the night's burn off, through the morning.
	 */
	static final double CLEAR_FROM = -1.0 / 24.0, CLEAR_TO = 3.0 / 24.0;
	/** (clear skies) The day values' blend at midnight (update's w at u 0.75, 00:00): the night's humidity (nightHumidity). */
	static final float MIDNIGHT = smoothstep(0.55f, 1.0f, 0.75f);

	/**
	 * (clear skies) A clear day's cap on the daily weather's coverage, by its roll: from spotless (CLEAR_COVER_MIN) to a few small
	 * cumulus (CLEAR_COVER_MAX), so clear days differ too. The roll is uniform over the clear days and the days just inside the
	 * share are the cloudiest, so raising the share brings new clear days in at that end. NaN on a day that isn't clear.
	 */
	static float clearCover(long day, long seed, float share) {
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
		// (coherent weather) where and when the player is: the biome (the sky follows a new one over BIOME_SECONDS) and the hour
		boolean coherent = CloudConfig.coherent();
		if (!this.started || snap || !coherent) this.biome = coherent ? this.biomeHumidity : TEMPERATE;
		else this.biome += (this.biomeHumidity - this.biome) * (1f - (float) Math.exp(-Math.max(dt, 0f) / BIOME_SECONDS));
		if (coherent) cov = coherentCover(cov, warmth, u, this.biome);
		float typ = clamp01(0.15f + 0.75f * humidity * warmth + 0.35f * wind - 0.1f);
		float cirrusAmount = clamp01(cir * 1.3f - 0.25f) * (1f - 0.5f * humidity) + 0.1f;
		// (2026-11) the altocumulus: none on about one day in six, a full field on about one in six, some in between; less on humid
		// days (the cumulus crowd the sky), none in rain (the overcast hides it)
		float altoAmount = smoothstep(0.15f, 0.85f, lerp(a[5], b[5], w)) * (1f - 0.4f * humidity);
		float speed = 2.5f + 7.5f * wind * wind;
		// (1.1) the player's cloud settings (live): coverage offset on the day's (0.10..0.72 without it, so the clamp leaves the
		// default exact) and the day's type forced, both before the rain and thunder below, which still close in and tower
		float userCoverage = CloudConfig.userCoverage(), userType = CloudConfig.userType();
		cov = clamp01(cov + userCoverage);
		if (userType >= 0f) typ = clamp01(userType);
		float clearShare = CloudConfig.clearDays();
		boolean userChanged = userCoverage != this.lastUserCoverage || userType != this.lastUserType || clearShare != this.lastClearDays;
		this.lastUserCoverage = userCoverage;
		this.lastUserType = userType;
		this.lastClearDays = clearShare;
		// (clear skies) a clear day (the player's share of days, by the day's own roll): none or a few small, flat fair-weather
		// cumulus (clearCover), no altocumulus, thinner cirrus. Unlike the other day values it holds through its night (the
		// aurora's likelier on it, dims.AuroraNights) and turns over the next morning, 05:00 to 09:00
		clearSky(days, seed, clearShare, cov, this.clearOut);
		float clear = this.clearOut[0];
		cov = this.clearOut[1];
		if (userType < 0f) typ = lerp(typ, Math.min(typ, 0.3f), clear); // (a shape the player forced stays)
		altoAmount *= 1f - clear;
		cirrusAmount *= 1f - 0.6f * clear;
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
		if (!this.started || snap) {
			this.started = true;
			this.coverage = cov;
			this.type = typ;
			this.cirrus = cirrusAmount;
			this.alto = altoAmount;
			this.storm = stormy;
			this.windSpeed = speed;
			this.windX = dx / dl;
			this.windZ = dz / dl;
			return;
		}
		// rain thickens the clouds over a few seconds (the game's rain level itself ramps over ~5 s)
		float f = 1f - (float) Math.exp(-Math.max(dt, 0f) / 4f);
		this.coverage += (cov - this.coverage) * f;
		this.type += (typ - this.type) * f;
		// (1.1: a change in the settings screen shows at once, not over the weather's ~4 s; the history blends it in in ~1 s)
		if (userChanged) {
			this.coverage = cov;
			this.type = typ;
		}
		this.cirrus += (cirrusAmount - this.cirrus) * f;
		this.alto += (altoAmount - this.alto) * f;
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
		return String.format(java.util.Locale.ROOT, "coverage %.2f type %.2f cirrus %.2f storm %.2f wind %.1f b/s (%.2f, %.2f)", this.coverage, this.type,
			this.cirrus, this.storm, this.windSpeed, this.windX, this.windZ);
	}
}
