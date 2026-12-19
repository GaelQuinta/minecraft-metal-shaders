// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.nio.file.Files;
import java.nio.file.Path;
import mcopt.metal.shade.clouds.CloudConfig;
import mcopt.metal.shade.shadow.ShadowConfig;
import mcopt.metal.shade.taa.TaaConfig;
import mcopt.metal.shade.vl.VlConfig;
import mcopt.metal.shade.water.ShadeWater;

public class QualityCheck {
	private static void check(boolean pass, String message) {
		if (!pass) throw new AssertionError(message);
	}

	private static ShadeOption find(String key) {
		return ShadeOptions.all().stream().filter(o -> o.key.equals("mcopt.shade." + key)).findFirst().orElseThrow();
	}

	public static void main(String[] args) throws Exception {
		long ctx = mcopt.metal.MetalBridge.createHeadlessContext();
		check(ShadeBindings.init(ctx) && !ShadeBindings.fallback(), "headless Metal");
		check(ShadePost.init(), "post processing");
		// Simulate the first world target without opening a window. The same-size path must notice format changes.
		var resize = ShadePost.class.getDeclaredMethod("resize", int.class, int.class);
		resize.setAccessible(true);
		resize.invoke(null, 640, 360);
		var targets = ShadePost.class.getDeclaredField("hdr");
		targets.setAccessible(true);
		long[] hdr = (long[]) targets.get(null);
		var bloom = ShadePost.class.getDeclaredMethod("sizeBloom", int.class, int.class);
		bloom.setAccessible(true);
		var levels = ShadePost.class.getDeclaredField("bloomLevels");
		levels.setAccessible(true);
		long first = ((long[]) levels.get(null))[0];
		long previous = hdr[0];
		int format = ShadeConfig.HDR_FORMAT, baked = 0;
		Path dir = Path.of("instance"), file = dir.resolve("config/mcopt.properties");
		Files.createDirectories(file.getParent());
		String original = "# unrelated\nother=true\nmcopt.shade.preset=balanced\nmcopt.shade.ev: 0.50\n";
		Files.writeString(file, original);
		System.setProperty(ShadeSettings.EV, "0.50");
		ShadeOption ev = find("ev"), sat = find("user.saturation"), res = find("shadowRes");
		ShadeOption steps = find("ssrSteps"), quad = find("ssrQuad");
		ShadeSettings.beginEdit();
		ev.set(-8);
		sat.set(0);
		ShadeSettings.sync();
		check(ShadeSettings.saturation() == 0 && ShadeSettings.ev() == -0.8f, "preview");
		ShadeOptions.PRESET.set(3);
		check(res.pos() == 3 && steps.pos() == 3 && quad.pos() == 0, "draft defaults");
		res.set(4);
		steps.set(4);
		ShadeSettings.beginEdit();
		ShadeSettings.save(dir);
		check(Shade.TIER == 1 && ShadowConfig.RES == 2048 && ShadeWater.SSR_STEPS == 24, "deferred");
		check(Files.readString(file).equals(original), "no implicit save");
		ShadeSettings.cancelEdit();
		check(System.getProperty(ShadeSettings.EV).equals("0.50") && System.getProperty(sat.key) == null, "restore overrides");
		check(ShadeSettings.saturation() == 1 && ShadeOptions.PRESET.pos() == 1 && res.pos() == 2, "cancel");
		ShadeSettings.beginEdit();
		ev.set(8);
		ShadeOptions.PRESET.set(0);
		check(!ShadeSettings.applyEdit(file), "failed save must report failure");
		check(Shade.TIER == 1 && hdr[0] == previous && Files.readString(file).equals(original), "failed save leaves preset and file intact");
		check(ShadeSettings.applyEdit(dir), "retry");
		check(hdr[0] != previous, "new HDR allocation");
		previous = hdr[0];
		format = ShadeConfig.HDR_FORMAT;
		check(Files.readString(file).contains("other=true") && Files.readString(file).contains("mcopt.shade.ev=0.8"), "saved");
		for (int tier : new int[] {0, 1, 2, 3, 1, 0, 3}) {
			ShadeSettings.beginEdit();
			ShadeOptions.PRESET.set(tier);
			check(ShadeSettings.applyEdit(dir), "apply");
			bloom.invoke(null, 640, 360);
			long[] pyramid = (long[]) levels.get(null);
			check(pyramid[0] == first && pyramid.length == (tier >= 2 ? 7 : 6), "bloom tail resize");
			check((format == ShadeConfig.HDR_FORMAT) == (hdr[0] == previous), "selective HDR replacement");
			previous = hdr[0];
			format = ShadeConfig.HDR_FORMAT;
			if (baked != ShadeWater.BAKE_SIZE) {
				long enc = mcopt.metal.MetalBridge.createHeadlessEncoder(ctx);
				ShadeWater.bake(ctx, enc);
				mcopt.metal.MetalBridge.commitAndWait(enc);
				baked = ShadeWater.BAKE_SIZE;
				var failed = ShadeWater.class.getDeclaredField("bakeFailed");
				failed.setAccessible(true);
				check(!failed.getBoolean(null), "wave bake after resize");
			}
			long water = ShadeRender.library(ShadeMsl.ownFragmentSource(true, 0));
			mcopt.metal.MetalBridge.release(water);
			check(Shade.TIER == tier && ShadeConfig.TIER == tier && TaaConfig.PRESET.ordinal() == tier, "tier");
			check(ShadowConfig.RES == new int[] {1536, 2048, 2048, 3072}[tier], "shadow size");
			check(CloudConfig.steps() == new int[] {14, 20, 40, 56}[tier], "clouds");
			check(VlConfig.STEPS == new int[] {8, 12, 16, 24}[tier], "rays");
			check(ShadeWater.SSR_STEPS == new int[] {16, 24, 24, 32}[tier] && ShadeWater.SSR_QUAD == (tier < 3), "water preset");
			check(ShadeConfig.HDR_FORMAT == (tier == 0 ? 92 : 115), "scene format");
			check(Files.readString(file).contains("mcopt.shade.preset=" + Shade.PRESET), "explicit preset");
		}
		ShadeQuality before = ShadeQuality.current();
		ShadeSettings.beginEdit();
		steps.set(4);
		quad.set(1);
		res.set(4);
		check(ShadeSettings.applyEdit(dir), "manual override");
		check(ShadeQuality.current().opaque().equals(before.opaque()), "opaque stage reuse");
		String src = ShadeMsl.ownFragmentSource(true, 0);
		check(src.contains("#define SHADE_SSR_STEPS 48") && src.contains("#define SHADE_SSRH_BUDGET 48") && src.contains("#define SHADE_SSR_QUAD 1"), "water defines");
		check(ShadeMsl.ownFragmentSource(true, 0, false, before).contains("#define SHADE_SSR_STEPS 32"), "queued compiler snapshot");
		ShadeSettings.beginEdit();
		ShadeOptions.PRESET.set(0);
		check(ShadeSettings.applyEdit(dir) && ShadowConfig.RES == 4096 && ShadeWater.SSR_STEPS == 48, "keep overrides");
		ShadeSettings.beginEdit();
		res.reset();
		steps.reset();
		quad.reset();
		check(ShadeSettings.applyEdit(dir) && ShadowConfig.RES == 1536 && ShadeWater.SSR_STEPS == 16, "reset to inherited");
		check(!Files.readString(file).contains(res.key), "removed override");
		ShadeSettings.beginEdit();
		find("clouds.steps").set(30);
		check(ShadeSettings.applyEdit(dir) && CloudConfig.steps() == 30, "explicit cloud steps");
		ShadeSettings.beginEdit();
		find("clouds.steps").reset();
		find("water.quality").reset();
		ShadeOptions.PRESET.set(3);
		check(ShadeSettings.applyEdit(dir) && CloudConfig.steps() == 56 && find("water.quality").pos() == 2, "reset follows next preset");
		ShadeSettings.beginEdit();
		ev.set(-10);
		ShadeSettings.cancelEdit();
		check(System.getProperty(ev.key).equals("0.8"), "cancel to most recent Apply");
		ShadeSettings.beginEdit();
		ShadeToggle.set(dir, false);
		check(!ShadeToggle.target() && Shade.ENABLED && !Files.readString(file).contains("mcopt.shade=false"), "master switch staged");
		ShadeSettings.cancelEdit();
		check(ShadeToggle.target(), "master switch cancelled");
		System.out.println("PASS preview, cancel, save failure, retry, all presets, manual overrides, reset and shader keys");
	}
}
