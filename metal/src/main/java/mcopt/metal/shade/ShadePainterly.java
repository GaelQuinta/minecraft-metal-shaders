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
 * HDR world, encoded between the TAA resolve and bloom. The same Kuwahara pass also paints the SKY with sweeping strokes.
 *
 * <p>Cost when off is zero, by construction: with {@code mcopt.shade.fantasy.painterly} AND {@code
 * mcopt.shade.fantasy.paintedSky} both at 0 (the defaults) the textures are never allocated and the pass is not encoded, and
 * the whole thing is one branch per frame on the CPU. Turned on, the tensor pass runs at half size and the Kuwahara at the
 * image's size (48 taps), both in scene radiance, so the tone map keeps the strokes. The brush radius (2.0..5.0 px,
 * {@code mcopt.shade.fantasy.brush}) shrinks with distance in the shader, which keeps far hillsides readable and the
 * dependent-read loop short on M-series GPUs.
 *
 * <p><b>The painted sky</b> ({@code mcopt.shade.fantasy.paintedSky}) rides on the same pass, not one of its own: that pass
 * already reads the depth, so it already knows which pixels are sky, and folding the painting in here means the sky costs no
 * extra full-resolution target and no extra full-resolution read+write. It is independent of the brush setting: the fragment
 * paints the sky before it checks the brush's strength, so {@code painterly=0} with {@code paintedSky>0} paints the sky and
 * leaves the world alone (the tensor pass is skipped, since nothing reads it then). It is a MODEL of strokes rather than a
 * filter over the sky: the strokes are bands at constant latitude (so they curve like a dome), each with its own slightly
 * different value and hue, with bristle streaks inside it. Five hashes per sky pixel, no texture reads.
 *
 * <p>The first version of the painted sky was a filter (a domain-warped noise field with a brush applied along it) and it was
 * ruinously expensive: twelve taps, each evaluating the field three times, each field evaluation eight value-noise samples
 * of four hashes apiece - about 1,200 hash operations PER SKY PIXEL, and a second full-resolution target. The model above
 * replaced all of it with five hashes and no extra memory.
 *
 * <p>Install it once ({@link #install()}, from the shade setup) and it stays out of the way until the setting is changed.
 */
public final class ShadePainterly {
	/** The params buffer's size: three float4s (the brush's, the depth's and the sky's own). */
	public static final int PARAMS_SIZE = 48;
	private static final ByteBuffer PARAMS = ByteBuffer.allocateDirect(PARAMS_SIZE).order(ByteOrder.LITTLE_ENDIAN);
	private static final ByteBuffer TENSOR_PARAMS = ByteBuffer.allocateDirect(16).order(ByteOrder.LITTLE_ENDIAN);

	private static boolean installed, failed;
	private static long library, psoTensor, psoPaint;
	private static long tensor, painted;
	private static int tensorW, tensorH, paintedW, paintedH;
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
		// The painted sky rides on the brush's pass (that pass already reads the depth, so it already knows which pixels are
		// sky), but it does NOT need the brush itself: the sky is painted by its own model before the brush's loop, and the
		// fragment returns as soon as the brush's strength is 0. So either setting alone turns this pass on. With the brush
		// at 0 the tensor pass is skipped (nothing samples it) and the painted sky still applies: a user who wants a painted
		// sky but an unpainted world sets painterly=0 and paintedSky>0 and gets exactly that.
		boolean brushOn = Fantasy.painterly() > 0f;
		// Painted sky is Overworld-only (Nether/End have no sky dome).
		boolean skyOn = Fantasy.paintedSky() > 0f && c.frame() != null && c.frame().dimension == ShadeFrame.DIM_OVERWORLD;
		if ((!brushOn && !skyOn) || c.depth() == 0) return 0; // no depth: the pass needs to know which pixels are sky
		try {
			if (!ready()) return 0;
			int w = ShadeRender.width(scene), h = ShadeRender.height(scene);
			int dw = ShadeRender.width(c.depth()), dh = ShadeRender.height(c.depth());
			if (w <= 0 || h <= 0 || dw <= 0 || dh <= 0) return 0;
			// q: xy the live part of the depth texture this image maps into (TAAU: the scene is the output-size history, the
			// depth this frame's live sub-rect inside dw x dh), w 1 = the depth is this frame's jittered raster (f.jitter applies)
			boolean live = c.width() != w || c.height() != h;
			float qx = (float) c.width() / dw, qy = (float) c.height() / dh;
			if (brushOn) {
				int tw = Math.max(1, w / 2), th = Math.max(1, h / 2);
				if (tensor == 0 || tw != tensorW || th != tensorH) {
					retire(tensor);
					tensorW = tw;
					tensorH = th;
					tensor = ShadeRender.texture(ShadeRender.RGBA16F, tw, th, true, "mcopt shade: painterly tensor");
				}
			}
			if (painted == 0 || w != paintedW || h != paintedH) {
				retire(painted);
				paintedW = w;
				paintedH = h;
				// RGBA16F always: the source may be the TAAU history (RGBA16F) even when the world target is RG11B10F
				painted = ShadeRender.texture(ShadeRender.RGBA16F, w, h, false, "mcopt shade: painterly");
			}
			if (brushOn) {
				TENSOR_PARAMS.clear();
				TENSOR_PARAMS.putFloat(1f / w).putFloat(1f / h).putFloat(0f).putFloat(0f).flip();
				ShadeRender.pass(c.enc(), psoTensor, tensor, ShadeRender.DONT_CARE, new long[] {scene}, TENSOR_PARAMS, "mcopt shade: painterly tensor");
			}
			PARAMS.clear();
			// p: x brush radius (px), y painterly strength, z paper grain, w the distance (blocks) where the brush has shrunk to
			// its smallest. q: xy the live part of the depth, w 1 = the depth is this frame's jittered raster.
			// r: the painted sky's own settings (x the strokes' count, y the strength, z the wander, w 1 = Distant Horizons active).
			boolean dhOn = mcopt.metal.DhCompat.loaded();
			PARAMS.putFloat(Fantasy.brushRadius()).putFloat(Fantasy.painterly()).putFloat(Fantasy.grain())
				.putFloat(Fantasy.v("paintFade", 96f, 16f, 512f))
				.putFloat(qx).putFloat(qy).putFloat(0f).putFloat(live ? 1f : 0f)
				.putFloat(skyOn ? Fantasy.paintedSkyStrokes() : 0f).putFloat(Fantasy.paintedSky())
				.putFloat(Fantasy.paintedSkyWander()).putFloat(dhOn ? 1f : 0f).flip();
			long tensorTex = brushOn && tensor != 0 ? tensor : scene;
			ShadeRender.pass(c.enc(), psoPaint, painted, ShadeRender.DONT_CARE, new long[] {scene, tensorTex, c.depth()}, PARAMS,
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
		tensor = painted = 0;
	}

	private static boolean ready() {
		if (failed) return false;
		if (psoTensor != 0) return true;
		try {
			long t0 = ShadeCompile.now();
			library = ShadeRender.library(ShadeMsl.prelude() + ShadeMsl.resource("fantasy.metal"));
			psoTensor = ShadeRender.pipeline(library, "shade_painterly_vs", "shade_painterly_tensor", ShadeRender.RGBA16F, 0);
			psoPaint = ShadeRender.pipeline(library, "shade_painterly_vs", "shade_painterly", ShadeRender.RGBA16F, 0);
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
