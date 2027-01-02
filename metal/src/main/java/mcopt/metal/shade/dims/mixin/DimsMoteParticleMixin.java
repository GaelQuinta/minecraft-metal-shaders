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
package mcopt.metal.shade.dims.mixin;

import mcopt.metal.shade.ShadeEntity;
import mcopt.metal.shade.ShadeSelfLit;
import mcopt.metal.shade.dims.ShadeDims;
import net.minecraft.client.particle.AshParticle;
import net.minecraft.client.particle.Particle;
import net.minecraft.client.particle.SuspendedParticle;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * Marks the Nether's ambient suspended motes ({@link SuspendedParticle}: warped and crimson spores; {@link AshParticle}:
 * soul sand valley ash) with {@link ShadeSelfLit#TAG_MOTE} in the sky lightmap coordinate's low nibble.
 * {@code shadeEntityShade} then applies {@code shadeDimsMote} only to them rather than every particle drawn through the
 * shared particle pipelines (such as block-breaking {@code TerrainParticle} quads, whose darkened block textures were
 * boosted to a bright uniform floor).
 */
@Mixin(Particle.class)
abstract class DimsMoteParticleMixin {
	@Inject(method = "getLightCoords", at = @At("RETURN"), cancellable = true)
	private void mcopt$moteTag(float partialTick, CallbackInfoReturnable<Integer> cir) {
		if (!ShadeEntity.ON || !ShadeDims.netherPerPixel()) return;
		if (!((Object) this instanceof SuspendedParticle) && !((Object) this instanceof AshParticle)) return;
		int packed = cir.getReturnValueI();
		if ((packed & 0x000F0000) != 0) return;
		cir.setReturnValue(ShadeSelfLit.markMote(packed));
	}
}
