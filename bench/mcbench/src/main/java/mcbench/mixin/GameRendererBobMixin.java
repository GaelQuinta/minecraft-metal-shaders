/*
 * Copyright 2026 mcbench contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package mcbench.mixin;

import mcbench.BobSim;
import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.client.renderer.state.GameRenderState;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** -Dmcbench.bob (BobSim): the bobView option counts as on while it is set (the dev instances have it off). */
@Mixin(GameRenderer.class)
abstract class GameRendererBobMixin {
	@Shadow @Final private GameRenderState gameRenderState;

	// (26.4: the options' render state is filled by Options.extractRenderState, called from GameRenderer.extract; 26.3: extractOptions)
	@Inject(method = "extract", at = @At(value = "INVOKE",
		target = "Lnet/minecraft/client/Options;extractRenderState(Lnet/minecraft/client/renderer/state/OptionsRenderState;)V", shift = At.Shift.AFTER))
	private void mcbench$bobView(CallbackInfo ci) {
		if (BobSim.active()) this.gameRenderState.optionsRenderState.bobView = true;
	}
}
