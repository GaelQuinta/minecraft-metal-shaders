package mcopt.metal.mixin;

import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureResources;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/**
 * -Dmcopt.metal.atlasDouble: the texture and view everything samples (swapped between the atlas's two copies). 26.4: the atlas
 * holds them as one TextureResources record (no AbstractTexture), which the TextureManager also hands out for its location.
 */
@Mixin(TextureAtlas.class)
public interface AtlasDoubleTextureAccess {
	@Accessor("texture")
	void mcopt$adSetTexture(TextureResources texture);
}
