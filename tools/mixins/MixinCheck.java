// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
//
// Static check of every mixin in the mod against a Minecraft jar, without launching the game (see check.sh). For each class a
// *.mixins.json lists it checks what Mixin resolves at class-load time:
//   - the target classes exist;
//   - @Shadow fields and methods, @Accessor fields and @Invoker methods exist with those descriptors;
//   - each injector's (@Inject, @Redirect, @ModifyArg(s), @ModifyVariable, @ModifyConstant, MixinExtras' wrappers) method selectors
//     match a method of the target, and its @At (INVOKE, INVOKE_ASSIGN, FIELD, NEW) finds its instruction, with the ordinal in range;
//     a @ModifyConstant's constants occur in it;
//   - @Overwrite methods exist;
//   - handler signatures: @Inject (the target's parameters, then CallbackInfo[Returnable]), @Redirect / @WrapOperation of a call
//     (receiver, the call's arguments, its return type), @ModifyArg with an index, @ModifyReturnValue, @ModifyExpressionValue of a call.
// With a second (older) jar, every injector target method whose bytecode differs between the two is listed (CHANGED): an injection
// that still resolves may now land somewhere else, or restate vanilla code that moved on. Read those by hand.
// It proves the mixins resolve; not that they do what they did (that needs the game), nor anything about mixins a plugin turns off.
// Usage: java -cp ASM_JARS MixinCheck.java CLASS_DIRS RESOURCE_DIRS TARGET_JARS [OLD_JARS]   (path lists ':'-separated)
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeSet;
import java.util.jar.JarFile;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.stream.Stream;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.Type;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.AnnotationNode;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.FieldInsnNode;
import org.objectweb.asm.tree.FieldNode;
import org.objectweb.asm.tree.IincInsnNode;
import org.objectweb.asm.tree.IntInsnNode;
import org.objectweb.asm.tree.InvokeDynamicInsnNode;
import org.objectweb.asm.tree.LdcInsnNode;
import org.objectweb.asm.tree.MethodInsnNode;
import org.objectweb.asm.tree.MethodNode;
import org.objectweb.asm.tree.MultiANewArrayInsnNode;
import org.objectweb.asm.tree.TypeInsnNode;
import org.objectweb.asm.tree.VarInsnNode;

public class MixinCheck {
	static final String MIXIN = "Lorg/spongepowered/asm/mixin/";
	static final String INJ = MIXIN + "injection/";
	static final String MX = "Lcom/llamalad7/mixinextras/injector/";
	static final Map<String, String> INJECTORS = Map.ofEntries(
		Map.entry(INJ + "Inject;", "Inject"), Map.entry(INJ + "Redirect;", "Redirect"), Map.entry(INJ + "ModifyArg;", "ModifyArg"),
		Map.entry(INJ + "ModifyArgs;", "ModifyArgs"), Map.entry(INJ + "ModifyVariable;", "ModifyVariable"), Map.entry(INJ + "ModifyConstant;", "ModifyConstant"),
		Map.entry(MX + "ModifyExpressionValue;", "ModifyExpressionValue"), Map.entry(MX + "ModifyReturnValue;", "ModifyReturnValue"),
		Map.entry(MX + "WrapWithCondition;", "WrapWithCondition"), Map.entry(MX + "v2/WrapWithCondition;", "WrapWithCondition"),
		Map.entry(MX + "wrapoperation/WrapOperation;", "WrapOperation"), Map.entry(MX + "wrapmethod/WrapMethod;", "WrapMethod"));

	final List<JarFile> jars = new ArrayList<>(), oldJars = new ArrayList<>();
	final Map<String, ClassNode> cache = new HashMap<>(), oldCache = new HashMap<>();
	final List<Path> classDirs = new ArrayList<>();
	int errors, warnings, changed, checked;
	final TreeSet<String> changedLines = new TreeSet<>();

	public static void main(String[] args) throws Exception {
		if (args.length < 3) {
			System.err.println("usage: MixinCheck CLASS_DIRS RESOURCE_DIRS TARGET_JARS [OLD_JARS]");
			System.exit(2);
		}
		MixinCheck c = new MixinCheck();
		for (String d : args[0].split(":")) c.classDirs.add(Path.of(d));
		for (String j : args[2].split(":")) c.jars.add(new JarFile(j));
		if (args.length > 3) for (String j : args[3].split(":")) c.oldJars.add(new JarFile(j));
		for (String r : args[1].split(":")) {
			try (Stream<Path> s = Files.list(Path.of(r))) {
				for (Path p : s.filter(p -> p.getFileName().toString().endsWith("mixins.json")).sorted().toList()) c.config(p);
			}
		}
		for (String line : c.changedLines) System.out.println(line);
		System.out.printf("mixin check: %d mixins, %d errors, %d warnings%s%n", c.checked, c.errors, c.warnings,
			c.oldJars.isEmpty() ? "" : ", " + c.changed + " injector targets whose bytecode changed");
		System.exit(c.errors > 0 ? 1 : 0);
	}

	void error(String where, String what) {
		errors++;
		System.out.println("ERROR " + where + ": " + what);
	}

	void warn(String where, String what) {
		warnings++;
		System.out.println("WARN  " + where + ": " + what);
	}

	// ---- inputs -----------------------------------------------------------------------------------------------------------
	void config(Path json) throws IOException {
		String text = Files.readString(json);
		Matcher pkg = Pattern.compile("\"package\"\\s*:\\s*\"([^\"]+)\"").matcher(text);
		if (!pkg.find()) return;
		boolean required = !Pattern.compile("\"required\"\\s*:\\s*false").matcher(text).find();
		Matcher dr = Pattern.compile("\"defaultRequire\"\\s*:\\s*(\\d+)").matcher(text);
		int defaultRequire = dr.find() ? Integer.parseInt(dr.group(1)) : 0;
		Matcher arrays = Pattern.compile("\"(mixins|client|server)\"\\s*:\\s*\\[([^\\]]*)\\]").matcher(text);
		while (arrays.find()) {
			Matcher names = Pattern.compile("\"([^\"]+)\"").matcher(arrays.group(2));
			while (names.find()) this.mixin(json.getFileName().toString(), pkg.group(1) + "." + names.group(1), required, defaultRequire);
		}
	}

	ClassNode own(String name) throws IOException {
		for (Path d : this.classDirs) {
			Path p = d.resolve(name.replace('.', '/') + ".class");
			if (Files.exists(p)) return read(Files.readAllBytes(p));
		}
		return null;
	}

	static ClassNode read(byte[] bytes) {
		ClassNode n = new ClassNode();
		new ClassReader(bytes).accept(n, ClassReader.SKIP_FRAMES);
		return n;
	}

	ClassNode target(String internal, boolean old) {
		Map<String, ClassNode> c = old ? this.oldCache : this.cache;
		if (c.containsKey(internal)) return c.get(internal);
		ClassNode found = null;
		for (JarFile j : old ? this.oldJars : this.jars) {
			var e = j.getJarEntry(internal + ".class");
			if (e == null) continue;
			try (InputStream in = j.getInputStream(e)) {
				found = read(in.readAllBytes());
			} catch (IOException ex) {
				throw new RuntimeException(ex);
			}
			break;
		}
		c.put(internal, found);
		return found;
	}

	// ---- annotations ------------------------------------------------------------------------------------------------------
	static List<AnnotationNode> annotations(List<AnnotationNode> a, List<AnnotationNode> b) {
		List<AnnotationNode> out = new ArrayList<>();
		if (a != null) out.addAll(a);
		if (b != null) out.addAll(b);
		return out;
	}

	static Object value(AnnotationNode a, String key) {
		if (a.values == null) return null;
		for (int i = 0; i < a.values.size(); i += 2) if (a.values.get(i).equals(key)) return a.values.get(i + 1);
		return null;
	}

	@SuppressWarnings("unchecked")
	static List<Object> list(AnnotationNode a, String key) {
		Object v = value(a, key);
		if (v == null) return List.of();
		if (v instanceof List<?> l) return (List<Object>) l;
		return List.of(v);
	}

	static String enumValue(Object v) {
		return v instanceof String[] e ? e[1] : String.valueOf(v);
	}

	// ---- one mixin --------------------------------------------------------------------------------------------------------
	void mixin(String config, String name, boolean required, int defaultRequire) throws IOException {
		this.checked++;
		String where = name.substring(name.lastIndexOf('.') + 1);
		ClassNode mixin = this.own(name);
		if (mixin == null) {
			this.error(where, "class not found in the build (" + config + ")");
			return;
		}
		AnnotationNode m = null;
		for (AnnotationNode a : annotations(mixin.visibleAnnotations, mixin.invisibleAnnotations)) if (a.desc.equals(MIXIN + "Mixin;")) m = a;
		if (m == null) {
			this.error(where, "no @Mixin");
			return;
		}
		boolean remap = !Boolean.FALSE.equals(value(m, "remap"));
		List<String> targets = new ArrayList<>();
		for (Object t : list(m, "value")) targets.add(((Type) t).getInternalName());
		for (Object t : list(m, "targets")) targets.add(((String) t).replace('.', '/'));
		for (String t : targets) {
			ClassNode target = this.target(t, false);
			if (target == null) {
				if (!remap || !t.startsWith("net/minecraft/") && !t.startsWith("com/mojang/")) System.out.println("SKIP  " + where + ": target " + t + " is not in the game jar");
				else if (!required) this.warn(where, "target class " + t + " missing (optional config " + config + ")");
				else this.error(where, "target class " + t + " missing");
				continue;
			}
			this.members(where, mixin, target, defaultRequire);
		}
	}

	void members(String where, ClassNode mixin, ClassNode target, int defaultRequire) {
		for (FieldNode f : mixin.fields) {
			for (AnnotationNode a : annotations(f.visibleAnnotations, f.invisibleAnnotations)) {
				if (!a.desc.equals(MIXIN + "Shadow;")) continue;
				String prefix = value(a, "prefix") instanceof String p ? p : "shadow$";
				String fname = f.name.startsWith(prefix) ? f.name.substring(prefix.length()) : f.name;
				List<String> names = new ArrayList<>(List.of(fname));
				for (Object al : list(a, "aliases")) names.add((String) al);
				if (names.stream().noneMatch(n -> this.field(target, n, f.desc) != null)) this.error(where, "@Shadow field " + fname + " " + f.desc + " not in " + target.name);
			}
		}
		for (MethodNode mn : mixin.methods) {
			for (AnnotationNode a : annotations(mn.visibleAnnotations, mn.invisibleAnnotations)) {
				String desc = a.desc;
				String handler = where + "." + mn.name;
				if (desc.equals(MIXIN + "Shadow;")) {
					String prefix = value(a, "prefix") instanceof String p ? p : "shadow$";
					String n = mn.name.startsWith(prefix) ? mn.name.substring(prefix.length()) : mn.name;
					if (this.method(target, n, mn.desc) == null) this.error(handler, "@Shadow method " + n + mn.desc + " not in " + target.name);
				} else if (desc.equals(MIXIN + "Overwrite;")) {
					if (this.method(target, mn.name, mn.desc) == null) this.error(handler, "@Overwrite target " + mn.name + mn.desc + " not in " + target.name);
					else this.compare(handler, target, this.method(target, mn.name, mn.desc));
				} else if (desc.equals(MIXIN + "gen/Accessor;")) {
					this.accessor(handler, target, mn, a);
				} else if (desc.equals(MIXIN + "gen/Invoker;")) {
					this.invoker(handler, target, mn, a);
				} else if (INJECTORS.containsKey(desc)) {
					this.injector(handler, INJECTORS.get(desc), target, mn, a, defaultRequire);
				}
			}
		}
	}

	FieldNode field(ClassNode c, String name, String desc) {
		for (FieldNode f : c.fields) if (f.name.equals(name) && (desc == null || f.desc.equals(desc))) return f;
		return null;
	}

	MethodNode method(ClassNode c, String name, String desc) {
		for (MethodNode m : c.methods) if (m.name.equals(name) && (desc == null || m.desc.equals(desc))) return m;
		return null;
	}

	void accessor(String handler, ClassNode target, MethodNode mn, AnnotationNode a) {
		String name = value(a, "value") instanceof String v && !v.isEmpty() ? v : derive(mn.name, "get", "set", "is");
		Type t = Type.getMethodType(mn.desc);
		String fdesc = t.getArgumentTypes().length == 0 ? t.getReturnType().getDescriptor() : t.getArgumentTypes()[0].getDescriptor();
		FieldNode f = this.field(target, name, null);
		if (f == null) this.error(handler, "@Accessor field " + name + " not in " + target.name);
		else if (!f.desc.equals(fdesc)) this.error(handler, "@Accessor field " + name + " is " + f.desc + ", the accessor uses " + fdesc);
	}

	void invoker(String handler, ClassNode target, MethodNode mn, AnnotationNode a) {
		String name = value(a, "value") instanceof String v && !v.isEmpty() ? v : derive(mn.name, "call", "invoke", "new", "create");
		if (name.equals("<init>")) {
			String ctor = Type.getMethodDescriptor(Type.VOID_TYPE, Type.getArgumentTypes(mn.desc));
			if (this.method(target, "<init>", ctor) == null) this.error(handler, "@Invoker constructor " + ctor + " not in " + target.name);
			return;
		}
		if (this.method(target, name, mn.desc) == null) {
			MethodNode byName = this.method(target, name, null);
			this.error(handler, "@Invoker " + name + mn.desc + " not in " + target.name + (byName != null ? " (it has " + name + byName.desc + ")" : ""));
		}
	}

	static String derive(String name, String... prefixes) {
		String n = name.contains("$") ? name.substring(name.lastIndexOf('$') + 1) : name;
		for (String p : prefixes) {
			if (n.startsWith(p) && n.length() > p.length()) return Character.toLowerCase(n.charAt(p.length())) + n.substring(p.length() + 1);
		}
		return n;
	}

	// ---- injectors --------------------------------------------------------------------------------------------------------
	record Selector(String owner, String name, String desc) {
		static Selector parse(String s) {
			String owner = null;
			if (s.startsWith("L") && s.contains(";")) {
				owner = s.substring(1, s.indexOf(';'));
				s = s.substring(s.indexOf(';') + 1);
			}
			int p = s.indexOf('('), c = s.indexOf(':');
			if (p >= 0) return new Selector(owner, s.substring(0, p), s.substring(p));
			if (c >= 0) return new Selector(owner, s.substring(0, c), s.substring(c + 1));
			return new Selector(owner, s, null);
		}

		boolean matches(String name, String desc) {
			if (!this.name.equals("*") && !this.name.equals(name)) return false;
			if (this.desc == null) return true;
			// a selector "name(args)" without a return type matches any return
			return desc.equals(this.desc) || this.desc.endsWith(")") && desc.startsWith(this.desc);
		}
	}

	void injector(String handler, String kind, ClassNode target, MethodNode h, AnnotationNode a, int defaultRequire) {
		Object req = value(a, "require");
		int require = req instanceof Integer r && r >= 0 ? r : defaultRequire;
		List<MethodNode> methods = new ArrayList<>();
		List<Object> selectors = new ArrayList<>(list(a, "method"));
		for (Object t : list(a, "target")) {
			if (t instanceof AnnotationNode d) selectors.add(String.valueOf(value(d, "value")));
		}
		for (Object sel : selectors) {
			Selector s = Selector.parse((String) sel);
			int before = methods.size();
			for (MethodNode m : target.methods) if (s.matches(m.name, m.desc)) methods.add(m);
			if (methods.size() == before) {
				List<String> names = target.methods.stream().filter(m -> m.name.equals(s.name)).map(m -> m.name + m.desc).toList();
				this.problem(require, handler, "@" + kind + " method " + sel + " not in " + target.name + (names.isEmpty() ? "" : " (it has " + names + ")"));
			}
		}
		if (methods.isEmpty()) return;
		for (MethodNode m : methods) this.compare(handler, target, m);
		List<AnnotationNode> ats = new ArrayList<>();
		for (Object at : list(a, "at")) if (at instanceof AnnotationNode an) ats.add(an);
		for (AnnotationNode at : ats) {
			String value = String.valueOf(value(at, "value"));
			Object targetSpec = value(at, "target");
			Object ord = value(at, "ordinal");
			int ordinal = ord instanceof Integer o ? o : -1;
			if (!(targetSpec instanceof String spec) || spec.isEmpty()) continue;
			if (!List.of("INVOKE", "INVOKE_ASSIGN", "FIELD", "NEW").contains(value)) continue;
			int found = 0;
			AbstractInsnNode first = null;
			Selector s = value.equals("NEW") ? null : Selector.parse(spec);
			String newType = value.equals("NEW") ? (spec.startsWith("L") && spec.endsWith(";") ? spec.substring(1, spec.length() - 1) : spec) : null;
			for (MethodNode m : methods) {
				for (AbstractInsnNode insn : m.instructions) {
					boolean hit = false;
					if (s != null && insn instanceof MethodInsnNode mi && !value.equals("FIELD")) {
						hit = (s.owner == null || s.owner.equals(mi.owner)) && s.matches(mi.name, mi.desc);
					} else if (s != null && insn instanceof FieldInsnNode fi && value.equals("FIELD")) {
						hit = (s.owner == null || s.owner.equals(fi.owner)) && s.name.equals(fi.name) && (s.desc == null || s.desc.equals(fi.desc));
					} else if (newType != null && insn instanceof TypeInsnNode ti && ti.getOpcode() == Opcodes.NEW) {
						hit = ti.desc.equals(newType);
					}
					if (hit) {
						if (first == null) first = insn;
						found++;
					}
				}
			}
			if (found == 0) this.problem(require, handler, "@" + kind + " @At(" + value + ") " + spec + " not found in " + target.name + "." + methods.get(0).name);
			else if (ordinal >= found) this.problem(require, handler, "@" + kind + " @At(" + value + ") " + spec + " ordinal " + ordinal + ", only " + found + " found");
			else this.signature(handler, kind, h, a, methods.get(0), first);
		}
		if (kind.equals("ModifyConstant")) this.constants(handler, a, methods, require);
		if (kind.equals("Inject")) this.injectSignature(handler, h, methods);
		if (kind.equals("ModifyReturnValue")) {
			Type ret = Type.getReturnType(methods.get(0).desc);
			Type[] hp = Type.getArgumentTypes(h.desc);
			if (hp.length == 0 || !hp[0].equals(ret)) this.error(handler, "@ModifyReturnValue takes " + (hp.length == 0 ? "nothing" : hp[0]) + ", the target returns " + ret);
		}
	}

	/** @ModifyConstant: each @Constant's value occurs in the target methods (at least require times; slices are not applied). */
	void constants(String handler, AnnotationNode a, List<MethodNode> methods, int require) {
		for (Object c : list(a, "constant")) {
			if (!(c instanceof AnnotationNode k) || k.values == null) continue;
			for (int i = 0; i < k.values.size(); i += 2) {
				String key = (String) k.values.get(i);
				Object want = k.values.get(i + 1);
				if (!key.endsWith("Value") || key.equals("nullValue")) continue;
				int found = 0;
				for (MethodNode m : methods) for (AbstractInsnNode insn : m.instructions) if (constantEquals(insn, want)) found++;
				if (found == 0) this.problem(require, handler, "@ModifyConstant constant " + key + "=" + want + " not in " + methods.get(0).name);
				else if (found < require) this.problem(require, handler, "@ModifyConstant constant " + key + "=" + want + " found " + found + " times, require " + require);
			}
		}
	}

	static boolean constantEquals(AbstractInsnNode insn, Object want) {
		Object have = null;
		int op = insn.getOpcode();
		if (insn instanceof LdcInsnNode l) have = l.cst;
		else if (insn instanceof IntInsnNode i && (op == Opcodes.BIPUSH || op == Opcodes.SIPUSH)) have = i.operand;
		else if (op >= Opcodes.ICONST_M1 && op <= Opcodes.ICONST_5) have = op - Opcodes.ICONST_0;
		else if (op >= Opcodes.FCONST_0 && op <= Opcodes.FCONST_2) have = (float) (op - Opcodes.FCONST_0);
		else if (op >= Opcodes.DCONST_0 && op <= Opcodes.DCONST_1) have = (double) (op - Opcodes.DCONST_0);
		else if (op >= Opcodes.LCONST_0 && op <= Opcodes.LCONST_1) have = (long) (op - Opcodes.LCONST_0);
		if (have == null) return false;
		if (want instanceof Type t) return have instanceof Type ht && ht.equals(t);
		return have.equals(want);
	}

	void problem(int require, String handler, String what) {
		if (require > 0) this.error(handler, what);
		else this.warn(handler, what + " (require = 0)");
	}

	void injectSignature(String handler, MethodNode h, List<MethodNode> targets) {
		Type[] hp = Type.getArgumentTypes(h.desc);
		int ci = -1;
		for (int i = 0; i < hp.length; i++) {
			String d = hp[i].getDescriptor();
			if (d.equals("Lorg/spongepowered/asm/mixin/injection/callback/CallbackInfo;")
				|| d.equals("Lorg/spongepowered/asm/mixin/injection/callback/CallbackInfoReturnable;")) {
				ci = i;
				break;
			}
		}
		if (ci < 0) {
			this.error(handler, "@Inject handler without CallbackInfo");
			return;
		}
		if (ci == 0) return;
		for (MethodNode t : targets) {
			Type[] tp = Type.getArgumentTypes(t.desc);
			boolean ok = tp.length == ci;
			for (int i = 0; ok && i < ci; i++) ok = tp[i].equals(hp[i]);
			if (!ok) this.error(handler, "@Inject handler takes " + java.util.Arrays.toString(java.util.Arrays.copyOf(hp, ci)) + ", the target " + t.name + t.desc);
		}
	}

	/** Redirect / WrapOperation / ModifyArg / ModifyExpressionValue of a call: the handler's parameters against the call. */
	void signature(String handler, String kind, MethodNode h, AnnotationNode a, MethodNode target, AbstractInsnNode insn) {
		if (!(insn instanceof MethodInsnNode call)) return;
		Type[] hp = Type.getArgumentTypes(h.desc);
		Type hret = Type.getReturnType(h.desc);
		List<Type> expect = new ArrayList<>();
		if (call.getOpcode() != Opcodes.INVOKESTATIC && !call.name.equals("<init>")) expect.add(Type.getObjectType(call.owner));
		expect.addAll(List.of(Type.getArgumentTypes(call.desc)));
		Type callRet = Type.getReturnType(call.desc);
		switch (kind) {
			case "Redirect", "WrapOperation" -> {
				int n = expect.size();
				boolean ok = hp.length >= n;
				for (int i = 0; ok && i < n; i++) ok = sameOrErased(expect.get(i), hp[i]);
				if (!ok) this.error(handler, "@" + kind + " handler takes " + java.util.Arrays.toString(hp) + ", the call " + call.owner + "." + call.name + call.desc + " needs " + expect);
				if (!sameOrErased(callRet, hret)) this.error(handler, "@" + kind + " handler returns " + hret + ", the call returns " + callRet);
			}
			case "ModifyArg" -> {
				Object idx = value(a, "index");
				Type[] args = Type.getArgumentTypes(call.desc);
				if (idx instanceof Integer i) {
					if (i >= args.length) this.error(handler, "@ModifyArg index " + i + ", the call " + call.name + call.desc + " has " + args.length + " arguments");
					else if (!sameOrErased(args[i], hret)) this.error(handler, "@ModifyArg returns " + hret + ", argument " + i + " of " + call.name + call.desc + " is " + args[i]);
				}
			}
			case "ModifyExpressionValue" -> {
				if (hp.length == 0 || !sameOrErased(callRet, hp[0])) this.error(handler, "@ModifyExpressionValue takes " + (hp.length == 0 ? "nothing" : hp[0]) + ", the call returns " + callRet);
			}
			default -> {
			}
		}
	}

	static boolean sameOrErased(Type want, Type got) {
		if (want.equals(got)) return true;
		// a handler may take Object for a type it can't name (a private class)
		return want.getSort() == Type.OBJECT && got.getDescriptor().equals("Ljava/lang/Object;");
	}

	// ---- this version vs OLD (e.g. 26.4 vs 26.3) ------------------------------------------------------------------------------
	void compare(String handler, ClassNode target, MethodNode now) {
		if (this.oldJars.isEmpty()) return;
		ClassNode old = this.target(target.name, true);
		MethodNode before = old == null ? null : this.method(old, now.name, now.desc);
		String key = target.name + "." + now.name + now.desc;
		if (before == null) {
			MethodNode byName = old == null ? null : this.method(old, now.name, null);
			if (this.changedLines.add("NEW     " + key + " <- " + handler + (byName != null ? " (was " + byName.desc + ")" : ""))) this.changed++;
			return;
		}
		if (!normalized(before).equals(normalized(now)) && this.changedLines.add("CHANGED " + key + " <- " + handler)) this.changed++;
	}

	static List<String> normalized(MethodNode m) {
		List<String> out = new ArrayList<>();
		for (AbstractInsnNode i : m.instructions) {
			int op = i.getOpcode();
			if (op < 0) continue;
			String s = Integer.toString(op);
			if (i instanceof MethodInsnNode mi) s += " " + mi.owner + "." + mi.name + mi.desc;
			else if (i instanceof FieldInsnNode fi) s += " " + fi.owner + "." + fi.name + fi.desc;
			else if (i instanceof TypeInsnNode ti) s += " " + ti.desc;
			else if (i instanceof LdcInsnNode li) s += " " + li.cst;
			else if (i instanceof IntInsnNode ii) s += " " + ii.operand;
			else if (i instanceof VarInsnNode vi) s += " " + vi.var;
			else if (i instanceof IincInsnNode ii) s += " " + ii.var + " " + ii.incr;
			else if (i instanceof InvokeDynamicInsnNode id) s += " " + id.name + id.desc;
			else if (i instanceof MultiANewArrayInsnNode ma) s += " " + ma.desc;
			out.add(s);
		}
		return out;
	}
}
