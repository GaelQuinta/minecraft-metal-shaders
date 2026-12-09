package mcopt.metal.mixin.lod;

import net.minecraft.world.level.levelgen.material.MaterialRuleContext;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;
import org.spongepowered.asm.mixin.gen.Invoker;

/**
 * Far terrain evaluates the dimension's material rules per column, as the game's surface pass does per block. (26.4: the context's
 * constructor is public, LodNoise makes it directly.)
 */
@Mixin(MaterialRuleContext.class)
public interface LodMaterialContextAccess {
	@Invoker("updateXZ")
	void mcopt$updateXZ(int blockX, int blockZ, int surfaceGradientX, int surfaceGradientZ);

	@Invoker("updateY")
	void mcopt$updateY(int stoneDepthAbove, int stoneDepthBelow, int waterHeight, int blockY);

	/** The preliminary surface is the far terrain's own surface: set it instead of letting the rules scan for it per column. */
	@Accessor("lastUpdateXZ")
	long mcopt$lastUpdateXZ();

	@Accessor("lastMinSurfaceLevelUpdate")
	void mcopt$setLastMinSurfaceLevelUpdate(long update);

	@Accessor("minSurfaceLevel")
	void mcopt$setMinSurfaceLevel(int level);
}
