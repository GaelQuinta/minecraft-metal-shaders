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

import mcopt.metal.shade.light.DynLightTable;
import mcopt.metal.shade.light.DynLights;
import net.minecraft.client.Minecraft;
import net.minecraft.client.player.LocalPlayer;
import net.minecraft.world.entity.HumanoidArm;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.phys.Vec3;

/**
 * mcopt.shade.handGlow (live; unset, on with path tracing at Balanced or higher: ShadeEntity.handAuto): a lamp held in
 * the first-person hand glows as the placed block does. The hand draws after the final pass with its own tone mapping
 * (ShadePost.handRedirect, shade_entity.metal MCOPT_HAND), and its shader only sees the player's light where it stands,
 * not what it holds. Each frame this tells it, per side of the screen, the held item's light level and the kind of its
 * light (ShadeLook.handGlowRight, handGlow.x / y); the shader then picks the glowing texels and boosts them with the
 * terrain's own tests and gains (shadeHandGlow). Game side, render thread.
 */
public final class ShadeHandGlow {
	public static final String KEY = "mcopt.shade.handGlow";

	private ShadeHandGlow() {
	}

	/** Whether held lamps glow this frame: the key as set, read live, else ShadeEntity.handAuto. */
	static boolean on() {
		return Live.b(KEY, ShadeEntity.handAuto());
	}

	/** Before ShadeLook.pack: the codes of the items the local player holds (0 for none, or with the setting off). */
	static void frame() {
		float right = 0f, left = 0f;
		LocalPlayer player = on() ? Minecraft.getInstance().player : null;
		if (player != null) {
			float main = code(player.getMainHandItem()), off = code(player.getOffhandItem());
			boolean rightMain = player.getMainArm() == HumanoidArm.RIGHT;
			right = rightMain ? main : off;
			left = rightMain ? off : main;
		}
		ShadeLook.handGlowRight = right;
		ShadeLook.handGlowLeft = left;
	}

	/**
	 * (mcopt.shade.handInScene with path tracing) The block light level the lamps the local player holds give it where it
	 * stands: the dynamic level DynLightEntityRendererMixin raises the hand's light to, or 0 when nothing held gives off light
	 * or the hand light is off. The light volume the hand reads holds no moving light, so the hand keeps the raster's block
	 * light where this level is its block light (shade_entity.metal MCOPT_HAND_GI, handGlow.x bits 10 to 13). Render thread.
	 */
	static int heldLevel() {
		Minecraft mc = Minecraft.getInstance();
		LocalPlayer player = mc.player;
		if (player == null || !DynLights.handLight()) return 0;
		if (code(player.getMainHandItem()) == 0f && code(player.getOffhandItem()) == 0f) return 0;
		Vec3 at = player.getLightProbePosition(mc.getDeltaTracker().getGameTimeDeltaPartialTick(false));
		return Math.min(15, Math.max(0, DynLights.levelAt(at.x, at.y, at.z)));
	}

	/** The packed code (ShadeLook.handGlowRight's bit table) of a stack: 0 when it gives off no light. */
	static float code(ItemStack stack) {
		DynLightTable.Def d = DynLightTable.of(stack);
		int level = Math.min(15, Math.round(d.level()));
		if (level <= 0) return 0f;
		// the colour-light volume adds (tint - 1) x the block light's colour; the terrain's coloured glows test its channels
		int code = level;
		if (d.b() > d.r() + 0.15f) code |= 16;
		if (d.g() > d.r() + 0.15f) code |= 32;
		if (d.r() > d.g() + 0.15f) code |= 64;
		if (stack.is(Items.LAVA_BUCKET)) code |= 128;
		if (stack.is(Items.SEA_LANTERN)) code |= 256;
		return code;
	}
}
