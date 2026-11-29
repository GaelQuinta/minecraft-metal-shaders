// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import net.minecraft.client.multiplayer.ClientLevel;

/** Owns the local tracing scene and the screen-space receiver guides together. */
public final class ShadePathGi {
	static final String KEY = "mcopt.shade.ptgi";
	static final String DIRECT_PRESENT = KEY + ".directPresent";
	static final String DEEP_BOUNCES = KEY + ".diffuseReuse";
	static final String LOW_LATENCY = KEY + ".lowLatency";
	static final String FRAME_INTERPOLATION = KEY + ".frameGeneration";
	static final boolean DIRECT_PRESENT_DEFAULT = true;
	private static volatile ClientLevel world;
	private static volatile boolean running;
	private static boolean failed;

	private ShadePathGi() {}

	private static boolean enabled() {
		return Live.b(KEY, false) && ShadeConfig.HDR && !ShadeBindings.fallback()
			&& Live.b("mcopt.shade.light2", ShadeConfig.LIGHT2);
	}

	static void frame(long ctx, ClientLevel level, ShadeFrame frame) {
		if (world != null && world != level) close();
		if (level == null || !enabled()) {
			if (world != null || failed) close();
			return;
		}
		if (failed) return;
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
		running = true;
		try {
			ShadePixelGi.prepare(ctx);
			ShadeChunkGi.frame(ctx, level, frame);
			ShadeFarGi.frame(ctx, level, frame);
		} catch (Throwable e) {
			fail(e);
		}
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

	public static boolean traceMovingLights() {
		return enabled() && Live.b("mcopt.shade.ptgi.blockLights", true) && Live.b("mcopt.shade.ptgi.movingLights", true);
	}

	/** Render-thread presentation policy for a world with the path tracer running. */
	public static boolean directPresentation() {
		return running && !failed && Live.b(DIRECT_PRESENT, DIRECT_PRESENT_DEFAULT);
	}

	public static boolean lowLatency() {
		return directPresentation() && (!frameInterpolation() || mcopt.metal.FrameGen.unavailable()) && Live.b(LOW_LATENCY, true);
	}

	public static boolean frameInterpolation() {
		return running && !failed && Live.b(FRAME_INTERPOLATION, Boolean.getBoolean("mcopt.metal.framegen"));
	}

	static boolean ready() { return running && !failed && ShadeChunkGi.ready(); }

	static void fail(Throwable cause) {
		System.err.println("[mcopt] Path-traced GI unavailable: " + cause);
		close();
		failed = true;
	}

	public static void close() {
		world = null;
		running = false;
		failed = false;
		ShadePixelGi.close();
		ShadeFarGi.close();
		ShadeChunkGi.close();
	}

	static String debugPart() {
		if (!Live.b(KEY, false)) return "";
		if (!Live.b("mcopt.shade.light2", ShadeConfig.LIGHT2)) return " · GI inactive (Improved lighting off)";
		String status = failed ? "unavailable" : !running ? "inactive" : !ready() ? ShadeChunkGi.status() : ShadePixelGi.status();
		return " · GI " + status + mcopt.metal.FrameGen.status();
	}
}
