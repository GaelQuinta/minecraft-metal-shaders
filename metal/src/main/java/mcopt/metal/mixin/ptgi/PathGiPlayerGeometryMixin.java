// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import com.mojang.blaze3d.vertex.PoseStack;
import mcopt.metal.shade.ShadeGiHooks;
import mcopt.metal.shade.ShadePathGi;
import mcopt.metal.shade.ShadePlayerGeometry;
import net.minecraft.client.renderer.LevelRenderer;
import net.minecraft.client.renderer.SubmitNodeCollector;
import net.minecraft.client.renderer.state.level.LevelRenderState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** After the frame's entities are submitted: the player's own model for traced reflections, which nothing draws on screen. */
@Mixin(LevelRenderer.class)
abstract class PathGiPlayerGeometryMixin {
	@Inject(method = "submitEntities", at = @At("RETURN"))
	private void mcopt$capturePlayerForReflections(PoseStack pose, LevelRenderState state, SubmitNodeCollector collector, CallbackInfo ci) {
		// (not without the accessors it casts to; an error turns path tracing off with a notice, never into the frame)
		if (!ShadeGiHooks.playerModel()) return;
		try {
			ShadePlayerGeometry.capture(((LevelRenderer)(Object)this).entityRenderDispatcher(), state);
		} catch (Throwable e) {
			ShadePathGi.fail(e);
		}
	}
}
