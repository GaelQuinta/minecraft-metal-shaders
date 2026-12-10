// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

/**
 * The author's sky in the traced glass mirror (mcopt.shade.ptgi.test.reflections.glassSky, GiTestKey.GLASS_SKY): the
 * pipeline of ptgi_glass_sky.metal, which calls his sky reflection and glossy glint as they are. It is compiled after the
 * water module's own pass library (ShadeWater.librarySource, with that module's defines), not into the GI ray library, and
 * only once the glass mirror asks for it, on the background compile pool. Nothing here runs with path tracing or the glass
 * mirror off, and nothing changes the author's sources.
 */
final class GiGlassSky {
	private GiGlassSky() {}

	private static volatile long pipeline;
	private static volatile boolean started, failed;

	/**
	 * The full-screen pipeline (id&lt;MTLRenderPipelineState&gt;), 0 while it builds, after a failure, or without the water
	 * module (his glossy glass is part of it). The first call starts the build.
	 */
	static long pipeline() {
		long built = pipeline;
		if (built != 0 || failed) return built;
		if (!mcopt.metal.shade.water.ShadeWater.MODULE || !ShadeRender.ready()) return 0;
		if (!started) {
			started = true;
			Runnable build = () -> {
				try {
					long library = ShadeRender.library(source());
					try {
						pipeline = ShadeRender.pipeline(library, "gi_glass_sky_vs", "gi_glass_sky_fs", ShadeRender.RGBA16F, ShadeRender.BLEND_NONE);
					} finally {
						mcopt.metal.MetalBridge.release(library);
					}
				} catch (Throwable e) {
					failed = true;
					System.out.println("[mcopt] shade: the glass mirror's sky failed to build, the GI sky stays: " + e);
				}
			};
			if (!ShadeCompile.background(build)) build.run();
		}
		return 0;
	}

	/** The water module's pass library (as the translucent terrain's: MCOPT_HDR with the HDR world) + ptgi_glass_sky.metal. */
	static String source() {
		return (ShadeConfig.HDR ? "#define MCOPT_HDR\n" : "") + mcopt.metal.shade.water.ShadeWater.librarySource() + "\n"
			+ ShadeMsl.resource("ptgi_glass_sky.metal");
	}
}
