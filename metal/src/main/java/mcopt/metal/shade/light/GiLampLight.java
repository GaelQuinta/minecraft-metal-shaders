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
		float peak = Math.max(torch[0], Math.max(torch[1], torch[2]));
		if (peak <= 0f) {
			out[0] = out[1] = out[2] = 0f;
			return out;
		}
		float lv = level / 15f, power = peak * lv * lv * strength;
		for (int k = 0; k < 3; k++) out[k] = (colour != null ? colour[k] : torch[k] / peak) * power;
		return out;
	}

	/**
	 * Emitted power of a light of class c (ColorLights' class, 0 = torch-coloured) at vanilla level, with the torch colour torch
	 * (ShadeFrame.torchLight) and the GI light strength, into out.
	 */
	public float[] power(int c, int level, float[] torch, float strength, float[] out) {
		float[] t = this.classes[Math.max(0, Math.min(c, this.classes.length - 1))];
		float lv = Math.max(level, t[3]) / 15f;
		// shadeColorLightAt: tint = hue / dot(hue, SHADE_CL_LUMW), with hue the tint over its brightest channel
		float peak = Math.max(t[0], Math.max(t[1], t[2]));
		float norm = (t[0] * this.lumw[0] + t[1] * this.lumw[1] + t[2] * this.lumw[2]) / peak;
		for (int k = 0; k < 3; k++) out[k] = torch[k] * t[k] / peak / norm * lv * lv * strength;
		return out;
	}
}
