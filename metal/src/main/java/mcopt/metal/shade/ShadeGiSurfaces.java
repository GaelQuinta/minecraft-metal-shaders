// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.IdentityHashMap;
import java.util.Map;
import net.minecraft.client.Minecraft;
import net.minecraft.core.Direction;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;

/**
 * Built-in surface defaults for vanilla blocks without labPBR data (PTGI_ROADMAP item 10): Fresnel reflectance at normal
 * incidence (F0, linear RGB) and perceptual roughness (GGX alpha = roughness squared). The values follow refractive
 * indices, F0 = ((n - 1) / (n + 1))^2 (water 1.33, ice 1.31, glass and glaze 1.5, quartz and feldspar stone about 1.55),
 * and measured metal reflectance, with roughness kept modest: Minecraft's polished textures are not mirrors.
 *
 * A cell carries its class in the fraction of its block state id (GiCell sky.y, which no shader reads otherwise):
 * id + class / 128, exact for ids below 2^17. ptgi_surface_defaults.metal holds the same table in the same order and
 * decodes it; tools/shade/gipixelcheck (GI_HIGHLIGHTS_ONLY) checks that the two agree. A loaded labPBR pack that has a
 * specular map for any of a block's sprites overrides the table: that block gets no class, and the raster's own GGX sun
 * highlight from the pack's data stands.
 *
 * Two test switches read the table: the highlights (mcopt.shade.ptgi.test.highlights) and the built-in materials
 * (mcopt.shade.ptgi.test.materials), whose rough-reflection passes give blurry reflections to every class that reflects
 * (giSurfaceReflects: an opaque class with roughness at most .6; water, ice and glass are drawn after the guides and have
 * mirrors of their own). A class whose F0 is coloured is a metal; the others are dielectrics.
 */
final class ShadeGiSurfaces {
	/**
	 * Index = class. Keep in step with giSurfaceTable in ptgi_surface_defaults.metal; new rows go at the end (fixtures and
	 * replays name some classes by number). The mod itself gives opaque vanilla blocks no gloss, so only blocks a player
	 * expects to shine (metals, gems, glass-like and polished stone) have a class; a row no block maps to stays, unused, so
	 * the later rows keep their numbers. Where each family's numbers come from:
	 *  - Water, ice, glass, glaze: F0 from the refractive index (1.33, 1.31, 1.5, 1.5). Glass is nearly flat; ice gets
	 *    rougher as it is packed (frost and bubbles), blue ice in between.
	 *  - Mud keeps its row (later rows are named by number) but no block: the mod draws mud matte, and a water-like F0 at
	 *    roughness .40 made it look wet.
	 *  - Polished stone, quartz, amethyst, obsidian: quartz and feldspar about n 1.54-1.56 (F0 .045), obsidian and the
	 *    darker volcanic stones about n 1.49 (.04). Roughness by polish as the textures show it: smooth quartz and obsidian
	 *    are glossy, the polished stones and deepslate (.50, .55) and polished basalt and tuff keep visible grain; quartz
	 *    bricks, chiseled quartz and the quartz pillar (grooved) only a soft highlight. Smooth basalt has no class.
	 *  - Terracotta and concrete keep their rows but no block: fired clay and cement read matte in the mod.
	 *  - Gems: diamond n 2.42 (F0 .17), emerald (beryl) n 1.58 (.05); cut and polished, so smooth.
	 *  - Metals: measured linear reflectance at normal incidence (iron .56/.57/.58, gold 1/.71/.29, copper .95/.64/.54).
	 *    Netherite has no real counterpart: a dark, slightly warm steel. Roughness by finish: worked blocks .30-.35, cast
	 *    and wrought iron (anvils, cauldrons, bars, chains, hoppers) .55.
	 *  - Copper's oxidation: exposed copper dulls toward the patina's colour, weathered copper is mostly patina over metal,
	 *    oxidized copper is the patina itself, a dielectric (basic copper carbonate, n about 1.6). Waxed copper is the same
	 *    surface under a clear wax that fills its scratches: .10 smoother at every stage.
	 */
	enum Surface {
		NONE(0f, 0f, 0f, 1f),
		WATER(.02f, .02f, .02f, .05f),
		ICE(.018f, .018f, .018f, .10f),
		PACKED_ICE(.018f, .018f, .018f, .30f),
		BLUE_ICE(.018f, .018f, .018f, .15f),
		GLASS(.04f, .04f, .04f, .03f),
		POLISHED_STONE(.045f, .045f, .045f, .50f),
		POLISHED_DEEPSLATE(.04f, .04f, .04f, .55f),
		POLISHED_BLACKSTONE(.04f, .04f, .04f, .50f),
		POLISHED_BASALT(.04f, .04f, .04f, .55f),
		POLISHED_TUFF(.04f, .04f, .04f, .55f),
		QUARTZ(.045f, .045f, .045f, .35f), // the quartz block, its stairs and slab
		SMOOTH_QUARTZ(.045f, .045f, .045f, .25f),
		TERRACOTTA(.04f, .04f, .04f, .80f), // no block maps to it: matte in the mod
		GLAZED_TERRACOTTA(.04f, .04f, .04f, .15f),
		CONCRETE(.04f, .04f, .04f, .65f), // no block maps to it: matte in the mod
		IRON(.56f, .57f, .58f, .35f),
		GOLD(1f, .71f, .29f, .30f),
		COPPER(.95f, .64f, .54f, .35f),
		EXPOSED_COPPER(.80f, .56f, .47f, .45f),
		WEATHERED_COPPER(.25f, .30f, .27f, .65f),
		OXIDIZED_COPPER(.04f, .04f, .04f, .75f),
		NETHERITE(.30f, .28f, .28f, .35f),
		OBSIDIAN(.04f, .04f, .04f, .20f),
		AMETHYST(.045f, .045f, .045f, .25f),
		MUD(.02f, .02f, .02f, .40f), // no block maps to it: mud is matte in the mod, and wet-looking with this row
		// Rows added with the built-in materials (review these): the mod defines no gloss for opaque blocks (its Glossy glass
		// covers translucent ones, labPBR comes from a pack), so they are physically based like the rows above.
		DIAMOND(.17f, .17f, .17f, .10f), // new
		EMERALD(.05f, .05f, .05f, .15f), // new
		CAST_IRON(.56f, .57f, .58f, .55f), // new
		WAXED_COPPER(.95f, .64f, .54f, .25f), // new
		WAXED_EXPOSED_COPPER(.80f, .56f, .47f, .35f), // new
		WAXED_WEATHERED_COPPER(.25f, .30f, .27f, .55f), // new
		WAXED_OXIDIZED_COPPER(.04f, .04f, .04f, .65f), // new
		QUARTZ_BRICKS(.045f, .045f, .045f, .70f); // quartz bricks, chiseled quartz, quartz pillar: a soft highlight, no reflection

		final float red, green, blue, roughness;

		Surface(float red, float green, float blue, float roughness) {
			this.red = red;
			this.green = green;
			this.blue = blue;
			this.roughness = roughness;
		}
	}

	private static final Map<BlockState, Surface> states = new IdentityHashMap<>();
	private static final Direction[] FACES = Direction.values();

	private ShadeGiSurfaces() {}

	static void clear() { states.clear(); }

	/**
	 * The cell's sky.y: the block state id with the surface class in its fraction (see the class comment), plus 64 / 128
	 * for a block vanilla draws at sky and block light 15 (BlockState.emissiveRendering: magma, an active sculk sensor),
	 * whose raster face mcopt.shade.ptgi.test.look.emitters does not keep (giFullBrightRaster, ptgi_compose.metal).
	 */
	static float encode(int id, Surface surface, boolean fullBright) {
		return id >= 0 && id < 1 << 17 ? id + (surface.ordinal() + (fullBright ? 64 : 0)) / 128f : id;
	}

	static Surface of(BlockState state) {
		Surface known = states.get(state);
		if (known != null) return known;
		Surface surface = byName(BuiltInRegistries.BLOCK.getKey(state.getBlock()).getPath(), state);
		if (surface != Surface.NONE && packProvides(state)) surface = Surface.NONE;
		states.put(state, surface);
		return surface;
	}

	static Surface byName(String path, BlockState state) {
		if (state.is(Blocks.WATER)) return Surface.WATER;
		if (path.equals("ice") || path.equals("frosted_ice")) return Surface.ICE;
		if (path.equals("packed_ice")) return Surface.PACKED_ICE;
		if (path.equals("blue_ice")) return Surface.BLUE_ICE;
		if (path.endsWith("glass") || path.endsWith("glass_pane")) return Surface.GLASS;
		if (path.startsWith("polished_")) {
			if (path.contains("brick")) return Surface.NONE; // polished blackstone bricks: cracked brick, like deepslate bricks
			if (path.contains("andesite") || path.contains("diorite") || path.contains("granite")) return Surface.POLISHED_STONE;
			if (path.contains("deepslate")) return Surface.POLISHED_DEEPSLATE;
			if (path.contains("blackstone")) return Surface.POLISHED_BLACKSTONE;
			if (path.contains("basalt")) return Surface.POLISHED_BASALT;
			if (path.contains("tuff")) return Surface.POLISHED_TUFF;
			return Surface.NONE;
		}
		if (path.contains("quartz") && !path.contains("ore")) {
			if (path.startsWith("smooth_")) return Surface.SMOOTH_QUARTZ;
			if (path.equals("quartz_bricks") || path.equals("chiseled_quartz_block") || path.equals("quartz_pillar"))
				return Surface.QUARTZ_BRICKS;
			return Surface.QUARTZ;
		}
		if (path.endsWith("glazed_terracotta")) return Surface.GLAZED_TERRACOTTA;
		if (path.equals("iron_block") || path.equals("iron_door") || path.equals("iron_trapdoor")) return Surface.IRON;
		if (path.endsWith("anvil") || path.endsWith("cauldron") || path.equals("iron_bars") || path.equals("iron_chain")
			|| path.equals("chain") || path.equals("hopper") || path.equals("heavy_weighted_pressure_plate")) return Surface.CAST_IRON;
		if (path.equals("gold_block") || path.equals("light_weighted_pressure_plate")) return Surface.GOLD;
		if (path.equals("netherite_block")) return Surface.NETHERITE;
		if (path.equals("diamond_block")) return Surface.DIAMOND;
		if (path.equals("emerald_block")) return Surface.EMERALD;
		if (path.equals("obsidian") || path.equals("crying_obsidian")) return Surface.OBSIDIAN;
		if (path.equals("amethyst_block") || path.equals("budding_amethyst")) return Surface.AMETHYST;
		boolean waxed = path.startsWith("waxed_");
		String copper = waxed ? path.substring(6) : path;
		int stage = 0;
		if (copper.startsWith("exposed_")) { stage = 1; copper = copper.substring(8); }
		else if (copper.startsWith("weathered_")) { stage = 2; copper = copper.substring(10); }
		else if (copper.startsWith("oxidized_")) { stage = 3; copper = copper.substring(9); }
		return switch (copper) {
			case "copper", "copper_block", "cut_copper", "cut_copper_stairs", "cut_copper_slab", "chiseled_copper",
				"copper_grate", "copper_bulb", "copper_door", "copper_trapdoor", "copper_bars", "copper_chain", "lightning_rod" ->
				COPPER_STAGES[(waxed ? 4 : 0) + stage];
			default -> Surface.NONE;
		};
	}
	private static final Surface[] COPPER_STAGES = {Surface.COPPER, Surface.EXPOSED_COPPER, Surface.WEATHERED_COPPER,
		Surface.OXIDIZED_COPPER, Surface.WAXED_COPPER, Surface.WAXED_EXPOSED_COPPER, Surface.WAXED_WEATHERED_COPPER,
		Surface.WAXED_OXIDIZED_COPPER};

	// The pack's specular maps are known by sprite name (ShadeGiPbr.prepare runs before a section is scanned).
	private static boolean packProvides(BlockState state) {
		if (!ShadeGiPbr.hasSpecularMaps()) return false;
		try {
			var model = Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(state);
			if (ShadeGiPbr.specularMap(model.particleMaterial().sprite().contents().name())) return true;
			var parts = new java.util.ArrayList<net.minecraft.client.renderer.block.dispatch.BlockStateModelPart>();
			model.collectParts(RandomSource.create(42), parts);
			for (var part : parts) {
				for (Direction face : FACES)
					for (var quad : part.getQuads(face))
						if (ShadeGiPbr.specularMap(quad.materialInfo().sprite().contents().name())) return true;
				for (var quad : part.getQuads(null))
					if (ShadeGiPbr.specularMap(quad.materialInfo().sprite().contents().name())) return true;
			}
		} catch (RuntimeException ignored) {
			// A procedural model without readable sprites keeps the built-in value.
		}
		return false;
	}
}
