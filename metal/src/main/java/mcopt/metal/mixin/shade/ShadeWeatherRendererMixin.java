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

import com.llamalad7.mixinextras.sugar.Local;
import mcopt.metal.shade.weather.ShadeWeather;
import mcopt.metal.shade.weather.WeatherBorder;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.WeatherEffectRenderer;
import net.minecraft.client.renderer.state.level.WeatherRenderState;
import net.minecraft.core.BlockPos;
import net.minecraft.util.Mth;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.phys.Vec3;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.ModifyArg;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * Issue #107: Smoothly fades rain/snow curtains near dry-biome borders (desert, savanna, badlands) so crossing into a
 * desert no longer hits an abrupt 1-block "wall of rain". Registered in mcopt-metal-shade.mixins.json so it is never
 * loaded when mcopt.shade=false (100% vanilla parity).
 */
@Mixin(WeatherEffectRenderer.class)
abstract class ShadeWeatherRendererMixin {
	// Let the border calculation see every wet column, then remove only rain before the buffer is sized and filled.
	@Inject(method = "prepare", at = @At("HEAD"))
	private void mcopt$hideFallingRain(Vec3 cameraPos, WeatherRenderState renderState, CallbackInfo ci) {
		if (!renderState.rainColumns.isEmpty() && ShadeWeather.hideRainColumns()) renderState.rainColumns.clear();
	}

	@Inject(method = "extractRenderState", at = @At("TAIL"))
	private void mcopt$buildWeatherBorder(ClientLevel level, float partialTicks, Vec3 cameraPos, WeatherRenderState renderState, CallbackInfo ci) {
		if (!ShadeWeather.ON || renderState.intensity <= 0f
			|| (renderState.snowColumns.isEmpty() && (renderState.rainColumns.isEmpty() || ShadeWeather.hideRainColumns()))) {
			WeatherBorder.clear();
			return;
		}
		float fadeWidth = WeatherBorder.fadeWidth();
		if (fadeWidth <= 0f) {
			WeatherBorder.clear();
			return;
		}
		int r = renderState.radius;
		int pad = (int) Math.ceil(fadeWidth);
		int extent = r + pad;
		int camX = Mth.floor(cameraPos.x);
		int camY = Mth.floor(cameraPos.y);
		int camZ = Mth.floor(cameraPos.z);

		WeatherBorder.begin(camX, camZ, extent);
		// Mark every rendered column as wet first (0 extra biome queries for open wet columns!).
		for (int i = 0, n = renderState.rainColumns.size(); i < n; i++) {
			WeatherEffectRenderer.ColumnInstance c = renderState.rainColumns.get(i);
			WeatherBorder.setWet(c.x(), c.z(), true);
		}
		for (int i = 0, n = renderState.snowColumns.size(); i < n; i++) {
			WeatherEffectRenderer.ColumnInstance c = renderState.snowColumns.get(i);
			WeatherBorder.setWet(c.x(), c.z(), true);
		}

		BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
		boolean anyDry = false;
		// Only query absent inner columns (e.g. dry cells or roofed columns).
		for (int z = camZ - r; z <= camZ + r; z++) {
			for (int x = camX - r; x <= camX + r; x++) {
				if (WeatherBorder.stateAt(x, z) != 0) continue;
				boolean wet = level.getPrecipitationAt(pos.set(x, camY, z)) != Biome.Precipitation.NONE;
				WeatherBorder.setWet(x, z, wet);
				if (!wet) anyDry = true;
			}
		}
		// Quick perimeter probe at +-extent (stride 4 matches MC's 4x4 biome quart cells) to detect a dry border just outside radius.
		if (!anyDry) {
			for (int d = -extent; d <= extent && !anyDry; d += 4) {
				if (level.getPrecipitationAt(pos.set(camX + d, camY, camZ - extent)) == Biome.Precipitation.NONE
					|| level.getPrecipitationAt(pos.set(camX + d, camY, camZ + extent)) == Biome.Precipitation.NONE
					|| level.getPrecipitationAt(pos.set(camX - extent, camY, camZ + d)) == Biome.Precipitation.NONE
					|| level.getPrecipitationAt(pos.set(camX + extent, camY, camZ + d)) == Biome.Precipitation.NONE) {
					anyDry = true;
				}
			}
		}
		if (!anyDry) {
			WeatherBorder.clear();
			return;
		}
		// Dry border is nearby: sample outer ring (stride 2 on 4x4 biome cells, filling 2x2 blocks) so border distance is exact.
		for (int z = camZ - extent; z <= camZ + extent; z += 2) {
			for (int x = camX - extent; x <= camX + extent; x += 2) {
				if (x >= camX - r && x <= camX + r && z >= camZ - r && z <= camZ + r) continue;
				boolean wet = level.getPrecipitationAt(pos.set(x, camY, z)) != Biome.Precipitation.NONE;
				WeatherBorder.setWet(x, z, wet);
				if (x + 1 <= camX + extent && (x + 1 < camX - r || x + 1 > camX + r || z < camZ - r || z > camZ + r)) {
					WeatherBorder.setWet(x + 1, z, wet);
				}
				if (z + 1 <= camZ + extent && (x < camX - r || x > camX + r || z + 1 < camZ - r || z + 1 > camZ + r)) {
					WeatherBorder.setWet(x, z + 1, wet);
				}
				if (x + 1 <= camX + extent && z + 1 <= camZ + extent
					&& (x + 1 < camX - r || x + 1 > camX + r || z + 1 < camZ - r || z + 1 > camZ + r)) {
					WeatherBorder.setWet(x + 1, z + 1, wet);
				}
			}
		}
		WeatherBorder.compute(fadeWidth);
	}

	@ModifyArg(method = "prepareInstances", at = @At(value = "INVOKE", target = "Lnet/minecraft/util/ARGB;white(F)I"), index = 0)
	private float mcopt$fadeBorderAlpha(float alpha, @Local WeatherEffectRenderer.ColumnInstance column) {
		return alpha * WeatherBorder.fadeAt(column.x(), column.z());
	}
}
