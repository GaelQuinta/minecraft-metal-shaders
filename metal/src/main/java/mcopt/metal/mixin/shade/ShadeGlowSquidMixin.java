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

import mcopt.metal.shade.ShadeEntity;
import mcopt.metal.shade.ShadeSelfLit;
import mcopt.metal.shade.dims.ShadeDims;
import net.minecraft.client.renderer.entity.GlowSquidRenderer;
import net.minecraft.client.renderer.entity.LivingEntityRenderer;
import net.minecraft.client.renderer.entity.SquidRenderer;
import net.minecraft.client.renderer.entity.state.LivingEntityRenderState;
import net.minecraft.client.renderer.rendertype.RenderType;
import net.minecraft.client.renderer.rendertype.RenderTypes;
import net.minecraft.resources.Identifier;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * The glow squid's clear body (mcopt.shade.glowSquid.opacity or .dayOpacity below 1): its model goes through the game's
 * translucent entity pipeline, the one the game itself uses for a mob only its team can see, so that shade_selflit.metal's
 * alpha blends it over what is behind. Back faces are culled there: the body shows the cave through it, not its own far side.
 * Only with the look on (mcopt.shade.glowSquid, at startup) and where the shader lights entities (the overworld, or the Nether
 * and End with their own lighting: elsewhere shade_entity.metal keeps the game's colour and alpha, so the body stays solid).
 */
@Mixin(LivingEntityRenderer.class)
abstract class ShadeGlowSquidMixin<S extends LivingEntityRenderState> {
	@Shadow
	public abstract Identifier getTextureLocation(S state);

	@Inject(method = "getRenderType", at = @At("HEAD"), cancellable = true)
	private void mcopt$clearSquid(S state, boolean isBodyVisible, boolean forceTransparent, boolean appearGlowing, CallbackInfoReturnable<RenderType> cir) {
		if (!ShadeSelfLit.SQUID_ON || !isBodyVisible || forceTransparent || !ShadeEntity.ON || !((Object) this instanceof SquidRenderer)) return;
		if (!ShadeDims.entitiesLit()) return;
		if ((Object) this instanceof GlowSquidRenderer && ShadeSelfLit.squidTranslucent())
			cir.setReturnValue(RenderTypes.entityTranslucentCull(this.getTextureLocation(state)));
	}
}
