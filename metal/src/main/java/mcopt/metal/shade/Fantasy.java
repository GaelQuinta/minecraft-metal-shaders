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
 * The <b>Fantasy</b> style (mcopt.shade.look=fantasy, the fourth of ShadeSettings.LOOKS) and its own switches. A stylized,
 * storybook-lit look that bends the lighting maths away from photometric PBR instead of adding more of it:
 * <ul>
 * <li><b>Soft terminator, lifted shadows</b> (shade_m2.metal shadeSunShape and shadeFantasyFill): instead of a hard
 * {@code max(N.L, 0)} the diffuse term is a smoothstep, so the day/night line of a hill is a soft gradient, and the sky's fill
 * turns violet-indigo (a "twilight" colour) rather than the shade fading to grey or black. {@code mcopt.shade.fantasy.softness},
 * {@code .shadowTint}.</li>
 * <li><b>Golden sunlight</b> (ShadeLook.update): the direct light gets a warmer chroma and a little more energy by day, so lit
 * surfaces read golden against the cooler shade.</li>
 * <li><b>Broader block light</b> (shade_m2.metal, the F(b) curve): the torch falloff keeps more of its energy far from the
 * light, so a lantern's pool is bigger and softer and the coloured lights (soul torches, amethyst, portals) read on more
 * blocks. {@code mcopt.shade.fantasy.blockLight}.</li>
 * <li><b>Low valley mist</b> (ShadeLook.pack): the mist layer sits lower and is denser, so rivers, valleys and forest floors
 * gather a morning haze while the hills above stay clear. {@code mcopt.shade.fantasy.mist}.</li>
 * <li><b>Pastel sky</b> (sky_lut.metal shade_lut_fs): the chroma is pulled out of the sky at constant luminance toward a pale
 * violet-white and the top of the dome is lifted a little, so a deep blue reads as a light lilac and an evening stays softly
 * pink. Baked into the LUT, so the water's reflections and the fog fading into the sky follow it. {@code
 * mcopt.shade.fantasy.pastelSky}.</li>
 * <li><b>Painterly brush</b> (fantasy.metal, ShadePainterly): an optional structure-tensor + 8-sector oriented Kuwahara pass
 * that turns the frame into broad painted strokes, with a paper grain. Off by default (0 = the passes are not even encoded, so
 * it costs nothing) and independent of the style, so it can be tried with any look. {@code mcopt.shade.fantasy.painterly},
 * {@code .brush}.</li>
 * <li><b>Painted sky</b> (fantasy.metal, ShadePainterly): the sky painted with sweeping strokes. The brush above cannot paint
 * it - the brush takes its orientation from the image's structure tensor, and a smooth sky has no edges, so the tensor is
 * flat and the sky comes out as a soft blur of itself. So the sky is painted by a MODEL rather than a filter: the strokes
 * are bands at constant latitude (so they curve like a dome), each with its own slightly different value and hue, with
 * bristle streaks inside it. Painted by the brush's pass, so it costs no extra target, but independent of the brush setting:
 * it is painted before the brush's loop and applies with {@code .painterly} at 0 (the tensor pass is then skipped).
 * {@code mcopt.shade.fantasy.paintedSky}, {@code .paintedSkyStrokes}, {@code .paintedSkyWander}.</li>
 * <li><b>Magic light</b> (shade_m2.metal, fog.metal): the iridescent rim (a cyan-to-violet Fresnel edge around every silhouette, on the
 * terrain, the foliage and the water), the magic bloom (the halo's chromatic dispersion and its starburst streaks) and the blue
 * motes, which are points of light inside the fog's own march so the medium around them scatters their light.
 * {@code mcopt.shade.fantasy.iridescence}, {@code .bloomDispersion}, {@code .motes}.</li>
 * </ul>
 * Everything is live. Like Look2, the style is the master switch for the lighting items: {@link #k} is 0 for every item while
 * another style is selected, so epic / storybook / natural keep their exact numbers and this file costs them nothing.
 */
public final class Fantasy {
	public static final String KEY = "mcopt.shade.fantasy";
	/** ShadeSettings.LOOKS index of "fantasy". */
	public static final int LOOK = 3;
	/** The painterly brush (0..1), independent of the style; 0 by default. */
	public static final String PAINTERLY = KEY + ".painterly";

	private Fantasy() {
	}

	/** Whether the Fantasy style is the one selected (live). */
	public static boolean style() {
		return ShadeSettings.look() == LOOK;
	}

	/** An item's strength: 0 unless the Fantasy style is selected, else mcopt.shade.fantasy.item (live, 1 = the look's value). */
	public static float k(String item) {
		return style() ? Live.f(KEY + "." + item, 1f, 0f, 2f) : 0f;
	}

	/** A tuning value of the look (live): mcopt.shade.fantasy.name, def when unset. */
	public static float v(String name, float def, float min, float max) {
		return Live.f(KEY + "." + name, def, min, max);
	}

	/** Painterly brush strength 0..1, any style (0 = the painterly passes are skipped entirely on the command encoder). */
	public static float painterly() {
		return Live.f(PAINTERLY, 0f, 0f, 1f);
	}

	/**
	 * The painted sky's strength 0..1 (mcopt.shade.fantasy.paintedSky): how much the sky is painted with sweeping strokes.
	 *
	 * <p>The frame's brush cannot paint the sky: it takes its orientation from the image's structure tensor, and a smooth sky
	 * has no edges, so the tensor is flat, the brush stays circular, and the sky comes out as a soft blur of itself. So the
	 * sky gets its own stroke model, anchored to the sky's direction (so the strokes stay where they were painted when the
	 * camera turns, the way a painted dome does).
	 *
	 * <p>It rides on the painterly pass (no extra target) but does NOT require the brush: with {@code .painterly} at 0 this
	 * still paints the sky and leaves the world unpainted. Like the brush, it is independent of the style; 0 skips it.
	 */
	public static float paintedSky() {
		return Live.f(KEY + ".paintedSky", 0f, 0f, 1f);
	}

	/**
	 * The painted sky's stroke count (mcopt.shade.fantasy.paintedSkyStrokes; 2..40): how many bands lie between the horizon
	 * and the zenith. Fewer = broader strokes.
	 *
	 * <p>The bands are at constant latitude, so each one is a circle on the dome and curves away from the viewer at the sides
	 * and overhead - which is what makes a painted sky read as a dome rather than as a flat gradient.
	 */
	public static float paintedSkyStrokes() {
		return Live.f(KEY + ".paintedSkyStrokes", 9f, 2f, 40f);
	}

	/**
	 * The painted sky's wander (mcopt.shade.fantasy.paintedSkyWander; 0..1): how much the bands' edges drift as they curve
	 * around the dome.
	 *
	 * <p>0 = the bands are exact contour lines and the sky reads as a topographic map. More = looser, more like strokes laid
	 * in by hand.
	 */
	public static float paintedSkyWander() {
		return Live.f(KEY + ".paintedSkyWander", 0.5f, 0f, 1f);
	}

	/** The brush's radius in output pixels (2.0..5.0; it shrinks with distance in the shader, kept small for M-series occupancy). */
	public static float brushRadius() {
		return Live.f(KEY + ".brush", 3.0f, 2.0f, 5.0f);
	}

	/** The paper grain mixed into the painted image (0 = none). */
	public static float grain() {
		return Live.f(KEY + ".grain", 0.35f, 0f, 1f);
	}

	/**
	 * A 0..1 post-effect strength of the style (live, mcopt.shade.fantasy.<name>): the scene grade (the teal-magenta-gold
	 * three-way split), the shadow toe's lift, the bloom-vignette coupling, the pastel sky and the magic bloom's dispersion
	 * (ShadeLook packs the first four at FANTASY_POST and the last at FANTASY_MAGIC; see shadeSceneSplit in shade_look.metal,
	 * sky_lut.metal's shade_lut_fs and shadeFinalScene / shade_bloom_up in shade_post.metal). 0 disables each effect on the GPU
	 * with one compare.
	 */
	public static float pct(String name, float def, float min, float max) {
		return Live.f(KEY + "." + name, def, min, max);
	}

	/**
	 * A magic effect's strength (live, mcopt.shade.fantasy.<name>): the iridescent rim, the glowing mist, the fog's blue motes
	 * and the magic bloom's dispersion. ShadeLook packs the rim, the mist and the motes at FANTASY_MAGIC.x/y/z (the motes are
	 * then read by the fog's own march through FogParams.view.y, which is what scatters their light), the dispersion at .w
	 * (shade_bloom_up in shade_post.metal). 0 disables each effect with one compare.
	 */
	public static float magic(String name, float def) {
		return style() ? Live.f(KEY + "." + name, def, 0f, 1f) : 0f;
	}

}
