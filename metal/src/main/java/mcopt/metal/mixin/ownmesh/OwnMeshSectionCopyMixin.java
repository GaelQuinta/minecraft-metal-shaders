package mcopt.metal.mixin.ownmesh;

import mcopt.metal.own.OwnRegionAccess;
import net.minecraft.client.renderer.chunk.SectionCopy;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.PalettedContainer;
import org.jspecify.annotations.Nullable;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;

/** -Dmcopt.own.mesh.prefill: a section copy's states, for OwnRegion's unpack (26.4: no debug-world special case in SectionCopy any more). */
@Mixin(SectionCopy.class)
abstract class OwnMeshSectionCopyMixin implements OwnRegionAccess.Copy {
	@Shadow
	@Final
	private @Nullable PalettedContainer<BlockState> section;

	@Override
	public @Nullable PalettedContainer<BlockState> mcopt$section() {
		return this.section;
	}
}
