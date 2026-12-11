// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.invoke.MethodHandle;
import java.nio.ByteBuffer;
import java.util.Locale;
import mcopt.metal.MetalBridge;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import static java.lang.foreign.ValueLayout.*;

/**
 * Path tracing's shaders compiled before they are needed (mcgiwarm.h). With Metal's shader cache cold (the first launch, the
 * first after a mod or macOS update) the tracer's preparation takes about 4 to 5 s and each later pipeline 0.4 to 1.9 s, and
 * compiling them while playing slows the game's own threads; with the cache warm all of it takes milliseconds
 * (tools/shade/giwarm). So at the title screen, when path tracing is on, and when it is switched on in play, a background
 * warm-up at QoS utility builds the preparation, the pipelines the player's settings can ask for (the quality level's and
 * the features switched on) and the two the render thread builds itself, and drops them: the game's own code then finds
 * them in the cache. Its compiles in play, the preparation's included, run at utility too.
 *
 * <p>mcopt.shade.ptgi.test.warmup (default true) false: no warm-up, and the preparation at user-initiated as before. With
 * path tracing off nothing here runs: no compile, no thread, no file. Any failure only means the game compiles as before.
 */
public final class GiWarmUp {
	static final String KEY = "mcopt.shade.ptgi.test.warmup";
	/**
	 * A per-machine binary archive of the ray and composition pipelines under the game directory (mcgiarchive.h), off by
	 * default: read before the first compile of a session, written back after a warm-up and when path tracing stops.
	 */
	static final String ARCHIVE = "mcopt.shade.ptgi.test.archive";
	private static boolean configured, lowered, titleTried, archiveTried, archiveOpen;

	private GiWarmUp() {}

	private static final class Native {
		static MethodHandle handle(String name, FunctionDescriptor d) {
			return Linker.nativeLinker().downcallHandle(MetalBridge.library().find(name).orElseThrow(), d);
		}
		static final MethodHandle WARM = handle("mc_gipixel_warm", FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT)),
			STATUS = handle("mc_gipixel_warm_status", FunctionDescriptor.ofVoid(JAVA_LONG)),
			RESET = handle("mc_gipixel_warm_reset", FunctionDescriptor.ofVoid()),
			QOS = handle("mc_gipixel_pipeline_qos", FunctionDescriptor.ofVoid(JAVA_INT)),
			ARCHIVE_OPEN = handle("mc_gipixel_archive_open", FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_LONG)),
			ARCHIVE_SAVE = handle("mc_gipixel_archive_save", FunctionDescriptor.of(JAVA_INT));
	}

	private static boolean on() {
		return Live.b(KEY, true);
	}

	/** Before a preparation or a warm-up: the preparation queue's QoS, utility with the warm-up on (once it changes). */
	static void configure() throws Throwable {
		if (!archiveTried && Live.b(ARCHIVE, false)) openArchive();
		boolean on = on();
		if (configured && on == lowered) return;
		Native.QOS.invokeExact(on ? 1 : 0);
		configured = true;
		lowered = on;
	}

	/**
	 * ShadeMsl.prewarm: whether the world pipelines' variants for path tracing's capture targets are built with the others
	 * when a pipeline compiles (the start-up reload's workers), although path tracing is not running yet: with the warm-up
	 * on and path tracing switched on and able to run. Otherwise the first traced frames build them on the render thread.
	 */
	static boolean prewarmCapture() {
		try {
			return on() && Live.b(ShadePathGi.KEY, false) && ShadePathGi.enabled();
		} catch (Throwable t) {
			return false;
		}
	}

	/** ShadeTerrain.giReady: whether own terrain's path-tracing pipelines are built before the first traced frame. */
	public static boolean terrainGate() {
		return on();
	}

	/** PathGiTitleScreenMixin: the title screen opened. The first time, with path tracing on and able to run, a warm-up. */
	public static void titleScreen() {
		if (titleTried) return;
		titleTried = true;
		try {
			if (!ShadeExperimental.PTGI || !Shade.ENABLED || !ShadeCompile.PARALLEL || !on() || !ShadePathGi.enabled()) return;
			start(0, "at the title screen");
		} catch (Throwable t) {
			System.out.println("[mcopt] PTGI shaders: no warm-up: " + t);
		}
	}

	/** ShadePixelGi.prepare: path tracing starts in a world (entered with it on, or switched on). Never throws. */
	static void started(long ctx) {
		try {
			if (!on()) return;
			Native.RESET.invokeExact(); // (a finished warm-up was for the settings then; this one is for the settings now)
			start(ctx, "as path tracing starts");
		} catch (Throwable t) {
			System.out.println("[mcopt] PTGI shaders: no warm-up: " + t);
		}
	}

	private static void start(long ctx, String when) throws Throwable {
		configure();
		int features = features();
		ByteBuffer source = MemoryUtil.memUTF8(ShadePixelGi.shaderSource());
		int started;
		try {
			started = (int) Native.WARM.invokeExact(ctx, MemoryUtil.memAddress(source), features, ShadeConfig.HDR_FORMAT);
		} finally {
			MemoryUtil.memFree(source);
		}
		if (started == 0) return; // (one is running, or this GPU cannot trace)
		long t0 = System.nanoTime();
		Thread t = new Thread(() -> report(when, t0), "mcopt-ptgi-warmup");
		t.setDaemon(true);
		t.setPriority(Thread.MIN_PRIORITY);
		t.start();
	}

	/** Waits for the warm-up and logs one line (the thread ends with it). */
	private static void report(String when, long t0) {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long out = stack.nmalloc(8, 6 * 8);
			double[] s = new double[6];
			do {
				Thread.sleep(250);
				Native.STATUS.invokeExact(out);
				for (int i = 0; i < 6; i++) s[i] = MemoryUtil.memGetDouble(out + 8L * i);
			} while (s[0] == 1 && System.nanoTime() - t0 < 600_000_000_000L);
			System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI shaders: warm-up %s %s in %.1f s (tracer preparation %.1f s, %d of %d later pipelines%s)",
				when, s[0] == 1 ? "still running" : "done", s[2] / 1e3, s[1] / 1e3, (int) s[4], (int) s[3],
				s[5] > 0 ? ", " + (int) s[5] + " failed: the game builds those as before" : ""));
		} catch (Throwable e) {
			// (only the log line is lost)
		}
		saveArchive();
	}

	/** The archive for this shader source, GPU and OS build (mcgiarchive.h), once a session. Logs what it found. */
	private static void openArchive() {
		archiveTried = true;
		try (MemoryStack stack = MemoryStack.stackPush()) {
			byte[] digest = java.security.MessageDigest.getInstance("SHA-256").digest(ShadePixelGi.shaderSource().getBytes(java.nio.charset.StandardCharsets.UTF_8));
			String hash = java.util.HexFormat.of().formatHex(digest, 0, 8);
			String dir = net.fabricmc.loader.api.FabricLoader.getInstance().getGameDir().resolve("mcopt-cache").resolve("ptgi").toString();
			int r = (int) Native.ARCHIVE_OPEN.invokeExact(MemoryUtil.memAddress(stack.UTF8(dir)), MemoryUtil.memAddress(stack.UTF8(hash)));
			archiveOpen = r != 0;
			System.out.println("[mcopt] PTGI shaders: binary archive " + (r == 1 ? "read" : r == 2 ? "started" : "unavailable") + " (" + ARCHIVE + ")");
		} catch (Throwable t) {
			System.out.println("[mcopt] PTGI shaders: no binary archive: " + t);
		}
	}

	/** Writes the archive back if it grew (after a warm-up; ShadePixelGi.close), off the calling thread. Never throws. */
	static void saveArchive() {
		if (!archiveOpen) return;
		Thread t = new Thread(() -> {
			try {
				int added = (int) Native.ARCHIVE_SAVE.invokeExact();
				if (added > 0) System.out.println("[mcopt] PTGI shaders: binary archive written (" + added + " pipelines added)");
			} catch (Throwable e) {
				// (the archive is only a cache)
			}
		}, "mcopt-ptgi-archive");
		t.setDaemon(true);
		t.start();
	}

	/** A knob as the session will use it: the player's value, else the quality level's, else the reader's default. */
	private static String knob(int k, String def) {
		String v = System.getProperty(GiBudget.KNOBS[k]);
		if (v == null) v = ShadeGiQuality.levelValue(k);
		return v == null ? def : v.trim();
	}

	private static boolean feature(int f) {
		return Boolean.parseBoolean(knob(GiBudget.FEATURE0 + f, Boolean.toString(GiBudget.FEATURE_DEFAULTS[f])));
	}

	/** mcgiwarm.h's GI_WARM_* bits for the settings in effect (what mc_gipixel_warm_census lists the pipelines of). */
	static int features() {
		boolean water = feature(GiBudget.WATER), player = water && feature(GiBudget.PLAYER), materials = feature(GiBudget.MATERIALS);
		boolean moving = Live.b("mcopt.shade.ptgi.blockLights", true) && Boolean.parseBoolean(knob(GiBudget.MOVING, "true"));
		boolean actors = player || feature(GiBudget.PLAYER_LIGHT) || Boolean.parseBoolean(knob(GiBudget.MODELS, "false"));
		String scale = knob(GiBudget.SCALE, "auto");
		float samples = 1;
		try {
			samples = Float.parseFloat(knob(GiBudget.PIXEL_SAMPLES, "1"));
		} catch (NumberFormatException ignored) {
		}
		boolean portals = Live.b("mcopt.shade.ptgi.portals", true) && Live.b("mcopt.shade.ptgi.windowSun", true);
		return (actors ? 1 : 0) | (actors && moving && feature(GiBudget.ENTITIES) ? 1 << 1 : 0) | (materials ? 1 << 2 : 0)
			| (feature(GiBudget.HIGHLIGHTS) ? 1 << 3 : 0) | (water ? 1 << 4 : 0) | (water && feature(GiBudget.GLASS) ? 1 << 5 : 0) | (player ? 1 << 6 : 0)
			| (feature(GiBudget.ROUGH) ? 1 << 7 : 0) | (Boolean.parseBoolean(knob(GiBudget.POLISHED, "false")) ? 1 << 8 : 0)
			| (Boolean.parseBoolean(knob(GiBudget.DISTANT, "false")) ? 1 << 9 : 0) | (feature(GiBudget.PAIRED) ? 1 << 10 : 0) | (feature(GiBudget.MANY) ? 1 << 11 : 0)
			| (feature(GiBudget.LOOK_CLOUD_SUN) ? 1 << 12 : 0) | (Live.b(GiTestKey.LIGHT_MEMORY, false) ? 1 << 13 : 0) | (Math.round(4 * samples) == 4 ? 1 << 14 : 0)
			| (!scale.equals("100") ? 1 << 15 : 0) | (Live.b(ShadePixelGi.LEAF_LIGHT, false) ? 1 << 16 : 0)
			| (Live.b(ShadePixelGi.LOOK_EMITTERS, true) ? 1 << 17 : 0) | (portals && Live.b("mcopt.shade.ptgi.windowSunCache", true) ? 1 << 18 : 0)
			| (ShadePixelGi.youngPaths() & 3) << 19 | (Live.b(ShadePixelGi.YOUNG_CLAMP, true) ? 1 << 21 : 0) | (ShadePixelGi.youngPrior() > 0 ? 1 << 22 : 0)
			| (feature(GiBudget.BOUNCE_REUSE) ? 1 << 23 : 0) | (water && Live.b(GiTestKey.MIRROR_MOBS, true) ? 1 << 24 : 0)
			| (water && Live.b(GiTestKey.MIRROR_HISTORY, true) ? 1 << 25 : 0) | (Live.b(ShadePixelGi.PANE_LIGHT, true) ? 1 << 26 : 0)
			| (Live.b(ShadePixelGi.LIGHT_CACHE, false) ? 1 << 27 : 0)
			| (Live.b(ShadePixelGi.LIGHT_CACHE, false) && Live.b(ShadePixelGi.LIGHT_CACHE_BOUNCE, false) ? 1 << 28 : 0);
	}
}
