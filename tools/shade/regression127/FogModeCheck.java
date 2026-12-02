// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
package mcopt.metal.shade;

import mcopt.metal.shade.fog.FogDefaults;

/**
 * (cloudlike fog) The fog's mode and its menu.
 *
 * <p>Three things must hold, or the player is being lied to:
 *
 * <ol>
 * <li>the three modes parse to the codes the module uses, an unreadable value falls back to volumetric, and the mode is
 * readable live;</li>
 * <li>every slider on the Fog page writes the value the module reads for that key - at its DEFAULT position, and at EVERY
 * position, round-tripped through the property. A slider whose default differed from the module's own would show one number
 * and the shader would use another;</li>
 * <li>every knob the module reads is either on the menu or explicitly not on it, and the slider's extremes are inside the
 * module's clamp range: a slider that stops moving at one end, or one that writes a value the module then silently clips, is
 * the same lie in a different place.</li>
 * </ol>
 *
 * <p>The module's own defaults live in FogDefaults now, so the menu and the module cannot drift apart by construction. This
 * check re-derives both from the menu's own options anyway: it is the thing that fails when someone changes one side and
 * forgets the other.
 */
public class FogModeCheck {
	public static void main(String[] args) {
		modes();
		int sliders = sliders();
		ranges();
		System.out.println("OK fog modes: volumetric/classic/off parse to their codes, a bad value falls back to volumetric, "
			+ "and " + sliders + " menu sliders agree with the module's defaults at every position");
	}

	/** 1. The modes parse to the codes the module uses, and the mode is live. */
	private static void modes() {
		if (ShadeSettings.FOG_MODES.length != 3) throw new AssertionError("the fog has 3 modes");
		System.setProperty(ShadeSettings.FOG, "volumetric");
		ShadeSettings.sync();
		if (ShadeSettings.fog() != ShadeSettings.FOG_VOLUMETRIC) throw new AssertionError("volumetric");
		System.setProperty(ShadeSettings.FOG, "classic");
		ShadeSettings.sync();
		if (ShadeSettings.fog() != ShadeSettings.FOG_CLASSIC) throw new AssertionError("classic");
		System.setProperty(ShadeSettings.FOG, "off");
		ShadeSettings.sync();
		if (ShadeSettings.fog() != ShadeSettings.FOG_OFF) throw new AssertionError("off");
		// an unreadable value falls back to volumetric, not to something random
		System.setProperty(ShadeSettings.FOG, "banana");
		ShadeSettings.sync();
		if (ShadeSettings.fog() != ShadeSettings.FOG_VOLUMETRIC) throw new AssertionError("a bad mode must fall back to volumetric");
		System.clearProperty(ShadeSettings.FOG);
		ShadeSettings.sync();
		if (ShadeSettings.fog() != ShadeSettings.FOG_VOLUMETRIC) throw new AssertionError("the default mode is volumetric");
		// the mode's names are the ones the menu writes
		for (int i = 0; i < ShadeSettings.FOG_MODES.length; i++) {
			if (!ShadeSettings.FOG_MODES[i].equals(ShadeSettings.FOG_MODES[i].toLowerCase(java.util.Locale.ROOT))) {
				throw new AssertionError("the mode names must be lower-case: " + ShadeSettings.FOG_MODES[i]);
			}
		}
	}

	/** 2. Every slider on the Fog page agrees with the module, at its default and at every position. */
	private static int sliders() {
		ShadeOption mode = null;
		for (ShadeOption o : ShadeOptions.all()) if (o.key.equals(ShadeSettings.FOG)) mode = o;
		if (mode == null) throw new AssertionError("the Fog page has no mode choice");
		if (mode.kind != ShadeOption.Kind.CHOICE) throw new AssertionError("the mode is a choice");
		if (mode.max != ShadeSettings.FOG_MODES.length - 1) throw new AssertionError("the choice's range does not match the modes");
		if (mode.defaultPos() != ShadeSettings.FOG_VOLUMETRIC) throw new AssertionError("the mode's default position");

		int checked = 0;
		for (ShadeOption o : ShadeOptions.all()) {
			if (!o.key.startsWith(FogDefaults.PREFIX)) continue;
			if (o.key.equals(ShadeSettings.FOG)) continue;
			FogDefaults.Slider s = FogDefaults.slider(o.key);
			if (s == null) throw new AssertionError(o.key + " is on the menu but the module does not know it");
			// the option's own default (what the menu shows) vs. the module's default (what the shader uses)
			String shown = o.toPropForCheck();
			String used = FogDefaults.of(o.key);
			if (used == null) throw new AssertionError(o.key + ": the module does not read it");
			if (!shown.equals(used)) {
				throw new AssertionError(o.key + ": the menu shows " + shown + " but the module reads " + used);
			}
			// the option's range is the registry's: a slider that offers a value the module does not is a lie
			if (o.min != s.posMin() || o.max != s.posMax()) {
				throw new AssertionError(o.key + ": the menu's range is " + o.min + ".." + o.max + " but the registry's is "
					+ s.posMin() + ".." + s.posMax());
			}
			// every position: what the menu writes must be what the module reads back, and the round trip must be the position
			for (int p = o.min; p <= o.max; p++) {
				String text = o.toPropAt(p);
				System.setProperty(o.key, text);
				float read = FogDefaults.live(o.key);
				float want = s.valueAt(p);
				if (Math.abs(read - want) > 1e-4f) {
					throw new AssertionError(o.key + " at position " + p + ": the menu writes " + text + " but the module reads " + read);
				}
				int back = o.pos();
				if (back != p) {
					throw new AssertionError(o.key + " at position " + p + ": the menu writes " + text + " but reads it back as " + back);
				}
			}
			System.clearProperty(o.key);
			checked++;
		}
		if (checked < 9) throw new AssertionError("only " + checked + " fog sliders were compared; expected the page's knobs");
		return checked;
	}

	/** 3. The registry's knobs are all known, and each slider's extremes are inside the module's clamp range. */
	private static void ranges() {
		for (String key : FogDefaults.keys()) {
			FogDefaults.Slider s = FogDefaults.slider(key);
			float[] r = FogDefaults.range(key);
			if (s == null) continue; // a module knob that is not on the screen
			float lo = s.valueAt(s.posMin()), hi = s.valueAt(s.posMax());
			if (lo < r[0] - 1e-4f || hi > r[1] + 1e-4f) {
				throw new AssertionError(key + ": the slider's range " + lo + ".." + hi + " is outside the module's " + r[0] + ".." + r[1]);
			}
			// the default is inside the slider's own range
			if (s.defaultPos() < s.posMin() || s.defaultPos() > s.posMax()) {
				throw new AssertionError(key + ": the default position " + s.defaultPos() + " is outside the slider's range");
			}
		}
	}
}
