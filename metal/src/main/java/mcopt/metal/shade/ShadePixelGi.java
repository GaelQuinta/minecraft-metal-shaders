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
	private static boolean active, resolvedThisFrame, history, mirrors, roughMetals, materials;
	/** mc_gipixel_resolve's answer for a frame drawn without path tracing while a pipeline builds (GI_RESOLVE_WAITING). */
	private static final int RESOLVE_WAITING = 4;
	private static int movingLightMode;
	private static boolean handVolume;
	private static int sequence, lastOptions, previousSide, lastResolveMethod;
	private static long frameTraceSize, lastTraceSize;
	private static double prevX, prevY, prevZ;
	private static int previousOriginX, previousOriginY, previousOriginZ;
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
			PREPARED = function("mc_gipixel_prepared", JAVA_INT, JAVA_LONG),
			END_PREPARE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_end_prepare").orElseThrow(), FunctionDescriptor.ofVoid(JAVA_LONG)),
			MIRRORS = function("mc_gipixel_mirrors", JAVA_INT, JAVA_LONG),
			TRANSLUCENT_VOLUME = function("mc_gipixel_translucent_ready", JAVA_INT, JAVA_LONG),
			HAND_VOLUME = function("mc_gipixel_hand_volume", JAVA_INT, JAVA_LONG),
			HAND_REACH = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_hand_reach").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_FLOAT)),
			LEAF_TRANSMIT = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_leaf_transmit").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_FLOAT)),
			PANE_LIGHT = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_pane_light").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			YOUNG_CLAMP = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_young_clamp").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_FLOAT)),
			YOUNG_TILES = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_young_tiles").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			FIXED = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_fixed").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			YOUNG_PRIOR = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_young_prior").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_FLOAT, JAVA_INT)),
			YOUNG_PATHS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_young_paths").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			LAMP_EDIT_REACH = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_lamp_edit_reach").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			YOUNG_BUDGET = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_young_budget").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_FLOAT)),
			LIGHT_CACHE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_light_cache").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT, JAVA_INT)),
			BOUNCE_SCALE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_bounce_scale").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			PLANT_GROUND = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_plant_ground").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			BEGIN = function("mc_gipixel_begin_scaled", JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT),
			TARGET = function("mc_gipixel_target", JAVA_LONG, JAVA_LONG, JAVA_INT),
			RESOLVE = function("mc_gipixel_resolve", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG),
			RESOLVE_OPAQUE = function("mc_gipixel_resolve_opaque", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG),
			FLICKER = function("mc_gipixel_flicker", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT),
			REFLECTIONS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_reflections").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			REFLECTION_ACTORS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_reflection_actors").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			REFERENCE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_reference").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			REFERENCE_STATUS = function("mc_gipixel_reference_status", JAVA_INT, JAVA_LONG, JAVA_LONG),
			SHAFTS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_shafts").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT, JAVA_FLOAT)),
			VL_SOURCE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_vl_source").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_LONG)),
			FAR_RANGE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_far_range").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			EDGE_FADE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_edge_fade").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_FLOAT)),
			ROUGH_REFLECTIONS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_rough_reflections").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			MATERIALS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_materials").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			GLASS_REFLECTIONS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_glass_reflections").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			REFRACTION = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_refraction").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			CAUSTICS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_caustics").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			GLASS_SKY = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_glass_sky").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_LONG)),
			GLASS_STRENGTH = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_glass_strength").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			GLASS_SCALE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_glass_scale").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			MIRROR_HISTORY = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_mirror_history").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			LOOK_EMITTERS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_look_emitters").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			METALFX_ENERGY = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_metalfx_energy").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			ENTITY_SHADE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_entity_shade").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			PLAYER_FEET = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_player_feet").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			CLOUD_SUN = function("mc_gipixel_cloud_sun", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT),
			GLASS_IDS = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_glass_ids").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			GLASS_BLEND = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_glass_blend").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT)),
			FLICKER_CONFIGURE = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gipixel_flicker_configure").orElseThrow(),
				FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT, JAVA_FLOAT)),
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
		return (formats.length == 4 || formats.length == 5 && formats[4] == ShadeRender.R8)
			&& formats[1] == MATERIAL_FORMAT && formats[2] == RASTER_DEPTH_FORMAT && formats[3] == MATERIAL_FORMAT;
	}

	private enum TraceScale {
		QUARTER(1, 4), THIRD(1, 3), THREE_EIGHTHS(3, 8), TWO_FIFTHS(2, 5), FIVE_TWELFTHS(5, 12), HALF(1, 2), FULL(1, 1);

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
			case "38" -> TraceScale.THREE_EIGHTHS; // 37.5%
			case "40" -> TraceScale.TWO_FIFTHS;
			case "42" -> TraceScale.FIVE_TWELFTHS; // 41.7%
			case "100" -> TraceScale.FULL;
			case "auto" -> TraceScale.automatic(width, height);
			default -> TraceScale.HALF;
		};
	}

	// Frame-local selection also controls which reconstruction resources are allocated.
	private static int frameFilter;
	private static TraceScale frameScale;

	static boolean active() { return active; }
	static long nativeState() { return state; }
	static boolean needsResolve() { return active && !resolvedThisFrame; }
	static int[] formats(int scene) { return new int[] {scene, MATERIAL_FORMAT, RASTER_DEPTH_FORMAT, MATERIAL_FORMAT}; }
	static long[] targets(long scene) { return new long[] {scene, guides[0], guides[1], guides[2]}; }
	static String status() { return status; }
	static void resetHistory() { history = active = false; }

	static void close() {
		flickerOn = false; // the meter goes with the native state
		reference = false; // and so does the reference image
		referenceFrames = -1;
		ShadeEntityGeometry.close();
		ShadePlayerGeometry.close();
		ShadeGiTimings.close();
		GiWarmUp.saveArchive(); // (only with its test switch on, and only if something was added: a few seconds later)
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
	static String shaderSource() {
		StringBuilder source = new StringBuilder(ShadeMsl.GI_DEFINE);
		ShadeMsl.resource("ptgi_pipeline.txt").lines().filter(name -> !name.isBlank()).forEach(name ->
			source.append("#line 1 \"").append(name).append("\"\n").append(ShadeMsl.resource(name)).append('\n'));
		return source.toString();
	}

	/** The native tracer (0 before it is built): GiWarmUp's record of what it drew with. */
	static long tracer() {
		return state;
	}

	/**
	 * Whether the tracer can trace as soon as the terrain's stage is the GI variant: built, or its preparation finished (built
	 * or failed, which the first traced frame then reports), or built in that frame without the parallel compile.
	 */
	public static boolean tracerReady() {
		if (state != 0 || !ShadeCompile.PARALLEL) return true;
		if (preparation == 0) return false;
		try {
			return (int) Native.PREPARED.invokeExact(preparation) != 0;
		} catch (Throwable t) {
			return true; // (as before: the first traced frame takes what there is)
		}
	}

	static void prepare(long ctx) throws Throwable {
		if (state != 0 || preparation != 0 || !ShadeCompile.PARALLEL) return;
		try { GiWarmUp.configure(); } catch (Throwable e) { /* (the preparation's QoS as before) */ }
		ByteBuffer source = MemoryUtil.memUTF8(shaderSource());
		try {
			preparation = (long) Native.PREPARE.invokeExact(ctx, MemoryUtil.memAddress(source));
			if (preparation == 0) throw new IllegalStateException("Could not start the GI shader compiler");
			status = "compiling ray pipelines";
		} finally { MemoryUtil.memFree(source); }
		GiWarmUp.started(ctx); // (behind the preparation: the pipelines the settings can ask for next, at QoS utility)
	}

	static void begin(long enc, int allocWidth, int allocHeight, int width, int height, boolean dynamic) {
		active = false;
		resolvedThisFrame = false;
		if (!ShadePathGi.ready()) {
			if (ShadePathGi.running() && GiWarmUp.recording()) GiWarmUp.notTraced(ShadePathGi.notReadyWhy());
			ShadeEntityGeometry.close();
			history = false;
			return;
		}
		long cpu = ShadeGiTimings.cpuMark();
		try {
			beginTraced(enc, allocWidth, allocHeight, width, height, dynamic);
		} finally {
			ShadeGiTimings.cpuAdd(cpu);
		}
	}

	/** Auto's trace scale for a raster, in percent (ShadeGiQuality: where the frame budget starts when no scale is set). */
	static int autoPercent(int width, int height) {
		TraceScale t = TraceScale.automatic(width, height);
		return 100 * t.numerator / t.denominator;
	}

	private static void beginTraced(long enc, int allocWidth, int allocHeight, int width, int height, boolean dynamic) {
		// Quality levels and the frame budget (a test switch, off by default: one property read): they set the knobs read below.
		ShadeGiQuality.frame(autoPercent(allocWidth, allocHeight));
		try (MemoryStack stack = MemoryStack.stackPush()) {
			if (preparation != 0) {
				long err = stack.ncalloc(1, 1, 4096);
				long compiled = (long) Native.TAKE.invokeExact(preparation, err, 4096);
				if (compiled == 0) {
					GiWarmUp.notTraced("the tracer's preparation");
					return;
				}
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
			// Rough labPBR metals (GiTestKey.ROUGH_REFLECTIONS, a preview): control bit 16 makes the terrain shader write their
			// guides, and the native passes run on the same frame's value (mcgirough.h).
			roughMetals = Live.b(GiTestKey.ROUGH_REFLECTIONS, false) && ShadePbr.strength("specular") > 0;
			// The built-in materials (GiTestKey.MATERIALS, a preview) cover a pack's rough metals as well: where a pack gives a
			// block its specular map, its data wins over the built-in surface (ShadeGiSurfaces).
			materials = Live.b(GiTestKey.MATERIALS, false);
			roughMetals |= materials && ShadePbr.strength("specular") > 0;
			// Automatic is the compute filter: the moving-light channel, lamp changes and light detail exist only under it, and
			// in game it was the faster of the two. MetalFX (1) only when chosen by name; without it the native side falls back.
			frameFilter = !Live.b("mcopt.shade.ptgi.denoise", true) ? 0
				: "metalfx".equals(Live.s("mcopt.shade.ptgi.denoiser", "auto")) ? 1 : 2;
			int allocationFlags = (dynamic ? 1 : 0) | (frameFilter == 1 ? 0 : 2);
			// The reference image (GiTestKey.REFERENCE) traces every pixel; the scale is in the options word, so the switch
			// restarts the history both ways.
			referenceOn = ShadeExperimental.PTGI_DEV && Live.b(GiTestKey.REFERENCE, false); // (developer aid: -Dmcopt.shade.ptgi.dev=true)
			frameScale = referenceOn ? TraceScale.FULL : traceScale(allocWidth, allocHeight);
			frameTraceSize = (long) Native.BEGIN.invokeExact(state, enc, allocWidth, allocHeight, width, height,
				frameScale.numerator, frameScale.denominator, allocationFlags);
			if (frameTraceSize == 0) throw new IllegalStateException("Could not allocate GI guides");
			for (int i = 0; i < guides.length; i++) guides[i] = (long) Native.TARGET.invokeExact(state, i);
			ByteBuffer look = ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN);
			look.putFloat(ShadeLook.GI_CONTROL, Live.b("mcopt.shade.ptgi.entityReceivers", true) ? 1f : 0f);
			movingLightMode = ShadePathGi.traceMovingLights() ? mcopt.metal.shade.light.DynLights.giSourceMode() : 0;
			boolean distant = ShadeFarGi.bind(state) != 0;
			// Above bit 4 (bit 4 is rough metals): the traced mirror's least water reflectance in percent, from bit 5
			// (ShadePlayerGeometry.STRENGTH, a look option; water.metal reads it as giControl.y >> 5).
			int strength = Live.b(GiTestKey.REFLECTIONS, false) ? Math.round(Live.f(ShadePlayerGeometry.STRENGTH, 0, 0, 100)) : 0;
			look.putFloat(ShadeLook.GI_CONTROL + 4, (mirrors ? 1 : 0) | (distant ? 2 : 0) | (movingLightMode != 0 ? 4 : 0) | (Live.b(ShadeGiArchitecture.PLANT_KEY, false) ? 8 : 0) | (roughMetals ? 16 : 0) | strength << 5);
			// The far-range preview (GiTestKey.FAR_RANGE): set before the world pass, which picks its terrain guide variant from
			// it; needs the distant terrain. Outside options and reset, like the traced water mirror.
			Native.FAR_RANGE.invokeExact(state, Live.b(GiTestKey.FAR_RANGE, false) && distant ? 1 : 0);
			// The near cube's edge (EDGE_FADE, blocks; 0 off): composition fades to the raster's light over its last blocks,
			// only while no distant terrain is traced beyond it (native code leaves it out otherwise). Read live.
			Native.EDGE_FADE.invokeExact(state, Live.f(EDGE_FADE, 0f, 0f, 16f));
			// 2: the trace also owns the Nether's ambient (GiDimensions, a test switch), which the raster then leaves out.
			look.putFloat(ShadeLook.GI_CONTROL + 8, GiDimensions.ownsAmbient() ? 2f : 1f);
			look.putFloat(ShadeLook.GI_CONTROL + 12, Live.b("mcopt.shade.ptgi.blockLights", true) ? 1f : 0f);
			ShadeEntityGeometry.begin(state);
			ShadeGiTimings.frame();
			active = true;
		} catch (Throwable e) { ShadePathGi.fail(e); }
	}

	/**
	 * Off by default. Measures the frame-to-frame instability of the filtered GI image and of the raw traced radiance on
	 * the GPU (mcgiflicker.h, ptgi_flicker.metal) and logs one line a second. The image is unchanged; when off, nothing
	 * is allocated or dispatched.
	 */
	static final String FLICKER_KEY = "mcopt.shade.ptgi.flickerMeter";
	// Specular highlights from the sun and placed lights on smooth blocks (PTGI_ISOLATION.md, test switches). Off by default.
	static final String HIGHLIGHTS = "mcopt.shade.ptgi.test.highlights";
	// The traced sky's light at the raster's level and tint (PTGI_ISOLATION.md, test switches). Off by default.
	static final String LOOK_SKY = "mcopt.shade.ptgi.test.look.sky";
	// At night the traced light is held under this many times the raster's light it replaces (true: 1.3; PTGI_ISOLATION.md,
	// test switches; giLampTotal in ptgi_compose.metal). Off by default. The floor where his light is nil, per unit albedo,
	// is a level-2 lamp's light times the torch's luminance.
	static final String LAMP_TOTAL = "mcopt.shade.ptgi.test.look.lampTotal";
	private static final float LAMP_TOTAL_DEFAULT = 1.3f, LAMP_TOTAL_FLOOR = .0005f;
	// The bounce reflectance rule (PTGI_ISOLATION.md, test switches; giBounceAlbedo in ptgi_transport_types.metal). Off by default;
	// true is a ceiling of 0.7, a number from 0.3 to 1 the ceiling itself; .width (default 0.2) the knee's width below it.
	static final String BOUNCE_ALBEDO = "mcopt.shade.ptgi.test.look.bounceAlbedo";
	private static final float BOUNCE_ALBEDO_DEFAULT = .7f, BOUNCE_ALBEDO_WIDTH = .2f;
	// The traced sky at night from the raster's source: his night tint on the atmosphere's fill, faded in as the sun sets
	// (PTGI_ISOLATION.md, test switches). Off by default; by day nothing changes.
	static final String NIGHT_SKY = "mcopt.shade.ptgi.test.look.nightSky";
	private static mcopt.metal.shade.light.GiLampReach.Cave lampCave;
	private static boolean lampCaveRead;
	private static final float[] tracedFill = new float[3];
	// The traced sun dimmed by the clouds' shadow as the raster's direct sun is (mcgilook.h). Off by default.
	static final String LOOK_CLOUD_SUN = "mcopt.shade.ptgi.test.look.cloudSun";
	// The near cube's edge: composition fades from traced to raster light over its last blocks (PTGI_ISOLATION.md). Width in blocks.
	static final String EDGE_FADE = "mcopt.shade.ptgi.test.edgeFade";
	// Emitting cubes' visible faces keep the raster's colour (gi_pixel_compose, function constant 61). On by default.
	static final String LOOK_EMITTERS = "mcopt.shade.ptgi.test.look.emitters";
	// MetalFX's denoised light scaled back to the traced light's level, tile by tile (mcgimetalfxenergy.h). On by default;
	// set false for MetalFX's own result (the key keeps its test name so that saved values still apply).
	static final String METALFX_ENERGY = "mcopt.shade.ptgi.test.metalfxEnergy";
	// An entity's shadow from placed lights follows it within a few frames (GI_RAY_ACTOR_SHADE, PTGI_ISOLATION.md): the page's
	// "Fast player shadows" (ShadeGiOptions.FAST_PLAYER_SHADOWS), in no preset. Off by default (it adds noise around a moving
	// player): the history as before, the shadow coming in at the filter's rate. Read live.
	static final String ENTITY_SHADE = "mcopt.shade.ptgi.test.entityShade";
	// In first person the ground under the player's feet, which the game does not draw, is lit as if "Your body" were not
	// over it (GI_RAY_PLAYER_FEET, PTGI_ISOLATION.md). On by default; false for the body's full occlusion there.
	static final String PLAYER_FEET = "mcopt.shade.ptgi.test.playerFeet";
	// The compute filter keeps more light detail (PTGI_ISOLATION.md, test switches). Off by default.
	static final String DETAIL = "mcopt.shade.ptgi.test.detail";
	// The compute filter shares a young history's lone bright paths out over their surface, at this strength (on, 1, by
	// default; false or 0 off; ptgi_denoise.metal giYoung). Read live; a change keeps the lighting history.
	static final String YOUNG_CLAMP = "mcopt.shade.ptgi.test.youngClamp";
	// The young clamp's gather skipped where no 8x8 tile under its window has a bright path to share (mcgifilter.h): the same
	// frames for less of the filter's time. On by default, read live; false gathers everywhere as before.
	static final String YOUNG_TILES = "mcopt.shade.ptgi.test.youngTiles";
	// Trials on the frame's work that does not shrink with the trace grid (PTGI.md, "The part of the frame the grid does not
	// shrink"), read live: .guideWrite (on by default; false turns it off for comparison), the full-size raster guides
	// without shader write while the polished mirrors are off (GI_FIXED_GUIDE_WRITE, mcgipixel.m); .roughCensus (off by
	// default), the rough reflections' filter and composite only on frames with a rough reflector in view (mcgirough.h);
	// .roughFold (off by default), their composite drawn inside the composition's pass (GI_FIXED_ROUGH_FOLD, mcgipixel.m).
	static final String FIXED = "mcopt.shade.ptgi.test.fixed.";
	// Prototypes for a young history (mcgiyoung.h, PTGI_ISOLATION.md, test switches), off by default, read live, no option on
	// the page yet; neither changes the history's layout, so a toggle keeps the lighting history. The world-space prior: true
	// for a weight of 4 frames, or the weight itself (0 to 16); .warm the light volume's warm-up frames (0 to 15, 7).
	static final String YOUNG_PRIOR = "mcopt.shade.ptgi.test.youngPrior";
	// More paths where the history is young: true for both parts, or 1 (more paths on young texels), 2 (settled texels skip
	// every other frame in a held view), 3 (both).
	static final String YOUNG_PATHS = "mcopt.shade.ptgi.test.youngPaths";
	// .budget: the largest percentage of trace texels that take the added young paths in a frame (0, the default: no limit);
	// past it each young 8x8 tile takes them by a ticket that changes every frame (mcgiyoung.h). Read live.
	// A published scene that grows around the one before it (the whole scene after the centre that a jump, a respawn or
	// entering a world publishes first, a larger range) keeps the lighting history instead of restarting it: on by default,
	// read live; false restarts it as before (PTGI_ISOLATION.md, test switches). Not when the larger scene adds a block that
	// gives light (the kept history would hold the light without it for a second); any other change of size restarts it.
	static final String KEEP_ON_GROWTH = "mcopt.shade.ptgi.test.keepOnGrowth";
	// The world-space light cache, stage 1 (mcgicache.h, ptgi_cache.metal, PTGI_ISOLATION.md, test switches): off by default,
	// read live, no option on the page yet. Its table holds the light at block faces across frames; the mirrors' off-screen
	// hits and the rough reflections take their light from it where it is settled. A toggle keeps the lighting history.
	static final String LIGHT_CACHE = "mcopt.shade.ptgi.test.lightCache";
	// Its stage 2 (under the switch above, read live; unset, it follows the switch above: lightCacheBounce): the trace's first-bounce vertices take the cache's light
	// for the rest of their path where it is settled, instead of tracing on (mcgicache.h). A toggle keeps the lighting history.
	static final String LIGHT_CACHE_BOUNCE = LIGHT_CACHE + ".bounce";
	// Bounced light on a coarser lattice than direct light (mcgibounce.h, PTGI_ISOLATION.md, test switches): the share of the
	// trace grid's texels that trace bounce each frame, 100 (off, the default), 50, 25, 11 or 6; read live. A change keeps the
	// lighting history.
	static final String BOUNCE_SCALE = "mcopt.shade.ptgi.test.bounceScale";
	// Plants the trace leaves out (Grass and flowers off) keep their raster light only as far as the traced light of the
	// ground they stand on supports it, read from the light cache (gi_plant_ground, PTGI_ISOLATION.md, test switches): on by
	// default, read live, no option on the page. Only with the light cache; it changes composition alone, so a toggle keeps
	// the lighting history.
	static final String PLANT_GROUND = "mcopt.shade.ptgi.test.plantGround";

	/** The bounce lattice's share in percent (100: off). */
	static int bounceScale() {
		int v = Live.i(BOUNCE_SCALE, 100);
		return v >= 100 || v <= 0 ? 100 : v >= 50 ? 50 : v >= 25 ? 25 : v >= 11 ? 11 : 6;
	}

	/** The bounce part: as set, else with the cache (the GI page's one row and the A/B key turn both on and off together). */
	static boolean lightCacheBounce() {
		return Live.b(LIGHT_CACHE_BOUNCE, Live.b(LIGHT_CACHE, false));
	}
	// The level the cache holds light of (ShadePathGi, its identity): a new level (another world or dimension) empties it.
	static int cacheWorld;
	static float youngPrior() {
		return Live.b(YOUNG_PRIOR, false) ? 4f : Live.f(YOUNG_PRIOR, 0f, 0f, 16f);
	}
	// The page's "Catch-up rays" (ShadeGiOptions.CATCH_UP) stores its choice here: off, or the budget in percent (0: no limit).
	static final String YOUNG_BUDGET = YOUNG_PATHS + ".budget";
	// A placed light that changes restarts the history of receivers more than 12 blocks from it only where they see it (the
	// trace's lamp-edit bound, ptgi_pixel.metal emitterReject): on by default, read live; false restarts every receiver the
	// bound alone reaches, as before (in a dim 96-block view, most of it for any lamp in the scene).
	static final String LAMP_EDIT_REACH = "mcopt.shade.ptgi.test.lampEditReach";

	/**
	 * The young paths' mode. The budget decides (the page's row, and every preset gives one: GiBudget.CATCH_UP): off when it
	 * says off, both parts (3) when it holds a percentage. YOUNG_PATHS only picks a mode when it turns them on (true: 3; 1 or
	 * 2: one part alone), with or without a budget; false or 0 there decides nothing (so a page reset, which writes false,
	 * leaves the preset's budget in charge; to switch them off set the budget to off). Nothing set: off.
	 */
	static int youngPaths() {
		return youngPaths(Live.s(YOUNG_BUDGET, null), Live.f(YOUNG_BUDGET, Float.NaN));
	}

	// The warm-up also predicts levels whose budget has not been applied to the live properties yet.
	static int youngPaths(String budget) {
		float value = Float.NaN;
		try {
			if (budget != null && !budget.isEmpty() && !"off".equalsIgnoreCase(budget)) value = Float.parseFloat(budget);
		} catch (NumberFormatException ignored) {
		}
		return youngPaths(budget, value);
	}

	private static int youngPaths(String budget, float value) {
		if ("off".equalsIgnoreCase(budget)) return 0;
		int mode = Live.b(YOUNG_PATHS, false) ? 3 : Math.max(0, Math.min(3, Live.i(YOUNG_PATHS, 0)));
		if (mode != 0) return mode;
		return Float.isNaN(value) ? 0 : 3;
	}
	// The compute filter answers a lamp placed, removed or switched by its share of each receiver's light
	// (PTGI_ISOLATION.md, test switches). Off by default.
	static final String LIGHT_EDITS = "mcopt.shade.ptgi.test.lightEdits";
	// Traced light on translucent surfaces and particles, through a light volume over the near scene (mcgitranslucent.h,
	// GI_TEST_TRANSLUCENTS, read only natively). Off by default; a preview that changes the image.
	static final String TRANSLUCENTS = "mcopt.shade.ptgi.test.translucents";
	// Light through leaves: a leaf passes part of the light at its far side on, tinted by its colour (GI_TEST_LEAF_LIGHT,
	// read only natively; function constant 67). Off by default; a preview that changes the image.
	static final String LEAF_LIGHT = "mcopt.shade.ptgi.test.leafLight";
	// Traced light on glass panes' faces, each side its own, from the translucent light volume (mcgitranslucent.h,
	// mc_gipixel_pane_light; PTGI_ISOLATION.md, test switches). On by default, read live; false keeps the raster's light.
	static final String PANE_LIGHT = "mcopt.shade.ptgi.test.paneLight";
	private static boolean flickerOn, flickerStill;
	private static boolean glassIdsSent; // (block state ids stay the same for the game: mc_gipixel_glass_ids)
	private static int glassBlendSent = -1; // the materials generation whose glass blend table went across (mc_gipixel_glass_blend)
	private static final Matrix4f meterView = new Matrix4f(), meterProj = new Matrix4f();

	// The world projection carries TAA's sub-pixel jitter in m20 and m21 (ShadeTaa.jitter):
	// a held camera still changes those every frame.
	private static boolean unjitteredEqual(ShadeFrame frame, Matrix4f view, Matrix4f proj) {
		Matrix4f a = frame.proj;
		return frame.view.equals(view) && a.m00() == proj.m00() && a.m01() == proj.m01() && a.m02() == proj.m02() && a.m03() == proj.m03()
			&& a.m10() == proj.m10() && a.m11() == proj.m11() && a.m12() == proj.m12() && a.m13() == proj.m13()
			&& a.m22() == proj.m22() && a.m23() == proj.m23() && a.m30() == proj.m30() && a.m31() == proj.m31()
			&& a.m32() == proj.m32() && a.m33() == proj.m33();
	}
	private static long flickerStart;
	private static int flickerFrames, flickerResets, flickerGrids;

	// Light shafts with traced visibility (GiTestKey.SHAFTS, a preview that changes the image): the mod's own volumetric light
	// (vl.metal, ShadeVl) reads the sun's visibility traced through the near scene in place of its shadow map there, so its
	// medium, colour, phase, range, strength and sliders are the ones that draw (mcgishafts.h). Outside options and reset:
	// toggling it keeps the lighting history, which it does not touch. The volumetric light compiles its march once more for
	// this, from its own source with MCOPT_GI in front of vl.metal, handed over on the first frame the switch is on.
	// mcopt.shade.ptgi.test.shafts.indoor (0 to 1, default 1, live): indoors the author gates the air's sun by the sky light
	// around the camera, because a shadow map cannot say which air a window lights; with traced visibility his haze and mist
	// scatter the sun inside the traced volume where it reaches, up to the level of his open air (vlTracedIndoor). 0 keeps
	// his gate exactly.
	private static boolean shaftsSourceSent;
	private static long shaftsIndoorFrame;
	private static void shafts(ShadeFrame frame, boolean daylight) throws Throwable {
		boolean on = Live.b(GiTestKey.SHAFTS, false) && daylight && mcopt.metal.shade.vl.VlConfig.ENABLED;
		if (on && !shaftsSourceSent) {
			shaftsSourceSent = true;
			ByteBuffer source = MemoryUtil.memUTF8(ShadeMsl.prelude() + "\n" + ShadeMsl.GI_DEFINE + ShadeMsl.resource("vl.metal"));
			try {
				Native.VL_SOURCE.invokeExact(state, MemoryUtil.memAddress(source));
			} finally {
				MemoryUtil.memFree(source);
			}
		}
		float indoor = Live.f("mcopt.shade.ptgi.test.shafts.indoor", 1f, 0f, 1f);
		Native.SHAFTS.invokeExact(state, on ? 1 : 0, indoor);
		if (on && indoor > 0) shaftsIndoorFrame = System.nanoTime();
	}
	/** Whether the light shafts with traced visibility are asked for (the volumetric light then keeps its march: ShadeVl). */
	public static boolean tracedShafts() {
		return Live.b(GiTestKey.SHAFTS, false);
	}

	/**
	 * ShadeVl: the volumetric light keeps running its air march where the camera's sky light would switch it off, while the
	 * light-shaft preview opens the air's sun indoors (it ran in the last quarter second).
	 */
	public static boolean shaftsIndoor() {
		return shaftsIndoorFrame != 0 && System.nanoTime() - shaftsIndoorFrame < 250_000_000L;
	}

	private static boolean perTexelSteadyLimit() {
		float alternate = Live.f("mcopt.shade.ptgi.perTexelSteadyLimit.alternate", 0);
		if (alternate >= .001f) return (System.nanoTime() / (long) (alternate * 1e9) & 1) != 0;
		return Live.b("mcopt.shade.ptgi.perTexelSteadyLimit", true);
	}

	private static boolean averagedSteadyLimit() {
		float alternate = Live.f("mcopt.shade.ptgi.averagedSteadyLimit.alternate", 0);
		if (alternate >= .001f) return (System.nanoTime() / (long) (alternate * 1e9) & 1) != 0;
		return Live.b("mcopt.shade.ptgi.averagedSteadyLimit", true);
	}

	private static void flicker(MemoryStack stack, long now, boolean reset, boolean grid, boolean still) throws Throwable {
		if (flickerStart == 0) {
			// Start an interval: discard what the meter summed before it.
			flickerStart = now;
			flickerFrames = flickerResets = flickerGrids = 0;
			flickerStill = true;
			int discarded = (int) Native.FLICKER.invokeExact(state, stack.nmalloc(8, 33 * 8), 33); // unused: invokeExact needs the int result
			return;
		}
		flickerFrames++;
		if (reset) flickerResets++;
		if (grid) flickerGrids++;
		flickerStill &= still;
		if (now - flickerStart < 1_000_000_000L) return;
		long out = stack.nmalloc(8, 33 * 8);
		if ((int) Native.FLICKER.invokeExact(state, out, 33) != 33) return;
		String tries = (Live.b(GiTestKey.LIGHT_MEMORY, false) ? 1 : 0) + (Live.b(GiTestKey.BOUNCE_REUSE, false) ? 8 : 0) + (Live.b(GiTestKey.FILTER, false) ? 32 : 0)
			+ (Live.b(GiTestKey.SECOND_PAIR, false) ? 128 : 0)
			+ (Live.b(GiTestKey.MANY_LIGHTS, false) ? 2 : 0) + (Live.b(GiTestKey.SURFACE_PATHS, false) ? 16384 : 0)
			+ (Live.b(GiTestKey.BOUNCE_SAMPLE_REUSE, false) ? 1024 : 0) + "";
		System.out.println(String.format(java.util.Locale.ROOT, "[mcopt] PTGI flicker: tries=%s steady=%s%s frames=%d measured=%.0f still=%d resets=%d grids=%d | filtered %s | raw %s",
			tries, perTexelSteadyLimit() ? "texel" : "global", averagedSteadyLimit() ? "" : ",frame", flickerFrames, MemoryUtil.memGetDouble(out + 32 * 8), flickerStill ? 1 : 0, flickerResets, flickerGrids,
			flickerImage(out, false), flickerImage(out + 16 * 8, true)));
		flickerStart = now;
		flickerFrames = flickerResets = flickerGrids = 0;
		flickerStill = true;
	}

	// GI_FLICKER_* order in mcgiflicker.h: valid, energy, compared, up 25/50/100, down 25/50/100,
	// up and down jump energy, largest jump, outliers over 8x and 32x and their energy.
	private static String flickerImage(long v, boolean raw) {
		double[] d = new double[16];
		for (int i = 0; i < 16; i++) d[i] = MemoryUtil.memGetDouble(v + 8L * i);
		double valid = Math.max(d[0], 1), energy = Math.max(d[1], 1e-30), compared = Math.max(d[2], 1);
		String line = String.format(java.util.Locale.ROOT,
			"mean=%.5g texels=%.0f compared=%.0f up25=%.4g up50=%.4g up100=%.4g down25=%.4g down50=%.4g down100=%.4g upE=%.4g downE=%.4g max=%.3g",
			d[1] / valid, d[0], d[2], d[3] / compared, d[4] / compared, d[5] / compared, d[6] / compared, d[7] / compared, d[8] / compared,
			d[9] / energy, d[10] / energy, d[11]);
		return raw ? line + String.format(java.util.Locale.ROOT, " out8=%.4g out32=%.4g out8E=%.4g out32E=%.4g",
			d[12] / valid, d[13] / valid, d[14] / energy, d[15] / energy) : line;
	}

	/**
	 * Off by default. While the camera, the scene and the settings hold still, the raw traced radiance of every frame is
	 * summed and its mean shown in place of the filtered image (mcgireference.h, ptgi_reference.metal), at full ray
	 * resolution: a converged image for screenshots and a ground truth for the other features. Any motion, edit or change
	 * restarts it; the sun and sky are held meanwhile.
	 */
	private static boolean reference, referenceOn;
	private static int referenceFrames = -1, referenceReason;
	private static long referencePaths;
	private static final String[] REFERENCE_REASONS = {"", "started", "history", "camera", "size", "settings", "scene", "sky", "entities"};

	/** Paths per texel in the reference image of the last frame, or -1 while it is off or nothing is traced. */
	public static long referencePaths() { return active && referenceFrames >= 0 ? referencePaths : -1; }

	/** F3's and the HUD's reference line ("reference 412 paths (412 frames), since camera"), or "" while it is off. */
	static String referenceText() {
		if (!active || referenceFrames < 0) return "";
		String why = referenceReason > 0 && referenceReason < REFERENCE_REASONS.length ? REFERENCE_REASONS[referenceReason] : "?";
		return ShadeLang.t("referencia ", "reference ") + referencePaths + ShadeLang.t(" rayos (", " paths (") + referenceFrames
			+ ShadeLang.t(" cuadros), desde ", " frames), since ") + why;
	}

	private static float previousConductor;
	private static boolean previousMirrorPoints, previousDiffuseReuse;
	private static int previousEmitterPaths;
	private static boolean previousSecondaryEmitters;

	static void resolve(ShadePost.Context c, boolean opaque) {
		if (!active || c.depth() == 0) { history = false; return; }
		long cpu = ShadeGiTimings.cpuMark();
		try {
			resolveTraced(c, opaque);
		} finally {
			ShadeGiTimings.cpuAdd(cpu);
		}
	}

	private static void resolveTraced(ShadePost.Context c, boolean opaque) {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			ShadeFrame frame = c.frame();
			long now = System.nanoTime();
			boolean lights = Live.b("mcopt.shade.ptgi.blockLights", true);
			boolean entityReceivers = Live.b("mcopt.shade.ptgi.entityReceivers", true);
			int quarters = Math.round(4 * Live.f("mcopt.shade.ptgi.pixelSamples", 1, 1, 8));
			int samples = quarters >> 2, extra = quarters & 3;
			int bounces = Math.clamp(Live.i("mcopt.shade.ptgi.bounces", 2), 1, 8), view = debug();
			// The reference image may trace deeper paths than play (0, the default: the paths in play, whose mean it shows).
			int referenceBounces = referenceOn ? Live.i(GiTestKey.REFERENCE_BOUNCES, 0) : 0;
			if (referenceBounces > 0) bounces = Math.clamp(referenceBounces, 1, 8);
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
			// The first moving light to appear, and the last to go, reset the history. Entity lights (GiEntityLights, a test switch)
			// come and go often, as brief events too, and the tracer and filter follow each on its own: with them, no reset.
			boolean movingReset = movingLightMode != 0 && !Live.b(mcopt.metal.shade.light.GiEntityLights.KEY, false);
			int options = samples | extra << 25 | bounces << 4 | view << 8 | frameScale.ordinal() << 12 | (lights ? 1 << 16 : 0) | (frameFilter != 0 ? 1 << 17 : 0) | (entityReceivers ? 1 << 18 : 0)
				| (sharedSun ? 1 << 30 : 0) | (windowSun ? 1 << 29 : 0) | (portals ? 1 << 23 : 0) | (movingReset ? 1 << 19 : 0)
				| (frame.fogType == ShadeFrame.FOG_WATER ? 1 << 22 : 0) | (directionalSky ? 1 << 24 : 0) | (Live.b(ShadeEntityGeometry.KEY, false) ? 1 << 28 : 0) | (Live.b(ShadePlayerGeometry.IN_LIGHT, false) ? 1 << 31 : 0);
			double dx = frame.cameraX - prevX, dy = frame.cameraY - prevY, dz = frame.cameraZ - prevZ;
			int side = ShadeChunkGi.size(), originX = ShadeChunkGi.originX(), originY = ShadeChunkGi.originY(), originZ = ShadeChunkGi.originZ();
			boolean grew = side > previousSide && previousSide > 0 && originX <= previousOriginX && originY <= previousOriginY && originZ <= previousOriginZ
				&& originX + side >= previousOriginX + previousSide && originY + side >= previousOriginY + previousSide
				&& originZ + side >= previousOriginZ + previousSide && !ShadeChunkGi.addedLight() && Live.b(KEEP_ON_GROWTH, true);
			boolean reset = !history || now - lastFrame > 500_000_000L || dx*dx + dy*dy + dz*dz > 16 || options != lastOptions
				|| (side != previousSide && !grew) || conductor != previousConductor || mirrorPoints != previousMirrorPoints || emitterPaths != previousEmitterPaths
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
			// Test switch mcopt.shade.ptgi.test.look.sky (off by default): the traced sky's light is the raster's sky light, the
			// atmosphere's ambientSky times the art layer's ambient tint (ShadeLook.AMBIENT_ART: the hour's keyframe, the player's sky
			// light, Look2's weaker daytime fill), which the raster's shadeLit2 applies and the trace replaces. Off, ambientSky alone.
			ByteBuffer art = daylight && Live.b(LOOK_SKY, false) ? ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN) : null;
			// Test switch mcopt.shade.ptgi.test.skyBlend (GiTestKey.SKY_BLEND, on by default): near sun height -0.22, where the
			// sky stops adding the sun's scattering, the traced fill fades through the cut instead of stepping (ShadeGiSky); the
			// visible sky is untouched. It applies first, to the atmosphere's fill; look.sky's tint then multiplies the result.
			float[] fill = frame.sky.ambientSky;
			if (daylight && Live.b(GiTestKey.SKY_BLEND, true)) {
				ShadeGiSky.fill(new ShadeSky.Sky(frame.sunDir.x, frame.sunDir.y, frame.sunDir.z, frame.moonDir.x, frame.moonDir.y, frame.moonDir.z,
					frame.moonPhase, frame.rain, frame.thunder, frame.sunVisible, frame.moonLit), frame.sky.ambientSky, tracedFill);
				fill = tracedFill;
			}
			// Test switch mcopt.shade.ptgi.test.look.nightSky (off by default; look.sky, when on, already applies the whole tint): the
			// art layer's ambient tint, the raster's night tint, mixed in by the night's share (none while the sun is up, all from 0.1
			// below the horizon, as look.lampTotal), so the traced night sky is the raster's source and the day keeps the atmosphere's.
			ByteBuffer nightArt = daylight && art == null && Live.b(NIGHT_SKY, false) ? ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN) : null;
			float nightShare = nightArt != null ? 1f - ShadeSky.smoothstep(-.1f, 0f, frame.sunDir.y) : 0f;
			for (int k = 0; k < 3; k++) {
				p.putFloat(272 + k*4, frame.sky.lightDir[k]);
				p.putFloat(288 + k*4, daylight || end ? frame.sky.light[k] : 0f);
				float tint = art != null ? art.getFloat(ShadeLook.AMBIENT_ART + k*4) : nightShare > 0f ? 1f + (nightArt.getFloat(ShadeLook.AMBIENT_ART + k*4) - 1f) * nightShare : 1f;
				p.putFloat(304 + k*4, daylight || end ? fill[k] * tint : 0f);
			}
			p.putFloat(284, mirrors ? (Live.b("mcopt.shade.ptgi.reflectionDenoise", true) ? 2f : 1f) : 0f);
			p.putFloat(316, end ? 1 : 0);
			// Test switch, off by default: the Nether's ambient floor and no sun in the End (GiDimensions). Overworld frames unchanged.
			GiDimensions.apply(p, frame);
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
			// The traced highlights' moon (ptgi_highlights.metal): by night its highlight stops where the author's moon highlight
			// stops, mcopt.shade.wetMoon times the moonlight (3: about the full disc's own radiance; 0 leaves it uncapped) times
			// the disc's share of the light at this phase (shade_common.metal shadeGlintDisc). moverBounds[50].w: 1 + that cap by
			// night, 0 by day (the sun's highlight is not capped).
			float wetMoon = Live.f("mcopt.shade.wetMoon", 3f, 0f, 60f);
			p.putFloat(396 + 16 * 50, daylight && !frame.sky.sunLight && wetMoon > 0f ? 1f + wetMoon * frame.moonPhase / (.35f + .65f * frame.moonPhase) : 0f);
			mcopt.metal.shade.light.GiLampReach.write(p, frame.torchLight(), ShadeBindings.currentLook(), ShadeLook.DT + 8, () -> ShadeMsl.resource("shade_m2.metal")); // look.reach: moverBounds[0..8].w
			// Test switch mcopt.shade.ptgi.test.look.lampTotal (off by default): composition holds the traced light under k times
			// the raster's light it replaces (his block light taken as all that lamps give, bounces included), fully at night and
			// not at all by day: it fades in as the sun sinks from the horizon to 0.1 below it. moverBounds[93..95].w: k, that
			// share and the floor per unit albedo (giLampTotal). Read live; the history is untouched.
			float lampTotal = !daylight ? 0f : Live.b(LAMP_TOTAL, false) ? LAMP_TOTAL_DEFAULT : Live.f(LAMP_TOTAL, 0f, 0f, 4f);
			float[] torch = frame.torchLight();
			p.putFloat(396 + 16 * 93, lampTotal).putFloat(396 + 16 * 94, lampTotal > 0 ? 1f - ShadeSky.smoothstep(-.1f, 0f, frame.sunDir.y) : 0f)
				.putFloat(396 + 16 * 95, lampTotal > 0 ? LAMP_TOTAL_FLOOR * (.2126f * torch[0] + .7152f * torch[1] + .0722f * torch[2]) : 0f);
			// Test switch mcopt.shade.ptgi.test.bodyFaces (0 by default): how a fallback body's faces (shelves, chests, beds)
			// are lit (giBodyFaces, ptgi_pixel.metal): 0 traced like any receiver, the raster's light as far as their own traced
			// light supports it; 1 the same rule on the traced light of the receivers beside them on screen (view-dependent);
			// 2 the raster's light. moverBounds[61].w.
			p.putFloat(396 + 16 * 61, Math.clamp(Live.i("mcopt.shade.ptgi.test.bodyFaces", 0), 0, 2));
			// Test switch mcopt.shade.ptgi.test.look.bounceAlbedo (off by default): the reflectance paths take after the visible
			// surface rolls into a ceiling (giBounceAlbedo). moverBounds[91..92].w: the ceiling (0: off) and the knee's width.
			float bounceCeiling = Live.b(BOUNCE_ALBEDO, false) ? BOUNCE_ALBEDO_DEFAULT : Live.f(BOUNCE_ALBEDO, 0f, 0f, 1f);
			if (bounceCeiling > 0f) bounceCeiling = Math.max(bounceCeiling, .3f);
			p.putFloat(396 + 16 * 91, bounceCeiling).putFloat(396 + 16 * 92, bounceCeiling > 0f ? Math.min(Live.f(BOUNCE_ALBEDO + ".width", BOUNCE_ALBEDO_WIDTH, .05f, .5f), bounceCeiling) : 0f);
			// Test switch mcopt.shade.ptgi.test.look.lampPower (off by default; GiLampLight): its cave part, with the author's cave look
			// on, multiplies traced light at the receivers that look reaches by GiLampLight.CAVE in his cave tint (giLampCave).
			// moverBounds[87].w: his cave strength at the eye (ShadeLook dt.z), [88..90].w: CAVE x the tint over its luminance.
			String powerKey = mcopt.metal.shade.light.GiLampLight.POWER_KEY;
			boolean lampPower = Live.b(powerKey, false) || Live.f(powerKey, 0f, 0f, 4f) > 0f;
			float caveEye = lampPower && Live.b(powerKey + ".cave", true) ? ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN).getFloat(ShadeLook.DT + 8) : 0f;
			if (caveEye > 0f && !lampCaveRead) {
				lampCaveRead = true;
				lampCave = mcopt.metal.shade.light.GiLampReach.parseCave(ShadeMsl.resource("shade_m2.metal"));
			}
			if (caveEye > 0f && lampCave != null) {
				float[] tint = lampCave.tint();
				float luma = .2126f * tint[0] + .7152f * tint[1] + .0722f * tint[2];
				p.putFloat(396 + 16 * 87, Math.min(caveEye, 1f));
				for (int k = 0; k < 3; k++) p.putFloat(396 + 16 * (88 + k), mcopt.metal.shade.light.GiLampLight.CAVE * tint[k] / luma);
			}
			int maxSunSamples = Live.i("mcopt.shade.ptgi.windowSunSamples", 1024);
			int sharedMode = maxSunSamples >= 1024 ? 6 : maxSunSamples >= 256 ? 5 : 4;
			p.putFloat(300, portals && daylight ? (sharedSun ? sharedMode : windowSun ? 3 : 2) : 0);
			// GI_TRY_* (GiTestKey): outside options and reset on purpose, so an A/B toggle keeps the lighting history.
			// Test aid: mcopt.shade.ptgi.try.alternate=<seconds> flips the light memory that often, so one held
			// view measures both states under the flicker meter, whose lines carry tries=. Never saved.
			float alternate = Live.f("mcopt.shade.ptgi.try.alternate", 0);
			if (alternate >= .001f) {
				boolean on = (System.nanoTime() / (long) (alternate * 1e9) & 1) != 0;
				if (on != Live.b(GiTestKey.LIGHT_MEMORY, false)) System.setProperty(GiTestKey.LIGHT_MEMORY, Boolean.toString(on));
			}
			int tries = (Live.b(GiTestKey.LIGHT_MEMORY, false) ? 1 << 24 : 0)
				| (Live.b(GiTestKey.BOUNCE_REUSE, false) ? 1 << 27 : 0) | (Live.b(GiTestKey.FILTER, false) ? 1 << 29 : 0)
				| (Live.b(GiTestKey.SECOND_PAIR, false) ? 1 << 31 : 0) | (Live.b(GiTestKey.MANY_LIGHTS, false) ? 1 << 25 : 0);
			// Not a trial: entity lights (mcopt.shade.ptgi.test.entityLights, GiEntityLights) change the image, but like the trials
			// they stay outside options and reset. GI_TEST_ENTITY_LIGHTS (bit 13)
			// compiles the decoder of their tags in (function constant 47).
			if (Live.b(mcopt.metal.shade.light.GiEntityLights.KEY, false)) tries |= 1 << 13;
			// Surface light paths (mcopt.shade.ptgi.test.surfacePaths, GI_TEST_SURFACE_PATHS, bit 14): a trial with the same expected
			// image, read only by the native resolve, which starts light subpaths from surface emitters and connects them.
			if (Live.b(GiTestKey.SURFACE_PATHS, false)) tries |= 1 << 14;
			// Bounce sample reuse (mcopt.shade.ptgi.test.bounceReuse, GI_TEST_BOUNCE_RESERVOIRS, bit 15): a trial with the same
			// expected image, read only by the native resolve, which lets nearby texels share their first-bounce samples.
			if (Live.b(GiTestKey.BOUNCE_SAMPLE_REUSE, false)) tries |= 1 << 10; // GI_TEST_BOUNCE_RESERVOIRS
			// The compute filter scales each still texel's steady history limit by its sky and sun share. False keeps the
			// one global limit (GI_STEADY_GLOBAL), for comparison. Test aid: ...perTexelSteadyLimit.alternate=<seconds>
			// flips it that often for the flicker meter, whose lines then carry steady=texel or steady=global. Never saved.
			if (!perTexelSteadyLimit()) tries |= 1 << 22; // GI_STEADY_GLOBAL
			// The global steady limit follows the lag of a history behind the sky, sun and light direction over many frames, so
			// the game's stepped sky and light direction get the limit of their average rate. False takes it from each frame's
			// change alone, as before (GI_STEADY_PER_FRAME, read only natively), for comparison; .alternate=<seconds> as above,
			// flicker meter lines then add ",frame" to steady=. Never saved.
			if (!averagedSteadyLimit()) tries |= 1 << 23; // GI_STEADY_PER_FRAME
			// Test switch, off by default: specular highlights on blocks with built-in surface defaults (GI_TEST_HIGHLIGHTS,
			// read only natively). It adds a term without history, so a toggle keeps the lighting history too.
			if (Live.b(HIGHLIGHTS, false)) tries |= 1 << 12;
			// Test switch, off by default: the compute filter's detail kernels (GI_TEST_DETAIL, read only natively). They keep
			// the history's layout, so a toggle keeps the lighting history as well.
			if (Live.b(DETAIL, false)) tries |= 1 << 15; // GI_TEST_DETAIL
			// Test switch, off by default: light edits answered by the compute filter (GI_TEST_LIGHT_EDITS, read only
			// natively). It acts only on the frame that publishes a changed lamp, so a toggle keeps the lighting history.
			if (Live.b(LIGHT_EDITS, false)) tries |= 1 << 11;
			// Previews, off by default, outside options and reset like the mirrors: traced light on translucent surfaces and
			// particles (GI_TEST_TRANSLUCENTS), light through leaves (GI_TEST_LEAF_LIGHT); both read only natively.
			if (Live.b(TRANSLUCENTS, false)) tries |= 1 << 6;
			if (Live.b(LEAF_LIGHT, false)) tries |= 1 << 7;
			// Its share follows the author's Leaf light setting as his back light on leaves does (shadeLit2: .5 x user0.z, ShadeLook).
			Native.LEAF_TRANSMIT.invokeExact(state, .5f * Live.f("mcopt.shade.user.leafLight", 1f, 0f, 3f));
			// Glass panes take the light volume's light on each face (on by default): vanilla's flood fill lights both sides alike.
			// Only while a section within 16 blocks of the camera holds a pane: with none the volume costs nothing.
			boolean paneLight = Live.b(PANE_LIGHT, true) && ShadeChunkGi.panesNear(frame.cameraX, frame.cameraY, frame.cameraZ, 16);
			// (mcopt.shade.handInScene) the first-person hand in the HDR scene takes its traced light from the same
			// volume (2: glass alone reads it in the world); handInScene.traced=false keeps the raster's. Only the texels within
			// handInScene.reach blocks of the camera (10.5, the reach of mode 1's texels near glass) are estimated besides those
			// near glass; 0 estimates every texel, the first form.
			handVolume = ShadeEntity.inScene() && Live.b(ShadeEntity.SCENE_KEY + ".traced", true);
			if (handVolume) Native.HAND_REACH.invokeExact(state, Live.f(ShadeEntity.SCENE_KEY + ".reach", 10.5f, 0f, 64f));
			Native.PANE_LIGHT.invokeExact(state, handVolume ? 2 : paneLight ? 1 : 0);
			// On by default at strength 1 (also for true); false or 0 turns it off; another number is the strength itself.
			Native.YOUNG_CLAMP.invokeExact(state, Live.b(YOUNG_CLAMP, true) ? Live.f(YOUNG_CLAMP, 1f, 0f, 16f) : 0f);
			Native.YOUNG_TILES.invokeExact(state, Live.b(YOUNG_TILES, true) ? 1 : 0);
			Native.FIXED.invokeExact(state, (Live.b(FIXED + "guideWrite", true) ? 1 : 0) | (Live.b(FIXED + "roughCensus", false) ? 2 : 0)
				| (Live.b(FIXED + "roughFold", false) ? 4 : 0));
			Native.YOUNG_PRIOR.invokeExact(state, youngPrior(), Math.max(0, Math.min(15, Live.i(YOUNG_PRIOR + ".warm", 7))));
			Native.YOUNG_PATHS.invokeExact(state, youngPaths());
			Native.YOUNG_BUDGET.invokeExact(state, Live.f(YOUNG_BUDGET, 0f, 0f, 100f) / 100f);
			Native.LAMP_EDIT_REACH.invokeExact(state, Live.b(LAMP_EDIT_REACH, true) ? 1 : 0);
			Native.LIGHT_CACHE.invokeExact(state, (Live.b(LIGHT_CACHE, false) ? 1 : 0) | (lightCacheBounce() ? 2 : 0), cacheWorld);
			Native.BOUNCE_SCALE.invokeExact(state, bounceScale());
			Native.PLANT_GROUND.invokeExact(state, Live.b(PLANT_GROUND, true) && !Live.b(ShadeGiArchitecture.PLANT_KEY, false) ? 1 : 0);
			p.putInt(320, samples | extra << 8 | emitterPaths << 16 | (secondaryEmitters ? 1 << 21 : 0) | tries).putInt(324, bounces).putInt(328, sequence).putInt(332, reset ? 1 : 0);
			p.putFloat(336, c.width()).putFloat(340, c.height());
			p.putFloat(352, Live.f("mcopt.shade.ptgi.strength", 1, 0, 4)).putFloat(356, view).putFloat(360, frameFilter).putFloat(364, lights ? (Live.b("mcopt.shade.ptgi.orientedLights", true) ? 3 : 2) : 0);
			boolean meter = ShadeExperimental.PTGI_DEV && Live.b(FLICKER_KEY, false); // (developer aid: -Dmcopt.shade.ptgi.dev=true)
			if (meter != flickerOn) {
				Native.FLICKER_CONFIGURE.invokeExact(state, meter ? 1 : 0, 0f);
				flickerOn = meter;
				flickerStart = 0;
			}
			boolean still = !reset && dx == 0 && dy == 0 && dz == 0 && unjitteredEqual(frame, meterView, meterProj);
			meterView.set(frame.view);
			meterProj.set(frame.proj);
			// The traced water mirror (GiTestKey.REFLECTIONS, a preview that changes the image): outside options and reset, so
			// toggling it keeps the lighting history, which it does not touch. Not under water, nor outside the Overworld.
			boolean reflections = Live.b(GiTestKey.REFLECTIONS, false) && daylight && frame.fogType != ShadeFrame.FOG_WATER;
			Native.REFLECTIONS.invokeExact(state, reflections ? 1 : 0);
			// The traced entities in both mirrors (GiTestKey.MIRROR_MOBS, on by default under the switch above).
			Native.REFLECTION_ACTORS.invokeExact(state, reflections && Live.b(GiTestKey.MIRROR_MOBS, true) ? 1 : 0);
			// Refraction and caustics (GiTestKey.REFRACTION, .CAUSTICS; previews that change the image): outside options and reset
			// as well. Refraction runs under water too (Snell's window from below), in the Overworld only, like the mirror.
			Native.REFRACTION.invokeExact(state, Live.b(GiTestKey.REFRACTION, false) && daylight ? 1 : 0);
			Native.CAUSTICS.invokeExact(state, Live.b(GiTestKey.CAUSTICS, false) && daylight ? 1 : 0);
			Native.LOOK_EMITTERS.invokeExact(state, Live.b(LOOK_EMITTERS, true) ? 1 : 0);
			Native.METALFX_ENERGY.invokeExact(state, Live.b(METALFX_ENERGY, true) ? 1 : 0);
			Native.ENTITY_SHADE.invokeExact(state, Live.b(ENTITY_SHADE, false) ? 1 : 0);
			Native.PLAYER_FEET.invokeExact(state, Live.b(PLAYER_FEET, true) ? 1 : 0);
			// Look test switch: the clouds dim the traced sun at each path vertex as shadeCloudShadow dims the raster's (mcgilook.h).
			boolean cloudSun = daylight && Live.b(LOOK_CLOUD_SUN, false);
			ByteBuffer cloudLook = cloudSun ? ShadeBindings.currentLook() : null;
			int cloudSunReady = (int) Native.CLOUD_SUN.invokeExact(state, cloudLook != null ? MemoryUtil.memAddress(cloudLook) : 0L,
				cloudLook != null ? cloudLook.remaining() : 0);
			if (referenceOn != reference) {
				Native.REFERENCE.invokeExact(state, referenceOn ? 1 : 0);
				reference = referenceOn;
			}
			shafts(frame, daylight);
			Native.ROUGH_REFLECTIONS.invokeExact(state, roughMetals ? 1 : 0);
			Native.MATERIALS.invokeExact(state, materials ? 1 : 0);
			// Glass mirrors too (GiTestKey.GLASS_REFLECTIONS, on by default under the switch above; off for comparison). The
			// glass kind of every block state id (the cells do not mark all glass) goes across once.
			boolean glass = reflections && Live.b(GiTestKey.GLASS_REFLECTIONS, true);
			// (the light volume for glass, mcopt.shade.ptgi.test.paneLight, reads it too: which cells are glass blocks and panes)
			if ((glass || Live.b(PANE_LIGHT, true)) && !glassIdsSent) {
				byte[] kinds = ShadeGiMaterials.glassIds();
				var table = MemoryUtil.memAlloc(Math.max(kinds.length, 1)).put(0, kinds); // (tens of KB: not the stack)
				try {
					Native.GLASS_IDS.invokeExact(MemoryUtil.memAddress(table), kinds.length);
				} finally {
					MemoryUtil.memFree(table);
				}
				glassIdsSent = true;
			}
			// What a mirror ray keeps through each stained glass as the author draws it, again after the materials reload.
			if (reflections && glassBlendSent != ShadeGiMaterials.blendGeneration) {
				int[] words = ShadeGiMaterials.glassBlend();
				var table = MemoryUtil.memAllocInt(Math.max(words.length, 1)).put(0, words);
				try {
					Native.GLASS_BLEND.invokeExact(MemoryUtil.memAddress(table), words.length);
				} finally {
					MemoryUtil.memFree(table);
				}
				glassBlendSent = ShadeGiMaterials.blendGeneration;
			}
			Native.GLASS_REFLECTIONS.invokeExact(state, glass ? 1 : 0);
			// The author's sky where a glass mirror ray leaves the traced volume (GiTestKey.GLASS_SKY, on by default under the
			// glass mirror): its pipeline is built off the render thread, the GI sky meanwhile.
			Native.GLASS_SKY.invokeExact(state, glass && Live.b(GiTestKey.GLASS_SKY, true) ? GiGlassSky.pipeline() : 0L);
			// The look option's least reflectance (ShadePlayerGeometry.STRENGTH) holds for glass as for water: clear glass's blend
			// takes it here, stained glass reads it from giControl.y like the water shader.
			Native.GLASS_STRENGTH.invokeExact(state, glass ? Math.round(Live.f(ShadePlayerGeometry.STRENGTH, 0, 0, 100)) : 0);
			// 2 traces the glass mirror over half the trace grid and brings it back to it (a quarter of the rays); 1 the full grid.
			Native.GLASS_SCALE.invokeExact(state, Math.round(Live.f(GiTestKey.GLASS_SCALE, 1, 1, 2)));
			// Both mirrors average each texel's last 8 frames along its reflected point (GiTestKey.MIRROR_HISTORY, on by default
			// under the water mirror); 0 keeps nothing.
			Native.MIRROR_HISTORY.invokeExact(state, reflections && Live.b(GiTestKey.MIRROR_HISTORY, true) ? 8 : 0);
			MethodHandle resolve = opaque ? Native.RESOLVE_OPAQUE : Native.RESOLVE;
			int result = (int) resolve.invokeExact(state, ShadeChunkGi.handle(), c.enc(), c.scene(), c.depth(), MemoryUtil.memAddress(p));
			if (opaque) {
				if (result < 0) return; // pass belongs to another target: late resolve still owns this frame
				MetalBridge.restorePass(c.encoder());
				resolvedThisFrame = true; // no second resolve when more world passes open; active still reports this frame
			}
			ShadeEntityGeometry.end();
			if (result == 0) throw new IllegalStateException("GI resolve failed");
			// A pipeline this frame needs is still building off the render thread (mcgihold.h): drawn without path tracing, as
			// with it off. Nothing here moves on (sequence, previous view, history), so the next traced frame follows the last.
			if (result == RESOLVE_WAITING) {
				GiWarmUp.notTraced("pipelines being built (below)");
				return;
			}
			GiWarmUp.traced();
			// The translucent preview's light volume of this frame exists: the particles' GI variant reads it (shade_entity.metal,
			// MCOPT_GI_PARTICLE) where giControl.y has a half above its bits, which every other reader truncates away.
			// A test aid instead (mcopt.shade.ptgi.test.translucents.particleDebug): particles show their light coordinates (block
			// red, sky green: "light") or their raster light per unit albedo ("lit"), whatever the switch.
			String particleDebug = ShadeExperimental.PTGI_DEV ? Live.s(TRANSLUCENTS + ".particleDebug", "") : ""; // (developer aid)
			float mark = "light".equals(particleDebug) ? .25f : "lit".equals(particleDebug) ? .75f
				: (opaque && (int) Native.TRANSLUCENT_VOLUME.invokeExact(state) != 0) ? .5f : 0f;
			if (mark > 0) {
				ByteBuffer look = ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN);
				look.putFloat(ShadeLook.GI_CONTROL + 4, (float) Math.floor(look.getFloat(ShadeLook.GI_CONTROL + 4)) + mark);
			}
			// The hand's variant reads the volume where handGlow.x carries bit 512 (shade_entity.metal MCOPT_HAND_GI), and keeps
			// the raster's block light where bits 10 to 13, the level the held lamps give, are its block light
			if (handVolume && (int) Native.HAND_VOLUME.invokeExact(state) != 0) {
				ByteBuffer look = ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN);
				look.putFloat(ShadeLook.HAND_GLOW, (float) ((int) look.getFloat(ShadeLook.HAND_GLOW) | 512 | ShadeHandGlow.heldLevel() << 10));
			}
			if (reference) {
				long reason = stack.nmalloc(4, 4);
				referenceFrames = (int) Native.REFERENCE_STATUS.invokeExact(state, reason);
				referenceReason = MemoryUtil.memGetInt(reason);
				referencePaths = (long) referenceFrames * quarters / 4;
			} else referenceFrames = -1;
			// The meter only reads: a failure in it ends it, never the lighting.
			try {
				if (meter) flicker(stack, now, reset, frameTraceSize != lastTraceSize, still);
			} catch (Throwable e) {
				System.err.println("[mcopt] PTGI test readout unavailable: " + e);
				System.clearProperty(FLICKER_KEY);
			}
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
			previousOriginX = originX; previousOriginY = originY; previousOriginZ = originZ;
			previousConductor = conductor;
			previousMirrorPoints=mirrorPoints;
			previousDiffuseReuse = reuse;
			previousEmitterPaths = emitterPaths;
			previousSecondaryEmitters = secondaryEmitters;
			lastFrame = now; lastOptions = options; history = true;
		} catch (Throwable e) { ShadePathGi.fail(e); }
	}
}
