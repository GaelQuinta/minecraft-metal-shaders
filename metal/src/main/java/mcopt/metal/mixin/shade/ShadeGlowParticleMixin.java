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
import net.minecraft.client.particle.GlowParticle;
import net.minecraft.util.LightCoordsUtil;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;

/**
 * The glow particles (the glow squid's sparkles, a waxed or scraped copper block's, the lightning rod's sparks) give their
 * own light the way the self-lit mobs do: block light added to the world's, growing over the particle's life. The shade
 * lighting reads it as torch light, so the squid's mint sparkles came out yellow. Marked like the mobs (ShadeSelfLit): the
 * renderer's level stays, the world's goes in the low nibble.
 */
@Mixin(GlowParticle.class)
abstract class ShadeGlowParticleMixin {
	@Redirect(method = "getLightCoords", at = @At(value = "INVOKE", target = "Lnet/minecraft/util/LightCoordsUtil;addSmoothBlockEmission(IF)I"))
	private int mcopt$ownLight(int world, float emission) {
		int packed = LightCoordsUtil.addSmoothBlockEmission(world, emission);
		if (!ShadeEntity.ON || !ShadeSelfLit.self()) return packed;
		int level = LightCoordsUtil.block(world);
		// UV2.x stores 16 units per level. Keep all four fractional bits until emission raises the whole level.
		// On tagged particles shadeSelfRead needs those bits for world light and UV2.y's low nibble for TAG_SELF.
		// This rounds the emitted level down by at most 15/16. Keeping the fraction would change the world's light.
		if (LightCoordsUtil.block(packed) <= level) return packed;
		return ShadeSelfLit.mark(packed, level, ShadeSelfLit.TAG_SELF);
	}
}
