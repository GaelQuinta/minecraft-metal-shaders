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
 * warm-up (user-initiated while no world frame is drawn, utility in a world) builds the preparation, the pipelines the
 * player's settings can ask for (the quality level's and the features switched on) and the two the render thread builds
 * itself, and drops them: the game's own code then finds them in the cache. Its compiles in play, the preparation's
 * included, run at utility too.
 *
 * <p>mcopt.shade.ptgi.test.warmup (default true) false: no warm-up, and the preparation at user-initiated as before. With
 * path tracing off nothing here runs: no compile, no thread, no file. Any failure only means the game compiles as before.
 */
public final class GiWarmUp {
	static final String KEY = "mcopt.shade.ptgi.test.warmup";
	/**
	 * A per-machine binary archive of the ray and composition pipelines under the game directory (mcgiarchive.h), on by
	 * default: read before the first compile of a session, written back only when pipelines were added to it, a few seconds
	 * after a warm-up ends or path tracing stops (saveArchive). Its name carries the shader source's hash, the GPU and the OS
	 * build, so a mod, GPU or macOS change starts a new one (the old ones are deleted) and a file that cannot be read is
	 * replaced.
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
			ALSO = handle("mc_gipixel_warm_also", FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			ARCHIVE_OPEN = handle("mc_gipixel_archive_open", FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_LONG)),
			ARCHIVE_SAVE = handle("mc_gipixel_archive_save", FunctionDescriptor.of(JAVA_INT)),
			FREES_WAIT = handle("mc_gipixel_frees_wait", FunctionDescriptor.of(JAVA_INT, JAVA_INT)),
			WARM_QOS = handle("mc_gipixel_warm_qos", FunctionDescriptor.ofVoid(JAVA_INT));
	}

	// ---- progress, said on screen (never silent) -----------------------------------------------------------------------
	/** The warm-up's state as the report thread last read it: running, built, of total, failed; and when it ended. */
	private static volatile boolean running, high;
	private static volatile int built, total, failedCount;
	private static volatile long endedNs, lastTracedNs, noticeNs, lastWorldNs;
	private static boolean noticeShown, failureShown;

	/**
	 * Whether the warm-up runs at the high QoS (title and loading screens: no world frame drawn) or the low one (a world on
	 * screen). In a world it always stays low, traced frames or not: the builds a frame waits for start at user-initiated
	 * (giUrgentQos, mcgipixel.m), and a raised warm-up of hundreds of pipelines queued ahead of them in Metal's compiler, so
	 * that nothing was traced because the warm-up was ahead, and the warm-up stayed ahead because nothing was traced.
	 */
	private static synchronized void priority(boolean on) {
		if (high == on) return;
		high = on;
		try {
			Native.WARM_QOS.invokeExact(on ? 1 : 0);
		} catch (Throwable t) {
			// (its QoS as it was)
		}
	}

	/** "preparing shaders 120 of 195", or "" when nothing is being prepared. */
	static String progressText() {
		if (!running) return "";
		return total > 0 ? String.format(Locale.ROOT, ShadeLang.t("preparando sombreadores %d de %d", "preparing shaders %d of %d"), built, total)
			: ShadeLang.t("preparando sombreadores", "preparing shaders");
	}

	/** The F3 GI line (ShadePathGi.debugLines): progress, or the failure. */
	static String debugPart() {
		String p = progressText();
		if (!p.isEmpty()) return p;
		return failedCount > 0 ? String.format(Locale.ROOT, ShadeLang.t("%d sombreadores fallaron (ver el registro)", "%d shaders failed to build (see the log)"), failedCount) : "";
	}

	/** ShadePixelGi.resolve: a frame was drawn with path tracing. */
	static void traced() {
		lastTracedNs = System.nanoTime();
	}

	/** Whether traced light is on screen: a frame was drawn with path tracing in the last half second. */
	static boolean tracedRecently() {
		long t = lastTracedNs;
		return t != 0 && System.nanoTime() - t < 500_000_000L;
	}

	/** Whether the last warm-up ended with pipelines that failed to build. */
	static boolean failed() {
		return failedCount > 0 && !running;
	}

	/**
	 * What path tracing is preparing, in the words of the action bar's line, for the settings page's status row and the held
	 * loading screen (GiLoadHold): the tracer, the scene, the shaders (with the warm-up's count while it runs), or "ready" once
	 * traced light is on screen; why nothing is traced where the camera is, or the failure.
	 */
	static String phase() {
		if (tracedRecently()) return ShadeLang.t("listo", "ready");
		if (failed()) return debugPart();
		if (ShadePathGi.failed()) return ShadeLang.t("detenido por un error", "stopped after an error");
		if (!ShadePixelGi.tracerReady()) return ShadeLang.t("preparando el trazador", "preparing the tracer");
		if (!ShadePathGi.running()) return ShadeLang.t("sin trazar aquí", "not traced here");
		if (!ShadePathGi.ready()) return ShadeLang.t("preparando la escena", "preparing the scene");
		String p = progressText();
		return p.isEmpty() ? ShadeLang.t("preparando sombreadores", "preparing shaders") : p;
	}

	/**
	 * ShadePathGi, every world frame with path tracing switched on and able to run: the warm-up's rest goes on at the low
	 * QoS (inWorld), and one for settings changed meanwhile starts once the last has ended; while frames are not traced, the
	 * action bar says that shaders are being prepared, with the progress (as the K key's line), once a second; a failure is
	 * said once.
	 */
	static void worldFrame() {
		long now = System.nanoTime();
		boolean tracing = now - lastTracedNs < 500_000_000L;
		inWorld();
		if (pending != null && !running) startPending(); // (the settings changed while the last warm-up ran)
		var mc = net.minecraft.client.Minecraft.getInstance();
		if (mc.player == null) return;
		if (failedCount > 0 && !failureShown) {
			failureShown = true;
			mc.player.sendOverlayMessage(net.minecraft.client.Options.genericValueLabel(net.minecraft.network.chat.Component.literal(ShadeGiOptions.PATH_TRACING.caption()),
				net.minecraft.network.chat.Component.literal(debugPart())));
			return;
		}
		if (tracing) {
			if (noticeShown) {
				noticeShown = false;
				mc.player.sendOverlayMessage(net.minecraft.client.Options.genericValueLabel(net.minecraft.network.chat.Component.literal(ShadeGiOptions.PATH_TRACING.caption()),
					net.minecraft.network.chat.Component.literal(ShadeLang.t("listo", "ready"))));
			}
			return;
		}
		if (now - noticeNs < 1_000_000_000L) return;
		noticeNs = now;
		noticeShown = true;
		String p = progressText();
		mc.player.sendOverlayMessage(net.minecraft.client.Options.genericValueLabel(net.minecraft.network.chat.Component.literal(ShadeGiOptions.PATH_TRACING.caption()),
			net.minecraft.network.chat.Component.literal(p.isEmpty() ? ShadeLang.t("preparando sombreadores", "preparing shaders") : p)));
	}

	/**
	 * ShadePathGi.frame, every world frame (path tracing on or off): the warm-up's rest at the low QoS. The report thread
	 * raises it again once no world frame has been drawn for a second (a loading screen, the title screen).
	 */
	static void inWorld() {
		lastWorldNs = System.nanoTime();
		if (high) priority(false);
	}

	/** PathGiTitleScreenMixin, every title-screen frame: one small line top left while the warm-up runs, and after it a while. */
	public static void titleLine(net.minecraft.client.gui.GuiGraphicsExtractor graphics) {
		if (running) priority(true); // (back at the title screen: the rest at the high QoS again)
		if (pending != null && !running) startPending();
		String text;
		if (running) text = progressText();
		else if (failedCount > 0) text = debugPart();
		else if (endedNs != 0 && System.nanoTime() - endedNs < 5_000_000_000L) text = ShadeLang.t("sombreadores listos", "shaders ready");
		else return;
		var font = net.minecraft.client.Minecraft.getInstance().font;
		graphics.text(font, ShadeGiOptions.PATH_TRACING.caption() + ": " + text, 2, 2, failedCount > 0 && !running ? 0xFFFF5555 : 0xFFA0A0A0, true);
	}

	private static boolean on() {
		return Live.b(KEY, true);
	}

	/** Before a preparation or a warm-up: the preparation queue's QoS, utility with the warm-up on (once it changes). */
	static void configure() throws Throwable {
		if (!archiveTried && Live.b(ARCHIVE, true)) openArchive();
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
			priority(true); // (nothing on the title screen needs the frame time)
			int features = features();
			start(0, "at the title screen", features, alsoSets(features));
		} catch (Throwable t) {
			System.out.println("[mcopt] PTGI shaders: no warm-up: " + t);
		}
	}

	/** The settings the last warm-up was started for: its features, then its "also" sets (null: none started yet). */
	private static int[] startedFor;
	/** Settings met while a warm-up ran that it was not for: started once it has ended (render thread), the latest only. */
	private static volatile int[] pending;

	/**
	 * ShadePixelGi.prepare: path tracing starts in a world (entered with it on, or switched on). A warm-up for the same
	 * settings is left alone, running or finished (switching path tracing off and on restarts nothing); one for other
	 * settings is started, after the running one if one runs (the new list is then mostly cache hits, a few milliseconds
	 * each: simpler and as safe as cancelling the rest of the old one). Never throws.
	 */
	static void started(long ctx) {
		try {
			if (!on()) return;
			int features = features();
			int[] also = alsoSets(features);
			int[] key = key(features, also);
			if (running) {
				pending = java.util.Arrays.equals(key, startedFor) ? null : key;
				return;
			}
			if (java.util.Arrays.equals(key, startedFor)) return; // (finished for these settings: nothing to do)
			Native.RESET.invokeExact(); // (a finished warm-up was for the settings then; this one is for the settings now)
			start(ctx, "as path tracing starts", features, also);
		} catch (Throwable t) {
			System.out.println("[mcopt] PTGI shaders: no warm-up: " + t);
		}
	}

	private static int[] key(int features, int[] also) {
		int[] key = new int[also.length + 1];
		key[0] = features;
		System.arraycopy(also, 0, key, 1, also.length);
		return key;
	}

	/** Render thread, once the warm-up has ended: the one for the settings met meanwhile (the device the system's). */
	private static void startPending() {
		int[] key = pending;
		pending = null;
		if (key == null || java.util.Arrays.equals(key, startedFor)) return;
		try {
			Native.RESET.invokeExact();
			start(0, "for the settings changed meanwhile", key[0], java.util.Arrays.copyOfRange(key, 1, key.length));
		} catch (Throwable t) {
			System.out.println("[mcopt] PTGI shaders: no warm-up: " + t);
		}
	}

	private static void start(long ctx, String when, int features, int[] also) throws Throwable {
		configure();
		try (MemoryStack stack = MemoryStack.stackPush()) {
			Native.ALSO.invokeExact(MemoryUtil.memAddress(stack.ints(also)), also.length);
		}
		ByteBuffer source = MemoryUtil.memUTF8(ShadePixelGi.shaderSource());
		int started;
		try {
			started = (int) Native.WARM.invokeExact(ctx, MemoryUtil.memAddress(source), features, ShadeConfig.HDR_FORMAT);
		} finally {
			MemoryUtil.memFree(source);
		}
		if (started == 0) return; // (one is running, or this GPU cannot trace)
		startedFor = key(features, also);
		long t0 = System.nanoTime();
		built = failedCount = total = 0;
		running = true;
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
				if (System.nanoTime() - lastWorldNs > 1_000_000_000L) priority(true); // (no world frame: a loading or the title screen)
				Native.STATUS.invokeExact(out);
				for (int i = 0; i < 6; i++) s[i] = MemoryUtil.memGetDouble(out + 8L * i);
				total = (int) s[3];
				built = (int) s[4] + (int) s[5];
			} while (s[0] == 1 && System.nanoTime() - t0 < 600_000_000_000L);
			failedCount = (int) s[5];
			running = false;
			endedNs = System.nanoTime();
			if (s[5] > 0) System.err.println(String.format(Locale.ROOT, "[mcopt] PTGI shaders: ERROR: %d of %d pipelines failed to build (each named above): path tracing runs without the features that need them",
				(int) s[5], (int) s[3]));
			System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI shaders: warm-up %s %s in %.1f s (tracer preparation %.1f s, %d of %d later pipelines%s)",
				when, s[0] == 1 ? "still running" : "done", s[2] / 1e3, s[1] / 1e3, (int) s[4], (int) s[3],
				s[5] > 0 ? ", " + (int) s[5] + " failed" : ""));
		} catch (Throwable e) {
			// (only the log line is lost)
		}
		running = false;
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

	private static boolean saveScheduled;

	/**
	 * Writes the archive back if pipelines were added to it since it was read or last written (after a warm-up;
	 * ShadePixelGi.close), once, a few seconds later and off the calling thread: requests meanwhile join that one write, and
	 * one made while a warm-up runs is left to the warm-up's end. Before writing it waits (a while at most) for tracers
	 * still being freed in the background (mc_gipixel_free), whose last builds add to it. Never throws.
	 */
	static synchronized void saveArchive() {
		if (!archiveOpen || saveScheduled) return;
		saveScheduled = true;
		Thread t = new Thread(() -> {
			try {
				Thread.sleep(3000);
				synchronized (GiWarmUp.class) {
					saveScheduled = false;
				}
				if (running) return; // (its end asks again)
				int unused = (int) Native.FREES_WAIT.invokeExact(30_000);
				int added = (int) Native.ARCHIVE_SAVE.invokeExact();
				if (added > 0) System.out.println("[mcopt] PTGI shaders: binary archive written (" + added + " pipelines added)");
			} catch (Throwable e) {
				// (the archive is only a cache)
			}
		}, "mcopt-ptgi-archive");
		t.setDaemon(true);
		t.setPriority(Thread.MIN_PRIORITY);
		t.start();
	}

	/** A knob as the session will use it: the player's value, else the quality level's, else the reader's default. */
	/** features(level): the quality level whose values the knobs take where the player set none (-1: the one in effect). */
	private static int warmLevel = -1;

	private static String knob(int k, String def) {
		String v;
		if (warmLevel >= 0) {
			v = ShadeGiQuality.handSet(k);
			if (v == null) v = GiBudget.levelValue(warmLevel, k);
		} else {
			v = System.getProperty(GiBudget.KNOBS[k]);
			if (v == null) v = ShadeGiQuality.levelValue(k);
		}
		return v == null ? def : v.trim();
	}

	private static boolean feature(int f) {
		return Boolean.parseBoolean(knob(GiBudget.FEATURE0 + f, Boolean.toString(GiBudget.FEATURE_DEFAULTS[f])));
	}

	/** features() as another quality level would have them (the player's own values kept). */
	static int features(int level) {
		warmLevel = level;
		try {
			return features();
		} finally {
			warmLevel = -1;
		}
	}

	/**
	 * The settings a warm-up also lists the pipelines of, after the current ones (mc_gipixel_warm_also): the other quality
	 * levels, so that switching level finds its pipelines built, and while an A/B binding has a key (GiTestKey.abBound), the
	 * light cache, shared bounces and the young clamp each the other way; and the young paths the other way (the page's
	 * Catch-up rays, off by default), so that turning that row on or off builds nothing in front of the player, the compute
	 * filter's skipping kernels included (those the render thread would otherwise build).
	 */
	private static int[] alsoSets(int features) {
		java.util.List<Integer> sets = new java.util.ArrayList<>();
		if (ShadeExperimental.PTGI_DEV || GiAbKey.bound()) { // (the play build's A/B keys: both states built)
			int cache = 1 << 27 | 1 << 28;
			sets.add((features & 1 << 27) != 0 ? features & ~cache : features | cache);
			sets.add(features ^ 1 << 23);
			sets.add(features ^ 1 << 21);
		}
		int young = 3 << 19; // (GI_WARM_YOUNG and GI_WARM_YOUNG_SKIP: both parts, as the row turns them on)
		sets.add((features & young) != 0 ? features & ~young : features | young);
		// (the bounce light's resolution, a trial: its pipelines the other way while its row is shown)
		if (ShadeExperimental.PTGI_DEV || System.getProperty(ShadePixelGi.BOUNCE_SCALE) != null) sets.add(features ^ 1 << 29);
		int current = ShadeGiQuality.level();
		for (int l = GiBudget.ULTRA; l >= GiBudget.PERFORMANCE; l--) if (l != current) sets.add(features(l));
		return sets.stream().mapToInt(Integer::intValue).toArray();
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
			| (Live.b(ShadePixelGi.LIGHT_CACHE, false) && ShadePixelGi.lightCacheBounce() ? 1 << 28 : 0)
			| (ShadePixelGi.bounceScale() < 100 ? 1 << 29 : 0);
	}
}
