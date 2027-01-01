package mcopt.metal.mixin.shade;

import mcopt.metal.shade.ShadePlants;
import net.minecraft.client.renderer.chunk.SectionCompiler;
import net.minecraft.world.level.block.RenderShape;
import net.minecraft.world.level.block.state.BlockState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;

/** Vanilla's section compiler leaves short and tall grass out while ShadePlants draws them (OwnMesher does the same itself). */
@Mixin(SectionCompiler.class)
public class ShadePlantHideMixin {
	@Redirect(method = "compile", require = 0, at = @At(value = "INVOKE",
		target = "Lnet/minecraft/world/level/block/state/BlockState;getRenderShape()Lnet/minecraft/world/level/block/RenderShape;"))
	private RenderShape mcopt$hidePlant(BlockState state) {
		return ShadePlants.hides(state) ? RenderShape.INVISIBLE : state.getRenderShape();
	}
}
