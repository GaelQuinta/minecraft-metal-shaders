// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;
import mcopt.metal.shade.ShadePost;
import net.minecraft.client.renderer.LevelRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
/** The opaque world is complete: traced lighting resolves before water, translucents and particles draw over it. */
@Mixin(LevelRenderer.class)
abstract class PathGiLevelRendererMixin {
	@Inject(method = "executeSolid", at = @At("RETURN"))
	private void mcopt$giOpaqueFinished(CallbackInfo ci) {
		ShadePost.afterOpaque();
	}
}
