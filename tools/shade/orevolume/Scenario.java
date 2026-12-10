// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
// The Java half of the Glowing ores volume check (run.sh): plays ColorLights' part around the mod's own OreVolume on a
// synthetic cave, and writes what the GPU half (orevolume.m) is to do on its standard output, a record at a time: the block
// ids as they are read, each frame's update exactly as OreVolume gave it, where to compare the volume with a flood of the
// whole box, what to time. The window of sections follows the camera as ColorLights' does (a slot that gets another section
// is emptied, and read some frames later), so sections come into the ore box unread, as they do in the game. It also floods the
// box itself by the first flood's rule (reference: the look the volume has to keep), for the GPU half to hold the volume against.
// Usage: java Scenario <colorlight.metal> <probe.metal> [SX SY SZ]   (the three: another volume size to try)
import java.io.BufferedOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import mcopt.metal.shade.light.OreVolume;

public final class Scenario {
	/** The fine window, in sections: ColorLights.FX, FY, FZ. */
	static final int FX = 16, FY = 8, FZ = 16, FINE = FX * FY * FZ, CELLS = 4096;
	/** Block ids as ColorLights.idOf gives them: what a block dims light by (water 1, stone 15), a light's class and level, an ore. */
	static final int DIAMOND = 224, STONE = 15, TORCH = 16 + 14, WATER = 1, LEAVES = 3;

	static OutputStream out;
	static final byte[] ids = new byte[FINE * CELLS], was = new byte[CELLS];
	static final long[] slotKey = new long[FINE];
	/** 0 unread (its ids are zeros), 1 read, 2 changed since (to read again). */
	static final byte[] state = new byte[FINE];
	static int fx0 = Integer.MIN_VALUE, fy0, fz0;
	static final Map<Long, Map<Integer, Byte>> edits = new HashMap<>();
	static final int[] update = new int[OreVolume.UPDATE_INTS];
	static int cx, cy, cz, regions;
	/** From the shader's text: SHADE_CL_ORE_COLOR in 8 bits a channel (0xRRGGBB), SHADE_CL_ORE_DECAY, and SHADE_CL_ORE_CUT in 255ths. */
	static int[] oreColor;
	static float decay;
	static int cutLevels;

	public static void main(String[] args) throws IOException {
		out = new BufferedOutputStream(System.out, 1 << 20);
		String msl = Files.readString(Path.of(args[0])), probe = Files.readString(Path.of(args[1]));
		String size = args.length >= 5
			? "#define SHADE_CL_ORE_SX " + args[2] + "\n#define SHADE_CL_ORE_SY " + args[3] + "\n#define SHADE_CL_ORE_SZ " + args[4] + "\n" : "";
		try {
			OreVolume.init(size + msl, FX, FY, FZ);
			colors(msl);
			text('K', size + "#define SHADE_CL_KERNELS\n" + msl);
			text('S', size + msl + "\n" + probe);
			ints('W', FX, FY, FZ);
			java.util.Arrays.fill(slotKey, Long.MIN_VALUE);
			run();
		} catch (Throwable t) {
			say(false, "the scenario stopped: " + t);
			t.printStackTrace();
		}
		out.write('Q');
		out.flush();
	}

	static void run() throws IOException {
		int r = OreVolume.reach(), one = 2 * r + 1;
		say(true, "volume " + OreVolume.sizeX() + " x " + OreVolume.sizeY() + " x " + OreVolume.sizeZ() + " blocks, a region reaches "
			+ r + " past a change, " + OreVolume.steps() + " steps after the seed");

		// the first box: everything read, then flooded whole
		frame(3, 2, -5, FINE);
		say(regions == 1 && whole(0), "first update: the whole box");
		check("the first box");
		reference("the first box");
		timeLast("the whole box");

		// a walk: along each axis, up, diagonally, back across zero
		int[][] path = {{11, 2, -5}, {19, 2, 3}, {12, 2, 11}, {12, 7, 11}, {4, 9, 3}, {-13, 1, -14}, {-21, -6, -22}};
		for (int[] p : path) {
			frame(p[0], p[1], p[2], FINE);
			check("moved to " + p[0] + "," + p[1] + "," + p[2] + " (" + regions + " regions)");
		}
		// the least the box moves: one step of its origin across, then one up
		int was = OreVolume.originX(cx), far = 1;
		while (OreVolume.originX(cx + far) == was) far++;
		frame(cx + far, cy, cz, FINE);
		int step = update[0] - was;
		say(regions == 1 && update[OreVolume.HEADER_INTS + 3] == step + r, "the box stepped " + step + " blocks across: one slab " + (step + r) + " blocks thick");
		check("stepped across");
		timeLast("the box steps " + step + " blocks across");
		was = OreVolume.originY(cy);
		for (far = 1; OreVolume.originY(cy + far) == was; ) far++;
		frame(cx, cy + far, cz, FINE);
		step = update[1] - was;
		say(regions == 1 && update[OreVolume.HEADER_INTS + 4] == step + r, "the box stepped " + step + " blocks up: one slab " + (step + r) + " blocks thick");
		check("stepped up");
		timeLast("the box steps " + step + " blocks up");

		// changes the flood can't tell: nothing to do
		read(cx >> 4, cy >> 4, cz >> 4);
		frame(cx, cy, cz, FINE);
		say(regions == 0, "a section read again with no change: no flood");
		int[] air = find(0);
		set(air[0], air[1], air[2], TORCH);
		frame(cx, cy, cz, FINE);
		say(regions == 0, "a torch placed in the open: no flood");
		set(air[0], air[1], air[2], 0);
		frame(cx, cy, cz, FINE);
		say(regions == 0, "the torch taken away: no flood");

		// changes it can: a region around the changed blocks only
		int[] ore = find(DIAMOND);
		set(ore[0], ore[1], ore[2], 0);
		frame(cx, cy, cz, FINE);
		say(regions == 1 && sizeIs(0, one, one, one), "an ore mined: one region of " + one + " blocks a side");
		check("mined an ore");
		timeLast("one block changed");
		set(air[0], air[1], air[2], STONE);
		frame(cx, cy, cz, FINE);
		say(regions == 1 && sizeIs(0, one, one, one), "a stone placed in the open: one region of " + one + " blocks a side");
		check("placed a stone");
		set(air[0], air[1], air[2], DIAMOND);
		frame(cx, cy, cz, FINE);
		check("an ore in its place");
		set(air[0], air[1], air[2], 0);
		frame(cx, cy, cz, FINE);
		check("and mined again");
		// blocks that only dim the light, in an ore's light: by 1 it passes as through air, by more it is divided
		int[] lit = findLit();
		set(lit[0], lit[1], lit[2], WATER);
		frame(cx, cy, cz, FINE);
		say(regions == 0, "water beside an ore: no flood");
		check("water in an ore's light (it passes as through air)");
		set(lit[0], lit[1], lit[2], LEAVES);
		frame(cx, cy, cz, FINE);
		say(regions == 1 && sizeIs(0, one, one, one), "a block that dims by 3 in the water's place: one region of " + one + " blocks a side");
		check("a block that dims by 3 in an ore's light");
		set(lit[0], lit[1], lit[2], 0);
		frame(cx, cy, cz, FINE);
		say(regions == 1, "and taken away: one region");
		check("took it away");

		// a whole section: every ore mined, then a wall across the next one
		int sx = cx >> 4, sy = cy >> 4, sz = cz >> 4;
		for (int i = 0; i < CELLS; i++) {
			int x = sx * 16 + (i & 15), y = sy * 16 + (i >> 8), z = sz * 16 + ((i >> 4) & 15);
			if ((block(x, y, z) & 255) >= DIAMOND) set(x, y, z, 0);
		}
		frame(cx, cy, cz, FINE);
		check("mined every ore of the camera's section (" + regions + " region)");
		for (int i = 0; i < 256; i++) set((sx + 1) * 16 + 7, sy * 16 + (i >> 4), sz * 16 + (i & 15), STONE);
		frame(cx, cy, cz, FINE);
		check("walled the next section off");
		for (int i = 0; i < CELLS; i++) set(sx * 16 + (i & 15), sy * 16 + (i >> 8), sz * 16 + ((i >> 4) & 15), (i & 15) == (i >> 8) ? DIAMOND : 0);
		frame(cx, cy, cz, FINE);
		say(regions == 1 && sizeIs(0, 16 + 2 * r, 16 + 2 * r, 16 + 2 * r), "a section changed all over: one region of " + (16 + 2 * r) + " blocks a side");
		check("changed a whole section");
		timeLast("a whole section changed");
		// eight of them at once: the most changes a frame floods
		for (int k = 0; k < 8; k++) for (int i = 0; i < CELLS; i++) {
			set((sx - 2 + k % 4) * 16 + (i & 15), (sy - k / 4) * 16 + (i >> 8), (sz + 1) * 16 + ((i >> 4) & 15), (i & 15) == ((i >> 4) & 15) ? DIAMOND : 0);
		}
		frame(cx, cy, cz, FINE);
		say(regions == 8 && OreVolume.pending() == 0, "eight sections changed all over in a frame: eight regions");
		check("changed eight whole sections");
		timeLast("eight whole sections in a frame");

		// more changes than a frame floods: the rest wait, none is lost
		for (int k = 0; k < 20; k++) flip((sx - 2 + k % 5) * 16 + 3, (sy - 1 + k / 10) * 16 + 5, (sz - 2 + k / 5 % 2 * 3) * 16 + 9);
		frame(cx, cy, cz, FINE);
		say(regions == 8 && OreVolume.pending() == 12, "20 sections changed in a frame: 8 flooded, 12 wait");
		timeLast("eight changed blocks in a frame");
		check("20 sections changed (after the frames it took)");
		// a change and a step in the same frame; a change outside the box that the box then reaches
		flip(cx + 9, cy + 1, cz - 3);
		frame(cx - 4, cy - 2, cz + 4, FINE);
		check("an ore placed while stepping three ways (" + regions + " regions)");
		far = cx + OreVolume.sizeX() / 2 + 12;
		for (int k = 0; k < 6; k++) flip(far, cy + k, cz);
		frame(cx, cy, cz, FINE);
		say(regions == 0, "ores placed outside the box: no flood");
		frame(cx + 16, cy, cz, FINE);
		check("then the box reached them");
		// more than can wait: the whole box instead
		sx = cx >> 4;
		sy = cy >> 4;
		sz = cz >> 4;
		for (int k = 0; k < 81; k++) flip((sx - 4 + k % 9) * 16 + 2, (sy - 1 + k / 27) * 16 + 2, (sz - 3 + k / 9 % 3 * 3) * 16 + 2); // (81 sections, 72 or more in the box)
		frame(cx, cy, cz, FINE);
		say(regions == 1 && whole(0), "over 64 sections changed in a frame: the whole box");
		check("many sections changed");
		// far away at once, and back
		frame(cx + OreVolume.sizeX() / 2 + 8, cy + 3, cz - 90, FINE);
		say(regions == 1 && whole(0), "a jump of over half the box: the whole box");
		check("jumped far");
		probe(0.31f, 0.62f, 0.87f, "the shading at the camera (x, z > 0)");
		frame(-37, -9, -41, FINE);
		check("jumped back across zero");
		reference("after all those updates");
		probe(0.999f, 0.0f, 0.5f, "the shading at the camera (x, y, z < 0)");

		// a long random flight: steps and jumps, blocks changed on the way, sections read late
		Random rng = new Random(11);
		int floods = 0, frames = 0;
		for (int f = 0; f < 240; f++) {
			int nx = cx, ny = cy, nz = cz, kind = rng.nextInt(20);
			if (kind == 0) { // a jump
				nx += rng.nextInt(141) - 70;
				ny += rng.nextInt(41) - 20;
				nz += rng.nextInt(141) - 70;
			} else if (kind < 16) { // a step, or a stride
				int reach = kind < 12 ? 2 : 9;
				nx += rng.nextInt(2 * reach + 1) - reach;
				ny += rng.nextInt(reach + 1) - reach / 2;
				nz += rng.nextInt(2 * reach + 1) - reach;
			}
			ny = Math.max(-200, Math.min(200, ny));
			for (int e = rng.nextInt(4); e > 0; e--) {
				int x = nx + rng.nextInt(101) - 50, y = ny + rng.nextInt(41) - 20, z = nz + rng.nextInt(101) - 50;
				int pick = rng.nextInt(6);
				set(x, y, z, pick == 0 ? rng.nextInt(2) * WATER : pick == 1 ? STONE : pick == 2 ? TORCH : pick == 3 ? LEAVES : DIAMOND + rng.nextInt(10));
			}
			frame(nx, ny, nz, rng.nextInt(3) == 0 ? 0 : rng.nextInt(90));
			floods += regions;
			frames++;
			if (f % 12 == 11) check(null);
		}
		out.write('R');
		string("a random flight of " + frames + " frames (" + floods + " regions flooded on the way)");
		check(null);
		reference("after the flight");
	}

	// ---- ColorLights' part -------------------------------------------------------------------------------------------------

	static int mod(int a, int m) {
		int r = a % m;
		return r < 0 ? r + m : r;
	}

	static long key(int x, int y, int z) {
		return ((long) x & 0x3FFFFFL) << 42 | ((long) z & 0x3FFFFFL) << 20 | ((long) y & 0xFFFFFL);
	}

	static int slot(int sx, int sy, int sz) {
		if (sx < fx0 || sx >= fx0 + FX || sy < fy0 || sy >= fy0 + FY || sz < fz0 || sz >= fz0 + FZ) return -1;
		return (mod(sy, FY) * FZ + mod(sz, FZ)) * FX + mod(sx, FX);
	}

	/** The window to the camera's section: a slot that gets another section is emptied and unread (ColorLights.place). */
	static void place(int nfx, int nfy, int nfz) throws IOException {
		if (nfx == fx0 && nfy == fy0 && nfz == fz0) return;
		fx0 = nfx;
		fy0 = nfy;
		fz0 = nfz;
		for (int my = 0; my < FY; my++) for (int mz = 0; mz < FZ; mz++) for (int mx = 0; mx < FX; mx++) {
			int s = (my * FZ + mz) * FX + mx;
			long k = key(fx0 + mod(mx - fx0, FX), fy0 + mod(my - fy0, FY), fz0 + mod(mz - fz0, FZ));
			if (k == slotKey[s]) continue;
			slotKey[s] = k;
			state[s] = 0;
			java.util.Arrays.fill(ids, s * CELLS, (s + 1) * CELLS, (byte) 0);
			ints('Z', s);
		}
	}

	/** A section's blocks into its slot, as ColorLights.frame's read loop does it. */
	static void read(int sx, int sy, int sz) throws IOException {
		int s = slot(sx, sy, sz);
		byte[] now = new byte[CELLS];
		for (int i = 0; i < CELLS; i++) now[i] = base(sx * 16 + (i & 15), sy * 16 + (i >> 8), sz * 16 + ((i >> 4) & 15));
		Map<Integer, Byte> e = edits.get(key(sx, sy, sz));
		if (e != null) for (Map.Entry<Integer, Byte> c : e.entrySet()) now[c.getKey()] = c.getValue();
		if (OreVolume.holds(sx, sy, sz)) {
			System.arraycopy(ids, s * CELLS, was, 0, CELLS);
			OreVolume.changed(was, now, sx, sy, sz);
		}
		System.arraycopy(now, 0, ids, s * CELLS, CELLS);
		state[s] = 1;
		ints('I', s);
		out.write(now);
	}

	/** A frame with the camera in block x, y, z: the window, at most `reads` sections read (the nearest first), the update. */
	static void frame(int x, int y, int z, int reads) throws IOException {
		cx = x;
		cy = y;
		cz = z;
		place((x >> 4) - FX / 2, (y >> 4) - FY / 2, (z >> 4) - FZ / 2);
		List<int[]> todo = new ArrayList<>();
		for (int sy = fy0; sy < fy0 + FY; sy++) for (int sz = fz0; sz < fz0 + FZ; sz++) for (int sx = fx0; sx < fx0 + FX; sx++) {
			if (state[slot(sx, sy, sz)] != 1) todo.add(new int[] {sx, sy, sz});
		}
		int csx = x >> 4, csy = y >> 4, csz = z >> 4;
		todo.sort((a, b) -> Integer.compare(far(a, csx, csy, csz), far(b, csx, csy, csz)));
		for (int i = 0; i < todo.size() && i < reads; i++) read(todo.get(i)[0], todo.get(i)[1], todo.get(i)[2]);
		regions = OreVolume.update(update, x, y, z);
		out.write('U');
		update();
	}

	static int far(int[] s, int csx, int csy, int csz) {
		int dx = s[0] - csx, dy = (s[1] - csy) * 2, dz = s[2] - csz;
		return dx * dx + dy * dy + dz * dz;
	}

	static void update() throws IOException {
		put(fx0);
		put(fy0);
		put(fz0);
		put(regions);
		for (int i = 0, n = OreVolume.HEADER_INTS + OreVolume.REGION_INTS * regions; i < n; i++) put(update[i]);
	}

	// ---- the cave ----------------------------------------------------------------------------------------------------------

	/** Open where a smooth field is low (with a few blocks that dim light by 3); rock elsewhere, 2% of it ore. */
	static byte base(int x, int y, int z) {
		double f = Math.sin(x * 0.11) + Math.sin(z * 0.09 + y * 0.05) + Math.sin(y * 0.17 + x * 0.03);
		int h = (x * 73856093) ^ (y * 19349663) ^ (z * 83492791);
		h = (h ^ (h >>> 13)) * 0x5bd1e995;
		h = (h ^ (h >>> 15)) & 0x7fffffff;
		int r = h % 1000;
		if (f > 0.6) return (byte) (r < 5 ? LEAVES : 0);
		return (byte) (r < 20 ? DIAMOND + h / 1000 % 10 : STONE);
	}

	static byte block(int x, int y, int z) {
		Map<Integer, Byte> e = edits.get(key(x >> 4, y >> 4, z >> 4));
		Byte b = e == null ? null : e.get(((y & 15) * 16 + (z & 15)) * 16 + (x & 15));
		return b != null ? b : base(x, y, z);
	}

	/** The world's block x, y, z becomes id: its section is to be read again (ColorLights.sectionChanged). */
	static void set(int x, int y, int z, int id) {
		edits.computeIfAbsent(key(x >> 4, y >> 4, z >> 4), k -> new HashMap<>()).put(((y & 15) * 16 + (z & 15)) * 16 + (x & 15), (byte) id);
		int s = slot(x >> 4, y >> 4, z >> 4);
		if (s >= 0 && state[s] == 1) state[s] = 2;
	}

	/** The block to something the flood tells from what it is: an ore mined, anything else to an ore. */
	static void flip(int x, int y, int z) {
		set(x, y, z, (block(x, y, z) & 255) >= DIAMOND ? 0 : DIAMOND);
	}

	/** An open block beside an ore, near the camera. */
	static int[] findLit() {
		for (int d = 2; d < 24; d++) for (int x = cx - d; x <= cx + d; x++) for (int y = cy - d / 2; y <= cy + d / 2; y++) for (int z = cz - d; z <= cz + d; z++) {
			if (block(x, y, z) == 0 && (block(x + 1, y, z) & 255) >= DIAMOND && block(x - 1, y, z) == 0) return new int[] {x, y, z};
		}
		throw new IllegalStateException("no open block beside an ore near the camera");
	}

	/** A block of this id near the camera. */
	static int[] find(int id) {
		for (int d = 2; d < 24; d++) for (int x = cx - d; x <= cx + d; x++) for (int y = cy - d / 2; y <= cy + d / 2; y++) for (int z = cz - d; z <= cz + d; z++) {
			if ((block(x, y, z) & 255) == id) return new int[] {x, y, z};
		}
		throw new IllegalStateException("no block " + id + " near the camera");
	}

	// ---- the look to keep ---------------------------------------------------------------------------------------------------

	static void colors(String msl) {
		int at = msl.indexOf("SHADE_CL_ORE_COLOR["), end = msl.indexOf("};", at);
		java.util.regex.Matcher m = java.util.regex.Pattern.compile("float3\\(([0-9.]+), ([0-9.]+), ([0-9.]+)\\)").matcher(msl.substring(at, end));
		List<Integer> c = new ArrayList<>();
		while (m.find()) c.add(quant(Float.parseFloat(m.group(1))) << 16 | quant(Float.parseFloat(m.group(2))) << 8 | quant(Float.parseFloat(m.group(3))));
		oreColor = c.stream().mapToInt(Integer::intValue).toArray();
		decay = number(msl, "SHADE_CL_ORE_DECAY");
		cutLevels = (int) Math.ceil(number(msl, "SHADE_CL_ORE_CUT") * 255.0);
		if (oreColor.length != 10) throw new IllegalStateException("SHADE_CL_ORE_COLOR: " + oreColor.length + " colours read, not 10");
	}

	static float number(String msl, String name) {
		java.util.regex.Matcher m = java.util.regex.Pattern.compile("^#define\\s+" + name + "\\s+([0-9.]+)", java.util.regex.Pattern.MULTILINE).matcher(msl);
		if (!m.find()) throw new IllegalStateException("no #define " + name);
		return Float.parseFloat(m.group(1));
	}

	/** A float into the volume's 8 bits, as the GPU writes it. */
	static int quant(float v) {
		return Math.min(255, (int) (v * 255f + 0.5f));
	}

	/**
	 * The first flood's rule on the camera's box, a record for the GPU half to hold the volume against: the seed, then RANGE steps
	 * of the whole box, every cell its brightest neighbour's light times DECAY (less through what dims it), 8 bits a step and no
	 * cut (shade_cl_ore at 45e486a, where the box was 64 blocks a side). Per cell its three channels and a flag: lit by ores of
	 * one kind only, and no brighter through a block that dims light than around it. There the volume must hold the same light;
	 * elsewhere it may hold up to the cut less, and never more.
	 */
	static void reference(String label) throws IOException {
		int ox = OreVolume.originX(cx), oy = OreVolume.originY(cy), oz = OreVolume.originZ(cz);
		int w = OreVolume.sizeX(), h = OreVolume.sizeY(), d = OreVolume.sizeZ(), n = w * h * d;
		byte[] id = new byte[n];
		for (int z = 0, i = 0; z < d; z++) for (int y = 0; y < h; y++) for (int x = 0; x < w; x++, i++) {
			int wx = ox + x, wy = oy + y, wz = oz + z, s = slot(wx >> 4, wy >> 4, wz >> 4);
			id[i] = s < 0 ? (byte) STONE : ids[s * CELLS + ((wy & 15) * 16 + (wz & 15)) * 16 + (wx & 15)];
		}
		int[] kinds = new int[n];
		int[] light = flood(id, w, h, d, false, kinds), open = flood(id, w, h, d, true, null);
		out.write('X');
		put(ox);
		put(oy);
		put(oz);
		put(cx);
		put(cy);
		put(cz);
		put(cutLevels);
		byte[] cells = new byte[n * 4];
		for (int i = 0; i < n; i++) {
			cells[i * 4] = (byte) (light[i] >> 16);
			cells[i * 4 + 1] = (byte) (light[i] >> 8);
			cells[i * 4 + 2] = (byte) light[i];
			cells[i * 4 + 3] = (byte) (Integer.bitCount(kinds[i]) <= 1 && light[i] == open[i] ? 1 : 0);
		}
		out.write(cells);
		string(label);
	}

	/** The seed and RANGE steps over the box (0xRRGGBB a cell); solid: what dims light by 2 or more stops it; kinds: the ores each cell's light can come from. */
	static int[] flood(byte[] id, int w, int h, int d, boolean solid, int[] kinds) {
		int n = w * h * d;
		int[] light = new int[n], next = new int[n], from = new int[n], nextFrom = new int[n];
		for (int i = 0; i < n; i++) {
			int v = id[i] & 255;
			if (v >= DIAMOND) {
				light[i] = oreColor[v - DIAMOND];
				from[i] = 1 << (v - DIAMOND);
			}
		}
		int[] step = {1, -1, w, -w, w * h, -w * h};
		for (int pass = 0; pass < OreVolume.reach(); pass++) {
			for (int z = 0, i = 0; z < d; z++) for (int y = 0; y < h; y++) for (int x = 0; x < w; x++, i++) {
				int v = id[i] & 255;
				next[i] = v >= DIAMOND ? light[i] : 0;
				nextFrom[i] = v >= DIAMOND ? from[i] : 0;
				if (v >= DIAMOND || v == STONE || solid && v >= 2 && v <= 14) continue;
				int r = 0, g = 0, b = 0, k = 0;
				for (int q = 0; q < 6; q++) {
					if (q == 0 && x == w - 1 || q == 1 && x == 0 || q == 2 && y == h - 1 || q == 3 && y == 0 || q == 4 && z == d - 1 || q == 5 && z == 0) continue;
					int l = light[i + step[q]];
					r = Math.max(r, l >> 16);
					g = Math.max(g, l >> 8 & 255);
					b = Math.max(b, l & 255);
					k |= from[i + step[q]];
				}
				float f = decay / (v >= 1 && v <= 14 ? v : 1);
				next[i] = quant(r / 255f * f) << 16 | quant(g / 255f * f) << 8 | quant(b / 255f * f);
				nextFrom[i] = k;
			}
			int[] t = light;
			light = next;
			next = t;
			t = from;
			from = nextFrom;
			nextFrom = t;
		}
		if (kinds != null) System.arraycopy(from, 0, kinds, 0, n);
		return light;
	}

	// ---- records -----------------------------------------------------------------------------------------------------------

	static boolean whole(int region) {
		int p = OreVolume.HEADER_INTS + OreVolume.REGION_INTS * region;
		return update[p] == update[0] && update[p + 1] == update[1] && update[p + 2] == update[2] && sizeIs(region, update[3], update[4], update[5]);
	}

	static boolean sizeIs(int region, int w, int h, int d) {
		int p = OreVolume.HEADER_INTS + OreVolume.REGION_INTS * region;
		return update[p + 3] == w && update[p + 4] == h && update[p + 5] == d;
	}

	/** Frames until everything is read and flooded, then: compare the volume with a flood of the whole box (no label: counted, for an R record). */
	static void check(String label) throws IOException {
		for (int i = 0; i < 400; i++) {
			boolean unread = false;
			for (byte s : state) if (s != 1) unread = true;
			if (!unread && OreVolume.pending() == 0) break;
			frame(cx, cy, cz, FINE);
		}
		out.write('C');
		put(cx);
		put(cy);
		put(cz);
		string(label == null ? "" : label);
	}

	/** Time the last frame's update again (31 times, on a volume of its own). */
	static void timeLast(String label) throws IOException {
		out.write('T');
		update();
		string(label);
	}

	static void probe(float fx, float fy, float fz, String label) throws IOException {
		out.write('P');
		put(cx);
		put(cy);
		put(cz);
		put(Float.floatToRawIntBits(fx));
		put(Float.floatToRawIntBits(fy));
		put(Float.floatToRawIntBits(fz));
		string(label);
	}

	static void say(boolean ok, String text) throws IOException {
		out.write('M');
		put(ok ? 1 : 0);
		string(text);
	}

	static void put(int v) throws IOException {
		out.write(v);
		out.write(v >> 8);
		out.write(v >> 16);
		out.write(v >> 24);
	}

	static void ints(char op, int... v) throws IOException {
		out.write(op);
		for (int i : v) put(i);
	}

	static void string(String s) throws IOException {
		byte[] b = s.getBytes(StandardCharsets.UTF_8);
		put(b.length);
		out.write(b);
	}

	static void text(char op, String s) throws IOException {
		out.write(op);
		string(s);
	}
}
