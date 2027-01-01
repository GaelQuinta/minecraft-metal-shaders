/*
 * Copyright 2026 mcbench contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package mcbench.mixin;

import mcbench.MouseFree;
import net.minecraft.client.MouseHandler;
import net.minecraft.client.input.MouseButtonInfo;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** With the cursor free ({@link MouseFreeMixin}), the real pointer's input never reaches the game during a run. */
@Mixin(MouseHandler.class)
abstract class MouseHandlerMixin {
	@Inject(method = "turnPlayer", at = @At("HEAD"), cancellable = true)
	private void mcbench$noTurn(double movementTime, CallbackInfo ci) {
		if (MouseFree.on()) ci.cancel();
	}

	@Inject(method = "onButton", at = @At("HEAD"), cancellable = true)
	private void mcbench$noButton(long handle, MouseButtonInfo info, int action, CallbackInfo ci) {
		if (MouseFree.on()) ci.cancel();
	}

	@Inject(method = "onScroll", at = @At("HEAD"), cancellable = true)
	private void mcbench$noScroll(long handle, double x, double y, CallbackInfo ci) {
		if (MouseFree.on()) ci.cancel();
	}
}
