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
import com.mojang.renderpearl.api.textures.GpuTexture;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.Iterator;
import mcopt.metal.MetalBridge;
import org.lwjgl.system.MemoryUtil;

/**
 * Issue #80: Opt-in Depth of Field / Bokeh (mcopt.shade.dof, 0..2, default 0 = off).
 *
 * <p>Runs in pre-exposed linear HDR space after TAAU/motion blur and before bloom/tonemapping so bright lights form
 * round luminous bokeh discs and feed naturally into bloom and XDR/HDR. When OFF (strength <= 0), compiles nothing,
 * allocates 0 VRAM, and encodes 0 GPU passes; when turned back OFF, retires and releases every texture cleanly.
 */
final class ShadeDof {
	private static final int QUALITY_FAST = 0, QUALITY_BALANCED = 1, QUALITY_HIGH = 2;

	private static boolean failed;
	private static boolean handFailed;

	private static long csoFocusTaa, csoFocusRaw;
	private static long psoPrefilterTaa, psoPrefilterRaw;
	private static long psoNearDilate;
	private static long psoBokehFast, psoBokehBalanced, psoBokehHigh;
	private static long psoFill;
	private static long psoCompositeTaa, psoCompositeRaw;
	private static long psoHandCopy, psoHandBlur;

	private static long prefilterTex, bokehTex, bokehFillTex, outTex, nearDilateTex, handCopyTex;
	private static int outW, outH, halfW, halfH, quarterW, quarterH, handW, handH;
	private static boolean wasActive;
	private static final ArrayList<long[]> RETIRED = new ArrayList<>();

	private static final ByteBuffer PARAMS = MemoryUtil.memAlloc(48).order(ByteOrder.LITTLE_ENDIAN);
	private static final long[] TMP1 = new long[1];
	private static final long[] TMP2 = new long[2];
	private static final long[] TMP4 = new long[4];

	private ShadeDof() {
	}

	private static float strength() {
		return Live.f("mcopt.shade.dof", 0f, 0f, 2f);
	}

	private static boolean nearBlur() {
		return Live.b("mcopt.shade.dof.nearBlur", false);
	}

	private static boolean keepHandSharp() {
		return Live.b("mcopt.shade.dof.keepHand", true);
	}

	/** Whether afterHand may blur the hand under the current settings (mcopt.shade.handInScene keeps the late hand then under XDR). */
	static boolean blursHand() {
		return strength() > 0f && !keepHandSharp() && !failed && !handFailed;
	}

	private static float focusSpeed() {
		return Live.f("mcopt.shade.dof.focusSpeed", 1f, 0.25f, 4f);
	}

	private static int quality() {
		String q = Live.s("mcopt.shade.dof.quality", "balanced").trim().toLowerCase(java.util.Locale.ROOT);
		if ("fast".equals(q)) return QUALITY_FAST;
		if ("high".equals(q)) return QUALITY_HIGH;
		return QUALITY_BALANCED;
	}

	private static void drainRetired(long frame) {
		if (RETIRED.isEmpty()) return;
		Iterator<long[]> it = RETIRED.iterator();
		while (it.hasNext()) {
			long[] entry = it.next();
			if (frame >= entry[1]) {
				MetalBridge.release(entry[0]);
				it.remove();
			}
		}
	}

	private static void retire(long handle, long frame) {
		if (handle != 0) RETIRED.add(new long[] {handle, frame + 8});
	}

	private static void releaseTargets(long frame) {
		retire(prefilterTex, frame);
		retire(bokehTex, frame);
		retire(bokehFillTex, frame);
		retire(outTex, frame);
		retire(nearDilateTex, frame);
		retire(handCopyTex, frame);
		prefilterTex = bokehTex = bokehFillTex = outTex = nearDilateTex = handCopyTex = 0;
		outW = outH = halfW = halfH = quarterW = quarterH = handW = handH = 0;
	}

	private static boolean ensurePipelines() {
		if (psoCompositeTaa != 0) return true;
		if (failed) return false;
		try {
			long lib = ShadeRender.library(ShadeMsl.prelude() + ShadeMsl.resource("dof.metal"));
			try {
				csoFocusTaa = ShadeRender.computePipeline(lib, "shade_dof_focus_taa");
				csoFocusRaw = ShadeRender.computePipeline(lib, "shade_dof_focus_raw");
				psoPrefilterTaa = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_prefilter_taa", ShadeRender.RGBA16F, ShadeRender.BLEND_NONE);
				psoPrefilterRaw = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_prefilter_raw", ShadeRender.RGBA16F, ShadeRender.BLEND_NONE);
				psoNearDilate = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_near_dilate", ShadeRender.R16F, ShadeRender.BLEND_NONE);
				psoBokehFast = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_bokeh_fast", ShadeRender.RGBA16F, ShadeRender.BLEND_NONE);
				psoBokehBalanced = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_bokeh_balanced", ShadeRender.RGBA16F, ShadeRender.BLEND_NONE);
				psoBokehHigh = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_bokeh_high", ShadeRender.RGBA16F, ShadeRender.BLEND_NONE);
				psoFill = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_fill", ShadeRender.RGBA16F, ShadeRender.BLEND_NONE);
				psoCompositeTaa = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_composite_taa", ShadeRender.RG11B10F, ShadeRender.BLEND_NONE);
				psoCompositeRaw = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_composite_raw", ShadeRender.RG11B10F, ShadeRender.BLEND_NONE);
			} finally {
				MetalBridge.release(lib);
			}
			return true;
		} catch (RuntimeException e) {
			failed = true;
			System.out.println("[mcopt] shade: depth of field unavailable: " + e);
			return false;
		}
	}

	private static boolean ensureHandPipelines() {
		if (psoHandBlur != 0) return true;
		if (handFailed || failed) return false;
		try {
			long lib = ShadeRender.library(ShadeMsl.prelude() + ShadeMsl.resource("dof.metal"));
			try {
				psoHandCopy = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_copy_fs", ShadeRender.RGBA8, ShadeRender.BLEND_NONE);
				psoHandBlur = ShadeRender.pipeline(lib, "shade_dof_vs", "shade_dof_hand_fs", ShadeRender.RGBA8, ShadeRender.BLEND_NONE);
			} finally {
				MetalBridge.release(lib);
			}
			return true;
		} catch (RuntimeException e) {
			handFailed = true;
			System.out.println("[mcopt] shade: hand depth of field unavailable: " + e);
			return false;
		}
	}

	/**
	 * Applies HDR Depth of Field after TAAU/motion blur and before bloom/tonemap.
	 * Returns {@code scene} unchanged (0 GPU passes, 0 VRAM) when mcopt.shade.dof <= 0.
	 */
	static long apply(long enc, long scene, long depth, long taaDepth, int liveW, int liveH, boolean resolved, long frame) {
		drainRetired(frame);
		float strength = strength();
		if (strength <= 0f || (taaDepth == 0 && depth == 0) || failed) {
			if (wasActive || outTex != 0 || handCopyTex != 0) {
				releaseTargets(frame);
				ShadeBindings.resetDofFocus();
				wasActive = false;
			}
			return scene;
		}
		if (!ensurePipelines()) return scene;

		int scW = ShadeRender.width(scene), scH = ShadeRender.height(scene);
		int w = resolved ? scW : liveW;
		int h = resolved ? scH : liveH;
		if (w <= 0 || h <= 0) return scene;
		int hw = Math.max(1, (w + 1) / 2);
		int hh = Math.max(1, (h + 1) / 2);
		boolean nearOn = nearBlur();

		try {
			if (outTex == 0 || w != outW || h != outH || hw != halfW || hh != halfH) {
				retire(prefilterTex, frame);
				retire(bokehTex, frame);
				retire(bokehFillTex, frame);
				retire(outTex, frame);
				prefilterTex = bokehTex = bokehFillTex = outTex = 0;
				prefilterTex = ShadeRender.texture(ShadeRender.RGBA16F, hw, hh, true, "mcopt dof: prefilter");
				bokehTex = ShadeRender.texture(ShadeRender.RGBA16F, hw, hh, true, "mcopt dof: bokeh");
				bokehFillTex = ShadeRender.texture(ShadeRender.RGBA16F, hw, hh, true, "mcopt dof: bokeh fill");
				outTex = ShadeRender.texture(ShadeRender.RG11B10F, w, h, false, "mcopt dof: out");
				outW = w;
				outH = h;
				halfW = hw;
				halfH = hh;
			}
			if (nearOn) {
				int qw = Math.max(1, (hw + 1) / 2);
				int qh = Math.max(1, (hh + 1) / 2);
				if (nearDilateTex == 0 || qw != quarterW || qh != quarterH) {
					retire(nearDilateTex, frame);
					nearDilateTex = 0;
					nearDilateTex = ShadeRender.texture(ShadeRender.R16F, qw, qh, true, "mcopt dof: near dilate");
					quarterW = qw;
					quarterH = qh;
				}
			} else if (nearDilateTex != 0) {
				retire(nearDilateTex, frame);
				nearDilateTex = 0;
				quarterW = quarterH = 0;
			}

			boolean useTaa = taaDepth != 0;
			float sceneScaleU = resolved ? 1f : (float) liveW / Math.max(scW, 1);
			float sceneScaleV = resolved ? 1f : (float) liveH / Math.max(scH, 1);
			float depthScaleU = 1f, depthScaleV = 1f;
			if (!useTaa && depth != 0) {
				depthScaleU = (float) liveW / Math.max(ShadeRender.width(depth), 1);
				depthScaleV = (float) liveH / Math.max(ShadeRender.height(depth), 1);
			}

			// Physically calibrated 50mm f/3.5 cinema lens at 100% (f/1.8 at 200%): landscapes stay grand & crisp,
			// mid-ground gets subtle depth separation, close-ups get lush creamy bokeh orbs.
			float maxRadiusHalf = Math.clamp(8.5f * (h / 1440.0f), 4.0f, 14.0f);
			float apertureScale = 2.6f * strength;

			PARAMS.clear();
			PARAMS.putFloat(apertureScale).putFloat(maxRadiusHalf).putFloat(nearOn ? 1f : 0f).putFloat(focusSpeed());
			PARAMS.putFloat(sceneScaleU).putFloat(sceneScaleV).putFloat(depthScaleU).putFloat(depthScaleV);
			PARAMS.putFloat(1f / w).putFloat(1f / h).putFloat(1f / hw).putFloat(1f / hh).flip();

			// Pass 0: Smooth center-weighted diopter autofocus (1x1x1 compute thread -> ShadeGpu.dofFocus)
			TMP1[0] = useTaa ? taaDepth : depth;
			ShadeRender.dispatch(enc, useTaa ? csoFocusTaa : csoFocusRaw, 1, 1, 1, 1, TMP1, PARAMS, "mcopt shade: dof focus");

			// Pass 1: Half-res prefilter + signed CoC
			TMP2[0] = scene;
			TMP2[1] = useTaa ? taaDepth : depth;
			if (useTaa) {
				ShadeRender.passPlain(enc, psoPrefilterTaa, prefilterTex, ShadeRender.DONT_CARE, TMP2, PARAMS, true, "mcopt shade: dof prefilter");
			} else {
				ShadeRender.pass(enc, psoPrefilterRaw, prefilterTex, ShadeRender.DONT_CARE, TMP2, PARAMS, "mcopt shade: dof prefilter (raw)");
			}

			// Pass 2 (optional): Quarter-res near-field CoC dilation (only when nearBlur == true)
			long nearTex = prefilterTex; // valid texture2d<half> placeholder when nearBlur == false (never sampled)
			if (nearOn && nearDilateTex != 0) {
				TMP1[0] = prefilterTex;
				ShadeRender.passPlain(enc, psoNearDilate, nearDilateTex, ShadeRender.DONT_CARE, TMP1, PARAMS, false, "mcopt shade: dof near dilate");
				nearTex = nearDilateTex;
			}

			// Pass 3: Half-res Golden-Angle Vogel spiral bokeh gather (Fast 16 / Balanced 24 / High 42 taps)
			int q = quality();
			long bokehPso = q == QUALITY_FAST ? psoBokehFast : q == QUALITY_HIGH ? psoBokehHigh : psoBokehBalanced;
			TMP2[0] = prefilterTex;
			TMP2[1] = nearTex;
			ShadeRender.passPlain(enc, bokehPso, bokehTex, ShadeRender.DONT_CARE, TMP2, PARAMS, false, "mcopt shade: dof bokeh");

			// Pass 4: Jimenez-style 3x3 tent post-filter (blends IGN-rotated Vogel discs into silky cinema bokeh circles)
			TMP1[0] = bokehTex;
			ShadeRender.passPlain(enc, psoFill, bokehFillTex, ShadeRender.DONT_CARE, TMP1, PARAMS, false, "mcopt shade: dof fill");

			// Pass 5: Full-res CoC-aware composite with smooth sub-pixel transition & sharp-pixel early-out
			TMP4[0] = scene;
			TMP4[1] = bokehFillTex;
			TMP4[2] = useTaa ? taaDepth : depth;
			TMP4[3] = nearTex;
			if (useTaa) {
				ShadeRender.passPlain(enc, psoCompositeTaa, outTex, ShadeRender.DONT_CARE, TMP4, PARAMS, true, "mcopt shade: dof composite");
			} else {
				ShadeRender.pass(enc, psoCompositeRaw, outTex, ShadeRender.DONT_CARE, TMP4, PARAMS, "mcopt shade: dof composite (raw)");
			}

			wasActive = true;
			return outTex;
		} catch (RuntimeException e) {
			failed = true;
			releaseTargets(frame);
			System.out.println("[mcopt] shade: depth of field failed: " + e);
			return scene;
		}
	}

	/**
	 * Optional player-hand blur at GameRenderer.render3dHud TAIL.
	 * Strictly a 1-check no-op when DoF is OFF or Keep Hand Sharp is ON (default).
	 */
	static void afterHand(long enc, RenderTarget main, long frame) {
		float strength = strength();
		if (strength <= 0f || keepHandSharp() || failed || handFailed || enc == 0 || main == null) {
			if (handCopyTex != 0) {
				retire(handCopyTex, frame);
				handCopyTex = 0;
				handW = handH = 0;
			}
			return;
		}
		// Compute foreground blur radius for the held item (~0.35 blocks from camera -> ~2.85 diopters) relative to focus.
		float focusD = ShadeBindings.gpuDofFocusDiopter();
		float handDelta = Math.max(0f, 1.35f - focusD); // starts blurring once focus is past ~0.75 blocks
		float handCoc = Math.min(1f, handDelta * 0.55f * strength);
		GpuTexture colorTex = main.getColorTexture();
		GpuTexture depthTex = main.getDepthTexture();
		if (handCoc < 0.05f || colorTex == null || depthTex == null) return;

		int w = colorTex.getWidth(0), h = colorTex.getHeight(0);
		if (w <= 0 || h <= 0) return;
		float radiusPx = handCoc * Math.clamp(10.0f * (h / 1440.0f), 4.0f, 16.0f);
		if (radiusPx < 0.75f) return;

		if (!ensureHandPipelines()) return;
		long mainColor = MetalBridge.textureHandle(colorTex);
		long mainDepth = MetalBridge.textureHandle(depthTex);
		if (mainColor == 0 || mainDepth == 0) return;

		try {
			if (handCopyTex == 0 || w != handW || h != handH) {
				retire(handCopyTex, frame);
				handCopyTex = 0;
				handCopyTex = ShadeRender.texture(ShadeRender.RGBA8, w, h, false, "mcopt dof: hand copy");
				handW = w;
				handH = h;
			}
			TMP1[0] = mainColor;
			ShadeRender.passPlain(enc, psoHandCopy, handCopyTex, ShadeRender.DONT_CARE, TMP1, null, false, "mcopt shade: dof hand copy");

			PARAMS.clear();
			PARAMS.putFloat(strength).putFloat(radiusPx).putFloat(0f).putFloat(0f);
			PARAMS.putFloat(1f).putFloat(1f).putFloat(1f).putFloat(1f);
			PARAMS.putFloat(1f / w).putFloat(1f / h).putFloat(1f / w).putFloat(1f / h).flip();

			TMP2[0] = handCopyTex;
			TMP2[1] = mainDepth;
			ShadeRender.passPlain(enc, psoHandBlur, mainColor, ShadeRender.DONT_CARE, TMP2, PARAMS, false, "mcopt shade: dof hand blur");
		} catch (RuntimeException e) {
			handFailed = true;
			retire(handCopyTex, frame);
			handCopyTex = 0;
			System.out.println("[mcopt] shade: hand depth of field failed: " + e);
		}
	}
}
