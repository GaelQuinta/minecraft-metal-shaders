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
import net.minecraft.resources.Identifier;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * Tells ShadeFireflies which animation is the firefly bush's glowing sprite's (block/firefly_bush_emissive), so that
 * ShadeFireflyBushAnimMixin can hold it on one frame while the terrain blinks its texels itself, and which sprite it is,
 * so that the mesher gives its quads the plant's own light (ShadeFireflies.ownLight).
 */
@Mixin(SpriteContents.class)
abstract class ShadeFireflyBushSpriteMixin {
	@Shadow
	public abstract Identifier name();

	@Shadow
	private int getFrameCount() {
		throw new AssertionError();
	}

	@Inject(method = "createAnimationState", at = @At("RETURN"))
	private void mcopt$fireflyBush(CallbackInfoReturnable<SpriteContents.AnimationState> cir) {
		Identifier name = name();
		if (cir.getReturnValue() != null && name.getNamespace().equals("minecraft") && name.getPath().equals("block/firefly_bush_emissive")) {
			ShadeFireflies.bushAnimation(cir.getReturnValue(), getFrameCount());
			ShadeFireflies.bushSprite(this);
		}
	}
}
