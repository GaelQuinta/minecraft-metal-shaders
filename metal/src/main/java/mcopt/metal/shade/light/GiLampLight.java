// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade.light;

import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Placed lights in the path tracer by the mod's own coloured-light rule, a test switch (mcopt.shade.ptgi.test.look.lamps, off by
 * default; docs/dev/PTGI_ISOLATION.md). Without it ShadeGiMaterials gives a light ColorLights.emitterColor's palette normalised to
 * its peak channel, else a solid block's mean albedo normalised the same way, else the torch's colour, at the torch's brightest
 * channel times (level / 15)^2 ({@link #plain}).
 *
 * <p>The untraced coloured lighting (colorlight.metal) has one rule for every light: the torch's colour (ShadeFrame.torchLight,
 * with the player's torch strength and colour) times its class's tint, SHADE_CL_CLASS, scaled so it is "as bright as a torch of
 * its level, only its colour differs" (luminance by SHADE_CL_LUMW), at the class's least level where it has one (a redstone torch
 * spreads as level 11, amethyst and the portal's purple as 8). Everything outside the seven coloured classes is torch-coloured:
 * glowstone, shroomlight, lanterns, furnaces, end rods, lava. With the switch the trace takes exactly that: power =
 * torchLight x tint / dot(tint, SHADE_CL_LUMW) x (max(level, least) / 15)^2 x the GI light strength. The class table is read from
 * colorlight.metal itself, so it follows the author's numbers when they change. A torch-coloured light's power is the same as
 * without the switch, whatever the torch's colour and strength. Pure maths on the shader's text, no game types: the pixel
 * fixture's LookLamps tool checks it.
 */
public final class GiLampLight {
	public static final String KEY = "mcopt.shade.ptgi.test.look.lamps";
	/**
	 * mcopt.shade.ptgi.test.look.lampPower (off by default; true is 1, a number from 0 to 4 a scale on it; docs/dev/PTGI_ISOLATION.md):
	 * each light level's radiant power from a total-energy match instead of (level / 15)^2. In the reference room (7 wide, 5 high,
	 * 9 long inside, the lamp 1.5 blocks under the middle of the ceiling, every face of reflectance 0.45) a level-L lamp's
	 * room-averaged light, direct plus the two bounces the game traces, equals the room average of the author's block light for
	 * level L (his curve of vanilla's flood-filled level, area-weighted over every face). Inverse-square falloff and every bounce
	 * stay physical; only the power is set. MATCH[L] is that power over a level-15 light's power today (the torch's brightest
	 * channel), derived by the pixel fixture (GI_LOOK_TOTAL_ONLY=1 GI_LOOK_TOTAL_PHYSICAL=1), which reads this array and fails if
	 * it no longer agrees. By default (.levels=square) only the level-15 power is taken from it and lower levels keep today's
	 * (level / 15)^2 below it; .levels=his takes every level's own: his steep curve gives low levels almost nothing in a room this
	 * size (a level-14 torch half a level-15 lamp's power, level 10 a fifteenth, level 7 under a hundredth).
	 */
	public static final String POWER_KEY = "mcopt.shade.ptgi.test.look.lampPower";
	/**
	 * look.lampPower's cave part: with the author's cave look on (mcopt.shade.caveLook), the room average of his cave lamp curve
	 * (shadeCaveTorchCurve's pool in shadeCaveTorchTint, at full strength) over his plain curve's, level 15, reference room: the
	 * brightness his cave look gives lamp light, as one number. Composition multiplies traced light at the receivers his cave look
	 * reaches by it, in his cave tint (giLampCave, ptgi_compose.metal). Derived and checked by the same fixture step as MATCH.
	 */
	public static final float CAVE = 4.03f;
	public static final float[] MATCH = {0f, 0f, 0f, .00001f, .00007f, .00039f, .00153f, .00484f, .0127f, .0289f, .0586f, .1087f, .1884f, .3121f,
		.5032f, .8033f};

	/**
	 * The per-level power factors of look.lampPower at the given scale (0: off, null): MATCH[L] x scale, or with square the matched
	 * level-15 power falling as (level / 15)^2 below it, as today's rule does.
	 */
	public static float[] levels(float scale, boolean square) {
		if (!(scale > 0f)) return null;
		float[] out = new float[16];
		for (int level = 0; level < 16; level++) {
			float lv = level / 15f;
			out[level] = scale * (square ? MATCH[15] * lv * lv : MATCH[level]);
		}
		return out;
	}

	private static float levelFactor(float level, float[] levels) {
		if (levels == null) {
			float lv = level / 15f;
			return lv * lv;
		}
		return levels[Math.max(0, Math.min(15, Math.round(level)))];
	}
	private static final Pattern ROW = Pattern.compile("float4\\(\\s*([-0-9.]+),\\s*([-0-9.]+),\\s*([-0-9.]+),\\s*([-0-9.]+)\\)");
	private static final Pattern LUMW = Pattern.compile("SHADE_CL_LUMW\\s*=\\s*float3\\(\\s*([-0-9.]+),\\s*([-0-9.]+),\\s*([-0-9.]+)\\)");

	/** Per class: the tint's three channels (2^offset) and the least level. */
	private final float[][] classes;
	private final float[] lumw;

	private GiLampLight(float[][] classes, float[] lumw) {
		this.classes = classes;
		this.lumw = lumw;
	}

	/** The table of colorlight.metal's source text (SHADE_CL_CLASS rows and SHADE_CL_LUMW). */
	public static GiLampLight parse(String source) {
		int at = source.indexOf("SHADE_CL_CLASS[");
		int end = source.indexOf("};", at);
		if (at < 0 || end < 0) throw new IllegalArgumentException("colorlight.metal: no SHADE_CL_CLASS table");
		Matcher m = ROW.matcher(source.substring(at, end));
		float[][] rows = new float[8][];
		int n = 0;
		while (m.find() && n < rows.length) {
			rows[n++] = new float[] {(float) Math.pow(2, Double.parseDouble(m.group(1))), (float) Math.pow(2, Double.parseDouble(m.group(2))),
				(float) Math.pow(2, Double.parseDouble(m.group(3))), Float.parseFloat(m.group(4))};
		}
		Matcher w = LUMW.matcher(source);
		if (n != rows.length || !w.find()) throw new IllegalArgumentException("colorlight.metal: SHADE_CL_CLASS or SHADE_CL_LUMW unreadable");
		return new GiLampLight(rows, new float[] {Float.parseFloat(w.group(1)), Float.parseFloat(w.group(2)), Float.parseFloat(w.group(3))});
	}

	public int classes() {
		return this.classes.length;
	}

	/** The least level class c spreads at (SHADE_CL_CLASS w). */
	public float least(int c) {
		return this.classes[c][3];
	}

	/**
	 * Emitted power of a light without the switch (ShadeGiMaterials' rule): colour normalised to its brightest channel (null: the
	 * torch's own), at the torch's brightest channel times (level / 15)^2 times the GI light strength, into out. With the torch of
	 * ShadeFrame.torchLight, a torch-coloured light is the torch's colour times (level / 15)^2.
	 */
	public static float[] plain(float[] colour, int level, float[] torch, float strength, float[] out) {
		return plain(colour, level, torch, strength, null, out);
	}

	/** {@link #plain} with look.lampPower's per-level factors (null: (level / 15)^2). */
	public static float[] plain(float[] colour, int level, float[] torch, float strength, float[] levels, float[] out) {
		float peak = Math.max(torch[0], Math.max(torch[1], torch[2]));
		if (peak <= 0f) {
			out[0] = out[1] = out[2] = 0f;
			return out;
		}
		float power = peak * levelFactor(level, levels) * strength;
		for (int k = 0; k < 3; k++) out[k] = (colour != null ? colour[k] : torch[k] / peak) * power;
		return out;
	}

	/**
	 * Emitted power of a light of class c (ColorLights' class, 0 = torch-coloured) at vanilla level, with the torch colour torch
	 * (ShadeFrame.torchLight) and the GI light strength, into out.
	 */
	public float[] power(int c, int level, float[] torch, float strength, float[] out) {
		return power(c, level, torch, strength, null, out);
	}

	/** {@link #power} with look.lampPower's per-level factors (null: (level / 15)^2). */
	public float[] power(int c, int level, float[] torch, float strength, float[] levels, float[] out) {
		float[] t = this.classes[Math.max(0, Math.min(c, this.classes.length - 1))];
		float factor = levelFactor(Math.max(level, t[3]), levels);
		// shadeColorLightAt: tint = hue / dot(hue, SHADE_CL_LUMW), with hue the tint over its brightest channel
		float peak = Math.max(t[0], Math.max(t[1], t[2]));
		float norm = (t[0] * this.lumw[0] + t[1] * this.lumw[1] + t[2] * this.lumw[2]) / peak;
		for (int k = 0; k < 3; k++) out[k] = torch[k] * t[k] / peak / norm * factor * strength;
		return out;
	}
}
