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

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import mcopt.metal.shade.weather.Rainbow;
import org.joml.Matrix4f;

/**
 * The art layer (bible E01, §3.2): computed on the CPU once per frame from the physical state in ShadeFrame and packed at
 * buffer(17) in the exact layout of struct ShadeLook (shade_look.metal; change both together). It
 * <ul>
 * <li>interpolates the time-of-day keyframes by sun elevation (Catmull-Rom, colours in sqrt space), with the morning /
 * evening asymmetry, rain and the look preset on top;</li>
 * <li>grades the physical sun colour (chroma power, light multiplier) before ShadeFrame is packed, so every consumer (terrain,
 * clouds, water, the volumetric light module) sees the same art-directed light;</li>
 * <li>solves the tone curve (Lottes 2016 through mid-grey and white) and builds the grade matrices and their inverses;</li>
 * <li>sets the exposure reference and the auto-exposure bounds, the haze and border fog, bloom, night sky parameters.</li>
 * </ul>
 * Pure maths, no game types: tools can pack it too.
 */
public final class ShadeLook {
	/**
	 * Bytes of struct ShadeLook (shade_look.metal), the same in every variant: the GI and PBR SSR slots are padding where their
	 * code is not compiled in, so all following fields keep their offsets. The ring slot has 1536 bytes available.
	 */
	public static final int SIZE = 1488;
	public static final String CAVE_LOOK_KEY = "mcopt.shade.caveLook", CAVE_GLOW_KEY = "mcopt.shade.caveGlow";
	// Byte offsets of struct ShadeLook (shade_look.metal).
	public static final int VIEW_PROJ = 0, PREV_VIEW_PROJ = 64, CELESTIAL = 128, CLOUD_SHADOW_VP = 192, SUN_GEOM = 256, RAINBOW = 272, AMBIENT_ART = 288,
		BOUNCE = 304, GRADE0 = 320, GRADE1 = 336, GRADE2 = 352, GRADE3 = 368, TONEMAP = 384, OUTPUT = 400, BLOOM = 416, FOG_R = 432, FOG_M = 448,
		FOG_MISC = 464, VL = 480, WET = 496, WIND = 512, CLOUDS0 = 528, CLOUDS1 = 544, WATER_SHADOW = 560, WATER = 576, WATER_ABS = 592, TINT_RECT = 608,
		EYE = 624, SKY_GOLD_H = 640, SKY_GOLD_Z = 656, NIGHT = 672, SSR = 688, CLOCK2 = 704, RENDER_SCALE = 720, EXPOSURE_CFG = 736, DIM_TINT = 752, FLASH = 768,
		DT = 784, TIER = 800, GRADE_IN = 816, GRADE_OUT = 864, GRADE_IN_INV = 912, GRADE_OUT_INV = 960, EXPOSURE_REF = 1008,
		// (1.1) the player's settings the shaders read (ShadeSettings / the settings screen; shade_look.metal user0..3)
		USER0 = 1024, USER1 = 1040, USER2 = 1056, USER3 = 1072, USER4 = 1088,
		// (1.2.9 look pass, Look2) the new atmosphere's shader values (shade_look.metal look2a, look2b)
		LOOK2A = 1104, LOOK2B = 1120,
		// (fantasy style, Fantasy) x the soft terminator's softness, y the shaded side's violet fill, z the block light's extra reach
		FANTASY = 1136,
		// (fantasy style, post) x the split-tone grade's strength, y the shadow toe's lift, z the bloom-vignette coupling
		FANTASY_POST = 1152,
		// (pack moon) Minecraft's own sun and moon textures while the player keeps them: x the kept moon's brightness (0 = the sky's
		// own moon), y the kept sun quad's size, z the kept moon quad's, w the moon's halo (shade_look.metal user5)
		USER5 = 1168,
		// (rainbow) x how much of the rainbow shows (weather.Rainbow; 0 = none), yz the sun it stands opposite of along the sun's
		// path, w the clouds' base over the eye in shower distances (shade_look.metal user6)
		USER6 = 1184,
		// (fantasy style, magic) x the iridescent rim's strength (the cyan->violet Fresnel edge on terrain, foliage and
		// water), y the glowing mist (the low mist layer's own violet light), z the drifting motes (blue points of light in
		// that mist), w the bloom chain's chromatic dispersion (the hue shift per octave, and the outer mip's split)
		FANTASY_MAGIC = 1200,
		// (lava blackbody emissives) block/lava_still and block/lava_flow atlas UV rectangles (u0, v0, u1, v1)
		LAVA_STILL = 1216, LAVA_FLOW = 1232,
		// (look pass) x the glowing blocks' look bits (emissiveLook), y grade.hueKeep; the sea lantern's atlas sprite (u0, v0, u1, v1)
		LOOK_EM = 1248, SEA_LANTERN = 1264,
		// (mcopt.shade.fireflies) the firefly bush's glowing sprite (u0, v0, u1, v1; 0 with the key off), then x the
		// fireflies' colour, y their brightness and lit share, z their speed (ShadeFireflies)
		FIREFLY_BUSH = 1280, FIREFLY_LOOK = 1296,
		// (experimental path-traced GI; shade_look.metal has them only under MCOPT_GI) the traced scene's bounds, the capture controls
		GI_SCENE = 1312, GI_CONTROL = 1328,
		// labPBR screen-space reflections' per-frame values (shade_look.metal pbrSsr, only in the SSR-compiled terrain variants; ShadePbr.packSsr)
		PBR_SSR = 1344,
		// (realistic) x the hard-coded metals, y porosity, z subsurface scattering, w single tap for labPBR maps
		PBR2 = 1360,
		// (realistic) x lava noise strength, y the soft edges' strength, z their width (blocks), w packed lava range (shade_look.metal pbr3);
		// OCC_ORIGIN: int4, the block occupancy window's min block corner, w 1 = valid
		PBR3 = 1376, OCC_ORIGIN = 1392,
		// (realistic) parallax occlusion mapping (ShadePbr.pom): x depth in blocks (0 = off), y steps, z fade distance, w self-shadow
		POM = 1408,
		// (issue #218) the sky seen through the water: x how far Snell's window is opened (0 = the real one); (issue #216) y 1 = the
		// sky is another mod's (ForeignSky), z the air's fog colour for it off screen (three sRGB bytes)
		WATER_SKY = 1424,
		// (#193) Held light codes and GI bits.
		HAND_GLOW = 1440,
		// (#142/#185) x specular occlusion with valid AO history, y snow scattering, z entity rim
		SURFACE_FX = 1456,
		// (#185) x galaxy brightness, y extra fog at island height, z volumetric fog under the islands
		END_FX = 1472;
	/** (1.1) Prefix of the player's multipliers (Live: 1 = as released, unless a comment says otherwise). */
	static final String U = "mcopt.shade.user.";

	/** (night horizon) mcopt.shade.nightHorizon, live, off as released: a clear night's horizon (shade_look.metal SHADE_FEATURE_NIGHT_HORIZON). */
	public static boolean nightHorizon() {
		return Live.b("mcopt.shade.nightHorizon", false);
	}

	/** ShadeLook.tier.y bits (SHADE_FEATURE_* in shade_look.metal). */
	public static final int FEATURE_HDR = 1, FEATURE_BLOOM = 2, FEATURE_AUTO_EXPOSURE = 4, FEATURE_PCSS = 8, FEATURE_STARS = 16, FEATURE_HAZE = 32,
		FEATURE_LIGHT_V2 = 64, FEATURE_FOG_HORIZON_CLAMP = 2048;

	// ---- keyframes (bible §3.2), by sun elevation in degrees --------------------------------------------------------------
	// columns: elevation, chroma gamma, light multiplier, ambient tint r g b, saturation, contrast a, bloom mix, VL k, mist sigma
	// (x 1e-3 / block), white balance (mired; positive = warmer image)
	private static final float[][] KEYS = {
		{-15, 1.00f, 1.00f, 0.52f, 0.58f, 0.84f, 1.06f, 1.42f, 0.088f, 0.30f, 1.5f, -8},
		{-9, 1.00f, 1.00f, 0.64f, 0.68f, 0.96f, 1.04f, 1.38f, 0.095f, 0.15f, 2.0f, -16},
		{-4, 1.00f, 1.00f, 0.86f, 0.84f, 1.22f, 1.10f, 1.34f, 0.110f, 0.05f, 2.5f, -30},
		{0, 1.30f, 0.85f, 1.04f, 0.93f, 1.03f, 1.20f, 1.36f, 0.100f, 1.00f, 5.0f, 40},
		{5, 1.22f, 1.00f, 1.02f, 0.95f, 1.00f, 1.18f, 1.38f, 0.090f, 0.85f, 4.0f, 42},
		{12, 1.12f, 1.00f, 1.01f, 0.97f, 0.99f, 1.14f, 1.40f, 0.085f, 0.55f, 2.5f, 32},
		{25, 1.04f, 1.00f, 0.98f, 0.99f, 1.03f, 1.08f, 1.40f, 0.080f, 0.32f, 1.2f, 15},
		{45, 1.00f, 1.00f, 0.95f, 1.00f, 1.08f, 1.02f, 1.40f, 0.075f, 0.22f, 0.6f, 0},
		{65, 1.00f, 1.00f, 0.95f, 1.00f, 1.10f, 1.00f, 1.42f, 0.075f, 0.18f, 0.5f, -5},
	};
	// golden-hour sky gain (sky LUT): elevation, horizon rgb, zenith rgb; linear between rows, 1 outside
	private static final float[][] SKY_GOLD = {
		{-6, 1.00f, 1.00f, 1.00f, 1.00f, 1.00f, 1.00f},
		{-2, 1.10f, 0.94f, 0.96f, 1.08f, 0.93f, 1.02f},
		{2, 1.16f, 0.97f, 0.84f, 1.12f, 0.94f, 0.98f},
		{8, 1.13f, 0.99f, 0.87f, 1.08f, 0.97f, 0.98f},
		{16, 1.08f, 1.00f, 0.92f, 1.04f, 0.99f, 0.99f},
		{28, 1.03f, 1.00f, 0.97f, 1.01f, 1.00f, 1.00f},
		{40, 1.00f, 1.00f, 1.00f, 1.00f, 1.00f, 1.00f},
	};
	public final float[] skyGold = {1f, 1f, 1f, 1f, 1f, 1f};
	// M3 evening hue shift of the upper sky toward rose / peach (sky LUT, ShadeLook.skyGoldZ.w): sun elevation, weight
	private static final float[][] SKY_ROSE = {{-6, 0f}, {-3, 0.32f}, {0, 0.64f}, {4, 0.70f}, {9, 0.56f}, {16, 0.28f}, {26, 0.07f}, {34, 0f}};
	/** This frame's rose weight (0 by day and in rain). */
	public float skyRose;
	/** (realistic, soft edges) scratch for OccWindow.get (pack). */
	private final int[] occWindow = new int[4];
	/** Rose strength per look (epic, storybook, natural, fantasy, realistic: a storybook evening keeps the rose). */
	private static final float[] ROSE_LOOK = {1f, 1.15f, 0.6f, 1.1f, 0.5f};
	/** (2026-11) The evening rose's default share (mcopt.shade.skyRoseAmount; 1 = M3 to candidate 4). */
	static final float ROSE_AMOUNT = 0.25f; // (run at-e: 0.25-0.3 keeps a warm hint low down, the upper sky blue as Photon's)
	/**
	 * mcopt.shade.skyRose (default true; false = M2.1's evening sky, skyRose 0). Read every frame, so a bench can shoot the
	 * same sunset with and without it in one session (mcbench EntityShots "rose").
	 */
	private static boolean roseOn() {
		return ShadeConfig.flag("mcopt.shade.skyRose", true);
	}
	private static final int K_GAMMA = 1, K_LIGHT = 2, K_AMB = 3, K_SAT = 6, K_CONTRAST = 7, K_BLOOM = 8, K_VL = 9, K_MIST = 10, K_WB = 11;

	// ---- look presets (bible §3.6): epic, storybook, natural, fantasy, realistic --------------------------------------------
	// (fantasy, index 3, Fantasy.java: soft warm light and a lilac shade: more saturation than storybook with a softer, lower
	// contrast curve, so nothing crushes to black; a wide, soft bloom; a slightly lower auto-exposure share so the golden hour holds)
	// (realistic, index 4, Realistic.java: Natural's restraint with less art: no added saturation, a neutral contrast, a weaker and
	// less coloured bloom, and an exposure that follows the scene a little more, as a camera's meter does)
	private static final float[] PRESET_GAMMA = {1.0f, 1.15f, 0.9f, 1.18f, 0.9f}, PRESET_SAT = {0.08f, 0.14f, 0.02f, 0.17f, 0f},
		PRESET_CONTRAST = {1.05f, 0.97f, 0.95f, 0.93f, 1.0f},
		PRESET_BLOOM = {1.0f, 1.25f, 0.8f, 1.35f, 0.6f}, PRESET_LAMBDA = {0.55f, 0.40f, 0.70f, 0.45f, 0.75f},
		PRESET_INSET = {0.20f, 0.16f, 0.24f, 0.14f, 0.24f},
		PRESET_VL = {1.0f, 1.25f, 0.8f, 1.3f, 0.8f}, PRESET_SPECTRUM = {0.6f, 0.9f, 0.3f, 0.95f, 0.2f},
		// (grade.hueKeep) the final pass's hue keeping (shade_look.metal shadeDisplayFinal), per style; the key overrides it
		PRESET_HUE_KEEP = {0.6f, 0.6f, 0.6f, 0.6f, 0.6f}; // highlights only (shade_look.metal shadeHueKeep); 0 = the old look

	// ---- tuning knobs ----------------------------------------------------------------------------------------------------
	/** Tone curve anchors: mid-grey in -> out, white point (scene) -> peak (display). */
	static final float MID_IN = 0.18f, MID_OUT = 0.20f, WHITE = 12f, SHOULDER = 0.92f;
	/**
	 * (dark nights) darkNightEv's levels, as the ground's light before exposure at the night's own exposure (ShadeSky.EXPOSURE_MAX
	 * with the player's EV): without rain DARK_CLEAR of the same night's clear midnight (its moon at the highest) and never less
	 * than DARK_STORM, which a new moon's midnight just reaches; in full rain DARK_STORM (0.052 exposed), x(1 + DARK_THUNDER) in
	 * a thunderstorm, whose darker sky and fog make the same ground read darker; and the most stops it may take. The rain's set
	 * in game (2026-12, a hilltop over a lake at midnight; picture mean of 255, black is 16): rain 40 at the full moon and 28 at
	 * the new moon, thunder 36 and 26, against 44 and 25 on clear nights; the ground close by 23 and 20, against 27 and 18.
	 */
	static final float DARK_CLEAR = 0.8f, DARK_STORM = 0.0325f, DARK_THUNDER = 0.2f, DARK_MAX_EV = 3f;
	/** (dark nights) Stops a dark scene sits under the meter's key, about (the night's metered scenes: 3.3 to 4.6): its share of them is what the meter asks for. */
	static final float DARK_SCENE_EV = 4f;
	/** Auto-exposure metering key (the metered mean luminance maps to this, pre-exposed) and bounds around the reference. */
	static final float METER_KEY = 0.30f, EV_DOWN = 1.75f, EV_UP = 1.75f, EV_UP_NIGHT = 0.6f, EV_UP_CAVE = 0.95f, TAU_UP = 0.6f, TAU_DOWN = 2.2f;
	/** Haze (Rayleigh-like) extinction at its base, per block, and scale height; base height above sea level. */
	static final float[] HAZE_SIGMA = {0.22e-3f * 0.40f, 0.48e-3f * 0.40f, 1.0e-3f * 0.40f};
	/** The keyframes' mist sigma column (x 1e-3 / block) is scaled by this: at full strength a low sun drowns the near field. */
	static final float MIST_SCALE = 0.35f;
	public static final float HAZE_H = 48f, HAZE_BASE = 16f, MIST_H = 10f, MIST_BASE = 4f, MIST_ALBEDO = 0.9f, SEA = 63f;
	/** The sun's angular radius for the soft shadows (radians); the discs in the sky are SUN_DISC and MOON_DISC. */
	static final float SUN_RADIUS = (float) Math.toRadians(1.0);
	/**
	 * (bigger discs) The sun's and the moon's discs in the sky at Sun size / Moon size 100 %: 4 and 5 degrees wide. Before, 2
	 * and 1.3 (the real ones are 0.5): small next to Minecraft's own 8.6 and 5.7, and timid in a sky this size. The soft
	 * shadows keep SUN_RADIUS; the sun's disc keeps its light (shade_m2.metal shadeSkyRadiance2: a quarter of the radiance).
	 */
	static final float SUN_DISC = (float) Math.toRadians(2.0), MOON_DISC = (float) Math.toRadians(2.5);

	/** Full-scene EDR curve through the same mid-grey and a headroom-dependent white. */
	public void putHdrCurve(ByteBuffer b, float peak) {
		double white = WHITE * Math.sqrt(peak), a = this.contrast, d = SHOULDER;
		double ma = Math.pow(MID_IN, a), mad = Math.pow(MID_IN, a * d);
		double curveB = (Math.pow(white, a) / peak - ma / MID_OUT) / (Math.pow(white, a * d) - mad);
		b.putFloat((float) curveB).putFloat((float) (ma / MID_OUT - mad * curveB));
	}

	// ---- per-frame values (read by tools and the debug log) --------------------------------------------------------------
	public float elevation, rising, chromaGamma, lightMul, saturation, contrast, bloomMix, vlStrength, mistSigma, whiteBalance;
	public final float[] ambientTint = new float[3], wbGain = new float[3];
	public float toneB, toneBeta, inset, exposureRef;
	public float starBrightness, moonPhaseAngle, borderRadius;
	/**
	 * (cloudlike fog, the morning burn-off) How much of a dawn fog is still standing, 0..1: 1 from before dawn through roughly an
	 * hour after sunrise, down to 0 by the time the sun reaches {@link #FOG_BURN_TOP} degrees, and 1 again from dusk onward. It
	 * is a SHAPE, not a strength: the fog module turns it into the medium thinning, the banks shrinking and their edges fraying
	 * (ShadeFog), and the player's own knobs scale the whole thing. Only fog is meant to burn off - the ground mist's own keyframe
	 * is left alone, since a mist that vanishes at 9 am would be missed in a valley that wants it all day.
	 */
	public float fogBurn = 1f;
	/** The sun elevation (degrees) by which a dawn fog has fully burned off. */
	public static final float FOG_BURN_TOP = 22f;
	private float eyeSky = 1f;
	/** (1.2.9, issue #66) How far the hour's and the weather's grade applies: 1 under the sky, 0 where no sky light reaches the eye. */
	public float outdoor = 1f;
	/** (1.2.7) The air around the camera gets neither sun nor sky this frame (caveAir in a cave): the air-mode god rays add nothing. */
	public static volatile boolean caveAirOff;
	/** (2.0.1 opt) Border-fog start radius (blocks) for OwnFrag's SO_LEAN classification (0 when border fog is off). */
	private static volatile float leanBorderStart;

	public static float leanBorderStart() {
		return leanBorderStart;
	}
	private final Matrix4f scratchMat = new Matrix4f();
	private final float[] scratchGold = new float[7];
	/**
	 * (2026-11 godrays, C4) This frame's golden-hour mist share (mcopt.shade.vl.goldenMist while the VL air mode ran last frame,
	 * else 0): the mist toward Photon's density and its evening glow (update, pack).
	 */
	public float goldenMist;
	/** The frame (frames) in which the VL air mode last shadowed the haze (markVlAir); far in the past = never. */
	private int vlAirFrame = -100;
	/** This frame's shared rain contribution, including the player's Rain fog setting. */
	float rainFog;
	private final float[] waterTint = new float[4];
	private final float[][] gradeIn = new float[3][3], gradeOut = new float[3][3], gradeInInv = new float[3][3], gradeOutInv = new float[3][3];
	private final Matrix4f celestial = new Matrix4f();
	private boolean snapExposure = true;
	private boolean snapped;
	private float dt;
	private double gemSparklePhase;
	private double selfLitClock; // (the glow squid's look) its animation's clock, s: ShadeSelfLit.advance
	private int features;
	private int frames;

	float dt() {
		return this.dt;
	}

	boolean snapped() {
		return this.snapped;
	}

	/** Exposure jumps to its target next frame (teleport, dimension change, resize, setup). */
	public void snapExposure() {
		this.snapExposure = true;
	}

	/**
	 * (2026-11 godrays, C4) ShadeVl: the VL air mode shadowed the final pass's haze this frame (its passes ran and were folded).
	 * The golden-hour mist (mcopt.shade.vl.goldenMist) is denser only while that holds: unshadowed it would be a veil.
	 */
	public void markVlAir() {
		this.vlAirFrame = this.frames;
	}

	/** (#167) The gain of what the air mode's shadows take out of the haze, as it last ran (ShadeVl). */
	private float vlAirGain;

	/**
	 * (#167) ShadeVl, with {@link #markVlAir}: the gain of the air mode's shadows this frame (mcopt.shade.vl.airShadow; 0 when
	 * its march also cuts the sky's haze, mcopt.shade.vl.airSkyCut: Distant Horizons' LODs are sky to it, so it shadows their
	 * haze itself then).
	 */
	public void vlAirGain(float gain) {
		this.vlAirGain = gain;
	}

	/**
	 * (#167, mcopt.shade.dh.hazeShadow, live) handGlow.w: the haze Distant Horizons' LODs add takes the clouds' shadow on the
	 * air as the near terrain's does through the air mode (dh_terrain.fs.metal dhHazeSun), with the same gain. 0 while the air
	 * mode is not running (the same two-frame memory as the golden-hour mist): the chunks and the LODs keep the sun whole
	 * together then.
	 */
	private float dhHaze() {
		if (!mcopt.metal.shade.dh.ShadeDh.LIGHT || !Live.b("mcopt.shade.dh.hazeShadow", true) || this.frames - this.vlAirFrame > 2) return 0f;
		return Math.clamp(this.vlAirGain, 0f, 8f);
	}

	/**
	 * The art layer for this frame, from f (atmosphere already updated: f.sky, f.exposure). Grades f.sky.light in place
	 * (call before f.pack). moonPhaseIndex: vanilla's (0 full .. 4 new .. 7). dtSeconds: since the last frame.
	 */
	public void update(ShadeFrame f, int moonPhaseIndex, float dtSeconds) {
		this.frames++;
		ShadeSettings.sync(); // (1.1) the player's settings, live
		this.dt = Math.max(0f, Math.min(dtSeconds, 0.25f));
		this.selfLitClock = ShadeSelfLit.advance(this.selfLitClock, this.dt);
		int look = ShadeSettings.look(); // (1.1) the settings screen's style, live
		float sunY = Math.max(-1f, Math.min(1f, f.sunDir.y));
		this.elevation = (float) Math.toDegrees(Math.asin(sunY));
		this.rising = f.dayTime > 0.5f ? 1f : -1f; // dayTime: 0 noon, 0.25 sunset, 0.5 midnight, 0.75 sunrise
		float[] k = keyframe(this.elevation);
		float rain = f.skyRain(), thunder = f.thunder;
		this.rainFog = f.rainFogAmount();
		this.chromaGamma = k[K_GAMMA] * PRESET_GAMMA[look];
		this.lightMul = k[K_LIGHT];
		for (int i = 0; i < 3; i++) this.ambientTint[i] = k[K_AMB + i];
		this.saturation = k[K_SAT] + PRESET_SAT[look];
		this.contrast = k[K_CONTRAST] * PRESET_CONTRAST[look];
		this.bloomMix = k[K_BLOOM] * PRESET_BLOOM[look];
		this.vlStrength = k[K_VL] * PRESET_VL[look];
		this.mistSigma = k[K_MIST];
		this.whiteBalance = k[K_WB];
		// morning / evening asymmetry
		float lowSun = smooth(-12f, -2f, this.elevation) * (1f - smooth(15f, 35f, this.elevation));
		if (this.rising > 0f) {
			// (1.1) user.morningMist: the dawn mist's boost (1 = 0.6, 0 = none, up to 3x)
			this.mistSigma *= 1f + 0.6f * Live.f(U + "morningMist", 1f, 0f, 3f) * lowSun;
			this.whiteBalance -= 10f * lowSun;
			this.saturation -= 0.04f * lowSun;
		} else {
			this.mistSigma *= 1f - 0.1f * lowSun;
			this.whiteBalance += 8f * lowSun;
		}
		// (2026-11 godrays, C4) the golden-hour mist toward Photon's: its Mie density by the time of day (x 1e-3 / block at the mist's
		// base: 7 in the morning, 5 in the evening, from about -6 to 12 degrees of sun, 0.1 at noon, plus 2 in the blue hour; its
		// midnight term is left out, nights stay as they were), times mcopt.shade.vl.goldenMist (live, 0..1.5; 0 = as before, 1 =
		// Photon's own density), never below ours (noon keeps ours). Only while the VL air mode cuts it with the shadows of hills,
		// trees and clouds (it ran last frame): unshadowed, denser mist is a veil. Rain and the player's mist multiply it below.
		// Portions adapted from Photon Shaders by Benjamin Stott ("sixthsurge"), MIT License, commit 26c2906e (full text:
		// LICENSES/MIT-Photon.txt): program/c0_vl.vsh (air_fog_mie_coeff: the densities and the blue hour) and shaders.properties
		// (the time uniforms me_fade, me_weight, time_sunrise, time_noon, time_sunset)
		// (2026-11 clouds: 1.2 -> 1.0, Photon's own density. Gael wants Photon's golden hour; at 1.2, and 7 in the morning, the mist
		// veiled the whole low sky and the clouds into one peach haze; the shafts stay, run at-e)
		// (1.2.9, Gael 2026-11-23 "the fog is excessive": 1.0 -> 0.5, and back to the day's by 30 degrees of sun instead of ~50, below;
		// measured against Photon MIT at his lake: the near field keeps its contrast, the far land still melts into the morning haze)
		float gm = this.frames - this.vlAirFrame <= 2 ? Live.f("mcopt.shade.vl.goldenMist", 0.5f, 0f, 1.5f) : 0f;
		this.goldenMist = gm;
		if (gm > 0f) {
			// (1.2.9, Gael 2026-11-23 "the fog is excessive") mcopt.shade.vl.goldenMistEnd (live, degrees of sun, 12..90; 50.2 = Photon's
			// me_fade, which reaches 0 at sin 0.768): where the golden-hour mist is back to the day's after its peak at ~10 degrees
			float mistEnd = Live.f("mcopt.shade.vl.goldenMistEnd", 30f, 12f, 90f);
			float fade = sunY < 0.18f ? 0.37f + 1.2f * Math.max(0f, -sunY) : 1f / ((float) Math.sin(Math.toRadians(mistEnd)) - 0.18f);
			float me = Math.max(0f, Math.min(1f, 1f - fade * Math.abs(sunY - 0.18f)));
			me *= me;
			float blue = linearStep(0.05f, 1f, (float) Math.exp(-190.0 * (sunY + 0.07283) * (sunY + 0.07283)));
			float photon = (this.rising > 0f ? 7f : 5f) * me + (sunY > 0f ? 0.1f * (1f - me) : 0f) + 2f * blue;
			this.mistSigma = Math.max(this.mistSigma, gm * photon / MIST_SCALE);
		}
		// (cloudlike fog) The morning burn-off, fogBurn: a dawn fog is still whole through the blue hour and the first hour of sun,
		// thins as the ground warms, and has gone by the time the sun is FOG_BURN_TOP degrees up; on the way down it comes back
		// from that same elevation, so an evening fog forms rather than snapping in at sunset. Only the RISING side burns:
		// descending, the sun is losing its heat and a fog that has formed stays. Rain holds it (the ground does not warm), and
		// the fog module reads this as the medium thinning, the banks shrinking and their edges fraying - the order a real bank
		// goes, its wisps separating long before it is gone. mcopt.shade.fog.burnOff (live, 0..1) is how far the player wants it:
		// 0 = a fog that never burns off, 1 = the full morning.
		float burnTop = FOG_BURN_TOP;
		float burnUp = this.rising > 0f ? 1f - smooth(6f, burnTop, this.elevation) : 1f;
		// The common rain contribution already includes the 60% hold on a wet morning.
		float burnK = mcopt.metal.shade.fog.FogDefaults.live("burnOff") * (1f - Math.min(this.rainFog, 1f));
		this.fogBurn = 1f - (1f - burnUp) * burnK;
		// golden-hour sky gain (mornings a little less warm), none in rain
		float[] sg = SKY_GOLD[SKY_GOLD.length - 1];
		if (this.elevation <= SKY_GOLD[0][0]) sg = SKY_GOLD[0];
		for (int i = 0; i + 1 < SKY_GOLD.length; i++) {
			if (this.elevation >= SKY_GOLD[i][0] && this.elevation < SKY_GOLD[i + 1][0]) {
				float t = (this.elevation - SKY_GOLD[i][0]) / (SKY_GOLD[i + 1][0] - SKY_GOLD[i][0]);
				sg = this.scratchGold;
				for (int c = 1; c < 7; c++) sg[c] = SKY_GOLD[i][c] + (SKY_GOLD[i + 1][c] - SKY_GOLD[i][c]) * t;
				break;
			}
		}
		// (1.1) user.sunset: the golden-hour sky gain and the evening rose (0 = none, 2 = twice as strong)
		float goldK = (this.rising > 0f ? 0.7f : 1f) * (1f - rain) * Live.f(U + "sunset", 1f, 0f, 2f);
		for (int c = 0; c < 6; c++) this.skyGold[c] = 1f + (sg[c + 1] - 1f) * goldK;
		float rose = 0f;
		for (int i = 0; i + 1 < SKY_ROSE.length; i++) {
			if (this.elevation >= SKY_ROSE[i][0] && this.elevation < SKY_ROSE[i + 1][0]) {
				float t = (this.elevation - SKY_ROSE[i][0]) / (SKY_ROSE[i + 1][0] - SKY_ROSE[i][0]);
				rose = SKY_ROSE[i][1] + (SKY_ROSE[i + 1][1] - SKY_ROSE[i][1]) * t;
				break;
			}
		}
		// (2026-11, mcopt.shade.skyRoseAmount, live, 0..2: the rose's share; Gael asked for Photon's golden hour, a deep blue sky with the
		// warm glow only around the sun and low down, and at full strength the rose turned the whole upper sky peach-lilac)
		this.skyRose = roseOn() ? rose * goldK * ROSE_LOOK[look] * Live.f("mcopt.shade.skyRoseAmount", ROSE_AMOUNT, 0f, 2f) : 0f;
		ShadeSky.sunsetArt = ShadeConfig.flag("mcopt.shade.sunsetArt", true); // read every frame (bench A/B in one session)
		// night: the keyframes' desaturation would grey the torch-lit pools too; the dim parts get the Purkinje shift (final
		// pass, luminance-gated) instead, so the grade keeps colour where there is light
		float night = 1f - smooth(-10f, -2f, this.elevation);
		this.saturation += (Math.max(this.saturation, 1f) - this.saturation) * night;
		// weather
		this.saturation *= 1f - 0.25f * rain;
		this.contrast -= 0.08f * rain;
		this.bloomMix += 0.03f * rain;
		this.mistSigma *= 1f + 4f * this.rainFog;
		this.whiteBalance -= 10f * rain;
		this.lightMul *= 1f - 0.1f * thunder;
		// (1.2.9, issue #66; mcopt.shade.caveGrade, live) the grade of the hour and of the weather only as far as the sky lights the
		// eye: in a cave or a sealed room it goes to the clear day's (the 45-degree keyframe), so the same torch-lit tunnel looks the
		// same at noon, at night and in a storm. Before, night (white balance -20..-30 mired, contrast 1.30) and rain (-10 mired,
		// contrast -0.08, saturation x0.75) cooled, flattened and lifted the caves too ("the brightness in the caves seems to
		// increase, the colour gets a lot cooler"; "underground lights change colour when it's night"). eyeSky: the sky light at the
		// eye smoothed over 1.5 s (last frame's); full grade from sky light 7.5 up, so a house with windows keeps the hour's look.
		this.outdoor = Live.b("mcopt.shade.caveGrade", true) ? smooth(0f, 0.5f, this.eyeSky) : 1f;
		if (this.outdoor < 1f) {
			float[] day = keyframe(45f);
			float in = 1f - this.outdoor;
			this.whiteBalance += (day[K_WB] - this.whiteBalance) * in;
			this.contrast += (1.42f * PRESET_CONTRAST[look] - this.contrast) * in;
			this.saturation += (1.08f + PRESET_SAT[look] - this.saturation) * in;
			this.bloomMix += (0.095f * PRESET_BLOOM[look] - this.bloomMix) * in;
		}
		// (1.1) the player's settings (ShadeSettings / Live, 1 = as released): colour, contrast, bloom, the ground mist (user.mist;
		// the haze has its own, user.haze, in the pack), the light's colour depth, the sun's and moon's strength, the sky's fill
		this.saturation *= ShadeSettings.saturation();
		this.contrast *= Live.f(U + "contrast", 1f, 0.7f, 1.4f);
		this.bloomMix *= ShadeSettings.bloom();
		this.mistSigma *= Live.f(U + "mist", 1f, 0f, 3f);
		this.chromaGamma *= Live.f(U + "sunColor", 1f, 0.5f, 1.6f);
		this.whiteBalance += Live.f(U + "temperature", 0f, -60f, 60f); // mired: + warmer, - cooler
		float lightK = f.sky.sunLight ? Live.f(U + "sunLight", 1f, 0.2f, 3f) : Live.f(U + "moonLight", 1f, 0.2f, 4f);
		float skyK = Live.f(U + "skyLight", 1f, 0.2f, 3f);
		for (int i = 0; i < 3; i++) this.ambientTint[i] *= skyK;
		// grade the light (sun or moon) in place: chroma power keeps luminance, deepens the colour
		// Shared sunlight keeps water, shadow tint, clouds and surfaces in the same radiometric scale.
		if (f.naturalLighting > 0f) lightK *= 1f + 0.35f * f.naturalLighting;
		gradeLight(f.sky.light, f.sky.sunLight ? this.chromaGamma : 1f, this.lightMul * lightK);
		look2Pre(f, rain); // (1.2.9 look pass) the new atmosphere's CPU items (Look2; nothing with mcopt.shade.look2=false)
		fantasyPre(f, rain); // (fantasy style) the golden light and the low valley mist (nothing with another style)
		// white balance (mired shift from D65: positive = the image warmer), partial strength
		float mired = 1e6f / 6504f + this.whiteBalance;
		float[] target = blackbody(1e6f / Math.max(mired, 20f)), d65 = blackbody(6504f);
		for (int i = 0; i < 3; i++) this.wbGain[i] = 1f + (target[i] / d65[i] - 1f) * 0.5f;
		float l = luma(this.wbGain[0], this.wbGain[1], this.wbGain[2]);
		for (int i = 0; i < 3; i++) this.wbGain[i] /= l;
		// tone curve through (MID_IN, MID_OUT) and (WHITE, 1)
		float a = this.contrast, d = SHOULDER;
		double wa = Math.pow(WHITE, a), ma = Math.pow(MID_IN, a), wad = Math.pow(WHITE, a * d), mad = Math.pow(MID_IN, a * d);
		this.toneB = (float) ((wa / 1.0 - ma / MID_OUT) / (wad - mad));
		this.toneBeta = (float) (ma / MID_OUT - mad * this.toneB);
		// grade matrices: in = saturation(sat * (1 - inset)) * diag(wb); out = saturation(1 / (1 - 0.6 inset))
		// Keep highlights more saturated in dark caves and at night so torches, lava and soul fire hold rich color cores.
		this.inset = PRESET_INSET[look] * (1f - 0.40f * Math.max(1f - this.outdoor, night));
		float sIn = Math.max(0.05f, this.saturation * (1f - this.inset));
		float sOut = 1f / (1f - 0.6f * this.inset);
		satMatrix(sIn, this.gradeIn);
		for (int r = 0; r < 3; r++) for (int c = 0; c < 3; c++) this.gradeIn[r][c] *= this.wbGain[c];
		satMatrix(sOut, this.gradeOut);
		invert(this.gradeIn, this.gradeInInv);
		invert(this.gradeOut, this.gradeOutInv);
		// exposure reference: M1's eye-adapted exposure (sky model + eye sky light), with the user's compensation
		// overcast is darker than a clear day (rain palette, bible §3.3): -0.7 EV at full rain
		// (1.1) user.nightEv: the player's night brightness, EV added in the dark (the same night weight as the grade's above)
		// (1.2.9, issue #66) the overcast's -0.7 EV only under the sky (outdoor, above)
		float nightEv = Live.f(U + "nightEv", 0f, -2f, 3f);
		this.exposureRef = f.exposure * (float) Math.pow(2, ShadeSettings.ev() + nightEv * night - 0.7f * rain * this.outdoor + this.l2Ev * this.outdoor);
		// (dark nights) ... and the eye keeps adapting while the land is darker than its night: storms, their end, dusk and dawn
		this.darkLift = (float) Math.pow(2, darkNightEv(f, rain, thunder, nightEv));
		this.exposureRef *= this.darkLift;
		this.eyeSky += (f.eyeSkyLight / 15f - this.eyeSky) * (1f - (float) Math.exp(-this.dt / 1.5f));
		// NIGHT.xy are independent gains. The sky shader applies the shared night and weather fade from ShadeFrame.weather.
		this.starBrightness = Live.f(U + "stars", 1f, 0f, 4f);
		// (lunar orbit) the phase angle from the true sun-moon angle while the orbit drives the moon; else vanilla's step of 45 degrees
		this.moonPhaseAngle = LunarOrbit.active() && LunarOrbit.current().realPhase ? (float) LunarOrbit.current().phaseAngle : (float) Math.toRadians(45.0 * Math.floorMod(moonPhaseIndex, 8));
		// celestial frame: e1 = the sun direction, e3 = the (tilted) pole of its path, e2 = e3 x e1
		float t = (float) Math.toRadians(ShadeSky.SUN_TILT);
		float px = 0f, py = (float) -Math.sin(t), pz = (float) Math.cos(t);
		float sx = f.sunDir.x, sy = f.sunDir.y, sz = f.sunDir.z;
		float ex = py * sz - pz * sy, ey = pz * sx - px * sz, ez = px * sy - py * sx;
		// stored so that the shader's celestial[i] (a column in MSL) is e(i+1): it reads them as rows of the world -> star space map
		// (lunar orbit) the lanes the rotation leaves free: 0.w the daytime moon's gain, 1.w the real moon map's atlas size (0 = none), 3.xyz the libration (longitude, latitude, rad)
		// and the mode (1 = the orbit drives the moon: real phase side and eclipses; 0 = vanilla's), 3.w the craters' relief
		LunarOrbit.State lo = LunarOrbit.current();
		boolean lunar = LunarOrbit.active();
		float dayMoon = lunar ? 1f + 3f * Live.f(U + "dayMoon", 1f, 0f, 3f) * smooth(-0.05f, 0.3f, sy) : 1f;
		// 3.z = mode + roll: 0 vanilla's moon, 1 ROTATION (vanilla's phase, the face rolled), 2 the true phase and the Earth's shadow, 3 the same with the
		// real orbit's discs drawn bigger (REALISTIC: the shadow is drawn farther from the moon by the same factor, shadeMoonDisc); the
		// roll rides on it as +-0.4 of its half turn (shade_m2.metal shadeMoonMode / shadeMoonRoll). 2.w: how far a blood moon has turned (shadeBloodDisc)
		float modeLane = !lunar ? 0f : (lo.realPhase ? (lo.mode == LunarOrbit.MODE_REALISTIC ? 3f : 2f) : 1f) + 0.4f * (float) Math.max(-1.0, Math.min(1.0, lo.roll / Math.PI));
		this.celestial.set(sx, sy, sz, dayMoon, ex, ey, ez, ShadeMoonMap.size(), px, py, pz, Math.max(0f, Math.min(1f, f.moonRedExt)),
			lunar ? (float) lo.libLon : 0f, lunar ? (float) lo.libLat : 0f, modeLane, Live.f(U + "moonRelief", 1f, 0f, 3f));
		// border fog radius: vanilla's render distance fog end, unless something moved it away (Distant Horizons: start >= end)
		this.borderRadius = f.fogRenderStart < f.fogRenderEnd && f.fogRenderEnd < 1e5f ? Math.max(f.fogRenderEnd - 8f, 16f) : 0f;
		int bits = 0;
		if (ShadeConfig.HDR) bits |= FEATURE_HDR;
		if (ShadeConfig.BLOOM) bits |= FEATURE_BLOOM;
		if (ShadeConfig.AUTO_EXPOSURE) bits |= FEATURE_AUTO_EXPOSURE;
		// (1.1) live: soft shadows, our sky's sun / moon / stars, the haze, lighting v2 (the shaders test these bits every frame)
		// (2.0.1 opt) at night, 1%-strength moonlight needs no 10-tap PCSS blocker search: 4-tap tent cuts night shadow taps by 60%
		boolean pcss = Live.b("mcopt.shade.pcss", ShadeConfig.PCSS)
			&& (!mcopt.metal.shade.shadow.ShadowPass.lightIsMoon() || Live.b("mcopt.shade.nightPcss", false));
		if (pcss) bits |= FEATURE_PCSS;
		if (Live.b("mcopt.shade.stars", ShadeConfig.STARS)) bits |= FEATURE_STARS;
		if (Live.b("mcopt.shade.haze", ShadeConfig.HAZE)) bits |= FEATURE_HAZE;
		if (Live.b("mcopt.shade.light2", ShadeConfig.LIGHT2)) bits |= FEATURE_LIGHT_V2;
		// (issue #184) the border fog into the sky as drawn below the horizon; true: the horizon row, as before (shade_m2.metal shadeFogAir2)
		if (Live.b("mcopt.shade.fogHorizonClamp", false)) bits |= FEATURE_FOG_HORIZON_CLAMP;
		this.features = bits;
	}

	/**
	 * (pack moon) The sky draws its own moon (mcopt.shade.moon, live); false = Minecraft's, or the resource pack's, is kept and
	 * drawn in HDR behind the clouds (celestial.fs.metal). Unset, it follows "Shader sky" (mcopt.shade.stars), which decided the
	 * moon too before this option existed: a player who had turned the shader's sky off keeps Minecraft's moon.
	 */
	/** (lunar orbit) The sun's and the moon's disc radii in the sky now (rad), at the player's Sun size / Moon size. */
	static float sunDisc() {
		return SUN_DISC * Live.f(U + "sunSize", 1f, 0.25f, 4f);
	}

	static float moonDisc() {
		return MOON_DISC * moonScale();
	}

	/** Moon size (user.moonSize), times a blood moon's night's: the disc the sky draws and the one the orbit's eclipses are worked out with. */
	static float moonScale() {
		return Live.f(U + "moonSize", 1f, 0.25f, 4f) * ShadeBloodMoon.size();
	}

	public static boolean ownMoon() {
		return Live.b("mcopt.shade.moon", Live.b("mcopt.shade.stars", ShadeConfig.STARS));
	}

	private float caveLook;
	private float lichenU0, lichenV0, lichenU1, lichenV1;
	private float lavaStillU0, lavaStillV0, lavaStillU1, lavaStillV1;
	private float lavaFlowU0, lavaFlowV0, lavaFlowU1, lavaFlowV1;
	private float seaLanternU0, seaLanternV0, seaLanternU1, seaLanternV1;
	private float fireflyBushU0, fireflyBushV0, fireflyBushU1, fireflyBushV1;

	void lichenRect(float u0, float v0, float u1, float v1) {
		this.lichenU0 = u0;
		this.lichenV0 = v0;
		this.lichenU1 = u1;
		this.lichenV1 = v1;
	}

	void lavaStillRect(float u0, float v0, float u1, float v1) {
		this.lavaStillU0 = u0;
		this.lavaStillV0 = v0;
		this.lavaStillU1 = u1;
		this.lavaStillV1 = v1;
	}

	// (mcopt.shade.emissive.tint) the sea lantern's atlas sprite UV bounds (u0, v0, u1, v1)
	void seaLanternRect(float u0, float v0, float u1, float v1) {
		this.seaLanternU0 = u0;
		this.seaLanternV0 = v0;
		this.seaLanternU1 = u1;
		this.seaLanternV1 = v1;
	}

	/** (mcopt.shade.fireflies) the atlas sprite of the firefly bush's glowing texels (block/firefly_bush_emissive). */
	void fireflyBushRect(float u0, float v0, float u1, float v1) {
		this.fireflyBushU0 = u0;
		this.fireflyBushV0 = v0;
		this.fireflyBushU1 = u1;
		this.fireflyBushV1 = v1;
	}

	void lavaFlowRect(float u0, float v0, float u1, float v1) {
		this.lavaFlowU0 = u0;
		this.lavaFlowV0 = v0;
		this.lavaFlowU1 = u1;
		this.lavaFlowV1 = v1;
	}

	public float caveLook() {
		return this.caveLook;
	}

	/**
	 * (black hole) mcopt.shade.blackHole, read live: off, small or large. The shadow's angular radius in radians (2 and 4 degrees),
	 * 0 = none: the End sky keeps its eclipse (shade_dims.metal shadeEndSky, shade_m2.metal shadeBlackHole; docs/dev/BLACKHOLE.md).
	 */
	static float blackHoleRadius() {
		return switch (Live.s("mcopt.shade.blackHole", "off")) {
			case "small" -> 0.0349f;
			case "large" -> 0.0698f;
			default -> 0f;
		};
	}

	/**
	 * (look pass) lookEm.x, the glowing blocks' look, read by shade_m2.metal (shadeEmLook, shadeLavaChurn, shadeLavaCore,
	 * shadeBlockCurve), live. Float-exact (< 2^24):
	 * <pre>
	 * bit 0      mcopt.shade.lava.look      (1) lava in its own texture's colours; 0 = the colour ramp before it
	 * bit 1      mcopt.shade.emissive.look  (1) flames, lanterns, glowstone in their own hue; 0 = one fixed orange
	 * bits 2-11  mcopt.shade.lava.churn     x 100, 0..3 (1): the drift of hot patches across lava
	 * bits 12-18 mcopt.shade.lava.core      x 100, 0..1 (1): lava's hottest texels toward a warm white
	 * bit 19     mcopt.shade.light.pool     (0) opt-in steeper outdoor block-light curve (also ColorLights' tune.z sign)
	 * bits 20-22 mcopt.shade.light.ember    x 7, 0..1 (0.6): green albedo toward a warm olive under block light outdoors (shadeEmberWeight)
	 * bit 23     mcopt.shade.emissive.tint  (1) warm emitters' hottest texels keep their tint under white (shadeWarmGlow2)
	 * </pre>
	 */
	static float emissiveLook() {
		int bits = (Live.i("mcopt.shade.lava.look", 1) == 1 ? 1 : 0) | (Live.i("mcopt.shade.emissive.look", 1) == 1 ? 2 : 0);
		int churn = Math.round(Live.f("mcopt.shade.lava.churn", 1f, 0f, 3f) * 100f) & 1023;
		int core = Math.round(Live.f("mcopt.shade.lava.core", 1f, 0f, 1f) * 100f) & 127;
		if (Live.i("mcopt.shade.light.pool", 0) == 1) bits |= 524288; // opt-in steeper outdoor torch pools (shadeBlockCurve)
		int ember = Math.round(Live.f("mcopt.shade.light.ember", 0.6f, 0f, 1f) * 7f) & 7;
		if (Live.i("mcopt.shade.emissive.tint", 1) == 1) bits |= 8388608;
		return bits + 4 * churn + 4096 * core + 1048576 * ember;
	}

	/** pbr3.w: lava's darkest and brightest (% of its own glow) and the noise's patch scale, float-exact (&lt; 2^24). */
	static float lavaRange() {
		int min = Math.round(Live.f("mcopt.shade.lava.min", 1f, 0f, 2f) * 100f);
		int max = Math.round(Live.f("mcopt.shade.lava.max", 1f, 0f, 2f) * 100f);
		int scale = Math.round(Live.f("mcopt.shade.lava.scale", 1.3f, 0.25f, 4f) * 20f);
		return min + 256 * max + 65536 * scale;
	}

	/**
	 * (mcopt.shade.handGlow) handGlow.x / y: what the item in the first-person hand on the screen's right / left side gives off
	 * (ShadeHandGlow.frame, set each frame before the pack; 0 = nothing, and always 0 while the setting is off).
	 * shade_entity.metal shadeHandGlow reads it. Float-exact (< 2^24):
	 * <pre>
	 * bits 0-3   the item's light level (DynLightTable, the placed block's own level for a block item)
	 * bit 4      its light is blue against the torch's, bit 5 green, bit 6 red (as the colour-light volume's addition would be)
	 * bit 7      a lava bucket (its lava texels glow as lava)
	 * bit 8      a sea lantern (its pale texels glow in their own aqua)
	 * bit 9      traced volume available this frame (right word only, set after resolve)
	 * bits 10-13 light level of held lamps at the player (right word only)
	 * </pre>
	 */
	static volatile float handGlowRight, handGlowLeft;

	/** Writes the struct (SIZE bytes) at out's position 0. */
	public void pack(ByteBuffer out, ShadeFrame f) {
		// Restrict the look to low sky access at the eye. Raw skylight clears it on exit while entry follows the smoothed eye.
		float caveStrength = Live.f(CAVE_LOOK_KEY, 0f, 0f, 1f);
		float cave = 0f;
		if (caveStrength > 0f && (this.features & FEATURE_LIGHT_V2) != 0 && f.dimension == ShadeFrame.DIM_OVERWORLD
			&& f.fogType == ShadeFrame.FOG_AIR && !f.underwater && f.fogColor[3] == 0f && f.nightVision == 0f) {
			float eye = Math.max(this.eyeSky, f.eyeSkyLight / 15f);
			cave = caveStrength * (1f - smooth(2f / 15f, 5f / 15f, eye));
		}
		this.caveLook = cave;
		ByteBuffer b = out.duplicate().order(ByteOrder.LITTLE_ENDIAN);
		// without the TAA jitter (a translation in clip space: ShadeTaa.jitter), for passes that want a stable raster
		this.scratchMat.translation(-f.jitterX, -f.jitterY, 0f).mul(f.viewProj).get(VIEW_PROJ, b);
		this.scratchMat.translation(-f.prevJitterX, -f.prevJitterY, 0f).mul(f.prevViewProj).get(PREV_VIEW_PROJ, b);
		this.celestial.get(CELESTIAL, b);
		this.scratchMat.identity().get(CLOUD_SHADOW_VP, b);
		// M3.4 x; FT2 y: Distant Horizons composites straight into the HDR target this frame (dh_far_fade.fs, ShadeDh.directFrame)
		put4(b, WATER_SHADOW, mcopt.metal.shade.water.ShadeWater.shadowSoft(), mcopt.metal.shade.dh.ShadeDh.LOADED
			? mcopt.metal.shade.dh.ShadeDh.directFlag(ShadeConfig.HDR && ShadePost.active() && !ShadeBindings.fallback()) : 0f,
			mcopt.metal.shade.water.ShadeWater.shadowContact(),
			// w (FT2.10): the torch light's caustics on the bottom of water (mcopt.shade.water.torchCaustics, live; 0 = FT2.9)
			Math.max(mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.water.torchCaustics", 1f), 0f));
		// (1.1) user.sunSize / user.moonSize: the discs (and what is masked around them); the soft shadows keep the real sun's size (user0.x)
		// (pack moon) while Minecraft's / the resource pack's moon is kept (mcopt.shade.moon=false, live), z is that texture's disc
		// (PackMoon): the sky hides the stars behind it; the kept quads take the same Sun size / Moon size (USER5)
		float sunSize = Live.f(U + "sunSize", 1f, 0.25f, 4f), moonSize = Live.f(U + "moonSize", 1f, 0.25f, 4f);
		boolean ownMoon = ownMoon(), ownSun = Live.b("mcopt.shade.sun", true);
		// (real moon) in the lunar orbit's REALISTIC mode the discs are the ephemeris's as it has them now (0.2666 and 0.259 degrees on
		// average, each with its distance), drawn at the game's size (LunarOrbit.REALISTIC_DISC_SCALE), times Sun size / Moon size
		boolean realDiscs = ownMoon && LunarOrbit.exactActive();
		// x (issue #216) while Minecraft's / the resource pack's sun is kept (mcopt.shade.sun=false, live): that sun, for the water (PackSun)
		put4(b, SUN_GEOM, ownSun ? (float) Math.toRadians(ShadeSky.SUN_TILT) : PackSun.packed(f.rain), realDiscs ? (float) LunarOrbit.current().sunRadius : SUN_DISC * sunSize,
			realDiscs ? (float) LunarOrbit.current().moonRadius : ownMoon ? moonDisc() * LunarOrbit.sizeScale() : PackMoon.discRadius(moonSize),
			(float) Math.toRadians(this.elevation));
		// w (moon halo): the glow around the moon (user.moonHalo, live; 0 = none, as before)
		put4(b, USER5, ownMoon ? 0f : Live.f("mcopt.shade.moonTexGain", 1f, 0.1f, 10f), sunSize, moonSize, Live.f(U + "moonHalo", 1f, 0f, 4f) * ShadeBloodMoon.glow());
		// (rainbow) x how much of the bow shows this frame: the weather's (after rain, weather.Rainbow) times user.rainbow (live).
		// yz the sun it stands opposite of, along the sun's path (x along the world's x, y up the path): the one it formed under,
		// not this frame's (weather.Rainbow). w the eye's reach under the clouds: the shower's near edge is
		// mcopt.shade.rainbowNear blocks away (live, 60), its far one three times that, and where the clouds' base is nearer
		// along a ray the eye reaches no drop under them; the base's height over the eye in those units (0 with the eye in or
		// over the clouds; all of the bow where these clouds don't draw, and with the key at 0)
		float bowBase = mcopt.metal.shade.clouds.ShadeClouds.layerBase(), bowNear = Live.f("mcopt.shade.rainbowNear", 60f, 0f, 1e6f);
		float bowReach = Float.isNaN(bowBase) || bowNear <= 0f ? 1e6f : Math.max(bowBase - (float) f.cameraY, 0f) / bowNear;
		put4(b, USER6, Rainbow.amount(), Rainbow.placeX(f.sunDir.x), Rainbow.placeY(f.sunDir.x), bowReach);
		// Exact integer in rainbow.x: colour bit, 9-bit secondary loss and two 7-bit percentages.
		int bow = Live.i("mcopt.shade.rainbowColours", 1) == 1 ? 1 : 0;
		bow |= Math.round((1f - Rainbow.secondary()) * 511f) << 1;
		bow |= Math.round(Live.f("mcopt.shade.rainbow.feet", 0f, 0f, 1f) * 100f) << 10;
		bow |= Math.round(Live.f("mcopt.shade.rainbow.shadows", 0f, 0f, 1f) * 100f) << 17;
		put4(b, RAINBOW, bow, Live.f("mcopt.shade.rainbowLand", 1f, 0f, 2f), bowNear, 0f);
		float skyRain = f.skyRain();
		put4(b, AMBIENT_ART, this.ambientTint[0], this.ambientTint[1], this.ambientTint[2], 0.06f * (1f - 0.7f * skyRain) * Live.f(U + "bounce", 1f, 0f, 4f) * this.l2Bounce);
		put4(b, BOUNCE, 0.62f, 0.56f, 0.44f, 0f);
		// w (1.1): the water's clarity (ShadeSettings: its absorption divided by it; 1 = as released; was the unused scene contrast)
		put4(b, GRADE0, 0f, this.saturation, (ShadeSettings.look() == 1 ? 0.18f : Realistic.style() ? 0.04f : 0.10f) * Live.f(U + "vibrance", 1f, 0f, 4f), ShadeSettings.clarity());
		put4(b, GRADE1, this.wbGain[0], this.wbGain[1], this.wbGain[2],
			0.55f * (0.15f + 0.85f * this.outdoor) * Live.f(U + "purkinje", 1f, 0f, 2f)); // (1.1) user.purkinje: the night's blue shift
		float dark = Math.max(1f - this.outdoor, 1f - smooth(-10f, -2f, this.elevation));
		put4(b, GRADE2, 0f, 0f, 0f, 0.0025f * (1f - Math.max(0.68f * dark, 0.72f * cave)));
		put4(b, GRADE3, 1f, 1f, 1f, this.inset);
		put4(b, TONEMAP, this.contrast, SHOULDER, this.toneB, this.toneBeta);
		float inverseMax = Math.min(0.80f, 0.95f / (this.toneB * SHOULDER));
		put4(b, OUTPUT, 1f, 1f, 1f, inverseMax);
		// w (FT2.11): moving water's look (mcopt.shade.water.falls, live, 0..2; 0 = FT2.10): ripples sliding down falling water's sides and
		// streaky, rougher currents (water.metal shadeWaterFallNormal / shadeWaterAlong); the bloom never used w (lens dirt, reserved)
		// x: the bloom's base mix. z: the fog glow (the extra bloom where the haze or the mist has dimmed the pixel), scaled by
		// the player's mcopt.shade.user.fogGlow (1 = as released): the "the distance glows" look. At 0 the bloom stays a glow
		// around bright things and no longer thickens the air, which is what a look whose light comes from the fog's own motes
		// wants (the motes are picked up by the base mix, as any other light of the scene).
		float caveAirDensity = 1f - 0.7f * cave;
		put4(b, BLOOM, this.bloomMix, PRESET_SPECTRUM[ShadeSettings.look()], 0.06f * (1f + this.rainFog) * Live.f(U + "fogGlow", 1f, 0f, 3f) * caveAirDensity,
			Math.min(Math.max(mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.water.falls", 1f), 0f), 2f));
		float haze = (1f + 1.0f * this.rainFog) * ShadeSettings.haze();
		// (cloudlike fog, mcopt.metal.shade.fog) While the marcher is the fog, the analytic haze stands down: the scene is already
		// fogged by the march's own extinction, and letting both run would put two extinctions on the far field (the "milky
		// veil" the look was tuned away from, doubled). hazeScale is 1 with the module off or not the fog this frame, so nothing
		// changes for it.
		//
		// The weight does NOT follow the march's density any more. It used to, so that a low sigma would not snap the analytic
		// haze off while the march added almost nothing; but that made a thin bank - or a fog burnt off at 9 am - hand the
		// distance back to a haze nobody had been seeing, so the fog vanished and a veil appeared in its place. Now the module
		// either owns the distance or it does not (ShadeFog.weight: 0 when it is not the fog, 1 inside its band, fading out over
		// 24 blocks above the band and 16 below it, where one slab of air can no longer fog the whole view).
		// NOTE this scales what the FINAL PASS fogs with only: hazeSigmaLuma() deliberately stays unscaled, because the
		// volumetric light's shafts must keep carving a medium of the old density even while the analytic fog stands down
		// (zeroing it there would silently switch the god rays off).
		float fogWeight = Math.clamp(mcopt.metal.shade.fog.ShadeFog.weight(), 0f, 1f);
		float hazeScale = 1f - fogWeight * (1f - Math.clamp(mcopt.metal.shade.fog.FogDefaults.live("hazeResidual"), 0f, 1f));
		// (the fog's mode) OFF means no fog of any kind, so the analytic haze goes to zero here too. Classic leaves it alone
		// (weight() is 0 in that mode, so hazeScale is 1: the haze IS the classic fog). The mode is read here, live: this pack
		// runs BEFORE ShadeFog.frame() in the frame, so a cached mode would be a frame behind the player's switch.
		int fogMode = mcopt.metal.shade.ShadeSettings.fog();
		boolean fogOff = fogMode == ShadeSettings.FOG_OFF;
		if (fogOff) hazeScale = 0f;
		hazeScale *= caveAirDensity;
		float neutral = hazeNeutral();
		put4(b, FOG_R, hazeSigma(0, neutral) * haze * hazeScale, hazeSigma(1, neutral) * haze * hazeScale, hazeSigma(2, neutral) * haze * hazeScale, HAZE_H);
		// (FT2.7, audit idx 49) the mist's albedo goes to 0.6 with the rain as its other terms do, linearly: a step at rain 0.5 cut its
		// in-scatter (aM / (1 - aM / 2)) by half in one frame, the fog popped darker as the rain came in
		// (fantasy style) the mist layer sits lower and reaches higher, so valleys, rivers and forest floors gather it and the hills
		// above stay clear (fantasyMistBase / fantasyMistHeight; 0 / 1 in the other styles)
		// The ground mist is its OWN layer and is NOT scaled by hazeScale: it is the low mist in the valleys, not the haze's
		// distance, and it stays in the volumetric mode (where the haze stands down) exactly as it did before this module. Only
		// the fog's OFF mode takes it away, since that means no fog at all.
		put4(b, FOG_M, this.mistSigma * 1e-3f * MIST_SCALE * (fogOff ? 0f : caveAirDensity), MIST_H * (1f + 2f * this.rainFog) * this.fantasyMistHeight,
			SEA + MIST_BASE + this.fantasyMistBase, MIST_ALBEDO + (0.6f - MIST_ALBEDO) * Math.min(this.rainFog, 1f));
		// w: the haze's evening glow, its strength times its bell around the sun's elevation (-1 degree, 2.5 wide): the same for
		// every pixel, so made here once instead of in shadeHazeInscatter per pixel (2026-10-08 optimisation)
		double glowBell = Math.exp(-Math.pow((this.elevation + 1.0) / 2.5, 2.0));
		double glow = 0.6 * (1f - skyRain) * glowBell;
		// (2026-11 godrays, C4) with the golden-hour mist (goldenMist, see update) Photon's evening glow too: up to 2 x goldenMist
		// around a sun 1 degree below the horizon (x3 at goldenMist 1, ours x1.6), whichever is more. Adapted from Photon Shaders by
		// Benjamin Stott ("sixthsurge"), MIT License, commit 26c2906e: include/fog/air_fog_vl.glsl (evening_glow)
		if (this.goldenMist > 0f) {
			double sy = Math.sin(Math.toRadians(this.elevation));
			glow = Math.max(glow, (1f - skyRain) * this.goldenMist * 2.0 * linearStep(0.05f, 1f, (float) Math.exp(-300.0 * (sy + 0.02) * (sy + 0.02))));
		}
		// (1.1) user.borderFog: where the render distance's fog starts (share of its radius; 0.78 as released); user.eveningGlow
		float border = Live.f(U + "borderFog", 0.78f, 0.3f, 0.97f);
		float borderFrac = this.rainFog > 0f ? border - 0.18f * this.rainFog * (border / 0.78f) : border;
		leanBorderStart = this.borderRadius > 0f ? Math.max(0f, borderFrac * this.borderRadius - 1f) : 0f;
		put4(b, FOG_MISC, SEA + HAZE_BASE, borderFrac, this.borderRadius,
			(float) glow * Live.f(U + "eveningGlow", 1f, 0f, 3f));
		// (1.1) was the volumetric light's reserved slot (read by no shader; ShadeVl has its own parameters): the water colour the
		// player chose (ShadeSettings), linear rgb and its weight (0 = the biome's own colour)
		ShadeSettings.waterTint(this.waterTint);
		put4(b, VL, this.waterTint[0], this.waterTint[1], this.waterTint[2], this.waterTint[3]);
		// (FT2.10) x: the cave air's own glow (mcopt.shade.caveFog, live: the share of the minimum cave light the air in a cave
		// scatters, neutral grey; 0 = the haze in a cave only dims, toward black); z: how far the reflections of water the sky
		// doesn't light follow its ripples (mcopt.shade.water.caveRipples, live, 0..1; 0 = FT2.9); y: the share of its surroundings
		// (the sky's shape in the place's light) in those reflections (mcopt.shade.water.caveSky, live, 0..1; 0 = FT2.9; 0.5: the
		// ripples show like a lake's and the water keeps its blue, ft210-t8; at 1 the warm reflections turned it brown)
		put4(b, EYE, Math.max(mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.caveFog", 0.22f), 0f) * (1f - 0.5f * cave),
			Math.min(Math.max(mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.water.caveSky", 0.5f), 0f), 1f),
			Math.min(Math.max(mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.water.caveRipples", 1f), 0f), 1f), this.eyeSky);
		put4(b, SKY_GOLD_H, this.skyGold[0], this.skyGold[1], this.skyGold[2], ShadeSky.sunsetArt ? 1f : 0f); // w: M3 sunset art
		put4(b, SKY_GOLD_Z, this.skyGold[3], this.skyGold[4], this.skyGold[5], this.skyRose);
		put4(b, NIGHT, this.starBrightness, Live.f(U + "milkyWay", 1f, 0f, 4f), 0f, this.moonPhaseAngle); // (1.1) y: user.milkyWay
		put4(b, RENDER_SCALE, f.renderScale, (float) (Math.log(f.mipScale) / Math.log(2)), f.width, f.height);
		// at night the meter may brighten less (night stays night: the reference is already lifted for it)
		// (1.2.9, issue #66) only under the sky (outdoor): in a cave the night's tighter bound kept torch-lit tunnels ~1.4x darker than at noon
		// The End's dark sky dominates the meter. Limit the lift so the islands retain their colour.
		float evUp = meterUp(f, this.elevation);
		if (f.dimension == ShadeFrame.DIM_END) evUp = Math.min(evUp, 0.35f);
		// (1.1) user.exposureSpeed: how fast the eye adapts (2 = twice as fast)
		float speed = Live.f(U + "exposureSpeed", 1f, 0.2f, 5f);
		float tauUp = TAU_UP, tauDown = TAU_DOWN;
		if (f.naturalLighting > 0f) {
			float blend = Math.min(f.naturalLighting, 1f), extra = Math.max(f.naturalLighting - 1f, 0f);
			tauUp += blend * (2.5f + extra - tauUp);
			tauDown += blend * (0.45f - 0.1f * extra - tauDown);
		}
		put4(b, EXPOSURE_CFG, EV_DOWN, evUp, tauUp / speed, tauDown / speed);
		put4(b, DT, this.dt, f.gameTimeSeconds, cave, this.rising);
		// (FT2.8, audit idx 78) x the aurora's, End sky's and Nether fog's clock; (FT2.9) mcopt.shade.caveAir (true; read every frame,
		// false = FT2.8.1): y the sky light the air around the camera gets (from the eye's, smoothed: all of it from 10 of 15 up, none
		// at 2 and below; each leaf layer above takes 1, and under a canopy the forest air already has its own share: the morning
		// forest's god-ray pose lost 3 % of its light with the eye's value straight), z 1 = no hard steps in the haze
		// w (FT2.10, mcopt.shade.caveAir.sun, true; read every frame, false = FT2.9): the sunlight the air around the camera gets, the
		// same share: in a cave the haze still glowed in the sun's colour (red-orange at sunset, yellow toward the low sun: Gael
		// 2026-10-10), because the shadows may take at most 70 % of a surface's light out of it (mcopt.shade.vl.airFloor) and the
		// shadow map doesn't reach every cave. Photon fades its air fog out below sea level, Complementary and BSL by the eye's sky light
		boolean caveAir = !"false".equalsIgnoreCase(System.getProperty("mcopt.shade.caveAir", "true").trim());
		boolean caveSun = caveAir && !"false".equalsIgnoreCase(System.getProperty("mcopt.shade.caveAir.sun", "true").trim());
		float airSky = caveAir ? smooth(2f / 15f, 10f / 15f, this.eyeSky) : 1f;
		caveAirOff = caveSun && airSky <= 0f; // (1.2.7, audit P5: ShadeVl.pack)
		put4(b, CLOCK2, f.skyTime, airSky, caveAir ? 1f : 0f, caveSun ? airSky : 1f);
		// (star twinkle) bits 23-29 of the feature lane: user.starTwinkle in signed steps of 5 % around 100 % (0 = as released;
		// shade_m2.metal shadeStarTwinkle). Bit 30: (night depth) mcopt.shade.nightDepth, off as released, 10 or 20 (per cent; bit 8
		// with it for 20). The modules that add their bits afterwards read the lane back and keep these
		int twinkle = Math.round(Live.f(U + "starTwinkle", 1f, 0f, 4f) * 20f) - 20;
		String depth = Live.s("mcopt.shade.nightDepth", "off");
		int night = "20".equals(depth) ? 1 << 30 | 256 : "10".equals(depth) || "true".equals(depth) ? 1 << 30 : 0;
		// bit 9: (night horizon) mcopt.shade.nightHorizon, off as released (ShadeFrame packs its darkening of the far land)
		if (nightHorizon()) night |= 512;
		b.putInt(TIER, ShadeConfig.TIER).putInt(TIER + 4, this.features | (twinkle & 127) << 23 | night).putInt(TIER + 8, ShadeSettings.look())
			.putInt(TIER + 12, f.debug);
		putRows(b, GRADE_IN, this.gradeIn);
		putRows(b, GRADE_OUT, this.gradeOut);
		putRows(b, GRADE_IN_INV, this.gradeInInv);
		putRows(b, GRADE_OUT_INV, this.gradeOutInv);
		// The grade matrices use only xyz. Keep the atlas bounds and sparkle controls in their spare lanes.
		if (cave > 0f) {
			b.putFloat(GRADE_IN + 12, this.lichenU0);
			b.putFloat(GRADE_IN + 28, this.lichenV0);
			b.putFloat(GRADE_IN + 44, this.lichenU1);
			b.putFloat(GRADE_OUT + 12, this.lichenV1);
		}
		float gemStrength = ShadePbr.oreStrength();
		if (gemStrength > 0f) {
			// Integrating speed keeps the phase continuous when the slider changes.
			this.gemSparklePhase = (this.gemSparklePhase + this.dt * 0.55 * ShadePbr.gemSparkleSpeed()) % 1.0;
			b.putFloat(GRADE_IN_INV + 12, (float) this.gemSparklePhase);
			b.putFloat(GRADE_IN_INV + 28, ShadePbr.gemSparkleSensitivity());
			b.putFloat(GRADE_OUT_INV + 12, gemStrength);
			b.putFloat(GRADE_OUT_INV + 44, ShadePbr.oreRange());
		} else {
			b.putFloat(GRADE_IN_INV + 12, 0f);
			b.putFloat(GRADE_IN_INV + 28, 0f);
			b.putFloat(GRADE_OUT_INV + 12, 0f);
			b.putFloat(GRADE_OUT_INV + 44, 0f);
		}
		b.putFloat(GRADE_OUT_INV + 28, ShadePbr.oreGlowStrength());
		ShadeSelfLit.pack(b, this.selfLitClock); // (self-lit mobs, the glow squid) RAINBOW + 12, GRADE_OUT + 28 / + 44, GRADE_IN_INV + 44
		// (1.1) live: mcopt.shade.exposure (auto | fixed) and user.autoExposure (how much of the metered scene the exposure follows)
		float lambda = meterShare() * this.l2Lambda;
		put4(b, EXPOSURE_REF, this.exposureRef, lambda, METER_KEY, this.snapExposure ? 1f : 0f);
		this.snapped = this.snapExposure;
		this.snapExposure = false;
		// (1.1) the player's settings for the shaders (shade_look.metal user0..3)
		// user0: x the soft shadows' sun radius (rad: the real sun's x user.shadowSoftness; shade_m2 PCSS), y the vignette's strength
		// (0.12 as released, x user.vignette), z leaves' and plants' light through them (user.leafLight), w glowing blocks (user.emissive)
		put4(b, USER0, SUN_RADIUS * Live.f(U + "shadowSoftness", 1f, 0.25f, 4f) * ShadeSky.eclipseSharpness(f.sunVisible, Live.f(U + "eclipseSharp", 1f, 0f, 1f)), 0.12f * Live.f(U + "vignette", 1f, 0f, 4f),
			Live.f(U + "leafLight", 1f, 0f, 3f), Live.f(U + "emissive", 1f, 0f, 3f));
		// user1: x Distant Horizons' far water: its reflections' strength (= the near water's, user waterReflect), y its screen-space
		// part (1 on, 0 = the player's "sky only"), z the near water's foam (user.foam), w its refraction (user.refraction)
		put4(b, USER1, ShadeSettings.reflect(), (ShadeSettings.ssr() ? 1f : 0f) + 2f * dhFlags() + 256f * dhStarRefl() + 65536f * starFixed(), // y: bit 0 the far water's screen-space part, bits 1-5 dhFlags, 8-15 dhStarRefl
			Live.f(U + "foam", 1f, 0f, 3f), Live.f(U + "refraction", 1f, 0f, 3f));
		// user2: x the sun's glint on water (user.glint), y beacon radiance, z (candidate 6) Distant Horizons' sea: the swell's strength
		// (ShadeWater.dhSwell, 0 = flat), w its share in the mirrored direction (= the near water's mcopt.shade.water.swellRefl)
		put4(b, USER2, Live.f(U + "glint", 1f, 0f, 3f), Live.f("mcopt.shade.beaconBrightness", 1f, 1f, 8f),
			mcopt.metal.shade.water.ShadeWater.dhSwell, Live.f("mcopt.shade.water.swellRefl", 0.45f, 0f, 1f));
		// x: daylight contrast strength 0..2. Zero preserves Current; 1 retains the original Natural look.
		put4(b, USER3, f.naturalLighting, ShadePbr.strength("normal"), ShadePbr.strength("specular"), ShadePbr.strength("emission"));
		// (1.2.9) x: the haze and the mist over the sky too (mcopt.shade.skyHaze, live; false = 1.2.8: none on the sky)
		// y (issue #67): > 0 = Minecraft's sun (the resource pack's texture) instead of the sky's own disc (mcopt.shade.sun=false, live),
		// its HDR gain over the sun's colour (mcopt.shade.sunTexGain, live; celestial.fs.metal; the sky's disc is x160 at its centre)
		// (candidate 6: 3 = default, as 2 but into a soft image of the clouds until the last quarter of the fade)
		// z (1.2.9): how the border fog shows the clouds behind distant terrain (shade_m2.metal shadeFogAir2; mcopt.shade.clouds.fogBlend,
		// live: 0 = FT2.10's late ramp, 1 = from the fog's start, 2 = late only toward a low sun)
		// (candidate 3) mcopt.shade.skyHazeMode (live): 1 = the haze over the sky too (candidates 1-2, +0.23 ms), 2 = default: the
		// terrain's haze fades out across the border fog instead (no cost on the sky); mcopt.shade.skyHaze=false = 1.2.8
		put4(b, USER4, Live.b("mcopt.shade.skyHaze", true) ? Live.f("mcopt.shade.skyHazeMode", 2f, 0f, 2f) : 0f, ownSun ? 0f : Live.f("mcopt.shade.sunTexGain", 15f, 1f, 400f),
			Math.round(Live.f("mcopt.shade.clouds.fogBlend", 3f, 0f, 3f)), Live.f("mcopt.shade.mistSun", 1f, 0.25f, 4f));
		// (1.2.9 look pass, Look2) a: x the foliage sheen, y the side faces' extra darkening, z the sheen's share of the plant's hue (shade_m2.metal shadeLit2), w reserved; b: rgb the sky's gain (sky_lut.metal), w reserved
		// w (candidate 4): the sheen and the side faces' darkening only near the camera (mcopt.shade.look2.nearEnd, live, blocks; 0 = everywhere)
		put4(b, LOOK2A, this.l2Sheen, this.l2Face, Look2.v("sheenHue", 0.75f, 0f, 1f), Look2.v("nearEnd", 80f, 0f, 512f));
		// w (candidate 8): the soft shadows' smallest penumbra, blocks (mcopt.shade.shadowMinBlur, live; 0 = 1.2.8's crisp contact shadows)
		put4(b, LOOK2B, this.l2Sky[0], this.l2Sky[1], this.l2Sky[2], Live.f("mcopt.shade.shadowMinBlur", 0.1f, 0f, 0.5f) * ShadeSky.eclipseSharpness(f.sunVisible, Live.f(U + "eclipseSharp", 1f, 0f, 1f))); // (eclipse light) sharper with the crescent
		// (fantasy style, shade_m2.metal) x the soft terminator's softness, y the violet fill the shaded side keeps, z the block
		// light's extra reach (all 0 with another style: its exact numbers)
		put4(b, FANTASY, Fantasy.k("softness") * Fantasy.v("terminator", 0.85f, 0f, 1f),
			Fantasy.k("shadowTint") * Fantasy.v("shadeFill", 0.55f, 0f, 1f), Fantasy.k("blockLight") * Fantasy.v("torchReach", 0.5f, 0f, 1f),
			cave > 0f ? Live.f(CAVE_GLOW_KEY, 1f, 0f, 2f) : 0f);
		// (fantasy style, post; ShadePainterly and the final pass) x the split-tone grade's strength (0 with another style: their
		// exact numbers), y the shadow toe's lift (the black floor's multiplier: 1 = as released), z the bloom-vignette coupling,
		// w the pastel sky (sky_lut.metal: the chroma pulled out of the sky toward a pale violet-white at the same luminance)
		put4(b, FANTASY_POST, Fantasy.style() ? Fantasy.pct("splitTone", 0.45f, 0f, 1f) : 0f,
			Fantasy.style() ? Fantasy.pct("shadowLift", 1.6f, 0f, 4f) : 1f, Fantasy.style() ? Fantasy.pct("bloomVignette", 0.7f, 0f, 1f) : 0f,
			Fantasy.style() ? Fantasy.pct("pastelSky", 0f, 0f, 1f) : 0f);
		// (fantasy style, magic) x the iridescent rim, y the glowing mist, z the drifting motes, w the bloom chain's
		// chromatic dispersion. All 0 with another style: their exact numbers.
		// The rim's and the motes' hues (cyan->violet, blue) are the style's identity and live in the shader; only their
		// strengths are the player's, so each knob is one number and the shader has one branch.
		// The mist glow and the motes are 0 by default: they are opt-in effects (the look's value is 0, the profile sets
		// them), and at 0 the final pass skips them with one compare and draws exactly what it drew before they existed.
		put4(b, FANTASY_MAGIC, Fantasy.magic("iridescence", 0.5f), Fantasy.magic("mistGlow", 0f),
			Fantasy.magic("motes", 0f), Fantasy.magic("bloomDispersion", 0.5f));
		put4(b, LAVA_STILL, this.lavaStillU0, this.lavaStillV0, this.lavaStillU1, this.lavaStillV1);
		put4(b, LAVA_FLOW, this.lavaFlowU0, this.lavaFlowV0, this.lavaFlowU1, this.lavaFlowV1);
		// y: (grade.hueKeep) the final pass's hue-keeping display transform (shade_look.metal shadeDisplayFinal; 0 = the old look)
		// z, w: (black hole) its shadow's angular radius (rad, 0 = none) and its disk's brightness (shade_m2.metal shadeBlackHole)
		put4(b, LOOK_EM, emissiveLook(), Live.f("mcopt.shade.grade.hueKeep", PRESET_HUE_KEEP[ShadeSettings.look()], 0f, 1f), blackHoleRadius(),
			Live.f(U + "blackHoleDisk", 1f, 0f, 4f));
		put4(b, SEA_LANTERN, this.seaLanternU0, this.seaLanternV0, this.seaLanternU1, this.seaLanternV1);
		if (ShadeFireflies.on()) {
			put4(b, FIREFLY_BUSH, this.fireflyBushU0, this.fireflyBushV0, this.fireflyBushU1, this.fireflyBushV1);
			put4(b, FIREFLY_LOOK, ShadeFireflies.packedColour(), ShadeFireflies.packedLevel(), ShadeFireflies.speed(), 0f);
		} else {
			put4(b, FIREFLY_BUSH, 0f, 0f, 0f, 0f);
			put4(b, FIREFLY_LOOK, 0f, 0f, 0f, 0f);
		}
		if (ShadeExperimental.PTGI) { // publication and capture opt this frame in after packing: a recycled ring slot starts inactive
			put4(b, GI_SCENE, 0f, 0f, 0f, 0f);
			put4(b, GI_CONTROL, 0f, 0f, 0f, 0f);
		}
		// x strength, y gate, z roughness cut-off, w blur scale (live when compiled in)
		if (ShadePbr.SSR) ShadePbr.packSsr(b, PBR_SSR);
		// (realistic) the rest of the labPBR material model (terrain_own.metal): x the hard-coded metals' conductor Fresnel, y the
		// porosity's share of the wet darkening, z the subsurface scattering, w single tap for built-in maps. x-z are 0
		// without a labPBR pack; y-z default on with the Realistic style only (ShadePbr.extra); x
		// off by default: packs paint the metal's colour into the albedo, and n, k's paler colours read wrong next to it (gold
		// pale green under a blue sky, copper near white: in-game A/B ab3, 2026-12-07; the labPBR page notes that many packs'
		// shaders treat 230-255 as 255, "albedo = F0", which is what x = 0 keeps)
		put4(b, PBR2, ShadePbr.extra("metals", false), ShadePbr.extra("porosity", Realistic.style()),
			ShadePbr.extra("sss", Realistic.style()), Live.b("mcopt.shade.pbr.singleTap", ShadePbr.builtinOnly()) ? 1f : 0f);
		// (realistic) the soft block edges (shade_edges.metal): strength and width, and the occupancy window they read (0 = off)
		mcopt.metal.shade.light.OccWindow.get(this.occWindow);
		float edges = this.occWindow[3] != 0 ? Realistic.edges() : 0f;
		float noise = Live.f("mcopt.shade.lava.noise", 0f, 0f, 2f);
		put4(b, PBR3, noise, edges, Realistic.edgeWidth(), noise > 0f ? lavaRange() : 0f);
		b.putInt(OCC_ORIGIN, this.occWindow[0]).putInt(OCC_ORIGIN + 4, this.occWindow[1]).putInt(OCC_ORIGIN + 8, this.occWindow[2])
			.putInt(OCC_ORIGIN + 12, edges > 0f ? 1 : 0);
		// (realistic) parallax occlusion mapping with the labPBR height (terrain_own.metal soPom)
		ShadePbr.pom(this.pom);
		put4(b, POM, this.pom[0], this.pom[1], this.pom[2], this.pom[3]);
		put4(b, WATER_SKY, 1f - Live.f("mcopt.shade.water.snell", 1f, 0f, 1f), ForeignSky.now() ? 1f : 0f, ForeignSky.now() ? ForeignSky.fog() : 0f, 0f);
		put4(b, HAND_GLOW, handGlowRight, handGlowLeft, 0f, dhHaze());
		// ShadeAo.begin publishes x after validating the previous frame. Clear it on every ring slot reuse.
		put4(b, SURFACE_FX, 0f, Live.f("mcopt.shade.snowGlow", 0f, 0f, 3f), Live.f("mcopt.shade.entityRim", 0f, 0f, 2f), 0f);
		if (f.dimension == ShadeFrame.DIM_END) {
			put4(b, END_FX, Live.f("mcopt.shade.endGalaxies", 0f, 0f, 2f), Live.f("mcopt.shade.dims.endFog", 0f, 0f, 2f),
				Live.f("mcopt.shade.endVoid", 0f, 0f, 2f), 0f);
		} else put4(b, END_FX, 0f, 0f, 0f, 0f);
		mcopt.metal.shade.weather.ShadeWeather.pack(b); // M3 weather: wet, wind, flash
		// (dark nights) a lightning flash is light, not something the eye adapts to in a quarter of a second: as strong on the
		// picture as it was before the eye opened up for the storm night
		if (this.darkLift > 1f) b.putFloat(FLASH + 12, b.getFloat(FLASH + 12) / this.darkLift);
	}

	/** user1.y bit 16 (mcopt.shade.water.starReflFixed, live, on; used below starRefl 100): the stars mirrored once, by the flat face. */
	private static int starFixed() {
		return Live.b("mcopt.shade.water.starReflFixed", true) ? 1 : 0;
	}

	/** user1.y bits 8-15: 0 = the far sea mirrors the stars as before, else ShadeWater.starReflCode (dh_terrain.fs.metal dhWaterReflection, dhWaterStar). */
	private static int dhStarRefl() {
		return mcopt.metal.shade.water.ShadeWater.starReflCode();
	}

	/** Live flags in user1.y above its bit 0 (an exact small float), shared by the two terrain libraries and DH's HDR copy (shade_look.metal). */
	private static int dhFlags() {
		if (!mcopt.metal.shade.dh.ShadeDh.LIGHT) return 0;
		boolean water = Live.b("mcopt.shade.dh.water", true);
		return (Live.b("mcopt.shade.dh.grass", true) ? 1 : 0)
			| (water && Live.b("mcopt.shade.dh.absorption", true) ? 2 : 0)
			| (water && Live.b("mcopt.shade.dh.shore", true) ? 4 : 0)
			| (Math.clamp(Live.i("mcopt.shade.dh.debug", 0), 0, 3) << 3)
			| (Live.b("mcopt.shade.dh.glow", true) ? 32 : 0);
	}

	private final float[] pom = new float[4];

	/** (dark nights) What darkNightEv multiplied the exposure reference by this frame (1 = nothing). */
	private float darkLift = 1f;
	/** (dark nights) This night's clear midnight, the moon at its highest: its own result, so it keeps its own cache (ShadeSky.compute). */
	private final ShadeSky.Result midnight = new ShadeSky.Result();
	private ShadeSky.Sky midnightSky;
	private final LunarOrbit.State midnightState = new LunarOrbit.State(); // (lunar orbit) tonight's midnight moon

	/**
	 * (dark nights) Stops of exposure the eye gains while the land under the open sky is darker than its night. Every night's
	 * exposure sits pinned at ShadeSky.EXPOSURE_MAX with the meter's +0.6 EV on top, so whatever takes light away from there on
	 * lands on the picture whole and the land reads black. Measured in game (picture mean of 255, black at 16; the ground close by
	 * on a clear night 27 at the full moon, 18 at the new): a rainy night (85 % of the moonlight gone, the closed deck's shadow,
	 * the overcast's -0.7 EV in update) 16.0 to 16.4; the minute after the rain, while its deck still covers the moon, 17.2 to
	 * 18.0, and 27 only two minutes on; and every dusk and dawn 18.5 under a full moon: the meter may add 1.75 EV while the sun
	 * is near the horizon and 0.6 at night (meterUp), an allowance that leaves between 2 and 10 degrees of sun under the horizon,
	 * while the moon's light only comes in from 6 to 13 and grows with its height. The eye now keeps adapting until the ground's
	 * own light (the moon's or the sun's under the clouds, the sky's, the game's Brightness) reaches a level: DARK_CLEAR of the
	 * same night's clear midnight, so a night stays about as bright from dusk to dawn and under its clouds as its moon makes it,
	 * and at least DARK_STORM; in rain DARK_STORM whatever the moon. Nothing while the ground is brighter than that (by day, in
	 * the twilight the meter still covers, at midnight under a clear sky), nothing in a cave, nothing outside the overworld. The
	 * levels stand above the look's own darkening of the evening and of the rain (l2Ev): those keep working on everything
	 * brighter. mcopt.shade.user.darkAdapt (live): the levels' multiplier, 0 = the nights as they were. Call after the light is
	 * graded (f.sky.light carries its multipliers; the midnight's moon gets the night's here). nightEv: the player's night
	 * brightness.
	 */
	private float darkNightEv(ShadeFrame f, float rain, float thunder, float nightEv) {
		float amount = Live.f(U + "darkAdapt", 1f, 0f, 2f);
		if (this.outdoor <= 0f || amount <= 0f || f.dimension != ShadeFrame.DIM_OVERWORLD) return 0f;
		// the night's clear midnight: the sun straight under and the moon where it stands at that midnight. Opposite the sun for vanilla's;
		// on the lunar orbit (true phase) where the orbit puts it tonight, lit as it will be, so a moonless night has its own reference and
		// the eclipse (moonLit) stays in it (exposure doesn't lift it back); so does the red of it or of a blood moon (ShadeSky.moonTint)
		double[] sun = new double[3];
		ShadeSky.celestial(Math.PI, sun);
		double[] md = {-sun[0], -sun[1], -sun[2]};
		float midPhase = f.moonPhase;
		if (LunarOrbit.active() && LunarOrbit.current().realPhase) {
			LunarOrbit.midnight(LunarOrbit.current(), this.midnightState);
			md = this.midnightState.dir;
			midPhase = (float) (this.midnightState.lit * f.moonLit);
		}
		if (this.midnightSky == null || this.midnightSky.moonPhase() != midPhase || this.midnightSky.moonLit() != f.moonLit
			|| Math.abs(this.midnightSky.moonX() - md[0]) > 1e-4 || Math.abs(this.midnightSky.moonY() - md[1]) > 1e-4 || Math.abs(this.midnightSky.moonZ() - md[2]) > 1e-4) {
			this.midnightSky = new ShadeSky.Sky((float) sun[0], (float) sun[1], (float) sun[2], (float) md[0], (float) md[1], (float) md[2], midPhase, 0f, 0f,
				1f, f.moonLit);
		}
		ShadeSky.Result s = f.sky, m = this.midnight;
		ShadeSky.compute(this.midnightSky, m);
		float moonGain = KEYS[0][K_LIGHT] * Live.f(U + "moonLight", 1f, 0.2f, 4f) * (1f + 0.35f * f.naturalLighting); // as update grades it
		float clear = Math.max(DARK_CLEAR * (moonGain * ShadeSky.luma(m.light[0], m.light[1], m.light[2]) * Math.max(m.lightDir[1], 0f)
			+ ShadeSky.luma(m.ambientSky[0], m.ambientSky[1], m.ambientSky[2]) + f.minAmbient), DARK_STORM);
		float want = (clear + (DARK_STORM * (1f + DARK_THUNDER * thunder) - clear) * rain) * amount;
		// the clouds' shadow on the light (ShadeFrame.cloudShade), faded out toward a low light as CloudParams.shadowStrength is
		float shade = f.cloudShade * smooth(0.04f, 0.18f, s.lightDir[1]);
		float ground = ShadeSky.luma(s.light[0], s.light[1], s.light[2]) * Math.max(s.lightDir[1], 0f) * (1f - shade)
			+ ShadeSky.luma(s.ambientSky[0], s.ambientSky[1], s.ambientSky[2]) + f.minAmbient;
		// the night's own exposure: the cap every night sits at, with the player's EV
		float night = ShadeSky.EXPOSURE_MAX * (1f + f.nightVision) * (float) Math.pow(2, ShadeSettings.ev() + nightEv);
		// the meter's part of the picture's exposure, now and at night: in a dark scene all it may add, or its share of the scene's stops
		float share = meterShare();
		float meterNow = Math.min(meterUp(f, this.elevation), share * this.l2Lambda * DARK_SCENE_EV), meterNight = Math.min(meterUp(f, -90f), share * DARK_SCENE_EV);
		float ev = (float) (Math.log(want * night / Math.max(this.exposureRef * ground, 1e-6f)) / Math.log(2.0)) + meterNight - meterNow;
		return Math.min(Math.max(ev, 0f), DARK_MAX_EV) * this.outdoor;
	}

	/**
	 * The most the meter may add to the exposure reference (EV) at a sun elevation (degrees): at night it may brighten less (night
	 * stays night: the reference is already lifted for it). (1.2.9, issue #66) only under the sky (outdoor): in a cave the night's
	 * tighter bound kept torch-lit tunnels ~1.4x darker than at noon.
	 */
	private float meterUp(ShadeFrame f, float elevation) {
		float outUp = EV_UP - (EV_UP - EV_UP_NIGHT) * (1f - smooth(-10f, -2f, elevation));
		float up = EV_UP_CAVE + (outUp - EV_UP_CAVE) * this.outdoor;
		if (f.naturalLighting > 0f) {
			float blend = Math.min(f.naturalLighting, 1f), extra = Math.max(f.naturalLighting - 1f, 0f);
			up += blend * (0.75f - 0.4f * extra - up);
		}
		// (exposure.darkLift) optional live multiplier on the auto-exposure upward bound (1.0 = full bound, issue #66).
		return up * Live.f("mcopt.shade.exposure.darkLift", 1f, 0f, 1f);
	}

	/** (1.1) How much of the metered scene the exposure follows, before the look's own share (l2Lambda); 0 with a fixed exposure. */
	private static float meterShare() {
		boolean autoExposure = ShadeConfig.AUTO_EXPOSURE && !"fixed".equals(Live.s("mcopt.shade.exposure", "auto"));
		return autoExposure ? Math.min(PRESET_LAMBDA[ShadeSettings.look()] * Live.f(U + "autoExposure", 1f, 0f, 2f), 1f) : 0f;
	}

	// ---- (1.2.9 look pass) the new atmosphere (Look2): all 1 / 0 with mcopt.shade.look2=false ---------------------------------
	/** This frame's: bounce multiplier, exposure-reference EV, auto-exposure share multiplier, foliage sheen, sky gain. */
	private float l2Bounce = 1f, l2Ev = 0f, l2Lambda = 1f, l2Sheen = 0f, l2Face = 0f;
	private final float[] l2Sky = {1f, 1f, 1f}, l2Tint = new float[3];

	/**
	 * The new look's CPU items, after the light is graded and before the white balance, tone curve and grade matrices are built
	 * (Look2): the low sun's tint, the shade's fill, the evening exposure and toe, the rain's colour, the sky's gain, the sheen.
	 */
	private void look2Pre(ShadeFrame f, float rain) {
		this.l2Bounce = 1f;
		this.l2Ev = 0f;
		this.l2Lambda = 1f;
		this.l2Sheen = 0f;
		this.l2Face = 0f;
		this.l2Sky[0] = this.l2Sky[1] = this.l2Sky[2] = 1f;
		Look2.blueHour = 0f;
		Look2.SKY_GAIN[0] = Look2.SKY_GAIN[1] = Look2.SKY_GAIN[2] = 1f;
		// the new atmosphere is the overworld's only (the Nether and the End keep their own grade)
		if (!Look2.on() || f.dimension != ShadeFrame.DIM_OVERWORLD) return;
		float e = this.elevation, sunY = (float) Math.sin(Math.toRadians(e));
		boolean sun = f.sky.sunLight;
		// day weight: full above ~6 degrees of sun, none below -6 (nights keep 1.2.8's numbers)
		float day = smooth(-6f, 6f, e);
		// 1. light through the day: the pink-gold tint of a low sun (the clouds' light gets the same, CloudParams)
		float kt = Look2.k("sunTint");
		if (sun && kt > 0f) {
			Look2.sunTint(sunY, kt * (1f - rain), this.l2Tint);
			for (int i = 0; i < 3; i++) f.sky.light[i] *= this.l2Tint[i];
		}
		// and a slightly warmer, yellower noon sun (Photon's sunlit grass b* +43 vs ours +35): chroma power on the light
		float kw = Look2.k("noonWarm");
		if (sun && kw > 0f) gradeLight(f.sky.light, 1f + Look2.v("noonGamma", 0.25f, 0f, 0.8f) * kw * day * (1f - rain), 1f);
		// 2. (with the weaker fill below) a stronger sun by day: the sunlit ground keeps its brightness, the shade loses it (Photon's
		// noon grass in sun L* 59-62 against our 45-52 with the fill alone cut)
		// (candidates 5-6 had option C of mediodia-opciones.jpg: daySun 1.4, dayWarm 34, dayEv 0.9, sunlit grass 67 -> 85 of 255. Playing it
		// Gael found sunlight "excesivamente iluminado": candidate 7 is back to option A, 1.2 / 22 / 0.3)
		float kd = Look2.k("shade") * day * (1f - rain);
		if (sun && kd > 0f) for (int i = 0; i < 3; i++) f.sky.light[i] *= 1f + (Look2.v("daySun", 1.2f, 0.5f, 2f) - 1f) * kd;
		// (and a warmer daylight white balance: Photon's noon grass is yellower, a* -20 b* +43 against our -24 / +35, and its zenith warmer)
		if (kw > 0f) this.whiteBalance += Look2.v("dayWarm", 22f, -30f, 50f) * kw * day * (1f - rain) * this.outdoor;
		// 2. deeper shade: the sky's fill and the bounce weaker by day (sun / shade luminance on grass 1.9-2.2 -> ~2.8)
		float ks = Look2.k("shade") * day;
		if (ks > 0f) {
			float amb = 1f + (Look2.v("skyFill", 0.55f, 0.2f, 1f) - 1f) * ks;
			// and a less blue fill (the keyframes' daytime ambient tint is 0.95, 1, 1.08: with Photon's yellower noon grass the fill is closer to neutral)
			float[] warm = {Look2.v("fillR", 1.05f, 0.5f, 1.5f), 1f, Look2.v("fillB", 0.84f, 0.5f, 1.5f)};
			for (int i = 0; i < 3; i++) this.ambientTint[i] *= amb * (1f + (warm[i] - 1f) * ks);
			this.l2Bounce = 1f + (Look2.v("bounceFill", 0.6f, 0f, 1f) - 1f) * ks;
			// side faces darker than tops (Photon's directional term: x0.8 on vertical faces; ours was x0.94 on x faces only)
			this.l2Face = Look2.v("sideFace", 0.12f, 0f, 0.4f) * ks;
		}
		// 3. exposure: evenings darker (the reference down by up to evening EV from 35 degrees of sun to 3, held to -4 and back to the
		// night's by -12; mornings a third of it), the meter following less of the scene meanwhile; a firmer toe by day
		float kx = Look2.k("exposure");
		if (kx > 0f) {
			// (full from 3 degrees down to 2, half at -3 degrees, back to the night's by -8: the blue hour stops half way to Photon's)
			float w = smooth(Look2.v("eveningFrom", 30f, 5f, 60f), 3f, e) * smooth(-8f, 2f, e) * (this.rising > 0f ? Look2.v("morning", 0f, 0f, 1f) : 1f) * kx;
			this.l2Ev = -Look2.v("evening", 0.6f, 0f, 3f) * w * (1f - 0.5f * rain);
			this.l2Lambda = 1f - Look2.v("eveningMeter", 0.5f, 0f, 1f) * Math.min(w, 1f);
			this.contrast *= 1f + Look2.v("contrast", 0.03f, -0.2f, 0.3f) * kx * day * this.outdoor;
			// by day the meter follows a little less of the scene: a forest floor or a shaded valley stays darker than open ground
			// (forest interior L* 39 -> ~30; Photon 15, no auto exposure at all)
			this.l2Lambda *= 1f - (1f - Look2.v("dayMeter", 0.5f, 0f, 1f)) * day * kx;
			// with the meter following less and the fill weaker, open noon scenes would sit below 1.2.8's brightness: the reference up a little
			// (high sun only: at 25-40 degrees the frames with the lake and the bright sky were already above 1.2.8's)
			this.l2Ev += Look2.v("dayEv", 0.3f, -1f, 1f) * smooth(25f, 50f, e) * kx;
			// the meter's changes only under the sky (issue #66: a sealed torch-lit room adapts as in 1.2.8 at any hour)
			this.l2Lambda = 1f - (1f - this.l2Lambda) * this.outdoor;
		}
		// 8. rain: a blue-teal overcast instead of grey-lavender (half the rain's desaturation back, cooler)
		float kr = Look2.k("rain") * rain * this.outdoor;
		if (kr > 0f) {
			this.saturation *= 1f + Look2.v("rainSat", 0.45f, 0f, 1.5f) * kr;
			this.whiteBalance -= Look2.v("rainCool", 16f, -30f, 60f) * kr;
			this.l2Ev -= Look2.v("rainEv", 0.35f, 0f, 1.5f) * kr; // and a little darker (Photon's overcast frame L* 41 against our 53)
		}
		// 6. sky: a deeper blue by day, a blue-violet blue hour (sun about -3 degrees) instead of orange; the gold and rose give way there
		float ky = Look2.k("sky");
		if (ky > 0f) {
			float dw = smooth(8f, 25f, e) * (1f - rain) * ky;
			float bh = (float) Math.exp(-Math.pow((e + Look2.v("blueHourAt", 3.5f, 0f, 10f)) / 2.8f, 2.0)) * (1f - rain) * ky;
			float[] dg = {Look2.v("skyR", 0.86f, 0.3f, 1.5f), Look2.v("skyG", 0.78f, 0.3f, 1.5f), Look2.v("skyB", 0.74f, 0.3f, 1.5f)};
			float[] bg = {Look2.v("blueR", 0.55f, 0.1f, 1.5f), Look2.v("blueG", 0.62f, 0.1f, 1.5f), Look2.v("blueB", 1.25f, 0.1f, 2f)};
			for (int i = 0; i < 3; i++) this.l2Sky[i] = (1f + (dg[i] - 1f) * dw) * (1f + (bg[i] - 1f) * Math.min(bh, 1f));
			this.skyRose *= 1f - Math.min(bh, 1f);
			for (int c = 0; c < 6; c++) this.skyGold[c] = 1f + (this.skyGold[c] - 1f) * (1f - Math.min(bh, 1f));
			// the horizon table the terrain's fog uses gets the same gain as the sky LUT
			for (float[] h : f.sky.horizon) for (int i = 0; i < 3; i++) h[i] *= this.l2Sky[i];
			Look2.blueHour = Math.min(bh, 1f);
		}
		for (int i = 0; i < 3; i++) Look2.SKY_GAIN[i] = this.l2Sky[i];
		// 4. foliage sheen: grass, plants and leaves glow against the sun. A Henyey-Greenstein lobe (g 0.5) of the angle between the view
		// and the light, gated off when the sun is behind the camera; for this frame's view axis (the screen's centre: one value for every
		// pixel, the lobe is broad), times the sun's colour, shadow and sky gate per pixel in shadeLit2. After Photon Shaders by Benjamin
		// Stott ("sixthsurge"), MIT License, commit 26c2906e: include/lighting/diffuse_lighting.glsl sss_approx (the sheen term:
		// 0.8 x henyey_greenstein_phase(-LoV, 0.5) x linear_step(-0.8, -0.2, -LoV)); plants x1, leaves x0.5 as its material.glsl
		float kh = Look2.k("sheen");
		if (sun && kh > 0f) {
			org.joml.Matrix4f vp = f.viewProj;
			float fx = vp.m03(), fy = vp.m13(), fz = vp.m23(), fl = (float) Math.sqrt(fx * fx + fy * fy + fz * fz);
			float[] ld = f.sky.lightDir;
			float mu = fl > 0f ? (fx * ld[0] + fy * ld[1] + fz * ld[2]) / fl : 0f;
			float g = Look2.v("sheenG", 0.5f, 0f, 0.9f), x = 1f + g * g - 2f * g * mu;
			float hg = 0.0795775f * (1f - g * g) / (float) Math.pow(Math.max(x, 1e-4f), 1.5);
			this.l2Sheen = Look2.v("sheenGain", 0.55f, 0f, 4f) * kh * hg * linearStep(-0.8f, -0.2f, mu) * (1f - rain) * smooth(-2f, 4f, e);
		}
	}

	// ---- (fantasy style) the golden light and the low valley mist (Fantasy.java; all neutral with another style) -------------
	/** This frame's extra mist base height (blocks above the usual base) and its scale height's multiplier (1 = as before). */
	private float fantasyMistBase, fantasyMistHeight = 1f;

	/**
	 * The fantasy style's CPU items, after the light is graded and before the grade matrices are built: a warmer, slightly stronger
	 * direct light by day (golden sunlight against the cool shade) and the mist layer's base and height for the valleys. Nothing
	 * with another style (Fantasy.style() false makes every k 0).
	 */
	private void fantasyPre(ShadeFrame f, float rain) {
		this.fantasyMistBase = 0f;
		this.fantasyMistHeight = 1f;
		if (!Fantasy.style()) return;
		float e = this.elevation;
		// the golden sunlight: warm the direct light (chroma power keeps its luminance) and lift it a little, by day and clear
		float day = smooth(-4f, 8f, e) * (1f - rain);
		float kw = Fantasy.k("sunColor") * day;
		if (f.sky.sunLight && kw > 0f) gradeLight(f.sky.light, 1f + Fantasy.v("sunGamma", 0.22f, 0f, 0.8f) * kw, 1f + Fantasy.v("sunGain", 0.12f, 0f, 0.6f) * kw);
		// the low valley mist: the layer's base sits lower (so the mist gathers below the hills) and it reaches higher; the
		// density keeps following the hour's keyframe (the morning's boost included), so nights and clear noons stay light
		float km = Fantasy.k("mist");
		this.fantasyMistBase = -6f * km;
		this.fantasyMistHeight = 1f + 0.6f * km;
	}

	// ---- values for modules (volumetric light: its open-air medium follows E06's haze and mist) ---------------------------
	/**
	 * (issue #168) mcopt.shade.user.hazeColour, live: 0 = the clean air's blue, as released; 1 = a neutral haze, as air with dust
	 * and moisture in it. It only moves the ratio between the channels of the air layer's extinction (fogR), which everything that
	 * draws the haze reads (the final pass, the terrain's own fog, Distant Horizons' LODs, the god rays): one value for all of them,
	 * so no seam between the chunks and the LODs. The aerial blend and the border fog keep the sky's own colour, so far land still
	 * dissolves into the horizon that is drawn behind it.
	 */
	static float hazeNeutral() {
		return Live.f(U + "hazeColour", 0f, 0f, 1f);
	}

	/** The air haze's extinction at its base for channel c, moved toward its own luminance: the density (hazeSigmaLuma) stays. */
	static float hazeSigma(int c, float neutral) {
		return HAZE_SIGMA[c] + (luma(HAZE_SIGMA[0], HAZE_SIGMA[1], HAZE_SIGMA[2]) - HAZE_SIGMA[c]) * neutral;
	}

	/** Luminance of the haze extinction at its base (1/block), as packed in fogR this frame (whatever its colour: hazeSigma). */
	public float hazeSigmaLuma(ShadeFrame f) {
		return luma(HAZE_SIGMA[0], HAZE_SIGMA[1], HAZE_SIGMA[2]) * (1f + 1.0f * this.rainFog) * ShadeSettings.haze();
	}

	/** Mist extinction at its base (1/block), as packed in fogM.x this frame. */
	public float mistSigmaBlock() {
		return this.mistSigma * 1e-3f * MIST_SCALE;
	}

	/** Mist scale height (blocks), as packed in fogM.y. */
	public float mistHeight(ShadeFrame f) {
		return MIST_H * (1f + 2f * this.rainFog);
	}

	/**
	 * Volumetric light strength factor from the VL keyframe column x look preset (vlStrength: ~0.2 at noon, 1 at golden hour),
	 * softened to 0.66 .. 1.2 (shafts under a canopy stay visible at noon); 1 at night (the module grades moon shafts itself).
	 */
	public float vlFactor() {
		if (this.elevation < -4f) return PRESET_VL[ShadeSettings.look()];
		return 0.55f + 0.53f * Math.min(this.vlStrength, 1.25f);
	}

	// ---- maths -------------------------------------------------------------------------------------------------------------
	/** Keyframe values at elevation e: Catmull-Rom between rows (clamped ends), colours in sqrt space. */
	static float[] keyframe(float e) {
		int n = KEYS.length;
		float[] out = new float[KEYS[0].length];
		if (e <= KEYS[0][0]) return KEYS[0].clone();
		if (e >= KEYS[n - 1][0]) return KEYS[n - 1].clone();
		int i = 0;
		while (KEYS[i + 1][0] < e) i++;
		float t = (e - KEYS[i][0]) / (KEYS[i + 1][0] - KEYS[i][0]);
		float[] p0 = KEYS[Math.max(i - 1, 0)], p1 = KEYS[i], p2 = KEYS[i + 1], p3 = KEYS[Math.min(i + 2, n - 1)];
		for (int c = 1; c < out.length; c++) {
			boolean colour = c >= K_AMB && c < K_AMB + 3;
			float a0 = colour ? (float) Math.sqrt(p0[c]) : p0[c], a1 = colour ? (float) Math.sqrt(p1[c]) : p1[c];
			float a2 = colour ? (float) Math.sqrt(p2[c]) : p2[c], a3 = colour ? (float) Math.sqrt(p3[c]) : p3[c];
			float v = catmullRom(a0, a1, a2, a3, t);
			// no overshoot past the neighbouring keys
			v = Math.max(Math.min(a1, a2), Math.min(Math.max(a1, a2), v));
			out[c] = colour ? v * v : v;
		}
		out[0] = e;
		return out;
	}

	private static float catmullRom(float p0, float p1, float p2, float p3, float t) {
		float t2 = t * t, t3 = t2 * t;
		return 0.5f * (2f * p1 + (p2 - p0) * t + (2f * p0 - 5f * p1 + 4f * p2 - p3) * t2 + (3f * p1 - p0 - 3f * p2 + p3) * t3);
	}

	/** Chroma power: c -> Y * (q^gamma / luma(q^gamma)) * mul, q = c / Y. */
	static void gradeLight(float[] c, float gamma, float mul) {
		float y = luma(c[0], c[1], c[2]);
		if (y <= 0f) return;
		float q0 = (float) Math.pow(Math.max(c[0] / y, 0f), gamma), q1 = (float) Math.pow(Math.max(c[1] / y, 0f), gamma), q2 = (float) Math.pow(Math.max(c[2] / y, 0f), gamma);
		float ql = luma(q0, q1, q2);
		if (ql <= 0f) return;
		float s = y * mul / ql;
		c[0] = q0 * s;
		c[1] = q1 * s;
		c[2] = q2 * s;
	}

	/** Saturation matrix around Rec.709 luma: c' = Y + s (c - Y). */
	static void satMatrix(float s, float[][] m) {
		float[] w = {0.2126f, 0.7152f, 0.0722f};
		for (int r = 0; r < 3; r++) for (int c = 0; c < 3; c++) m[r][c] = (1f - s) * w[c] + (r == c ? s : 0f);
	}

	static void invert(float[][] m, float[][] out) {
		float a = m[0][0], b = m[0][1], c = m[0][2], d = m[1][0], e = m[1][1], f = m[1][2], g = m[2][0], h = m[2][1], i = m[2][2];
		float A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g;
		float det = a * A + b * B + c * C;
		float inv = Math.abs(det) > 1e-12f ? 1f / det : 0f;
		out[0][0] = A * inv; out[0][1] = -(b * i - c * h) * inv; out[0][2] = (b * f - c * e) * inv;
		out[1][0] = B * inv; out[1][1] = (a * i - c * g) * inv; out[1][2] = -(a * f - c * d) * inv;
		out[2][0] = C * inv; out[2][1] = -(a * h - b * g) * inv; out[2][2] = (a * e - b * d) * inv;
	}

	/** Planck's law at 610, 550 and 465 nm, normalized to luma 1 (shadeBlackbody without the pull to white). */
	static float[] blackbody(float kelvin) {
		double[] lam = {610e-9, 550e-9, 465e-9};
		float[] out = new float[3];
		for (int i = 0; i < 3; i++) out[i] = (float) (1.0 / (Math.pow(lam[i], 5) * (Math.exp(1.4388e-2 / (lam[i] * kelvin)) - 1.0)));
		float l = luma(out[0], out[1], out[2]);
		for (int i = 0; i < 3; i++) out[i] /= l;
		return out;
	}

	/** The display transform on the CPU (shade_look.metal shadeDisplay), for colours that must match the GPU's (tools, tests). */
	public float[] display(float[] x) {
		float[] c = new float[3];
		for (int r = 0; r < 3; r++) c[r] = Math.max(0f, this.gradeIn[r][0] * x[0] + this.gradeIn[r][1] * x[1] + this.gradeIn[r][2] * x[2]);
		for (int r = 0; r < 3; r++) {
			double xa = Math.pow(Math.max(c[r], 1e-7), this.contrast), xad = Math.pow(Math.max(c[r], 1e-7), this.contrast * SHOULDER);
			c[r] = (float) Math.min(1.0, xa / (xad * this.toneB + this.toneBeta));
		}
		float[] y = new float[3];
		for (int r = 0; r < 3; r++) y[r] = Math.max(0f, this.gradeOut[r][0] * c[0] + this.gradeOut[r][1] * c[1] + this.gradeOut[r][2] * c[2]);
		return y;
	}

	/**
	 * shadeLdrToHdr on the CPU: an sRGB colour drawn by an unshaded pipeline -> the pre-exposed scene value the display
	 * transform maps back to it (e.g. the HDR target's clear colour from the game's fog colour).
	 */
	public float[] ldrToHdr(float r, float g, float b) {
		float[] s = {r, g, b}, y = new float[3], c = new float[3], x = new float[3];
		for (int i = 0; i < 3; i++) {
			float v = Math.min(Math.max(s[i], 0f), 1f);
			s[i] = v <= 0.04045f ? v / 12.92f : (float) Math.pow((v + 0.055f) / 1.055f, 2.4f);
		}
		float max = Math.min(0.80f, 0.95f / (this.toneB * SHOULDER));
		for (int i = 0; i < 3; i++) y[i] = Math.min(max, Math.max(0f, this.gradeOutInv[i][0] * s[0] + this.gradeOutInv[i][1] * s[1] + this.gradeOutInv[i][2] * s[2]));
		for (int i = 0; i < 3; i++) {
			// Newton on u = x^a: u = y (b u^d + beta), from an upper bound (see shadeLottesInverse)
			double yy = y[i], bb = this.toneB, d = SHOULDER, beta = this.toneBeta;
			double u = (yy * bb * (1 - d) + yy * beta) / (1 - yy * bb * d);
			for (int k = 0; k < 6; k++) {
				double ud = Math.pow(Math.max(u, 1e-12), d);
				double gv = u - yy * (bb * ud + beta), dg = 1 - yy * bb * d * ud / Math.max(u, 1e-12);
				u = Math.max(u - gv / Math.max(dg, 0.05), 0);
			}
			c[i] = (float) Math.pow(u, 1.0 / this.contrast);
		}
		for (int i = 0; i < 3; i++) x[i] = Math.max(0f, this.gradeInInv[i][0] * c[0] + this.gradeInInv[i][1] * c[1] + this.gradeInInv[i][2] * c[2]);
		return x;
	}

	private static float luma(float r, float g, float b) {
		return 0.2126f * r + 0.7152f * g + 0.0722f * b;
	}

	private static float smooth(float e0, float e1, float x) {
		float t = Math.min(Math.max((x - e0) / (e1 - e0), 0f), 1f);
		return t * t * (3f - 2f * t);
	}

	private static float linearStep(float e0, float e1, float x) {
		return Math.min(Math.max((x - e0) / (e1 - e0), 0f), 1f);
	}

	private static void put4(ByteBuffer b, int at, float x, float y, float z, float w) {
		b.putFloat(at, x).putFloat(at + 4, y).putFloat(at + 8, z).putFloat(at + 12, w);
	}

	private static void putRows(ByteBuffer b, int at, float[][] m) {
		for (int r = 0; r < 3; r++) put4(b, at + 16 * r, m[r][0], m[r][1], m[r][2], 0f);
	}
}
