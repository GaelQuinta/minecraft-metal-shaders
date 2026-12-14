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
package mcopt.metal.shade.weather;

import mcopt.metal.shade.Live;

/**
 * (rainbow) The rainbow after rain: how much of it shows this frame and where it stands (ShadeLook.user6; the sky draws it
 * over its clouds, shadeRainbow in shade_m2.metal). A bow needs drops in the air and the sun on them. The shower's memory fills
 * while it rains where rain falls (a few seconds of rain make a faint bow at most) and empties over LINGER_SECONDS after the
 * last drop; the bow shows while that memory lasts, once the rain's cloud deck has opened (the sky's coverage back under
 * CLOSED_COVER, CloudWeather; at once where these clouds don't draw), with the sun up and low enough for a bow above the
 * horizon. Not while it rains (the deck hides the sun), at night, under water or in lava, or outside the overworld. It keeps
 * the place it formed at: a real bow stands opposite the sun, but a Minecraft day lasts twenty minutes, its sun moves 0.3
 * degrees a second, and a bow that followed it rose or sank by 18 degrees a minute. Cosmetic and per client. Pure maths, no
 * game types.
 */
public final class Rainbow {
	/** The shower fills over this many seconds of rain and lingers in the air this long after the last drop. */
	static final float FILL_SECONDS = 40f, LINGER_SECONDS = 300f;
	/** The sky's coverage (CloudWeather) up to which the sun is out, and from which the clouds hide it. */
	static final float OPEN_COVER = 0.7f, CLOSED_COVER = 0.98f;
	/**
	 * The sine of the sun's elevation over which the bow fades out toward a high sun, 46 to 54 degrees: the primary bow's top (42
	 * degrees from the point opposite the sun) sets at 42 and the secondary's (54) at 54, so in between only a low arc is left.
	 */
	static final float HIGH_SUN_FROM = 0.719f, HIGH_SUN_TO = 0.809f;
	/**
	 * The highest sun a bow's place is taken for, as its height up its own path (the sine of 27 degrees along it: 23 degrees over
	 * the horizon on the default tilted path). A bow that forms under a higher sun stands as if under this one, its top 19
	 * degrees up, not as the low arc that is all a high sun leaves of it.
	 */
	static final float PLACE_SUN = 0.45f;
	/** The shower's memory and the bow's strength this frame, 0..1. */
	private static float shower, strength;
	/**
	 * The sun the bow stands opposite of, set when it forms and kept while it shows: x along the world's x and y up the sun's
	 * path (ShadeSky.celestial before its tilt; x * x + y * y = 1). lastSunX: the sun as of the last frame, to tell a jump of
	 * the clock (sleeping, /time set) from the day's course: more than SUN_JUMP in a frame (about a degree; the day moves it
	 * 0.3 degrees a second) and the bow forms anew, opposite the new sun.
	 */
	private static float placeX, placeY, lastSunX = Float.NaN;
	private static boolean placed;
	/** The first drop in the global rain level marks a clearing, even where the local biome is dry. */
	private static float lastRain;
	private static long clearingHour = Long.MIN_VALUE;
	/** Independent chance and brightness bits, held while the bow shows even across a jump of the sun. */
	private static long placementDraw;
	static final float SUN_JUMP = 0.02f;

	private Rainbow() {}

	/**
	 * One frame. dt: seconds since the last; rain: the rain that falls around the camera, 0..1 (none in deserts; snow is not
	 * rain); coverage: the sky's (CloudWeather; above 1 = the rain's deck), NaN where these clouds don't draw; sunY: the sine of
	 * the sun's elevation, sunX: its direction along the world's x (ShadeFrame.sunDir); open: the camera is in the overworld's
	 * open air (not under water, in lava or in powder snow); snap: forget the shower (world load, dimension change, a long pause).
	 * dayTicks: the world's clock including whole days. worldRain: the server's rain level before biome and camera effects.
	 */
	public static void step(float dt, float rain, float coverage, float sunX, float sunY, boolean open, boolean snap,
			long dayTicks, float worldRain) {
		// The ramp starts before the local shower clears. Keep its first falling tick through the whole dry spell.
		if (snap || worldRain > lastRain) clearingHour = Long.MIN_VALUE;
		else if (worldRain < lastRain && clearingHour == Long.MIN_VALUE) clearingHour = Math.floorDiv(dayTicks, 1000L);
		lastRain = worldRain;

		rain = Math.min(Math.max(rain, 0f), 1f);
		float s = Math.max(dt, 0f);
		if (snap) shower = 0f;
		else if (rain > shower) shower = Math.min(rain, shower + s / FILL_SECONDS);
		else shower = Math.max(rain, shower - s / LINGER_SECONDS);
		float sun = smoothstep(0.02f, 0.12f, sunY) * (1f - smoothstep(HIGH_SUN_FROM, HIGH_SUN_TO, sunY));
		float clouds = Float.isNaN(coverage) ? 1f : 1f - smoothstep(OPEN_COVER, CLOSED_COVER, coverage);
		float v = open ? smoothstep(0f, 0.5f, shower) * (1f - rain) * clouds * sun : 0f;
		strength = v < 0.004f ? 0f : v; // (exactly none below what can be seen: the sky skips the bow's code)
		boolean jumped = Math.abs(sunX - lastSunX) > SUN_JUMP;
		lastSunX = sunX;
		if (strength <= 0f) placed = false;
		else if (!placed || jumped) {
			// Without an observed clearing (late join or an early local break), use the current world hour.
			if (!placed) placementDraw = draw(clearingHour == Long.MIN_VALUE ? Math.floorDiv(dayTicks, 1000L) : clearingHour);
			placeY = Math.min(height(sunX), PLACE_SUN);
			placeX = Math.copySign((float) Math.sqrt(1f - placeY * placeY), sunX);
			placed = true;
		}
	}

	/** The bow's strength this frame, 0..1, from the weather alone. */
	public static float strength() {
		return strength;
	}

	private static float primary() {
		float forced = Live.f("mcopt.shade.rainbow", -1f, -1f, 1f);
		return forced >= 0f ? forced : strength;
	}

	/**
	 * The bow as the look packs it (ShadeLook.user6.x): its strength times the player's amount (mcopt.shade.user.rainbow, live,
	 * 1; 0 = no rainbows). mcopt.shade.rainbow (live, -1 = from the weather): this strength whatever the weather, while the sun
	 * shines (look development and shots).
	 */
	public static float amount() {
		return primary() * Live.f("mcopt.shade.user.rainbow", 1f, 0f, 2f);
	}

	/** One SplitMix64 draw. The shot override can reproduce it without a generator or any frame state. */
	private static long draw(long seed) {
		long z = seed + 0x9e3779b97f4a7c15L;
		z = (z ^ (z >>> 30)) * 0xbf58476d1ce4e5b9L;
		z = (z ^ (z >>> 27)) * 0x94d049bb133111ebL;
		return z ^ (z >>> 31);
	}

	private static long seedOverride() {
		String raw = Live.s("mcopt.shade.rainbow.seed", "");
		if (raw.isEmpty()) return -1L;
		try {
			return Long.parseLong(raw.trim());
		} catch (NumberFormatException e) {
			return -1L;
		}
	}

	/** Fraction of the usual secondary. Its contrast falls faster than the primary as the shower fades. */
	public static float secondary() {
		float chance = Live.f("mcopt.shade.rainbow.secondChance", 1f, 0f, 1f);
		if (chance == 1f) return 1f; // original double bow, even in a faint shower
		long seed = seedOverride();
		long bits = seed >= 0L ? draw(seed) : placed ? placementDraw : draw(0);
		if ((bits >>> 40) * 0x1p-24f >= chance) return 0f;
		float v = primary();
		return (0.5f + (bits & 0xffffff) * 0x1p-25f) * v * v;
	}

	/**
	 * Where the bow stands, as the look packs it (ShadeLook.user6.yz): the sun it formed under (see step), or this frame's
	 * (sunX: its direction along the world's x) while no bow of the weather's shows, for a forced one (mcopt.shade.rainbow), and
	 * with mcopt.shade.rainbowFollow (live, default false; true = the bow follows the sun as a real one does).
	 */
	public static float placeX(float sunX) {
		return held() ? placeX : sunX;
	}

	public static float placeY(float sunX) {
		return held() ? placeY : height(sunX);
	}

	private static boolean held() {
		return placed && Live.f("mcopt.shade.rainbow", -1f, -1f, 1f) < 0f && !Live.b("mcopt.shade.rainbowFollow", false);
	}

	/** The sun's height up its path by day, from its direction along the world's x. */
	private static float height(float sunX) {
		return (float) Math.sqrt(Math.max(0f, 1f - sunX * sunX));
	}

	private static float smoothstep(float a, float b, float x) {
		float t = Math.max(0f, Math.min(1f, (x - a) / (b - a)));
		return t * t * (3f - 2f * t);
	}
}
