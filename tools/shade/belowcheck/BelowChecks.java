// Copyright 2026 mcopt-shade contributors. Apache-2.0.
import java.lang.reflect.*;
import java.nio.*;
import java.util.*;
import mcopt.metal.shade.*;
import mcopt.metal.shade.clouds.*;

/** (issue #216) Which frames take the sky for another mod's (ForeignSky), and what Minecraft's clouds borrowed under water leave off. */
public class BelowChecks {
	static void check(boolean ok, String why) { if (!ok) throw new AssertionError(why); }

	static Object hidden(Class<?> c, String name, Object... args) throws Exception {
		for (Method m : c.getDeclaredMethods()) if (m.getName().equals(name) && m.getParameterCount() == args.length) {
			m.setAccessible(true);
			return m.invoke(null, args);
		}
		throw new AssertionError(name);
	}

	static final float[] FOG = {0.75f, 0.85f, 1f}, SKY = {0.5f, 0.66f, 1f}, WATER = {0.02f, 0.1f, 0.15f}, NIGHT = {0f, 0f, 0f};

	/** One frame: what the game says about it, then whether the shader's sky was drawn in it. */
	static boolean frame(boolean overworld, boolean sky, boolean air, boolean own) {
		ForeignSky.frame(overworld, sky, air, air ? FOG : WATER, SKY);
		if (own) ForeignSky.own();
		return ForeignSky.now();
	}

	static int packed(float[] c) {
		return Math.round(c[0] * 255) | Math.round(c[1] * 255) << 8 | Math.round(c[2] * 255) << 16;
	}

	public static void main(String[] a) throws Exception {
		check(!frame(true, true, true, true) && !frame(true, true, true, true), "the shader's sky");
		check(!frame(true, true, true, false) && frame(true, true, true, false), "another mod's sky, from the next frame on");
		check(frame(true, true, false, false) && frame(true, true, false, false), "and under water");
		check((int) (float) hidden(ForeignSky.class, "fog") == packed(FOG), "under water the air's fog colour, not the water's");
		ForeignSky.frame(true, true, false, WATER, NIGHT);
		check((int) (float) hidden(ForeignSky.class, "fog") == 0, "which goes dark with the sky");
		check(frame(true, false, true, false) && frame(true, false, true, false), "a frame without a sky (lava, blindness) keeps the answer");
		System.setProperty("mcopt.shade.foreignSky", "false");
		check(!ForeignSky.now(), "the switch, live");
		System.clearProperty("mcopt.shade.foreignSky");
		check(!frame(false, true, true, false), "only in the overworld");
		frame(true, true, true, true);
		check(!frame(true, true, true, true), "the shader's sky again");
		for (int i = 0; i < 3; i++) check(!frame(true, false, true, false), "a boss's fog hides the sky: not another mod's");
		System.out.println("OK another mod's sky: told from the sky pipeline, a frame later; kept through frames without a sky");

		Field borrowed = ShadeClouds.class.getDeclaredField("borrowed");
		borrowed.setAccessible(true);
		ShadeFrame f = new ShadeFrame();
		f.sunDir.set(0.3f, 0.9f, 0.3f).normalize();
		f.moonDir.set(f.sunDir).negate();
		f.width = f.height = 480;
		f.view.identity();
		f.proj.setPerspective(1.2f, 1f, 768f, 0.05f, true);
		f.proj.mul(f.view, f.viewProj);
		f.viewProj.invert(f.invViewProj);
		f.prevViewProj.set(f.viewProj);
		f.updateAtmosphere(0f, true);
		CloudWeather w = new CloudWeather();
		w.update(0.25, 0f, 0f, 0f, true, 0L);
		float[] shadow = new float[2];
		for (int i = 0; i < 2; i++) {
			borrowed.setBoolean(null, i == 1);
			CloudParams p = new CloudParams();
			p.vanillaCells = i == 1;
			ByteBuffer b = ByteBuffer.allocateDirect(CloudParams.SIZE).order(ByteOrder.LITTLE_ENDIAN), l = ByteBuffer.allocateDirect(ShadeLook.SIZE).order(ByteOrder.LITTLE_ENDIAN);
			p.pack(b, f, w);
			p.packLook(l, true);
			check(ShadeClouds.blocky() == (i == 1) && b.getFloat(416 + 12) == (i == 1 ? 2f : 0f), "the march's style: the game's cells when borrowed");
			shadow[i] = l.getFloat(ShadeLook.CLOUDS0 + 8);
			check(l.getFloat(ShadeLook.CLOUDS0 + 12) == 1f, "drawn in the sky and in the window");
		}
		check(shadow[0] > 0f && shadow[1] == 0f, "no shadows from borrowed clouds");
		check(ShadeClouds.groundShade() == 0f && Float.isNaN(ShadeClouds.skyCoverage()) && Float.isNaN(ShadeClouds.layerBase()) && ShadeClouds.noise() == 0L, "and nothing else");
		borrowed.setBoolean(null, false);
		System.out.println("OK Minecraft's clouds borrowed under water: the game's cells, no shadows, nothing for the rest");
	}
}
