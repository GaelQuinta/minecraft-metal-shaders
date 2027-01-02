/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with
 * the License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
 * law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
 * OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.shade.dims;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.List;
import mcopt.metal.MetalBridge;
import mcopt.metal.shade.Live;
import mcopt.metal.shade.ShadeBindings;
import mcopt.metal.shade.ShadeConfig;
import mcopt.metal.shade.ShadeFrame;
import mcopt.metal.shade.ShadePost;
import mcopt.metal.shade.ShadeRender;

/**
 * (mcopt.shade.endVoid) The End void's medium in its own pass at half the world's live render size (SCALE, or
 * mcopt.shade.endVoid.scale 0.25..1), before the world passes: the march in shade_dims.metal (shadeEndVoidVolume, sixteen
 * jittered steps) runs per half-resolution pixel, then two separable 7-tap Gaussian blur passes (shade_end_void_blur)
 * denoise it and the result is written as rgba = (in-scatter rgb, transmittance) into ShadeResources.endVoid (slot 22).
 * The sky passes (end_sky.fs, shade_post.metal's shade_end_sky) sample it with one
 * bilinear tap (shadeEndSkyTex) when ShadeLook bit SHADE_DIMS_END_VOID is set, otherwise they run the same march inline
 * (pass off, failed, or a frame before the post chain set the pipeline up). The medium is low frequency, so half resolution
 * buys about 4x fewer marched pixels at the same look; the depth-buffer contact clamp the notes in docs/dev/SKYDIMS.md 7.2
 * mention needs the scene depth, which the pre-world pass does not have, and is left for a later pass. Render thread only.
 */
public final class ShadeEndVoid {
	/** ShadeResources entry (shade_look.metal: endVoid; after upstream lensFlare 20 / vlFroxel 21). */
	static final int RESOURCE = 22;
	/** The texture's size as a fraction of the world's live render size: half by default. Live (0.25..1). */
	static final float SCALE = 0.5f;

	static float scale() {
		return Live.f("mcopt.shade.endVoid.scale", SCALE, 0.25f, 1f);
	}

	private static long texture, blurred;
	private static int width, height;
	private static boolean failed, want, logged;
	private static long frame;
	private static final List<long[]> retired = new ArrayList<>();
	private static final ByteBuffer BLUR_PARAMS = ByteBuffer.allocateDirect(16).order(ByteOrder.LITTLE_ENDIAN);

	private ShadeEndVoid() {
	}

	/** Once per frame in ShadeDims.update: whether this frame's End sky needs the pass. */
	static void decide(ShadeFrame f) {
		want = !failed && ShadeDims.on() && f.dimension == ShadeFrame.DIM_END && ShadeConfig.HDR
			&& !ShadeBindings.fallback() && ShadePost.endVoidPipeline() != 0
			&& Live.f("mcopt.shade.endVoid", 1f, 0f, 2f) > 0f && Live.f("mcopt.shade.dims.endFog", 1f, 0f, 2f) > 0f;
	}

	/** Not the End / dims off: the sky pass marches inline (the same image, slower). */
	static void off() {
		want = false;
	}

	/** This frame the sky passes read the precomputed volume from ShadeResources.endVoid. */
	public static boolean active() {
		return want;
	}

	/**
	 * ShadeFrameUpdater, after the sky LUT and the aurora, before the world passes (enc: the frame's native encoder):
	 * renders this frame's End void volume and names it in ShadeResources. A failure turns the pass off for the session
	 * (the sky pass then marches it inline, as before).
	 */
	public static void render(long enc, ShadeFrame f) {
		frame++;
		retire(false);
		if (!want) return;
		long pso = ShadePost.endVoidPipeline();
		if (pso == 0) return;
		try {
			int w = Math.max(16, Math.round(f.width * scale())), h = Math.max(16, Math.round(f.height * scale()));
			if (texture == 0 || w != width || h != height) {
				if (texture != 0) retired.add(new long[] {texture, frame + 8});
				if (blurred != 0) retired.add(new long[] {blurred, frame + 8});
				texture = ShadeRender.texture(ShadeRender.RGBA16F, w, h, false, "mcopt shade: End void");
				blurred = ShadeRender.texture(ShadeRender.RGBA16F, w, h, false, "mcopt shade: End void blur");
				width = w;
				height = h;
			}
			ShadeRender.pass(enc, pso, texture, ShadeRender.DONT_CARE, null, null, "mcopt shade: End void");
			long blur = ShadePost.endVoidBlurPipeline();
			if (blur != 0 && blurred != 0) {
				// Separable 7-tap Gaussian (H then V): denoises the jittered 16-step march before the final composite.
				BLUR_PARAMS.putFloat(0, 1f / w).putFloat(4, 0f).putFloat(8, 0f).putFloat(12, 0f);
				ShadeRender.pass(enc, blur, blurred, ShadeRender.DONT_CARE, new long[] {texture}, BLUR_PARAMS, "mcopt shade: End void blur H");
				BLUR_PARAMS.putFloat(0, 0f).putFloat(4, 1f / h).putFloat(8, 0f).putFloat(12, 0f);
				ShadeRender.pass(enc, blur, texture, ShadeRender.DONT_CARE, new long[] {blurred}, BLUR_PARAMS, "mcopt shade: End void blur V");
			}
			ShadeRender.resource(RESOURCE, texture);
			if (!logged) {
				logged = true;
				System.out.println("[mcopt] shade: End void " + w + "x" + h + " half pass (scale " + scale() + " of "
					+ f.width + "x" + f.height + ")");
			}
		} catch (Throwable t) {
			failed = true;
			want = false;
			System.out.println("[mcopt] shade: End void pass failed, the sky pass marches it inline from now on: " + t);
		}
	}

	private static void retire(boolean force) {
		retired.removeIf(r -> {
			if (!force && r[1] > frame) return false;
			MetalBridge.release(r[0]);
			return true;
		});
	}
}
