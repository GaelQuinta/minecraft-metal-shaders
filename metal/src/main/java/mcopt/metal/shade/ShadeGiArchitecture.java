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
	record Template(int first, int count, int tint, boolean plant) {}
	private record Surface(int[] bounds, int flags, int material, BakedQuad quad) {
		Surface marked(int bit) {
			return new Surface(bounds, flags | bit, material, quad);
		}
	}
	private static final int STRIDE = 16, LIMIT = 65536, MAX_SURFACES = 96, UNITS = 32768;
	private static final Template EMPTY = new Template(0, 0, -1, false);
	private static final Direction[] DIRECTIONS = Direction.values();
	private static final Map<BlockState, Template> fixed = new IdentityHashMap<>();
	private static final Map<List<BlockStateModelPart>, Template> templates = new HashMap<>();
	private static final ArrayList<BlockStateModelPart> parts = new ArrayList<>();
	private static final RandomSource random = RandomSource.create(0);
	private static ByteBuffer surfaces;
	private static int count;

	private static boolean supports(BlockState state) {
		var block = state.getBlock();
		return block instanceof SlabBlock || block instanceof StairBlock || block instanceof WallBlock ||
			block instanceof FenceBlock || block instanceof FenceGateBlock || block instanceof DoorBlock ||
			block instanceof TrapDoorBlock || block instanceof CarpetBlock || block instanceof SnowLayerBlock ||
			block instanceof BasePressurePlateBlock || block instanceof ButtonBlock || block instanceof LadderBlock ||
			(block instanceof IronBarsBlock && !(block instanceof StainedGlassPaneBlock) && block != Blocks.GLASS_PANE);
	}
	static Template get(BlockState state, BlockPos pos, boolean architecture, boolean meadow) {
		boolean plant = meadow && ShadeFoliage.rootedPlant(state) && state.getFluidState().isEmpty() &&
						state.getLightEmission() == 0;
		if (!plant && (!architecture || !supports(state)))
			return EMPTY;
		Template previous = fixed.get(state);
		if (previous != null) return previous;
		try {
			return selected(state, pos, plant);
		} catch (RuntimeException unavailable) {
			// A procedural or incomplete resource-pack model can still use the known voxel shape.
			fixed.put(state, EMPTY);
			return EMPTY;
		}
	}
	private static Template selected(BlockState state, BlockPos pos, boolean plant) {
		BlockStateModel model = Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(state);
		parts.clear();
		random.setSeed(state.getSeed(pos));
		model.collectParts(random, parts);
		Template selected = templates.get(parts);
		if (selected == null) {
			selected = bake(parts, plant);
			templates.put(List.copyOf(parts), selected);
		}
		if (model instanceof SingleVariant) fixed.put(state, selected);
		return selected;
	}

	private static Template bake(List<BlockStateModelPart> parts, boolean plant) {
		int tint = -2;
		List<Surface> faces = new ArrayList<>();
		for (BlockStateModelPart part : parts) {
			for (int i = 0; i <= DIRECTIONS.length; i++) {
				Direction cull = i == DIRECTIONS.length ? null : DIRECTIONS[i];
				for (BakedQuad q : part.getQuads(cull)) {
					if (faces.size() >= (plant ? 16 : MAX_SURFACES) ||
						q.materialInfo().layer() == ChunkSectionLayer.TRANSLUCENT ||
						(!plant && q.materialInfo().isTinted()))
						return EMPTY;
					int faceTint = q.materialInfo().tintIndex();
					if (plant && tint != -2 && tint != faceTint)
						return EMPTY;
					tint = faceTint;
					float[][] mapping = plant ? ShadeGiTextures.affineMapping(q) : ShadeGiTextures.mapping(q, false);
					if (mapping == null) return EMPTY;
					int[] bounds = {UNITS, UNITS, UNITS, 0, 0, 0};
					for (int k = 0; k < 4; k++) for (int axis = 0; axis < 3; axis++) {
						float value = q.position(k).get(axis) * UNITS;
						int n = Math.round(value);
						if (!Float.isFinite(value) || n < 0 || n > UNITS) return EMPTY;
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
					if (!plant && cull == q.direction())
						flags |= 16;
					int id = ShadeGiTextures.register(q, ShadeGiMaterials.mean(q.materialInfo().sprite()), mapping);
					if (id < 2) return EMPTY;
					faces.add(new Surface(bounds, flags, id, q));
				}
			}
		}
		if (faces.isEmpty() || count + faces.size() > LIMIT) return EMPTY;
		if (plant)
			pairFaces(faces);
		if (surfaces == null) surfaces = MemoryUtil.memAlloc(LIMIT*STRIDE).order(ByteOrder.LITTLE_ENDIAN);
		int first = count;
		for (Surface face : faces) {
			int offset = STRIDE*count++;
			for (int i = 0; i < 6; i++) surfaces.putShort(offset+2*i,(short)face.bounds[i]);
			surfaces.putShort(offset+12,(short)face.flags).putShort(offset+14,(short)face.material);
		}
		return new Template(first, faces.size(), tint, plant);
	}
	private static final int PLANT_WINDING = 32, PAIRED_FRONT = 128, PAIRED_BACK = 256;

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
		fixed.clear(); templates.clear(); parts.clear(); count = 0;
		if (surfaces != null) { MemoryUtil.memFree(surfaces); surfaces = null; }
	}
	private ShadeGiArchitecture() {}
}
