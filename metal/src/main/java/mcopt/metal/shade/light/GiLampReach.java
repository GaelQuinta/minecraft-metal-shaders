// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade.light;

import java.nio.ByteBuffer;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import mcopt.metal.shade.Live;

/**
 * Placed light that reaches as far as the mod's own block light, a test switch (mcopt.shade.ptgi.test.look.reach, a strength
 * from 0, off and the default, to 1; no binding, read live; docs/dev/PTGI_ISOLATION.md). The trace multiplies every placed
 * light's emission arriving at a receiver by a gain toward the author's block-light curve at that distance (giReachGain,
 * ptgi_emitters.metal); this class hands the GPU what the gain needs each frame.
 *
 * <p>With the author's cave look on (mcopt.shade.caveLook: ShadeLook's dt.z, his strength at the eye), receivers in caves take
 * his cave torch tint and pool curve. Both are read from shade_m2.metal's own text, shadeCaveTorchTint's colour and
 * shadeCaveTorchCurve's coefficients, so they follow his numbers when they change; if the text no longer reads as expected the
 * cave part stays off (the fixture's LookReach checks the parse). Pure maths and the shader's text, no game types: the pixel
 * fixture's LookReach tool runs it.
 *
 * <p>By default the gain reaches the visible surface only; mcopt.shade.ptgi.test.look.reach.bounces (false by default, read live)
 * gives it to every path vertex, so bounced light grows with it as well.
 *
 * <p>The nine floats go into GiPixelParams where nothing else is: the w of moverBounds[0..8] (bytes 396 + 16k, k = 0..8). The
 * movers' writer (ShadeMotion.write) and every reader take xyz only, so the structure and the capture format keep their size
 * and every capture taken before replays as before (all zero: the switch off).
 */
public final class GiLampReach {
	public static final String KEY = "mcopt.shade.ptgi.test.look.reach";
	/** Byte offset of moverBounds[0].w in GiPixelParams (mcgi.h: moverBounds at 384, 16 bytes each). */
	public static final int OFFSET = 396, STRIDE = 16, COUNT = 9;
	private static final Pattern TINT = Pattern.compile(
		"shadeCaveTorchTint\\s*\\(\\s*half\\s+cave\\s*\\)\\s*\\{\\s*return\\s+mix\\(\\s*half3\\(\\s*1\\.0h\\s*\\)\\s*,\\s*half3\\(\\s*([0-9.]+)h\\s*,\\s*([0-9.]+)h\\s*,\\s*([0-9.]+)h\\s*\\)\\s*,\\s*cave\\s*\\)");
	private static final Pattern POOL = Pattern.compile(
		"half\\s+pool\\s*=\\s*b2\\s*\\*\\s*\\(\\s*([0-9.]+)h\\s*\\+\\s*([0-9.]+)h\\s*\\*\\s*b2\\s*\\*\\s*block\\s*\\)\\s*\\+\\s*([0-9.]+)h\\s*\\*\\s*block\\s*\\*\\s*\\(\\s*1\\.0h\\s*-\\s*block\\s*\\)");

	/** The author's cave torch: tint at full cave, and pool = b^2 (base + (1 - base) b^3) + linear b (1 - b). */
	public record Cave(float[] tint, float base, float linear) {}

	private static Cave cave;
	private static boolean caveRead;

	private GiLampReach() {}

	/** shadeCaveTorchTint's colour and shadeCaveTorchCurve's pool from shade_m2.metal's text, or null if it no longer reads so. */
	public static Cave parseCave(String source) {
		Matcher t = TINT.matcher(source), p = POOL.matcher(source);
		if (!t.find() || !p.find()) return null;
		float base = Float.parseFloat(p.group(1)), cubic = Float.parseFloat(p.group(2));
		// his comment: "with the endpoints kept at zero and one", so the GPU takes the cubic share as 1 - base
		if (Math.abs(base + cubic - 1f) > 1e-4f) return null;
		return new Cave(new float[] {Float.parseFloat(t.group(1)), Float.parseFloat(t.group(2)), Float.parseFloat(t.group(3))}, base,
			Float.parseFloat(p.group(3)));
	}

	/**
	 * The nine floats (GiReach in ptgi_transport_types.metal), into out: strength (0 off), the brightest channel of a level-15
	 * placed light's power (the torch's brightest channel times the GI light strength and the "Lamp brightness" level, as
	 * GiLampLight.plain gives it), the cave look's strength (0 without it or without the cave text), the pool's linear term, the
	 * cave tint, the pool's base, and 1 where bounce vertices take the gain too. All zero while the strength is 0.
	 */
	public static float[] params(float strength, float[] torch, float lightStrength, float lampLevel, float caveLook, Cave c, boolean bounces,
	                             float[] out) {
		java.util.Arrays.fill(out, 0f);
		float unit = Math.max(torch[0], Math.max(torch[1], torch[2])) * lightStrength * lampLevel;
		if (!(strength > 0f) || !(unit > 0f)) return out;
		out[0] = Math.min(strength, 1f);
		out[1] = unit;
		out[8] = bounces ? 1f : 0f;
		if (c != null && caveLook > 0f) {
			out[2] = Math.min(caveLook, 1f);
			out[3] = c.linear();
			out[4] = c.tint()[0];
			out[5] = c.tint()[1];
			out[6] = c.tint()[2];
			out[7] = c.base();
		}
		return out;
	}

	/** Writes the floats at the w of moverBounds[0..8] of a GiPixelParams buffer (little endian). */
	public static void put(ByteBuffer p, float[] v) {
		for (int k = 0; k < COUNT; k++) p.putFloat(OFFSET + k * STRIDE, v[k]);
	}

	/**
	 * The frame's values into GiPixelParams p: torch is ShadeFrame.torchLight, look the frame's packed ShadeLook (dt.z, his cave
	 * strength, at lookCave), shadeM2 supplies shade_m2.metal's text the first time the cave look is met. Render thread.
	 */
	public static void write(ByteBuffer p, float[] torch, ByteBuffer look, int lookCave, java.util.function.Supplier<String> shadeM2) {
		float strength = Live.f(KEY, 0f, 0f, 1f);
		if (!(strength > 0f)) return; // nothing written: the bytes stay zero, the switch off
		float caveLook = look != null ? look.order(java.nio.ByteOrder.LITTLE_ENDIAN).getFloat(lookCave) : 0f;
		if (caveLook > 0f && !caveRead) {
			caveRead = true;
			cave = parseCave(shadeM2.get());
			if (cave == null) System.err.println("[mcopt] " + KEY + ": shade_m2.metal's cave torch no longer reads as expected; cave part off");
		}
		put(p, params(strength, torch, Live.f("mcopt.shade.ptgi.lightStrength", 1, 0, 4),
			Live.f("mcopt.shade.ptgi.test.look.falloff.level", 1f, .5f, 3f), caveLook, cave, Live.b(KEY + ".bounces", false), new float[COUNT]));
	}
}
