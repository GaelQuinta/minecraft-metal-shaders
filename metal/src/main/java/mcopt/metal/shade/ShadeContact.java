// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
package mcopt.metal.shade;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import mcopt.metal.MetalBridge;
import org.joml.Matrix4fc;
import org.joml.Vector3f;
import org.lwjgl.system.MemoryUtil;

/**
 * (mcopt.shade.contactShadows) Contact shadows: the screen-space half resolution pass that marches the opaque depth buffer
 * toward the sun (contact.metal), and the lane the terrain's reader finds its result in. Render thread only.
 *
 * <p>One pass after this frame's opaque stage, over half its pixels, and the terrain reads the *previous* frame's result
 * reprojected exactly as it reads the AO history (terrain_own.metal): the pass cannot run before the terrain (there is no
 * depth yet) and the terrain cannot read the depth buffer it draws into. That is the AO pass's own arrangement, and it is
 * why a camera that jumps drops the history rather than smearing it.
 *
 * <p>The march happens in the previous frame's screen space: the light's screen direction and its recession per pixel are
 * worked out here from this frame's matrices, which differ from the ones the depth was made with only by the camera's own
 * movement (the same movement the reader reprojects away for the receiver).
 *
 * <p>Its parameters ride in ShadeLook.lookExtra2, which the End's black hole left free: x is the strength (0 = off, the
 * world stage's compare costs what it did), y the live rectangle as two 12-bit fractions of the allocation (the AO history's
 * convention, bounce.w), z, w unused.
 */
final class ShadeContact {
	/** ContactParams: inverseVP, size, march, geometry. */
	private static final ByteBuffer PARAMS = ByteBuffer.allocateDirect(112).order(ByteOrder.LITTLE_ENDIAN);
	private static final long[] HISTORY = new long[2];
	private static final Vector3f lightView = new Vector3f();
	private static int read, width, height, liveW, liveH, lastFrame;
	private static double x, y, z;
	private static boolean pending, valid, bound, failed, logged;
	private static long pipeline;
	private static float strength;
	private static int steps;
	private static float range;

	private ShadeContact() {
	}

	/** True when the terrain stage must be the one with the AO history (this pass's reader lives in it). */
	static boolean on() {
		return Live.b("mcopt.shade.contactShadows", false) && Live.b("mcopt.shade.light2", ShadeConfig.LIGHT2);
	}

	/** Read on the render thread every frame, before choosing the opaque fragment stage; publishes the look's lanes. */
	static boolean requested(ShadeFrame f) {
		if (failed || f.dimension != ShadeFrame.DIM_OVERWORLD || !on()) {
			strength = 0f;
			return false;
		}
		strength = Live.f("mcopt.shade.contactShadows.strength", 1f, 0f, 2f);
		steps = Math.round(Live.f("mcopt.shade.contactShadows.steps", 10f, 4f, 16f));
		range = Live.f("mcopt.shade.contactShadows.range", 40f, 8f, 96f);
		return strength > 0f;
	}

	/** Called with the AO pass's own begin: same targets, same history rules. */
	static void begin(boolean active, boolean sameWorld, int w, int h, ShadeFrame f) {
		pending = active && strength > 0f && !failed;
		if (!pending) {
			if (bound) ShadeRender.resource(19, 0);
			bound = false;
			return;
		}
		valid &= sameWorld && width == (w + 1) / 2 && height == (h + 1) / 2 && lastFrame + 1 == f.frameIndex
			&& Math.abs(f.cameraX - x) + Math.abs(f.cameraY - y) + Math.abs(f.cameraZ - z) <= 8;
		if (!valid) {
			if (bound) ShadeRender.resource(19, 0);
			bound = false;
			return;
		}
		// The reader's rectangle, as the AO history publishes it: the live part of the allocation in two 12-bit fractions.
		int scaleX = Math.round(4095f * liveW / (2 * width));
		int scaleY = Math.round(4095f * liveH / (2 * height));
		ByteBuffer look = ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN);
		look.putFloat(ShadeLook.LOOK_EXTRA2 + 4, strength);
		look.putFloat(ShadeLook.LOOK_EXTRA2 + 8, scaleX | scaleY << 12);
		ShadeRender.resource(19, HISTORY[read]);
		bound = true;
	}

	static boolean pending() {
		return pending;
	}

	static void render(Object encoder, long enc, long depth, int w, int h, int liveWidth, int liveHeight, ShadeFrame f) {
		pending = false;
		try {
			allocate((w + 1) / 2, (h + 1) / 2);
			// The light in view space: its screen direction and its recession per pixel of the march (contact.metal).
			float[] l = f.sky.lightDir;
			lightView.set(l[0], l[1], l[2]);
			f.view.transformDirection(lightView);
			float hw = 0.5f * liveWidth, hh = 0.5f * liveHeight;
			float dx = f.proj.m00() * lightView.x * hw, dy = f.proj.m11() * lightView.y * hh;
			float s = (float) Math.sqrt(dx * dx + dy * dy);
			float stepPx = Math.max(range / Math.max(steps, 1), 1f);
			float dirX = 1f, dirY = 0f, recede = 0f, gain = strength;
			if (s > 1e-4f) {
				// Texture pixels: y grows downward, as the depth buffer's rows do.
				dirX = dx / s;
				dirY = -dy / s;
				recede = -lightView.z / s; // the light's view depth per pixel of march, at unit depth
			} else gain = 0f; // the light is within a few degrees of the screen plane: nothing along it is on screen
			PARAMS.clear();
			f.invViewProj.get(0, PARAMS);
			PARAMS.position(64);
			PARAMS.putFloat(liveWidth).putFloat(liveHeight).putFloat(0f).putFloat(0f);
			PARAMS.putFloat(steps).putFloat(stepPx).putFloat(0.02f).putFloat(0.6f); // bias, thickness (blocks)
			PARAMS.putFloat(dirX).putFloat(dirY).putFloat(recede).putFloat(gain);
			PARAMS.flip();
			if (pipeline == 0) return;
			long[] textures = {depth};
			ShadeRender.pass(enc, pipeline, HISTORY[1 - read], ShadeRender.DONT_CARE, textures, PARAMS, "mcopt shade: contact shadows");
			MetalBridge.restorePass(encoder);
			ShadeRender.resource(19, HISTORY[1 - read]);
			read = 1 - read;
			liveW = liveWidth;
			liveH = liveHeight;
			lastFrame = f.frameIndex;
			x = f.cameraX;
			y = f.cameraY;
			z = f.cameraZ;
			valid = true;
			if (!logged) {
				logged = true;
				System.out.println("[mcopt] shade: contact shadows " + steps + " steps, " + ((int) range) + " px, " + ((liveW + 1) / 2) + "x"
					+ ((liveH + 1) / 2) + " from opaque depth");
			}
		} catch (RuntimeException e) {
			failed = true; // begin drops the slot next frame, after this frame's draw has finished encoding
			System.err.println("[mcopt] shade: contact shadows disabled after failure: " + e);
		}
	}

	private static void allocate(int w, int h) {
		if (pipeline == 0) {
			long lib = ShadeRender.library(ShadeMsl.resource("contact.metal"));
			try {
				// RG (not R): R visibility, G the receiver's linear view depth for the reader's history rejection.
				pipeline = ShadeRender.pipeline(lib, "contact_vs", "contact_fs", ShadeRender.RG16F, ShadeRender.BLEND_NONE);
			} finally {
				MetalBridge.release(lib);
			}
		}
		boolean resized = width != w || height != h;
		if (resized) {
			for (int i = 0; i < 2; i++) {
				ShadePost.retire(HISTORY[i]);
				HISTORY[i] = 0;
			}
			width = w;
			height = h;
		}
		for (int i = 0; i < 2; i++)
			if (HISTORY[i] == 0) HISTORY[i] = ShadeRender.texture(ShadeRender.RG16F, w, h, false, "mcopt shade: contact shadows " + i);
	}
}
