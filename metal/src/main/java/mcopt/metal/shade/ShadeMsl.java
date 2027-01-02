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
package mcopt.metal.shade;

import java.io.IOException;
import java.io.InputStream;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Objects;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import mcopt.metal.MetalShaderRegistry;
import mcopt.metal.shade.dh.ShadeDh;
import mcopt.metal.shade.water.ShadeWater;
import mcopt.metal.shade.weather.ShadeWeather;

/**
 * The shaded MSL, assembled from resources/mcopt/shade the same way for the game and for validation tools (mslcheck):
 * every shaded stage is "#define MCOPT_SHADE" + shade_common.metal + the stage's own source (MetalPipeline prepends the
 * MCOPT_SLOT_* uniform slot defines in front of that). Registered by pipeline name in MetalShaderRegistry:
 * <ul>
 * <li>(up to 1.1) sodium:pipeline/{solid,cutout,translucent}_terrain: Sodium's terrain with per-pixel lighting. Since the
 * mcopt 0.3 port the terrain is mcopt's own renderer's (own/terrain.metal), shaded through {@link #ownPrefix}.</li>
 * <li>minecraft:pipeline/sky: the atmosphere (sky.vs.metal, sky.fs.metal).</li>
 * <li>minecraft:pipeline/celestial: vanilla's sun quad dropped, moon kept (celestial.vs.metal); a kept sun in HDR (celestial.fs.metal).</li>
 * <li>minecraft:pipeline/sunrise_sunset: dropped in the overworld (sunrise_sunset.vs.metal).</li>
 * <li>minecraft:pipeline/sky_occluder (26.4): dropped; the atmosphere draws the sky below the horizon (sky_occluder.vs.metal).</li>
 * <li>minecraft:pipeline/clouds, flat_clouds: lit clouds (clouds.fs.metal).</li>
 * <li>minecraft:pipeline/weather: rain and snow re-lit (weather.metal, patched into the generated fragment).</li>
 * <li>minecraft:pipeline/stars: vanilla's star quads dropped when the sky draws M2's procedural stars (stars.vs.metal).</li>
 * </ul>
 * M2 (mcopt.shade.hdr): the prelude is shade_look.metal + shade_common.metal + shade_m2.metal, and every pipeline that draws
 * into the HDR world target gets an RGBA16Float variant through {@link #formatAdapter}: the stages above are compiled with
 * "#define MCOPT_HDR" (pre-exposed radiance out), the game's own fragments convert their display-referred result with
 * shadeLdrToHdr ({@link #hdrFragment}).
 */
public final class ShadeMsl {
	/** Must match SHADE_LUT_W / SHADE_LUT_H in shade_common.metal. */
	public static final int LUT_WIDTH = 128, LUT_HEIGHT = 80;
	public static final String SKY = "minecraft:pipeline/sky_disc" /* (26.3: sky) */, CELESTIAL = "minecraft:pipeline/celestial", SUNRISE = "minecraft:pipeline/sunrise_sunset",
		OCCLUDER = "minecraft:pipeline/sky_occluder"; // (26.4)
	/**
	 * The terrain pipelines registered with shading: none since the mcopt 0.3 port (v12). Up to 1.1 these were Sodium's
	 * (sodium:pipeline/{solid,cutout,translucent}_terrain, shaded through sodium_terrain.{vs,fs}.metal); mcopt 0.3 draws terrain
	 * with its own renderer (mcopt.metal.own), which gets the shading through {@link #ownPrefix} instead.
	 */
	public static final List<String> TERRAIN = List.of();

	// (26.4: rain and snow draw as a particle variant, lightning (and the dragon's rays) as the additive visual effect, in quads)
	public static final String WEATHER = "minecraft:pipeline/particles_weather", STARS = "minecraft:pipeline/stars", LIGHTNING = "minecraft:pipeline/additive_visual_effect__quads"; // (the postfix comes with its own "_")
	/** M3 (mcopt.shade.dims): the End sky box (end_sky.{vs,fs}.metal). */
	public static final String END_SKY = "minecraft:pipeline/end_sky";
	public static final List<String> CLOUDS = List.of("minecraft:pipeline/clouds", "minecraft:pipeline/clouds_flat"); // (26.3: flat_clouds)

	private static volatile String prelude, look, skyVertex, skyFragment, celestialVertex, celestialFragment, sunriseVertex, occluderVertex, starsVertex, cloudFragment, endSkyVertex, endSkyFragment;

	private ShadeMsl() {
	}

	public static String resource(String name) {
		try (InputStream in = ShadeMsl.class.getResourceAsStream("/mcopt/shade/" + name)) {
			return new String(Objects.requireNonNull(in, name).readAllBytes(), StandardCharsets.UTF_8);
		} catch (IOException e) {
			throw new UncheckedIOException(e);
		}
	}

	/**
	 * "#define MCOPT_SHADE", shade_look.metal (M2 art layer, display transform), shade_common.metal (M1), shade_clouds.metal
	 * (M3: what shaders read of the volumetric clouds), shade_m2.metal (M2 shading), shade_dims.metal (M3 sky / dimensions),
	 * the dynamic-lights module (M3, empty when off) and shade_dynlight.metal (M3: the dynamic-lights seam): what goes in front
	 * of every shaded stage.
	 */
	/**
	 * FT1.3 (Gael: far terrain at the sunset horizon dotted and oddly white): mcopt.shade.hazeEdge (true) = the final pass's
	 * haze from the 2x2 depth texels along silhouettes (not the nearest: a rim of dots against the resolved image);
	 * mcopt.shade.hazeMieG (0.5; 0.76 = M3.4) = the haze's forward lobe toward the sun (0.76 washed far terrain out to cream).
	 */
	static final String HAZE_DEFINES = (Boolean.parseBoolean(System.getProperty("mcopt.shade.hazeEdge", "true")) ? "#define SHADE_HAZE_EDGE 1\n" : "")
		+ "#define SHADE_HAZE_MIE_G " + Math.clamp(Float.parseFloat(System.getProperty("mcopt.shade.hazeMieG", "0.5")), 0f, 0.95f) + "\n"
		// (FT2.8, audit idx 96) the PCSS disc rotated per frame under TAA (-Dmcopt.shade.pcssNoise=true). Off by default: at still poses
		// it made leaves and canopy silhouettes shimmer frame to frame (pcss28-*: p4 pixels off by > 8 levels 0.08 % -> 1.23 %); FT2.7's
		// fixed pattern keeps them still
		+ (mcopt.metal.shade.taa.TaaConfig.ENABLED && Boolean.getBoolean("mcopt.shade.pcssNoise") ? "#define SHADE_PCSS_TAA 1\n" : "")
		// (FT2.8, audit idx 82) the terrain's RGSS taps only where they count (mcopt.shade.rgssGate; false = Sodium's 5 taps everywhere)
		+ (Boolean.parseBoolean(System.getProperty("mcopt.shade.rgssGate", "true")) ? "#define SHADE_RGSS_GATE 1\n" : "")
		// (v12) own terrain's RGSS as 1.1's: 4 taps at the nearest whole mip, not own's 8 across two (lake spin -0.3 ms, flight -0.5 ms;
		// shots within 0.7-1.6 of 255); -Dmcopt.shade.rgssOne=false = own's two-level blend
		+ (!"false".equals(System.getProperty("mcopt.shade.rgssOne")) ? "#define SHADE_RGSS_ONE 1\n" : "");

	public static String prelude() {
		if (prelude == null) {
			prelude = "#define MCOPT_SHADE\n" + HAZE_DEFINES + resource("shade_look.metal") + "\n" + resource("shade_common.metal") + "\n" + resource("shade_clouds.metal") + "\n"
				+ resource("shade_m2.metal") + "\n"
				+ resource("shade_dims.metal") + "\n" // M3 sky / dimensions (skydims)
				+ mcopt.metal.shade.light.DynLightMsl.prelude() // M3 dynamic lights (empty when off)
				+ resource("shade_dynlight.metal") + "\n"
				+ resource("shade_edges.metal") + "\n"; // (realistic) soft block edges, from the dynamic lights' occupancy
		}
		return prelude;
	}

	/** Only the inverse display transform and ShadeLook are needed by the in-pass DH composite. */
	public static String dhComposite() {
		return look() + resource("dh_composite.fs.metal");
	}

	/** DH has no ShadeWaterParams block. Match near water's tuning at shader registration without another binding. */
	public static String dhWaterDefines() {
		return "#define SHADE_DH_TRANSLUCENT\n"
			+ "#define SHADE_DH_SWELL_MASK " + Live.f("mcopt.shade.water.swellMask", 0.45f, 0f, 1f) + "\n"
			+ "#define SHADE_DH_SWELL_FRESNEL " + Live.f("mcopt.shade.water.swellFresnel", 1f, 0f, 1f) + "\n"
			+ "#define SHADE_DH_GLINT_SHARP " + Live.f("mcopt.shade.water.glintSharp", 0.3f, 0.1f, 2f) + "\n"
			+ (ShadeWater.GLINT_GRAZE ? "#define SHADE_WATER_GLINT_GRAZE\n" : "")
			+ (ShadeWater.EDGE_REFL ? "#define SHADE_WATER_EDGE_REFL\n" : "");
	}

	/**
	 * mcopt 0.3 port: what goes in front of mcopt's own terrain library (own/terrain.metal, through ShadeTerrain.prefix):
	 * MCOPT_SHADE (its fragment stages' slots kept clear of the shade globals, the shading varyings, the lightmap per pixel) and
	 * shade_look.metal (own_fs's SHADE_OWN_HDR conversion, the vanilla-look fallback). The shading itself is in a library of its
	 * own per variant: {@link #ownFragmentSource}.
	 */
	public static String ownPrefix() {
		// (1.2.8) the coloured light module: own_vs evaluates it per vertex (colorlight.metal)
		return "#define MCOPT_SHADE\n" + look()
			+ (mcopt.metal.shade.light.DynLightMsl.COLOR ? "#define SHADE_COLOR_LIGHT\n" + resource("colorlight.metal") + "\n" : "");
	}

	/**
	 * mcopt 0.3 port: the library with the terrain's shaded fragment stage (terrain_own.metal shade_own_fs) for own's opaque
	 * layers or its translucent one, for lean variant leanBits (ShadeLean's tag bits, unshifted), assembled as terrain() and
	 * the format adapter built Sodium's terrain stages up to 1.1: MCOPT_HDR (the world target is HDR), the lean defines, the
	 * prelude, the weather module (its translucent form for the translucent layer), the water module (translucent layer only,
	 * mcopt.shade.water), the stage.
	 */
	/** Own-terrain-only variant bit: no PBR instructions/registers at all without a loaded material pack. */
	public static final int PBR_MATERIALS = 1 << 8;
	/**
	 * Own-terrain-only variant bit (experimental path-traced GI): MCOPT_GI, the receiver guides (ptgi_guides.metal) and the code
	 * the shared shaders keep under that define. Without the bit the source is exactly the one without path tracing.
	 */
	public static final int GI = 1 << 9;
	/** Own opaque stage only. Leave the AO read and its register cost out of the default pipeline. */
	public static final int AO = 1 << 10;
	/** Opaque raster only. SSGI shares the AO projection and can run with or without AO. */
	public static final int SSGI = 1 << 11;
	/**
	 * (realistic) Own-terrain opaque-only variant bit, with PBR_MATERIALS: parallax occlusion mapping compiled in (SHADE_POM), only
	 * while it is on (ShadePbr.pomActive). Its code alone weighed on every opaque pixel even with POM off (registers): 0.9 ms at
	 * ultra, 3024x1964, M4 Pro, 0.8 of it in the part of the frame that doesn't shrink with the render scale (docs/dev/REALISTIC.md).
	 */
	public static final int PBR_POM = 1 << 12;
	/**
	 * Own translucent stage only: the stars' share in the water's mirror (mcopt.shade.water.starRefl below 100), only while
	 * there are stars (ShadeWater.starsNow). Skipped by a uniform, that code still cost 1.6 ms over a sea by day (docs/dev/WATER.md).
	 */
	public static final int WATER_STARS = 1 << 13;
	/** Both terrain stages. The grid size stays live in ShadeFrame. */
	public static final int SHADOW_PIXEL = 1 << 14;
	/** Translucent only. An idle or disabled wake must not cost water fragments registers or a texture. */
	public static final int WATER_WAKE = 1 << 15;

	/**
	 * (1.2.9, issue #68: water settings that are off must cost nothing) Own-terrain translucent-only variant bits from WOFF_SHIFT up
	 * (ShadeLean.waterOff: the water settings the player turned off, the camera above water): each compiles its water code out
	 * (water.metal SHADE_WOFF_*), so a disabled feature no longer weighs on every water pixel (the water shader is register-bound:
	 * code that a uniform skips is still paid). Each define leaves the image exactly as the setting at 0 drew it.
	 */
	public static final int WOFF_SHIFT = 20, WOFF_SSR = 1, WOFF_REFL = 2, WOFF_SWELL = 4, WOFF_CAUSTICS = 8, WOFF_FOAM = 16, WOFF_PANO = 32,
		WOFF_WSHADOW = 64, WOFF_RTR = 128, WOFF_GLINT = 256, WOFF_FAST = 512, WOFF_BITS = 10, WOFF_ALL = (1 << WOFF_BITS) - 1;
	private static final String[] WOFF_NAMES = {"SSR", "REFL", "SWELL", "CAUSTICS", "FOAM", "PANO", "WSHADOW", "RTR", "GLINT", "FAST"};

	static String waterOffDefines(int w) {
		StringBuilder b = new StringBuilder();
		for (int i = 0; i < WOFF_BITS; i++) if ((w & 1 << i) != 0) b.append("#define SHADE_WOFF_").append(WOFF_NAMES[i]).append(" 1\n");
		return b.toString();
	}

	public static String ownFragmentSource(boolean translucent, int leanBits) {
		return ownFragmentSource(translucent, leanBits, false);
	}

	/**
	 * waterSeams: own's translucent layer holds lakes merged into rectangles and their seams (OwnWaterMerge): the translucent stage
	 * then knows a seam's mark and maps the stand-in's sprite by the block (SHADE_WATER_SEAMS).
	 */
	public static String ownFragmentSource(boolean translucent, int leanBits, boolean waterSeams) {
		return ownFragmentSource(translucent, leanBits, waterSeams, ShadeQuality.current());
	}

	public static String ownFragmentSource(boolean translucent, int leanBits, boolean waterSeams, ShadeQuality quality) {
		boolean gi = (leanBits & GI) != 0;
		// (2.1) labPBR screen-space reflections (pbr_ssr.metal): the opaque layers' PBR variants only (the translucent stage is
		// register-bound by the water; its materials keep the sky and the cave fill). Never with path-traced GI: the traced
		// scene's variant has the traced mirror instead, so the SSR switches itself off while a traced scene runs.
		boolean pbrSsr = (leanBits & PBR_MATERIALS) != 0 && !translucent && !gi && ShadeConfig.HDR && ShadePbr.SSR;
		return (gi ? GI_DEFINE : "") + (ShadeConfig.HDR ? "#define MCOPT_HDR\n" : "") + (OWN_NONCE != null ? "#define SHADE_OWN_NONCE " + OWN_NONCE + "\n" : "")
			+ (!translucent && !gi && ShadeConfig.HDR && (leanBits & AO) != 0 ? "#define SHADE_AO\n" : "")
			+ (!translucent && !gi && ShadeConfig.HDR && (leanBits & AO) != 0 && (leanBits & SSGI) != 0 ? "#define SHADE_SSGI\n" : "")
			+ ((leanBits & PBR_MATERIALS) != 0 ? "#define SHADE_PBR\n" : "") + (pbrSsr ? ShadePbr.ssrDefines(quality.tier()) : "")
			+ ((leanBits & PBR_MATERIALS) != 0 && (leanBits & PBR_POM) != 0 && !translucent ? "#define SHADE_POM\n" : "")
			+ ((leanBits & SHADOW_PIXEL) != 0 ? "#define SHADE_SHADOW_PIXEL\n" : "")
			+ leanDefines((leanBits & 255) << LEAN_SHIFT) + LEAN_TEST
			+ (translucent ? "#define SHADE_OWN_TRANSLUCENT\n" + waterOffDefines(leanBits >>> WOFF_SHIFT) : "")
			+ (translucent && (leanBits & WATER_STARS) != 0 ? "#define SHADE_WATER_STARS 1\n" : "")
			+ (translucent && (leanBits & WATER_WAKE) != 0 ? mcopt.metal.shade.water.WaterWake.prelude() : "")
			+ (translucent && waterSeams && ShadeWater.MODULE ? "#define SHADE_WATER_SEAMS 1\n" : "")
			// (1.2.8) the opaque layers' caustics seen from under water (the water module's parameters are bound to every encoder)
			+ (!translucent && ShadeWater.MODULE && ShadeWater.CAUSTICS ? "#define SHADE_UW_CAUSTICS\n" : "")
			+ prelude() + (gi ? resource("ptgi_guides.metal") + "\n" : "") + ShadeWeather.prelude(translucent, quality.tier())
			+ (translucent && ShadeWater.MODULE ? ShadeWater.prelude(quality.steps(), quality.quad(), quality.bakeSize(), quality.exactBudget()) : "") + (pbrSsr ? resource("pbr_ssr.metal") : "") + resource("terrain_own.metal");
	}

	/**
	 * -Dmcopt.shade.terrain.nonce=N (dev only, an integer): own terrain's shaded stages get code of their own (a test no pixel
	 * passes), so Metal's cache has none of their pipelines: the first launch after an install or an OS update, on demand.
	 */
	private static final Integer OWN_NONCE = Integer.getInteger("mcopt.shade.terrain.nonce");

	/** In front of every source compiled for path-traced GI: turns on the shared shaders' MCOPT_GI blocks. */
	public static final String GI_DEFINE = "#define MCOPT_GI\n";

	/** shade_look.metal alone (self-contained): what the game's own fragments need for shadeLdrToHdr. */
	public static String look() {
		if (look == null) look = resource("shade_look.metal") + "\n";
		return look;
	}

	/** The post chain's library (ShadePost): the prelude + shade_post.metal. */
	public static String post() {
		return prelude() + resource("shade_post.metal");
	}

	/**
	 * A Sodium terrain stage (the source MetalPipeline would compile: built-in MSL, with its defines) with shading. The
	 * translucent fragment (the only stage with "#define ALPHA_CUTOUT 0.01" and a fragment entry) also gets the water
	 * module (ShadeWater.prelude: SHADE_WATER and water.metal) unless mcopt.shade.water=false.
	 */
	public static String terrain(String source) {
		return terrain(source, ShadeWater.MODULE);
	}

	/** terrain(source) with the water module forced on or off (validation tools build both). */
	public static String terrain(String source, boolean water) {
		// M3 weather (ShadeWeather.prelude: wet surfaces, puddles, ripples, shadow tint) goes in front of every terrain fragment,
		// before the water module (whose surface uses its ripples)
		String weather = source.contains("fragment main0_out main0(") ? ShadeWeather.prelude(source.startsWith(TRANSLUCENT_DEFINE)) : "";
		String lean = source.contains("fragment main0_out main0(") ? LEAN_TEST : "";
		if (water && source.startsWith(TRANSLUCENT_DEFINE) && source.contains("fragment main0_out main0(")) return lean + prelude() + weather
			+ (ShadeWater.starReflCode() != 0 ? "#define SHADE_WATER_STARS 1\n" : "") + ShadeWater.prelude() + source;
		return lean + prelude() + weather + source;
	}

	private static final String TRANSLUCENT_DEFINE = "#define ALPHA_CUTOUT 0.01";
	/**
	 * M3.1 lean terrain tags (ShadeLean) on the HDR world format, bits 17-19 (the lit hand's tag is bit 16, on RGBA8): the Sodium
	 * terrain's variant for a tag compiles that code out (sodium_terrain.fs.metal SHADE_LEAN_*); other pipelines drop the bits.
	 */
	public static final int LEAN_SHIFT = mcopt.metal.MetalHooks.TAG_SHIFT + 1, LEAN_OW = 1, LEAN_DRY = 2, LEAN_NODL = 4, LEAN_NOAURORA = 8,
		LEAN_NETHER = 16, // M3.3 (dims): the Nether's terrain variant (SHADE_LEAN_NETHER), mcopt.shade.dims.netherLean
		// 2026-10-08 (translucent terrain only): ABOVE = the camera is not under water (SHADE_LEAN_ABOVE: the surface seen from
		// below is compiled out); DEV = ShadeLean.DEV_DEFINES (-Dmcopt.shade.leanDev, in-session A/B of compile-time variants)
		// (FT2.11, translucent terrain, overworld) NOFALLS = no moving water near the camera (WaterFlowScan): the moving water's look is
		// compiled out (SHADE_LEAN_NOFALLS: the water shader is bound by registers and that code cost ~0.2 ms where it never ran)
		LEAN_ABOVE = 32, LEAN_DEV = 64, LEAN_NOFALLS = 128, LEAN_WATER = LEAN_ABOVE | LEAN_DEV | LEAN_NOFALLS,
		LEAN_TERRAIN = LEAN_OW | LEAN_DRY | LEAN_NODL | LEAN_NETHER, LEAN_MASK = 255 << LEAN_SHIFT;

	static final String TRANSLUCENT_TERRAIN = "sodium:pipeline/translucent_terrain";

	static boolean leanTerrain(String pipelineName) {
		return pipelineName.startsWith("sodium:pipeline/") && pipelineName.endsWith("_terrain");
	}

	static String leanDefines(int format) {
		int t = (format & LEAN_MASK) >>> LEAN_SHIFT;
		return ((t & LEAN_OW) != 0 ? "#define SHADE_LEAN_OW\n" : "") + ((t & LEAN_DRY) != 0 ? "#define SHADE_LEAN_DRY\n" : "")
			+ ((t & LEAN_NODL) != 0 ? "#define SHADE_LEAN_NODL\n" : "") + ((t & LEAN_NOAURORA) != 0 ? "#define SHADE_LEAN_NOAURORA\n" : "")
			+ ((t & LEAN_NETHER) != 0 ? "#define SHADE_LEAN_NETHER\n" : "") + ((t & LEAN_ABOVE) != 0 ? "#define SHADE_LEAN_ABOVE\n" : "")
			+ ((t & LEAN_NOFALLS) != 0 ? "#define SHADE_LEAN_NOFALLS\n" : "")
			+ ((t & LEAN_DEV) != 0 ? ShadeLean.DEV_DEFINES : "");
	}
	/** M3.1 experiment (-Dmcopt.shade.leanTest=ow,dry,nodl): those lean defines in every terrain fragment, always. */
	private static final String LEAN_TEST = leanTest(System.getProperty("mcopt.shade.leanTest", ""));

	private static String leanTest(String v) {
		StringBuilder b = new StringBuilder();
		for (String t : v.split(",")) {
			switch (t.trim()) {
				case "ow" -> b.append("#define SHADE_LEAN_OW\n");
				case "dry" -> b.append("#define SHADE_LEAN_DRY\n");
				case "nodl" -> b.append("#define SHADE_LEAN_NODL\n");
				default -> { }
			}
		}
		return b.toString();
	}

	/** One of the sky pipelines' replacement stages (the vanilla uniform blocks come with them). */
	public static String skyStage(String file) {
		return prelude() + resource("vanilla_uniforms.metal") + "\n" + resource(file);
	}

	/** The sky-view LUT pass (compiled natively by mcshade.m). */
	public static String lut() {
		return resource("shade_look.metal") + "\n" + resource("shade_common.metal") + "\n" + resource("sky_lut.metal");
	}

	private static final String WEATHER_SIGNATURE = "fragment main0_out main0(main0_in in [[stage_in]]";
	private static final String WEATHER_RESULT = "out.fragColor = calculateFinalColor(";
	// Locations 0..3 carry vanilla fog distances, texture coordinates and colour. Block light and type are per column.
	private static final String WEATHER_COLUMN = "\n    float2 mcoptWeatherColumn [[user(locn4), flat]];\n";

	/**
	 * minecraft:pipeline/weather (fragment): vanilla's generated rain and snow shader, with its result re-lit at the end
	 * (shadeWeather in weather.metal: grey-white streaks in the light the terrain gets, through the same tone curve, instead
	 * of vanilla's saturated blue). A textual patch of the generated source, since its texture slots are numbered by the
	 * game; if the source doesn't have the expected shape, it's left as it is.
	 */
	public static String weather(String generated) {
		int at = generated.indexOf(WEATHER_RESULT);
		// (26.4) SPIRV-Cross assigns calculateFinalColor(...) to a temp before "out.fragColor = _N;".
		if (at < 0) at = generated.lastIndexOf("out.fragColor = ");
		if (!generated.contains(WEATHER_SIGNATURE) || at < 0) return generated;
		int end = generated.indexOf(';', at) + 1;
		if (end == 0) return generated;
		boolean m3 = ShadeWeather.MODULE && !generated.contains("[[position]]") && !generated.contains("user(locn4)");
		String call = m3 ? "shadeWeather3(out.fragColor, mcoptFragCoord, mcoptShadeFrame, mcoptShadeLook, mcoptShadeGpu, mcoptSkyLut, mcoptSkyLutSmplr, in.mcoptWeatherColumn)"
			: "shadeWeather(out.fragColor, mcoptShadeFrame, mcoptShadeLook, mcoptShadeGpu)";
		String patched = generated.substring(0, end) + "\n    out.fragColor = " + call + ";"
			+ (m3 ? "\n    if (out.fragColor.a <= 0.0) discard_fragment();" : "") + generated.substring(end);
		if (m3) patched = patched.replaceFirst("struct main0_in\\s*\\{", "$0" + WEATHER_COLUMN);
		patched = patched.replace(WEATHER_SIGNATURE, WEATHER_SIGNATURE
			+ ", constant ShadeFrame& mcoptShadeFrame [[buffer(16)]], constant ShadeLook& mcoptShadeLook [[buffer(17)]], constant ShadeGpu& mcoptShadeGpu [[buffer(18)]]"
			+ (m3 ? ", float4 mcoptFragCoord [[position]], texture2d<half> mcoptSkyLut [[texture(17)]], sampler mcoptSkyLutSmplr [[sampler(13)]]" : ""));
		return prelude() + (m3 ? "#define SHADE_WEATHER\n" + (ShadeWeather.LITE ? "#define SHADE_WX_LITE\n" : "") : "") + resource("weather.metal") + "\n" + patched;
	}

	private static final String VERTEX_SIGNATURE = "vertex main0_out main0(main0_in in [[stage_in]]";
	private static final String VERTEX_BODY = "main0_out out = {};";

	/**
	 * Minecraft 26.3 gives rain columns U endpoints 0 and 1, while snow adds a scrolling offset. Identify them here,
	 * before interpolation, so snow keeps its own lighting and visibility even across a biome border. A live slant of
	 * zero leaves the positions untouched. The original UV2 still feeds vanilla's lightmap.
	 */
	public static String weatherVertex(String generated) {
		if (!ShadeWeather.MODULE || !generated.contains(VERTEX_SIGNATURE) || !generated.contains(VERTEX_BODY)
			|| !generated.contains("in.Position") || generated.contains("user(locn4)")) return generated;
		String block = generated.contains("in.UV2") ? "saturate(float(in.UV2.x) / 240.0)" : "0.0";
		String snow = generated.contains("in.UV0") ? "float(in.UV0.x != 0.0 && in.UV0.x != 1.0)" : "-1.0";
		String patched = generated.replaceFirst("struct main0_out\\s*\\{", "$0" + WEATHER_COLUMN)
			.replace(VERTEX_BODY, VERTEX_BODY + "\n    out.mcoptWeatherColumn = float2(" + block + ", " + snow + ");"
				+ "\n    in.Position = shadeRainSlant(in.Position, mcoptShadeLook);")
			.replace(VERTEX_SIGNATURE, VERTEX_SIGNATURE + ", constant ShadeLook& mcoptShadeLook [[buffer(17)]]");
		return prelude() + resource("weather.metal") + "\n" + patched;
	}

	private static final String LIGHTNING_RESULT = "out.fragColor = calculateFinalColor(";

	/**
	 * minecraft:pipeline/lightning (fragment, M3 weather): the bolt is light, not paint. In the HDR world target its colour is
	 * written as bright pre-exposed radiance (about 10x the display white), so bloom makes it glow; in RGBA8 it stays as it was.
	 */
	public static String lightning(String generated) {
		int at = generated.indexOf(LIGHTNING_RESULT);
		if (!ShadeWeather.MODULE || !ShadeWeather.LIGHTNING || !generated.contains(FRAGMENT_ENTRY) || at < 0) return generated;
		int end = generated.indexOf(';', at) + 1;
		String patched = generated.substring(0, end)
			+ "\n#ifdef MCOPT_HDR\n    out.fragColor.rgb = min(out.fragColor.rgb * float3(30.0, 33.0, 40.0), float3(6.0e4));\n#endif" + generated.substring(end);
		return patched;
	}

	private static final String FRAGMENT_ENTRY = "fragment main0_out main0(";
	private static final Pattern COLOR0 = Pattern.compile("(?:float4|half4)\\s+(\\w+)\\s*\\[\\[color\\(0\\)\\]\\]");

	/**
	 * A game fragment stage (SPIRV-Cross output) for the HDR world target: its color(0) result, display-referred sRGB as it
	 * would have stored into RGBA8, goes through shadeLdrToHdr (ShadeLook at buffer(17)) before each return, so vanilla-lit
	 * entities, particles, block outlines... land in the HDR image at the value the tone map turns back into the same colour.
	 * Stages of another shape (no color output, a void entry) are returned unchanged.
	 */
	public static String hdrFragment(String msl) {
		int sig = msl.indexOf(FRAGMENT_ENTRY);
		if (sig < 0) return msl;
		Matcher m = COLOR0.matcher(msl);
		if (!m.find() || m.start() > sig) return msl;
		String member = m.group(1);
		int open = sig + FRAGMENT_ENTRY.length() - 1, depth = 0, close = -1;
		for (int i = open; i < msl.length(); i++) {
			char c = msl.charAt(i);
			if (c == '(') depth++;
			else if (c == ')' && --depth == 0) {
				close = i;
				break;
			}
		}
		if (close < 0) return msl;
		String head = msl.substring(0, close) + ", constant ShadeLook& mcoptShadeLook [[buffer(17)]]";
		String body = msl.substring(close).replace("return out;", "{ out." + member + " = shadeLdrToHdr(out." + member + ", mcoptShadeLook); return out; }");
		return look() + head + body;
	}

	/** Whether colorFormats are the lit hand's tagged RGBA8 (ShadeEntity.HAND_FORMAT). */
	static boolean handTarget(int[] colorFormats) {
		return colorFormats.length == 1 && colorFormats[0] == ShadeEntity.HAND_FORMAT;
	}

	/** Whether colorFormats are the hand's tagged HDR format in the scene (ShadeEntity.HAND_SCENE_FORMAT, mcopt.shade.handInScene). */
	static boolean handSceneTarget(int[] colorFormats) {
		return colorFormats.length == 1 && (colorFormats[0] == ShadeEntity.handSceneFormat(ShadeRender.RGBA16F)
			|| colorFormats[0] == ShadeEntity.handSceneFormat(ShadeRender.RG11B10F));
	}

	/** The particle mask follows the scene and any GI guides. Keep their indices unchanged. */
	static int[] withParticleMask(int[] formats) {
		int[] masked = java.util.Arrays.copyOf(formats, formats.length + 1);
		masked[formats.length] = ShadeRender.R8;
		return masked;
	}

	public static boolean particleFormats(int[] formats) {
		return (formats.length == 2 || formats.length == 5 && ShadeExperimental.PTGI && ShadePixelGi.captureFormats(formats))
			&& formats[formats.length - 1] == ShadeRender.R8 && hdrFormat(formats[0]);
	}

	// A queued pipeline may still target the previous preset's format after Apply.
	private static boolean hdrFormat(int tagged) {
		int format = tagged & ~LEAN_MASK;
		return format == ShadeRender.RGBA16F || format == ShadeRender.RG11B10F;
	}

	private static final String PARTICLE_OUTPUT = "// mcopt: particle coverage\n";

	/** Only enable writes on a successfully patched stage, including when entity lighting is off. */
	public static boolean writesParticleMask(String source) {
		return source.startsWith(PARTICLE_OUTPUT);
	}

	public static boolean particlePipeline(String name) {
		return ShadeEntity.PIPELINES.getOrDefault(name, -1) == 2;
	}

	// Patch the final HDR stage so both the lit and vanilla paths keep their own cutout and alpha.
	// The render target takes the maximum across overlapping particles, independently of the scene blend.
	static String particleFragment(String name, String msl, int slot) {
		if (!particlePipeline(name)) return msl;
		int out = msl.indexOf("struct main0_out");
		int end = out < 0 ? -1 : msl.indexOf("};", out);
		int entry = msl.indexOf(FRAGMENT_ENTRY);
		if (end < 0 || entry < end || msl.indexOf("return out;", entry) < 0) return msl;
		Matcher color = COLOR0.matcher(msl).region(out, end);
		if (!color.find() || msl.substring(out, end).contains("[[color(" + slot + ")]]")) return msl;
		String coverage = name.equals("minecraft:pipeline/particles_opaque") ? "1.0h" : "half(out." + color.group(1) + ".a)";
		return PARTICLE_OUTPUT + msl.substring(0, end) + "    half mcoptParticle [[color(" + slot + ")]];\n"
			+ msl.substring(end, entry) + msl.substring(entry).replace("return out;", "{ out.mcoptParticle = " + coverage + "; return out; }");
	}

	/** Whether colorFormats are an HDR world target's (scene, optional guides and particle mask). */
	static boolean hdrTarget(int[] colorFormats) {
		if (colorFormats.length != 1 && !particleFormats(colorFormats) && !(ShadeExperimental.PTGI && ShadePixelGi.captureFormats(colorFormats))) return false;
		return hdrFormat(colorFormats[0]);
	}

	/** MetalShaderRegistry's format adapter for the HDR world target (see the class comment). */
	static final MetalShaderRegistry.FormatAdapter FORMAT_ADAPTER = new MetalShaderRegistry.FormatAdapter() {
		@Override
		public String vertex(String pipelineName, String msl, boolean registry, int[] colorFormats) {
			ShadeEntity.beginVariant(); // M3: this variant's fragment follows its own vertex stage (MetalPipeline.variant)
			if (handTarget(colorFormats)) { // M3: the lit first-person hand (ShadeEntity.HAND)
				String lit = registry ? null : ShadeEntity.vertex(pipelineName, msl);
				return lit != null ? lit : msl;
			}
			if (handSceneTarget(colorFormats)) { // the hand in the HDR scene (mcopt.shade.handInScene): lit as the hand, kept in HDR
				if (registry) return "#define MCOPT_HDR\n" + msl;
				String lit = ShadeEntity.vertex(pipelineName, msl);
				return lit != null ? lit : msl;
			}
			if (!hdrTarget(colorFormats)) return msl;
			if (registry) return "#define MCOPT_HDR\n" + msl;
			// (M3: vanilla's blob shadow is left out per piece on the CPU where real entity shadows replace it:
			// EntityCasters.dropBlob, EntityBlobShadowMixin)
			// M3: the game's own world stages (entities, items, block entities, particles) take the dynamic lights in their lightmap
			// (DynLightMsl, per vertex: the game's colour keeps them where ShadeEntity does not shade, outside the overworld and
			// in the pipelines it leaves alone: glint, text, leash...), then ShadeEntity's per-pixel lighting (overworld)
			String dyn = mcopt.metal.shade.light.DynLightMsl.patchVertex(pipelineName, msl);
			String lit = ShadeEntity.vertex(pipelineName, dyn); // M3: entities, items, moving blocks, particles lit by shade
			return lit != null ? lit : dyn;
		}

		@Override
		public String fragment(String pipelineName, String msl, boolean registry, int[] colorFormats) {
			if (colorFormats.length == 2 && ShadeDh.writesAo(pipelineName, registry, colorFormats))
				return "#define SHADE_AO\n" + (colorFormats[1] == ShadeDh.SSGI_DEPTH ? "#define SHADE_SSGI\n" : "") + msl;
			if (registry && ShadeDh.WATER.equals(pipelineName) && (colorFormats[0] & ShadeDh.STARS) != 0) return "#define SHADE_WATER_STARS 1\n" + msl;
			if (handTarget(colorFormats)) {
				String lit = registry ? null : ShadeEntity.fragment(pipelineName, msl, true, false);
				return lit != null ? lit : msl;
			}
			if (handSceneTarget(colorFormats)) {
				if (registry) return "#define MCOPT_HDR\n" + msl;
				String lit = ShadeEntity.sceneHandFragment(pipelineName, msl);
				return lit != null ? lit : hdrFragment(msl); // (glint and the rest: vanilla's colour as scene radiance)
			}
			if (!hdrTarget(colorFormats)) return msl;
			if (registry) return "#define MCOPT_HDR\n" + leanDefines(colorFormats[0]) + msl; // (M3.1 lean terrain tags: canonical keeps them only for the terrain)
			String lit = ShadeEntity.fragment(pipelineName, msl, false, ShadeExperimental.PTGI && ShadePixelGi.captureFormats(colorFormats));
			String hdr = lit != null ? lit : ShadeEntity.glow(pipelineName, ShadeBeacon.fragment(pipelineName, msl));
			return particleFormats(colorFormats) ? particleFragment(pipelineName, hdr, colorFormats.length - 1) : hdr;
		}

		@Override
		public @org.jspecify.annotations.Nullable String plainFragment(String msl, int[] colorFormats) {
			return handTarget(colorFormats) ? msl : handSceneTarget(colorFormats) || hdrTarget(colorFormats) ? hdrFragment(msl) : null;
		}

		@Override
		public int[] canonical(String pipelineName, int[] colorFormats) {
			// M3.1: the lean tags only mean something to the Sodium terrain; any other pipeline keeps one HDR variant
			if (!hdrTarget(colorFormats) || (colorFormats[0] & LEAN_MASK) == 0) return colorFormats;
			// the terrain keeps its three bits, the sky its aurora bit (M3.1 aurora lean), any other pipeline none
			int keep = leanTerrain(pipelineName) ? LEAN_TERRAIN | (TRANSLUCENT_TERRAIN.equals(pipelineName) ? LEAN_WATER : 0)
				: SKY.equals(pipelineName) ? LEAN_NOAURORA : 0;
			int f = colorFormats[0] & ~LEAN_MASK | colorFormats[0] & keep << LEAN_SHIFT;
			if (f == colorFormats[0]) return colorFormats;
			int[] formats = colorFormats.clone();
			formats[0] = f;
			return formats;
		}
	};

	/**
	 * Which pipelines get their HDR variant built as soon as they compile (on the frontend's compile worker), so the first
	 * world frame that uses one doesn't compile it on the render thread: everything but the GUI and full-screen game passes.
	 */
	static int @org.jspecify.annotations.Nullable [] @org.jspecify.annotations.Nullable [] prewarm(String name) {
		int[][] sets = prewarmWorld(name);
		if (sets == null) return null;
		boolean capture = ShadeExperimental.PTGI && (ShadePathGi.running() || GiWarmUp.prewarmCapture());
		boolean mask = mcopt.metal.shade.taa.TaaConfig.particleMask();
		if (!capture && !mask) return sets;
		// The same pipeline may draw before the scene is ready, during capture, and after a live
		// toggle. Prepare both world layouts on the existing worker; the hand keeps its own pass.
		// (GiWarmUp.prewarmCapture: also at the start-up reload when path tracing is switched on, so that the first traced
		// frames do not build these on the render thread: with Metal's cache cold 0.2 to 0.8 s each, 6 to 19 of them.)
		java.util.List<int[]> expanded = new java.util.ArrayList<>(sets.length * 2);
		for (int[] formats : sets) {
			boolean hdr = hdrTarget(formats);
			// both layouts: only some HDR passes (sky, main, solid, the merged DH composite) carry the particle mask
			expanded.add(formats);
			if (mask && hdr) expanded.add(withParticleMask(formats));
			if (hdr && capture) {
				int[] guides = ShadePixelGi.formats(formats[0]);
				expanded.add(guides);
				if (mask) expanded.add(withParticleMask(guides));
			}
		}
		return expanded.toArray(int[][]::new);
	}

	private static int @org.jspecify.annotations.Nullable [] @org.jspecify.annotations.Nullable [] prewarmWorld(String name) {
		if (!ShadeConfig.HDR) return null;
		String n = name.toLowerCase(java.util.Locale.ROOT);
		// Only the final DH composite can target the HDR world. Terrain and intermediate passes stay RGBA8.
		if (n.startsWith("distanthorizons:") && mcopt.metal.shade.dh.ShadeDh.COMPOSITES.contains(n))
			return new int[][] {{ShadeConfig.HDR_FORMAT}};
		if (n.contains("gui") || n.contains("panorama") || n.contains("lightmap") || n.contains("blit") || n.contains("blur") || n.contains("oit_")
			|| n.contains("animate_sprite") || n.contains("crosshair") || n.contains("distanthorizons") || n.contains("post/")) return null;
		// M3: the lit hand's tagged variants too (the "Item in hand" pass: arm, held items and their glint), so its first frame
		// doesn't compile ~80 KB fragments on the render thread
		if (ShadeEntity.HAND && (ShadeEntity.PIPELINES.containsKey(name) || n.contains("glint")))
			return ShadeEntity.inScene() ? new int[][] {{ShadeConfig.HDR_FORMAT}, {ShadeEntity.HAND_FORMAT}, {ShadeEntity.handSceneFormat(ShadeConfig.HDR_FORMAT)}} // (mcopt.shade.handInScene on at start)
				: new int[][] {{ShadeConfig.HDR_FORMAT}, {ShadeEntity.HAND_FORMAT}};
		// M3.1: the Sodium terrain's eight lean variants (ShadeLean), so a change of tag never compiles on the render thread
		if (ShadeLean.SKY && SKY.equals(name)) return new int[][] {{ShadeConfig.HDR_FORMAT}, {ShadeConfig.HDR_FORMAT | LEAN_NOAURORA << LEAN_SHIFT}};
		if (ShadeLean.ON && leanTerrain(name)) {
			// M3.3 (dims): + the Nether's four (LEAN_NETHER with or without DRY / NODL; never with OW); 2026-10-08: the
			// translucent terrain also the overworld's four with LEAN_ABOVE (and, with -Dmcopt.shade.leanDev, those with LEAN_DEV);
			// (FT2.11) and each overworld one of those also with LEAN_NOFALLS (no moving water near: the common case)
			boolean water = TRANSLUCENT_TERRAIN.equals(name);
			int extra = water ? (ShadeLean.DEV_DEFINES.isEmpty() ? 4 : 8) : 0;
			int[][] sets = new int[12 + extra + (water ? 4 + extra : 0)][];
			for (int t = 0; t < 8; t++) sets[t] = new int[] {ShadeConfig.HDR_FORMAT | t << LEAN_SHIFT};
			for (int t = 0; t < 4; t++) sets[8 + t] = new int[] {ShadeConfig.HDR_FORMAT | (LEAN_NETHER | t << 1) << LEAN_SHIFT};
			for (int t = 0; t < extra; t++) {
				int bits = LEAN_OW | (t & 3) << 1 | LEAN_ABOVE | (t >= 4 ? LEAN_DEV : 0);
				sets[12 + t] = new int[] {ShadeConfig.HDR_FORMAT | bits << LEAN_SHIFT};
			}
			if (water) {
				for (int t = 0; t < 4; t++) sets[12 + extra + t] = new int[] {ShadeConfig.HDR_FORMAT | (LEAN_OW | t << 1 | LEAN_NOFALLS) << LEAN_SHIFT};
				for (int t = 0; t < extra; t++) {
					int bits = LEAN_OW | (t & 3) << 1 | LEAN_ABOVE | (t >= 4 ? LEAN_DEV : 0) | LEAN_NOFALLS;
					sets[16 + extra + t] = new int[] {ShadeConfig.HDR_FORMAT | bits << LEAN_SHIFT};
				}
			}
			return sets;
		}
		return new int[][] {{ShadeConfig.HDR_FORMAT}};
	}

	static void register() {
		skyVertex = skyStage("sky.vs.metal");
		skyFragment = skyStage("sky.fs.metal");
		celestialVertex = skyStage("celestial.vs.metal");
		celestialFragment = skyStage("celestial.fs.metal"); // (1.2.9, issue #67) Minecraft's kept sun in HDR behind the clouds
		sunriseVertex = skyStage("sunrise_sunset.vs.metal");
		occluderVertex = skyStage("sky_occluder.vs.metal");
		starsVertex = skyStage("stars.vs.metal");
		cloudFragment = prelude() + resource("clouds.fs.metal");
		endSkyVertex = skyStage("end_sky.vs.metal");
		endSkyFragment = skyStage("end_sky.fs.metal");
		for (String name : TERRAIN) MetalShaderRegistry.register(name, new MetalShaderRegistry.Variant(ShadeMsl::terrain, ShadeMsl::terrain, List.of()));
		List<String> matrices = List.of("DynamicTransforms", "Projection");
		MetalShaderRegistry.register(SKY, new MetalShaderRegistry.Variant(generated -> skyVertex, generated -> skyFragment,
			List.of("DynamicTransforms", "Projection", "Fog")));
		MetalShaderRegistry.register(CELESTIAL, new MetalShaderRegistry.Variant(generated -> celestialVertex, generated -> celestialFragment,
			List.of("DynamicTransforms", "Projection", "Sampler0")));
		MetalShaderRegistry.register(SUNRISE, new MetalShaderRegistry.Variant(generated -> sunriseVertex, null, matrices));
		MetalShaderRegistry.register(OCCLUDER, new MetalShaderRegistry.Variant(generated -> occluderVertex, null, List.of()));
		for (String name : CLOUDS) MetalShaderRegistry.register(name, new MetalShaderRegistry.Variant(null, generated -> cloudFragment, List.of("CloudInfo")));
		MetalShaderRegistry.register(WEATHER, new MetalShaderRegistry.Variant(ShadeWeather.MODULE ? ShadeMsl::weatherVertex : null,
			ShadeMsl::weather, List.of()));
		if (ShadeWeather.MODULE && ShadeWeather.LIGHTNING) MetalShaderRegistry.register(LIGHTNING, new MetalShaderRegistry.Variant(null, ShadeMsl::lightning, List.of()));
		MetalShaderRegistry.register(STARS, new MetalShaderRegistry.Variant(generated -> starsVertex, null, matrices));
		if (mcopt.metal.shade.dims.DimsConfig.DIMS) {
			MetalShaderRegistry.register(END_SKY, new MetalShaderRegistry.Variant(generated -> endSkyVertex, generated -> endSkyFragment,
				List.of("DynamicTransforms", "Projection", "Sampler0")));
		}
		if (ShadeConfig.HDR) {
			ShadeDh.register(); // FT1: Distant Horizons' LOD terrain lit by the shade model
			MetalShaderRegistry.setFormatAdapter(FORMAT_ADAPTER);
			MetalShaderRegistry.setPrewarm(ShadeMsl::prewarm);
		}
	}
}
