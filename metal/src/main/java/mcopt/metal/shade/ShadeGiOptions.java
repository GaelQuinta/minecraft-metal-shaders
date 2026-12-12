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
		"Experimental. Traza luz indirecta en los bloques cercanos del mundo principal, del Nether y del End. Requiere iluminación mejorada y un Mac M3 o posterior; no funciona con el terreno lejano (mcopt.lod).",
		"Experimental. Trace bounced light on nearby terrain in the Overworld, Nether and End. Requires Improved lighting and an M3 or later Mac; does not work with far terrain (mcopt.lod).", false);

	// ---- preset and frame budget (ShadeGiQuality, GiBudget): the row on top of the page is ShadeGiPage's, these hold the values
	/** The traced level: As preset follows the shader preset (ShadeOptions.PRESET, by its names); None leaves every setting to you. */
	static final ShadeOption LEVEL = choice(ShadeGiQuality.LEVEL, "Preset", "Preset",
		"Igual que los shaders sigue el preset de los shaders. Elige juntos la resolución de los rayos, los rebotes, el tamaño de la escena y los efectos marcados con el preset; lo que cambies tú mismo se queda como lo dejaste (Personalizado).",
		"Same as shaders follows the shader preset. Sets ray resolution, bounces, scene size and the effects that name the preset together; anything you change yourself stays as you left it (Custom).",
		new String[] {"auto", "performance", "balanced", "quality", "ultra", "off"},
		new String[] {"Igual que los shaders", "Rendimiento", "Balanceado", "Calidad", "Ultra", "Ninguno"},
		new String[] {"Same as shaders", "Performance", "Balanced", "Quality", "Ultra", "None"}, () -> 0);
	static final ShadeOption BUDGET = ShadeOption.toggle(ShadeGiQuality.BUDGET, "Mantener FPS", "Hold frame rate",
		"Si los FPS bajan de Mantener en, baja primero la resolución de los rayos y luego quita el efecto más caro; los devuelve cuando sobra tiempo.",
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
		"Parte de la pantalla que se traza en cada eje. Más alta = luz más nítida y más lenta. Auto busca unos 500 000 píxeles trazados.",
		"Share of the screen traced on each axis. Higher = sharper light and slower. Auto aims at about 500,000 traced pixels.",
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
		"Anchura del volumen alrededor de la cámara. Un volumen mayor incluye más oclusores y emisores.",
		"Width of the world-space region around the camera. Larger regions include more occluders and light sources.",
		RANGES, new String[] {"32 bloques", "64 bloques", "96 bloques"}, new String[] {"32 blocks", "64 blocks", "96 blocks"},
		preset(GiBudget.RANGE, RANGES, 1));
	static final ShadeOption BOUNCE_REUSE = toggle("mcopt.shade.ptgi.test.bounceReuse", "Rebotes compartidos", "Shared bounces",
		"Los píxeles vecinos comparten sus rebotes: menos ruido en salas iluminadas por luz rebotada. Coste medio: un 17% más de tiempo de trazado.",
		"Neighbouring pixels share their bounces: less noise in rooms lit by bounced light. Medium cost: about 17% more tracing time.",
		GiBudget.FEATURE0 + GiBudget.BOUNCE_REUSE, false);
	static final ShadeOption DISTANT = toggle(ShadeFarGi.OPTION, "Terreno lejano", "Distant terrain",
		"Extiende la luz rebotada a las superficies del terreno cargado del mundo principal, hasta unos 192 bloques de la cámara.",
		"Extend bounced light to the surface of loaded Overworld terrain up to about 192 blocks from the camera.", GiBudget.DISTANT, false);
	static final ShadeOption FAR_RANGE = toggle("mcopt.shade.ptgi.test.farRange", "Borde lejano suave", "Seamless far edge",
		"Sin costura donde la escena trazada se une al terreno lejano. Activa también Terreno lejano. Añade un paso al trabajo del terreno lejano.",
		"No seam where the traced scene meets distant terrain. Turns Distant terrain on with it. Adds one pass to the distant terrain's work.",
		GiBudget.FEATURE0 + GiBudget.FAR, false);
	static final ShadeOption EDGE_FADE = choice(ShadePixelGi.EDGE_FADE, "Borde fundido", "Soft traced edge",
		"Sin Terreno lejano, la luz trazada se funde con la iluminación normal en los últimos bloques de la zona trazada en vez de acabar en una línea. No oculta el cambio cuando la zona se mueve. Coste muy bajo.",
		"Without Distant terrain, traced light fades into the normal lighting over the last blocks of the traced area instead of ending at a line. Does not hide the change when the area moves. Very low cost.",
		new String[] {"0", "4", "8", "12"}, new String[] {"No", "4 bloques", "8 bloques", "12 bloques"}, new String[] {"Off", "4 blocks", "8 blocks", "12 blocks"},
		() -> 0);
	static final ShadeOption DENOISER = choice("mcopt.shade.ptgi.denoiser", "Filtro de ruido", "Denoiser",
		"Automático y Cómputo usan el filtro temporal de Metal del mod, el más rápido y el único con Fuego y destellos sin estela. MetalFX usa el filtro de Apple, que trata el ruido y el detalle de otra manera.",
		"Automatic and Compute use the mod's Metal temporal filter, the faster one and the only one that keeps Fire and flashes trail-free. MetalFX uses Apple's filter, with different noise and detail handling.",
		new String[] {"auto", "compute", "metalfx"}, new String[] {"Automático", "Cómputo", "MetalFX"}, new String[] {"Automatic", "Compute", "MetalFX"}, () -> 0);
	static final ShadeOption LIGHT_CACHE = ShadeOption.toggle(ShadePixelGi.LIGHT_CACHE, "Caché de luz", "Light cache",
		"Guarda la luz de las caras de los bloques entre fotogramas: los reflejos y el rebote la toman donde está asentada. Con su parte de rebote. Coste bajo.",
		"Keeps the light at block faces across frames: reflections and the bounce take it where it has settled. With its bounce part. Low cost.", false);
	static final ShadeOption YOUNG_CLAMP = ShadeOption.toggle(ShadePixelGi.YOUNG_CLAMP, "Calmar luz nueva", "Calm new light",
		"Menos puntos brillantes en las superficies recién descubiertas o tras reiniciarse la luz; se conserva la luz de cada fotograma. No con MetalFX. Coste bajo: unos 0,3 ms.",
		"Fewer bright specks on surfaces just revealed or after the light resets; the frame's light is kept. Not with MetalFX. Low cost: about 0.3 ms.", true);

	/**
	 * Catch-up rays: the young paths (ShadePixelGi.youngPaths: more rays where the history is young, and settled texels skipping
	 * frames) and their budget as one row that is always shown. It stores the choice in the budget's key
	 * (mcopt.shade.ptgi.test.youngPaths.budget: off, or the percentage, 0 for no limit), so the saved budget and a set
	 * mcopt.shade.ptgi.test.youngPaths keep working; Off, the default, is the young paths off as before. Read live: no pipeline
	 * is rebuilt (GiWarmUp builds both states), the lighting history is kept. Laid out through CATCH_UP_ROW.
	 */
	static final String[] YOUNG_BUDGETS = new String[] {"off", "2", "5", "10", "20", "0"};
	static final ShadeOption CATCH_UP = choice(ShadePixelGi.YOUNG_BUDGET, "Rayos de refuerzo", "Catch-up rays",
		"Más rayos donde la vista acaba de cambiar, en hasta este porcentaje de la pantalla (de su área) en cada cuadro. Más = más limpio y más lento al girar.",
		"More rays where the view just changed, on up to this percentage of the screen (of its area) each frame. Higher = cleaner and slower while turning.",
		YOUNG_BUDGETS, new String[] {"No", "2%", "5%", "10%", "20%", "Sin límite"}, new String[] {"Off", "2%", "5%", "10%", "20%", "No limit"}, () -> 0);

	/**
	 * A row that shows and sets more than one property as one choice (ShadeGiPage): option gives its texts and is what a reset
	 * puts back; get reads the position in effect from the properties; set writes them; knob is the quality level's knob
	 * behind it (-1: none) for the tooltip's preset line.
	 */
	record Merged(ShadeOption option, int knob, IntSupplier get, IntConsumer set) {
	}

	static final Merged CATCH_UP_ROW = new Merged(CATCH_UP, -1, ShadeGiOptions::catchUpPos, ShadeGiOptions::setCatchUp);

	/** Catch-up rays as in effect: Off while the young paths are off, else their budget (No limit at 0, else the nearest listed). */
	private static int catchUpPos() {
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
	 * The row's choice into the budget's key; a set mcopt.shade.ptgi.test.youngPaths goes when the row says Off (so that Off
	 * stays after a restart) or when it holds the young paths off (so that the row's budget takes effect).
	 */
	private static void setCatchUp(int p) {
		CATCH_UP.set(p);
		if (System.getProperty(ShadePixelGi.YOUNG_PATHS) != null && (p == 0 || ShadePixelGi.youngPaths() == 0)) {
			System.clearProperty(ShadePixelGi.YOUNG_PATHS);
			ShadeSettings.changed(ShadePixelGi.YOUNG_PATHS, null);
		}
	}

	/**
	 * The properties behind merged rows that the row's own option does not reset (ShadeGiOptions.PAGE: "Reset page"), with
	 * their row's texts: the young paths' own switch (off by default).
	 */
	static final List<ShadeOption> PARTS = List.of(
		ShadeOption.toggle(ShadePixelGi.YOUNG_PATHS, CATCH_UP.es, CATCH_UP.en, CATCH_UP.tipEs, CATCH_UP.tipEn, false));

	// ---- Reflections
	static final ShadeOption WATER_MIRROR = toggle("mcopt.shade.ptgi.test.reflections", "Reflejos del agua", "Water reflections",
		"El agua quieta refleja el terreno y el cielo. Coste medio: unos 1 ms sobre agua abierta.",
		"Still water mirrors terrain and sky. Medium cost: about 1 ms over open water.", GiBudget.FEATURE0 + GiBudget.WATER, false);
	static final ShadeOption GLASS_MIRROR = toggle("mcopt.shade.ptgi.test.reflections.glass", "Reflejos del vidrio", "Glass reflections",
		"El vidrio también refleja. Requiere los reflejos del agua. Coste alto: unos 3,4 ms en una sala de cristal, nada sin vidrio a la vista.",
		"Glass mirrors the scene too. Needs Water reflections. High cost: about 3.4 ms in a glass room, nothing with no glass in view.",
		GiBudget.FEATURE0 + GiBudget.GLASS, true);
	static final String[] GLASS_SCALES = new String[] {"1", "2"};
	static final ShadeOption GLASS_SCALE = choice("mcopt.shade.ptgi.test.reflections.glassScale", "Detalle del vidrio", "Glass detail",
		"Medio traza una cuarta parte de los rayos del vidrio, con el reflejo algo más suave: unos 3,4 ms pasan a cerca de 1 ms.",
		"Half traces a quarter of the glass rays, with a slightly softer reflection: about 3.4 ms becomes about 1 ms.",
		GLASS_SCALES, new String[] {"Total", "Medio"}, new String[] {"Full", "Half"}, preset(GiBudget.GLASS_SCALE, GLASS_SCALES, 0));
	static final ShadeOption PLAYER_MIRROR = toggle("mcopt.shade.ptgi.test.reflections.player", "Tu reflejo", "You in reflections",
		"Tu modelo aparece en los reflejos. Requiere los reflejos del agua. Coste bajo: menos de 0,1 ms de CPU.",
		"Your own model shows in reflections. Needs Water reflections. Low cost: under 0.1 ms of CPU.", GiBudget.FEATURE0 + GiBudget.PLAYER, true);
	static final ShadeOption MIRROR_MOBS = ShadeOption.toggle(GiTestKey.MIRROR_MOBS, "Mobs en reflejos", "Mobs in reflections",
		"Los mobs y objetos cercanos aparecen en los reflejos, también los que no ves. Requiere los reflejos del agua y Mobs y objetos. Coste bajo.",
		"Nearby mobs and items show in reflections, also those out of view. Needs Water reflections and Mobs and items. Low cost.", true);
	static final ShadeOption REFLECTIONS = toggle("mcopt.shade.ptgi.reflections", "Metales pulidos", "Polished metals",
		"Traza reflejos en metales muy lisos de un pack labPBR.", "Trace reflections on very smooth metals in a labPBR resource pack.", GiBudget.POLISHED, false);
	static final ShadeOption ROUGH = toggle("mcopt.shade.ptgi.test.roughReflections", "Metales rugosos", "Rough metals",
		"Reflejos borrosos en metales rugosos. Requiere un pack labPBR con mapas especulares. Coste bajo: unos 0,3 ms.",
		"Blurry reflections on rough metals. Needs a labPBR pack with specular maps. Low cost: about 0.3 ms.", GiBudget.FEATURE0 + GiBudget.ROUGH, false);
	static final ShadeOption MATERIALS = toggle("mcopt.shade.ptgi.test.materials", "Materiales integrados", "Built-in materials",
		"Reflejos y superficies luminosas sin pack de recursos: los metales brillan con su color y los hornos encendidos resplandecen. Coste medio: unos 0,35 ms con algunos bloques de metal a la vista, hasta 1,1 ms si llenan la vista.",
		"Reflections and glowing surfaces without a resource pack: metals shine in their own colour, lit furnaces glow. Medium cost: about 0.35 ms with a few metal blocks in view, up to 1.1 ms when they fill it.",
		GiBudget.FEATURE0 + GiBudget.MATERIALS, false);
	static final ShadeOption HIGHLIGHTS = toggle("mcopt.shade.ptgi.test.highlights", "Brillos", "Highlights",
		"Brillos del sol y de las lámparas en bloques pulidos. Coste bajo: un rayo de sombra por cada luz cuyo brillo se ve.",
		"Sun and lamp highlights on polished blocks. Low cost: one shadow ray for each light whose highlight shows.", GiBudget.FEATURE0 + GiBudget.HIGHLIGHTS, false);

	// ---- Lights
	static final ShadeOption BLOCK_LIGHTS = ShadeOption.toggle("mcopt.shade.ptgi.blockLights", "Luces de bloques", "Block lights",
		"Incluye antorchas y bloques emisores en el trazado.", "Trace nearby torches and emissive blocks, including their bounced light.", true);
	static final ShadeOption MOVING_LIGHTS = toggle("mcopt.shade.ptgi.movingLights", "Luces en movimiento", "Held and mob lights",
		"Traza las sombras y los rebotes de luces en las manos y entidades luminosas.",
		"Trace shadows and bounced light from held items and glowing entities.", GiBudget.MOVING, true);
	static final ShadeOption ENTITY_LIGHTS = toggle("mcopt.shade.ptgi.test.entityLights", "Fuego y destellos", "Fire and flashes",
		"Mobs en llamas, objetos luminosos, rayos y explosiones iluminan al momento, sin estela. Coste bajo: de 0,1 a 0,2 ms.",
		"Burning mobs, glowing items, lightning and explosions light the scene at once, without trails. Low cost: 0.1 to 0.2 ms.",
		GiBudget.FEATURE0 + GiBudget.ENTITIES, false);
	static final ShadeOption MANY_LIGHTS = toggle("mcopt.shade.ptgi.test.manyLights", "Muchas luces", "Many lights",
		"Mejor elección de luz en escenas con decenas o cientos de luces. Coste alto: de 1,1 a 1,3 veces el trazado.",
		"Better light choice in scenes with tens to hundreds of lights. High cost: 1.1 to 1.3 times the trace.",
		GiBudget.FEATURE0 + GiBudget.MANY, false);
	static final ShadeOption PAIRED = toggle("mcopt.shade.ptgi.test.pairedBounceLights", "Lámparas sin ruido", "Calmer lamp light",
		"Menos ruido en las paredes iluminadas por lámparas: el segundo rebote muestrea las lámparas como el primero, dentro del trazado.",
		"Less noise on lamp-lit walls: the second bounce samples lamps as the first does, inside the trace.", GiBudget.FEATURE0 + GiBudget.PAIRED, false);
	static final ShadeOption LIGHT_EDITS = ShadeOption.toggle("mcopt.shade.ptgi.test.lightEdits", "Luces rápidas (prueba)", "Lamp changes (test)",
		"Al poner, quitar o encender una lámpara, la luz trazada lo sigue antes. No con MetalFX. Solo actúa en los cuadros que siguen a un cambio de lámpara.",
		"When a lamp is placed, removed or switched, traced light follows sooner. Not with MetalFX. Acts only on the frames after a lamp changes.",
		false);
	static final ShadeOption LAMP_LEVEL = pct("mcopt.shade.ptgi.test.look.falloff.level", "Brillo de lámparas", "Lamp brightness",
		"Al 100% las lámparas tienen la potencia de las del mod; más alto ilumina las salas más lejos de cada lámpara. Sin coste.",
		"At 100% lamps have the mod's lamp power; higher lights rooms further from each lamp. No cost.", 50, 300, 100);
	static final ShadeOption LAMP_REACH = pct(mcopt.metal.shade.light.GiLampReach.KEY, "Alcance de lámparas", "Lamp reach",
		"Las luces colocadas llegan tan lejos como la luz de bloques del mod, con sombras y color trazados. 0% es la caída física. Coste muy bajo.",
		"Placed lights reach as far as the mod's own block light, keeping traced shadows and colour. 0% is the physical falloff. Very low cost.", 0, 100, 0);
	static final ShadeOption LAMP_REACH_BOUNCES = ShadeOption.toggle(mcopt.metal.shade.light.GiLampReach.KEY + ".bounces", "Alcance en rebotes", "Reach in bounces",
		"El alcance de lámparas también aclara la luz rebotada, no solo las superficies que ves: salas más claras. Con Alcance de lámparas por encima de 0%. Coste muy bajo.",
		"Lamp reach also brightens bounced light, not only the surfaces you see: brighter rooms. With Lamp reach above 0%. Very low cost.", false);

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

	// ---- Sky and atmosphere
	static final ShadeOption SHAFTS = toggle("mcopt.shade.ptgi.test.shafts", "Rayos de luz", "Light shafts",
		"Los rayos de sol del mod con sombras trazadas: iguales al aire libre y algo distintos en interiores. Coste medio: traza un volumen de 128 bloques en cada cuadro.",
		"The mod's light shafts with traced shadows: the same outdoors, a little different indoors. Medium cost: traces a 128-block volume every frame.",
		GiBudget.FEATURE0 + GiBudget.SHAFTS, false);
	static final ShadeOption SHAFTS_INDOOR = pct("mcopt.shade.ptgi.test.shafts.indoor", "Rayos en interiores", "Shafts indoors",
		"Cuánto de la neblina de los rayos trazados se ve en interiores; al 100% como al aire libre. Sin coste propio.",
		"How much of the traced shafts' haze shows indoors; at 100% as outdoors. No cost of its own.", 0, 100, 100);
	static final ShadeOption LOOK_CLOUD_SUN = toggle("mcopt.shade.ptgi.test.look.cloudSun", "Sol tras las nubes", "Sun behind clouds",
		"El sol trazado se atenúa tras las nubes, como el sol del mod. Coste bajo: del 7 al 8% del trazado mientras las nubes dan sombra, nada si no.",
		"The traced sun dims behind clouds, as the mod's sun does. Low cost: about 7 to 8% of the trace while clouds cast a shadow, nothing otherwise.",
		GiBudget.FEATURE0 + GiBudget.LOOK_CLOUD_SUN, false);
	static final ShadeOption DIMENSIONS = toggle("mcopt.shade.ptgi.test.dimensions", "Ambiente del Nether", "Nether ambient",
		"El trazado recibe la luz ambiente del Nether, como la del mod. Coste muy bajo.",
		"The trace takes the Nether's ambient light, as the mod's own shading has it. Very low cost.", GiBudget.FEATURE0 + GiBudget.DIMENSIONS, false);

	// ---- Water and translucent (previews in no level)
	static final ShadeOption REFRACTION = toggle(GiTestKey.REFRACTION, "Refracción trazada", "Traced refraction",
		"El fondo se ve desplazado a través del agua y del vidrio, y las sombras bajo el agua siguen al sol refractado. Coste medio: unos 0,8 ms con agua en toda la vista.",
		"The bottom shows bent through water and glass, and shadows under water follow the bent sun. Medium cost: about 0.8 ms with water filling the view.",
		-1, false);
	static final ShadeOption CAUSTICS = toggle(GiTestKey.CAUSTICS, "Cáusticas trazadas", "Traced caustics",
		"Las cáusticas del agua siguen al sol refractado y mueven la luz sin añadirla. Sin coste.",
		"The water's caustics follow the bent sun and move light without adding any. No cost.", -1, false);
	static final ShadeOption TRANSLUCENTS = toggle(ShadePixelGi.TRANSLUCENTS, "Translúcidos iluminados", "Lit translucents",
		"El vidrio de color, el hielo, el agua y las partículas reciben la luz trazada: se oscurecen en la sombra y toman el color de las lámparas. Coste bajo: de 0,2 a 0,4 ms.",
		"Stained glass, ice, water and particles take the traced light: darker in shade, tinted by lamps. Low cost: 0.2 to 0.4 ms.", -1, false);
	static final ShadeOption LEAF_LIGHT = toggle(ShadePixelGi.LEAF_LIGHT, "Luz entre hojas", "Light through leaves",
		"Las hojas dejan pasar parte de la luz, teñida de su color, tanto como indica Luz en hojas: las copas brillan desde abajo. Coste muy bajo: en torno al 1% del trazado donde hay hojas.",
		"Leaves pass some light on, tinted by their colour, as much as Leaf light says: canopies glow from below. Very low cost: about 1% of the trace where there are leaves.",
		-1, false);
	static final ShadeOption GLASS_TINT = toggle(GiGlassTint.KEY, "Tinte total de paneles", "Stained panes tint fully",
		"La luz que cruza los paneles de vidrio de color toma su color con la misma fuerza que a través de un bloque del mismo vidrio. Sin coste.",
		"Light through stained glass panes takes their colour as strongly as through a block of the same glass. No cost.", -1, false);

	// ---- Advanced: matching the mod's look
	static final ShadeOption LOOK_SKY = toggle("mcopt.shade.ptgi.test.look.sky", "Luz del cielo del mod", "Mod's sky light",
		"La luz del cielo trazada es la del sombreado del mod. Sin coste.", "The traced sky light is the mod's own shading's. No cost.",
		GiBudget.FEATURE0 + GiBudget.LOOK_SKY, false);
	static final ShadeOption LOOK_LAMPS = toggle("mcopt.shade.ptgi.test.look.lamps", "Lámparas del mod", "Mod's lamp colours",
		"Las luces colocadas toman el color y el brillo de la luz de colores del mod. Sin coste.",
		"Placed lights take the colour and brightness of the mod's coloured lighting. No cost.", GiBudget.FEATURE0 + GiBudget.LOOK_LAMPS, false);
	static final ShadeOption LOOK_EMITTERS = ShadeOption.toggle("mcopt.shade.ptgi.test.look.emitters", "Caras luminosas", "Mod's glowing faces",
		"Las caras visibles de los bloques que emiten luz conservan el color del mod; la luz que proyectan no cambia. Sin coste.",
		"The visible faces of light-emitting blocks keep the mod's colour; the light they cast is unchanged. No cost.", true);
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
		"Los metales de un pack labPBR reflejan luz sobre otras superficies según su color y rugosidad.",
		"Metals in a labPBR pack reflect light onto other surfaces according to their color and roughness.", GiBudget.CONDUCTORS, true);
	static final ShadeOption MIRROR_POINTS = ShadeOption.toggle("mcopt.shade.ptgi.mirrorPointLights", "Luces en espejos", "Mirrored lamps",
		"Un espejo plano ideal de labPBR puede reflejar antorchas y luces sostenidas sobre otras superficies. Añade hasta dos rayos de sombra por rebote muestreado.",
		"An ideal flat labPBR mirror can reflect nearby torches and held lights onto other surfaces. Adds up to two shadow rays per sampled bounce.", false);
	static final ShadeOption PLAYER_LIGHTS = ShadeOption.toggle("mcopt.shade.ptgi.test.reflections.playerLights", "Tu reflejo iluminado", "Your lit reflection",
		"Las luces de bloques iluminan tu modelo reflejado. Requiere Tu reflejo. Solo actúa donde se ve tu reflejo.",
		"Block lights light your reflected model. Needs You in reflections. Acts only where your reflection shows.", true);
	static final ShadeOption DENOISE = ShadeOption.toggle("mcopt.shade.ptgi.denoise", "Reducción de ruido", "Denoise",
		"Reconstruye la luz difusa con MetalFX o con el filtro temporal de Metal.", "Reconstruct diffuse lighting with MetalFX or the Metal temporal filter.", true);
	static final ShadeOption METALFX_ENERGY = ShadeOption.toggle(ShadePixelGi.METALFX_ENERGY, "Brillo de MetalFX", "MetalFX brightness",
		"Devuelve la luz que pierde el filtro MetalFX, sobre todo en las salas iluminadas por lámparas. Solo con el filtro MetalFX. Coste muy bajo: unos 0,1 ms.",
		"Gives back the light the MetalFX denoiser drops, most of all in lamp-lit rooms. MetalFX denoiser only. Very low cost: about 0.1 ms.", true);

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
		"Para comparar: la luz trazada de la lava conserva su color o toma el de una antorcha. Con Lámparas del mod. Sin coste.",
		"For comparison: traced lava light keeps its own colour or takes a torch's. With Mod's lamp colours. No cost.",
		new String[] {"own", "torch"}, new String[] {"Propio", "Antorcha"}, new String[] {"Own", "Torch"}, () -> 0);
	static final ShadeOption REFERENCE_BOUNCES = num("mcopt.shade.ptgi.test.reference.bounces", "Rebotes de referencia", "Reference bounces",
		"Rebotes que traza la imagen de referencia (su tecla); 0 traza los del juego. Sin coste fuera de ella.",
		"Bounces the reference image (its key) traces; 0 traces the ones in play. No cost outside it.", 0, 8, () -> 0, 1, "");

	// ---- the main page, in the order a player looks: one entry a line (array initializers take a trailing comma), so a new
	// entry is one added line. A String[] is a section header; ShadeGiPage.Row marks the rows that are not plain options.
	static final Object[] TOP = {
		PATH_TRACING,
		ShadeGiPage.Row.PRESET,
		BUDGET,
		BUDGET_FPS,
		ShadeGiPage.Row.BACK_TO_PRESET,
	};
	static final Object[] QUALITY = {
		h("Calidad", "Quality"),
		SCALE,
		BOUNCE_SCALE,
		BOUNCES,
		PIXEL_SAMPLES,
		BOUNCE_REUSE,
		RANGE,
		DISTANT,
		FAR_RANGE,
		EDGE_FADE,
		DENOISER,
		YOUNG_CLAMP,
		CATCH_UP_ROW,
		LIGHT_CACHE,
	};
	static final Object[] REFLECTION = {
		h("Reflejos", "Reflections"),
		WATER_MIRROR,
		GLASS_MIRROR,
		GLASS_SCALE,
		PLAYER_MIRROR,
		MIRROR_MOBS,
		REFLECTIONS,
		ROUGH,
		MATERIALS,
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
	};
	static final Object[] SKY = {
		h("Cielo y atmósfera", "Sky and atmosphere"),
		SHAFTS,
		SHAFTS_INDOOR,
		LOOK_CLOUD_SUN,
		DIMENSIONS,
	};
	/**
	 * Water and translucent surfaces: refraction and caustics (mcopt.shade.ptgi.test.refraction, .caustics), traced light on
	 * translucent surfaces and particles and through leaves (.translucents, .leafLight). Previews in no level: define each
	 * ShadeOption above with toggle(..., -1, false) or ShadeOption.toggle(...) and add it here, one a line. The header shows once it has one.
	 */
	static final Object[] WATER = {
		h("Agua y translúcidos", "Water and translucent"),
		REFRACTION,
		CAUSTICS,
		TRANSLUCENTS,
		LEAF_LIGHT,
		GLASS_TINT,
	};
	static final Object[] MAIN_END = {
		ShadeGiPage.Row.ADVANCED,
	};

	/**
	 * Developer aids, on the Advanced page only with -Dmcopt.shade.ptgi.dev=true (ShadeExperimental.PTGI_DEV): the trials still
	 * being compared (their test mark stays) and the views a player has no use for. Their properties keep working when set.
	 */
	static final Object[] DEVELOPER = {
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
		"Ajustes finos: igualar el aspecto del mod, los métodos de los caminos de luz y los tiempos de GPU. Los valores por defecto sirven para la mayoría.",
		"Fine-tuning: matching the mod's look, light path methods and GPU timings. The defaults suit most players.", advanced());

	private static List<Object> advanced() {
		List<Object> items = new ArrayList<>(List.of(
			h("Aspecto del mod", "The mod's look"),
			LOOK_SKY,
			LOOK_LAMPS,
			LOOK_EMITTERS,
			SKY_BLEND,
			STRENGTH,
			MIRROR_STRENGTH,
			h("Caminos de luz", "Light paths"),
			DEEP_BOUNCES,
			EMITTER_PATHS,
			SECONDARY_PATHS,
			CONDUCTORS,
			MIRROR_POINTS,
			PLAYER_LIGHTS,
			DENOISE,
			METALFX_ENERGY));
		// Without the developer switch only the timings stay: GPU times are a player's question too, as F3 is.
		items.addAll(ShadeExperimental.PTGI_DEV ? List.of(DEVELOPER) : List.<Object>of(h("Tiempos", "Timings"), SHOW_TIMINGS));
		return items;
	}

	/** The main page's entries in order (ShadeGiPage lays them out). */
	static List<Object> main() {
		List<Object> out = new ArrayList<>();
		for (Object[] section : new Object[][] {TOP, QUALITY, REFLECTION, LIGHTS, SHADOWS, SKY, WATER, MAIN_END})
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
		PAGE = page("Iluminación trazada", "Path-traced lighting",
			"Experimental: luz indirecta trazada por hardware. Actívala aquí o con su tecla (K).",
			"Experimental: hardware path-traced bounced light. Turn it on here or with its key (K).", items);
	}

	private ShadeGiOptions() {
	}
}
