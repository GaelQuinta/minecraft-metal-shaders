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
package mcopt.metal.shade.dims;

import mcopt.metal.shade.clouds.CloudWeather;

/**
 * (clear skies) Which nights have an aurora (ShadeDims): pure maths on the night's number (a night belongs to the day it starts
 * in) and the daily weather (CloudWeather), no game types, so its odds can be checked offline.
 * <p>
 * The weather comes first and the aurora follows it: the clouds never react to the aurora. With the player's clear days
 * (CloudConfig.clearDays, the night of a clear day is clear too):
 * <ul>
 * <li>away from cold biomes, an aurora on about one night in three as before, ON_CLEAR of them on clear nights when there are
 * enough of those, but on at most CLEAR_MAX of the clear nights (so some stay starry, with no aurora: a clear night isn't a
 * promise of one); the rest on cloudy nights, likelier the drier the night (in the gaps of scattered clouds, seldom behind a
 * closed sky);</li>
 * <li>cold biomes: every clear night, and half the cloudy ones on average (again likelier the drier the night).</li>
 * </ul>
 * At the default 35% clear days, away from cold biomes: 70% of the auroras in a clear sky, 30% of the clear nights without one,
 * 3% of the auroras behind a closed sky (coverage 0.55 and up; 7% with every cloudy night alike); cold biomes: an aurora on 68%
 * of the nights, 52% of them in a clear sky, 5% behind a closed one.
 */
final class AuroraNights {
	/** The share of nights with an aurora away from cold biomes (as before the clear skies). */
	static final float NIGHTS = 0.35f;
	/** The share of those auroras that fall on clear nights, when there are enough clear nights (0.35 x 0.7 / 0.75: from 33% clear days). */
	static final float ON_CLEAR = 0.7f;
	/** The most auroras the clear nights get away from cold biomes: a quarter of them stay starry however few the clear days. */
	static final float CLEAR_MAX = 0.75f;
	/** Cold biomes: every clear night, and this share of the cloudy ones on average (Gael's "frecuentes": most nights still). */
	static final float COLD_CLOUDY = 0.5f;
	/** Bits of tonight: an aurora away from cold biomes (ShadeDims' "chance" night), one in cold biomes. */
	static final int MILD = 1, COLD = 2;

	private AuroraNights() {
	}

	/**
	 * Tonight's auroras (MILD | COLD bits) for night day. share: the player's clear days when the clouds drawn follow the daily
	 * weather (ShadeClouds.followsWeather), else 0, which keeps the rules from before the clear skies (cold biomes every night,
	 * one night in three elsewhere). seed: the weather's (CloudConfig.SEED). Both kinds share one roll, so an aurora away from
	 * cold biomes is one in cold biomes too (walking into the snow keeps it).
	 */
	static int tonight(long day, float share, long seed) {
		float roll = hash(day);
		if (share <= 0f) return (roll < NIGHTS ? MILD : 0) | COLD;
		// a clear night's odds: ON_CLEAR of the auroras on the share of clear nights, never under the usual odds nor over CLEAR_MAX
		float clearOdds = Math.min(CLEAR_MAX, Math.max(NIGHTS, NIGHTS * ON_CLEAR / share));
		if (CloudWeather.clearDay(day, seed, share)) return (roll < clearOdds ? MILD : 0) | COLD;
		// a cloudy night: what's left of the auroras over the cloudy nights, by the night's dryness: 2 (1 - humidity) averages 1
		// (the midnight humidity is symmetric about 0.5), so the average stays and the driest nights get twice their share
		float cloudyOdds = Math.max(0f, (NIGHTS - share * clearOdds) / (1f - share)); // (share < 1 here: at 1 every night is clear)
		float dry = 2f * (1f - CloudWeather.nightHumidity(day, seed));
		return (roll < cloudyOdds * dry ? MILD : 0) | (roll < COLD_CLOUDY * dry ? COLD : 0);
	}

	/** The night's roll, 0..1 (the hash of the aurora's nights before the clear skies, kept). */
	static float hash(long day) {
		long x = day * 0x9E3779B97F4A7C15L + 0x632BE59BD9B4E019L;
		x ^= x >>> 31;
		x *= 0xBF58476D1CE4E5B9L;
		x ^= x >>> 29;
		return (x >>> 40) / (float) (1L << 24);
	}
}
