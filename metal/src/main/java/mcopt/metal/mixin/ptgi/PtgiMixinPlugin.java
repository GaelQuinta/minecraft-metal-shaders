// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import java.util.List;
import java.util.Set;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.AnnotationNode;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.MethodInsnNode;
import org.objectweb.asm.tree.MethodNode;
import org.spongepowered.asm.mixin.extensibility.IMixinConfigPlugin;
import org.spongepowered.asm.mixin.extensibility.IMixinInfo;

/**
 * Path-traced GI's mixins (its key binding, world-change callbacks, offscreen entity models and sprite pixels) are applied
 * only with the experimental switch on (ShadeExperimental.PTGI, read at startup). Off, the default: none of them touches
 * a class. The unattended test screenshot (PathGiScreenshotMixin) also needs -Dmcopt.shade.ptgi.dev=true
 * (ShadeExperimental.PTGI_DEV).
 * <p>
 * None of them can stop the game from starting: the config is not required and its injectors require nothing (as the compat
 * mixins'), so a clash with another mod or a target changed by a game update leaves that hook out with a warning in the log.
 * postApply records each mixin whose hooks all found their place (ShadeGiHooks), and warns for the rest (Mixin says nothing
 * with require 0): path tracing stays off without an essential one and goes without a feature for the rest.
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
		String name = mixinClassName.substring(mixinClassName.lastIndexOf('.') + 1);
		try {
			String lost = lostHandler(targetClass, mixinInfo.getClassNode(0));
			if (lost == null) mcopt.metal.shade.ShadeGiHooks.applied(name);
			else System.err.println("[mcopt] Path-traced GI: " + name + "." + lost + " found nothing to hook in " + targetClassName + " (left out)");
		} catch (Throwable e) { // (never into the mixin transformer: the hook then counts as missing)
			System.err.println("[mcopt] Path-traced GI: could not check " + name + ": " + e);
		}
	}

	/**
	 * The first @Inject handler of mixin that nothing in target calls (its injection point was not found: with require 0 the
	 * handler is merged all the same), or null. Merged handlers are renamed "handler$...$" + name, the mod id prefix of the name
	 * possibly moved: compared by the name after its last '$'. A @WrapOperation handler is lost when its call is not in target
	 * (wrapTarget).
	 */
	private static String lostHandler(ClassNode target, ClassNode mixin) {
		for (MethodNode handler : mixin.methods) {
			AnnotationNode wrap = annotation(handler, WRAP);
			if (wrap != null && !wrapTarget(target, wrap)) return handler.name;
			if (annotation(handler, INJECT) == null) continue;
			String bare = "$" + handler.name.substring(handler.name.lastIndexOf('$') + 1);
			boolean called = false;
			for (MethodNode m : target.methods) {
				for (AbstractInsnNode insn : m.instructions) {
					if (insn instanceof MethodInsnNode call && call.owner.equals(target.name) && call.name.endsWith(bare)) {
						called = true;
						break;
					}
				}
				if (called) break;
			}
			if (!called) return handler.name;
		}
		return null;
	}

	/**
	 * Whether the call a @WrapOperation wraps is in target: an INVOKE @At's target in a method its "method" names, at least
	 * ordinal + 1 times. MixinExtras wraps it only after every postApply of the class (its late injections run once all the
	 * class's mixins are in), so the call is looked for rather than the handler's; any other @At is taken as found.
	 */
	private static boolean wrapTarget(ClassNode target, AnnotationNode wrap) {
		if (!(value(wrap, "method") instanceof List<?> methods) || !(value(wrap, "at") instanceof List<?> ats)) return true;
		for (Object o : ats) {
			if (!(o instanceof AnnotationNode at) || !"INVOKE".equals(value(at, "value")) || !(value(at, "target") instanceof String call)) return true;
			int semi = call.indexOf(';'), paren = call.indexOf('(');
			if (!call.startsWith("L") || semi < 0 || paren < semi) return true;
			String owner = call.substring(1, semi), name = call.substring(semi + 1, paren), desc = call.substring(paren);
			int need = value(at, "ordinal") instanceof Integer ordinal ? Math.max(ordinal, 0) + 1 : 1;
			for (MethodNode m : target.methods) {
				if (!methods.contains(m.name) && !methods.contains(m.name + m.desc)) continue;
				int n = 0;
				for (AbstractInsnNode insn : m.instructions) {
					if (insn instanceof MethodInsnNode c && c.owner.equals(owner) && c.name.equals(name) && c.desc.equals(desc)) n++;
				}
				if (n >= need) return true;
			}
		}
		return false;
	}

	private static final String INJECT = "Lorg/spongepowered/asm/mixin/injection/Inject;";
	private static final String WRAP = "Lcom/llamalad7/mixinextras/injector/wrapoperation/WrapOperation;";

	private static AnnotationNode annotation(MethodNode m, String desc) {
		if (m.visibleAnnotations != null) for (AnnotationNode a : m.visibleAnnotations) if (a.desc.equals(desc)) return a;
		if (m.invisibleAnnotations != null) for (AnnotationNode a : m.invisibleAnnotations) if (a.desc.equals(desc)) return a;
		return null;
	}

	private static Object value(AnnotationNode a, String key) {
		if (a.values != null) for (int i = 0; i + 1 < a.values.size(); i += 2) if (key.equals(a.values.get(i))) return a.values.get(i + 1);
		return null;
	}
}
