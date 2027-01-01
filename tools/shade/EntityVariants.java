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
		for (int format : new int[]{ShadeRender.RGBA16F, ShadeRender.RG11B10F}) {
			int[] tagged = {ShadeEntity.handSceneFormat(format)};
			if (!ShadeMsl.handSceneTarget(tagged) || ShadeMsl.hdrTarget(tagged) || ShadeMsl.handTarget(tagged)
				|| ShadeMsl.handSceneTarget(new int[]{format})) throw new AssertionError("hand tag " + format);
		}
		Files.writeString(out.resolve("hand-copy.metal"), ShadeMsl.prelude() + ShadeMsl.resource("shade_hand_scene.metal"));
		Files.writeString(out.resolve("hand-final.metal"), "#define SHADE_HAND_DEPTH\n" + ShadeMsl.post());
		Files.writeString(out.resolve("hand.metal"), ShadeEntity.fragmentPatch(ITEM, FRAGMENT, true));
		Files.writeString(out.resolve("hand-scene.metal"), "#define MCOPT_HAND_SCENE\n" + ShadeEntity.fragmentPatch(ITEM, FRAGMENT, true));
		String traced = ShadeEntity.fragmentPatch(ITEM, FRAGMENT, true, false, false, false, true);
		if (!traced.contains("mcoptGiVolume [[texture(38)]]") || !traced.contains("#define MCOPT_HAND\n"))
			throw new AssertionError("missing hand GI binding");
		Files.writeString(out.resolve("hand-gi.metal"), traced);
		Files.writeString(out.resolve("item.metal"), ShadeEntity.fragmentPatch(ITEM, FRAGMENT));
		Files.writeString(out.resolve("item-gi.metal"), ShadeEntity.fragmentPatch(ITEM, FRAGMENT, false, true));
		Files.writeString(out.resolve("particle-gi.metal"), ShadeEntity.fragmentPatch(
			ShadeEntity.PIPELINES.containsKey("minecraft:pipeline/particles_translucent") ? "minecraft:pipeline/particles_translucent"
				: "minecraft:pipeline/translucent_particle", FRAGMENT, false, false, false, true));
	}
}
