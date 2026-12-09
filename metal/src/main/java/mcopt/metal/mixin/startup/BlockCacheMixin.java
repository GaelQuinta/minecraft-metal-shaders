package mcopt.metal.mixin.startup;

import mcopt.metal.Startup;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;

/**
 * -Dmcopt.startup.blockCache=parallel|digest|parallel-digest: Blocks' registry loop adds each state to the id map and builds its
 * cache. With parallel, the loop only collects the states (the id map order is unchanged); their caches are built in parallel by
 * {@link BootstrapCacheMixin} once Blocks' class initialisation has finished (from inside it, workers deadlock on its init lock).
 */
@Mixin(Blocks.class)
abstract class BlockCacheMixin {
	@Redirect(method = "lambda$static$435" /* Blocks' registry loop (26.3: $429; tools/mixins/check.sh finds it moving) */, at = @At(value = "INVOKE", target = "Lnet/minecraft/world/level/block/state/BlockState;initCache()V"))
	private static void mcopt$defer(BlockState state) {
		if (Startup.parallelBlockCache()) Startup.deferInitCache(state);
		else state.initCache();
	}
}
