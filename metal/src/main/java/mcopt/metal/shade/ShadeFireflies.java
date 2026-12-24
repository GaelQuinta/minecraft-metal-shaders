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

/**
 * The firefly bush's fireflies in a colour of their own (mcopt.shade.fireflies, live, off by default).
 *
 * <p>The game draws a firefly as one pale yellow texel at block light 0 to 15 over its life, with no sky light. The shade
 * lighting reads block light as the light of torches, so the fireflies came out amber, like embers. With the key on,
 * ShadeFireflyParticleMixin marks them self-lit, as ShadeGlowParticleMixin does the glow particles (ShadeSelfLit: their
 * own light in their own colours), and gives them their colour and the fade of their light through the particle's own
 * colour. The bush's own glowing texels (block/firefly_bush_emissive, drawn at block light 15: amber too) glow in the same
 * colour: the terrain reads its sprite, the colour and the brightness from ShadeLook (fireflyBush, fireflyLook;
 * terrain_own.metal, shadeFireflyLit and shadeFireflyGlow in shade_m2.metal).
 * <ul>
 * <li>{@code mcopt.shade.fireflies.colour} (b8f23a, a yellow green): sRGB, six hex digits;</li>
 * <li>{@code mcopt.shade.fireflies.brightness} (1; 0 to 1): a share of a self-lit mob's light
 * ({@code mcopt.shade.selfLit.gain});</li>
 * <li>{@code mcopt.shade.fireflies.blink} (true), {@code .pulse} (true), {@code .blinkDuty} (0.25),
 * {@code .blinkSpeed} (0.3): the bush's points and the flying fireflies light up and go dark each on its own slow cycle
 * ({@link #blink}, {@link #pulse}, {@link #packedLevel}, {@link #speed});</li>
 * <li>{@code mcopt.shade.fireflies.height} (2 blocks): how high above their bush they fly ({@link #height}).</li>
 * </ul>
 * No game types here.
 */
public final class ShadeFireflies {
	public static final String KEY = "mcopt.shade.fireflies";
	private static final String COLOUR = "b8f23a";
	private static String parsed = "";
	private static float red, green, blue;

	private ShadeFireflies() {
	}

	/**
	 * The look is on: its key, and what draws the flying fireflies in their colour, Lit mobs ({@code mcopt.shade.entities}) and
	 * {@code mcopt.shade.selfLit}. Without those the bush's points alone turned green, beside fireflies still amber.
	 */
	public static boolean on() {
		return Live.b(KEY, false) && ShadeEntity.ON && ShadeSelfLit.self();
	}

	/** Reads the colour key (parsed again only when its text changes). Call before red(), green(), blue(). */
	public static void read() {
		String s = Live.s(KEY + ".colour", COLOUR);
		if (s.equals(parsed)) return;
		parsed = s;
		int c;
		try {
			c = Integer.parseInt(s.trim(), 16);
		} catch (NumberFormatException e) {
			c = Integer.parseInt(COLOUR, 16);
		}
		red = (c >> 16 & 255) / 255f;
		green = (c >> 8 & 255) / 255f;
		blue = (c & 255) / 255f;
	}

	/** The colour for the shaders, a byte a channel in one float lane (r + 256 g + 65536 b: below 2^24, exact). */
	public static float packedColour() {
		read();
		return Math.round(red * 255f) | Math.round(green * 255f) << 8 | Math.round(blue * 255f) << 16;
	}

	public static float brightness() {
		return Live.f(KEY + ".brightness", 1f, 0f, 1f);
	}

	/**
	 * The bush's glowing texels blink each on its own cycle (default, with the key; {@code mcopt.shade.fireflies.blink}).
	 * The game animates them with one sprite for every bush, so all bushes dimmed and lit in step: the animation is held
	 * on one frame meanwhile (ShadeFireflyBushAnimMixin) and the terrain does the blinking.
	 */
	public static boolean blink() {
		return on() && Live.b(KEY + ".blink", true);
	}

	/**
	 * ShadeLook.fireflyLook.y, a byte each (below 2^24, exact): the brightness; the share of its cycle a texel is lit in
	 * ({@code mcopt.shade.fireflies.blinkDuty}, 0.05 to 0.5, x 510; 0 = the terrain does not blink the texels).
	 * fireflyLook.z is {@link #speed}.
	 */
	public static float packedLevel() {
		int level = Math.round(brightness() * 255f);
		int duty = blink() ? Math.round(duty() * 510f) : 0;
		return level | duty << 8;
	}

	/**
	 * How fast the points and the fireflies light up and go dark ({@code mcopt.shade.fireflies.blinkSpeed}, 0.1 to 4):
	 * at 1 a cycle lasts 2.5 to 5 s, which read as blinking; the default 0.3 is 8 to 17 s, a slow swell and fade.
	 */
	public static float speed() {
		return Live.f(KEY + ".blinkSpeed", 0.3f, 0.1f, 4f);
	}

	/**
	 * How high above its bush a firefly flies ({@code mcopt.shade.fireflies.height}, 1 to 5 blocks). The game spawns them
	 * up to 5 blocks above the bush and lets them drift: on open ground most are then seen from below, against the sky,
	 * where they read as green stars that move. At 5 the game's own flight is left alone.
	 */
	public static float height() {
		return Live.f(KEY + ".height", 2f, 1f, 5f);
	}

	private static double spawnBase = Double.NaN;

	/** The y of the bush that is spawning a firefly right now (ShadeFireflyBushBlockMixin), NaN outside of that call. */
	public static void spawnBase(double y) {
		spawnBase = y;
	}

	public static double spawnBase() {
		return spawnBase;
	}

	private static float duty() {
		return Live.f(KEY + ".blinkDuty", 0.25f, 0.05f, 0.5f);
	}

	/**
	 * A flying firefly's light now, as a share of its full light ({@code mcopt.shade.fireflies.pulse}, default on with the
	 * key and with {@code .blink}: 1 always when off). The game lights each one once, over its 10 to 15 s; here it comes
	 * and goes as the bush's points do (shadeFireflyLit in shade_m2.metal: the same wave and lit share), on a cycle of its own.
	 *
	 * @param seed 0..1, the firefly's own
	 * @param seconds its age
	 */
	public static float pulse(float seed, float seconds) {
		if (!blink() || !Live.b(KEY + ".pulse", true)) return 1f;
		float lo = 1f - 2f * duty(), hi = Math.min(lo + 0.65f, 1f);
		double wave = 0.5 + 0.5 * Math.sin(seconds * speed() / (2.5 + 2.5 * seed) * (2.0 * Math.PI) + seed * 40.0);
		float x = (float) Math.max(0.0, Math.min((wave - lo) / (hi - lo), 1.0));
		return x * x * (3f - 2f * x);
	}

	private static volatile Object bushAnimation, bushSprite;
	private static volatile int bushFrames;

	/** The bush's glowing sprite in the block atlas (the game's SpriteContents). */
	public static void bushSprite(Object contents) {
		bushSprite = contents;
	}

	/**
	 * A quad of the bush's glowing sprite is meshed with the light the plant gets, not with its light emission of 15
	 * (OwnQuads.put), while the key is on: the terrain then knows how lit the leaf under a point is, so a point that fades
	 * in over it does not pass through black beside a torch, and one under a roof is not lit as if under the sky. Its
	 * glow is the shader's (shadeFireflyGlow). Baked into the chunk meshes: ShadeFrameUpdater meshes them again when the
	 * key changes.
	 */
	public static boolean ownLight(Object contents) {
		return contents == bushSprite && Shade.ENABLED && on();
	}

	/** The animation of the bush's glowing sprite in the block atlas (the game's state object) and its frame count. */
	public static void bushAnimation(Object state, int frames) {
		bushFrames = frames;
		bushAnimation = state;
	}

	/** The frame to hold that animation on (the middle one: the brightest of a fade in and out), or -1: let it run. */
	public static int heldFrame(Object state) {
		return state == bushAnimation && blink() ? bushFrames / 2 : -1;
	}

	public static float red() {
		return red;
	}

	public static float green() {
		return green;
	}

	public static float blue() {
		return blue;
	}

	/**
	 * What the colour is multiplied by when the game's light for the firefly is fade (0..1, the block level / 15): the
	 * game's lightmap brightness of that level, b / (4 - 3 b), as an sRGB factor (the shader takes the colour to linear).
	 */
	public static float scale(float fade) {
		float b = Math.max(0f, Math.min(fade, 1f));
		float light = b / (4f - 3f * b) * brightness();
		return (float) Math.pow(light, 1.0 / 2.2);
	}
}
