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
package mcopt.metal.shade.taa;

import java.util.Locale;
import mcopt.metal.shade.Live;

/**
 * Temporal anti-aliasing / upscaling settings (shader bible E18, §5), read once at startup from system properties (or
 * config/mcopt.properties, which mcopt's Profile turns into the same properties first). Free of game types.
 *
 * <p>Flags:
 * <ul>
 * <li>{@code mcopt.shade.taa} (true): TAA/TAAU on while native shading is on. false = M1's native, unjittered render.</li>
 * <li>{@code mcopt.shade.preset} (Shade.PRESET_DEFAULT; Shade.TIER, which every module reads): performance | balanced | quality | ultra, see {@link Preset}.</li>
 * <li>{@code mcopt.shade.scale}: start scale (overrides the preset's); {@code mcopt.shade.scaleMin} / {@code scaleMax}: the
 * dynamic resolution range. The world targets are allocated at scaleMax, so a narrower range also saves memory.</li>
 * <li>{@code mcopt.shade.drs} (true): dynamic resolution; {@code mcopt.shade.drsFps}: its target frame rate (preset's). (1.1)
 * both live ({@link #drs()}, {@link #drsFps()}): on again, the controller starts over at the start scale; a new target
 * retargets it (ShadeTaa.jitter).</li>
 * <li>{@code mcopt.shade.taaMode} (preset's): responsive | stable (history weight and clip box). (1.1) live ({@link #stable()}).</li>
 * <li>{@code mcopt.shade.taa.stillCycle} (1): on a still camera the history spans the jitter cycle and a clip takes a few
 * frames, at reduced render scales (0 = as up to 2.0.1). Live ({@link #stillCycle()}).</li>
 * <li>{@code mcopt.shade.sharpen}: sharpening strength 0..1 (default by scale: 0.25 native .. 0.4 at 0.67x). (1.1) live.</li>
 * <li>{@code mcopt.shade.mipBias} (true): sharper texture mips at reduced scale (log2 scale), like native.</li>
 * <li>{@code mcopt.shade.taaDebug} (0): 1 history age, 2 rejection (red clip, green disocclusion, blue off-screen), 3 no history, 4 reprojection check (unclipped history 50/50 over the current frame).</li>
 * <li>{@code mcopt.shade.drsLog} (false): one log line per resolution change.</li>
 * <li>{@code mcopt.shade.taaLossy} (false): lossy-compressed colour history (Apple8+).</li>
 * </ul>
 * Never below 0.6x, and no preset starts below 0.67x (critique C2): fewer pixels than that is below what the user ran at
 * 1080p before.
 */
public final class TaaConfig {
	/**
	 * The presets: start scale, dynamic resolution range, target fps, history mode. performance and balanced aim at the 120 Hz
	 * panel; quality at 80 (native resolution, the 120 Hz panel's VRR range), ultra at 60. The ranges and targets are the bible's §5 table.
	 */
	public enum Preset {
		PERFORMANCE(0.67f, 0.60f, 0.75f, 120, false),
		BALANCED(0.80f, 0.60f, 0.90f, 120, true), // floor 0.60 under load (bible §5 fallback: water-heavy views pinned it at 0.67)
		QUALITY(1.00f, 0.85f, 1.00f, 80, true),
		ULTRA(1.00f, 0.90f, 1.00f, 60, true);

		public final float scale, min, max;
		public final int fps;
		public final boolean stable;

		Preset(float scale, float min, float max, int fps, boolean stable) {
			this.scale = scale;
			this.min = min;
			this.max = max;
			this.fps = fps;
			this.stable = stable;
		}
	}

	/** The absolute floor of any scale (a transient dip; presets never start this low). */
	public static final float FLOOR = 0.6f;

	public static final boolean ENABLED = Boolean.parseBoolean(System.getProperty("mcopt.shade.taa", "true"));
	/** Compile DH reprojection and its sky fallback together. The direct composite uses the same switch. */
	public static final boolean DH_FIX = !"false".equals(System.getProperty("mcopt.shade.dh.taaFix"));
	public static Preset PRESET;
	public static float SCALE_MAX;
	public static float SCALE_MIN;
	public static float SCALE;
	public static boolean DRS;
	public static int DRS_FPS;
	public static boolean STABLE;

	static {
		reloadPreset();
	}

	public static void reloadPreset() {
		PRESET = Preset.values()[mcopt.metal.shade.Shade.TIER];
		SCALE_MAX = clamp(floatProp("mcopt.shade.scaleMax", PRESET.max), FLOOR, 1f);
		SCALE_MIN = clamp(floatProp("mcopt.shade.scaleMin", PRESET.min), FLOOR, SCALE_MAX);
		SCALE = clamp(floatProp("mcopt.shade.scale", PRESET.scale), SCALE_MIN, SCALE_MAX);
		DRS = Boolean.parseBoolean(System.getProperty("mcopt.shade.drs", "true")) && SCALE_MIN < SCALE_MAX;
		DRS_FPS = Math.max(20, Integer.getInteger("mcopt.shade.drsFps",
			mcopt.metal.shade.Shade.TIER == 0 && mcopt.metal.shade.Shade.ENABLED && mcopt.metal.Profile.smallGpu() ? 60 : PRESET.fps));
		STABLE = switch (System.getProperty("mcopt.shade.taaMode", "").toLowerCase(Locale.ROOT)) {
			case "stable" -> true;
			case "responsive" -> false;
			default -> PRESET.stable;
		};
	}
	/** Negative: by scale (sharpen(scale)). */
	private static final float SHARPEN = floatProp("mcopt.shade.sharpen", -1f);
	public static final boolean MIP_BIAS = Boolean.parseBoolean(System.getProperty("mcopt.shade.mipBias", "true"));
	/** Lossy framebuffer compression for the colour history (Apple8+): less bandwidth, tiny error. Off by default (TAAU.md). */
	public static final boolean LOSSY = Boolean.getBoolean("mcopt.shade.taaLossy");
	public static final int DEBUG = Integer.getInteger("mcopt.shade.taaDebug", 0);
	public static final boolean DRS_LOG = Boolean.getBoolean("mcopt.shade.drsLog");

	private TaaConfig() {
	}

	private static float floatProp(String key, float fallback) {
		String v = System.getProperty(key);
		if (v == null || v.isBlank()) return fallback;
		try {
			return Float.parseFloat(v.trim());
		} catch (NumberFormatException e) {
			System.out.println("[mcopt] shade: bad " + key + "=" + v + ", using " + fallback);
			return fallback;
		}
	}

	static float clamp(float v, float lo, float hi) {
		return Math.max(lo, Math.min(hi, v));
	}

	/**
	 * Sharpening strength at a scale: the bible's 0.25 at native rising to 0.4 at 0.67x, unless mcopt.shade.sharpen sets it.
	 * (1.1) mcopt.shade.sharpen read live (SHARPEN at startup; negative = by scale).
	 */
	public static float sharpen(float scale) {
		float sharpen = Live.f("mcopt.shade.sharpen", SHARPEN);
		if (sharpen >= 0f) return Math.min(sharpen, 1f);
		return 0.25f + 0.15f * clamp((1f - scale) / 0.33f, 0f, 1f);
	}

	/** (1.1) live: mcopt.shade.taaMode this frame, stable or responsive (STABLE at startup: the preset's when unset). */
	public static boolean stable() {
		return switch (Live.s("mcopt.shade.taaMode", "")) {
			case "stable" -> true;
			case "responsive" -> false;
			default -> PRESET.stable;
		};
	}

	/**
	 * (1.1) live: dynamic resolution this frame (mcopt.shade.drs; DRS at startup). Never with a fixed range (scaleMin =
	 * scaleMax), as at startup.
	 */
	public static boolean drs() {
		return SCALE_MIN < SCALE_MAX && Live.b("mcopt.shade.drs", true);
	}

	/** (1.1) live: the dynamic resolution's target frame rate (mcopt.shade.drsFps, at least 20; DRS_FPS at startup: the preset's). */
	public static int drsFps() {
		return Math.max(20, Live.i("mcopt.shade.drsFps", PRESET == Preset.PERFORMANCE && mcopt.metal.shade.Shade.ENABLED
			&& mcopt.metal.Profile.smallGpu() ? 60 : PRESET.fps));
	}

	/** Minimum weight of the current frame (Responsive 0.12, Stable 0.08). (1.1) taaMode live. */
	public static float alphaMin() {
		return stable() ? 0.08f : 0.12f;
	}

	/**
	 * live: mcopt.shade.taa.stillCycle (default 1; 0 = as up to 2.0.1; between: a mix): on a still camera the resolve follows the
	 * jitter cycle, see {@link #alphaMin(int, int)} and {@link #stillSoft}. One frame samples only scale^2 of the output's pixels,
	 * and the jitter takes 8 / scale^2 frames (phases) to visit them all: 12 at 0.8, 18 at 0.67, 26 at 0.55. Below ~0.8 the
	 * resolve neither averaged a whole cycle (alphaMin keeps ~12 frames) nor could it trust one frame's clip box, and still pixels
	 * with detail finer than an input pixel (far terraces, leaves, fences) blinked once per cycle, ~5 times a second (TAAU.md,
	 * "The still picture rippled").
	 */
	public static float stillCycle() {
		return Live.f("mcopt.shade.taa.stillCycle", 1f, 0f, 1f);
	}

	/**
	 * The minimum weight of the current frame on the still pixels (taa.metal, TaaParams.still.z) of a camera that has been still
	 * for stillFrames frames (0 = it moves), the jitter cycle being phases frames long: a running average since the camera
	 * stopped, 1 / (stillFrames + 1), never above alphaMin (the first frames after a stop settle as before) and never below one
	 * cycle, 1 / phases. 12 phases or fewer (scale 0.8 and up): alphaMin, as before. What moves on a still camera (an entity, a
	 * leaf with its sway mask) keeps alphaMin.
	 */
	public static float alphaMin(int stillFrames, int phases) {
		float a = alphaMin();
		float k = stillCycle();
		if (stillFrames <= 0 || k <= 0f) return a;
		float lo = Math.min(a, Math.max(1f / Math.max(phases, 1), 1f / (stillFrames + 1f)));
		return a + (lo - a) * k;
	}

	/**
	 * The share of a clip (and of its boost) that a still pixel holds back each frame (taa.metal, TaaParams.still.x): 1 - sqrt(8 /
	 * phases), about 1 - scale: 0 at native (the whole clip at once, as before), 0.18 at 0.8, 0.33 at 0.67, 0.45 at 0.55, at most
	 * 0.5 (32 phases). So a rejection has to last a few frames, which a real change does and one jitter phase's miss does not. It
	 * comes in over the first cycle after the camera stops. A larger share calms more and takes a change of light longer (TAAU.md).
	 */
	public static float stillSoft(int stillFrames, int phases) {
		if (stillFrames <= 0) return 0f;
		int n = Math.max(phases, 8);
		return stillCycle() * (1f - (float) Math.sqrt(8.0 / n)) * Math.min(1f, stillFrames / (float) n);
	}

	/**
	 * The age a still pixel is kept at while its depth has two layers (an edge, or a surface that came or went in the last frames: a
	 * mob that walked on, a block broken; taa.metal, TaaParams.still.y): the one whose running average weighs alphaMin. Such a
	 * pixel settles at a moving pixel's pace and gets the whole clip, as before.
	 */
	public static float stillAge() {
		return 1f / alphaMin() - 1f;
	}

	/** Live, sampled at the start of the HDR frame so the world pass and resolve agree. */
	public static boolean particleMask() {
		return ENABLED && mcopt.metal.shade.ShadeConfig.HDR && Live.b("mcopt.shade.taa.particleMask", true);
	}

	/** The camera counts as still (the still-camera resolve: no reprojection, the wider clip, the still jitter cycle) when its
	 *  move since last frame shifts the picture by less than this many render pixels, one block in front of it. 0 = the old
	 *  exact test (no move and the same matrices within 1e-6). The exact test kept the resolve in its moving mode for most of
	 *  a second after the camera came to rest: crouching or standing up eases the eye height by half each tick, a few
	 *  thousandths of a pixel a frame by the end, and the distant grass shimmered until then (a game video, 2026-12-15:
	 *  ~0.5 s of grass flicker after the visible move, then calm at once). A drift under 0.01 px a frame, read without
	 *  reprojection, adds up to under a tenth of a pixel. Live. */
	public static float stillPx() {
		return Live.f("mcopt.shade.taa.stillPx", 0.01f, 0f, 1f);
	}

	/** A camera that moves less than this many render pixels a frame (one block in front of it, as stillPx) is calm: still
	 *  and moving resolves are blended per pixel by its own motion (calmFade), the history still reprojected. 0 = off (a
	 *  drift is resolved as motion). Lab 2026-12-15, a sideways drift of 0.01 block over 3 s: the far grass band blinked 324
	 *  times a frame in the moving resolve, 10 at rest and in the still one. Live. */
	public static float calmPx() {
		return Live.f("mcopt.shade.taa.calmPx", 2f, 0f, 100f);
	}

	/** In motion, a depth that matches either of the history's two depth layers is no disocclusion (the jitter's pick of a
	 *  grass blade or the ground behind it). false = the single stored depth decides, as before. Live. */
	public static boolean layerKeep() {
		return Live.b("mcopt.shade.taa.layerKeep", true);
	}

	/** Waving plants (grass, flowers; the terrain flags them) get the moving resolve's clip on a still camera too: no still, calm,
	 *  lock or flicker hold, whose history left translucent copies of swaying blades. false = as before. Live. */
	public static boolean plantSway() {
		return Live.b("mcopt.shade.taa.plantSway", true);
	}

	/** With plantSway: a waving plant's history is kept at most this many frames over its sway's reach in output pixels (a blade
	 *  reaching 8 px: 1 frame at 8), and so is the history of the pixel it uncovers next frame, which held the blade's copy. 0 =
	 *  no cap (every waving plant leaves the still and calm resolves, as before). An integer: rides in TaaParams.calm.w / 4. Live. */
	/** A waving leaf whose sway moves it less than this many output pixels this frame is resolved as a still pixel (the still
	 *  cycle and the edge hold) instead of a moving one: under /tick freeze, or in a light wind, the autumn canopies' high-contrast
	 *  leaves sparkled (in game, 2026-12-15) though nothing moved. Lab, an autumn forest, a 64x resource pack, blinks a frame
	 *  near / far canopy: leaves stopped (foliage.leafSpeed=0, as /tick freeze) 7.5 / 50 at 0, 0.2 / 1.1 at 0.02; in the wind 7.1 /
	 *  34 at 0, 6.7 / 17 at 0.02, but 57 / 6 at 0.25 (slow near leaves held unreprojected blink). 0 = always the moving resolve.
	 *  Live, 0..4 (rides in TaaParams.leafCam.w, 1 + this). */
	public static float leafMinPx() {
		return Live.f("mcopt.shade.taa.leafMinPx", 0.02f, 0f, 4f);
	}

	/** With plantSway: beyond plantNear, only a plant that moves more than this many output pixels a frame is resolved as moving.
	 *  Far grass moves a fraction of one: with every swaying plant flagged the far grass band blinked 30 times as much (lab, rest,
	 *  3-5 -> ~100 jumps a frame). Live, 0..3.15 in steps of 0.05 (they ride in TaaParams.calm.w). */
	public static float plantMinPx() {
		return Live.f("mcopt.shade.taa.plantMinPx", 0.25f, 0f, 3.15f);
	}

	/** With plantSway: a plant nearer than this many blocks is resolved as moving even when it stands still for a moment (the end
	 *  of a swing), so its history keeps the mark plantLeave reads. Plant2's reach threshold (32 px at 1440p, default sway) was about
	 *  6 blocks. An integer, 0..63. Live. */
	public static int plantNear() {
		return Math.round(Live.f("mcopt.shade.taa.plantNear", 6f, 0f, 63f));
	}

	/** With plantSway: a pixel a moving plant just left keeps a history this many frames old at most, and none of the holds:
	 *  the blade's long history (plantMotion) was kept over the sky beside it as a ghost of the blade (in game, 2026-12-15). 0 =
	 *  off (no plant mark in the history depth). 0..3. Live. */
	public static int plantLeave() {
		return Math.round(Live.f("mcopt.shade.taa.plantLeave", 1f, 0f, 3f));
	}

	/** With plantSway: a moving plant is reprojected from where its sway had it last frame (own_vs computes the step, the scene's
	 *  alpha carries it): a sharp blade with a full history instead of two places of it blended (soft blades, the shadow filter's
	 *  noise as a mesh on them). false = the camera's reprojection only. Live. */
	public static boolean plantMotion() {
		return Live.b("mcopt.shade.taa.plantMotion", true);
	}

	/** With plantSway: a moving plant's history is kept at most this many frames over its px a frame (a blade moving 2 px a
	 *  frame: 2 frames at 4). 0 = no cap, the default since plantLeave takes the blade's copy off the pixels it leaves: the cap
	 *  also shortened the blade's own history, which plantMotion is there to keep. An integer, 0..63. Live. */
	public static int plantHold() {
		return Math.round(Live.f("mcopt.shade.taa.plantHold", 0f, 0f, 63f));
	}

	/** The output px per frame at which a pixel of a calm camera is resolved as moving (linear from 0). Live. */
	public static float calmFade() {
		return Live.f("mcopt.shade.taa.calmFade", 0.5f, 0.01f, 10f);
	}

	/** On pixels a particle covers this frame and last, the share of the history it keeps: 0 = the particle's own colour, as
	 *  where it arrives or leaves; 1 (default) = the ordinary blend. At 0 a slow or hovering leaf's jittered rim showed raw
	 *  and flickered in the haze; at 1 the rims were calm and there was no ghost (in game, 2026-12-15). Live. */
	public static float particleStill() {
		return Live.f("mcopt.shade.taa.particleStill", 1f, 0f, 1f);
	}

	/** Floor of the current frame's weight on moving pixels (full from 0.5 px/frame; Responsive 0.25, Stable 0.18): keeps texture detail in motion. */
	public static float motionAlpha() {
		return stable() ? 0.18f : 0.25f;
	}

	/**
	 * (1.2.7 candidate 7, Gael 2026-11-06: shimmering water reflections and sunlit leaves) taa.metal's anti-flicker knobs, live:
	 * antiFlicker = lean on the history where it sits at the box's edge (Karis 2014), 0..1; floorCentre = the motion floor only where
	 * the history is resampled off its pixels' centres (Photon), 0..1; boostFrom = where the clip boost starts, in box units (1 = as
	 * before); flickerHold = keep an unclipped history well inside a wide box (Photon), 0..1, and its sensitivity.
	 */
	public static float antiFlicker() {
		return Live.f("mcopt.shade.taa.antiFlicker", 0f, 0f, 1f);
	}

	// (candidate 7 defaults, 2026-11-06, repeatable pond runs cf4: fixed-step clock, frozen scene) floorCentre 1 + boostFrom 3: the
	// reflections' repeated flicker -4..-6 % walking and jumping, the same sharpness, no cost. antiFlicker and flickerHold stay off
	// (round tpa: worse running / 8 % blurrier).
	public static float floorCentre() {
		return Live.f("mcopt.shade.taa.floorCentre", 1f, 0f, 1f);
	}

	public static float boostFrom() {
		return Live.f("mcopt.shade.taa.boostFrom", 3f, 1f, 8f);
	}

	/** (issue #137) The share of a clip a still two-layer edge pixel holds back, 0..1, live; 0 = as before. */
	public static float edgeSoft() {
		return Live.f("mcopt.shade.taa.edgeSoft", 1f, 0f, 1f);
	}

	/**
	 * (issue #137) The frames of age a change far outside the clip box (past boostFrom) costs a held edge or a locked pixel, live;
	 * 0 = off. A jitter phase that misses a layer costs it once and is paid back; a leaf falling past costs it every frame.
	 */
	public static float edgeBreak() {
		return Live.f("mcopt.shade.taa.edgeBreak", 2f, 0f, 32f);
	}

	/**
	 * (issue #137) The lock (taa.metal): the share of a clip held back on a two-layer pixel with a long history that moves less than
	 * {@link #lockPx} output pixels a frame (swaying leaves, a canopy's gaps), 0..1, live; 0 = off, as before.
	 */
	public static float lock() {
		return Live.f("mcopt.shade.taa.lock", 1f, 0f, 1f);
	}

	/** (issue #137) The motion, in output pixels per frame, at which the lock has faded out, live. */
	public static float lockPx() {
		return Live.f("mcopt.shade.taa.lockPx", 1f, 0.1f, 8f);
	}

	public static float flickerHold() {
		return Live.f("mcopt.shade.taa.flickerHold", 0f, 0f, 1f);
	}

	/** Local flicker hold for still ground cover, fading with camera drift. */
	public static float groundHold() {
		return Live.f("mcopt.shade.taa.groundHold", 1f, 0f, 1f);
	}

	/** The ground-cover hold is whole below this motion (output px a frame) and gone from groundZeroPx. */
	public static float groundFullPx() {
		return Live.f("mcopt.shade.taa.groundFullPx", 1f, 0f, 8f);
	}

	public static float groundZeroPx() {
		return Live.f("mcopt.shade.taa.groundZeroPx", 2f, 0f, 16f);
	}

	public static float flickerHoldSensitivity() {
		return Live.f("mcopt.shade.taa.flickerHoldSens", 5f, 0.5f, 50f);
	}

	/** Variance clip box size in standard deviations (Responsive 1.0, Stable 1.25), +0.5 while the camera is still. */
	public static float clipGamma(boolean still) {
		return (stable() ? 1.25f : 1.0f) + (still ? 0.5f : 0f);
	}

	public static String describe() {
		return String.format(Locale.ROOT, "preset %s, scale %.2f (%.2f-%.2f%s), %s, sharpen %.2f%s", PRESET.name().toLowerCase(Locale.ROOT), SCALE, SCALE_MIN, SCALE_MAX,
			DRS ? ", dynamic to hold " + DRS_FPS + " fps" : ", fixed", STABLE ? "stable" : "responsive", sharpen(SCALE), MIP_BIAS ? "" : ", no mip bias");
	}

	/** taa.metal as ShadeTaa compiles it ((FT2.8) -Dmcopt.shade.taaCompressTaps=true: the history's Catmull-Rom on compressed taps). */
	public static String source() {
		// .taaRef is the fallback distance for pixels without DH depth (including the bridge and RG11B10F).
		String dh = "";
		if (DH_FIX && mcopt.metal.DhCompat.loaded()) {
			float ref = 250f;
			try {
				ref = Float.parseFloat(System.getProperty("mcopt.shade.dh.taaRef", "250"));
			} catch (NumberFormatException ignored) {
			}
			dh = "#define TAA_DH_SKY " + Math.clamp(ref, 20f, 4000f) + "\n";
		}
		return dh + (Boolean.getBoolean("mcopt.shade.taaCompressTaps") ? "" : "#define TAA_LINEAR_HISTORY\n") + mcopt.metal.shade.ShadeMsl.resource("taa.metal");
	}

	/**
	 * (parallel compile, mcopt.metal.shade.ShadeCompile) ShadeTaa's library and resolve pipelines, made off the render thread
	 * with the flags ShadeTaa starts with and freed again: its own setup then finds them in Metal's shader cache.
	 */
	public static void warmUp(long ctx) {
		java.nio.ByteBuffer source = org.lwjgl.system.MemoryUtil.memUTF8(source());
		try (org.lwjgl.system.MemoryStack stack = org.lwjgl.system.MemoryStack.stackPush()) {
			long err = stack.ncalloc(1, 4096, 1);
			long taa = TaaNative.create(ctx, org.lwjgl.system.MemoryUtil.memAddress(source), (mcopt.metal.shade.ShadeConfig.HDR ? 1 : 0) | (LOSSY ? 2 : 0) | (DEBUG != 0 ? 4 : 0),
				err, 4096);
			if (taa == 0) throw new IllegalStateException(org.lwjgl.system.MemoryUtil.memUTF8(err));
			TaaNative.free(taa);
		} finally {
			org.lwjgl.system.MemoryUtil.memFree(source);
		}
	}
}
