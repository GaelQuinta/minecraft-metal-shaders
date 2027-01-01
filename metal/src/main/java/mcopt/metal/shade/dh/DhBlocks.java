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
package mcopt.metal.shade.dh;

import java.lang.reflect.Method;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.core.BlockPos;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.CropBlock;
import net.minecraft.world.level.block.SegmentableBlock;
import net.minecraft.world.level.block.VegetationBlock;
import net.minecraft.world.level.block.state.BlockState;

/**
 * The block ids of Distant Horizons 3.5 (its AbstractDhApiRenderDefinition.getBlockId, see DhBlockIdMixin): a class of block for
 * dh_terrain.fs.metal, 0 for everything it lights the same way. DH merges two faces only when their ids are equal, so the classes
 * are few. DH asks from its worker threads.
 */
public final class DhBlocks {
	/** The same numbers in dh_terrain.fs.metal (SHADE_DH_KIND_*). 12 is taken there: DH's own material for water. */
	public static final int PLANT = 1, WARM = 2, COOL = 3;
	private static Method unwrap;
	private static volatile boolean failed;

	private DhBlocks() {
	}

	/** The class of a block, from DH's IDhApiBlockStateWrapper. */
	public static int id(Object wrapper) {
		if (failed || wrapper == null) return 0;
		Object block;
		try {
			Method m = unwrap;
			if (m == null) {
				unwrap = m = Class.forName("com.seibel.distanthorizons.api.interfaces.IDhApiUnsafeWrapper", true, wrapper.getClass().getClassLoader())
					.getMethod("getWrappedMcObject");
			}
			block = m.invoke(wrapper);
		} catch (ReflectiveOperationException | RuntimeException e) {
			failed = true;
			System.out.println("[mcopt] shade dh: no block ids for Distant Horizons (" + e + ")");
			return 0;
		}
		try {
			return block instanceof BlockState state ? kind(state) : 0;
		} catch (RuntimeException e) {
			return 0; // a mod's block whose shape needs its world or its block entity: only that block goes without a class
		}
	}

	static int kind(BlockState state) {
		Block block = state.getBlock();
		if (block == Blocks.SEA_LANTERN) return COOL;
		// lamps that glow on every face, which is all an id can say (a lit pumpkin glows on one)
		if (block == Blocks.GLOWSTONE || block == Blocks.SHROOMLIGHT || block == Blocks.OCHRE_FROGLIGHT
			|| block == Blocks.REDSTONE_LAMP && state.getLightEmission() > 0) return WARM;
		// crossed plants (grass, dry grass, ferns, flowers, saplings); crops stand in rows of upright faces, and leaf litter, petals and
		// wildflowers (SegmentableBlock) lie flat on the ground, lit like it
		return block instanceof VegetationBlock && !(block instanceof CropBlock) && !(block instanceof SegmentableBlock)
			&& state.getCollisionShape(EmptyBlockGetter.INSTANCE, BlockPos.ZERO).isEmpty() ? PLANT : 0;
	}
}
