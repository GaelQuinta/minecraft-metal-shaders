// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import com.mojang.blaze3d.vertex.PoseStack;
import com.mojang.math.Axis;
import com.mojang.math.Transformation;
import java.util.ArrayList;
import java.util.List;
import java.util.function.Function;
import net.minecraft.client.model.geom.EntityModelSet;
import net.minecraft.client.model.geom.ModelLayerLocation;
import net.minecraft.client.model.geom.ModelLayers;
import net.minecraft.client.model.geom.ModelPart;
import net.minecraft.client.renderer.blockentity.ChestRenderer;
import net.minecraft.client.renderer.blockentity.CopperGolemStatueBlockRenderer;
import net.minecraft.client.renderer.blockentity.ShulkerBoxRenderer;
import net.minecraft.client.renderer.blockentity.SkullBlockRenderer;
import net.minecraft.core.Direction;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.ChestType;
import org.joml.Matrix4f;
import org.joml.Vector3f;

/**
 * realModels (ShadeGiArchitecture.REAL_MODELS): the geometry of the blocks their block-entity renderer draws, whose terrain
 * model has no quads. Read once per state from the game's own entity model definitions (EntityModelSet, as the renderer
 * bakes them) in their resting pose, placed by the renderer's own model transformation (ChestRenderer.modelTransformation and
 * the like, the same the game draws them with), each face coloured by the mean of the entity texture under it. Faces whose
 * texture is mostly transparent (a head's hat layer) are left out, as they cut out to nothing. One table, kinds(): chests
 * (single and both halves of a double, trapped, copper), shulker boxes, decorated pots, skulls and heads, copper golem statues
 * and a bell's bell. Banners stay out (a banner reaches about two blocks; a template holds one cell), as do the emitting
 * ones (the ender chest, the conduit: light sources keep no geometry). Another mod's renderer-drawn block keeps its outline
 * body.
 */
final class ShadeGiEntityModels {
	/** One face: its four corners in the cell (0 to 1, the polygon's own order) and its linear mean colour. */
	record Quad(Vector3f[] corners, Vector3f normal, float[] colour) {}
	/** A model layer posed by a transformation, coloured by an entity texture (its path under textures/, without .png). */
	// statue: its model turns its root over as CopperGolemStatueModel.setupAnim does (root y 0, z rotation half a turn).
	record Piece(ModelLayerLocation layer, Transformation transform, String texture, boolean statue) {
		Piece(ModelLayerLocation layer, Transformation transform, String texture) { this(layer, transform, texture, false); }
	}
	/** A texture's pixels, ARGB, or null when it cannot be read. */
	interface Pixels { int width(); int height(); int argb(int x, int y); }

	/** The pieces the renderer draws for a state, or null when no entry of the table covers it (another mod's block). */
	static List<Piece> pieces(BlockState s) {
		Block b = s.getBlock();
		// (read for every cell the scan finds such a block in until its template is fixed: nothing allocated for the rest)
		if (!(b instanceof ChestBlock || b instanceof ShulkerBoxBlock || b instanceof DecoratedPotBlock || b instanceof AbstractSkullBlock ||
			b instanceof CopperGolemStatueBlock || b instanceof BellBlock))
			return null;
		String name = BuiltInRegistries.BLOCK.getKey(b).getPath();
		String copper = name.contains("oxidized") ? "_oxidized" : name.contains("weathered") ? "_weathered" : name.contains("exposed") ? "_exposed" : "";
		if (b instanceof ChestBlock && !(b instanceof EnderChestBlock)) {
			ChestType type = s.getValue(ChestBlock.TYPE);
			String base = b instanceof TrappedChestBlock ? "trapped" : b instanceof CopperChestBlock ? "copper" + copper : "normal";
			String half = type == ChestType.LEFT ? "_left" : type == ChestType.RIGHT ? "_right" : "";
			return List.of(new Piece(ChestRenderer.LAYERS.select(type), ChestRenderer.modelTransformation(s.getValue(ChestBlock.FACING)),
				"entity/chest/" + base + half));
		}
		if (b instanceof ShulkerBoxBlock box) {
			var colour = box.getColor();
			return List.of(new Piece(ModelLayers.SHULKER_BOX, ShulkerBoxRenderer.modelTransform(s.getValue(ShulkerBoxBlock.FACING)),
				"entity/shulker/shulker" + (colour == null ? "" : "_" + colour.getSerializedName())));
		}
		if (b instanceof DecoratedPotBlock) {
			// (DecoratedPotRenderer's own transformation, a turn about the cell's centre, which it keeps private)
			Direction facing = s.getValue(DecoratedPotBlock.HORIZONTAL_FACING);
			var turn = new Transformation(new Matrix4f().rotateAround(Axis.YP.rotationDegrees(180 - facing.toYRot()), .5f, .5f, .5f));
			return List.of(new Piece(ModelLayers.DECORATED_POT_BASE, turn, "entity/decorated_pot/decorated_pot_base"),
				new Piece(ModelLayers.DECORATED_POT_SIDES, turn, "entity/decorated_pot/decorated_pot_side"));
		}
		if (b instanceof AbstractSkullBlock skull) {
			var type = skull.getType();
			Transformation t = b instanceof WallSkullBlock
				? SkullBlockRenderer.TRANSFORMATIONS.wallTransformation(s.getValue(WallSkullBlock.FACING))
				: SkullBlockRenderer.TRANSFORMATIONS.freeTransformations(s.getValue(SkullBlock.ROTATION));
			String texture = type == SkullBlock.Types.SKELETON ? "entity/skeleton/skeleton"
				: type == SkullBlock.Types.WITHER_SKELETON ? "entity/skeleton/wither_skeleton"
				: type == SkullBlock.Types.ZOMBIE ? "entity/zombie/zombie" : type == SkullBlock.Types.CREEPER ? "entity/creeper/creeper"
				: type == SkullBlock.Types.PIGLIN ? "entity/piglin/piglin" : type == SkullBlock.Types.DRAGON ? "entity/enderdragon/dragon"
				: "entity/player/wide/steve";
			return List.of(new Piece(null, t, texture)); // (the layer: SkullBlockRenderer.createModel)
		}
		if (b instanceof CopperGolemStatueBlock) {
			var pose = s.getValue(CopperGolemStatueBlock.POSE);
			ModelLayerLocation layer = switch (pose) {
				case SITTING -> ModelLayers.COPPER_GOLEM_SITTING;
				case RUNNING -> ModelLayers.COPPER_GOLEM_RUNNING;
				case STAR -> ModelLayers.COPPER_GOLEM_STAR;
				default -> ModelLayers.COPPER_GOLEM;
			};
			return List.of(new Piece(layer, CopperGolemStatueBlockRenderer.modelTransformation(s.getValue(CopperGolemStatueBlock.FACING)),
				"entity/copper_golem/copper_golem" + copper, true));
		}
		if (b instanceof BellBlock)
			return List.of(new Piece(ModelLayers.BELL, new Transformation(new Matrix4f()), "entity/bell/bell_body"));
		return null;
	}

	/**
	 * The faces of a state's pieces, or null with why[0] set when they cannot be a template: a face outside the cell, or
	 * none at all. textures reads an entity texture (null: unreadable, the faces then take a mid grey).
	 */
	static List<Quad> quads(BlockState s, EntityModelSet models, Function<String, Pixels> textures, String[] why) {
		List<Piece> pieces = pieces(s);
		if (pieces == null) { why[0] = "no entry in the entity model table"; return null; }
		List<Quad> out = new ArrayList<>();
		for (Piece piece : pieces) {
			ModelPart root = piece.layer() != null ? models.bakeLayer(piece.layer())
				: SkullBlockRenderer.createModel(models, ((AbstractSkullBlock) s.getBlock()).getType()).root();
			if (piece.statue()) {
				root.y = 0;
				root.zRot = (float) Math.PI;
			}
			Pixels pixels = textures.apply(piece.texture());
			PoseStack stack = new PoseStack();
			stack.mulPose(piece.transform());
			boolean[] outside = {false};
			root.visit(stack, (pose, path, index, cube) -> {
				for (var polygon : cube.polygons) {
					var v = polygon.vertices();
					if (v.length != 4) continue;
					Vector3f[] corners = new Vector3f[4];
					float minU = 1, minV = 1, maxU = 0, maxV = 0;
					for (int k = 0; k < 4; k++) {
						corners[k] = pose.pose().transformPosition(v[k].worldX(), v[k].worldY(), v[k].worldZ(), new Vector3f());
						minU = Math.min(minU, v[k].u()); maxU = Math.max(maxU, v[k].u());
						minV = Math.min(minV, v[k].v()); maxV = Math.max(maxV, v[k].v());
					}
					Vector3f normal = pose.transformNormal(polygon.normal(), new Vector3f());
					if (!(normal.length() > 1e-6f)) continue;
					normal.normalize();
					// A face aligned to an axis that reaches a little past the cell (a decorated pot's neck, by a quarter block)
					// is cut to it; anything further, or a tilted face past it, cannot be a template.
					boolean aligned = Math.max(Math.abs(normal.x), Math.max(Math.abs(normal.y), Math.abs(normal.z))) > .9999f;
					for (Vector3f c : corners) {
						float over = Math.max(Math.max(-c.x, Math.max(-c.y, -c.z)), Math.max(c.x - 1, Math.max(c.y - 1, c.z - 1)));
						if (over > (aligned ? .25f : 1e-4f)) outside[0] = true;
						c.set(Math.clamp(c.x, 0f, 1f), Math.clamp(c.y, 0f, 1f), Math.clamp(c.z, 0f, 1f));
					}
					Vector3f e1 = new Vector3f(corners[1]).sub(corners[0]), e3 = new Vector3f(corners[3]).sub(corners[0]);
					if (e1.cross(e3, new Vector3f()).length() < 1e-6f) continue; // (a face of no area: a flat cube's edge, a cut one)
					float[] colour = mean(pixels, minU, minV, maxU, maxV);
					if (colour == null) continue; // (mostly transparent: cut out to nothing)
					out.add(new Quad(corners, normal, colour));
				}
			});
			if (outside[0]) { why[0] = "its renderer draws it beyond its cell"; return null; }
		}
		if (out.isEmpty()) { why[0] = "its entity model has no faces"; return null; }
		return out;
	}

	private static float linear(int c) {
		float s = c / 255f;
		return s <= .04045f ? s / 12.92f : (float) Math.pow((s + .055f) / 1.055f, 2.4);
	}
	// The mean linear colour of the texels under a face's texture rectangle, or null when under half of them are opaque.
	private static float[] mean(Pixels pixels, float minU, float minV, float maxU, float maxV) {
		if (pixels == null) return new float[] {.2f, .2f, .2f};
		int w = pixels.width(), h = pixels.height();
		int x0 = Math.clamp((int) Math.floor(minU * w + 1e-3f), 0, w - 1), x1 = Math.clamp((int) Math.ceil(maxU * w - 1e-3f), x0 + 1, w);
		int y0 = Math.clamp((int) Math.floor(minV * h + 1e-3f), 0, h - 1), y1 = Math.clamp((int) Math.ceil(maxV * h - 1e-3f), y0 + 1, h);
		double r = 0, g = 0, b = 0;
		int opaque = 0, all = 0;
		for (int y = y0; y < y1; y++)
			for (int x = x0; x < x1; x++) {
				int p = pixels.argb(x, y);
				all++;
				if ((p >>> 24) < 128) continue;
				opaque++;
				r += linear(p >> 16 & 255); g += linear(p >> 8 & 255); b += linear(p & 255);
			}
		if (opaque * 2 < all || opaque == 0) return null;
		return new float[] {(float) (r / opaque), (float) (g / opaque), (float) (b / opaque)};
	}
	private ShadeGiEntityModels() {}
}
