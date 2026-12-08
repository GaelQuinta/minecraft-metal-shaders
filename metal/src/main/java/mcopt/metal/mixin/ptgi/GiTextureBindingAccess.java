// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import net.minecraft.resources.Identifier;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/** The texture a render type's sampler binds, for ShadePlayerGeometry. */
@Mixin(targets = "net.minecraft.client.renderer.rendertype.RenderSetup$TextureBinding")
public interface GiTextureBindingAccess {
	@Accessor("location")
	Identifier mcopt$giLocation();
}
