// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.shade;

import com.mojang.blaze3d.platform.NativeImage;
import net.minecraft.client.renderer.texture.SpriteContents;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/** Read the stitched sprite's source on the client thread, including atlas-generated textures. */
@Mixin(SpriteContents.class)
public interface GiSpriteAccess {
	@Accessor("originalImage")
	NativeImage mcopt$giSourceImage();
}
