// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import static mcopt.metal.shade.ShadeOption.choice;
import static mcopt.metal.shade.ShadeOption.num;
import static mcopt.metal.shade.ShadeOption.pct;
import static mcopt.metal.shade.ShadeOption.pctInt;

import java.util.ArrayList;
import java.util.List;
import java.util.function.IntConsumer;
import java.util.function.IntSupplier;

/**
 * Path-traced global illumination's settings: a page of its own, reached from the settings screen's "Experimental" section
 * and only once {@link ShadeExperimental#PTGI} is on (ShadeExperimentalToggle), with a sub-page for what a player does not
 * need (ADVANCED). Not in ShadeOptions.PAGES: with the experimental switch off this class is never loaded. ShadeGiPage lays
 * both out with the settings screen's own rows and headers.
 *
 * <p>Texts follow the mod's pages: a short name, and a description that says what you see, then the cost. Property keys keep
 * the names they had as test switches (mcopt.shade.ptgi.test.*), so saved settings, tests and docs keep working; only what
 * the player reads changed. A setting a quality level sets (GiBudget.KNOBS) defaults to the level's value, so the page shows
 * what the preset chose and a setting left there follows the preset (ShadeGiQuality).
 */
final class ShadeGiOptions {
	static {
		ShadeGiQuality.loaded(); // (before any row can set a knob: the levels tell the values the game started with from those set since)
	}

	/**
	 * On / off as a choice, for a switch whose default is the preset's (ShadeOption.toggle has a fixed default). Named toggle,
	 * and the pages below built through page, so that tools/lang/check.py reads their texts.
	 */
	private static ShadeOption toggle(String key, String es, String en, String tipEs, String tipEn, int knob, boolean def) {
		return choice(key, es, en, tipEs, tipEn, new String[] {"false", "true"}, new String[] {"No", "Sí"}, new String[] {"Off", "On"},
			preset(knob, new String[] {"false", "true"}, def ? 1 : 0));
	}

	private static ShadeOptions.Page page(String es, String en, String tipEs, String tipEn, List<Object> items) {
		return new ShadeOptions.Page(es, en, tipEs, tipEn, items);
	}

	/** The position of the level's value for a knob among values, else fallback (no level, or a value not shown). */
	private static IntSupplier preset(int knob, String[] values, int fallback) {
		return () -> {
			String v = knob < 0 ? null : ShadeGiQuality.levelValue(knob);
			if (v != null) for (int i = 0; i < values.length; i++) if (values[i].equals(v)) return i;
			return fallback;
		};
	}

	private static String[] h(String es, String en) {
		return new String[] {es, en};
	}

	static final ShadeOption PATH_TRACING = ShadeOption.toggle(ShadePathGi.KEY, "Iluminación trazada", "Path-traced lighting",
		"Experimental. Luz rebotada, sombras y reflejos trazados en los bloques cercanos del mundo principal, del Nether y del End. Requiere iluminación mejorada y un Mac M3 o posterior; no funciona con el terreno lejano del mod.",
		"Experimental. Bounced light, shadows and reflections traced on nearby blocks in the Overworld, Nether and End. Requires Improved lighting and an M3 or later Mac; does not work with the mod's far terrain.", false);

	// ---- preset and frame budget (ShadeGiQuality, GiBudget): the row on top of the page is ShadeGiPage's, these hold the values
	/** The traced level: As preset follows the shader preset (ShadeOptions.PRESET, by its names); None leaves every setting to you. */
	static final ShadeOption LEVEL = choice(ShadeGiQuality.LEVEL, "Preset", "Preset",
		"Elige juntos la resolución de rayos, los rebotes, el tamaño de la escena y los efectos. Igual que los shaders sigue el preset de los shaders. Elegir un preset aplica todos sus valores; si después cambias alguno, aquí dice Personalizado.",
		"Sets ray resolution, bounces, scene size and effects together. Same as shaders follows the shader preset. Choosing a preset applies all of its values; change one afterwards and this reads Custom.",
		new String[] {"auto", "performance", "balanced", "quality", "ultra", "off"},
		new String[] {"Igual que los shaders", "Rendimiento", "Balanceado", "Calidad", "Ultra", "Ninguno"},
		new String[] {"Same as shaders", "Performance", "Balanced", "Quality", "Ultra", "None"}, () -> 0);
	static final ShadeOption BUDGET = ShadeOption.toggle(ShadeGiQuality.BUDGET, "Mantener FPS", "Hold frame rate",
		"Si los FPS bajan de Mantener en, baja primero la resolución de rayos y luego quita el efecto más caro; los devuelve cuando sobra tiempo.",
		"When the frame rate falls under Hold at, lowers the ray resolution first, then turns off the costliest effect; puts them back when there is time to spare.",
		false);
	/** Its own target (GiBudget.TARGETS; not the shaders' Target FPS, 120 at two presets): read live, as the budget reads it. */
	static final ShadeOption BUDGET_FPS = choice(ShadeGiQuality.BUDGET_FPS, "Mantener en", "Hold at",
		"Los FPS que trata de mantener Mantener FPS. Más bajo = luz más nítida más a menudo.",
		"The FPS Hold frame rate tries to hold. Lower = sharper light more of the time.",
		new String[] {"30", "45", "60"}, new String[] {"30 FPS", "45 FPS", "60 FPS"}, new String[] {"30 FPS", "45 FPS", "60 FPS"}, () -> 2);

	// ---- Quality
	// (38 is 3/8 and 42 is 5/12 of each axis: ShadePixelGi.TraceScale)
	static final String[] SCALES = new String[] {"auto", "25", "33", "38", "40", "42", "50", "100"};
	static final ShadeOption SCALE = choice("mcopt.shade.ptgi.scale", "Resolución de rayos", "Ray resolution",
		"La rejilla de trazado: la parte de la pantalla que se traza en cada eje. Más alta = luz más nítida y más lenta. Auto busca unos 500 000 píxeles trazados.",
		"The trace grid: the share of the screen traced on each axis. Higher = sharper light and slower. Auto aims at about 500,000 traced pixels.",
		SCALES, new String[] {"Auto", "25%", "33%", "37,5%", "40%", "42%", "50%", "100%"},
		new String[] {"Auto", "25%", "33%", "37.5%", "40%", "42%", "50%", "100%"},
		preset(GiBudget.SCALE, SCALES, 0));
	// Bounced light on a coarser lattice than direct light (mcopt.shade.ptgi.test.bounceScale, mcgibounce.h): a trial, shown
	// beside the ray resolution only with the developer switch or while its property is set (ShadeGiPage); read live.
	static final String[] BOUNCE_SCALES = new String[] {"100", "50", "25", "11", "6"};
	static final ShadeOption BOUNCE_SCALE = choice(ShadePixelGi.BOUNCE_SCALE, "Resolución del rebote", "Bounce light resolution",
		"Prueba. Parte de los puntos trazados que trazan también la luz rebotada en cada fotograma; los demás la toman de sus vecinos de la misma superficie. La luz directa sigue la Resolución de rayos. Menos = más rápido y un rebote algo más suave.",
		"Trial. Share of the traced points that also trace bounced light each frame; the others take it from their neighbours on the same surface. Direct light keeps the Ray resolution. Lower = faster and slightly softer bounced light.",
		BOUNCE_SCALES, new String[] {"Total", "50%", "25%", "11%", "6%"}, new String[] {"Full", "50%", "25%", "11%", "6%"}, () -> 0);
	static final ShadeOption BOUNCES = num("mcopt.shade.ptgi.bounces", "Rebotes", "Bounces",
		"Cuántas veces rebota la luz. Más = salas más llenas de luz y más lento.", "How many times light bounces. More = fuller rooms and slower.", 1, 8,
		() -> {
			String v = ShadeGiQuality.levelValue(GiBudget.BOUNCES);
			return v != null ? Integer.parseInt(v) : 2;
		}, 1, "");
	static final ShadeOption PIXEL_SAMPLES = num("mcopt.shade.ptgi.pixelSamples", "Rayos por píxel", "Rays per pixel",
		"Más rayos = menos ruido y más lento.", "More rays = less noise and slower.", 4, 32, () -> {
			String v = ShadeGiQuality.levelValue(GiBudget.PIXEL_SAMPLES);
			return v != null ? Math.round(Float.parseFloat(v) * 4) : 4;
		}, 4, "");
	static final String[] RANGES = new String[] {"32", "64", "96"};
	static final ShadeOption RANGE = choice("mcopt.shade.ptgi.range", "Escena", "Scene size",
		"Anchura del volumen trazado alrededor de la cámara. Mayor = más luces y sombras incluidas, y más lento.",
		"Width of the traced region around the camera. Larger = more lights and shade included, and slower.",
		RANGES, new String[] {"32 bloques", "64 bloques", "96 bloques"}, new String[] {"32 blocks", "64 blocks", "96 blocks"},
		preset(GiBudget.RANGE, RANGES, 1));
	static final ShadeOption BOUNCE_REUSE = toggle("mcopt.shade.ptgi.test.bounceReuse", "Rebotes suaves", "Smoother bounces",
		"Los píxeles vecinos comparten sus rebotes: menos ruido en salas iluminadas por luz rebotada. Más lento.",
		"Neighbouring pixels share their bounces: less noise in rooms lit by bounced light. Slower.",
		GiBudget.FEATURE0 + GiBudget.BOUNCE_REUSE, false);
	static final ShadeOption DISTANT = toggle(ShadeFarGi.OPTION, "Rebote lejano", "Distant bounce light",
		"Extiende la luz rebotada a las superficies del terreno cargado del mundo principal, hasta unos 192 bloques de la cámara. Más lento.",
		"Extends bounced light to the surface of loaded Overworld terrain up to about 192 blocks from the camera. Slower.", GiBudget.DISTANT, false);
	/**
	 * Traced edge: where the traced region ends, as one choice over two keys that keep their names (ShadeGiPage lays it out
	 * through EDGE_ROW): a line, a fade over its last 4, 8 or 12 blocks (mcopt.shade.ptgi.test.edgeFade, which works only
	 * without distant bounce light), or Seamless (mcopt.shade.ptgi.test.farRange, a level knob: on at Ultra, which brings
	 * distant bounce light). Its option writes the fade (Seamless writes 0, leaving the fade off under it) and resets it; the
	 * seamless switch is FAR_RANGE_PART.
	 */
	static final String[] EDGES = new String[] {"0", "4", "8", "12", "0"};
	static final ShadeOption TRACED_EDGE = choice(ShadePixelGi.EDGE_FADE, "Borde trazado", "Traced edge",
		"Dónde acaba la luz trazada: en una línea, fundida con la iluminación normal en sus últimos bloques (sin Rebote lejano) o continua con el rebote lejano, que activa. Fundido: coste muy bajo; Continuo: más lento.",
		"Where traced light ends: at a line, faded into the normal lighting over its last blocks (without Distant bounce light), or seamless into distant bounce light, which it turns on. Fade: very low cost; Seamless: slower.",
		EDGES, new String[] {"Línea", "Fundido 4", "Fundido 8", "Fundido 12", "Continuo"}, new String[] {"Line", "Fade 4", "Fade 8", "Fade 12", "Seamless"},
		() -> "true".equals(ShadeGiQuality.levelValue(GiBudget.FEATURE0 + GiBudget.FAR)) ? 4 : 0);
	/** The seamless far edge's own switch (a level knob), part of Traced edge. */
	static final ShadeOption FAR_RANGE_PART = toggle("mcopt.shade.ptgi.test.farRange", TRACED_EDGE.es, TRACED_EDGE.en, TRACED_EDGE.tipEs, TRACED_EDGE.tipEn,
		GiBudget.FEATURE0 + GiBudget.FAR, false);
	static final Merged EDGE_ROW = new Merged(TRACED_EDGE, GiBudget.FEATURE0 + GiBudget.FAR, ShadeGiOptions::edgePos, ShadeGiOptions::setEdge);

	/** Traced edge as in effect: Seamless while the far edge is on (set, or the preset's), else the fade nearest to it (Line at 0). */
	private static int edgePos() {
		if (on(GiBudget.FEATURE0 + GiBudget.FAR)) return EDGES.length - 1;
		int fade = Live.i(ShadePixelGi.EDGE_FADE, 0);
		return fade <= 0 ? 0 : fade < 6 ? 1 : fade < 10 ? 2 : 3;
	}

	private static void setEdge(int p) {
		FAR_RANGE_PART.set(p == EDGES.length - 1 ? 1 : 0);
		TRACED_EDGE.set(p); // (Seamless writes the fade off, so a fade chosen before does not come back when the level drops Seamless)
	}

	/** A level knob's switch in effect: its property, else the preset's value. */
	private static boolean on(int knob) {
		String v = System.getProperty(GiBudget.KNOBS[knob]);
		if (v == null) v = ShadeGiQuality.levelValue(knob);
		return v != null && v.trim().equalsIgnoreCase("true");
	}

	static final ShadeOption DENOISER = choice("mcopt.shade.ptgi.denoiser", "Filtro de ruido", "Denoiser",
		"Automático y Cómputo usan el filtro temporal de Metal del mod, el más rápido y el único con Fuego y destellos sin estela. MetalFX usa el filtro de Apple, que trata el ruido y el detalle de otra manera.",
		"Automatic and Compute use the mod's Metal temporal filter, the faster one and the only one that keeps Fire and flashes trail-free. MetalFX uses Apple's filter, with different noise and detail handling.",
		new String[] {"auto", "compute", "metalfx"}, new String[] {"Automático", "Cómputo", "MetalFX"}, new String[] {"Automatic", "Compute", "MetalFX"}, () -> 0);
	static final ShadeOption LIGHT_CACHE = toggle(ShadePixelGi.LIGHT_CACHE, "Caché de luz", "Light cache",
		"Guarda la luz de las caras de los bloques entre cuadros: los reflejos y el rebote la toman donde está asentada. Con su parte de rebote. Coste bajo.",
		"Keeps the light at block faces across frames: reflections and the bounce take it where it has settled. With its bounce part. Low cost.",
		GiBudget.LIGHT_CACHE, false);
	static final ShadeOption YOUNG_CLAMP = ShadeOption.toggle(ShadePixelGi.YOUNG_CLAMP, "Filtro de destellos", "Speck filter",
		"Menos puntos brillantes en las superficies recién descubiertas o tras reiniciarse la luz; se conserva la luz de cada cuadro. No con MetalFX. Coste bajo.",
		"Fewer bright specks on surfaces just revealed or after the light resets; the frame's light is kept. Not with MetalFX. Low cost.", true);

	/**
	 * Catch-up rays: the young paths (ShadePixelGi.youngPaths: more rays where the history is young, and settled texels skipping
	 * frames) and their budget as one row that is always shown. It stores the choice in the budget's key
	 * (mcopt.shade.ptgi.test.youngPaths.budget: off, or the percentage, 0 for no limit), so the saved budget and a set
	 * mcopt.shade.ptgi.test.youngPaths keep working; Off is the young paths off as before. The budget is a level knob
	 * (GiBudget.CATCH_UP: 2, 5, 10 and 20% from Performance to Ultra), so the row follows the preset. Read live: no pipeline
	 * is rebuilt (GiWarmUp builds both states), the lighting history is kept. Laid out through CATCH_UP_ROW.
	 */
	static final String[] YOUNG_BUDGETS = new String[] {"off", "2", "5", "10", "20", "0"};
	static final ShadeOption CATCH_UP = choice(ShadePixelGi.YOUNG_BUDGET, "Rayos de refuerzo", "Catch-up rays",
		"Más rayos donde la vista acaba de cambiar, en hasta este porcentaje de la pantalla (de su área) en cada cuadro. Más = más limpio y más lento al girar.",
		"More rays where the view just changed, on up to this percentage of the screen (of its area) each frame. Higher = cleaner and slower while turning.",
		YOUNG_BUDGETS, new String[] {"No", "2%", "5%", "10%", "20%", "Sin límite"}, new String[] {"Off", "2%", "5%", "10%", "20%", "No limit"},
		preset(GiBudget.CATCH_UP, YOUNG_BUDGETS, 0));

	/**
	 * A row that shows and sets more than one property as one choice (ShadeGiPage): option gives its texts and is what a reset
	 * puts back; get reads the position in effect from the properties; set writes them; knob is the quality level's knob
	 * behind it (-1: none) for the tooltip's preset line.
	 */
	record Merged(ShadeOption option, int knob, IntSupplier get, IntConsumer set) {
	}

	static final Merged CATCH_UP_ROW = new Merged(CATCH_UP, GiBudget.CATCH_UP, ShadeGiOptions::catchUpPos, ShadeGiOptions::setCatchUp);

	/** Catch-up rays as in effect: Off while the young paths are off, else their budget (No limit at 0, else the nearest listed). */
	private static int catchUpPos() {
		// nothing set (path tracing off, so the level has not written its budget): what the preset gives
		if (System.getProperty(ShadePixelGi.YOUNG_BUDGET) == null && ShadePixelGi.youngPaths() == 0) return CATCH_UP.defaultPos();
		if (ShadePixelGi.youngPaths() == 0) return 0;
		float budget = Live.f(ShadePixelGi.YOUNG_BUDGET, 0f);
		int at = YOUNG_BUDGETS.length - 1;
		for (int p = 1, best = Integer.MAX_VALUE; p < YOUNG_BUDGETS.length - 1 && budget > 0; p++) {
			int off = Math.abs(Integer.parseInt(YOUNG_BUDGETS[p]) - Math.round(budget));
			if (off < best) {
				best = off;
				at = p;
			}
		}
		return at;
	}

	/**
	 * The row's choice into the budget's key; a set mcopt.shade.ptgi.test.youngPaths goes with it (the budget decides alone
	 * from then on, and no saved line of an older build stays behind).
	 */
	private static void setCatchUp(int p) {
		CATCH_UP.set(p);
		if (System.getProperty(ShadePixelGi.YOUNG_PATHS) != null) {
			ShadeSettings.remember(ShadePixelGi.YOUNG_PATHS);
			System.clearProperty(ShadePixelGi.YOUNG_PATHS);
			ShadeSettings.changed(ShadePixelGi.YOUNG_PATHS, null);
		}
	}

	/**
	 * The young paths' own switch (off by default: it only picks a mode when on, ShadePixelGi.youngPaths), part of Catch-up
	 * rays, so that "Reset page" takes a saved one away.
	 */
	static final ShadeOption YOUNG_PATHS_PART = ShadeOption.toggle(ShadePixelGi.YOUNG_PATHS, CATCH_UP.es, CATCH_UP.en, CATCH_UP.tipEs, CATCH_UP.tipEn, false);

	/**
	 * The properties behind merged rows that the row's own option does not reset (PAGE: "Reset page"). They carry their row's
	 * texts and are never laid out themselves.
	 */
	static final List<ShadeOption> PARTS = List.of(FAR_RANGE_PART, YOUNG_PATHS_PART);

	// ---- Reflections
	static final ShadeOption WATER_MIRROR = toggle("mcopt.shade.ptgi.test.reflections", "Reflejos del agua", "Water reflections",
		"El agua quieta refleja el terreno y el cielo. Más lento sobre agua abierta.",
		"Still water mirrors terrain and sky. Slower over open water.", GiBudget.FEATURE0 + GiBudget.WATER, false);
	static final ShadeOption GLASS_MIRROR = toggle("mcopt.shade.ptgi.test.reflections.glass", "Reflejos del vidrio", "Glass reflections",
		"El vidrio también refleja. Requiere los reflejos del agua. Mucho más lento en salas de vidrio; sin coste sin vidrio a la vista.",
		"Glass mirrors the scene too. Needs Water reflections. Much slower in glass rooms; no cost with no glass in view.",
		GiBudget.FEATURE0 + GiBudget.GLASS, true);
	static final String[] GLASS_SCALES = new String[] {"1", "2"};
	static final ShadeOption GLASS_SCALE = choice("mcopt.shade.ptgi.test.reflections.glassScale", "Detalle del vidrio", "Glass detail",
		"Medio traza una cuarta parte de los rayos del vidrio: reflejo algo más suave, unas tres veces más rápido.",
		"Half traces a quarter of the glass rays: a slightly softer reflection, about three times faster.",
		GLASS_SCALES, new String[] {"Total", "Medio"}, new String[] {"Full", "Half"}, preset(GiBudget.GLASS_SCALE, GLASS_SCALES, 0));
	static final ShadeOption PLAYER_MIRROR = toggle("mcopt.shade.ptgi.test.reflections.player", "Tu reflejo", "You in reflections",
		"Tu modelo aparece en los reflejos. Requiere los reflejos del agua. Coste bajo.",
		"Your own model shows in reflections. Needs Water reflections. Low cost.", GiBudget.FEATURE0 + GiBudget.PLAYER, true);
	static final ShadeOption MIRROR_MOBS = ShadeOption.toggle(GiTestKey.MIRROR_MOBS, "Mobs en reflejos", "Mobs in reflections",
		"Los mobs y objetos cercanos aparecen en los reflejos, también los que no ves. Requiere los reflejos del agua y Mobs y objetos. Coste bajo.",
		"Nearby mobs and items show in reflections, also those out of view. Needs Water reflections and Mobs and items. Low cost.", true);
	static final ShadeOption REFLECTIONS = toggle("mcopt.shade.ptgi.reflections", "Metales pulidos", "Polished metals",
		"Traza reflejos en metales muy lisos de un pack labPBR. Más lento donde se ven.",
		"Trace reflections on very smooth metals in a labPBR resource pack. Slower where they are in view.", GiBudget.POLISHED, false);
	static final ShadeOption ROUGH = toggle("mcopt.shade.ptgi.test.roughReflections", "Metales rugosos", "Rough metals",
		"Reflejos borrosos en metales rugosos. Requiere un pack labPBR con mapas especulares. Coste bajo.",
		"Blurry reflections on rough metals. Needs a labPBR pack with specular maps. Low cost.", GiBudget.FEATURE0 + GiBudget.ROUGH, false);
	static final ShadeOption MATERIALS = toggle("mcopt.shade.ptgi.test.materials", "Materiales integrados", "Built-in materials",
		"Reflejos y superficies luminosas sin pack de recursos: los metales brillan con su color y los hornos encendidos resplandecen. Más lento con bloques de metal a la vista.",
		"Reflections and glowing surfaces without a resource pack: metals shine in their own colour, lit furnaces glow. Slower with metal blocks in view.",
		GiBudget.FEATURE0 + GiBudget.MATERIALS, false);
	static final ShadeOption HIGHLIGHTS = toggle("mcopt.shade.ptgi.test.highlights", "Brillos", "Highlights",
		"Brillos del sol y de las luces de bloques en bloques pulidos. Coste bajo: un rayo de sombra por cada luz cuyo brillo se ve.",
		"Sun and block light highlights on polished blocks. Low cost: one shadow ray for each light whose highlight shows.", GiBudget.FEATURE0 + GiBudget.HIGHLIGHTS, false);

	// ---- Lights
	static final ShadeOption BLOCK_LIGHTS = ShadeOption.toggle("mcopt.shade.ptgi.blockLights", "Luces de bloques", "Block lights",
		"Incluye antorchas y bloques luminosos cercanos en el trazado, con su luz rebotada. No = más rápido.",
		"Trace nearby torches and glowing blocks, including their bounced light. Off = faster.", true);
	static final ShadeOption MOVING_LIGHTS = toggle("mcopt.shade.ptgi.movingLights", "Luces en mano y mobs", "Held and mob lights",
		"Traza las sombras y los rebotes de luces en las manos y entidades luminosas. Algo más lento mientras hay alguna.",
		"Trace shadows and bounced light from held items and glowing entities. A little slower while there are any.", GiBudget.MOVING, true);
	static final ShadeOption ENTITY_LIGHTS = toggle("mcopt.shade.ptgi.test.entityLights", "Fuego y destellos", "Fire and flashes",
		"Mobs en llamas, objetos luminosos, rayos y explosiones iluminan al momento, sin estela. Coste bajo.",
		"Burning mobs, glowing items, lightning and explosions light the scene at once, without trails. Low cost.",
		GiBudget.FEATURE0 + GiBudget.ENTITIES, false);
	static final ShadeOption MANY_LIGHTS = toggle("mcopt.shade.ptgi.test.manyLights", "Muchas luces", "Many lights",
		"Mejor elección de luz en escenas con decenas o cientos de luces. Más lento en todas partes.",
		"Better light choice in scenes with tens to hundreds of lights. Slower everywhere.",
		GiBudget.FEATURE0 + GiBudget.MANY, false);
	static final ShadeOption PAIRED = toggle("mcopt.shade.ptgi.test.pairedBounceLights", "Luz de bloques suave", "Smoother block light",
		"Menos ruido en las paredes iluminadas por luces de bloques: el segundo rebote muestrea las luces como el primero, dentro del trazado. Puede costar algo de FPS.",
		"Less noise on walls lit by block lights: the second bounce samples block lights as the first does, inside the trace. May cost some FPS.", GiBudget.FEATURE0 + GiBudget.PAIRED, false);
	static final ShadeOption LIGHT_EDITS = ShadeOption.toggle("mcopt.shade.ptgi.test.lightEdits", "Luces rápidas (prueba)", "Lamp changes (test)",
		"Al poner, quitar o encender una lámpara, la luz trazada lo sigue antes. No con MetalFX. Solo actúa en los cuadros que siguen a un cambio de lámpara.",
		"When a lamp is placed, removed or switched, traced light follows sooner. Not with MetalFX. Acts only on the frames after a lamp changes.",
		false);
	static final ShadeOption LAMP_LEVEL = pct("mcopt.shade.ptgi.test.look.falloff.level", "Intensidad de luces", "Block light strength",
		"Al 100% las luces de bloques tienen la potencia de las del mod; más alto ilumina las salas más lejos de cada luz. Sin coste.",
		"At 100% block lights have the mod's own power; higher lights rooms further from each light. No cost.", 50, 300, 100);
	static final ShadeOption LAMP_REACH = pct(mcopt.metal.shade.light.GiLampReach.KEY, "Alcance de luces", "Block light reach",
		"Las luces colocadas llegan tan lejos como la luz de bloques del mod, con sombras y color trazados. 0% es la caída física. Coste muy bajo.",
		"Placed lights reach as far as the mod's own block light, keeping traced shadows and colour. 0% is the physical falloff. Very low cost.", 0, 100, 0);
	static final ShadeOption LAMP_REACH_BOUNCES = ShadeOption.toggle(mcopt.metal.shade.light.GiLampReach.KEY + ".bounces", "Alcance en rebotes", "Reach in bounces",
		"El alcance de luces también aclara la luz rebotada, no solo las superficies que ves: salas más claras. Con Alcance de luces por encima de 0%. Coste muy bajo.",
		"Block light reach also brightens bounced light, not only the surfaces you see: brighter rooms. With Block light reach above 0%. Very low cost.", false);

	// ---- Shadows: what blocks and bounces traced light besides the terrain
	static final ShadeOption PLANTS = toggle(ShadeGiArchitecture.PLANT_KEY, "Hierba y flores", "Grass and flowers",
		"La hierba y las flores reciben luz rebotada y proyectan sombras según su textura, incluso al moverse. Aumenta el tiempo de GPU en prados densos.",
		"Grass and flowers receive bounced light and cast shadows through their moving cutout textures. Dense meadows use extra GPU time.", GiBudget.PLANTS, false);
	static final ShadeOption ENTITIES = toggle(ShadeEntityGeometry.KEY, "Mobs y objetos", "Mobs and items",
		"Incluye los modelos y las texturas de las entidades cercanas en sombras, rebotes y reflejos. Aumenta el tiempo de GPU.",
		"Include nearby entity models and their skins in ray-traced shadows, bounced light and reflections. Increases GPU time.", GiBudget.MODELS, false);
	static final ShadeOption PLAYER_LIGHT = toggle("mcopt.shade.ptgi.test.playerInLight", "Tu cuerpo", "Your body",
		"Tu cuerpo tapa y rebota la luz trazada. Coste bajo, como un modelo trazado.",
		"Your body blocks and bounces traced light. Low cost, like one traced model.", GiBudget.FEATURE0 + GiBudget.PLAYER_LIGHT, false);
	/** An entity's shadow from placed lights follows it (ShadePixelGi.ENTITY_SHADE): in no preset, off by default, read live. */
	static final ShadeOption FAST_PLAYER_SHADOWS = ShadeOption.toggle(ShadePixelGi.ENTITY_SHADE, "Sombras rápidas", "Fast player shadows",
		"Tu sombra y la de los mobs bajo las luces colocadas siguen su movimiento al momento. Añade ruido visible alrededor del jugador mientras se mueve.",
		"Shadows that you and mobs cast from placed lights keep up as you move. Adds visible noise around a moving player.", false);
	/**
	 * Real block models (ShadeGiArchitecture.REAL_MODELS, a level knob: on from Balanced): read live, the near scene's sections
	 * are built again with it, no pipeline changes.
	 */
	static final ShadeOption REAL_MODELS = toggle(ShadeGiArchitecture.REAL_MODELS, "Modelos de bloques", "Block models",
		"Camas, cofres, estanterías, atriles y otros bloques con forma se trazan con su forma real en vez de una caja. Puede costar algo de FPS.",
		"Beds, chests, shelves, lecterns and other shaped blocks are traced by their real shape instead of a box. May cost some FPS.", GiBudget.BLOCK_MODELS, false);

	// ---- Sky and atmosphere
	static final ShadeOption SHAFTS = toggle("mcopt.shade.ptgi.test.shafts", "Rayos de luz", "Light shafts",
		"Los rayos de sol de los shaders con sombras trazadas: iguales al aire libre y algo distintos en interiores. Más lento.",
		"The shaders' light shafts with traced shadows: the same outdoors, a little different indoors. Slower.",
		GiBudget.FEATURE0 + GiBudget.SHAFTS, false);
	static final ShadeOption SHAFTS_INDOOR = pct("mcopt.shade.ptgi.test.shafts.indoor", "Rayos en interiores", "Shafts indoors",
		"Cuánto de la neblina de los rayos trazados se ve en interiores; al 100% como al aire libre. Sin coste propio.",
		"How much of the traced shafts' haze shows indoors; at 100% as outdoors. No cost of its own.", 0, 100, 100);
	static final ShadeOption LOOK_CLOUD_SUN = toggle("mcopt.shade.ptgi.test.look.cloudSun", "Sol tras las nubes", "Sun behind clouds",
		"El sol trazado se atenúa tras las nubes, como el sol de los shaders. Algo más lento mientras las nubes dan sombra.",
		"The traced sun dims behind clouds, as the shaders' sun does. A little slower while clouds cast a shadow.",
		GiBudget.FEATURE0 + GiBudget.LOOK_CLOUD_SUN, false);
	static final ShadeOption DIMENSIONS = toggle("mcopt.shade.ptgi.test.dimensions", "Ambiente del Nether", "Nether ambient",
		"El trazado recibe la luz ambiente del Nether, como la de los shaders. Coste muy bajo.",
		"The trace takes the Nether's ambient light, as the shaders' own shading has it. Very low cost.", GiBudget.FEATURE0 + GiBudget.DIMENSIONS, false);

	// ---- Water and translucent (previews in no level)
	static final ShadeOption REFRACTION = toggle(GiTestKey.REFRACTION, "Refracción", "Refraction",
		"El fondo se ve desplazado a través del agua y del vidrio, y las sombras bajo el agua siguen al sol refractado. Más lento con agua en toda la vista.",
		"The bottom shows bent through water and glass, and shadows under water follow the bent sun. Slower with water filling the view.",
		-1, false);
	static final ShadeOption CAUSTICS = toggle(GiTestKey.CAUSTICS, "Cáusticas", "Caustics",
		"Las cáusticas del agua siguen al sol refractado y mueven la luz sin añadirla. Sin coste.",
		"The water's caustics follow the bent sun and move light without adding any. No cost.", -1, false);
	static final ShadeOption TRANSLUCENTS = toggle(ShadePixelGi.TRANSLUCENTS, "Vidrio y partículas", "Lit glass and particles",
		"El vidrio de color, el hielo, el agua y las partículas reciben la luz trazada: se oscurecen en la sombra y toman el color de las luces de bloques. Coste bajo.",
		"Stained glass, ice, water and particles take the traced light: darker in shade, tinted by block lights. Low cost.", -1, false);
	static final ShadeOption LEAF_LIGHT = toggle(ShadePixelGi.LEAF_LIGHT, "Luz entre hojas", "Light through leaves",
		"Las hojas dejan pasar parte de la luz, teñida de su color, tanto como indica Luz en hojas: las copas brillan desde abajo. Coste muy bajo.",
		"Leaves pass some light on, tinted by their colour, as much as Leaf light says: canopies glow from below. Very low cost.",
		-1, false);
	static final ShadeOption GLASS_TINT = toggle(GiGlassTint.KEY, "Tinte total de paneles", "Full pane tint",
		"La luz que cruza los paneles de vidrio de color toma su color con la misma fuerza que a través de un bloque del mismo vidrio. Sin coste.",
		"Light through stained glass panes takes their colour as strongly as through a block of the same glass. No cost.", -1, false);

	// ---- Advanced: matching the shaders' look
	static final ShadeOption LOOK_SKY = toggle("mcopt.shade.ptgi.test.look.sky", "Cielo de los shaders", "Shader sky light",
		"La luz del cielo trazada es la del sombreado de los shaders. Sin coste.", "The traced sky light is the shaders' own shading's. No cost.",
		GiBudget.FEATURE0 + GiBudget.LOOK_SKY, false);
	static final ShadeOption LOOK_LAMPS = toggle("mcopt.shade.ptgi.test.look.lamps", "Luces de los shaders", "Shader light colours",
		"Las luces colocadas toman el color y el brillo de la luz de colores de los shaders. Sin coste.",
		"Placed lights take the colour and brightness of the shaders' coloured lighting. No cost.", GiBudget.FEATURE0 + GiBudget.LOOK_LAMPS, false);
	static final ShadeOption LOOK_EMITTERS = ShadeOption.toggle("mcopt.shade.ptgi.test.look.emitters", "Caras de los shaders", "Shader glowing faces",
		"Las caras visibles de los bloques luminosos conservan el color de los shaders; la luz que proyectan no cambia. Sin coste.",
		"The visible faces of glowing blocks keep the shaders' colour; the light they cast is unchanged. No cost.", true);
	static final ShadeOption SKY_BLEND = ShadeOption.toggle("mcopt.shade.ptgi.test.skyBlend", "Anochecer sin salto", "Smooth dusk light",
		"Quita el salto de la luz del cielo trazada al anochecer y al amanecer; el cielo no cambia. Sin coste.",
		"Removes the step in the traced sky light at dusk and dawn; the sky itself is unchanged. No cost.", true);
	static final ShadeOption STRENGTH = pct("mcopt.shade.ptgi.strength", "Fuerza del rebote", "Bounce strength",
		"Al 100% se usa la energía del rebote calculada.", "At 100%, use the calculated bounce energy.", 0, 400, 100);
	static final ShadeOption MIRROR_STRENGTH = pctInt("mcopt.shade.ptgi.test.reflections.strength", "Reflejo mínimo", "Least reflection",
		"El agua y el vidrio reflejan al menos esta parte de frente; 0% es el reflejo físico. Sin coste.",
		"Water and glass reflect at least this share head-on; 0% is the physical reflection. No cost.", 0, 100, 0);

	// ---- Advanced: light paths
	static final ShadeOption DEEP_BOUNCES = ShadeOption.toggle(ShadePathGi.DEEP_BOUNCES, "Rebotes profundos", "Deep lamp bounces",
		"Reutiliza luz difusa de bloques emisores en interiores estáticos con hasta ocho rebotes. Aumenta el tiempo de GPU y tarda varios cuadros en estabilizarse.",
		"Reuse diffuse light from placed emitters for up to eight bounces in static interiors. Uses extra GPU time and takes several frames to settle.", false);
	static final ShadeOption EMITTER_PATHS = num("mcopt.shade.ptgi.emitterPaths", "Caminos desde luces", "Paths from lights",
		"Conecta trayectorias desde las antorchas y caras emisoras para reducir el ruido de sus rebotes. Cero desactiva esta técnica.",
		"Connect paths launched by torches and glowing block faces to reduce noise in their bounced light. Zero disables this sampling method.", 0, 8, () -> 0, 1, "");
	static final ShadeOption SECONDARY_PATHS = ShadeOption.toggle("mcopt.shade.ptgi.secondaryEmitterPaths", "Luces al 2.º rebote", "Second-bounce lights",
		"Conecta el primer rebote difuso con las luces de bloques muestreadas y las superficies iluminadas por ventanas. Requiere dos rebotes y puede añadir un rayo de visibilidad por tipo de fuente activo.",
		"Connect the first diffuse bounce to sampled block lights and sunlit surfaces under windows. Requires two bounces and can add one visibility ray for each active source type.", false);
	static final ShadeOption CONDUCTORS = toggle("mcopt.shade.ptgi.conductors", "Rebotes en metales", "Metal bounces",
		"Los metales de un pack labPBR reflejan luz sobre otras superficies según su color y rugosidad. Algo más lento cerca de ellos.",
		"Metals in a labPBR pack reflect light onto other surfaces according to their colour and roughness. A little slower near them.", GiBudget.CONDUCTORS, true);
	static final ShadeOption MIRROR_POINTS = ShadeOption.toggle("mcopt.shade.ptgi.mirrorPointLights", "Luces en espejos", "Mirrored lamps",
		"Un espejo plano ideal de labPBR puede reflejar antorchas y luces sostenidas sobre otras superficies. Añade hasta dos rayos de sombra por rebote muestreado.",
		"An ideal flat labPBR mirror can reflect nearby torches and held lights onto other surfaces. Adds up to two shadow rays per sampled bounce.", false);
	static final ShadeOption PLAYER_LIGHTS = ShadeOption.toggle("mcopt.shade.ptgi.test.reflections.playerLights", "Tu reflejo iluminado", "Your lit reflection",
		"Las luces de bloques iluminan tu modelo reflejado. Requiere Tu reflejo. Solo actúa donde se ve tu reflejo.",
		"Block lights light your reflected model. Needs You in reflections. Acts only where your reflection shows.", true);
	static final ShadeOption DENOISE = ShadeOption.toggle("mcopt.shade.ptgi.denoise", "Reducción de ruido", "Denoise",
		"Reconstruye la luz difusa con MetalFX o con el filtro temporal de Metal.", "Reconstruct diffuse lighting with MetalFX or the Metal temporal filter.", true);
	static final ShadeOption METALFX_ENERGY = ShadeOption.toggle(ShadePixelGi.METALFX_ENERGY, "Brillo de MetalFX", "MetalFX brightness",
		"Devuelve la luz que pierde el filtro MetalFX, sobre todo en las salas iluminadas por luces de bloques. Solo con el filtro MetalFX. Coste muy bajo.",
		"Gives back the light the MetalFX denoiser drops, most of all in rooms lit by block lights. MetalFX denoiser only. Very low cost.", true);

	// ---- Advanced: trials (same expected image, still being compared; the mark stays)
	static final ShadeOption SURFACE_PATHS = ShadeOption.toggle("mcopt.shade.ptgi.test.surfacePaths", "Lava (prueba)", "Lava paths (test)",
		"Menos ruido junto a la lava; las salas con antorchas quedan igual. Solo actúa donde hay bloques luminosos, como la lava.",
		"Less noise beside lava; torch-lit halls are unchanged. Acts only where there are glowing blocks, such as lava.", false);
	static final ShadeOption DETAIL = ShadeOption.toggle("mcopt.shade.ptgi.test.detail", "Detalle (prueba)", "Light detail (test)",
		"El filtro de ruido conserva los bordes de la luz y la luz tenue. No con MetalFX. Coste bajo: unos 0,07 ms.",
		"The denoiser keeps light edges and dim light. Not with MetalFX. Low cost: about 0.07 ms.", false);

	// ---- Advanced: developer views and aids
	static final ShadeOption VIEW = choice("mcopt.shade.ptgi.view", "Vista de luz", "Lighting view",
		"Aísla la luz indirecta, la cobertura o los rayos sin filtrar.", "Inspect indirect light, traced coverage, or unfiltered rays.",
		new String[] {"scene", "indirect", "coverage", "raw"}, new String[] {"Escena", "Indirecta", "Cobertura", "Sin filtro"},
		new String[] {"Scene", "Indirect", "Coverage", "Raw rays"}, () -> 0);
	static final ShadeOption SHOW_TIMINGS = ShadeOption.toggle(ShadeGiTimings.HUD, "Ver tiempos", "Show timings",
		"Muestra arriba a la izquierda el tiempo de GPU del trazado, del filtro de ruido y de la escena, como en F3. Medirlo cuesta muy poco y solo se mide mientras se muestra.",
		"Show the GPU time of tracing, denoising and scene upkeep in the top left corner, as F3 does. Measuring costs very little and only happens while it is shown.", false);
	static final ShadeOption LAMP_LAVA = choice("mcopt.shade.ptgi.test.look.lamps.lava", "Color de la lava", "Lava light colour",
		"Para comparar: la luz trazada de la lava conserva su color o toma el de una antorcha. Con Luces de los shaders. Sin coste.",
		"For comparison: traced lava light keeps its own colour or takes a torch's. With Shader light colours. No cost.",
		new String[] {"own", "torch"}, new String[] {"Propio", "Antorcha"}, new String[] {"Own", "Torch"}, () -> 0);
	static final ShadeOption REFERENCE_BOUNCES = num("mcopt.shade.ptgi.test.reference.bounces", "Rebotes de referencia", "Reference bounces",
		"Rebotes que traza la imagen de referencia (su tecla); 0 traza los del juego. Sin coste fuera de ella.",
		"Bounces the reference image (its key) traces; 0 traces the ones in play. No cost outside it.", 0, 8, () -> 0, 1, "");

	// ---- the main page, in the order a player looks, as the author's pages are (Quality last): one entry a line (array
	// initializers take a trailing comma), so a new entry is one added line. A String[] is a section header; ShadeGiPage.Row
	// marks the rows that are not plain options, Merged the rows that show more than one property as one choice.
	static final Object[] TOP = {
		PATH_TRACING,
		ShadeGiPage.Row.PRESET,
		BUDGET,
		BUDGET_FPS,
		ShadeGiPage.Row.BACK_TO_PRESET,
	};
	static final Object[] REFLECTION = {
		h("Reflejos", "Reflections"),
		WATER_MIRROR,
		GLASS_MIRROR,
		GLASS_SCALE,
		PLAYER_MIRROR,
		MIRROR_MOBS,
		MATERIALS,
		REFLECTIONS,
		ROUGH,
		HIGHLIGHTS,
	};
	static final Object[] LIGHTS = {
		h("Luces", "Lights"),
		BLOCK_LIGHTS,
		MOVING_LIGHTS,
		ENTITY_LIGHTS,
		MANY_LIGHTS,
		PAIRED,
		LAMP_LEVEL,
		LAMP_REACH,
		LAMP_REACH_BOUNCES,
	};
	static final Object[] SHADOWS = {
		h("Sombras", "Shadows"),
		PLANTS,
		ENTITIES,
		PLAYER_LIGHT,
		FAST_PLAYER_SHADOWS,
		REAL_MODELS,
	};
	static final Object[] SKY = {
		h("Cielo y atmósfera", "Sky and atmosphere"),
		SHAFTS,
		SHAFTS_INDOOR,
		LOOK_CLOUD_SUN,
	};
	/**
	 * Water and glass: refraction and caustics (mcopt.shade.ptgi.test.refraction, .caustics), traced light on translucent
	 * surfaces and particles and through leaves (.translucents, .leafLight), the panes' full tint. Previews in no level: define
	 * each ShadeOption above with toggle(..., -1, false) or ShadeOption.toggle(...) and add it here, one a line. The header
	 * shows once it has one.
	 */
	static final Object[] WATER = {
		h("Agua y vidrio", "Water and glass"),
		REFRACTION,
		CAUSTICS,
		TRANSLUCENTS,
		LEAF_LIGHT,
		GLASS_TINT,
	};
	/** Quality, last as on the author's pages: what sets the cost of every effect above. */
	static final Object[] QUALITY = {
		h("Calidad", "Quality"),
		SCALE,
		BOUNCE_SCALE,
		BOUNCES,
		RANGE,
		DISTANT,
		EDGE_ROW,
		DENOISER,
		BOUNCE_REUSE,
		YOUNG_CLAMP,
		CATCH_UP_ROW,
		LIGHT_CACHE,
	};
	static final Object[] MAIN_END = {
		ShadeGiPage.Row.ADVANCED,
	};

	/** The Advanced sub-page as every player sees it: matching the shaders' look, the finer quality settings, the timings. */
	static final Object[] ADVANCED_PLAYER = {
		h("Igual que los shaders", "Match the shaders"),
		LOOK_SKY,
		LOOK_LAMPS,
		LOOK_EMITTERS,
		SKY_BLEND,
		DIMENSIONS,
		MIRROR_STRENGTH,
		h("Calidad", "Quality"),
		PIXEL_SAMPLES,
		CONDUCTORS,
		METALFX_ENERGY,
		PLAYER_LIGHTS,
	};
	/** Without the developer switch the timings close the Advanced page: GPU times are a player's question too, as F3 is. */
	static final Object[] ADVANCED_TIMINGS = {
		h("Tiempos", "Timings"),
		SHOW_TIMINGS,
	};

	/**
	 * Developer aids, on the Advanced page only with -Dmcopt.shade.ptgi.dev=true (ShadeExperimental.PTGI_DEV), in place of the
	 * timings: the light path methods (in no level, cost not measured, each restarts the lighting history), the denoiser's off
	 * switch (raw noise) and the bounce strength, the trials still being compared (their test mark stays) and the views a
	 * player has no use for. Their properties keep working when set.
	 */
	static final Object[] DEVELOPER = {
		h("Caminos de luz", "Light paths"),
		DEEP_BOUNCES,
		EMITTER_PATHS,
		SECONDARY_PATHS,
		MIRROR_POINTS,
		DENOISE,
		STRENGTH,
		h("Pruebas", "Trials"),
		SURFACE_PATHS,
		DETAIL,
		LIGHT_EDITS,
		h("Desarrollo", "Developer"),
		VIEW,
		SHOW_TIMINGS,
		LAMP_LAVA,
		REFERENCE_BOUNCES,
	};

	static final ShadeOptions.Page ADVANCED = page("Trazado avanzado", "Advanced tracing",
		"Ajustes finos: igualar el aspecto de los shaders, los rayos por píxel y los tiempos de GPU. Los valores por defecto sirven para la mayoría.",
		"Fine-tuning: matching the shaders' look, rays per pixel and GPU timings. The defaults suit most players.", advanced());

	/**
	 * The Advanced page's entries: the developer section with the developer switch, else the timings, after the developer rows
	 * whose property is set (config/mcopt.properties or -D at start), so that a setting made before they moved stays in reach.
	 */
	private static List<Object> advanced() {
		List<Object> items = new ArrayList<>(List.of(ADVANCED_PLAYER));
		if (ShadeExperimental.PTGI_DEV) {
			items.addAll(List.of(DEVELOPER));
			return items;
		}
		String[] header = null;
		for (Object o : DEVELOPER) {
			if (o instanceof String[] h) header = h;
			else if (o instanceof ShadeOption opt && opt != SHOW_TIMINGS && System.getProperty(opt.key) != null) {
				if (header != null) items.add(header);
				header = null;
				items.add(opt);
			}
		}
		items.addAll(List.of(ADVANCED_TIMINGS));
		return items;
	}

	/**
	 * Whether ShadeGiPage lays out option o where its page lists it: the bounce light's resolution, a trial, only with the
	 * developer switch or while its property is set; every other row always.
	 */
	static boolean shown(ShadeOption o) {
		return o != BOUNCE_SCALE || ShadeExperimental.PTGI_DEV || System.getProperty(o.key) != null;
	}

	/** The main page's entries in order (ShadeGiPage lays them out). */
	static List<Object> main() {
		List<Object> out = new ArrayList<>();
		for (Object[] section : new Object[][] {TOP, REFLECTION, LIGHTS, SHADOWS, SKY, WATER, QUALITY, MAIN_END})
			if (section.length > 1 || !(section[0] instanceof String[])) out.addAll(List.of(section)); // (a header alone is left out)
		return out;
	}

	/**
	 * The page: every option of both pages, so "Reset page" and the main page's "Reset all" reach them all, but for the main
	 * switch and the preset: a reset leaves path tracing on or off and the preset as chosen, as the author's "Reset all" keeps
	 * his preset (ShadeSettingsScreen.addFooter), and the settings go back to what that preset gives them.
	 */
	static final ShadeOptions.Page PAGE;

	static {
		List<Object> items = new ArrayList<>();
		for (Object o : main()) {
			if (o != PATH_TRACING && (o instanceof ShadeOption || o instanceof String[])) items.add(o);
			if (o instanceof Merged m) items.add(m.option());
		}
		items.addAll(PARTS);
		items.addAll(ADVANCED.items());
		// the developer rows too, also without the developer switch: a reset puts back what was set by hand or before a row moved
		for (Object o : DEVELOPER) if (o instanceof ShadeOption opt && !items.contains(opt)) items.add(opt);
		PAGE = page("Iluminación trazada", "Path-traced lighting",
			"Experimental: luz indirecta trazada por hardware. Actívala aquí o con su tecla (K).",
			"Experimental: hardware path-traced bounced light. Turn it on here or with its key (K).", items);
	}

	private ShadeGiOptions() {
	}
}
