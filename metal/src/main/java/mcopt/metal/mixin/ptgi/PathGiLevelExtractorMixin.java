// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;
import mcopt.metal.shade.ShadePathGi;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.extract.LevelExtractor;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
/** Leaving a world releases the traced scene and its history. */
@Mixin(LevelExtractor.class)
abstract class PathGiLevelExtractorMixin {
	@Inject(method = "setLevel", at = @At("RETURN"))
	private void mcopt$closeGiOnDisconnect(ClientLevel level, CallbackInfo ci) {
		if (level == null) {
			ShadePathGi.close();
			mcopt.metal.shade.GiWarmUp.worldLeft(); // (the next world entered starts its own start-up window and timeline)
		}
	}
}
