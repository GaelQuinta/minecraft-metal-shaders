// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemoryLayout;
import java.lang.invoke.MethodHandle;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.IntBuffer;
import java.util.Arrays;
import java.util.Comparator;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.Map;
import mcopt.metal.MetalBridge;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.world.level.block.LeavesBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import net.minecraft.world.level.levelgen.Heightmap;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.system.MemoryStack;
import static java.lang.foreign.ValueLayout.*;

/**
 * A bounded, loaded-world-only exterior shell. Chunk reads stay on the client thread.
 * One immutable 2x2 material/exact-height snapshot goes to a separate native build queue.
 */
final class ShadeFarGi {
	static final String OPTION = "mcopt.shade.ptgi.distantTerrain";
	private static final int SPAN = 24, SIDE = SPAN * 8, CELL_WORDS = 17, CHUNK_WORDS = 8 * 8 * CELL_WORDS;
	private static final Integer[] ORDER = new Integer[SPAN * SPAN];
	private static final Map<Long, Chunk> chunks = new HashMap<>();
	private static final BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
	private static final ByteBuffer material =
		ByteBuffer.allocate(ShadeGiMaterials.STRIDE).order(ByteOrder.LITTLE_ENDIAN);
	private static final byte[] emptyMaterial = new byte[ShadeGiMaterials.STRIDE];
	private static final class Color {
		int top, wall, emission;
	}
	private static final Map<BlockState, Color> untinted = new IdentityHashMap<>();
	private static final Color scratch = new Color();
	private static final int[] emptyRow = new int[8 * CELL_WORDS];
	private static long state, revision, submitted, activeRevision, earliestValid, nextPublish;
	private static int x0, z0, cursor;
	private static boolean positioned, ready, failed, bound;
	private static float lastStrength, lastPbr;
	private static int lastLamps;
	private static int pbrRevision;
	private static ByteBuffer staging;
	private static IntBuffer words;
	private static Object modelSet;
	private static int observed;
	private static long captures, scanNanos, peakNanos;
	private static final boolean STATS = Boolean.getBoolean("mcopt.shade.ptgi.distantStats");
	private static long enabledAt, submittedAt, editsAtSubmit;
	private static boolean firstPublish;

	static {
		for (int i = 0; i < ORDER.length; i++)
			ORDER[i] = i;
		Arrays.sort(ORDER, Comparator.comparingInt(i -> {
			int x = 2 * (i % SPAN) - SPAN + 1, z = 2 * (i / SPAN) - SPAN + 1;
			return x * x + z * z;
		}));
	}
	private static final class Chunk {
		LevelChunk source;
		int[] data;
		boolean dirty;
		int lowest;
		long changedAt;
	}
	private static final class Native {
		static MethodHandle function(String name, MemoryLayout r, MemoryLayout... args) {
			return Linker.nativeLinker().downcallHandle(MetalBridge.library().find(name).orElseThrow(),
														FunctionDescriptor.of(r, args));
		}
		static final MethodHandle
			NEW = function("mc_fargi_new", JAVA_LONG, JAVA_LONG),
			SUBMIT = function("mc_fargi_submit", JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_LONG),
			POLL = function("mc_fargi_poll", JAVA_INT, JAVA_LONG),
			SET = function("mc_gipixel_set_far", JAVA_INT, JAVA_LONG, JAVA_LONG),
			STATS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_fargi_stats").orElseThrow(),
														 FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_LONG)),
			FREE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_fargi_free").orElseThrow(),
														FunctionDescriptor.ofVoid(JAVA_LONG));
	}
	private ShadeFarGi() {}
	private static long key(int x, int z) { return ((long)x << 32) | (z & 0xffffffffL); }
	private static int pack(float r, float g, float b, float scale) {
		return channel(r * scale) | (channel(g * scale) << 8) | (channel(b * scale) << 16);
	}
	private static int channel(float linear) { return Math.round(255f * (float)Math.sqrt(Math.clamp(linear, 0f, 1f))); }
	private static int rgb(int offset, float scale) {
		return pack(material.getFloat(offset), material.getFloat(offset + 4), material.getFloat(offset + 8), scale);
	}
	private static boolean surface(BlockState s) { return s.isSolidRender() || s.getBlock() instanceof LeavesBlock; }
	private static Color sampleMaterial(BlockState block, ClientLevel level, int x, int y, int z, float strength) {
		Color cached = untinted.get(block);
		if (cached != null)
			return cached;
		material.put(0, emptyMaterial);
		material.putFloat(12, block.getBlock() instanceof LeavesBlock ? 3 : 1);
		boolean constant = ShadeGiMaterials.writeFar(material, block, level, pos.set(x, y, z), strength, lastPbr);
		Color color = constant ? new Color() : scratch;
		color.top = rgb(32 + 3 * 16, 1);
		color.wall = rgb(32, 1);
		color.emission = rgb(128, .25f);
		if (constant)
			untinted.put(block, color);
		return color;
	}
	private static int[] capture(Chunk chunk, ClientLevel level, float strength) {
		long start = System.nanoTime();
		LevelChunk src = chunk.source;
		int xBase = src.getPos().getMinBlockX(), zBase = src.getPos().getMinBlockZ(), min = src.getMinY();
		int[] out = new int[CHUNK_WORDS];
		chunk.lowest = Integer.MAX_VALUE;
		for (int z = 0; z < 8; z++)
			for (int x = 0; x < 8; x++) {
				int cell = (x + z * 8) * CELL_WORDS, flags = 0;
				for (int i = 0; i < 4; i++) {
					int dx = 2 * x + (i & 1), dz = 2 * z + (i >> 1), wx = xBase + dx, wz = zBase + dz;
					int y = src.getHeight(Heightmap.Types.WORLD_SURFACE, dx, dz);
					BlockState b = src.getBlockState(pos.set(wx, y, wz));
					for (int k = 0; k < 7 && y > min && !surface(b) && b.getFluidState().isEmpty() &&
									(b.isAir() || b.canBeReplaced());
						 k++)
						b = src.getBlockState(pos.set(wx, --y, wz));
					boolean eligible = surface(b);
					if (!eligible && b.getFluidState().isEmpty()) {
						chunk.lowest = min; // A later edit can create the first surface in this column.
						continue;
					}
					int top = y + 1, bottom = y;
					if (eligible) {
						while (bottom > min && top - bottom < 16 &&
							   surface(src.getBlockState(pos.set(wx, bottom - 1, wz))))
							bottom--;
						flags |= 1 << (i + 8);
					}
					flags |= 1 << i;
					out[cell + i] = (top & 65535) | (bottom << 16);
					chunk.lowest = Math.min(chunk.lowest, bottom);
					if (eligible || b.getBlock() == net.minecraft.world.level.block.Blocks.LAVA) {
						Color color = sampleMaterial(b, level, wx, y, wz, strength);
						out[cell + 4 + i] = color.top;
						out[cell + 12 + i] = color.emission;
						BlockState under = src.getBlockState(pos.set(wx, y - 1, wz));
						if (eligible && under != b && surface(under))
							color = sampleMaterial(under, level, wx, y - 1, wz, strength);
						out[cell + 8 + i] = color.wall;
					}
				}
				out[cell + 16] = flags;
			}
		long elapsed = System.nanoTime() - start;
		captures++;
		scanNanos += elapsed;
		peakNanos = Math.max(peakNanos, elapsed);
		return out;
	}
	static synchronized void changed(int cx, int minY, int cz) {
		if (state == 0)
			return;
		Chunk c = chunks.get(key(cx, cz));
		if (c != null && minY >= c.lowest) {
			c.dirty = true;
			if (STATS && c.changedAt == 0)
				c.changedAt = System.nanoTime();
		}
	}
	static synchronized void frame(long ctx, ClientLevel level, ShadeFrame frame) {
		// The far-range preview (GiTestKey.FAR_RANGE) hands the near scene over to this one, so it brings it along.
		boolean enabled = frame.dimension == ShadeFrame.DIM_OVERWORLD && (Live.b(OPTION, false) || Live.b(GiTestKey.FAR_RANGE, false));
		if (!enabled) {
			if (state != 0 || failed)
				close();
			return;
		}
		if (failed)
			return;
		try {
			Object models = Minecraft.getInstance().getModelManager().getBlockStateModelSet();
			float strength = Live.f("mcopt.shade.ptgi.lightStrength", 1, 0, 4);
			float pbr = ShadePbr.strength("emission");
			if (modelSet != models || strength != lastStrength || pbr != lastPbr || lastLamps != ShadeGiMaterials.lampRevision ||
				pbrRevision != ShadeGiPbr.materialRevision()) {
				close();
				modelSet = models;
				lastStrength = strength;
				lastLamps = ShadeGiMaterials.lampRevision;
				lastPbr = pbr;
				pbrRevision = ShadeGiPbr.materialRevision();
			}
			if (state == 0) {
				state = (long)Native.NEW.invokeExact(ctx);
				if (state == 0)
					throw new IllegalStateException("dedicated Metal queue unavailable");
				staging = MemoryUtil.memAlloc(SIDE * SIDE * CELL_WORDS * 4).order(ByteOrder.LITTLE_ENDIAN);
				words = staging.asIntBuffer();
				enabledAt = System.nanoTime();
				firstPublish = true;
			}
			update(level, frame, strength);
		} catch (Throwable e) {
			System.err.println("[mcopt] Distant terrain GI unavailable: " + e);
			close();
			failed = true;
		}
	}
	private static void update(ClientLevel level, ShadeFrame frame, float strength) throws Throwable {
		long now = System.nanoTime();
		int result = (int)Native.POLL.invokeExact(state);
		if ((result & 8) != 0) {
			submitted = -1;
			nextPublish = now + 2_000_000_000L;
		}
		if ((result & 4) != 0) {
			activeRevision = submitted;
			if (STATS) {
				try (MemoryStack stack = MemoryStack.stackPush()) {
					var stats = stack.callocDouble(6);
					Native.STATS.invokeExact(state, MemoryUtil.memAddress(stats));
					System.out.printf(java.util.Locale.ROOT,
									  "[mcopt] Distant GI published %d chunks, %.0f triangles, %.3f MiB persistent / "
										  + "%.3f MiB transient, GPU build "
										  + "%.3f ms, CPU %.3f mean / %.3f max ms per chunk%n",
									  observed, stats.get(0), stats.get(1) / 1048576, stats.get(3) / 1048576,
									  stats.get(2), scanNanos / 1e6 / Math.max(1, captures), peakNanos / 1e6);
					long cacheBytes = observed * (long)CHUNK_WORDS * Integer.BYTES + staging.capacity();
					System.out.printf(java.util.Locale.ROOT,
						"[mcopt] Exterior allocation peak GPU %.3f MiB / CPU %.3f MiB; "
							+ "snapshot to publication %.2f ms, first %.2f ms, observed edit %.2f ms%n",
						stats.get(4)/1048576, (stats.get(5) + cacheBytes)/1048576,
						(now-submittedAt)/1e6, firstPublish ? (now-enabledAt)/1e6 : -1,
						editsAtSubmit != 0 ? (now-editsAtSubmit)/1e6 : -1);
					firstPublish = false;
				}
			}
		}
		int cx = ((int)Math.floor(frame.cameraX) >> 5) * 2 - SPAN / 2,
			cz = ((int)Math.floor(frame.cameraZ) >> 5) * 2 - SPAN / 2;
		if (!positioned || cx != x0 || cz != z0) {
			if (!positioned || Math.abs(cx - x0) >= SPAN / 2 || Math.abs(cz - z0) >= SPAN / 2)
				earliestValid = revision + 1;
			chunks.entrySet().removeIf(entry -> {
				int x = (int)(entry.getKey() >> 32), z = entry.getKey().intValue();
				return x < cx || z < cz || x >= cx + SPAN || z >= cz + SPAN;
			});
			x0 = cx;
			z0 = cz;
			positioned = true;
			cursor = 0;
			revision++;
		}
		int refreshed = 0;
		for (int scan = 0; scan < 24 && refreshed < 3; scan++) {
			int i = ORDER[cursor];
			cursor = (cursor + 1) % ORDER.length;
			int x = x0 + i % SPAN, z = z0 + i / SPAN;
			LevelChunk src = level.getChunkSource().getChunk(x, z, ChunkStatus.FULL, false);
			long id = key(x, z);
			Chunk c = chunks.get(id);
			if (src == null) {
				if (c != null) {
					chunks.remove(id);
					earliestValid = ++revision;
				}
				continue;
			}
			if (c == null) {
				c = new Chunk();
				chunks.put(id, c);
			}
			if (c.source == src && !c.dirty)
				continue;
			c.source = src;
			c.dirty = false;
			int[] next = capture(c, level, strength);
			if (!Arrays.equals(next, c.data)) {
				c.data = next;
				revision++;
			} else {
				c.changedAt = 0;
			}
			refreshed++;
			if (System.nanoTime() - now > 750_000L)
				break;
		}
		ready = (result & 2) != 0 && activeRevision >= earliestValid;
		if ((result & 1) != 0 || revision == submitted || now < nextPublish || chunks.size() < 12)
			return;
		observed = 0;
		for (int z = 0; z < SPAN; z++)
			for (int x = 0; x < SPAN; x++) {
				Chunk c = chunks.get(key(x0 + x, z0 + z));
				int[] data = c == null ? null : c.data;
				if (data != null)
					observed++;
				for (int row = 0; row < 8; row++) {
					int to = ((z * 8 + row) * SIDE + x * 8) * CELL_WORDS;
					words.put(to, data == null ? emptyRow : data, data == null ? 0 : row * 8 * CELL_WORDS,
							  8 * CELL_WORDS);
				}
			}
		int accepted = (int)Native.SUBMIT.invokeExact(state, x0 * 16, z0 * 16, SIDE, MemoryUtil.memAddress(staging));
		if (accepted != 0) {
			if (STATS) {
				submittedAt = System.nanoTime();
				editsAtSubmit = 0;
				for (Chunk item : chunks.values()) {
					if (item.dirty || item.changedAt == 0) continue;
					if (editsAtSubmit == 0 || item.changedAt < editsAtSubmit) editsAtSubmit = item.changedAt;
					item.changedAt = 0;
				}
			}
			submitted = revision;
			nextPublish = now + (ready ? 900_000_000L : 300_000_000L);
		}
	}
	static int bind(long pixels) throws Throwable {
		if (!ready && !bound) return 0;
		int enabled = (int)Native.SET.invokeExact(pixels, ready ? state : 0L);
		bound = ready;
		return enabled;
	}
	static synchronized void close() {
		if (state != 0) {
			try {
				Native.FREE.invokeExact(state);
			} catch (Throwable e) {
				throw new IllegalStateException("Cannot release distant terrain GI", e);
			}
		}
		if (staging != null)
			MemoryUtil.memFree(staging);
		staging = null;
		words = null;
		state = 0;
		chunks.clear();
		untinted.clear();
		positioned = ready = failed = false;
		revision = submitted = activeRevision = earliestValid = nextPublish = captures = scanNanos = peakNanos = 0;
		modelSet = null;
	}
}
