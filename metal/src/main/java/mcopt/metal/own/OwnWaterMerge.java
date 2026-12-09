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

import com.mojang.blaze3d.vertex.BufferBuilder;
import com.mojang.blaze3d.vertex.ByteBufferBuilder;
import com.mojang.blaze3d.vertex.MeshData;
import com.mojang.blaze3d.vertex.VertexConsumer;
import com.mojang.renderpearl.api.pipeline.PrimitiveTopology;
import java.util.Arrays;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.LongAdder;
import net.minecraft.client.renderer.block.BlockAndTintGetter;
import net.minecraft.client.renderer.block.FluidModel;
import net.minecraft.client.renderer.block.FluidStateModelSet;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.core.BlockPos;
import net.minecraft.util.ARGB;
import net.minecraft.util.LightCoordsUtil;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.material.Fluid;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.level.material.Fluids;
import net.minecraft.world.phys.Vec3;
import org.jspecify.annotations.Nullable;

/**
 * mcopt-shade: a lake's flat faces merged into rectangles (-Dmcopt.own.mesh.waterMerge=false: one quad a block, as vanilla).
 * Seen from afar, a lake is a grid of quads a few pixels wide and under a pixel deep. The GPU shades whole 2x2 pixel blocks per
 * triangle, so each visible pixel of that grid ran the water's fragment program about 2.5 times (131 k shaded for 52 k visible in
 * the view measured), and that program is the most expensive of the frame. Merged, a section's lake is a few large quads and a
 * pixel is shaded about once. Only with the native shading's water module on our own translucent path: its water is recognized
 * by its sprite and never samples the block atlas, so the uv of a merged quad only has to say "still water" (the module's
 * stand-in, which does sample it, takes the sprite by the block from the position: shade/terrain_own.metal; with
 * mcopt.shade.water.fastNoCopy set at start nothing merges).
 *
 * <p>What merges: the top faces FluidRenderer emits for still water at a lake's height (and their back faces, for the view from
 * below), where the face has one light value on its four corners and each face beside it is either like it (same plane, colour
 * and light) or no water face at all. A face that differs, and the faces around it, keep vanilla's quad: every edge of a merged
 * quad then has the same water on its other side. Everything else in the layer is untouched, and a section with any other
 * translucent block (glass, ice: their order against a water quad follows the quad's centre) keeps every quad.
 *
 * <p>Where the corner of one quad lies on the edge of another (a T-junction) the rasterizer, which rounds each vertex by itself,
 * may leave single pixels of that edge uncovered. Those edges get a seam: a quad of the same water in the same plane along the
 * edge. It is stored {@link #SEAM} to either side of the edge, each vertex's side in its colour's alpha, and the vertex stage
 * draws it {@link #SEAM_PX} of a pixel to either side instead (own/terrain.metal, OWN_WATER_SEAMS): the pixels its edge crosses,
 * the only place an open one can be. The seams are the layer's last quads and stay out of its sorted order: OwnTerrain lists
 * them in units of their own (their record says what they are, meta bit 19), every section's ahead of all the faces. Among the
 * faces a seam had the GPU shade the faces under it early, in batches far from full: 1.0 ms a frame for a lake to the horizon.
 * The water's stage (shade/terrain_own.metal, SHADE_WATER_SEAMS) knows a seam by the alpha the vertex stage hands it (below 0),
 * draws it as the faces, and drops it where the module doesn't draw (its stand-in blends: a second layer would show).
 *
 * <p>Across a section border the neighbour's faces are predicted from its blocks as FluidRenderer makes them (the blocks 2 from
 * the border count: OwnMeshWaterReachMixin has a change there remesh this side too). Along each run of a border where our lake
 * meets the same lake the section lays a seam over the border, unless one quad of its own ends exactly with the run: the
 * neighbour then has the same edge, or lays the seam.
 */
final class OwnWaterMerge implements VertexConsumer {
	static final boolean ON = OwnMesher.ON && OwnTerrain.TRANSLUCENT && mcopt.metal.shade.water.ShadeWater.ON
		&& !Boolean.getBoolean("mcopt.shade.water.fastNoCopy") && !"false".equals(System.getProperty("mcopt.own.mesh.waterMerge"));
	/** -Dmcopt.own.mesh.waterMerge.stat=true: totals logged every 5 s (faces, merged, quads and seams written). */
	private static final boolean STAT = Boolean.getBoolean("mcopt.own.mesh.waterMerge.stat");
	/** -Dmcopt.own.mesh.waterMerge.check=true: every prediction of a neighbour's faces compared with the faces it meshed, logged every 5 s. */
	private static final boolean CHECK = Boolean.getBoolean("mcopt.own.mesh.waterMerge.check");
	/** (dev) -Dmcopt.own.mesh.waterMerge.seams=false: no seams; .strict=false: faces merge whatever is beside them. */
	private static final boolean SEAMS = !"false".equals(System.getProperty("mcopt.own.mesh.waterMerge.seams"));
	private static final boolean STRICT = !"false".equals(System.getProperty("mcopt.own.mesh.waterMerge.strict"));
	/** A seam's vertices are stored this far to either side of its line, in blocks: the half block that keeps it under the faces beside it. */
	private static final float SEAM = 0.5f;
	/**
	 * {@code mcopt.own.mesh.waterMerge.seamPx} (1/8, startup): how far to either side of its line a seam is drawn, in pixels (the
	 * vertex stage, own/terrain.metal OWN_WATER_SEAMS; at most the stored half block). A pixel the rasterizer leaves open over an
	 * edge with a T-junction lies within its vertices' rounding of the edge. tools/shade/tjunction.m (a lake with a T-junction on
	 * every block of every section border, 300 views from any side each from 0.5, 1, 3, 8 and 50 blocks above it): 3.2 to 5.4 open
	 * pixels a frame without seams, none with seams from 1/256 pixel up, 1.0 to 1.8 at 1/1024. The half block is the limit where
	 * it spans less than that rounding on screen (the tool's sixth view: the eye 0.5 to 2.5 blocks over a lake 90 to 200 blocks
	 * off, a band 2 pixels high): of the 926 pixels the faces leave open there in 300 frames the seams leave 2.
	 */
	static final float SEAM_PX = seamPx();
	/**
	 * A seam vertex's side of its line, the alpha of its colour (the vertex stage reads it in a seam's units only): the seam runs
	 * along z, on a block line in x, and the vertex is on its + x side, or its - x side; or along x, on a line in z, the vertex on
	 * its + z side, or its - z side.
	 */
	private static final int SEAM_Z_HI = 254, SEAM_Z_LO = 253, SEAM_X_HI = 252, SEAM_X_LO = 251;
	/** Vanilla's light, one value a block (mcopt.shade.fluidLight=false): a neighbour's face is then lit by its own block. */
	private static final boolean FLAT_LIGHT = !mcopt.metal.shade.terrain.ShadeFluidLight.ON;
	/** A lake's surface within its block: FluidRenderer's corner height between source blocks (the same bits for 1 to 4 of them), 0.001 lower. */
	private static final float LAKE = lake();
	private static final int F = 11, X = 0, Y = 1, Z = 2, COLOR = 3, U = 4, V = 5, OVERLAY = 6, LIGHT = 7, NX = 8;
	private static final int NOTHING = 0, FLAT = 1, OTHER = 2;
	private static final ThreadLocal<OwnWaterMerge> LOCAL = ThreadLocal.withInitial(OwnWaterMerge::new);
	private static final LongAdder S_SECTIONS = new LongAdder(), S_FACES = new LongAdder(), S_MERGED = new LongAdder(), S_RECTS = new LongAdder(),
		S_SEAMS = new LongAdder(), S_INSIDE = new LongAdder(), S_BORDER = new LongAdder(), S_MIXED = new LongAdder(), S_NS = new LongAdder(),
		C_COMPARED = new LongAdder(), C_WRONG = new LongAdder();
	/** (check) The wrong predictions by kind: predicted * 3 + found (NOTHING, FLAT, OTHER); 9: both FLAT, of another colour. */
	private static final LongAdder[] C_KIND = new LongAdder[10];
	private static volatile long statAt, checkAt;

	static {
		for (int i = 0; i < C_KIND.length; i++) C_KIND[i] = new LongAdder();
		if (ON && (STAT || CHECK)) {
			// (the totals at exit, straight to the process's output: the game's log stops taking lines while the hooks run)
			Runtime.getRuntime().addShutdownHook(new Thread(() -> {
				java.io.PrintStream out = new java.io.PrintStream(new java.io.FileOutputStream(java.io.FileDescriptor.out), true);
				try {
					if (STAT) out.println(statLine());
					if (CHECK) {
						out.println(checkLine());
						out.println(checkLastLine());
					}
				} catch (Throwable t) {
					t.printStackTrace(out);
				}
			}, "mcopt-own water merge totals"));
		}
		if (ON) System.out.println("mcopt-own water merge: on (seams " + (SEAMS ? SEAM_PX + " px either side" : "off") + (STRICT ? "" : ", not strict") + ")");
	}

	private static float seamPx() {
		float v = 0.125f;
		try {
			v = Float.parseFloat(System.getProperty("mcopt.own.mesh.waterMerge.seamPx", "0.125"));
		} catch (NumberFormatException e) {
			// the default
		}
		return Math.clamp(v, 1f / 64, 64f);
	}

	private static float lake() {
		float[] weighted = new float[2];
		weigh(weighted, 8 / 9.0F);
		return weighted[0] / weighted[1] - 0.001F;
	}

	/** The translucent fluid vertices of the section as they went to the builder: F ints each (floats as bits). */
	private int[] data = new int[F * 4 * 512];
	private int count;
	/** Per recorded quad: its fluid was water with the still sprite below. */
	private byte[] quadWater = new byte[512];
	private VertexConsumer out;
	private boolean active, water, conflict, mixed;
	private @Nullable FluidModel model;
	private float u0, v0, u1, v1;

	/** One per level (the blocks' y within the section) and side (the faces seen from above / their back faces). */
	private static final class Plane {
		int level, yBits;
		boolean back;
		final int[] quad = new int[256];
		final byte[] state = new byte[256];
		final short[] rect = new short[256];
		final boolean[] can = new boolean[256];
		/** The neighbours' cells along the four borders (W, E, N, S x 16): 0 not looked at, else their state + 1; their top's colour and (FLAT_LIGHT) light. */
		final byte[] across = new byte[64];
		final int[] acrossColor = new int[64], acrossLight = new int[64];
	}

	private Plane[] planes = new Plane[4];
	private int planeCount;
	/** Merged rectangles: plane, x0, z0, x1, z1, the quad whose colour and light they carry. */
	private int[] rects = new int[6 * 64];
	private int rectCount;
	/** Seams: plane, the quad they take their colour from, their light, x0, z0, x1, z1 as float bits, their mark. */
	private int[] seams = new int[8 * 64];
	private int seamCount;
	private boolean[] replaced = new boolean[512];
	private int mergedCells, faces, seamInside, seamBorder;
	private final BlockPos.MutableBlockPos cursor = new BlockPos.MutableBlockPos();
	private final float[] heights = new float[2];

	private OwnWaterMerge() {
	}

	/** The worker's instance, emptied for a new section (OwnMesher.mesh). */
	static OwnWaterMerge begin() {
		OwnWaterMerge m = LOCAL.get();
		m.count = 0;
		m.model = null;
		m.active = true;
		m.water = m.conflict = m.mixed = false;
		m.planeCount = m.rectCount = m.seamCount = m.mergedCells = m.faces = m.seamInside = m.seamBorder = 0;
		return m;
	}

	/** The fluid about to be tesselated (before FluidRenderer.tesselate). */
	void fluid(FluidState state, FluidStateModelSet models) {
		this.water = false;
		if (!state.is(Fluids.WATER)) return;
		FluidModel m = models.get(state);
		if (m != this.model) {
			TextureAtlasSprite s = m.stillMaterial().sprite();
			if (this.model != null && (s.getU0() != this.u0 || s.getV0() != this.v0 || s.getU1() != this.u1 || s.getV1() != this.v1)) {
				this.conflict = true; // two water models with different sprites: nothing merges
				return;
			}
			this.model = m;
			this.u0 = s.getU0();
			this.v0 = s.getV0();
			this.u1 = s.getU1();
			this.v1 = s.getV1();
		}
		this.water = true;
	}

	/** The translucent layer's consumer for fluids: what it gets goes on to inner and is kept here. */
	VertexConsumer through(VertexConsumer inner) {
		this.out = inner;
		return this;
	}

	/** Something else (a block's quads) goes into the translucent layer: every face keeps vanilla's quad. */
	void other() {
		this.mixed = true;
	}

	@Override
	public void addVertex(float x, float y, float z, int color, float u, float v, int overlayCoords, int lightCoords, float nx, float ny, float nz) {
		this.out.addVertex(x, y, z, color, u, v, overlayCoords, lightCoords, nx, ny, nz);
		int i = this.count * F;
		if (i + F > this.data.length) this.data = Arrays.copyOf(this.data, this.data.length * 2);
		int[] d = this.data;
		d[i] = Float.floatToRawIntBits(x);
		d[i + 1] = Float.floatToRawIntBits(y);
		d[i + 2] = Float.floatToRawIntBits(z);
		d[i + 3] = color;
		d[i + 4] = Float.floatToRawIntBits(u);
		d[i + 5] = Float.floatToRawIntBits(v);
		d[i + 6] = overlayCoords;
		d[i + 7] = lightCoords;
		d[i + 8] = Float.floatToRawIntBits(nx);
		d[i + 9] = Float.floatToRawIntBits(ny);
		d[i + 10] = Float.floatToRawIntBits(nz);
		if ((this.count & 3) == 0) {
			int q = this.count >> 2;
			if (q >= this.quadWater.length) this.quadWater = Arrays.copyOf(this.quadWater, q * 2);
			this.quadWater[q] = (byte) (this.water ? 1 : 0);
		}
		this.count++;
	}

	private float f(int vertex, int field) {
		return Float.intBitsToFloat(this.data[vertex * F + field]);
	}

	private int i(int vertex, int field) {
		return this.data[vertex * F + field];
	}

	private boolean at(int vertex, int x, int z) {
		return this.f(vertex, X) == x && this.f(vertex, Z) == z;
	}

	private boolean uv(int vertex, float u, float v) {
		return this.f(vertex, U) == u && this.f(vertex, V) == v;
	}

	private Plane plane(int level, boolean back) {
		for (int k = 0; k < this.planeCount; k++) if (this.planes[k].level == level && this.planes[k].back == back) return this.planes[k];
		if (this.planeCount == this.planes.length) this.planes = Arrays.copyOf(this.planes, this.planeCount * 2);
		Plane p = this.planes[this.planeCount];
		if (p == null) p = this.planes[this.planeCount] = new Plane();
		this.planeCount++;
		p.level = level;
		p.back = back;
		p.yBits = Float.floatToRawIntBits((float) level + LAKE);
		Arrays.fill(p.quad, -1);
		Arrays.fill(p.state, (byte) NOTHING);
		Arrays.fill(p.rect, (short) -1);
		Arrays.fill(p.across, (byte) 0);
		return p;
	}

	/** The four corners of a face carry one light value. */
	private boolean even(int q) {
		int l = this.i(q * 4, LIGHT);
		return this.i(q * 4 + 1, LIGHT) == l && this.i(q * 4 + 2, LIGHT) == l && this.i(q * 4 + 3, LIGHT) == l;
	}

	/** Two flat faces of one plane, each evenly lit, look the same: colour, light, overlay and normal. */
	private boolean same(int qa, int qb) {
		int a = qa * 4 * F, b = qb * 4 * F;
		int[] d = this.data;
		return d[a + COLOR] == d[b + COLOR] && d[a + LIGHT] == d[b + LIGHT] && this.sameRest(qa, qb);
	}

	private boolean sameRest(int qa, int qb) {
		int a = qa * 4 * F, b = qb * 4 * F;
		int[] d = this.data;
		return d[a + OVERLAY] == d[b + OVERLAY] && d[a + NX] == d[b + NX] && d[a + NX + 1] == d[b + NX + 1] && d[a + NX + 2] == d[b + NX + 2];
	}

	/**
	 * After the section's blocks, while the compile's region is still open: finds the rectangles and the seams. level: what
	 * FluidRenderer read the blocks from; origin: the section's.
	 */
	void analyze(BlockAndTintGetter level, FluidStateModelSet models, BlockPos origin) {
		long t0 = STAT ? System.nanoTime() : 0;
		int nq = this.count >> 2;
		if (nq > 0 && (this.count & 3) == 0 && !this.conflict && this.model != null) this.classify(nq);
		if (this.faces > 0) {
			Fluid type = Fluids.WATER;
			for (int k = 0; k < this.planeCount; k++) this.merge(this.planes[k], k, level, models, origin, type);
			if (SEAMS) {
				for (int k = 0; k < this.planeCount; k++) {
					Plane p = this.planes[k];
					for (int r = 0; r < this.rectCount; r++) if (this.rects[r * 6] == k) this.seamsInside(p, k, r);
					for (int side = 0; side < 4; side++) this.seamsAcross(p, k, side, level, models, origin, type);
				}
			}
		}
		if (CHECK) this.check(level, models, origin);
		if (STAT && this.faces > 0) {
			S_SECTIONS.increment();
			S_FACES.add(this.faces);
			S_MERGED.add(this.mergedCells);
			S_RECTS.add(this.rectCount);
			S_SEAMS.add(this.seamCount);
			S_INSIDE.add(this.seamInside);
			S_BORDER.add(this.seamBorder);
			if (this.mixed) S_MIXED.increment();
			S_NS.add(System.nanoTime() - t0);
			long now = System.nanoTime();
			if (now > statAt) {
				statAt = now + 5_000_000_000L;
				System.out.println(statLine());
			}
		}
	}

	/** (stat) The totals so far; the time: analyze() and build(), the layer's own build with it. */
	private static String statLine() {
		return String.format("mcopt-own water merge: %d sections with a lake's faces (%d with other translucents: kept), %d faces, %d merged into %d quads, %d seams (%d blocks of edges inside sections, %d of borders); %.1f us a section",
			S_SECTIONS.sum(), S_MIXED.sum(), S_FACES.sum(), S_MERGED.sum(), S_RECTS.sum(), S_SEAMS.sum(), S_INSIDE.sum(), S_BORDER.sum(),
			S_NS.sum() / 1e3 / Math.max(1, S_SECTIONS.sum()));
	}

	/** Every recorded quad that is a block's top face (or its back face) into its plane: a lake's flat still face, or another. */
	private void classify(int nq) {
		if (nq > this.replaced.length) this.replaced = new boolean[nq * 2];
		Arrays.fill(this.replaced, 0, nq, false);
		for (int q = 0; q < nq; q++) {
			int a = q * 4, b = a + 1, c = a + 2, d = a + 3;
			float fx = this.f(a, X), fz = this.f(a, Z);
			int cx = (int) fx, cz = (int) fz;
			if (cx != fx || cz != fz || cx < 0 || cx > 15 || cz < 0 || cz > 15) continue;
			// a top face goes NW, SW, SE, NE; its back face (and a bottom face) NW, NE, SE, SW
			boolean front = this.at(b, cx, cz + 1) && this.at(c, cx + 1, cz + 1) && this.at(d, cx + 1, cz);
			boolean back = !front && this.at(b, cx + 1, cz) && this.at(c, cx + 1, cz + 1) && this.at(d, cx, cz + 1);
			if (!front && !back) continue;
			int yb = this.i(a, Y);
			boolean flat = this.i(b, Y) == yb && this.i(c, Y) == yb && this.i(d, Y) == yb;
			float top = Math.max(Math.max(this.f(a, Y), this.f(b, Y)), Math.max(this.f(c, Y), this.f(d, Y)));
			int lv = (int) Math.floor(top);
			if (lv < 0 || lv > 15 || (back && flat && top - lv < 0.05f)) continue; // (a bottom face: 0.001 above the block's floor)
			Plane p = this.plane(lv, back);
			int cell = cz * 16 + cx;
			boolean still = this.quadWater[q] != 0 && this.uv(a, this.u0, this.v0) && this.uv(c, this.u1, this.v1)
				&& (front ? this.uv(b, this.u0, this.v1) && this.uv(d, this.u1, this.v0) : this.uv(b, this.u1, this.v0) && this.uv(d, this.u0, this.v1));
			boolean one = true;
			for (int v = b; v <= d && one; v++) {
				one = this.i(v, COLOR) == this.i(a, COLOR) && this.i(v, OVERLAY) == this.i(a, OVERLAY) && this.i(v, NX) == this.i(a, NX)
					&& this.i(v, NX + 1) == this.i(a, NX + 1) && this.i(v, NX + 2) == this.i(a, NX + 2);
			}
			if (flat && yb == p.yBits && still && one && this.i(a, COLOR) >>> 24 == 255 && p.state[cell] == NOTHING) {
				p.state[cell] = FLAT;
				p.quad[cell] = q;
				this.faces++;
			} else {
				if (p.state[cell] == FLAT) this.faces--;
				p.state[cell] = OTHER; // sloped, flowing, at another height, or a second face on the cell
			}
		}
	}

	/** The plane's faces that may merge, then greedy rectangles of those that look the same. */
	private void merge(Plane p, int k, BlockAndTintGetter level, FluidStateModelSet models, BlockPos origin, Fluid type) {
		boolean any = false;
		for (int cell = 0; cell < 256; cell++) {
			p.can[cell] = false;
			if (this.mixed || p.state[cell] != FLAT) continue;
			int q = p.quad[cell];
			if (!this.even(q)) continue;
			int cx = cell & 15, cz = cell >> 4;
			any |= p.can[cell] = !STRICT || (this.beside(p, q, cx - 1, cz, 0, cz, level, models, origin, type) && this.beside(p, q, cx + 1, cz, 1, cz, level, models, origin, type)
				&& this.beside(p, q, cx, cz - 1, 2, cx, level, models, origin, type) && this.beside(p, q, cx, cz + 1, 3, cx, level, models, origin, type));
		}
		if (!any) return;
		for (int cell = 0; cell < 256; cell++) {
			if (!p.can[cell] || p.rect[cell] >= 0) continue;
			int q = p.quad[cell], x0 = cell & 15, z0 = cell >> 4, x1 = x0 + 1, z1 = z0 + 1;
			while (x1 < 16 && this.joins(p, q, z0 * 16 + x1)) x1++;
			grow:
			while (z1 < 16) {
				for (int x = x0; x < x1; x++) if (!this.joins(p, q, z1 * 16 + x)) break grow;
				z1++;
			}
			if (x1 - x0 == 1 && z1 - z0 == 1) continue; // alone: vanilla's quad stays
			if (this.rectCount * 6 == this.rects.length) this.rects = Arrays.copyOf(this.rects, this.rects.length * 2);
			int r = this.rectCount++ * 6;
			this.rects[r] = k;
			this.rects[r + 1] = x0;
			this.rects[r + 2] = z0;
			this.rects[r + 3] = x1;
			this.rects[r + 4] = z1;
			this.rects[r + 5] = q;
			for (int z = z0; z < z1; z++) {
				for (int x = x0; x < x1; x++) {
					p.rect[z * 16 + x] = (short) (this.rectCount - 1);
					this.replaced[p.quad[z * 16 + x]] = true;
					this.mergedCells++;
				}
			}
		}
	}

	/** Cell may join the rectangle growing from face q. */
	private boolean joins(Plane p, int q, int cell) {
		return p.can[cell] && p.rect[cell] < 0 && this.same(q, p.quad[cell]);
	}

	/**
	 * What lies beside the evenly lit face q, at cell (x, z), lets q merge: no water face of this plane, or a flat one that looks
	 * the same (in a neighbour section, side 0..3 and i along its border: of the same colour; the light of the corners they share
	 * is q's, or with vanilla's flat light the neighbour's own).
	 */
	private boolean beside(Plane p, int q, int x, int z, int side, int i, BlockAndTintGetter level, FluidStateModelSet models, BlockPos origin, Fluid type) {
		if (x >= 0 && x < 16 && z >= 0 && z < 16) {
			int s = p.state[z * 16 + x];
			if (s == NOTHING) return true;
			if (s == OTHER) return false;
			int n = p.quad[z * 16 + x];
			return this.even(n) && this.same(q, n);
		}
		int s = this.across(p, side, i, level, models, origin, type);
		return s == NOTHING || (s == FLAT && this.likeAcross(p, q, side * 16 + i));
	}

	/** Our flat face q and the neighbour's flat face k (side * 16 + i) of plane p look the same where they meet. */
	private boolean likeAcross(Plane p, int q, int k) {
		return p.acrossColor[k] == this.i(q * 4, COLOR) && (!FLAT_LIGHT || p.acrossLight[k] == this.i(q * 4, LIGHT));
	}

	/**
	 * The neighbour section's cell beside our border (side 0 west, 1 east, 2 north, 3 south; i along it), as FluidRenderer meshes
	 * it there: NOTHING (no top face on this plane's side), FLAT (a lake's flat still face; acrossColor its colour) or OTHER.
	 */
	private int across(Plane p, int side, int i, BlockAndTintGetter level, FluidStateModelSet models, BlockPos origin, Fluid type) {
		int k = side * 16 + i;
		if (p.across[k] != 0) return p.across[k] - 1;
		int x = origin.getX() + (side == 0 ? -1 : side == 1 ? 16 : i), y = origin.getY() + p.level, z = origin.getZ() + (side == 2 ? -1 : side == 3 ? 16 : i);
		int result = NOTHING;
		BlockPos.MutableBlockPos pos = this.cursor.set(x, y, z);
		BlockState state = level.getBlockState(pos);
		FluidState fluid = state.getFluidState();
		// FluidRenderer.tesselate: a top face unless the same fluid is above (a face at full height can also be hidden by the block above: OTHER)
		if (fluid.is(type) && !level.getBlockState(pos.set(x, y + 1, z)).getFluidState().is(type)
			&& (!p.back || fluid.shouldRenderBackwardUpFace(level, pos.set(x, y + 1, z)))) {
			result = OTHER;
			FluidModel m = models.get(fluid);
			if (m == this.model) {
				float self = fluid.getOwnHeight(), fy = (float) (y & 15);
				float n = this.height(level, type, x, y, z - 1), s = this.height(level, type, x, y, z + 1), e = this.height(level, type, x + 1, y, z),
					w = this.height(level, type, x - 1, y, z);
				// its corners' heights, 0.001 lower, on the section's y
				if (Float.floatToRawIntBits(fy + (this.corner(level, type, self, n, e, x + 1, y, z - 1) - 0.001F)) == p.yBits
					&& Float.floatToRawIntBits(fy + (this.corner(level, type, self, n, w, x - 1, y, z - 1) - 0.001F)) == p.yBits
					&& Float.floatToRawIntBits(fy + (this.corner(level, type, self, s, e, x + 1, y, z + 1) - 0.001F)) == p.yBits
					&& Float.floatToRawIntBits(fy + (this.corner(level, type, self, s, w, x - 1, y, z + 1) - 0.001F)) == p.yBits) {
					Vec3 flow = fluid.getFlow(level, pos.set(x, y, z));
					if (flow.x == 0.0 && flow.z == 0.0) {
						result = FLAT;
						int tint = m.tintSource() != null ? m.tintSource().colorInWorld(state, level, pos.set(x, y, z)) : -1;
						// (26.4: the top face's brightness, rounded to 8 bits, times the tint: OwnQuads.putFluidQuad)
						p.acrossColor[k] = ARGB.scaleRGB(tint, Math.round(level.cardinalLighting().up() * 255.0F) & 0xFF);
						if (FLAT_LIGHT) {
							int here = LightCoordsUtil.getLightCoords(level, pos.set(x, y, z));
							p.acrossLight[k] = LightCoordsUtil.max(here, LightCoordsUtil.getLightCoords(level, pos.set(x, y + 1, z)));
						}
					}
				}
			}
		}
		p.across[k] = (byte) (result + 1);
		return result;
	}

	/** FluidRenderer.getHeight. */
	private float height(BlockAndTintGetter level, Fluid type, int x, int y, int z) {
		BlockPos.MutableBlockPos pos = this.cursor.set(x, y, z);
		BlockState state = level.getBlockState(pos);
		FluidState fluid = state.getFluidState();
		if (fluid.is(type)) return level.getBlockState(pos.set(x, y + 1, z)).getFluidState().is(type) ? 1.0F : fluid.getOwnHeight();
		return !state.isSolid() ? 0.0F : -1.0F;
	}

	/** FluidRenderer.calculateAverageHeight, the same sums in the same order (the result is compared bit for bit); (x, y, z): the corner's block. */
	private float corner(BlockAndTintGetter level, Fluid type, float self, float height2, float height1, int x, int y, int z) {
		if (height1 >= 1.0F || height2 >= 1.0F) return 1.0F;
		float[] weighted = this.heights;
		weighted[0] = weighted[1] = 0.0F;
		if (height1 > 0.0F || height2 > 0.0F) {
			float c = this.height(level, type, x, y, z);
			if (c >= 1.0F) return 1.0F;
			weigh(weighted, c);
		}
		weigh(weighted, self);
		weigh(weighted, height1);
		weigh(weighted, height2);
		return weighted[0] / weighted[1];
	}

	private static void weigh(float[] weighted, float height) {
		if (height >= 0.8F) {
			weighted[0] += height * 10.0F;
			weighted[1] += 10.0F;
		} else if (height >= 0.0F) {
			weighted[0] += height;
			weighted[1]++;
		}
	}

	/** Who holds cell (x, z) of plane p: 0 nobody, a rectangle (its index + 1) or the cell's own quad (negative). */
	private static int owner(Plane p, int x, int z) {
		int cell = z * 16 + x;
		return p.rect[cell] >= 0 ? p.rect[cell] + 1 : p.state[cell] == FLAT ? -1 - cell : 0;
	}

	/** Seams along the edges of rectangle r, inside the section, that have the corner of another quad somewhere between their ends. */
	private void seamsInside(Plane p, int k, int r) {
		int x0 = this.rects[r * 6 + 1], z0 = this.rects[r * 6 + 2], x1 = this.rects[r * 6 + 3], z1 = this.rects[r * 6 + 4], q = this.rects[r * 6 + 5];
		int light = this.i(q * 4, LIGHT);
		for (int side = 0; side < 4; side++) {
			boolean alongZ = side < 2;
			int line = side == 0 ? x0 - 1 : side == 1 ? x1 : side == 2 ? z0 - 1 : z1; // the cells beside the edge
			if (line < 0 || line > 15) continue;
			int from = alongZ ? z0 : x0, to = alongZ ? z1 : x1;
			boolean joint = false;
			int before = alongZ ? owner(p, line, from) : owner(p, from, line);
			for (int t = from + 1; t < to; t++) {
				int o = alongZ ? owner(p, line, t) : owner(p, t, line);
				if (o != before) joint = true;
				before = o;
			}
			if (!joint) continue;
			float edge = side == 0 ? x0 : side == 1 ? x1 : side == 2 ? z0 : z1;
			for (int t = from; t < to; t++) {
				if ((alongZ ? owner(p, line, t) : owner(p, t, line)) == 0) continue;
				int end = t + 1;
				while (end < to && (alongZ ? owner(p, line, end) : owner(p, end, line)) != 0) end++;
				this.seam(k, q, light, alongZ, edge, t, end);
				this.seamInside += end - t;
				t = end;
			}
		}
	}

	/**
	 * Seams over a border of the section (side 0 west, 1 east, 2 north, 3 south): along every run of the border where a flat face
	 * of ours meets one of the neighbour's that looks the same, unless one quad of ours ends exactly with the run (see the class
	 * comment). None along a face whose two corners on the border are lit differently: the neighbour's face there has the same
	 * corners, so neither merged.
	 */
	private void seamsAcross(Plane p, int k, int side, BlockAndTintGetter level, FluidStateModelSet models, BlockPos origin, Fluid type) {
		boolean alongZ = side < 2;
		int line = side == 0 || side == 2 ? 0 : 15;
		float edge = line == 0 ? 0f : 16f;
		// the face's two corners on the border (a top face goes NW, SW, SE, NE; its back face NW, NE, SE, SW)
		int sw = p.back ? 3 : 1, ne = p.back ? 1 : 3;
		int ca = side == 0 || side == 2 ? 0 : side == 1 ? ne : sw, cb = side == 0 ? sw : side == 2 ? ne : 2;
		int start = -1, startQ = -1, startLight = 0;
		for (int t = 0; t <= 16; t++) {
			int q = -1, light = 0;
			if (t < 16) {
				int cell = alongZ ? t * 16 + line : line * 16 + t;
				if (p.state[cell] == FLAT) {
					q = p.quad[cell];
					light = this.i(q * 4 + ca, LIGHT);
					if (this.i(q * 4 + cb, LIGHT) != light || this.across(p, side, t, level, models, origin, type) != FLAT || !this.likeAcross(p, q, side * 16 + t)) q = -1;
				}
			}
			// a run goes on over faces of one colour and one light
			if (start >= 0 && (q < 0 || light != startLight || this.i(q * 4, COLOR) != this.i(startQ * 4, COLOR) || !this.sameRest(q, startQ))) {
				if (!this.ends(p, alongZ, line, start, t)) {
					this.seam(k, startQ, startLight, alongZ, edge, start, t);
					this.seamBorder += t - start;
				}
				start = -1;
			}
			if (q >= 0 && start < 0) {
				start = t;
				startQ = q;
				startLight = light;
			}
		}
	}

	/** One quad of ours holds the border cells from..to (exclusive) of a side and no other of that side: its edge there is the run's. */
	private boolean ends(Plane p, boolean alongZ, int line, int from, int to) {
		int o = alongZ ? owner(p, line, from) : owner(p, from, line);
		if (o <= 0) return o < 0 && to - from == 1;
		int r = (o - 1) * 6;
		return this.rects[r + (alongZ ? 2 : 1)] == from && this.rects[r + (alongZ ? 4 : 3)] == to;
	}

	/** A seam of plane p over the block line `line` (in x if it runs along z, else in z), from..to along it, with face q's colour. */
	private void seam(int plane, int q, int light, boolean alongZ, float line, int from, int to) {
		if (this.seamCount * 8 == this.seams.length) this.seams = Arrays.copyOf(this.seams, this.seams.length * 2);
		int s = this.seamCount++ * 8;
		this.seams[s] = plane;
		this.seams[s + 1] = q;
		this.seams[s + 2] = light;
		this.seams[s + 3] = Float.floatToRawIntBits(alongZ ? line - SEAM : from);
		this.seams[s + 4] = Float.floatToRawIntBits(alongZ ? from : line - SEAM);
		this.seams[s + 5] = Float.floatToRawIntBits(alongZ ? line + SEAM : to);
		this.seams[s + 6] = Float.floatToRawIntBits(alongZ ? to : line + SEAM);
		this.seams[s + 7] = alongZ ? 1 : 2;
	}

	/**
	 * The translucent layer's mesh (OwnMesher.compile, in place of builder.build()): with the seams, and where faces merged
	 * written anew: the quads that stay as they were, then the rectangles, then the seams. buffer: the layer's; quads: the
	 * compile's, told how many of the layer's last quads are seams.
	 */
	static @Nullable MeshData build(BufferBuilder builder, ByteBufferBuilder buffer, OwnQuads quads) {
		OwnWaterMerge m = LOCAL.get();
		if (!m.active) {
			m.out = null;
			m.model = null;
			return builder.build();
		}
		m.active = false;
		long t0 = STAT ? System.nanoTime() : 0;
		MeshData mesh = m.write(builder, buffer, quads);
		m.out = null;
		m.model = null;
		if (STAT && m.faces > 0) S_NS.add(System.nanoTime() - t0);
		return mesh;
	}

	private @Nullable MeshData write(BufferBuilder builder, ByteBufferBuilder buffer, OwnQuads quads) {
		OwnWaterMerge m = this;
		if (m.rectCount == 0) {
			m.writeSeams(builder);
			quads.seams = m.seamCount;
			return builder.build();
		}
		MeshData mesh = builder.build();
		if (mesh == null || mesh.drawState().vertexCount() != m.count) {
			// (other() is called for whatever else writes into the layer: this would be a writer we don't know of)
			System.out.println("mcopt-own water merge: a translucent layer of " + (mesh == null ? 0 : mesh.drawState().vertexCount()) + " vertices, " + m.count + " of them fluid: kept as it is");
			return mesh;
		}
		mesh.close();
		BufferBuilder again = new BufferBuilder(buffer, PrimitiveTopology.QUADS, com.mojang.blaze3d.vertex.DefaultVertexFormat.BLOCK);
		int[] d = m.data;
		for (int q = 0, nq = m.count >> 2; q < nq; q++) {
			if (m.replaced[q]) continue;
			for (int v = q * 4; v < q * 4 + 4; v++) {
				int a = v * F;
				again.addVertex(Float.intBitsToFloat(d[a]), Float.intBitsToFloat(d[a + 1]), Float.intBitsToFloat(d[a + 2]), d[a + 3], Float.intBitsToFloat(d[a + 4]),
					Float.intBitsToFloat(d[a + 5]), d[a + 6], d[a + 7], Float.intBitsToFloat(d[a + 8]), Float.intBitsToFloat(d[a + 9]), Float.intBitsToFloat(d[a + 10]));
			}
		}
		for (int r = 0; r < m.rectCount; r++) {
			int a = r * 6;
			m.quad(again, m.planes[m.rects[a]], m.rects[a + 5], m.rects[a + 1], m.rects[a + 2], m.rects[a + 3], m.rects[a + 4], m.i(m.rects[a + 5] * 4, LIGHT), 0);
		}
		m.writeSeams(again);
		quads.seams = m.seamCount;
		return again.build();
	}

	private void writeSeams(VertexConsumer builder) {
		for (int s = 0; s < this.seamCount; s++) {
			int a = s * 8;
			this.quad(builder, this.planes[this.seams[a]], this.seams[a + 1], Float.intBitsToFloat(this.seams[a + 3]), Float.intBitsToFloat(this.seams[a + 4]),
				Float.intBitsToFloat(this.seams[a + 5]), Float.intBitsToFloat(this.seams[a + 6]), this.seams[a + 2], this.seams[a + 7]);
		}
	}

	/**
	 * A lake's face over x0..x1, z0..z1 of plane p with face q's colour: wound and mapped as FluidRenderer's top (or its back
	 * face). seam: 0 a face; 1 a seam along z (x0, x1: its line - and + SEAM), 2 a seam along x (z0, z1 likewise): each vertex
	 * then marked with its side of the line.
	 */
	private void quad(VertexConsumer b, Plane p, int q, float x0, float z0, float x1, float z1, int light, int seam) {
		int a = q * 4 * F;
		int[] d = this.data;
		float y = Float.intBitsToFloat(p.yBits), nx = Float.intBitsToFloat(d[a + NX]), ny = Float.intBitsToFloat(d[a + NX + 1]), nz = Float.intBitsToFloat(d[a + NX + 2]);
		int rgb = d[a + COLOR] & 0xFFFFFF, overlay = d[a + OVERLAY];
		// the colours of the corners at (x0, z0), (x0, z1), (x1, z1), (x1, z0)
		int c00 = rgb | (seam == 0 ? 255 : seam == 1 ? SEAM_Z_LO : SEAM_X_LO) << 24, c01 = rgb | (seam == 0 ? 255 : seam == 1 ? SEAM_Z_LO : SEAM_X_HI) << 24,
			c11 = rgb | (seam == 0 ? 255 : seam == 1 ? SEAM_Z_HI : SEAM_X_HI) << 24, c10 = rgb | (seam == 0 ? 255 : seam == 1 ? SEAM_Z_HI : SEAM_X_LO) << 24;
		b.addVertex(x0, y, z0, c00, this.u0, this.v0, overlay, light, nx, ny, nz);
		if (p.back) {
			b.addVertex(x1, y, z0, c10, this.u1, this.v0, overlay, light, nx, ny, nz);
			b.addVertex(x1, y, z1, c11, this.u1, this.v1, overlay, light, nx, ny, nz);
			b.addVertex(x0, y, z1, c01, this.u0, this.v1, overlay, light, nx, ny, nz);
		} else {
			b.addVertex(x0, y, z1, c01, this.u0, this.v1, overlay, light, nx, ny, nz);
			b.addVertex(x1, y, z1, c11, this.u1, this.v1, overlay, light, nx, ny, nz);
			b.addVertex(x1, y, z0, c10, this.u1, this.v0, overlay, light, nx, ny, nz);
		}
	}

	/** (check) A section's border cells per plane (level * 2 + back) and side: as meshed, and as it predicted its neighbours'. */
	private static final class Border {
		final byte[] actual = new byte[32 * 64], predicted = new byte[32 * 64];
		final int[] actualColor = new int[32 * 64], predictedColor = new int[32 * 64];
	}

	private static final ConcurrentHashMap<Long, Border> BORDERS = new ConcurrentHashMap<>();

	private void check(BlockAndTintGetter level, FluidStateModelSet models, BlockPos origin) {
		Border b = new Border();
		for (int k = 0; k < this.planeCount; k++) {
			Plane p = this.planes[k];
			int base = (p.level * 2 + (p.back ? 1 : 0)) * 64;
			for (int side = 0; side < 4; side++) {
				int line = side == 0 || side == 2 ? 0 : 15;
				for (int t = 0; t < 16; t++) {
					int cell = side < 2 ? t * 16 + line : line * 16 + t, at = base + side * 16 + t;
					b.actual[at] = p.state[cell];
					if (p.state[cell] == FLAT) b.actualColor[at] = this.i(p.quad[cell] * 4, COLOR);
					this.across(p, side, t, level, models, origin, Fluids.WATER);
					b.predicted[at] = p.across[side * 16 + t];
					b.predictedColor[at] = p.acrossColor[side * 16 + t];
				}
			}
		}
		BORDERS.put(origin.asLong(), b);
		for (int side = 0; side < 4; side++) {
			Border n = BORDERS.get(origin.offset(side == 0 ? -16 : side == 1 ? 16 : 0, 0, side == 2 ? -16 : side == 3 ? 16 : 0).asLong());
			if (n == null) continue;
			for (int plane = 0; plane < 32; plane++) {
				for (int t = 0; t < 16; t++) {
					int ours = plane * 64 + side * 16 + t, theirs = plane * 64 + (side ^ 1) * 16 + t;
					compare(b.predicted[ours], b.predictedColor[ours], n.actual[theirs], n.actualColor[theirs], origin, side, plane, t, "its neighbour");
					compare(n.predicted[theirs], n.predictedColor[theirs], b.actual[ours], b.actualColor[ours], origin, side, plane, t, "this section");
				}
			}
		}
		long now = System.nanoTime();
		if (now > checkAt) {
			checkAt = now + 5_000_000_000L;
			System.out.println(checkLine());
		}
	}

	/**
	 * (check) The totals so far. "Other predicted, no face found" is the one kind expected: a face at full height hidden by the
	 * block above it, which across() doesn't work out (the section then merges less than it could, no more).
	 */
	private static String checkLine() {
		long[] kinds = new long[C_KIND.length];
		for (int i = 0; i < kinds.length; i++) kinds[i] = C_KIND[i].sum();
		return "mcopt-own water merge check: " + C_COMPARED.sum() + " predictions compared with the neighbour's mesh, " + C_WRONG.sum() + " wrong" + kinds(kinds);
	}

	/**
	 * (check) At exit: every section's last predictions against its neighbours' last meshes. What the running count holds of
	 * sections caught between a neighbour's remesh and their own (a block changed beside the border) is gone here.
	 */
	private static String checkLastLine() {
		long compared = 0, wrong = 0;
		long[] kinds = new long[C_KIND.length];
		for (var e : BORDERS.entrySet()) {
			BlockPos origin = BlockPos.of(e.getKey());
			Border b = e.getValue();
			for (int side = 0; side < 4; side++) {
				Border n = BORDERS.get(origin.offset(side == 0 ? -16 : side == 1 ? 16 : 0, 0, side == 2 ? -16 : side == 3 ? 16 : 0).asLong());
				if (n == null) continue;
				for (int plane = 0; plane < 32; plane++) {
					for (int t = 0; t < 16; t++) {
						int ours = plane * 64 + side * 16 + t, theirs = plane * 64 + (side ^ 1) * 16 + t;
						int predicted = b.predicted[ours] - 1, actual = n.actual[theirs];
						if (predicted < 0) continue;
						compared++;
						if (predicted == actual && (actual != FLAT || b.predictedColor[ours] == n.actualColor[theirs])) continue;
						wrong++;
						kinds[predicted == actual ? 9 : predicted * 3 + actual]++;
					}
				}
			}
		}
		return "mcopt-own water merge check: at exit, " + compared + " last predictions against the neighbours' last meshes, " + wrong + " wrong" + kinds(kinds);
	}

	private static String kinds(long[] kinds) {
		StringBuilder b = new StringBuilder();
		String[] names = {"no face", "flat", "other"};
		for (int i = 0; i < kinds.length; i++) {
			if (kinds[i] == 0) continue;
			b.append(b.length() == 0 ? " (" : ", ").append(kinds[i]).append(i == 9 ? " flat of another colour" : " " + names[i / 3] + " predicted, " + names[i % 3] + " found");
		}
		return b.length() == 0 ? "" : b + ")";
	}

	private static void compare(byte predicted, int predictedColor, byte actual, int actualColor, BlockPos origin, int side, int plane, int t, String whose) {
		if (predicted == 0) return;
		C_COMPARED.increment();
		if (predicted - 1 == actual && (actual != FLAT || predictedColor == actualColor)) return;
		C_WRONG.increment();
		C_KIND[predicted - 1 == actual ? 9 : (predicted - 1) * 3 + actual].increment();
		if (C_WRONG.sum() <= 40) {
			System.out.println("mcopt-own water merge check: section " + origin.toShortString() + " side " + side + " level " + (plane >> 1) + ((plane & 1) != 0 ? " back" : "") + " cell " + t
				+ ": " + whose + " was predicted " + (predicted - 1) + " (colour " + Integer.toHexString(predictedColor) + "), is " + actual + " (colour " + Integer.toHexString(actualColor) + ")");
		}
	}

	private static UnsupportedOperationException unsupported() {
		return new UnsupportedOperationException("water merge: BLOCK-format addVertex only");
	}

	@Override
	public VertexConsumer addVertex(float x, float y, float z) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setColor(int r, int g, int b, int a) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setColor(int color) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setUv(float u, float v) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setUv1(int u, int v) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setUv2(int u, int v) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setUv3(float u, float v) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setNormal(float x, float y, float z) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setLineWidth(float width) {
		throw unsupported();
	}
}
