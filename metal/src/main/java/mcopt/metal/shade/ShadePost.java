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

import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.renderpearl.api.commands.RenderPassDescriptor;
import com.mojang.renderpearl.api.textures.GpuTexture;
import java.lang.ref.WeakReference;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import mcopt.metal.MetalBridge;
import mcopt.metal.MetalHooks;
import mcopt.metal.shade.dh.ShadeDh;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import org.joml.Matrix4f;
import org.joml.Vector4f;
import org.joml.Vector4fc;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryUtil;

/**
 * M2's HDR frame (bible §1.3, H5/H7/H8):
 * <ol>
 * <li><b>World phase</b> (LevelRenderer.render HEAD to render3dHud): every render pass whose color attachment is the game's
 * main color texture draws into the HDR world target instead (a format redirect: MetalHooks.Redirect.formats, through the
 * pipelines' RGBA16Float variants), keeping the main depth. Shaded pipelines write pre-exposed radiance there; the game's
 * others are converted from display-referred colours (shade_look.metal, shadeLdrToHdr, patched in by ShadeMsl's format
 * adapter).</li>
 * <li><b>Distant Horizons bridge</b>: DH's passes ("distantHorizons:*") composite into the main RGBA8 texture from a copy of
 * it, so before the first one the HDR world is tone-mapped into main (shade_bridge_encode), and before the next world pass
 * the pixels DH changed come back into the HDR target (shade_bridge_decode).</li>
 * <li><b>Before the hand</b> (render3dHud HEAD): hooks registered with {@link #addBeforeTonemap} (volumetric light, ...), then
 * bloom (13-tap down / tent up, octave spectrum), the exposure histogram and its reduce (ShadeGpu.exposure for the next
 * frame), and the final pass: bloom + fog glow, Purkinje, vignette, Shade Filmic, dither into the main RGBA8 target. The hand,
 * screen effects and the GUI then draw over it as in vanilla.</li>
 * </ol>
 * Without TAA two HDR targets alternate per frame, so last frame's stays readable (ShadeResources.prevScene, for SSR); with
 * TAA there is one, and prevScene is the TAA history. Render thread only.
 */
public final class ShadePost {
	/** Something that runs right before the tone map, with the world's HDR image and depth (VL, atmosphere composite...). */
	public interface Hook {
		void run(Context c);
	}

	/**
	 * What a hook gets. enc: the native Enc* (encode with ShadeRender.pass / dispatch, or your own natives on its command
	 * buffer). scene: this frame's HDR world target (MTLTexture; format hdrFormat; pre-exposed radiance, ShadeGpu.exposure.x);
	 * prevScene: last frame's (exposure ShadeGpu.exposure.z); depth: the main depth (Depth32Float, reversed Z, world only:
	 * read before the hand pass clears it). width x height: the live render size, i.e. the sub-rect (0, 0, width, height) of
	 * scene and depth that this frame drew (TAAU dynamic resolution: the textures are texWidth x texHeight, allocated once
	 * at the preset's maximum scale; without TAAU both sizes are equal). A hook may draw into scene (load action LOAD).
	 */
	public record Context(long enc, Object encoder, long scene, long prevScene, long depth, int width, int height, int hdrFormat, ShadeFrame frame,
		ShadeLook look, int texWidth, int texHeight) {
	}

	/**
	 * Replaces the image the post chain works on (TAAU: resolves this frame's internal-resolution scene, plus its history,
	 * into an output-resolution HDR image). Returns that texture (pre-exposed linear, any size; bloom, the exposure meter and
	 * the tone map read it), or 0 to keep c.scene(). Runs after the before-tonemap hooks.
	 */
	public interface Resolver {
		long resolve(Context c);
	}

	private static volatile @Nullable Resolver resolver;

	/** Installs the resolver (one at a time; null removes it). */
	public static void setResolver(@Nullable Resolver r) {
		resolver = r;
	}

	private record Ordered(int order, Hook hook) {
	}

	private static final List<Ordered> BEFORE_TONEMAP = new ArrayList<>();
	private static volatile Ordered[] beforeSnapshot = new Ordered[0];
	private static final long[] TMP1 = new long[1], TMP2 = new long[2], TMP7 = new long[7];
	private static final Matrix4f MOTION_PREV_VP = new Matrix4f();
	private static final Vector4f MOTION_W = new Vector4f(), MOTION_OLD = new Vector4f();

	/**
	 * A filter over the resolved frame, before bloom and the tone map: returns a texture holding the same image with its own
	 * treatment (the Fantasy style's painterly brush), or 0 to keep {@code scene}. Runs after the TAA resolve and the motion blur,
	 * so it paints what will be shown; its target may be any size, the bloom and the meter follow it.
	 */
	public interface PostFilter {
		long filter(Context c, long scene);
	}

	private static final List<PostFilter> POST_RESOLVE = new ArrayList<>();

	/** Adds a post-resolve filter (order of registration; lower in the frame than the bloom). */
	public static synchronized void addPostResolve(PostFilter f) {
		POST_RESOLVE.add(f);
	}

	/** Adds a hook run before bloom and the tone map each frame (lower order first). */
	public static synchronized void addBeforeTonemap(int order, Hook hook) {
		BEFORE_TONEMAP.add(new Ordered(order, hook));
		BEFORE_TONEMAP.sort((a, b) -> Integer.compare(a.order, b.order));
		beforeSnapshot = BEFORE_TONEMAP.toArray(new Ordered[0]);
	}

	// ---- state -----------------------------------------------------------------------------------------------------------
	private static boolean initialized, failed;
	/** (Milky Way dust, hues) The current bake with fine dust or more colours (0: none), its look (dust * 3 + hues, -1: none),
	 * and the looks whose bake failed (bits: not tried again). */
	private static long milkyWayLook;
	private static int milkyWayLookIndex = -1, milkyWayFailed;
	private static long library, psoDown0, psoDown, psoUp, psoFinal, psoEncode, psoDecode, psoHistogram, psoExposure, milkyWay;
	private static volatile long psoFlareVis; // (#170) the lens flare's lights, once a frame
	/** (#170) the flare's own pass and its target (half the output's size per axis, ShadeResources 20). */
	private static volatile long psoFlareDraw; // (#170) built with psoFlareVis, off the render thread
	private static long flareTex;
	private static int flareW, flareH;
	private static final ByteBuffer flareDrawParams = ByteBuffer.allocateDirect(32).order(ByteOrder.LITTLE_ENDIAN);
	/** (#170) The lens effects' strengths (0..2, 1 = the balanced composition; 0 = that look is skipped). */
	static final String SUN_GLARE = "mcopt.shade.sunGlare", LENS_GHOSTS = "mcopt.shade.lensGhosts", LENS_RING = "mcopt.shade.lensRing";
	/** (#170) The sun glare's style: natural (default; shade_post.metal shadeSunGlare) or diffraction (shadeSunStar). */
	static final String SUN_GLARE_STYLE = "mcopt.shade.sunGlare.style";
	private static float lens(String key) {
		return Live.f(key, 0f, 0f, 2f);
	}
	private static boolean naturalGlare() {
		return !"diffraction".equals(Live.s(SUN_GLARE_STYLE, "natural"));
	}

	/** (#170) A lens effect is on (one of the three keys above 0) and can draw: the lights' kernel and the pass run. */
	private static boolean flareOn(long depth) {
		if (depth == 0) return false;
		if (!(lens(SUN_GLARE) > 0f || lens(LENS_GHOSTS) > 0f || lens(LENS_RING) > 0f)) {
			if (flareTex != 0) { // (switched off: its ~8 MB at 4K go back)
				ShadeRender.resource(RES_LENS_FLARE, 0);
				retire(flareTex);
				flareTex = 0;
			}
			return false;
		}
		// (shade_flare_vis draws nothing outside the overworld or with the camera in a fluid or powder snow)
		if (Shade.frame().dimension != ShadeFrame.DIM_OVERWORLD || Shade.frame().fogType != ShadeFrame.FOG_AIR) return false;
		if (psoFlareVis != 0) return true;
		// built the first time one is switched on, not with the chain: with both pipelines made at start the frame cost
		// ~0.1-0.2 ms more with all keys at 0 (M1 Max, 2940x1846 at 75 %, lab 471-506; not explained, but gone this way). Built
		// on the compile pool (ShadeCompile.background), not here: on the render thread the first frame took 73 ms with Metal's
		// shader cache cold (lab 520). Until both are ready the effects are simply not drawn (the final pass doesn't read their
		// target); switched off meanwhile, the build still finishes and the pipelines wait for the next time. The library lives as
		// long as the game, as the pipelines do, so nothing is released under the build.
		if (!flareFailed && library != 0 && flareBuilding.compareAndSet(false, true)) {
			long lib = library;
			Runnable build = () -> {
				long t0 = System.nanoTime();
				try {
					long draw = ShadeRender.pipeline(lib, "shade_fs_vs", "shade_flare_pass", ShadeRender.RG11B10F, ShadeRender.BLEND_NONE);
					long vis = ShadeRender.computePipeline(lib, "shade_flare_vis");
					psoFlareDraw = draw;
					psoFlareVis = vis; // published last: the render thread reads it first (both volatile)
					ShadeFrame.lensReady = true; // the sky's aureole may give way to the sun glare from the next frame (ShadeFrame.skyAureole)
					System.out.println(String.format(java.util.Locale.ROOT, "[mcopt] shade: lens effects ready (%.1f ms, %s)",
						(System.nanoTime() - t0) * 1e-6, Thread.currentThread().getName()));
				} catch (RuntimeException e) {
					flareFailed = true;
					System.out.println("[mcopt] shade: lens flare off: " + e.getMessage());
				}
			};
			if (!ShadeCompile.background(build)) build.run();
		}
		return psoFlareVis != 0;
	}
	private static volatile boolean flareFailed;
	private static final java.util.concurrent.atomic.AtomicBoolean flareBuilding = new java.util.concurrent.atomic.AtomicBoolean();
	private static final int RES_LENS_FLARE = 20;
	/** (#170) The sun's exposed luminance at its disc for whole reflections and a whole Diffraction glare (they fade in from half
	 * of it; the moon's is a quarter). */
	private static final float FLARE_THRESHOLD = 10f;
	/**
	 * (#170) The same for the Natural glare. The disc's exposed luminance is ~80 at noon but 6.5-8.5 with the sun 3 degrees up
	 * (the air reddens and dims it), so at 10 the glare was at 3-15 % there (lab 535, M1 Max, the sun clear and whole); at 5,
	 * 89 %, and from 5 degrees up whole either way. Its fade still follows the disc's share of sky: rising past a wall it came in
	 * over ~3 s (0.019 a frame at most), behind leaves it followed the gaps (0.06 a frame at most), no flicker (lab 537).
	 */
	private static final float NATURAL_THRESHOLD = 5f;
	private static final ByteBuffer flareParams = ByteBuffer.allocateDirect(48).order(ByteOrder.LITTLE_ENDIAN);
	/** (#170) the flare's easing clock and the camera at its last frame (a pause or a teleport starts it afresh). */
	private static long flareLastNs;
	private static double flareCamX, flareCamY, flareCamZ;
	private static final long[] TMP2F = new long[2];
	/** M3 XDR (mcopt.shade.xdr, dims.ShadeXdr): the final pass with a second target, the highlights' excess above SDR white. */
	private static long psoFinalXdr, xdrExcess;
	private static long psoFinalHdr, psoFinalHdrDims, psoFinalHdrLean, psoFinalHdrLean4;
	private static boolean fullHdrFailed;
	private static int xdrFormat;
	// M3: the final pass with dimension fog, shimmer and camera media, plus the End's separate HDR sky pass.
	private static long psoFinalDims, psoFinalXdrDims, psoEndSky, psoEndVoid, psoEndVoidBlur;
	private static long psoMotion, motionTarget;
	private static int motionW, motionH, motionFormat;
	private static boolean motionFailed;
	private static final ByteBuffer MOTION_PARAMS = ByteBuffer.allocateDirect(32).order(ByteOrder.LITTLE_ENDIAN);
	/**
	 * (v12-opt) The overworld final pass without the code of settings that are off by default (the volumetric light's edge fix,
	 * its upsample modes other than 1, the debug views; shade_post.metal LEAN): picked while those are at their defaults, the
	 * same image ~0.25 ms cheaper at 3024x1964 (fewer live registers). mcopt.shade.finalLean (live, true; false = the full pass).
	 */
	private static long psoFinalLean, psoFinalXdrLean, psoFinalLean4, psoFinalXdrLean4;
	// the same passes reading the volumetric light from its froxels (froxelReady)
	private static long psoFroxel, psoFroxelLean, psoFroxelXdr, psoFroxelXdrLean, psoFroxelHdr, psoFroxelHdrLean;
	private static boolean froxelFailed;
	private static boolean loggedLean;
	private static int xdrWidth, xdrHeight;
	/**
	 * (2026-10-09) The output resolution (ShadeOutput, below the window's): the final pass writes this RGBA8 image at the output
	 * size, then shade_upscale fills the window's target from it.
	 */
	private static long psoUpscale, outScaled;
	private static int outScaledWidth, outScaledHeight;
	private static final ByteBuffer UPSCALE_PARAMS = ByteBuffer.allocateDirect(16).order(ByteOrder.LITTLE_ENDIAN);
	private static final long[] hdr = new long[2];
	// Last resolve's particle coverage stays readable while the next frame draws. Like the HDR scene, only the
	// live sub-rect is written. A frame without the world pass must never hand the resolve a stale mask.
	private static final long[] particles = new long[2];
	private static boolean maskParticles;
	private static long particleMask;
	private static boolean particleBound, previousParticleBound;
	private static long[] bloomLevels = new long[0], bloomAccum = new long[0];
	private static int width, height, frame, bloomWidth, bloomHeight;
	/** World passes are being redirected (between LevelRenderer.render HEAD and the tone map). */
	private static boolean world;
	private static boolean bridgeOpen, bridgeUsed, dhDrew, endSkyPending;
	private static WeakReference<ClientLevel> historyLevel = new WeakReference<>(null);
	private static int historyDimension = -1;
	/** This HDR target pair has had a frame finished into it since its allocation (prevScene is readable next frame). */
	private static boolean prevWritten;
	private static @Nullable GpuTexture mainColor;
	private static @Nullable Object encoder;
	private static long enc;
	/** Textures waiting for the frames that may still use them to finish: {handle, frame to release at}. */
	private static final List<long[]> retired = new ArrayList<>();
	private static final ByteBuffer params = ByteBuffer.allocateDirect(112).order(ByteOrder.LITTLE_ENDIAN);
	private static boolean loggedDh, loggedBridge;
	/** This frame's live render size (the TAAU sub-rect of the HDR targets; = width x height without TAAU) and world depth. */
	private static int liveWidth, liveHeight;
	private static @Nullable GpuTexture worldDepth;
	/** M2.2: under TAAU the final pass reads depth and the volumetric light where this frame's jittered raster shows the pixel's
	 * scene point (mcopt.shade.vl.unjitter, default true; false = at the output uv, M2/M2.1: they moved by the jitter). */
	private static final boolean VL_UNJITTER = Boolean.parseBoolean(System.getProperty("mcopt.shade.vl.unjitter", "true"));
	/** (FT2.8, audit idx 110) DH's composite draws on the world's depth, so the next world pass continues its encoder. */
	private static final boolean DH_MERGE_MAIN = !"false".equals(System.getProperty("mcopt.shade.dh.mergeMain"));
	/** (FT2.8, audit idx 112) DH's far fade and intermediate copy don't load the colour they overwrite whole. */
	private static final boolean DH_NO_LOAD = !"false".equals(System.getProperty("mcopt.shade.dh.noLoad"));
	/** Bloom's first level: xy the part of its source's uv range that holds the image (the TAAU sub-rect). */
	private static final ByteBuffer downParams = ByteBuffer.allocateDirect(16).order(ByteOrder.LITTLE_ENDIAN);
	/** This frame's volumetric light for the final pass (setVolumetric): light + T, its distances, max distance. */
	private static long vlLight, vlDist;
	private static boolean vlFroxels;
	/** (FT2.8) this frame's bloom level the exposure histogram reads, dispatched after the final pass (0: none). */
	private static long histogramSource;
	private static float vlMaxDist, vlScaleU = 1f, vlScaleV = 1f, vlAirFloor;

	private ShadePost() {
	}

	/** The HDR world target of this frame (MTLTexture), or 0 outside HDR mode or before the first frame. */
	public static long sceneTexture() {
		return ShadeConfig.HDR && initialized ? hdr[frame & 1] : 0;
	}

	/**
	 * Folds a volumetric result into this frame's final pass (call from a before-tonemap hook; reset every frame): light: rgb
	 * in-scattered radiance before exposure, a = transmittance of its medium (the final pass does scene * a + rgb * exposure
	 * after the haze, before bloom's mix); dist: same size, a = the distance each texel stands for (blocks, 1e4 = sky), for
	 * the depth-aware upsample; maxDist: the march's max distance. Any resolution (upsampled by uv). Saves a full-resolution
	 * read-modify-write of the HDR target over a composite pass; bloom and the exposure meter then don't see the light.
	 */
	public static void setVolumetric(long light, long dist, float maxDist) {
		setVolumetric(light, dist, maxDist, 1f, 1f);
	}

	/** The same, when only the part (0, 0, uScale, vScale) of the textures' uv range holds this frame's light. */
	public static void setVolumetric(long light, long dist, float maxDist, float uScale, float vScale) {
		setVolumetric(light, dist, maxDist, uScale, vScale, 0f);
	}

	/**
	 * The same; airFloor > 0 (godrays v3, the VL module's air mode): the light may be negative on surfaces too (the shadows taking
	 * the haze's sunlit glow out of it), down to airFloor x the surface's light, and no knee on it.
	 */
	public static void setVolumetric(long light, long dist, float maxDist, float uScale, float vScale, float airFloor) {
		vlAirFloor = airFloor;
		vlFroxels = false;
		vlLight = light;
		vlDist = dist;
		vlMaxDist = maxDist;
		vlScaleU = uScale;
		vlScaleV = vScale;
	}

	/** After setVolumetric: this frame's light on surfaces is in ShadeResources.vlFroxel, by distance; light holds the sky's streaks. */
	public static void setFroxels() {
		vlFroxels = true;
	}

	/** TAAU when it drives this frame (on, set up and standing in for the main target), else null. */
	private static mcopt.metal.shade.taa.@Nullable ShadeTaa taa() {
		if (!mcopt.metal.shade.taa.ShadeTaa.ON) return null;
		mcopt.metal.shade.taa.ShadeTaa t = mcopt.metal.shade.taa.ShadeTaa.get();
		return t != null && t.swapped() && t.outputTarget() != null ? t : null;
	}

	/** This frame's live render size (the TAAU sub-rect of the HDR target, or its whole size). */
	public static int liveWidth() {
		return liveWidth;
	}

	public static int liveHeight() {
		return liveHeight;
	}

	/** Whether world passes are currently redirected into the HDR target. */
	public static boolean inWorld() {
		return world;
	}

	static synchronized boolean init() {
		if (initialized) return true;
		if (failed || !ShadeConfig.HDR) return false;
		try {
			long t0 = ShadeCompile.now();
			library = ShadeRender.library(ShadeMsl.post());
			// (2.0.1 opt) Bloom intermediates hold non-negative HDR RGB only: RG11B10F halves bandwidth vs RGBA16F with zero visual loss
			psoDown0 = ShadeRender.pipeline(library, "shade_fs_vs", "shade_bloom_down0", ShadeRender.RG11B10F, 0);
			psoDown = ShadeRender.pipeline(library, "shade_fs_vs", "shade_bloom_down", ShadeRender.RG11B10F, 0);
			psoUp = ShadeRender.pipeline(library, "shade_fs_vs", "shade_bloom_up", ShadeRender.RG11B10F, 0);
			psoFinal = ShadeRender.pipeline(library, "shade_fs_vs", "shade_final", ShadeRender.RGBA8, 0);
			psoUpscale = ShadeRender.pipeline(library, "shade_fs_vs", "shade_upscale", ShadeRender.RGBA8, 0);
			psoFinalLean = ShadeRender.pipeline(library, "shade_fs_vs", "shade_final_lean", ShadeRender.RGBA8, 0);
			psoFinalLean4 = ShadeRender.pipeline(library, "shade_fs_vs", "shade_final_lean4", ShadeRender.RGBA8, 0);
			boolean dimsVariant = mcopt.metal.shade.dims.DimsConfig.DIMS || mcopt.metal.shade.dims.DimsConfig.MEDIA;
			if (dimsVariant) psoFinalDims = ShadeRender.pipeline(library, "shade_fs_vs", "shade_final_dims", ShadeRender.RGBA8, 0);
			if (mcopt.metal.shade.dims.DimsConfig.DIMS) {
				psoEndSky = ShadeRender.pipeline(library, "shade_fs_vs", "shade_end_sky", ShadeConfig.HDR_FORMAT, 0);
				// (mcopt.shade.endVoid) the End void's half-resolution march pass (ShadeEndVoid); failure falls back to the inline march
				try {
					psoEndVoid = ShadeRender.pipeline(library, "shade_fs_vs", "shade_end_void_volume", ShadeRender.RGBA16F, 0);
					psoEndVoidBlur = ShadeRender.pipeline(library, "shade_fs_vs", "shade_end_void_blur", ShadeRender.RGBA16F, 0);
				} catch (RuntimeException e) {
					psoEndVoid = psoEndVoidBlur = 0;
					System.out.println("[mcopt] shade: End void pass unavailable, the sky pass marches it inline: " + e);
				}
			}
			if (mcopt.metal.shade.dims.ShadeXdr.active()) {
				psoFinalXdr = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ShadeBindings.ctx(), library, "shade_fs_vs", "shade_final_xdr", ShadeRender.RGBA8,
					ShadeRender.RG11B10F);
				psoFinalXdrLean = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ShadeBindings.ctx(), library, "shade_fs_vs", "shade_final_xdr_lean",
					ShadeRender.RGBA8, ShadeRender.RG11B10F);
				psoFinalXdrLean4 = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ShadeBindings.ctx(), library, "shade_fs_vs", "shade_final_xdr_lean4",
					ShadeRender.RGBA8, ShadeRender.RG11B10F);
				if (dimsVariant) psoFinalXdrDims = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ShadeBindings.ctx(), library, "shade_fs_vs", "shade_final_xdr_dims",
					ShadeRender.RGBA8, ShadeRender.RG11B10F);
			}
			psoEncode = ShadeRender.pipeline(library, "shade_fs_vs", "shade_bridge_encode", ShadeRender.RGBA8, 0);
			psoDecode = ShadeRender.pipeline(library, "shade_fs_vs", "shade_bridge_decode", ShadeConfig.HDR_FORMAT, 0);
			psoHistogram = ShadeRender.computePipeline(library, "shade_histogram");
			psoExposure = ShadeRender.computePipeline(library, "shade_exposure");
			long bake = ShadeRender.pipeline(library, "shade_fs_vs", "shade_milkyway_bake", ShadeRender.RGBA16F, 0);
			ShadeCompile.setup("post chain", t0);
			milkyWay = ShadeRender.texture(ShadeRender.RGBA16F, 1024, 512, false, "mcopt shade: Milky Way");
			ShadeNative.bake(ShadeBindings.ctx(), bake, milkyWay);
			MetalBridge.release(bake);
			ShadeRender.resource(0, milkyWay);
			MetalHooks.addRedirector(0, ShadePost::redirect);
			// (fantasy style) the painterly brush's passes: installed here and inert (nothing encoded) until the setting is on
			ShadePainterly.install();
			initialized = true;
			System.out.println("[mcopt] shade: HDR post chain ready (" + ShadeConfig.describe() + "; " + mcopt.metal.shade.dims.DimsConfig.describe() + ")");
			return true;
		} catch (Throwable e) {
			failed = true;
			System.out.println("[mcopt] shade: HDR post chain failed, M1's tone curve instead: " + e);
			ShadeRobust.postFailed(); // M3.3: vanilla clouds then (M1's sky has no volumetric-cloud composite)
			e.printStackTrace();
			return false;
		}
	}

	/** Render thread, on binding either pipeline that can write the R8 target. A bind without a draw is harmless. */
	public static void particlePipelineBound() {
		particleBound = true;
	}

	/** Whether the HDR path is live (set up and not failed); shaded pipelines then must be the HDR variants. */
	public static boolean active() {
		return initialized && !failed;
	}

	/** (mcopt.shade.endVoid) The End void half-resolution march pipeline (0 when dims is off or it failed). */
	public static long endVoidPipeline() {
		return psoEndVoid;
	}

	/** (mcopt.shade.endStorm) The separable denoise blur for the End void buffer (0 when dims is off or it failed). */
	public static long endVoidBlurPipeline() {
		return psoEndVoidBlur;
	}

	/**
	 * (Milky Way dust, hues) ShadeResources entry 0 for this frame: the Milky Way as released (1024x512), or the bake that
	 * mcopt.shade.milkyWayDust (off, 13, 20: per cent of the band's light) and mcopt.shade.milkyWayHues (off, 50, 100) ask
	 * for. With dust the texture is 2048x1024: its finest streaks are three texels of that wide. The keys are read every
	 * frame; a look is baked when it is asked for (about 40 ms of GPU on an M1 Max) and kept while it is in use; a bake that
	 * fails leaves the released look (and is not tried again this session). The alpha
	 * channel, the noise the other sky effects read, is the same function of uv in all of them.
	 */
	private static long milkyWay() {
		String d = Live.s("mcopt.shade.milkyWayDust", "off"), h = Live.s("mcopt.shade.milkyWayHues", "off");
		int dust = "20".equals(d) ? 20 : "13".equals(d) || "true".equals(d) ? 13 : 0, hues = "100".equals(h) ? 100 : "50".equals(h) ? 50 : 0;
		int i = dust == 0 && hues == 0 ? -1 : (dust == 20 ? 6 : dust == 13 ? 3 : 0) + (hues == 100 ? 2 : hues == 50 ? 1 : 0);
		if (i == milkyWayLookIndex) return milkyWayLook != 0 ? milkyWayLook : milkyWay;
		if (i >= 0 && (milkyWayFailed & 1 << i) != 0) return milkyWay;
		// only the look in use is kept (a dust bake is 16 MiB): the one before goes once the frames that may read it are done
		retire(milkyWayLook);
		milkyWayLook = 0;
		milkyWayLookIndex = i;
		if (i < 0) return milkyWay;
		long tex = 0;
		try {
			long bake = ShadeRender.pipeline(library, "shade_fs_vs", "shade_milkyway_bake_" + dust + "_" + hues, ShadeRender.RGBA16F, 0);
			try {
				tex = ShadeRender.texture(ShadeRender.RGBA16F, dust > 0 ? 2048 : 1024, dust > 0 ? 1024 : 512, false,
					"mcopt shade: Milky Way, dust " + dust + ", hues " + hues);
				ShadeNative.bake(ShadeBindings.ctx(), bake, tex);
			} finally {
				MetalBridge.release(bake);
			}
		} catch (RuntimeException e) {
			if (tex != 0) MetalBridge.release(tex);
			tex = 0;
			System.out.println("[mcopt] shade: Milky Way dust " + dust + ", hues " + hues + " unavailable, the released look instead: " + e);
		}
		if (tex == 0) {
			milkyWayFailed |= 1 << i;
			milkyWayLookIndex = -1;
			return milkyWay;
		}
		milkyWayLook = tex;
		return tex;
	}

	/**
	 * After nextSlot, before LOOK.pack chooses the DH mode. PTGI initializes HDR there and starts capture here after its scene
	 * update. Only redirect() may draw the background, once this frame's uniforms and the game's clear are available.
	 */
	static void beginWorld(Object metalEncoder, long nativeEnc, RenderTarget main) {
		world = bridgeOpen = bridgeUsed = dhDrew = endSkyPending = false;
		if (!init()) return;
		encoder = metalEncoder;
		enc = nativeEnc;
		releaseRetired();
		GpuTexture color = main.getColorTexture();
		if (color == null) return;
		int w = color.getWidth(0), h = color.getHeight(0);
		boolean resized = w != width || h != height || hdr[0] == 0;
		if (resized) resize(w, h);
		frame++;
		mainColor = color;
		worldDepth = main.getDepthTexture();
		world = true;
		ShadeFrame f = ShadeFrameUpdater.FRAME;
		endSkyPending = psoEndSky != 0 && f.dimension == ShadeFrame.DIM_END && f.fogType == ShadeFrame.FOG_AIR && f.fogColor[3] < 0.5f;
		mcopt.metal.shade.dims.DimsDebug.beginFrame(); // M3.3 dev: mcopt.shade.passLog (off unless set)
		vlLight = vlDist = 0;
		liveWidth = w;
		liveHeight = h;
		mcopt.metal.shade.taa.ShadeTaa taa = taa();
		maskParticles = taa != null && mcopt.metal.shade.taa.TaaConfig.particleMask();
		particleMask = 0;
		particleBound = false;
		if (!maskParticles) {
			previousParticleBound = false;
			// switched off live (or no TAAU): give the two R8 masks back (about 16 MiB at 4K) instead of keeping them to a resize
			for (int i = 0; i < particles.length; i++) {
				if (particles[i] != 0) retire(particles[i]);
				particles[i] = 0;
			}
		}
		// A portal can keep the same resolution and camera position. Cut before SSR, the reflection panorama and the
		// near shadow cascade see the old world, even when TAA is disabled or both levels use the same skybox.
		ClientLevel level = Minecraft.getInstance().level;
		if (historyLevel.get() != level || historyDimension != f.dimension) {
			historyLevel = new WeakReference<>(level);
			historyDimension = f.dimension;
			prevWritten = false;
			if (taa != null) taa.invalidateHistory();
			if (mcopt.metal.shade.shadow.EntityCasters.ON) mcopt.metal.shade.shadow.ShadowPass.invalidateEntityHistory();
		}
		long prevScene = hdr[(frame + 1) & 1];
		boolean prevValid = !resized && prevWritten;
		if (taa != null) {
			// TAAU: the world draws into the live sub-rect; last frame's finished image is the TAA history (output size, whole
			// texture = the whole view, pre-exposed with last frame's exposure like the HDR target it replaces): SSR's colour
			// source then never samples a stale border of a larger sub-rect
			liveWidth = taa.width(w);
			liveHeight = taa.height(h);
			long history = taa.history();
			if (history != 0) prevScene = history;
			prevValid = history != 0 && taa.historyValid();
		} else if (hdr[0] == hdr[1]) {
			// one HDR target (TAA on) but no TAA this frame: there is no last frame's image (never this frame's own target)
			prevScene = 0;
			prevValid = false;
		}
		ShadeBindings.setPrevSceneValid(prevValid);
		ShadeRender.resource(0, milkyWay());
		ShadeRender.resource(1, prevValid ? prevScene : 0);
		// (2.0.1 opt) Do not publish the active HDR render target into ShadeResources during the world phase (avoids read-residency on write target)
		ShadeRender.resource(2, 0);
		// ShadeResources.prevDepth (5): the TAA history's linear view depth, for passes that march last frame's image
		long prevDepth = taa != null && prevValid ? taa.historyDepth() : 0;
		ShadeRender.resource(5, prevDepth);
		ShadeBindings.setPrevDepthValid(prevDepth != 0);
		if (ShadeExperimental.PTGI) ShadePixelGi.begin(enc, width, height, liveWidth, liveHeight, taa != null && !ShadeResolution.fixed());
	}

	/** Stage only the format-dependent targets and PSOs. A failed allocation or save leaves the active frame intact. */
	static final class FormatChange implements AutoCloseable {
		private long sky, decode, a, b;
		private final int format;

		FormatChange(int format) {
			this.format = format;
		}

		void prepare() {
			if (format == ShadeConfig.HDR_FORMAT || !initialized) return;
			if (psoEndSky != 0) sky = ShadeRender.pipeline(library, "shade_fs_vs", "shade_end_sky", format, 0);
			decode = ShadeRender.pipeline(library, "shade_fs_vs", "shade_bridge_decode", format, 0);
			if (hdr[0] == 0) return;
			a = ShadeRender.texture(format, width, height, false, "mcopt shade: HDR world A");
			if (hdr[1] != hdr[0]) b = ShadeRender.texture(format, width, height, false, "mcopt shade: HDR world B");
		}

		void commit() {
			ShadeConfig.HDR_FORMAT = format;
			if (decode == 0) return;
			retire(psoEndSky);
			retire(psoDecode);
			psoEndSky = sky;
			psoDecode = decode;
			sky = decode = 0;
			if (a == 0) return;
			retire(hdr[0]);
			if (hdr[1] != hdr[0]) retire(hdr[1]);
			hdr[0] = a;
			hdr[1] = b == 0 ? a : b;
			a = b = 0;
			prevWritten = false;
			ShadeFrameUpdater.LOOK.snapExposure();
		}

		@Override public void close() {
			if (sky != 0) MetalBridge.release(sky);
			if (decode != 0) MetalBridge.release(decode);
			if (a != 0) MetalBridge.release(a);
			if (b != 0) MetalBridge.release(b);
		}
	}

	private static void resize(int w, int h) {
		for (int i = 0; i < particles.length; i++) {
			retire(particles[i]);
			particles[i] = 0;
		}
		retire(hdr[0]);
		if (hdr[1] != hdr[0]) retire(hdr[1]);
		prevWritten = false;
		width = w;
		height = h;
		hdr[0] = ShadeRender.texture(ShadeConfig.HDR_FORMAT, w, h, false, "mcopt shade: HDR world A");
		// under TAAU last frame's image is the TAA history (prevScene), so one HDR world target does (19-47 MB less)
		hdr[1] = mcopt.metal.shade.taa.ShadeTaa.ON ? hdr[0] : ShadeRender.texture(ShadeConfig.HDR_FORMAT, w, h, false, "mcopt shade: HDR world B");
		sizeBloom(w, h);
		ShadeFrameUpdater.LOOK.snapExposure();
		System.out.println("[mcopt] shade: HDR targets " + w + "x" + h + ", bloom " + bloomLevels.length + " levels");
	}

	/** The bloom pyramid for a w x h source (the HDR world, or the resolver's image); kept while the size stays. */
	private static void sizeBloom(int w, int h) {
		int n = ShadeConfig.BLOOM ? ShadeConfig.BLOOM_LEVELS : 0;
		boolean same = w == bloomWidth && h == bloomHeight;
		if (same && bloomLevels.length == n) return;
		// Changing tier at the same output size adds or removes only the tail of the pyramid.
		int keep = same ? Math.min(n, bloomLevels.length) : 0;
		for (int i = keep; i < bloomLevels.length; i++) retire(bloomLevels[i]);
		for (int i = Math.max(0, keep - 1); i < bloomAccum.length; i++) retire(bloomAccum[i]);
		bloomWidth = w;
		bloomHeight = h;
		bloomLevels = java.util.Arrays.copyOf(bloomLevels, n);
		bloomAccum = java.util.Arrays.copyOf(bloomAccum, n);
		int lw = w, lh = h;
		for (int i = 0; i < n; i++) {
			lw = Math.max(1, (lw + 1) / 2);
			lh = Math.max(1, (lh + 1) / 2);
			// (2.0.1 opt) RG11B10F (4 B/px lossless RGB HDR) + skip coarsest bloomAccum[n - 1] when n >= 3 (folded into bloomAccum[n - 2])
			if (i < keep - 1) continue;
			if (i >= keep) bloomLevels[i] = ShadeRender.texture(ShadeRender.RG11B10F, lw, lh, false, "mcopt shade: bloom L" + i);
			bloomAccum[i] = (i == 0 || (n >= 3 && i == n - 1)) ? 0 : ShadeRender.texture(ShadeRender.RG11B10F, lw, lh, false, "mcopt shade: bloom U" + i);
		}
		ShadeRender.resource(3, n > 1 ? bloomAccum[1] : 0);
	}

	/** Applied after TAA (history remains sharp), before bloom and tonemapping; before hand/HUD draws. */
	private static long motion(long scene, long depth, ShadeFrame f, ShadeLook look) {
		float strength = Live.f("mcopt.shade.motionBlur", 0f, 0f, 2f);
		// 1.2.7 (audit A2): a still camera blurs nothing (the shader returns its input there) but the pass still cost a full-screen
		// read and write, ~0.6-0.9 ms at 1440p: skipped, keeping its target for the next move
		mcopt.metal.shade.taa.ShadeTaa stillTaa = mcopt.metal.shade.taa.ShadeTaa.current();
		if (strength > 0f && stillTaa != null && stillTaa.still()) return scene;
		if (strength <= 0f || depth == 0 || motionFailed) {
			if (motionTarget != 0) { retired.add(new long[] {motionTarget, frame + 8}); motionTarget = 0; }
			return scene;
		}
		// (2.0.1 opt) CPU 8-corner frustum velocity check: skips full-screen motion blur pass when camera is effectively still/cut even without TAA
		float dt = look.dt();
		if (dt <= 0f || dt > 0.1f || look.snapped()) return scene;
		int w = ShadeRender.width(scene), h = ShadeRender.height(scene);
		MOTION_PREV_VP.translation(-f.prevJitterX, -f.prevJitterY, 0f).mul(f.prevViewProj);
		float velScale = strength / (120f * Math.max(dt, 0.001f));
		float nearZ = Math.min(0.5f, Math.max(f.proj.m32() * 2f - f.proj.m22(), 0.05f));
		boolean hasMotion = false;
		int cutCount = 0;
		for (int zi = 0; zi < 2 && !hasMotion; zi++) {
			float nz = zi == 0 ? 0f : nearZ;
			for (int yi = -1; yi <= 1 && !hasMotion; yi += 2) {
				for (int xi = -1; xi <= 1 && !hasMotion; xi += 2) {
					MOTION_W.set(xi, yi, nz, 1f).mul(f.invViewProj);
					MOTION_OLD.set(MOTION_W).mul(MOTION_PREV_VP);
					if (MOTION_OLD.w <= 1e-6f) {
						hasMotion = true;
						break;
					}
					float dx = (xi * 0.5f + 0.5f - f.jitterX * 0.5f) - (MOTION_OLD.x / MOTION_OLD.w * 0.5f + 0.5f);
					float dy = (yi * 0.5f + 0.5f - f.jitterY * 0.5f) - (MOTION_OLD.y / MOTION_OLD.w * 0.5f + 0.5f);
					float d2 = dx * dx + dy * dy;
					if (d2 > 0.0625f) {
						cutCount++;
					} else if ((float) Math.sqrt(d2) * velScale * w >= 0.5f) {
						hasMotion = true;
					}
				}
			}
		}
		if (!hasMotion && (cutCount == 0 || cutCount == 8)) return scene;
		try {
			if (psoMotion == 0) {
				long lib = ShadeRender.library(ShadeMsl.prelude() + ShadeMsl.resource("motion_blur.metal"));
				try { psoMotion = ShadeRender.pipeline(lib, "shade_motion_vs", "shade_motion_fs", ShadeRender.RG11B10F, 0); }
				finally { MetalBridge.release(lib); }
			}
			if (motionTarget == 0 || w != motionW || h != motionH || motionFormat != ShadeRender.RG11B10F) {
				if (motionTarget != 0) retired.add(new long[] {motionTarget, frame + 8});
				motionTarget = 0; // allocation failure must not retire the old texture twice
				motionTarget = ShadeRender.texture(ShadeRender.RG11B10F, w, h, false, "mcopt motion blur");
				motionW = w; motionH = h; motionFormat = ShadeRender.RG11B10F;
			}
			boolean resolved = scene != hdr[frame & 1];
			MOTION_PARAMS.clear();
			MOTION_PARAMS.putFloat(strength).putFloat(resolved ? 1f : (float)liveWidth/w)
				.putFloat(resolved ? 1f : (float)liveHeight/h).putFloat(resolved ? 1f : 0f)
				.putFloat(liveWidth).putFloat(liveHeight).putFloat(0f).putFloat(0f).flip();
			TMP2[0] = scene;
			TMP2[1] = depth;
			pass(psoMotion, motionTarget, ShadeRender.DONT_CARE, TMP2, MOTION_PARAMS, "mcopt shade: motion blur");
			return motionTarget;
		} catch (RuntimeException e) {
			motionFailed = true;
			System.out.println("[mcopt] shade: motion blur unavailable: " + e);
			return scene;
		}
	}

	/**
	 * (1.2.5) PR #6's full-scene HDR final passes, built the first time that mode draws instead of at startup: three more final-pass
	 * pipelines on the render thread while the world loads, for a mode that is off by default. A failure leaves the frame SDR.
	 */
	private static boolean fullHdrReady() {
		if (psoFinalHdr != 0) return true;
		if (fullHdrFailed || library == 0) return false;
		try {
			long t0 = System.nanoTime();
			long ctx = ShadeBindings.ctx();
			psoFinalHdrLean = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ctx, library, "shade_fs_vs", "shade_final_hdr_lean", ShadeRender.RGBA8, ShadeRender.RGBA16F);
			psoFinalHdrLean4 = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ctx, library, "shade_fs_vs", "shade_final_hdr_lean4", ShadeRender.RGBA8, ShadeRender.RGBA16F);
			if (psoFinalDims != 0) psoFinalHdrDims = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ctx, library, "shade_fs_vs", "shade_final_hdr_dims", ShadeRender.RGBA8, ShadeRender.RGBA16F);
			psoFinalHdr = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ctx, library, "shade_fs_vs", "shade_final_hdr", ShadeRender.RGBA8, ShadeRender.RGBA16F);
			System.out.println(String.format(java.util.Locale.ROOT, "[mcopt] shade: full-scene HDR final passes built (%.0f ms)", (System.nanoTime() - t0) / 1e6));
			return true;
		} catch (RuntimeException e) {
			fullHdrFailed = true;
			System.out.println("[mcopt] shade: full-scene HDR unavailable, SDR frame instead: " + e);
			return false;
		}
	}

	/**
	 * Whether the final passes that read the volumetric light from its froxels are there, for the outputs in use: built the first time
	 * mcopt.shade.vl.froxel asks for them, so nobody else pays for them. false: ShadeVl keeps its march.
	 */
	public static boolean froxelReady() {
		boolean sdr = psoFroxel == 0, xdr = psoFinalXdr != 0 && psoFroxelXdr == 0, hdr = psoFinalHdr != 0 && psoFroxelHdr == 0;
		if (froxelFailed || library == 0) return false;
		if (!sdr && !xdr && !hdr) return true;
		try {
			long ctx = ShadeBindings.ctx();
			if (sdr) {
				psoFroxelLean = ShadeRender.pipeline(library, "shade_fs_vs", "shade_final_lean_froxel", ShadeRender.RGBA8, 0);
				psoFroxel = ShadeRender.pipeline(library, "shade_fs_vs", "shade_final_froxel", ShadeRender.RGBA8, 0);
			}
			if (xdr) {
				psoFroxelXdrLean = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ctx, library, "shade_fs_vs", "shade_final_xdr_lean_froxel", ShadeRender.RGBA8, ShadeRender.RG11B10F);
				psoFroxelXdr = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ctx, library, "shade_fs_vs", "shade_final_xdr_froxel", ShadeRender.RGBA8, ShadeRender.RG11B10F);
			}
			if (hdr) {
				psoFroxelHdrLean = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ctx, library, "shade_fs_vs", "shade_final_hdr_lean_froxel", ShadeRender.RGBA8, ShadeRender.RGBA16F);
				psoFroxelHdr = mcopt.metal.shade.dims.ShadeXdr.pipeline2(ctx, library, "shade_fs_vs", "shade_final_hdr_froxel", ShadeRender.RGBA8, ShadeRender.RGBA16F);
			}
			return true;
		} catch (RuntimeException e) {
			froxelFailed = true;
			System.out.println("[mcopt] shade: volumetric light froxels unavailable, using the march: " + e);
			return false;
		}
	}

	static void retire(long t) {
		if (t != 0) retired.add(new long[] {t, frame + 4});
	}

	private static void releaseRetired() {
		retired.removeIf(r -> {
			if (r[1] > frame) return false;
			MetalBridge.release(r[0]);
			return true;
		});
	}

	// ---- the redirect ------------------------------------------------------------------------------------------------------
	private static MetalHooks.@Nullable Redirect redirect(RenderPassDescriptor d) {
		if (!world && ShadeEntity.HAND) return handRedirect(d);
		if (!world || mainColor == null) return null;
		if (mcopt.metal.shade.dims.DimsDebug.logging()) mcopt.metal.shade.dims.DimsDebug.pass(d, mainColor); // M3.3 dev
		// Distant Horizons: every one of its passes (also those drawing into its own targets: its far fade samples the main
		// colour) sees the display-referred image in main and composites there, as without shading
		String label = d.label().get();
		var colors = d.colorAttachments();
		boolean dhComposite = false;
		if (label != null && label.startsWith("distantHorizons:")) {
			// FT2 (ShadeDh.direct): DH's own passes draw into its own targets as they are; only its last copy into main (its
			// composite) is redirected into the HDR target like a world pass (the format adapter turns its display-referred
			// colours into radiance), so no bridge encodes the HDR image into main before and decodes it after
			boolean intoMain = colors.size() == 1 && colors.get(0) != null && colors.get(0).textureView().texture() == mainColor;
			boolean direct = ShadeDh.directFrame();
			// (the frame's pending clear of main, when no world pass took it before DH's first pass: the HDR target gets it, as
			// openBridge does; the backend would otherwise apply it to main itself at this pass, leaving last frame's image in the
			// HDR target where nothing else draws: the End's void showed the island of a scene before, ft2 shotsdh)
			// A direct composite into main consumes its own explicit or pending clear below, before the sky is drawn.
			if (direct && !bridgeOpen && !intoMain) applyPendingClear();
			if (!(intoMain && direct && !bridgeOpen)) {
				if (ShadeConfig.DH_BRIDGE && !bridgeOpen && !direct && !mcopt.metal.shade.dims.DimsDebug.noBridge()) openBridge();
				if (intoMain && bridgeOpen) dhDrew = true;
				// DH uses its own clip planes and later writes translucent depth. Capture linear opaque
				// depth with the colour, preserving its D32 attachment and the RGBA8 bed codes in both modes.
				if (ShadeAo.pending() && "distantHorizons:TerrainRenderer".equals(label) && ShadeDh.aoAvailable()
					&& !intoMain && d.depthAttachment() != null && colors.size() == 1 && colors.get(0) != null
					&& colors.get(0).textureView().baseMipLevel() == 0 && colors.get(0).clearValue().isEmpty()) {
					var t = colors.get(0).textureView().texture();
					if (MetalBridge.textureFormat(t) == ShadeRender.RGBA8 && t.getWidth(0) == liveWidth && t.getHeight(0) == liveHeight) {
						boolean first = !ShadeAo.dhAttached();
						long z = ShadeAo.captureDh(liveWidth, liveHeight);
						if (z != 0) return MetalHooks.Redirect.formats(new long[] {MetalBridge.viewHandle(colors.get(0).textureView()), z},
							new float[][] {MetalBridge.takePendingColorClear(encoder, t), first ? new float[4] : null},
							liveWidth, liveHeight, new int[] {ShadeRender.RGBA8, ShadeAo.dhFormat()});
					}
				}
				// (FT2.8, audit idx 112) DH's far fade and its copy into its own target draw one full-screen triangle that writes
				// every pixel (no blend; dh_far_fade.fs / dh_copy.fs without MCOPT_HDR): their colour isn't loaded first
				if (direct && DH_NO_LOAD && !intoMain && colors.size() == 1 && colors.get(0) != null && colors.get(0).clearValue().isEmpty()
					&& colors.get(0).textureView().baseMipLevel() == 0
					&& ("distantHorizons:DhFarFadeRenderer".equals(label) || "distantHorizons:CopyRenderer".equals(label))) {
					var t = colors.get(0).textureView().texture();
					// (a pending clear of it is moot too; left pending, the backend would flush it as a pass of its own)
					MetalBridge.takePendingColorClear(encoder, t);
					return new MetalHooks.Redirect(new long[] {MetalBridge.textureHandle(t)}, new float[][] {MetalBridge.DONT_CARE}, t.getWidth(0),
						t.getHeight(0), 0, MetalHooks.Redirect.NO_CLEAR, null, null);
				}
				return null;
			}
			dhDrew = true;
			mcopt.metal.shade.dims.DimsDebug.note("DH composite straight into the HDR target");
			dhComposite = true;
		}
		if (colors.size() != 1 || colors.get(0) == null) return null;
		var attachment = colors.get(0);
		if (attachment.textureView().texture() != mainColor || attachment.textureView().baseMipLevel() != 0) return null;
		if (bridgeOpen) closeBridge();
		float[] clear = null;
		Optional<Vector4fc> explicit = attachment.clearValue();
		if (explicit.isPresent()) {
			Vector4fc c = explicit.get();
			clear = new float[] {c.x(), c.y(), c.z(), c.w()};
			MetalBridge.takePendingColorClear(encoder, mainColor);
		} else {
			clear = MetalBridge.takePendingColorClear(encoder, mainColor);
		}
		if (endSkyPending) {
			// A normal Sky pass already draws end_sky.fs. Otherwise fold the clear into the background and LOAD it
			// for the first world draw. The world's depth clear is still owned by the game.
			if ("Sky".equals(label)) endSkyPending = false;
			else {
				drawEndSky();
				clear = null;
			}
		}
		float[][] clears = null;
		if (clear != null) {
			float[] h = ShadeFrameUpdater.LOOK.ldrToHdr(clear[0], clear[1], clear[2]);
			clears = new float[][] {{h[0], h[1], h[2], clear[3]}};
		}
		// M3.1: this frame's lean tag (ShadeLean) selects the Sodium terrain's variant without the module code it can't use
		int sceneFormat = ShadeConfig.HDR_FORMAT | ShadeLean.tag() << ShadeMsl.LEAN_SHIFT;
		boolean capture = ShadeExperimental.PTGI && ShadePixelGi.needsResolve(); // (experimental path-traced GI: its guide attachments)
		int[] formats = capture ? ShadePixelGi.formats(sceneFormat) : new int[] {sceneFormat};
		long[] targets = capture ? ShadePixelGi.targets(hdr[frame & 1]) : new long[] {hdr[frame & 1]};
		// Both particle pipelines draw in Main (Solid for the opaque ones with OIT). Sky or the direct DH
		// composite can share its encoder: clear the mask there so Main can load it without a pass break.
		boolean merge = dhComposite && worldDepth != null && DH_MERGE_MAIN;
		if (maskParticles && (merge || "Sky".equals(label) || "Main".equals(label) || "Solid".equals(label))) {
			int slot = targets.length;
			formats = ShadeMsl.withParticleMask(formats);
			targets = java.util.Arrays.copyOf(targets, slot + 1);
			if (particleMask == 0) {
				int i = frame & 1;
				if (particles[i] == 0) particles[i] = ShadeRender.texture(ShadeRender.R8, width, height, false, "mcopt shade: particles " + i);
				particleMask = particles[i];
				clears = clears == null ? new float[slot + 1][] : java.util.Arrays.copyOf(clears, slot + 1);
				clears[slot] = new float[4];
			}
			targets[slot] = particleMask;
		}
		if (clears != null && clears.length != targets.length) clears = java.util.Arrays.copyOf(clears, targets.length);
		// (FT2.8, audit idx 110) DH's composite (no depth test, no depth write: its own depth is a dummy) on the world's depth,
		// loaded: the game's 'Main' pass right after it then continues the same encoder instead of storing the HDR target and
		// loading it again (and the dummy depth's load + store). mcopt.shade.dh.mergeMain=false: on its own depth, as FT2.7
		if (merge)
			return new MetalHooks.Redirect(targets, clears, width, height, MetalBridge.textureHandle(worldDepth),
				MetalHooks.Redirect.NO_CLEAR, null, formats);
		return MetalHooks.Redirect.formats(targets, clears, width, height, formats);
	}

	/**
	 * M3: the first-person hand ("Item in hand", after the final pass, into the display-referred RGBA8 main target) draws
	 * through tagged variants of its pipelines (ShadeEntity.HAND_FORMAT): lit by the shade model and tone-mapped like the
	 * world, instead of vanilla's two cardinal lights.
	 */
	private static MetalHooks.@Nullable Redirect handRedirect(RenderPassDescriptor d) {
		String label = d.label().get();
		if (pendingOut != null && !"Item in hand".equals(label)) afterHandItem(); // (anything else drawn before the chain ran: the chain first)
		if (!"Item in hand".equals(label)) return null;
		var colors = d.colorAttachments();
		if (colors.size() != 1 || colors.get(0) == null || colors.get(0).clearValue().isPresent()) {
			afterHandItem();
			return null;
		}
		var texture = colors.get(0).textureView().texture();
		if (pendingOut != null) {
			// (mcopt.shade.handInScene) into the scene's copy on the hand's own depth, which must have the copy's size
			var depthAttachment = d.depthAttachment();
			GpuTexture hd = depthAttachment == null ? null : depthAttachment.textureView().texture();
			if (hd != null && hd.getWidth(0) == handSceneWidth && hd.getHeight(0) == handSceneHeight && colors.get(0).textureView().baseMipLevel() == 0) {
				double clear = MetalBridge.pendingDepthClear(hd);
				if (!Double.isNaN(clear)) handDepthClear = (float) clear;
				else if (!handDrawn) handDepthClear = 0f; // (the game clears it to 0 right before)
				handDepth = hd;
				handDrawn = true;
				return MetalHooks.Redirect.formats(new long[] {handScene}, null, handSceneWidth, handSceneHeight, new int[] {ShadeEntity.handSceneFormat(handColorFormat)});
			}
			afterHandItem();
		}
		if (colors.get(0).textureView().baseMipLevel() != 0 || MetalBridge.textureFormat(texture) != ShadeRender.RGBA8) return null;
		float[] clear = MetalBridge.takePendingColorClear(encoder, texture);
		return MetalHooks.Redirect.formats(new long[] {MetalBridge.textureHandle(texture)}, clear == null ? null : new float[][] {clear}, texture.getWidth(0),
			texture.getHeight(0), new int[] {ShadeEntity.HAND_FORMAT});
	}

	/** The first HDR colour write replaces the consumed clear across the whole target, before any geometry or DH sampling. */
	private static void drawEndSky() {
		endSkyPending = false;
		pass(psoEndSky, hdr[frame & 1], ShadeRender.DONT_CARE, null, null, "mcopt shade: End sky");
		mcopt.metal.shade.dims.DimsDebug.note("End sky into HDR");
	}

	private static void openBridge() {
		bridgeOpen = true;
		bridgeUsed = true;
		long main = MetalBridge.textureHandle(mainColor);
		mcopt.metal.shade.dims.DimsDebug.note("bridge encode (HDR -> main)");
		applyPendingClear();
		pass(psoEncode, main, ShadeRender.DONT_CARE, new long[] {hdr[frame & 1]}, null, "mcopt shade: DH bridge encode");
	}

	/**
	 * Main's pending clear, if no world pass took it yet this frame, applied to the HDR target instead (Distant Horizons' first
	 * pass, bridge or FT2's direct composite).
	 */
	private static void applyPendingClear() {
		float[] clear = MetalBridge.takePendingColorClear(encoder, mainColor);
		if (endSkyPending) {
			drawEndSky();
			return;
		}
		// M3.3 (mcopt.shade.dhClear, live, default true; false = M3.2): when no world pass drew into main before Distant
		// Horizons' first one (no sky pass: the Nether, the End's dragon fight, under water / lava / powder snow, blindness),
		// the frame's clear of main is still pending and the HDR target still holds the last frame: apply the clear there
		// first, as the redirect does for the first world pass. Without it DH's TAA + sharpen re-processed last frame's image
		// every frame where nothing else draws (the End + DH grey checkerboard / coloured noise, SKYDIMS.md 6.6 and M3.3).
		if (clear != null && mcopt.metal.shade.dims.DimsDebug.dhClear()) {
			float[] h = ShadeFrameUpdater.LOOK.ldrToHdr(clear[0], clear[1], clear[2]);
			MetalBridge.renderBegin(enc, new long[] {hdr[frame & 1]}, new float[][] {{h[0], h[1], h[2], clear[3]}}, 0, false, 0f, width, height);
			mcopt.metal.shade.dims.DimsDebug.note("main's pending clear applied to the HDR target");
		}
	}

	private static void closeBridge() {
		bridgeOpen = false;
		long main = MetalBridge.textureHandle(mainColor);
		mcopt.metal.shade.dims.DimsDebug.note("bridge decode (main -> HDR)");
		pass(psoDecode, hdr[frame & 1], ShadeRender.LOAD, new long[] {main}, null, "mcopt shade: DH bridge decode");
	}

	/** Once terrain has selected its live stage and beginWorld has set up the depth attachment. */
	static void beginAo(boolean reader) {
		// ShadePixelGi.begin has now decided whether the resolve will replace raster ambient. A traced
		// frame drops the entire history, even outside the traced volume. The GI stage also has no reader.
		boolean traced = ShadeExperimental.PTGI && ShadePixelGi.active();
		boolean active = reader && !traced && world && worldDepth != null;
		ShadeAo.begin(active, prevWritten, width, height, ShadeFrameUpdater.FRAME);
	}

	public static void dhOpaqueDraw() {
		ShadeAo.dhOpaqueDraw();
	}

	public static void beforeSolid() {
		if (ShadeAo.pending()) ShadeAo.checkSource();
	}

	/** LevelRenderer.executeSolid RETURN. The main depth is still opaque here, before water writes it. */
	public static void opaqueAo() {
		if (!world || !ShadeAo.pending() || bridgeOpen || worldDepth == null) return;
		ShadeAo.render(encoder, enc, MetalBridge.textureHandle(worldDepth), width, height, liveWidth, liveHeight, ShadeFrameUpdater.FRAME);
	}

	/** Opaque terrain and opaque features are complete. Water's scene copy, translucents, and particles
	 * can now draw over the GI-lit background. Keep the late resolve for diagnostics or a different world pass.
	 */
	public static void afterOpaque() {
		if (!ShadeExperimental.PTGI || !ShadePixelGi.needsResolve() || !world || bridgeOpen || worldDepth == null || ShadePixelGi.debug() != 0
			|| !Live.b("mcopt.shade.ptgi.opaqueResolve", true)) return;
		Context c = new Context(enc, encoder, hdr[frame & 1], 0, MetalBridge.textureHandle(worldDepth), liveWidth, liveHeight,
			ShadeConfig.HDR_FORMAT, ShadeFrameUpdater.FRAME, ShadeFrameUpdater.LOOK, width, height);
		ShadePixelGi.resolve(c, true);
	}

	// ---- before the hand: hooks, bloom, exposure, tone map ---------------------------------------------------------------
	/** GameRenderer.render3dHud HEAD (and FogRenderer.endFrame as a fallback): ends the world phase and tone-maps into main. */
	static void beforeHand(RenderTarget main) {
		afterHandItem(); // (mcopt.shade.handInScene: a frame whose hand pass never came, at the GUI's start)
		if (!world) return;
		world = false;
		if (bridgeOpen) closeBridge();
		if (dhDrew && (!loggedDh || loggedBridge != bridgeUsed)) {
			loggedDh = true;
			loggedBridge = bridgeUsed;
			System.out.println("[mcopt] shade: Distant Horizons composite " + (bridgeUsed ? "through the HDR bridge" : "directly into HDR"));
		}
		mcopt.metal.shade.dims.DimsDebug.endFrame(); // M3.3 dev
		// M3: this frame's entity draws -> the next frame's near shadow cascade
		if (mcopt.metal.shade.shadow.EntityCasters.ON) mcopt.metal.shade.shadow.EntityCasters.commit(enc);
		if (mainColor == null) return;
		long scene = hdr[frame & 1], prev = prevWritten && hdr[0] != hdr[1] ? hdr[(frame + 1) & 1] : 0;
		prevWritten = true;
		ShadeRender.resource(2, scene);
		GpuTexture depthTexture = worldDepth != null ? worldDepth : main.getDepthTexture();
		long depth = 0;
		if (depthTexture != null) {
			MetalBridge.flushClear(encoder, depthTexture);
			depth = MetalBridge.textureHandle(depthTexture);
		}
		ShadeFrame f = ShadeFrameUpdater.FRAME;
		ShadeLook look = ShadeFrameUpdater.LOOK;
		Ordered[] hooks = beforeSnapshot;
		boolean giResolve = ShadeExperimental.PTGI && ShadePixelGi.needsResolve();
		if (hooks.length > 0 || giResolve) {
			Context c = new Context(enc, encoder, scene, prev, depth, liveWidth, liveHeight, ShadeConfig.HDR_FORMAT, f, look, width, height);
			if (giResolve) ShadePixelGi.resolve(c, false);
			for (Ordered o : hooks) {
				try {
					o.hook.run(c);
				} catch (RuntimeException e) {
					System.out.println("[mcopt] shade: post hook failed: " + e);
				}
			}
		}
		// the image bloom starts from: this frame's internal-resolution HDR world (its live sub-rect), also under TAAU
		// (bible E19: bloom L0 before the upscale, a 0.45x read instead of the output-size history)
		long bloomSource = scene;
		float srcU = (float) liveWidth / width, srcV = (float) liveHeight / height;
		GpuTexture out = mainColor;
		mcopt.metal.shade.taa.ShadeTaa taa = taa();
		float sharpen = 0f;
		if (taa != null && depth != 0) {
			// TAAU (E18): the jittered internal-resolution world + last frame's history -> this frame's output-size history,
			// which the final pass tone-maps (sharpened) into the game's real main target, before the hand
			// Keep the shared pass layout. After the last particle, resolve one more frame with the
			// cleared mask so the previous footprint still breaks holds. Then both gathers are zero.
			boolean empty = particleMask != 0 && !particleBound && !previousParticleBound && Live.b("mcopt.shade.taa.costCut1", true);
			scene = taa.resolveHdr(scene, depth, empty ? 0 : particleMask);
			previousParticleBound = particleBound && particleMask != 0;
			out = taa.outputTarget().getColorTexture();
			sharpen = mcopt.metal.shade.taa.TaaConfig.sharpen(taa.scale());
		} else {
			Resolver r = resolver;
			if (r != null) {
				try {
					long resolved = r.resolve(new Context(enc, encoder, scene, prev, depth, liveWidth, liveHeight, ShadeConfig.HDR_FORMAT, f, look, width, height));
					if (resolved != 0) {
						scene = resolved;
						bloomSource = resolved;
						srcU = srcV = 1f;
					}
				} catch (RuntimeException e) {
					System.out.println("[mcopt] shade: resolver failed: " + e);
				}
			}
		}
		if (out == null) return;
		long taaDepthTex = taa != null && depth != 0 ? taa.historyDepth() : 0;
		// Motion blur keeps the input allocation and live sub-rect. Only a resolve or a new tightly sized output fills it.
		boolean resolvedScene = scene != hdr[frame & 1];
		long blurred = motion(scene, depth, f, look);
		if (blurred != scene) {
			scene = bloomSource = blurred;
			if (resolvedScene) srcU = srcV = 1f;
		}
		long dofed = ShadeDof.apply(enc, scene, depth, taaDepthTex, liveWidth, liveHeight, resolvedScene, frame);
		if (dofed != scene) {
			scene = bloomSource = dofed;
			resolvedScene = true;
			srcU = srcV = 1f;
		}
		// (mcopt.shade.fx.*, off by default) hurt, low health, water and fire on the screen; nothing encoded when idle
		long affected = ShadeFx.apply(enc, scene, liveWidth, liveHeight, resolvedScene, frame);
		if (affected != scene) {
			scene = bloomSource = affected;
			srcU = srcV = 1f;
		}
		// (fantasy style) post-resolve filters: the painterly brush paints the finished frame (0 when it is off: nothing encoded)
		if (!POST_RESOLVE.isEmpty()) {
			Context pc = new Context(enc, encoder, scene, prev, depth, liveWidth, liveHeight, ShadeConfig.HDR_FORMAT, f, look, width, height);
			for (PostFilter pf : List.copyOf(POST_RESOLVE)) {
				try {
					long filtered = pf.filter(pc, scene);
					if (filtered != 0 && filtered != scene) {
						scene = bloomSource = filtered;
						srcU = srcV = 1f;
					}
				} catch (RuntimeException e) {
					System.out.println("[mcopt] shade: post filter failed: " + e);
				}
			}
		}
		// (mcopt.shade.handInScene) the hand draws into a copy of this image before bloom and the tone map: the rest of
		// the chain waits for it (afterHandItem). Only under TAA at the window's size: the hand then has the window's depth
		// to itself, the world's stays as the final pass reads it, and the TAA history never sees the hand.
		// Not in a frame where the game draws no first-person hand (handDrawnThisFrame: a third-person view, F1, sleeping,
		// spectator): the frame is then the one without the key. Not with depth of field blurring the hand under the XDR output
		// either: that blur (ShadeDof.afterHand) changes main's colours only, and the hand's highlights above white would stay
		// sharp. (The output, not this frame's XDR pass: that one comes and goes with what is hot on screen and in menus.)
		if (ShadeEntity.inScene() && taa != null && depth != 0 && !taa.outputScaled() && ShadeRender.width(scene) == out.getWidth(0)
			&& ShadeRender.height(scene) == out.getHeight(0) && handDrawnThisFrame()
			&& !(ShadeDof.blursHand() && psoFinalXdr != 0 && mcopt.metal.shade.dims.ShadeXdr.active()) && handSceneReady(ShadeNative.textureFormat(scene))) {
			int sw = ShadeRender.width(scene), sh = ShadeRender.height(scene);
			if (handScene == 0 || sw != handSceneWidth || sh != handSceneHeight) {
				retire(handScene);
				retire(handDepthFix);
				handScene = handDepthFix = 0;
				handSceneWidth = sw;
				handSceneHeight = sh;
				handScene = ShadeRender.texture(handColorFormat, sw, sh, false, "mcopt shade: hand in scene");
			}
			// Copy the last filter result, including ShadeFx, never the earlier TAA history or the internal bloom source.
			TMP1[0] = scene;
			passPlain(psoHandCopy, handScene, ShadeRender.DONT_CARE, TMP1, null, false, "mcopt shade: hand in scene, copy");
			pendingOut = out;
			pendingTaa = taa;
			pendingDepth = depth;
			pendingTaaDepth = taaDepthTex;
			pendingSharpen = sharpen;
			pendingFrame = f;
			handDrawn = false;
			return;
		}
		// the setting went off (by hand, or path tracing was switched off or lowered: ShadeEntity.handAuto): its targets go
		if (handScene != 0 && !ShadeEntity.inScene()) {
			retire(handScene);
			retire(handDepthFix);
			handScene = handDepthFix = 0;
		}
		finish(scene, bloomSource, srcU, srcV, out, taa, depth, taaDepthTex, sharpen, f);
	}

	/** The chain after the hand, waiting for it (mcopt.shade.handInScene): its output while one is pending, and the rest of it. */
	private static @Nullable GpuTexture pendingOut;
	private static mcopt.metal.shade.taa.@Nullable ShadeTaa pendingTaa;
	private static @Nullable ShadeFrame pendingFrame;
	private static long pendingDepth, pendingTaaDepth;
	private static float pendingSharpen;
	private static long psoHandCopy, psoHandDepth, handScene, handDepthFix;
	/**
	 * The final pass's variants that read the hand's depth themselves (shade_post.metal SHADE_HAND_DEPTH), in place of the
	 * depth fix-up pass, by the pipeline they stand in for; their library, built the first time the key is on.
	 */
	private static final java.util.Map<Long, Long> HAND_FINALS = new java.util.HashMap<>();
	private static long handFinalLibrary, handFinalDepth;
	private static boolean handFinalFailed;
	private static final ByteBuffer HAND_FINAL_PARAMS = ByteBuffer.allocateDirect(params.capacity() + 16).order(ByteOrder.LITTLE_ENDIAN);
	private static final long[] TMP8 = new long[8];
	private static int handSceneWidth, handSceneHeight, handColorFormat;
	private static boolean handSceneFailed, handDrawn;
	private static @Nullable GpuTexture handDepth;
	private static float handDepthClear;
	private static final ByteBuffer HAND_PARAMS = ByteBuffer.allocateDirect(16).order(ByteOrder.LITTLE_ENDIAN);

	/**
	 * Whether GameRenderer.renderItemInHand draws the first-person hand this frame: its own test, on the render state it reads
	 * (extracted before the level renders): not a panorama, a player, a first-person camera, the camera's entity not asleep,
	 * the HUD shown (F1) and not in spectator mode. Read at render3dHud's call, right before the hand pass.
	 */
	private static boolean handDrawnThisFrame() {
		Minecraft mc = Minecraft.getInstance();
		var state = mc.gameRenderer.gameRenderState();
		var camera = state.levelRenderState.cameraRenderState;
		return camera != null && !camera.isPanoramicMode && state.levelRenderState.playerRenderState.hasPlayer
			&& state.optionsRenderState.cameraType.isFirstPerson() && (camera.entityRenderState == null || !camera.entityRenderState.isSleeping)
			&& !state.guiRenderState.isHudHidden && mc.gameMode != null && mc.gameMode.getPlayerMode() != net.minecraft.world.level.GameType.SPECTATOR;
	}

	/** The hand's two passes, built the first time the hand is in the scene. */
	private static boolean handSceneReady(int format) {
		if (ShadeEntity.handSceneFormat(format) == 0) return false;
		if (format != handColorFormat) {
			// The final filter's actual texture determines both the destination and the pipeline's attachment.
			retire(handScene);
			retire(psoHandCopy);
			handScene = psoHandCopy = 0;
			handColorFormat = format;
			handSceneFailed = false;
		}
		if (psoHandCopy != 0) return true;
		if (handSceneFailed) return false;
		try {
			long lib = ShadeRender.library(ShadeMsl.prelude() + ShadeMsl.resource("shade_hand_scene.metal"));
			try {
				if (psoHandDepth == 0) psoHandDepth = ShadeRender.pipeline(lib, "shade_hand_vs", "shade_hand_depth", ShadeRender.RGBA16F, 0);
				psoHandCopy = ShadeRender.pipeline(lib, "shade_hand_vs", "shade_hand_copy", format, 0);
			} finally {
				MetalBridge.release(lib);
			}
			System.out.println("[mcopt] shade: the hand draws into the HDR scene (" + ShadeEntity.SCENE_KEY + ")");
			return true;
		} catch (RuntimeException e) {
			handSceneFailed = true;
			psoHandCopy = 0;
			System.out.println("[mcopt] shade: hand in scene unavailable: " + e);
			return false;
		}
	}

	/**
	 * GameRenderer.render3dHud after renderItemInHand (and render3dHud's end and the GUI's start as fallbacks): the hand is in
	 * the scene's copy, so bloom, the exposure meter, the final pass and the XDR output take it like the world.
	 */
	static void afterHandItem() {
		GpuTexture out = pendingOut;
		ShadeFrame f = pendingFrame;
		if (out == null || f == null) return;
		pendingOut = null;
		pendingFrame = null;
		long taaDepth = pendingTaaDepth;
		GpuTexture hd = handDepth;
		handDepth = null;
		if (handDrawn && hd != null && taaDepth != 0) {
			// the hand's pixels at their own depth for the final pass's haze, fog glow and volumetric light: read by the final
			// pass itself (handFinal), or, with mcopt.shade.handInScene.depthPass (live, default false: the first form,
			// for comparison), written into a copy of the TAA depth first (shade_hand_depth)
			MetalBridge.flushClear(encoder, hd);
			HAND_PARAMS.clear();
			HAND_PARAMS.putFloat(handDepthClear).putFloat(Live.f("mcopt.shade.handInScene.depth", 0.5f, 0.05f, 4f)).putFloat(0f).putFloat(0f).flip();
			if (!Live.b(ShadeEntity.SCENE_KEY + ".depthPass", false) && handFinalReady()) {
				handFinalDepth = MetalBridge.textureHandle(hd);
			} else if (psoHandDepth != 0) {
				if (handDepthFix == 0) handDepthFix = ShadeRender.texture(ShadeRender.RGBA16F, handSceneWidth, handSceneHeight, false, "mcopt shade: hand in scene, depth");
				TMP2[0] = taaDepth;
				TMP2[1] = MetalBridge.textureHandle(hd);
				passPlain(psoHandDepth, handDepthFix, ShadeRender.DONT_CARE, TMP2, HAND_PARAMS, false, "mcopt shade: hand in scene, depth");
				taaDepth = handDepthFix;
			}
		}
		handDrawn = false;
		try {
			finish(handScene, handScene, 1f, 1f, out, pendingTaa, pendingDepth, taaDepth, pendingSharpen, f);
		} finally {
			handFinalDepth = 0;
		}
	}

	/** The final pass's library with SHADE_HAND_DEPTH, built the first time the hand's depth goes to the final pass. */
	private static boolean handFinalReady() {
		if (handFinalLibrary != 0) return true;
		if (handFinalFailed) return false;
		try {
			handFinalLibrary = ShadeRender.library("#define SHADE_HAND_DEPTH\n" + ShadeMsl.post());
			return true;
		} catch (RuntimeException e) {
			handFinalFailed = true;
			System.out.println("[mcopt] shade: hand in scene, final pass with the hand's depth unavailable: " + e);
			return false;
		}
	}

	/** The final pass's variant with the hand's depth (SHADE_HAND_DEPTH) for the pipeline base, built when first drawn; 0 if none. */
	private static long handFinal(long base) {
		Long have = HAND_FINALS.get(base);
		if (have != null) return have;
		String name = base == psoFinal ? "shade_final" : base == psoFinalLean ? "shade_final_lean" : base == psoFinalDims ? "shade_final_dims"
			: base == psoFinalLean4 ? "shade_final_lean4" : base == psoFroxel ? "shade_final_froxel" : base == psoFroxelLean ? "shade_final_lean_froxel"
			: base == psoFinalXdr ? "shade_final_xdr" : base == psoFinalXdrLean ? "shade_final_xdr_lean" : base == psoFinalXdrDims ? "shade_final_xdr_dims"
			: base == psoFinalXdrLean4 ? "shade_final_xdr_lean4" : base == psoFroxelXdr ? "shade_final_xdr_froxel" : base == psoFroxelXdrLean ? "shade_final_xdr_lean_froxel"
			: base == psoFinalHdr ? "shade_final_hdr" : base == psoFinalHdrLean ? "shade_final_hdr_lean" : base == psoFinalHdrDims ? "shade_final_hdr_dims"
			: base == psoFinalHdrLean4 ? "shade_final_hdr_lean4" : base == psoFroxelHdr ? "shade_final_hdr_froxel" : base == psoFroxelHdrLean ? "shade_final_hdr_lean_froxel" : null;
		long pso = 0;
		if (name != null && base != 0 && handFinalLibrary != 0) {
			try {
				pso = !name.contains("xdr") && !name.contains("hdr") ? ShadeRender.pipeline(handFinalLibrary, "shade_fs_vs", name, ShadeRender.RGBA8, 0)
					: mcopt.metal.shade.dims.ShadeXdr.pipeline2(ShadeBindings.ctx(), handFinalLibrary, "shade_fs_vs", name, ShadeRender.RGBA8,
						name.contains("hdr") ? ShadeRender.RGBA16F : ShadeRender.RG11B10F);
			} catch (RuntimeException e) {
				System.out.println("[mcopt] shade: hand in scene, " + name + " with the hand's depth unavailable: " + e);
				pso = 0;
			}
		}
		HAND_FINALS.put(base, pso);
		return pso;
	}

	/**
	 * In the final pass: its pipeline, textures and parameters with the hand's depth (handFinalDepth, this frame's) when it has
	 * a variant for it; the textures and parameters to use are left in handFinalTextures and handFinalParams.
	 */
	private static long handFinalPass(long pso, long[] textures, ByteBuffer p) {
		handFinalTextures = textures;
		handFinalParams = p;
		if (handFinalDepth == 0) return pso;
		long hp = handFinal(pso);
		if (hp == 0) return pso;
		System.arraycopy(textures, 0, TMP8, 0, 7);
		TMP8[7] = handFinalDepth;
		HAND_FINAL_PARAMS.clear();
		HAND_FINAL_PARAMS.put(p.duplicate());
		HAND_FINAL_PARAMS.put(HAND_PARAMS.duplicate());
		HAND_FINAL_PARAMS.flip();
		handFinalTextures = TMP8;
		handFinalParams = HAND_FINAL_PARAMS;
		return hp;
	}

	private static long[] handFinalTextures = TMP7;
	private static ByteBuffer handFinalParams = params;

	private static void finish(long scene, long bloomSource, float srcU, float srcV, GpuTexture out, mcopt.metal.shade.taa.@Nullable ShadeTaa taa,
		long depth, long taaDepthTex, float sharpen, ShadeFrame f) {
		// the bloom pyramid follows the output image (constant under dynamic resolution)
		if (scene != hdr[frame & 1]) sizeBloom(ShadeRender.width(scene), ShadeRender.height(scene));
		else sizeBloom(width, height);
		float bloomNorm = 0f, w0 = 0f;
		int n = bloomLevels.length;
		// (FT2.7, audit idx 51) the glow as a share of the screen, not in pixels: the look was tuned at 1964 rows (Retina), and each
		// level's texel is 2^(i+1) output pixels, so at the 1080 output (Gael's monitor, "Salida") the glow was ~1.8x wider = more veil.
		// Below 1964 rows: the pyramid stops round(shift) levels sooner and the weights move up by the fractional shift (octaves);
		// at native the same image (mcopt.shade.bloomScale, live; 0 = the width in pixels, FT2.6)
		float bloomShift = n > 0 && mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.bloomScale", 1f) > 0.5f
			? Math.max(0f, (float) (Math.log(1964.0 / Math.max(bloomHeight, 1)) / Math.log(2.0))) : 0f;
		if (n > 4) n = Math.clamp(n - Math.round(bloomShift), 4, n);
		if (n > 0) {
			downParams.clear();
			downParams.putFloat(srcU).putFloat(srcV).putFloat(mcopt.metal.shade.dims.ShadeXdr.hotThreshold()).putFloat(0f).flip(); // z: M3.3 XDR skip
			TMP1[0] = bloomSource;
			passPlain(psoDown0, bloomLevels[0], ShadeRender.DONT_CARE, TMP1, downParams, true, "mcopt shade: bloom down 0");
			for (int i = 1; i < n; i++) {
				TMP1[0] = bloomLevels[i - 1];
				passPlain(psoDown, bloomLevels[i], ShadeRender.DONT_CARE, TMP1, null, false, "mcopt shade: bloom down");
			}
			// (FT2.8, audit idx 45) the exposure histogram of bloom level 2 is dispatched after the final pass, next to the exposure
			// kernel: here, mid-chain, its ShadeGpu writes made the bloom up passes and the final pass (which bind ShadeGpu) wait for it
			if (ShadeConfig.AUTO_EXPOSURE && n > 2 && (!ShadeExperimental.PTGI || !ShadePixelGi.active() || ShadePixelGi.debug() == 0)) histogramSource = bloomLevels[2];
			float spectrum = ShadeSettings.look() == 1 ? 0.9f : ShadeSettings.look() == 2 ? 0.3f : Realistic.style() ? 0.2f : 0.6f;
			float sum = 0f;
			// U_i = w_i L_i + tent(U_i+1) down to U_1; level 0 (half size) is added in the final pass (w0 L0 + bilinear U1):
			// one half-size pass less, the biggest one. (2.0.1 opt) For n >= 3 also fold coarsest level (i = n - 1) straight
			// into i = n - 2 as coarser = bloomLevels[n - 1] with weight wLast (drops 1 bloom_up pass + 1 texture).
			// (fantasy style) The magic bloom's strength: the chromatic dispersion, the hue-shifted octaves and the starburst
			// streaks (shade_post.metal shade_bloom_up). 0 with another style: the bloom is then exactly as released.
			float magicBloom = mcopt.metal.shade.Fantasy.style()
				? mcopt.metal.shade.Fantasy.pct("bloomDispersion", 0.5f, 0f, 1f) : 0f;
			if (n >= 3) {
				float wLast = (float) Math.pow(n + bloomShift, spectrum);
				sum += wLast;
				for (int i = n - 2; i >= 1; i--) {
					float w = (float) Math.pow(i + 1 + bloomShift, spectrum);
					sum += w;
					params.clear();
					// z: this octave's index (1 = the first up pass: the outer octaves are the wider ones), w: the magic's strength
					params.putFloat(w).putFloat(i == n - 2 ? wLast : 1f).putFloat(n - 1 - i).putFloat(magicBloom).flip();
					TMP2[0] = bloomLevels[i];
					TMP2[1] = i == n - 2 ? bloomLevels[n - 1] : bloomAccum[i + 1];
					passPlain(psoUp, bloomAccum[i], ShadeRender.DONT_CARE, TMP2, params, false, "mcopt shade: bloom up");
				}
			} else {
				for (int i = n - 1; i >= 1; i--) {
					float w = (float) Math.pow(i + 1 + bloomShift, spectrum);
					sum += w;
					params.clear();
					params.putFloat(w).putFloat(i == n - 1 ? 0f : 1f).putFloat(n - i).putFloat(magicBloom).flip();
					TMP2[0] = bloomLevels[i];
					TMP2[1] = i == n - 1 ? bloomLevels[i] : bloomAccum[i + 1];
					passPlain(psoUp, bloomAccum[i], ShadeRender.DONT_CARE, TMP2, params, false, "mcopt shade: bloom up");
				}
			}
			w0 = (float) Math.pow(1 + bloomShift, spectrum);
			sum += w0;
			bloomNorm = 1f / sum;
		}
		params.clear();
		boolean vl = vlLight != 0 && vlDist != 0;
		// q: x bloom level 0's weight, y the volumetric light's upsample mode, z its depth tolerance scale (2026-10-09, live:
		// mcopt.shade.vl.upMode / upTol, shade_post.metal shadeVlUpsample), w the knee of the light it adds (exposed luminance;
		// 0 = linear: mcopt.shade.vl.knee, live)
		float upMode = mcopt.metal.shade.vl.VlConfig.look("mcopt.shade.vl.upMode", 1f, 0f);
		params.putFloat(bloomNorm).putFloat(n > 1 ? 1f : 0f).putFloat(frame & 0xffff).putFloat(f.debug).putFloat(w0)
			// (2026-10-09 default: mode 1 with 1.6x the tolerance: no dots where the shafts cross leaves; FT2.1: 0, 1)
			.putFloat(upMode).putFloat(mcopt.metal.shade.vl.VlConfig.look("mcopt.shade.vl.upTol", 1.6f, 1f))
			// (knee 0.4: the brightest glow toward a low sun, the lit air in front of backlit leaves, no longer washes them out
			// to beige; the shafts stay below it: veil4 i4, notes/godrays-veil-2026-10-09)
			.putFloat(vl && vlAirFloor > 0f ? 0f : mcopt.metal.shade.vl.VlConfig.look("mcopt.shade.vl.knee", 0.4f, 0f));
		// (v.x 2, FT2.8 audit idx 2: the light is the VL history itself, a = its distance: the medium's transmittance is 1)
		params.putFloat(vl ? (vlLight == vlDist ? 2f : 1f) : 0f).putFloat(vlMaxDist).putFloat(vlScaleU).putFloat(vlScaleV);
		// r: xy the live render size of depth (the final pass maps its output uv into that sub-rect), z sharpen (TAAU)
		// w: a bit field (as an exact small float): 1 = Distant Horizons drew into this frame (its LODs are where the depth is
		// empty: the Nether's fog leaves them); 2 (TAAU) = depth and the volumetric light read at the jittered raster's
		// position of the pixel's scene point (M2.2, mcopt.shade.vl.unjitter); 4 (2.0.1c) = temporally resolved 2-layer TAA depth
		// bound at texture(6) for jitter-free haze, VL, and airClamp silhouettes; 8 = the volumetric light was marched along the
		// unjittered ray (mcopt.shade.vl.stableDepth bits 2 + 4): read at the pixel itself
		// 16 = the same depth tells Nether fog how much of an edge in front of DH LODs is near terrain.
		boolean dimsPass = f.dimension != ShadeFrame.DIM_OVERWORLD || f.fogType == ShadeFrame.FOG_LAVA || f.fogType == ShadeFrame.FOG_POWDER_SNOW;
		float edgeFix = vl && vlAirFloor > 0f ? mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.vl.edgeFix", 0f) : 0f;
		boolean skyHazeActive = Live.b("mcopt.shade.skyHaze", true) && Math.round(Live.f("mcopt.shade.skyHazeMode", 2f, 0f, 2f)) == 1;
		boolean endAir = f.dimension == ShadeFrame.DIM_END && f.fogType == ShadeFrame.FOG_AIR && f.fogColor[3] < 0.5f;
		boolean taaDepthOn = taaDepthTex != 0 && mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.vl.taaDepth", 1f) > 0.5f;
		boolean useTaaDepth = taaDepthOn && (endAir || (!dimsPass && !skyHazeActive && (int) edgeFix == 0));
		boolean netherLods = taaDepthOn && dhDrew && f.dimension == ShadeFrame.DIM_NETHER && f.fogType == ShadeFrame.FOG_AIR;
		params.putFloat(liveWidth).putFloat(liveHeight).putFloat(sharpen)
			.putFloat((dhDrew ? 1f : 0f) + (taa != null && depth != 0 && VL_UNJITTER ? 2f : 0f) + (useTaaDepth ? 4f : 0f)
				+ (vl && taa != null && ((int) mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.vl.stableDepth", 7f) & 6) == 6 ? 8f : 0f)
				+ (netherLods ? 16f : 0f));
		// x: highlights = (1, peak, knee, range); full scene = (2, peak, curve b, curve beta)
		boolean xdr = psoFinalXdr != 0 && mcopt.metal.shade.dims.ShadeXdr.highlights()
			&& (!mcopt.metal.shade.dims.ShadeXdr.fullScene() || f.debug == 0f);
		// (1.2.5) full scene without its passes (they failed to build): the SDR frame, not the highlights pass with full-scene params
		if (xdr && mcopt.metal.shade.dims.ShadeXdr.fullScene() && !fullHdrReady()) xdr = false;
		boolean fullHdr = xdr && mcopt.metal.shade.dims.ShadeXdr.fullSceneFrame();
		if (xdr) mcopt.metal.shade.dims.ShadeXdr.params(params);
		else params.putFloat(0f).putFloat(1f).putFloat(1f).putFloat(1f);
		// a (godrays v3): x the VL air mode's floor (0 = off: the light added is negative only over the sky, floored at 0.55)
		// (a.y, FT2.7 audit idx 47: the air mode's VL read at the haze edge's own keys (1) and its fallbacks' shadowed part uncapped
		// (2); mcopt.shade.vl.edgeFix, live; 0 by default)
		// (a.z, FT2.12 + 2.0.1h: mcopt.shade.vl.airClamp live default 1, mcopt.shade.vl.airNegCap live default 1, 1..16)
		// Sign of a.z: > 0 = airClamp on, <= 0 = airClamp off. Magnitude |a.z| = negative upsample extrapolation cap (1 = no
		// negative amplification, eliminates pitch-black leaf outlines and dark blotches inside god rays; 16 = FT2.7..2.0.1g).
		boolean airClamp = vl && vlAirFloor > 0f && mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.vl.airClamp", 1f) > 0f;
		float airNegCap = vl && vlAirFloor > 0f ? Math.max(1f, Math.min(16f, mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.vl.airNegCap", 1f))) : 1f;
		params.putFloat(vl ? vlAirFloor : 0f).putFloat(edgeFix)
			.putFloat(airClamp ? airNegCap : (airNegCap > 1f ? -airNegCap : 0f))
			.putFloat(fullHdr ? mcopt.metal.shade.dims.ShadeXdr.sceneBrightness() : 0f);
		// l (#170, live, 0 = off as released): x 1 when the lens effects are drawn this frame (shade_flare_pass, its
		// strengths applied there), y the chromatic aberration's offset at the corners (0.004 uv at 100 %), zw 0
		params.putFloat(flareOn(depth) ? 1f : 0f)
			.putFloat(0.004f * Live.f("mcopt.shade.chromaticAberration", 0f, 0f, 2f))
			.putFloat(0f).putFloat(0f);
		params.flip();
		// (v12-opt + 2.0.1c + 2.0.1h) the lean final pass compiles with useTaaDepth=true and airNegCap=1 as constants
		boolean lean = useTaaDepth && !dimsPass && !skyHazeActive && f.debug == 0f && (upMode == 1f || upMode == 4f) && (int) edgeFix == 0 && airNegCap <= 1f && Live.b("mcopt.shade.finalLean", true);
		// upsample mode 4 has its own lean variant (*_lean4): mode 4 used to drop to the full pass, +0.9 ms at 2560x1440
		boolean up4 = lean && upMode == 4f;
		// The froxel pass samples the volume directly, so its lean variant covers both upsample modes.
		boolean froxel = vl && vlFroxels;
		if (lean != loggedLean) {
			loggedLean = lean;
			System.out.println("[mcopt] shade: final pass " + (lean ? "lean (mcopt.shade.finalLean)" : "full"));
		}
		long mainHandle = MetalBridge.textureHandle(out);
		MetalBridge.takePendingColorClear(encoder, out);
		// (2026-10-09) the output resolution below the window's (ShadeOutput): the final pass writes an output-size image, the
		// upscale below fills the window's target from it
		boolean upscale = taa != null && depth != 0 && taa.outputScaled() && psoUpscale != 0;
		long finalTarget = mainHandle;
		int targetW = out.getWidth(0), targetH = out.getHeight(0);
		if (upscale) {
			targetW = taa.outWidth();
			targetH = taa.outHeight();
			if (outScaled == 0 || targetW != outScaledWidth || targetH != outScaledHeight) {
				retire(outScaled);
				outScaledWidth = targetW;
				outScaledHeight = targetH;
				outScaled = ShadeRender.texture(ShadeRender.RGBA8, targetW, targetH, false, "mcopt shade: output");
			}
			finalTarget = outScaled;
		}
		// (#170) the lens flare's sun and moon: where they are on screen and how visible, into ShadeGpu for the final pass
		if (flareOn(depth)) {
			// the easing in time, not frames: in over ~110 ms, out over ~45 ms (an exponential's share for this frame's dt)
			long now = System.nanoTime();
			double dt = flareLastNs == 0 ? 1.0 : (now - flareLastNs) * 1e-9;
			double jx = f.cameraX - flareCamX, jy = f.cameraY - flareCamY, jz = f.cameraZ - flareCamZ;
			boolean reset = dt > 0.25 || jx * jx + jy * jy + jz * jz > 16.0 * 16.0;
			flareLastNs = now;
			flareCamX = f.cameraX;
			flareCamY = f.cameraY;
			flareCamZ = f.cameraZ;
			flareParams.clear();
			// z: the sun's exposed luminance for a whole flare (the moon's a quarter); w: depth is the jittered raster (as r.w bit 2)
			flareParams.putFloat(liveWidth).putFloat(liveHeight).putFloat(FLARE_THRESHOLD).putFloat(taa != null && VL_UNJITTER ? 1f : 0f);
			float star = lens(SUN_GLARE), ghosts = lens(LENS_GHOSTS), ring = lens(LENS_RING);
			boolean natural = naturalGlare();
			// w: the moon is measured only for its reflections (the sun glare is the sun's only); then the glare's own threshold
			flareParams.putFloat((float) (1.0 - Math.exp(-dt / 0.11))).putFloat((float) (1.0 - Math.exp(-dt / 0.045))).putFloat(reset ? 1f : 0f)
				.putFloat(ghosts > 0f || ring > 0f ? 1f : 0f)
				.putFloat(natural ? NATURAL_THRESHOLD : FLARE_THRESHOLD).putFloat(0f).putFloat(0f).putFloat(0f).flip();
			TMP2F[0] = scene;
			TMP2F[1] = depth;
			ShadeRender.dispatch(enc, psoFlareVis, 1, 1, 1, 1, TMP2F, flareParams, "mcopt shade: lens flare lights");
			int fw = Math.max(1, (targetW + 1) / 2), fh = Math.max(1, (targetH + 1) / 2);
			if (flareTex == 0 || fw != flareW || fh != flareH) {
				retire(flareTex);
				flareTex = ShadeRender.texture(ShadeRender.RG11B10F, fw, fh, false, "mcopt shade: lens flare");
				flareW = fw;
				flareH = fh;
			}
			flareDrawParams.clear();
			flareDrawParams.putFloat((float) targetW / Math.max(1, targetH)).putFloat(1f / Math.max(1, fh)).putFloat(star).putFloat(ghosts)
				.putFloat(ring).putFloat(natural ? 1f : 0f).putFloat(0f).putFloat(0f).flip();
			ShadeRender.passPlain(enc, psoFlareDraw, flareTex, ShadeRender.DONT_CARE, null, flareDrawParams, true, "mcopt shade: lens flare");
			ShadeRender.resource(RES_LENS_FLARE, flareTex);
		}
		else flareLastNs = 0; // off this frame: start afresh when it comes back
		TMP7[0] = scene;
		TMP7[1] = n > 1 ? bloomAccum[1] : scene;
		TMP7[2] = depth;
		TMP7[3] = n > 1 ? bloomLevels[0] : scene;
		TMP7[4] = vl ? vlLight : scene;
		TMP7[5] = vl ? vlDist : scene;
		TMP7[6] = taaDepthTex != 0 ? taaDepthTex : scene;
		if (xdr) {
			int ow = targetW, oh = targetH;
			int format = fullHdr ? ShadeRender.RGBA16F : ShadeRender.RG11B10F;
			if (xdrExcess == 0 || ow != xdrWidth || oh != xdrHeight || format != xdrFormat) {
				retire(xdrExcess);
				xdrWidth = ow;
				xdrHeight = oh;
				xdrFormat = format;
				xdrExcess = ShadeRender.texture(format, ow, oh, false, fullHdr ? "mcopt shade: HDR world output" : "mcopt shade: XDR excess");
			}
			if (encoder != null && MetalBridge.tracing(encoder)) System.out.println("mcopt-metal trace: shade pass 'mcopt shade: final (XDR)'");
			long hdrLean = up4 ? psoFinalHdrLean4 : psoFinalHdrLean, xdrLean = up4 ? psoFinalXdrLean4 : psoFinalXdrLean;
			long finalPso = fullHdr ? (dimsPass && psoFinalHdrDims != 0 ? psoFinalHdrDims : froxel && psoFroxelHdr != 0 ? (lean ? psoFroxelHdrLean : psoFroxelHdr) : lean && hdrLean != 0 ? hdrLean : psoFinalHdr)
				: (dimsPass && psoFinalXdrDims != 0 ? psoFinalXdrDims : froxel && psoFroxelXdr != 0 ? (lean ? psoFroxelXdrLean : psoFroxelXdr) : lean && xdrLean != 0 ? xdrLean : psoFinalXdr);
			finalPso = handFinalPass(finalPso, TMP7, params);
			mcopt.metal.shade.dims.ShadeXdr.finalPass(enc, finalPso, finalTarget, xdrExcess, handFinalTextures, handFinalParams,
				fullHdr ? "mcopt shade: final (full HDR)" : "mcopt shade: final (XDR)");
		} else {
			long leanPso = up4 ? psoFinalLean4 : psoFinalLean;
			long finalPso = handFinalPass(dimsPass && psoFinalDims != 0 ? psoFinalDims : froxel ? (lean ? psoFroxelLean : psoFroxel) : lean && leanPso != 0 ? leanPso : psoFinal, TMP7, params);
			pass(finalPso, finalTarget, ShadeRender.DONT_CARE, handFinalTextures, handFinalParams, "mcopt shade: final");
		}
		if (upscale) {
			// (the XDR excess stays at the output size: the present's compose samples it by uv, mcxdr.m)
			UPSCALE_PARAMS.clear();
			UPSCALE_PARAMS.putFloat(Math.max(mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.outputSharpen", 0.3f), 0f)).putFloat(0f).putFloat(0f).putFloat(0f).flip();
			TMP1[0] = outScaled;
			passPlain(psoUpscale, mainHandle, ShadeRender.DONT_CARE, TMP1, UPSCALE_PARAMS, false, "mcopt shade: upscale");
		}
		if (fullHdr) mcopt.metal.shade.dims.ShadeXdr.fullFrame(enc, xdrExcess, mainHandle);
		ShadeAo.debug(enc, mainHandle, out.getWidth(0), out.getHeight(0), f.frameIndex);
		// after the final pass: the kernel advances ShadeGpu.exposure.x to next frame's value, and everything this frame
		// (world, TAA history, haze and VL in the final pass, Purkinje) must use this frame's
		// (2.0.1 opt) fuse 2x2 strided histogram + exposure reduce into one serial compute encoder
		long histSrc = histogramSource;
		histogramSource = 0;
		if (encoder != null && MetalBridge.tracing(encoder)) System.out.println("mcopt-metal trace: shade pass 'mcopt shade: histogram + exposure'");
		ShadeRender.exposureRun(enc, histSrc != 0 ? psoHistogram : 0, psoExposure, histSrc);
		vlLight = vlDist = 0;
	}

	/** ShadeRender.pass on this frame's encoder, named in the -Dmcopt.metal.trace output (its GPU time is the next encoder #). */
	private static void pass(long pso, long target, int load, long @Nullable [] textures, @Nullable ByteBuffer p, String label) {
		if (encoder != null && MetalBridge.tracing(encoder)) System.out.println("mcopt-metal trace: shade pass '" + label + "'");
		ShadeRender.pass(enc, pso, target, load, textures, p, label);
	}

	private static void passPlain(long pso, long target, int load, long @Nullable [] textures, @Nullable ByteBuffer p, boolean bindGpu, String label) {
		if (encoder != null && MetalBridge.tracing(encoder)) System.out.println("mcopt-metal trace: shade pass '" + label + "'");
		ShadeRender.passPlain(enc, pso, target, load, textures, p, bindGpu, label);
	}

	/** GameRenderer.render3dHud TAIL: optional player-hand blur when DoF is enabled with Sharp hand = Off (1-check no-op otherwise). */
	static void afterHand(RenderTarget main) {
		afterHandItem();
		ShadeDof.afterHand(enc, main, frame);
	}

	/** Legacy name used by ShadeClouds: LODs may occupy empty world depth in either direct or bridge mode. */
	public static boolean bridgedThisFrame() {
		return dhDrew;
	}
}
