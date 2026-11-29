package mcopt.metal.mixin;

import com.mojang.blaze3d.pipeline.RenderTarget;
import mcopt.metal.FrameGen;
import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.client.renderer.state.GameRenderState;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * Captures the completed world image before the GUI draws. World depth and motion were recorded before HDR post.
 */
@Mixin(GameRenderer.class)
abstract class GameRendererFrameGenMixin {
	@Shadow @Final private RenderTarget mainRenderTarget;
	@Shadow @Final private GameRenderState gameRenderState;

	@Inject(method = "render", at = @At(value = "INVOKE", target = "Lnet/minecraft/client/renderer/fog/FogRenderer;endFrame()V"))
	private void mcopt$frameGenBeforeGui(CallbackInfo ci) {
		FrameGen.beforeGui(this.mainRenderTarget, this.gameRenderState.shouldRenderLevel);
	}
}
