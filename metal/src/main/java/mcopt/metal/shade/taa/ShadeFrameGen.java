/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
 * License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
 * law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
 * OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.shade.taa;

import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.world.phys.Vec3;
import org.joml.Matrix4fc;
import org.jspecify.annotations.Nullable;

/** Locates the live world-depth rectangle and unjittered camera transform used for interpolation. */
public final class ShadeFrameGen {
	private final ShadeMotion fallback = new ShadeMotion();
	private @Nullable ClientLevel fallbackWorld;

	/** Reuse TAA's world-frame collection. With TAA disabled collect once per real interpolated world frame. */
	public int collect(@Nullable ShadeTaa taa, Vec3 position, Matrix4fc view) {
		if (!ShadeMotion.ON) return 0;
		if (taa != null) {
			if (fallbackWorld != null) reset();
			return taa.movers();
		}
		ClientLevel level = Minecraft.getInstance().level;
		if (level != fallbackWorld) {
			reset();
			fallbackWorld = level;
		}
		fallback.update(position, view);
		return fallback.count;
	}

	public void write(@Nullable ShadeTaa taa, long destination, int capacity) {
		if (taa != null) taa.writeEntityMotion(destination, capacity);
		else fallback.write(destination, capacity);
	}

	public void reset() {
		fallback.forget();
		fallbackWorld = null;
	}

	/** TAAU when it stands in for the main target right now and the fix is on (mcopt.shade.framegen.taau), else null. */
	public static @Nullable ShadeTaa swapped() {
		if (!ShadeTaa.ON) return null;
		ShadeTaa t = ShadeTaa.get();
		return t != null && t.swapped() && t.outputTarget() != null ? t : null;
	}
}
