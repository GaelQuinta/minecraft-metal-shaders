// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.shade;

import mcopt.metal.shade.ShadeEntityGeometry;
import net.minecraft.client.renderer.culling.Frustum;
import net.minecraft.client.renderer.entity.EntityRenderer;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.phys.AABB;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;

@Mixin(EntityRenderer.class)
abstract class PathGiEntityFrustumMixin {
	@Redirect(method="shouldRender", at=@At(value="INVOKE",target="Lnet/minecraft/client/renderer/culling/Frustum;isVisible(Lnet/minecraft/world/phys/AABB;)Z",ordinal=0))
	private boolean mcopt$traceNearbyModels(Frustum frustum, AABB box, Entity entity, Frustum original,
	                                        double cameraX, double cameraY, double cameraZ, float partialTick) {
		return frustum.isVisible(box) || ShadeEntityGeometry.includeOffscreen(entity,cameraX,cameraY,cameraZ);
	}
}
