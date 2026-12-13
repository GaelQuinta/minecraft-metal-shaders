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
package mcopt.metal.mixin.shade;

import mcopt.metal.shade.ShadeEntity;
import mcopt.metal.shade.ShadeSelfLit;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.entity.EntityRenderer;
import net.minecraft.core.BlockPos;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.animal.squid.GlowSquid;
import net.minecraft.world.level.LightLayer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * Marks the mobs that give their own light (ShadeSelfLit): those whose renderer hands the lightmap more block light than the
 * world has where they stand (allay, vex, blaze, magma cube, wither and their projectiles at 15, an experience orb at + 7, a
 * glow item frame at 5 or more), and the glow squid, which also carries its phase and whether it is in water. The mark
 * sits in the lightmap coordinates' low nibbles, with the world's block light; shade_selflit.metal reads it. An entity on
 * fire is lit by its fire, and the local player's level may be the light it holds (DynLightEntityRendererMixin): neither is
 * marked. A glow squid made dark by a hit does not ask for its own light beside a block of light 15 (ShadeSelfLit.squidDark).
 */
@Mixin(EntityRenderer.class)
abstract class ShadeSelfLitMixin {
	@Inject(method = "getPackedLightCoords", at = @At("RETURN"), cancellable = true)
	private void mcopt$selfLit(Entity entity, float partialTickTime, CallbackInfoReturnable<Integer> cir) {
		if (!ShadeEntity.ON) return;
		int packed = cir.getReturnValueI();
		if (entity instanceof GlowSquid squid && ShadeSelfLit.squid()) {
			cir.setReturnValue(ShadeSelfLit.mark(ShadeSelfLit.squidDark(packed, squid.getDarkTicksRemaining()), worldBlock(entity, partialTickTime),
				ShadeSelfLit.squidTag(entity.getId(), squid.isInWater())));
			return;
		}
		int level = (packed & 0xFFFF) >> 4;
		if (level == 0 || entity.isOnFire() || entity == Minecraft.getInstance().player || !ShadeSelfLit.self()) return;
		int world = worldBlock(entity, partialTickTime);
		if (level > world) cir.setReturnValue(ShadeSelfLit.mark(packed, world, ShadeSelfLit.TAG_SELF));
	}

	/** The block light of the world where the entity's light is probed: what EntityRenderer.getBlockLightLevel reads. */
	private static int worldBlock(Entity entity, float partialTickTime) {
		return entity.level().getBrightness(LightLayer.BLOCK, BlockPos.containing(entity.getLightProbePosition(partialTickTime)));
	}
}
