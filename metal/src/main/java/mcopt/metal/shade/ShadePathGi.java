// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import net.minecraft.client.multiplayer.ClientLevel;

/** Owns the local tracing scene and the screen-space receiver guides together. */
public final class ShadePathGi {
	static final String KEY = "mcopt.shade.ptgi";
	static final String DEEP_BOUNCES = KEY + ".diffuseReuse";
	private static volatile ClientLevel world;
	private static volatile boolean running;
	private static boolean failed;

	private ShadePathGi() {}

	private static boolean enabled() {
		return ShadeExperimental.PTGI && Live.b(KEY, false) && ShadeConfig.HDR && !ShadeBindings.fallback()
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
		try {
			ShadePixelGi.taaSource();
			ShadeChunkGi.frame(ctx, level, frame);
			ShadePixelGi.prepare(ctx);
			ShadeFarGi.frame(ctx, level, frame);
			running = true;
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

	// Read by the pipeline compiler as well as the render thread. Only publish success after the device accepts the scene.
	public static boolean running() { return running && enabled(); }

	public static boolean traceMovingLights() {
		return running() && Live.b("mcopt.shade.ptgi.blockLights", true) && Live.b("mcopt.shade.ptgi.movingLights", true);
	}

	// The terrain stages must be the GI variant (ShadeTerrain builds it in the background after a toggle): only they write guides.
	static boolean ready() { return running && !failed && mcopt.metal.shade.terrain.ShadeTerrain.giVariant() && ShadeChunkGi.ready(); }

	public static void fail(Throwable cause) {
		System.err.println("[mcopt] Path-traced GI unavailable: " + cause);
		close();
		failed = true;
	}

	public static void close() {
		failed = false;
		if (world == null) return;
		world = null;
		running = false;
		ShadePixelGi.close();
		ShadeFarGi.close();
		ShadeChunkGi.close();
		ShadeGiPbr.clear();
	}

	static String debugPart() {
		if (!ShadeExperimental.PTGI || !Live.b(KEY, false)) return "";
		if (!Live.b("mcopt.shade.light2", ShadeConfig.LIGHT2)) return " · GI inactive (Improved lighting off)";
		String status = failed ? "unavailable" : !running ? "inactive" : !ready() ? ShadeChunkGi.status() : ShadePixelGi.status();
		return " · GI " + status;
	}
}
