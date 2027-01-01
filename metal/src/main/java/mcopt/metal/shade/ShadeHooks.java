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
package mcopt.metal.shade;

import com.mojang.blaze3d.pipeline.RenderTarget;

/** Entry points for the shade mixins (they live in another package; ShadePost keeps its internals package-private). */
public final class ShadeHooks {
	private ShadeHooks() {
	}

	/** GameRenderer.render3dHud HEAD / FogRenderer.endFrame: the HDR world phase ends, post and tone map into main. */
	public static void beforeHand(RenderTarget main) {
		if (ShadeConfig.HDR) ShadePost.beforeHand(main);
	}

	/** GameRenderer.render3dHud after renderItemInHand: the HDR chain that waited for the hand (mcopt.shade.handInScene). */
	public static void afterHandItem() {
		if (ShadeConfig.HDR) ShadePost.afterHandItem();
	}

	/** GameRenderer.render3dHud TAIL: optional player-hand blur when DoF has Sharp hand turned off. */
	public static void afterHand(RenderTarget main) {
		if (ShadeConfig.HDR) ShadePost.afterHand(main);
	}
}
