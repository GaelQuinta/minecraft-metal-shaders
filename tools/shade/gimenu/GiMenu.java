// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
package mcopt.metal.shade;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * The Path-traced lighting page and its Advanced sub-page as text, from the options tables (ShadeGiOptions) without the game:
 * the sections in order, each row with its label in English and Spanish, the value in effect now, its default, when it is
 * shown and the properties it stores. Rows go two to a line where ShadeGiPage puts them two to a row (a header ends a line,
 * an odd row takes the left half; the main switch, the preset row and the Advanced button take a whole line), so the output
 * reads like the screen. Properties given with -D (or a properties file, see run.sh) are what the page shows as now.
 * Run by tools/shade/gimenu/run.sh.
 */
public final class GiMenu {
	private GiMenu() {
	}

	private record Row(String section, String en, String es, String now, String def, String shown, String keys, boolean wide) {
	}

	public static void main(String[] args) throws java.io.IOException {
		String config = System.getProperty("gimenu.config"); // (a config/mcopt.properties: its settings, as the game loads them at start)
		if (config != null) {
			java.util.Properties p = new java.util.Properties();
			try (var in = java.nio.file.Files.newBufferedReader(java.nio.file.Path.of(config))) {
				p.load(in);
			}
			p.forEach((k, v) -> System.setProperty((String) k, (String) v));
		}
		List<Row> rows = new ArrayList<>();
		add(rows, "Path-traced lighting", "Iluminación trazada", List.of(ShadeGiOptions.TOP), "always");
		for (Object[] section : new Object[][] {ShadeGiOptions.REFLECTION, ShadeGiOptions.LIGHTS, ShadeGiOptions.SHADOWS, ShadeGiOptions.SKY,
			ShadeGiOptions.WATER, ShadeGiOptions.QUALITY, ShadeGiOptions.MAIN_END})
			add(rows, null, null, List.of(section), "always");
		String main = "main page";
		print(main, rows);
		rows.clear();
		add(rows, null, null, List.of(ShadeGiOptions.ADVANCED_PLAYER), "always");
		// the page as it is laid out now: the developer section with the developer switch, else the rows of it whose property
		// is set, then the timings
		List<Object> rest = ShadeGiOptions.ADVANCED.items().subList(ShadeGiOptions.ADVANCED_PLAYER.length, ShadeGiOptions.ADVANCED.items().size());
		add(rows, null, null, rest, ShadeExperimental.PTGI_DEV ? "with -Dmcopt.shade.ptgi.dev=true" : "without the developer switch (a developer row: while its property is set)");
		print("Advanced tracing... (sub-page)", rows);
		System.out.println();
		System.out.println("Merged rows' parts (reset with the page, never shown): " + parts());
		System.out.println("Level now: " + GiBudget.LEVEL_NAMES[ShadeGiQuality.level()] + "; developer flag: " + ShadeExperimental.PTGI_DEV);
	}

	private static String section = "";

	private static void add(List<Row> rows, String headEn, String headEs, List<Object> items, String shown) {
		if (headEn != null) section = headEn + " / " + headEs;
		for (Object item : items) {
			if (item instanceof String[] h) {
				section = h[1] + " / " + h[0];
			} else if (item instanceof ShadeGiOptions.Merged m) {
				rows.add(row(m.option(), m.get().getAsInt(), shown + "; merged row", keys(m), false));
			} else if (item instanceof ShadeOption o) {
				if (!ShadeGiOptions.shown(o)) continue; // (as ShadeGiPage: the bounce light's resolution needs the developer switch or its property)
				String when = o == ShadeGiOptions.PATH_TRACING ? shown + "; greyed with the reason when it cannot run"
					: o == ShadeGiOptions.BOUNCE_SCALE ? "developer switch, or its property set" : shown;
				rows.add(row(o, o.pos(), when, o.key, o == ShadeGiOptions.PATH_TRACING));
			} else if (item == ShadeGiPage.Row.PRESET) {
				ShadeOption l = ShadeGiOptions.LEVEL;
				int level = ShadeGiQuality.level();
				String name = level == GiBudget.OFF ? l.namesEn[5] : l.namesEn[level];
				String now = level == GiBudget.OFF ? name : ShadeGiQuality.custom() ? "Custom (" + name + ")" : l.pos() == 0 ? l.namesEn[0] + " (" + name + ")" : name;
				rows.add(new Row(section, l.en, l.es, now, l.namesEn[l.defaultPos()], shown, l.key, true));
			} else if (item == ShadeGiPage.Row.BACK_TO_PRESET) {
				rows.add(new Row(section, "Back to preset", "Volver al preset", ShadeGiQuality.custom() ? "(active)" : "(greyed)", "-",
					shown + "; greyed unless Custom", "(button)", false));
			} else if (item == ShadeGiPage.Row.ADVANCED) {
				rows.add(new Row(section, "Advanced tracing...", "Trazado avanzado...", "", "-", shown, "(button)", true));
			}
		}
	}

	private static String keys(ShadeGiOptions.Merged m) {
		StringBuilder s = new StringBuilder(m.option().key);
		for (ShadeOption p : ShadeGiOptions.PARTS) if (p.en.equals(m.option().en)) s.append(" + ").append(p.key);
		return s.toString();
	}

	private static String parts() {
		List<String> out = new ArrayList<>();
		for (ShadeOption p : ShadeGiOptions.PARTS) out.add(p.key + " (" + p.en + ") default " + p.toPropAt(p.defaultPos()));
		return String.join("; ", out);
	}

	private static Row row(ShadeOption o, int now, String shown, String keys, boolean wide) {
		return new Row(section, o.en, o.es, value(o, now, false) + " / " + value(o, now, true), value(o, o.defaultPos(), false), shown, keys, wide);
	}

	/** The value as the row shows it (ShadeOption.valueText without the game's language). */
	private static String value(ShadeOption o, int p, boolean es) {
		return switch (o.kind) {
			case SLIDER -> o.valueText(p);
			case CHOICE -> es ? o.namesEs[p] : o.namesEn[p];
			case TOGGLE -> p == 1 ? (es ? "Sí" : "On") : (es ? "No" : "Off");
		};
	}

	private static void print(String page, List<Row> rows) {
		System.out.println("=== " + page);
		String at = null;
		List<String> line = new ArrayList<>();
		for (Row r : rows) {
			if (!r.section().equals(at)) {
				flush(line);
				at = r.section();
				System.out.println();
				System.out.println(at.toUpperCase(Locale.ROOT));
			}
			String cell = "[ " + r.en() + (r.now().isEmpty() ? "" : ": " + r.now().split(" / ")[0]) + " ]";
			if (r.wide()) {
				flush(line);
				System.out.println(cell);
			} else {
				line.add(cell);
				if (line.size() == 2) flush(line);
			}
		}
		flush(line);
		System.out.println();
		System.out.println(String.format(Locale.ROOT, "%-24s | %-26s | %-28s | %-24s | %-14s | %-52s | %s", "section", "English", "Spanish", "now (en / es)", "default",
			"shown", "stored as"));
		for (Row r : rows)
			System.out.println(String.format(Locale.ROOT, "%-24s | %-26s | %-28s | %-24s | %-14s | %-52s | %s", r.section().split(" / ")[0], r.en(), r.es(), r.now(),
				r.def(), r.shown(), r.keys()));
		System.out.println();
	}

	private static void flush(List<String> line) {
		if (line.isEmpty()) return;
		System.out.println(line.size() == 1 ? line.get(0) : String.format(Locale.ROOT, "%-44s %s", line.get(0), line.get(1)));
		line.clear();
	}
}
