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
package mcopt.metal.shade.light;

import java.util.Arrays;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * (PR #108) The Glowing ores bounce volume's bookkeeping (mcopt.shade.oreGlow): the box of blocks it holds around the camera,
 * and what of it a frame floods again. The flood is colorlight.metal's shade_cl_ore, ColorLights reads the blocks, mcdynlight.m
 * runs the frame's update. No game classes here: tools/shade/orevolume runs this class against the real kernel.
 *
 * <p>The volume has a cell a block and is stored by world position modulo its size, so a block keeps its texel while the box
 * moves; the box's origin follows the camera in steps. A frame floods only what changed: the slabs that came into the box, and
 * around the blocks that changed in a way this light can tell (an ore, a block that stops light or dims it by 2 or more; not
 * a torch, a crop, water, which dims by 1, or a section the game only lit again). A light ends a fixed number of blocks from
 * its ore (its range), so nothing further than that from a change can differ: each region reaches that far, and the flood has
 * one fixed point, so the volume ends up as a flood of the whole box would leave it, in the cells the shading reads (those
 * within a light's range of the box's faces can differ: colorlight.metal shadeOreLightAt fades out before them). The whole
 * box is flooded only when the volume holds nothing valid: Glowing ores just turned on, no ore in the box before, another
 * level, a jump of half the box, more changes waiting than PENDING.
 *
 * <p>Its numbers (size, steps of the origin, how far a light carries) are colorlight.metal's SHADE_CL_ORE_* defines, read by
 * init: the shader is their one place. Render thread only, like ColorLights.
 */
public final class OreVolume {
	/** Changes a frame floods at most (the rest wait their turn), and regions with them: a slab an axis first. */
	private static final int MAX_CHANGES = 8, MAX_REGIONS = 3 + MAX_CHANGES;
	/** Changed sections that can wait; with more, the whole box is flooded instead. */
	private static final int PENDING = 64;
	/** A frame's update, in ints: the box's origin, the volume's size, the flood's steps, 0; then a region's origin and size each. */
	public static final int HEADER_INTS = 8, REGION_INTS = 6, UPDATE_INTS = HEADER_INTS + REGION_INTS * MAX_REGIONS;

	private static int sizeX, sizeY, sizeZ, snapXZ, snapY, range, oreFirst, oreLast;
	/** The box the volume holds (when valid). */
	private static int boxX, boxY, boxZ;
	private static boolean valid, overflow;
	/** Per waiting change its section's key and the blocks to flood (x0, y0, z0, x1, y1, z1: the changed blocks and the reach). */
	private static final long[] pendingKey = new long[PENDING];
	private static final int[] pending = new int[6 * PENDING];
	private static int pendingCount;
	/** Since the last stats(): the box's sections read again, those that changed nothing for the flood; regions flooded, whole boxes, cells. */
	private static int statReads, statSame, statRegions, statWhole;
	private static long statCells;

	private OreVolume() {
	}

	/**
	 * Reads the volume's numbers from colorlight.metal's text, for a fine window of fx x fy x fz sections around the camera's
	 * (ColorLights: the block ids the flood reads); throws when they are missing, don't fit together or the box can leave the window.
	 */
	public static void init(String msl, int fx, int fy, int fz) {
		sizeX = define(msl, "SHADE_CL_ORE_SX");
		sizeY = define(msl, "SHADE_CL_ORE_SY");
		sizeZ = define(msl, "SHADE_CL_ORE_SZ");
		snapXZ = define(msl, "SHADE_CL_ORE_SNAP_XZ");
		snapY = define(msl, "SHADE_CL_ORE_SNAP_Y");
		range = define(msl, "SHADE_CL_ORE_RANGE");
		oreFirst = define(msl, "SHADE_CL_ORE_ID");
		oreLast = define(msl, "SHADE_CL_ORE_LIT_REDSTONE");
		double decay = number(msl, "SHADE_CL_ORE_DECAY"), cut = number(msl, "SHADE_CL_ORE_CUT");
		if (Integer.bitCount(snapXZ) != 1 || Integer.bitCount(snapY) != 1 || sizeX % snapXZ != 0 || sizeZ % snapXZ != 0 || sizeY % snapY != 0)
			throw new IllegalArgumentException("colorlight.metal: SHADE_CL_ORE_SNAP_* must be powers of two that divide the volume's size");
		// a light must end where SHADE_CL_ORE_RANGE says: the regions' reach and the flood's steps are counted from it
		if (range < 1 || Math.pow(decay, range) < cut || Math.pow(decay, range + 1) >= cut)
			throw new IllegalArgumentException("colorlight.metal: SHADE_CL_ORE_RANGE isn't how far SHADE_CL_ORE_DECAY and _CUT carry a light");
		// the volume's alpha holds (blocks left + 1) * 16 + the ore's kind, in 8 bits (shade_cl_ore)
		if (range > 14 || oreLast < oreFirst || oreLast - oreFirst > 15)
			throw new IllegalArgumentException("colorlight.metal: SHADE_CL_ORE_RANGE or the ore ids don't fit the volume's alpha");
		if (sizeX / 2 - snapXZ - range < 1 || sizeZ / 2 - snapXZ - range < 1 || sizeY / 2 - snapY - range < 1)
			throw new IllegalArgumentException("colorlight.metal: the ore volume is too small for its steps and range");
		// the window starts fx / 2 sections under the camera's: at least fx * 8 blocks under its block, fx * 8 - 16 over it
		if (!fits(sizeX, snapXZ, fx) || !fits(sizeY, snapY, fy) || !fits(sizeZ, snapXZ, fz))
			throw new IllegalArgumentException("colorlight.metal: the ore volume (" + sizeX + " x " + sizeY + " x " + sizeZ
				+ ") can leave the fine window (" + fx + " x " + fy + " x " + fz + " sections)");
		invalidate();
	}

	private static boolean fits(int size, int snap, int sections) {
		return size / 2 + snap - 1 <= sections * 8 && size / 2 - 1 <= sections * 8 - 16;
	}

	private static int define(String msl, String name) {
		return (int) number(msl, name);
	}

	private static double number(String msl, String name) {
		Matcher m = Pattern.compile("^#define\\s+" + name + "\\s+([0-9.]+)", Pattern.MULTILINE).matcher(msl);
		if (!m.find()) throw new IllegalArgumentException("colorlight.metal: no #define " + name);
		return Double.parseDouble(m.group(1));
	}

	public static int sizeX() {
		return sizeX;
	}

	public static int sizeY() {
		return sizeY;
	}

	public static int sizeZ() {
		return sizeZ;
	}

	/** Blocks past a change that a region covers: as far as a light carries (tools/shade/orevolume fails with one less). */
	public static int reach() {
		return range;
	}

	/**
	 * The flood's steps after the seed: a step writes one colour of the 3D checkerboard, so a light's path of `range` blocks
	 * takes `range` steps when its first block has the first step's colour, one more otherwise.
	 */
	public static int steps() {
		return range + 1;
	}

	/** The origin of the box around the camera's block, an axis at a time: the block stays within a step of the box's middle. */
	public static int originX(int bx) {
		return (bx - sizeX / 2) & -snapXZ;
	}

	public static int originY(int by) {
		return (by - sizeY / 2) & -snapY;
	}

	public static int originZ(int bz) {
		return (bz - sizeZ / 2) & -snapXZ;
	}

	/** Nothing in the volume counts any more: the next update floods the whole box. */
	public static void invalidate() {
		valid = overflow = false;
		pendingCount = 0;
	}

	/** Changed sections waiting for a later frame's update. */
	public static int pending() {
		return overflow ? PENDING + 1 : pendingCount;
	}

	/** Whether the volume holds blocks of section sx, sy, sz (so a change of its blocks matters to it). */
	public static boolean holds(int sx, int sy, int sz) {
		return valid && (sx << 4) + 15 >= boxX && sx << 4 < boxX + sizeX && (sy << 4) + 15 >= boxY && sy << 4 < boxY + sizeY
			&& (sz << 4) + 15 >= boxZ && sz << 4 < boxZ + sizeZ;
	}

	/**
	 * What the flood makes of a block id (colorlight.metal shade_cl_ore): an ore's own colour, a block that stops light (15) or
	 * divides it (2-14); anything else is open to it, a light too, and so is a block that dims by 1 (water, leaves: a division
	 * by one).
	 */
	private static int kind(byte id) {
		int v = id & 255;
		return v >= 2 && v <= 15 || v >= oreFirst && v <= oreLast ? v : 0;
	}

	/**
	 * Section sx, sy, sz's block ids went from `was` to `now` (4096 each, in the order y, z, x): the blocks between the changes
	 * that matter to the flood, and the reach around them, wait for the next updates. Nothing when none matters.
	 */
	public static void changed(byte[] was, byte[] now, int sx, int sy, int sz) {
		if (overflow || !holds(sx, sy, sz)) return;
		statReads++;
		int i = Arrays.mismatch(was, now);
		if (i < 0) {
			statSame++;
			return;
		}
		int x0 = 16, y0 = 16, z0 = 16, x1 = -1, y1 = -1, z1 = -1;
		for (; i < 4096; i++) {
			if (was[i] == now[i] || kind(was[i]) == kind(now[i])) continue;
			int x = i & 15, z = (i >> 4) & 15, y = i >> 8;
			x0 = Math.min(x0, x);
			x1 = Math.max(x1, x);
			y0 = Math.min(y0, y);
			y1 = Math.max(y1, y);
			z0 = Math.min(z0, z);
			z1 = Math.max(z1, z);
		}
		if (x1 < 0) {
			statSame++;
			return;
		}
		int r = reach();
		x0 += (sx << 4) - r;
		y0 += (sy << 4) - r;
		z0 += (sz << 4) - r;
		x1 += (sx << 4) + 1 + r;
		y1 += (sy << 4) + 1 + r;
		z1 += (sz << 4) + 1 + r;
		long key = ((long) sx & 0x3FFFFFL) << 42 | ((long) sz & 0x3FFFFFL) << 20 | ((long) sy & 0xFFFFFL);
		for (int k = 0; k < pendingCount; k++) {
			if (pendingKey[k] != key) continue;
			int p = 6 * k; // the section already waits: one region for both changes
			pending[p] = Math.min(pending[p], x0);
			pending[p + 1] = Math.min(pending[p + 1], y0);
			pending[p + 2] = Math.min(pending[p + 2], z0);
			pending[p + 3] = Math.max(pending[p + 3], x1);
			pending[p + 4] = Math.max(pending[p + 4], y1);
			pending[p + 5] = Math.max(pending[p + 5], z1);
			return;
		}
		if (pendingCount == PENDING) {
			overflow = true;
			return;
		}
		int p = 6 * pendingCount;
		pendingKey[pendingCount++] = key;
		pending[p] = x0;
		pending[p + 1] = y0;
		pending[p + 2] = z0;
		pending[p + 3] = x1;
		pending[p + 4] = y1;
		pending[p + 5] = z1;
	}

	/**
	 * This frame's update for the camera in block bx, by, bz, into out (UPDATE_INTS): the header and the regions to flood, in
	 * the order to flood them. Returns the regions' count (0: the volume is as it should be).
	 */
	public static int update(int[] out, int bx, int by, int bz) {
		int ox = originX(bx), oy = originY(by), oz = originZ(bz);
		out[0] = ox;
		out[1] = oy;
		out[2] = oz;
		out[3] = sizeX;
		out[4] = sizeY;
		out[5] = sizeZ;
		out[6] = steps();
		out[7] = 0;
		int n = 0, r = reach();
		// (long: a first box far from the origin of the world must not wrap around into a small step)
		long dx = (long) ox - boxX, dy = (long) oy - boxY, dz = (long) oz - boxZ;
		if (!valid || overflow || Math.abs(dx) >= sizeX / 2 || Math.abs(dy) >= sizeY / 2 || Math.abs(dz) >= sizeZ / 2) {
			n = region(out, n, ox, oy, oz, ox, oy, oz, ox + sizeX, oy + sizeY, oz + sizeZ);
			statWhole++;
			pendingCount = 0;
			overflow = false;
			valid = true;
		} else {
			// the slab that came in on each axis, and the blocks of the old box its ores reach
			if (dx > 0) n = region(out, n, ox, oy, oz, boxX + sizeX - r, oy, oz, ox + sizeX, oy + sizeY, oz + sizeZ);
			else if (dx < 0) n = region(out, n, ox, oy, oz, ox, oy, oz, boxX + r, oy + sizeY, oz + sizeZ);
			if (dy > 0) n = region(out, n, ox, oy, oz, ox, boxY + sizeY - r, oz, ox + sizeX, oy + sizeY, oz + sizeZ);
			else if (dy < 0) n = region(out, n, ox, oy, oz, ox, oy, oz, ox + sizeX, boxY + r, oz + sizeZ);
			if (dz > 0) n = region(out, n, ox, oy, oz, ox, oy, boxZ + sizeZ - r, ox + sizeX, oy + sizeY, oz + sizeZ);
			else if (dz < 0) n = region(out, n, ox, oy, oz, ox, oy, oz, ox + sizeX, oy + sizeY, boxZ + r);
			int take = Math.min(pendingCount, MAX_CHANGES);
			for (int k = 0; k < take; k++) {
				int p = 6 * k;
				n = region(out, n, ox, oy, oz, pending[p], pending[p + 1], pending[p + 2], pending[p + 3], pending[p + 4], pending[p + 5]);
			}
			pendingCount -= take;
			System.arraycopy(pendingKey, take, pendingKey, 0, pendingCount);
			System.arraycopy(pending, 6 * take, pending, 0, 6 * pendingCount);
		}
		boxX = ox;
		boxY = oy;
		boxZ = oz;
		return n;
	}

	/** Appends the blocks x0..x1, y0..y1, z0..z1 (ends excluded) inside the box at ox, oy, oz; returns the new count. */
	private static int region(int[] out, int n, int ox, int oy, int oz, int x0, int y0, int z0, int x1, int y1, int z1) {
		x0 = Math.max(x0, ox);
		y0 = Math.max(y0, oy);
		z0 = Math.max(z0, oz);
		x1 = Math.min(x1, ox + sizeX);
		y1 = Math.min(y1, oy + sizeY);
		z1 = Math.min(z1, oz + sizeZ);
		if (x1 <= x0 || y1 <= y0 || z1 <= z0) return n;
		int p = HEADER_INTS + REGION_INTS * n;
		out[p] = x0;
		out[p + 1] = y0;
		out[p + 2] = z0;
		out[p + 3] = x1 - x0;
		out[p + 4] = y1 - y0;
		out[p + 5] = z1 - z0;
		statRegions++;
		statCells += (long) (x1 - x0) * (y1 - y0) * (z1 - z0);
		return n + 1;
	}

	/** For ColorLights' log line: what the volume did since the last call. */
	public static String stats() {
		String s = statRegions + " regions flooded (" + statWhole + " whole boxes, " + statCells + " cells), " + statReads
			+ " sections of the box read again, " + statSame + " of them with nothing changed for it";
		statReads = statSame = statRegions = statWhole = 0;
		statCells = 0;
		return s;
	}
}
