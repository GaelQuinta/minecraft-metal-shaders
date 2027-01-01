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

import mcopt.metal.shade.clouds.CloudWeather;

/**
 * (night sky) The shooting stars' timetable (mcopt.shade.shootingStars) and the meteor showers' (mcopt.shade.meteorShower):
 * pure maths on the game's seconds and the night's number, no game types and no state, so the rates can be counted offline.
 * <p>
 * Each second of the hourly clock (ShadeFrame.gameTimeSeconds) is a slot that may start one meteor, anywhere inside it and
 * for under a second, so only the current slot and the one before can be in flight together: two lanes (ShadeLook.lookEm.zw)
 * carry them to shade_m2.metal's shadeShootingStar, which draws the path from the slot's number alone.
 * <p>
 * A shower is a whole night, picked from the night's number: on top of the usual shooting stars, meteors that all leave one
 * point among the stars (the radiant), few at dusk, most at midnight, few again before dawn. They share the slots, so a
 * shower adds no lane and no work beyond the two meteors a frame already allows.
 */
public final class ShadeMeteors {
	/** At Shooting stars 100%, a slot starts one with a chance of one in this many: one every 10 s across the whole sky. */
	static final float SLOTS_PER_STAR = 10f;
	/** A shower's chance per slot at its midnight peak: 36 meteors a minute across the whole sky. */
	static final float SHOWER_PEAK = 0.6f;
	/** Added to the slot of a shower's meteor in its lane (shadeShootingStar: slots from 4096 leave the radiant). */
	static final int SHOWER_SLOT = 4096;
	/** The share of nights with a shower: Rare, Often. */
	static final float RARE = 1f / 12f, OFTEN = 1f / 4f;
	/** With the daily weather drawn, this share of the showers falls on clear nights, which get one at most this often. */
	static final float ON_CLEAR = 0.85f, CLEAR_MAX = 0.9f;

	private ShadeMeteors() {
	}

	/** mcopt.shade.meteorShower (live): the share of nights with a shower. off (the default) 0, rare, often, always 1. */
	public static float nights() {
		return switch (Live.s("mcopt.shade.meteorShower", "off")) {
			case "rare" -> RARE;
			case "often" -> OFTEN;
			case "always" -> 1f;
			default -> 0f;
		};
	}

	/**
	 * Whether night day has a shower (a night belongs to the day it starts in, as the aurora's: ShadeDims). odds: nights().
	 * share: the player's clear days when the clouds drawn follow the daily weather (ShadeClouds.followsWeather), else 0: then
	 * every night has the same odds. With it, ON_CLEAR of the showers fall on clear nights (a shower behind a closed sky is
	 * lost), as often overall. seed: the weather's (CloudConfig.SEED).
	 */
	public static boolean showerNight(long day, float odds, float share, long seed) {
		if (odds <= 0f) return false;
		if (odds >= 1f) return true;
		float roll = hash(day);
		if (share <= 0f || share >= 1f) return roll < odds;
		// (never below the plain odds: with most days clear, the rest of the showers would pile onto the few cloudy nights; as
		// dims.AuroraNights.tonight)
		float clearOdds = Math.min(CLEAR_MAX, Math.max(odds, odds * ON_CLEAR / share));
		if (CloudWeather.clearDay(day, seed, share)) return roll < clearOdds;
		return roll < Math.max(0f, (odds - share * clearOdds) / (1f - share));
	}

	/** The night's roll, 0..1 (its own constants: a shower night is no likelier to be an aurora night). */
	static float hash(long day) {
		long x = day * 0xD6E8FEB86659FD93L + 0x2545F4914F6CDD1DL;
		x ^= x >>> 32;
		x *= 0xD6E8FEB86659FD93L;
		x ^= x >>> 29;
		return (x >>> 40) / (float) (1L << 24);
	}

	/**
	 * A shower's strength through its night, 0..1. dayTime as ShadeFrame's: 0 noon, 0.25 sunset, 0.5 midnight, 0.75 sunrise.
	 * Nothing until the stars are out (0.29), the peak around midnight (0.47 to 0.53), nothing from 0.71 on.
	 */
	static float envelope(float dayTime) {
		float t = Math.min(Math.max((Math.abs(dayTime - 0.5f) - 0.03f) / 0.18f, 0f), 1f);
		return 1f - t * t * (3f - 2f * t);
	}

	/**
	 * The lane of the meteor slot may have started: slot + its progress 0..1, plus SHOWER_SLOT when it is the shower's, or 0
	 * while none is in flight. age: seconds since the slot began. rate: mcopt.shade.shootingStars 0..4. shower: tonight's
	 * strength now, 0..1 (0 without a shower). One roll decides both kinds, so a shower leaves the usual shooting stars as
	 * they were.
	 */
	static float event(int slot, float age, float rate, float shower) {
		int h = slot ^ 0x68e31da4;
		h ^= h >>> 16; h *= 0x7feb352d; h ^= h >>> 15; h *= 0x846ca68b; h ^= h >>> 16; // shadeHash (lowbias32)
		int roll = h >>> 16;
		float own = rate * (65536f / SLOTS_PER_STAR);
		boolean radiant = roll >= own;
		if (radiant && roll >= own + shower * (65536f * SHOWER_PEAK)) return 0f;
		age -= ((h >>> 8) & 255) / 256f;
		float duration = 0.38f + (h & 255) * (0.56f / 255f);
		if (age <= 0f || age >= duration) return 0f;
		int base = radiant ? slot + SHOWER_SLOT : slot;
		float packed = base + age / duration;
		return packed > base && packed < base + 1 ? packed : 0f; // reject endpoints rounded to a whole second
	}
}
