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
import mcopt.metal.shade.dh.ShadeDh;
import org.lwjgl.system.MemoryUtil;

/** CORTAO: half-resolution opaque depth to next frame's ambient visibility. Render thread only. */
final class ShadeAo {
	private static final ByteBuffer PARAMS = ByteBuffer.allocateDirect(176).order(ByteOrder.LITTLE_ENDIAN); // AoParams, then ContactParams.light
	private static final long[] HISTORY = new long[2];
	// The optional RGB history follows the same index, reprojection and reset rules as visibility.
	private static final long[] LIGHT = new long[2];
	private static boolean ssgi, normal, lightBound;
	// mcopt.shade.ao.contact (contact.metal): no history, so one texture for the march and one for the filtered result.
	private static long march, smooth, marched, touch;
	private static boolean contact, contactReady, contactBound, contactFailed;
	private static float contactStrength;
	private static float gain;
	private static int radius;
	private static final Pipelines VANILLA = new Pipelines(), DH = new Pipelines();
	private static long filtered, bake, surface, table, debugPipeline;
	private static long dhDepth;
	private static int dhWidth, dhHeight;
	private static boolean attachedDh, capturedDh, historyDh, visibility;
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
	static int requested(ShadeFrame f) {
		if (failed || f.dimension != ShadeFrame.DIM_OVERWORLD) return 0;
		boolean ao = Live.b("mcopt.shade.ao", false);
		boolean bounce = Live.b("mcopt.shade.ssgi", false);
		if ((!ao && !bounce) || !Live.b("mcopt.shade.light2", ShadeConfig.LIGHT2)) return 0;
		strength = ao ? Live.f("mcopt.shade.ao.strength", 1f, 0f, 2f) : 0f;
		debug = ao && Live.b("mcopt.shade.ao.debug", false);
		ao &= strength > 0f || debug;
		gain = bounce ? Live.f("mcopt.shade.ssgi.strength", 1f, 0f, 2f) : 0f;
		bounce &= gain > 0f;
		if (!ao && !bounce) return 0;
		boolean normalTier = bounce && !"low".equals(Live.s("mcopt.shade.ssgi.quality", "normal"));
		// Preserve the chosen AO pattern when sharing. Standalone bounce chooses its own 4 or 6 samples.
		String q = ao ? Live.s("mcopt.shade.ao.quality", "normal") : normalTier ? "normal" : "low";
		int quality = "low".equals(q) ? 0 : "high".equals(q) ? 2 : 1;
		int reach = bounce ? Math.round(16f * Live.f("mcopt.shade.ssgi.radius", 4f, 2f, 6f)) : 0;
		if (tier != quality || ssgi != bounce || normal != normalTier || radius != reach || visibility != ao) {
			valid = false;
			logged = false;
		}
		contactStrength = !contactFailed && !debug && Live.b("mcopt.shade.ao.contact", false) ? Live.f("mcopt.shade.ao.contact.strength", 1f, 0f, 1f) : 0f;
		if (contact != contactStrength > 0f) logged = false;
		contact = contactStrength > 0f;
		blockLight = ao ? Live.f("mcopt.shade.ao.blockLight", 0.5f, 0f, 1f) : 0f;
		radius = reach;
		visibility = ao;
		ssgi = bounce;
		normal = normalTier;
		tier = quality;
		return ShadeMsl.AO | (ssgi ? ShadeMsl.SSGI : 0);
	}

	/** Called after the terrain stages and this frame's world targets have been selected. */
	static void begin(boolean active, boolean sameWorld, int w, int h, ShadeFrame f) {
		pending = active && !failed;
		attachedDh = capturedDh = false;
		if (dhDepth != 0 && (!pending || !ShadeDh.aoAvailable())) {
			ShadePost.retire(dhDepth);
			dhDepth = 0;
		}
		if (!pending) debug = false;
		valid &= pending && sameWorld && width == (w + 1) / 2 && height == (h + 1) / 2 && lastFrame + 1 == f.frameIndex
			&& Math.abs(f.cameraX - x) + Math.abs(f.cameraY - y) + Math.abs(f.cameraZ - z) <= 8;
		if (!valid) {
			// A quality change, resize, or jump can invalidate history before PTGI takes over. Clear both slots.
			if (bound) ShadeRender.resource(17, 0);
			bound = false;
			if (lightBound) ShadeRender.resource(18, 0);
			lightBound = false;
			if (contactBound) ShadeRender.resource(19, 0);
			contactBound = false;
			return;
		}
		if (lightBound && !ssgi) {
			ShadeRender.resource(18, 0);
			lightBound = false;
		}
		boolean touched = contact && contactReady; // the previous frame wrote it
		if (contactBound && !touched) {
			ShadeRender.resource(19, 0);
			contactBound = false;
		}
		// Previous live fraction of the allocation, two UNORM12 values exact in one float. Resizing
		// the DRS viewport leaves both textures allocated and the old depth in its original rectangle.
		int scaleX = Math.round(4095f * liveW / (2 * width));
		int scaleY = Math.round(4095f * liveH / (2 * height));
		ByteBuffer look = ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN);
		look.putFloat(ShadeLook.BOUNCE + 12, scaleX | scaleY << 12);
		// ShadeDims.pack clears these two lanes in the Overworld. AO never runs in the Nether or End.
		look.putFloat(ShadeLook.DIM_TINT + 4, EXPONENT * strength); // 100% = visibility squared
		look.putFloat(ShadeLook.DIM_TINT + 8, blockLight + (touched ? 2 * Math.round(100f * contactStrength) : 0));
		if (strength > 0f && Live.b("mcopt.shade.ao.specular", false)) look.putFloat(ShadeLook.SURFACE_FX, 1f);
		ShadeRender.resource(17, HISTORY[read]);
		bound = true;
		if (touched) {
			ShadeRender.resource(19, touch);
			contactBound = true;
		}
		if (ssgi) {
			look.putFloat(ShadeLook.DIM_TINT, gain); // x is fog density in other dimensions only
			ShadeRender.resource(18, filtered);
			lightBound = true;
		}
	}

	static boolean pending() {
		return pending;
	}

	/** The source of the visibility passes, or with bounce of the joint pass and its filter (ShadeCompile's warm-up builds both too). */
	static String source(boolean bounce, boolean dh) {
		return (dh ? "#define CORTAO_DH\n" : "") + ShadeMsl.resource("ao.metal") + (bounce ? "\n#define SSGI_PASS\n" : "") + ShadeMsl.resource("cortao.metal")
			+ (bounce ? ShadeMsl.resource("ssgi.metal") : "");
	}

	static boolean dhAttached() {
		return attachedDh;
	}

	static void dhOpaqueDraw() {
		if (capturedDh || !ShadeDh.aoAvailable()) return;
		try {
			DH.prepare(true);
			capturedDh = true;
		} catch (RuntimeException e) {
			ShadeDh.disableAo();
			System.err.println("[mcopt] shade: DH AO capture disabled: " + e);
		}
		checkSource();
	}

	/** Before the first DH reader and again before solid terrain, including frames without DH draws. */
	static void checkSource() {
		if (valid && historyDh != capturedDh) {
			valid = false;
			ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN).putFloat(ShadeLook.BOUNCE + 12, 0);
		}
	}

	/** Cleared once per frame, then loaded across DH's opaque batches and preserved by transparent draws. */
	static long captureDh(int w, int h) {
		if (dhDepth == 0 || dhWidth != w || dhHeight != h) {
			ShadePost.retire(dhDepth);
			dhDepth = 0;
			try {
				dhDepth = ShadeRender.texture(ShadeRender.R32F, w, h, false, "mcopt shade: DH opaque view depth");
			} catch (RuntimeException e) {
				ShadeDh.disableAo();
				System.err.println("[mcopt] shade: DH AO capture disabled: " + e);
				return 0;
			}
			dhWidth = w;
			dhHeight = h;
		}
		attachedDh = true;
		return dhDepth;
	}

	static int dhFormat() {
		return ssgi ? ShadeDh.SSGI_DEPTH : ShadeDh.AO_DEPTH;
	}

	// Only the prepass reads raw depth. The joint pass consumes its packed surface and the
	// filter consumes the joint pass's linear depth. Keep all three on the same depth source.
	private static final class Pipelines {
		long prepass, cortao, joint, spatial;

		void prepare(boolean dh) {
			boolean compile = (ssgi ? joint : cortao) == 0;
			if (!compile && (!debug || debugPipeline != 0)) return;
			long lib = ShadeRender.library(compile ? source(ssgi, dh) : ShadeMsl.resource("ao.metal"));
			try {
				if (prepass == 0) prepass = ShadeRender.computePipeline(lib, "cortao_pre");
				if (table == 0) {
					bake = ShadeRender.computePipeline(lib, "cortao_table");
					table = ShadeNative.aoTexture(24, 24 * 16, 1);
				}
				if (compile && ssgi) {
					joint = ShadeRender.pipeline(lib, "ao_vs", "ssgi_fs", ShadeRender.RG16F, ShadeRender.BLEND_NONE);
					spatial = ShadeRender.pipeline(lib, "ao_vs", "ssgi_filter", ShadeRender.RGBA16F, ShadeRender.BLEND_NONE);
				} else if (compile) {
					cortao = ShadeRender.pipeline(lib, "ao_vs", "cortao_fs", ShadeRender.RG16F, ShadeRender.BLEND_NONE);
				}
				if (debug && debugPipeline == 0)
					debugPipeline = ShadeRender.pipeline(lib, "ao_vs", "ao_debug", ShadeRender.RGBA8, ShadeRender.BLEND_NONE);
			} finally {
				MetalBridge.release(lib);
			}
		}
	}

	private static void allocate(int w, int h) {
		boolean resized = width != w || height != h;
		if (resized) {
			ShadePost.retire(surface);
			surface = 0;
			for (int i = 0; i < 2; i++) {
				ShadePost.retire(LIGHT[i]);
				LIGHT[i] = 0;
			}
			ShadePost.retire(filtered);
			filtered = 0;
			ShadePost.retire(marched);
			ShadePost.retire(touch);
			marched = touch = 0;
			contactReady = false;
		}
		if (surface == 0) surface = ShadeNative.aoTexture(w, h, 0);
		if (ssgi && LIGHT[0] == 0) {
			for (int i = 0; i < 2; i++)
				LIGHT[i] = ShadeRender.texture(ShadeRender.RGBA16F, w, h, false, "mcopt shade: SSGI history " + i);
		}
		if (ssgi && filtered == 0)
			filtered = ShadeRender.texture(ShadeRender.RGBA16F, w, h, false, "mcopt shade: filtered SSGI");
		if (contact) {
			try {
				allocateContact(w, h);
			} catch (RuntimeException e) {
				contact = contactReady = false;
				contactFailed = true; // the AO and the bounce light carry on without it
				System.err.println("[mcopt] shade: contact shadows disabled after failure: " + e);
			}
		}
		if (!resized) return;
		width = w;
		height = h;
		for (int i = 0; i < 2; i++) {
			ShadePost.retire(HISTORY[i]);
			HISTORY[i] = 0;
			HISTORY[i] = ShadeRender.texture(ShadeRender.RG16F, w, h, false, "mcopt shade: AO history " + i);
		}
	}

	private static void allocateContact(int w, int h) {
		if (marched == 0) marched = ShadeNative.aoTexture(w, h, 2);
		if (touch == 0) touch = ShadeNative.aoTexture(w, h, 2);
		if (smooth == 0) {
			long lib = ShadeRender.library(ShadeMsl.resource("ao.metal") + ShadeMsl.resource("cortao.metal") + ShadeMsl.resource("contact.metal"));
			try {
				march = ShadeRender.computePipeline(lib, "contact_march");
				smooth = ShadeRender.computePipeline(lib, "contact_filter");
			} finally {
				MetalBridge.release(lib);
			}
		}
	}

	static void render(Object encoder, long enc, long depth, int w, int h, int liveWidth, int liveHeight, ShadeFrame f) {
		pending = false;
		try {
			Pipelines pipes = capturedDh ? DH : VANILLA;
			if (!capturedDh) VANILLA.prepare(false);
			allocate((w + 1) / 2, (h + 1) / 2);
			int phase = f.frameIndex & 4095;
			PARAMS.clear(); // the debug pass leaves a 16-byte limit behind
			f.invViewProj.get(0, PARAMS);
			f.prevViewProj.get(64, PARAMS);
			// AoParams.size at byte 128 is also the native dispatch/viewport contract. Pass full-resolution
			// pixel counts so both odd-sized edge footprints and the previous frame's DRS rectangle survive.
			PARAMS.position(128);
			PARAMS.putFloat(liveWidth).putFloat(liveHeight).putFloat(valid ? liveW : 0).putFloat(valid ? liveH : 0);
			// Low 12 bits: phase. Above: radius in sixteenths, Normal tier and bounce-only mode.
			int seed = phase | radius << 12 | (normal ? 1 << 20 : 0) | (visibility ? 0 : 1 << 21);
			PARAMS.putFloat(phase * 0.618034f % 1f).putFloat(phase * 0.414214f % 1f).putFloat(seed).putFloat(tier);
			for (int k = 0; k < 3; k++) PARAMS.putFloat(f.sky.lightDir[k]);
			PARAMS.putFloat(0f);
			PARAMS.flip();
			if (ShadeNative.ao(enc, ssgi ? pipes.joint : pipes.cortao, HISTORY[1 - read], ShadePost.sceneTexture(), depth,
				capturedDh ? dhDepth : 0, HISTORY[read], pipes.prepass, surface, baked ? 0 : bake, table,
				ssgi ? LIGHT[1 - read] : 0, ssgi ? LIGHT[read] : 0, ssgi ? pipes.spatial : 0, ssgi ? filtered : 0,
				contact ? march : 0, contact ? marched : 0, contact ? smooth : 0, contact ? touch : 0,
				MemoryUtil.memAddress(PARAMS), PARAMS.remaining()) == 0) return;
			baked = true;
			contactReady = contact;
			MetalBridge.restorePass(encoder);
			read = 1 - read;
			liveW = liveWidth;
			liveH = liveHeight;
			lastFrame = f.frameIndex;
			x = f.cameraX;
			y = f.cameraY;
			z = f.cameraZ;
			valid = true;
			if (!logged || historyDh != capturedDh) {
				logged = true;
				System.out.println("[mcopt] shade: AO CORTAO " + TIER_NAMES[tier] + " " + ((liveW + 1) / 2) + "x" + ((liveH + 1) / 2) + " from opaque depth"
					+ (capturedDh ? " + DH" : "") + (ssgi ? " + SSGI " + (normal ? "Normal" : "Low") : "") + (contact ? " + contact" : ""));
			}
			historyDh = capturedDh;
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
