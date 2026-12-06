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
package mcopt.metal.mixin.ownmesh;

import mcopt.metal.own.OwnTerrain;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.extract.LevelExtractor;
import net.minecraft.core.BlockPos;
import net.minecraft.core.SectionPos;
import net.minecraft.tags.FluidTags;
import org.jspecify.annotations.Nullable;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * OwnWaterMerge: a section merges its lake against the faces it predicts across its borders, and the corners of such a face
 * follow the blocks one further on. A change 2 blocks from a section can so change what the section should have built, where
 * vanilla marks only the sections within 1 block of it. With water beside the change those sections mesh again too (after the
 * frame's own, as any section not changed by the player).
 */
@Mixin(LevelExtractor.class)
abstract class OwnMeshWaterReachMixin {
	@Shadow
	private @Nullable ClientLevel level;

	@Shadow
	private void setSectionDirty(int sectionX, int sectionY, int sectionZ, boolean playerChanged) {
	}

	@Inject(method = "setBlockDirty(Lnet/minecraft/core/BlockPos;Z)V", at = @At("TAIL"))
	private void mcopt$waterReach(BlockPos pos, boolean playerChanged, CallbackInfo ci) {
		this.mcopt$reach(pos.getX(), pos.getY(), pos.getZ(), pos.getX(), pos.getY(), pos.getZ());
	}

	@Inject(method = "setBlocksDirty(IIIIII)V", at = @At("TAIL"))
	private void mcopt$waterReachRange(int x0, int y0, int z0, int x1, int y1, int z1, CallbackInfo ci) {
		this.mcopt$reach(x0, y0, z0, x1, y1, z1);
	}

	@Unique
	private void mcopt$reach(int x0, int y0, int z0, int x1, int y1, int z1) {
		ClientLevel level = this.level;
		if (level == null || !OwnTerrain.waterSeams()) return;
		// the sections 2 blocks out in x and z, less those vanilla marked (1 block out): none unless a border is that near
		int sx0 = SectionPos.blockToSectionCoord(x0 - 2), sx1 = SectionPos.blockToSectionCoord(x1 + 2), sz0 = SectionPos.blockToSectionCoord(z0 - 2),
			sz1 = SectionPos.blockToSectionCoord(z1 + 2);
		int vx0 = SectionPos.blockToSectionCoord(x0 - 1), vx1 = SectionPos.blockToSectionCoord(x1 + 1), vz0 = SectionPos.blockToSectionCoord(z0 - 1),
			vz1 = SectionPos.blockToSectionCoord(z1 + 1);
		if (sx0 == vx0 && sx1 == vx1 && sz0 == vz0 && sz1 == vz1) return;
		// only for water within a block of the change: the faces whose corners it can move (a large range: taken to have some)
		if ((long) (x1 - x0 + 3) * (y1 - y0 + 3) * (z1 - z0 + 3) <= 512) {
			boolean water = false;
			BlockPos.MutableBlockPos p = new BlockPos.MutableBlockPos();
			for (int y = y0 - 1; y <= y1 + 1 && !water; y++) {
				for (int z = z0 - 1; z <= z1 + 1 && !water; z++) {
					for (int x = x0 - 1; x <= x1 + 1 && !water; x++) water = level.getFluidState(p.set(x, y, z)).is(FluidTags.WATER);
				}
			}
			if (!water) return;
		}
		int sy0 = SectionPos.blockToSectionCoord(y0 - 1), sy1 = SectionPos.blockToSectionCoord(y1 + 1);
		for (int sz = sz0; sz <= sz1; sz++) {
			for (int sx = sx0; sx <= sx1; sx++) {
				if (sx >= vx0 && sx <= vx1 && sz >= vz0 && sz <= vz1) continue;
				for (int sy = sy0; sy <= sy1; sy++) this.setSectionDirty(sx, sy, sz, false);
			}
		}
	}
}
