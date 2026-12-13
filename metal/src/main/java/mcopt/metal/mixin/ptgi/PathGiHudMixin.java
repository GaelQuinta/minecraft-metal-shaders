// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import mcopt.metal.shade.GiWarmUp;
import mcopt.metal.shade.ShadeGiTimings;
import net.minecraft.client.DeltaTracker;
import net.minecraft.client.gui.GuiGraphicsExtractor;
import net.minecraft.client.gui.Hud;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * "Show path-tracing timings" and the bar while path tracing prepares (GiWarmUp.progressBar): in the HUD's own pass, where a
 * hidden GUI (F1) and the world-loading screen skip them, drawn before chat and titles.
 */
@Mixin(Hud.class)
abstract class PathGiHudMixin {
	@Inject(method = "extractRenderState", at = @At(value = "INVOKE",
		target = "Lnet/minecraft/client/gui/Hud;extractDemoOverlay(Lnet/minecraft/client/gui/GuiGraphicsExtractor;Lnet/minecraft/client/DeltaTracker;)V"))
	private void mcopt$giTimings(GuiGraphicsExtractor graphics, DeltaTracker delta, CallbackInfo ci) {
		ShadeGiTimings.hud(graphics, ((Hud) (Object) this).getDebugOverlay().showDebugScreen());
		GiWarmUp.progressBar(graphics);
	}
}
