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

import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.llamalad7.mixinextras.sugar.Local;
import mcopt.metal.shade.ShadeEntity;
import mcopt.metal.shade.ShadeFireflies;
import mcopt.metal.shade.ShadeSelfLit;
import net.minecraft.core.BlockPos;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.FireflyBushBlock;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

/**
 * (mcopt.shade.fireflies.height) The bush spawns its fireflies anywhere up to 5 blocks above itself. On open ground most
 * of them are then above the eyes, against the sky. The spawn height is scaled to the setting, and the bush's own y is
 * handed to the particle being made (ShadeFireflies.spawnBase), which keeps its flight below that height
 * (ShadeFireflyParticleMixin). Client side and visual only: the fireflies are particles.
 */
@Mixin(FireflyBushBlock.class)
abstract class ShadeFireflyBushBlockMixin {
	@WrapOperation(method = "animateTick", at = @At(value = "INVOKE",
		target = "Lnet/minecraft/world/level/Level;addParticle(Lnet/minecraft/core/particles/ParticleOptions;DDDDDD)V"))
	private void mcopt$lowFlight(Level level, ParticleOptions particle, double x, double y, double z, double dx, double dy, double dz,
		Operation<Void> original, @Local(argsOnly = true) BlockPos pos) {
		float height = ShadeEntity.ON && ShadeSelfLit.self() && ShadeFireflies.on() ? ShadeFireflies.height() : 5f;
		if (height >= 5f) {
			original.call(level, particle, x, y, z, dx, dy, dz);
			return;
		}
		double base = pos.getY();
		ShadeFireflies.spawnBase(base);
		try {
			original.call(level, particle, x, base + (y - base) * (height / 5f), z, dx, dy, dz);
		} finally {
			ShadeFireflies.spawnBase(Double.NaN);
		}
	}
}
