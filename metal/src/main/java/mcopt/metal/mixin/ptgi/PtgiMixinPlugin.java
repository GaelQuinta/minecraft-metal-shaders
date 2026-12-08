// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import java.util.List;
import java.util.Set;
import org.objectweb.asm.tree.ClassNode;
import org.spongepowered.asm.mixin.extensibility.IMixinConfigPlugin;
import org.spongepowered.asm.mixin.extensibility.IMixinInfo;

/**
 * Path-traced GI's mixins (its key binding, world-change callbacks, offscreen entity models and sprite pixels) are applied
 * only with the experimental switch on (ShadeExperimental.PTGI, read at startup). Off, the default: none of them touches
 * a class. The unattended test screenshot (PathGiScreenshotMixin) also needs -Dmcopt.shade.ptgi.dev=true
 * (ShadeExperimental.PTGI_DEV).
 */
public final class PtgiMixinPlugin implements IMixinConfigPlugin {
	static {
		mcopt.metal.Profile.apply(); // before any flag is read
	}

	@Override
	public void onLoad(String mixinPackage) {
	}

	@Override
	public String getRefMapperConfig() {
		return null;
	}

	@Override
	public boolean shouldApplyMixin(String targetClassName, String mixinClassName) {
		if (mixinClassName.endsWith(".PathGiScreenshotMixin")) return mcopt.metal.shade.ShadeExperimental.PTGI_DEV;
		return mcopt.metal.shade.ShadeExperimental.PTGI;
	}

	@Override
	public void acceptTargets(Set<String> myTargets, Set<String> otherTargets) {
	}

	@Override
	public List<String> getMixins() {
		return null;
	}

	@Override
	public void preApply(String targetClassName, ClassNode targetClass, String mixinClassName, IMixinInfo mixinInfo) {
	}

	@Override
	public void postApply(String targetClassName, ClassNode targetClass, String mixinClassName, IMixinInfo mixinInfo) {
	}
}
