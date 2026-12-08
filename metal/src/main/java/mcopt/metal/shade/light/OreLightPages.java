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

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import mcopt.metal.own.OwnPalette;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.Palette;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import org.lwjgl.system.MemoryUtil;

/** Bakes short-range ore light in visible sections, with a one-block interpolation margin. */
final class OreLightPages {
	private static final int REACH = 4, PAD = REACH + 1, GRID = 16 + 2 * PAD, CELLS = GRID * GRID * GRID;
	private static final int SIDE = 18, ROW = 256, STRIDE = 256 + SIDE * SIDE * ROW;
	private static final int PAGES = 2048, JOBS = 4, BLOCKED = 234;
	private static final long BUDGET_NS = 900_000L;
	private static final int[] COLORS = {0xffbf3b, 0x3bff26, 0xff612b, 0xa3cfe0, 0x45403d, 0x6699d6, 0x2b66ff, 0x26b8ff, 0x1a26ff};
	private static final int[] DX = {1, -1, 0, 0, 0, 0}, DY = {0, 0, 1, -1, 0, 0}, DZ = {0, 0, 0, 0, 1, -1};
	private static final int[] DELTA = {1, -1, GRID, -GRID, GRID * GRID, -GRID * GRID};
	private record Blocks(byte[] ids, boolean hasOre) {}
	private static final Blocks EMPTY = new Blocks(new byte[4096], false);
	private static final LinkedHashMap<Long, Blocks> BLOCKS = new LinkedHashMap<>(512, 0.75f, true);
	private static final LinkedHashMap<Long, Integer> LIT = new LinkedHashMap<>(256, 0.75f, true);
	private static final LinkedHashMap<Long, Boolean> DARK = new LinkedHashMap<>();
	private static final HashMap<Integer, Long> MAP_OWNERS = new HashMap<>();
	private static final ArrayDeque<Integer> FREE = new ArrayDeque<>();
	private static final ArrayDeque<Long> DIRTY = new ArrayDeque<>();
	private static final HashSet<Long> QUEUED = new HashSet<>();
	private static final int[] PALETTE_INDICES = new int[4096], PALETTE_IDS = new int[4096];
	private static final Blocks[] NEIGHBORS = new Blocks[27];
	private static final byte[] OCC = new byte[CELLS];
	private static final int[] LIGHT = new int[CELLS], STAMPS = new int[CELLS], COLORS_AT_STEP = new int[CELLS];
	private static final int[] QUEUE_A = new int[CELLS], QUEUE_B = new int[CELLS];
	private static ClientLevel world;
	private static ByteBuffer uploads;
	private static int cursor, nextPage;
	private static boolean reset = true, ready;

	private OreLightPages() {}

	static void sectionChanged(int sx, int sy, int sz) {
		if (world == null) return;
		BLOCKS.remove(SectionPos.asLong(sx, sy, sz));
		for (int dy = -1; dy <= 1; dy++) for (int dz = -1; dz <= 1; dz++) for (int dx = -1; dx <= 1; dx++) {
			long key = SectionPos.asLong(sx + dx, sy + dy, sz + dz);
			boolean wasDark = DARK.remove(key) != null;
			if ((wasDark || LIT.containsKey(key)) && QUEUED.add(key)) DIRTY.addLast(key);
		}
	}

	static boolean frame(long enc, long nativeState, ClientLevel level) {
		if (world != level) {
			world = level;
			BLOCKS.clear();
			LIT.clear();
			DARK.clear();
			MAP_OWNERS.clear();
			DIRTY.clear();
			QUEUED.clear();
			FREE.clear();
			cursor = nextPage = 0;
			reset = true;
		}
		if (uploads == null) uploads = MemoryUtil.memCalloc(JOBS * STRIDE).order(ByteOrder.LITTLE_ENDIAN);
		var visible = Minecraft.getInstance().levelRenderer.visibleSections();
		int jobs = 0, baked = 0, examined = 0;
		long deadline = System.nanoTime() + BUDGET_NS;
		while (baked < JOBS && examined < 512 && System.nanoTime() < deadline) {
			long key;
			if (!DIRTY.isEmpty()) {
				key = DIRTY.removeFirst();
				QUEUED.remove(key);
			} else {
				if (visible.isEmpty() || examined >= visible.size()) break;
				if (cursor >= visible.size()) cursor = 0;
				key = visible.get(cursor++).getSectionNode();
				examined++;
				if (DARK.containsKey(key) || LIT.get(key) != null) continue;
			}
			jobs += bake(level, key, jobs * STRIDE);
			baked++;
		}
		if (jobs > 0 || reset) {
			ready = DynLightNative.clOrePages(enc, nativeState, MemoryUtil.memAddress(uploads), jobs, reset);
			reset = !ready;
			if (!ready) world = null;
		}
		return ready;
	}

	private static int index(int x, int y, int z) { return x + GRID * (y + GRID * z); }

	private static int mapIndex(long key) {
		return (SectionPos.x(key) & 127) | ((SectionPos.z(key) & 127) << 7) | ((SectionPos.y(key) & 31) << 14);
	}

	private static Blocks blocks(ClientLevel level, int x, int y, int z) {
		long key = SectionPos.asLong(x, y, z);
		Blocks cached = BLOCKS.get(key);
		if (cached != null) return cached;
		int sy = level.getSectionIndexFromSectionY(y);
		if (sy < 0 || sy >= level.getSectionsCount()) return null;
		var chunk = level.getChunkSource().getChunk(x, z, ChunkStatus.FULL, false);
		if (chunk == null) return null;
		var section = chunk.getSection(sy);
		Blocks result = EMPTY;
		if (section != null && !section.hasOnlyAir()) {
			Palette<BlockState> palette = OwnPalette.unpack(section.getStates(), PALETTE_INDICES);
			int size = palette.getSize();
			boolean local = size <= PALETTE_IDS.length;
			if (local) for (int i = 0; i < size; i++) PALETTE_IDS[i] = ColorLights.idOf(palette.valueFor(i));
			byte[] ids = new byte[4096];
			boolean hasOre = false;
			for (int i = 0; i < ids.length; i++) {
				int k = PALETTE_INDICES[i];
				int id = local && k < size ? PALETTE_IDS[k] : ColorLights.idOf(palette.valueFor(k));
				ids[i] = (byte) id;
				hasOre |= isOre(id);
			}
			result = new Blocks(ids, hasOre);
		}
		if (BLOCKS.size() >= 512) BLOCKS.pollFirstEntry();
		BLOCKS.put(key, result);
		return result;
	}

	private static int bake(ClientLevel level, long key, int at) {
		int sx = SectionPos.x(key), sy = SectionPos.y(key), sz = SectionPos.z(key);
		boolean hasOre = false;
		int n = 0;
		for (int dz = -1; dz <= 1; dz++) for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
			Blocks blocks = blocks(level, sx + dx, sy + dy, sz + dz);
			NEIGHBORS[n++] = blocks;
			hasOre |= blocks != null && blocks.hasOre;
		}
		boolean lit = false;
		if (hasOre) {
			Arrays.fill(OCC, (byte) BLOCKED);
			Arrays.fill(LIGHT, 0);
			n = 0;
			for (int dz = -1; dz <= 1; dz++) for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
				Blocks blocks = NEIGHBORS[n++];
				if (blocks == null) continue;
				int x0 = PAD + dx * 16, y0 = PAD + dy * 16, z0 = PAD + dz * 16;
				int xStart = Math.max(0, x0), xEnd = Math.min(GRID, x0 + 16);
				for (int z = Math.max(0, z0); z < Math.min(GRID, z0 + 16); z++)
					for (int y = Math.max(0, y0); y < Math.min(GRID, y0 + 16); y++)
						System.arraycopy(blocks.ids, ((y - y0) << 8) | ((z - z0) << 4) | (xStart - x0),
							OCC, index(xStart, y, z), xEnd - xStart);
			}
			propagate(OCC, LIGHT);
			for (int z = 0; z < SIDE; z++) for (int y = 0; y < SIDE; y++) for (int x = 0; x < SIDE; x++) {
				int color = LIGHT[index(x + REACH, y + REACH, z + REACH)];
				lit |= open(OCC[index(x + REACH, y + REACH, z + REACH)] & 255) && color != 0;
				uploads.putInt(at + 256 + (z * SIDE + y) * ROW + x * 4, color);
			}
		}
		Integer slot = LIT.get(key);
		if (!lit) {
			if (DARK.size() >= 32768) DARK.pollFirstEntry();
			DARK.put(key, Boolean.TRUE);
			if (slot == null) return 0;
			LIT.remove(key);
			FREE.addLast(slot);
			job(at, unmap(key), -1, -1, key);
			return 1;
		}
		int old = -1;
		if (slot == null) {
			if (!FREE.isEmpty()) slot = FREE.removeFirst();
			else if (nextPage < PAGES) slot = nextPage++;
			else {
				var evicted = LIT.pollFirstEntry();
				old = unmap(evicted.getKey());
				slot = evicted.getValue();
			}
			LIT.put(key, slot);
		}
		int target = mapIndex(key);
		Long previous = MAP_OWNERS.put(target, key);
		if (previous != null && previous != key) {
			Integer displaced = LIT.remove(previous);
			if (displaced != null) FREE.addLast(displaced);
		}
		job(at, old, target, slot, key);
		return 1;
	}

	private static int unmap(long key) {
		int at = mapIndex(key);
		return MAP_OWNERS.remove(at, key) ? at : -1;
	}

	private static void job(int at, int old, int target, int slot, long key) {
		uploads.putInt(at, old).putInt(at + 4, target).putInt(at + 8, slot);
		uploads.putShort(at + 16, (short) SectionPos.x(key)).putShort(at + 18, (short) SectionPos.y(key))
			.putShort(at + 20, (short) SectionPos.z(key)).putShort(at + 22, (short) (slot + 1));
	}

	private static boolean isOre(int id) { return id >= 224 && id <= 233; }
	private static boolean open(int id) { return id < 224 && id != 15; }

	private static int attenuate(int rgb, int id) {
		int denominator = 255 * (id >= 1 && id <= 14 ? id : 1);
		int r = ((rgb & 255) * 143 + denominator / 2) / denominator;
		int g = ((rgb >>> 8 & 255) * 143 + denominator / 2) / denominator;
		int b = ((rgb >>> 16 & 255) * 143 + denominator / 2) / denominator;
		return r | (g << 8) | (b << 16);
	}

	/** Snapshot each frontier's colors so a pass never propagates farther than one block. */
	static void propagate(byte[] ids, int[] light) {
		int[] from = QUEUE_A, to = QUEUE_B;
		int count = 0;
		Arrays.fill(STAMPS, 0);
		for (int i = 0; i < ids.length; i++) {
			int id = ids[i] & 255;
			if (!isOre(id)) continue;
			light[i] = COLORS[Math.min(8, id - 224)];
			from[count++] = i;
		}
		for (int step = 1; step <= REACH && count > 0; step++) {
			for (int i = 0; i < count; i++) COLORS_AT_STEP[i] = light[from[i]];
			int next = 0;
			for (int i = 0; i < count; i++) {
				int src = from[i], color = COLORS_AT_STEP[i];
				int x = src % GRID, y = src / GRID % GRID, z = src / (GRID * GRID);
				for (int d = 0; d < 6; d++) {
					int nx = x + DX[d], ny = y + DY[d], nz = z + DZ[d];
					if (nx < 0 || nx >= GRID || ny < 0 || ny >= GRID || nz < 0 || nz >= GRID) continue;
					int dst = src + DELTA[d], id = ids[dst] & 255;
					if (!open(id)) continue;
					int c = attenuate(color, id), prev = light[dst];
					int mix = Math.max(c & 255, prev & 255) | Math.max(c & 0xff00, prev & 0xff00) | Math.max(c & 0xff0000, prev & 0xff0000);
					if (mix == prev) continue;
					light[dst] = mix;
					if (STAMPS[dst] != step) {
						STAMPS[dst] = step;
						to[next++] = dst;
					}
				}
			}
			int[] swap = from;
			from = to;
			to = swap;
			count = next;
		}
	}
}
