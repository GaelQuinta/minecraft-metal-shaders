// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import net.minecraft.client.Minecraft;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.renderer.block.dispatch.BlockStateModel;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.client.renderer.block.dispatch.SingleVariant;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import org.lwjgl.system.MemoryUtil;

/** Baked rectangular surfaces in a block-local coordinate system. Each distinct part selection is stored once. */
final class ShadeGiArchitecture {
	static final String PLANT_KEY = "mcopt.shade.ptgi.meadow";
	// Test switch mcopt.shade.ptgi.test.realModels (off by default): every block the terrain draws with a baked model
	// (candidate) is traced as its own model's faces, as the blocks of supports() always are, in place of a fallback body
	// (ShadeChunkGi.body: its outline boxes and the body rules). A model bake rejects (Template.why), and a block drawn by
	// its block-entity renderer (its terrain model is a particle texture alone, no quads), keeps its body.
	static final String REAL_MODELS = "mcopt.shade.ptgi.test.realModels";
	private static final java.util.Set<net.minecraft.world.level.block.Block> logged = java.util.concurrent.ConcurrentHashMap.newKeySet();
	private static boolean fullLogged;
	// realModels' quads not aligned to an axis (a lectern's desk, a candle's wick, a potted plant's leaves, a hanging sign's
	// chains): each is two records, TILTED then TILTED_NEXT, holding its four corners in the quad's own order (minimum and
	// maximum of the first record the corners 0 and 1, of the second 2 and 3), its direction bits the axis nearest its normal
	// (as BakedQuad.direction gives it). Only with realModels on: ShadeChunkGi starts the scene anew when the switch changes,
	// so no template baked under one setting is read under the other.
	static final int TILTED = 512, TILTED_NEXT = 1024;
	private static boolean tilted;
	/** why: the reason a model was not baked (realModels' log), or null. */
	record Template(int first, int count, int tint, boolean plant, String why) {}
	private record Surface(int[] bounds, int flags, int material, BakedQuad quad) {
		Surface marked(int bit) {
			return new Surface(bounds, flags | bit, material, quad);
		}
	}
	private static final int STRIDE = 16, LIMIT = 65536, MAX_SURFACES = 96, UNITS = 32768;
	private static final Template EMPTY = new Template(0, 0, -1, false, null);
	private static final Direction[] DIRECTIONS = Direction.values();
	private static final Map<BlockState, Template> fixed = new IdentityHashMap<>();
	// Keyed by the part selection, and for a tinted one (realModels) by it and its tint colour (Tinted).
	private static final Map<Object, Template> templates = new HashMap<>();
	private record Tinted(List<BlockStateModelPart> parts, int tint) {}
	// The tint index a part selection's tinted quads share: -1 none, -2 more than one.
	private static final Map<List<BlockStateModelPart>, Integer> tintIndices = new HashMap<>();
	private static final ArrayList<BlockStateModelPart> parts = new ArrayList<>();
	private static final RandomSource random = RandomSource.create(0);
	private static ByteBuffer surfaces;
	private static int count;

	static boolean supports(BlockState state) {
		var block = state.getBlock();
		return block instanceof SlabBlock || block instanceof StairBlock || block instanceof WallBlock ||
			block instanceof FenceBlock || block instanceof FenceGateBlock || block instanceof DoorBlock ||
			block instanceof TrapDoorBlock || block instanceof CarpetBlock || block instanceof SnowLayerBlock ||
			block instanceof BasePressurePlateBlock || block instanceof ButtonBlock || block instanceof LadderBlock ||
			(block instanceof IronBarsBlock && !(block instanceof StainedGlassPaneBlock) && block != Blocks.GLASS_PANE);
	}
	/**
	 * The blocks realModels traces as their models: every non-cube block the terrain draws with a model, except the kinds
	 * kept deliberately as they are: light sources (a non-cube emitter's light is a point at its cell's centre, which its own
	 * faces would hide), liquids, leaves (their cutout cells), rooted plants (the meadow models, behind their own switch),
	 * glass (full blocks, panes and their light, the glass mirrors; also another mod's glass), bars or panes that are no
	 * fence or iron bars. Fences, walls and the rest of supports() are candidates too.
	 */
	static boolean candidate(BlockState state) {
		if (state.isSolidRender() || state.isAir() || state.getRenderShape() != RenderShape.MODEL || state.getLightEmission() > 0)
			return false;
		var block = state.getBlock();
		if (block instanceof LiquidBlock || block instanceof LeavesBlock || (block instanceof CrossCollisionBlock && !supports(state)))
			return false;
		return !ShadeFoliage.rootedPlant(state) && !ShadeChunkGi.glassLike(state) && ShadeGiMaterials.glassKind(state) == 0 &&
			!ShadeGiMaterials.water(state);
	}
	private static final Map<BlockState, Boolean> walked = new java.util.concurrent.ConcurrentHashMap<>();
	/**
	 * A block the terrain draws with a model that the trace would otherwise leave out entirely: one a player walks through (no
	 * collision shape, so no shape boxes and no body: a sign's board, a hanging sign, a rail, redstone dust, a lever), of
	 * candidate()'s kinds (no light source, liquid, leaves, rooted plant or glass), dry, and not a growth the game lets a
	 * placed block replace (vines, roots, lichen, leaf litter, which stay as they are). One whose model has a quad the raster
	 * lights as a block face (axisFaced) is traced as its own model whatever realModels says, tilted quads included, exactly
	 * as realModels traces it. Left out, its faces were no receivers
	 * (giTerrainReceiver: the cell behind them is open), so they kept the raster's untraced light: a sign's board, which the
	 * game draws as a terrain model since its renderer draws only the text, glowed at the lamp's full block light in a dark room
	 * whose walls and floor took the traced light. A model that cannot be baked stays out as before.
	 */
	static boolean walkThrough(BlockState state) {
		return walked.computeIfAbsent(state, s -> {
			try {
				return candidate(s) && !supports(s) && s.getFluidState().isEmpty() && !s.canBeReplaced() &&
					ShadeGiEntityModels.pieces(s) == null &&
					s.getCollisionShape(net.minecraft.world.level.EmptyBlockGetter.INSTANCE, BlockPos.ZERO).isEmpty();
			} catch (RuntimeException needsWorld) {
				return false;
			}
		});
	}
	private static final Map<BlockState, Boolean> axisFaced = new java.util.concurrent.ConcurrentHashMap<>();
	/**
	 * Whether a state's terrain model has a quad the raster lights as a block face (terrain_own.metal: its normal within 25.8
	 * degrees of an axis, snapped to it). Only those fail giTerrainReceiver in an open cell; a model of steeper quads alone (a
	 * crossed plant, sugar cane, a cobweb) has a plant's guide, already traced, and stays out of the trace as before.
	 */
	private static boolean axisFaced(BlockState state) {
		return axisFaced.computeIfAbsent(state, s -> {
			List<BlockStateModelPart> list = new ArrayList<>();
			Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(s).collectParts(RandomSource.create(0), list);
			for (BlockStateModelPart part : list)
				for (int i = 0; i <= DIRECTIONS.length; i++)
					for (BakedQuad q : part.getQuads(i == DIRECTIONS.length ? null : DIRECTIONS[i])) {
						var a = new org.joml.Vector3f(q.position(1)).sub(q.position(0));
						var n = new org.joml.Vector3f(q.position(2)).sub(q.position(0)).cross(a);
						float length = n.length();
						if (length > 1e-12f && Math.max(Math.abs(n.x), Math.max(Math.abs(n.y), Math.abs(n.z))) >= .9f * length) return true;
					}
			return false;
		});
	}
	static Template get(BlockState state, BlockPos pos, boolean architecture, boolean meadow, boolean realModels) {
		return get(state, pos, null, architecture, meadow, realModels);
	}
	static Template get(BlockState state, BlockPos pos, net.minecraft.client.multiplayer.ClientLevel level, boolean architecture,
						boolean meadow, boolean realModels) {
		boolean plant = meadow && ShadeFoliage.rootedPlant(state) && state.getFluidState().isEmpty() &&
						state.getLightEmission() == 0;
		// (a walked-through block bakes as realModels bakes it, tilted quads and tint included, with the switch on or off, so
		// its templates are the same under both)
		boolean walk = !plant && architecture && !realModels && walkThrough(state) && axisFaced(state);
		tilted = realModels || walk;
		if (!plant && (!architecture || !(supports(state) || ((realModels || walk) && candidate(state)))))
			return EMPTY;
		Template previous = fixed.get(state);
		if (previous != null) return previous;
		try {
			Template t = selected(state, pos, plant, realModels || walk ? level : null);
			if (realModels && t.why() != null && logged.add(state.getBlock()))
				System.out.println("[mcopt] PTGI real models: " + state.getBlock() + " keeps its outline boxes: " + t.why());
			if (walk && t.why() != null && logged.add(state.getBlock()))
				System.out.println("[mcopt] PTGI: " + state.getBlock() + " stays out of the traced scene: " + t.why());
			return t;
		} catch (RuntimeException unavailable) {
			// A procedural or incomplete resource-pack model can still use the known voxel shape.
			fixed.put(state, EMPTY);
			return EMPTY;
		}
	}
	private static Template selected(BlockState state, BlockPos pos, boolean plant, net.minecraft.client.multiplayer.ClientLevel level) {
		BlockStateModel model = Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(state);
		parts.clear();
		random.setSeed(state.getSeed(pos));
		model.collectParts(random, parts);
		// realModels: a block its block-entity renderer draws, wholly (a chest, a shulker box, a skull) or in part (a bell's
		// bell, its frame the terrain model's), takes that geometry from its entity model (ShadeGiEntityModels), per state. A
		// bell whose bell cannot be read keeps its whole body.
		if (tilted && !plant && ShadeGiEntityModels.pieces(state) != null) {
			String[] why = new String[1];
			var quads = ShadeGiEntityModels.quads(state, Minecraft.getInstance().getEntityModels(), ShadeGiArchitecture::entityTexture, why);
			Template t;
			if (quads == null) t = rejected(why[0]);
			else {
				List<Surface> extra = new ArrayList<>();
				for (var q : quads) {
					String failed = entityFace(q, extra);
					if (failed != null) { t = rejected(failed); fixed.put(state, t); return t; }
				}
				t = bake(parts, false, -1, extra);
			}
			fixed.put(state, t);
			return t;
		}
		// realModels: a tinted model (a lily pad, vines, redstone dust, a water cauldron) is baked once per tint colour, its
		// texels times the colour (ShadeGiTextures.register), so its traced albedo is the one the raster draws there. The colour
		// is rounded to 32 levels a channel, which bounds the templates a biome blend makes; it depends on the place, so such a
		// state is not fixed.
		int index = -1;
		if (!plant && level != null) {
			Integer known = tintIndices.get(parts);
			if (known == null) tintIndices.put(List.copyOf(parts), known = tintIndex(parts));
			index = known;
		}
		if (index == -2) return rejected("tinted quads of more than one tint source");
		int tint = -1;
		if (index >= 0) {
			var source = Minecraft.getInstance().getBlockColors().getTintSource(state, index);
			int colour = source == null ? 0xffffff : source.colorInWorld(state, level, pos);
			tint = 0;
			for (int shift = 0; shift < 24; shift += 8) tint |= Math.min(255, ((colour >> shift & 255) + 4) & ~7) << shift;
		}
		Object key = tint < 0 ? parts : new Tinted(List.copyOf(parts), tint);
		Template selected = templates.get(key);
		if (selected == null) {
			selected = bake(parts, plant, tint, List.of());
			templates.put(tint < 0 ? List.copyOf(parts) : key, selected);
		}
		if (model instanceof SingleVariant && tint < 0) fixed.put(state, selected);
		return selected;
	}
	private static int tintIndex(List<BlockStateModelPart> parts) {
		int index = -1;
		for (BlockStateModelPart part : parts)
			for (int i = 0; i <= DIRECTIONS.length; i++)
				for (BakedQuad q : part.getQuads(i == DIRECTIONS.length ? null : DIRECTIONS[i])) {
					int t = q.materialInfo().tintIndex();
					if (!q.materialInfo().isTinted()) continue;
					if (index >= 0 && index != t) return -2;
					index = t;
				}
		return index;
	}

	private static Template rejected(String why) {
		return new Template(0, 0, -1, false, why);
	}
	private static Template bake(List<BlockStateModelPart> parts, boolean plant, int tintColour, List<Surface> extra) {
		int tint = -2;
		List<Surface> faces = new ArrayList<>();
		for (BlockStateModelPart part : parts) {
			for (int i = 0; i <= DIRECTIONS.length; i++) {
				Direction cull = i == DIRECTIONS.length ? null : DIRECTIONS[i];
				for (BakedQuad q : part.getQuads(cull)) {
					if (faces.size() >= (plant ? 16 : MAX_SURFACES))
						return rejected("more than " + MAX_SURFACES + " quads");
					if (q.materialInfo().layer() == ChunkSectionLayer.TRANSLUCENT)
						return rejected("translucent quads");
					if (!plant && q.materialInfo().isTinted() && tintColour < 0)
						return rejected("tinted quads");
					int faceTint = q.materialInfo().tintIndex();
					if (plant && tint != -2 && tint != faceTint)
						return EMPTY;
					tint = faceTint;
					float[][] mapping = plant ? ShadeGiTextures.affineMapping(q) : ShadeGiTextures.mapping(q, false);
					boolean tilt = false;
					if (mapping == null && !plant && tilted && planar(q)) {
						mapping = ShadeGiTextures.affineMapping(q);
						tilt = mapping != null;
					}
					if (mapping == null) return rejected(tilted ? "a quad that is no flat rectangle, or its texture not mapped across it" :
						"a quad not aligned to an axis, or its texture not mapped across it");
					if (tilt && faces.size() + 2 > MAX_SURFACES) return rejected("more than " + MAX_SURFACES + " quads");
					int[] bounds = {UNITS, UNITS, UNITS, 0, 0, 0};
					for (int k = 0; k < 4; k++) for (int axis = 0; axis < 3; axis++) {
						float value = q.position(k).get(axis) * UNITS;
						int n = Math.round(value);
						if (!Float.isFinite(value) || n < 0 || n > UNITS) return rejected("a quad outside its cell");
						bounds[axis] = Math.min(bounds[axis], n);
						bounds[axis+3] = Math.max(bounds[axis+3], n);
					}
					var normal = q.direction().getUnitVec3f();
					int axis = q.direction().getAxis().ordinal();
					int flags = axis*2 + (normal.get(axis) > 0 ? 1 : 0);
					if (plant) {
						flags = plantFlags(q, bounds);
						if (flags == 0)
							return EMPTY;
					}
					if (q.materialInfo().layer() == ChunkSectionLayer.CUTOUT || plant)
						flags |= 8;
					if (!plant && !tilt && cull == q.direction())
						flags |= 16;
					int id = ShadeGiTextures.register(q, ShadeGiMaterials.mean(q.materialInfo().sprite()), mapping,
						!plant && q.materialInfo().isTinted() ? tintColour : -1);
					if (id < 2) return rejected("its texture could not be registered (the material registry is full, or an empty sprite)");
					if (tilt) {
						int[][] corners = new int[4][3];
						for (int k = 0; k < 4; k++) for (int a = 0; a < 3; a++) corners[k][a] = Math.round(q.position(k).get(a) * UNITS);
						faces.add(new Surface(new int[] {corners[0][0], corners[0][1], corners[0][2], corners[1][0], corners[1][1], corners[1][2]},
							flags | TILTED, id, q));
						faces.add(new Surface(new int[] {corners[2][0], corners[2][1], corners[2][2], corners[3][0], corners[3][1], corners[3][2]},
							flags | TILTED_NEXT, id, q));
					} else
						faces.add(new Surface(bounds, flags, id, q));
				}
			}
		}
		if (faces.size() + extra.size() > MAX_SURFACES) return rejected("more than " + MAX_SURFACES + " quads");
		faces.addAll(extra);
		if (faces.isEmpty()) return rejected("no quads in its terrain model (drawn by its block-entity renderer)");
		if (count + faces.size() > LIMIT) {
			if (!fullLogged) {
				fullLogged = true;
				System.out.println("[mcopt] PTGI: the baked-model registry is full (" + LIMIT + " faces): further block models keep their " +
					"outline boxes (or nothing, for a block that had none) until the resources reload");
			}
			return rejected("the baked-model registry is full");
		}
		if (plant)
			pairFaces(faces);
		if (surfaces == null) surfaces = MemoryUtil.memAlloc(LIMIT*STRIDE).order(ByteOrder.LITTLE_ENDIAN);
		int first = count;
		for (Surface face : faces) {
			int offset = STRIDE*count++;
			for (int i = 0; i < 6; i++) surfaces.putShort(offset+2*i,(short)face.bounds[i]);
			surfaces.putShort(offset+12,(short)face.flags).putShort(offset+14,(short)face.material);
		}
		return new Template(first, faces.size(), tint, plant, null);
	}
	private static final int PLANT_WINDING = 32, PAIRED_FRONT = 128, PAIRED_BACK = 256;
	// An entity model's face as records: one for a rectangle aligned to an axis, a TILTED pair otherwise; its material one
	// colour, mapped across its plane. Returns why it cannot be, or null.
	private static String entityFace(ShadeGiEntityModels.Quad q, List<Surface> out) {
		var c = q.corners();
		var n = q.normal();
		int axis = Math.abs(n.x) >= Math.abs(n.y) && Math.abs(n.x) >= Math.abs(n.z) ? 0 : Math.abs(n.y) >= Math.abs(n.z) ? 1 : 2;
		int flags = axis * 2 + (n.get(axis) > 0 ? 1 : 0);
		var e1 = new org.joml.Vector3f(c[1]).sub(c[0]);
		var e3 = new org.joml.Vector3f(c[3]).sub(c[0]);
		float[][] mapping = new float[2][4];
		for (int dim = 0; dim < 2; dim++) {
			var e = dim == 0 ? e1 : e3;
			float l = e.lengthSquared();
			if (!(l > 1e-10f)) return "a face of no size in its entity model";
			mapping[dim][0] = e.x / l; mapping[dim][1] = e.y / l; mapping[dim][2] = e.z / l;
			mapping[dim][3] = -(mapping[dim][0] * c[0].x + mapping[dim][1] * c[0].y + mapping[dim][2] * c[0].z);
		}
		int id = ShadeGiTextures.registerFlat(q.colour(), mapping);
		if (id < 2) return "its colour could not be registered (the material registry is full)";
		int[][] k = new int[4][3];
		for (int i = 0; i < 4; i++) for (int a = 0; a < 3; a++) k[i][a] = Math.round(c[i].get(a) * UNITS);
		boolean aligned = Math.abs(n.get(axis)) > .9999f;
		int[] bounds = {UNITS, UNITS, UNITS, 0, 0, 0};
		for (int i = 0; i < 4; i++) for (int a = 0; a < 3; a++) {
			bounds[a] = Math.min(bounds[a], k[i][a]);
			bounds[a + 3] = Math.max(bounds[a + 3], k[i][a]);
		}
		if (aligned) {
			for (int i = 0; i < 4 && aligned; i++)
				for (int a = 0; a < 3; a++)
					if (a != axis && k[i][a] != bounds[a] && k[i][a] != bounds[a + 3]) aligned = false;
			aligned &= bounds[axis] == bounds[axis + 3];
		}
		if (aligned) {
			out.add(new Surface(bounds, flags, id, null));
			return null;
		}
		out.add(new Surface(new int[] {k[0][0], k[0][1], k[0][2], k[1][0], k[1][1], k[1][2]}, flags | TILTED, id, null));
		out.add(new Surface(new int[] {k[2][0], k[2][1], k[2][2], k[3][0], k[3][1], k[3][2]}, flags | TILTED_NEXT, id, null));
		return null;
	}
	// The entity textures ShadeGiEntityModels colours faces from, read through the resource manager (a pack's own).
	private static final Map<String, ShadeGiEntityModels.Pixels> entityTextures = new HashMap<>();
	private static ShadeGiEntityModels.Pixels entityTexture(String path) {
		var known = entityTextures.get(path);
		if (known != null || entityTextures.containsKey(path)) return known;
		ShadeGiEntityModels.Pixels pixels = null;
		try {
			var resource = Minecraft.getInstance().getResourceManager().getResource(net.minecraft.resources.Identifier.withDefaultNamespace("textures/" + path + ".png"));
			if (resource.isPresent())
				try (var in = resource.get().open(); var image = com.mojang.blaze3d.platform.NativeImage.read(in)) {
					int w = image.getWidth(), h = image.getHeight();
					int[] argb = new int[w * h];
					for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) argb[x + y * w] = image.getPixel(x, y);
					pixels = new ShadeGiEntityModels.Pixels() {
						public int width() { return w; }
						public int height() { return h; }
						public int argb(int x, int y) { return argb[x + y * w]; }
					};
				}
		} catch (Exception unreadable) {
			pixels = null;
		}
		entityTextures.put(path, pixels);
		return pixels;
	}
	// A flat quad: its fourth corner on the plane of the other three, within a 1/4096 block.
	private static boolean planar(BakedQuad q) {
		var e1 = new org.joml.Vector3f(q.position1()).sub(q.position0());
		var e2 = new org.joml.Vector3f(q.position3()).sub(q.position0());
		var n = new org.joml.Vector3f(e1).cross(e2);
		float length = n.length();
		if (length < 1e-6f) return false;
		var d = new org.joml.Vector3f(q.position2()).sub(q.position0());
		return Math.abs(d.dot(n)) / length < 1f / 4096;
	}

	// A two-sided intersection can represent a single front/back pair. Layered
	// quads sharing a rectangle retain their original tie ordering.
	private static void pairFaces(List<Surface> faces) {
		for (int i = 0; i < faces.size(); i++) {
			Surface front = faces.get(i);
			if ((front.flags & (PAIRED_FRONT | PAIRED_BACK)) != 0)
				continue;
			int mate = -1;
			for (int j = 0; j < faces.size(); j++) {
				Surface other = faces.get(j);
				if (i == j || (other.flags & 7) != (front.flags & 7) || !Arrays.equals(front.bounds, other.bounds))
					continue;
				if (mate >= 0) {
					mate = -1;
					break;
				}
				mate = j;
			}
			if (mate <= i)
				continue;
			Surface back = faces.get(mate);
			if (((front.flags ^ back.flags) & PLANT_WINDING) == 0 || !mirroredSprite(front.quad, back.quad))
				continue;
			faces.set(i, front.marked(PAIRED_FRONT));
			faces.set(mate, back.marked(PAIRED_BACK));
		}
	}

	private static boolean sameCorner(BakedQuad a, int i, BakedQuad b, int j) {
		for (int axis = 0; axis < 3; axis++)
			if (Math.round(a.position(i).get(axis) * UNITS) != Math.round(b.position(j).get(axis) * UNITS))
				return false;
		return true;
	}

	private static boolean mirroredSprite(BakedQuad a, BakedQuad b) {
		var front = a.materialInfo();
		var back = b.materialInfo();
		var sprite = front.sprite();
		if (sprite != back.sprite() || front.layer() != back.layer() || front.tintIndex() != back.tintIndex() ||
			front.lightEmission() != back.lightEmission())
			return false;
		for (int i = 0; i < 4; i++) {
			int j = 0;
			while (j < 4 && !sameCorner(a, i, b, j))
				j++;
			if (j == 4)
				return false;
			long uv = a.packedUV(i), opposite = b.packedUV(j);
			float u = UVPair.unpackU(uv), backU = UVPair.unpackU(opposite);
			float v = UVPair.unpackV(uv), backV = UVPair.unpackV(opposite);
			boolean mirrored =
				(u == sprite.getU0() && backU == sprite.getU1()) || (u == sprite.getU1() && backU == sprite.getU0());
			if (!mirrored || Float.floatToRawIntBits(v) != Float.floatToRawIntBits(backV) || (v != sprite.getV0() && v != sprite.getV1()))
				return false;
		}
		return true;
	}

	// The two signed slopes of a vertical crossed card. Restrict each template to
	// complete planar rectangles with the vanilla 45-degree azimuth.
	private static int plantFlags(BakedQuad q, int[] bounds) {
		int dx = bounds[3] - bounds[0], dz = bounds[5] - bounds[2];
		if (dx < 16 || Math.abs(dx - dz) > 2 || bounds[4] <= bounds[1])
			return 0;
		int corners = 0, slope = -1;
		for (int i = 0; i < 4; i++) {
			var v = q.position(i);
			int x = Math.round(v.x() * UNITS), y = Math.round(v.y() * UNITS), z = Math.round(v.z() * UNITS);
			boolean plusX = x == bounds[3], top = y == bounds[4], plusZ = z == bounds[5];
			if ((!plusX && x != bounds[0]) || (!top && y != bounds[1]) || (!plusZ && z != bounds[2]))
				return 0;
			int d = plusX == plusZ ? 6 : 7;
			if (slope >= 0 && slope != d)
				return 0;
			slope = d;
			corners |= 1 << ((plusX ? 1 : 0) + (top ? 2 : 0));
		}
		if (corners != 15)
			return 0;
		var a = new org.joml.Vector3f(q.position1()).sub(q.position0());
		var b = new org.joml.Vector3f(q.position2()).sub(q.position0());
		// The raster buffer uses the 0–2 diagonal. The choice becomes visible
		// when only one top corner bends away from a passing entity.
		boolean highX = Math.round(q.position0().x() * UNITS) == bounds[3];
		boolean highY = Math.round(q.position0().y() * UNITS) == bounds[4];
		return slope | (a.cross(b).x() < 0 ? 32 : 0) | (highX != highY ? 64 : 0);
	}
	static long address() { return surfaces == null ? 0 : MemoryUtil.memAddress(surfaces); }
	static int count() { return count; }
	static void clear() {
		fixed.clear(); templates.clear(); tintIndices.clear(); entityTextures.clear(); parts.clear(); count = 0; logged.clear(); fullLogged = false;
		walked.clear(); axisFaced.clear();
		if (surfaces != null) { MemoryUtil.memFree(surfaces); surfaces = null; }
	}
	private ShadeGiArchitecture() {}
}
