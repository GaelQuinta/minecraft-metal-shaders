// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import java.util.Arrays;
import mcopt.metal.shade.GiCapture;
import mcopt.metal.shade.GiTestKey;
import mcopt.metal.shade.PathGiKey;
import net.minecraft.client.KeyMapping;
import net.minecraft.client.Options;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Mutable;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(Options.class)
public abstract class PathGiKeyOptionsMixin {
	@Shadow @Final @Mutable public KeyMapping[] keyMappings;

	// Include the binding before vanilla reads any saved keyboard or mouse assignment.
	@Inject(method = "<init>", at = @At(value = "INVOKE", target = "Lnet/minecraft/client/Options;load()V"))
	private void mcopt$registerPathGiKey(CallbackInfo ci) {
		KeyMapping[] tests = GiTestKey.all();
		int index = keyMappings.length;
		keyMappings = Arrays.copyOf(keyMappings, index + 2 + tests.length);
		keyMappings[index] = new PathGiKey();
		System.arraycopy(tests, 0, keyMappings, index + 1, tests.length);
		keyMappings[index + 1 + tests.length] = new GiCapture.Key();
	}
}
