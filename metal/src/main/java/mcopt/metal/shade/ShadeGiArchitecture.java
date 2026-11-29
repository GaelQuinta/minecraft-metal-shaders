// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import net.minecraft.client.Minecraft;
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
	record Template(int first, int count) {}
	private record Surface(int[] bounds, int flags, int material) {}
	private static final int STRIDE = 16, LIMIT = 65536, MAX_SURFACES = 96, UNITS = 32768;
	private static final Template EMPTY = new Template(0, 0);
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
	static Template get(BlockState state, BlockPos pos) {
		if (!supports(state)) return EMPTY;
		Template previous = fixed.get(state);
		if (previous != null) return previous;
		try {
			return selected(state, pos);
		} catch (RuntimeException unavailable) {
			// A procedural or incomplete resource-pack model can still use the known voxel shape.
			fixed.put(state, EMPTY);
			return EMPTY;
		}
	}
	private static Template selected(BlockState state, BlockPos pos) {
		BlockStateModel model = Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(state);
		parts.clear();
		random.setSeed(state.getSeed(pos));
		model.collectParts(random, parts);
		Template selected = templates.get(parts);
		if (selected == null) {
			selected = bake(parts);
			templates.put(List.copyOf(parts), selected);
		}
		if (model instanceof SingleVariant) fixed.put(state, selected);
		return selected;
	}

	private static Template bake(List<BlockStateModelPart> parts) {
		List<Surface> faces = new ArrayList<>();
		for (BlockStateModelPart part : parts) {
			for (int i = 0; i <= DIRECTIONS.length; i++) {
				Direction cull = i == DIRECTIONS.length ? null : DIRECTIONS[i];
				for (BakedQuad q : part.getQuads(cull)) {
					if (faces.size() >= MAX_SURFACES || q.materialInfo().layer() == ChunkSectionLayer.TRANSLUCENT ||
						q.materialInfo().isTinted()) return EMPTY;
					float[][] mapping = ShadeGiTextures.mapping(q, false);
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
					if (q.materialInfo().layer() == ChunkSectionLayer.CUTOUT) flags |= 8;
					if (cull == q.direction()) flags |= 16;
					int id = ShadeGiTextures.register(q, ShadeGiMaterials.mean(q.materialInfo().sprite()), mapping);
					if (id < 2) return EMPTY;
					faces.add(new Surface(bounds, flags, id));
				}
			}
		}
		if (faces.isEmpty() || count + faces.size() > LIMIT) return EMPTY;
		if (surfaces == null) surfaces = MemoryUtil.memAlloc(LIMIT*STRIDE).order(ByteOrder.LITTLE_ENDIAN);
		int first = count;
		for (Surface face : faces) {
			int offset = STRIDE*count++;
			for (int i = 0; i < 6; i++) surfaces.putShort(offset+2*i,(short)face.bounds[i]);
			surfaces.putShort(offset+12,(short)face.flags).putShort(offset+14,(short)face.material);
		}
		return new Template(first, faces.size());
	}
	static long address() { return surfaces == null ? 0 : MemoryUtil.memAddress(surfaces); }
	static int count() { return count; }
	static void clear() {
		fixed.clear(); templates.clear(); parts.clear(); count = 0;
		if (surfaces != null) { MemoryUtil.memFree(surfaces); surfaces = null; }
	}
	private ShadeGiArchitecture() {}
}
