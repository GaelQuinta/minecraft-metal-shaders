// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemoryLayout;
import java.lang.invoke.MethodHandle;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import mcopt.metal.MetalBridge;
import org.joml.Matrix4f;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import static java.lang.foreign.ValueLayout.*;

/** Traces from rasterized receiver guides and composites diffuse radiance before the HDR post effects. */
public final class ShadePixelGi {
	private static final int MATERIAL_FORMAT = 115, RASTER_DEPTH_FORMAT = 55; // RGBA16F, R32F
	private static final long[] guides = new long[3];
	private static final Matrix4f previous = new Matrix4f(), reprojection = new Matrix4f();
	private static long state, preparation, lastFrame;
	private static boolean active, resolvedThisFrame, history, mirrors;
	private static int movingLightMode;
	private static int sequence, lastOptions, previousSide, lastResolveMethod;
	private static long frameTraceSize, lastTraceSize;
	private static double prevX, prevY, prevZ;
	private static String status = "preparing";

	private ShadePixelGi() {}

	private static final class Native {
		static MethodHandle function(String name, MemoryLayout result, MemoryLayout... args) {
			return Linker.nativeLinker().downcallHandle(MetalBridge.library().find(name).orElseThrow(), FunctionDescriptor.of(result, args));
		}
		static final MethodHandle NEW = function("mc_gipixel_new", JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT),
			PREPARE = function("mc_gipixel_prepare", JAVA_LONG, JAVA_LONG, JAVA_LONG),
			TAA_SOURCE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_taa_source").orElseThrow(), FunctionDescriptor.ofVoid(JAVA_LONG)),
			TAKE = function("mc_gipixel_take", JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT),
			END_PREPARE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_end_prepare").orElseThrow(), FunctionDescriptor.ofVoid(JAVA_LONG)),
			MIRRORS = function("mc_gipixel_mirrors", JAVA_INT, JAVA_LONG),
			BEGIN = function("mc_gipixel_begin_scaled", JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT),
			TARGET = function("mc_gipixel_target", JAVA_LONG, JAVA_LONG, JAVA_INT),
			RESOLVE = function("mc_gipixel_resolve", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG),
			RESOLVE_OPAQUE = function("mc_gipixel_resolve_opaque", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG),
			FREE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_free").orElseThrow(), FunctionDescriptor.ofVoid(JAVA_LONG));
	}

	public static int debug() {
		return switch (Live.s("mcopt.shade.ptgi.view", "scene")) {
			case "indirect" -> 1;
			case "coverage" -> 2;
			case "raw" -> 3;
			default -> 0;
		};
	}

	public static boolean captureFormats(int[] formats) {
		return formats.length == 4 && formats[1] == MATERIAL_FORMAT && formats[2] == RASTER_DEPTH_FORMAT && formats[3] == MATERIAL_FORMAT;
	}

	private enum TraceScale {
		QUARTER(1, 4), THIRD(1, 3), TWO_FIFTHS(2, 5), HALF(1, 2), FULL(1, 1);

		private static final TraceScale[] AUTO_TIERS = {HALF, TWO_FIFTHS, THIRD};
		private static final long AUTO_PIXEL_BUDGET = 500_000;
		final int numerator, denominator;
		TraceScale(int numerator, int denominator) {
			this.numerator = numerator;
			this.denominator = denominator;
		}

		long extent(int axis) {
			return Math.ceilDiv((long) axis * numerator, denominator);
		}

		static TraceScale automatic(int width, int height) {
			// Match the rounded Metal texture extents. The output allocation stays
			// constant as world DRS adjusts the active viewport between frames.
			for (TraceScale tier : AUTO_TIERS)
				if (tier.extent(width) * tier.extent(height) <= AUTO_PIXEL_BUDGET) return tier;
			return QUARTER;
		}
	}

	private static TraceScale traceScale(int width, int height) {
		return switch (Live.s("mcopt.shade.ptgi.scale", "auto")) {
			case "25" -> TraceScale.QUARTER;
			case "33" -> TraceScale.THIRD;
			case "40" -> TraceScale.TWO_FIFTHS;
			case "100" -> TraceScale.FULL;
			case "auto" -> TraceScale.automatic(width, height);
			default -> TraceScale.HALF;
		};
	}

	// Frame-local selection also controls which reconstruction resources are allocated.
	private static int frameFilter;
	private static TraceScale frameScale;

	static boolean active() { return active; }
	static boolean needsResolve() { return active && !resolvedThisFrame; }
	static int[] formats(int scene) { return new int[] {scene, MATERIAL_FORMAT, RASTER_DEPTH_FORMAT, MATERIAL_FORMAT}; }
	static long[] targets(long scene) { return new long[] {scene, guides[0], guides[1], guides[2]}; }
	static String status() { return status; }
	static void resetHistory() { history = active = false; }

	static void close() {
		ShadeEntityGeometry.close();
		resetHistory();
		status = "preparing";
		try {
			if (preparation != 0) Native.END_PREPARE.invokeExact(preparation);
			if (state != 0) Native.FREE.invokeExact(state);
			preparation = 0;
		}
		catch (Throwable e) { throw new IllegalStateException("Cannot release GI image resources", e); }
		state = 0;
	}

	private static boolean taaSourceSent;

	/** taa.metal's GI variant includes ptgi_taa.metal: mctaa.m takes its text from here when it first builds that variant. */
	static void taaSource() throws Throwable {
		if (taaSourceSent) return;
		ByteBuffer source = MemoryUtil.memUTF8(ShadeMsl.resource("ptgi_taa.metal"));
		try {
			Native.TAA_SOURCE.invokeExact(MemoryUtil.memAddress(source));
		} finally {
			MemoryUtil.memFree(source);
		}
		taaSourceSent = true;
	}

	// The standalone Metal fixtures read this same list in the same compilation order.
	private static String shaderSource() {
		StringBuilder source = new StringBuilder(ShadeMsl.GI_DEFINE);
		ShadeMsl.resource("ptgi_pipeline.txt").lines().filter(name -> !name.isBlank()).forEach(name ->
			source.append("#line 1 \"").append(name).append("\"\n").append(ShadeMsl.resource(name)).append('\n'));
		return source.toString();
	}

	static void prepare(long ctx) throws Throwable {
		if (state != 0 || preparation != 0 || !ShadeCompile.PARALLEL) return;
		ByteBuffer source = MemoryUtil.memUTF8(shaderSource());
		try {
			preparation = (long) Native.PREPARE.invokeExact(ctx, MemoryUtil.memAddress(source));
			if (preparation == 0) throw new IllegalStateException("Could not start the GI shader compiler");
			status = "compiling ray pipelines";
		} finally { MemoryUtil.memFree(source); }
	}

	static void begin(long enc, int allocWidth, int allocHeight, int width, int height, boolean dynamic) {
		active = false;
		resolvedThisFrame = false;
		if (!ShadePathGi.ready()) { ShadeEntityGeometry.close(); history = false; return; }
		try (MemoryStack stack = MemoryStack.stackPush()) {
			if (preparation != 0) {
				long err = stack.ncalloc(1, 1, 4096);
				long compiled = (long) Native.TAKE.invokeExact(preparation, err, 4096);
				if (compiled == 0) return;
				Native.END_PREPARE.invokeExact(preparation);
				preparation = 0;
				if (compiled == -1) throw new IllegalStateException(MemoryUtil.memUTF8(err));
				state = compiled;
			}
			if (state == 0) {
				ByteBuffer source = MemoryUtil.memUTF8(shaderSource());
				try {
					long err = stack.ncalloc(1, 1, 4096);
					state = (long) Native.NEW.invokeExact(ShadeBindings.ctx(), MemoryUtil.memAddress(source), err, 4096);
					if (state == 0) throw new IllegalStateException(MemoryUtil.memUTF8(err));
				} finally { MemoryUtil.memFree(source); }
			}
			mirrors = Live.b("mcopt.shade.ptgi.reflections", false) && ShadePbr.strength("specular") > 0
				&& (int) Native.MIRRORS.invokeExact(state) != 0;
			frameFilter = !Live.b("mcopt.shade.ptgi.denoise", true) ? 0
				: "compute".equals(Live.s("mcopt.shade.ptgi.denoiser", "auto")) ? 2 : 1;
			int allocationFlags = (dynamic ? 1 : 0) | (frameFilter == 1 ? 0 : 2);
			frameScale = traceScale(allocWidth, allocHeight);
			frameTraceSize = (long) Native.BEGIN.invokeExact(state, enc, allocWidth, allocHeight, width, height,
				frameScale.numerator, frameScale.denominator, allocationFlags);
			if (frameTraceSize == 0) throw new IllegalStateException("Could not allocate GI guides");
			for (int i = 0; i < guides.length; i++) guides[i] = (long) Native.TARGET.invokeExact(state, i);
			ByteBuffer look = ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN);
			look.putFloat(ShadeLook.GI_CONTROL, Live.b("mcopt.shade.ptgi.entityReceivers", true) ? 1f : 0f);
			movingLightMode = ShadePathGi.traceMovingLights() ? mcopt.metal.shade.light.DynLights.giSourceMode() : 0;
			look.putFloat(ShadeLook.GI_CONTROL + 4, (mirrors ? 1 : 0) | (ShadeFarGi.bind(state) != 0 ? 2 : 0) | (movingLightMode != 0 ? 4 : 0) | (Live.b(ShadeGiArchitecture.PLANT_KEY, false) ? 8 : 0));
			look.putFloat(ShadeLook.GI_CONTROL + 8, 1f);
			look.putFloat(ShadeLook.GI_CONTROL + 12, Live.b("mcopt.shade.ptgi.blockLights", true) ? 1f : 0f);
			ShadeEntityGeometry.begin(state);
			active = true;
		} catch (Throwable e) { ShadePathGi.fail(e); }
	}

	private static float previousConductor;
	private static boolean previousMirrorPoints, previousDiffuseReuse;
	private static int previousEmitterPaths;
	private static boolean previousSecondaryEmitters;

	static void resolve(ShadePost.Context c, boolean opaque) {
		if (!active || c.depth() == 0) { history = false; return; }
		try (MemoryStack stack = MemoryStack.stackPush()) {
			ShadeFrame frame = c.frame();
			long now = System.nanoTime();
			boolean lights = Live.b("mcopt.shade.ptgi.blockLights", true);
			boolean entityReceivers = Live.b("mcopt.shade.ptgi.entityReceivers", true);
			int quarters = Math.round(4 * Live.f("mcopt.shade.ptgi.pixelSamples", 1, 1, 8));
			int samples = quarters >> 2, extra = quarters & 3;
			int bounces = Math.clamp(Live.i("mcopt.shade.ptgi.bounces", 2), 1, 8), view = debug();
			boolean daylight = frame.dimension == ShadeFrame.DIM_OVERWORLD;
			boolean end = frame.dimension == ShadeFrame.DIM_END;
			boolean directionalSky = daylight && Live.b("mcopt.shade.ptgi.directionalSky", true);
			boolean portals = Live.b("mcopt.shade.ptgi.portals", true);
			boolean windowSun = portals && daylight && Live.b("mcopt.shade.ptgi.windowSun", true);
			int emitterPaths = lights ? Math.clamp(Live.i("mcopt.shade.ptgi.emitterPaths", 0), 0, 8) : 0;
			boolean secondaryEmitters = bounces > 1 && Live.b("mcopt.shade.ptgi.secondaryEmitterPaths", false);
			boolean reuse = lights && Live.b(ShadePathGi.DEEP_BOUNCES, false);
			boolean mirrorPoints=Live.b("mcopt.shade.ptgi.mirrorPointLights", false);
			boolean sharedSun = windowSun && Live.b("mcopt.shade.ptgi.windowSunCache", true);
			float conductor = ShadeGiPbr.hasConductors() && Live.b("mcopt.shade.ptgi.conductors", true) ? Math.clamp(ShadePbr.strength("specular"), 0f, 1f) : 0;
			int options = samples | extra << 25 | bounces << 4 | view << 8 | frameScale.ordinal() << 12 | (lights ? 1 << 16 : 0) | (frameFilter != 0 ? 1 << 17 : 0) | (entityReceivers ? 1 << 18 : 0)
				| (sharedSun ? 1 << 30 : 0) | (windowSun ? 1 << 29 : 0) | (portals ? 1 << 23 : 0) | (movingLightMode != 0 ? 1 << 19 : 0)
				| (frame.fogType == ShadeFrame.FOG_WATER ? 1 << 22 : 0) | (directionalSky ? 1 << 24 : 0) | (Live.b(ShadeEntityGeometry.KEY, false) ? 1 << 28 : 0);
			double dx = frame.cameraX - prevX, dy = frame.cameraY - prevY, dz = frame.cameraZ - prevZ;
			int side = ShadeChunkGi.size();
			boolean reset = !history || now - lastFrame > 500_000_000L || dx*dx + dy*dy + dz*dz > 16 || options != lastOptions
				|| side != previousSide || conductor != previousConductor || mirrorPoints != previousMirrorPoints || emitterPaths != previousEmitterPaths
				|| secondaryEmitters != previousSecondaryEmitters || reuse != previousDiffuseReuse;
			if (reset) reprojection.set(frame.viewProj);
			else previous.translate((float) dx, (float) dy, (float) dz, reprojection);

			// GiPixelParams in mcgi.h. Matrices are camera relative, and radiance is in linear scene space.
			ByteBuffer p = stack.calloc(1968).order(ByteOrder.LITTLE_ENDIAN);
			var taa = mcopt.metal.shade.taa.ShadeTaa.current();
			p.putInt(380, entityReceivers ? 1 : 0);
			if (entityReceivers && taa != null && Live.b("mcopt.shade.ptgi.entityMotion", true)) taa.writeEntityMotion(MemoryUtil.memAddress(p) + 368, 32);
			frame.invViewProj.get(0, p); reprojection.get(64, p); frame.view.get(128, p); frame.proj.get(192, p);
			p.putFloat(256, (float)(ShadeChunkGi.originX() - frame.cameraX)).putFloat(260, (float)(ShadeChunkGi.originY() - frame.cameraY))
				.putFloat(264, (float)(ShadeChunkGi.originZ() - frame.cameraZ)).putFloat(268, side);
			for (int k = 0; k < 3; k++) {
				p.putFloat(272 + k*4, frame.sky.lightDir[k]);
				p.putFloat(288 + k*4, daylight || end ? frame.sky.light[k] : 0f);
				p.putFloat(304 + k*4, daylight || end ? frame.sky.ambientSky[k] : 0f);
			}
			p.putFloat(284, mirrors ? (Live.b("mcopt.shade.ptgi.reflectionDenoise", true) ? 2f : 1f) : 0f);
			p.putFloat(316, end ? 1 : 0);
			if (directionalSky) {
				ByteBuffer look = ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN);
				boolean clouds = look.getFloat(ShadeLook.CLOUDS0 + 12) > .5f && look.getFloat(ShadeLook.CLOUDS1) > .5f;
				p.putFloat(1936, frame.sunDir.x).putFloat(1940, frame.sunDir.z).putFloat(1944, clouds ? 1f : 0f).putFloat(1948, 1);
			}
			if (movingLightMode != 0) {
				float[] color = frame.torchLight();
				p.putFloat(1920,color[0]).putFloat(1924,color[1]).putFloat(1928,color[2]).putFloat(1932,movingLightMode);
			}
			p.putFloat(1952, conductor).putFloat(1956, mirrorPoints ? 1f : 0f).putFloat(1960, reuse ? 1f : 0f);
			int maxSunSamples = Live.i("mcopt.shade.ptgi.windowSunSamples", 1024);
			int sharedMode = maxSunSamples >= 1024 ? 6 : maxSunSamples >= 256 ? 5 : 4;
			p.putFloat(300, portals && daylight ? (sharedSun ? sharedMode : windowSun ? 3 : 2) : 0);
			p.putInt(320, samples | extra << 8 | emitterPaths << 16 | (secondaryEmitters ? 1 << 21 : 0)).putInt(324, bounces).putInt(328, sequence).putInt(332, reset ? 1 : 0);
			p.putFloat(336, c.width()).putFloat(340, c.height());
			p.putFloat(352, Live.f("mcopt.shade.ptgi.strength", 1, 0, 4)).putFloat(356, view).putFloat(360, frameFilter).putFloat(364, lights ? (Live.b("mcopt.shade.ptgi.orientedLights", true) ? 3 : 2) : 0);
			MethodHandle resolve = opaque ? Native.RESOLVE_OPAQUE : Native.RESOLVE;
			int result = (int) resolve.invokeExact(state, ShadeChunkGi.handle(), c.enc(), c.scene(), c.depth(), MemoryUtil.memAddress(p));
			if (opaque) {
				if (result < 0) return; // pass belongs to another target: late resolve still owns this frame
				MetalBridge.restorePass(c.encoder());
				resolvedThisFrame = true; // no second resolve when more world passes open; active still reports this frame
			}
			ShadeEntityGeometry.end();
			if (result == 0) throw new IllegalStateException("GI resolve failed");
			if (!history || options != lastOptions || previousSide != side || result != lastResolveMethod || frameTraceSize != lastTraceSize) {
				lastResolveMethod = result;
				lastTraceSize = frameTraceSize;
				status = side + " blocks, " + bounces + " bounce(s), " + (extra == 0 ? Integer.toString(samples) : Float.toString(quarters / 4f)) + " spp at " + (100 * frameScale.numerator / frameScale.denominator) + "%, "
					+ (result == 2 ? "MetalFX denoised" : result == 3 ? "Metal compute denoised" : "raw")
					+ " (" + (frameTraceSize >>> 32) + "×" + (int) frameTraceSize + " trace grid)";
				System.out.println("[mcopt] PTGI: " + status + (opaque ? " (opaque resolve)" : " (late resolve)"));
			}
			sequence++;
			previous.set(frame.viewProj);
			prevX = frame.cameraX; prevY = frame.cameraY; prevZ = frame.cameraZ;
			previousSide = side;
			previousConductor = conductor;
			previousMirrorPoints=mirrorPoints;
			previousDiffuseReuse = reuse;
			previousEmitterPaths = emitterPaths;
			previousSecondaryEmitters = secondaryEmitters;
			lastFrame = now; lastOptions = options; history = true;
		} catch (Throwable e) { ShadePathGi.fail(e); }
	}
}
