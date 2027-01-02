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

import com.mojang.blaze3d.resource.GraphicsResourceAllocator;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import mcopt.metal.shade.ShadeFrameUpdater;
import mcopt.metal.shade.ShadePost;
import net.minecraft.client.renderer.LevelRenderer;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Native shading's per-frame values, at the top of the level's frame (before its sky and terrain passes). */
@Mixin(LevelRenderer.class)
abstract class ShadeLevelRendererMixin {
	@Shadow
	private boolean shouldRenderSky() {
		throw new AssertionError();
	}

	@Inject(method = "render", at = @At("HEAD"))
	private void mcopt$shadeFrame(GraphicsResourceAllocator resourceAllocator, boolean renderOutline, CameraRenderState cameraState, GpuBufferSlice fogBuffer,
		boolean consistentDepthRequired, CallbackInfo ci) {
		ShadeFrameUpdater.update(cameraState, this.shouldRenderSky());
	}

	@Inject(method = "executeSolid", at = @At("HEAD"))
	private void mcopt$beforeSolid(CallbackInfo ci) {
		ShadePost.beforeSolid();
	}

	@Inject(method = "executeSolid", at = @At("RETURN"))
	private void mcopt$opaqueAo(CallbackInfo ci) {
		ShadePost.opaqueAo();
	}
}
