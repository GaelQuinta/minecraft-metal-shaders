package mcopt.metal.mixin.edge;

import java.util.concurrent.CompletableFuture;
import mcopt.metal.EdgeCap;
import net.minecraft.server.level.GenerationChunkHolder;
import net.minecraft.util.StaticCache2D;
import net.minecraft.world.level.chunk.ChunkAccess;
import net.minecraft.world.level.chunk.status.ChunkStatusTasks;
import net.minecraft.world.level.chunk.status.ChunkStep;
import net.minecraft.world.level.chunk.status.WorldGenContext;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

@Mixin(ChunkStatusTasks.class)
abstract class GenSignalMixin {
	// every generation step (never run for a chunk loaded from disk at FULL; 26.4 splits the biomes in two: noise, then upscale);
	// chunks saved part-generated, as at the edge of an explored area, resume at a later step without generateStructureStarts
	@Inject(method = {"generateStructureStarts", "generateStructureReferences", "generateNoiseBiomes", "upscaleBiomes", "buildTerrain", "generateFeatures"}, at = @At("HEAD"))
	private static void mcopt$generating(WorldGenContext context, ChunkStep step, StaticCache2D<GenerationChunkHolder> cache, ChunkAccess chunk,
			CallbackInfoReturnable<CompletableFuture<ChunkAccess>> cir) {
		if (EdgeCap.ON) EdgeCap.generating(chunk.getPos());
	}
}
