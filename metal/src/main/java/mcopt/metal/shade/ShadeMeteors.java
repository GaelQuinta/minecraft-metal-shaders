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

import java.nio.ByteBuffer;

/**
 * (night sky) The shooting stars' timetable (mcopt.shade.shootingStars) and the meteor showers' (mcopt.shade.meteorShower):
 * pure maths on the game's seconds and the night's number, no game types and nothing kept from one frame to the next, so
 * the same moment gives the same sky to every player, a frozen game (/tick freeze) holds its meteors still and the rates
 * can be counted offline (tools/shade/meteors).
 * <p>
 * Every frame frame() rebuilds the meteors in flight and writes the ones the view can hold into ShadeMeteorBuf
 * (shade_m2.metal; buffer(20) of the sky's fragment stage, in ShadeBindings' ring slot): each with its path, its light and
 * the cone around its streak already worked out, so that the sky's shader pays one dot product per meteor and pixel, and
 * nothing on the frames without one.
 * <p>
 * Two channels feed it:
 * <ul>
 * <li>the slots: each second of the hourly clock (ShadeFrame.gameTimeSeconds) may start one meteor, anywhere inside it and
 * for under a second. The shooting stars come from them, and the showers of model "a" (the first ones: a share of the
 * slots, 36 a minute at the peak, so never more than two in flight);</li>
 * <li>the slices, for the showers of models "b" to "d": each 1/32 s of the clock rolls twice for a birth, at a moment of
 * its own inside the slice (no cadence), with a size class (small, medium, large) that sets how far from the radiant the
 * meteor starts, how long its path is, how long it lasts and how bright it is. Model "d", the default, adds bursts: some
 * of the 12 s cells of the clock hold 2 to 3 s of 12 to 20 births a second, rising and dying away smoothly.</li>
 * </ul>
 * A shower is a whole night, picked from the night's number: meteors that all leave one point among the stars (the
 * radiant), few at dusk, most at midnight, few again before dawn.
 * <p>
 * The buffer holds CAPACITY meteors. A meteor that would be one too many is never born (decided from the births before
 * it, so the same for every frame of its life): none is taken away in flight.
 */
public final class ShadeMeteors {
	/** At Shooting stars 100%, a slot starts one with a chance of one in this many: one every 10 s across the whole sky. */
	static final float SLOTS_PER_STAR = 10f;
	/** Model "a": a shower's chance per slot at its midnight peak, 36 meteors a minute across the whole sky. */
	static final float SHOWER_PEAK = 0.6f;
	/** Added to the slot's number for the hash of a model "a" shower's meteor (its path differs from the slot's shooting star). */
	static final int SHOWER_SLOT = 4096;
	/** The share of nights with a shower: Rare, Often. */
	static final float RARE = 1f / 12f, OFTEN = 1f / 4f;
	/** With the daily weather drawn, this share of the showers falls on clear nights, which get one at most this often. */
	static final float ON_CLEAR = 0.85f, CLEAR_MAX = 0.9f;

	/**
	 * ShadeMeteorBuf: an int4 (x the count); the meteors' cones, four to a float4 (the axes' x of all CAPACITY, then
	 * their y, their z, their cosines: CONES + axis x CONE_AXIS + 4 x the meteor's index), so that the sky tests four
	 * with one dot product; then CAPACITY meteors of four float4 each from ENTRIES on.
	 */
	public static final int CAPACITY = 64, CONES = 16, CONE_AXIS = 4 * CAPACITY, ENTRIES = CONES + 4 * CONE_AXIS, STRIDE = 64,
		SIZE = ENTRIES + CAPACITY * STRIDE;
	/** The slices' clock: SLICES a second, ROLLS births at most in each, HOUR of them before the clock wraps (ShadeFrameUpdater). */
	static final int SLICES = 32, ROLLS = 2, HOUR = 3600 * SLICES;
	/** No slice meteor lasts longer (s): the births of twice this long ago decide who is in flight and who was one too many. */
	static final float MAX_LIFE = 1.5f;
	/**
	 * Fireballs: each BALL_CELL of the clock (4 s: HOUR is a whole number of them) may start one, which lasts under
	 * BALL_LIFE seconds, breaks up on its way into at most FRAGMENTS pieces of under FRAGMENT_LIFE seconds each. BALL_ROOM
	 * entries of the buffer are theirs (two fireballs with their pieces). BALL_MARGIN: more room in a fireball's cone,
	 * for the glow around its head (rad).
	 */
	public static final int BALL_CELL = 4 * SLICES, FRAGMENTS = 4, BALL_ROOM = 2 * (1 + FRAGMENTS);
	static final float BALL_LIFE = 3f, FRAGMENT_LIFE = 0.9f, BALL_MARGIN = 0.03f;
	/** A storm night against a shower night: the steady fall, the bursts a minute, the bursts' births, the fireballs. */
	static final float STORM_FALL = 2.5f, STORM_BURSTS = 1.6f, STORM_BURST_RATE = 1.4f, STORM_BALLS = 3f;
	/** A burst cell, in slices (12 s: HOUR is a whole number of them). */
	static final int CELL = 12 * SLICES;
	/** The slots' two meteors always fit: the slices' share of the buffer (not final: tools/shade/meteors lowers it to test the rule). */
	static int sliceCapacity = CAPACITY - 2 - BALL_ROOM;
	/**
	 * A slice's meteor shows while its roll is under the night's strength (envelope), and comes in over this much of it:
	 * the strength moves a little during a meteor's life, and a hard test would switch one on or off in flight.
	 */
	static final float SOFT = 0.03f;
	/** Around a streak's cone (rad): the head's round cap and the streak's width, up to 4 px wide at 480p. */
	static final float CONE_MARGIN = 0.012f;
	/**
	 * The radiant: this many degrees from the point opposite the sun, toward the pole of its path (ShadeLook's celestial
	 * frame: the pole under the horizon). With the sun's path tilted 30 degrees, 10 is 50 degrees up at midnight, lower
	 * before and after and 5 degrees under the horizon at dusk and dawn. Until phase 1 it was 40: 20 degrees up at
	 * midnight, so that every meteor rose from one side of the sky and a player facing away saw none.
	 */
	static final float RADIANT = 10f;

	/** Size classes. */
	public static final int SMALL = 0, MEDIUM = 1, LARGE = 2;
	/** The classes' shares of the births (the rest are large). */
	static final float SHARE_SMALL = 0.68f, SHARE_MEDIUM = 0.26f;

	// The candidates of this frame (births of the last 2 x MAX_LIFE): seconds since the birth, life, hash, weight 0..1.
	private static final int CANDIDATES = (int) (2 * MAX_LIFE * SLICES + 2) * ROLLS;
	private static final float[] candAge = new float[CANDIDATES], candLife = new float[CANDIDATES], candWeight = new float[CANDIDATES];
	private static final int[] candHash = new int[CANDIDATES];
	// One meteor's path, filled by slotPath / slicePath / fireball: where it starts, the unit tangent it leaves along (both
	// in world space), its length (the tangent of the arc), light, width in pixels, tint 0 warm .. 1 blue-white, class;
	// and by colour(): the colours at its head and at its tail's end; a fireball's white core, as a share of its light,
	// and whether it is one (a glow around the head)
	private static float sx, sy, sz, tx, ty, tz, length, light, width, tint;
	private static float headR, headG, headB, tailR, tailG, tailB, core;
	private static boolean ball;
	private static int sizeClass;
	// and how much of its light the path leaves it, 0..1: a shower's meteor that would start too low starts on the other
	// side of the radiant instead, and the radiant moves with the sun: so that none changes sides in flight, a meteor
	// has no light when its start is at that height, and all of it RISE above or below (the sine of the altitude)
	private static float rise;
	static final float RISE = 0.03f;
	// The hues a meteor may burn in, head then tail's end: green to yellow-orange (the commonest in bright meteors), teal
	// to blue-violet, yellow-orange to red, violet to pink. Deep ones: the streak is a pixel wide and near the top of the
	// tone curve, where a pastel comes out white (the first set, half as deep, did: the recordings showed no colour).
	private static final float[][] HUES = {{0.12f, 1.00f, 0.30f, 1.00f, 0.55f, 0.10f}, {0.10f, 0.85f, 1.00f, 0.40f, 0.28f, 1.00f},
		{1.00f, 0.55f, 0.10f, 1.00f, 0.16f, 0.08f}, {0.60f, 0.28f, 1.00f, 1.00f, 0.22f, 0.50f}};

	// What the last frame() found, for the log and tools/shade/meteors: meteors in flight over the whole sky, the ones
	// written (in the view, above the horizon), those by class, births refused for lack of room that would be in flight now.
	public static int inFlight, inView, refused;
	public static final int[] inViewBySize = new int[3];
	/** The written meteors' birth hashes, classes, progress 0..1 and weights 0..1, in the buffer's order (inView of them). */
	public static final int[] viewId = new int[CAPACITY], viewSize = new int[CAPACITY];
	public static final float[] viewProgress = new float[CAPACITY], viewWeight = new float[CAPACITY];
	/** Fireballs in flight over the whole sky, and their pieces, on the last frame(). */
	public static int balls, pieces;
	/** The meteors in flight left out because their streak is wholly under the horizon now (the first sunk of sunkId). */
	public static int sunk;
	public static final int[] sunkId = new int[256];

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

	/**
	 * mcopt.shade.meteorShower.storm (live): whether a shower night is a storm, with a heavier fall, more and denser
	 * bursts and more fireballs. off never, rare (the default) one shower night in five, always every one.
	 */
	static boolean stormNight(long night) {
		return switch (Live.s("mcopt.shade.meteorShower.storm", "rare")) {
			case "rare" -> hash(night ^ 0x5DEECE66DL) < 0.2f;
			case "always" -> true;
			default -> false;
		};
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
	public static float envelope(float dayTime) {
		float t = Math.min(Math.max((Math.abs(dayTime - 0.5f) - 0.03f) / 0.18f, 0f), 1f);
		return 1f - t * t * (3f - 2f * t);
	}

	/** lowbias32 (C. Wellons, public domain), as shade_m2.metal's shadeHash. */
	static int mix(int h) {
		h ^= h >>> 16; h *= 0x7feb352d; h ^= h >>> 15; h *= 0x846ca68b; h ^= h >>> 16;
		return h;
	}

	/** What the last event() found: whether the meteor is a model "a" shower's (it leaves the radiant), and its weight 0..1. */
	private static boolean eventRadiant;
	private static float eventWeight;

	/**
	 * The slot's meteor: its progress, over 0 and under 1, or 0 when the slot has none in flight (eventRadiant and
	 * eventWeight say the rest). age: seconds since the slot began. rate: mcopt.shade.shootingStars 0..4. shower:
	 * tonight's strength now for model "a", 0..1 (0 without a shower or with another model). One roll decides both kinds,
	 * so a shower leaves the usual shooting stars as they were. A shower's meteor comes in over SOFT of the strength, as
	 * the slices' do.
	 */
	static float event(int slot, float age, float rate, float shower) {
		int h = mix(slot ^ 0x68e31da4);
		int roll = h >>> 16;
		float own = rate * (65536f / SLOTS_PER_STAR);
		eventRadiant = roll >= own;
		eventWeight = 1f;
		if (eventRadiant) {
			float v = (roll - own) * (1f / (65536f * SHOWER_PEAK));
			if (v >= shower) return 0f;
			eventWeight = Math.min((shower - v) * (1f / SOFT), 1f);
		}
		age -= ((h >>> 8) & 255) / 256f;
		float duration = 0.38f + (h & 255) * (0.56f / 255f);
		if (age <= 0f || age >= duration) return 0f;
		float t = age / duration;
		return t > 0f && t < 1f ? t : 0f;
	}

	/**
	 * mcopt.shade.meteorShower.model (live, not in the menu): "d", the default, the showers as chosen in phase 1 (a steady
	 * fall and bursts); "a" the first showers (one a second at most, two in flight), "b" and "c" a steady fall only.
	 */
	static char model() {
		String m = Live.s("mcopt.shade.meteorShower.model", "d");
		return m.length() == 1 && m.charAt(0) >= 'a' && m.charAt(0) <= 'c' ? m.charAt(0) : 'd';
	}

	/**
	 * The slices' births a minute across the sky at the peak, outside the bursts (mcopt.shade.meteorShower.rate, live,
	 * not in the menu; unset, the model's: b 150, c 300, d 150, which with its bursts averages about 230).
	 */
	static float background(char model) {
		return Live.f("mcopt.shade.meteorShower.rate", model == 'b' || model == 'd' ? 150f : model == 'c' ? 300f : 0f, 0f, 3600f);
	}

	/** Bursts a minute at the peak (mcopt.shade.meteorShower.bursts, live, not in the menu; unset, 2.5 for model d and none for the others). */
	static float bursts(char model) {
		return Live.f("mcopt.shade.meteorShower.bursts", model == 'd' ? 2.5f : 0f, 0f, 5f);
	}

	/**
	 * The burst's births a second in slice (0 outside one). Each CELL of the clock holds a burst with the odds that give
	 * perMinute of them, 2 to 3 s long and 12 to 20 births a second strong (times scale), starting anywhere that lets it
	 * end inside its cell: the gaps between two run from a few seconds to most of a minute. It rises over its first fifth
	 * and dies away over its last two fifths. hold: a burst's 16 a second all the time.
	 */
	static float burst(int slice, int salt, float perMinute, float scale, boolean hold) {
		if (perMinute <= 0f) return 0f;
		if (hold) return 16f * scale;
		int h = mix((slice / CELL) * 0x9E3779B1 ^ salt ^ 0x3c6ef372);
		if ((h >>> 8) * (1f / 16777216f) >= perMinute * (CELL / (60f * SLICES))) return 0f;
		int k = mix(h);
		float seconds = 2f + (k & 255) * (1f / 255f);
		float begin = ((k >>> 8) & 255) * (1f / 255f) * (CELL / (float) SLICES - seconds);
		float x = ((slice % CELL) / (float) SLICES - begin) / seconds;
		if (x <= 0f || x >= 1f) return 0f;
		return (12f + ((k >>> 16) & 255) * (8f / 255f)) * scale * smooth(0f, 0.2f, x) * (1f - smooth(0.6f, 1f, x));
	}

	private static float smooth(float a, float b, float x) {
		float t = Math.min(Math.max((x - a) / (b - a), 0f), 1f);
		return t * t * (3f - 2f * t);
	}

	/** A slice meteor's size class from its hash: SMALL, MEDIUM or LARGE. */
	static int sizeOf(int k) {
		float c = (k & 0xffff) * (1f / 65536f);
		return c < SHARE_SMALL ? SMALL : c < SHARE_SMALL + SHARE_MEDIUM ? MEDIUM : LARGE;
	}

	/** A slice meteor's life in seconds (under MAX_LIFE): its class's range, by its magnitude within the class. */
	static float lifeOf(int k) {
		float m = ((k >>> 16) & 255) * (1f / 255f);
		return switch (sizeOf(k)) {
			case SMALL -> 0.22f + 0.23f * m;
			case MEDIUM -> 0.40f + 0.40f * m;
			default -> 0.80f + 0.50f * m;
		};
	}

	/**
	 * The path of a slot's meteor into sx.. (the released look: shade_m2.metal's shadeShootingStar had these lines). A
	 * shooting star starts 14 to 70 degrees from the zenith and mostly falls, a little sideways; a shower's starts as far
	 * from the radiant r* and flies straight away from it, shorter the nearer it starts (seen more head-on). u*, v*: the
	 * two axes across the radiant.
	 */
	private static void slotPath(int slot, boolean shower, float rx, float ry, float rz, float ux, float uy, float uz, float vx, float vy, float vz) {
		int h = mix((shower ? slot + SHOWER_SLOT : slot) ^ 0xb5297a4d);
		float px = shower ? rx : 0f, py = shower ? ry : 1f, pz = shower ? rz : 0f;
		if (!shower) {
			ux = 1f; uy = 0f; uz = 0f;
			vx = 0f; vy = 0f; vz = 1f;
		}
		double a = (h & 65535) * (6.2831853 / 65536.0);
		float c = (float) Math.cos(a), s = (float) Math.sin(a);
		float y = 0.34f + ((h >>> 16) & 255) * (0.63f / 255f); // the cosine of the start's distance from the pole
		float r = (float) Math.sqrt(1f - y * y);
		float gx = ux * c + vx * s, gy = uy * c + vy * s, gz = uz * c + vz * s;
		float up = py * y + gy * r;
		rise = shower ? Math.min(Math.abs(up - 0.2f) * (1f / RISE), 1f) : 1f;
		if (up < 0.2f) { // (a shower's only) under the horizon: the other side of the radiant
			gx = -gx; gy = -gy; gz = -gz;
		}
		sx = px * y + gx * r; sy = py * y + gy * r; sz = pz * y + gz * r;
		// away from the pole (down, for a shooting star) and sideways
		float drop = shower ? 1f : 0.25f + (h >>> 25) * (0.65f / 127f);
		float lateral = (float) Math.sqrt(1f - drop * drop);
		if ((h & 0x1000000) == 0) lateral = -lateral;
		tx = (gx * y - px * r) * drop + (py * gz - pz * gy) * lateral;
		ty = (gy * y - py * r) * drop + (pz * gx - px * gz) * lateral;
		tz = (gz * y - pz * r) * drop + (px * gy - py * gx) * lateral;
		int k = mix(h);
		length = (0.17f + (k & 255) * (0.20f / 255f)) * (shower ? 0.4f + 0.6f * r : 1f);
		light = 3f + ((k >>> 8) & 255) * (4f / 255f);
		tint = (k >>> 16) * (1f / 65535f);
		width = 0.55f;
		sizeClass = MEDIUM;
	}

	/**
	 * The path of a slice's meteor into sx.., false when it would start under the horizon on both sides of the radiant
	 * (it is not drawn). k: its hash. The class sets the ranges: small ones start 8 to 45 degrees from the radiant, short,
	 * quick and faint; medium ones 20 to 70 degrees, as the released showers'; large ones 35 to 85 degrees, long, slow,
	 * bright and wider. Within a class one magnitude moves length, life and light together.
	 */
	private static boolean slicePath(int k, float rx, float ry, float rz, float ux, float uy, float uz, float vx, float vy, float vz) {
		int size = sizeOf(k);
		float m = ((k >>> 16) & 255) * (1f / 255f);
		int q = mix(k ^ 0x1b873593);
		float d = (q & 0xffff) * (1f / 65535f);
		// the cosine of the start's distance from the radiant, evenly over its range: as many meteors per patch of sky
		float y = switch (size) {
			case SMALL -> 0.9903f - 0.2832f * d; // cos 8 .. cos 45 deg
			case MEDIUM -> 0.9397f - 0.5977f * d; // cos 20 .. cos 70
			default -> 0.8192f - 0.7320f * d; // cos 35 .. cos 85
		};
		float r = (float) Math.sqrt(1f - y * y);
		double a = (q >>> 16) * (6.2831853 / 65536.0);
		float c = (float) Math.cos(a), s = (float) Math.sin(a);
		float gx = ux * c + vx * s, gy = uy * c + vy * s, gz = uz * c + vz * s;
		float up = ry * y + gy * r;
		rise = Math.abs(up - 0.1f);
		if (up < 0.1f) {
			gx = -gx; gy = -gy; gz = -gz;
			rise = Math.min(rise, ry * y + gy * r - 0.1f);
			if (rise <= 0f) return false;
		}
		rise = Math.min(rise * (1f / RISE), 1f);
		sx = rx * y + gx * r; sy = ry * y + gy * r; sz = rz * y + gz * r;
		tx = gx * y - rx * r; ty = gy * y - ry * r; tz = gz * y - rz * r;
		float reach = 0.4f + 0.6f * r;
		switch (size) {
			case SMALL -> {
				length = (0.06f + 0.08f * m) * reach;
				light = 1.2f + 1.4f * m;
				width = 0.5f;
			}
			case MEDIUM -> {
				length = (0.14f + 0.14f * m) * reach;
				light = 3f + 3.5f * m;
				width = 0.55f;
			}
			default -> {
				length = (0.28f + 0.22f * m) * reach;
				light = 7f + 7f * m;
				width = 0.7f + 0.2f * m;
			}
		}
		tint = (mix(q) >>> 16) * (1f / 65535f);
		sizeClass = size;
		return true;
	}

	/**
	 * This frame's meteors for the game: the gate the sky had (a clear night with the stars on), the sky's axes from
	 * ShadeFrame, the view's cone from its matrices. base: where ShadeMeteorBuf starts in out. stars: ShadeLook's star gain.
	 */
	static void frame(ByteBuffer out, int base, ShadeFrame f, float stars) {
		float rate = Live.f("mcopt.shade.shootingStars", 0f, 0f, 4f);
		// (dev) mcopt.shade.meteorShower.strength holds a shower night's strength (1 = the midnight peak), to count and time it
		float shower = f.meteorShower > 0f ? Live.f("mcopt.shade.meteorShower.strength", envelope(f.dayTime), 0f, 1f) : 0f;
		if (!((rate > 0f || shower > 0f) && stars > 0f && f.starBrightness > 0f && f.rain <= 0f && f.thunder <= 0f)) {
			out.putInt(base, 0);
			inFlight = inView = refused = 0;
			return;
		}
		// the view's axis (the clip w row) and the half angle of the cone around its corners
		float fx = f.viewProj.m03(), fy = f.viewProj.m13(), fz = f.viewProj.m23();
		float fl = (float) Math.sqrt(fx * fx + fy * fy + fz * fz);
		float half = 3.2f;
		if (fl > 1e-6f) {
			fx /= fl; fy /= fl; fz /= fl;
			float ax = 1f / Math.max(Math.abs(f.proj.m00()), 1e-3f), ay = 1f / Math.max(Math.abs(f.proj.m11()), 1e-3f);
			half = (float) Math.atan(Math.sqrt(ax * ax + ay * ay)) + 0.02f;
		}
		double t = Math.toRadians(ShadeSky.SUN_TILT);
		build(out, base, f.gameTimeSeconds, f.meteorNight, rate, shower, f.sunDir.x, f.sunDir.y, f.sunDir.z, 0f, (float) -Math.sin(t), (float) Math.cos(t),
			fx, fy, fz, half);
	}

	/**
	 * Rebuilds the meteors in flight at time (the hourly clock, s) and writes those a view can hold. night: the night's
	 * number (it varies the slices' pattern from one night to the next). rate: mcopt.shade.shootingStars 0..4. shower:
	 * tonight's strength now, 0..1 (0 without a shower). s*: the unit direction to the sun; p*: the pole of its path
	 * (ShadeLook's celestial frame). f*: the view's unit axis; half: the half angle (rad) of the cone holding the view
	 * (over pi: everything). Returns the count written (inView).
	 */
	public static int build(ByteBuffer out, int base, float time, long night, float rate, float shower, float sunX, float sunY, float sunZ,
			float poleX, float poleY, float poleZ, float fx, float fy, float fz, float half) {
		char model = model();
		float gain = Live.f("mcopt.shade.meteorShower.intensity", 100f, 0f, 400f) * 0.01f;
		// (live, in the menu: ShadeOptions) mcopt.shade.meteorShower.colour: how far the meteors burn in colour, per cent
		// (0: the plain warm to blue-white); .fireballs: fireballs a minute across the sky at the peak; .storm: the
		// share of shower nights that are storms (stormNight)
		float saturation = Live.f("mcopt.shade.meteorShower.colour", 100f, 0f, 100f) * 0.01f;
		boolean storm = model != 'a' && shower > 0f && stormNight(night);
		// (one cell of the clock starts one at most: 15 a minute)
		float perBall = model != 'a' && shower > 0f ? Math.min(Live.f("mcopt.shade.meteorShower.fireballs", 1f, 0f, 15f) * (storm ? STORM_BALLS : 1f), 15f) : 0f;
		ball = false;
		balls = pieces = 0;
		// the radiant r and the two axes across it: u = pole x sun (celestial[1]), v = r x u
		// (dev) mcopt.shade.meteorShower.radiant moves it: 40 is 20 degrees up at midnight, negative values lean it toward the
		// pole above the horizon (-40: 80 degrees up at midnight)
		double turn = Math.toRadians(Live.f("mcopt.shade.meteorShower.radiant", RADIANT, -90f, 90f));
		float toPole = (float) Math.sin(turn), toSun = (float) -Math.cos(turn);
		float rx = toPole * poleX + toSun * sunX, ry = toPole * poleY + toSun * sunY, rz = toPole * poleZ + toSun * sunZ;
		float ux = poleY * sunZ - poleZ * sunY, uy = poleZ * sunX - poleX * sunZ, uz = poleX * sunY - poleY * sunX;
		float vx = ry * uz - rz * uy, vy = rz * ux - rx * uz, vz = rx * uy - ry * ux;
		float cosView = (float) Math.cos(Math.min(half, Math.PI)), sinView = (float) Math.sin(Math.min(half, Math.PI));
		int n = 0, flying = 0;
		inViewBySize[0] = inViewBySize[1] = inViewBySize[2] = 0;
		sunk = 0;

		// On a shower night the ordinary shooting stars give way as the shower comes in (over SOFT of its strength): they
		// fall from the zenith every way, so across the shower's stream they read as meteors going the wrong way (half of
		// those in a view looking away from the radiant flew sideways or upward).
		// (live, not in the menu) mcopt.shade.meteorShower.strays: per cent of them kept on a shower night
		float strays = 1f - Math.min(shower * (1f / SOFT), 1f) * (1f - Live.f("mcopt.shade.meteorShower.strays", 0f, 0f, 100f) * 0.01f);

		// the slots: this second's and the one before
		int slot = (int) time;
		float age = time - slot;
		for (int i = 0; i < 2; i++) {
			int sl = i == 0 ? slot : slot == 0 ? 3599 : slot - 1;
			float e = event(sl, age + i, rate, model == 'a' ? shower : 0f);
			if (e <= 0f) continue;
			boolean radiant = eventRadiant;
			float weight = radiant ? eventWeight : eventWeight * strays;
			if (weight <= 0f) continue;
			slotPath(sl, radiant, rx, ry, rz, ux, uy, uz, vx, vy, vz);
			flying++;
			colour(0, 0f);
			n = write(out, base, n, e, weight * rise, radiant ? gain : 1f, sl ^ (radiant ? 0x40000000 : 0x20000000), fx, fy, fz, half, cosView, sinView);
		}

		// the fireballs: this cell's and the two before
		if (perBall > 0f) {
			int salt = (int) (night * 0x632BE5ABL) ^ 0x5bd1e995;
			float clock = time * SLICES, seconds = BALL_CELL / (float) SLICES;
			int cellNow = (int) clock / BALL_CELL;
			for (int back = 0; back < 3; back++) {
				int h = mix(Math.floorMod(cellNow - back, HOUR / BALL_CELL) * 0x9E3779B1 ^ salt);
				// (as a slice's birth: one of the peak's when the roll is under 1, shown while it is under the night's strength)
				float v = (h >>> 8) * (1f / 16777216f) / (perBall * (seconds / 60f));
				float weight = Math.min((shower - v) * (1f / SOFT), 1f);
				if (v >= 1f || weight <= 0f) continue;
				float a = (clock - cellNow * BALL_CELL) * (1f / SLICES) + back * seconds - (h & 255) * (1f / 256f) * seconds;
				if (a <= 0f) continue;
				int before = balls + pieces;
				n = fireball(out, base, n, mix(h ^ 0x85ebca6b), a, weight, gain, saturation, rx, ry, rz, ux, uy, uz, vx, vy, vz, fx, fy, fz, half, cosView, sinView);
				flying += balls + pieces - before;
			}
		}

		// the slices
		int denied = 0;
		float perMinute = model != 'a' && shower > 0f ? background(model) * (storm ? STORM_FALL : 1f) : 0f;
		float perBurst = model != 'a' && shower > 0f ? Math.min(bursts(model) * (storm ? STORM_BURSTS : 1f), 5f) : 0f;
		if (perMinute > 0f || perBurst > 0f) {
			int salt = (int) (night * 0x632BE5ABL);
			// (live, not in the menu) mcopt.shade.meteorShower.burstRate scales the bursts' births (100 = as written);
			// mcopt.shade.meteorShower.burstHold (dev) holds a burst all the time, to time the peak's cost
			float burstScale = Live.f("mcopt.shade.meteorShower.burstRate", 100f, 0f, 200f) * 0.01f * (storm ? STORM_BURST_RATE : 1f);
			boolean hold = Live.b("mcopt.shade.meteorShower.burstHold", false);
			float clock = time * SLICES;
			int now = (int) clock;
			int count = 0;
			for (int back = 0; back < CANDIDATES / ROLLS; back++) { // newest first: the ages rise
				int slice = Math.floorMod(now - back, HOUR);
				float births = perMinute * (1f / 60f) + burst(slice, salt, perBurst, burstScale, hold);
				if (births <= 0f) continue;
				float odds = births * (1f / (SLICES * ROLLS));
				for (int j = 0; j < ROLLS; j++) {
					int h = mix((slice * ROLLS + j) * 0x9E3779B1 ^ salt);
					// the roll over the odds: under 1 it is a birth of the peak, and it shows while the roll is under the night's
					// strength, coming in over SOFT of it. The births' rule below counts the peak's births, shown or not: who
					// was one too many must not change with the strength
					float v = (h >>> 8) * (1f / 16777216f) / odds;
					if (v >= 1f) continue;
					int k = mix(h ^ 0x85ebca6b);
					candAge[count] = (clock - now + back - ((h & 255) + 0.5f) * (1f / 256f)) * (1f / SLICES);
					candLife[count] = lifeOf(k);
					candWeight[count] = Math.min((shower - v) * (1f / SOFT), 1f);
					candHash[count++] = k;
				}
			}
			for (int i = 0; i < count; i++) {
				float a = candAge[i], life = candLife[i];
				if (a <= 0f || a >= life || candWeight[i] <= 0f) continue;
				if (count > sliceCapacity) {
					// one too many at its birth? count the births before it that were still in flight then
					int before = 0;
					for (int j = 0; j < count; j++) if (candAge[j] > a && candAge[j] - a < candLife[j]) before++;
					if (before >= sliceCapacity) {
						denied++;
						continue;
					}
				}
				if (!slicePath(candHash[i], rx, ry, rz, ux, uy, uz, vx, vy, vz)) continue;
				flying++;
				colour(candHash[i], saturation * (sizeClass == SMALL ? 0.6f : sizeClass == MEDIUM ? 0.85f : 1f));
				n = write(out, base, n, a / life, candWeight[i] * rise, gain, candHash[i], fx, fy, fz, half, cosView, sinView);
			}
		}
		out.putInt(base, n);
		// the rest of the last four: cones that no direction is inside
		for (int i = n; i < ((n + 3) & ~3); i++) out.putFloat(base + CONES + 3 * CONE_AXIS + 4 * i, 2f);
		inFlight = flying;
		inView = n;
		refused = denied;
		return n;
	}

	/**
	 * A meteor's colours into head*, tail* (core: 0), from its tint and, with saturation over 0, one of HUES picked by k:
	 * the head burns in the hue's first colour, the tail's end in its second. A hue is scaled up toward the light it
	 * would have white, or the red and violet ones come out dim. A fifth of the meteors keep the plain warm to blue-white.
	 */
	private static void colour(int k, float saturation) {
		float r = 1f + (0.81f - 1f) * tint, g = 0.94f + (0.91f - 0.94f) * tint, b = 0.85f + (1f - 0.85f) * tint;
		headR = tailR = r; headG = tailG = g; headB = tailB = b;
		core = 0f;
		if (saturation <= 0f) return;
		int c = mix(k ^ 0x27d4eb2f);
		int pick = c & 255;
		if (pick >= 204) return;
		float[] hue = HUES[pick < 77 ? 0 : pick < 115 ? 1 : pick < 166 ? 2 : 3];
		float s = Math.min(saturation * (0.7f + ((c >>> 8) & 255) * (0.3f / 255f)), 1f);
		float head = 1f / (0.35f + 0.65f * (0.2126f * hue[0] + 0.7152f * hue[1] + 0.0722f * hue[2]));
		float tail = 1f / (0.35f + 0.65f * (0.2126f * hue[3] + 0.7152f * hue[4] + 0.0722f * hue[5]));
		headR = r + (hue[0] * head - r) * s; headG = g + (hue[1] * head - g) * s; headB = b + (hue[2] * head - b) * s;
		tailR = r + (hue[3] * tail - r) * s; tailG = g + (hue[4] * tail - g) * s; tailB = b + (hue[5] * tail - b) * s;
	}

	/**
	 * Fireball k of age seconds, and the pieces it breaks into, as entries from n on; returns the next entry. A fireball
	 * starts 40 to 85 degrees from the radiant, crosses a long arc slowly (1.6 to 3 s), several times brighter and wider
	 * than a large meteor, with a glow around its head; between 55 and 75 % of its path it flares and breaks: it goes on
	 * at half its light, and 2 to 4 pieces leave the break a few degrees to either side, slower, each for under a second.
	 */
	private static int fireball(ByteBuffer out, int base, int n, int k, float age, float weight, float gain, float saturation, float rx, float ry, float rz,
			float ux, float uy, float uz, float vx, float vy, float vz, float fx, float fy, float fz, float half, float cosView, float sinView) {
		float m = ((k >>> 16) & 255) * (1f / 255f);
		float life = 1.6f + 1.4f * m;
		int q = mix(k ^ 0x1b873593);
		float brk = 0.55f + ((q >>> 8) & 255) * (0.20f / 255f);
		if (age >= Math.max(life, brk * life + FRAGMENT_LIFE)) return n;
		float d = (q >>> 16) * (1f / 65535f);
		float y = 0.7660f - 0.6789f * d; // cos 40 .. cos 85 deg from the radiant
		float r = (float) Math.sqrt(1f - y * y);
		double a = (k & 0xffff) * (6.2831853 / 65536.0);
		float c = (float) Math.cos(a), s = (float) Math.sin(a);
		float gx = ux * c + vx * s, gy = uy * c + vy * s, gz = uz * c + vz * s;
		float up = ry * y + gy * r;
		rise = Math.abs(up - 0.25f);
		if (up < 0.25f) {
			gx = -gx; gy = -gy; gz = -gz;
			rise = Math.min(rise, ry * y + gy * r - 0.25f);
			if (rise <= 0f) return n;
		}
		weight *= Math.min(rise * (1f / RISE), 1f);
		float px = rx * y + gx * r, py = ry * y + gy * r, pz = rz * y + gz * r;
		float qx = gx * y - rx * r, qy = gy * y - ry * r, qz = gz * y - rz * r;
		float reach = (0.45f + 0.30f * m) * (0.4f + 0.6f * r), power = 22f + 26f * m;
		tint = (mix(q) >>> 16) * (1f / 65535f);
		colour(k, saturation);
		// (as in photographs of fireballs: the head burns in the hue's second, hotter colour and leaves the first behind it)
		float endR = tailR, endG = tailG, endB = tailB;
		tailR = headR; tailG = headG; tailB = headB;
		headR = endR; headG = endG; headB = endB;
		// (a fireball is wide enough for a white core down its middle to show, as a flame's; a meteor's pixel is not)
		core = 0.5f * Math.min(saturation, 1f);
		if (age < life) {
			sx = px; sy = py; sz = pz;
			tx = qx; ty = qy; tz = qz;
			length = reach;
			light = power;
			// (twice as wide at first: the tail read as too thick. It narrows toward its end too: shade_m2.metal shadeMeteor)
			width = 0.65f + 0.3f * m;
			sizeClass = LARGE;
			ball = true;
			float t = age / life, x = (t - brk) * (1f / 0.035f);
			// the flare at the break, then half the light
			float flare = (1f - 0.45f * smooth(brk, brk + 0.08f, t)) * (1f + 1.3f * (float) Math.exp(-x * x));
			balls++;
			n = write(out, base, n, t, weight, gain * flare, k ^ 0x10000000, fx, fy, fz, half, cosView, sinView);
			ball = false;
		}
		float since = age - brk * life;
		if (since <= 0f) return n;
		// the break: the head there, the direction of flight there, and the path's normal to lean the pieces to either side
		float advance = brk * reach, inv = 1f / (float) Math.sqrt(1f + advance * advance);
		float hx = (px + advance * qx) * inv, hy = (py + advance * qy) * inv, hz = (pz + advance * qz) * inv;
		float wx = (qx - advance * px) * inv, wy = (qy - advance * py) * inv, wz = (qz - advance * pz) * inv;
		float nx = py * qz - pz * qy, ny = pz * qx - px * qz, nz = px * qy - py * qx;
		double left = Math.atan(reach) - Math.atan(advance);
		int count = 2 + (q & 255) % (FRAGMENTS - 1);
		for (int j = 0; j < count; j++) {
			int h = mix(k + (j + 1) * 0x9E3779B1);
			float e = (h & 255) * (1f / 255f);
			float last = 0.45f + (FRAGMENT_LIFE - 0.45f) * e;
			if (since >= last) continue;
			double lean = (0.035 + ((h >>> 8) & 255) * (0.07 / 255.0)) * ((j & 1) == 0 ? 1 : -1);
			float cl = (float) Math.cos(lean), sl = (float) Math.sin(lean);
			sx = hx; sy = hy; sz = hz;
			tx = wx * cl + nx * sl; ty = wy * cl + ny * sl; tz = wz * cl + nz * sl;
			length = (float) Math.tan(left * (0.50 + ((h >>> 16) & 255) * (0.45 / 255.0)));
			light = power * (0.12f + 0.20f * e);
			width = 0.6f + 0.2f * e;
			sizeClass = MEDIUM;
			// in the colour of the fireball's head
			headR = tailR = endR; headG = tailG = endG; headB = tailB = endB;
			core = 0f;
			pieces++;
			n = write(out, base, n, since / last, weight, gain, h | 0x10000000, fx, fy, fz, half, cosView, sinView);
		}
		return n;
	}

	/**
	 * Writes the meteor in sx.. at progress t 0..1, weight 0..1 of its light, as entry n of the buffer, unless its streak is
	 * outside the view or under the horizon; returns the next entry. The streak now: the head has gone t x length along
	 * the tangent, the tail runs back over up to 40 % of the path. The entry (shade_m2.metal ShadeMeteor): the normal of
	 * the path's plane and the width in pixels (negative for a fireball: a glow around the head); the unit vector pointing
	 * back from the head and the tail's length; the light at the head and its fade now; the light at the tail's end and
	 * the white core's; and, among the cones, the one around the streak (axis, cosine).
	 */
	private static int write(ByteBuffer out, int base, int n, float t, float weight, float gain, int id, float fx, float fy, float fz, float half, float cosView,
			float sinView) {
		if (n >= CAPACITY) return n; // (the births' rule keeps the count under it; a guard, not a policy)
		float fade = smooth(0f, 0.12f, t) * (1f - smooth(0.68f, 1f, t));
		float l = light * weight * gain;
		if (l * fade <= 0f) return n;
		float advance = t * length, inv = 1f / (float) Math.sqrt(1f + advance * advance);
		float bx = (advance * sx - tx) * inv, by = (advance * sy - ty) * inv, bz = (advance * sz - tz) * inv;
		float tail = length * Math.min(t, 0.40f);
		// the head, and the cone from it to the tail's end: around the middle of that arc (back is measured as a sine)
		float hx = (sx + advance * tx) * inv, hy = (sy + advance * ty) * inv, hz = (sz + advance * tz) * inv;
		float arc = 0.5f * (float) Math.asin(Math.min(tail, 1f));
		float ca = (float) Math.cos(arc), sa = (float) Math.sin(arc);
		float ax = ca * hx + sa * bx, ay = ca * hy + sa * by, az = ca * hz + sa * bz;
		float cone = arc + CONE_MARGIN + (ball ? BALL_MARGIN : 0f);
		float cosCone = (float) Math.cos(cone), sinCone = (float) Math.sin(cone);
		if (ay < -sinCone) { // under the horizon, where the sky draws none (shadeMeteors' fade ends at it)
			if (sunk < sunkId.length) sunkId[sunk++] = id;
			return n;
		}
		if (half + cone < Math.PI && ax * fx + ay * fy + az * fz < cosView * cosCone - sinView * sinCone) return n; // outside the view
		int o = base + ENTRIES + n * STRIDE, c = base + CONES + 4 * n;
		out.putFloat(o, sy * tz - sz * ty).putFloat(o + 4, sz * tx - sx * tz).putFloat(o + 8, sx * ty - sy * tx).putFloat(o + 12, ball ? -width : width);
		out.putFloat(o + 16, bx).putFloat(o + 20, by).putFloat(o + 24, bz).putFloat(o + 28, tail);
		out.putFloat(o + 32, l * headR).putFloat(o + 36, l * headG).putFloat(o + 40, l * headB).putFloat(o + 44, fade);
		out.putFloat(o + 48, l * tailR).putFloat(o + 52, l * tailG).putFloat(o + 56, l * tailB).putFloat(o + 60, l * core);
		out.putFloat(c, ax).putFloat(c + CONE_AXIS, ay).putFloat(c + 2 * CONE_AXIS, az).putFloat(c + 3 * CONE_AXIS, cosCone);
		viewId[n] = id;
		viewSize[n] = sizeClass;
		viewProgress[n] = t;
		viewWeight[n] = weight;
		inViewBySize[sizeClass]++;
		return n + 1;
	}
}
