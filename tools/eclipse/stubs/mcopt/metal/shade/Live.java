package mcopt.metal.shade;

/** Offline stand-in for the game's live settings (the survey never calls LunarOrbit.update, so these only have to compile). */
final class Live {
	private Live() {
	}

	static String s(String key, String def) {
		return def;
	}

	static boolean b(String key, boolean def) {
		return def;
	}

	static float f(String key, float def, float min, float max) {
		return def;
	}
}
