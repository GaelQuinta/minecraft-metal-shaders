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
package mcopt.metal.shade.clouds;

import mcopt.metal.shade.Live;
import mcopt.metal.shade.Shade;

/**
 * Volumetric cloud settings (M3, bible E05), read once at startup (system properties or config/mcopt.properties). Free of
 * game types. Everything needs mcopt.shade=true and the HDR pipeline (mcopt.shade.hdr, default on).
 * (1.1) The look and quality keys below are read live (the accessors after the statics: the settings screen changes them
 * every frame); their static is the default, so with no property set the clouds are exactly as before. The module switch
 * (mcopt.shade.clouds) stays a startup one.
 *
 * <ul>
 * <li>{@code mcopt.shade.clouds} (true): volumetric cumulus + cirrus replace vanilla's clouds (false: vanilla's, lit by
 * M2's clouds.fs.metal, exactly as before).</li>
 * <li>{@code mcopt.shade.clouds.scale}: history resolution relative to the output (P 0.4, B 0.45, Q 0.5, U 0.67).</li>
 * <li>{@code mcopt.shade.clouds.checker} (P 3, B 3, Q 2, U 2): march one pixel of each N x N block per frame, the rest
 * from the reprojected history (1 = every pixel every frame).</li>
 * <li>{@code mcopt.shade.clouds.steps} / {@code .lightSteps}: primary and light samples (P 20/3, B 20/3, Q 40/4, U 56/5).</li>
 * <li>{@code mcopt.shade.clouds.shadows} (true) / {@code .shadowStrength} (0.8): cloud shadows on terrain, water and
 * god rays.</li>
 * <li>{@code mcopt.shade.clouds.dome} (true): the reflection dome (clouds in water reflections of directions off
 * screen), {@code .domeSteps} (P 8, B 10, Q 12, U 16), {@code .domeBlend} (0.15: each update's share of it).</li>
 * <li>{@code mcopt.shade.clouds.cirrus} (true): the high cirrus layer.</li>
 * <li>{@code mcopt.shade.clouds.base} / {@code .thickness}: the cumulus layer (default: vanilla's cloud height + 8, 150
 * blocks thick).</li>
 * <li>{@code mcopt.shade.clouds.coverage} / {@code .type} (-1 = the daily weather): force coverage 0..1 or the cloud
 * type (0 flat .. 1 towering).</li>
 * <li>{@code mcopt.shade.clouds.wind} (1): wind speed multiplier; {@code .seed} (0): changes the daily weather.</li>
 * <li>{@code mcopt.shade.clouds.density} (1), {@code .detail} (1): extinction and fine-detail multipliers.</li>
 * <li>(1.1, live) {@code mcopt.shade.user.cloudCoverage} (0: -0.5..0.5 on the day's coverage), {@code .cloudType} (-1 = the
 * day's), {@code .cloudBrightness} (1), {@code .cloudOpacity} (1), {@code .cirrusAmount} (1): the player's cloud settings.</li>
 * <li>(live) {@code mcopt.shade.user.clearDays} (0.15, 0..1): the share of days (and their nights) that are clear.</li>
 * <li>(live) {@code mcopt.shade.clouds.coherent} (true): the daily weather follows the game's (clouds gather before rain and
 * break up after it); {@code .stormRelief} (1, 0..1): the rain's deck with dark masses and lighter seams (0 = evenly lit).</li>
 * <li>{@code mcopt.shade.clouds.gpuTimer} (false) / {@code .log} (false): a log line every 2 s with the passes' GPU ms and
 * the weather.</li>
 * </ul>
 */
public final class CloudConfig {
	private static final int TIER = Shade.TIER;
	/**
	 * M3.3 master switch (mcopt.shade.clouds.m33, default true): false = every M3.3 change of the clouds off at once, exactly
	 * M3.2 (mode bits 0, the M3.2 checkerboard defaults); each change also has its own flag (CLOUDS.md M3.3).
	 */
	public static final boolean M33 = flag("mcopt.shade.clouds.m33", true);
	public static final boolean ENABLED = Shade.ENABLED && flag("mcopt.shade.clouds", true) && flag("mcopt.shade.hdr", true)
		&& !Boolean.parseBoolean(System.getProperty("mcopt.lod", "false"));
	// (candidate 8 had balanced and quality at 0.6: Gael finds 60 a better sweet spot than 45. From startup it cost ~3.5 % of FPS on the
	// standard route (perfc8b.out: 75.7 -> 73 fps, +0.5 ms), so candidate 9 is back to 0.45 / 0.5 by default; 60 is a menu choice)
	public static final float SCALE = clamp(floatProperty("mcopt.shade.clouds.scale", new float[] {0.4f, 0.45f, 0.5f, 0.67f}[TIER]), 0.2f, 1f);
	/**
	 * Checkerboard N: one pixel of each N x N block is marched per frame (P 3, B 3, Q 2, U 2; 1 = every pixel; M3.3: up to 4,
	 * a 16-frame cycle with 44 % fewer march rays than 3).
	 */
	public static final int CHECKER = clampInt(Integer.getInteger("mcopt.shade.clouds.checker", new int[] {3, 3, 2, 2}[TIER]), 1, 4);
	/** M3.3: the checkerboard dev bit {@link #DEV_CHECKER_ALT} switches to (mcopt.shade.clouds.checkerAlt, 4): in-session pricing. */
	public static final int CHECKER_ALT = clampInt(Integer.getInteger("mcopt.shade.clouds.checkerAlt", 4), 1, 4);
	public static final int STEPS = clampInt(Integer.getInteger("mcopt.shade.clouds.steps", new int[] {20, 20, 40, 56}[TIER]), 6, 128);
	public static final int LIGHT_STEPS = clampInt(Integer.getInteger("mcopt.shade.clouds.lightSteps", new int[] {3, 3, 4, 5}[TIER]), 1, 8);
	public static final boolean SHADOWS = flag("mcopt.shade.clouds.shadows", true);
	public static final float SHADOW_STRENGTH = clamp(floatProperty("mcopt.shade.clouds.shadowStrength", 1.6f), 0f, 3f);
	public static final float SHADOW_EXTENT = clamp(floatProperty("mcopt.shade.clouds.shadowExtent", 1024f), 256f, 4096f);
	public static final boolean DOME = flag("mcopt.shade.clouds.dome", true);
	public static final int DOME_STEPS = clampInt(Integer.getInteger("mcopt.shade.clouds.domeSteps", new int[] {8, 10, 12, 16}[TIER]), 4, 64);
	public static final int DOME_W = 256, DOME_H = 128;
	/** Frames between dome updates (4 or 8; mcopt.shade.clouds.domeEvery): M3.1 8 at performance/balanced, else 4; 4 (M3) without lean. */
	public static final int DOME_EVERY = Integer.getInteger("mcopt.shade.clouds.domeEvery", TIER <= 1 ? 8 : 4) >= 8 ? 8 : 4;
	public static final boolean CIRRUS = flag("mcopt.shade.clouds.cirrus", true);
	/**
	 * Cloud style: volumetric (default) or blocky (vanilla-style 12-block cells, ray-traced and lit: the Storybook look's
	 * default, mcopt.shade.look=storybook).
	 */
	public static final boolean BLOCKY = System.getProperty("mcopt.shade.clouds.style", "storybook".equalsIgnoreCase(System.getProperty("mcopt.shade.look", "").trim())
		? "blocky" : "volumetric").trim().equalsIgnoreCase("blocky");
	/** Blocky style: slab thickness (blocks; vanilla's fancy clouds are 4). */
	public static final float BLOCK_THICKNESS = clamp(floatProperty("mcopt.shade.clouds.blockThickness", 8f), 2f, 64f);
	/** (1.1) Blocky style with the game's cloud texture: slab thickness (vanilla's fancy clouds: 4; mcopt.shade.clouds.blockThickness). */
	public static final float VANILLA_THICKNESS = clamp(floatProperty("mcopt.shade.clouds.blockThickness", 4f), 2f, 64f);
	/** Absolute y of the cumulus base; NaN = vanilla's cloud height + 8. */
	public static final float BASE = floatProperty("mcopt.shade.clouds.base", Float.NaN);
	public static final float THICKNESS = clamp(floatProperty("mcopt.shade.clouds.thickness", 150f), 20f, 600f);
	public static final float CIRRUS_ABOVE = clamp(floatProperty("mcopt.shade.clouds.cirrusAbove", 900f), 100f, 4000f);
	public static final float COVERAGE = floatProperty("mcopt.shade.clouds.coverage", -1f);
	public static final float TYPE = floatProperty("mcopt.shade.clouds.type", -1f);
	public static final float WIND = Math.max(0f, floatProperty("mcopt.shade.clouds.wind", 1f));
	/**
	 * Speed of the 3D (billow) noise relative to the cumulus field (0.82: the billows slide a little through the shapes, "boil";
	 * 1 = the clouds drift as rigid shapes, which the history reprojection follows exactly). Tried 1 as the default on
	 * 2026-10-07 against the still-camera comb on soft edges (gone with wind 0): the comb stayed the same (runs cf7/cf2), so
	 * the boil is kept; the comb comes from the resolve's reprojection of the wind (see CLOUDS.md, open items).
	 */
	public static final float NOISE_DRIFT = clamp(floatProperty("mcopt.shade.clouds.noiseDrift", 0.82f), 0f, 2f);
	public static final long SEED = Long.getLong("mcopt.shade.clouds.seed", 0L);
	public static final float DENSITY = clamp(floatProperty("mcopt.shade.clouds.density", 1f), 0.1f, 10f);
	public static final float DETAIL = clamp(floatProperty("mcopt.shade.clouds.detail", 1f), 0f, 3f);
	/**
	 * (2026-11) Defaults of the look keys toward Photon's (cellScale() and below; M3's clouds = cellScale, billowScale, sigmaScale and
	 * edge 1, photonLight and alto 0). Chosen from runs lk-b / lk-d (notes/2026-11-03/clouds): cells ~1.6x finer (more, smaller
	 * cumulus with sky between), billows 1.3x finer, 1.3x the extinction and 1.2x the edges' hardening (crisper lobes, darker bases),
	 * Photon's octaves half blended in (the dense cores brighter again, so noon bases stay light grey), the altocumulus on with the
	 * day's amount. Higher (cells 1.7, extinction 1.6, edges 1.6) read dirty grey at noon and sliced the far clouds more.
	 */
	static final float CELL_SCALE = 1.6f, BILLOW_SCALE = 1.3f, EDGE = 1.2f, SIGMA_SCALE = 1.3f, ALTO = 1f, ALTO_ABOVE = 600f, ALTO_THICKNESS = 40f,
		ALTO_SIGMA = 0.035f, PHOTON_LIGHT = 0.5f;
	/**
	 * (round 2, run r2-g) Defaults: the altocumulus' puffs ~2x larger (cells 4, was 8), softer and less contrasty (0.6), gathered in
	 * fields and rows across the wind (0.8; first version: 8 / 1 / 0 / 0.6, sharp white confetti); the march's longest primary step 24
	 * blocks (48: the smaller, crisper cells' mid-distance edges combed into horizontal stripes); the deck melts into the horizon sky
	 * over its last ~5 degrees (0.6; 0 = M3: a hard pink line at dusk over the bare horizon).
	 */
	static final float ALTO_CELLS = 4f, ALTO_SOFT = 0.6f, ALTO_ROWS = 0.8f, ALTO_COVER = 0.8f, DT_MAX = 24f, HORIZON_AP = 0.6f;
	/**
	 * (round 4, runs h4-a / h4-b) The far light samples from the weather map's mip 4 (~80 blocks), their density x 1.5: the band index
	 * 1.10 -> 0.81 at golden hour, 1.40 -> 1.14 toward the sun at sunset, 1.13 -> 0.75 west and up, 0.83 -> 0.71 at noon; looking away
	 * from the sun at sunset unchanged (1.43 -> 1.39); the sunset's dark undersides kept (mip 5 lightens them).
	 */
	static final float FAR_LIGHT_MIP = 4f, FAR_LIGHT_GAIN = 1.5f;
	/** Blocks of world per 1 km of the sky model's air for the light the layer gets (sunset light lingers on the clouds). */
	public static final float ALTITUDE_SCALE = clamp(floatProperty("mcopt.shade.clouds.altitudeScale", 4f), 0f, 50f);
	/** Most visits a history pixel averages (its march samples are jittered): fewer with a larger checkerboard (slower visits). */
	public static final int MAX_AGE = maxAge(CHECKER);

	/** The visit cap for checkerboard n (mcopt.shade.clouds.maxAge overrides): 12 (n <= 2), 10 (3), 8 (4: ~ the same seconds as 3's 10). */
	public static int maxAge(int n) {
		return clampInt(Integer.getInteger("mcopt.shade.clouds.maxAge", n >= 4 ? 8 : n >= 3 ? 10 : 12), 1, 63);
	}

	// ---- (1.1) live settings: read every frame through Live (parsed only when their text changes). Each default is the static
	// above (the startup value, the preset's where it has one) with the same clamp; the ones whose change needs a reset get it in
	// ShadeClouds.update (it remembers the last value) ----

	/** (1.1) live: mcopt.shade.clouds.density, the extinction multiplier ({@link #DENSITY}, 0.1..10). */
	public static float density() {
		return Live.f("mcopt.shade.clouds.density", DENSITY, 0.1f, 10f);
	}

	/** (1.1) live: mcopt.shade.clouds.detail, the fine-detail strength ({@link #DETAIL}, 0..3). */
	public static float detail() {
		// (1.2.9 look pass, Look2 clouds) unset: finer detail with the new atmosphere (the study's 1.5; Reddit: "too smooth")
		if (System.getProperty("mcopt.shade.clouds.detail") == null && mcopt.metal.shade.Look2.k("clouds") > 0f)
			return mcopt.metal.shade.Look2.v("cloudDetail", 1.5f, 0f, 3f);
		return Live.f("mcopt.shade.clouds.detail", DETAIL, 0f, 3f);
	}

	/** (1.1) live: mcopt.shade.clouds.base, the cumulus base (absolute y; {@link #BASE}, NaN = vanilla's cloud height + 8). A change drops the history. */
	public static float base() {
		float b = Live.f("mcopt.shade.clouds.base", BASE);
		// (1.2.9 look pass, Look2 clouds) "Automatic" with the new atmosphere: y 380, not vanilla's height + 8 (Reddit: "too low")
		if (Float.isNaN(b) && !ShadeClouds.blocky() && mcopt.metal.shade.Look2.k("clouds") > 0f) b = mcopt.metal.shade.Look2.v("cloudBase", 380f, 100f, 2000f);
		return b;
	}

	/** (1.1) live: mcopt.shade.clouds.thickness, the cumulus layer ({@link #THICKNESS}, 20..600 blocks). A change drops the history. */
	public static float thickness() {
		return Live.f("mcopt.shade.clouds.thickness", THICKNESS, 20f, 600f);
	}

	/**
	 * (1.1) live: mcopt.shade.clouds.blockThickness, the blocky style's slab (2..64 blocks): {@link #VANILLA_THICKNESS} (4,
	 * vanilla's fancy clouds) with the game's cloud texture, else {@link #BLOCK_THICKNESS} (8). A change drops the history.
	 */
	public static float blockThickness(boolean vanillaCells) {
		return Live.f("mcopt.shade.clouds.blockThickness", vanillaCells ? VANILLA_THICKNESS : BLOCK_THICKNESS, 2f, 64f);
	}

	/** (1.1) live: mcopt.shade.clouds.wind, the wind speed multiplier ({@link #WIND}, 0..4). */
	public static float wind() {
		return Live.f("mcopt.shade.clouds.wind", WIND, 0f, 4f);
	}

	/** (1.1) live: mcopt.shade.clouds.cirrus, the high cirrus layer ({@link #CIRRUS}). */
	public static boolean cirrus() {
		return Live.b("mcopt.shade.clouds.cirrus", CIRRUS);
	}

	/** (1.1) live: mcopt.shade.clouds.cirrusAbove, the cirrus' height over the cumulus base ({@link #CIRRUS_ABOVE}, 100..4000 blocks). */
	public static float cirrusAbove() {
		return Live.f("mcopt.shade.clouds.cirrusAbove", CIRRUS_ABOVE, 100f, 4000f);
	}

	/**
	 * (1.1) live: mcopt.shade.clouds.shadows ({@link #SHADOWS}): off = no shadow map pass and strength 0 for the consumers
	 * (terrain, water, god rays read 1); back on, the map is rendered that frame (ShadeClouds).
	 */
	public static boolean shadows() {
		return Live.b("mcopt.shade.clouds.shadows", SHADOWS);
	}

	/** (1.1) live: mcopt.shade.clouds.shadowStrength ({@link #SHADOW_STRENGTH}, 0..3): cumulus shadow force. */
	public static float shadowStrength() {
		return Live.f("mcopt.shade.clouds.shadowStrength", SHADOW_STRENGTH, 0f, 3f);
	}

	/** (1.1) live: mcopt.shade.clouds.dome, the reflection dome ({@link #DOME}); turned on, the history drops once (a fresh dome). */
	public static boolean dome() {
		return Live.b("mcopt.shade.clouds.dome", DOME);
	}

	/** (1.1) live: mcopt.shade.clouds.steps, the march's primary samples ({@link #STEPS}: the preset's, 6..128). */
	public static int steps() {
		return clampInt(Live.i("mcopt.shade.clouds.steps", STEPS), 6, 128);
	}

	/** (1.1) live: mcopt.shade.clouds.lightSteps, the light march's samples ({@link #LIGHT_STEPS}: the preset's, 1..8). */
	public static int lightSteps() {
		return clampInt(Live.i("mcopt.shade.clouds.lightSteps", LIGHT_STEPS), 1, 8);
	}

	/** (1.1) live: mcopt.shade.clouds.domeSteps, the dome march's samples ({@link #DOME_STEPS}: the preset's, 4..64). */
	public static int domeSteps() {
		return clampInt(Live.i("mcopt.shade.clouds.domeSteps", DOME_STEPS), 4, 64);
	}

	/**
	 * live: mcopt.shade.clouds.domeBlend, the share of the reflection dome that each update's march replaces (0.05..1; 0.4 = up
	 * to 2.0.1). One march of the dome is noisy: few samples per texel, their offsets drawn again at every update. At 0.4 each
	 * update moved a texel by up to 40 % of that noise, and the clouds mirrored in the water blinked at the dome's cadence
	 * wherever the water reads the dome (the mirrored sky off screen, and far water always). At 0.15 the jumps fall below what
	 * shows (CLOUDS.md, "The reflection dome blinked") for the same GPU time; the dome follows a change over ~6 updates
	 * (~50 frames at performance / balanced) instead of ~2.
	 */
	public static float domeBlend() {
		return Live.f("mcopt.shade.clouds.domeBlend", DOME_BLEND, 0.05f, 1f);
	}

	static final float DOME_BLEND = 0.15f;

	/**
	 * (1.1) live: mcopt.shade.clouds.scale, the history's resolution relative to the output ({@link #SCALE}: the preset's,
	 * 0.2..1). A change resizes the targets (CloudNative.size), which drops the history, as dev bit 4096 already did.
	 */
	public static float scale() {
		return Live.f("mcopt.shade.clouds.scale", SCALE, 0.2f, 1f);
	}

	/** (1.1) live: mcopt.shade.clouds.checker, the checkerboard N ({@link #CHECKER}: the preset's, 1..4). A change resizes the march and drops the history. */
	public static int checker() {
		return clampInt(Live.i("mcopt.shade.clouds.checker", CHECKER), 1, 4);
	}

	/** (1.1) live: mcopt.shade.clouds.altitudeScale, world blocks per km of the sky model's air for the layer's light ({@link #ALTITUDE_SCALE}, 0..50). */
	public static float altitudeScale() {
		return Live.f("mcopt.shade.clouds.altitudeScale", ALTITUDE_SCALE, 0f, 50f);
	}

	/**
	 * (1.1) live, new: mcopt.shade.user.cloudCoverage (0 = the day's weather, -0.5..0.5), added to the day's coverage before
	 * rain closes the sky in (CloudWeather), so a storm still overcasts a clear setting.
	 */
	public static float userCoverage() {
		return Live.f("mcopt.shade.user.cloudCoverage", 0f, -0.5f, 0.5f);
	}

	/**
	 * (1.1) live, new: mcopt.shade.user.cloudType (-1 = the day's weather, else 0 flat .. 1 towering): the day's type forced;
	 * rain and thunder still raise it (CloudWeather), unlike mcopt.shade.clouds.type (startup, over the weather too).
	 */
	public static float userType() {
		return Live.f("mcopt.shade.user.cloudType", -1f, -1f, 1f);
	}

	/** (1.1) live, new: mcopt.shade.user.cloudBrightness (1, 0.25..2): the light the layer gets (sun or moon, the sky above, the ground below). */
	public static float userBrightness() {
		return Live.f("mcopt.shade.user.cloudBrightness", 1f, 0.25f, 2f);
	}

	/** (1.1) live, new: mcopt.shade.user.cloudOpacity (1, 0..1): the clouds' overall opacity (CloudParams.opacity), which also scales their shadows. */
	public static float userOpacity() {
		return Live.f("mcopt.shade.user.cloudOpacity", 1f, 0f, 1f);
	}

	/**
	 * (clear skies) live: mcopt.shade.user.clearDays (0.15, 0..1), the share of days that are clear: a few small, flat
	 * cumulus, no altocumulus, thinner cirrus (CloudWeather), and its night clear too, where the aurora's likelier. Which
	 * days is hashed from the day number (day 0 stays cloudy for new worlds unless forced to 100%).
	 */
	public static float clearDays() {
		return Live.f("mcopt.shade.user.clearDays", 0.15f, 0f, 1f);
	}

	/**
	 * (coherent weather) live: mcopt.shade.clouds.coherent (true): the daily weather follows the game's. The clouds gather
	 * before the rain (single player, where the world's rain timer is known) and break up slowly after it, dry biomes get
	 * clearer skies and humid ones cloudier, and the clouds build through the day and thin out at night (CloudWeather). false =
	 * the daily weather alone, as before (the benchmarks and the offline preview pin it: their results stay comparable).
	 */
	public static boolean coherent() {
		return Live.b("mcopt.shade.clouds.coherent", true);
	}

	/** (1.1) live, new: mcopt.shade.user.cirrusAmount (1, 0..2): a multiplier on the cirrus layer's coverage. */
	public static float userCirrus() {
		return Live.f("mcopt.shade.user.cirrusAmount", 1f, 0f, 2f);
	}

	// ---- (2026-11) toward Photon's clouds (Gael 2026-11-03: "las nubes de ellos me gustan mucho"): smaller, more numerous cumulus with
	// crisper billows, and a thin altocumulus layer above them. Every key is live; at its "M3" value the clouds are exactly as before ----

	/**
	 * live: mcopt.shade.clouds.cellScale, the cumulus cells' scale (the weather map's frequency; 1 = M3's ~250-block cells, 0.5..3),
	 * over the player's size (mcopt.shade.clouds.size, the settings screen's "Size": 1 = ours, 0.4..2; bigger = bigger, fewer clouds).
	 */
	public static float cellScale() {
		return Math.max(0.5f, Math.min(3f, Live.f("mcopt.shade.clouds.cellScale", CELL_SCALE, 0.5f, 3f) / Live.f("mcopt.shade.clouds.size", 1f, 0.4f, 2f)));
	}

	/** live: mcopt.shade.clouds.billowScale, the billows' scale (the 3D noise's frequency; 1 = its 120-block tile, 0.5..3). */
	public static float billowScale() {
		return Live.f("mcopt.shade.clouds.billowScale", BILLOW_SCALE, 0.5f, 3f);
	}

	/** live: mcopt.shade.clouds.edge, how hard the edges are (the exponent toward the tops x this; 1 = M3, 0.5..3). */
	public static float edge() {
		return Live.f("mcopt.shade.clouds.edge", EDGE, 0.5f, 3f);
	}

	/** live: mcopt.shade.clouds.photonLight, Photon's octaves blended in (0 = M3's multiple scattering, 1 = Photon's, 0..1). */
	public static float photonLight() {
		return Live.f("mcopt.shade.clouds.photonLight", PHOTON_LIGHT, 0f, 1f);
	}

	/**
	 * (storm bases) live: mcopt.shade.clouds.stormRelief (1, 0..1): how much of the storm deck's relief shows (clouds.metal
	 * CLOUD_STORM_*: darker bases where much cloud stands above, lighter seams between them). 0 = the flat, evenly lit deck of
	 * before.
	 */
	public static float stormRelief() {
		return Live.f("mcopt.shade.clouds.stormRelief", 1f, 0f, 1f);
	}

	/**
	 * (storm sky) live: mcopt.shade.clouds.stormDeck (0, 0..1): more contrast under the rain's deck, its dark masses darker and
	 * its seams lighter (clouds.metal storm.x), from the minutes before the rain to the ones after it. 0 = the deck of before.
	 */
	public static float stormDeck() {
		return Live.f("mcopt.shade.clouds.stormDeck", 0f, 0f, 1f);
	}

	/**
	 * (storm sky) live: mcopt.shade.clouds.stormHorizon (0, 0..1): the closed deck's far underside lightens toward the rain
	 * haze's colour low over the horizon (clouds.metal storm.y). 0 = as before.
	 */
	public static float stormHorizon() {
		return Live.f("mcopt.shade.clouds.stormHorizon", 0f, 0f, 1f);
	}

	/**
	 * (storm sky) live: mcopt.shade.clouds.stormCells (0, 0..1): the thunder's deck in broad light and dark areas instead of one
	 * even darkness (clouds.metal cloudStormCellLight). 0 = as before.
	 */
	public static float stormCells() {
		return Live.f("mcopt.shade.clouds.stormCells", 0f, 0f, 1f);
	}

	/**
	 * (storm sky) The storm looks (CloudParams.looks, 1..3) the three keys as they are now can lead to, bit n for look n: the
	 * pipelines warmUp compiles ahead. With the keys at 0 that is none, and no game without them compiles any; a key switched on
	 * while playing has its pipelines built on the first frame that needs them (mcclouds.m cloudLook).
	 */
	static int stormLooks() {
		boolean wet = stormDeck() > 0f || stormHorizon() > 0f, cells = stormCells() > 0f;
		// (the thunder's first seconds can run ahead of the deck's own looks: cells alone, look 2, even with the others on)
		return (wet ? 1 << 1 : 0) | (cells ? 1 << 2 : 0) | (wet && cells ? 1 << 3 : 0);
	}

	/** live: mcopt.shade.clouds.sigmaScale, the cumulus extinction x this under the player's density (1 = M3, 0.25..4). */
	public static float sigmaScale() {
		return Live.f("mcopt.shade.clouds.sigmaScale", SIGMA_SCALE, 0.25f, 4f);
	}

	/** live: mcopt.shade.clouds.alto, the player's altocumulus amount (x the day's; 0 = none, 0..2). */
	public static float alto() {
		return Live.f("mcopt.shade.clouds.alto", ALTO, 0f, 2f);
	}

	/** live: mcopt.shade.clouds.altoDay, the day's altocumulus amount forced (0..1; < 0 = the weather's), for look development. */
	public static float altoDay() {
		return Live.f("mcopt.shade.clouds.altoDay", -1f, -1f, 1f);
	}

	/** live: mcopt.shade.clouds.altoAbove, the altocumulus base over the cumulus top (blocks, 50..1500). */
	public static float altoAbove() {
		return Live.f("mcopt.shade.clouds.altoAbove", ALTO_ABOVE, 50f, 1500f);
	}

	/** live: mcopt.shade.clouds.altoThickness, the altocumulus layer's thickness (blocks, 10..200). */
	public static float altoThickness() {
		return Live.f("mcopt.shade.clouds.altoThickness", ALTO_THICKNESS, 10f, 200f);
	}

	/** (round 2) live: mcopt.shade.clouds.altoCells, the altocumulus puffs' frequency (x 1/4096 blocks; 4 = ~64-block cells, 1..16). */
	public static float altoCells() {
		return Live.f("mcopt.shade.clouds.altoCells", ALTO_CELLS, 1f, 16f);
	}

	/** (round 2) live: mcopt.shade.clouds.altoSoft, the puffs' softness (x the edges' exponent and the erosion; 1 = Photon's, 0.2..2). */
	public static float altoSoft() {
		return Live.f("mcopt.shade.clouds.altoSoft", ALTO_SOFT, 0.2f, 2f);
	}

	/** (round 2) live: mcopt.shade.clouds.altoRows, the puffs gathered in rows across the wind (0 = evenly sprinkled .. 1). */
	public static float altoRows() {
		return Live.f("mcopt.shade.clouds.altoRows", ALTO_ROWS, 0f, 1f);
	}

	/** (round 2) live: mcopt.shade.clouds.altoCover, the coverage at a field's heart (0..1; 0.6 = the first version). */
	public static float altoCover() {
		return Live.f("mcopt.shade.clouds.altoCover", ALTO_COVER, 0f, 1f);
	}

	/** (round 2) live: mcopt.shade.clouds.dtMax, the cumulus march's longest primary step (blocks, 8..96; 48 = M3). */
	public static float dtMax() {
		return Live.f("mcopt.shade.clouds.dtMax", DT_MAX, 8f, 96f);
	}

	/** (round 2) live: mcopt.shade.clouds.horizonAp, the deck's aerial perspective growing over the last degrees above the horizon (0 = M3, 0..1). */
	public static float horizonAp() {
		return Live.f("mcopt.shade.clouds.horizonAp", HORIZON_AP, 0f, 1f);
	}

	/**
	 * (round 4) live: mcopt.shade.clouds.farLightMip, the weather-map mip the light march's far samples and the sky-light sample read
	 * (the self-shadow from the cloud shape blurred over 2^mip texels: fewer level bands across the mid-distance clouds; 0 = the sharp
	 * map, candidate 5 and M3; 0..6).
	 */
	public static float farLightMip() {
		return Live.f("mcopt.shade.clouds.farLightMip", FAR_LIGHT_MIP, 0f, 6f);
	}

	/** (round 4) live: mcopt.shade.clouds.farLightGain, those blurred samples' density factor (1 = candidate 5; 0.5..3). */
	public static float farLightGain() {
		return Live.f("mcopt.shade.clouds.farLightGain", FAR_LIGHT_GAIN, 0.5f, 3f);
	}

	/** live: mcopt.shade.clouds.altoSigma, the altocumulus extinction per block at density 1 (x the player's density; 0.01..1). */
	public static float altoSigma() {
		return Live.f("mcopt.shade.clouds.altoSigma", ALTO_SIGMA, 0.01f, 1f);
	}

	// ---- (2026-12) the curled cirrus and the high sheet (clouds.metal cloudCirrusCurled / cloudStrat). Every key is live. ----

	/** (2026-12) The realistic high layers are on (mcopt.shade.clouds.realistic): the mode bit that lets the curled cirrus and the high sheet draw at all. */
	public static boolean realistic() {
		return (modeBits() & MODE_REALISTIC) != 0;
	}

	/** The high sheet's shade on the cumulus: how blurred it is (the weather map's mip) and how far its taps spread (blocks). */
	static final float SHEET_SHADE_BLUR = 3f, SHEET_SHADE_RADIUS = 160f;

	/**
	 * live: mcopt.shade.clouds.sheetShadow, how much of the sun the high sheet takes off the cumulus beneath it (0..1, 0.5; 0 = none).
	 * Always very soft: a broad dimming of the cumulus' light, never a shape.
	 */
	public static float sheetShadow() {
		return Live.f("mcopt.shade.clouds.sheetShadow", 0.5f, 0f, 1f);
	}

	/** The curled cirrus' extinction per unit of the day's density, and the high sheet's (the shader's tau = shape x this x density). */
	static final float CIRRUS_SIGMA = 18f, ALTO_LAYER_SIGMA = 6f, ALTO_LAYER_ABOVE = 450f;

	/** live: mcopt.shade.clouds.cirrusIntortus, the curled cirrus layer (alongside the cirrus fibratus; opt-in, false). */
	public static boolean cirrusIntortus() {
		return Live.b("mcopt.shade.clouds.cirrusIntortus", false);
	}

	/** live: mcopt.shade.clouds.highSheet, the high sheet of broken blankets (opt-in, false). */
	public static boolean highSheet() {
		return Live.b("mcopt.shade.clouds.highSheet", false);
	}

	/** live: mcopt.shade.clouds.cirrusCurl, how strongly the cirrus' filaments are swirled (1 = default, 0 = straight, 0..3). */
	public static float cirrusCurl() {
		return Live.f("mcopt.shade.clouds.cirrusCurl", 1f, 0f, 3f);
	}

	/** live: mcopt.shade.clouds.cirrusFilaments, the fine filaments' amount (0.4; 0 = smooth patches, 0..0.8). */
	public static float cirrusFilaments() {
		return Live.f("mcopt.shade.clouds.cirrusFilaments", 0.4f, 0f, 0.8f);
	}

	/** live: mcopt.shade.clouds.cirrusSize, a whole number 1..4: how many times finer the cirrus field is (1 = one weather tile per 16384 blocks). */
	public static float cirrusSize() {
		return Math.max(1, Math.min(4, Math.round(Live.f("mcopt.shade.clouds.cirrusSize", 1f, 1f, 4f))));
	}

	/** live: mcopt.shade.clouds.cirrusSoft, the cirrus' edge softness (1 = default, 0.4..2). */
	public static float cirrusSoft() {
		return Live.f("mcopt.shade.clouds.cirrusSoft", 1f, 0.4f, 2f);
	}

	/** live: mcopt.shade.clouds.cirrusDensity, a multiplier on the cirrus' thickness (the day's density x this; 0.1..4). */
	public static float cirrusDensity() {
		return Live.f("mcopt.shade.clouds.cirrusDensity", 0.15f, 0.1f, 4f);
	}

	/** live: mcopt.shade.clouds.altoLayer, the high sheet's amount x the day's (1; 0 = none, 0..2). */
	public static float altoLayer() {
		return Live.f("mcopt.shade.clouds.altoLayer", 1f, 0f, 2f);
	}

	/** live: mcopt.shade.clouds.altoLayerAbove, the high sheet's height over the cumulus base (450 blocks, 100..1500). */
	public static float altoLayerAbove() {
		return Live.f("mcopt.shade.clouds.altoLayerAbove", ALTO_LAYER_ABOVE, 100f, 1500f);
	}

	/** live: mcopt.shade.clouds.altoLayerDensity, a multiplier on the high sheet's thickness (1; 0.1..4). */
	public static float altoLayerDensity() {
		return Live.f("mcopt.shade.clouds.altoLayerDensity", 1f, 0.1f, 4f);
	}

	/** live: mcopt.shade.clouds.altoLayerSize, a whole number 1..4: how many times finer the sheet's field is. */
	public static float altoLayerSize() {
		return Math.max(1, Math.min(4, Math.round(Live.f("mcopt.shade.clouds.altoLayerSize", 1f, 1f, 4f))));
	}

	/** live: mcopt.shade.clouds.altoLayerHoles, how much the finer field breaks the sheet up (0.5; 0 = one blanket, 1 = very broken). */
	public static float altoLayerHoles() {
		return Live.f("mcopt.shade.clouds.altoLayerHoles", 0.5f, 0f, 1f);
	}

	/** live: mcopt.shade.clouds.altoLayerSoft, the sheet's shape exponent (2 = soft blankets, 1 = harder edges, 3 = very soft; 1..3). */
	public static float altoLayerSoft() {
		return Live.f("mcopt.shade.clouds.altoLayerSoft", 2f, 1f, 3f);
	}

	/** live: mcopt.shade.clouds.rainCoverage, how much rain closes the high sheet in (0.9 per unit of rain; 0..2). */
	public static float rainCoverage() {
		return Live.f("mcopt.shade.clouds.rainCoverage", 0.9f, 0f, 2f);
	}

	/** live: mcopt.shade.clouds.thunderCoverage, the same for thunder (1.0; 0..2). */
	public static float thunderCoverage() {
		return Live.f("mcopt.shade.clouds.thunderCoverage", 1.0f, 0f, 2f);
	}

	/** live: mcopt.shade.clouds.hgAnisotropy, Henyey-Greenstein forward-scattering g (-0.95..0.95; 0.8 = the previous look). */
	public static float hgAnisotropy() {
		return Live.f("mcopt.shade.clouds.hgAnisotropy", 0.8f, -0.95f, 0.95f);
	}

	/** live: mcopt.shade.clouds.sunSpread, broadens the HG lobe for a wider glow when the sun is behind cloud (0 = the previous look). */
	public static float sunSpread() {
		return Live.f("mcopt.shade.clouds.sunSpread", 0f, 0f, 1f);
	}

	/** live: mcopt.shade.clouds.smallPuff, extra billow/edge sculpting for the small-cumulus population (1.6; 0.5..2.5). */
	public static float smallPuff() {
		return Live.f("mcopt.shade.clouds.smallPuff", 1.6f, 0.5f, 2.5f);
	}

	// ---- (2026-12) daily cloud profiles (from the branch; merged into Metal's three layers) ----

	/** live: mcopt.shade.clouds.dailyWeather, the twenty daily cloud profiles instead of the humidity-based weather (opt-in, false). */
	public static boolean dailyWeather() {
		return Live.b("mcopt.shade.clouds.dailyWeather", false);
	}

	/** live: mcopt.shade.clouds.dailyMode, 0 sequence, 1 deterministic random, 2 fixed, 3 shuffled bag (0..3; 3). */
	public static int dailyMode() {
		return clampInt(Live.i("mcopt.shade.clouds.dailyMode", 3), 0, 3);
	}

	/**
	 * live: mcopt.shade.clouds.dailyLink, how much of the daily variety is shared (0..1, 0.7): the day's own lean and the
	 * layer's, which move a layer's coverage and its density the same way. 0 = every value drifts on its own.
	 */
	public static float dailyLink() {
		return Live.f("mcopt.shade.clouds.dailyLink", 0.7f, 0f, 1f);
	}

	/**
	 * live: mcopt.shade.clouds.dailyRarity, how far the profiles' frequencies apply (0..1, 1): 1 = the weights as set (rare
	 * profiles rarely, common ones often), 0 = all twenty equally often.
	 */
	public static float dailyRarity() {
		return Live.f("mcopt.shade.clouds.dailyRarity", 1f, 0f, 1f);
	}

	/** live: mcopt.shade.clouds.dailyGradual, the shuffled bag avoids abrupt changes between days (a clear sky straight to a storm; true). */
	public static boolean dailyGradual() {
		return Live.b("mcopt.shade.clouds.dailyGradual", true);
	}

	/**
	 * live: mcopt.shade.clouds.dailyVariety, how far each day nudges its profile's amounts and densities, as a fraction of
	 * each value (0.15 = up to +-15 %; 0 = the profile exactly; 0..0.5). Zero stays zero: a clear profile stays clear.
	 */
	public static float dailyVariety() {
		return Live.f("mcopt.shade.clouds.dailyVariety", 0.15f, 0f, 0.5f);
	}

	/** live: mcopt.shade.clouds.dailyPreset, the fixed profile (0..19). */
	public static int dailyPreset() {
		return clampInt(Live.i("mcopt.shade.clouds.dailyPreset", 0), 0, 19);
	}

	/** live: mcopt.shade.clouds.dailyOffset, the sequence shift (-1000..1000). */
	public static int dailyOffset() {
		return clampInt(Live.i("mcopt.shade.clouds.dailyOffset", 0), -1000, 1000);
	}

	/** live: mcopt.shade.clouds.dailyTransition, seconds the weather takes to blend into a new profile (4; 0.25..120). */
	public static float dailyTransition() {
		return Live.f("mcopt.shade.clouds.dailyTransition", 4f, 0.25f, 120f);
	}

	public static final int DEBUG = Integer.getInteger("mcopt.shade.clouds.debug", 0);
	/**
	 * M3.1 performance pass (CLOUDS.md "M3.1 performance"): the cheaper ways of the passes and consumers (fog lookup only where
	 * it shows, VL cloud shadow every other step, the resolve's distance taps by gather, the march's sky lookup only where a
	 * cloud is). false = M3 exactly (the dev bits OLD_* all set).
	 */
	public static final boolean LEAN = flag("mcopt.shade.clouds.lean", true);
	/** Dev bits (mcopt.shade.clouds.dev, read every frame; 0 normally): price parts of the clouds inside one session. */
	public static final int DEV_NO_SCREEN = 1, DEV_NO_MAPS = 2, DEV_NO_SKY = 4, DEV_NO_FOG = 8, DEV_NO_SHADOW_USE = 16, DEV_NO_VL = 32,
		DEV_OLD_FOG = 256, DEV_OLD_VL = 512, DEV_OLD_RESOLVE = 1024, DEV_OLD_MARCH = 2048, DEV_SCALE_ALT = 4096, DEV_OLD_MIP = 8192,
		DEV_OLD_DOME = 16384, DEV_OLD_STABLE = 32768, DEV_OLD_LIGHT = 65536, DEV_OLD_BATCH = 131072, DEV_OLD_PAIR = 262144,
		DEV_CHECKER_ALT = 524288, DEV_OLD_SHADOW = 1048576,
		// (FT2.10) shadeFogAir2's clouds behind distant terrain from the border fog's start (FT2.9), not only in its last 30 %: set in
		// ShadeLook.clouds1.z while mcopt.shade.clouds.lateFog is false (CloudParams.packLook)
		DEV_EARLY_FOG = 2097152,
		// (FT2.12) diagnosis: shadeFogAir2 without its aerial blend toward the sky behind
		DEV_NO_AP = 4194304,
		// (FT2.12) FT2.11's aerial blend toward the sky behind with its glow around the sun: set while mcopt.shade.aerialSun is true
		DEV_AP_SUN = 8388608,
		// (2026-12-05) the march's light fetches issued ahead of the density test inside a cloud, as before light-after-hit (pricing; uses free bit 64 to stay under IEEE-754 float's 2^24 exact-int ceiling)
		DEV_PRE_LIGHT = 64;
	/**
	 * (FT2.12) mcopt.shade.aerialSun (false; read every frame): true = FT2.11, the land within the render distance blends toward the
	 * sky behind it with that sky's glow around the sun, unshadowed (a sun set behind a mountain glowed orange through it).
	 */
	public static boolean aerialSun() {
		return "true".equalsIgnoreCase(System.getProperty("mcopt.shade.aerialSun", "false").trim());
	}
	/** (FT2.10) mcopt.shade.clouds.lateFog (true; read every frame): the clouds show through the border fog only once the terrain is mostly gone. */
	public static boolean lateFog() {
		return flag("mcopt.shade.clouds.lateFog", true);
	}
	/** All M3.3 dev bits (the M3.2 way of every M3.3 change). */
	public static final int DEV_OLD_M33 = DEV_OLD_STABLE | DEV_OLD_LIGHT | DEV_OLD_BATCH | DEV_OLD_PAIR;
	public static final int DEV_OLD_ALL = DEV_OLD_FOG | DEV_OLD_VL | DEV_OLD_RESOLVE | DEV_OLD_MARCH | DEV_OLD_MIP | DEV_OLD_DOME;
	/** The history scale dev bit 4096 switches to (pricing another scale inside one session). */
	public static final float SCALE_ALT = clamp(floatProperty("mcopt.shade.clouds.scaleAlt", 0.4f), 0.2f, 1f);

	/** This frame's dev bits: mcopt.shade.clouds.dev (read every frame: the bench's price phases set it), plus OLD_* without LEAN. */
	public static int devBits() {
		return Integer.getInteger("mcopt.shade.clouds.dev", 0) | (LEAN ? 0 : DEV_OLD_ALL);
	}
	/**
	 * M3.3 mode bits (CloudParams.shadowDir.w, clouds.metal CLOUD_MODE_*; each off = M3.2's way). {@link #MODE_STABLE}
	 * (mcopt.shade.clouds.stable, default true): the march's start offsets from a per-pixel hash and the resolve that carries
	 * the clouds' distance in the history (no comb / hatching on soft edges in the wind or while turning; CLOUDS.md M3.3).
	 */
	public static final int MODE_STABLE = 1;
	/**
	 * {@link #MODE_LIGHT2} (mcopt.shade.clouds.halfLight, default false): the march's light march (and its sky-light sample)
	 * on every other in-cloud sample, the samples between lit by the mean of their neighbours'. Off by default: no gain
	 * measured in game (run m33c-2: march timer 0.394 vs 0.395 ms) for a small change of look.
	 */
	public static final int MODE_LIGHT2 = 2;
	/**
	 * {@link #MODE_BATCH} (mcopt.shade.clouds.batch, default true): a march sample's texture fetches issued together instead of
	 * one after the other (the march is latency-bound; same values: M3.3 price).
	 */
	public static final int MODE_BATCH = 4;
	/** {@link #MODE_PAIR} (mcopt.shade.clouds.pair, default true): the march's empty-air tests two at a time (same tests). */
	public static final int MODE_PAIR = 8;
	/**
	 * FT1.2 {@link #MODE_EDGE} (mcopt.shade.clouds.edgeGate, default true; Gael: pixelated cloud edges at sunset): the stable
	 * resolve keeps its history inside this frame's march colours only where the reprojection depends on the distance (the
	 * nearest and farthest march distance around land more than half a history pixel apart: camera motion, wind parallax),
	 * not on every soft edge against the sky. That clamp's box comes from the 1/3-resolution march, one per 3x3 block: it cut
	 * the edges into 3x3-block steps and left bright / dark specks (offline: edge error vs a 1x1 reference -15 %, same price).
	 */
	public static final int MODE_EDGE = 16;
	/**
	 * FT2.6 {@link #MODE_DRIFT} (mcopt.shade.clouds.driftClamp, default true; Gael's FT2.5 screenshots in a cloud: a comet tail
	 * from the sun): where the reprojection moves a history pixel against a pure turn (the camera's travel and the wind at a
	 * near cloud's distance: inside a cloud, flying next to one) the stable resolve keeps it inside this frame's march colours
	 * and caps its age low; far clouds don't drift, so they keep their history as before.
	 */
	public static final int MODE_DRIFT = 32;
	/**
	 * FT2.8 {@link #MODE_ZOOM} (mcopt.shade.clouds.zoomAge, default true; audit idx 12): zooming in (spyglass, FOV effects) keeps a
	 * magnified history at full age, so the clouds stayed blurry and blocky for 1-2 s; the resolve lowers its age by the magnification.
	 */
	public static final int MODE_ZOOM = 64;
	/**
	 * (2026-12) {@link #MODE_REALISTIC} (mcopt.shade.clouds.realistic, default true): the curled cirrus and the high sheet may draw
	 * (each is also opt-in: cirrusIntortus, highSheet). Read on the Java side only; the shader never tests this bit.
	 */
	public static final int MODE_REALISTIC = 128;

	/**
	 * This frame's mode bits (the flags are read every frame: the bench can switch them inside one session; dev bits 32768 /
	 * 65536 / 131072 = M3.2's march jitter and resolve / light march on every sample / fetch chains, for pricing with
	 * mcbench's cloudsDev phases; 262144 = the empty-air tests one at a time).
	 */
	public static int modeBits() {
		if (!M33) return 0;
		int dev = Integer.getInteger("mcopt.shade.clouds.dev", 0);
		return (flag("mcopt.shade.clouds.stable", true) && (dev & DEV_OLD_STABLE) == 0 ? MODE_STABLE : 0)
			| (flag("mcopt.shade.clouds.halfLight", false) && (dev & DEV_OLD_LIGHT) == 0 ? MODE_LIGHT2 : 0)
			| (flag("mcopt.shade.clouds.batch", true) && (dev & DEV_OLD_BATCH) == 0 ? MODE_BATCH : 0)
			| (flag("mcopt.shade.clouds.pair", true) && (dev & DEV_OLD_PAIR) == 0 ? MODE_PAIR : 0)
			| (flag("mcopt.shade.clouds.edgeGate", true) ? MODE_EDGE : 0)
			| (flag("mcopt.shade.clouds.driftClamp", true) ? MODE_DRIFT : 0)
			| (flag("mcopt.shade.clouds.zoomAge", true) ? MODE_ZOOM : 0)
			| (flag("mcopt.shade.clouds.realistic", true) ? MODE_REALISTIC : 0);
	}
	/**
	 * M3.4 (Gael: cloud edges look pixelated and flicker at sunset): the sky, fog and VL read the clouds' history (0.45 of the
	 * screen at balanced, magnified ~2.2x) with a cubic B-spline (4 bilinear taps) instead of one bilinear tap: no texel
	 * blocks on soft edges, and the march's per-pixel grain smoothed. mcopt.shade.clouds.smooth (read every frame, default false = M3.3).
	 */
	public static boolean smooth() {
		return flag("mcopt.shade.clouds.smooth", SMOOTH_DEFAULT);
	}

	static final boolean SMOOTH_DEFAULT = false; // (run cl1: +0.21 ms with every cloud read smoothed, and the edge specks stay: off)
	public static final boolean GPU_TIMER = Boolean.getBoolean("mcopt.shade.clouds.gpuTimer");
	/**
	 * (v12-opt) The march and resolves specialized for the dev bits, mode bits and style the settings have at startup (clouds.metal
	 * CLOUD_FC_*: the code of the modes that are off left out; the same arithmetic), bound on the frames that carry exactly those
	 * values. mcopt.shade.cloudLean: false at startup = never built; false live = the generic passes.
	 */
	public static final boolean LEAN_PASSES = !"false".equals(System.getProperty("mcopt.shade.cloudLean"));
	public static final boolean LOG = GPU_TIMER || Boolean.getBoolean("mcopt.shade.clouds.log");

	private CloudConfig() {
	}

	/** The MSL of the passes: ShadeMsl.prelude() + clouds.metal (mcclouds.m; validate.sh). */
	public static String source() {
		return mcopt.metal.shade.ShadeMsl.prelude() + "\n" + mcopt.metal.shade.ShadeMsl.resource("clouds.metal");
	}

	static String describe() {
		return (BLOCKY ? "blocky at start, " : "") + "preset " + Shade.PRESET + ", scale " + SCALE + " (" + CHECKER + "x" + CHECKER + " checkerboard)" + ", " + STEPS + "/" + LIGHT_STEPS + " steps"
			+ (SHADOWS ? ", shadows " + SHADOW_STRENGTH : ", no shadows") + (DOME ? ", dome " + DOME_STEPS + " steps" : "") + (CIRRUS ? ", cirrus" : "")
			+ (LEAN ? "" : ", not lean (M3 passes)");
	}

	static boolean flag(String key, boolean def) {
		String v = System.getProperty(key);
		return v == null ? def : Boolean.parseBoolean(v.trim());
	}

	static float floatProperty(String key, float def) {
		String v = System.getProperty(key);
		if (v == null) return def;
		try {
			float parsed = Float.parseFloat(v.trim());
			return Float.isFinite(parsed) ? parsed : def;
		} catch (NumberFormatException e) {
			return def;
		}
	}

	private static float clamp(float v, float lo, float hi) {
		return Math.max(lo, Math.min(hi, v));
	}

	private static int clampInt(int v, int lo, int hi) {
		return Math.max(lo, Math.min(hi, v));
	}

	/**
	 * (parallel compile, mcopt.metal.shade.ShadeCompile) ShadeClouds' library and pipelines, made off the render thread and
	 * released again (mc_clouds_warm: mc_clouds_new's pipelines without its textures and noise bakes): its own setup then
	 * finds them in Metal's shader cache.
	 */
	public static void warmUp(long ctx) {
		long lib = mcopt.metal.shade.ShadeCompile.library(ctx, source());
		try {
			int looks = stormLooks();
			int failed = CloudNative.warm(ctx, lib, looks);
			if (failed != 0) throw new IllegalStateException(failed + " cloud pipelines failed");
			// (v12-opt) and the specialized march and resolves for the startup settings (ShadeClouds.init builds the same)
			if (LEAN_PASSES) CloudNative.warmLean(ctx, lib, devBits(), modeBits(), ShadeClouds.leanStyle(), looks);
		} finally {
			mcopt.metal.MetalBridge.release(lib);
		}
	}
}
