// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import java.util.Arrays;
import mcopt.metal.shade.GiAbKey;
import mcopt.metal.shade.GiCapture;
import mcopt.metal.shade.GiTestKey;
import mcopt.metal.shade.PathGiKey;
import mcopt.metal.shade.ShadeExperimental;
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
		// The "(test)" and A/B bindings (GiAbKey) exist only with -Dmcopt.shade.ptgi.dev=true; K always does.
		KeyMapping[] ab = ShadeExperimental.PTGI_DEV ? GiAbKey.all() : new KeyMapping[0];
		KeyMapping[] dev = ShadeExperimental.PTGI_DEV ? GiTestKey.all() : new KeyMapping[0];
		// A new KeyMapping[]: Arrays.copyOf(ab, ...) would keep ab's own element type and refuse the dev keys.
		KeyMapping[] tests = new KeyMapping[ab.length + dev.length];
		System.arraycopy(ab, 0, tests, 0, ab.length);
		System.arraycopy(dev, 0, tests, ab.length, dev.length);
		KeyMapping capture = ShadeExperimental.PTGI_DEV ? new GiCapture.Key() : null;
		int index = keyMappings.length;
		keyMappings = Arrays.copyOf(keyMappings, index + 1 + tests.length + (capture != null ? 1 : 0));
		keyMappings[index] = new PathGiKey();
		System.arraycopy(tests, 0, keyMappings, index + 1, tests.length);
		if (capture != null) keyMappings[index + 1 + tests.length] = capture;
	}
}
