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
 * The <b>Realistic</b> style (mcopt.shade.look=realistic, the fifth of ShadeSettings.LOOKS): the photographic end of the
 * engine, for play with a labPBR resource pack. Where Fantasy bends the lighting away from photometric PBR, this style takes
 * the art layer out of the way and turns on the effects that make a frame read as a photograph:
 * <ul>
 * <li><b>A camera's grade</b> (ShadeLook's per-style tables, fifth entry): Natural's restraint with less still - no added
 * saturation or vibrance, a neutral contrast, a weaker and less coloured bloom, a little less of the evening rose, and an
 * auto-exposure that follows the scene a little more (a camera meters; the eye's own constancy is what the other styles
 * imitate).</li>
 * <li><b>The labPBR material model in full</b> (terrain_own.metal): conductor F0 for the hard-coded metals, porosity and
 * subsurface scattering from the specular map's blue channel.</li>
 * <li><b>Reflections of the scene on glossy blocks</b> (shade_ssr.metal, mcopt.shade.pbr.ssr): on by default with this
 * style, from the quality preset up with any other.</li>
 * </ul>
 * Every effect keeps its own mcopt.shade.* key, so a bench variant can switch each one inside a run; this class only gives
 * their defaults while the style is selected. Like Fantasy, {@link #k} is 0 for every item while another style is selected,
 * so the other styles keep their exact numbers.
 */
public final class Realistic {
	public static final String KEY = "mcopt.shade.realistic";
	/** ShadeSettings.LOOKS index of "realistic". */
	public static final int LOOK = 4;

	private Realistic() {
	}

	/** Whether the Realistic style is the one selected (live). */
	public static boolean style() {
		return ShadeSettings.look() == LOOK;
	}

	/** An item's strength: 0 unless the Realistic style is selected, else mcopt.shade.realistic.item (live, 1 = the look's value). */
	public static float k(String item) {
		return style() ? Live.f(KEY + "." + item, 1f, 0f, 2f) : 0f;
	}

	/** A tuning value of the look (live): mcopt.shade.realistic.name, def when unset. */
	public static float v(String name, float def, float min, float max) {
		return Live.f(KEY + "." + name, def, min, max);
	}

	/**
	 * The soft block edges' strength (mcopt.shade.edges, live, 0..2; default 1 with this style, 0 with the others):
	 * shade_edges.metal, through ShadeLook.pbr3.y. Needs the dynamic lights' block occupancy (mcopt.shade.dynLights).
	 */
	public static float edges() {
		return Live.f("mcopt.shade.edges", style() ? 1f : 0f, 0f, 2f);
	}

	/**
	 * The soft edges' band width in blocks (mcopt.shade.edges.width, live; default 1/8). 1/16 read as worn stone and faded out
	 * past ~20 blocks (the band under ~2 pixels); 1/8 reads as rounded edges (run edges2, docs/dev/REALISTIC.md).
	 */
	public static float edgeWidth() {
		return Live.f("mcopt.shade.edges.width", 0.125f, 0.01f, 0.25f);
	}

	/**
	 * Whether an effect of the photographic set is on by default: always with this style, otherwise from the quality preset up
	 * (Balanced and Performance keep their frame budget). The effect's own key still wins either way.
	 */
	public static boolean byDefault() {
		return style() || Shade.TIER >= 2;
	}
}
