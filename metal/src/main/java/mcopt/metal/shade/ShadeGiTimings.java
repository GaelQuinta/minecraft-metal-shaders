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
	private static final int TOTAL = 0, TRACE = 1, DISTANT = 2, DENOISE = 3, COMPOSE = 4, REFIT = 5, BUILDS = 6, JOBS = 7, VALUES = 8;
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
	private static int triesSeen;
	private static String triesText = "";

	private ShadeGiTimings() {}

	private static final class Native {
		static final MethodHandle ENABLE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gi_timing_enable").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_INT)),
			READ = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gi_timing_read").orElseThrow(),
				FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_INT));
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

	private static void update() throws Throwable {
		long now = System.nanoTime();
		if (DIAG && (diagWindow == 0 || now - diagWindow >= DIAG_PERIOD)) diagWindow = now;
		boolean want = Live.b(HUD, false) || now - debugRead < SECOND || (DIAG && now - diagWindow < DIAG_WINDOW);
		if (want != enabled) {
			Native.ENABLE.invokeExact(want ? 1 : 0);
			enabled = want;
			everEnabled |= want;
			frames = 0;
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
		if (values[DENOISE] > 0) s.append(ShadeLang.t(" · filtro ", " · denoise ")).append(ms(values[DENOISE]));
		if (values[COMPOSE] >= .05f) s.append(ShadeLang.t(" · mezcla ", " · compose ")).append(ms(values[COMPOSE]));
		return s.append(ShadeLang.t(" · escena ", " · scene ")).append(ms(values[REFIT] + values[BUILDS])).toString();
	}

	/** F3 (ShadePathGi.debugLines): reading it keeps the stamps on for a second. */
	static String debugPart() {
		debugRead = System.nanoTime();
		return compact;
	}

	/**
	 * The GI_TRY test switches that are on, read from the same properties as ShadePixelGi and named in a word each
	 * ("try lights filter bounces"), or "" with none on. The text is rebuilt only when the set changes.
	 */
	static String tries() {
		int on = (Live.b(GiTestKey.LIGHT_MEMORY, false) ? 1 : 0)
			| (Live.b(GiTestKey.FILTER, false) ? 4 : 0) | (Live.b(GiTestKey.BOUNCE_REUSE, false) ? 8 : 0);
		if (on != triesSeen) {
			triesSeen = on;
			StringBuilder s = new StringBuilder(ShadeLang.t("prueba", "try"));
			if ((on & 1) != 0) s.append(ShadeLang.t(" luces", " lights"));
			if ((on & 4) != 0) s.append(ShadeLang.t(" filtro", " filter"));
			if ((on & 8) != 0) s.append(ShadeLang.t(" rebotes", " bounces"));
			triesText = on == 0 ? "" : s.toString();
		}
		return triesText;
	}

	/** The diag line's part (ShadePathGi.diagPart): the latest measurement of the last minute, in English like the rest of the line. */
	static String diagPart() {
		if (!everEnabled || measured == 0 || System.nanoTime() - measured > 2 * DIAG_PERIOD) return "";
		return String.format(Locale.ROOT, ", GI GPU %.2f ms (trace %.2f, distant %.2f, denoise %.2f, compose %.2f, refits %.2f, scene builds %.2f per frame, %d builds so far)",
			values[TOTAL], values[TRACE], values[DISTANT], values[DENOISE], values[COMPOSE], values[REFIT], values[BUILDS], (long) values[JOBS]);
	}

	/**
	 * The HUD line (PathGiHudMixin), top left, while the option is on and F3 is closed; the test switches that are on go on a
	 * second short line below it, as in F3.
	 */
	public static void hud(GuiGraphicsExtractor graphics, boolean debugScreen) {
		if (debugScreen || compact.isEmpty() || !Live.b(HUD, false) || !ShadePathGi.running()) return;
		line(graphics, "GI " + compact, 0);
		String tries = tries();
		if (!tries.isEmpty()) line(graphics, "GI " + tries, 1);
	}

	private static void line(GuiGraphicsExtractor graphics, String text, int row) {
		var font = Minecraft.getInstance().font;
		int y = 2 + row * font.lineHeight;
		// F3's backdrop and text colours
		graphics.fill(1, y - 1, 3 + font.width(text), y + font.lineHeight, 0x90505050);
		graphics.text(font, text, 2, y, 0xFFE0E0E0, false);
	}
}
