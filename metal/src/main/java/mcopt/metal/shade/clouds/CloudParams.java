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

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import mcopt.metal.shade.Live;
import mcopt.metal.shade.ShadeFrame;
import mcopt.metal.shade.ShadeLook;
import mcopt.metal.shade.ShadeSky;
import org.joml.Matrix4f;

/**
 * The per-frame state of the clouds and its two packed forms: CloudParams (clouds.metal, buffer 0 of the cloud passes) and
 * the ShadeLook fields every other shader reads (cloudShadowVP, clouds0/1, the SHADE_FEATURE_CLOUDS bit). Pure maths on
 * ShadeFrame and CloudWeather, no game types: the offline preview packs it too.
 */
public final class CloudParams {
	public static final int SIZE = 640;
	/** Art knobs: multiple-scattering octave weight and extinction factors, sky-light extinction (diffuse) factor. */
	static final float OCTAVE_WEIGHT = CloudConfig.floatProperty("mcopt.shade.clouds.octaveWeight", 0.68f),
		OCTAVE_EXTINCTION = CloudConfig.floatProperty("mcopt.shade.clouds.octaveExtinction", 0.48f),
		SKY_EXTINCTION = CloudConfig.floatProperty("mcopt.shade.clouds.skyExtinction", 0.2f),
		SUNSET_FILL = CloudConfig.floatProperty("mcopt.shade.clouds.sunsetFill", 0.4f),
		AP_SUNSET = CloudConfig.floatProperty("mcopt.shade.clouds.apSunset", 1.5f),
		LIGHT_STEP = CloudConfig.floatProperty("mcopt.shade.clouds.lightStep", 4f),
		OD_STEP = CloudConfig.floatProperty("mcopt.shade.clouds.odStep", 2.5f),
		OD_MIN = CloudConfig.floatProperty("mcopt.shade.clouds.odMin", 0.5f);
	/** World periods the noise textures tile with (blocks): the weather map's 4096 tile, the 3D noise's 120 and 30 tiles. */
	static final double WEATHER_PERIOD = 16384.0, NOISE_PERIOD = 120.0 * 64.0;
	static final float CURVATURE_RADIUS = 40000f;
	static final float SEA = 63f;
	/** The cirrus streaks' fixed axis (radians from +x). */
	static final float CIRRUS_AXIS = 0.52f;

	// ---- inputs (set by the caller each frame) ----
	public int histW = 1, histH = 1, marchW = 1, marchH = 1, frame;
	/** Checkerboard N (1-4): one history pixel of each N x N block is marched per frame. */
	public int checker = 3;
	public boolean reset = true, domeValid;
	/** Dome updates so far (the dome march's jitter steps by the golden ratio per update). */
	public int domeUpdates;
	/** The cloud shadow map is rendered this frame (else consumers keep reading the one rendered on an earlier frame). */
	public boolean shadowUpdate = true;
	public float base = 200f, top = 350f;
	/** Accumulated wind displacement (blocks) of the cumulus (2D field), of the 3D noise, and of the cirrus. */
	public double windX, windZ, wind3X, wind3Z, cirrusX, cirrusZ;
	/**
	 * (1.1) The blocky style with the game's cloud texture this frame (ShadeClouds): origin in its space (vanilla's drift along x
	 * and the 3.96-block z offset, wrapped to the texture's size in blocks), its drift as the history's motion, no cirrus.
	 */
	public boolean vanillaCells;
	public double vanillaX, vanillaPeriodX = 3072.0, vanillaPeriodZ = 3072.0;
	public float vanillaStepX;
	/** How far the cumulus moved since last frame (blocks). */
	public float windStepX, windStepZ;
	/** (2026-11) This frame's cumulus cell scale and billow scale (CloudConfig.cellScale / billowScale; 1 = M3). */
	public float cellScale = 1f, billowScale = 1f;
	/** Overall opacity (fades the clouds and their shadows; 1.1: the player's mcopt.shade.user.cloudOpacity, ShadeClouds). */
	public float opacity = 1f;
	/** This frame's dev bits (CloudConfig.devBits): the passes read them in lightDir.w, the consumers in ShadeLook.clouds1.z. */
	public int dev;
	/** This frame's M3.3 mode bits (CloudConfig.modeBits; 0 = M3.2): the passes read them in shadowDir.w. */
	public int mode;

	// ---- derived, for the log / tools ----
	public final float[] light = new float[3];
	public final float[] lightDir = new float[3];
	public float shadowStrength;
	public boolean sunLit;
	/**
	 * (storm sky) This frame's storm looks, for the pipelines built with them (clouds.metal CLOUD_FC_SKY_LOOKS, mc_clouds_render's
	 * flag bits 8-9): bit 0 the rain deck's contrast or its lighter far underside, bit 1 the thunder's light and dark areas. 0
	 * with the keys at their default, or in a sky without rain.
	 */
	int looks;

	private final Matrix4f m = new Matrix4f(), inv = new Matrix4f();
	private final float[] t = new float[3], tint = new float[3];
	/** (1.2.9 look pass) This frame's share of the sun's light the layer keeps below the horizon (Look2 clouds; 1 = 1.2.8). */
	private float sunFade = 1f;
	/** (2.0.1 opt) Last frame's proj.m11 to gate MODE_ZOOM in cloud_resolve_st without breaking lean PSO matching. */
	private float prevProjM11 = Float.NaN;

	/** Packs CloudParams (SIZE bytes) at out's position 0. */
	public void pack(ByteBuffer out, ShadeFrame f, CloudWeather w) {
		ByteBuffer b = out.duplicate().order(ByteOrder.LITTLE_ENDIAN);
		// (2026-11) this frame's cell and billow scales (the blocky style keeps the weather map's own: its cells are 12 blocks)
		this.cellScale = ShadeClouds.blocky() ? 1f : CloudConfig.cellScale();
		this.billowScale = ShadeClouds.blocky() ? 1f : CloudConfig.billowScale();
		// matrices without the TAA jitter: the clouds' raster stays put, the sky pass samples them by direction
		m.translation(-f.jitterX, -f.jitterY, 0f).mul(f.viewProj).invert(inv);
		inv.get(0, b);
		m.translation(-f.prevJitterX, -f.prevJitterY, 0f).mul(f.prevViewProj).get(64, b);
		put4(b, 128, this.histW, this.histH, this.marchW, this.marchH);
		int n = Math.max(1, Math.min(4, this.checker));
		int slot = Math.floorMod(this.frame, n * n);
		// slot orders that spread consecutive frames apart: 2x2 (0,0) (1,1) (1,0) (0,1); 3x3 by a Bayer-like order; 4x4 Bayer
		int[] order = n == 4 ? ORDER4 : n == 3 ? ORDER3 : n == 2 ? ORDER2 : ORDER1;
		int cell = order[slot];
		float curM11 = Math.abs(f.proj.m11());
		boolean zooming = !Float.isNaN(this.prevProjM11) && curM11 > this.prevProjM11 * 1.001f;
		this.prevProjM11 = curM11;
		float maxAge = CloudConfig.maxAge(n);
		// negative frame.w signals stable FOV so cloud_resolve_st skips per-pixel MODE_ZOOM matrix multiply while keeping lean PSO matched
		put4(b, 144, cell % n, cell / n, this.reset ? 1f : 0f, zooming ? maxAge : -maxAge);
		float camY = (float) f.cameraY;
		put4(b, 160, this.base, this.top, camY, 1f / (2f * CURVATURE_RADIUS));
		float storm = w.storm;
		// (storm bases) the storm deck's relief (clouds.metal wind.w: darker bases under thick columns, lumps): with the storm
		float relief = storm * CloudConfig.stormRelief();
		// (overcast) 0 up to coverage 1, so no day without rain changes; 1 from 1.35, a deck closed for good. With the game's cloud
		// texture the cells come from clouds.png and never close, so that style keeps today's rain light (closed stays 0)
		float closed = this.vanillaCells ? 0f : smoothstep(1f, 1.35f, w.coverage);
		float sigma = 0.15f * CloudConfig.density() * CloudConfig.sigmaScale() * w.cumulusDensity * (1f + 0.6f * storm); // (1.1: density live; 2026-11: x sigmaScale; 2026-12: x the day's)
		put4(b, 176, w.coverage, w.type, sigma, 0.78f);
		if (this.vanillaCells) {
			put4(b, 192, (float) wrap(f.cameraX + this.vanillaX, this.vanillaPeriodX), (float) wrap(f.cameraZ + 3.96, this.vanillaPeriodZ),
				(float) wrap(f.cameraX + this.wind3X, NOISE_PERIOD), (float) wrap(f.cameraZ + this.wind3Z, NOISE_PERIOD));
			put4(b, 208, this.vanillaStepX, 0f, 0f, relief); // (no cirrus: the mask is bound in place of the weather map it reads)
		} else {
			// (2026-11: the weather map and the 3D noise read at cellScale / billowScale times their frequency, so they wrap that much
			// sooner: still a whole number of tiles, no seam)
			double wp = WEATHER_PERIOD / this.cellScale, np = NOISE_PERIOD / this.billowScale;
			put4(b, 192, (float) wrap(f.cameraX + this.windX, wp), (float) wrap(f.cameraZ + this.windZ, wp),
				(float) wrap(f.cameraX + this.wind3X, np), (float) wrap(f.cameraZ + this.wind3Z, np));
			// (1.1: the cirrus on/off live, its coverage x the player's mcopt.shade.user.cirrusAmount)
			put4(b, 208, this.windStepX, this.windStepZ, CloudConfig.cirrus() ? w.cirrus * CloudConfig.userCirrus() : 0f, relief);
		}

		// the light the layer gets: the sun until it is well below the horizon (the clouds' altitude sees it longer than the
		// ground), then the moon
		float sunY = f.sunDir.y;
		float skyRain = f.skyRain();
		float mid = this.base + 0.4f * (this.top - this.base);
		this.sunLit = sunY > -0.1f;
		if (this.sunLit) {
			// below the horizon the colour stays that of the setting sun (the column through the planet's shadow turns pure
			// red): the light fades out instead
			ShadeSky.transmittanceAbove(Math.max(mid - SEA, 0f) * CloudConfig.altitudeScale() / 1000f, Math.max(sunY, 0.01f), f.mie, t); // (1.1: live)
			float k = ShadeSky.SUN_INTENSITY * smoothstep(-0.1f, 0.0f, sunY) * (1f - 0.55f * skyRain) * (1f - 0.5f * f.thunder);
			// (1.2.9 look pass, Look2 clouds) the sun leaves the layer sooner below the horizon (no saturated orange deck in the blue
			// hour), and its light gets the low sun's pink-gold tint the ground's light gets (ShadeLook, Look2.sunTint)
			float kc = mcopt.metal.shade.Look2.k("clouds");
			this.sunFade = 1f;
			if (kc > 0f) {
				float end = mcopt.metal.shade.Look2.v("cloudSunEnd", -0.035f, -0.1f, 0.05f);
				this.sunFade = 1f + (smoothstep(end, end + mcopt.metal.shade.Look2.v("cloudSunRamp", 0.06f, 0.01f, 0.2f), sunY) - 1f) * Math.min(kc, 1f);
				k *= this.sunFade;
			}
			float kt = mcopt.metal.shade.Look2.k("sunTint");
			if (kt > 0f) mcopt.metal.shade.Look2.sunTint(sunY, kt * (1f - skyRain) * mcopt.metal.shade.Look2.v("cloudTint", 0.2f, 0f, 1.5f), this.tint);
			for (int i = 0; i < 3; i++) this.light[i] = t[i] * k * (kt > 0f ? this.tint[i] : 1f);
			// (Look2 clouds) the low sun's light on the layer deeper gold (Photon's sunset cumulus: lit side a* +6..10, b* +22..32 against
			// our +3..5, +9): chroma power up to cloudGold at a sun 0..14 degrees high
			if (kc > 0f) {
				float bell = smoothstep(-0.06f, 0.0f, sunY) * (1f - smoothstep(0.08f, 0.25f, sunY));
				mcopt.metal.shade.Look2.chroma(this.light, 1f + (mcopt.metal.shade.Look2.v("cloudGold", 1.9f, 1f, 3f) - 1f) * bell * Math.min(kc, 1f) * (1f - skyRain));
			}
			this.lightDir[0] = f.sunDir.x;
			this.lightDir[1] = f.sunDir.y;
			this.lightDir[2] = f.sunDir.z;
		} else {
			// the moon: what reaches the ground (ShadeFrame's light is the moon by now), as irradiance
			for (int i = 0; i < 3; i++) this.light[i] = f.sky.light[i] * (float) Math.PI * 2f;
			this.lightDir[0] = f.moonDir.x;
			this.lightDir[1] = f.moonDir.y;
			this.lightDir[2] = f.moonDir.z;
		}
		// (1.1) the player's cloud brightness (mcopt.shade.user.cloudBrightness, live; 1 = as released): the light the layer gets
		// here and its ambient from above and below (ambTop / ambBottom), so the whole layer, cirrus and dome included, scales
		float bright = CloudConfig.userBrightness();
		put4(b, 224, this.light[0] * bright, this.light[1] * bright, this.light[2] * bright, this.sunLit ? 1f : 0f);
		put4(b, 240, this.lightDir[0], this.lightDir[1], this.lightDir[2], this.dev);
		float[] as = f.sky.ambientSky, ag = f.sky.ambientGround;
		float albedo = 0.96f - 0.3f * storm;
		// a low sun: less of the sky's grey-blue fill, so the sunlit sides stay saturated gold against darker bases
		// (1.1: mcopt.shade.clouds.sunsetFill read every frame, SUNSET_FILL its default)
		float sunsetFill = Live.f("mcopt.shade.clouds.sunsetFill", SUNSET_FILL);
		float fill = this.sunLit ? sunsetFill + (1f - sunsetFill) * smoothstep(0.04f, 0.35f, sunY) : 1f;
		// (1.2.9 look pass, Look2 clouds) darker undersides by day: less of the sky's and the ground's fill (the lit sides are the direct
		// light's); as the sun leaves the layer (sunFade) the sky's full fill comes back: the blue hour's clouds lit by the sky, not black
		float kcl = Math.min(mcopt.metal.shade.Look2.k("clouds"), 1f);
		float amb = 1f + (mcopt.metal.shade.Look2.v("cloudAmb", 0.75f, 0.2f, 1.5f) - 1f) * kcl * (this.sunLit ? smoothstep(0.02f, 0.2f, sunY) : 0f);
		if (this.sunLit) fill += (1f - fill) * (1f - this.sunFade);
		// and in the blue hour the sky that lights them is the graded one (Look2 sky gain: blue-violet), stronger: lavender-blue clouds
		// against the violet sky, as Photon's at sun -3 degrees, not grey silhouettes
		float[] sg = mcopt.metal.shade.Look2.SKY_GAIN;
		float bh = mcopt.metal.shade.Look2.blueHour;
		float bhk = 1f + (mcopt.metal.shade.Look2.v("cloudBlueAmb", 2.4f, 0.5f, 6f) - 1f) * bh * kcl;
		float sg0 = 1f + (sg[0] - 1f) * bh, sg1 = 1f + (sg[1] - 1f) * bh, sg2 = 1f + (sg[2] - 1f) * bh;
		put4(b, 256, as[0] * fill * bright * amb * sg0 * bhk, as[1] * fill * bright * amb * sg1 * bhk, as[2] * fill * bright * amb * sg2 * bhk, albedo);
		put4(b, 272, ag[0] * bright, ag[1] * bright, ag[2] * bright, 0.9f * amb);
		// aerial perspective toward the sky behind: lighter while the sun is low (the clouds keep their sunset colour)
		float lowSun = this.sunLit ? 1f - smoothstep(0.03f, 0.3f, sunY) : 0f;
		// (FT2.10: mcopt.shade.clouds.apSunset read every frame, for look development in one session)
		// (overcast) rain shortens it, except under a closed deck: there is no clear sky behind to blend toward, and that blend
		// turned the deck bluish and lit a patch near the sun
		float ap = 9000f * (1f - 0.65f * skyRain * (1f - closed)) * (1f + CloudConfig.floatProperty("mcopt.shade.clouds.apSunset", AP_SUNSET) * lowSun);
		put4(b, 288, CloudConfig.steps(), CloudConfig.lightSteps(), 12000f, ap); // (1.1: the steps live, uniforms of the march)
		// cirrus: wraps in its own rotated frame (streak axis fixed in the world), so the period stays exact
		double ca = Math.cos(CIRRUS_AXIS), sa = Math.sin(CIRRUS_AXIS);
		double cx = f.cameraX + this.cirrusX, cz = f.cameraZ + this.cirrusZ;
		// (1.1: cirrusAbove live, kept for packLook's cirrus altitude of the same frame)
		this.cirrusAbove = CloudConfig.cirrusAbove();
		put4(b, 304, this.base + this.cirrusAbove, 0.45f, (float) wrap(cx * ca + cz * sa, WEATHER_PERIOD), (float) wrap(-cx * sa + cz * ca, WEATHER_PERIOD));
		// cloud shadow map: on the plane yRef, centred on where the light through the camera crosses it, snapped to texels
		// The map is not rendered every frame: its frame (world origin, plane, light direction) is kept from the frame that
		// rendered it, and the consumers' projection is built from that against this frame's camera (a moving camera would
		// otherwise shift the shadows by a texel where the snapped origin steps, until the next update).
		float extent = CloudConfig.SHADOW_EXTENT;
		if (this.shadowUpdate || this.reset || !this.shadowValid) {
			float[] sl = f.sky.lightDir;
			float ly = Math.max(sl[1], 0.05f);
			float yRef = this.base + 0.35f * (this.top - this.base);
			double texel = extent / 256.0;
			double ccx = f.cameraX + sl[0] / ly * (yRef - camY), ccz = f.cameraZ + sl[2] / ly * (yRef - camY);
			this.shadowOriginX = Math.floor(ccx / texel) * texel;
			this.shadowOriginZ = Math.floor(ccz / texel) * texel;
			this.shadowRefY = yRef;
			this.shadowDir[0] = sl[0];
			this.shadowDir[1] = ly;
			this.shadowDir[2] = sl[2];
			this.shadowValid = true;
		}
		float[] sl = this.shadowDir;
		float ly = sl[1];
		float yRef = this.shadowRefY;
		float relX = (float) (this.shadowOriginX - f.cameraX), relZ = (float) (this.shadowOriginZ - f.cameraZ);
		put4(b, 320, extent, yRef, relX, relZ);
		// (overcast) the silver lining fades out as the deck closes: its HG 0.97 peak drew the sun's disc through the opaque deck
		put4(b, 336, 0.8f, 0.12f * (1f - closed), 0.8f, this.opacity);
		// y (FT2.10): the far clouds' bases spread (mcopt.shade.clouds.baseSpread, live: share of the layer's thickness by which a
		// base rises with the weather map's fine fBm, from ~400 blocks out, full from ~1500; 0 = every base on the layer's floor,
		// FT2.9; 0.25: no more stacked plates toward the sunset horizon, ft210-t13/t14)
		// z: each update's share of the dome (CloudConfig.domeBlend). After a reset the first updates take 1/2, 1/3, ... instead:
		// the plain mean of the marches so far, so the fresh dome's noise settles in a few updates, not at the blend's own pace
		put4(b, 352, this.domeUpdates & 0xffff, Math.min(Math.max(CloudConfig.floatProperty("mcopt.shade.clouds.baseSpread", 0.25f), 0f), 0.6f),
			Math.max(CloudConfig.domeBlend(), 1f / (this.domeUpdates + 1f)), CloudConfig.domeSteps()); // (1.1: dome steps live)
		put4(b, 368, this.frame & 0xffff, LIGHT_STEP, SEA - 6f, CloudConfig.detail()); // (1.1: detail live)
		// the angle one march sample covers: the vertical field of view over the history's rows, times the checkerboard (M3.3: at
		// most 3, so a 4x4 checkerboard reads the noise from the same mip levels as 3x3: the same far billows)
		float fovY = (float) (2.0 * Math.atan(1.0 / Math.max(Math.abs(f.proj.m11()), 1e-3f)));
		put4(b, 384, (float) Math.cos(CIRRUS_AXIS), (float) Math.sin(CIRRUS_AXIS), n, fovY / Math.max(this.histH, 1) * Math.min(n, 3));
		put4(b, 400, sl[0], ly, sl[2], this.mode);
		// art: a low sun gets fewer, dimmer scattering octaves (more contrast: gold sunlit sides, darker bodies)
		float low = this.sunLit ? 1f - smoothstep(0.03f, 0.3f, sunY) : 0f;
		// (overcast) in thunder the ambient light, from above and from below, dies out 2.5x faster in the deck, so the thick parts darken more than the thin
		put4(b, 416, (OCTAVE_WEIGHT - 0.15f * low) * (1f + (mcopt.metal.shade.Look2.v("cloudOctave", 0.9f, 0.3f, 1.5f) - 1f) * kcl * (this.sunLit ? smoothstep(0.0f, 0.1f, sunY) : 0f)), OCTAVE_EXTINCTION, SKY_EXTINCTION * (1f + 1.5f * f.thunder), ShadeClouds.blocky() ? (this.vanillaCells ? 2f : 1f) : 0f);
		// wind shear: the tops lean downwind by ~40 blocks over the layer (more on windy days)
		float shear = ShadeClouds.blocky() ? 0f : 25f + 3f * w.windSpeed;
		put4(b, 432, w.windX * shear, w.windZ * shear, OD_STEP, OD_MIN);
		// (2026-11) toward Photon's look: the cells' and billows' scales, the edges; the altocumulus layer (none with the blocky style)
		put4(b, 448, this.cellScale, this.billowScale, ShadeClouds.blocky() ? 1f : CloudConfig.edge(), CloudConfig.photonLight());
		float altoDay = CloudConfig.altoDay();
		float alto = ShadeClouds.blocky() || this.vanillaCells ? 0f : (altoDay >= 0f ? altoDay : w.alto) * CloudConfig.alto();
		put4(b, 464, alto, this.top + CloudConfig.altoAbove(), CloudConfig.altoThickness(), CloudConfig.altoSigma() * CloudConfig.density() * w.altoDensity);
		// (2026-11) from farStart to farEnd blocks the cumulus go back to M3's edges and extinction (the long grazing steps toward the
		// horizon sliced crisp, dense small cells into stripes)
		float farStart = Live.f("mcopt.shade.clouds.farStart", 1200f, 100f, 20000f);
		put4(b, 480, farStart, Math.max(farStart + 100f, Live.f("mcopt.shade.clouds.farEnd", 4000f, 200f, 30000f)), 1f / CloudConfig.sigmaScale(),
			CloudConfig.dtMax());
		// (round 2) the altocumulus' look (its puffs' frequency a whole number of quarters: whole tiles per period, no seam) and the deck's
		// aerial perspective at the horizon
		put4(b, 496, Math.round(CloudConfig.altoCells() * 4f) / 4f, CloudConfig.altoSoft(), CloudConfig.altoRows(), CloudConfig.altoCover());
		// (round 4) z, w: the far light samples' weather mip and density factor (the blocky style's cell mask has no mips: off)
		put4(b, 512, CloudConfig.horizonAp(), Live.f("mcopt.shade.clouds.horizonTop", 0.08f, 0.01f, 0.5f), ShadeClouds.blocky() ? 0f : CloudConfig.farLightMip(),
			CloudConfig.farLightGain());
		// (1.2.9 look pass, Look2 clouds) the fine detail: frequency, curl-like warp (blocks, radians per block), mip offset; 1.2.8: (1, 0, 0, 1)
		float kd = ShadeClouds.blocky() ? 0f : Math.min(mcopt.metal.shade.Look2.k("clouds"), 1f);
		put4(b, 528, 1f + (mcopt.metal.shade.Look2.v("cloudDetailFreq", 1.4f, 0.5f, 3f) - 1f) * kd, mcopt.metal.shade.Look2.v("cloudCurl", 9f, 0f, 40f) * kd,
			6.2831853f / mcopt.metal.shade.Look2.v("cloudCurlSize", 55f, 10f, 400f), 1f + (mcopt.metal.shade.Look2.v("cloudDetailMip", 0.5f, 0f, 2f) - 1f) * kd);
		// (storm sky) the rain deck's looks, each on its own key and 0 by default: light only, the deck's shape stays. The
		// blocky styles keep their own light. wetLook fades them in with the gathering sky and out after the rain
		float wet = ShadeClouds.blocky() || this.vanillaCells ? 0f : w.wetLook * smoothstep(0.02f, 0.14f, w.wetLook);
		float deck = CloudConfig.stormDeck() * wet, horizon = CloudConfig.stormHorizon() * wet * closed;
		float cells = ShadeClouds.blocky() || this.vanillaCells ? 0f : CloudConfig.stormCells() * smoothstep(0f, 1f, f.thunder);
		this.looks = (deck > 0f || horizon > 0f ? 1 : 0) | (cells > 0f ? 2 : 0);
		put4(b, 544, deck, horizon, f.thunder, cells);
		// (2026-12) the high sheet's shade on the cumulus: strength (0 = none; only with a sheet), the weather map's mip it is read at, the
		// radius (blocks) of the ring of taps around the point
		boolean shade = CloudConfig.realistic() && CloudConfig.highSheet() && !ShadeClouds.blocky() && !this.vanillaCells;
		put4(b, 560, shade ? CloudConfig.sheetShadow() : 0f, CloudConfig.SHEET_SHADE_BLUR, CloudConfig.SHEET_SHADE_RADIUS, 0f);
		// the curled cirrus' look (curl, filaments, size, softness)
		put4(b, 576, CloudConfig.cirrusCurl(), CloudConfig.cirrusFilaments(), CloudConfig.cirrusSize(), CloudConfig.cirrusSoft());
		// the high sheet (coverage, altitude, extinction, size; shape exponent, holes) and the curled cirrus' coverage and
		// extinction (astr2.zw; 0 = none). No sheet with the blocky or vanilla styles.
		boolean sheet = CloudConfig.realistic() && CloudConfig.highSheet() && !ShadeClouds.blocky() && !this.vanillaCells;
		float intortus = CloudConfig.realistic() && !ShadeClouds.blocky() && !this.vanillaCells && CloudConfig.cirrusIntortus()
			? w.cirrusCoverage * CloudConfig.userCirrus() : 0f;
		put4(b, 592, sheet ? w.astrCoverage * CloudConfig.altoLayer() : 0f, this.base + CloudConfig.altoLayerAbove(),
			CloudConfig.ALTO_LAYER_SIGMA * w.astrDensity * CloudConfig.altoLayerDensity(), CloudConfig.altoLayerSize());
		put4(b, 608, CloudConfig.altoLayerSoft(), CloudConfig.altoLayerHoles(), intortus,
			CloudConfig.CIRRUS_SIGMA * w.cirrusDensity * CloudConfig.cirrusDensity());
		// HG lighting and small-cumulus puff controls
		put4(b, 624, CloudConfig.hgAnisotropy(), CloudConfig.sunSpread(), CloudConfig.smallPuff(), 0f);
		// (1.1: shadows on/off and their strength live; off = 0, the consumers read 1, ShadeClouds skips the map's pass)
		this.shadowStrength = CloudConfig.shadows() ? CloudConfig.shadowStrength() * smoothstep(0.04f, 0.18f, f.sky.lightDir[1]) * this.opacity : 0f;

		// ---- ShadeLook ----
		this.shadowExtent = extent;
		this.shadowRelX = relX;
		this.shadowRelZ = relZ;
		this.shadowLx = sl[0] / ly;
		this.shadowLz = sl[2] / ly;
		this.cameraY = camY;
	}

	private float shadowExtent = 1f, shadowRefY, shadowRelX, shadowRelZ, shadowLx, shadowLz, cameraY;
	/** (1.1) This frame's cirrus height over the base (CloudConfig.cirrusAbove, live), for packLook. */
	private float cirrusAbove = CloudConfig.CIRRUS_ABOVE;
	private double shadowOriginX, shadowOriginZ;
	private final float[] shadowDir = new float[3];
	private boolean shadowValid;

	/**
	 * The ShadeLook fields of the clouds (call after ShadeLook.pack, with pack above done for this frame): look = this frame's
	 * ShadeLook bytes. active: the clouds draw this frame.
	 */
	public void packLook(ByteBuffer look, boolean active) {
		ByteBuffer b = look.duplicate().order(ByteOrder.LITTLE_ENDIAN);
		int bits = b.getInt(ShadeLook.TIER + 4);
		b.putInt(ShadeLook.TIER + 4, active ? bits | FEATURE_CLOUDS : bits & ~FEATURE_CLOUDS);
		if (!active) {
			put4(b, ShadeLook.CLOUDS0, 0f, 0f, 0f, 0f);
			put4(b, ShadeLook.CLOUDS1, 0f, 0f, CloudConfig.aerialSun() ? CloudConfig.DEV_AP_SUN : 0f, 0f); // (FT2.12: the fog's bit also without clouds)
			return;
		}
		// camera-relative p -> uv: the point's projection along the light onto the plane yRef, in the map's frame
		float e = this.shadowExtent;
		float u0 = (this.shadowLx * (this.shadowRefY - this.cameraY) - this.shadowRelX) / e + 0.5f;
		float v0 = (this.shadowLz * (this.shadowRefY - this.cameraY) - this.shadowRelZ) / e + 0.5f;
		int o = ShadeLook.CLOUD_SHADOW_VP;
		float invE = 1f / e;
		put4(b, o, invE, 0f, 0f, 0f);
		put4(b, o + 16, -this.shadowLx * invE, -this.shadowLz * invE, 0f, 0f);
		put4(b, o + 32, 0f, invE, 0f, 0f);
		put4(b, o + 48, u0, v0, 0f, 1f);
		boolean shadowUse = (this.dev & CloudConfig.DEV_NO_SHADOW_USE) == 0;
		put4(b, ShadeLook.CLOUDS0, this.base - this.cameraY, this.top - this.cameraY, shadowUse ? this.shadowStrength : 0f, 1f);
		// w (M3.4): 1 = the screen consumers read the history with a cubic B-spline (CloudConfig.smooth)
		put4(b, ShadeLook.CLOUDS1, this.domeValid ? 1f : 0f, this.base + this.cirrusAbove - this.cameraY,
			this.dev | (CloudConfig.lateFog() ? 0 : CloudConfig.DEV_EARLY_FOG) | (CloudConfig.aerialSun() ? CloudConfig.DEV_AP_SUN : 0), CloudConfig.smooth() ? 1f : 0f);
	}

	private static final int[] ORDER1 = {0}, ORDER2 = {0, 3, 1, 2}, ORDER3 = {0, 7, 5, 2, 6, 4, 8, 3, 1};
	/** 4x4 (M3.3): the cells (y * 4 + x) by their value in the 4x4 Bayer matrix. */
	private static final int[] ORDER4 = {0, 10, 2, 8, 5, 15, 7, 13, 1, 11, 3, 9, 4, 14, 6, 12};

	/** SHADE_FEATURE_CLOUDS (shade_look.metal). */
	public static final int FEATURE_CLOUDS = 4096;

	static double wrap(double v, double period) {
		double r = v % period;
		return r < 0 ? r + period : r;
	}

	private static void put4(ByteBuffer b, int at, float x, float y, float z, float w) {
		b.putFloat(at, x).putFloat(at + 4, y).putFloat(at + 8, z).putFloat(at + 12, w);
	}

	static float smoothstep(float e0, float e1, float x) {
		float v = Math.max(0f, Math.min(1f, (x - e0) / (e1 - e0)));
		return v * v * (3f - 2f * v);
	}
}
