// Copyright 2026 mcopt-shade contributors. Apache-2.0.
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Locale;
import mcopt.metal.shade.light.GiLampLight;

/**
 * The look switch for placed lights (mcopt.shade.ptgi.test.look.lamps, GiLampLight) against the mod's coloured-light rule, on
 * colorlight.metal's own table. Compile with GiLampLight.java and nothing else:
 *   javac -d <dir> metal/src/main/java/mcopt/metal/shade/light/GiLampLight.java tools/shade/gipixelcheck/LookLamps.java
 *   java -cp <dir> LookLamps metal/src/main/resources/mcopt/shade/colorlight.metal
 * Checks, with the default torch (ShadeFrame.blockLight 3.8, 1.62, .38): a torch-coloured light's power is the trace's power
 * without the switch (GiLampLight.plain, the rule ShadeGiMaterials uses) to float precision at every level, with that torch and
 * with a player's torch of another colour and strength; every class's luminance by
 * SHADE_CL_LUMW is the torch's at its level (or its least level); its hue is ColorLights' palette, which the trace uses
 * without the switch, within 1%; the player's torch strength scales every class alike. Prints the table of power and
 * luminance against the trace without the switch. Exits 1 on a failure.
 */
public class LookLamps {
	static int fails;
	static void check(boolean ok, String what) {
		System.out.println((ok ? "PASS " : "FAIL ") + what);
		if (!ok) fails++;
	}
	static float luma(float[] c) { return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2]; }

	public static void main(String[] a) throws Exception {
		GiLampLight t = GiLampLight.parse(Files.readString(Path.of(a[0])));
		float[] torch = {3.8f, 1.62f, .38f};
		// ColorLights.EMITTER_COLORS (the trace's colours without the switch: palettes normalised to their peak channel)
		float[][] palette = {{1f, 1.62f / 3.8f, .38f / 3.8f}, {.110f, .760f, 1f}, {1f, .120f, .060f}, {.560f, 1f, .340f}, {.620f, .260f, 1f}, {.535f, 1f, .470f},
			{1f, .608f, .896f}, {.631f, .841f, 1f}};
		// (the purple class: the nether portal, the End's portal, gateway and rods, crying obsidian, amethyst: ColorLights.sourceOf)
		String[] names = {"torch-coloured (0)", "soul (1)", "redstone (2)", "copper (3)", "purple (4)", "verdant froglight (5)",
			"pearlescent froglight (6)", "sea lantern, conduit (7)"};
		int[] levels = {14, 10, 7, 14, 11, 15, 15, 15};
		check(t.classes() == 8, "colorlight.metal's SHADE_CL_CLASS has the 8 classes ColorLights knows");
		// the default torch, and a whiter one (as the player's torch colour gives, ShadeFrame.torchLight) at GI light strength 1.7
		float[][] torches = {torch, {4.17f, 2.66f, 1.25f}};
		float[] strengths = {1f, 1.7f};
		for (int i = 0; i < torches.length; i++) {
			float worst = 0;
			for (int lv = 1; lv <= 15; lv++) {
				float[] p = t.power(0, lv, torches[i], strengths[i], new float[3]);
				float[] q = GiLampLight.plain(null, lv, torches[i], strengths[i], new float[3]);
				for (int k = 0; k < 3; k++) worst = Math.max(worst, Math.abs(p[k] - q[k]) / q[k]);
			}
			check(worst < 1e-5f, String.format(Locale.ROOT, "a torch-coloured light keeps the trace's power at every level, %s torch (largest difference %.1e)",
				i == 0 ? "default" : "player's", worst));
		}
		float[] lumw = {.4052f, .5811f, .0137f};
		System.out.println("| class | vanilla level | traced level (least) | power without the switch | power with it | luminance ratio (with / without) |");
		System.out.println("| --- | --- | --- | --- | --- | --- |");
		for (int c = 0; c < 8; c++) {
			float[] p = t.power(c, levels[c], torch, 1f, new float[3]);
			float lv = Math.max(levels[c], t.least(c)) / 15f;
			// SHADE_CL_LUMW's luminance of the tint (the colour over the torch's): 1 at its level, as bright as a torch
			float[] tint = {p[0] / torch[0], p[1] / torch[1], p[2] / torch[2]};
			float y = (tint[0] * lumw[0] + tint[1] * lumw[1] + tint[2] * lumw[2]) / (lv * lv);
			check(Math.abs(y - 1f) < 1e-4f, names[c] + " is as bright as a torch of its level (SHADE_CL_LUMW)");
			float peak = Math.max(p[0], Math.max(p[1], p[2]));
			float hue = 0;
			for (int k = 0; k < 3; k++) hue = Math.max(hue, Math.abs(p[k] / peak - palette[c][k]));
			check(hue < .01f, names[c] + String.format(Locale.ROOT, " has ColorLights' palette hue (largest channel difference %.4f)", hue));
			float[] before = GiLampLight.plain(c == 0 ? null : palette[c], levels[c], torch, 1f, new float[3]);
			System.out.printf(Locale.ROOT, "| %s | %d | %.0f | %.3f, %.3f, %.3f | %.3f, %.3f, %.3f | %.2f |%n", names[c], levels[c], lv * 15, before[0], before[1], before[2],
				p[0], p[1], p[2], luma(p) / luma(before));
		}
		float[] p1 = t.power(2, 7, torch, 1f, new float[3]), p2 = t.power(2, 7, new float[] {7.6f, 3.24f, .76f}, 1f, new float[3]);
		check(Math.abs(p2[0] / p1[0] - 2) < 1e-5f, "the player's torch strength scales a coloured light alike");
		if (fails > 0) { System.out.println("FAIL " + fails + " check(s)"); System.exit(1); }
	}
}
