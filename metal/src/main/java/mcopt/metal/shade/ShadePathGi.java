// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.ValueLayout;
import java.lang.invoke.MethodHandle;
import mcopt.metal.MetalBridge;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Options;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.network.chat.Component;

/** Owns the local tracing scene and the screen-space receiver guides together. */
public final class ShadePathGi {
	static final String KEY = "mcopt.shade.ptgi";
	static final String DEEP_BOUNCES = KEY + ".diffuseReuse";
	private static volatile ClientLevel world;
	private static volatile boolean running;
	private static boolean failed;
	/** What keeps path tracing off (blocker): nothing, this GPU, a missing hook or the shaders' fallback, HDR off, Improved lighting off. */
	private static final int NONE = 0, DEVICE = 1, HOOKS = 2, NO_HDR = 3, LIGHTING = 4;
	private static int device; // hardware ray tracing of the Apple9 family: 1 yes, -1 no, 0 not asked yet
	private static int told; // the blocker the action bar last said (tell): each is said once a session
	private static boolean hdrLogged; // NO_HDR's property named in the log, once
	private static volatile boolean stopped; // fail() ran: tell says so once, on the render thread
	/** An error escaped frame's body: it is skipped, unlogged, until the level or the PTGI switch changes (one log line, not one a frame). */
	private static boolean quiet, quietSwitch;
	private static ClientLevel quietLevel;

	private ShadePathGi() {}

	static boolean enabled() {
		return ShadeExperimental.PTGI && Live.b(KEY, false) && blocker() == NONE;
	}

	private static int blocker() {
		if (!deviceSupported()) return DEVICE;
		if (!ShadeGiHooks.missing().isEmpty() || ShadeBindings.fallback()) return HOOKS; // (an essential mixin did not take; the shaders could not start)
		if (!ShadeConfig.HDR) { // (on by default: mcopt's own far terrain turns it off, or mcopt.shade.hdr=false by hand)
			if (!hdrLogged) System.err.println("[mcopt] Path-traced GI unavailable: it needs the HDR pipeline, off with "
				+ (ShadeConfig.LOD ? "mcopt.lod=true (far terrain)" : "mcopt.shade.hdr=false"));
			hdrLogged = true;
			return NO_HDR;
		}
		if (!Live.b("mcopt.shade.light2", ShadeConfig.LIGHT2)) return LIGHTING;
		return NONE;
	}

	/**
	 * Why path tracing cannot run on this Mac, in this game or with these settings, or null: the options page shows it on the
	 * greyed-out switch (ShadeGiPage) and the action bar says it once when the switch is on (tell).
	 */
	static String unavailable() {
		return reason(blocker());
	}

	private static String reason(int blocker) {
		return switch (blocker) {
			case DEVICE -> ShadeLang.t("Requiere un Mac M3 o posterior", "Needs an M3 or later Mac");
			case HOOKS -> ShadeLang.t("No disponible, ver el registro", "Unavailable, see the log");
			case NO_HDR -> ShadeConfig.LOD ? ShadeLang.t("No con el terreno lejano", "Not with far terrain")
				: ShadeLang.t("Requiere el pipeline HDR, ver el registro", "Needs the HDR pipeline, see the log");
			case LIGHTING -> ShadeLang.t("Requiere iluminación mejorada", "Needs Improved lighting");
			default -> null;
		};
	}

	/** Asked once, before any scene exists: an M1 or M2 is told on the options page instead of getting a switch that does nothing. */
	private static boolean deviceSupported() {
		if (device == 0) {
			try {
				device = (int) Native.DEVICE_SUPPORTED.invokeExact() != 0 ? 1 : -1;
			} catch (Throwable e) {
				device = -1;
				System.err.println("[mcopt] Path-traced GI: could not ask the GPU about ray tracing: " + e);
			}
			if (device < 0) System.err.println("[mcopt] Path-traced GI unavailable: it needs hardware ray tracing (Apple M3 or newer)");
		}
		return device > 0;
	}

	/**
	 * The action bar, as the K key's own line (PathGiKey): why a switch that is on does nothing here, once for each reason, and
	 * that tracing stopped after an error, once for each failure.
	 */
	private static void tell() {
		Minecraft mc = Minecraft.getInstance();
		if (mc.player == null) return;
		int b = Live.b(KEY, false) ? blocker() : NONE;
		if (b != told) {
			told = b;
			if (b != NONE) mc.player.sendOverlayMessage(Options.genericValueLabel(Component.literal(ShadeGiOptions.PATH_TRACING.caption()), Component.literal(reason(b))));
		}
		if (stopped) {
			stopped = false;
			mc.player.sendOverlayMessage(Component.literal(ShadeLang.t("La iluminación trazada se detuvo por un error (ver el registro)",
				"Path-traced lighting stopped after an error (see the log)")));
		}
	}

	private static final class Native {
		static final MethodHandle DEVICE_SUPPORTED = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gi_device_supported").orElseThrow(),
			FunctionDescriptor.of(ValueLayout.JAVA_INT));
	}

	/** ShadeFrameUpdater, every frame: nothing from path tracing reaches the frame loop (an error turns it off, fail). */
	static void frame(long ctx, ClientLevel level, ShadeFrame frame) {
		boolean on = false;
		try {
			on = Live.b(KEY, false);
			if (quiet && level == quietLevel && on == quietSwitch) { tell(); return; } // (tell says each thing once: it cannot repeat)
			quiet = false;
			quietLevel = null;
			frameInner(ctx, level, frame);
		} catch (Throwable e) {
			if (!quiet) fail(e);
			quiet = true;
			quietLevel = level;
			quietSwitch = on;
		}
	}

	private static void frameInner(long ctx, ClientLevel level, ShadeFrame frame) {
		if (ShadeExperimental.PTGI_DEV) GiTestCamera.frame(); // (mcopt.shade.ptgi.test.camera, developer aid: -Dmcopt.shade.ptgi.dev=true)
		tell();
		if (world != null && world != level) close();
		boolean enabled = enabled();
		if (level == null || !enabled) {
			if (!enabled) GiWarmUp.cancel(); // Returning to the title with PTGI enabled keeps the warm-up.
			if (world != null || failed) close();
			ShadeGiQuality.idle(); // (the quality level's knobs back as found: one boolean while nothing was written)
			return;
		}
		if (failed) return;
		GiWarmUp.inWorld();
		// Keep the last scene while an unsupported medium is visible. Dimension changes use a new ClientLevel.
		boolean supportedDimension = frame.dimension == ShadeFrame.DIM_OVERWORLD || frame.dimension == ShadeFrame.DIM_NETHER
			|| (frame.dimension == ShadeFrame.DIM_END && mcopt.metal.shade.dims.ShadeDims.on());
		boolean supportedMedium = frame.fogType == ShadeFrame.FOG_AIR || frame.fogType == ShadeFrame.FOG_WATER;
		if (!supportedDimension || !supportedMedium) {
			running = false;
			if (world != null) ShadePixelGi.resetHistory();
			return;
		}
		world = level;
		ShadePixelGi.cacheWorld = System.identityHashCode(level);
		long cpu = ShadeGiTimings.cpuMark();
		try {
			ShadePixelGi.taaSource();
			GiWarmUp.startUp(); // (the session's start-up window: the tracer's preparation at user-initiated until traced light)
			ShadeChunkGi.frame(ctx, level, frame);
			ShadePixelGi.prepare(ctx);
			ShadeFarGi.frame(ctx, level, frame);
			running = true;
			GiWarmUp.worldFrame(); // (the warm-up's priority, and a failure said on the action bar)
			if (ShadeExperimental.PTGI_DEV) GiCapture.frame(level, frame); // (developer aid: -Dmcopt.shade.ptgi.dev=true)
		} catch (Throwable e) {
			fail(e);
		}
		ShadeGiTimings.cpuAdd(cpu);
	}

	/** Dirty callbacks can arrive before entering a world or between rendered frames. */
	public static void changed(int x, int y, int z) {
		if (world != null) { ShadeChunkGi.blockChanged(x, y, z); ShadeFarGi.changed(x>>4, y, z>>4); }
	}

	public static void skyChanged(int x, int y, int z) {
		if (world != null) ShadeChunkGi.skyChanged(x, y, z);
	}

	public static void sectionChanged(int x, int y, int z) {
		if (world != null) { ShadeChunkGi.sectionChanged(x, y, z); ShadeFarGi.changed(x, (y<<4)+15, z); }
	}

	// Read by the pipeline compiler as well as the render thread. Only publish success after the device accepts the scene.
	public static boolean running() { return running && enabled(); }

	public static boolean traceMovingLights() {
		return running() && Live.b("mcopt.shade.ptgi.blockLights", true) && Live.b("mcopt.shade.ptgi.movingLights", true);
	}

	// The terrain stages must be the GI variant (ShadeTerrain builds it in the background after a toggle): only they write guides.
	static boolean ready() { return running && !failed && mcopt.metal.shade.terrain.ShadeTerrain.giVariant() && ShadeChunkGi.ready(); }

	/** Why ready() is false, in a few words (GiWarmUp's start-up wait lines). */
	static String notReadyWhy() {
		if (!running || failed) return "path tracing not running";
		if (!mcopt.metal.shade.terrain.ShadeTerrain.giVariant()) return "the terrain gate: " + mcopt.metal.shade.terrain.ShadeTerrain.giGateWhy();
		return "the scene's first build";
	}

	/** Whether tracing stopped after an error (fail), until the level or the switch changes. */
	static boolean failed() { return failed; }

	public static void fail(Throwable cause) {
		System.err.println("[mcopt] Path-traced GI unavailable: " + cause);
		quietly(GiWarmUp::cancel);
		close();
		failed = true;
		stopped = true;
	}

	/** Never throws (it runs inside fail and from the device's and the level's teardown): a release that fails is logged and the rest still run. */
	public static void close() {
		failed = false;
		quiet = false;
		quietLevel = null;
		if (world == null) return;
		world = null;
		running = false;
		if (ShadeExperimental.PTGI_DEV) quietly(GiCapture::close);
		quietly(ShadePixelGi::close);
		quietly(ShadeFarGi::close);
		quietly(ShadeChunkGi::close);
		quietly(ShadeGiPbr::clear);
	}

	private static void quietly(Runnable release) {
		try {
			release.run();
		} catch (Throwable e) {
			System.err.println("[mcopt] Path-traced GI: " + e);
		}
	}

	/**
	 * F3's GI lines (PathGiDebugMixin): the status, then the stage times while tracing, the frame's time around them
	 * (ShadeGiTimings.framePart), the quality level and budget while their test switch is on, then the test switches that
	 * are on, if any. Kept apart and short, so no line reaches the other column.
	 */
	public static java.util.List<String> debugLines() {
		if (!ShadeExperimental.PTGI || !Live.b(KEY, false)) return java.util.List.of();
		int blocker = blocker();
		if (blocker == LIGHTING) return java.util.List.of("GI inactive (Improved lighting off)");
		if (blocker != NONE) return java.util.List.of(blocker == DEVICE ? "GI unavailable (needs M3 or later)" : blocker == NO_HDR ? (ShadeConfig.LOD ? "GI unavailable (far terrain on)" : "GI unavailable (HDR pipeline off)")
			: "GI unavailable (see the log)");
		String status = failed ? "unavailable" : !running ? "inactive" : !ready() ? ShadeChunkGi.status() : ShadePixelGi.status();
		String times = running && ready() ? ShadeGiTimings.debugPart() : "";
		String tries = running && ready() ? ShadeGiTimings.tries() : "";
		String reference = running && ready() ? ShadePixelGi.referenceText() : "";
		java.util.List<String> lines = new java.util.ArrayList<>(6);
		lines.add("GI " + status);
		String preparing = GiWarmUp.debugPart();
		if (!preparing.isEmpty()) lines.add("GI " + preparing);
		if (!times.isEmpty()) lines.add("GI " + times);
		String cost = running && ready() ? ShadeGiTimings.framePart() : "";
		if (!cost.isEmpty()) lines.add("GI " + cost);
		String hitches = running && ready() ? ShadeGiTimings.hitchPart() : "";
		if (!hitches.isEmpty()) lines.add(hitches);
		String quality = ShadeGiQuality.debugPart();
		if (!quality.isEmpty()) lines.add("GI " + quality);
		if (!tries.isEmpty()) lines.add("GI " + tries);
		if (!reference.isEmpty()) lines.add("GI " + reference);
		return lines;
	}

	/** The diag log line's GI GPU times (ShadeDiag), or nothing while no scene is traced. */
	static String diagPart() {
		return running() ? ShadeGiTimings.diagPart() : "";
	}
}
