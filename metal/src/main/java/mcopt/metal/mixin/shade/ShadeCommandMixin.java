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

import java.util.Locale;
import mcopt.metal.shade.LunarOrbit;
import mcopt.metal.shade.ShadeLook;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientPacketListener;
import net.minecraft.network.chat.Component;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * Client-side {@code /eclipse [seconds|stop]} command: triggers a forced total solar eclipse lasting 30 seconds total
 * (first contact through totality to fourth contact) without needing Fabric Command API or server permissions.
 */
@Mixin(ClientPacketListener.class)
abstract class ShadeCommandMixin {
	@Inject(method = "sendCommand", at = @At("HEAD"), cancellable = true)
	private void mcopt$eclipseCommand(String command, CallbackInfo ci) {
		if (command == null) return;
		String trimmed = command.trim();
		String lower = trimmed.toLowerCase(Locale.ROOT);
		if (!lower.equals("eclipse") && !lower.startsWith("eclipse ")) return;

		String[] parts = trimmed.split("\\s+");
		Minecraft mc = Minecraft.getInstance();
		if (parts.length >= 2 && (parts[1].equalsIgnoreCase("stop") || parts[1].equalsIgnoreCase("off"))) {
			LunarOrbit.stopSolarEclipseDemo();
			if (mc.player != null) mc.player.sendSystemMessage(Component.literal("[mcopt] Solar eclipse stopped."));
			ci.cancel();
			return;
		}

		double seconds = 30.0;
		if (parts.length >= 2) {
			try {
				seconds = Double.parseDouble(parts[1]);
			} catch (NumberFormatException e) {
				if (mc.player != null) {
					mc.player.sendSystemMessage(Component.literal("[mcopt] Usage: /eclipse [seconds (5-300) | stop]"));
				}
				ci.cancel();
				return;
			}
		}
		seconds = Math.max(5.0, Math.min(300.0, seconds));
		int seed = LunarOrbit.startSolarEclipseDemo(seconds);
		if (mc.player != null) {
			StringBuilder msg = new StringBuilder(String.format(Locale.ROOT,
				"[mcopt] Forced solar eclipse started (%.0fs total: C1 -> totality -> C4, corona seed %d). Use /eclipse stop to cancel.", seconds, seed));
			if (!ShadeLook.ownMoon()) {
				msg.append(" Note: enable 'Shader moon' to see the disc & corona.");
			}
			if (!LunarOrbit.lastSunUp()) {
				msg.append(" Note: sun is below the horizon — run /time set day to watch.");
			}
			mc.player.sendSystemMessage(Component.literal(msg.toString()));
		}
		ci.cancel();
	}
}
