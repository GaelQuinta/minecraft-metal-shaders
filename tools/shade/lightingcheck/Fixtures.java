// Copyright 2026 mcopt-shade contributors. Apache-2.0.
import java.nio.*;
import java.nio.file.*;
import java.util.*;
import mcopt.metal.shade.*;

/** Pack real game uniforms and exercise live settings and CPU exposure. Also runs against a previous jar. */
public class Fixtures {
    static final String KEY = "mcopt.shade.lighting", STRENGTH = "mcopt.shade.naturalStrength";
    static void check(boolean ok, String why) { if (!ok) throw new AssertionError(why); }
    static ShadeFrame frame(String name) {
        ShadeFrame f = new ShadeFrame();
        double[] d = new double[3]; ShadeSky.celestial(Math.toRadians(name.equals("night") ? 160 : name.equals("sunset") ? 90 : 25), d);
        f.sunDir.set((float)d[0], (float)d[1], (float)d[2]); f.moonDir.set(f.sunDir).negate();
        f.eyeSkyLight = name.equals("interior") ? 7 : name.equals("cave") ? 0 : 15;
        f.shadowsEnabled = true; f.width = 3840; f.height = 2160;
        f.rain = name.equals("rain") || name.equals("storm") ? 1 : 0; f.thunder = name.equals("storm") ? 1 : 0;
        f.nightVision = name.equals("nightvision") ? 1 : 0;
        f.minAmbient = .0125f + .25f * f.nightVision;
        f.underwater = name.equals("underwater"); f.fogType = f.underwater ? ShadeFrame.FOG_WATER : ShadeFrame.FOG_AIR;
        f.dimension = name.equals("nether") ? ShadeFrame.DIM_NETHER : name.equals("end") ? ShadeFrame.DIM_END : ShadeFrame.DIM_OVERWORLD;
        return f;
    }
    /** A frame under the open sky at a sun angle (0 noon, 90 sunset, 180 midnight); shade: the clouds' share of the light (ShadeFrame.cloudShade). */
    static ShadeFrame at(int sunAngleDeg, float moonPhase, float rain, float thunder, float shade) {
        ShadeFrame f = frame("night"); double[] d = new double[3]; ShadeSky.celestial(Math.toRadians(sunAngleDeg), d);
        f.sunDir.set((float)d[0], (float)d[1], (float)d[2]); f.moonDir.set(f.sunDir).negate();
        f.moonPhase = moonPhase; f.rain = rain; f.thunder = thunder; f.cloudShade = shade; f.updateAtmosphere(0, true);
        return f;
    }
    static byte[] pack(ShadeFrame f, ShadeLook l) {
        ByteBuffer b = ByteBuffer.allocateDirect(ShadeFrame.SIZE + ShadeLook.SIZE + 112).order(ByteOrder.LITTLE_ENDIAN);
        f.pack(b.slice(0, ShadeFrame.SIZE)); l.pack(b.slice(ShadeFrame.SIZE, ShadeLook.SIZE), f);
        int p = ShadeFrame.SIZE + ShadeLook.SIZE;
        b.putFloat(p+64, 2); b.putFloat(p+68, 4); b.position(p+72); l.putHdrCurve(b, 4); b.putFloat(p+92, 1);
        byte[] bytes = new byte[b.capacity()]; b.position(0); b.get(bytes); return bytes;
    }
    static byte[] snapshot(String name) {
        System.setProperty("mcopt.shade.light2", name.equals("oldlight") ? "false" : "true");
        ShadeFrame f = frame(name); ShadeLook l = new ShadeLook(); f.updateAtmosphere(0, true); l.update(f, 0, 1f/60); l.snapExposure();
        return pack(f, l);
    }
    static void materialLook(Path out) throws Exception {
        String[] keys = {"mcopt.shade.blackHole", "mcopt.shade.user.blackHoleDisk", "mcopt.shade.pbr.singleTap",
                         "mcopt.shade.lava.noise", "mcopt.shade.lava.max"};
        String[] values = {"large", "1.75", "true", "0", "0.25"};
        String[] previous = new String[keys.length];
        for (int i = 0; i < keys.length; i++) previous[i] = System.setProperty(keys[i], values[i]);
        try {
            for (int noise = 0; noise <= 1; noise++) {
                System.setProperty(keys[3], Integer.toString(noise));
                byte[] data = snapshot("outdoor");
                ByteBuffer b = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN).position(ShadeFrame.SIZE).slice().order(ByteOrder.LITTLE_ENDIAN);
                check(ShadeLook.WATER_SKY == 1424 && ShadeLook.HAND_GLOW == 1440 && ShadeLook.SURFACE_FX == 1456 && ShadeLook.END_FX == 1472, "merged ShadeLook offsets");
                check(ShadeLook.SIZE == 1488 && ShadeLook.SIZE == ShadeLook.END_FX + 16 && ShadeLook.SIZE <= 1536, "look ring slot");
                check(b.getLong(ShadeLook.HAND_GLOW) == 0L, "no held lamps by default");
                check(b.getFloat(ShadeLook.LOOK_EM + 8) == .0698f && b.getFloat(ShadeLook.LOOK_EM + 12) == 1.75f, "black hole lanes");
                check(b.getFloat(ShadeLook.PBR2 + 12) == 1 && b.getFloat(ShadeLook.PBR3) == noise, "single tap and lava noise");
                check(b.getFloat(ShadeLook.PBR3 + 12) == noise * (100 + 256 * 25 + 65536 * 26), "lava range");
                Files.write(out.resolve("lava-" + noise + ".bin"), data);
            }
        } finally {
            for (int i = 0; i < keys.length; i++) {
                if (previous[i] == null) System.clearProperty(keys[i]); else System.setProperty(keys[i], previous[i]);
            }
        }
        System.out.println("OK independent black hole, single tap and lava controls");
    }
    /** (issue #168) the air haze's colour: blue as released at 0 and unset, one sigma for every channel at 1, the same luminance all along. */
    static void hazeColour() {
        String key = "mcopt.shade.user.hazeColour";
        byte[] released = snapshot("outdoor");
        float[] first = null;
        try {
            for (float k : new float[] {0f, .25f, .5f, 1f}) {
                System.setProperty(key, Float.toString(k));
                byte[] now = snapshot("outdoor");
                if (k == 0f) check(Arrays.equals(released, now), "haze colour 0 is the released uniform, bit for bit");
                ByteBuffer b = ByteBuffer.wrap(now).order(ByteOrder.LITTLE_ENDIAN).position(ShadeFrame.SIZE).slice().order(ByteOrder.LITTLE_ENDIAN);
                float r = b.getFloat(ShadeLook.FOG_R), g = b.getFloat(ShadeLook.FOG_R + 4), bl = b.getFloat(ShadeLook.FOG_R + 8);
                float y = .2126f * r + .7152f * g + .0722f * bl;
                if (first == null) first = new float[] {bl / r, y};
                check(Math.abs(y / first[1] - 1) < 1e-4f, "the haze's density stays at colour " + k);
                check(k < 1f || Math.abs(bl / r - 1) < 1e-4f && Math.abs(g / r - 1) < 1e-4f, "neutral haze");
                // only the air layer's extinction moves
                for (int i = 0; i < now.length; i++) check(i >= ShadeFrame.SIZE + ShadeLook.FOG_R && i < ShadeFrame.SIZE + ShadeLook.FOG_R + 12 || now[i] == released[i], "only fogR.rgb moves");
                System.out.printf(Locale.ROOT, "  haze colour %3.0f%%: blue / red extinction %.2f%n", k * 100, bl / r);
            }
        } finally { System.clearProperty(key); }
        System.out.println("OK air haze colour");
    }
    /** (issue #218) Snell's window under water: 0 in the shader's units (the real window) as released and unset, open at 0 %. */
    static void snellWindow() {
        String key = "mcopt.shade.water.snell";
        byte[] released = snapshot("underwater");
        int at = ShadeFrame.SIZE + ShadeLook.WATER_SKY;
        try {
            for (float k : new float[] {1f, .75f, .25f, 0f}) {
                System.setProperty(key, Float.toString(k));
                byte[] now = snapshot("underwater");
                check(k < 1f || Arrays.equals(released, now), "Snell 100 % is the released uniform, bit for bit");
                check(ByteBuffer.wrap(now).order(ByteOrder.LITTLE_ENDIAN).getFloat(at) == 1f - k, "window opening at " + k);
                for (int i = 0; i < now.length; i++) check(i >= at && i < at + 4 || now[i] == released[i], "only waterSky.x moves");
            }
        } finally { System.clearProperty(key); }
        System.out.println("OK Snell's window");
    }
    static void endLook(Path out) throws Exception {
        String[] keys = {"mcopt.shade.endGalaxies", "mcopt.shade.endVoid", "mcopt.shade.blackHole",
                         "mcopt.shade.dims.endFog", "mcopt.shade.snowGlow", "mcopt.shade.entityRim"};
        String[] previous = Arrays.stream(keys).map(System::clearProperty).toArray(String[]::new);
        try {
            for (int mode = 0; mode < 8; mode++) {
                for (int i = 0; i < 3; i++) {
                    if ((mode & (1 << i)) != 0) System.setProperty(keys[i], i == 2 ? "large" : "1");
                    else if (i < 2) System.setProperty(keys[i], "0"); // galaxies/storm default on in this branch: 0 is off
                    else System.clearProperty(keys[i]);
                }
                if (mode == 1) {
                    System.setProperty(keys[3], "2");
                    System.setProperty(keys[4], "1.5");
                    System.setProperty(keys[5], "0.5");
                }
                byte[] data = snapshot("end");
                ByteBuffer b = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN);
                int e = ShadeFrame.SIZE + ShadeLook.END_FX, s = ShadeFrame.SIZE + ShadeLook.SURFACE_FX;
                check(b.getFloat(e) == (mode & 1) && b.getFloat(e + 8) == ((mode >> 1) & 1), "galaxies and void independent");
                check(b.getFloat(e + 4) == (mode == 0 ? 1f : 2f), "layered fog default and upper limit");
                check(b.getFloat(s) == 0 && b.getFloat(s + 4) == (mode == 0 ? 0f : 1.5f)
                    && b.getFloat(s + 8) == (mode == 0 ? 0f : 0.5f), "surface controls independent");
                // Stand in for the game's End palette, key light and camera at island height.
                b.putFloat(ShadeFrame.CAMERA_BLOCK + 4, 64f);
                b.putFloat(ShadeFrame.LIGHT_DIR_WORLD, .6f).putFloat(ShadeFrame.LIGHT_DIR_WORLD + 4, .8f)
                    .putFloat(ShadeFrame.LIGHT_DIR_WORLD + 8, 0f);
                for (int i = 0; i < 8; i++) {
                    int c = ShadeFrame.HORIZON + 16 * i;
                    b.putFloat(c, .12f).putFloat(c + 4, .06f).putFloat(c + 8, .28f);
                }
                Files.write(out.resolve("end-" + mode + ".bin"), data);
            }
            ByteBuffer overworld = ByteBuffer.wrap(snapshot("outdoor")).order(ByteOrder.LITTLE_ENDIAN);
            for (int i = 0; i < 4; i++) check(overworld.getFloat(ShadeFrame.SIZE + ShadeLook.END_FX + 4 * i) == 0,
                "End controls cleared in the Overworld");
        } finally {
            for (int i = 0; i < keys.length; i++) {
                if (previous[i] == null) System.clearProperty(keys[i]); else System.setProperty(keys[i], previous[i]);
            }
        }
    }
    public static void main(String[] args) throws Exception {
        Path out = Path.of(args[0]); Files.createDirectories(out);
        boolean baseline = args.length > 1 && args[1].equals("baseline");
        Files.writeString(out.resolve("post.metal"), ShadeMsl.post()
            + (baseline ? "" : "\n" + ShadeMsl.resource("colorlight.metal") + "\n"));
        String[] names = {"outdoor", "interior", "cave", "night", "rain", "storm", "nightvision", "underwater", "nether", "end", "sunset", "oldlight"};
        for (String name : names) for (String mode : new String[]{"current", "natural"}) {
            System.setProperty(KEY, mode); System.setProperty("mcopt.shade.light2", name.equals("oldlight") ? "false" : "true");
            ShadeFrame f = frame(name); ShadeLook l = new ShadeLook(); f.updateAtmosphere(0, true); l.update(f, 0, 1f/60); l.snapExposure();
            Files.write(out.resolve(name + "-" + mode + ".bin"), pack(f, l));
        }
        System.setProperty("mcopt.shade.light2", "true");
        if (baseline) return;
        materialLook(out);
        hazeColour();
        snellWindow();
        endLook(out);
        caveLook(out);
        // Current is the default, and changing the same live option back restores the packed scene.
        ShadeOption option = ShadeOptions.all().stream().filter(o -> o.key.equals(KEY)).findFirst().orElseThrow();
        option.reset(); check(option.pos() == 0, "Current default"); option.set(1);
        ShadeSettings.save(out.resolve("settings"));
        check(Files.readString(out.resolve("settings/config/mcopt.properties")).contains(KEY + "=natural"), "Natural saved");
        option.set(0); ShadeSettings.save(out.resolve("settings"));
        check(!Files.readString(out.resolve("settings/config/mcopt.properties")).contains(KEY + "=natural"), "Current reset saved");
        for (String name : names) {
            byte[] a = Files.readAllBytes(out.resolve(name + "-current.bin"));
            byte[] b = Files.readAllBytes(out.resolve(name + "-natural.bin"));
            ByteBuffer n = ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN);
            float weight = n.getFloat(ShadeFrame.SIZE + ShadeLook.USER3);
            if (Set.of("night", "nightvision", "underwater", "nether", "end", "sunset", "oldlight").contains(name))
                check(Arrays.equals(a, b), name + " must preserve Current exactly");
            else check(weight > 0 && weight <= 1, name + " daylight weight");
        }
        ShadeOption strength = ShadeOptions.all().stream().filter(o -> o.key.equals(STRENGTH)).findFirst().orElseThrow();
        strength.reset(); check(strength.pos() == 50, "original Natural is the midpoint/default");
        option.set(1);
        for (int percent : new int[]{0,25,50,75,100}) {
            strength.set(percent);
            for (String name : names) {
                byte[] bytes = snapshot(name);
                if (name.equals("interior")) Files.write(out.resolve("strength-" + percent + ".bin"), bytes);
                if (percent == 0) check(Arrays.equals(bytes, Files.readAllBytes(out.resolve(name + "-current.bin"))), "0% restores Current: " + name);
                if (percent == 50) check(Arrays.equals(bytes, Files.readAllBytes(out.resolve(name + "-natural.bin"))), "50% preserves Natural: " + name);
                ByteBuffer b = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN);
                float weight = b.getFloat(ShadeFrame.SIZE + ShadeLook.USER3);
                check(weight >= 0 && weight <= 2, "bounded slider strength");
                for (int offset : new int[]{ShadeLook.EXPOSURE_CFG + 4, ShadeLook.EXPOSURE_CFG + 8, ShadeLook.EXPOSURE_CFG + 12})
                    check(b.getFloat(ShadeFrame.SIZE + offset) > 0, "positive exposure bounds/times at " + percent);
                if (Set.of("night", "nightvision", "underwater", "nether", "end", "sunset", "oldlight").contains(name))
                    check(Arrays.equals(bytes, Files.readAllBytes(out.resolve(name + "-current.bin"))), "slider preserves guarded scene: " + name);
            }
        }
        System.setProperty("mcopt.shade.light2", "true");
        strength.set(37); ShadeSettings.save(out.resolve("settings"));
        Properties saved = new Properties(); try (var reader = Files.newBufferedReader(out.resolve("settings/config/mcopt.properties"))) { saved.load(reader); }
        check(Math.abs(Float.parseFloat(saved.getProperty(STRENGTH)) - .74f) < 1e-6, "slider saved");
        option.set(0); check(Arrays.equals(snapshot("interior"), Files.readAllBytes(out.resolve("interior-current.bin"))), "Current ignores strength");
        strength.reset(); ShadeSettings.save(out.resolve("settings"));
        check(!Files.readString(out.resolve("settings/config/mcopt.properties")).contains(STRENGTH + "="), "slider reset removes override");
        System.setProperty(KEY, "natural");
        for (String value : new String[]{"-1", "2.5", "NaN"}) {
            System.setProperty(STRENGTH, value);
            ByteBuffer b = ByteBuffer.wrap(snapshot("outdoor")).order(ByteOrder.LITTLE_ENDIAN);
            float weight = b.getFloat(ShadeFrame.SIZE + ShadeLook.USER3);
            check(weight == (value.equals("-1") ? 0 : value.equals("2.5") ? 2 : 1), "clamp/invalid strength fallback");
        }
        strength.set(100); ShadeFrame strong = frame("outdoor"); strong.updateAtmosphere(0, true); float openExposure = strong.exposure;
        for (int i=0;i<1200;i++) {
            strong.eyeSkyLight = i < 600 ? 0 : 15; float previous = strong.exposure; strong.updateAtmosphere(1f/60, false);
            check(Float.isFinite(strong.exposure) && strong.exposure > 0 && strong.exposure <= openExposure * 2.001f, "strong endpoint exposure bounded");
            check(i < 600 ? strong.exposure >= previous - 1e-6 : strong.exposure <= previous + 1e-6, "strong endpoint adapts monotonically");
        }
        strength.reset();
        System.out.println("OK 0/25/50/75/100% slider, exact endpoint uniforms, persistence/reset, guards, bounds and strongest adaptation");
        StringBuilder trace = new StringBuilder("mode,frame,eye_sky,cpu_exposure\n");
        for (String mode : new String[]{"current", "natural"}) {
            System.setProperty(KEY, mode); ShadeFrame f = frame("outdoor"); f.updateAtmosphere(0, true);
            float outdoor = f.exposure;
            for (int i = 0; i < 1800; i++) {
                f.eyeSkyLight = i < 120 || i >= 1020 ? 15 : 3;
                float previous = f.exposure; f.updateAtmosphere(1f/60, false);
                check(Float.isFinite(f.exposure) && f.exposure > 0, "finite adapting exposure");
                if (i > 120 && i < 1020) check(f.exposure >= previous - 1e-6, "monotonic room adaptation");
                if (i > 1020) check(f.exposure <= previous + 1e-6, "monotonic daylight adaptation");
                if (mode.equals("natural")) check(f.exposure / outdoor <= 2.829f, "reference interior lift <= 1.5 EV");
                trace.append(mode).append(',').append(i).append(',').append(f.eyeSkyLight).append(',').append(f.exposure).append('\n');
            }
            // Switching back in the same frame object must converge to the original reference.
            System.setProperty(KEY, "current"); f.updateAtmosphere(0, true); ShadeLook l = new ShadeLook(); l.update(f, 0, 1f/60); l.snapExposure();
            check(Arrays.equals(pack(f,l), Files.readAllBytes(out.resolve("outdoor-current.bin"))), "live switch restores original uniforms");
        }
        Files.writeString(out.resolve("adaptation.csv"), trace);
        System.out.println("OK live setting/save/reset, default, reference cap, adaptation, weather/night/dimension/vision guards and return to Current");
        // Dark nights (ShadeLook.darkNightEv): every night's exposure sits pinned at the cap, so whatever took light away at night
        // (the rain, the deck the rain leaves behind, the meter's allowance leaving at dusk before the moon's light is there) read
        // black. Under the open sky the eye now adapts until the ground's light reaches a level: 0.8 of the same night's clear
        // midnight and at least the rain's without rain, the rain's in rain (0.0325 before exposure, x1.2 in thunder). Days, clear
        // midnights, caves and other dimensions keep the exposure they had.
        System.setProperty(KEY, "current");
        String[] weathers = {"clear", "under clouds", "rain", "thunder"};
        for (float phase : new float[] {0f, 0.25f, 0.5f, 1f}) {
            ShadeFrame mid = at(180, phase, 0, 0, 0);
            ShadeLook midLook = settle(mid, 1);
            float midShown = shown(mid, midLook), midGround = midShown * ground(mid);
            check(midLook.exposureRef == ref(mid, 0), "a clear midnight keeps its exposure at moon phase " + phase + ": " + midLook.exposureRef + " vs " + ref(mid, 0));
            for (int w = 0; w < 4; w++) {
                float level = w < 2 ? Math.max(.8f * midGround, .0325f * midShown) : .0325f * midShown * (w == 3 ? 1.2f : 1f), before = 0;
                for (int deg = 0; deg <= 360; deg += 2) {
                    String where = " (" + weathers[w] + ", sun angle " + deg + ", moon phase " + phase + ")";
                    ShadeFrame f = at(deg, phase, w >= 2 ? 1 : 0, w == 3 ? 1 : 0, w >= 1 ? .8f : 0f);
                    ShadeLook on = settle(f, 1);
                    float r = on.exposureRef, g = shown(f, on) * ground(f);
                    ShadeLook off = settle(f, 0);
                    float r0 = off.exposureRef, g0 = shown(f, off) * ground(f);
                    check(r >= r0 && r <= r0 * 8.001f, "the eye gains 0 to 3 stops" + where + ": " + r + " vs " + r0);
                    if (deg <= 80 || deg >= 280) check(r == r0, "the day keeps its exposure" + where + ": " + r + " vs " + r0);
                    // the ground's light on the picture reaches the level (as far as 3 stops go), and the eye adapts no further than that
                    check(g >= Math.min(level, g0 * 8f) * .995f, "the ground is held at its level" + where + ": " + g + " vs " + level);
                    if (r > r0 * 1.0001f) check(g <= level * 1.005f, "the eye adapts no further than the level" + where + ": " + g + " vs " + level);
                    if (w >= 2 && deg >= 110 && deg <= 250) check(r > r0 * 1.5f, "a rainy night adapts" + where + ": " + r + " vs " + r0);
                    // the picture never jumps as the light goes: from sunset on the rain's ground falls to its level and stays there
                    if (w >= 2 && deg > 90 && deg <= 180) check(g < before * 1.01f && g > before / 1.6f, "the rain's ground only darkens toward the night, without a jump" + where + ": " + before + " -> " + g);
                    before = g;
                }
            }
        }
        // the levels are below what the moon gives: a full moon's storm stays well under its clear night, and its clouded night under it too
        ShadeFrame fullClear = at(180, 1f, 0, 0, 0), fullStorm = at(180, 1f, 1, 1, .8f), fullClouds = at(180, 1f, 0, 0, .8f);
        float clearGround = ref(fullClear, 1) * ground(fullClear);
        check(ref(fullStorm, 1) * ground(fullStorm) < 0.7f * clearGround, "under the full moon a storm night stays well below the clear one");
        check(ref(fullClouds, 1) * ground(fullClouds) < 0.85f * clearGround, "under the full moon a clouded night stays below the clear one");
        // the twilight the meter still covers keeps its exposure: the sun 3 degrees under the horizon, any moon
        ShadeFrame twilight = at(93, 1f, 0, 0, 0);
        check(ref(twilight, 1) == ref(twilight, 0), "the twilight keeps its exposure: " + ref(twilight, 1) + " vs " + ref(twilight, 0));
        // twice the level is one more stop
        ShadeFrame early = at(110, 0.5f, 0, 0, 0);
        check(ref(early, 1) > ref(early, 0) * 1.2f && Math.abs(ref(early, 2) / ref(early, 1) - 2f) < 0.01f, "the option at 200 % is one more stop: " + ref(early, 2) + " vs " + ref(early, 1) + " vs " + ref(early, 0));
        // (a cave: the eye's sky light is smoothed over 1.5 s, after ref's 10 s a trace of the open sky is left)
        ShadeFrame cave = at(180, 1f, 1, 1, .8f), nether = frame("nether");
        cave.eyeSkyLight = 0;
        check(Math.abs(ref(cave, 1) / ref(cave, 0) - 1f) < 1e-4f, "a cave keeps its exposure on a storm night: " + ref(cave, 1) + " vs " + ref(cave, 0));
        check(ref(nether, 1) == ref(nether, 0), "the Nether keeps its exposure: " + ref(nether, 1) + " vs " + ref(nether, 0));
        System.clearProperty("mcopt.shade.user.darkAdapt");
        System.out.println("OK dark nights: the eye adapts under the open sky from dusk to dawn, under clouds and in rain, at every moon phase; days, twilights, clear midnights, caves and the Nether keep their exposure");
    }
    private static void caveLook(Path out) throws Exception {
        ShadeOption slider = ShadeOptions.all().stream().filter(o -> o.key.equals(ShadeLook.CAVE_LOOK_KEY)).findFirst().orElseThrow();
        ShadeOption glow = ShadeOptions.all().stream().filter(o -> o.key.equals(ShadeLook.CAVE_GLOW_KEY)).findFirst().orElseThrow();
        glow.reset();
        check(glow.pos() == 100, "weak glow defaults to 100 percent");
        System.setProperty(KEY, "current");
        ShadeFrame f = frame("cave");
        ShadeLook look = settle(f, 1);
        slider.reset();
        check(slider.pos() == 0, "cave look defaults to zero");
        byte[] off = cavePack(f, look);
        Files.write(out.resolve("cave-look-0.bin"), off);
        slider.set(100);
        byte[] on = cavePack(f, look);
        Files.write(out.resolve("cave-look-100.bin"), on);
        ByteBuffer b = ByteBuffer.wrap(on).order(ByteOrder.LITTLE_ENDIAN);
        check(b.getFloat(ShadeFrame.SIZE + ShadeLook.DT + 8) == 1f, "full cave strength at zero eye skylight");
        ByteBuffer before = ByteBuffer.wrap(off).order(ByteOrder.LITTLE_ENDIAN);
        check(b.getFloat(ShadeFrame.SIZE + ShadeLook.EXPOSURE_CFG + 4) == before.getFloat(ShadeFrame.SIZE + ShadeLook.EXPOSURE_CFG + 4),
            "cave meter keeps the original upward range");
        check(Math.abs(b.getFloat(ShadeFrame.SIZE + ShadeLook.GRADE2 + 12) - .0007f) < 1e-7f, "cave display toe keeps 28 percent");
        check(b.getFloat(ShadeFrame.SIZE + ShadeLook.EYE) == before.getFloat(ShadeFrame.SIZE + ShadeLook.EYE) * .5f,
            "cave air retains the round-two local neutral fill");
        check(b.getFloat(ShadeFrame.SIZE + ShadeLook.FANTASY + 12) == 1f, "weak glow packs its default");
        System.setProperty("mcopt.shade.user.torch", "0.3");
        Files.write(out.resolve("cave-torch-30.bin"), cavePack(f, look));
        System.clearProperty("mcopt.shade.user.torch");
        glow.set(0);
        Files.write(out.resolve("cave-glow-0.bin"), cavePack(f, look));
        b = ByteBuffer.wrap(cavePack(f, look)).order(ByteOrder.LITTLE_ENDIAN);
        check(b.getFloat(ShadeFrame.SIZE + ShadeLook.FANTASY + 12) == 0f, "weak glow follows its own slider");
        slider.set(50);
        b = ByteBuffer.wrap(cavePack(f, look)).order(ByteOrder.LITTLE_ENDIAN);
        check(b.getFloat(ShadeFrame.SIZE + ShadeLook.DT + 8) == .5f, "live cave midpoint");
        String hazeKey = "mcopt.shade.user.distanceHaze";
        ShadeFrame opening = frame("cave");
        opening.eyeSkyLight = 4;
        ShadeLook openingLook = settle(opening, 1);
        slider.set(75);
        System.setProperty(hazeKey, "1");
        opening.updateAtmosphere(0, true);
        byte[] hazeOn = cavePack(opening, openingLook);
        System.setProperty(hazeKey, "0");
        opening.updateAtmosphere(0, true);
        byte[] hazeOff = cavePack(opening, openingLook);
        System.clearProperty(hazeKey);
        int haze = ShadeFrame.FOG_SKY + 8;
        check(ByteBuffer.wrap(hazeOn).order(ByteOrder.LITTLE_ENDIAN).getFloat(haze) == .0008f, "live distance haze at 100%");
        check(ByteBuffer.wrap(hazeOff).order(ByteOrder.LITTLE_ENDIAN).getFloat(haze) == 0f, "live distance haze at zero");
        check(Arrays.equals(hazeOn, 0, haze, hazeOff, 0, haze)
            && Arrays.equals(hazeOn, haze + 4, hazeOn.length, hazeOff, haze + 4, hazeOff.length),
            "distance haze only changes the packed aerial density");
        Files.write(out.resolve("cave-opening-haze-on.bin"), hazeOn);
        Files.write(out.resolve("cave-opening-haze-off.bin"), hazeOff);
        slider.reset();
        check(Arrays.equals(off, cavePack(f, look)), "live reset restores packed cave frame exactly");
        glow.set(200);
        check(Arrays.equals(off, cavePack(f, look)), "glow slider is inert at cave look zero");
        glow.reset();
        for (String scene : new String[]{"outdoor", "interior", "nether", "underwater", "nightvision", "oldlight"}) {
            ShadeFrame guarded = frame(scene);
            if (!scene.equals("outdoor") && !scene.equals("interior")) guarded.eyeSkyLight = 0;
            System.setProperty("mcopt.shade.light2", scene.equals("oldlight") ? "false" : "true");
            ShadeLook guardedLook = settle(guarded, 1);
            slider.set(0);
            byte[] guardedOff = cavePack(guarded, guardedLook);
            slider.set(100);
            check(Arrays.equals(guardedOff, cavePack(guarded, guardedLook)), "cave look preserves " + scene);
        }
        System.setProperty("mcopt.shade.light2", "true");
        slider.reset();
        System.out.println("OK live cave look, eye gate, exposure parity, black floor and exact reset");
    }

    private static byte[] cavePack(ShadeFrame f, ShadeLook look) {
        look.snapExposure();
        return pack(f, look);
    }

    /** The look for a frame, once the eye's sky light has settled; adapt: mcopt.shade.user.darkAdapt. */
    static ShadeLook settle(ShadeFrame f, int adapt) {
        System.setProperty("mcopt.shade.user.darkAdapt", String.valueOf(adapt));
        ShadeLook l = new ShadeLook();
        for (int i = 0; i < 40; i++) { f.updateAtmosphere(0, true); l.update(f, 0, .25f); } // (the game's order: the look grades the frame's light in place)
        return l;
    }
    /** That look's exposure reference. */
    static float ref(ShadeFrame f, int adapt) {
        return settle(f, adapt).exposureRef;
    }
    /**
     * The picture's exposure in a dark scene: the reference with what the meter adds to it, all it may (ShadeLook.exposureCfg.y) or
     * its share (exposureRef.y) of the 4 stops such a scene sits under its key.
     */
    static float shown(ShadeFrame f, ShadeLook l) {
        ByteBuffer b = ByteBuffer.wrap(pack(f, l)).order(ByteOrder.LITTLE_ENDIAN);
        float up = b.getFloat(ShadeFrame.SIZE + 736 + 4), share = b.getFloat(ShadeFrame.SIZE + 1008 + 4);
        return l.exposureRef * (float) Math.pow(2, Math.min(up, share * 4f));
    }
    /** The light on open ground (the graded light under the clouds' shadow, the sky's, the minimum), as darkNightEv meters it; after ref. */
    static float ground(ShadeFrame f) {
        float[] l = f.sky.light, a = f.sky.ambientSky;
        float y = Math.max(f.sky.lightDir[1], 0), t = Math.max(0, Math.min(1, (y - .04f) / .14f)), shade = f.cloudShade * t * t * (3 - 2 * t);
        return (.2126f * l[0] + .7152f * l[1] + .0722f * l[2]) * y * (1 - shade) + .2126f * a[0] + .7152f * a[1] + .0722f * a[2] + f.minAmbient;
    }
}
