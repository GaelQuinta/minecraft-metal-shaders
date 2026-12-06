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
package mcopt.metal.shade.fog;

import java.util.LinkedHashMap;
import java.util.Map;
import mcopt.metal.shade.Live;
import mcopt.metal.shade.ShadeLook;
import mcopt.metal.shade.ShadeOption;

/**
 * The fog module's keys: their defaults, the ranges the module clamps them to and how the settings screen shows them, in ONE
 * place.
 *
 * <p>Every knob the module reads is here, and so is every knob the settings screen shows. The module reads a key through
 * {@link #live} and the screen builds its slider from the same entry, so there is only one number to be wrong about: a
 * slider whose default differed from the module's own would show one number and the shader would use another, and nothing
 * would say so.
 *
 * <p>The two agree by construction, not by convention:
 *
 * <ul>
 * <li>a slider's positions map onto the key's own unit ({@link Slider#valueAt}), and the module's clamp range always
 * CONTAINS what the slider can write - so the shader never silently clips a value the player chose, and a slider that stops
 * moving at one end cannot happen;</li>
 * <li>the slider's default position is the one whose value is the default ({@link Slider#defaultPos}), so the menu cannot show
 * a different number than the shader uses.</li>
 * </ul>
 *
 * <p>The regression check (FogModeCheck) re-derives both of those from the menu's own options and fails if they stop
 * holding, so a change to one side without the other cannot reach a player.
 */
public final class FogDefaults {
	/** The key prefix every one of the module's keys starts with. */
	public static final String PREFIX = "mcopt.shade.fog.";

	/** How the settings screen shows a knob. */
	public enum Show {
		/** The slider's position as a percentage (100% = the knob's own base). */
		PERCENT,
		/** The stored value, with the knob's unit. */
		VALUE,
		/** The absolute height ("y 64"): the key itself stores the offset from the sea level. */
		Y
	}

	/** A key's default and the range the module clamps it to. */
	public record Knob(String name, float def, float lo, float hi) {
	}

	/**
	 * A knob the settings screen shows: its positions and the mapping between a position and the stored value.
	 *
	 * @param name the key's short name (the full key is PREFIX + name)
	 * @param def the released default, in the stored value's units
	 * @param posMin the first position (the slider's low end)
	 * @param posMax the last position (the slider's high end)
	 * @param scale the stored value per position
	 * @param offset what the stored value gains over position * scale
	 * @param show how the screen shows it
	 * @param unit the unit shown after the value ("" for none)
	 */
	public record Slider(String name, float def, int posMin, int posMax, float scale, float offset, Show show, String unit) {
		/** The value the menu writes at a position. */
		public float valueAt(int pos) {
			return pos * this.scale + this.offset;
		}

		/** The position whose value is the default: the menu's own default, so it cannot drift from the shader's. */
		public int defaultPos() {
			return Math.round((this.def - this.offset) / this.scale);
		}

		/** The position for a stored value (the inverse of {@link #valueAt}). */
		public int posOf(float v) {
			return Math.round((v - this.offset) / this.scale);
		}
	}

	private static final Map<String, Knob> KNOBS = new LinkedHashMap<>();
	private static final Map<String, Slider> SLIDERS = new LinkedHashMap<>();

	/**
	 * A key the module reads: its default and the range it clamps to.
	 *
	 * @param lo the lowest value the key accepts
	 * @param hi the highest
	 */
	private static void knob(String name, float def, float lo, float hi) {
		KNOBS.put(PREFIX + name, new Knob(name, def, lo, hi));
	}

	/**
	 * A key the settings screen shows. The slider's positions give the values the player can reach, and the clamp range is
	 * given separately because the module's range is sometimes WIDER than the screen's (the screen stays readable; the
	 * module accepts a hand-set -D value beyond it). What must hold is that the screen's range fits inside the module's.
	 */
	private static void slider(Slider s, float lo, float hi) {
		SLIDERS.put(PREFIX + s.name(), s);
		KNOBS.put(PREFIX + s.name(), new Knob(s.name(), s.def(), lo, hi));
	}

	static {
		// ---- the Fog page's knobs -------------------------------------------------------------------------------
		// The percentages are of the knob's own base (100% = its base value: the whole range for a fraction, the base for a
		// per-block extinction), which is what the menu showed before this registry existed.
		slider(new Slider("sigma", 0.13f, 0, 300, 0.0013f, 0f, Show.PERCENT, "%"), 0f, 0.6f);
		slider(new Slider("coverage", 0.72f, 5, 95, 0.01f, 0f, Show.PERCENT, "%"), 0.05f, 0.95f);
		slider(new Slider("type", 0.15f, 0, 100, 0.01f, 0f, Show.PERCENT, "%"), 0f, 1f);
		// The band's floor: the screen shows the absolute height (y 64) and the key stores the offset from the sea level, so
		// the two differ by a constant. The mapping is the same for every position, so the default position (64) and the
		// stored default (1) cannot drift apart. The positions stop at y 191, the highest the module accepts (its range is
		// -64..128 over the sea level): before this the screen offered a height the module silently clipped.
		slider(new Slider("base", 1f, 0, 191, 1f, -ShadeLook.SEA, Show.Y, ""), -64f, 128f);
		slider(new Slider("lid", 22f, 4, 200, 1f, 0f, Show.VALUE, ShadeOption.BLOCKS), 4f, 200f);
		slider(new Slider("burnOff", 1f, 0, 100, 0.01f, 0f, Show.PERCENT, "%"), 0f, 1f);
		slider(new Slider("hazeResidual", 0f, 0, 100, 0.01f, 0f, Show.PERCENT, "%"), 0f, 1f);
		slider(new Slider("scale", 0.5f, 20, 100, 0.01f, 0f, Show.PERCENT, "%"), 0.125f, 1f);
		slider(new Slider("steps", 24f, 4, 96, 1f, 0f, Show.VALUE, ""), 4f, 96f);

		// ---- the module's own knobs ------------------------------------------------------------------------------
		// Live, but not on the settings screen: they shape the medium rather than the look, and the screen stays readable.
		knob("weatherScale", 8f, 1f, 32f);
		knob("billowScale", 1f, 0.25f, 8f);
		knob("erosion", 0.75f, 0f, 1f);
		knob("wisps", 0.55f, 0f, 1f);
		knob("edge", 1f, 0.25f, 3f);
		knob("detailScale", 1f, 0.25f, 8f);
		knob("blend", 0.85f, 0f, 0.98f);
		knob("daylight", 0.25f, 0f, 1f);
		knob("valleyRadius", 28f, 8f, 96f);
		knob("near", 2f, 0f, 32f);
		knob("dist", 0f, 0f, 512f);
	}

	private FogDefaults() {
	}

	/**
	 * The module's value for a key: the property when set (clamped to the key's range), the key's own default otherwise.
	 *
	 * @param key the key's short name ("sigma") or its full name ("mcopt.shade.fog.sigma")
	 */
	public static float live(String key) {
		Knob k = knob(key);
		return Live.f(PREFIX + k.name(), k.def(), k.lo(), k.hi());
	}

	/**
	 * The key's default, as the property's text (what the menu writes at its default position), or null for an unknown key.
	 */
	public static String of(String key) {
		Knob k = KNOBS.get(key);
		return k == null ? null : ShadeOption.fmt(k.def());
	}

	/** The key's default value. */
	public static float def(String key) {
		return knob(key).def();
	}

	/** The key's range: lo, hi (the module clamps to it). */
	public static float[] range(String key) {
		Knob k = knob(key);
		return new float[] {k.lo(), k.hi()};
	}

	/** The screen's slider for a key, or null if the key has none. */
	public static Slider slider(String key) {
		Slider s = SLIDERS.get(key);
		if (s == null && !key.startsWith(PREFIX)) s = SLIDERS.get(PREFIX + key);
		return s;
	}

	/** Every key the module reads, in the registry's order. */
	public static Iterable<String> keys() {
		return KNOBS.keySet();
	}

	private static Knob knob(String key) {
		Knob k = KNOBS.get(key);
		if (k == null && !key.startsWith(PREFIX)) k = KNOBS.get(PREFIX + key);
		if (k == null) throw new IllegalArgumentException("unknown fog key: " + key);
		return k;
	}
}
