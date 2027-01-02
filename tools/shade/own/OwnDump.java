// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0
// (http://www.apache.org/licenses/LICENSE-2.0). Dev tool for mcopt native shading, not part of the mod.
// Writes own/terrain.metal as OwnTerrain builds it (indie defines), with and without the shade prefix (ShadeMsl.ownPrefix).
import java.nio.file.*;
import mcopt.metal.shade.ShadeMsl;

public class OwnDump {
	public static void main(String[] a) throws Exception {
		Path out = Path.of(a[0]);
		Files.createDirectories(out);
		String terrain = new String(OwnDump.class.getResourceAsStream("/mcopt/own/terrain.metal").readAllBytes());
		// indie: mesh.exactPos (OWN_EXACT_POS) and mesh.qrec (OWN_QREC) on; vcount, tflat, tprobe off; A1_SH default
		String defines = "#define OWN_EXACT_POS 1\n#define OWN_QREC 1\n";
		Files.writeString(out.resolve("own_plain.metal"), defines + terrain);
		Files.writeString(out.resolve("own_plain_nodef.metal"), terrain);
		String prefix = ShadeMsl.ownPrefix();
		// (with the shading: a lake's seams, OwnWaterMerge's OWN_WATER_SEAMS, as the indie profile has them)
		Files.writeString(out.resolve("own_shade.metal"), defines + "#define OWN_WATER_SEAMS 0.125\n" + prefix + terrain);
		// the shaded fragment stage's libraries (ShadeTerrain): the full ones and a lean variant of each kind
		int ow = ShadeMsl.LEAN_OW, dry = ShadeMsl.LEAN_DRY, nodl = ShadeMsl.LEAN_NODL;
		int[] opaque = {0, ow, ow | dry | nodl, ShadeMsl.LEAN_NETHER, ShadeMsl.LEAN_NETHER | dry | nodl};
		int[] translucent = {0, ow, ow | dry | nodl | ShadeMsl.LEAN_ABOVE, ow | dry | nodl | ShadeMsl.LEAN_ABOVE | ShadeMsl.LEAN_NOFALLS, ow | ShadeMsl.LEAN_NOFALLS,
			ShadeMsl.LEAN_NETHER | dry, ShadeMsl.LEAN_NETHER | dry | nodl};
		for (int b : opaque) Files.writeString(out.resolve("frag_o_" + b + ".metal"), ShadeMsl.ownFragmentSource(false, b));
		for (int b : translucent) Files.writeString(out.resolve("frag_t_" + b + ".metal"), ShadeMsl.ownFragmentSource(true, b));
		// Pixel-locked sun shadows, including the full water stage and GI refraction.
		int pixel = ShadeMsl.SHADOW_PIXEL;
		Files.writeString(out.resolve("frag_o_pixel.metal"), ShadeMsl.ownFragmentSource(false, pixel));
		Files.writeString(out.resolve("frag_o_gi_pixel.metal"), ShadeMsl.ownFragmentSource(false, pixel | ShadeMsl.GI));
		Files.writeString(out.resolve("frag_t_pixel.metal"), ShadeMsl.ownFragmentSource(true, pixel, true));
		Files.writeString(out.resolve("frag_t_pixel_above.metal"), ShadeMsl.ownFragmentSource(true, pixel | ow | ShadeMsl.LEAN_ABOVE, true));
		// the translucent stage that knows a lake's seams (OwnWaterMerge: SHADE_WATER_SEAMS)
		for (int b : translucent) Files.writeString(out.resolve("frag_t_seams_" + b + ".metal"), ShadeMsl.ownFragmentSource(true, b, true));
		// the stars in the water (ShadeMsl.WATER_STARS), as at night from above, from below and under path tracing
		for (int b : new int[] {ow | dry | nodl | ShadeMsl.LEAN_ABOVE | ShadeMsl.LEAN_NOFALLS, ow | ShadeMsl.LEAN_ABOVE, ow, ow | dry | nodl | ShadeMsl.LEAN_ABOVE | ShadeMsl.GI})
			Files.writeString(out.resolve("frag_t_stars_" + b + ".metal"), ShadeMsl.ownFragmentSource(true, b | ShadeMsl.WATER_STARS, true));
		// The same stages can be active together after a live pixel-shadow toggle.
		Files.writeString(out.resolve("frag_t_pixel_stars.metal"), ShadeMsl.ownFragmentSource(true, pixel | ShadeMsl.WATER_STARS | ow | ShadeMsl.LEAN_ABOVE, true));
		Files.writeString(out.resolve("frag_t_gi_pixel_stars.metal"), ShadeMsl.ownFragmentSource(true, pixel | ShadeMsl.WATER_STARS | ShadeMsl.GI, true));
		Files.writeString(out.resolve("frag_o_pixel_ssgi.metal"), ShadeMsl.ownFragmentSource(false, pixel | ShadeMsl.AO | ShadeMsl.SSGI));
		// labPBR: validate the same terrain variants with data-map sampling/shading enabled.
		for (int b : opaque) Files.writeString(out.resolve("frag_o_pbr_" + b + ".metal"), ShadeMsl.ownFragmentSource(false, b | ShadeMsl.PBR_MATERIALS));
		for (int b : translucent) Files.writeString(out.resolve("frag_t_pbr_" + b + ".metal"), ShadeMsl.ownFragmentSource(true, b | ShadeMsl.PBR_MATERIALS));
		// AO only changes the opaque stage. Check with and without a labPBR pack.
		for (int b : new int[] {0, ow | dry | nodl, ow | ShadeMsl.PBR_MATERIALS})
			Files.writeString(out.resolve("frag_o_ao_" + b + ".metal"), ShadeMsl.ownFragmentSource(false, b | ShadeMsl.AO));
		for (int b : new int[] {0, ow | dry | nodl, ow | ShadeMsl.PBR_MATERIALS})
			Files.writeString(out.resolve("frag_o_ssgi_" + b + ".metal"), ShadeMsl.ownFragmentSource(false, b | ShadeMsl.AO | ShadeMsl.SSGI));
		// (DH seam diagnostic) a game started with mcopt.shade.dh.debug at 4 or more compiles SHADE_DH_DIAG into the opaque stage
		// (ShadeMsl.DH_DIAG, read once: the define is put here by hand): plain, AO and GI
		for (int b : new int[] {0, ow | dry | nodl, ow | ShadeMsl.AO, ow | ShadeMsl.GI})
			Files.writeString(out.resolve("frag_o_diag_" + b + ".metal"), "#define SHADE_DH_DIAG\n" + ShadeMsl.ownFragmentSource(false, b));
		// (experimental path-traced GI) its variants of the same stages: the receiver guides and the capture attachments
		for (int b : opaque) Files.writeString(out.resolve("frag_o_gi_" + b + ".metal"), ShadeMsl.ownFragmentSource(false, b | ShadeMsl.GI));
		for (int b : translucent) Files.writeString(out.resolve("frag_t_gi_" + b + ".metal"), ShadeMsl.ownFragmentSource(true, b | ShadeMsl.GI));
		// and with a lake's seams, as the game builds the translucent GI stage where the water module merges faces
		for (int b : translucent) Files.writeString(out.resolve("frag_t_gi_seams_" + b + ".metal"), ShadeMsl.ownFragmentSource(true, b | ShadeMsl.GI, true));
		for (int b : translucent) Files.writeString(out.resolve("frag_t_gi_pbr_seams_" + b + ".metal"), ShadeMsl.ownFragmentSource(true, b | ShadeMsl.GI | ShadeMsl.PBR_MATERIALS, true));
		for (int b : opaque) Files.writeString(out.resolve("frag_o_gi_pbr_" + b + ".metal"), ShadeMsl.ownFragmentSource(false, b | ShadeMsl.GI | ShadeMsl.PBR_MATERIALS));
		// (realistic) with parallax occlusion mapping compiled in (SHADE_POM: its own variant, only while POM is on)
		for (int b : opaque) Files.writeString(out.resolve("frag_o_pom_" + b + ".metal"), ShadeMsl.ownFragmentSource(false, b | ShadeMsl.PBR_MATERIALS | ShadeMsl.PBR_POM));
		for (int b : opaque) Files.writeString(out.resolve("frag_o_gi_pom_" + b + ".metal"), ShadeMsl.ownFragmentSource(false, b | ShadeMsl.GI | ShadeMsl.PBR_MATERIALS | ShadeMsl.PBR_POM));
		// POM and the active AO/SSGI or GI layout must survive a pixel-shadow toggle. POM is opaque only.
		int pom = ShadeMsl.PBR_MATERIALS | ShadeMsl.PBR_POM;
		for (int b : new int[] {ShadeMsl.AO, ShadeMsl.AO | ShadeMsl.SSGI | pixel, ShadeMsl.GI | pixel}) {
			String src = ShadeMsl.ownFragmentSource(false, ow | dry | nodl | ShadeMsl.LEAN_ABOVE | pom | b);
			if (!src.contains("#define SHADE_POM\n")) throw new AssertionError("POM missing from opaque source");
			Files.writeString(out.resolve(((b & ShadeMsl.GI) != 0 ? "frag_o_gi_pom_mix_" : "frag_o_pom_mix_") + b + ".metal"), src);
		}
		String water = ShadeMsl.ownFragmentSource(true, ow | pom | pixel | ShadeMsl.WATER_STARS, true);
		if (water.contains("#define SHADE_POM\n") || !water.contains("#define SHADE_WATER_STARS 1") || !water.contains("#define SHADE_SHADOW_PIXEL\n"))
			throw new AssertionError("Translucent material flags");
		Files.writeString(out.resolve("frag_t_pbr_pixel_stars.metal"), water);
		// Wake is opt-in and translucent only. Exercise it alone and with the other water variant bits.
		String wakeDefine = "#define SHADE_WATER_WAKE 1";
		if (water.contains(wakeDefine) || ShadeMsl.ownFragmentSource(false, ShadeMsl.WATER_WAKE).contains(wakeDefine))
			throw new AssertionError("Wake leaked into ordinary water or opaque terrain");
		if (mcopt.metal.shade.water.WaterWake.CODE) {
			for (int b : new int[] {0, ow | dry | nodl | ShadeMsl.LEAN_ABOVE | ShadeMsl.LEAN_NOFALLS,
					pixel | ShadeMsl.WATER_STARS | ShadeMsl.PBR_MATERIALS | ShadeMsl.GI}) {
				String src = ShadeMsl.ownFragmentSource(true, b | ShadeMsl.WATER_WAKE, true);
				if (!src.contains(wakeDefine) || !src.contains("waterWake [[texture(44)]]")) throw new AssertionError("Wake ABI");
				Files.writeString(out.resolve(((b & ShadeMsl.GI) != 0 ? "frag_t_gi_wake_" : "frag_t_wake_") + b + ".metal"), src);
			}
		}
		System.out.println("prefix " + prefix.length() + " chars, terrain " + terrain.length());
	}
}
