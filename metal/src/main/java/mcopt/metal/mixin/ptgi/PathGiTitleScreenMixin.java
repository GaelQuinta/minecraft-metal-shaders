// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import mcopt.metal.shade.GiWarmUp;
import net.minecraft.client.gui.screens.TitleScreen;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** The title screen, shown once the game has loaded: path tracing's shader warm-up starts there (GiWarmUp), if it is on. */
@Mixin(TitleScreen.class)
abstract class PathGiTitleScreenMixin {
	@Inject(method = "init", at = @At("TAIL"))
	private void mcopt$giWarmUp(CallbackInfo ci) {
		GiWarmUp.titleScreen();
	}
}
