/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.shade.dh;

import java.lang.reflect.Method;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import mcopt.metal.DhCompat;
import mcopt.metal.MetalHooks;
import mcopt.metal.MetalShaderRegistry;
import mcopt.metal.shade.Live;
import mcopt.metal.shade.ShadeConfig;
import mcopt.metal.shade.ShadeMsl;
import mcopt.metal.shade.ShadeRender;
import mcopt.metal.shade.taa.TaaConfig;

/**
 * FT1: Distant Horizons under the shade frame.
 * <ul>
 * <li><b>Its LODs lit by the shade model</b> ({@link #LIGHT}, mcopt.shade.dh.light, default true): our own stages for its
 * two terrain pipelines (dh_terrain.{vs,fs}.metal) through MetalShaderRegistry, so the LODs get the sun / moon, sky and
 * torch light, cloud shadows and aerial perspective of the near terrain instead of DH's lightmap look and grey fog.</li>
 * <li><b>Its own screen effects off</b> while the shade frame runs: SSAO (two full-screen passes), TAA (a full-screen pass
 * plus a history copy) cost ~2.5 ms on the M4 at Retina
 * with DH at 40 chunks (run ft1-1: 54 -> 62 fps); our frame has its own AA (TAAU). With our LOD lighting also DH's fog
 * (ours replaces it) and its baked face shading (lodShading; ours lights the faces by N.L).</li>
 * </ul>
 * The settings go through DH's config API overrides (values DH holds in memory only: its DistantHorizons.toml and its settings
 * screen keep the player's choice); they are cleared when the shade frame stops (fallback, shading off), which gives DH its
 * own settings back. Live flags, read every frame (the bench's in-session A/B sets them): {@code mcopt.shade.dh.ssao},
 * {@code .aa}, {@code .fog}, {@code .shading} = "off" (default) or "dh" (DH's own setting); {@code mcopt.shade.dh.fade} =
 * "dh" (default: run ft1-1 priced DH's SINGLE_PASS fade at ~0 ms), "NONE", "SINGLE_PASS" or "DOUBLE_PASS". Reflection on DH's internal config entries
 * (Config.Client.Advanced.Graphics; DH 3.3.3-3.3.4, 3.4.0-3.4.1 and 3.5.0): no compile-time dependency on
 * DH (LGPL, shipped unmodified). Any failure turns the overrides off for the session and leaves DH's settings alone.
 */
public final class ShadeDh {
	public static final boolean LOADED = DhCompat.loaded();
	/** The same immutable choice drives shader registration and MetalPipeline's vertex-layout check. */
	public static final DhCompat.Format FORMAT = LOADED ? DhCompat.format(DhCompat.version()) : DhCompat.Format.UNKNOWN;
	/** Our stages for DH's LOD terrain (registered by {@link #register}). */
	public static final boolean LIGHT = FORMAT != DhCompat.Format.UNKNOWN && !"false".equals(System.getProperty("mcopt.shade.dh.light"));
	public static final String OPAQUE = "distanthorizons:opaque_terrain";
	public static final String WATER = "distanthorizons:transparent_terrain";
	public static final List<String> PIPELINES = List.of(OPAQUE, WATER);

	// Both terrain passes have the same label. Only the opaque registry fragment writes the second target.
	public static final int AO_DEPTH = ShadeRender.R32F | (1 << MetalHooks.TAG_SHIFT);
	// Distinct PSO keys for the two readers. MetalHooks strips both tags before pipeline creation.
	public static final int SSGI_DEPTH = ShadeRender.R32F | (2 << MetalHooks.TAG_SHIFT);
	private static volatile boolean aoFailed;

	public static boolean aoAvailable() {
		return LIGHT && !aoFailed;
	}

	/** Stop attaching the extra target after an allocation or variant failure. */
	public static void disableAo() {
		aoFailed = true;
	}

	public static boolean aoTarget(int[] formats) {
		// The tagged transparent PSO still carries the depth attachment, with its write mask off.
		return formats.length == 2 && (formats[0] & ~STARS) == ShadeRender.RGBA8 && (formats[1] == AO_DEPTH || formats[1] == SSGI_DEPTH);
	}

	/** Keep the PSO write mask and the fragment's SHADE_AO define in lockstep. */
	public static boolean writesAo(String name, boolean registry, int[] formats) {
		return registry && OPAQUE.equals(name) && aoTarget(formats) && aoAvailable();
	}

	/**
	 * Tag on the format of the far sea's target: its variant with the stars' share (SHADE_WATER_STARS, mcopt.shade.water.starRefl below
	 * 100), drawn only while there are stars (ShadeWater.starsNow). With that code in the one stage
	 * the LODs' draws cost 6.71 ms over a sea by day against 5.61 (docs/dev/WATER.md).
	 */
	public static final int STARS = 4 << MetalHooks.TAG_SHIFT;
	private static final String CFG = "com.seibel.distanthorizons.core.config.Config$Client$Advanced$Graphics";
	private static final String USER = "mcopt-shade";

	/** One overridable DH setting: its ConfigEntry, what was last applied (null = no override). */
	private static final class Entry {
		final String cls, field;
		Object entry, applied;

		Entry(String cls, String field) {
			this.cls = cls;
			this.field = field;
		}
	}

	private static final Entry SSAO = new Entry(CFG, "enableSsao"), AA = new Entry(CFG, "enableAntiAliasing"),
		FADE = new Entry(CFG + "$Quality", "vanillaFadeMode"), FOG = new Entry(CFG + "$Fog", "enableDhFog"),
		SHADING = new Entry(CFG + "$Quality", "lodShading"), OVERDRAW = new Entry(CFG + "$Culling", "overdrawPrevention"),
		// (1.2.2) the LODs' water through DH's translucent pipeline (our water stage, SHADE_DH_TRANSLUCENT) and the presets
		TRANSPARENCY = new Entry(CFG + "$Quality", "transparency"), RADIUS = new Entry(CFG + "$Quality", "lodChunkRenderDistanceRadius"),
		HQUALITY = new Entry(CFG + "$Quality", "horizontalQuality"), VQUALITY = new Entry(CFG + "$Quality", "verticalQuality"),
		MAXRES = new Entry(CFG + "$Quality", "maxHorizontalResolution");
	private static final Entry[] ALL = {SSAO, AA, FADE, FOG, SHADING, OVERDRAW, TRANSPARENCY, RADIUS, HQUALITY, VQUALITY, MAXRES};
	public static final String PRESET = "mcopt.shade.dh.preset", DISTANCE = "mcopt.shade.dh.distance",
		HORIZONTAL = "mcopt.shade.dh.horizontalQuality", VERTICAL = "mcopt.shade.dh.verticalQuality",
		RESOLUTION = "mcopt.shade.dh.maxHorizontalResolution";
	public static final int MIN_DISTANCE = 32, MAX_DISTANCE = 512, DEFAULT_DISTANCE = 64;
	/**
	 * (1.2.2, Gael 2026-10-15: "presets de DH para que la gente no tenga que estar 30 minutos experimentando") Shaders... >
	 * Performance > Distant Horizons (mcopt.shade.dh.preset, live): "dh" = DH's own quality settings, else LOD distance (chunks),
	 * horizontal quality, vertical quality and the finest horizontal LOD resolution, held as API overrides like the others
	 * (DH's own file and screen keep the player's values). Values chosen on the M4 with the shaders (notes/v122-2026-10-15).
	 */
	private static final String[][] PRESETS = {
		{"performance", "32", "low", "low", "two_blocks"},
		{"balanced", "64", "medium", "medium", "block"},
		{"quality", "96", "high", "medium", "block"},
		{"ultra", "128", "high", "high", "block"}};
	/** PRESETS resolved to DH's value objects (the same instances every frame: apply() compares by identity). */
	private static final Map<String, Object[]> PRESET_VALUES = new HashMap<>();
	private static Map<String, Object> horizontal, vertical, resolution;
	private static Object transparencyComplete;
	private static Method setApi, getTrue, getEffective;
	private static boolean warnedFade;
	private static Class<?> fadeEnum, shadingEnum;
	private static boolean failed, resolved, logged;
	/**
	 * FT2 (2026-10-08 night; mcopt.shade.dh.direct, default true): DH's composite goes straight into the HDR world target
	 * instead of through ShadePost's bridge (the HDR image tone-mapped into main before DH's first pass and decoded back after
	 * its last: two full-screen passes, 0.7 ms at 0.80 scale, profdh1). Our stages for DH's far fade and copy
	 * (dh_far_fade.fs, dh_copy.fs): the far fade leaves the LODs' coverage in alpha instead of mixing them over main, and DH's
	 * last copy, redirected into the HDR target, composites by it there. Live: mcopt.shade.dh.direct=false (read every frame)
	 * goes back to the bridge, as does anything that keeps the HDR frame from running.
	 */
	public static final boolean DIRECT = LIGHT && !"false".equals(System.getProperty("mcopt.shade.dh.direct"));
	private static volatile boolean directFrame;

	/** FT2: this frame DH composites straight into the HDR target (ShadeLook.waterShadow.y > 0). */
	public static boolean directFrame() {
		return directFrame;
	}

	/** Both stages read the same flag: bridge (0), direct (1), direct with depth in the RGBA16F alpha channel (2). */
	public static float directFlag(boolean hdrFrame) {
		directFrame = DIRECT && hdrFrame && !"false".equals(System.getProperty("mcopt.shade.dh.direct"));
		if (!directFrame) return 0f;
		// (2) only while DH's own TAA is held off: it runs on DH's RGBA8 image after the far fade and would blend the
		// packed distance codes in its alpha into wrong distances (mcopt.shade.dh.aa=dh gives DH its TAA back)
		return TaaConfig.ENABLED && TaaConfig.DH_FIX && ShadeConfig.HDR_FORMAT == 115
			&& Live.b("mcopt.shade.dh.taaDepth", true) && taaHeldOff() ? 2f : 1f;
	}

	/** Another mod can win the API override. Only the value DH actually sees makes distance packing safe. */
	private static boolean taaHeldOff() {
		if (!resolved || failed || AA.applied != Boolean.FALSE || "dh".equals(Live.s("mcopt.shade.dh.aa", "off"))) return false;
		try {
			return Boolean.FALSE.equals(getEffective.invoke(AA.entry));
		} catch (ReflectiveOperationException | RuntimeException e) {
			return false;
		}
	}

	private ShadeDh() {
	}

	/** Texels a row of DH 3.5's face records (LodQuadBuilder.RECORD_TEXTURE_WIDTH); a face takes four, so rows never split one. */
	public static final int RECORD_ROW = 1024;

	/**
	 * Whether a sampled-only 2D texture of RGBA16_UNORM holds DH 3.5's face records. Nothing else makes textures of that format that no
	 * pass draws to; one that did would only lie on a buffer without need. Our vertex stage reads the records from that buffer: over a
	 * million faces that costs the GPU about half of what reading the texels adds to DH 3.4's vertices (docs/dev/DH.md).
	 */
	public static boolean quadRecords(int width, int height) {
		return mcopt.metal.shade.ShadeConfig.HDR && LIGHT && FORMAT == DhCompat.Format.RECORD_35 && (width == RECORD_ROW || height == 1 && width < RECORD_ROW);
	}

	/** ShadeMsl.register (HDR shading on): our stages for DH's two terrain pipelines. */
	public static void register() {
		if (!LIGHT) return;
		boolean records = FORMAT == DhCompat.Format.RECORD_35;
		String defines = (FORMAT == DhCompat.Format.MODEL_34 || records ? "#define SHADE_DH_34\n" : "")
			+ (records ? "#define SHADE_DH_35\n" : "") // the uniforms and model faces of 3.4, read from records instead of vertices
			+ (DhCompat.blockIds() ? "#define SHADE_DH_BLOCKS\n" : "") // the classes of DhBlocks in the material bits
			+ (Boolean.getBoolean("mcopt.shade.dh.jitter") ? "#define SHADE_DH_JITTER\n" : "") // (audit idx 109: doubles the jitter, DH already copies the jittered projection; dev only, off)
			+ (Boolean.getBoolean("mcopt.shade.dh.skyHigh") ? "#define SHADE_DH_SKY_HIGH\n" : "")
			+ (Boolean.getBoolean("mcopt.shade.dh.noclip") ? "#define SHADE_DH_NOCLIP\n" : ""); // (dev, FT2: the cost of the discard)
		String vertex = ShadeMsl.prelude() + defines + ShadeMsl.resource("dh_terrain.vs.metal");
		for (String name : PIPELINES) {
			// FT2.5: the translucent pipeline's water mirrors the sky (mcopt.shade.dh.water=false: lit as terrain, FT2's look)
			boolean water = name.endsWith("transparent_terrain") && !"false".equals(System.getProperty("mcopt.shade.dh.water"));
			// (mcopt.shade.dh.debug 4 or more at start-up) the seam views, in the opaque pass only
			String diag = name.endsWith("opaque_terrain") ? ShadeMsl.dhDiagDefine() : "";
			String fragment = diag + ShadeMsl.prelude() + defines + (water ? ShadeMsl.dhWaterDefines() : "") + ShadeMsl.resource("dh_terrain.fs.metal");
			MetalShaderRegistry.register(name, new MetalShaderRegistry.Variant(generated -> vertex, generated -> fragment,
				records ? List.of("vertSharedUniformBlock", "vertUniqueUniformBlock", "fragUniformBlock", "uBlockAtlas", "uLightMap", "uQuadRecords", "uModelQuadTable")
					: List.of("vertSharedUniformBlock", "vertUniqueUniformBlock", "fragUniformBlock", "uBlockAtlas", "uLightMap")));
		}
		if (DIRECT) { // FT2: the far fade and the copy, fragment stages only (DH's full-screen vertex stage stays)
			String fade = ShadeMsl.prelude() + ShadeMsl.resource("dh_far_fade.fs.metal");
			String copy = ShadeMsl.prelude() + ShadeMsl.resource("dh_copy.fs.metal");
			MetalShaderRegistry.register("distanthorizons:far_fade", new MetalShaderRegistry.Variant(null, generated -> fade,
				List.of("fragUniformBlock", "uMcColorTexture", "uDhColorTexture", "uDhDepthTexture")));
			MetalShaderRegistry.register("distanthorizons:copy", new MetalShaderRegistry.Variant(null, generated -> copy, List.of("uCopyTexture")));
		}
		System.out.println("[mcopt] shade dh: Distant Horizons' LOD terrain lit by the shade model (" + FORMAT + ", mcopt.shade.dh.light=false: DH's own look)");
	}

	/** Once per level frame. shading: the HDR shade frame draws this frame (not fallback). */
	public static void frame(boolean shading) {
		if (FORMAT == DhCompat.Format.UNKNOWN || failed) return;
		if (!resolved && !resolve()) return;
		try {
			apply(SSAO, shading ? off("mcopt.shade.dh.ssao") : null);
			apply(AA, shading ? off("mcopt.shade.dh.aa") : null);
			// (FT2.8, audit idx 100) DH's DOUBLE_PASS vanilla fade (DH's default) wipes the near world while DH composites
			// straight into the HDR target (fade28-DOUBLE_PASS: only the LODs' dark silhouette left). An override to SINGLE_PASS from the
			// first frame changed nothing (fade28-DOUBLE-fixed: the same image), and switching SINGLE_PASS to NONE live broke the far LODs
			// (*ft28-dh): DH settles it at startup. NONE and SINGLE_PASS from startup are fine (fade28-NONE): only a warning here; since
			// v1.0-alpha.2 Profile takes DOUBLE_PASS out of DistantHorizons.toml before DH reads it (DhCompat.fixVanillaFade), so this
			// shows only when the player picks DOUBLE_PASS in DH's settings during the session
			apply(FADE, shading ? named(fadeEnum, "mcopt.shade.dh.fade", "dh") : null);
			if (shading && DIRECT && !warnedFade && "DOUBLE_PASS".equals(String.valueOf(getTrue.invoke(FADE.entry)))) {
				warnedFade = true;
				System.out.println("[mcopt] shade dh: WARNING: Distant Horizons' vanilla fade is DOUBLE_PASS, which hides the near world with mcopt-shade's"
					+ " direct composite. Set it to SINGLE_PASS or NONE (DH settings > Graphics > Quality > Vanilla fade) and restart the game.");
			}
			apply(FOG, shading && LIGHT ? off("mcopt.shade.dh.fog") : null);
			apply(SHADING, shading && LIGHT && off("mcopt.shade.dh.shading") != null ? named(shadingEnum, "-", "DISABLED") : null);
			// FT2 (2026-10-08 night): how far around the camera DH skips LODs that the vanilla terrain covers (0..1 of the vanilla
			// render distance; "dh" = DH's own setting): LODs there are rasterized and lit for nothing
			// (pricedh1, DH 40 chunks, render distance 16: 0.5 -0.48 to -0.69 ms, 0.8 -1.04 / -1.07 ms; no holes in the still shots;
			// DH warns of holes when flying into terrain not loaded yet: 0.5 by default, with its fast-movement reduction on)
			apply(OVERDRAW, shading ? number("mcopt.shade.dh.overdraw", "0.5") : null);
			// (1.2.2) Gael's DH "Low" (transparency DISABLED) drew the LODs' water opaque in DH's terrain pass: flat vanilla
			// blue far away, a hard edge where the vanilla water ends (v122-ring-gael). COMPLETE while the shade frame runs
			// (mcopt.shade.dh.transparency=dh: DH's own); the LODs rebuild with the water in the translucent pipeline
			apply(TRANSPARENCY, shading && !"dh".equalsIgnoreCase(System.getProperty("mcopt.shade.dh.transparency", "complete")) ? transparencyComplete : null);
			applyQuality(shading ? Live.s(PRESET, "balanced") : "dh");
		} catch (Throwable t) {
			fail(t);
			return;
		}
		if (!logged && shading) {
			logged = true;
			StringBuilder b = new StringBuilder("[mcopt] shade dh: while the shade frame runs, Distant Horizons'");
			for (Entry e : ALL) b.append(' ').append(e.field).append('=').append(e.applied == null ? "(DH's)" : e.applied);
			System.out.println(b);
		}
	}

	/** Only Custom reads the four saved controls. Switching away leaves them available for next time. */
	private static void applyQuality(String mode) throws ReflectiveOperationException {
		if ("custom".equals(mode)) {
			int chunks = Math.clamp(Live.i(DISTANCE, DEFAULT_DISTANCE), MIN_DISTANCE, MAX_DISTANCE);
			// Avoid re-boxing values above 127. A redundant setApiValue can rebuild DH's terrain.
			if (!(RADIUS.applied instanceof Integer old) || old != chunks) apply(RADIUS, chunks);
			apply(HQUALITY, horizontal.getOrDefault(Live.s(HORIZONTAL, "medium"), horizontal.get("medium")));
			apply(VQUALITY, vertical.getOrDefault(Live.s(VERTICAL, "medium"), vertical.get("medium")));
			apply(MAXRES, resolution.getOrDefault(Live.s(RESOLUTION, "block"), resolution.get("block")));
			return;
		}
		Object[] preset = PRESET_VALUES.get(mode);
		apply(RADIUS, preset == null ? null : preset[0]);
		apply(HQUALITY, preset == null ? null : preset[1]);
		apply(VQUALITY, preset == null ? null : preset[2]);
		apply(MAXRES, preset == null ? null : preset[3]);
	}

	private static void apply(Entry e, Object want) throws ReflectiveOperationException {
		if (want == e.applied) return;
		setApi.invoke(e.entry, want, USER);
		e.applied = want;
	}

	/** Boolean.FALSE (override off) unless the flag says "dh". */
	private static Object off(String key) {
		return "dh".equalsIgnoreCase(System.getProperty(key, "off")) ? null : Boolean.FALSE;
	}

	/** A Float override from a property ("dh" or unparsable: DH's own setting); the same instance while the value is unchanged. */
	private static Object number(String key, String def) {
		String v = System.getProperty(key, def);
		if ("dh".equalsIgnoreCase(v)) return null;
		try {
			float f = Float.parseFloat(v);
			return OVERDRAW.applied instanceof Float a && a == f ? a : Float.valueOf(f);
		} catch (NumberFormatException e) {
			return null;
		}
	}

	@SuppressWarnings({"unchecked", "rawtypes"})
	private static Object named(Class<?> type, String key, String def) {
		String v = System.getProperty(key, def);
		if ("dh".equalsIgnoreCase(v)) return null;
		try {
			return Enum.valueOf((Class<? extends Enum>) type, v.toUpperCase(java.util.Locale.ROOT));
		} catch (IllegalArgumentException e) {
			return "dh".equalsIgnoreCase(def) ? null : Enum.valueOf((Class<? extends Enum>) type, def);
		}
	}

	private static boolean resolve() {
		try {
			ClassLoader cl = ShadeDh.class.getClassLoader();
			for (Entry e : ALL) {
				e.entry = Class.forName(e.cls, true, cl).getField(e.field).get(null);
				if (e.entry == null) return false; // DH's config not built yet: next frame
			}
			setApi = SSAO.entry.getClass().getMethod("setApiValue", Object.class, String.class);
			getEffective = AA.entry.getClass().getMethod("get");
			getTrue = SSAO.entry.getClass().getMethod("getTrueValue"); // the player's own value, under any API override
			fadeEnum = Class.forName("com.seibel.distanthorizons.api.enums.config.EDhApiMcRenderingFadeMode", true, cl);
			shadingEnum = Class.forName("com.seibel.distanthorizons.api.enums.config.EDhApiLodShading", true, cl);
			transparencyComplete = constant(cl, "com.seibel.distanthorizons.api.enums.rendering.EDhApiTransparency", "COMPLETE");
			horizontal = qualityValues(cl, "HorizontalQuality");
			vertical = qualityValues(cl, "VerticalQuality");
			resolution = qualityValues(cl, "MaxHorizontalResolution");
			for (String[] p : PRESETS) {
				PRESET_VALUES.put(p[0], new Object[] {Integer.valueOf(p[1]), horizontal.get(p[2]), vertical.get(p[3]), resolution.get(p[4])});
			}
			resolved = true;
			return true;
		} catch (Throwable t) {
			fail(t);
			return false;
		}
	}

	private static Map<String, Object> qualityValues(ClassLoader cl, String name) throws ClassNotFoundException {
		Class<?> type = Class.forName("com.seibel.distanthorizons.api.enums.config.EDhApi" + name, true, cl);
		Map<String, Object> values = new HashMap<>();
		for (Object value : type.getEnumConstants()) values.put(((Enum<?>) value).name().toLowerCase(Locale.ROOT), value);
		return values;
	}

	@SuppressWarnings({"unchecked", "rawtypes"})
	private static Object constant(ClassLoader cl, String type, String name) throws ClassNotFoundException {
		return Enum.valueOf((Class<? extends Enum>) Class.forName(type, true, cl), name);
	}

	private static void fail(Throwable t) {
		failed = true;
		System.out.println("[mcopt] shade dh: could not switch Distant Horizons' settings (" + t + "); its own settings stay");
	}
}
