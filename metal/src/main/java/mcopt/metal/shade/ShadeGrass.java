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

import java.lang.ref.WeakReference;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Iterator;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import mcopt.metal.MetalBridge;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.BiomeColors;
import net.minecraft.core.BlockPos;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.GrassBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import org.joml.Matrix4f;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

/**
 * 3D generated grass blades prototype (roadmap item #14, grass.metal / mcgrass.m).
 *
 * <p>Generates tapered, curved grass blades exclusively on exposed {@link Blocks#GRASS_BLOCK} tops (never on short_grass,
 * tall_grass or other foliage blocks). Sections inside the configured render distance are scanned incrementally with a
 * fast {@code LevelChunkSection.maybeHas} palette quick-skip and cached compactly (8 bytes per exposed grass block).
 * Every frame visible cached sections are frustum-culled and bucketed into three GPU LOD tiers; blades react to wind,
 * gusts and nearby entities using the exact {@code ShadeSway} buffer from {@link ShadeFoliage}.
 *
 * <p>All settings are read live through {@link Live} so tweaking them in the menu shows on the very next frame.
 */
public final class ShadeGrass {
	public static final String KEY = "mcopt.shade.grass";
	private static final int BYTES_PER_BLOCK = 16; // int3 relBlockPos + uint packed (rgb, sky, block)
	private static final int PARAMS_BYTES = 112;
	private static final int MAX_SCANS_PER_FRAME = 6;
	private static final int MAX_REFRESH_PER_FRAME = 2;

	private static final class CachedSection {
		final int sx, sy, sz;
		final int minX, minY, minZ;
		int count;
		/** Local offsets (lx | ly<<4 | lz<<8 | adj<<12) per exposed grass block (adj: 0..8 horizontal grass neighbors). */
		short[] local = EMPTY_SHORTS;
		/** Cardinal same-Y grass connection mask (bit 0=-X, 1=+X, 2=-Z, 3=+Z) so blades fill seamlessly across grass edges. */
		byte[] edge = EMPTY_BYTES;
		/** Packed biome sRGB (bits 0..23) | sky light (24..27) | block light (28..31). */
		int[] packed = EMPTY_INTS;
		/** Vanilla-style corner AO of the block top, 2 bits per corner (see cornerAo). */
		byte[] ao = EMPTY_BYTES;

		CachedSection(int sx, int sy, int sz) {
			this.sx = sx;
			this.sy = sy;
			this.sz = sz;
			this.minX = sx << 4;
			this.minY = sy << 4;
			this.minZ = sz << 4;
		}
	}

	private static final short[] EMPTY_SHORTS = new short[0];
	private static final byte[] EMPTY_BYTES = new byte[0];
	private static final int[] EMPTY_INTS = new int[0];

	private static long state;
	private static int stateFormat;
	private static boolean failed, logged;
	private static WeakReference<ClientLevel> cachedLevel = new WeakReference<>(null);
	private static boolean lastUnderPlants = true, lastUnderSnow = false;
	private static final Map<Long, CachedSection> CACHE = new HashMap<>();
	/** Cached sections still to be visited by the slow fallback refresh (every section gets its turn). */
	private static final ArrayDeque<Long> REFRESH_QUEUE = new ArrayDeque<>();
	/** Sections vanilla marked dirty since the last frame: edited by the player (rescanned at once) or anything else. */
	private static final Set<Long> DIRTY_URGENT = ConcurrentHashMap.newKeySet();
	private static final Set<Long> DIRTY = ConcurrentHashMap.newKeySet();
	private static final long DIRTY_BUDGET_NANOS = 2_000_000L;

	// Scratch buffers (render thread only, zero per-frame allocation)
	private static final ByteBuffer PARAMS = ByteBuffer.allocateDirect(PARAMS_BYTES).order(ByteOrder.nativeOrder());
	private static ByteBuffer instBuf = MemoryUtil.memAlloc(16384 * BYTES_PER_BLOCK).order(ByteOrder.nativeOrder());
	private static int instCapBlocks = 16384;
	private static final float[] PLANES = new float[24]; // 6 frustum planes (nx, ny, nz, d)
	private static final Matrix4f VP = new Matrix4f();
	private static final BlockPos.MutableBlockPos TMP_POS = new BlockPos.MutableBlockPos();
	private static final BlockPos.MutableBlockPos TMP_ABOVE = new BlockPos.MutableBlockPos();
	private static final short[] SCAN_LOCAL = new short[4096];
	private static final byte[] SCAN_EDGE = new byte[4096];
	private static final byte[] SCAN_AO = new byte[4096];
	private static final int[] SCAN_PACKED = new int[4096];

	// Per-tier instance staging (separate arrays so we pack tightly into instBuf in LOD0, LOD1, LOD2 order)
	private static int[] lod0Data = new int[4096 * 4];
	private static int[] lod1Data = new int[4096 * 4];
	private static int[] lod2Data = new int[4096 * 4];

	private ShadeGrass() {
	}

	public static boolean enabled() {
		return Shade.ENABLED && Live.b(KEY, false);
	}

	/**
	 * Vanilla marked a section for remeshing (block placed or broken, light or chunk data changed). May be called from
	 * any thread. Vanilla already includes the neighbouring sections of a block on a section border.
	 */
	public static void sectionDirty(int sx, int sy, int sz, boolean playerChanged) {
		if (!enabled()) return;
		(playerChanged ? DIRTY_URGENT : DIRTY).add(SectionPos.asLong(sx, sy, sz));
	}

	private static void clearCache() {
		CACHE.clear();
		REFRESH_QUEUE.clear();
		DIRTY_URGENT.clear();
		DIRTY.clear();
	}

	private static boolean ensureInit(int format) {
		if (failed) return false;
		if (state != 0 && stateFormat == format) return true;
		try {
			if (state == 0) state = ShadeNative.grassNew(ShadeBindings.ctx());
			if (state == 0) {
				failed = true;
				return false;
			}
			String src = ShadeMsl.grass();
			ByteBuffer utf8 = MemoryUtil.memUTF8(src);
			try (MemoryStack stack = MemoryStack.stackPush()) {
				long err = stack.nmalloc(1, 4096);
				int r = ShadeNative.grassInit(state, ShadeBindings.ctx(), MemoryUtil.memAddress(utf8), format, err, 4096);
				if (r != 0) throw new IllegalStateException("grass shader: " + MemoryUtil.memUTF8(err));
			} finally {
				MemoryUtil.memFree(utf8);
			}
			stateFormat = format;
			if (!logged) {
				logged = true;
				System.out.println("[mcopt] shade: 3D grass blades prototype ready (grass blocks only, 3 LOD tiers)");
			}
			return true;
		} catch (Throwable e) {
			failed = true;
			System.out.println("[mcopt] shade: 3D grass blades disabled after setup failure: " + e);
			e.printStackTrace();
			return false;
		}
	}

	private static void ensureInstCap(int blocks) {
		if (blocks <= instCapBlocks) return;
		int next = Math.max(blocks, instCapBlocks * 2);
		MemoryUtil.memFree(instBuf);
		instBuf = MemoryUtil.memAlloc(next * BYTES_PER_BLOCK).order(ByteOrder.nativeOrder());
		instCapBlocks = next;
	}

	private static int[] ensureArr(int[] arr, int needInts) {
		if (needInts <= arr.length) return arr;
		return Arrays.copyOf(arr, Math.max(needInts, arr.length * 2));
	}

	/** Called from ShadePost.opaqueAo() right after opaque/cutout terrain finishes. */
	static void render(Object encoder, long enc, long color, long depth, int liveW, int liveH, ShadeFrame f) {
		if (!enabled()) {
			clearCache(); // edits are not tracked while off, so nothing cached can be trusted afterwards
			return;
		}
		if (failed || f.dimension != ShadeFrame.DIM_OVERWORLD) return;
		if (color == 0 || depth == 0 || liveW <= 0 || liveH <= 0) return;
		Minecraft mc = Minecraft.getInstance();
		ClientLevel level = mc.level;
		if (level == null) return;
		if (!ensureInit(ShadeConfig.HDR_FORMAT)) return;

		// Read live configuration
		float renderDist = Live.f(KEY + ".distance", 36f, 8f, 96f);
		int density = Math.clamp(Live.i(KEY + ".density", 32), 4, 64);
		float lod1Frac = Live.f(KEY + ".lod1", 0.35f, 0.15f, 0.80f);
		float lod2Frac = Live.f(KEY + ".lod2", 0.65f, Math.max(lod1Frac + 0.08f, 0.35f), 0.95f);
		float lodScale = Live.f(KEY + ".lodScale", 1.0f, 0.25f, 2.0f);
		float fadeStartFrac = Live.f(KEY + ".fadeStart", 0.75f, 0.30f, 0.95f);
		// Triangles per near blade (odd: a tapered blade is full quads plus one tip). The old .segments value is the fallback.
		int triangles = Math.clamp(Live.i(KEY + ".triangles", 2 * Live.i(KEY + ".segments", 2) - 1), 1, 15);
		int segments = (triangles + 1) / 2;
		int maxBlocks = Math.clamp(Live.i(KEY + ".maxBlocks", 16384), 1024, 65536);

		float bladeH = Live.f(KEY + ".height", 1.0f, 0.2f, 2.5f) * 0.26f;
		float bladeW = Live.f(KEY + ".width", 1.0f, 0.3f, 2.5f) * 0.042f;
		float bend = Live.f(KEY + ".bend", 1.0f, 0f, 2.0f);
		float variation = Live.f(KEY + ".variation", 1.0f, 0f, 2.0f);
		float rootAo = Live.f(KEY + ".rootAo", 0.55f, 0f, 1.0f);
		float tipTint = Live.f(KEY + ".tipTint", 1.0f, 0f, 2.0f);
		float brightness = Live.f(KEY + ".brightness", 1.0f, 0.5f, 1.5f);
		float adjScale = Live.f(KEY + ".adjScale", 1.0f, 0f, 2.0f);
		float taper = Live.f(KEY + ".taper", 1.0f, 0f, 2.0f);
		boolean nonTapered = "flat".equalsIgnoreCase(Live.s(KEY + ".style", "tapered"));
		boolean shadows = Live.b(KEY + ".shadows", true);
		boolean underPlants = Live.b(KEY + ".underPlants", true);
		boolean underSnow = Live.b(KEY + ".underSnow", false);
		float windMult = Live.f(KEY + ".wind", 1.0f, 0f, 3.0f);
		float pushMult = Live.f(KEY + ".push", 1.0f, 0f, 3.0f);
		float pushRadScale = Live.f(KEY + ".pushRadius", 1.0f, 0.5f, 2.5f);
		boolean debugLod = Live.b(KEY + ".debugLod", false);

		if (cachedLevel.get() != level || underPlants != lastUnderPlants || underSnow != lastUnderSnow) {
			clearCache();
			cachedLevel = new WeakReference<>(level);
			lastUnderPlants = underPlants;
			lastUnderSnow = underSnow;
		}

		float lod1Dist = renderDist * lod1Frac;
		float lod2Dist = renderDist * lod2Frac;
		float fadeStart = renderDist * fadeStartFrac;
		float transW = Math.max(2.0f, Math.min(6.0f, renderDist * 0.12f));

		int lod0Blades = density;
		int lod1Blades = Math.max(2, Math.min(lod0Blades, Math.round(lod0Blades * 0.50f * lodScale)));
		int lod2Blades = Math.max(1, Math.min(lod1Blades, Math.round(lod0Blades * 0.25f * lodScale)));
		int lod0Verts = nonTapered ? 6 * segments : 3 * (2 * segments - 1);
		int lodFarVerts = nonTapered ? 6 : 3;

		// Incremental section cache update (camera-centered, budgeted per frame so no CPU spikes)
		int camBlockX = (int) Math.floor(f.cameraX);
		int camBlockY = (int) Math.floor(f.cameraY);
		int camBlockZ = (int) Math.floor(f.cameraZ);
		int camSecX = camBlockX >> 4;
		int camSecY = camBlockY >> 4;
		int camSecZ = camBlockZ >> 4;
		int secRad = (int) Math.ceil((renderDist + 16f) / 16f);
		int minSecY = level.getMinSectionY();
		int maxSecY = level.getMaxSectionY();
		int yLo = Math.max(minSecY, camSecY - Math.min(secRad, 4));
		int yHi = Math.min(maxSecY, camSecY + Math.min(secRad, 3));

		updateCache(level, camSecX, camSecZ, secRad, yLo, yHi, underPlants, underSnow);

		// Extract 6 frustum planes from viewProj (clip space z in [0, 1] reversed Z)
		extractFrustumPlanes(f.viewProj);

		// Gather visible grass blocks into LOD0 / LOD1 / LOD2 buckets
		int c0 = 0, c1 = 0, c2 = 0;
		float maxDistSq = (renderDist + 1.5f) * (renderDist + 1.5f);
		float lod1Sq = lod1Dist * lod1Dist;
		float lod2Sq = lod2Dist * lod2Dist;
		double cx = f.cameraX, cy = f.cameraY, cz = f.cameraZ;

		// Prefer near tiers first by checking max budget per pass (fill LOD0, then LOD1, then LOD2 in final upload)
		for (CachedSection sec : CACHE.values()) {
			if (sec.count == 0) continue;
			// Section bounding sphere relative to camera
			float scx = (float) (sec.minX + 8.0 - cx);
			float scy = (float) (sec.minY + 8.0 - cy);
			float scz = (float) (sec.minZ + 8.0 - cz);
			float hd = Math.max(0f, Math.abs(scx) - 8f);
			float hz = Math.max(0f, Math.abs(scz) - 8f);
			if (hd * hd + hz * hz > maxDistSq) continue;
			if (!sphereInFrustum(scx, scy, scz, 14.5f)) continue;

			// Use nearest XZ distance to the section box for bucket selection so no block inside lod1Dist/lod2Dist ever drops a tier early
			float dMinSq = hd * hd + hz * hz;
			int relBaseX = sec.minX - camBlockX;
			int relBaseY = sec.minY - camBlockY;
			int relBaseZ = sec.minZ - camBlockZ;
			int tier = dMinSq <= lod1Sq ? 0 : (dMinSq <= lod2Sq ? 1 : 2);
			int n = sec.count;
			if (tier == 0) {
				lod0Data = ensureArr(lod0Data, (c0 + n) * 4);
				for (int i = 0; i < n; i++) {
					int lp = sec.local[i] & 0xFFFF;
					int yMeta = ((lp >> 12) & 15) | ((sec.edge[i] & 15) << 4);
					int o = (c0 + i) * 4;
					lod0Data[o] = relBaseX + (lp & 15);
					lod0Data[o + 1] = ((relBaseY + ((lp >> 4) & 15)) & 0x3FFF) | aoBits(sec.ao[i]) | (((sec.edge[i] >> 4) & 3) << 16) | (yMeta << 24);
					lod0Data[o + 2] = relBaseZ + ((lp >> 8) & 15);
					lod0Data[o + 3] = sec.packed[i];
				}
				c0 += n;
			} else if (tier == 1) {
				lod1Data = ensureArr(lod1Data, (c1 + n) * 4);
				for (int i = 0; i < n; i++) {
					int lp = sec.local[i] & 0xFFFF;
					int yMeta = ((lp >> 12) & 15) | ((sec.edge[i] & 15) << 4);
					int o = (c1 + i) * 4;
					lod1Data[o] = relBaseX + (lp & 15);
					lod1Data[o + 1] = ((relBaseY + ((lp >> 4) & 15)) & 0x3FFF) | aoBits(sec.ao[i]) | (((sec.edge[i] >> 4) & 3) << 16) | (yMeta << 24);
					lod1Data[o + 2] = relBaseZ + ((lp >> 8) & 15);
					lod1Data[o + 3] = sec.packed[i];
				}
				c1 += n;
			} else {
				lod2Data = ensureArr(lod2Data, (c2 + n) * 4);
				for (int i = 0; i < n; i++) {
					int lp = sec.local[i] & 0xFFFF;
					int yMeta = ((lp >> 12) & 15) | ((sec.edge[i] & 15) << 4);
					int o = (c2 + i) * 4;
					lod2Data[o] = relBaseX + (lp & 15);
					lod2Data[o + 1] = ((relBaseY + ((lp >> 4) & 15)) & 0x3FFF) | aoBits(sec.ao[i]) | (((sec.edge[i] >> 4) & 3) << 16) | (yMeta << 24);
					lod2Data[o + 2] = relBaseZ + ((lp >> 8) & 15);
					lod2Data[o + 3] = sec.packed[i];
				}
				c2 += n;
			}
		}

		// Enforce hard block budget while prioritizing nearest LODs first
		if (c0 > maxBlocks) c0 = maxBlocks;
		if (c0 + c1 > maxBlocks) c1 = Math.max(0, maxBlocks - c0);
		if (c0 + c1 + c2 > maxBlocks) c2 = Math.max(0, maxBlocks - c0 - c1);
		int total = c0 + c1 + c2;
		if (total == 0) return;

		ensureInstCap(total);
		instBuf.clear();
		for (int i = 0; i < c0 * 4; i++) instBuf.putInt(lod0Data[i]);
		for (int i = 0; i < c1 * 4; i++) instBuf.putInt(lod1Data[i]);
		for (int i = 0; i < c2 * 4; i++) instBuf.putInt(lod2Data[i]);
		instBuf.flip();

		int flags = (shadows ? 1 : 0) | (debugLod ? 2 : 0) | (nonTapered ? 4 : 0);
		PARAMS.clear();
		// shape (0)
		PARAMS.putFloat(bladeH).putFloat(bladeW).putFloat(bend).putFloat(variation);
		// dist (16)
		PARAMS.putFloat(renderDist).putFloat(lod1Dist).putFloat(lod2Dist).putFloat(fadeStart);
		// look (32)
		PARAMS.putFloat(rootAo).putFloat(tipTint).putFloat(brightness).putFloat(flags);
		// lod (48) - patched per tier natively
		PARAMS.putFloat(lod0Blades).putFloat(lod0Verts).putFloat(0f).putFloat(segments);
		// lodDensity (64)
		PARAMS.putFloat(lod0Blades).putFloat(lod1Blades).putFloat(lod2Blades).putFloat(pushRadScale);
		// motion (80) - .w patched per tier natively
		PARAMS.putFloat(windMult).putFloat(pushMult).putFloat(transW).putFloat(1f);
		// range (96) - .x/.y patched per tier natively; .z carries adjScale and .w carries taper as raw float bits
		PARAMS.putInt(0).putInt(0).putInt(Float.floatToRawIntBits(adjScale)).putInt(Float.floatToRawIntBits(taper));
		PARAMS.flip();

		int drew = ShadeNative.grassDraw(state, enc, color, depth, liveW, liveH,
			MemoryUtil.memAddress(PARAMS), PARAMS_BYTES,
			ShadeFoliage.swayAddress(ShadeFoliage.BLADES), ShadeFoliage.swayBytes(),
			MemoryUtil.memAddress(instBuf), total * BYTES_PER_BLOCK,
			0, c0, lod0Blades, lod0Verts, segments,
			c0, c1, lod1Blades, lodFarVerts,
			c0 + c1, c2, lod2Blades, lodFarVerts);
		if (drew != 0) MetalBridge.restorePass(encoder);
	}

	private static void updateCache(ClientLevel level, int camSX, int camSZ, int secRad, int yLo, int yHi,
			boolean underPlants, boolean underSnow) {
		int evictRad = secRad + 1;
		// Evict out-of-range sections
		Iterator<Map.Entry<Long, CachedSection>> it = CACHE.entrySet().iterator();
		while (it.hasNext()) {
			CachedSection s = it.next().getValue();
			if (Math.abs(s.sx - camSX) > evictRad || Math.abs(s.sz - camSZ) > evictRad || s.sy < yLo - 1 || s.sy > yHi + 1) {
				it.remove();
			}
		}

		// Edited sections first, before this frame is drawn, so blades never linger on a broken or covered block
		rescanDirty(level, DIRTY_URGENT, Long.MAX_VALUE, underPlants, underSnow);
		rescanDirty(level, DIRTY, System.nanoTime() + DIRTY_BUDGET_NANOS, underPlants, underSnow);

		// Scan missing sections nearest-first, up to MAX_SCANS_PER_FRAME
		int scanned = 0;
		for (int r = 0; r <= secRad && scanned < MAX_SCANS_PER_FRAME; r++) {
			for (int dz = -r; dz <= r && scanned < MAX_SCANS_PER_FRAME; dz++) {
				for (int dx = -r; dx <= r && scanned < MAX_SCANS_PER_FRAME; dx++) {
					if (r > 0 && Math.abs(dx) != r && Math.abs(dz) != r) continue;
					int cx = camSX + dx, cz = camSZ + dz;
					LevelChunk chunk = (LevelChunk) level.getChunk(cx, cz, ChunkStatus.FULL, false);
					if (chunk == null) continue;
					LevelChunkSection[] sections = chunk.getSections();
					for (int sy = yLo; sy <= yHi && scanned < MAX_SCANS_PER_FRAME; sy++) {
						long key = SectionPos.asLong(cx, sy, cz);
						if (CACHE.containsKey(key)) continue;
						int idx = level.getSectionIndexFromSectionY(sy);
						if (idx < 0 || idx >= sections.length) continue;
						CachedSection cs = new CachedSection(cx, sy, cz);
						scanSection(level, chunk, sections, idx, cs, underPlants, underSnow);
						CACHE.put(key, cs);
						scanned++;
					}
				}
			}
		}

		// Slow fallback for anything that never marked a section dirty: walk the whole cache, a few sections per frame
		if (REFRESH_QUEUE.isEmpty()) REFRESH_QUEUE.addAll(CACHE.keySet());
		for (int i = 0; i < MAX_REFRESH_PER_FRAME && !REFRESH_QUEUE.isEmpty(); i++) {
			rescan(level, REFRESH_QUEUE.poll(), underPlants, underSnow);
		}
	}

	private static void rescanDirty(ClientLevel level, Set<Long> dirty, long deadline, boolean underPlants, boolean underSnow) {
		Iterator<Long> it = dirty.iterator();
		while (it.hasNext()) {
			long key = it.next();
			it.remove(); // before scanning: a change that lands during the scan queues the section again
			if (rescan(level, key, underPlants, underSnow) && System.nanoTime() >= deadline) break;
		}
	}

	/** Rescans one cached section; false if it was not cached (the missing-section pass picks it up later). */
	private static boolean rescan(ClientLevel level, long key, boolean underPlants, boolean underSnow) {
		CachedSection cs = CACHE.get(key);
		if (cs == null) return false;
		LevelChunk chunk = (LevelChunk) level.getChunk(cs.sx, cs.sz, ChunkStatus.FULL, false);
		if (chunk == null) {
			CACHE.remove(key);
			return false;
		}
		LevelChunkSection[] sections = chunk.getSections();
		int idx = level.getSectionIndexFromSectionY(cs.sy);
		if (idx < 0 || idx >= sections.length) return false;
		scanSection(level, chunk, sections, idx, cs, underPlants, underSnow);
		return true;
	}

	private static void scanSection(ClientLevel level, LevelChunk chunk, LevelChunkSection[] sections, int idx,
			CachedSection cs, boolean underPlants, boolean underSnow) {
		LevelChunkSection sec = sections[idx];
		if (sec == null || sec.hasOnlyAir() || !sec.maybeHas(s -> s.is(Blocks.GRASS_BLOCK))) {
			cs.count = 0;
			cs.local = EMPTY_SHORTS;
			cs.edge = EMPTY_BYTES;
			cs.packed = EMPTY_INTS;
			return;
		}
		int n = 0;
		int minX = cs.minX, minY = cs.minY, minZ = cs.minZ;
		LevelChunkSection aboveSec = idx + 1 < sections.length ? sections[idx + 1] : null;
		for (int ly = 0; ly < 16; ly++) {
			int wy = minY + ly;
			for (int lz = 0; lz < 16; lz++) {
				int wz = minZ + lz;
				for (int lx = 0; lx < 16; lx++) {
					BlockState st = sec.getBlockState(lx, ly, lz);
					if (!st.is(Blocks.GRASS_BLOCK)) continue;
					if (!underSnow && st.hasProperty(GrassBlock.SNOWY) && st.getValue(GrassBlock.SNOWY)) continue;
					BlockState above;
					if (ly < 15) {
						above = sec.getBlockState(lx, ly + 1, lz);
					} else if (aboveSec != null && !aboveSec.hasOnlyAir()) {
						above = aboveSec.getBlockState(lx, 0, lz);
					} else {
						above = Blocks.AIR.defaultBlockState();
					}
					if (!above.isAir()) {
						if (!underPlants) continue;
						if (above.isSolidRender() || !above.getFluidState().isEmpty() || above.is(Blocks.SNOW) || above.is(Blocks.SNOW_BLOCK)) continue;
						TMP_ABOVE.set(minX + lx, wy + 1, wz);
						if (above.isCollisionShapeFullBlock(level, TMP_ABOVE)) continue;
					}
					TMP_POS.set(minX + lx, wy, wz);
					TMP_ABOVE.set(minX + lx, wy + 1, wz);
					int rgb = BiomeColors.getAverageGrassColor(level, TMP_POS) & 0xFFFFFF;
					int sky = level.getBrightness(LightLayer.SKY, TMP_ABOVE) & 15;
					int blk = level.getBrightness(LightLayer.BLOCK, TMP_ABOVE) & 15;
					int adjPacked = countAdjacentGrass(level, sec, minX, wy, minZ, lx, ly, lz);
					int adj = adjPacked & 15;
					int edgeMask = (adjPacked >> 4) & 15;
					SCAN_AO[n] = (byte) cornerAo(level, minX + lx, wy + 1, minZ + lz);
					SCAN_LOCAL[n] = (short) (lx | (ly << 4) | (lz << 8) | (adj << 12));
					SCAN_EDGE[n] = (byte) (edgeMask | (plantNear(level, minX + lx, wy, minZ + lz) << 4));
					// BiomeColors returns 0xRRGGBB; shader expects R in bits 0..7, G in 8..15, B in 16..23
					int r = (rgb >> 16) & 255, g = (rgb >> 8) & 255, b = rgb & 255;
					SCAN_PACKED[n] = r | (g << 8) | (b << 16) | (sky << 24) | (blk << 28);
					n++;
				}
			}
		}
		cs.count = n;
		if (n == 0) {
			cs.local = EMPTY_SHORTS;
			cs.edge = EMPTY_BYTES;
			cs.packed = EMPTY_INTS;
		} else {
			cs.local = Arrays.copyOf(SCAN_LOCAL, n);
			cs.edge = Arrays.copyOf(SCAN_EDGE, n);
			cs.ao = Arrays.copyOf(SCAN_AO, n);
			cs.packed = Arrays.copyOf(SCAN_PACKED, n);
		}
	}

	/** 2 when short or tall grass grows on this block, 1 when it grows right beside it, else 0. */
	/**
	 * How many of the three blocks above each top corner hide it, as vanilla's smooth lighting counts them: 0..3, two bits
	 * per corner in the order (-X,-Z), (+X,-Z), (-X,+Z), (+X,+Z).
	 */
	private static int cornerAo(ClientLevel level, int x, int y, int z) {
		int out = 0;
		for (int c = 0; c < 4; c++) {
			int dx = (c & 1) == 0 ? -1 : 1, dz = (c & 2) == 0 ? -1 : 1;
			int a = occludes(level, x + dx, y, z), b = occludes(level, x, y, z + dz);
			int hidden = a + b == 2 ? 3 : a + b + occludes(level, x + dx, y, z + dz);
			out |= hidden << (c * 2);
		}
		return out;
	}

	private static int occludes(ClientLevel level, int x, int y, int z) {
		BlockState s = level.getBlockState(TMP_ABOVE.set(x, y, z));
		return s.canOcclude() && s.isCollisionShapeFullBlock(level, TMP_ABOVE) ? 1 : 0;
	}

	/** The corner byte spread over the y word's free bits: 14..15 and 18..23. */
	private static int aoBits(byte ao) {
		return ((ao & 3) << 14) | (((ao & 0xFF) >> 2) << 18);
	}

	private static int plantNear(ClientLevel level, int x, int y, int z) {
		if (isPlant(level, x, y + 1, z)) return 2;
		for (int dz = -1; dz <= 1; dz++) {
			for (int dx = -1; dx <= 1; dx++) {
				if ((dx != 0 || dz != 0) && isPlant(level, x + dx, y + 1, z + dz)) return 1;
			}
		}
		return 0;
	}

	private static boolean isPlant(ClientLevel level, int x, int y, int z) {
		BlockState s = level.getBlockState(TMP_ABOVE.set(x, y, z));
		return s.is(Blocks.SHORT_GRASS) || s.is(Blocks.TALL_GRASS);
	}

	/**
	 * Counts 8-connected horizontal neighbors (same y, or +/-1 for gentle hills) that are grass blocks (bits 0..3: 0..8),
	 * and builds a 4-bit cardinal same-Y grass connection mask (bits 4..7: -X, +X, -Z, +Z) so blades only leave edge
	 * padding next to non-grass blocks or drop-offs.
	 */
	private static int countAdjacentGrass(ClientLevel level, LevelChunkSection sec, int minX, int wy, int minZ, int lx, int ly, int lz) {
		int count = 0;
		int edgeMask = 0;
		for (int dz = -1; dz <= 1; dz++) {
			int nlz = lz + dz;
			for (int dx = -1; dx <= 1; dx++) {
				if (dx == 0 && dz == 0) continue;
				int nlx = lx + dx;
				int cardBit = (dx == -1 && dz == 0) ? 1 : (dx == 1 && dz == 0) ? 2 : (dx == 0 && dz == -1) ? 4 : (dx == 0 && dz == 1) ? 8 : 0;
				if (nlx >= 0 && nlx < 16 && nlz >= 0 && nlz < 16) {
					if (sec.getBlockState(nlx, ly, nlz).is(Blocks.GRASS_BLOCK)) {
						count++;
						edgeMask |= cardBit;
						continue;
					}
					if (ly > 0 && sec.getBlockState(nlx, ly - 1, nlz).is(Blocks.GRASS_BLOCK)) {
						count++;
						continue;
					}
					if (ly < 15 && sec.getBlockState(nlx, ly + 1, nlz).is(Blocks.GRASS_BLOCK)) {
						count++;
						continue;
					}
					if (ly == 0 || ly == 15) {
						TMP_ABOVE.set(minX + nlx, wy + (ly == 0 ? -1 : 1), minZ + nlz);
						if (level.getBlockState(TMP_ABOVE).is(Blocks.GRASS_BLOCK)) count++;
					}
				} else {
					int nwx = minX + nlx, nwz = minZ + nlz;
					TMP_ABOVE.set(nwx, wy, nwz);
					if (level.getBlockState(TMP_ABOVE).is(Blocks.GRASS_BLOCK)) {
						count++;
						edgeMask |= cardBit;
						continue;
					}
					TMP_ABOVE.set(nwx, wy - 1, nwz);
					if (level.getBlockState(TMP_ABOVE).is(Blocks.GRASS_BLOCK)) { count++; continue; }
					TMP_ABOVE.set(nwx, wy + 1, nwz);
					if (level.getBlockState(TMP_ABOVE).is(Blocks.GRASS_BLOCK)) count++;
				}
			}
		}
		return count | (edgeMask << 4);
	}

	private static void extractFrustumPlanes(Matrix4f vp) {
		VP.set(vp);
		// Gribb-Hartmann extraction for clip space z in [0, 1] (reversed Z)
		float m00 = VP.m00(), m10 = VP.m10(), m20 = VP.m20(), m30 = VP.m30();
		float m01 = VP.m01(), m11 = VP.m11(), m21 = VP.m21(), m31 = VP.m31();
		float m02 = VP.m02(), m12 = VP.m12(), m22 = VP.m22(), m32 = VP.m32();
		float m03 = VP.m03(), m13 = VP.m13(), m23 = VP.m23(), m33 = VP.m33();
		setPlane(0, m03 + m00, m13 + m10, m23 + m20, m33 + m30); // left
		setPlane(1, m03 - m00, m13 - m10, m23 - m20, m33 - m30); // right
		setPlane(2, m03 + m01, m13 + m11, m23 + m21, m33 + m31); // bottom
		setPlane(3, m03 - m01, m13 - m11, m23 - m21, m33 - m31); // top
		setPlane(4, m02, m12, m22, m32);                         // far (z >= 0)
		setPlane(5, m03 - m02, m13 - m12, m23 - m22, m33 - m32); // near (z <= w)
	}

	private static void setPlane(int idx, float nx, float ny, float nz, float d) {
		float inv = 1f / Math.max(1e-6f, (float) Math.sqrt(nx * nx + ny * ny + nz * nz));
		int o = idx * 4;
		PLANES[o] = nx * inv;
		PLANES[o + 1] = ny * inv;
		PLANES[o + 2] = nz * inv;
		PLANES[o + 3] = d * inv;
	}

	private static boolean sphereInFrustum(float x, float y, float z, float r) {
		for (int i = 0; i < 24; i += 4) {
			if (PLANES[i] * x + PLANES[i + 1] * y + PLANES[i + 2] * z + PLANES[i + 3] < -r) return false;
		}
		return true;
	}
}
