// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
package mcopt.metal.shade;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.PrintWriter;
import java.lang.reflect.Field;
import java.lang.reflect.Modifier;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Checks of the Path-traced lighting pages without the game, on the options tables (ShadeGiOptions) and the quality levels
 * (ShadeGiQuality, GiBudget) as the page drives them. Prints a PASS or FAIL line per check and exits 1 on any FAIL. Run twice
 * by tools/shade/gimenu/run.sh check, without and with -Dmcopt.shade.ptgi.dev=true, as the page differs.
 *
 * <ul>
 * <li>rows: every ShadeOption of ShadeGiOptions is on a page (or is a merged row's part), developer rows only with the
 * developer switch, the performance rows a player needs on the main page, and "Reset page" reaches every row.</li>
 * <li>texts: every row has a caption and a tooltip in Spanish and English, and the Chinese tables have its caption,
 * tooltip, choice names and the section headers.</li>
 * <li>labels: every "caption: value" the page can show, in every language, written to the file given as the first
 * argument; run.sh measures them with tools/shade/labelfit's font widths (fit.py).</li>
 * <li>reset: at each level every row changed, then Reset page as the footer does it: path tracing stays on, the preset stays,
 * nothing shows Custom, every row and every level knob reads the level's value.</li>
 * <li>choose: the preset row's click gives the next preset in full, also over settings changed by hand.</li>
 * <li>follow: a row set away from the level's value and back follows the next levels and shows no Custom.</li>
 * <li>keys: each key binding's property is a row on the page (or a test property with no row, listed here), and its name is
 * translated in assets/mcopt-metal/lang.</li>
 * </ul>
 */
public final class GiMenuCheck {
	private static int fails;

	private GiMenuCheck() {
	}

	private static void fail(String what) {
		fails++;
		System.out.println("FAIL " + what);
	}

	private static void check(boolean ok, String what) {
		if (ok) System.out.println("PASS " + what);
		else fail(what);
	}

	public static void main(String[] args) throws Exception {
		String dev = ShadeExperimental.PTGI_DEV ? " (developer switch on)" : " (developer switch off)";
		Map<String, JsonObject> zh = new LinkedHashMap<>();
		for (String lang : new String[] {"zh_cn", "zh_tw"}) zh.put(lang, json("/mcopt/shade/lang/" + lang + ".json"));

		List<Object> mainItems = ShadeGiOptions.main(), advancedItems = ShadeGiOptions.ADVANCED.items();
		List<ShadeOption> mainRows = rows(mainItems), advancedRows = rows(advancedItems);
		Set<ShadeOption> shown = new LinkedHashSet<>(mainRows);
		shown.addAll(advancedRows);

		rows(shown, mainRows, dev);
		texts(shown, mainItems, advancedItems, zh, dev);
		labels(Path.of(args[0]), mainItems, advancedItems, zh);
		reset(dev);
		choose(dev);
		follow(dev);
		keys(dev);
		System.out.println(fails == 0 ? "gimenu: all checks pass" + dev : "gimenu: " + fails + " FAIL" + dev);
		System.exit(fails == 0 ? 0 : 1);
	}

	/** The options a page lays out, in order (a merged row as its option), as ShadeGiPage.addTo does. */
	private static List<ShadeOption> rows(List<Object> items) {
		List<ShadeOption> out = new ArrayList<>();
		for (Object item : items) {
			if (item instanceof ShadeOption o && ShadeGiOptions.shown(o)) out.add(o);
			else if (item instanceof ShadeGiOptions.Merged m) out.add(m.option());
			else if (item == ShadeGiPage.Row.PRESET) out.add(ShadeGiOptions.LEVEL);
		}
		return out;
	}

	private static List<ShadeOption> declared() throws IllegalAccessException {
		List<ShadeOption> out = new ArrayList<>();
		for (Field f : ShadeGiOptions.class.getDeclaredFields()) {
			if (!Modifier.isStatic(f.getModifiers()) || f.getType() != ShadeOption.class) continue;
			f.setAccessible(true);
			out.add((ShadeOption) f.get(null));
		}
		return out;
	}

	// ---- rows ----------------------------------------------------------------------------------------------------------
	private static void rows(Set<ShadeOption> shown, List<ShadeOption> mainRows, String dev) throws IllegalAccessException {
		List<String> missing = new ArrayList<>(), devOnly = new ArrayList<>();
		Set<ShadeOption> developer = new LinkedHashSet<>();
		for (Object o : ShadeGiOptions.DEVELOPER) if (o instanceof ShadeOption opt) developer.add(opt);
		developer.add(ShadeGiOptions.BOUNCE_SCALE);
		developer.remove(ShadeGiOptions.SHOW_TIMINGS); // (on the player's page as well)
		for (ShadeOption o : declared()) {
			if (shown.contains(o) || ShadeGiOptions.PARTS.contains(o)) continue;
			if (!ShadeExperimental.PTGI_DEV && developer.contains(o)) devOnly.add(o.en);
			else missing.add(o.en + " (" + o.key + ")");
		}
		check(missing.isEmpty(), "rows: every option of ShadeGiOptions is on a page" + dev + (missing.isEmpty() ? "" : ": not reachable " + missing));
		if (!ShadeExperimental.PTGI_DEV) System.out.println("     behind the developer switch: " + String.join(", ", devOnly));
		List<String> leaked = new ArrayList<>();
		if (!ShadeExperimental.PTGI_DEV) for (ShadeOption o : developer) if (shown.contains(o) && System.getProperty(o.key) == null) leaked.add(o.en);
		check(leaked.isEmpty(), "rows: developer rows stay behind the developer switch unless their property is set" + dev
			+ (leaked.isEmpty() ? "" : ": shown " + leaked));
		// what a player tunes performance with, on the main page in plain words
		ShadeOption[] perf = {ShadeGiOptions.SCALE, ShadeGiOptions.CATCH_UP, ShadeGiOptions.BUDGET, ShadeGiOptions.BUDGET_FPS, ShadeGiOptions.LIGHT_CACHE,
			ShadeGiOptions.REAL_MODELS, ShadeGiOptions.WATER_MIRROR, ShadeGiOptions.GLASS_MIRROR, ShadeGiOptions.GLASS_SCALE};
		List<String> absent = new ArrayList<>();
		for (ShadeOption o : perf) if (!mainRows.contains(o)) absent.add(o.en);
		check(absent.isEmpty(), "rows: resolution, catch-up rays, hold frame rate and its target, light cache, block models and reflections on the main page"
			+ (absent.isEmpty() ? "" : ": missing " + absent));
		List<String> grid = new ArrayList<>();
		for (String step : new String[] {"100", "50", "42", "38", "33", "25"}) if (!List.of(ShadeGiOptions.SCALES).contains(step)) grid.add(step);
		check(grid.isEmpty(), "rows: Resolution offers the trace grid steps 100, 50, 42, 37.5, 33 and 25%" + (grid.isEmpty() ? "" : ": missing " + grid));
		List<String> unreset = new ArrayList<>();
		List<ShadeOption> page = ShadeGiOptions.PAGE.options();
		for (ShadeOption o : declared()) {
			if (o == ShadeGiOptions.PATH_TRACING || o == ShadeGiOptions.LEVEL) continue;
			if (!page.contains(o)) unreset.add(o.en + " (" + o.key + ")");
		}
		check(unreset.isEmpty(), "rows: Reset page reaches every row but the main switch and the preset"
			+ (unreset.isEmpty() ? "" : ": not reset " + unreset));
		check(!page.contains(ShadeGiOptions.PATH_TRACING) && !page.contains(ShadeGiOptions.LEVEL), "rows: Reset page leaves the main switch and the preset out");
	}

	// ---- texts ---------------------------------------------------------------------------------------------------------
	private static void texts(Set<ShadeOption> shown, List<Object> mainItems, List<Object> advancedItems, Map<String, JsonObject> zh, String dev) {
		List<String> bad = new ArrayList<>();
		for (ShadeOption o : shown) {
			if (blank(o.es) || blank(o.en)) bad.add(o.key + ": no caption");
			if (blank(o.tipEs) || blank(o.tipEn)) bad.add(o.key + ": no tooltip");
			if (o.kind == ShadeOption.Kind.CHOICE && (o.namesEs.length != o.namesEn.length)) bad.add(o.key + ": Spanish and English choices differ in number");
			for (Map.Entry<String, JsonObject> t : zh.entrySet()) {
				List<String> need = new ArrayList<>(List.of(o.en));
				if (o.tipEn != null) need.add(o.tipEn);
				if (o.kind == ShadeOption.Kind.CHOICE) need.addAll(List.of(o.namesEn));
				if (o.kind == ShadeOption.Kind.TOGGLE) need.addAll(List.of("On", "Off"));
				for (String s : need) if (!t.getValue().has(s)) bad.add(o.key + ": " + t.getKey() + " lacks \"" + s + "\"");
			}
		}
		List<String[]> headers = new ArrayList<>();
		for (List<Object> items : List.of(mainItems, advancedItems)) for (Object i : items) if (i instanceof String[] h) headers.add(h);
		for (String[] h : headers) {
			if (blank(h[0]) || blank(h[1])) bad.add("a header without its text");
			for (Map.Entry<String, JsonObject> t : zh.entrySet()) if (!t.getValue().has(h[1])) bad.add("header " + h[1] + ": " + t.getKey() + " lacks it");
		}
		for (String s : new String[] {"Back to preset", "Advanced tracing", ShadeGiOptions.ADVANCED.tipEn(), "Custom"})
			for (Map.Entry<String, JsonObject> t : zh.entrySet()) if (!t.getValue().has(s)) bad.add(t.getKey() + " lacks \"" + s + "\"");
		check(bad.isEmpty(), "texts: " + shown.size() + " rows and " + headers.size() + " headers have caption and tooltip in Spanish, English and both Chinese tables" + dev
			+ (bad.isEmpty() ? "" : ": " + bad));
	}

	private static boolean blank(String s) {
		return s == null || s.isBlank();
	}

	private static JsonObject json(String resource) throws IOException {
		try (InputStream in = GiMenuCheck.class.getResourceAsStream(resource)) {
			if (in == null) throw new IOException("no " + resource + " on the class path");
			return JsonParser.parseReader(new InputStreamReader(in, StandardCharsets.UTF_8)).getAsJsonObject();
		}
	}

	// ---- labels --------------------------------------------------------------------------------------------------------
	private static final int SMALL = 146, BIG = 306;

	/** Lines "lang TAB room TAB bold TAB name TAB label" for fit.py: every caption with every value it can show. */
	private static void labels(Path out, List<Object> mainItems, List<Object> advancedItems, Map<String, JsonObject> zh) throws IOException {
		List<String> lines = new ArrayList<>();
		List<String> langs = new ArrayList<>(List.of("en", "es"));
		langs.addAll(zh.keySet());
		for (List<Object> items : List.of(mainItems, advancedItems)) {
			for (Object item : items) {
				if (item instanceof String[] h) {
					for (String lang : langs) lines.add(String.join("\t", lang, Integer.toString(BIG), "1", "header", text(lang, h[0], h[1], zh)));
					continue;
				}
				ShadeOption o = item instanceof ShadeGiOptions.Merged m ? m.option() : item instanceof ShadeOption x && ShadeGiOptions.shown(x) ? x : null;
				if (o == null || o == ShadeGiOptions.LEVEL) continue;
				int room = o == ShadeGiOptions.PATH_TRACING ? BIG : SMALL;
				for (String lang : langs) {
					String cap = text(lang, o.es, o.en, zh) + (o.restart ? " *" : "") + colon(lang);
					for (int p = o.min; p <= o.max; p++) lines.add(String.join("\t", lang, Integer.toString(room), "0", o.key, cap + value(o, p, lang, zh)));
				}
			}
		}
		// the preset row (Custom, Same as shaders and None), Back to preset and the Advanced button
		ShadeOption l = ShadeGiOptions.LEVEL;
		for (String lang : langs) {
			String cap = text(lang, l.es, l.en, zh) + colon(lang);
			for (int p = 1; p <= 4; p++) {
				String name = text(lang, l.namesEs[p], l.namesEn[p], zh);
				lines.add(String.join("\t", lang, Integer.toString(BIG), "0", "preset row", cap + text(lang, "Personalizado", "Custom", zh) + " (" + name + ")"));
				lines.add(String.join("\t", lang, Integer.toString(BIG), "0", "preset row", cap + text(lang, l.namesEs[0], l.namesEn[0], zh) + " (" + name + ")"));
			}
			lines.add(String.join("\t", lang, Integer.toString(BIG), "0", "preset row", cap + text(lang, l.namesEs[5], l.namesEn[5], zh)));
			lines.add(String.join("\t", lang, Integer.toString(SMALL), "0", "back to preset", text(lang, "Volver al preset", "Back to preset", zh)));
			lines.add(String.join("\t", lang, Integer.toString(BIG), "0", "advanced button", text(lang, ShadeGiOptions.ADVANCED.es(), ShadeGiOptions.ADVANCED.en(), zh) + "..."));
			// the status row under the main switch (GiWarmUp.phase, counts at their widest) and the progress bar's line
			String status = text(lang, "Estado", "Status", zh) + colon(lang);
			for (String[] p : new String[][] {{"listo", "ready"}, {"detenido por un error", "stopped after an error"}, {"preparando el trazador", "preparing the tracer"},
					{"sin trazar aquí", "not traced here"}, {"preparando la escena", "preparing the scene"}, {"preparando sombreadores", "preparing shaders"}}) {
				lines.add(String.join("\t", lang, Integer.toString(BIG), "0", "status row", status + text(lang, p[0], p[1], zh)));
			}
			lines.add(String.join("\t", lang, Integer.toString(BIG), "0", "status row", status
				+ text(lang, "preparando sombreadores %d de %d", "preparing shaders %d of %d", zh).replace("%d", "9999")));
			lines.add(String.join("\t", lang, Integer.toString(BIG), "0", "status row", status
				+ text(lang, "%d sombreadores fallaron (ver el registro)", "%d shaders failed to build (see the log)", zh).replace("%d", "9999")));
			// the line over the bar at the bottom of the screen (GiWarmUp.progressBar): within the narrowest GUI (320 wide)
			lines.add(String.join("\t", lang, "316", "0", "progress bar line", text(lang, ShadeGiOptions.PATH_TRACING.es, ShadeGiOptions.PATH_TRACING.en, zh)
				+ ": " + text(lang, "preparando sombreadores %d de %d", "preparing shaders %d of %d", zh).replace("%d", "9999")));
		}
		try (PrintWriter w = new PrintWriter(Files.newBufferedWriter(out, StandardCharsets.UTF_8))) {
			for (String s : lines) w.println(s);
		}
	}

	private static String text(String lang, String es, String en, Map<String, JsonObject> zh) {
		if (lang.equals("es")) return es;
		if (lang.equals("en")) return en;
		JsonObject t = zh.get(lang);
		return t.has(en) ? t.get(en).getAsString() : en;
	}

	private static String colon(String lang) {
		return lang.startsWith("zh") ? "：" : ": ";
	}

	/** The value's text as the row shows it in lang (a slider's text is the game's, whose unit is English but for blocks). */
	private static String value(ShadeOption o, int p, String lang, Map<String, JsonObject> zh) {
		return switch (o.kind) {
			case CHOICE -> text(lang, o.namesEs[p], o.namesEn[p], zh);
			case TOGGLE -> text(lang, p == 1 ? "Sí" : "No", p == 1 ? "On" : "Off", zh);
			case SLIDER -> {
				String v = o.valueText(p);
				yield lang.equals("es") ? v.replace(" blocks", " bloques") : lang.startsWith("zh") ? v.replace(" blocks", text(lang, " bloques", " blocks", zh)) : v;
			}
		};
	}

	// ---- reset ---------------------------------------------------------------------------------------------------------
	/** The levels as the preset row cycles them: Same as shaders, Performance .. Ultra, None. */
	private static final int LEVELS = 6;

	private static void frame() {
		ShadeGiQuality.frame(50);
	}

	private static void resetPage() {
		for (ShadeOption o : ShadeGiOptions.PAGE.options()) o.reset();
		frame();
	}

	private static String levelName() {
		return ShadeGiOptions.LEVEL.namesEn[ShadeGiOptions.LEVEL.pos()];
	}

	/** Every page row and level knob reads what the level gives; the names of those that do not. */
	private static List<String> offLevel() {
		List<String> off = new ArrayList<>();
		for (ShadeOption o : ShadeGiOptions.PAGE.options())
			if (o != ShadeGiOptions.TRACED_EDGE && o.pos() != o.defaultPos()) off.add(o.en + " (" + o.key + ")"); // (its row is EDGE_ROW, below)
		for (ShadeGiOptions.Merged m : List.of(ShadeGiOptions.EDGE_ROW, ShadeGiOptions.CATCH_UP_ROW))
			if (m.get().getAsInt() != m.option().defaultPos()) off.add(m.option().en + " as shown");
		int level = ShadeGiQuality.level();
		for (int k = 0; k < GiBudget.KNOBS.length; k++) {
			String want = GiBudget.levelValue(level, k), now = System.getProperty(GiBudget.KNOBS[k]);
			if (want != null && !want.equals(now)) off.add(GiBudget.KNOBS[k] + "=" + now + " (level: " + want + ")");
		}
		return off;
	}

	/** (Hold frame rate stays off throughout: on, the budget would measure frames, which needs the game.) */
	private static void reset(String dev) {
		ShadeGiOptions.PATH_TRACING.set(1);
		for (int l = 0; l < LEVELS; l++) {
			ShadeGiOptions.LEVEL.set(l);
			frame();
			for (ShadeOption o : ShadeGiOptions.PAGE.options()) if (o != ShadeGiOptions.BUDGET) o.set(o.defaultPos() == o.min ? o.max : o.min);
			frame();
			boolean custom = ShadeGiQuality.custom();
			resetPage();
			List<String> off = offLevel();
			boolean kept = ShadeGiOptions.PATH_TRACING.pos() == 1 && ShadeGiOptions.LEVEL.pos() == l;
			check((custom || ShadeGiQuality.level() == GiBudget.OFF) && kept && !ShadeGiQuality.custom() && off.isEmpty(),
				"reset: at " + levelName() + " every row changed then Reset page: path tracing on, preset kept, no Custom, every row at the level's value"
					+ dev + (custom || ShadeGiQuality.level() == GiBudget.OFF ? "" : "; changing every row did not show Custom") + (kept ? "" : "; main switch or preset moved")
					+ (ShadeGiQuality.custom() ? "; Custom after the reset" : "") + (off.isEmpty() ? "" : "; " + off));
			// and the reset rows follow the next level; at None every row is the player's (the preset row's tooltip), so there
			// they stay as set when a level is picked, and Reset page at that level gives them back to it
			ShadeGiOptions.LEVEL.set((l + 1) % LEVELS);
			frame();
			if (l == LEVELS - 1) resetPage();
			off = offLevel();
			check(off.isEmpty() && !ShadeGiQuality.custom(), "reset: after Reset page the rows follow the next level, " + levelName()
				+ (l == LEVELS - 1 ? " (from None: after a second Reset page there)" : "") + dev + (off.isEmpty() ? "" : ": " + off)
				+ (ShadeGiQuality.custom() ? "; Custom: " + handSet() : ""));
			resetPage();
		}
	}

	/**
	 * Choosing a preset gives that preset (ShadeGiPage.nextPreset, the preset row's click): at each level every row is changed
	 * by hand, the row is clicked, and the next preset shows no Custom with every level knob at its value. None sets nothing:
	 * there the settings stay as they were, and nothing is Custom.
	 */
	private static void choose(String dev) {
		ShadeGiOptions.PATH_TRACING.set(1);
		List<String> bad = new ArrayList<>();
		for (int l = 0; l < LEVELS; l++) {
			ShadeGiOptions.LEVEL.set(l);
			frame();
			resetPage();
			for (ShadeOption o : ShadeGiOptions.PAGE.options()) if (o != ShadeGiOptions.BUDGET) o.set(o.defaultPos() == o.min ? o.max : o.min);
			frame();
			boolean custom = ShadeGiQuality.custom();
			ShadeGiPage.nextPreset();
			frame();
			int level = ShadeGiQuality.level();
			if (ShadeGiOptions.LEVEL.pos() != (l + 1) % LEVELS) bad.add("the click after " + l + " chose " + levelName());
			if (!custom && l != LEVELS - 1) bad.add("changing every row at " + l + " did not show Custom");
			if (ShadeGiQuality.custom()) bad.add(levelName() + " shows Custom: " + handSet());
			for (int k = 0; k < GiBudget.KNOBS.length; k++) {
				String want = GiBudget.levelValue(level, k), now = System.getProperty(GiBudget.KNOBS[k]);
				if (want != null && !want.equals(now)) bad.add(levelName() + ": " + GiBudget.KNOBS[k] + "=" + now + " (level: " + want + ")");
			}
			if (ShadeGiOptions.PATH_TRACING.pos() != 1) bad.add("the main switch moved at " + levelName());
		}
		resetPage();
		check(bad.isEmpty(), "choose: with every row changed by hand, the preset row's click gives the next preset: no Custom, every setting it sets at its value"
			+ dev + (bad.isEmpty() ? "" : ": " + bad));
	}

	/** The knobs set by hand now, "key=value". */
	private static List<String> handSet() {
		List<String> out = new ArrayList<>();
		for (int k = 0; k < GiBudget.KNOBS.length; k++) if (ShadeGiQuality.handSet(k) != null) out.add(GiBudget.KNOBS[k] + "=" + ShadeGiQuality.handSet(k));
		return out;
	}

	// ---- follow --------------------------------------------------------------------------------------------------------
	private static int knob(ShadeOption o) {
		for (int k = 0; k < GiBudget.KNOBS.length; k++) if (GiBudget.KNOBS[k].equals(o.key)) return k;
		return -1;
	}

	private static void follow(String dev) {
		ShadeGiOptions.PATH_TRACING.set(1);
		List<String> stuck = new ArrayList<>();
		int rows = 0;
		for (ShadeOption o : ShadeGiOptions.PAGE.options()) {
			if (knob(o) < 0) continue;
			for (int start = 1; start <= 4; start++) {
				ShadeGiOptions.LEVEL.set(start);
				frame();
				int given = o.defaultPos();
				o.set(given == o.min ? o.max : o.min); // away from the level's value, as a player would
				frame();
				o.set(given); // and back to it
				frame();
				for (int l = 1; l <= 4; l++) {
					ShadeGiOptions.LEVEL.set(l);
					frame();
					if (o.pos() != o.defaultPos() || ShadeGiQuality.custom())
						stuck.add(o.en + " set back at " + ShadeGiOptions.LEVEL.namesEn[start] + " reads " + o.valueText(o.pos()) + " at " + levelName()
							+ (ShadeGiQuality.custom() ? " (Custom: " + handSet() + ")" : ""));
				}
				resetPage();
			}
			rows++;
		}
		// the merged edge row: Seamless at Ultra set to a fade and back follows the others
		ShadeGiOptions.LEVEL.set(4);
		frame();
		ShadeGiOptions.EDGE_ROW.set().accept(2);
		frame();
		ShadeGiOptions.EDGE_ROW.set().accept(ShadeGiOptions.EDGES.length - 1);
		frame();
		ShadeGiOptions.LEVEL.set(3);
		frame();
		if (ShadeGiOptions.EDGE_ROW.get().getAsInt() != ShadeGiOptions.TRACED_EDGE.defaultPos() || ShadeGiQuality.custom())
			stuck.add("Traced edge set back to Seamless at Ultra reads " + ShadeGiOptions.TRACED_EDGE.namesEn[ShadeGiOptions.EDGE_ROW.get().getAsInt()] + " at Quality");
		resetPage();
		check(stuck.isEmpty(), "follow: " + rows + " preset rows and Traced edge, set away and back at each level, follow every other level with no Custom" + dev
			+ (stuck.isEmpty() ? "" : ": " + stuck));
	}

	// ---- keys ----------------------------------------------------------------------------------------------------------
	/** Each binding's name and the property it switches ("" for an action with no setting); keep in step with the key classes. */
	private static final Map<String, String> KEYS = new LinkedHashMap<>();
	/** Properties a "(test)" binding switches that have no row on purpose: trials of the remembered light and the reference aid. */
	private static final Set<String> NO_ROW = Set.of(GiTestKey.LIGHT_MEMORY, GiTestKey.FILTER, GiTestKey.BOUNCE_REUSE, GiTestKey.REFERENCE);

	static {
		KEYS.put("Toggle path-traced lighting", ShadePathGi.KEY);
		KEYS.put("Toggle light cache (A/B)", ShadePixelGi.LIGHT_CACHE);
		KEYS.put("Toggle shared bounces (A/B)", GiTestKey.BOUNCE_SAMPLE_REUSE);
		KEYS.put("Toggle calm new light (A/B)", ShadePixelGi.YOUNG_CLAMP);
		KEYS.put("Toggle visibility-aware lights (test)", GiTestKey.LIGHT_MEMORY);
		KEYS.put("Toggle faster light changes (test)", GiTestKey.FILTER);
		KEYS.put("Toggle remembered bounces (test)", GiTestKey.BOUNCE_REUSE);
		KEYS.put("Toggle traced reflections (test)", GiTestKey.REFLECTIONS);
		KEYS.put("Toggle reference image (test)", GiTestKey.REFERENCE);
		KEYS.put("Toggle traced light shafts (test)", GiTestKey.SHAFTS);
		KEYS.put("Capture GI scene (test)", "");
	}

	private static void keys(String dev) throws IOException {
		List<String> names = new ArrayList<>();
		names.add(new PathGiKey().getName());
		for (var k : GiAbKey.all()) names.add(k.getName());
		for (var k : GiTestKey.all()) names.add(k.getName());
		names.add(new GiCapture.Key().getName());
		Set<String> rowKeys = new LinkedHashSet<>();
		for (ShadeOption o : ShadeGiOptions.PAGE.options()) rowKeys.add(o.key);
		rowKeys.add(ShadeGiOptions.PATH_TRACING.key);
		List<String> bad = new ArrayList<>();
		for (String n : names) {
			String property = KEYS.get(n);
			if (property == null) bad.add("\"" + n + "\" is not in gimenu's table of bindings");
			else if (!property.isEmpty() && !rowKeys.contains(property) && !NO_ROW.contains(property)) bad.add("\"" + n + "\" switches " + property + ", which has no row");
		}
		for (String n : KEYS.keySet()) if (!names.contains(n)) bad.add("\"" + n + "\" is in gimenu's table but no binding has that name");
		Map<String, JsonObject> lang = new LinkedHashMap<>();
		for (String l : new String[] {"es_es", "zh_cn", "zh_tw"}) lang.put(l, json("/assets/mcopt-metal/lang/" + l + ".json"));
		for (String n : names) for (Map.Entry<String, JsonObject> t : lang.entrySet()) if (!t.getValue().has(n)) bad.add("\"" + n + "\" untranslated in " + t.getKey());
		check(bad.isEmpty(), "keys: " + names.size() + " bindings switch a row's property or a listed test property, and are translated" + dev
			+ (bad.isEmpty() ? "" : ": " + bad));
	}
}
