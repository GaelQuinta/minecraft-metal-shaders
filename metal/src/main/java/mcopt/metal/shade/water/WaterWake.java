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
package mcopt.metal.shade.water;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import mcopt.metal.MetalBridge;
import mcopt.metal.shade.Live;
import mcopt.metal.shade.ShadeRender;
import mcopt.metal.shade.ShadeSettings;

/**
 * Water that reacts to the player (roadmap item 10, docs/research/packs/comparison-2026-12.md; the same idea as Eclipse's "water
 * wave simulation"): a small height field around the eye, a 2D wave equation stepped on the GPU at 60 Hz, that the player's
 * movement on the water surface stirs. {@code water.metal} has the step ({@code shade_water_wake_fs}) and the reading
 * ({@code shadeWaterWakeIn}, added to the baked waves' slope and height in {@code shadeWaterNormal}); this class decides when it
 * runs, where the grid sits and where the player stirs it.
 *
 * <ul>
 * <li>Grid: {@link #SIZE}^2 texels over {@link #EXTENT} blocks (1/8 block per texel), snapped to whole texels around the eye, so
 *     scrolling it never resamples: the step reads its previous state shifted by the whole texels the eye moved.</li>
 * <li>Time: fixed 60 Hz steps from a time accumulator (at most 3 a frame). A frame that owes no step only runs a shift-only pass when the grid moves or resets
 *     (time step 0), so the grid always matches the {@code ShadeWaterParams.wake} this frame sends.</li>
 * <li>Stirring: while the player (or the vehicle they ride) is on a water surface, a small disc of pressure at their position each step,
 *     larger and stronger the faster they move. Entering or leaving the surface adds a splash: one bigger dent that rebounds into rings.</li>
 * <li>Waves: slow (~1.125 blocks/s at 100 %) and long-lived (a few seconds), so a moving player leaves a trail that curves where they turned.</li>
 * <li>Idle: {@link #IDLE} seconds after the last stirring the sim stops and its parameters go to 0 (no pass, no sampling); the
 *     next stirring starts from calm water.</li>
 * </ul>
 * Flags: {@code mcopt.shade.water.wakeCode} (true; startup: compiles the code in), {@code mcopt.shade.water.wake} (1, live 0..3:
 * strength, 0 = off; also off with the waves at 0). Water module only, with the wave bake.
 */
public final class WaterWake {
	public static final boolean CODE = ShadeWater.BAKE && Boolean.parseBoolean(System.getProperty("mcopt.shade.water.wakeCode", "true"));
	public static final int SIZE = 512;
	public static final float EXTENT = 64f;
	private static final float TEXEL = EXTENT / SIZE;
	private static final float STEP = 1f / 60f;
	private static final float SPRING = 0.0004f; // the spring's pull on the velocity (waves, not sound)
	// A boat is a bigger body than a player, so its wake is a little bigger: 30 % wider, 25 % harder; its splash (entering the water on a boat) alike
	private static final float BOAT_SIZE = 1.3f, BOAT_PUSH = 1.25f;
	private static final float DELTA = 0.3f; // the wave equation's time step at 100 % (stable below 1.4); the wave speed is DELTA / 2 texels a step: ~1.125 blocks/s
	private static final float IDLE = 14f;   // seconds of calm after the last stirring before the sim stops (waves last longer than they did)
	private static final ByteBuffer STEP_PARAMS = ByteBuffer.allocateDirect(64).order(ByteOrder.nativeOrder());

	private static final long[] TEX = new long[2];
	private static int cur;
	private static long pso;
	private static boolean failed;
	private static int retireFrames;

	private static boolean running;         // the sim holds something (false: the next pass starts from calm water)
	private static boolean haveOrigin;
	private static long originX, originZ;   // the grid's centre texel (world texel indices)
	private static long lastNanos;
	private static float accum, idle;
	private static double lastX, lastZ;
	private static boolean haveLast;
	private static float speed;             // the stirring entity's horizontal speed (blocks/s), smoothed

	// this frame's, from update() to simulate() and to the water params
	private static float strength, camRelX, camRelZ, delta, pDamp, vDamp;
	private static int shiftX, shiftZ;
	private static boolean restart, stirring;
	private static float stirX, stirZ, stirRadius, stirAmp;
	// a splash waiting for a real step (entering or leaving the water): radius (texels) and pressure
	private static float splashRadius, splashAmp;
	private static boolean wasOn;
	private static double lastY;
	private static float splashCooldown;

	private WaterWake() {
	}

	/** Read before touching the world, and at startup to prewarm only opted-in variants. */
	public static float setting() {
		return CODE && ShadeWater.ON && !failed && Live.b("mcopt.shade.water.wakeOn", false) && ShadeSettings.waves() > 0f
			? Live.f("mcopt.shade.water.wake", 1f, 0f, 3f) : 0f;
	}

	public static boolean active() {
		return strength > 0f;
	}

	static void stop() {
		strength = accum = splashRadius = splashCooldown = 0f;
		lastNanos = 0;
		haveLast = running = wasOn = false;
		// Let in-flight frames finish before releasing the two private textures. A quick toggle reuses them.
		if (TEX[0] != 0 && ++retireFrames >= 4) {
			ShadeWater.setWake(0);
			for (int i = 0; i < TEX.length; i++) {
				if (TEX[i] != 0) MetalBridge.release(TEX[i]);
				TEX[i] = 0;
			}
		}
	}

	/**
	 * Once per frame, before ShadeWater.frame (WaterFrame.update, which has the game types): the grid's place and what simulate() will run.
	 * (x, y, z): the player's, or their vehicle's, position; onSurface: on an exposed water surface; boat: riding a boat or raft (its wake is a
	 * little bigger than a player's).
	 */
	static void update(float k, double camX, double camZ, double x, double y, double z, boolean onSurface, boolean boat) {
		retireFrames = 0;
		strength = 0f;
		stirring = false;
		long now = System.nanoTime();
		float dt = lastNanos == 0 ? 0f : clamp((now - lastNanos) * 1e-9f, 0f, 0.1f);
		lastNanos = now;
		boolean was = wasOn;
		wasOn = onSurface;
		float size = Live.f("mcopt.shade.water.wakeSize", 1f, 0.25f, 3f);       // the disc's size
		float waveSpeed = Live.f("mcopt.shade.water.wakeSpeed", 1f, 0.25f, 2f); // how fast the ripples travel
		float life = Live.f("mcopt.shade.water.wakeLife", 1f, 0.25f, 3f);       // how long they last
		float splash = Live.f("mcopt.shade.water.splash", 1f, 0f, 3f);          // entering / leaving the water
		delta = DELTA * waveSpeed;
		pDamp = 1f - 0.003f / life;
		vDamp = 0.001f / life;
		float vy = 0f;
		if (haveLast && dt > 0f) {
			float inst = (float) Math.hypot(x - lastX, z - lastZ) / dt;
			speed += (Math.min(inst, 20f) - speed) * Math.min(1f, dt * 10f);
			vy = (float) ((y - lastY) / dt);
		} else {
			speed = 0f;
		}
		lastX = x;
		lastZ = z;
		lastY = y;
		boolean fresh = haveLast;
		haveLast = true;
		splashCooldown = Math.max(0f, splashCooldown - dt);
		boolean splashed = false;
		if (fresh && was != onSurface && splash > 0f && splashCooldown <= 0f) {
			// entering or leaving the surface: a dent (it rebounds into rings), bigger the harder the player hits or leaves it
			float hit = clamp(0.5f + Math.abs(vy) / 8f, 0.5f, 1.5f);
			splashRadius = (boat ? BOAT_SIZE : 1.0f) * size / TEXEL;
			splashAmp = -1.5f * hit * splash * (boat ? BOAT_PUSH * 0.9f : 1f);
			splashCooldown = 0.4f;
			splashed = true;
		}
		if (onSurface) {
			// wading is slow (2-4 blocks/s): the curve is nearly full at a walk. The pressure goes up with the square of it, so a slow
			// crawl doesn't pile the disc up on itself (numpy replica: peak slope ~0.2 from 1 block/s to sprinting, 0.02 at half a block/s)
			float s = 1f - (float) Math.exp(-speed / 2.2f);
			stirring = true;
			stirRadius = (0.35f + 0.2f * s) * (boat ? BOAT_SIZE : 1f) * size / TEXEL;
			stirAmp = (0.005f + 0.085f * s * s) * (boat ? BOAT_PUSH : 1f);
		}
		if (onSurface || splashed) idle = 0f;
		else idle += dt;
		if (!running && !stirring && !splashed) {
			return; // nothing to simulate
		}
		if (idle > IDLE) {
			running = false;
			return;
		}
		// the grid: snapped to whole texels around the eye
		long ox = (long) Math.floor(camX / TEXEL), oz = (long) Math.floor(camZ / TEXEL);
		restart = !running || !haveOrigin;
		if (!restart) {
			long dx = ox - originX, dz = oz - originZ;
			if (Math.abs(dx) > SIZE / 4 || Math.abs(dz) > SIZE / 4) restart = true; // teleported
			else {
				shiftX = (int) dx;
				shiftZ = (int) dz;
			}
		}
		if (restart) shiftX = shiftZ = 0;
		originX = ox;
		originZ = oz;
		haveOrigin = true;
		double cornerX = (ox - SIZE / 2) * (double) TEXEL, cornerZ = (oz - SIZE / 2) * (double) TEXEL;
		camRelX = (float) (camX - cornerX);
		camRelZ = (float) (camZ - cornerZ);
		stirX = (float) ((x - cornerX) / TEXEL);
		stirZ = (float) ((z - cornerZ) / TEXEL);
		accum = Math.min(accum + dt, STEP * 3f);
		strength = k;
		running = true;
	}

	private static float clamp(float v, float lo, float hi) {
		return v < lo ? lo : Math.min(v, hi);
	}

	/** The water's params (ShadeWater.frame): wake strength, 1 / extent, the eye's xz from the grid's corner. */
	static void params(ByteBuffer p, int offset) {
		p.putFloat(offset, strength).putFloat(offset + 4, 1f / EXTENT).putFloat(offset + 8, camRelX).putFloat(offset + 12, camRelZ);
	}

	/** The MSL defines the water module's prelude adds when the code is on. */
	public static String prelude() {
		return CODE ? "#define SHADE_WATER_WAKE 1\n#define SHADE_WATER_WAKE_SIZE " + SIZE + "\n#define SHADE_WATER_WAKE_EXTENT " + EXTENT + "\n" : "";
	}

	/** Once per frame, with the bake (ShadeFrameUpdater): this frame's steps, as full-screen passes into the ping-pong pair. */
	public static void simulate(long ctx, long enc) {
		if (!CODE || failed || strength <= 0f || enc == 0 || !running || !ShadeWater.ready(ctx)) return;
		try {
			if (TEX[0] == 0) {
				for (int i = 0; i < 2; i++) TEX[i] = ShadeRender.texture(ShadeRender.RGBA16F, SIZE, SIZE, false, "mcopt shade water: wake " + i);
			}
			if (pso == 0) {
				pso = ShadeRender.pipeline(ShadeWater.passLibrary(), "shade_fs_vs", "shade_water_wake_fs", ShadeRender.RGBA16F, ShadeRender.BLEND_NONE);
			}
			int steps = (int) (accum / STEP);
			accum -= steps * STEP;
			if (steps == 0 && !restart && shiftX == 0 && shiftZ == 0) return;
			int passes = Math.max(1, steps);
			for (int i = 0; i < passes; i++) {
				boolean first = i == 0;
				ByteBuffer b = STEP_PARAMS;
				boolean real = steps > 0;
				boolean sp = real && first && splashRadius > 0f; // the splash goes in with the first real step
				b.putFloat(0, first ? shiftX : 0f).putFloat(4, first ? shiftZ : 0f).putFloat(8, stirX).putFloat(12, stirZ);
				b.putFloat(16, real && stirring ? stirRadius : 0f).putFloat(20, stirAmp).putFloat(24, real ? delta : 0f).putFloat(28, first && restart ? 1f : 0f);
				b.putFloat(32, pDamp).putFloat(36, vDamp).putFloat(40, SPRING).putFloat(44, 0f);
				b.putFloat(48, sp ? splashRadius : 0f).putFloat(52, sp ? splashAmp : 0f).putFloat(56, 0f).putFloat(60, 0f);
				if (sp) splashRadius = 0f;
				ShadeRender.pass(enc, pso, TEX[cur ^ 1], ShadeRender.DONT_CARE, new long[] {TEX[cur]}, b, "mcopt shade water: wake");
				cur ^= 1;
			}
			ShadeWater.setWake(TEX[cur]);
		} catch (RuntimeException | LinkageError ex) {
			failed = true;
			strength = 0f;
			System.err.println("[mcopt shade] water wake disabled: " + ex);
		}
	}
}
