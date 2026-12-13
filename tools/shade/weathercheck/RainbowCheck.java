// Copyright 2026 mcopt-shade contributors. Apache-2.0.
import mcopt.metal.shade.clouds.CloudWeather;
import mcopt.metal.shade.weather.Rainbow;

/** The rainbow's state (weather.Rainbow, pure maths) under the coherent weather's sky (CloudWeather): when the bow shows after rain. */
public class RainbowCheck {
	static void check(boolean ok, String why) { if (!ok) throw new AssertionError(why); }
	static final long SEED = 7L;
	static final float LOW = 0.40f, HIGH = 0.86f; // the sun about 24 and 59 degrees up
	static float sunX = -0.95f; // its direction along the world's x: a morning sun 18 degrees up its path

	/** Rain for `wet` seconds, then `dry` seconds without: the bow's strength each second after the rain (index 0 = its last second). */
	static float[] after(int wet, int dry, float sunY, boolean volumetric, boolean open) {
		CloudWeather w = new CloudWeather();
		double t = 12.30; // early afternoon of day 12
		w.update(t, 0f, 0f, 0f, true, SEED);
		Rainbow.step(0f, 0f, volumetric ? w.coverage : Float.NaN, sunX, sunY, open, true, (long) (t * 24000), 0f);
		float[] out = new float[dry + 1];
		for (int s = 0; s < wet + dry; s++) {
			float rain = s < wet ? Math.min(1f, (s + 1) / 5f) : Math.max(0f, 1f - (s - wet + 1) / 5f); // the game's 5 s ramps
			t += 1.0 / 1200.0;
			w.update(t, rain, 0f, 1f, false, SEED);
			Rainbow.step(1f, rain, volumetric ? w.coverage : Float.NaN, sunX, sunY, open, false, (long) (t * 24000), rain);
			if (s == wet - 1 && rain >= 1f) check(Rainbow.strength() == 0f, "no bow while it rains: " + Rainbow.strength());
			if (s >= wet - 1) out[s - wet + 1] = Rainbow.strength();
		}
		return out;
	}
	static float max(float[] v, int from, int to) { float m = 0f; for (int i = from; i <= to && i < v.length; i++) m = Math.max(m, v[i]); return m; }

	static float form(long t) {
		Rainbow.step(0f, 0f, 0.4f, sunX, LOW, true, true, t - 820, 0f);
		Rainbow.step(40f, 1f, 0.4f, sunX, LOW, true, false, t - 20, 1f);
		Rainbow.step(1f, 0f, 0.4f, sunX, LOW, true, false, t, 0f);
		return Rainbow.secondary();
	}

	/** Two local showers see the same five-second server ramp. One camera has already left the rain. */
	static float client(long clearing, int fps, int wetSeconds, int delay, boolean dry) {
		Rainbow.step(0f, 0f, 1f, sunX, LOW, true, true, clearing - 20L * wetSeconds, 1f);
		Rainbow.step(wetSeconds, 1f, 1f, sunX, LOW, true, false, clearing - 1, 1f);
		for (int frame = 0; frame <= delay * fps; frame++) {
			int tick = frame * 20 / fps;
			float global = Math.max(0f, 1f - (tick + 1) / 100f);
			float coverage = frame < delay * fps ? 1f : 0.7f;
			Rainbow.step(1f / fps, dry ? 0f : global, coverage, sunX, LOW, true, false, clearing + tick, global);
		}
		check(Rainbow.strength() == 1f, "compare both multipliers at full strength");
		return Rainbow.secondary();
	}

	static void checkClients() {
		int agree = 0, skewed = 0, samePresence = 0;
		for (int i = 0; i < 2000; i++) {
			// Cover each tick of the hour twice, including clearings right before the next hour.
			long t = 24000L * i + 10000 + i % 1000;
			float a = client(t, 24, 60, 12, false);
			float b = client(t, 120, 32, 72, true);
			if (a == b) agree++;
			check(a == form(t), "first falling tick, not placement or end of ramp");
			float late = client(t + 2, 120, 32, 72, true);
			if (a == late) skewed++;
			if ((a > 0f) == (late > 0f)) samePresence++;
			if (i % 1000 < 998) check(a == late, "skew within the hour");
		}
		check(agree == 2000 && skewed >= 1996, "shared clearing");
		System.out.printf("OK clients: %d/2000 equal with shared clock, %d/2000 with two ticks of skew (%d/2000 same presence)%n",
			agree, skewed, samePresence);
		// A reset loses the clearing. A local break before the next global one uses the placement hour.
		float expected = form(10500);
		float next = form(34500);
		check(expected != next, "test needs distinct draws");
		Rainbow.step(0f, 0f, 1f, sunX, LOW, true, true, 9200, 1f);
		Rainbow.step(40f, 1f, 1f, sunX, LOW, true, false, 10000, 1f);
		Rainbow.step(1f, 0f, 0.4f, sunX, LOW, true, false, 10500, 1f);
		check(Rainbow.secondary() == expected, "placement hour fallback");
		Rainbow.step(1f, 0f, 0.4f, -sunX, LOW, true, false, 34500, 0.9f);
		check(Rainbow.secondary() == expected, "clock jump and later clearing do not reroll a visible bow");
		Rainbow.step(6f, 0f, 1f, -sunX, LOW, true, false, 34620, 0f);
		Rainbow.step(60f, 0f, 0.4f, -sunX, LOW, true, false, 35820, 0f);
		check(Rainbow.secondary() == next, "a new placement uses the observed clearing, even an hour later");
		Rainbow.step(40f, 1f, 1f, sunX, LOW, true, false, 10480, 1f);
		Rainbow.step(1f, 0f, 0.4f, sunX, LOW, true, false, 10500, 0f);
		check(Rainbow.secondary() == expected, "new rain resets the clearing without a world change");
	}

	/** Use the weather path and a moving world clock, with no forced bow. */
	static void checkSecondary() {
		String chance = "mcopt.shade.rainbow.secondChance", seed = "mcopt.shade.rainbow.seed";
		System.setProperty(chance, "0.4");
		checkClients();
		float first = form(10500);
		check(form(10999) == first, "two clients in the same interval");
		boolean changed = false;
		for (int i = 1; i < 20; i++) changed |= form(10500 + 1000L * i) != first;
		check(changed && form(10500) == first, "time within a day and deterministic replay");
		int hits = 0;
		double sum = 0;
		for (int i = 0; i < 10000; i++) {
			long t = (long) i * 24000 + 10500;
			float v = form(t);
			check(v == 0f || (v >= 0.5f && v <= 1f), "conditional brightness");
			if (v > 0f) hits++;
			sum += v;
			// Changing the clock, even through many draw intervals, must leave the same multiplier.
			for (int s = 1; s <= 300; s++) {
				Rainbow.step(1f, 0f, 0.4f, sunX, LOW, true, false, t + 20L * s, 0f);
				float primary = Rainbow.strength();
				check(Rainbow.secondary() == v * primary * primary, "draw changed during a shower");
			}
		}
		check(hits > 3800 && hits < 4200 && Math.abs(sum / hits - 0.75) < 0.02, "secondary draw distribution");
		System.out.printf("OK secondary: %d/10000, mean when present %.5f, mean across bows %.5f%n", hits, sum / hits, sum / 10000);
		System.setProperty("mcopt.shade.rainbow", "0.5");
		System.setProperty(seed, "5");
		float half = Rainbow.secondary();
		check(half >= 0.125f && half <= 0.25f, "faint secondary");
		System.setProperty(seed, "0");
		check(Rainbow.secondary() == 0f, "live shot override");
		System.setProperty(seed, "5");
		check(Rainbow.secondary() == half, "repeat shot");
		System.setProperty(chance, "0");
		check(Rainbow.secondary() == 0f, "never double");
		System.clearProperty(chance);
		check(Rainbow.secondary() == 1f, "default, even on a faint bow");
		System.clearProperty(seed);
		System.clearProperty("mcopt.shade.rainbow");
	}

	public static void main(String[] a) {
		checkSecondary();
		System.setProperty("mcopt.shade.user.clearDays", "0"); // the daily weather alone under it (day 12 could be a clear one)
		// 1. a sky that never rained has no bow, whatever the sun does
		Rainbow.step(0f, 0f, 0.4f, sunX, LOW, true, true, 0L, 0f);
		for (int s = 0; s < 900; s++) {
			Rainbow.step(1f, 0f, 0.4f, sunX, LOW, true, false, 20L * s, 0f);
			check(Rainbow.strength() == 0f, "no bow without rain");
		}
		// 2. after a shower, with the coherent weather's sky: nothing while the clouds are still closed, the full bow as they break
		// up, gone five minutes later
		float[] b = after(120, 330, LOW, true, true);
		check(b[15] < 0.1f, "15 s after the rain the sky is still closed: " + b[15]);
		check(max(b, 80, 180) > 0.95f, "the full bow shows while the clouds break up: " + max(b, 80, 180));
		check(b[240] > 0.05f && b[240] < 0.6f, "four minutes after the rain the bow is fading: " + b[240]);
		check(max(b, 305, 330) == 0f, "five minutes after the rain the bow is gone: " + max(b, 305, 330));
		for (int s = 1; s < b.length; s++) check(Math.abs(b[s] - b[s - 1]) < 0.06f, "the bow fades in and out, no jumps: " + b[s - 1] + " -> " + b[s] + " at " + s + " s");
		// 3. without these clouds (vanilla's, or none) nothing hides the sun: the bow comes as the rain stops
		float[] v = after(120, 60, LOW, false, true);
		check(v[20] > 0.9f, "with no cloud deck the bow shows as the rain stops: " + v[20]);
		// 4. the sun must be up, and low enough for a bow above the horizon; under water, in the Nether: none
		check(max(after(120, 330, -0.2f, true, true), 0, 330) == 0f, "no bow at night");
		check(max(after(120, 330, HIGH, true, true), 0, 330) == 0f, "no bow under a high sun");
		check(max(after(120, 330, LOW, true, false), 0, 330) == 0f, "no bow outside the open air");
		// 5. a few seconds of rain make a faint bow at most
		check(max(after(4, 330, LOW, false, true), 0, 330) < 0.5f, "a sprinkle makes a faint bow at most: " + max(after(4, 330, LOW, false, true), 0, 330));
		// 6. a snap (teleport, world load) forgets the shower
		after(120, 100, LOW, true, true);
		check(Rainbow.strength() > 0.9f, "(setup) a bow is showing");
		Rainbow.step(0f, 0f, 0.4f, sunX, LOW, true, true, 0L, 0f);
		check(Rainbow.strength() == 0f, "a snap forgets the shower");
		// 7. the bow keeps the place it formed at while the sun moves on (here to 30 degrees up its path), and with no bow the
		// place is the sun's again
		after(120, 100, LOW, true, true);
		check(Rainbow.placeX(-0.866f) == -0.95f && Math.abs(Rainbow.placeY(-0.866f) - 0.3122f) < 1e-3f,
			"the bow keeps its place: " + Rainbow.placeX(-0.866f) + ", " + Rainbow.placeY(-0.866f));
		Rainbow.step(0f, 0f, 0.4f, -0.866f, LOW, true, true, 0L, 0f);
		check(Rainbow.placeX(-0.866f) == -0.866f && Math.abs(Rainbow.placeY(-0.866f) - 0.5f) < 1e-3f, "with no bow the place is the sun's");
		// 8. a jump of the clock (the night slept through: the sun is on the other side) sets the bow opposite the new sun
		after(120, 100, LOW, true, true);
		Rainbow.step(1f, 0f, 0.4f, 0.95f, LOW, true, false, 0L, 0f);
		check(Rainbow.strength() > 0.9f && Rainbow.placeX(0.95f) == 0.95f, "after a jump of the clock the bow stands opposite the new sun: " + Rainbow.placeX(0.95f));
		Rainbow.step(1f, 0f, 0.4f, 0.949f, LOW, true, false, 0L, 0f);
		check(Rainbow.placeX(0.9f) == 0.95f, "and keeps that place: " + Rainbow.placeX(0.9f));
		// 9. a bow that forms under a high sun (53 degrees up its path, in the afternoon) stands as if under a lower one
		sunX = 0.6f;
		after(120, 100, LOW, true, true);
		check(Math.abs(Rainbow.placeY(0.6f) - 0.45f) < 1e-6f && Math.abs(Rainbow.placeX(0.6f) - 0.893f) < 1e-3f,
			"a high sun's bow stands lower than the sun says: " + Rainbow.placeX(0.6f) + ", " + Rainbow.placeY(0.6f));
		sunX = -0.95f;
		System.out.printf("OK rainbow: %.2f / %.2f / %.2f / %.2f / %.2f / %.2f at 15 / 45 / 75 / 120 / 180 / 240 s after the rain; without these clouds %.2f at 20 s%n",
			b[15], b[45], b[75], b[120], b[180], b[240], v[20]);
	}
}
