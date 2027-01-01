// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0 (LICENSE).
package mcopt.metal.shade;

import java.util.function.BooleanSupplier;
import mcopt.metal.shade.clouds.CloudConfig;
import mcopt.metal.shade.light.DynLights;
import mcopt.metal.shade.shadow.ShadowConfig;
import mcopt.metal.shade.shadow.ShadowPass;
import mcopt.metal.shade.taa.ShadeTaa;
import mcopt.metal.shade.terrain.ShadeTerrain;
import mcopt.metal.shade.vl.VlConfig;
import mcopt.metal.shade.water.ShadeWater;
import mcopt.metal.shade.weather.ShadeWeather;

/** Immutable terrain specialization shared by the render thread and background compilers. */
public record ShadeQuality(int tier, int steps, boolean quad, int bakeSize, int exactBudget) {
	private static final ShadeQuality[] OPAQUE = {
		new ShadeQuality(0, 0, false, 0, 0), new ShadeQuality(1, 0, false, 0, 0),
		new ShadeQuality(2, 0, false, 0, 0), new ShadeQuality(3, 0, false, 0, 0)
	};
	private static volatile ShadeQuality active = new ShadeQuality(Shade.TIER, ShadeWater.SSR_STEPS, ShadeWater.SSR_QUAD, ShadeWater.BAKE_SIZE, ShadeWater.SSR_EXACT_BUDGET);

	public static ShadeQuality current() {
		return active;
	}

	public ShadeQuality opaque() {
		return OPAQUE[tier];
	}

	static ShadeQuality requested(int tier) {
		int steps = new int[] {16, 24, 24, 32}[tier];
		int budget = 32;
		String override = ShadeSettings.value("mcopt.shade.ssrSteps");
		if (override != null) {
			try {
				budget = steps = Math.clamp(Integer.decode(override), 4, 64);
			} catch (NumberFormatException ignored) {
				// Same fallback as Integer.getInteger at launch.
			}
		}
		String quad = ShadeSettings.value("mcopt.shade.ssrQuad");
		int bake = Integer.getInteger("mcopt.shade.waterBakeSize", tier >= 2 ? 1024 : 512);
		return new ShadeQuality(tier, steps, quad == null ? tier < 3 : Boolean.parseBoolean(quad), bake >= 1024 ? 1024 : 512, ShadeWater.exactBudget(budget));
	}

	/** Called by the menu between frames. Stage resources before committing the file. */
	static boolean apply(int tier, BooleanSupplier save) {
		ShadeQuality next = requested(tier);
		int res = ShadowConfig.resolution(tier, ShadeSettings.value("mcopt.shade.shadowRes"));
		int tint = ShadeWeather.colorShadowRes(tier);
		boolean preset = tier != Shade.TIER;
		ShadeQuality previous = active;
		boolean terrain = !next.equals(previous);
		boolean shadows = res != ShadowConfig.RES || tint != ShadeWeather.COLOR_SHADOW_RES;
		try (var format = new ShadePost.FormatChange(ShadeConfig.hdrFormat(tier))) {
			if (terrain) ShadeTerrain.prepare(next);
			if (preset) format.prepare();
			if (!ShadowPass.resize(res, tint, save)) return false;
			ShadeSettings.commitProperties();
			if (preset) {
				Shade.PRESET = ShadeSettings.PRESETS[tier];
				Shade.TIER = ShadeConfig.TIER = tier;
				ShadeConfig.BLOOM_LEVELS = tier >= 2 ? 7 : 6;
				format.commit();
				ShadeTaa.reloadPreset();
				CloudConfig.reloadPreset();
				VlConfig.reloadPreset();
				ShadeWeather.reloadPreset(tier);
				DynLights.reloadPreset(tier);
			}
			if (terrain) {
				ShadeWater.reload(next.steps, next.quad, next.bakeSize, next.exactBudget);
				active = next;
			}
			if (terrain || shadows) {
				ShadeTaa taa = ShadeTaa.current();
				if (taa != null) taa.invalidateHistory();
				System.out.println("[mcopt] shade: applied " + next + ", shadow resolution " + res);
			}
			return true;
		} catch (RuntimeException | LinkageError e) {
			System.err.println("[mcopt] shade: cannot apply quality settings: " + e);
			return false;
		} finally {
			// The active snapshot owns the cache, including after a failed compile, allocation or save.
			if (terrain) ShadeTerrain.finishQuality(active != previous);
		}
	}
}
