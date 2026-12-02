// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
package mcopt.metal.shade;
/**
 * (cloudlike fog) The dawn fog's burn-off curve (ShadeLook.fogBurn, driven by the fog module's coverage / erosion / sigma):
 * whole through the night and the first hours of sun, falling monotonically to nothing by {@link ShadeLook#FOG_BURN_TOP}
 * degrees, back the whole evening (so an evening fog forms instead of switching on at sunset), and held by rain.
 *
 * <p>This is the SHAPE only - that the media actually break up needs the GPU, and is not something a CPU test can assert.
 * What it does protect is the property that made the feature worth adding: that the fog is whole while a dawn fog is, and
 * gone by mid-morning, and that it never starts burning while the sun is going down.
 */
public class FogBurnCheck {
	private static float burn(double deg, boolean rising, float rain) {
		ShadeFrame f = new ShadeFrame();
		double er = Math.toRadians(deg);
		f.sunDir.y = (float) Math.sin(er);
		f.sunDir.x = (float) Math.cos(er);
		f.dayTime = rising ? 0.75f : 0.25f; // 0 noon, 0.25 sunset, 0.5 midnight, 0.75 sunrise
		f.dimension = ShadeFrame.DIM_OVERWORLD;
		f.rain = rain;
		f.sky.sunLight = deg > -3;
		ShadeLook look = new ShadeLook();
		look.update(f, 0, 1f / 20f);
		return look.fogBurn;
	}

	public static void main(String[] args) {
		// 0. the player's knob at 0 disables the burn: the fog stays all day
		System.setProperty("mcopt.shade.fog.burnOff", "0");
		if (burn(ShadeLook.FOG_BURN_TOP, true, 0f) != 1f) throw new AssertionError("burnOff=0 must keep the fog all day");
		System.clearProperty("mcopt.shade.fog.burnOff");
		// 1. whole through the night and the first hours of sun
		for (double e : new double[] {-20, -10, -3, 0, 3, 6}) {
			float b = burn(e, true, 0f);
			if (b != 1f) throw new AssertionError("burn at " + e + " degrees should be 1, is " + b);
		}
		// 2. monotone down, and fully gone at the top
		float prev = 1f;
		for (double e = 6; e <= ShadeLook.FOG_BURN_TOP; e += 0.5) {
			float b = burn(e, true, 0f);
			if (b > prev + 1e-6f) throw new AssertionError("burn rose at " + e + " degrees: " + prev + " -> " + b);
			prev = b;
		}
		if (burn(ShadeLook.FOG_BURN_TOP, true, 0f) > 1e-4f) throw new AssertionError("the fog is not gone at the top of the burn");
		float mid = burn((6 + ShadeLook.FOG_BURN_TOP) / 2, true, 0f);
		if (Math.abs(mid - 0.5f) > 0.02f) throw new AssertionError("half way up the ramp the burn should be ~0.5, is " + mid);
		// 3. never burns while the sun is setting
		for (double e = 0; e <= 40; e += 2) {
			float b = burn(e, false, 0f);
			if (b != 1f) throw new AssertionError("the evening burn at " + e + " degrees should be 1, is " + b);
		}
		// 4. rain holds it: a wet morning keeps most of its fog
		float wet = burn(ShadeLook.FOG_BURN_TOP, true, 1f);
		if (wet < 0.55f) throw new AssertionError("rain should hold the fog: burn at the top in rain is " + wet);
		System.out.println("OK fog burn-off: whole to 6 degrees, " + String.format("%.2f", mid) + " at the middle, gone at "
			+ ShadeLook.FOG_BURN_TOP + ", held to " + String.format("%.2f", wet) + " by rain, never burns at dusk, 0 = stays");
	}
}
