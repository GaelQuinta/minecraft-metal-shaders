/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
 * License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
 * law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
 * OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.mixin.shade;

import mcopt.metal.shade.Live;
import net.minecraft.client.Options;
import net.minecraft.client.renderer.state.OptionsRenderState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * (26.4) The video settings' Improved Fog stays off while the shaders run, as Improved Transparency does (ShadeOitMixin).
 * With it 26.4 draws the sky in a pass of its own into an RGBA8 target and copies it into the main pass after the solid
 * terrain (LevelRenderer.addSkyPass / blitSky), for its terrain's fog to sample: the shaded sky then went through 8 bits
 * instead of into the HDR target, and a hard edge 1 degree below the horizon showed in the copied sky. Off, the sky draws
 * first in the main pass as in 26.3; the shaders fog the terrain themselves. The flag is read every frame (the game copies
 * its options into the frame's render state), so -Dmcopt.shade.improvedFog=true (live, also from a bench variant) lets
 * the game use it anyway.
 */
@Mixin(Options.class)
abstract class ShadeImprovedFogMixin {
	@Unique private static boolean mcopt$logged;

	@Inject(method = "extractRenderState", at = @At("TAIL"))
	private void mcopt$noImprovedFog(OptionsRenderState state, CallbackInfo ci) {
		if (!state.improvedFog || Live.b("mcopt.shade.improvedFog", false)) return;
		if (!mcopt$logged) {
			mcopt$logged = true;
			System.out.println("[mcopt] shade: Improved Fog is on in the video settings: kept off while the shaders run (they fog the world"
				+ " themselves; -Dmcopt.shade.improvedFog=true uses it anyway)");
		}
		state.improvedFog = false;
	}
}
