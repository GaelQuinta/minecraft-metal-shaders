// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import mcopt.metal.shade.TestScreenshot;
import net.minecraft.client.renderer.GameRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** mcopt.test.screenshot.*: the finished frame to PNG for unattended tests (TestScreenshot; one property read while unset). */
@Mixin(GameRenderer.class)
abstract class PathGiScreenshotMixin {
	@Inject(method = "render", at = @At("RETURN"))
	private void mcopt$testScreenshot(CallbackInfo ci) {
		TestScreenshot.frameEnd();
	}
}
