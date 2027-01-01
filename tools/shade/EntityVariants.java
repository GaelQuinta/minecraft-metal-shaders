// Copyright 2027 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
package mcopt.metal.shade;

import java.nio.file.Files;
import java.nio.file.Path;

/** Exercise the production patcher without requiring a game dump or a world. */
public final class EntityVariants {
	private static final String ITEM = "minecraft:pipeline/item_cutout";
	private static final String FRAGMENT = """
		#include <metal_stdlib>
		using namespace metal;
		struct DynamicTransforms { float4x4 ModelViewMat; float4 ColorModulator; };
		struct main0_in
		{
		    float2 texCoord0 [[user(locn0)]];
		};
		struct main0_out
		{
		    float4 color [[color(0)]];
		};
		fragment main0_out main0(main0_in in [[stage_in]], constant DynamicTransforms& dt [[buffer(0)]],
		    texture2d<float> Sampler0 [[texture(0)]], sampler Sampler0Smplr [[sampler(0)]]) {
		    main0_out out;
		    out.color = Sampler0.sample(Sampler0Smplr, in.texCoord0);
		    return out;
		}
		""";

	public static void main(String[] args) throws Exception {
		Path out = Files.createDirectories(Path.of(args[0]));
		boolean pbr = ShadeEntity.PBR;
		if (!Shade.ENABLED) {
			if (pbr || ShadeEntity.HAND || ShadeEntity.wantsMaps(ITEM, new int[]{ShadeRender.RGBA16F}))
				throw new AssertionError("entity shading with shade off");
			return;
		}
		if (ShadeEntity.wantsMaps(ITEM, null) || ShadeEntity.wantsMaps(ITEM, new int[]{ShadeRender.RGBA8}))
			throw new AssertionError("maps outside a redirected pass");
		String prefix = pbr ? "pbr-" : "";
		for (int format : new int[]{ShadeRender.RGBA16F, ShadeRender.RG11B10F}) {
			int[] tagged = {ShadeEntity.handSceneFormat(format)};
			if (!ShadeMsl.handSceneTarget(tagged) || ShadeMsl.hdrTarget(tagged) || ShadeMsl.handTarget(tagged)
				|| ShadeMsl.handSceneTarget(new int[]{format}) || ShadeEntity.wantsMaps(ITEM, tagged) != pbr)
				throw new AssertionError("hand tag " + format);
		}
		if (!pbr) {
			Files.writeString(out.resolve("hand-copy.metal"), ShadeMsl.prelude() + ShadeMsl.resource("shade_hand_scene.metal"));
			Files.writeString(out.resolve("hand-final.metal"), "#define SHADE_HAND_DEPTH\n" + ShadeMsl.post());
		}
		String hand = ShadeEntity.fragmentPatch(ITEM, FRAGMENT, true);
		String scene = ShadeEntity.fragmentPatch(ITEM, FRAGMENT, false, false, false, false, true);
		String item = ShadeEntity.fragmentPatch(ITEM, FRAGMENT);
		String capture = ShadeEntity.fragmentPatch(ITEM, FRAGMENT, false, true);
		if (scene.contains("mcoptGiVolume [[texture(38)]]") != ShadeExperimental.PTGI
			|| !scene.contains("#define MCOPT_HAND\n") || !scene.contains("#define MCOPT_HAND_SCENE\n")
			|| !ShadeEntity.writesGiGuides(capture) || ShadeEntity.writesGiGuides(scene)) throw new AssertionError("hand / GI variant");
		for (String src : new String[]{hand, scene, item, capture}) {
			String entry = src.substring(src.indexOf("fragment main0_out main0("));
			if (src.contains("#define SHADE_ENT_PBR\n") != pbr || entry.contains("[[texture(44)]]"))
				throw new AssertionError("PBR defines or reserved slot");
			for (int slot = 40; slot <= 43; slot++) {
				if (entry.contains("[[texture(" + slot + ")]]") != pbr) throw new AssertionError("PBR texture " + slot);
			}
		}
		if (pbr && (scene.contains("#define SHADE_PBR_SSR\n") != ShadePbr.SSR_HAND
			|| item.contains("#define SHADE_PBR_SSR\n") != ShadePbr.SSR || capture.contains("#define SHADE_PBR_SSR\n")))
			throw new AssertionError("SSR gates");
		Files.writeString(out.resolve(prefix + "hand.metal"), hand);
		Files.writeString(out.resolve(prefix + (ShadeExperimental.PTGI ? "hand-gi.metal" : "hand-scene.metal")), scene);
		Files.writeString(out.resolve(prefix + "item.metal"), item);
		Files.writeString(out.resolve(prefix + "item-gi.metal"), capture);
		String glint = FRAGMENT.replace("sampler Sampler0Smplr", "texture2d<float> GlintSampler [[texture(1)]], sampler GlintSamplerSmplr [[sampler(1)]], sampler Sampler0Smplr")
			.replace("return out;", "out.color += GlintSampler.sample(GlintSamplerSmplr, in.texCoord0); return out;");
		String enchanted = ShadeEntity.fragmentPatch(ITEM, glint, true, false, false, false, true);
		String translucent = ShadeEntity.fragmentPatch("minecraft:pipeline/item_translucent_glint", glint, true);
		String translucentWorld = ShadeEntity.fragmentPatch("minecraft:pipeline/item_translucent_glint", glint);
		String armorGlintName = ShadeEntity.PIPELINES.containsKey("minecraft:pipeline/entity_armor_cutout_no_cull_glint")
			? "minecraft:pipeline/entity_armor_cutout_no_cull_glint" : "minecraft:pipeline/armor_cutout_no_cull_glint";
		String armorGlintCapture = ShadeEntity.fragmentPatch(armorGlintName, glint, false, true);
		if ((enchanted != null) != pbr || (translucent != null) != pbr || (translucentWorld != null) != pbr
			|| (armorGlintCapture != null) != pbr) throw new AssertionError("combined glint gate");
		if (pbr) {
			if (!ShadeEntity.writesGiGuides(armorGlintCapture)) throw new AssertionError("enchanted armour GI guides");
			Files.writeString(out.resolve(ShadeExperimental.PTGI ? "pbr-glint-gi.metal" : "pbr-glint-scene.metal"), enchanted);
			Files.writeString(out.resolve("pbr-translucent-glint.metal"), translucent);
			Files.writeString(out.resolve("pbr-translucent-glint-world.metal"), translucentWorld);
			Files.writeString(out.resolve("pbr-armor-glint-gi.metal"), armorGlintCapture);
			Files.writeString(out.resolve("pbr-armor.metal"), ShadeEntity.fragmentPatch(
				ShadeEntity.PIPELINES.containsKey("minecraft:pipeline/entity_armor_cutout_no_cull") ? "minecraft:pipeline/entity_armor_cutout_no_cull"
					: "minecraft:pipeline/armor_cutout_no_cull", FRAGMENT));
			Files.writeString(out.resolve("pbr-banner-gi.metal"), ShadeEntity.fragmentPatch(
				ShadeEntity.PIPELINES.containsKey("minecraft:pipeline/entity_banner_pattern") ? "minecraft:pipeline/entity_banner_pattern"
					: "minecraft:pipeline/banner_pattern", FRAGMENT, false, true, true));
		}
		String particle = ShadeEntity.fragmentPatch(
			ShadeEntity.PIPELINES.containsKey("minecraft:pipeline/particles_translucent") ? "minecraft:pipeline/particles_translucent"
				: "minecraft:pipeline/translucent_particle", FRAGMENT, false, false, false, true);
		if (particle.contains("#define SHADE_ENT_PBR\n")) throw new AssertionError("particle maps");
		Files.writeString(out.resolve(prefix + "particle-gi.metal"), particle);
	}
}
