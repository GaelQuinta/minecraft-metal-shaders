// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import static mcopt.metal.shade.ShadeOption.choice;
import static mcopt.metal.shade.ShadeOption.num;
import static mcopt.metal.shade.ShadeOption.pct;
import static mcopt.metal.shade.ShadeOption.toggle;

import java.util.ArrayList;
import java.util.List;

/**
 * Path-traced global illumination's settings: a page of its own, reached from the settings screen's "Experimental" section
 * and only once {@link ShadeExperimental#PTGI} is on (ShadeExperimentalToggle). Not in ShadeOptions.PAGES: with the
 * experimental switch off this class is never loaded.
 */
final class ShadeGiOptions {
	static final ShadeOption PATH_TRACING = toggle(ShadePathGi.KEY, "Iluminación trazada", "Path-traced lighting",
		"Traza luz indirecta en los bloques cercanos del mundo principal, del Nether y del End. Requiere HDR, iluminación mejorada y un Mac M3 o posterior.",
		"Trace bounced light on nearby terrain in the Overworld, Nether and End. Requires HDR, Improved lighting and an M3 or later Mac.", false);

	static final ShadeOption RANGE = choice("mcopt.shade.ptgi.range", "Anchura de la escena", "Traced scene width",
		"Anchura del volumen alrededor de la cámara. Un volumen mayor incluye más oclusores y emisores.",
		"Width of the world-space region around the camera. Larger regions include more occluders and light sources.",
		new String[] {"32", "64", "96"}, new String[] {"32 bloques", "64 bloques", "96 bloques"}, new String[] {"32 blocks", "64 blocks", "96 blocks"}, () -> 1);
	static final ShadeOption DISTANT = toggle(ShadeFarGi.OPTION, "Luz indirecta en terreno distante", "Distant terrain lighting",
		"Extiende la luz rebotada a las superficies del terreno cargado del mundo principal, hasta unos 192 bloques de la cámara.",
		"Extend bounced light to the surface of loaded Overworld terrain up to about 192 blocks from the camera.", false);
	static final ShadeOption SCALE = choice("mcopt.shade.ptgi.scale", "Resolución de los rayos", "Ray-tracing resolution",
		"Fracción de la resolución 3D por eje. Auto elige entre el 25% y el 50% con un objetivo de 500 000 píxeles trazados.",
		"Fraction of the world render size on each axis. Auto chooses between 25% and 50% with a target of 500,000 traced pixels.",
		new String[] {"auto", "25", "33", "40", "50", "100"}, new String[] {"Auto", "25%", "33%", "40%", "50%", "100%"},
		new String[] {"Auto", "25%", "33%", "40%", "50%", "100%"}, () -> 0);
	static final ShadeOption BOUNCES = num("mcopt.shade.ptgi.bounces", "Rebotes difusos", "Diffuse bounces",
		"Número máximo de rebotes de luz.", "Maximum number of surface bounces along a light path.", 1, 8, () -> 2, 1, "");
	static final ShadeOption DEEP_BOUNCES = toggle(ShadePathGi.DEEP_BOUNCES, "Rebotes profundos de luces fijas", "Deep bounces for placed lights",
		"Reutiliza luz difusa de bloques emisores en interiores estáticos con hasta ocho rebotes. Aumenta el tiempo de GPU y tarda varios cuadros en estabilizarse.",
		"Reuse diffuse light from placed emitters for up to eight bounces in static interiors. Uses extra GPU time and takes several frames to settle.", false);
	static final ShadeOption PIXEL_SAMPLES = num("mcopt.shade.ptgi.pixelSamples", "Rayos por píxel", "Rays per pixel",
		"Más rayos reducen el ruido y aumentan el tiempo de GPU.", "More paths per traced pixel reduce noise and increase GPU time.", 4, 32, () -> 4, 4, "");
	static final ShadeOption DENOISE = toggle("mcopt.shade.ptgi.denoise", "Reducción de ruido", "Denoise traced lighting",
		"Reconstruye la luz difusa con MetalFX o con el filtro temporal de Metal.", "Reconstruct diffuse lighting with MetalFX or the Metal temporal filter.", true);
	static final ShadeOption DENOISER = choice("mcopt.shade.ptgi.denoiser", "Filtro de ruido", "Denoising method",
		"Automático usa MetalFX cuando está disponible. El filtro temporal de Metal es más rápido y trata el ruido y el detalle de otra manera.",
		"Automatic uses MetalFX when available. Metal compute uses a faster temporal filter with different noise and detail handling.",
		new String[] {"auto", "compute"}, new String[] {"Automático", "Cómputo Metal"}, new String[] {"Automatic", "Metal compute"}, () -> 0);
	static final ShadeOption BLOCK_LIGHTS = toggle("mcopt.shade.ptgi.blockLights", "Luces de bloques trazadas", "Traced block lights",
		"Incluye antorchas y bloques emisores en el trazado.", "Trace nearby torches and emissive blocks, including their bounced light.", true);
	static final ShadeOption EMITTER_PATHS = num("mcopt.shade.ptgi.emitterPaths", "Muestras desde los emisores", "Emitter path samples",
		"Conecta trayectorias desde las antorchas y caras emisoras para reducir el ruido de sus rebotes. Cero desactiva esta técnica.",
		"Connect paths launched by torches and glowing block faces to reduce noise in their bounced light. Zero disables this sampling method.", 0, 8, () -> 0, 1, "");
	static final ShadeOption SECONDARY_PATHS = toggle("mcopt.shade.ptgi.secondaryEmitterPaths", "Conexiones en el segundo rebote", "Secondary light connections",
		"Conecta el primer rebote difuso con las luces de bloques muestreadas y las superficies iluminadas por ventanas. Requiere dos rebotes y puede añadir un rayo de visibilidad por tipo de fuente activo.",
		"Connect the first diffuse bounce to sampled block lights and sunlit surfaces under windows. Requires two bounces and can add one visibility ray for each active source type.", false);
	static final ShadeOption CONDUCTORS = toggle("mcopt.shade.ptgi.conductors", "Rebotes en superficies metálicas", "Metallic light bounces",
		"Los metales de un pack labPBR reflejan luz sobre otras superficies según su color y rugosidad.",
		"Metals in a labPBR pack reflect light onto other surfaces according to their color and roughness.", true);
	static final ShadeOption MIRROR_POINTS = toggle("mcopt.shade.ptgi.mirrorPointLights", "Luces puntuales reflejadas", "Mirror-reflected point lights",
		"Un espejo plano ideal de labPBR puede reflejar antorchas y luces sostenidas sobre otras superficies. Añade hasta dos rayos de sombra por rebote muestreado.",
		"An ideal flat labPBR mirror can reflect nearby torches and held lights onto other surfaces. Adds up to two shadow rays per sampled bounce.", false);
	static final ShadeOption REFLECTIONS = toggle("mcopt.shade.ptgi.reflections", "Reflejos de metal pulido", "Polished metal reflections",
		"Traza reflejos en metales muy lisos de un pack labPBR.", "Trace reflections on very smooth metals in a labPBR resource pack.", false);
	static final ShadeOption PLANTS = toggle(ShadeGiArchitecture.PLANT_KEY, "Trazar hierba y flores", "Trace grass and flowers",
		"La hierba y las flores reciben luz rebotada y proyectan sombras según su textura, incluso al moverse. Aumenta el tiempo de GPU en prados densos.",
		"Grass and flowers receive bounced light and cast shadows through their moving cutout textures. Dense meadows use extra GPU time.", false);
	static final ShadeOption ENTITIES = toggle(ShadeEntityGeometry.KEY, "Modelos en los rayos", "Trace entity models",
		"Incluye los modelos y las texturas de las entidades cercanas en sombras, rebotes y reflejos. Aumenta el tiempo de GPU.",
		"Include nearby entity models and their skins in ray-traced shadows, bounced light and reflections. Increases GPU time.", false);
	static final ShadeOption MOVING_LIGHTS = toggle("mcopt.shade.ptgi.movingLights", "Luces móviles trazadas", "Traced moving lights",
		"Traza las sombras y los rebotes de luces en las manos y entidades luminosas.",
		"Trace shadows and bounced light from held items and glowing entities.", true);
	static final ShadeOption SHOW_TIMINGS = toggle(ShadeGiTimings.HUD, "Mostrar tiempos del trazado", "Show path-tracing timings",
		"Muestra arriba a la izquierda el tiempo de GPU del trazado, del filtro de ruido y de la escena, como en F3. Medirlo cuesta muy poco y solo se mide mientras se muestra.",
		"Show the GPU time of tracing, denoising and scene upkeep in the top left corner, as F3 does. Measuring costs very little and only happens while it is shown.", false);

	static final ShadeOptions.Page PAGE = page("Iluminación trazada", "Path-traced lighting",
		"Experimental: luz indirecta trazada por hardware. Actívala aquí o con su tecla (K).",
		"Experimental: hardware path-traced bounced light. Turn it on here or with its key (K).", new ArrayList<>(List.of(
			PATH_TRACING,
			RANGE,
			DISTANT,
			SCALE,
			BOUNCES,
			DEEP_BOUNCES,
			PIXEL_SAMPLES,
			DENOISE,
			DENOISER,
			BLOCK_LIGHTS,
			EMITTER_PATHS,
			SECONDARY_PATHS,
			CONDUCTORS,
			MIRROR_POINTS,
			REFLECTIONS,
			PLANTS,
			ENTITIES,
			MOVING_LIGHTS,
			pct("mcopt.shade.ptgi.strength", "Intensidad del rebote", "Traced bounce strength",
				"Al 100% se usa la energía del rebote calculada.", "At 100%, use the calculated bounce energy.", 0, 400, 100),
			choice("mcopt.shade.ptgi.view", "Vista de iluminación", "Traced lighting view",
				"Aísla la luz indirecta, la cobertura o los rayos sin filtrar.", "Inspect indirect light, traced coverage, or unfiltered rays.",
				new String[] {"scene", "indirect", "coverage", "raw"}, new String[] {"Escena", "Indirecta", "Cobertura", "Sin filtro"},
				new String[] {"Scene", "Indirect only", "Coverage", "Raw rays"}, () -> 0),
			SHOW_TIMINGS)));

	/** A page, built through a method of the name tools/lang/check.py reads a page's texts by. */
	private static ShadeOptions.Page page(String es, String en, String tipEs, String tipEn, List<Object> items) {
		return new ShadeOptions.Page(es, en, tipEs, tipEn, items);
	}

	private ShadeGiOptions() {
	}
}
