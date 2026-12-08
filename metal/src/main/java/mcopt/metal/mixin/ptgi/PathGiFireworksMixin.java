// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import java.util.List;
import mcopt.metal.shade.light.GiEntityLights;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.world.item.component.FireworkExplosion;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(ClientLevel.class)
abstract class PathGiFireworksMixin {
	// A firework's burst has no entity either: a brief light in its stars' colours (mcopt.shade.ptgi.test.entityLights).
	@Inject(method = "createFireworks", at = @At("HEAD"))
	private void mcopt$giFireworks(double x, double y, double z, double dx, double dy, double dz, List<FireworkExplosion> explosions,
		boolean particles, CallbackInfo ci) {
		GiEntityLights.fireworks(x, y, z, explosions);
	}
}
