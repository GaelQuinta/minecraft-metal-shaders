// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.shade;
import mcopt.metal.shade.ShadePathGi;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.world.level.block.state.BlockState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
@Mixin(ClientLevel.class)
abstract class PathGiLevelMixin {
	@Inject(method = "sendBlockUpdated", at = @At("HEAD"))
	private void giBlock(BlockPos p, BlockState a, BlockState b, int flags, CallbackInfo ci) {
		if (a == b) return;
		ShadePathGi.changed(p.getX(), p.getY(), p.getZ());
		// A liquid's occupied height also depends on the fluid directly above it.
		if ((p.getY() & 15) == 0 && a.getFluidState() != b.getFluidState())
			ShadePathGi.changed(p.getX(), p.getY()-1, p.getZ());
	}
	@Inject(method = "setSectionDirtyWithNeighbors", at = @At("HEAD"))
	private void giSection(int x, int y, int z, CallbackInfo ci) {
		ShadePathGi.sectionChanged(x, y, z);
	}
}
