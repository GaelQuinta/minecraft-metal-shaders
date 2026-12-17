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
package mcopt.metal.shade.water;

import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.block.FluidModel;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.core.BlockPos;
import net.minecraft.util.Mth;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.level.material.Fluids;

/**
 * The game-typed half of the water module's per-frame update (ShadeWater stays free of game types): where the water
 * sprites sit in the block atlas (so the shader recognizes water exactly, every face of it, instead of guessing from the
 * vertex colour) and, under water, how far above the eye the surface is. Called from ShadeFrameUpdater.update.
 */
public final class WaterFrame {
	private static final float[] STILL = new float[4], FLOW = new float[4], NONE = new float[4];

	private WaterFrame() {
	}

	public static void update(long ctx, ClientLevel level, double camX, double camY, double camZ, boolean underwater, float wetness, float waterTime) {
		boolean sprites = sprites();
		WaterFlowScan.update(level, camX, camY, camZ); // (FT2.11) moving water near: the translucent terrain's variant with its look
		WaterOpenScan.update(level, camX, camZ); // (2026-11-02, S2) where the swell belongs (only while it is on)
		float surface = underwater && level != null ? surfaceAbove(level, camX, camY, camZ) : 0f;
		wake(level, camX, camZ); // (before frame: its params go in with the water's)
		ShadeWater.frame(ctx, sprites ? STILL : NONE, sprites ? FLOW : NONE, surface, wetness, waterTime);
	}

	/** The player's wake (WaterWake): where the player, or the vehicle they ride, is, and whether that is on an exposed water surface. */
	private static void wake(ClientLevel level, double camX, double camZ) {
		Minecraft mc = Minecraft.getInstance();
		net.minecraft.world.entity.Entity player = mc.player;
		if (level == null || player == null) {
			WaterWake.update(false, camX, camZ, 0, 0, 0, false, false);
			return;
		}
		net.minecraft.world.entity.Entity e = player.getVehicle() != null ? player.getVehicle() : player;
		float partial = mc.getDeltaTracker().getGameTimeDeltaPartialTick(false);
		double x = Mth.lerp(partial, e.xo, e.getX()), y = Mth.lerp(partial, e.yo, e.getY()), z = Mth.lerp(partial, e.zo, e.getZ());
		WaterWake.update(true, camX, camZ, x, y, z, mc.getCameraEntity() == player && onSurface(level, x, y, z), isBoat(player.getVehicle()));
	}

	private static net.minecraft.world.entity.Entity boatChecked;
	private static boolean boatIs;

	/** Whether the vehicle is a boat or a raft (any wood, with or without a chest): by its type's id, which every version names alike. Cached per entity. */
	private static boolean isBoat(net.minecraft.world.entity.Entity vehicle) {
		if (vehicle == null) return false;
		if (vehicle != boatChecked) {
			String id = net.minecraft.core.registries.BuiltInRegistries.ENTITY_TYPE.getKey(vehicle.getType()).getPath();
			boatIs = id.endsWith("boat") || id.endsWith("raft");
			boatChecked = vehicle;
		}
		return boatIs;
	}

	/** Whether (x, y, z) is on an exposed water surface: in the top of a water block with no water above it, within a body's height of it. */
	private static boolean onSurface(ClientLevel level, double x, double y, double z) {
		BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
		for (int dy = 0; dy >= -1; dy--) {
			pos.set(Mth.floor(x), Mth.floor(y) + dy, Mth.floor(z));
			FluidState fluid = level.getFluidState(pos);
			if (!fluid.getType().isSame(Fluids.WATER)) continue;
			double top = pos.getY() + fluid.getHeight(level, pos);
			if (level.getFluidState(pos.above()).getType().isSame(Fluids.WATER)) continue; // deeper: diving, not on the surface
			return y > top - 1.2 && y < top + 0.6;
		}
		return false;
	}

	/** The water sprites' atlas rectangles as last found (still u0 v0 u1 v1, flowing u0 v0 u1 v1; zeros when unknown): M3 coloured shadows. */
	public static void rects(float[] out) {
		System.arraycopy(STILL, 0, out, 0, 4);
		System.arraycopy(FLOW, 0, out, 4, 4);
	}

	private static boolean sprites() {
		try {
			FluidModel model = Minecraft.getInstance().getModelManager().getFluidStateModelSet().get(Fluids.WATER.defaultFluidState());
			rect(model.stillMaterial().sprite(), STILL);
			rect(model.flowingMaterial().sprite(), FLOW);
			return true;
		} catch (RuntimeException e) {
			return false; // models not loaded yet (resource reload): the shader guesses
		}
	}

	private static void rect(TextureAtlasSprite s, float[] out) {
		out[0] = s.getU0();
		out[1] = s.getV0();
		out[2] = s.getU1();
		out[3] = s.getV1();
	}

	/** Camera-relative height of the water surface above the eye (up to 32 blocks), scanning the column upward. */
	private static float surfaceAbove(ClientLevel level, double x, double y, double z) {
		BlockPos.MutableBlockPos pos = BlockPos.containing(x, y, z).mutable();
		float top = (float) y;
		for (int i = 0; i < 32; i++) {
			FluidState fluid = level.getFluidState(pos);
			if (!fluid.getType().isSame(Fluids.WATER)) break;
			top = pos.getY() + fluid.getHeight(level, pos);
			pos.move(0, 1, 0);
		}
		return (float) (top - y);
	}
}
