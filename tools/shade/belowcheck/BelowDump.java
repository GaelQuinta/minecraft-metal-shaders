// Copyright 2026 mcopt-shade contributors. Apache-2.0.
import java.nio.file.*;
import mcopt.metal.shade.ShadeMsl;

/** The translucent terrain stage as the game assembles it under water (args: the output directory), for the probe and a compile check. */
public class BelowDump {
	public static void main(String[] a) throws Exception {
		Path out = Path.of(a[0]);
		Files.createDirectories(out);
		int ow = ShadeMsl.LEAN_OW;
		Files.writeString(out.resolve("full.metal"), ShadeMsl.ownFragmentSource(true, 0, true));
		Files.writeString(out.resolve("lean_ow.metal"), ShadeMsl.ownFragmentSource(true, ow, true));
		if (a.length > 1) return; // (a baseline: only what the probe compares)
		Files.writeString(out.resolve("lean_above.metal"), ShadeMsl.ownFragmentSource(true, ow | ShadeMsl.LEAN_DRY | ShadeMsl.LEAN_NODL | ShadeMsl.LEAN_ABOVE, true));
		Files.writeString(out.resolve("lean_nether.metal"), ShadeMsl.ownFragmentSource(true, ShadeMsl.LEAN_NETHER | ShadeMsl.LEAN_DRY, true));
		Files.writeString(out.resolve("stars.metal"), ShadeMsl.ownFragmentSource(true, ow | ShadeMsl.WATER_STARS, true));
		Files.writeString(out.resolve("gi.metal"), ShadeMsl.ownFragmentSource(true, ow | ShadeMsl.GI, true));
		Files.writeString(out.resolve("opaque.metal"), ShadeMsl.ownFragmentSource(false, ow));
	}
}
