/* Copyright 2026 mcopt-shade contributors.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy at https://www.apache.org/licenses/LICENSE-2.0
 * Unless required by applicable law or agreed to in writing, software distributed
 * under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
 * CONDITIONS OF ANY KIND, either express or implied. See the License for details.
 */
package mcopt.metal.own;

import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.Random;

/**
 * Natural terrain's field and smooth normals (OwnSmooth) on made-up worlds, without the game: the cells' classes are written
 * straight into OwnSmooth's array and OwnSmooth.field computes what a compile would. tools/shade/smooth/run.sh runs it.
 * Prints an OK or FAIL line per check; exits 1 on any FAIL.
 */
public final class SmoothCheck {
	private static final byte OPEN = 0, NATURAL = 1, BLOCK = 2, DECOR = 3;
	private static int fails;

	interface World {
		byte at(int x, int y, int z);
	}

	public static void main(String[] args) throws Exception {
		flat();
		step();
		diagonal();
		borders();
		coverage();
		trunk();
		oct();
		System.out.println(fails == 0 ? "smooth: ALL OK" : "smooth: " + fails + " FAILED");
		System.exit(fails == 0 ? 0 : 1);
	}

	// ---- OwnSmooth through reflection (its fields and helpers are private)

	private static final Constructor<OwnSmooth> NEW;
	private static final Field CLS, OFF, NORMALS_ON, DROP_AO;
	private static final Method CI, KI, CORNER, BLOCK_AT;

	static {
		try {
			NEW = OwnSmooth.class.getDeclaredConstructor();
			NEW.setAccessible(true);
			CLS = field("cls");
			OFF = field("off");
			NORMALS_ON = field("normals");
			DROP_AO = field("dropAo");
			CI = method("ci", int.class, int.class, int.class);
			KI = method("ki", int.class, int.class, int.class);
			CORNER = method("cornerNormal", int.class, int.class, int.class, float[].class, int.class);
			BLOCK_AT = method("block", int.class, int.class, int.class);
		} catch (ReflectiveOperationException e) {
			throw new ExceptionInInitializerError(e);
		}
	}

	private static Field field(String name) throws NoSuchFieldException {
		Field f = OwnSmooth.class.getDeclaredField(name);
		f.setAccessible(true);
		return f;
	}

	private static Method method(String name, Class<?>... types) throws NoSuchMethodException {
		Method m = OwnSmooth.class.getDeclaredMethod(name, types);
		m.setAccessible(true);
		return m;
	}

	/** An OwnSmooth for the section at origin (ox, oy, oz) of world w, as a compile with the default settings fills it. */
	private static OwnSmooth section(World w, int ox, int oy, int oz) throws Exception {
		OwnSmooth s = NEW.newInstance();
		byte[] cls = (byte[]) CLS.get(s);
		for (int y = -4; y <= 19; y++)
			for (int z = -4; z <= 19; z++)
				for (int x = -4; x <= 19; x++) cls[(int) CI.invoke(null, x, y, z)] = w.at(ox + x, oy + y, oz + z);
		NORMALS_ON.setBoolean(s, true);
		DROP_AO.setBoolean(s, true);
		s.field(1f, 2);
		return s;
	}

	private static float offset(OwnSmooth s, int x, int y, int z) throws Exception {
		return ((float[]) OFF.get(s))[(int) KI.invoke(null, x, y, z)];
	}

	private static float[] normal(OwnSmooth s, int x, int y, int z) throws Exception {
		float[] n = new float[3];
		return (boolean) CORNER.invoke(s, x, y, z, n, 0) ? n : null;
	}

	private static void check(boolean ok, String what) {
		System.out.println((ok ? "OK   " : "FAIL ") + what);
		if (!ok) fails++;
	}

	/** The angle between two directions in degrees, as atan2(|a x b|, a . b) in double (acos near 1 turns float rounding into 0.02 deg). */
	private static double angle(float[] a, float[] b) {
		double cx = (double) a[1] * b[2] - (double) a[2] * b[1], cy = (double) a[2] * b[0] - (double) a[0] * b[2], cz = (double) a[0] * b[1] - (double) a[1] * b[0];
		double d = (double) a[0] * b[0] + (double) a[1] * b[1] + (double) a[2] * b[2];
		return Math.toDegrees(Math.atan2(Math.sqrt(cx * cx + cy * cy + cz * cz), d));
	}

	/** The top face of block (x, y, z), section-relative, as vanilla winds it (counter-clockwise seen from above). */
	private static float[] top(int x, int y, int z) {
		return new float[] {x, y + 1, z, x, y + 1, z + 1, x + 1, y + 1, z + 1, x + 1, y + 1, z};
	}

	private static World heights(java.util.function.IntBinaryOperator h) {
		return (x, y, z) -> y < h.applyAsInt(x, z) ? NATURAL : OPEN;
	}

	// ---- the checks

	/** Flat ground: every surface corner straight up, a top face keeps its compact record (no normals). */
	private static void flat() throws Exception {
		OwnSmooth s = section(heights((x, z) -> 8), 0, 0, 0);
		double worst = 0;
		for (int z = 0; z <= 16; z++)
			for (int x = 0; x <= 16; x++) {
				float[] n = normal(s, x, 8, z);
				worst = n == null ? 180 : Math.max(worst, angle(n, new float[] {0, 1, 0}));
			}
		check(worst < 1e-3, String.format("flat ground: corner normals straight up (worst %.4f deg)", worst));
		BLOCK_AT.invoke(s, 5, 7, 5);
		float[] p = top(5, 7, 5), n = new float[12];
		check(s.apply(p, n) == 0, "flat ground: a top face carries no normals");
	}

	/** A straight step (8 high for x < 6, 7 beyond): one ramp of slope 1/2, the same normal on both halves of it. */
	private static void step() throws Exception {
		OwnSmooth s = section(heights((x, z) -> x < 6 ? 8 : 7), 0, 0, 0);
		float[] ramp = {0.5f / (float) Math.sqrt(1.25), 1f / (float) Math.sqrt(1.25), 0f};
		float[] up = normal(s, 6, 8, 8), lo = normal(s, 6, 7, 8);
		check(Math.abs(offset(s, 6, 8, 8) + 0.5f) < 1e-6 && Math.abs(offset(s, 6, 7, 8) - 0.5f) < 1e-6, "step: the edge drops 1/2, the foot rises 1/2");
		check(up != null && lo != null && angle(up, ramp) < 0.01 && angle(lo, ramp) < 0.01,
			String.format("step: both corners of the ramp's middle have the ramp's normal (%.3f, %.3f deg)", up == null ? -1 : angle(up, ramp), lo == null ? -1 : angle(lo, ramp)));
		// the upper block's top face: moved, so it carries normals; its edge corners (6, 8, *) free: vanilla's AO out there
		BLOCK_AT.invoke(s, 5, 7, 8);
		float[] p = top(5, 7, 8), n = new float[12];
		int r = s.apply(p, n);
		check((r & OwnSmooth.NORMALS) != 0, "step: the ramp's upper face carries normals");
		// vertices 2, 3 are at x = 6 (the moved edge); 0, 1 at x = 5 (flat side, unmoved but free surface corners too)
		check((r & 15) == 15, "step: vanilla's AO out at all 4 corners (all touch only ground and open cells): flags " + (r & 15));
		check(Math.abs(p[7] - 7.5f) < 1e-6 && Math.abs(p[10] - 7.5f) < 1e-6, "step: its edge vertices moved to 7.5");
		float[] v2 = {n[6], n[7], n[8]};
		check(angle(v2, ramp) < 0.01, String.format("step: the edge vertex's normal is the ramp's (%.3f deg)", angle(v2, ramp)));
	}

	/** A terrace running diagonally (8 high where x + z < 20): how far the normals' compass direction strays from the diagonal. */
	private static void diagonal() throws Exception {
		OwnSmooth s = section(heights((x, z) -> x + z < 20 ? 8 : 7), 0, 0, 0);
		double worstAz = 0, sumAz = 0, worstStep = 0;
		int n = 0;
		for (int z = 2; z <= 14; z++)
			for (int x = 2; x <= 14; x++)
				for (int y = 7; y <= 8; y++) {
					float[] a = normal(s, x, y, z);
					if (a == null || offset(s, x, y, z) == 0f) continue;
					double tilt = Math.toDegrees(Math.acos(a[1]));
					if (tilt < 5) continue;
					double az = Math.abs(Math.toDegrees(Math.atan2(a[2], a[0])) - 45);
					worstAz = Math.max(worstAz, az);
					sumAz += az;
					n++;
					// against the same-height corner one step along the terrace (x + 1, z - 1)
					float[] b = normal(s, x + 1, y, z - 1);
					if (b != null && offset(s, x + 1, y, z - 1) != 0f) worstStep = Math.max(worstStep, angle(a, b));
				}
		System.out.printf("     diagonal terrace: %d slope corners, compass direction off the diagonal: mean %.1f, worst %.1f deg; along the terrace neighbours differ by %.1f deg at most%n",
			n, n == 0 ? 0 : sumAz / n, worstAz, worstStep);
		check(n > 0 && worstAz < 30 && worstStep < 1, "diagonal terrace: the slope faces the diagonal, the same all along it");
	}

	/** Two neighbouring sections of a hilly world with trunks and grass: the same offsets and normals on the corners they share. */
	private static void borders() throws Exception {
		Random rnd = new Random(26);
		int[][] trunk = new int[40][2];
		for (int[] t : trunk) {
			t[0] = rnd.nextInt(48) - 8;
			t[1] = rnd.nextInt(48) - 8;
		}
		java.util.function.IntBinaryOperator h = (x, z) -> 8 + (int) Math.floor(3 * Math.sin(x * 0.37) + 2 * Math.cos(z * 0.29) + Math.sin((x + z) * 0.9));
		World w = (x, y, z) -> {
			int hh = h.applyAsInt(x, z);
			for (int[] t : trunk) if (t[0] == x && t[1] == z && y >= hh && y < hh + 4) return BLOCK;
			if (y < hh) return NATURAL;
			if (y == hh && ((x * 31 + z * 17) & 3) == 0) return DECOR;
			return OPEN;
		};
		OwnSmooth a = section(w, 0, 0, 0), bx = section(w, 16, 0, 0), bz = section(w, 0, 0, 16);
		double worst = 0;
		int compared = 0, mismatch = 0;
		for (int y = 0; y <= 16; y++)
			for (int k = 0; k <= 16; k++) {
				// a's x = 16 face against bx's x = 0, a's z = 16 against bz's z = 0
				for (int side = 0; side < 2; side++) {
					OwnSmooth b = side == 0 ? bx : bz;
					int ax = side == 0 ? 16 : k, az = side == 0 ? k : 16, bxx = side == 0 ? 0 : k, bzz = side == 0 ? k : 0;
					if (offset(a, ax, y, az) != offset(b, bxx, y, bzz)) mismatch++;
					float[] na = normal(a, ax, y, az), nb = normal(b, bxx, y, bzz);
					if ((na == null) != (nb == null)) {
						mismatch++;
						continue;
					}
					if (na == null) continue;
					compared++;
					for (int c = 0; c < 3; c++) worst = Math.max(worst, Math.abs(na[c] - nb[c]));
				}
			}
		check(mismatch == 0 && worst == 0 && compared > 50,
			String.format("section borders: %d shared corner normals and every shared offset identical (largest component difference %.2e, %d mismatches)", compared, worst, mismatch));
	}

	/**
	 * Every ground face against an open cell of a hilly world and a diagonal terrace, wound as vanilla winds it, through apply:
	 * a face that moved but carries no normals keeps its triangle's plane and vanilla's AO (a dark spot on the smooth slope).
	 * Collapsed faces (nothing drawn) don't count.
	 */
	private static void coverage() throws Exception {
		java.util.function.IntBinaryOperator hills = (x, z) -> 8 + (int) Math.floor(3 * Math.sin(x * 0.37) + 2 * Math.cos(z * 0.29) + Math.sin((x + z) * 0.9));
		for (int w = 0; w < 2; w++) {
			OwnSmooth s = section(heights(w == 0 ? hills : (x, z) -> x + z < 20 ? 8 : 7), 0, 0, 0);
			byte[] cls = (byte[]) CLS.get(s);
			int faces = 0, moved = 0, missed = 0, collapsed = 0, folded = 0;
			StringBuilder ex = new StringBuilder();
			for (int y = 0; y < 16; y++)
				for (int z = 0; z < 16; z++)
					for (int x = 0; x < 16; x++) {
						if (cls[(int) CI.invoke(null, x, y, z)] != NATURAL) continue;
						for (int f = 0; f < 6; f++) {
							int axis = f >> 1, side = f & 1, step = side * 2 - 1;
							int nx = x + (axis == 0 ? step : 0), ny = y + (axis == 1 ? step : 0), nz = z + (axis == 2 ? step : 0);
							if (cls[(int) CI.invoke(null, nx, ny, nz)] != OPEN) continue;
							faces++;
							int b = (axis + 1) % 3, c = (axis + 2) % 3;
							float[] p = new float[12];
							int[][] order = side == 1 ? new int[][] {{0, 0}, {1, 0}, {1, 1}, {0, 1}} : new int[][] {{0, 0}, {0, 1}, {1, 1}, {1, 0}};
							for (int v = 0; v < 4; v++) {
								int[] k = {x, y, z};
								k[axis] += side;
								k[b] += order[v][0];
								k[c] += order[v][1];
								for (int a = 0; a < 3; a++) p[v * 3 + a] = k[a];
							}
							float[] q = p.clone(), n = new float[12];
							BLOCK_AT.invoke(s, x, y, z);
							int r = s.apply(p, n);
							boolean mv = false;
							for (int v = 0; v < 4; v++) mv |= p[v * 3 + 1] != q[v * 3 + 1];
							if (!mv) continue;
							moved++;
							// drawn area of the moved quad
							float ax = p[3] - p[0], ay = p[4] - p[1], az = p[5] - p[2], bx = p[6] - p[0], by = p[7] - p[1], bz = p[8] - p[2];
							float dx = p[9] - p[6], dy = p[10] - p[7], dz = p[11] - p[8], exx = p[0] - p[6], ey = p[1] - p[7], ez = p[2] - p[8];
							float gx = ay * bz - az * by + dy * ez - dz * ey, gy = az * bx - ax * bz + dz * exx - dx * ez, gz = ax * by - ay * bx + dx * ey - dy * exx;
							if (Math.sqrt(gx * gx + gy * gy + gz * gz) < 1e-6) {
								collapsed++;
								continue;
							}
							// a face folded over (its corners' heights crossed): it faces into the ground, back-face culled from outside
							float out = (axis == 0 ? gx : axis == 1 ? gy : gz) * step;
							if (out < 0f) {
								folded++;
								continue;
							}
							if ((r & OwnSmooth.NORMALS) == 0) {
								missed++;
								if (ex.length() < 300) ex.append(String.format(" [%d,%d,%d f%d area %.3f]", x, y, z, f, 0.5 * Math.sqrt(gx * gx + gy * gy + gz * gz)));
							}
						}
					}
			System.out.printf("     %s: %d ground faces against open cells, %d moved, %d collapsed, %d folded over, %d moved without normals%s%n",
				w == 0 ? "hills" : "diagonal terrace", faces, moved, collapsed, folded, missed, ex);
			check(missed == 0, (w == 0 ? "hills" : "diagonal terrace") + ": every moved ground face that is drawn carries normals");
		}
	}

	/** Flat ground with a trunk: the corners at its foot keep vanilla's AO, the ground's normals stay up. */
	private static void trunk() throws Exception {
		World w = (x, y, z) -> y < 8 ? NATURAL : x == 8 && z == 8 && y < 12 ? BLOCK : OPEN;
		OwnSmooth s = section(w, 0, 0, 0);
		float[] n = normal(s, 8, 8, 8);
		check(n != null && angle(n, new float[] {0, 1, 0}) < 1e-3, "trunk: the ground at its foot stays flat, normal up");
		BLOCK_AT.invoke(s, 7, 7, 7);
		float[] p = top(7, 7, 7), nn = new float[12];
		check(s.apply(p, nn) == 0, "trunk: the flat face beside it carries no normals (vanilla's AO and record stay)");
	}

	/** The octahedral code as own/terrain.metal ownQrecNormal decodes it: within a hundredth of a degree. */
	private static void oct() {
		Random rnd = new Random(1);
		double worst = 0;
		for (int i = 0; i < 200000; i++) {
			double x = rnd.nextGaussian(), y = rnd.nextGaussian(), z = rnd.nextGaussian(), l = Math.sqrt(x * x + y * y + z * z);
			float[] a = {(float) (x / l), (float) (y / l), (float) (z / l)};
			if (i < 6) a = new float[][] {{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}[i];
			int e = OwnSmooth.oct(a[0], a[1], a[2]);
			float fx = (e & 0xffff) * (2f / 65535f) - 1f, fy = (e >>> 16) * (2f / 65535f) - 1f;
			float nx = fx, ny = fy, nz = 1f - Math.abs(fx) - Math.abs(fy);
			float t = Math.max(0f, Math.min(1f, -nz));
			nx += nx >= 0f ? -t : t;
			ny += ny >= 0f ? -t : t;
			float nl = (float) Math.sqrt(nx * nx + ny * ny + nz * nz);
			worst = Math.max(worst, angle(a, new float[] {nx / nl, ny / nl, nz / nl}));
		}
		check(worst < 0.01, String.format("octahedral normals: worst round trip %.4f deg", worst));
	}
}
