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

import net.minecraft.world.TickRateManager;

/**
 * How fast the level's own time runs, for the effects that integrate real frame time (the clouds' wind, ShadeClouds; the waving
 * foliage, ShadeFoliage): 0 under /tick freeze, between a /tick step's ticks, 1 at the normal 20 ticks per second, scaled by
 * /tick rate. The game's own clouds move by game ticks, so a frozen world stopped them but not ours.
 * mcopt.shade.tickTime=false (read every frame): always 1, real time as before.
 * Takes the level's TickRateManager, not the level: a ClientLevel passed as a Level makes the verifier load the game's classes in
 * the callers, and ShadeClouds is reached by the offline checks (ShadeLook.pack, layerBase).
 */
public final class ShadeTicks {
	private ShadeTicks() {
	}

	public static float rate(TickRateManager ticking) {
		if (ticking == null || !Live.b("mcopt.shade.tickTime", true)) return 1f;
		return ticking.runsNormally() ? ticking.tickrate() / 20f : 0f;
	}
}
