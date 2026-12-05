// Copyright 2026 mcopt-shade contributors. Apache-2.0.
import mcopt.metal.shade.clouds.CloudWeather;

/** The coherent weather (CloudWeather, pure maths): biomes, the hour, the clouds gathering before rain and breaking up after it. */
public class CoherentWeatherCheck {
    static void check(boolean ok, String why) { if (!ok) throw new AssertionError(why); }
    static final long SEED = 7L;
    /** A weather that has run long enough at (days, rain) to have settled. */
    static CloudWeather settled(double days, float rain, float biome) {
        CloudWeather w = new CloudWeather(); w.biomeHumidity = biome; w.update(days, rain, 0f, 0f, true, SEED); return w;
    }
    public static void main(String[] a) {
        System.setProperty("mcopt.shade.user.clearDays", "0"); // the daily weather alone under it (day 12 could be a clear one)
        double noon = 12.25;   // day 12, 12:00 (0 = sunrise)
        // 1. off = the daily weather alone, whatever the game says
        System.setProperty("mcopt.shade.clouds.coherent", "false");
        CloudWeather off = settled(noon, 0f, 0.1f); off.rainSoon = 1f; off.update(noon, 0f, 0f, 1f, false, SEED);
        float daily = settled(noon, 0f, CloudWeather.TEMPERATE).coverage;
        check(off.coverage == daily, "off ignores the biome and the coming rain: " + off.coverage + " vs " + daily);
        System.setProperty("mcopt.shade.clouds.coherent", "true");
        // 2. biomes: arid clearer than temperate, jungle cloudier, every hour of every day within 0.03..0.9
        for (int d = 0; d < 60; d++) for (int h = 0; h < 24; h++) {
            double t = d + h / 24.0;
            float dry = settled(t, 0f, 0.1f).coverage, mid = settled(t, 0f, 0.6f).coverage, wet = settled(t, 0f, 0.95f).coverage;
            check(dry <= mid && mid <= wet, "biomes order the sky at " + t + ": " + dry + " " + mid + " " + wet);
            check(dry >= 0.019f && wet <= 0.9001f, "coverage stays under the deck at " + t + ": " + dry + " " + wet);
        }
        // 3. the day: more cloud at 14:00 than at 02:00 the same day (the day values hold from morning to evening: compare the pure function)
        check(CloudWeather.coherentCover(0.4f, 0.5f, 8f / 24f, 0.6f) > CloudWeather.coherentCover(0.4f, 0.5f, 20f / 24f, 0.6f) + 0.05f, "afternoons are cloudier than nights");
        // 4. rain announces itself: the timer runs down over 3 minutes, the sky fills before the first drop, never past the deck's edge
        CloudWeather w = settled(noon, 0f, 0.6f);
        float start = w.coverage, last = start;
        for (int s = 0; s <= 180; s++) {
            w.rainSoon = s / 180f; w.update(noon + s / 1200.0, 0f, 0f, 1f, false, SEED);
            check(w.coverage >= last - 1e-4f, "the sky fills steadily before rain: " + w.coverage + " after " + last + " at " + s + " s");
            last = w.coverage;
        }
        check(last > 0.9f && last <= 1.0f, "the sky is nearly closed when the rain starts, not yet a deck: " + last + " (from " + start + ")");
        // 5. the rain itself: the deck (coverage above 1), as before
        for (int s = 0; s < 30; s++) { w.rainSoon = 0f; w.update(noon + (181 + s) / 1200.0, Math.min(1f, s / 5f), 0f, 1f, false, SEED); }
        check(w.coverage > 1.5f, "rain closes the sky into the deck: " + w.coverage);
        // 6. ... and leaves slowly: still mostly cloudy 20 s after the last drop, breaking up at 75 s, the day's sky again by 4 minutes
        double t0 = noon + 211 / 1200.0; float at20 = 0, at75 = 0, at240 = 0;
        for (int s = 1; s <= 240; s++) {
            w.update(t0 + s / 1200.0, Math.max(0f, 1f - s / 5f), 0f, 1f, false, SEED);
            if (s == 20) at20 = w.coverage; if (s == 75) at75 = w.coverage; if (s == 240) at240 = w.coverage;
        }
        float day = settled(t0 + 240 / 1200.0, 0f, 0.6f).coverage;
        check(at20 > 0.85f && at20 <= 1.02f, "20 s after the rain the sky is still mostly cloud, the deck already open: " + at20);
        check(at75 < at20 - 0.05f && at75 > day + 0.05f, "75 s after the rain the clouds are breaking up: " + at75 + " between " + day + " and " + at20);
        check(Math.abs(at240 - day) < 0.02f, "4 minutes after the rain the day's sky is back: " + at240 + " vs " + day);
        // 7. a teleport (snap) forgets the rain that fell elsewhere
        CloudWeather tp = settled(noon, 1f, 0.6f); tp.update(noon, 0f, 0f, 0f, true, SEED);
        check(Math.abs(tp.coverage - settled(noon, 0f, 0.6f).coverage) < 1e-5f, "a snap takes the day's sky at once: " + tp.coverage);
        System.out.printf("OK coherent weather: day %.2f -> %.2f before rain -> deck -> %.2f / %.2f / %.2f at 20 / 75 / 240 s after it%n", start, last, at20, at75, at240);
    }
}
