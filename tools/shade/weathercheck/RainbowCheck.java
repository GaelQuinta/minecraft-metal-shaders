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
        Rainbow.step(0f, 0f, volumetric ? w.coverage : Float.NaN, sunX, sunY, open, true);
        float[] out = new float[dry + 1];
        for (int s = 0; s < wet + dry; s++) {
            float rain = s < wet ? Math.min(1f, (s + 1) / 5f) : Math.max(0f, 1f - (s - wet + 1) / 5f); // the game's 5 s ramps
            t += 1.0 / 1200.0;
            w.update(t, rain, 0f, 1f, false, SEED);
            Rainbow.step(1f, rain, volumetric ? w.coverage : Float.NaN, sunX, sunY, open, false);
            if (s == wet - 1 && rain >= 1f) check(Rainbow.strength() == 0f, "no bow while it rains: " + Rainbow.strength());
            if (s >= wet - 1) out[s - wet + 1] = Rainbow.strength();
        }
        return out;
    }
    static float max(float[] v, int from, int to) { float m = 0f; for (int i = from; i <= to && i < v.length; i++) m = Math.max(m, v[i]); return m; }

    public static void main(String[] a) {
        System.setProperty("mcopt.shade.user.clearDays", "0"); // the daily weather alone under it (day 12 could be a clear one)
        // 1. a sky that never rained has no bow, whatever the sun does
        Rainbow.step(0f, 0f, 0.4f, sunX, LOW, true, true);
        for (int s = 0; s < 900; s++) { Rainbow.step(1f, 0f, 0.4f, sunX, LOW, true, false); check(Rainbow.strength() == 0f, "no bow without rain"); }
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
        Rainbow.step(0f, 0f, 0.4f, sunX, LOW, true, true);
        check(Rainbow.strength() == 0f, "a snap forgets the shower");
        // 7. the bow keeps the place it formed at while the sun moves on (here to 30 degrees up its path), and with no bow the
        // place is the sun's again
        after(120, 100, LOW, true, true);
        check(Rainbow.placeX(-0.866f) == -0.95f && Math.abs(Rainbow.placeY(-0.866f) - 0.3122f) < 1e-3f,
            "the bow keeps its place: " + Rainbow.placeX(-0.866f) + ", " + Rainbow.placeY(-0.866f));
        Rainbow.step(0f, 0f, 0.4f, -0.866f, LOW, true, true);
        check(Rainbow.placeX(-0.866f) == -0.866f && Math.abs(Rainbow.placeY(-0.866f) - 0.5f) < 1e-3f, "with no bow the place is the sun's");
        // 8. a jump of the clock (the night slept through: the sun is on the other side) sets the bow opposite the new sun
        after(120, 100, LOW, true, true);
        Rainbow.step(1f, 0f, 0.4f, 0.95f, LOW, true, false);
        check(Rainbow.strength() > 0.9f && Rainbow.placeX(0.95f) == 0.95f, "after a jump of the clock the bow stands opposite the new sun: " + Rainbow.placeX(0.95f));
        Rainbow.step(1f, 0f, 0.4f, 0.949f, LOW, true, false);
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
