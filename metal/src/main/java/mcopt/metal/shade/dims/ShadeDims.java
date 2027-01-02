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
package mcopt.metal.shade.dims;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import mcopt.metal.shade.Live;
import mcopt.metal.shade.ShadeFrame;
import mcopt.metal.shade.ShadeLook;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.state.level.SkyRenderState;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.biome.Biomes;
import org.joml.Matrix3f;
import org.joml.Vector3f;

/**
 * The CPU half of M3's sky and dimension looks (bible E04 aurora, E24 Nether, E25 End). Once per frame, between the
 * atmosphere update and the packing of ShadeFrame / ShadeLook (ShadeFrameUpdater):
 * <ul>
 * <li><b>Nether</b>: the biome at the camera (5 palettes, smoothed) gives the ambient (ShadeFrame.ambient*), the fog colour
 * and density, the lava up-light; vanilla's fog is pushed away (DimsFogMixin) and our fog is applied from depth in the final
 * pass.</li>
 * <li><b>End</b>: a fixed ivory-tinted key light ("a dead star", elevation 55 degrees) with shadows (the shadow pass reads
 * {@link #endLight}), lavender ambient, a thin haze, the sky palette (gradient, eclipse, nebula, beams), the End flash.</li>
 * <li><b>Overworld</b>: the aurora's strength (cold biome, clear night, hashed per night) and a faint green in the night
 * ambient while it shows.</li>
 * </ul>
 * Outside the overworld ShadeFrame.horizon[0..7] (the deprecated M1 horizon table, unused there) carries the palette
 * (SHADE_DP_* in shade_dims.metal); ShadeLook.dimTint (fog density, lava sea level, lava up-light, flags), ShadeLook.flash (End
 * flash direction, intensity) and ShadeLook.night.z (aurora) are written by {@link #pack}. Render thread only.
 */
public final class ShadeDims {
	/** The exposure the dimension palettes are authored for (a torch-lit white wall at ~1.2 after exposure, like the overworld at night). */
	static final float E_REF = 0.86f;
	/** The End's exposure relative to the palettes' reference: -0.4 EV, the island read pale lilac-white at E_REF (2026-10-07 shots). */
	static final float END_EXPOSURE = 0.76f;
	/**
	 * sunPath.z bit (ShadeFrame dev bits field): Nether/End terrain is lit per pixel (shade_dims.metal SHADE_FLAG_DIMS_LIT).
	 * 1 << 23: the top bit a float holds exactly together with every lower one. Convention (M3 merge): mcopt.shade.dev toggles
	 * count up from 1 (M2 1-16, weather 1024-65536), per-frame state flags count down from 1 << 23.
	 */
	public static final int FLAG_DIMS_LIT = 1 << 23;
	/** ShadeLook.tier.y feature bits of this module (high bits, clear of the M2/M3 feature bits counted up from 128). */
	public static final int FEATURE_DIMS = 1 << 20, FEATURE_MEDIA = 1 << 21, FEATURE_SHIMMER = 1 << 22;

	// Nether biome palettes (bible E24): fog, ambient, accent (sRGB hex); fog density multiplier
	private static final int[][] NETHER_HEX = {
		{0x3A0F08, 0x7A2A14, 0xFF6A1E}, // nether wastes
		{0x3A0610, 0x8A1E2A, 0xFFB060}, // crimson forest
		{0x0A2A2E, 0x1E6E6A, 0x5A2A7A}, // warped forest
		{0x0E2A33, 0x2E7A8A, 0x3FE0FF}, // soul sand valley
		{0x2E2C33, 0x6A6A72, 0xCFCFD6}, // basalt deltas (fog a little darker than the bible's #3A3A40: ash, not mist)
	};
	private static final float[] NETHER_DENSITY = {1.0f, 1.15f, 1.05f, 1.2f, 1.3f};
	/** Lava up-light at the lava sea (luminance, irradiance / pi) per biome: soul sand valley and warped have little lava. */
	private static final float[] NETHER_LAVA = {1.0f, 0.8f, 0.45f, 0.35f, 0.7f};

	// tuning (luminance after exposure E_REF: what a white surface / the fog shows)
	static final float NETHER_AMBIENT = 0.26f, NETHER_FOG_GAIN = 3.0f, NETHER_LAVA_UP = 0.55f, NETHER_LAVA_Y = 31f, NETHER_SIGMA = 1.2f;
	// (Bliss-style End storm, 2026-12-31) The base haze stays at 0.0045 so the island's eye is readable even at high user.endFog;
	// the thick storm wall is the radial band in shadeDimsFog (x8 outside the eye) plus the endVoid volume.
	static final float END_KEY = 0.72f, END_AMBIENT = 0.135f, END_FOG = 0.042f, END_FOG_SIGMA = 0.0045f;
	static final float END_ELEVATION = 55f, END_AZIMUTH = 30f;

	private static final float[] netherW = {1f, 0f, 0f, 0f, 0f};
	private static float cold, aurora, flash;
	/** (1.1) mcopt.shade.user.auroraBrightness this frame (1 = as released, 0..3): on NIGHT.z and the aurora's green in the ambient. */
	private static float auroraGain = 1f;
	private static final Vector3f flashDir = new Vector3f(0, 1, 0);
	// (mcopt.shade.endStorm.flashes) Procedural End storm flashes: a scheduled event has 2-3 sharp pulses over ~0.7 s and a
	// random direction above the horizon; they add to / override the vanilla End flash while the End storm is on.
	private static float stormFlash, stormPeak;
	private static double stormClock, stormNext, stormEventStart;
	private static final double[] stormPulseAt = new double[3];
	private static final float[] stormPulseW = new float[3];
	private static final Vector3f stormDir = new Vector3f(0, 1, 0);
	private static final java.util.Random STORM_RNG = new java.util.Random(0x5EEDC0DEL);
	private static boolean stormActive;
	private static int sampleTick;
	private static int lastDim = -1;
	/** Vanilla's environmental fog end in this dimension (before DimsFogMixin pushed it away). */
	private static volatile float vanillaFogEnd = 96f, vanillaFogStart = 10f;
	private static float fogEnd = 96f;
	private static boolean dimsLit;
	private static boolean entitiesLit;
	private static final float[] endLight = endDirection();
	/** This frame's End key light direction: the storm's overhead plasma while inside, else {@link #endLight}. */
	private static final float[] lightNow = endLight.clone();

	private ShadeDims() {
	}

	/** The End key light's direction (unit, toward the light); the shadow pass draws its map from it. */
	public static float[] endLight() {
		return endLight;
	}

	/** (mcopt.shade.endStorm) This frame's End key light: overhead inside the storm, the fixed galaxy key above it. */
	public static float[] endLightNow() {
		return lightNow;
	}

	private static float[] endDirection() {
		double e = Math.toRadians(END_ELEVATION), a = Math.toRadians(END_AZIMUTH);
		return new float[] {(float) (Math.cos(e) * Math.sin(a)), (float) Math.sin(e), (float) (Math.cos(e) * Math.cos(a))};
	}

	/**
	 * The shader lights entities in this dimension (shade_entity.metal): the overworld, or the Nether and End with their own
	 * lighting on. Elsewhere entities keep the game's colour (ShadeGlowSquidMixin follows it).
	 */
	public static boolean entitiesLit() {
		return entitiesLit;
	}

	/** DimsFogMixin: vanilla's fog distances in the Nether / End before they are pushed away (our fog scales with them). */
	public static void vanillaFog(float start, float end) {
		vanillaFogStart = start;
		vanillaFogEnd = end;
	}

	/**
	 * Dev / bench: mcopt.shade.dims.pause=true (a system property read every frame) turns the Nether and End looks off live
	 * (M2.1's look: vanilla fog and sky, lightmap lighting, no End shadows), for the bench's in-session price A/B.
	 */
	public static boolean paused() {
		return Boolean.getBoolean("mcopt.shade.dims.pause");
	}

	/**
	 * M3.3 (mcopt.shade.dims.endBlob, default true, read every frame; false = M3.2): in the End with its key light's shadows
	 * on, vanilla's blob shadow under entities is dropped (EntityCasters.dropBlob), as on sunlit ground in the overworld: the
	 * End's receivers look the map up everywhere (no sky-light gate there), so the real shadow is always drawn next to it.
	 */
	public static boolean endDropsBlob() {
		return endDropsBlob;
	}

	private static volatile boolean endDropsBlob;

	/**
	 * M3.3 (mcopt.shade.dims.netherLean, default true, read every frame; false = M3.2): the Nether's terrain draws with its
	 * lean variant (ShadeLean LEAN_NETHER, sodium_terrain.fs.metal SHADE_LEAN_NETHER: the shadow-map, cloud, overworld fog
	 * and lightning code compiled out). Same image, fewer registers.
	 */
	public static boolean netherLean() {
		return !"false".equals(System.getProperty("mcopt.shade.dims.netherLean"));
	}

	/**
	 * M3.3 (mcopt.shade.dims.netherLight, read every frame): "full" = the Nether lit per pixel (M3.2); "vanilla" = vanilla's
	 * lightmapped terrain, entities and particles (M2.1's, the cheap path) under our Nether fog and palette. Default: vanilla
	 * at the performance preset, full otherwise. (Pricing: SKYDIMS.md, M3.3 Status.)
	 */
	public static boolean netherVanillaLight() {
		String v = System.getProperty("mcopt.shade.dims.netherLight");
		return v == null ? mcopt.metal.shade.Shade.TIER == 0 && NETHER_VANILLA_AT_PERFORMANCE : "vanilla".equalsIgnoreCase(v.trim());
	}

	/** Whether the performance preset defaults to the vanilla-light Nether (decided by the M3.3 price; see SKYDIMS.md). */
	static final boolean NETHER_VANILLA_AT_PERFORMANCE = false;

	/** Whether the Nether / End looks are on this frame (mcopt.shade.dims and not paused). */
	public static boolean on() {
		return DimsConfig.DIMS && !paused();
	}

	/**
	 * How far terrain is drawn in the Nether, as a multiple of vanilla's environmental fog end (0 = the whole render
	 * distance, the default). Sodium stops drawing chunks where vanilla's fog ends ("fog occlusion"); our fog replaces
	 * vanilla's, so the whole render distance is drawn. A cut at 1.7x vanilla's end (our border fog closing the view there)
	 * measured no gain (in-session A/B, runs sdr-r1 vs sdr-r4: the Nether's +0.5 ms is the per-pixel lighting, not the extra
	 * chunks), so it is off by default; mcopt.shade.netherView=N sets it.
	 */
	static final float NETHER_VIEW = DimsConfig.floatFlag("mcopt.shade.netherView", 0f, 0f, 100f);
	private static volatile float netherCull;

	/** DimsFogMixin, Nether in open air: the distance vanilla's fog (and so Sodium's culling) should end at (0: none). */
	public static float netherCull(float vanillaEnd) {
		float c = NETHER_VIEW > 0f ? Math.max(vanillaEnd * NETHER_VIEW, 32f) : 0f;
		netherCull = c;
		return c;
	}

	/** Whether Nether/End fog is ours (vanilla's environmental fog is pushed away by DimsFogMixin). */
	public static boolean ownsFog(int dimension) {
		return on() && (dimension == ShadeFrame.DIM_NETHER || dimension == ShadeFrame.DIM_END);
	}

	/** Both the fog uniform and the shaded pipelines keep vanilla fog throughout blindness and darkness, including their fades. */
	public static boolean replaceAirFog(float end, boolean effect) {
		return !effect && end >= 24f;
	}

	/**
	 * After ShadeFrame.updateAtmosphere (which, outside the overworld, computed a noon sky we don't use), before the shadow
	 * glue and the art layer: the dimension's light, ambient, palette and exposure, or the aurora's state in the overworld.
	 */
	public static void update(ShadeFrame f, ClientLevel level, SkyRenderState sky, BlockPos camera, float dt, boolean snap) {
		boolean changed = lastDim != f.dimension;
		lastDim = f.dimension;
		if (changed) {
			bossFogWeight = 0f;
			// reset the storm's flash schedule when the dimension changes
			stormActive = false;
			stormFlash = 0f;
			stormClock = 0.0;
			stormNext = 0.0;
			flash = 0f;
		}
		float k = snap || changed ? 1f : 1f - (float) Math.exp(-Math.max(dt, 0f) / 3f);
		if (f.dimension != ShadeFrame.DIM_END) System.arraycopy(endLight, 0, lightNow, 0, 3);
		dimsLit = on() && (f.dimension == ShadeFrame.DIM_NETHER || f.dimension == ShadeFrame.DIM_END);
		// (1.1) mcopt.shade.endShadows live
		endDropsBlob = dimsLit && f.dimension == ShadeFrame.DIM_END && DimsConfig.endShadows() && !"false".equals(System.getProperty("mcopt.shade.dims.endBlob"));
		auroraGain = DimsConfig.user("mcopt.shade.user.auroraBrightness"); // (1.1) live
		if (f.dimension == ShadeFrame.DIM_OVERWORLD) {
			overworld(f, level, camera, dt, snap || changed);
			// M3.3: the reduced-resolution aurora pass this frame (mcopt.shade.aurora.half); (1.1) by the strength as packed
			ShadeAurora.decide(aurora * auroraGain);
			ShadeEndVoid.off();
			stormInside = 0f;
			return;
		}
		aurora = 0f;
		ShadeAurora.off();
		if (!dimsLit) {
			ShadeEndVoid.off();
			stormInside = 0f;
			System.arraycopy(endLight, 0, lightNow, 0, 3);
			return;
		}
		if (f.dimension == ShadeFrame.DIM_END) ShadeEndVoid.decide(f); else ShadeEndVoid.off();
		if (f.dimension == ShadeFrame.DIM_NETHER) stormInside = 0f;
		fogEnd += (Math.max(vanillaFogEnd, 8f) - fogEnd) * k;
		if (f.fogType == ShadeFrame.FOG_AIR && replaceAirFog(f.fogEnvEnd,
			Minecraft.getInstance().gameRenderer.gameRenderState().levelRenderState.cameraRenderState.entityRenderState.doesMobEffectBlockSky)) {
			f.fogColor[3] = 0f;
		}
		f.exposure = f.dimension == ShadeFrame.DIM_END ? E_REF * END_EXPOSURE : E_REF;
		for (int i = 0; i < 8; i++) java.util.Arrays.fill(f.sky.horizon[i], 0f);
		if (f.dimension == ShadeFrame.DIM_NETHER) nether(f, level, camera, k);
		else end(f, sky, k, dt);
	}

	private static void nether(ShadeFrame f, ClientLevel level, BlockPos camera, float k) {
		int b = 0;
		if (level != null) {
			Holder<Biome> h = level.getBiomeManager().getBiome(camera);
			b = h.is(Biomes.CRIMSON_FOREST) ? 1 : h.is(Biomes.WARPED_FOREST) ? 2 : h.is(Biomes.SOUL_SAND_VALLEY) ? 3 : h.is(Biomes.BASALT_DELTAS) ? 4 : 0;
		}
		for (int i = 0; i < 5; i++) netherW[i] += ((i == b ? 1f : 0f) - netherW[i]) * k;
		float[] fog = new float[3], amb = new float[3], acc = new float[3];
		float density = 0f, lava = 0f, fogLuma = 0f;
		for (int i = 0; i < 5; i++) {
			float w = netherW[i];
			if (w < 1e-4f) continue;
			addChroma(fog, NETHER_HEX[i][0], w);
			fogLuma += luma(srgbLin(NETHER_HEX[i][0])) * w;
			addChroma(amb, NETHER_HEX[i][1], w);
			addChroma(acc, NETHER_HEX[i][2], w);
			density += NETHER_DENSITY[i] * w;
			lava += NETHER_LAVA[i] * w;
		}
		// ambient: half the palette's hue over a warm neutral (netherrack is red already), at NETHER_AMBIENT after exposure
		float[] warm = {1.0f, 0.9f, 0.8f};
		for (int c = 0; c < 3; c++) amb[c] = 0.5f * amb[c] + 0.5f * warm[c];
		setLuma(amb, NETHER_AMBIENT * DimsConfig.user("mcopt.shade.user.netherLight") / E_REF); // (1.1) the player's Nether light, live
		float[] up = amb.clone(), down = amb.clone(), side = amb.clone();
		scale(up, 0.85f); // the ceiling's light from above is a little dimmer; lava fills from below (shader)
		scale(down, 1.0f);
		copy3(up, f.sky.ambientSky);
		copy3(down, f.sky.ambientGround);
		copy3(side, f.sky.ambientToward);
		copy3(side, f.sky.ambientAway);
		java.util.Arrays.fill(f.sky.light, 0f);
		f.sky.sunLight = false;
		// fog in-scatter radiance (pre-exposure) and the lava glow (warm, from the accent of the wastes); (1.1) the player's fog
		// glow, lava glow and fog density (mcopt.shade.user.netherFogGlow / .lavaGlow / .netherFog, live; 1 = as released)
		float glow = NETHER_FOG_GAIN * DimsConfig.user("mcopt.shade.user.netherFogGlow");
		setLuma(fog, fogLuma * glow / E_REF); // the palette's fog as the screen should show it, a little lifted
		copy3(fog, f.sky.horizon[0]);
		// (look pass) with mcopt.shade.lava.light (live, 1) lava's own light colour, as the coloured lights' (colorlight.metal
		// SHADE_CL_LAVA) and the path tracer's (ShadeGiMaterials.LAVA_COLOUR) give it; 0 = the torch-like orange before it
		float[] lavaC = mcopt.metal.shade.Live.i("mcopt.shade.lava.light", 1) == 1 ? new float[] {1.0f, 0.27f, 0.05f} : new float[] {1.0f, 0.42f, 0.12f};
		setLuma(lavaC, NETHER_LAVA_UP * DimsConfig.user("mcopt.shade.user.lavaGlow") / E_REF * lava);
		copy3(lavaC, f.sky.horizon[1]);
		setLuma(acc, fogLuma * glow / E_REF);
		copy3(acc, f.sky.horizon[2]);
		fogDensity = NETHER_SIGMA / Math.max(fogEnd, 16f) * density * DimsConfig.user("mcopt.shade.user.netherFog");
	}

	private static float fogDensity;
	private static boolean bossFog;
	private static float bossFogWeight;
	/** (mcopt.shade.endStorm) 1 inside the End storm (below its ceiling), 0 above it; written into ShadeLook.endStorm by pack. */
	private static float stormInside;

	private static void end(ShadeFrame f, SkyRenderState sky, float k, float dt) {
		float[] key = srgbLin(0xC7B8FF);
		// Normalize the original violet once, before changing any channel. White lets the stone's ivory show through.
		float keyY = Math.max(luma(key), 1e-6f);
		for (int c = 0; c < 3; c++) key[c] = 0.30f * key[c] / keyY + 0.70f;
		// (1.1) the player's End light (mcopt.shade.user.endLight, live; 1 = as released): the key light and the ambient
		float light = DimsConfig.user("mcopt.shade.user.endLight");
		scale(key, END_KEY * light / E_REF);
		float[] amb = srgbLin(0xB4A1E0);
		float ambientY = END_AMBIENT * light / E_REF;
		setLuma(amb, ambientY);
		float[] ground = amb.clone();
		scale(ground, 0.55f);
		// Warm bounce from the island contributes 12% of the side light at the same luminance.
		float[] side = srgbLin(0xFFE1B8);
		setLuma(side, ambientY);
		for (int c = 0; c < 3; c++) side[c] = 0.8f * (0.88f * amb[c] + 0.12f * side[c]);
		// (mcopt.shade.endStorm) While the camera is inside the storm, the key light and ambient come chiefly from a blue
		// plasma glow above the storm top instead of the ivory/lavender galaxy key (and its warm island bounce, which made
		// the storm-lit End read warm); above the ceiling (y ~110-160) they blend back to the normal End key light so
		// exiting the storm returns the galaxy/black-hole look.
		boolean stormLook = Live.f("mcopt.shade.endVoid", 1f, 0f, 2f) > 0f && Live.f("mcopt.shade.dims.endFog", 1f, 0f, 2f) > 0f;
		float camY = (float) f.cameraY;
		stormInside = stormLook ? 1f - smooth(110f, 160f, camY) : 0f;
		if (stormInside > 0f) {
			float s = stormInside;
			// Blue-slate plasma: chosen so blue dominates red and green after the yellow end-stone albedo (~0.72, 0.75, 0.35
			// linear) multiplies it, cooling the stone to grey-blue instead of reading green (0.42, 0.55, 0.78 gave a green
			// cast on end stone) or warm/yellow. Desaturated enough to read as plasma, not neon.
			float[] plasmaKey = {0.36f, 0.44f, 0.95f};
			setLuma(plasmaKey, END_KEY * light / E_REF);
			float[] plasmaAmb = {0.34f, 0.42f, 0.92f};
			setLuma(plasmaAmb, ambientY * 1.05f);
			float[] plasmaGround = plasmaAmb.clone();
			scale(plasmaGround, 0.62f);
			float[] plasmaSide = plasmaAmb.clone();
			scale(plasmaSide, 0.85f);
			for (int c = 0; c < 3; c++) {
				key[c] += (plasmaKey[c] - key[c]) * s;
				amb[c] += (plasmaAmb[c] - amb[c]) * s;
				ground[c] += (plasmaGround[c] - ground[c]) * s;
				side[c] += (plasmaSide[c] - side[c]) * s;
			}
		}
		copy3(key, f.sky.light);
		f.sky.sunLight = true;
		// Direction switches once, near the storm ceiling's midpoint: the shadow map's far cascade is cached for a fixed
		// direction, and the colour blend already hides the switch. Inside the storm the plasma comes from overhead (a few
		// degrees off the vertical along the galaxy key's azimuth).
		if (stormInside > 0.5f) {
			float px = endLight[0] * 0.18f, py = 1.0f, pz = endLight[2] * 0.18f;
			float pl = (float) Math.sqrt(px * px + py * py + pz * pz);
			f.sky.lightDir[0] = px / pl;
			f.sky.lightDir[1] = py / pl;
			f.sky.lightDir[2] = pz / pl;
		} else {
			System.arraycopy(endLight, 0, f.sky.lightDir, 0, 3);
		}
		System.arraycopy(f.sky.lightDir, 0, lightNow, 0, 3);
		copy3(amb, f.sky.ambientSky);
		copy3(ground, f.sky.ambientGround);
		copy3(side, f.sky.ambientToward);
		copy3(side, f.sky.ambientAway);
		// The air's own colour: a deep violet (red three fifths of the blue in linear, green down to an eighth), so the
		// distances fade into the dimension rather than into the sky's indigo. END_FOG keeps it a dark violet: the haze is
		// well under the lit stone's luminance (END_FOG vs E_REF, the reference the islands read pale lilac-white at).
		float[] fog = srgbLin(0x2A0F38);
		setLuma(fog, END_FOG / E_REF);
		// Deepen the island haze only with the layered End fog. Above 100% only its density increases.
		float layers = Live.f("mcopt.shade.dims.endFog", 0f, 0f, 1f);
		if (layers > 0f) {
			float[] violet = srgbLin(0x2A0F38);
			setLuma(violet, 0.042f / E_REF);
			for (int c = 0; c < 3; c++) fog[c] += (violet[c] - fog[c]) * layers;
		}
		copy3(fog, f.sky.horizon[0]);
		// Use the same submerged colour for distant geometry and the underside of the water. Keep the game's
		// fog range, alpha and status effects. The End has no skylight from which to infer the water's brightness.
		if (f.fogType == ShadeFrame.FOG_WATER && !Minecraft.getInstance().gameRenderer.gameRenderState().levelRenderState.cameraRenderState.entityRenderState.doesMobEffectBlockSky) {
			float[] water = {0.30f * fog[0] + 0.05f * amb[0], 0.55f * fog[1] + 0.12f * amb[1], 0.55f * fog[2] + 0.14f * amb[2]};
			ShadeFrame.output(water, f.exposure, f.fogColor);
		}
		// sky: zenith, horizon (sRGB of what the screen shows at E_REF), beams, filaments, nebula hues; (1.1) x the player's End
		// sky (mcopt.shade.user.endSky, live; 1 = as released)
		float skyGain = DimsConfig.user("mcopt.shade.user.endSky");
		putSky(f.sky.horizon[2], 0x07050F, skyGain);
		putSky(f.sky.horizon[3], 0x1C1230, skyGain);
		putSky(f.sky.horizon[4], 0x9A6AFF, skyGain);
		putSky(f.sky.horizon[5], 0x6AE0FF, skyGain);
		putSky(f.sky.horizon[6], 0x6A3FA0, 0.7f * skyGain); // the nebula a little fainter: a hint in the void, not cyan smoke
		putSky(f.sky.horizon[7], 0x2F7F8F, 0.6f * skyGain);
		// Ease the dragon's extra haze in and out independently of the exposure snap when entering the End.
		bossFog = Minecraft.getInstance().gui.hud.getBossOverlay().shouldCreateWorldFog();
		bossFogWeight += ((bossFog ? 1f : 0f) - bossFogWeight) * (1f - (float) Math.exp(-Math.max(dt, 0f) / 1.5f));
		fogDensity = END_FOG_SIGMA * DimsConfig.user("mcopt.shade.user.endFog") * (1f + 0.5f * bossFogWeight);
		// the End flash (26.x): direction from the sky state's angles, as SkyRenderer places its sprite; plus
		// (mcopt.shade.endStorm.flashes, live default true) procedural storm lightning flashes while the End storm is on
		boolean stormOn = Live.b("mcopt.shade.endStorm.flashes", true)
			&& Live.f("mcopt.shade.endVoid", 1f, 0f, 2f) > 0f && Live.f("mcopt.shade.dims.endFog", 1f, 0f, 2f) > 0f;
		stormFlash = 0f;
		if (stormOn) {
			double step = Math.min(Math.max(dt, 0f), 0.1f);
			if (!stormActive) {
				stormActive = true;
				stormClock = 0.0;
				stormNext = 0.8 + STORM_RNG.nextDouble() * 2.0; // first flash within ~3 s of entering
				stormEventStart = -10.0;
			}
			stormClock += step;
			if (stormClock >= stormNext) {
				double az = STORM_RNG.nextDouble() * Math.PI * 2.0;
				double el = Math.toRadians(8.0 + STORM_RNG.nextDouble() * 55.0); // above the horizon, over the storm wall
				stormDir.set((float) (Math.cos(el) * Math.sin(az)), (float) Math.sin(el), (float) (Math.cos(el) * Math.cos(az))).normalize();
				stormPeak = 0.7f + STORM_RNG.nextFloat() * 0.8f;
				stormEventStart = stormClock;
				stormPulseAt[0] = 0.0;
				stormPulseAt[1] = 0.06 + STORM_RNG.nextDouble() * 0.05;
				stormPulseAt[2] = 0.14 + STORM_RNG.nextDouble() * 0.09;
				stormPulseW[0] = 1.0f;
				stormPulseW[1] = 0.55f + STORM_RNG.nextFloat() * 0.30f;
				stormPulseW[2] = 0.30f + STORM_RNG.nextFloat() * 0.25f;
				stormNext = stormClock + 2.8 + STORM_RNG.nextDouble() * 4.5; // next event start, 2.8-7.3 s later
			}
			double e = stormClock - stormEventStart;
			if (e >= 0.0 && e < 0.75) {
				for (int i = 0; i < 3; i++) {
					double p = e - stormPulseAt[i];
					if (p < 0.0) continue;
					float shape = p < 0.025 ? (float) (p / 0.025) : (float) Math.exp(-(p - 0.025) / 0.085);
					stormFlash = Math.max(stormFlash, stormPulseW[i] * shape * stormPeak);
				}
			}
		} else {
			stormActive = false;
		}
		float target = sky.endFlashIntensity;
		boolean stormHit = stormOn && stormFlash > target;
		if (stormHit) target = stormFlash;
		// fast attack, ~0.1 s decay for the storms; the vanilla flash keeps its slower smoothing
		float rate = target > flash ? 1f - (float) Math.exp(-Math.max(dt, 0f) * (stormHit ? 55f : 18f))
			: 1f - (float) Math.exp(-Math.max(dt, 0f) * 10f);
		flash += (target - flash) * rate;
		if (target > 1e-4f) {
			if (stormHit) {
				flashDir.set(stormDir);
			} else {
				Matrix3f m = new Matrix3f().rotateY((float) Math.toRadians(180f - sky.endFlashYAngle)).rotateX((float) Math.toRadians(-90f - sky.endFlashXAngle));
				m.transform(new Vector3f(0, 1, 0), flashDir).normalize();
			}
		}
	}

	private static void overworld(ShadeFrame f, ClientLevel level, BlockPos camera, float dt, boolean snap) {
		if (DimsConfig.aurora() == 0 || level == null || Boolean.getBoolean("mcopt.shade.aurora.pause")) { // (pause: M3.3 bench price, live)
			aurora = 0f;
			return;
		}
		if ((sampleTick++ & 7) == 0 || snap) {
			Holder<Biome> h = level.getBiomeManager().getBiome(camera);
			float t = h.value().getBaseTemperature();
			float target = t < 0.05f ? 1f : t < 0.3f ? 0.6f : 0f;
			cold = snap ? target : cold + (target - cold) * (1f - (float) Math.exp(-8f * Math.max(dt, 0f) / 6f));
		}
		long day = Math.floorDiv(level.getDefaultClockTime() - 6000L, 24000L); // a night belongs to the day it starts in (1.2.7, audit D1: days
			// from noon to noon; "+ 6000" turned the day over at midnight, 18000, so a night's aurora chance flipped halfway through)
		// (clear skies) the aurora follows the daily weather (AuroraNights): mostly on clear nights (the night of a clear day), on
		// cloudy ones likelier the drier, as often overall as before. Only when the clouds drawn follow the weather (vanilla's or
		// none: the nights as before)
		float share = mcopt.metal.shade.clouds.ShadeClouds.followsWeather() ? mcopt.metal.shade.clouds.CloudConfig.clearDays() : 0f;
		int tonight = AuroraNights.tonight(day, share, mcopt.metal.shade.clouds.CloudConfig.SEED);
		float chance = (tonight & AuroraNights.MILD) != 0 ? 1f : 0f;
		float coldNight = (tonight & AuroraNights.COLD) != 0 ? 1f : 0f;
		// auto (Gael, 2026-10-08, "frecuentes"): every clear night in cold biomes (0.6 in cool ones; (clear skies) and half the
		// cloudy ones), and on about one night in three anywhere else at half strength; rare = M3's auto (cold biomes, those
		// nights only); always = every night
		float want = switch (DimsConfig.aurora()) {
			case 2 -> 1f;
			case 3 -> cold * chance;
			default -> Math.max(cold * coldNight, 0.5f * chance);
		};
		float night = 1f - smooth(-0.22f, -0.06f, f.sunDir.y);
		want *= night * (1f - f.rain);
		float k = snap ? 1f : 1f - (float) Math.exp(-Math.max(dt, 0f) / 4f);
		aurora += (want - aurora) * k;
		if (aurora > 1e-3f) {
			// a dimmed copy of its light in the night's ambient: snow and the ground pick up a faint green ((1.1) x the player's
			// aurora brightness)
			float l = 0.2126f * f.sky.ambientSky[0] + 0.7152f * f.sky.ambientSky[1] + 0.0722f * f.sky.ambientSky[2];
			float a = aurora * auroraGain * Math.max(l, 1e-5f) * 0.9f;
			f.sky.ambientSky[0] += a * 0.25f;
			f.sky.ambientSky[1] += a * 1.0f;
			f.sky.ambientSky[2] += a * 0.55f;
		}
	}

	/**
	 * After ShadeLook.pack (look = this frame's ShadeLook bytes) and ShadeFrame.pack (frame = this frame's ShadeFrame bytes):
	 * the module's fields and feature bits.
	 */
	public static void pack(ByteBuffer look, ByteBuffer frame, ShadeFrame f) {
		ByteBuffer L = look.duplicate().order(ByteOrder.LITTLE_ENDIAN);
		ByteBuffer F = frame.duplicate().order(ByteOrder.LITTLE_ENDIAN);
		int features = L.getInt(ShadeLook.TIER + 4);
		boolean on = on();
		if (on) features |= FEATURE_DIMS;
		if (DimsConfig.media()) features |= FEATURE_MEDIA; // (1.1) live
		if (on && DimsConfig.netherShimmer()) features |= FEATURE_SHIMMER; // (1.1) live
		L.putInt(ShadeLook.TIER + 4, features);
		L.putFloat(ShadeLook.END_FX + 12, stormInside); // (mcopt.shade.endStorm) endFx.w: 1 inside the End storm, 0 above it
		L.putFloat(ShadeLook.NIGHT + 8, aurora * auroraGain); // (1.1) x mcopt.shade.user.auroraBrightness (emission: linear in it)
		// M3.3: dimTint.w = kind + 4 x these bits (shade_dims.metal SHADE_DIMS_*), live per frame
		int dimBits = (!"false".equals(System.getProperty("mcopt.shade.dims.motes")) ? 1 : 0) | (ShadeAurora.active() ? 2 : 0)
			| (ShadeEndVoid.active() ? 8 : 0); // bit 8: SHADE_DIMS_END_VOID, the sky reads ShadeResources.endVoid
		// pack runs even when skydims is off or both dims and aurora skipped update. Match the effective frame
		// dimension (including DIM_VANILLA fallback) and the exact per-pixel lighting decision the GPU receives.
		boolean nether = f.dimension == ShadeFrame.DIM_NETHER;
		boolean perPixel = dimsLit && (!nether || !netherVanillaLight());
		entitiesLit = f.dimension == ShadeFrame.DIM_OVERWORLD || perPixel;
		if (dimsLit) {
			// M3.3: the vanilla-light Nether (mcopt.shade.dims.netherLight=vanilla) keeps vanilla's lightmapped colours (no
			// FLAG_DIMS_LIT: terrain, entities and particles take their M2.1 path) under our fog
			if (perPixel) {
				int bits = (int) F.getFloat(ShadeFrame.SUN_PATH + 8) | FLAG_DIMS_LIT;
				F.putFloat(ShadeFrame.SUN_PATH + 8, bits);
			}
			// dimTint: x fog extinction (1/block), y lava sea level, z border fog radius (blocks), w 1 = Nether, 2 = End, 3 = End
			// without a sky pass (the dragon fight, ShadePost supplies the HDR background)
			float border = f.fogRenderStart < f.fogRenderEnd && f.fogRenderEnd < 1e5f ? f.fogRenderEnd : 0f;
			// the Nether's view distance (Sodium culls there): the border fog closes the view just before it
			if (nether && netherCull > 0f) border = border > 0f ? Math.min(border, netherCull * 0.97f) : netherCull * 0.97f;
			boolean vanillaFog = f.fogType == ShadeFrame.FOG_AIR && f.fogColor[3] >= 0.5f;
			put4(L, ShadeLook.DIM_TINT, vanillaFog ? 0f : fogDensity, NETHER_LAVA_Y, border, (nether ? 1 : bossFog ? 3 : 2) + 4 * dimBits);
			put4(L, ShadeLook.FLASH, flashDir.x, flashDir.y, flashDir.z, nether ? 0f : flash);
			// ShadeLook already sets zero for fixed exposure. Keep the user's multiplier on the dimmer metering profile.
			float share = L.getFloat(ShadeLook.EXPOSURE_REF + 4);
			if (share > 0f) {
				float meter = (nether ? 0.3f : 0.15f) * Live.f("mcopt.shade.user.autoExposure", 1f, 0f, 2f);
				L.putFloat(ShadeLook.EXPOSURE_REF + 4, Math.min(share, meter));
			}
			L.putFloat(ShadeLook.GRADE1 + 12, 0f);
			float bloom = L.getFloat(ShadeLook.BLOOM);
			if (bloom > 0f) L.putFloat(ShadeLook.BLOOM, bloom + (nether ? 0.03f : 0.02f));
		} else {
			// flash is not written here: in the overworld it belongs to the weather module (lightning, written by ShadeLook.pack
			// before this call); its only consumers on this side (shadeLitDimsExtra, shadeEndSky) run with the dims lit
			put4(L, ShadeLook.DIM_TINT, 0f, 0f, 0f, 4 * dimBits);
		}
	}

	/**
	 * This frame's aurora strength as packed in NIGHT.z (0..1; (1.1) x the player's aurora brightness, so up to 3), for logs and
	 * ShadeLean (the sky's variant without the per-pixel aurora below 0.002, as the sky shader skips it there).
	 */
	public static float aurora() {
		return aurora * auroraGain;
	}

	// ---- helpers ---------------------------------------------------------------------------------------------------------
	private static float[] srgbLin(int hex) {
		float[] c = {((hex >> 16) & 255) / 255f, ((hex >> 8) & 255) / 255f, (hex & 255) / 255f};
		for (int i = 0; i < 3; i++) c[i] = c[i] <= 0.04045f ? c[i] / 12.92f : (float) Math.pow((c[i] + 0.055f) / 1.055f, 2.4f);
		return c;
	}

	/** Adds w x the colour's chromaticity (linear colour / its luminance). */
	private static void addChroma(float[] acc, int hex, float w) {
		float[] c = srgbLin(hex);
		float l = Math.max(luma(c), 1e-6f);
		for (int i = 0; i < 3; i++) acc[i] += c[i] / l * w;
	}

	/** An sRGB colour as the screen should show it at E_REF -> pre-exposure radiance (through the art layer's inverse). */
	private static void putSky(float[] out, int hex, float gain) {
		float r = ((hex >> 16) & 255) / 255f, g = ((hex >> 8) & 255) / 255f, b = (hex & 255) / 255f;
		float[] h = mcopt.metal.shade.ShadeFrameUpdater.look().ldrToHdr(r, g, b);
		for (int i = 0; i < 3; i++) out[i] = h[i] * gain / E_REF;
	}

	private static float luma(float[] c) {
		return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2];
	}

	private static void setLuma(float[] c, float y) {
		float l = luma(c);
		if (l <= 0f) return;
		for (int i = 0; i < 3; i++) c[i] *= y / l;
	}

	private static void scale(float[] c, float s) {
		for (int i = 0; i < 3; i++) c[i] *= s;
	}

	private static void copy3(float[] src, float[] dst) {
		System.arraycopy(src, 0, dst, 0, 3);
	}

	private static float smooth(float e0, float e1, float x) {
		float t = Math.min(Math.max((x - e0) / (e1 - e0), 0f), 1f);
		return t * t * (3f - 2f * t);
	}

	private static void put4(ByteBuffer b, int at, float x, float y, float z, float w) {
		b.putFloat(at, x).putFloat(at + 4, y).putFloat(at + 8, z).putFloat(at + 12, w);
	}
}
