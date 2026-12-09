package mcopt.metal.mixin.chunk;

import mcopt.metal.chunk.ChunkOpt;
import mcopt.metal.chunk.FastPalette;
import net.minecraft.core.RegistryAccess;
import net.minecraft.world.level.chunk.PalettedContainerFactory;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * C4 (-Dmcopt.chunk.parse=true|verify, -Dmcopt.chunk.serialize=true|verify): the factory's block-state section codec, wrapped by
 * FastPalette: decode clean palettes without DFU (parse), encode without DFU (serialize), otherwise vanilla. Same strategies,
 * same default values, same record. (26.4: sections keep two biome containers, the 4x4x4 noise biomes and the per-block biomes,
 * each with a strategy of its own; FastPalette's biome path was written for 26.3's one container, so both stay vanilla's.)
 */
@Mixin(PalettedContainerFactory.class)
abstract class PalettedContainerFactoryMixin {
	@Inject(method = "create(Lnet/minecraft/core/RegistryAccess;)Lnet/minecraft/world/level/chunk/PalettedContainerFactory;", at = @At("RETURN"), cancellable = true)
	private static void mcopt$fastCodecs(RegistryAccess registries, CallbackInfoReturnable<PalettedContainerFactory> cir) {
		PalettedContainerFactory f = cir.getReturnValue();
		cir.setReturnValue(new PalettedContainerFactory(
			f.blockStatesStrategy(),
			f.defaultBlockState(),
			FastPalette.wrap(f.blockStatesContainerCodec(), ChunkOpt.PARSE_FAST ? tag -> FastPalette.blockStates(tag, f.blockStatesStrategy()) : tag -> null,
				ChunkOpt.SERIALIZE ? c -> FastPalette.encodeBlockStates(c, f.blockStatesStrategy()) : null, "blocks"),
			f.defaultBiome(),
			f.noiseBiomeStrategy(),
			f.noiseBiomeContainerCodec(),
			f.biomeStrategy(),
			f.biomeContainerCodec()));
	}
}
