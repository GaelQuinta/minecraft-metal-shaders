// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
package mcopt.metal.shade;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;

/**
 * Every setting of the Path-traced lighting pages as a reset leaves it, by quality level: one line per level and property,
 * "level key=text", the text a reset writes (ShadeOption.toPropAt of its default), sorted. Two trees' outputs diff to show
 * whether a change to the page moved any default. It reads only what every tree of the page has (ShadeGiOptions.PAGE,
 * ADVANCED, PATH_TRACING, LEVEL and ShadeOption's default), so it compiles against an older build too. Run by
 * tools/shade/gimenu/run.sh values; with -Dmcopt.shade.ptgi.dev=true the developer rows are included.
 */
public final class GiMenuValues {
	private GiMenuValues() {
	}

	public static void main(String[] args) {
		List<ShadeOption> options = new ArrayList<>(List.of(ShadeGiOptions.PATH_TRACING, ShadeGiOptions.LEVEL));
		options.addAll(ShadeGiOptions.PAGE.options());
		options.addAll(ShadeGiOptions.ADVANCED.options());
		for (String level : new String[] {"performance", "balanced", "quality", "ultra", "off"}) {
			System.setProperty(ShadeGiQuality.LEVEL, level);
			Map<String, String> byKey = new TreeMap<>();
			for (ShadeOption o : options) {
				if (o.key.equals(ShadeGiQuality.LEVEL)) continue; // (the level itself, set above)
				String text = o.toPropAt(o.defaultPos());
				String seen = byKey.get(o.key);
				byKey.put(o.key, seen == null || seen.equals(text) ? text : seen + " | " + text);
			}
			for (Map.Entry<String, String> e : byKey.entrySet()) System.out.println(level + " " + e.getKey() + "=" + e.getValue());
		}
		System.clearProperty(ShadeGiQuality.LEVEL);
	}
}
