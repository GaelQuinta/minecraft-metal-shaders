// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.invoke.MethodHandle;
import java.nio.FloatBuffer;
import java.util.Locale;
import mcopt.metal.MetalBridge;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.GuiGraphicsExtractor;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import static java.lang.foreign.ValueLayout.*;

/**
 * GPU time of the path tracer's stages (mcgitiming.h) for F3's GI lines, an optional HUD line and the diag log. The GPU
 * stamps only while something reads them: F3 open, the HUD option on, or a 3 s window every 30 s for the diag line.
 */
public final class ShadeGiTimings {
	static final String HUD = "mcopt.shade.ptgi.showTimings";
	// GI_TIMING_* in mcgi.h
	static final int TOTAL = 0, TRACE = 1, DISTANT = 2, DENOISE = 3, COMPOSE = 4, REFIT = 5, BUILDS = 6, JOBS = 7, REFLECT = 8, SHAFTS = 9, GLASS = 10,
		GLASS_BLEND = 11, REFRACT = 12, TRANSLUCENT = 13, CACHE = 14, OTHER = 15, GUIDES = 16, WAIT = 17, GAPS = 18, OVERLAP = 19, VALUES = 20;
	private static final boolean DIAG = !"false".equals(System.getProperty("mcopt.shade.diag"));
	private static final long SECOND = 1_000_000_000L, DIAG_PERIOD = 30 * SECOND, DIAG_WINDOW = 3 * SECOND;
	private static final float[] values = new float[VALUES];
	private static volatile long debugRead;
	private static long diagWindow, lastRead, measured;
	private static boolean enabled, everEnabled, broken;
	/** Frames timed since the readout turned on; -1: this GPU has no stage-boundary timestamps. */
	private static int frames;
	private static String compact = "";
	/** The GI_TRY switches tries() last saw (bits in its order) and their text. */
	private static int triesSeen, budgetSeen = -1, bounceSeen = -1;
	private static String triesText = "";
	/**
	 * For the frame budget: when the timed frame count last grew (System.nanoTime; 0: not since the readout turned on), that
	 * count, and the stage values and stages that ran (a bit per stage index) as of that read.
	 */
	private static long advanced;
	private static int advancedFrames, ran;
	private static final float[] previous = new float[VALUES];

	private ShadeGiTimings() {}

	private static final class Native {
		static final MethodHandle ENABLE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gi_timing_enable").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_INT)),
			READ = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gi_timing_read").orElseThrow(),
				FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_INT)),
			STALLS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_stalls").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG)),
			WAITS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_waits").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG));
	}

	/**
	 * Once per traced frame (ShadePixelGi.begin): turns the stamps on while read, and refreshes the text four times a second. A
	 * failure here turns the readout off for the session, never path tracing.
	 */
	static void frame() {
		if (broken) return;
		try {
			update();
		} catch (Throwable e) {
			System.err.println("[mcopt] PTGI timing readout unavailable: " + e);
			broken = true;
			compact = "";
		}
	}

	/**
	 * Render-thread time GI spent since the last traced frame (cpuMark / cpuAdd around ShadePathGi.frame, ShadePixelGi.begin
	 * and resolve, and the player's model capture), and the wall time between traced frames, both averaged over about the
	 * same third of a second as the GPU stages. Averaged only while the readout is on; the hitch count below always runs.
	 */
	private static long cpuNanos, lastFrame;
	private static float cpuMs, wallMs;

	/**
	 * Hitches inside GI code: frames whose render-thread time in the brackets above passed HITCH (50 ms, ShadeDiag's hitch),
	 * and ray or composition pipelines compiled or waited for on the render thread (mc_gipixel_stalls; in the game only the
	 * compute filter's detail kernels still compile there), each with the longest, over the last full minute (and the minute
	 * in progress until one has passed). With them what the game does instead (mc_gipixel_waits, mcgihold.h): frames drawn
	 * without path tracing because a pipeline they need was still building on a worker, with the longest such run, and
	 * switch changes GI held on the earlier switches until their pipelines were built, with the longest hold.
	 */
	private static final long HITCH = 50_000_000L, MINUTE = 60 * SECOND;
	private static long giNanos, hitchStart, worstHitch, lastWorstHitch;
	private static int hitches, lastHitches, stalls, lastStalls;
	private static double worstStall, lastWorstStall;
	private static int waits, lastWaits, holds, lastHolds;
	private static double worstWait, lastWorstWait, worstHold, lastWorstHold;
	private static boolean stallsBroken, minuteDone;

	/** When GI last hitched, compiled a pipeline on the render thread, or waited or held for one (System.nanoTime; 0: never). */
	private static long lastBuild;

	/** A GI pipeline was being built, or GI hitched, within the last second (the frame budget holds still meanwhile). */
	static boolean pipelinesBuilding() {
		return lastBuild != 0 && System.nanoTime() - lastBuild < SECOND;
	}

	/** Start of a GI step on the render thread (System.nanoTime). */
	static long cpuMark() {
		return System.nanoTime();
	}

	static void cpuAdd(long mark) {
		long d = System.nanoTime() - mark;
		giNanos += d;
		if (enabled) cpuNanos += d;
	}

	/** Once per traced frame: the GI time since the last one, judged as a hitch or not, and the native compile stalls. */
	private static void hitchFrame(long now) {
		if (giNanos > HITCH) {
			hitches++;
			worstHitch = Math.max(worstHitch, giNanos);
			lastBuild = now;
		}
		giNanos = 0;
		if (!stallsBroken) {
			try (MemoryStack stack = MemoryStack.stackPush()) {
				long out = stack.nmalloc(8, 24);
				Native.STALLS.invokeExact(out);
				int n = (int) MemoryUtil.memGetDouble(out);
				if (n > 0) {
					lastBuild = now;
					stalls += n;
					worstStall = Math.max(worstStall, MemoryUtil.memGetDouble(out + 16));
				}
				long waited = stack.nmalloc(8, 32);
				Native.WAITS.invokeExact(waited);
				int waitedNow = (int) MemoryUtil.memGetDouble(waited), heldNow = (int) MemoryUtil.memGetDouble(waited + 16);
				if (waitedNow + heldNow > 0) lastBuild = now;
				waits += waitedNow;
				worstWait = Math.max(worstWait, MemoryUtil.memGetDouble(waited + 8));
				holds += heldNow;
				worstHold = Math.max(worstHold, MemoryUtil.memGetDouble(waited + 24));
			} catch (Throwable e) {
				stallsBroken = true;
			}
		}
		if (hitchStart == 0) hitchStart = now;
		if (now - hitchStart >= MINUTE) {
			GiWarmUp.minuteWaits(worstWait); // (what the frames waited for, when a wait was long)
			lastHitches = hitches;
			lastWorstHitch = worstHitch;
			lastStalls = stalls;
			lastWorstStall = worstStall;
			lastWaits = waits;
			lastWorstWait = worstWait;
			lastHolds = holds;
			lastWorstHold = worstHold;
			hitches = stalls = waits = holds = 0;
			worstHitch = 0;
			worstStall = worstWait = worstHold = 0;
			hitchStart = now;
			minuteDone = true;
		}
	}

	/**
	 * "GI hitches 2 (worst 812 ms), compiles 1 (worst 640 ms)" for the last minute, then "waits 30 frames (longest 410 ms),
	 * held 1 (longest 1650 ms)" when there were any, or "" with none.
	 */
	private static String hitchText(boolean english) {
		boolean full = minuteDone;
		int h = full ? lastHitches : hitches, c = full ? lastStalls : stalls;
		int w = full ? lastWaits : waits, k = full ? lastHolds : holds;
		long wh = full ? lastWorstHitch : worstHitch;
		double wc = full ? lastWorstStall : worstStall, ww = full ? lastWorstWait : worstWait, wk = full ? lastWorstHold : worstHold;
		if (h + c + w + k == 0) return "";
		String es = String.format(Locale.ROOT, "tirones de GI %d (peor %.0f ms), compilaciones %d (peor %.0f ms)", h, wh * 1e-6, c, wc);
		String en = String.format(Locale.ROOT, "GI hitches %d (worst %.0f ms), compiles %d (worst %.0f ms)", h, wh * 1e-6, c, wc);
		if (w + k > 0) {
			es += String.format(Locale.ROOT, ", esperas %d cuadros (la más larga %.0f ms), retenidos %d (el más largo %.0f ms)", w, ww, k, wk);
			en += String.format(Locale.ROOT, ", waits %d frames (longest %.0f ms), held %d (longest %.0f ms)", w, ww, k, wk);
		}
		return english ? en : ShadeLang.t(es, en);
	}

	private static void cpuFrame(long now) {
		long wall = now - lastFrame;
		if (lastFrame != 0 && wall < SECOND / 2) {
			float k = wallMs == 0 ? 1f : .05f;
			wallMs += k * (wall * 1e-6f - wallMs);
			cpuMs += k * (cpuNanos * 1e-6f - cpuMs);
		}
		lastFrame = now;
		cpuNanos = 0;
	}

	private static void update() throws Throwable {
		long now = System.nanoTime();
		hitchFrame(now);
		if (enabled) cpuFrame(now);
		if (DIAG && (diagWindow == 0 || now - diagWindow >= DIAG_PERIOD)) diagWindow = now;
		boolean want = Live.b(HUD, false) || now - debugRead < SECOND || (DIAG && now - diagWindow < DIAG_WINDOW) || ShadeGiQuality.budgetOn();
		if (want != enabled) {
			Native.ENABLE.invokeExact(want ? 1 : 0);
			enabled = want;
			everEnabled |= want;
			frames = 0;
			advanced = 0;
			advancedFrames = ran = 0;
			cpuNanos = lastFrame = 0; // (fresh averages, as the stages start afresh)
			// Only when the readout turns on: turned off, the averages stay for the diag line, which is printed after its 3 s
			// window has closed and reads them with the stage times (kept too); zeroed then, it always printed 0.00 ms.
			if (want) cpuMs = wallMs = 0;
			compact = want ? format() : ""; // (no stale numbers from an earlier reading)
		}
		if (!want || now - lastRead < SECOND / 4) return;
		lastRead = now;
		try (MemoryStack stack = MemoryStack.stackPush()) {
			FloatBuffer out = stack.mallocFloat(VALUES);
			frames = (int) Native.READ.invokeExact(MemoryUtil.memAddress(out), VALUES);
			if (frames > 0) {
				out.get(0, values);
				measured = now;
				if (frames != advancedFrames) {
					// a stage ran in the frames since the last read unless its average only faded (GiBudget.faded)
					int mask = 0;
					for (int i = 0; i < VALUES; i++)
						if (values[i] > 0 && (advancedFrames == 0 || !GiBudget.faded(previous[i], values[i], frames - advancedFrames))) mask |= 1 << i;
					ran = mask;
					System.arraycopy(values, 0, previous, 0, VALUES);
					advancedFrames = frames;
					advanced = now;
				}
			}
		}
		compact = format();
	}

	/** Stamps off when the scene closes: nothing resolves then, but the next scene starts unstamped until read. */
	static void close() {
		if (!enabled) return;
		try {
			Native.ENABLE.invokeExact(0);
		} catch (Throwable e) {
			return;
		}
		enabled = false;
		compact = "";
	}

	private static String ms(float v) {
		return String.format(Locale.ROOT, v < 1 ? "%.2f" : v < 10 ? "%.1f" : "%.0f", v);
	}

	// "2.4 ms: trace 1.7 · denoise 0.6 · scene 0.1" (distant terrain and composition only when they cost something visible)
	private static String format() {
		if (frames < 0) return ShadeLang.t("tiempos no disponibles en esta GPU", "timings unavailable on this GPU");
		if (frames == 0) return ShadeLang.t("midiendo…", "measuring…");
		StringBuilder s = new StringBuilder(ms(values[TOTAL])).append(" ms: ").append(ShadeLang.t("trazado ", "trace ")).append(ms(values[TRACE]));
		if (values[DISTANT] >= .05f) s.append(ShadeLang.t(" · lejano ", " · distant ")).append(ms(values[DISTANT]));
		if (values[REFLECT] > 0) s.append(ShadeLang.t(" · reflejos ", " · reflect ")).append(ms(values[REFLECT]));
		if (values[SHAFTS] > 0) s.append(ShadeLang.t(" · rayos ", " · shafts ")).append(ms(values[SHAFTS]));
		if (values[GLASS] > 0) s.append(ShadeLang.t(" · vidrio ", " · glass ")).append(ms(values[GLASS] + values[GLASS_BLEND]));
		if (values[REFRACT] > 0) s.append(ShadeLang.t(" · refracción ", " · refraction ")).append(ms(values[REFRACT]));
		if (values[TRANSLUCENT] > 0) s.append(ShadeLang.t(" · translúcidos ", " · translucent ")).append(ms(values[TRANSLUCENT]));
		if (values[CACHE] > 0) s.append(ShadeLang.t(" · caché ", " · cache ")).append(ms(values[CACHE]));
		if (values[DENOISE] > 0) s.append(ShadeLang.t(" · filtro ", " · denoise ")).append(ms(values[DENOISE]));
		if (values[COMPOSE] >= .05f) s.append(ShadeLang.t(" · mezcla ", " · compose ")).append(ms(values[COMPOSE]));
		return s.append(ShadeLang.t(" · escena ", " · scene ")).append(ms(values[REFIT] + values[BUILDS])).toString();
	}

	/** The latest smoothed stage times by index (TRACE, REFLECT, ...), for the frame budget (ShadeGiQuality); zeros before any. */
	static float[] stages() {
		return values.clone();
	}

	/**
	 * The stage times are fresh (GiBudget.fresh): the readout is on and its timed frame count grew within the last second. Not
	 * fresh: before the first timed frame, on a GPU without stage timestamps, with the readout broken, and while every frame is
	 * left out of the averages (more encoders than stamps, a busy ring slot, the encoder profiler), when the values freeze.
	 */
	static boolean timed() {
		return enabled && !broken && GiBudget.fresh(frames, advanced == 0 ? Long.MAX_VALUE : System.nanoTime() - advanced);
	}

	/**
	 * A stage's pass ran in the timed frames between the last two reads that advanced (or, at the first, its average is above
	 * 0); false for a pass that stopped, whose average only fades. Meaningful while timed().
	 */
	static boolean ran(int stage) {
		return (ran & 1 << stage) != 0;
	}

	/**
	 * The GI stages' GPU time not in any stage: the span from the first to the last GI encoder minus the stages' sum, that is the
	 * span's time no GI encoder ran (WAIT before the trace, GAPS after its start) less the stages' time that ran at once (OVERLAP).
	 */
	private static float untimed() {
		float sum = values[TRACE] + values[DISTANT] + values[DENOISE] + values[COMPOSE] + values[REFIT] + values[REFLECT] + values[SHAFTS]
			+ values[GLASS] + values[GLASS_BLEND] + values[REFRACT] + values[TRANSLUCENT] + values[CACHE] + values[OTHER];
		return Math.max(0, values[TOTAL] - sum);
	}

	/**
	 * F3's frame line: where a frame's time goes besides the GI stages. "frame 20.8 ms · GPU 19.6 · GI CPU 1.2 · GI untimed 0.3":
	 * the wall time between traced frames, the whole frame's GPU time (the dynamic resolution's average of retired command
	 * buffers), the render thread's time in GI code, and the part of the GI span above that no stage times (encoders without a
	 * stamp, gaps between them, other work the GPU ran in between). A GPU time near the frame time means the GPU bounds the
	 * frame; well under it, the CPU or the display does.
	 */
	static String framePart() {
		if (!enabled || wallMs <= 0) return "";
		double gpu = mcopt.metal.shade.taa.ShadeTaa.ON ? mcopt.metal.shade.taa.ShadeTaa.gpuFrameMs() : 0;
		StringBuilder s = new StringBuilder(ShadeLang.t("cuadro ", "frame ")).append(ms(wallMs)).append(" ms");
		if (gpu > 0) s.append(" · GPU ").append(ms((float) gpu));
		s.append(ShadeLang.t(" · CPU de GI ", " · GI CPU ")).append(ms(cpuMs));
		if (frames > 0) s.append(ShadeLang.t(" · GI sin medir ", " · GI untimed ")).append(ms(untimed()));
		return s.toString();
	}

	/** F3's hitch line (ShadePathGi.debugLines): GI's hitches and render-thread compiles of the last minute, "" with none. */
	static String hitchPart() {
		return hitchText(false);
	}

	/** F3 (ShadePathGi.debugLines): reading it keeps the stamps on for a second. */
	static String debugPart() {
		debugRead = System.nanoTime();
		return compact;
	}

	/**
	 * The GI_TRY test switches and the preview test switches that are on, read from the same properties as ShadePixelGi and
	 * named in a word each ("try lights filter bounces paired refl"), or "" with none on. The text is rebuilt only when the set
	 * changes. Each switch has its own bit of `on` (PTGI_ISOLATION.md, allocation table: F3 words).
	 */
	static String tries() {
		int on = (Live.b(GiTestKey.LIGHT_MEMORY, false) ? 1 : 0)
			| (Live.b(GiTestKey.FILTER, false) ? 4 : 0) | (Live.b(GiTestKey.BOUNCE_REUSE, false) ? 8 : 0)
			| (Live.b(GiTestKey.SECOND_PAIR, false) ? 16 : 0) | (Live.b(GiTestKey.REFLECTIONS, false) ? 32 : 0)
			| (Live.b(ShadePixelGi.HIGHLIGHTS, false) ? 64 : 0) | (ShadeExperimental.PTGI_DEV && Live.b(GiTestKey.REFERENCE, false) ? 128 : 0)
			| (Live.b(GiTestKey.SHAFTS, false) ? 256 : 0)
			| (Live.b(mcopt.metal.shade.light.GiEntityLights.KEY, false) ? 512 : 0) | (Live.b(GiTestKey.FAR_RANGE, false) ? 1024 : 0)
			| (Live.b(GiTestKey.ROUGH_REFLECTIONS, false) ? 2048 : 0) | (Live.b(GiTestKey.MANY_LIGHTS, false) ? 4096 : 0)
			| (Live.b(GiTestKey.SKY_BLEND, true) ? 8192 : 0) // on by default
			| (Live.b(GiTestKey.SURFACE_PATHS, false) ? 16384 : 0)
			| (Live.b(GiTestKey.MATERIALS, false) ? 32768 : 0)
			| (Live.b(GiDimensions.KEY, false) ? 65536 : 0)
			| (Live.b(ShadePixelGi.DETAIL, false) ? 131072 : 0)
			| (Live.b(GiTestKey.BOUNCE_SAMPLE_REUSE, false) ? 262144 : 0)
			| (Live.b(ShadePixelGi.LIGHT_EDITS, false) ? 524288 : 0)
			| (Live.b(GiTestKey.REFRACTION, false) ? 1048576 : 0)
			| (Live.b(GiTestKey.CAUSTICS, false) ? 2097152 : 0)
			| (Live.b(ShadePixelGi.METALFX_ENERGY, true) ? 0 : 4194304) // on by default: named only when turned off
			| (Live.b(ShadePixelGi.TRANSLUCENTS, false) ? 8388608 : 0) | (Live.b(ShadePixelGi.LEAF_LIGHT, false) ? 16777216 : 0)
			| (ShadePixelGi.youngPrior() > 0 ? 33554432 : 0) | (ShadePixelGi.youngPaths() != 0 ? 67108864 : 0)
			| (Live.b(ShadePixelGi.LIGHT_CACHE, false) ? 134217728 : 0)
			| (Live.b(ShadePixelGi.YOUNG_CLAMP, true) ? 0 : 268435456) // on by default: named only when turned off
			| (ShadePixelGi.bounceScale() < 100 ? 536870912 : 0);
		// the young paths' budget (mcopt.shade.ptgi.test.youngPaths.budget), shown beside "paths": 0 no limit
		int budget = (on & 67108864) != 0 ? Math.round(Live.f(ShadePixelGi.YOUNG_BUDGET, 0f, 0f, 100f)) : 0;
		int bounce = ShadePixelGi.bounceScale(); // (mcopt.shade.ptgi.test.bounceScale, shown with its share)
		if (on != triesSeen || budget != budgetSeen || bounce != bounceSeen) {
			triesSeen = on;
			budgetSeen = budget;
			bounceSeen = bounce;
			StringBuilder s = new StringBuilder(ShadeLang.t("prueba", "try"));
			if ((on & 1) != 0) s.append(ShadeLang.t(" luces", " lights"));
			if ((on & 4) != 0) s.append(ShadeLang.t(" filtro", " filter"));
			if ((on & 8) != 0) s.append(ShadeLang.t(" rebotes", " bounces"));
			if ((on & 16) != 0) s.append(ShadeLang.t(" pares", " paired"));
			if ((on & 32) != 0) s.append(ShadeLang.t(" reflejos", " refl"));
			if ((on & 64) != 0) s.append(ShadeLang.t(" brillos", " highlights"));
			if ((on & 128) != 0) s.append(ShadeLang.t(" referencia", " ref"));
			if ((on & 256) != 0) s.append(ShadeLang.t(" rayos", " shafts"));
			if ((on & 512) != 0) s.append(ShadeLang.t(" entidades", " entities"));
			if ((on & 1024) != 0) s.append(ShadeLang.t(" lejos", " range"));
			if ((on & 2048) != 0) s.append(ShadeLang.t(" rugosos", " rough"));
			if ((on & 4096) != 0) s.append(ShadeLang.t(" muchas", " many"));
			if ((on & 8192) != 0) s.append(ShadeLang.t(" cielo", " sky"));
			if ((on & 16384) != 0) s.append(ShadeLang.t(" superficies", " surface"));
			if ((on & 32768) != 0) s.append(ShadeLang.t(" materiales", " materials"));
			if ((on & 65536) != 0) s.append(ShadeLang.t(" dims", " dims"));
			if ((on & 131072) != 0) s.append(ShadeLang.t(" detalle", " detail"));
			if ((on & 262144) != 0) s.append(ShadeLang.t(" reuso", " reuse"));
			if ((on & 524288) != 0) s.append(ShadeLang.t(" lamparas", " lamps"));
			if ((on & 1048576) != 0) s.append(ShadeLang.t(" refraccion", " refr"));
			if ((on & 2097152) != 0) s.append(ShadeLang.t(" causticas", " caustics"));
			if ((on & 4194304) != 0) s.append(ShadeLang.t(" sin-energia", " no-energy"));
			if ((on & 8388608) != 0) s.append(ShadeLang.t(" translucidos", " translucent"));
			if ((on & 16777216) != 0) s.append(ShadeLang.t(" hojas", " leaves"));
			if ((on & 33554432) != 0) s.append(ShadeLang.t(" previa", " prior"));
			if ((on & 67108864) != 0) s.append(ShadeLang.t(" caminos", " paths")).append(budget > 0 ? " " + budget + "%" : "");
			if ((on & 134217728) != 0) s.append(ShadeLang.t(" caché", " cache"));
			if ((on & 268435456) != 0) s.append(ShadeLang.t(" sin-calma", " no-clamp"));
			if ((on & 536870912) != 0) s.append(ShadeLang.t(" rebote ", " bounce ")).append(bounce).append('%');
			triesText = on == 0 ? "" : s.toString();
		}
		return triesText;
	}

	/** The diag line's part (ShadePathGi.diagPart): the latest measurement of the last minute, in English like the rest of the line. */
	static String diagPart() {
		if (!everEnabled || measured == 0 || System.nanoTime() - measured > 2 * DIAG_PERIOD) return "";
		double gpu = mcopt.metal.shade.taa.ShadeTaa.ON ? mcopt.metal.shade.taa.ShadeTaa.gpuFrameMs() : 0;
		return String.format(Locale.ROOT, ", GI GPU %.2f ms (trace %.2f, distant %.2f, denoise %.2f, compose %.2f, refits %.2f, scene builds %.2f per frame, %d builds so far%s%s%s%s%s%s, other passes %.2f; waiting before the trace %.2f, gaps %.2f, overlap %.2f; untimed %.2f; guide clear %.2f), frame %.2f ms, frame GPU %.2f ms, GI CPU %.2f ms",
			values[TOTAL], values[TRACE], values[DISTANT], values[DENOISE], values[COMPOSE], values[REFIT], values[BUILDS], (long) values[JOBS],
			values[REFLECT] > 0 ? String.format(Locale.ROOT, ", traced reflections %.2f", values[REFLECT]) : "",
			values[SHAFTS] > 0 ? String.format(Locale.ROOT, ", light shafts %.2f", values[SHAFTS]) : "",
			values[GLASS] > 0 ? String.format(Locale.ROOT, ", traced glass mirror %.2f and blend %.2f", values[GLASS], values[GLASS_BLEND]) : "",
			values[REFRACT] > 0 ? String.format(Locale.ROOT, ", refracted view %.2f", values[REFRACT]) : "",
			values[TRANSLUCENT] > 0 ? String.format(Locale.ROOT, ", translucent light %.2f", values[TRANSLUCENT]) : "",
			values[CACHE] > 0 ? String.format(Locale.ROOT, ", light cache %.2f", values[CACHE]) : "",
			values[OTHER], values[WAIT], values[GAPS], values[OVERLAP], untimed(), values[GUIDES], wallMs, gpu, cpuMs) + (hitchText(true).isEmpty() ? ", no GI hitches" : ", " + hitchText(true));
	}

	/**
	 * The HUD line (PathGiHudMixin), top left, while the option is on and F3 is closed; the test switches that are on go on a
	 * second short line below it, as in F3.
	 */
	public static void hud(GuiGraphicsExtractor graphics, boolean debugScreen) {
		if (debugScreen || compact.isEmpty() || !Live.b(HUD, false) || !ShadePathGi.running()) return;
		line(graphics, "GI " + compact, 0);
		String tries = tries(), reference = ShadePixelGi.referenceText();
		int row = 1;
		if (!tries.isEmpty()) line(graphics, "GI " + tries, row++);
		if (!reference.isEmpty()) line(graphics, "GI " + reference, row);
	}

	private static void line(GuiGraphicsExtractor graphics, String text, int row) {
		var font = Minecraft.getInstance().font;
		int y = 2 + row * font.lineHeight;
		// F3's backdrop and text colours
		graphics.fill(1, y - 1, 3 + font.width(text), y + font.lineHeight, 0x90505050);
		graphics.text(font, text, 2, y, 0xFFE0E0E0, false);
	}
}
