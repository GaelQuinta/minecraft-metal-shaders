package mcopt.metal.shade;

import java.lang.ref.WeakReference;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.Map;
import mcopt.metal.MetalBridge;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.BiomeColors;
import net.minecraft.core.BlockPos;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.DoublePlantBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.DoubleBlockHalf;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import org.joml.Matrix4f;
import org.joml.Vector4f;
import org.lwjgl.system.MemoryUtil;

/**
 * 3D short and tall grass (plants.metal, mcgrass.m): the meshes of {@link ShadePlantMesh} drawn in place of the
 * vanilla short_grass and tall_grass cross models, which the meshers leave out while this is on ({@link #hides}).
 * Ferns and flowers keep their vanilla models.
 */
public final class ShadePlants {
	public static final String KEY = "mcopt.shade.plants";
	static final String[] SHORT_NAMES = {"bluegrass", "fescue", "crabgrass", "bunnytail", "sedge", "ryegrass", "quaking"};
	static final String[] TALL_NAMES = {"meadow", "feather", "pampas", "foxtail", "switchgrass", "oats", "cattail"};
	// ideal temperature, ideal humidity, how common; in species order (tall, then short)
	private static final float[][] BIOME = {
		{.5f, .55f, 1}, {.7f, .2f, .7f}, {.8f, .45f, .07f}, {.6f, .45f, .6f}, {.6f, .6f, .5f}, {.65f, .4f, .6f}, {.55f, .95f, .5f},
		{.35f, .55f, 1}, {.3f, .25f, .8f}, {.75f, .3f, .4f}, {.8f, .3f, .15f}, {.4f, .85f, .7f}, {.45f, .6f, 1}, {.4f, .4f, .2f}};
	private static final int BUCKETS = ShadePlantMesh.LODS * ShadePlantMesh.SPECIES * ShadePlantMesh.VARIANTS;

	private static final class Section {
		final int sx, sy, sz;
		int count;
		/** lx, ly, lz, species | variant << 8, packed colour and light. */
		int[] data = EMPTY;

		Section(int sx, int sy, int sz) {
			this.sx = sx;
			this.sy = sy;
			this.sz = sz;
		}
	}

	private static final int[] EMPTY = new int[0];
	private static final Map<Long, Section> CACHE = new HashMap<>();
	private static final ArrayList<Long> ORDER = new ArrayList<>();
	private static int refreshCursor, nearCursor;
	private static WeakReference<ClientLevel> cachedLevel = new WeakReference<>(null);
	private static String scanKey = "", meshKey = "";
	private static ShadePlantMesh.Mesh mesh;
	private static int[] texels;
	private static long state;
	private static boolean failed;
	private static volatile boolean hidden;

	private static final int[] counts = new int[BUCKETS];
	private static final int[] draws = new int[BUCKETS * 4];
	private static int[] picked = new int[8192 * 5];
	private static ByteBuffer instances, drawBuf;
	private static ByteBuffer params;
	private static final BlockPos.MutableBlockPos POS = new BlockPos.MutableBlockPos();

	private ShadePlants() {
	}

	public static boolean enabled() {
		return Shade.ENABLED && Live.b(KEY, false);
	}

	/** Mesher threads: leave this block's vanilla model out. */
	public static boolean hides(BlockState s) {
		return hidden && (s.is(Blocks.SHORT_GRASS) || s.is(Blocks.TALL_GRASS));
	}

	/**
	 * Once a frame: whether meshes built from now on leave the vanilla models out. It deliberately does not reload the
	 * chunks: this runs at the head of LevelRenderer.render, where mc.execute runs inline, and allChanged() there drops
	 * section buffers the frame is about to draw. F3+A rebuilds them safely.
	 */
	static void sync() {
		hidden = enabled() && !failed;
	}

	private static void fail(String why) {
		failed = true;
		System.out.println("[mcopt] shade: 3D plants disabled: " + why);
	}

	private static boolean ensureInit(int seed, float density, float droop) {
		try {
			if (state == 0) {
				long s = ShadeNative.plantsNew(ShadeBindings.ctx());
				if (s == 0) {
					fail("no state");
					return false;
				}
				ByteBuffer src = MemoryUtil.memUTF8(ShadeMsl.plants());
				ByteBuffer err = MemoryUtil.memCalloc(4096);
				try {
					if (ShadeNative.plantsInit(s, ShadeBindings.ctx(), MemoryUtil.memAddress(src), ShadeConfig.HDR_FORMAT,
							MemoryUtil.memAddress(err), 4096) != 0) {
						fail(MemoryUtil.memUTF8(err));
						return false;
					}
				} finally {
					MemoryUtil.memFree(src);
					MemoryUtil.memFree(err);
				}
				state = s;
				instances = MemoryUtil.memAlloc(65536 * 16).order(ByteOrder.nativeOrder());
				drawBuf = MemoryUtil.memAlloc(BUCKETS * 16).order(ByteOrder.nativeOrder());
				params = MemoryUtil.memAlloc(48).order(ByteOrder.nativeOrder());
			}
			int blockTexels = switch (pixelSize()) { case "32" -> 32; case "16" -> 16; default -> 0; };
			String key = seed + "/" + density + "/" + droop + "/" + blockTexels;
			if (!key.equals(meshKey)) {
				mesh = ShadePlantMesh.build(seed, density, droop, blockTexels);
				if (texels == null) texels = ShadePlantMesh.textures();
				int vints = mesh.count * ShadePlantMesh.VERTEX_INTS;
				ByteBuffer v = MemoryUtil.memAlloc(vints * 4).order(ByteOrder.nativeOrder());
				ByteBuffer t = MemoryUtil.memAlloc(texels.length * 4).order(ByteOrder.nativeOrder());
				try {
					v.asIntBuffer().put(mesh.verts, 0, vints);
					t.asIntBuffer().put(texels);
					if (ShadeNative.plantsAssets(state, ShadeBindings.ctx(), MemoryUtil.memAddress(v), vints * 4,
							MemoryUtil.memAddress(t), texels.length * 4) != 0) {
						fail("buffers");
						return false;
					}
				} finally {
					MemoryUtil.memFree(v);
					MemoryUtil.memFree(t);
				}
				meshKey = key;
			}
			return true;
		} catch (Throwable e) {
			fail(e.toString());
			e.printStackTrace();
			return false;
		}
	}

	/** ShadePost.opaqueAo(), after the opaque terrain. */
	static void render(Object encoder, long enc, long color, long depth, int liveW, int liveH, ShadeFrame f) {
		if (!enabled() || failed || color == 0 || depth == 0 || liveW <= 0 || liveH <= 0) return;
		ClientLevel level = Minecraft.getInstance().level;
		if (level == null) return;
		int seed = Live.i(KEY + ".seed", 1);
		float density = Live.f(KEY + ".density", 0.7f, 0.2f, 1.8f);
		float droop = Live.f(KEY + ".droop", 1f, 0f, 2f);
		if (!ensureInit(seed, density, droop)) return;

		boolean simple = Live.b(KEY + ".simple", false);
		String shortPick = Live.s(KEY + ".shortType", "auto"), tallPick = Live.s(KEY + ".tallType", "auto");
		String key = seed + "/" + simple + "/" + shortPick + "/" + tallPick;
		if (cachedLevel.get() != level || !key.equals(scanKey)) {
			CACHE.clear();
			ORDER.clear();
			cachedLevel = new WeakReference<>(level);
			scanKey = key;
		}
		float far = Live.f(KEY + ".distance", 80f, 16f, 128f);
		int maxPlants = Math.clamp(Live.i(KEY + ".maxPlants", 16384), 1024, 65536);
		float detailScale = Live.f(KEY + ".detailDistance", 1f, 0.25f, 3f);
		String detail = Live.s(KEY + ".detail", "auto");
		int forced = switch (detail) {
			case "near" -> 0;
			case "mid" -> 1;
			case "far" -> 2;
			default -> -1;
		};

		int cx = (int) Math.floor(f.cameraX), cy = (int) Math.floor(f.cameraY), cz = (int) Math.floor(f.cameraZ);
		scan(level, cx >> 4, cy >> 4, cz >> 4, (int) Math.ceil(far / 16f), seed, simple, shortPick, tallPick);

		// pick the visible plants, then counting-sort them by (detail, species, variant): nearest detail first
		java.util.Arrays.fill(counts, 0);
		int n = 0;
		Matrix4f vp = f.viewProj;
		Vector4f c = new Vector4f();
		for (Section s : CACHE.values()) {
			if (s.count == 0) continue;
			double mx = (s.sx << 4) + 8 - f.cameraX, my = (s.sy << 4) + 8 - f.cameraY, mz = (s.sz << 4) + 8 - f.cameraZ;
			if (Math.hypot(mx, mz) > far + 12) continue;
			// behind the camera, or wholly off one side (with the section's radius as margin)
			c.set((float) mx, (float) my, (float) mz, 1f).mul(vp);
			float margin = 16f * Math.max(1f, Math.max(Math.abs(vp.m00()) + Math.abs(vp.m10()) + Math.abs(vp.m20()),
				Math.abs(vp.m01()) + Math.abs(vp.m11()) + Math.abs(vp.m21())));
			if (c.w < -16f || Math.abs(c.x) > c.w + margin + 16f || Math.abs(c.y) > c.w + margin + 16f) continue;
			for (int i = 0; i < s.count; i++) {
				int o = i * 5;
				int x = (s.sx << 4) + s.data[o], y = (s.sy << 4) + s.data[o + 1], z = (s.sz << 4) + s.data[o + 2];
				double dist = Math.hypot(x + .5 - f.cameraX, z + .5 - f.cameraZ);
				if (dist > far) continue;
				int lod = forced >= 0 ? forced : dist < 14 * detailScale ? 0 : dist < 28 * detailScale ? 1 : dist < 44 * detailScale ? 2 : 3;
				int sv = s.data[o + 3];
				int bucket = (lod * ShadePlantMesh.SPECIES + (sv & 255)) * ShadePlantMesh.VARIANTS + (sv >> 8 & 255);
				if ((n + 1) * 5 > picked.length) picked = java.util.Arrays.copyOf(picked, picked.length * 2);
				int q = n * 5;
				picked[q] = x - cx;
				picked[q + 1] = (y - cy & 0xFFFF) | (sv >> 16) << 16; // shader unpacks y and the neighbour mask
				picked[q + 2] = z - cz;
				picked[q + 3] = s.data[o + 4];
				picked[q + 4] = bucket;
				counts[bucket]++;
				n++;
			}
		}
		if (n == 0) return;
		int total = 0, drawCount = 0;
		drawBuf.clear();
		for (int b = 0; b < BUCKETS; b++) {
			int count = Math.min(counts[b], maxPlants - total);
			int lod = b / (ShadePlantMesh.SPECIES * ShadePlantMesh.VARIANTS);
			int rest = b - lod * ShadePlantMesh.SPECIES * ShadePlantMesh.VARIANTS;
			int at = (rest / ShadePlantMesh.VARIANTS) * ShadePlantMesh.VARIANTS * ShadePlantMesh.LODS
				+ (rest % ShadePlantMesh.VARIANTS) * ShadePlantMesh.LODS + lod;
			draws[b * 4] = total; // next free slot while filling
			draws[b * 4 + 1] = total + count; // one past the last
			if (count > 0) {
				drawBuf.putInt(mesh.start[at]).putInt(mesh.len[at]).putInt(total).putInt(count);
				drawCount++;
				total += count;
			}
		}
		drawBuf.flip(); // memAddress() is the buffer's position: without this, native reads garbage draw counts past the data
		for (int i = 0; i < n; i++) {
			int q = i * 5, b = picked[q + 4];
			int slot = draws[b * 4];
			if (slot >= draws[b * 4 + 1]) continue;
			draws[b * 4] = slot + 1;
			instances.putInt(slot * 16, picked[q]).putInt(slot * 16 + 4, picked[q + 1]).putInt(slot * 16 + 8, picked[q + 2])
				.putInt(slot * 16 + 12, picked[q + 3]);
		}

		String size = pixelSize();
		int flags = (Live.b(KEY + ".shadows", true) ? 1 : 0) | (size.equals("fine") ? 2 : 0)
				| (size.equals("32") || size.equals("16") ? 4 : 0);
		params.clear();
		params.putFloat(Live.f(KEY + ".height", 1f, 0.5f, 1.4f)).putFloat(Live.f(KEY + ".wind", 1f, 0f, 3f))
			.putFloat(Live.f(KEY + ".push", 1f, 0f, 3f)).putFloat(Live.b(KEY + ".deform", true) ? 1f : 0f);
		params.putFloat(Live.f(KEY + ".dryness", 0f, 0f, 1f)).putFloat(Live.f(KEY + ".biomeTint", 1f, 0f, 1f))
			.putFloat(Live.f(KEY + ".backlight", 1f, 0f, 2.5f)).putFloat(flags);
		params.putFloat(far).putFloat(far * 0.85f).putFloat(Live.f(KEY + ".brightness", 1f, 0.3f, 2f))
			.putFloat((float) ((System.nanoTime() % 3_600_000_000_000L) / 1e9));
		params.flip();

		if (ShadeNative.plantsDraw(state, enc, color, depth, liveW, liveH, MemoryUtil.memAddress(params), 48,
				ShadeFoliage.swayAddress(ShadeFoliage.PLANTS), ShadeFoliage.swayBytes(), MemoryUtil.memAddress(instances), total * 16,
				MemoryUtil.memAddress(drawBuf), drawCount) != 0)
			MetalBridge.restorePass(encoder);
	}

	/** Cheap sections (no grass in the palette) barely count; a full 16^3 walk costs one of 8 per frame. */
	private static void scan(ClientLevel level, int camX, int camY, int camZ, int rad, int seed, boolean simple, String shortPick, String tallPick) {
		int yLo = Math.max(level.getMinSectionY(), camY - 4), yHi = Math.min(level.getMaxSectionY(), camY + 3);
		if (CACHE.entrySet().removeIf(e -> {
			Section s = e.getValue();
			return Math.abs(s.sx - camX) > rad + 1 || Math.abs(s.sz - camZ) > rad + 1 || s.sy < yLo - 1 || s.sy > yHi + 1;
		})) ORDER.retainAll(CACHE.keySet());

		java.util.Iterator<Long> dirty = DIRTY.iterator();
		for (int i = 0; i < 32 && dirty.hasNext(); i++) {
			long key = dirty.next();
			dirty.remove();
			refresh(level, key, seed, simple, shortPick, tallPick);
		}

		int full = 8, cheap = 256;
		for (int r = 0; r <= rad && full > 0 && cheap > 0; r++) {
			for (int dz = -r; dz <= r && full > 0 && cheap > 0; dz++) {
				for (int dx = -r; dx <= r && full > 0 && cheap > 0; dx += r == 0 || Math.abs(dz) == r ? 1 : 2 * r) {
					int x = camX + dx, z = camZ + dz;
					if (!(level.getChunk(x, z, ChunkStatus.FULL, false) instanceof LevelChunk chunk)) continue;
					for (int y = yLo; y <= yHi && full > 0; y++) {
						long key = SectionPos.asLong(x, y, z);
						if (CACHE.containsKey(key)) continue;
						Section s = new Section(x, y, z);
						if (scanSection(level, chunk, s, seed, simple, shortPick, tallPick)) full--;
						else cheap--;
						CACHE.put(key, s);
						ORDER.add(key);
					}
				}
			}
		}
		// refresh so broken and placed grass shows up: the 27 sections around the camera quickly, the rest round-robin
		for (int i = 0; i < 4; i++) {
			int k = nearCursor = (nearCursor + 1) % 27;
			refresh(level, SectionPos.asLong(camX + k % 3 - 1, camY + k / 3 % 3 - 1, camZ + k / 9 - 1), seed, simple, shortPick, tallPick);
		}
		for (int i = 0; i < 4 && !ORDER.isEmpty(); i++) {
			refreshCursor = (refreshCursor + 1) % ORDER.size();
			refresh(level, ORDER.get(refreshCursor), seed, simple, shortPick, tallPick);
		}
	}

	private static void refresh(ClientLevel level, long key, int seed, boolean simple, String shortPick, String tallPick) {
		Section s = CACHE.get(key);
		if (s != null && level.getChunk(s.sx, s.sz, ChunkStatus.FULL, false) instanceof LevelChunk chunk)
			scanSection(level, chunk, s, seed, simple, shortPick, tallPick);
	}

	private static final int[] SCAN = new int[4096 * 5];

	private static boolean scanSection(ClientLevel level, LevelChunk chunk, Section s, int seed, boolean simple, String shortPick, String tallPick) {
		int idx = level.getSectionIndexFromSectionY(s.sy);
		LevelChunkSection[] sections = chunk.getSections();
		LevelChunkSection sec = idx >= 0 && idx < sections.length ? sections[idx] : null;
		if (sec == null || sec.hasOnlyAir() || !sec.maybeHas(b -> b.is(Blocks.SHORT_GRASS) || b.is(Blocks.TALL_GRASS))) {
			s.count = 0;
			s.data = EMPTY;
			return false;
		}
		int n = 0;
		for (int ly = 0; ly < 16; ly++) {
			for (int lz = 0; lz < 16; lz++) {
				for (int lx = 0; lx < 16; lx++) {
					BlockState st = sec.getBlockState(lx, ly, lz);
					boolean tall = st.is(Blocks.TALL_GRASS);
					if (!tall && !st.is(Blocks.SHORT_GRASS)) continue;
					if (tall && st.getValue(DoublePlantBlock.HALF) != DoubleBlockHalf.LOWER) continue;
					int wx = (s.sx << 4) + lx, wy = (s.sy << 4) + ly, wz = (s.sz << 4) + lz;
					POS.set(wx, wy, wz);
					int species = simple ? (tall ? ShadePlantMesh.BLADES_TALL : ShadePlantMesh.BLADES_SHORT)
						: species(level, tall, tall ? tallPick : shortPick, seed, wx, wz);
					int rgb = BiomeColors.getAverageGrassColor(level, POS) & 0xFFFFFF;
					int sky = level.getBrightness(LightLayer.SKY, POS) & 15, block = level.getBrightness(LightLayer.BLOCK, POS) & 15;
					int o = n * 5;
					SCAN[o] = lx;
					SCAN[o + 1] = ly;
					SCAN[o + 2] = lz;
					SCAN[o + 3] = species | Math.floorMod(hash(wx, wz, seed + 1), ShadePlantMesh.VARIANTS) << 8
						| neighbours(level, wx, wy, wz) << 16;
					POS.set(wx, wy, wz);
					SCAN[o + 4] = (rgb >> 16 & 255) | (rgb & 0xFF00) | (rgb & 255) << 16 | sky << 24 | block << 28;
					n++;
				}
			}
		}
		s.count = n;
		s.data = n == 0 ? EMPTY : java.util.Arrays.copyOf(SCAN, n * 5);
		return true;
	}

	/** Which sides (-X, +X, -Z, +Z) also grow short or tall grass: the plant spreads out to those edges. */
	private static int neighbours(ClientLevel level, int x, int y, int z) {
		int mask = 0;
		int[][] sides = {{-1, 0}, {1, 0}, {0, -1}, {0, 1}};
		for (int i = 0; i < 4; i++) {
			BlockState s = level.getBlockState(POS.set(x + sides[i][0], y, z + sides[i][1]));
			if (s.is(Blocks.SHORT_GRASS) || s.is(Blocks.TALL_GRASS)) mask |= 1 << i;
		}
		return mask;
	}

	/** Sections vanilla marked dirty: rescanned next frame so plants and their spread follow edits at once. */
	private static final java.util.Set<Long> DIRTY = java.util.concurrent.ConcurrentHashMap.newKeySet();

	public static void sectionDirty(int sx, int sy, int sz) {
		if (enabled()) DIRTY.add(SectionPos.asLong(sx, sy, sz));
	}

	/** smooth, fine (the small textures), 32 or 16 (texels per block). The old on/off pixel switch is the fallback. */
	private static String pixelSize() {
		return Live.s(KEY + ".pixelSize", Live.b(KEY + ".pixel", true) ? "fine" : "smooth");
	}

	private static int hash(int x, int z, int salt) {
		int h = x * 73856093 ^ z * 83492791 ^ salt * 19349663;
		h = (h ^ h >>> 15) * 0x2C1B3C6D;
		h = (h ^ h >>> 12) * 0x297A2D39;
		return h ^ h >>> 15;
	}

	/** The fixed species, or by biome: one main species per 3 x 3 patch with 15 % strays, as the lab's meadow. */
	private static int species(ClientLevel level, boolean tall, String pick, int seed, int x, int z) {
		String[] names = tall ? TALL_NAMES : SHORT_NAMES;
		int first = tall ? ShadePlantMesh.TALL : ShadePlantMesh.SHORT;
		for (int i = 0; i < names.length; i++) if (names[i].equals(pick)) return first + i;
		Biome biome = level.getBiome(POS).value();
		float t = biome.getBaseTemperature();
		float temp = Math.clamp(0.5f + (t - 0.7f) * 0.6f, 0f, 1f);
		float hum = !biome.hasPrecipitation() ? 0.15f : t >= 0.9f ? 0.9f : t >= 0.75f ? 0.55f : t < 0.2f ? 0.45f : 0.6f;
		double[] w = new double[names.length];
		double sum = 0;
		for (int i = 0; i < names.length; i++) {
			float[] b = BIOME[first + i];
			w[i] = b[2] * Math.exp(-((temp - b[0]) * (temp - b[0]) + (hum - b[1]) * (hum - b[1])) / .06) + 1e-9;
			sum += w[i];
		}
		boolean stray = Math.floorMod(hash(x, z, seed + 2), 100) < 15;
		int h = stray ? hash(x, z, seed + 3) : hash(Math.floorDiv(x + (Math.floorDiv(z, 2) & 1), 3), Math.floorDiv(z, 3), seed + (tall ? 4 : 5));
		double u = (h & 0x7FFFFFFF) / (double) Integer.MAX_VALUE * sum;
		for (int i = 0; i < names.length; i++) if ((u -= w[i]) <= 0) return first + i;
		return first;
	}
}
