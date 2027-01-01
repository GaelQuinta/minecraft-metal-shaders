/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.shade;

/**
 * (issue #216) Whether another mod draws the overworld's sky. The shader's sky lives in the game's sky pipeline (ShadeMsl.SKY): a mod
 * that draws a sky of its own leaves that pipeline unused, in the game's "Sky" pass or by cancelling it. A frame where the game
 * would draw its sky and the pipeline never came up had a foreign sky, or none; the next frame then takes it from the picture: the water
 * shows it instead of the shader's (water.metal, ShadeLook.waterSky), and the shader's clouds, which only its own sky
 * shows, are not drawn (ShadeClouds). mcopt.shade.foreignSky (live, on; off = the shader's sky and clouds in the water, as before).
 * Render thread only, and no game classes: the offline checks run it.
 */
public final class ForeignSky {
	private static boolean overworld, expected, own, foreign, air;
	private static final float[] FOG = new float[3], SKY = new float[3], NOW = new float[3];

	private ForeignSky() {
	}

	/** The game's sky pipeline, the shader's sky, is set in some pass of this frame (MetalRenderPass). */
	public static void own() {
		own = true;
	}

	/**
	 * Before each level frame (ShadeFrameUpdater), after the last one was drawn. expect: the game draws a sky in this frame (no boss fog,
	 * lava, powder snow or blindness); inAir: fog is the air's colour and not the water's. fog, sky: the game's colours, sRGB.
	 */
	public static void frame(boolean inOverworld, boolean expect, boolean inAir, float[] fog, float[] sky) {
		if (expected) foreign = !own; // (a frame without a sky says nothing: the last answer stays)
		own = false;
		overworld = inOverworld;
		expected = inOverworld && expect;
		if (!inOverworld) return;
		System.arraycopy(sky, 0, NOW, 0, 3);
		if (expected && inAir) {
			System.arraycopy(fog, 0, FOG, 0, 3);
			System.arraycopy(sky, 0, SKY, 0, 3);
			air = true;
		}
	}

	/** This frame's water and clouds take the sky for another mod's. */
	public static boolean now() {
		return overworld && foreign && Live.b("mcopt.shade.foreignSky", true);
	}

	/**
	 * The air's fog colour for what the water mirrors or refracts off screen: three sRGB bytes in a float (r + 256 g + 65536 b). Under water
	 * the game's fog is the water's, so the air's last one is kept, as much darker or lighter as the sky has become since.
	 */
	static float fog() {
		float then = luma(SKY), k = then > 0.02f ? Math.min(luma(NOW) / then, 1.5f) : 0f;
		float[] c = air && then > 0.02f ? FOG : NOW;
		if (c == NOW) k = 1f;
		return lane(c[0] * k) + 256f * lane(c[1] * k) + 65536f * lane(c[2] * k);
	}

	private static float luma(float[] c) {
		return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2];
	}

	private static float lane(float v) {
		return Math.round(Math.clamp(v, 0f, 1f) * 255f);
	}
}
