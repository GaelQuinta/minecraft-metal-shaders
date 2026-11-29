// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal;

import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.pipeline.TextureTarget;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.frontend.FrontendCommandEncoder;
import java.io.BufferedWriter;
import java.io.IOException;
import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemoryLayout;
import java.lang.invoke.MethodHandle;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.concurrent.locks.LockSupport;
import java.util.function.Consumer;
import mcopt.metal.shade.Shade;
import mcopt.metal.shade.ShadePathGi;
import mcopt.metal.shade.taa.ShadeFrameGen;
import mcopt.metal.shade.taa.ShadeTaa;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.world.phys.Vec3;
import org.joml.Matrix4f;
import org.joml.Matrix4fc;
import org.joml.Vector4f;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

import static java.lang.foreign.ValueLayout.*;

/**
 * Render-thread owner for MetalFX interpolated presentation. The simulator and frame counter continue to advance on
 * real frames.
 */
public final class FrameGen {
	private static final boolean LOG = Boolean.getBoolean("mcopt.metal.framegen.log");
	private static @Nullable FrameGen instance;
	private static boolean unavailable;
	private final MetalEncoder encoder;
	private final long fg;
	private final Matrix4f view = new Matrix4f(), previousView = new Matrix4f(), projection = new Matrix4f();
	private final Matrix4f inverse = new Matrix4f(), reproject = new Matrix4f();
	private @Nullable Vec3 camera, previousCamera;
	private @Nullable Object world, previousWorld;
	private @Nullable TextureTarget black, white;
	private int width, height, format, shownFrames;
	private boolean cameraSet, captured, paired, guiDrawn, guiBroken, consistentDepth, interpolatedLast, attached;
	private float near, far, fov, aspect, yaw, pitch, lastYaw, lastPitch, lastFov;
	private double frameStart, captureTime, lastCapture, expectedWork;
	private long submitted;
	private int timingCount;
	private final double[] work = new double[32], sorted = new double[32];
	private long logCursor;
	private double lastReport;
	private final LinkedHashMap<Double, Long> polls = new LinkedHashMap<>();
	private @Nullable BufferedWriter csv;
	private boolean logFailed;
	private String status = "";
	private final ShadeFrameGen objectMotion = new ShadeFrameGen();

	private FrameGen(MetalEncoder encoder) {
		this.encoder = encoder;
		try (MemoryStack st = MemoryStack.stackPush()) {
			long err = st.ncalloc(1, 1, 512);
			this.fg = (long)N.NEW.invokeExact(encoder.ctx, err, 512);
			if (fg == 0)
				throw new IllegalStateException(MemoryUtil.memUTF8(err));
		} catch (Throwable t) {
			throw failure(t);
		}
		frameStart = now();
		System.out.println("[mcopt] MetalFX frame interpolation available");
	}

	private static boolean requested() {
		return Shade.ENABLED && ShadePathGi.frameInterpolation();
	}

	private static boolean inGame() {
		Minecraft mc = Minecraft.getInstance();
		return mc != null && mc.level != null && mc.gui.screen() == null && mc.gui.overlay() == null;
	}

	public static String status() {
		if (unavailable) return " · MetalFX interpolation unavailable";
		return instance == null ? "" : instance.status;
	}

	public static boolean unavailable() { return unavailable; }

	public static void levelDrawn(RenderTarget main, Matrix4fc projection, CameraRenderState state,
								  boolean consistentDepth) {
		if (!requested()) {
			unavailable = false;
			return;
		}
		if (unavailable || !inGame())
			return;
		try {
			if (instance == null) {
				var backend = ((FrontendCommandEncoder)RenderSystem.getDevice().createCommandEncoder()).backend();
				if (!(backend instanceof MetalEncoder metal))
					return;
				instance = new FrameGen(metal);
			}
			instance.record(main, projection, state, consistentDepth);
		} catch (RuntimeException | LinkageError e) {
			System.err.println("[mcopt] MetalFX frame interpolation unavailable: " + e.getMessage());
			release();
			unavailable = true;
		}
	}

	private void record(RenderTarget main, Matrix4fc projectionMatrix, CameraRenderState state,
						boolean consistentDepth) {
		cameraSet = false;
		ShadeTaa taa = ShadeFrameGen.swapped();
		RenderTarget output = taa == null ? main : taa.outputTarget();
		MetalTexture depth = (MetalTexture)main.getDepthTexture();
		if (depth == null || output == null || output.width <= 0 || output.height <= 0)
			return;
		ensure(output);
		projection.set(projectionMatrix);
		if (taa != null)
			projection.translateLocal(-taa.jitterNdcX(), -taa.jitterNdcY(), 0);
		view.set(projection).mul(state.viewRotationMatrix);
		camera = state.pos;
		world = Minecraft.getInstance().level;
		yaw = state.yRot;
		pitch = state.xRot;
		Matrix4f p = state.projectionMatrix;
		fov = (float)Math.toDegrees(2 * Math.atan(1 / p.m11()));
		aspect = p.m11() / p.m00();
		double r1 = p.m32() / (1 + p.m22()), r0 = p.m22() == 0 ? 1e6 : p.m32() / p.m22();
		near = (float)Math.min(r0, r1);
		far = (float)Math.max(r0, r1);
		this.consistentDepth = consistentDepth;
		encoder.flushClear(depth);
		view.invert(inverse);
		if (previousCamera != null && previousWorld == world) {
			Vec3 d = camera.subtract(previousCamera);
			reproject.set(previousView).translate((float)d.x, (float)d.y, (float)d.z).mul(inverse);
		} else
			reproject.identity();
		try (MemoryStack st = MemoryStack.stackPush()) {
			long m = st.nmalloc(16, 64);
			reproject.getToAddress(m);
			int w = taa == null ? main.width : taa.width(0), h = taa == null ? main.height : taa.height(0);
			long guides = 0, rasterDepth = 0, objects = 0;
			guides = mcopt.metal.shade.ShadePixelGi.motionMaterial();
			int movers = guides != 0 ? objectMotion.collect(taa, camera, view) : 0;
			if (movers > 0 && previousCamera != null && previousWorld == world) {
				rasterDepth = mcopt.metal.shade.ShadePixelGi.motionDepth();
				objects = st.ncalloc(16, 144 + 48*32, 1);
				inverse.getToAddress(objects);
				previousView.getToAddress(objects + 64);
				objectMotion.write(taa, objects + 128, Math.min(32, movers));
			}

			N.MOTION.invokeExact(encoder.enc, fg, depth.handle, m, w, h, guides, rasterDepth, objects);
		} catch (Throwable t) {
			throw failure(t);
		}
		cameraSet = true;
	}

	private void ensure(RenderTarget target) {
		int fmt = MetalConst.pixelFormat(target.getColorTexture().getFormat());
		if (width == target.width && height == target.height && fmt == format)
			return;
		clearHistory();
		try (MemoryStack st = MemoryStack.stackPush()) {
			long err = st.ncalloc(1, 1, 512);
			if ((int)N.RESIZE.invokeExact(encoder.ctx, fg, target.width, target.height, fmt, err, 512) == 0)
				throw new IllegalStateException(MemoryUtil.memUTF8(err));
		} catch (Throwable t) {
			throw failure(t);
		}
		releaseGui();
		black = new TextureTarget("MetalFX GUI over black", target.width, target.height,
								  target.getColorTexture().getFormat(), target.getDepthTexture().getFormat());
		white = new TextureTarget("MetalFX GUI over white", target.width, target.height,
								  target.getColorTexture().getFormat(), target.getDepthTexture().getFormat());
		width = target.width;
		height = target.height;
		format = fmt;
		System.out.printf(Locale.ROOT, "[mcopt] MetalFX frame interpolation at %d×%d%n", width, height);
	}

	public static void beforeGui(RenderTarget target, boolean renderedLevel) {
		FrameGen g = instance;
		if (g == null)
			return;
		g.captured = g.paired = g.guiDrawn = g.guiBroken = false;
		if (!g.cameraSet || !renderedLevel || !requested() || !inGame() || g.width != target.width ||
			g.height != target.height) {
			g.clearHistory();
			return;
		}
		g.cameraSet = false;
		g.capture(target);
	}

	private void capture(RenderTarget target) {
		MetalTexture color = (MetalTexture)target.getColorTexture(), depth = (MetalTexture)target.getDepthTexture();
		encoder.flushClear(color);
		long hand = !consistentDepth && depth != null && !depth.hasPendingClear() ? depth.handle : 0;
		try {
			N.CAPTURE.invokeExact(encoder.enc, fg, color.handle, hand);
		} catch (Throwable t) {
			throw failure(t);
		}
		captureTime = now();
		double turn = Math.abs(Math.IEEEremainder(yaw - lastYaw, 360)) + Math.abs(pitch - lastPitch);
		paired = previousCamera != null && previousWorld == world && camera.distanceToSqr(previousCamera) <= 64 &&
				 turn <= 55 && Math.abs(fov - lastFov) <= 8 && captureTime - lastCapture <= 0.25;
		captured = true;
		previousView.set(view);
		previousWorld = world;
		previousCamera = camera;
		lastYaw = yaw;
		lastPitch = pitch;
		lastFov = fov;
	}

	/** Replaying over black and white recovers the HUD's per-channel blend over any interpolated background. */
	public static void guiDrawn(int start, Consumer<RenderTarget> draw) {
		FrameGen g = instance;
		if (g == null || !g.paired || !g.captured || g.guiBroken)
			return;
		if (start != 0) {
			g.guiBroken = true;
			return;
		}
		var enc = RenderSystem.getDevice().createCommandEncoder();
		enc.clearColorAndDepthTextures(g.black.getColorTexture(), new Vector4f(0), g.black.getDepthTexture(), 0.0);
		draw.accept(g.black);
		enc.clearColorAndDepthTextures(g.white.getColorTexture(), new Vector4f(1), g.white.getDepthTexture(), 0.0);
		draw.accept(g.white);
		g.guiDrawn = true;
	}

	static @Nullable FrameGen forPresent(MetalEncoder encoder) {
		FrameGen g = instance;
		if (g == null)
			return null;
		if (!requested() || g.encoder != encoder) {
			release();
			return null;
		}
		if (!g.captured || !g.paired || g.guiBroken || !inGame()) {
			g.interpolatedLast = false;
			g.finishFrame();
			return null;
		}
		return g;
	}

	boolean frame(GpuTextureView view, long layer) {
		try {
			if (!attached || (shownFrames++ & 127) == 0)
				N.LAYER.invokeExact(fg, layer);
			attached = true;
			float dt = (float)Math.max(0.001, captureTime - lastCapture);
			MetalTexture src = MetalTexture.of(view);
			encoder.flushClear(src);
			long real = ((MetalTexture.View)view).handle;
			long blackTexture = guiDrawn ? MetalBridge.textureHandle(black.getColorTexture()) : 0L;
			long whiteTexture = guiDrawn ? MetalBridge.textureHandle(white.getColorTexture()) : 0L;
			submitted = (long)N.PAIR.invokeExact(encoder.enc, fg, real, blackTexture, whiteTexture, dt, near, far, fov,
												 aspect, interpolatedLast ? 0 : 1, frameStart);
			interpolatedLast = submitted > 0;
			if (LOG && submitted > 0) {
				polls.put(frameStart, Latency.lastPollNs);
				if (polls.size() > 512)
					polls.pollFirstEntry();
			}
			return submitted > 0;
		} catch (Throwable t) {
			throw failure(t);
		}
	}

	static void afterPresentation() {
		FrameGen g = instance;
		if (g == null)
			return;
		try (MemoryStack st = MemoryStack.stackPush()) {
			if (g.submitted > 0) {
				long out = st.ncalloc(8, 4, 8);
				if ((int)N.SCHEDULE.invokeExact(g.fg, g.submitted, out) != 0) {
					double first = MemoryUtil.memGetDouble(out), period = MemoryUtil.memGetDouble(out + 8);
					double work = MemoryUtil.memGetDouble(out + 16);
					if (work > 0 && work < 0.25) {
						g.work[g.timingCount++ % g.work.length] = work;
						int count = Math.min(g.work.length, g.timingCount);
						System.arraycopy(g.work, 0, g.sorted, 0, count);
						Arrays.sort(g.sorted, 0, count);
						g.expectedWork = g.sorted[(int)(0.9 * (count - 1))];
					}
					double wake = first + 1.5 * period - g.expectedWork;
					double remaining;
					while ((remaining = wake - now()) > 0.0004 && remaining < 0.1)
						LockSupport.parkNanos((long)(remaining * 0.7e9));
				}
				g.report(st);
			}
			g.finishFrame();
		} catch (Throwable t) {
			throw failure(t);
		}
	}

	private void finishFrame() {
		if (captured)
			lastCapture = captureTime;
		captured = paired = false;
		submitted = 0;
		frameStart = now();
	}

	private void report(MemoryStack st) throws Throwable {
		double now = now();
		if (now - lastReport < 1)
			return;
		long out = st.nmalloc(8, 32);
		N.COUNTS.invokeExact(fg, out);
		double span = lastReport == 0 ? 0 : now - lastReport;
		lastReport = now;
		if (span > 0)
			status = String.format(Locale.ROOT, " · MetalFX %.0f rendered/s, %.0f real + %.0f generated displayed/s",
								   MemoryUtil.memGetLong(out) / span, MemoryUtil.memGetLong(out + 8) / span,
								   MemoryUtil.memGetLong(out + 16) / span);
		if (!LOG || logFailed)
			return;
		try {
			if (csv == null) {
				Path file = Minecraft.getInstance().gameDirectory.toPath().resolve("framegen/presents.csv");
				Files.createDirectories(file.getParent());
				boolean header = !Files.exists(file) || Files.size(file) == 0;
				csv = Files.newBufferedWriter(file, StandardOpenOption.CREATE, StandardOpenOption.APPEND);
				if (header)
					csv.write("kind,target,presented,handler,start,done,pollJavaNs\n");
			}
			drainLog(st);
			csv.flush();
		} catch (IOException e) {
			logFailed = true;
			System.err.println("[mcopt] Frame interpolation log: " + e.getMessage());
		}
	}

	private void drainLog(MemoryStack st) throws Throwable {
		long pos = st.nmalloc(8, 8), records = st.nmalloc(8, 128 * 48);
		MemoryUtil.memPutLong(pos, logCursor);
		int count;
		do {
			count = (int)N.LOG.invokeExact(fg, pos, records, 128);
			for (int i = 0; i < count; i++) {
				long r = records + i * 48L;
				double start = MemoryUtil.memGetDouble(r + 32);
				csv.write(String.format(Locale.ROOT, "%d,%.6f,%.6f,%.6f,%.6f,%.6f,%d%n",
										(int)MemoryUtil.memGetDouble(r), MemoryUtil.memGetDouble(r + 8),
										MemoryUtil.memGetDouble(r + 16), MemoryUtil.memGetDouble(r + 24), start,
										MemoryUtil.memGetDouble(r + 40), polls.getOrDefault(start, 0L)));
			}
		} while (count == 128);
		logCursor = MemoryUtil.memGetLong(pos);
	}

	static void endUnpaired() {
		if (instance != null)
			instance.finishFrame();
		suspend();
	}

	static void suspend() {
		if (instance == null || !instance.attached)
			return;
		try {
			N.LAYER.invokeExact(instance.fg, 0L);
		} catch (Throwable t) {
			throw failure(t);
		}
		instance.attached = false;
		instance.interpolatedLast = false;
		instance.status = "";
	}

	static void invalidate() {
		suspend();
		if (instance != null)
			instance.clearHistory();
	}

	private void clearHistory() {
		objectMotion.reset();
		cameraSet = captured = paired = interpolatedLast = false;
		previousCamera = null;
		previousWorld = null;
		lastCapture = 0;
	}

	private void releaseGui() {
		if (black != null)
			black.destroyBuffers();
		if (white != null)
			white.destroyBuffers();
		black = white = null;
	}

	static void release() {
		unavailable = false;
		FrameGen g = instance;
		if (g == null)
			return;
		suspend();
		instance = null;
		g.releaseGui();
		try (MemoryStack st = MemoryStack.stackPush()) {
			if (g.csv != null) {
				try {
					g.drainLog(st);
					g.csv.close();
				} catch (IOException ignored) {
				}
			}
			N.FREE.invokeExact(g.fg);
		} catch (Throwable t) {
			throw failure(t);
		}
	}

	private static double now() {
		try {
			return (double)N.NOW.invokeExact();
		} catch (Throwable t) {
			throw failure(t);
		}
	}

	private static RuntimeException failure(Throwable t) {
		if (t instanceof RuntimeException r)
			return r;
		if (t instanceof Error e)
			throw e;
		return new IllegalStateException(t);
	}

	private static final class N {
		static final MethodHandle NEW = fn("mcf_new", JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT);
		static final MethodHandle FREE = fn("mcf_free", null, JAVA_LONG);
		static final MethodHandle RESIZE =
			fn("mcf_resize", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_LONG, JAVA_INT);
		static final MethodHandle MOTION =
			fn("mcf_motion_objects", null, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG);
		static final MethodHandle CAPTURE = fn("mcf_capture", null, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG);
		static final MethodHandle PAIR =
			fn("mcf_pair", JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_FLOAT, JAVA_FLOAT,
			   JAVA_FLOAT, JAVA_FLOAT, JAVA_FLOAT, JAVA_INT, JAVA_DOUBLE);
		static final MethodHandle LAYER = fn("mcf_layer", null, JAVA_LONG, JAVA_LONG);
		static final MethodHandle SCHEDULE = fn("mcf_schedule", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG);
		static final MethodHandle NOW = fn("mcf_now", JAVA_DOUBLE);
		static final MethodHandle COUNTS = fn("mcf_counts", null, JAVA_LONG, JAVA_LONG);
		static final MethodHandle LOG = fn("mcf_log_read", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT);
		private static MethodHandle fn(String name, @Nullable MemoryLayout ret, MemoryLayout... args) {
			var d = ret == null ? FunctionDescriptor.ofVoid(args) : FunctionDescriptor.of(ret, args);
			return Linker.nativeLinker().downcallHandle(Native.lookup().find(name).orElseThrow(), d);
		}
	}
}
