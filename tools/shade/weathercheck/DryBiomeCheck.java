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
import mcopt.metal.shade.ShadeFrame;
import mcopt.metal.shade.ShadeLook;
import mcopt.metal.shade.weather.ShadeWeather;
import mcopt.metal.shade.weather.WeatherBorder;

/**
 * Offline unit test for Issue #107:
 * 1) WeatherBorder 2-pass Chamfer distance transform, fast path, straight/diagonal/island borders, borderFade=0 parity.
 * 2) Dry-biome sky/fog relief (ShadeFrame.skyRain/fogRain, ShadeLook, ShadeWeather.biomeDry & accelerated drying).
 */
public final class DryBiomeCheck {
	private static void check(boolean cond, String msg) {
		if (!cond) throw new AssertionError("DryBiomeCheck failed: " + msg);
	}

	public static void main(String[] args) {
		// 1. All-wet grid hits fast path (uniformFull == true) and returns 1.0 everywhere.
		WeatherBorder.begin(100, 200, 12);
		for (int z = 188; z <= 212; z++) {
			for (int x = 88; x <= 112; x++) {
				WeatherBorder.setWet(x, z, true);
			}
		}
		WeatherBorder.compute(6f);
		check(WeatherBorder.isUniformFull(), "all-wet grid must stay on fast path");
		check(WeatherBorder.fadeAt(100, 200) == 1f, "all-wet center must be 1");

		// 2. Straight N-S border at x = 0 (x <= 0 dry, x > 0 wet), fadeWidth = 6.
		WeatherBorder.begin(0, 0, 16);
		for (int z = -16; z <= 16; z++) {
			for (int x = -16; x <= 16; x++) {
				WeatherBorder.setWet(x, z, x > 0);
			}
		}
		WeatherBorder.compute(6f);
		check(!WeatherBorder.isUniformFull(), "mixed border must run transform");
		check(WeatherBorder.fadeAt(0, 0) == 0f && WeatherBorder.fadeAt(-5, 0) == 0f, "dry side must be 0");
		float prev = 0f;
		for (int x = 1; x <= 8; x++) {
			float f = WeatherBorder.fadeAt(x, 0);
			check(!Float.isNaN(f) && f >= prev && f <= 1f, "monotonic wet fade at x=" + x + " got " + f);
			prev = f;
		}
		check(WeatherBorder.fadeAt(1, 0) < 0.1f, "1 block from desert should be soft fringe, got " + WeatherBorder.fadeAt(1, 0));
		check(WeatherBorder.fadeAt(7, 0) == 1f, "7 blocks from desert must be full 1.0, got " + WeatherBorder.fadeAt(7, 0));

		// 3. Diagonal border: isotropic distance, strictly in [0, 1].
		WeatherBorder.begin(0, 0, 14);
		for (int z = -14; z <= 14; z++) {
			for (int x = -14; x <= 14; x++) {
				WeatherBorder.setWet(x, z, x + z > 0);
			}
		}
		WeatherBorder.compute(6f);
		check(WeatherBorder.fadeAt(0, 0) == 0f, "diagonal dry cell must be 0");
		float d1 = WeatherBorder.fadeAt(1, 1);
		float d5 = WeatherBorder.fadeAt(5, 5);
		check(d1 > 0f && d1 < d5 && d5 >= 0.99f, "diagonal ramp expected 0 < d1 < d5 <= 1, got " + d1 + ", " + d5);

		// 4. borderFade = 0 restores vanilla hard wall.
		WeatherBorder.compute(0f);
		check(WeatherBorder.isUniformFull() && WeatherBorder.fadeAt(1, 0) == 1f, "fadeWidth=0 must return 1");

		// 5. Dry-biome atmosphere/fog relief parity & monotonicity.
		ShadeFrame wetF = new ShadeFrame();
		wetF.sunDir.set(0.3f, 0.7f, 0.2f).normalize();
		wetF.moonDir.set(-0.3f, -0.7f, -0.2f).normalize();
		wetF.rain = 1f;
		wetF.thunder = 0f;
		wetF.biomeDry = 0f;
		wetF.updateAtmosphere(0.016f, true);
		check(wetF.skyRain() == 1f && wetF.fogRain() == 1f, "biomeDry=0 must preserve raw rain");

		ShadeLook wetL = new ShadeLook();
		wetL.update(wetF, 0, 0.016f);

		ShadeFrame dryF = new ShadeFrame();
		dryF.sunDir.set(wetF.sunDir);
		dryF.moonDir.set(wetF.moonDir);
		dryF.rain = 1f;
		dryF.thunder = 0f;
		dryF.biomeDry = 1f;
		dryF.updateAtmosphere(0.016f, true);
		check(Math.abs(dryF.skyRain() - 0.65f) < 1e-4f, "dry skyRain expected 0.65, got " + dryF.skyRain());
		check(Math.abs(dryF.fogRain() - 0.22f) < 1e-4f, "dry fogRain expected 0.22, got " + dryF.fogRain());
		check(dryF.hazeDensity < wetF.hazeDensity * 0.45f, "dry hazeDensity should be strongly relieved");

		ShadeLook dryL = new ShadeLook();
		dryL.update(dryF, 0, 0.016f);
		check(dryL.mistSigmaBlock() < wetL.mistSigmaBlock() * 0.55f, "dry mistSigma should be relieved");

		// Thunder retains stronger storm mood even in dry biomes.
		dryF.thunder = 1f;
		check(dryF.skyRain() > 0.75f && dryF.fogRain() > 0.35f, "thunder should retain stronger storm atmosphere");

		// 6. ShadeWeather.step biomeDry smoothing + faster drying in dry biomes.
		java.nio.ByteBuffer wb = java.nio.ByteBuffer.allocate(ShadeLook.SIZE).order(java.nio.ByteOrder.LITTLE_ENDIAN);
		ShadeWeather.step(0.016f, 1f, 0f, false, 1e4f, 64f, 0f, 1f, 0f, true, 0f);
		check(ShadeWeather.biomeDry() == 0f, "snap dryTarget=0 must yield 0");
		for (int i = 0; i < 120; i++) {
			ShadeWeather.step(0.1f, 0f, 0f, false, 1e4f, 64f, 0f, 1f, i * 0.1f, false, 0f);
		}
		ShadeWeather.pack(wb);
		float wetInWetBiome = wb.getFloat(ShadeLook.WET);

		ShadeWeather.step(0.016f, 1f, 0f, false, 1e4f, 64f, 0f, 1f, 0f, true, 0f);
		for (int i = 0; i < 120; i++) {
			ShadeWeather.step(0.1f, 0f, 0f, false, 1e4f, 64f, 0f, 1f, i * 0.1f, false, 1f);
		}
		ShadeWeather.pack(wb);
		float wetInDryBiome = wb.getFloat(ShadeLook.WET);
		check(ShadeWeather.biomeDry() > 0.95f, "biomeDry should smooth toward 1 over 12s, got " + ShadeWeather.biomeDry());
		check(wetInDryBiome < wetInWetBiome * 0.70f, "ground should dry faster in dry biome: " + wetInDryBiome + " vs " + wetInWetBiome);

		System.out.println("OK dry biome border & atmosphere relief");
	}
}
