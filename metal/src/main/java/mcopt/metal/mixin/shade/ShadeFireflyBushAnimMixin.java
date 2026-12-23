/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.mixin.shade;

import mcopt.metal.shade.ShadeFireflies;
import net.minecraft.client.renderer.texture.SpriteContents;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * (mcopt.shade.fireflies.blink) The firefly bush's glowing sprite is one animation for every bush: all of them dimmed and
 * lit in step. While the terrain blinks the texels itself, each on its own cycle (shadeFireflyGlow), the animation is held
 * on its middle frame, where every point is lit. With the key off it goes on from there.
 */
@Mixin(SpriteContents.AnimationState.class)
abstract class ShadeFireflyBushAnimMixin {
	@Shadow
	private int frame;
	@Shadow
	private int subFrame;
	@Shadow
	private boolean isDirty;

	@Inject(method = "tick", at = @At("HEAD"), cancellable = true)
	private void mcopt$hold(CallbackInfo ci) {
		int held = ShadeFireflies.heldFrame(this);
		if (held < 0) return;
		this.isDirty = this.frame != held; // (drawn to the atlas once)
		this.frame = held;
		this.subFrame = 0;
		ci.cancel();
	}
}
