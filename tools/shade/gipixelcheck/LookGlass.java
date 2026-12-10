// Copyright 2026 mcopt-shade contributors. Apache-2.0.
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import mcopt.metal.shade.GiGlassTint;

/**
 * The look switch for stained glass panes (mcopt.shade.ptgi.test.look.glassTint, GiGlassTint) against the shader's pane. Compile
 * with GiGlassTint.java and nothing else:
 *   javac -d <dir> metal/src/main/java/mcopt/metal/shade/GiGlassTint.java tools/shade/gipixelcheck/LookGlass.java
 *   java -cp <dir> LookGlass metal/src/main/resources/mcopt/shade/ptgi.metal
 * Checks: the bar GiGlassTint scales by is the one giPaneOpticalDepth draws (read from its source), so straight through a pane
 * the scaled optical depth equals a block's; off, and for a full block, the scale is exactly 1 (the cells, so the frames, are
 * today's); the scale never lowers a density (only removes light) and leaves a zero density zero (clear and white, light grey
 * and grey stained panes stay neutral and out of the absorbers). The light it gives is the pixel fixture's
 * GI_LOOK_GLASS_TINT_ONLY. Exits 1 on a failure.
 */
public class LookGlass {
	static int fails;
	static void check(boolean ok, String what) {
		System.out.println((ok ? "PASS " : "FAIL ") + what);
		if (!ok) fails++;
	}

	public static void main(String[] a) throws Exception {
		String metal = Files.readString(Path.of(a[0]));
		Matcher body = Pattern.compile("giPaneOpticalDepth\\([^)]*\\)\\s*\\{(.*?)\\n\\}", Pattern.DOTALL).matcher(metal);
		check(body.find(), "ptgi.metal has giPaneOpticalDepth");
		Matcher bar = Pattern.compile("center\\s*=\\s*float2\\(voxel\\.xz\\)\\s*\\+\\s*([0-9.]+)/([0-9.]+),\\s*end\\s*=\\s*center\\s*\\+\\s*([0-9.]+)/([0-9.]+);")
			.matcher(body.group(1));
		check(bar.find(), "giPaneOpticalDepth draws its bar from centre and end");
		double start = Double.parseDouble(bar.group(1)) / Double.parseDouble(bar.group(2));
		double width = Double.parseDouble(bar.group(3)) / Double.parseDouble(bar.group(4));
		System.out.printf("LOOK_GLASS shader bar %.4f to %.4f (width %.4f), GiGlassTint.PANE_BAR %.4f, scale %.4f%n",
			start, start + width, width, GiGlassTint.PANE_BAR, GiGlassTint.scale(true, true));
		check(Math.abs(GiGlassTint.PANE_BAR - width) < 1e-7, "GiGlassTint's bar is the shader's bar");
		check(Math.abs(GiGlassTint.scale(true, true) * width - 1) < 1e-6, "straight through a pane the switch gives a block's optical depth");
		check(GiGlassTint.scale(true, false) == 1f && GiGlassTint.scale(false, false) == 1f && GiGlassTint.scale(false, true) == 1f,
			"off, and for full blocks, the scale is exactly 1");
		float[] densities = {0f, Float.MIN_VALUE, .05f, 1f, 4.64f, 16f};
		boolean grows = true, zero = true;
		for (float d : densities) {
			float scaled = d * GiGlassTint.scale(true, true);
			grows &= scaled >= d;
			zero &= (d == 0) == (scaled == 0);
		}
		check(grows, "the switch never lowers a density: it only removes light");
		check(zero, "a zero density stays zero: neutral panes stay out of the absorbers");
		if (fails > 0) System.exit(1);
	}
}
