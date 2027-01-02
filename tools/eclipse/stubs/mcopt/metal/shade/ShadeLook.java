package mcopt.metal.shade;

/** Offline stand-in: the names LunarOrbit reads. */
final class ShadeLook {
	private ShadeLook() {
	}

	static final String U = "mcopt.shade.user.";

	/** The sun's disc radius in the sky (rad), as ShadeLook's: REALISTIC draws the discs at this size (LunarOrbit.REALISTIC_DISC_SCALE). */
	static final float SUN_DISC = (float) Math.toRadians(2.0);

	static boolean ownMoon() {
		return true;
	}

	static float sunDisc() {
		return (float) Math.toRadians(2.0);
	}

	static float moonDisc() {
		return (float) Math.toRadians(2.5);
	}

	static float moonScale() {
		return 1f;
	}
}
