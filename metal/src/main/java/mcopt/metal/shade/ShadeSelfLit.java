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

/**
 * Mobs that give their own light (mcopt.shade.selfLit) and the glow squid's look (mcopt.shade.glowSquid).
 *
 * <p>The game has no emission for mobs: a renderer that wants its mob drawn at full brightness (allay, vex, blaze, magma cube,
 * glow squid, wither, their projectiles) hands the lightmap block light 15 wherever the mob stands, and the glow particles
 * do the same over their life. The shade lighting model reads block light as the light of torches, an amber ten times redder
 * than blue, so a blue allay came out green, a pale vex yellow, the teal glow squid lime and its mint sparkles yellow.
 *
 * <p>ShadeSelfLitMixin (mobs) and ShadeGlowParticleMixin (glow particles) mark them in the low nibbles of the lightmap
 * coordinates: the sky coordinate gains a tag ({@link #TAG_SELF}; {@link #TAG_SQUID} + the glow squid's phase, +
 * {@link #SQUID_PHASES} while it is in water), the block coordinate keeps the renderer's level and gains the world's block
 * light where the mob stands. ShadeEntity strips both tags for the game's lightmap lookup. Tagged particles give up the
 * fractional part of their smooth block light to store the world's level (ShadeGlowParticleMixin).
 * shade_selflit.metal has the shading: the world's light as for any mob, and the mob's own light added in its own colours,
 * or the glow squid's look. Its settings travel in four spare lanes of ShadeLook and two of ShadeFrame, read live:
 * <ul>
 * <li>{@code mcopt.shade.selfLit} (true) and {@code .gain} (1: as bright as under a white light of the torch's luminance);</li>
 * <li>{@code mcopt.shade.glowSquid} (false: a self-lit mob like the others; read at startup, {@link #SQUID_ON}: off, no squid code
 * is compiled ({@code SHADE_GLOW_SQUID}), no lane is packed and its model keeps the game's pipeline) with {@code .opacity} (0.6: how much its body
 * hides where its own light is what one sees of it, in the dark) and {@code .dayOpacity} (0.6: the same under the world's
 * light; 1 = solid there. With both at 1 the squid is drawn through the cutout pipeline, as before), {@code .body} (0.3) and
 * {@code .spots} (0.7), the glow of the body and of its light points, {@code .iridescence} (0.85; 0 = the texture's own teal),
 * {@code .magenta} and {@code .green} (0.5 each), how much of the body each colour's patches take (0 = none), {@code .pulse}
 * (0.6), how deep the lights breathe and twinkle, {@code .wave} (0.5), the band of light running down the body, {@code .rim}
 * (0.6), the glow of its outlines, {@code .speed} (1), {@code .blur} (0.6, below), {@code .openSky} (true, below) and
 * {@code .time} (pins the animation's clock at that second: for pictures).</li>
 * </ul>
 * (The plain squid is drawn as the game draws it: see docs/dev/MOBS.md for the looks that were tried on it.)
 * A clear body is blended, and a blended mob is drawn before the water, which then takes the squid for what lies behind
 * its own surface: the lake's bed seen through the body got the water of the short way to the squid only and came out as
 * if dry, and from the water the surface above was not drawn behind the body at all. So what shows through a body is, by
 * default, the blur ({@code mcopt.shade.glowSquid.blur}, 0.6): what surrounds it in last frame's finished
 * picture, as through frosted glass, painted on the body. The rest, 1 - blur, shows what really is behind, but only where
 * blending is right (eye and squid both in the water): elsewhere the body is drawn solid, with the blur for all that
 * shows through. That where the world's light is what one sees of it: a glow squid in the dark (no lit bed to come out
 * dry) is blended, its insides showing through it. At 0 the body is clear only where blending is right and solid elsewhere
 * (shade_selflit.metal). Seen from the water looking up, the water's colour is painted on the body for the surface drawn
 * after it, but only where the squid has sky light ({@code .openSky}): under a cave's roof the view ends on rock.
 *
 * <p>No game types here: ShadeLook and ShadeFrame pack these lanes, and the offline tools pack both in a plain JVM.
 */
public final class ShadeSelfLit {
	public static final String KEY = "mcopt.shade.selfLit", SQUID = "mcopt.shade.glowSquid";
	/** The glow squid's look is on (mcopt.shade.glowSquid, default off, read at startup: it changes the compiled shaders). */
	public static final boolean SQUID_ON = Boolean.getBoolean(SQUID);
	/** The looks' defaults: the settings screen's "Mobs" page (ShadeOptions) shows these same numbers. */
	public static final float GAIN = 1f, OPACITY = 0.6f, DAY_OPACITY = 0.6f, BODY = 0.3f, SPOTS = 0.7f, IRIDESCENCE = 0.85f, MAGENTA = 0.5f,
		GREEN = 0.5f, PULSE = 0.6f, WAVE = 0.5f, RIM = 0.6f, SPEED = 1f, BLUR = 0.6f;
	/**
	 * Tags in the sky coordinate's low nibble: a self-lit mob; a glow squid is TAG_SQUID + phase (+ SQUID_PHASES in water:
	 * 2 .. 13; its lights are on where its renderer's level is 15); {@link #TAG_MOTE} marks the Nether's dark suspended
	 * particles (warped spores, ash) so {@code shadeDimsMote} lifts only them and not block-breaking or other particles.
	 */
	public static final int TAG_SELF = 1, TAG_SQUID = 2, SQUID_PHASES = 6, TAG_MOTE = 14;

	/** The clock of the frame packed last: for the light the squid casts (DynLights), which breathes with its body. */
	private static volatile double clock;

	private ShadeSelfLit() {
	}

	/** Self-lit mobs show their own colours (default on; off: lit as by a torch, as before). */
	public static boolean self() {
		return Live.b(KEY, true);
	}

	/** The glow squid's own look (default off; off: a self-lit mob like the others). Fixed at startup: {@link #SQUID_ON}. */
	public static boolean squid() {
		return SQUID_ON;
	}

	/** What the entity shaders' library is compiled with: the glow squid's look, when it is on (shade_selflit.metal). */
	public static String defines() {
		return SQUID_ON ? "#define SHADE_GLOW_SQUID\n" : "";
	}

	/** How much of what is behind the glow squid's body it hides in the dark, where its own light dominates: 1 = solid. */
	public static float squidOpacity() {
		return Live.f(SQUID + ".opacity", OPACITY, 0.05f, 1f);
	}

	/** The same under the world's light (by day, near torches): 1 = solid there. */
	public static float squidDayOpacity() {
		return Live.f(SQUID + ".dayOpacity", DAY_OPACITY, 0.05f, 1f);
	}

	/** The glow squid is drawn blended (the game's translucent entity pipeline). */
	public static boolean squidTranslucent() {
		return squid() && (squidOpacity() < 0.995f || squidDayOpacity() < 0.995f);
	}

	/** The packed light with the world's block light and a tag in the two low nibbles. */
	public static int mark(int packed, int worldBlock, int tag) {
		return packed & ~0x000F000F | worldBlock & 15 | (tag & 15) << 16;
	}

	/** The packed light with {@link #TAG_MOTE} in the sky coordinate's low nibble (block light left alone). */
	public static int markMote(int packed) {
		return packed & ~0x000F0000 | (TAG_MOTE & 15) << 16;
	}

	/** The glow squid's tag: its phase (from the entity's id) and whether it is in water. */
	public static int squidTag(int entityId, boolean inWater) {
		return TAG_SQUID + Math.floorMod(entityId, SQUID_PHASES) + (inWater ? SQUID_PHASES : 0);
	}

	/**
	 * The glow squid's packed light while it is dark after a hit (darkTicks above 0): its renderer then asks for the brighter of
	 * its fading level and the world's, so beside a block of light 15 it asked for 15, which shade_selflit.metal reads as its
	 * lights being on. Capped at 14 there: its own light stays out until the dark ticks run out.
	 */
	public static int squidDark(int packed, int darkTicks) {
		return darkTicks > 0 && (packed & 0xFFFF) >> 4 >= 15 ? packed & ~0xFFFF | 14 << 4 : packed;
	}

	/** How strongly the light a glow squid casts around it breathes with its body (DynLights), 1 = steady. */
	public static float squidCast(int entityId) {
		if (!squid()) return 1f;
		float pulse = Live.f(SQUID + ".pulse", PULSE, 0f, 1f);
		double phase = Math.floorMod(entityId, SQUID_PHASES) / (double) SQUID_PHASES;
		return 1f - pulse * 0.35f * (float) (0.5 - 0.5 * Math.cos(2 * Math.PI * (clock * 0.19 + phase)));
	}

	/** Three values of 0..1 as bytes in one float (exact below 2^24); shade_selflit.metal shadeLane3 unpacks them. */
	private static float pack3(float a, float b, float c) {
		return q(a) + 256 * q(b) + 65536 * q(c);
	}

	private static int q(float v) {
		return Math.round(Math.max(0f, Math.min(1f, v)) * 255f);
	}

	/**
	 * The animation's clock a frame of dt seconds later: real time at mcopt.shade.glowSquid.speed, or the second
	 * mcopt.shade.glowSquid.time pins it at (a still for pictures).
	 */
	static double advance(double clock, float dt) {
		if (!SQUID_ON) return 0.0;
		float pinned = Live.f(SQUID + ".time", -1f);
		return pinned >= 0f ? pinned : (clock + dt * Live.f(SQUID + ".speed", SPEED, 0f, 8f)) % 16384.0;
	}

	/**
	 * This frame's lanes of ShadeFrame (b = its bytes): ambientToward.w x how much of the glow squid's body the green patches
	 * take (0.5 = the look as designed), y its body's opacity under the world's light, z the blur of what shows through its
	 * body (0 = off); ambientAway.w x 1 with {@code .openSky} (true): seen from the water, looking up, the water's colour is
	 * painted on its body (for the surface, drawn after it) only where it has sky light. Under a cave's roof the view ends on
	 * rock, which blending shows right: painted there, a squid above the eye was solid and one at eye level clear.
	 */
	static void packFrame(ByteBuffer b) {
		if (!SQUID_ON) return; // (the lanes stay 0)
		b.putFloat(ShadeFrame.AMBIENT_TOWARD + 12,
			pack3(Live.f(SQUID + ".green", GREEN, 0f, 1f), squidDayOpacity(), Live.f(SQUID + ".blur", BLUR, 0f, 1f)));
		b.putFloat(ShadeFrame.AMBIENT_AWAY + 12, Live.b(SQUID + ".openSky", true) ? pack3(1f, 0f, 0f) : 0f);
	}

	/** This frame's lanes of ShadeLook (b = its bytes, now = the animation's clock). */
	static void pack(ByteBuffer b, double now) {
		float magenta = 0f, rim = 0f;
		if (SQUID_ON) { // ShadeLook.pack already zeroed the three squid-only lanes.
			clock = now;
			b.putFloat(ShadeLook.RAINBOW + 12, (float) now);
			// x the body's glow / 2, y the light points' glow / 4, z the body's opacity (never 0: the lane is the squid's switch)
			b.putFloat(ShadeLook.GRADE_OUT + 28,
				pack3(Live.f(SQUID + ".body", BODY, 0f, 2f) / 2f, Live.f(SQUID + ".spots", SPOTS, 0f, 4f) / 4f, squidOpacity()));
			// x the iridescence (0 = the texture's own teal), y how deep the lights pulse, z the band of light running along the body
			b.putFloat(ShadeLook.GRADE_OUT + 44, pack3(Live.f(SQUID + ".iridescence", IRIDESCENCE, 0f, 1f),
				Live.f(SQUID + ".pulse", PULSE, 0f, 1f), Live.f(SQUID + ".wave", WAVE, 0f, 1f)));
			magenta = Live.f(SQUID + ".magenta", MAGENTA, 0f, 1f);
			rim = Live.f(SQUID + ".rim", RIM, 0f, 1f);
		}
		// Shared with all self-lit mobs: x magenta coverage, y self-lit gain / 4, z rim glow.
		b.putFloat(ShadeLook.GRADE_IN_INV + 44, pack3(magenta, self() ? Live.f(KEY + ".gain", GAIN, 0.02f, 4f) / 4f : 0f, rim));
	}
}
