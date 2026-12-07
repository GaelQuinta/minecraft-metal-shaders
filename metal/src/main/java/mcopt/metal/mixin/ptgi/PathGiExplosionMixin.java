// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import mcopt.metal.shade.light.GiEntityLights;
import net.minecraft.client.multiplayer.ClientPacketListener;
import net.minecraft.network.protocol.game.ClientboundExplodePacket;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(ClientPacketListener.class)
abstract class PathGiExplosionMixin {
	// An explosion has no entity: its flash is a brief light (mcopt.shade.ptgi.test.entityLights). At the end, so only the
	// render thread's pass counts (the handler first hands the packet over from the network thread).
	@Inject(method = "handleExplosion", at = @At("TAIL"))
	private void mcopt$giExplosion(ClientboundExplodePacket packet, CallbackInfo ci) {
		GiEntityLights.explosion(packet.center(), packet.radius());
	}
}
