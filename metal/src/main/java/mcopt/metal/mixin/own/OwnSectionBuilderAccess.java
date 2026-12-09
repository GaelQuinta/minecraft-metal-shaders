package mcopt.metal.mixin.own;

import com.mojang.blaze3d.vertex.SectionBufferBuilder;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Invoker;

/** (26.4) OwnSectionSink: a face into the game's section format with a brightness and light per corner (what addQuad's public forms pack). */
@Mixin(SectionBufferBuilder.class)
public interface OwnSectionBuilderAccess {
	@Invoker("addQuad")
	void mcopt$addFace(BakedQuad quad, float x, float y, float z, int color, int brightnessPacked, long lightCoordsPacked);
}
