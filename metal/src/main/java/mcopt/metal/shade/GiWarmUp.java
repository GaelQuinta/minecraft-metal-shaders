// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.io.IOException;
import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.invoke.MethodHandle;
import java.nio.ByteBuffer;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.SecureDirectoryStream;
import java.nio.file.attribute.BasicFileAttributeView;
import java.util.Locale;
import java.util.regex.Pattern;
import mcopt.metal.MetalBridge;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import static java.lang.foreign.ValueLayout.*;
import static java.nio.file.LinkOption.NOFOLLOW_LINKS;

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
	 * A per-machine binary archive of the ray and composition pipelines under the game directory (mcgiarchive.h), off by
	 * default since 18 December 2026: opened in the background at the first compile, written back only when pipelines were
	 * added to it, a few seconds after a warm-up ends or path tracing stops (saveArchive). Its name carries the shader source's
	 * hash, the GPU and the OS build, so a mod, GPU or macOS change starts a new one (the old ones are deleted) and a file that
	 * cannot be read is replaced. Off because every archive given a pipeline leaves a working folder of its size (hundreds of
	 * MB) in the user's cache (com.apple.gpuarchiver under the Java process's cache folder) that Metal removes neither when
	 * the archive is released nor when the process exits (macOS 27.2), one or two a session; and Metal's own shader cache
	 * already keeps the same pipelines. Off, the files an earlier version wrote are deleted (dropArchives).
	 */
	static final String ARCHIVE = "mcopt.shade.ptgi.test.archive";
	/**
	 * Needed now first (mcgiwarm.h, default true, read as a warm-up starts): the warm-up starts no new pipeline while one a
	 * frame waits for, or the tracer's preparation, is being built, and leaves four of Metal's concurrent compiles to them.
	 * false: every slot, no gate, as before.
	 */
	static final String GATE = "mcopt.shade.ptgi.test.warmGate";
	private static boolean configured, lowered, titleTried, archiveTried, archiveDropped;
	private static volatile boolean archiveOpen;
	// A file read this session and not yet written anew (mcgiarchive.h); and whether a warm-up completed its full list
	private static volatile boolean archiveRead, warmDone;

	private GiWarmUp() {}

	private static final class Native {
		static MethodHandle handle(String name, FunctionDescriptor d) {
			return Linker.nativeLinker().downcallHandle(MetalBridge.library().find(name).orElseThrow(), d);
		}
		static final MethodHandle WARM = handle("mc_gipixel_warm", FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT)),
			STATUS = handle("mc_gipixel_warm_status", FunctionDescriptor.ofVoid(JAVA_LONG)),
			RESET = handle("mc_gipixel_warm_reset", FunctionDescriptor.ofVoid()),
			CANCEL = handle("mc_gipixel_warm_cancel", FunctionDescriptor.ofVoid()),
			QOS = handle("mc_gipixel_pipeline_qos", FunctionDescriptor.ofVoid(JAVA_INT)),
			ALSO = handle("mc_gipixel_warm_also", FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			ARCHIVE_OPEN = handle("mc_gipixel_archive_open", FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_LONG)),
			ARCHIVE_SAVE = handle("mc_gipixel_archive_save", FunctionDescriptor.of(JAVA_INT)),
			ARCHIVE_ANEW = handle("mc_gipixel_archive_anew", FunctionDescriptor.of(JAVA_INT, JAVA_LONG)),
			FREES_WAIT = handle("mc_gipixel_frees_wait", FunctionDescriptor.of(JAVA_INT, JAVA_INT)),
			WARM_QOS = handle("mc_gipixel_warm_qos", FunctionDescriptor.ofVoid(JAVA_INT)),
			WARM_GATE = handle("mc_gipixel_warm_gate", FunctionDescriptor.ofVoid(JAVA_INT)),
			URGENT = handle("mc_gipixel_urgent_status", FunctionDescriptor.ofVoid(JAVA_LONG)),
			URGENT_HOLD = handle("mc_gipixel_urgent_hold", FunctionDescriptor.ofVoid(JAVA_INT)),
			FRAME_FEATURES = handle("mc_gipixel_frame_features", FunctionDescriptor.ofVoid(JAVA_INT, JAVA_INT)),
			PREPARE_URGENT = handle("mc_gipixel_prepare_urgent", FunctionDescriptor.ofVoid(JAVA_INT)),
			PREPARE_STEPS = handle("mc_gipixel_prepare_steps", FunctionDescriptor.ofVoid(JAVA_LONG)),
			REMEMBER = handle("mc_gipixel_remember", FunctionDescriptor.ofVoid(JAVA_LONG)),
			REMEMBERED_EXPORT = handle("mc_gipixel_remembered_export", FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_INT)),
			REMEMBERED_IMPORT = handle("mc_gipixel_remembered_import", FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			WAITED = handle("mc_gipixel_waited", FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_INT));
	}

	// ---- progress, said on screen (never silent) -----------------------------------------------------------------------
	/** The warm-up's state as the report thread last read it: running, built, of total, failed; and when it ended. */
	private static volatile boolean running, stopping, high;
	private static boolean cancelled = true;
	private static long runId;
	private static volatile int built, total, failedCount;
	private static volatile long endedNs, lastTracedNs, lastWorldNs;
	private static boolean failureShown;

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
		if (!running || stopping) return "";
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
		if (firstTracedNs == 0) firstTracedNs = lastTracedNs;
		else if (!frameSetWritten) {
			// the union of what the frames drew with over the session's first minute, settled variants included, then written
			if (lastTracedNs - rememberedNs > 2_000_000_000L) {
				rememberedNs = lastTracedNs;
				try {
					Native.REMEMBER.invokeExact(ShadePixelGi.tracer());
				} catch (Throwable t) {
					// (the file then holds less)
				}
			}
			if (lastTracedNs - firstTracedNs > 60_000_000_000L) writeFrameSet();
		}
		if (!timelineSaid) {
			long base = firstWorldNs != 0 ? firstWorldNs : lastTracedNs;
			if (detailLog()) {
				timeline("at the first traced frame");
				// what the frames before it were not traced for, then the pipelines they waited for (at most 12 lines in all)
				int lines = 0;
				for (var e : NOT_TRACED.entrySet()) {
					if (lines++ == 5) break;
					long[] r = e.getValue();
					System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI start-up not traced for %s: frames %+.1f to %+.1f s (%d)", e.getKey(),
						(r[0] - base) / 1e9, (r[1] - base) / 1e9, r[2]));
				}
				logWaited("before the first traced frame (s from the world's first frame)", base, 12 - lines);
			} else {
				firstTracedLine(base);
				logWaited("", base, 0); // (the wait ledger cleared, as the lines above leave it)
			}
			timelineSaid = true;
		}
	}

	/**
	 * The start-up's detailed lines (the timeline, the not-traced reasons, the wait ledger, own terrain's twins, the first
	 * frame's set and the binary archive): with the developer switch, or this test switch (read live; default false). Without
	 * either, one line says when traced light came (firstTracedLine); failures and errors are logged either way.
	 */
	static final String STARTUP_LOG = "mcopt.shade.ptgi.test.startupLog";

	/** Whether the start-up's detailed lines are logged (STARTUP_LOG). Never throws. */
	public static boolean detailLog() {
		try {
			return ShadeExperimental.PTGI_DEV || Live.b(STARTUP_LOG, false);
		} catch (Throwable t) {
			return false;
		}
	}

	/**
	 * The one start-up line without the detailed ones: how long traced light took, from the world's first frame (or from path
	 * tracing switched on, when that was over a second later), and when it took 5 s or more the reason frames waited longest
	 * for. Render thread; never throws.
	 */
	private static void firstTracedLine(long base) {
		try {
			long now = lastTracedNs;
			boolean switched = startUpNs != 0 && startUpNs - base > 1_000_000_000L;
			double s = (now - (switched ? startUpNs : base)) / 1e9;
			String why = "";
			if (s >= 5) {
				long longest = 0;
				for (var e : NOT_TRACED.entrySet()) {
					long[] r = e.getValue();
					if (r[1] - r[0] > longest) {
						longest = r[1] - r[0];
						why = String.format(Locale.ROOT, "; the longest wait, %.1f s, was for %s", longest / 1e9,
							e.getKey().replace(" (below)", "").replaceFirst("^the terrain gate: (.*)$", "the terrain gate ($1)"));
					}
				}
			}
			System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI: traced light %.1f s after %s%s", s,
				switched ? "path tracing was switched on" : "the world's first frame", why));
		} catch (Throwable t) {
			// (only the log line is lost)
		}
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
	 * What path tracing is preparing, for the settings page's status row and the progress bar's line (progressBar): the
	 * tracer, the scene, the shaders (with the count of those the frames have asked for), or "ready" once traced light is on
	 * screen; why nothing is traced where the camera is, or the failure.
	 */
	static String phase() {
		if (tracedRecently()) return ShadeLang.t("listo", "ready");
		if (failed()) return debugPart();
		if (ShadePathGi.failed()) return ShadeLang.t("detenido por un error", "stopped after an error");
		if (!ShadePixelGi.tracerReady()) return ShadeLang.t("preparando el trazador", "preparing the tracer");
		if (!ShadePathGi.running()) return ShadeLang.t("sin trazar aquí", "not traced here");
		if (!ShadePathGi.ready()) return ShadeLang.t("preparando la escena", "preparing the scene");
		return neededText();
	}

	/**
	 * "preparing shaders 12 of 31": the builds the frames have asked for since the tracer's preparation (needed now, tens),
	 * not the warm-up's background list (hundreds, F3 and the title screen keep that count); "preparing shaders" while none
	 * is in flight (own terrain's pipelines, or between two frames' requests).
	 */
	static String neededText() {
		int[] n = needed();
		int done = n[0], asked = n[1];
		return asked > done ? String.format(Locale.ROOT, ShadeLang.t("preparando sombreadores %d de %d", "preparing shaders %d of %d"), done, asked)
			: ShadeLang.t("preparando sombreadores", "preparing shaders");
	}

	/**
	 * ShadeTerrain: work the first traced frame waits for (own terrain's path-tracing twins) begins (true) or ends (false);
	 * meanwhile the warm-up starts no new pipeline (mcgiwarm.h). Calls pair up; never throws.
	 */
	public static void neededNow(boolean on) {
		try {
			Native.URGENT_HOLD.invokeExact(on ? 1 : 0);
		} catch (Throwable t) {
			// (the warm-up as without the gate)
		}
	}

	/**
	 * Own terrain's work the first traced frame waits for (its traced stages' libraries, the twins' round): run on two threads
	 * of its own at user-initiated, as the shader pool's, rather than queued behind the pool's backlog (the author's
	 * prewarm of every stage variant, about 48 library compiles and then their pipelines, which put the twins' round 4 s
	 * behind the tracer's preparation on 12 December 2026); counted as needed now meanwhile. Never throws.
	 */
	public static void soon(Runnable task) {
		neededNow(true);
		Runnable counted = () -> {
			try {
				task.run();
			} finally {
				neededNow(false);
			}
		};
		try {
			SOON.execute(counted);
		} catch (Throwable t) {
			counted.run();
		}
	}

	private static final java.util.concurrent.ExecutorService SOON = java.util.concurrent.Executors.newFixedThreadPool(2, r -> {
		Thread t = new Thread(() -> {
			try {
				ShadeNative.compileThreadQos(0x19); // (user-initiated, as the shader pool's threads)
			} catch (Throwable e) {
				// (the default QoS)
			}
			r.run();
		}, "mcopt-ptgi-terrain");
		t.setDaemon(true);
		return t;
	});

	/** The builds the frames have asked for since the tracer's preparation: done, asked (mc_gipixel_urgent_status). */
	private static int[] needed() {
		double[] u = urgent();
		int asked = (int) (u[1] + u[2] + u[3]);
		return new int[] {Math.min((int) u[10], asked), asked};
	}

	/** mc_gipixel_urgent_status (mcgipixel.m): zeros if it cannot be read. */
	private static double[] urgent() {
		double[] u = new double[12];
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long out = stack.nmalloc(8, 12 * 8);
			Native.URGENT.invokeExact(out);
			for (int i = 0; i < 12; i++) u[i] = MemoryUtil.memGetDouble(out + 8L * i);
		} catch (Throwable t) {
			java.util.Arrays.fill(u, 0);
		}
		return u;
	}

	// ---- the start-up's timeline, for a cold start's log (12 December 2026) ---------------------------------------------
	/**
	 * The world session's first world frame, its first world frame with path tracing on and able to run (startUp), the first
	 * of those with the world-loading screen closed (0: none yet), and whether its first traced frame was logged.
	 */
	private static long firstWorldNs, startUpNs, screenClosedNs;
	private static volatile boolean timelineSaid;
	/** The start-up window's longest length (startingUp). */
	private static final long START_UP_NS = 30_000_000_000L;
	/**
	 * true: own terrain's 3 s settle (ShadeTerrain's gate) is skipped through the whole start-up window, the world on screen
	 * included, as it was while the loading screen was held; default false: skipped only while the world-loading screen is
	 * up (settleSkipped). Read live.
	 */
	static final String SKIP_SETTLE = "mcopt.shade.ptgi.test.skipSettle";

	/** PathGiLevelExtractorMixin: the world was left; the next world's first frame starts a new timeline and start-up. */
	public static void worldLeft() {
		firstWorldNs = startUpNs = screenClosedNs = 0;
		timelineSaid = false;
		synchronized (GiWarmUp.class) { // (the compile notice watched for again)
			noticeOpen = true;
			noticeShown = false;
			compilingNs = idleNs = 0;
		}
		NOT_TRACED.clear();
	}

	/**
	 * ShadePathGi, every world frame with path tracing switched on and able to run, before the tracer's preparation is
	 * asked for: the start-up window opens at the session's first such frame (startingUp). Render thread.
	 */
	static void startUp() {
		if (timelineSaid) return;
		long now = System.nanoTime();
		if (startUpNs == 0) startUpNs = now;
		if (screenClosedNs == 0 && !loadingScreen()) screenClosedNs = now;
	}

	/**
	 * Whether the world session is in its start-up window: from its first world frame with path tracing on and able to run
	 * until its first traced frame, at most 30 s. Meanwhile the tracer's preparation runs at user-initiated (configure), as it
	 * did behind the held loading screen until 12 December 2026; the builds the first traced frame waits for start at
	 * user-initiated ahead of the warm-up in any case (mcgipixel.m, mcgiwarm.h). Nothing here waits on the render thread.
	 */
	static boolean startingUp() {
		long s = startUpNs;
		return s != 0 && !timelineSaid && System.nanoTime() - s < START_UP_NS;
	}

	/** Whether the game's world-loading screen is up (the world is drawn behind it, unseen). */
	static boolean loadingScreen() {
		return net.minecraft.client.Minecraft.getInstance().gui.screen() instanceof net.minecraft.client.gui.screens.LevelLoadingScreen;
	}

	/**
	 * ShadeTerrain's gate: whether its 3 s settle for layouts still arriving is skipped. While the world-loading screen is up
	 * nobody sees the frames, so tracing starts as soon as the twins of the layouts met so far are built (a layout met later
	 * is built in its frame, as any); once the world is on screen the settle keeps those builds off the frames the player
	 * sees, unless mcopt.shade.ptgi.test.skipSettle=true, which skips it for the whole start-up window.
	 */
	public static boolean settleSkipped() {
		try {
			return loadingScreen() || (Live.b(SKIP_SETTLE, false) && startingUp());
		} catch (Throwable t) {
			return false;
		}
	}

	/** Why world frames were not traced before the session's first traced frame: first and last frame (nanoTime), frames. */
	private static final java.util.Map<String, long[]> NOT_TRACED = new java.util.LinkedHashMap<>();

	/**
	 * Whether notTraced still records: until the session's first traced frame; without the detailed lines (detailLog) for at
	 * most 2 minutes from the start-up, so that a session never traced does no bookkeeping for a line nobody reads. Render thread.
	 */
	static boolean recording() {
		return !timelineSaid && (startUpNs == 0 || System.nanoTime() - startUpNs < 120_000_000_000L || detailLog());
	}

	/** ShadePixelGi: a world frame with path tracing on was not traced, for this reason (render thread). */
	static void notTraced(String why) {
		if (!recording()) return;
		long now = System.nanoTime();
		long[] r = NOT_TRACED.get(why);
		if (r == null) NOT_TRACED.put(why, r = new long[] {now, now, 0});
		r[1] = now;
		r[2]++;
	}

	private static final String[] KERNELS = {"diffuse", "mirror", "window sun", "light paths", "highlights", "shafts", "rough", "water mirror",
		"water light", "water resolve", "glass mirror", "glass light", "shared bounces", "shared bounces' history", "refraction", "light volume", "light cache"};

	/**
	 * The pipelines frames were not drawn for (mcgipixel.m's wait ledger, longest first), at most max lines, then cleared:
	 * each with when it was asked for, the first and last frame that waited and how many did, in s from base. Render thread.
	 */
	static void logWaited(String when, long base, int max) {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long out = stack.nmalloc(8, Math.max(1, max) * 6 * 8);
			int n = (int) Native.WAITED.invokeExact(out, max, 1);
			long now = System.nanoTime();
			for (int i = 0; i < n; i++) {
				double[] o = new double[6];
				for (int j = 0; j < 6; j++) o[j] = MemoryUtil.memGetDouble(out + 8L * (6 * i + j));
				int kernel = (int) o[0];
				String what = kernel == 255 ? String.format(Locale.ROOT, "composition 0x%x", (long) o[1])
					: String.format(Locale.ROOT, "%s ray pipeline 0x%x", kernel < KERNELS.length ? KERNELS[kernel] : "kernel " + kernel, (long) o[1]);
				java.util.function.DoubleFunction<String> at = ago -> String.format(Locale.ROOT, "%+.1f", (now - (long) (ago * 1e6) - base) / 1e9);
				System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI waited %s for %s: asked %s, frames waited %s to %s (%d)", when, what,
					at.apply(o[2]), at.apply(o[3]), at.apply(o[4]), (int) o[5]));
			}
		} catch (Throwable t) {
			// (only the lines are lost)
		}
	}

	/**
	 * ShadeGiTimings, each minute: the pipelines waited for, when the longest wait passed 250 ms and the detailed lines are on
	 * (detailLog); else the ledger cleared.
	 */
	static void minuteWaits(double worstWaitMs) {
		long base = firstWorldNs != 0 ? firstWorldNs : System.nanoTime();
		if (worstWaitMs > 250 && detailLog()) logWaited("in the last minute (s from the world's first frame)", base, 6);
		else try (MemoryStack stack = MemoryStack.stackPush()) {
			int unused = (int) Native.WAITED.invokeExact(stack.nmalloc(8, 8), 0, 1);
		} catch (Throwable t) {
			// (nothing to clear)
		}
	}

	/**
	 * One log line of where the start-up's time went, in seconds from the world session's first world frame: when the
	 * world-loading screen was first seen closed with path tracing on, the tracer's preparation (asked, started behind the warm-up's on their shared queue,
	 * finished), own terrain's path-tracing gate, the builds the frames asked for by kind with the first and last asked and
	 * the last ready, the warm-up's count, and the render thread's time building own terrain's pipelines. At the first traced
	 * frame (traced). Never throws.
	 */
	static void timeline(String when) {
		try {
			long now = System.nanoTime(), base = firstWorldNs != 0 ? firstWorldNs : now;
			double[] u = urgent();
			java.util.function.DoubleFunction<String> at = ago -> ago < 0 ? "-" : String.format(Locale.ROOT, "%+.1f", (now - (long) (ago * 1e6) - base) / 1e9);
			double[] st = new double[6];
			try (MemoryStack stack = MemoryStack.stackPush()) {
				long out = stack.nmalloc(8, 6 * 8);
				Native.STATUS.invokeExact(out);
				for (int i = 0; i < 6; i++) st[i] = MemoryUtil.memGetDouble(out + 8L * i);
			}
			long gate = mcopt.metal.shade.terrain.ShadeTerrain.giGateNs();
			System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI start-up %s, s from the world's first frame: now %+.1f, loading screen closed %s; tracer preparation asked %s, started %s, done %s;"
					+ " terrain gate %s; frame builds %d ray, %d composition, %d other (%d still building), first asked %s, last asked %s, last ready %s;"
					+ " warm-up %s %d of %d; own terrain built on the render thread %.0f in %.0f ms",
				when, (now - base) / 1e9, screenClosedNs != 0 ? String.format(Locale.ROOT, "%+.1f", (screenClosedNs - base) / 1e9) : "-", at.apply(u[7]), at.apply(u[8]), at.apply(u[9]),
				gate != 0 ? String.format(Locale.ROOT, "%+.1f", (gate - base) / 1e9) : "-", (int) u[1], (int) u[2], (int) u[3],
				Math.max(0, (int) (u[1] + u[2] + u[3] - u[10])), at.apply(u[4]), at.apply(u[5]), at.apply(u[6]),
				st[0] == 1 ? "running" : st[0] == 0 ? "none" : st[0] == 4 ? "cancelled" : "done", (int) (st[4] + st[5]), (int) st[3],
				mcopt.metal.shade.terrain.ShadeTerrain.builtCount(), mcopt.metal.shade.terrain.ShadeTerrain.builtMs()));
			double[] p = new double[8];
			try (MemoryStack stack = MemoryStack.stackPush()) {
				long out = stack.nmalloc(8, 8 * 8);
				Native.PREPARE_STEPS.invokeExact(out);
				for (int i = 0; i < 8; i++) p[i] = MemoryUtil.memGetDouble(out + 8L * i);
			}
			System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI start-up: the tracer's preparation took %.0f ms: library %.0f, functions %.0f, small pipelines %.0f, first frame's set started %.0f,"
				+ " prewarmed ray pipelines %.0f, then waited %.0f for the rest side by side (baseline, filter, previews' kernels; its own %.0f); frames' builds that waited for the warm-up's or were skipped by it %d",
				p[7], p[0], p[1], p[2], p[3], p[4], p[5], p[6], (int) u[11]));
		} catch (Throwable t) {
			// (only the log line is lost)
		}
	}

	/**
	 * ShadePathGi, every world frame with path tracing switched on and able to run: the warm-up's rest goes on at the low
	 * QoS (inWorld), and one for settings changed meanwhile starts once the last has ended; a failure is said once on the
	 * action bar. What is being prepared meanwhile is the progress bar's (progressBar).
	 */
	static synchronized void worldFrame() {
		if (stopping) return;
		if (pending != null && !running) startPending(); // (the settings changed while the last warm-up ran)
		var mc = net.minecraft.client.Minecraft.getInstance();
		if (mc.player == null) return;
		if (failedCount > 0 && !failureShown) {
			failureShown = true;
			mc.player.sendOverlayMessage(net.minecraft.client.Options.genericValueLabel(net.minecraft.network.chat.Component.literal(ShadeGiOptions.PATH_TRACING.caption()),
				net.minecraft.network.chat.Component.literal(debugPart())));
		}
		try {
			notice(mc.player);
		} catch (Throwable t) {
			// (no notice)
		}
	}

	// ---- the chat notice while shaders compile in a world just joined (18 December 2026) ---------------------------------
	/**
	 * A chat line when a world is joined while path tracing's shaders are still compiling where the frames wait for them
	 * (default true, read live): the tracer's preparation not done, or builds the frames asked for still waiting while the
	 * warm-up compiles (or is switched off), for over a second. The warm-up running in the background is not enough on its
	 * own: once the frames' pipelines are in Metal's cache it does not make them stutter, however long it runs (with the
	 * cache warm the preparation and each frame's build take milliseconds, and nothing is said). "shaders ready" once the
	 * warm-up has ended, nothing waits and traced light has been on screen for two seconds, only if the first line was said.
	 * Once per world joined (a dimension change is not a join) and never again in that world: closed, the first line not
	 * said, once traced light has been on screen for two seconds with nothing waiting. Path tracing switched off and on
	 * again in play starts the warm-up anew and makes the frames wait for the tracer with every shader compiled; that
	 * said the line and "shaders ready" right after it (seen in play, 19 December 2026), and is the progress bar's to show.
	 */
	static final String NOTICE = "mcopt.shade.ptgi.compileNotice";
	/** Whether the notice is watched for (from a world joined until it closes), and whether it was said. */
	private static boolean noticeOpen = true, noticeShown;
	private static long compilingNs, idleNs;

	/** worldFrame, render thread: the notice, then its ready line, said at most once each per world joined. */
	private static void notice(net.minecraft.client.player.LocalPlayer player) {
		if (!Live.b(NOTICE, true)) return;
		boolean warming = running && !stopping;
		if (!noticeOpen) return;
		if (failed() || ShadePathGi.failed()) { // (the action bar says the failure)
			noticeOpen = false;
			return;
		}
		long now = System.nanoTime();
		if (!ShadePixelGi.tracerReady() || ((warming || !on()) && framesWaiting())) { // (a wait with nothing compiling is not this)
			idleNs = 0;
			if (compilingNs == 0) compilingNs = now;
			if (noticeShown || now - compilingNs < 1_000_000_000L) return;
			noticeShown = true;
			String text = warming && total > 0 && built > 0
				? String.format(Locale.ROOT, ShadeLang.t("los sombreadores se compilan en segundo plano (%d de %d). Puede haber tirones durante uno o dos minutos.",
					"shaders are compiling in the background (%d of %d). Expect stuttering for the first minute or two."), built, total)
				: ShadeLang.t("los sombreadores se compilan en segundo plano. Puede haber tirones durante uno o dos minutos.",
					"shaders are compiling in the background. Expect stuttering for the first minute or two.");
			say(player, text);
			return;
		}
		compilingNs = 0;
		if (!tracedRecently() || (noticeShown && warming)) { // (said: ready only once the warm-up has ended)
			idleNs = 0;
			return;
		}
		if (idleNs == 0) idleNs = now;
		if (now - idleNs < 2_000_000_000L) return;
		if (noticeShown) say(player, ShadeLang.t("sombreadores listos", "shaders ready"));
		noticeOpen = false;
	}

	/** Whether builds the frames asked for are still waiting (needed(), read without allocating): the notice, per frame. */
	private static boolean framesWaiting() {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long out = stack.nmalloc(8, 12 * 8);
			Native.URGENT.invokeExact(out);
			double asked = MemoryUtil.memGetDouble(out + 8) + MemoryUtil.memGetDouble(out + 16) + MemoryUtil.memGetDouble(out + 24);
			return MemoryUtil.memGetDouble(out + 80) < asked;
		} catch (Throwable t) {
			return false;
		}
	}

	/**
	 * The line in the chat, and in the log: the game logs a chat line ("[CHAT]") only when the chat shows it, and with the
	 * chat hidden (Chat: Hidden, chatVisibility:2) it shows and logs none, this one included.
	 */
	private static void say(net.minecraft.client.player.LocalPlayer player, String text) {
		var line = net.minecraft.client.Options.genericValueLabel(net.minecraft.network.chat.Component.literal(ShadeGiOptions.PATH_TRACING.caption()),
			net.minecraft.network.chat.Component.literal(text));
		player.sendSystemMessage(line);
		boolean hidden = net.minecraft.client.Minecraft.getInstance().options.chatVisibility().get() == net.minecraft.world.entity.player.ChatVisiblity.HIDDEN;
		System.out.println("[mcopt] PTGI: chat notice" + (hidden ? " (the chat is hidden: not shown)" : "") + ": " + line.getString());
	}

	// ---- the progress bar at the bottom of the screen (12 December 2026) ---------------------------------------------------
	/** Whether the bar is shown, its fill (GiProgress: never backwards within one preparation), its line, the fade's start. */
	private static boolean barShown;
	private static float barFill;
	private static String barLine = "";
	private static long barFadeNs, barPrepNs;

	/**
	 * PathGiHudMixin, in the HUD's own pass (skipped with the HUD hidden, F1, and while the world-loading screen is up): while
	 * path tracing is switched on, able to run and running where the camera is, without a failure, and no frame has been
	 * traced for a second, a thin bar the hotbar's width just above the action bar's line with one line above it ("Path-traced
	 * lighting: preparing shaders 12 of 31", phase); full, it fades out over half a second once traced light is on screen.
	 * Hidden at once when path tracing is switched off, nothing is traced here ("not traced here") or something failed (the
	 * action bar says the failure). Render thread; never throws.
	 */
	public static void progressBar(net.minecraft.client.gui.GuiGraphicsExtractor graphics) {
		try {
			long now = System.nanoTime();
			if (stopping || !ShadePathGi.running() || failed() || ShadePathGi.failed() || net.minecraft.client.Minecraft.getInstance().player == null) {
				barShown = false;
				barFadeNs = 0;
				return;
			}
			float alpha = 1;
			if (tracedRecently()) {
				if (!barShown) return;
				if (barFadeNs == 0) {
					barFadeNs = now;
					barFill = 1;
				}
				alpha = GiProgress.fade(now - barFadeNs);
				if (alpha <= 0) {
					barShown = false;
					barFadeNs = 0;
					return;
				}
			} else {
				if (barFadeNs != 0) { // (traced light went away while fading: a new preparation, shown as below)
					barShown = false;
					barFadeNs = 0;
				}
				// a gap shorter than a second between traced frames shows nothing; a world entered shows it at once
				if (!barShown && lastTracedNs != 0 && now - lastTracedNs < 1_000_000_000L) return;
				double[] u = urgent();
				long prep = u[7] < 0 ? 0 : now - (long) (u[7] * 1e6); // (when the tracer's preparation was asked for)
				if (!barShown || Math.abs(prep - barPrepNs) > 100_000_000L) barFill = 0; // (a new preparation starts again)
				barShown = true;
				barPrepNs = prep;
				int asked = (int) (u[1] + u[2] + u[3]);
				boolean tracer = ShadePixelGi.tracerReady();
				barFill = GiProgress.advance(barFill, GiProgress.fraction(tracer, tracer && ShadePathGi.ready(), Math.min((int) u[10], asked), asked));
				barLine = net.minecraft.client.Options.genericValueLabel(net.minecraft.network.chat.Component.literal(ShadeGiOptions.PATH_TRACING.caption()),
					net.minecraft.network.chat.Component.literal(phase())).getString();
			}
			int a = Math.round(255 * alpha);
			if (a < 8) return;
			var font = net.minecraft.client.Minecraft.getInstance().font;
			// the hotbar's width, centred; its bottom 4 px above the action bar's backdrop (its line is drawn at height - 72)
			int x = graphics.guiWidth() / 2 - BAR_WIDTH / 2, y = graphics.guiHeight() - 82;
			graphics.fill(x + 1, y + 1, x + BAR_WIDTH - 1, y + BAR_HEIGHT - 1, (a / 2) << 24); // (dark behind the fill: readable on a bright sky)
			graphics.outline(x, y, BAR_WIDTH, BAR_HEIGHT, a << 24 | 0xFFFFFF);
			int fill = Math.round((BAR_WIDTH - 4) * barFill);
			if (fill > 0) graphics.fill(x + 2, y + 2, x + 2 + fill, y + BAR_HEIGHT - 2, a << 24 | 0xFFFFFF);
			graphics.centeredText(font, barLine, graphics.guiWidth() / 2, y - font.lineHeight - 1, a << 24 | 0xFFFFFF);
		} catch (Throwable t) {
			// (no bar this frame)
		}
	}

	/** The bar's size in GUI pixels: the hotbar's width; a 1 px outline, a 1 px gap and a 2 px fill. */
	private static final int BAR_WIDTH = 182, BAR_HEIGHT = 6;

	/**
	 * ShadePathGi.frame, every enabled world frame: the warm-up's rest at the low QoS. The report thread
	 * raises it again once no world frame has been drawn for a second (a loading screen, the title screen).
	 */
	static synchronized void inWorld() {
		cancelled = false;
		lastWorldNs = System.nanoTime();
		if (firstWorldNs == 0) firstWorldNs = lastWorldNs;
		if (high) priority(false);
	}

	/** PathGiTitleScreenMixin, every title-screen frame: one small line top left while the warm-up runs, and after it a while. */
	public static synchronized void titleLine(net.minecraft.client.gui.GuiGraphicsExtractor graphics) {
		if (!ShadePathGi.enabled() || !on()) {
			cancel();
			return;
		}
		if (stopping) return;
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
	static synchronized void configure() throws Throwable {
		if (!archiveTried && Live.b(ARCHIVE, false)) openArchive();
		else if (!archiveTried && !archiveDropped) {
			archiveDropped = true;
			ARCHIVE_WORKER.execute(GiWarmUp::dropArchives);
		}
		// the first frame's set (mcgihold.h, giFrameSet): these settings, the last session's at them read once
		int features = features();
		Native.FRAME_FEATURES.invokeExact(features, ShadeConfig.HDR_FORMAT);
		if (!frameSetRead) readFrameSet(features);
		// a preparation asked for while the world-loading screen is up or in a world session's start-up window (startingUp)
		// runs at user-initiated: the first traced frame waits for it (12 December 2026); on a background queue, so the render
		// thread never waits for it
		Native.PREPARE_URGENT.invokeExact(loadingScreen() || startingUp() ? 1 : 0);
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
	public static synchronized void titleScreen() {
		if (titleTried) return;
		titleTried = true;
		try {
			if (!ShadeExperimental.PTGI || !Shade.ENABLED || !ShadeCompile.PARALLEL || !on() || !ShadePathGi.enabled() || running) return;
			cancelled = false;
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

	/** Hide the old run immediately. Its reporter owns running until native teardown has finished. */
	static synchronized void cancel() {
		if (cancelled) return;
		cancelled = true;
		pending = startedFor = null;
		built = total = failedCount = 0;
		endedNs = lastTracedNs = 0;
		failureShown = barShown = false;
		barFill = 0;
		barLine = "";
		barPrepNs = barFadeNs = 0;
		priority(false);
		if (running && !stopping) {
			stopping = true;
			try {
				Native.CANCEL.invokeExact();
			} catch (Throwable t) {
				// The reporter still waits for the native run to drain.
			}
		}
		mcopt.metal.shade.terrain.ShadeTerrain.cancelGiPrewarm();
	}

	/**
	 * ShadePixelGi.prepare: reuse a warm-up for the same settings unless it was cancelled. A request received while
	 * the old workers drain starts on the next frame after they finish, even if its settings are identical.
	 */
	static synchronized void started(long ctx) {
		try {
			if (!ShadePathGi.enabled() || !on()) return;
			cancelled = false;
			int features = features();
			int[] also = alsoSets(features);
			int[] key = key(features, also);
			if (running) {
				pending = stopping || !java.util.Arrays.equals(key, startedFor) ? key : null;
				return;
			}
			pending = null;
			if (java.util.Arrays.equals(key, startedFor)) return; // (finished for these settings: nothing to do)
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
	private static synchronized void startPending() {
		if (running || !ShadePathGi.enabled() || !on()) return;
		int[] key = pending;
		pending = null;
		if (key == null || java.util.Arrays.equals(key, startedFor)) return;
		try {
			start(0, "for the settings changed meanwhile", key[0], java.util.Arrays.copyOfRange(key, 1, key.length));
		} catch (Throwable t) {
			System.out.println("[mcopt] PTGI shaders: no warm-up: " + t);
		}
	}

	private static synchronized void start(long ctx, String when, int features, int[] also) throws Throwable {
		if (running || !ShadePathGi.enabled() || !on()) return;
		Native.RESET.invokeExact();
		configure();
		Native.WARM_GATE.invokeExact(Live.b(GATE, true) ? 1 : 0);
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
		long id = ++runId, t0 = System.nanoTime();
		built = failedCount = total = 0;
		endedNs = 0;
		failureShown = stopping = cancelled = false;
		running = true;
		Thread t = new Thread(() -> report(id, when, t0), "mcopt-ptgi-warmup");
		t.setDaemon(true);
		t.setPriority(Thread.MIN_PRIORITY);
		t.start();
	}

	/** Only a terminal native state lets another run start. An interrupt or a slow compiler is not completion. */
	private static void report(long id, String when, long t0) {
		double[] s = new double[6];
		boolean warned = false;
		for (;;) {
			try {
				Thread.sleep(250);
			} catch (InterruptedException ignored) {
				// Still responsible for this run.
			}
			try (MemoryStack stack = MemoryStack.stackPush()) {
				long out = stack.nmalloc(8, 6 * 8);
				Native.STATUS.invokeExact(out);
				for (int i = 0; i < 6; i++) s[i] = MemoryUtil.memGetDouble(out + 8L * i);
			} catch (Throwable t) {
				continue; // retry the status read without releasing the run
			}
			synchronized (GiWarmUp.class) {
				if (id != runId || !running) return;
				long now = System.nanoTime();
				boolean stopped = stopping || s[0] == 4;
				if (!stopped) {
					total = (int) s[3];
					built = (int) s[4] + (int) s[5];
				}
				if (s[0] != 2 && s[0] != 3 && s[0] != 4) {
					if (!stopped && now - lastWorldNs > 1_000_000_000L && on() && Live.b(ShadePathGi.KEY, false)) priority(true);
					if (!warned && now - t0 >= 600_000_000_000L) {
						warned = true;
						System.err.println("[mcopt] PTGI shaders: warm-up still running after 600 s, waiting for native cleanup");
					}
					continue;
				}
				if (stopped) {
					startedFor = null; // preserve any new pending request
					total = built = failedCount = 0;
					endedNs = 0;
				} else {
					failedCount = (int) s[5];
					endedNs = now;
				}
				running = false;
				stopping = false;
				warmDone = !stopped;
				if (!stopped) {
					if (failedCount > 0) System.err.println(String.format(Locale.ROOT, "[mcopt] PTGI shaders: ERROR: %d of %d pipelines failed to build (each named above): path tracing runs without the features that need them",
						failedCount, total));
					System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI shaders: warm-up %s done in %.1f s (tracer preparation %.1f s, %d of %d later pipelines%s)",
						when, s[2] / 1e3, s[1] / 1e3, (int) s[4], total, failedCount > 0 ? ", " + failedCount + " failed" : ""));
				}
				break;
			}
		}
		saveArchive();
	}

	// ---- the first frame's set across sessions (12 December 2026) --------------------------------------------------------
	private static final String FRAME_SET_FILE = "frame-set-v1.txt";
	private static boolean frameSetRead, frameSetWritten;
	private static long firstTracedNs, rememberedNs;
	private static final Object HASH_LOCK = new Object(); // hashing on the archive worker must not block progress or cancellation
	private static String shaderHash;

	private static String shaderHash() throws Exception {
		synchronized (HASH_LOCK) {
			if (shaderHash == null) {
				byte[] digest = java.security.MessageDigest.getInstance("SHA-256").digest(ShadePixelGi.shaderSource().getBytes(java.nio.charset.StandardCharsets.UTF_8));
				shaderHash = java.util.HexFormat.of().formatHex(digest, 0, 8);
			}
			return shaderHash;
		}
	}

	private static java.nio.file.Path frameSetPath() {
		return net.fabricmc.loader.api.FabricLoader.getInstance().getGameDir().resolve("mcopt-cache").resolve("ptgi").resolve(FRAME_SET_FILE);
	}

	private static String frameSetKey(int features) throws Exception {
		return "hash " + shaderHash() + " features " + features + " format " + ShadeConfig.HDR_FORMAT;
	}

	private static final int MAX_CACHE_TEXT = 64 * 1024;

	/** Bound both the on-disk size and the actual read in case a cache file grows after the size check. */
	public static String readCacheText(java.nio.file.Path path) throws java.io.IOException {
		if (!java.nio.file.Files.isRegularFile(path, java.nio.file.LinkOption.NOFOLLOW_LINKS)
			|| java.nio.file.Files.size(path) > MAX_CACHE_TEXT) return "";
		try (var in = java.nio.file.Files.newInputStream(path, java.nio.file.LinkOption.NOFOLLOW_LINKS)) {
			return readCacheText(in);
		}
	}

	/** The packaged layout seed has the same limit as a saved file. */
	public static String readCacheText(java.io.InputStream in) throws java.io.IOException {
		if (in == null) return "";
		byte[] data = in.readNBytes(MAX_CACHE_TEXT + 1);
		return data.length > MAX_CACHE_TEXT ? "" : new String(data, java.nio.charset.StandardCharsets.UTF_8);
	}

	/**
	 * Once a session, before the first preparation: what the frames of the last session drew with at the same shaders and
	 * settings (written by writeFrameSet), handed to the native side, which starts them as soon as the tracer's library is
	 * built and lists them first in the warm-up. Another hash or settings line: ignored. Never throws.
	 */
	private static void readFrameSet(int features) {
		frameSetRead = true;
		try {
			var lines = readCacheText(frameSetPath()).lines().iterator();
			if (!lines.hasNext()) return;
			lines.next(); // comment
			if (!lines.hasNext() || !lines.next().trim().equals(frameSetKey(features))) return;
			record Pipeline(long kernel, long flags) {}
			var rows = new java.util.LinkedHashSet<Pipeline>();
			while (lines.hasNext() && rows.size() < 64) {
				String[] f = lines.next().trim().split("\\s+", 3);
				if (f.length != 2) continue;
				long kernel = Long.parseUnsignedLong(f[0]);
				if (kernel != 255 && Long.compareUnsigned(kernel, KERNELS.length) >= 0) continue;
				rows.add(new Pipeline(kernel, Long.parseUnsignedLong(f[1])));
			}
			if (rows.isEmpty()) return;
			try (MemoryStack stack = MemoryStack.stackPush()) {
				long in = stack.nmalloc(8, rows.size() * 16);
				long address = in;
				for (Pipeline row : rows) {
					MemoryUtil.memPutLong(address, row.kernel());
					MemoryUtil.memPutLong(address + 8, row.flags());
					address += 16;
				}
				Native.REMEMBERED_IMPORT.invokeExact(in, rows.size());
			}
			if (detailLog()) System.out.println("[mcopt] PTGI shaders: the first frame's " + rows.size() + " pipelines from the last session are built first");
		} catch (Throwable t) {
			// (a cache: the census's likeliest instead)
		}
	}

	/**
	 * A minute after a session's first traced frame, once: what the frames drew with meanwhile (the union, sampled every 2 s),
	 * for the next session at these settings. Never throws.
	 */
	private static void writeFrameSet() {
		frameSetWritten = true;
		try {
			Native.REMEMBER.invokeExact(ShadePixelGi.tracer());
			String text;
			try (MemoryStack stack = MemoryStack.stackPush()) {
				long out = stack.nmalloc(8, 64 * 16);
				int n = (int) Native.REMEMBERED_EXPORT.invokeExact(out, 64);
				if (n == 0) return;
				StringBuilder b = new StringBuilder("# path tracing's first-frame pipelines (GiWarmUp): kernel and flags, for the next session at these settings\n");
				b.append(frameSetKey(features())).append('\n');
				for (int i = 0; i < n; i++)
					b.append(Long.toUnsignedString(MemoryUtil.memGetLong(out + 16L * i))).append(' ').append(Long.toUnsignedString(MemoryUtil.memGetLong(out + 16L * i + 8))).append('\n');
				text = b.toString();
			}
			java.nio.file.Path p = frameSetPath();
			java.nio.file.Files.createDirectories(p.getParent());
			java.nio.file.Path tmp = p.resolveSibling(FRAME_SET_FILE + ".tmp");
			java.nio.file.Files.writeString(tmp, text);
			java.nio.file.Files.move(tmp, p, java.nio.file.StandardCopyOption.REPLACE_EXISTING, java.nio.file.StandardCopyOption.ATOMIC_MOVE);
		} catch (Throwable t) {
			// (a cache: the next session derives the set)
		}
	}

	private static final java.util.concurrent.ScheduledExecutorService ARCHIVE_WORKER = java.util.concurrent.Executors.newSingleThreadScheduledExecutor(r -> {
		Thread t = new Thread(r, "mcopt-ptgi-archive");
		t.setDaemon(true);
		t.setPriority(Thread.MIN_PRIORITY);
		return t;
	});

	/** Open once on the same worker that flushes the archive. Compiles can proceed while the file is being read. */
	private static void openArchive() {
		archiveTried = true;
		ARCHIVE_WORKER.execute(GiWarmUp::openArchiveOnWorker);
	}

	private static void openArchiveOnWorker() {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			String hash = shaderHash();
			String dir = frameSetPath().getParent().toString();
			int r = (int) Native.ARCHIVE_OPEN.invokeExact(MemoryUtil.memAddress(stack.UTF8(dir)), MemoryUtil.memAddress(stack.UTF8(hash)));
			archiveRead = r == 1;
			archiveOpen = r != 0;
			if (r == 0 || detailLog()) System.out.println("[mcopt] PTGI shaders: binary archive " + (r == 1 ? "read" : r == 2 ? "started" : "unavailable") + " (" + ARCHIVE + ")");
		} catch (Throwable t) {
			System.out.println("[mcopt] PTGI shaders: no binary archive: " + t);
		}
	}

	/** Open each component from the filesystem root without following links. Keep the directory handle for all deletes. */
	private static SecureDirectoryStream<Path> openArchiveDirectory(Path dir) throws IOException {
		if (dir.getParent() == null) {
			var root = Files.newDirectoryStream(dir);
			if (root instanceof SecureDirectoryStream<Path> secure) return secure;
			root.close();
			throw new IOException("Secure directory operations unavailable");
		}
		try (var parent = openArchiveDirectory(dir.getParent())) {
			return parent.newDirectoryStream(dir.getFileName(), NOFOLLOW_LINKS);
		}
	}

	/** Archive off: remove only this game's old archives and abandoned saves, once on the worker. */
	private static void dropArchives() {
		try {
			Path dir = frameSetPath().getParent().toAbsolutePath();
			for (Path part : dir) if (part.toString().equals("..")) return;
			dropArchives(dir.normalize());
		} catch (Throwable t) {
			// No cache or unsafe path: leave it alone.
		}
	}

	private static void dropArchives(Path dir) throws IOException {
		Path cacheRoot = dir.getParent();
		if (!cacheRoot.endsWith("mcopt-cache") || !dir.endsWith("ptgi")) return;
		try (var files = openArchiveDirectory(dir)) {
			Path realRoot = cacheRoot.toRealPath();
			if (!realRoot.equals(cacheRoot) || !dir.toRealPath().equals(realRoot.resolve("ptgi"))) return;
			// giArchivePath: shaderHash's eight bytes in hex, GPU and OS (localized, sanitized by mcgiarchive.h).
			// Saves append .<pid>.tmp, or just .tmp in earlier builds.
			String field = "[\\p{L}\\p{M}\\p{N}_-]";
			Pattern archive = Pattern.compile("ptgi-[0-9a-f]{16}-" + field + "+-" + field + "*[0-9]" + field + "*"
				+ "\\.binarchive(?:\\.(?:([1-9][0-9]{0,9})\\.)?tmp)?");
			int dropped = 0, saves = 0;
			long bytes = 0;
			for (Path entry : files) {
				Path name = entry.getFileName();
				var match = archive.matcher(name.toString());
				if (!match.matches()) continue;
				try {
					if (match.group(1) != null && ProcessHandle.of(Integer.parseInt(match.group(1))).isPresent()) continue;
					var attrs = files.getFileAttributeView(name, BasicFileAttributeView.class, NOFOLLOW_LINKS).readAttributes();
					if (!attrs.isRegularFile()) continue;
					files.deleteFile(name);
					if (name.toString().endsWith(".tmp")) saves++;
					else dropped++;
					bytes += attrs.size();
				} catch (IOException | IllegalArgumentException e) {
					// A vanished file, an invalid pid or a failed delete: skip it.
				}
			}
			if (dropped + saves > 0) System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI shaders: binary archive off (%s): deleted %d earlier archive file(s) and %d unfinished save(s), %.1f MB",
				ARCHIVE, dropped, saves, bytes / 1048576.0));
		}
	}

	private static boolean saveScheduled;

	/**
	 * Writes the archive back if pipelines were added to it since it was read or last written (after a warm-up;
	 * ShadePixelGi.close), once, a few seconds later and off the calling thread: requests meanwhile join that one write, and
	 * one made while a warm-up runs is left to the warm-up's end. Before writing it waits (a while at most) for tracers
	 * still being freed in the background (mc_gipixel_free), whose last builds add to it. A file read this session is not
	 * written while the last warm-up was stopped before its end: its rewrite keeps only what the session used, so a
	 * stopped warm-up would leave the file with what it had got to; the file stays as read until a warm-up ends (what this
	 * session compiled anew meanwhile is compiled again next time). Never throws.
	 */
	static synchronized void saveArchive() {
		if (!archiveTried || saveScheduled) return;
		saveScheduled = true;
		ARCHIVE_WORKER.schedule(() -> {
			try {
				synchronized (GiWarmUp.class) {
					saveScheduled = false;
					if (!archiveOpen || running) return; // (its end asks again)
					if (archiveRead && !warmDone) return; // (keep a complete file until a warm-up finishes its full list)
				}
				int unused = (int) Native.FREES_WAIT.invokeExact(30_000);
				int added = (int) Native.ARCHIVE_SAVE.invokeExact();
				try (MemoryStack stack = MemoryStack.stackPush()) {
					long out = stack.nmalloc(8, 4 * 8);
					// (a file read this session is written anew from the pipelines the session used, mcgiarchive.h)
					boolean anew = (int) Native.ARCHIVE_ANEW.invokeExact(out) != 0;
					if (anew) archiveRead = false;
					if (anew)
						System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI shaders: binary archive written anew from %.1f MB to %.1f MB (kept the %d pipelines this session used, %d added; %.1f s)",
							MemoryUtil.memGetDouble(out), MemoryUtil.memGetDouble(out + 8), (int) MemoryUtil.memGetDouble(out + 16), added, MemoryUtil.memGetDouble(out + 24)));
					else if (added > 0 && detailLog()) System.out.println("[mcopt] PTGI shaders: binary archive written (" + added + " pipelines added)");
				}
			} catch (Throwable e) {
				// (the archive is only a cache)
			}
		}, 3, java.util.concurrent.TimeUnit.SECONDS);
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
	 * The settings a warm-up also lists the pipelines of, after the current ones (mc_gipixel_warm_also), most likely first
	 * (12 December 2026; the native list keeps this order): the young paths the other way (the page's Catch-up rays),
	 * so that turning that row on or off builds nothing in front of the player, the compute filter's skipping
	 * kernels included (those the render thread would otherwise build); the other quality levels, the nearest first (the
	 * higher of two as near), so that switching level finds its pipelines built; and last, only in a development build or
	 * while an A/B binding has a key (GiTestKey.abBound), the light cache, shared bounces and the young clamp each the other
	 * way, and the bounce light's resolution trial while its row is shown.
	 */
	private static int[] alsoSets(int features) {
		java.util.List<Integer> sets = new java.util.ArrayList<>();
		int young = 3 << 19; // (GI_WARM_YOUNG and GI_WARM_YOUNG_SKIP: both parts, as the row turns them on)
		sets.add((features & young) != 0 ? features & ~young : features | young);
		int current = ShadeGiQuality.level();
		for (int d = 1; d <= GiBudget.ULTRA; d++)
			for (int l : new int[] {current + d, current - d})
				if (l >= GiBudget.PERFORMANCE && l <= GiBudget.ULTRA) sets.add(features(l));
		if (ShadeExperimental.PTGI_DEV || GiAbKey.bound()) { // (the play build's A/B keys: both states built)
			int cache = 1 << 27 | 1 << 28;
			sets.add((features & 1 << 27) != 0 ? features & ~cache : features | cache);
			sets.add(features ^ 1 << 23);
			sets.add(features ^ 1 << 21);
		}
		// (the bounce light's resolution, a trial: its pipelines the other way while its row is shown)
		if (ShadeExperimental.PTGI_DEV || System.getProperty(ShadePixelGi.BOUNCE_SCALE) != null) sets.add(features ^ 1 << 29);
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
		boolean cache = Boolean.parseBoolean(knob(GiBudget.LIGHT_CACHE, "false"));
		int young = ShadePixelGi.youngPaths(knob(GiBudget.CATCH_UP, ""));
		return (actors ? 1 : 0) | (actors && moving && feature(GiBudget.ENTITIES) ? 1 << 1 : 0) | (materials ? 1 << 2 : 0)
			| (feature(GiBudget.HIGHLIGHTS) ? 1 << 3 : 0) | (water ? 1 << 4 : 0) | (water && feature(GiBudget.GLASS) ? 1 << 5 : 0) | (player ? 1 << 6 : 0)
			| (feature(GiBudget.ROUGH) ? 1 << 7 : 0) | (Boolean.parseBoolean(knob(GiBudget.POLISHED, "false")) ? 1 << 8 : 0)
			| (Boolean.parseBoolean(knob(GiBudget.DISTANT, "false")) ? 1 << 9 : 0) | (feature(GiBudget.PAIRED) ? 1 << 10 : 0) | (feature(GiBudget.MANY) ? 1 << 11 : 0)
			| (feature(GiBudget.LOOK_CLOUD_SUN) ? 1 << 12 : 0) | (Live.b(GiTestKey.LIGHT_MEMORY, false) ? 1 << 13 : 0) | (Math.round(4 * samples) == 4 ? 1 << 14 : 0)
			| (!scale.equals("100") ? 1 << 15 : 0) | (Live.b(ShadePixelGi.LEAF_LIGHT, false) ? 1 << 16 : 0)
			| (Live.b(ShadePixelGi.LOOK_EMITTERS, true) ? 1 << 17 : 0) | (portals && Live.b("mcopt.shade.ptgi.windowSunCache", true) ? 1 << 18 : 0)
			| (young & 3) << 19 | (Live.b(ShadePixelGi.YOUNG_CLAMP, true) ? 1 << 21 : 0) | (ShadePixelGi.youngPrior() > 0 ? 1 << 22 : 0)
			| (feature(GiBudget.BOUNCE_REUSE) ? 1 << 23 : 0) | (water && Live.b(GiTestKey.MIRROR_MOBS, true) ? 1 << 24 : 0)
			| (water && Live.b(GiTestKey.MIRROR_HISTORY, true) ? 1 << 25 : 0) | (Live.b(ShadePixelGi.PANE_LIGHT, true) ? 1 << 26 : 0)
			| (cache ? 1 << 27 : 0)
			| (cache && Live.b(ShadePixelGi.LIGHT_CACHE_BOUNCE, cache) ? 1 << 28 : 0)
			| (ShadePixelGi.bounceScale() < 100 ? 1 << 29 : 0)
			| (actors && Live.b(ShadePixelGi.ENTITY_SHADE, false) ? 1 << 30 : 0)
			| (actors && feature(GiBudget.PLAYER_LIGHT) && Live.b(ShadePixelGi.PLAYER_FEET, true) ? 1 << 31 : 0);
	}
}
