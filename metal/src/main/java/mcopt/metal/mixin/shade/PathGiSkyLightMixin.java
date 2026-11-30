// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.shade;

import mcopt.metal.shade.ShadePathGi;
import net.minecraft.client.multiplayer.ClientChunkCache;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.LightLayer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(ClientChunkCache.class)
abstract class PathGiSkyLightMixin {
	// Propagation publishes section light independently of the block updates that initiated it.
	@Inject(method = "onLightUpdate", at = @At("TAIL"))
	private void mcopt$giSkyChanged(LightLayer layer, SectionPos section, CallbackInfo ci) {
		if (layer == LightLayer.SKY) ShadePathGi.skyChanged(section.x(), section.y(), section.z());
	}
}
