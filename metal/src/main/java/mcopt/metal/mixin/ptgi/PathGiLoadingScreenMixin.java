// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import mcopt.metal.shade.GiLoadHold;
import net.minecraft.client.gui.GuiGraphicsExtractor;
import net.minecraft.client.gui.components.Button;
import net.minecraft.client.gui.screens.LevelLoadingScreen;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.network.chat.Component;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * The world-loading screen kept open until the first traced frame when a single-player world is entered (GiLoadHold): its
 * close is put off a tick at a time, it pauses the game while held, and it shows one grey line and "Continue without
 * waiting". Not essential (ShadeGiHooks): without it the screen closes as before and the action bar says what is prepared.
 */
@Mixin(LevelLoadingScreen.class)
abstract class PathGiLoadingScreenMixin extends Screen {
	@Shadow private LevelLoadingScreen.Reason reason;
	@Unique private Button mcopt$wait;

	protected PathGiLoadingScreenMixin(Component title) {
		super(title);
	}

	@Inject(method = "tick", at = @At(value = "INVOKE", target = "Lnet/minecraft/client/gui/screens/LevelLoadingScreen;onClose()V"), cancellable = true)
	private void mcopt$giLoadHold(CallbackInfo ci) {
		if (!GiLoadHold.hold(this, this.reason == LevelLoadingScreen.Reason.OTHER)) return;
		ci.cancel();
		if (this.mcopt$wait == null || !this.children().contains(this.mcopt$wait)) { // (once, and again after a resize rebuilt the widgets)
			this.mcopt$wait = this.addRenderableWidget(Button.builder(Component.literal(GiLoadHold.buttonText()), b -> GiLoadHold.skip())
				.bounds(this.width / 2 - 100, this.height - 40, 200, 20).build());
		}
	}

	@Inject(method = "isPauseScreen", at = @At("HEAD"), cancellable = true)
	private void mcopt$giLoadHoldPause(CallbackInfoReturnable<Boolean> cir) {
		if (GiLoadHold.holding(this)) cir.setReturnValue(true);
	}

	@Inject(method = "extractRenderState", at = @At("TAIL"))
	private void mcopt$giLoadHoldLine(GuiGraphicsExtractor graphics, int mouseX, int mouseY, float partial, CallbackInfo ci) {
		if (GiLoadHold.holding(this)) graphics.centeredText(this.font, GiLoadHold.line(), this.width / 2, this.height - 56, 0xFFA0A0A0);
	}
}
