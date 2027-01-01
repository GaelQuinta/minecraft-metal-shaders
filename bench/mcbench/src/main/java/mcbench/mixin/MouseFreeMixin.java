/*
 * Copyright 2026 mcbench contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package mcbench.mixin;

import com.mojang.blaze3d.platform.InputConstants;
import com.mojang.blaze3d.platform.Window;
import mcbench.MouseFree;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * The bench never needs the mouse (shots and phases set the camera, UI shots press buttons in code), but vanilla grabs the
 * OS cursor whenever no screen is open, so a run locked the user's pointer into the game's display for minutes. While
 * mcbench is active the cursor stays free ({@code -Dmcbench.grabMouse=true} brings vanilla's grab back). The game still
 * counts the mouse as grabbed (no click-to-play state), so {@link MouseHandlerMixin} drops the pointer's moves, clicks and
 * scrolls: a pointer crossing the game's display can't turn the camera, attack or spectate into an entity.
 */
@Mixin(InputConstants.class)
abstract class MouseFreeMixin {
	@Inject(method = "grabMouse(Lcom/mojang/blaze3d/platform/Window;DD)V", at = @At("HEAD"), cancellable = true)
	private static void mcbench$noGrab(Window window, double x, double y, CallbackInfo ci) {
		if (MouseFree.on()) ci.cancel();
	}

	/** Both grab and release warp the pointer into the window (SDL_WarpMouseInWindow): never grabbed, never released. */
	@Inject(method = "releaseMouse(Lcom/mojang/blaze3d/platform/Window;DD)V", at = @At("HEAD"), cancellable = true)
	private static void mcbench$noRelease(Window window, double x, double y, CallbackInfo ci) {
		if (MouseFree.on()) ci.cancel();
	}
}
