// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import java.util.Map;
import net.minecraft.client.renderer.rendertype.RenderSetup;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/** Sampler name to texture binding (GiTextureBindingAccess), for ShadePlayerGeometry. */
@Mixin(RenderSetup.class)
public interface GiRenderSetupAccess {
	@Accessor("textures")
	Map<String, Object> mcopt$giTextures();
}
