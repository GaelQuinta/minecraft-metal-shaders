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
package mcopt.metal.own;

import java.util.concurrent.ConcurrentHashMap;
import net.minecraft.core.BlockPos;
import net.minecraft.tags.BlockTags;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;

/**
 * Natural terrain (the Realistic style's phase 3b; -Dmcopt.own.mesh.smooth, live: a change remeshes every section): the
 * ground's cubes drawn as slopes. Rendering only: the world, its collision and its block targeting stay cubes, so feet may
 * float or sink up to 3/4 of a block on a slope.
 *
 * <p>Every block corner of the section gets one vertical offset from the 8 cells around it: with n of them natural ground
 * (full cubes of dirt, sand, stone, gravel, snow, terracotta, ores...) the offset is (n / 8 - 1/2) x 2 blocks. Flat ground
 * keeps its height (4 of 8), the outer edge of a step goes down by 1/2 and the foot of the step's riser up by 1/2, so the two
 * meet and the step becomes a ramp; an outer corner goes down 3/4, a single block on flat ground becomes a mound; a wall
 * keeps its face and gets round at its top and its foot. A corner touching anything else that stands in the world (logs,
 * leaves, planks, glass, slabs, fences: whatever has a collision shape and is not ground) keeps its place, so trunks and
 * buildings stay seated and keep their shapes. One offset per corner, read by every quad that touches it (across sections
 * too: the region's border cells take part), so the ground stays closed.
 *
 * <p>The quads of a ground block are deformed by the trilinear blend of its cell's 8 corner offsets (exact at its corners;
 * the pack's extra geometry follows). Things without collision standing on ground (grass, flowers, torches, snow layers)
 * move with the ground under them: shifted by its offset at their position. Water and the translucent layer stay as they
 * are. Called from OwnMesher's block loop on the compile threads (one instance per thread).
 */
final class OwnSmooth {
	static final String KEY = "mcopt.own.mesh.smooth";
	/** Cell classes. DECOR counts as open for the offsets and follows the ground under it. */
	private static final byte OPEN = 0, NATURAL = 1, BLOCK = 2, DECOR = 3;
	private static final ConcurrentHashMap<BlockState, Byte> CLASSES = new ConcurrentHashMap<>();
	private static final ThreadLocal<OwnSmooth> LOCAL = ThreadLocal.withInitial(OwnSmooth::new);
	/**
	 * Horizontal smoothing passes over the corner offsets (mcopt.own.mesh.smooth.passes, 0..2; default 2): each moves a surface
	 * corner halfway to the mean of its surface neighbours at the same height, which takes the sawtooth out of steps that run
	 * diagonally to the grid. The field is computed P corners past the section on each side (from cells P + 1 past it) so a
	 * corner on a section's border comes out the same from both sections.
	 */
	private static final int PMAX = 2;
	/** Cells -1-PMAX..16+PMAX on each axis. */
	private static final int CN = 18 + 2 * PMAX, KN = 17 + 2 * PMAX;
	private final byte[] cls = new byte[CN * CN * CN];
	/** Offsets of the corners -PMAX..16+PMAX on each axis, and whether each is a surface corner (ground and open cells). */
	private final float[] off = new float[KN * KN * KN], tmp = new float[KN * KN * KN];
	private final boolean[] surf = new boolean[KN * KN * KN];
	private int mode, bx, by, bz;

	private OwnSmooth() {
	}

	/** Whether natural terrain is on (read at each compile; ShadeFrameUpdater remeshes when it changes). */
	static boolean on() {
		return Boolean.parseBoolean(System.getProperty(KEY, "false").trim());
	}

	/** The strength: 1 = the offsets above (mcopt.own.mesh.smooth.amount, 0..1). */
	private static float amount() {
		try {
			return Math.max(0f, Math.min(1f, Float.parseFloat(System.getProperty(KEY + ".amount", "1").trim())));
		} catch (NumberFormatException e) {
			return 1f;
		}
	}

	private static byte classify(BlockState s) {
		if (s.isAir() || s.liquid()) return OPEN;
		// (26.3: #dirt no longer holds the grass blocks; #substrate_overworld = #dirt, #mud, #moss_blocks, #grass_blocks)
		if (s.isSolidRender() && (s.is(BlockTags.SUBSTRATE_OVERWORLD) || s.is(BlockTags.SAND) || s.is(BlockTags.BASE_STONE_OVERWORLD)
			|| s.is(BlockTags.BASE_STONE_NETHER) || s.is(BlockTags.TERRACOTTA) || s.is(BlockTags.SNOW) || s.is(BlockTags.ORES)
			|| s.is(Blocks.GRAVEL) || s.is(Blocks.CLAY) || s.is(Blocks.SANDSTONE)
			|| s.is(Blocks.RED_SANDSTONE) || s.is(Blocks.PACKED_ICE) || s.is(Blocks.CALCITE) || s.is(Blocks.DRIPSTONE_BLOCK))) return NATURAL;
		if (s.is(Blocks.SNOW)) return DECOR; // snow layers lie on the ground: they follow it
		if (s.getCollisionShape(EmptyBlockGetter.INSTANCE, BlockPos.ZERO).isEmpty()) return DECOR;
		return BLOCK;
	}

	private static byte classOf(BlockState s) {
		Byte c = CLASSES.get(s);
		if (c == null) {
			c = classify(s);
			CLASSES.put(s, c);
		}
		return c;
	}

	/** This thread's instance, filled for the section at min (cells and corner offsets), or null when off. */
	static OwnSmooth begin(BlockGetter level, BlockPos min) {
		if (!on()) return null;
		OwnSmooth s = LOCAL.get();
		s.fill(level, min, amount());
		return s;
	}

	private static int passes() {
		try {
			return Math.max(0, Math.min(PMAX, Integer.parseInt(System.getProperty(KEY + ".passes", "2").trim())));
		} catch (NumberFormatException e) {
			return PMAX;
		}
	}

	private static int ci(int x, int y, int z) { // cell (section-relative) -> index
		return ((y + 1 + PMAX) * CN + (z + 1 + PMAX)) * CN + (x + 1 + PMAX);
	}

	private static int ki(int x, int y, int z) { // corner (section-relative) -> index
		return ((y + PMAX) * KN + (z + PMAX)) * KN + (x + PMAX);
	}

	private void fill(BlockGetter level, BlockPos min, float amount) {
		BlockPos.MutableBlockPos p = new BlockPos.MutableBlockPos();
		int x0 = min.getX(), y0 = min.getY(), z0 = min.getZ();
		int lo = -1 - PMAX, hi = 16 + PMAX;
		for (int y = lo; y <= hi; y++)
			for (int z = lo; z <= hi; z++)
				for (int x = lo; x <= hi; x++)
					this.cls[ci(x, y, z)] = classOf(level.getBlockState(p.set(x0 + x, y0 + y, z0 + z)));
		for (int cy = -PMAX; cy <= 16 + PMAX; cy++)
			for (int cz = -PMAX; cz <= 16 + PMAX; cz++)
				for (int cx = -PMAX; cx <= 16 + PMAX; cx++) {
					int natural = 0;
					boolean blocked = false;
					// the 8 cells around corner (cx, cy, cz): cells cx-1..cx, cy-1..cy, cz-1..cz
					for (int dy = -1; dy <= 0 && !blocked; dy++)
						for (int dz = -1; dz <= 0 && !blocked; dz++)
							for (int dx = -1; dx <= 0; dx++) {
								byte c = this.cls[ci(cx + dx, cy + dy, cz + dz)];
								if (c == BLOCK) {
									blocked = true;
									break;
								}
								if (c == NATURAL) natural++;
							}
					int k = ki(cx, cy, cz);
					boolean surface = !blocked && natural > 0 && natural < 8;
					this.surf[k] = surface;
					this.off[k] = surface ? (natural / 8f - 0.5f) * 2f * amount : 0f;
				}
		// smoothing passes: each valid on a range one corner narrower (the last one: -PMAX + passes .. 16 + PMAX - passes)
		int passes = passes();
		for (int pass = 1; pass <= passes; pass++) {
			System.arraycopy(this.off, 0, this.tmp, 0, this.off.length);
			int a = -PMAX + pass, b = 16 + PMAX - pass;
			for (int cy = -PMAX; cy <= 16 + PMAX; cy++)
				for (int cz = a; cz <= b; cz++)
					for (int cx = a; cx <= b; cx++) {
						int k = ki(cx, cy, cz);
						float o = this.tmp[k];
						if (!this.surf[k] || o == 0f) continue;
						// only among moved corners of the same sign: a diagonal step's edge alternates -3/4 (outer corners) and
						// -1/4 (inner ones) and evens out to -1/2; flat corners (0) stay out, or a ramp's edge would rise and its
						// foot sink back into a half step (in-game run smooth3)
						float sum = 0f;
						int n = 0;
						int k1 = ki(cx - 1, cy, cz), k2 = ki(cx + 1, cy, cz), k3 = ki(cx, cy, cz - 1), k4 = ki(cx, cy, cz + 1);
						if (this.surf[k1] && this.tmp[k1] * o > 0f) { sum += this.tmp[k1]; n++; }
						if (this.surf[k2] && this.tmp[k2] * o > 0f) { sum += this.tmp[k2]; n++; }
						if (this.surf[k3] && this.tmp[k3] * o > 0f) { sum += this.tmp[k3]; n++; }
						if (this.surf[k4] && this.tmp[k4] * o > 0f) { sum += this.tmp[k4]; n++; }
						if (n > 0) this.off[k] = 0.5f * o + 0.5f * sum / n;
					}
		}
	}

	/** The block about to be meshed (section-relative): how its quads are moved. */
	void block(int x, int y, int z) {
		this.bx = x;
		this.by = y;
		this.bz = z;
		byte c = this.cls[ci(x, y, z)];
		this.mode = c == NATURAL ? 1 : c == DECOR && this.cls[ci(x, y - 1, z)] == NATURAL ? 2 : 0;
	}

	/** After the section's blocks: nothing more is moved. */
	void end() {
		this.mode = 0;
	}

	private float corner(int cx, int cy, int cz) {
		return this.off[ki(cx, cy, cz)];
	}

	/** The offset at (fx, fz) of the top face of the cell's layer y: bilinear over its 4 corners. */
	private float bilinear(int y, float fx, float fz) {
		float a = this.corner(this.bx, y, this.bz), b = this.corner(this.bx + 1, y, this.bz);
		float c = this.corner(this.bx, y, this.bz + 1), d = this.corner(this.bx + 1, y, this.bz + 1);
		return (a + (b - a) * fx) * (1f - fz) + (c + (d - c) * fx) * fz;
	}

	/** Moves the quad's 4 vertices (section-relative positions x, y, z at p[3v..3v+2]) for the current block. */
	void apply(float[] p) {
		if (this.mode == 0) return;
		for (int v = 0; v < 4; v++) {
			float fx = Math.max(0f, Math.min(1f, p[v * 3] - this.bx)), fz = Math.max(0f, Math.min(1f, p[v * 3 + 2] - this.bz));
			if (this.mode == 1) {
				float fy = Math.max(0f, Math.min(1f, p[v * 3 + 1] - this.by));
				float lo = this.bilinear(this.by, fx, fz), hi = this.bilinear(this.by + 1, fx, fz);
				p[v * 3 + 1] += lo + (hi - lo) * fy;
			} else {
				p[v * 3 + 1] += this.bilinear(this.by, fx, fz); // standing on the ground: moved with its top
			}
		}
	}
}
