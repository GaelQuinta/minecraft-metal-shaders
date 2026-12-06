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
package mcopt.metal.shade.clouds;

import mcopt.metal.shade.ShadeFrame;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.world.level.gamerules.GameRules;

/**
 * (coherent weather) What the game knows about the weather around the player, for CloudWeather (ShadeClouds sets it before the
 * update). In a class of its own: these use game types the JVM loads to check them, and ShadeClouds also loads without the
 * game (CloudParams asks it for the clouds' style, in the offline preview too).
 */
final class CloudGame {
	/** The camera's block, for its biome. */
	private static final BlockPos.MutableBlockPos BIOME_POS = new BlockPos.MutableBlockPos();
	/** The clouds start gathering this many ticks before the rain: 3 minutes, 15 % of a day. */
	private static final float RAIN_LEAD_TICKS = 3600f;

	private CloudGame() {}

	/**
	 * 0..1: how near the next rain is, where this client can know it: the single-player world's rain timer (a server sends its
	 * clients the rain only once it falls). 0 on a server, while it rains, and with the weather cycle off (the timer stands
	 * still: nothing is coming). A sky held clear ("/weather clear") rains as its time runs out (the game's cycle keeps the rain
	 * timer at 1 meanwhile, ServerLevel.advanceWeatherCycle), so there the clear time is what counts. Plain reads of the server
	 * thread's values.
	 */
	static float rainSoon(Minecraft mc, float rainLevel) {
		try {
			var server = mc.getSingleplayerServer();
			if (server == null) return 0f;
			var weather = server.getWeatherData();
			// Keep gather=1 across the onset ramp while the server has flipped to raining and the client rainLevel is still rising 0->1.
			if (weather.isRaining()) return rainLevel < 1f ? 1f : 0f;
			if (!server.getGameRules().get(GameRules.ADVANCE_WEATHER)) return 0f;
			int ticks = weather.getClearWeatherTime() > 0 ? weather.getClearWeatherTime() : weather.getRainTime();
			return ticks <= 0 ? 0f : Math.max(0f, 1f - ticks / RAIN_LEAD_TICKS);
		} catch (RuntimeException e) {
			return 0f; // a world closing under the frame
		}
	}

	/** The camera's biome's humidity, 0 arid .. 1 jungle (ShadeVl.biomeHumidity; temperate CloudWeather.TEMPERATE). */
	static float biomeHumidity(ClientLevel level, ShadeFrame f) {
		return mcopt.metal.shade.vl.ShadeVl.biomeHumidity(level.getBiome(BIOME_POS.set(Math.floor(f.cameraX), Math.floor(f.cameraY), Math.floor(f.cameraZ))).value());
	}
}
