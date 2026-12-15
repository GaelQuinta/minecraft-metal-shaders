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
import mcopt.metal.MetalBridge;
import org.lwjgl.system.MemoryUtil;

/** CORTAO: half-resolution opaque depth to next frame's ambient visibility. Render thread only. */
final class ShadeAo {
	private static final ByteBuffer PARAMS = ByteBuffer.allocateDirect(160).order(ByteOrder.LITTLE_ENDIAN); // AoParams
	private static final long[] HISTORY = new long[2];
	private static long cortao, prepass, bake, surface, table, debugPipeline;
	private static boolean baked, debug;
	private static int read, width, height, liveW, liveH, lastFrame;
	private static double x, y, z;
	private static boolean pending, valid, bound, failed, logged;
	/** The reader raises visibility to this power at 100%. Ambient and fill are a small share of daylight, so the
	 * physically scaled visibility barely shows; squared, creases read at normal viewing size. */
	static final float EXPONENT = 2f;
	private static float strength, blockLight;
	/** 0 Low (4 depth samples), 1 Normal (6), 2 High (12). */
	private static int tier;
	private static final String[] TIER_NAMES = {"Low", "Normal", "High"};

	private ShadeAo() {
	}

	/** Read on the render thread every frame, before choosing the opaque fragment stage. */
	static boolean requested(ShadeFrame f) {
		if (failed || !Live.b("mcopt.shade.ao", false) || f.dimension != ShadeFrame.DIM_OVERWORLD
			|| !Live.b("mcopt.shade.light2", ShadeConfig.LIGHT2)) return false;
		float amount = Live.f("mcopt.shade.ao.strength", 1f, 0f, 2f);
		debug = Live.b("mcopt.shade.ao.debug", false);
		if (amount <= 0f && !debug) return false;
		String q = Live.s("mcopt.shade.ao.quality", "normal");
		int quality = "low".equals(q) ? 0 : "high".equals(q) ? 2 : 1;
		if (tier != quality) {
			valid = false;
			logged = false;
		}
		blockLight = Live.f("mcopt.shade.ao.blockLight", 0.5f, 0f, 1f);
		strength = amount;
		tier = quality;
		return true;
	}

	/** Called after the terrain stages and this frame's world targets have been selected. */
	static void begin(boolean active, boolean sameWorld, int w, int h, ShadeFrame f) {
		pending = active && !failed;
		if (!pending) debug = false;
		valid &= pending && sameWorld && width == (w + 1) / 2 && height == (h + 1) / 2 && lastFrame + 1 == f.frameIndex
			&& Math.abs(f.cameraX - x) + Math.abs(f.cameraY - y) + Math.abs(f.cameraZ - z) <= 8;
		if (!valid) {
			// A quality change can invalidate history before PTGI takes over. The ring still carries its binding.
			if (bound) ShadeRender.resource(17, 0);
			bound = false;
			return;
		}
		// Previous live fraction of the allocation, two UNORM12 values exact in one float. Resizing
		// the DRS viewport leaves both textures allocated and the old depth in its original rectangle.
		int scaleX = Math.round(4095f * liveW / (2 * width));
		int scaleY = Math.round(4095f * liveH / (2 * height));
		ByteBuffer look = ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN);
		look.putFloat(ShadeLook.BOUNCE + 12, scaleX | scaleY << 12);
		// ShadeDims.pack clears these two lanes in the Overworld. AO never runs in the Nether or End.
		look.putFloat(ShadeLook.DIM_TINT + 4, EXPONENT * strength); // 100% = visibility squared
		look.putFloat(ShadeLook.DIM_TINT + 8, blockLight);
		ShadeRender.resource(17, HISTORY[read]);
		bound = true;
	}

	static boolean pending() {
		return pending;
	}

	private static void allocate(int w, int h) {
		if (cortao == 0 || (debug && debugPipeline == 0)) {
			String source = ShadeMsl.resource("ao.metal");
			boolean compile = cortao == 0;
			if (compile) source += ShadeMsl.resource("cortao.metal");
			long lib = ShadeRender.library(source);
			try {
				if (compile) {
					cortao = ShadeRender.pipeline(lib, "ao_vs", "cortao_fs", ShadeRender.RG16F, ShadeRender.BLEND_NONE);
					prepass = ShadeRender.computePipeline(lib, "cortao_pre");
					bake = ShadeRender.computePipeline(lib, "cortao_table");
					table = ShadeNative.aoTexture(24, 24 * 16, true);
				}
				if (debug && debugPipeline == 0)
					debugPipeline = ShadeRender.pipeline(lib, "ao_vs", "ao_debug", ShadeRender.RGBA8, ShadeRender.BLEND_NONE);
			} finally {
				MetalBridge.release(lib);
			}
		}
		boolean resized = width != w || height != h;
		if (resized) {
			ShadePost.retire(surface);
			surface = 0;
		}
		if (surface == 0) surface = ShadeNative.aoTexture(w, h, false);
		if (!resized) return;
		width = w;
		height = h;
		for (int i = 0; i < 2; i++) {
			ShadePost.retire(HISTORY[i]);
			HISTORY[i] = 0;
			HISTORY[i] = ShadeRender.texture(ShadeRender.RG16F, w, h, false, "mcopt shade: AO history " + i);
		}
	}

	static void render(Object encoder, long enc, long depth, int w, int h, int liveWidth, int liveHeight, ShadeFrame f) {
		pending = false;
		try {
			allocate((w + 1) / 2, (h + 1) / 2);
			int phase = f.frameIndex & 4095;
			PARAMS.clear(); // the debug pass leaves a 16-byte limit behind
			f.invViewProj.get(0, PARAMS);
			f.prevViewProj.get(64, PARAMS);
			// AoParams.size at byte 128 is also the native dispatch/viewport contract. Pass full-resolution
			// pixel counts so both odd-sized edge footprints and the previous frame's DRS rectangle survive.
			PARAMS.position(128);
			PARAMS.putFloat(liveWidth).putFloat(liveHeight).putFloat(valid ? liveW : 0).putFloat(valid ? liveH : 0);
			PARAMS.putFloat(phase * 0.618034f % 1f).putFloat(phase * 0.414214f % 1f).putFloat(phase).putFloat(tier);
			PARAMS.flip();
			if (ShadeNative.ao(enc, cortao, HISTORY[1 - read], ShadePost.sceneTexture(), depth, HISTORY[read],
				prepass, surface, baked ? 0 : bake, table, MemoryUtil.memAddress(PARAMS), PARAMS.remaining()) == 0) return;
			baked = true;
			MetalBridge.restorePass(encoder);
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
				System.out.println("[mcopt] shade: AO CORTAO " + TIER_NAMES[tier] + " " + ((liveW + 1) / 2) + "x" + ((liveH + 1) / 2) + " from opaque depth");
			}
		} catch (RuntimeException e) {
			failed = true; // begin drops the slot next frame, after this frame’s draw has finished encoding
			System.err.println("[mcopt] shade: AO disabled after failure: " + e);
		}
	}

	static void debug(long enc, long target, int w, int h, int frame) {
		if (!debug || !valid || lastFrame != frame) return;
		PARAMS.clear();
		PARAMS.putFloat(0.5f * liveW / w).putFloat(0.5f * liveH / h).putFloat((liveW - 1) / 2).putFloat((liveH - 1) / 2).flip();
		ShadeRender.passPlain(enc, debugPipeline, target, ShadeRender.DONT_CARE, new long[] {HISTORY[read]}, PARAMS, false, "mcopt shade: AO visibility");
	}
}
