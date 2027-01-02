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

import static mcopt.metal.shade.ShadeOption.choice;
import static mcopt.metal.shade.ShadeOption.custom;
import static mcopt.metal.shade.ShadeOption.num;
import static mcopt.metal.shade.ShadeOption.pct;
import static mcopt.metal.shade.ShadeOption.pctInt;
import static mcopt.metal.shade.ShadeOption.pctOf;
import static mcopt.metal.shade.ShadeOption.tier;
import static mcopt.metal.shade.ShadeOption.toggle;

import java.util.ArrayList;
import java.util.List;
import mcopt.metal.shade.dh.ShadeDh;
import mcopt.metal.shade.fog.FogDefaults;

/**
 * (1.1, Gael: "deja la configuración totalmente abierta, como los otros shaderpacks") Every setting of the shader settings
 * screen, by page: the look (light, shadows, colour, atmosphere, god rays, clouds, night sky, water, weather, Nether and End) and
 * performance. Live values preview immediately. onApply() batches expensive changes and restart() marks startup flags. The keys and what they do
 * are in work/notes/v11-2026-10-13/SPEC.md; the defaults here must be the modules' own (preset-dependent ones by tier()).
 */
public final class ShadeOptions {
	/** A page: its title and its items, in order (a String[] {es, en} is a section header, a ShadeOption a setting). */
	public record Page(String es, String en, String tipEs, String tipEn, List<Object> items) {
		public String title() {
			return ShadeLang.t(this.es, this.en);
		}

		public List<ShadeOption> options() {
			List<ShadeOption> out = new ArrayList<>();
			for (Object o : this.items) if (o instanceof ShadeOption s) out.add(s);
			return out;
		}
	}

	private static final String U = "mcopt.shade.user.";
	private static final String[] ON = {"Sí", "On"};

	/** The quality preset (on Apply) and the style: on the main page. */
	public static final ShadeOption PRESET = choice("mcopt.shade.preset", "Preset", "Preset",
		"Cuánto trabaja la GPU: resolución interna, sombras, nubes, reflejos y rayos de sol.",
		"How hard the GPU works: internal resolution, shadows, clouds, reflections and god rays.",
		new String[] {"performance", "balanced", "quality", "ultra"}, new String[] {"Rendimiento", "Balanceado", "Calidad", "Ultra"},
		new String[] {"Performance", "Balanced", "Quality", "Ultra"}, () -> Shade.TIER).onApply();
	public static final ShadeOption STYLE = choice("mcopt.shade.look", "Estilo", "Style",
		"Épico: colores intensos. Cuento: más suave y cálido. Natural: más realista. Fantasía: luz dorada, sombras violetas y neblina en los valles. Realista: la luz y los materiales de una foto; mejor con un paquete de recursos labPBR.",
		"Epic: rich colours. Storybook: softer and warmer. Natural: more realistic. Fantasy: golden light, violet shade and mist in the valleys. Realistic: a photograph's light and materials; best with a labPBR resource pack.",
		new String[] {"epic", "storybook", "natural", "fantasy", "realistic"}, new String[] {"Épico", "Cuento", "Natural", "Fantasía", "Realista"},
		new String[] {"Epic", "Storybook", "Natural", "Fantasy", "Realistic"}, () -> 0);
	/** (1.2.9 look pass) The atmosphere: the new one (Look2) or 1.2.8's. Live. */
	public static final ShadeOption ATMOSPHERE = choice(Look2.KEY, "Atmósfera", "Atmosphere",
		"Nueva: luz dorada de tarde, sombras más profundas, atardeceres más oscuros y nubes más altas. Clásica: el look de la 1.2.8.",
		"New: golden afternoon light, deeper shade, darker evenings and higher clouds. Classic: the 1.2.8 look.",
		new String[] {"true", "false"}, new String[] {"Nueva", "Clásica (1.2.8)"}, new String[] {"New", "Classic (1.2.8)"}, () -> 0);

	static final ShadeOption DH_PRESET = choice(ShadeDh.PRESET, "Preset de DH", "DH preset",
		"Elige Personalizado para ajustar por separado la distancia y el detalle. Los de DH usa los valores de Distant Horizons.",
		"Choose Custom to adjust distance and detail separately. DH's own uses your Distant Horizons settings.",
		new String[] {"dh", "performance", "balanced", "quality", "ultra", "custom"},
		new String[] {"Los de DH", "Rendimiento", "Balanceado", "Calidad", "Ultra", "Personalizado"},
		new String[] {"DH's own", "Performance", "Balanced", "Quality", "Ultra", "Custom"}, () -> 2);
	static final List<ShadeOption> DH_CUSTOM = List.of(
		num(ShadeDh.DISTANCE, "Distancia de DH", "DH distance",
			"Radio del terreno lejano en chunks. La distancia normal de Minecraft se mantiene.",
			"Radius of distant terrain in chunks. Minecraft's normal render distance stays the same.",
			ShadeDh.MIN_DISTANCE, ShadeDh.MAX_DISTANCE, () -> ShadeDh.DEFAULT_DISTANCE, 1, " chunks"),
		choice(ShadeDh.HORIZONTAL, "Calidad horizontal", "Horizontal quality",
			"Cuánto se conserva el detalle al alejarse. Los valores altos usan más memoria y GPU.",
			"How far detail extends before it drops. Higher settings use more memory and GPU time.",
			new String[] {"lowest", "low", "medium", "high", "extreme"},
			new String[] {"Mínima", "Baja", "Media", "Alta", "Extrema"},
			new String[] {"Lowest", "Low", "Medium", "High", "Extreme"}, () -> 2),
		choice(ShadeDh.VERTICAL, "Calidad vertical", "Vertical quality",
			"Detalle de cuevas, salientes e islas flotantes. Los valores altos usan más memoria y GPU.",
			"Detail in caves, overhangs and floating islands. Higher settings use more memory and GPU time.",
			new String[] {"height_map", "low", "medium", "high", "very_high", "extreme", "pixel_art"},
			new String[] {"Mapa de alturas", "Baja", "Media", "Alta", "Muy alta", "Extrema", "Pixel art"},
			new String[] {"Height map", "Low", "Medium", "High", "Very high", "Extreme", "Pixel art"}, () -> 2),
		choice(ShadeDh.RESOLUTION, "Resolución máxima de DH", "Max DH resolution",
			"Tamaño mínimo de una celda del terreno lejano. Las celdas pequeñas muestran más detalle.",
			"Smallest width of a distant terrain cell. Smaller cells show more detail.",
			new String[] {"chunk", "half_chunk", "four_blocks", "two_blocks", "block"},
			new String[] {"16 bloques", "8 bloques", "4 bloques", "2 bloques", "1 bloque"},
			new String[] {"16 blocks", "8 blocks", "4 blocks", "2 blocks", "1 block"}, () -> 4));

	/** The border between the game's chunks and DH's terrain (ShadeLook.dhFlags, read every frame: they switch at once). */
	static final List<ShadeOption> DH_EDGE = List.of(
		toggle("mcopt.shade.dh.grass", "Pasto lejano", "Distant grass",
			"Da a la hierba de DH la luz del pasto, para que no se vea más clara y lisa que la de los chunks cercanos.",
			"Gives DH's grass the light of real grass, so it doesn't look paler and flatter than in nearby chunks.", true),
		toggle("mcopt.shade.dh.glow", "Brillo lejano", "Distant glow",
			"La piedra luminosa, los hongos luminosos, las linternas del mar y otras lámparas también brillan a lo lejos, con sus propios colores. Necesita Distant Horizons 3.5.",
			"Glowstone, shroomlights, sea lanterns and other lamps glow in the distance too, in their own colours. Needs Distant Horizons 3.5.", true),
		toggle("mcopt.shade.dh.absorption", "Profundidad lejana", "Distant water depth",
			"El agua de DH se oscurece según la profundidad real de su fondo, como el agua cercana.",
			"DH's water darkens with the real depth of its bed, like nearby water.", true),
		toggle("mcopt.shade.dh.shore", "Borde del agua cercana", "Near water's edge",
			"Donde el agua cercana no muestra su fondo, en los últimos chunks, usa el agua de DH.",
			"Where nearby water shows no bed, in the last chunks, DH's water is used instead.", true));

	private static final ShadeOption ENTITY_PBR = toggle("mcopt.shade.entityPbr", "PBR en mobs y objetos", "PBR on mobs and items",
		"Relieve, brillo y emisivos del pack en criaturas, objetos y la mano.",
		"The pack's normal, specular and emissive maps on mobs, items and the hand.", false).restart();
	private static final ShadeOption ENTITY_EMISSION = pct("mcopt.shade.entityPbr.emission", "Emisión en criaturas", "Mob emission",
		"Brillo de los píxeles emisivos del pack en criaturas. 0 si otro mod ya dibuja los ojos.",
		"Glow of the pack's emissive pixels on mobs. 0 if another mod already draws the eyes.", 0, 200, 100);
	private static final ShadeOption EYE_BRIGHTNESS = pct("mcopt.shade.entityPbr.eyes", "Brillo de ojos", "Eye brightness",
		"Brillo de los ojos y capas de energía. 100 = como el juego.",
		"Brightness of eye and energy layers. 100 = as the game draws them.", 100, 800, 250).restart();

	public static final List<Page> PAGES = new ArrayList<>();

	private static Page page(String es, String en, String tipEs, String tipEn, Object... items) {
		Page p = new Page(es, en, tipEs, tipEn, new ArrayList<>(List.of(items)));
		PAGES.add(p);
		return p;
	}

	private static String[] h(String es, String en) {
		return new String[] {es, en};
	}

	/**
	 * One of the fog module's knobs, as the settings screen shows it: the positions, the default and the way the value is
	 * written all come from {@link FogDefaults}, so the menu and the shader read the same numbers.
	 *
	 * <p>Before this the page repeated every default as a literal (0.13, 0.72, 22...), which is a second copy of each number:
	 * the menu could show one value while the shader used another, and nothing would say so. Now there is one copy, and the
	 * regression check (FogModeCheck) re-derives the menu's positions from it.
	 *
	 * @param name the key's short name ("sigma"); the full key is mcopt.shade.fog.<name>
	 */
	private static ShadeOption fogSlider(String name, String es, String en, String tipEs, String tipEn) {
		FogDefaults.Slider s = FogDefaults.slider(name);
		if (s == null) throw new IllegalArgumentException("no fog slider for " + name);
		return custom(FogDefaults.PREFIX + name, es, en, tipEs, tipEn, s.posMin(), s.posMax(), s::defaultPos,
			p -> ShadeOption.fmt(s.valueAt(p)),
			v -> ShadeOption.roundOr((ShadeOption.parse(v, Float.NaN) - s.offset()) / s.scale()),
			p -> switch (s.show()) {
				case PERCENT -> p + "%";
				case VALUE -> ShadeOption.fmt(s.valueAt(p)) + (ShadeOption.BLOCKS.equals(s.unit()) ? ShadeLang.t(" bloques", " blocks") : s.unit());
				case Y -> "y " + p;
			});
	}

	static {
		page("Iluminación", "Lighting", "Sol, luna, cielo, antorchas, cuevas y luces en la mano.", "Sun, moon, sky, torches, caves and held lights.",
			h("Modo", "Mode"),
			choice(ShadeLighting.KEY, "Modo de iluminación", "Lighting mode",
				"Actual: la iluminación original. Natural: más contraste entre exteriores e interiores y adaptación más gradual. Cambia al instante; requiere iluminación mejorada.",
				"Current keeps the original lighting. Natural adds daylight/interior contrast and gentler dark adaptation. Switch live; requires Improved lighting. Independent of Style.",
				new String[] {"current", "natural"}, new String[] {"Actual", "Natural"}, new String[] {"Current", "Natural"}, () -> 0),
			pctOf(ShadeLighting.STRENGTH, "Intensidad natural", "Natural strength",
				"En modo Natural: 0% = Actual, 50% = Natural original, 100% = más contraste entre exteriores e interiores. Se aplica al instante.",
				"In Natural mode: 0% = Current, 50% = the original Natural look, 100% = stronger daylight/interior contrast. Adjust live.",
				0, 100, () -> 50, 2f),
			h("Sol y cielo", "Sun and sky"),
			pct(U + "sunLight", "Luz del sol", "Sunlight", "Qué tan fuerte ilumina el sol.", "How strong the sunlight is.", 20, 300, 100),
			pct(U + "moonLight", "Luz de la luna", "Moonlight", "Qué tan fuerte ilumina la luna.", "How strong the moonlight is.", 20, 400, 100),
			pct(U + "skyLight", "Luz del cielo", "Skylight", "La luz azul del cielo que llena las sombras.", "The sky's blue light that fills the shadows.", 20, 300, 100),
			pct(U + "bounce", "Luz rebotada", "Bounce light", "La luz cálida que rebota del suelo y las paredes hacia las sombras.",
				"The warm light the sunlit ground and walls bounce into the shadows.", 0, 400, 100),
			pct(U + "sunColor", "Color del sol", "Sunlight colour", "Qué tan intenso es el color de la luz (dorado al atardecer).",
				"How deep the light's colour is (gold at sunset).", 50, 160, 100),
			num(U + "nightEv", "Brillo de noche", "Night brightness", "Más o menos luz de noche, en pasos de exposición.", "More or less light at night, in exposure steps.",
				-20, 30, () -> 0, 10, " EV"),
			pct(U + "darkAdapt", "Adaptación nocturna", "Night adaptation",
				"Cuánto se adapta el ojo cuando la noche se oscurece más que su luna: al anochecer y al amanecer, bajo las nubes, con lluvia y tormenta. 0 = tan oscuro como antes.",
				"How far the eye adapts when the night gets darker than its moon: at dusk and dawn, under clouds, in rain and storms. 0 = as dark as before.", 0, 200, 100),
			toggle("mcopt.shade.light2", "Iluminación mejorada", "Improved lighting", "Luz rebotada cálida, antorchas más suaves y cuevas frías. No = la luz de la versión 1.0 temprana.",
				"Warm bounce light, softer torches and cool caves. Off = the early lighting model.", true),
			toggle("mcopt.shade.ao", "Oclusión ambiental", "Ambient occlusion",
				"Oscurece la luz ambiental en las esquinas de los bloques cercanos. Requiere iluminación mejorada y se desactiva con el trazado de caminos.",
				"Darkens ambient light in nearby block corners. Requires Improved lighting. Off during path tracing.", false),
			pct("mcopt.shade.ao.strength", "Intensidad de oclusión", "AO strength",
				"Cuánto se oscurecen las esquinas. No cambia la luz directa del sol.",
				"How much corners darken. Direct sunlight stays the same.", 0, 200, 100),
			pct("mcopt.shade.ao.blockLight", "AO en luz de bloques", "Block light occlusion",
				"Parte de la luz de antorchas y otros bloques que se oscurece en las esquinas.",
				"How much light from torches and other blocks darkens in corners.", 0, 100, 50),
			toggle("mcopt.shade.ao.specular", "AO en reflejos", "Specular occlusion",
				"Atenúa los reflejos del entorno en rincones. Requiere oclusión ambiental y materiales PBR.",
				"Darkens environment reflections in corners. Requires Ambient occlusion and PBR materials.", false),
			choice("mcopt.shade.ao.quality", "Calidad de oclusión", "AO quality",
				"Baja cuesta menos tiempo de GPU. Alta toma más muestras y reduce el ruido en movimiento.",
				"Low uses less GPU time. High takes more samples and reduces noise in motion.",
				new String[] {"low", "normal", "high"}, new String[] {"Baja", "Normal", "Alta"}, new String[] {"Low", "Normal", "High"}, () -> 1),
			toggle("mcopt.shade.ssgi", "Luz rebotada en pantalla", "Screen-space bounce",
				"Los bloques cercanos reflejan su color sobre otros bloques visibles. Requiere iluminación mejorada y se desactiva con el trazado de caminos.",
				"Nearby blocks reflect their colour onto other visible blocks. Requires Improved lighting. Off during path tracing.", false),
			toggle("mcopt.shade.ao.contact", "Sombras de contacto", "Contact shadows",
				"Sombras del sol pequeñas y definidas al pie de la hierba, las flores y los raíles. Requiere la oclusión ambiental o la luz rebotada en pantalla.",
				"Small, crisp sun shadows at the feet of grass, flowers and rails. Requires Ambient occlusion or Screen-space bounce.", false),
			pct("mcopt.shade.ssgi.strength", "Intensidad del rebote", "Bounce light strength",
				"Cuánta luz de los bloques visibles llega a sus vecinos.",
				"How much light from visible blocks reaches their neighbours.", 0, 200, 100),
			choice("mcopt.shade.ssgi.quality", "Calidad del rebote", "Bounce quality",
				"Baja usa un rayo adicional. Normal usa dos y da un color más estable.",
				"Low traces one extra ray. Normal traces two for steadier colour.",
				new String[] {"low", "normal"}, new String[] {"Baja", "Normal"}, new String[] {"Low", "Normal"}, () -> 1),
			h("Antorchas y cuevas", "Torches and caves"),
			pct(ShadeLook.CAVE_LOOK_KEY, "Aspecto de cuevas", "Cave look",
				"En zonas sin luz del cielo, mejora el contraste, amplía la luz de antorchas y reduce la neblina.",
				"In areas with little skylight, adds contrast, widens torch pools and reduces haze.", 0, 100, 0),
			pct(U + "torch", "Luz de antorchas", "Torch light", "Qué tan fuerte iluminan antorchas, linternas, lava y fuego.",
				"How strong torches, lanterns, lava and fire light things.", 0, 300, 100),
			pct(ShadeLook.CAVE_GLOW_KEY, "Bloques de brillo tenue", "Weak glowing blocks",
				"Luz de fuentes débiles como los líquenes luminosos y las bayas luminosas. Al 0 % conserva un brillo parecido al de Minecraft. Requiere Aspecto de cuevas.",
				"Light from weak sources such as glow lichen and glow berries. At 0%, keeps a vanilla-like minimum. Requires Cave look.", 0, 200, 100),
			custom(U + "torchKelvin", "Tono antorchas", "Torch colour", "Natural: el naranja de siempre. Menos grados: más rojo. Más grados: más blanco.",
				"Natural: the usual orange. Fewer kelvin: redder. More kelvin: whiter.", 0, 47, () -> 0, p -> p == 0 ? "0" : Integer.toString(1700 + p * 100),
				v -> {
					float k = ShadeOption.parse(v, Float.NaN);
					return Float.isNaN(k) ? Integer.MIN_VALUE : k < 1000f ? 0 : Math.round((k - 1700f) / 100f);
				}, p -> p == 0 ? ShadeLang.t("Natural", "Natural") : (1700 + p * 100) + " K"),
			pct(ShadePbr.ORE_GLOW_KEY, "Brillo de minerales", "Glowing ores",
				"Los minerales emiten luz en su color e iluminan suavemente las paredes cercanas. 0 % desactiva el efecto. Requiere HDR.",
				"Ores emit light in their mineral colours and softly light nearby cave surfaces. 0% turns the effect off. Requires HDR.", 0, 200, 0),
			choice(ShadePbr.ORE_GLOW_STYLE_KEY, "Estilo de minerales", "Ore glow style",
				"Vetas: brillan las vetas del mineral y rebotan luz. Luz suave: conserva la textura original e irradia luz de color suave.",
				"Veins: mineral veins glow and cast coloured bounce light. Soft light: keeps the original texture and casts a subtle coloured glow.",
				new String[] {"veins", "soft"}, new String[] {"Vetas", "Luz suave"}, new String[] {"Veins", "Soft light"}, () -> 0),
			pct(U + "caveLight", "Luz en cuevas", "Cave light", "La luz que tiene un lugar sin cielo ni antorchas.",
				"The light a place gets with no sky and no torches.", 0, 600, 100),
			pctOf("mcopt.shade.caveFog", "Aire de cuevas", "Cave air glow", "Qué tanto brilla el aire dentro de las cuevas.", "How much the air inside caves glows.",
				0, 300, () -> 22, 1f),
			toggle("mcopt.shade.caveAir", "Aire de cueva oscuro", "Dark cave air", "Dentro de las cuevas, la neblina no brilla con la luz del cielo.",
				"Inside caves the haze doesn't glow with the sky's light.", true),
			h("Destellos de gemas", "Gem sparkles"),
			toggle(ShadePbr.GEM_SPARKLES_KEY, "Destellos de gemas", "Gem sparkles", "Destellos intermitentes sobre gemas iluminadas. Requiere HDR.",
				"Twinkling highlights on lit gems. Requires HDR.", false),
			pct(ShadePbr.ORE_SPARKLE_KEY, "Intensidad", "Strength", "Qué tan brillantes son los destellos.", "How bright the sparkles are.",
				0, 200, ShadePbr.GEM_STRENGTH_DEFAULT),
			num(ShadePbr.ORE_RANGE_KEY, "Alcance", "Range",
				"Distancia máxima desde la cámara a la que pueden verse los destellos.",
				"Maximum distance from the camera at which sparkles can appear.", ShadePbr.ORE_RANGE_MIN, ShadePbr.ORE_RANGE_MAX,
				() -> ShadePbr.ORE_RANGE_DEFAULT, 1, ShadeOption.BLOCKS),
			pct(ShadePbr.GEM_SENSITIVITY_KEY, "Sensibilidad", "Sensitivity",
				"Cuánta luz necesita una gema para destellar. 0 %: el destello sigue a la luz sobre la gema. Más: también destellan las gemas con poca luz, más lejos de las antorchas y de la luz en tu mano.",
				"How little light makes a gem sparkle. 0%: a sparkle is as bright as the light on the gem. Higher: gems in faint light sparkle too, farther from torches and from the light in your hand.",
				0, 100, ShadePbr.GEM_SENSITIVITY_DEFAULT),
			pct(ShadePbr.GEM_SPEED_KEY, "Velocidad", "Speed",
				"Ajusta la frecuencia de los destellos.",
				"Adjusts how often the gems sparkle.", ShadePbr.GEM_SPEED_MIN, ShadePbr.GEM_SPEED_MAX, ShadePbr.GEM_SPEED_DEFAULT),
			h("PBR (packs de texturas)", "PBR (resource packs)"),
			toggle("mcopt.shade.pbr", "Materiales labPBR", "labPBR materials",
				"Usa mapas labPBR del pack: relieve, brillo y emisión. Sin pack compatible no cambia la imagen.",
				"Use a pack's labPBR normal, specular and emissive maps. No image change without a compatible pack.", true),
			toggle("mcopt.shade.pbr.builtin", "Materiales integrados", "Built-in materials",
				"Sin mapas del pack, los bloques pulidos, de metal y de gemas brillan y reflejan con valores físicos propios. Un pack labPBR los reemplaza bloque a bloque.",
				"Without a pack's maps, polished stone, metal and gem blocks shine and reflect with physically based values of their own. A labPBR pack replaces them block by block.", ShadePbr::builtinDefault),
			pct("mcopt.shade.pbr.normal", "Relieve", "Normal strength", "Intensidad del relieve; no modifica la silueta.",
				"Normal-map strength; does not change the silhouette.", 0, 200, 100),
			pct("mcopt.shade.pbr.specular", "Brillo especular", "Specular strength", "Reflejos y brillo de los materiales del pack.",
				"Reflections and highlights from the pack's materials.", 0, 200, 100),
			pct("mcopt.shade.pbr.emission", "Emisión PBR", "PBR emission", "Brillo propio de los píxeles emisivos del pack.",
				"Self-light from the pack's emissive pixels.", 0, 200, 100),
			ENTITY_PBR, ENTITY_EMISSION, EYE_BRIGHTNESS,
			toggle("mcopt.shade.pbr.ssr", "SSR PBR", "PBR SSR",
				"Los materiales brillantes (metales, pulidos) reflejan lo que se ve en pantalla, difuminado según su rugosidad.",
				"Shiny materials (metals, polished blocks) mirror what is on screen, blurred by their roughness.", false).restart(),
			pct("mcopt.shade.pbr.ssrStrength", "Intensidad SSR", "SSR strength", "Cuánto reemplaza lo reflejado en pantalla al reflejo del cielo.",
				"How much what is reflected on screen replaces the sky's reflection.", 0, 200, 100),
			pct("mcopt.shade.pbr.ssrBlur", "Desenfoque SSR", "SSR blur", "Qué tanto se difuminan los reflejos de materiales rugosos.",
				"How much reflections of rough materials blur.", 25, 400, 100),
			toggle("mcopt.shade.pbr.pom", "Profundidad (POM)", "Depth (POM)",
				"Las texturas ganan profundidad con el mapa de altura del pack; la silueta no cambia. Cuesta algo de rendimiento.",
				"Textures gain depth from the pack's height map; silhouettes stay. Costs some performance.", ShadePbr::pomDefault),
			h("Materiales", "Materials"),
			pct(U + "leafLight", "Luz en hojas", "Leaf light", "Cuánta luz pasa por las hojas y plantas a contraluz.",
				"How much light shines through leaves and plants against the sun.", 0, 300, 100),
			pct(U + "emissive", "Bloques de luz", "Glowing blocks", "Cuánto brillan las llamas, la glowstone y la lava.",
				"How much flames, glowstone and lava glow.", 0, 300, 100),
			pct("mcopt.shade.lava.noise", "Ruido de lava", "Lava noise", "Manchas de costra oscura y fundido para que la lava no se repita. 0 % lo apaga.",
				"Patches of dark crust and hot melt so lava does not repeat. 0 % is off.", 0, 200, 0),
			pct("mcopt.shade.lava.scale", "Tamaño del ruido", "Noise size", "El tamaño de las manchas de la lava. Solo con el ruido activado.",
				"How big the lava's patches are. Only with lava noise on.", 25, 400, 130),
			pct("mcopt.shade.lava.min", "Mínimo de lava", "Lava minimum", "Cuánto brilla la costra más oscura de la lava.",
				"How bright lava's darkest crust is.", 0, 200, 100),
			pct("mcopt.shade.lava.max", "Máximo de lava", "Lava maximum", "Cuánto brilla la parte más caliente de la lava.",
				"How bright lava's hottest parts are.", 0, 200, 100),
			h("Entidades", "Entities"),
			pct("mcopt.shade.entityRim", "Luz de contorno", "Entity rim",
				"Ilumina los bordes de mobs, cofres y objetos tirados según la luz que reciben.",
				"Lights the edges of mobs, chests and dropped items according to the light they receive.", 0, 200, 0),
			h("Luz en la mano", "Held light"),
			pctOf("mcopt.shade.dynLights.strength", "Intensidad", "Strength", "Luz de las antorchas y linternas que llevas o que llevan los mobs.",
				"Light from torches and lanterns you or mobs hold.", 0, 400, () -> 100, 1f),
			toggle("mcopt.shade.dynLights.hand", "Luz de tu mano", "Hand light", "Lo que tienes en la mano ilumina alrededor.",
				"What you hold lights up the area.", true),
			toggle("mcopt.shade.dynLights.others", "Luz de mobs", "Mob and item light", "Mobs, objetos tirados y flechas en llamas también iluminan.",
				"Mobs, dropped items and burning arrows light up too.", true),
			toggle("mcopt.shade.coloredLights", "Luces de color", "Coloured lights",
				"Las antorchas de almas alumbran azul, las de redstone rojo, las de cobre verde, los portales morado.",
				"Soul torches light blue, redstone torches red, copper torches green, portals purple.", true),
			toggle("mcopt.shade.dynLights.flicker", "Parpadeo del fuego", "Fire flicker", "La luz del fuego parpadea un poco.", "Fire light flickers a little.", true),
			toggle("mcopt.shade.dynLights.playerLight", "Luz desde los ojos", "Light from the eyes", "Tu luz sale desde la cámara, como en Photon y Complementary.",
				"Your light comes from the camera, like in Photon and Complementary.", true),
			toggle("mcopt.shade.dynLights.soft", "Luz en esquinas", "Light around corners", "La luz llega un poco detrás de las esquinas.",
				"Light reaches a little around corners.", true),
			toggle("mcopt.shade.dynLights.playerShadows", "Sombras de tu luz", "Own light shadows", "Tu propia luz proyecta sombras.", "Your own light casts shadows.", false),
			num("mcopt.shade.dynLights.range", "Alcance", "Range", "Hasta qué distancia se buscan luces en movimiento.", "How far away moving lights are picked up.",
				8, 60, () -> 48, 1, ShadeOption.BLOCKS));

		page("Sombras", "Shadows", "Sombras del sol, de mobs, de nubes y de vidrios de color.", "Sun, mob, cloud and stained-glass shadows.",
			toggle("mcopt.shade.pcss", "Sombras suaves", "Soft shadows", "Las sombras se vuelven más difusas lejos de lo que las proyecta.",
				"Shadows get softer farther from what casts them.", true),
			pct(U + "shadowSoftness", "Suavidad", "Softness", "Qué tan difusos son los bordes de las sombras.", "How blurry shadow edges are.", 25, 400, 100),
			choice("mcopt.shade.shadowPixel", "Sombras por píxel", "Pixel-locked shadows",
				"Define los bordes de las sombras del sol en píxeles por bloque. Automático usa la resolución de tus texturas hasta el límite del mapa de sombras.",
				"Sets sharp sun shadow edges in pixels per block. Auto follows your texture pack, up to what the shadow map can show.",
				new String[] {"0", "-1", "8", "16", "32"}, new String[] {"No", "Auto", "8", "16", "32"},
				new String[] {"Off", "Auto", "8", "16", "32"}, () -> 0),
			num("mcopt.shade.shadowDist", "Distancia", "Distance", "Hasta dónde hay sombras. Más lejos = un poco menos de detalle.",
				"How far shadows reach. Farther = a little less detail.", 64, 512, () -> 128, 1, ShadeOption.BLOCKS),
			choice("mcopt.shade.shadowRes", "Resolución", "Resolution", "Detalle de las sombras. Más alto = más nítidas y más lentas.",
				"Shadow detail. Higher = sharper and slower.", new String[] {"1024", "1536", "2048", "3072", "4096"}, new String[] {"1024", "1536", "2048", "3072", "4096"},
				new String[] {"1024", "1536", "2048", "3072", "4096"}, tier(1, 2, 2, 3)).onApply(),
			toggle("mcopt.shade.entityShadows.pause", "Sombras de mobs", "Mob shadows", "Mobs, objetos y cofres proyectan sombras del sol.",
				"Mobs, items and chests cast sun shadows.", true, true),
			toggle("mcopt.shade.colorShadows", "Sombras de colores", "Coloured shadows", "La luz que pasa por vidrio de color o agua toma su color.",
				"Light through stained glass or water takes its colour.", true),
			toggle("mcopt.shade.clouds.shadows", "Sombras de nubes", "Cloud shadows", "Las nubes oscurecen el suelo y el agua.", "Clouds darken the ground and water.", true),
			pctOf("mcopt.shade.clouds.shadowStrength", "Intensidad (nubes)", "Strength (clouds)", "Qué tan oscuras son las sombras de las nubes.",
				"How dark cloud shadows are.", 0, 100, () -> 80, 1f),
			num("mcopt.shade.waterShadowSoft", "Sombras en el agua", "Water shadow blur", "Qué tan difusas son las sombras sobre el agua.",
				"How blurry shadows on water are.", 0, 80, () -> 20, 10, ""),
			toggle("mcopt.shade.endShadows", "Sombras en el End", "Shadows in the End", "La luz del End proyecta sombras.", "The End's light casts shadows.", true));

		page("Color y cámara", "Colour and camera", "Brillo, colores, exposición, resplandor y nitidez.", "Brightness, colours, exposure, bloom and sharpness.",
			h("Color", "Colour"),
			num("mcopt.shade.ev", "Brillo", "Brightness", "Exposición de la imagen (0 = como viene).", "Exposure of the image (0 = default).", -20, 20, () -> 0, 10, " EV"),
			pctInt(U + "saturation", "Saturación", "Saturation", "Intensidad de los colores.", "How colourful the image is.", 0, 150, 100),
			pct(U + "contrast", "Contraste", "Contrast", "Diferencia entre lo claro y lo oscuro.", "Difference between light and dark.", 70, 140, 100),
			pct(U + "vibrance", "Vibrancia", "Vibrance", "Sube el color de lo que tiene poco color, sin exagerar lo demás.",
				"Boosts dull colours without overdoing the rest.", 0, 400, 100),
			custom(U + "temperature", "Temperatura", "Temperature", "Imagen más cálida (naranja) o más fría (azul).", "A warmer (orange) or cooler (blue) image.",
				-60, 60, () -> 0, Integer::toString, v -> ShadeOption.roundOr(ShadeOption.parse(v, Float.NaN)),
				p -> p == 0 ? "0" : p > 0 ? ShadeLang.t("cálida +", "warm +") + p : ShadeLang.t("fría ", "cool ") + p),
			pct(U + "purkinje", "Tono azul de noche", "Night blue tint", "De noche lo oscuro se ve un poco azul, como lo ve el ojo.",
				"At night dark areas turn a little blue, as the eye sees them.", 0, 200, 100),
			h("Exposición", "Exposure"),
			choice("mcopt.shade.exposure", "Exposición", "Exposure", "Automática: el ojo se adapta a la luz, como en una cámara. Fija: no cambia.",
				"Automatic: the eye adapts to the light, like a camera. Fixed: it doesn't change.", new String[] {"auto", "fixed"},
				new String[] {"Automática", "Fija"}, new String[] {"Automatic", "Fixed"}, () -> 0),
			pct(U + "autoExposure", "Adaptación", "Eye adaptation", "Cuánto aclara las cuevas y oscurece lo brillante.",
				"How much caves get brighter and bright scenes darker.", 0, 200, 100),
			pct(U + "exposureSpeed", "Rapidez del ojo", "Adaptation speed", "Qué tan rápido se adapta el ojo.", "How fast the eye adapts.", 20, 500, 100),
			h("Efectos", "Effects"),
			pct("mcopt.shade.motionBlur", "Desenfoque de movimiento", "Motion blur",
				"Suaviza el movimiento de cámara. 0% = apagado; la mano y los menús permanecen nítidos.",
				"Blur camera motion. 0% is off; the hand and menus stay sharp.", 0, 200, 0),
			num("mcopt.shade.beaconBrightness", "Brillo del haz del faro", "Beacon beam brightness", "Intensidad del haz; 1x restaura el brillo anterior.",
				"Beam intensity before bloom and tone mapping; 1x restores the original brightness.", 1, 8, () -> 1, 1, "x"),
			pctInt(U + "bloom", "Resplandor", "Bloom", "El brillo que se esparce alrededor del sol, las antorchas y la lava.", "The glow around the sun, torches and lava.",
				0, 200, 100),
			pctOf(U + "fogGlow", "Brillo de la niebla", "Fog glow",
				"El resplandor extra que se acumula donde la neblina tapa la vista: el aire lejano brilla. 0%: la niebla no brilla, "
					+ "solo el resplandor normal de las luces.",
				"The extra glow that builds up where the haze or the mist has dimmed the view: the far air itself shines. "
					+ "0%: the fog doesn't glow, only the usual bloom around lights.",
				0, 300, () -> 100, 1f),
			pct(U + "vignette", "Viñeta", "Vignette", "Bordes de la imagen un poco más oscuros.", "Slightly darker image corners.", 0, 400, 100),
			pctOf("mcopt.shade.sharpen", "Nitidez", "Sharpening", "Afila la imagen después del antialiasing.", "Sharpens the image after anti-aliasing.", 0, 100,
				() -> 30, 1f),
			choice("mcopt.shade.taaMode", "Antialiasing", "Anti-aliasing", "Estable: menos parpadeo. Rápido: menos estela al moverse.",
				"Stable: less flicker. Responsive: less ghosting in motion.", new String[] {"stable", "responsive"}, new String[] {"Estable", "Rápido"},
				new String[] {"Stable", "Responsive"}, tier(1, 0, 0, 0)),
			// (#170) the lens effects, one key each (ShadePost: one pass draws them all; all at 0, nothing runs)
			h("Efectos de lente", "Lens effects"),
			pct("mcopt.shade.sunGlare", "Resplandor solar", "Sun glare",
				"Luz que se abre alrededor del sol, como en una foto. 0% = apagado.",
				"Light spreading around the sun, as in a photo. 0% = off.", 0, 200, 0),
			choice("mcopt.shade.sunGlare.style", "Estilo del resplandor", "Sun glare style",
				"Natural: haces suaves y anchos en varias direcciones. Difracción: rayos finos, como la estrella de una cámara.",
				"Natural: broad soft beams in several directions. Diffraction: thin rays, like a camera's sunstar.",
				new String[] {"natural", "diffraction"}, new String[] {"Natural", "Difracción"}, new String[] {"Natural", "Diffraction"}, () -> 0),
			pct("mcopt.shade.lensGhosts", "Reflejos de lente", "Lens reflections",
				"Reflejos de colores dentro de la cámara al mirar hacia el sol o la luna. 0% = apagado.",
				"Coloured reflections inside the camera when looking toward the sun or the moon. 0% = off.", 0, 200, 0),
			pct("mcopt.shade.lensRing", "Anillo óptico", "Optical ring",
				"Un gran anillo de luz tenue que la cámara dibuja al mirar hacia el sol o la luna. 0% = apagado.",
				"A large, faint ring of light the camera draws when looking toward the sun or the moon. 0% = off.", 0, 200, 0),
			pct("mcopt.shade.chromaticAberration", "Aberración cromática", "Chromatic aberration",
				"Separa un poco el rojo y el azul hacia los bordes de la imagen, como un lente real. 0% = apagado.",
				"Splits red and blue slightly toward the image's edges, like a real lens. 0% = off.", 0, 200, 0),
			h("Profundidad de campo", "Depth of field"),
			pct("mcopt.shade.dof", "Intensidad", "Strength",
				"Desenfoca suavemente lo que está fuera de foco (efecto bokeh). 0% = apagado (sin costo).",
				"Softly blurs out-of-focus areas (bokeh). 0% turns the effect off at zero cost.", 0, 200, 0),
			choice("mcopt.shade.dof.quality", "Calidad", "Quality",
				"Número de muestras del desenfoque: Rápida, Equilibrada o Alta.",
				"Bokeh sample count: Fast, Balanced, or High.", new String[] {"fast", "balanced", "high"},
				new String[] {"Rápida", "Equilibrada", "Alta"}, new String[] {"Fast", "Balanced", "High"}, () -> 1),
			toggle("mcopt.shade.dof.keepHand", "Mano nítida", "Sharp hand",
				"Mantiene la mano y el objeto equipado siempre nítidos.",
				"Keeps the player hand and held item crisp at all times.", true),
			toggle("mcopt.shade.dof.nearBlur", "Desenfoque cerca", "Near blur",
				"Desenfoca objetos muy cercanos a la cámara al mirar lejos. Apágalo para enfocar solo el fondo.",
				"Blurs foreground objects close to the camera when looking far away. Turn off for background-only blur.", false),
			pct("mcopt.shade.dof.focusSpeed", "Velocidad enfoque", "Focus speed",
				"Qué tan rápido cambia el enfoque al mirar de cerca a lejos.",
				"How quickly focus adjusts when looking between near and far targets.", 25, 400, 100),
			h("Pantalla HDR", "HDR display"),
			choice("mcopt.shade.xdr", "Salida HDR", "HDR output", "Activa la salida HDR en pantallas compatibles. Requiere reiniciar.",
				"Enable HDR output on supported displays. Changing this requires a restart.", new String[] {"auto", "on", "off"},
				new String[] {"Automático", "Sí", "No"}, new String[] {"Automatic", "On", "Off"}, () -> 0).restart(),
			choice("mcopt.shade.hdrMode", "Modo HDR", "HDR mode", "Escena completa: mapea toda la imagen al rango HDR.",
				"Full scene maps all world lighting to HDR. Pause/inventory screens use SDR.", new String[] {"highlights", "scene"},
				new String[] {"Brillos", "Escena completa"}, new String[] {"Highlights", "Full scene"}, () -> 0),
			pctOf("mcopt.shade.hdrSceneBrightness", "Brillo de la escena HDR", "HDR scene brightness", "Exposición de la escena completa HDR.",
				"Scene exposure in Full scene mode; does not change UI brightness.", 50, 200, () -> 100, 1f),
			pctOf("mcopt.shade.hdrUiBrightness", "Brillo de interfaz HDR", "HDR UI brightness", "Brillo de interfaz y mano en HDR.",
				"HUD and hand brightness in Full scene mode.", 25, 200, () -> 100, 1f),
			num("mcopt.shade.xdrPeak", "Brillo máximo HDR", "HDR peak", "Hasta cuántas veces el blanco pueden brillar las luces.", "How many times brighter than white lights may get.",
				1, 16, () -> 4, 1, "x"));

		// (ShadeFx, fx.metal) screen reactions to what happens to the player; all off by default
		page("Efectos de juego", "Gameplay effects", "Reacciones de la pantalla al daño, la poca vida, el agua y el fuego.",
			"Screen reactions to damage, low health, water and fire.",
			h("Vida", "Health"),
			pct("mcopt.shade.fx.hurt", "Destello de daño", "Hurt flash",
				"Un destello rojo suave al recibir daño. 0% = apagado.",
				"A soft red flash when you take damage. 0% is off.", 0, 200, 0),
			pct("mcopt.shade.fx.lowHealth", "Vida baja", "Low health",
				"Con poca vida los colores se apagan y unas venas rojas laten en los bordes. 0% = apagado.",
				"At low health colours drain away and red veins pulse at the edges. 0% is off.", 0, 200, 0),
			num("mcopt.shade.fx.lowHealth.hearts", "Empieza con", "Starts at",
				"Con cuántos corazones empieza el efecto de vida baja.",
				"The number of hearts at which the low health effect starts.", 1, 8, () -> 3, 1, " ♥"),
			h("Efectos de estado", "Status effects"),
			pct("mcopt.shade.fx.poison", "Veneno", "Poison",
				"Venas verdes que laten; más fuertes con más nivel y menos vida. 0% = apagado.",
				"Pulsing green veins; stronger at higher levels and lower health. 0% is off.", 0, 200, 0),
			pct("mcopt.shade.fx.wither", "Wither", "Wither",
				"Venas negras y ceniza; más fuertes con más nivel y menos vida. 0% = apagado.",
				"Black veins and ash; stronger at higher levels and lower health. 0% is off.", 0, 200, 0),
			h("Agua y fuego", "Water and fire"),
			pct("mcopt.shade.fx.ripples", "Ondas al entrar", "Entry ripples",
				"Ondas en la pantalla al sumergirte. 0% = apagado.",
				"Ripples across the screen as you go under. 0% is off.", 0, 200, 0),
			pct("mcopt.shade.fx.droplets", "Gotas en pantalla", "Droplets",
				"Gotas que deforman la vista al salir del agua o bajo la lluvia. 0% = apagado.",
				"Drops that bend the view after you surface or stand in the rain. 0% is off.", 0, 200, 0),
			toggle("mcopt.shade.fx.droplets.rain", "Gotas con lluvia", "Rain droplets",
				"Con lluvia caen gotas en la pantalla, más con tormenta.",
				"Rain leaves drops on the screen, more in a thunderstorm.", true),
			toggle("mcopt.shade.fx.droplets.sag", "Gotas que se comban", "Droplet sag",
				"Las gotas grandes se comban y tiemblan antes de caer.",
				"Big drops sag and tremble before they run.", false),
			toggle("mcopt.shade.fx.droplets.shine", "Brillo de las gotas", "Droplet shine",
				"Quita el punto de brillo y la sombra del borde de las gotas; queda solo la deformación del agua.",
				"Removes the specular dot and the dark rim from the drops; only the water bend remains.", true),
			pct("mcopt.shade.fx.fire", "Calor del fuego", "Fire heat",
				"El aire tiembla mientras estás en llamas. 0% = apagado.",
				"The air shimmers while you are on fire. 0% is off.", 0, 200, 0));

		page("Atmósfera", "Atmosphere", "Neblinas, niebla, lluvia y colores del atardecer.", "Haze, mist, fog, rain and sunset colours.",
			pctInt(U + "haze", "Neblina del aire", "Air haze", "La neblina azulada del aire.", "The bluish haze in the air.", 0, 200, 100),
			pct(U + "hazeColour", "Neblina neutra", "Neutral haze", "El color de la neblina del aire: 0% = el azul de siempre, 100% = gris neutro, como aire con polvo o humedad. No cambia cuánta hay.",
				"The air haze's colour: 0% = the usual blue, 100% = a neutral grey, like dusty or humid air. It doesn't change how much there is.", 0, 100, 0),
			pct(U + "mist", "Neblina del suelo", "Ground mist", "La neblina baja sobre el suelo y el agua.", "The low mist over the ground and water.", 0, 300, 100),
			pct(U + "morningMist", "Neblina matinal", "Dawn mist", "La neblina extra de la mañana.", "The extra mist in the morning.", 0, 300, 100),
			pct(U + "distanceHaze", "Neblina a lo lejos", "Distance haze", "Qué tanto se pierde el paisaje lejano en el aire.", "How much far land fades into the air.", 0, 400, 100),
			pct(U + "rainFog", "Niebla con lluvia", "Rain fog", "Cuánta niebla trae la lluvia.", "How much fog the rain brings.", 0, 300, 100),
			custom(U + "borderFog", "Niebla del borde", "Edge fog start", "Dónde empieza la niebla al final de la distancia de render.",
				"Where the fog at the end of the render distance starts.", 30, 97, () -> 78, p -> ShadeOption.fmt(p / 100f),
				v -> ShadeOption.roundOr(ShadeOption.parse(v, Float.NaN) * 100f), p -> p + "%"),
			pct(U + "sunset", "Atardecer", "Sunset colours", "El dorado y el rosa del cielo al atardecer.", "The sky's gold and rose at sunset.", 0, 200, 100),
			pct(U + "sunsetAway", "Atardecer opuesto", "Opposite sunset",
				"Reduce el rojo y rosa del cielo opuesto al sol, conservando su brillo. 100% = color original.",
				"Reduce red and pink opposite the sun while preserving brightness. 100% keeps the original colour.", 0, 100, 100),
			pct(U + "eveningGlow", "Brillo del ocaso", "Evening glow", "El brillo naranja del aire alrededor del sol bajo.", "The orange glow of the air around the low sun.",
				0, 300, 100),
			toggle("mcopt.shade.skyRose", "Cielo rosado", "Rose sky", "Al atardecer, la parte alta del cielo se vuelve rosa.", "At sunset the upper sky turns rose.", true),
			toggle("mcopt.shade.sunsetArt", "Ocaso direccional", "Directional sunset", "Dorado hacia el sol, rosa del otro lado.",
				"Gold toward the sun, rose on the other side.", true),
			toggle("mcopt.shade.haze", "Neblina", "Haze", "Toda la neblina: del aire, del suelo y del borde.", "All the haze: air, ground and edge.", true));

		page("Rayos de sol", "God rays", "Los rayos de luz entre los árboles, las nubes y bajo el agua.", "Light shafts through trees, clouds and under water.",
			pctInt(U + "godrays", "Intensidad", "Strength", "Todos los rayos de luz. 0 = apagados (más FPS).", "All the light shafts. 0 = off (more FPS).", 0, 200, 100),
			pctOf("mcopt.shade.vl.airForest", "Aire del bosque", "Forest air", "La neblina del bosque donde se ven los rayos.", "The forest's haze where the shafts show.",
				0, 250, () -> 100, 0.017f),
			pctOf("mcopt.shade.vl.airGolden", "Más al atardecer", "More at golden hour", "Cuánto más se ven al amanecer y al atardecer.", "How much stronger they get at dawn and dusk.",
				0, 300, () -> 100, 1f),
			num("mcopt.shade.vl.sunsetRays", "Rayos en el cielo", "Rays in the sky", "Las franjas de sombra de las nubes en el cielo del atardecer.",
				"The clouds' shadow streaks across the sunset sky.", 0, 40, () -> 20, 10, "x"),
			pct("mcopt.shade.vl.crepGain", "Rayos hacia el sol", "Rays toward the sun", "Los rayos que salen del sol detrás de árboles y montañas.",
				"The rays fanning out of the sun behind trees and hills.", 0, 300, 100),
			pct(U + "underwaterRays", "Bajo el agua", "Under water", "Los rayos de luz bajo el agua.", "The light shafts under water.", 0, 200, 100),
			h("Calidad", "Quality"),
			pctOf("mcopt.shade.vl.scaleLive", "Resolución", "Resolution", "Resolución de los rayos. Más alta = más nítidos y más lentos.",
				"Resolution of the rays. Higher = sharper and slower.", 20, 100, tier(25, 33, 50, 50), 1f),
			num("mcopt.shade.vl.stepsLive", "Pasos", "Steps", "Muestras por rayo. Más = menos ruido y más lento.", "Samples per ray. More = less noise and slower.",
				4, 48, tier(8, 12, 16, 24), 1, ""),
			toggle("mcopt.shade.vl.froxel", "Rejilla 3D", "3D grid", "Calcula los rayos en una rejilla 3D: más FPS y menos parpadeo. Resolución y Pasos quedan solo para bajo el agua.",
				"Computes the rays in a 3D grid: more FPS and less flicker. Resolution and Steps then only apply under water.", false));

		page("Nubes", "Clouds", "Tipo, cantidad, forma, altura, viento y calidad de las nubes.", "Cloud type, amount, shape, height, wind and quality.",
			choice("mcopt.shade.clouds.mode", "Nubes", "Clouds",
				"Volumétricas: nubes realistas. Cuadradas: las nubes de Minecraft con volumen, luz y sombras. Minecraft: las normales del juego.",
				"Volumetric: realistic clouds. Blocky: Minecraft's clouds with volume, light and shadows. Minecraft: the game's normal clouds.",
				new String[] {"volumetric", "blocky", "vanilla", "off"}, new String[] {"Volumétricas", "Cuadradas", "Minecraft", "No"},
				new String[] {"Volumetric", "Blocky", "Minecraft", "Off"}, ShadeSettings::defaultCloudMode),
			custom(U + "cloudCoverage", "Cantidad", "Amount", "Más o menos nubes que el clima del día.", "More or fewer clouds than the day's weather.", -50, 50, () -> 0,
				p -> ShadeOption.fmt(p / 100f), v -> ShadeOption.roundOr(ShadeOption.parse(v, Float.NaN) * 100f),
				p -> p == 0 ? ShadeLang.t("Del clima", "Weather") : (p > 0 ? "+" : "") + p),
			custom(U + "cloudType", "Forma", "Shape", "Planas o altas como torres. Del clima: cambia cada día.", "Flat or towering. Weather: changes every day.", -1, 100,
				() -> -1, p -> p < 0 ? "-1" : ShadeOption.fmt(p / 100f), v -> {
					float t = ShadeOption.parse(v, Float.NaN);
					return Float.isNaN(t) ? Integer.MIN_VALUE : t < 0f ? -1 : Math.round(t * 100f);
				}, p -> p < 0 ? ShadeLang.t("Del clima", "Weather") : p + "%"),
			pct(U + "clearDays", "Días despejados", "Clear days",
				"Cuántos días tienen el cielo despejado, con pocas nubes pequeñas. Su noche también, y las auroras salen más en ella.",
				"How many days have a clear sky, with a few small clouds. Their night too, where auroras show more often.", 0, 100, 15),
			toggle("mcopt.shade.clouds.coherent", "Clima coherente", "Coherent weather",
				"Las nubes se juntan antes de la lluvia (un jugador) y se abren poco a poco después; menos nubes en biomas secos y de noche, más por la tarde.",
				"Clouds gather before rain (single player) and break up slowly after it; fewer clouds in dry biomes and at night, more in the afternoon.", true),
			pct("mcopt.shade.clouds.density", "Densidad", "Density", "Nubes más gruesas y oscuras o más ligeras.", "Thicker, darker clouds or lighter ones.", 30, 300, 100),
			pct("mcopt.shade.clouds.detail", "Detalle", "Detail", "Los rizos finos de los bordes.", "The fine curls on their edges.", 0, 300, 100),
			pct("mcopt.shade.clouds.size", "Tamaño", "Size", "Nubes más grandes y pocas, o más chicas y muchas.", "Bigger, fewer clouds, or smaller and more of them.",
				40, 200, 100),
			pct("mcopt.shade.clouds.alto", "Altocúmulos", "Altocumulus", "Un campo alto de nubecitas (\"borreguitos\") algunos días.",
				"A high field of small puffy clouds on some days.", 0, 200, 100),
			pct(U + "cloudBrightness", "Brillo", "Brightness", "Qué tan iluminadas se ven.", "How bright they look.", 25, 200, 100),
			pct(U + "cloudOpacity", "Opacidad", "Opacity", "Qué tan transparentes son.", "How see-through they are.", 0, 100, 100),
			custom("mcopt.shade.clouds.base", "Altura", "Height", "Dónde empiezan. Automática: a la altura de las nubes de Minecraft.",
				"Where they start. Automatic: at Minecraft's cloud height.", 0, 60, () -> 0, p -> p == 0 ? "NaN" : Integer.toString(100 + p * 10), v -> {
					float y = ShadeOption.parse(v, Float.NaN);
					return Float.isNaN(y) ? 0 : Math.round((y - 100f) / 10f);
				}, p -> p == 0 ? ShadeLang.t("Automática", "Automatic") : "y " + (100 + p * 10)),
			num("mcopt.shade.clouds.thickness", "Grosor", "Thickness", "Qué tan altas son las nubes volumétricas.", "How tall the volumetric clouds are.", 20, 600, () -> 150, 1,
				ShadeOption.BLOCKS),
			num("mcopt.shade.clouds.blockThickness", "Grosor cuadradas", "Blocky thickness", "Altura de las nubes cuadradas (Minecraft: 4).",
				"Height of the blocky clouds (Minecraft: 4).", 2, 32, () -> 4, 1, ""),
			pct("mcopt.shade.clouds.wind", "Viento", "Wind", "Qué tan rápido se mueven.", "How fast they move.", 0, 400, 100),
			toggle("mcopt.shade.clouds.cirrus", "Cirros fibratus", "Cirrus fibratus", "Nubes altas y delgadas como plumas (cirrus fibratus).",
				"High, thin, feathery clouds (cirrus fibratus).", true),
			pct(U + "cirrusAmount", "Cantidad (fibratus)", "Cirrus fibratus amount", "Cuántos cirros fibratus hay.",
				"How many cirrus fibratus clouds there are.", 0, 200, 100),
			toggle("mcopt.shade.clouds.dome", "Nubes en reflejos", "Reflected clouds", "El agua refleja también las nubes fuera de la pantalla.",
				"Water also mirrors clouds outside the screen.", true),
			h("Calidad", "Quality"),
			pctOf("mcopt.shade.clouds.scale", "Resolución", "Resolution", "Resolución de las nubes. Más alta = más nítidas y más lentas.",
				"Cloud resolution. Higher = sharper and slower.", 20, 100, tier(40, 45, 50, 67), 1f),
			choice("mcopt.shade.clouds.checker", "Píxeles", "Pixels", "Cuántos píxeles se calculan en cada cuadro (el resto se reutiliza).",
				"How many pixels are traced each frame (the rest are reused).", new String[] {"1", "2", "3", "4"},
				new String[] {"Todos", "1 de 4", "1 de 9", "1 de 16"}, new String[] {"All", "1 in 4", "1 in 9", "1 in 16"}, tier(3, 2, 1, 1)),
			num("mcopt.shade.clouds.steps", "Pasos", "Steps", "Muestras por rayo. Más = más detalle y más lento.", "Samples per ray. More = more detail and slower.", 6, 128,
				tier(14, 20, 40, 56), 1, ""),
			num("mcopt.shade.clouds.lightSteps", "Pasos de luz", "Light steps", "Muestras de luz. Más = sombras internas más finas.",
				"Light samples. More = finer inner shading.", 1, 8, tier(2, 3, 4, 5), 1, ""));

		// (2026-12, merged from the branch) the daily cloud profiles: twenty presets mapped onto this mod's cumulus,
		// altocumulus, cirrus and high sheet. The humidity-based weather stays with the toggle off.
		List<Object> dailyWeather = new ArrayList<>();
		dailyWeather.add(h("Sistema diario", "Daily system"));
		dailyWeather.add(toggle("mcopt.shade.clouds.dailyWeather", "Clima diario", "Daily weather",
			"Usa una secuencia de 20 perfiles de nubes (cúmulos, altocúmulos, cirros y capa alta). Desactívalo para volver al clima procedural original.",
			"Use a 20-profile cloud-weather sequence (cumulus, altocumulus, cirrus and high sheet). Turn off to restore the original procedural weather.", false));
		dailyWeather.add(choice("mcopt.shade.clouds.dailyMode", "Rotación", "Rotation",
			"Mezclado: los perfiles en orden aleatorio, los raros menos veces y nunca el mismo dos días seguidos. Secuencia: día 0–19 y vuelve a empezar. Aleatorio: elige un perfil determinista por día. Fijo: usa siempre el perfil elegido abajo.",
			"Shuffled: the profiles in a random order, rare ones less often, never the same one two days running. Sequence: days 0–19, then repeat. Random: deterministic daily profile selection. Fixed: always use the selected profile.",
			new String[] {"3", "0", "1", "2"}, new String[] {"Mezclado", "Secuencia", "Aleatorio", "Fijo"}, new String[] {"Shuffled", "Sequence", "Random", "Fixed"}, () -> 0));
		dailyWeather.add(pct("mcopt.shade.clouds.dailyVariety", "Variedad diaria", "Daily variety",
			"Cuánto se desvía cada día de su perfil (± este porcentaje de cada cantidad). 0 = el perfil exacto.",
			"How far each day strays from its profile (± this percentage of each amount). 0 = the exact profile.", 0, 50, 15));
		dailyWeather.add(pct("mcopt.shade.clouds.dailyLink", "Variedad coherente", "Linked variety",
			"Cuánta de la variedad diaria es compartida: 100% = cobertura y grosor cambian juntos y todo el día se inclina un poco a más o a menos nubes; 0% = cada valor cambia por su cuenta.",
			"How much of the daily variety is shared: 100% = coverage and thickness move together and the whole day leans a little heavier or lighter; 0% = every value drifts on its own.", 0, 100, 70));
		dailyWeather.add(pct("mcopt.shade.clouds.dailyRarity", "Rareza", "Rarity",
			"Cuánto cuenta la frecuencia de cada perfil: 100% = los raros salen poco y los comunes a menudo; 0% = los veinte por igual.",
			"How much each profile's frequency counts: 100% = rare ones come seldom and common ones often; 0% = all twenty equally.", 0, 100, 100));
		dailyWeather.add(toggle("mcopt.shade.clouds.dailyGradual", "Cambios graduales", "Gradual changes",
			"Evita saltos bruscos entre días seguidos (de un cielo despejado a una tormenta, por ejemplo).",
			"Avoids abrupt jumps between consecutive days (a clear sky straight to a storm, say).", true));
		dailyWeather.add(choice("mcopt.shade.clouds.dailyPreset", "Perfil fijo", "Fixed profile",
			"Perfil que se usa cuando Rotación está en Fijo.", "Profile used when Rotation is Fixed.",
			new String[] {"0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16", "17", "18", "19"},
			new String[] {"Día 0", "Día 1", "Día 2", "Día 3", "Día 4", "Día 5", "Día 6", "Día 7", "Día 8", "Día 9", "Día 10", "Día 11", "Día 12", "Día 13", "Día 14", "Día 15", "Día 16", "Día 17", "Día 18", "Día 19"},
			new String[] {"Day 0", "Day 1", "Day 2", "Day 3", "Day 4", "Day 5", "Day 6", "Day 7", "Day 8", "Day 9", "Day 10", "Day 11", "Day 12", "Day 13", "Day 14", "Day 15", "Day 16", "Day 17", "Day 18", "Day 19"}, () -> 0));
		dailyWeather.add(num("mcopt.shade.clouds.dailyOffset", "Desfase inicial", "Sequence offset",
			"Desplaza el día inicial de la secuencia.", "Shifts the starting day in the sequence.", -100, 100, () -> 0, 1, ""));
		dailyWeather.add(num("mcopt.shade.clouds.dailyTransition", "Suavidad del cambio", "Transition time",
			"Segundos que tarda el clima en adaptarse al nuevo perfil.", "Seconds for the weather to blend into the next profile.", 1, 120, () -> 4, 1, " s"));
		String[] layerKeys = {"cumulusCoverage", "cumulusDensity", "largeCumulusCoverage", "largeCumulusDensity",
			"altocumulusCoverage", "altocumulusDensity", "cirrusCoverage", "cirrusDensity", "altostratusCoverage", "altostratusDensity"};
		String[][] layerNames = {
			{"Cobertura cúmulos", "Cumulus coverage"}, {"Densidad cúmulos", "Cumulus density"},
			{"Cob. cúm. grandes", "Big cumulus coverage"}, {"Dens. cúm. grandes", "Big cumulus density"},
			{"Cob. altocúmulos", "Altocumulus coverage"}, {"Densidad altocúmulos", "Altocumulus density"},
			{"Cobertura cirros", "Cirrus coverage"}, {"Densidad cirros", "Cirrus density"},
			{"Cobertura capa alta", "High-sheet coverage"}, {"Densidad capa alta", "High-sheet density"}
		};
		String[][] layerTips = {
			{"Cantidad del primer grupo de cúmulos.", "Amount of the first cumulus group."},
			{"Grosor del primer grupo de cúmulos.", "Thickness of the first cumulus group."},
			{"Se combina con Cúmulos: más peso produce formas más desarrolladas.", "Merged with Cumulus: more weight produces taller formations."},
			{"Grosor del grupo de cúmulos grandes.", "Thickness of the large-cumulus group."},
			{"Cantidad de la capa de altocúmulos.", "Amount of the altocumulus layer."},
			{"Grosor de la capa de altocúmulos.", "Thickness of the altocumulus layer."},
			{"Cantidad de cirros intortus (filamentos curvos; 0.1 = pocos, 0.3 = medio cielo).", "Amount of cirrus intortus (curled filaments; 0.1 = few, 0.3 = half the sky)."},
			{"Grosor de los cirros intortus (0.1 = visibles y finos).", "Thickness of the cirrus intortus (0.1 = visible and thin)."},
			{"Cantidad de la capa alta de mantos rotos (altoestratos). Con lluvia se cierra sola.", "Amount of the high layer of broken blankets (altostratus). It closes in by itself in rain."},
			{"Grosor de la capa alta (1 = cielo muy cubierto y gris).", "Thickness of the high layer (1 = a heavy grey overcast)."}
		};
			int[][] defaults = {
				{0,0,0,0,0,0,1,2,0,0},
				{32,22,6,8,4,5,8,6,0,0},
				{8,12,72,78,6,5,10,6,0,0},
				{18,14,10,10,115,58,20,12,3,3},
				{4,3,5,4,12,7,130,36,8,5},
				{10,8,6,5,10,8,35,12,135,68},
				{58,42,18,16,28,18,12,8,18,12},
				{86,62,24,22,12,10,6,4,4,3},
				{14,10,105,92,35,24,18,10,16,10},
				{48,32,38,30,92,50,28,15,42,30},
				{78,68,88,72,70,52,18,10,130,82},
				{128,118,172,142,48,34,10,6,28,18},
				{6,5,12,10,22,14,72,22,55,34},
				{38,26,2,2,70,44,42,18,12,8},
				{2,2,42,34,4,3,6,4,0,0},
				{68,48,58,46,18,12,95,28,68,46},
				{24,18,30,25,132,72,32,14,76,50},
				{112,98,134,112,86,66,16,9,148,105},
				{12,8,82,88,5,4,28,11,20,14},
				{52,36,14,12,46,30,105,31,92,62},
			};
			for (int day = 0; day < 20; day++) {
			dailyWeather.add(h("Perfil " + day, "Profile " + day));
			for (int j = 0; j < layerKeys.length; j++) {
				boolean coverage = (j & 1) == 0;
				dailyWeather.add(pct("mcopt.shade.clouds.day" + day + "." + layerKeys[j],
					layerNames[j][0], layerNames[j][1], layerTips[j][0], layerTips[j][1],
					0, coverage ? 200 : 150, defaults[day][j]));
			}
			dailyWeather.add(pct("mcopt.shade.clouds.day" + day + ".weight", "Frecuencia", "Frequency",
				"Cada cuánto sale este perfil frente a los demás (100% = el promedio, 0% = nunca). Con la rotación Mezclado o Aleatorio.",
				"How often this profile comes compared with the others (100% = average, 0% = never). With the Shuffled or Random rotation.",
				0, 400, Math.round(100f * mcopt.metal.shade.clouds.CloudWeather.defaultWeight(day))));
		}
		page("Clima diario", "Daily weather", "Veinte perfiles diarios configurables de cúmulos, altocúmulos, cirros y la capa alta.",
			"Twenty customizable daily profiles for cumulus, altocumulus, cirrus and the high layer.", dailyWeather.toArray());

		// (2026-12) the realistic-er look: the cumulus' shape and light, the curled cirrus and the high sheet (clouds.metal
		page("Nubes altas", "High clouds", "Cirros curvos y una capa alta de mantos rotos; los cúmulos conservan su aspecto habitual.",
			"Curled cirrus and a high layer of broken blankets; cumulus keeps its normal look.",
			toggle("mcopt.shade.clouds.realistic", "Capas altas realistas", "Realistic high layers",
				"Activa los cirros intortus y la capa alta de mantos rotos. Los cúmulos conservan su aspecto habitual.",
				"Enables cirrus intortus and the high layer of broken blankets. Cumulus keeps its normal look.", true),
			h("Cirros", "Cirrus"),
			toggle("mcopt.shade.clouds.cirrusIntortus", "Cirros intortus", "Cirrus intortus", "Una capa de cirros curvos, además de los cirros fibratus.",
				"A layer of curled cirrus, on top of the cirrus fibratus.", false),
			toggle("mcopt.shade.clouds.highSheet", "Capa alta de mantos", "High sheet", "Una capa alta de mantos rotos. Desactivada por defecto.",
				"A high layer of broken blankets. Off by default.", false),
			pct("mcopt.shade.clouds.sheetShadow", "Sombra capa alta", "High sheet shade",
				"Cuánta luz del sol quita, muy suavemente, la capa alta a los cúmulos que tiene debajo. 0% = nada. Solo con la capa alta.",
				"How much sunlight the high sheet very softly takes off the cumulus beneath it. 0% = none. Only with the high sheet.", 0, 100, 50),
			pct("mcopt.shade.clouds.cirrusDensity", "Grosor intortus", "Intortus thickness", "Qué tan visibles son los cirros intortus (se suma a la del clima diario).",
				"How visible the cirrus intortus are (on top of the daily weather's).", 10, 400, 15),
			pct("mcopt.shade.clouds.cirrusCurl", "Remolinos", "Swirls", "Cuánto se enroscan los filamentos. 0 = rectos.", "How much the filaments curl. 0 = straight.", 0, 300, 100),
			pct("mcopt.shade.clouds.cirrusFilaments", "Filamentos", "Filaments", "Cantidad de filamentos finos. 0 = manchas lisas.", "Amount of fine filaments. 0 = smooth patches.", 0, 80, 40),
			num("mcopt.shade.clouds.cirrusSize", "Tamaño de cirros", "Cirrus size", "1: grandes. Más alto: más chicos y más numerosos.", "1: large. Higher: smaller and more numerous.", 1, 4, () -> 1, 1, ""),
			pct("mcopt.shade.clouds.cirrusSoft", "Suavidad de cirros", "Cirrus softness", "Bordes más suaves o más duros.", "Softer or harder edges.", 40, 200, 100),
			h("Capa alta (altoestratos)", "High layer (altostratus)"),
			pct("mcopt.shade.clouds.altoLayer", "Cantidad", "Amount", "Cuánta capa alta hay (por encima de la del clima diario). 0 = ninguna.",
				"How much high layer there is (on top of the daily weather's). 0 = none.", 0, 200, 100),
			num("mcopt.shade.clouds.altoLayerAbove", "Altura", "Height", "A qué altura flota sobre la base de los cúmulos.",
				"How high it floats over the cumulus base.", 100, 1500, () -> 450, 1, ShadeOption.BLOCKS),
			pct("mcopt.shade.clouds.altoLayerDensity", "Grosor", "Thickness", "Qué tan gruesa y gris es la capa.", "How thick and grey the layer is.", 10, 400, 100),
			num("mcopt.shade.clouds.altoLayerSize", "Tamaño", "Size", "1: manchas grandes. Más alto: más chicas.", "1: large patches. Higher: smaller.", 1, 4, () -> 1, 1, ""),
			pct("mcopt.shade.clouds.altoLayerHoles", "Huecos", "Holes", "Cuánto se rompe la capa. 0 = una sola manta.", "How broken up the layer is. 0 = a single blanket.", 0, 100, 50),
			pct("mcopt.shade.clouds.altoLayerSoft", "Suavidad de bordes", "Edge softness", "100%: bordes duros. 300%: muy suaves.", "100%: hard edges. 300%: very soft.", 100, 300, 200),
			pct("mcopt.shade.clouds.rainCoverage", "Cierre con lluvia", "Rain closes in", "Cuánto cubre la capa alta cuando llueve.", "How much the high layer covers the sky in rain.", 0, 200, 90),
			pct("mcopt.shade.clouds.thunderCoverage", "Cierre con tormenta", "Thunder closes in", "Lo mismo con tormenta eléctrica.", "The same in a thunderstorm.", 0, 200, 100));

		// (the cloudlike fog module: its own page, like the clouds' one)
		page("Niebla", "Fog", "Tipo de niebla, densidad, altura, forma y calidad de la niebla con volumen.",
			"Fog type, density, height, shape and the quality of the volumetric fog.",
			choice(ShadeSettings.FOG, "Niebla", "Fog",
				"Con volumen: la niebla de verdad, con bancos, jirones y su propia luz. Clásica: la neblina y la neblina del suelo "
					+ "de siempre, más barata. Sin niebla: ninguna.",
				"Volumetric: real fog, with banks, wisps and its own light. Classic: the usual haze and ground mist, cheaper. Off: none.",
				new String[] {"volumetric", "classic", "off"}, new String[] {"Con volumen", "Clásica", "Sin niebla"},
				new String[] {"Volumetric", "Classic", "Off"}, () -> ShadeSettings.FOG_CLASSIC),
			// Every knob below is described by FogDefaults: the default, the range and the way it is shown all come from
			// there, and the module reads the same numbers. A hard-coded default here would be a second copy of a number that
			// already exists, and the two would eventually disagree - the menu would show one number and the shader would use
			// another, with nothing to say so.
			fogSlider("sigma", "Densidad", "Density", "Qué tan espesa es la niebla: más densa tapa más lejos.",
				"How thick the fog is: denser hides more of the distance."),
			fogSlider("coverage", "Cobertura", "Coverage", "Cuánta parte del paisaje tiene niebla encima: más = una manta continua, "
				+ "menos = bancos separados.",
				"How much of the landscape holds fog: more = one continuous sheet, less = separate banks."),
			fogSlider("type", "Forma", "Shape", "Plana como una manta o alta como torres. Las torres salen de los bancos.",
				"Flat like a sheet or tall like towers. The towers rise out of the banks."),
			fogSlider("base", "Altura", "Height", "A qué altura empieza la capa de niebla.",
				"Where the fog layer starts."),
			fogSlider("lid", "Grosor", "Thickness", "Qué tan alta es la capa de niebla.",
				"How tall the fog layer is."),
			fogSlider("burnOff", "La niebla se disipa", "Fog burns off",
				"La niebla de la mañana se va sola con el sol: primero pierde tamaño y se rompe en jirones, después se adelgaza y "
					+ "desaparece, y vuelve al atardecer. 100%: se va del todo hacia media mañana. 0%: se queda todo el día.",
				"The morning fog goes away by itself as the sun climbs: first it loses size and breaks into wisps, then it thins "
					+ "out and is gone, and it comes back at dusk. 100%: gone by mid-morning. 0%: it stays all day."),
			fogSlider("hazeResidual", "Neblina de siempre", "Classic haze",
				"Cuánta neblina normal se mezcla con la niebla con volumen. 0%: solo la niebla con volumen.",
				"How much of the usual haze mixes with the volumetric fog. 0%: only the volumetric fog."),
			h("Calidad", "Quality"),
			fogSlider("scale", "Resolución", "Resolution", "Resolución de la niebla. Más alta = más nítida y más lenta.",
				"Fog resolution. Higher = sharper and slower."),
			fogSlider("steps", "Pasos", "Steps", "Muestras por rayo. Más = menos ruido y más lento.",
				"Samples per ray. More = less noise and slower."));

		page("Cielo de noche", "Night sky", "Estrellas, Vía Láctea, luna, sol y auroras.", "Stars, Milky Way, moon, sun and auroras.",
			choice("mcopt.shade.aurora", "Auroras", "Auroras", "Cada cuánto salen auroras en las noches despejadas (más en biomas fríos).",
				"How often auroras show on clear nights (more in cold biomes).", new String[] {"off", "rare", "auto", "always"},
				new String[] {"Nunca", "Pocas", "Normal", "Siempre"}, new String[] {"Never", "Rare", "Normal", "Always"}, () -> 2),
			pct(U + "auroraBrightness", "Brillo de auroras", "Aurora brightness", "Qué tan intensas son las auroras.", "How bright auroras are.", 0, 300, 100),
			pct(U + "stars", "Estrellas", "Stars", "Brillo de las estrellas.", "How bright the stars are.", 0, 400, 100),
			pct(U + "starTwinkle", "Centelleo de las estrellas", "Star twinkle", "Cuánto titilan las estrellas, más cerca del horizonte. 100% = como hasta ahora.",
				"How much the stars twinkle, more so near the horizon. 100% = as before.", 0, 400, 100),
			pct("mcopt.shade.shootingStars", "Estrellas fugaces", "Shooting stars", "Frecuencia en noches despejadas. 0% las desactiva. 100% equivale a una cada 10 segundos en todo el cielo.",
				"Frequency on clear nights. 0% turns them off. At 100%, expect one every 10 seconds across the whole sky.", 0, 400, 0),
			choice("mcopt.shade.meteorShower", "Lluvias de estrellas", "Meteor showers",
				"Noches en que muchas estrellas fugaces salen de un mismo punto del cielo, con el máximo a medianoche. Pocas: una noche de cada doce, casi siempre despejada. Esas noches las estrellas fugaces normales le dejan el cielo a la lluvia.",
				"Nights when many shooting stars leave one point of the sky, peaking at midnight. Rare: about one night in twelve, mostly clear ones. On those nights the ordinary shooting stars leave the sky to the shower.",
				new String[] {"off", "rare", "often", "always"}, new String[] {"Nunca", "Pocas", "Frecuentes", "Siempre"}, new String[] {"Never", "Rare", "Often", "Always"}, () -> 0),
			pctInt("mcopt.shade.meteorShower.colour", "Colores de los meteoros", "Meteor colours",
				"Cuánto color tienen los meteoros de una lluvia: cabezas verdes, turquesas, naranjas o violetas con la cola de otro tono. 0% los deja blancos.",
				"How much colour a shower's meteors have: green, teal, orange or violet heads with a tail of another hue. 0% leaves them white.", 0, 100, 100),
			choice("mcopt.shade.meteorShower.fireballs", "Bólidos", "Fireballs",
				"Meteoros lentos y muy brillantes en las noches de lluvia, con la cabeza resplandeciente, que estallan y se parten en trozos. Pocos: más o menos uno por minuto en todo el cielo a medianoche.",
				"Slow, very bright meteors on shower nights, with a glowing head, that flare and break into pieces. Few: about one a minute across the whole sky at midnight.",
				new String[] {"0", "1", "4"}, new String[] {"Ninguno", "Pocos", "Muchos"}, new String[] {"None", "Few", "Many"}, () -> 1),
			choice("mcopt.shade.meteorShower.storm", "Tormentas de meteoros", "Meteor storms",
				"Algunas noches de lluvia se vuelven tormenta: caen muchos más meteoros, con ráfagas más llenas y más bólidos. Pocas: más o menos una noche de lluvia de cada cinco.",
				"Some shower nights turn into a storm: many more meteors, fuller bursts and more fireballs. Rare: about one shower night in five.",
				new String[] {"off", "rare", "always"}, new String[] {"Nunca", "Pocas", "Siempre"}, new String[] {"Never", "Rare", "Always"}, () -> 1),
			pct(U + "milkyWay", "Vía Láctea", "Milky Way", "Brillo de la Vía Láctea.", "How bright the Milky Way is.", 0, 400, 100),
			choice("mcopt.shade.milkyWayDust", "Polvo de la Vía Láctea", "Milky Way dust", "Filamentos finos de polvo oscuro sobre la Vía Láctea. Sin coste por fotograma.",
				"Fine lanes of dark dust across the Milky Way. No cost per frame.", new String[] {"off", "13", "20"}, new String[] {"No", "13%", "20%"},
				new String[] {"Off", "13%", "20%"}, () -> 0),
			choice("mcopt.shade.milkyWayHues", "Matices de la Vía Láctea", "Milky Way hues",
				"Un poco más de variedad de color: núcleo blanco cálido, zona media gris azulada, extremos azul violeta apagado. Sin coste por fotograma.",
				"A little more variety of colour: a warm white core, a bluish grey middle, muted blue-violet ends. No cost per frame.",
				new String[] {"off", "50", "100"}, new String[] {"No", "50%", "100%"}, new String[] {"Off", "50%", "100%"}, () -> 0),
			choice("mcopt.shade.nightDepth", "Cielo nocturno profundo", "Deeper night sky", "El cielo de la noche más oscuro hacia el cenit. El horizonte y la luz sobre el terreno no cambian.",
				"The night sky darker toward the zenith. The horizon and the light on the land don't change.", new String[] {"off", "10", "20"},
				new String[] {"No", "10%", "20%"}, new String[] {"Off", "10%", "20%"}, () -> 0),
			toggle("mcopt.shade.nightHorizon", "Horizonte nocturno", "Night horizon",
				"El horizonte de una noche despejada: azul cerca del suelo, estrellas hasta abajo, colinas lejanas como siluetas oscuras. Más azul con luna.",
				"A clear night's horizon: blue near the ground, stars down to it, far hills as dark silhouettes. Bluer by moonlight.", false),
			toggle(U + "moonPhases", "Fases de la luna", "Moon phases", "No = siempre luna llena.", "Off = always a full moon.", true),
			toggle("mcopt.shade.lunar", "Órbita lunar realista", "Realistic moon orbit",
				"Apagada por defecto. La luna sigue su propia órbita (ver Modo de órbita lunar): sale y se pone a distinta hora cada día, a veces se ve de día y puede haber eclipses. Hace falta la Luna del shader.",
				"Off by default. The moon follows its own orbit (see Moon orbit mode): it rises and sets at a different time each day, sometimes shows by day, and eclipses can happen. Needs the Shader moon.", false),
			choice(U + "lunarMode", "Modo de órbita lunar", "Moon orbit mode",
				"Solo rotación: fases de vainilla, trayectoria inclinada y cara girada, sin eclipses. Órbita: ciclo de 8 días del juego, en paso con la fase del juego (slimes, dificultad). Realista: el sistema Tierra-Luna-Sol real (órbita, inclinación de 5,145°, mes de 29,53 días, eclipses en sus fechas y con su magnitud reales; los discos conservan el tamaño del juego y la geometría de los eclipses se amplía para coincidir); no coincide con la fase del juego. Ángulo de órbita y Eclipses (salvo 0 = nunca) no se aplican.",
				"Rotation only: vanilla's phases, the moon's path tilted and its face rolled, no eclipses. Orbit: the orbit with the game's 8-day cycle, in step with the game's phase (slimes, difficulty). Realistic: the real Earth-Moon-Sun system (the real orbit, 5.145 degree inclination, 29.53 day month, eclipses on their real dates and by their real shares; the discs keep the game's size and the eclipses' geometry is widened to match); not in step with the game's phase. Moon orbit angle and Eclipses (except 0 = never) don't apply.",
				new String[] {"rotation", "orbit", "realistic"}, new String[] {"Solo rotación", "Órbita (ciclo del juego)", "Realista (datos reales)"},
				new String[] {"Rotation only", "Orbit (game cycle)", "Realistic (real data)"}, () -> 1),
			num(U + "lunarCycle", "Duración del ciclo lunar", "Moon cycle length", "Días entre dos lunas llenas en el modo Realista (29,5 = el mes real de 29,53 días; otro valor acelera o frena todo el sistema real).",
				"Days from full moon to full moon in Realistic mode (29.5 = the real 29.53 day month; another value speeds up or slows down the whole real system).", 20, 600, () -> 295, 10, " d"),
			num(U + "moonOrbitAngle", "Ángulo de la órbita lunar", "Moon orbit angle", "Cuánto se aparta la trayectoria de la luna de la del sol, en grados. Más = menos eclipses.",
				"How far the moon's path leans off the sun's, in degrees. More = fewer eclipses.", 0, 450, () -> 146, 10, "°"),
			num(U + "moonRotation", "Giro de la luna", "Moon rotation", "Gira la cara de la luna alrededor de la línea de visión, en grados.",
				"Rolls the moon's face around the line of sight, in degrees.", -180, 180, () -> 0, 1, "°"),
			pct(U + "eclipses", "Eclipses", "Eclipses", "Cada cuánto hay eclipses de sol y de luna. 0 = nunca.",
				"How often solar and lunar eclipses happen. 0 = never.", 0, 300, 100),
			pct(U + "dayMoon", "Luna de día", "Daytime moon", "Qué tan visible es la luna con el sol en el cielo.",
				"How visible the moon is while the sun is up.", 0, 300, 100),
			toggle("mcopt.shade.moonMap", "Mapa real de la luna", "Real moon map",
				"Apagado por defecto. Usa las imágenes reales de la NASA para la superficie de la luna, si están instaladas (docs/dev/MOON.md). Sin ellas, la luna del shader es procedural.",
				"Off by default. Uses NASA's real images for the moon's surface when they are installed (docs/dev/MOON.md). Without them the shader's moon is procedural.", false),
			pct(U + "moonRelief", "Relieve de la luna", "Moon relief", "Fuerza del relieve de los cráteres y montañas en la luna.",
				"How strong the craters' and mountains' relief on the moon is.", 0, 300, 100),
			pct(U + "eclipseGlow", "Brillo del horizonte en totalidad", "Totality horizon glow", "El tenue resplandor color melocotón en todo el horizonte durante la totalidad de un eclipse de sol. 0 = cielo de noche.",
				"The faint peach glow all round the horizon during a total solar eclipse. 0 = plain night sky.", 0, 300, 100),
			pct(U + "eclipseMetal", "Luz metálica del eclipse", "Eclipse metallic light", "La luz fría y plateada, con menos color, mientras el sol es una media luna fina. 0 = sin cambio.",
				"The cool, silvery, less colourful light while the sun is a thin crescent. 0 = no change.", 0, 300, 100),
			pct(U + "eclipseSharp", "Sombras nítidas en eclipses", "Sharper shadows in eclipses", "Cuánto se afilan los bordes de las sombras a medida que la luna tapa el sol. 0 = sin cambio.",
				"How much shadow edges sharpen as the moon covers the sun. 0 = no change.", 0, 100, 100),
			toggle(U + "eclipseCrescents", "Sombras en media luna", "Crescent shadows", "Los huecos entre las hojas proyectan lunas crecientes de luz durante un eclipse parcial.",
				"Gaps in the leaves throw crescents of light during a partial eclipse.", true),
			toggle(U + "eclipseBestSpot", "Eclipses desde el mejor lugar", "Eclipses from the best spot",
				"Solo en el modo Realista. Los eclipses de sol se ven como desde el mejor punto de la Tierra: los totales y anulares de verdad lo son también en el juego. No = vistos desde el centro de la Tierra.",
				"Realistic mode only. Solar eclipses are seen as from the best place on Earth: real total and annular ones are so in game too. Off = seen from the Earth's centre.", true),
			pct(U + "sunSize", "Tamaño del sol", "Sun size", "Tamaño del disco del sol (las sombras no cambian).", "Size of the sun's disc (shadows don't change).", 25, 400, 100),
			pct(U + "moonSize", "Tamaño de la luna", "Moon size", "Tamaño del disco de la luna.", "Size of the moon's disc.", 25, 400, 100),
			pct(U + "moonHalo", "Halo de la luna", "Moon halo", "El resplandor alrededor de la luna.", "The glow around the moon.", 0, 400, 100),
			choice(ShadeBloodMoon.KEY, "Luna de sangre", "Blood moon", "Algunas noches de luna llena, la luna se vuelve roja y su luz tiñe el paisaje.",
				"On some full moon nights the moon turns red and its light colours the land.", new String[] {"off", "rare", "often", "always"},
				new String[] {"Nunca", "Pocas", "Frecuentes", "Cada luna llena"}, new String[] {"Never", "Rare", "Often", "Every full moon"}, () -> 0),
			toggle("mcopt.shade.stars", "Cielo propio", "Shader sky", "Estrellas y Vía Láctea del shader. No = las de Minecraft (y también su luna, salvo que elijas Luna del shader).",
				"The shader's stars and Milky Way. Off = Minecraft's stars (and its moon too, unless you set Shader moon).", true),
			toggle("mcopt.shade.sun", "Sol del shader", "Shader sun", "El disco del sol del shader. No = el sol de Minecraft o de tu resource pack.",
				"The shader's sun disc. Off = Minecraft's sun, or your resource pack's.", true),
			// (pack moon) unset, the moon follows "Shader sky", which decided it before this option existed (ShadeLook.ownMoon)
			toggle("mcopt.shade.moon", "Luna del shader", "Shader moon", "La luna con fases del shader. No = la luna de Minecraft o de tu resource pack, bajo las estrellas del shader.",
				"The shader's moon with phases. Off = Minecraft's moon, or your resource pack's, under the shader's stars.", () -> Live.b("mcopt.shade.stars", ShadeConfig.STARS)),
			num("mcopt.shade.sunTexGain", "Brillo del sol del pack", "Pack sun brightness", "Brillo del sol de Minecraft o de tu resource pack (con Sol del shader en No).",
				"Brightness of Minecraft's or your resource pack's sun (Shader sun off).", 1, 400, () -> 15, 1, ""),
			pct("mcopt.shade.moonTexGain", "Brillo de la luna del pack", "Pack moon brightness", "Brillo de la luna de Minecraft o de tu resource pack (con Luna del shader en No).",
				"Brightness of Minecraft's or your resource pack's moon (Shader moon off).", 10, 1000, 100));

		page("Agua", "Water", "Color, olas, reflejos, espuma y vista bajo el agua.", "Colour, waves, reflections, foam and underwater view.",
			choice("mcopt.shade.water.color", "Color", "Colour", "Natural: el color de cada bioma, como en Minecraft. Los demás: el mismo color en todo el mundo.",
				"Natural: each biome's colour, as in Minecraft. The others: one colour everywhere.", new String[] {"natural", "blue", "turquoise", "green", "clear"},
				new String[] {"Natural", "Azul", "Turquesa", "Verde", "Cristalina"}, new String[] {"Natural", "Blue", "Turquoise", "Green", "Clear"}, () -> 0),
			// (1.2.9, issue #68) ShadeWater.fast: Fast = its own lighter water variant; Auto = Fast on GPUs of 8 cores or fewer
			choice("mcopt.shade.water.quality", "Calidad del agua", "Water quality",
				"Rápida: agua más ligera, sin reflejo del paisaje (más FPS en Macs pequeñas). Media: refleja el cielo y las nubes, pero no el paisaje. Auto: Rápida en Macs con 8 núcleos de GPU o menos.",
				"Fast: lighter water, no scene reflections (more FPS on small Macs). Medium: reflects the sky and clouds but not the landscape. Auto: Fast on Macs with 8 or fewer GPU cores.",
				new String[] {"fast", "medium", "normal", "auto"}, new String[] {"Rápida", "Media", "Normal", "Auto"}, new String[] {"Fast", "Medium", "Normal", "Auto"},
				() -> ShadeSettings.menuTier() == 0 ? (mcopt.metal.Profile.smallGpu() ? 0 : 1) : 2),
			pctInt("mcopt.shade.water.clarity", "Transparencia", "Clarity", "Qué tan lejos se ve dentro del agua.", "How far you can see into the water.", 25, 300, 100),
			pct("mcopt.shade.waterWaves", "Olas", "Waves", "La altura de las olas.", "How high the waves are.", 0, 200, 100),
			pct("mcopt.shade.water.swell", "Oleaje", "Swell", "Olas largas en mar abierto; lagos y ríos quedan tranquilos. 0 = como antes (más FPS mirando el mar).",
				"Long waves on open water; lakes and rivers stay calm. 0 = as before (more FPS facing the sea).", 0, 200, 130),
			pct(U + "waveSpeed", "Ritmo de olas", "Wave speed", "Qué tan rápido se mueve el agua.", "How fast the water moves.", 0, 300, 100),
			pct("mcopt.shade.waterReflect", "Reflejos", "Reflections", "Qué tanto refleja el agua.", "How strongly the water reflects.", 0, 200, 100),
			toggle(U + "ssr", "Reflejo del paisaje", "Scene reflections", "El agua refleja montañas, árboles y nubes en pantalla. No = solo el cielo (más FPS junto a lagos).",
				"Water mirrors hills, trees and clouds on screen. Off = sky only (more FPS around lakes).", true),
			num("mcopt.shade.ssrDist", "Alcance reflejo", "Mirror reach", "Hasta dónde busca qué reflejar.", "How far it looks for things to mirror.", 32, 1024,
				() -> 512, 1, ""),
			// (1.2.7 candidate 8) the reflections' panorama (ShadeWaterPano.on, live): what mirrors past the screen's sides
			toggle("mcopt.shade.water.reflSides", "Reflejo a los lados", "Side reflections",
				"Cuando lo reflejado queda fuera de la pantalla por un lado, el reflejo sigue con lo que viste hace poco. No = ahí se refleja solo el cielo (un poco más de FPS con mucha agua).",
				"When what is mirrored is off screen past a side, the reflection continues with what you saw a moment ago. Off = only the sky there (a little more FPS with a lot of water).",
				true),
			pct(U + "glint", "Destello del sol", "Sun glint", "El brillo del sol sobre las olas.", "The sun's sparkle on the waves.", 0, 300, 100),
			pct(U + "caustics", "Cáusticas", "Caustics", "Las líneas de luz en el fondo.", "The light patterns on the bottom.", 0, 200, 100),
			pct(U + "foam", "Espuma", "Foam", "La espuma en las orillas.", "The foam along the shore.", 0, 300, 100),
			pct(U + "refraction", "Refracción", "Refraction", "Cuánto se deforma el fondo por las olas.", "How much the waves bend the bottom.", 0, 300, 100),
			pctOf("mcopt.shade.water.falls", "Cascadas", "Waterfalls", "Olas en las cascadas y agua blanca en las corrientes.",
				"Ripples on waterfalls and white water in currents.", 0, 200, () -> 100, 1f),
			pctOf("mcopt.shade.water.torchCaustics", "Cáusticas antorcha", "Torch caustics", "Las líneas de luz de las antorchas bajo el agua.",
				"Torch light patterns under water.", 0, 200, () -> 100, 1f),
			pct(U + "underwaterView", "Vista bajo el agua", "Underwater view", "Qué tan lejos se ve cuando estás bajo el agua.", "How far you can see while under water.", 25, 400, 100),
			// (issue #218) 1 = the real window; 0 opens it out to the horizon (water.metal shadeWaterBelow)
			pct("mcopt.shade.water.snell", "Ventana de Snell", "Snell's window",
				"Bajo el agua, el círculo por donde se ve el cielo, con un espejo alrededor. 100% = como en la realidad; al bajarlo el borde se abre y se suaviza, y en 0% ves hacia arriba sin el espejo.",
				"Under water, the circle you see the sky through, with a mirror around it. 100% = as in real life; lower opens and softens its edge, and at 0% you see up without the mirror.",
				0, 100, 100),
			h("Estela", "Wake"),
			toggle("mcopt.shade.water.wakeOn", "Estela del jugador", "Player wake",
				"Dejas ondas al caminar por el agua, saltar al agua o navegar en barco. Apagado por defecto.",
				"Walking through water, jumping in or sailing a boat leaves ripples. Off by default.", false),
			pct("mcopt.shade.water.wake", "Fuerza de la estela", "Wake strength", "Qué tan marcadas son las ondas. 0 = apagado.", "How pronounced the ripples are. 0 = off.", 0, 300, 100),
			pct("mcopt.shade.water.wakeSize", "Tamaño de la estela", "Wake size", "Qué tan grande es la huella que dejas.", "How big a footprint you leave.", 25, 300, 100),
			pct("mcopt.shade.water.wakeSpeed", "Velocidad de ondas", "Ripple speed", "Qué tan rápido viajan las ondas.", "How fast the ripples travel.", 25, 200, 100),
			pct("mcopt.shade.water.wakeLife", "Duración de ondas", "Ripple duration", "Cuánto tardan en apagarse las ondas.", "How long the ripples take to die out.", 25, 300, 100),
			pct("mcopt.shade.water.splash", "Chapuzón", "Splash", "El golpe al entrar o salir del agua. 0 = sin chapuzón.", "The splash when entering or leaving the water. 0 = none.", 0, 300, 100),
			toggle("mcopt.shade.glossy", "Vidrio reflejante", "Glossy glass", "El vidrio de color, el hielo, el slime y la miel reflejan como el agua.",
				"Stained glass, ice, slime and honey reflect like water.", false).restart(),
			choice("mcopt.shade.water.style", "Estilo del agua", "Water style", "Photon: superficie lisa como espejo. Píxeles: ondas en cuadritos.",
				"Photon: a smooth mirror surface. Pixel: blocky ripples.", new String[] {"photon", "m21"}, new String[] {"Photon", "Píxeles"},
				new String[] {"Photon", "Pixel"}, () -> 0).restart());

		page("Fantasía", "Fantasy", "Pincel de pintura, luz dorada con sombras violetas y neblina en los valles.",
			"Painterly brush, golden light with violet shade, and mist in the valleys.",
			h("Pintura", "Painting"),
			pctOf(Fantasy.PAINTERLY, "Pincel de pintura", "Painterly brush",
				"Pinta el mundo con pinceladas anchas, como un cuadro. 0% = apagado (no cuesta nada); al subirlo se activa al instante.",
				"Paints the world with broad strokes, like a painting. 0% = off (costs nothing); raising it turns it on live.",
				0, 100, () -> 0, 1f),
			num(Fantasy.KEY + ".brush", "Grosor del pincel", "Brush size",
				"El radio de la pincelada en píxeles. Más grande: más abstracto. Se reduce con la distancia para que las lomas lejanas se lean.",
				"The stroke's radius in pixels. Bigger: more abstract. It shrinks with distance so far hillsides stay readable.",
				20, 50, () -> 30, 10, " px"),
			pctOf(Fantasy.KEY + ".grain", "Grano de papel", "Paper grain", "La textura de papel que se mezcla con la pintura.",
				"The paper texture mixed into the paint.", 0, 100, () -> 35, 1f),
			num(Fantasy.KEY + ".paintFade", "Distancia del pincel", "Brush distance",
				"La distancia (en bloques) a la que el pincel se reduce del todo; más lejos no se pinta.",
				"The distance (in blocks) where the brush has shrunk to its smallest; farther terrain is not painted.",
				16, 512, () -> 96, 1, ShadeOption.BLOCKS),
			h("Cielo pintado", "Painted sky"),
			pctOf(Fantasy.KEY + ".paintedSky", "Cielo pintado", "Painted sky",
				"Pinta el cielo con pinceladas que barren la bóveda, como un cuadro. El cielo no lo puede pintar el pincel del "
					+ "mundo (es liso, y el pincel no tiene nada a qué agarrarse), así que este usa su propio trazo. "
					+ "0% = apagado.",
				"Paints the sky with strokes sweeping across the dome, like a painting. The world's brush cannot paint the sky "
					+ "(it is smooth, and the brush has nothing to follow), so this uses its own stroke. 0%: off.",
				0, 100, () -> 0, 1f),
			num(Fantasy.KEY + ".paintedSkyStrokes", "Pinceladas", "Strokes",
				"Cuántas pinceladas hay entre el horizonte y el cenit. Menos = más anchas.",
				"How many strokes lie between the horizon and the zenith. Fewer = broader.",
				2, 40, () -> 9, 1, ""),
			pctOf(Fantasy.KEY + ".paintedSkyWander", "Desvío del trazo", "Stroke wander",
				"Cuánto se desvían los bordes de las pinceladas al rodear la bóveda. 0% = líneas exactas (parece un mapa); "
					+ "100% = muy sueltas, como pintadas a mano.",
				"How much the strokes' edges drift as they curve around the dome. 0%: exact lines (it reads as a map); "
					+ "100%: very loose, like paint laid by hand.",
				0, 100, () -> 50, 1f),
			h("Luz de fantasía", "Fantasy light"),
			pctOf(Fantasy.KEY + ".softness", "Suavidad de la luz", "Light softness",
				"Qué tan suave es la línea entre el sol y la sombra. 100%: un degradado suave; 0%: el corte de siempre. Solo con el estilo Fantasía.",
				"How soft the line between sunlight and shade is. 100%: a soft gradient; 0%: the usual cutoff. Only with the Fantasy style.",
				0, 100, () -> 100, 1f),
			pctOf(Fantasy.KEY + ".shadowTint", "Sombra violeta", "Violet shade",
				"Cuánto tinte violeta-azulado tiene la parte que el sol no toca. 0%: gris, como siempre. Solo con el estilo Fantasía.",
				"How much violet-blue tint the part the sun doesn't reach has. 0%: grey, as before. Only with the Fantasy style.",
				0, 100, () -> 100, 1f),
			pctOf(Fantasy.KEY + ".blockLight", "Alcance de las luces", "Light reach",
				"Qué tan lejos llega la luz de antorchas y linternas y cuánto color dan las de color. 0%: como siempre. Solo con el estilo Fantasía.",
				"How far torches and lanterns reach and how much colour the coloured lights give. 0%: as before. Only with the Fantasy style.",
				0, 100, () -> 100, 1f),
			pctOf(Fantasy.KEY + ".mist", "Neblina en los valles", "Valley mist",
				"Cuánto baja y sube la neblina del suelo: 100% la junta en ríos, valles y bosques. 0%: como siempre. Solo con el estilo Fantasía.",
				"How far the ground mist drops and rises: 100% gathers it in rivers, valleys and forests. 0%: as before. Only with the Fantasy style.",
				0, 100, () -> 100, 1f),
			pctOf(Fantasy.KEY + ".pastelSky", "Cielo pastel", "Pastel sky",
				"Le quita color al cielo hacia un pastel pálido y alto: el azul profundo se vuelve lila claro y el atardecer "
					+ "rosado sigue siendo rosado, pero suave. Casi no cambia el brillo; lo que cambia es el color. Se refleja "
					+ "también en el agua y en la niebla. 0%: el cielo de siempre. Solo con el estilo Fantasía.",
				"Pulls the colour out of the sky toward a pale, high pastel: a deep blue becomes a light lilac, and a sunset still "
					+ "reads pink, only softer. It barely moves the brightness; what moves is the colour. The water's reflections "
					+ "and the fog follow it. 0%: the usual sky. Only with the Fantasy style.",
				0, 100, () -> 0, 1f),
			h("Color", "Colour"),
			pctOf(Fantasy.KEY + ".sunColor", "Oro del sol", "Golden sunlight",
				"Cuánto más cálida y fuerte es la luz directa del sol de día. 0%: la luz de siempre. Solo con el estilo Fantasía.",
				"How much warmer and stronger the direct sunlight gets by day. 0%: the usual light. Only with the Fantasy style.",
				0, 100, () -> 100, 1f),
			h("Acabado de pintura", "Painted finish"),
			pctOf(Fantasy.KEY + ".splitTone", "Sombras frías, luces cálidas", "Cool shade, warm light",
				"Tiñe las sombras de azul-violeta y las luces de dorado, como un pintor que mezcla azul en lo oscuro y ocre en lo claro. "
					+ "Mantiene el brillo, así que cambia el color y no la exposición. 0%: apagado. Solo con el estilo Fantasía.",
				"Tints the shadows blue-violet and the highlights gold, the way a painter mixes blue into the darks and ochre into the lights. "
					+ "Keeps the brightness, so it shifts colour and not exposure. 0% = off. Only with the Fantasy style.",
				0, 100, () -> 45, 1f),
			pctOf(Fantasy.KEY + ".shadowLift", "Negros levantados", "Lifted blacks",
				"Levanta el negro más oscuro hacia un gris de pintura, para que las sombras tengan detalle en vez de aplastarse. "
					+ "0%: negro puro. Solo con el estilo Fantasía.",
				"Lifts the darkest black toward a paint-like grey, so shadows keep detail instead of crushing. "
					+ "0%: pure black. Only with the Fantasy style.",
				0, 400, () -> 160, 1f),
			pctOf(Fantasy.KEY + ".bloomVignette", "Borde luminoso", "Glowing border",
				"El viñeteado no oscurece lo que brilla: una antorcha o una linterna en la orilla de la vista conserva su resplandor. "
					+ "0%: viñeteado normal. Solo con el estilo Fantasía.",
				"The vignette spares what glows: a torch or a lantern at the edge of the view keeps its glow. "
					+ "0%: the usual vignette. Only with the Fantasy style.",
				0, 100, () -> 70, 1f),
			h("Magia", "Magic"),
			pctOf(Fantasy.KEY + ".iridescence", "Borde iridiscente", "Iridescent rim",
				"Una orla de arcoíris en el borde de las siluetas, del cian al violeta: la piedra y las hojas se ven como cristal. "
					+ "0%: apagado. Solo con el estilo Fantasía.",
				"A rainbow edge around every silhouette, from cyan to violet: stone and leaves read as crystal. "
					+ "0%: off. Only with the Fantasy style.",
				0, 100, () -> 50, 1f),
			pctOf(Fantasy.KEY + ".bloomDispersion", "Halo mágico", "Magic halo",
				"El resplandor de las luces se abre en un arcoíris y deja rayas de estrella. 0%: el halo de siempre. Solo con el estilo Fantasía.",
				"The glow of the lights opens into a rainbow and leaves starburst streaks. 0%: the usual halo. Only with the Fantasy style.",
				0, 100, () -> 50, 1f),
			pctOf(Fantasy.KEY + ".mistGlow", "Neblina luminosa", "Glowing mist",
				"El aire de la neblina brilla con luz propia, violeta, en vez de gris. Cuanto más brilla la niebla entera, más se "
					+ "lava el aire y más se ve. Las motas azules no necesitan esto: son luces dentro de la niebla. "
					+ "0%: apagado (el perfil Fantasía lo trae así). Solo con el estilo Fantasía.",
				"The mist's air glows with a violet light of its own instead of reading grey. The higher it is the more the whole "
					+ "medium is washed with light. The blue motes don't need it: they are lights inside the fog. "
					+ "0%: off (the Fantasy profile ships it that way). Only with the Fantasy style.",
				0, 100, () -> 0, 1f),
			pctOf(Fantasy.KEY + ".motes", "Motas azules", "Blue motes",
				"Pequeños puntos de luz azul dentro de la niebla. Cada mota alumbra la niebla que la rodea, la niebla de delante "
					+ "la atenúa y el resplandor la recoge. 0%: apagado. Solo con el estilo Fantasía.",
				"Small blue points of light inside the fog. Each mote lights the fog around it, the fog in front of it dims it, "
					+ "and the bloom picks the bright ones up. 0%: off. Only with the Fantasy style.",
				0, 100, () -> 0, 1f));
		page("Clima", "Weather", "Suelo mojado, charcos, nieve, lluvia y relámpagos.", "Wet ground, puddles, snow, rain and lightning.",
			choice(U + "rainStyle", "Estilo de lluvia", "Rain style", "Solo cambia la lluvia que cae.", "Changes only the falling rain.",
				new String[] {"soft", "classic", "detailed", "off"}, new String[] {"Suave", "Clásica", "Detallada", "Apagada"},
				new String[] {"Soft", "Classic", "Detailed", "Off"}, () -> 0),
			toggle("mcopt.shade.rainSlant", "Lluvia inclinada", "Slanted rain", "La lluvia se inclina con el viento.", "Rain leans with the wind.", true),
			pctInt(U + "rainSplashes", "Salpicaduras", "Rain splashes", "Con qué frecuencia salpican las gotas al tocar el suelo.",
				"How often raindrops splash on the ground.", 0, 100, 50),
			pctInt(U + "rainRipples", "Ondas de lluvia", "Rain ripples", "Intensidad de las ondas que deja la lluvia en charcos y agua.",
				"Strength of rain rings on puddles and water.", 0, 100, 35),
			pct(U + "wetness", "Suelo mojado", "Wet ground", "Qué tan mojado se ve todo con la lluvia.", "How wet things look in the rain.", 0, 200, 100),
			pct(U + "puddles", "Charcos", "Puddles", "Cuántos charcos se forman.", "How many puddles form.", 0, 200, 100),
			pct(U + "rainbow", "Arcoíris", "Rainbow", "El arcoíris que sale después de la lluvia, con el sol bajo y a tu espalda. 0 = ninguno.",
				"The rainbow that comes out after rain, with a low sun behind you. 0 = none.", 0, 200, 100),
			pct("mcopt.shade.rainbow.secondChance", "Arcoíris doble", "Double rainbow",
				"Probabilidad de un segundo arco. 100% conserva el arco doble de siempre. Con menos, solo destaca si el primero brilla.",
				"Chance of a second bow. 100% keeps the usual double rainbow. At lower settings it takes a bright rainbow to see the second bow.", 0, 100, 100),
			pct("mcopt.shade.rainbow.feet", "Extremos del arcoíris", "Rainbow fade",
				"Cuánto se pierden los extremos del arcoíris en la bruma del horizonte y sobre el terreno lejano.",
				"How much the ends of the rainbow fade into the haze at the horizon and over distant land.", 0, 100, 0),
			pct("mcopt.shade.rainbow.shadows", "Arcoíris en sombra", "Rainbow shadows",
				"Cuánto se atenúa el arcoíris donde las nubes tapan el sol. Al 0% mantiene su brillo. Requiere sombras de nubes.",
				"How much the rainbow dims where clouds block the sun. 0% keeps it bright. Requires cloud shadows.", 0, 100, 0),
			pct(U + "snow", "Nieve acumulada", "Snow cover", "Cuánta nieve se junta al nevar.", "How much snow builds up.", 0, 200, 100),
			pct("mcopt.shade.snowGlow", "Brillo de la nieve", "Snow glow",
				"La nieve acumulada refleja más luz al atardecer y toma un tono azul a contraluz.",
				"Snow cover stays bright at sunset and takes on a blue tint when backlit.", 0, 300, 0),
			toggle("mcopt.shade.wetAll", "Todo se moja", "Everything gets wet", "Con lluvia, todo el suelo al aire libre se moja (no solo los charcos).",
				"In rain all open ground gets wet (not just puddles).", true),
			toggle("mcopt.shade.wetWalls", "Paredes mojadas", "Wet walls", "Las paredes también se oscurecen con la lluvia.", "Walls darken in the rain too.", true),
			pctOf("mcopt.shade.wetDark", "Oscurecer mojado", "Wet darkening", "Qué tanto se oscurece lo mojado.", "How much wet things darken.", 0, 250, () -> 100, 0.002f),
			pctOf("mcopt.shade.weatherTime", "Secado", "Drying speed", "Qué tan rápido se moja y se seca todo.",
				"How fast things get wet and dry.", 10, 1000, () -> 100, 1f),
			toggle("mcopt.shade.lightning", "Luz de relámpagos", "Lightning light", "Los relámpagos iluminan el paisaje.", "Lightning lights up the land.", true),
			num("mcopt.shade.flashLight", "Brillo relámpagos", "Lightning brightness", "Qué tan fuerte iluminan.", "How strongly they light things.", 0, 100, () -> 50, 10, ""),
			toggle("mcopt.shade.snowLine", "Nieve solo en lo alto", "Snow only up high", "En biomas templados, nieva solo arriba de la línea de nieve.",
				"In temperate biomes snow only falls above the snow line.", true));

		// (1.2.7, issue #18) waving foliage (ShadeFoliage, own/terrain.metal ownSway)
		page("Vegetación", "Foliage", "Hojas, pasto y flores que se mueven con el viento.", "Leaves, grass and flowers moving in the wind.",
			pct("mcopt.shade.foliage.leaves", "Hojas al viento", "Waving leaves", "Cuánto se mueven las hojas y enredaderas. 0 = quietas.",
				"How much leaves and vines move. 0 = still.", 0, 300, 100),
			pct("mcopt.shade.foliage.plants", "Plantas al viento", "Waving plants", "Cuánto se mecen el pasto, las flores y los cultivos. 0 = quietos.",
				"How much grass, flowers and crops sway. 0 = still.", 0, 300, 100),
			toggle("mcopt.shade.foliage.push", "Pasto que se aparta", "Plants make way", "El pasto y las flores se hacen a un lado cuando pasas tú o un animal.",
				"Grass and flowers bend aside as you or a mob walk through.", true),
			// (issue #174) the firefly bush and its fireflies (ShadeFireflies)
			h("Luciérnagas", "Fireflies"),
			toggle(ShadeFireflies.KEY, "Luciérnagas", "Fireflies",
				"Las luciérnagas y los puntos de luz de su arbusto brillan en verde amarillento. No: ámbar, como iluminadas por una antorcha. Requiere Mobs iluminados.",
				"Fireflies and the points of light of their bush glow yellow green. Off: amber, as if lit by a torch. Requires Lit mobs.", false),
			toggle(ShadeFireflies.KEY + ".blink", "Parpadeo", "Blinking",
				"Cada luciérnaga se enciende y se apaga a su propio ritmo. No: luz continua, y los arbustos parpadean todos a la vez.",
				"Each firefly lights up and goes dark at its own pace. Off: steady light, and the bushes blink all together.", true),
			pct(ShadeFireflies.KEY + ".blinkSpeed", "Velocidad", "Speed", "Qué tan rápido se encienden y se apagan. Bajo: un vaivén lento; alto: destellos.",
				"How fast they light up and go dark. Low: a slow swell and fade; high: flashes.", 10, 300, 30),
			pct(ShadeFireflies.KEY + ".brightness", "Brillo", "Brightness", "Qué tan fuerte brillan.", "How brightly they glow.", 10, 100, 100),
			num(ShadeFireflies.KEY + ".height", "Altura de vuelo", "Flight height",
				"Hasta qué altura sobre su arbusto vuelan. 5 bloques: como en el juego, donde muchas se ven contra el cielo.",
				"How high above their bush they fly. 5 blocks: as in the game, where many are seen against the sky.", 10, 50, () -> 20, 10,
				ShadeOption.BLOCKS));

		// Mobs that give their own light and the glow squid's look (ShadeSelfLit,
		// shade_selflit.metal). The defaults are the module's own; a strength whose unit says nothing (the glows, the patches,
		// the band) is shown as a share of its default, the rest as the value itself.
		page("Mobs", "Mobs", "Los colores de los mobs que brillan y el aspecto del calamar luminoso.",
			"The colours of mobs that glow and the glow squid's look.",
			h("Luz propia", "Own light"),
			toggle(ShadeSelfLit.KEY, "Colores propios", "Own colours",
				"El calamar luminoso, el allay, el vex y otros mobs que brillan conservan sus colores. No: se tiñen de ámbar, como iluminados por una antorcha.",
				"Glow squids, allays, vexes and other mobs that glow keep their own colours. Off: they are tinted amber, as if lit by a torch.", true),
			pct(ShadeSelfLit.KEY + ".gain", "Brillo", "Brightness", "Qué tan fuerte es su luz propia.", "How bright their own light is.",
				10, 300, Math.round(ShadeSelfLit.GAIN * 100f)),
			h("Calamar luminoso", "Glow squid"),
			toggle(ShadeSelfLit.SQUID, "Bioluminiscencia", "Bioluminescence",
				"Cuerpo azul translúcido, con manchas magenta y verdes que se desplazan y luces que se encienden y se apagan. No: su textura original.",
				"A clear blue body with drifting patches of magenta and green, and lights that come and go. Off: its original texture.", false)
				.restart(),
			pct(ShadeSelfLit.SQUID + ".speed", "Velocidad", "Speed",
				"Qué tan rápido cambian sus luces y sus colores. 0 %: quietos.",
				"How fast its lights and colours change. 0%: still.", 0, 400, Math.round(ShadeSelfLit.SPEED * 100f)),
			pct(ShadeSelfLit.SQUID + ".opacity", "Opacidad a oscuras", "Opacity in the dark",
				"Cuánto tapa su cuerpo lo que hay detrás donde casi sólo se ve su propia luz: en la oscuridad. 100 %: sólido.",
				"How much its body hides what is behind it where its own light is nearly all one sees: in the dark. 100%: solid.",
				10, 100, Math.round(ShadeSelfLit.OPACITY * 100f)),
			pct(ShadeSelfLit.SQUID + ".dayOpacity", "Opacidad con luz", "Opacity in light",
				"Cuánto tapa su cuerpo lo que hay detrás de día y cerca de otras luces. 100 %: sólido.",
				"How much its body hides what is behind it by day and near other lights. 100%: solid.",
				10, 100, Math.round(ShadeSelfLit.DAY_OPACITY * 100f)),
			pct(ShadeSelfLit.SQUID + ".blur", "Desenfoque", "Blur",
				"Cuánto se desenfoca lo que se ve a través de su cuerpo donde le da la luz, como a través de un vidrio esmerilado. En la oscuridad nunca se desenfoca. 0 %: nítido, y con luz su cuerpo sólo es translúcido cuando estás en el agua con él.",
				"How blurred what shows through its body is where light falls on it, as through frosted glass. In the dark it is never blurred. 0%: sharp, and a lit body is clear only when you are in the water with it.",
				0, 100, Math.round(ShadeSelfLit.BLUR * 100f)),
			pctOf(ShadeSelfLit.SQUID + ".body", "Brillo del cuerpo", "Body glow", "Qué tan fuerte brilla su cuerpo.", "How strongly its body glows.",
				0, 400, () -> 100, ShadeSelfLit.BODY),
			pctOf(ShadeSelfLit.SQUID + ".spots", "Puntos de luz", "Light spots",
				"Qué tan fuertes son sus puntos de luz: las manchas claras, los ojos y las puntas de los tentáculos.",
				"How bright its light spots are: the pale spots, the eyes and the tips of its tentacles.", 0, 400, () -> 100, ShadeSelfLit.SPOTS),
			pct(ShadeSelfLit.SQUID + ".iridescence", "Iridiscencia", "Iridescence",
				"Cuánto reemplazan el azul, el magenta y el verde al turquesa de su textura. 0 %: el color original.",
				"How far blue, magenta and green replace its texture's teal. 0%: the original colour.",
				0, 100, Math.round(ShadeSelfLit.IRIDESCENCE * 100f)),
			pct(ShadeSelfLit.SQUID + ".rim", "Contorno", "Outline glow", "Brillo extra en sus contornos y donde el cuerpo se ve de canto.",
				"Extra glow along its outlines and where the body is seen edge-on.", 0, 100, Math.round(ShadeSelfLit.RIM * 100f)),
			pctOf(ShadeSelfLit.SQUID + ".magenta", "Manchas magenta", "Magenta patches", "Cuánto magenta hay sobre el azul. 0 %: nada.",
				"How much magenta there is over the blue. 0%: none.", 0, 200, () -> 100, ShadeSelfLit.MAGENTA),
			pctOf(ShadeSelfLit.SQUID + ".green", "Manchas verdes", "Green patches", "Cuánto verde hay sobre el azul. 0 %: nada.",
				"How much green there is over the blue. 0%: none.", 0, 200, () -> 100, ShadeSelfLit.GREEN),
			pct(ShadeSelfLit.SQUID + ".pulse", "Pulso de luz", "Pulsing",
				"Cuánto varían sus luces: la respiración lenta del cuerpo, los puntos que se encienden y se apagan, los destellos. 0 %: luz fija.",
				"How much its lights vary: the body's slow breathing, the spots coming and going, the glints. 0%: steady light.",
				0, 100, Math.round(ShadeSelfLit.PULSE * 100f)),
			pctOf(ShadeSelfLit.SQUID + ".wave", "Franja de luz", "Light band",
				"La franja de luz que de vez en cuando recorre su cuerpo y sus tentáculos.",
				"The band of light that runs down its body and tentacles now and then.", 0, 200, () -> 100, ShadeSelfLit.WAVE));

		page("Nether y End", "Nether and End", "Luz y cielo de las otras dimensiones.", "Light and sky of the other dimensions.",
			toggle("mcopt.shade.dims.pause", "Efectos Nether/End", "Nether/End effects", "Luz, niebla y cielo propios del shader en el Nether y el End.",
				"The shader's own light, fog and sky in the Nether and the End.", true, true),
			choice("mcopt.shade.dims.netherLight", "Luz del Nether", "Nether lighting", "Completa: luz por píxel. Rápida: la del juego.", "Full: per-pixel light. Fast: the game's.",
				new String[] {"full", "vanilla"}, new String[] {"Completa", "Rápida"}, new String[] {"Full", "Fast"}, () -> 0),
			pct(U + "netherLight", "Luz del ambiente", "Ambient light", "La luz general del Nether.", "The Nether's overall light.", 0, 300, 100),
			pct(U + "lavaGlow", "Brillo de la lava", "Lava glow", "La luz de los mares de lava hacia arriba.", "The lava seas' light upward.", 0, 300, 100),
			toggle("mcopt.shade.dims.motes", "Partículas visibles", "Visible particles", "Las esporas y cenizas oscuras se ven mejor.", "Dark spores and ash stay visible.", true),
			pct(U + "endLight", "Luz del End", "End light", "La luz general del End.", "The End's overall light.", 0, 300, 100),
			pct(U + "endSky", "Cielo del End", "End sky", "Brillo del cielo del End.", "How bright the End's sky is.", 0, 300, 100),
			pct("mcopt.shade.endGalaxies", "Galaxias del End", "End galaxies",
				"Brillo de dos galaxias que giran lentamente en el cielo del End.",
				"Brightness of two slowly turning galaxies in the End sky.", 0, 200, 100),
			choice("mcopt.shade.blackHole", "Agujero negro", "Black hole",
				"La estrella oscura del End se vuelve un agujero negro, con su disco de acreción y la luz que curva.",
				"The End's dark star becomes a black hole, with its accretion disk and the light it bends.", new String[] {"off", "small", "large"},
				new String[] {"No", "Pequeño", "Grande"}, new String[] {"Off", "Small", "Large"}, () -> 0),
			pct(U + "blackHoleDisk", "Brillo del disco", "Disk brightness", "Qué tan brillante es el disco del agujero negro.",
				"How bright the black hole's disk is.", 0, 400, 100),
			toggle("mcopt.shade.media", "En lava o nieve", "Inside lava or snow", "Efecto al tener la cabeza dentro de lava o nieve en polvo.",
				"The effect with your head inside lava or powder snow.", true));

		page("Niebla Nether/End", "Nether/End fog", "Niebla del Nether, capas de niebla del End y vacío bajo las islas.",
			"Nether fog, layered End fog and the void beneath the islands.",
			h("Nether", "Nether"),
			pct(U + "netherFog", "Niebla del Nether", "Nether fog", "Qué tan espesa es la niebla del Nether.", "How thick the Nether's fog is.", 0, 300, 100),
			pct(U + "netherFogGlow", "Brillo de la niebla", "Fog glow", "Qué tanto brilla la niebla del Nether.", "How much the Nether's fog glows.", 0, 300, 100),
			toggle("mcopt.shade.netherShimmer", "Calor sobre la lava", "Heat shimmer", "El aire caliente ondula a lo lejos.", "Hot air shimmers in the distance.", () -> ShadeSettings.menuTier() >= 2),
			h("End", "End"),
			pct(U + "endFog", "Niebla del End", "End fog", "Qué tan espesa es la niebla del End.", "How thick the End's fog is.", 0, 300, 100),
			pct("mcopt.shade.dims.endFog", "Aire del End", "End void air",
				"El aire del End en capas: morado oscuro a la altura de las islas y apagado por debajo, para que el vacío tenga "
					+ "profundidad. 0 = el aire liso de antes.",
				"The End's air in layers: dark purple at island height, fading below them, so the void reads deep. "
					+ "0 = the flat air of before.",
				0, 200, 100),
			pct("mcopt.shade.endVoid", "Tormenta del End", "End storm",
				"La tormenta del End: nubes y jirones de gris pizarra e índigo que giran alrededor de la isla principal, cubren "
					+ "los pilares y disuelven las islas lejanas. Cuesta unos 6 ms de la pasada del cielo a 4K. 0 = sin ella.",
				"The End's storm: slate and indigo clouds and wisps swirling around the main island, wrapping the pillars and "
					+ "dissolving the outer islands. Costs about 6 ms of the sky pass at 4K. 0 = none.",
				0, 200, 100));

		page("Rendimiento", "Performance", "Resolución dinámica, FPS objetivo, calidad de reflejos y compatibilidad.",
			"Dynamic resolution, target FPS, reflection quality and compatibility.",
			h("Velocidad", "Speed"),
			// (1.2.4, issue #10) the pause menu's Resolution button here too: a share of the output (ShadeResolution, live)
			choice("mcopt.shade.resolution", "Resolución interna", "Internal resolution",
				"En % de la Salida (67% = la calidad de MetalFX, 50% = rendimiento). Auto: la resolución dinámica decide. También en el menú de pausa.",
				"As a % of the Output (67% = MetalFX's Quality, 50% = Performance). Auto: dynamic resolution decides. Also in the pause menu.",
				ShadeResolution.VALUES, new String[] {"Auto", "Nativa", "85%", "75%", "67%", "59%", "50%"},
				new String[] {"Auto", "Native", "85%", "75%", "67%", "59%", "50%"}, () -> 0),
			toggle("mcopt.shade.drs", "Resolución dinámica", "Dynamic resolution", "Con la resolución interna en Auto, la baja un poco para mantener los FPS.",
				"With the internal resolution on Auto, lowers it a little to hold the FPS.", true),
			choice("mcopt.shade.drsFps", "FPS objetivo", "Target FPS", "Los FPS que trata de mantener la resolución dinámica.", "The FPS dynamic resolution tries to hold.",
				new String[] {"30", "45", "60", "80", "90", "120", "144"}, new String[] {"30", "45", "60", "80", "90", "120", "144"},
				new String[] {"30", "45", "60", "80", "90", "120", "144"}, () -> ShadeSettings.menuTier() == 0 && mcopt.metal.Profile.smallGpu() ? 2 : tier(5, 5, 3, 2).getAsInt()),
			pctOf("mcopt.shade.drsFloor", "Resolución mínima", "Lowest resolution",
				"Lo más que puede bajar la resolución dinámica (Auto). No fija la resolución: para eso usa Resolución interna. Con Distant Horizons, Auto no es dinámica.",
				"The lowest dynamic resolution (Auto) may go. It doesn't fix the resolution: use Internal resolution for that. With Distant Horizons, Auto isn't dynamic.",
				40, 100, () -> 55, 1f),
			choice("mcopt.shade.ssrSteps", "Calidad de reflejos", "Reflection quality", "Pasos del reflejo del paisaje en el agua.", "Steps of the scene reflections on water.",
				new String[] {"8", "16", "24", "32", "48"}, new String[] {"8", "16", "24", "32", "48"}, new String[] {"8", "16", "24", "32", "48"},
				tier(1, 2, 2, 3)).onApply(),
			toggle("mcopt.shade.ssrQuad", "Reflejos rápidos", "Fast reflections", "4 píxeles comparten un reflejo: mucho más rápido.",
				"4 pixels share one reflection: much faster.", () -> ShadeSettings.menuTier() < 3).onApply(),
			num("mcopt.shade.dynLights.max", "Luces en movimiento", "Moving lights", "Cuántas luces en movimiento a la vez.", "How many moving lights at once.", 1, 64,
				() -> 64, 1, ""),
			toggle("mcopt.shade.entities", "Mobs iluminados", "Lit mobs", "Mobs, objetos y partículas iluminados por el shader.",
				"Mobs, items and particles lit by the shader.", true).restart(),
			toggle("mcopt.shade.handLight", "Mano iluminada", "Lit hand", "Tu mano iluminada por el shader.", "Your hand lit by the shader.", true)
				.restart(),
			// (live; unset, on with path tracing at Balanced or higher: ShadeEntity.handAuto; greyed out while the hand isn't lit,
			// and the scene's hand without TAA, where it would draw as before: ShadePost.beforeHand)
			toggle(ShadeEntity.SCENE_KEY, "Mano en la escena", "Hand in the scene",
				"Tu mano pasa por el resplandor, el mapeo de tonos y el HDR igual que el mundo, y con la iluminación trazada recibe su luz. Se activa sola con la iluminación trazada en Balanceado o más. Requiere Mano iluminada.",
				"Your hand goes through bloom, tone mapping and HDR like the world; with path-traced lighting it takes traced light. On by itself with path-traced lighting at Balanced or higher. Requires Lit hand.",
				ShadeEntity::handAuto).automatic().needs(() -> ShadeEntity.HAND && mcopt.metal.shade.taa.ShadeTaa.ON),
			toggle(ShadeHandGlow.KEY, "Brillo en la mano", "Held lamps glow",
				"Las partes luminosas de una lámpara en tu mano brillan como las de una colocada. Se activa solo con la iluminación trazada en Balanceado o más. Requiere Mano iluminada.",
				"The glowing parts of a lamp in your hand glow like placed ones. On by itself with path-traced lighting at Balanced or higher. Requires Lit hand.",
				ShadeEntity::handAuto).automatic().needs(() -> ShadeEntity.HAND),
			// (1.1.1, macOS 27) for players who see tearing or black/white blocks: MetalSurface.PACE_SYNC (on by default with
			// shading, Shade.init) and mc_math_mode (MetalDevice)
			h("Compatibilidad", "Compatibility"),
			toggle("mcopt.metal.paceSync", "Sin tearing", "No tearing", "Con VSync apagado, cada cuadro espera el refresco de la pantalla para no verse cortado.",
				"With VSync off, each frame waits for the screen's refresh so it isn't cut in two (tearing).", true).restart(),
			choice("mcopt.shade.mathMode", "Cálculo de shaders", "Shader math",
				"Preciso: prueba esto si ves cuadros negros o blancos que crecen (por ejemplo en macOS 27). Puede costar algo de FPS.",
				"Precise: try this if you see black or white blocks that grow (for example on macOS 27). May cost some FPS.",
				new String[] {"fast", "relaxed"}, new String[] {"Rápido", "Preciso"}, new String[] {"Fast", "Precise"}, () -> 0).restart());
		if (ShadeDh.LOADED) {
			List<Object> items = PAGES.getLast().items();
			items.add(h("Distant Horizons", "Distant Horizons"));
			items.add(DH_PRESET);
			items.add(h("Ajustes personalizados de DH", "Custom DH settings"));
			items.addAll(DH_CUSTOM);
			items.add(h("Borde con el terreno lejano", "Edge with distant terrain"));
			items.addAll(DH_EDGE);
		}
	}

	private ShadeOptions() {
	}

	/** Every option on every page (and the main page's two). */
	public static List<ShadeOption> all() {
		List<ShadeOption> out = new ArrayList<>(List.of(PRESET, STYLE, ATMOSPHERE));
		for (Page p : PAGES) out.addAll(p.options());
		return out;
	}
}
