// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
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
 * Then the same with mcopt.shade.ptgi.test.realModels on, by outcome: baked (its terrain model's quads would all bake), rejected
 * with the reason bake() would give and what the block keeps instead (shape boxes, a body or nothing), renderer-drawn (its
 * terrain model has no quads: a block-entity renderer draws it) and the kinds kept as they are; read from the game's own
 * blockstate and model files in the jar, as the game bakes them, with the textures' alpha for the translucent layer.
 */
public final class SceneBlocks {
	private static int fails;

	// ---- realModels (ShadeGiArchitecture.REAL_MODELS): what each state's terrain model would give bake(), read from the game's
	// own blockstate and model files in the jar (the textures' alpha for the translucent layer). The game bakes the same files;
	// what this cannot see (a texture mapping bake cannot store, a resource pack) the game logs once per block.
	private static final Map<String, JsonObject> files = new HashMap<>();
	private static final Map<String, Integer> alphas = new HashMap<>();
	private static JsonObject file(String path) {
		return files.computeIfAbsent(path, p -> {
			try (InputStream in = SceneBlocks.class.getClassLoader().getResourceAsStream("assets/minecraft/" + p)) {
				return in == null ? null : JsonParser.parseReader(new InputStreamReader(in, StandardCharsets.UTF_8)).getAsJsonObject();
			} catch (Exception e) {
				return null;
			}
		});
	}
	private static String path(String id) {
		String p = id.contains(":") ? id.substring(id.indexOf(':') + 1) : id;
		return p;
	}
	// 0 opaque, 1 cutout (alpha 0 or 255), 2 translucent (some alpha between), -1 unreadable.
	private static int alpha(String texture) {
		return alphas.computeIfAbsent(path(texture), t -> {
			try (InputStream in = SceneBlocks.class.getClassLoader().getResourceAsStream("assets/minecraft/textures/" + t + ".png")) {
				if (in == null) return -1;
				var image = javax.imageio.ImageIO.read(in);
				int kind = 0;
				for (int y = 0; y < image.getHeight(); y++)
					for (int x = 0; x < image.getWidth(); x++) {
						int a = image.getRGB(x, y) >>> 24;
						if (a != 255) kind = Math.max(kind, a == 0 ? 1 : 2);
					}
				return kind;
			} catch (Exception e) {
				return -1;
			}
		});
	}
	/**
	 * A model's quads and why bake() would reject them (null: it would bake them); axisFaced: a quad the raster lights as a
	 * block face (its normal within 25.8 degrees of an axis: unturned, along its element's rotation axis, or turned by 25.8
	 * degrees or less), as ShadeGiArchitecture.axisFaced finds on the baked model.
	 */
	record Model(int quads, String why, boolean axisFaced) {}
	private static final Map<String, Model> modelInfo = new HashMap<>();
	private static Model model(String id) {
		return modelInfo.computeIfAbsent(path(id), m -> {
			JsonArray elements = null;
			Map<String, String> textures = new HashMap<>();
			for (String at = m; at != null; ) {
				JsonObject o = file("models/" + at + ".json");
				if (o == null) break;
				if (elements == null && o.has("elements")) elements = o.getAsJsonArray("elements");
				if (o.has("textures"))
					for (var t : o.getAsJsonObject("textures").entrySet())
						textures.putIfAbsent(t.getKey(), t.getValue().isJsonPrimitive() ? t.getValue().getAsString() : "");
				at = o.has("parent") ? path(o.get("parent").getAsString()) : null;
			}
			if (elements == null || elements.isEmpty()) return new Model(0, null, false);
			int quads = 0;
			String why = null;
			boolean axisFaced = false;
			for (JsonElement e : elements) {
				JsonObject element = e.getAsJsonObject();
				// (a rotated element's quads off its rotation axis bake as tilted record pairs, ShadeGiArchitecture.TILTED: two records)
				String turned = null;
				boolean steep = false;
				if (element.has("rotation")) {
					JsonObject rotation = element.getAsJsonObject("rotation");
					if (rotation.has("angle") && rotation.get("angle").getAsDouble() % 90 != 0 && rotation.has("axis")) {
						turned = rotation.get("axis").getAsString();
						double angle = Math.abs(rotation.get("angle").getAsDouble()) % 90;
						steep = Math.cos(Math.toRadians(Math.min(angle, 90 - angle))) < .9;
					}
				}
				if (!element.has("faces")) continue;
				for (var f : element.getAsJsonObject("faces").entrySet()) {
					String side = f.getKey();
					String along = side.equals("up") || side.equals("down") ? "y" : side.equals("north") || side.equals("south") ? "z" : "x";
					quads += turned != null && !turned.equals(along) ? 2 : 1;
					axisFaced |= turned == null || turned.equals(along) || !steep;
					JsonObject face = f.getValue().getAsJsonObject();
					// (tinted quads bake once per tint colour, their texels times it)
					String texture = face.has("texture") ? face.get("texture").getAsString() : "";
					for (int i = 0; i < 8 && texture.startsWith("#"); i++) texture = textures.getOrDefault(texture.substring(1), "");
					if (!texture.isEmpty() && alpha(texture) == 2 && why == null) why = "translucent quads";
				}
			}
			return new Model(quads, why, axisFaced);
		});
	}
	private static boolean matches(BlockState s, String key) {
		if (key.isEmpty()) return true;
		for (String pair : key.split(",")) {
			String[] kv = pair.split("=");
			if (!holds(s, kv[0], kv.length > 1 ? kv[1] : "")) return false;
		}
		return true;
	}
	@SuppressWarnings({"rawtypes", "unchecked"})
	private static boolean holds(BlockState s, String name, String values) {
		for (var property : s.getProperties())
			if (property.getName().equals(name)) {
				String value = ((net.minecraft.world.level.block.state.properties.Property) property).getName(s.getValue(property));
				boolean negate = values.startsWith("!");
				boolean any = false;
				for (String v : (negate ? values.substring(1) : values).split("\\|")) any |= v.equals(value);
				return any != negate;
			}
		return false;
	}
	private static boolean when(BlockState s, JsonObject when) {
		if (when.has("OR")) {
			for (JsonElement e : when.getAsJsonArray("OR")) if (when(s, e.getAsJsonObject())) return true;
			return false;
		}
		if (when.has("AND")) {
			for (JsonElement e : when.getAsJsonArray("AND")) if (!when(s, e.getAsJsonObject())) return false;
			return true;
		}
		for (var e : when.entrySet()) if (!holds(s, e.getKey(), e.getValue().getAsString())) return false;
		return true;
	}
	private static String modelOf(JsonElement apply) {
		JsonObject o = apply.isJsonArray() ? apply.getAsJsonArray().get(0).getAsJsonObject() : apply.getAsJsonObject();
		return o.get("model").getAsString();
	}
	/** The models a state draws (its blockstate file's variant, or the multipart parts that apply). */
	private static List<String> models(BlockState s, String name) {
		List<String> out = new ArrayList<>();
		JsonObject states = file("blockstates/" + name + ".json");
		if (states == null) return out;
		if (states.has("variants")) {
			for (var v : states.getAsJsonObject("variants").entrySet())
				if (matches(s, v.getKey())) { out.add(modelOf(v.getValue())); break; }
		} else if (states.has("multipart"))
			for (JsonElement e : states.getAsJsonArray("multipart")) {
				JsonObject part = e.getAsJsonObject();
				if (!part.has("when") || when(s, part.getAsJsonObject("when"))) out.add(modelOf(part.get("apply")));
			}
		return out;
	}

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
				} else if (ShadeGiArchitecture.walkThrough(s)) c = "walked through: its own model where it has a block face";
				else c = "out: " + reason(s);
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
		realModels(empty);
		colours.forEach((k, v) -> System.out.println("light sources lit by " + k + ": " + v[0] + " states"));
		check(sameGlass == total, "every block state's glass kind is the vanilla table's (" + glass + " glass states)");
		check(notWater == 0, "water is minecraft:water alone among vanilla blocks");
		if (fails > 0) {
			System.out.println(fails + " FAILED");
			System.exit(1);
		}
	}

	private static net.minecraft.client.model.geom.EntityModelSet entities;
	private static net.minecraft.client.model.geom.EntityModelSet entityModels() {
		if (entities == null) entities = net.minecraft.client.model.geom.EntityModelSet.vanilla();
		return entities;
	}
	private static final Map<String, ShadeGiEntityModels.Pixels> entityPixels = new HashMap<>();
	private static ShadeGiEntityModels.Pixels entityTexture(String path) {
		return entityPixels.computeIfAbsent(path, p -> {
			try (InputStream in = SceneBlocks.class.getClassLoader().getResourceAsStream("assets/minecraft/textures/" + p + ".png")) {
				if (in == null) return null;
				var image = javax.imageio.ImageIO.read(in);
				return new ShadeGiEntityModels.Pixels() {
					public int width() { return image.getWidth(); }
					public int height() { return image.getHeight(); }
					public int argb(int x, int y) { return image.getRGB(x, y); }
				};
			} catch (Exception e) {
				return null;
			}
		});
	}
	private static int axisOf(org.joml.Vector3f n) {
		return Math.abs(n.x) >= Math.abs(n.y) && Math.abs(n.x) >= Math.abs(n.z) ? 0 : Math.abs(n.y) >= Math.abs(n.z) ? 1 : 2;
	}
	// The captured faces' extent against the block's outline box: within 3/16 of a block on every side (the renderer's model
	// and the block's outline agree; a wrong transformation lands elsewhere). The worst is printed per block once.
	private static final Map<String, Double> extents = new TreeMap<>();
	private static void checkExtent(String name, BlockState s, List<ShadeGiEntityModels.Quad> faces) {
		var outline = s.getShape(EmptyBlockGetter.INSTANCE, BlockPos.ZERO);
		if (outline.isEmpty()) return;
		var box = outline.bounds();
		float[] lo = {1, 1, 1}, hi = {0, 0, 0};
		for (var q : faces)
			for (var c : q.corners())
				for (int a = 0; a < 3; a++) { lo[a] = Math.min(lo[a], c.get(a)); hi[a] = Math.max(hi[a], c.get(a)); }
		double worst = Math.max(Math.max(Math.abs(lo[0] - box.minX), Math.abs(lo[1] - box.minY)), Math.max(Math.abs(lo[2] - box.minZ),
			Math.max(Math.max(Math.abs(hi[0] - box.maxX), Math.abs(hi[1] - box.maxY)), Math.abs(hi[2] - box.maxZ))));
		extents.merge(name, worst, Math::max);
	}
	// realModels: each state's outcome with the switch on (and the architecture switch, on at Quality and Ultra).
	private static void realModels(EmptyBlockGetter empty) {
		Map<String, int[]> outcome = new TreeMap<>();
		Map<String, TreeSet<String>> names = new TreeMap<>();
		Set<List<String>> distinct = new HashSet<>();
		long registry = 0;
		int largest = 0;
		boolean emitterBaked = false, glassBaked = false;
		TreeSet<String> lost = new TreeSet<>(), walkedBaked = new TreeSet<>(), walkedOut = new TreeSet<>(),
			walkedSteep = new TreeSet<>();
		boolean walkedWrong = false;
		for (Block block : BuiltInRegistries.BLOCK) {
			String name = BuiltInRegistries.BLOCK.getKey(block).getPath();
			for (BlockState s : block.getStateDefinition().getPossibleStates()) {
				String c;
				boolean walkFaced = false;
				if (s.isAir()) c = "air";
				else if (s.isSolidRender()) c = "cube";
				else if (block instanceof LeavesBlock) c = "kept: leaf";
				else if (ShadeFoliage.rootedPlant(s)) c = "kept: plant (meadow switch)";
				else if (s.getRenderShape() == RenderShape.MODEL && s.getLightEmission() > 0) c = "kept: light source (no geometry, its point light)";
				else if (!ShadeGiArchitecture.candidate(s)) c = "kept: " + reason(s);
				else {
					List<String> models = models(s, name);
					int quads = 0;
					String why = null;
					boolean axisFaced = false;
					for (String m : models) {
						Model info = model(m);
						quads += info.quads();
						axisFaced |= info.axisFaced();
						if (why == null) why = info.why();
					}
					walkFaced = axisFaced;
					boolean walk = ShadeGiArchitecture.walkThrough(s) && axisFaced;
					if (why == null && quads > 96) why = "more than 96 quads";
					boolean body = ShadeChunkGi.body(s, true).length > 0, shape = ShadeChunkGi.shape(s, empty, BlockPos.ZERO).length > 0;
					String fallback = shape ? "shape boxes" : body ? "body" : "nothing";
					// Traced with the switch off: shape boxes, a body, or (a block of supports()) its baked model.
					boolean off = shape || ShadeChunkGi.body(s).length > 0 ||
						((ShadeGiArchitecture.supports(s) || walk) && quads > 0 && why == null);
					boolean on = (quads > 0 && why == null) || shape || body;
					// A block its renderer draws, wholly or in part (a bell's bell): its entity model (ShadeGiEntityModels).
					String entity = null;
					if (ShadeGiEntityModels.pieces(s) != null) {
						String[] failed = new String[1];
						var faces = ShadeGiEntityModels.quads(s, entityModels(), SceneBlocks::entityTexture, failed);
						int records = faces == null ? 0 : quads;
						if (faces != null) for (var q : faces) records += Math.abs(q.normal().get(axisOf(q.normal()))) > .9999f ? 1 : 2;
						if (faces != null && records > 96) failed[0] = "more than 96 records";
						if (faces != null && records <= 96) {
							entity = "captured";
							// (a bell's captured part is its bell alone, a piglin's head has ears past its outline box)
							if (quads == 0 && !name.startsWith("piglin")) checkExtent(name, s, faces);
							on = true;
						} else entity = failed[0];
					}
					if (off && !on) lost.add(name);
					if (quads == 0 && ShadeGiArchitecture.supports(s)) c = "no quads for this state (an empty part set)";
					else if ("captured".equals(entity)) c = quads > 0 ? "baked, its renderer's part from its entity model" : "captured from its entity model";
					else if (entity != null) c = "renderer-drawn, left to its " + fallback + ": " + entity;
					else if (quads == 0 && !(block instanceof EntityBlock)) c = "no quads for this state";
					else if (quads == 0) c = "renderer-drawn, no entry in the entity model table: " + fallback + (body || shape ? "" : " (" + reason(s) + ")");
					else if (why != null) c = "rejected, " + fallback + ": " + why;
					else {
						c = "baked";
						if (distinct.add(models)) registry += quads;
						largest = Math.max(largest, quads);
						emitterBaked |= s.getLightEmission() > 0;
						glassBaked |= ShadeGiMaterials.glassKind(s) != 0;
					}
				}
				outcome.computeIfAbsent(c, k -> new int[1])[0]++;
				names.computeIfAbsent(c, k -> new TreeSet<>()).add(name);
				// Walked-through blocks with a block face (ShadeGiArchitecture.walkThrough, axisFaced) bake as here with the switch
				// off too; those of steeper quads alone (plant guides, already traced) stay out.
				if (ShadeGiArchitecture.walkThrough(s) && !walkFaced) walkedSteep.add(name);
				else if (ShadeGiArchitecture.walkThrough(s)) {
					(c.equals("baked") ? walkedBaked : walkedOut).add(name + (c.equals("baked") ? "" : " (" + c + ")"));
					walkedWrong |= s.getLightEmission() > 0 || ShadeGiMaterials.glassKind(s) != 0 || !s.getFluidState().isEmpty() ||
						s.canBeReplaced() || !s.getCollisionShape(empty, BlockPos.ZERO).isEmpty();
				}
			}
		}
		System.out.println("\nrealModels (mcopt.shade.ptgi.test.realModels on), by outcome:");
		for (var e : outcome.entrySet())
			System.out.printf("%-72s %6d states %5d blocks%n", e.getKey(), e.getValue()[0], names.get(e.getKey()).size());
		for (var e : names.entrySet())
			if (!e.getKey().equals("cube") && !e.getKey().equals("air") && !e.getKey().startsWith("baked"))
				System.out.println("\n" + e.getKey() + ": " + String.join(" ", e.getValue()));
		System.out.println("\nbaked: " + String.join(" ", names.getOrDefault("baked", new TreeSet<>())));
		System.out.printf("%nrealModels registry: %d distinct part sets, %d records if every one were in view (a tilted quad two) (the registry holds %d); the largest %d%n",
			distinct.size(), registry, 65536, largest);
		check(!emitterBaked && !glassBaked, "realModels bakes no light source and no glass");
		check(lost.isEmpty(), "no state traced with realModels off is untraced with it on" + (lost.isEmpty() ? "" : ": " + lost));
		System.out.println("\nentity models against the outline box, the largest difference on any side (blocks):");
		StringBuilder far = new StringBuilder();
		// (3/16: a copper golem statue's arms reach 0.13 past the box its outline gives it; a turned skull's corners 0.10)
		extents.forEach((n, d) -> { System.out.printf("  %-36s %.3f%n", n, d); if (d > .1876) far.append(' ').append(n); });
		check(far.isEmpty(), "every captured entity model lies on its block's outline box within 3/16 block" + far);
		// Every vanilla block its renderer draws is captured, or listed with a reason (renderer-drawn, left to ...).
		TreeSet<String> unlisted = new TreeSet<>();
		names.forEach((k, v) -> { if (k.startsWith("renderer-drawn, no entry")) unlisted.addAll(v); });
		TreeSet<String> allowed = new TreeSet<>(List.of(LEFT_OUT));
		unlisted.removeAll(allowed);
		check(unlisted.isEmpty(), "every vanilla renderer-drawn state is captured or listed with a reason" + (unlisted.isEmpty() ? "" : ": " + unlisted));
		for (String n : new String[] {"chest", "trapped_chest", "copper_chest", "shulker_box", "red_shulker_box", "decorated_pot",
			"skeleton_skull", "zombie_wall_head", "player_head", "copper_golem_statue"})
			check(names.getOrDefault("captured from its entity model", new TreeSet<>()).contains(n), n + " is captured from its entity model");
		check(names.getOrDefault("baked, its renderer's part from its entity model", new TreeSet<>()).contains("bell"),
			"a bell bakes its frame and captures its bell");
		for (String n : new String[] {"red_bed", "oak_shelf", "dirt_path", "farmland", "anvil", "hopper", "cauldron", "composter",
			"grindstone", "flower_pot", "cake", "white_carpet", "rail", "oak_slab", "oak_fence", "lily_pad", "vine",
			"redstone_wire", "leaf_litter", "stonecutter", "bamboo",
			"lectern", "candle", "oak_wall_hanging_sign", "potted_poppy", "azalea", "big_dripleaf", "pointed_dripstone", "oak_sign"})
			check(names.getOrDefault("baked", new TreeSet<>()).contains(n), n + " is traced as its own model with realModels");
		// Walked-through blocks: traced as their own models with realModels off too (their faces receivers, not raster-lit).
		System.out.println("\nwalked through, traced as their own models with realModels off too: " + String.join(" ", walkedBaked));
		System.out.println("\nwalked through, but their model does not bake (they stay out): " + String.join(" ", walkedOut));
		System.out.println("\nwalked through, steeper quads alone (plant guides; they stay out): " + String.join(" ", walkedSteep));
		check(!walkedWrong, "no walked-through block is a light source, glass, wet, replaceable or has a collision shape");
		for (String n : new String[] {"oak_sign", "oak_wall_sign", "acacia_sign", "acacia_wall_sign", "oak_hanging_sign",
			"rail", "powered_rail", "redstone_wire", "lever", "tripwire_hook"})
			check(walkedBaked.contains(n), n + " is traced as its own model with realModels off");
		for (String n : new String[] {"vine", "glow_lichen", "leaf_litter", "white_banner", "poppy", "torch", "short_grass", "seagrass",
			"cobweb", "sugar_cane", "brain_coral", "red_mushroom"})
			check(!walkedBaked.contains(n), n + " is not taken as a walked-through model");
	}

	// The vanilla renderer-drawn blocks the entity model table leaves out on purpose: banners reach about two blocks, past the
	// one cell a template holds, and have no collision (nothing traced before either).
	private static final String[] LEFT_OUT = {"white_banner", "orange_banner", "magenta_banner", "light_blue_banner", "yellow_banner",
		"lime_banner", "pink_banner", "gray_banner", "light_gray_banner", "cyan_banner", "purple_banner", "blue_banner", "brown_banner",
		"green_banner", "red_banner", "black_banner", "white_wall_banner", "orange_wall_banner", "magenta_wall_banner",
		"light_blue_wall_banner", "yellow_wall_banner", "lime_wall_banner", "pink_wall_banner", "gray_wall_banner",
		"light_gray_wall_banner", "cyan_wall_banner", "purple_wall_banner", "blue_wall_banner", "brown_wall_banner",
		"green_wall_banner", "red_wall_banner", "black_wall_banner"};

	private SceneBlocks() {}
}
