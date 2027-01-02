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
package mcopt.metal.shade.terrain;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.invoke.MethodHandle;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import mcopt.metal.MetalBridge;
import mcopt.metal.shade.GiWarmUp;
import mcopt.metal.shade.Shade;
import mcopt.metal.shade.ShadeConfig;
import mcopt.metal.shade.ShadeFrame;
import mcopt.metal.shade.ShadeLean;
import mcopt.metal.shade.ShadeMsl;
import mcopt.metal.shade.ShadeQuality;
import mcopt.metal.shade.ShadeRender;
import mcopt.metal.shade.taa.ShadeTaa;
import mcopt.metal.shade.taa.TaaConfig;
import mcopt.metal.shade.water.WaterWake;

import static java.lang.foreign.ValueLayout.JAVA_INT;
import static java.lang.foreign.ValueLayout.JAVA_LONG;

/**
 * mcopt 0.3 port (v12): native shading on mcopt's own near-terrain renderer (mcopt.metal.own), which draws the world's
 * terrain itself since mcopt 0.3 (no Sodium). The hooks it calls, each one line in upstream's code behind {@link #ON}:
 * <ul>
 * <li>{@link #prefix} (OwnTerrain's constructor): what goes in front of own/terrain.metal (ShadeMsl.ownPrefix). With
 * MCOPT_SHADE its vertex stage passes the camera-relative position and the block / sky light and leaves the lightmap out, and
 * its fragment stages bind the game's uniforms above the shade globals' slots (P1, P2).</li>
 * <li>{@link #created} (right after the library is built): tells mcown.m so (mco_shade), and starts building the shaded
 * fragment stage's libraries (below) in the background.</li>
 * <li>{@link #frame} (ShadeFrameUpdater, every frame, after ShadeLean picked this frame's lean variant): hands mcown.m this
 * frame's libraries with terrain_own.metal's shade_own_fs (mco_shade_fs), one for the opaque layers and one for the
 * translucent one; own's solid, cutout and translucent draws take that stage (P2: the lighting; P3: water, glossy
 * translucents).</li>
 * <li>{@link #beforeTranslucent} (OwnTerrain.drawTranslucent): the water module's scene copy, which Sodium's terrain used to
 * trigger by switching to its translucent pipeline (MetalRenderPass.captureWater).</li>
 * <li>{@link #noUocc} (OwnFrag's per-frame configuration): with -Dmcopt.shade.ownUoccGate, its two-phase occlusion off while TAAU
 * draws the world into a smaller live sub-rect of its targets (P2's gate; since P5 the test follows the sub-rect).</li>
 * </ul>
 * The shaded stage is a library of its own per variant, built from source like the Sodium terrain's variants were (the lean
 * variants are #ifdefs throughout the modules, the water's tuned by register pressure): 12 opaque and up to 24 translucent
 * ones (ShadeLean's sets), built on a background thread from the start; a frame that needs one not built yet waits for it
 * (or builds it). A variant that fails falls back to the full one (lean bits 0), and that to own's own stages (vanilla's
 * look in the HDR frame, P1), logged once.
 */
public final class ShadeTerrain {
	/** The gate for every hook: a static final, so with shading off the hooks are dead code. */
	public static final boolean ON = Shade.ENABLED;
	/**
	 * The terrain fragment stage lights faces itself, so meshing leaves vanilla's directional face shade out (ShadeFaceShadeMixin,
	 * applied only then).
	 */
	public static final boolean LIT = true;
	private static final int TRANSLUCENT = 1 << 16;
	// Keep the inputs with queued builds. An older compile can finish after Apply without poisoning a new cache entry.
	private record Variant(int bits, ShadeQuality quality) {
		boolean current() {
			return quality.equals((bits & TRANSLUCENT) != 0 ? ShadeQuality.current() : ShadeQuality.current().opaque());
		}
	}

	private static Variant variant(boolean water, int bits, ShadeQuality quality) {
		return new Variant(bits | (water ? TRANSLUCENT : 0), water ? quality : quality.opaque());
	}

	private static int lastOpaque, lastWater;

	/** Build the visible stages before committing. Other layouts retain their normal lazy compilation. */
	public static void prepare(ShadeQuality next) {
		if (own == 0 || frames == 0) return;
		prepare(variant(false, lastOpaque, next));
		prepare(variant(true, lastWater, next));
	}

	private static void prepare(Variant key) {
		if (key.current()) return;
		Library f = LIBRARIES.get(key);
		if (f == null) {
			Library mine = new Library();
			f = LIBRARIES.putIfAbsent(key, mine);
			if (f == null) {
				compile(mine, key);
				f = mine;
			}
		}
		if (f instanceof GiLibrary g) g.run();
		if (f instanceof StageLibrary stage) stage.run();
		if (f.join() == 0) {
			LIBRARIES.remove(key, f);
			throw new IllegalStateException("Could not compile " + key);
		}
	}

	/**
	 * One reference belongs to the map. Background pipeline builders borrow one only while using the pointer.
	 * Apply runs between frames, so frame() may use the map's reference directly. A compile that finishes after
	 * eviction releases its own result, and an old queued pipeline job cannot acquire it.
	 */
	private static class Library extends CompletableFuture<Long> {
		private int references = 1;
		private boolean retired;
		private boolean warmQueued;

		synchronized boolean acquire() {
			if (retired) return false;
			references++;
			return true;
		}

		synchronized boolean claimWarm() {
			if (retired || warmQueued) return false;
			warmQueued = true;
			return true;
		}

		synchronized void drop() {
			if (--references == 0) thenAccept(lib -> {
				if (lib != 0) MetalBridge.release(lib);
			});
		}

		synchronized void retire() {
			retired = true;
			drop();
		}
	}

	/** Render thread after Apply. Evict a failed draft as well as a superseded quality. */
	public static synchronized void finishQuality(boolean changed) {
		if (changed) {
			cancelGiPrewarm();
			if (own != 0) {
				try {
					shadeQuality.invokeExact(own); // detach borrowed stages and their cached functions before release
				} catch (Throwable t) {
					throw new IllegalStateException("Cannot detach old terrain libraries", t);
				}
			}
			warmedMaterials = 0;
			prewarmed = false;
		}
		LIBRARIES.forEach((key, lib) -> {
			if (key.current() || !LIBRARIES.remove(key, lib)) return;
			lib.retire();
			if (lib instanceof StageLibrary stage) stage.cancelQueued();
			if (lib instanceof GiLibrary stage) stage.cancelQueued();
		});
		// Cancelling a queued GI job can also have removed its entry before the map sweep.
		VARIANT_AHEAD.removeIf(key -> !key.current());
		VARIANT_ASKED.removeIf(key -> !key.current());
		VARIANT_READY.removeIf(key -> !key.current());
		WARMED.removeIf(key -> !key.current());
		PENDING.keySet().removeIf(key -> !key.current());
		if (changed && own != 0) {
			if (ShadeConfig.HDR && worldKinds != null) seedLayouts(worldKinds);
			prewarm();
		}
	}

	/** Publish readiness only to the very same build, even across A -> B -> A while a worker was running. */
	private static synchronized void ready(Variant key, Library library, java.util.Set<Variant> ready) {
		if (LIBRARIES.get(key) == library) ready.add(key);
	}

	/** Library handle per variant (TRANSLUCENT | lean bits); 0 = it failed. */
	private static final Map<Variant, Library> LIBRARIES = new ConcurrentHashMap<>();
	private static final ExecutorService COMPILER = Executors.newSingleThreadExecutor(r -> {
		Thread t = new Thread(r, "mcopt-shade terrain compile");
		t.setDaemon(true);
		t.setPriority(Thread.MIN_PRIORITY);
		return t;
	});
	private static volatile long own;
	private static MethodHandle shadeFs, shadeQuality, shadeBuilt, shadePrewarm, shadePrewarmGi, shadeGiDefer, shadeSeenExport, shadeSeenImport;
	/**
	 * -Dmcopt.shade.terrain.prewarmPipelines (true): the pipelines of the layouts own has drawn with so far are built for every
	 * other stage variant on the compile thread (mcown.m mco_shade_prewarm). Frames 30 and 1200 catch layouts that the
	 * start-up warm-up did not cover, so a variant met later finds them in Metal's cache.
	 */
	private static final boolean PREWARM_PIPELINES = !"false".equals(System.getProperty("mcopt.shade.terrain.prewarmPipelines"));
	private static long frames;
	private static double builtSeen;
	private static boolean said, failedSaid, prewarmed;
	/** The variants' libraries are being built by the start-up warm-up, each with its pipelines. */
	private static volatile boolean warming;
	/** How many of its first variants a world's first frames may draw with (prewarm's order). */
	private static final int FIRST = 5;
	private static int shadowPixel, warmedMaterials;

	private static int shadowPixelBit() {
		return ShadeFrame.shadowPixelSetting() != 0 ? ShadeMsl.SHADOW_PIXEL : 0;
	}

	private ShadeTerrain() {
	}

	/** The native Own* of mcopt's own terrain once created (the shadow pass builds its pipelines from its library), else 0. */
	public static long ownHandle() {
		return own;
	}

	/** What goes in front of own/terrain.metal when shading is on. */
	public static String prefix() {
		return ShadeMsl.ownPrefix();
	}

	/** Own's translucent layer holds lakes merged into rectangles and their seams (OwnWaterMerge): the translucent stage is built for them. */
	private static volatile boolean waterSeams;

	/**
	 * OwnTerrain's constructor, right after OwnNative.create built the library with {@link #prefix} (own: the native Own*;
	 * waterSeams: its translucent layer holds a lake's seams).
	 */
	public static synchronized void created(long own, boolean waterSeams) {
		bind(own, waterSeams);
		mcopt.metal.shade.ShadeCompile.loaded();
		prewarm();
	}

	/** The Metal context while the start-up warm-up compiles (ShadeRender has none yet). */
	private static volatile long warmCtx;
	private static int[] worldKinds;

	/**
	 * (issue #219) From the game's start, on the shader pool (OwnTerrain.warmUp): the stage variants' libraries, and with each the
	 * pipelines of the layouts a world draws with, known beforehand. With Metal's shader cache empty (the first launch, a mod
	 * update, a macOS update) the world otherwise met them one by one in its frames: the water alone 1.5 s for each of its two
	 * parts, standing still. own: the native Own* the terrain will take over; kinds: its draws' (OwnTerrain.worldKinds).
	 */
	public static synchronized void warmUp(long ctx, long own, boolean waterSeams, int[] kinds) {
		if (ShadeTerrain.own != 0 && ShadeTerrain.own != own) return;
		warmCtx = ctx;
		bind(own, waterSeams);
		worldKinds = kinds.clone();
		if (ShadeConfig.HDR) seedLayouts(kinds);
		warming = true;
		prewarm();
	}

	/** Keep worldKinds order and all kind bits. Main can draw every layer with R8, other passes still use HDR alone. */
	private static void seedLayouts(int[] kinds) {
		try (org.lwjgl.system.MemoryStack stack = org.lwjgl.system.MemoryStack.stackPush()) {
			boolean mask = TaaConfig.particleMask();
			int rows = kinds.length * (mask ? 2 : 1);
			java.nio.IntBuffer b = stack.mallocInt(8 * rows);
			if (mask) for (int kind : kinds) b.put(new int[] {2, ShadeConfig.HDR_FORMAT, ShadeRender.R8, 0, 0, 252, kind, 1});
			for (int kind : kinds) b.put(new int[] {1, ShadeConfig.HDR_FORMAT, 0, 0, 0, 252, kind, 1});
			shadeSeenImport.invokeExact(org.lwjgl.system.MemoryUtil.memAddress(b.flip()), rows);
		} catch (Throwable t) {
			throw new IllegalStateException("mcopt-shade: own terrain's layouts", t);
		}
	}

	private static void bind(long own, boolean waterSeams) {
		if (ShadeTerrain.own == own) return;
		try {
			Linker linker = Linker.nativeLinker();
			MethodHandle shade = linker.downcallHandle(native_("mco_shade"), FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT));
			shade.invokeExact(own, 1);
			shadeFs = linker.downcallHandle(native_("mco_shade_fs"), FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT));
			shadeQuality = linker.downcallHandle(native_("mco_shade_quality"), FunctionDescriptor.ofVoid(JAVA_LONG));
			shadeBuilt = linker.downcallHandle(native_("mco_shade_built"), FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_LONG));
			shadePrewarm = linker.downcallHandle(native_("mco_shade_prewarm"), FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT));
			shadeSeenImport = linker.downcallHandle(native_("mco_shade_seen_import"), FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT));
			shadeSeen = linker.downcallHandle(native_("mco_shade_seen"), FunctionDescriptor.of(JAVA_INT));
			if (mcopt.metal.shade.ShadeExperimental.PTGI) {
				shadePrewarmGi = linker.downcallHandle(native_("mco_shade_prewarm_gi"), FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT));
				shadeGiDefer = linker.downcallHandle(native_("mco_shade_gi_defer"), FunctionDescriptor.ofVoid(JAVA_INT));
				shadeSeenExport = linker.downcallHandle(native_("mco_shade_seen_export"), FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_INT));
			}
		} catch (Throwable t) {
			throw new IllegalStateException("mcopt-shade: own terrain's shade slots", t);
		}
		ShadeTerrain.waterSeams = waterSeams;
		ShadeTerrain.own = own;
	}

	private static java.lang.foreign.MemorySegment native_(String name) {
		return MetalBridge.library().find(name).orElseThrow(() -> new IllegalStateException("missing native symbol " + name));
	}

	/**
	 * Every frame, after ShadeLean.update: this frame's shaded fragment stage for own's draws (the lean variant's libraries, built
	 * now if the background thread hasn't got to them yet). Returns whether the selected opaque stage reads AO.
	 */
	public static boolean frame(int aoBits) {
		if (own == 0 || shadeFs == null) return false;
		if (!prewarmed) prewarm();
		int tag = ShadeLean.tag();
		int pbr = mcopt.metal.shade.ShadePbr.active() ? ShadeMsl.PBR_MATERIALS : 0;
		// (realistic) POM's code only in the opaque variant used while it is on (ShadeMsl.PBR_POM)
		int pom = pbr != 0 && mcopt.metal.shade.ShadePbr.pomActive() ? ShadeMsl.PBR_POM : 0;
		// The atlas is only known after start-up. Warm matching full stages once it arrives or the POM switch changes.
		if (warmedMaterials != (pbr | pom)) {
			warmedMaterials = pbr | pom;
			if (pbr != 0) {
				startVariant(false, shadowPixel | pbr | pom, VARIANT_AHEAD, true);
				startVariant(true, shadowPixel | pbr, VARIANT_AHEAD, true);
			}
		}
		int opaqueBits = (tag & (ShadeMsl.LEAN_TERRAIN | ShadeMsl.LEAN_ABOVE)) | pbr | pom | shadowPixel;
		int translucentBits = (tag & (ShadeMsl.LEAN_TERRAIN | ShadeMsl.LEAN_WATER)) | pbr | shadowPixel;
		// (1.2.9, issue #68) the water settings that are off: their code compiled out, once that variant (library and pipelines) is
		// ready in the background; until then the variant without (the same image, the settings' uniforms skip that code)
		boolean tracing = mcopt.metal.shade.ShadeExperimental.PTGI && mcopt.metal.shade.ShadePathGi.running();
		if (mcopt.metal.shade.water.ShadeWater.ON && mcopt.metal.shade.water.ShadeWater.starsNow()) {
			int want = translucentBits | ShadeMsl.WATER_STARS;
			if (variantReady(true, want) && (!tracing || giStart(true, want | ShadeMsl.GI).isDone())) translucentBits = want;
		}
		int woff = ShadeLean.waterOff();
		if (woff != 0 && (translucentBits & ShadeMsl.LEAN_ABOVE) != 0) {
			int want = translucentBits | woff << ShadeMsl.WOFF_SHIFT;
			if (variantReady(true, want) && (!tracing || giStart(true, want | ShadeMsl.GI).isDone())) translucentBits = want;
		}
		// Ask for the exact water variant (including stars and WOFF). Keep ordinary water until it is ready.
		if (WaterWake.active()) {
			int want = translucentBits | ShadeMsl.WATER_WAKE;
			if (variantReady(true, want) && (!tracing || giStart(true, want | ShadeMsl.GI).isDone())) translucentBits = want;
		}
		// (experimental path-traced GI) its variant of both stages while a traced scene runs (ShadeMsl.GI)
		boolean gi = mcopt.metal.shade.ShadeExperimental.PTGI && mcopt.metal.shade.ShadePathGi.running()
			&& giReady(opaqueBits | ShadeMsl.GI, translucentBits | ShadeMsl.GI);
		if (gi) {
			opaqueBits |= ShadeMsl.GI;
			translucentBits |= ShadeMsl.GI;
		} else if (aoBits != 0 && variantReady(false, opaqueBits | aoBits)) {
			opaqueBits |= aoBits;
		}
		// Switch both layers together after a live toggle. The old stage already honours a zero grid.
		int pixel = shadowPixelBit();
		if (pixel != shadowPixel) {
			int o = opaqueBits ^ ShadeMsl.SHADOW_PIXEL, t = translucentBits ^ ShadeMsl.SHADOW_PIXEL;
			boolean ready = variantReady(false, o) & variantReady(true, t);
			// The live water checks also require the raster variants, including the base star variant before WOFF.
			if (gi && ((t >>> ShadeMsl.WOFF_SHIFT) != 0 || (t & (ShadeMsl.WATER_STARS | ShadeMsl.WATER_WAKE)) != 0))
				ready &= variantReady(true, t & ~ShadeMsl.GI);
			if ((t & ShadeMsl.WATER_STARS) != 0 && (t >>> ShadeMsl.WOFF_SHIFT) != 0) {
				int stars = t & ~(ShadeMsl.WOFF_ALL << ShadeMsl.WOFF_SHIFT);
				ready &= variantReady(true, stars & ~ShadeMsl.GI);
				if (gi) ready &= variantReady(true, stars);
			}
			if (ready) {
				shadowPixel = pixel;
				opaqueBits = o;
				translucentBits = t;
				// (the other variants met so far with the new bit, in the background: else each was compiled, and its pipelines built,
				// in the frame that first needed it: a torch in the hand, rain, going under water)
				for (Variant v : new ArrayList<>(LIBRARIES.keySet())) {
					if (!v.current()) continue;
					int k = v.bits;
					if ((k & ShadeMsl.GI) == 0 && (k & ShadeMsl.SHADOW_PIXEL) != pixel)
						startVariant((k & TRANSLUCENT) != 0, (k & ~TRANSLUCENT) ^ ShadeMsl.SHADOW_PIXEL, VARIANT_AHEAD, false);
				}
			}
		}
		// Prioritize the requested variants even on a frame still drawing with a full stage.
		int activeOpaque = opaqueBits, activeTranslucent = TRANSLUCENT | translucentBits;
		if (!gi) {
			opaqueBits = readyOrFull(false, opaqueBits);
			translucentBits = readyOrFull(true, translucentBits);
		}
		long opaque = library(false, opaqueBits), translucent = library(true, translucentBits);
		if (opaque == 0 && opaqueBits != 0) opaque = library(false, opaqueBits = 0); // (the variant failed: the full stage)
		if (translucent == 0 && translucentBits != 0) translucent = library(true, translucentBits = 0);
		lastOpaque = opaqueBits;
		lastWater = translucentBits;
		gi = gi && opaque != 0 && translucent != 0 && (opaqueBits & translucentBits & ShadeMsl.GI) != 0; // (not after a fallback)
		giVariant = gi;
		// Native shadeFs must stay nonnegative. Opaque bit 6 is POM, 7 is SSGI.
		// Native bits 16 and 17 identify wake and stars. ownPipeline already checks each library for nil.
		int key = stageTag(opaqueBits) | pomTag(opaqueBits)
			| ((opaqueBits & ShadeMsl.SSGI) != 0 ? 1 << 7 : 0) | translucentTag(translucentBits)
			| ((translucentBits & ShadeMsl.WATER_STARS) != 0 ? 1 << 17 : 0) | (pbr != 0 ? 1 << 18 : 0) | (translucentBits >>> ShadeMsl.WOFF_SHIFT & ShadeMsl.WOFF_ALL) << 19
			| (gi ? 1 << 29 : 0) | ((opaqueBits & ShadeMsl.AO) != 0 ? 1 << 30 : 0);
		try {
			shadeFs.invokeExact(own, opaque, translucent, key, ShadeConfig.HDR ? 1 : 0);
		} catch (Throwable t) {
			throw new IllegalStateException(t);
		}
		logBuilt(key);
		frames++;
		if (PREWARM_PIPELINES && (frames == 30 || frames == 1200)) prewarmPipelines(false, activeOpaque, activeTranslucent);
		else if (PREWARM_PIPELINES && gi) giPrewarmPipelines(activeOpaque, activeTranslucent);
		if (!said && opaque != 0) {
			said = true;
			System.out.println("[mcopt] shade: mcopt's own terrain lit per pixel (" + LIBRARIES.size() + " stage variants building or built)");
		}
		return (opaqueBits & ShadeMsl.AO) != 0;
	}

	private static final long BUILT = org.lwjgl.system.MemoryUtil.nmemAlloc(16);
	private static long builtLogAt;

	/** (experimental path-traced GI) The pipelines own built on the render thread so far and their milliseconds, as last read. */
	public static double builtCount() {
		return own == 0 || frames == 0 ? 0 : org.lwjgl.system.MemoryUtil.memGetDouble(BUILT);
	}

	public static double builtMs() {
		return own == 0 || frames == 0 ? 0 : org.lwjgl.system.MemoryUtil.memGetDouble(BUILT + 8);
	}

	/**
	 * The shaded pipelines own built on the render thread since the last line (a lean variant met for the first time: the
	 * frame that needs it waits for them), logged at most every 2 s.
	 */
	private static void logBuilt(int key) {
		try {
			shadeBuilt.invokeExact(own, BUILT);
		} catch (Throwable t) {
			return;
		}
		double n = org.lwjgl.system.MemoryUtil.memGetDouble(BUILT), ms = org.lwjgl.system.MemoryUtil.memGetDouble(BUILT + 8);
		long now = System.nanoTime();
		if (n > builtSeen && now - builtLogAt > 2_000_000_000L) {
			System.out.println(String.format("[mcopt] shade: own terrain pipelines built on the render thread: %.0f so far, %.0f ms in all (stage key %x)", n, ms, key));
			builtSeen = n;
			builtLogAt = now;
		}
	}

	/**
	 * (1.2.9, water phase 2) Own's kind bit for the far water draw (OwnTerrain: the translucent list's farthest run of sections, all
	 * wholly beyond waterFar()): mcown.m sets terrain_own.metal's function constant 41 (SO_WFAR) for it, so the same library's
	 * shade_own_fs is specialized with the far water's cheaper path (water.metal SHADE_WFAR_*): a pipeline of its own, not a branch.
	 */
	public static final int K_WFAR = 1 << 31;

	/**
	 * (1.2.9) The far water's distance this frame (blocks; 0 = off): -Dmcopt.shade.water.far (live; off by default), only for the
	 * HDR world with the water module and the camera above water in the overworld (the LEAN_ABOVE variants).
	 */
	public static float waterFar() {
		if (!ShadeConfig.HDR || !mcopt.metal.shade.water.ShadeWater.ON || (ShadeLean.tag() & ShadeMsl.LEAN_ABOVE) == 0) return 0f;
		if (!mcopt.metal.shade.water.ShadeWater.farCode()) return 0f;
		float d = mcopt.metal.shade.Live.f("mcopt.shade.water.far", 0f);
		return d > 0f ? Math.max(d, 32f) : 0f;
	}

	// Bit 3 in each native stage byte is free on terrain (LEAN_NOAURORA is sky only).
	private static int stageTag(int bits) {
		return (bits & 255) | ((bits & ShadeMsl.SHADOW_PIXEL) != 0 ? 1 << 3 : 0);
	}

	// Match ShadeMsl.ownFragmentSource. Bit 6 is free on opaque terrain (LEAN_DEV is water only).
	private static int pomTag(int bits) {
		int pom = ShadeMsl.PBR_MATERIALS | ShadeMsl.PBR_POM;
		return (bits & pom) == pom ? 1 << 6 : 0;
	}

	private static int prewarmTag(boolean translucent, int bits) {
		return translucent ? 1 | translucentTag(bits) : pomTag(bits);
	}

	// The translucent byte in the pipeline key also selects own_vs' quad normals. Pass the same
	// byte to prewarm: the library being prepared need not be this frame's variant.
	private static int translucentTag(int bits) {
		if (!mcopt.metal.shade.water.ShadeWater.MODULE) bits |= ShadeMsl.LEAN_NOFALLS;
		return stageTag(bits) << 8 | ((bits & ShadeMsl.WATER_WAKE) != 0 ? 1 << 16 : 0);
	}

	// Live variants that can wait for background compilation. A missing water-off stage keeps the full water
	// shader. A missing AO stage keeps ordinary lighting until its library and the layouts seen so far are ready.
	private static final java.util.Set<Variant> VARIANT_READY = ConcurrentHashMap.newKeySet(), VARIANT_ASKED = ConcurrentHashMap.newKeySet(),
		VARIANT_AHEAD = ConcurrentHashMap.newKeySet();

	/** The start-up warm-up's variants (TRANSLUCENT | lean bits) whose library and pipelines are both done. */
	private static final java.util.Set<Variant> WARMED = ConcurrentHashMap.newKeySet();
	/** A late start-up task is claimed once, either by its utility worker or by the frame promoting it. */
	private static final Map<Variant, Runnable> PENDING = new ConcurrentHashMap<>();

	/**
	 * (issue #219) bits, or the full stage with the same shadow grid (the same image, only slower), while the start-up warm-up still has bits' library or
	 * pipelines to build: a world entered early, or a change of weather, light or dimension before the queue is done, then waits
	 * for neither.
	 */
	private static int readyOrFull(boolean translucent, int bits) {
		Variant target = variant(translucent, bits, ShadeQuality.current());
		// When the requested lean stage is still compiling, keep the exact same material and shadow model.
		// Wake, water stars, WOFF, AO and GI have their own readiness gates above and must never be stripped here.
		int full = bits & (ShadeMsl.SHADOW_PIXEL | ShadeMsl.PBR_MATERIALS | ShadeMsl.PBR_POM);
		Variant fallback = variant(translucent, full, ShadeQuality.current());
		if ((bits & ShadeMsl.PBR_MATERIALS) != 0 && bits != full && (bits & ~(255 | full)) == 0) {
			if (VARIANT_READY.contains(fallback) && !variantReady(translucent, bits)) return full;
			return bits;
		}
		if (!warming || (bits & ~(255 | ShadeMsl.SHADOW_PIXEL)) != 0 || WARMED.contains(target) || !LIBRARIES.containsKey(target)) return bits;
		Runnable pending = PENDING.remove(target);
		if (pending != null) queue(pending, true);
		return WARMED.contains(fallback) || built(fallback) && !built(target) ? full : bits; // (its library alone also saves building bits' here)
	}

	private static boolean built(Variant key) {
		Library f = LIBRARIES.get(key);
		return f != null && f.getNow(0L) != 0;
	}

	/** Whether a frame may draw with the variant: asked for by one, it is built ahead of the start-up's queue if it isn't yet. */
	private static boolean variantReady(boolean translucent, int bits) {
		return VARIANT_READY.contains(variant(translucent, bits, ShadeQuality.current())) || startVariant(translucent, bits, VARIANT_ASKED, true);
	}

	private static boolean startVariant(boolean translucent, int bits, java.util.Set<Variant> started, boolean first) {
		Variant key = variant(translucent, bits, ShadeQuality.current());
		if (!started.add(key)) return false;
		boolean gi = (bits & ShadeMsl.GI) != 0;
		Library f;
		if (gi) {
			f = giStart(translucent, bits);
		} else {
			StageLibrary mine = new StageLibrary(key);
			Library before = LIBRARIES.putIfAbsent(key, mine);
			f = before != null ? before : mine;
		}
		queue(() -> {
			if (f instanceof StageLibrary stage) stage.run();
			else if (f instanceof GiLibrary stage) stage.run();
			long lib = f.join();
			if (gi && lib == 0 && !LIBRARIES.containsKey(key)) started.remove(key); // a cancelled GI build can be requested again
			if (lib == 0 || VARIANT_READY.contains(key) || !f.acquire()) return; // (failed: the variant without stays)
			try {
				int hdrFlags = (ShadeConfig.HDR ? 1 : 0) | (gi ? 2 : 0);
				int n = (int) shadePrewarm.invokeExact(own, lib, prewarmTag(translucent, bits), hdrFlags);
				if (Boolean.getBoolean("mcopt.shade.terrain.log")) System.out.println("[mcopt] shade: " + (translucent ? "translucent" : "opaque") + " variant " + Integer.toHexString(bits) + " ready (" + n + " pipelines)");
			} catch (Throwable t) {
				System.out.println("[mcopt] shade: own terrain pipeline prewarm failed: " + t);
			} finally {
				f.drop();
			}
			ready(key, f, VARIANT_READY);
		}, first);
		return false;
	}

	/** A build off the render thread. first: a live request or likely first draw, ahead of speculative work. */
	private static void queue(Runnable task, boolean first) {
		if (!(warming ? mcopt.metal.shade.ShadeCompile.afterLoad(task, first) : mcopt.metal.shade.ShadeCompile.background(task))) COMPILER.execute(task);
	}

	private static volatile boolean giVariant, giPrewarmed;
	private static boolean giTwinsStarted;
	private static volatile long giGeneration;

	/** Invalidate queued work, leaving already compiled libraries reusable. A running pairing releases its own gate. */
	public static synchronized void cancelGiPrewarm() {
		giGeneration++;
		giVariant = giPrewarmed = giTwinsStarted = giPaired = false;
		giPairedSeen = giSeenLast = -1;
		giTracerNs = giGateNs = 0;
		for (var future : LIBRARIES.values())
			if (future instanceof GiLibrary library && library.generation != giGeneration) library.cancelQueued();
	}

	/** (experimental path-traced GI) Whether this frame's terrain stages are the GI variant: only then can a frame capture its guides. */
	public static boolean giVariant() {
		return giVariant;
	}

	/**
	 * (experimental path-traced GI) Whether the GI variants of this frame's two stages can be drawn with. Turning path tracing on
	 * builds them in the background and starts tracing once they are ready, then the other lean variants' behind them; a variant
	 * met later while tracing is built in the frame that needs it, as any lean variant is, so the traced history is kept.
	 */
	private static boolean giReady(int opaqueBits, int translucentBits) {
		long generation = giGeneration;
		if (!giPrewarmed) {
			giPrewarmed = true;
			giStart(false, opaqueBits, true);
			giStart(true, translucentBits, true);
		}
		// the other stage variants' GI twins once tracing runs: before, their library compiles (and the frame-30 prewarm's
		// pipelines for them) took the compiler from what the first traced frame needs (12 December 2026)
		if (giVariant && !giTwinsStarted) {
			giTwinsStarted = true;
			for (Variant v : new ArrayList<>(LIBRARIES.keySet())) {
				if (v.current() && (v.bits & (ShadeMsl.GI | ShadeMsl.AO | ShadeMsl.SSGI)) == 0)
					giStart((v.bits & TRANSLUCENT) != 0, v.bits & ~TRANSLUCENT | ShadeMsl.GI);
			}
		}
		Library o = giStart(false, opaqueBits), t = giStart(true, translucentBits);
		if (giVariant) { // tracing: built here if the background hasn't started on it
			giNow(false, opaqueBits);
			giNow(true, translucentBits);
		}
		if (!o.isDone() || !t.isDone()) {
			giGateWhy = "its stage libraries";
			return false;
		}
		if (generation != giGeneration) return false;
		if (o.join() != 0 && t.join() != 0) return giPipelinesReady(o, t, pomTag(opaqueBits) | translucentTag(translucentBits));
		// (compile() has logged the compiler's message) without its terrain variant nothing can receive traced light
		mcopt.metal.shade.ShadePathGi.fail(new IllegalStateException("the terrain shader's path-tracing variant failed to build"));
		return false;
	}

	private static volatile boolean giPairing, giPaired;
	private static int giPairedSeen = -1, giTracerFrames;
	private static boolean giDeferSet, giImported;
	private static int giSeenLast = -1;
	private static long giSeenChangedNs, giTracerNs, giGateNs;

	private static volatile String giGateWhy = "its stage libraries";

	/** (experimental path-traced GI) What the traced stage waits for while tracing may not start yet (GiWarmUp's wait lines). */
	public static String giGateWhy() {
		return giGateWhy;
	}

	/** (experimental path-traced GI) When tracing was let start (System.nanoTime), 0 before; GiWarmUp's start-up line. */
	public static long giGateNs() {
		return giGateNs;
	}
	/** The plain stage's layouts met in earlier sessions on this machine (mco_shade_seen_export), and the seed in the jar. */
	private static final String GI_LAYOUTS_FILE = "terrain-layouts-v1.txt", GI_LAYOUTS_SEED = "ptgi_terrain_layouts.txt";

	private static java.nio.file.Path giLayoutsPath() {
		return net.fabricmc.loader.api.FabricLoader.getInstance().getGameDir().resolve("mcopt-cache").resolve("ptgi").resolve(GI_LAYOUTS_FILE);
	}

	/** Before the first pairing round: the remembered and seeded layouts, so that their twins are built before they are met. */
	private static void giImportLayouts() {
		StringBuilder text = new StringBuilder();
		try {
			text.append(GiWarmUp.readCacheText(giLayoutsPath())).append('\n');
		} catch (Throwable t) {
			// (a cache: nothing remembered)
		}
		try (var in = ShadeMsl.class.getResourceAsStream("/mcopt/shade/" + GI_LAYOUTS_SEED)) {
			text.append(GiWarmUp.readCacheText(in));
		} catch (Throwable t) {
			// (no seed shipped)
		}
		List<int[]> rows = new ArrayList<>();
		// Each terrain kind can be drawn with or without R8. Never seed mask variants when the option is off.
		boolean mask = TaaConfig.particleMask();
		var kinds = new java.util.HashSet<Long>();
		int skipped = 0;
		var lines = text.toString().lines().iterator();
		while (lines.hasNext() && rows.size() < 64) {
			String l = lines.next().trim();
			if (l.isEmpty() || l.startsWith("#")) continue;
			String[] f = l.split("\\s+", 9);
			if (f.length != 8) continue;
			try {
				int[] r = new int[8];
				for (int i = 0; i < 8; i++) r[i] = Integer.parseInt(f[i]);
				// only the colour format this session draws into: another's twins (and the prewarm rounds' pipelines for
				// them, in every stage variant) only took compile time from the first traced frame (12 December 2026)
				int frag = r[6] & 15;
				// (also the scene with TAAU's particle mask beside it: 2 colours, the second R8Unorm = 10)
				boolean colours = r[0] == 1 ? r[2] == 0 : mask && r[0] == 2 && r[2] == ShadeRender.R8;
				if (!colours || r[7] != 1 || (r[1] != 115 && r[1] != 92) || r[3] != 0 || r[4] != 0 || r[5] != 252) continue;
				// Match mco_shade_seen_import, including grouped, exact, pre-pass, fog, half, lean and tight.
				if ((frag != 0 && frag != 1 && frag != 3) || (r[6] & ~(15 | (0x3f << 10) | (3 << 18) | (1 << 25))) != 0) continue;
				if (r[1] != ShadeConfig.HDR_FORMAT) skipped++;
				else if (kinds.add((long) r[0] << 32 | (r[6] & 0xffffffffL))) rows.add(r); // only the kind and the mask can vary here
			} catch (NumberFormatException e) {
				// (skipped)
			}
		}
		if (rows.isEmpty() || shadeSeenImport == null) return;
		try (org.lwjgl.system.MemoryStack stack = org.lwjgl.system.MemoryStack.stackPush()) {
			java.nio.IntBuffer b = stack.mallocInt(8 * rows.size());
			for (int[] r : rows) b.put(r);
			shadeSeenImport.invokeExact(org.lwjgl.system.MemoryUtil.memAddress(b.flip()), rows.size());
			if (mcopt.metal.shade.GiWarmUp.detailLog()) System.out.println("[mcopt] shade: own terrain's path-tracing pipelines: " + rows.size() + " layouts remembered or seeded (" + skipped + " for another colour format left out)");
		} catch (Throwable t) {
			// (as without them)
		}
	}

	/** After a pairing round (its own thread): the layouts met so far, for the next session's twins. Never throws. */
	private static void giExportLayouts() {
		if (shadeSeenExport == null) return;
		try (org.lwjgl.system.MemoryStack stack = org.lwjgl.system.MemoryStack.stackPush()) {
			java.nio.IntBuffer b = stack.mallocInt(8 * 64);
			int n = (int) shadeSeenExport.invokeExact(org.lwjgl.system.MemoryUtil.memAddress(b), 64);
			StringBuilder out = new StringBuilder("# own terrain's plain layouts met (mco_shade_seen_export), for path tracing's terrain twins\n");
			for (int i = 0; i < n; i++) {
				for (int j = 0; j < 8; j++) out.append(j == 0 ? "" : " ").append(b.get(8 * i + j));
				out.append('\n');
			}
			java.nio.file.Path p = giLayoutsPath();
			java.nio.file.Files.createDirectories(p.getParent());
			java.nio.file.Path tmp = p.resolveSibling(GI_LAYOUTS_FILE + ".tmp");
			java.nio.file.Files.writeString(tmp, out);
			java.nio.file.Files.move(tmp, p, java.nio.file.StandardCopyOption.REPLACE_EXISTING, java.nio.file.StandardCopyOption.ATOMIC_MOVE);
		} catch (Throwable t) {
			// (a cache: the next session meets them again)
		}
	}

	/**
	 * (experimental path-traced GI) Before tracing starts: the GI stage's pipeline for every layout the plain stage has met so
	 * far, and again each time it meets more, built in the background (mco_shade_prewarm, as the prewarm rounds build them),
	 * while the frames stay on the plain stage; tracing starts once the tracer's own preparation has finished and this has
	 * caught up with the layouts met. The twins are built as the traced frames draw them, into the capture targets, and for the
	 * translucent layer with each mirror and water-light combination (mco_shade_prewarm_gi); and mcown.m, told by
	 * mco_shade_gi_defer, builds a capture layout's mirror and water-light variant off the render thread, drawing without it
	 * meanwhile. Without this the first traced frames built each on the render thread as the world filled in (in game with
	 * Metal's cache cold 20 to 52 of them, 1 to 8 s of hitches). A layout the plain stage never met still builds its plain
	 * capture twin in the frame that first needs it. With the warm-up's test switch off (GiWarmUp), true at once, as before.
	 */
	private static boolean giPipelinesReady(Library opaque, Library translucent, int tag) {
		boolean gate = mcopt.metal.shade.GiWarmUp.terrainGate();
		if (gate != giDeferSet && shadeGiDefer != null) {
			try {
				shadeGiDefer.invokeExact(gate ? 1 : 0); // (mcown.m: a capture layout's mirror and water-light variants built off the render thread)
				giDeferSet = gate;
			} catch (Throwable t) {
				// (as before: built in the frame)
			}
		}
		if (giPaired || !gate) return true;
		if (!giImported) {
			giImported = true;
			giImportLayouts();
		}
		int seen;
		try {
			seen = shadeSeen != null ? (int) shadeSeen.invokeExact() : 0;
		} catch (Throwable t) {
			return true;
		}
		long now = System.nanoTime();
		if (seen != giSeenLast) {
			giSeenLast = seen;
			giSeenChangedNs = now;
		}
		if (giPairing) {
			giGateWhy = "its twins being built";
			return false;
		}
		boolean tracer = mcopt.metal.shade.ShadePixelGi.tracerReady();
		if (!tracer) giTracerNs = 0;
		else if (giTracerNs == 0) giTracerNs = now;
		// A world still loading keeps meeting layouts, each a cold compile in the frame once tracing runs: tracing starts once
		// no new layout has come for 3 s, or 20 s after the tracer is ready if the world keeps streaming.
		boolean late = giTracerNs != 0 && now - giTracerNs > 20_000_000_000L;
		if (seen != giPairedSeen && !(giPairedSeen >= 0 && late)) {
			long generation = giGeneration;
			giPairing = true;
			int round = seen;
			long t0 = System.nanoTime();
			Runnable task = () -> {
				int built = 0;
				try {
					// the twins as the traced frames draw them: into the capture targets (mco_shade_prewarm_gi); first each layout's
					// plain twin, which tracing waits for, then (2) the mirror, water-light and light-volume combinations, which a
					// frame draws without until they are built (mco_shade_gi_defer), in the background (12 December 2026)
					if (generation != giGeneration) return;
					built += prewarmGi(opaque, 2 | tag);
					if (generation != giGeneration) return;
					built += prewarmGi(translucent, 1 | 2 | tag);
				} catch (Throwable t) {
					System.out.println("[mcopt] shade: own terrain's path-tracing pipelines not prebuilt: " + t);
				} finally {
					synchronized (ShadeTerrain.class) {
						if (generation == giGeneration) giPairedSeen = round;
						giPairing = false;
					}
				}
				if (generation != giGeneration) return;
				if (mcopt.metal.shade.GiWarmUp.detailLog()) System.out.println(String.format("[mcopt] shade: own terrain's path-tracing pipelines built in the background for %d layouts met: %d in %.1f s",
					round, built, (System.nanoTime() - t0) / 1e9));
				giExportLayouts();
				Runnable rest = () -> {
					if (generation != giGeneration) return;
					try {
						long t1 = System.nanoTime();
						int more = prewarmGi(translucent, 1 | 4 | tag);
						if (mcopt.metal.shade.GiWarmUp.detailLog()) System.out.println(String.format("[mcopt] shade: own terrain's path-tracing pipelines, their combinations for %d layouts met: %d in %.1f s",
							round, more, (System.nanoTime() - t1) / 1e9));
					} catch (Throwable t) {
						// (built in the background as met, as before)
					}
				};
				if (generation == giGeneration && !mcopt.metal.shade.ShadeCompile.background(rest)) COMPILER.execute(rest);
			};
			mcopt.metal.shade.GiWarmUp.soon(task); // (the first traced frame waits for these: not behind the pool's backlog)
			giGateWhy = "its twins being built";
			return false;
		}
		// (while the world-loading screen is up, no settle: the twins of every layout met so far are built, and one met later
		// is built in its frame as any; the settle cost 0.4 to 0.9 s of frames and the stall after it, 12 December 2026;
		// GiWarmUp.settleSkipped)
		boolean settle = !late && !mcopt.metal.shade.GiWarmUp.settleSkipped() && now - giSeenChangedNs < 3_000_000_000L;
		if (!tracer || settle) {
			giGateWhy = !tracer ? "the tracer's preparation" : "3 s with no new layout";
			return false;
		}
		giPaired = true;
		giGateNs = now;
		if (mcopt.metal.shade.GiWarmUp.detailLog()) System.out.println("[mcopt] shade: tracing starts with own terrain's path-tracing pipelines built for " + seen + " layouts");
		return true;
	}

	private static int prewarmGi(Library library, int tag) throws Throwable {
		if (!library.acquire()) return 0;
		try {
			return (int) shadePrewarmGi.invokeExact(own, (long) library.join(), tag);
		} finally {
			library.drop();
		}
	}

	private static Library giStart(boolean translucent, int bits) {
		return giStart(translucent, bits, false);
	}

	/** now: the stages the first traced frame draws with, built at once beside the pool's backlog (GiWarmUp.soon). */
	private static Library giStart(boolean translucent, int bits, boolean now) {
		Variant key = variant(translucent, bits, ShadeQuality.current());
		Library f = LIBRARIES.get(key);
		if (f != null) return f;
		GiLibrary mine = new GiLibrary(key);
		f = LIBRARIES.putIfAbsent(key, mine);
		if (f != null) return f;
		if (now && GiWarmUp.terrainGate()) GiWarmUp.soon(mine);
		else if (!mcopt.metal.shade.ShadeCompile.background(mine)) COMPILER.execute(mine);
		return mine;
	}

	// The claim belongs to one future. A cancelled task cannot take the claim of a retry with the same key.
	private static final class GiLibrary extends Library implements Runnable {
		private final Variant key;
		private final long generation = giGeneration;
		private final AtomicBoolean claimed = new AtomicBoolean();

		GiLibrary(Variant key) {
			this.key = key;
		}

		@Override public void run() {
			if (!claimed.compareAndSet(false, true)) return;
			if (generation != giGeneration) discard();
			else compile(this, key);
		}

		void cancelQueued() {
			if (!isDone() && claimed.compareAndSet(false, true)) discard();
		}

		private void discard() {
			LIBRARIES.remove(key, this);
			complete(0L); // also drain any prewarm round waiting on this future
		}
	}

	/**
	 * A GI variant needed in this frame: built here if the background hasn't started on it (not behind its queue), else its
	 * build in progress is waited for.
	 */
	private static long giNow(boolean translucent, int bits) {
		Library f = giStart(translucent, bits);
		if (!f.isDone() && f instanceof GiLibrary library) library.run();
		return f.join();
	}

	/** Variant (translucent, bits)'s library handle, built now if nobody has started it; 0 if it failed. */
	private static long library(boolean translucent, int bits) {
		Variant key = variant(translucent, bits, ShadeQuality.current());
		Library f = LIBRARIES.get(key);
		if (f == null) {
			StageLibrary mine = new StageLibrary(key);
			f = LIBRARIES.putIfAbsent(key, mine);
			if (f == null) f = mine;
		}
		if (f instanceof StageLibrary stage) stage.run(); // (still behind the pool's queue: built here)
		return f.join();
	}

	/** A variant's library, built by whichever thread runs it first. */
	private static final class StageLibrary extends Library implements Runnable {
		private final Variant key;
		// ownSeen is append-only. The start-up task covers at least the layouts present when queued.
		private volatile int coveredLayouts = -1;
		private final AtomicBoolean claimed = new AtomicBoolean();

		StageLibrary(Variant key) {
			this.key = key;
		}

		@Override public void run() {
			if (claimed.compareAndSet(false, true)) compile(this, key);
		}

		void cancelQueued() {
			if (claimed.compareAndSet(false, true)) complete(0L);
		}
	}

	private static void compile(Library result, Variant key) {
		boolean translucent = (key.bits & TRANSLUCENT) != 0;
		int bits = key.bits & ~TRANSLUCENT;
		long t0 = System.nanoTime();
		try {
			String source = ShadeMsl.ownFragmentSource(translucent, bits, waterSeams, key.quality);
			long lib = ShadeRender.ready() ? ShadeRender.library(source) : mcopt.metal.shade.ShadeCompile.library(warmCtx, source);
			if (Boolean.getBoolean("mcopt.shade.terrain.log")) {
				System.out.println(String.format("[mcopt] shade: own terrain stage %s lean %d built in %.0f ms", translucent ? "translucent" : "opaque", bits,
					(System.nanoTime() - t0) / 1e6));
			}
			result.complete(lib);
		} catch (Throwable e) {
			// A claimed job cannot be retried. Unblock join() even on an Error, before diagnostics can fail.
			result.complete(0L);
			if (!failedSaid) {
				failedSaid = true;
				System.out.println("[mcopt] shade: own terrain's shaded stage (" + (translucent ? "translucent" : "opaque") + ", lean " + bits
					+ ") failed to build, " + (bits != 0 ? "using the full stage" : "vanilla's look") + ": "
					+ String.valueOf(e.getMessage()).lines().limit(8).reduce((a, b) -> a + " | " + b).orElse(""));
			}
		}
	}

	/**
	 * The variants ShadeLean can ask for, built in the background (as the Sodium terrain's were prewarmed on the compile worker
	 * up to 1.1, ShadeMsl.prewarm): this frame's first, then the overworld's eight and the Nether's four (opaque, translucent),
	 * then the translucent layer's water variants (above water, no moving water near, the leanDev ones).
	 */
	private static void prewarm() {
		if (!warming && !ShadeRender.ready()) return; // (frame() tries again: no device to build with yet)
		if (prewarmed) return; // (the start-up warm-up queued them)
		prewarmed = true;
		boolean pipelines = warming && PREWARM_PIPELINES;
		shadowPixel = shadowPixelBit();
		int wake = WaterWake.setting() > 0f ? ShadeMsl.WATER_WAKE : 0;
		int tag = ShadeLean.tag();
		List<int[]> sets = new ArrayList<>();
		if (!warming) {
			sets.add(new int[] {0, tag & (ShadeMsl.LEAN_TERRAIN | ShadeMsl.LEAN_ABOVE)});
			sets.add(new int[] {1, tag & (ShadeMsl.LEAN_TERRAIN | ShadeMsl.LEAN_WATER)});
		} else if (ShadeLean.ON) {
			// (FIRST of them ahead of the rest, ShadeCompile.afterLoad: a clear day's, and the full stages, which stand in for any
			// other until it is built: readyOrFull)
			int day = ShadeMsl.LEAN_OW | ShadeMsl.LEAN_DRY | ShadeMsl.LEAN_NODL | ShadeMsl.LEAN_ABOVE;
			sets.add(new int[] {0, day});
			sets.add(new int[] {1, day | ShadeMsl.LEAN_NOFALLS});
			sets.add(new int[] {1, day});
			sets.add(new int[] {0, 0});
			sets.add(new int[] {1, 0});
			// at the start-up no frame has set a tag: what a session most likely meets first, for a world entered before the queue
			// is done: the overworld on a clear day, then in the rain, then near a light; each above water, then under it
			int dry = ShadeMsl.LEAN_DRY, noLight = ShadeMsl.LEAN_NODL;
			for (int t : new int[] {dry | noLight, noLight, dry}) for (int above : new int[] {ShadeMsl.LEAN_ABOVE, 0}) {
				int v = ShadeMsl.LEAN_OW | t | above;
				sets.add(new int[] {0, v});
				sets.add(new int[] {1, v});
				sets.add(new int[] {1, v | ShadeMsl.LEAN_NOFALLS});
			}
		}
		if (ShadeLean.ON) {
			for (int t = 7; t >= 0; t--) {
				if ((t & ShadeMsl.LEAN_OW) != 0) sets.add(new int[] {0, t | ShadeMsl.LEAN_ABOVE});
				sets.add(new int[] {0, t});
			}
			for (int t = 0; t < 4; t++) sets.add(new int[] {0, ShadeMsl.LEAN_NETHER | t << 1});
			for (int t = 7; t >= 0; t--) sets.add(new int[] {1, t});
			for (int t = 0; t < 4; t++) sets.add(new int[] {1, ShadeMsl.LEAN_NETHER | t << 1});
			boolean dev = !ShadeLean.DEV_DEFINES.isEmpty();
			for (int t = 0; t < 4; t++) {
				int b = ShadeMsl.LEAN_OW | t << 1;
				sets.add(new int[] {1, b | ShadeMsl.LEAN_ABOVE | ShadeMsl.LEAN_NOFALLS});
				sets.add(new int[] {1, b | ShadeMsl.LEAN_ABOVE});
				sets.add(new int[] {1, b | ShadeMsl.LEAN_NOFALLS});
				if (dev) {
					sets.add(new int[] {1, b | ShadeMsl.LEAN_ABOVE | ShadeMsl.LEAN_DEV});
					sets.add(new int[] {1, b | ShadeMsl.LEAN_ABOVE | ShadeMsl.LEAN_DEV | ShadeMsl.LEAN_NOFALLS});
				}
			}
			// (1.2.9) the player's water settings that are off (their variants, above water, no moving water near first)
			int woff = mcopt.metal.shade.water.ShadeWater.ON ? mcopt.metal.shade.water.ShadeWater.offBits() : 0;
			if (woff != 0) for (int t = 0; t < 4; t++) for (int nf : new int[] {ShadeMsl.LEAN_NOFALLS, 0}) {
				int bits = shadowPixel | ShadeMsl.LEAN_OW | t << 1 | ShadeMsl.LEAN_ABOVE | nf | woff << ShadeMsl.WOFF_SHIFT;
				startVariant(true, bits, VARIANT_AHEAD, false);
				if (wake != 0) startVariant(true, bits | wake, VARIANT_AHEAD, false);
			}
			if (mcopt.metal.shade.water.ShadeWater.ON && mcopt.metal.shade.water.ShadeWater.starReflCode() != 0)
				for (int t = 0; t < 4; t++) for (int nf : new int[] {ShadeMsl.LEAN_NOFALLS, 0}) for (int above : new int[] {ShadeMsl.LEAN_ABOVE, 0}) {
					int stars = shadowPixel | ShadeMsl.LEAN_OW | t << 1 | above | nf | ShadeMsl.WATER_STARS;
					startVariant(true, stars, VARIANT_AHEAD, false);
					if (wake != 0) {
						startVariant(true, stars | wake, VARIANT_AHEAD, false);
						if (above != 0 && woff != 0) startVariant(true, stars | wake | woff << ShadeMsl.WOFF_SHIFT, VARIANT_AHEAD, false);
					}
					if (above != 0 && woff != 0) startVariant(true, stars | woff << ShadeMsl.WOFF_SHIFT, VARIANT_AHEAD, false);
				}
		} else {
			sets.add(new int[] {0, 0});
			sets.add(new int[] {1, 0});
		}
		int at = 0;
		int seeded = pipelines ? seenLayouts() : -1;
		for (int[] v : sets) {
			boolean translucent = v[0] == 1;
			int bits = v[1] | shadowPixel;
			if (translucent && wake != 0 && (bits & ShadeMsl.LEAN_NETHER) == 0)
				startVariant(true, bits | wake, VARIANT_AHEAD, false);
			Variant key = variant(translucent, bits, ShadeQuality.current());
			StageLibrary mine = new StageLibrary(key);
			mine.coveredLayouts = seeded;
			Library existing = LIBRARIES.putIfAbsent(key, mine);
			Library target = existing != null ? existing : mine;
			if (existing != null && (!pipelines || WARMED.contains(key) || !existing.claimWarm())) continue;
			if (existing == null) mine.claimWarm();
			Runnable task = !pipelines ? mine : () -> {
				if (target instanceof StageLibrary stage) stage.run();
				long lib = target.join();
				if (lib == 0 || !target.acquire()) return; // (never WARMED: the full stage stays)
				try {
					if (target instanceof StageLibrary stage) stage.coveredLayouts = seenLayouts();
					int n = (int) shadePrewarm.invokeExact(own, lib, prewarmTag(translucent, bits), ShadeConfig.HDR ? 1 : 0);
					if (Boolean.getBoolean("mcopt.shade.terrain.log")) System.out.println("[mcopt] shade: start-up terrain variant " + Integer.toHexString(key.bits) + " ready (" + n + " pipelines)");
				} catch (Throwable t) {
					if (target instanceof StageLibrary stage) stage.coveredLayouts = -1;
					System.out.println("[mcopt] shade: own terrain pipeline prewarm failed: " + t);
				} finally {
					target.drop();
				}
				if (ShadeConfig.HDR) ready(key, target, WARMED); // (without HDR the layouts aren't seeded: its pipelines are built as met)
			};
			if (existing != null || at++ < FIRST || !warming) {
				queue(task, true);
			} else {
				PENDING.put(key, task);
				queue(() -> {
					if (PENDING.remove(key, task)) task.run();
				}, false);
			}
		}
	}

	/**
	 * (experimental path-traced GI) While tracing, a layout first met after the two prewarm rounds (the GI capture, mirror and
	 * far-range layouts, or path tracing turned on late) was built only for the stage variant in use; a later lean switch
	 * (rain, a torch in hand) then built it for its own variant in the frame that switched, about 150-450 ms each. Another
	 * round in the background after such a layout appears, at most every 600 frames, builds them for every variant ahead of
	 * that. Pipelines only: built and dropped, so no frame changes.
	 */
	private static MethodHandle shadeSeen;
	private static int giSeenPrewarmed = -1;
	private static long giPrewarmFrame;

	private static int seenLayouts() {
		try {
			return (int) shadeSeen.invokeExact();
		} catch (Throwable t) {
			return -1; // cannot verify coverage, keep the catch-up round
		}
	}

	private static void giPrewarmPipelines(int activeOpaque, int activeTranslucent) {
		if (shadeSeen == null || frames < 1200 || frames - giPrewarmFrame < 600) return;
		int seen = seenLayouts();
		if (seen < 0) return;
		if (giSeenPrewarmed < 0) { // (the frame-1200 round covered what was met by then)
			giSeenPrewarmed = seen;
			return;
		}
		if (seen <= giSeenPrewarmed || PREWARM_LEFT.get() > 0) return;
		giSeenPrewarmed = seen;
		giPrewarmFrame = frames;
		prewarmPipelines(true, activeOpaque, activeTranslucent);
	}

	private static final java.util.concurrent.atomic.AtomicInteger PREWARM_LEFT = new java.util.concurrent.atomic.AtomicInteger(),
		PREWARM_BUILT = new java.util.concurrent.atomic.AtomicInteger();
	private static volatile long prewarmT0;

	/** A round of the background prewarm below is still going (read-only; the path-traced frame budget waits for it). */
	public static boolean prewarming() {
		return PREWARM_LEFT.get() > 0;
	}

	/**
	 * Every stage variant's pipelines for the layouts met so far, built in the background as each variant's library is ready
	 * (on the shader pool, else the compile thread), then logged once.
	 */
	private static void prewarmPipelines(boolean giRound, int activeOpaque, int activeTranslucent) {
		if (PREWARM_LEFT.get() > 0) return; // (the last round is still going)
		long generation = giGeneration;
		List<Map.Entry<Variant, Library>> all = new ArrayList<>();
		int seen = seenLayouts();
		for (Map.Entry<Variant, Library> e : LIBRARIES.entrySet()) {
			if (!e.getKey().current()) continue;
			int key = e.getKey().bits;
			if (giRound && (key & ShadeMsl.GI) == 0) continue;
			// Avoid racing the initial warm-up with a second build of the same seeded layouts.
			if (seen >= 0 && e.getValue() instanceof StageLibrary stage && stage.coveredLayouts >= seen) continue;
			if (key == activeOpaque || key == activeTranslucent) all.add(0, e);
			else all.add(e);
		}
		if (all.isEmpty()) return;
		prewarmT0 = System.nanoTime();
		PREWARM_BUILT.set(0);
		PREWARM_LEFT.set(all.size());
		long round = frames;
		for (Map.Entry<Variant, Library> e : all) {
			boolean translucent = (e.getKey().bits & TRANSLUCENT) != 0;
			boolean isGiLib = (e.getKey().bits & ShadeMsl.GI) != 0;
			boolean gi = giRound || isGiLib;
			int hdrFlags = (ShadeConfig.HDR ? 1 : 0) | (isGiLib ? 2 : 0);
			e.getValue().whenComplete((lib, ex) -> {
				Runnable task = () -> {
					try {
						if (lib != null && lib != 0 && (!gi || (giPrewarmed && generation == giGeneration)) && e.getValue().acquire()) {
							try {
								PREWARM_BUILT.addAndGet((int) shadePrewarm.invokeExact(own, (long) lib, prewarmTag(translucent, e.getKey().bits), hdrFlags));
								if (e.getValue() instanceof StageLibrary stage) stage.coveredLayouts = Math.max(stage.coveredLayouts, seen);
							} finally {
								e.getValue().drop();
							}
						}
					} catch (Throwable t) {
						System.out.println("[mcopt] shade: own terrain pipeline prewarm failed: " + t);
					}
					if (PREWARM_LEFT.decrementAndGet() == 0) {
						System.out.println(String.format("[mcopt] shade: own terrain pipelines prewarmed in the background: %d for %d stage variants in %.1f s (from frame %d)",
							PREWARM_BUILT.get(), all.size(), (System.nanoTime() - prewarmT0) / 1e9, round));
					}
				};
				if (e.getKey().bits == activeOpaque || e.getKey().bits == activeTranslucent) queue(task, true);
				else if (!gi) queue(task, false);
				else if (!mcopt.metal.shade.ShadeCompile.background(task)) COMPILER.execute(task);
			});
		}
	}

	/** OwnTerrain.drawTranslucent, before its first draw: the water module's scene copy (once per pass). */
	public static void beforeTranslucent(Object encoder) {
		MetalBridge.captureWater(encoder);
	}

	/** -Dmcopt.shade.ownUoccGate=true: the P2 gate (uocc off while TAAU's sub-rect is smaller than its textures), for A/B. */
	private static final boolean UOCC_GATE = Boolean.getBoolean("mcopt.shade.ownUoccGate");

	/**
	 * OwnFrag's configuration this frame: true to draw it without the two-phase unit occlusion (uocc), while TAAU's world target
	 * stands in for the main target with a live sub-rect smaller than its textures. Off by default since P5: the tests map units
	 * onto the live sub-rect (mcown.m ownShadeSubRect), so uocc runs under TAAU and dynamic resolution too.
	 */
	public static boolean noUocc() {
		if (!UOCC_GATE || !ShadeTaa.ON) return false;
		ShadeTaa t = ShadeTaa.current();
		return t != null && t.swapped() && (t.width(Integer.MAX_VALUE) < t.allocWidth() || t.height(Integer.MAX_VALUE) < t.allocHeight());
	}
}
