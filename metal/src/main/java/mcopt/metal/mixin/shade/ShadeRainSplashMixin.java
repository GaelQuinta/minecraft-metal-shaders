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

import com.llamalad7.mixinextras.injector.v2.WrapWithCondition;
import java.util.concurrent.ThreadLocalRandom;
import mcopt.metal.shade.weather.ShadeWeather;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.core.particles.ParticleTypes;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

/** Filter just the weather tick's splash emission, leaving its position, sound and random sequence intact. */
@Mixin(ClientLevel.class)
abstract class ShadeRainSplashMixin {
	@WrapWithCondition(method = "tickWeatherEffects()V", at = @At(value = "INVOKE",
		target = "Lnet/minecraft/client/multiplayer/ClientLevel;addParticle(Lnet/minecraft/core/particles/ParticleOptions;DDDDDD)V"))
	private boolean mcopt$spawnRainSplash(ClientLevel level, ParticleOptions particle, double x, double y, double z, double dx, double dy, double dz) {
		if (!ShadeWeather.ON || particle != ParticleTypes.RAIN) return true;
		int pct = ShadeWeather.rainSplashesPct();
		return pct == 100 || (pct > 0 && ThreadLocalRandom.current().nextInt(100) < pct);
	}
}
