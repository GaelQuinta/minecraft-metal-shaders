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

import java.nio.ByteBuffer;

/**
 * (blood moon, mcopt.shade.bloodMoon; issue #174) An occasional night when the full moon turns red: its disc, the glow
 * around it, the moonlight and with it everything the moonlight reaches (the ground, the clouds, the water's glint, the
 * night sky's own scattering). Pure maths on the night's number, the moon's phase and the time of day, no game types, so
 * the offline checks that pack a ShadeFrame can load it.
 * <p>
 * There is one value, the strength (0 none .. 1 the moon fully turned), and everything follows it: ShadeSky is given the
 * moonlight's colour and amount (its moonTint, moonLight, moonGlowKeep), the shaders get the strength and the tone in two bytes of
 * ShadeFrame.ambientAway.w (packFrame; shade_common.metal shadeBloodMoon), where 0 is every other night: with the key off
 * nothing is written and the picture is the one from before.
 * <p>
 * The lunar orbit's eclipses (mcopt.shade.lunar, LunarOrbit) turn the moonlight red the same way, in a copper tone: this
 * class is the one place a red moon's tint comes from, whichever of the two makes it (update's eclipse). Two things stay the
 * blood moon's own (turned): its disc (shadeBloodDisc; on the orbit the Earth's shadow crosses the disc pixel by pixel) and
 * the light it keeps (the orbit has its own share, ShadeFrame.moonLit).
 * <p>
 * Which nights: only a full moon turns (the eclipse a blood moon is happens at the full moon), and among the full moons
 * the share the player chose, by a hash of the night's number as the aurora's nights (a night belongs to the day it starts
 * in). Through the night it follows the time of day: the moon rises as on any night, turns red as the night falls and is
 * back before the sunrise, which is also when the game's phase moves on.
 */
public final class ShadeBloodMoon {
	public static final String KEY = "mcopt.shade.bloodMoon";
	/** The share of full moons that turn, for the menu's "rare" and "often" ("always": every full moon). */
	static final float RARE = 0.25f, OFTEN = 0.5f;
	/**
	 * The moonlight's colour over the sun's on a blood moon, at the two ends of the tone (ShadeSky.MOON_TINT on other
	 * nights); shade_common.metal shadeMoonTint has the same numbers.
	 */
	static final float[] COPPER = {1.45f, 0.70f, 0.40f}, CRIMSON = {1.50f, 0.22f, 0.18f};
	/** Where between the two the blood moon's colour sits (mcopt.shade.bloodMoon.tone: 0 copper .. 1 crimson). */
	static final float TONE = 0.8f;
	/** The tone of a lunar eclipse's moonlight on the lunar orbit: the copper the Earth's shadow has on the disc (shadeMoonDisc). */
	static final float ECLIPSE_TONE = 0.32f;
	/** How much of its light the moon keeps when it has turned (mcopt.shade.bloodMoon.light). */
	static final float LIGHT = 0.8f;
	/**
	 * How much of the glow around the moon a blood moon keeps: the haze's (shade_common.metal shadeMoonGlow has the same
	 * number) and the halo's. The eclipsed moon is a dim disc on a dark sky: with the full glow the sky around it was
	 * brighter than the disc.
	 */
	static final float GLOW = 0.25f;
	/** The disc over its usual size on a blood moon's night, from moonrise on (mcopt.shade.bloodMoon.size). */
	static final float SIZE = 1.3f;

	/** This frame's strength and tone as the bytes the shaders get, so both sides work with the same numbers. */
	private static int strengthByte, toneByte;
	private static float light = 1f, size = 1f, glow = 1f, turned;
	/** The night that is a blood moon's, while it lasts (update). */
	private static long bloodNight = Long.MIN_VALUE;

	private ShadeBloodMoon() {
	}

	/** mcopt.shade.bloodMoon (live): the share of full moons that turn. off (the default) 0, rare, often, always 1. */
	public static float odds() {
		return switch (Live.s(KEY, "off")) {
			case "rare" -> RARE;
			case "often" -> OFTEN;
			case "always" -> 1f;
			default -> 0f;
		};
	}

	/** Whether the full moon of night (the day it starts in) turns, with these odds. */
	public static boolean tonight(long night, float odds) {
		return odds > 0f && (odds >= 1f || hash(night) < odds);
	}

	/** The night's roll, 0..1 (its own hash: a blood moon says nothing about the night's aurora or its weather). */
	static float hash(long night) {
		long x = night * 0xA24BAED4963EE407L + 0x9FB21C651E98DF25L;
		x ^= x >>> 32;
		x *= 0xD6E8FEB86659FD93L;
		x ^= x >>> 29;
		return (x >>> 40) / (float) (1L << 24);
	}

	/**
	 * How far the moon has turned through its night, 0..1. dayTime as ShadeFrame's: 0 noon, 0.25 sunset, 0.5 midnight,
	 * 0.75 sunrise. The turn takes 0.07 of the sun's round, about 75 seconds (its angle is not linear in ticks), and starts
	 * once the sun's light has left the ground.
	 */
	public static float envelope(float dayTime) {
		return ShadeSky.smoothstep(0.27f, 0.34f, dayTime) * (1f - ShadeSky.smoothstep(0.66f, 0.73f, dayTime));
	}

	/**
	 * Once a frame, before the atmosphere (ShadeFrameUpdater). night: the night's number; phaseTonight: the game's phase is
	 * this night's (the phase moves on at sunrise, the night's number at noon: from sunrise to noon the phase is already the
	 * next night's); fullMoon: this night's moon is full (LunarOrbit.fullMoonTonight: the game's own phase, whatever "Moon phases"
	 * draws, or the real orbit's); dayTime as envelope's; eclipse: the share of the disc in the Earth's umbra (ShadeFrame.moonRed).
	 * mcopt.shade.bloodMoon.strength (dev, live): holds the strength whatever the night, to look at it and time it.
	 */
	public static void update(long night, boolean phaseTonight, boolean fullMoon, float dayTime, float eclipse) {
		float odds = odds();
		float held = Live.f(KEY + ".strength", -1f, -1f, 1f);
		// The night is a blood moon's from its noon to the next: decided while the phase is its own, and after the sunrise
		// kept for as long as it still holds (the same night, the same setting), so the disc keeps its size until it has set.
		if (phaseTonight) bloodNight = fullMoon && tonight(night, odds) ? night : Long.MIN_VALUE;
		else if (night != bloodNight || !tonight(night, odds)) bloodNight = Long.MIN_VALUE;
		boolean turns = night == bloodNight;
		float s = held >= 0f ? held : turns ? envelope(dayTime) : 0f;
		size = held > 0f || (held < 0f && turns) ? Live.f(KEY + ".size", SIZE, 1f, 2f) : 1f;
		turned = s;
		// the two reds as one: the stronger's strength, the tones weighed by each one's share
		float e = Math.max(0f, Math.min(1f, eclipse)), tone = Live.f(KEY + ".tone", TONE, 0f, 1f);
		if (e > 0f) tone = (tone * s + ECLIPSE_TONE * e) / (s + e);
		set(Math.max(s, e), tone, 1f + (Live.f(KEY + ".light", LIGHT, 0.1f, 2f) - 1f) * s);
	}

	/** No blood moon (no overworld sky this frame). */
	public static void clear() {
		size = 1f;
		turned = 0f;
		set(0f, 0f, 1f);
	}

	/** strength, tone: the tint's; l: the moonlight's amount over a plain night's. */
	private static void set(float strength, float tone, float l) {
		int sb = Math.round(Math.max(0f, Math.min(1f, strength)) * 255f), tb = sb == 0 ? 0 : Math.round(tone * 255f);
		if (sb == 0) l = 1f;
		if (sb == strengthByte && tb == toneByte && l == light) return;
		strengthByte = sb;
		toneByte = tb;
		light = l;
		glow = 1f + (GLOW - 1f) * (sb / 255f);
		float s = sb / 255f, t = tb / 255f;
		for (int k = 0; k < 3; k++) {
			float blood = COPPER[k] + (CRIMSON[k] - COPPER[k]) * t;
			ShadeSky.moonTint[k] = ShadeSky.MOON_TINT[k] + (blood - ShadeSky.MOON_TINT[k]) * s;
		}
		ShadeSky.moonLight = l;
		ShadeSky.moonGlowKeep = glow;
		ShadeSky.moonStamp++;
	}

	/** How red the moonlight is, 0..1, whatever turned it. */
	public static float strength() {
		return strengthByte / 255f;
	}

	/** How far a blood moon has turned, 0 none .. 1 (without a lunar eclipse's red): its disc's (ShadeLook celestial[2].w). */
	public static float turned() {
		return turned;
	}

	/** The moon's disc over its usual size, the whole of a blood moon's night. */
	static float size() {
		return size;
	}

	/** How much of the glow around the moon is left: the halo's (ShadeLook); the haze's goes to ShadeSky.moonGlowKeep. */
	static float glow() {
		return glow;
	}

	/**
	 * The second and third bytes of ShadeFrame.ambientAway.w (the first is the glow squid's, ShadeSelfLit.packFrame, called
	 * before): the strength and the tone. A whole number below 2^24 with them, exact in a float.
	 */
	static void packFrame(ByteBuffer b) {
		if (strengthByte == 0) return; // (the lane stays as it was)
		int at = ShadeFrame.AMBIENT_AWAY + 12;
		b.putFloat(at, b.getFloat(at) + 256f * strengthByte + 65536f * toneByte);
	}
}
