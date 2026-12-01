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
import java.util.ArrayList;
import java.util.List;
import mcopt.metal.MetalBridge;
import org.jspecify.annotations.Nullable;

/**
 * The Fantasy style's painterly brush (fantasy.metal): a structure-tensor pass and an 8-sector oriented Kuwahara pass over the
 * HDR world, encoded between the TAA resolve and bloom, plus a separate pass that paints the SKY with sweeping strokes.
 *
 * <p>Cost when off is zero, by construction: with {@code mcopt.shade.fantasy.painterly} at 0 (the default) the textures are
 * never allocated and neither pass is encoded, and the whole thing is one branch per frame on the CPU. Turned on, the tensor
 * pass runs at half size and the Kuwahara at the image's size (48 taps), both in scene radiance, so the tone map keeps the
 * strokes. The brush radius (2.0..5.0 px, {@code mcopt.shade.fantasy.brush}) shrinks with distance in the shader, which keeps
 * far hillsides readable and the dependent-read loop short on M-series GPUs.
 *
 * <p><b>The painted sky</b> ({@code mcopt.shade.fantasy.paintedSky}) is a separate pass, and it is separate for a reason: the
 * frame's brush takes its orientation from the image's structure tensor, and a smooth sky has no edges, so the tensor is flat
 * and the sky comes out as a soft blur of itself. A painted sky is directional - the strokes sweep across the dome - so it
 * needs its own field, anchored to the sky's direction (turn the camera and the strokes stay where they were painted, the way
 * a painted dome does). The sky's own pass runs FIRST and the frame's brush second, so the two agree at the horizon instead of
 * fighting over it.
 *
 * <p>Install it once ({@link #install()}, from the shade setup) and it stays out of the way until the setting is changed.
 */
public final class ShadePainterly {
	public static final int PARAMS_SIZE = 32;
	private static final ByteBuffer PARAMS = ByteBuffer.allocateDirect(PARAMS_SIZE).order(ByteOrder.LITTLE_ENDIAN);
	private static final ByteBuffer TENSOR_PARAMS = ByteBuffer.allocateDirect(16).order(ByteOrder.LITTLE_ENDIAN);
	private static final ByteBuffer SKY_PARAMS = ByteBuffer.allocateDirect(32).order(ByteOrder.LITTLE_ENDIAN);

	private static boolean installed, failed;
	private static long library, psoTensor, psoPaint, psoSky;
	private static long tensor, painted, skyPainted;
	private static int tensorW, tensorH, paintedW, paintedH, skyW, skyH;
	/** Textures waiting for the frames that may still use them: {handle, frame to release at}. */
	private static final List<long[]> retired = new ArrayList<>();

	private ShadePainterly() {
	}

	/** Registers the pass with the post chain (idempotent). */
	public static synchronized void install() {
		if (installed) return;
		installed = true;
		ShadePost.addPostResolve(ShadePainterly::filter);
	}

	/** How many frames the post chain has finished into its targets (the pass frees its old textures a few frames late). */
	private static int frame;

	/**
	 * The post chain's post-resolve filter: paints the frame when the brush is on. Returns 0 to keep {@code scene} (off, or a
	 * failure: the frame then draws as without it).
	 */
	private static long filter(ShadePost.Context c, long scene) {
		frame++;
		releaseRetired();
		boolean brushOn = Fantasy.painterly() > 0f;
		boolean skyOn = Fantasy.paintedSky() > 0f;
		if ((!brushOn && !skyOn) || c.depth() == 0) return 0; // no depth: the brush needs to know the sky
		try {
			if (!ready()) return 0;
			int w = ShadeRender.width(scene), h = ShadeRender.height(scene);
			if (w <= 0 || h <= 0) return 0;
			// q: xy the live part of the depth texture this image maps into (TAAU: the scene is the output-size history, the
			// depth this frame's live sub-rect), w 1 = the depth is this frame's jittered raster (f.jitter applies)
			boolean live = (float) c.width() != w;
			float qx = (float) c.width() / w, qy = (float) c.height() / h;
			long src = scene;
			// (the painted sky) FIRST: the sky's strokes are laid in, and the frame's brush then paints over the whole image, so
			// the two agree at the horizon instead of fighting over it. The sky's pass needs its own target (it reads the scene
			// and the depth, and writes a new image).
			if (skyOn) {
				if (skyPainted == 0 || w != skyW || h != skyH) {
					retire(skyPainted);
					skyW = w;
					skyH = h;
					skyPainted = ShadeRender.texture(ShadeRender.RGBA16F, w, h, false, "mcopt shade: painted sky");
				}
				// p: x the stroke's width (a fraction of a radian), y the sky's painterly strength, z the sweep (the strokes'
				// lean), w the sky's own painterly strength. q: as above.
				SKY_PARAMS.clear();
				SKY_PARAMS.putFloat(Fantasy.paintedSkyWidth()).putFloat(Fantasy.paintedSky()).putFloat(Fantasy.paintedSkySweep())
					.putFloat(Fantasy.paintedSky())
					.putFloat(qx).putFloat(qy).putFloat(live ? 1f : 0f).putFloat(0f).flip();
				ShadeRender.pass(c.enc(), psoSky, skyPainted, ShadeRender.DONT_CARE, new long[] {src, c.depth()}, SKY_PARAMS,
					"mcopt shade: painted sky");
				src = skyPainted;
			}
			if (!brushOn) return skyOn ? src : 0;
			int tw = Math.max(1, w / 2), th = Math.max(1, h / 2);
			if (tensor == 0 || tw != tensorW || th != tensorH) {
				retire(tensor);
				tensorW = tw;
				tensorH = th;
				tensor = ShadeRender.texture(ShadeRender.RGBA16F, tw, th, true, "mcopt shade: painterly tensor");
			}
			if (painted == 0 || w != paintedW || h != paintedH) {
				retire(painted);
				paintedW = w;
				paintedH = h;
				// RGBA16F always: the source may be the TAAU history (RGBA16F) even when the world target is RG11B10F
				painted = ShadeRender.texture(ShadeRender.RGBA16F, w, h, false, "mcopt shade: painterly");
			}
			TENSOR_PARAMS.clear();
			TENSOR_PARAMS.putFloat(1f / w).putFloat(1f / h).putFloat(0f).putFloat(0f).flip();
			ShadeRender.pass(c.enc(), psoTensor, tensor, ShadeRender.DONT_CARE, new long[] {src}, TENSOR_PARAMS, "mcopt shade: painterly tensor");
			PARAMS.clear();
			PARAMS.putFloat(Fantasy.brushRadius()).putFloat(Fantasy.painterly()).putFloat(Fantasy.grain())
				.putFloat(Fantasy.v("paintFade", 96f, 16f, 512f))
				.putFloat(qx).putFloat(qy).putFloat(live ? 1f : 0f).putFloat(0f).flip();
			ShadeRender.pass(c.enc(), psoPaint, painted, ShadeRender.DONT_CARE, new long[] {src, tensor, c.depth()}, PARAMS,
				"mcopt shade: painterly");
			return painted;
		} catch (RuntimeException e) {
			disable();
			System.out.println("[mcopt] shade: painterly brush unavailable, the frame draws without it: " + e);
			return 0;
		}
	}

	private static void disable() {
		failed = true;
		retire(tensor);
		retire(painted);
		retire(skyPainted);
		tensor = painted = skyPainted = 0;
	}

	private static boolean ready() {
		if (failed) return false;
		if (psoTensor != 0) return true;
		try {
			long t0 = ShadeCompile.now();
			library = ShadeRender.library(ShadeMsl.prelude() + ShadeMsl.resource("fantasy.metal"));
			psoTensor = ShadeRender.pipeline(library, "shade_painterly_vs", "shade_painterly_tensor", ShadeRender.RGBA16F, 0);
			psoPaint = ShadeRender.pipeline(library, "shade_painterly_vs", "shade_painterly", ShadeRender.RGBA16F, 0);
			psoSky = ShadeRender.pipeline(library, "shade_painterly_vs", "shade_painted_sky", ShadeRender.RGBA16F, 0);
			ShadeCompile.setup("painterly brush", t0);
			System.out.println("[mcopt] shade: painterly brush ready (brush " + Fantasy.brushRadius() + " px, strength "
				+ Fantasy.painterly() + ", painted sky " + Fantasy.paintedSky() + ")");
			return true;
		} catch (RuntimeException e) {
			failed = true;
			System.out.println("[mcopt] shade: painterly brush could not be built, off: " + e);
			return false;
		}
	}

	private static void retire(long t) {
		if (t != 0) retired.add(new long[] {t, frame + 6});
	}

	private static void releaseRetired() {
		retired.removeIf(r -> {
			if (r[1] > frame) return false;
			MetalBridge.release(r[0]);
			return true;
		});
	}

	/** A brush texture or null (tools / the debug log). */
	public static @Nullable Long currentTarget() {
		return painted != 0 ? painted : null;
	}
}
