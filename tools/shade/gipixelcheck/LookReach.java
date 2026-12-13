// Copyright 2026 mcopt-shade contributors. Apache-2.0.
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Locale;
import mcopt.metal.shade.light.GiLampReach;

/**
 * The lamp reach switch's Java side (mcopt.shade.ptgi.test.look.reach, GiLampReach) on shade_m2.metal's own text. Compile with
 * GiLampReach.java and Live.java and nothing else:
 *   javac -d <dir> metal/src/main/java/mcopt/metal/shade/light/GiLampReach.java metal/src/main/java/mcopt/metal/shade/Live.java \
 *     tools/shade/gipixelcheck/LookReach.java
 *   java -cp <dir> LookReach metal/src/main/resources/mcopt/shade/shade_m2.metal
 * Checks: the author's cave torch tint and pool curve read from his shadeCaveTorchTint and shadeCaveTorchCurve, and follow his
 * numbers when they change; text that no longer reads so turns the cave part off rather than guessing; the nine floats are
 * all zero at strength 0, the level-15 unit is the torch's brightest channel times the GI light strength and the lamp level, the
 * cave part is zero without his cave look; they land on the w of moverBounds[0..8] and nowhere else. Prints the line
 * "CAVE r g b base linear" that run.sh hands the GPU fixture (GI_LOOK_REACH_CAVE). Exits 1 on a failure.
 */
public class LookReach {
	static int fails;
	static void check(boolean ok, String what) {
		System.out.println((ok ? "PASS " : "FAIL ") + what);
		if (!ok) fails++;
	}

	public static void main(String[] a) throws Exception {
		String source = Files.readString(Path.of(a[0]));
		GiLampReach.Cave cave = GiLampReach.parseCave(source);
		check(cave != null, "shade_m2.metal's cave torch tint and pool curve read");
		if (cave == null) System.exit(1);
		float[] t = cave.tint();
		System.out.println(String.format(Locale.ROOT, "CAVE %s %s %s %s %s", t[0], t[1], t[2], cave.base(), cave.linear()));
		// his pool keeps its end points at 0 and 1 (his comment), which the GPU relies on
		float b = 1, pool = b * b * (cave.base() + (1 - cave.base()) * b * b * b) + cave.linear() * b * (1 - b);
		check(Math.abs(pool - 1) < 1e-6f, "the pool curve is 1 at level 15");
		// a change of his numbers is followed
		String changed = source.replace("half3(0.76h, 1.20h, 1.42h)", "half3(0.70h, 1.25h, 1.50h)").replace("0.12h * block", "0.15h * block");
		GiLampReach.Cave other = GiLampReach.parseCave(changed);
		check(other != null && other.tint()[0] == .70f && other.tint()[2] == 1.5f && other.linear() == .15f, "a change of the author's cave numbers is read");
		check(GiLampReach.parseCave(source.replace("0.60h * b2", "0.50h * b2")) == null, "a pool that no longer ends at 1 turns the cave part off");
		check(GiLampReach.parseCave(source.replace("shadeCaveTorchTint(half cave)", "shadeCaveTorchTint(half amount)")) == null,
			"text that no longer reads as expected turns the cave part off");
		float[] torch = {3.8f, 1.62f, .38f};
		float[] v = GiLampReach.params(0, torch, 1, 1, 1, cave, true, new float[9]);
		boolean zero = true;
		for (float x : v) zero &= x == 0;
		check(zero, "at strength 0 every float is zero");
		v = GiLampReach.params(.5f, torch, 1.7f, 2f, 0, cave, false, new float[9]);
		check(v[0] == .5f && Math.abs(v[1] - 3.8f * 1.7f * 2f) < 1e-5f && v[2] == 0 && v[4] == 0 && v[8] == 0, "the unit is the torch's brightest channel times light strength and lamp level; no cave part without the cave look");
		v = GiLampReach.params(1, torch, 1, 1, .6f, cave, true, new float[9]);
		check(v[2] == .6f && v[3] == cave.linear() && v[4] == t[0] && v[5] == t[1] && v[6] == t[2] && v[7] == cave.base() && v[8] == 1, "the cave part carries the cave look's strength and his numbers; bounces set");
		ByteBuffer p = ByteBuffer.allocate(1968).order(ByteOrder.LITTLE_ENDIAN);
		GiLampReach.put(p, new float[] {1, 2, 3, 4, 5, 6, 7, 8, 9});
		int touched = 0;
		boolean placed = true;
		for (int i = 0; i < 1968; i += 4) {
			if (p.getFloat(i) == 0) continue;
			touched++;
			// moverBounds start at 384, 16 bytes each: the w is the fourth float
			placed &= i >= 384 && i < 384 + 9 * 16 && (i - 384) % 16 == 12;
		}
		check(touched == 9 && placed, "the nine floats land on the w of moverBounds[0..8] only");
		if (fails > 0) System.exit(1);
	}
}
