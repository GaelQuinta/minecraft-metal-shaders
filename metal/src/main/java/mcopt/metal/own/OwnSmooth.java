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

import java.util.Arrays;
import java.util.concurrent.ConcurrentHashMap;
import net.minecraft.client.renderer.block.BlockAndTintGetter;
import net.minecraft.core.BlockPos;
import net.minecraft.tags.BlockTags;
import net.minecraft.world.level.CardinalLighting;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import org.jspecify.annotations.Nullable;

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
 *
 * <p>Smooth shading (phase 3c; -Dmcopt.own.mesh.smooth.normals, default true): every surface corner also gets a normal, the
 * area-weighted sum of the moved faces of the ground's surface that meet there (faces between ground and open cells or
 * decorations). A moved ground quad, or one whose corners' normals are not its own, carries them at its vertices (bilinear
 * over its face's corners): OwnQuads stores such a quad as a quad record stub with the normals in its free words (OwnQrec),
 * own_vs passes them on and shade_own_fs shades with them instead of the triangle's plane, so the slopes no longer show
 * their triangles. At the corners of those quads that touch only ground and open cells, vanilla's AO is taken out
 * (-Dmcopt.own.mesh.smooth.vanillaAo=true keeps it): it was computed for the cubes, so a former step's foot stayed dark on
 * the ramp it became (the zigzag of diagonal terraces); GTAO sees the slopes as they are drawn. Corners touching anything
 * else keep vanilla's AO (the ground at a trunk's foot).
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
	 * diagonally to the grid.
	 */
	private static final int MAX_PASSES = 2;
	/**
	 * The field is computed PMAX corners past the section on each side (from cells PMAX + 1 past it), one per pass and one for
	 * the normals (a corner's normal reads its neighbours' offsets), so a corner on a section's border comes out the same, offset
	 * and normal, from both sections.
	 */
	private static final int PMAX = MAX_PASSES + 1;
	/** Cells -1-PMAX..16+PMAX on each axis. */
	private static final int CN = 18 + 2 * PMAX, KN = 17 + 2 * PMAX;
	/** Section corners 0..16 on each axis (the normals' cache). */
	private static final int SN = 17;
	private static final float EPS = 1e-4f;
	private final byte[] cls = new byte[CN * CN * CN];
	/** Offsets of the corners -PMAX..16+PMAX on each axis, and whether each is a surface corner (ground and open cells). */
	private final float[] off = new float[KN * KN * KN], tmp = new float[KN * KN * KN];
	private final boolean[] surf = new boolean[KN * KN * KN];
	/** The section corners' normals (3 floats each) once computed: state 0 not yet, 1 valid, 2 none. */
	private final float[] nrm = new float[SN * SN * SN * 3];
	private final byte[] nstate = new byte[SN * SN * SN];
	/** apply's scratch: the quad's positions before they move, its face corners' normals. */
	private final float[] q = new float[12], cn = new float[12];
	private int mode, bx, by, bz;
	private boolean normals, dropAo;
	/** The region's face shade (vanilla's directional brightness per face; flat under native shading), for vanilla's AO taken out. */
	@Nullable CardinalLighting lighting;

	private OwnSmooth() {
	}

	/** Whether natural terrain is on (read at each compile; ShadeFrameUpdater remeshes when it changes). */
	static boolean on() {
		return Boolean.parseBoolean(System.getProperty(KEY, "false").trim());
	}

	/** Smooth shading (mcopt.own.mesh.smooth.normals, default true). */
	private static boolean normalsOn() {
		return !"false".equals(System.getProperty(KEY + ".normals", "true").trim());
	}

	/** Vanilla's AO kept on the smooth quads (mcopt.own.mesh.smooth.vanillaAo, default false). */
	private static boolean vanillaAo() {
		return "true".equals(System.getProperty(KEY + ".vanillaAo", "false").trim());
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
	static @Nullable OwnSmooth begin(BlockAndTintGetter level, BlockPos min) {
		if (!on()) return null;
		OwnSmooth s = LOCAL.get();
		s.normals = normalsOn();
		s.dropAo = s.normals && !vanillaAo();
		s.lighting = level.cardinalLighting();
		s.fill(level, min, amount());
		return s;
	}

	private static int passes() {
		try {
			return Math.max(0, Math.min(MAX_PASSES, Integer.parseInt(System.getProperty(KEY + ".passes", "2").trim())));
		} catch (NumberFormatException e) {
			return MAX_PASSES;
		}
	}

	private static int ci(int x, int y, int z) { // cell (section-relative) -> index
		return ((y + 1 + PMAX) * CN + (z + 1 + PMAX)) * CN + (x + 1 + PMAX);
	}

	private static int ki(int x, int y, int z) { // corner (section-relative) -> index
		return ((y + PMAX) * KN + (z + PMAX)) * KN + (x + PMAX);
	}

	private void fill(BlockAndTintGetter level, BlockPos min, float amount) {
		BlockPos.MutableBlockPos p = new BlockPos.MutableBlockPos();
		int x0 = min.getX(), y0 = min.getY(), z0 = min.getZ();
		int lo = -1 - PMAX, hi = 16 + PMAX;
		for (int y = lo; y <= hi; y++)
			for (int z = lo; z <= hi; z++)
				for (int x = lo; x <= hi; x++)
					this.cls[ci(x, y, z)] = classOf(level.getBlockState(p.set(x0 + x, y0 + y, z0 + z)));
		this.field(amount, passes());
	}

	/**
	 * The corner offsets and surface flags from the cells' classes (cls), then the smoothing passes; the normals' cache cleared.
	 * (tools/shade/smooth: SmoothCheck fills cls itself and calls this, no game classes.)
	 */
	void field(float amount, int passes) {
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
		Arrays.fill(this.nstate, (byte) 0);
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

	/** apply's result: the quad carries smooth normals (n), and vertex v's vanilla AO is to be taken out (bit v). */
	static final int NORMALS = 16;

	/**
	 * Moves the quad's 4 vertices (section-relative positions x, y, z at p[3v..3v+2]) for the current block. Returns NORMALS
	 * when the quad is to be shaded with the normals written to n (vertex v at n[3v..3v+2], unit length), with bit v set where
	 * vertex v's vanilla AO is to be taken out; 0 otherwise.
	 */
	int apply(float[] p, float[] n) {
		if (this.mode == 0) return 0;
		float[] q = this.q;
		System.arraycopy(p, 0, q, 0, 12);
		boolean moved = false;
		for (int v = 0; v < 4; v++) {
			float fx = Math.max(0f, Math.min(1f, p[v * 3] - this.bx)), fz = Math.max(0f, Math.min(1f, p[v * 3 + 2] - this.bz));
			float d;
			if (this.mode == 1) {
				float fy = Math.max(0f, Math.min(1f, p[v * 3 + 1] - this.by));
				float lo = this.bilinear(this.by, fx, fz), hi = this.bilinear(this.by + 1, fx, fz);
				d = lo + (hi - lo) * fy;
			} else {
				d = this.bilinear(this.by, fx, fz); // standing on the ground: moved with its top
			}
			p[v * 3 + 1] += d;
			moved |= d != 0f;
		}
		if (!this.normals) return 0;
		if (this.mode == 2) {
			// a decoration's flat top (snow layers) lies on the ground's top face under it and takes its normals
			return flatUp(q) ? this.face(this.bx, this.by, this.bz, 1, q, p, n, moved) : 0;
		}
		// a ground quad on one of its cube's faces, the cell across it open or a decoration (the face is the ground's surface;
		// against anything else, and for a pack's extra geometry, the triangles' own normal stays)
		int f = this.faceOf(q);
		if (f < 0) return 0;
		int axis = f >> 1, side = f & 1, step = side * 2 - 1;
		byte across = this.cls[ci(this.bx + (axis == 0 ? step : 0), this.by + (axis == 1 ? step : 0), this.bz + (axis == 2 ? step : 0))];
		if (across != OPEN && across != DECOR) return 0;
		return this.face(this.bx + (axis == 0 ? side : 0), this.by + (axis == 1 ? side : 0), this.bz + (axis == 2 ? side : 0), axis, q, p, n, moved);
	}

	/** The face of the current cell that all of q's vertices lie on (2 axis + 1 for its upper side), or -1. */
	private int faceOf(float[] q) {
		for (int a = 0; a < 3; a++) {
			int o = a == 0 ? this.bx : a == 1 ? this.by : this.bz;
			boolean lo = true, hi = true;
			for (int v = 0; v < 4; v++) {
				float r = q[v * 3 + a] - o;
				lo &= Math.abs(r) < EPS;
				hi &= Math.abs(r - 1f) < EPS;
			}
			if (lo) return 2 * a;
			if (hi) return 2 * a + 1;
		}
		return -1;
	}

	/** Whether q is a horizontal quad facing up (its vertices at one height, wound counter-clockwise seen from above). */
	private static boolean flatUp(float[] q) {
		for (int v = 1; v < 4; v++) if (Math.abs(q[v * 3 + 1] - q[1]) > EPS) return false;
		float ux = q[3] - q[0], uz = q[5] - q[2], vx = q[6] - q[0], vz = q[8] - q[2];
		return uz * vx - ux * vz > EPS; // (the cross product's y)
	}

	/**
	 * The normals of the quad (q before it moved, p after) on the face of the plane across axis through corner (cx, cy, cz)
	 * that spans one block along the next two axes (cyclic): bilinear over the face's 4 corner normals at each vertex. Returns
	 * as apply: 0 where a corner has no normal, a vertex normal faces back through the quad (more than 120 degrees from its
	 * own; where two sheets of ground touch), or the quad is flat, unmoved and its corners' normals are all its own (flat ground
	 * keeps its compact record and the shader's exact face normal).
	 */
	private int face(int cx, int cy, int cz, int axis, float[] q, float[] p, float[] n, boolean moved) {
		int b = (axis + 1) % 3, c = (axis + 2) % 3;
		float[] cn = this.cn;
		// corner k = sb + 2 tc: (cx, cy, cz) + sb e_b + tc e_c
		for (int k = 0; k < 4; k++) {
			int sb = k & 1, tc = k >> 1;
			int x = cx + (b == 0 ? sb : 0) + (c == 0 ? tc : 0), y = cy + (b == 1 ? sb : 0) + (c == 1 ? tc : 0), z = cz + (b == 2 ? sb : 0) + (c == 2 ? tc : 0);
			if (!this.cornerNormal(x, y, z, cn, k * 3)) return 0;
		}
		// the quad's own normal as it is drawn (both triangles' sum; outward for vanilla's counter-clockwise winding)
		float ax = p[3] - p[0], ay = p[4] - p[1], az = p[5] - p[2], bx2 = p[6] - p[0], by2 = p[7] - p[1], bz2 = p[8] - p[2];
		float dx = p[9] - p[6], dy = p[10] - p[7], dz = p[11] - p[8], ex = p[0] - p[6], ey = p[1] - p[7], ez = p[2] - p[8];
		float gx = ay * bz2 - az * by2 + dy * ez - dz * ey, gy = az * bx2 - ax * bz2 + dz * ex - dx * ez, gz = ax * by2 - ay * bx2 + dx * ey - dy * ex;
		float gl = (float) Math.sqrt(gx * gx + gy * gy + gz * gz);
		if (gl < 1e-6f) return 0; // (a collapsed riser: nothing is drawn of it)
		gx /= gl;
		gy /= gl;
		gz /= gl;
		int base0 = b == 0 ? cx : b == 1 ? cy : cz, base1 = c == 0 ? cx : c == 1 ? cy : cz;
		boolean bent = moved;
		int flags = NORMALS;
		for (int v = 0; v < 4; v++) {
			float s = Math.max(0f, Math.min(1f, q[v * 3 + b] - base0)), t = Math.max(0f, Math.min(1f, q[v * 3 + c] - base1));
			float w0 = (1f - s) * (1f - t), w1 = s * (1f - t), w2 = (1f - s) * t, w3 = s * t;
			float nx = w0 * cn[0] + w1 * cn[3] + w2 * cn[6] + w3 * cn[9];
			float ny = w0 * cn[1] + w1 * cn[4] + w2 * cn[7] + w3 * cn[10];
			float nz = w0 * cn[2] + w1 * cn[5] + w2 * cn[8] + w3 * cn[11];
			float l = (float) Math.sqrt(nx * nx + ny * ny + nz * nz);
			if (l < 1e-4f) return 0;
			nx /= l;
			ny /= l;
			nz /= l;
			// (a moved side face is often a sliver of the slope, its corners' normals far from its own plane: it takes them all
			// the same, so it shades as the slope around it; only a normal that faces back through the quad is refused)
			float dot = nx * gx + ny * gy + nz * gz;
			if (dot < -0.5f) return 0;
			bent |= dot < 0.99995f;
			n[v * 3] = nx;
			n[v * 3 + 1] = ny;
			n[v * 3 + 2] = nz;
			// at a corner of the face that touches only ground and open cells: vanilla's AO out (it saw the cubes)
			boolean sc = s < EPS || s > 1f - EPS, tcn = t < EPS || t > 1f - EPS;
			if (this.dropAo && sc && tcn) {
				int sb = s > 0.5f ? 1 : 0, tc = t > 0.5f ? 1 : 0;
				int x = cx + (b == 0 ? sb : 0) + (c == 0 ? tc : 0), y = cy + (b == 1 ? sb : 0) + (c == 1 ? tc : 0), z = cz + (b == 2 ? sb : 0) + (c == 2 ? tc : 0);
				if (this.surf[ki(x, y, z)]) flags |= 1 << v;
			}
		}
		return bent ? flags : 0;
	}

	/**
	 * The smooth normal at section corner (x, y, z) (0..16 each) into out[o..o+2]; false if it has none. The area-weighted sum
	 * of the ground's surface faces around it as they are drawn (moved): of the 12 unit squares that meet at a corner, those
	 * with ground on one side and an open cell or a decoration on the other, each oriented out of the ground. A collapsed
	 * riser adds nothing; flat ground gives straight up, a wall straight out.
	 */
	private boolean cornerNormal(int x, int y, int z, float[] out, int o) {
		int i = (y * SN + z) * SN + x;
		byte st = this.nstate[i];
		if (st == 0) {
			float sx = 0f, sy = 0f, sz = 0f;
			for (int axis = 0; axis < 3; axis++) {
				int b = (axis + 1) % 3, c = (axis + 2) % 3;
				for (int db = -1; db <= 0; db++)
					for (int dc = -1; dc <= 0; dc++) {
						// the square's minimum corner; the cell on its upper side along axis has that corner as its minimum
						int x0 = x + (b == 0 ? db : 0) + (c == 0 ? dc : 0), y0 = y + (b == 1 ? db : 0) + (c == 1 ? dc : 0), z0 = z + (b == 2 ? db : 0) + (c == 2 ? dc : 0);
						byte up = this.cls[ci(x0, y0, z0)];
						byte lo = this.cls[ci(x0 - (axis == 0 ? 1 : 0), y0 - (axis == 1 ? 1 : 0), z0 - (axis == 2 ? 1 : 0))];
						boolean gLo = lo == NATURAL, gUp = up == NATURAL;
						if (gLo == gUp) continue;
						byte other = gLo ? up : lo;
						if (other == BLOCK) continue;
						// corners (0,0) (1,0) (1,1) (0,1) in (b, c), moved: area vector 0.5 (P2 - P0) x (P3 - P1) (+ e_axis unmoved)
						int bxs = b == 0 ? 1 : 0, bys = b == 1 ? 1 : 0, bzs = b == 2 ? 1 : 0, cxs = c == 0 ? 1 : 0, cys = c == 1 ? 1 : 0, czs = c == 2 ? 1 : 0;
						float y00 = this.off[ki(x0, y0, z0)];
						float y11 = this.off[ki(x0 + bxs + cxs, y0 + bys + cys, z0 + bzs + czs)];
						float y10 = this.off[ki(x0 + bxs, y0 + bys, z0 + bzs)];
						float y01 = this.off[ki(x0 + cxs, y0 + cys, z0 + czs)];
						float d1x = bxs + cxs, d1y = bys + cys + y11 - y00, d1z = bzs + czs;
						float d2x = cxs - bxs, d2y = cys - bys + y01 - y10, d2z = czs - bzs;
						float s = gLo ? 0.5f : -0.5f;
						sx += s * (d1y * d2z - d1z * d2y);
						sy += s * (d1z * d2x - d1x * d2z);
						sz += s * (d1x * d2y - d1y * d2x);
					}
			}
			float l = (float) Math.sqrt(sx * sx + sy * sy + sz * sz);
			if (l < 1e-3f) {
				st = 2;
			} else {
				st = 1;
				this.nrm[i * 3] = sx / l;
				this.nrm[i * 3 + 1] = sy / l;
				this.nrm[i * 3 + 2] = sz / l;
			}
			this.nstate[i] = st;
		}
		if (st != 1) return false;
		out[o] = this.nrm[i * 3];
		out[o + 1] = this.nrm[i * 3 + 1];
		out[o + 2] = this.nrm[i * 3 + 2];
		return true;
	}

	/** A unit normal as its octahedral code (16 bits each, u | v << 16; own/terrain.metal ownQrecNormal decodes it). */
	static int oct(float x, float y, float z) {
		float a = Math.abs(x) + Math.abs(y) + Math.abs(z);
		float u = x / a, v = y / a;
		if (z < 0f) {
			float fu = (1f - Math.abs(v)) * (u >= 0f ? 1f : -1f), fv = (1f - Math.abs(u)) * (v >= 0f ? 1f : -1f);
			u = fu;
			v = fv;
		}
		int iu = Math.max(0, Math.min(65535, Math.round((u * 0.5f + 0.5f) * 65535f)));
		int iv = Math.max(0, Math.min(65535, Math.round((v * 0.5f + 0.5f) * 65535f)));
		return iu | iv << 16;
	}
}
