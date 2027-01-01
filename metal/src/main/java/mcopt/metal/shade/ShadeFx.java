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

import java.lang.ref.WeakReference;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.Iterator;
import mcopt.metal.MetalBridge;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.player.LocalPlayer;
import net.minecraft.world.effect.MobEffectInstance;
import net.minecraft.world.effect.MobEffects;
import org.lwjgl.system.MemoryUtil;

/**
 * Gameplay screen effects (mcopt.shade.fx.*, all off by default): a red flash when hurt, a draining picture at low
 * health, ripples on entering water, droplets on leaving it or standing in the rain, and heat haze while burning. With every setting at 0 it
 * holds nothing; with nothing to show it encodes no pass. See docs/dev/GAMEPLAY_FX.md.
 */
final class ShadeFx {
	private static final float HURT_SECONDS = 0.5f, RIPPLE_SECONDS = 2.2f, FILM_SECONDS = 0.8f;

	private static boolean failed;
	private static long pso, outTex;
	private static int outW, outH;
	private static final ArrayList<long[]> RETIRED = new ArrayList<>();
	private static final ByteBuffer PARAMS = MemoryUtil.memAlloc(80 + ShadeDroplets.BYTES).order(ByteOrder.LITTLE_ENDIAN);
	private static final ShadeDroplets DROPS = new ShadeDroplets();
	private static final long[] TMP = new long[1];

	// what the player went through, tracked between frames (render thread only)
	private static WeakReference<LocalPlayer> lastPlayer = new WeakReference<>(null);
	private static WeakReference<ClientLevel> lastLevel = new WeakReference<>(null);
	private static long lastNanos;
	private static int lastHurtTime;
	private static boolean wasUnder;
	private static float time, hurtAge = HURT_SECONDS, low, beatPhase, fire, poison, wither;
	private static float dryFor, wetFor, rippleAge = RIPPLE_SECONDS, filmAge = FILM_SECONDS, filmAmount, seed;

	private ShadeFx() {
	}

	private static float setting(String name) {
		return Live.f("mcopt.shade.fx." + name, 0f, 0f, 2f);
	}

	private static void reset(LocalPlayer player, ClientLevel level, boolean under) {
		lastPlayer = new WeakReference<>(player);
		lastLevel = new WeakReference<>(level);
		lastNanos = 0;
		lastHurtTime = player.hurtTime;
		wasUnder = under;
		hurtAge = HURT_SECONDS;
		rippleAge = RIPPLE_SECONDS;
		filmAge = FILM_SECONDS;
		DROPS.clear();
		low = fire = poison = wither = beatPhase = dryFor = wetFor = 0f;
	}

	private static void retire(long handle, long frame) {
		if (handle != 0) RETIRED.add(new long[] {handle, frame + 8});
	}

	private static void release(long frame) {
		retire(outTex, frame);
		outTex = 0;
		outW = outH = 0;
	}

	private static void drainRetired(long frame) {
		Iterator<long[]> it = RETIRED.iterator();
		while (it.hasNext()) {
			long[] entry = it.next();
			if (frame >= entry[1]) {
				MetalBridge.release(entry[0]);
				it.remove();
			}
		}
	}

	private static boolean ensurePipeline() {
		if (pso != 0) return true;
		try {
			long lib = ShadeRender.library(ShadeMsl.resource("fx.metal"));
			try {
				pso = ShadeRender.pipeline(lib, "shade_fx_vs", "shade_fx_fs", ShadeRender.RG11B10F, ShadeRender.BLEND_NONE);
			} finally {
				MetalBridge.release(lib);
			}
			return true;
		} catch (RuntimeException e) {
			failed = true;
			System.out.println("[mcopt] shade: gameplay effects unavailable: " + e);
			return false;
		}
	}

	private static float approach(float value, float target, float dt, float seconds) {
		float next = value + (target - value) * (1f - (float) Math.exp(-dt / seconds));
		return target == 0f && next < 0.004f ? 0f : next;
	}

	/** 0 without the effect; else stronger with a higher level and with less health left. */
	private static float affliction(MobEffectInstance effect, LocalPlayer player) {
		if (effect == null || player.getHealth() <= 0f) return 0f;
		float missing = 1f - Math.clamp(player.getHealth() / Math.max(1f, player.getMaxHealth()), 0f, 1f);
		return Math.min(1f, 0.4f + 0.2f * effect.getAmplifier() + 0.45f * missing);
	}

	/** A heart's double thump: phase 0..1 of one beat. */
	private static float thump(float phase, float at) {
		float d = Math.abs(phase - at);
		d = Math.min(d, 1f - d) / 0.07f;
		return (float) Math.exp(-d * d);
	}

	/**
	 * Draws the effects over the finished HDR world. Returns {@code scene} unchanged when there is nothing to show;
	 * otherwise a texture of the picture's own size.
	 */
	static long apply(long enc, long scene, int liveW, int liveH, boolean resolved, long frame) {
		drainRetired(frame);
		float hurtSet = setting("hurt"), lowSet = setting("lowHealth"), rippleSet = setting("ripples");
		float dropSet = setting("droplets"), fireSet = setting("fire");
		float poisonSet = setting("poison"), witherSet = setting("wither");
		if (failed || hurtSet + lowSet + rippleSet + dropSet + fireSet + poisonSet + witherSet <= 0f) {
			if (outTex != 0) release(frame);
			lastPlayer.clear();
			lastLevel.clear();
			return scene;
		}
		Minecraft mc = Minecraft.getInstance();
		LocalPlayer player = mc == null ? null : mc.player;
		if (player == null || mc.level == null || player.level() != mc.level) {
			lastPlayer.clear();
			lastLevel.clear();
			return scene;
		}
		if (!ensurePipeline()) return scene;
		int w = resolved ? ShadeRender.width(scene) : liveW;
		int h = resolved ? ShadeRender.height(scene) : liveH;
		if (w <= 0 || h <= 0) return scene;
		float aspect = (float) w / h;

		ShadeFrame f = ShadeFrameUpdater.FRAME;
		boolean under = f.underwater;
		if (player != lastPlayer.get() || mc.level != lastLevel.get()) reset(player, mc.level, under);
		long now = System.nanoTime();
		float dt = lastNanos == 0 || mc.isPaused() ? 0f : Math.min((now - lastNanos) * 1e-9f, 0.1f);
		lastNanos = now;
		time = (time + dt) % 600f;

		// hurt: hurtTime jumps up on each hit, then counts down in ticks
		if (player.hurtTime > lastHurtTime) hurtAge = 0f;
		else hurtAge = Math.min(hurtAge + dt, HURT_SECONDS);
		lastHurtTime = player.hurtTime;
		float fade = 1f - hurtAge / HURT_SECONDS;
		float hurt = fade * fade * Math.min(1f, hurtAge / 0.04f + 0.4f) * hurtSet;

		// low health: starts at the chosen number of hearts and deepens to the last half heart
		float health = player.getHealth();
		float start = 2f * Live.f("mcopt.shade.fx.lowHealth.hearts", 3f, 1f, 8f);
		float target = health > 0f && health <= start ? 0.4f + 0.6f * Math.min(1f, (start - health) / Math.max(1f, start - 1f)) : 0f;
		low = approach(low, target, dt, 0.35f);
		poison = approach(poison, affliction(player.getEffect(MobEffects.POISON), player), dt, 0.45f);
		wither = approach(wither, affliction(player.getEffect(MobEffects.WITHER), player), dt, 0.45f);
		beatPhase = (beatPhase + dt * (0.9f + 0.8f * Math.max(low, Math.max(poison, wither)))) % 1f;
		float beat = thump(beatPhase, 0f) + 0.6f * thump(beatPhase, 0.24f);

		fire = approach(fire, player.isOnFire() && !under ? 1f : 0f, dt, player.isOnFire() ? 0.15f : 0.3f);

		// water: a short memory on both sides, so bobbing at the surface doesn't restart the effects every frame
		if (under) {
			if (!wasUnder && dryFor > 0.35f) {
				rippleAge = 0f;
				seed = (seed + 0.618034f) % 1f;
			}
			if (!wasUnder) wetFor = 0f;
			wetFor += dt;
			filmAge = FILM_SECONDS;
			DROPS.clear(); // washed off
		} else {
			if (wasUnder) {
				if (wetFor > 0.25f && f.fogType != ShadeFrame.FOG_LAVA) {
					filmAge = 0f;
					filmAmount = Math.clamp(wetFor / 1.5f, 0.5f, 1f);
					if (dropSet > 0f) DROPS.splash(filmAmount * dropSet, aspect);
					seed = (seed + 0.618034f) % 1f;
				}
				rippleAge = RIPPLE_SECONDS;
				dryFor = 0f;
			}
			dryFor += dt;
		}
		wasUnder = under;
		rippleAge = Math.min(rippleAge + dt, RIPPLE_SECONDS);
		filmAge = Math.min(filmAge + dt, FILM_SECONDS);

		// drops on the lens: left by a dive, or landing while the camera stands in the rain
		if (dropSet > 0f) {
			boolean inRain = !under && f.rainOnCamera;
			DROPS.update(dt, inRain ? f.rain : 0f, f.thunder, dropSet, aspect, Live.b("mcopt.shade.fx.droplets.sag", false));
		} else {
			DROPS.clear();
		}

		float lowAmount = Math.min(1f, low * lowSet);
		float ripple = rippleAge < RIPPLE_SECONDS ? rippleSet : 0f;
		float film = filmAge < FILM_SECONDS ? filmAmount * dropSet : 0f;
		float heat = fire * fireSet;
		float sick = Math.min(1f, poison * poisonSet), rot = Math.min(1f, wither * witherSet);
		if (hurt <= 0f && lowAmount <= 0f && ripple <= 0f && film <= 0f && DROPS.isEmpty() && heat <= 0f && sick <= 0f && rot <= 0f) return scene;

		try {
			if (outTex == 0 || w != outW || h != outH) {
				release(frame);
				outTex = ShadeRender.texture(ShadeRender.RG11B10F, w, h, false, "mcopt fx: out");
				outW = w;
				outH = h;
			}
			PARAMS.clear();
			PARAMS.putFloat(hurt).putFloat(lowAmount).putFloat(beat).putFloat(time);
			PARAMS.putFloat(rippleAge).putFloat(ripple).putFloat(filmAge).putFloat(film);
			PARAMS.putFloat(heat).putFloat(aspect).putFloat(seed).putFloat(sick);
			// an unresolved scene is drawn into a live sub-rect of a larger target
			PARAMS.putFloat(resolved ? 1f : (float) liveW / ShadeRender.width(scene))
				.putFloat(resolved ? 1f : (float) liveH / ShadeRender.height(scene)).putFloat(rot)
				.putFloat(DROPS.count());
			// extra.x: droplet shine (mcopt.shade.fx.droplets.shine, live, default on = the released look)
			PARAMS.putFloat(Live.b("mcopt.shade.fx.droplets.shine", true) ? 1f : 0f).putFloat(0f).putFloat(0f).putFloat(0f);
			DROPS.pack(PARAMS, aspect);
			PARAMS.flip();
			TMP[0] = scene;
			ShadeRender.passPlain(enc, pso, outTex, ShadeRender.DONT_CARE, TMP, PARAMS, false, "mcopt shade: gameplay effects");
			return outTex;
		} catch (RuntimeException e) {
			failed = true;
			System.out.println("[mcopt] shade: gameplay effects failed: " + e);
			return scene;
		}
	}
}
