// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.Map;
import java.util.TreeMap;
import java.util.TreeSet;
import net.minecraft.SharedConstants;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.Bootstrap;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;

/**
 * How the near scene's section scan (ShadeChunkGi) classifies every block state of the game, without a window: boots the
 * game's registries as its data generators do and asks the mod's own classifiers. Run with tools/shade/gipixelcheck/blocks.sh
 * after ./gradlew :metal:build. Prints the number of states and blocks per class, the blocks in each class and why the ones
 * the tracer cannot see stay out, then PASS/FAIL lines; exits 1 on a failure.
 *
 * Classes, in the scan's order: cube (an opaque full block), leaf (LeavesBlock; in the game also its cutout model), modelled
 * (ShadeGiArchitecture's baked models, the architecture switch, on at Quality and Ultra; with it off a slab or stair keeps
 * its shape boxes and the rest stay out), plant
 * (the meadow switch's models), shape (the slab, stair, wall, fence, gate, door and trapdoor boxes), body (the fallback: the
 * boxes of any other block's outline, ShadeChunkGi.body), and out. Models need the game's resources and are not loaded here:
 * a modelled block whose model cannot be baked falls back to nothing in the game, as before.
 */
public final class SceneBlocks {
	private static int fails;

	private static void check(boolean ok, String what) {
		System.out.println((ok ? "PASS " : "FAIL ") + what);
		if (!ok) fails++;
	}

	// Why a non-cube block has no body: the first of ShadeChunkGi.outline's reasons that holds.
	private static String reason(BlockState s) {
		Block b = s.getBlock();
		var empty = EmptyBlockGetter.INSTANCE;
		if (b instanceof LiquidBlock) return "liquid";
		if (b instanceof CrossCollisionBlock) return "bars or pane";
		if (b instanceof ChainBlock) return "chain";
		if (b instanceof LeavesBlock) return "leaves";
		if (s.getLightEmission() > 0) return "light source";
		if (s.getRenderShape() != RenderShape.MODEL) return "no terrain model";
		if (ShadeGiArchitecture.supports(s)) return "architecture model";
		if (ShadeFoliage.rootedPlant(s)) return "rooted plant";
		if (ShadeChunkGi.glassLike(s)) return "glass-like";
		if (s.getCollisionShape(empty, BlockPos.ZERO).isEmpty()) return "no collision";
		var outline = s.getShape(empty, BlockPos.ZERO);
		if (outline.isEmpty()) return "empty outline";
		if (Block.isShapeFullBlock(outline)) return "see-through full cube";
		return "more than 16 boxes";
	}

	public static void main(String[] args) {
		SharedConstants.tryDetectVersion();
		Bootstrap.bootStrap();
		var empty = EmptyBlockGetter.INSTANCE;
		Map<String, int[]> states = new TreeMap<>();
		Map<String, TreeSet<String>> blocks = new TreeMap<>();
		int maxBoxes = 0;
		boolean inside = true, emitterBody = false, glassBody = false;
		for (Block block : BuiltInRegistries.BLOCK) {
			String name = BuiltInRegistries.BLOCK.getKey(block).toString();
			for (BlockState s : block.getStateDefinition().getPossibleStates()) {
				String c;
				float[] body = ShadeChunkGi.body(s);
				if (s.isAir()) c = "air";
				else if (s.isSolidRender()) c = "cube";
				else if (block instanceof LeavesBlock) c = "leaf";
				else if (ShadeGiArchitecture.supports(s))
					c = ShadeChunkGi.shape(s, empty, BlockPos.ZERO).length > 0 ? "modelled, shape boxes with the switch off" : "modelled, out with the switch off";
				else if (ShadeFoliage.rootedPlant(s)) c = "plant (meadow switch)";
				else if (ShadeChunkGi.shape(s, empty, BlockPos.ZERO).length > 0) c = "shape";
				else if (body.length > 0) {
					c = ShadeChunkGi.floorSlab(body) ? "body, a floor slab traced as its own shape" : "body";
					maxBoxes = Math.max(maxBoxes, body.length / 6);
					for (float v : body) inside &= v >= 0 && v <= 1;
					emitterBody |= s.getLightEmission() > 0;
					glassBody |= block instanceof StainedGlassPaneBlock || block == Blocks.GLASS || block instanceof TransparentBlock;
				} else c = "out: " + reason(s);
				states.computeIfAbsent(c, k -> new int[1])[0]++;
				blocks.computeIfAbsent(c, k -> new TreeSet<>()).add(name.replace("minecraft:", ""));
			}
		}
		int total = 0;
		for (var e : states.entrySet()) {
			System.out.printf("%-40s %6d states %5d blocks%n", e.getKey(), e.getValue()[0], blocks.get(e.getKey()).size());
			total += e.getValue()[0];
		}
		System.out.println("total " + total + " states");
		for (var e : blocks.entrySet())
			if (!e.getKey().equals("cube") && !e.getKey().equals("air"))
				System.out.println("\n" + e.getKey() + ": " + String.join(" ", e.getValue()));
		System.out.println();
		check(maxBoxes <= 16 && inside, "every body has at most 16 boxes (" + maxBoxes + "), all inside its cell");
		check(!emitterBody, "no light source has a body (its point light would sit inside it)");
		check(!glassBody, "no glass has a body");
		var body = new TreeSet<String>(blocks.getOrDefault("body", new TreeSet<>()));
		body.addAll(blocks.getOrDefault("body, a floor slab traced as its own shape", new TreeSet<>()));
		for (String n : new String[] {"chest", "red_bed", "anvil", "hopper", "cauldron", "lectern", "composter", "dirt_path",
			"farmland", "bell", "grindstone", "stonecutter", "decorated_pot", "pointed_dripstone", "skeleton_skull", "flower_pot", "cake", "shulker_box", "barrel"})
			if (BuiltInRegistries.BLOCK.containsKey(net.minecraft.resources.Identifier.withDefaultNamespace(n)))
				check(body.contains(n) || blocks.get("cube").contains(n), n + " occludes (body or cube)");
		for (String n : new String[] {"glass", "glass_pane", "oak_leaves", "ice", "slime_block", "honey_block", "spawner",
			"copper_grate", "barrier", "oak_sign", "white_banner", "rail", "redstone_wire", "poppy", "torch", "lantern", "white_carpet",
			"chain", "iron_chain", "copper_chain"})
			if (BuiltInRegistries.BLOCK.containsKey(net.minecraft.resources.Identifier.withDefaultNamespace(n)))
				check(!body.contains(n), n + " has no body");

		// Glass, water and light colours, against the vanilla rules as they were before other mods' blocks were recognised.
		byte[] kinds = ShadeGiMaterials.glassIds();
		int glass = 0, sameGlass = 0, water = 0, notWater = 0;
		Map<String, int[]> colours = new TreeMap<>();
		for (Block block : BuiltInRegistries.BLOCK)
			for (BlockState s : block.getStateDefinition().getPossibleStates()) {
				int id = Block.getId(s);
				boolean pane = block == Blocks.GLASS_PANE || block instanceof StainedGlassPaneBlock;
				boolean stained = block instanceof StainedGlassBlock || block instanceof TintedGlassBlock || block instanceof StainedGlassPaneBlock;
				int expected = 0;
				if (pane || stained || block == Blocks.GLASS) {
					expected = (pane ? 2 : 1) | (stained ? 4 : 0);
					if (pane) expected |= ((s.getValue(CrossCollisionBlock.WEST) ? 1 : 0) | (s.getValue(CrossCollisionBlock.EAST) ? 2 : 0)
						| (s.getValue(CrossCollisionBlock.NORTH) ? 4 : 0) | (s.getValue(CrossCollisionBlock.SOUTH) ? 8 : 0)) << 4;
				}
				int kind = id < kinds.length ? kinds[id] & 255 : 0;
				if (kind != 0) glass++;
				if (kind == expected) sameGlass++;
				if (ShadeGiMaterials.water(s)) water++;
				if (ShadeGiMaterials.water(s) != s.is(Blocks.WATER)) notWater++;
				if (s.getLightEmission() > 0 && block != Blocks.LAVA) {
					String source = mcopt.metal.shade.light.ColorLights.emitterColor(block) != null ? "ColorLights colour"
						: s.isSolidRender() ? "its faces' colour" : "the torch's colour (vanilla non-cube)";
					colours.computeIfAbsent(source, k -> new int[1])[0]++;
				}
			}
		System.out.println("glass states " + glass + ", water states " + water);
		colours.forEach((k, v) -> System.out.println("light sources lit by " + k + ": " + v[0] + " states"));
		check(sameGlass == total, "every block state's glass kind is the vanilla table's (" + glass + " glass states)");
		check(notWater == 0, "water is minecraft:water alone among vanilla blocks");
		if (fails > 0) {
			System.out.println(fails + " FAILED");
			System.exit(1);
		}
	}

	private SceneBlocks() {}
}
