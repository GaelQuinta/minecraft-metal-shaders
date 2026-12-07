// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import net.minecraft.client.renderer.rendertype.RenderSetup;
import net.minecraft.client.renderer.rendertype.RenderType;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/** The textures a render type samples, for the player model GI reflections trace (ShadePlayerGeometry). */
@Mixin(RenderType.class)
public interface GiRenderTypeAccess {
	@Accessor("state")
	RenderSetup mcopt$giState();
}
