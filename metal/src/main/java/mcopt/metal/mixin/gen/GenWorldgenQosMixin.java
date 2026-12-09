package mcopt.metal.mixin.gen;

import mcopt.metal.lod.LodGenQos;
import net.minecraft.world.level.levelgen.NoiseBasedChunkGenerator;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** -Dmcopt.gen.worldgenQos=CLASS: a thread filling a chunk from the noise puts itself in that QoS class (once). */
@Mixin(NoiseBasedChunkGenerator.class)
abstract class GenWorldgenQosMixin {
	// (26.4: the worker-side buildTerrain overload, which fills the chunk; 26.3's doFill is gone)
	@Inject(method = "buildTerrain(Lnet/minecraft/world/level/chunk/ChunkAccess;Lnet/minecraft/world/level/levelgen/blending/Blender;Lnet/minecraft/world/level/levelgen/RandomState;Lnet/minecraft/world/level/StructureManager;Lnet/minecraft/server/level/WorldGenRegion;Ljava/util/Set;Lnet/minecraft/world/level/levelgen/NoiseSettings;)Lnet/minecraft/world/level/chunk/ChunkAccess;",
		at = @At("HEAD"))
	private void mcopt$qos(CallbackInfoReturnable<?> cir) {
		LodGenQos.once(LodGenQos.WORLDGEN, "chunk generation");
	}
}
