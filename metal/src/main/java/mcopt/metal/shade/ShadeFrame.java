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
import org.joml.Matrix4f;
import org.joml.Matrix4fc;
import org.joml.Vector3f;

/**
 * The per-frame uniform block every shaded pipeline reads at buffer(16): this class holds the values and packs them in the
 * exact byte layout of struct ShadeFrame in resources/mcopt/shade/shade_common.metal (offsets below; change both together).
 * Filled once per frame at LevelRenderer.render HEAD (ShadeFrameUpdater, which reads the game's render state; this class
 * itself has no game types, so tools can pack frames too), written into the next slot of a ring of shared MTLBuffers
 * (ShadeBindings) that the GPU reads when the frame executes. The shadow pass adds its matrices with setShadow, which
 * also patches the slot already written for the current frame.
 */
public final class ShadeFrame {
	// Byte offsets of struct ShadeFrame (shade_common.metal).
	public static final int VIEW = 0, PROJ = 64, VIEW_PROJ = 128, INV_VIEW_PROJ = 192, PREV_VIEW_PROJ = 256, SHADOW_VIEW_PROJ = 320,
		CAMERA_BLOCK = 448, CAMERA_FRACT = 464, SUN_DIR_WORLD = 480, SUN_DIR_VIEW = 496, MOON_DIR_WORLD = 512, LIGHT_DIR_WORLD = 528,
		SUN_COLOR = 544, AMBIENT_SKY = 560, AMBIENT_GROUND = 576, AMBIENT_BLOCK = 592, FOG_COLOR = 608, FOG_RANGE = 624, FOG_SKY = 640,
		SKY_COLOR = 656, ZENITH_COLOR = 672, HORIZON = 688, CASCADE_SPLITS = 816, SHADOW_PARAMS = 832, SCREEN = 848, TIME = 864,
		WEATHER = 880, JITTER = 896, ATMOSPHERE = 912, AMBIENT_TOWARD = 928, AMBIENT_AWAY = 944, FLAGS = 960, FLAGS2 = 976, SUN_PATH = 992,
		WX_LINE = 1008;
	public static final int SIZE = 1024;

	/** mcopt.shade.dev: feature-off bits for pricing them in game (SHADE_DEV_* in shade_common.metal); 0 normally. */
	static final int DEV_BITS = Integer.getInteger("mcopt.shade.dev", 0);

	/**
	 * The dev bits this frame: mcopt.shade.dev is read again every frame (a bench can price a feature inside one session by
	 * setting the system property between phases, as mcbench's weather perf phases do); the startup value otherwise.
	 */
	static int devBits() {
		return Integer.getInteger("mcopt.shade.dev", DEV_BITS);
	}

	/** DIM_VANILLA: the overworld drawn the vanilla way (shading setup failed half way; see ShadeBindings.fallback). */
	public static final int DIM_OVERWORLD = 0, DIM_NETHER = 1, DIM_END = 2, DIM_VANILLA = 3;
	/** (night horizon) How much darker the far land's air turns on a clear night: 61 %, picked in game (2026-12-19). */
	static final float NIGHT_LAND = 5f * 0.85f / 7f;
	public static final int FOG_AIR = 0, FOG_WATER = 1, FOG_LAVA = 2, FOG_POWDER_SNOW = 3;

	// ---- values (camera-relative world space unless noted) ----
	public final Matrix4f view = new Matrix4f(), proj = new Matrix4f(), viewProj = new Matrix4f(), invViewProj = new Matrix4f(),
		prevViewProj = new Matrix4f();
	public final Matrix4f[] shadowViewProj = {new Matrix4f(), new Matrix4f()};
	public double cameraX, cameraY, cameraZ;
	public final Vector3f sunDir = new Vector3f(0, 1, 0), moonDir = new Vector3f(0, -1, 0);
	private final Vector3f scratchSunView = new Vector3f();
	public float moonPhase = 1f;
	/** (lunar orbit) The share of the sun's light an eclipse leaves (1 = none covered), and of the moonlight the Earth's shadow leaves. */
	public float sunVisible = 1f, moonLit = 1f;
	/**
	 * (red moon) What turns the moon red this frame: moonRed the lunar orbit's eclipse (the share of the disc in the Earth's umbra),
	 * moonRedExt the blood moon (#174; ShadeBloodMoon.turned). ShadeBloodMoon makes one tint of the two for the moonlight, the sky and
	 * the glow; the disc takes them apart (the eclipse's shadow is drawn on it per pixel, the blood moon is shadeBloodDisc).
	 */
	public float moonRed, moonRedExt;
	public final ShadeSky.Result sky = new ShadeSky.Result();
	public float sunIntensity, moonIntensity, mie = 1f;
	public final float[] blockLight = {3.8f, 1.62f, 0.38f}; // torches: rich warm amber (~2200 K), hot core, steep falloff (shadeBlockCurve)
	private final float[] torch = new float[3];

	/**
	 * (1.1) The torch light the shaders get: blockLight times user.torch (strength), and with user.torchKelvin set (1800..6500;
	 * 0 = as released) its colour that of a blackbody at that temperature with blockLight's luminance. Held lights, entities and
	 * the rain's glints follow it (their tints are relative to it).
	 */
	float[] torchLight() {
		float k = Live.f(ShadeLook.U + "torch", 1f, 0f, 3f), kelvin = Live.f(ShadeLook.U + "torchKelvin", 0f, 0f, 6500f);
		// (look pass) no style default: on our lv3 A/B (lhall floor at the torch, look=iteration) 2900/3500/4200 K gave S .43/.30/.17 at
		// 37-44 degrees, a beige light from an orange flame; the torch's own colour keeps it warm in both looks
		float[] base = this.blockLight;
		if (kelvin >= 1000f) {
			float[] bb = ShadeLook.blackbody(kelvin);
			float lb = ShadeSky.luma(base[0], base[1], base[2]), lc = Math.max(ShadeSky.luma(bb[0], bb[1], bb[2]), 1e-4f);
			for (int i = 0; i < 3; i++) this.torch[i] = bb[i] * lb / lc * k;
		} else {
			for (int i = 0; i < 3; i++) this.torch[i] = base[i] * k;
		}
		return this.torch;
	}
	public float minAmbient = 0.004f;
	/** Natural lighting's daylight weight, 0..2 (0 = Current, 1 = original Natural, 2 = stronger). */
	public float naturalLighting;
	/** sRGB fog colour and weight, vanilla fog distances (FogData). */
	public final float[] fogColor = new float[4];
	public float fogEnvStart, fogEnvEnd = 1e6f, fogRenderStart, fogRenderEnd = 1e6f, fogSkyEnd = 1e6f, fogCloudEnd = 1e6f, hazeDensity = 0.0008f, hazeStrength = 0.45f;
	public final float[] skyColor = {0.5f, 0.7f, 1f};
	public float rain, thunder, nightVision, starBrightness;
	/** (meteor showers) 1 on a night with a shower (ShadeMeteors.showerNight, from the night's number), else 0. Not packed: ShadeMeteors.frame reads it. */
	public float meteorShower;
	/** (meteor showers) The night's number (a night belongs to the day it starts in): it varies a shower's pattern. Not packed. */
	public long meteorNight;
	/** Rain (not snow) is falling on the camera: its biome gets rain and nothing is overhead. */
	public boolean rainOnCamera;
	/**
	 * (dark nights) The share of the direct light the clouds keep from the land, on average (ShadeClouds.groundShade: their
	 * shadows' strength x the covered share of the sky; 0 without them). A raw input like rain, for ShadeLook's ground meter
	 * (darkNightEv); not packed.
	 */
	public float cloudShade;
	/** Issue #18: chroma on the side opposite the low sun, 1 keeps the released sky. Stored in zenithColor.w. */
	public float sunsetAway = 1f;
	public float cascadeSplit0 = 32, cascadeSplit1 = 128, cascadeTexel0 = 1f / 32f, cascadeTexel1 = 1f / 8f;
	// Set on each block atlas upload. Keep the packer independent of Minecraft's texture classes.
	static int blockTexels = 16;
	public int shadowResolution = 2048;
	public float shadowDepthBias = 0.00015f, shadowNormalOffset = 1.5f;
	public boolean shadowsEnabled;
	public int cascades = 2;
	public int width = 1, height = 1;
	public float dayTime, gameTimeSeconds, exposure = 0f, partialTick;
	/** The water's animation clock in seconds (sunPath.w): real time with mcopt.shade.waterClock (smooth), else gameTimeSeconds. */
	public float waterTime;
	/** (FT2.8) The sky's slow clock in seconds (ShadeLook.clock2.x): the water's, wrapped every 65536 s instead of 4096. */
	public float skyTime;
	public float jitterX, jitterY, prevJitterX, prevJitterY;
	/** TAA render scale for texture gradients (cameraBlock.w; mip bias = log2 of it), 1 at native resolution. */
	public float mipScale = 1f;
	/** TAAU render scale this frame (live render size / output size), 1 without TAAU. CPU only (ShadeLook.renderScale). */
	public float renderScale = 1f;
	public int dimension = DIM_OVERWORLD, fogType = FOG_AIR, debug;
	public int frameIndex;
	public boolean underwater;
	public int eyeSkyLight = 15;
	/**
	 * Sky light at the first non-water block above the submerged eye, or the eye's light when unused.
	 * CPU only, shared by underwater fog and volumetric light in the Overworld.
	 */
	public int waterSkyLight = 15;
	/** (#107) Smoothed dry-biome fraction around the camera (0 = wet biome, 1 = deep desert/savanna/badlands). */
	public float biomeDry;

	/**
	 * (#107) Effective rain amount for sky/overcast/lighting/clouds: subtly relieved in dry biomes during world rain so
	 * deserts stay overcast/stormy without looking soaked (bit-for-bit equal to {@link #rain} when {@link #biomeDry} == 0).
	 */
	public float skyRain() {
		float d = Math.clamp(this.biomeDry, 0f, 1f);
		if (d <= 0f || this.rain <= 0f) return this.rain;
		float relief = Live.f("mcopt.shade.weather.drySkyRelief", 0.35f, 0f, 1f);
		return this.rain * (1f - relief * d * (1f - 0.35f * Math.clamp(this.thunder, 0f, 1f)));
	}

	/**
	 * (#107) Effective rain amount for fog/mist/distance haze: strongly relieved in dry biomes during world rain so desert
	 * air isn't drowned in heavy ground mist while no rain falls (bit-for-bit equal to {@link #rain} when {@link #biomeDry} == 0).
	 */
	public float fogRain() {
		float d = Math.clamp(this.biomeDry, 0f, 1f);
		if (d <= 0f || this.rain <= 0f) return this.rain;
		float relief = Live.f("mcopt.shade.weather.dryFogRelief", 0.78f, 0f, 1f);
		return this.rain * (1f - relief * d * (1f - 0.20f * Math.clamp(this.thunder, 0f, 1f)));
	}

	/** Shared rain contribution to distance haze, ground mist and volumetric air, after dry-biome relief. */
	public float rainFogAmount() {
		return fogRain() * Live.f(ShadeLook.U + "rainFog", 1f, 0f, 3f) * 0.60f;
	}

	/**
	 * Recomputes everything derived from the raw inputs above (sun and moon directions, phase, rain, thunder, eye sky light,
	 * night vision): the atmosphere's light, ambient and horizon colours, haze, and the eye-adapted exposure, which moves
	 * toward its target over ShadeSky.ADAPT_SECONDS (dtSeconds since the last frame; snap jumps straight to it).
	 */
	public void updateAtmosphere(float dtSeconds, boolean snap) {
		float skyRain = skyRain();
		ShadeSky.sunsetAway = this.sunsetAway = Live.f(ShadeLook.U + "sunsetAway", 1f, 0f, 1f);
		// (eclipse light) the menu's strengths (user.eclipseGlow, user.eclipseMetal): 1 = as designed, 0 = off
		ShadeSky.eclipseGlowAmount = Live.f(ShadeLook.U + "eclipseGlow", 1f, 0f, 3f);
		ShadeSky.eclipseMetalAmount = Live.f(ShadeLook.U + "eclipseMetal", 1f, 0f, 3f);
		ShadeSky.Sky s = new ShadeSky.Sky(this.sunDir.x, this.sunDir.y, this.sunDir.z, this.moonDir.x, this.moonDir.y, this.moonDir.z, this.moonPhase,
			skyRain, this.thunder, this.sunVisible, this.moonLit);
		ShadeSky.compute(s, this.sky);
		this.sunIntensity = s.sunIntensity();
		this.moonIntensity = s.moonIntensity();
		this.mie = s.mie();
		float rainFog = rainFogAmount();
		this.hazeDensity = 0.0008f * Live.f(ShadeLook.U + "distanceHaze", 1f, 0f, 4f) * (1f + 8f * rainFog); // rain closes the distance in
		this.hazeStrength = Math.min(0.5f + 0.4f * rainFog, 1f);
		// Eye adaptation: the light around the camera. Outdoors (sky light 15 at the eye) that's the sky's; deeper in, torches.
		this.naturalLighting = ShadeLighting.strength(this);
		float eye = this.eyeSkyLight / 15f;
		float eyeCurve = eye / (4f - 3f * eye);
		float scene = this.sky.sceneLuma * eyeCurve + 0.05f * (1f - eyeCurve) + this.minAmbient;
		if (this.naturalLighting > 0f) {
			// At the original Natural strength, cap the reference's interior lift at 1.5 EV; at the
			// stronger endpoint, 1 EV (ADAPTATION = 0.5). Blend without extrapolating past the floor.
			float extra = Math.max(this.naturalLighting - 1f, 0f);
			float floor = this.sky.sceneLuma * (0.125f * (1f + extra)) + this.minAmbient;
			scene += Math.min(this.naturalLighting, 1f) * (Math.max(scene, floor) - scene);
		}
		float target = ShadeSky.KEY / (float) Math.pow(Math.max(scene, 1e-4f), ShadeSky.ADAPTATION);
		target *= 1f + 1.5f * this.nightVision;
		// (1.2.9, issue #66) both only as far as the sky lights the eye: a cave is as bright in a storm or at sunset as at noon
		float underSky = Live.b("mcopt.shade.caveGrade", true) ? eyeCurve : 1f;
		target *= 1f - 0.3f * skyRain * underSky; // rain and storms read darker than a clear day, not adapted back up to it
		target *= 1f + (s.exposureBias() - 1f) * underSky;
		target = Math.min(Math.max(target, ShadeSky.EXPOSURE_MIN), ShadeSky.EXPOSURE_MAX * (1f + this.nightVision));
		if (snap || !(this.exposure > 0f)) {
			this.exposure = target;
		} else { // log space: Natural reveals dark rooms gradually, but settles sooner when stepping into daylight
			float tau = ShadeSky.ADAPT_SECONDS;
			if (this.naturalLighting > 0f) {
				float extra = Math.max(this.naturalLighting - 1f, 0f);
				float naturalTau = target > this.exposure ? 2.8f + 0.7f * extra : 0.45f - 0.1f * extra;
				tau += Math.min(this.naturalLighting, 1f) * (naturalTau - tau);
			}
			float k = 1f - (float) Math.exp(-Math.max(dtSeconds, 0f) / tau);
			this.exposure = (float) Math.exp(Math.log(this.exposure) + (Math.log(target) - Math.log(this.exposure)) * k);
		}
	}

	/** shade_common.metal's shadeOutput for one colour on the CPU (linear radiance, pre-exposure -> sRGB), without the rods shift. */
	public static void output(float[] radiance, float exposure, float[] out) {
		float r = Math.max(radiance[0], 0f) * exposure, g = Math.max(radiance[1], 0f) * exposure, b = Math.max(radiance[2], 0f) * exposure;
		float m = Math.max(Math.max(r, g), Math.max(b, 1e-6f));
		float tm = curve(m);
		float w = ShadeSky.smoothstep(0.6f, 1f, tm) * 0.6f;
		float[] c = {r, g, b};
		for (int k = 0; k < 3; k++) {
			float v = c[k] * tm / m;
			v = v + (curve(c[k]) - v) * w;
			v = Math.min(Math.max(v, 0f), 1f);
			out[k] = v <= 0.0031308f ? v * 12.92f : 1.055f * (float) Math.pow(v, 1 / 2.4) - 0.055f;
		}
	}

	private static float curve(float x) {
		float y = 1f - (float) Math.exp(-1.1f * Math.max(x, 0f));
		return y * y * 1.006f / (y + 0.006f);
	}

	public static int shadowPixelSetting() {
		int pixel = Live.i("mcopt.shade.shadowPixel", 0);
		return pixel == -1 || pixel == 8 || pixel == 16 || pixel == 32 ? pixel : 0;
	}

	private int shadowPixel() {
		int pixel = shadowPixelSetting();
		if (pixel == -1) {
			// Auto: the near cascade reports blocks per texel, and the atlas reports texels per block.
			int limit = Math.min(blockTexels, (int) (1f / this.cascadeTexel0));
			return Integer.highestOneBit(Math.clamp(limit, 8, 32));
		}
		return pixel;
	}

	/** Writes the struct at address (at least SIZE bytes, any alignment the buffer gives). */
	public void pack(ByteBuffer out) {
		ByteBuffer b = out.duplicate().order(ByteOrder.LITTLE_ENDIAN);
		this.view.get(VIEW, b);
		this.proj.get(PROJ, b);
		this.viewProj.get(VIEW_PROJ, b);
		this.invViewProj.get(INV_VIEW_PROJ, b);
		this.prevViewProj.get(PREV_VIEW_PROJ, b);
		this.shadowViewProj[0].get(SHADOW_VIEW_PROJ, b);
		this.shadowViewProj[1].get(SHADOW_VIEW_PROJ + 64, b);
		double bx = Math.floor(this.cameraX), by = Math.floor(this.cameraY), bz = Math.floor(this.cameraZ);
		put4(b, CAMERA_BLOCK, (float) bx, (float) by, (float) bz, this.mipScale);
		put4(b, CAMERA_FRACT, (float) (this.cameraX - bx), (float) (this.cameraY - by), (float) (this.cameraZ - bz), (float) (this.cameraY - 63));
		put4(b, SUN_DIR_WORLD, this.sunDir.x, this.sunDir.y, this.sunDir.z, this.sunDir.y);
		Vector3f sv = this.view.transformDirection(this.scratchSunView.set(this.sunDir));
		// (moon on wet ground) w: live, mcopt.shade.wetMoon: the moon's highlight on wet ground stops at this many times its
		// light and puddles mirror its disc (weather_surface.metal shadeWetShade); 0 = the highlight of before (the day's 60)
		put4(b, SUN_DIR_VIEW, sv.x, sv.y, sv.z, Live.f("mcopt.shade.wetMoon", 3f, 0f, 60f));
		put4(b, MOON_DIR_WORLD, this.moonDir.x, this.moonDir.y, this.moonDir.z, this.moonPhase);
		float[] l = this.sky.lightDir;
		put4(b, LIGHT_DIR_WORLD, l[0], l[1], l[2], this.sky.sunLight ? 1 : 0);
		float[] c = this.sky.light;
		// w (#170): the sky's extra sun aureole's scale (skyAureole). It was the light's luminance, which the shaders only ever
		// tested for w >= 0.
		put4(b, SUN_COLOR, c[0], c[1], c[2], skyAureole());
		// w: live, mcopt.shade.water.swellGlowSky (1): the sun's glow through the swell's crests is weighted by the water's sky light, as
		// the sun on the terrain is; 0 = as before, the glow wherever the shadow value says lit, which it does in every cave
		// (water.metal shadeWaterAbove, SHADE_WATER_SWELL)
		put3(b, AMBIENT_SKY, this.sky.ambientSky, Live.f("mcopt.shade.water.swellGlowSky", 1f, 0f, 1f));
		// w: live, mcopt.shade.water.lowSkyShadow (1): water with a little sky light (1 to 4) asks the shadow map before it draws the sun's
		// glint, as the water in the open does; 0 = as before, the sun taken to reach it (terrain_own.metal, shadowSkyMin)
		put3(b, AMBIENT_GROUND, this.sky.ambientGround, Live.f("mcopt.shade.water.lowSkyShadow", 1f, 0f, 1f));
		put3(b, AMBIENT_BLOCK, torchLight(), this.minAmbient);
		put4(b, FOG_COLOR, this.fogColor[0], this.fogColor[1], this.fogColor[2], this.fogColor[3]);
		put4(b, FOG_RANGE, this.fogEnvStart, this.fogEnvEnd, this.fogRenderStart, this.fogRenderEnd);
		put4(b, FOG_SKY, this.fogSkyEnd, this.fogCloudEnd, this.hazeDensity, this.hazeStrength);
		float skyRain = skyRain();
		put4(b, SKY_COLOR, this.skyColor[0], this.skyColor[1], this.skyColor[2], 1 - skyRain);
		put3(b, ZENITH_COLOR, this.sky.zenith, this.sunsetAway);
		// horizon[7].w (mcopt.shade.water.starRefl): the luma a mirrored sky pixel must pass to be looked at for a star, 1.3 times
		// the brightest of the nine colours packed here (shade_m2.metal shadeStarGate)
		float brightest = luma(this.sky.zenith);
		for (float[] h : this.sky.horizon) brightest = Math.max(brightest, luma(h));
		for (int i = 0; i < 8; i++) put3(b, HORIZON + 16 * i, this.sky.horizon[i], i == 7 ? 1.3f * brightest + 1e-6f : 0f);
		b.putFloat(HORIZON + 12, shadowPixel()); // horizon[0].w: shadow texels per block
		// (night horizon) horizon[1].w: how much darker than the sky behind it the far land's air is tonight (shade_m2.metal
		// shadeNightLand; 0 = as before), once a frame here: worked out per pixel in the fog it cost 0.36 ms over a lake
		if (ShadeLook.nightHorizon() && this.dimension == DIM_OVERWORLD)
			b.putFloat(HORIZON + 28, NIGHT_LAND * ShadeSky.smoothstep(0.10f, 0.22f, -this.sunDir.y) * (1f - skyRain));
		// (lunar orbit) horizon[2..5].w, a solar eclipse's: the totality glow's and the metallic light's strength (shade_common.metal
		// shadeEclipseSky), the corona's seed, and whether the soft shadows throw crescents this frame (shade_m2.metal shadeCrescent;
		// only while the moon covers part of the sun, so that every other frame leaves it at the first test)
		b.putFloat(HORIZON + 44, ShadeSky.eclipseGlowAmount).putFloat(HORIZON + 60, ShadeSky.eclipseMetalAmount);
		if (LunarOrbit.active()) {
			LunarOrbit.State lunar = LunarOrbit.current();
			b.putFloat(HORIZON + 76, lunar.coronaSeed);
			b.putFloat(HORIZON + 92, lunar.sunCover > 0 && Live.b(ShadeLook.U + "eclipseCrescents", true) ? 1f : 0f);
		}
		put4(b, CASCADE_SPLITS, this.cascadeSplit0, this.cascadeSplit1, this.cascadeTexel0, this.cascadeTexel1);
		put4(b, SHADOW_PARAMS, 1f / this.shadowResolution, this.shadowResolution, this.shadowDepthBias, this.shadowNormalOffset);
		put4(b, SCREEN, this.width, this.height, 1f / this.width, 1f / this.height);
		put4(b, TIME, this.dayTime, this.gameTimeSeconds, this.exposure, this.partialTick);
		put4(b, WEATHER, skyRain, this.thunder, this.nightVision, this.starBrightness);
		put4(b, JITTER, this.jitterX, this.jitterY, this.prevJitterX, this.prevJitterY);
		put4(b, ATMOSPHERE, this.sunIntensity, this.moonIntensity, this.mie, ShadeSky.SKY_BRIGHTNESS);
		put3(b, AMBIENT_TOWARD, this.sky.ambientToward, 0);
		put3(b, AMBIENT_AWAY, this.sky.ambientAway, 0);
		ShadeSelfLit.packFrame(b); // (the glow squid's look) the two w lanes above
		ShadeBloodMoon.packFrame(b); // (blood moon) two more bytes of ambientAway.w
		b.putInt(FLAGS, this.dimension).putInt(FLAGS + 4, this.fogType).putInt(FLAGS + 8, this.shadowsEnabled ? 1 : 0).putInt(FLAGS + 12, this.debug);
		b.putInt(FLAGS2, this.frameIndex).putInt(FLAGS2 + 4, this.underwater ? 1 : 0).putInt(FLAGS2 + 8, this.cascades).putInt(FLAGS2 + 12, this.eyeSkyLight);
		put4(b, SUN_PATH, (float) Math.sin(Math.toRadians(ShadeSky.SUN_TILT)), (float) Math.cos(Math.toRadians(ShadeSky.SUN_TILT)), devBits(), this.waterTime);
		// (2026-10-11) where snow and rain reach on the terrain (the camera biome's snow line; ShadeWeather.packLine)
		mcopt.metal.shade.weather.ShadeWeather.packLine(b, WX_LINE);
	}

	/** Only the shadow fields, for patching a slot already packed this frame. */
	void packShadow(ByteBuffer out) {
		ByteBuffer b = out.duplicate().order(ByteOrder.LITTLE_ENDIAN);
		b.putFloat(HORIZON + 12, shadowPixel());
		this.shadowViewProj[0].get(SHADOW_VIEW_PROJ, b);
		this.shadowViewProj[1].get(SHADOW_VIEW_PROJ + 64, b);
		put4(b, CASCADE_SPLITS, this.cascadeSplit0, this.cascadeSplit1, this.cascadeTexel0, this.cascadeTexel1);
		put4(b, SHADOW_PARAMS, 1f / this.shadowResolution, this.shadowResolution, this.shadowDepthBias, this.shadowNormalOffset);
		b.putInt(FLAGS + 8, this.shadowsEnabled ? 1 : 0);
		b.putInt(FLAGS2 + 8, this.cascades);
	}

	/**
	 * The shadow pass's matrices for this frame (camera-relative world to shadow clip, see shade_common.metal's convention),
	 * cascade far distances in blocks, map size, depth bias (clip z) and normal offset (texels). Persists for later frames
	 * until called again; enabled false turns shadow sampling off (visibility 1).
	 */
	public void setShadow(boolean enabled, int cascades, Matrix4fc cascade0, Matrix4fc cascade1, float split0, float split1, int resolution,
		float depthBias, float normalOffsetTexels) {
		this.shadowsEnabled = enabled;
		this.cascades = cascades;
		this.shadowViewProj[0].set(cascade0);
		this.shadowViewProj[1].set(cascade1);
		this.cascadeSplit0 = split0;
		this.cascadeSplit1 = split1;
		this.shadowResolution = resolution;
		this.shadowDepthBias = depthBias;
		this.shadowNormalOffset = normalOffsetTexels;
	}

	/** World blocks per shadow texel of each cascade (cascadeSplits.zw: the receiver's offsets scale with it). */
	public void setShadowTexels(float texel0, float texel1) {
		this.cascadeTexel0 = texel0;
		this.cascadeTexel1 = texel1;
	}

	/** (#170) Set by ShadePost once the lens effects' pipelines are built (off the render thread, the first time one is switched
	 * on): until then the sun glare doesn't draw. */
	static volatile boolean lensReady;

	/**
	 * (#170) The scale of the sky's extra sun aureole (shade_m2.metal shadeSkyRadiance2: a Mie lobe on top of the atmosphere's,
	 * near white out to ~20 degrees around a high sun). 1, the sky as it always was, unless the sun glare's Natural style can
	 * draw: then it goes down with the glare's strength to half at 100 % and stays there up to 200 %, and the glare's lobes carry
	 * that light instead (shade_post.metal shadeSunGlare), so they read over the open sky and not only over clouds (lab 535, M1
	 * Max: the rings 9-18 degrees off the sun within -5..+3 of 255 of the effect off). Not while the pipelines are still being
	 * built, nor for Diffraction, nor with only the reflections or the ring on; the shader keeps it whole where the glare can't
	 * draw (the camera in water, lava or powder snow). Reflections that read last frame's image near the sun (water, puddles,
	 * PBR) mirror the sky as the screen shows it; putting the missing half back in the water's (a prototype, masked where a cloud
	 * hid it) changed the reflection by under 1/255 with the sun 3 and 5 degrees up (lab 540): not worth a second sky term.
	 */
	static float skyAureole() {
		if (!lensReady) return 1f;
		float s = Live.f(ShadePost.SUN_GLARE, 0f, 0f, 2f);
		if (s <= 0f || "diffraction".equals(Live.s(ShadePost.SUN_GLARE_STYLE, "natural"))) return 1f;
		return 1f - 0.5f * Math.min(s, 1f);
	}

	private static void put4(ByteBuffer b, int at, float x, float y, float z, float w) {
		b.putFloat(at, x).putFloat(at + 4, y).putFloat(at + 8, z).putFloat(at + 12, w);
	}

	private static float luma(float[] c) {
		return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2];
	}

	private static void put3(ByteBuffer b, int at, float[] v, float w) {
		put4(b, at, v[0], v[1], v[2], w);
	}
}
